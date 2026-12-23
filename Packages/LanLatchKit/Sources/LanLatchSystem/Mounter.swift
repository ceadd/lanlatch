import Foundation
import NetFS
import LanLatchCore

public enum MountError: Error, Equatable {
    case authFailed, shareNotFound, unreachable, permissionDenied, busy, alreadyMounted, notMounted, timedOut, other(Int32)
}

public protocol Mounting: Sendable {
    /// Returns the mount point NetFS reports.
    func mount(_ url: URL, account: Account, password: String?) async throws(MountError) -> String
    func unmount(mountPoint: String, force: Bool) async throws(MountError)
    func isBusy(mountPoint: String) -> Bool
}

public struct Mounter: Mounting {
    /// A mount request still pending after this long is cancelled and reported as `.timedOut`.
    static let mountTimeout: DispatchTimeInterval = .seconds(30)

    /// A normal unmount still pending after this long is reported as `.timedOut`. The engine does one thing at a
    /// time, so an unmount that never answers (a server that just died) must not hold up every other server.
    static let unmountTimeout: DispatchTimeInterval = .seconds(30)

    public init() {}

    public func mount(_ url: URL, account: Account, password: String?) async throws(MountError) -> String {
        let openOptions = NSMutableDictionary()
        openOptions[kNAUIOptionKey as String] = kNAUIOptionNoUI as String
        var user: String?
        var pass: String?
        switch account {
        case .guest:
            openOptions[kNetFSUseGuestKey as String] = true
        case .user(let name):
            user = name
            pass = password
        }
        let result: Result<String, MountError> = await withCheckedContinuation { cont in
            let queue = DispatchQueue(label: "app.lanlatch.mount")
            let gate = ResumeOnce(cont)
            var requestID: AsyncRequestID?
            let immediate = NetFSMountURLAsync(
                url as CFURL, nil, user as CFString?, pass as CFString?,
                openOptions as CFMutableDictionary, nil, &requestID, queue
            ) { status, _, mountpoints in
                if status == 0 {
                    let first = (mountpoints as? [String])?.first
                    gate.resume(first.map { .success($0) } ?? .failure(.other(0)))
                } else {
                    gate.resume(.failure(Self.mapMountStatus(status)))
                }
            }
            // A non-zero return means the request never started and the block will not run.
            if immediate != 0 {
                gate.resume(.failure(Self.mapMountStatus(immediate)))
            } else if let requestID {
                let request = RequestHandle(requestID)
                queue.asyncAfter(deadline: .now() + Self.mountTimeout) {
                    guard gate.resume(.failure(.timedOut)) else { return }
                    _ = NetFSMountURLCancel(request.id)
                }
            }
        }
        return try result.get()
    }

    static func mapMountStatus(_ status: Int32) -> MountError {
        switch status {
        case EAUTH, -6600: .authFailed  // -6600 kNetAuthErrorInternal (auth failure surfaced by NetAuth)
        case ENOENT: .shareNotFound
        case EHOSTUNREACH, ETIMEDOUT, ENETUNREACH, ECONNREFUSED: .unreachable
        // EPERM is a refusal for this share (or by macOS), not a wrong password: it must not latch the server.
        case EACCES, EPERM: .permissionDenied
        case EBUSY: .busy
        case EEXIST: .alreadyMounted
        default: .other(status)
        }
    }

    /// Concurrent: one stalled unmount must never hold up the others.
    private static let unmountQueue = DispatchQueue(label: "app.lanlatch.unmount", attributes: .concurrent)

    public func unmount(mountPoint: String, force: Bool) async throws(MountError) {
        if force {
            let code: Int32 = await withCheckedContinuation { cont in
                Self.unmountQueue.async {
                    // Directly, not through Disk Arbitration: that waits for other apps to approve the unmount (seen
                    // >10 s), and macOS shows "Server connections interrupted" unless a forced unmount has begun.
                    // MNT_NOBLOCK: don't wait for a server that no longer answers (a dead VPN or Wi-Fi route);
                    // without it each forced unmount of a dead smbfs mount can stall for many seconds.
                    cont.resume(returning: Darwin.unmount(mountPoint, MNT_FORCE | MNT_NOBLOCK) == 0 ? 0 : errno)
                }
            }
            if code != 0 { throw Self.mapUnmountErrno(code) }
            return
        }
        let url = URL(fileURLWithPath: mountPoint)
        let failure = await Self.firstAnswer(within: Self.unmountTimeout) { answer in
            FileManager.default.unmountVolume(at: url, options: [.withoutUI]) { error in
                answer(error.map { Self.mapUnmountErrno(Self.errnoValue(of: $0 as NSError)) })
            }
        }
        if let failure { throw failure }
    }

    /// The error `start` reports (nil: success), or `.timedOut` when it hasn't reported within `timeout`.
    static func firstAnswer(within timeout: DispatchTimeInterval,
                            _ start: (@escaping @Sendable (MountError?) -> Void) -> Void) async -> MountError? {
        let result: Result<String, MountError> = await withCheckedContinuation { cont in
            let gate = ResumeOnce(cont)
            unmountQueue.asyncAfter(deadline: .now() + timeout) { gate.resume(.failure(.timedOut)) }
            start { error in gate.resume(error.map { .failure($0) } ?? .success("")) }
        }
        if case .failure(let error) = result { return error }
        return nil
    }

    /// Observed for a busy volume: NSCocoaErrorDomain 769 (NSFileManagerUnmountBusyError) with underlying
    /// NSMachErrorDomain 49168 ("mount device busy", DiskArbitration dissent). Normalized to EBUSY.
    private static let daBusyCode = 49168

    private static func errnoValue(of error: NSError) -> Int32 {
        if error.domain == NSPOSIXErrorDomain { return Int32(error.code) }
        if error.domain == NSCocoaErrorDomain, error.code == 769 { return EBUSY }
        if error.domain == NSCocoaErrorDomain, error.code == NSFileNoSuchFileError { return ENOENT }
        if error.domain == NSMachErrorDomain, error.code == daBusyCode { return EBUSY }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError { return errnoValue(of: underlying) }
        return Int32(truncatingIfNeeded: error.code)
    }

    static func mapUnmountErrno(_ code: Int32) -> MountError {
        switch code {
        case EBUSY: .busy
        case EINVAL, ENOENT: .notMounted  // unmount(2) on a path that is no longer a mount point
        default: .other(code)
        }
    }

    public func isBusy(mountPoint: String) -> Bool {
        let pidCount = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard pidCount > 0 else { return false }
        let capacity = Int(pidCount) / MemoryLayout<pid_t>.stride + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        // VOLUME semantics apply only when the path is itself a volume root; otherwise match the path.
        var fs = Darwin.statfs()
        let isVolumeRoot = statfs(mountPoint, &fs) == 0 && withUnsafePointer(to: &fs.f_mntonname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) } == mountPoint
        }
        let flags = isVolumeRoot ? UInt32(PROC_LISTPIDSPATH_PATH_IS_VOLUME) : 0
        let n = pids.withUnsafeMutableBytes {
            proc_listpidspath(UInt32(PROC_ALL_PIDS), 0, mountPoint, flags, $0.baseAddress, Int32($0.count))
        }
        return n > 0
    }
}

private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<Result<String, MountError>, Never>?
    init(_ c: CheckedContinuation<Result<String, MountError>, Never>) { cont = c }
    /// Returns false when an earlier result already resumed the continuation.
    @discardableResult
    func resume(_ r: Result<String, MountError>) -> Bool {
        lock.lock(); let c = cont; cont = nil; lock.unlock()
        c?.resume(returning: r)
        return c != nil
    }
}

/// NetFS's opaque request id, carried to the timeout block (used only on the request's queue).
private struct RequestHandle: @unchecked Sendable {
    let id: AsyncRequestID
    init(_ id: AsyncRequestID) { self.id = id }
}
