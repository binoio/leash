## Leash 1.2.0

### New
- **Time-Limited Operator Devices**: Owners can approve another browser to control a room for an hour, a day, or until revoked. In the Collar guest link, choose **Your devices → Request owner access**, then grant it from the owner browser. Leash checks the current owner-signed grant before starting a session and on every input, including input to a session that is already running. When a grant expires or is revoked, that browser goes back to guest viewing.

### Changed
- **Auto-Approve Authorized Devices**: The per-room **Auto-Approve Owner** toggle is renamed. It now covers the owner and any operator devices that currently hold a grant.

### Requirements
- Delegated control needs a Collar relay and web client that support device access.
