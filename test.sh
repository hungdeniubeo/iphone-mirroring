#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
python3 tests/test_bridge.py
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
swiftc Protocol.swift tests/main.swift -o "$work/protocol-tests"
"$work/protocol-tests"
swiftc -frontend -parse -swift-version 5 Protocol.swift NativeStream.swift Controls.swift ReleaseUpdater.swift MirrorApp.swift
bash -n build.sh
bash -n scripts/install-update.sh
