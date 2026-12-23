import AppKit
import Foundation
import Observation
import LanLatchCore
import LanLatchSystem

/// App-wide state: owns the Engine, mirrors its streams for the UI and persists preferences.
@MainActor @Observable
final class AppModel {
    private enum Key {
        static let autoReconnect = "autoReconnect"
        static let launchAtLogin = "launchAtLogin"
        static let launchAtLoginUserSet = "launchAtLoginUserSet"
        static let notifyOnSwitch = "notifyOnSwitch"
        static let notifyOnLoss = "notifyOnLoss"
        static let notifyOnAuthFailure = "notifyOnAuthFailure"
        static let autoCheckUpdates = "autoCheckUpdates"
        static let lastUpdateCheck = "lastUpdateCheck"
        static let notifiedUpdateTag = "notifiedUpdateTag"
    }

    enum UpdateState: Equatable {
        case idle, checking, upToDate
        case available(GitHubRelease)
        case installing
        /// Installing this release failed; it can be tried again.
        case installFailed(GitHubRelease, String)
        case failed(String)
    }

    var updateState: UpdateState = .idle
    var autoCheckUpdates: Bool { didSet { defaults.set(autoCheckUpdates, forKey: Key.autoCheckUpdates) } }
    /// The newer release found by the last check, if any (also after a failed try to install it).
    var availableUpdate: GitHubRelease? {
        switch updateState {
        case .available(let r), .installFailed(let r, _): r
        default: nil
        }
    }

    var servers: [Server]
    var status: [UUID: ServerStatus] = [:]
    var mountedShares: [UUID: Set<String>] = [:]
    var wantedShares: [UUID: Set<String>] = [:]
    /// Share name to real mount point per server, for Settings' "Mounted at" column.
    var mountPoints: [UUID: [String: String]] = [:]
    var activity: [ActivityEntry] = []
    /// Set by "Add a server…" in the menu; the Settings window opens the Add sheet and clears it.
    var pendingAddServer = false
    /// Last failure to save the server list or change the login item, for Settings to show.
    var lastError: String?
    /// Wi-Fi name and VPN state for Settings' "Current network" card; see `refreshNetworkSummary()`.
    /// macOS Local Network privacy is blocking LanLatch (nothing can be found or mounted).
    var localNetworkBlocked = false
    var networkSummary = NetworkSummary(ssid: nil, ssidKnown: false, vpnConnected: false)

    var autoReconnect: Bool {
        didSet {
            defaults.set(autoReconnect, forKey: Key.autoReconnect)
            let on = autoReconnect
            Task { [engine] in
                await engine.setAutoReconnect(on)
                // Catch up like a health check: respects this session's ejects (Reconnect would reset them).
                if on { await engine.handle(.healthCheck) }
            }
        }
    }

    /// Mirrors `SMAppService.mainApp` (awaiting approval counts as off). Changing it from the UI counts as
    /// the user's choice, so the first saved server won't override it.
    var launchAtLogin: Bool {
        didSet {
            guard !syncingLaunchAtLogin, !isDemo else { return }
            if !applyingAutomaticLaunchAtLogin { defaults.set(true, forKey: Key.launchAtLoginUserSet) }
            applyLaunchAtLogin(launchAtLogin)
        }
    }

    var notifyOnSwitch: Bool { didSet { defaults.set(notifyOnSwitch, forKey: Key.notifyOnSwitch) } }
    var notifyOnLoss: Bool { didSet { defaults.set(notifyOnLoss, forKey: Key.notifyOnLoss) } }
    var notifyOnAuthFailure: Bool { didSet { defaults.set(notifyOnAuthFailure, forKey: Key.notifyOnAuthFailure) } }

    var menuBarState: MenuBarState {
        MenuBarState.from(statuses: status, mounted: mountedShares, wanted: wantedShares, autoReconnect: autoReconnect)
    }

    @ObservationIgnored private let defaults: UserDefaults
    /// Debug screenshots: made-up servers, a throwaway store, and no reads of this Mac's network,
    /// login item or notification state.
    @ObservationIgnored let isDemo: Bool
    @ObservationIgnored private let store: ServerStore
    @ObservationIgnored private let engine: Engine
    @ObservationIgnored private let notifier = Notifier()
    /// Whether macOS lets LanLatch show notifications (nil until known).
    private(set) var notificationsAllowed: Bool?
    @ObservationIgnored private let wifi = WiFiReader()
    @ObservationIgnored private var applyingAutomaticLaunchAtLogin = false
    /// Set while `launchAtLogin` is re-synced from the system, so the sync doesn't call SMAppService again.
    @ObservationIgnored private var syncingLaunchAtLogin = false
    private static let loginApprovalHint = "Approve LanLatch in System Settings › General › Login Items"
    @ObservationIgnored private var streamTasks: [Task<Void, Never>] = []

    /// `startEngine: false` builds the model without running the engine (debug snapshots).
    init(defaults: UserDefaults = .standard, startEngine: Bool = true, demo: Bool = false) {
        self.defaults = defaults
        isDemo = demo
        defaults.register(defaults: [
            Key.autoReconnect: true, Key.launchAtLogin: false, Key.launchAtLoginUserSet: false,
            Key.notifyOnSwitch: true, Key.notifyOnLoss: true, Key.notifyOnAuthFailure: true,
            Key.autoCheckUpdates: true,
        ])
        autoCheckUpdates = defaults.bool(forKey: Key.autoCheckUpdates)
        autoReconnect = defaults.bool(forKey: Key.autoReconnect)
        launchAtLogin = LoginItem.isEnabled
        notifyOnSwitch = defaults.bool(forKey: Key.notifyOnSwitch)
        notifyOnLoss = defaults.bool(forKey: Key.notifyOnLoss)
        notifyOnAuthFailure = defaults.bool(forKey: Key.notifyOnAuthFailure)

        if demo {
            store = ServerStore(fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("LanLatchDemo-\(UUID().uuidString)").appendingPathComponent("servers.json"))
            servers = []
        } else {
            store = ServerStore(fileURL: ServerStore.defaultURL)
            servers = (try? store.load()) ?? []  // the Engine logs a load failure
        }
        engine = Self.makeEngine(store: store, wifi: wifi)

        guard startEngine else { return }
        Task { notificationsAllowed = await notifier.requestAuthorization() }
        refreshLaunchAtLogin()
        startStreams()
        startUpdateChecks()
    }

    // MARK: Local network access

    @ObservationIgnored private var lastLocalNetworkCheck: Date?
    /// Opening the menu re-checks at most this often while access is allowed: each check is a connection
    /// attempt to a LAN address (the router, usually), which shouldn't happen on every click.
    private static let localNetworkCheckInterval: TimeInterval = 10 * 60

    /// Checks whether macOS blocks LanLatch's local-network access; call at launch and when the popover appears.
    /// While blocked it checks every time, so the warning clears as soon as access is allowed.
    func refreshLocalNetworkAccess() {
        guard !isDemo else { return }
        if !localNetworkBlocked, let last = lastLocalNetworkCheck,
           Date().timeIntervalSince(last) < Self.localNetworkCheckInterval { return }
        lastLocalNetworkCheck = Date()
        Task { [weak self] in
            // A LAN address on the current subnet: a server's address may be remote (e.g. Tailscale), and
            // macOS only blocks local-network connections.
            let host = LocalNetworkAccess.probeHost() ?? self?.servers.first?.primary.host
            guard let host else { return }
            let status = await LocalNetworkAccess.check(host: host)
            if status != .unknown { self?.localNetworkBlocked = status == .denied }
        }
    }

    // MARK: Launch at login

    /// Re-reads the login item from the system; call when the popover or Settings appears.
    /// Re-reads the notification permission (it changes in System Settings, outside LanLatch).
    func refreshNotificationPermission() {
        guard !isDemo else { notificationsAllowed = true; return }
        Task { notificationsAllowed = await notifier.isAllowed() }
    }

    func openNotificationSettings() {
        NSWorkspace.shared.open(Notifier.settingsURL)
    }

    func refreshLaunchAtLogin() {
        guard !isDemo else { return }
        syncingLaunchAtLogin = true
        launchAtLogin = LoginItem.isEnabled
        syncingLaunchAtLogin = false
        defaults.set(launchAtLogin, forKey: Key.launchAtLogin)
        if LoginItem.requiresApproval {
            lastError = Self.loginApprovalHint
        } else if lastError == Self.loginApprovalHint {
            lastError = nil
        }
    }

    /// Launch at login is registered but macOS is waiting for the user to approve it.
    var needsLoginApproval: Bool { lastError == Self.loginApprovalHint }

    func openLoginItemsSettings() { LoginItem.openSettings() }

    private func applyLaunchAtLogin(_ on: Bool) {
        let needsChange = on ? !LoginItem.isEnabled : LoginItem.isRegistered
        if needsChange {
            do {
                try LoginItem.setEnabled(on)
            } catch {
                lastError = "Couldn't change launch at login: \(error.localizedDescription)"
            }
        }
        refreshLaunchAtLogin()
    }

    private static func makeEngine(store: ServerStore, wifi: WiFiReader) -> Engine {
        let holder = EngineHolder()
        let watcher = NetworkWatcher(networkSignature: { SystemSnapshotProvider.current(wifi: wifi).signature },
                                     shouldHealthCheck: { await holder.engine?.wantsHealthCheck() ?? false })
        let engine = Engine(store: store, credentials: KeychainCredentialStore(), probe: ReachabilityProbe(),
                            mounts: MountTable(), mounter: Mounter(), snapshot: SystemSnapshotProvider(wifi: wifi),
                            triggers: watcher, clock: ContinuousClock(),
                            requestWiFiAuthorization: { wifi.requestAuthorization() })
        holder.engine = engine
        // Location granted or revoked: re-check Wi-Fi rules now instead of at the next network change.
        wifi.onAuthorizationChange = { Task { await engine.handle(.healthCheck) } }
        return engine
    }

    private func startStreams() {
        let engine = engine
        let autoReconnect = autoReconnect
        streamTasks.append(Task { [weak self] in
            // Assigned only when different: every assignment redraws the menu bar icon and open windows.
            for await statuses in await engine.statusStream() where self?.status != statuses { self?.status = statuses }
        })
        streamTasks.append(Task { [weak self] in
            // Published after every evaluation, including the minutely health checks that change nothing.
            for await mounts in await engine.mountsStream() {
                let wanted = await engine.wantedShares()
                let points = await engine.mountedSharesByServer()
                guard let self else { return }
                if mountedShares != mounts { mountedShares = mounts }
                self.apply(wanted: wanted, points: points)
            }
        })
        streamTasks.append(Task { [weak self] in
            // Subscribe before reading the saved entries so nothing logged in between is missed.
            let stream = await engine.activityStream()
            let saved = await engine.activityEntries()
            self?.activity = saved
            for await entry in stream { self?.receive(entry) }
        })
        Task {
            await engine.setAutoReconnect(autoReconnect)
            await engine.start()
        }
        refreshLocalNetworkAccess()
    }

    private func receive(_ entry: ActivityEntry) {
        guard !activity.contains(where: { $0.id == entry.id }) else { return }
        activity.append(entry)
        if activity.count > ActivityLog.capacity { activity.removeFirst(activity.count - ActivityLog.capacity) }
        guard let kind = entry.notification, let name = entry.serverName else { return }
        let prefs = NotificationPrefs(onSwitch: notifyOnSwitch, onLoss: notifyOnLoss, onAuthFailure: notifyOnAuthFailure)
        guard NotificationCopy.shouldPost(kind: kind, prefs: prefs) else { return }
        let copy = NotificationCopy.make(kind: kind, serverName: name, route: entry.route, shareCount: entry.shareCount)
        notifier.post(title: copy.title, body: copy.body, identifier: "server-\(name)")
    }

    // MARK: Network

    struct NetworkSummary: Equatable {
        var ssid: String?
        /// False until Location access lets LanLatch read the Wi-Fi name.
        var ssidKnown: Bool
        var onWiFi = false
        var wired = false
        /// Connected VPNs, Tailscale by name.
        var vpns: [DetectedVPN] = []
        /// Location was refused, so only System Settings can allow it.
        var locationDenied = false

        init(ssid: String?, ssidKnown: Bool, vpnConnected: Bool) {
            self.ssid = ssid
            self.ssidKnown = ssidKnown
        }

        init(snapshot: NetworkSnapshot, vpns: [DetectedVPN], locationDenied: Bool) {
            ssid = snapshot.ssid
            ssidKnown = snapshot.ssidKnown
            onWiFi = snapshot.onWiFi
            wired = snapshot.wired
            self.vpns = vpns
            self.locationDenied = locationDenied
        }
    }

    func refreshNetworkSummary() {
        guard !isDemo else { return }
        let fresh = NetworkSummary(snapshot: SystemSnapshotProvider.current(wifi: wifi),
                                   vpns: DetectedVPN.detect(InterfaceReader.current()),
                                   locationDenied: wifi.isAuthorizationDenied())
        // Setting an @Observable property redraws its views even when the value is equal; this runs every 3 s.
        if fresh != networkSummary { networkSummary = fresh }
    }

    /// VPNs connected right now, for choosing the server's VPN.
    func connectedVPNs() -> [DetectedVPN] { isDemo ? [] : DetectedVPN.detect(InterfaceReader.current()) }

    /// The current Wi-Fi name, or nil when unknown, not on Wi-Fi or Location isn't authorized.
    func currentSSID() -> String? { isDemo ? networkSummary.ssid : wifi.currentSSID().ssid }

    /// True when Location access was refused, so a Wi-Fi rule can't read the network name.
    var wifiAccessDenied: Bool { wifi.isAuthorizationDenied() }

    func requestWiFiAuthorization() { wifi.requestAuthorization() }

    // MARK: Actions

    // MARK: Updates

    /// Releases are rare: once a week is plenty, and "Check for Updates" looks right away.
    private static let updateInterval: TimeInterval = 7 * 24 * 60 * 60
    /// After a failed background check (offline, GitHub down), try again a day later rather than a week.
    private static let updateRetryInterval: TimeInterval = 24 * 60 * 60

    /// Checks GitHub shortly after launch when a check is due, then sleeps until the next one is due: no
    /// periodic wake-ups in between (the sleep keeps counting while the Mac sleeps).
    private func startUpdateChecks() {
        streamTasks.append(Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            while !Task.isCancelled {
                // Holds the model only for the check, never across the sleep.
                guard let wait = await self?.checkForUpdatesIfDue() else { return }
                try? await Task.sleep(for: .seconds(wait))
            }
        })
    }

    /// Runs a background check if one is due; returns the seconds until the next one is due.
    private func checkForUpdatesIfDue() async -> TimeInterval {
        func untilDue() -> TimeInterval {
            defaults.double(forKey: Key.lastUpdateCheck) + Self.updateInterval - Date().timeIntervalSince1970
        }
        // Turned off: look again in a week (turning it back on doesn't need an immediate check).
        guard autoCheckUpdates else { return Self.updateInterval }
        let remaining = untilDue()
        // Capped, in case the clock was set back past the last check.
        if remaining > 0 { return min(remaining, Self.updateInterval) }
        await checkForUpdates(userInitiated: false)
        let next = untilDue()
        return next > 0 ? next : Self.updateRetryInterval
    }

    /// Asks GitHub for the latest release. A background check stays quiet on failure and notifies once per new version.
    func checkForUpdates(userInitiated: Bool = true) async {
        if case .installing = updateState { return }
        guard let current = Updater.currentVersion else { return }
        if userInitiated { updateState = .checking }
        do {
            let release = try await Updater().latestRelease()
            defaults.set(Date().timeIntervalSince1970, forKey: Key.lastUpdateCheck)
            if case .installing = updateState { return }  // Install was clicked while GitHub was answering
            if release.isUpdate(over: current) {
                updateState = .available(release)
                if !userInitiated, defaults.string(forKey: Key.notifiedUpdateTag) != release.tag {
                    defaults.set(release.tag, forKey: Key.notifiedUpdateTag)
                    notifier.post(title: "LanLatch \(release.version?.description ?? release.tag) is available",
                                  body: "Open LanLatch to install it.")
                }
            } else if userInitiated {
                updateState = .upToDate
            }
        } catch {
            if userInitiated { updateState = .failed(error.description) }
        }
    }

    /// Downloads and verifies the available release, then quits so it can replace this copy and relaunch.
    func installUpdate() async {
        guard let release = availableUpdate, let current = Updater.currentVersion else { return }
        updateState = .installing
        do {
            let app = try await Updater().download(release, over: current)
            try Updater.installAndRelaunch(app)
            NSApp.terminate(nil)
        } catch {
            updateState = .installFailed(release, error.description)
        }
    }

    /// Empties the activity list and the saved log.
    func clearActivity() {
        activity = []
        Task { [engine] in await engine.clearLog() }
    }

    /// Re-evaluates every server now (also retries a latched sign-in failure).
    func reconnect() {
        Task { [engine] in
            await engine.handle(.userReconnect)
            await refreshWanted()
        }
    }

    func mountAll() {
        Task { [engine] in
            await engine.handle(.userMountAll)
            await refreshWanted()
        }
    }

    func unmountAll() {
        let targets = servers.flatMap { s in (mountedShares[s.id] ?? []).sorted().map { (s.id, $0) } }
        Task { [engine] in
            await withTaskGroup(of: Void.self) { group in
                for (id, share) in targets {
                    group.addTask { await engine.userEject(serverID: id, share: share) }
                }
            }
            await refreshWanted()
        }
    }

    func mount(server: Server, share: String) {
        Task { [engine] in
            await engine.userMount(serverID: server.id, share: share)
            await refreshWanted()
        }
    }

    func eject(server: Server, share: String) {
        Task { [engine] in
            await engine.userEject(serverID: server.id, share: share)
            await refreshWanted()
        }
    }

    /// Adds or replaces `server`, persists the list and hands it to the Engine.
    func save(_ server: Server) {
        let wasEmpty = servers.isEmpty
        if let i = servers.firstIndex(where: { $0.id == server.id }) {
            servers[i] = server
        } else {
            servers.append(server)
        }
        persistAndApply()
        if wasEmpty, !defaults.bool(forKey: Key.launchAtLoginUserSet), !launchAtLogin {
            applyingAutomaticLaunchAtLogin = true
            launchAtLogin = true
            applyingAutomaticLaunchAtLogin = false
        }
    }

    /// Removes the server. Its Keychain password is kept: the item may be shared with Finder.
    func delete(_ id: UUID) {
        servers.removeAll { $0.id == id }
        persistAndApply()
    }

    /// Opens the first mounted share of `server` in Finder; does nothing if none is mounted.
    func revealInFinder(server: Server) {
        Task { [engine] in
            guard let mountPoint = await engine.mountPoints(of: server.id).first else { return }
            NSWorkspace.shared.open(URL(fileURLWithPath: mountPoint, isDirectory: true))
        }
    }

    private func persistAndApply() {
        guard !isDemo else { return }
        do {
            try store.save(servers)
        } catch {
            lastError = "Couldn't save servers: \(error.localizedDescription)"
        }
        let list = servers
        Task { [engine] in
            await engine.updateServers(list)
            await refreshWanted()
        }
    }

    private func refreshWanted() async {
        apply(wanted: await engine.wantedShares(), points: await engine.mountedSharesByServer())
    }

    private func apply(wanted: [UUID: Set<String>], points: [UUID: [String: String]]) {
        if wantedShares != wanted { wantedShares = wanted }
        if mountPoints != points { mountPoints = points }
    }
}

/// Lets the `NetworkWatcher` health-check gate reach the Engine, which is created after the watcher.
private final class EngineHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var _engine: Engine?
    var engine: Engine? {
        get { lock.withLock { _engine } }
        set { lock.withLock { _engine = newValue } }
    }
}
