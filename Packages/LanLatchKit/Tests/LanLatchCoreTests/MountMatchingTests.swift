import Testing
@testable import LanLatchCore

@Suite struct MountMatchingTests {
    @Test func localSuffixAndCaseIgnored() {
        #expect(HostMatcher.sameHost("NAS.local", "nas", resolved: [:]))
    }

    @Test func resolvedIPsIntersect() {
        #expect(HostMatcher.sameHost("nas", "192.168.1.20", resolved: ["nas": ["192.168.1.20"]]))
    }

    @Test func differentHostsDoNotMatch() {
        #expect(!HostMatcher.sameHost("nas", "other", resolved: [:]))
    }

    @Test func bracketedIPv6Matches() {
        #expect(HostMatcher.sameHost("[fd00::5]", "fd00::5", resolved: [:]))
        #expect(HostMatcher.normalize("[FD00::5]") == "fd00::5")
    }

    @Test func trailingDotStripped() {
        #expect(HostMatcher.normalize("Nas.") == "nas")
    }

    @Test func resolvedKeysAndIPsAreNormalized() {
        #expect(HostMatcher.sameHost("NAS.local", "[fd00::5]", resolved: ["nas": ["FD00::5"]]))
    }

    @Test func wantedSetLifecycle() {
        let s = Server(id: .init(), displayName: "n", primary: .init(host: "nas"), alternate: nil,
                       account: .guest,
                       shares: [Share(name: "A", mountAtLaunch: true), Share(name: "B", mountAtLaunch: false)])
        var w = WantedSet.initial(s)
        #expect(w.contains("A") && !w.contains("B"))
        w.userMounted("B")
        #expect(w.contains("B"))
        w.userEjected("B")
        w.userEjected("A")
        #expect(!w.contains("A") && !w.contains("B"))
        w.userMounted("B")
        w.userEjected("B")
        w.resetForMountAll(s)
        #expect(w.contains("A") && w.contains("B"))
    }
}
