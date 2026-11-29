# Privacy Policy — Leash

Leash is an end-to-end encrypted macOS companion for [Collar](https://github.com/mabino/collar).

- **End-to-end encryption**: All terminal output, screen frames, remote input, and room messages are encrypted on-device with AES-256-GCM and signed with Ed25519 before leaving your Mac.
- **No telemetry or analytics**: Leash collects zero analytics, crash reports, or usage metrics.
- **Local storage only**: Joined room configurations and per-room Ed25519 identity keys are stored locally in `~/Library/Application Support/Leash/`.
- **System permissions**:
  - **Screen Recording** is used solely to capture encrypted display frames while an authorized room owner has an active Screen Share session open.
  - **Accessibility** is used solely to inject mouse and keyboard events signed by a room's pinned owner key when interactive control is enabled.
