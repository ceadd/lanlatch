import Testing
@testable import LanLatchSystem

struct HostResolverTests {
    @Test func resolvesLiteralsAndStripsBrackets() async {
        #expect(await HostResolver.resolve("127.0.0.1", timeout: .seconds(2)) == ["127.0.0.1"])
        #expect(await HostResolver.resolve("[::1]", timeout: .seconds(2)).contains("::1"))
    }

    @Test func unresolvableHostIsEmpty() async {
        #expect(await HostResolver.resolve("no-such-host.invalid", timeout: .seconds(2)).isEmpty)
    }
}
