import Foundation
import Testing
import LanLatchCore
@testable import LanLatchSystem

private actor Tracker {
    var inFlight = 0
    var peak = 0
    func enter() { inFlight += 1; peak = max(peak, inFlight) }
    func leave() { inFlight -= 1 }
}

private struct FakeProbe: Probing {
    let reachable: Set<String>
    let tracker: Tracker
    let delay: Duration
    func isReachable(_ a: ServerAddress, timeout: Duration) async -> Bool {
        await tracker.enter()
        do { try await Task.sleep(for: delay) } catch { await tracker.leave(); return false }
        await tracker.leave()
        return reachable.contains(a.host)
    }
}

struct SubnetScannerTests {
    private let en0 = InterfaceAddress(name: "en0", family: .ipv4, address: "10.0.0.1", netmask: "255.255.255.0", isUp: true)

    @Test func findsReachableHostsWithNamesAndProgress() async {
        let probe = FakeProbe(reachable: ["10.0.0.5", "10.0.0.9"], tracker: Tracker(), delay: .milliseconds(1))
        let scanner = SubnetScanner(probe: probe, reverseDNS: { $0 == "10.0.0.5" ? "nas.lan" : nil }, netbiosName: { _ in nil })
        var servers: [DiscoveredServer] = []
        var fractions: [Double] = []
        for await e in scanner.scan(interfaces: [en0]) {
            if let s = e.server { servers.append(s) }
            if let p = e.progress { #expect(p.source == .scan); fractions.append(p.fraction) }
        }
        #expect(Set(servers.map(\.ipv4)) == ["10.0.0.5", "10.0.0.9"])
        #expect(servers.first { $0.ipv4 == "10.0.0.5" }?.host == "nas.lan")
        #expect(servers.first { $0.ipv4 == "10.0.0.9" }?.host == "10.0.0.9")
        #expect(servers.allSatisfy { $0.sources == [.scan] })
        #expect(fractions.count == 253)
        #expect(fractions.allSatisfy { (0...1).contains($0) })
        #expect(fractions.last == 1.0)
        #expect(zip(fractions, fractions.dropFirst()).allSatisfy { $0 <= $1 })
    }

    @Test func progressIsOneMonotonicFractionAcrossInterfaces() async {
        let probe = FakeProbe(reachable: [], tracker: Tracker(), delay: .milliseconds(1))
        let ifaces = [en0, InterfaceAddress(name: "en1", family: .ipv4, address: "192.168.9.1", netmask: "255.255.255.0", isUp: true)]
        var fractions: [Double] = []
        for await e in SubnetScanner(probe: probe, netbiosName: { _ in nil }).scan(interfaces: ifaces) { if let p = e.progress { fractions.append(p.fraction) } }
        #expect(fractions.count == 506)
        #expect(zip(fractions, fractions.dropFirst()).allSatisfy { $0 <= $1 })
        #expect(fractions.last == 1.0)
    }

    @Test func skipsTunnelLoopbackDownAndMasklessInterfaces() async {
        let tracker = Tracker()
        let scanner = SubnetScanner(probe: FakeProbe(reachable: [], tracker: tracker, delay: .milliseconds(1)), netbiosName: { _ in nil })
        let ifaces = [
            InterfaceAddress(name: "utun3", family: .ipv4, address: "10.8.0.2", netmask: "255.255.255.0", isUp: true),
            InterfaceAddress(name: "lo0", family: .ipv4, address: "127.0.0.1", netmask: "255.0.0.0", isUp: true),
            InterfaceAddress(name: "en1", family: .ipv4, address: "192.168.5.2", netmask: "255.255.255.0", isUp: false),
            InterfaceAddress(name: "en2", family: .ipv4, address: "192.168.6.2", netmask: nil, isUp: true),
        ]
        var count = 0
        for await _ in scanner.scan(interfaces: ifaces) { count += 1 }
        #expect(count == 0)
        #expect(await tracker.peak == 0)
    }

    @Test func concurrencyCappedAt32() async {
        let tracker = Tracker()
        let big = InterfaceAddress(name: "en0", family: .ipv4, address: "10.0.0.1", netmask: "255.255.252.0", isUp: true)
        let scanner = SubnetScanner(probe: FakeProbe(reachable: [], tracker: tracker, delay: .milliseconds(5)), netbiosName: { _ in nil })
        for await _ in scanner.scan(interfaces: [big]) {}
        let peak = await tracker.peak
        #expect(peak <= SubnetScanner.maxConcurrency)
        #expect(SubnetScanner.maxConcurrency == 32)
        #expect(peak > 1)
    }

    @Test func cancellationStopsProbes() async throws {
        let tracker = Tracker()
        let big = InterfaceAddress(name: "en0", family: .ipv4, address: "10.0.0.1", netmask: "255.255.252.0", isUp: true)
        let scanner = SubnetScanner(probe: FakeProbe(reachable: [], tracker: tracker, delay: .seconds(30)), netbiosName: { _ in nil })
        let consumer = Task { for await _ in scanner.scan(interfaces: [big]) {} }
        while await tracker.inFlight == 0 { try await Task.sleep(for: .milliseconds(5)) }
        consumer.cancel()
        _ = await consumer.value
        for _ in 0..<200 where await tracker.inFlight != 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await tracker.inFlight == 0)
    }

    @Test(.disabled("manual")) func realScanOnHomeNetwork() async {
        let scanner = SubnetScanner(probe: ReachabilityProbe())
        for await e in scanner.scan(interfaces: InterfaceReader.current()) {
            if let s = e.server { print("scan:", s) }
        }
    }
}

struct NetBIOSScanTests {
    @Test func scanNamesHostsByNetBIOSLikeFinder() async {
        let en0 = InterfaceAddress(name: "en0", family: .ipv4, address: "10.0.0.1", netmask: "255.255.255.0", isUp: true)
        let probe = FakeProbe(reachable: ["10.0.0.5", "10.0.0.9"], tracker: Tracker(), delay: .milliseconds(1))
        let scanner = SubnetScanner(probe: probe,
                                    reverseDNS: { $0 == "10.0.0.5" ? "mynas.home.arpa" : nil },
                                    netbiosName: { $0 == "10.0.0.5" ? "MYNAS" : nil })
        var servers: [DiscoveredServer] = []
        for await e in scanner.scan(interfaces: [en0]) { if let s = e.server { servers.append(s) } }
        let nas = servers.first { $0.ipv4 == "10.0.0.5" }
        #expect(nas?.name == "mynas")
        #expect(nas?.host == "mynas.home.arpa")
        #expect(nas?.notVisibleInFinder == false)
        #expect(servers.first { $0.ipv4 == "10.0.0.9" }?.notVisibleInFinder == true)
    }
}

struct NetBIOSNameTests {
    /// A node-status response listing a group name, then the workstation and file-server names.
    private func response(id: UInt16, names: [(String, UInt8, Bool)]) -> [UInt8] {
        var r: [UInt8] = [UInt8(id >> 8), UInt8(id & 0xff), 0x84, 0x00, 0, 0, 0, 1, 0, 0, 0, 0]
        r += [0x20] + [UInt8](repeating: 0x43, count: 32) + [0x00]
        r += [0x00, 0x21, 0x00, 0x01, 0, 0, 0, 0]
        let rdata = 1 + names.count * 18 + 6
        r += [UInt8(rdata >> 8), UInt8(rdata & 0xff), UInt8(names.count)]
        for (name, suffix, group) in names {
            r += Array(name.padding(toLength: 15, withPad: " ", startingAt: 0).utf8) + [suffix, group ? 0x84 : 0x04, 0x00]
        }
        return r + [UInt8](repeating: 0, count: 6)
    }

    @Test func requestIsWildcardNodeStatusQuery() {
        let q = NetBIOSName.nodeStatusRequest(transactionID: 0x1234)
        #expect(q.count == 50)
        #expect(Array(q[0...1]) == [0x12, 0x34])
        #expect(q[12] == 0x20)
        #expect(Array(q[13...14]) == [0x43, 0x4B])   // '*' = 0x2A → "CK"
        #expect(Array(q[46...49]) == [0x00, 0x21, 0x00, 0x01])
    }

    @Test func picksUniqueFileServerName() {
        let r = response(id: 7, names: [("WORKGROUP", 0x00, true), ("MYNAS", 0x00, false), ("MYNAS", 0x20, false)])
        #expect(NetBIOSName.parseNodeStatus(r, transactionID: 7) == "MYNAS")
    }

    @Test func rejectsWrongTransactionOrShortPacket() {
        let r = response(id: 7, names: [("NAS", 0x20, false)])
        #expect(NetBIOSName.parseNodeStatus(r, transactionID: 8) == nil)
        #expect(NetBIOSName.parseNodeStatus(Array(r.prefix(40)), transactionID: 7) == nil)
    }

    @Test func groupOnlyResponseHasNoName() {
        let r = response(id: 3, names: [("WORKGROUP", 0x00, true)])
        #expect(NetBIOSName.parseNodeStatus(r, transactionID: 3) == nil)
    }
}

struct RecentServersReaderTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("recent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func collect(_ dir: URL, knownHosts: [String] = []) async -> [DiscoveredServer] {
        var out: [DiscoveredServer] = []
        for await e in RecentServersReader(directory: dir, knownHosts: { knownHosts }).servers() {
            if let s = e.server { out.append(s) }
        }
        return out
    }

    @Test func keychainAndMountedHostsAreFoundWhenFinderListIsUnreadable() async {
        let missing = URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)")
        let found = await collect(missing, knownHosts: ["mynas.local", "10.0.0.5", "mynas.local", "bad_host!"])
        #expect(found.map(\.host) == ["mynas.local", "10.0.0.5"])
        #expect(found.allSatisfy { $0.sources == [.recent] })
    }

    @Test func garbageFileYieldsEmptyStream() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data((0..<512).map { UInt8($0 % 251) }).write(to: dir.appendingPathComponent("com.apple.LSSharedFileList.RecentServers.sfl3"))
        try Data("bplist00junk".utf8).write(to: dir.appendingPathComponent("com.apple.LSSharedFileList.FavoriteServers.sfl2"))
        #expect(await collect(dir).isEmpty)
    }

    @Test func missingDirectoryYieldsEmptyStream() async {
        #expect(await collect(URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)")).isEmpty)
    }

    @Test func readsSMBURLsOnly() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let urls: [URL] = [URL(string: "smb://nas.local/share")!, URL(string: "afp://other.local/x")!, URL(string: "smb://10.0.0.7:4455/a")!]
        let data = try NSKeyedArchiver.archivedData(withRootObject: urls, requiringSecureCoding: false)
        try data.write(to: dir.appendingPathComponent("com.apple.LSSharedFileList.RecentServers.sfl3"))
        let servers = await collect(dir)
        #expect(servers.map(\.host) == ["nas.local", "10.0.0.7"])
        #expect(servers.last?.port == 4455)
        #expect(servers.allSatisfy { $0.sources == [.recent] })
    }

    @Test func bonjourServiceNameBecomesNameHintAndLocalHost() throws {
        let server = try #require(RecentServersReader.server(from: URL(string: "smb://My%20NAS._smb._tcp.local/Share")!))
        #expect(server.name == "My NAS")
        #expect(server.host == "My-NAS.local")
        #expect(server.sources == [.recent])
        #expect(server.host.isEmpty == false && ServerAddress(host: server.host).isValid)
    }

    @Test func bonjourServiceNameThatIsNoHostnameIsDropped() {
        #expect(RecentServersReader.server(from: URL(string: "smb://Alex%27s%20NAS._smb._tcp.local/")!) == nil)
    }

    @Test func rawIPv6IsBracketed() throws {
        let server = try #require(RecentServersReader.server(from: URL(string: "smb://[fd00::5]/Share")!))
        #expect(server.host == "[fd00::5]")
        #expect(ServerAddress(host: server.host).shareURL("Share") != nil)
    }

    @Test func ipv6ScopeIDIsDropped() throws {
        let server = try #require(RecentServersReader.server(from: URL(string: "smb://[fe80::1%25en0]/Share")!))
        #expect(server.host == "[fe80::1]")
    }

    @Test func unparseableHostIsDropped() {
        #expect(RecentServersReader.server(from: URL(string: "smb://bad_host!/x")!) == nil)
    }
}

struct BonjourBrowserTests {
    @Test func hostIsReverseDNSNameElseIPv4() {
        let named = BonjourBrowser.makeServer(service: "My NAS", ip: "10.0.0.5", port: 445, model: "Xserve", dnsName: "nas.local")
        #expect(named.host == "nas.local")
        #expect(named.name == "My NAS")
        #expect(named.id == "10.0.0.5")
        #expect(named.model == "Xserve")
        let bare = BonjourBrowser.makeServer(service: "My NAS", ip: "10.0.0.5", port: 445, model: nil, dnsName: nil)
        #expect(bare.host == "10.0.0.5")
    }

    @Test func reverseDNSLookupRunsOffPoolAndReturnsResolverResult() async {
        let name = await SubnetScanner.lookup("10.0.0.5") { $0 == "10.0.0.5" ? "nas.local" : nil }
        #expect(name == "nas.local")
    }

    @Test(.disabled("manual")) func realBrowse() async {
        for await e in BonjourBrowser(duration: .seconds(8)).browse() {
            if let s = e.server { print("bonjour:", s) }
        }
    }
}
