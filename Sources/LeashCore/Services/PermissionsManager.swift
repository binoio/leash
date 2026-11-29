import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

@MainActor
public final class PermissionsManager: ObservableObject {
    @Published public private(set) var screenRecordingGranted: Bool = false
    @Published public private(set) var accessibilityGranted: Bool = false
    @Published public private(set) var screenRecordingRequestedThisSession: Bool = false

    private var timer: Timer?
    private var appActiveObserver: NSObjectProtocol?
    private var axObserver: NSObjectProtocol?

    public init() {
        refresh()
    }

    public func startMonitoring() {
        refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
            }
        }

        if appActiveObserver == nil {
            appActiveObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.refresh()
                }
            }
        }

        if axObserver == nil {
            axObserver = DistributedNotificationCenter.default().addObserver(
                forName: NSNotification.Name("com.apple.accessibility.api"),
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    // Brief delay so TCC database flushes before AXIsProcessTrusted()
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    self?.refresh()
                }
            }
        }
    }

    public func stopMonitoring() {
        timer?.invalidate()
        timer = nil
        if let obs = appActiveObserver {
            NotificationCenter.default.removeObserver(obs)
            appActiveObserver = nil
        }
        if let obs = axObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
            axObserver = nil
        }
    }

    /// Non-prompting check of current macOS TCC grants.
    /// Never calls SCShareableContent here, as that triggers the system Screen Recording dialog.
    public func refresh() {
        let ax = AXIsProcessTrusted()
        if ax != accessibilityGranted {
            accessibilityGranted = ax
        }

        let screen = CGPreflightScreenCaptureAccess()
        if screen != screenRecordingGranted {
            screenRecordingGranted = screen
        }
    }

    public func requestScreenRecording() {
        screenRecordingRequestedThisSession = true
        _ = CGRequestScreenCaptureAccess()
        openScreenRecordingSettings()
        refresh()
    }

    public func requestAccessibility() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        openAccessibilitySettings()
        refresh()
    }

    public func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    public func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    public func relaunchApp() {
        let bundlePath = Bundle.main.bundlePath
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-n", bundlePath]
        try? proc.run()
        NSApp.terminate(nil)
    }
}
