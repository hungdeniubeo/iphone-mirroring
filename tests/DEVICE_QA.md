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
| HID | Home, Lock, volume ±, Mute, Siri | Correct hardware command (device support permitting) |
| HID | Keyboard shortcuts and modifier release | No stuck keys or wrong device actions |
| Clipboard | Mac → iPhone Unicode/emoji and multiline text | Exact text after approved paste |
| Clipboard | iPhone → Mac copy/pull | Exact selected text |
| Clipboard | Sync off | No automatic clipboard transfers |
| Clipboard | Disconnect while writing clipboard | No stale clipboard paste |
| Update | Same version / no release / network failure | Clear status; installed app unchanged |
| Update | Tampered or incompatible test archive | Rejected; installed app unchanged |
| Update | Valid newer release | Consent, verified install, relaunch and retained backup |
| Performance | Compare 10-minute sessions with previous version | Report RX, enqueue, skipped frames, HID timings, CPU and memory |
| Performance | Record finger action + phone/Mac display in high-speed video | Measure median and p95 end-to-end latency; do not equate submission time with actual display |

A release is not considered hardware-validated until these results are recorded. No fixed FPS, latency or source resolution is guaranteed.
