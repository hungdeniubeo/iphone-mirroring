# iPhoneMirror Unified

A compact macOS app for viewing and controlling a connected iPhone over USB. Native HEVC playback, keyboard and mouse input, hardware shortcuts, and text clipboard sharing in one window. No browser or VNC viewer.

[Download for Apple Silicon](https://github.com/hungdeniubeo/iphone-mirroring/releases/latest) · [Build status](https://github.com/hungdeniubeo/iphone-mirroring/actions)

## Install

1. Download `iPhoneMirror-macos-arm64.zip` from a successful GitHub Release and extract it.
2. Move `iPhoneMirror Unified.app` to Applications (or a writable `~/Applications` folder), then open it.
3. Connect one unlocked iPhone using a USB data cable. Accept **Trust This Computer** and any developer-service setup prompts on your own device. The app waits for a USB device and attempts to connect automatically.

The packaged app includes its Python runtime and USB bridge. It does not require `uv`, Homebrew, Xcode or a Terminal at runtime. Source builds are a separate developer workflow.

**Requirements:** Apple Silicon Mac; macOS 13 or newer is the viewer's deployment target, with packaged builds tested by CI on macOS 15. Supported iOS devices need the CoreDevice display/HID services exposed by the pinned upstream version. Developer Mode and a compatible mounted developer disk image may be required. Not every iOS version or device supports this protocol. Close other iPhone mirroring or capture sessions if they conflict. Releases use ad-hoc signing; they are not Apple-notarized. macOS may require you to review and approve the app in Privacy & Security before its first launch. Do not disable Gatekeeper.

## Controls

The main window has a compact bottom dock, native light/dark appearance, a USB status chip and a dedicated Update button. Advanced controls and stream diagnostics are available from the More (···) menu, keeping the phone screen clear. A connection screen appears until the first live image; reconnects retain the last picture when available. The new layout uses its own saved window frame to avoid inheriting oversized windows from older versions.

| Action | Input |
| --- | --- |
| Tap / drag / scroll | Mouse or trackpad in the phone view |
| Home, Lock, Volume ±, Mute, Siri | Bottom control dock |
| Rotate or swipe | More (···) menu |
| Copy / paste text | ⌘C / ⌘V in the phone view |
| Push / Pull / Type Unicode | Clipboard menu |
| Keep above other windows | Pin or More (···) |
| Retry a connection | Reconnect (header) |
| Fit window | View → Fit Window to iPhone |
| Stream metrics | View → Stream Diagnostics |
| Update | Header button or application menu |

Clipboard sync is opt-in and currently text only. Device-side paste may require confirmation or a focused text field. Video and controls remain local; no cloud relay or VNC server is used. Audio playback on the Mac is not implemented.

## Updates

Click **Update** to check this repository's latest stable Release. If a newer matching build exists, approve **Download & Install**. The updater checks the release asset's SHA-256 digest, bundle identifier, version, architecture metadata and macOS code signature before replacing the app and relaunching it. The previous bundle and installer log are retained in a hidden `.iPhoneMirror-update-*` folder beside the app for manual rollback. Remove old backups only after verifying the new version. Install the app in a writable location; app translocation or a read-only disk image will prevent self-updates.

The updater trusts GitHub HTTPS and this repository's release metadata. SHA-256 is an integrity check, not proof of publisher identity; ad-hoc signatures are not a substitute for Developer ID signing, notarization or a dedicated signed update feed. No automatic installation from arbitrary Git commits or dependency upgrades. New versions must be published as releases.

## Design

```text
iPhone HEVC / USB
        │
CoreDevice bridge ── bounded, authenticated loopback HTTP
        │
AVSampleBufferDisplayLayer (compressed HEVC)
        │
Native AppKit window

Mouse / keyboard → independent HID channel → iPhone
Clipboard        → separate pasteboard channel → iPhone
```

The display path does not transcode video to JPEG or send BGRA framebuffers through VNC. The app aims to avoid accumulated latency by limiting pending frames, recovering at valid HEVC keyframes, requesting keyframes at a bounded rate, and retaining the previous image during reconnect. An idle heartbeat is separate from video frames; upstream RTCP liveness determines whether the device is actually silent. USB bridge restarts are capped and backed off. No zero-latency or 60 FPS guarantee is made: iOS capture resolution, bitrate, frame cadence and USB performance are device-controlled. The status bar reports received and submitted frames, not measured glass-to-glass latency.

## Build from source

On a Mac with Xcode/Command Line Tools and [uv](https://docs.astral.sh/uv/getting-started/installation/):

```sh
git clone https://github.com/hungdeniubeo/iphone-mirroring.git
cd iphone-mirroring
bash test.sh
bash build.sh
```

`bash build.sh --build-only` builds without launching. Portable builds copy a relocatable Python 3.13 distribution and install `pymobiledevice3==11.64.0` into the app. The bridge verifies the pinned upstream source at build time and after relocation. `bash build.sh --dev` uses the local uv environment instead, for development only. `--kernel` launches against an existing supported kernel tunnel (advanced, not required by the default userspace path).

The GitHub Actions workflow builds an arm64 ZIP, checks its extracted runtime and code signature, and publishes a new Release when the version in `Info.plist` changes on `main`. A failed build does not publish a release. Bump the three-part version, update the changelog, and commit to publish an update. No physical iPhone is available to CI; real-device tests remain necessary.

## Quality gates

Run `bash test.sh` before publishing a build. It discovers all Python regression tests and runs independently reported Swift protocol cases. Set `PYTHON_BIN` to a Python 3.13 executable if needed. Use `bash test.sh --portable`, `--native`, or `--ui` to isolate the portable suite, production native compilation, or AppKit checks. CI uses the same macOS 13 deployment target and source list for the production and UI builds, and verifies the downloaded artifact checksum before publication. The automated suite includes invalid and unauthenticated requests, Unicode clipboard failures, touch and keyboard ordering, media queue overflow, idle heartbeats, fragmented and malformed HEVC records, rotated coordinates, and version ordering. On macOS it additionally compiles and exercises the real AppKit view tree in light and dark appearance at multiple window sizes, without starting the USB bridge. GitHub Actions must pass these checks and the portable build verification before publishing.

These tests do not establish device compatibility, actual visual fidelity, hardware decoding, or measured glass-to-glass latency. Use the [real-device checklist](tests/DEVICE_QA.md) for those checks.

## Troubleshooting

- **No device:** unlock and trust the phone, use a USB data cable, connect only one device, enable any required developer services, and close competing mirroring applications.
- **Brief freezes:** open Stream Diagnostics and note RX, Enqueue, Video Q, Skipped and HID wait/ACK. A static screen may legitimately stop producing frames. Reconnect if a session fails to recover.
- **Repeated crashes:** use Reconnect or open the bridge log from More (···). The local log is `~/Library/Logs/iPhoneMirrorUnified.log`. Review and redact device identifiers before sharing logs.
- **No update:** wait for a successful release build; source-only commits do not install automatically.

## License

GPL-3.0. See [LICENSE](LICENSE) and [THIRD_PARTY.md](THIRD_PARTY.md). Independent software, not an Apple product.
