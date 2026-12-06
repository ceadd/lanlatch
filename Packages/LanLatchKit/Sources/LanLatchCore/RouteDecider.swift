import Foundation

public struct NetworkSnapshot: Sendable, Equatable {
    /// The Mac is associated with a Wi-Fi network (whether or not its name can be read).
    public var onWiFi: Bool
    public var ssid: String?
    /// False when Location is denied or Wi-Fi state cannot be read.
    public var ssidKnown: Bool
    /// A wired (non-Wi-Fi, non-VPN) interface has a routable address.
    public var wired: Bool
    /// IPv4 addresses of up VPN tunnel interfaces.
    public var tunnelAddresses: [String]

    public init(onWiFi: Bool = false, ssid: String? = nil, ssidKnown: Bool = false, wired: Bool = false,
                tunnelAddresses: [String] = []) {
        self.onWiFi = onWiFi
        self.ssid = ssid
        self.ssidKnown = ssidKnown
        self.wired = wired
        self.tunnelAddresses = tunnelAddresses
    }

    public var vpnConnected: Bool { !tunnelAddresses.isEmpty }
}

public struct Reachability: Sendable, Equatable {
    public var primary: Bool
    public var alternate: Bool

    public init(primary: Bool, alternate: Bool) {
        self.primary = primary
        self.alternate = alternate
    }
}

/// Where the Mac is, for one server's rules.
public enum Place: Sendable, Equatable {
    /// On one of the server's home Wi-Fi networks, or wired with "connect on Ethernet" on.
    case home
    /// Somewhere the main address must not be tried.
    case away
    /// On Wi-Fi but its name can't be read (Location not allowed): the main address is tried.
    case unknown
}

/// Which addresses may be tried at all; the rest are never probed or mounted.
public struct AllowedRoutes: Sendable, Equatable {
    public var primary: Bool
    public var alternate: Bool

    public init(primary: Bool, alternate: Bool) {
        self.primary = primary
        self.alternate = alternate
    }

    public func contains(_ route: Route) -> Bool {
        switch route {
        case .primary: primary
        case .alternate: alternate
        case .none: false
        }
    }
}

public enum RouteDecider {
    public static func place(_ server: Server, _ snap: NetworkSnapshot) -> Place {
        if snap.wired && server.connectOnEthernet { return .home }
        guard snap.onWiFi else { return .away }
        if server.homeWiFi.isEmpty { return .home }
        guard snap.ssidKnown, let ssid = snap.ssid else { return .unknown }
        return server.homeWiFi.contains(ssid) ? .home : .away
    }

    /// Whether the server's chosen VPN is connected (false without a VPN rule).
    public static func vpnConnected(_ server: Server, _ snap: NetworkSnapshot) -> Bool {
        guard case .vpn(let match)? = server.alternate?.rule else { return false }
        return match.isConnected(tunnelAddresses: snap.tunnelAddresses)
    }

    public static func allowed(server: Server, snapshot: NetworkSnapshot) -> AllowedRoutes {
        let atHome = place(server, snapshot) != .away
        guard let alternate = server.alternate else { return AllowedRoutes(primary: atHome, alternate: false) }
        switch alternate.rule {
        case .vpn:
            guard vpnConnected(server, snapshot) else { return AllowedRoutes(primary: atHome, alternate: false) }
            return AllowedRoutes(primary: atHome && alternate.preferPrimaryIfReachable, alternate: true)
        case .primaryUnreachable:
            return AllowedRoutes(primary: atHome, alternate: atHome)
        }
    }

    /// The main address first, then the alternate, among the allowed routes that answer.
    public static func decide(server: Server, snapshot: NetworkSnapshot, reachability: Reachability) -> Route {
        let allowed = allowed(server: server, snapshot: snapshot)
        if allowed.primary && reachability.primary { return .primary }
        if allowed.alternate && reachability.alternate { return .alternate }
        return .none
    }
}
