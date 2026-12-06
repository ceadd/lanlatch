public enum SubnetMath {
    /// Usable host addresses of the subnet containing `address`, excluding the network address,
    /// the broadcast address and `address` itself. Masks wider than `/maxPrefix` are clamped to
    /// the `/maxPrefix` block containing `address`. Invalid input yields an empty list.
    public static func hosts(address: String, netmask: String, maxPrefix: Int = 22) -> [String] {
        guard let addr = parse(address), let mask = parse(netmask), isContiguous(mask) else { return [] }
        let maxPrefix = min(max(maxPrefix, 0), 30)
        var prefix = mask.nonzeroBitCount
        var effectiveMask = mask
        if prefix < maxPrefix {
            prefix = maxPrefix
            effectiveMask = maxPrefix == 0 ? 0 : ~UInt32(0) << UInt32(32 - maxPrefix)
        }
        guard prefix <= 30 else { return [] }
        let network = addr & effectiveMask
        let broadcast = network | ~effectiveMask
        guard broadcast > network + 1 else { return [] }
        var out: [String] = []
        out.reserveCapacity(Int(broadcast - network))
        for ip in (network + 1)..<broadcast where ip != addr {
            out.append(format(ip))
        }
        return out
    }

    /// Whether IPv4 `address` lies in `cidr` (`a.b.c.d/n`, or a bare address meaning /32).
    public static func contains(cidr: String, address: String) -> Bool {
        guard let (network, prefix) = parseCIDR(cidr), let ip = parse(address) else { return false }
        let mask: UInt32 = prefix == 0 ? 0 : ~UInt32(0) << UInt32(32 - prefix)
        return ip & mask == network & mask
    }

    /// `cidr` as (network, prefix length), or nil when it isn't an IPv4 CIDR.
    public static func parseCIDR(_ cidr: String) -> (UInt32, Int)? {
        let parts = cidr.trimmingCharacters(in: .whitespaces).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count <= 2, let ip = parse(String(parts[0])) else { return nil }
        guard parts.count == 2 else { return (ip, 32) }
        guard let prefix = Int(parts[1]), (0...32).contains(prefix) else { return nil }
        return (ip, prefix)
    }

    /// The network of `address` with `prefix` bits, as `a.b.c.0/n`.
    public static func network(address: String, prefix: Int) -> String? {
        guard let ip = parse(address), (0...32).contains(prefix) else { return nil }
        let mask: UInt32 = prefix == 0 ? 0 : ~UInt32(0) << UInt32(32 - prefix)
        return "\(format(ip & mask))/\(prefix)"
    }

    static func parse(_ s: String) -> UInt32? {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for p in parts {
            guard let b = UInt8(p) else { return nil }
            value = value << 8 | UInt32(b)
        }
        return value
    }

    private static func isContiguous(_ mask: UInt32) -> Bool {
        let inverted = ~mask
        return inverted & (inverted &+ 1) == 0
    }

    static func format(_ ip: UInt32) -> String {
        "\(ip >> 24 & 255).\(ip >> 16 & 255).\(ip >> 8 & 255).\(ip & 255)"
    }
}
