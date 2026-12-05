## Leash 1.5.0

### Improved
- **Screen sharing is now video**: Leash captures the screen with a continuous ScreenCaptureKit stream and encodes it with the Mac's hardware H.264 encoder. After the first full picture, each update only carries what changed — typically a few hundred bytes for small changes instead of a whole-screen JPEG — so sharing is smoother and uses far less bandwidth.
- **Nothing is captured while the screen is still or unwatched**: the capture stream only produces frames when something on screen changes, and stops entirely while no viewer has the share open.
- **Self-healing picture**: if a viewer misses a frame, its browser asks Leash for a fresh full picture, which Leash sends immediately (even if the screen hasn't changed).
- **Works with every viewer**: browsers that can't decode video (and older Collar tabs) automatically get the previous JPEG frames instead.

### Requirements
- macOS 26. Viewers need the updated Collar web app (deployed); any current Safari, Chrome, Edge or Firefox decodes the video.
