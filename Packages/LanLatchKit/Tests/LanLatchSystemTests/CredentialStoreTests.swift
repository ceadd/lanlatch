import Foundation
import Testing
@testable import LanLatchSystem

@Suite(.serialized)
final class KeychainCredentialStoreTests {
    let store = KeychainCredentialStore()
    let host = "lanlatch-test-\(UUID().uuidString).invalid"
    let account = "tester"

    deinit {
        try? store.deletePassword(host: host, account: account)
    }

    @Test func setThenGetReturnsSame() throws {
        try store.setPassword("s3cret", host: host, account: account)
        #expect(try store.password(host: host, account: account) == "s3cret")
    }

    @Test func setAgainUpdates() throws {
        try store.setPassword("one", host: host, account: account)
        try store.setPassword("two", host: host, account: account)
        #expect(try store.password(host: host, account: account) == "two")
    }

    @Test func deleteRemoves() throws {
        try store.setPassword("one", host: host, account: account)
        try store.deletePassword(host: host, account: account)
        #expect(try store.password(host: host, account: account) == nil)
    }

    @Test func missingReturnsNil() throws {
        #expect(try store.password(host: host, account: account) == nil)
    }

    @Test func deleteMissingDoesNotThrow() throws {
        try store.deletePassword(host: host, account: account)
    }
}

@Suite struct InMemoryCredentialStoreTests {
    let store = InMemoryCredentialStore()

    @Test func setThenGetReturnsSame() throws {
        try store.setPassword("s3cret", host: "[fd00::5]", account: "a")
        #expect(try store.password(host: "[fd00::5]", account: "a") == "s3cret")
    }

    @Test func setAgainUpdates() throws {
        try store.setPassword("one", host: "h", account: "a")
        try store.setPassword("two", host: "h", account: "a")
        #expect(try store.password(host: "h", account: "a") == "two")
    }

    @Test func deleteRemoves() throws {
        try store.setPassword("one", host: "h", account: "a")
        try store.deletePassword(host: "h", account: "a")
        #expect(try store.password(host: "h", account: "a") == nil)
    }

    @Test func missingReturnsNil() throws {
        #expect(try store.password(host: "h", account: "a") == nil)
        try store.deletePassword(host: "h", account: "a")
    }
}
