import Foundation

#if canImport(Security)
    import Security
#endif

/// Storage for the Jira API token / personal access token.
public protocol TokenStore: Sendable {
    func readToken() throws -> String?
    func saveToken(_ token: String) throws
    func deleteToken() throws
}

public struct TokenStoreError: Error, LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// In-memory store, for tests.
public final class InMemoryTokenStore: TokenStore, @unchecked Sendable {
    private var token: String?
    private let lock = NSLock()
    public init(token: String? = nil) { self.token = token }
    public func readToken() throws -> String? { lock.lock(); defer { lock.unlock() }; return token }
    public func saveToken(_ token: String) throws { lock.lock(); self.token = token; lock.unlock() }
    public func deleteToken() throws { lock.lock(); token = nil; lock.unlock() }
}

#if canImport(Security)
    /// Stores the token in the user's login Keychain as a generic password.
    ///
    /// The menu bar app and the MCP server are the *same executable*, so the
    /// Keychain item's access control list trusts both without extra prompts.
    public struct KeychainTokenStore: TokenStore {
        public let service: String
        public let account: String

        public init(service: String = AppPaths.bundleIdentifier, account: String = "jira-api-token") {
            self.service = service
            self.account = account
        }

        private var baseQuery: [String: Any] {
            [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
            ]
        }

        public func readToken() throws -> String? {
            var query = baseQuery
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            switch status {
            case errSecSuccess:
                guard let data = result as? Data, let token = String(data: data, encoding: .utf8) else { return nil }
                return token
            case errSecItemNotFound:
                return nil
            case errSecUserCanceled, errSecAuthFailed:
                throw TokenStoreError(
                    "macOS denied access to the Jira token in your Keychain. Open the Jira MCP app and save the token again, then choose “Always Allow” if macOS asks."
                )
            default:
                throw TokenStoreError("Could not read the Jira token from the Keychain (\(Self.describe(status))).")
            }
        }

        public func saveToken(_ token: String) throws {
            let data = Data(token.utf8)
            let update: [String: Any] = [kSecValueData as String: data]
            var status = SecItemUpdate(baseQuery as CFDictionary, update as CFDictionary)
            if status == errSecItemNotFound {
                var add = baseQuery
                add[kSecValueData as String] = data
                add[kSecAttrLabel as String] = "Jira MCP API token"
                add[kSecAttrDescription as String] = "Used by Jira MCP to connect Claude to Jira"
                add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
                status = SecItemAdd(add as CFDictionary, nil)
            }
            guard status == errSecSuccess else {
                throw TokenStoreError("Could not save the Jira token to the Keychain (\(Self.describe(status))).")
            }
        }

        public func deleteToken() throws {
            let status = SecItemDelete(baseQuery as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw TokenStoreError("Could not remove the Jira token from the Keychain (\(Self.describe(status))).")
            }
        }

        private static func describe(_ status: OSStatus) -> String {
            if let message = SecCopyErrorMessageString(status, nil) as String? {
                return "\(message), code \(status)"
            }
            return "code \(status)"
        }
    }
#endif

/// Fallback for platforms without a Keychain: a 0600 file next to the config.
/// Only used on Linux (development/testing); macOS always uses the Keychain.
public struct FileTokenStore: TokenStore {
    public let fileURL: URL
    public init(fileURL: URL = AppPaths.configDirectory().appendingPathComponent("token")) {
        self.fileURL = fileURL
    }
    public func readToken() throws -> String? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        let token = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }
    public func saveToken(_ token: String) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try Data(token.utf8).write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
    public func deleteToken() throws {
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
    }
}

public enum DefaultTokenStore {
    public static func make() -> TokenStore {
        #if canImport(Security)
            return KeychainTokenStore()
        #else
            return FileTokenStore()
        #endif
    }
}
