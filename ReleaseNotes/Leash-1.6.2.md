## Leash 1.6.2

### Security update

Leash 1.6.1 could write room secrets and private signing seeds to `config.json` if a Keychain save failed. This update excludes those fields from new configuration files. If a save fails, Leash reports the error and preserves the last saved configuration and keys for all rooms.

### Updating

- Launch Leash after updating. It automatically moves any keys found in the old file to the macOS login Keychain.
- If migration fails, the original file still contains those keys. Unlock your login keychain, allow Leash access and click **Retry**. Keep the file private and in place until migration succeeds.
- If joining a room fails during a save, retry with the same link before quitting Leash. This lets Leash reuse the identity admitted by a single-use invite.

The new configuration format requires Leash 1.6.2 or later. This build runs on Apple silicon with macOS 14 or later. Post-quantum rooms require macOS 26 or later.
