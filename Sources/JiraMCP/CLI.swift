import Foundation
import JiraMCPCore

enum CLI {
    static var executablePath: String {
        let path = Bundle.main.executableURL?.resolvingSymlinksInPath().path ?? CommandLine.arguments[0]
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }

    static let usage = """
        Jira MCP \(JiraMCPVersion.current) — connect Claude to Jira.

        Usage:
          JiraMCP            Open the menu bar app (macOS) to configure Jira MCP.
          JiraMCP mcp        Run the MCP server over stdio (this is what Claude runs).
          JiraMCP doctor     Check the configuration and connection, and print a report.
          JiraMCP setup      Configure from the terminal instead of the app.
          JiraMCP --version  Print the version.

        Settings file: \(AppPaths.configFile().path)
        Server log:    \(AppPaths.serverLogFile().path)
        """

    /// Runs an async block from synchronous code.
    static func runBlocking<T>(_ body: @escaping @Sendable () async -> T) -> T {
        let box = ResultBox<T>()
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            box.value = await body()
            semaphore.signal()
        }
        semaphore.wait()
        return box.value!
    }

    // MARK: - doctor

    static func doctor() -> Int32 {
        print("Jira MCP \(JiraMCPVersion.current) — setup check\n")
        print("Settings file: \(AppPaths.configFile().path)")
        print("Server log:    \(AppPaths.serverLogFile().path)\n")
        let path = executablePath
        let items = runBlocking { await Diagnostics.run(executablePath: path) }
        print(Diagnostics.report(items))
        #if os(macOS)
            print("\nClaude Code setup command:\n  \(ClaudeIntegration.claudeCodeCommand(executablePath: path))")
        #endif
        let problems = items.filter { $0.level == .problem }.count
        print(problems == 0 ? "\nEverything looks good." : "\n\(problems) problem(s) found.")
        return problems == 0 ? 0 : 1
    }

    // MARK: - setup (terminal)

    static func prompt(_ question: String, default def: String? = nil, secret: Bool = false) -> String {
        let suffix = def.map { $0.isEmpty ? "" : " [\($0)]" } ?? ""
        if secret {
            let value = String(cString: getpass("\(question): "))
            return value.isEmpty ? (def ?? "") : value
        }
        print("\(question)\(suffix): ", terminator: "")
        let value = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? (def ?? "") : value
    }

    static func setup() -> Int32 {
        let store = ConfigStore()
        let tokens = DefaultTokenStore.make()
        var config = ((try? store.load()) ?? nil) ?? AppConfig()

        print("Jira MCP setup. Press Enter to keep the value in [brackets].\n")
        let rawURL = prompt("Jira address (e.g. https://your-company.atlassian.net)", default: config.jiraURL)
        guard let url = try? JiraURL.normalize(rawURL) else {
            print("That doesn't look like a valid address.")
            return 1
        }
        config.jiraURL = url.absoluteString
        config.deployment = JiraURL.guessDeployment(for: url)
        print("Detected: \(config.deployment.displayName)")

        if config.deployment == .cloud {
            config.authMethod = .basic
            config.username = prompt("Atlassian account email", default: config.username)
            print("Create an API token at \(JiraURL.tokenCreationPage(for: url, deployment: .cloud).absoluteString)")
        } else {
            let usePAT = prompt("Use a personal access token? (y/n)", default: config.authMethod == .basic && !config.username.isEmpty ? "n" : "y")
            config.authMethod = usePAT.lowercased().hasPrefix("y") ? .bearer : .basic
            if config.authMethod == .basic {
                config.username = prompt("Jira username", default: config.username)
            } else {
                print("Create a token at \(JiraURL.tokenCreationPage(for: url, deployment: .dataCenter).absoluteString)")
            }
        }
        let token = prompt("API token (input hidden; Enter keeps the saved one)", secret: true)
        let write = prompt("Allow Claude to make changes in Jira? (y/n)", default: config.accessMode == .readWrite ? "y" : "n")
        config.accessMode = write.lowercased().hasPrefix("y") ? .readWrite : .readOnly
        if config.accessMode == .readWrite {
            let del = prompt("Also allow deleting issues and comments? (y/n)", default: config.allowDelete ? "y" : "n")
            config.allowDelete = del.lowercased().hasPrefix("y")
        } else {
            config.allowDelete = false
        }

        do {
            try store.save(config)
            if !token.isEmpty { try tokens.saveToken(token.trimmingCharacters(in: .whitespacesAndNewlines)) }
        } catch {
            print("Could not save settings: \(error.localizedDescription)")
            return 1
        }
        print("\nSaved. Checking the connection…\n")
        return doctor()
    }
}

/// Holds the result of an async computation for `CLI.runBlocking`.
final class ResultBox<T>: @unchecked Sendable {
    var value: T?
}
