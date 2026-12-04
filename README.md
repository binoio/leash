# Leash

Native macOS companion app for [Collar](https://github.com/mabino/collar). Join one or more Collar rooms directly from your Mac to expose **Remote Terminal** and **Remote Screen Share / Control** on demand—even when no interactive AI agent is running.

## How It Works

- **100% Native Swift**: Uses `CryptoKit` (Ed25519 + HKDF-SHA256 + AES-256-GCM), Darwin `forkpty()`, `ScreenCaptureKit`, `CGEvent`, and `URLSessionWebSocketTask`—no Node.js or Python required.
- **Native macOS Privacy Grants**: Guides you through granting **Screen Recording** and **Accessibility** directly to `Leash.app`, with live status monitoring.
- **Multi-Room & Flexible Modes**: Stay connected to multiple Collar rooms simultaneously, toggle **Dock & Menu Bar** or **Menu Bar Only**, and configure per-room capabilities (**Terminal**, **Screen**, **Interactive Control**, and **Auto-Approve Authorized Devices**).
- **Post-Quantum Rooms**: In Collar rooms created with post-quantum keys, Leash signs and verifies with Ed25519 + ML-DSA-65 (CryptoKit, macOS 26+) and requires both signatures on every message and grant. On older macOS, Leash keeps working in earlier rooms.
- **Owner-Pinned Security**: Leash checks the room's pinned owner or an operator device with a current owner-signed grant before starting a session or accepting input. Replayed and stale frames are rejected.

## Quick Start

```zsh
# Build and launch build/Leash.app
./Scripts/run.sh

# Run unit tests
./Scripts/test.sh

# Build release bundle (build/Leash.app)
./Scripts/build.sh
```

## Usage Example

1. Launch **Leash** and grant **Screen Recording** (for screen viewing) and **Accessibility** (for mouse/keyboard control).
2. In the Collar room on this Mac, choose **Connect Leash → Open in Leash** from the room menu. Leash opens its Join sheet with the room filled in and every capability off. Check the relay and owner key, turn on what you want, and click **Join Room**. You can also click **Join Room** in Leash and paste a Collar room link (e.g. `https://collar.example.com/r/<roomId>#<secret>.<ownerFp>`). Leash only needs the guest link (or, for invite-only rooms, a single-use invite, which Leash redeems once for this Mac's key), never an owner pairing link. If the owner removes this Mac or expires the guest link, the room shows **Needs Invite**; open a new **Connect Leash** link to rejoin.
3. Choose **Terminal**, **Screen**, **Interactive Control**, and **Auto-Approve Authorized Devices** (or uncheck Auto-Approve to require a local macOS confirmation prompt).
4. To control the Mac from another browser, open the Collar guest link there and select **Your devices → Request owner access**. Enter its code on the owner browser and grant access for an hour, a day, or until revoked. Leash checks the grant when handling delegated commands, including input to a running session. Expiry or revocation returns the browser to guest viewing.
5. Open the room from your phone or browser and tap the **Terminal** or **Screen** icon in the room header.

## Releasing (Sparkle + GitOps)

Leash uses [Sparkle 2](https://sparkle-project.org) for signed automatic updates, with the appcast hosted via GitHub Pages (`docs/appcast.xml`, deployed automatically by `.github/workflows/pages.yml`).

```zsh
# One-time: generate Sparkle EdDSA key pair in your login Keychain
$(find .build/artifacts -type d -name bin -path "*parkle*" | head -1)/generate_keys --account Leash
# Save the public key to Resources/sparkle_ed_public_key.txt (or pass SPARKLE_ED_PUBLIC_KEY)

# Release a new version (bumps tag, signs inside-out, notarizes, publishes GitHub Release, updates docs/appcast.xml)
./Scripts/release.sh
```
