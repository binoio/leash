## Leash 1.3.1

### Fixed
- **Screen and terminal shares respect the relay's bandwidth limit**: when the Collar relay says a room is over its live-frame budget, Leash pauses sending frames until the relay says to retry, instead of uploading frames the relay will refuse. A share left running can no longer saturate the relay's network link.
- **Slower reconnect after a bandwidth disconnect**: if the relay closes the connection for exceeding the budget, Leash waits 30 seconds before reconnecting (other disconnects still retry after 3 seconds).

### Requirements
- Works with any Collar relay; the pause only applies on relays that enforce live-frame limits.
