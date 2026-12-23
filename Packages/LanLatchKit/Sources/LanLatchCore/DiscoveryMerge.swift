public enum DiscoverySource: String, Sendable, Codable {
    case bonjour, scan, recent, manual
}

public struct DiscoveredServer: Sendable, Equatable, Identifiable {
    public var name: String?
    public var ipv4: String?
    public var host: String
    public var port: Int?
    public var sources: Set<DiscoverySource>
    public var model: String?

    /// `ipv4 ?? normalized host`.
    public var id: String { ipv4 ?? HostMatcher.normalize(host) }

    /// Seen on the network right now (Bonjour, the scan, or a typed address that answered), as opposed to a
    /// server known only because this Mac used it before.
    public var isLive: Bool { !sources.isDisjoint(with: [.bonjour, .scan, .manual]) }

    /// Lowercased machine names this entry goes by: its display name and the first label of a non-IP host
    /// (`mynas` for `MyNAS`, `mynas.home.arpa` and `mynas.local`). Spaces become hyphens.
    public var machineNames: Set<String> {
        var names = Set<String>()
        if let name { names.insert(Self.machineName(name)) }
        if !DiscoveryMerge.isIPLiteral(host), let label = HostMatcher.normalize(host).split(separator: ".").first {
            names.insert(Self.machineName(String(label)))
        }
        names.remove("")
        return names
    }

    private static func machineName(_ s: String) -> String {
        s.lowercased().trimmingCharacters(in: .whitespaces).replacingOccurrences(of: " ", with: "-")
    }

    public init(name: String? = nil, ipv4: String? = nil, host: String, port: Int? = nil,
                sources: Set<DiscoverySource>, model: String? = nil) {
        self.name = name
        self.ipv4 = ipv4
        self.host = host
        self.port = port
        self.sources = sources
        self.model = model
    }
}

public struct DiscoveryEvent: Sendable {
    public var server: DiscoveredServer?
    public var progress: (source: DiscoverySource, fraction: Double)?

    public init(server: DiscoveredServer? = nil, progress: (source: DiscoverySource, fraction: Double)? = nil) {
        self.server = server
        self.progress = progress
    }
}

public enum DiscoveryMerge {
    /// Merges `new` into `existing` when they are the same machine: same `id`, same IPv4, or a shared machine
    /// name (so Finder's saved `MyNAS` and the scan's `mynas.home.arpa` at 10.0.0.5 are one row).
    /// Unions sources, prefers non-nil name/model/port and a live entry's address, keeps insertion order.
    public static func merge(_ existing: [DiscoveredServer], _ new: DiscoveredServer) -> [DiscoveredServer] {
        mergeTracking(existing, new).servers
    }

    /// `merge`, plus the id of the row `new` ended up in and the earlier ids of rows that became that row. A row's
    /// id changes when a server known by name gains its IPv4, so a selection made under the old id must follow.
    public static func mergeTracking(_ existing: [DiscoveredServer], _ new: DiscoveredServer)
        -> (servers: [DiscoveredServer], id: DiscoveredServer.ID, replaced: Set<DiscoveredServer.ID>) {
        var result = existing
        guard let i = result.firstIndex(where: { isSameMachine($0, new) }) else {
            result.append(new)
            return (result, new.id, [])
        }
        let oldID = result[i].id
        absorb(new, into: &result, at: i)
        let id = result[i].id
        // Its new IPv4 may be another row's (a scan that found no name): that is the same machine, so one row.
        if let j = result.indices.first(where: { $0 != i && result[$0].id == id }) {
            let keep = min(i, j), drop = max(i, j)
            absorb(result[drop], into: &result, at: keep)
            result.remove(at: drop)
        }
        return (result, id, oldID == id ? [] : [oldID])
    }

    private static func absorb(_ new: DiscoveredServer, into result: inout [DiscoveredServer], at i: Int) {
        let wasLive = result[i].isLive
        result[i].sources.formUnion(new.sources)
        if !wasLive, new.isLive {
            // A saved entry gains a live address: show what is on the network now.
            result[i].host = new.host
            result[i].ipv4 = new.ipv4 ?? result[i].ipv4
            result[i].port = new.port ?? result[i].port
        }
        result[i].name = result[i].name ?? new.name
        result[i].model = result[i].model ?? new.model
        result[i].port = result[i].port ?? new.port
        result[i].ipv4 = result[i].ipv4 ?? new.ipv4
        if isIPLiteral(result[i].host), !isIPLiteral(new.host) { result[i].host = new.host }
    }

    static func isSameMachine(_ a: DiscoveredServer, _ b: DiscoveredServer) -> Bool {
        if a.id == b.id { return true }
        if let x = a.ipv4, let y = b.ipv4 { return x == y }
        return !a.machineNames.isDisjoint(with: b.machineNames)
    }

    static func isIPLiteral(_ host: String) -> Bool {
        if host.contains(":") { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { UInt8($0) != nil }
    }
}
