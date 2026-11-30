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
app="$PWD/iPhoneMirror Unified.app"
if pgrep -x iPhoneMirrorUnified >/dev/null 2>&1; then echo 'Quit iPhoneMirror Unified (Cmd+Q) first.' >&2; exit 1; fi
build_only=0; dev=0; kernel=0
for arg in "$@"; do
  case "$arg" in --build-only) build_only=1;; --dev) dev=1;; --kernel) kernel=1;; *) echo "Unknown build option: $arg" >&2; exit 1;; esac
done
stage="$(mktemp -d "$PWD/.unified-build.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
bundle="$stage/iPhoneMirror Unified.app"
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
  "$uv_path" pip install --python "$py" --target "$site" 'pymobiledevice3==11.64.0'
  bundled="$runtime/bin/python3.13"
  export PYTHONNOUSERSITE=1 PYTHONDONTWRITEBYTECODE=1
  env -u PYTHONHOME -u PYTHONPATH "$bundled" -I -B "$res/bridge.py" --check
  env -u PYTHONHOME -u PYTHONPATH "$bundled" -I -B "$res/device_tools.py" check
  "$bundled" -I -B -c 'import importlib.metadata as m; print("\n".join(sorted("{}=={}".format(d.metadata["Name"], d.version) for d in m.distributions() if d.metadata["Name"])))' > "$res/requirements-resolved.txt"
  # Sign native extensions/executables first, then the outer app. No administrator permission.
  "$py" scripts/sign_runtime.py "$runtime" "${CODESIGN_IDENTITY:--}"
fi
# Build the original icon at all standard Retina sizes.
"$uv_path" run --no-project --managed-python --python 3.13 python scripts/make_icon.py "$stage/icon.png"
mkdir "$stage/AppIcon.iconset"
for n in 16 32 128 256 512; do
  /usr/bin/sips -z "$n" "$n" "$stage/icon.png" --out "$stage/AppIcon.iconset/icon_${n}x${n}.png" >/dev/null
  d=$((n*2)); /usr/bin/sips -z "$d" "$d" "$stage/icon.png" --out "$stage/AppIcon.iconset/icon_${n}x${n}@2x.png" >/dev/null
done
/usr/bin/iconutil -c icns "$stage/AppIcon.iconset" -o "$res/AppIcon.icns"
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
