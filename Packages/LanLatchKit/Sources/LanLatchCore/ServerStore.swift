import Foundation

public final class ServerStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public static var defaultURL: URL {
        URL.applicationSupportDirectory
            .appendingPathComponent("LanLatch", isDirectory: true)
            .appendingPathComponent("servers.json")
    }

    public func load() throws -> [Server] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        let data = try Data(contentsOf: fileURL)
        return try JSONDecoder().decode([Server].self, from: data)
    }

    /// Moves an unreadable settings file aside to `servers.json.bad` (or `servers.json.bad-<timestamp>` when
    /// that exists) so a later save can't overwrite it. Returns the new location, or nil when there is no file.
    @discardableResult
    public func quarantineCorruptFile(now: Date = Date()) throws -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else { return nil }
        let dir = fileURL.deletingLastPathComponent()
        let base = fileURL.lastPathComponent + ".bad"
        var target = dir.appendingPathComponent(base)
        if fm.fileExists(atPath: target.path) {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyyMMdd-HHmmss"
            target = dir.appendingPathComponent("\(base)-\(f.string(from: now))")
            var n = 2
            while fm.fileExists(atPath: target.path) {
                target = dir.appendingPathComponent("\(base)-\(f.string(from: now))-\(n)")
                n += 1
            }
        }
        try fm.moveItem(at: fileURL, to: target)
        return target
    }

    public func save(_ servers: [Server]) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(servers).write(to: fileURL, options: .atomic)
    }
}
