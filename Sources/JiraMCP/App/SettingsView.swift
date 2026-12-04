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

        private var normalizedURL: URL? { try? JiraURL.normalize(form.url) }

        private var draft: AppConfig {
            AppConfig(
                jiraURL: form.url, deployment: form.deployment,
                authMethod: form.deployment == .cloud ? .basic : form.authMethod,
                username: form.username, accessMode: form.accessMode,
                allowDelete: form.accessMode == .readWrite && form.allowDelete)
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
            .onChange(of: form.url) { newValue in
                guard !form.deploymentChosenByUser, let u = try? JiraURL.normalize(newValue) else { return }
                form.deployment = JiraURL.guessDeployment(for: u)
            }
        }

        // MARK: - Sections

        private var siteSection: some View {
            Section {
                TextField("Jira address", text: $form.url, prompt: Text("https://your-company.atlassian.net"))
                    .disableAutocorrection(true)
                Picker("Jira type", selection: Binding(get: { form.deployment }, set: { form.deployment = $0; form.deploymentChosenByUser = true })) {
                    Text("Cloud").tag(Deployment.cloud)
                    Text("Server / Data Center").tag(Deployment.dataCenter)
                }
                .pickerStyle(.segmented)
            } header: {
                Text("1. Your Jira site")
            } footer: {
                Text(form.deployment == .cloud
                    ? "Jira Cloud addresses end in .atlassian.net. You can paste the address of any Jira page."
                    : "Your company's own Jira server, e.g. https://jira.example.com.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }

        @ViewBuilder
        private var signInSection: some View {
            Section {
                if form.deployment == .cloud {
                    TextField("Email", text: $form.username, prompt: Text("you@example.com"))
                        .textContentType(.username)
                        .disableAutocorrection(true)
                } else {
                    Picker("Sign in with", selection: $form.authMethod) {
                        Text("Personal access token").tag(AuthMethod.bearer)
                        Text("Username + password").tag(AuthMethod.basic)
                    }
                    if form.authMethod == .basic {
                        TextField("Username", text: $form.username)
                            .textContentType(.username)
                            .disableAutocorrection(true)
                    }
                }
                SecureField(
                    tokenLabel, text: $form.token,
                    prompt: Text(model.hasToken ? "Saved in Keychain — leave empty to keep it" : "Paste it here"))
                HStack {
                    Button(form.deployment == .cloud ? "Create an API Token…" : "Create a Personal Access Token…") {
                        NSWorkspace.shared.open(JiraURL.tokenCreationPage(for: normalizedURL, deployment: form.deployment))
                    }
                    .disabled(form.deployment == .dataCenter && normalizedURL == nil)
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
            if form.deployment == .cloud { return "API token" }
            return form.authMethod == .bearer ? "Personal access token" : "Password"
        }

        private var signInHelp: String {
            if form.deployment == .cloud {
                return "Click “Create an API Token…”, choose “Create API token” (not the “with scopes” option), give it a name, then copy it and paste it above. Use the email address you log in to Jira with. The token is stored securely in your macOS Keychain."
            }
            if form.authMethod == .bearer {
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
                    .disabled(form.accessMode == .readOnly)
            } header: {
                Text("3. What Claude may do")
            } footer: {
                Text(form.accessMode == .readOnly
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
                    .disabled(form.busy)
                Button("Save") { Task { await saveAndTest() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(form.busy)
            }
        }

        @ViewBuilder
        private var statusView: some View {
            if form.busy {
                ProgressView().controlSize(.small)
                Text("Checking…").foregroundStyle(.secondary)
            } else {
                switch form.status ?? .unknown {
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
            form.busy = true
            form.status = await model.test(draft, token: form.token)
            form.busy = false
        }

        private func saveAndTest() async {
            do {
                try model.save(draft, token: form.token)
            } catch AppModel.SaveError.cancelled {
                // The user declined a confirmation (e.g. plain http://): keep the form as is.
                return
            } catch {
                form.status = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
                return
            }
            form.token = ""
            form.busy = true
            let result = await model.test(model.config, token: nil)
            form.status = result
            form.busy = false
            // `result` is a test of exactly the saved settings: reuse it for
            // the menu's connection state rather than asking Jira again.
            model.recordConnectionResult(result)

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
