#if os(macOS)
    import AppKit
    import Foundation
    import JiraMCPCore

    @MainActor
    enum SystemActions {
        // MARK: - Restart Claude Desktop

        static func restartClaudeDesktop() {
            let id = ClaudeIntegration.claudeDesktopBundleIdentifier
            guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return }
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            running.forEach { $0.terminate() }
            Task { @MainActor in
                // Wait up to ~10 s for Claude to quit, then reopen it.
                for _ in 0..<40 {
                    if running.allSatisfy(\.isTerminated) { break }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = true
                NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { _, _ in }
            }
        }

        // MARK: - Move to Applications

        /// Claude remembers the app's path, so it must live somewhere stable.
        /// Offers to move the app if it is running from Downloads, a disk
        /// image or a randomised “App Translocation” path.
        static func offerMoveToApplicationsIfNeeded() {
            let bundleURL = Bundle.main.bundleURL
            let path = bundleURL.path
            guard path.hasSuffix(".app") else { return }  // running from a build folder (development)
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let inApplications = path.hasPrefix("/Applications/") || path.hasPrefix(home + "/Applications/")
            if inApplications && !path.contains("/AppTranslocation/") { return }
            if UserDefaults.standard.bool(forKey: "skipMoveToApplications") { return }

            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Move Jira MCP to your Applications folder?"
            alert.informativeText = "Claude needs Jira MCP to stay in one place. Moving it to Applications now avoids it breaking later if this copy is deleted or moved."
            alert.addButton(withTitle: "Move to Applications")
            alert.addButton(withTitle: "Not Now")
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "Don't ask again"
            let response = alert.runModal()
            if alert.suppressionButton?.state == .on { UserDefaults.standard.set(true, forKey: "skipMoveToApplications") }
            guard response == .alertFirstButtonReturn else { return }

            let fm = FileManager.default
            let candidates = [
                URL(fileURLWithPath: "/Applications", isDirectory: true),
                URL(fileURLWithPath: home + "/Applications", isDirectory: true),
            ]
            for dir in candidates {
                let dest = dir.appendingPathComponent(bundleURL.lastPathComponent)
                do {
                    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                    if fm.fileExists(atPath: dest.path) { try fm.trashItem(at: dest, resultingItemURL: nil) }
                    try fm.copyItem(at: bundleURL, to: dest)
                    relaunch(at: dest)
                    return
                } catch {
                    continue
                }
            }
            let fail = NSAlert()
            fail.messageText = "Couldn't move Jira MCP"
            fail.informativeText = "Please drag Jira MCP into your Applications folder in Finder, then open it from there."
            fail.runModal()
        }

        private static func relaunch(at url: URL) {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, _ in
                DispatchQueue.main.async { NSApp.terminate(nil) }
            }
        }
    }
#endif
