import Foundation

/// A type-safe representation of an arbitrary JSON value.
///
/// Used for MCP messages, tool arguments and Jira payloads, whose shapes are
/// only partially known at compile time.
public enum JSONValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])
}

// MARK: - Codable

extension JSONValue: Codable {
    /// Codable decoding (used when a `JSONValue` is embedded in another
    /// `Decodable` type). `JSONValue.decode(_:)` does not go through this: it
    /// uses the much faster `JSONValueParser`.
    ///
    /// Each failed probe throws, so the most common kinds are tried first.
    /// The relative order of Bool, Int and Double is unchanged (Bool before
    /// Int so that `true` is never read as a number; Int before Double so
    /// that whole numbers stay integers).
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let v): try container.encode(v)
        case .int(let v): try container.encode(v)
        case .double(let v): try container.encode(v)
        case .string(let v): try container.encode(v)
        case .array(let v): try container.encode(v)
        case .object(let v): try container.encode(v)
        }
    }
}

// MARK: - Literals

extension JSONValue: ExpressibleByNilLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByStringLiteral, ExpressibleByArrayLiteral,
    ExpressibleByDictionaryLiteral
{
    public init(nilLiteral: ()) { self = .null }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int) { self = .int(value) }
    public init(floatLiteral value: Double) { self = .double(value) }
    public init(stringLiteral value: String) { self = .string(value) }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        var dict: [String: JSONValue] = [:]
        for (k, v) in elements { dict[k] = v }
        self = .object(dict)
    }
}

// MARK: - Accessors

extension JSONValue {
    public subscript(key: String) -> JSONValue? {
        if case .object(let dict) = self { return dict[key] }
        return nil
    }

    public subscript(index: Int) -> JSONValue? {
        if case .array(let arr) = self, arr.indices.contains(index) { return arr[index] }
        return nil
    }

    public var stringValue: String? {
        if case .string(let v) = self { return v }
        return nil
    }

    /// Integer value; also accepts integral doubles and numeric strings, which
    /// LLM clients sometimes send for numeric parameters.
    public var intValue: Int? {
        switch self {
        case .int(let v): return v
        case .double(let v) where v.rounded() == v && abs(v) < 9e15: return Int(v)
        case .string(let s): return Int(s.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    /// Boolean value; also accepts "true"/"false" strings.
    public var boolValue: Bool? {
        switch self {
        case .bool(let v): return v
        case .string(let s):
            switch s.lowercased() {
            case "true", "yes", "1": return true
            case "false", "no", "0": return false
            default: return nil
            }
        default: return nil
        }
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let v) = self { return v }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let v) = self { return v }
        return nil
    }

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    /// A human-readable string for scalar values (used when formatting output).
    public var displayString: String? {
        switch self {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .double(let d): return String(d)
        case .bool(let b): return b ? "true" : "false"
        default: return nil
        }
    }
}

// MARK: - Serialisation helpers

extension JSONValue {
    /// Parses UTF-8 JSON text (any value at top level, including bare
    /// strings, numbers, booleans and null). Throws a `DecodingError` for
    /// invalid JSON.
    public static func decode(_ data: Data) throws -> JSONValue {
        try JSONValueParser.parse(data)
    }

    public static func decode(_ string: String) throws -> JSONValue {
        try decode(Data(string.utf8))
    }

    /// Compact JSON with sorted keys (deterministic output).
    public func encodedData(pretty: Bool = false) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    public func encodedString(pretty: Bool = false) -> String {
        guard let data = try? encodedData(pretty: pretty) else { return "null" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Returns a copy of this object without keys whose value is `null`,
    /// an empty array or an empty object. Non-objects are returned unchanged.
    public func compacted() -> JSONValue {
        switch self {
        case .object(let dict):
            var out: [String: JSONValue] = [:]
            for (k, v) in dict {
                let c = v.compacted()
                switch c {
                case .null: continue
                case .array(let a) where a.isEmpty: continue
                case .object(let o) where o.isEmpty: continue
                case .string(let s) where s.isEmpty: continue
                default: out[k] = c
                }
            }
            return .object(out)
        case .array(let arr):
            return .array(arr.map { $0.compacted() })
        default:
            return self
        }
    }
}

// MARK: - Parser

/// A small, strict JSON parser (RFC 8259) that builds `JSONValue`s directly.
///
/// Why not `JSONDecoder`: decoding `JSONValue` through `Codable` has to probe
/// each value by trial and error, throwing several errors per value, which
/// is slow for large Jira responses. Why not `JSONSerialization`: telling
/// `true` from `1` in its output relies on platform-specific `NSNumber`
/// details (CFBoolean on Darwin, different bridging in swift-corelibs-
/// foundation on Linux), where `as? Bool` also matches the numbers 0 and 1.
/// Parsing the bytes ourselves keeps booleans and numbers exactly apart on
/// every platform.
///
/// Numbers: an integer literal that fits `Int` becomes `.int`. Anything else
/// is parsed as a `Double`; a whole-number result small enough to be exact
/// (|x| < 2^53, e.g. `5.0` or `1e3`) also becomes `.int`, matching how
/// `JSONDecoder` used to decode such values. Non-finite results (`1e400`)
/// are rejected.
struct JSONValueParser {
    /// Nesting limit, so hostile input cannot exhaust the stack.
    static let maxDepth = 256

    private let bytes: [UInt8]
    private var index = 0
    private var depth = 0

    private init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    static func parse(_ data: Data) throws -> JSONValue {
        var parser = JSONValueParser(bytes: [UInt8](data))
        // Tolerate a UTF-8 byte order mark.
        if parser.bytes.count >= 3, parser.bytes[0] == 0xEF, parser.bytes[1] == 0xBB, parser.bytes[2] == 0xBF {
            parser.index = 3
        }
        parser.skipWhitespace()
        let value = try parser.parseValue()
        parser.skipWhitespace()
        guard parser.index == parser.bytes.count else {
            throw parser.failure("Unexpected data after the JSON value")
        }
        return value
    }

    // MARK: Bytes

    private static let quote = UInt8(ascii: "\"")
    private static let backslash = UInt8(ascii: "\\")
    private static let minus = UInt8(ascii: "-")
    private static let plus = UInt8(ascii: "+")
    private static let dot = UInt8(ascii: ".")
    private static let zero = UInt8(ascii: "0")
    private static let nine = UInt8(ascii: "9")

    private func failure(_ message: String) -> DecodingError {
        DecodingError.dataCorrupted(
            DecodingError.Context(codingPath: [], debugDescription: "Invalid JSON: \(message) at offset \(index)"))
    }

    private var atEnd: Bool { index >= bytes.count }

    private mutating func skipWhitespace() {
        while index < bytes.count {
            switch bytes[index] {
            case 0x20, 0x09, 0x0A, 0x0D: index += 1
            default: return
            }
        }
    }

    private static func isDigit(_ b: UInt8) -> Bool { b >= zero && b <= nine }

    // MARK: Values

    private mutating func parseValue() throws -> JSONValue {
        guard !atEnd else { throw failure("Unexpected end of input") }
        switch bytes[index] {
        case Self.quote:
            return .string(try parseString())
        case UInt8(ascii: "{"):
            return try parseObject()
        case UInt8(ascii: "["):
            return try parseArray()
        case UInt8(ascii: "t"):
            try expectLiteral("true")
            return .bool(true)
        case UInt8(ascii: "f"):
            try expectLiteral("false")
            return .bool(false)
        case UInt8(ascii: "n"):
            try expectLiteral("null")
            return .null
        case Self.minus, Self.zero...Self.nine:
            return try parseNumber()
        default:
            throw failure("Unexpected character")
        }
    }

    private mutating func expectLiteral(_ literal: StaticString) throws {
        let count = literal.utf8CodeUnitCount
        guard index + count <= bytes.count else { throw failure("Unexpected end of input") }
        let input = bytes
        let start = index
        let matches = literal.withUTF8Buffer { expected -> Bool in
            for offset in 0..<count where input[start + offset] != expected[offset] { return false }
            return true
        }
        guard matches else { throw failure("Unexpected character") }
        index += count
    }

    private mutating func enterContainer() throws {
        depth += 1
        guard depth <= Self.maxDepth else { throw failure("Too deeply nested") }
    }

    private mutating func parseArray() throws -> JSONValue {
        try enterContainer()
        index += 1  // [
        var elements: [JSONValue] = []
        skipWhitespace()
        if !atEnd && bytes[index] == UInt8(ascii: "]") {
            index += 1
            depth -= 1
            return .array(elements)
        }
        while true {
            skipWhitespace()
            elements.append(try parseValue())
            skipWhitespace()
            guard !atEnd else { throw failure("Unterminated array") }
            let b = bytes[index]
            index += 1
            if b == UInt8(ascii: ",") { continue }
            if b == UInt8(ascii: "]") { break }
            index -= 1
            throw failure("Expected ',' or ']'")
        }
        depth -= 1
        return .array(elements)
    }

    private mutating func parseObject() throws -> JSONValue {
        try enterContainer()
        index += 1  // {
        var members: [String: JSONValue] = [:]
        skipWhitespace()
        if !atEnd && bytes[index] == UInt8(ascii: "}") {
            index += 1
            depth -= 1
            return .object(members)
        }
        while true {
            skipWhitespace()
            guard !atEnd, bytes[index] == Self.quote else { throw failure("Expected a string key") }
            let key = try parseString()
            skipWhitespace()
            guard !atEnd, bytes[index] == UInt8(ascii: ":") else { throw failure("Expected ':'") }
            index += 1
            skipWhitespace()
            members[key] = try parseValue()
            skipWhitespace()
            guard !atEnd else { throw failure("Unterminated object") }
            let b = bytes[index]
            index += 1
            if b == UInt8(ascii: ",") { continue }
            if b == UInt8(ascii: "}") { break }
            index -= 1
            throw failure("Expected ',' or '}'")
        }
        depth -= 1
        return .object(members)
    }

    // MARK: Strings

    /// Decodes `bytes[start..<end]` (raw string content, no escapes),
    /// rejecting invalid UTF-8 rather than silently repairing it.
    private func decodeRun(_ start: Int, _ end: Int) throws -> String {
        guard start < end else { return "" }
        let slice = bytes[start..<end]
        let text = String(decoding: slice, as: UTF8.self)
        guard text.utf8.elementsEqual(slice) else { throw failure("Invalid UTF-8 in string") }
        return text
    }

    private mutating func parseString() throws -> String {
        index += 1  // opening quote
        var result = ""
        var runStart = index
        while true {
            guard !atEnd else { throw failure("Unterminated string") }
            let b = bytes[index]
            if b == Self.quote {
                result += try decodeRun(runStart, index)
                index += 1
                return result
            }
            if b == Self.backslash {
                result += try decodeRun(runStart, index)
                index += 1
                guard !atEnd else { throw failure("Unterminated string") }
                let escape = bytes[index]
                index += 1
                switch escape {
                case Self.quote: result.append("\"")
                case Self.backslash: result.append("\\")
                case UInt8(ascii: "/"): result.append("/")
                case UInt8(ascii: "b"): result.append("\u{08}")
                case UInt8(ascii: "f"): result.append("\u{0C}")
                case UInt8(ascii: "n"): result.append("\n")
                case UInt8(ascii: "r"): result.append("\r")
                case UInt8(ascii: "t"): result.append("\t")
                case UInt8(ascii: "u"): result.unicodeScalars.append(try parseUnicodeEscape())
                default:
                    index -= 1
                    throw failure("Invalid escape sequence")
                }
                runStart = index
                continue
            }
            if b < 0x20 { throw failure("Unescaped control character in string") }
            index += 1
        }
    }

    /// Parses the `XXXX` after `\u` (and a following low surrogate escape
    /// for characters outside the Basic Multilingual Plane).
    private mutating func parseUnicodeEscape() throws -> Unicode.Scalar {
        var code = try parseHex4()
        if code >= 0xD800 && code <= 0xDBFF {
            guard index + 1 < bytes.count, bytes[index] == Self.backslash, bytes[index + 1] == UInt8(ascii: "u") else {
                throw failure("Unpaired surrogate in \\u escape")
            }
            index += 2
            let low = try parseHex4()
            guard low >= 0xDC00 && low <= 0xDFFF else { throw failure("Unpaired surrogate in \\u escape") }
            code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
        } else if code >= 0xDC00 && code <= 0xDFFF {
            throw failure("Unpaired surrogate in \\u escape")
        }
        guard let scalar = Unicode.Scalar(code) else { throw failure("Invalid \\u escape") }
        return scalar
    }

    private mutating func parseHex4() throws -> UInt32 {
        guard index + 4 <= bytes.count else { throw failure("Incomplete \\u escape") }
        var value: UInt32 = 0
        for _ in 0..<4 {
            let c = bytes[index]
            let digit: UInt8
            switch c {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): digit = c - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"): digit = c - UInt8(ascii: "a") + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): digit = c - UInt8(ascii: "A") + 10
            default: throw failure("Invalid \\u escape")
            }
            value = value << 4 | UInt32(digit)
            index += 1
        }
        return value
    }

    // MARK: Numbers

    private mutating func consumeDigits() {
        while index < bytes.count && Self.isDigit(bytes[index]) { index += 1 }
    }

    private mutating func parseNumber() throws -> JSONValue {
        let start = index
        var isInteger = true
        if bytes[index] == Self.minus { index += 1 }
        guard !atEnd else { throw failure("Invalid number") }
        if bytes[index] == Self.zero {
            index += 1
        } else if Self.isDigit(bytes[index]) {
            consumeDigits()
        } else {
            throw failure("Invalid number")
        }
        if !atEnd && bytes[index] == Self.dot {
            isInteger = false
            index += 1
            guard !atEnd && Self.isDigit(bytes[index]) else { throw failure("Invalid number") }
            consumeDigits()
        }
        if !atEnd && (bytes[index] == UInt8(ascii: "e") || bytes[index] == UInt8(ascii: "E")) {
            isInteger = false
            index += 1
            if !atEnd && (bytes[index] == Self.plus || bytes[index] == Self.minus) { index += 1 }
            guard !atEnd && Self.isDigit(bytes[index]) else { throw failure("Invalid number") }
            consumeDigits()
        }
        let text = String(decoding: bytes[start..<index], as: UTF8.self)
        if isInteger, let value = Int(text) { return .int(value) }
        guard let value = Double(text), value.isFinite else { throw failure("Number out of range") }
        if value.rounded(.towardZero) == value && abs(value) < 9_007_199_254_740_992 {
            return .int(Int(value))
        }
        return .double(value)
    }
}
