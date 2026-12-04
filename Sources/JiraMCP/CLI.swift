import Foundation
import JiraMCPCore

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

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
            let value = (readSecretLine(prompt: "\(question): ") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? (def ?? "") : value
        }
        print("\(question)\(suffix): ", terminator: "")
        let value = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? (def ?? "") : value
    }

    /// Reads one line without echoing it. Replaces `getpass()`, which stops at
    /// 128 characters on macOS (Atlassian Cloud API tokens are longer).
    ///
    /// Turns off terminal echo with termios and reads with `readLine()`, so
    /// the line length is limited only by the terminal's line buffer (1024+
    /// bytes). The previous terminal state is restored afterwards, and also
    /// if the user presses Ctrl-C. When stdin is not a terminal (piped input)
    /// the line is read as is.
    static func readSecretLine(prompt: String) -> String? {
        print(prompt, terminator: "")
        fflush(stdout)
        guard isatty(STDIN_FILENO) == 1 else { return readLine(strippingNewline: true) }

        var original = termios()
        guard tcgetattr(STDIN_FILENO, &original) == 0 else { return readLine(strippingNewline: true) }
        var hidden = original
        hidden.c_lflag &= ~tcflag_t(ECHO)
        hidden.c_lflag |= tcflag_t(ICANON)

        savedTerminalState = original
        let previousInt = signal(SIGINT, restoreTerminalAndReraise)
        let previousTerm = signal(SIGTERM, restoreTerminalAndReraise)
        defer {
            _ = tcsetattr(STDIN_FILENO, TCSANOW, &original)
            _ = signal(SIGINT, previousInt)
            _ = signal(SIGTERM, previousTerm)
            // Echo was off, so the user's Return was not shown.
            print("")
        }
        guard tcsetattr(STDIN_FILENO, TCSANOW, &hidden) == 0 else { return readLine(strippingNewline: true) }
        return readLine(strippingNewline: true)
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
        if SiteSafety.sendsCredentialsUnencrypted(url) {
            print("""

                Warning: \(url.absoluteString) uses http://, not https://. Your token or password
                would be sent over the network unencrypted, where others on the network could read it.
                """)
            let goOn = prompt("Use this unencrypted address anyway? (y/n)", default: "n")
            guard goOn.lowercased().hasPrefix("y") else {
                print("Not saved. Use the https:// address of your Jira site.")
                return 1
            }
        }
        // A saved token must never be sent to a different site.
        let siteChanged = !SiteSafety.isSameSite(savedURL: config.jiraURL, newURL: url)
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
        let hasSavedToken = ((try? tokens.readToken()) ?? nil)?.isEmpty == false
        let keepsSaved = hasSavedToken && !siteChanged
        let token = prompt(
            keepsSaved ? "API token (input hidden; Enter keeps the saved one)" : "API token (input hidden)", secret: true)
        if token.isEmpty && hasSavedToken && siteChanged {
            // Keeping the saved token would send it to the new address.
            print("You changed the Jira address, so the saved token won't be used for it. Nothing was saved; run setup again and paste the API token for the new address.")
            return 1
        }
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

/// Checks that keep credentials from going somewhere the user didn't intend.
/// Shared by the terminal setup and the menu bar app.
enum SiteSafety {
    /// `true` for loopback hosts, where plain http never leaves the machine.
    static func isLoopback(host: String?) -> Bool {
        guard var h = host?.lowercased() else { return false }
        if h.hasPrefix("[") && h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
        return h == "localhost" || h == "127.0.0.1" || h == "::1"
    }

    /// `true` if credentials sent to `url` would cross the network unencrypted.
    static func sendsCredentialsUnencrypted(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "http" && !isLoopback(host: url.host)
    }

    /// Scheme, host and port (with the scheme's default port filled in).
    static func origin(of url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        let port = url.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : -1)
        return "\(scheme)://\(host):\(port)"
    }

    /// `true` if a token saved for `savedURL` may be used with `newURL`:
    /// both normalise to the same scheme, host and port. An empty or invalid
    /// saved address counts as a different site.
    static func isSameSite(savedURL: String, newURL: URL) -> Bool {
        guard let saved = try? JiraURL.normalize(savedURL),
            let a = origin(of: saved), let b = origin(of: newURL)
        else { return false }
        return a == b
    }
}

/// Terminal state to restore if setup is interrupted while echo is off.
/// Only written before the signal handlers are installed.
private var savedTerminalState = termios()

/// Signal handler for `CLI.readSecretLine`: turns echo back on, then lets the
/// signal do what it normally does (end the process).
private func restoreTerminalAndReraise(_ sig: Int32) {
    _ = tcsetattr(STDIN_FILENO, TCSANOW, &savedTerminalState)
    _ = signal(sig, SIG_DFL)
    _ = raise(sig)
}

/// Holds the result of an async computation for `CLI.runBlocking`.
final class ResultBox<T>: @unchecked Sendable {
    var value: T?
}
