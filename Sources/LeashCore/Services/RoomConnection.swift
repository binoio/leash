import AppKit
import Foundation

public enum RoomConnectionState: Equatable {
    case disconnected
    case connecting
    case connected
    case roomClosed
    case kicked
    case needsInvite
    case error(String)

    public var label: String {
        switch self {
        case .disconnected: return "Disconnected"
        case .connecting: return "Connecting…"
        case .connected: return "Connected"
        case .roomClosed: return "Room Closed"
        case .kicked: return "Kicked"
        case .needsInvite: return "Needs Invite"
        case .error(let msg): return "Error: \(msg)"
        }
    }

    public var isOnline: Bool {
        if case .connected = self { return true }
        return false
    }
}

struct NeedsInviteError: Error {}

@MainActor
public final class RoomConnection: ObservableObject {
    @Published public var config: JoinedRoomConfig
    @Published public private(set) var state: RoomConnectionState = .disconnected
    @Published public private(set) var terminalActive: Bool = false
    @Published public private(set) var screenActive: Bool = false
    @Published public private(set) var lastEventDescription: String = ""

    private var wsTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var shouldRun = false
    private var hasAnnouncedJoin = false
    private var liveBackoff = LiveFrameBackoff()
    /// Other connections watching each live type, as last reported by the relay
    /// (`live_viewers`); nil until it says, so frames flow as before on an older relay.
    private var liveViewers: [String: Int] = [:]
    /// Screen format negotiation for the current share: H.264 only while every viewer's
    /// screen_sync lists it; one viewer without it pins the share to JPEG.
    private var screenJpegOnly = false
    /// This Mac's live (session) key for term/screen frames in v2 rooms; nil = not registered.
    private var liveKey: LiveKey?
    private var liveKeyUnsupported = false

    private var terminalSession: NativeTerminalSession?
    private var terminalLeader = TerminalLeaderTracker()
    private var terminalSyncLimiter = TerminalSyncRateLimiter()
    private var terminalAlertTracker = TerminalOSCAlertTracker()
    private var termSeq: Int = 0
    private var lastTermSendTask: Task<Void, Never>?
    private var screenSession: NativeScreenShareSession?
    private var terminalApprovals = SessionApprovals()
    private var screenApprovals = SessionApprovals()
    private let replayGuard = ReplayGuard(ttl: 600)
    /// v2 rooms: public keys by kid, accepted only when they hash to that kid.
    private var keyCache: [String: (ed: String, pq: String)] = [:]
    private var isV2Room: Bool { PQ.isKid(config.ownerFingerprint) }
    private let urlSession: URLSession

    public init(config: JoinedRoomConfig) {
        self.config = config
        let sessionCfg = URLSessionConfiguration.default
        sessionCfg.waitsForConnectivity = true
        self.urlSession = URLSession(configuration: sessionCfg)
    }

    public func updateConfig(_ newConfig: JoinedRoomConfig) {
        if config.autoApproveRemoteControl && !newConfig.autoApproveRemoteControl {
            terminalApprovals.revokeAll()
            screenApprovals.revokeAll()
        }
        self.config = newConfig
        if !newConfig.allowTerminal { stopTerminal() }
        if !newConfig.allowScreen { stopScreen() }
        if state.isOnline {
            Task { await sendHostState() }
        }
    }

    public func connect() {
        guard !shouldRun else { return }
        shouldRun = true
        state = .connecting
        startSocketLoop()
    }

    public func disconnect() {
        shouldRun = false
        reconnectTask?.cancel()
        reconnectTask = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        stopTerminal()
        stopScreen()
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        state = .disconnected
    }

    /// Checks the relay once without connecting, so a room closed while Leash
    /// was not connected to it is noticed too. Network errors are ignored.
    public func refreshClosedState() async {
        guard !shouldRun, state != .roomClosed else { return }
        if let open = try? await verifyRoomMetadata(), !open, !shouldRun {
            state = .roomClosed
            lastEventDescription = "Room closed by owner"
        }
    }

    public func leaveRoom() async {
        stopTerminal()
        stopScreen()
        if state.isOnline {
            await sendStatus("\(config.hostName) left the room", kind: "leave")
            await sendPresence("offline")
        }
        await relinquishMembership()
        disconnect()
    }

    public func stopAllSessions() {
        stopTerminal()
        stopScreen()
    }

    // MARK: - WebSocket Connection & Heartbeat

    private func startSocketLoop() {
        guard shouldRun else { return }
        receiveTask?.cancel()
        heartbeatTask?.cancel()

        receiveTask = Task { [weak self] in
            guard let self else { return }
            do {
                let metaOK = try await self.verifyRoomMetadata()
                if !metaOK {
                    self.shouldRun = false
                    self.state = .roomClosed
                    return
                }

                guard let wsURL = self.makeWebSocketURL() else {
                    self.state = .error("Invalid WebSocket URL")
                    return
                }

                let task = self.urlSession.webSocketTask(with: wsURL)
                self.wsTask = task
                task.resume()

                self.state = .connected
                self.lastEventDescription = "Online"

                if !self.hasAnnouncedJoin {
                    self.hasAnnouncedJoin = true
                    await self.sendStatus("\(self.config.hostName) joined the room", kind: "join")
                }
                await self.sendPresence("listening")
                await self.sendHostState()
                self.startHeartbeat()

                while self.shouldRun && !Task.isCancelled {
                    let message = try await task.receive()
                    switch message {
                    case .string(let text):
                        await self.handleRawFrame(text)
                    case .data(let data):
                        if let text = String(data: data, encoding: .utf8) {
                            await self.handleRawFrame(text)
                        }
                    @unknown default:
                        break
                    }
                }
            } catch {
                if !self.shouldRun || Task.isCancelled { return }
                // 4003: the relay closed the socket because this key is no longer a member.
                if error is NeedsInviteError || self.wsTask?.closeCode.rawValue == 4003 {
                    self.markNeedsInvite()
                    return
                }
                self.state = .error(error.localizedDescription)
                self.scheduleReconnect(after: LiveFrameBackoff.reconnectDelay(closeCode: self.wsTask?.closeCode.rawValue ?? 0))
            }
        }
    }

    private func startHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                // Tabs ask for host state when they connect (host_sync), so this beat only proves
                // liveness (tabs drop a host after 150 s); each beat is several hybrid-signed envelopes.
                try? await Task.sleep(nanoseconds: 45_000_000_000)
                guard let self, self.shouldRun, self.state.isOnline else { break }
                await self.sendPresence("listening")
                await self.sendHostState()
                if let t = self.terminalSession {
                    await self.sendTermFrame(self.termStatePayload(for: t))
                }
                if let s = self.screenSession {
                    await self.sendScreenFrame([
                        "kind": "screen_state",
                        "sessionId": s.sessionId,
                        "mode": s.mode,
                        "title": s.title,
                        "fps": s.fps
                    ])
                }
            }
        }
    }

    private func scheduleReconnect(after seconds: TimeInterval = 3) {
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard let self, self.shouldRun, !Task.isCancelled else { return }
            self.state = .connecting
            self.startSocketLoop()
        }
    }

    private func makeWebSocketURL() -> URL? {
        guard var comps = URLComponents(string: config.origin) else { return nil }
        comps.scheme = (comps.scheme == "https") ? "wss" : "ws"
        let base = comps.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        comps.path = base.isEmpty ? "/ws" : "/\(base)/ws"
        comps.queryItems = [
            URLQueryItem(name: "room", value: config.id),
            URLQueryItem(name: "after", value: "999999999"),
            URLQueryItem(name: "auth", value: try? config.identity.authToken(roomId: config.id)),
            // Opt in to live-frame subscriptions without watching anything: Leash hosts shares,
            // so it must not count as a viewer of other hosts' frames (it still receives input).
            URLQueryItem(name: "livesub", value: "1")
        ]
        return comps.url
    }

    /// Gives up this Mac's membership (and any grant) on the relay, signed by its own key.
    /// Best effort: the room is removed locally either way.
    private func relinquishMembership() async {
        let ts = String(Int64(Date().timeIntervalSince1970 * 1000))
        let statement = "collar-relinquish-v1|\(config.id)|\(config.identity.id)|leave|\(ts)"
        guard let body = try? config.identity.signedBody(statement),
              let url = URL(string: "\(config.origin)/api/rooms/\(config.id)/relinquish") else { return }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 5)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        _ = try? await urlSession.data(for: req)
    }

    /// Public keys for a kid from the relay, accepted only if they hash to that kid.
    private func resolveKeys(_ kid: String) async -> (ed: String, pq: String)? {
        if let cached = keyCache[kid] { return cached }
        if config.identity.isV2, kid == config.identity.kid, let pq = config.identity.pqPub {
            return (config.identity.pubKey, pq)
        }
        guard var comps = URLComponents(string: "\(config.origin)/api/rooms/\(config.id)/keys") else { return nil }
        comps.queryItems = [URLQueryItem(name: "kid", value: kid)]
        guard let url = comps.url,
              let (data, _) = try? await urlSession.data(for: URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 5)),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let keys = json["keys"] as? [[String: Any]],
              let entry = keys.first(where: { $0["kid"] as? String == kid }),
              let ed = entry["ed"] as? String, let pq = entry["pq"] as? String,
              (try? PQ.kid(edPub: ed, pqPub: pq)) == kid else { return nil }
        keyCache[kid] = (ed, pq)
        return (ed, pq)
    }

    /// v2 rooms: publish this Mac's public keys so others can verify its messages (idempotent).
    private func registerKeys() async {
        guard isV2Room, let body = try? config.identity.keyRegistrationBody(roomId: config.id),
              let url = URL(string: "\(config.origin)/api/rooms/\(config.id)/keys") else { return }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        _ = try? await urlSession.data(for: req)
    }

    /// Adds `X-Collar-Auth`, which invite-only rooms require from members.
    private func authorize(_ request: inout URLRequest) {
        if let token = try? config.identity.authToken(roomId: config.id) {
            request.setValue(token, forHTTPHeaderField: "X-Collar-Auth")
        }
    }

    /// Stops trying when an invite-only room no longer admits this Mac.
    private func markNeedsInvite() {
        shouldRun = false
        stopTerminal()
        stopScreen()
        reconnectTask?.cancel()
        heartbeatTask?.cancel()
        state = .needsInvite
        lastEventDescription = "This Mac is not a member of the room. Ask the owner for a new invite (Connect Leash)."
    }

    private func verifyRoomMetadata() async throws -> Bool {
        guard let url = URL(string: "\(config.origin)/api/rooms/\(config.id)") else {
            throw URLError(.badURL)
        }
        var metaRequest = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        authorize(&metaRequest)
        let (data, response) = try await urlSession.data(for: metaRequest)
        guard let http = response as? HTTPURLResponse else { return false }
        if http.statusCode == 404 || http.statusCode == 410 { return false }
        guard http.statusCode == 200 else {
            throw NSError(domain: "Leash", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: "HTTP \(http.statusCode) checking room"
            ])
        }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if (json["closed"] as? Bool) == true { return false }
            if (json["accessMode"] as? String) == "invite", (json["member"] as? Bool) == false {
                throw NeedsInviteError()
            }
            if let fp = json["ownerFingerprint"] as? String, fp != config.ownerFingerprint {
                throw CollarCryptoError.invalidSignature
            }
            if isV2Room {
                // Pin: the owner's two public keys must hash to the kid in the room link.
                guard PQ.isSupported, config.identity.isV2,
                      let ed = json["ownerPubKey"] as? String, let pq = json["ownerPqPub"] as? String,
                      (try? PQ.kid(edPub: ed, pqPub: pq)) == config.ownerFingerprint else {
                    throw CollarCryptoError.invalidRoomURL(PQ.isSupported ? "Owner keys do not match the room link." : PQ.unsupportedMessage)
                }
                keyCache[config.ownerFingerprint] = (ed, pq)
                await registerKeys()
            }
        }
        return true
    }

    // MARK: - Outbound Envelopes

    private func sendEnvelope(_ payload: [String: Any], type: String, notify: Bool,
                              binary: Data? = nil, liveKey: LiveKey? = nil, bulk: Bool = false) async {
        var full = payload
        full["senderName"] = config.hostName
        full["senderRole"] = "agent"
        full["ts"] = Int64(Date().timeIntervalSince1970 * 1000)

        guard let env = try? CollarCrypto.encryptAndSign(
            roomId: config.id,
            roomSecret: config.roomSecret,
            identity: config.identity,
            payload: full,
            type: type,
            notify: notify,
            binary: binary,
            liveKey: liveKey,
            bulk: bulk
        ) else { return }

        if let ws = wsTask, state.isOnline {
            struct WSFrame: Encodable {
                let action = "send"
                let envelope: CollarEnvelope
            }
            if let data = try? JSONEncoder().encode(WSFrame(envelope: env)),
               let text = String(data: data, encoding: .utf8) {
                try? await ws.send(.string(text))
                return
            }
        }

        // Fallback to HTTP POST when WS isn't ready
        guard let url = URL(string: "\(config.origin)/api/rooms/\(config.id)/messages") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        authorize(&req)
        req.httpBody = try? JSONEncoder().encode(env)
        _ = try? await urlSession.data(for: req)
    }

    private func sendStatus(_ text: String, kind: String = "status") async {
        await sendEnvelope(["kind": kind, "text": text], type: "status", notify: false)
    }

    private func sendPresence(_ presenceState: String) async {
        await sendEnvelope(["kind": "presence", "state": presenceState], type: "presence", notify: false)
    }

    private func sendTermFrame(_ payload: [String: Any], binary: Data? = nil) async {
        await sendLiveFrame(payload, type: "term", binary: binary)
    }

    @discardableResult
    private func sendScreenFrame(_ payload: [String: Any], binary: Data? = nil) async -> Bool {
        await sendLiveFrame(payload, type: "screen", binary: binary)
    }

    /// An H.264 chunk from the capture session. A frame that is not sent breaks every frame after
    /// it for the viewers, so ask for a keyframe to resume with.
    private func sendScreenVideo(_ chunk: H264Chunk, seq: Int) async {
        guard let s = screenSession else { return }
        var header: [String: Any] = [
            "kind": "screen_frame", "sessionId": s.sessionId, "mime": "video/h264",
            "codec": chunk.codec, "key": chunk.isKeyframe, "seq": seq, "pts": chunk.presentationTimeMs,
        ]
        if let avcC = chunk.avcC { header["desc"] = Base64URL.encode(avcC) }
        if !(await sendScreenFrame(header, binary: chunk.data)) { s.requestKeyframe() }
    }

    /// Live frames: bulk output (term_out / screen_frame) goes as raw bytes (bin1), only while
    /// someone watches; this host's own frames are signed with its live key when it has one.
    @discardableResult
    private func sendLiveFrame(_ payload: [String: Any], type: String, binary: Data?) async -> Bool {
        guard liveBackoff.allows() else { return false }
        let kind = payload["kind"] as? String ?? ""
        let bulk = kind == "term_out" || kind == "screen_frame"
        if bulk && liveViewers[type] == 0 { return false }
        let key = CollarCrypto.liveHostKinds.contains(kind) ? await ensureLiveKey() : nil
        await sendEnvelope(payload, type: type, notify: false, binary: bulk ? binary : nil, liveKey: key, bulk: bulk)
        return true
    }

    /// Registers (or renews) this Mac's live key; nil when the room or relay doesn't support one.
    private func ensureLiveKey() async -> LiveKey? {
        guard isV2Room, config.identity.isV2, !liveKeyUnsupported else { return nil }
        if let liveKey, liveKey.isFresh() { return liveKey }
        let fresh = LiveKey()
        guard let body = try? fresh.registrationBody(roomId: config.id, identity: config.identity),
              let url = URL(string: "\(config.origin)/api/rooms/\(config.id)/live-keys") else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        authorize(&req)
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (_, resp) = try? await urlSession.data(for: req), let http = resp as? HTTPURLResponse else { return nil }
        if http.statusCode == 201 {
            liveKey = fresh
            return fresh
        }
        // An older relay without live keys: keep signing frames with both keys.
        if [400, 404, 405].contains(http.statusCode) { liveKeyUnsupported = true }
        return nil
    }

    private func termStatePayload(for t: NativeTerminalSession) -> [String: Any] {
        var payload: [String: Any] = [
            "kind": "term_state",
            "sessionId": t.sessionId,
            "mode": t.mode,
            "cols": terminalLeader.cols,
            "rows": terminalLeader.rows,
            "title": t.title
        ]
        if let leader = terminalLeader.leaderId {
            payload["leader"] = leader
        } else {
            payload["leader"] = NSNull()
        }
        if let status = terminalAlertTracker.currentStatus {
            payload["agentStatus"] = status.asPayloadDict()
        } else {
            payload["agentStatus"] = NSNull()
        }
        return payload
    }

    private func enqueueTermSend(_ op: @escaping @MainActor () async -> Void) {
        let prev = lastTermSendTask
        let next = Task { @MainActor in
            await prev?.value
            await op()
        }
        lastTermSendTask = next
    }

    private func emitTerminalGridUpdate(_ update: TerminalGridUpdate, session t: NativeTerminalSession) {
        t.setHasActiveLeader(terminalLeader.hasActiveLeader())
        if update.changed {
            t.flushNow()
            t.resize(cols: update.cols, rows: update.rows)
            let sid = t.sessionId
            let cols = update.cols
            let rows = update.rows
            let leader: Any = update.leader ?? NSNull()
            enqueueTermSend { [weak self] in
                guard let self, let cur = self.terminalSession, cur.sessionId == sid else { return }
                await self.sendTermFrame(self.termStatePayload(for: cur))
                guard self.liveViewers["term"] != 0 else { return }
                self.termSeq += 1
                await self.sendTermFrame([
                    "kind": "term_out",
                    "sessionId": sid,
                    "seq": self.termSeq,
                    "cols": cols,
                    "rows": rows,
                    "leader": leader
                ], binary: Data())
            }
        } else if update.leaderChanged {
            let sid = t.sessionId
            enqueueTermSend { [weak self] in
                guard let self, let cur = self.terminalSession, cur.sessionId == sid else { return }
                await self.sendTermFrame(self.termStatePayload(for: cur))
            }
        }
    }

    private func handleTerminalOSCEvent(_ ev: TerminalOSCEvent, sessionId sid: String) {
        guard let t = terminalSession, t.sessionId == sid else { return }
        let res = terminalAlertTracker.apply(ev)
        if res.statusChanged {
            enqueueTermSend { [weak self] in
                guard let self, let cur = self.terminalSession, cur.sessionId == sid else { return }
                await self.sendTermFrame(self.termStatePayload(for: cur))
            }
        }
        if let alertText = res.alertText, config.notifyTerminalAlerts {
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.sendEnvelope(
                    ["kind": "status", "text": "\(self.config.hostName): \(alertText)"],
                    type: "status",
                    notify: true
                )
            }
        }
    }

    private func applyLiveViewers(_ counts: [String: Int]) {
        let wasScreen = liveViewers["screen"]
        for (k, v) in counts { liveViewers[k] = v }
        let term = liveViewers["term"] ?? 1
        terminalSession?.setActive(term > 0)
        let screen = liveViewers["screen"] ?? 1
        screenSession?.setActive(screen > 0)
        // A viewer arrived after capture was paused: send the next frame even if unchanged.
        if wasScreen == 0 && screen > 0 { screenSession?.requestKeyframe() }
    }

    private func sendHostState() async {
        await sendScreenFrame([
            "kind": "host_state",
            "hostId": config.identity.fingerprint,
            "hostName": config.hostName,
            "capabilities": [
                "deviceAccess": true,
                "term": config.allowTerminal,
                "screen": config.allowScreen,
                "rw": config.allowInteractiveControl
            ],
            "termActive": terminalSession != nil,
            "screenActive": screenSession != nil
        ])
    }

    // MARK: - Inbound Frame Handling

    private func handleRawFrame(_ text: String) async {
        guard let data = text.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let event = raw["event"] as? String else { return }

        if event == "error", let info = raw["data"] as? [String: Any] {
            liveBackoff.note(relayError: info)
            let status = (info["status"] as? NSNumber)?.intValue
            if status == 413, let max = (info["maxBytes"] as? NSNumber)?.intValue {
                screenSession?.limitFrameBytes(relayMaxCiphertext: max)
            }
            // The relay forgot our live key (restart or expiry): register a new one next frame.
            if status == 403, (info["error"] as? String) == "Unknown live key" { liveKey = nil }
            return
        }

        if event == "live_viewers", let counts = raw["data"] as? [String: Any] {
            applyLiveViewers(counts.compactMapValues { ($0 as? NSNumber)?.intValue })
            return
        }
        if event == "live_idle", let info = raw["data"] as? [String: Any], let type = info["type"] as? String {
            applyLiveViewers([type: 0])
            return
        }

        if event == "room_closed" {
            shouldRun = false
            stopTerminal()
            stopScreen()
            state = .roomClosed
            lastEventDescription = "Room closed by owner"
            return
        }

        guard event == "message" || event == "term" || event == "screen",
              let envObj = raw["data"],
              let envData = try? JSONSerialization.data(withJSONObject: envObj),
              let envelope = try? JSONDecoder().decode(CollarEnvelope.self, from: envData) else { return }

        guard replayGuard.accept(envelope.signature) else { return }
        var senderKeys: (ed: String, pq: String)? = nil
        if isV2Room {
            guard let kid = envelope.senderKid, PQ.isKid(kid), let keys = await resolveKeys(kid) else { return }
            senderKeys = keys
        }
        guard let dec = try? CollarCrypto.verifyAndDecrypt(
            roomId: config.id,
            roomSecret: config.roomSecret,
            envelope: envelope,
            v2Room: isV2Room,
            senderKeys: senderKeys
        ) else { return }

        if dec.senderFingerprint == config.identity.fingerprint { return }

        // Freshness check for all ephemeral frames (including owner frames).
        if event == "term" || event == "screen" {
            guard let ts = dec.payload["ts"] as? Double else { return }
            let ageSec = abs(Date().timeIntervalSince1970 - ts / 1000.0)
            if ageSec > 120 { return }
        }

        let kind = dec.payload["kind"] as? String ?? ""
        let isOwner = dec.senderFingerprint == config.ownerFingerprint

        // Handle kick from owner
        if kind == "kick" && isOwner && (dec.payload["targetFingerprint"] as? String) == config.identity.fingerprint {
            shouldRun = false
            stopTerminal()
            stopScreen()
            await sendPresence("offline")
            state = .kicked
            lastEventDescription = "Kicked by room owner"
            wsTask?.cancel(with: .normalClosure, reason: nil)
            return
        }

        // Sync requests
        if kind == "host_sync" || kind == "term_sync" || kind == "screen_sync" {
            await sendHostState()
            if kind == "term_sync", let t = terminalSession {
                guard terminalSyncLimiter.allow(senderId: dec.senderId) else { return }
                let targetViewer = (dec.payload["viewerId"] as? String).flatMap { !$0.isEmpty && $0.count <= 32 ? $0 : nil }
                let syncId = (dec.payload["syncId"] as? String).flatMap { !$0.isEmpty && $0.count <= 32 ? $0 : nil }
                // Avoid dropping a snapshot when term_sync races ahead of live_viewers: {term: 1}.
                if liveViewers["term"] == 0 { liveViewers.removeValue(forKey: "term") }
                t.setActive(true)
                let sid = t.sessionId
                let sb = t.snapshotScrollback()
                enqueueTermSend { [weak self] in
                    guard let self, let cur = self.terminalSession, cur.sessionId == sid else { return }
                    await self.sendTermFrame(self.termStatePayload(for: cur))
                    if !sb.isEmpty || targetViewer != nil {
                        self.termSeq += 1
                        var header: [String: Any] = [
                            "kind": "term_out",
                            "sessionId": sid,
                            "seq": self.termSeq,
                            "snapshot": true,
                            "cols": self.terminalLeader.cols,
                            "rows": self.terminalLeader.rows,
                            "leader": self.terminalLeader.leaderId ?? NSNull()
                        ]
                        if let targetViewer { header["targetViewer"] = targetViewer }
                        if let syncId { header["syncId"] = syncId }
                        await self.sendTermFrame(header, binary: sb)
                    }
                }
            }
            if kind == "screen_sync", let s = screenSession {
                await sendScreenFrame([
                    "kind": "screen_state",
                    "sessionId": s.sessionId,
                    "mode": s.mode,
                    "title": s.title,
                    "fps": s.fps
                ])
                // Format negotiation: newer viewers list what they decode; older ones list nothing.
                let formats = dec.payload["formats"] as? [String] ?? []
                if !formats.contains("h264") { screenJpegOnly = true }
                s.setFormat(screenJpegOnly ? .jpeg : .h264)
                if s.currentFormat == .h264 {
                    s.requestKeyframe()
                } else {
                    let frame = s.currentFrame()
                    if !frame.isEmpty {
                        await sendScreenFrame(["kind": "screen_frame", "sessionId": s.sessionId, "mime": "image/jpeg"], binary: frame)
                    } else {
                        s.requestKeyframe()
                    }
                }
            }
            return
        }

        let terminalAction = ["term_in", "term_resize", "term_focus"].contains(kind)
        let hostAction = ["host_start_term", "host_stop_term", "host_start_screen", "host_stop_screen"].contains(kind)
        guard terminalAction || hostAction || kind == "screen_input",
              (isOwner || (event == (terminalAction ? "term" : "screen") &&
                           dec.payload["ts"] is Double)),
              await permitsControl(dec) else { return }

        let targetHost = dec.payload["hostId"] as? String
        let hostMatches = ((isOwner && targetHost == nil) || targetHost == config.identity.fingerprint)

        switch kind {
        case "host_start_term":
            if hostMatches && config.allowTerminal {
                await startTerminalIfApproved(dec)
            }
        case "host_stop_term":
            if hostMatches { stopTerminal() }
        case "host_start_screen":
            if hostMatches && config.allowScreen {
                await startScreenIfApproved(dec)
            }
        case "host_stop_screen":
            if hostMatches { stopScreen() }
        case "term_in":
            guard config.allowInteractiveControl, event == "term",
                  let t = terminalSession,
                  t.mode == "rw",
                  (dec.payload["sessionId"] as? String) == t.sessionId,
                  let b64 = dec.payload["data"] as? String,
                  let bytes = Data(base64Encoded: b64),
                  await inputApproved(.terminal, dec: dec, sessionId: t.sessionId),
                  terminalSession === t else { return }
            let viewerId = dec.payload["viewerId"] as? String
            let isAuto = (dec.payload["auto"] as? Bool) ?? false
            let update = terminalLeader.onInput(senderId: dec.senderId, viewerId: viewerId, auto: isAuto)
            guard update.accept else { return }
            emitTerminalGridUpdate(update, session: t)
            t.writeInput(bytes)
        case "term_resize":
            guard config.allowInteractiveControl, event == "term",
                  let t = terminalSession,
                  t.mode == "rw",
                  (dec.payload["sessionId"] as? String) == t.sessionId,
                  await inputApproved(.terminal, dec: dec, sessionId: t.sessionId),
                  terminalSession === t else { return }
            let cols = (dec.payload["cols"] as? Int) ?? Int((dec.payload["cols"] as? Double) ?? 100)
            let rows = (dec.payload["rows"] as? Int) ?? Int((dec.payload["rows"] as? Double) ?? 30)
            let viewerId = dec.payload["viewerId"] as? String
            let claim = (dec.payload["claim"] as? Bool) ?? true
            let update = terminalLeader.onResize(senderId: dec.senderId, viewerId: viewerId, cols: cols, rows: rows, claim: claim)
            emitTerminalGridUpdate(update, session: t)
        case "term_focus":
            guard config.allowInteractiveControl, event == "term",
                  let t = terminalSession,
                  t.mode == "rw",
                  (dec.payload["sessionId"] as? String) == t.sessionId,
                  await inputApproved(.terminal, dec: dec, sessionId: t.sessionId),
                  terminalSession === t else { return }
            let viewerId = dec.payload["viewerId"] as? String
            let focused = (dec.payload["focused"] as? Bool) ?? false
            let update = terminalLeader.onFocus(senderId: dec.senderId, viewerId: viewerId, focused: focused)
            emitTerminalGridUpdate(update, session: t)
        case "screen_input":
            guard config.allowInteractiveControl, event == "screen",
                  let s = screenSession,
                  s.mode == "rw",
                  (dec.payload["sessionId"] as? String) == s.sessionId,
                  await inputApproved(.screen, dec: dec, sessionId: s.sessionId),
                  screenSession === s else { return }
            NativeScreenShareSession.dispatchInput(dec.payload)
        default:
            break
        }
    }

    // MARK: - Terminal & Screen Lifecycle

    private func permitsControl(_ dec: DecryptedEnvelope) async -> Bool {
        guard shouldRun, state.isOnline else { return false }
        if dec.senderFingerprint == config.ownerFingerprint { return true }
        guard let grantID = dec.payload["grantId"] as? String, grantID.count == 22,
              let signedAt = dec.payload["ts"] as? Double,
              var url = URLComponents(string: "\(config.origin)/api/rooms/\(config.id)/device-access") else { return false }
        url.queryItems = [URLQueryItem(name: "subject", value: dec.senderId)]
        guard let endpoint = url.url else { return false }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 3)
        authorize(&request)
        do {
            let (data, response) = try await urlSession.data(for: request)
            let now = Date().timeIntervalSince1970 * 1000
            guard shouldRun, state.isOnline, !Task.isCancelled, abs(now - signedAt) <= 120000,
                  (response as? HTTPURLResponse)?.statusCode == 200 else { return false }
            let policy = try JSONDecoder().decode(DeviceAccessSnapshot.self, from: data)
            return policy.permits(room: config.id, ownerFingerprint: config.ownerFingerprint,
                                  subject: dec.senderId, grantID: grantID, signedAt: signedAt, now: now)
        } catch { return false }
    }

    private enum SessionKind { case terminal, screen }

    /// Approval for input is per sender key: a device that attaches to a session
    /// started by someone else is asked about before its first input is accepted.
    private func inputApproved(_ kind: SessionKind, dec: DecryptedEnvelope, sessionId: String) async -> Bool {
        let sender = dec.senderId
        let auto = config.autoApproveRemoteControl
        let decision = kind == .terminal
            ? terminalApprovals.decide(sender: sender, autoApprove: auto)
            : screenApprovals.decide(sender: sender, autoApprove: auto)
        switch decision {
        case .allow: return true
        case .deny, .pending: return false
        case .ask: break
        }
        if kind == .terminal { terminalApprovals.beginAsking(sender) } else { screenApprovals.beginAsking(sender) }
        let what = kind == .terminal ? "type into the shared terminal" : "control the shared screen"
        let allowed = confirmLocalApproval(
            title: kind == .terminal ? "Allow terminal input?" : "Allow screen control?",
            detail: "Room '\(config.label)' device \(CollarCrypto.formatFingerprint(dec.senderFingerprint)) wants to \(what) on this Mac."
        )
        // The session may have ended or been replaced while the prompt was open.
        let current = kind == .terminal ? terminalSession?.sessionId : screenSession?.sessionId
        guard current == sessionId else { return false }
        if kind == .terminal {
            terminalApprovals.record(sender, approved: allowed)
        } else {
            screenApprovals.record(sender, approved: allowed)
        }
        // The prompt may have stayed open for a while: check the grant again.
        guard allowed else { return false }
        return await permitsControl(dec)
    }

    private func confirmLocalApproval(title: String, detail: String) -> Bool {
        if config.autoApproveRemoteControl { return true }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Deny")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func startTerminalIfApproved(_ dec: DecryptedEnvelope) async {
        guard terminalSession == nil else { return }
        let mode = config.allowInteractiveControl ? "rw" : "ro"
        let approved = confirmLocalApproval(
            title: "Allow remote terminal?",
            detail: "Room '\(config.label)' device \(CollarCrypto.formatFingerprint(dec.senderFingerprint)) requested a \(mode == "rw" ? "interactive" : "read-only") terminal on this Mac."
        )
        guard approved, await permitsControl(dec), config.allowTerminal, terminalSession == nil,
              mode == (config.allowInteractiveControl ? "rw" : "ro") else { return }

        let title = "\(config.hostName) — \(URL(fileURLWithPath: config.shellPath).lastPathComponent)"
        let sessionId = CollarCrypto.randomBase64URL(byteCount: 8)
        let session = NativeTerminalSession(
            sessionId: sessionId,
            mode: mode,
            title: title,
            onOutput: { [weak self] data in
                Task { @MainActor in
                    guard let self, let cur = self.terminalSession, cur.sessionId == sessionId else { return }
                    self.enqueueTermSend { [weak self] in
                        guard let self, let active = self.terminalSession, active.sessionId == sessionId else { return }
                        guard self.liveViewers["term"] != 0 else { return }
                        self.termSeq += 1
                        await self.sendTermFrame([
                            "kind": "term_out",
                            "sessionId": sessionId,
                            "seq": self.termSeq
                        ], binary: data)
                    }
                }
            },
            onOSCEvent: { [weak self] ev in
                Task { @MainActor in
                    self?.handleTerminalOSCEvent(ev, sessionId: sessionId)
                }
            },
            onExit: { [weak self] code in
                Task { @MainActor in
                    guard let self else { return }
                    let sid = self.terminalSession?.sessionId ?? ""
                    self.terminalSession = nil
                    self.terminalLeader = TerminalLeaderTracker()
                    self.terminalAlertTracker = TerminalOSCAlertTracker()
                    self.termSeq = 0
                    self.lastTermSendTask = nil
                    self.terminalApprovals = SessionApprovals()
                    self.terminalActive = false
                    if !sid.isEmpty {
                        await self.sendTermFrame(["kind": "term_end", "sessionId": sid, "exitCode": Int(code)])
                    }
                    await self.sendStatus("\(self.config.hostName) ended the shared terminal")
                    await self.sendHostState()
                }
            }
        )

        do {
            terminalLeader = TerminalLeaderTracker(initialCols: 100, initialRows: 30)
            terminalSyncLimiter = TerminalSyncRateLimiter()
            terminalAlertTracker = TerminalOSCAlertTracker()
            termSeq = 0
            lastTermSendTask = nil
            session.setActive((liveViewers["term"] ?? 1) > 0)
            session.setHasActiveLeader(false)
            try session.start(shellPath: config.shellPath)
            terminalSession = session
            terminalApprovals = SessionApprovals()
            terminalApprovals.record(dec.senderId, approved: true)
            terminalActive = true
            lastEventDescription = "Terminal live (\(mode.uppercased()))"
            await sendStatus("\(config.hostName) started a shared terminal (\(mode == "rw" ? "interactive" : "read-only"))")
            await sendTermFrame([
                "kind": "term_start",
                "sessionId": session.sessionId,
                "mode": mode,
                "cols": terminalLeader.cols,
                "rows": terminalLeader.rows,
                "leader": NSNull(),
                "title": title
            ])
            await sendHostState()
        } catch {
            lastEventDescription = "Terminal failed: \(error.localizedDescription)"
        }
    }

    private func stopTerminal() {
        guard let t = terminalSession else { return }
        t.stop()
        terminalSession = nil
        terminalLeader = TerminalLeaderTracker()
        terminalAlertTracker = TerminalOSCAlertTracker()
        termSeq = 0
        lastTermSendTask = nil
        terminalApprovals = SessionApprovals()
        terminalActive = false
    }

    private func startScreenIfApproved(_ dec: DecryptedEnvelope) async {
        guard screenSession == nil else { return }
        let mode = config.allowInteractiveControl ? "rw" : "ro"
        let approved = confirmLocalApproval(
            title: "Allow remote screen share?",
            detail: "Room '\(config.label)' device \(CollarCrypto.formatFingerprint(dec.senderFingerprint)) requested \(mode == "rw" ? "interactive screen control" : "read-only screen viewing") on this Mac."
        )
        guard approved, await permitsControl(dec), config.allowScreen, screenSession == nil,
              mode == (config.allowInteractiveControl ? "rw" : "ro") else { return }

        let title = "\(config.hostName) — Screen"
        let session = NativeScreenShareSession(
            mode: mode,
            title: title,
            fps: config.screenFPS,
            maxWidth: config.screenMaxWidth,
            onFrame: { [weak self] jpeg in
                Task { @MainActor in
                    guard let self, let sid = self.screenSession?.sessionId else { return }
                    await self.sendScreenFrame(["kind": "screen_frame", "sessionId": sid, "mime": "image/jpeg"], binary: jpeg)
                }
            },
            onVideo: { [weak self] chunk, seq in
                Task { @MainActor in
                    await self?.sendScreenVideo(chunk, seq: seq)
                }
            },
            onError: { [weak self] msg in
                Task { @MainActor in
                    guard let self, let sid = self.screenSession?.sessionId else { return }
                    self.lastEventDescription = msg
                    await self.sendScreenFrame([
                        "kind": "screen_error",
                        "sessionId": sid,
                        "error": msg
                    ])
                }
            },
            onEnd: { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    let sid = self.screenSession?.sessionId ?? ""
                    self.screenSession = nil
                    self.screenApprovals = SessionApprovals()
                    self.screenActive = false
                    if !sid.isEmpty {
                        await self.sendScreenFrame(["kind": "screen_end", "sessionId": sid])
                    }
                    await self.sendStatus("\(self.config.hostName) stopped screen sharing")
                    await self.sendHostState()
                }
            }
        )

        screenSession = session
        screenJpegOnly = false
        screenApprovals = SessionApprovals()
        screenApprovals.record(dec.senderId, approved: true)
        screenActive = true
        lastEventDescription = "Screen share live (\(mode.uppercased()))"
        await sendStatus("\(config.hostName) started screen sharing (\(mode == "rw" ? "interactive" : "read-only"))")
        await sendScreenFrame([
            "kind": "screen_start",
            "sessionId": session.sessionId,
            "mode": mode,
            "title": title,
            "fps": config.screenFPS
        ])
        await sendHostState()
        // Start in JPEG until a viewer's screen_sync says it can decode H.264; capture only while watched.
        session.setActive(liveViewers["screen"] != 0)
        session.start()
    }

    private func stopScreen() {
        guard let s = screenSession else { return }
        s.stop()
        screenSession = nil
        screenApprovals = SessionApprovals()
        screenActive = false
    }
}


