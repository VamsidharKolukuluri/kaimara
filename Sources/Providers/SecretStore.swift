import Foundation
import Security

/// Storage for API keys. The app uses the Keychain; tests use memory.
public protocol SecretStore: Sendable {
    func secret(for account: String) -> String?
    func setSecret(_ value: String?, for account: String) throws
}

public struct KeychainError: Error, CustomStringConvertible {
    public let status: OSStatus
    public var description: String {
        (SecCopyErrorMessageString(status, nil) as String?) ?? "Keychain error \(status)"
    }
}

/// Generic-password items in the login keychain, one per provider account.
/// Keys never touch disk outside the keychain and are never logged.
public struct KeychainSecretStore: SecretStore {
    public let service: String
    public init(service: String = KaimaraProfile.keychainService) { self.service = service }

    public func secret(for account: String) -> String? {
        if let found = read(account, service: service) { return found }
        // A key saved when the app was called Cairn: bring it over.
        guard service == KaimaraProfile.keychainService, let old = read(account, service: KaimaraProfile.cairnKeychainService) else { return nil }
        try? setSecret(old, for: account)
        return old
    }

    private func read(_ account: String, service: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func setSecret(_ value: String?, for account: String) throws {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let deleteStatus = SecItemDelete(base as CFDictionary)
        guard deleteStatus == errSecSuccess || deleteStatus == errSecItemNotFound else { throw KeychainError(status: deleteStatus) }
        guard let value, !value.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }
}

public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    public init(_ initial: [String: String] = [:]) { values = initial }
    public func secret(for account: String) -> String? { lock.lock(); defer { lock.unlock() }; return values[account] }
    public func setSecret(_ value: String?, for account: String) throws {
        lock.lock(); values[account] = value; lock.unlock()
    }
}
