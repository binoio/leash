## Leash 1.3.0

### New
- **Post-quantum rooms**: Collar rooms created from now on use hybrid keys, Ed25519 plus ML-DSA-65 (FIPS 204). In those rooms Leash gets its own hybrid key, signs every message, request and leave with both, and accepts a message, owner grant or command only when both signatures verify. Ed25519 alone is refused, so there is no downgrade path.
- **Full-length owner pin**: Post-quantum room links pin the owner by a 256-bit key id instead of a 96-bit fingerprint. Leash checks the owner's keys against it on every connection.

### Requirements
- Post-quantum rooms need **macOS 26 or later** (ML-DSA-65 comes from CryptoKit). On earlier macOS, Leash keeps working in existing rooms and explains why it can't join a post-quantum room.
- Requires the updated Collar relay.
