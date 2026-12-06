import Foundation
import Security
import LanLatchCore

public enum CredentialStoreError: Error, Equatable {
    case unexpectedStatus(OSStatus)
    case badData
}

public protocol CredentialStoring: Sendable {
    func password(host: String, account: String) throws -> String?
    func setPassword(_ pw: String, host: String, account: String) throws
    func deletePassword(host: String, account: String) throws
}

/// Stores SMB passwords as internet-password items in the login keychain.
public struct KeychainCredentialStore: CredentialStoring {
    public init() {}

    private func query(host: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassInternetPassword,
            kSecAttrServer as String: host,
            kSecAttrProtocol as String: kSecAttrProtocolSMB,
            kSecAttrAccount as String: account,
        ]
    }

    public func password(host: String, account: String) throws -> String? {
        var q = query(host: host, account: account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data, let pw = String(data: data, encoding: .utf8) else {
                throw CredentialStoreError.badData
            }
            return pw
        case errSecItemNotFound:
            return nil
        default:
            throw CredentialStoreError.unexpectedStatus(status)
        }
    }

    public func setPassword(_ pw: String, host: String, account: String) throws {
        let data = Data(pw.utf8)
        var add = query(host: host, account: account)
        add[kSecValueData as String] = data
        add[kSecAttrLabel as String] = "LanLatch: \(host)"
        let status = SecItemAdd(add as CFDictionary, nil)
        switch status {
        case errSecSuccess:
            return
        case errSecDuplicateItem:
            let update = SecItemUpdate(
                query(host: host, account: account) as CFDictionary,
                [kSecValueData as String: data] as CFDictionary)
            guard update == errSecSuccess else { throw CredentialStoreError.unexpectedStatus(update) }
        default:
            throw CredentialStoreError.unexpectedStatus(status)
        }
    }

    public func deletePassword(host: String, account: String) throws {
        let status = SecItemDelete(query(host: host, account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CredentialStoreError.unexpectedStatus(status)
        }
    }
}

extension KeychainCredentialStore {
    /// Hosts of every SMB internet-password item (Finder's and LanLatch's). Reads attributes only, never the
    /// password, so macOS shows no Keychain prompt.
    public static func smbServerHosts() -> [String] { smbSavedLogins().map(\.host) }

    /// Every saved SMB login (server name + account), attributes only: no password, no Keychain prompt.
    public static func smbSavedLogins() -> [SavedLogin] {
        let q: [String: Any] = [
            kSecClass as String: kSecClassInternetPassword,
            kSecAttrProtocol as String: kSecAttrProtocolSMB,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            guard let host = item[kSecAttrServer as String] as? String, !host.isEmpty else { return nil }
            return SavedLogin(host: host, account: item[kSecAttrAccount as String] as? String ?? "")
        }
    }
}

/// In-memory store for tests and previews.
public final class InMemoryCredentialStore: CredentialStoring, @unchecked Sendable {
    private struct Key: Hashable { let host: String; let account: String }
    private let lock = NSLock()
    private var items: [Key: String] = [:]

    public init() {}

    public func password(host: String, account: String) throws -> String? {
        lock.withLock { items[Key(host: host, account: account)] }
    }

    public func setPassword(_ pw: String, host: String, account: String) throws {
        lock.withLock { items[Key(host: host, account: account)] = pw }
    }

    public func deletePassword(host: String, account: String) throws {
        lock.withLock { _ = items.removeValue(forKey: Key(host: host, account: account)) }
    }
}
