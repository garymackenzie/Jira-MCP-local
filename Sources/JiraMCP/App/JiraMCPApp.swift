#if os(macOS)
    import AppKit
    import JiraMCPCore
    import SwiftUI

    /// The menu bar app. It only manages settings: Claude starts the MCP
    /// server itself, so this app doesn't need to be running for Jira to work.
    struct JiraMCPApp: App {
        @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
        // A shared singleton, so @ObservedObject is enough (and avoids SwiftUI
        // wrappers that need Xcode-only macro plugins in newer SDKs).
        @ObservedObject private var model = AppModel.shared

        var body: some Scene {
            MenuBarExtra {
                MenuContent(model: model, activity: ActivityMonitor.shared)
            } label: {
                MenuBarIcon(model: model, activity: ActivityMonitor.shared, pulse: ActivityMonitor.shared.pulse)
            }
            .menuBarExtraStyle(.menu)
        }
    }

    final class AppDelegate: NSObject, NSApplicationDelegate {
        func applicationDidFinishLaunching(_ notification: Notification) {
            Task { @MainActor in
                SystemActions.offerMoveToApplicationsIfNeeded()
                let model = AppModel.shared
                model.start()
                ActivityMonitor.shared.start()
                if !model.isConfigured {
                    SettingsWindowController.shared.show(model: model)
                }
            }
        }

        /// Opening the app again (e.g. from Finder or Spotlight) shows Settings,
        /// so users who can't find the menu bar icon still get somewhere.
        func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
            Task { @MainActor in SettingsWindowController.shared.show(model: AppModel.shared) }
            return true
        }
    }

    struct MenuContent: View {
        @ObservedObject var model: AppModel
        @ObservedObject var activity: ActivityMonitor

        var body: some View {
            Text(model.connection.menuTitle)
            if let host = model.siteHost {
                Text(host)
            }
            Text(activity.lastRequestTitle)
            if !activity.entries.isEmpty {
                Menu("Recent Requests") {
                    ForEach(Array(activity.entries.enumerated()), id: \.offset) { _, entry in
                        Text(ActivityMonitor.title(for: entry))
                    }
                }
            }

            Divider()

            Picker(
                "Access",
                selection: Binding(get: { model.config.accessMode }, set: { model.setAccessMode($0) })
            ) {
                Text("Read-only").tag(AccessMode.readOnly)
                Text("Read & write").tag(AccessMode.readWrite)
            }
            .pickerStyle(.inline)

            Toggle(
                "Allow deleting",
                isOn: Binding(get: { model.config.effectiveAllowDelete }, set: { model.setAllowDelete($0) })
            )
            .disabled(model.config.accessMode == .readOnly)

            Divider()

            Button("Settings…") {
                SettingsWindowController.shared.show(model: model)
            }
            .keyboardShortcut(",")

            switch model.claudeDesktopStatus {
            case .installed:
                Button("Connected to Claude Desktop ✓ — Remove…") { model.disconnectClaudeDesktop() }
            case .otherCommand:
                Button("Fix Claude Desktop Connection…") { model.connectClaudeDesktop() }
            default:
                Button("Connect to Claude Desktop…") { model.connectClaudeDesktop() }
            }
            Button("Copy Claude Code Setup Command") { model.copyClaudeCodeCommand() }

            Divider()

            Button("Check Setup…") { model.runSetupCheck() }
            Button("Open Log Folder") { model.openLogFolder() }
            Toggle("Open at Login", isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))

            Divider()

            Text("Jira MCP \(JiraMCPVersion.current)")
            switch model.updateState {
            case .idle:
                Button("Check for Updates…") { Task { await model.checkForUpdates(userInitiated: true) } }
            case .checking:
                Text("Checking for updates…")
            case .available(let release):
                Button("Install Update \(release.version.description)…") { model.offerUpdate(release) }
            case .installing(let release):
                Text("Installing \(release.version.description)…")
            }
            Toggle(
                "Check for Updates Automatically",
                isOn: Binding(get: { model.checksForUpdates }, set: { model.setChecksForUpdates($0) }))
            Button("Quit Jira MCP") { NSApp.terminate(nil) }
                .keyboardShortcut("q")
        }
    }

    @MainActor
    final class SettingsWindowController: NSObject, NSWindowDelegate {
        static let shared = SettingsWindowController()
        private var window: NSWindow?

        func show(model: AppModel) {
            model.reload()
            let hosting = NSHostingController(rootView: SettingsView(model: model, form: SettingsDraft(config: model.config)))
            if let window {
                window.contentViewController = hosting
            } else {
                let window = NSWindow(contentViewController: hosting)
                window.title = "Jira MCP Settings"
                window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
                window.isReleasedWhenClosed = false
                window.delegate = self
                // Size to fit the screen (the form scrolls), then centre.
                let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.size ?? NSSize(width: 800, height: 800)
                window.setContentSize(NSSize(width: 580, height: min(700, visible.height - 60)))
                window.center()
                self.window = window
            }
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKeyAndOrderFront(nil)
        }

        func close() {
            window?.close()
        }
    }
#endif
