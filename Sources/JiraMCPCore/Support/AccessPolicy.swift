import Foundation

/// The kind of effect an operation has on Jira.
public enum OperationKind: String, Sendable, Comparable {
    case read
    case write
    case delete

    private var rank: Int {
        switch self {
        case .read: return 0
        case .write: return 1
        case .delete: return 2
        }
    }

    public static func < (lhs: OperationKind, rhs: OperationKind) -> Bool { lhs.rank < rhs.rank }
}

public struct AccessDeniedError: Error, LocalizedError, Equatable {
    public let message: String
    public var errorDescription: String? { message }

    public static let readOnly = AccessDeniedError(
        message: """
            Blocked: Jira MCP is in read-only mode, so it will not change anything in Jira. \
            If the user wants to allow changes, they can click the Jira MCP icon in the macOS menu bar \
            and choose “Read & write”. Do not retry until they have done so.
            """)

    public static let deleteDisabled = AccessDeniedError(
        message: """
            Blocked: deleting is turned off in Jira MCP. If the user really wants to allow deletes, \
            they can click the Jira MCP icon in the macOS menu bar and enable “Allow deleting”. \
            Do not retry until they have done so.
            """)
}

/// Enforces the user's chosen access level. Checked both when a tool is
/// called and again for every outgoing HTTP request (defence in depth).
public struct AccessPolicy: Equatable, Sendable {
    public var mode: AccessMode
    public var allowDelete: Bool

    public init(mode: AccessMode = .readOnly, allowDelete: Bool = false) {
        self.mode = mode
        self.allowDelete = mode == .readWrite && allowDelete
    }

    public static let readOnly = AccessPolicy()

    public func allows(_ kind: OperationKind) -> Bool {
        switch kind {
        case .read: return true
        case .write: return mode == .readWrite
        case .delete: return mode == .readWrite && allowDelete
        }
    }

    public func check(_ kind: OperationKind) throws {
        guard !allows(kind) else { return }
        throw kind == .delete && mode == .readWrite ? AccessDeniedError.deleteDisabled : AccessDeniedError.readOnly
    }

    /// Classifies a REST call. `path` is relative to the Jira base URL and
    /// starts with `/rest/`.
    public static func classify(method: String, path: String) -> OperationKind {
        switch method.uppercased() {
        case "GET", "HEAD", "OPTIONS":
            return .read
        case "DELETE":
            return .delete
        case "POST":
            return isReadOnlyPost(path) ? .read : .write
        default:
            return .write
        }
    }

    public func checkRequest(method: String, path: String) throws {
        try check(Self.classify(method: method, path: path))
    }

    /// Jira endpoints that use POST purely to query data (large JQL bodies etc).
    private static let readOnlyPostPatterns: [NSRegularExpression] = [
        #"^/rest/api/(2|3|latest)/search(/jql|/approximate-count)?/?$"#,
        #"^/rest/api/(2|3|latest)/issue/bulkfetch/?$"#,
        #"^/rest/api/(2|3|latest)/changelog/bulkfetch/?$"#,
        #"^/rest/api/(2|3|latest)/issue/[^/]+/changelog/list/?$"#,
        #"^/rest/api/(2|3|latest)/jql/(parse|match|sanitize)/?$"#,
        #"^/rest/api/(2|3|latest)/expression/(eval|evaluate|analyse)/?$"#,
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    static func isReadOnlyPost(_ path: String) -> Bool {
        let p = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        let range = NSRange(p.startIndex..., in: p)
        return readOnlyPostPatterns.contains { $0.firstMatch(in: p, range: range) != nil }
    }
}
