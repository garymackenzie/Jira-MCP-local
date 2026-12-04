import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// An error returned by Jira (or the network), phrased so that both Claude
/// and a non-technical user can understand what to do next.
public struct JiraError: Error, LocalizedError, Equatable {
    public let status: Int?
    public let message: String

    public init(status: Int?, message: String) {
        self.status = status
        self.message = message
    }

    public var errorDescription: String? { message }
}

/// Thin, policy-enforcing client for the Jira REST API.
///
/// Checked `Sendable`: every stored property is an immutable, `Sendable`
/// value (`ConnectionSettings`, a `Sendable` transport, `@Sendable` closures).
public final class JiraClient: Sendable {
    public let settings: ConnectionSettings
    private let transport: HTTPTransport
    private let policy: @Sendable () -> AccessPolicy
    private let maxAttempts: Int
    private let sleep: @Sendable (Double) async -> Void

    public static let userAgent = "JiraMCP/\(JiraMCPVersion.current) (+https://modelcontextprotocol.io)"

    public init(
        settings: ConnectionSettings,
        transport: HTTPTransport = URLSessionTransport.shared,
        maxAttempts: Int = 3,
        sleep: @escaping @Sendable (Double) async -> Void = { seconds in
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        },
        policy: @escaping @Sendable () -> AccessPolicy
    ) {
        self.settings = settings
        self.transport = transport
        self.policy = policy
        self.maxAttempts = max(1, maxAttempts)
        self.sleep = sleep
    }

    public var deployment: Deployment { settings.deployment }
    public var isCloud: Bool { settings.deployment == .cloud }

    /// `/rest/api/3/<suffix>` on Cloud, `/rest/api/2/<suffix>` on Server/DC.
    public func api(_ suffix: String) -> String {
        "/rest/api/\(settings.deployment.apiVersion)/\(suffix)"
    }

    /// Percent-encodes a single path segment (e.g. an issue key supplied by Claude).
    public static func segment(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    // MARK: - Path validation

    /// Only relative `/rest/...` paths on the configured site are allowed, so a
    /// tool call can never send the user's credentials to another host.
    ///
    /// The checks are applied both to the raw path and to its percent-decoded
    /// form, because servlet containers (Tomcat, which Jira runs on) decode and
    /// normalise paths, so `/rest/%2e%2e/secure/...` would otherwise escape
    /// `/rest/`. Percent-escapes are allowed only when they decode to harmless
    /// characters (e.g. `%20` from `segment("A B")`); escapes that decode to
    /// `.`, `/`, `\`, `;`, `%`, `?`, `#` or control characters are rejected,
    /// which also rules out double encoding such as `%252e`.
    public static func validate(path: String) throws {
        guard path.hasPrefix("/rest/") else {
            throw JiraError(status: nil, message: "Path must start with /rest/ (for example /rest/api/2/myself). Got: \(path)")
        }
        if path.contains("://") {
            throw JiraError(status: nil, message: "Absolute URLs are not allowed; pass a path relative to your Jira site.")
        }
        let pathOnly = pathPortion(of: path)
        // ";" starts a path parameter (e.g. ";jsessionid=" or "..;/"), which
        // Tomcat strips before routing.
        let forbidden = ["..", "//", "\\", "\r", "\n", "\t", " ", "#", "@", ";"]
        for f in forbidden where pathOnly.contains(f) {
            throw JiraError(status: nil, message: "Path contains a disallowed sequence (\(f.debugDescription)): \(path)")
        }
        let decoded = try percentDecodedPath(pathOnly, original: path)
        guard decoded.hasPrefix("/rest/") else {
            throw JiraError(status: nil, message: "Path must start with /rest/ (for example /rest/api/2/myself). Got: \(path)")
        }
        for f in ["..", "//", "\\", ";", "?", "#"] where decoded.contains(f) {
            throw JiraError(status: nil, message: "Path contains a disallowed encoded sequence (\(f.debugDescription)): \(path)")
        }
    }

    /// The part of `path` before any inline query string.
    static func pathPortion(of path: String) -> String {
        guard let q = path.firstIndex(of: "?") else { return path }
        return String(path[..<q])
    }

    /// Bytes that must never appear as the result of a percent-escape in a path.
    private static let disallowedEscapedBytes: Set<UInt8> = Set(".%/\\;?#".utf8)

    /// Percent-decodes `pathOnly`, rejecting malformed escapes, escapes that
    /// decode to dangerous characters, and results that are not valid UTF-8
    /// (e.g. overlong encodings such as `%c0%ae`). Because a decoded `%` is
    /// rejected, the result is already stable: decoding it again would not
    /// change it, so double/triple encoding cannot smuggle anything through.
    static func percentDecodedPath(_ pathOnly: String, original: String) throws -> String {
        func reject(_ reason: String) -> JiraError {
            JiraError(status: nil, message: "Path contains \(reason): \(original)")
        }
        let bytes = Array(pathOnly.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            guard b == UInt8(ascii: "%") else {
                out.append(b)
                i += 1
                continue
            }
            guard i + 2 < bytes.count, let hi = hexValue(bytes[i + 1]), let lo = hexValue(bytes[i + 2]) else {
                throw reject("a malformed percent-escape")
            }
            let value: UInt8 = (hi << 4) | lo
            if value < 0x20 || value == 0x7F || value == 0xC0 || value == 0xC1 || disallowedEscapedBytes.contains(value) {
                throw reject("a disallowed percent-encoded character")
            }
            out.append(value)
            i += 3
        }
        let decoded = String(decoding: out, as: UTF8.self)
        // String(decoding:) repairs invalid UTF-8; if anything was repaired the
        // bytes differ, and the path is rejected.
        guard Array(decoded.utf8) == out else {
            throw reject("percent-escapes that are not valid UTF-8")
        }
        return decoded
    }

    private static func hexValue(_ c: UInt8) -> UInt8? {
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return c - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return c - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return c - UInt8(ascii: "A") + 10
        default: return nil
        }
    }

    static func encodeQuery(_ items: [(String, String)]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s }
        return items.map { "\(enc($0.0))=\(enc($0.1))" }.joined(separator: "&")
    }

    func makeURL(path: String, query: [(String, String)]) throws -> URL {
        var pathPart = path
        var existingQuery: String?
        if let q = path.firstIndex(of: "?") {
            pathPart = String(path[..<q])
            existingQuery = String(path[path.index(after: q)...]).replacingOccurrences(of: " ", with: "%20")
        }
        var base = settings.baseURL.absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        var full = base + pathPart
        let encoded = Self.encodeQuery(query)
        let combined = [existingQuery, encoded.isEmpty ? nil : encoded].compactMap { $0 }.filter { !$0.isEmpty }
        if !combined.isEmpty { full += "?" + combined.joined(separator: "&") }
        let baseURL = settings.baseURL
        guard let url = URL(string: full), baseURL.host != nil,
            url.scheme?.lowercased() == baseURL.scheme?.lowercased(),
            url.host?.lowercased() == baseURL.host?.lowercased(),
            url.port == baseURL.port
        else {
            throw JiraError(status: nil, message: "Could not build a valid URL for \(Self.pathPortion(of: path))")
        }
        return url
    }

    // MARK: - Requests

    /// Performs a REST call and returns the decoded JSON body (`.null` for
    /// empty responses, `.string` for non-JSON text).
    @discardableResult
    public func request(
        _ method: String, _ path: String, query: [(String, String)] = [], body: JSONValue? = nil
    ) async throws -> JSONValue {
        let method = method.uppercased()
        try Self.validate(path: path)
        // Defence in depth: the access policy is enforced here for every
        // request, regardless of which tool asked for it.
        try policy().checkRequest(method: method, path: path)

        // Only the path (never an inline query string, which may contain JQL,
        // names or other user data) is written to the log.
        let logPath = Self.pathPortion(of: path)
        let url = try makeURL(path: path, query: query)
        var headers: [String: String] = [
            "Authorization": settings.authorizationHeader,
            "Accept": "application/json",
            "User-Agent": Self.userAgent,
        ]
        var bodyData: Data?
        if let body {
            bodyData = try body.encodedData()
            headers["Content-Type"] = "application/json; charset=utf-8"
        }
        let request = HTTPRequest(method: method, url: url, headers: headers, body: bodyData)
        let idempotent = AccessPolicy.classify(method: method, path: path) == .read || method == "PUT"

        var attempt = 0
        while true {
            attempt += 1
            // Before every attempt (i.e. also after every back-off sleep):
            // stop if the caller was cancelled, and re-check the access policy
            // so switching back to read-only stops a pending retry.
            try Task.checkCancellation()
            if attempt > 1 {
                try policy().checkRequest(method: method, path: path)
            }
            let started = Date()
            let response: HTTPResponse
            do {
                response = try await transport.send(request)
            } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
                // Coarse reason only: an error's localized description can
                // contain the full request URL (with the query string).
                Log.shared.warning("\(method) \(logPath) failed: \(Self.transportFailureReason(error))")
                if idempotent && attempt < maxAttempts {
                    await sleep(Double(attempt))
                    try Task.checkCancellation()
                    continue
                }
                throw Self.networkError(error, baseURL: settings.baseURL)
            }
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            Log.shared.debug("\(method) \(logPath) -> \(response.status) (\(ms) ms)")

            if (200..<300).contains(response.status) {
                return try Self.decodeBody(response)
            }

            if (300..<400).contains(response.status) {
                Log.shared.info("\(method) \(logPath) -> HTTP \(response.status) (redirect not followed)")
                throw Self.redirectError(response)
            }

            let retryable = response.status == 429 || (idempotent && [502, 503, 504].contains(response.status))
            if retryable && attempt < maxAttempts {
                let wait = min(30, Double(response.header("Retry-After") ?? "") ?? pow(2, Double(attempt)))
                Log.shared.info("\(method) \(logPath) -> \(response.status); retrying in \(wait)s")
                await sleep(wait)
                try Task.checkCancellation()
                continue
            }
            Log.shared.info("\(method) \(logPath) -> HTTP \(response.status)")
            throw Self.httpError(response, settings: settings)
        }
    }

    public func get(_ path: String, query: [(String, String)] = []) async throws -> JSONValue {
        try await request("GET", path, query: query)
    }

    // MARK: - Response handling

    static func decodeBody(_ response: HTTPResponse) throws -> JSONValue {
        if response.body.isEmpty { return .null }
        if let json = try? JSONValue.decode(response.body) { return json }
        let text = String(decoding: response.body, as: UTF8.self)
        if looksLikeHTML(text, response: response) {
            throw JiraError(
                status: response.status,
                message: "Jira returned a web page instead of data. Check that the Jira address is correct, and that you are not being redirected to a login (SSO) or VPN page.")
        }
        return .string(text)
    }

    static func looksLikeHTML(_ text: String, response: HTTPResponse) -> Bool {
        if response.header("Content-Type")?.lowercased().contains("text/html") == true { return true }
        let start = text.prefix(200).lowercased()
        return start.contains("<!doctype html") || start.contains("<html")
    }

    /// Extracts Jira's own error messages from a response body.
    static func jiraMessages(from body: Data) -> [String] {
        guard let json = try? JSONValue.decode(body) else { return [] }
        var messages: [String] = []
        for m in json["errorMessages"]?.arrayValue ?? [] {
            if let s = m.stringValue, !s.isEmpty { messages.append(s) }
        }
        if let errors = json["errors"]?.objectValue {
            for key in errors.keys.sorted() {
                if let s = errors[key]?.displayString { messages.append("\(key): \(s)") }
            }
        }
        if let m = json["message"]?.stringValue, !m.isEmpty { messages.append(m) }
        if messages.isEmpty, let m = json["errorMessage"]?.stringValue { messages.append(m) }
        return messages
    }

    /// Redirects are never followed (that could replay the Authorization
    /// header to another address), so a 3xx is reported as an error. Only the
    /// scheme and host of the Location header are mentioned, never its path or
    /// query.
    static func redirectError(_ response: HTTPResponse) -> JiraError {
        var target = ""
        if let location = response.header("Location"),
            let url = URL(string: location.trimmingCharacters(in: .whitespacesAndNewlines)),
            let host = url.host, !host.isEmpty
        {
            let scheme = url.scheme.map { "\($0.lowercased())://" } ?? ""
            target = " (to \(scheme)\(host))"
        }
        return JiraError(
            status: response.status,
            message: """
                Jira redirected the request to another address\(target) (HTTP \(response.status)). \
                Jira MCP does not follow redirects, so your login is never sent anywhere else. \
                Check that the Jira address in Settings is correct (for example https:// rather than http://, \
                or a site that has moved), and that you are not being sent to a single sign-on (SSO) or VPN login page.
                """)
    }

    static func httpError(_ response: HTTPResponse, settings: ConnectionSettings) -> JiraError {
        let status = response.status
        let details = jiraMessages(from: response.body)
        let detailText = details.isEmpty ? "" : " Jira said: " + details.joined(separator: "; ")
        let hint: String
        switch status {
        case 400:
            hint = "Jira rejected the request as invalid (HTTP 400)."
        case 401:
            if settings.deployment == .cloud {
                hint = """
                    Jira did not accept the login (HTTP 401). The API token may be wrong, expired or revoked, \
                    or the email address doesn't match the Atlassian account that created the token. \
                    Note: use a classic API token (“Create API token”), not a scoped one. \
                    Fix it in the Jira MCP menu bar app → Settings…
                    """
            } else {
                hint = """
                    Jira did not accept the login (HTTP 401). The personal access token may be wrong, expired or revoked. \
                    Fix it in the Jira MCP menu bar app → Settings…
                    """
            }
        case 403:
            if response.header("X-Seraph-LoginReason")?.contains("AUTHENTICATION_DENIED") == true {
                hint = "Jira has temporarily blocked logins for this account (often a CAPTCHA after failed attempts). Log in to Jira in your web browser once, then try again (HTTP 403)."
            } else {
                hint = "Your Jira account does not have permission to do this (HTTP 403)."
            }
        case 404:
            hint = "Not found (HTTP 404). It may not exist, or your account may not have permission to see it."
        case 405:
            hint = "This Jira instance does not support that operation (HTTP 405)."
        case 409:
            hint = "Jira reported a conflict (HTTP 409)."
        case 413:
            hint = "The request was too large for Jira (HTTP 413)."
        case 429:
            hint = "Jira is rate-limiting requests (HTTP 429). Wait a minute and try again."
        case 500...599:
            hint = "Jira had a server error (HTTP \(status)). Try again shortly."
        default:
            hint = "Jira returned HTTP \(status)."
        }
        return JiraError(status: status, message: hint + detailText)
    }

    /// A content-free description of a transport failure for the log: the
    /// `URLError` code, or the error's type name. Never the error's message,
    /// which may include the URL.
    static func transportFailureReason(_ error: Error) -> String {
        if let urlError = error as? URLError {
            return "URLError \(urlError.code.rawValue)"
        }
        return String(describing: type(of: error))
    }

    static func networkError(_ error: Error, baseURL: URL) -> JiraError {
        let host = baseURL.host ?? baseURL.absoluteString
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cannotFindHost, .dnsLookupFailed:
                return JiraError(status: nil, message: "Could not find the server “\(host)”. Check the Jira address in Settings, and your internet/VPN connection.")
            case .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet:
                return JiraError(status: nil, message: "Could not connect to \(host). Check your internet or VPN connection.")
            case .timedOut:
                return JiraError(status: nil, message: "Jira at \(host) took too long to respond. Try again, or check your VPN.")
            case .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
                .serverCertificateNotYetValid, .secureConnectionFailed:
                return JiraError(status: nil, message: "The secure connection to \(host) failed (certificate problem). If your company uses its own certificates, make sure they are trusted in Keychain Access.")
            default:
                break
            }
        }
        return JiraError(status: nil, message: "Network error talking to \(host): \(error.localizedDescription)")
    }
}
