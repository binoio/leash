import AppKit
import Combine
import Foundation

@MainActor
public final class LeashManager: ObservableObject {
    @Published public var presentationMode: AppPresentationMode
    @Published public var hasCompletedOnboarding: Bool
    @Published public var keepAwakeWhenJoined: Bool
    @Published public private(set) var isKeepingMacAwake: Bool = false
    @Published public var rooms: [JoinedRoomConfig]
    @Published public private(set) var connections: [String: RoomConnection] = [:]
    @Published public var showingJoinRoomSheet: Bool = false
    /// A room opened from a leash:// link, waiting for the person to review it.
    @Published public var pendingJoinLink: LeashJoinLink?
    @Published public var linkErrorMessage: String?
    /// Rooms the owner closed: their cards fade out, then they are removed.
    @Published public private(set) var fadingRoomIDs: Set<String> = []
    public static let closedRoomFadeSeconds: Double = 3

    public let permissions = PermissionsManager()
    public let loginItem = LoginItemManager()
    private let store: LeashConfigStore
    private let sleepAssertion = SleepAssertionManager()
    private var connectionCancellables: [String: AnyCancellable] = [:]
    public var onPresentationModeChanged: ((AppPresentationMode) -> Void)?

    public init(store: LeashConfigStore = LeashConfigStore()) {
        self.store = store
        let loaded = store.load()
        self.presentationMode = loaded.presentationMode
        self.hasCompletedOnboarding = loaded.hasCompletedOnboarding
        self.keepAwakeWhenJoined = loaded.keepAwakeWhenJoined
        self.rooms = loaded.rooms

        for room in loaded.rooms {
            let conn = RoomConnection(config: room)
            registerConnection(conn, for: room.id)
            if room.autoJoin {
                conn.connect()
            } else {
                Task { await conn.refreshClosedState() }
            }
        }
        updateSleepAssertion()
    }

    public var shouldShowFirstLaunchPermissions: Bool {
        !hasCompletedOnboarding && (!permissions.screenRecordingGranted || !permissions.accessibilityGranted)
    }

    public func completeOnboarding() {
        hasCompletedOnboarding = true
        persist()
    }

    public static var defaultHostName: String {
        let host = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        return "Leash (\(host))"
    }

    public var onlineRoomCount: Int {
        connections.values.filter { $0.state.isOnline }.count
    }

    public var activeSessionCount: Int {
        connections.values.filter { $0.terminalActive || $0.screenActive }.count
    }

    public func setPresentationMode(_ mode: AppPresentationMode) {
        presentationMode = mode
        persist()
        onPresentationModeChanged?(mode)
    }

    public func setKeepAwakeWhenJoined(_ enabled: Bool) {
        keepAwakeWhenJoined = enabled
        persist()
        updateSleepAssertion()
    }

    /// Handles leash://join?room=<guest link>. Never joins by itself: it opens the
    /// Join sheet pre-filled with every capability off.
    public func handleIncomingURL(_ url: URL) {
        do {
            pendingJoinLink = try LeashJoinLink.parse(url)
            linkErrorMessage = nil
        } catch {
            pendingJoinLink = nil
            linkErrorMessage = error.localizedDescription
        }
        showingJoinRoomSheet = true
    }

    /// Redeems a single-use invite so this Mac's key becomes a member of an invite-only room.
    static func redeemInvite(origin: String, roomId: String, identity: CollarIdentity, token: String) async throws {
        guard let url = URL(string: "\(origin)/api/rooms/\(roomId)/invites/redeem") else {
            throw CollarCryptoError.invalidRoomURL("Invalid relay address.")
        }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: try identity.redeemBody(roomId: roomId, inviteToken: token))
        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...201).contains(status) else {
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw CollarCryptoError.invalidRoomURL(message ?? "The relay did not accept this invite (HTTP \(status)). Ask the room owner for a new one.")
        }
    }

    /// Reconnects a room this Mac already joined, redeeming the link's invite first
    /// (for example after the owner removed this Mac and invited it again).
    public func rejoin(link: LeashJoinLink) async throws {
        guard let existing = rooms.first(where: { $0.id == link.room.roomId }) else { return }
        if let token = link.room.inviteToken {
            try await Self.redeemInvite(origin: existing.origin, roomId: existing.id, identity: existing.identity, token: token)
        }
        connections[existing.id]?.disconnect()
        connections[existing.id]?.connect()
    }

    public func isJoined(roomId: String) -> Bool {
        rooms.contains { $0.id == roomId }
    }

    public func joinRoom(
        rawURL: String,
        label: String,
        hostName: String,
        allowTerminal: Bool,
        allowScreen: Bool,
        allowInteractiveControl: Bool,
        autoApproveRemoteControl: Bool,
        autoJoin: Bool = false,
        notifyTerminalAlerts: Bool = false
    ) async throws {
        let parsed = try ParsedRoomLink.parse(rawURL)
        // Keep this Mac's key for a room it already joined; a new room gets a new key.
        // v2 rooms (43-character owner kid) need a post-quantum hybrid key (macOS 26+).
        let v2 = PQ.isKid(parsed.ownerFingerprint)
        if v2, !PQ.isSupported { throw CollarCryptoError.invalidRoomURL(PQ.unsupportedMessage) }
        let existing = rooms.first(where: { $0.id == parsed.roomId })?.identity
        let identity = try existing.flatMap { v2 && !$0.isV2 ? nil : $0 } ?? (v2 ? CollarIdentity.generateV2() : CollarIdentity.generate())
        if let token = parsed.inviteToken {
            try await Self.redeemInvite(origin: parsed.origin, roomId: parsed.roomId, identity: identity, token: token)
        }
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanHost = hostName.trimmingCharacters(in: .whitespacesAndNewlines)

        if let idx = rooms.firstIndex(where: { $0.id == parsed.roomId }) {
            rooms[idx].origin = parsed.origin
            rooms[idx].roomSecret = parsed.roomSecret
            rooms[idx].ownerFingerprint = parsed.ownerFingerprint
            rooms[idx].label = cleanLabel.isEmpty ? rooms[idx].label : cleanLabel
            rooms[idx].hostName = cleanHost.isEmpty ? rooms[idx].hostName : cleanHost
            rooms[idx].allowTerminal = allowTerminal
            rooms[idx].allowScreen = allowScreen
            rooms[idx].allowInteractiveControl = allowInteractiveControl
            rooms[idx].autoApproveRemoteControl = autoApproveRemoteControl
            rooms[idx].autoJoin = autoJoin
            rooms[idx].notifyTerminalAlerts = notifyTerminalAlerts
            connections[parsed.roomId]?.updateConfig(rooms[idx])
            connections[parsed.roomId]?.connect()
        } else {
            let room = JoinedRoomConfig(
                id: parsed.roomId,
                origin: parsed.origin,
                roomSecret: parsed.roomSecret,
                ownerFingerprint: parsed.ownerFingerprint,
                label: cleanLabel.isEmpty ? (parsed.suggestedName ?? "Room \(parsed.roomId.prefix(8))") : cleanLabel,
                hostName: cleanHost.isEmpty ? Self.defaultHostName : cleanHost,
                identity: identity,
                allowTerminal: allowTerminal,
                allowScreen: allowScreen,
                allowInteractiveControl: allowInteractiveControl,
                autoApproveRemoteControl: autoApproveRemoteControl,
                autoJoin: autoJoin,
                notifyTerminalAlerts: notifyTerminalAlerts
            )
            rooms.insert(room, at: 0)
            let conn = RoomConnection(config: room)
            registerConnection(conn, for: room.id)
            conn.connect()
        }
        persist()
        updateSleepAssertion()
    }

    public func updateRoom(_ updated: JoinedRoomConfig) {
        guard let idx = rooms.firstIndex(where: { $0.id == updated.id }) else { return }
        rooms[idx] = updated
        connections[updated.id]?.updateConfig(updated)
        persist()
    }

    public func connect(roomId: String) {
        connections[roomId]?.connect()
    }

    public func disconnect(roomId: String) {
        connections[roomId]?.disconnect()
    }

    public func stopSessions(roomId: String) {
        connections[roomId]?.stopAllSessions()
    }

    public func leaveAndRemove(roomId: String) {
        Task {
            if let conn = connections[roomId] {
                await conn.leaveRoom()
                connections.removeValue(forKey: roomId)
                connectionCancellables.removeValue(forKey: roomId)
            }
            rooms.removeAll { $0.id == roomId }
            store.deleteSecrets(roomId: roomId)
            persist()
            updateSleepAssertion()
        }
    }

    public func shutdownAll() {
        for conn in connections.values {
            conn.disconnect()
        }
        sleepAssertion.release()
        isKeepingMacAwake = false
    }

    private func registerConnection(_ conn: RoomConnection, for roomId: String) {
        connections[roomId] = conn
        connectionCancellables[roomId] = conn.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] state in
                self?.updateSleepAssertion()
                if state == .roomClosed { self?.fadeOutClosedRoom(roomId) }
            }
    }

    func fadeOutClosedRoom(_ roomId: String) {
        guard !fadingRoomIDs.contains(roomId) else { return }
        fadingRoomIDs.insert(roomId)
        Task { [weak self] in
            // Leave the red "Room Closed" card up briefly, then fade, then remove.
            try? await Task.sleep(nanoseconds: UInt64((Self.closedRoomFadeSeconds + 0.5) * 1_000_000_000))
            guard let self, self.fadingRoomIDs.contains(roomId) else { return }
            self.connections[roomId]?.disconnect()
            self.connections.removeValue(forKey: roomId)
            self.connectionCancellables.removeValue(forKey: roomId)
            self.rooms.removeAll { $0.id == roomId }
            self.store.deleteSecrets(roomId: roomId)
            self.fadingRoomIDs.remove(roomId)
            self.persist()
            self.updateSleepAssertion()
        }
    }

    private func updateSleepAssertion() {
        let hasActiveJoinedRoom = connections.values.contains {
            $0.state.isOnline || $0.state == .connecting
        }
        let shouldKeepAwake = keepAwakeWhenJoined && hasActiveJoinedRoom
        sleepAssertion.setActive(shouldKeepAwake)
        if isKeepingMacAwake != sleepAssertion.isActive {
            isKeepingMacAwake = sleepAssertion.isActive
        }
    }

    private func persist() {
        store.save(
            LeashStoreData(
                presentationMode: presentationMode,
                hasCompletedOnboarding: hasCompletedOnboarding,
                keepAwakeWhenJoined: keepAwakeWhenJoined,
                rooms: rooms
            )
        )
    }
}
