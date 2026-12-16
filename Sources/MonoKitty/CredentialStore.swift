import Foundation
import Security

public protocol GitHubCredentialStore: Sendable {
    /// Persists credentials, replacing any credentials already stored.
    func save(_ credentials: GitHubOAuthCredentials) throws

    /// Loads stored credentials, or returns `nil` when no credentials exist.
    func load() throws -> GitHubOAuthCredentials?

    /// Deletes any stored credentials.
    func delete() throws
}

public struct KeychainCredentialStore: GitHubCredentialStore {
    private let service: String
    private let account: String

    /// Creates a Keychain-backed credential store.
    ///
    /// - Parameters:
    ///   - service: A stable Keychain service name, commonly the app's bundle identifier.
    ///   - account: The Keychain account used to identify the credential entry.
    public init(service: String, account: String = "github-oauth-credentials") {
        self.service = service
        self.account = account
    }

    /// Encodes and saves credentials in the Apple Keychain.
    public func save(_ credentials: GitHubOAuthCredentials) throws {
        let data = try JSONEncoder().encode(credentials)
        let query = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ] as CFDictionary
        let status = SecItemUpdate(query, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            let addStatus = SecItemAdd([
                kSecClass: kSecClassGenericPassword,
                kSecAttrService: service,
                kSecAttrAccount: account,
                kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                kSecValueData: data
            ] as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw GitHubOAuthError.keychain(addStatus) }
            return
        }
        guard status == errSecSuccess else { throw GitHubOAuthError.keychain(status) }
    }

    /// Loads and decodes credentials from the Apple Keychain.
    /// - Returns: Stored credentials, or `nil` when the Keychain item does not exist.
    public func load() throws -> GitHubOAuthCredentials? {
        let query = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
            kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne] as CFDictionary
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw GitHubOAuthError.keychain(status) }
        return try JSONDecoder().decode(GitHubOAuthCredentials.self, from: data)
    }

    /// Removes the credential entry from the Apple Keychain.
    public func delete() throws {
        let status = SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: service,
            kSecAttrAccount: account] as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw GitHubOAuthError.keychain(status) }
    }
}
