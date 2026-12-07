import Testing
import Foundation
import LanLatchCore
@testable import LanLatchSystem

struct ShareListerTests {
    @Test func guestArguments() {
        let a = SMBUtilShareLister.arguments(address: ServerAddress(host: "nas"), account: .guest)
        #expect(a == ["view", "-g", "-N", "//nas"])
    }

    @Test func userArguments() {
        let a = SMBUtilShareLister.arguments(address: ServerAddress(host: "nas"), account: .user(name: "alex"))
        #expect(a == ["view", "//alex@nas"])
        #expect(!a.contains("-g") && !a.contains("-N"))
    }

    @Test func portIsAppended() {
        let a = SMBUtilShareLister.arguments(address: ServerAddress(host: "nas", port: 1445), account: .user(name: "alex"))
        #expect(a.last == "//alex@nas:1445")
    }

    @Test func onlyLineStartsCountAsPasswordPrompts() {
        #expect(SMBUtilShareLister.promptCount(in: "Password for nas: ") == 1)
        #expect(SMBUtilShareLister.promptCount(in: "Password for nas: \r\nPassword for nas: ") == 2)
        // A share comment listed after sign-in is not a prompt.
        let listing = "Password for nas: \r\nShare        Type    Comments\r\nMedia        Disk    Password for the team\r\n"
        #expect(SMBUtilShareLister.promptCount(in: listing) == 1)
        #expect(SMBUtilShareLister.promptCount(in: "") == 0)
    }

    @Test func usernameSpecialCharactersArePercentEncoded() {
        let a = SMBUtilShareLister.arguments(address: ServerAddress(host: "nas"), account: .user(name: "a@b;c:d"))
        #expect(a.last == "//a%40b%3Bc%3Ad@nas")
    }

    @Test(.timeLimit(.minutes(1)))
    func loopbackReturnsPromptlyWithoutHanging() async {
        let start = Date()
        do {
            let shares = try await SMBUtilShareLister().listShares(
                address: ServerAddress(host: "127.0.0.1"), account: .guest, password: nil)
            #expect(shares.allSatisfy { !$0.hasSuffix("$") })
        } catch {
            #expect(error == .unreachable || error == .authFailed || { if case .other = error { return true } else { return false } }())
        }
        #expect(Date().timeIntervalSince(start) < 20)
    }
}

struct PtyProcessTests {
    @Test(.timeLimit(.minutes(1)))
    func childControllingTerminalIsOurPty() throws {
        var answered = false
        let r = try PtyProcess.run(
            executable: "/bin/sh",
            args: ["-c", #"printf "Password for test: " > /dev/tty; IFS= read -r p < /dev/tty; echo "len=${#p}""#],
            timeout: .seconds(10)
        ) { text in
            if !answered && text.contains("Password for") { answered = true; return .write("secret\n") }
            return .none
        }
        #expect(r.outcome == .exited)
        #expect(r.output.contains("len=6"))
        #expect(!r.output.contains("secret"))
    }
}
