# 1.2.0

- Redesigned native window: centered portrait video, compact grouped icon dock, connection status chip and clean light/dark chrome.
- Added a dedicated first-connection screen and moved advanced actions, rotation, swipe, logs and metrics into More; full diagnostics remain available.
- Preserved keyboard, touch, scroll, clipboard, device commands, native HEVC, USB recovery and the release updater. No change to the video or HID pipeline.
- New saved window layout; use View → Fit Window to iPhone to fit a different aspect ratio.

This is a UI-focused update. macOS CI must build and verify the distributable before it is published; real-device testing is still required.

# 1.1.0

- Compact single-window AppKit interface, native icon, grouped hardware controls, saved window frame and a visible Update button.
- Portable Apple Silicon app build with a bundled Python 3.13 runtime and pinned USB bridge. No Python, uv or Terminal required for a successfully packaged release.
- Release updater checks only stable releases from this repository, verifies SHA-256, bundle identity, version and code signature, asks before replacing the app and retains a rollback copy.
- USB wait at startup, capped bridge restart backoff, bounded HEVC subscriber queue, preserved control records, idle heartbeats and keyframe recovery without intentionally reducing source resolution.
- macOS CI builds, verifies an extracted portable ZIP and publishes new version numbers after successful tests.

The release is ad-hoc signed unless a separate Developer ID is configured. Real-device latency and compatibility require testing on a connected iPhone. Audio playback is not included.
