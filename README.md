# iPhoneMirror Unified

A compact macOS app for viewing and controlling a connected iPhone over USB. Native HEVC playback, keyboard and mouse input, hardware shortcuts, text clipboard sharing, and an integrated IPA app manager in one application. No browser or VNC viewer.

[Download for Apple Silicon](https://github.com/hungdeniubeo/iphone-mirroring/releases/latest) · [Build status](https://github.com/hungdeniubeo/iphone-mirroring/actions)

## Install

1. Download `iPhoneMirror-macos-arm64.zip` from a successful GitHub Release and extract it.
2. Move `iPhoneMirror Unified.app` to Applications (or a writable `~/Applications` folder), then open it.
3. Connect one unlocked iPhone using a USB data cable. Accept **Trust This Computer** and any developer-service setup prompts on your own device. The app waits for a USB device, prepares the required Developer Disk Image (DDI), and attempts to connect automatically. If Developer Mode is disabled, follow the on-device instructions, reboot, confirm the setting, and choose Reconnect.

The packaged app includes its Python runtime and USB bridge. Mirroring and installing already-signed IPAs do not require `uv`, Homebrew, Xcode or a Terminal. Quick Install needs Xcode with iOS support and a locally usable Apple Development signing identity; source builds are a separate developer workflow.

**Requirements:** Apple Silicon Mac; macOS 13 or newer is the viewer's deployment target, with packaged builds tested by CI on macOS 15. Supported iOS devices need the CoreDevice display/HID services exposed by the pinned upstream version. Developer Mode and a compatible mounted developer disk image may be required. Not every iOS version or device supports this protocol. Close other iPhone mirroring or capture sessions if they conflict. Releases use ad-hoc signing; they are not Apple-notarized. macOS may require you to review and approve the app in Privacy & Security before its first launch. Do not disable Gatekeeper.

## Controls

The main window has a rounded outer window frame with the native macOS title bar and traffic lights. The iPhone preview sits inside a centered, aspect-fit phone stage with a 1-point exterior bezel without a decorative phone shadow. The live image remains rectangular without added rounded clipping; the same viewport is used for touch mapping. A compact standby screen inside the frame shows connection and recovery guidance, using a portrait aspect before device metadata arrives and retaining the last known aspect during reconnect. The eight-button toolbar groups navigation (Home, Lock, App Switcher), screen tools (Rotate, Screenshot, Clipboard), and Sound / More. A compact second row adds Notifications, Settings and Network without increasing window width. The camera has neutral emphasis rather than a persistent accent color. Hover and press feedback and short animations respect Reduced Motion. Light/dark appearance, the USB status chip, Update, More (···), the connection screen and the saved window layout remain available. The compact portrait default is 294 × 760 logical points (clamped to display space), with a 265-point minimum width, 1-point bezel, 2-point screen inset and 1-point outer side padding. The native window edge replaces the extra colored outline, and the narrower dock retains all seven original controls, App Switcher and three system shortcuts. Version 2.1.10 uses a fresh saved-frame slot and fits a new, untouched portrait window to its first valid device geometry once; later user-resized frames are retained. Fit Window to iPhone uses the actual stage height. The window automatically switches to a wider landscape layout when the rendered video is landscape, including pre-rotated frames, and restores the preceding portrait frame when it returns to portrait. Automatic sizing respects manual resize lock, full screen, active sheets and live resizing; the portrait autosave is not overwritten by landscape. On small displays, aspect-fit and minimum control width may still require letterboxing rather than cropping. It adapts to smaller displays within the supported minimum size. Version 1.6.6 introduced a new saved-frame slot so the previous wider layout is not restored after updating. The live phone image is aspect-fit rather than stretched to fill the window. Window resizing is enabled by default on every launch. Drag an edge or corner immediately to scale width and height together while preserving the current window aspect ratio, without holding Shift. The saved frame is retained and full screen is available. To lock the current window size, turn off **View → Allow Window Resizing** after leaving full screen; resizing is enabled again the next time the app launches. **Fit Window to iPhone** remains an intentional programmatic resize. Full-screen mode uses a square outer backing.

| Action | Input |
| --- | --- |
| Tap / drag / scroll | Mouse or trackpad in the phone view |
| Home, Lock | Bottom control dock |
| App Switcher | Overlapping rectangles in the dock; swipe cards up manually to close (Face ID models) |
| Notification Center | Notifications shortcut |
| iPhone Settings | Settings shortcut |
| Wi-Fi / network switching / mobile data | Network shortcut opens Control Center; tap or hold the relevant iOS control |
| Full Wi-Fi off / LTE or 5G options | Settings, or Device menu → Wi-Fi / Cellular settings |
| Control Center on Home-button models | Device or More → Control Center — Home-button iPhone |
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
| Lock / unlock window size | View → Allow Window Resizing (on by default) |
| Fit window | View → Fit Window to iPhone |
| Stream metrics | View → Stream Diagnostics |
| Update | Header button or application menu |
| App Manager | Apps grid button, Device → App Manager… (⌘⇧A), or More (···) |
| IPA Installer | Package button, Device → IPA Installer… (⌘⇧I), or More (···) |

Clipboard sync is opt-in and currently text only. Device-side paste may require confirmation or a focused text field. Video and controls remain local; no cloud relay or VNC server is used. Enable **View → Play iPhone Audio on Mac** for supported devices (v1.9.0). Audio is opt-in, uses a separate authenticated PCM stream, and stops when the connection drops.

## Quick system controls (v2.0.3)

The labeled **Notifications**, **Settings** and **Network** shortcuts work on the connected iPhone, not the Mac. Notifications starts near the upper-left edge, and Network uses the upper-right edge. Both use separate device-orientation fencing and the same visible-touch transform as manual input. App Switcher sends a bottom-edge swipe and pauses at the center before release for Face ID models; swipe the desired cards up manually. The shortcuts send acknowledged HID input, not a guarantee that iOS opened a panel; Settings requests launch of the fixed system Settings app without terminating it. For Home-button iPhones, use the alternate Control Center gesture in Device or More. Availability depends on iOS, unlock state, system gesture access, and the developer service.

Network opens the actual iPhone Control Center: tap Wi-Fi or Cellular Data, or hold Wi-Fi to choose another network (the connectivity group may need expanding). To switch Wi-Fi fully off rather than temporarily disconnect, open Settings → Wi-Fi. To select LTE/4G versus 5G, use Settings → Cellular → Voice & Data where the carrier exposes it. The Wi-Fi and Cellular menu entries open Settings and show the navigation hint; they do not change network settings automatically. No guessed toggle coordinates, simulated radio state or unsupported private preference writes. USB remains the mirroring transport.

## Quick screenshots

Click the camera button or press **⌘⇧S** while a compatible iPhone is connected. The app requests a PNG from the active device's DVT screenshot service, not a capture of the Mac window. The original PNG is saved to `~/Pictures/iPhoneMirror` with a date and unique suffix. The View and More menus can copy the last screenshot explicitly, reveal it in Finder, or open the screenshot folder. No image is copied to the clipboard automatically, and nothing is uploaded. Capture requires a compatible DVT service; if it is unavailable or the phone disconnects, the app reports failure rather than saving an outdated preview. Protected content may be excluded by iOS. The PNG may differ in orientation or resolution from the streamed preview.

## Quick Install: free local IPA signing

Use **Device → IPA Installer…** (⌘⇧I) to open the separate installer. Its Install button is the default workflow for compatible, authorized, unencrypted IPAs. Every user uses their own Apple Account; do not distribute your account, certificates, private keys or device profiles with the Mac app.

### One-time signing setup

1. Install [Xcode](https://developer.apple.com/xcode/) for free, open it, finish first-launch setup and install iOS platform support compatible with your device. In **Xcode → Settings → Accounts**, sign in to your own Apple Account and select your **Personal Team**. Accept any Apple agreements in Xcode.
2. Under the team, open **Manage Certificates**, click **+**, and create an **Apple Development** certificate. If Xcode has already created a usable Apple Development identity in your Keychain, skip this step. No test app or manually created Xcode project is needed.
3. Connect one unlocked, trusted iPhone by USB and enable Developer Mode if required. In IPA Installer, click **Setup…**, choose your development team, then **Test Signing**. This signs and verifies a disposable executable using the selected key without installing anything. If macOS requests access, select **Always Allow** for `codesign` and that Apple Development private key. If only one usable team exists, the first Quick Install can also select it and run the access test after confirmation. Only the team and public certificate fingerprint are remembered; no passwords, private keys or Keychain access policies are stored or modified by the app. Keychain may request authorization again after locking, a certificate change, an OS update, or when Xcode uses another identity.

### Drop, confirm and install

- v2.1.9 Installer has an explicit **Rename IPA…** button after selecting an archive (works without a connected phone; protected managed originals cannot be renamed). Apple Account opens Xcode for account sign-in and 2FA; Team / Key selects and tests the local development identity. The detected USB iPhone appears above signing settings. Display name, exact optional Bundle ID, version and build can be edited before signing. Blank fields keep defaults; custom ID and automatic separate copy are mutually exclusive. Custom IDs cannot overwrite an app with an unverified or different signing identity. Version/build are written only into the temporary signing copy, and the managed original remains unchanged. Custom ID and version/build overrides are stored in the renewal record and reused during eligible managed re-signing; duplicates retain version/build but generate their own ID. Advanced manual signing/export and already-signed installation remain available. Apple Account credentials stay with Xcode, not iPhoneMirror. USB-only; not a full implementation of Sideloadly's proprietary authentication, tweak injection or other unsupported modes.

- Drop one IPA onto IPA Installer or click **Choose IPA…**. Review its options, click **Install**, then confirm **Sign & Install**. The app reads metadata, makes a private temporary copy, and checks supported executable layouts before contacting Apple.
- Quick Install derives a stable development bundle ID from your team and the original app's ID unless you explicitly provide a destination Bundle ID or request a separate copy. It selects a matching, unexpired Xcode development profile authorized for this iPhone and a locally usable signing identity. If none is available, it builds a fixed temporary iOS project using Xcode automatic signing (`xcodebuild -allowProvisioningUpdates -allowProvisioningDeviceRegistration`). Apple creates the matching App ID, device registration and profile as needed. That temporary project is never run or installed on the phone. Xcode uses its own signed-in account; no password, private key export, authentication token or 2FA code is collected by iPhoneMirror.
- The app signs the temporary IPA using the Apple Development identity and profile, verifies the signature and entitlements, rechecks the USB device, and installs over verified USB. The original file is untouched; no manual output filename is needed. The temporary copy is deleted. It will not install after a signing or transfer failure and will not automatically retry a mutation. An already installed copy with the same derived ID may be replaced. A changed bundle ID can affect app capabilities or data access.
- App Store encrypted executables, unsupported nested apps/extensions or other unsupported embedded code are refused. If original entitlements are unavailable to your team, the default is to refuse; explicitly enable **Allow removing unsupported capabilities** only if you accept possible loss of features. No DRM removal or bypass of iOS verification.
- Free Personal Team profiles expire after 7 days. Leave **Save original for renewal** checked in IPA Installer to archive the original on this Mac. Apple limits installed apps per device and registered IDs/devices. Use Renew or Renew All to refresh compatible development profiles directly; a saved original is the fallback and remains necessary for Duplicate. Optional Auto Renew works only while iPhoneMirror is open and the trusted iPhone is connected. See [Apple's developer account overview](https://developer.apple.com/help/account/basics/about-your-developer-account/). Xcode and Apple services must be available when new provisioning is required. The signing access test moves the initial Keychain authorization into setup. Quick Install prefers the tested key when its profile permits it; another key or Apple/Xcode/device authorization can still require confirmation. This is personal development signing, not App Store distribution.

### Advanced and installed apps

Use **Advanced… → Sign IPA with profile…** for a manual local signed copy (choose a `.mobileprovision`, matching bundle ID and new output filename). Profiles are usually in `~/Library/Developer/Xcode/UserData/Provisioning Profiles` or `~/Library/MobileDevice/Provisioning Profiles`. **Advanced… → Install already-signed IPA…** installs the selected IPA without resigning it. The developer-package setting only controls that manual install mode; it is not a signing bypass. The main Install button installs the manual signed copy directly after a successful manual signing operation.

Transfer is local over USB. The installer writes the selected signed archive in bounded chunks via AFC, reads back the staged archive and compares SHA-256 and size before requesting installation. This takes longer than a one-way transfer but detects corrupt or incomplete staging. iOS then verifies signature and provisioning. IPA inputs are limited to 2 GiB, with archive expansion and metadata limits. Missing profile or CodeResources indicators are warnings, not complete signature verification. A verified-transfer `ApplicationVerificationFailed` or `0xe8008001` means that iOS rejected verification even though the staged archive matched the input.

Refresh after switching phones. Search installed user apps by name, bundle ID or version. In v1.6.8, **Profile expiry** displays remaining full days (or `<1 day` / `Expired`) and the expiration date of an unambiguous matching on-device provisioning profile. Hover for the exact local date and time. Green means over three days, orange means three days or less, and red means expired. Refresh rereads the device over USB. `Unknown` means a matching profile could not be established, including Store apps, unsupported devices, missing metadata or conflicting profiles. The countdown is not a certificate validity, revocation, or TestFlight check; it does not renew profiles. Select an app and choose **Remove…**; confirmation identifies the device and exact bundle, and removal may permanently erase local data. For provisioning/signing/installation failures, read the original error or choose **Error Details… → Copy Error**. Refresh after an ambiguous failure; no automatic retry.

The device panel also reports the product model identifier, iOS version, Developer Mode, battery and storage where the device exposes those fields. All installation operations re-check the expected USB device identity. The automatic DDI preparation uses the pinned upstream `mounter auto-mount` command without replacing an existing image or automatically changing security settings. The first setup may need an Internet connection for Apple's developer services. Reconnect starts a new USB session and reselects the currently attached device.

## IPA library and desktop tools (v1.7.0)

- Quick Install optionally saves the original archive locally in `~/Library/Application Support/iPhoneMirror Unified/IPA Library` (one current archive per device and derived bundle ID). It does not upload the archive. Open **IPA Library…** in App Manager to manage the files. Existing apps installed before this feature need a new successful Quick Install with the original IPA saved.
- **Renew** (v2.1.3+, refined in v2.1.8) first tries a profile-only refresh over the existing trusted USB connection, including development apps installed by another tool. No original IPA is required if the installed exact App ID, development team, compatible capabilities and original certificate set can be matched to a usable local Apple Development identity. Xcode must provide a strictly newer compatible profile. Installed-app metadata may report wildcard or non-profile entitlements; v2.1.4 no longer rejects those using the fresh-IPA signing validator. Exact App ID/team, unchanged grants, device authorization, extension checks and readback remain required. v2.1.8 treats the profile certificate list as an authorization set: additional certificates are accepted if the original possible signing certificates remain covered. If InstallationProxy supplies an exact certificate fingerprint matching the original profile, only that signer needs to remain covered; a certificate name, team ID, or local IPA record alone is not treated as proof. Without exact evidence, all possible original signers must be preserved. The refreshed expiry stays visible when older compatible profiles are also present. A genuinely missing signer still needs a compatible profile or an eligible re-signing workflow. The app installs only that Apple-issued profile using misagent, verifies its UUID and expiry by reading the phone again, and leaves the executable, data and old profiles alone. Equivalent matching profiles show the newest authorization; the countdown does not prove the app launches or a certificate has not been revoked. If preflight fails, the matching saved IPA is a fallback (same version, hash, original identifier and certificate); never automatically reinstall after any profile installation attempt or uncertain ACK. Renew All confirms its batch, runs serially and stops on first failure. A missing key, unsupported extension/capability, Apple quota or unavailable newer profile can prevent renewal. Setup Xcode with the original signing account. No uninstall or automatic retry. v2.1.5 also searches bounded local Sideloadly-named cache folders, direct cached IPAs and recovered IPAs for a newer matching embedded profile; it never installs an unverified external cached executable. Xcode's cache is checked again after a provisioning/build failure. Normal Renew starts immediately without a confirmation dialog. When a newer compatible profile is not cached, direct renewal temporarily moves only stale exact-family local provisioning profiles into `~/Library/Application Support/iPhoneMirror Unified/Profile Cache Backups`, then requests a fresh profile through Xcode (Apple's documented cache-refresh method). Originals are restored without overwriting files Xcode creates; if a process is interrupted or a replacement conflicts, the original bytes and recovery journal remain in that folder. No device profile or signing certificate is removed. Xcode can still return an unchanged profile; in that case the app reports an unchanged expiry, retains the single-app row, skips redundant IPA signing and never claims renewal succeeded. Only after Xcode fails to provision and misplaced IPA files are found (without a login rejection), manual Renew offers permission to move valid archives into `~/Library/Application Support/iPhoneMirror Unified/Recovered IPAs` before requesting a profile. No profiles are removed and automatic renewal never moves files. Managed IPA fallback does not blindly repeat a failed profile request. The scrollable error dialog prioritizes actual Xcode error lines. A rejected Apple login stops renewal without attempting a redundant IPA fallback. Open Xcode from the dialog, sign in again under Settings → Accounts with the original signing account, then click Renew; single-app preflight failures keep the app row visible. Auto Renew remains opt-in and due within 24 hours, does not open modal dialogs, and pauses further automatic attempts on that device for the current app session after a login rejection until manual renewal succeeds.
- Filter the installed list by known profile, near-expiration, expired, or saved IPA; choose Expiry order for ascending dates. **Device → IPA Expiry Notifications** requests macOS notification permission and checks the connected iPhone periodically while iPhoneMirror is open. It is not a background service when the app is closed.
- **View → Mini Mode** hides chrome, **Live Performance Stats** shows measured receive rate, bitrate, queue and HID ACK (not end-to-end latency), and **Edit Last Screenshot in Preview** opens the original captured PNG in macOS Preview for editing. Use the View menu again to exit Mini Mode.

## Screen recording with iPhone audio (v2.0.1)

Choose **View → Start Screen Recording** (⌘⇧R). The original compressed HEVC stream is written to a local MP4 under `~/Movies/iPhoneMirror` on a separate bounded writer. The recording begins on a keyframe and ends at a manual stop, stream interruption, format/orientation change, disk backlog or one-hour limit. This is the coded video feed, not a capture of the Mac window; the source may contain padding. Recording automatically subscribes to the iPhone's 48 kHz stereo audio feed, even when Mac playback is disabled. Audio is encoded to AAC on a separate bounded queue and combined with the original HEVC video in the same MP4 without re-encoding video. It does not capture the Mac microphone, Mac system sounds or click overlays. Synchronization uses host arrival times (the bridge does not provide a shared device timestamp); device-dependent delay and gaps are possible. If audio is unavailable or cannot be combined, the app reports that explicitly and preserves the video, with a separate audio file when available. Show Last Recording in Finder opens the completed file. App Manager also attempts bounded iOS icon retrieval (up to 32 apps, generic fallback) and shows battery charging state where supported.

## Device tools (v1.9.0)

- In App Manager, **More… → Camera Roll Files…** browses the exposed DCIM folder read-only. Select an app and choose **Shared Documents of Selected App…** to browse, download or upload files when iOS permits file sharing. Uploads get a unique name and are verified by readback; downloads require a new filename. No deletion, arbitrary sandbox access, overwrite or unsupported file type bypass.
- **More… → Live Device Logs…** displays up to 30 seconds or 600 matching lines in a local selectable window. Logs are not saved automatically or uploaded. Battery status refreshes each minute while the manager is visible and idle.
- **View → Low Latency Mode** limits the render queue more aggressively (may skip more frames), with the balanced default unchanged. **Play iPhone Audio on Mac** subscribes to the pinned service's 48 kHz stereo PCM feed. Recording captures the iPhone audio independently of this playback toggle.

## Touch gestures and shortcuts (v2.0.0)

- **Device → Record Touch Gestures** captures manual taps and drags (not keyboard, clipboard, scroll wheel or passwords) in memory. Stop recording, return to the expected device screen, then choose **Play Recorded Touch Gestures…** and confirm a single replay. Same connection and geometry only, bounded to 120 seconds/1024 events; any manual input, focus loss or connection change cancels playback. A disconnect clears the recording. Use only on apps and workflows you are authorized to test.
- **iPhoneMirror Unified → Keyboard Shortcuts…** configures Command-Option-letter/number shortcuts for Home, Lock, Rotate, Screenshot, Recording and App Manager. Blank fields preserve the original defaults; duplicates are rejected.
- The app is intentionally USB-only and connects to one trusted iPhone. No wireless or simultaneous multi-device mode is planned.

## IPA Installer & App Manager (2.1.1)

Two separate native sheets share a single guarded device-operation coordinator. IPA Installer offers drag-and-drop or Choose IPA, a pencil to rename the actual local file (keeps `.ipa`, no overwrite or managed-archive edits), selected USB device, Xcode signing setup, optional app display name, separate-copy installation, saved-original and opt-in Auto Renew options. Choose Advanced for signing/export with an authorized provisioning profile and its exact Bundle ID or installing an already-signed IPA. Automatic signing uses the existing stable generated ID or a fresh clone ID, not an arbitrary user-supplied ID. App display name changes only in the temporary signing copy and is retained in the renewal record; local filename rename does not change the installed name. Auto Renew enrols the exact installed bundle only after a successful saved install. App Manager retains renew, duplicate, backup, crash logs, performance and a selected-app detail card with Copy ID and More device tools. No Apple password collection, wireless signing or tweak injection.

## App Manager 2.1.0

The App Manager dashboard keeps device status, selected-app details, searchable apps, renewal buttons and profile counters together. v2.1.3 adds restrained light/dark cards, subtle borders and shadows, clear primary Renew actions, row and button hover, and a profile-only renewal status. v2.1.4 centers icon-and-label groups in all manager action buttons, including inline Renew, while preserving their hover and disabled states. Signing and installation are in the separate IPA Installer. Select an app to enable its **Auto Renew** checkbox (off by default, per device and bundle). When iPhoneMirror is open, connected and idle, it checks for known profiles due within 24 hours and attempts renewal once for each expiry, using the existing exact identity and newer-profile checks. Apple may decline a later profile; retry manually if needed. No renewal while closed. Disable the checkbox to stop future automatic attempts.

**Duplicate…** installs a saved original as a separate derived bundle with fresh data and a separate renewal record. Apple app-ID/device limits and entitlement restrictions still apply. **App Data Backup…** exports only Documents exposed by iOS File Sharing to a local ZIP (maximum 2 GiB/2,000 items); Restore Missing Files checks the same device, app, version, archive paths and hashes before writing. It refuses existing files, not a full device/app backup. Close the iPhone app before copying. An interrupted restore can be partial. **Crash Logs…** browses a bounded read-only list, previews up to 256 KiB or exports supported reports up to 32 MiB. Reports may include private details. **Performance Monitor…** switches the right-hand workspace of App Manager to a dedicated live process table with CPU/RAM summary cards; Back to Apps restores the app list. It reads process CPU (% of one core) and physical memory footprint over the active USB developer session, refreshing every five seconds while open; unsupported metrics stay unavailable. No new network transport or multi-device mode.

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

The display path does not transcode video to JPEG or send BGRA framebuffers through VNC. The app aims to avoid accumulated latency by limiting pending frames, recovering at valid HEVC keyframes, requesting keyframes at a bounded rate, and presenting a stable, aspect-correct standby screen during reconnect. An idle heartbeat is separate from video frames; upstream RTCP liveness determines whether the device is actually silent. A complete-record heartbeat watchdog (20 seconds without any record) and bounded device-pause/keyframe recovery distinguish a silent transport from a static screen. Input failures discard pending actions and trigger automatic stream recovery. A dedicated HID HTTP connection pool isolates control acknowledgements from long clipboard polls and diagnostics. Controls remain disabled until a fresh picture and a successful release-all acknowledgement. Persistent failures escalate to a single bridge restart with capped exponential backoff (up to 60 seconds), after a 45-second startup/recovery grace period; setup-required failures still ask for user action. Restart waits for the previous process to exit and defers new bridge startup during a device operation. The Mac's live-stream activity reduces App Nap without disabling sleep. Stream Diagnostics includes the last recovery reason and recovery counters. No zero-latency or 60 FPS guarantee is made: iOS capture resolution, bitrate, frame cadence and USB performance are device-controlled. The status bar reports received and submitted frames, not measured glass-to-glass latency.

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

Run `bash test.sh` before publishing a build. It discovers all Python regression tests and runs independently reported Swift protocol cases. Set `PYTHON_BIN` to a Python 3.13 executable if needed. Use `bash test.sh --portable`, `--native`, or `--ui` to isolate the portable suite, production native compilation, or AppKit checks. CI uses the same macOS 13 deployment target and source list for the production and UI builds, and verifies the downloaded artifact checksum before publication. The automated suite includes invalid and unauthenticated requests, Unicode clipboard failures, touch and keyboard ordering, media queue overflow, idle heartbeats, fragmented and malformed HEVC records, rotated coordinates, and version ordering. CI also builds the fixed provisioning project unsigned for the generic iOS device destination, with no Apple Account or provisioning flags, before native packaging. On macOS it additionally compiles and exercises the real AppKit view tree in light and dark appearance at multiple window sizes, without starting the USB bridge. GitHub Actions must pass these checks and the portable build verification before publishing.

These tests do not establish device compatibility, actual visual fidelity, hardware decoding, or measured glass-to-glass latency. Use the [real-device checklist](tests/DEVICE_QA.md) for those checks.

## Troubleshooting

- **No device:** unlock and trust the phone, use a USB data cable, connect only one device, enable any required developer services, and close competing mirroring applications.
- **Brief freezes:** open Stream Diagnostics and note RX, Enqueue, Video Q, Skipped and HID wait/ACK. A static screen may legitimately stop producing frames. Reconnect if a session fails to recover.
- **Repeated crashes:** use Reconnect or open the bridge log from More (···). The local log is `~/Library/Logs/iPhoneMirrorUnified.log`. Review and redact device identifiers before sharing logs.
- **No update:** wait for a successful release build; source-only commits do not install automatically.

## License

GPL-3.0. See [LICENSE](LICENSE) and [THIRD_PARTY.md](THIRD_PARTY.md). Independent software, not an Apple product.
