## Leash 1.2.3

### New
- **Connect Leash from Collar**: In a Collar room, choose **Connect Leash → Open in Leash**. Leash opens its Join sheet with the room filled in and shows the relay, room and owner key so you can check them. Requires the updated Collar web client.

### Security
- **Links never join by themselves**: Any web page can open a `leash://` link, so a link only fills in the Join sheet. Terminal, Screen, Interactive Control, Auto-Approve and Auto-Join all start off, and nothing happens until you click **Join Room**. If the Mac has already joined the room, the sheet offers **Connect** and keeps your settings.
- **No owner key in Leash links**: Leash only needs the guest link. It refuses `leash://` links that carry an owner pairing link, and links to relays that are not `https://` (except a relay on this Mac). Use **Connect Leash** instead of **Pair a device as owner** to add Leash to a room.
