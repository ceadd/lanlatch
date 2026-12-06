import Foundation
import Network
import LanLatchCore

/// Browses `_smb._tcp` (resolving each service to an IPv4) and `_device-info._tcp` (TXT `model=`).
public struct BonjourBrowser: Sendable {
    private let duration: Duration
    private let reverseDNS: @Sendable (String) -> String?

    /// `duration` bounds the browse; the stream finishes afterwards (or when the consumer stops).
    /// `reverseDNS` maps the resolved IPv4 to a hostname (getnameinfo resolves .local names via mDNS).
    public init(duration: Duration = .seconds(10),
                reverseDNS: @escaping @Sendable (String) -> String? = SubnetScanner.systemReverseDNS) {
        self.duration = duration
        self.reverseDNS = reverseDNS
    }

    public func browse() -> AsyncStream<DiscoveryEvent> {
        let duration = self.duration
        let reverseDNS = self.reverseDNS
        return AsyncStream { continuation in
            let session = Session(continuation: continuation, reverseDNS: reverseDNS)
            session.start()
            let timer = Task {
                try? await Task.sleep(for: duration)
                session.stop()
            }
            continuation.onTermination = { _ in
                timer.cancel()
                session.stop()
            }
        }
    }

    /// A service name is not a hostname: host is the reverse-DNS name of the resolved IPv4, else the IPv4.
    static func makeServer(service: String, ip: String, port: Int?, model: String?, dnsName: String?) -> DiscoveredServer {
        DiscoveredServer(name: service, ipv4: ip, host: dnsName ?? ip, port: port, sources: [.bonjour], model: model)
    }
}

private final class Session: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.lanlatch.bonjour")
    private let continuation: AsyncStream<DiscoveryEvent>.Continuation
    private var browsers: [NWBrowser] = []
    private var connections: [String: NWConnection] = [:]   // by service name, guarded by queue
    private var resolved: [String: DiscoveredServer] = [:]
    private var models: [String: String] = [:]
    private var succeeded: Set<String> = []
    private var stopped = false
    private let reverseDNS: @Sendable (String) -> String?

    init(continuation: AsyncStream<DiscoveryEvent>.Continuation, reverseDNS: @escaping @Sendable (String) -> String?) {
        self.continuation = continuation
        self.reverseDNS = reverseDNS
    }

    func start() {
        queue.async { [self] in
            let smb = NWBrowser(for: .bonjour(type: "_smb._tcp", domain: nil), using: .tcp)
            smb.browseResultsChangedHandler = { [weak self] results, _ in
                guard let self else { return }
                self.queue.async { self.handleSMB(results) }
            }
            let info = NWBrowser(for: .bonjourWithTXTRecord(type: "_device-info._tcp", domain: nil), using: .tcp)
            info.browseResultsChangedHandler = { [weak self] results, _ in
                guard let self else { return }
                self.queue.async { self.handleInfo(results) }
            }
            browsers = [smb, info]
            browsers.forEach { $0.start(queue: queue) }
        }
    }

    func stop() {
        queue.async { [self] in
            guard !stopped else { return }
            stopped = true
            browsers.forEach { $0.cancel() }
            browsers = []
            connections.values.forEach { $0.cancel() }
            connections = [:]
            continuation.finish()
        }
    }

    private func handleSMB(_ results: Set<NWBrowser.Result>) {
        guard !stopped else { return }
        for result in results {
            guard case let .service(name, _, _, _) = result.endpoint, connections[name] == nil, !succeeded.contains(name) else { continue }
            let params = NWParameters.tcp
            if let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options { ip.version = .v4 }
            let connection = NWConnection(to: result.endpoint, using: params)
            connections[name] = connection
            connection.stateUpdateHandler = { [weak self, weak connection] state in
                guard let self, let connection else { return }
                self.queue.async { self.handleState(state, name: name, connection: connection) }
            }
            connection.start(queue: queue)
        }
    }

    private func handleState(_ state: NWConnection.State, name: String, connection: NWConnection) {
        switch state {
        case .ready:
            if case let .hostPort(host, port)? = connection.currentPath?.remoteEndpoint, case let .ipv4(addr) = host {
                let ip = addr.rawValue.map(String.init).joined(separator: ".")
                let portNumber = Int(port.rawValue)
                succeeded.insert(name)
                let resolver = reverseDNS
                Task { [self] in
                    let dnsName = await SubnetScanner.lookup(ip, resolver)
                    queue.async { self.publish(service: name, ip: ip, port: portNumber, dnsName: dnsName) }
                }
            }
            connection.cancel()
        case .waiting, .failed:
            connection.cancel()
            drop(name, connection)
        case .cancelled:
            drop(name, connection)
        default:
            break
        }
    }

    /// Removes the entry so a later browse update can retry the service.
    private func drop(_ name: String, _ connection: NWConnection) {
        if connections[name] === connection { connections[name] = nil }
    }

    private func publish(service: String, ip: String, port: Int, dnsName: String?) {
        guard !stopped else { return }
        let server = BonjourBrowser.makeServer(service: service, ip: ip, port: port, model: models[service], dnsName: dnsName)
        resolved[service] = server
        continuation.yield(DiscoveryEvent(server: server))
    }

    private func handleInfo(_ results: Set<NWBrowser.Result>) {
        guard !stopped else { return }
        for result in results {
            guard case let .service(name, _, _, _) = result.endpoint,
                  case let .bonjour(txt) = result.metadata,
                  let model = txt["model"], !model.isEmpty else { continue }
            models[name] = model
            if var server = resolved[name], server.model != model {
                server.model = model
                resolved[name] = server
                continuation.yield(DiscoveryEvent(server: server))
            }
        }
    }
}
