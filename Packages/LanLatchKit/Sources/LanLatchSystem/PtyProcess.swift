import Foundation
import Darwin

/// Cancellation flag shared between a task-cancellation handler and a blocking pty loop.
final class PtyCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func cancel() { lock.lock(); value = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

/// Runs a child in its own session with a pty slave as its controlling terminal, so programs that
/// prompt through `/dev/tty` (readpassphrase) talk to us rather than to the user's terminal.
struct PtyProcess {
    enum Response { case none, write(String), abort }
    /// `overflow`: the child wrote more than `maxOutput` bytes and was stopped.
    enum Outcome { case exited, timedOut, aborted, cancelled, overflow }
    struct Result { var status: Int32; var output: String; var outcome: Outcome }
    struct Failure: Error { var message: String }

    /// The output kept in memory. `smbutil view` writes a few kilobytes; a server that answers with
    /// megabytes of share names is cut off rather than filling memory.
    static let maxOutput = 1 << 20

    /// Blocking. `respond` sees all output so far after each read and may answer (written to the pty master).
    static func run(executable: String, args: [String], timeout: Duration,
                    cancel: PtyCancelFlag? = nil,
                    respond: (String) -> Response) throws -> Result {
        var master: Int32 = -1, slave: Int32 = -1
        guard openpty(&master, &slave, nil, nil, nil) == 0 else { throw Failure(message: "openpty failed") }
        defer { close(master) }
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)
        _ = fcntl(slave, F_SETFD, FD_CLOEXEC)

        var term = termios()
        if tcgetattr(slave, &term) == 0 { term.c_lflag &= ~tcflag_t(ECHO); tcsetattr(slave, TCSANOW, &term) }

        var nameBuf = [CChar](repeating: 0, count: 128)
        guard ttyname_r(slave, &nameBuf, nameBuf.count) == 0 else { close(slave); throw Failure(message: "ttyname failed") }
        let slavePath = String(decoding: nameBuf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)

        var actions: posix_spawn_file_actions_t? = nil
        var attrs: posix_spawnattr_t? = nil
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attrs)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attrs) }
        posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_SETSID))
        // Opening the tty path (no O_NOCTTY) in the new session makes it the controlling terminal.
        posix_spawn_file_actions_addopen(&actions, 0, slavePath, O_RDWR, 0)
        posix_spawn_file_actions_adddup2(&actions, 0, 1)
        posix_spawn_file_actions_adddup2(&actions, 0, 2)

        var pid: pid_t = 0
        let argv = ([executable] + args).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        let rc = posix_spawn(&pid, executable, &actions, &attrs, argv, environ)
        close(slave)
        guard rc == 0 else { throw Failure(message: "could not launch \(executable)") }

        let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
        let deadline = Date().addingTimeInterval(seconds)
        var data = Data()
        var outcome = Outcome.exited
        var buf = [UInt8](repeating: 0, count: 4096)

        loop: while true {
            if cancel?.isCancelled == true { outcome = .cancelled; break }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { outcome = .timedOut; break }
            var pfd = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
            let r = poll(&pfd, 1, Int32(min(remaining, 0.25) * 1000))
            if r < 0 { if errno == EINTR { continue }; break }
            if r == 0 { continue }
            let n = read(master, &buf, buf.count)
            if n < 0 { if errno == EINTR || errno == EAGAIN { continue }; break } // EIO: child closed the pty
            if n == 0 { break }
            data.append(contentsOf: buf[0..<n])
            if data.count > maxOutput { outcome = .overflow; break }
            switch respond(String(decoding: data, as: UTF8.self)) {
            case .none: break
            case .abort: outcome = .aborted; break loop
            case .write(let s):
                let bytes = Array(s.utf8)
                var off = 0
                while off < bytes.count {
                    let w = bytes[off...].withUnsafeBytes { write(master, $0.baseAddress, $0.count) }
                    if w < 0 { if errno == EINTR { continue }; break }
                    off += w
                }
            }
        }

        var status: Int32 = 0
        // POSIX_SPAWN_SETSID made the child a process-group leader: signal the group, so a grandchild (smbutil
        // under /bin/sh) never outlives a timeout or cancel.
        if outcome != .exited { kill(-pid, SIGTERM) }
        let reapDeadline = Date().addingTimeInterval(2)
        var reaped = false
        while true {
            let w = waitpid(pid, &status, WNOHANG)
            if w == pid || (w < 0 && errno != EINTR) { reaped = true; break }
            if Date() >= reapDeadline { break }
            usleep(20_000)
        }
        if !reaped { kill(-pid, SIGKILL); while waitpid(pid, &status, 0) < 0 && errno == EINTR {} }
        let exit = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
        return Result(status: exit, output: String(decoding: data, as: UTF8.self), outcome: outcome)
    }
}
