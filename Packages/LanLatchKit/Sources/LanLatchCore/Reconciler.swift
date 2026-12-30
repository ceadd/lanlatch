import Foundation

public enum ReconcileAction: Sendable, Equatable {
    case mount(share: String, route: Route)
    case unmount(mountPoint: String, force: Bool)
    /// The mount's route doesn't answer (or no route does): normal unmount, forced after the dead-path escalation.
    case unmountDead(mountPoint: String)
    case deferSwitch(reason: String)
}

public enum Reconciler {
    /// Plans the mount/unmount actions that bring `server` onto `decided`.
    /// `current` is informational only; matching mounts by host decides.
    ///
    /// Route health decides the path (R15): a mount, owned or foreign, whose route doesn't answer in
    /// `reachability` is dead. It is unmounted with escalation, doesn't count as mounted, and its busy state
    /// is ignored. Mounts on a route that answers keep the never-force rules.
    public static func plan(server: Server, decided: Route, current: Route?, mounts: [MountRecord],
                            wanted: WantedSet, busyMountPoints: Set<String>,
                            resolved: [String: Set<String>], reachability: Reachability) -> [ReconcileAction] {
        _ = current

        // Classify this server's mounts by route. Identical hosts count as primary.
        func route(of mount: MountRecord) -> Route? {
            for r in [Route.primary, .alternate] {
                if let a = server.address(for: r),
                   HostMatcher.sameHost(mount.host, a.host, resolved: resolved) { return r }
            }
            return nil
        }
        let mine: [(mount: MountRecord, route: Route)] = mounts.compactMap { m in
            route(of: m).map { (m, $0) }
        }

        let dead = mine.filter { !reachability.answers($0.route) }
        let live = mine.filter { reachability.answers($0.route) }
        let deadActions: [ReconcileAction] = dead.map { .unmountDead(mountPoint: $0.mount.mountPoint) }

        if decided == .none {
            // Nowhere to connect (e.g. not on a home network): dead mounts escalate; LanLatch's working mounts are
            // unmounted normally (never forced); Finder's working mounts are the user's and stay.
            return deadActions + live.filter { $0.mount.ownedByLanLatch }
                .map { .unmount(mountPoint: $0.mount.mountPoint, force: false) }
        }

        let otherRoute: Route = decided == .primary ? .alternate : .primary
        let movers = live.filter { $0.route == otherRoute && $0.mount.ownedByLanLatch }.map(\.mount)
        if movers.contains(where: { busyMountPoints.contains($0.mountPoint) }) {
            // The switch waits, but a share that isn't mounted anywhere needn't: it goes to the new address now.
            let mounted = Set(live.map { ShareName.key($0.mount.share) })
            return deadActions + server.shares
                .filter { wanted.contains($0.name) && !mounted.contains(ShareName.key($0.name)) }
                .map { .mount(share: $0.name, route: decided) } + [.deferSwitch(reason: "files open")]
        }

        // Share names are case-insensitive: Finder's `media` is LanLatch's `Media`.
        let mountedShares = Set(live.map { ShareName.key($0.mount.share) })
        let moverShares = Set(movers.map { ShareName.key($0.share) })
        let onDecided = Set(live.filter { $0.route == decided }.map { ShareName.key($0.mount.share) })
        var actions = deadActions + movers.map { .unmount(mountPoint: $0.mountPoint, force: false) }
        for share in server.shares where wanted.contains(share.name) {
            let name = ShareName.key(share.name)
            if !mountedShares.contains(name) || (moverShares.contains(name) && !onDecided.contains(name)) {
                actions.append(.mount(share: share.name, route: decided))
            }
        }
        return actions
    }
}

extension Reachability {
    /// Whether `route`'s address answered; `.none` never does.
    public func answers(_ route: Route) -> Bool {
        switch route {
        case .primary: primary
        case .alternate: alternate
        case .none: false
        }
    }
}
