import Foundation
import LanLatchCore

/// Overall state shown by the menu bar icon.
public enum MenuBarState: Sendable, Equatable {
    /// Everything wanted is mounted.
    case latched
    /// A server failed to sign in, errored or is waiting for the network.
    case trouble
    /// Nothing (or not everything wanted) is mounted.
    case unlatched
    /// "Reconnect automatically" is off.
    case paused

    /// The app icon's drive in every state: filled when latched, outlined when not, badged on trouble, and
    /// without the network line while paused.
    public var symbolName: String {
        switch self {
        case .latched: "externaldrive.connected.to.line.below.fill"
        case .trouble: "externaldrive.fill.trianglebadge.exclamationmark"
        case .unlatched: "externaldrive.connected.to.line.below"
        case .paused: "externaldrive"
        }
    }

    public static func from(statuses: [UUID: ServerStatus], mounted: [UUID: Set<String>],
                            wanted: [UUID: Set<String>], autoReconnect: Bool) -> MenuBarState {
        if !autoReconnect { return .paused }
        let troubled = statuses.values.contains { s in
            switch s {
            case .authFailed, .error, .waitingForNetwork: true
            default: false
            }
        }
        if troubled { return .trouble }
        let anyMounted = mounted.values.contains { !$0.isEmpty }
        let allWantedMounted = wanted.allSatisfy { id, names in names.isSubset(of: mounted[id] ?? []) }
        return anyMounted && allWantedMounted ? .latched : .unlatched
    }
}
