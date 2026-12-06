import Foundation
import Network
import LanLatchCore

public protocol Probing: Sendable {
    func isReachable(_ a: ServerAddress, timeout: Duration) async -> Bool
    /// Like `isReachable`, but tells "macOS blocked us" apart from "no answer".
    func probe(_ a: ServerAddress, timeout: Duration) async -> ProbeResult
}

public enum ProbeResult: Sendable, Equatable {
    case reachable, unreachable
    /// macOS Local Network privacy refused the connection: says nothing about the server.
    case blocked
}

extension Probing {
    public func probe(_ a: ServerAddress, timeout: Duration) async -> ProbeResult {
        await isReachable(a, timeout: timeout) ? .reachable : .unreachable
    }
}

/// TCP connect to `a.port ?? 445`; true only when the connection reaches `.ready` before the timeout.
public struct ReachabilityProbe: Probing {
    public init() {}

    public func isReachable(_ a: ServerAddress, timeout: Duration) async -> Bool {
        await probe(a, timeout: timeout) == .reachable
    }

    public func probe(_ a: ServerAddress, timeout: Duration) async -> ProbeResult {
        guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: a.port ?? 445)) else { return .unreachable }
        let connection = NWConnection(host: NWEndpoint.Host(a.host), port: port, using: .tcp)
        let queue = DispatchQueue(label: "app.lanlatch.probe")
        return await withCheckedContinuation { (cont: CheckedContinuation<ProbeResult, Never>) in
            let gate = Gate(connection: connection, continuation: cont)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: gate.finish(.reachable)
                case .waiting:
                    gate.finish(LocalNetworkAccess.isDenied(connection.currentPath) ? .blocked : .unreachable)
                case .failed, .cancelled: gate.finish(.unreachable)
                default: break
                }
            }
            connection.start(queue: queue)
            let nanos = timeout.components.seconds * 1_000_000_000 + timeout.components.attoseconds / 1_000_000_000
            queue.asyncAfter(deadline: .now() + .nanoseconds(Int(max(0, nanos)))) { gate.finish(.unreachable) }
        }
    }
}

/// Resolves the continuation exactly once and cancels the connection on every path.
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<ProbeResult, Never>?
    private let connection: NWConnection

    init(connection: NWConnection, continuation: CheckedContinuation<ProbeResult, Never>) {
        self.connection = connection
        self.continuation = continuation
    }

    func finish(_ value: ProbeResult) {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        guard let c else { return }
        connection.stateUpdateHandler = nil
        connection.cancel()
        c.resume(returning: value)
    }
}
