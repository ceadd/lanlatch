import Foundation
import LanLatchCore

public enum ServerStatus: Sendable, Equatable {
    case idle
    case connected(Route)
    case switchingPending(from: Route, to: Route)
    case waitingForNetwork
    /// Not on a home network and the server's VPN isn't connected: nothing is tried, by design.
    case away
    case authFailed
    case error(String)
    /// "Reconnect automatically" is off and the server's mounts differ from what LanLatch would do.
    case paused
}

/// Orchestrates route decision, reconcile planning, mounting and logging for every server.
///
/// All work is serialized through one loop. Triggers, user actions and server-list changes that arrive
/// during an evaluation are merged into one pending `Batch`, which runs as a single follow-up evaluation.
public actor Engine {
    static let probeTimeout: Duration = .seconds(2)
    /// Probes a route that was answering must fail in a row before its mounts count as dead.
    static let probeAttempts = 3
    static let forceUnmountDelay: Duration = .seconds(5)
    static let recheckDelay: Duration = .seconds(2)

    /// Why an evaluation runs.
    enum Cause: Hashable, CaseIterable {
        /// Status-only refresh, e.g. after a user eject.
        case refresh
        case healthCheck, pathChanged, wake
        /// The server list changed (`updateServers`).
        case serversChanged
        /// A user mount from the menu while auto-reconnect is on.
        case userAction
        case launch, userMountAll, userReconnect

        init(_ t: Trigger) {
            switch t {
            case .launch: self = .launch
            case .pathChanged: self = .pathChanged
            case .wake: self = .wake
            case .healthCheck: self = .healthCheck
            case .userReconnect: self = .userReconnect
            case .userMountAll: self = .userMountAll
            case .interfacesChanged: self = .pathChanged  // never enqueued (see `start`)
            }
        }

        var label: String {
            switch self {
            case .refresh: "refresh"
            case .healthCheck: "health check"
            case .pathChanged: "network change"
            case .wake: "wake from sleep"
            case .serversChanged: "settings change"
            case .userAction: "user mount"
            case .launch: "launch"
            case .userMountAll: "mount all"
            case .userReconnect: "reconnect"
            }
        }
    }

    /// Pending work merged while an evaluation runs.
    struct Batch {
        var causes: Set<Cause> = []
        var userMounts: [(serverID: UUID, share: String)] = []
        /// `afterReset`: asked for after a "Mount all" or "Reconnect" in this batch, so it outranks that reset.
        var userEjects: [(serverID: UUID, share: String, afterReset: Bool)] = []
        /// Servers whose earlier evaluation had to wait for something that is done now (see `resume`).
        var retry: Set<UUID> = []

        /// A mount and an eject of the same share cancel out: the last one asked for wins.
        mutating func addMount(_ id: UUID, _ share: String) {
            userEjects.removeAll { $0.serverID == id && ShareName.same($0.share, share) }
            userMounts.append((id, share))
        }

        mutating func addEject(_ id: UUID, _ share: String) {
            userMounts.removeAll { $0.serverID == id && ShareName.same($0.share, share) }
            userEjects.append((id, share, !causes.isDisjoint(with: [.userMountAll, .userReconnect])))
        }
    }

    /// What one evaluation may do, decided once the batch starts.
    struct Plan: Sendable {
        var causes: Set<Cause>
        /// Servers a user action targeted; they act and may be retried even when auth-latched.
        var targeted: Set<UUID>
        var autoReconnect: Bool
        /// A path change or wake arrived since the previous evaluation.
        var networkEvent: Bool

        var mayRetryAllLatched: Bool { !causes.isDisjoint(with: [.userReconnect, .userMountAll]) }

        func mayEvaluate(_ id: UUID, latched: Bool) -> Bool {
            !latched || mayRetryAllLatched || targeted.contains(id)
        }

        func acts(_ id: UUID) -> Bool {
            if !causes.isDisjoint(with: [.launch, .userMountAll, .userReconnect]) { return true }
            if targeted.contains(id) { return true }
            return autoReconnect && !causes.isDisjoint(with: [.healthCheck, .pathChanged, .wake, .serversChanged, .userAction])
        }
    }

    struct OwnedMount: Sendable {
        let serverID: UUID
        let share: String
        let route: Route
    }

    // Dependencies
    let credentials: any CredentialStoring
    let probe: any Probing
    let mountTable: any MountTableReading
    let mounter: any Mounting
    let snapshotProvider: any SnapshotProviding
    let triggerSource: any TriggerSource
    let clock: any Clock<Duration>
    let resolver: any HostResolving
    let activityLogURL: URL
    let requestWiFiAuthorization: @Sendable () -> Void
    let timing: EngineTiming
    let time: AwakeTime

    /// When false, only launch and user actions mount or unmount; other triggers update status only.
    public private(set) var autoReconnect = true

    // Per-server state. Only the serialized loop changes the server list.
    var servers: [Server]
    var wanted: [UUID: WantedSet] = [:]
    var statuses: [UUID: ServerStatus] = [:]
    var currentRoute: [UUID: Route] = [:]
    var authLatched: Set<UUID> = []
    /// Servers whose Keychain read was refused (denied, canceled or not allowed without UI). Their password
    /// isn't read again until the next user action, so the Keychain doesn't prompt at every evaluation.
    var keychainRefused: Set<UUID> = []
    var resolvedHosts: [UUID: [String: Set<String>]] = [:]
    /// Host lookups made during the current batch, keyed by the exact host asked for.
    var resolveCache: [String: Set<String>] = [:]
    /// Reachability measured at each server's previous evaluation.
    var lastReachability: [UUID: Reachability] = [:]
    var wifiRuleServers: Set<UUID> = []
    /// Mount points LanLatch mounted, keyed by mount point.
    var owned: [String: OwnedMount] = [:]
    /// Every mount (owned or foreign) of each server's shares seen at the end of the previous evaluation,
    /// keyed by mount point. A mount that vanishes without the Engine unmounting it is an eject or a drop.
    var lastSeen: [String: OwnedMount] = [:]
    /// Forced unmounts in flight, so a later caller waits for the same one. macOS can take a minute to finish
    /// one, and meanwhile a new volume may be mounted in the same folder: entries are matched by volume.
    var forcing: [UUID: ForcedUnmount] = [:]
    var log: ActivityLog
    /// Set while an evaluation runs; logged before its first entry, dropped if it logs nothing.
    var pendingEvaluationNote: String?
    var logDirty = false
    /// Failures met at each server's last evaluation, so one that repeats at every health check is logged once.
    var problems: [UUID: Set<String>] = [:]
    var previousProblems: [UUID: Set<String>] = [:]
    /// The running evaluation is only a health check: failures already logged last time aren't logged again.
    var quietRepeats = false
    private var saveFailureLogged = false

    /// Time asleep at the last look, and until when (time awake) mounts that don't answer are given a chance.
    var lastAsleep: Duration
    var settlingUntil: Duration?
    var recheckScheduled = false
    /// Normal unmounts that hadn't finished within the limit. When such a volume goes, LanLatch did it, not the user.
    var slowUnmounts: [String: UUID] = [:]
    /// Keychain reads in flight, one per server: a second one would put a second prompt on the screen.
    var keychainReads: [UUID: KeychainRead] = [:]
    /// Servers that go on, and shares mounted by hand, once a Keychain answer or a forced unmount arrives.
    var waitingToAct: Set<UUID> = []
    var waitingMounts: [UUID: Set<String>] = [:]
    /// Forced unmounts nobody waits for any more; their server is resumed when they finish.
    var backgroundForces: Set<UUID> = []
    /// "Switching…" was logged for this route and the switch hasn't finished.
    var announcedSwitch: [UUID: Route] = [:]
    /// Mounts saved by the previous run, until the first evaluation has matched them.
    var restorable: [SavedMount]?
    var savedMounts: [SavedMount] = []
    let ownMountsURL: URL

    // Serialization
    private var running = false
    private var pending: Batch?
    private var pendingWaiters: [CheckedContinuation<Void, Never>] = []
    /// Latest list from `updateServers`, applied by the loop before the next evaluation.
    var pendingServerList: [Server]?
    var networkEventSinceLastEval = false
    private var triggerTask: Task<Void, Never>?

    // Subscribers
    private var statusSubscribers: [UUID: AsyncStream<[UUID: ServerStatus]>.Continuation] = [:]
    private var mountsSubscribers: [UUID: AsyncStream<[UUID: Set<String>]>.Continuation] = [:]
    private var activitySubscribers: [UUID: AsyncStream<ActivityEntry>.Continuation] = [:]
    private var lastMounts: [UUID: Set<String>] = [:]

    public init(store: ServerStore, credentials: any CredentialStoring, probe: any Probing,
                mounts: any MountTableReading, mounter: any Mounting, snapshot: any SnapshotProviding,
                triggers: any TriggerSource, clock: any Clock<Duration>,
                resolver: any HostResolving = SystemHostResolver(),
                activityLogURL: URL = ActivityLog.defaultURL,
                timing: EngineTiming = EngineTiming(), time: AwakeTime = .system,
                requestWiFiAuthorization: @escaping @Sendable () -> Void = {}) {
        self.credentials = credentials
        self.probe = probe
        self.mountTable = mounts
        self.mounter = mounter
        self.snapshotProvider = snapshot
        self.triggerSource = triggers
        self.clock = clock
        self.resolver = resolver
        self.activityLogURL = activityLogURL
        self.requestWiFiAuthorization = requestWiFiAuthorization
        self.timing = timing
        self.time = time
        lastAsleep = time.asleep()
        ownMountsURL = activityLogURL.deletingLastPathComponent().appendingPathComponent("mounts.json")
        let previous = SavedMount.load(from: ownMountsURL)
        restorable = previous
        savedMounts = previous
        var log = ActivityLog.load(from: activityLogURL)
        var loaded: [Server] = []
        do {
            loaded = try store.load()
        } catch {
            // An unreadable file is moved aside before any save can overwrite it.
            var message = "Couldn't read the saved servers; starting with none"
            if error is DecodingError, let moved = try? store.quarantineCorruptFile() {
                message = "Couldn't read the saved servers; moved the file to \(moved.lastPathComponent) and started with none"
            }
            log.append(ActivityEntry(serverName: nil, kind: .error, message: message))
            logDirty = true
        }
        // A saved server whose address isn't valid is kept, marked with an error, and never mounted.
        var invalid: [UUID: ServerStatus] = [:]
        for s in loaded {
            guard let problem = Self.addressProblem(s) else { continue }
            log.append(ActivityEntry(serverName: s.displayName, kind: .error, message: problem))
            invalid[s.id] = .error(problem)
        }
        self.log = log
        self.servers = loaded
        self.statuses = invalid
        if !invalid.isEmpty { logDirty = true }
        self.wanted = Dictionary(loaded.map { ($0.id, WantedSet.initial($0)) }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: Public API

    public func setAutoReconnect(_ on: Bool) {
        autoReconnect = on
    }

    /// Starts consuming the trigger source and also runs the launch evaluation (as if `.launch` arrived),
    /// so the app must not call `handle(.launch)` itself. Calling `start()` again does nothing.
    public func start() {
        guard triggerTask == nil else { return }
        let stream = triggerSource.triggers
        triggerTask = Task { [weak self] in
            for await t in stream {
                if t == .interfacesChanged { await self?.clearVanishedVPNMounts() } else { await self?.enqueue(t) }
            }
        }
        enqueue(.launch)
    }

    /// Evaluates every server for `t`; returns once an evaluation covering `t` has finished.
    public func handle(_ t: Trigger) async {
        await waitFor { $0.enqueue(t) }
    }

    /// Adds `share` to the wanted set and mounts it. With auto-reconnect off only that share is touched.
    public func userMount(serverID: UUID, share: String) async {
        await waitFor { $0.merge { $0.addMount(serverID, share) } }
    }

    /// Removes `share` from the wanted set and unmounts it (never forced).
    public func userEject(serverID: UUID, share: String) async {
        await waitFor { $0.merge { $0.addEject(serverID, share); $0.causes.insert(.refresh) } }
    }

    /// Replaces the server list (the caller persists it). Applied by the serialized loop: a changed account
    /// clears that server's auth latch; removed servers' LanLatch-owned mounts are unmounted (never forced)
    /// and their state dropped. Foreign mounts are left alone.
    public func updateServers(_ newServers: [Server]) async {
        pendingServerList = newServers
        await waitFor { $0.merge { $0.causes.insert(.serversChanged) } }
    }

    /// Whether a periodic health check is useful: something is mounted, or a non-latched server has a
    /// wanted share that isn't mounted (e.g. waiting for the network). Feed this to `NetworkWatcher`.
    public func wantsHealthCheck() -> Bool {
        // Only mounts of configured servers need watching; an unrelated Finder mount doesn't.
        let table = mountTable.smbMounts(ownedMountPoints: Set(owned.keys))
        if table.contains(where: { m in
            m.ownedByLanLatch || servers.contains { route(of: m, server: $0, resolved: resolvedHosts[$0.id] ?? [:]) != nil }
        }) { return true }
        return servers.contains { s in
            !authLatched.contains(s.id) && s.shares.contains { wanted[s.id]?.contains($0.name) == true }
        }
    }

    public func currentStatus() -> [UUID: ServerStatus] { statuses }

    /// Mount points of the server's mounted shares (owned or foreign), sorted.
    public func mountPoints(of serverID: UUID) -> [String] {
        guard let s = servers.first(where: { $0.id == serverID }) else { return [] }
        let resolved = resolvedHosts[serverID] ?? [:]
        return mountTable.smbMounts(ownedMountPoints: Set(owned.keys))
            .filter { route(of: $0, server: s, resolved: resolved) != nil }
            .map(\.mountPoint).sorted()
    }

    /// Share name to real mount point for the server's mounted shares (owned or foreign).
    public func mountedShares(of serverID: UUID) -> [String: String] { mountedSharesByServer()[serverID] ?? [:] }

    /// `mountedShares(of:)` for every server, from a single read of the mount table.
    public func mountedSharesByServer() -> [UUID: [String: String]] {
        let table = mountTable.smbMounts(ownedMountPoints: Set(owned.keys))
        var result: [UUID: [String: String]] = [:]
        for s in servers {
            let resolved = resolvedHosts[s.id] ?? [:]
            let records = table.filter { route(of: $0, server: s, resolved: resolved) != nil }
            result[s.id] = Dictionary(records.map { (s.configuredShareName($0.share), $0.mountPoint) },
                                      uniquingKeysWith: { first, _ in first })
        }
        return result
    }

    /// Share names each server currently wants mounted (changes only during evaluations).
    public func wantedShares() -> [UUID: Set<String>] {
        Dictionary(servers.map { ($0.id, (wanted[$0.id] ?? .initial($0)).names) }, uniquingKeysWith: { first, _ in first })
    }

    public func activityEntries() -> [ActivityEntry] { log.entries }

    /// Empties the activity log and saves it right away.
    public func clearLog() {
        log.clear()
        logDirty = true
        saveLog()
    }

    /// The activity log as plain text for "Copy log". Never contains passwords.
    public func exportLog() -> String { log.exportText() }

    public func statusStream() -> AsyncStream<[UUID: ServerStatus]> {
        let (stream, cont) = AsyncStream.makeStream(of: [UUID: ServerStatus].self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        statusSubscribers[id] = cont
        cont.yield(statuses)
        cont.onTermination = { _ in Task { await self.unsubscribe(id) } }
        return stream
    }

    /// Decoded share names currently mounted per server, published after each evaluation.
    public func mountsStream() -> AsyncStream<[UUID: Set<String>]> {
        let (stream, cont) = AsyncStream.makeStream(of: [UUID: Set<String>].self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        mountsSubscribers[id] = cont
        cont.yield(lastMounts)
        cont.onTermination = { _ in Task { await self.unsubscribe(id) } }
        return stream
    }

    /// New activity entries as they are logged.
    public func activityStream() -> AsyncStream<ActivityEntry> {
        let (stream, cont) = AsyncStream.makeStream(of: ActivityEntry.self, bufferingPolicy: .bufferingNewest(ActivityLog.capacity))
        let id = UUID()
        activitySubscribers[id] = cont
        cont.onTermination = { _ in Task { await self.unsubscribe(id) } }
        return stream
    }

    // MARK: Serialization

    /// Callers waiting on an evaluation that has not started yet.
    var pendingWaiterCount: Int { pendingWaiters.count }

    func enqueue(_ t: Trigger) {
        if t == .pathChanged || t == .wake { networkEventSinceLastEval = true }
        merge { $0.causes.insert(Cause(t)) }
    }

    func merge(_ change: (inout Batch) -> Void) {
        var batch = pending ?? Batch()
        change(&batch)
        pending = batch
        guard !running else { return }
        running = true
        Task { await runLoop() }
    }

    /// Registers the caller as a waiter on the pending batch, then lets `body` add to it.
    private func waitFor(_ body: (isolated Engine) -> Void) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            pendingWaiters.append(cont)
            body(self)
        }
    }

    private func runLoop() async {
        while let batch = pending {
            pending = nil
            let waiters = pendingWaiters
            pendingWaiters = []
            noteSleep()
            if batch.causes.contains(.wake) { startSettling() }
            let networkEvent = networkEventSinceLastEval
            networkEventSinceLastEval = false
            await evaluate(batch, networkEvent: networkEvent)
            waiters.forEach { $0.resume() }
        }
        running = false
    }

    /// Right when the interfaces change: mounts on a server's VPN address whose VPN is gone are force-unmounted
    /// at once, without the debounce and the probes, so macOS doesn't first report them as interrupted. The
    /// evaluation that follows waits for these unmounts, then mounts on the main address.
    func clearVanishedVPNMounts() async {
        guard autoReconnect else { return }
        let vpnServers = servers.filter { if case .vpn? = $0.alternate?.rule { true } else { false } }
        guard !vpnServers.isEmpty else { return }
        // Just awake: the VPN usually comes back within seconds. The evaluation that follows keeps an eye on it.
        noteSleep()
        guard !isSettling else { return }
        let snapshot = await snapshotProvider.snapshot(needsSSID: false)
        let table = mountTable.smbMounts(ownedMountPoints: Set(owned.keys))
        for s in vpnServers where !RouteDecider.vpnConnected(s, snapshot) {
            let resolved = resolvedHosts[s.id] ?? [:]
            let dead = table.filter { route(of: $0, server: s, resolved: resolved) == .alternate }
                .filter { runningForce(for: $0) == nil }.map(\.mountPoint)
            guard !dead.isEmpty else { continue }
            record(.info, s, "\(s.displayName)'s VPN disconnected; clearing its volumes")
            Task { await forceUnmount(dead, server: s) }
        }
    }

    // MARK: Shared helpers

    struct ForcedUnmount {
        let id: UUID
        let mountPoint: String
        /// The volume being unmounted (nil when unknown); a later mount in the same folder has another.
        let volumeID: UInt64?
        let serverID: UUID
        let share: String
        /// Finishes once the unmount has ended and been logged.
        let task: Task<MountError?, Never>
    }

    struct KeychainRead {
        let id: UUID
        let account: Account
        let hosts: [String]
        let task: Task<Result<String?, any Error>, Never>
        /// The server is resumed when the answer arrives.
        var watched = false
        var finished = false
    }

    /// The forced unmount already running for this very volume, if any.
    func runningForce(for mount: MountRecord) -> ForcedUnmount? {
        forcing.values.first { $0.mountPoint == mount.mountPoint && (mount.volumeID == nil || $0.volumeID == mount.volumeID) }
    }

    /// Forced unmounts still running for the server's `shares` (keys from `ShareName.key`).
    func pendingForces(server id: UUID, shares: Set<String>) -> [ForcedUnmount] {
        forcing.values.filter { $0.serverID == id && shares.contains(ShareName.key($0.share)) }
    }

    /// After a forced unmount finishes: forgets the mount point, unless a newer volume is mounted there now.
    func didForceUnmount(_ f: ForcedUnmount) {
        if let volume = f.volumeID,
           mountTable.smbMounts(ownedMountPoints: []).contains(where: {
               $0.mountPoint == f.mountPoint && $0.volumeID != nil && $0.volumeID != volume }) { return }
        didUnmount(f.mountPoint)
    }

    func isCurrent(_ id: UUID) -> Bool { servers.contains { $0.id == id } }

    /// Forgets a mount point the Engine itself unmounted, so it is never mistaken for an eject.
    func didUnmount(_ mountPoint: String) {
        owned[mountPoint] = nil
        lastSeen[mountPoint] = nil
    }

    /// Writes a status; ignored for servers that are no longer configured.
    func setStatus(_ status: ServerStatus, for id: UUID) {
        guard isCurrent(id), statuses[id] != status else { return }
        statuses[id] = status
        broadcastStatuses()
    }

    func record(_ kind: ActivityEntry.Kind, _ server: Server?, _ message: String,
                notification: NotificationKind? = nil, route: Route? = nil, shareCount: Int? = nil) {
        // The running evaluation's "Evaluating servers (cause)" line, written only once it does something:
        // most network changes change nothing, and logging each one buried the entries that matter.
        if kind != .evaluation, let note = pendingEvaluationNote {
            pendingEvaluationNote = nil
            append(ActivityEntry(serverName: nil, kind: .evaluation, message: note))
        }
        append(ActivityEntry(serverName: server?.displayName, kind: kind, message: message,
                             notification: notification, route: route, shareCount: shareCount))
    }

    /// Logs a failure that is retried at every health check, once instead of every minute.
    func recordProblem(_ kind: ActivityEntry.Kind, _ server: Server, _ message: String) {
        problems[server.id, default: []].insert(message)
        if quietRepeats, previousProblems[server.id]?.contains(message) == true { return }
        record(kind, server, message)
    }

    private func append(_ entry: ActivityEntry) {
        log.append(entry)
        logDirty = true
        for c in activitySubscribers.values { c.yield(entry) }
    }

    /// Which of the server's routes a mount belongs to; identical hosts count as primary.
    func route(of mount: MountRecord, server: Server, resolved: [String: Set<String>]) -> Route? {
        for r in [Route.primary, .alternate] {
            if let a = server.address(for: r), HostMatcher.sameHost(mount.host, a.host, resolved: resolved) { return r }
        }
        return nil
    }

    static func describe(_ error: MountError) -> String {
        switch error {
        case .authFailed: "sign-in rejected"
        case .shareNotFound: "share not found"
        case .unreachable: "server unreachable"
        case .permissionDenied: "permission denied"
        case .busy: "volume in use"
        case .alreadyMounted: "already mounted"
        case .notMounted: "not mounted"
        case .timedOut: "timed out"
        case .other(let code): "error \(code)"
        }
    }

    func broadcastStatuses() {
        for c in statusSubscribers.values { c.yield(statuses) }
    }

    func publishMounts() {
        let table = mountTable.smbMounts(ownedMountPoints: Set(owned.keys))
        var result: [UUID: Set<String>] = [:]
        for s in servers {
            let resolved = resolvedHosts[s.id] ?? [:]
            result[s.id] = Set(table.filter { route(of: $0, server: s, resolved: resolved) != nil }
                .map { s.configuredShareName($0.share) })
        }
        lastMounts = result
        for c in mountsSubscribers.values { c.yield(result) }
    }

    /// Saves the log if anything new was logged. A failure is logged once, until a save succeeds again.
    func saveLog() {
        guard logDirty else { return }
        do {
            try log.save(to: activityLogURL)
            logDirty = false
            saveFailureLogged = false
        } catch {
            guard !saveFailureLogged else { return }
            saveFailureLogged = true
            record(.error, nil, "Couldn't save the activity log: \(error.localizedDescription)")
        }
    }

    private func unsubscribe(_ id: UUID) {
        statusSubscribers[id] = nil
        mountsSubscribers[id] = nil
        activitySubscribers[id] = nil
    }
}
