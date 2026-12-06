import AppKit
import Foundation
import Network
import SystemConfiguration

public enum Trigger: Sendable, Equatable {
    case launch, pathChanged, wake, healthCheck, userReconnect, userMountAll
    /// Undebounced: the interfaces changed just now. Lets the engine clear mounts on a VPN that went away
    /// before macOS gives up on them ("Server connections interrupted" after about 5 s).
    case interfacesChanged
}

public protocol TriggerSource: Sendable {
    var triggers: AsyncStream<Trigger> { get }
}

/// Merges debounced network path changes, wake from sleep and a periodic health check into one stream.
/// The health check runs while anything is mounted or a server is waiting to remount (see `Engine.wantsHealthCheck()`).
public final class NetworkWatcher: TriggerSource {
    public static let debounce: Duration = .seconds(2)
    public static let wakeDelay: Duration = .seconds(3)
    public static let healthInterval: Duration = .seconds(60)

    public let triggers: AsyncStream<Trigger>
    private let tasks: [Task<Void, Never>]
    private let resources: SystemResources?

    /// Test seam: path changes and wakes come from the given streams, timing from `clock`.
    /// `.healthCheck` is emitted every 60 s only while `shouldHealthCheck()` returns true.
    public convenience init(pathChanges: AsyncStream<Void>, wakes: AsyncStream<Void>, clock: any Clock<Duration>,
                            shouldHealthCheck: @escaping @Sendable () async -> Bool) {
        self.init(pathChanges: pathChanges, wakes: wakes, clock: clock, shouldHealthCheck: shouldHealthCheck,
                  resources: nil)
    }

    /// Production: `NWPathMonitor`, `NSWorkspace.didWakeNotification`, and System Configuration change
    /// notifications for interface addresses, links and the Wi-Fi network (a VPN such as Tailscale, or a move
    /// between Wi-Fi networks, doesn't always change the default path). Nothing is polled: `networkSignature` is
    /// read only when one of those notifications arrives, to drop the ones that change nothing a rule looks at. Pass `Engine.wantsHealthCheck()` as the gate; the engine is created after the watcher, so
    /// capture it through a holder that is filled in once the engine exists.
    public convenience init(clock: any Clock<Duration> = ContinuousClock(),
                            networkSignature: @escaping @Sendable () -> String = { "" },
                            shouldHealthCheck: @escaping @Sendable () async -> Bool) {
        let resources = SystemResources(signature: networkSignature)
        self.init(pathChanges: resources.pathChanges, wakes: resources.wakes, clock: clock,
                  shouldHealthCheck: shouldHealthCheck, resources: resources)
    }

    private init(pathChanges: AsyncStream<Void>, wakes: AsyncStream<Void>, clock: any Clock<Duration>,
                 shouldHealthCheck: @escaping @Sendable () async -> Bool, resources: SystemResources?) {
        let (stream, out) = AsyncStream.makeStream(of: Trigger.self)
        triggers = stream
        self.resources = resources

        let paths = Task {
            var pending: Task<Void, Never>?
            for await _ in pathChanges {
                out.yield(.interfacesChanged)
                pending?.cancel()
                pending = Task {
                    do { try await clock.sleep(for: Self.debounce) } catch { return }
                    guard !Task.isCancelled else { return }
                    out.yield(.pathChanged)
                }
            }
            pending?.cancel()
        }
        let wake = Task {
            for await _ in wakes {
                do { try await clock.sleep(for: Self.wakeDelay) } catch { return }
                out.yield(.wake)
            }
        }
        let health = Task {
            while !Task.isCancelled {
                do { try await clock.sleep(for: Self.healthInterval) } catch { return }
                if await shouldHealthCheck() { out.yield(.healthCheck) }
            }
        }
        tasks = [paths, wake, health]
        out.onTermination = { _ in
            paths.cancel(); wake.cancel(); health.cancel()
        }
    }

    deinit {
        tasks.forEach { $0.cancel() }
    }
}

/// Owns the path monitor and the wake observer for the lifetime of a production watcher.
private final class SystemResources: @unchecked Sendable {
    let pathChanges: AsyncStream<Void>
    let wakes: AsyncStream<Void>
    private let monitor = NWPathMonitor()
    private var wakeObserver: NSObjectProtocol?
    private let changes: ChangeFilter
    private var store: SCDynamicStore?

    init(signature: @escaping @Sendable () -> String) {
        let (paths, pathOut) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let (wakes, wakeOut) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        pathChanges = paths
        self.wakes = wakes
        let first = FirstUpdate()
        // The monitor reports the current path right after start; only later updates are changes.
        monitor.pathUpdateHandler = { _ in
            if first.consume() { return }
            pathOut.yield()
        }
        let queue = DispatchQueue(label: "app.lanlatch.path")
        monitor.start(queue: queue)
        // configd posts these when an interface gains or loses an address (VPN tunnels included), a link goes up
        // or down, or Wi-Fi joins another network. No timer: the app sleeps until something changes.
        let changes = ChangeFilter(signature: signature) { pathOut.yield() }
        self.changes = changes
        store = Self.watchNetworkKeys(queue: queue, filter: changes)
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { _ in wakeOut.yield() }
    }

    deinit {
        monitor.cancel()
        if let store { SCDynamicStoreSetDispatchQueue(store, nil) }
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
    }
}

extension SystemResources {
    /// Keys whose changes can alter `NetworkSnapshot`: per-interface IPv4 and link state (Wi-Fi, Ethernet,
    /// utun tunnels), the Wi-Fi association (SSID), the primary IPv4 service, and VPN services' IPv4.
    static let watchedPatterns = [
        "State:/Network/Interface/[^/]+/(IPv4|Link|AirPort)",
        "State:/Network/Global/IPv4",
        "State:/Network/Service/[^/]+/IPv4",
    ]

    fileprivate static func watchNetworkKeys(queue: DispatchQueue, filter: ChangeFilter) -> SCDynamicStore? {
        var context = SCDynamicStoreContext(version: 0, info: Unmanaged.passUnretained(filter).toOpaque(),
                                            retain: nil, release: nil, copyDescription: nil)
        let callback: SCDynamicStoreCallBack = { _, _, info in
            guard let info else { return }
            Unmanaged<ChangeFilter>.fromOpaque(info).takeUnretainedValue().changed()
        }
        guard let store = SCDynamicStoreCreate(nil, "app.lanlatch.network" as CFString, callback, &context),
              SCDynamicStoreSetNotificationKeys(store, nil, watchedPatterns as CFArray),
              SCDynamicStoreSetDispatchQueue(store, queue) else { return nil }
        return store
    }
}

/// Passes on a configd notification only when the network signature actually changed (e.g. not for a Wi-Fi
/// scan refreshing the AirPort key). Used only on the watcher's serial queue.
private final class ChangeFilter: @unchecked Sendable {
    private let signature: @Sendable () -> String
    private let onChange: @Sendable () -> Void
    private var last: String

    init(signature: @escaping @Sendable () -> String, onChange: @escaping @Sendable () -> Void) {
        self.signature = signature
        self.onChange = onChange
        last = signature()
    }

    func changed() {
        let now = signature()
        guard now != last else { return }
        last = now
        onChange()
    }
}

private final class FirstUpdate: @unchecked Sendable {
    private let lock = NSLock()
    private var seen = false
    /// True exactly once, on the first call.
    func consume() -> Bool {
        lock.withLock {
            defer { seen = true }
            return !seen
        }
    }
}
