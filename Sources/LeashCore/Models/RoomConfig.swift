import Foundation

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

public final class LeashConfigStore {
    public let fileURL: URL

    public init(directory: URL? = nil) {
        let base = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Leash", isDirectory: true)
        self.fileURL = base.appendingPathComponent("config.json")
    }

    public func load() -> LeashStoreData {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(LeashStoreData.self, from: data) else {
            return LeashStoreData()
        }
        return decoded
    }

    public func save(_ store: LeashStoreData) {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(store) {
            try? data.write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        }
    }
}
