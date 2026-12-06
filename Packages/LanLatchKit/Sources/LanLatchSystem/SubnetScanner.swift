import Darwin
import Foundation
import LanLatchCore

/// Probes every host of each non-tunnel IPv4 subnet (capped at /22) on the SMB port.
public struct SubnetScanner: Sendable {
    public static let maxConcurrency = 32
    public static let probeTimeout: Duration = .milliseconds(400)

    private let probe: any Probing
    private let reverseDNS: @Sendable (String) -> String?
    private let netbiosName: @Sendable (String) -> String?

    /// `netbiosName` gives the machine name Finder shows (e.g. `MYNAS`); `reverseDNS` the hostname.
    public init(probe: any Probing,
                reverseDNS: @escaping @Sendable (String) -> String? = SubnetScanner.systemReverseDNS,
                netbiosName: @escaping @Sendable (String) -> String? = { NetBIOSName.lookup($0) }) {
        self.probe = probe
        self.reverseDNS = reverseDNS
        self.netbiosName = netbiosName
    }

    /// Emits a server event per reachable host and a single monotonic overall progress fraction in 0...1.
    /// The stream finishes when the scan completes or the consumer stops iterating.
    public func scan(interfaces: [InterfaceAddress]) -> AsyncStream<DiscoveryEvent> {
        let plans = Self.plans(for: interfaces)
        let probe = self.probe
        let reverseDNS = self.reverseDNS
        let netbiosName = self.netbiosName
        return AsyncStream { continuation in
            let task = Task {
                await Self.run(plans: plans, probe: probe, reverseDNS: reverseDNS, netbiosName: netbiosName,
                               continuation: continuation)
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private struct Plan { var hosts: [String] }

    private static func plans(for interfaces: [InterfaceAddress]) -> [Plan] {
        var seen = Set<String>()
        var plans: [Plan] = []
        for i in interfaces {
            guard i.family == .ipv4, i.isUp, !VPNClassifier.isTunnel(i.name),
                  !i.address.hasPrefix("127."), !i.address.hasPrefix("169.254."),
                  let mask = i.netmask else { continue }
            let hosts = SubnetMath.hosts(address: i.address, netmask: mask).filter { seen.insert($0).inserted }
            if !hosts.isEmpty { plans.append(Plan(hosts: hosts)) }
        }
        return plans
    }

    private static func run(plans: [Plan], probe: any Probing, reverseDNS: @escaping @Sendable (String) -> String?,
                            netbiosName: @escaping @Sendable (String) -> String?,
                            continuation: AsyncStream<DiscoveryEvent>.Continuation) async {
        let work: [(plan: Int, ip: String)] = plans.enumerated().flatMap { p in p.element.hosts.map { (p.offset, $0) } }
        var done = 0
        await withTaskGroup(of: (Int, DiscoveredServer?).self) { group in
            var next = 0
            func launch() {
                guard next < work.count else { return }
                let item = work[next]
                next += 1
                group.addTask {
                    guard !Task.isCancelled else { return (item.plan, nil) }
                    let ok = await probe.isReachable(ServerAddress(host: item.ip, port: 445), timeout: probeTimeout)
                    guard ok, !Task.isCancelled else { return (item.plan, nil) }
                    async let dnsName = lookup(item.ip, reverseDNS)
                    async let machine = lookup(item.ip, netbiosName)
                    let (host, netbios) = await (dnsName, machine)
                    return (item.plan, DiscoveredServer(name: netbios?.lowercased(), ipv4: item.ip,
                                                        host: host ?? item.ip, port: 445, sources: [.scan]))
                }
            }
            for _ in 0..<min(maxConcurrency, work.count) { launch() }
            while let (_, server) = await group.next() {
                if Task.isCancelled { group.cancelAll(); continue }
                done += 1
                if let server { continuation.yield(DiscoveryEvent(server: server)) }
                continuation.yield(DiscoveryEvent(progress: (.scan, Double(done) / Double(work.count))))
                launch()
            }
        }
    }

    /// Runs the blocking reverse lookup on a global queue, not the cooperative pool.
    static func lookup(_ ip: String, _ resolver: @escaping @Sendable (String) -> String?) async -> String? {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async { cont.resume(returning: resolver(ip)) }
        }
    }

    /// Reverse DNS via getnameinfo; nil when there is no name.
    public static let systemReverseDNS: @Sendable (String) -> String? = { ip in
        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        guard inet_pton(AF_INET, ip, &sin.sin_addr) == 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let rc = withUnsafePointer(to: &sin) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getnameinfo($0, socklen_t(MemoryLayout<sockaddr_in>.size), &buffer, socklen_t(buffer.count), nil, 0, NI_NAMEREQD)
            }
        }
        guard rc == 0 else { return nil }
        let name = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return name.isEmpty ? nil : name
    }
}
