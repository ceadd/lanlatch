import Testing
@testable import LanLatchCore

@Suite struct ReconcilerTests {
    let server = Server(
        id: .init(), displayName: "nas",
        primary: ServerAddress(host: "nas"),
        alternate: AlternateRoute(address: ServerAddress(host: "100.1.2.3"), rule: .primaryUnreachable),
        account: .guest,
        shares: [Share(name: "A", mountAtLaunch: true), Share(name: "B", mountAtLaunch: true)])

    func m(_ host: String, _ share: String, owned: Bool = true) -> MountRecord {
        MountRecord(host: host, share: share, mountPoint: "/Volumes/\(share)", ownedByLanLatch: owned)
    }

    func plan(_ decided: Route, _ mounts: [MountRecord], wanted: WantedSet? = nil,
              busy: Set<String> = [], resolved: [String: Set<String>] = [:],
              server: Server? = nil,
              reach: Reachability = Reachability(primary: true, alternate: true)) -> [ReconcileAction] {
        let s = server ?? self.server
        return Reconciler.plan(server: s, decided: decided, current: nil, mounts: mounts,
                               wanted: wanted ?? .initial(s), busyMountPoints: busy, resolved: resolved,
                               reachability: reach)
    }

    @Test func allMountedSameRoute() {
        #expect(plan(.primary, [m("nas", "A"), m("nas", "B")]).isEmpty)
    }

    @Test func missingShareMounts() {
        #expect(plan(.primary, [m("nas", "A")]) == [.mount(share: "B", route: .primary)])
    }

    @Test func notWantedNotMounted() {
        var w = WantedSet.initial(server)
        w.userEjected("B")
        #expect(plan(.primary, [m("nas", "A")], wanted: w).isEmpty)
    }

    @Test func routeChangeIdle() {
        let actions = plan(.primary, [m("100.1.2.3", "A"), m("100.1.2.3", "B")])
        #expect(actions == [
            .unmount(mountPoint: "/Volumes/A", force: false),
            .unmount(mountPoint: "/Volumes/B", force: false),
            .mount(share: "A", route: .primary),
            .mount(share: "B", route: .primary),
        ])
    }

    @Test func routeChangeBusyDefers() {
        let actions = plan(.primary, [m("100.1.2.3", "A"), m("100.1.2.3", "B")], busy: ["/Volumes/A"])
        #expect(actions == [.deferSwitch(reason: "files open")])
    }

    @Test func foreignMountOnOtherRouteNotMoved() {
        let actions = plan(.primary, [m("100.1.2.3", "A", owned: false), m("nas", "B")])
        #expect(actions.isEmpty)
    }

    @Test func foreignMountByIPCountsAsMounted() {
        let actions = plan(.primary, [m("192.168.1.20", "A", owned: false), m("nas", "B")],
                           resolved: ["nas": ["192.168.1.20"]])
        #expect(actions.isEmpty)
    }

    @Test func deadServerUnmountsAll() {
        let actions = plan(.none, [m("nas", "A"), m("100.1.2.3", "B", owned: false), m("other", "C")],
                           reach: Reachability(primary: false, alternate: false))
        #expect(actions == [.unmountDead(mountPoint: "/Volumes/A"), .unmountDead(mountPoint: "/Volumes/B")])
    }

    @Test func encodedShareMatches() {
        var s = server
        s.shares = [Share(name: "Projects Archives", mountAtLaunch: true)]
        let actions = plan(.primary, [m("nas", "Projects Archives")], server: s)
        #expect(actions.isEmpty)
    }

    @Test func unwantedOwnedMountOnOtherRouteUnmountedNotRemounted() {
        var w = WantedSet.initial(server)
        w.userEjected("B")
        let actions = plan(.primary, [m("100.1.2.3", "A"), m("100.1.2.3", "B")], wanted: w)
        #expect(actions == [
            .unmount(mountPoint: "/Volumes/A", force: false),
            .unmount(mountPoint: "/Volumes/B", force: false),
            .mount(share: "A", route: .primary),
        ])
    }

    @Test func bracketedIPv6AlternateMatchesMountHost() {
        var s = server
        s.alternate = AlternateRoute(address: ServerAddress(host: "[fd00::5]"), rule: .primaryUnreachable)
        let actions = plan(.alternate, [m("fd00::5", "A"), m("fd00::5", "B")], server: s)
        #expect(actions.isEmpty)
    }

    @Test func moverShareAlreadyOnDecidedRouteNotRemounted() {
        let actions = plan(.primary, [m("100.1.2.3", "A"), m("nas", "A", owned: false), m("nas", "B")])
        #expect(actions == [.unmount(mountPoint: "/Volumes/A", force: false)])
    }

    @Test func identicalHostsClassifiedPrimary() {
        var s = server
        s.alternate = AlternateRoute(address: ServerAddress(host: "nas"), rule: .primaryUnreachable)
        #expect(plan(.primary, [m("nas", "A"), m("nas", "B")], server: s).isEmpty)
    }

    @Test func unrelatedHostIgnoredOnPrimaryPath() {
        let actions = plan(.primary, [m("other", "A"), m("nas", "B")])
        #expect(actions == [.mount(share: "A", route: .primary)])
    }

    @Test func busyUnwantedMoverStillDefers() {
        var w = WantedSet.initial(server)
        w.userEjected("A")
        let actions = plan(.primary, [m("100.1.2.3", "A"), m("nas", "B")], wanted: w, busy: ["/Volumes/A"])
        #expect(actions == [.deferSwitch(reason: "files open")])
    }

    // MARK: R15: route health decides the path

    @Test func busyOwnedMountOnDeadOldRouteIsUnmountedAndRemounted() {
        let actions = plan(.primary, [m("100.1.2.3", "A"), m("100.1.2.3", "B")], busy: ["/Volumes/A"],
                           reach: Reachability(primary: true, alternate: false))
        #expect(actions == [
            .unmountDead(mountPoint: "/Volumes/A"),
            .unmountDead(mountPoint: "/Volumes/B"),
            .mount(share: "A", route: .primary),
            .mount(share: "B", route: .primary),
        ])
    }

    @Test func foreignMountOnDeadRouteIsRemovedAndRemounted() {
        let actions = plan(.primary, [m("100.1.2.3", "A", owned: false), m("nas", "B")],
                           reach: Reachability(primary: true, alternate: false))
        #expect(actions == [.unmountDead(mountPoint: "/Volumes/A"), .mount(share: "A", route: .primary)])
    }

    @Test func busyMountOnLiveOldRouteStillDefers() {
        let actions = plan(.primary, [m("100.1.2.3", "A"), m("100.1.2.3", "B")], busy: ["/Volumes/A"],
                           reach: Reachability(primary: true, alternate: true))
        #expect(actions == [.deferSwitch(reason: "files open")])
    }

    @Test func missingShareMountsWhileABusyOneDefersTheSwitch() {
        let actions = plan(.primary, [m("100.1.2.3", "A")], busy: ["/Volumes/A"])
        #expect(actions == [.mount(share: "B", route: .primary), .deferSwitch(reason: "files open")])
    }
}
