import Foundation

/// Which user notification, if any, an activity entry should raise.
public enum NotificationKind: String, Codable, Sendable {
    case switched, lost, authFailed
    /// A route change has started; its shares are on their way back.
    case switching
    /// A route change that first waits for mounts on a vanished VPN to clear (about a minute).
    case switchingAfterVPN
    /// Back on an address after having none (e.g. home again).
    case reconnected
    /// Unmounted on purpose: not on a home network (and the server's VPN, if it has one, isn't connected).
    case disconnected
}

public struct ActivityEntry: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case evaluation, routeChange, mount, unmount, error, info
    }

    public var id: UUID
    public var date: Date
    public var serverName: String?
    public var kind: Kind
    public var message: String
    public var notification: NotificationKind?
    /// For `.switched`: the route switched to.
    public var route: Route?
    /// For `.switched`: how many shares were remounted.
    public var shareCount: Int?

    public init(id: UUID = UUID(), date: Date = Date(), serverName: String?, kind: Kind, message: String,
                notification: NotificationKind? = nil, route: Route? = nil, shareCount: Int? = nil) {
        self.id = id
        self.date = date
        self.serverName = serverName
        self.kind = kind
        self.message = message
        self.notification = notification
        self.route = route
        self.shareCount = shareCount
    }
}

/// The most recent activity entries, oldest first. Never holds passwords: callers log messages only.
public struct ActivityLog: Codable, Sendable {
    /// Older entries are dropped as new ones arrive: days of history, since idle evaluations aren't logged.
    public static let capacity = 500

    public private(set) var entries: [ActivityEntry]

    public init(entries: [ActivityEntry] = []) {
        self.entries = Array(entries.suffix(Self.capacity))
    }

    public mutating func append(_ entry: ActivityEntry) {
        entries.append(entry)
        if entries.count > Self.capacity { entries.removeFirst(entries.count - Self.capacity) }
    }

    public mutating func clear() { entries.removeAll() }

    /// One line per entry: `<ISO 8601 date> [<kind>] <server>: <message>`.
    public func exportText() -> String {
        entries.map { e in
            let server = e.serverName.map { "\($0): " } ?? ""
            return "\(e.date.formatted(.iso8601)) [\(e.kind.rawValue)] \(server)\(e.message)"
        }.joined(separator: "\n")
    }

    public static var defaultURL: URL {
        URL.applicationSupportDirectory
            .appendingPathComponent("LanLatch", isDirectory: true)
            .appendingPathComponent("activity.json")
    }

    /// Loads a saved log; a missing or unreadable file yields an empty log.
    public static func load(from url: URL) -> ActivityLog {
        guard let data = try? Data(contentsOf: url),
              let log = try? JSONDecoder().decode(ActivityLog.self, from: data) else { return ActivityLog() }
        return ActivityLog(entries: log.entries)
    }

    public func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }
}
