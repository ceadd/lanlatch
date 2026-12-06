import Darwin
import Foundation

public protocol HostResolving: Sendable {
    /// IP address strings for `host`; empty when it cannot be resolved.
    func resolve(_ host: String) async -> Set<String>
}

public struct SystemHostResolver: HostResolving {
    public init() {}

    public func resolve(_ host: String) async -> Set<String> {
        await HostResolver.resolve(host, timeout: .seconds(2))
    }
}

public enum HostResolver {
    private static let queue = DispatchQueue(label: "app.lanlatch.resolve", attributes: .concurrent)

    /// Runs getaddrinfo on a dispatch queue (off the cooperative pool) and gives up after `timeout`.
    /// Surrounding IPv6 brackets are stripped; scope suffixes are dropped from the results.
    public static func resolve(_ host: String, timeout: Duration) async -> Set<String> {
        var name = host
        if name.hasPrefix("["), name.hasSuffix("]"), name.count >= 2 { name = String(name.dropFirst().dropLast()) }
        guard !name.isEmpty else { return [] }
        let lookup = name
        return await withCheckedContinuation { (cont: CheckedContinuation<Set<String>, Never>) in
            let once = ResolveOnce(cont)
            queue.async { once.finish(lookupAddresses(lookup)) }
            let nanos = timeout.components.seconds * 1_000_000_000 + timeout.components.attoseconds / 1_000_000_000
            queue.asyncAfter(deadline: .now() + .nanoseconds(Int(max(0, nanos)))) { once.finish([]) }
        }
    }

    private static func lookupAddresses(_ name: String) -> Set<String> {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var head: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(name, nil, &hints, &head) == 0, let first = head else { return [] }
        defer { freeaddrinfo(head) }
        var out: Set<String> = []
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let info = cursor {
            defer { cursor = info.pointee.ai_next }
            guard let sa = info.pointee.ai_addr else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, info.pointee.ai_addrlen, &buffer, socklen_t(buffer.count), nil, 0,
                              NI_NUMERICHOST) == 0 else { continue }
            var ip = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if let pct = ip.firstIndex(of: "%") { ip = String(ip[..<pct]) }
            out.insert(ip)
        }
        return out
    }
}

private final class ResolveOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<Set<String>, Never>?
    init(_ c: CheckedContinuation<Set<String>, Never>) { cont = c }
    func finish(_ value: Set<String>) {
        let c = lock.withLock { () -> CheckedContinuation<Set<String>, Never>? in
            defer { cont = nil }
            return cont
        }
        c?.resume(returning: value)
    }
}
