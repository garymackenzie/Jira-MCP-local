import Foundation

/// A self-check of the whole setup, shared by `JiraMCP doctor` and the
/// menu bar app's “Check Setup” command.
public enum Diagnostics {
    public struct Item: Equatable, Sendable {
        public enum Level: Sendable { case ok, info, problem }
        public let level: Level
        public let message: String
        public init(_ level: Level, _ message: String) {
            self.level = level
            self.message = message
        }

        public var symbol: String {
            switch level {
            case .ok: return "✅"
            case .info: return "ℹ️"
            case .problem: return "❌"
            }
        }
    }

    public static func run(
        resolver: SettingsResolver = SettingsResolver(),
        transport: HTTPTransport = URLSessionTransport(),
        executablePath: String?
    ) async -> [Item] {
        var items: [Item] = []
        let config = resolver.effectiveConfig()

        if resolver.environment["JIRA_URL"] != nil {
            items.append(Item(.info, "Using JIRA_* environment variables instead of the saved settings"))
        }
        if config.jiraURL.isEmpty {
            items.append(Item(.problem, "No Jira address saved yet. Open Settings… in the Jira MCP menu."))
        } else {
            items.append(Item(.ok, "Jira address: \(config.jiraURL) (\(config.deployment.displayName))"))
        }
        let access = config.accessMode.displayName + (config.effectiveAllowDelete ? ", deleting allowed" : "")
        items.append(Item(.info, "Access: \(access)"))

        do {
            let settings = try resolver.connection()
            items.append(Item(.ok, "Token found (\(settings.authMethod.displayName))"))
            let client = JiraClient(settings: settings, transport: transport, maxAttempts: 1, policy: { .readOnly })
            do {
                let me = try await client.myself()
                let name = me["displayName"]?.stringValue ?? "unknown"
                let email = me["emailAddress"]?.stringValue.map { " <\($0)>" } ?? ""
                items.append(Item(.ok, "Signed in to Jira as \(name)\(email)"))
            } catch {
                items.append(Item(.problem, (error as? LocalizedError)?.errorDescription ?? error.localizedDescription))
            }
        } catch {
            items.append(Item(.problem, (error as? LocalizedError)?.errorDescription ?? error.localizedDescription))
        }

        #if os(macOS)
            if let executablePath {
                switch ClaudeIntegration.desktopStatus(executablePath: executablePath) {
                case .installed:
                    items.append(Item(.ok, "Claude Desktop is connected to this copy of Jira MCP"))
                case .notInstalled:
                    items.append(Item(.info, "Claude Desktop is not connected yet (menu → Connect to Claude Desktop)"))
                case .otherCommand(let command):
                    items.append(Item(.problem, "Claude Desktop's “jira” entry runs something else: \(command). Choose Connect to Claude Desktop to fix it."))
                case .unreadable(let message):
                    items.append(Item(.problem, "Claude Desktop's settings file could not be read: \(message)"))
                }
            }
        #endif
        return items
    }

    public static func report(_ items: [Item]) -> String {
        items.map { "\($0.symbol) \($0.message)" }.joined(separator: "\n")
    }
}
