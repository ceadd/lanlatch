import Testing
import Foundation
@testable import LanLatchCore

@Test func shareURLEncodesSpaces() {
    #expect(ServerAddress(host: "nas").shareURL("Projects Archives")?.absoluteString == "smb://nas/Projects%20Archives")
}

@Test func shareURLEncodesUnicodeAndAmpersand() {
    #expect(ServerAddress(host: "nas").shareURL("Música & Fotos")?.absoluteString == "smb://nas/M%C3%BAsica%20%26%20Fotos")
}

@Test func shareURLKeepsPort() {
    #expect(ServerAddress(host: "10.0.0.5", port: 1445).shareURL("a")?.absoluteString == "smb://10.0.0.5:1445/a")
}

@Test(arguments: ["My NAS._smb._tcp.local", "fd00::5", "fe80::1%en0"])
func shareURLIsNilForInvalidHost(_ host: String) {
    #expect(ServerAddress(host: host).shareURL("a") == nil)
    #expect(!ServerAddress(host: host).isValid)
}

@Test func validHostsAreValid() {
    #expect(ServerAddress(host: "nas.local").isValid)
    #expect(ServerAddress(host: "[fd00::5]", port: 1445).isValid)
    #expect(ServerAddress(host: "192.168.1.20").isValid)
}

@Test func displayStringFormats() {
    #expect(ServerAddress(host: "nas").displayString == "smb://nas")
    #expect(ServerAddress(host: "nas", port: 1445).displayString == "smb://nas:1445")
}

@Test func addressForRoute() {
    let p = ServerAddress(host: "nas")
    var s = Server(id: UUID(), displayName: "N", primary: p, alternate: nil, account: .guest, shares: [])
    #expect(s.address(for: .primary) == p)
    #expect(s.address(for: .alternate) == nil)
    #expect(s.address(for: .none) == nil)
    let alt = ServerAddress(host: "100.64.0.1")
    s.alternate = AlternateRoute(address: alt, rule: .vpn(.tailscale))
    #expect(s.address(for: .alternate) == alt)
    #expect(s.address(for: .none) == nil)
}
