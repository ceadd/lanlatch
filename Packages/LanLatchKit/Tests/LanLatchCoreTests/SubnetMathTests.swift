import Testing
@testable import LanLatchCore

struct SubnetMathTests {
    @Test func slash24ExcludesNetworkBroadcastAndSelf() {
        let h = SubnetMath.hosts(address: "192.168.1.20", netmask: "255.255.255.0")
        #expect(h.count == 253)
        #expect(!h.contains("192.168.1.0"))
        #expect(!h.contains("192.168.1.255"))
        #expect(!h.contains("192.168.1.20"))
    }

    @Test func wideMaskClampsToSlash22() {
        let h = SubnetMath.hosts(address: "10.0.5.9", netmask: "255.0.0.0")
        #expect(h.count == 1021)
        #expect(h.first == "10.0.4.1")
        #expect(h.last == "10.0.7.254")
    }

    @Test func slash30() {
        // .20/30 is block .20-.23: network .20 (also the address itself) and broadcast .23 are excluded.
        #expect(SubnetMath.hosts(address: "192.168.1.20", netmask: "255.255.255.252") == ["192.168.1.21", "192.168.1.22"])
        // From a usable host the address itself is also dropped, leaving one.
        #expect(SubnetMath.hosts(address: "192.168.1.22", netmask: "255.255.255.252") == ["192.168.1.21"])
    }

    @Test func invalidInputIsEmpty() {
        #expect(SubnetMath.hosts(address: "nope", netmask: "255.255.255.0").isEmpty)
        #expect(SubnetMath.hosts(address: "10.0.0.1", netmask: "255.0.255.0").isEmpty)
        #expect(SubnetMath.hosts(address: "10.0.0.1", netmask: "255.255.255.255").isEmpty)
    }

    @Test func maxPrefixIsClamped() {
        #expect(SubnetMath.hosts(address: "10.0.0.5", netmask: "255.0.0.0", maxPrefix: 99) == ["10.0.0.6"])
        #expect(SubnetMath.hosts(address: "10.0.0.1", netmask: "255.255.255.0", maxPrefix: -5).count == 253)
    }
}
