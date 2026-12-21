import Foundation
import Security

public enum AppPresentationMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case dockOnly
    case dockAndMenuBar
    case menuBarOnly

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .dockOnly: return "Dock Only"
        case .dockAndMenuBar: return "Dock & Menu Bar"
        case .menuBarOnly: return "Menu Bar Only"
        }
    }

    public var showsDockIcon: Bool {
        self == .dockOnly || self == .dockAndMenuBar
    }

    public var showsMenuBarIcon: Bool {
        self == .dockAndMenuBar || self == .menuBarOnly
    }
}

public struct JoinedRoomConfig: Codable, Identifiable, Equatable, Sendable {
    public let id: String               // Collar roomId
    public var origin: String           // e.g. https://collar.example.com
    public var roomSecret: String
    public var ownerFingerprint: String
    public var label: String
    public var hostName: String
    public var identity: CollarIdentity
    public var allowTerminal: Bool
    public var allowScreen: Bool
    public var allowInteractiveControl: Bool   // true => --rw, false => --ro
    public var autoApproveRemoteControl: Bool  // true => start immediately for [owner], false => prompt locally
    public var autoJoin: Bool                  // connect automatically when Leash launches
    public var notifyTerminalAlerts: Bool      // opt-in Web Push for OSC 7501/9/777 terminal alerts
    public var shellPath: String
    public var screenFPS: Int
    public var screenMaxWidth: Int
    // Only present on disk when a change of secrets required a new Keychain account.
    fileprivate var secretVersion: UUID?

    public init(
        id: String,
        origin: String,
        roomSecret: String,
        ownerFingerprint: String,
        label: String,
        hostName: String,
        identity: CollarIdentity = .generate(),
        allowTerminal: Bool = true,
        allowScreen: Bool = true,
        allowInteractiveControl: Bool = true,
        autoApproveRemoteControl: Bool = true,
        autoJoin: Bool = false,
        notifyTerminalAlerts: Bool = false,
        shellPath: String = "/bin/zsh",
        screenFPS: Int = 5,
        screenMaxWidth: Int = 1280
    ) {
        self.id = id
        self.origin = origin
        self.roomSecret = roomSecret
        self.ownerFingerprint = ownerFingerprint
        self.label = label
        self.hostName = hostName
        self.identity = identity
        self.allowTerminal = allowTerminal
        self.allowScreen = allowScreen
        self.allowInteractiveControl = allowInteractiveControl
        self.autoApproveRemoteControl = autoApproveRemoteControl
        self.autoJoin = autoJoin
        self.notifyTerminalAlerts = notifyTerminalAlerts
        self.shellPath = shellPath
        self.screenFPS = screenFPS
        self.screenMaxWidth = screenMaxWidth
    }

    private enum CodingKeys: String, CodingKey {
        case id, origin, roomSecret, ownerFingerprint, label, hostName, identity
        case allowTerminal, allowScreen, allowInteractiveControl, autoApproveRemoteControl
        case autoJoin, notifyTerminalAlerts, shellPath, screenFPS, screenMaxWidth, secretVersion
    }

    private enum IdentityKeys: String, CodingKey {
        case pubKey, privSeed, fingerprint, pqSeed, pqPub, kid
    }

    // 1.0.0 stored an implicit `autoConnect: true` on every room; it is intentionally
    // ignored so auto-join is opt-in per room from 1.1.0 on.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.origin = try c.decode(String.self, forKey: .origin)
        self.roomSecret = try c.decodeIfPresent(String.self, forKey: .roomSecret) ?? ""
        self.secretVersion = try c.decodeIfPresent(UUID.self, forKey: .secretVersion)
        self.ownerFingerprint = try c.decode(String.self, forKey: .ownerFingerprint)
        self.label = try c.decode(String.self, forKey: .label)
        self.hostName = try c.decode(String.self, forKey: .hostName)
        let keys = try c.nestedContainer(keyedBy: IdentityKeys.self, forKey: .identity)
        self.identity = CollarIdentity(
            pubKey: try keys.decode(String.self, forKey: .pubKey),
            privSeed: try keys.decodeIfPresent(String.self, forKey: .privSeed) ?? "",
            fingerprint: try keys.decode(String.self, forKey: .fingerprint),
            pqSeed: try keys.decodeIfPresent(String.self, forKey: .pqSeed),
            pqPub: try keys.decodeIfPresent(String.self, forKey: .pqPub),
            kid: try keys.decodeIfPresent(String.self, forKey: .kid)
        )
        self.allowTerminal = try c.decodeIfPresent(Bool.self, forKey: .allowTerminal) ?? true
        self.allowScreen = try c.decodeIfPresent(Bool.self, forKey: .allowScreen) ?? true
        self.allowInteractiveControl = try c.decodeIfPresent(Bool.self, forKey: .allowInteractiveControl) ?? true
        self.autoApproveRemoteControl = try c.decodeIfPresent(Bool.self, forKey: .autoApproveRemoteControl) ?? true
        self.autoJoin = try c.decodeIfPresent(Bool.self, forKey: .autoJoin) ?? false
        self.notifyTerminalAlerts = try c.decodeIfPresent(Bool.self, forKey: .notifyTerminalAlerts) ?? false
        self.shellPath = try c.decodeIfPresent(String.self, forKey: .shellPath) ?? "/bin/zsh"
        self.screenFPS = try c.decodeIfPresent(Int.self, forKey: .screenFPS) ?? 5
        self.screenMaxWidth = try c.decodeIfPresent(Int.self, forKey: .screenMaxWidth) ?? 1280
    }

    public var canonicalURL: String {
        "\(origin)/r/\(id)#\(roomSecret).\(ownerFingerprint)"
    }
}

public struct LeashStoreData: Codable, Equatable, Sendable {
    public var presentationMode: AppPresentationMode
    public var hasCompletedOnboarding: Bool
    public var keepAwakeWhenJoined: Bool
    public var rooms: [JoinedRoomConfig]

    public init(
        presentationMode: AppPresentationMode = .dockAndMenuBar,
        hasCompletedOnboarding: Bool = false,
        keepAwakeWhenJoined: Bool = false,
        rooms: [JoinedRoomConfig] = []
    ) {
        self.presentationMode = presentationMode
        self.hasCompletedOnboarding = hasCompletedOnboarding
        self.keepAwakeWhenJoined = keepAwakeWhenJoined
        self.rooms = rooms
    }

    private enum CodingKeys: String, CodingKey {
        case presentationMode, hasCompletedOnboarding, keepAwakeWhenJoined, rooms
    }

    public func encode(to encoder: Encoder) throws {
        try ConfigMetadata(self).encode(to: encoder)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.presentationMode = try c.decodeIfPresent(AppPresentationMode.self, forKey: .presentationMode) ?? .dockAndMenuBar
        self.hasCompletedOnboarding = try c.decodeIfPresent(Bool.self, forKey: .hasCompletedOnboarding) ?? false
        self.keepAwakeWhenJoined = try c.decodeIfPresent(Bool.self, forKey: .keepAwakeWhenJoined) ?? false
        self.rooms = try c.decodeIfPresent([JoinedRoomConfig].self, forKey: .rooms) ?? []
    }
}

/// The file encoder only receives this projection. Inline secrets are accepted
/// when decoding legacy files, but have no representation in the new format.
private struct ConfigMetadata: Encodable {
    let presentationMode: AppPresentationMode
    let hasCompletedOnboarding: Bool
    let keepAwakeWhenJoined: Bool
    var rooms: [Room]

    struct PublicIdentity: Encodable {
        let pubKey: String
        let fingerprint: String
        let pqPub: String?
        let kid: String?
    }

    struct Room: Encodable {
        let id: String
        let origin: String
        let ownerFingerprint: String
        let label: String
        let hostName: String
        let identity: PublicIdentity
        let allowTerminal: Bool
        let allowScreen: Bool
        let allowInteractiveControl: Bool
        let autoApproveRemoteControl: Bool
        let autoJoin: Bool
        let notifyTerminalAlerts: Bool
        let shellPath: String
        let screenFPS: Int
        let screenMaxWidth: Int
        var secretVersion: UUID?
    }

    init(_ store: LeashStoreData) {
        presentationMode = store.presentationMode
        hasCompletedOnboarding = store.hasCompletedOnboarding
        keepAwakeWhenJoined = store.keepAwakeWhenJoined
        rooms = store.rooms.map { room in
            let identity = room.identity
            return Room(
                id: room.id, origin: room.origin, ownerFingerprint: room.ownerFingerprint,
                label: room.label, hostName: room.hostName,
                identity: PublicIdentity(pubKey: identity.pubKey, fingerprint: identity.fingerprint,
                                         pqPub: identity.pqPub, kid: identity.kid),
                allowTerminal: room.allowTerminal, allowScreen: room.allowScreen,
                allowInteractiveControl: room.allowInteractiveControl,
                autoApproveRemoteControl: room.autoApproveRemoteControl,
                autoJoin: room.autoJoin, notifyTerminalAlerts: room.notifyTerminalAlerts,
                shellPath: room.shellPath, screenFPS: room.screenFPS, screenMaxWidth: room.screenMaxWidth,
                secretVersion: room.secretVersion
            )
        }
    }
}

public struct RoomSecretBundle: Codable, Equatable, Sendable {
    public let roomSecret: String
    public let privSeed: String
    public let pqSeed: String?

    public init(roomSecret: String, privSeed: String, pqSeed: String?) {
        self.roomSecret = roomSecret
        self.privSeed = privSeed
        self.pqSeed = pqSeed
    }
}

public protocol RoomSecretStore: Sendable {
    func load(roomId: String) -> RoomSecretBundle?
    @discardableResult func save(_ bundle: RoomSecretBundle, for roomId: String) -> Bool
    func delete(roomId: String)
}

/// Stores per-room secrets (`roomSecret`, Ed25519 `privSeed`, ML-DSA `pqSeed`) in the macOS
/// login Keychain instead of plaintext JSON on disk.
public final class KeychainRoomSecretStore: RoomSecretStore, @unchecked Sendable {
    private let service: String

    public init(service: String = "io.binoio.Leash.room-secrets") {
        self.service = service
    }

    public func load(roomId: String) -> RoomSecretBundle? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: roomId,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(RoomSecretBundle.self, from: data)
    }

    @discardableResult
    public func save(_ bundle: RoomSecretBundle, for roomId: String) -> Bool {
        guard let data = try? JSONEncoder().encode(bundle) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: roomId,
        ]
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
        }
        return false
    }

    public func delete(roomId: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: roomId,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

public final class InMemoryRoomSecretStore: RoomSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: RoomSecretBundle] = [:]

    public init() {}

    public func load(roomId: String) -> RoomSecretBundle? {
        lock.withLock { items[roomId] }
    }

    @discardableResult
    public func save(_ bundle: RoomSecretBundle, for roomId: String) -> Bool {
        lock.withLock { items[roomId] = bundle }
        return true
    }

    public func delete(roomId: String) {
        lock.withLock { _ = items.removeValue(forKey: roomId) }
    }
}

public enum LeashConfigError: LocalizedError, Equatable {
    case keychainSaveFailed(roomId: String)
    case secretsUnavailable(roomId: String)
    case duplicateRoom
    case migrationFailed

    public var errorDescription: String? {
        switch self {
        case .keychainSaveFailed:
            return "Leash couldn’t save room keys to Keychain. Unlock your login keychain, allow Leash access and retry."
        case .secretsUnavailable:
            return "Leash couldn’t read all room keys. Unlock your login keychain, allow Leash access and retry."
        case .migrationFailed:
            return "Room keys are still in the original configuration file. Unlock your login keychain, allow Leash access and retry migration."
        case .duplicateRoom:
            return "The configuration contains duplicate room IDs. Remove the duplicate and retry."
        }
    }
}

private extension JoinedRoomConfig {
    func account(version: UUID?) -> String {
        version.map { "\(id):\($0.uuidString)" } ?? id
    }

    var account: String { account(version: secretVersion) }

    var secrets: RoomSecretBundle {
        RoomSecretBundle(roomSecret: roomSecret, privSeed: identity.privSeed, pqSeed: identity.pqSeed)
    }

    var hasInlineSecrets: Bool {
        !roomSecret.isEmpty || !identity.privSeed.isEmpty || identity.pqSeed?.isEmpty == false
    }

    func requireSecrets() throws {
        guard !roomSecret.isEmpty, !identity.privSeed.isEmpty,
              identity.pqPub == nil || identity.pqSeed?.isEmpty == false else {
            throw LeashConfigError.secretsUnavailable(roomId: id)
        }
    }
}

public final class LeashConfigStore {
    public let fileURL: URL
    private let secretStore: RoomSecretStore

    public init(directory: URL? = nil, secretStore: RoomSecretStore? = nil) {
        let base = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Leash", isDirectory: true)
        self.fileURL = base.appendingPathComponent("config.json")
        if let secretStore {
            self.secretStore = secretStore
        } else if directory == nil {
            self.secretStore = KeychainRoomSecretStore()
        } else {
            self.secretStore = InMemoryRoomSecretStore()
        }
    }

    private func readConfig() throws -> LeashStoreData {
        do {
            return try JSONDecoder().decode(LeashStoreData.self, from: Data(contentsOf: fileURL))
        } catch CocoaError.fileReadNoSuchFile {
            return LeashStoreData()
        }
    }

    public func load() throws -> LeashStoreData {
        var decoded = try readConfig()
        var needsMigration = false
        for i in decoded.rooms.indices {
            let room = decoded.rooms[i]
            // A failed save in older releases could leave newer inline secrets alongside
            // a stale Keychain entry. Keep the inline copy until the entire save commits.
            if room.hasInlineSecrets {
                needsMigration = true
            } else if let stored = secretStore.load(roomId: room.account) {
                decoded.rooms[i].roomSecret = stored.roomSecret
                decoded.rooms[i].identity = CollarIdentity(
                    pubKey: room.identity.pubKey,
                    privSeed: stored.privSeed,
                    fingerprint: room.identity.fingerprint,
                    pqSeed: stored.pqSeed,
                    pqPub: room.identity.pqPub,
                    kid: room.identity.kid
                )
            }
            try decoded.rooms[i].requireSecrets()
            decoded.rooms[i].secretVersion = nil
        }
        if needsMigration {
            do {
                try save(decoded)
            } catch LeashConfigError.keychainSaveFailed {
                throw LeashConfigError.migrationFailed
            }
        }
        return decoded
    }

    public func save(_ store: LeashStoreData) throws {
        let previous = try readConfig()
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // The atomic file replacement commits the set of Keychain accounts. Never
        // overwrite a different bundle referenced by the current file, even briefly.
        var metadata = ConfigMetadata(store)
        var staged = Set<String>()
        var retained = Set<String>()
        var ids = Set<String>()
        do {
            for i in store.rooms.indices {
                let room = store.rooms[i]
                guard ids.insert(room.id).inserted else { throw LeashConfigError.duplicateRoom }
                try room.requireSecrets()
                let old = previous.rooms.first { $0.id == room.id }
                let bundle = room.secrets
                let existing = secretStore.load(roomId: old?.account ?? room.id)
                if let old, !old.hasInlineSecrets, existing == nil {
                    throw LeashConfigError.secretsUnavailable(roomId: room.id)
                }
                let version = existing != nil && existing != bundle ? UUID() : old?.secretVersion
                metadata.rooms[i].secretVersion = version
                let account = room.account(version: version)
                guard secretStore.save(bundle, for: account) else {
                    throw LeashConfigError.keychainSaveFailed(roomId: room.id)
                }
                if existing != bundle { staged.insert(account) }
                retained.insert(account)
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(metadata)
            try writeConfig(data)
        } catch {
            for account in staged { secretStore.delete(roomId: account) }
            throw error
        }
        for room in previous.rooms where !retained.contains(room.account) {
            secretStore.delete(roomId: room.account)
        }
    }

    private func writeConfig(_ data: Data) throws {
        // Set permissions before the commit so a chmod failure also leaves the old file intact.
        let temporary = fileURL.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        guard rename(temporary.path, fileURL.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
