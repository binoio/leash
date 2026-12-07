## Leash 1.6.1

### Security
- **macOS Keychain secret storage**: per-room secrets (`roomSecret`, Ed25519 private seed, and ML-DSA-65 seed) are now stored in the macOS login Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) instead of plaintext JSON on disk. Existing rooms are migrated automatically on launch and redacted from `config.json`.
- **Authenticated `/device-access` lookups**: Leash now sends `X-Collar-Auth` when verifying delegated operator grants in invite-only rooms.
- **Hardened terminal protocol**:
  - Size/input leadership is bound to `(senderId, viewerId)` so one operator cannot spoof another viewer's ID.
  - `term_sync` snapshot requests are rate-limited per sender and globally, and echo one-time `syncId` nonces so guests cannot trigger resets on other viewers.
  - Opt-in OSC terminal push alerts enforce a 15-second global cooldown and are prefixed with `[terminal]`.
  - Headless startup probe replies are capped to the first 5 seconds (max 3 replies).
  - All ephemeral `term` and `screen` frames unconditionally require a fresh `ts` timestamp.

### Requirements
- macOS 26 (macOS 14+ for earlier rooms).
