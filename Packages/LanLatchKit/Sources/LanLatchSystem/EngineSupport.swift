import Foundation
import LanLatchCore

/// How long the engine waits for things that can take arbitrarily long, so one server never holds up the others.
public struct EngineTiming: Sendable {
    /// Pause between probes: without a network each one fails at once, and three would be over in a millisecond.
    public var probeRetryPause: Duration = .seconds(1)
    /// A Keychain read still pending after this long is most likely a macOS prompt waiting for an answer.
    public var keychainWait: Duration = .seconds(5)
    /// Forced unmounts still running after this long go on in the background (macOS can need a minute).
    public var forceWait: Duration = .seconds(3)
    /// Time awake after sleep in which mounts that don't answer are left alone: Wi-Fi and VPN need a while.
    public var wakeGrace: Duration = .seconds(30)

    public init() {}
}

/// Time the Mac has spent awake and asleep since LanLatch started.
public struct AwakeTime: Sendable {
    public var awake: @Sendable () -> Duration
    public var asleep: @Sendable () -> Duration

    public init(awake: @escaping @Sendable () -> Duration, asleep: @escaping @Sendable () -> Duration) {
        self.awake = awake
        self.asleep = asleep
    }

    /// The suspending clock stops while the Mac sleeps and the continuous one doesn't: the difference is sleep.
    public static let system: AwakeTime = {
        let suspending = SuspendingClock.now, continuous = ContinuousClock.now
        return AwakeTime(awake: { SuspendingClock.now - suspending },
                         asleep: { (ContinuousClock.now - continuous) - (SuspendingClock.now - suspending) })
    }()
}

/// Runs Keychain calls off the main thread and off the engine: any of them can wait for the user to answer a
/// macOS prompt.
public enum KeychainWork {
    private static let queue = DispatchQueue(label: "app.lanlatch.keychain", attributes: .concurrent)

    public static func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { cont in queue.async { cont.resume(returning: work()) } }
    }
}

/// `task`'s value, or nil when it isn't there within `limit`. The task goes on either way.
func firstValue<T: Sendable>(of task: Task<T, Never>, within limit: Duration) async -> T? {
    let (stream, out) = AsyncStream.makeStream(of: T?.self, bufferingPolicy: .bufferingOldest(1))
    let value = Task.detached { out.yield(await task.value) }
    let timer = Task.detached {
        try? await Task.sleep(for: limit)
        out.yield(nil)
    }
    defer { value.cancel(); timer.cancel() }
    for await first in stream { return first }
    return nil
}

/// The mounts LanLatch made, kept on disk so that after a restart or an update it still knows them as its own.
struct SavedMount: Codable, Equatable {
    var mountPoint: String
    /// The volume's file-system ID, unique to a mount only until the Mac restarts (see `bootID`).
    var volumeID: UInt64
    var serverID: UUID
    var share: String
    var alternate: Bool
    var bootID: String

    static let currentBootID: String = {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return "" }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }()

    static func load(from url: URL) -> [SavedMount] {
        guard !currentBootID.isEmpty, let data = try? Data(contentsOf: url) else { return [] }
        return ((try? JSONDecoder().decode([SavedMount].self, from: data)) ?? []).filter { $0.bootID == currentBootID }
    }
}

extension Engine {
    // MARK: Waking up

    /// Notes that the Mac slept since the last call: mounts that vanished meanwhile weren't ejected by the user, and
    /// the network gets `wakeGrace` to come back.
    func noteSleep() {
        let asleep = time.asleep()
        guard asleep - lastAsleep > .seconds(1) else { return }
        lastAsleep = asleep
        networkEventSinceLastEval = true
        startSettling()
    }

    func startSettling() { settlingUntil = time.awake() + timing.wakeGrace }

    var isSettling: Bool { settlingUntil.map { time.awake() < $0 } ?? false }

    /// Looks again shortly, while the network settles after a wake.
    func scheduleRecheck() {
        guard !recheckScheduled else { return }
        recheckScheduled = true
        Task {
            try? await clock.sleep(for: Engine.recheckDelay)
            recheckScheduled = false
            enqueue(.healthCheck)
        }
    }

    // MARK: Work that finishes later

    /// Something `id` was waiting for (a Keychain answer, a forced unmount) is done: pick up where it stopped.
    func resume(_ id: UUID) {
        let shares = waitingMounts.removeValue(forKey: id) ?? []
        let act = waitingToAct.remove(id) != nil
        merge { batch in
            for share in shares.sorted() { batch.addMount(id, share) }
            if act { batch.retry.insert(id) }
            batch.causes.insert(.refresh)
        }
    }

    // MARK: Own mounts across restarts

    /// Takes back the mounts a previous run made, if the very same volumes are still mounted.
    func restoreOwnMounts() {
        guard let saved = restorable else { return }
        restorable = nil
        guard !saved.isEmpty else { return }
        let table = mountTable.smbMounts(ownedMountPoints: [])
        for s in saved where isCurrent(s.serverID) && owned[s.mountPoint] == nil {
            guard table.contains(where: {
                $0.mountPoint == s.mountPoint && $0.volumeID == s.volumeID && ShareName.same($0.share, s.share)
            }) else { continue }
            owned[s.mountPoint] = OwnedMount(serverID: s.serverID, share: s.share, route: s.alternate ? .alternate : .primary)
        }
    }

    func saveOwnMounts() {
        let table = mountTable.smbMounts(ownedMountPoints: [])
        let now = table.compactMap { m -> SavedMount? in
            guard let o = owned[m.mountPoint], let volume = m.volumeID else { return nil }
            return SavedMount(mountPoint: m.mountPoint, volumeID: volume, serverID: o.serverID, share: o.share,
                              alternate: o.route == .alternate, bootID: SavedMount.currentBootID)
        }.sorted { $0.mountPoint < $1.mountPoint }
        guard now != savedMounts, let data = try? JSONEncoder().encode(now) else { return }
        try? FileManager.default.createDirectory(at: ownMountsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Best effort: without it a restart only treats the mounts as Finder's.
        if (try? data.write(to: ownMountsURL, options: .atomic)) != nil { savedMounts = now }
    }
}
