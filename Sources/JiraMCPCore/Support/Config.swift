import Foundation

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// Where the Jira instance is hosted. Determines API version, user identifiers
/// (accountId vs username) and the text format used for descriptions/comments.
public enum Deployment: String, Codable, CaseIterable, Sendable {
    /// Jira Cloud (`*.atlassian.net`). REST API v3, Atlassian Document Format.
    case cloud
    /// Jira Server / Data Center (self-hosted). REST API v2, wiki markup.
    case dataCenter

    public var displayName: String {
        switch self {
        case .cloud: return "Jira Cloud"
        case .dataCenter: return "Jira Server / Data Center"
        }
    }

    public var apiVersion: String { self == .cloud ? "3" : "2" }
}

/// How requests are authenticated.
public enum AuthMethod: String, Codable, CaseIterable, Sendable {
    /// HTTP Basic: email (Cloud) or username (Server/DC) + API token or password.
    case basic
    /// HTTP Bearer: a Server/Data Center Personal Access Token.
    case bearer

    public var displayName: String {
        switch self {
        case .basic: return "Email/username + API token"
        case .bearer: return "Personal Access Token"
        }
    }
}

/// What the MCP server is allowed to do.
public enum AccessMode: String, Codable, CaseIterable, Sendable {
    case readOnly
    case readWrite

    public var displayName: String {
        switch self {
        case .readOnly: return "Read-only"
        case .readWrite: return "Read & write"
        }
    }
}

/// Non-secret settings, shared between the menu bar app and the MCP server
/// through a JSON file. The API token is never stored here — it lives in the
/// macOS Keychain.
public struct AppConfig: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    /// Base URL of the Jira site, e.g. `https://acme.atlassian.net`.
    public var jiraURL: String
    public var deployment: Deployment
    public var authMethod: AuthMethod
    /// Email address (Cloud) or username (Server/DC basic auth). Unused for bearer.
    public var username: String
    /// Defaults to read-only: Claude cannot change anything until the user opts in.
    public var accessMode: AccessMode
    /// Separate opt-in for irreversible deletes, even when writes are enabled.
    public var allowDelete: Bool

    public init(
        jiraURL: String = "",
        deployment: Deployment = .cloud,
        authMethod: AuthMethod = .basic,
        username: String = "",
        accessMode: AccessMode = .readOnly,
        allowDelete: Bool = false
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.jiraURL = jiraURL
        self.deployment = deployment
        self.authMethod = authMethod
        self.username = username
        self.accessMode = accessMode
        self.allowDelete = allowDelete
    }

    // Tolerant decoding: missing keys fall back to safe defaults so that older
    // or hand-edited files never prevent the server from starting.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? c.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? Self.currentSchemaVersion
        jiraURL = (try? c.decodeIfPresent(String.self, forKey: .jiraURL)) ?? ""
        deployment = (try? c.decodeIfPresent(Deployment.self, forKey: .deployment)) ?? .cloud
        authMethod = (try? c.decodeIfPresent(AuthMethod.self, forKey: .authMethod)) ?? .basic
        username = (try? c.decodeIfPresent(String.self, forKey: .username)) ?? ""
        accessMode = (try? c.decodeIfPresent(AccessMode.self, forKey: .accessMode)) ?? .readOnly
        allowDelete = (try? c.decodeIfPresent(Bool.self, forKey: .allowDelete)) ?? false
    }

    /// Deletes are only effective when writes are enabled too.
    public var effectiveAllowDelete: Bool { accessMode == .readWrite && allowDelete }

    public var policy: AccessPolicy {
        AccessPolicy(mode: accessMode, allowDelete: effectiveAllowDelete)
    }
}

// MARK: - File locations

public enum AppPaths {
    public static let appName = "JiraMCP"
    public static let bundleIdentifier = "local.jiramcp.JiraMCP"

    /// Directory holding `config.json`. Overridable with `JIRA_MCP_CONFIG_DIR`
    /// (used by tests and advanced setups).
    public static func configDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = environment["JIRA_MCP_CONFIG_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        #if os(macOS)
            return home.appendingPathComponent("Library/Application Support/\(appName)", isDirectory: true)
        #else
            return home.appendingPathComponent(".config/jira-mcp", isDirectory: true)
        #endif
    }

    public static func configFile(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        configDirectory(environment: environment).appendingPathComponent("config.json")
    }

    public static func logDirectory() -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        #if os(macOS)
            return home.appendingPathComponent("Library/Logs/\(appName)", isDirectory: true)
        #else
            return home.appendingPathComponent(".cache/jira-mcp", isDirectory: true)
        #endif
    }

    public static func serverLogFile() -> URL {
        logDirectory().appendingPathComponent("server.log")
    }
}

// MARK: - Persistence

/// Reads and writes `config.json`.
///
/// The access level in the file is only a request: `load()` caps it at the
/// level the user confirmed in the app (the *access grant*, see
/// `AccessGrantStore`), because any program running as the user can edit the
/// file. `save(_:)` writes the grant together with the file.
public struct ConfigStore: Sendable {
    public let fileURL: URL
    public let grantStore: AccessGrantStore
    /// Shared by copies of this store (it's a class), not by other instances.
    private let cache: ConfigStoreCache
    /// Reads the config file's bytes. Replaceable only so tests can observe
    /// when the file is actually read and decoded.
    private let readData: @Sendable (URL) throws -> Data

    /// - Parameter grantStore: where the confirmed access level is kept.
    ///   Defaults to the Keychain for the default config location on macOS,
    ///   and to a file next to the config file otherwise (see
    ///   `defaultGrantStore(for:)`).
    public init(fileURL: URL = AppPaths.configFile(), grantStore: AccessGrantStore? = nil) {
        self.init(
            fileURL: fileURL, grantStore: grantStore ?? Self.defaultGrantStore(for: fileURL),
            readData: { try Data(contentsOf: $0) }, cacheMinimumAge: ConfigStoreCache.defaultMinimumAge)
    }

    /// Test hook: `readData` is called whenever the file has to be read, and
    /// `cacheMinimumAge` (see `ConfigStoreCache`) can be 0 so that a file
    /// written by the test itself is cached at once.
    init(
        fileURL: URL, grantStore: AccessGrantStore, readData: @escaping @Sendable (URL) throws -> Data,
        cacheMinimumAge: TimeInterval
    ) {
        self.fileURL = fileURL
        self.grantStore = grantStore
        self.readData = readData
        self.cache = ConfigStoreCache(minimumAge: cacheMinimumAge)
    }

    /// The Keychain is used only when the config file is at its default
    /// location and `JIRA_MCP_CONFIG_DIR` is not set, so tests and custom
    /// setups never touch the real Keychain item.
    public static func defaultGrantStore(
        for fileURL: URL, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> AccessGrantStore {
        #if canImport(Security)
            let overridden = !(environment["JIRA_MCP_CONFIG_DIR"] ?? "").isEmpty
            let isDefaultLocation =
                fileURL.standardizedFileURL.path == AppPaths.configFile(environment: [:]).standardizedFileURL.path
            if isDefaultLocation && !overridden { return KeychainAccessGrantStore() }
        #endif
        return FileAccessGrantStore(configFileURL: fileURL)
    }

    /// The file exactly as saved, without checking the access level against
    /// the grant. Don't use it to decide what is allowed.
    public func loadUnverified() throws -> AppConfig? {
        try loadUnverified(stamp: FileStamp(path: fileURL.path))
    }

    /// The decoded file, reused while `stamp` (taken by the caller just
    /// before, on every call) matches the version that was decoded.
    private func loadUnverified(stamp: FileStamp?) throws -> AppConfig? {
        guard let stamp else {
            // stat() failed: normally the file doesn't exist (yet). Nothing
            // to cache; a file that appears later gets a stamp.
            guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
            return try Self.decode(readData(fileURL))
        }
        if let cached = cache.config(for: stamp) { return cached }
        // Read after the stat: if the file changes in between, the newer
        // content is cached under the older stamp, and the next call's stat
        // sees a different stamp and reads again. Errors are not cached.
        let config = try Self.decode(readData(fileURL))
        cache.storeConfig(config, for: stamp)
        return config
    }

    private static func decode(_ data: Data) throws -> AppConfig? {
        if data.isEmpty { return nil }
        return try JSONDecoder().decode(AppConfig.self, from: data)
    }

    /// Returns `nil` if no configuration has been saved yet. The access
    /// level is the weaker of the file and the grant; the grant is only
    /// consulted when the file asks for more than read-only.
    public func load() throws -> AppConfig? {
        let stamp = FileStamp(path: fileURL.path)
        guard var config = try loadUnverified(stamp: stamp) else { return nil }
        let requested = AccessGrant(config: config)
        guard requested > .readOnly else { return config }
        let allowed = min(requested, grantedAccess(stamp: stamp))
        if !allowed.allowsWrite { config.accessMode = .readOnly }
        if !allowed.allowsDelete { config.allowDelete = false }
        return config
    }

    /// The confirmed access level. Never throws: a missing or unreadable
    /// grant means read-only.
    public func grantedAccess() -> AccessGrant {
        grantedAccess(stamp: FileStamp(path: fileURL.path))
    }

    private func grantedAccess(stamp: FileStamp?) -> AccessGrant {
        if let cached = cache.grant(for: stamp) { return cached }
        var grant = AccessGrant.readOnly
        if let saved = try? grantStore.readGrant() { grant = saved }
        cache.storeGrant(grant, for: stamp)
        return grant
    }

    /// Writes atomically with owner-only permissions (0600, directory 0700),
    /// and records the config's access level as the grant. Only the app (and
    /// `JiraMCP setup`) should call this, after the user chose the level.
    public func save(_ config: AppConfig) throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(config)

        defer { cache.invalidate() }
        let newGrant = AccessGrant(config: config)
        var current = AccessGrant.readOnly
        var currentKnown = true
        do {
            if let saved = try grantStore.readGrant() { current = saved }
        } catch {
            currentKnown = false
        }

        if currentKnown && current == newGrant {
            try SecureFile.writeAtomically(data, to: fileURL)
        } else if newGrant > current {
            // Raising: grant first, so a failure leaves the old level in force.
            try grantStore.saveGrant(newGrant)
            try SecureFile.writeAtomically(data, to: fileURL)
        } else {
            // Lowering: config first, so the lower level applies at once even
            // if updating the grant fails (the error is still reported).
            try SecureFile.writeAtomically(data, to: fileURL)
            try grantStore.saveGrant(newGrant)
        }
    }
}

// MARK: - Private files

public struct SecureFileError: Error, LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Atomic file writes that never expose the content with wider permissions.
///
/// `Data.write(to:options: .atomic)` creates its temporary file with the
/// default (umask) permissions and only a later `chmod` narrows them, which
/// leaves a window where another user could open the file. Here the
/// temporary file is created with `open(2)` and the final mode from the
/// start, then renamed over the destination.
public enum SecureFile {
    public static func writeAtomically(_ data: Data, to url: URL, permissions: Int = 0o600) throws {
        let directory = url.deletingLastPathComponent()
        let temp = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let mode = mode_t(permissions & 0o777)

        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode)
        guard fd >= 0 else { throw failure("create", temp) }
        var renamed = false
        defer { if !renamed { _ = unlink(temp.path) } }

        do {
            // The umask may have removed bits we were asked to keep.
            guard fchmod(fd, mode) == 0 else { throw failure("set permissions on", temp) }
            try writeAll(fd, data, path: temp)
            guard fsync(fd) == 0 else { throw failure("flush", temp) }
        } catch {
            _ = close(fd)
            throw error
        }
        guard close(fd) == 0 else { throw failure("close", temp) }
        guard rename(temp.path, url.path) == 0 else { throw failure("replace", url) }
        renamed = true
    }

    /// The POSIX permission bits of an existing file (following symlinks), or `nil`.
    public static func permissions(of url: URL) -> Int? {
        let path = url.resolvingSymlinksInPath().path
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
            let number = attributes[.posixPermissions] as? NSNumber
        else { return nil }
        return number.intValue & 0o777
    }

    private static func writeAll(_ fd: Int32, _ data: Data, path: URL) throws {
        guard !data.isEmpty else { return }
        try data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) throws in
            var offset = 0
            while offset < buf.count {
                #if canImport(Darwin)
                    let n = Darwin.write(fd, buf.baseAddress! + offset, buf.count - offset)
                #else
                    let n = Glibc.write(fd, buf.baseAddress! + offset, buf.count - offset)
                #endif
                if n < 0 {
                    if errno == EINTR { continue }
                    throw SecureFile.failure("write", path)
                }
                offset += n
            }
        }
    }

    private static func failure(_ action: String, _ url: URL) -> SecureFileError {
        let code = errno
        return SecureFileError("Could not \(action) \(url.path): \(String(cString: strerror(code))) (errno \(code))")
    }
}
