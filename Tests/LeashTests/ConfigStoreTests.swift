import Foundation
import XCTest
@testable import LeashCore

/// Simulate a Keychain that stays unavailable for writes after a partial save.
/// Restoring overwritten entries with another save would also fail.
final class FailingSecretStore: RoomSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: RoomSecretBundle] = [:]
    private var remaining: Int?

    var snapshot: [String: RoomSecretBundle] { lock.withLock { items } }

    func allowWrites(_ count: Int?) {
        lock.withLock { remaining = count }
    }

    func load(roomId: String) -> RoomSecretBundle? {
        lock.withLock { items[roomId] }
    }

    func save(_ bundle: RoomSecretBundle, for roomId: String) -> Bool {
        lock.withLock {
            if let remaining {
                guard remaining > 0 else { return false }
                self.remaining = remaining - 1
            }
            items[roomId] = bundle
            return true
        }
    }

    func delete(roomId: String) {
        lock.withLock { _ = items.removeValue(forKey: roomId) }
    }
}

final class ConfigStoreTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let secrets = FailingSecretStore()
    private var store: LeashConfigStore { LeashConfigStore(directory: directory, secretStore: secrets) }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    private func room(_ id: String, version: String = "initial") -> JoinedRoomConfig {
        let name = "\(id)-\(version)"
        return JoinedRoomConfig(
            id: id, origin: "http://127.0.0.1:9", roomSecret: "room-key-\(name)",
            ownerFingerprint: "owner", label: name, hostName: "Mac",
            identity: CollarIdentity(
                pubKey: "public-\(name)", privSeed: "private-\(name)", fingerprint: "fp-\(name)",
                pqSeed: "pq-private-\(name)", pqPub: "pq-public-\(name)", kid: "kid-\(name)"
            )
        )
    }

    private func assertRedacted(_ data: Data, rooms: [JoinedRoomConfig]) {
        let json = String(decoding: data, as: UTF8.self)
        for field in ["roomSecret", "privSeed", "pqSeed"] {
            XCTAssertFalse(json.contains("\"\(field)\""))
        }
        for room in rooms {
            XCTAssertFalse(json.contains(room.roomSecret))
            XCTAssertFalse(json.contains(room.identity.privSeed))
            if let seed = room.identity.pqSeed { XCTAssertFalse(json.contains(seed)) }
        }
    }

    func testNewRoomFailureWritesNothing() throws {
        let config = LeashStoreData(rooms: [room("first")])
        assertRedacted(try JSONEncoder().encode(config), rooms: config.rooms)
        secrets.allowWrites(0)
        XCTAssertThrowsError(try store.save(config)) { error in
            XCTAssertEqual(error as? LeashConfigError, .keychainSaveFailed(roomId: "first"))
            XCTAssertTrue(error.localizedDescription.contains("Keychain"))
            XCTAssertTrue(error.localizedDescription.contains("retry"))
            XCTAssertFalse(error.localizedDescription.contains(config.rooms[0].roomSecret))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))
        XCTAssertTrue(secrets.snapshot.isEmpty)
        XCTAssertEqual(try store.load(), LeashStoreData())
    }

    func testExistingRoomFailurePreservesFileAndSigningKeys() throws {
        let original = LeashStoreData(rooms: [room("first")])
        try store.save(original)
        let bytes = try Data(contentsOf: store.fileURL)
        assertRedacted(bytes, rooms: original.rooms)
        let changed = LeashStoreData(keepAwakeWhenJoined: true, rooms: [room("first", version: "changed")])
        secrets.allowWrites(0)
        XCTAssertThrowsError(try store.save(changed))
        XCTAssertEqual(try Data(contentsOf: store.fileURL), bytes)
        XCTAssertEqual(try store.load(), original)
    }

    func testPartialFailureKeepsPreviousAccountsUntilCommit() throws {
        let original = LeashStoreData(rooms: [room("first"), room("second"), room("removed")])
        try store.save(original)
        let bytes = try Data(contentsOf: store.fileURL)
        let accounts = secrets.snapshot
        let changed = LeashStoreData(rooms: [room("first", version: "new"), room("second", version: "new")])
        secrets.allowWrites(1)
        XCTAssertThrowsError(try store.save(changed)) { error in
            XCTAssertEqual(error as? LeashConfigError, .keychainSaveFailed(roomId: "second"))
        }
        XCTAssertEqual(try Data(contentsOf: store.fileURL), bytes)
        XCTAssertEqual(secrets.snapshot, accounts)
        XCTAssertEqual(try store.load(), original)

        secrets.allowWrites(nil)
        try store.save(changed)
        assertRedacted(try Data(contentsOf: store.fileURL), rooms: original.rooms + changed.rooms)
        XCTAssertEqual(try store.load(), changed)
        XCTAssertEqual(secrets.snapshot.count, 2)
        XCTAssertNil(secrets.load(roomId: "removed"))
        try store.save(changed)
        XCTAssertEqual(try store.load(), changed)
    }

    @MainActor
    func testLegacyMigrationKeepsOnlyCopyUntilRetry() throws {
        let rooms = [room("first"), room("second")]
        let legacy = try JSONEncoder().encode(["rooms": rooms])
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try legacy.write(to: store.fileURL)
        // An older failed save can leave a stale Keychain entry for the same room.
        let stale = RoomSecretBundle(roomSecret: "stale", privSeed: "old", pqSeed: "old-pq")
        XCTAssertTrue(secrets.save(stale, for: "first"))
        secrets.allowWrites(1)
        let manager = LeashManager(store: store)
        XCTAssertEqual(manager.loadError as? LeashConfigError, .migrationFailed)
        XCTAssertTrue(manager.rooms.isEmpty)
        manager.setKeepAwakeWhenJoined(true)
        manager.completeOnboarding()
        XCTAssertEqual(try Data(contentsOf: store.fileURL), legacy)
        XCTAssertEqual(secrets.snapshot, ["first": stale])

        secrets.allowWrites(nil)
        manager.retryLoad()
        XCTAssertNil(manager.loadError)
        XCTAssertEqual(manager.rooms, rooms)
        XCTAssertEqual(try store.load(), LeashStoreData(rooms: rooms))
        assertRedacted(try Data(contentsOf: store.fileURL), rooms: rooms)
        let attributes = try FileManager.default.attributesOfItem(atPath: store.fileURL.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
    }

    @MainActor
    func testOldRedactedFileWaitsForKeychainInsteadOfSavingEmptyKeys() throws {
        let original = room("existing")
        var redacted = original
        redacted.roomSecret = ""
        redacted.identity = CollarIdentity(
            pubKey: original.identity.pubKey, privSeed: "", fingerprint: original.identity.fingerprint,
            pqPub: original.identity.pqPub, kid: original.identity.kid
        )
        let bytes = try JSONEncoder().encode(["rooms": [redacted]])
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try bytes.write(to: store.fileURL)
        let manager = LeashManager(store: store)
        XCTAssertEqual(manager.loadError as? LeashConfigError, .secretsUnavailable(roomId: original.id))
        manager.completeOnboarding()
        XCTAssertEqual(try Data(contentsOf: store.fileURL), bytes)
        XCTAssertTrue(secrets.snapshot.isEmpty)

        let keys = RoomSecretBundle(roomSecret: original.roomSecret, privSeed: original.identity.privSeed,
                                    pqSeed: original.identity.pqSeed)
        XCTAssertTrue(secrets.save(keys, for: original.id))
        manager.retryLoad()
        XCTAssertNil(manager.loadError)
        XCTAssertEqual(manager.rooms, [original])
    }

    @MainActor
    func testFailedEditsAndRemovalKeepLiveAndSavedConfiguration() throws {
        let original = LeashStoreData(rooms: [room("first"), room("second")])
        try store.save(original)
        let manager = LeashManager(store: store)
        secrets.allowWrites(0)
        manager.updateRoom(room("first", version: "new"))
        manager.leaveAndRemove(roomId: "first")
        XCTAssertNotNil(manager.saveError)
        XCTAssertEqual(manager.rooms, original.rooms)
        XCTAssertEqual(manager.connections["first"]?.config, original.rooms.first)
        XCTAssertEqual(try store.load(), original)
    }
}
