import Foundation

// MARK: - Scrollback Boundary Trimming

/// Trims raw PTY scrollback to at most `maxBytes` without splitting a UTF-8 code point
/// or leaving a partial CSI / OSC escape sequence at the start of the buffer.
public func trimTerminalScrollback(_ data: Data, maxBytes: Int = 32 * 1024) -> Data {
    guard data.count > maxBytes, maxBytes > 0 else { return data }
    let bytes = Array(data)
    var start = bytes.count - maxBytes

    let lookbackStart = max(0, start - 64)
    var lastEsc = -1
    var i = start - 1
    while i >= lookbackStart {
        if bytes[i] == 0x1B {
            lastEsc = i
            break
        }
        i -= 1
    }

    if lastEsc != -1, lastEsc + 1 < bytes.count {
        let next = bytes[lastEsc + 1]
        if next == 0x5B { // CSI: ESC [ ... 0x40..0x7E
            var terminatedBeforeStart = false
            if lastEsc + 2 < start {
                for j in (lastEsc + 2)..<start where bytes[j] >= 0x40 && bytes[j] <= 0x7E {
                    terminatedBeforeStart = true
                    break
                }
            }
            if !terminatedBeforeStart {
                let limit = min(bytes.count, start + 64)
                for j in start..<limit where bytes[j] >= 0x40 && bytes[j] <= 0x7E {
                    start = j + 1
                    break
                }
            }
        } else if next == 0x5D { // OSC: ESC ] ... BEL or ST
            var terminatedBeforeStart = false
            if lastEsc + 2 < start {
                for j in (lastEsc + 2)..<start {
                    if bytes[j] == 0x07 || (bytes[j] == 0x1B && j + 1 < start && bytes[j + 1] == 0x5C) {
                        terminatedBeforeStart = true
                        break
                    }
                }
            }
            if !terminatedBeforeStart {
                let limit = min(bytes.count, start + 256)
                var j = start
                while j < limit {
                    if bytes[j] == 0x07 {
                        start = j + 1
                        break
                    }
                    if bytes[j] == 0x1B && j + 1 < bytes.count && bytes[j + 1] == 0x5C {
                        start = j + 2
                        break
                    }
                    j += 1
                }
            }
        } else if lastEsc == start - 1 && next >= 0x20 && next <= 0x7E {
            start += 1
        }
    }

    var cont = 0
    while start < bytes.count && (bytes[start] & 0xC0) == 0x80 && cont < 3 {
        start += 1
        cont += 1
    }

    return Data(bytes[start...])
}

// MARK: - Headless Stateless Query Replies

/// Detects stateless terminal probes (DA1, DA2, DSR 5n) so a headless PTY host with no
/// attached leader can answer once instead of letting shells stall waiting for a reply.
public func detectStatelessTerminalQueries(_ data: Data) -> [Data] {
    guard let text = String(data: data, encoding: .isoLatin1), !text.isEmpty else { return [] }
    guard let regex = try? NSRegularExpression(pattern: "\\x1B\\[(?:0?c|>0?c|5n)") else { return [] }
    let range = NSRange(text.startIndex..., in: text)
    var replies: [Data] = []
    for match in regex.matches(in: text, range: range) {
        guard let swiftRange = Range(match.range, in: text) else { continue }
        switch text[swiftRange] {
        case "\u{1B}[c", "\u{1B}[0c":
            replies.append(Data("\u{1B}[?62;22c".utf8))
        case "\u{1B}[>c", "\u{1B}[>0c":
            replies.append(Data("\u{1B}[>0;10;1c".utf8))
        case "\u{1B}[5n":
            replies.append(Data("\u{1B}[0n".utf8))
        default:
            break
        }
    }
    return replies
}

// MARK: - Size & Input Leader Election

public struct TerminalGridUpdate: Equatable, Sendable {
    public let accept: Bool
    public let changed: Bool
    public let leaderChanged: Bool
    public let cols: Int
    public let rows: Int
    public let leader: String?
}

public final class TerminalLeaderTracker {
    public private(set) var cols: Int
    public private(set) var rows: Int
    private var leaderKey: String?
    public private(set) var leaderId: String?
    private var leaderFocused: Bool = false
    private var leaderActiveAt: TimeInterval = 0
    private var preferredSizes: [String: (cols: Int, rows: Int)] = [:]
    private let idleTimeout: TimeInterval

    public init(initialCols: Int = 100, initialRows: Int = 30, idleTimeout: TimeInterval = 30) {
        self.cols = Self.clampCols(initialCols)
        self.rows = Self.clampRows(initialRows)
        self.idleTimeout = idleTimeout
    }

    public static func clampCols(_ c: Int) -> Int { max(20, min(400, c)) }
    public static func clampRows(_ r: Int) -> Int { max(5, min(200, r)) }

    private static func compositeKey(senderId: String?, viewerId: String?) -> String? {
        guard let vid = viewerId, !vid.isEmpty else { return nil }
        return "\(senderId ?? ""):\(vid)"
    }

    private func isLeaderStale(now: TimeInterval) -> Bool {
        guard leaderKey != nil else { return true }
        if !leaderFocused { return true }
        return (now - leaderActiveAt) > idleTimeout
    }

    public func hasActiveLeader(now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        leaderKey != nil && !isLeaderStale(now: now)
    }

    private func applyGrid(cols nextCols: Int, rows nextRows: Int) -> Bool {
        guard nextCols != cols || nextRows != rows else { return false }
        cols = nextCols
        rows = nextRows
        return true
    }

    public func onResize(
        senderId: String? = nil,
        viewerId: String?,
        cols rawCols: Int,
        rows rawRows: Int,
        claim: Bool = true,
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> TerminalGridUpdate {
        let nextCols = Self.clampCols(rawCols)
        let nextRows = Self.clampRows(rawRows)
        let vid = (viewerId?.isEmpty == false) ? viewerId : nil
        let key = Self.compositeKey(senderId: senderId, viewerId: vid)
        if let key { preferredSizes[key] = (nextCols, nextRows) }

        let prevKey = leaderKey
        var changed = false
        if claim || (key != nil && key == leaderKey) || isLeaderStale(now: now) {
            if let key {
                leaderKey = key
                leaderId = vid
                leaderFocused = true
                leaderActiveAt = now
            } else if claim {
                leaderKey = nil
                leaderId = nil
                leaderFocused = false
            }
            changed = applyGrid(cols: nextCols, rows: nextRows)
        }

        return TerminalGridUpdate(
            accept: true,
            changed: changed,
            leaderChanged: leaderKey != prevKey,
            cols: cols,
            rows: rows,
            leader: leaderId
        )
    }

    public func onFocus(
        senderId: String? = nil,
        viewerId: String?,
        focused: Bool,
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> TerminalGridUpdate {
        let vid = (viewerId?.isEmpty == false) ? viewerId : nil
        let key = Self.compositeKey(senderId: senderId, viewerId: vid)
        let prevKey = leaderKey
        var changed = false

        if focused, let key {
            leaderKey = key
            leaderId = vid
            leaderFocused = true
            leaderActiveAt = now
            if let pref = preferredSizes[key] {
                changed = applyGrid(cols: pref.cols, rows: pref.rows)
            }
        } else if !focused, let key, key == leaderKey {
            leaderFocused = false
        }

        return TerminalGridUpdate(
            accept: true,
            changed: changed,
            leaderChanged: leaderKey != prevKey,
            cols: cols,
            rows: rows,
            leader: leaderId
        )
    }

    public func onInput(
        senderId: String? = nil,
        viewerId: String?,
        auto: Bool,
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> TerminalGridUpdate {
        let vid = (viewerId?.isEmpty == false) ? viewerId : nil
        let key = Self.compositeKey(senderId: senderId, viewerId: vid)
        if auto {
            let accept = (leaderKey == nil) || (key != nil && key == leaderKey)
            return TerminalGridUpdate(
                accept: accept,
                changed: false,
                leaderChanged: false,
                cols: cols,
                rows: rows,
                leader: leaderId
            )
        }

        let prevKey = leaderKey
        var changed = false
        if let key {
            leaderKey = key
            leaderId = vid
            leaderFocused = true
            leaderActiveAt = now
            if let pref = preferredSizes[key] {
                changed = applyGrid(cols: pref.cols, rows: pref.rows)
            }
        }

        return TerminalGridUpdate(
            accept: true,
            changed: changed,
            leaderChanged: leaderKey != prevKey,
            cols: cols,
            rows: rows,
            leader: leaderId
        )
    }
}

// MARK: - Sync Rate Limiter

public final class TerminalSyncRateLimiter {
    private var lastBySender: [String: TimeInterval] = [:]
    private var recentGlobal: [TimeInterval] = []
    private let perSender: TimeInterval
    private let globalWindow: TimeInterval
    private let maxGlobal: Int

    public init(perSender: TimeInterval = 1.0, globalWindow: TimeInterval = 1.0, maxGlobal: Int = 2) {
        self.perSender = perSender
        self.globalWindow = globalWindow
        self.maxGlobal = maxGlobal
    }

    public func allow(senderId: String?, now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        let key = (senderId?.isEmpty == false) ? senderId! : "_anon"
        if let prev = lastBySender[key], (now - prev) < perSender { return false }
        recentGlobal.removeAll { (now - $0) >= globalWindow }
        if recentGlobal.count >= maxGlobal { return false }
        lastBySender[key] = now
        if lastBySender.count > 256, let oldest = lastBySender.min(by: { $0.value < $1.value })?.key {
            lastBySender.removeValue(forKey: oldest)
        }
        recentGlobal.append(now)
        return true
    }
}

// MARK: - OSC 7501 / OSC 9 / OSC 777 Streaming Scanner & Alert Tracker

public struct TerminalAgentStatus: Equatable, Sendable {
    public let state: String
    public let kind: String?
    public let progress: Int?
    public let app: String?
    public let title: String?
    public let msg: String?
    public let ts: Int64

    public func asPayloadDict() -> [String: Any] {
        var out: [String: Any] = ["state": state, "ts": ts]
        if let kind, !kind.isEmpty { out["kind"] = kind }
        if let progress { out["progress"] = progress }
        if let app, !app.isEmpty { out["app"] = app }
        if let title, !title.isEmpty { out["title"] = title }
        if let msg, !msg.isEmpty { out["msg"] = msg }
        return out
    }
}

public enum TerminalOSCEvent: Equatable, Sendable {
    case status(id: String, state: String, kind: String?, progress: Int?, app: String, title: String, msg: String)
    case notify(title: String, msg: String)
}

public final class TerminalOSCScanner {
    private static let validStates: Set<String> = ["idle", "working", "done", "blocked", "error", "clear"]
    private static let validKinds: Set<String> = ["permission", "question", "auth"]

    private var mode = 0 // 0=ground, 1=ESC, 2=in OSC, 3=ESC in OSC
    private var buffer: [UInt8] = []
    private let maxSeqBytes: Int

    public init(maxSeqBytes: Int = 8 * 1024) {
        self.maxSeqBytes = maxSeqBytes
    }

    private func reset() {
        mode = 0
        buffer.removeAll(keepingCapacity: true)
    }

    public func feed(_ data: Data) -> [TerminalOSCEvent] {
        var events: [TerminalOSCEvent] = []
        for b in data {
            switch mode {
            case 0:
                if b == 0x1B { mode = 1 }
            case 1:
                if b == 0x5D {
                    mode = 2
                    buffer.removeAll(keepingCapacity: true)
                } else if b == 0x1B {
                    mode = 1
                } else {
                    mode = 0
                }
            case 2:
                if b == 0x07 {
                    if let ev = Self.parsePayload(buffer) { events.append(ev) }
                    reset()
                } else if b == 0x1B {
                    mode = 3
                } else if b == 0x00 || b == 0x18 || b == 0x1A {
                    reset()
                } else if buffer.count < maxSeqBytes {
                    buffer.append(b)
                } else {
                    reset()
                }
            case 3:
                if b == 0x5C {
                    if let ev = Self.parsePayload(buffer) { events.append(ev) }
                    reset()
                } else if b == 0x5D {
                    mode = 2
                    buffer.removeAll(keepingCapacity: true)
                } else if b == 0x1B {
                    mode = 1
                    buffer.removeAll(keepingCapacity: true)
                } else {
                    reset()
                }
            default:
                reset()
            }
        }
        return events
    }

    public static func sanitize(_ raw: String, maxLen: Int = 200) -> String {
        var scalars: [UnicodeScalar] = []
        scalars.reserveCapacity(min(raw.unicodeScalars.count, maxLen))
        var prevSpace = false
        for s in raw.unicodeScalars {
            let v = s.value
            if v == 0x0A || v == 0x0D || v == 0x2028 || v == 0x2029 {
                if !prevSpace {
                    scalars.append(" ")
                    prevSpace = true
                }
                continue
            }
            if v <= 0x1F || (v >= 0x7F && v <= 0x9F) ||
                v == 0x200E || v == 0x200F ||
                (v >= 0x202A && v <= 0x202E) ||
                (v >= 0x2066 && v <= 0x2069) {
                continue
            }
            scalars.append(s)
            prevSpace = false
            if scalars.count >= maxLen { break }
        }
        return String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces)
    }

    private static func decodeBase64UTF8(_ raw: String, maxLen: Int) -> String {
        guard !raw.isEmpty else { return "" }
        var norm = raw.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = norm.count % 4
        if rem > 0 { norm += String(repeating: "=", count: 4 - rem) }
        guard let decoded = Data(base64Encoded: norm),
              let str = String(data: decoded, encoding: .utf8) else { return "" }
        return sanitize(str, maxLen: maxLen)
    }

    private static func parsePayload(_ bytes: [UInt8]) -> TerminalOSCEvent? {
        guard let str = String(bytes: bytes, encoding: .utf8),
              let semi = str.firstIndex(of: ";"),
              semi > str.startIndex else { return nil }
        let code = String(str[..<semi])
        let body = String(str[str.index(after: semi)...])

        if code == "7501" {
            var id = ""
            var state = ""
            var kind: String?
            var progress: Int?
            var app = ""
            var title = ""
            var msg = ""
            for part in body.split(separator: ":", omittingEmptySubsequences: true) {
                guard let eq = part.firstIndex(of: "="), eq > part.startIndex else { continue }
                let k = String(part[..<eq])
                let v = String(part[part.index(after: eq)...])
                switch k {
                case "state":
                    if validStates.contains(v) { state = v }
                case "id":
                    id = sanitize(v, maxLen: 80)
                case "kind":
                    if validKinds.contains(v) { kind = v }
                case "progress":
                    if let n = Int(v), (0...100).contains(n) { progress = n }
                case "app":
                    app = sanitize(v, maxLen: 40)
                case "title":
                    title = decodeBase64UTF8(v, maxLen: 120)
                case "msg":
                    msg = decodeBase64UTF8(v, maxLen: 240)
                default:
                    break
                }
            }
            guard !state.isEmpty else { return nil }
            return .status(id: id, state: state, kind: kind, progress: progress, app: app, title: title, msg: msg)
        }

        if code == "9" {
            if body.hasPrefix("4;") { return nil }
            let msg = sanitize(body, maxLen: 240)
            guard !msg.isEmpty else { return nil }
            return .notify(title: "", msg: msg)
        }

        if code == "777" {
            guard body.hasPrefix("notify;") else { return nil }
            let rest = String(body.dropFirst("notify;".count))
            let title: String
            let msg: String
            if let sep = rest.firstIndex(of: ";") {
                title = sanitize(String(rest[..<sep]), maxLen: 120)
                msg = sanitize(String(rest[rest.index(after: sep)...]), maxLen: 240)
            } else {
                title = sanitize(rest, maxLen: 120)
                msg = ""
            }
            guard !title.isEmpty || !msg.isEmpty else { return nil }
            return .notify(title: title, msg: msg)
        }

        return nil
    }
}

public struct TerminalOSCAlertResult: Equatable, Sendable {
    public let statusChanged: Bool
    public let agentStatus: TerminalAgentStatus?
    public let alertText: String?
}

public final class TerminalOSCAlertTracker {
    public private(set) var currentStatus: TerminalAgentStatus?
    private var lastAlertKey: String = ""
    private var lastAlertAt: TimeInterval = 0
    private var lastGlobalAlertAt: TimeInterval = -.infinity
    private let cooldown: TimeInterval
    private let globalCooldown: TimeInterval

    public init(cooldown: TimeInterval = 5, globalCooldown: TimeInterval = 15) {
        self.cooldown = cooldown
        self.globalCooldown = globalCooldown
    }

    private static func formatAlert(prefix: String, title: String?, msg: String?) -> String {
        let parts = [title, msg].compactMap { ($0?.isEmpty == false) ? $0 : nil }.joined(separator: ": ")
        return parts.isEmpty ? prefix : "\(prefix) — \(parts)"
    }

    private func tryEmitAlert(key: String, candidate: String, now: TimeInterval) -> String? {
        if (now - lastGlobalAlertAt) < globalCooldown { return nil }
        if key == lastAlertKey && (now - lastAlertAt) < cooldown { return nil }
        lastAlertKey = key
        lastAlertAt = now
        lastGlobalAlertAt = now
        return candidate
    }

    public func apply(_ event: TerminalOSCEvent, now: TimeInterval = Date().timeIntervalSince1970) -> TerminalOSCAlertResult {
        var statusChanged = false
        var alertText: String?

        switch event {
        case let .status(id, state, kind, progress, app, title, msg):
            // Track root status only; ignore child sub-records.
            if !id.isEmpty {
                return TerminalOSCAlertResult(statusChanged: false, agentStatus: currentStatus, alertText: nil)
            }
            let prevState = currentStatus?.state
            if state == "clear" {
                if currentStatus != nil {
                    currentStatus = nil
                    statusChanged = true
                }
            } else {
                let next = TerminalAgentStatus(
                    state: state,
                    kind: kind,
                    progress: progress,
                    app: app.isEmpty ? nil : app,
                    title: title.isEmpty ? nil : title,
                    msg: msg.isEmpty ? nil : msg,
                    ts: Int64(now * 1000)
                )
                let same = currentStatus?.state == next.state &&
                    currentStatus?.kind == next.kind &&
                    currentStatus?.progress == next.progress &&
                    currentStatus?.app == next.app &&
                    currentStatus?.title == next.title &&
                    currentStatus?.msg == next.msg
                currentStatus = next
                statusChanged = !same
                if (state == "blocked" || state == "error") && (prevState != state || statusChanged) {
                    let label = state == "blocked"
                        ? "[terminal] Needs attention\(kind.map { " (\($0))" } ?? "")"
                        : "[terminal] Reported an error"
                    let key = "7501:\(state):\(kind ?? ""):\(title):\(msg)"
                    let candidate = Self.formatAlert(prefix: label, title: title.isEmpty ? app : title, msg: msg)
                    alertText = tryEmitAlert(key: key, candidate: candidate, now: now)
                }
            }

        case let .notify(title, msg):
            let key = "osc:\(title):\(msg)"
            let candidate = Self.formatAlert(prefix: "[terminal] Alert", title: title, msg: msg)
            alertText = tryEmitAlert(key: key, candidate: candidate, now: now)
        }

        return TerminalOSCAlertResult(statusChanged: statusChanged, agentStatus: currentStatus, alertText: alertText)
    }
}
