# Privacy Policy — Leash

Leash is an end-to-end encrypted macOS companion for [Collar](https://github.com/mabino/collar).

- **End-to-end encryption**: All terminal output, screen frames, remote input, and room messages are encrypted on-device with AES-256-GCM and signed with Ed25519 before leaving your Mac.
- **No telemetry or analytics**: Leash collects zero analytics, crash reports, or usage metrics.
- **Local storage only**: Joined room configurations and per-room Ed25519 identity keys are stored locally in `~/Library/Application Support/Leash/`.
- **Device authorization**: For delegated input Leash asks the Collar relay for the current signed access record for the room and device public key.
- **System permissions**:
  - **Screen Recording** is used solely to capture encrypted display frames while a room has an active, authorized Screen Share session.
  - **Accessibility** is used solely to inject mouse and keyboard events signed by the room owner or an approved operator device when interactive control is enabled.
