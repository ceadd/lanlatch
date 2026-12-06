import Foundation

public struct ServerAddress: Codable, Sendable, Hashable {
    public var scheme: String
    public var host: String
    public var port: Int?

    public init(scheme: String = "smb", host: String, port: Int? = nil) {
        self.scheme = scheme
        self.host = host
        self.port = port
    }

    /// Characters allowed in a share-name path segment: `.urlPathAllowed` minus `& + ; =` (and `/`, which would split the path).
    private static let shareAllowed: CharacterSet = {
        var set = CharacterSet.urlPathAllowed
        set.remove(charactersIn: "&+;=/")
        return set
    }()

    /// The share's URL, or nil when `host` can't be part of a URL (e.g. a Bonjour service name with spaces,
    /// an unbracketed IPv6 address or one with a scope id).
    public func shareURL(_ share: String) -> URL? {
        var c = URLComponents()
        c.scheme = scheme
        c.host = host
        c.port = port
        let encoded = share.addingPercentEncoding(withAllowedCharacters: Self.shareAllowed) ?? share
        c.percentEncodedPath = "/" + encoded
        return c.url
    }

    /// Whether `host` is one AddressParser accepts as-is (a hostname, an IP or a bracketed IPv6 address)
    /// and a share URL can be built from it.
    public var isValid: Bool {
        guard case .success(let parsed) = AddressParser.parse(host),
              parsed.address.host == host, parsed.address.port == nil, parsed.share == nil else { return false }
        return shareURL("x") != nil
    }

    public var displayString: String {
        if let port { return "\(scheme)://\(host):\(port)" }
        return "\(scheme)://\(host)"
    }
}

/// A specific VPN, recognised by the address range of its tunnel interface (e.g. Tailscale's 100.64.0.0/10), so
/// another VPN (a public one) never counts.
public struct VPNMatch: Codable, Sendable, Hashable {
    public var name: String
    /// IPv4 CIDR the VPN gives this Mac its address from.
    public var network: String

    public init(name: String, network: String) {
        self.name = name
        self.network = network
    }

    public static let tailscale = VPNMatch(name: "Tailscale", network: "100.64.0.0/10")

    public var isValid: Bool { SubnetMath.parseCIDR(network) != nil }

    /// Whether one of the up tunnel interfaces' IPv4 addresses is in this VPN's range.
    public func isConnected(tunnelAddresses: [String]) -> Bool {
        tunnelAddresses.contains { SubnetMath.contains(cidr: network, address: $0) }
    }
}

public enum AlternateRule: Codable, Sendable, Hashable {
    /// Use the alternate while this VPN is connected, wherever the Mac is.
    case vpn(VPNMatch)
    /// Use the alternate on an allowed network when the main address doesn't answer.
    case primaryUnreachable

    private enum CodingKeys: String, CodingKey { case vpn, primaryUnreachable, vpnConnected, notOnWiFi }
    private enum VPNKeys: String, CodingKey { case _0 }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if c.contains(.vpn) {
            let inner = try c.nestedContainer(keyedBy: VPNKeys.self, forKey: .vpn)
            self = .vpn(try inner.decode(VPNMatch.self, forKey: ._0))
        } else if c.contains(.vpnConnected) {
            self = .vpn(.tailscale)  // older "any VPN" rule: Tailscale is the common case; editable in Settings
        } else {
            self = .primaryUnreachable  // includes the older "not on Wi-Fi" rule, whose names became home Wi-Fi
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .vpn(let match):
            var inner = c.nestedContainer(keyedBy: VPNKeys.self, forKey: .vpn)
            try inner.encode(match, forKey: ._0)
        case .primaryUnreachable:
            _ = c.nestedContainer(keyedBy: VPNKeys.self, forKey: .primaryUnreachable)
        }
    }
}

public struct AlternateRoute: Codable, Sendable, Hashable {
    public var address: ServerAddress
    public var rule: AlternateRule
    /// On a home network with the VPN connected, use the main address (faster). Off: always the alternate while
    /// the VPN is connected (e.g. the NAS only accepts connections over the VPN).
    public var preferPrimaryIfReachable: Bool

    public init(address: ServerAddress, rule: AlternateRule, preferPrimaryIfReachable: Bool = true) {
        self.address = address
        self.rule = rule
        self.preferPrimaryIfReachable = preferPrimaryIfReachable
    }
}

public enum Account: Codable, Sendable, Hashable {
    case guest
    case user(name: String)
}

public struct Share: Codable, Sendable, Hashable {
    public var name: String
    public var mountAtLaunch: Bool

    public init(name: String, mountAtLaunch: Bool) {
        self.name = name
        self.mountAtLaunch = mountAtLaunch
    }
}

public struct Server: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var displayName: String
    public var primary: ServerAddress
    public var alternate: AlternateRoute?
    public var account: Account
    public var shares: [Share]
    /// Wi-Fi networks where the main address is used. Empty: any Wi-Fi network.
    public var homeWiFi: [String]
    /// On a wired network (no Wi-Fi name), try the main address.
    public var connectOnEthernet: Bool

    public init(id: UUID, displayName: String, primary: ServerAddress, alternate: AlternateRoute?,
                account: Account, shares: [Share], homeWiFi: [String] = [], connectOnEthernet: Bool = true) {
        self.id = id
        self.displayName = displayName
        self.primary = primary
        self.alternate = alternate
        self.account = account
        self.shares = shares
        self.homeWiFi = homeWiFi
        self.connectOnEthernet = connectOnEthernet
    }

    private enum CodingKeys: String, CodingKey {
        case id, displayName, primary, alternate, account, shares, homeWiFi, connectOnEthernet
    }

    /// Reads the shape older versions saved: the "not on Wi-Fi" alternate rule's names become `homeWiFi`.
    private struct LegacyAlternate: Decodable {
        struct Rule: Decodable {
            struct WiFi: Decodable { var ssids: [String] }
            var notOnWiFi: WiFi?
        }
        var rule: Rule?
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        displayName = try c.decode(String.self, forKey: .displayName)
        primary = try c.decode(ServerAddress.self, forKey: .primary)
        alternate = try c.decodeIfPresent(AlternateRoute.self, forKey: .alternate)
        account = try c.decode(Account.self, forKey: .account)
        shares = try c.decode([Share].self, forKey: .shares)
        connectOnEthernet = try c.decodeIfPresent(Bool.self, forKey: .connectOnEthernet) ?? true
        if let home = try c.decodeIfPresent([String].self, forKey: .homeWiFi) {
            homeWiFi = home
        } else {
            let legacy = try? c.decodeIfPresent(LegacyAlternate.self, forKey: .alternate)
            homeWiFi = legacy?.rule?.notOnWiFi?.ssids ?? []
        }
    }
}

public enum Route: Codable, Sendable, Hashable {
    case primary, alternate, none
}

extension Server {
    public func address(for route: Route) -> ServerAddress? {
        switch route {
        case .primary: primary
        case .alternate: alternate?.address
        case .none: nil
        }
    }
}
