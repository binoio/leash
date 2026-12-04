import CryptoKit
import Foundation

public enum CollarCryptoError: Error, LocalizedError {
    case invalidBase64Url
    case invalidRoomURL(String)
    case invalidKeyLength
    case invalidSignature
    case decryptionFailed
    case staleFrame
    case replayedFrame

    public var errorDescription: String? {
        switch self {
        case .invalidBase64Url: return "Invalid base64url encoding"
        case .invalidRoomURL(let msg): return msg
        case .invalidKeyLength: return "Invalid Ed25519 key length"
        case .invalidSignature: return "Invalid Ed25519 signature"
        case .decryptionFailed: return "AES-256-GCM decryption failed"
        case .staleFrame: return "Stale frame rejected"
        case .replayedFrame: return "Replayed frame rejected"
        }
    }
}

public enum Base64URL {
    public static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decode(_ string: String) throws -> Data {
        var norm = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = norm.count % 4
        if rem > 0 {
            norm += String(repeating: "=", count: 4 - rem)
        }
        guard let data = Data(base64Encoded: norm) else {
            throw CollarCryptoError.invalidBase64Url
        }
        return data
    }
}

public struct CollarIdentity: Codable, Equatable, Sendable {
    public let pubKey: String      // 32-byte raw Ed25519 public key (base64url)
    public let privSeed: String    // 32-byte raw Ed25519 private key (base64url)
    public let fingerprint: String // First 12 bytes of SHA-256(rawPubKey) (base64url, 16 chars)

    public init(pubKey: String, privSeed: String, fingerprint: String) {
        self.pubKey = pubKey
        self.privSeed = privSeed
        self.fingerprint = fingerprint
    }

    public static func generate() -> CollarIdentity {
        let priv = Curve25519.Signing.PrivateKey()
        let rawPub = priv.publicKey.rawRepresentation
        let rawPriv = priv.rawRepresentation
        let pubB64 = Base64URL.encode(rawPub)
        let privB64 = Base64URL.encode(rawPriv)
        let fp = CollarCrypto.computeFingerprint(rawPubKeyData: rawPub)
        return CollarIdentity(pubKey: pubB64, privSeed: privB64, fingerprint: fp)
    }

    public func signingKey() throws -> Curve25519.Signing.PrivateKey {
        let raw = try Base64URL.decode(privSeed)
        guard raw.count == 32 else { throw CollarCryptoError.invalidKeyLength }
        return try Curve25519.Signing.PrivateKey(rawRepresentation: raw)
    }

    public var formattedFingerprint: String {
        CollarCrypto.formatFingerprint(fingerprint)
    }

    /// Signs a '|'-separated statement (invites, membership, auth) with this key.
    public func signStatement(_ statement: String) throws -> String {
        Base64URL.encode(try signingKey().signature(for: Data(statement.utf8)))
    }

    /// `X-Collar-Auth` value proving this key to the relay (fresh for two minutes).
    public func authToken(roomId: String, now: Date = Date()) throws -> String {
        let ts = String(Int64(now.timeIntervalSince1970 * 1000))
        return "\(pubKey).\(ts).\(try signStatement("collar-auth-v1|\(roomId)|\(ts)"))"
    }

    /// Request body redeeming a single-use invite token for this key.
    public func redeemBody(roomId: String, inviteToken: String, now: Date = Date()) throws -> [String: String] {
        let ts = String(Int64(now.timeIntervalSince1970 * 1000))
        let tokenHash = Base64URL.encode(Data(SHA256.hash(data: Data(inviteToken.utf8))))
        let signature = try signStatement("collar-redeem-v1|\(roomId)|\(tokenHash)|\(pubKey)|\(ts)")
        return ["token": inviteToken, "subject": pubKey, "ts": ts, "signature": signature]
    }
}

public struct ParsedRoomLink: Equatable, Sendable {
    public let origin: String
    public let roomId: String
    public let roomSecret: String
    public let ownerFingerprint: String
    public let canonicalURL: String
    public let suggestedName: String?
    /// Single-use invite token from `#secret.ownerFp.token` links (never part of canonicalURL).
    public var inviteToken: String? = nil

    public static func parse(_ raw: String) throws -> ParsedRoomLink {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme, (scheme == "https" || scheme == "http"),
              let host = components.host else {
            throw CollarCryptoError.invalidRoomURL("Enter a valid https:// Collar room link.")
        }

        let path = components.path
        guard let rRange = path.range(of: "/r/", options: .backwards) else {
            throw CollarCryptoError.invalidRoomURL("Room link must contain /r/<roomId>#<secret>.<ownerFingerprint>.")
        }

        let basePath = String(path[..<rRange.lowerBound]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let roomId = String(path[rRange.upperBound...])
        let validId = roomId.range(of: "^[A-Za-z0-9_-]{12,64}$", options: .regularExpression) != nil
        guard validId else {
            throw CollarCryptoError.invalidRoomURL("Invalid Collar room ID format.")
        }

        guard let fragment = components.fragment, !fragment.isEmpty else {
            throw CollarCryptoError.invalidRoomURL("Room link is missing the #secret.ownerFingerprint fragment.")
        }

        let roomSecret: String
        let ownerFingerprint: String
        var suggestedName: String? = nil
        var inviteToken: String? = nil

        if fragment.hasPrefix("pair=") {
            var q = URLComponents()
            q.percentEncodedQuery = fragment
            let pairVal = q.queryItems?.first(where: { $0.name == "pair" })?.value ?? ""
            suggestedName = q.queryItems?.first(where: { $0.name == "name" })?.value
            let parts = pairVal.split(separator: ".").map(String.init)
            guard parts.count >= 2, !parts[0].isEmpty, !parts[1].isEmpty else {
                throw CollarCryptoError.invalidRoomURL("Invalid #pair= fragment.")
            }
            roomSecret = parts[0]
            let pubData = try Base64URL.decode(parts[1])
            guard pubData.count == 32 else { throw CollarCryptoError.invalidKeyLength }
            ownerFingerprint = CollarCrypto.computeFingerprint(rawPubKeyData: pubData)
        } else {
            let parts = fragment.split(separator: ".").map(String.init)
            guard parts.count >= 2, !parts[0].isEmpty, !parts[1].isEmpty else {
                throw CollarCryptoError.invalidRoomURL("Fragment must be #<roomSecret>.<ownerFingerprint>.")
            }
            roomSecret = parts[0]
            ownerFingerprint = parts[1]
            if parts.count >= 3, parts[2].range(of: "^[A-Za-z0-9_-]{22,64}$", options: .regularExpression) != nil {
                inviteToken = parts[2]
            }
        }

        let portSuffix = components.port.map { ":\($0)" } ?? ""
        let pathPrefix = basePath.isEmpty ? "" : "/\(basePath)"
        let origin = "\(scheme)://\(host)\(portSuffix)\(pathPrefix)"
        let canonicalURL = "\(origin)/r/\(roomId)#\(roomSecret).\(ownerFingerprint)"

        return ParsedRoomLink(
            origin: origin,
            roomId: roomId,
            roomSecret: roomSecret,
            ownerFingerprint: ownerFingerprint,
            canonicalURL: canonicalURL,
            suggestedName: suggestedName,
            inviteToken: inviteToken
        )
    }
}

public struct CollarEnvelope: Codable, Sendable {
    public let seq: Int?
    public let id: String
    public let roomId: String?
    public let type: String
    public let ciphertext: String
    public let iv: String
    public let senderPubKey: String
    public let signature: String
    public let notify: Bool
    public let createdAt: Int64?

    public init(
        seq: Int? = nil,
        id: String,
        roomId: String? = nil,
        type: String,
        ciphertext: String,
        iv: String,
        senderPubKey: String,
        signature: String,
        notify: Bool,
        createdAt: Int64? = nil
    ) {
        self.seq = seq
        self.id = id
        self.roomId = roomId
        self.type = type
        self.ciphertext = ciphertext
        self.iv = iv
        self.senderPubKey = senderPubKey
        self.signature = signature
        self.notify = notify
        self.createdAt = createdAt
    }
}

public struct DecryptedEnvelope {
    public let payload: [String: Any]
    public let senderFingerprint: String
    public let envelope: CollarEnvelope
}

public enum CollarCrypto {
    public static func computeFingerprint(rawPubKeyData: Data) -> String {
        let digest = Data(SHA256.hash(data: rawPubKeyData))
        return Base64URL.encode(digest.prefix(12))
    }

    public static func computeFingerprint(pubKeyBase64Url: String) throws -> String {
        let raw = try Base64URL.decode(pubKeyBase64Url)
        guard raw.count == 32 else { throw CollarCryptoError.invalidKeyLength }
        return computeFingerprint(rawPubKeyData: raw)
    }

    public static func formatFingerprint(_ fp: String) -> String {
        var chunks: [String] = []
        var idx = fp.startIndex
        while idx < fp.endIndex {
            let end = fp.index(idx, offsetBy: 4, limitedBy: fp.endIndex) ?? fp.endIndex
            chunks.append(String(fp[idx..<end]))
            idx = end
        }
        return chunks.joined(separator: " ")
    }

    public static func randomBase64URL(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return Base64URL.encode(Data(bytes))
    }

    public static func deriveRoomKey(roomSecret: String, roomId: String) throws -> SymmetricKey {
        let ikmData = try Base64URL.decode(roomSecret)
        let ikm = SymmetricKey(data: ikmData)
        let salt = Data("collar-room-v1:\(roomId)".utf8)
        let info = Data("aes-256-gcm".utf8)
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: salt,
            info: info,
            outputByteCount: 32
        )
    }

    private static func envelopeDigest(roomId: String, iv: String, ciphertext: String) -> Data {
        Data(SHA256.hash(data: Data("\(roomId)\n\(iv)\n\(ciphertext)".utf8)))
    }

    public static func encryptAndSign(
        roomId: String,
        roomSecret: String,
        identity: CollarIdentity,
        payload: [String: Any],
        type: String = "msg",
        notify: Bool = false
    ) throws -> CollarEnvelope {
        let key = try deriveRoomKey(roomSecret: roomSecret, roomId: roomId)
        var ivBytes = [UInt8](repeating: 0, count: 12)
        _ = SecRandomCopyBytes(kSecRandomDefault, 12, &ivBytes)
        let ivData = Data(ivBytes)
        let iv = Base64URL.encode(ivData)

        let aad = Data("\(roomId):\(identity.pubKey):\(iv)".utf8)
        let plaintext = try JSONSerialization.data(withJSONObject: payload, options: [])
        let nonce = try AES.GCM.Nonce(data: ivData)
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: aad)
        var combined = Data()
        combined.append(sealed.ciphertext)
        combined.append(sealed.tag)
        let ciphertext = Base64URL.encode(combined)

        let digest = envelopeDigest(roomId: roomId, iv: iv, ciphertext: ciphertext)
        let privKey = try identity.signingKey()
        let sigData = try privKey.signature(for: digest)
        let signature = Base64URL.encode(sigData)

        return CollarEnvelope(
            id: randomBase64URL(byteCount: 12),
            roomId: roomId,
            type: type,
            ciphertext: ciphertext,
            iv: iv,
            senderPubKey: identity.pubKey,
            signature: signature,
            notify: notify
        )
    }

    public static func verifyAndDecrypt(
        roomId: String,
        roomSecret: String,
        envelope: CollarEnvelope
    ) throws -> DecryptedEnvelope {
        let rawPub = try Base64URL.decode(envelope.senderPubKey)
        let sig = try Base64URL.decode(envelope.signature)
        guard rawPub.count == 32, sig.count == 64 else {
            throw CollarCryptoError.invalidSignature
        }

        let pubKey = try Curve25519.Signing.PublicKey(rawRepresentation: rawPub)
        let digest = envelopeDigest(roomId: roomId, iv: envelope.iv, ciphertext: envelope.ciphertext)
        guard pubKey.isValidSignature(sig, for: digest) else {
            throw CollarCryptoError.invalidSignature
        }

        let key = try deriveRoomKey(roomSecret: roomSecret, roomId: roomId)
        let ivData = try Base64URL.decode(envelope.iv)
        let combined = try Base64URL.decode(envelope.ciphertext)
        guard combined.count >= 16 else {
            throw CollarCryptoError.decryptionFailed
        }

        let ct = combined.prefix(combined.count - 16)
        let tag = combined.suffix(16)
        let nonce = try AES.GCM.Nonce(data: ivData)
        let aad = Data("\(roomId):\(envelope.senderPubKey):\(envelope.iv)".utf8)
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ct, tag: tag)
        let plain = try AES.GCM.open(box, using: key, authenticating: aad)

        guard let obj = try JSONSerialization.jsonObject(with: plain) as? [String: Any] else {
            throw CollarCryptoError.decryptionFailed
        }
        let fp = computeFingerprint(rawPubKeyData: rawPub)
        return DecryptedEnvelope(payload: obj, senderFingerprint: fp, envelope: envelope)
    }
}

public final class ReplayGuard {
    private var seen: [String: Date] = [:]
    private let lock = NSLock()
    private let ttl: TimeInterval

    public init(ttl: TimeInterval = 600) {
        self.ttl = ttl
    }

    /// Returns true if the signature has NOT been seen yet (and records it).
    public func accept(_ signature: String, now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let cutoff = now.addingTimeInterval(-ttl)
        if seen.count > 2000 {
            seen = seen.filter { $0.value > cutoff }
        }
        if let prev = seen[signature], prev > cutoff {
            return false
        }
        seen[signature] = now
        return true
    }
}
