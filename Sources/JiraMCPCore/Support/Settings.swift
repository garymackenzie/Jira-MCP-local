import Foundation

/// Everything needed to talk to Jira.
public struct ConnectionSettings: Equatable, Sendable {
    public var baseURL: URL
    public var deployment: Deployment
    public var authMethod: AuthMethod
    public var username: String
    public var token: String

    public init(baseURL: URL, deployment: Deployment, authMethod: AuthMethod, username: String, token: String) {
        self.baseURL = baseURL
        self.deployment = deployment
        self.authMethod = authMethod
        self.username = username
        self.token = token
    }

    /// Value for the HTTP `Authorization` header.
    public var authorizationHeader: String {
        switch authMethod {
        case .bearer:
            return "Bearer \(token)"
        case .basic:
            return "Basic " + Data("\(username):\(token)".utf8).base64EncodedString()
        }
    }
}

public struct ConfigurationError: Error, LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }

    static let openApp = "Click the Jira MCP icon in the macOS menu bar (or open the Jira MCP app) and choose “Settings…” to fix this."

    public static let notConfigured = ConfigurationError(
        "Jira MCP has not been set up yet. \(openApp)")
    public static let missingToken = ConfigurationError(
        "No Jira API token is saved. \(openApp)")
    public static let missingUsername = ConfigurationError(
        "Your Jira email address (or username) is missing. \(openApp)")
}

/// Combines the config file, the token store and (optionally) environment
/// variables into effective settings.
///
/// Environment variables are an advanced alternative to the app, mainly for
/// headless use. When `JIRA_URL` is set, connection details come entirely
/// from the environment. Supported variables:
///
/// | Variable | Meaning |
/// |---|---|
/// | `JIRA_URL` | Jira base URL |
/// | `JIRA_EMAIL` / `JIRA_USERNAME` | Email (Cloud) or username (basic auth) |
/// | `JIRA_API_TOKEN` | API token (basic auth) |
/// | `JIRA_PERSONAL_TOKEN` | Server/DC personal access token (bearer auth) |
/// | `JIRA_DEPLOYMENT` | `cloud` or `datacenter` (guessed from the URL if absent) |
/// | `JIRA_ACCESS_MODE` | `read-only` (default) or `read-write` |
/// | `JIRA_READ_ONLY` | `true`/`false`; used when `JIRA_ACCESS_MODE` is not set |
/// | `JIRA_ALLOW_DELETE` | `true` to allow deleting issues (needs read-write) |
///
/// Without those access variables, the access level in `config.json` is
/// capped at the level confirmed in the app (see `AccessGrant`). When set,
/// the access variables are authoritative: they are the documented headless
/// setup, and whoever can set the server's environment controls it anyway.
/// `Diagnostics` reports when they override the saved setting.
public struct SettingsResolver: Sendable {
    public let configStore: ConfigStore
    public let tokenStore: TokenStore
    public let environment: [String: String]

    public init(
        configStore: ConfigStore = ConfigStore(),
        tokenStore: TokenStore = DefaultTokenStore.make(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.configStore = configStore
        self.tokenStore = tokenStore
        self.environment = environment
    }

    private func env(_ key: String) -> String? {
        guard let v = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return nil }
        return v
    }

    /// `JIRA_ACCESS_MODE`, or else `JIRA_READ_ONLY`, if set to something usable.
    private func environmentAccessMode() -> (mode: AccessMode, variable: String)? {
        if let mode = env("JIRA_ACCESS_MODE")?.lowercased() {
            let value: AccessMode = mode.replacingOccurrences(of: "_", with: "-") == "read-write" ? .readWrite : .readOnly
            return (mode: value, variable: "JIRA_ACCESS_MODE")
        }
        if let ro = env("JIRA_READ_ONLY").flatMap({ JSONValue.string($0).boolValue }) {
            let value: AccessMode = ro ? .readOnly : .readWrite
            return (mode: value, variable: "JIRA_READ_ONLY")
        }
        return nil
    }

    private func environmentAllowDelete() -> Bool? {
        env("JIRA_ALLOW_DELETE").flatMap { JSONValue.string($0).boolValue }
    }

    /// Names of the environment variables currently overriding the access
    /// level saved in the app (empty if none).
    public func accessEnvironmentOverrides() -> [String] {
        var names: [String] = []
        if let mode = environmentAccessMode() { names.append(mode.variable) }
        if environmentAllowDelete() != nil { names.append("JIRA_ALLOW_DELETE") }
        return names
    }

    /// The saved config with environment overrides applied, its access level
    /// capped at the confirmed grant. Never throws: an unreadable file or
    /// grant yields defaults (which are read-only).
    public func effectiveConfig() -> AppConfig {
        resolve(verified: true)
    }

    /// Non-nil when the saved settings ask for more access than has been
    /// confirmed in the app, so less is in effect.
    public func accessLimitedByGrant() -> (requested: AccessGrant, allowed: AccessGrant)? {
        let allowed = AccessGrant(config: resolve(verified: true))
        let requested = AccessGrant(config: resolve(verified: false))
        guard requested > allowed else { return nil }
        return (requested: requested, allowed: allowed)
    }

    private func resolve(verified: Bool) -> AppConfig {
        let loaded: AppConfig?
        if verified {
            loaded = try? configStore.load()
        } else {
            loaded = try? configStore.loadUnverified()
        }
        var config = loaded ?? AppConfig()

        if let url = env("JIRA_URL") {
            config.jiraURL = url
            let personal = env("JIRA_PERSONAL_TOKEN")
            config.authMethod = personal != nil && env("JIRA_API_TOKEN") == nil ? .bearer : .basic
            config.username = env("JIRA_EMAIL") ?? env("JIRA_USERNAME") ?? ""
            if let d = env("JIRA_DEPLOYMENT")?.lowercased() {
                config.deployment = d.hasPrefix("cloud") ? .cloud : .dataCenter
            } else if let normalized = try? JiraURL.normalize(url) {
                config.deployment = JiraURL.guessDeployment(for: normalized)
            }
        }
        if let mode = environmentAccessMode() {
            config.accessMode = mode.mode
        }
        if let del = environmentAllowDelete() {
            config.allowDelete = del
        }
        return config
    }

    public func policy() -> AccessPolicy { effectiveConfig().policy }

    /// Resolves full connection settings, or explains what is missing in
    /// language a non-technical user can act on.
    public func connection() throws -> ConnectionSettings {
        let config = effectiveConfig()
        guard !config.jiraURL.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw ConfigurationError.notConfigured
        }
        let url: URL
        do {
            url = try JiraURL.normalize(config.jiraURL)
        } catch {
            throw ConfigurationError("The saved Jira address is not valid: \(error.localizedDescription) \(ConfigurationError.openApp)")
        }

        let token: String?
        if env("JIRA_URL") != nil {
            token = env("JIRA_API_TOKEN") ?? env("JIRA_PERSONAL_TOKEN")
        } else {
            do {
                token = try tokenStore.readToken()
            } catch {
                throw ConfigurationError(error.localizedDescription)
            }
        }
        guard let token, !token.isEmpty else { throw ConfigurationError.missingToken }
        if config.authMethod == .basic && config.username.trimmingCharacters(in: .whitespaces).isEmpty {
            throw ConfigurationError.missingUsername
        }
        return ConnectionSettings(
            baseURL: url, deployment: config.deployment, authMethod: config.authMethod,
            username: config.username.trimmingCharacters(in: .whitespaces),
            token: token.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
