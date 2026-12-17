#!/bin/bash
# Keep the production and AppKit smoke builds on the same SDK and deployment target.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "$#" != 2 ]]; then echo 'Usage: compile-native.sh app|ui-test OUTPUT' >&2; exit 2; fi
mode="$1"; output="$2"
arch="$(uname -m)"
case "$mode" in
  app) flags=(-O);;
  ui-test) flags=(-O -D MIRROR_UI_TESTS);;
  *) echo 'Invalid native build mode.' >&2; exit 2;;
esac
xcrun --sdk macosx swiftc -swift-version 5 "${flags[@]}" -parse-as-library \
  -target "$arch-apple-macos13.0" \
  -framework AppKit -framework AVFoundation -framework CoreMedia -framework QuartzCore -framework CryptoKit -framework ServiceManagement \
  Protocol.swift NativeStream.swift Controls.swift ReleaseUpdater.swift DeviceManager.swift MirrorApp.swift -o "$output"
