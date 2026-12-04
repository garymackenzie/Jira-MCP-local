#if os(macOS)
    import AppKit
    import JiraMCPCore
    import SwiftUI

    /// Editable copy of the settings shown in the window.
    ///
    /// Deliberately an `ObservableObject` rather than SwiftUI `@State`: in the
    /// newest macOS SDKs `@State` is implemented as a compiler macro whose
    /// plugin ships only with full Xcode, so `@State` breaks builds that use
    /// just the Command Line Tools.
    @MainActor
    final class SettingsDraft: ObservableObject {
        @Published var url: String
        @Published var deployment: Deployment
        @Published var authMethod: AuthMethod
        @Published var username: String
        @Published var token = ""
        @Published var accessMode: AccessMode
        @Published var allowDelete: Bool
        @Published var deploymentChosenByUser: Bool
        @Published var busy = false
        @Published var status: ConnectionState?

        init(config c: AppConfig) {
            url = c.jiraURL
            deployment = c.deployment
            authMethod = c.authMethod
            username = c.username
            accessMode = c.accessMode
            allowDelete = c.effectiveAllowDelete
            deploymentChosenByUser = !c.jiraURL.isEmpty
        }
    }

    struct SettingsView: View {
        @ObservedObject var model: AppModel
        @ObservedObject var form: SettingsDraft

        init(model: AppModel, form: SettingsDraft) {
            self.model = model
            self.form = form
        }

        private var url: String {
            get { form.url }
            nonmutating set { form.url = newValue }
        }
        private var deployment: Deployment {
            get { form.deployment }
            nonmutating set { form.deployment = newValue }
        }
        private var authMethod: AuthMethod {
            get { form.authMethod }
            nonmutating set { form.authMethod = newValue }
        }
        private var username: String {
            get { form.username }
            nonmutating set { form.username = newValue }
        }
        private var token: String {
            get { form.token }
            nonmutating set { form.token = newValue }
        }
        private var accessMode: AccessMode {
            get { form.accessMode }
            nonmutating set { form.accessMode = newValue }
        }
        private var allowDelete: Bool {
            get { form.allowDelete }
            nonmutating set { form.allowDelete = newValue }
        }
        private var deploymentChosenByUser: Bool {
            get { form.deploymentChosenByUser }
            nonmutating set { form.deploymentChosenByUser = newValue }
        }
        private var busy: Bool {
            get { form.busy }
            nonmutating set { form.busy = newValue }
        }
        private var status: ConnectionState? {
            get { form.status }
            nonmutating set { form.status = newValue }
        }

        private var normalizedURL: URL? { try? JiraURL.normalize(url) }

        private var draft: AppConfig {
            AppConfig(
                jiraURL: url, deployment: deployment,
                authMethod: deployment == .cloud ? .basic : authMethod,
                username: username, accessMode: accessMode,
                allowDelete: accessMode == .readWrite && allowDelete)
        }

        var body: some View {
            VStack(spacing: 0) {
                Form {
                    siteSection
                    signInSection
                    accessSection
                    claudeSection
                }
                .formStyle(.grouped)

                Divider()
                footer
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
            }
            .frame(minWidth: 560, idealWidth: 580, maxWidth: 900, minHeight: 420, idealHeight: 700, maxHeight: .infinity)
            .onChange(of: url) { newValue in
                guard !deploymentChosenByUser, let u = try? JiraURL.normalize(newValue) else { return }
                deployment = JiraURL.guessDeployment(for: u)
            }
        }

        // MARK: - Sections

        private var siteSection: some View {
            Section {
                TextField("Jira address", text: $form.url, prompt: Text("https://your-company.atlassian.net"))
                    .disableAutocorrection(true)
                Picker("Jira type", selection: Binding(get: { deployment }, set: { deployment = $0; deploymentChosenByUser = true })) {
                    Text("Cloud").tag(Deployment.cloud)
                    Text("Server / Data Center").tag(Deployment.dataCenter)
                }
                .pickerStyle(.segmented)
            } header: {
                Text("1. Your Jira site")
            } footer: {
                Text(deployment == .cloud
                    ? "Jira Cloud addresses end in .atlassian.net. You can paste the address of any Jira page."
                    : "Your company's own Jira server, e.g. https://jira.example.com.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }

        @ViewBuilder
        private var signInSection: some View {
            Section {
                if deployment == .cloud {
                    TextField("Email", text: $form.username, prompt: Text("you@example.com"))
                        .textContentType(.username)
                        .disableAutocorrection(true)
                } else {
                    Picker("Sign in with", selection: $form.authMethod) {
                        Text("Personal access token").tag(AuthMethod.bearer)
                        Text("Username + password").tag(AuthMethod.basic)
                    }
                    if authMethod == .basic {
                        TextField("Username", text: $form.username)
                            .textContentType(.username)
                            .disableAutocorrection(true)
                    }
                }
                SecureField(
                    tokenLabel, text: $form.token,
                    prompt: Text(model.hasToken ? "Saved in Keychain — leave empty to keep it" : "Paste it here"))
                HStack {
                    Button(deployment == .cloud ? "Create an API Token…" : "Create a Personal Access Token…") {
                        NSWorkspace.shared.open(JiraURL.tokenCreationPage(for: normalizedURL, deployment: deployment))
                    }
                    .disabled(deployment == .dataCenter && normalizedURL == nil)
                    Spacer()
                    if model.hasToken {
                        Button("Remove Saved Token…") {
                            model.removeCredentials()
                            if !model.hasToken { SettingsWindowController.shared.show(model: model) }
                        }
                    }
                }
            } header: {
                Text("2. Sign in")
            } footer: {
                Text(signInHelp).font(.caption).foregroundStyle(.secondary)
            }
        }

        private var tokenLabel: String {
            if deployment == .cloud { return "API token" }
            return authMethod == .bearer ? "Personal access token" : "Password"
        }

        private var signInHelp: String {
            if deployment == .cloud {
                return "Click “Create an API Token…”, choose “Create API token” (not the “with scopes” option), give it a name, then copy it and paste it above. Use the email address you log in to Jira with. The token is stored securely in your macOS Keychain."
            }
            if authMethod == .bearer {
                return "In Jira, open your profile → Personal Access Tokens → Create token, then paste it above. Personal access tokens need Jira 8.14 or later. The token is stored securely in your macOS Keychain."
            }
            return "Use this only if your Jira doesn't support personal access tokens. The password is stored securely in your macOS Keychain."
        }

        private var accessSection: some View {
            Section {
                Picker("Claude can", selection: $form.accessMode) {
                    Text("Only read (recommended)").tag(AccessMode.readOnly)
                    Text("Read and make changes").tag(AccessMode.readWrite)
                }
                .pickerStyle(.radioGroup)
                Toggle("Also allow deleting issues and comments", isOn: $form.allowDelete)
                    .disabled(accessMode == .readOnly)
            } header: {
                Text("3. What Claude may do")
            } footer: {
                Text(accessMode == .readOnly
                    ? "Claude can search and read anything your account can see, but cannot change anything. You can switch this from the menu bar at any time."
                    : "Claude can create and edit issues, comment, change status, assign and log work as you. Jira's own permissions still apply.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }

        private var claudeSection: some View {
            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Claude Desktop")
                        Text(desktopStatusText).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.claudeDesktopStatus == .installed {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    } else {
                        Button("Connect") { model.connectClaudeDesktop() }
                    }
                }
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Claude Code")
                        Text("Copies a command to paste into Terminal.").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Copy Command") { model.copyClaudeCodeCommand() }
                }
            } header: {
                Text("4. Connect Claude")
            }
        }

        private var desktopStatusText: String {
            switch model.claudeDesktopStatus {
            case .installed: return "Connected"
            case .notInstalled: return "Not connected yet"
            case .otherCommand: return "Points to a different program — click Connect to fix"
            case .unreadable: return "Claude's settings file has an error"
            }
        }

        // MARK: - Footer

        private var footer: some View {
            HStack(alignment: .center, spacing: 10) {
                statusView
                Spacer()
                Button("Test Connection") { Task { await runTest() } }
                    .disabled(busy)
                Button("Save") { Task { await saveAndTest() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy)
            }
        }

        @ViewBuilder
        private var statusView: some View {
            if busy {
                ProgressView().controlSize(.small)
                Text("Checking…").foregroundStyle(.secondary)
            } else {
                switch status ?? .unknown {
                case .connected(let name):
                    Label("Connected as \(name)", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .lineLimit(2)
                case .failed(let message):
                    Label(message, systemImage: "xmark.octagon.fill")
                        .foregroundStyle(.red)
                        .lineLimit(4)
                        .font(.callout)
                        .textSelection(.enabled)
                default:
                    EmptyView()
                }
            }
        }

        // MARK: - Actions

        private func runTest() async {
            busy = true
            status = await model.test(draft, token: token)
            busy = false
        }

        private func saveAndTest() async {
            do {
                try model.save(draft, token: token)
            } catch AppModel.SaveError.cancelled {
                // The user declined a confirmation (e.g. plain http://): keep the form as is.
                return
            } catch {
                status = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
                return
            }
            token = ""
            busy = true
            let result = await model.test(model.config, token: nil)
            status = result
            busy = false
            await model.refreshConnection()

            if case .connected = result, model.claudeDesktopStatus == .notInstalled,
                FileManager.default.fileExists(atPath: ClaudeIntegration.desktopConfigURL().deletingLastPathComponent().path)
            {
                if model.confirm(
                    title: "Connected to Jira! Connect Claude Desktop now?",
                    message: "This adds Jira MCP to Claude Desktop's settings so Claude can use Jira.",
                    confirmTitle: "Connect Claude Desktop", cancelTitle: "Not Now")
                {
                    model.connectClaudeDesktop()
                }
            }
        }
    }
#endif
