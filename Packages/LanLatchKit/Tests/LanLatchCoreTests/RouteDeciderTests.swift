import Testing
import Foundation
@testable import LanLatchCore

@Suite struct RouteDeciderTests {
    let primary = ServerAddress(host: "nas.local")
    let alt = ServerAddress(host: "100.101.1.2")

    func server(_ rule: AlternateRule?, prefer: Bool = true, home: [String] = ["Home"],
                ethernet: Bool = true) -> Server {
        Server(id: UUID(), displayName: "NAS", primary: primary,
               alternate: rule.map { AlternateRoute(address: alt, rule: $0, preferPrimaryIfReachable: prefer) },
               account: .guest, shares: [], homeWiFi: home, connectOnEthernet: ethernet)
    }

    let tailscale = AlternateRule.vpn(.tailscale)
    let homeWiFi = NetworkSnapshot(onWiFi: true, ssid: "Home", ssidKnown: true)
    let friendWiFi = NetworkSnapshot(onWiFi: true, ssid: "Friend", ssidKnown: true)
    let friendWithTailscale = NetworkSnapshot(onWiFi: true, ssid: "Friend", ssidKnown: true,
                                              tunnelAddresses: ["100.101.7.8"])
    let homeWithTailscale = NetworkSnapshot(onWiFi: true, ssid: "Home", ssidKnown: true,
                                            tunnelAddresses: ["100.101.7.8"])
    let friendWithPublicVPN = NetworkSnapshot(onWiFi: true, ssid: "Friend", ssidKnown: true,
                                              tunnelAddresses: ["10.2.0.2"])

    func decide(_ s: Server, _ n: NetworkSnapshot, _ p: Bool = true, _ a: Bool = true) -> Route {
        RouteDecider.decide(server: s, snapshot: n, reachability: Reachability(primary: p, alternate: a))
    }

    // MARK: Place

    @Test func homeWiFiIsHome() { #expect(RouteDecider.place(server(nil), homeWiFi) == .home) }
    @Test func otherWiFiIsAway() { #expect(RouteDecider.place(server(nil), friendWiFi) == .away) }
    @Test func emptyHomeListMeansAnyWiFi() { #expect(RouteDecider.place(server(nil, home: []), friendWiFi) == .home) }
    @Test func ssidMatchIsCaseSensitive() {
        let n = NetworkSnapshot(onWiFi: true, ssid: "home", ssidKnown: true)
        #expect(RouteDecider.place(server(nil), n) == .away)
    }
    @Test func hiddenNameIsUnknownAndTriesPrimary() {
        let n = NetworkSnapshot(onWiFi: true, ssid: nil, ssidKnown: false)
        #expect(RouteDecider.place(server(nil), n) == .unknown)
        #expect(decide(server(nil), n) == .primary)
    }
    @Test func ethernetFollowsItsOption() {
        let wired = NetworkSnapshot(wired: true)
        #expect(RouteDecider.place(server(nil), wired) == .home)
        #expect(RouteDecider.place(server(nil, ethernet: false), wired) == .away)
        // Ethernet on beats a foreign Wi-Fi name (an iMac on both).
        let both = NetworkSnapshot(onWiFi: true, ssid: "Friend", ssidKnown: true, wired: true)
        #expect(RouteDecider.place(server(nil), both) == .home)
    }
    @Test func noNetworkIsAway() { #expect(RouteDecider.place(server(nil), NetworkSnapshot()) == .away) }

    // MARK: Decisions

    @Test func atHomeUsesPrimary() { #expect(decide(server(tailscale), homeWiFi) == .primary) }
    @Test func atFriendsWithoutVPNTriesNothing() {
        #expect(RouteDecider.allowed(server: server(tailscale), snapshot: friendWiFi)
                == AllowedRoutes(primary: false, alternate: false))
        #expect(decide(server(tailscale), friendWiFi) == .none)
    }
    @Test func atFriendsWithTailscaleUsesAlternate() {
        #expect(RouteDecider.allowed(server: server(tailscale), snapshot: friendWithTailscale)
                == AllowedRoutes(primary: false, alternate: true))
        #expect(decide(server(tailscale), friendWithTailscale) == .alternate)
    }
    @Test func publicVPNIsIgnored() {
        #expect(RouteDecider.allowed(server: server(tailscale), snapshot: friendWithPublicVPN)
                == AllowedRoutes(primary: false, alternate: false))
    }
    @Test func atHomeWithTailscalePrefersPrimaryByDefault() {
        #expect(decide(server(tailscale), homeWithTailscale) == .primary)
        #expect(decide(server(tailscale), homeWithTailscale, false, true) == .alternate)
    }
    @Test func atHomeWithTailscaleOverrideUsesAlternateOnly() {
        let s = server(tailscale, prefer: false)
        #expect(RouteDecider.allowed(server: s, snapshot: homeWithTailscale) == AllowedRoutes(primary: false, alternate: true))
        #expect(decide(s, homeWithTailscale) == .alternate)
        #expect(decide(s, homeWithTailscale, true, false) == .none)
    }
    @Test func customVPNRange() {
        let s = server(.vpn(VPNMatch(name: "Work", network: "10.8.0.0/24")))
        let on = NetworkSnapshot(onWiFi: true, ssid: "Hotel", ssidKnown: true, tunnelAddresses: ["10.8.0.6"])
        let other = NetworkSnapshot(onWiFi: true, ssid: "Hotel", ssidKnown: true, tunnelAddresses: ["10.9.0.6"])
        #expect(decide(s, on) == .alternate)
        #expect(decide(s, other) == .none)
    }
    @Test func unreachableRuleOnlyAtHome() {
        let s = server(.primaryUnreachable)
        #expect(decide(s, homeWiFi, true, true) == .primary)
        #expect(decide(s, homeWiFi, false, true) == .alternate)
        #expect(decide(s, homeWiFi, false, false) == .none)
        #expect(decide(s, friendWiFi) == .none)
    }
    @Test func noAlternate() {
        #expect(decide(server(nil), homeWiFi, true, false) == .primary)
        #expect(decide(server(nil), homeWiFi, false, false) == .none)
        #expect(decide(server(nil), friendWiFi) == .none)
    }

    // MARK: Snapshot and VPN detection

    @Test func snapshotFromInterfaces() {
        let ifs = [
            InterfaceAddress(name: "en0", family: .ipv4, address: "192.168.1.20", isUp: true),
            InterfaceAddress(name: "en7", family: .ipv4, address: "192.168.1.30", isUp: true),
            InterfaceAddress(name: "utun4", family: .ipv4, address: "100.101.7.8", isUp: true),
            InterfaceAddress(name: "utun0", family: .ipv6, address: "fe80::1", isUp: true),
        ]
        let n = NetworkSnapshot.from(interfaces: ifs, wifiInterface: "en0", ssid: "Home", ssidKnown: true)
        #expect(n.onWiFi && n.wired && n.ssid == "Home")
        #expect(n.tunnelAddresses == ["100.101.7.8"])
        let noWiFi = NetworkSnapshot.from(interfaces: Array(ifs.dropFirst()), wifiInterface: "en0", ssid: nil,
                                          ssidKnown: true)
        #expect(!noWiFi.onWiFi && noWiFi.wired)
    }

    @Test func detectsTailscaleAndOtherVPNs() {
        let ifs = [
            InterfaceAddress(name: "utun4", family: .ipv4, address: "100.101.7.8", netmask: "255.255.255.255", isUp: true),
            InterfaceAddress(name: "utun5", family: .ipv4, address: "10.8.0.6", netmask: "255.255.255.255", isUp: true),
        ]
        let found = DetectedVPN.detect(ifs).map(\.match)
        #expect(found == [.tailscale, VPNMatch(name: "VPN 10.8.0.0/24", network: "10.8.0.0/24")])
    }

    @Test func cidrMath() {
        #expect(SubnetMath.contains(cidr: "100.64.0.0/10", address: "100.127.255.1"))
        #expect(!SubnetMath.contains(cidr: "100.64.0.0/10", address: "100.128.0.1"))
        #expect(SubnetMath.parseCIDR("10.0.0.0/33") == nil)
        #expect(SubnetMath.network(address: "10.8.0.6", prefix: 24) == "10.8.0.0/24")
    }
}
