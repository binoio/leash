# Leash

Native macOS companion app for [Collar](https://github.com/mabino/collar). Join one or more Collar rooms directly from your Mac to expose **Remote Terminal** and **Remote Screen Share / Control** on demand—even when no interactive AI agent is running.

## How It Works

- **100% Native Swift**: Uses `CryptoKit` (Ed25519 + HKDF-SHA256 + AES-256-GCM), Darwin `forkpty()`, `ScreenCaptureKit`, `CGEvent`, and `URLSessionWebSocketTask`—no Node.js or Python required.
- **Native macOS Privacy Grants**: Guides you through granting **Screen Recording** and **Accessibility** directly to `Leash.app`, with live status monitoring.
- **Multi-Room & Flexible Modes**: Stay connected to multiple Collar rooms simultaneously, toggle **Dock & Menu Bar** or **Menu Bar Only**, and configure per-room capabilities (**Terminal**, **Screen**, **Interactive Control**, and **Auto-Approve Owner**).
- **Owner-Pinned Security**: Only commands signed by each room's pinned `[owner]` key can start sessions, type into the terminal, or move/click the pointer. Replayed and stale frames are rejected.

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
2. Click **Join Room** and paste a Collar room link (e.g. `https://collar.example.com/r/<roomId>#<secret>.<ownerFp>`).
3. Choose **Terminal**, **Screen**, **Interactive Control**, and **Auto-Approve Owner** (or uncheck Auto-Approve to require a local macOS confirmation prompt).
4. Open the room from your phone or browser and tap the **Terminal** or **Screen** icon in the room header.

## Releasing (Sparkle + GitOps)

Leash uses [Sparkle 2](https://sparkle-project.org) for signed automatic updates, with the appcast hosted via GitHub Pages (`docs/appcast.xml`, deployed automatically by `.github/workflows/pages.yml`).

```zsh
# One-time: generate Sparkle EdDSA key pair in your login Keychain
$(find .build/artifacts -type d -name bin -path "*parkle*" | head -1)/generate_keys --account Leash
# Save the public key to Resources/sparkle_ed_public_key.txt (or pass SPARKLE_ED_PUBLIC_KEY)

# Release a new version (bumps tag, signs inside-out, notarizes, publishes GitHub Release, updates docs/appcast.xml)
./Scripts/release.sh
```
