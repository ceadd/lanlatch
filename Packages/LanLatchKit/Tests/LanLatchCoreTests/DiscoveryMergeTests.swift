import Testing
@testable import LanLatchCore

struct DiscoveryMergeTests {
    @Test func sameIPMergesSourcesAndPrefersName() {
        let bonjour = DiscoveredServer(name: "home-nas", ipv4: "192.168.1.20", host: "home-nas.local", sources: [.bonjour])
        let scan = DiscoveredServer(name: nil, ipv4: "192.168.1.20", host: "192.168.1.20", sources: [.scan])
        let merged = DiscoveryMerge.merge(DiscoveryMerge.merge([], bonjour), scan)
        #expect(merged.count == 1)
        #expect(merged[0].sources == [.bonjour, .scan])
        #expect(merged[0].name == "home-nas")
    }

    @Test func nameAndModelFilledFromLaterEvent() {
        let scan = DiscoveredServer(ipv4: "10.0.0.2", host: "10.0.0.2", sources: [.scan])
        let bonjour = DiscoveredServer(name: "nas", ipv4: "10.0.0.2", host: "nas.local", sources: [.bonjour], model: "Xserve")
        let merged = DiscoveryMerge.merge([scan], bonjour)
        #expect(merged.count == 1)
        #expect(merged[0].name == "nas")
        #expect(merged[0].model == "Xserve")
    }

    @Test func differentIPsKeepOrder() {
        let a = DiscoveredServer(ipv4: "10.0.0.2", host: "10.0.0.2", sources: [.scan])
        let b = DiscoveredServer(ipv4: "10.0.0.1", host: "10.0.0.1", sources: [.scan])
        let merged = DiscoveryMerge.merge(DiscoveryMerge.merge([], a), b)
        #expect(merged.map(\.id) == ["10.0.0.2", "10.0.0.1"])
    }

    @Test func idFallsBackToNormalizedHost() {
        let s = DiscoveredServer(host: "Nas.Local", sources: [.recent])
        #expect(s.id == "nas")
    }

    @Test func nameReplacesIPLiteralHostButNotViceVersa() {
        let scan = DiscoveredServer(ipv4: "10.0.0.2", host: "10.0.0.2", sources: [.scan])
        let named = DiscoveredServer(name: "nas", ipv4: "10.0.0.2", host: "nas.local", sources: [.bonjour])
        #expect(DiscoveryMerge.merge([scan], named)[0].host == "nas.local")
        #expect(DiscoveryMerge.merge([named], scan)[0].host == "nas.local")
    }

    @Test func savedServerMergesWithLiveScanByMachineName() {
        let saved = DiscoveredServer(host: "MyNAS", sources: [.recent])
        let live = DiscoveredServer(name: "mynas", ipv4: "10.0.0.5", host: "mynas.home.arpa", port: 445, sources: [.scan])
        let merged = DiscoveryMerge.merge([saved], live)
        #expect(merged.count == 1)
        #expect(merged[0].sources == [.recent, .scan])
        #expect(merged[0].isLive)
        #expect(merged[0].host == "mynas.home.arpa")
        #expect(merged[0].ipv4 == "10.0.0.5")
        // Same result whichever arrives first.
        let reversed = DiscoveryMerge.merge([live], saved)
        #expect(reversed.count == 1 && reversed[0].host == "mynas.home.arpa")
    }

    @Test func savedIPOnlyServerStaysSeparateFromNamedLiveServer() {
        let tailscale = DiscoveredServer(host: "100.64.0.9", sources: [.recent])
        let live = DiscoveredServer(name: "mynas", ipv4: "10.0.0.5", host: "mynas.home.arpa", sources: [.scan])
        let merged = DiscoveryMerge.merge([tailscale], live)
        #expect(merged.count == 2)
        #expect(merged.filter(\.isLive).map(\.ipv4) == ["10.0.0.5"])
    }

    @Test func differentIPv4sNeverMergeEvenWithSameName() {
        let a = DiscoveredServer(name: "nas", ipv4: "10.0.0.5", host: "nas.local", sources: [.scan])
        let b = DiscoveredServer(name: "nas", ipv4: "10.0.0.6", host: "nas.local", sources: [.scan])
        #expect(DiscoveryMerge.merge([a], b).count == 2)
    }

    @Test func bonjourNameWithSpacesMatchesHyphenatedHost() {
        let saved = DiscoveredServer(host: "my-nas.local", sources: [.recent])
        let bonjour = DiscoveredServer(name: "My NAS", ipv4: "10.0.0.7", host: "10.0.0.7", sources: [.bonjour])
        #expect(DiscoveryMerge.merge([saved], bonjour).count == 1)
    }

    @Test func trackingReportsARowsNewID() {
        let saved = DiscoveredServer(host: "MyNAS", sources: [.recent])
        let live = DiscoveredServer(name: "mynas", ipv4: "10.0.0.5", host: "mynas.home.arpa", sources: [.scan])
        let merged = DiscoveryMerge.mergeTracking([saved], live)
        #expect(merged.id == "10.0.0.5")
        #expect(merged.replaced == ["mynas"])
    }

    @Test func trackingFindsATypedNameInItsExistingRow() {
        let live = DiscoveredServer(name: "mynas", ipv4: "10.0.0.5", host: "mynas.local", sources: [.scan])
        let typed = DiscoveredServer(host: "mynas.local", sources: [.manual])
        let merged = DiscoveryMerge.mergeTracking([live], typed)
        #expect(merged.servers.count == 1)
        #expect(merged.id == "10.0.0.5")
        #expect(merged.replaced.isEmpty)
    }

    @Test func aRowThatGainsAnotherRowsAddressBecomesOneRow() {
        let saved = DiscoveredServer(host: "mynas", sources: [.recent])
        let nameless = DiscoveredServer(ipv4: "10.0.0.5", host: "10.0.0.5", sources: [.scan])
        let bonjour = DiscoveredServer(name: "MyNAS", ipv4: "10.0.0.5", host: "mynas.local", sources: [.bonjour])
        let merged = DiscoveryMerge.mergeTracking([saved, nameless], bonjour)
        #expect(merged.servers.map(\.id) == ["10.0.0.5"])
        #expect(merged.servers.first?.sources == [.recent, .scan, .bonjour])
        #expect(merged.servers.first?.host == "mynas.local")
        #expect(merged.replaced == ["mynas"])
    }
}
