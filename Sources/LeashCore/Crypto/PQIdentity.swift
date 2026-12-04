import CryptoKit
import Foundation

/// Version-2 (post-quantum hybrid) identities: Ed25519 + ML-DSA-65 (FIPS 204).
///
/// The pair is named by kid = base64url(SHA-256("collar-kid-v2" || ed25519 || ml-dsa-65)),
/// which Collar links pin for the owner and statements use as the subject. Every v2
/// signature carries both halves and both must verify. ML-DSA-65 comes from CryptoKit,
/// which provides it on macOS 26 and later; older systems keep working in v1 rooms.
public enum PQ {
    public static let publicKeyLength = 1952
    public static let signatureLength = 3309

    public static var isSupported: Bool {
        if #available(macOS 26, *) { return true }
        return false
    }

    /// True for a 43-character v2 kid (v1 fingerprints are 16 characters).
    public static func isKid(_ value: String) -> Bool {
        value.count == 43 && value.range(of: "^[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil
    }

    public static func kid(edPub: String, pqPub: String) throws -> String {
        let ed = try Base64URL.decode(edPub)
        let pq = try Base64URL.decode(pqPub)
        guard ed.count == 32, pq.count == publicKeyLength else { throw CollarCryptoError.invalidKeyLength }
        var hasher = SHA256()
        hasher.update(data: Data("collar-kid-v2".utf8))
        hasher.update(data: ed)
        hasher.update(data: pq)
        return Base64URL.encode(Data(hasher.finalize()))
    }

    public static func verify(pqPub: String, signature: String, data: Data) -> Bool {
        guard #available(macOS 26, *),
              let pub = try? Base64URL.decode(pqPub), pub.count == publicKeyLength,
              let sig = try? Base64URL.decode(signature), sig.count == signatureLength,
              let key = try? MLDSA65.PublicKey(rawRepresentation: pub) else { return false }
        return key.isValidSignature(sig, for: data)
    }

    /// Verifies both halves of a hybrid signature with keys (ed, pq).
    public static func verifyHybrid(ed: String, pq: String, signature: String, pqSignature: String?, data: Data) -> Bool {
        guard let pqSignature,
              let edRaw = try? Base64URL.decode(ed), edRaw.count == 32,
              let edSig = try? Base64URL.decode(signature),
              let edKey = try? Curve25519.Signing.PublicKey(rawRepresentation: edRaw),
              edKey.isValidSignature(edSig, for: data) else { return false }
        return verify(pqPub: pq, signature: pqSignature, data: data)
    }

    static let unsupportedMessage = "This Collar room uses post-quantum keys, which need macOS 26 or later."
}

extension CollarIdentity {
    /// True for a post-quantum hybrid identity.
    public var isV2: Bool { pqSeed != nil && pqPub != nil && kid != nil }

    /// The id other parties use for this identity: kid (v2) or Ed25519 key (v1).
    public var id: String { kid ?? pubKey }

    /// A new Ed25519 + ML-DSA-65 identity (macOS 26+).
    public static func generateV2() throws -> CollarIdentity {
        guard #available(macOS 26, *) else { throw CollarCryptoError.invalidRoomURL(PQ.unsupportedMessage) }
        let ed = CollarIdentity.generate()
        let pqKey = try MLDSA65.PrivateKey()
        let pqPub = Base64URL.encode(pqKey.publicKey.rawRepresentation)
        let kid = try PQ.kid(edPub: ed.pubKey, pqPub: pqPub)
        return CollarIdentity(pubKey: ed.pubKey, privSeed: ed.privSeed, fingerprint: kid,
                              pqSeed: Base64URL.encode(pqKey.seedRepresentation), pqPub: pqPub, kid: kid)
    }

    func pqSign(_ data: Data) throws -> String {
        guard #available(macOS 26, *) else { throw CollarCryptoError.invalidRoomURL(PQ.unsupportedMessage) }
        guard let pqSeed, let pqPub else { throw CollarCryptoError.invalidKeyLength }
        let key = try MLDSA65.PrivateKey(seedRepresentation: Base64URL.decode(pqSeed),
                                         publicKey: MLDSA65.PublicKey(rawRepresentation: Base64URL.decode(pqPub)))
        return Base64URL.encode(try key.signature(for: data))
    }

    /// Ed25519 signature, plus ML-DSA-65 for v2 identities.
    public func hybridSign(_ data: Data) throws -> (signature: String, pqSignature: String?) {
        let signature = Base64URL.encode(try signingKey().signature(for: data))
        return (signature, isV2 ? try pqSign(data) : nil)
    }

    /// Fields for a hybrid-signed statement body: statement, signature and (v2) pqSignature.
    public func signedBody(_ statement: String) throws -> [String: String] {
        let sig = try hybridSign(Data(statement.utf8))
        var body = ["statement": statement, "signature": sig.signature]
        if let pq = sig.pqSignature { body["pqSignature"] = pq }
        return body
    }

    /// Self-signed registration of this identity's public keys with a room's relay.
    public func keyRegistrationBody(roomId: String, now: Date = Date()) throws -> [String: String] {
        guard isV2, let kid, let pqPub else { throw CollarCryptoError.invalidKeyLength }
        let ts = String(Int64(now.timeIntervalSince1970 * 1000))
        let sig = try hybridSign(Data("collar-key-v2|\(roomId)|\(kid)|\(ts)".utf8))
        return ["ed": pubKey, "pq": pqPub, "ts": ts, "signature": sig.signature, "pqSignature": sig.pqSignature ?? ""]
    }
}
