## Leash 1.4.0

### Improved
- **Screen sharing works on detailed screens**: frames are encoded to fit the relay's per-viewer limit (lower JPEG quality first, then a smaller capture width), and sent as raw bytes instead of base64. Large frames used to be dropped by the relay after uploading, so viewers saw nothing.
- **Nothing is sent while nobody is watching**: Leash stops capturing and uploading screen and terminal output when no viewer has the share open (or their tab is in the background), and sends a fresh frame the moment someone opens it.
- **Much smaller live frames in post-quantum rooms**: terminal and screen frames are signed with a short-lived session key that Leash registers once with its full post-quantum identity, instead of carrying a 3.3 KB ML-DSA signature each. Chat, approvals and remote input still carry both signatures, and Leash never accepts session-key-signed input.
- **Fewer, larger terminal updates**: output is batched every 120 ms, so full-screen programs like `top` send one update per redraw.
- **Quieter when idle**: the background announcement Leash sends to the room drops from every 12 to every 45 seconds; tabs ask for it directly when they connect.

### Requirements
- macOS 26 for post-quantum rooms. Full savings need the updated Collar relay (deployed); on older relays Leash falls back to the previous behavior.
