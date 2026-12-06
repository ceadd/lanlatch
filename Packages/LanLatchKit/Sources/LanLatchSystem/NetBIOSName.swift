import Darwin
import Foundation

/// NetBIOS node-status lookup (UDP 137), the Windows-style naming Finder's Network browser uses. Many NAS
/// boxes (Samba on Linux, Unraid, TrueNAS, media players) answer it but don't advertise SMB over Bonjour.
public enum NetBIOSName {
    /// The machine's NetBIOS name (e.g. `MYNAS`), or nil when the host doesn't answer within `timeout`.
    /// Blocking: call off the cooperative pool.
    public static func lookup(_ ipv4: String, timeout: TimeInterval = 0.6) -> String? {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(137).bigEndian
        guard inet_pton(AF_INET, ipv4, &addr.sin_addr) == 1 else { return nil }

        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let id = UInt16.random(in: 1...UInt16.max)
        let request = nodeStatusRequest(transactionID: id)
        let sent = request.withUnsafeBytes { buf in
            withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, buf.baseAddress, buf.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent == request.count else { return nil }

        var buffer = [UInt8](repeating: 0, count: 1024)
        let n = recv(fd, &buffer, buffer.count, 0)
        guard n > 0 else { return nil }
        return parseNodeStatus(Array(buffer.prefix(n)), transactionID: id)
    }

    /// A node-status (NBSTAT) query for the wildcard name `*`.
    static func nodeStatusRequest(transactionID: UInt16) -> [UInt8] {
        var p: [UInt8] = [UInt8(transactionID >> 8), UInt8(transactionID & 0xff),
                          0x00, 0x00,   // flags: query
                          0x00, 0x01,   // 1 question
                          0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
        // First-level encoding of "*" padded with NULs to 16 bytes: each nibble + 'A'.
        var name = [UInt8](repeating: 0, count: 16)
        name[0] = UInt8(ascii: "*")
        p.append(0x20)
        for byte in name { p.append(0x41 + (byte >> 4)); p.append(0x41 + (byte & 0x0f)) }
        p.append(0x00)
        p += [0x00, 0x21, 0x00, 0x01]   // type NBSTAT, class IN
        return p
    }

    /// The first unique (non-group) workstation or file-server name in a node-status response, trimmed.
    static func parseNodeStatus(_ r: [UInt8], transactionID: UInt16) -> String? {
        guard r.count >= 57, r[0] == UInt8(transactionID >> 8), r[1] == UInt8(transactionID & 0xff),
              r[2] & 0x80 != 0 else { return nil }   // must be a response to our query
        // header 12 + name 34 + type 2 + class 2 + ttl 4 + rdlength 2 = 56, then the name count.
        let count = Int(r[56])
        var names: [(name: String, suffix: UInt8, group: Bool)] = []
        var offset = 57
        for _ in 0..<count {
            guard offset + 18 <= r.count else { break }
            let raw = r[offset..<offset + 15]
            let suffix = r[offset + 15]
            let group = r[offset + 16] & 0x80 != 0
            let name = String(decoding: raw, as: UTF8.self).trimmingCharacters(in: .whitespaces.union(.controlCharacters))
            names.append((name, suffix, group))
            offset += 18
        }
        let unique = names.filter { !$0.group && !$0.name.isEmpty }
        return (unique.first { $0.suffix == 0x20 } ?? unique.first { $0.suffix == 0x00 })?.name
    }
}
