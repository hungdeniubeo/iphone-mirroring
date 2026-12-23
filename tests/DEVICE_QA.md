# Physical-device acceptance checklist

Automated regression tests exercise application logic, mocked device I/O, and (on macOS) native view layout. They cannot certify the following real-device behavior. Record app version, macOS version, iPhone model/iOS, cable, monitor resolution/refresh rate, and log/diagnostic readings before signing off. Keep personal content and device IDs out of issue reports.

| Area | Test | Expected outcome |
| --- | --- | --- |
| Install | Fresh Mac without uv/Python | Packaged app opens; runtime preflight succeeds |
| Install | First connection, unlocked and trusted phone | Live image and controls become available |
| Install | Launch with no device | Waiting state; no crash or endless process spawn |
| Install | Multiple USB phones | Clear selection requirement; no wrong-device control |
| USB | Disconnect during idle | App notices and disables device controls |
| USB | Reconnect after disconnect | Video and controls recover without manual shell commands |
| USB | Disconnect during drag or scroll | No stuck touch after recovery |
| USB | Reconnect repeatedly, ten cycles | No duplicate bridge processes or orphan sessions |
| USB | Bridge terminates unexpectedly | Bounded restart attempts, clear status |
| Video | Static small text | Sharp within source/display pixel limits |
| Video | Scroll for 60 seconds | Measure RX, enqueue, skips and visible hitches |
| Video | High-motion app for 10 minutes | Record freezes, recovery times, source resolution |
| Video | Idle screen for five minutes | No false reconnect loop due solely to idle frames |
| Video | Portrait and both landscape rotations | Correct picture and touch mapping |
| Video | Resizing, fullscreen and Retina/non-Retina displays | No clipping; sensible aspect ratio |
| HID | Tap four corners, drag, release | Correct coordinate mapping and no stuck touch |
| HID | Rapid reverse scrolling | Correct direction; no long backlog |
| HID | Home/Lock dock; Sound menu volume ± and Mute; More/Device Siri | Correct hardware command (device support permitting) |
| HID | Keyboard shortcuts and modifier release | No stuck keys or wrong device actions |
| Clipboard | Mac → iPhone Unicode/emoji and multiline text | Exact text after approved paste |
| Clipboard | iPhone → Mac copy/pull | Exact selected text |
| Clipboard | Sync off | No automatic clipboard transfers |
| Clipboard | Disconnect while writing clipboard | No stale clipboard paste |
| UI | Hover/press camera, rotate, app grid and Update in light/dark mode | Feedback is visible; controls never overlap the rectangular preview |
| UI | Compact dock in light/dark, minimum and larger window sizes | Seven legible icons, camera centered, sound and Siri menus accessible, neutral camera highlight |
| UI | Enable Reduce Motion | No custom button animation |
| Screenshot | Camera and Cmd+Shift+S | One valid original device PNG saved per accepted action, no Mac chrome |
| Screenshot | Rapid repeated clicks and disconnect mid-capture | No concurrent requests or stale-session screenshot; camera re-enables on recovery |
| Screenshot | Rotate phone, capture, open last image and copy | Original dimensions/orientation are preserved; Finder and clipboard actions work |
| Screenshot | Unsupported DVT service or unwritable output folder | Explicit failure, no misleading success or stream restart |
| Update | Same version / no release / network failure | Clear status; installed app unchanged |
| Update | Tampered or incompatible test archive | Rejected; installed app unchanged |
| Update | Valid newer release | Consent, verified install, relaunch and retained backup |
| Performance | Compare 10-minute sessions with previous version | Report RX, enqueue, skipped frames, HID timings, CPU and memory |
| Performance | Record finger action + phone/Mac display in high-speed video | Measure median and p95 end-to-end latency; do not equate submission time with actual display |
| UI | Portrait and both landscape orientations | All four source-image corners visible; decorative bezel sits outside the rectangular video and touch mapping matches the image |
| UI | Light/dark mode and minimum window size | Centered exterior phone bezel and window contour are rounded; live video remains rectangular and all controls stay below the title bar and outside the phone stage |
| UI | Startup, disconnect, reconnect and rotate while resizing | Standby text remains inside the phone frame without a black layer covering it; the frame follows known device aspect and the live image returns without cropping |
| UI | Update from v1.6.5 with its wider saved frame; reopen on a display with adequate visible space | First launch uses the current compact default (328 × 760 points in v2.1.9, clamped to display height); title bar, dock, footer and complete aspect-fit image are visible; subsequent deliberate resizing can be saved under the new frame key |
| UI | Launch app and drag every edge and corner without changing settings | Resizing is enabled and the checked menu reflects that; width and height scale together with the launch frame ratio |
| UI | Disable Allow Window Resizing, drag, then re-enable; quit with resizing disabled and reopen | Manual lock prevents resize; re-enabling preserves current proportions; reopening always enables resizing and retains the saved frame |
| UI | Enter and exit full screen with default resizing enabled | Square full-screen backing; rounded outer contour restored on exit; no change to video geometry |
| UI | Apps & Device in light/dark mode | Two-column overview, IPA area and taller searchable list fit; drag/drop, version labels and selection remain usable |

A release is not considered hardware-validated until these results are recorded. No fixed FPS, latency or source resolution is guaranteed.


## v1.3.0 — App Manager and setup (physical iPhone required)

- [ ] Connect a trusted unlocked phone with Developer Mode disabled: show actionable setup guidance; no reconnect loop after a blocked setup.
- [ ] Enable Developer Mode, reboot and confirm. Click Reconnect; allow the pinned DDI mount to complete, then confirm mirroring.
- [ ] Swap to a different trusted USB iPhone. Reconnect and verify device identity and video change.
- [ ] Open Device → Apps & Device. Verify model/iOS, user app list and optional device info. Test no device and two attached devices.
- [ ] Drag a small, legitimately signed IPA onto the sheet, check metadata, then cancel an install confirmation; verify no app change.
- [ ] Install a signed test IPA for this device; confirm progress and installed app launch. Test a large signed IPA using streaming, if available.
- [ ] Try an invalid/expired/incorrectly provisioned IPA; verify rejection and no claim of success.
- [ ] Switch devices after refreshing the list, then attempt install: verify the change is rejected until refresh.
- [ ] Select a disposable test app, cancel removal, then confirm removal. Verify the correct app was removed and the list refreshed.
- [ ] Disconnect during a transfer; verify failure or ambiguous state and refresh required, with no automatic reinstall.
- [ ] Confirm mirror controls, clipboard, update and window layout still work after closing the sheet.

## v1.4.2 — App Manager redesign

- [ ] Open the manager at normal display scaling in Light and Dark Mode; check the two columns, footer and scrolling list.
- [ ] Search by name, bundle identifier, version and unaccented Vietnamese text; clear search to restore the full count.
- [ ] Select an app with a duplicate name; filter to its exact bundle identifier; verify the confirmation names the correct app. Change search to hide the selection and verify Remove is disabled.
- [ ] Select a signed IPA; check file name, version, size and profile metadata (full details in tooltips); confirm and cancel an install, then test a disposable signed package.
- [ ] Test refresh, empty result, disconnect, failed install, and progress states. All destructive actions remain disabled while a helper is busy.

| IPA | Rejected signed or incompatible IPA | Error alert and copyable original iOS code; no automatic retry; refresh required after failed install |

## v1.4.3 — Verified IPA transfer

- [ ] Install a legitimately signed IPA and observe upload, SHA-256 verification, then iOS installation. Confirm the app launches.
- [ ] Repeat with a large signed IPA; observe bounded memory and measure extra USB readback time.
- [ ] Disconnect during upload or readback: no install request, no automatic retry. Refresh before proceeding.
- [ ] Try a rejected signature: after successful byte verification, error details retain the actual iOS rejection (including 0xe8008001 if reported).
- [ ] Verify missing-profile/CodeResources warning, cancellation and correct device identity.


## v1.5.0 — Local development signing (macOS and a real iPhone)

- [ ] With a free Xcode Personal Team, build a basic iOS test app to a registered phone. Choose its development profile and confirm the associated identity is available in Keychain.
- [ ] Choose an authorized, unencrypted test IPA and use Sign IPA with the matching profile, device and bundle ID; save to a new filename. Confirm the original SHA-256 stays unchanged and Apple codesign verification succeeds.
- [ ] Try expired/wrong-device/wrong-bundle profiles and missing private keys; confirm no output or automatic credential prompts. Reject encrypted apps, unsafe archives and nested app extensions.
- [ ] Confirm unsupported entitlements fail by default; only explicitly approved reduced-capability signing can remove them. Verify the user sees the limitation.
- [ ] Confirm Sign IPA is disabled when no ready device/package is selected and while another operation is busy; test layout and picker in Light/Dark mode.
- [ ] Install the signed copy over verified USB and launch the authorized test app; check behavior after provisioning expiry, Xcode renewal and re-signing with the same identity. Confirm original data is not assumed to survive an identity change.


## Quick Install v1.6.0 — physical-device acceptance

- On a clean Mac without an Apple Development identity, Setup shows the Xcode/account/certificate guide; it does not ask for a password or attempt installation. Sign in to a free Personal Team and create the certificate in Xcode; return to Setup, select that team, then connect and refresh one unlocked iPhone. No test project creation required.
- Drop a small, authorized unencrypted development IPA. Confirm the target and team, watch Xcode provision the derived ID if no profile exists, verify the temporary signed copy and USB stage, and check the installed app actually launches. The original IPA remains unchanged. Confirm the temporary QuickProvision project is not installed as an extra app.
- Drop a different app and confirm that the new development bundle ID is different. Reinstall the original app using the same team, confirm the same derived ID, and verify that a matching cached profile is reused where possible. After expiration, confirm Xcode can request a replacement when the original IPA is dropped again. Apple quota errors must be shown, not circumvented.
- Cancel the confirmation: no profile issuance or installation. Switch/remove the phone during signing: installation must not proceed. Check wrong team, unavailable certificates, Xcode missing or license/setup incomplete, wrong iOS support, denied Keychain access and expired Apple Account session. Copy the original error and confirm no automatic retry.
- Check encrypted or nested-extension IPA rejection and unsupported capability refusal. Test explicit capability reduction only with a package you control and confirm any affected features. Test Advanced manual signing and install-as-is; the main Install button must use a freshly manually signed selection without re-signing it.
- On macOS CI the unsigned project smoke test must build successfully with no credentials or device; this does not establish account provisioning or real-device success.

## One-time signing access (v1.6.1)

- Use an authorized test Apple Development certificate on a clean Mac. Click Setup, choose the team, then Test Signing. Confirm the macOS dialog identifies codesign and the selected private key; choose Always Allow. Check that no IPA is installed and the test passes.
- Drop a compatible test IPA with a framework. Confirm the same identity is used where profile-compatible; check whether macOS asks again. Drop a second test IPA. Confirm no password is requested by iPhoneMirror. Do not treat a successful access test as proof of permanent ACL approval.
- Deny signing access or lock Keychain, then rerun Setup. Confirm failure stops Quick Install before any IPA installation, and no password is stored. Repeat after a certificate change; the new key must be tested again. Check Xcode account/device prompts and a profile that authorizes a different valid identity separately.

## Provisioning profile expiry (v1.6.8)

- Connect a trusted unlocked iPhone containing a development-signed test app. Compare the date in Profile expiry with Xcode's device provisioning profile list. Check both the visible date and exact local date/time in the tooltip; verify the remaining full days.
- Repeat with a Quick Install app, an app with one day left, an expired profile if still exposed, an App Store app and conflicting profiles. Confirm Unknown for an unavailable or ambiguous match, and verify Refresh after switching devices and after re-signing. The feature must never install, remove or renew a profile just by reading it.
- Confirm the list is usable if the device refuses profile enumeration and that other App Manager actions and mirroring are unchanged. Verify the date/label fit in light and dark appearance.

## v1.7.0 library and desktop tools

- Quick Install with Save IPA on/off; verify only successful opted-in installs create a local record, the original is unchanged, and a replacement does not retain extra archives. Try renewing with a missing/modified source, wrong version, different phone, unavailable signing identity and same-expiry profile; no replacement should occur. Test successful renewal with a strictly newer matching profile. Verify batch stops at the first failure and reports completed count; do not assume app data survives.
- Check filters and expiry ordering; enable notification permission and verify near-expiry notices, deduplication and disconnected behavior. Check Mini Mode, live stats and opening the latest screenshot in Preview. Verify proportional resizing and mirroring remain unchanged.

## v1.8.0 recording and device details

- Record static and moving content, stop, play the MP4 in QuickTime, check timestamps and orientation. Verify a valid file with no macOS chrome or audio, that format/rotation/disconnect ends a clip, and that disk writer failure never stalls mirroring. Quit during a recording and verify the file is finalized where possible. Test unsupported icon and battery services and generic fallbacks.

## v1.9.0 device tools and playback

- Browse DCIM read-only and a file-sharing app's Documents; test inaccessible apps, pagination, Unicode filenames, symlinks, disconnect, 0-byte and large transfers, unique uploads and local no-overwrite. Confirm uploaded hash matches and no changes to other app data. Capture filtered and unfiltered logs; check timeout and privacy. Check battery/charging changes. Toggle audio with music, silence, disconnect and reconnect; test bounded latency, no subscriber accumulation and Mac output device. Compare Balanced and Low Latency on a real device; record skip/queue/ACK values, not assumed speed improvements.

## v2.0.0 touch gestures and shortcuts

- Record two taps and a drag, stop and replay once on the same screen. Confirm coordinates and release order; abort via mouse, keyboard, focus loss, rotation, disconnect and reconnect. Do not replay on a different device or record keyboard/clipboard data. Verify no gesture stuck after cancellation, and that the original controls still respond. Configure unique shortcuts, reject duplicates/invalid keys, restart and reset defaults. Validate large file transfer, readback errors and icon fallback again.

## v2.0.1 screen recording with iPhone audio

- With Mac playback off, start recording (⌘⇧R), play an iPhone video with a visible/audible synchronization event, pause for silence, resume and stop. Verify the MP4 contains HEVC video and AAC 48 kHz stereo audio, check start/end, orientation, duration and lip synchronization in QuickTime; record measured offset. Repeat with Mac playback on/toggled mid-recording, with a silent iPhone, and with audio service unavailable. Confirm no Mac microphone/system sound is captured. The silent/error case must report the missing audio instead of falsely reporting combined audio.
- Exercise rotation/disconnect, long static screen, audio gaps, long recording and quit while combining. Verify the video-only original is retained if AAC or remux fails, and separate audio is preserved when it is recoverable. Verify mirroring/input remain responsive; no additional audio subscribers after stop. Native smoke checks validate the PCM sample duration and PTS; physical-device A/V sync remains a separate acceptance check.

## v2.0.2 inline renewal

- With two similarly named development apps, verify the green Renew buttons are aligned beside the profile dates in light and dark appearance. Click the second button with the first row selected; only the second exact bundle should be renewed, with no file picker or additional app confirmation. The existing batch confirmation remains. Confirm all renewal controls lock during signing, the expiry refreshes only after success, and expired matching apps remain eligible. Test filtering/reordering, wrong device, changed version, missing original, unknown expiry, and Apple refusing a later profile. No automatic uninstall/retry or claim that user data is guaranteed preserved.

## v2.0.3 quick system controls

- Check all three labeled buttons above the original dock in light/dark, minimum portrait and landscape windows, with Mini Mode on/off. No overlap, preserved centered camera, disabled when offline. Connect an unlocked iPhone; test Notifications and Network in portrait and landscape. Test an iPhone with Home button via its alternate Device menu action. Settings must open the system app on the connected iPhone, not the Mac. Verify selecting Wi-Fi, cellular data, another Wi-Fi network, full Wi-Fi off in Settings and LTE/5G options using the visible iOS controls. Confirm screen and input remain connected over USB. Test a blocked gesture, rejected Settings launch, stale orientation, disconnect and rotation during a gesture; no automatic retry or stuck contact. Device-specific availability remains unverified until these physical checks pass.

## v2.1.0 App Manager dashboard

- Check 960×650 sheet in light/dark on supported Macs, counters, inline Renew, selection, all new controls and busy locking. Enable Auto Renew for one saved app, verify 24-hour boundary and per-device consent, no attempt on unselected apps, newer-profile guard, no repeat for the same expiry, failure/manual retry, disabled/closed/recording behavior. Duplicate a saved original and verify distinct bundle, original remains, new app data and independent renewal; test Apple limits. Backup shared Documents, nested/Unicode files, empty/large folders, inaccessible apps, corrupt ZIP and same-device/app/version validation; restore only missing files and stop on collision. Preview/export crash reports with no device deletion. Compare process CPU and RAM with Instruments where supported; check the embedded table, summary cards, Back to Apps, disconnect, unsupported service and closed monitor. Ensure old samples cannot populate a reopened view. Native AppKit and physical iPhone checks required.

## v2.1.1 separate IPA Installer

- Open App Manager (⌘⇧A) and IPA Installer (⌘⇧I) separately via toolbar and menu; verify all controls fit in light/dark and minimum main window, one device operation at a time. Select local IPA, pencil rename, validate Finder bytes/extension and unchanged library; refuse existing filename and symlinks. Test display name including localizations, fresh clone ID, install failure and successful per-app Auto Renew enrolment. Confirm renewal reuses name and identity. Check signed export/manual install, Setup and error details. App Manager preserves installed list, Copy ID, More device tools, inline Renew, Duplicate, backup, crash logs and embedded Performance. Check real device and macOS build before release.

## v2.1.2 USB recovery

- Test idle/static screen for 10 minutes (valid idle heartbeats must not trigger reconnect), scrolling/high motion for 30 minutes, lock/unlock, sleep/wake, repeated cable disconnect/reconnect, and temporary HID timeout with live video. Confirm input is not replayed and pending touch/key state is released before control resumes. Try mouse, keyboard and menu input while the release handshake is delayed; no input may queue behind it. Exercise clipboard polling, screenshot and performance sampling concurrently with HID. Simulate missing heartbeats, stuck keyframe, and an unresponsive embedded bridge. Check bounded retry/backoff, no parallel bridge processes, and recovery after the USB device returns. Verify explicit Reconnect, setup-required status and quit while retrying. During install/renew/backup, confirm bridge replacement waits for the device helper and does not restart that operation. Check recording finalization, audio behavior, CPU/RAM and Stream Diagnostics before/after. Record actual failures/recovery times; no hardware stability guarantee from portable tests alone.

## v2.1.3 profile-only renewal and App Manager polish

- Test an installed development app with no library entry (including one installed by another authorized signing tool), same local certificate and Apple team. Renew from the row: verify exact bundle and version remain, new profile UUID and later expiry read back, original app binary and app data unchanged, and actual launch after the old expiry. Confirm older equivalent profiles do not make the new date Unknown. Try incompatible certificate, changed capability, ambiguous profile, Store app, extension, expired profile and Apple refusing to issue a newer profile. Confirm cached IPA fallback only before profile installation and no fallback on lost ACK/readback. Check Auto Renew and batch serialization. Compare light/dark rendering, row hover/selection, button hover/press/disabled state, alignment, empty search, and all prior device tools on macOS. Never treat profile readback as proof of successful launch.

## v2.1.4 renewal eligibility and button alignment

- Refresh an authorized externally signed app with additional or wildcard InstallationProxy entitlements; ensure Renew is available if the same installed profile and local certificate qualify, including before the 24-hour automatic threshold. Verify exact profile compatibility, actual newer date and launch after old expiry. Confirm wrong identity, missing key, changed grants/certificates and extensions are rejected. No change to fresh IPA signing.
- In Light and Dark Mode verify icons and labels form a centered group with equal outer margins on inline Renew, Renew All, Duplicate, IPA Library, Copy ID, More, App Data Backup, Crash Logs, Performance Monitor, Refresh, Remove and Done. Check disabled/busy/hover states, installer actions and narrow row buttons. Existing native UI tests assert grouping configuration; a visual check on a Mac is required.

## v2.1.5 smart renewal recovery

- Put an authorized signed test IPA in the Xcode profile folder. Click manual Renew; confirm Move & Renew, check the original bytes and name in Recovered IPAs and all `.mobileprovision` files unchanged. Cancel or Renew Without Moving must preserve the original location; automatic renewal must never move files. Test a newer compatible embedded profile in a Sideloadly-named cache, wrong bundle/cert/grants, stale profile and failed Xcode build after profile issuance. No arbitrary cached binary installs; no second provisioning request during managed fallback. Verify accurate error lines, scroll/copy and actual app launch after previous expiry on a physical iPhone.

## v2.1.6 one-click renewal and account recovery

- Click Renew once with a compatible newer cached profile: no folder repair dialog, no file chooser, verify profile readback and actual launch. With a valid Xcode login and no cached profile, verify provisioning proceeds without a confirmation. Simulate a rejected Xcode account with both missing and saved IPA; verify cached profile recovery still works, no redundant signing fallback, a concise Open Xcode action, retained single-app row and no device mutation. Reauthenticate in Xcode and click Renew again. With a misplaced IPA and a non-auth provisioning failure, verify repair is offered only after failure and requires explicit consent. Test Auto Renew account rejection without a modal alert or repeated account attempts. Verify native build, real Apple login and iPhone launch separately.

## v2.1.7 fresh-profile renewal

- With an authorized development app and only its older compatible local Xcode profile cached, click Renew once. Verify the old exact-family local profiles are backed up before the Xcode build, other apps/wildcards are untouched, and original files are restored or retained in Profile Cache Backups without overwriting new cache files. Test cancellation, build failure, concurrent cache file replacement, and unchanged expiry. Verify newer Apple-issued profile readback and real app launch after the previous expiry. No reinstall, certificate revocation, fake expiry or claim that Xcode must issue a newer profile. Unchanged result retains the row and does not open a single-app modal; genuine failures retain error details.

## v2.1.8 certificate-compatible profile renewal

- On a physical iPhone, renew with an Apple-issued newer profile whose certificate list adds authorized certificates; verify the old signer remains included, old profile stays installed, expiry reflects the newer authorization, and the app launches after the former expiry. Where a full certificate fingerprint is reported by the device, check that an unrelated removed certificate does not block renewal; ambiguous common names or missing fingerprint must preserve all possible original signers. Reject wrong signer, changed capabilities, wrong team/device and stale dates before writing. Re-read current device identity and exact profile after provisioning; verify readback equals the requested profile. Test the existing saved-IPA fallback separately; never silently replace the original signing identity.

## v2.1.9 installer metadata and compact frame

- Select IPA offline; Rename IPA is labeled and changes only filename, no overwrite or managed-library rename. Check Apple Accounts opens the native picker and Test Key verifies only the chosen identity. Sign a legitimate test IPA with explicit custom ID, version and build; original bytes unchanged, signed plist and device metadata match, custom ID replacement checks identity. Test conflicting clone/custom ID, malformed values, already-signed install, managed renewal and duplicate preservation of edits. On macOS test compact 328 × 760 default, short displays, dark/light, corner fit, rotation, fullscreen, mini mode and aspect-locked diagonal resizing; no cropping or toolbar overlap. Real device and account validation required.

## v2.1.10 hairline mirroring frame

- Update from the v5 saved frame; confirm the new default is 294 × 760 points or display-clamped, and first portrait geometry fits the untouched window once. Verify manual resize, saved v6 frame, mini mode, rotation, full screen, short display and minimum 265-point width. Check 1-point decorative bezel, no extra accent outline or phone shadow, all dock/header actions visible, exact video aspect and corner hit-testing. Intentional letterboxing is allowed when the minimum control width or available display prevents an exact fit. No change to IPA signing or renewal.

- Rotate a portrait app into both landscape orientations (including already-landscape HEVC frames); window must become wide, retain all controls and return to the former portrait size. Rotate with resize lock, a sheet, full screen or during drag; verify deferred resize and no autosave corruption. Tap App Switcher on a Face ID iPhone, swipe individual cards to close, and confirm no automatic app killing. Verify Notification Center starts from the top-left edge in portrait and both landscape orientations, with no unintended Control Center activation; repeat manually only if a full-screen app defers the system gesture. Check stale device orientation rejects before contact, in-flight rotation releases the touch, and USB stays healthy for preflight refusal.

## v2.1.11 App Switcher and RAM controls

- On an unlocked Face ID iPhone, open App Switcher in portrait and landscape and manually close an unresponsive app. Verify the actual panel, not merely the HID acknowledgement; if unsupported, use manual swipe or double Home on Home-button devices. Check cancellation, rotation and session change release contact.
- Check the new RAM icon in light/dark at all window sizes; cancel its sheet and ensure no reboot; choose App Switcher and verify no reboot. With saved work, explicitly confirm Restart on the connected USB iPhone; verify only that device reboots, no command is replayed, unsupported diagnostics is reported, and unlock/reconnect restores input. Repeat with recording and device-operation guards. No physical-device result is implied by CI.

## v2.1.12 centered Home and header camera

- Confirm the circular Home button stays at the exact horizontal center in light/dark mode at minimum, default, large and landscape sizes. Check the pressed ring and release bounce; enable Reduce Motion and verify the animation is suppressed. Confirm a single click sends the existing Home action. The header camera must remain visible, not overlap other buttons, and retain screenshot/keyboard behavior. Check all remaining dock actions, mini mode and saved window resizing.

## v2.1.13 outline icons and quiet memory telemetry

- On an unlocked USB iPhone, confirm default-on Auto Memory Monitor polls no more than once per minute, with largest sampled process footprint (not total/free RAM) shown only in the tooltip. Toggle off and back on without any sheet, popup, restart, app close or HID action; confirm preference persistence, unavailable/unsupported service behavior and disconnection fencing. Check that new requests are skipped while recording, capturing screenshots, replaying/recording gestures or using the device workspace. Measure mirroring latency, device CPU and USB traffic with monitoring on/off; do not assert zero overhead.
- Check all eight new outline icons, neutral round Home, press animation, disabled/enabled appearances, and no overlaps at the supported window sizes in light and dark modes. Confirm camera stays in the header and every unchanged action still functions.

## v2.1.14 Smart Performance

- Compare identical 10-minute mirroring sessions with Smart Performance off/on; record Mac RSS, queue depth, skipped access units and end-to-end latency. Confirm idle video alone does not trigger adaptation, transient congestion does not change mode, sustained congestion adapts and calm samples restore balanced mode. Check manual Low Latency precedence, recording/recovery suspension, preference persistence and the speedometer toggle with no popup or device restart. Check that partial wire records survive buffer trimming. No performance gain or hardware validation is implied by portable tests.

## v2.1.15 USB recovery

- Briefly disconnect/reconnect the same USB iPhone repeatedly, including during developer setup, while playing a game, and during touch/keyboard input. Verify automatic recovery without replaying old commands, restarting the phone, or overlapping bridge processes. Record measured outage duration and diagnostics; do not claim uninterrupted video during physical link loss.
- Verify a single missing USB scan or enumeration error does not end a live session; two successful absent scans or a confirmed tunnel loss do. Test multiple phones, prolonged unplug, explicit Developer Mode required, repeated mount failures, and disconnection during a device operation. Verify no automatic retry of an IPA write and no change to Smart Performance or the UI.

## v2.1.16 local media path

- Compare identical 10-minute motion and scrolling sessions with v2.1.15 using the same phone, cable, display and settings. Record RX, enqueue, skipped AUs, queue size, CPU and HID ACK; use high-speed video for end-to-end latency.
- Exercise idle heartbeat, USB reconnect, rotation, recording with audio, and simultaneous opt-in clipboard sync and manual touch. Verify clean HEVC frames, preserved controls, no replayed input, and no new recovery loops.

## v2.1.17 build regression and window size

- Update from v6 saved frame: verify the new 304 × 750 point default, display clamping, unchanged window width on first portrait geometry, centered controls, complete aspect-fit image and correct touch mapping. Resize, quit and reopen to verify the v7 frame is retained; rotate landscape and back; confirm manual Fit Window to iPhone still works.
- Confirm previous USB recovery and local media optimizations on a real phone; regression tests cover DDI status classification and blocked status, not physical link speed.

## v2.1.18 tunnel recovery and keyboard

- Occupy the former port 8766 with an unrelated local process; launch the app, verify an OS-assigned loopback port, authenticated input and no effect on the unrelated process. Repeat USB disconnect/reconnect at least ten times; record tunnel-close timestamp, actual recovery time and any leftover processes. Confirm no overlapping bridge, stale input, unauthorized device action or interrupted device operation. Compare IORegistry and app logs during the same interval.
- With no Mac typing since connecting, tap a text field on the physical phone and on the mirrored screen; verify the software keyboard appears. Type from the Mac, hold/release modifiers, paste Unicode, then wait two seconds and tap the phone again. Verify idle HID retirement, no lost touch/keyboard reports, no video restart, no app closure, and correct input after reconnect. Confirm behavior on the actual iOS version; upstream virtual keyboard registration lifetime is device-dependent.
- Verify the v8 saved frame starts at 350 × 700 logical points on an adequate display; first portrait geometry preserves the frame and subsequent resizing is saved. Check landscape round-trip, image aspect and all controls.

## v2.1.28 — Warm USB recovery and taller App Manager

- Connect a single trusted iPhone, open Stream Diagnostics and note Bridge restarts. Repeatedly unplug/replug the same phone for a short interruption; confirm a new live picture and input without clicking Reconnect. The Python PID and bridge-restart count should remain unchanged on the warm path. Check the measured last warm reconnect duration; it excludes time physically unplugged and includes tunnel/video/HID preparation.
- While holding a drag/key, unplug and reconnect. Verify no old input, no stuck gesture, no controls enabled until a new keyframe and acknowledged release-all. Confirm the window/frame remains stable and status is non-live while holding the last image. Test rotation, clipboard, capture and audio after reconnect.
- Keep the phone unplugged, connect a different trusted phone, and verify automatic recovery does not switch to it. Use manual Reconnect to select a different phone. Test prolonged disconnect, cable chatter, locked device, unavailable developer services, and Quit during recovery. Verify cold fallback, no orphan bridge process and no repeated unauthorized pairing or mounting.
- Interrupt USB while an IPA/device operation is active; verify reconnect waits for the existing operation to finish and no install or renewal is replayed. Confirm a blocked setup still gives actionable guidance.
- Open App Manager on a large display and a small display. Verify width and card dimensions, equal spacing, search/filter alignment, table/footer containment and additional visible rows. Test light/dark appearances, Performance Monitor and IPA Installer; the installer size must be unchanged.

## v2.1.29 — Responsive bottom controls

- Resize the mirror window from 265 points through 350, 420 and wide landscape/fullscreen sizes. Confirm eight equal-sized icons, consistent center spacing, equal outer margins, no overlap, a neutral circular Home treatment, and three equally spaced shortcuts. Notifications must show Alerts when compact rather than truncated text; the tooltip and accessibility label retain the full action name.
- In Light and Dark Mode, hover each of the eleven bottom buttons; check that a rounded highlight and pointing-hand cursor appear, click for a darker pressed state and restrained release motion, and move away to remove hover. Test enabled, disabled, clipboard and Smart Performance states, menu dismissal, and Reduce Motion. The icon hit targets must not move or dispatch duplicate input. Confirm video, mini mode, header, App Manager, IPA tools, and fast USB reconnect remain unchanged.
- Wide-window regression: in both appearances resize 435 → 436 → 437 → 800 → 900 points and back to 437, 435 and 265. Verify the root fills the requested window, the host spans its full width, and only the visible panel stops growing at 420 points. Check centered margins and that the header and phone preview expand independently of the dock.

## v2.1.30 — Managed IPA update

- Install a small authorized development test IPA with Save original enabled, duplicate it, and give the two copies different names and distinct test data. Confirm a new IPA with the same original Bundle ID and higher version/build detects both exact installed copies; a same-name unrelated app must not appear. Verify both names, identity, data and version after updating only one copy, then the other. Confirm a batch updates both only after explicit selection; no app is uninstalled or newly registered. Check a same-version higher build and reject equal or older metadata, absent originals, incompatible profiles and unavailable signing keys. Confirm the new original is saved independently for future renewal.
- Select two disposable copies and simulate signing failure before install, wrong device, changed installed build, and USB loss before or during the iOS install. Verify no install after a failed preflight, no automatic retry, stop at the first failed copy, and preserve the previous IPA record until verified readback. After uncertain install, verify both archives remain and cached reinstall is blocked. Refresh on a verified new version; for an unchanged version, explicitly review the interrupted update after iOS settles. Confirm review only reconciles local metadata, never re-installs or uninstalls.
- In Light/Dark Mode, verify the existing installer fits, detection hint and Sign & Update label are legible, checkboxes start unchecked, separate-copy selection returns to the ordinary installer, and blocked matches do not silently create a new app. Verify original signing setup, renew/auto-renew, duplicate, rename and mirroring are unchanged. Run all native smoke checks before packaging. Only real iPhone testing can validate actual app data migration/retention.

## v2.1.31 — Recover while USB remains connected

- With a trusted iPhone still enumerated over USB, interrupt its media/HTTP session without unplugging the cable. Verify the native viewer requests retirement of the exact old session, receives acknowledgement, stops the old media observation and restores the new picture and input automatically. Record the reason, elapsed time, bridge restart count and last warm reconnect duration. Confirm no second tunnel overlaps the first, no DDI remount is needed on the warm path, and stale gestures or status records cannot re-enable old controls.
- Repeat rapid unplug/replug, transient tunnel-open failure after enumeration, long disconnect and phone lock/unlock. Check the bounded retry budget, no-ack/cleanup fallback, and no restart storm during an idle/static screen or deliberate pause. Verify that the same trusted device is selected and a different device is not controlled.
- Run with an active authorized IPA operation and a pending managed update; verify mirroring recovery does not interrupt that operation or change signing, installed identities, or IPA Library records. Confirm both existing release gates and the new portable tests pass. Actual hardware timing must be measured rather than inferred from the mock tests.

## v2.1.32 — Duplex USB tunnel reset

- With the previously selected iPhone still attached and trusted, reproduce a tunnel egress reset (`got connection reset in tun-read-…`); verify that either worker ending retires the old tunnel, without waiting for the opposite read worker or 12-second video heartbeat. Confirm no overlapping tunnels, stale input or duplicate commands. Measure recovery on a real iPhone and retain the bridge log if it fails.
- Connect a second trusted USB device after the original has been selected. Interrupt and restore the original connection; verify only the original normalized device identity is selected. With only the other device visible, confirm the viewer remains waiting and does not switch. With neither selected yet and multiple USB devices, confirm the initial ambiguous selection is blocked. If macOS does not enumerate the original, verify the status says the target is absent rather than pretending recovery succeeded.
- Repeat orderly Quit, manual reconnect, locked phone, idle screen, rapid unplug/replug, and USB reset during IPA signing/install. Confirm the existing active-operation guard, one-tunnel lifecycle and release-all acknowledgement remain in place. Verify installed apps, IPA Library, update and renewal are unchanged. Run native and AppKit gates before publishing.


## v2.2.0 — Unimirror and signing environment

- Verify v2.1.34 in-app Update and a fresh Unimirror ZIP, icon, original bundle identifier, saved library and preferences.
- Test healthy Xcode, Command Line Tools only, missing SDK, first launch incomplete, CoreDevice plug-in error, wrong UDID, My Mac-only destination and two phones. Confirm no generic registration or wrong-device install; verify the original profile's UDID and signer.
- Test known/unknown renew, interrupted verified upload and managed upgrade on disposable apps with test data; confirm actual launch and profile expiry after Apple provisioning. Verify Auto Renew pauses and the operation diagnostics exclude device IDs and account details.
- Test ten physical reconnect cycles, 10-minute motion, latency and CPU/RAM; record measurements, not assumptions.


## v2.2.4 — Auto Renew settings and verified history

- On a physical Mac/iPhone, enable Auto Renew for one disposable authorized development app. Check default 24h, then 48h/72h settings. Verify each setting changes only the eligibility window, preserves per-app consent and does not reset the one-attempt marker. Restore the default and confirm no unknown expiry is eligible automatically.
- Test successful profile-only renewal and cached-IPA fallback; compare history's previous/new dates to the actual installed profiles. Verify manual recovery leaves previous expiry Unknown if not visible, and launch the app after the previous expiry. For a multi-app manual batch that stops partway through, check verified successes and first stopped row only; no false success notification for the full batch.
- Simulate Apple returning unchanged expiry, a rejected Xcode account, USB disconnect/readback interruption and unavailable notification permission. Confirm failure history, no newly verified expiry, no automatic retry, and one opt-in failure notification when appropriate. Manual failures still show existing diagnostics. Test history offline, copy and clear with confirmation, restart persistence and independent notification toggles.
- Verify real embedded app/extension signing and renewal on a disposable IPA; only authorized per-bundle profiles, matching original identity and verified launch. Check that source and installed data remain intact. Test local release packaging and both legacy and current update paths from a writable Applications location.

## v2.2.5 — Background, menu bar and login

- On a fresh install, Launch at Login and background renewal are off. Verify the menu-bar Open, Renewal History, Update and Quit items. Closing the main window still quits when background mode is off.
- On a physical Mac, enable background mode and close the main window. Verify one due, explicitly enrolled test app renews on a trusted USB iPhone, remains launchable, and has a verified history entry. Verify no automatic second attempt and no trust prompt on an unpaired iPhone. Explicit Quit must stop checking.
- Enable hidden startup and Launch at Login; check System Settings approval, sign out and sign back in. The menu-bar icon should return without opening the main window or starting the mirroring bridge. Click Open (or click the Dock icon) to show the window and start mirroring. Disable Launch at Login and verify it does not start at the next login.
- Verify automatic renewal stays paused while an Update is in progress. On an installed v2.2.3 copy, try the in-app update after v2.2.5 is published and verify the relaunched build and settings.

## v2.2.6 — USB interruption and profile status

- With one trusted iPhone on USB and live video, briefly unplug and replug normally. Repeat after a longer pause and in portrait/landscape. Verify the frozen frame is labeled interrupted, no old touches are replayed, then verify fresh video and one new gesture after recovery.
- With a second device attached, remove the original target and leave the other device attached. Automatic recovery must not select it. Reconnect the original target; only it should resume. Explicit Reconnect still permits intentional reselection.
- With the Mac awake and a noncritical enrolled app due, note its old expiry and create disposable test data. Close only the main window with background enabled. Require a later verified expiry in Renewal History, successful iPhone launch, and the same disposable data. Unchanged expiry is not a pass.
- Check Profiles Now with no USB device, multiple devices, and one trusted device. Verify messages and last-check time; it must not request pairing, re-sign or reinstall anything.

### 2.2.23 Apple Accounts preview (macOS, separate development account)

- Full build only. Verify the client import check, then open Apple Accounts without a phone. Test cancel at credentials, verification, Team and certificate prompts. Check that credentials never enter diagnostics, history or process arguments.
- Sign in with a trusted-device code. Pick a Team. Verify no certificate is created without confirmation. Check the session in Keychain and switch between two signing keys. Relaunch and confirm selection. Test Key must ask separately for a new key.
- With a disposable app, test a new install and a renewal. Confirm no Xcode launch, no certificate revocation and no replacement App ID on renewal. Confirm profile contents and expiry on the iPhone. Try a second Team and verify renewal retains the original Team.
- Sign out of one Team. Confirm the other session, keys and installed apps remain. Test expiry, offline errors, wrong Team and unchanged profile. Verify automatic renewal pauses and no automatic retry occurs after sign-in.

### 2.2.24 Apple authentication repair

- On a full macOS build confirm the system TLS trust import check. With a separate development account, test sign-in before 2FA, trusted-device approval, then Team selection. Use Copy Error for failures; stage and recognized code should show, with no credentials, tokens or raw response body.
- Test offline, a rate limit if encountered, and cancel before/at verification. Do not force repeated failed attempts. Verify no certificate revocation, app removal, fallback provider or automatic retry.

### 2.2.25 Anisette provider selection

- Test fresh sign-in for Local and each optional Remote v3 provider on a disposable Apple development account. Verify provider choice and remote disclosure precede credential entry. Verify 2FA, Team selection, saved session, signed disposable app, and explicit refresh with the same provider after relaunch.
- Test cancellation before selecting remote, remote server failure, Apple 503, unavailable session, and provider state invalidation. Verify no automatic server switch, certificate revocation, app deletion or registration on renewal. Test two Teams using different providers, then sign out of one Team and confirm the other remains. Do not log credentials, provisioning blobs or developer tokens.

### 2.2.26 Sign-in flow

- Full macOS build: open Sign In and confirm the single email/password form, optional remembered email and remote permission; Advanced allows manual selection, cancel preserves credentials in the current form only, and choosing remote discloses the operator.
- Test first-use local-only mode, remote opt-in, fresh login, saved provider preference for the same email (and another email with a different Team), unavailable remote metadata, unsupported Apple challenge, and 2FA cancel. Ensure no retry or provider switch after provisioning/auth begins.
- Verify a single-Team login skips the Team picker, multiple Teams still request selection, and a missing certificate always requires explicit confirmation. Check remembered email is saved only after success and users can remove it. No passwords, codes, tokens or raw response bodies in prefs/logs. Test renew on the original Team after re-launch.
