## Leash 1.2.1

### Fixed
- **Approval for every controlling device**: With **Auto-Approve Authorized Devices** off, Leash now asks before accepting input from each device. Before, approving a session approved it for everyone, so a second device could join a running terminal or screen session and type without being asked. Each new device that sends input to a running session is now asked once. A device you deny is ignored until that session ends.
- **Turning Auto-Approve off takes effect immediately**: Earlier approvals for running sessions are forgotten, so every device is asked again on its next input.
