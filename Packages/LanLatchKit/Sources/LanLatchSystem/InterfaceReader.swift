import Darwin
import Foundation
import LanLatchCore

public enum InterfaceReader {
    /// Snapshot of all IPv4/IPv6 interface addresses via getifaddrs.
    public static func current() -> [InterfaceAddress] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }

        var result: [InterfaceAddress] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let sa = entry.pointee.ifa_addr else { continue }
            let family: InterfaceAddress.Family
            switch Int32(sa.pointee.sa_family) {
            case AF_INET: family = .ipv4
            case AF_INET6: family = .ipv6
            default: continue
            }
            guard let address = numericHost(sa) else { continue }
            let netmask: String? = entry.pointee.ifa_netmask.flatMap { mask in
                family == .ipv4 ? ipv4Netmask(mask) : numericHost(mask)
            }
            result.append(InterfaceAddress(
                name: String(cString: entry.pointee.ifa_name),
                family: family,
                address: address,
                netmask: netmask,
                isUp: entry.pointee.ifa_flags & UInt32(IFF_UP) != 0
            ))
        }
        return result
    }

    /// Dotted-quad IPv4 netmask read straight from the sockaddr_in bytes. BSD may truncate netmask
    /// sockaddrs (sa_len < 16, trailing zero bytes dropped), which makes getnameinfo fail, so bytes
    /// beyond sa_len count as zero.
    static func ipv4Netmask(_ sa: UnsafePointer<sockaddr>) -> String? {
        guard Int32(sa.pointee.sa_family) == AF_INET || sa.pointee.sa_family == 0 else { return nil }
        let length = Int(sa.pointee.sa_len)
        let addrOffset = MemoryLayout<sockaddr_in>.offset(of: \.sin_addr)!
        let raw = UnsafeRawPointer(sa)
        var octets: [UInt8] = []
        for i in 0..<4 {
            let offset = addrOffset + i
            octets.append(offset < length ? raw.load(fromByteOffset: offset, as: UInt8.self) : 0)
        }
        if octets.allSatisfy({ $0 == 0 }) { return nil }
        return octets.map(String.init).joined(separator: ".")
    }

    private static func numericHost(_ sa: UnsafePointer<sockaddr>) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let rc = getnameinfo(sa, socklen_t(sa.pointee.sa_len), &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST)
        guard rc == 0 else { return nil }
        var host = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        // Strip IPv6 scope suffix (e.g. fe80::1%utun0).
        if let pct = host.firstIndex(of: "%") { host = String(host[..<pct]) }
        return host
    }
}
