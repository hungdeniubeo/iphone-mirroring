<div align="center">

<img src="https://img.shields.io/badge/USB-iPhone%20Mirroring-18181B?style=for-the-badge&logo=apple&logoColor=white" alt="USB iPhone Mirroring">

# Unimirror

**Your iPhone. On your Mac. Over USB.**

A native macOS workspace for screen mirroring, device control and IPA management.

[![Release](https://img.shields.io/github/v/release/hungdeniubeo/iphone-mirroring?style=flat-square&color=2563eb)](https://github.com/hungdeniubeo/iphone-mirroring/releases/latest)
[![macOS](https://img.shields.io/badge/macOS-13%2B-555?style=flat-square&logo=apple)](#requirements)
[![Swift](https://img.shields.io/badge/Swift-native-F05138?style=flat-square&logo=swift&logoColor=white)](#build-from-source)
[![License](https://img.shields.io/github/license/hungdeniubeo/iphone-mirroring?style=flat-square)](LICENSE)

[**Download for Apple Silicon**](https://github.com/hungdeniubeo/iphone-mirroring/releases/latest) · [Installation](#installation) · [Documentation](docs/USER_GUIDE.md) · [Build status](https://github.com/hungdeniubeo/iphone-mirroring/actions)

</div>

---

## ✦ Overview

Unimirror combines native HEVC playback, mouse and keyboard input, device shortcuts, screen capture and local IPA management in one compact application. No browser, cloud relay or VNC viewer is required.

| | Feature | What it does |
| :---: | :--- | :--- |
| 🖥️ | Native mirroring | Aspect-correct HEVC playback over USB |
| ⌨️ | Device control | Mouse, keyboard, touch gestures and system shortcuts |
| 📐 | Adaptive window | Proportional resizing, landscape switching and Mini Mode |
| 🎬 | Capture | Device screenshots and HEVC screen recording with iPhone audio where supported |
| 📦 | IPA Installer | Install signed IPAs or sign compatible archives using a local Apple Development identity |
| 📱 | App Manager | Inspect installed apps, profile expiry, renewal and supported device tools |
| ⚡ | Performance | Smart Performance, Low Latency Mode and stream diagnostics |
| 🔒 | Local-first | USB transport, opt-in text clipboard and local file storage |

## Installation

1. Download `Unimirror-macos-arm64.zip` from the [latest successful release](https://github.com/hungdeniubeo/iphone-mirroring/releases/latest).
2. Extract it and move **Unimirror.app** to Applications or a writable `~/Applications` folder.
3. Open the app and connect one unlocked iPhone using a USB data cable.
4. Accept **Trust This Computer** and any required developer-service prompts. Enable Developer Mode if requested, then reconnect.

Existing installations under the exact legacy filename are migrated to `Unimirror.app` on launch when the destination is free. The internal app identity and local signing library remain unchanged. If an old pinned Dock shortcut remains, remove only that shortcut and pin the newly launched app.

### Requirements

- Apple Silicon Mac; macOS 13+ deployment target (packaged builds tested by CI on macOS 15).
- Compatible iPhone with the required CoreDevice display/HID services and developer disk image.
- Signing requires an Apple Development identity. New profiles require access to Apple services. The full build includes the experimental Apple Accounts client.

> [!NOTE]
> Device compatibility varies by iOS version. Releases are ad-hoc signed, not Apple-notarized. Review macOS Privacy & Security prompts before opening; do not disable Gatekeeper.

## Quick controls

| Action | Shortcut or control |
| :--- | :--- |
| Tap, drag, scroll | Mouse / trackpad |
| Home, Lock, App Switcher, Rotate | Control dock |
| Notifications, Settings, Network | System shortcut row |
| Screenshot | ⌘⇧S |
| Screen recording | ⌘⇧R |
| Copy / paste text | ⌘C / ⌘V |
| App Manager | ⌘⇧A |
| IPA Installer | ⌘⇧I |
| Resize proportionally | Drag a window edge or corner |
| Stream diagnostics | View → Stream Diagnostics |

## How it works

```mermaid
flowchart LR
    A[iPhone] <-->|USB| B[CoreDevice bridge]
    B -->|HEVC stream| C[Native macOS viewer]
    C -->|HID input| B
    C <-->|Text clipboard| B
```

The viewer uses native compressed-video presentation and a separate acknowledged HID channel. Bounded queues and keyframe recovery help prevent accumulated latency. Actual performance depends on the device and workload.

## IPA management

Use **Device → IPA Installer** to install an already-signed archive or sign an authorized, compatible IPA using your Apple Development identity. **Apple Accounts…** supports sign-in, Team selection and sign-out. The experimental login uses a third-party client and unofficial Apple services. Review [account setup](docs/USER_GUIDE.md#apple-accounts-preview) before use. Personal Team profiles typically expire after seven days.

**App Manager** provides installed-app search, profile expiry, eligible renewal, saved IPA management and supported device diagnostics. Choose the 24/48/72-hour Auto Renew window and view Renewal History from the Device menu. Enable Auto Renew separately for each eligible app.

Use the Unimirror menu-bar icon to turn on **Keep Auto Renew Running in Background**. Closing the main window then leaves Unimirror running. **Start with Main Window Hidden** avoids starting screen mirroring until you open the window. **Launch at Login** registers Unimirror with macOS; allow it in System Settings → General → Login Items if macOS requests approval. Auto Renew still requires an awake Mac and an already-trusted iPhone connected over USB. **Quit Unimirror** stops background checks.

See the [full user guide](docs/USER_GUIDE.md#quick-install-free-local-ipa-signing) for signing setup, limitations, renewal and recovery.

## Build from source

On macOS with Xcode / Command Line Tools and [uv](https://docs.astral.sh/uv/getting-started/installation/):

```sh
git clone https://github.com/hungdeniubeo/iphone-mirroring.git
cd iphone-mirroring
bash test.sh
bash build.sh
```

Use `bash build.sh --build-only` to build without launching. To run all tests, build, and verify both distribution archives locally, use `bash scripts/release-local.sh --build`. An authenticated maintainer on a clean, up-to-date `main` may explicitly publish with `bash scripts/release-local.sh --publish`; existing releases are not overwritten. CI checks native compilation, portable packaging and automated regression tests; physical-device compatibility still requires the [device QA checklist](tests/DEVICE_QA.md).

## Documentation & support

| Resource | Description |
| :--- | :--- |
| [User guide](docs/USER_GUIDE.md) | Full installation, controls, signing, troubleshooting and technical details |
| [Changelog](CHANGELOG.md) | Version history |
| [Releases](https://github.com/hungdeniubeo/iphone-mirroring/releases) | Published builds |
| [Issues](https://github.com/hungdeniubeo/iphone-mirroring/issues) | Bug reports and feedback |
| [Device QA](tests/DEVICE_QA.md) | Physical-device verification |

## License

[GPL-3.0](LICENSE) · [Third-party notices](THIRD_PARTY.md)

<div align="center">

Independent software for macOS. Not affiliated with Apple.

</div>


Upgrading from iPhoneMirror v2.1.x: the existing Update button remains compatible with the legacy-named release asset. The app display name changes to Unimirror; the existing bundle identifier, preferences, IPA Library and generated iOS bundle identifiers remain unchanged. For a fresh installation use the Unimirror-named ZIP.
