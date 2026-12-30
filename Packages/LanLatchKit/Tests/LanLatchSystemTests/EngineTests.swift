import Foundation
import Testing
import LanLatchCore
@testable import LanLatchSystem

// MARK: - Fakes

private final class FakeMountTable: MountTableReading, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [MountRecord] = []
    /// Folders of volumes being force-unmounted: gone from the table, but still taken (as macOS does).
    private var held: Set<String> = []
    private var nextVolumeID: UInt64 = 1

    func smbMounts(ownedMountPoints: Set<String>) -> [MountRecord] {
        lock.withLock {
            records.map { r in
                var r = r
                r.ownedByLanLatch = ownedMountPoints.contains(r.mountPoint)
                return r
            }
        }
    }

    /// Adds a mount at `/Volumes/<share>`, or `/Volumes/<share>-<n>` when that is taken (as macOS does).
    /// `host` is the raw mount host; the record's matching host is its normalized form.
    func add(host: String, share: String, mountPoint: String? = nil) -> String {
        lock.withLock {
            var mp = mountPoint ?? "/Volumes/\(share)"
            var n = 1
            while records.contains(where: { $0.mountPoint == mp }) || held.contains(mp) {
                mp = "/Volumes/\(share)-\(n)"; n += 1
            }
            records.append(MountRecord(host: HostMatcher.normalize(host), share: share, mountPoint: mp,
                                       ownedByLanLatch: false, rawHost: host, volumeID: nextVolumeID))
            nextVolumeID += 1
            return mp
        }
    }

    func remove(mountPoint: String) {
        lock.withLock { records.removeAll { $0.mountPoint == mountPoint }; held.remove(mountPoint) }
    }
    /// A forced unmount has begun: the volume leaves the table but its folder stays taken.
    func vanish(mountPoint: String) {
        lock.withLock {
            guard records.contains(where: { $0.mountPoint == mountPoint }) else { return }
            records.removeAll { $0.mountPoint == mountPoint }
            held.insert(mountPoint)
        }
    }
    var shares: [String] { lock.withLock { records.map(\.share) } }
}

private final class FakeMounter: Mounting, @unchecked Sendable {
    enum Call: Hashable { case mount(String), unmount(String, force: Bool) }

    private let lock = NSLock()
    private let table: FakeMountTable
    private var _calls: [Call] = []
    private var _mountError: MountError?
    private var _hostErrors: [String: MountError] = [:]
    private var _delay: (clock: TestClock, duration: Duration)?
    private var _busyOnNonForce = false
    private var _refuseUnmount: Set<String> = []
    /// A normal unmount of these finds them busy although `isBusy` saw nothing.
    func setRefuseUnmount(_ s: Set<String>) { lock.withLock { _refuseUnmount = s } }
    private var _hangOnNonForce = false
    private var _holdForce = false
    private var _vanishOnForce = false
    private var _nonForceError: MountError?
    private var _forceError: MountError?
    private var _busyMountPoints: Set<String> = []
    private var _isBusyCalls: [String] = []
    private var _passwords: [String?] = []

    init(table: FakeMountTable) { self.table = table }

    var calls: [Call] { lock.withLock { _calls } }
    var mountCalls: [String] { calls.compactMap { if case .mount(let u) = $0 { u } else { nil } } }
    var unmountCalls: [Call] { calls.filter { if case .unmount = $0 { true } else { false } } }
    var passwordsSeen: [String?] { lock.withLock { _passwords } }
    func setMountError(_ e: MountError?) { lock.withLock { _mountError = e } }
    func setMountError(_ e: MountError?, host: String) { lock.withLock { _hostErrors[host] = e } }
    /// Makes each mount wait `duration` on `clock` (outcome decided when the call starts).
    func setMountDelay(_ d: Duration?, clock: TestClock) { lock.withLock { _delay = d.map { (clock, $0) } } }
    func mountCalls(host: String) -> [String] { mountCalls.filter { URL(string: $0)?.host == host } }
    func setBusyOnNonForce(_ b: Bool) { lock.withLock { _busyOnNonForce = b } }
    /// A normal unmount never returns (a stalled dead smbfs mount).
    func setHangOnNonForce(_ b: Bool) { lock.withLock { _hangOnNonForce = b } }
    /// Forced unmounts wait until this is turned off (smbfs waiting out its reconnect to a vanished server).
    func setHoldForce(_ b: Bool) { lock.withLock { _holdForce = b } }
    /// A forced unmount removes the volume from the table at once and frees its folder only when it returns.
    func setVanishOnForce(_ b: Bool) { lock.withLock { _vanishOnForce = b } }
    func setNonForceError(_ e: MountError?) { lock.withLock { _nonForceError = e } }
    /// Forced unmounts fail with `e` (e.g. macOS refusing network-volume access) and leave the mount in place.
    func setForceError(_ e: MountError?) { lock.withLock { _forceError = e } }
    /// Mount points `isBusy` reports as having open files.
    func setBusyMountPoints(_ s: Set<String>) { lock.withLock { _busyMountPoints = s } }
    var isBusyCalls: [String] { lock.withLock { _isBusyCalls } }

    func mount(_ url: URL, account: Account, password: String?) async throws(MountError) -> String {
        let (error, delay) = lock.withLock {
            _calls.append(.mount(url.absoluteString))
            _passwords.append(password)
            return (_hostErrors[url.host ?? ""] ?? _mountError, _delay)
        }
        if let delay { try? await delay.clock.sleep(for: delay.duration) }
        if let error { throw error }
        return table.add(host: url.host ?? "", share: String(url.path.dropFirst()))
    }

    func unmount(mountPoint: String, force: Bool) async throws(MountError) {
        let (busy, hang, error, vanish) = lock.withLock {
            _calls.append(.unmount(mountPoint, force: force))
            return ((_busyOnNonForce || _refuseUnmount.contains(mountPoint)) && !force, _hangOnNonForce && !force, force ? _forceError : _nonForceError,
                    force && _vanishOnForce)
        }
        if vanish { table.vanish(mountPoint: mountPoint) }
        if hang {
            try? await Task.sleep(for: .seconds(3600))
            throw .other(-1)
        }
        while force && lock.withLock({ _holdForce }) { try? await Task.sleep(for: .milliseconds(2)) }
        if busy { throw .busy }
        if let error { throw error }
        table.remove(mountPoint: mountPoint)
    }

    func isBusy(mountPoint: String) -> Bool {
        lock.withLock {
            _isBusyCalls.append(mountPoint)
            return _busyMountPoints.contains(mountPoint)
        }
    }
}

private final class FakeProbe: Probing, @unchecked Sendable {
    private let lock = NSLock()
    private var _reachable: Set<String>
    private var _failNext = 0
    private var _blocked = false
    init(_ reachable: Set<String>) { _reachable = reachable }
    func set(_ r: Set<String>) { lock.withLock { _reachable = r } }
    /// The next `n` probes fail as if a SYN was lost.
    func failNext(_ n: Int) { lock.withLock { _failNext = n } }
    /// Every probe reports macOS Local Network privacy blocking it.
    func setBlocked(_ b: Bool) { lock.withLock { _blocked = b } }
    func isReachable(_ a: ServerAddress, timeout: Duration) async -> Bool {
        await probe(a, timeout: timeout) == .reachable
    }
    func probe(_ a: ServerAddress, timeout: Duration) async -> ProbeResult {
        lock.withLock {
            if _blocked { return .blocked }
            if _failNext > 0 { _failNext -= 1; return .unreachable }
            return _reachable.contains(a.host) ? .reachable : .unreachable
        }
    }
}

private final class FakeSnapshot: SnapshotProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var _vpn = false
    private var _ssid: String?
    func setVPN(_ v: Bool) { lock.withLock { _vpn = v } }
    func setSSID(_ s: String?) { lock.withLock { _ssid = s } }
    func snapshot(needsSSID: Bool) async -> NetworkSnapshot {
        lock.withLock {
            NetworkSnapshot(onWiFi: true, ssid: _ssid, ssidKnown: _ssid != nil,
                            tunnelAddresses: _vpn ? ["100.100.1.1"] : [])
        }
    }
}

/// Fails every read with a fixed Keychain status and counts the reads.
private final class RefusingCredentials: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private let status: OSStatus
    private var _reads = 0
    init(status: OSStatus) { self.status = status }
    var reads: Int { lock.withLock { _reads } }
    func password(host: String, account: String) throws -> String? {
        lock.withLock { _reads += 1 }
        throw CredentialStoreError.unexpectedStatus(status)
    }
    func setPassword(_ pw: String, host: String, account: String) throws {}
    func deletePassword(host: String, account: String) throws {}
}

private struct FakeResolver: HostResolving {
    var map: [String: Set<String>] = [:]
    /// Keys are the exact hosts asked for (raw, not normalized).
    func resolve(_ host: String) async -> Set<String> { map[host] ?? [] }
}

private struct ManualTriggers: TriggerSource {
    let triggers: AsyncStream<Trigger>
    let continuation: AsyncStream<Trigger>.Continuation
    init() { (triggers, continuation) = AsyncStream.makeStream(of: Trigger.self) }
}

private actor Recorder<T: Sendable> {
    private(set) var items: [T] = []
    func append(_ t: T) { items.append(t) }
}

/// First element of `stream` satisfying `match`, or nil after two seconds.
private func first<T: Sendable>(_ stream: AsyncStream<T>, where match: @escaping @Sendable (T) -> Bool) async -> T? {
    await withTaskGroup(of: T?.self) { group in
        group.addTask {
            for await value in stream where match(value) { return value }
            return nil
        }
        group.addTask {
            try? await Task.sleep(for: .seconds(2))
            return nil
        }
        let result = await group.next() ?? nil
        group.cancelAll()
        return result
    }
}

/// Awake and asleep time under the test's control.
private final class FakeTime: @unchecked Sendable {
    private let lock = NSLock()
    private var awake: Duration = .zero, asleep: Duration = .zero
    func sleep(_ d: Duration) { lock.withLock { asleep += d } }
    func stayAwake(_ d: Duration) { lock.withLock { awake += d } }
    var source: AwakeTime {
        AwakeTime(awake: { self.lock.withLock { self.awake } }, asleep: { self.lock.withLock { self.asleep } })
    }
}

/// A Keychain whose prompt stays open until `answer`.
private final class PromptingCredentials: CredentialStoring, @unchecked Sendable {
    private let lock = NSCondition()
    private var result: Result<String?, CredentialStoreError>?
    private var _reads = 0
    var reads: Int { lock.withLock { _reads } }
    func answer(_ r: Result<String?, CredentialStoreError>) { lock.withLock { result = r; lock.broadcast() } }
    func password(host: String, account: String) throws -> String? {
        lock.lock(); defer { lock.unlock() }
        _reads += 1
        while result == nil { lock.wait() }
        return try result!.get()
    }
    func setPassword(_ pw: String, host: String, account: String) throws {}
    func deletePassword(host: String, account: String) throws {}
}

// MARK: - Harness

private let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("LanLatchEngineTests-\(UUID().uuidString)")

private struct Harness {
    let engine: Engine
    let table: FakeMountTable
    let mounter: FakeMounter
    let probe: FakeProbe
    let snapshot: FakeSnapshot
    let clock: TestClock
    let logURL: URL

    init(servers: [Server], reachable: Set<String>, credentials: any CredentialStoring = InMemoryCredentialStore(),
         rawStore: Data? = nil, logURL: URL? = nil, resolver: FakeResolver = FakeResolver(),
         time: AwakeTime = FakeTime().source, timing: EngineTiming? = nil) throws {
        let dir = tempRoot.appendingPathComponent(UUID().uuidString)
        let store = ServerStore(fileURL: dir.appendingPathComponent("servers.json"))
        try store.save(servers)
        if let rawStore { try rawStore.write(to: store.fileURL) }
        table = FakeMountTable()
        mounter = FakeMounter(table: table)
        probe = FakeProbe(reachable)
        snapshot = FakeSnapshot()
        clock = TestClock()
        self.logURL = logURL ?? dir.appendingPathComponent("activity.json")
        engine = Engine(store: store, credentials: credentials, probe: probe, mounts: table, mounter: mounter,
                        snapshot: snapshot, triggers: ManualTriggers(), clock: clock,
                        resolver: resolver, activityLogURL: self.logURL,
                        timing: timing ?? Self.patient, time: time)
    }

    /// No pauses, and waits long enough for a test to control when things finish.
    static let patient = timing(keychain: .seconds(60), force: .seconds(60))
    /// Gives up waiting almost at once.
    static let brief = timing(keychain: .milliseconds(50), force: .milliseconds(50))

    private static func timing(keychain: Duration, force: Duration) -> EngineTiming {
        var t = EngineTiming()
        t.probeRetryPause = .zero
        t.keychainWait = keychain
        t.forceWait = force
        return t
    }
}

private let serverID = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!

private func nas(alternate: AlternateRoute? = nil, account: Account = .guest) -> Server {
    Server(id: serverID, displayName: "Test NAS", primary: ServerAddress(host: "nas"), alternate: alternate,
           account: account, shares: [Share(name: "A", mountAtLaunch: true), Share(name: "B", mountAtLaunch: true)])
}

private let vpnAlternate = AlternateRoute(address: ServerAddress(host: "100.1.2.3"), rule: .vpn(.tailscale))
/// VPN alternate that wins even while the primary still answers.
private let vpnAlternateNoPrefer = AlternateRoute(address: ServerAddress(host: "100.1.2.3"), rule: .vpn(.tailscale),
                                                  preferPrimaryIfReachable: false)

// MARK: - Engine tests

struct EngineTests {
    @Test func launchMountsWantedShares() async throws {
        let h = try Harness(servers: [nas()], reachable: ["nas"])
        await h.engine.handle(.launch)
        #expect(h.mounter.mountCalls == ["smb://nas/A", "smb://nas/B"])
        #expect(await h.engine.currentStatus()[serverID] == .connected(.primary))
    }

    @Test func vpnSwitchRemounts() async throws {
        let h = try Harness(servers: [nas(alternate: vpnAlternate)], reachable: ["nas"])
        await h.engine.handle(.launch)
        #expect(h.mounter.mountCalls == ["smb://nas/A", "smb://nas/B"])

        h.snapshot.setVPN(true)
        h.probe.set(["100.1.2.3"])
        await h.engine.handle(.pathChanged)

        #expect(Set(h.mounter.unmountCalls) == [.unmount("/Volumes/A", force: false), .unmount("/Volumes/B", force: false)])
        #expect(Array(h.mounter.mountCalls.suffix(2)) == ["smb://100.1.2.3/A", "smb://100.1.2.3/B"])
        #expect(await h.engine.currentStatus()[serverID] == .connected(.alternate))
        let entries = await h.engine.activityEntries()
        let change = try #require(entries.first { $0.kind == .routeChange })
        #expect(change.notification == .switched)
        #expect(change.route == .alternate)
        #expect(change.shareCount == 2)
        #expect(change.message.contains("Test NAS") && change.message.contains("alternate") && change.message.contains("2"))
    }

    @Test func deadServerEscalatesToForce() async throws {
        let h = try Harness(servers: [nas()], reachable: ["nas"])
        await h.engine.handle(.launch)
        h.probe.set([])
        h.mounter.setBusyOnNonForce(true)

        let task = Task { await h.engine.handle(.healthCheck) }
        #expect(await eventually { h.clock.activeSleepers == 1 })
        #expect(h.clock.sleepRequests.last == .seconds(5))
        #expect(!h.mounter.unmountCalls.contains(.unmount("/Volumes/A", force: true)))
        h.clock.advance(by: .seconds(5))
        await task.value

        // Normal unmounts run concurrently (any order); forced ones follow in order.
        #expect(Set(h.mounter.unmountCalls.prefix(2)) == [.unmount("/Volumes/A", force: false),
                                                          .unmount("/Volumes/B", force: false)])
        #expect(Set(h.mounter.unmountCalls.dropFirst(2)) == [.unmount("/Volumes/A", force: true),
                                                                .unmount("/Volumes/B", force: true)])
        #expect(await h.engine.currentStatus()[serverID] == .waitingForNetwork)
        let lost = await h.engine.activityEntries().filter { $0.notification == .lost }
        #expect(lost.count == 1)
    }

    @Test func friendsWiFiUnmountsAndTailscaleRemountsOnAlternate() async throws {
        var s = nas(alternate: vpnAlternate)
        s.homeWiFi = ["Home"]
        let h = try Harness(servers: [s], reachable: ["nas", "100.1.2.3"])
        h.snapshot.setSSID("Home")
        await h.engine.handle(.launch)
        #expect(h.mounter.mountCalls == ["smb://nas/A", "smb://nas/B"])

        // A friend's Wi-Fi: unmount (normally, the mounts still answer here) and mount nothing.
        h.snapshot.setSSID("Friend")
        await h.engine.handle(.pathChanged)
        #expect(Set(h.mounter.unmountCalls) == [.unmount("/Volumes/A", force: false), .unmount("/Volumes/B", force: false)])
        #expect(h.mounter.mountCalls.count == 2)
        #expect(await h.engine.currentStatus()[serverID] == .away)

        // Tailscale connects: mount through the alternate.
        h.snapshot.setVPN(true)
        await h.engine.handle(.pathChanged)
        #expect(Array(h.mounter.mountCalls.suffix(2)) == ["smb://100.1.2.3/A", "smb://100.1.2.3/B"])
        #expect(await h.engine.currentStatus()[serverID] == .connected(.alternate))

        // Home again, Tailscale still on: back to the main address.
        h.snapshot.setSSID("Home")
        await h.engine.handle(.pathChanged)
        #expect(Array(h.mounter.mountCalls.suffix(2)) == ["smb://nas/A", "smb://nas/B"])
        #expect(await h.engine.currentStatus()[serverID] == .connected(.primary))
    }

    @Test func vpnOffClearsAlternateMountsAtOnce() async throws {
        var s = nas(alternate: vpnAlternateNoPrefer)
        s.homeWiFi = ["Home"]
        let h = try Harness(servers: [s], reachable: ["nas", "100.1.2.3"])
        h.snapshot.setSSID("Home")
        h.snapshot.setVPN(true)
        await h.engine.handle(.launch)
        #expect(h.mounter.mountCalls == ["smb://100.1.2.3/A", "smb://100.1.2.3/B"])

        // Tailscale goes off: its mounts are dead. A normal unmount would hang; it must not even be tried, and
        // nothing may wait on the clock. Then the shares come back on the main address (home Wi-Fi).
        h.mounter.setHangOnNonForce(true)
        h.snapshot.setVPN(false)
        h.probe.set(["nas"])
        await h.engine.handle(.pathChanged)
        #expect(Set(h.mounter.unmountCalls) == [.unmount("/Volumes/A", force: true), .unmount("/Volumes/B", force: true)])
        #expect(h.clock.sleepRequests.isEmpty)
        #expect(Array(h.mounter.mountCalls.suffix(2)) == ["smb://nas/A", "smb://nas/B"])
        #expect(await h.engine.currentStatus()[serverID] == .connected(.primary))
        // The old volumes are gone before the new ones mount: no duplicates, no suffixed paths.
        #expect(Set(h.table.smbMounts(ownedMountPoints: []).map(\.mountPoint)) == ["/Volumes/A", "/Volumes/B"])
        let notes = await h.engine.activityEntries().compactMap(\.notification)
        #expect(Array(notes.suffix(2)) == [.switchingAfterVPN, .switched])
    }

    @Test func deadCopyThatWontUnmountIsNotMountedAgain() async throws {
        var s = nas(alternate: vpnAlternateNoPrefer)
        s.homeWiFi = ["Home"]
        let h = try Harness(servers: [s], reachable: ["nas", "100.1.2.3"])
        h.snapshot.setSSID("Home")
        h.snapshot.setVPN(true)
        await h.engine.handle(.launch)

        // The VPN goes away but macOS refuses to unmount its volumes: mounting the shares again would put
        // `A-1` and `B-1` next to them, so nothing is mounted until the old copies are gone.
        h.mounter.setForceError(.permissionDenied)
        h.snapshot.setVPN(false)
        h.probe.set(["nas"])
        await h.engine.handle(.pathChanged)
        #expect(h.mounter.mountCalls.count == 2)
        #expect(Set(h.table.smbMounts(ownedMountPoints: []).map(\.mountPoint)) == ["/Volumes/A", "/Volumes/B"])
        if case .error = await h.engine.currentStatus()[serverID] {} else { Issue.record("expected an error status") }

        // Once they unmount, the next evaluation mounts the shares from the main address.
        h.mounter.setForceError(nil)
        await h.engine.handle(.healthCheck)
        #expect(Array(h.mounter.mountCalls.suffix(2)) == ["smb://nas/A", "smb://nas/B"])
        #expect(Set(h.table.smbMounts(ownedMountPoints: []).map(\.mountPoint)) == ["/Volumes/A", "/Volumes/B"])
        #expect(await h.engine.currentStatus()[serverID] == .connected(.primary))
    }

    @Test func remountWaitsForThePendingForcedUnmountSoNamesStayPlain() async throws {
        var s = nas(alternate: vpnAlternateNoPrefer)
        s.homeWiFi = ["Home"]
        let h = try Harness(servers: [s], reachable: ["nas", "100.1.2.3"])
        h.snapshot.setSSID("Home")
        h.snapshot.setVPN(true)
        await h.engine.handle(.launch)

        // The VPN drops: the forced unmounts start, the volumes leave the table, but macOS holds their folders.
        h.mounter.setVanishOnForce(true)
        h.mounter.setHoldForce(true)
        h.snapshot.setVPN(false)
        h.probe.set(["nas"])
        await h.engine.clearVanishedVPNMounts()
        #expect(await eventually { h.mounter.unmountCalls.count == 2 })
        #expect(h.table.smbMounts(ownedMountPoints: []).isEmpty)

        // The evaluation must not mount yet: the shares would come back as `A-1` and `B-1`.
        let evaluation = Task { await h.engine.handle(.pathChanged) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(h.mounter.mountCalls.count == 2)
        h.mounter.setHoldForce(false)
        await evaluation.value
        #expect(Array(h.mounter.mountCalls.suffix(2)) == ["smb://nas/A", "smb://nas/B"])
        #expect(Set(h.table.smbMounts(ownedMountPoints: []).map(\.mountPoint)) == ["/Volumes/A", "/Volumes/B"])
        #expect(await h.engine.currentStatus()[serverID] == .connected(.primary))
    }

    @Test func aNewVolumeInTheSameFolderGetsItsOwnForcedUnmount() async throws {
        var s = nas(alternate: vpnAlternateNoPrefer)
        s.homeWiFi = ["Home"]
        let h = try Harness(servers: [s], reachable: ["nas", "100.1.2.3"])
        h.snapshot.setSSID("Home")
        h.snapshot.setVPN(true)
        await h.engine.handle(.launch)

        // The first VPN drop's forced unmounts are still running (macOS takes a minute)...
        h.mounter.setVanishOnForce(true)
        h.mounter.setHoldForce(true)
        h.snapshot.setVPN(false)
        await h.engine.clearVanishedVPNMounts()
        #expect(await eventually { h.mounter.unmountCalls.count == 2 })

        // ...when a new volume appears in the same folder and its VPN drops too. It must be forced now, not
        // after the old volume's unmount finishes.
        h.table.remove(mountPoint: "/Volumes/A")
        _ = h.table.add(host: "100.1.2.3", share: "A")
        await h.engine.clearVanishedVPNMounts()
        #expect(await eventually { h.mounter.unmountCalls.count == 3 })
        #expect(h.mounter.unmountCalls.last == .unmount("/Volumes/A", force: true))
        h.mounter.setHoldForce(false)
    }

    @Test func vpnDropClearsItsMountsBeforeTheDebouncedEvaluation() async throws {
        var s = nas(alternate: vpnAlternateNoPrefer)
        s.homeWiFi = ["Home"]
        let h = try Harness(servers: [s], reachable: ["nas", "100.1.2.3"])
        h.snapshot.setSSID("Home")
        h.snapshot.setVPN(true)
        await h.engine.handle(.launch)

        // The tunnel goes away: its mounts are forced at once, before any probe or evaluation.
        h.mounter.setHoldForce(true)
        h.snapshot.setVPN(false)
        h.probe.set(["nas"])
        await h.engine.clearVanishedVPNMounts()
        #expect(await eventually { h.mounter.unmountCalls.count == 2 })
        #expect(Set(h.mounter.unmountCalls) == [.unmount("/Volumes/A", force: true), .unmount("/Volumes/B", force: true)])

        // The evaluation waits for those same unmounts (no second forced unmount, no duplicate mounts).
        let evaluation = Task { await h.engine.handle(.pathChanged) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(h.mounter.mountCalls.count == 2)
        h.mounter.setHoldForce(false)
        await evaluation.value
        #expect(h.mounter.unmountCalls.count == 2)
        #expect(Array(h.mounter.mountCalls.suffix(2)) == ["smb://nas/A", "smb://nas/B"])
        #expect(Set(h.table.smbMounts(ownedMountPoints: []).map(\.mountPoint)) == ["/Volumes/A", "/Volumes/B"])
        #expect(await h.engine.currentStatus()[serverID] == .connected(.primary))
    }

    @Test func singleProbeFailureDoesNotUnmount() async throws {
        let h = try Harness(servers: [nas()], reachable: ["nas"])
        await h.engine.handle(.launch)
        h.probe.failNext(Engine.probeAttempts - 1)
        await h.engine.handle(.healthCheck)
        #expect(h.mounter.unmountCalls.isEmpty)
        #expect(await h.engine.currentStatus()[serverID] == .connected(.primary))
    }

    @Test func localNetworkBlockedTouchesNoMount() async throws {
        let h = try Harness(servers: [nas()], reachable: ["nas"])
        await h.engine.handle(.launch)
        h.probe.setBlocked(true)
        await h.engine.handle(.healthCheck)
        #expect(h.mounter.unmountCalls.isEmpty)
        #expect(h.clock.sleepRequests.isEmpty)
        #expect(await h.engine.currentStatus()[serverID] == .error(Engine.localNetworkBlocked))
        h.probe.setBlocked(false)
        await h.engine.handle(.healthCheck)
        #expect(await h.engine.currentStatus()[serverID] == .connected(.primary))
        #expect(h.mounter.mountCalls == ["smb://nas/A", "smb://nas/B"])
    }

    @Test func finderMountWithOtherCaseCountsAsMounted() async throws {
        let h = try Harness(servers: [nas()], reachable: ["nas"])
        _ = h.table.add(host: "nas", share: "a")
        await h.engine.handle(.launch)
        #expect(h.mounter.mountCalls == ["smb://nas/B"])
        #expect(await h.engine.mountedShares(of: serverID).keys.sorted() == ["A", "B"])
    }

    @Test func addressChangeMovesOwnedMountsOnce() async throws {
        let h = try Harness(servers: [nas()], reachable: ["nas", "nas2"])
        await h.engine.handle(.launch)
        var moved = nas()
        moved.primary = ServerAddress(host: "nas2")
        await h.engine.updateServers([moved])
        #expect(Set(h.mounter.unmountCalls) == [.unmount("/Volumes/A", force: false),
                                                 .unmount("/Volumes/B", force: false)])
        #expect(Array(h.mounter.mountCalls.suffix(2)) == ["smb://nas2/A", "smb://nas2/B"])
        #expect(h.table.shares.sorted() == ["A", "B"])
    }

    @Test func passwordFallsBackToAlternateHost() async throws {
        let creds = InMemoryCredentialStore()
        try creds.setPassword("pw", host: "100.1.2.3", account: "alice")
        let h = try Harness(servers: [nas(alternate: vpnAlternate, account: .user(name: "alice"))],
                            reachable: ["nas"], credentials: creds)
        await h.engine.handle(.launch)
        #expect(h.mounter.passwordsSeen == ["pw", "pw"])
    }

    @Test func routeChangeBusyNeverForces() async throws {
        let h = try Harness(servers: [nas(alternate: vpnAlternateNoPrefer)], reachable: ["nas"])
        await h.engine.handle(.launch)
        h.snapshot.setVPN(true)
        h.probe.set(["nas", "100.1.2.3"])  // the old route still answers: a working mount
        h.mounter.setBusyOnNonForce(true)
        await h.engine.handle(.pathChanged)

        #expect(h.mounter.unmountCalls == [.unmount("/Volumes/A", force: false)])
        #expect(h.clock.sleepRequests.isEmpty)
        #expect(await h.engine.currentStatus()[serverID] == .switchingPending(from: .primary, to: .alternate))
    }

    @Test func authFailureLatches() async throws {
        let h = try Harness(servers: [nas()], reachable: ["nas"])
        h.mounter.setMountError(.authFailed)
        await h.engine.handle(.launch)
        #expect(h.mounter.mountCalls.count == 1)
        #expect(await h.engine.currentStatus()[serverID] == .authFailed)
        #expect(await h.engine.activityEntries().contains { $0.notification == .authFailed })

        for _ in 0..<3 { await h.engine.handle(.healthCheck) }
        #expect(h.mounter.mountCalls.count == 1)
        #expect(await h.engine.currentStatus()[serverID] == .authFailed)

        await h.engine.handle(.userReconnect)
        #expect(h.mounter.mountCalls.count == 2)
    }

    @Test func accountChangeClearsAuthLatch() async throws {
        let h = try Harness(servers: [nas(account: .user(name: "alice"))], reachable: ["nas"])
        h.mounter.setMountError(.authFailed)
        await h.engine.handle(.launch)
        h.mounter.setMountError(nil)
        await h.engine.updateServers([nas(account: .user(name: "alice"))])
        #expect(h.mounter.mountCalls.count == 1)
        await h.engine.updateServers([nas(account: .user(name: "bob"))])
        #expect(h.mounter.mountCalls.count == 3)
        #expect(await h.engine.currentStatus()[serverID] == .connected(.primary))
    }

    @Test func ejectIsRespected() async throws {
        let h = try Harness(servers: [nas()], reachable: ["nas"])
        await h.engine.handle(.launch)
        h.table.remove(mountPoint: "/Volumes/A")
        await h.engine.handle(.healthCheck)
        #expect(h.mounter.mountCalls == ["smb://nas/A", "smb://nas/B"])

        await h.engine.handle(.userMountAll)
        #expect(h.mounter.mountCalls == ["smb://nas/A", "smb://nas/B", "smb://nas/A"])
    }

    @Test func networkDropKeepsShareWanted() async throws {
        let h = try Harness(servers: [nas()], reachable: ["nas"])
        await h.engine.handle(.launch)
        h.probe.set([])
        h.table.remove(mountPoint: "/Volumes/A")
        await h.engine.handle(.healthCheck)
        h.probe.set(["nas"])
        await h.engine.handle(.pathChanged)
        // A dropped with the network and B was unmounted on the dead-server path: both stay wanted.
        #expect(h.mounter.mountCalls == ["smb://nas/A", "smb://nas/B", "smb://nas/A", "smb://nas/B"])
    }

    @Test func autoReconnectOffDoesNothingAfterLaunch() async throws {
        let h = try Harness(servers: [nas()], reachable: ["nas"])
        await h.engine.setAutoReconnect(false)
        await h.engine.handle(.launch)
        #expect(h.mounter.mountCalls == ["smb://nas/A", "smb://nas/B"])

        h.probe.set([])
        await h.engine.handle(.pathChanged)
        #expect(h.mounter.unmountCalls.isEmpty)
        #expect(await h.engine.currentStatus()[serverID] == .waitingForNetwork)

        h.table.remove(mountPoint: "/Volumes/A")  // dropped while unreachable: still wanted
        await h.engine.handle(.healthCheck)
        h.probe.set(["nas"])
        await h.engine.handle(.pathChanged)
        await h.engine.handle(.wake)
        #expect(h.mounter.mountCalls == ["smb://nas/A", "smb://nas/B"])
        #expect(await h.engine.currentStatus()[serverID] == .paused)
    }

    @Test func userMountAndEject() async throws {
        let server = Server(id: serverID, displayName: "Test NAS", primary: ServerAddress(host: "nas"), alternate: nil,
                            account: .guest, shares: [Share(name: "A", mountAtLaunch: false)])
        let h = try Harness(servers: [server], reachable: ["nas"])
        await h.engine.handle(.launch)
        #expect(h.mounter.mountCalls.isEmpty)
        await h.engine.userMount(serverID: serverID, share: "A")
        #expect(h.mounter.mountCalls == ["smb://nas/A"])
        await h.engine.userEject(serverID: serverID, share: "A")
        #expect(h.mounter.unmountCalls == [.unmount("/Volumes/A", force: false)])
        await h.engine.handle(.healthCheck)
        #expect(h.mounter.mountCalls == ["smb://nas/A"])
    }

    @Test func mountPointsListsTheServersMounts() async throws {
        let h = try Harness(servers: [nas()], reachable: ["nas"])
        await h.engine.handle(.launch)
        _ = h.table.add(host: "other", share: "C")
        #expect(await h.engine.mountPoints(of: serverID) == ["/Volumes/A", "/Volumes/B"])
        #expect(await h.engine.mountPoints(of: UUID()).isEmpty)
    }

    @Test func mountedSharesMapsNamesToRealMountPoints() async throws {
        let h = try Harness(servers: [nas()], reachable: ["nas"])
        await h.engine.handle(.launch)
        _ = h.table.add(host: "other", share: "C")
        #expect(await h.engine.mountedShares(of: serverID) == ["A": "/Volumes/A", "B": "/Volumes/B"])
        #expect(await h.engine.mountedShares(of: UUID()).isEmpty)
    }

    @Test func wantedSharesFollowUserActions() async throws {
        let h = try Harness(servers: [nas()], reachable: ["nas"])
        #expect(await h.engine.wantedShares() == [serverID: ["A", "B"]])
        await h.engine.handle(.launch)
        await h.engine.userEject(serverID: serverID, share: "A")
        #expect(await h.engine.wantedShares() == [serverID: ["B"]])
        await h.engine.userMount(serverID: serverID, share: "A")
        #expect(await h.engine.wantedShares() == [serverID: ["A", "B"]])
    }

    @Test func wantedSharesToleratesDuplicateServerIDs() async throws {
        let h = try Harness(servers: [nas(), nas()], reachable: ["nas"])
        #expect(await h.engine.wantedShares() == [serverID: ["A", "B"]])
    }

    @Test func userMountWithAutoReconnectOffIsScoped() async throws {
        let other = Server(id: UUID(), displayName: "Other NAS", primary: ServerAddress(host: "nas2"), alternate: nil,
                           account: .guest, shares: [Share(name: "C", mountAtLaunch: true)])
        let first = Server(id: serverID, displayName: "Test NAS", primary: ServerAddress(host: "nas"), alternate: nil,
                           account: .guest,
                           shares: [Share(name: "A", mountAtLaunch: false), Share(name: "B", mountAtLaunch: true)])
        let h = try Harness(servers: [first, other], reachable: ["nas", "nas2"])
        await h.engine.setAutoReconnect(false)
        await h.engine.handle(.launch)
        #expect(Set(h.mounter.mountCalls) == ["smb://nas/B", "smb://nas2/C"])

        // B and C drop with the network: they stay wanted but auto-reconnect is off.
        h.probe.set([])
        h.table.remove(mountPoint: "/Volumes/B")
        h.table.remove(mountPoint: "/Volumes/C")
        await h.engine.handle(.healthCheck)
        h.probe.set(["nas", "nas2"])

        await h.engine.userMount(serverID: serverID, share: "A")
        #expect(h.mounter.mountCalls.count == 3)
        #expect(h.mounter.mountCalls.last == "smb://nas/A")
        #expect(h.mounter.unmountCalls.isEmpty)
    }

    @Test func removedServerUnmountsOnlyOwnedMounts() async throws {
        let h = try Harness(servers: [nas()], reachable: ["nas"])
        await h.engine.handle(.launch)
        _ = h.table.add(host: "nas", share: "Foreign")
        await h.engine.updateServers([])

        #expect(Set(h.mounter.unmountCalls) == [.unmount("/Volumes/A", force: false), .unmount("/Volumes/B", force: false)])
        #expect(h.table.shares == ["Foreign"])
        #expect(await h.engine.currentStatus()[serverID] == nil)
        #expect(await h.engine.activityEntries().filter { $0.kind == .unmount }.count == 2)

        // Re-adding starts from fresh state: mountAtLaunch shares are wanted again.
        await h.engine.updateServers([nas()])
        #expect(Array(h.mounter.mountCalls.suffix(2)) == ["smb://nas/A", "smb://nas/B"])
    }

    @Test func foreignMountEjectIsRespected() async throws {
        let server = Server(id: serverID, displayName: "Test NAS", primary: ServerAddress(host: "nas"), alternate: nil,
                            account: .guest, shares: [Share(name: "A", mountAtLaunch: true)])
        let h = try Harness(servers: [server], reachable: ["nas"])
        _ = h.table.add(host: "nas", share: "A")  // mounted by Finder, not LanLatch
        await h.engine.handle(.launch)
        #expect(h.mounter.mountCalls.isEmpty)

        h.table.remove(mountPoint: "/Volumes/A")
        await h.engine.handle(.healthCheck)
        #expect(h.mounter.mountCalls.isEmpty)

        await h.engine.handle(.userMountAll)
        #expect(h.mounter.mountCalls == ["smb://nas/A"])
    }

    @Test func foreignMountDropWhileUnreachableStaysWanted() async throws {
        let server = Server(id: serverID, displayName: "Test NAS", primary: ServerAddress(host: "nas"), alternate: nil,
                            account: .guest, shares: [Share(name: "A", mountAtLaunch: true)])
        let h = try Harness(servers: [server], reachable: ["nas"])
        _ = h.table.add(host: "nas", share: "A")
        await h.engine.handle(.launch)
        h.probe.set([])
        h.mounter.setBusyOnNonForce(false)
        h.table.remove(mountPoint: "/Volumes/A")
        await h.engine.handle(.healthCheck)
        h.probe.set(["nas"])
        await h.engine.handle(.pathChanged)
        #expect(h.mounter.mountCalls == ["smb://nas/A"])
    }

    // MARK: Review round 1

    private static let otherID = UUID(uuidString: "00000000-0000-0000-0000-0000000000B2")!
    private static let deadID = UUID(uuidString: "00000000-0000-0000-0000-0000000000C3")!

    private static func latchedOther(account: Account = .user(name: "alice")) -> Server {
        Server(id: otherID, displayName: "Other NAS", primary: ServerAddress(host: "nasb"), alternate: nil,
               account: account, shares: [Share(name: "B1", mountAtLaunch: true)])
    }

    private static func deadServer() -> Server {
        Server(id: deadID, displayName: "Dead NAS", primary: ServerAddress(host: "nasx"), alternate: nil,
               account: .guest, shares: [Share(name: "X1", mountAtLaunch: true)])
    }

    private static func manualServer() -> Server {
        Server(id: serverID, displayName: "Test NAS", primary: ServerAddress(host: "nas"), alternate: nil,
               account: .guest, shares: [Share(name: "A", mountAtLaunch: false)])
    }

    /// Makes "nasx" unreachable with a busy volume and starts an evaluation that blocks on the clock.
    private func startBlockedEvaluation(_ h: Harness, reachable: Set<String>, _ trigger: Trigger = .healthCheck) async -> Task<Void, Never> {
        h.probe.set(reachable)
        h.mounter.setBusyOnNonForce(true)
        let task = Task { await h.engine.handle(trigger) }
        _ = await eventually { h.clock.activeSleepers == 1 }
        return task
    }

    @Test func userMountDoesNotRetryAnotherLatchedServer() async throws {
        let h = try Harness(servers: [Self.manualServer(), Self.latchedOther()], reachable: ["nas", "nasb"])
        h.mounter.setMountError(.authFailed, host: "nasb")
        await h.engine.handle(.launch)
        #expect(h.mounter.mountCalls(host: "nasb").count == 1)
        await h.engine.userMount(serverID: serverID, share: "A")
        #expect(h.mounter.mountCalls(host: "nas") == ["smb://nas/A"])
        #expect(h.mounter.mountCalls(host: "nasb").count == 1)
        #expect(await h.engine.currentStatus()[Self.otherID] == .authFailed)
    }

    @Test func healthCheckCoalescedWithUserActionSkipsLatchedServer() async throws {
        let h = try Harness(servers: [Self.manualServer(), Self.latchedOther(), Self.deadServer()],
                            reachable: ["nas", "nasb", "nasx"])
        h.mounter.setMountError(.authFailed, host: "nasb")
        await h.engine.handle(.launch)
        let blocked = await startBlockedEvaluation(h, reachable: ["nas", "nasb"])
        let health = Task { await h.engine.handle(.healthCheck) }
        let mount = Task { await h.engine.userMount(serverID: serverID, share: "A") }
        #expect(await eventually { await h.engine.pendingWaiterCount == 2 })
        h.clock.advance(by: .seconds(5))
        await blocked.value; await health.value; await mount.value
        #expect(h.mounter.mountCalls(host: "nas") == ["smb://nas/A"])
        #expect(h.mounter.mountCalls(host: "nasb").count == 1)
    }

    @Test func pathChangeAndWakeSkipLatchedServer() async throws {
        let h = try Harness(servers: [Self.latchedOther()], reachable: ["nasb"])
        h.mounter.setMountError(.authFailed, host: "nasb")
        await h.engine.handle(.launch)
        await h.engine.handle(.pathChanged)
        await h.engine.handle(.wake)
        await h.engine.handle(.launch)
        #expect(h.mounter.mountCalls(host: "nasb").count == 1)
        await h.engine.handle(.userMountAll)
        #expect(h.mounter.mountCalls(host: "nasb").count == 2)
    }

    @Test func accountChangeDuringSlowEvaluationEndsUnlatchedAndRetried() async throws {
        let h = try Harness(servers: [Self.latchedOther()], reachable: ["nasb"])
        h.mounter.setMountError(.authFailed, host: "nasb")
        await h.engine.handle(.launch)
        // Reconnect retries nasb; that mount is slow and will fail sign-in with the old account.
        h.mounter.setMountDelay(.seconds(1), clock: h.clock)
        let reconnect = Task { await h.engine.handle(.userReconnect) }
        #expect(await eventually { h.clock.activeSleepers == 1 })
        h.mounter.setMountError(nil, host: "nasb")
        h.mounter.setMountDelay(nil, clock: h.clock)
        let update = Task { await h.engine.updateServers([Self.latchedOther(account: .user(name: "bob"))]) }
        #expect(await eventually { await h.engine.pendingWaiterCount == 1 })
        h.clock.advance(by: .seconds(1))
        await reconnect.value; await update.value
        #expect(h.mounter.mountCalls(host: "nasb").count == 3)
        #expect(await h.engine.currentStatus()[Self.otherID] == .connected(.primary))
    }

    @Test func removalDuringEvaluationLeavesNoGhostStatus() async throws {
        let h = try Harness(servers: [nas(), Self.deadServer()], reachable: ["nas", "nasx"])
        await h.engine.handle(.launch)
        let statuses = await h.engine.statusStream()
        // The dead server's own evaluation blocks on the clock while it is removed.
        let blocked = await startBlockedEvaluation(h, reachable: ["nas"])
        let update = Task { await h.engine.updateServers([nas()]) }
        #expect(await eventually { await h.engine.pendingWaiterCount == 1 })
        h.clock.advance(by: .seconds(5))
        await blocked.value; await update.value
        #expect(await h.engine.currentStatus()[Self.deadID] == nil)
        #expect(await first(statuses) { $0[Self.deadID] == nil && $0[serverID] == .connected(.primary) } != nil)
        await h.engine.handle(.healthCheck)
        #expect(Set(await h.engine.currentStatus().keys) == [serverID])
    }

    @Test func vanishThenWakeIsADrop() async throws {
        let h = try Harness(servers: [nas()], reachable: ["nas"])
        await h.engine.handle(.launch)
        h.table.remove(mountPoint: "/Volumes/A")
        await h.engine.handle(.wake)
        #expect(h.mounter.mountCalls == ["smb://nas/A", "smb://nas/B", "smb://nas/A"])
    }

    @Test func vanishThenPathChangeIsADrop() async throws {
        let h = try Harness(servers: [nas()], reachable: ["nas"])
        await h.engine.handle(.launch)
        h.table.remove(mountPoint: "/Volumes/A")
        await h.engine.handle(.pathChanged)
        #expect(h.mounter.mountCalls == ["smb://nas/A", "smb://nas/B", "smb://nas/A"])
    }

    @Test func vanishAfterUnreachableEvaluationIsADrop() async throws {
        let h = try Harness(servers: [nas()], reachable: ["nas"])
        h.mounter.setBusyOnNonForce(false)
        await h.engine.handle(.launch)
        h.probe.set([])
        await h.engine.setAutoReconnect(false)
        await h.engine.handle(.healthCheck)       // previous evaluation saw the route unreachable
        await h.engine.setAutoReconnect(true)
        h.probe.set(["nas"])
        h.table.remove(mountPoint: "/Volumes/A")
        await h.engine.handle(.healthCheck)
        #expect(h.mounter.mountCalls == ["smb://nas/A", "smb://nas/B", "smb://nas/A"])
    }

    @Test func wantsHealthCheckWhileMountedOrWaiting() async throws {
        let h = try Harness(servers: [nas()], reachable: [])
        await h.engine.handle(.launch)
        #expect(await h.engine.wantsHealthCheck())          // wanted shares not mounted (waiting)
        h.probe.set(["nas"])
        await h.engine.handle(.pathChanged)
        #expect(await h.engine.wantsHealthCheck())          // mounted
        await h.engine.userEject(serverID: serverID, share: "A")
        await h.engine.userEject(serverID: serverID, share: "B")
        #expect(!(await h.engine.wantsHealthCheck()))       // nothing wanted, nothing mounted

        let latched = try Harness(servers: [Self.latchedOther()], reachable: ["nasb"])
        latched.mounter.setMountError(.authFailed)
        await latched.engine.handle(.launch)
        #expect(!(await latched.engine.wantsHealthCheck())) // latched servers don't count
    }

    @Test func lostUsesMountsSeenAtPreviousEvaluation() async throws {
        let h = try Harness(servers: [nas()], reachable: ["nas"])
        await h.engine.handle(.launch)
        h.probe.set([])
        h.table.remove(mountPoint: "/Volumes/A")   // the system already dropped both volumes
        h.table.remove(mountPoint: "/Volumes/B")
        await h.engine.handle(.healthCheck)
        #expect(await h.engine.activityEntries().filter { $0.notification == .lost }.count == 1)
    }

    @Test func keychainErrorSkipsMountWithoutLatching() async throws {
        let credentials = RefusingCredentials(status: errSecNotAvailable)
        let h = try Harness(servers: [nas(account: .user(name: "alice"))], reachable: ["nas"], credentials: credentials)
        await h.engine.handle(.launch)
        #expect(h.mounter.mountCalls.isEmpty)
        let errors = await h.engine.activityEntries().filter { $0.kind == .error }
        #expect(errors.contains { $0.message.hasPrefix("Couldn't read the saved password from Keychain") })
        #expect(await h.engine.currentStatus()[serverID] != .authFailed)
        let reads = credentials.reads
        await h.engine.handle(.healthCheck)
        #expect(credentials.reads > reads)  // not latched: tried again
        let again = await h.engine.activityEntries().filter { $0.message.hasPrefix("Couldn't read the saved password from Keychain") }
        #expect(again.count == 1)  // but logged once
    }

    @Test func corruptStoreIsLoggedAndMovedAside() async throws {
        let h = try Harness(servers: [], reachable: [], rawStore: Data("{not json".utf8))
        #expect(await h.engine.currentStatus().isEmpty)
        let entry = try #require(await h.engine.activityEntries().first { $0.kind == .error })
        #expect(entry.message.contains("servers.json.bad"))
        let dir = h.logURL.deletingLastPathComponent()
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("servers.json.bad").path))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("servers.json").path))
    }

    @Test(arguments: [errSecUserCanceled, errSecAuthFailed])
    func refusedKeychainReadBacksOffUntilUserAction(_ status: OSStatus) async throws {
        let creds = RefusingCredentials(status: status)
        let h = try Harness(servers: [nas(account: .user(name: "alice"))], reachable: ["nas"], credentials: creds)
        await h.engine.handle(.launch)
        #expect(creds.reads == 1)
        await h.engine.handle(.healthCheck)
        await h.engine.handle(.pathChanged)
        #expect(creds.reads == 1)
        let refusals = await h.engine.activityEntries().filter { $0.kind == .error && $0.message.contains("Keychain") }
        #expect(refusals.count == 1)
        #expect(h.mounter.mountCalls.isEmpty)

        await h.engine.handle(.userReconnect)
        #expect(creds.reads == 2)
        await h.engine.handle(.healthCheck)
        #expect(creds.reads == 2)
        await h.engine.userMount(serverID: serverID, share: "A")
        #expect(creds.reads == 3)
        await h.engine.updateServers([nas(account: .user(name: "alice"))])
        #expect(creds.reads == 4)
    }

    // MARK: Mount at launch toggled in Settings

    private static func toggled(_ on: Bool) -> Server {
        Server(id: serverID, displayName: "Test NAS", primary: ServerAddress(host: "nas"), alternate: nil,
               account: .guest, shares: [Share(name: "A", mountAtLaunch: on), Share(name: "B", mountAtLaunch: true)])
    }

    @Test(arguments: [true, false])
    func turningMountAtLaunchOnMountsTheShare(autoReconnect: Bool) async throws {
        let h = try Harness(servers: [Self.toggled(false)], reachable: ["nas"])
        await h.engine.setAutoReconnect(autoReconnect)
        await h.engine.handle(.launch)
        #expect(h.mounter.mountCalls == ["smb://nas/B"])
        await h.engine.updateServers([Self.toggled(true)])
        #expect(h.mounter.mountCalls == ["smb://nas/B", "smb://nas/A"])
        #expect(await h.engine.wantedShares()[serverID] == ["A", "B"])

        await h.engine.updateServers([Self.toggled(false)])   // off: no unmount
        #expect(h.mounter.unmountCalls.isEmpty)
    }

    @Test func logSaveFailureIsLoggedOnce() async throws {
        let blocker = tempRoot.appendingPathComponent("blocker-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        try Data().write(to: blocker)   // a file where the log's directory should be
        let h = try Harness(servers: [nas()], reachable: ["nas"], logURL: blocker.appendingPathComponent("activity.json"))
        await h.engine.handle(.launch)
        await h.engine.handle(.pathChanged)
        let failures = await h.engine.activityEntries().filter { $0.kind == .error && $0.message.contains("activity log") }
        #expect(failures.count == 1)
    }

    @Test func passwordUsedButNeverLogged() async throws {
        let secret = "hunter2-very-secret"
        let creds = InMemoryCredentialStore()
        try creds.setPassword(secret, host: "nas", account: "alice")
        let h = try Harness(servers: [nas(account: .user(name: "alice"))], reachable: ["nas"], credentials: creds)
        h.mounter.setMountError(.other(13))
        await h.engine.handle(.launch)
        #expect(h.mounter.passwordsSeen.first == secret)
        h.mounter.setMountError(.authFailed)
        await h.engine.handle(.userReconnect)

        let text = await h.engine.exportLog()
        #expect(text.contains("Test NAS"))
        #expect(!text.contains(secret))
        let onDisk = try String(contentsOf: h.logURL, encoding: .utf8)
        #expect(!onDisk.contains(secret))
    }

    @Test func activityIsPersistedAndStreamed() async throws {
        let h = try Harness(servers: [nas()], reachable: ["nas"])
        let stream = await h.engine.activityStream()
        let recorder = Recorder<ActivityEntry>()
        let reader = Task { for await e in stream { await recorder.append(e) } }
        defer { reader.cancel() }
        await h.engine.handle(.launch)
        #expect(await eventually { await recorder.items.contains { $0.kind == .mount } })
        let saved = ActivityLog.load(from: h.logURL)
        #expect(saved.entries.filter { $0.kind == .mount }.count == 2)
    }

    @Test func evaluationsThatChangeNothingAreNotLogged() async throws {
        let h = try Harness(servers: [nas()], reachable: ["nas"])
        await h.engine.handle(.launch)
        let before = await h.engine.activityEntries().count
        // Network changes while everything stays mounted: nothing happens, so nothing is logged.
        for _ in 0..<5 { await h.engine.handle(.pathChanged) }
        #expect(await h.engine.activityEntries().count == before)
        // One that does something is logged with its cause, right before what it did.
        h.probe.set([])
        await h.engine.handle(.pathChanged)
        let entries = await h.engine.activityEntries().dropFirst(before)
        #expect(entries.first?.kind == .evaluation)
        #expect(entries.first?.message == "Evaluating servers (network change)")
        #expect(entries.count > 1)
    }

    @Test func statusAndMountsStreamsPublish() async throws {
        let h = try Harness(servers: [nas()], reachable: ["nas"])
        let statuses = await h.engine.statusStream()
        let mounts = await h.engine.mountsStream()
        await h.engine.handle(.launch)
        #expect(await first(statuses) { $0[serverID] == .connected(.primary) } != nil)
        #expect(await first(mounts) { $0[serverID] == ["A", "B"] } != nil)
    }

    @Test func triggersDuringEvaluationCoalesce() async throws {
        let h = try Harness(servers: [nas()], reachable: ["nas"])
        await h.engine.handle(.launch)
        h.probe.set([])
        h.mounter.setBusyOnNonForce(true)
        let first = Task { await h.engine.handle(.healthCheck) }
        #expect(await eventually { h.clock.activeSleepers == 1 })
        // Arrive while the first evaluation waits on the clock.
        let followUps = (0..<3).map { _ in Task { await h.engine.handle(.pathChanged) } }
        #expect(await eventually { await h.engine.pendingWaiterCount == 3 })
        // The server answers again, so the follow-up evaluation remounts (and so is logged).
        h.probe.set(["nas"])
        h.clock.advance(by: .seconds(5))
        await first.value
        for t in followUps { await t.value }
        let evaluations = await h.engine.activityEntries().filter { $0.kind == .evaluation }
        // launch, the timed health check (unlogged), and one coalesced path-change evaluation.
        #expect(evaluations.map(\.message) == ["Evaluating servers (launch)", "Evaluating servers (network change)"])
    }

    // MARK: R15: route health decides the path

    @Test func switchOffDeadRouteForcesBusyOwnedMountThenMountsOnNewRoute() async throws {
        let h = try Harness(servers: [nas(alternate: vpnAlternate)], reachable: ["nas"])
        await h.engine.handle(.launch)
        h.snapshot.setVPN(true)
        h.probe.set(["100.1.2.3"])       // the old route no longer answers
        h.mounter.setBusyOnNonForce(true)
        h.mounter.setBusyMountPoints(["/Volumes/A", "/Volumes/B"])

        let task = Task { await h.engine.handle(.pathChanged) }
        #expect(await eventually { h.clock.activeSleepers == 1 })
        #expect(h.clock.sleepRequests.last == .seconds(5))
        #expect(!h.mounter.unmountCalls.contains { if case .unmount(_, force: true) = $0 { true } else { false } })
        #expect(h.mounter.mountCalls(host: "100.1.2.3").isEmpty)
        h.clock.advance(by: .seconds(5))
        await task.value

        #expect(Set(h.mounter.unmountCalls.dropFirst(2)) == [.unmount("/Volumes/A", force: true),
                                                                .unmount("/Volumes/B", force: true)])
        #expect(h.mounter.mountCalls(host: "100.1.2.3") == ["smb://100.1.2.3/A", "smb://100.1.2.3/B"])
        #expect(h.mounter.isBusyCalls.isEmpty)   // never statfs a dead mount
        #expect(await h.engine.currentStatus()[serverID] == .connected(.alternate))
    }

    @Test func foreignMountOnDeadRouteIsRemovedAndShareRemountedOnLiveRoute() async throws {
        let h = try Harness(servers: [nas(alternate: vpnAlternate)], reachable: ["100.1.2.3"])
        h.snapshot.setVPN(true)
        let foreign = h.table.add(host: "nas", share: "A", mountPoint: "/Volumes/A (Finder)")  // a previous run's, or Finder's
        await h.engine.handle(.launch)

        #expect(h.mounter.unmountCalls == [.unmount(foreign, force: false)])
        #expect(h.mounter.mountCalls == ["smb://100.1.2.3/A", "smb://100.1.2.3/B"])
        #expect(h.mounter.isBusyCalls.isEmpty)
        #expect(h.table.shares.sorted() == ["A", "B"])
        #expect(await h.engine.currentStatus()[serverID] == .connected(.alternate))
    }

    @Test func busyMountOnLiveOldRouteDefersWithoutUnmounting() async throws {
        let h = try Harness(servers: [nas(alternate: vpnAlternateNoPrefer)], reachable: ["nas"])
        await h.engine.handle(.launch)
        h.snapshot.setVPN(true)
        h.probe.set(["nas", "100.1.2.3"])
        h.mounter.setBusyMountPoints(["/Volumes/A"])
        await h.engine.handle(.pathChanged)

        #expect(h.mounter.isBusyCalls.contains("/Volumes/A"))
        #expect(h.mounter.unmountCalls.isEmpty)
        #expect(h.clock.sleepRequests.isEmpty)
        #expect(await h.engine.currentStatus()[serverID] == .switchingPending(from: .primary, to: .alternate))
    }

    @Test func foreignMountOnLiveOtherRouteIsLeftAlone() async throws {
        let h = try Harness(servers: [nas(alternate: vpnAlternateNoPrefer)], reachable: ["nas", "100.1.2.3"])
        h.snapshot.setVPN(true)
        _ = h.table.add(host: "nas", share: "A", mountPoint: "/Volumes/A (Finder)")
        await h.engine.handle(.launch)
        #expect(h.mounter.unmountCalls.isEmpty)
        #expect(h.mounter.mountCalls == ["smb://100.1.2.3/B"])
    }

    // MARK: I2: IP matching in both directions

    private static func server(primary host: String) -> Server {
        Server(id: serverID, displayName: "Test NAS", primary: ServerAddress(host: host), alternate: nil,
               account: .guest, shares: [Share(name: "A", mountAtLaunch: true)])
    }

    @Test func serverByIPMatchesForeignMountByName() async throws {
        let h = try Harness(servers: [Self.server(primary: "192.168.1.20")], reachable: ["192.168.1.20"],
                            resolver: FakeResolver(map: ["nas.local": ["192.168.1.20"]]))
        _ = h.table.add(host: "nas.local", share: "A")
        await h.engine.handle(.launch)
        #expect(h.mounter.mountCalls.isEmpty)
        #expect(await h.engine.currentStatus()[serverID] == .connected(.primary))
    }

    @Test func serverByNameMatchesForeignMountByIP() async throws {
        let h = try Harness(servers: [Self.server(primary: "nas.local")], reachable: ["nas.local"],
                            resolver: FakeResolver(map: ["nas.local": ["192.168.1.20"]]))
        _ = h.table.add(host: "192.168.1.20", share: "A")
        await h.engine.handle(.launch)
        #expect(h.mounter.mountCalls.isEmpty)
        #expect(await h.engine.currentStatus()[serverID] == .connected(.primary))
    }

    @Test func serverByIPDoesNotMatchUnrelatedNamedMount() async throws {
        let h = try Harness(servers: [Self.server(primary: "192.168.1.20")], reachable: ["192.168.1.20"],
                            resolver: FakeResolver(map: ["other.local": ["192.168.1.99"]]))
        _ = h.table.add(host: "other.local", share: "A")
        await h.engine.handle(.launch)
        #expect(h.mounter.mountCalls == ["smb://192.168.1.20/A"])
    }

    // MARK: I3: invalid persisted address

    @Test func invalidPersistedAddressIsAnErrorNotACrash() async throws {
        let h = try Harness(servers: [Self.server(primary: "fe80::1%en0")], reachable: ["fe80::1%en0"])
        #expect(await h.engine.currentStatus()[serverID] != nil)  // marked at load, before any evaluation
        await h.engine.handle(.launch)
        #expect(h.mounter.mountCalls.isEmpty)
        guard case .error(let message)? = await h.engine.currentStatus()[serverID] else {
            Issue.record("expected an error status"); return
        }
        #expect(message.contains("fe80::1%en0"))
        await h.engine.handle(.healthCheck)
        let errors = await h.engine.activityEntries().filter { $0.kind == .error && $0.message == message }
        #expect(errors.count == 1)  // logged once, not at every evaluation
    }

    // MARK: I1: bounded dead-path unmount

    @Test func stalledNormalUnmountIsForcedAfterFiveSeconds() async throws {
        let h = try Harness(servers: [nas()], reachable: ["nas"])
        await h.engine.handle(.launch)
        h.probe.set([])
        h.mounter.setHangOnNonForce(true)

        let task = Task { await h.engine.handle(.healthCheck) }
        #expect(await eventually { h.clock.activeSleepers == 1 })
        #expect(await eventually { h.mounter.unmountCalls.count == 2 })
        #expect(!h.mounter.unmountCalls.contains(.unmount("/Volumes/A", force: true)))
        h.clock.advance(by: .seconds(5))
        await task.value

        #expect(Set(h.mounter.unmountCalls.dropFirst(2)) == [.unmount("/Volumes/A", force: true),
                                                                .unmount("/Volumes/B", force: true)])
        #expect(h.table.shares.isEmpty)
        #expect(await h.engine.currentStatus()[serverID] == .waitingForNetwork)
    }

    @Test func nonBusyUnmountErrorOnDeadPathForces() async throws {
        let h = try Harness(servers: [nas()], reachable: ["nas"])
        await h.engine.handle(.launch)
        h.probe.set([])
        h.mounter.setNonForceError(.other(EIO))

        let task = Task { await h.engine.handle(.healthCheck) }
        #expect(await eventually { h.clock.activeSleepers == 1 })
        h.clock.advance(by: .seconds(5))
        await task.value
        #expect(h.mounter.unmountCalls.filter { $0 == .unmount("/Volumes/A", force: true) || $0 == .unmount("/Volumes/B", force: true) }.count == 2)
        #expect(h.table.shares.isEmpty)
    }

    @Test func notMountedOnDeadPathIsNotForced() async throws {
        let h = try Harness(servers: [nas()], reachable: ["nas"])
        await h.engine.handle(.launch)
        h.probe.set([])
        h.mounter.setNonForceError(.notMounted)
        await h.engine.handle(.healthCheck)
        #expect(!h.mounter.unmountCalls.contains { if case .unmount(_, force: true) = $0 { true } else { false } })
    }
}

// MARK: - Network watcher

struct NetworkWatcherTests {
    @Test func flapProducesOneEvaluation() async throws {
        let clock = TestClock()
        let (paths, pathCont) = AsyncStream.makeStream(of: Void.self)
        let watcher = NetworkWatcher(pathChanges: paths, wakes: AsyncStream { _ in }, clock: clock,
                                     shouldHealthCheck: { false })
        let recorder = Recorder<Trigger>()
        let reader = Task { for await t in watcher.triggers { await recorder.append(t) } }
        defer { reader.cancel() }

        for i in 1...5 {
            pathCont.yield()
            #expect(await eventually { clock.sleepRequests.filter { $0 == .seconds(2) }.count == i })
            if i < 5 { clock.advance(by: .milliseconds(300)) }
        }
        // Each change is reported at once (for the VPN-drop check); the evaluation trigger is debounced.
        #expect(await recorder.items == Array(repeating: .interfacesChanged, count: 5))
        clock.advance(by: .seconds(2))
        #expect(await eventually { await recorder.items.count == 6 })
        try? await Task.sleep(for: .milliseconds(100))
        #expect(await recorder.items.filter { $0 == .pathChanged }.count == 1)
        #expect(await recorder.items.last == .pathChanged)
    }

    @Test func wakeEmitsAfterThreeSeconds() async throws {
        let clock = TestClock()
        let (wakes, wakeCont) = AsyncStream.makeStream(of: Void.self)
        let watcher = NetworkWatcher(pathChanges: AsyncStream { _ in }, wakes: wakes, clock: clock,
                                     shouldHealthCheck: { false })
        let recorder = Recorder<Trigger>()
        let reader = Task { for await t in watcher.triggers { await recorder.append(t) } }
        defer { reader.cancel() }

        wakeCont.yield()
        #expect(await eventually { clock.sleepRequests.contains(.seconds(3)) })
        clock.advance(by: .milliseconds(2900))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(await recorder.items.isEmpty)
        clock.advance(by: .milliseconds(100))
        #expect(await eventually { await recorder.items == [.wake] })
    }

    @Test func healthCheckOnlyWhenGateAllows() async throws {
        let clock = TestClock()
        let mounted = Recorder<Bool>()
        let watcher = NetworkWatcher(pathChanges: AsyncStream { _ in }, wakes: AsyncStream { _ in }, clock: clock,
                                     shouldHealthCheck: { await mounted.items.last ?? false })
        let recorder = Recorder<Trigger>()
        let reader = Task { for await t in watcher.triggers { await recorder.append(t) } }
        defer { reader.cancel() }

        #expect(await eventually { clock.sleepRequests.filter { $0 == .seconds(60) }.count == 1 })
        clock.advance(by: .seconds(60))
        #expect(await eventually { clock.sleepRequests.filter { $0 == .seconds(60) }.count == 2 })
        #expect(await recorder.items.isEmpty)
        await mounted.append(true)
        clock.advance(by: .seconds(60))
        #expect(await eventually { await recorder.items == [.healthCheck] })
    }
}


// MARK: - Order of user actions, removed shares, repeated failures

extension EngineTests {
    private static let slowID = UUID(uuidString: "00000000-0000-0000-0000-0000000000D4")!

    /// Two servers; "nasx" is slow to unmount, so actions made meanwhile land in one batch.
    private func withPendingBatch(_ actions: [@Sendable (Engine) async -> Void]) async throws -> Harness {
        let slow = Server(id: Self.slowID, displayName: "Slow NAS", primary: ServerAddress(host: "nasx"), alternate: nil,
                          account: .guest, shares: [Share(name: "X1", mountAtLaunch: true)])
        let h = try Harness(servers: [nas(), slow], reachable: ["nas", "nasx"])
        await h.engine.handle(.launch)
        h.probe.set(["nas"])
        h.mounter.setBusyOnNonForce(true)
        let blocked = Task { await h.engine.handle(.healthCheck) }
        #expect(await eventually { h.clock.activeSleepers == 1 })
        var pending: [Task<Void, Never>] = []
        for (i, action) in actions.enumerated() {
            let engine = h.engine
            pending.append(Task { await action(engine) })
            #expect(await eventually { await h.engine.pendingWaiterCount == i + 1 })
        }
        h.mounter.setBusyOnNonForce(false)
        h.clock.advance(by: .seconds(5))
        await blocked.value
        for t in pending { await t.value }
        return h
    }

    @Test func mountAfterEjectWhileBusyEndsMounted() async throws {
        let h = try await withPendingBatch([
            { await $0.userEject(serverID: serverID, share: "A") },
            { await $0.userMount(serverID: serverID, share: "A") },
        ])
        #expect(h.table.shares.contains("A"))
        #expect(await h.engine.wantedShares()[serverID] == ["A", "B"])
    }

    @Test func ejectAfterMountWhileBusyEndsEjected() async throws {
        let h = try await withPendingBatch([
            { await $0.userMount(serverID: serverID, share: "A") },
            { await $0.userEject(serverID: serverID, share: "A") },
        ])
        #expect(!h.table.shares.contains("A"))
        #expect(await h.engine.wantedShares()[serverID] == ["B"])
    }

    @Test func ejectAfterMountAllWhileBusyEndsEjected() async throws {
        let h = try await withPendingBatch([
            { await $0.handle(.userMountAll) },
            { await $0.userEject(serverID: serverID, share: "A") },
        ])
        #expect(!h.table.shares.contains("A"))
        #expect(await h.engine.wantedShares()[serverID] == ["B"])
    }

    @Test func mountAllAfterEjectWhileBusyEndsMounted() async throws {
        let h = try await withPendingBatch([
            { await $0.userEject(serverID: serverID, share: "A") },
            { await $0.handle(.userMountAll) },
        ])
        #expect(h.table.shares.contains("A"))
    }

    @Test func shareRemovedInSettingsIsNoLongerWanted() async throws {
        let h = try Harness(servers: [nas()], reachable: ["nas"])
        await h.engine.handle(.launch)
        await h.engine.userMount(serverID: serverID, share: "B")
        await h.engine.userEject(serverID: serverID, share: "B")
        await h.engine.userMount(serverID: serverID, share: "B")
        h.table.remove(mountPoint: "/Volumes/B")
        var s = nas()
        s.shares.removeAll { $0.name == "B" }
        await h.engine.updateServers([s])
        #expect(await h.engine.wantedShares()[serverID] == ["A"])
        await h.engine.handle(.userMountAll)
        #expect(await h.engine.wantedShares()[serverID] == ["A"])
    }

    @Test func sameFailureAtEveryHealthCheckIsLoggedOnce() async throws {
        let h = try Harness(servers: [nas()], reachable: ["nas"])
        h.mounter.setMountError(.shareNotFound)
        await h.engine.handle(.launch)
        func failures() async -> Int {
            await h.engine.activityEntries().filter { $0.message == "Couldn't mount A: share not found" }.count
        }
        #expect(await failures() == 1)
        for _ in 0..<5 { await h.engine.handle(.healthCheck) }
        #expect(await failures() == 1)
        // Still retried, and still shown as an error.
        #expect(h.mounter.mountCalls.filter { $0 == "smb://nas/A" }.count == 6)
        #expect(await h.engine.currentStatus()[serverID] == .error("Couldn't mount B: share not found"))
        // A user's own retry always gets an answer in the log.
        await h.engine.handle(.userReconnect)
        #expect(await failures() == 2)
        // Fixed, then broken again: news.
        h.mounter.setMountError(nil)
        await h.engine.handle(.healthCheck)
        h.mounter.setMountError(.shareNotFound)
        h.probe.set([])
        await h.engine.handle(.pathChanged)
        h.probe.set(["nas"])
        await h.engine.handle(.healthCheck)
        #expect(await failures() == 3)
    }

    /// Sign-in rejected for one share must not leave the server's other volumes hanging Finder once it is gone.
    @Test func deadMountsOfALatchedServerAreStillCleared() async throws {
        let h = try Harness(servers: [nas()], reachable: ["nas"])
        _ = h.table.add(host: "nas", share: "A")
        h.mounter.setMountError(.authFailed)
        await h.engine.handle(.launch)
        #expect(await h.engine.currentStatus()[serverID] == .authFailed)
        #expect(h.mounter.mountCalls == ["smb://nas/B"])

        // Still answering: nothing is touched and sign-in isn't retried.
        await h.engine.handle(.healthCheck)
        #expect(h.mounter.unmountCalls.isEmpty)

        h.probe.set([])
        await h.engine.handle(.pathChanged)
        #expect(h.table.shares.isEmpty)
        #expect(h.mounter.mountCalls == ["smb://nas/B"])
        #expect(await h.engine.currentStatus()[serverID] == .authFailed)
    }
}

// MARK: - Waking up, slow answers, restarts

struct EngineStabilityTests {
    private let vpnOnly = nas(alternate: vpnAlternate)

    @Test func nothingIsUnmountedWhileTheNetworkReturnsAfterAWake() async throws {
        let time = FakeTime()
        let h = try Harness(servers: [nas()], reachable: ["nas"], time: time.source)
        await h.engine.handle(.launch)
        time.sleep(.seconds(600))
        h.probe.set([])
        await h.engine.handle(.healthCheck)  // the overdue minute check, before the wake notification
        #expect(h.mounter.unmountCalls.isEmpty)
        #expect(await h.engine.currentStatus()[serverID] == .connected(.primary))

        // It looks again by itself, and carries on when the server answers.
        #expect(await eventually { h.clock.activeSleepers == 1 })
        h.probe.set(["nas"])
        h.clock.advance(by: .seconds(2))
        await h.engine.handle(.wake)
        #expect(h.mounter.unmountCalls.isEmpty && h.mounter.mountCalls.count == 2)
        #expect(await h.engine.activityEntries().allSatisfy { $0.notification != .lost })
    }

    @Test func mountsStillDeadAfterTheWakeGraceAreCleared() async throws {
        let time = FakeTime()
        let h = try Harness(servers: [nas()], reachable: ["nas"], time: time.source)
        await h.engine.handle(.launch)
        time.sleep(.seconds(600))
        h.probe.set([])
        await h.engine.handle(.healthCheck)
        #expect(h.mounter.unmountCalls.isEmpty)
        time.stayAwake(.seconds(31))
        await h.engine.handle(.healthCheck)
        #expect(h.mounter.unmountCalls.count == 2)
        #expect(await h.engine.currentStatus()[serverID] == .waitingForNetwork)
    }

    @Test func wakingOnAnotherWiFiClearsTheMainAddressAtOnce() async throws {
        let time = FakeTime()
        var s = nas()
        s.homeWiFi = ["Home"]
        let h = try Harness(servers: [s], reachable: ["nas"], time: time.source)
        h.snapshot.setSSID("Home")
        await h.engine.handle(.launch)
        time.sleep(.seconds(600))
        h.snapshot.setSSID("Friend")
        h.probe.set([])
        await h.engine.handle(.healthCheck)
        #expect(h.mounter.unmountCalls.count == 2)
    }

    @Test func vpnGetsTimeToReconnectAfterAWake() async throws {
        let time = FakeTime()
        let h = try Harness(servers: [nas(alternate: vpnAlternateNoPrefer)], reachable: ["nas", "100.1.2.3"], time: time.source)
        h.snapshot.setVPN(true)
        await h.engine.handle(.launch)
        time.sleep(.seconds(600))
        h.snapshot.setVPN(false)
        await h.engine.clearVanishedVPNMounts()
        await h.engine.handle(.pathChanged)
        #expect(h.mounter.unmountCalls.isEmpty)
        h.snapshot.setVPN(true)
        await h.engine.handle(.pathChanged)
        #expect(h.mounter.unmountCalls.isEmpty && h.mounter.mountCalls.count == 2)

        // Awake for a while: a VPN that goes away is cleared at once again.
        time.stayAwake(.seconds(31))
        h.snapshot.setVPN(false)
        await h.engine.clearVanishedVPNMounts()
        #expect(await eventually { h.mounter.unmountCalls.count == 2 })
    }

    @Test func shareDroppedDuringSleepIsMountedAgain() async throws {
        let time = FakeTime()
        let h = try Harness(servers: [nas()], reachable: ["nas"], time: time.source)
        await h.engine.handle(.launch)
        time.sleep(.seconds(600))
        h.table.remove(mountPoint: "/Volumes/A")
        await h.engine.handle(.healthCheck)
        #expect(h.table.shares.sorted() == ["A", "B"])
    }

    @Test func slowUnmountIsNotTakenForAnEject() async throws {
        let h = try Harness(servers: [nas(alternate: vpnAlternateNoPrefer)], reachable: ["nas", "100.1.2.3"])
        await h.engine.handle(.launch)
        h.snapshot.setVPN(true)
        h.mounter.setNonForceError(.timedOut)
        await h.engine.handle(.pathChanged)
        #expect(h.mounter.unmountCalls.count == 1)  // the second would wait just as long
        h.mounter.setNonForceError(nil)
        h.table.remove(mountPoint: "/Volumes/A")
        await h.engine.handle(.healthCheck)
        #expect(await h.engine.wantedShares()[serverID] == ["A", "B"])
        #expect(h.table.smbMounts(ownedMountPoints: []).map(\.host) == ["100.1.2.3", "100.1.2.3"])
    }

    // MARK: Keychain

    private func withPrompt() async throws -> (Harness, PromptingCredentials) {
        let guest = Server(id: UUID(), displayName: "Guest NAS", primary: ServerAddress(host: "nas2"), alternate: nil,
                           account: .guest, shares: [Share(name: "G", mountAtLaunch: true)])
        let c = PromptingCredentials()
        let h = try Harness(servers: [nas(account: .user(name: "alice")), guest], reachable: ["nas", "nas2"],
                            credentials: c, timing: Harness.brief)
        await h.engine.handle(.launch)
        return (h, c)
    }

    @Test func openKeychainPromptHoldsUpNothingElse() async throws {
        let (h, c) = try await withPrompt()
        #expect(h.table.shares == ["G"])
        #expect(await h.engine.currentStatus()[serverID] == .error(Engine.keychainWaiting))
        await h.engine.handle(.healthCheck)
        #expect(c.reads == 1)  // never a second prompt
        c.answer(.success("pw"))
        #expect(await eventually { h.table.shares.sorted() == ["A", "B", "G"] })
        #expect(await eventually { await h.engine.currentStatus()[serverID] == .connected(.primary) })
        #expect(c.reads == 1)  // "Allow" (once) was enough
        #expect(await h.engine.keychainReads.isEmpty)
    }

    @Test func deniedKeychainPromptIsNotShownAgain() async throws {
        let (h, c) = try await withPrompt()
        c.answer(.failure(.unexpectedStatus(errSecUserCanceled)))
        #expect(await eventually { await h.engine.currentStatus()[serverID] == .error(Engine.keychainError) })
        await h.engine.handle(.healthCheck)
        #expect(c.reads == 1)
    }

    @Test func shareMountedByHandArrivesAfterThePrompt() async throws {
        let c = PromptingCredentials()
        let h = try Harness(servers: [nas(account: .user(name: "alice"))], reachable: ["nas"], credentials: c,
                            timing: Harness.brief)
        await h.engine.setAutoReconnect(false)
        await h.engine.userMount(serverID: serverID, share: "A")
        #expect(h.table.shares.isEmpty)
        c.answer(.success("pw"))
        #expect(await eventually { h.table.shares == ["A"] })
    }

    @Test(arguments: [errSecInteractionNotAllowed, errSecInteractionRequired, errSecInDarkWake])
    func keychainThatCannotAskNowIsTriedAgain(_ status: OSStatus) async throws {
        let c = RefusingCredentials(status: status)
        let h = try Harness(servers: [nas(account: .user(name: "alice"))], reachable: ["nas"], credentials: c)
        await h.engine.handle(.launch)
        await h.engine.handle(.healthCheck)
        #expect(c.reads == 2)
        let logged = await h.engine.activityEntries().filter { $0.message.contains("Keychain") }
        #expect(logged.count == 1 && logged[0].message.contains("\(status)"))
    }

    // MARK: One server's trouble

    @Test func stuckForcedUnmountHoldsUpNeitherOthersNorTheRemount() async throws {
        let other = Server(id: UUID(), displayName: "Other", primary: ServerAddress(host: "nas2"), alternate: nil,
                           account: .guest, shares: [Share(name: "G", mountAtLaunch: false)])
        let h = try Harness(servers: [nas(alternate: vpnAlternateNoPrefer), other], reachable: ["nas", "100.1.2.3", "nas2"],
                            timing: Harness.brief)
        h.snapshot.setVPN(true)
        await h.engine.handle(.launch)
        h.mounter.setVanishOnForce(true)
        h.mounter.setHoldForce(true)
        h.snapshot.setVPN(false)
        await h.engine.handle(.pathChanged)
        #expect(await h.engine.currentStatus()[serverID] == .error(Engine.clearingVolumes))
        await h.engine.userMount(serverID: other.id, share: "G")
        #expect(h.table.shares == ["G"])
        await h.engine.handle(.healthCheck)
        #expect(h.mounter.unmountCalls.count == 2)

        // macOS lets go: the shares come back by themselves, under their plain names.
        h.mounter.setHoldForce(false)
        #expect(await eventually { h.table.shares.sorted() == ["A", "B", "G"] })
        #expect(Set(h.table.smbMounts(ownedMountPoints: []).map(\.mountPoint)) == ["/Volumes/A", "/Volumes/B", "/Volumes/G"])
        #expect(await eventually { await h.engine.currentStatus()[serverID] == .connected(.primary) })
        let notes = await h.engine.activityEntries().compactMap(\.notification)
        #expect(notes == [.switchingAfterVPN, .switched])
    }

    @Test func onlyOneMountWaitsOutItsTimeLimit() async throws {
        let h = try Harness(servers: [nas()], reachable: ["nas"])
        h.mounter.setMountError(.timedOut)
        await h.engine.handle(.launch)
        #expect(h.mounter.mountCalls == ["smb://nas/A"])
        h.mounter.setMountError(nil)
        await h.engine.handle(.healthCheck)
        #expect(h.table.shares.sorted() == ["A", "B"])
    }

    @Test func shareFoundBusyLateLeavesNoOtherShareUnmounted() async throws {
        let h = try Harness(servers: [nas(alternate: vpnAlternateNoPrefer)], reachable: ["nas", "100.1.2.3"])
        await h.engine.handle(.launch)
        h.snapshot.setVPN(true)
        h.mounter.setRefuseUnmount(["/Volumes/B"])
        await h.engine.handle(.pathChanged)
        #expect(h.table.shares.sorted() == ["A", "B"])
        #expect(await h.engine.currentStatus()[serverID] == .switchingPending(from: .primary, to: .alternate))
        #expect(!h.mounter.unmountCalls.contains(.unmount("/Volumes/B", force: true)))
        h.mounter.setRefuseUnmount([])
        await h.engine.handle(.healthCheck)
        #expect(await h.engine.currentStatus()[serverID] == .connected(.alternate))
    }

    // MARK: Restart

    /// A second engine on the same files and mounts, as after an update.
    private func relaunch(_ h: Harness) -> Engine {
        let dir = h.logURL.deletingLastPathComponent()
        return Engine(store: ServerStore(fileURL: dir.appendingPathComponent("servers.json")),
                      credentials: InMemoryCredentialStore(), probe: h.probe, mounts: h.table, mounter: h.mounter,
                      snapshot: h.snapshot, triggers: ManualTriggers(), clock: h.clock, resolver: FakeResolver(),
                      activityLogURL: h.logURL, timing: Harness.patient, time: FakeTime().source)
    }

    @Test func mountsAreStillOwnAfterARestart() async throws {
        let h = try Harness(servers: [vpnOnly], reachable: ["100.1.2.3"])
        h.snapshot.setVPN(true)
        await h.engine.handle(.launch)
        h.probe.set(["nas", "100.1.2.3"])  // home again, VPN still on
        let next = relaunch(h)
        await next.handle(.launch)
        #expect(h.table.smbMounts(ownedMountPoints: []).map(\.host) == ["nas", "nas"])
        #expect(await next.currentStatus()[serverID] == .connected(.primary))
    }

    @Test func finderMountInTheSameFolderIsNotTakenOver() async throws {
        let h = try Harness(servers: [vpnOnly], reachable: ["100.1.2.3"])
        h.snapshot.setVPN(true)
        await h.engine.handle(.launch)
        for share in ["A", "B"] {  // ejected and mounted again in Finder while LanLatch wasn't running
            h.table.remove(mountPoint: "/Volumes/\(share)")
            _ = h.table.add(host: "100.1.2.3", share: share)
        }
        h.probe.set(["nas", "100.1.2.3"])
        let next = relaunch(h)
        await next.handle(.launch)
        #expect(h.mounter.unmountCalls.isEmpty)
        #expect(await next.currentStatus()[serverID] == .connected(.alternate))  // where they really are
    }
}
