import Foundation

struct TestInstant: InstantProtocol {
    var offset: Duration
    func advanced(by d: Duration) -> TestInstant { TestInstant(offset: offset + d) }
    func duration(to other: TestInstant) -> Duration { other.offset - offset }
    static func < (a: TestInstant, b: TestInstant) -> Bool { a.offset < b.offset }
}

/// Manual clock: sleepers resume only when `advance(by:)` moves time past their deadline.
final class TestClock: Clock, @unchecked Sendable {
    typealias Instant = TestInstant

    private struct Sleeper { let deadline: TestInstant; let continuation: CheckedContinuation<Void, Error> }
    private let lock = NSLock()
    private var current = TestInstant(offset: .zero)
    private var sleepers: [UUID: Sleeper] = [:]
    private var requests: [Duration] = []

    var minimumResolution: Duration { .zero }
    var now: TestInstant { lock.withLock { current } }

    /// Durations of every sleep requested so far (including ones later cancelled).
    var sleepRequests: [Duration] { lock.withLock { requests } }
    var activeSleepers: Int { lock.withLock { sleepers.count } }

    func sleep(until deadline: TestInstant, tolerance: Duration?) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                lock.lock()
                requests.append(current.duration(to: deadline))
                if Task.isCancelled {
                    lock.unlock(); cont.resume(throwing: CancellationError())
                } else if deadline <= current {
                    lock.unlock(); cont.resume()
                } else {
                    sleepers[id] = Sleeper(deadline: deadline, continuation: cont)
                    lock.unlock()
                }
            }
        } onCancel: {
            let s = lock.withLock { sleepers.removeValue(forKey: id) }
            s?.continuation.resume(throwing: CancellationError())
        }
    }

    func advance(by d: Duration) {
        lock.lock()
        current = current.advanced(by: d)
        let due = sleepers.filter { $0.value.deadline <= current }
        for key in due.keys { sleepers.removeValue(forKey: key) }
        lock.unlock()
        for s in due.values { s.continuation.resume() }
    }
}

/// Polls `condition` until it holds or about two seconds of real time pass.
func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<200 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}
