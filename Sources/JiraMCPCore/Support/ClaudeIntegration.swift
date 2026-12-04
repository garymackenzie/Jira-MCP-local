import Foundation

/// Registers the server with Claude Desktop and Claude Code.
public enum ClaudeIntegration {
    /// The name the server appears under in Claude.
    public static let serverName = "jira"
    /// Argument that makes the executable run as an MCP server.
    public static let serverArgument = "mcp"
    public static let claudeDesktopBundleIdentifier = "com.anthropic.claudefordesktop"

    public static func desktopConfigURL(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json")
    }

    public enum Status: Equatable {
        /// No entry for this server.
        case notInstalled
        /// Configured and pointing at this executable.
        case installed
        /// An entry named "jira" exists but runs something else (another
        /// Jira server, or an old copy of this app in a different location).
        case otherCommand(String)
        /// The config file exists but isn't valid JSON.
        case unreadable(String)
    }

    public enum IntegrationError: Error, LocalizedError {
        case invalidConfig(String)
        public var errorDescription: String? {
            switch self {
            case .invalidConfig(let detail):
                return "Claude Desktop's settings file isn't valid JSON, so it was left untouched. Fix or delete it, then try again. (\(detail))"
            }
        }
    }

    public static func serverEntry(executablePath: String) -> JSONValue {
        ["command": .string(executablePath), "args": [.string(serverArgument)]]
    }

    static func loadConfig(at url: URL) throws -> [String: JSONValue] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        let data = try Data(contentsOf: url)
        if data.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) { return [:] }
        do {
            guard let obj = try JSONValue.decode(data).objectValue else {
                throw IntegrationError.invalidConfig("top level is not an object")
            }
            return obj
        } catch let e as IntegrationError {
            throw e
        } catch {
            throw IntegrationError.invalidConfig(error.localizedDescription)
        }
    }

    public static func desktopStatus(executablePath: String, configURL: URL = desktopConfigURL()) -> Status {
        let config: [String: JSONValue]
        do {
            config = try loadConfig(at: configURL)
        } catch {
            return .unreadable(error.localizedDescription)
        }
        guard let entry = config["mcpServers"]?[serverName] else { return .notInstalled }
        let command = entry["command"]?.stringValue ?? ""
        if command == executablePath && entry["args"] == .array([.string(serverArgument)]) { return .installed }
        return .otherCommand(command)
    }

    /// Adds (or updates) the server in `claude_desktop_config.json`, keeping
    /// every other setting and server. A backup of the previous file is kept
    /// next to it.
    @discardableResult
    public static func installInClaudeDesktop(executablePath: String, configURL: URL = desktopConfigURL()) throws -> URL? {
        var config = try loadConfig(at: configURL)
        var servers = config["mcpServers"]?.objectValue ?? [:]
        servers[serverName] = serverEntry(executablePath: executablePath)
        config["mcpServers"] = .object(servers)
        return try write(config, to: configURL)
    }

    /// Removes the server from `claude_desktop_config.json`.
    @discardableResult
    public static func uninstallFromClaudeDesktop(configURL: URL = desktopConfigURL()) throws -> URL? {
        var config = try loadConfig(at: configURL)
        guard var servers = config["mcpServers"]?.objectValue, servers[serverName] != nil else { return nil }
        servers[serverName] = nil
        config["mcpServers"] = .object(servers)
        return try write(config, to: configURL)
    }

    /// Claude Desktop's config can hold other MCP servers' API keys, so the
    /// rewritten file keeps the existing file's permissions (0600 for a new
    /// file) and the backup is never more readable than the original. Both are
    /// created with their final permissions, then renamed into place.
    private static func write(_ config: [String: JSONValue], to url: URL) throws -> URL? {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var permissions = 0o600
        var backup: URL?
        if fm.fileExists(atPath: url.path) {
            permissions = SecureFile.permissions(of: url) ?? 0o600
            let b = url.deletingPathExtension().appendingPathExtension("json.jira-mcp-backup")
            let original = try Data(contentsOf: url)
            // Owner read/write at most, and nothing the original didn't allow.
            let backupPermissions = (permissions & 0o600) | 0o400
            try SecureFile.writeAtomically(original, to: b, permissions: backupPermissions)
            backup = b
        }
        try SecureFile.writeAtomically(JSONValue.object(config).encodedData(pretty: true), to: url, permissions: permissions)
        return backup
    }

    /// Shell command that registers the server with Claude Code for all projects.
    public static func claudeCodeCommand(executablePath: String) -> String {
        "claude mcp add --scope user \(serverName) -- \(shellQuote(executablePath)) \(serverArgument)"
    }

    static func shellQuote(_ s: String) -> String {
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/._-+:@%"))
        if !s.isEmpty && s.unicodeScalars.allSatisfy({ safe.contains($0) }) { return s }
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
