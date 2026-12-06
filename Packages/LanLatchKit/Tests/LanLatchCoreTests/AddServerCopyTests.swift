import Testing
@testable import LanLatchCore

struct AddServerCopyTests {
    @Test func parseErrorCopy() {
        #expect(AddServerCopy.message(for: .empty) == "Type a name or address")
        #expect(AddServerCopy.message(for: .unsupportedScheme("afp")) == "LanLatch connects to SMB servers (smb://)")
        #expect(AddServerCopy.message(for: .invalidHost) == "That doesn't look like a server name or IP")
        #expect(AddServerCopy.message(for: .invalidPort) == "The port must be a number from 1 to 65535")
        #expect(AddServerCopy.unreachable == "Nothing answered at that address on port 445")
    }

    @Test func buttonTitlePluralises() {
        #expect(AddServerCopy.addButtonTitle(shareCount: 0) == "Add server · mount 0 shares")
        #expect(AddServerCopy.addButtonTitle(shareCount: 1) == "Add server · mount 1 share")
        #expect(AddServerCopy.addButtonTitle(shareCount: 3) == "Add server · mount 3 shares")
    }

    @Test func notVisibleInFinderOnlyWhenScanIsTheOnlySource() {
        func s(_ src: Set<DiscoverySource>) -> DiscoveredServer { DiscoveredServer(host: "10.0.0.5", sources: src) }
        #expect(s([.scan]).notVisibleInFinder)
        #expect(!s([.scan, .bonjour]).notVisibleInFinder)
        #expect(!s([.recent]).notVisibleInFinder)
        #expect(!s([.manual]).notVisibleInFinder)
    }

    @Test func preferredHostPrefersNameThenIPv4() {
        #expect(DiscoveredServer(name: "nas", ipv4: "10.0.0.2", host: "nas.local", sources: [.bonjour]).preferredHost == "nas.local")
        #expect(DiscoveredServer(ipv4: "10.0.0.2", host: "fileserver", sources: [.scan]).preferredHost == "fileserver")
        #expect(DiscoveredServer(ipv4: "10.0.0.2", host: "10.0.0.2", sources: [.scan]).preferredHost == "10.0.0.2")
        #expect(DiscoveredServer(host: "10.0.0.9", sources: [.recent]).preferredHost == "10.0.0.9")
    }

    @Test func sourceLabels() {
        #expect(AddServerCopy.foundBy([.bonjour, .scan]) == "Bonjour, network scan")
        #expect(AddServerCopy.foundBy([.recent]) == "used before")
        #expect(AddServerCopy.foundBy([.manual]) == "typed address")
    }

    @Test func duplicateMatchesByNameOrByIPv4() {
        func server(_ host: String) -> Server {
            Server(id: .init(), displayName: "n", primary: ServerAddress(host: host), alternate: nil, account: .guest, shares: [])
        }
        let found = DiscoveredServer(name: "nas", ipv4: "10.0.0.2", host: "nas.local", sources: [.bonjour])
        #expect(found.isSameServer(as: server("NAS")))
        #expect(found.isSameServer(as: server("10.0.0.2")))
        #expect(!found.isSameServer(as: server("10.0.0.3")))
        #expect(!found.isSameServer(as: server("other.local")))
    }
}
