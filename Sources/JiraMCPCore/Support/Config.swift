import Foundation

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

public struct ConfigStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL = AppPaths.configFile()) {
        self.fileURL = fileURL
    }

    /// Returns `nil` if no configuration has been saved yet.
    public func load() throws -> AppConfig? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        let data = try Data(contentsOf: fileURL)
        if data.isEmpty { return nil }
        return try JSONDecoder().decode(AppConfig.self, from: data)
    }

    /// Writes atomically with owner-only permissions (0600, directory 0700).
    public func save(_ config: AppConfig) throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(config)
        try data.write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    /// Modification date, used by the server to notice settings changes.
    public func modificationDate() -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: fileURL.path))?[.modificationDate] as? Date
    }
}
