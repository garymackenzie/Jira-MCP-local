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
public final class JiraClient: @unchecked Sendable {
    public let settings: ConnectionSettings
    private let transport: HTTPTransport
    private let policy: @Sendable () -> AccessPolicy
    private let maxAttempts: Int
    private let sleep: @Sendable (Double) async -> Void

    public static let userAgent = "JiraMCP/\(JiraMCPVersion.current) (+https://modelcontextprotocol.io)"

    public init(
        settings: ConnectionSettings,
        transport: HTTPTransport = URLSessionTransport(),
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
    public static func validate(path: String) throws {
        guard path.hasPrefix("/rest/") else {
            throw JiraError(status: nil, message: "Path must start with /rest/ (for example /rest/api/2/myself). Got: \(path)")
        }
        let forbidden = ["..", "//", "\\", "\r", "\n", "\t", " ", "#", "@"]
        let pathOnly = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        for f in forbidden where pathOnly.contains(f) {
            throw JiraError(status: nil, message: "Path contains a disallowed sequence (\(f.debugDescription)): \(path)")
        }
        if path.contains("://") {
            throw JiraError(status: nil, message: "Absolute URLs are not allowed; pass a path relative to your Jira site.")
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
        guard let url = URL(string: full), url.host == settings.baseURL.host else {
            throw JiraError(status: nil, message: "Could not build a valid URL for \(path)")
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

        let url = try makeURL(path: path, query: query)
        var headers: [String: String] = [
            "Authorization": settings.authorizationHeader,
            "Accept": "application/json",
            "User-Agent": Self.userAgent,
            "X-Atlassian-Token": "no-check",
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
            let started = Date()
            let response: HTTPResponse
            do {
                response = try await transport.send(request)
            } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
                Log.shared.warning("\(method) \(path) failed: \(error.localizedDescription)")
                if idempotent && attempt < maxAttempts {
                    await sleep(Double(attempt))
                    continue
                }
                throw Self.networkError(error, baseURL: settings.baseURL)
            }
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            Log.shared.debug("\(method) \(path) -> \(response.status) (\(ms) ms)")

            if (200..<300).contains(response.status) {
                return try Self.decodeBody(response)
            }

            let retryable = response.status == 429 || (idempotent && [502, 503, 504].contains(response.status))
            if retryable && attempt < maxAttempts {
                let wait = min(30, Double(response.header("Retry-After") ?? "") ?? pow(2, Double(attempt)))
                Log.shared.info("\(method) \(path) -> \(response.status); retrying in \(wait)s")
                await sleep(wait)
                continue
            }
            Log.shared.info("\(method) \(path) -> HTTP \(response.status)")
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
