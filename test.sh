#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
"${PYTHON_BIN:-python3}" -m unittest discover -s tests -p 'test_*.py' -v
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
swiftc -swift-version 5 Protocol.swift tests/main.swift -o "$work/protocol-tests"
"$work/protocol-tests"
swiftc -frontend -parse -swift-version 5 Protocol.swift NativeStream.swift Controls.swift ReleaseUpdater.swift MirrorApp.swift
bash -n build.sh
bash -n scripts/install-update.sh
# Exercise actual AppKit layout on macOS. Linux can run the portable tests only.
if [[ "$(uname -s)" == Darwin ]]; then
  xcrun --sdk macosx swiftc -swift-version 5 -D MIRROR_UI_TESTS -parse-as-library \
    -framework AppKit -framework AVFoundation -framework CoreMedia -framework QuartzCore -framework CryptoKit \
    Protocol.swift NativeStream.swift Controls.swift ReleaseUpdater.swift MirrorApp.swift -o "$work/ui-tests"
  "$work/ui-tests"
else
  echo 'SKIP AppKit smoke: macOS SDK and WindowServer required.'
fi
