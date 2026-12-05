import AppKit
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

public final class NativeScreenShareSession {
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

    private var task: Task<Void, Never>?
    private var lastFrame = Data()
    private var lastHash = Data()
    private var frameBudget = NativeScreenShareSession.defaultFrameBudget
    /// Width actually captured; shrinks when even the lowest quality is over budget.
    private var captureWidth: Int
    private let lock = NSLock()

    private let shouldCapture: () -> Bool
    private let onFrame: (Data) -> Void
    private let onError: (String) -> Void
    private let onEnd: () -> Void

    public init(
        sessionId: String = CollarCrypto.randomBase64URL(byteCount: 8),
        mode: String,
        title: String,
        fps: Int = 5,
        maxWidth: Int = 1280,
        shouldCapture: @escaping () -> Bool = { true },
        onFrame: @escaping (Data) -> Void,
        onError: @escaping (String) -> Void,
        onEnd: @escaping () -> Void
    ) {
        self.sessionId = sessionId
        self.mode = mode
        self.title = title
        self.fps = max(1, min(15, fps))
        self.maxWidth = max(480, min(2560, maxWidth))
        self.captureWidth = self.maxWidth
        self.shouldCapture = shouldCapture
        self.onFrame = onFrame
        self.onError = onError
        self.onEnd = onEnd
    }

    /// The last JPEG sent (for screen_sync replies).
    public func currentFrame() -> Data {
        lock.withLock { lastFrame }
    }

    /// Forget the last frame so the next capture is sent even if the screen has not changed
    /// (a viewer just arrived after capture was paused).
    public func resetDedup() {
        lock.withLock { lastHash = Data() }
    }

    /// The relay refused a frame as too large: keep JPEGs under its limit from now on.
    public func limitFrameBytes(relayMaxCiphertext: Int) {
        // base64url (4/3) of AES-GCM(bin1 header + JPEG + 16-byte tag), with room for the header.
        let jpegMax = relayMaxCiphertext * 3 / 4 - 1024
        lock.withLock { frameBudget = max(16 * 1024, min(frameBudget, jpegMax)) }
    }

    public func start() {
        guard task == nil else { return }
        let intervalNs = UInt64(1_000_000_000 / max(1, fps))

        task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            var reportedErr = false
            defer { self.onEnd() }

            while !Task.isCancelled {
                // Nobody is watching: don't capture, encode or upload anything.
                guard self.shouldCapture() else {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    continue
                }
                let startTime = DispatchTime.now().uptimeNanoseconds
                do {
                    if !CGPreflightScreenCaptureAccess() {
                        if !reportedErr {
                            reportedErr = true
                            self.onError("Screen Recording permission is not granted to Leash. Open Leash → Permissions to grant Screen Recording.")
                        }
                    } else if let jpegData = try await self.captureDisplayJPEG() {
                        reportedErr = false
                        let hash = Data(SHA256.hash(data: jpegData))
                        let changed: Bool = self.lock.withLock {
                            if hash == self.lastHash { return false }
                            self.lastHash = hash
                            self.lastFrame = jpegData
                            return true
                        }
                        if changed {
                            self.onFrame(jpegData)
                        }
                    }
                } catch {
                    if !reportedErr {
                        reportedErr = true
                        self.onError("Screen capture error: \(error.localizedDescription)")
                    }
                }

                let elapsed = DispatchTime.now().uptimeNanoseconds - startTime
                let sleepNs = elapsed < intervalNs ? (intervalNs - elapsed) : 50_000_000
                try? await Task.sleep(nanoseconds: sleepNs)
            }
        }
    }

    public func stop() {
        task?.cancel()
        task = nil
    }

    private func captureDisplayJPEG() async throws -> Data? {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else { return nil }

        let (width, budget) = lock.withLock { (captureWidth, frameBudget) }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let cfg = SCStreamConfiguration()
        let srcW = Double(display.width)
        let srcH = Double(display.height)
        let scale = min(1.0, Double(width) / max(1.0, srcW))
        cfg.width = max(320, Int((srcW * scale).rounded()))
        cfg.height = max(200, Int((srcH * scale).rounded()))
        cfg.showsCursor = true
        cfg.scalesToFit = true

        let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
        let fit = Self.encodeWithinBudget(cgImage, budget: budget)
        if !fit.fits {
            // Even the lowest quality is too big at this width: capture smaller from now on.
            lock.withLock { captureWidth = max(Self.minWidth, Int(Double(captureWidth) * 0.8)) }
        }
        return fit.fits ? fit.data : nil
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
