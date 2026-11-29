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

    private var task: Task<Void, Never>?
    private var lastFrameB64: String = ""
    private var lastHash: Data = Data()
    private let lock = NSLock()

    private let onFrame: (String) -> Void
    private let onError: (String) -> Void
    private let onEnd: () -> Void

    public init(
        sessionId: String = CollarCrypto.randomBase64URL(byteCount: 8),
        mode: String,
        title: String,
        fps: Int = 5,
        maxWidth: Int = 1280,
        onFrame: @escaping (String) -> Void,
        onError: @escaping (String) -> Void,
        onEnd: @escaping () -> Void
    ) {
        self.sessionId = sessionId
        self.mode = mode
        self.title = title
        self.fps = max(1, min(15, fps))
        self.maxWidth = max(480, min(2560, maxWidth))
        self.onFrame = onFrame
        self.onError = onError
        self.onEnd = onEnd
    }

    public func currentFrameBase64() -> String {
        lock.lock()
        defer { lock.unlock() }
        return lastFrameB64
    }

    public func start() {
        guard task == nil else { return }
        let intervalNs = UInt64(1_000_000_000 / max(1, fps))

        task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            var reportedErr = false
            defer { self.onEnd() }

            while !Task.isCancelled {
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
                            self.lastFrameB64 = jpegData.base64EncodedString()
                            return true
                        }
                        if changed {
                            self.onFrame(self.currentFrameBase64())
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

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let cfg = SCStreamConfiguration()
        let srcW = Double(display.width)
        let srcH = Double(display.height)
        let scale = min(1.0, Double(maxWidth) / max(1.0, srcW))
        cfg.width = max(320, Int((srcW * scale).rounded()))
        cfg.height = max(200, Int((srcH * scale).rounded()))
        cfg.showsCursor = true
        cfg.scalesToFit = true

        let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
        return Self.encodeJPEG(cgImage, quality: 0.65)
    }

    private static func encodeJPEG(_ image: CGImage, quality: CGFloat) -> Data? {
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
