import Foundation

/// Minimal logger. MCP stdio servers must never write anything but protocol
/// messages to stdout, so logs go to stderr (which Claude Desktop captures in
/// `~/Library/Logs/Claude/mcp-server-jira.log`) and to our own log file.
///
/// Secrets are never logged: callers log methods, paths and coarse reasons,
/// not headers, bodies or user content. As a second line of defence every
/// message is sanitised here (control characters replaced, length capped), so
/// nothing that slips into a message can forge extra log lines.
public final class Log: @unchecked Sendable {
    public enum Level: String { case debug = "DEBUG", info = "INFO", warning = "WARN", error = "ERROR" }

    public static let shared = Log()

    /// Longest message (in Unicode scalars) written to the log; longer ones are cut.
    public static let maxMessageLength = 500

    private static let maxFileSize: UInt64 = 2 * 1024 * 1024

    /// Serialises all output. `fileHandle` and `formatter` are only touched on it.
    private let queue = DispatchQueue(label: "jira-mcp.log")
    private var fileHandle: FileHandle?
    private let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// Protects the two public flags, which may be set from any thread.
    private let stateLock = NSLock()
    private var _debugEnabled = ProcessInfo.processInfo.environment["JIRA_MCP_DEBUG"] != nil
    private var _writesToStderr = true

    public var debugEnabled: Bool {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _debugEnabled
        }
        set {
            stateLock.lock()
            _debugEnabled = newValue
            stateLock.unlock()
        }
    }

    public var writesToStderr: Bool {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _writesToStderr
        }
        set {
            stateLock.lock()
            _writesToStderr = newValue
            stateLock.unlock()
        }
    }

    private init() {}

    /// Starts writing to `~/Library/Logs/JiraMCP/server.log` (rotated at 2 MB).
    /// The directory is private to the user (0700) and the file is 0600, even
    /// if they already existed with looser permissions.
    public func enableFileLogging(at url: URL = AppPaths.serverLogFile()) {
        queue.sync {
            let fm = FileManager.default
            let dir = url.deletingLastPathComponent()
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? UInt64, size > Self.maxFileSize {
                let old = url.appendingPathExtension("1")
                try? fm.removeItem(at: old)
                try? fm.moveItem(at: url, to: old)
            }
            if !fm.fileExists(atPath: url.path) {
                fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            fileHandle = try? FileHandle(forWritingTo: url)
            _ = try? fileHandle?.seekToEnd()
        }
    }

    public func log(_ level: Level, _ message: @autoclosure () -> String) {
        if level == .debug && !debugEnabled { return }
        let text = Self.sanitize(message())
        let date = Date()
        let toStderr = writesToStderr
        queue.async {
            let line = "\(self.formatter.string(from: date)) [\(level.rawValue)] \(text)\n"
            let data = Data(line.utf8)
            // The throwing variant: the old `write(_:)` raises an Objective-C
            // exception (a crash) if stderr is closed or the disk is full.
            if toStderr { try? FileHandle.standardError.write(contentsOf: data) }
            try? self.fileHandle?.write(contentsOf: data)
        }
    }

    public func debug(_ m: @autoclosure () -> String) { log(.debug, m()) }
    public func info(_ m: @autoclosure () -> String) { log(.info, m()) }
    public func warning(_ m: @autoclosure () -> String) { log(.warning, m()) }
    public func error(_ m: @autoclosure () -> String) { log(.error, m()) }

    public func flush() { queue.sync {} }

    // MARK: - Sanitising

    /// Makes `message` safe to write as a single log line: control characters
    /// (including CR/LF, tabs, DEL, C1 controls, Unicode line/paragraph
    /// separators and bidirectional overrides) become spaces, and the result is
    /// cut to `maxLength` Unicode scalars, with "…" marking a cut.
    static func sanitize(_ message: String, maxLength: Int = Log.maxMessageLength) -> String {
        var out = String.UnicodeScalarView()
        var count = 0
        for scalar in message.unicodeScalars {
            if count >= maxLength {
                out.append("…")
                return String(out)
            }
            out.append(isUnsafe(scalar) ? " " : scalar)
            count += 1
        }
        return String(out)
    }

    private static func isUnsafe(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00...0x1F, 0x7F...0x9F:  // C0 controls (incl. \t \n \r), DEL, C1 controls
            return true
        case 0x2028, 0x2029:  // line / paragraph separator
            return true
        case 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069:  // bidirectional marks and overrides
            return true
        default:
            return false
        }
    }
}
