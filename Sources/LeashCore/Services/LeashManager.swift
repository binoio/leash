import AppKit
import Combine
import Foundation

@MainActor
public final class LeashManager: ObservableObject {
    @Published public var presentationMode: AppPresentationMode = .dockAndMenuBar
    @Published public var hasCompletedOnboarding = false
    @Published public var keepAwakeWhenJoined = false
    @Published public private(set) var isKeepingMacAwake: Bool = false
    @Published public var rooms: [JoinedRoomConfig] = []
    @Published public private(set) var loadError: Error?
    @Published public private(set) var saveError: String?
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
    // An invite is single-use. A local save retry must use the identity already admitted.
    private var redeemedJoin: (link: ParsedRoomLink, identity: CollarIdentity)?
    private let sleepAssertion = SleepAssertionManager()
    private var connectionCancellables: [String: AnyCancellable] = [:]
    public var onPresentationModeChanged: ((AppPresentationMode) -> Void)?

    public init(store: LeashConfigStore = LeashConfigStore()) {
        self.store = store
        loadConfiguration()
    }

    public func retryLoad() {
        guard loadError != nil else { return }
        loadConfiguration()
        if loadError == nil { onPresentationModeChanged?(presentationMode) }
    }

    private func loadConfiguration() {
        let loaded: LeashStoreData
        do {
            loaded = try store.load()
            loadError = nil
        } catch {
            loadError = error
            return
        }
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
        loadError == nil && !hasCompletedOnboarding && (!permissions.screenRecordingGranted || !permissions.accessibilityGranted)
    }

    public func completeOnboarding() {
        persist { $0.hasCompletedOnboarding = true }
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
        if persist({ $0.presentationMode = mode }) {
            onPresentationModeChanged?(mode)
        }
    }

    public func setKeepAwakeWhenJoined(_ enabled: Bool) {
        if persist({ $0.keepAwakeWhenJoined = enabled }) {
            updateSleepAssertion()
        }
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
        if let loadError { throw loadError }
        let parsed = try ParsedRoomLink.parse(rawURL)
        // Keep this Mac's key for a room it already joined; a new room gets a new key.
        // v2 rooms (43-character owner kid) need a post-quantum hybrid key (macOS 26+).
        let v2 = PQ.isKid(parsed.ownerFingerprint)
        if v2, !PQ.isSupported { throw CollarCryptoError.invalidRoomURL(PQ.unsupportedMessage) }
        let identity: CollarIdentity
        if let redeemedJoin, redeemedJoin.link == parsed {
            identity = redeemedJoin.identity
        } else {
            let existing = rooms.first(where: { $0.id == parsed.roomId })?.identity
            identity = try existing.flatMap { v2 && !$0.isV2 ? nil : $0 } ?? (v2 ? CollarIdentity.generateV2() : CollarIdentity.generate())
            if let token = parsed.inviteToken {
                try await Self.redeemInvite(origin: parsed.origin, roomId: parsed.roomId, identity: identity, token: token)
                redeemedJoin = (parsed, identity)
            }
        }
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanHost = hostName.trimmingCharacters(in: .whitespacesAndNewlines)

        var next = configuration
        if let idx = rooms.firstIndex(where: { $0.id == parsed.roomId }) {
            next.rooms[idx].identity = identity
            next.rooms[idx].origin = parsed.origin
            next.rooms[idx].roomSecret = parsed.roomSecret
            next.rooms[idx].ownerFingerprint = parsed.ownerFingerprint
            next.rooms[idx].label = cleanLabel.isEmpty ? next.rooms[idx].label : cleanLabel
            next.rooms[idx].hostName = cleanHost.isEmpty ? next.rooms[idx].hostName : cleanHost
            next.rooms[idx].allowTerminal = allowTerminal
            next.rooms[idx].allowScreen = allowScreen
            next.rooms[idx].allowInteractiveControl = allowInteractiveControl
            next.rooms[idx].autoApproveRemoteControl = autoApproveRemoteControl
            next.rooms[idx].autoJoin = autoJoin
            next.rooms[idx].notifyTerminalAlerts = notifyTerminalAlerts
            try commit(next)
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
            next.rooms.insert(room, at: 0)
            try commit(next)
            let conn = RoomConnection(config: room)
            registerConnection(conn, for: room.id)
            conn.connect()
        }
        redeemedJoin = nil
        updateSleepAssertion()
    }

    public func updateRoom(_ updated: JoinedRoomConfig) {
        guard let idx = rooms.firstIndex(where: { $0.id == updated.id }) else { return }
        if persist({ $0.rooms[idx] = updated }) {
            connections[updated.id]?.updateConfig(updated)
        }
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
        guard let connection = removeRoom(roomId) else { return }
        Task { await connection.leaveRoom() }
    }

    private func removeRoom(_ roomId: String) -> RoomConnection? {
        guard persist({ $0.rooms.removeAll { $0.id == roomId } }) else { return nil }
        connectionCancellables.removeValue(forKey: roomId)
        let connection = connections.removeValue(forKey: roomId)
        updateSleepAssertion()
        return connection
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
            self.removeRoom(roomId)?.disconnect()
            self.fadingRoomIDs.remove(roomId)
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

    private var configuration: LeashStoreData {
        LeashStoreData(
            presentationMode: presentationMode,
            hasCompletedOnboarding: hasCompletedOnboarding,
            keepAwakeWhenJoined: keepAwakeWhenJoined,
            rooms: rooms
        )
    }

    private func commit(_ next: LeashStoreData) throws {
        try store.save(next)
        saveError = nil
        if presentationMode != next.presentationMode { presentationMode = next.presentationMode }
        if hasCompletedOnboarding != next.hasCompletedOnboarding { hasCompletedOnboarding = next.hasCompletedOnboarding }
        if keepAwakeWhenJoined != next.keepAwakeWhenJoined { keepAwakeWhenJoined = next.keepAwakeWhenJoined }
        if rooms != next.rooms { rooms = next.rooms }
    }

    @discardableResult
    private func persist(_ change: (inout LeashStoreData) -> Void) -> Bool {
        // Never replace a configuration we couldn't load with the initial empty state.
        guard loadError == nil else { return false }
        var next = configuration
        change(&next)
        do {
            try commit(next)
            return true
        } catch {
            saveError = "Changes weren’t saved. " + error.localizedDescription
            return false
        }
    }
}
