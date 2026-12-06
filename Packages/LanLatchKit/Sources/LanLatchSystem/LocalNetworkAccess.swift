import Foundation
import Network
import LanLatchCore

public enum LocalNetworkStatus: Sendable, Equatable {
    case allowed, denied, unknown
}

/// Detects macOS Local Network privacy blocking LanLatch. When it's denied, Bonjour returns nothing and every
/// LAN connection waits with "Local network prohibited", so the UI must say so instead of showing "0 found".
public enum LocalNetworkAccess {
    /// System Settings → Privacy & Security → Local Network.
    public static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")!

    /// A LAN address to test against: the first host of the first non-tunnel IPv4 subnet.
    public static func probeHost(interfaces: [InterfaceAddress] = InterfaceReader.current()) -> String? {
        for i in interfaces where i.family == .ipv4 && i.isUp && !VPNClassifier.isTunnel(i.name)
            && !i.address.hasPrefix("127.") && !i.address.hasPrefix("169.254.") {
            guard let mask = i.netmask, let first = SubnetMath.hosts(address: i.address, netmask: mask).first
            else { continue }
            return first
        }
        return nil
    }

    /// Opens a TCP connection to `host` and reports `.denied` when macOS blocks it for local-network privacy.
    /// Any answer (connected or refused) means `.allowed`. Calling this also makes macOS show its permission
    /// prompt the first time.
    public static func check(host: String, port: UInt16 = 445, timeout: Duration = .seconds(2)) async -> LocalNetworkStatus {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return .unknown }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let queue = DispatchQueue(label: "app.lanlatch.localnetwork")
        return await withCheckedContinuation { (cont: CheckedContinuation<LocalNetworkStatus, Never>) in
            let once = StatusOnce(connection: connection, continuation: cont)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: once.finish(.allowed)
                case .failed: once.finish(.allowed)
                case .waiting:
                    once.finish(Self.isDenied(connection.currentPath) ? .denied : .allowed)
                default: break
                }
            }
            connection.pathUpdateHandler = { path in
                if Self.isDenied(path) { once.finish(.denied) }
            }
            connection.start(queue: queue)
            let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
            queue.asyncAfter(deadline: .now() + seconds) { once.finish(.unknown) }
        }
    }

    static func isDenied(_ path: NWPath?) -> Bool {
        guard let path, path.status != .satisfied else { return false }
        return path.unsatisfiedReason == .localNetworkDenied
    }
}

private final class StatusOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<LocalNetworkStatus, Never>?
    private let connection: NWConnection

    init(connection: NWConnection, continuation: CheckedContinuation<LocalNetworkStatus, Never>) {
        self.connection = connection
        self.continuation = continuation
    }

    func finish(_ status: LocalNetworkStatus) {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        guard let c else { return }
        connection.stateUpdateHandler = nil
        connection.pathUpdateHandler = nil
        connection.cancel()
        c.resume(returning: status)
    }
}
