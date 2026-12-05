import AppKit
import CoreImage
import CoreMedia
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// Live screen capture for a share: one ScreenCaptureKit stream, encoded as H.264 (when every
/// viewer can decode it) or as JPEG frames sized to the relay's limit.
///
/// `SCStream` only delivers a `.complete` frame when the screen changed, so a still screen costs
/// nothing; the stream is stopped outright while nobody watches (`setActive(false)`).
public final class NativeScreenShareSession: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public enum Format: Sendable { case jpeg, h264 }

    public let sessionId: String
    public let mode: String
    public let title: String
    public let fps: Int
    public let maxWidth: Int

    /// Largest JPEG a frame may be. After bin1 framing, AES-GCM and base64url this keeps the
    /// relay envelope well under its per-viewer limit; a relay 413 (`maxBytes`) lowers it further.
    public static let defaultFrameBudget = 150 * 1024
    static let qualities: [CGFloat] = [0.65, 0.55, 0.45, 0.35, 0.25]
    static let minWidth = 640

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "leash.screen.capture", qos: .userInitiated)
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private var stream: SCStream?
    private var wantActive = true
    private var started = false
    private var ended = false
    private var format: Format = .jpeg
    private var encoder: H264Encoder?
    private var videoSeq = 0
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastFrame = Data()
    private var lastHash = Data()
    private var frameBudget = NativeScreenShareSession.defaultFrameBudget
    private var captureWidth: Int
    private var bitrate = 1_000_000

    private let onFrame: (Data) -> Void
    private let onVideo: (H264Chunk, Int) -> Void
    private let onError: (String) -> Void
    private let onEnd: () -> Void

    public init(
        sessionId: String = CollarCrypto.randomBase64URL(byteCount: 8),
        mode: String,
        title: String,
        fps: Int = 5,
        maxWidth: Int = 1280,
        onFrame: @escaping (Data) -> Void,
        onVideo: @escaping (H264Chunk, Int) -> Void = { _, _ in },
        onError: @escaping (String) -> Void,
        onEnd: @escaping () -> Void
    ) {
        self.sessionId = sessionId
        self.mode = mode
        self.title = title
        self.fps = max(1, min(15, fps))
        self.maxWidth = max(480, min(2560, maxWidth))
        self.captureWidth = self.maxWidth
        self.onFrame = onFrame
        self.onVideo = onVideo
        self.onError = onError
        self.onEnd = onEnd
        super.init()
    }

    // MARK: Control

    public func start() {
        lock.withLock { started = true }
        Task { await self.applyActive() }
    }

    public func stop() {
        let alreadyEnded: Bool = lock.withLock {
            defer { ended = true; started = false }
            return ended
        }
        Task { await self.stopStream() }
        // Invalidate outside the lock: it waits for pending frames, whose callback takes the lock.
        let enc: H264Encoder? = lock.withLock {
            defer { encoder = nil }
            return encoder
        }
        enc?.invalidate()
        if !alreadyEnded { onEnd() }
    }

    /// Capture only while someone watches.
    public func setActive(_ active: Bool) {
        let changed: Bool = lock.withLock {
            defer { wantActive = active }
            return wantActive != active
        }
        guard changed else { return }
        if active { requestKeyframe() }
        Task { await self.applyActive() }
    }

    /// H.264 when every viewer can decode it, JPEG otherwise.
    public func setFormat(_ next: Format) {
        let changed: Bool = lock.withLock {
            defer { format = next }
            return format != next
        }
        if changed { requestKeyframe() }
    }

    public var currentFormat: Format { lock.withLock { format } }

    /// The last JPEG sent (for screen_sync replies in JPEG mode).
    public func currentFrame() -> Data {
        lock.withLock { lastFrame }
    }

    /// Send a full picture now: an H.264 keyframe, or the current JPEG even if unchanged.
    /// Re-encodes the last captured frame, so it works while the screen is still.
    public func requestKeyframe() {
        let (pb, fmt): (CVPixelBuffer?, Format) = lock.withLock {
            encoder?.requestKeyframe()
            lastHash = Data()
            return (lastPixelBuffer, format)
        }
        if let pb { queue.async { self.process(pb, format: fmt) } }
    }

    /// Kept for callers that reset dedup when a viewer returns.
    public func resetDedup() { requestKeyframe() }

    /// The relay refused a frame as too large: keep frames under its limit from now on.
    public func limitFrameBytes(relayMaxCiphertext: Int) {
        // base64url (4/3) of AES-GCM(bin1 header + payload + 16-byte tag), with room for the header.
        let maxPayload = relayMaxCiphertext * 3 / 4 - 1024
        lock.withLock {
            frameBudget = max(16 * 1024, min(frameBudget, maxPayload))
            bitrate = max(200_000, bitrate / 2)
            encoder?.setBitrate(bitrate)
            encoder?.requestKeyframe()
        }
    }

    // MARK: Stream

    private func applyActive() async {
        let (active, isStarted, isEnded) = lock.withLock { (wantActive, started, ended) }
        if active && isStarted && !isEnded {
            await startStream()
        } else {
            await stopStream()
        }
    }

    private func startStream() async {
        guard lock.withLock({ stream == nil }) else { return }
        guard CGPreflightScreenCaptureAccess() else {
            onError("Screen Recording permission is not granted to Leash. Open Leash → Permissions to grant Screen Recording.")
            return
        }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first else { return }
            let width = lock.withLock { captureWidth }
            let scale = min(1.0, Double(width) / max(1.0, Double(display.width)))
            let cfg = SCStreamConfiguration()
            cfg.width = max(320, Int((Double(display.width) * scale).rounded())) & ~1
            cfg.height = max(200, Int((Double(display.height) * scale).rounded())) & ~1
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
            cfg.queueDepth = 3
            cfg.showsCursor = true
            cfg.scalesToFit = true
            let s = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: cfg, delegate: self)
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try await s.startCapture()
            let keep: Bool = lock.withLock {
                guard wantActive, !ended, stream == nil else { return false }
                stream = s
                return true
            }
            if !keep { try? await s.stopCapture() }
        } catch {
            onError("Screen capture error: \(error.localizedDescription)")
        }
    }

    private func stopStream() async {
        let s: SCStream? = lock.withLock {
            defer { stream = nil }
            return stream
        }
        try? await s?.stopCapture()
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.withLock { if self.stream === stream { self.stream = nil } }
        onError("Screen capture stopped: \(error.localizedDescription)")
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: raw) == .complete,
              let pb = sampleBuffer.imageBuffer else { return }
        let fmt: Format = lock.withLock {
            lastPixelBuffer = pb
            return format
        }
        process(pb, format: fmt)
    }

    // MARK: Encoding

    private func process(_ pb: CVPixelBuffer, format fmt: Format) {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        switch fmt {
        case .h264:
            let w = CVPixelBufferGetWidth(pb) & ~1, h = CVPixelBufferGetHeight(pb) & ~1
            // A different capture size needs a new encoder; retire the old one outside the lock
            // (invalidating waits for pending frames, whose callback takes the lock).
            let stale: H264Encoder? = lock.withLock {
                guard let e = encoder, e.width != w || e.height != h else { return nil }
                encoder = nil
                return e
            }
            stale?.invalidate()
            let enc: H264Encoder? = lock.withLock {
                if let e = encoder { return e }
                encoder = try? H264Encoder(width: w, height: h, fps: fps, bitrate: bitrate) { [weak self] chunk in
                    guard let self else { return }
                    let seq: Int = self.lock.withLock {
                        self.videoSeq += 1
                        return self.videoSeq
                    }
                    self.onVideo(chunk, seq)
                }
                return encoder
            }
            enc?.encode(pb, presentationTimeMs: now)
        case .jpeg:
            guard let image = ciContext.createCGImage(CIImage(cvPixelBuffer: pb), from: CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb))) else { return }
            let budget = lock.withLock { frameBudget }
            let fit = Self.encodeWithinBudget(image, budget: budget)
            guard fit.fits, let jpeg = fit.data else {
                // Even the lowest quality is too big at this width: capture smaller from now on.
                let shrink: Bool = lock.withLock {
                    let next = max(Self.minWidth, Int(Double(captureWidth) * 0.8))
                    defer { captureWidth = next }
                    return next != captureWidth
                }
                if shrink { Task { await self.stopStream(); await self.applyActive() } }
                return
            }
            let hash = Data(SHA256.hash(data: jpeg))
            let changed: Bool = lock.withLock {
                if hash == lastHash { return false }
                lastHash = hash
                lastFrame = jpeg
                return true
            }
            if changed { onFrame(jpeg) }
        }
    }

    /// Highest listed JPEG quality whose output fits `budget` bytes.
    static func encodeWithinBudget(_ image: CGImage, budget: Int) -> (data: Data?, fits: Bool) {
        var last: Data?
        for q in qualities {
            guard let data = encodeJPEG(image, quality: q) else { return (nil, false) }
            if data.count <= budget { return (data, true) }
            last = data
        }
        return (last, false)
    }

    static func encodeJPEG(_ image: CGImage, quality: CGFloat) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, image, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    // MARK: - Native CGEvent Remote Input (requires Accessibility grant)

    public static func dispatchInput(_ payload: [String: Any]) {
        guard let action = payload["action"] as? String else { return }
        let mainDisplay = CGMainDisplayID()
        let bounds = CGDisplayBounds(mainDisplay)

        func pointFromNormalized() -> CGPoint {
            let nx = max(0.0, min(1.0, (payload["nx"] as? Double) ?? 0.5))
            let ny = max(0.0, min(1.0, (payload["ny"] as? Double) ?? 0.5))
            return CGPoint(
                x: bounds.origin.x + nx * bounds.size.width,
                y: bounds.origin.y + ny * bounds.size.height
            )
        }

        switch action {
        case "click", "dblclick":
            let pt = pointFromNormalized()
            let clicks = (action == "dblclick") ? 2 : 1
            for c in 1...clicks {
                if let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left),
                   let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left) {
                    down.setIntegerValueField(.mouseEventClickState, value: Int64(c))
                    up.setIntegerValueField(.mouseEventClickState, value: Int64(c))
                    down.post(tap: .cghidEventTap)
                    up.post(tap: .cghidEventTap)
                }
            }

        case "rightclick":
            let pt = pointFromNormalized()
            if let down = CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown, mouseCursorPosition: pt, mouseButton: .right),
               let up = CGEvent(mouseEventSource: nil, mouseType: .rightMouseUp, mouseCursorPosition: pt, mouseButton: .right) {
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }

        case "scroll":
            let dy = Int32((payload["dy"] as? Double) ?? (payload["dy"] as? Int).map(Double.init) ?? 0)
            if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -dy, wheel2: 0, wheel3: 0) {
                ev.post(tap: .cghidEventTap)
            }

        case "text":
            guard let text = payload["text"] as? String, !text.isEmpty else { return }
            let utf16 = Array(text.utf16)
            if let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
               let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) {
                down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
                up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }

        case "key":
            guard let key = payload["key"] as? String else { return }
            let keyMap: [String: CGKeyCode] = [
                "Enter": 36, "Return": 36,
                "Escape": 53,
                "Tab": 48,
                "Backspace": 51,
                "Delete": 117,
                "Space": 49,
                "ArrowUp": 126,
                "ArrowDown": 125,
                "ArrowLeft": 123,
                "ArrowRight": 124
            ]
            if let code = keyMap[key],
               let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
               let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) {
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }

        default:
            break
        }
    }
}
