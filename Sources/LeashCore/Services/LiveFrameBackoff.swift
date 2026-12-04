import Foundation

/// Honours the Collar relay's live-frame bandwidth limit. When the relay refuses a terminal or
/// screen frame (`error` event, status 429, `retryAfterMs`), Leash stops uploading live frames
/// until then: a refused frame still costs the relay, and the VPS in front of it, its full size.
public struct LiveFrameBackoff: Sendable {
    public private(set) var until: Date = .distantPast

    public init() {}

    public func allows(at now: Date = Date()) -> Bool { now >= until }

    /// Applies a relay `error` event payload; returns true when it started or extended a pause.
    @discardableResult
    public mutating func note(relayError data: [String: Any], at now: Date = Date()) -> Bool {
        guard (data["status"] as? NSNumber)?.intValue == 429 else { return false }
        let ms = (data["retryAfterMs"] as? NSNumber)?.doubleValue ?? 1000
        let next = now.addingTimeInterval(max(ms, 250) / 1000)
        if next > until { until = next }
        return true
    }

    /// How long to wait before reconnecting after the relay closed the socket.
    /// 1008 means this host blew through the live-frame budget, so back off well past the 10 s strike window.
    public static func reconnectDelay(closeCode: Int) -> TimeInterval {
        closeCode == 1008 ? 30 : 3
    }
}
