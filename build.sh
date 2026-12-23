#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
[[ "$(uname -s)" == Darwin ]] || { echo 'Build requires macOS and Xcode or Command Line Tools.' >&2; exit 1; }
major="$(sw_vers -productVersion | cut -d. -f1)"
[[ "$major" -ge 13 ]] || { echo 'Requires macOS 13+.' >&2; exit 1; }
xcrun --find swiftc >/dev/null 2>&1 || { echo 'Run xcode-select --install first.' >&2; exit 1; }
uv_path="$(command -v uv || true)"
if [[ -z "$uv_path" ]]; then
  for candidate in "$HOME/.local/bin/uv" /opt/homebrew/bin/uv /usr/local/bin/uv; do
    if [[ -x "$candidate" ]]; then uv_path="$candidate"; break; fi
  done
fi
[[ -n "$uv_path" && -x "$uv_path" ]] || { echo 'Source builds require uv (https://docs.astral.sh/uv/getting-started/installation/).' >&2; exit 1; }
app="$PWD/Unimirror.app"
build_only=0; dev=0; kernel=0
for arg in "$@"; do
  case "$arg" in --build-only) build_only=1;; --dev) dev=1;; --kernel) kernel=1;; *) echo "Unknown build option: $arg" >&2; exit 1;; esac
done
# An isolated --build-only never launches the app or replaces a running bundle.
# Keep the guard when the target exists or the command would open the result.
if pgrep -x iPhoneMirrorUnified >/dev/null 2>&1 && [[ "$build_only" != 1 || -e "$app" || -L "$app" ]]; then
  echo 'Quit Unimirror (Cmd+Q) first.' >&2
  exit 1
fi
stage="$(mktemp -d "$PWD/.unified-build.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
bundle="$stage/Unimirror.app"
res="$bundle/Contents/Resources"
mkdir -p "$bundle/Contents/MacOS" "$res"
cp Info.plist "$bundle/Contents/Info.plist"
cp bridge.py device_tools.py LICENSE THIRD_PARTY.md "$res/"
cp scripts/install-update.sh "$res/"
arch="$(uname -m)"
/usr/libexec/PlistBuddy -c "Add :MirrorBuildArchitecture string $arch" "$bundle/Contents/Info.plist"
/usr/bin/plutil -lint "$bundle/Contents/Info.plist"
echo "Building optimized native viewer for $arch..."
bash scripts/compile-native.sh app "$bundle/Contents/MacOS/iPhoneMirrorUnified"
if [[ "$dev" == 1 ]]; then
  "$uv_path" run --managed-python --script "$PWD/bridge.py" --check
  "$uv_path" run --managed-python --script "$PWD/device_tools.py" check
  printf '%s\n' "$uv_path" > "$res/uv-path.txt"
else
  echo 'Bundling relocatable Python 3.13 and pinned USB dependencies...'
  "$uv_path" python install 3.13
  py="$("$uv_path" python find --managed-python 3.13)"
  base="$("$py" -c 'import sys; print(sys.base_prefix)')"
  runtime="$res/runtime"
  /usr/bin/ditto "$base" "$runtime"
  site="$runtime/lib/python3.13/site-packages"
  mkdir -p "$site"
  # Wheels and pure Python source stay available to inspect.getsource() in bridge.py.
  "$uv_path" pip install --python "$py" --target "$site" 'pymobiledevice3==11.64.0' 'requests>=2.32.5,<3' 'pyobjc-core>=11,<13' 'truststore>=0.10,<1' 'websockets==15.0.1'
  # Pin the account client. Only its authentication, provisioning and certificate
  # helpers are used. The optional binary-editing dependency is not installed.
  "$uv_path" pip install --python "$py" --target "$site" --no-deps \
    'sideload @ git+https://github.com/darkamenosa/sideload.git@f014cf0254dc7b61133c5a676577f15b1cd42038'
  bundled="$runtime/bin/python3.13"
  export PYTHONNOUSERSITE=1 PYTHONDONTWRITEBYTECODE=1
  env -u PYTHONHOME -u PYTHONPATH "$bundled" -I -B "$res/bridge.py" --check
  env -u PYTHONHOME -u PYTHONPATH "$bundled" -I -B "$res/device_tools.py" check
  "$bundled" -I -B -c 'from sideload.trust import configure_system_trust
configure_system_trust()
import ssl, truststore
assert ssl.SSLContext is truststore.SSLContext
from websockets.sync.client import connect
assert callable(connect)
from sideload.apple.auth import GrandSlamClient
from sideload.apple.developer import DeveloperServiceClient
from sideload.apple.anisette import AnisetteProvider
from sideload.keychain import KeychainStore
from sideload.signing import csr, profile
from sideload.cli import _package_p12
assert callable(GrandSlamClient.authenticate) and callable(DeveloperServiceClient.fetch_provisioning_profile)
print("Apple Accounts client and macOS TLS trust import PASS")'
  "$bundled" -I -B -c 'import importlib.metadata as m; print("\n".join(sorted("{}=={}".format(d.metadata["Name"], d.version) for d in m.distributions() if d.metadata["Name"])))' > "$res/requirements-resolved.txt"
  # Sign native extensions/executables first, then the outer app. No administrator permission.
  "$py" scripts/sign_runtime.py "$runtime" "${CODESIGN_IDENTITY:--}"
fi
# Exact user-supplied ICNS, verified before packaging.
/usr/bin/base64 -D -i assets/AppIcon.icns.b64 -o "$res/UnimirrorIcon.icns"
[[ "$(shasum -a 256 "$res/UnimirrorIcon.icns" | cut -d' ' -f1)" == fa9e78593004fd5b73774f60d914046e9547cbc578a6ae21db0ce124021416a0 ]] || { echo 'Icon checksum mismatch.' >&2; exit 1; }
/usr/bin/codesign --force --sign "${CODESIGN_IDENTITY:--}" "$bundle"
/usr/bin/codesign --verify --deep --strict "$bundle"
if [[ -e "$app" ]]; then mv "$app" "$stage/previous.app"; fi
if ! mv "$bundle" "$app"; then
  if [[ -e "$stage/previous.app" ]]; then mv "$stage/previous.app" "$app"; fi
  exit 1
fi
# Verify after relocation. Never ship a bundle tied to the runner's Python path.
if [[ "$dev" == 0 ]]; then
  moved="$app/Contents/Resources"
  if ! env -u PYTHONHOME -u PYTHONPATH "$moved/runtime/bin/python3.13" -I -B "$moved/bridge.py" --check || ! env -u PYTHONHOME -u PYTHONPATH "$moved/runtime/bin/python3.13" -I -B "$moved/device_tools.py" check; then
    mv "$app" "$stage/broken.app"
    if [[ -e "$stage/previous.app" ]]; then mv "$stage/previous.app" "$app"; fi
    echo 'Relocated runtime check failed; no new app installed.' >&2; exit 1
  fi
fi
echo "Built: $app"
if [[ "$build_only" == 0 ]]; then
  if [[ "$kernel" == 1 ]]; then open "$app" --args --kernel; else open "$app"; fi
fi
