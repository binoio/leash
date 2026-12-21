import SwiftUI

public struct SettingsView: View {
    @ObservedObject public var manager: LeashManager
    @ObservedObject public var permissions: PermissionsManager
    @ObservedObject public var loginItem: LoginItemManager
    private let updatesSection: AnyView?

    public init(manager: LeashManager, updatesSection: AnyView? = nil) {
        self.manager = manager
        self.permissions = manager.permissions
        self.loginItem = manager.loginItem
        self.updatesSection = updatesSection
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            ConfigurationWarning(manager: manager)
            Form {
                Section("General") {
                    Toggle("Launch Leash at login", isOn: launchAtLoginBinding)
                    if loginItem.requiresApproval {
                        HStack(spacing: 8) {
                            Text("Allow Leash in System Settings → General → Login Items.")
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Spacer()
                            Button("Open Login Items") { loginItem.openSystemSettings() }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                    } else if let error = loginItem.lastError {
                        Text(error).font(.caption).foregroundStyle(.red)
                    } else {
                        Text("Rooms marked Auto-Join connect automatically whenever Leash launches.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Appearance") {
                    Toggle("Show menu bar item", isOn: showMenuBarBinding)
                    Toggle("Show Dock Icon", isOn: showDockIconBinding)
                    if !manager.presentationMode.showsDockIcon {
                        Text("Leash will remain available from the menu bar extra while the Dock icon is hidden.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Power") {
                    Toggle("Keep Mac awake while joined to a room", isOn: keepAwakeBinding)
                    Text(
                        manager.isKeepingMacAwake
                            ? "Active — preventing idle system sleep while connected."
                            : "Prevents idle system sleep while Leash is connected to one or more rooms."
                    )
                    .font(.caption)
                    .foregroundStyle(manager.isKeepingMacAwake ? .green : .secondary)
                }

                Section {
                    PermissionRowView(
                        title: "Screen Recording",
                        detail: "Stream encrypted display frames for Remote Screen Share.",
                        granted: permissions.screenRecordingGranted,
                        onRequest: { permissions.requestScreenRecording() }
                    )
                    PermissionRowView(
                        title: "Accessibility",
                        detail: "Allow owner mouse and keyboard input during Remote Screen Control.",
                        granted: permissions.accessibilityGranted,
                        onRequest: { permissions.requestAccessibility() }
                    )

                    if permissions.screenRecordingRequestedThisSession && !permissions.screenRecordingGranted {
                        HStack(spacing: 8) {
                            Text("macOS may require relaunching Leash after enabling Screen Recording.")
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Spacer()
                            Button("Relaunch Leash") {
                                permissions.relaunchApp()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                } header: {
                    HStack {
                        Text("Permissions")
                        Spacer()
                        Button("Refresh") {
                            permissions.refresh()
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                } footer: {
                    Text("Permissions are granted directly to Leash.app. Remote Terminal works without either grant.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let updatesSection {
                    updatesSection
                }
            }
            .disabled(manager.loadError != nil)
            .formStyle(.grouped)
        }
        .padding(24)
        .frame(width: 520, height: updatesSection != nil ? 720 : 600)
        .onAppear {
            permissions.startMonitoring()
            loginItem.refresh()
        }
    }

    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { loginItem.isEnabled },
            set: { loginItem.setEnabled($0) }
        )
    }

    private var keepAwakeBinding: Binding<Bool> {
        Binding(
            get: { manager.keepAwakeWhenJoined },
            set: { manager.setKeepAwakeWhenJoined($0) }
        )
    }

    private var showMenuBarBinding: Binding<Bool> {
        Binding(
            get: { manager.presentationMode.showsMenuBarIcon },
            set: { show in
                if show {
                    manager.setPresentationMode(manager.presentationMode.showsDockIcon ? .dockAndMenuBar : .menuBarOnly)
                } else {
                    manager.setPresentationMode(.dockOnly)
                }
            }
        )
    }

    private var showDockIconBinding: Binding<Bool> {
        Binding(
            get: { manager.presentationMode.showsDockIcon },
            set: { show in
                if show {
                    manager.setPresentationMode(manager.presentationMode.showsMenuBarIcon ? .dockAndMenuBar : .dockOnly)
                } else {
                    manager.setPresentationMode(.menuBarOnly)
                }
            }
        )
    }
}

public struct PermissionRowView: View {
    public let title: String
    public let detail: String
    public let granted: Bool
    public let onRequest: () -> Void

    public var body: some View {
        HStack(spacing: 12) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(granted ? .green : .orange)
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.medium))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if granted {
                Text("Granted")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.green)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.green.opacity(0.14), in: Capsule())
            } else {
                Button("Grant…", action: onRequest)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(.vertical, 2)
    }
}

public struct FirstLaunchPermissionsSheet: View {
    @ObservedObject public var manager: LeashManager
    @ObservedObject public var permissions: PermissionsManager
    @Environment(\.dismiss) private var dismiss

    public init(manager: LeashManager) {
        self.manager = manager
        self.permissions = manager.permissions
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 32))
                    .foregroundStyle(.cyan)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Welcome to Leash")
                        .font(.title3.weight(.semibold))
                    Text("Grant macOS permissions to enable Remote Screen Share and Control.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            GroupBox {
                VStack(spacing: 10) {
                    PermissionRowView(
                        title: "Screen Recording",
                        detail: "Stream encrypted screen frames when an authorized room owner requests Screen Share.",
                        granted: permissions.screenRecordingGranted,
                        onRequest: { permissions.requestScreenRecording() }
                    )
                    Divider()
                    PermissionRowView(
                        title: "Accessibility",
                        detail: "Allow owner mouse and keyboard control during interactive Screen Share.",
                        granted: permissions.accessibilityGranted,
                        onRequest: { permissions.requestAccessibility() }
                    )
                }
                .padding(6)
            }

            Text("You can change or grant these anytime in Leash → Settings…. Remote Terminal works without either grant.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if permissions.screenRecordingRequestedThisSession && !permissions.screenRecordingGranted {
                HStack(spacing: 8) {
                    Text("macOS may require relaunching Leash after enabling Screen Recording.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Relaunch Leash") {
                        permissions.relaunchApp()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            HStack {
                Button("Refresh") {
                    permissions.refresh()
                }
                Spacer()
                Button("Skip for Now") {
                    manager.completeOnboarding()
                    dismiss()
                }
                Button("Continue") {
                    manager.completeOnboarding()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 500)
        .onAppear {
            permissions.startMonitoring()
        }
    }
}
