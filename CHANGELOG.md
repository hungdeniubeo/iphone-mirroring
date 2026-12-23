# 2.2.26

- Single Sign In form with optional remembered email, automatic authentication choice, explicit Remote Anisette permission, and manual provider selection in Advanced. Show the trusted-device verification code dialog when Apple requests 2FA.
- Automatic selection prefers the previously successful provider for the same Apple Account/Team. With remote permission, check iLoader/SideStore metadata availability before choosing a provider; otherwise local only. No provider switching or password replay after provisioning or authentication begins.
- Skip the Team picker when Apple returns exactly one authorized Team, while preserving explicit key/certificate consent and all renewal identity checks. Live macOS authentication remains to be verified.

# 2.2.25

- Explicit Local Anisette or remote v3 (iLoader/SideStore) selection before Apple login. Use provider-issued client info and an isolated provisioning handshake; no password, 2FA code or developer session token is sent to the remote operator.
- Keep remote provider state and Apple session in one per-Team Keychain item and use the same provider for new profiles or renewal. Preserve legacy local sessions. No automatic provider switch, certificate revocation or re-provisioning after failure.
- Direct account authentication remains experimental; remote provider/API compatibility and actual sign-in require macOS live testing.

# 2.2.24

- Configure macOS system TLS trust before Apple Account SDK imports in the dedicated sign-in helper. Keep certificate verification enabled and require Requests 2.32.5 or later.
- Show safe authentication-stage diagnostics for Apple status codes, HTTP errors, TLS, local Apple services and unsupported challenges without exposing credentials or server response bodies. No automatic retry or certificate revocation.
- Direct sign-in remains experimental; live Apple verification must be tested on macOS.

# 2.2.23

- In-app Apple Accounts preview with trusted-device verification, Team selection, per-Team Keychain sessions, explicit certificate creation, sign-out and local key testing.
- Request development profiles from Apple without starting Xcode from the packaged installer. Preserve exact signing keys for existing renewals and pause automatic attempts on account errors.
- The new provider is experimental and depends on unofficial Apple services. Full builds bundle a pinned third-party client. Live sign-in and device testing are required before production use.

# 2.2.22

- Smart Renew checks Keychain and searches the home folder for missing signing backups and matching IPA files when needed. It reports incomplete searches and distinguishes Keychain errors from missing keys.
- Reveal unverified .p12 backups in Finder and check again after restoring a trusted identity. Review multiple matching IPAs from App Manager. Profile-only renewal remains the first choice.

# 2.2.21

- Select an installed app in App Manager and click Smart Renew. The check starts with the iPhone and Mac signing identities. No IPA selection is required to start.
- Prefer profile-only refresh, offer eligible LiveContainer handoff, and verify existing managed or linked archives. Explain blockers before asking for an IPA.
- For eligible external apps, check local recovery locations, Sideloadly caches and loose Downloads IPAs. Confirm a matching file before linking and review renewal separately. Recheck the build and archive digest before reuse.

# 2.2.20

- Smart Sign & Renewal automatically analyzes a selected IPA, local Apple Development identities, and matching installed apps on the trusted USB iPhone. Review recommended renewal, managed update, linked IPA, SideStore handoff, or explicitly separate installation routes.
- Inspect main executable encryption metadata, extension count, installed version/build, original Team, and compatible profile evidence. Block unsupported or ambiguous routes and explain missing keys or quota constraints; scanning never provisions, signs, installs or deletes.
- A confirmed profile-only Smart Sign renewal never falls back to reinstalling an IPA. Existing signing and installation preflights remain authoritative.

# 2.2.19

- Link a matching existing IPA to a development-signed app installed by another tool. The link is local and does not install or change the iPhone.
- Offer an explicitly confirmed manual renewal for linked external apps without installed extensions. Verify the original Apple Team, exact identifier, version/build, installed entitlements, private key and a newer profile before requesting an iOS upgrade without uninstalling.
- Show Link IPA and clearer signing-key guidance in App Manager. Unverified links are excluded from Renew All, Auto Renew and managed-app actions until the upgrade is verified.

# 2.2.18

- Inspect app extensions and choose exactly which to keep before signing. Removal applies only to the temporary signing copy, before requesting Apple development profiles.
- Preserve each saved app's extension selection for renewals, rename, duplicate and managed updates, with an explicit override for updates.
- Clarify Apple App ID quota recovery. Removing extensions can reduce required App IDs but does not reset the quota.

# 2.2.17

- Add manual Refresh for LiveContainer through SideStore on the connected iPhone. Verify a later compatible profile before reporting success.
- Rename the App Manager toolbar action to Reload List to distinguish it from renewal.

# 2.2.16

- Fix a signing preflight error on Xcode 27.3 that could report a ready USB iPhone as unavailable when duplicating an app.

# 2.2.15

- Name a separate app copy before installing it with Duplicate. The original stays installed, and its app data is not copied.

# 2.2.14

- Refreshed the mirror window with a violet palette, a quieter connection screen, and larger toolbar icons.
- Grouped Notifications, Settings and Network above the evenly spaced device controls; kept all actions and shortcuts.

# 2.2.13

- See profile expiry, Auto Renew enrollment, and the latest linked renewal result or next step in each supported App Manager row. Click a result to open its exact history entry.
- Open Shortcuts for Home, Lock, Rotate, screenshots, recording, and App Manager. Existing custom bindings are preserved.

# 2.2.12

- Expose the complete numbered Connection Help checklist as readable text to macOS accessibility tools.
- Keep the same Help and Stream Diagnostics layout and connection behavior.

# 2.2.11

- Keep the iPhone connected when the app is waiting for a device operation instead of suggesting a cable change.
- Distinguish controls that are still connecting and app issues from a missing iPhone. Reconnect behavior is unchanged.

# 2.2.10

- Add Connection Help with steps tailored to the current USB, setup, paused or recovering state.
- Offer Help on the standby screen when there is space and in the Device menu at all sizes. The live preview, controls and reconnect behavior are unchanged.

# 2.2.9

- Add an Update Recovery view to identify a verified previous copy linked to this installation.
- Show the saved bundle in Finder without restoring or opening it. Old unlinked folders are not selected and are not removed.

# 2.2.8

- Browse Renewal History in a searchable native window with outcome filters and clear previous-versus-verified expiry details.
- Open the exact local result from single-app renewal notifications. Older or cleared results still open the history without starting a USB operation.
- Show known due profiles separately from unreadable expiries in the menu bar.

# 2.2.7

- Extend View → Stream Diagnostics with a recent event timeline. Distinguish USB presence, tunnel setup, fresh video and acknowledged controls without assuming that every interruption is a cable fault.
- Copy a compact support report with build, counters and elapsed times. The separate Bridge Log stays local unless explicitly shared.

# 2.2.6

- Wait for the same USB iPhone to settle after a disconnect. Repeated short connections wait progressively longer, and automatic bridge fallback uses the existing bounded retry delay. Manual Reconnect is still immediate.
- Mark the retained preview as interrupted while USB is down. Refresh the standby artwork treatment, status colors and footer without moving controls or cropping the live screen.
- Show profile check time and enrolled-profile status in the menu bar. Check Profiles Now reads a trusted iPhone without starting renewal; renewal notifications open history.

# 2.2.5

- Leave Unimirror running when closing the main window with background Auto Renew enabled. It checks already-trusted USB devices without starting mirroring on a hidden launch. Existing per-app consent, expiry windows and renewal history still apply.
- Add a menu-bar icon for opening the window, viewing renewal history, configuring background and login behavior, checking for updates, and quitting. Background behavior and hidden startup are optional; Quit stops the app.
- Register optional Launch at Login using macOS Login Items. macOS approval may be required. Background renewal requires an awake Mac, compatible Apple provisioning, and an eligible trusted iPhone connected by USB.

# 2.2.4

- Choose a 24-, 48-, or 72-hour Auto Renew window in Device → Auto Renew Settings. The default remains 24 hours; existing per-device/app consent and one attempt per expiry are preserved. Changing the setting does not retry a previously attempted profile.
- Add Renewal History in App Manager and the Device menu, with up to 200 local results, old/new verified expiry, manual/automatic mode, copy and clear actions. Record a verified batch prefix and the first stopped target without claiming later apps were attempted.
- Notify when automatic renewal needs attention (including unchanged expiry), independently of success and expiry notifications. No new success notice or verified date without structured readback evidence; reminders never trigger a second signing operation.
- Share the verified packaging step with a local release script that runs tests, builds and packages the app. Publication is explicit and requires a clean, up-to-date main branch.
- Auto Renew still requires Unimirror open, a trusted USB iPhone and compatible Apple provisioning. Actual notification delivery, profile extension, app launch and data retention require physical-device validation.

# 2.2.3

- Show a native macOS notification after a successful verified Renew, Renew All or Auto Renew operation. The notification names a single renewed app or summarizes the completed batch.
- Present success notifications in the foreground and background, subject to macOS notification permission. Enable or disable them independently in Device → IPA Renewal Success Notifications.
- Show a green renewal-success status after App Manager refreshes. Failed, unchanged-expiry, interrupted and unverified operations do not emit a success notification.
- Preserve the signing, provisioning, USB verification and app data safeguards of v2.2.2. Native notification delivery and iPhone renewal still require physical Mac/iPhone testing.

# 2.2.2

- Add initial per-bundle provisioning and signing support for recognized embedded iOS apps (.app) and app extensions (.appex), retaining their binaries and resources instead of rejecting the whole package.
- Obtain and validate an authorized Apple Development profile for each embedded bundle, enforce the same signing identity and team, and verify each signature before signing the parent application.
- On IPA-based renewal, reject embedded profiles whose expiration has not advanced beyond the previous app expiry. Reject malformed embedded bundle metadata with a clear error.
- Add regression coverage for valid and malformed extensions, distinct provisioning profiles, signing order, preserving extension resources, and rejecting insufficient renewal expiry. Existing unsupported bundle types and unauthorized capabilities remain fail-closed.
- Real iPhone installation, extension functionality and renewal still require physical-device validation with matching Apple-issued profiles. No IPA or iPhone data is included in this release.

# 2.2.1

- Correct the legacy in-place update: on launch, safely migrate the exact `iPhoneMirror Unified.app` filename to `Unimirror.app` if the sibling destination is free, before starting USB or automatic renewal. Keep the bundle identifier, preferences, IPA Library and signing records; never overwrite an existing app or symlink. Keep the existing update backup. If the immediate relaunch fails, attempt to restore the original path.
- Use the supplied ICNS under a new resource name and assign it directly to the running application's Dock icon. Verify its SHA-256 in both packaged archives.
- Redesign the waiting screen with the supplied artwork, dark violet background and Unimirror wordmark; use short, readable connection states, the brand accent on Update, and visible version in the title bar. Preserve the rectangular live image, control positions, input handling, signing, renewal and recovery logic.
- Native macOS launch, Dock refresh and the migration from a real v2.2.0 installation require physical Mac validation. If a separate old Dock shortcut persists, remove that shortcut and pin the newly launched app; do not delete the IPA Library.

# 2.2.0

- New Unimirror name and original supplied icon. Fresh installs use Unimirror.app; the legacy release archive remains available for the v2.1.x in-app updater. Preserve preferences, saved IPAs, app IDs and local signing identity.
- Signing Doctor checks USB pairing, key availability, first-launch Xcode setup, iOS SDK and the exact iOS destination. Fix ambiguous destination selection and distinguish CoreDevice/component errors from Apple profile refusals. For existing renewal only, a generic iOS build can request a compatible profile when the exact destination is unavailable; device registration is disabled on that path and the Apple profile must still authorize the exact iPhone and original signing identity.
- Recheck cached renewal/rename/custom replacement targets immediately before verified USB installation; use Upgrade for verified replacements and managed updates. Preserve the prior IPA manifest until atomic replacement. Never automatically uninstall or retry an uncertain write.
- Add a privacy-preserving session operation summary and pause automatic renewal on signing environment failures. Real Xcode installation, provisioning, physical iPhone behavior and timing still require device testing.
- Verify version/build after signed installation and the new profile after IPA renewal. Store last-issued profile metadata separately from device expiry, preserve previous library records atomically, and retain a source archive if the write outcome is uncertain.
- Verify the extracted app runtime on the local Mac before replacement; guard active device operations/recording, retain the previous app and acknowledge native startup in the new updater. If opening fails, restore the old bundle; if acknowledgement is missing, keep the backup for manual rollback rather than risk replacing a running app. Legacy v2.1.x updater retains its existing backup mechanism.
- Keep the proven USB recovery state machine but distinguish transport loss from media-session recovery in diagnostics. Hardware FPS/reconnect performance and complete data retention are not claimed from mocked tests.

# 2.1.34

- Explicitly request signing attributes from the iOS installation database for manual Unknown-expiry renewal, including custom Bundle IDs. Reject conflicting metadata rather than replacing it.
- When the device does not expose a certificate fingerprint or matching profile, permit a confirmed manual recovery only with the original saved IPA and Keychain identity, matching live App ID/team, exact reported entitlements, and corroborating development signer metadata. Reject contradictory signers, missing identity or entitlements, and incompatible profiles. A signer name is not a certificate fingerprint.
- Use the iOS Upgrade command after rechecking the installed app and verified USB upload. Never uninstall, silently change identity, or automatically retry. Keep Auto Renew and Renew All eligibility unchanged. Real-device metadata availability and successful launch remain subject to physical-device testing.

# 2.1.33

- Add individual manual Renew recovery for managed apps whose profile expiry is Unknown. Require the original device-scoped saved IPA, matching version/build, original signing identity and corroborating installed signing evidence; never guess from a display name or Team alone.
- Request a valid compatible Apple development profile, preserve the exact Bundle ID, name, version, build and authorization, verify again before installation, and never uninstall or automatically retry. Keep unknown-expiry apps out of Auto Renew and Renew All.
- Show the recovery action and explain failures without inventing an expiration date. If iOS does not expose sufficient signing evidence or Apple rejects provisioning, stop without installing.

# 2.1.32

- Detect termination of either direction of the pinned userspace TCP tunnel, including the reported `got connection reset in tun-read-…` failure. Retire the failed tunnel immediately instead of waiting for the opposite reader or the video heartbeat timeout. Observe both workers without cancelling the surviving worker; the existing upstream lifecycle lock still serializes cleanup and tunnel replacement. Ignore unrelated service errors and ordinary video stalls.
- Rediscover the previously selected iPhone by its exact normalized USB identity, even if another USB device is connected. Require two consecutive successful observations of that identity, tolerate equivalent case/hyphen representations, and never switch to a different device automatically. Initial selection still requires one unambiguous device. Report whether the selected device is absent or the USB service is unavailable.
- Preserve the shorter recovery timeout budget when replacing a previously live native stream. Keep existing warm-reconnect, epoch/token fencing, input release acknowledgement, bounded cold fallback and active IPA operation safeguards. No changes to IPA signing, installation, renewal, app data, or layout.
- Add deterministic regression coverage for either tunnel worker exiting, observer cancellation, unrelated logs, recovery from the reported reset while the phone remains enumerated, and exact rediscovery with multiple USB devices. Real-world latency, cable stability and USB enumeration still require hardware verification; the software cannot recreate a physically unavailable connection.

# 2.1.31

- Recover failed media sessions even if the same iPhone remains connected over USB. After bounded local stream recovery, the native viewer requests retirement of the exact old bridge session through its private status directory. The bridge acknowledges, releases the old media observation when possible, closes the old tunnel and opens a fresh one without waiting for a physical USB detach. Fence stale requests, callbacks, status records and input; do not interrupt an active IPA/device operation.
- Escalate a previously live stream sooner: use an 8-second codec/keyframe attempt and a two-failure recovery threshold with at least 5 seconds elapsed. Retain the existing cold-start and legitimate device-pause grace. Bound acknowledgement and teardown waits; fall back to the existing process restart if the bridge cannot retire the old session.
- Retry transient tunnel-open transport failures up to twice even when USB is already present. Do not retry authorization, device-identity or unsupported-service failures as transient errors. Limit eager media initialization on a warm reconnect to 10 seconds before lazy stream recovery, and report the tunnel/video startup stage separately. Keep one tunnel at a time and require the new keyframe and input-release acknowledgement before enabling controls.
- Preserve the v2.1.30 managed IPA update, signing, App Manager and renewal code unchanged. Add regression tests for unchanged USB presence, exact-session recovery requests, stale status fencing, bounded retries and previously-live stream recovery. Native macOS compilation, actual iPhone behavior and reconnect duration still require verification; software cannot restore an unenumerated or physically disconnected USB device.

# 2.1.30

- Automatically detect the original app and managed duplicate copies using the device-scoped IPA Library's exact original Bundle ID. Show the number of eligible installed copies in IPA Installer and offer Sign & Update with a separate, initially unchecked selection for each copy. Do not match apps by display name or the generated identifier prefix. Require a strictly newer numeric version or, within the same version, a newer numeric build. Keep manual installation and explicit separate-copy installation available when appropriate.
- Preserve the selected installed Bundle IDs, Apple Team, original signing keys and application identifiers, display names, clone/custom-ID records and existing per-app Auto Renew preferences. Do not uninstall or create a new app ID during managed update. Preflight and sign all selected copies before the first install, verify the USB upload, recheck the exact device and app before each Install request, then read back the resulting version/build and signing identity before publishing the replacement IPA Library record.
- Stop the batch on the first error, without automatic retry or rollback. Keep the previous saved IPA until the update is verified. If the result is ambiguous, retain both IPA archives with a durable pending journal and pause cached-IPA actions for that copy. Refresh automatically reconciles a verified new version; if still pending, use App Manager > right-click the app > Review Interrupted Update to explicitly verify the current app and repair only its local archive record. No app is installed or removed by this review.
- Keep the installer and manager layout, standard Install/Renew/Duplicate workflows, mirroring, reconnect, clipboard and existing controls. Reduced capabilities remain opt-in. Managed update requires an intact saved IPA and matching installed development profile; no automatic update for unmatched or equal-version/build archives. Back up important data, close the selected apps before updating and use only authorized IPAs. Native AppKit build and real-device data preservation require macOS/iPhone validation.
- Add portable regression coverage for exact-origin matching, numeric version/build order, original and duplicate updates, selected-copy isolation, wrong identity/build/device provenance, preflight signing failures, interrupted USB install, and pending journal reconciliation; add native installer smoke assertions without weakening existing release gates.

# 2.1.29

- Fix an unreleased AppKit wide-window regression: a full-width dock host now centers the capped 420-point panel without constraining the root view. Keep the 800 × 600 smoke checks in both appearances, validate the root's width and height, and cover resizing across the 436-point cap threshold and back to compact windows.
- Rebuild the bottom control panel around eight evenly spaced, equal-sized icon buttons. Increase the outline glyphs from 18 to 22 points and expand the dock to the available window width with 8-point side margins, capped at 420 points. Keep the original action order and neutral circular Home emphasis, not an artificially offset center slot.
- Give all eleven bottom controls visible hover and pressed states, a pointing-hand cursor, and a restrained 170 ms press animation that respects Reduce Motion. Preserve disabled and meaningful active states and Light/Dark Mode. Align the three quick shortcuts in equal-width cells; use Alerts on compact windows and Notifications where space allows.
- Keep the existing header, phone aspect, minimum/default window dimensions, mini mode, App Manager, IPA Installer, and v2.1.28 warm reconnect logic. The dock grows from 64 to 70 points where height permits.
- Add portable geometry tests across widths 265–900 and heights 64–70 points, state-feedback tests, and updated native AppKit smoke assertions. Physical pointer behavior and visual appearance still need macOS verification.

# 2.1.28

- Recover a verified USB detach with a fresh tunnel, fresh private loopback port/session token and new HEVC/HID state inside the same Python process. Avoid redundant DDI preparation on that path; fall back to the existing cold setup when the tunnel cannot be recovered safely. Keep the previously selected iPhone across automatic recovery; manual Reconnect can select another phone.
- Listen to USBMux attach/detach notifications with 150 ms debounced enumeration fallback and 100 ms stable discovery checks. Fence stale requests and callbacks, retain the last rendered frame with non-live connection status, preserve the window and wait for active device operations before reattaching. Require a fresh keyframe and release-all acknowledgement before re-enabling input.
- Add last warm reconnect duration to Stream Diagnostics (tunnel start through live control acknowledgement). Increase App Manager's height from 650 to up to 750 points where the display allows, with the extra room for the installed-app table; keep the original width, card sizes, controls and IPA Installer.
- Add deterministic tests for USB notification handling, repeated same-device reconnect, cleanup failure, per-session authentication and resume fencing. Actual reconnect latency, frozen-frame behavior and macOS layout still require physical-device/native testing.

# 2.1.27

- Reduce redundant App Manager table reloads, stat-card redraws and button restyling without changing the layout or device operations.
- Absorb short HEVC bursts while draining immediately; preserve the newest complete recent keyframe suffix when overloaded, never decode orphan deltas, and flush once for a recovery key. Bootstrap only from a fresh key rather than a cached picture. Separate codec/PLI calls from clipboard and diagnostics. Keep source resolution and use Retina-aware compositor scaling, not per-frame CPU/AI upscaling. Add a single quiet-after-motion source refresh, with no periodic idle or mid-motion IDR requests and no speculative bitrate setting.
- Shorten missing-heartbeat detection to 12 seconds, keyframe recovery to 9 seconds, bounded retry backoffs and confirmed USB-detach discovery. Restart immediately after confirmed lost bridge exits; preserve the process fence, protected device operations, the 45-second legitimate device-pause grace and signing safeguards.
- Add offline regression tests for keyframe suffix selection, quiet quality refresh and reconnect thresholds. Actual latency, visual quality and USB reconnection still require macOS/iPhone measurements.

# 2.1.26

- Redesign the three App Manager statistics to match the reference: equal 208 × 112-point neutral cards, soft green/orange/blue icon tiles, compact status pills, subtle shadows, large tabular counts and consistent label/value baselines. Use a subtle blue outline for renewal-ready apps and adapt the palette for Dark Mode.
- Keep the 960 × 650 manager window and existing app operations. Reflow only the list heading, search and scrolling table to make room for the cards. Counts retain their original meanings and remain device-wide, not search-filtered; badges distinguish healthy, due, expired, empty and offline states without inventing signing status.
- Add portable metric and geometry tests and native AppKit containment/alignment smoke checks. The actual macOS rendering remains subject to native CI and visual verification.

# 2.1.25

- Make IPA Installer and App Manager errors actionable: show a plain-language cause and recovery steps above selectable technical diagnostics. Distinguish unavailable Bundle IDs, explicit App ID limits, missing/expired profiles, Xcode login, signing keys and identity mismatch, unsupported capabilities, device authorization, USB, Developer Mode, storage and invalid IPAs. Keep the original diagnostic in Copy Error. For a rejected custom ID during Quick Install, offer Edit Bundle ID without automatically changing it or retrying.
- Classify explicit Apple provisioning rejections before trimming the Xcode output, preserve the primary diagnostic, and stop futile renewal fallback for these confirmed pre-install rejections after checking compatible cached profiles. Never infer a registration limit from a generic missing-profile message. Keep existing signing safeguards, layout, clipboard and rename behavior.
- Add portable regression tests for diagnostic precedence, preserved error codes, and safe recovery guidance for updates versus new installs. Native dialog interaction and real Apple responses still need macOS/device validation.

# 2.1.24

- Give the top toolbar a fixed 6-point gap instead of 1 point, smaller 16-point outline glyphs inside the existing 22-point controls, and clean neutral icons with hover/press backgrounds. Keep accent color for Update and the pinned state; all actions and keyboard shortcuts remain unchanged.
- Reserve the entire action group before laying out connection status. Use a full status chip at normal widths and a centered status dot with tooltip at narrow widths. Preserve the existing 265-point minimum and 350 × 700 default window, lower controls, video geometry, and IPA/clipboard features.
- Add portable sizing assertions and AppKit smoke tests for spacing including Update, status adaptation, and no overlap in light/dark mode and all tested window sizes. Native UI appearance still requires macOS verification.

- Correct the unreleased compact-window regression by laying out the six header controls and status chip within their assigned bounds instead of propagating a preferred status width through nested Auto Layout. Keep the 6-point spacing and 265 × 440 minimum. Test every integer width from 265 to 900 points and exercise compact/expanded transitions on macOS; retain the original containment checks and print actual window/root/control frames on failure.

# 2.1.23

- App Manager: click a Bundle ID to copy its complete installed identifier, even if the row is truncated. Right-click a row for View Bundle ID and Copy Bundle ID. Full IDs are selectable and wrap in a separate dialog; row actions bind to the exact device, bundle and version, not selection. No new columns or changes to app data.
- Redesign the top mirroring toolbar with matching resolution-independent rounded outline icons, light/dark-aware tiles, clear pin/capture states, and a smaller matching Update glyph. Keep all existing actions, button widths, alignment, spacing and window dimensions. Preserve the clipboard, IPA installer, and optimized rename behavior.
- Add native UI smoke checks for exact row targeting, full-length clipboard text, view layout, and toolbar alignment at all existing test window sizes. Native compilation and actual UI interaction require macOS CI.

# 2.1.22

- Speed up managed Rename & Install: reuse the original Apple-issued unexpired provisioning profile read from the connected iPhone before scanning the Xcode cache or requesting provisioning. Validate the CMS, exact app/team/key, grants and non-decreasing expiry before signing and recheck against the installed profile before USB installation. Fail early if the original Keychain identity is unavailable.
- Keep the original library IPA and its manifest identity. Take one private SHA-256-verified temporary snapshot instead of hashing and saving a second permanent archive. Prepare and atomically replace only the display-name manifest after successful installation; preserve original IPA and record on pre-install failure. Retain full code signature and USB readback validation; no uninstall or jailbreak.
- Keep all v2.1.21 fixes, clipboard and layout unchanged. Actual rename still requires a signed update, and elapsed time/data retention must be measured on a real iPhone.

# 2.1.21

- Fix Rename & Install for managed apps whose Apple development profile authorizes multiple certificates. Reuse the saved installation's certificate when authorized by all matching profiles; honor exact device signer fingerprints and reject contradictory evidence. Do not weaken generic custom Bundle ID replacement checks.
- Recheck the original archive digest, installed build/version, exact bundle/application identifier, selected certificate and signed display name before installation. Keep the original app in place and let iOS validate the update. Keep the v2.1.20 two-way clipboard changes and existing layout. Physical iPhone rename and data retention still require real-device testing.

# 2.1.20

- Enable two-way plain-text clipboard sync by default for connected sessions, with a saved on/off preference. Detect new Mac clipboard text in other applications at a 100 ms polling interval; skip standard concealed/transient clipboard markers. Keep manual Push/Pull as fallback.
- Remove the one-second receive suppression, preserve the event cursor across retry, coalesce rapid host copies, reconcile crossed writes, and avoid echoing received text. Explicit Cmd+C asks for a verified fresh phone clipboard change; Cmd+V waits for the device SET reply before sending the paste chord. Keep automatic writes off the interactive HID pool.
- Sync is local over the connected device; turn it off before copying sensitive text. Text only, not images or files; iOS pasteboard permissions, response times and real-device behavior require testing. No IPA signing or layout changes.

# 2.1.19

- Fix Bundle ID editing, local text shortcuts, clearing and original-ID reset. Manual IPA selection suggests the original identifier; empty keeps automatic signing and separate copy remains available.
- Add aligned per-row Rename App controls for installed apps with a matching saved IPA and development profile. Re-sign and reinstall with the exact existing Bundle ID, matching signing identity and build; retain the new name for future renewal. No uninstall or data migration is performed.
- Preserve fixed row geometry and reserve expiry/action space. Real iPhone rename and data retention require device validation.

# 2.1.18

- Replace the fixed native HTTP port with an OS-assigned loopback listener. Publish the actual port only after bind, use per-session token/host validation and defer client setup until the listener is ready. Confirmed outer tunnel closure triggers immediate session recovery; cancel stale API requests and use a bounded faster shutdown for a confirmed lost transport. Keep single-process restart fencing and never kill another viewer or unrelated port owner.
- Treat an explicit USBMux device-not-found race during developer setup as transient. Preserve existing USB enumeration, Smart Performance, recording and IPA workflows.
- Prevent empty release reports from registering a virtual hardware keyboard; after real Mac typing, attempt idle HID retirement two seconds after all keys are released, deferring while touch is active. This avoids eager keyboard suppression and is intended to restore iOS software keyboard availability without restarting video or the phone. First Mac keystroke after retirement can incur HID setup delay. Real iPhone testing is required; no physical-link stability or keyboard visibility guarantee is claimed.

- Set the default portrait window to 350 × 700 logical points (46 wider and 50 shorter than v2.1.17); migrate the saved frame once and retain aspect-fit video and proportional resizing.

# 2.1.17

- Fix stale DDI regression tests after the v2.1.15 setup state-machine change. Test all four setup outcomes with deterministic USB mocks, and verify the coordinator reports actionable Developer Mode failures immediately and blocks after three persistent failures. Preserve automatic reconnect and the v2.1.16 media transport improvements.
- Make the default portrait window 304 × 750 logical points (10 wider, 10 shorter). Use a fresh saved-frame slot once; keep the chosen size on first portrait geometry, proportional resizing, landscape restoration and manual Fit Window to iPhone. Preserve aspect-fit video and all dock controls.
- Full portable regression suite must pass before native compilation and release. Real macOS layout, USB and performance still require validation.

# 2.1.16

- Reduce unnecessary copying of complete HEVC records by parsing fresh chunks directly and buffering only incomplete tails. Preserve fragmented-record validation, payload ownership, and the original wire format.
- Read already queued video/audio without installing a timeout per ready record. Use vectored HTTP chunk writes on the packaged Python 3.13 runtime where supported, preserving write-buffer limits, idle heartbeats, and HEVC keyframe recovery.
- Route automatic clipboard writes outside the dedicated interactive HID connection pool. Preserve acknowledged input, USB recovery, original source quality, recording and UI. This optimizes host-side processing, not the negotiated USB link speed; real-device latency/FPS improvements require measurement.

# 2.1.15

- Detect confirmed USB detach using debounced host enumeration and react immediately to a reported dead tunnel instead of retrying a stale stream. Automatically restart only the Mac bridge; never restart the iPhone.
- Confirm stable USB discovery, wait for the same selected phone during interrupted developer setup, retry transient setup failures, and shorten bridge restart backoff to 0.8–12 seconds. Keep explicit setup-required states and the existing device-operation and input-session safeguards.
- Include HTTP stream completion error domain/code in recovery diagnostics. Preserve Smart Performance, UI, screenshots, audio and IPA workflows. Physical USB reliability and recovery time still depend on the cable, port, macOS and iOS; real-device validation is required.

# 2.1.14

- Replace background iPhone RAM polling with silent Mac-side video queue adaptation based on sustained congestion. Return to balanced mode after calm samples; preserve manual Low Latency and suspend automatic changes while recording or recovering.
- Release unused large parser storage periodically without discarding partial records; disable local HTTP caching for the video/API sessions. Show queue mode and buffer-trim counts in tooltips and Stream Diagnostics.
- Replace the RAM chip with a matching outline speedometer. Keep the circular Home, camera, other controls, existing USB and IPA workflows. No app closures, iPhone restart or system-wide RAM purge. Measured performance improvements and real-device validation remain unverified.

# 2.1.13

- Replace the Refresh RAM dialog with a silent, default-enabled, user-toggleable read-only Auto Memory Monitor. Sample the existing authenticated process telemetry no more than once per minute while connected and idle of guarded device operations; show the largest observed footprint in a tooltip, not total memory or reclaimed RAM. Cancel stale samples and suppress popups; never restart the phone, close apps or force memory pressure. Use a custom eight-glyph rounded outline dock icon set with native template rendering and a neutral circular Home button. Preserve all other actions, layout, screenshots and signing operations.

# 2.1.12

- Put a round 30-point Home button at the exact center of the bottom dock, with accent ring, pressed feedback and a short release bounce that respects Reduce Motion. Move Screenshot to the top header, retaining its keyboard shortcut and device screenshot behavior. Preserve all other controls including App Switcher and Refresh RAM, the 265-point minimum window, and proportional resizing. Add portable geometry and native overlap/centering checks.

# 2.1.11

- Add a compact Refresh RAM dock button and Device/More menu action. Offer an explicit choice between opening App Switcher and restarting the connected USB iPhone through diagnostics after confirmation. Never kill apps in bulk or claim an unsupported live RAM purge. Restart may disconnect mirroring and lose unsaved work; unlock after reboot. Improve Face ID App Switcher with in-bounds bottom-edge contact and repeated held samples; add an explicit double-Home alternative. Retain session/orientation fences and the existing 265-point minimum window width. Hardware validation remains required.

# 2.1.10

- Hairline mirroring frame: 1-point phone bezel, 2-point screen inset, 1-point outer side padding; remove redundant colored outer outline and decorative phone shadow. Narrower header/dock retain all existing actions; portrait default 294 × 760 points, minimum width 265. Fit Window to iPhone uses actual stage height, with one automatic portrait fit for a new untouched saved-frame slot. Preserve rectangular video, touch mapping, proportional resize and saved user sizes. Automatically widen and shorten the entire window for landscape video, then restore the portrait frame without overwriting its autosave. Add App Switcher (Face ID bottom-edge swipe, pause and release) to the dock; fix Notification Center gesture origin and separate device orientation fencing from render/touch rotation for pre-rotated frames. Signing and renewal operations are unchanged.

# 2.1.9

- Reorganize IPA Installer into file, USB device/Apple Account, signing metadata, and install controls. Explicit Rename IPA button, Xcode account entry, Team / Key setup, editable display name, destination Bundle ID, version and build. Preserve overrides across managed renewals and duplicates; validate before signing, check custom-ID replacement identity, never alter the source archive except an explicit filename rename. No separate account-password storage or private login implementation.
- Slim mirroring frame: 3-point bezel, 6-point inset, 328 × 760 default (display-height limited), smaller shadow, border and chrome gaps. New saved-frame slot for this layout; native aspect lock, full rectangular video/touch mapping, seven-button dock and quick system shortcuts retained.

# 2.1.8

- Fix false profile-only renewal rejection when Apple returns an expanded certificate authorization set. Require the installed signer(s) to remain authorized rather than requiring identical sets. If the device reports a full matching certificate fingerprint, use that exact signer; otherwise conservatively preserve all possible old signers, never guess from a certificate name or team. Apply the same directional compatibility to expiry display, stale local cache isolation, and provisioning validation; independently recheck device metadata before writing, and verify the exact replacement profile on readback. Reject truly missing signers with a specific explanation. Keep one-click Renew and existing managed IPA fallback without changing signing identity, deleting profiles or modifying app data.

# 2.1.7

- Fix the stale-local-profile provisioning path: if no newer compatible cached profile exists, temporarily isolate only exact-family older Xcode profiles on the Mac before the direct renewal provisioning build. Restore without overwriting newly generated files; keep original bytes and a recovery journal if interrupted or conflicting. No device profile deletion, certificate revocation, app uninstall or change to bundle ID. Based on Apple's documented automatic-signing cache refresh.
- Distinguish an unchanged Apple expiry from a failed USB install. Keep the app row available, skip redundant IPA fallback and display a concise unchanged-expiry status without a modal for single-app Renew. A newer compatible Apple-issued profile is still required; an unchanged result never counts as renewed.

# 2.1.6

- Start normal single-app Renew immediately; defer optional misplaced-IPA repair until actual provisioning failure. Recover cached profiles first. Classify Xcode account rejection before trimming diagnostics, stop redundant IPA fallback on login failure, retain the app row after single-app preflight failures, and offer Open Xcode for account recovery. No password collection or Apple authentication bypass. Auto Renew avoids modal alerts and pauses further automatic attempts on that device after rejected login until successful manual renewal or app restart.

# 2.1.5

- Smart Renew recovers newer compatible profiles from local cached signed IPAs and rechecks the Xcode profile cache after a failed build. Retains exact app identity, certificate family, capabilities, device authorization and newer-expiry checks; never silently reinstalls an unverified external cached executable. Existing managed IPA fallback is retained without a duplicate provisioning request.
- Detect IPA archives misplaced in Xcode provisioning folders; offer explicit manual permission to move valid archives to a private Recovered IPAs folder without overwriting or deleting profiles. Improve actual Xcode diagnostic selection and make error details scrollable/copyable. Automatic renewal never moves files.

# 2.1.4

- Fix false Renew-disabled state for already installed development apps whose reported entitlements cannot be compared by the fresh-IPA signing validator. Profile-only refresh does not rewrite executable entitlements; keep exact App ID/team, device, original certificate set, equivalent grants, extension checks, newer expiry and readback. Improve distinct certificate/capability error messages. Fresh IPA signing is unchanged.
- Center icon and label as a single group on App Manager and IPA Installer buttons, including inline Renew and disabled/busy states. Keep the existing neutral styling and hover feedback. Add regression and native smoke checks.

# 2.1.3

- Renew compatible installed development apps without the original IPA: obtain an Apple-issued newer profile for the exact installed identifier, device and existing certificate/capability family; install only that profile and verify readback. Use a matching cached IPA only after preflight failure, never after a profile write attempt. No old-profile deletion or uninstall. Auto Renew keeps its per-app opt-in and 24-hour rule.
- Refine App Manager with neutral light/dark surfaces, soft card shadows, subtle metric accents, clearer green renewal buttons, subdued selected rows, actual icon/fallback tiles and native hover/press states. Preserve IPA Installer, device tools and USB recovery.

# 2.1.2

- Recover automatically from HID timeout/backlog and a stalled video transport; wait for a fresh keyframe after device pause and acknowledge release-all before enabling the toolbar. Detect missing complete-record heartbeats, not low FPS. Bound keyframe requests, preserve the recovery budget across short-lived reconnects, and escalate persistent failures to a backed-off bridge restart. Defer bridge restart during device operations and prevent overlapping bridge processes; reduce App Nap while connected without preventing sleep.
- Isolate HID requests from the general HTTP pool and keep all user input disabled until the release-all handshake succeeds. Fence queued and in-flight input to the exact media session, never replay failed commands, expose recovery diagnostics, and add portable recovery/session-race tests. Keep USB-only scope, existing HEVC quality, UI and IPA operations.

# 2.1.1

- Split IPA Installer and App Manager into separate native sheets with independent toolbar/menu entries and shared device-operation locking. Add selected-app details, Copy Bundle ID and More device tools to App Manager.
- Add a pencil to rename the selected local IPA without changing its contents, optional signed app display name (including localized names), separate-copy installation, saved originals and explicit Auto Renew enrolment on successful installation. Preserve existing profile-based signing/export, original signing identity and renewal metadata. No wireless or tweak injection.

# 2.1.0

- Redesign App Manager with device overview, three profile counters, wider searchable app table, inline Renew, and dedicated device tools. Add per-app opt-in Auto Renew for matching saved IPAs due within 24 hours (one automatic attempt per expiry while connected and open; manual retry on failure).
- Duplicate a saved original into a unique independently renewable bundle without copying its data. Backup and restore exposed shared Documents as a local validated archive (same device/app/version, no intentional overwrite). Browse, preview and export accessible crash reports without deleting them. Add an embedded native iPhone CPU/physical-memory process monitor with summary cards and a live process table inside App Manager using the active USB developer session.

# 2.0.3

- Add compact labeled Notifications, Settings and Network shortcuts above the existing dock, preserving window width and all original controls. Add Device/More shortcuts for Control Center (including Home-button models), full Wi-Fi settings and LTE/5G settings guidance.
- Send orientation-aware, acknowledged system gestures and request Settings through the existing trusted device session. Open native iOS network controls rather than guessing their customized positions or claiming to toggle radios. Keep the USB transport and add regression/layout checks.

# 2.0.2

- Add a compact green Renew button beside each eligible installed app's profile expiry, aligned in the same row. One click starts the existing guarded signing/install operation directly; refresh expiry after success. Bind the action to the exact device, bundle and version, disable concurrent actions, and explain missing originals/unknown expiry. Keep batch confirmation and all existing signing protections.
- Expand the installed-app list to make room without compressing the original name, version or date columns. Add portable identity/eligibility and native alignment/busy-state smoke checks. Includes v2.0.1 video recording with iPhone audio.

# 2.0.1

- Record iPhone audio by default with screen recording, even if Mac audio playback is off. Encode stereo 48 kHz AAC on an independent bounded writer, then combine with original HEVC without re-encoding video. Preserve the video and provide an explicit warning/separate audio file when audio fails; do not capture Mac microphone or system audio.
- Estimate audio placement using the same monotonic host clock as video, trim pre-roll and preserve larger gaps; add portable timing tests and native PCM smoke checks. Keep USB single-device scope; no Wi-Fi, simultaneous-device control or click-overlay work.

# 2.0.0

- Add local manual touch gesture capture and confirmed one-shot replay on the same connected device/orientation. Keep recordings in memory only, cap duration/event count, and stop on user input, focus loss or disconnect. Add native custom Command-Option keyboard shortcuts with duplicate validation and reset.
- Harden file download change detection, staged upload cleanup and icon bounds. Includes the 1.7–1.9 IPA library/renewal, expiry alerts, desktop tools, video-only screen recording, file sharing, device logs, battery, opt-in audio and low-latency controls. USB-only single-device support remains intentional until multi-device and wireless routing can be hardware-validated.

# 1.9.0

- Browse read-only camera-roll files and shared Documents for supported apps; download to new local files and upload verified copies with unique filenames. No arbitrary device filesystem access, deletion or overwrite.
- Capture live iPhone syslog in memory for up to 30 seconds/600 matching lines, update battery while App Manager is visible, and add native opt-in 48 kHz PCM audio playback plus optional low-latency video recovery. Keep default balanced video mode and independent audio/recording queues.

# 1.8.0

- Record the incoming HEVC video to local MP4 using a separate bounded writer. Stop and finalize on a connection/format/orientation change, writer backlog or manual stop. No audio or touch overlay is included yet.
- Show charging state and optional real app icons from iOS (bounded retrieval, generic fallback). Invalidate an outdated IPA library record after a non-archived replacement; preserve other renewal safety checks.

# 1.7.0

- Add an opt-in local original IPA library, one-click Renew and Renew All for matching Quick Install apps. Recheck device, version, archive digest, signing identity and require a strictly later profile before installing. Stop batches at the first failure, without uninstall or automatic retry.
- Add installed-app filters and expiry ordering, optional macOS expiry notifications, Mini Mode, live performance counters and Open in Preview screenshot editing. Preserve existing USB mirroring, proportional resize and signing workflows.

# 1.6.9

- Enable proportional window resizing by default on every launch. Drag edges or corners immediately, without toggling a menu or holding Shift. Preserve the existing saved frame and capture its actual aspect ratio on launch.
- Keep the optional size lock, native full-screen mode and Fit Window behavior. Update AppKit smoke tests for the default-on menu, aspect ratio and manual lock/unlock. No changes to mirroring or IPA management.

# 1.6.8

- Add a Profile expiry column in App Manager with remaining full days, expiration date, status colors and an exact date/time tooltip. Read installed provisioning profiles over the trusted USB session; show Unknown rather than guess when metadata is missing, ambiguous or inaccessible.
- Preserve the existing installation, signing, removal and mirroring workflows. Add Python matching/service tests, Swift countdown and decoding tests, and AppKit expiry-column smoke checks. Check the pinned profile service during runtime verification.

# 1.6.7

- Preserve the current window aspect ratio when resizing is enabled: dragging an edge or corner scales width and height together without Shift. Keep the default size lock, minimum size, native full-screen option and explicit Fit Window behavior; fitting recalculates the resize ratio.
- Add an AppKit smoke check for the aspect-ratio lock. No changes to streaming, device controls, signing or the updater.

# 1.6.6

- Narrow the default window from 420 to 360 points while retaining the 640-point height, compact controls and default size lock. Apply the new default on update with a fresh saved-frame slot. Preserve portrait preview scale and native aspect-fit geometry.

# 1.6.5

- Use a shorter, wider 420 × 640 point default window, constrained for smaller displays. Reduce vertical chrome spacing and widen the seven-button dock while keeping 34-point control targets. Start a fresh saved-frame slot to apply the new default after updating.
- Preserve native video aspect, exterior phone bezel, standby and touch mapping. Keep the default size lock and intentional resize opt-in from v1.6.4. Add portable size-policy and native layout checks.

# 1.6.4

- Lock the main window size by default on every launch. Native edge and corner resizing and full-screen entry require explicit opt-in through View → Allow Window Resizing. Moving the window, programmatic Fit Window, the centered phone stage and all device controls remain available.
- Add native smoke checks for the default locked state, explicit resize opt-in, relocking and preservation of the content view. No changes to video, signing, IPA installation or updater.

# 1.6.3

- Add a centered, aspect-fit phone stage with a slim rounded exterior bezel and soft shadow. Use a portrait placeholder until geometry arrives, then follow the actual device aspect ratio and orientation. Keep live video rectangular and preserve the input mapping.
- Place a compact, high-contrast standby screen inside the phone frame, with clear waiting, setup and recovery guidance. Hide the video clip while not ready so the black layer cannot cover the status message. Keep the last known geometry during reconnect; show standby instead of a stale image.
- Add shared portable viewport tests and macOS smoke checks for stage containment, rotation, resizing, light/dark appearance and standby/live transitions. Keep Quick Install, signing, HEVC transport, screenshots, hardware controls and the updater unchanged.

# 1.6.2

- Center the Update button's icon and title together using AppKit's native imageHugsTitle layout, including checking and updating states. Retain the button size, accent, actions and all other UI and signing behavior.

# 1.6.1

- Add a one-time Signing Setup access test using the exact Apple Development identity, on a disposable local executable. Explain the macOS Always Allow option for codesign before signing an IPA. Never collect passwords, export keys, change Keychain ACLs, or unlock the Keychain automatically.
- Remember only the tested certificate fingerprint and team, after a successful signing test. Automatically test newly selected identities before Quick Install; prefer that key for compatible profiles and local signing. A profile may require a different key, and macOS or Xcode can still request authorization.
- No changes to USB, mirroring, free signing limits or existing entitlement checks.

# 1.6.0

- Add Quick Install: drop an IPA, confirm the device and development team, then automatically select or request a profile, sign a temporary copy, verify and install it. Stable per-app/team development IDs avoid sharing an unrelated test project ID.
- Discover valid Apple Development Keychain identities, remember the selected team locally and guide first-time Personal Team setup in Xcode. Use a fixed temporary Xcode project for automatic provisioning, never run or install it. No manual project, profile selection or save dialog in the normal flow.
- Preserve Advanced manual signing and already-signed installation. Refuse unsupported or encrypted code, unauthorized capabilities by default, profile/team/device mismatches and changed USB devices. Do not collect passwords, export keys, perform background renewal or retry a mutation automatically.
- Add regression tests and an unsigned generated-project build gate in macOS CI. Xcode and Apple account setup remain required for automatic profile issuance; real-device provisioning and installation still need validation.

# 1.5.0

- Add **Sign IPA…** to App Manager: sign a new local IPA copy using an existing Apple Development identity in macOS Keychain and an Xcode-issued development profile, including free Personal Team profiles.
- Validate the connected device, profile expiration, application identifier and authorized certificate; preserve supported entitlements and require explicit approval for dropping unsupported ones. Reject encrypted executables, unsupported nested apps/extensions and unsafe archive entries; verify local code signatures and preserve the original IPA.
- Open the Xcode provisioning profile folder where available. Retain the verified USB installation workflow and original error details. No Apple Account credentials, automatic account login, profile issuance, DRM removal, or automatic renewal.

**Scope:** local signing of compatible, authorized unencrypted apps using a pre-existing profile. Personal Team provisioning expires after 7 days. Native macOS and real-device signing/installation still require validation.

# 1.4.3

- Verify the original IPA staged over USB using a bounded AFC upload and SHA-256 readback before requesting installation. Check byte count, source changes and USB identity again; abort on mismatch and clean up the staged package where possible.
- Distinguish verified-transfer installation errors from USB staging failures; preserve iOS error codes including `0xe8008001`. Warn about absent profile or CodeResources before installing.
- Use verified AFC for all App Manager IPA sizes; retain explicit streaming CLI mode without automatic fallback. No change to mirroring, dock, screenshots or IPA signing requirements.

**Scope:** verified transport, not an IPA signing or signature repair tool. Readback adds USB traffic; macOS and real-device validation remain required.

# 1.4.2

- Redesigned Apps & Device as a two-column native sheet: device overview and IPA install on the left, a taller installed-app list on the right.
- Added live search across app name, bundle identifier and version, an app count, clear empty states, and a more readable list with neutral generic app symbols and bundle identifiers beneath names.
- Preserved selected identity across filtering; removal still requires confirmation of the exact bundle and expected device. No change to signing, USB transfer, video, capture or updater.
- Added portable search tests and AppKit checks for layout, appearance, filtering, selection and busy-state locks.
- Added readable, copyable device-error details and targeted hints for signature, storage, compatibility, permission and connection errors. Retains original installer codes and never retries an installation automatically.

**Scope:** manager UI and diagnostics; visual validation and signed IPA installation on a physical iPhone are still required.

# 1.4.1

- Simplified the control dock to seven evenly spaced native-symbol buttons in three groups: Home/Lock, Rotate/Screenshot/Clipboard, and Sound/More.
- Centered the one-click screenshot action with neutral emphasis, removed the strong accent tint, and replaced the heavy dock outline with a softer surface. Volume Up, Volume Down and Mute remain available in Sound and Device; Siri remains in More and Device.
- Added native smoke checks for icon availability, order, centering, spacing, and hardware-menu accessibility in light/dark and resized windows. The video, window frame, capture implementation, input, IPA manager and updater are unchanged.

**Scope:** control dock refinement; real macOS appearance still requires visual validation.

# 1.4.0

- Refined the exterior outline and grouped toolbar controls with appearance-aware accent color, hover/press feedback and a short Reduced Motion-aware animation. Retains native window controls and rectangular video.
- Added direct Screenshot, Rotate Right and Apps & Device actions. Screenshot requests use the active DVT session over authenticated loopback and save original validated PNG bytes in `~/Pictures/iPhoneMirror`; View and More provide copy/reveal/open-folder actions.
- Added capture busy/disconnect handling, size and PNG header bounds, unique local filenames, HTTP authentication and concurrency tests, and native layout smoke checks. No change to the HEVC decoding or USB input paths.

**Scope:** screenshot support depends on the iOS device and requires hardware testing. IPA signing/renewal are not included.

# 1.3.2

- Corrected the rounding scope: a 20-point continuous-radius outer window backing with native macOS traffic lights and a transparent title bar; square backing in full screen.
- Restored the v1.3.0 rectangular video presentation and original interior controls, connection placeholder and Apps & Device sheet. No additional video mask or border.
- Added native checks for exterior-only rounding, title-bar clearance, full-screen styling and rectangular video in all four rotations.

**Scope:** appearance-only correction. USB bridge, native stream, touch mapping, IPA installation, release history and updater are unchanged. macOS visual and physical-device checks remain necessary.

# 1.3.1

- Rounded native video presentation with continuous corners and a subtle edge; unchanged frame dimensions, rotation and touch mapping.
- Refined the pill-shaped dock, hover states, Update button and connection placeholder. Rounded device, IPA drop and installed-app cards with drag-over feedback.
- Added AppKit appearance checks and release publication contract tests. Version-specific notes now live in `releases/`; existing published release titles and descriptions are refreshed without changing their tags or assets.

**Scope:** visual and release-description update. No change to USB transport, IPA signing requirements, installation logic or the updater. Device tests are still required.

# 1.3.0

- Added **Apps & Device** sheet (Device menu / More / ⌘⇧A) with drag-and-drop IPA inspection, signed IPA installation over USB, installed user app list, confirmed removal and available device information.
- Validate archive metadata, size and entry limits; require a single matching USB device and re-check identity for installs and removals. Large IPA transfers use the pinned streaming service. No automatic retry after a potentially completed mutation.
- Prepare Developer Disk Image automatically on USB startup, with distinct waiting, preparation and Developer Mode guidance; never replace a mounted DDI or enable Developer Mode silently. Reconnect restarts USB discovery and setup for the newly attached device. Launch helpers from the home directory to avoid inaccessible working directories.
- Bundled the device helper and added portable regression tests, AppKit smoke coverage and import checks for the extracted release. Existing mirroring and clipboard pipeline remains in place.

**Scope:** install already-signed, correctly provisioned IPA files; Apple ID login, signing, and automatic app renewal are not implemented. Physical iPhone validation and the macOS release build remain required.

# 1.2.1

- Build audit: one native compiler entrypoint for production and AppKit smoke tests, both targeting macOS 13. CI reports portable tests, native compilation, UI checks, packaging and publication independently. Added an artifact checksum gate, explicit layout dimensions, isolated bundled Python execution and a CLI import preflight.

Quality and packaging release for Apple Silicon Macs.

- Includes the v1.2.0 compact interface, integrated hardware controls, Unicode clipboard and native HEVC over USB.
- Expanded regression coverage to 111 Python cases and 182 Swift protocol cases; added AppKit layout smoke tests for macOS CI.
- Publication requires successful regression tests, portable arm64 app build, extracted-runtime compatibility check and code-signature verification.
- Download the packaged `iPhoneMirror-macos-arm64.zip` release asset (not the source archive). Python and the USB bridge are bundled; no Terminal is required for normal use.

The app is ad-hoc signed, not Apple-notarized. Physical-device stability and latency still require testing. This release retains the v1.2.0 interface; the later reference-image redesign is not included.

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


