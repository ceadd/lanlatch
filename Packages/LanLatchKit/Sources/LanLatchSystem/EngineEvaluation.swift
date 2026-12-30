import Foundation
import LanLatchCore

/// Per-server evaluation: probe, decide, detect ejects, plan, execute, update status and log.
extension Engine {
    private struct Outcome {
        var mounted = 0
        var errors: [String] = []
        var deferred = false
        /// What the rest of the work waits for (a Keychain answer, old volumes being cleared); the server is
        /// resumed when it's done.
        var waiting: String?
    }

    static let keychainWaiting = "Waiting for Keychain access; answer the macOS prompt"
    static let clearingVolumes = "Clearing the old volumes; your shares will be back in about a minute"


    static let keychainError = "Couldn't read the saved password from Keychain"
    static let localNetworkBlocked = "macOS is blocking Local Network access; allow LanLatch in System Settings › Privacy & Security › Local Network"

    /// Evaluates one server. After every await it re-checks that the server is still configured,
    /// so no state is written for a removed server.
    func evaluate(server s: Server, snapshot: NetworkSnapshot, table: [MountRecord], plan: Plan) async {
        let latched = authLatched.contains(s.id)
        // A server whose sign-in was rejected isn't retried until the user acts. Volumes it still has are looked
        // after, though: once they go dead they must be cleared, or Finder hangs on them.
        let cleanupOnly = !plan.mayEvaluate(s.id, latched: latched)
        if cleanupOnly {
            guard lastSeen.values.contains(where: { $0.serverID == s.id }) else { return }
        } else if latched {
            authLatched.remove(s.id)  // a user retry; re-latched if sign-in fails again
        }
        if let problem = Self.addressProblem(s) {
            if statuses[s.id] != .error(problem) { record(.error, s, problem) }
            setStatus(.error(problem), for: s.id)
            return
        }
        let acts = plan.acts(s.id)

        let resolved = await resolve(server: s, table: table)
        guard isCurrent(s.id) else { return }
        resolvedHosts[s.id] = resolved
        let mine = table.filter { route(of: $0, server: s, resolved: resolved) != nil }

        let mountedRoutes = Set(mine.compactMap { route(of: $0, server: s, resolved: resolved) })
        let probed = await reachability(for: s, snapshot: snapshot, mounted: mountedRoutes)
        guard isCurrent(s.id) else { return }
        if probed.blocked {
            // Says nothing about the server: touch no mount until macOS lets LanLatch reach the network again.
            remember(mine, server: s, resolved: resolved)
            if cleanupOnly { return }
            if statuses[s.id] != .error(Self.localNetworkBlocked) { record(.error, s, Self.localNetworkBlocked) }
            setStatus(.error(Self.localNetworkBlocked), for: s.id)
            return
        }
        let reach = probed.reach
        let decided = RouteDecider.decide(server: s, snapshot: snapshot, reachability: reach)
        let away = RouteDecider.allowed(server: s, snapshot: snapshot) == AllowedRoutes(primary: false, alternate: false)
        let previousRoute = currentRoute[s.id]
        let hadMounts = lastSeen.values.contains { $0.serverID == s.id }
        let previousReach = lastReachability[s.id]
        lastReachability[s.id] = reach
        detectEjects(server: s, table: table, reach: reach, previous: previousReach, networkEvent: plan.networkEvent,
                     acts: acts)

        let busy = acts ? busyMountPoints(server: s, decided: decided, reach: reach, mounts: mine, resolved: resolved) : []
        var actions = Reconciler.plan(server: s, decided: decided, current: previousRoute, mounts: table,
                                      wanted: wanted[s.id] ?? .initial(s), busyMountPoints: busy, resolved: resolved,
                                      reachability: reach)

        guard acts else {
            remember(mine, server: s, resolved: resolved)
            setStatus(passiveStatus(server: s, decided: decided, away: away, plan: actions,
                                    shown: shownRoute(decided, mounts: mine, server: s, resolved: resolved)), for: s.id)
            return
        }

        // Just awake and nothing answers yet: Wi-Fi or the VPN is probably still connecting. Forcing the volumes off
        // now would cost open files their connection for nothing, so they get a moment first.
        // The same goes for a server that always uses its VPN: don't move it to the main address meanwhile.
        let vpnMayReturn = probed.knownDown.contains(.alternate) && s.alternate?.preferPrimaryIfReachable == false
        if isSettling, decided == .none || vpnMayReturn {
            let dead = Set(actions.compactMap { if case .unmountDead(let mountPoint) = $0 { mountPoint } else { nil } })
            let mayReturn = mine.filter { dead.contains($0.mountPoint) }.allSatisfy { m in
                guard let r = route(of: m, server: s, resolved: resolved) else { return false }
                if decided != .none { return r == .alternate }
                return Self.mayReturn(r, server: s, snapshot: snapshot, knownDown: probed.knownDown)
            }
            if !dead.isEmpty, mayReturn {
                remember(mine, server: s, resolved: resolved)
                scheduleRecheck()
                return
            }
        }

        if cleanupOnly, decided != .none {
            // Nothing can be mounted, so working volumes stay where they are.
            actions.removeAll { if case .unmountDead = $0 { false } else { true } }
        }
        previousProblems[s.id] = problems[s.id]
        problems[s.id] = []

        var outcome = Outcome()
        var password: String?
        if actions.contains(where: { if case .mount = $0 { true } else { false } }) {
            let read = await readPassword(for: s)
            guard isCurrent(s.id) else { return }
            switch read {
            case .ready(let pw):
                password = pw
            case .failed, .waiting:
                // Not an auth failure: don't latch. A refused read waits for a user action; others retry.
                if case .waiting = read {
                    outcome.waiting = Self.keychainWaiting
                } else {
                    outcome.errors.append(Self.keychainError)
                }
                actions.removeAll { if case .mount = $0 { true } else { false } }
            }
        }
        let immediate = Set(mine.filter { m in
            route(of: m, server: s, resolved: resolved).map { probed.knownDown.contains($0) } ?? false
        }.map(\.mountPoint))
        // Say so before the remount starts. Old mounts on a vanished VPN must clear first, and macOS holds them
        // for about a minute; the result replaces this notification.
        if let previousRoute, previousRoute != .none, decided != .none, decided != previousRoute,
           announcedSwitch[s.id] != decided,
           actions.contains(where: { if case .mount = $0 { true } else { false } }),
           !actions.contains(where: { if case .deferSwitch = $0 { true } else { false } }) {
            let planned = Set(actions.compactMap { if case .mount(let share, _) = $0 { ShareName.key(share) } else { nil } })
            announcedSwitch[s.id] = decided
            let waits = !immediate.isEmpty || !pendingForces(server: s.id, shares: planned).isEmpty
            record(.info, s, "Switching \(s.displayName) to its \(Self.name(decided)) address…"
                   + (waits ? " (clearing the old VPN volumes first)" : ""),
                   notification: waits ? .switchingAfterVPN : .switching, route: decided)
        }
        await execute(actions, server: s, decided: decided, previousRoute: previousRoute, resolved: resolved,
                      mounts: mine, password: password, immediate: immediate, outcome: &outcome)
        guard isCurrent(s.id) else { return }

        if outcome.waiting != nil {
            waitingToAct.insert(s.id)
        } else {
            waitingToAct.remove(s.id)
            if !outcome.deferred {
                currentRoute[s.id] = decided
                announcedSwitch[s.id] = nil
            }
        }
        logRouteTransition(server: s, from: previousRoute, to: decided, away: away, hadMounts: hadMounts,
                           outcome: outcome)
        let after = mountTable.smbMounts(ownedMountPoints: Set(owned.keys))
            .filter { route(of: $0, server: s, resolved: resolved) != nil }
        remember(after, server: s, resolved: resolved)
        setStatus(finalStatus(server: s, decided: decided, away: away, previousRoute: previousRoute,
                              outcome: outcome,
                              shown: shownRoute(decided, mounts: after, server: s, resolved: resolved)), for: s.id)
    }

    /// Mounts one share on the decided route without touching anything else (auto-reconnect off).
    func mountManually(share: String, server s: Server, snapshot: NetworkSnapshot) async {
        authLatched.remove(s.id)  // an explicit user retry
        let table = mountTable.smbMounts(ownedMountPoints: Set(owned.keys))
        let resolved = await resolve(server: s, table: table)
        guard isCurrent(s.id) else { return }
        let copies = table.compactMap { m -> (mount: MountRecord, route: Route)? in
            guard ShareName.same(m.share, share), let r = route(of: m, server: s, resolved: resolved) else { return nil }
            return (m, r)
        }
        let probed = await reachability(for: s, snapshot: snapshot, mounted: Set(copies.map(\.route)))
        guard isCurrent(s.id) else { return }
        if probed.blocked {
            record(.error, s, "Couldn't mount \(share): \(Self.localNetworkBlocked)")
            return
        }
        let reach = probed.reach
        let decided = RouteDecider.decide(server: s, snapshot: snapshot, reachability: reach)
        guard decided != .none else {
            record(.error, s, "Couldn't mount \(share): \(Self.describe(.unreachable))")
            return
        }
        // Already mounted on a route that answers.
        if copies.contains(where: { reach.answers($0.route) }) { return }
        // A copy on a dead route would make macOS mount the share again next to it (`Share-1`): clear it first (R15).
        let dead = copies.map(\.mount.mountPoint)
        if !dead.isEmpty {
            await unmountDead(dead, server: s)
            guard isCurrent(s.id) else { return }
            if copies.contains(where: { runningForce(for: $0.mount) != nil }) {
                waitingMounts[s.id, default: []].insert(share)
                return
            }
            if !stillMounted(dead).isEmpty {
                record(.error, s, "Couldn't mount \(share): its old volume is still mounted")
                return
            }
        }
        let pending = await waitForPendingForces(server: s, shares: [ShareName.key(share)])
        if !pending.running.isEmpty {
            waitingMounts[s.id, default: []].insert(share)
            return
        }
        if !pending.failed.isEmpty {
            record(.error, s, "Couldn't mount \(share): its old volume is still mounted")
            return
        }
        guard isCurrent(s.id) else { return }
        let read = await readPassword(for: s)
        guard isCurrent(s.id) else { return }
        if case .waiting = read { waitingMounts[s.id, default: []].insert(share) }
        guard case .ready(let password) = read else { return }
        let result = await mountShare(share, route: decided, server: s, resolved: resolved, password: password)
        if case .authFailed = result { setStatus(.authFailed, for: s.id) }
    }

    /// Records the server's current mounts for eject detection at the next evaluation.
    private func remember(_ mounts: [MountRecord], server s: Server, resolved: [String: Set<String>]) {
        lastSeen = lastSeen.filter { $0.value.serverID != s.id }
        for m in mounts {
            guard let r = route(of: m, server: s, resolved: resolved) else { continue }
            lastSeen[m.mountPoint] = OwnedMount(serverID: s.id, share: m.share, route: r)
        }
    }

    // MARK: Steps

    struct Probed {
        var reach: Reachability
        /// macOS Local Network privacy refused a probe, so `reach` says nothing about the server.
        var blocked: Bool
        /// Routes known to be gone without probing: the alternate while its VPN is disconnected.
        var knownDown: Set<Route> = []
    }

    /// Probes, in parallel, the addresses the rules allow now plus any a mount of this server sits on (its health
    /// decides whether it is unmounted normally or escalated, R15). Others are never tried, e.g. the main address on
    /// a friend's Wi-Fi. `mounted`: routes a mount of this server sits on now.
    /// A route that answered last time or carries a mount must fail `probeAttempts` probes in a row before it
    /// counts as dead: one lost SYN must never force-unmount working shares.
    func reachability(for s: Server, snapshot: NetworkSnapshot, mounted: Set<Route>) async -> Probed {
        let previous = lastReachability[s.id]
        let seenOn = Set(lastSeen.values.filter { $0.serverID == s.id }.map(\.route))
        let allowed = RouteDecider.allowed(server: s, snapshot: snapshot)
        func wanted(_ route: Route) -> Bool { allowed.contains(route) || mounted.contains(route) || seenOn.contains(route) }
        func confirm(_ route: Route) -> Bool {
            mounted.contains(route) || seenOn.contains(route) || previous?.answers(route) == true
        }
        let probe = self.probe, pause = timing.probeRetryPause
        @Sendable func check(_ address: ServerAddress?, retry: Bool) async -> ProbeResult {
            guard let address else { return .unreachable }
            var result = await probe.probe(address, timeout: Engine.probeTimeout)
            var attempt = 1
            while retry && result == .unreachable && attempt < Engine.probeAttempts {
                if pause > .zero { try? await Task.sleep(for: pause) }
                result = await probe.probe(address, timeout: Engine.probeTimeout)
                attempt += 1
            }
            return result
        }
        // The alternate goes through the server's VPN: with the VPN off it can't answer, so don't spend seconds
        // probing (and retrying) it before clearing its mounts.
        var knownDown: Set<Route> = []
        if case .vpn? = s.alternate?.rule, !RouteDecider.vpnConnected(s, snapshot) { knownDown.insert(.alternate) }
        let primaryAddress: ServerAddress? = wanted(.primary) ? s.primary : nil
        let alternateAddress: ServerAddress? = wanted(.alternate) && !knownDown.contains(.alternate)
            ? s.alternate?.address : nil
        let retryPrimary = confirm(.primary), retryAlternate = confirm(.alternate)
        async let p = check(primaryAddress, retry: retryPrimary)
        async let a = check(alternateAddress, retry: retryAlternate)
        let (pr, ar) = await (p, a)
        return Probed(reach: Reachability(primary: pr == .reachable, alternate: ar == .reachable),
                      blocked: pr == .blocked || ar == .blocked, knownDown: knownDown)
    }

    /// A mount of this server (owned or foreign) seen last time that vanished without the Engine unmounting
    /// it counts as a user eject only if its route answered at the previous evaluation, no path change or
    /// wake arrived since, and the route still answers now. Otherwise it was a network drop and the share
    /// stays wanted.
    private func detectEjects(server s: Server, table: [MountRecord], reach: Reachability,
                              previous: Reachability?, networkEvent: Bool, acts: Bool) {
        let present = Set(table.map(\.mountPoint))
        for (mountPoint, mount) in owned where mount.serverID == s.id && !present.contains(mountPoint) {
            owned[mountPoint] = nil
        }
        func answers(_ r: Reachability?, _ route: Route) -> Bool {
            guard let r else { return false }
            return route == .primary ? r.primary : r.alternate
        }
        for (mountPoint, mount) in lastSeen where mount.serverID == s.id && !present.contains(mountPoint) {
            lastSeen[mountPoint] = nil
            // LanLatch is still forcing it off, or its own slow unmount finished after all.
            if forcing.values.contains(where: { $0.mountPoint == mountPoint }) { continue }
            if slowUnmounts.removeValue(forKey: mountPoint) != nil {
                record(.unmount, s, "Unmounted \(mountPoint)")
                continue
            }
            if !networkEvent && answers(previous, mount.route) && answers(reach, mount.route) {
                wanted[s.id]?.userEjected(mount.share)
                record(.info, s, "\(mount.share) was ejected; it won't be remounted automatically")
            } else {
                record(.info, s, "\(mount.share) disconnected")
            }
        }
        // Still mounted: noted again if this evaluation's try is slow too, else a later eject is the user's.
        if acts { slowUnmounts = slowUnmounts.filter { $0.value != s.id || !present.contains($0.key) } }
    }

    /// Resolves the server's hosts and the raw hosts of mounts that don't match them by name, so matching can
    /// compare IP sets in both directions (a server by IP, a mount by name, or the reverse). Skipped when every
    /// mount matches by name. Keys are normalized hosts; lookups are cached for the current batch.
    func resolve(server s: Server, table: [MountRecord]) async -> [String: Set<String>] {
        let hosts = [s.primary.host] + (s.alternate.map { [$0.address.host] } ?? [])
        let names = Set(hosts.map(HostMatcher.normalize))
        let unmatched = table.filter { !names.contains(HostMatcher.normalize($0.host)) }.map(\.rawHost)
        guard !unmatched.isEmpty else { return [:] }
        var out: [String: Set<String>] = [:]
        var lookups: [String] = []
        for host in Set(hosts + unmatched) {
            if let cached = resolveCache[host] {
                out[HostMatcher.normalize(host), default: []].formUnion(cached)
            } else {
                lookups.append(host)
            }
        }
        let fresh = await withTaskGroup(of: (String, Set<String>).self) { group in
            for host in lookups {
                group.addTask { (host, await self.resolver.resolve(host)) }
            }
            var found: [String: Set<String>] = [:]
            for await (host, ips) in group { found[host] = ips }
            return found
        }
        for (host, ips) in fresh {
            resolveCache[host] = ips
            out[HostMatcher.normalize(host), default: []].formUnion(ips)
        }
        return out
    }

    /// Owned mounts on the route that is not decided, checked for open files. Only while that route answers:
    /// a dead mount is never checked, since `statfs` on it can block (R15).
    private func busyMountPoints(server s: Server, decided: Route, reach: Reachability, mounts: [MountRecord],
                                 resolved: [String: Set<String>]) -> Set<String> {
        guard decided != .none else { return [] }
        let other: Route = decided == .primary ? .alternate : .primary
        guard reach.answers(other) else { return [] }
        return Set(mounts.filter {
            $0.ownedByLanLatch && route(of: $0, server: s, resolved: resolved) == other
                && mounter.isBusy(mountPoint: $0.mountPoint)
        }.map(\.mountPoint))
    }

    /// `immediate`: dead mounts whose route is known gone (VPN off): force-unmounted at once, without the gentle try.
    /// `mounts`: the server's mounts when the plan was made, to name the share of a mount point.
    private func execute(_ plan: [ReconcileAction], server s: Server, decided: Route, previousRoute: Route?,
                         resolved: [String: Set<String>], mounts: [MountRecord], password: String?,
                         immediate: Set<String> = [], outcome: inout Outcome) async {
        func shareKey(of mountPoint: String) -> String? {
            mounts.first { $0.mountPoint == mountPoint }.map { ShareName.key($0.share) }
        }
        // Shares whose old copy is still mounted: mounting them again would make macOS add `Share-1` next to it.
        var blocked = Set<String>()
        var clearing = Set<String>()
        // Dead mounts go first, so their shares can be mounted again on the decided route.
        let dead = plan.compactMap { if case .unmountDead(let mountPoint) = $0 { mountPoint } else { nil } }
        let forced = Set(mounts.filter { runningForce(for: $0) != nil }.map(\.mountPoint))
        let now = dead.filter { immediate.contains($0) || forced.contains($0) }
        if !now.isEmpty {
            await forceUnmount(now, server: s)
            guard isCurrent(s.id) else { return }
        }
        let gentle = dead.filter { !now.contains($0) }
        if !gentle.isEmpty {
            await unmountDead(gentle, server: s)
            guard isCurrent(s.id) else { return }
        }
        if !dead.isEmpty { blocked.formUnion(stillMounted(dead).compactMap(shareKey(of:))) }
        let planned = Set(plan.compactMap { if case .mount(let share, _) = $0 { ShareName.key(share) } else { nil } })
        if !planned.isEmpty {
            let pending = await waitForPendingForces(server: s, shares: planned)
            guard isCurrent(s.id) else { return }
            blocked.formUnion(pending.failed)
            clearing = pending.running
        }
        // Shares that stay on the old address for now, because their volume is busy or unmounts too slowly.
        var held = Set<String>()
        var stopUnmounting = false, stopMounting = false
        actions: for action in plan {
            switch action {
            case .unmountDead:
                continue
            case .mount(let share, _) where clearing.contains(ShareName.key(share)):
                outcome.waiting = Self.clearingVolumes
            case .mount(let share, _) where stopMounting || held.contains(ShareName.key(share)):
                continue
            case .mount(let share, _) where blocked.contains(ShareName.key(share)):
                let message = "Couldn't mount \(share): its old volume is still mounted; will try again"
                outcome.errors.append(message)
                recordProblem(.error, s, message)
            case .mount(let share, let route):
                switch await mountShare(share, route: route, server: s, resolved: resolved, password: password) {
                case .mounted: outcome.mounted += 1
                case .failed(let message): outcome.errors.append(message)
                case .timedOut(let message):
                    // The others would each wait as long for the same server; they're tried at the next check.
                    outcome.errors.append(message)
                    stopMounting = true
                case .authFailed: break actions
                }
            case .unmount(let mountPoint, _) where stopUnmounting:
                if let key = shareKey(of: mountPoint) { held.insert(key) }
            case .unmount(let mountPoint, let force):
                do throws(MountError) {
                    try await mounter.unmount(mountPoint: mountPoint, force: force)
                    didUnmount(mountPoint)
                    record(.unmount, s, "Unmounted \(mountPoint)")
                } catch .busy where decided == .none {
                    // Nowhere to connect, but files are open: never force a working mount; retried at the next check.
                    recordProblem(.info, s, "Files are open on \(mountPoint); it will be unmounted when they are closed")
                } catch .busy {
                    // Route change: never force a working mount.
                    // Shares that already left the old address are still mounted on the new one below.
                    outcome.deferred = true
                    noteDeferral(server: s, to: decided)
                    if let key = shareKey(of: mountPoint) { held.insert(key) }
                    stopUnmounting = true
                } catch {
                    let message = "Couldn't unmount \(mountPoint): \(Self.describe(error))"
                    outcome.errors.append(message)
                    recordProblem(.error, s, message)
                    if let key = shareKey(of: mountPoint) { held.insert(key) }
                    if error == .timedOut {
                        slowUnmounts[mountPoint] = s.id
                        stopUnmounting = true
                    }
                }
            case .deferSwitch:
                outcome.deferred = true
                noteDeferral(server: s, to: decided)
            }
        }
    }

    /// Those of `mountPoints` still in the mount table (MNT_NOWAIT: never blocks on a dead server).
    private func stillMounted(_ mountPoints: [String]) -> [String] {
        let present = Set(mountTable.smbMounts(ownedMountPoints: Set(owned.keys)).map(\.mountPoint))
        return mountPoints.filter { present.contains($0) }
    }

    enum MountResult { case mounted, failed(String), timedOut(String), authFailed }

    /// Mounts one share, records ownership and logs. `.alreadyMounted` counts as success;
    /// `.authFailed` latches the server.
    private func mountShare(_ share: String, route: Route, server s: Server,
                            resolved: [String: Set<String>], password: String?) async -> MountResult {
        guard let address = s.address(for: route) else { return .failed("No \(Self.name(route)) address") }
        guard let url = address.shareURL(share) else {
            let message = "Couldn't mount \(share): the address \(address.host) isn't valid"
            recordProblem(.error, s, message)
            return .failed(message)
        }
        do throws(MountError) {
            let started = ContinuousClock.now
            let mountPoint = try await mounter.mount(url, account: s.account, password: password)
            let took = Int((ContinuousClock.now - started).components.seconds)
            owned[mountPoint] = OwnedMount(serverID: s.id, share: share, route: route)
            record(.mount, s, took >= 2 ? "Mounted \(share) from \(address.displayString) (took \(took) s)"
                                        : "Mounted \(share) from \(address.displayString)")
            return .mounted
        } catch .alreadyMounted {
            adoptExisting(share: share, route: route, server: s, resolved: resolved)
            return .mounted
        } catch .authFailed {
            authLatched.insert(s.id)
            record(.error, s, "Sign-in to \(s.displayName) was rejected; check the account in Settings",
                   notification: .authFailed)
            return .authFailed
        } catch {
            let message = "Couldn't mount \(share): \(Self.describe(error))"
            recordProblem(.error, s, message)
            return error == .timedOut ? .timedOut(message) : .failed(message)
        }
    }

    /// Dead-path escalation, so Finder doesn't hang: normal unmounts run off the actor and race a 5 s deadline
    /// on the injected clock. Whatever didn't unmount by then (stalled, busy, or any error other than
    /// "not mounted") is force-unmounted at the deadline.
    private func unmountDead(_ mountPoints: [String], server s: Server) async {
        let race = UnmountRace(expected: mountPoints.count)
        let clock = self.clock, mounter = self.mounter
        let deadline = Task.detached {
            try? await clock.sleep(for: Engine.forceUnmountDelay)
            race.timeUp()
        }
        for mountPoint in mountPoints {
            Task.detached {
                do throws(MountError) {
                    try await mounter.unmount(mountPoint: mountPoint, force: false)
                    race.finish(mountPoint, nil)
                } catch {
                    race.finish(mountPoint, error)
                }
            }
        }
        await race.wait()
        let results = race.results
        var leftovers: [String] = []
        for mountPoint in mountPoints {
            switch results[mountPoint] {
            case .some(nil):
                didUnmount(mountPoint)
                record(.unmount, s, "Unmounted \(mountPoint)")
            case .some(.notMounted?):
                didUnmount(mountPoint)
            default:
                leftovers.append(mountPoint)
            }
        }
        guard !leftovers.isEmpty else {
            deadline.cancel()
            return
        }
        record(.info, s, "Volumes didn't unmount; force-unmounting after 5 seconds")
        await deadline.value
        await forceUnmount(leftovers, server: s)
    }

    /// Force-unmounts all of `mountPoints` at once (never one waiting on another), retrying a busy one once. Waits at
    /// most `forceWait`; what is still running then goes on in the background, so other servers aren't held up.
    func forceUnmount(_ mountPoints: [String], server s: Server) async {
        let mounter = self.mounter
        let started = ContinuousClock.now
        let table = mountTable.smbMounts(ownedMountPoints: Set(owned.keys))
        // One forced unmount per volume: a second caller waits for the one already running. A forced unmount
        // of an earlier volume in the same folder is not this one (that is how a VPN drop right after a quick
        // reconnect used to wait out the previous drop's unmount, while Finder reported the new volumes lost).
        var waits: [UUID: ForcedUnmount] = [:]
        for mountPoint in mountPoints.sorted() {
            let record = table.first { $0.mountPoint == mountPoint }
            let running = record.flatMap(runningForce(for:))
                ?? (record == nil ? forcing.values.first(where: { $0.mountPoint == mountPoint }) : nil)
            if let running {
                waits[running.id] = running
                continue
            }
            let work = Task.detached { () -> MountError? in
                for attempt in 0..<2 {
                    do throws(MountError) {
                        try await mounter.unmount(mountPoint: mountPoint, force: true)
                        return nil
                    } catch .busy where attempt == 0 {
                        try? await Task.sleep(for: .seconds(1))
                    } catch {
                        return error
                    }
                }
                return .busy
            }
            let id = UUID()
            let task = Task { () -> MountError? in
                let error = await work.value
                finishForce(id, error, server: s, started: started)
                return error
            }
            let entry = ForcedUnmount(id: id, mountPoint: mountPoint, volumeID: record?.volumeID, serverID: s.id,
                                      share: record?.share ?? lastSeen[mountPoint]?.share ?? "", task: task)
            forcing[id] = entry
            waits[id] = entry
        }
        _ = await waitBriefly(for: Array(waits.values))
    }

    /// Logs the end of a forced unmount, and resumes its server if it was left waiting.
    private func finishForce(_ id: UUID, _ error: MountError?, server s: Server, started: ContinuousClock.Instant) {
        guard let entry = forcing.removeValue(forKey: id) else { return }
        let mountPoint = entry.mountPoint
        switch error {
        case nil:
            didForceUnmount(entry)
            let took = Int((ContinuousClock.now - started).components.seconds)
            record(.unmount, s, took >= 2 ? "Force-unmounted \(mountPoint) (took \(took) s)"
                                           : "Force-unmounted \(mountPoint)")
        case .notMounted?:
            didForceUnmount(entry)  // a stalled normal unmount finished after all
        case let error?:
            recordProblem(.error, s, "Couldn't force-unmount \(mountPoint): \(Self.describe(error))")
        }
        if backgroundForces.remove(id) != nil { resume(entry.serverID) }
    }

    /// Waits up to `forceWait` for all of `entries`. Those still running then resume their server when they finish.
    private func waitBriefly(for entries: [ForcedUnmount]) async -> (failed: [ForcedUnmount], running: [ForcedUnmount]) {
        let deadline = ContinuousClock.now + timing.forceWait
        var failed: [ForcedUnmount] = [], running: [ForcedUnmount] = []
        for entry in entries {
            if let error = await firstValue(of: entry.task, within: max(.zero, deadline - .now)) {
                if error != nil && error != .notMounted { failed.append(entry) }
            } else if forcing[entry.id] != nil {
                backgroundForces.insert(entry.id)
                running.append(entry)
            }
        }
        return (failed, running)
    }

    /// Waits a moment for forced unmounts still running for any of `shares` (e.g. started when the VPN dropped).
    /// macOS drops such a volume from the mount table at once but keeps its folder until the unmount ends, so
    /// mounting the share before then would name it `Share-1`. Returns the shares whose unmount failed, and those
    /// whose unmount is still running.
    func waitForPendingForces(server s: Server, shares: Set<String>) async -> (failed: Set<String>, running: Set<String>) {
        let result = await waitBriefly(for: pendingForces(server: s.id, shares: shares))
        return (Set(result.failed.map { ShareName.key($0.share) }), Set(result.running.map { ShareName.key($0.share) }))
    }

    /// `.alreadyMounted` counts as success; adopt the existing mount as owned when it matches.
    private func adoptExisting(share: String, route: Route, server s: Server, resolved: [String: Set<String>]) {
        let table = mountTable.smbMounts(ownedMountPoints: Set(owned.keys))
        if let m = table.first(where: { ShareName.same($0.share, share) && self.route(of: $0, server: s, resolved: resolved) == route }) {
            owned[m.mountPoint] = OwnedMount(serverID: s.id, share: share, route: route)
        }
        record(.mount, s, "\(share) was already mounted")
    }

    private func noteDeferral(server s: Server, to decided: Route) {
        if case .switchingPending = statuses[s.id] { return }
        record(.info, s, "Files are open; will switch to the \(Self.name(decided)) address when they are closed")
    }

    private func logRouteTransition(server s: Server, from previous: Route?, to decided: Route, away: Bool,
                                    hadMounts: Bool, outcome: Outcome) {
        guard !outcome.deferred, outcome.waiting == nil, let previous, previous != decided else { return }
        if decided == .none && away {
            guard hadMounts else { return }
            // A VPN is mentioned only for a server that has one.
            let why = if case .vpn(let vpn)? = s.alternate?.rule { " and \(vpn.name) isn't connected" } else { "" }
            record(.routeChange, s, "Not on a home network\(why); unmounted \(s.displayName)'s shares",
                   notification: .disconnected)
        } else if decided == .none {
            guard hadMounts else { return }
            record(.routeChange, s, "\(s.displayName) is unreachable; waiting for network", notification: .lost)
        } else if previous == .none {
            guard outcome.mounted > 0 else { return }
            record(.routeChange, s, "Reconnected \(s.displayName) on its \(Self.name(decided)) address",
                   notification: .reconnected, route: decided, shareCount: outcome.mounted)
        } else if outcome.mounted > 0 {
            let shares = outcome.mounted == 1 ? "1 share" : "\(outcome.mounted) shares"
            record(.routeChange, s, "Switched \(s.displayName) to its \(Self.name(decided)) address — \(shares) remounted",
                   notification: .switched, route: decided, shareCount: outcome.mounted)
        }
    }

    // MARK: Status

    private func finalStatus(server s: Server, decided: Route, away: Bool, previousRoute: Route?, outcome: Outcome,
                             shown: Route?) -> ServerStatus {
        if authLatched.contains(s.id) { return .authFailed }
        if outcome.deferred {
            let from = previousRoute.flatMap { $0 == .none ? nil : $0 } ?? (decided == .primary ? .alternate : .primary)
            return .switchingPending(from: from, to: decided)
        }
        if decided == .none { return away ? .away : .waitingForNetwork }
        if let waiting = outcome.waiting { return .error(waiting) }
        if let error = outcome.errors.last { return .error(error) }
        return shown.map { .connected($0) } ?? .idle
    }

    /// The route to show as connected: the decided one, unless every mount sits on the other (Finder's own mounts
    /// are left where they are). Nil without mounts.
    private func shownRoute(_ decided: Route, mounts: [MountRecord], server s: Server,
                            resolved: [String: Set<String>]) -> Route? {
        let routes = Set(mounts.compactMap { route(of: $0, server: s, resolved: resolved) })
        return routes.contains(decided) ? decided : routes.first
    }

    /// Whether a route that doesn't answer right after a wake may simply not be back yet: there is no network at
    /// all, the rules allow the route here, or its VPN isn't connected again. Not on another Wi-Fi network, where the
    /// main address can't answer.
    static func mayReturn(_ route: Route, server s: Server, snapshot: NetworkSnapshot, knownDown: Set<Route>) -> Bool {
        (!snapshot.onWiFi && !snapshot.wired) || knownDown.contains(route)
            || RouteDecider.allowed(server: s, snapshot: snapshot).contains(route)
    }

    /// Status when no actions may run (auto-reconnect off, or a refresh).
    private func passiveStatus(server s: Server, decided: Route, away: Bool, plan: [ReconcileAction],
                               shown: Route?) -> ServerStatus {
        if authLatched.contains(s.id) { return .authFailed }
        if decided == .none { return away ? .away : .waitingForNetwork }
        if plan.isEmpty { return shown.map { .connected($0) } ?? .idle }
        if !autoReconnect { return .paused }
        return statuses[s.id] ?? .idle
    }

    enum PasswordRead {
        /// Nil for a guest, or when nothing is saved.
        case ready(String?)
        case failed
        /// macOS is asking the user; the server is resumed when they answer.
        case waiting
    }

    /// Statuses for "macOS can't show its prompt now" (asleep, locked): tried again at the next check.
    static let keychainCannotAsk: Set<OSStatus> = [errSecInteractionNotAllowed, errSecInteractionRequired, errSecInDarkWake]

    /// The Keychain password for a user account, saved under the primary address or, failing that, the alternate
    /// (e.g. after an address edit or a login saved by Finder under the other name). Read off the engine, because an
    /// unanswered prompt blocks the call for as long as it is open. A refused read (auth failed or user canceled) is
    /// logged once and not retried until a user action clears `keychainRefused`.
    private func readPassword(for s: Server) async -> PasswordRead {
        guard case .user(let name) = s.account else { return .ready(nil) }
        if keychainRefused.contains(s.id) { return .failed }
        let hosts = [s.primary.host] + (s.alternate.map { [$0.address.host] } ?? [])
        let read: KeychainRead
        if let running = keychainReads[s.id], running.account == s.account, running.hosts == hosts {
            read = running
        } else {
            let credentials = self.credentials
            read = KeychainRead(id: UUID(), account: s.account, hosts: hosts, task: Task.detached {
                await KeychainWork.run {
                    Result {
                        for host in hosts {
                            if let pw = try credentials.password(host: host, account: name) { return pw }
                        }
                        return nil
                    }
                }
            })
            keychainReads[s.id] = read
        }
        guard let result = await firstValue(of: read.task, within: timing.keychainWait) else {
            if keychainReads[s.id]?.id == read.id, !read.watched {
                keychainReads[s.id]?.watched = true
                record(.info, s, Self.keychainWaiting)
                Task {
                    _ = await read.task.value
                    guard keychainReads[s.id]?.id == read.id else { return }
                    keychainReads[s.id]?.finished = true
                    resume(s.id)
                }
            }
            return .waiting
        }
        if keychainReads[s.id]?.id == read.id { keychainReads[s.id] = nil }
        switch result {
        case .success(let password):
            return .ready(password)
        case .failure(let error):
            guard case .unexpectedStatus(let status)? = error as? CredentialStoreError else {
                recordProblem(.error, s, Self.keychainError)
                return .failed
            }
            if [errSecAuthFailed, errSecUserCanceled].contains(status) {
                keychainRefused.insert(s.id)
                record(.error, s, "\(Self.keychainError) (error \(status)); LanLatch won't ask again until you reconnect or mount")
            } else if Self.keychainCannotAsk.contains(status) {
                recordProblem(.error, s, "macOS can't ask for Keychain access right now (error \(status)); will try again")
            } else {
                recordProblem(.error, s, "\(Self.keychainError) (error \(status))")
            }
            return .failed
        }
    }

    /// A user-readable problem when a saved address (e.g. from an older version or a hand-edited file) isn't
    /// valid; such a server is kept but never mounted.
    static func addressProblem(_ s: Server) -> String? {
        for address in [s.primary] + (s.alternate.map { [$0.address] } ?? []) where !address.isValid {
            return "The address \(address.host) isn't valid; edit \(s.displayName) in Settings"
        }
        return nil
    }

    static func name(_ route: Route) -> String {
        switch route {
        case .primary: "primary"
        case .alternate: "alternate"
        case .none: "no"
        }
    }
}

/// Collects normal-unmount results until all are in or the deadline passes; later results are ignored.
private final class UnmountRace: @unchecked Sendable {
    private let lock = NSLock()
    private let expected: Int
    private var collected: [String: MountError?] = [:]
    private var done = false
    private var waiter: CheckedContinuation<Void, Never>?

    init(expected: Int) { self.expected = expected }

    /// Results that arrived before the race ended: nil means unmounted.
    var results: [String: MountError?] { lock.withLock { collected } }

    func finish(_ mountPoint: String, _ error: MountError?) {
        end { collected[mountPoint] = error; return collected.count >= expected }
    }

    func timeUp() { end { true } }

    func wait() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock { () -> Bool in
                if done { return true }
                waiter = cont
                return false
            }
            if resumeNow { cont.resume() }
        }
    }

    private func end(_ update: () -> Bool) {
        let cont = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            guard !done, update() else { return nil }
            done = true
            defer { waiter = nil }
            return waiter
        }
        cont?.resume()
    }
}
