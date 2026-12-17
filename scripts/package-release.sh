#!/bin/bash
# Shared CI/local packaging gate; consumes a completed source build only.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] || { echo 'Release requires Apple Silicon macOS.' >&2; exit 1; }
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
out="$tmp/dist"; mkdir -p "$out"
ditto -c -k --sequesterRsrc --keepParent 'Unimirror.app' "$out/Unimirror-macos-arm64.zip"
ditto -x -k "$out/Unimirror-macos-arm64.zip" "$tmp"
app="$tmp/Unimirror.app"
codesign --verify --strict --deep "$app"
plist="$app/Contents/Info.plist"
expected="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")" == "$expected" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")" == local.iphonemirror.unified ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleDisplayName' "$plist")" == Unimirror ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "$plist")" == UnimirrorIcon ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :MirrorBuildArchitecture' "$plist")" == arm64 ]]
[[ "$(lipo -archs "$app/Contents/MacOS/iPhoneMirrorUnified")" == arm64 ]]
[[ "$(shasum -a 256 "$app/Contents/Resources/UnimirrorIcon.icns" | cut -d' ' -f1)" == fa9e78593004fd5b73774f60d914046e9547cbc578a6ae21db0ce124021416a0 ]]
env -u PYTHONHOME -u PYTHONPATH PYTHONNOUSERSITE=1 PYTHONDONTWRITEBYTECODE=1 "$app/Contents/Resources/runtime/bin/python3.13" -I -B "$app/Contents/Resources/bridge.py" --check
env -u PYTHONHOME -u PYTHONPATH PYTHONNOUSERSITE=1 PYTHONDONTWRITEBYTECODE=1 "$app/Contents/Resources/runtime/bin/python3.13" -I -B "$app/Contents/Resources/device_tools.py" check
# Preserve the exact legacy archive/bundle name for existing v2.1.x clients.
mv "$app" "$tmp/iPhoneMirror Unified.app"
ditto -c -k --sequesterRsrc --keepParent "$tmp/iPhoneMirror Unified.app" "$out/iPhoneMirror-macos-arm64.zip"
mkdir "$tmp/legacy"
ditto -x -k "$out/iPhoneMirror-macos-arm64.zip" "$tmp/legacy"
codesign --verify --strict --deep "$tmp/legacy/iPhoneMirror Unified.app"
cmp "$tmp/iPhoneMirror Unified.app/Contents/Resources/UnimirrorIcon.icns" "$tmp/legacy/iPhoneMirror Unified.app/Contents/Resources/UnimirrorIcon.icns"
(
    cd "$out"
    shasum -a 256 Unimirror-macos-arm64.zip iPhoneMirror-macos-arm64.zip > SHA256SUMS.txt
    shasum -a 256 -c SHA256SUMS.txt
)
mkdir -p dist
for name in Unimirror-macos-arm64.zip iPhoneMirror-macos-arm64.zip SHA256SUMS.txt; do
    mv -f "$out/$name" "dist/$name"
done
printf 'Verified release packages: %s/dist\n' "$PWD"
