# iPhoneMirror Unified — User Guide

A compact macOS app for viewing and controlling a connected iPhone over USB. Native HEVC playback, keyboard and mouse input, hardware shortcuts, text clipboard sharing, and an integrated IPA app manager in one application. No browser or VNC viewer.

[Download for Apple Silicon](https://github.com/hungdeniubeo/iphone-mirroring/releases/latest) · [Build status](https://github.com/hungdeniubeo/iphone-mirroring/actions)

## Install

1. Download `Unimirror-macos-arm64.zip` from a successful GitHub Release and extract it.
2. Move `Unimirror.app` to Applications (or a writable `~/Applications` folder), then open it.
3. Connect one unlocked iPhone using a USB data cable. Accept **Trust This Computer** and any developer-service setup prompts on your own device. The app waits for a USB device, prepares the required Developer Disk Image (DDI), and attempts to connect automatically. If Developer Mode is disabled, follow the on-device instructions, reboot, confirm the setting, and choose Reconnect.

The packaged app includes its Python runtime and USB bridge. Mirroring and installing already-signed IPAs do not require `uv`, Homebrew, Xcode or a Terminal. Quick Install requires a usable Apple Development identity. The full build can request new profiles using the experimental Apple Accounts client. Source builds still need macOS build tools.

**Requirements:** Apple Silicon Mac; macOS 13 or newer is the viewer's deployment target, with packaged builds tested by CI on macOS 15. Supported iOS devices need the CoreDevice display/HID services exposed by the pinned upstream version. Developer Mode and a compatible mounted developer disk image may be required. Not every iOS version or device supports this protocol. Close other iPhone mirroring or capture sessions if they conflict. Releases use ad-hoc signing; they are not Apple-notarized. macOS may require you to review and approve the app in Privacy & Security before its first launch. Do not disable Gatekeeper.

## Controls

The main window has a rounded outer window frame with the native macOS title bar and traffic lights. The iPhone preview sits inside a centered, aspect-fit phone stage with a 1-point exterior bezel without a decorative phone shadow. The live image remains rectangular without added rounded clipping; the same viewport is used for touch mapping. A compact standby screen inside the frame shows connection and recovery guidance, using a portrait aspect before device metadata arrives and retaining the last known aspect during reconnect. The eight-button bottom dock has a round 30-point Home button at its exact center, with Lock, App Switcher and Rotate to the left and Clipboard, Sound, Smart Performance and More to the right. The dock uses original thin outline template icons with neutral appearance-aware colors. Screenshot is a separate camera button in the top header. Home has pressed feedback and a short release bounce that respects Reduce Motion. A compact second row adds Notifications, Settings and Network without increasing window width. The camera has neutral emphasis rather than a persistent accent color. Hover and press feedback and short animations respect Reduced Motion. Light/dark appearance, the USB status chip, Update, More (···), the connection screen and the saved window layout remain available. The compact portrait default is 350 × 700 logical points (clamped to display space), with a 265-point minimum width, 1-point bezel, 2-point screen inset and 1-point outer side padding. The native window edge replaces the extra colored outline, and the narrower dock retains all seven original controls, App Switcher and three system shortcuts. Version 2.1.18 uses a fresh saved-frame slot once to apply the wider, shorter default; first portrait geometry no longer changes the window width automatically. Later user-resized frames are retained. Fit Window to iPhone uses the actual stage height. The window automatically switches to a wider landscape layout when the rendered video is landscape, including pre-rotated frames, and restores the preceding portrait frame when it returns to portrait. Automatic sizing respects manual resize lock, full screen, active sheets and live resizing; the portrait autosave is not overwritten by landscape. On small displays, aspect-fit and minimum control width may still require letterboxing rather than cropping. It adapts to smaller displays within the supported minimum size. Version 1.6.6 introduced a new saved-frame slot so the previous wider layout is not restored after updating. The live phone image is aspect-fit rather than stretched to fill the window. Window resizing is enabled by default on every launch. Drag an edge or corner immediately to scale width and height together while preserving the current window aspect ratio, without holding Shift. The saved frame is retained and full screen is available. To lock the current window size, turn off **View → Allow Window Resizing** after leaving full screen; resizing is enabled again the next time the app launches. **Fit Window to iPhone** remains an intentional programmatic resize. Full-screen mode uses a square outer backing.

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
| Capture iPhone screenshot | Camera button in the header or ⌘⇧S |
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

The labeled **Notifications**, **Settings** and **Network** shortcuts work on the connected iPhone, not the Mac. Notifications starts near the upper-left edge, and Network uses the upper-right edge. Both use separate device-orientation fencing and the same visible-touch transform as manual input. App Switcher sends an in-bounds bottom-edge swipe with repeated held contact samples before release for Face ID models; swipe the desired cards up manually. If the gesture does not work, Device → App Switcher — double Home offers the Home-button method. Smart Performance replaces Auto Memory Monitor. It is enabled by default (respects a previously disabled monitor preference), uses the existing local video statistics timer, and never polls iPhone processes in the background. After three consecutive congested samples it modestly reduces the display queue from five to four pending access units and the age limit from 120 to 90 ms; eight calm samples restore balanced mode. Explicit Low Latency Mode takes precedence. Automatic adaptation and periodic empty-parser buffer trimming pause during recording or video recovery. Large unused parser storage is released at most once per 30 seconds when eligible, without dropping partial records. Click the speedometer icon or Device menu to toggle; the tooltip and Stream Diagnostics show the current queue mode and number of buffer trims, not reclaimed bytes. No popup, app termination, restart, forced memory pressure or iPhone RAM purge. This is Mac-side optimization; actual latency, skips and memory depend on the device and workload. The shortcuts send acknowledged HID input, not a guarantee that iOS opened a panel; Settings requests launch of the fixed system Settings app without terminating it. For Home-button iPhones, use the alternate Control Center gesture in Device or More. Availability depends on iOS, unlock state, system gesture access, and the developer service.

Network opens the actual iPhone Control Center: tap Wi-Fi or Cellular Data, or hold Wi-Fi to choose another network (the connectivity group may need expanding). To switch Wi-Fi fully off rather than temporarily disconnect, open Settings → Wi-Fi. To select LTE/4G versus 5G, use Settings → Cellular → Voice & Data where the carrier exposes it. The Wi-Fi and Cellular menu entries open Settings and show the navigation hint; they do not change network settings automatically. No guessed toggle coordinates, simulated radio state or unsupported private preference writes. USB remains the mirroring transport.

## Quick screenshots

Click the camera button or press **⌘⇧S** while a compatible iPhone is connected. The app requests a PNG from the active device's DVT screenshot service, not a capture of the Mac window. The original PNG is saved to `~/Pictures/iPhoneMirror` with a date and unique suffix. The View and More menus can copy the last screenshot explicitly, reveal it in Finder, or open the screenshot folder. No image is copied to the clipboard automatically, and nothing is uploaded. Capture requires a compatible DVT service; if it is unavailable or the phone disconnects, the app reports failure rather than saving an outdated preview. Protected content may be excluded by iOS. The PNG may differ in orientation or resolution from the streamed preview.

## Quick Install: free local IPA signing

Use **Device → IPA Installer…** (⌘⇧I) to open the separate installer. Its Install button is the default workflow for compatible, authorized, unencrypted IPAs. Every user uses their own Apple Account; do not distribute your account, certificates, private keys or device profiles with the Mac app.

### Apple Accounts preview

The packaged app uses [sideload](https://github.com/darkamenosa/sideload/tree/f014cf0254dc7b61133c5a676577f15b1cd42038), a third-party client for unofficial Apple services. This is an experimental integration. Apple may reject the session, require an unsupported challenge or change its services. Use a separate development account for testing. The password and trusted-device code pass through Unimirror and its bundled helper in memory. They are never saved in preferences or passed as command arguments. The helper stores a developer session for each selected Team in macOS Keychain. This session can authorize developer actions. Only use a trusted build on your own Mac.

1. Open **Device → IPA Installer → Apple Accounts…**. Existing Apple Development keys appear with their Team and the end of the certificate fingerprint. Choose **Use Account** to switch the default key for new installs. **Local key** means a new Apple profile may still require sign-in. **Session saved** is a local hint and does not establish that a session is still valid.
2. Choose **Sign In…** or use the sign-in dialog shown if there are no keys. The single sign-in form defaults to Automatic (local only until you explicitly allow remote). Check **Allow automatic Remote Anisette** once to permit iLoader and SideStore v3. Automatic checks provider readiness before Apple account authentication and prefers the prior provider for a matching saved account. **Advanced…** lets you explicitly select a single provider. No provider switch occurs after provisioning or account authentication starts. **Remember email on this Mac** optionally saves only the email address in local preferences after success; passwords and codes are never saved. Remote mode shares provisioning material with the selected independent operator and may create a virtual device association; passwords, codes and developer session tokens go only to Apple. Remote state is stored with the selected Team session and reused on renewal. Enter the account email and password, then a trusted-device code if requested. If more than one authorized Team exists, select your Team. A single authorized Team is selected automatically. Signing in replaces the saved session for that Team. If no signing key is available, either confirm certificate creation or cancel and import a trusted backup via Keychain Access. New keys cannot replace missing original keys for profile-only renewal. The app never automatically revokes an existing certificate.
3. **Test Key…** signs a disposable local executable after approval. It does not request profiles or install an app. Use **Sign Out…** to delete one Team’s local session. Certificates, apps, existing profiles and other Teams are retained. An already valid profile can still work locally. Sign-out does not revoke access on other devices.
4. Connect a trusted, unlocked iPhone and review **Sign & Install**. If sign-in is requested during installation, finish signing in and review the install again. The original operation is never automatically repeated. The sign-in preview requires the full bundled build. Developer builds with `--dev` omit the account client.

**If sign-in fails before a code appears:** v2.2.24 configures native macOS TLS trust before starting the Apple Account client. Use **Copy Error** to identify the failed stage and safe diagnostic code. A successful web sign-in does not guarantee a third-party developer session. If Apple rate limits the request, wait before trying again; if the client reports local authentication data or TLS problems, check macOS Apple Account, automatic date/time and network settings. Do not disable certificate verification or revoke a certificate to address a login error.

### Drop, confirm and install

- v2.1.9 Installer has an explicit **Rename IPA…** button after selecting an archive (works without a connected phone; protected managed originals cannot be renamed). The detected USB iPhone appears above signing settings. Display name, exact optional Bundle ID, version and build can be edited before signing. Blank fields keep defaults; custom ID and automatic separate copy are mutually exclusive. Custom IDs cannot overwrite an app with an unverified or different signing identity. Version/build are written only into the temporary signing copy, and the managed original remains unchanged. Custom ID and version/build overrides are stored in the renewal record and reused during eligible managed re-signing; duplicates retain version/build but generate their own ID. Advanced manual signing/export and already-signed installation remain available. USB-only; not a full implementation of Sideloadly's proprietary authentication, tweak injection or other unsupported modes.

- Drop one IPA onto IPA Installer or click **Choose IPA…**. Review its options, click **Install**, then confirm **Sign & Install**. The app reads metadata, makes a private temporary copy, and checks supported executable layouts before contacting Apple.
- Quick Install derives a stable Bundle ID from the Team and source app unless you choose a custom ID or separate copy. It checks for a compatible local profile and signing key. If needed, a confirmed new install can register this iPhone, register App IDs and request profiles through the selected Team’s Apple session. The installer verifies the profile, device and signing key before use.
- The app signs the temporary IPA using the Apple Development identity and profile, verifies the signature and entitlements, rechecks the USB device, and installs over verified USB. The original file is untouched; no manual output filename is needed. The temporary copy is deleted. It will not install after a signing or transfer failure and will not automatically retry a mutation. An already installed copy with the same derived ID may be replaced. A changed bundle ID can affect app capabilities or data access.
- App Store encrypted executables and unsupported embedded code are refused. Since v2.2.2 recognized, compatible embedded apps/extensions can be signed with individually authorized Apple profiles; incompatible extensions remain refused. If original entitlements are unavailable to your team, the default is to refuse; explicitly enable **Allow removing unsupported capabilities** only if you accept possible loss of features. No DRM removal or bypass of iOS verification.
- Free Personal Team profiles expire after 7 days. Leave **Save original for renewal** checked in IPA Installer to archive the original on this Mac. Apple limits installed apps per device and registered IDs/devices. Use Renew or Renew All to refresh compatible development profiles directly; a saved original is the fallback and remains necessary for Duplicate. Optional Auto Renew works only while iPhoneMirror is open and the trusted iPhone is connected. See [Apple's developer account overview](https://developer.apple.com/help/account/basics/about-your-developer-account/). An active Team session and Apple services must be available when new provisioning is required. The signing access test moves the initial Keychain authorization into setup. Quick Install prefers the tested key when its profile permits it; another key or Apple/Xcode/device authorization can still require confirmation. This is personal development signing, not App Store distribution.

### Smart Sign & Renewal (v2.2.20)

Connect an unlocked, already trusted iPhone by USB and choose an authorized IPA in IPA Installer. Smart Sign automatically scans the source metadata and main Mach-O encryption commands, reads available Apple Development identities from Keychain, and compares Bundle IDs, saved original records, installed versions/builds and device profiles. Click **Smart Sign…** to repeat the scan and review the recommended route and alternatives.

- **Renew without IPA** requires a compatible installed development profile and its original signing key. The selected IPA is not used, no app is reinstalled, and a failed profile-only renewal does not fall back to installing an IPA.
- **Renew saved IPA / Re-sign & update** uses a validated managed record and the original signing identity. Updates require a newer version/build; renewals use the saved archive. The full archive and capabilities are checked again at signing.
- **Link IPA & re-sign** applies to an external development-signed app only when its identity and exact installed version/build match, no installed extensions are detected, compatible entitlements are available, and the original Apple Team has a usable local key. Confirm linking the selected IPA, then choose Renew in App Manager. If source extensions exist, explicitly approve their omission. A matching existing link can be manually renewed. External newer-version upgrades are not supported.
- **Refresh on iPhone** can hand off eligible LiveContainer installations to SideStore with its VPN connected.
- **Sign & install new copy** uses a new unique Bundle ID and fresh app data, never replaces an installed app. Review the extension options and confirm signing; a new app needs available Apple registration and installation capacity.

The scan is advisory and does not register IDs, export keys, modify provisioning files, sign or install anything. It cannot determine remaining Apple registration quota, guarantee a newer profile, verify every embedded executable or recover a lost private key. For an existing app, a key from a different Team is not sufficient. Backup important data before any update; iOS ultimately controls upgrade authorization.

### Choose app extensions before signing (v2.2.18)

After choosing an IPA, press **App Extensions…** beside Rename IPA. The list shows the display name, original bundle ID and extension point of recognized directly embedded extensions in PlugIns or Extensions. All are checked by default for a new install. Uncheck only those you do not need and select **Apply**. The button shows the count kept. Then use **Sign & Install** or **Advanced → Sign IPA with profile…**. Each removed extension is deleted from the private temporary signing copy before Apple profile requests. The original IPA is never changed. Other embedded apps and unsupported or ambiguous extensions are not selectable; normal signing checks still apply.

Removing an extension may break widgets, sharing, file access, notifications or other app features. It reduces the number of profiles that may be needed, but does not remove registered App IDs, free an installed-app slot, or reset Apple's quota. If Apple has not issued a required ID, wait for registration capacity or use an existing authorized ID. Installing an already-signed IPA does not apply these edits.

**Save original for renewal** retains the untouched original IPA plus the chosen exclusions. A later managed renewal, rename or duplicate reuses that selection. Managed updates default to each installed copy's saved settings; applying a new selection explicitly overrides all selected copies, including selecting all to keep every extension. If an old excluded extension is missing in a newer archive, review App Extensions again and apply a new selection before signing. No extension is removed automatically when Apple rejects provisioning.

### Advanced and installed apps

Use **Advanced… → Sign IPA with profile…** for a manual local signed copy (choose a `.mobileprovision`, matching bundle ID and new output filename). Profiles are usually in `~/Library/Developer/Xcode/UserData/Provisioning Profiles` or `~/Library/MobileDevice/Provisioning Profiles`. **Advanced… → Install already-signed IPA…** installs the selected IPA without resigning it. The developer-package setting only controls that manual install mode; it is not a signing bypass. The main Install button installs the manual signed copy directly after a successful manual signing operation.

Transfer is local over USB. The installer writes the selected signed archive in bounded chunks via AFC, reads back the staged archive and compares SHA-256 and size before requesting installation. This takes longer than a one-way transfer but detects corrupt or incomplete staging. iOS then verifies signature and provisioning. IPA inputs are limited to 2 GiB, with archive expansion and metadata limits. Missing profile or CodeResources indicators are warnings, not complete signature verification. A verified-transfer `ApplicationVerificationFailed` or `0xe8008001` means that iOS rejected verification even though the staged archive matched the input.

Refresh after switching phones. Search installed user apps by name, bundle ID or version. In v1.6.8, **Profile expiry** displays remaining full days (or `<1 day` / `Expired`) and the expiration date of an unambiguous matching on-device provisioning profile. Hover for the exact local date and time. Green means over three days, orange means three days or less, and red means expired. Refresh rereads the device over USB. `Unknown` means a matching profile could not be established, including Store apps, unsupported devices, missing metadata or conflicting profiles. The countdown is not a certificate validity, revocation, or TestFlight check; it does not renew profiles. Select an app and choose **Remove…**; confirmation identifies the device and exact bundle, and removal may permanently erase local data. For provisioning/signing/installation failures, read the original error or choose **Error Details… → Copy Error**. Refresh after an ambiguous failure; no automatic retry.

The device panel also reports the product model identifier, iOS version, Developer Mode, battery and storage where the device exposes those fields. All installation operations re-check the expected USB device identity. The automatic DDI preparation uses the pinned upstream `mounter auto-mount` command without replacing an existing image or automatically changing security settings. The first setup may need an Internet connection for Apple's developer services. Reconnect starts a new USB session and reselects the currently attached device.

## IPA library and desktop tools (v1.7.0)

- Quick Install optionally saves the original archive locally in `~/Library/Application Support/iPhoneMirror Unified/IPA Library` (one current archive per device and derived bundle ID). It does not upload the archive. Open **IPA Library…** in App Manager to manage the files. For existing development apps installed by iLoader or Sideloadly, see Link Existing IPA below.
- **Renew** checks the installed app, Team, original signing key and permissions. It prefers a compatible newer profile and verifies the result on the phone. A managed IPA may be used after preflight where eligible. Never uninstall an app to troubleshoot renewal. No fallback installation follows uncertain profile readback. The packaged app uses the original Team’s saved session to request profiles without opening Xcode. Missing or expired sessions require sign-in and a manual retry. A renewal request never registers a replacement App ID. Auto Renew is opt-in and pauses on authentication failures. See [Smart Renew](#smart-renew-in-app-manager-v2222) for local recovery options.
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
- **Shortcuts** groups Home (⌘⇧H), Lock (⌘⇧L), Rotate Right (⌘⇧O), Screenshot (⌘⇧S), Recording (⌘⇧R), and App Manager (⌘⇧A). **Customize Shortcuts…** lets you assign Command-Option-letter/number keys. Blank fields use the defaults; duplicate custom keys are rejected.
- The app is intentionally USB-only and connects to one trusted iPhone. No wireless or simultaneous multi-device mode is planned.

## IPA Installer & App Manager (2.1.1)

Two separate native sheets share a single guarded device-operation coordinator. IPA Installer offers drag-and-drop or Choose IPA, a pencil to rename the actual local file (keeps `.ipa`, no overwrite or managed-archive edits), selected USB device, Apple Accounts and signing-key selection, optional app display name, separate-copy installation, saved-original and opt-in Auto Renew options. Choose Advanced for signing/export with an authorized provisioning profile and its exact Bundle ID or installing an already-signed IPA. Automatic signing uses the existing stable generated ID or a fresh clone ID, not an arbitrary user-supplied ID. App display name changes only in the temporary signing copy and is retained in the renewal record; local filename rename does not change the installed name. Auto Renew enrols the exact installed bundle only after a successful saved install. App Manager retains renew, duplicate, backup, crash logs, performance and a selected-app detail card with Copy ID and More device tools. No Apple password collection, wireless signing or tweak injection.

## App Manager 2.1.0

The App Manager dashboard keeps device status, selected-app details, searchable apps, renewal buttons and profile counters together. v2.1.3 adds restrained light/dark cards, subtle borders and shadows, clear primary Renew actions, row and button hover, and a profile-only renewal status. v2.1.4 centers icon-and-label groups in all manager action buttons, including inline Renew, while preserving their hover and disabled states. Signing and installation are in the separate IPA Installer. Select an app to enable its **Auto Renew** checkbox (off by default, per device and bundle). When iPhoneMirror is open, connected and idle, it checks for known profiles due within the configured 24/48/72-hour window (24 hours by default) and attempts renewal once for each expiry, using the existing exact identity and newer-profile checks. Apple may decline a later profile; retry manually if needed. Quit stops automatic checks. Disable the checkbox to stop future attempts for that app.

### Refresh LiveContainer through SideStore

**Reload List** reads the apps and expiry dates from the connected iPhone. It does not renew any profiles.

For a LiveContainer installation with a current, matching development profile and no eligible Mac renewal, **Refresh…** offers a manual handoff to the iPhone. Use this with the **LiveContainer + SideStore** edition. The bundle ID alone cannot confirm whether your copy includes SideStore.

1. Connect one unlocked, trusted iPhone over USB. Enable Developer Mode and prepare the phone in Xcode. On iPhone, connect Wi-Fi and your working SideStore VPN.
2. In **App Manager**, click **Refresh…** beside **LiveContainer**. Choose one of the following.
   - **Open SideStore** asks the iPhone to open SideStore. In **My Apps**, tap the days next to **LiveContainer** to refresh just that app. If SideStore does not appear, open it inside LiveContainer yourself.
   - **Run Shortcut** asks the iPhone to run your existing shortcut named exactly `Refresh IPA`. Check its actions first. The [LiveContainer shortcut](https://livecontainer.github.io/docs/installation/lc_sidestore) uses **Refresh All Apps** and can refresh other apps managed by SideStore. Only run a shortcut you trust.
3. Keep the phone connected and respond to any prompts. Unimirror checks for a later compatible main profile for about a minute. A launch alone cannot produce a verified result. If the expiry is unchanged or cannot be checked, inspect SideStore and use **Reload List** before trying again.

This option never runs in **Renew All** or **Auto Renew** on Mac. The **Renew ready** count covers Mac renewals. No IPA or signing key is transferred for this handoff. If the app has already expired, restore a working installation using its original installation method first.

### Auto Renew controls and history (v2.2.4)

Open **Device → Auto Renew Settings…** to choose 24, 48 or 72 hours before expiry. This changes the window for already opted-in apps only; it does not enroll new apps or clear previous attempt markers. Apple may decline an early extension, so retry manually when appropriate. Auto Renew requires the application process to remain running, a trusted USB iPhone, and a compatible signing environment. The dashboard's “Due in 24h” metric remains a fixed urgency indicator independent of the selected window.

Open **Renewal History…** from Device or the App Manager History button to see up to 200 results stored locally, with mode, old/new profile dates where known, and a short outcome. A verified profile does not prove the iPhone app launches; open it to confirm. Missing or unchanged readback does not create a newly verified expiry. Partial batches record verified targets and the first stopped target, not unattempted apps. Copy or clear history explicitly; this does not change installed apps, signing records or Auto Renew consent.

**Auto Renew Failure Notifications** in Device can be toggled independently of success and expiry notices. macOS notification permission is required. A failed automatic attempt never schedules another write by itself.

### Menu bar and background renewal

In the Unimirror menu bar, enable **Keep Auto Renew Running in Background** to keep checks going after closing the main window. The Mac must be awake and the trusted iPhone connected by USB. **Quit Unimirror** stops checks. **Launch at Login** and **Start with Main Window Hidden** are optional; neither enrolls an app in Auto Renew.

The menu shows the last profile check and the first due enrolled app, if any. **Check Profiles Now** reads an already-trusted iPhone without pairing, signing, reinstalling, or triggering a renewal. Click a single-app renewal notification to open its exact saved result in **Renewal History…**. Batch, older, and cleared results open the history list instead. Search by app or version and filter **Needs Review** or **Verified**. Choosing a row shows the previous expiry, verified expiry (if any), and next step. History is local and does not connect to your iPhone. App Manager shows Auto Renew enrollment and the latest linked result on each supported app row. Click the result for details and the next step. Older records without an exact device and app link stay visible in History only.

### Connection Help

Click **Connection Help…** on the standby screen or from **Device** for steps matched to the current state. Open **Stream Diagnostics…** from that sheet to see what was observed. Viewing help does not restart the bridge or change any device settings.

### If the cable disconnects

The last frame can stay visible during recovery. **USB interrupted** in the footer means the frame is frozen and controls are not connected. The app waits for the original iPhone to be steadily visible again before reconnecting. If the connection keeps flapping, reseat the cable or try another data cable or USB port; software cannot fix a faulty cable.

**Duplicate…** installs a saved original as a separate derived bundle with fresh data and a separate renewal record. Apple app-ID/device limits and entitlement restrictions still apply. **App Data Backup…** exports only Documents exposed by iOS File Sharing to a local ZIP (maximum 2 GiB/2,000 items); Restore Missing Files checks the same device, app, version, archive paths and hashes before writing. It refuses existing files, not a full device/app backup. Close the iPhone app before copying. An interrupted restore can be partial. **Crash Logs…** browses a bounded read-only list, previews up to 256 KiB or exports supported reports up to 32 MiB. Reports may include private details. **Performance Monitor…** switches the right-hand workspace of App Manager to a dedicated live process table with CPU/RAM summary cards; Back to Apps restores the app list. It reads process CPU (% of one core) and physical memory footprint over the active USB developer session, refreshing every five seconds while open; unsupported metrics stay unavailable. No new network transport or multi-device mode.

## Stream Diagnostics

Open **View → Stream Diagnostics** after an interruption. The recent timeline separates USB presence, tunnel setup, fresh video, and the controls acknowledgment. An interruption does not prove the cable is at fault. **Copy Report** copies only recent observed events, relative timing, the app version and counters. **Open Bridge Log** opens the fuller local log separately; inspect it before sharing.

## Updates

Click **Update** to check this repository's latest stable Release. If a newer matching build exists, approve **Download & Install**. The updater checks the release asset's SHA-256 digest, bundle identifier, version, architecture metadata and macOS code signature before replacing the app and relaunching it. The previous bundle and installer log are retained in a hidden `.iPhoneMirror-update-*` folder beside the app for manual rollback. Remove old backups only after verifying the new version. Install the app in a writable location; app translocation or a read-only disk image will prevent self-updates.

After updating into v2.2.9 or later, open **Unimirror → Update Recovery…** to see a verified previous copy linked to this exact installation. **Show Backup in Finder** reveals the bundle only; it does not restore or launch it. Older unlinked backup folders remain available for manual inspection and are not modified.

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

The display path does not transcode video to JPEG or send BGRA framebuffers through VNC. Complete incoming HEVC records are parsed directly from the received chunk; only fragmented tails enter the persistent staging buffer. Ready media queues avoid unnecessary timeout setup, and the local bridge uses vectored HTTP chunk writes where the runtime supports them. Automatic clipboard writes use the general API pool, leaving the interactive HID pool dedicated to acknowledged control input. These changes reduce local processing work without changing bitrate, resolution, queue limits or USB recovery policy. The app aims to avoid accumulated latency by limiting pending frames, recovering at valid HEVC keyframes, requesting keyframes at a bounded rate, and presenting a stable, aspect-correct standby screen during reconnect. An idle heartbeat is separate from video frames; upstream RTCP liveness determines whether the device is actually silent. A complete-record heartbeat watchdog (20 seconds without any record) and bounded device-pause/keyframe recovery distinguish a silent transport from a static screen. Input failures discard pending actions and trigger automatic stream recovery. A dedicated HID HTTP connection pool isolates control acknowledgements from long clipboard polls and diagnostics. Controls remain disabled until a fresh picture and a successful release-all acknowledgement. Confirmed USB/tunnel loss skips the ordinary stream retry budget and starts bridge recovery. A host-only USB scan requires two consecutive successful missing-device observations; discovery errors alone are not disconnect evidence. USB discovery requires two stable single-device scans. Bridge restart backoff starts at 0.8 seconds and is capped at 12 seconds (not the total recovery time); other persistent stream failures retain the 45-second grace period. Developer setup retries transient failures and waits for the same phone after a detected detach; explicit Developer Mode requirements and three unresolved setup failures still require user action. The private HTTP listener obtains an OS-assigned loopback port at bind time and publishes it in the private setup status only when listening. The viewer connects to that port with its per-generation token. A confirmed upstream userspace tunnel closure ends the stale session immediately; restart waits for the previous process to exit, cancels its local API requests, and defers new bridge startup during a device operation. The old fixed port is no longer required. Empty keyboard release reports do not register a new virtual physical keyboard. After actual Mac typing and release of all keys, the bridge attempts to retire idle HID services after two seconds, deferring during an active touch; the next input lazily reopens them. This is intended to allow the iPhone software keyboard to reappear, but requires real-device validation. The Mac's live-stream activity reduces App Nap without disabling sleep. Stream Diagnostics includes the last recovery reason and recovery counters. No zero-latency or 60 FPS guarantee is made: iOS capture resolution, bitrate, frame cadence and USB performance are device-controlled. The status bar reports received and submitted frames, not measured glass-to-glass latency.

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

These tests do not establish device compatibility, actual visual fidelity, hardware decoding, or measured glass-to-glass latency. Use the [real-device checklist](../tests/DEVICE_QA.md) for those checks.

## Troubleshooting

- **No device:** unlock and trust the phone, use a USB data cable, connect only one device, enable any required developer services, and close competing mirroring applications.
- **Brief freezes:** open Stream Diagnostics and note RX, Enqueue, Video Q, Skipped and HID wait/ACK. A static screen may legitimately stop producing frames. Reconnect if a session fails to recover.
- **Repeated crashes:** use Reconnect or open the bridge log from More (···). The local log is `~/Library/Logs/iPhoneMirrorUnified.log`. Review and redact device identifiers before sharing logs.
- **No update:** wait for a successful release build; source-only commits do not install automatically.

## License

GPL-3.0. See [LICENSE](../LICENSE) and [THIRD_PARTY.md](../THIRD_PARTY.md). Independent software, not an Apple product.


## Signing Doctor and troubleshooting (Unimirror)

In **App Manager → More → Signing Doctor**, check the selected iPhone, pairing, Developer Mode and local signing keys. This does not contact Apple or issue a profile. Open **Apple Accounts…** to manage the Team session.


## Smart Renew in App Manager (v2.2.22)

Connect one trusted, unlocked iPhone by USB. Select an app in **App Manager → Installed apps** and click **Smart Renew…** beside Renew. You can start with only the installed app. The check reads the current device, exact Bundle ID, version/build, profile, entitlements and available Keychain identities. It does not sign, install, revoke a certificate or enroll the app in Auto Renew.

- **Renew Profile** requests a newer compatible Apple profile for the installed app. A profile-only attempt never falls back to reinstalling an IPA.
- **Refresh on iPhone** is for a compatible LiveContainer installation with built-in SideStore. Connect the SideStore VPN and follow the prompts on the device.
- **Renew Saved IPA**, **Recover & Renew** and **Re-sign & Renew** use an existing managed or linked archive after checking its recorded SHA-256, version, build and signing evidence. Back up important data before an upgrade.
- If the original signing identity is missing, Smart Renew looks for possible **.p12** backups. A file name cannot prove a match. The check lists paths only and never opens, uploads or imports a key backup. Use **Show in Finder**, open only a trusted backup in Keychain Access, then click **Check Again**. A Keychain access error stops the check. It does not mean the key is missing.
- For external apps without a usable link, Smart Renew looks for IPA files matching the installed identifier (including supported Team suffixes), version and build. An IPA alone cannot authorize an update. If the original key can be restored, try **Renew Profile** first. Otherwise, an eligible in-place upgrade requires a valid key from the same Team, the exact installed Bundle ID and compatible entitlements. Keep the installed app and back up important data. Data retention is not guaranteed.
- Discovery searches the current user's home folder, starting with Downloads, Desktop, Documents and Library, including local caches. macOS may prompt for folder access. The search skips symbolic links, Trash, the separately managed IPA Library and cloud placeholders. It checks the time budget (20 seconds) between entries and stops after 500,000 entries. It inspects up to 256 IPAs and shows up to 20 matches and 32 backup paths. **Search incomplete** means access or a limit prevented a full check. Files outside the home folder require manual selection or import.
- When several candidates match, select one and click **Review Selected IPA…**. Check the path and origin before linking. **Choose IPA…** or **Choose Another…** lets you review a trusted file manually. If the installed app has no extensions, source extensions must be explicitly omitted from the signing copy. Linking only stores a copy on the Mac. Smart Renew checks again and requests separate confirmation before renewal.
- Missing signing keys, conflicting device evidence, unsupported installed extensions, pending updates and damaged managed records need attention first. No IPA picker is presented for these blockers. Apple must authorize the new profile and iOS must accept the upgrade. Smart Renew cannot reconstruct a missing private key or export an installed app.

## Link Existing IPA (v2.2.19)

1. Connect a trusted iPhone over USB, open App Manager and reload the list. Select the installed development app. Click **Link IPA…**, or use **More… → Link Existing IPA…** / right-click the app. A regular Store installation is not eligible.
2. Choose the exact source IPA used for that version and build. The source Bundle ID must equal the installed ID, match its Team-suffixed form, or match UniMirror's stable ID. For unrelated custom IDs use the signed IPA with the installed identifier. Links are saved privately to the device-scoped IPA Library; nothing is installed or signed by linking.
3. Click **Renew…** to confirm a manual signing check. A valid Apple Development private key for the original Team is required. Import the original certificate and private key (.p12) in Keychain Access if available, or sign in to the original Team in Apple Accounts. Do not revoke other certificates. The Team and app identifier cannot be changed. A different valid certificate of the same Team may be used for an explicit upgrade only if Apple issues a newer compatible profile and the device exposes matching entitlements. The original key is still required for profile-only refresh.
4. The linked upgrade route does not support installed app extensions or ambiguous app/profile/signing metadata. If all extensions had been removed from the installed app, you may explicitly omit the selectable extensions of the source when linking; any remaining embedded bundles or related profile evidence stops the upgrade. No automatic capability changes are permitted relative to the installed entitlements.
5. Nothing is uninstalled. iOS makes the final upgrade and data retention decisions; back up important data. A successful verified upgrade promotes the link to a managed archive. Until then it is manual-only and not eligible for Renew All, Auto Renew, Rename or Duplicate through the link. Apple account limits, access and profile issuance still apply. If readback is uncertain, do not retry or delete the app; inspect it on the iPhone and reload App Manager.
