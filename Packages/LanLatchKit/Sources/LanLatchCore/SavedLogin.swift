/// An SMB login saved in the Keychain (by Finder or LanLatch): the server name it was saved under and the
/// account. Never holds the password.
public struct SavedLogin: Sendable, Equatable {
    public var host: String
    public var account: String

    public init(host: String, account: String) {
        self.host = host
        self.account = account
    }

    /// The saved login for a discovered server. Finder saves under whatever name was typed (`MyNAS`,
    /// `10.0.0.5`), so match case-insensitively on the server's address, IPv4 and machine names. Prefer the
    /// exact address, then the machine name, then the IPv4.
    public static func best(for server: DiscoveredServer, in logins: [SavedLogin]) -> SavedLogin? {
        func key(_ s: String) -> String { HostMatcher.normalize(s).lowercased() }
        let address = key(server.preferredHost)
        let names = server.machineNames
        let ip = server.ipv4
        return logins.first { key($0.host) == address }
            ?? logins.first { names.contains(key($0.host).split(separator: ".").first.map(String.init) ?? "") }
            ?? logins.first { ip != nil && key($0.host) == ip }
    }
}
