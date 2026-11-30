# iPhoneMirror Unified

A compact macOS app for viewing and controlling a connected iPhone over USB. Native HEVC playback, keyboard and mouse input, hardware shortcuts, text clipboard sharing, and an integrated IPA app manager in one application. No browser or VNC viewer.

[Download for Apple Silicon](https://github.com/hungdeniubeo/iphone-mirroring/releases/latest) · [Build status](https://github.com/hungdeniubeo/iphone-mirroring/actions)

## Install

1. Download `iPhoneMirror-macos-arm64.zip` from a successful GitHub Release and extract it.
2. Move `iPhoneMirror Unified.app` to Applications (or a writable `~/Applications` folder), then open it.
3. Connect one unlocked iPhone using a USB data cable. Accept **Trust This Computer** and any developer-service setup prompts on your own device. The app waits for a USB device, prepares the required Developer Disk Image (DDI), and attempts to connect automatically. If Developer Mode is disabled, follow the on-device instructions, reboot, confirm the setting, and choose Reconnect.

The packaged app includes its Python runtime and USB bridge. It does not require `uv`, Homebrew, Xcode or a Terminal at runtime. Source builds are a separate developer workflow.

**Requirements:** Apple Silicon Mac; macOS 13 or newer is the viewer's deployment target, with packaged builds tested by CI on macOS 15. Supported iOS devices need the CoreDevice display/HID services exposed by the pinned upstream version. Developer Mode and a compatible mounted developer disk image may be required. Not every iOS version or device supports this protocol. Close other iPhone mirroring or capture sessions if they conflict. Releases use ad-hoc signing; they are not Apple-notarized. macOS may require you to review and approve the app in Privacy & Security before its first launch. Do not disable Gatekeeper.

## Controls

The main window has a rounded outer window frame with the native macOS title bar and traffic lights. The iPhone preview remains rectangular, with no additional rounded clipping, border, scaling or change to touch mapping. The seven-button toolbar groups navigation (Home, Lock), screen tools (Rotate, Screenshot, Clipboard), and Sound / More. The centered camera has neutral emphasis rather than a persistent accent color. Hover and press feedback and short animations respect Reduced Motion. Light/dark appearance, the USB status chip, Update, More (···), the connection screen and the saved window layout remain available. Full-screen mode uses a square outer backing.

| Action | Input |
| --- | --- |
| Tap / drag / scroll | Mouse or trackpad in the phone view |
| Home, Lock | Bottom control dock |
| Volume ±, Mute | Sound button or Device menu |
| Siri | More or Device menu |
| Rotate right | Rotate button in dock |
| Rotate left / swipe | More (···) menu |
| Capture iPhone screenshot | Camera button or ⌘⇧S |
| Copy / reveal last screenshot; open folder | View or More (···) |
| Copy / paste text | ⌘C / ⌘V in the phone view |
| Push / Pull / Type Unicode | Clipboard menu |
| Keep above other windows | Pin or More (···) |
| Retry a connection | Reconnect (header) |
| Fit window | View → Fit Window to iPhone |
| Stream metrics | View → Stream Diagnostics |
| Update | Header button or application menu |
| Apps & device management | Apps grid button, Device → Apps & Device… (⌘⇧A), or More (···) |

Clipboard sync is opt-in and currently text only. Device-side paste may require confirmation or a focused text field. Video and controls remain local; no cloud relay or VNC server is used. Audio playback on the Mac is not implemented.

## Quick screenshots

Click the camera button or press **⌘⇧S** while a compatible iPhone is connected. The app requests a PNG from the active device's DVT screenshot service, not a capture of the Mac window. The original PNG is saved to `~/Pictures/iPhoneMirror` with a date and unique suffix. The View and More menus can copy the last screenshot explicitly, reveal it in Finder, or open the screenshot folder. No image is copied to the clipboard automatically, and nothing is uploaded. Capture requires a compatible DVT service; if it is unavailable or the phone disconnects, the app reports failure rather than saving an outdated preview. Protected content may be excluded by iOS. The PNG may differ in orientation or resolution from the streamed preview.

## Install IPA and manage apps

1. Open **Device → Apps & Device…** (or the More menu). The two-column sheet shows device information and IPA installation beside a searchable installed-app list. Refresh after switching phones. Search by name, bundle identifier or version; app symbols are generic, not retrieved app artwork.
2. Drag one `.ipa` onto the file area, or click **Choose IPA…**. Review its name, bundle identifier, version, size, and whether an embedded provisioning profile is present.
3. Choose the developer package type if appropriate for your existing signature. Click **Install**, review the target iPhone and confirm. Transfer is local over USB. App Manager writes the original IPA in bounded chunks via AFC, reads back the staged archive and compares SHA-256 and size before requesting installation. This takes longer than a one-way transfer but detects corrupt or incomplete staging; no automatic retry or fallback is attempted. iOS then verifies the signature and provisioning. IPA inputs are limited to 2 GiB, with archive expansion and metadata limits.
4. Select a user app and choose **Remove…** to uninstall it. Confirm carefully: removing an app may permanently erase its local data. Refresh after any ambiguous error rather than automatically repeating a change.

**Free local IPA signing.** Choose **Sign IPA…** to sign a separate copy of an unencrypted app you are authorized to sign, using an Apple-issued iOS development provisioning profile and its matching Apple Development identity in your Mac's Keychain. This does not bypass iOS signature checks. A paid developer membership is not required for a compatible Personal Team profile. No account password, verification code, private-key export, or network signing service is used by iPhoneMirror. iOS remains the final authority on installation. The app does not create or automatically renew profiles.

### Set up signing with a free Apple Account

1. Install [Xcode](https://developer.apple.com/xcode/) from Apple, open Xcode → Settings → Apple Accounts, and sign in directly with your Apple Account. Select your Personal Team (free).
2. Create a simple iOS App project for personal testing. In its target's Signing & Capabilities, enable Automatically manage signing, select your Personal Team, and choose a unique bundle identifier you control (for example `com.example.personaltest`). Choose the connected, unlocked iPhone as the run destination, and Run to let Xcode register the device and create a development profile. Use an Xcode version compatible with the device's iOS. This test app uses one of the Personal Team app slots; if no longer needed, remove it from the device.
3. Open App Manager, Refresh, choose an authorized IPA and click **Sign IPA…**. The profile picker opens the first available Xcode profile directory (`~/Library/Developer/Xcode/UserData/Provisioning Profiles` for Xcode 16+, or `~/Library/MobileDevice/Provisioning Profiles` for older Xcode). Pick the `.mobileprovision` created for your test app/device; enter its exact bundle identifier. A changed identifier creates a separate app identity and may break features or access to existing app data. Keep the same authorized identifier for subsequent refreshes.
4. Save the signed copy under a new filename, then click **Install**. The original IPA is never overwritten. iPhoneMirror checks profile expiry, authorized device, bundle ID, matching Keychain identity and allowed entitlements, signs supported libraries/frameworks and the app with Apple's `codesign`, verifies the local result and retains the verified USB transfer path. It refuses encrypted executables, nested apps/extensions requiring separate profiles, unsupported embedded code, unsafe archive paths and unsupported capabilities by default. An explicit opt-in permits dropping unsupported entitlements; affected features may stop working. Not every third-party IPA can be re-signed or launched.
5. Free Personal Team profiles expire after 7 days; Apple limits this workflow to 3 installed apps per device. Renew the profile by building your project on the phone in Xcode, then sign the original IPA with the fresh profile and reinstall. See [Apple's account overview](https://developer.apple.com/help/account/basics/about-your-developer-account/) and [physical-device signing guide](https://developer.apple.com/documentation/Xcode/running-your-app-on-simulated-or-physical-devices). Automatic Apple Account login, registration, profile creation and renewal in iPhoneMirror are not implemented.

The profile and CodeResources indicators are metadata, not proof that a signature is valid. If either is absent, the installation confirmation includes a warning. A verified-transfer error with `ApplicationVerificationFailed` or `0xe8008001` means the staged archive matched the input but iOS rejected verification. If signing or installation fails, read the original error or select **Error Details… → Copy Error**. No automatic retry or capability removal. Refresh after a failed or interrupted installation.

The device panel also reports the product model identifier, iOS version, Developer Mode, battery and storage where the device exposes those fields. All installation operations re-check the expected USB device identity. The automatic DDI preparation uses the pinned upstream `mounter auto-mount` command without replacing an existing image or automatically changing security settings. The first setup may need an Internet connection for Apple's developer services. Reconnect starts a new USB session and reselects the currently attached device.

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

The GitHub Actions workflow builds an arm64 ZIP, checks its extracted runtime and code signature, and publishes a new Release when the version in `Info.plist` changes on `main`. A failed build does not publish a release. Bump the three-part version, update the changelog, and add a matching `releases/vX.Y.Z.md` file (the first heading is the release title; the rest is its description). Commit to publish an update. The release job uses the matching notes only, not the entire changelog. No physical iPhone is available to CI; real-device tests remain necessary.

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
