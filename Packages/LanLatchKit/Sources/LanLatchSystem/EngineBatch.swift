import Foundation
import LanLatchCore

/// One serialized evaluation: apply server-list changes and user actions, then evaluate every server.
extension Engine {
    func evaluate(_ batch: Batch, networkEvent: Bool) async {
        resolveCache = [:]
        restoreOwnMounts()
        let answered = Set(keychainReads.values.filter(\.finished).map(\.id))
        quietRepeats = false
        let (removed, readdressed, turnedOn) = applyPendingServerList()

        var causes = batch.causes
        var targeted: Set<UUID> = []
        var manualMounts: [(serverID: UUID, share: String)] = []
        // "Mount at launch" turned on in Settings: wanted now, and mounted like a user mount.
        for (id, share) in turnedOn {
            if autoReconnect { targeted.insert(id) } else { manualMounts.append((id, share)) }
        }
        for (id, share) in batch.userMounts {
            guard let s = servers.first(where: { $0.id == id }) else { continue }
            wanted[id, default: .initial(s)].userMounted(share)
            if autoReconnect {
                targeted.insert(id)
                causes.insert(.userAction)
            } else {
                manualMounts.append((id, share))
                causes.insert(.refresh)
            }
        }
        func dropEjected(afterReset: Bool) {
            for eject in batch.userEjects where eject.afterReset == afterReset {
                guard let s = servers.first(where: { $0.id == eject.serverID }) else { continue }
                wanted[s.id, default: .initial(s)].userEjected(eject.share)
                waitingMounts[s.id] = waitingMounts[s.id]?.filter { !ShareName.same($0, eject.share) }
            }
        }
        dropEjected(afterReset: false)
        if !causes.isDisjoint(with: [.userMountAll, .userReconnect]) {
            for s in servers { wanted[s.id, default: .initial(s)].resetForMountAll(s) }
        }
        dropEjected(afterReset: true)
        // A user action (Reconnect, Mount all, a Settings save, a mount) lifts the Keychain back-off.
        if !causes.isDisjoint(with: [.userMountAll, .userReconnect, .serversChanged]) {
            keychainRefused.removeAll()
        }
        keychainRefused.subtract(targeted)
        keychainRefused.subtract(manualMounts.map(\.serverID))
        let byUser = !targeted.isEmpty
        targeted.formUnion(batch.retry.subtracting(authLatched))
        noteWiFiRules()
        let labels = Cause.allCases.filter { causes.contains($0) && $0 != .refresh && $0 != .healthCheck }
        if !labels.isEmpty {
            pendingEvaluationNote = "Evaluating servers (\(labels.map(\.label).joined(separator: ", ")))"
        }
        defer { pendingEvaluationNote = nil }

        let plan = Plan(causes: causes, targeted: targeted, autoReconnect: autoReconnect, networkEvent: networkEvent)
        let needsSSID = servers.contains { !$0.homeWiFi.isEmpty }
        let snapshot = await snapshotProvider.snapshot(needsSSID: needsSSID)
        await unmountRemoved(removed)
        await unmountOldAddresses(readdressed)
        // An eject followed by "Mount all" is wanted again: leave its volume alone.
        await performEjects(batch.userEjects.filter { wanted[$0.serverID]?.contains($0.share) != true }
            .map { ($0.serverID, $0.share) })
        for (id, share) in manualMounts {
            guard let s = servers.first(where: { $0.id == id }) else { continue }
            await mountManually(share: share, server: s, snapshot: snapshot)
        }

        quietRepeats = !byUser && causes.isSubset(of: [.healthCheck, .refresh])
        let table = mountTable.smbMounts(ownedMountPoints: Set(owned.keys))
        let current = servers
        await withTaskGroup(of: Void.self) { group in
            for server in current {
                group.addTask { await self.evaluate(server: server, snapshot: snapshot, table: table, plan: plan) }
            }
        }
        // An answer nobody needed any more: don't keep the password in memory.
        keychainReads = keychainReads.filter { !answered.contains($0.value.id) }
        publishMounts()
        saveOwnMounts()
        saveLog()
    }

    /// Applies the latest `updateServers` list. Returns the removed servers, whose owned mounts still
    /// need unmounting (all their other state is dropped here), and the shares whose "Mount at launch" was
    /// turned on, which are added to the wanted set. Turning it off changes nothing this session.
    private func applyPendingServerList() -> (removed: [Server], readdressed: [Server],
                                              turnedOn: [(serverID: UUID, share: String)]) {
        guard let newServers = pendingServerList else { return ([], [], []) }
        pendingServerList = nil
        let old = Dictionary(servers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var turnedOn: [(serverID: UUID, share: String)] = []
        var readdressed: [Server] = []
        for s in newServers {
            if let previous = old[s.id] {
                if previous.primary != s.primary || previous.alternate?.address != s.alternate?.address {
                    // Everything learned about the old addresses is stale; their mounts are handled below.
                    readdressed.append(s)
                    resolvedHosts[s.id] = nil
                    lastReachability[s.id] = nil
                    currentRoute[s.id] = nil
                    statuses[s.id] = nil
                    lastSeen = lastSeen.filter { $0.value.serverID != s.id }
                }
                if previous.account != s.account {
                    authLatched.remove(s.id)
                    statuses[s.id] = nil
                }
                // A share removed in Settings is no longer wanted; left in, it would count as missing forever.
                if previous.shares != s.shares { wanted[s.id]?.keep(only: s.shares) }
                let wasOn = Set(previous.shares.filter(\.mountAtLaunch).map(\.name))
                for share in s.shares where share.mountAtLaunch && !wasOn.contains(share.name) {
                    wanted[s.id, default: .initial(previous)].want(share.name)
                    turnedOn.append((s.id, share.name))
                }
            } else {
                wanted[s.id] = .initial(s)
            }
        }
        let keep = Set(newServers.map(\.id))
        let removed = old.values.filter { !keep.contains($0.id) }
        for s in removed {
            wanted[s.id] = nil
            statuses[s.id] = nil
            currentRoute[s.id] = nil
            authLatched.remove(s.id)
            keychainRefused.remove(s.id)
            resolvedHosts[s.id] = nil
            lastReachability[s.id] = nil
            problems[s.id] = nil
            previousProblems[s.id] = nil
            wifiRuleServers.remove(s.id)
            waitingToAct.remove(s.id)
            waitingMounts[s.id] = nil
            announcedSwitch[s.id] = nil
            keychainReads[s.id] = nil
            slowUnmounts = slowUnmounts.filter { $0.value != s.id }
            lastSeen = lastSeen.filter { $0.value.serverID != s.id }
        }
        servers = newServers
        broadcastStatuses()
        return (removed, readdressed, turnedOn)
    }

    /// After an address edit, unmounts (never forced) the server's LanLatch-owned mounts that are not on its new
    /// addresses, so the evaluation that follows mounts the shares once, on the new address. A mount that
    /// won't unmount (files open) is left alone and no longer counted as LanLatch's.
    private func unmountOldAddresses(_ servers: [Server]) async {
        guard !servers.isEmpty else { return }
        let table = mountTable.smbMounts(ownedMountPoints: Set(owned.keys))
        for server in servers {
            let ownedHere = Set(owned.filter { $0.value.serverID == server.id }.keys)
            let records = table.filter { ownedHere.contains($0.mountPoint) }
            guard !records.isEmpty else { continue }
            let resolved = await resolve(server: server, table: records)
            guard isCurrent(server.id) else { continue }
            for m in records where route(of: m, server: server, resolved: resolved) == nil {
                do throws(MountError) {
                    try await mounter.unmount(mountPoint: m.mountPoint, force: false)
                    record(.unmount, server, "Unmounted \(m.mountPoint) (address changed)")
                    didUnmount(m.mountPoint)
                } catch .notMounted {
                    didUnmount(m.mountPoint)
                } catch {
                    record(.error, server,
                           "Couldn't unmount \(m.mountPoint) from the old address: \(Self.describe(error)); eject it in Finder")
                    owned[m.mountPoint] = nil
                }
            }
        }
    }

    /// Unmounts (never forced) the LanLatch-owned mounts of removed servers and forgets them.
    private func unmountRemoved(_ removed: [Server]) async {
        for server in removed {
            for mountPoint in owned.filter({ $0.value.serverID == server.id }).keys.sorted() {
                do throws(MountError) {
                    try await mounter.unmount(mountPoint: mountPoint, force: false)
                    record(.unmount, server, "Unmounted \(mountPoint) (server removed)")
                } catch {
                    record(.error, server, "Couldn't unmount \(mountPoint) of removed server: \(Self.describe(error))")
                }
                didUnmount(mountPoint)
            }
        }
    }

    private func performEjects(_ ejects: [(serverID: UUID, share: String)]) async {
        guard !ejects.isEmpty else { return }
        let table = mountTable.smbMounts(ownedMountPoints: Set(owned.keys))
        for (serverID, share) in ejects {
            guard let server = servers.first(where: { $0.id == serverID }) else { continue }
            let resolved = resolvedHosts[serverID] ?? [:]
            for m in table where ShareName.same(m.share, share) && route(of: m, server: server, resolved: resolved) != nil {
                do throws(MountError) {
                    try await mounter.unmount(mountPoint: m.mountPoint, force: false)
                    didUnmount(m.mountPoint)
                    record(.unmount, server, "Ejected \(share)")
                } catch {
                    if error == .timedOut { slowUnmounts[m.mountPoint] = serverID }
                    record(.error, server, "Couldn't eject \(share): \(Self.describe(error))")
                }
            }
        }
    }

    /// Requests Location access the first time a server lists home Wi-Fi networks (the name needs it).
    private func noteWiFiRules() {
        var newlySeen = false
        for s in servers {
            guard !s.homeWiFi.isEmpty, !wifiRuleServers.contains(s.id) else { continue }
            wifiRuleServers.insert(s.id)
            newlySeen = true
        }
        if newlySeen { requestWiFiAuthorization() }
    }
}
