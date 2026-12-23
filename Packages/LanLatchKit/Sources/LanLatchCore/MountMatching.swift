import Foundation

public struct MountRecord: Sendable, Equatable {
    /// Normalized host, for matching by name.
    public var host: String
    /// Host as mounted (e.g. `nas.local`), for resolving to IP addresses. Never carries a port.
    public var rawHost: String
    /// Decoded share name, never percent-encoded.
    public var share: String
    public var mountPoint: String
    public var ownedByLanLatch: Bool
    /// The volume's file-system ID: unique to this mount, so a new mount in the same folder differs.
    public var volumeID: UInt64?

    /// `rawHost` defaults to `host`.
    public init(host: String, share: String, mountPoint: String, ownedByLanLatch: Bool, rawHost: String? = nil,
                volumeID: UInt64? = nil) {
        self.host = host
        self.rawHost = rawHost ?? host
        self.share = share
        self.mountPoint = mountPoint
        self.ownedByLanLatch = ownedByLanLatch
        self.volumeID = volumeID
    }
}

public enum HostMatcher {
    /// Lower-cases, strips surrounding IPv6 brackets, a trailing "." and a ".local" suffix.
    public static func normalize(_ host: String) -> String {
        var h = host.lowercased()
        if h.hasPrefix("["), h.hasSuffix("]"), h.count >= 2 {
            h = String(h.dropFirst().dropLast())
        }
        if h.hasSuffix(".") { h.removeLast() }
        if h.hasSuffix(".local") { h.removeLast(".local".count) }
        return h
    }

    /// Hosts match when their normalized names are equal or their resolved IP sets intersect.
    /// `resolved` maps a normalized host to its IP strings.
    public static func sameHost(_ a: String, _ b: String, resolved: [String: Set<String>]) -> Bool {
        let na = normalize(a), nb = normalize(b)
        if na == nb { return true }
        let ipsA = ips(for: na, in: resolved), ipsB = ips(for: nb, in: resolved)
        return !ipsA.isDisjoint(with: ipsB)
    }

    private static func ips(for normalized: String, in resolved: [String: Set<String>]) -> Set<String> {
        var out: Set<String> = [normalized]  // a literal IP stands for itself
        for (key, values) in resolved where normalize(key) == normalized {
            out.formUnion(values.map(normalize))
        }
        return out
    }
}

/// SMB share names are case-insensitive: `media` and `Media` are the same share.
public enum ShareName {
    public static func same(_ a: String, _ b: String) -> Bool {
        a.compare(b, options: .caseInsensitive) == .orderedSame
    }

    /// A key that is equal for names that are the same share.
    public static func key(_ name: String) -> String { name.lowercased() }
}

extension Server {
    /// The configured spelling of `name` (as listed in the server's shares), or `name` itself if not configured.
    public func configuredShareName(_ name: String) -> String {
        shares.first { ShareName.same($0.name, name) }?.name ?? name
    }
}

/// Per-server, per-session set of shares LanLatch should keep mounted. Names compare case-insensitively.
public struct WantedSet: Sendable, Equatable {
    private var shares: Set<String>
    private var manuallyMounted: Set<String>

    private init(shares: Set<String>, manuallyMounted: Set<String> = []) {
        self.shares = shares
        self.manuallyMounted = manuallyMounted
    }

    public static func initial(_ s: Server) -> WantedSet {
        WantedSet(shares: Set(s.shares.filter(\.mountAtLaunch).map(\.name)))
    }

    public func contains(_ share: String) -> Bool { shares.contains { ShareName.same($0, share) } }

    public var names: Set<String> { shares }

    public mutating func userMounted(_ share: String) {
        shares.insert(share)
        manuallyMounted.insert(share)
    }

    /// Adds `share` without counting it as mounted by hand (e.g. "Mount at launch" turned on in Settings).
    public mutating func want(_ share: String) {
        shares.insert(share)
    }

    public mutating func userEjected(_ share: String) {
        shares = shares.filter { !ShareName.same($0, share) }
    }

    /// Forgets every share that isn't in `configured` (removed in Settings).
    public mutating func keep(only configured: [Share]) {
        func known(_ name: String) -> Bool { configured.contains { ShareName.same($0.name, name) } }
        shares = shares.filter(known)
        manuallyMounted = manuallyMounted.filter(known)
    }

    public mutating func resetForMountAll(_ s: Server) {
        shares = Set(s.shares.filter(\.mountAtLaunch).map(\.name)).union(manuallyMounted)
    }
}
