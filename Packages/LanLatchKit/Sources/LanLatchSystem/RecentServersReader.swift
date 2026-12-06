import Foundation
import LanLatchCore

/// Best-effort reader of servers this Mac has used: Finder's recent/favourite server lists (macOS protects
/// that folder, so it often can't be read), SMB servers saved in the Keychain, and currently mounted SMB
/// volumes. Any failure yields fewer results, never an error.
public struct RecentServersReader: Sendable {
    private let directory: URL
    private let knownHosts: @Sendable () -> [String]

    public init(directory: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/com.apple.sharedfilelist"),
                knownHosts: @escaping @Sendable () -> [String] = RecentServersReader.systemKnownHosts) {
        self.directory = directory
        self.knownHosts = knownHosts
    }

    /// SMB hosts from the Keychain and the mount table.
    public static let systemKnownHosts: @Sendable () -> [String] = {
        KeychainCredentialStore.smbServerHosts() + MountTable().smbMounts(ownedMountPoints: []).map(\.rawHost)
    }

    public func servers() -> AsyncStream<DiscoveryEvent> {
        let directory = self.directory
        let knownHosts = self.knownHosts
        return AsyncStream { continuation in
            let task = Task {
                for server in Self.readServers(in: directory, knownHosts: knownHosts()) {
                    if Task.isCancelled { break }
                    continuation.yield(DiscoveryEvent(server: server))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func readServers(in directory: URL, knownHosts: [String] = []) -> [DiscoveredServer] {
        var urls: [URL] = []
        if let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) {
            let prefixes = ["com.apple.LSSharedFileList.RecentServers.sfl", "com.apple.LSSharedFileList.FavoriteServers.sfl"]
            for name in names.sorted() where prefixes.contains(where: name.hasPrefix) {
                guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)) else { continue }
                urls += smbURLs(in: data)
            }
        }
        for host in knownHosts {
            var c = URLComponents()
            c.scheme = "smb"
            c.host = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
            if let url = c.url { urls.append(url) }
        }
        var seen = Set<String>()
        var out: [DiscoveredServer] = []
        for url in urls {
            guard let server = server(from: url) else { continue }
            if seen.insert(server.id).inserted { out.append(server) }
        }
        return out
    }

    private static let serviceSuffix = "._smb._tcp.local"

    /// A recent-server URL as a discovered server whose host passed AddressParser, or nil.
    /// `URL.host` is decoded and unbracketed, so: a Bonjour service name (`My NAS._smb._tcp.local`) becomes a
    /// name hint with host `My-NAS.local` when that is a valid hostname; a raw IPv6 address is bracketed and
    /// loses any scope id (`%en0`); anything else that doesn't parse is dropped.
    static func server(from url: URL) -> DiscoveredServer? {
        guard var host = url.host(percentEncoded: false), !host.isEmpty else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        var name: String?
        if host.lowercased().hasSuffix(serviceSuffix) {
            let instance = String(host.dropLast(serviceSuffix.count))
            guard !instance.isEmpty else { return nil }
            name = instance
            host = instance.replacingOccurrences(of: " ", with: "-") + ".local"
        } else if host.contains(":") {
            if let percent = host.firstIndex(of: "%") { host = String(host[..<percent]) }
            host = "[\(host)]"
        }
        guard case .success(let parsed) = AddressParser.parse(host), parsed.address.port == nil,
              ServerAddress(host: parsed.address.host).isValid else { return nil }
        return DiscoveredServer(name: name, host: parsed.address.host, port: url.port, sources: [.recent])
    }

    private static func smbURLs(in data: Data) -> [URL] {
        var found: [URL] = []
        // Plain plist walk only: no class instantiation, so nothing in the file can run initWithCoder.
        if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
           let objects = (plist as? [String: Any])?["$objects"] {
            collect(objects, into: &found, depth: 0)
        }
        return found
    }

    /// Non-resolving read of the volume's remount URL (works for unmounted network volumes);
    /// falls back to resolving the bookmark without UI or mounting.
    private static func bookmarkedSMBURL(_ data: Data) -> URL? {
        if let values = URL.resourceValues(forKeys: [.volumeURLForRemountingKey], fromBookmarkData: data),
           let url = values.volumeURLForRemounting, url.scheme?.lowercased() == "smb" {
            return url
        }
        var stale = false
        if let url = try? URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting],
                              relativeTo: nil, bookmarkDataIsStale: &stale),
           url.scheme?.lowercased() == "smb" { return url }
        return nil
    }

    private static func collect(_ value: Any, into found: inout [URL], depth: Int) {
        guard depth < 12 else { return }
        switch value {
        case let url as URL:
            if url.scheme?.lowercased() == "smb" { found.append(url) }
        case let s as String:
            if s.lowercased().hasPrefix("smb://"), let url = URL(string: s) { found.append(url) }
        case let d as Data:
            if d.starts(with: Array("book".utf8)) {
                if let url = bookmarkedSMBURL(d) { found.append(url) }
            }
        case let a as [Any]:
            a.forEach { collect($0, into: &found, depth: depth + 1) }
        case let d as [String: Any]:
            d.values.forEach { collect($0, into: &found, depth: depth + 1) }
        case let d as NSDictionary:
            d.allValues.forEach { collect($0, into: &found, depth: depth + 1) }
        default:
            break
        }
    }
}
