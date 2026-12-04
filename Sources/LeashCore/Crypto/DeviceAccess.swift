import CryptoKit
import Foundation

struct DeviceAccessSnapshot: Decodable {
    struct Record: Decodable {
        let statement: String
        let signature: String
    }
    let owner: String
    let records: [Record]

    func permits(room: String, ownerFingerprint: String, subject: String, grantID: String,
                 signedAt: Double, now: Double) -> Bool {
        guard records.count == 1, let raw = try? Base64URL.decode(owner),
              CollarCrypto.computeFingerprint(rawPubKeyData: raw) == ownerFingerprint,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else { return false }
        let record = records[0]
        let f = record.statement.components(separatedBy: "|")
        guard f.count == 8, f[0] == "collar-access-v1", f[1] == room, f[2] == subject,
              let revision = Int(f[3]), revision > 0, let issued = Int64(f[4]),
              let expires = Int64(f[5]), f[6] == "operator", f[7] == grantID,
              Double(issued) <= now, Double(issued) <= signedAt,
              expires == 0 || now < Double(expires),
              let signature = try? Base64URL.decode(record.signature) else { return false }
        return key.isValidSignature(signature, for: Data(record.statement.utf8))
    }
}
