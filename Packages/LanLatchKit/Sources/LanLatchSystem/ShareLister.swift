import Foundation
import Darwin
import LanLatchCore

public enum ShareListError: Error, Equatable {
    /// The server rejected the name or password.
    case authFailed
    /// The server asked for a password and none was given.
    case passwordRequired
    case unreachable
    case other(String)
}

public protocol ShareListing: Sendable {
    func listShares(address: ServerAddress, account: Account, password: String?) async throws(ShareListError) -> [String]
}

/// Lists shares by running `/usr/bin/smbutil view` on a pty. The password is never placed in the
/// arguments or environment; it is written to the pty master only after a `Password for` prompt.
public struct SMBUtilShareLister: ShareListing {
    static let timeout: TimeInterval = 15

    public init() {}

    private static let userAllowed: CharacterSet = {
        var set = CharacterSet.urlUserAllowed
        set.remove(charactersIn: "@;:/")
        return set
    }()

    static func arguments(address: ServerAddress, account: Account) -> [String] {
        var args = ["view"]
        let target: String
        switch account {
        case .guest:
            args += ["-g", "-N"]
            target = address.host
        case .user(let name):
            let encoded = name.addingPercentEncoding(withAllowedCharacters: userAllowed) ?? name
            target = "\(encoded)@\(address.host)"
        }
        args.append("//" + target + (address.port.map { ":\($0)" } ?? ""))
        return args
    }

    public func listShares(address: ServerAddress, account: Account, password: String?) async throws(ShareListError) -> [String] {
        let args = Self.arguments(address: address, account: account)
        let flag = PtyCancelFlag()
        let result: Swift.Result<String, ShareListError> = await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                let once = OnceResume(cont)
                DispatchQueue.global(qos: .userInitiated).async {
                    once.resume(Self.run(arguments: args, password: password, cancel: flag))
                }
            }
        } onCancel: { flag.cancel() }
        switch result {
        case .success(let output): return ShareListParser.parse(output)
        case .failure(let e): throw e
        }
    }

    private final class OnceResume: @unchecked Sendable {
        private let lock = NSLock()
        private var cont: CheckedContinuation<Swift.Result<String, ShareListError>, Never>?
        init(_ c: CheckedContinuation<Swift.Result<String, ShareListError>, Never>) { cont = c }
        func resume(_ value: Swift.Result<String, ShareListError>) {
            lock.lock(); let c = cont; cont = nil; lock.unlock()
            c?.resume(returning: value)
        }
    }

    /// Password prompts in the output so far: lines that start with `Password for`. Only line starts count, so a
    /// share comment containing those words (listed after sign-in) is never taken for a prompt.
    static func promptCount(in text: String) -> Int {
        text.split(whereSeparator: \.isNewline).filter { $0.drop(while: \.isWhitespace).hasPrefix("Password for") }.count
    }

    /// Blocking; runs on a dedicated dispatch thread.
    private static func run(arguments: [String], password: String?, cancel: PtyCancelFlag) -> Swift.Result<String, ShareListError> {
        var promptsAnswered = 0
        var unanswered = false
        let res: PtyProcess.Result
        do {
            // smbutil never prompts for a password when it is the session leader of its pty: it tries silently
            // and fails with "Authentication error". Running it as a child of /bin/sh (not `exec`) makes it
            // prompt normally. Arguments go through "$@", never into the command string.
            res = try PtyProcess.run(executable: "/bin/sh",
                                     args: ["-c", "/usr/bin/smbutil \"$@\"", "smbutil"] + arguments,
                                     timeout: .seconds(timeout), cancel: cancel) { text in
                let prompts = promptCount(in: text)
                guard prompts > promptsAnswered else { return .none }
                // A prompt we cannot answer, or a repeat prompt (password rejected), is an auth failure.
                guard let password, !password.isEmpty else { unanswered = true; return .abort }
                guard promptsAnswered == 0 else { return .abort }
                promptsAnswered = 1
                return .write(password + "\n")
            }
        } catch {
            return .failure(.other("could not run smbutil"))
        }
        switch res.outcome {
        case .aborted: return .failure(unanswered ? .passwordRequired : .authFailed)
        case .timedOut: return .failure(.unreachable)
        case .cancelled: return .failure(.other("cancelled"))
        case .overflow: return .failure(.other("the server's answer was too long"))
        case .exited: break
        }
        let text = res.output
        if res.status != 0 {
            if text.contains("Authentication error") { return .failure(.authFailed) }
            if text.contains("could not be found") || text.contains("Connection refused")
                || text.contains("timed out") || text.contains("No route to host") {
                return .failure(.unreachable)
            }
            let lastLine = text.split(whereSeparator: \.isNewline).last.map(String.init) ?? "smbutil failed"
            return .failure(.other(lastLine))
        }
        return .success(text)
    }
}
