public struct InterfaceAddress: Sendable, Equatable {
    public enum Family: Sendable, Equatable { case ipv4, ipv6 }

    public var name: String
    public var family: Family
    public var address: String
    public var netmask: String?
    public var isUp: Bool

    public init(name: String, family: Family, address: String, netmask: String? = nil, isUp: Bool) {
        self.name = name
        self.family = family
        self.address = address
        self.netmask = netmask
        self.isUp = isUp
    }
}

public enum VPNClassifier {
    private static let tunnelPrefixes = ["utun", "ipsec", "ppp", "wg", "tun", "tap"]

    public static func isTunnel(_ name: String) -> Bool {
        tunnelPrefixes.contains { name.hasPrefix($0) }
    }

    /// True when an up tunnel interface carries a routable (non link-local, non loopback) address.
    public static func isVPNConnected(_ addrs: [InterfaceAddress]) -> Bool {
        addrs.contains { $0.isUp && isTunnel($0.name) && isRoutable($0) }
    }

    private static func isRoutable(_ a: InterfaceAddress) -> Bool {
        switch a.family {
        case .ipv4:
            return !a.address.hasPrefix("169.254.") && !a.address.hasPrefix("127.")
        case .ipv6:
            let lower = a.address.lowercased()
            if lower == "::1" { return false }
            // fe80::/10 covers fe80 through febf.
            let linkLocal = ["fe8", "fe9", "fea", "feb"]
            return !linkLocal.contains { lower.hasPrefix($0) }
        }
    }
}

extension NetworkSnapshot {
    /// Builds the snapshot from the interface list. `wifiInterface` is the Wi-Fi device's BSD name (e.g. `en0`);
    /// `ssid`/`ssidKnown` come from CoreWLAN (known only with Location access).
    public static func from(interfaces: [InterfaceAddress], wifiInterface: String?, ssid: String?,
                            ssidKnown: Bool) -> NetworkSnapshot {
        func routableIPv4(_ i: InterfaceAddress) -> Bool {
            i.isUp && i.family == .ipv4 && !i.address.hasPrefix("169.254.") && !i.address.hasPrefix("127.")
        }
        let onWiFi = interfaces.contains { $0.name == wifiInterface && routableIPv4($0) }
        let wired = interfaces.contains { $0.name.hasPrefix("en") && $0.name != wifiInterface && routableIPv4($0) }
        let tunnels = interfaces.filter { VPNClassifier.isTunnel($0.name) && routableIPv4($0) }.map(\.address)
        return NetworkSnapshot(onWiFi: onWiFi, ssid: onWiFi && ssidKnown ? ssid : nil, ssidKnown: ssidKnown,
                               wired: wired, tunnelAddresses: tunnels.sorted())
    }

    /// Changes whenever something a rule looks at changes: Wi-Fi network, wired link, VPN tunnels.
    public var signature: String {
        "\(onWiFi)|\(ssid ?? "-")|\(ssidKnown)|\(wired)|\(tunnelAddresses.joined(separator: ","))"
    }
}

/// A VPN connected right now, offered when choosing the server's VPN.
public struct DetectedVPN: Sendable, Hashable {
    public var match: VPNMatch
    public var address: String

    /// One entry per connected tunnel range: Tailscale is named; others are "VPN" with their /24 (or netmask).
    public static func detect(_ interfaces: [InterfaceAddress]) -> [DetectedVPN] {
        var out: [DetectedVPN] = []
        for i in interfaces where i.isUp && i.family == .ipv4 && VPNClassifier.isTunnel(i.name)
            && !i.address.hasPrefix("169.254.") && !i.address.hasPrefix("127.") {
            let match: VPNMatch
            if VPNMatch.tailscale.isConnected(tunnelAddresses: [i.address]) {
                match = .tailscale
            } else {
                let prefix = i.netmask.flatMap(Self.prefixLength).flatMap { $0 < 32 ? $0 : nil } ?? 24
                guard let network = SubnetMath.network(address: i.address, prefix: prefix) else { continue }
                match = VPNMatch(name: "VPN \(network)", network: network)
            }
            if !out.contains(where: { $0.match == match }) { out.append(DetectedVPN(match: match, address: i.address)) }
        }
        return out
    }

    static func prefixLength(_ netmask: String) -> Int? {
        guard let mask = SubnetMath.parse(netmask) else { return nil }
        return mask.nonzeroBitCount
    }
}
