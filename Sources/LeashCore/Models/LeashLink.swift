import Foundation

/// A `leash://join?room=<guest link>` request opened from Collar's Connect Leash button.
///
/// Any web page can open a `leash://` URL, so a link never joins anything by itself:
/// it only pre-fills the Join sheet, with every capability off, for the person at the
/// Mac to review. Links carry the guest link only; owner pairing links are refused so
/// the owner private key is never routed through Leash.
public struct LeashJoinLink: Equatable, Sendable {
    public let room: ParsedRoomLink
    /// Host (and port) of the relay, shown so the person can check it before joining.
    public let relayHost: String
    /// Room name shown in Collar, if the link carried one (display only).
    public let roomName: String?

    public static func parse(_ url: URL) throws -> LeashJoinLink {
        guard url.scheme?.lowercased() == "leash" else {
            throw CollarCryptoError.invalidRoomURL("Not a leash:// link.")
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard url.host?.lowercased() == "join",
              let raw = items.first(where: { $0.name == "room" })?.value,
              !raw.isEmpty else {
            throw CollarCryptoError.invalidRoomURL("This Leash link has no room. Use Connect Leash in the Collar room menu.")
        }
        guard let inner = URLComponents(string: raw), let host = inner.host else {
            throw CollarCryptoError.invalidRoomURL("This Leash link has an invalid room link.")
        }
        if inner.fragment?.hasPrefix("pair=") == true {
            throw CollarCryptoError.invalidRoomURL("Leash links must not carry an owner pairing link. Use Connect Leash in the Collar room menu.")
        }
        let loopback = ["localhost", "127.0.0.1", "::1"].contains(host.lowercased())
        guard inner.scheme == "https" || (inner.scheme == "http" && loopback) else {
            throw CollarCryptoError.invalidRoomURL("Leash links must point to an https:// Collar relay.")
        }
        let parsed = try ParsedRoomLink.parse(raw)
        let relayHost = inner.port.map { "\(host):\($0)" } ?? host
        let name = items.first(where: { $0.name == "name" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .filter { !$0.isNewline }
        let roomName = name.flatMap { $0.isEmpty ? nil : String($0.prefix(64)) }
        return LeashJoinLink(room: parsed, relayHost: relayHost, roomName: roomName)
    }
}
