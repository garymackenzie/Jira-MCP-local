import Foundation

/// Minimal logger. MCP stdio servers must never write anything but protocol
/// messages to stdout, so logs go to stderr (which Claude Desktop captures in
/// `~/Library/Logs/Claude/mcp-server-jira.log`) and to our own log file.
///
/// Secrets are never logged: callers log methods and paths, not headers or
/// bodies.
public final class Log: @unchecked Sendable {
    public enum Level: String { case debug = "DEBUG", info = "INFO", warning = "WARN", error = "ERROR" }

    public static let shared = Log()

    private let queue = DispatchQueue(label: "jira-mcp.log")
    private var fileHandle: FileHandle?
    public var debugEnabled = ProcessInfo.processInfo.environment["JIRA_MCP_DEBUG"] != nil
    public var writesToStderr = true
    private static let maxFileSize: UInt64 = 2 * 1024 * 1024

    private init() {}

    /// Starts writing to `~/Library/Logs/JiraMCP/server.log` (rotated at 2 MB).
    public func enableFileLogging(at url: URL = AppPaths.serverLogFile()) {
        queue.sync {
            let fm = FileManager.default
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? UInt64, size > Self.maxFileSize {
                let old = url.appendingPathExtension("1")
                try? fm.removeItem(at: old)
                try? fm.moveItem(at: url, to: old)
            }
            if !fm.fileExists(atPath: url.path) {
                fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            fileHandle = try? FileHandle(forWritingTo: url)
            _ = try? fileHandle?.seekToEnd()
        }
    }

    public func log(_ level: Level, _ message: @autoclosure () -> String) {
        if level == .debug && !debugEnabled { return }
        let line = "\(Self.timestamp()) [\(level.rawValue)] \(message())\n"
        let data = Data(line.utf8)
        queue.async { [writesToStderr, fileHandle] in
            if writesToStderr { FileHandle.standardError.write(data) }
            fileHandle?.write(data)
        }
    }

    public func debug(_ m: @autoclosure () -> String) { log(.debug, m()) }
    public func info(_ m: @autoclosure () -> String) { log(.info, m()) }
    public func warning(_ m: @autoclosure () -> String) { log(.warning, m()) }
    public func error(_ m: @autoclosure () -> String) { log(.error, m()) }

    public func flush() { queue.sync {} }

    private static func timestamp() -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: Date())
    }
}
