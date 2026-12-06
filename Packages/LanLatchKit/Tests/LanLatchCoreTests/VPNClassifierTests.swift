import Testing
@testable import LanLatchCore

private func addr(_ name: String, _ family: InterfaceAddress.Family, _ address: String, up: Bool = true) -> InterfaceAddress {
    InterfaceAddress(name: name, family: family, address: address, netmask: nil, isUp: up)
}

@Test func tailscale() {
    #expect(VPNClassifier.isVPNConnected([addr("utun4", .ipv4, "100.100.1.2")]))
}

@Test func wireguard() {
    #expect(VPNClassifier.isVPNConnected([addr("utun6", .ipv4, "10.8.0.2")]))
}

@Test func ikev2() {
    #expect(VPNClassifier.isVPNConnected([addr("ipsec0", .ipv4, "192.168.200.4")]))
}

@Test func systemUtunLinkLocalOnly() {
    let addrs = (0...3).map { addr("utun\($0)", .ipv6, "fe80::1234:5678:9abc:def0") }
    #expect(!VPNClassifier.isVPNConnected(addrs))
}

@Test func tunnelIPv6Global() {
    #expect(VPNClassifier.isVPNConnected([addr("utun5", .ipv6, "fd7a:115c:a1e0::1")]))
}

@Test func downInterfaceIgnored() {
    #expect(!VPNClassifier.isVPNConnected([addr("utun4", .ipv4, "100.100.1.2", up: false)]))
}

@Test func ethernetNotVPN() {
    #expect(!VPNClassifier.isVPNConnected([addr("en0", .ipv4, "192.168.1.10")]))
}

@Test func selfAssignedIgnored() {
    #expect(!VPNClassifier.isVPNConnected([addr("utun7", .ipv4, "169.254.3.3")]))
}

@Test func tunnelPrefixes() {
    for n in ["utun4", "ipsec0", "ppp0", "wg0", "tun0", "tap1"] { #expect(VPNClassifier.isTunnel(n)) }
    for n in ["en0", "lo0", "bridge0"] { #expect(!VPNClassifier.isTunnel(n)) }
}
