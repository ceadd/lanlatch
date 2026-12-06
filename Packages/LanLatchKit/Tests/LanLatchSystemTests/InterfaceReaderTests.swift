import Darwin
import Foundation
import Testing
import LanLatchCore
@testable import LanLatchSystem

struct InterfaceReaderTests {
    @Test func returnsAddresses() { #expect(!InterfaceReader.current().isEmpty) }

    @Test func truncatedNetmaskSockaddrDecodes() {
        // sa_len 7 covers family/port plus three address bytes; the fourth is implicitly zero.
        var sin = sockaddr_in()
        sin.sin_len = 7
        sin.sin_family = sa_family_t(AF_INET)
        withUnsafeMutableBytes(of: &sin.sin_addr) { $0[0] = 255; $0[1] = 255; $0[2] = 255; $0[3] = 99 }
        let mask = withUnsafePointer(to: &sin) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { InterfaceReader.ipv4Netmask($0) }
        }
        #expect(mask == "255.255.255.0")
    }

    @Test func allZeroNetmaskIsNil() {
        var sin = sockaddr_in()
        sin.sin_len = 0
        sin.sin_family = 0
        let mask = withUnsafePointer(to: &sin) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { InterfaceReader.ipv4Netmask($0) }
        }
        #expect(mask == nil)
    }

    @Test func realInterfaceHasValidNetmask() throws {
        let candidates = InterfaceReader.current().filter {
            $0.family == .ipv4 && $0.isUp && !VPNClassifier.isTunnel($0.name) && !$0.address.hasPrefix("127.")
        }
        guard !candidates.isEmpty else {
            Issue.record("No up, non-tunnel, non-loopback IPv4 interface on this machine; nothing to verify")
            return
        }
        for c in candidates {
            let mask = try #require(c.netmask, "netmask nil for \(c.name)")
            let parts = mask.split(separator: ".").compactMap { UInt8($0) }
            #expect(parts.count == 4)
            let bits = parts.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            #expect(bits != 0 && (~bits) & ((~bits) &+ 1) == 0, "non-contiguous mask \(mask) on \(c.name)")
        }
    }
}
