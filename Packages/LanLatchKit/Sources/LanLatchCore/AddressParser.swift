import Foundation

public enum AddressParseError: Error, Equatable, Sendable {
    case empty
    case unsupportedScheme(String)
    case invalidHost
    case invalidPort
}

public enum AddressParser {
    /// Parses what a user types for a server: `nas`, `nas:1445`, `smb://user@nas/Share`, `[::1]`.
    /// Every host returned is one `ServerAddress.shareURL` can safely build a URL from.
    public static func parse(_ input: String) -> Result<(address: ServerAddress, share: String?), AddressParseError> {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .failure(.empty) }

        var rest = Substring(trimmed)
        if let range = rest.range(of: "://") {
            let scheme = rest[..<range.lowerBound].lowercased()
            guard scheme == "smb" else { return .failure(.unsupportedScheme(scheme)) }
            rest = rest[range.upperBound...]
        }

        let authority: Substring
        let path: Substring
        if let slash = rest.firstIndex(of: "/") {
            authority = rest[..<slash]
            path = rest[rest.index(after: slash)...]
        } else {
            authority = rest
            path = ""
        }

        // Drop any user info; credentials belong in the Keychain.
        let hostPort = authority.split(separator: "@", omittingEmptySubsequences: false).last ?? ""

        let hostPart: Substring
        let host: String
        var portPart: Substring?
        if hostPort.hasPrefix("[") {
            guard let close = hostPort.firstIndex(of: "]") else { return .failure(.invalidHost) }
            hostPart = hostPort[hostPort.index(after: hostPort.startIndex)..<close]
            let after = hostPort[hostPort.index(after: close)...]
            if !after.isEmpty {
                guard after.hasPrefix(":") else { return .failure(.invalidHost) }
                portPart = after.dropFirst()
            }
            guard isIPv6(String(hostPart)) else { return .failure(.invalidHost) }
            // URLComponents only accepts IPv6 literals in brackets, so keep them.
            host = "[\(hostPart)]"
        } else {
            if let colon = hostPort.firstIndex(of: ":") {
                hostPart = hostPort[..<colon]
                portPart = hostPort[hostPort.index(after: colon)...]
            } else {
                hostPart = hostPort
            }
            guard isHostname(String(hostPart)) else { return .failure(.invalidHost) }
            host = String(hostPart)
        }

        var port: Int?
        if let portPart {
            guard !portPart.isEmpty, portPart.allSatisfy(\.isASCII), portPart.allSatisfy(\.isNumber),
                  let value = Int(portPart), (1...65535).contains(value) else { return .failure(.invalidPort) }
            port = value
        }

        let firstSegment = path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        let share = firstSegment.isEmpty ? nil : (String(firstSegment).removingPercentEncoding ?? String(firstSegment))

        let address = ServerAddress(host: host, port: port)
        return .success((address: address, share: share))
    }

    private static func isHostname(_ host: String) -> Bool {
        !host.isEmpty && host.range(of: "^[A-Za-z0-9.-]+$", options: .regularExpression) != nil
    }

    private static func isIPv6(_ host: String) -> Bool {
        var addr = in6_addr()
        return host.withCString { inet_pton(AF_INET6, $0, &addr) } == 1
    }
}
