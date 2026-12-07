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
        case autoJoin, notifyTerminalAlerts, shellPath, screenFPS, screenMaxWidth
    }

    // 1.0.0 stored an implicit `autoConnect: true` on every room; it is intentionally
    // ignored so auto-join is opt-in per room from 1.1.0 on.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.origin = try c.decode(String.self, forKey: .origin)
        self.roomSecret = try c.decode(String.self, forKey: .roomSecret)
        self.ownerFingerprint = try c.decode(String.self, forKey: .ownerFingerprint)
        self.label = try c.decode(String.self, forKey: .label)
        self.hostName = try c.decode(String.self, forKey: .hostName)
        self.identity = try c.decode(CollarIdentity.self, forKey: .identity)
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

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.presentationMode = try c.decodeIfPresent(AppPresentationMode.self, forKey: .presentationMode) ?? .dockAndMenuBar
        self.hasCompletedOnboarding = try c.decodeIfPresent(Bool.self, forKey: .hasCompletedOnboarding) ?? false
        self.keepAwakeWhenJoined = try c.decodeIfPresent(Bool.self, forKey: .keepAwakeWhenJoined) ?? false
        self.rooms = try c.decodeIfPresent([JoinedRoomConfig].self, forKey: .rooms) ?? []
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

    public func deleteSecrets(roomId: String) {
        secretStore.delete(roomId: roomId)
    }

    public func load() -> LeashStoreData {
        guard let data = try? Data(contentsOf: fileURL),
              var decoded = try? JSONDecoder().decode(LeashStoreData.self, from: data) else {
            return LeashStoreData()
        }
        var migrated = false
        for i in decoded.rooms.indices {
            let room = decoded.rooms[i]
            let hasInlineSecrets = !room.roomSecret.isEmpty || !room.identity.privSeed.isEmpty || (room.identity.pqSeed?.isEmpty == false)
            if let stored = secretStore.load(roomId: room.id) {
                decoded.rooms[i].roomSecret = stored.roomSecret
                decoded.rooms[i].identity = CollarIdentity(
                    pubKey: room.identity.pubKey,
                    privSeed: stored.privSeed,
                    fingerprint: room.identity.fingerprint,
                    pqSeed: stored.pqSeed,
                    pqPub: room.identity.pqPub,
                    kid: room.identity.kid
                )
                if hasInlineSecrets { migrated = true }
            } else if hasInlineSecrets {
                let bundle = RoomSecretBundle(
                    roomSecret: room.roomSecret,
                    privSeed: room.identity.privSeed,
                    pqSeed: room.identity.pqSeed
                )
                if secretStore.save(bundle, for: room.id) {
                    migrated = true
                }
            }
        }
        if migrated {
            save(decoded)
        }
        return decoded
    }

    public func save(_ store: LeashStoreData) {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        var toWrite = store
        for i in toWrite.rooms.indices {
            let room = toWrite.rooms[i]
            let bundle = RoomSecretBundle(
                roomSecret: room.roomSecret,
                privSeed: room.identity.privSeed,
                pqSeed: room.identity.pqSeed
            )
            if secretStore.save(bundle, for: room.id) {
                toWrite.rooms[i].roomSecret = ""
                toWrite.rooms[i].identity = CollarIdentity(
                    pubKey: room.identity.pubKey,
                    privSeed: "",
                    fingerprint: room.identity.fingerprint,
                    pqSeed: nil,
                    pqPub: room.identity.pqPub,
                    kid: room.identity.kid
                )
            }
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(toWrite) {
            try? data.write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        }
    }
}
