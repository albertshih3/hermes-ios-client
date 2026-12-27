import Foundation
import Security

/// Cloudflare Access service token. Never included in descriptions or mirrors.
struct CloudflareAccess: Equatable, Sendable {
    let clientID: String
    let clientSecret: String

    static func make(clientID: String, clientSecret: String) -> CloudflareAccess? {
        guard !clientID.isEmpty, !clientSecret.isEmpty else { return nil }
        return CloudflareAccess(clientID: clientID, clientSecret: clientSecret)
    }
}

extension CloudflareAccess: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "CloudflareAccess(redacted)" }
    var debugDescription: String { "CloudflareAccess(redacted)" }
    var customMirror: Mirror {
        Mirror(self, unlabeledChildren: ["CloudflareAccess(redacted)"], displayStyle: .struct)
    }
}

/// One Keychain item holds the whole live sign-in: origin, Cloudflare service
/// token, provider, tokens and login id. Never included in descriptions or
/// mirrors.
struct StoredCredentials: Codable, Equatable, Sendable {
    let origin: String
    let cloudflareClientID: String
    let cloudflareClientSecret: String
    let provider: String
    let accessToken: String
    let refreshToken: String
    let loginID: String

    var cloudflare: CloudflareAccess? {
        CloudflareAccess.make(
            clientID: cloudflareClientID,
            clientSecret: cloudflareClientSecret
        )
    }

    func replacingTokens(
        accessToken: String,
        refreshToken: String,
        provider: String,
        loginID: String
    ) -> StoredCredentials {
        StoredCredentials(
            origin: origin,
            cloudflareClientID: cloudflareClientID,
            cloudflareClientSecret: cloudflareClientSecret,
            provider: provider,
            accessToken: accessToken,
            refreshToken: refreshToken,
            loginID: loginID
        )
    }
}

extension StoredCredentials: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "StoredCredentials(redacted)" }
    var debugDescription: String { "StoredCredentials(redacted)" }
    var customMirror: Mirror {
        Mirror(self, unlabeledChildren: ["StoredCredentials(redacted)"], displayStyle: .struct)
    }
}

@MainActor
protocol CredentialStore {
    func load() throws -> StoredCredentials?
    func save(_ credentials: StoredCredentials) throws
    func delete() throws
}

@MainActor
final class InMemoryCredentialStore: CredentialStore {
    private var stored: StoredCredentials?

    init(stored: StoredCredentials? = nil) {
        self.stored = stored
    }

    func load() throws -> StoredCredentials? {
        stored
    }

    func save(_ credentials: StoredCredentials) throws {
        stored = credentials
    }

    func delete() throws {
        stored = nil
    }
}

/// Tiny Keychain wrapper around one generic-password item. Not unit-tested here
/// because unsigned simulator builds cannot use the Keychain.
@MainActor
final class KeychainCredentialStore: CredentialStore {
    private let service = "com.example.hermes.live"
    private let account = "credentials"

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    func load() throws -> StoredCredentials? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess,
              let data = result as? Data
        else { throw KeychainError(status: status) }
        return try JSONDecoder().decode(StoredCredentials.self, from: data)
    }

    func save(_ credentials: StoredCredentials) throws {
        let data = try JSONEncoder().encode(credentials)
        var query = baseQuery
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        query[kSecAttrSynchronizable as String] = false
        let status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let attributes: [String: Any] = [kSecValueData as String: data]
            let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
            if updateStatus != errSecSuccess {
                throw KeychainError(status: updateStatus)
            }
            return
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    func delete() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound {
            return
        }
        throw KeychainError(status: status)
    }
}

struct KeychainError: Error, Equatable {
    let status: OSStatus
}
