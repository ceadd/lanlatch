import Testing
import Foundation
@testable import LanLatchCore

private func tempURL() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
        .appendingPathComponent("servers.json")
}

@Test func storeRoundTrip() throws {
    let url = tempURL()
    let a = Server(id: UUID(), displayName: "A", primary: ServerAddress(host: "nas"),
                   alternate: AlternateRoute(address: ServerAddress(host: "100.64.0.1", port: 1445),
                                             rule: .vpn(.tailscale), preferPrimaryIfReachable: false),
                   account: .user(name: "bob"), shares: [Share(name: "Docs", mountAtLaunch: true)],
                   homeWiFi: ["Home"], connectOnEthernet: false)
    let b = Server(id: UUID(), displayName: "B", primary: ServerAddress(host: "b.local"),
                   alternate: nil, account: .guest, shares: [])
    let store = ServerStore(fileURL: url)
    try store.save([a, b])
    #expect(try store.load() == [a, b])
}

@Test func olderRulesAreMigrated() throws {
    let id = UUID()
    func json(_ rule: String) -> Data {
        Data("""
        [{"id":"\(id.uuidString)","displayName":"N","primary":{"scheme":"smb","host":"nas"},
          "alternate":{"address":{"scheme":"smb","host":"100.64.0.1"},"rule":\(rule),"preferPrimaryIfReachable":true},
          "account":{"guest":{}},"shares":[]}]
        """.utf8)
    }
    let wifi = try JSONDecoder().decode([Server].self, from: json(#"{"notOnWiFi":{"ssids":["Home","Cabin"]}}"#))[0]
    #expect(wifi.homeWiFi == ["Home", "Cabin"])
    #expect(wifi.alternate?.rule == .primaryUnreachable)
    #expect(wifi.connectOnEthernet)
    let vpn = try JSONDecoder().decode([Server].self, from: json(#"{"vpnConnected":{}}"#))[0]
    #expect(vpn.alternate?.rule == .vpn(.tailscale))
    #expect(vpn.homeWiFi.isEmpty)
}

@Test func storeMissingFileIsEmpty() throws {
    #expect(try ServerStore(fileURL: tempURL()).load() == [])
}

@Test func corruptFileIsMovedAsideAsBad() throws {
    let url = tempURL()
    let store = ServerStore(fileURL: url)
    try store.save([])
    try Data("{not json".utf8).write(to: url)
    #expect(throws: (any Error).self) { try store.load() }
    let moved = try #require(try store.quarantineCorruptFile())
    #expect(moved.lastPathComponent == "servers.json.bad")
    #expect(!FileManager.default.fileExists(atPath: url.path))
    #expect(try Data(contentsOf: moved) == Data("{not json".utf8))

    // A second corrupt file doesn't overwrite the first .bad.
    try Data("[oops".utf8).write(to: url)
    let second = try #require(try store.quarantineCorruptFile())
    #expect(second.lastPathComponent.hasPrefix("servers.json.bad-"))
    #expect(try Data(contentsOf: moved) == Data("{not json".utf8))
}
