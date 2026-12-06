import Foundation
import Network
import Testing
import LanLatchCore
@testable import LanLatchSystem

struct ReachabilityProbeTests {
    @Test func reachableWhenListenerAccepts() async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { $0.cancel() }
        let port: UInt16 = await withCheckedContinuation { cont in
            let once = OnceBox(cont)
            listener.stateUpdateHandler = { state in
                if case .ready = state, let p = listener.port?.rawValue { once.resume(p) }
            }
            listener.start(queue: .global())
        }
        defer { listener.cancel() }
        let ok = await ReachabilityProbe().isReachable(
            ServerAddress(host: "127.0.0.1", port: Int(port)), timeout: .seconds(2))
        #expect(ok)
    }

    @Test func unreachableOnClosedPort() async {
        let ok = await ReachabilityProbe().isReachable(
            ServerAddress(host: "127.0.0.1", port: 1), timeout: .milliseconds(500))
        #expect(!ok)
    }
}

private final class OnceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<UInt16, Never>?
    init(_ c: CheckedContinuation<UInt16, Never>) { cont = c }
    func resume(_ v: UInt16) {
        lock.lock(); let c = cont; cont = nil; lock.unlock()
        c?.resume(returning: v)
    }
}
