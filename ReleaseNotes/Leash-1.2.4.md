## Leash 1.2.4

### New
- **Single-use invites**: Leash joins invite-only Collar rooms. **Connect Leash** in Collar creates a single-use invite for the Mac, and Leash redeems it once for this Mac's key. The Join sheet shows **Single-use invite** when a link carries one.
- **Needs Invite**: If the owner removes this Mac or expires the room's guest link, the room shows **Needs Invite** and stops reconnecting. Open a new Connect Leash link to rejoin with the same settings.
- **Leaving gives up access**: **Leave** now also gives up this Mac's membership and any control grant on the relay.

### Changed
- Leash signs its requests to the relay with the Mac's room key, which invite-only rooms require. Open rooms work as before.

Requires the updated Collar relay for invite-only rooms.
