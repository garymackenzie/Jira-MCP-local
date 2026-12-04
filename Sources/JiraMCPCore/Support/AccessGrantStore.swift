import Foundation

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

#if canImport(Security)
    import Security
#endif

/// The highest access level the user has confirmed in the app.
///
/// `config.json` can be edited by any process running as the user (for
/// example a coding agent with shell access), so the access level written
/// there is only a *request*. The level actually used is the weaker of the
/// config file and this grant, which on macOS lives in the Keychain where
/// other programs can't change it without macOS asking the user.
public enum AccessGrant: String, Codable, CaseIterable, Sendable, Comparable {
    case readOnly
    case readWrite
    case readWriteDelete

    private var rank: Int {
        switch self {
        case .readOnly: return 0
        case .readWrite: return 1
        case .readWriteDelete: return 2
        }
    }

    public static func < (lhs: AccessGrant, rhs: AccessGrant) -> Bool { lhs.rank < rhs.rank }

    public init(mode: AccessMode, allowDelete: Bool) {
        switch mode {
        case .readOnly: self = .readOnly
        case .readWrite: self = allowDelete ? .readWriteDelete : .readWrite
        }
    }

    /// The level a config asks for (deletes only count when writes are on).
    public init(config: AppConfig) {
        self.init(mode: config.accessMode, allowDelete: config.effectiveAllowDelete)
    }

    public init(policy: AccessPolicy) {
        self.init(mode: policy.mode, allowDelete: policy.allowDelete)
    }

    public var allowsWrite: Bool { self != .readOnly }
    public var allowsDelete: Bool { self == .readWriteDelete }

    public var displayName: String {
        switch self {
        case .readOnly: return AccessMode.readOnly.displayName
        case .readWrite: return AccessMode.readWrite.displayName
        case .readWriteDelete: return AccessMode.readWrite.displayName + ", deleting allowed"
        }
    }
}

/// Storage for the confirmed access level.
public protocol AccessGrantStore: Sendable {
    /// Returns `nil` if nothing has been granted (which means read-only).
    func readGrant() throws -> AccessGrant?
    func saveGrant(_ grant: AccessGrant) throws
}

public struct AccessGrantStoreError: Error, LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// In-memory store, for tests.
public final class InMemoryAccessGrantStore: AccessGrantStore, @unchecked Sendable {
    private var grant: AccessGrant?
    private let lock = NSLock()
    public init(grant: AccessGrant? = nil) { self.grant = grant }
    public func readGrant() throws -> AccessGrant? { lock.lock(); defer { lock.unlock() }; return grant }
    public func saveGrant(_ grant: AccessGrant) throws { lock.lock(); self.grant = grant; lock.unlock() }
}

#if canImport(Security)
    /// Keeps the grant in the login Keychain as a generic password, next to
    /// the API token. The item's access control list trusts only the Jira MCP
    /// executable, so another program changing it makes macOS ask the user.
    public struct KeychainAccessGrantStore: AccessGrantStore {
        public let service: String
        public let account: String

        public init(service: String = AppPaths.bundleIdentifier, account: String = "access-grant") {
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

        public func readGrant() throws -> AccessGrant? {
            var query = baseQuery
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            switch status {
            case errSecSuccess:
                guard let data = result as? Data else { return nil }
                return AccessGrant(rawValue: String(decoding: data, as: UTF8.self))
            case errSecItemNotFound:
                return nil
            default:
                throw AccessGrantStoreError(
                    "Could not read the Jira MCP access setting from the Keychain (\(Self.describe(status))).")
            }
        }

        public func saveGrant(_ grant: AccessGrant) throws {
            let data = Data(grant.rawValue.utf8)
            let update: [String: Any] = [kSecValueData as String: data]
            var status = SecItemUpdate(baseQuery as CFDictionary, update as CFDictionary)
            if status == errSecItemNotFound {
                var add = baseQuery
                add[kSecValueData as String] = data
                add[kSecAttrLabel as String] = "Jira MCP access setting"
                add[kSecAttrDescription as String] = "What Jira MCP is allowed to change in Jira"
                add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
                status = SecItemAdd(add as CFDictionary, nil)
            }
            guard status == errSecSuccess else {
                throw AccessGrantStoreError(
                    "Could not save the Jira MCP access setting to the Keychain (\(Self.describe(status))).")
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

/// A 0600 file. Used on platforms without a Keychain, and for config files
/// outside the default location (tests, `JIRA_MCP_CONFIG_DIR`), so that those
/// never touch the real Keychain. This offers no protection against other
/// programs running as the same user; it only keeps the logic identical.
public struct FileAccessGrantStore: AccessGrantStore {
    public static let fileName = "access-grant"

    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// The grant file kept next to a config file.
    public init(configFileURL: URL) {
        self.init(fileURL: configFileURL.deletingLastPathComponent().appendingPathComponent(Self.fileName))
    }

    public func readGrant() throws -> AccessGrant? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        let data = try Data(contentsOf: fileURL)
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return AccessGrant(rawValue: text)
    }

    public func saveGrant(_ grant: AccessGrant) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try SecureFile.writeAtomically(Data((grant.rawValue + "\n").utf8), to: fileURL)
    }
}

/// Identifies one version of a file: its device, inode, size and
/// status-change time (ctime). Unlike the modification time, ctime can't be
/// set back by an ordinary process, so a changed file gets a new stamp,
/// with one caveat: timestamps have a granularity (a clock tick of a few
/// milliseconds on Linux, a second on some file systems), so two changes in
/// quick succession can share a ctime, and an inode freed by an atomic
/// replace can be reused. `ConfigStoreCache` therefore only caches versions
/// whose ctime is older than `ConfigStoreCache.defaultMinimumAge`.
struct FileStamp: Equatable, Sendable {
    let device: UInt64
    let inode: UInt64
    let size: Int64
    let seconds: Int
    let nanoseconds: Int

    init?(path: String) {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        device = UInt64(truncatingIfNeeded: info.st_dev)
        inode = UInt64(truncatingIfNeeded: info.st_ino)
        size = Int64(info.st_size)
        #if canImport(Darwin)
            seconds = Int(info.st_ctimespec.tv_sec)
            nanoseconds = Int(info.st_ctimespec.tv_nsec)
        #else
            seconds = Int(info.st_ctim.tv_sec)
            nanoseconds = Int(info.st_ctim.tv_nsec)
        #endif
    }

    /// The status-change time, in seconds since 1970.
    var changeTime: TimeInterval { TimeInterval(seconds) + TimeInterval(nanoseconds) / 1_000_000_000 }
}

/// Caches what a `ConfigStore` read, keyed on the config file's `FileStamp`.
/// `policy()` runs several times per tool call, for every HTTP request and
/// every couple of seconds; with this, an unchanged config file costs one
/// `stat()` instead of a read, a JSON decode and a Keychain round trip.
///
/// - The decoded file is reused only while the stamp is unchanged; the
///   caller stats the file on every call. Decode and read errors are never
///   cached, so a fixed file is picked up on the next call.
/// - The grant is reused while the stamp is unchanged, for at most
///   `maxAge`. Any change to `config.json` (including the app's own saves,
///   which always rewrite it when the grant changes) invalidates it. If the
///   config asks for less than a cached grant, the config wins anyway.
/// - Nothing is cached for a file version changed less than `minimumAge`
///   ago (see `FileStamp`): a later change within the same timestamp tick
///   could otherwise look identical. Such versions are simply read again.
final class ConfigStoreCache: @unchecked Sendable {
    private struct GrantEntry {
        let stamp: FileStamp
        let grant: AccessGrant
        let readAt: Date
    }

    private struct ConfigEntry {
        let stamp: FileStamp
        /// `nil` for an empty file.
        let config: AppConfig?
    }

    static let maxAge: TimeInterval = 30
    static let defaultMinimumAge: TimeInterval = 2

    let minimumAge: TimeInterval
    private let lock = NSLock()
    private var grantEntry: GrantEntry?
    private var configEntry: ConfigEntry?

    init(minimumAge: TimeInterval = ConfigStoreCache.defaultMinimumAge) {
        self.minimumAge = minimumAge
    }

    /// Whether `stamp` is old enough that a later change can't share it.
    private func isSettled(_ stamp: FileStamp, now: Date) -> Bool {
        guard minimumAge > 0 else { return true }
        return now.timeIntervalSince1970 - stamp.changeTime >= minimumAge
    }

    // MARK: Grant

    func grant(for stamp: FileStamp?, now: Date = Date()) -> AccessGrant? {
        guard let stamp else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard let entry = grantEntry, entry.stamp == stamp, now >= entry.readAt,
            now.timeIntervalSince(entry.readAt) < Self.maxAge
        else { return nil }
        return entry.grant
    }

    func storeGrant(_ grant: AccessGrant, for stamp: FileStamp?, now: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        if let stamp, isSettled(stamp, now: now) {
            grantEntry = GrantEntry(stamp: stamp, grant: grant, readAt: now)
        } else {
            grantEntry = nil
        }
    }

    // MARK: Decoded config file

    /// The outer optional is `nil` when nothing is cached for this stamp;
    /// the inner one is `nil` when the file was empty.
    func config(for stamp: FileStamp) -> AppConfig?? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = configEntry, entry.stamp == stamp else { return nil }
        return .some(entry.config)
    }

    func storeConfig(_ config: AppConfig?, for stamp: FileStamp, now: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        configEntry = isSettled(stamp, now: now) ? ConfigEntry(stamp: stamp, config: config) : nil
    }

    // MARK: -

    func invalidate() {
        lock.lock()
        grantEntry = nil
        configEntry = nil
        lock.unlock()
    }
}
