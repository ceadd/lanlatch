import Testing
@testable import LanLatchCore

struct SavedLoginTests {
    private let live = DiscoveredServer(name: "mynas", ipv4: "10.0.0.5", host: "mynas.home.arpa", sources: [.scan])

    @Test func finderLoginSavedUnderMachineNameMatchesCaseInsensitively() {
        let logins = [SavedLogin(host: "10.9.9.9", account: "x"), SavedLogin(host: "MyNAS", account: "alex")]
        #expect(SavedLogin.best(for: live, in: logins) == SavedLogin(host: "MyNAS", account: "alex"))
    }

    @Test func loginSavedUnderIPv4Matches() {
        #expect(SavedLogin.best(for: live, in: [SavedLogin(host: "10.0.0.5", account: "alex")])?.account == "alex")
    }

    @Test func exactAddressWinsOverMachineName() {
        let logins = [SavedLogin(host: "mynas", account: "old"), SavedLogin(host: "mynas.home.arpa", account: "new")]
        #expect(SavedLogin.best(for: live, in: logins)?.account == "new")
    }

    @Test func unrelatedLoginsDontMatch() {
        let logins = [SavedLogin(host: "100.64.0.9", account: "alex"), SavedLogin(host: "othernas", account: "alex")]
        #expect(SavedLogin.best(for: live, in: logins) == nil)
    }
}
