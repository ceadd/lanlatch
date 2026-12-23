#if DEBUG
import AppKit
import SwiftUI
import LanLatchCore
import LanLatchSystem

/// Debug builds only: `LANLATCH_SNAPSHOT=<dir>` renders the Settings pages and the menu offscreen (light and
/// dark) to PNGs and quits, so the layout can be checked without capturing the screen. It uses made-up demo
/// servers, never the saved ones, so the images can go in the README. The engine never starts.
@MainActor
enum DebugSnapshot {
    static func schedule(into dir: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            MainActor.assumeIsolated { run(into: dir) }
        }
    }

    /// `LANLATCH_UPDATE_SELFTEST=1` (with `LANLATCH_RELEASES_URL`): check, download, install and relaunch.
    static func scheduleUpdateTest() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            MainActor.assumeIsolated {
                let model = AppModel(startEngine: false)
                Task {
                    await model.checkForUpdates()
                    FileHandle.standardError.write(Data("update check: \(model.updateState)\n".utf8))
                    await model.installUpdate()
                    FileHandle.standardError.write(Data("install: \(model.updateState)\n".utf8))
                    exit(1)
                }
            }
        }
    }

    /// Every page is drawn from `DemoData`, never the saved servers, so the images are safe to publish.
    private static func run(into dir: String) {
        FileHandle.standardError.write(Data("snapshot start\n".utf8))
        let suite = "LanLatchDemo"
        UserDefaults().removePersistentDomain(forName: suite)
        let model = AppModel(defaults: UserDefaults(suiteName: suite)!, startEngine: false, demo: true)
        DemoData.fill(model)
        let out = URL(fileURLWithPath: dir)
        let pages: [(String, SettingsView.Item)] = [
            ("server", .server(DemoData.studioID)), ("general", .general), ("activity", .activity),
        ]
        for (suffix, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            for (name, item) in pages {
                render(SettingsView(model: model, initialSelection: item), size: NSSize(width: 900, height: 720),
                       appearance: appearance, to: out.appendingPathComponent("settings-\(name)-\(suffix).png"))
            }
            render(MenuBarView(model: model), size: nil, appearance: appearance,
                   to: out.appendingPathComponent("menu-\(suffix).png"))
        }
        // Other states, for checking layouts (light only).
        let settingsSize = NSSize(width: 900, height: 720)
        render(SettingsView(model: model, initialSelection: .server(DemoData.officeID)), size: settingsSize,
               appearance: .aqua, to: out.appendingPathComponent("settings-office-light.png"))
        render(AddServerSheet(app: model) { _ in }, size: NSSize(width: 980, height: 620), appearance: .aqua,
               to: out.appendingPathComponent("add-server-light.png"))
        DemoData.trouble(model)
        render(MenuBarView(model: model), size: nil, appearance: .aqua,
               to: out.appendingPathComponent("menu-trouble-light.png"))
        render(SettingsView(model: model, initialSelection: .server(DemoData.studioID)), size: settingsSize,
               appearance: .aqua, to: out.appendingPathComponent("settings-trouble-light.png"))
        render(SettingsView(model: model, initialSelection: .general), size: settingsSize,
               appearance: .aqua, to: out.appendingPathComponent("settings-general-trouble-light.png"))
        if let release = model.availableUpdate {
            model.updateState = .installing
            render(MenuBarView(model: model), size: nil, appearance: .aqua,
                   to: out.appendingPathComponent("menu-installing-light.png"))
            model.updateState = .installFailed(release, "The download didn't check out: its checksum doesn't match the release")
            render(MenuBarView(model: model), size: nil, appearance: .darkAqua,
                   to: out.appendingPathComponent("menu-install-failed-dark.png"))
            render(SettingsView(model: model, initialSelection: .general), size: settingsSize,
                   appearance: .aqua, to: out.appendingPathComponent("settings-install-failed-light.png"))
        }
        DemoData.empty(model)
        render(MenuBarView(model: model), size: nil, appearance: .aqua,
               to: out.appendingPathComponent("menu-empty-light.png"))
        render(SettingsView(model: model, initialSelection: .activity), size: settingsSize,
               appearance: .aqua, to: out.appendingPathComponent("settings-empty-light.png"))
        exit(0)
    }

    /// `size` nil: a borderless window fitted to the view (the menu bar popover); otherwise a titled window.
    private static func render(_ view: some View, size: NSSize?, appearance: NSAppearance.Name, to url: URL) {
        let titled = size != nil
        // The popover's own window draws its background; here the view brings one, with the popover's corners.
        // Draw controls as in the focused window even though the app isn't frontmost.
        let active = view.environment(\.controlActiveState, .key)
        let root = titled ? AnyView(active) : AnyView(active
            .background(Color(nsColor: .windowBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous)))
        let host = NSHostingView(rootView: root)
        let window = SnapshotWindow(contentRect: NSRect(origin: NSPoint(x: -20000, y: -20000),
                                                  size: size ?? host.fittingSize),
                              styleMask: titled ? [.titled, .closable, .miniaturizable, .resizable] : [.borderless],
                              backing: .buffered, defer: false)
        window.title = "LanLatch Settings"
        if !titled { window.isOpaque = false; window.backgroundColor = .clear }
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host
        window.orderFrontRegardless()
        for _ in 0..<5 { RunLoop.main.run(until: Date().addingTimeInterval(0.2)) }
        if !titled { window.setContentSize(host.fittingSize) }
        for _ in 0..<3 { RunLoop.main.run(until: Date().addingTimeInterval(0.2)) }
        guard let frame = titled ? window.contentView?.superview : window.contentView,
              let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return }
        frame.cacheDisplay(in: frame.bounds, to: rep)
        FileHandle.standardError.write(Data("rendered \(url.lastPathComponent)\n".utf8))
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        window.orderOut(nil)
    }
}
#endif

#if DEBUG
/// Draws as the focused window, so switches, buttons and the window controls show their active colours.
private final class SnapshotWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
}

/// Made-up servers and history for screenshots. Nothing here may come from a real setup.
@MainActor
enum DemoData {
    static let studioID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    static let officeID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!

    static func fill(_ model: AppModel) {
        let studio = Server(
            id: studioID, displayName: "Studio NAS", primary: ServerAddress(host: "studio-nas.local"),
            alternate: AlternateRoute(address: ServerAddress(host: "100.64.0.10"), rule: .vpn(.tailscale)),
            account: .user(name: "alex"),
            shares: [Share(name: "Media", mountAtLaunch: true), Share(name: "Projects", mountAtLaunch: true),
                     Share(name: "Photos", mountAtLaunch: true), Share(name: "Backups", mountAtLaunch: false)],
            homeWiFi: ["Home Network"])
        let office = Server(
            id: officeID, displayName: "Office Server", primary: ServerAddress(host: "office-server.local"),
            alternate: nil, account: .guest,
            shares: [Share(name: "Shared", mountAtLaunch: true), Share(name: "Archive", mountAtLaunch: false)],
            homeWiFi: ["Office Wi-Fi"], connectOnEthernet: false)
        model.servers = [studio, office]
        let mounted: Set<String> = ["Media", "Projects", "Photos"]
        model.status = [studioID: .connected(.primary), officeID: .away]
        model.mountedShares = [studioID: mounted, officeID: []]
        model.wantedShares = [studioID: mounted, officeID: []]
        model.mountPoints = [studioID: Dictionary(uniqueKeysWithValues: mounted.map { ($0, "/Volumes/\($0)") })]
        var network = AppModel.NetworkSummary(ssid: "Home Network", ssidKnown: true, vpnConnected: false)
        network.onWiFi = true
        model.networkSummary = network
        model.activity = activity()
    }

    /// Problems everywhere: a rejected sign-in, an unreachable server, an update, Local Network blocked.
    static func trouble(_ model: AppModel) {
        model.status = [studioID: .authFailed, officeID: .waitingForNetwork]
        model.mountedShares = [studioID: [], officeID: []]
        model.wantedShares = [studioID: ["Media", "Projects", "Photos"], officeID: ["Shared"]]
        model.mountPoints = [:]
        model.localNetworkBlocked = true
        model.lastError = "Approve LanLatch in System Settings › General › Login Items"
        let page = URL(string: "https://github.com/ceadd/lanlatch/releases")!
        let zip = GitHubRelease.Asset(name: "LanLatch-1.2.0-b21.zip", url: page, size: 1)
        model.updateState = .available(GitHubRelease(tag: "v1.2.0-b21", page: page, assets: [zip]))
    }

    /// A first launch: no servers, nothing logged.
    static func empty(_ model: AppModel) {
        model.servers = []
        model.status = [:]
        model.mountedShares = [:]
        model.wantedShares = [:]
        model.activity = []
        model.localNetworkBlocked = false
        model.lastError = nil
        model.updateState = .idle
    }

    /// The add-a-server window part way through: servers found, one selected and signed in.
    static func fill(_ form: AddServerModel) {
        form.found = [
            DiscoveredServer(name: "Studio NAS", ipv4: "192.0.2.10", host: "studio-nas.local", port: 445,
                             sources: [.bonjour, .scan], model: "NAS"),
            DiscoveredServer(name: "Office Server", ipv4: "192.0.2.20", host: "office-server.local", port: 445,
                             sources: [.bonjour, .recent]),
            DiscoveredServer(ipv4: "192.0.2.30", host: "192.0.2.30", port: 445, sources: [.scan]),
        ]
        form.progress = [.bonjour: 1, .scan: 1, .recent: 1]
        form.selected = form.found.first?.id
        form.account = .user(name: "alex")
        form.hasSavedPassword = true
        form.shares = [Share(name: "Media", mountAtLaunch: true), Share(name: "Projects", mountAtLaunch: true),
                       Share(name: "Photos", mountAtLaunch: true), Share(name: "Backups", mountAtLaunch: false)]
        form.didList = true
    }

    private static func activity() -> [ActivityEntry] {
        let now = Date()
        func at(_ minutesAgo: Double, _ server: String?, _ kind: ActivityEntry.Kind, _ message: String) -> ActivityEntry {
            ActivityEntry(date: now.addingTimeInterval(-minutesAgo * 60), serverName: server, kind: kind, message: message)
        }
        return [
            at(312, "Studio NAS", .routeChange, "Switched Studio NAS to its alternate address — 3 shares remounted"),
            at(312, "Studio NAS", .mount, "Mounted Media from smb://100.64.0.10"),
            at(312, "Studio NAS", .mount, "Mounted Projects from smb://100.64.0.10"),
            at(312, "Studio NAS", .mount, "Mounted Photos from smb://100.64.0.10"),
            at(301, "Office Server", .routeChange, "Not on a home network; unmounted Office Server's shares"),
            at(48, "Studio NAS", .info, "Switching Studio NAS to its main address…"),
            at(47, "Studio NAS", .unmount, "Unmounted /Volumes/Media"),
            at(47, "Studio NAS", .unmount, "Unmounted /Volumes/Projects"),
            at(47, "Studio NAS", .unmount, "Unmounted /Volumes/Photos"),
            at(47, "Studio NAS", .mount, "Mounted Media from smb://studio-nas.local"),
            at(47, "Studio NAS", .mount, "Mounted Projects from smb://studio-nas.local"),
            at(47, "Studio NAS", .mount, "Mounted Photos from smb://studio-nas.local (took 2 s)"),
            at(47, "Studio NAS", .routeChange, "Switched Studio NAS to its main address — 3 shares remounted"),
        ]
    }
}
#endif
