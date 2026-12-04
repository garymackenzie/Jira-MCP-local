#if os(macOS)
    import AppKit
    import Foundation
    import JiraMCPCore
    import SwiftUI

    /// The beat of the menu bar icon's pulse. Kept apart from
    /// `ActivityMonitor` so that only the icon redraws on each beat, not the
    /// menu.
    @MainActor
    final class PulseClock: ObservableObject {
        /// How visible the icon is at each beat.
        static let levels: [CGFloat] = [1.0, 0.7, 0.4, 0.7]
        @Published fileprivate(set) var beat = 0
        var level: CGFloat { Self.levels[beat % Self.levels.count] }
    }

    /// Watches the record of tool calls the MCP server keeps (the server is a
    /// separate process started by Claude) and says whether Claude has used
    /// Jira in the last couple of minutes.
    @MainActor
    final class ActivityMonitor: ObservableObject {
        static let shared = ActivityMonitor()

        @Published private(set) var entries: [ActivityEntry] = []
        @Published private(set) var inUse = false
        let pulse = PulseClock()

        private let log = ActivityLog()
        private var lastModified: Date?
        private var loop: Task<Void, Never>?

        private init() {}

        func start() {
            guard loop == nil else { return }
            loop = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    self.refresh()
                    if self.inUse {
                        // Pulse for a few seconds, then look at the file again.
                        for _ in 0..<5 {
                            try? await Task.sleep(nanoseconds: 600_000_000)
                            self.pulse.beat = (self.pulse.beat + 1) % PulseClock.levels.count
                        }
                    } else {
                        if self.pulse.beat != 0 { self.pulse.beat = 0 }
                        try? await Task.sleep(nanoseconds: 3_000_000_000)
                    }
                }
            }
        }

        /// Reads the file only when it has changed; otherwise this is one
        /// file-status check.
        private func refresh() {
            let modified = (try? FileManager.default.attributesOfItem(atPath: log.fileURL.path))?[.modificationDate] as? Date
            if modified != lastModified {
                lastModified = modified
                let latest = log.entries()
                if latest != entries { entries = latest }
            }
            let active = ActivityLog.isInUse(entries)
            if active != inUse { inUse = active }
        }

        // MARK: - Text for the menu

        private static let dayAndTime: DateFormatter = {
            let formatter = DateFormatter()
            formatter.dateStyle = .medium
            formatter.timeStyle = .short
            formatter.doesRelativeDateFormatting = true  // "Today", "Yesterday"
            return formatter
        }()

        private static let dayAndSeconds: DateFormatter = {
            let formatter = DateFormatter()
            formatter.dateStyle = .short
            formatter.timeStyle = .medium
            formatter.doesRelativeDateFormatting = true
            return formatter
        }()

        var lastRequestTitle: String {
            guard let latest = entries.first else { return "No requests from Claude yet" }
            return "Last request: \(Self.dayAndTime.string(from: latest.at))"
        }

        static func title(for entry: ActivityEntry) -> String {
            "\(dayAndSeconds.string(from: entry.at))  \(entry.tool)\(entry.ok ? "" : "  (failed)")"
        }
    }

    /// The menu bar icon. While Claude is using Jira it fades in and out.
    struct MenuBarIcon: View {
        @ObservedObject var model: AppModel
        @ObservedObject var activity: ActivityMonitor
        @ObservedObject var pulse: PulseClock

        var body: some View {
            if activity.inUse, let image = Self.symbol(model.menuBarSymbol, level: pulse.level) {
                Image(nsImage: image)
                    .accessibilityLabel("Jira MCP, in use")
            } else {
                Image(systemName: model.menuBarSymbol)
                    .accessibilityLabel("Jira MCP")
            }
        }

        /// The symbol drawn at `level` opacity, as a template image so macOS
        /// still colours it for light and dark menu bars.
        static func symbol(_ name: String, level: CGFloat) -> NSImage? {
            let configuration = NSImage.SymbolConfiguration(pointSize: 16, weight: .regular)
            guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(configuration)
            else { return nil }
            let image = NSImage(size: base.size, flipped: false) { rect in
                base.draw(in: rect, from: .zero, operation: .sourceOver, fraction: level)
                return true
            }
            image.isTemplate = true
            return image
        }
    }
#endif
