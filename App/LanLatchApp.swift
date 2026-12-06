import AppKit
import SwiftUI
import LanLatchCore
import LanLatchSystem

@main
struct LanLatchApp: App {
    @State private var model = Self.makeModel()

    /// Debug snapshot and update self-test runs never start the real engine (no mounting while rendering).
    private static func makeModel() -> AppModel {
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        if env["LANLATCH_SNAPSHOT"] != nil || env["LANLATCH_UPDATE_SELFTEST"] != nil {
            return AppModel(startEngine: false, demo: env["LANLATCH_SNAPSHOT"] != nil)
        }
        #endif
        return AppModel()
    }

    init() {
        #if DEBUG
        if let dir = ProcessInfo.processInfo.environment["LANLATCH_SNAPSHOT"] { DebugSnapshot.schedule(into: dir) }
        if ProcessInfo.processInfo.environment["LANLATCH_UPDATE_SELFTEST"] != nil { DebugSnapshot.scheduleUpdateTest() }
        #endif
        Self.raiseOpenFileLimit()
        SettingsActivation.installCloseObserver()
    }

    /// GUI apps start with a 256 open-file limit; discovery and mounts need more (each probe uses sockets
    /// and a DNS-service connection), or connections fail with "Too many open files".
    private static func raiseOpenFileLimit() {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return }
        let wanted = min(rlim_t(4096), limit.rlim_max)
        guard limit.rlim_cur < wanted else { return }
        limit.rlim_cur = wanted
        setrlimit(RLIMIT_NOFILE, &limit)
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(model: model)
        } label: {
            MenuBarIcon(model: model)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(model: model)
        }
    }
}

/// The app shows a Dock icon only while the Settings window is open (it is `LSUIElement` otherwise).
@MainActor
enum SettingsActivation {
    private static var closeObserver: NSObjectProtocol?

    static func open(_ openSettings: OpenSettingsAction, model: AppModel) {
        model.refreshLaunchAtLogin()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        openSettings()
    }

    /// Restores `.accessory` when the Settings window closes. Call once at app start.
    static func installCloseObserver() {
        guard closeObserver == nil else { return }
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: nil, queue: .main) { note in
            let window = note.object as? NSWindow
            MainActor.assumeIsolated {
                let identifier = window?.identifier?.rawValue ?? ""
                guard identifier.localizedCaseInsensitiveContains("settings") else { return }
                _ = NSApp.setActivationPolicy(.accessory)
            }
        }
    }
}
