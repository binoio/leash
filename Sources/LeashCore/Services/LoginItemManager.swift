import Foundation
import ServiceManagement

/// Wraps `SMAppService.mainApp` for "Launch at login". The registration lives in
/// macOS (System Settings → Login Items), so it is not persisted in config.json and
/// is disabled until the user turns it on.
@MainActor
public final class LoginItemManager: ObservableObject {
    @Published public private(set) var status: SMAppService.Status
    @Published public private(set) var lastError: String?

    private let service: SMAppService

    public init(service: SMAppService = .mainApp) {
        self.service = service
        self.status = service.status
    }

    /// On, or registered but waiting for the user to approve it in System Settings.
    public var isEnabled: Bool { status == .enabled || status == .requiresApproval }
    public var requiresApproval: Bool { status == .requiresApproval }

    public func refresh() {
        status = service.status
    }

    public func setEnabled(_ enabled: Bool) {
        lastError = nil
        do {
            if enabled {
                if service.status != .enabled { try service.register() }
            } else if service.status != .notRegistered {
                try service.unregister()
            }
        } catch {
            lastError = "Couldn't \(enabled ? "enable" : "disable") launch at login: \(error.localizedDescription)"
        }
        refresh()
    }

    public func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
