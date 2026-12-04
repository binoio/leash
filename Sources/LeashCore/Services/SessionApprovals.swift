import Foundation

/// Tracks which sender keys the local user approved for one running session.
/// Viewing a session never needs approval; sending input does, unless
/// auto-approve is on. Approval belongs to a sender key, not to the session,
/// so a second device attaching to a running session is asked about separately.
struct SessionApprovals {
    enum Decision: Equatable {
        case allow
        case deny
        case ask
        case pending
    }

    private var approved: Set<String> = []
    private var denied: Set<String> = []
    private var asking: Set<String> = []

    func decide(sender: String, autoApprove: Bool) -> Decision {
        if autoApprove || approved.contains(sender) { return .allow }
        if denied.contains(sender) { return .deny }
        if asking.contains(sender) { return .pending }
        return .ask
    }

    mutating func beginAsking(_ sender: String) { asking.insert(sender) }

    mutating func record(_ sender: String, approved allow: Bool) {
        asking.remove(sender)
        if allow {
            approved.insert(sender)
            denied.remove(sender)
        } else {
            denied.insert(sender)
            approved.remove(sender)
        }
    }

    /// Called when auto-approve is turned off: every sender must be asked again.
    mutating func revokeAll() {
        approved.removeAll()
        denied.removeAll()
    }
}
