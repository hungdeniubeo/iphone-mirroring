#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mode="${1:---all}"
case "$mode" in --all|--portable|--native|--ui) ;; *) echo 'Usage: test.sh [--all|--portable|--native|--ui]' >&2; exit 2;; esac
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
if [[ "$mode" == --all || "$mode" == --portable ]]; then
  "${PYTHON_BIN:-python3}" -m unittest discover -s tests -p 'test_*.py' -v
  swiftc -swift-version 5 -D MIRROR_PORTABLE_TESTS Protocol.swift DeviceManager.swift tests/main.swift -o "$work/protocol-tests"
  "$work/protocol-tests"
  swiftc -frontend -parse -swift-version 5 Protocol.swift NativeStream.swift Controls.swift ReleaseUpdater.swift DeviceManager.swift MirrorApp.swift
  for script in build.sh test.sh scripts/*.sh; do bash -n "$script"; done
fi
if [[ "$mode" == --portable ]]; then exit 0; fi
if [[ "$(uname -s)" != Darwin ]]; then
  if [[ "$mode" == --all ]]; then echo 'SKIP native compile and AppKit smoke: macOS SDK and WindowServer required.'; exit 0; fi
  echo 'This test requires macOS.' >&2; exit 1
fi
if [[ "$mode" == --all || "$mode" == --native ]]; then
  bash scripts/compile-native.sh app "$work/native-app"
  echo 'Production native compilation PASS (macOS 13 deployment target)'
fi
if [[ "$mode" == --all || "$mode" == --ui ]]; then
  bash scripts/compile-native.sh ui-test "$work/ui-tests"
  "$work/ui-tests"
fi
