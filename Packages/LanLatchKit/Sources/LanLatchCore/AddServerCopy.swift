/// Pure copy and rules behind the add-a-server sheet.
public enum AddServerCopy {
    public static let unreachable = "Nothing answered at that address on port 445"

    public static func message(for error: AddressParseError) -> String {
        switch error {
        case .empty: "Type a name or address"
        case .unsupportedScheme: "LanLatch connects to SMB servers (smb://)"
        case .invalidHost: "That doesn't look like a server name or IP"
        case .invalidPort: "The port must be a number from 1 to 65535"
        }
    }

    public static func addButtonTitle(shareCount: Int) -> String {
        "Add server · mount \(shareCount) \(shareCount == 1 ? "share" : "shares")"
    }

    /// "Bonjour, network scan" in a stable order.
    public static func foundBy(_ sources: Set<DiscoverySource>) -> String {
        let order: [(DiscoverySource, String)] = [(.bonjour, "Bonjour"), (.scan, "network scan"),
                                                  (.recent, "used before"), (.manual, "typed address")]
        return order.filter { sources.contains($0.0) }.map(\.1).joined(separator: ", ")
    }
}

extension DiscoveredServer {
    /// Seen only by the port scan, so Finder's Network browser does not list it.
    public var notVisibleInFinder: Bool { sources == [.scan] && name == nil }

    /// The host to store as the primary address: a name (e.g. `nas.local`) when known, else the IPv4, else `host`.
    public var preferredHost: String {
        if !DiscoveryMerge.isIPLiteral(host) { return host }
        return ipv4 ?? host
    }
}

extension DiscoveredServer {
    /// Whether `server` is already this server: same normalized primary host, or a primary configured by IP
    /// that equals this server's IPv4.
    public func isSameServer(as server: Server) -> Bool {
        let primary = HostMatcher.normalize(server.primary.host)
        if primary == HostMatcher.normalize(preferredHost) || primary == HostMatcher.normalize(host) { return true }
        if let ipv4, primary == ipv4 { return true }
        return false
    }
}
