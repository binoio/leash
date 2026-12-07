## Leash 1.6.0

### Improved
- **Sequenced terminal streaming & zero-viewer pause**: terminal frames are serialized with monotonic sequence numbers (`seq`), and bulk terminal output pauses automatically while no viewer has the terminal open. Viewers that miss a frame recover cleanly on request.
- **Targeted terminal snapshots**: opening or resyncing a terminal drawer sends a clean, UTF-8/escape-safe snapshot addressed only to the requesting viewer instead of replaying output onto other open devices.
- **Multi-viewer size leadership**: Leash tracks a single active size leader across connected devices so opening a second screen (such as a phone alongside a laptop) no longer thrashes terminal dimensions. Grid changes are emitted in-band before subsequent output.
- **Automatic query reply isolation**: terminal probe replies (`DA1`, `DA2`, `CPR`, `OSC 10/11`, `DECRPM`) are accepted only from the active leader, and stateless startup probes are answered once by Leash when headless—preventing duplicate escape sequences in the shell.
- **Passive terminal status & opt-in alerts**: Leash scans terminal output for OSC 7501 (`working`, `blocked`, `error`, `done`) and OSC 9/777 notifications to display live status badges in Collar. Web Push alerts for terminal status are opt-in per room via the new **Terminal Alerts** checkbox.

### Requirements
- macOS 26 (macOS 14+ for earlier rooms). Viewers need the updated Collar web app for the new status badges and size-leadership UI; older tabs remain compatible.
