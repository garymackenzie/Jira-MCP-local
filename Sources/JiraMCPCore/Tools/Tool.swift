import Foundation

/// Raised for invalid tool arguments; reported back to Claude so it can fix the call.
public struct ToolArgumentError: Error, LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Typed access to a tool call's `arguments` object, lenient about the small
/// type mismatches LLM clients commonly produce (e.g. numbers as strings).
public struct ToolArguments: Sendable {
    public let values: [String: JSONValue]

    public init(_ value: JSONValue?) {
        values = value?.objectValue ?? [:]
    }

    public func optionalString(_ key: String) throws -> String? {
        guard let v = values[key], !v.isNull else { return nil }
        if let s = v.stringValue { return s }
        if let s = v.displayString { return s }
        throw ToolArgumentError("“\(key)” must be a string.")
    }

    public func string(_ key: String) throws -> String {
        guard let s = try optionalString(key)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else {
            throw ToolArgumentError("Missing required argument “\(key)”.")
        }
        return s
    }

    /// Non-trimmed text (descriptions, comment bodies).
    public func text(_ key: String) throws -> String {
        guard let s = try optionalString(key), !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ToolArgumentError("Missing required argument “\(key)”.")
        }
        return s
    }

    public func optionalInt(_ key: String) throws -> Int? {
        guard let v = values[key], !v.isNull else { return nil }
        guard let i = v.intValue else { throw ToolArgumentError("“\(key)” must be a whole number.") }
        return i
    }

    public func int(_ key: String, default def: Int, range: ClosedRange<Int>) throws -> Int {
        let value = try optionalInt(key) ?? def
        return min(max(value, range.lowerBound), range.upperBound)
    }

    public func bool(_ key: String, default def: Bool) throws -> Bool {
        guard let v = values[key], !v.isNull else { return def }
        guard let b = v.boolValue else { throw ToolArgumentError("“\(key)” must be true or false.") }
        return b
    }

    /// Accepts a JSON array of strings, a string containing a JSON array, or a
    /// comma-separated string. Items are trimmed and empty items dropped.
    public func stringList(_ key: String) throws -> [String]? {
        guard let v = values[key], !v.isNull else { return nil }
        func clean(_ items: [String]) -> [String] {
            items.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        if let arr = v.arrayValue {
            return clean(arr.compactMap { $0.displayString })
        }
        if let s = v.stringValue {
            // Some clients send a JSON-encoded array as a string.
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("["), let decoded = try? JSONValue.decode(trimmed), let arr = decoded.arrayValue {
                return clean(arr.compactMap { $0.displayString })
            }
            return clean(s.split(separator: ",").map(String.init))
        }
        throw ToolArgumentError("“\(key)” must be a list of strings.")
    }

    /// Accepts a JSON object, or a string containing a JSON object.
    public func object(_ key: String) throws -> [String: JSONValue]? {
        guard let v = values[key], !v.isNull else { return nil }
        if let o = v.objectValue { return o }
        if let s = v.stringValue, let decoded = try? JSONValue.decode(s), let o = decoded.objectValue { return o }
        throw ToolArgumentError("“\(key)” must be a JSON object.")
    }

    /// Any JSON value. A string that looks like a JSON object or array is
    /// decoded (some clients send structured arguments as strings); if it
    /// fails to parse, the call is rejected rather than sending the raw text.
    public func json(_ key: String) throws -> JSONValue? {
        guard let v = values[key], !v.isNull else { return nil }
        if let s = v.stringValue, let first = s.trimmingCharacters(in: .whitespacesAndNewlines).first, first == "{" || first == "[" {
            do {
                return try JSONValue.decode(s)
            } catch {
                throw ToolArgumentError("“\(key)” is not valid JSON. Pass a JSON object or array, or check the string for syntax errors.")
            }
        }
        return v
    }
}

/// What a tool returns.
public enum ToolOutput: Sendable {
    case json(JSONValue)
    case text(String)

    /// Maximum characters returned to Claude in one result.
    public static let maxCharacters = 100_000

    public var renderedText: String {
        let raw: String
        switch self {
        case .json(let v): raw = v.encodedString(pretty: true)
        case .text(let s): raw = s
        }
        // Fast path: a string never has more characters than UTF-8 bytes, so
        // only large outputs need the (linear, grapheme-walking) count.
        if raw.utf8.count <= Self.maxCharacters { return raw }
        guard raw.count > Self.maxCharacters else { return raw }
        return String(raw.prefix(Self.maxCharacters))
            + "\n\n[Output truncated at \(Self.maxCharacters) characters. Request fewer results or fields to see everything.]"
    }
}

public struct ToolContext: Sendable {
    public let client: JiraClient
    public let policy: AccessPolicy

    public init(client: JiraClient, policy: AccessPolicy) {
        self.client = client
        self.policy = policy
    }
}

/// A single MCP tool.
public struct Tool: Sendable {
    public typealias Handler = @Sendable (ToolArguments, ToolContext) async throws -> ToolOutput

    public let name: String
    public let title: String
    public let description: String
    /// The strongest effect the tool can have; decides visibility and enforcement.
    public let kind: OperationKind
    /// `false` for purely additive writes (create, comment), `true` for edits.
    public let destructive: Bool
    public let idempotent: Bool
    public let inputSchema: JSONValue
    /// The kind shown to clients for a given policy. Lets the raw API tool
    /// advertise itself as read-only when the server is in read-only mode.
    public let advertisedKind: @Sendable (AccessPolicy) -> OperationKind
    public let handler: Handler

    public init(
        name: String, title: String, description: String, kind: OperationKind,
        destructive: Bool? = nil, idempotent: Bool = false, inputSchema: JSONValue,
        advertisedKind: (@Sendable (AccessPolicy) -> OperationKind)? = nil,
        handler: @escaping Handler
    ) {
        self.name = name
        self.title = title
        self.description = description
        self.kind = kind
        self.destructive = destructive ?? (kind != .read)
        self.idempotent = idempotent || kind == .read
        self.inputSchema = inputSchema
        let k = kind
        self.advertisedKind = advertisedKind ?? { _ in k }
        self.handler = handler
    }

    /// MCP `Tool` object for `tools/list`.
    public func listing(for policy: AccessPolicy) -> JSONValue {
        let shownKind = advertisedKind(policy)
        let readOnly = shownKind == .read
        var annotations: [String: JSONValue] = [
            "title": .string(title),
            "readOnlyHint": .bool(readOnly),
            "openWorldHint": true,
        ]
        if !readOnly {
            annotations["destructiveHint"] = .bool(shownKind == .delete || destructive)
            annotations["idempotentHint"] = .bool(idempotent)
        }
        return [
            "name": .string(name),
            "title": .string(title),
            "description": .string(description),
            "inputSchema": inputSchema,
            "annotations": .object(annotations),
        ]
    }
}

// MARK: - JSON Schema helpers

public enum Schema {
    public static func object(_ properties: [String: JSONValue], required: [String] = []) -> JSONValue {
        var o: [String: JSONValue] = ["type": "object", "properties": .object(properties)]
        if !required.isEmpty { o["required"] = .array(required.map { .string($0) }) }
        return .object(o)
    }

    public static func string(_ description: String, enum values: [String]? = nil) -> JSONValue {
        var o: [String: JSONValue] = ["type": "string", "description": .string(description)]
        if let values { o["enum"] = .array(values.map { .string($0) }) }
        return .object(o)
    }

    public static func integer(_ description: String, minimum: Int? = nil, maximum: Int? = nil, default def: Int? = nil) -> JSONValue {
        var o: [String: JSONValue] = ["type": "integer", "description": .string(description)]
        if let minimum { o["minimum"] = .int(minimum) }
        if let maximum { o["maximum"] = .int(maximum) }
        if let def { o["default"] = .int(def) }
        return .object(o)
    }

    public static func boolean(_ description: String, default def: Bool? = nil) -> JSONValue {
        var o: [String: JSONValue] = ["type": "boolean", "description": .string(description)]
        if let def { o["default"] = .bool(def) }
        return .object(o)
    }

    public static func stringArray(_ description: String) -> JSONValue {
        ["type": "array", "items": ["type": "string"], "description": .string(description)]
    }

    public static func anyObject(_ description: String) -> JSONValue {
        ["type": "object", "description": .string(description), "additionalProperties": true]
    }
}
