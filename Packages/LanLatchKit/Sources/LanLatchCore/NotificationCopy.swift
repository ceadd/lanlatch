import Foundation

/// The three "Notify on" toggles from General.
public struct NotificationPrefs: Sendable, Equatable {
    public var onSwitch: Bool
    public var onLoss: Bool
    public var onAuthFailure: Bool

    public init(onSwitch: Bool, onLoss: Bool, onAuthFailure: Bool) {
        self.onSwitch = onSwitch
        self.onLoss = onLoss
        self.onAuthFailure = onAuthFailure
    }
}

/// User-facing notification text for each `NotificationKind` (spec §7.7).
public enum NotificationCopy {
    /// Whether a notification of `kind` should be posted under the user's toggles.
    public static func shouldPost(kind: NotificationKind, prefs: NotificationPrefs) -> Bool {
        switch kind {
        case .switched, .switching, .switchingAfterVPN, .reconnected: prefs.onSwitch
        case .lost, .disconnected: prefs.onLoss
        case .authFailed: prefs.onAuthFailure
        }
    }

    public static func make(kind: NotificationKind, serverName: String, route: Route?,
                            shareCount: Int?) -> (title: String, body: String) {
        let address = route == .alternate ? "alternate" : "main"
        let n = shareCount ?? 0
        let shares = n == 1 ? "1 share" : "\(n) shares"
        switch kind {
        case .switching:
            return ("Switching \(serverName) to its \(address) address",
                    "Your shares will be back in a moment")
        case .switchingAfterVPN:
            return ("Switching \(serverName) to its \(address) address",
                    "The VPN volumes are clearing first; your shares will be back in about a minute")
        case .switched:
            return ("Switched \(serverName) to its \(address) address", "\(shares) remounted")
        case .reconnected:
            return ("Connected to \(serverName)", "\(shares) mounted from its \(address) address")
        case .disconnected:
            return ("Disconnected from \(serverName)",
                    "Not on a home network, so its shares were unmounted safely. They come back when you are.")
        case .lost:
            return ("\(serverName) is unreachable",
                    "Shares were disconnected safely and will reconnect when it's back")
        case .authFailed:
            return ("Couldn't sign in to \(serverName)", "Check the password in LanLatch Settings")
        }
    }
}
