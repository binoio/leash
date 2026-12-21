import CryptoKit
import Foundation
import XCTest
@testable import LeashCore

final class LeashTests: XCTestCase {
    func testLiveFrameBackoffHonoursRelayRetryAfter() {
        var backoff = LiveFrameBackoff()
        let t0 = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(backoff.allows(at: t0))
        XCTAssertFalse(backoff.note(relayError: ["status": 403, "error": "Invite required"], at: t0))
        XCTAssertTrue(backoff.allows(at: t0))
        XCTAssertTrue(backoff.note(relayError: ["status": 429, "retryAfterMs": 1500], at: t0))
        XCTAssertFalse(backoff.allows(at: t0.addingTimeInterval(1.4)))
        XCTAssertTrue(backoff.allows(at: t0.addingTimeInterval(1.5)))
        XCTAssertEqual(LiveFrameBackoff.reconnectDelay(closeCode: 1008), 30)
        XCTAssertEqual(LiveFrameBackoff.reconnectDelay(closeCode: 1006), 3)
    }

    func testCryptoEncryptSignAndVerifyRoundtrip() throws {
        let identity = CollarIdentity.generate()
        let roomId = "Q4DBx8-qTt2qK8H1j4Hl7g"
        let roomSecret = CollarCrypto.randomBase64URL(byteCount: 16)

        let env = try CollarCrypto.encryptAndSign(
            roomId: roomId,
            roomSecret: roomSecret,
            identity: identity,
            payload: ["kind": "host_state", "hostName": "Leash (Test)"],
            type: "screen",
            notify: false
        )

        let dec = try CollarCrypto.verifyAndDecrypt(roomId: roomId, roomSecret: roomSecret, envelope: env)
        XCTAssertEqual(dec.senderFingerprint, identity.fingerprint)
        XCTAssertEqual(dec.payload["kind"] as? String, "host_state")
        XCTAssertEqual(dec.payload["hostName"] as? String, "Leash (Test)")

        // Tampered ciphertext must fail verification
        let tampered = CollarEnvelope(
            id: env.id,
            roomId: env.roomId,
            type: env.type,
            ciphertext: env.ciphertext + "A",
            iv: env.iv,
            senderPubKey: env.senderPubKey,
            signature: env.signature,
            notify: env.notify
        )
        XCTAssertThrowsError(try CollarCrypto.verifyAndDecrypt(roomId: roomId, roomSecret: roomSecret, envelope: tampered))
    }

    func testBin1PayloadLayout() throws {
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0x00, 0x01])
        let plain = try CollarCrypto.encodePayload(["kind": "screen_frame", "sessionId": "s"], binary: jpeg)
        XCTAssertEqual(plain[0], 0x01)
        let n = Int(plain[1]) << 8 | Int(plain[2])
        let header = try XCTUnwrap(JSONSerialization.jsonObject(with: plain.subdata(in: 3..<(3 + n))) as? [String: Any])
        XCTAssertEqual(header["kind"] as? String, "screen_frame")
        XCTAssertEqual(plain.subdata(in: (3 + n)..<plain.count), jpeg)
        // Without bytes the plaintext stays plain JSON (what older viewers and Leash itself read).
        XCTAssertEqual(try CollarCrypto.encodePayload(["kind": "x"]).first, UInt8(ascii: "{"))
    }

    func testLiveKeySignsOnlyHostFramesWithoutMLDSA() throws {
        let identity = try CollarIdentity.generateV2()
        let roomId = "Q4DBx8-qTt2qK8H1j4Hl7g"
        let roomSecret = CollarCrypto.randomBase64URL(byteCount: 16)
        let key = LiveKey()

        let env = try CollarCrypto.encryptAndSign(roomId: roomId, roomSecret: roomSecret, identity: identity,
            payload: ["kind": "term_out", "sessionId": "t"], type: "term", binary: Data("hi".utf8), liveKey: key, bulk: true)
        XCTAssertNil(env.pqSignature, "live-key frames carry no ML-DSA signature")
        XCTAssertEqual(env.senderPubKey, key.pubKey)
        XCTAssertEqual(env.senderKid, identity.kid)
        XCTAssertEqual(env.bulk, true)
        let digest = Data(SHA256.hash(data: Data("\(roomId)\n\(env.iv)\n\(env.ciphertext)".utf8)))
        XCTAssertTrue(key.privateKey.publicKey.isValidSignature(try Base64URL.decode(env.signature), for: digest))

        // Remote input, chat and control are never signed by a live key.
        for (kind, type) in [("term_in", "term"), ("screen_input", "screen"), ("say", "msg"), ("host_state", "screen")] {
            XCTAssertThrowsError(try CollarCrypto.encryptAndSign(roomId: roomId, roomSecret: roomSecret, identity: identity,
                payload: ["kind": kind], type: type, liveKey: key), kind)
        }
        // Leash itself never accepts a live-key envelope (input must carry both signatures).
        XCTAssertThrowsError(try CollarCrypto.verifyAndDecrypt(roomId: roomId, roomSecret: roomSecret, envelope: env,
            v2Room: true, senderKeys: (ed: identity.pubKey, pq: try XCTUnwrap(identity.pqPub))))
    }

    func testLiveKeyRegistrationIsHybridSigned() throws {
        let identity = try CollarIdentity.generateV2()
        let key = LiveKey(now: Date(timeIntervalSince1970: 1_800_000_000))
        let body = try key.registrationBody(roomId: "room1234567890", identity: identity)
        XCTAssertEqual(body["livePub"] as? String, key.pubKey)
        XCTAssertEqual(body["expires"] as? Int64, key.issued + 12 * 3600 * 1000)
        let statement = LiveKey.statement(roomId: "room1234567890", kid: try XCTUnwrap(identity.kid),
                                          livePub: key.pubKey, issued: key.issued, expires: key.expires)
        let pub = try Curve25519.Signing.PublicKey(rawRepresentation: try Base64URL.decode(identity.pubKey))
        XCTAssertTrue(pub.isValidSignature(try Base64URL.decode(try XCTUnwrap(body["signature"] as? String)), for: Data(statement.utf8)))
        XCTAssertNotNil(body["pqSignature"] as? String)
        XCTAssertFalse(key.isFresh(at: Date(timeIntervalSince1970: 1_800_000_000 + 12 * 3600 - 300)))
        XCTAssertTrue(key.isFresh(at: Date(timeIntervalSince1970: 1_800_000_000 + 3600)))
    }

    func testH264EncoderEmitsKeyframeThenSmallDeltasAndHonoursKeyframeRequests() throws {
        let w = 1280, h = 832
        var chunks: [H264Chunk] = []
        let lock = NSLock()
        let enc = try H264Encoder(width: w, height: h, fps: 10) { c in lock.withLock { chunks.append(c) } }
        defer { enc.invalidate() }

        // A "desktop": static background with a block that moves a little each frame.
        func frame(_ i: Int) throws -> CVPixelBuffer {
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
            let buf = try XCTUnwrap(pb)
            CVPixelBufferLockBaseAddress(buf, [])
            let base = CVPixelBufferGetBaseAddress(buf)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(buf)
            for y in 0..<h {
                for x in 0..<w {
                    let o = y * stride + x * 4
                    let inBlock = (200 + i * 8..<360 + i * 8).contains(x) && (200..<320).contains(y)
                    base[o] = inBlock ? 30 : UInt8((x / 40 + y / 40) % 2 == 0 ? 235 : 210)
                    base[o + 1] = inBlock ? 120 : base[o]
                    base[o + 2] = inBlock ? 220 : base[o]
                    base[o + 3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(buf, [])
            return buf
        }
        for i in 0..<10 { enc.encode(try frame(i), presentationTimeMs: Int64(i * 100)) }
        enc.requestKeyframe()
        enc.encode(try frame(10), presentationTimeMs: 1000)
        enc.flush()

        let got = lock.withLock { chunks }
        XCTAssertEqual(got.count, 11)
        XCTAssertTrue(got[0].isKeyframe, "first frame is a keyframe")
        XCTAssertNotNil(got[0].avcC, "keyframes carry the decoder configuration")
        XCTAssertNotNil(got[0].codec.range(of: #"^avc1\.[0-9A-F]{6}$"#, options: .regularExpression), got[0].codec)
        XCTAssertTrue(got[1..<10].allSatisfy { !$0.isKeyframe && $0.avcC == nil }, "then deltas")
        XCTAssertTrue(got[10].isKeyframe, "requestKeyframe forces one")
        // Low-latency rate control refines quality right after a keyframe, so judge the typical delta.
        let deltaMedian = got[1..<10].map(\.data.count).sorted()[4]
        XCTAssertLessThan(deltaMedian * 4, got[0].data.count, "steady-state deltas are a fraction of a keyframe")
        XCTAssertLessThan(got[0].data.count, 150 * 1024, "keyframe fits the relay's live-frame limit")

        // Optional: write the stream out for the browser decode test (collar e2e).
        if let dir = ProcessInfo.processInfo.environment["LEASH_DUMP_H264"] {
            let manifest = got.enumerated().map { i, c -> [String: Any] in
                let name = "chunk-\(i).h264"
                try? c.data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
                var m: [String: Any] = ["file": name, "key": c.isKeyframe, "codec": c.codec, "seq": i + 1, "pts": c.presentationTimeMs]
                if let a = c.avcC { m["desc"] = Base64URL.encode(a) }
                return m
            }
            try JSONSerialization.data(withJSONObject: manifest).write(to: URL(fileURLWithPath: dir).appendingPathComponent("manifest.json"))
        }
    }

    func testScreenFramesAreEncodedWithinTheByteBudget() throws {
        // A noisy 1280x832 image: the default quality is far over a small budget.
        let w = 1280, h = 832
        var px = [UInt8](repeating: 0, count: w * h * 4)
        var seed: UInt32 = 1
        for i in stride(from: 0, to: px.count, by: 4) {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            px[i] = UInt8(truncatingIfNeeded: seed >> 24); px[i + 1] = UInt8(truncatingIfNeeded: seed >> 16)
            px[i + 2] = UInt8(truncatingIfNeeded: seed >> 8); px[i + 3] = 255
        }
        let ctx = try XCTUnwrap(CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try XCTUnwrap(ctx.makeImage())
        let full = try XCTUnwrap(NativeScreenShareSession.encodeJPEG(image, quality: 0.65))
        let budget = full.count * 6 / 10
        let fit = NativeScreenShareSession.encodeWithinBudget(image, budget: budget)
        XCTAssertTrue(fit.fits)
        XCTAssertLessThanOrEqual(try XCTUnwrap(fit.data).count, budget)
        XCTAssertFalse(NativeScreenShareSession.encodeWithinBudget(image, budget: 1024).fits)
    }

    func testOperatorAuthorizationBindsOwnerRoomDeviceGrantAndTime() throws {
        let owner = CollarIdentity.generate()
        let subject = CollarIdentity.generate().pubKey
        let grantID = CollarCrypto.randomBase64URL(byteCount: 16)
        let now = 1_800_000_000_000.0
        func snapshot(role: String = "operator", signer: CollarIdentity? = nil) throws -> DeviceAccessSnapshot {
            let statement = ["collar-access-v1", "room", subject, "1", "1799999999000", "1800000001000", role, grantID].joined(separator: "|")
            let sig = try (signer ?? owner).signingKey().signature(for: Data(statement.utf8))
            return DeviceAccessSnapshot(owner: owner.pubKey, records: [.init(statement: statement, signature: Base64URL.encode(sig))])
        }
        let grant = try snapshot()
        func permits(_ policy: DeviceAccessSnapshot, room: String = "room", key: String? = nil,
                     id: String? = nil, time: Double? = nil, signedAt: Double? = nil) -> Bool {
            policy.permits(room: room, ownerFingerprint: owner.fingerprint, subject: key ?? subject,
                           grantID: id ?? grantID, signedAt: signedAt ?? now, now: time ?? now)
        }
        XCTAssertTrue(permits(grant))
        XCTAssertFalse(permits(grant, room: "another-room"))
        XCTAssertFalse(permits(grant, key: owner.pubKey))
        XCTAssertFalse(permits(grant, id: "old-grant"))
        XCTAssertFalse(permits(grant, signedAt: now - 2000))
        XCTAssertFalse(permits(grant, time: now + 1000))
        XCTAssertFalse(permits(try snapshot(role: "revoked")))
        XCTAssertFalse(permits(try snapshot(signer: CollarIdentity.generate())))
    }

    func testParseRoomLinks() throws {
        let link = try ParsedRoomLink.parse("https://collar.example.com/r/Wj9X65EUE4rnCgD4MCbn3Q#K8XosCPHogjwqJAK4CrOWg.HJbQrn7w06l79ELc")
        XCTAssertEqual(link.origin, "https://collar.example.com")
        XCTAssertEqual(link.roomId, "Wj9X65EUE4rnCgD4MCbn3Q")
        XCTAssertEqual(link.roomSecret, "K8XosCPHogjwqJAK4CrOWg")
        XCTAssertEqual(link.ownerFingerprint, "HJbQrn7w06l79ELc")

        let subpathLink = try ParsedRoomLink.parse("https://example.com/collar/r/Wj9X65EUE4rnCgD4MCbn3Q#K8XosCPHogjwqJAK4CrOWg.HJbQrn7w06l79ELc")
        XCTAssertEqual(subpathLink.origin, "https://example.com/collar")

        let owner = CollarIdentity.generate()
        let pairLink = try ParsedRoomLink.parse("https://collar.example.com/r/Wj9X65EUE4rnCgD4MCbn3Q#pair=K8XosCPHogjwqJAK4CrOWg.\(owner.pubKey).\(owner.privSeed)&name=studio")
        XCTAssertEqual(pairLink.ownerFingerprint, owner.fingerprint)
        XCTAssertEqual(pairLink.suggestedName, "studio")

        XCTAssertThrowsError(try ParsedRoomLink.parse("https://collar.example.com/r/Wj9X65EUE4rnCgD4MCbn3Q"))
    }

    func testReplayGuardRejectsDuplicates() {
        let guarder = ReplayGuard(ttl: 60)
        XCTAssertTrue(guarder.accept("sig-1"))
        XCTAssertFalse(guarder.accept("sig-1"))
        XCTAssertTrue(guarder.accept("sig-2"))
    }

    func testConfigStoreRoundtrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("leash-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = LeashConfigStore(directory: dir)
        let room = JoinedRoomConfig(
            id: "Wj9X65EUE4rnCgD4MCbn3Q",
            origin: "https://collar.example.com",
            roomSecret: "K8XosCPHogjwqJAK4CrOWg",
            ownerFingerprint: "HJbQrn7w06l79ELc",
            label: "Mac Studio",
            hostName: "Leash (Mac Studio)",
            allowTerminal: true,
            allowScreen: true,
            allowInteractiveControl: true,
            autoApproveRemoteControl: true
        )
        XCTAssertFalse(LeashStoreData().keepAwakeWhenJoined)
        try store.save(LeashStoreData(presentationMode: .dockOnly, hasCompletedOnboarding: true, keepAwakeWhenJoined: true, rooms: [room]))

        let loaded = try store.load()
        XCTAssertEqual(loaded.presentationMode, .dockOnly)
        XCTAssertTrue(loaded.hasCompletedOnboarding)
        XCTAssertTrue(loaded.keepAwakeWhenJoined)
        XCTAssertEqual(loaded.rooms, [room])
        XCTAssertTrue(AppPresentationMode.dockOnly.showsDockIcon)
        XCTAssertFalse(AppPresentationMode.dockOnly.showsMenuBarIcon)
        XCTAssertFalse(AppPresentationMode.menuBarOnly.showsDockIcon)
        XCTAssertTrue(AppPresentationMode.menuBarOnly.showsMenuBarIcon)
    }

    func testAutoJoinDefaultsOffAndRoundtrips() throws {
        var room = JoinedRoomConfig(
            id: "Wj9X65EUE4rnCgD4MCbn3Q",
            origin: "https://collar.example.com",
            roomSecret: "K8XosCPHogjwqJAK4CrOWg",
            ownerFingerprint: "HJbQrn7w06l79ELc",
            label: "Mac Studio",
            hostName: "Leash (Mac Studio)"
        )
        XCTAssertFalse(room.autoJoin)

        room.autoJoin = true
        let decoded = try JSONDecoder().decode(JoinedRoomConfig.self, from: JSONEncoder().encode(room))
        XCTAssertEqual(decoded, room)
        XCTAssertTrue(decoded.autoJoin)
    }

    func testLegacyAutoConnectIsIgnored() throws {
        let room = JoinedRoomConfig(
            id: "Wj9X65EUE4rnCgD4MCbn3Q",
            origin: "https://collar.example.com",
            roomSecret: "K8XosCPHogjwqJAK4CrOWg",
            ownerFingerprint: "HJbQrn7w06l79ELc",
            label: "Mac Studio",
            hostName: "Leash (Mac Studio)"
        )
        // Shape written by Leash 1.0.0: `autoConnect: true`, no `autoJoin`.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(room)) as? [String: Any])
        json.removeValue(forKey: "autoJoin")
        json["autoConnect"] = true
        let legacy = try JSONDecoder().decode(JoinedRoomConfig.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertFalse(legacy.autoJoin)
        XCTAssertEqual(legacy.identity, room.identity)
    }

    func testNativeTerminalSessionRunsCommand() throws {
        let exp = expectation(description: "PTY echoed marker and exited")
        var output = ""
        let lock = NSLock()

        let session = NativeTerminalSession(
            mode: "rw",
            title: "Test PTY",
            onOutput: { data in
                lock.lock()
                output += String(decoding: data, as: UTF8.self)
                lock.unlock()
            },
            onExit: { _ in
                exp.fulfill()
            }
        )

        try session.start(shellPath: "/bin/sh", arguments: ["-c", "echo LEASH_PTY_OK"])
        wait(for: [exp], timeout: 5.0)
        XCTAssertTrue(output.contains("LEASH_PTY_OK"), "Expected LEASH_PTY_OK in output, got: \(output)")
    }

    func testSessionApprovalsArePerSenderAndResetWhenAutoApproveTurnsOff() {
        var ledger = SessionApprovals()
        // Starter approved; a second device attaching must be asked.
        ledger.record("starter", approved: true)
        XCTAssertEqual(ledger.decide(sender: "starter", autoApprove: false), .allow)
        XCTAssertEqual(ledger.decide(sender: "operator", autoApprove: false), .ask)
        XCTAssertEqual(ledger.decide(sender: "operator", autoApprove: true), .allow)

        // Only one prompt per sender while it is open; later input is dropped.
        ledger.beginAsking("operator")
        XCTAssertEqual(ledger.decide(sender: "operator", autoApprove: false), .pending)
        ledger.record("operator", approved: false)
        XCTAssertEqual(ledger.decide(sender: "operator", autoApprove: false), .deny)

        // Turning auto-approve off forgets every earlier answer.
        ledger.record("operator", approved: true)
        ledger.revokeAll()
        XCTAssertEqual(ledger.decide(sender: "starter", autoApprove: false), .ask)
        XCTAssertEqual(ledger.decide(sender: "operator", autoApprove: false), .ask)
    }

    @MainActor
    func testClosedRoomFadesThenIsRemovedAndForgotten() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("leash-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LeashConfigStore(directory: dir)
        let room = JoinedRoomConfig(
            id: "Wj9X65EUE4rnCgD4MCbn3Q",
            origin: "http://127.0.0.1:9",
            roomSecret: "K8XosCPHogjwqJAK4CrOWg",
            ownerFingerprint: "HJbQrn7w06l79ELc",
            label: "Closed",
            hostName: "Leash (Test)",
            allowTerminal: true,
            allowScreen: true,
            allowInteractiveControl: true,
            autoApproveRemoteControl: true
        )
        try store.save(LeashStoreData(presentationMode: .dockOnly, hasCompletedOnboarding: true, keepAwakeWhenJoined: false, rooms: [room]))
        let manager = LeashManager(store: store)
        XCTAssertEqual(manager.rooms.count, 1)

        manager.fadeOutClosedRoom(room.id)
        XCTAssertTrue(manager.fadingRoomIDs.contains(room.id))
        XCTAssertEqual(manager.rooms.count, 1, "card stays while it fades")

        try await Task.sleep(nanoseconds: UInt64((LeashManager.closedRoomFadeSeconds + 1) * 1_000_000_000))
        XCTAssertTrue(manager.rooms.isEmpty)
        XCTAssertNil(manager.connections[room.id])
        XCTAssertTrue(manager.fadingRoomIDs.isEmpty)
        XCTAssertTrue(try store.load().rooms.isEmpty, "removal is persisted")
    }

    func testLeashJoinLinkParsesGuestLinkAndRefusesUnsafeLinks() throws {
        let guest = "https://collar.example.com/r/Wj9X65EUE4rnCgD4MCbn3Q#K8XosCPHogjwqJAK4CrOWg.HJbQrn7w06l79ELc"
        var comps = URLComponents()
        comps.scheme = "leash"
        comps.host = "join"
        comps.queryItems = [URLQueryItem(name: "room", value: guest), URLQueryItem(name: "name", value: "Studio")]
        let link = try LeashJoinLink.parse(comps.url!)
        XCTAssertEqual(link.room.roomId, "Wj9X65EUE4rnCgD4MCbn3Q")
        XCTAssertEqual(link.room.ownerFingerprint, "HJbQrn7w06l79ELc")
        XCTAssertEqual(link.relayHost, "collar.example.com")
        XCTAssertEqual(link.roomName, "Studio")
        XCTAssertEqual(link.room.canonicalURL, guest)

        func leash(_ room: String) -> URL {
            var c = URLComponents()
            c.scheme = "leash"
            c.host = "join"
            c.queryItems = [URLQueryItem(name: "room", value: room)]
            return c.url!
        }
        // Owner pairing links must never travel through Leash.
        XCTAssertThrowsError(try LeashJoinLink.parse(leash("https://collar.example.com/r/Wj9X65EUE4rnCgD4MCbn3Q#pair=K8XosCPHogjwqJAK4CrOWg.AAAA.BBBB")))
        // Plain http only for a relay on this Mac.
        XCTAssertThrowsError(try LeashJoinLink.parse(leash("http://collar.example.com/r/Wj9X65EUE4rnCgD4MCbn3Q#K8XosCPHogjwqJAK4CrOWg.HJbQrn7w06l79ELc")))
        XCTAssertNoThrow(try LeashJoinLink.parse(leash("http://127.0.0.1:8799/r/Wj9X65EUE4rnCgD4MCbn3Q#K8XosCPHogjwqJAK4CrOWg.HJbQrn7w06l79ELc")))
        XCTAssertThrowsError(try LeashJoinLink.parse(URL(string: "leash://join")!))
        XCTAssertThrowsError(try LeashJoinLink.parse(URL(string: "leash://other?room=x")!))
    }

    @MainActor
    func testIncomingLinkOpensSheetWithoutJoining() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("leash-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let manager = LeashManager(store: LeashConfigStore(directory: dir))
        var c = URLComponents()
        c.scheme = "leash"
        c.host = "join"
        c.queryItems = [URLQueryItem(name: "room", value: "https://collar.example.com/r/Wj9X65EUE4rnCgD4MCbn3Q#K8XosCPHogjwqJAK4CrOWg.HJbQrn7w06l79ELc")]
        manager.handleIncomingURL(c.url!)
        XCTAssertTrue(manager.showingJoinRoomSheet)
        XCTAssertNotNil(manager.pendingJoinLink)
        XCTAssertTrue(manager.rooms.isEmpty, "a link must never join by itself")

        manager.handleIncomingURL(URL(string: "leash://join?room=nope")!)
        XCTAssertNil(manager.pendingJoinLink)
        XCTAssertNotNil(manager.linkErrorMessage)
    }

    func testInviteLinksCarryATokenOutsideTheCanonicalURL() throws {
        let link = try ParsedRoomLink.parse("https://collar.example.com/r/Wj9X65EUE4rnCgD4MCbn3Q#K8XosCPHogjwqJAK4CrOWg.HJbQrn7w06l79ELc.abcdefghijklmnopqrstuvwxyzABCDEF")
        XCTAssertEqual(link.inviteToken, "abcdefghijklmnopqrstuvwxyzABCDEF")
        XCTAssertEqual(link.canonicalURL, "https://collar.example.com/r/Wj9X65EUE4rnCgD4MCbn3Q#K8XosCPHogjwqJAK4CrOWg.HJbQrn7w06l79ELc")
        XCTAssertNil(try ParsedRoomLink.parse(link.canonicalURL).inviteToken)

        let identity = CollarIdentity.generate()
        let token = try identity.authToken(roomId: "Wj9X65EUE4rnCgD4MCbn3Q")
        let parts = token.split(separator: ".").map(String.init)
        XCTAssertEqual(parts.count, 3)
        XCTAssertEqual(parts[0], identity.pubKey)
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: Base64URL.decode(identity.pubKey))
        XCTAssertTrue(key.isValidSignature(try Base64URL.decode(parts[2]), for: Data("collar-auth-v1|Wj9X65EUE4rnCgD4MCbn3Q|\(parts[1])".utf8)))
    }

    /// Runs against a real relay when COLLAR_TEST_RELAY is set (for example http://127.0.0.1:8799).
    func testRelayAcceptsLeashLiveKeysAndBinaryFrames() async throws {
        guard let relay = ProcessInfo.processInfo.environment["COLLAR_TEST_RELAY"] else {
            throw XCTSkip("Set COLLAR_TEST_RELAY to run against a local Collar relay")
        }
        func post(_ path: String, _ body: Any) async throws -> (Int, [String: Any]) {
            var req = URLRequest(url: URL(string: relay + path)!)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try (body as? Data) ?? JSONSerialization.data(withJSONObject: body)
            let (data, resp) = try await URLSession.shared.data(for: req)
            return ((resp as! HTTPURLResponse).statusCode, (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:])
        }
        let owner = try CollarIdentity.generateV2()
        let (created, room) = try await post("/api/rooms", ["ownerPubKey": owner.pubKey, "ownerPqPub": try XCTUnwrap(owner.pqPub), "accessMode": "invite"])
        XCTAssertEqual(created, 201)
        let roomId = room["id"] as! String
        let secret = CollarCrypto.randomBase64URL(byteCount: 32)

        // The relay verifies Leash's hybrid-signed live-key statement.
        let key = LiveKey()
        let (registered, _) = try await post("/api/rooms/\(roomId)/live-keys", try key.registrationBody(roomId: roomId, identity: owner))
        XCTAssertEqual(registered, 201)

        // A bin1 term_out signed by the live key alone is accepted (nobody watches yet).
        let frame = try CollarCrypto.encryptAndSign(roomId: roomId, roomSecret: secret, identity: owner,
            payload: ["kind": "term_out", "sessionId": "t", "ts": Int64(Date().timeIntervalSince1970 * 1000)],
            type: "term", binary: Data("hello".utf8), liveKey: key, bulk: true)
        let (sent, reply) = try await post("/api/rooms/\(roomId)/messages", try JSONEncoder().encode(frame))
        XCTAssertEqual(sent, 201)
        XCTAssertEqual(reply["viewers"] as? Int, 0)

        // The same signature relabelled as chat, or a key the relay never saw, is refused.
        var asChat = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(frame)) as! [String: Any]
        asChat["type"] = "msg"
        asChat["id"] = CollarCrypto.randomBase64URL(byteCount: 12)
        let (chat, _) = try await post("/api/rooms/\(roomId)/messages", asChat)
        XCTAssertEqual(chat, 403)
        let rogue = try CollarCrypto.encryptAndSign(roomId: roomId, roomSecret: secret, identity: owner,
            payload: ["kind": "term_out", "sessionId": "t", "ts": Int64(Date().timeIntervalSince1970 * 1000)],
            type: "term", binary: Data("x".utf8), liveKey: LiveKey(), bulk: true)
        let (unknown, err) = try await post("/api/rooms/\(roomId)/messages", try JSONEncoder().encode(rogue))
        XCTAssertEqual(unknown, 403)
        XCTAssertEqual(err["error"] as? String, "Unknown live key")
    }

    @MainActor
    func testJoinsInviteOnlyRoomWithSingleUseInvite() async throws {
        guard let relay = ProcessInfo.processInfo.environment["COLLAR_TEST_RELAY"] else {
            throw XCTSkip("Set COLLAR_TEST_RELAY to run against a local Collar relay")
        }
        func post(_ path: String, _ body: [String: Any], auth: String? = nil) async throws -> (Int, [String: Any]) {
            var req = URLRequest(url: URL(string: relay + path)!)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let auth { req.setValue(auth, forHTTPHeaderField: "X-Collar-Auth") }
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, resp) = try await URLSession.shared.data(for: req)
            return ((resp as! HTTPURLResponse).statusCode, (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:])
        }
        let owner = CollarIdentity.generate()
        let (created, room) = try await post("/api/rooms", ["ownerPubKey": owner.pubKey, "accessMode": "invite"])
        XCTAssertEqual(created, 201)
        let roomId = room["id"] as! String
        let ownerFp = room["ownerFingerprint"] as! String
        let secret = CollarCrypto.randomBase64URL(byteCount: 16)

        let token = CollarCrypto.randomBase64URL(byteCount: 24)
        let issued = Int64(Date().timeIntervalSince1970 * 1000)
        let hash = Base64URL.encode(Data(SHA256.hash(data: Data(token.utf8))))
        let statement = "collar-invite-v1|\(roomId)|\(CollarCrypto.randomBase64URL(byteCount: 16))|\(hash)|\(issued)|\(issued + 3_600_000)"
        let (invited, _) = try await post("/api/rooms/\(roomId)/invites", ["statement": statement, "signature": try owner.signStatement(statement)])
        XCTAssertEqual(invited, 201)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("leash-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let secrets = FailingSecretStore()
        let store = LeashConfigStore(directory: dir, secretStore: secrets)
        let manager = LeashManager(store: store)
        let guestLink = "\(relay)/r/\(roomId)#\(secret).\(ownerFp)"
        let other = LeashManager(store: LeashConfigStore(directory: dir.appendingPathComponent("other")))
        func join() async throws {
            try await manager.joinRoom(rawURL: "\(guestLink).\(token)", label: "", hostName: "Leash (Test)",
                                       allowTerminal: false, allowScreen: false, allowInteractiveControl: false,
                                       autoApproveRemoteControl: false)
        }
        // The relay has spent the invite before the first local save fails.
        secrets.allowWrites(0)
        do {
            try await join()
            XCTFail("a failed Keychain write must fail the join")
        } catch let error as LeashConfigError {
            XCTAssertEqual(error, .keychainSaveFailed(roomId: roomId))
        }
        XCTAssertTrue(manager.rooms.isEmpty)
        XCTAssertTrue(manager.connections.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))
        secrets.allowWrites(nil)
        try await join()
        XCTAssertEqual(try store.load().rooms, manager.rooms)
        let joined = try XCTUnwrap(manager.rooms.first)
        func waitFor(_ m: LeashManager, _ expected: RoomConnectionState) async -> RoomConnectionState? {
            for _ in 0..<50 {
                if m.connections[roomId]?.state == expected { return expected }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            return m.connections[roomId]?.state
        }
        let connected = await waitFor(manager, .connected)
        XCTAssertEqual(connected, .connected, "an invited Mac connects with its signed auth token")
        manager.disconnect(roomId: roomId)

        // A Mac with only the guest link is told it needs an invite and stops retrying.
        let stranger = LeashManager(store: LeashConfigStore(directory: dir.appendingPathComponent("stranger")))
        try await stranger.joinRoom(rawURL: guestLink, label: "", hostName: "Stranger",
                                    allowTerminal: false, allowScreen: false, allowInteractiveControl: false,
                                    autoApproveRemoteControl: false)
        let refused = await waitFor(stranger, .needsInvite)
        XCTAssertEqual(refused, .needsInvite)

        // Single use: a second Mac cannot reuse the token.
        do {
            try await other.joinRoom(rawURL: "\(guestLink).\(token)", label: "", hostName: "Other",
                                     allowTerminal: false, allowScreen: false, allowInteractiveControl: false,
                                     autoApproveRemoteControl: false)
            XCTFail("an invite must not work twice")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("already used"), error.localizedDescription)
        }

        // The relay now knows this Mac's key as a member.
        var meta = URLRequest(url: URL(string: "\(relay)/api/rooms/\(roomId)")!)
        meta.setValue(try joined.identity.authToken(roomId: roomId), forHTTPHeaderField: "X-Collar-Auth")
        let (data, _) = try await URLSession.shared.data(for: meta)
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        XCTAssertEqual(json["accessMode"] as? String, "invite")
        XCTAssertEqual(json["member"] as? Bool, true)
    }

    func testV2EnvelopesNeedBothSignatures() throws {
        guard PQ.isSupported else { throw XCTSkip("ML-DSA-65 needs macOS 26") }
        let identity = try CollarIdentity.generateV2()
        XCTAssertTrue(identity.isV2)
        XCTAssertEqual(identity.kid, try PQ.kid(edPub: identity.pubKey, pqPub: identity.pqPub!))
        XCTAssertEqual(identity.fingerprint, identity.kid)
        let roomId = "Q4DBx8-qTt2qK8H1j4Hl7g"
        let secret = CollarCrypto.randomBase64URL(byteCount: 32)
        let env = try CollarCrypto.encryptAndSign(roomId: roomId, roomSecret: secret, identity: identity, payload: ["kind": "say", "text": "pq"])
        XCTAssertEqual(env.senderKid, identity.kid)
        XCTAssertNotNil(env.pqSignature)
        let keys = (ed: identity.pubKey, pq: identity.pqPub!)
        let dec = try CollarCrypto.verifyAndDecrypt(roomId: roomId, roomSecret: secret, envelope: env, v2Room: true, senderKeys: keys)
        XCTAssertEqual(dec.senderFingerprint, identity.kid)
        XCTAssertEqual(dec.senderId, identity.kid)

        var stripped = env
        stripped.pqSignature = nil
        XCTAssertThrowsError(try CollarCrypto.verifyAndDecrypt(roomId: roomId, roomSecret: secret, envelope: stripped, v2Room: true, senderKeys: keys))
        let other = try CollarIdentity.generateV2()
        XCTAssertThrowsError(try CollarCrypto.verifyAndDecrypt(roomId: roomId, roomSecret: secret, envelope: env, v2Room: true,
                                                               senderKeys: (identity.pubKey, other.pqPub!)))
        // An Ed25519-only envelope is refused in a v2 room.
        let v1 = CollarIdentity(pubKey: identity.pubKey, privSeed: identity.privSeed, fingerprint: "x")
        let downgraded = try CollarCrypto.encryptAndSign(roomId: roomId, roomSecret: secret, identity: v1, payload: ["kind": "say"])
        XCTAssertThrowsError(try CollarCrypto.verifyAndDecrypt(roomId: roomId, roomSecret: secret, envelope: downgraded, v2Room: true, senderKeys: keys))

        let token = try identity.authToken(roomId: roomId)
        XCTAssertEqual(token.split(separator: ".").count, 4)
    }

    /// Cross-implementation check against a real relay (noble ML-DSA) when COLLAR_TEST_RELAY is set.
    @MainActor
    func testV2RoomInteropWithRelay() async throws {
        guard let relay = ProcessInfo.processInfo.environment["COLLAR_TEST_RELAY"] else {
            throw XCTSkip("Set COLLAR_TEST_RELAY to run against a local Collar relay")
        }
        guard PQ.isSupported else { throw XCTSkip("ML-DSA-65 needs macOS 26") }
        func send(_ path: String, _ body: [String: Any]? = nil, auth: String? = nil) async throws -> (Int, [String: Any]) {
            var req = URLRequest(url: URL(string: relay + path)!)
            if let body {
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
            if let auth { req.setValue(auth, forHTTPHeaderField: "X-Collar-Auth") }
            let (data, resp) = try await URLSession.shared.data(for: req)
            return ((resp as! HTTPURLResponse).statusCode, (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:])
        }
        // The relay computes the kid with its own (JavaScript) code: it must match CryptoKit's.
        let owner = try CollarIdentity.generateV2()
        let (created, room) = try await send("/api/rooms", ["ownerPubKey": owner.pubKey, "ownerPqPub": owner.pqPub!, "accessMode": "invite"])
        XCTAssertEqual(created, 201)
        XCTAssertEqual(room["ownerFingerprint"] as? String, owner.kid)
        XCTAssertEqual(room["keyVersion"] as? Int, 2)
        let roomId = room["id"] as! String
        let secret = CollarCrypto.randomBase64URL(byteCount: 32)

        // Owner-signed invite (CryptoKit ML-DSA verified by the relay).
        let token = CollarCrypto.randomBase64URL(byteCount: 24)
        let issued = Int64(Date().timeIntervalSince1970 * 1000)
        let hash = Base64URL.encode(Data(SHA256.hash(data: Data(token.utf8))))
        let invite = "collar-invite-v1|\(roomId)|\(CollarCrypto.randomBase64URL(byteCount: 16))|\(hash)|\(issued)|\(issued + 3_600_000)"
        let invited = try await send("/api/rooms/\(roomId)/invites", try owner.signedBody(invite)).0
        XCTAssertEqual(invited, 201)
        var unsigned = try owner.signedBody(invite.replacingOccurrences(of: "\(issued + 3_600_000)", with: "\(issued + 3_500_000)"))
        unsigned["pqSignature"] = nil
        let refused = try await send("/api/rooms/\(roomId)/invites", unsigned).0
        XCTAssertEqual(refused, 403, "Ed25519 alone is refused")

        // Leash joins with the invite, connects, and announces itself with a hybrid-signed envelope.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("leash-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let manager = LeashManager(store: LeashConfigStore(directory: dir))
        try await manager.joinRoom(rawURL: "\(relay)/r/\(roomId)#\(secret).\(owner.kid!).\(token)", label: "", hostName: "Leash (PQ Test)",
                                   allowTerminal: false, allowScreen: false, allowInteractiveControl: false, autoApproveRemoteControl: false)
        let mac = try XCTUnwrap(manager.rooms.first?.identity)
        XCTAssertTrue(mac.isV2)
        for _ in 0..<50 where manager.connections[roomId]?.state != .connected {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(manager.connections[roomId]?.state, .connected)
        try await Task.sleep(nanoseconds: 500_000_000)

        // The relay stored Leash's envelope; the owner (hybrid auth) reads it and verifies both halves.
        let (status, hist) = try await send("/api/rooms/\(roomId)/messages", auth: try owner.authToken(roomId: roomId))
        XCTAssertEqual(status, 200)
        let messages = try JSONDecoder().decode([CollarEnvelope].self, from: JSONSerialization.data(withJSONObject: hist["messages"] ?? []))
        let fromMac = try XCTUnwrap(messages.first { $0.senderKid == mac.kid })
        let dec = try CollarCrypto.verifyAndDecrypt(roomId: roomId, roomSecret: secret, envelope: fromMac, v2Room: true,
                                                   senderKeys: (mac.pubKey, mac.pqPub!))
        XCTAssertEqual(dec.payload["kind"] as? String, "join")

        // A hybrid owner grant for the Mac's kid verifies in DeviceAccessSnapshot.
        let grantId = CollarCrypto.randomBase64URL(byteCount: 16)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let grant = "collar-access-v1|\(roomId)|\(mac.kid!)|1|\(now - 1000)|0|operator|\(grantId)"
        let granted = try await send("/api/rooms/\(roomId)/device-access", try owner.signedBody(grant)).0
        XCTAssertEqual(granted, 201)
        var snapReq = URLRequest(url: URL(string: "\(relay)/api/rooms/\(roomId)/device-access?subject=\(mac.kid!)")!)
        snapReq.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let (_, unauthResp) = try await URLSession.shared.data(for: snapReq)
        XCTAssertEqual((unauthResp as? HTTPURLResponse)?.statusCode, 403, "invite-only /device-access requires membership")
        snapReq.setValue(try owner.authToken(roomId: roomId), forHTTPHeaderField: "X-Collar-Auth")
        let (snapData, _) = try await URLSession.shared.data(for: snapReq)
        let snapshot = try JSONDecoder().decode(DeviceAccessSnapshot.self, from: snapData)
        XCTAssertTrue(snapshot.permits(room: roomId, ownerFingerprint: owner.kid!, subject: mac.kid!, grantID: grantId,
                                       signedAt: Double(now), now: Double(now)))
        manager.disconnect(roomId: roomId)
    }

    func testTrimTerminalScrollbackPreservesUTF8AndEscapes() {
        let emoji = Data("abc😀def".utf8)
        let trimmedEmoji = trimTerminalScrollback(emoji, maxBytes: 5)
        XCTAssertEqual(String(data: trimmedEmoji, encoding: .utf8), "def")

        let csi = Data("0123456789\u{1B}[38;5;196mhello".utf8)
        let trimmedCSI = trimTerminalScrollback(csi, maxBytes: 10)
        XCTAssertEqual(String(data: trimmedCSI, encoding: .utf8), "hello")

        let osc = Data("prefix\u{1B}]0;title\u{07}ok".utf8)
        let trimmedOSC = trimTerminalScrollback(osc, maxBytes: 8)
        XCTAssertEqual(String(data: trimmedOSC, encoding: .utf8), "ok")
    }

    func testDetectStatelessTerminalQueries() {
        let replies = detectStatelessTerminalQueries(Data("boot\u{1B}[c\u{1B}[>0c\u{1B}[5n\u{1B}[6n".utf8))
        XCTAssertEqual(
            replies.compactMap { String(data: $0, encoding: .ascii) },
            ["\u{1B}[?62;22c", "\u{1B}[>0;10;1c", "\u{1B}[0n"]
        )
    }

    func testTerminalLeaderTrackerAndAutoQueryGating() {
        let tracker = TerminalLeaderTracker(initialCols: 100, initialRows: 30, idleTimeout: 30)
        let t0: TimeInterval = 1_000_000

        let r1 = tracker.onResize(senderId: "opA", viewerId: "laptop", cols: 120, rows: 40, claim: false, now: t0)
        XCTAssertTrue(r1.changed)
        XCTAssertEqual(r1.leader, "laptop")
        XCTAssertEqual(r1.cols, 120)

        // Another operator spoofing opA's viewerId cannot inject auto input or release opA's focus.
        let spoofAuto = tracker.onInput(senderId: "opB", viewerId: "laptop", auto: true, now: t0 + 0.5)
        XCTAssertFalse(spoofAuto.accept)
        _ = tracker.onFocus(senderId: "opB", viewerId: "laptop", focused: false, now: t0 + 0.6)
        XCTAssertTrue(tracker.hasActiveLeader(now: t0 + 0.7))

        let r2 = tracker.onResize(senderId: "opB", viewerId: "phone", cols: 50, rows: 24, claim: false, now: t0 + 1)
        XCTAssertFalse(r2.changed)
        XCTAssertEqual(r2.leader, "laptop")

        let autoPhone = tracker.onInput(senderId: "opB", viewerId: "phone", auto: true, now: t0 + 2)
        XCTAssertFalse(autoPhone.accept)
        XCTAssertEqual(autoPhone.leader, "laptop")

        let autoLaptop = tracker.onInput(senderId: "opA", viewerId: "laptop", auto: true, now: t0 + 2)
        XCTAssertTrue(autoLaptop.accept)

        let humanPhone = tracker.onInput(senderId: "opB", viewerId: "phone", auto: false, now: t0 + 3)
        XCTAssertTrue(humanPhone.accept)
        XCTAssertTrue(humanPhone.changed)
        XCTAssertEqual(humanPhone.leader, "phone")
        XCTAssertEqual(humanPhone.cols, 50)

        _ = tracker.onFocus(senderId: "opB", viewerId: "phone", focused: false, now: t0 + 4)
        let r3 = tracker.onResize(senderId: "opA", viewerId: "laptop", cols: 130, rows: 42, claim: false, now: t0 + 5)
        XCTAssertTrue(r3.changed)
        XCTAssertEqual(r3.leader, "laptop")
    }

    func testTerminalSyncRateLimiterBlocksFloods() {
        let limiter = TerminalSyncRateLimiter(perSender: 1.0, globalWindow: 1.0, maxGlobal: 2)
        XCTAssertTrue(limiter.allow(senderId: "guest-1", now: 100.0))
        XCTAssertFalse(limiter.allow(senderId: "guest-1", now: 100.2))
        XCTAssertTrue(limiter.allow(senderId: "guest-2", now: 100.3))
        XCTAssertFalse(limiter.allow(senderId: "guest-3", now: 100.4))
        XCTAssertTrue(limiter.allow(senderId: "guest-1", now: 101.1))
    }

    func testTerminalOSCScannerAndAlertTracker() {
        let scanner = TerminalOSCScanner()
        let titleB64 = Data("Claude".utf8).base64EncodedString()
        let msgB64 = Data("Approve\ntool".utf8).base64EncodedString()
        let raw = Data("out\u{1B}]7501;state=blocked:kind=permission:progress=50:app=claude:title=\(titleB64):msg=\(msgB64)\u{1B}\\tail".utf8)

        var events: [TerminalOSCEvent] = []
        var offset = 0
        while offset < raw.count {
            let end = min(raw.count, offset + 3)
            events.append(contentsOf: scanner.feed(raw.subdata(in: offset..<end)))
            offset = end
        }
        XCTAssertEqual(events.count, 1)

        let misc = scanner.feed(Data("\u{1B}]9;4;1;50\u{07}\u{1B}]9;Build done\u{07}\u{1B}]777;notify;Codex;Failed\u{1B}\\".utf8))
        XCTAssertEqual(misc, [.notify(title: "", msg: "Build done"), .notify(title: "Codex", msg: "Failed")])

        let tracker = TerminalOSCAlertTracker(cooldown: 5, globalCooldown: 15)
        let child = tracker.apply(.status(id: "child-1", state: "blocked", kind: "permission", progress: nil, app: "", title: "", msg: ""), now: 100)
        XCTAssertFalse(child.statusChanged)
        XCTAssertNil(tracker.currentStatus)

        let first = tracker.apply(events[0], now: 100)
        XCTAssertTrue(first.statusChanged)
        XCTAssertEqual(first.agentStatus?.state, "blocked")
        XCTAssertEqual(first.agentStatus?.msg, "Approve tool")
        XCTAssertEqual(first.alertText?.hasPrefix("[terminal]"), true)

        let dup = tracker.apply(events[0], now: 102)
        XCTAssertNil(dup.alertText)

        // Varying text still respects global push cooldown.
        let varied = tracker.apply(.notify(title: "Other", msg: "Spam"), now: 105)
        XCTAssertNil(varied.alertText)

        let later = tracker.apply(.notify(title: "Other", msg: "Allowed"), now: 116)
        XCTAssertEqual(later.alertText?.contains("Allowed"), true)

        let cleared = tracker.apply(.status(id: "", state: "clear", kind: nil, progress: nil, app: "", title: "", msg: ""), now: 118)
        XCTAssertTrue(cleared.statusChanged)
        XCTAssertNil(tracker.currentStatus)
    }

    func testConfigStoreRedactsSecretsOnDiskAndMigratesLegacyPlaintext() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("leash-keychain-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let secrets = InMemoryRoomSecretStore()
        let store = LeashConfigStore(directory: dir, secretStore: secrets)
        let room = JoinedRoomConfig(
            id: "room-secret-test",
            origin: "https://collar.example.com",
            roomSecret: "SUPER_SECRET_ROOM_KEY",
            ownerFingerprint: "owner-fp",
            label: "Secure",
            hostName: "Mac"
        )
        try store.save(LeashStoreData(rooms: [room]))

        // Verify disk JSON contains NO secret material.
        let rawDisk = try String(contentsOf: store.fileURL, encoding: .utf8)
        XCTAssertFalse(rawDisk.contains("SUPER_SECRET_ROOM_KEY"))
        XCTAssertFalse(rawDisk.contains(room.identity.privSeed))

        // Hydrates cleanly from secret store.
        let reloaded = try store.load()
        XCTAssertEqual(reloaded.rooms.first?.roomSecret, "SUPER_SECRET_ROOM_KEY")
        XCTAssertEqual(reloaded.rooms.first?.identity.privSeed, room.identity.privSeed)

        // Simulate legacy plaintext config.json and verify automatic migration removes secrets from disk.
        let legacyJSON = try JSONEncoder().encode(["rooms": [room]])
        try legacyJSON.write(to: store.fileURL)
        let freshSecrets = InMemoryRoomSecretStore()
        let migrator = LeashConfigStore(directory: dir, secretStore: freshSecrets)
        let migrated = try migrator.load()
        XCTAssertEqual(migrated.rooms.first?.roomSecret, "SUPER_SECRET_ROOM_KEY")
        let afterDisk = try String(contentsOf: store.fileURL, encoding: .utf8)
        XCTAssertFalse(afterDisk.contains("SUPER_SECRET_ROOM_KEY"))
        XCTAssertFalse(afterDisk.contains(room.identity.privSeed))
    }

    func testRoomConfigTerminalAlertsDefaultsToOptInFalse() throws {
        let room = JoinedRoomConfig(
            id: "r1",
            origin: "https://collar.example.com",
            roomSecret: "sec",
            ownerFingerprint: "fp",
            label: "Lab",
            hostName: "Mac"
        )
        XCTAssertFalse(room.notifyTerminalAlerts)

        // Simulate decoding an older v1.5.0 config JSON without notifyTerminalAlerts
        let encoded = try JSONEncoder().encode(room)
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        obj.removeValue(forKey: "notifyTerminalAlerts")
        let legacyData = try JSONSerialization.data(withJSONObject: obj)
        let decoded = try JSONDecoder().decode(JoinedRoomConfig.self, from: legacyData)
        XCTAssertFalse(decoded.notifyTerminalAlerts)
    }
}
