import Foundation

/// One finished tool call: when, which tool, and whether it worked. Nothing
/// about what was asked or what Jira answered.
public struct ActivityEntry: Codable, Equatable, Sendable {
    public let at: Date
    public let tool: String
    public let ok: Bool

    public init(at: Date, tool: String, ok: Bool) {
        self.at = at
        self.tool = tool
        self.ok = ok
    }
}

/// A short record of the most recent tool calls, shared between the MCP
/// server (which writes it) and the menu bar app (which shows it and pulses
/// its icon while Claude is using Jira).
///
/// It is a small file next to `config.json`, readable only by the user.
/// Recording never fails a tool call: errors are ignored.
public final class ActivityLog: @unchecked Sendable {
    public static let maxEntries = 10
    /// How long after the last call the connector counts as "in use".
    public static let inUseWindow: TimeInterval = 120

    public let fileURL: URL
    private let lock = NSLock()

    public init(fileURL: URL = ActivityLog.defaultFileURL()) {
        self.fileURL = fileURL
    }

    public static func defaultFileURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        AppPaths.configDirectory(environment: environment).appendingPathComponent("activity.json")
    }

    private struct File: Codable {
        var entries: [ActivityEntry]
    }

    /// Adds a finished call, keeping only the newest `maxEntries`.
    public func record(tool: String, ok: Bool, at date: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        var entries = Self.read(fileURL)
        entries.insert(ActivityEntry(at: date, tool: tool, ok: ok), at: 0)
        // Kept in the order the calls finished, newest first.
        entries = Array(entries.prefix(Self.maxEntries))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(File(entries: entries)) else { return }
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try SecureFile.writeAtomically(data, to: fileURL)
        } catch {
            // The activity display is a convenience; never fail a call over it.
        }
    }

    /// The recorded calls, newest first. Empty if there are none or the file
    /// can't be read.
    public func entries() -> [ActivityEntry] {
        lock.lock()
        defer { lock.unlock() }
        return Self.read(fileURL)
    }

    /// `true` if the newest of `entries` finished within `inUseWindow` of `now`.
    public static func isInUse(_ entries: [ActivityEntry], now: Date = Date()) -> Bool {
        guard let latest = entries.first?.at else { return false }
        let age = now.timeIntervalSince(latest)
        // A timestamp slightly in the future (clock adjustment) still counts.
        return age < inUseWindow && age > -inUseWindow
    }

    private static func read(_ url: URL) -> [ActivityEntry] {
        // A valid file is tiny; ignore anything else.
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
            let size = (attributes[.size] as? NSNumber)?.intValue, size <= 64 * 1024,
            let data = try? Data(contentsOf: url)
        else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let file = try? decoder.decode(File.self, from: data) else { return [] }
        return Array(file.entries.prefix(maxEntries))
    }
}
