import AppKit
import Combine
import LeashCore
import Sparkle
import SwiftUI

@MainActor
final class LeashAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let manager = LeashManager()
    private var mainWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var statusItem: NSStatusItem?
    private var cancellables = Set<AnyCancellable>()

    private lazy var updaterController = SPUStandardUpdaterController(
        startingUpdater: false,
        updaterDelegate: nil,
        userDriverDelegate: nil
    )
    private lazy var updaterViewModel = UpdaterViewModel(updater: updaterController.updater)

    private var hasSparkleConfigured: Bool {
        guard let feed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String,
              feed.hasPrefix("https://"),
              let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
              !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMainMenu()
        applyPresentationMode(manager.presentationMode)
        manager.onPresentationModeChanged = { [weak self] mode in
            self?.applyPresentationMode(mode)
        }

        if hasSparkleConfigured {
            updaterController.startUpdater()
        }

        showMainWindow()

        manager.$rooms
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.rebuildStatusMenu() }
            .store(in: &cancellables)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first(where: { $0.scheme?.lowercased() == "leash" }) else { return }
        showMainWindow()
        NSApp.activate(ignoringOtherApps: true)
        manager.handleIncomingURL(url)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showMainWindow()
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Keep running in the background/menu bar so joined rooms stay reachable
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        manager.shutdownAll()
    }

    // MARK: - Presentation Mode (Dock Only / Dock & Menu Bar / Menu Bar Only)

    private func applyPresentationMode(_ mode: AppPresentationMode) {
        let policy: NSApplication.ActivationPolicy = mode.showsDockIcon ? .regular : .accessory
        NSApp.setActivationPolicy(policy)
        if mode.showsDockIcon {
            NSApp.activate(ignoringOtherApps: true)
        }

        if mode.showsMenuBarIcon {
            if statusItem == nil {
                let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
                if let button = item.button {
                    button.image = NSImage(systemSymbolName: "link.circle.fill", accessibilityDescription: "Leash")
                    button.image?.isTemplate = true
                }
                statusItem = item
            }
            rebuildStatusMenu()
        } else if let existing = statusItem {
            NSStatusBar.system.removeStatusItem(existing)
            statusItem = nil
        }
    }

    // MARK: - Native macOS App Menu Bar (Leash, File, Edit, View, Window, Help)

    private func buildMainMenu() {
        let mainMenu = NSMenu()

        // 1. Leash (App Menu)
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "Leash")
        appMenu.addItem(withTitle: "About Leash", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        if hasSparkleConfigured {
            let updateItem = NSMenuItem(
                title: "Check for Updates…",
                action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)),
                keyEquivalent: ""
            )
            updateItem.target = updaterController
            appMenu.addItem(updateItem)
        }
        appMenu.addItem(.separator())
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettingsAction), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Leash", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = NSMenuItem(title: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthers)
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit Leash", action: #selector(quitAction), keyEquivalent: "q")
        quitItem.target = self
        appMenu.addItem(quitItem)
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // 2. File
        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        let joinItem = NSMenuItem(title: "Join Room…", action: #selector(joinRoomAction), keyEquivalent: "n")
        joinItem.target = self
        fileMenu.addItem(joinItem)
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        // 3. Edit (standard responder chain so Cmd+C / Cmd+V / Cmd+A work in text fields)
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // 4. View
        let viewMenuItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        let permissionsItem = NSMenuItem(title: "Permissions…", action: #selector(openPermissionsAction), keyEquivalent: "p")
        permissionsItem.keyEquivalentModifierMask = [.command, .shift]
        permissionsItem.target = self
        viewMenu.addItem(permissionsItem)
        viewMenuItem.submenu = viewMenu
        mainMenu.addItem(viewMenuItem)

        // 5. Window
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        let roomsItem = NSMenuItem(title: "Joined Rooms", action: #selector(openWindowAction), keyEquivalent: "1")
        roomsItem.target = self
        windowMenu.addItem(roomsItem)
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)
        NSApp.windowsMenu = windowMenu

        // 6. Help
        let helpMenuItem = NSMenuItem()
        let helpMenu = NSMenu(title: "Help")
        let guideItem = NSMenuItem(title: "Collar Documentation", action: #selector(openCollarDocsAction), keyEquivalent: "?")
        guideItem.target = self
        helpMenu.addItem(guideItem)
        helpMenuItem.submenu = helpMenu
        mainMenu.addItem(helpMenuItem)
        NSApp.helpMenu = helpMenu

        NSApp.mainMenu = mainMenu
    }

    // MARK: - Status Bar Menu

    private func rebuildStatusMenu() {
        guard let statusItem else { return }
        let menu = NSMenu()
        let titleItem = NSMenuItem(
            title: "Leash — \(manager.onlineRoomCount)/\(manager.rooms.count) rooms online",
            action: nil,
            keyEquivalent: ""
        )
        titleItem.isEnabled = false
        menu.addItem(titleItem)
        menu.addItem(.separator())

        let openItem = NSMenuItem(title: "Joined Rooms…", action: #selector(openWindowAction), keyEquivalent: "o")
        openItem.target = self
        menu.addItem(openItem)

        let joinItem = NSMenuItem(title: "Join Room…", action: #selector(joinRoomAction), keyEquivalent: "n")
        joinItem.target = self
        menu.addItem(joinItem)

        if !manager.rooms.isEmpty {
            menu.addItem(.separator())
            for room in manager.rooms {
                let online = manager.connections[room.id]?.state.isOnline == true
                let statusIcon = online ? "●" : "○"
                let rItem = NSMenuItem(title: "\(statusIcon) \(room.label)", action: #selector(openWindowAction), keyEquivalent: "")
                rItem.target = self
                menu.addItem(rItem)
            }
        }

        menu.addItem(.separator())
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettingsAction), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let quitItem = NSMenuItem(title: "Quit Leash", action: #selector(quitAction), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    // MARK: - Windows & Actions

    private func showMainWindow() {
        if let win = mainWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let contentView = MainView(manager: manager)
        let hosting = NSHostingController(rootView: contentView)
        let win = NSWindow(contentViewController: hosting)
        win.title = "Leash"
        win.setContentSize(NSSize(width: 680, height: 480))
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        win.center()
        win.isReleasedWhenClosed = false
        win.delegate = self
        self.mainWindow = win

        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func showSettingsWindow() {
        if let win = settingsWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let updatesSection: AnyView? = hasSparkleConfigured ? AnyView(UpdatesSectionView(viewModel: updaterViewModel)) : nil
        let settingsHeight: CGFloat = updatesSection != nil ? 640 : 520

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: settingsHeight),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = "Leash Settings"
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: SettingsView(manager: manager, updatesSection: updatesSection))
        win.setContentSize(NSSize(width: 540, height: settingsHeight))
        win.center()
        self.settingsWindow = win

        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    @objc private func openWindowAction() {
        showMainWindow()
    }

    @objc private func openSettingsAction() {
        showSettingsWindow()
    }

    @objc private func joinRoomAction() {
        showMainWindow()
        manager.showingJoinRoomSheet = true
    }

    @objc private func openPermissionsAction() {
        manager.permissions.refresh()
        showSettingsWindow()
    }

    @objc private func openCollarDocsAction() {
        if let url = URL(string: "https://github.com/mabino/collar") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quitAction() {
        manager.shutdownAll()
        NSApp.terminate(nil)
    }
}

@main
struct LeashEntry {
    static func main() {
        let app = NSApplication.shared
        let delegate = LeashAppDelegate()
        app.delegate = delegate
        app.run()
    }
}
