#if os(macOS)
    import AppKit
    import Foundation
    import JiraMCPCore
    import ServiceManagement

    enum ConnectionState: Equatable {
        case notConfigured
        case unknown
        case checking
        case connected(String)
        case failed(String)

        var menuTitle: String {
            switch self {
            case .notConfigured: return "Not set up yet"
            case .unknown: return "Not checked yet"
            case .checking: return "Checking connection…"
            case .connected(let name): return "Connected as \(name)"
            case .failed: return "Can't connect to Jira"
            }
        }
    }

    /// State and actions shared by the menu and the settings window.
    @MainActor
    final class AppModel: ObservableObject {
        static let shared = AppModel()

        @Published private(set) var config: AppConfig
        @Published private(set) var hasToken = false
        @Published private(set) var connection: ConnectionState = .unknown
        @Published private(set) var claudeDesktopStatus: ClaudeIntegration.Status = .notInstalled
        @Published private(set) var launchAtLogin = false
        @Published private(set) var updateState: UpdateState = .idle
        @Published private(set) var checksForUpdates = !UserDefaults.standard.bool(forKey: UpdateDefaults.checksDisabled)
        private var updateCheckLoop: Task<Void, Never>?

        let configStore = ConfigStore()
        let tokenStore: TokenStore = KeychainTokenStore()

        var executablePath: String { CLI.executablePath }

        var isConfigured: Bool {
            !config.jiraURL.isEmpty && hasToken
                && (config.authMethod == .bearer || !config.username.trimmingCharacters(in: .whitespaces).isEmpty)
        }

        var siteHost: String? {
            (try? JiraURL.normalize(config.jiraURL))?.host
        }

        var menuBarSymbol: String {
            guard isConfigured else { return "exclamationmark.triangle" }
            if case .failed = connection { return "exclamationmark.triangle" }
            return config.accessMode == .readOnly ? "ticket" : "ticket.fill"
        }

        private init() {
            config = ((try? configStore.load()) ?? nil) ?? AppConfig()
        }

        // MARK: - Lifecycle

        func start() {
            reload()
            if isConfigured { Task { await refreshConnection() } }
            finishUpdateIfJustInstalled()
            startUpdateChecks()
        }

        func reload() {
            config = ((try? configStore.load()) ?? nil) ?? AppConfig()
            // Reading the token here (rather than first in the server) means
            // that if macOS asks for Keychain permission after an update, it
            // asks while the user is looking at the app.
            hasToken = ((try? tokenStore.readToken()) ?? nil)?.isEmpty == false
            claudeDesktopStatus = ClaudeIntegration.desktopStatus(executablePath: executablePath)
            launchAtLogin = SMAppService.mainApp.status == .enabled
            if !isConfigured { connection = .notConfigured }
        }

        // MARK: - Settings

        enum SaveError: LocalizedError {
            case message(String)
            /// The user declined a confirmation; nothing was saved.
            case cancelled
            var errorDescription: String? {
                switch self {
                case .message(let m): return m
                case .cancelled: return "Not saved."
                }
            }
        }

        static let changedSiteNeedsToken =
            "You changed the Jira address — paste the API token again. The saved token is only ever sent to the address it was saved for."

        /// `true` if the saved token may be used with `candidate`: either a new
        /// token was typed, or the candidate is the same site (scheme, host and
        /// port) as the saved settings.
        nonisolated static func mayUseSavedToken(savedURL: String, candidate: URL, typedToken: String) -> Bool {
            !typedToken.isEmpty || SiteSafety.isSameSite(savedURL: savedURL, newURL: candidate)
        }

        /// Validates and saves settings. `token` is nil/empty to keep the saved
        /// one (only allowed while the Jira address stays on the same site).
        /// Throws `SaveError.cancelled` if the user declines a confirmation.
        func save(_ newConfig: AppConfig, token: String?) throws {
            var cfg = newConfig
            let url = try JiraURL.normalize(cfg.jiraURL)
            cfg.jiraURL = url.absoluteString
            cfg.username = cfg.username.trimmingCharacters(in: .whitespacesAndNewlines)
            if cfg.authMethod == .basic && cfg.username.isEmpty {
                throw SaveError.message(cfg.deployment == .cloud
                    ? "Enter the email address you use to log in to Jira."
                    : "Enter your Jira username.")
            }
            let trimmedToken = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if trimmedToken.isEmpty && !hasToken {
                throw SaveError.message("Paste your API token.")
            }
            if trimmedToken.isEmpty && !Self.mayUseSavedToken(savedURL: config.jiraURL, candidate: url, typedToken: trimmedToken) {
                throw SaveError.message(Self.changedSiteNeedsToken)
            }
            // Plain http: ask, unless this exact address was already saved
            // (and so already confirmed).
            if SiteSafety.sendsCredentialsUnencrypted(url) && config.jiraURL != cfg.jiraURL {
                let ok = confirm(
                    title: "Use an unencrypted connection?",
                    message: "\(url.absoluteString) starts with http://, not https://. Your API token or password would be sent over the network unencrypted, where others on the same network could read it.\n\nUse the https:// address if your Jira has one.",
                    confirmTitle: "Use http:// Anyway", destructive: true)
                guard ok else { throw SaveError.cancelled }
            }
            if !cfg.allowDelete || cfg.accessMode == .readOnly { cfg.allowDelete = false }
            try configStore.save(cfg)
            if !trimmedToken.isEmpty { try tokenStore.saveToken(trimmedToken) }
            reload()
        }

        /// Tests settings without saving them.
        func test(_ candidate: AppConfig, token: String?) async -> ConnectionState {
            let url: URL
            do { url = try JiraURL.normalize(candidate.jiraURL) } catch { return .failed(error.localizedDescription) }
            var secret = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if secret.isEmpty {
                // Never send the saved token to a site other than the saved one.
                guard Self.mayUseSavedToken(savedURL: config.jiraURL, candidate: url, typedToken: secret) else {
                    return hasToken ? .failed(Self.changedSiteNeedsToken) : .failed("Paste your API token first.")
                }
                secret = ((try? tokenStore.readToken()) ?? nil) ?? ""
            }
            guard !secret.isEmpty else { return .failed("Paste your API token first.") }
            let settings = ConnectionSettings(
                baseURL: url, deployment: candidate.deployment, authMethod: candidate.authMethod,
                username: candidate.username.trimmingCharacters(in: .whitespaces), token: secret)
            let client = JiraClient(settings: settings, maxAttempts: 1, policy: { .readOnly })
            do {
                let me = try await client.myself()
                let name = me["displayName"]?.stringValue ?? me["name"]?.stringValue ?? "unknown user"
                return .connected(name)
            } catch {
                return .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
        }

        func refreshConnection() async {
            guard isConfigured else {
                connection = .notConfigured
                return
            }
            connection = .checking
            connection = await test(config, token: nil)
        }

        /// Records the outcome of a test of the *saved* settings (e.g. the one
        /// the settings window runs right after saving), so the menu's
        /// connection state is updated without a second request to Jira.
        func recordConnectionResult(_ result: ConnectionState) {
            connection = isConfigured ? result : .notConfigured
        }

        // MARK: - Access level (from the menu)

        func setAccessMode(_ mode: AccessMode) {
            guard mode != config.accessMode else { return }
            if mode == .readWrite {
                let ok = confirm(
                    title: "Allow Claude to make changes in Jira?",
                    message: "Claude will be able to create and edit issues, add comments, change statuses and more, using your Jira account. You can switch back to Read-only at any time.",
                    confirmTitle: "Allow Changes")
                guard ok else { objectWillChange.send(); return }
            }
            var cfg = config
            cfg.accessMode = mode
            if mode == .readOnly { cfg.allowDelete = false }
            persist(cfg)
        }

        func setAllowDelete(_ allow: Bool) {
            guard allow != config.allowDelete else { return }
            if allow {
                let ok = confirm(
                    title: "Allow Claude to delete issues and comments?",
                    message: "Deleted issues and comments cannot be recovered. Only turn this on if you need it.",
                    confirmTitle: "Allow Deleting", destructive: true)
                guard ok else { objectWillChange.send(); return }
            }
            var cfg = config
            cfg.allowDelete = allow && cfg.accessMode == .readWrite
            persist(cfg)
        }

        private func persist(_ cfg: AppConfig) {
            do {
                try configStore.save(cfg)
                config = cfg
            } catch {
                showError("Couldn't save the setting", error)
            }
        }

        // MARK: - Claude integration

        func connectClaudeDesktop() {
            if case .otherCommand(let command) = claudeDesktopStatus, !command.isEmpty {
                let ok = confirm(
                    title: "Replace the existing “jira” server in Claude Desktop?",
                    message: "Claude Desktop already has a server called “jira” that runs:\n\(command)\n\nReplace it with this app?",
                    confirmTitle: "Replace")
                guard ok else { return }
            }
            do {
                try ClaudeIntegration.installInClaudeDesktop(executablePath: executablePath)
                reload()
                offerClaudeRestart(message: "Jira MCP has been added to Claude Desktop. Claude Desktop needs to restart to pick it up.")
            } catch {
                showError("Couldn't update Claude Desktop's settings", error)
            }
        }

        func disconnectClaudeDesktop() {
            do {
                try ClaudeIntegration.uninstallFromClaudeDesktop()
                reload()
                offerClaudeRestart(message: "Jira MCP has been removed from Claude Desktop.")
            } catch {
                showError("Couldn't update Claude Desktop's settings", error)
            }
        }

        func copyClaudeCodeCommand() {
            let command = ClaudeIntegration.claudeCodeCommand(executablePath: executablePath)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
            inform(
                title: "Command copied",
                message: "Paste it into Terminal and press Return to add Jira to Claude Code:\n\n\(command)")
        }

        private func offerClaudeRestart(message: String) {
            let running = !NSRunningApplication.runningApplications(
                withBundleIdentifier: ClaudeIntegration.claudeDesktopBundleIdentifier
            ).isEmpty
            guard running else {
                inform(title: "Done", message: message + " The change applies next time you open Claude.")
                return
            }
            if confirm(title: "Restart Claude Desktop?", message: message, confirmTitle: "Restart Claude", cancelTitle: "Later") {
                SystemActions.restartClaudeDesktop()
            }
        }

        // MARK: - Other actions

        func setLaunchAtLogin(_ enabled: Bool) {
            do {
                if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                showError("Couldn't change the login item", error)
            }
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }

        func runSetupCheck() {
            let path = executablePath
            Task {
                let items = await Diagnostics.run(executablePath: path)
                let problems = items.filter { $0.level == .problem }.count
                inform(
                    title: problems == 0 ? "Everything looks good" : "\(problems) problem(s) found",
                    message: Diagnostics.report(items))
                await refreshConnection()
            }
        }

        func openLogFolder() {
            let dir = AppPaths.logDirectory()
            try? FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            NSWorkspace.shared.open(dir)
        }

        func removeCredentials() {
            guard confirm(
                title: "Remove saved Jira settings?",
                message: "This deletes your Jira token from the Keychain and clears the saved settings. Claude will no longer be able to reach Jira until you set it up again.",
                confirmTitle: "Remove", destructive: true)
            else { return }
            do {
                try tokenStore.deleteToken()
                try configStore.save(AppConfig())
                reload()
            } catch {
                showError("Couldn't remove the settings", error)
            }
        }

        // MARK: - Updates

        enum UpdateState: Equatable {
            case idle
            case checking
            case available(UpdateRelease)
            case installing(UpdateRelease)
        }

        private enum UpdateDefaults {
            static let checksDisabled = "updateChecksDisabled"
            static let lastCheck = "updateLastCheck"
            static let offeredVersion = "updateOfferedVersion"
            static let updatedFrom = "updatedFromVersion"
        }

        /// Looks for a new release once a day while the app is running. Only
        /// the menu bar app does this; the MCP server never does.
        private func startUpdateChecks() {
            guard updateCheckLoop == nil else { return }
            // A development build run from a build folder is never replaced.
            guard Bundle.main.bundleURL.pathExtension == "app" else { return }
            updateCheckLoop = Task { [weak self] in
                // Let the app settle (and any first-run windows appear) first.
                try? await Task.sleep(nanoseconds: 30 * 1_000_000_000)
                while !Task.isCancelled {
                    guard let self else { return }
                    if self.checksForUpdates, self.automaticCheckIsDue() {
                        await self.checkForUpdates(userInitiated: false)
                    }
                    try? await Task.sleep(nanoseconds: 3600 * 1_000_000_000)
                }
            }
        }

        private func automaticCheckIsDue() -> Bool {
            guard let last = UserDefaults.standard.object(forKey: UpdateDefaults.lastCheck) as? Date else { return true }
            let elapsed = Date().timeIntervalSince(last)
            // Also due if the clock went backwards.
            return elapsed >= 24 * 3600 || elapsed < 0
        }

        func setChecksForUpdates(_ enabled: Bool) {
            UserDefaults.standard.set(!enabled, forKey: UpdateDefaults.checksDisabled)
            checksForUpdates = enabled
        }

        /// Asks GitHub for the latest release. An automatic check stays quiet
        /// unless it finds a version it hasn't offered before.
        func checkForUpdates(userInitiated: Bool) async {
            let before = updateState
            switch before {
            case .checking, .installing: return
            case .idle: updateState = .checking
            case .available: break
            }
            do {
                let release = try await UpdateCheck.newerRelease()
                UserDefaults.standard.set(Date(), forKey: UpdateDefaults.lastCheck)
                guard let release else {
                    updateState = .idle
                    if userInitiated {
                        inform(title: "You're up to date", message: "Jira MCP \(JiraMCPVersion.current) is the latest version.")
                    }
                    return
                }
                updateState = .available(release)
                let version = release.version.description
                let alreadyOffered = UserDefaults.standard.string(forKey: UpdateDefaults.offeredVersion) == version
                if userInitiated || !alreadyOffered {
                    UserDefaults.standard.set(version, forKey: UpdateDefaults.offeredVersion)
                    offerUpdate(release)
                }
            } catch {
                if case .checking = updateState { updateState = before }
                if userInitiated { showError("Couldn't check for updates", error) }
            }
        }

        /// Asks before installing; nothing is downloaded until the user agrees.
        func offerUpdate(_ release: UpdateRelease) {
            let ok = confirm(
                title: "Jira MCP \(release.version) is available",
                message: "You have \(JiraMCPVersion.current). Jira MCP will download the update from GitHub, check it, and restart. Your settings and token are kept.\n\nWhat's new: \(release.pageURL.absoluteString)",
                confirmTitle: "Install and Restart", cancelTitle: "Later")
            if ok { installUpdate(release) }
        }

        private func installUpdate(_ release: UpdateRelease) {
            guard case .available = updateState else { return }
            updateState = .installing(release)
            Task {
                do {
                    _ = try AppUpdater.installLocation()
                    let zip = try await AppUpdater.download(release)
                    // Unpacking and checking the signature can take a moment.
                    let installed = try await Task.detached { try AppUpdater.install(release, zip: zip) }.value
                    UserDefaults.standard.set(JiraMCPVersion.current, forKey: UpdateDefaults.updatedFrom)
                    SystemActions.relaunch(at: installed)
                } catch {
                    updateState = .available(release)
                    let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    let open = confirm(
                        title: "Couldn't install the update",
                        message: "\(text)\n\nNothing was changed. You can download Jira MCP \(release.version) yourself instead.",
                        confirmTitle: "Open Download Page", cancelTitle: "Close")
                    if open { NSWorkspace.shared.open(release.pageURL) }
                }
            }
        }

        /// First start after an update: Claude Desktop is still running the
        /// previous version's server until it restarts.
        private func finishUpdateIfJustInstalled() {
            let defaults = UserDefaults.standard
            guard let previous = defaults.string(forKey: UpdateDefaults.updatedFrom) else { return }
            defaults.removeObject(forKey: UpdateDefaults.updatedFrom)
            guard previous != JiraMCPVersion.current, claudeDesktopStatus == .installed else { return }
            offerClaudeRestart(
                message: "Jira MCP was updated to \(JiraMCPVersion.current). Claude Desktop keeps using the previous version until it restarts.")
        }

        // MARK: - Alerts

        func confirm(
            title: String, message: String, confirmTitle: String, cancelTitle: String = "Cancel", destructive: Bool = false
        ) -> Bool {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = message
            alert.alertStyle = destructive ? .critical : .informational
            let button = alert.addButton(withTitle: confirmTitle)
            if destructive { button.hasDestructiveAction = true }
            alert.addButton(withTitle: cancelTitle)
            return alert.runModal() == .alertFirstButtonReturn
        }

        func inform(title: String, message: String) {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = message
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }

        func showError(_ title: String, _ error: Error) {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            alert.alertStyle = .warning
            alert.runModal()
        }
    }
#endif
