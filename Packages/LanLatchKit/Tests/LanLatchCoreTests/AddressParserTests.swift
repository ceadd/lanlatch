import Testing
import Foundation
@testable import LanLatchCore

struct AddressParserTests {
    struct Success: Sendable, CustomTestStringConvertible {
        let input: String
        let host: String
        let port: Int?
        let share: String?
        var testDescription: String { input }
    }

    static let successes: [Success] = [
        .init(input: "nas", host: "nas", port: nil, share: nil),
        .init(input: "  nas.local  ", host: "nas.local", port: nil, share: nil),
        .init(input: "192.168.1.20", host: "192.168.1.20", port: nil, share: nil),
        .init(input: "smb://nas", host: "nas", port: nil, share: nil),
        .init(input: "smb://nas/", host: "nas", port: nil, share: nil),
        .init(input: "smb://nas/Media", host: "nas", port: nil, share: "Media"),
        .init(input: "smb://nas/Team%20Files", host: "nas", port: nil, share: "Team Files"),
        .init(input: "smb://user@nas", host: "nas", port: nil, share: nil),
        .init(input: "nas:1445", host: "nas", port: 1445, share: nil),
        .init(input: "smb://[fe80::1]/Media", host: "[fe80::1]", port: nil, share: "Media"),
        .init(input: "[::1]:1445", host: "[::1]", port: 1445, share: nil),
    ]

    @Test(arguments: successes)
    func parsesValidInput(_ row: Success) throws {
        let result = AddressParser.parse(row.input)
        let parsed = try result.get()
        #expect(parsed.address.scheme == "smb")
        #expect(parsed.address.host == row.host)
        #expect(parsed.address.port == row.port)
        #expect(parsed.share == row.share)
        // The parser is the gatekeeper: shareURL must build a real URL for every accepted host.
        let url = try #require(parsed.address.shareURL("x"))
        #expect(url.host(percentEncoded: false)?.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                == row.host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")))
    }

    static let failures: [(String, AddressParseError)] = [
        ("", .empty),
        ("   ", .empty),
        ("smb://", .invalidHost),
        ("http://nas", .unsupportedScheme("http")),
        ("afp://nas", .unsupportedScheme("afp")),
        ("nas:abc", .invalidPort),
        ("nas:70000", .invalidPort),
        ("nas:0", .invalidPort),
        ("na s", .invalidHost),
        ("[nothex]", .invalidHost),
    ]

    @Test(arguments: failures)
    func rejectsInvalidInput(_ input: String, _ expected: AddressParseError) {
        switch AddressParser.parse(input) {
        case .success(let value): Issue.record("expected \(expected), got \(value)")
        case .failure(let error): #expect(error == expected)
        }
    }
}
