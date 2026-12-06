import Foundation
import LanLatchCore

public protocol MountTableReading: Sendable {
    func smbMounts(ownedMountPoints: Set<String>) -> [MountRecord]
}

public struct MountTable: MountTableReading {
    public init() {}

    public func smbMounts(ownedMountPoints: Set<String>) -> [MountRecord] {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }
        var buffer = [Darwin.statfs](repeating: Darwin.statfs(), count: Int(count))
        let size = Int(count) * MemoryLayout<statfs>.stride
        let filled = buffer.withUnsafeMutableBufferPointer { getfsstat($0.baseAddress, Int32(size), MNT_NOWAIT) }
        guard filled > 0 else { return [] }

        var records: [MountRecord] = []
        for var fs in buffer.prefix(Int(filled)) {
            let type = withUnsafePointer(to: &fs.f_fstypename) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) { String(cString: $0) }
            }
            guard type == "smbfs" else { continue }
            let from = withUnsafePointer(to: &fs.f_mntfromname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            let on = withUnsafePointer(to: &fs.f_mntonname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            guard let parsed = Self.parse(fromName: from, mountPoint: on) else { continue }
            let volumeID = UInt64(UInt32(bitPattern: fs.f_fsid.val.0)) << 32 | UInt64(UInt32(bitPattern: fs.f_fsid.val.1))
            records.append(MountRecord(host: parsed.host, share: parsed.share, mountPoint: on,
                                       ownedByLanLatch: ownedMountPoints.contains(on), rawHost: parsed.rawHost,
                                       volumeID: volumeID))
        }
        return records
    }

    /// Parses an `f_mntfromname` such as `//user:pw@host._smb._tcp.local:1445/Share%20Name`.
    /// `host` is normalized for matching; `rawHost` is the host as mounted (Bonjour service suffix removed),
    /// for resolving. Neither carries the port, which is returned separately. The share is percent-decoded.
    static func parse(fromName: String, mountPoint: String)
        -> (host: String, rawHost: String, port: Int?, share: String)? {
        guard fromName.hasPrefix("//") else { return nil }
        let rest = fromName.dropFirst(2)
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        var authority = String(rest[..<slash])
        let encodedShare = String(rest[rest.index(after: slash)...])
        if let at = authority.lastIndex(of: "@") {
            authority = String(authority[authority.index(after: at)...])
        }
        let (hostPart, port) = splitPort(authority)
        var host = hostPart.removingPercentEncoding ?? hostPart
        host = host.replacingOccurrences(of: "._smb._tcp", with: "")
        if host.hasPrefix("["), host.hasSuffix("]"), host.count >= 2 { host = String(host.dropFirst().dropLast()) }
        guard !host.isEmpty, !encodedShare.isEmpty else { return nil }
        let share = encodedShare.removingPercentEncoding ?? encodedShare
        return (HostMatcher.normalize(host), host, port, share)
    }

    /// Splits `host:port`, `[v6]:port` or a bare host; a bare IPv6 address (several colons) has no port.
    private static func splitPort(_ authority: String) -> (host: String, port: Int?) {
        if authority.hasPrefix("["), let close = authority.firstIndex(of: "]") {
            let host = String(authority[...close])
            let after = authority[authority.index(after: close)...]
            return (host, after.hasPrefix(":") ? Int(after.dropFirst()) : nil)
        }
        let colons = authority.filter { $0 == ":" }.count
        guard colons == 1, let colon = authority.firstIndex(of: ":") else { return (authority, nil) }
        return (String(authority[..<colon]), Int(authority[authority.index(after: colon)...]))
    }
}
