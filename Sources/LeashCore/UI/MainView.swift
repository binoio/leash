import AppKit
import SwiftUI

public struct MainView: View {
    @ObservedObject public var manager: LeashManager
    @State private var showingOnboarding = false

    public init(manager: LeashManager) {
        self.manager = manager
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar.disabled(manager.loadError != nil)
            Divider()
            ConfigurationWarning(manager: manager)
            ScrollView {
                if manager.loadError == nil {
                    roomsSection.padding(20)
                }
            }
        }
        .frame(minWidth: 620, minHeight: 420)
        .sheet(isPresented: $manager.showingJoinRoomSheet, onDismiss: {
            manager.pendingJoinLink = nil
            manager.linkErrorMessage = nil
        }) {
            JoinRoomSheet(manager: manager)
        }
        .sheet(isPresented: $showingOnboarding) {
            FirstLaunchPermissionsSheet(manager: manager)
        }
        .onAppear {
            manager.permissions.refresh()
            if manager.shouldShowFirstLaunchPermissions {
                showingOnboarding = true
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "link.circle.fill")
                .font(.system(size: 24))
                .foregroundStyle(.cyan)
            VStack(alignment: .leading, spacing: 2) {
                Text("Joined Rooms")
                    .font(.title3.weight(.semibold))
                Text("\(manager.onlineRoomCount) of \(manager.rooms.count) connected")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                manager.showingJoinRoomSheet = true
            } label: {
                Label("Join Room", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial)
    }

    private var roomsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            if manager.rooms.isEmpty {
                GroupBox {
                    VStack(spacing: 10) {
                        Image(systemName: "desktopcomputer")
                            .font(.system(size: 32))
                            .foregroundStyle(.secondary)
                        Text("No Collar rooms joined yet")
                            .font(.subheadline.weight(.medium))
                        Text("Join one or more Collar rooms to make this Mac's Terminal and Screen available on demand—even without an active AI agent.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 420)
                        Button {
                            manager.showingJoinRoomSheet = true
                        } label: {
                            Label("Join a Room", systemImage: "plus")
                        }
                        .buttonStyle(.borderedProminent)
                        .padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
                }
            } else {
                ForEach(manager.rooms) { room in
                    if let conn = manager.connections[room.id] {
                        RoomCardView(manager: manager, connection: conn)
                            .opacity(manager.fadingRoomIDs.contains(room.id) ? 0 : 1)
                            .animation(.easeIn(duration: LeashManager.closedRoomFadeSeconds)
                                .delay(0.5), value: manager.fadingRoomIDs.contains(room.id))
                            .transition(.opacity)
                    }
                }
                .animation(.easeInOut(duration: 0.3), value: manager.rooms.map(\.id))
            }
        }
    }
}

struct ConfigurationWarning: View {
    @ObservedObject var manager: LeashManager

    var body: some View {
        if let message = manager.loadError.map({ "Leash couldn’t load your rooms. " + $0.localizedDescription }) ?? manager.saveError {
            HStack {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                if manager.loadError != nil {
                    Button("Retry") { manager.retryLoad() }
                }
            }
            .padding()
        }
    }
}

private struct RoomCardView: View {
    @ObservedObject var manager: LeashManager
    @ObservedObject var connection: RoomConnection

    private var dotColor: Color {
        switch connection.state {
        case .connected: return .green
        case .connecting: return .orange
        case .disconnected: return .gray
        case .roomClosed, .kicked, .error: return .red
        case .needsInvite: return .orange
        }
    }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 10, height: 10)
                        .padding(.top, 5)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text(connection.config.label)
                                .font(.headline)
                            Text(connection.state.label)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if connection.terminalActive {
                                badge("Terminal Live", color: .cyan)
                            }
                            if connection.screenActive {
                                badge("Screen Live", color: .orange)
                            }
                        }
                        Text("\(connection.config.hostName) · \(connection.config.origin) · Owner \(CollarCrypto.formatFingerprint(connection.config.ownerFingerprint))")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer()

                    HStack(spacing: 6) {
                        if connection.terminalActive || connection.screenActive {
                            Button("Stop Active") {
                                manager.stopSessions(roomId: connection.config.id)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .tint(.orange)
                        }
                        if connection.state.isOnline || connection.state == .connecting {
                            Button("Disconnect") {
                                manager.disconnect(roomId: connection.config.id)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        } else {
                            Button("Connect") {
                                manager.connect(roomId: connection.config.id)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }
                }

                Divider()

                HStack(spacing: 18) {
                    Toggle("Terminal", isOn: binding(\.allowTerminal))
                    Toggle("Screen", isOn: binding(\.allowScreen))
                    Toggle("Interactive Control", isOn: binding(\.allowInteractiveControl))
                    Toggle("Auto-Approve Authorized Devices", isOn: binding(\.autoApproveRemoteControl))
                    Toggle("Auto-Join", isOn: binding(\.autoJoin))
                        .help("Connect to this room automatically when Leash launches")
                    Toggle("Terminal Alerts", isOn: binding(\.notifyTerminalAlerts))
                        .help("Send Web Push alerts when a terminal program emits OSC 7501 blocked/error or OSC 9/777 notifications")
                    Spacer()
                    Button {
                        if let url = URL(string: connection.config.canonicalURL) {
                            NSWorkspace.shared.open(url)
                        }
                    } label: {
                        Image(systemName: "safari")
                    }
                    .buttonStyle(.borderless)
                    .help("Open room in browser")

                    Button(role: .destructive) {
                        manager.leaveAndRemove(roomId: connection.config.id)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help("Leave and remove room")
                }
                .toggleStyle(.checkbox)
                .font(.caption)
            }
            .padding(6)
        }
    }

    private func binding(_ keyPath: WritableKeyPath<JoinedRoomConfig, Bool>) -> Binding<Bool> {
        Binding(
            get: { connection.config[keyPath: keyPath] },
            set: { newValue in
                var copy = connection.config
                copy[keyPath: keyPath] = newValue
                manager.updateRoom(copy)
            }
        )
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.16), in: Capsule())
    }
}

private struct JoinRoomSheet: View {
    @ObservedObject var manager: LeashManager
    @Environment(\.dismiss) private var dismiss

    @State private var roomURL: String = ""
    @State private var label: String = ""
    @State private var hostName: String = LeashManager.defaultHostName
    @State private var allowTerminal: Bool = true
    @State private var allowScreen: Bool = true
    @State private var allowInteractiveControl: Bool = true
    @State private var autoApproveRemoteControl: Bool = true
    @State private var autoJoin: Bool = false
    @State private var notifyTerminalAlerts: Bool = false
    @State private var errorMessage: String?
    @State private var joining = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Join Collar Room")
                .font(.title3.weight(.semibold))

            Text("Paste a Collar room link (e.g. https://collar.example.com/r/…#secret.ownerFingerprint). The owner and devices approved by the owner can use the sessions you enable.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if let linkError = manager.linkErrorMessage {
                Label(linkError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if let link = manager.pendingJoinLink {
                GroupBox {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Opened from a Connect Leash link", systemImage: "link")
                            .font(.caption.weight(.semibold))
                        LabeledContent("Relay", value: link.relayHost)
                        LabeledContent("Room", value: link.roomName ?? link.room.suggestedName ?? link.room.roomId)
                        LabeledContent("Owner key", value: CollarCrypto.formatFingerprint(link.room.ownerFingerprint))
                        if link.room.inviteToken != nil {
                            LabeledContent("Access", value: "Single-use invite")
                        }
                        Text(alreadyJoined
                             ? "This Mac has already joined this room. Connect keeps its current settings."
                             : "Only join rooms you own or trust. Whoever owns this room, and devices they approve, can use what you turn on below. Everything starts off.")
                            .foregroundStyle(alreadyJoined ? Color.secondary : Color.orange)
                    }
                    .font(.caption)
                    .padding(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Room Link").font(.caption.weight(.medium))
                TextField("https://collar.example.com/r/…#…", text: $roomURL)
                    .textFieldStyle(.roundedBorder)
            }

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Room Label (optional)").font(.caption.weight(.medium))
                    TextField("Workstation", text: $label)
                        .textFieldStyle(.roundedBorder)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Host Name in Room").font(.caption.weight(.medium))
                    TextField("Leash (Mac)", text: $hostName)
                        .textFieldStyle(.roundedBorder)
                }
            }

            if !alreadyJoined {
            GroupBox("Capabilities & Control") {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Allow Remote Terminal (native PTY shell)", isOn: $allowTerminal)
                    Toggle("Allow Remote Screen Share (ScreenCaptureKit)", isOn: $allowScreen)
                    Toggle("Allow Interactive Remote Control (authorized keyboard & pointer)", isOn: $allowInteractiveControl)
                    Toggle("Auto-approve remote control requests from authorized devices", isOn: $autoApproveRemoteControl)
                    Toggle("Auto-join this room when Leash launches", isOn: $autoJoin)
                    Toggle("Push terminal status alerts (OSC 7501 / 9 / 777)", isOn: $notifyTerminalAlerts)
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(joining ? "Joining…" : (alreadyJoined ? "Connect" : "Join Room")) {
                    if alreadyJoined, let link = manager.pendingJoinLink {
                        joining = true
                        Task { @MainActor in
                            defer { joining = false }
                            do {
                                try await manager.rejoin(link: link)
                                dismiss()
                            } catch {
                                errorMessage = error.localizedDescription
                            }
                        }
                        return
                    }
                    joining = true
                    Task { @MainActor in
                    defer { joining = false }
                    do {
                        try await manager.joinRoom(
                            rawURL: roomURL,
                            label: label,
                            hostName: hostName,
                            allowTerminal: allowTerminal,
                            allowScreen: allowScreen,
                            allowInteractiveControl: allowInteractiveControl,
                            autoApproveRemoteControl: autoApproveRemoteControl,
                            autoJoin: autoJoin,
                            notifyTerminalAlerts: notifyTerminalAlerts
                        )
                        dismiss()
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                    }
                }
                .disabled(joining)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(roomURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear(perform: applyPendingLink)
        .onChange(of: manager.pendingJoinLink) { _, _ in applyPendingLink() }
    }

    private var alreadyJoined: Bool {
        guard let link = manager.pendingJoinLink else { return false }
        return manager.isJoined(roomId: link.room.roomId)
    }

    /// A link pre-fills the room but switches every capability off: the person at
    /// the Mac turns on only what they want.
    private func applyPendingLink() {
        guard let link = manager.pendingJoinLink else { return }
        roomURL = link.room.canonicalURL + (link.room.inviteToken.map { ".\($0)" } ?? "")
        if let name = link.roomName ?? link.room.suggestedName { label = name }
        allowTerminal = false
        allowScreen = false
        allowInteractiveControl = false
        autoApproveRemoteControl = false
        autoJoin = false
        notifyTerminalAlerts = false
        errorMessage = nil
    }
}
