import CryptoKit
import Foundation

struct DeviceAccessSnapshot: Decodable {
    struct Record: Decodable {
        let statement: String
        let signature: String
        var pqSignature: String? = nil
    }
    let owner: String
    /// v2 rooms: the owner's ML-DSA-65 key; both halves of every grant must verify.
    var ownerPq: String? = nil
    let records: [Record]

    func permits(room: String, ownerFingerprint: String, subject: String, grantID: String,
                 signedAt: Double, now: Double) -> Bool {
        let v2 = PQ.isKid(ownerFingerprint)
        let ownerCheck = v2 ? ownerPq.flatMap { try? PQ.kid(edPub: owner, pqPub: $0) }
            : (try? Base64URL.decode(owner)).map { CollarCrypto.computeFingerprint(rawPubKeyData: $0) }
        guard records.count == 1, ownerCheck == ownerFingerprint, let raw = try? Base64URL.decode(owner),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else { return false }
        let record = records[0]
        let f = record.statement.components(separatedBy: "|")
        guard f.count == 8, f[0] == "collar-access-v1", f[1] == room, f[2] == subject,
              let revision = Int(f[3]), revision > 0, let issued = Int64(f[4]),
              let expires = Int64(f[5]), f[6] == "operator", f[7] == grantID,
              Double(issued) <= now, Double(issued) <= signedAt,
              expires == 0 || now < Double(expires),
              let signature = try? Base64URL.decode(record.signature) else { return false }
        guard key.isValidSignature(signature, for: Data(record.statement.utf8)) else { return false }
        if v2 {
            guard let ownerPq, let pqSignature = record.pqSignature else { return false }
            return PQ.verify(pqPub: ownerPq, signature: pqSignature, data: Data(record.statement.utf8))
        }
        return true
    }
}
