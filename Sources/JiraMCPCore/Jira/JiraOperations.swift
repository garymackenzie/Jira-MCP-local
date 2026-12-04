import Foundation

/// Higher-level operations that paper over differences between Jira Cloud
/// and Jira Server/Data Center.
extension JiraClient {

    public func browseURL(_ key: String) -> String {
        JiraFormat.browseURL(key, baseURL: settings.baseURL)
    }

    public func myself() async throws -> JSONValue {
        try await get(api("myself"))
    }

    /// Rich text for descriptions/comments: ADF on Cloud, plain/wiki text on Server/DC.
    public func richText(_ text: String) -> JSONValue {
        isCloud ? ADF.document(fromMarkdown: text) : .string(text)
    }

    // MARK: Search

    public struct SearchPage {
        public var issues: [JSONValue]
        public var nextPageToken: String?
        public var total: Int?
        public var note: String?
    }

    /// Runs a JQL search. `pageToken` is the opaque value returned as
    /// `next_page_token` by a previous call.
    public func search(
        jql: String, fields: [String], maxResults: Int, pageToken: String?, expand: [String] = []
    ) async throws -> SearchPage {
        var jql = jql.trimmingCharacters(in: .whitespacesAndNewlines)
        var note: String?
        if isCloud {
            // Jira Cloud's search API rejects unbounded queries (no conditions).
            if jql.isEmpty || jql.lowercased().hasPrefix("order by") {
                jql = "updated >= -365d " + (jql.isEmpty ? "ORDER BY updated DESC" : jql)
                note = "The query had no conditions, so it was limited to issues updated in the last year."
            }
            var body: [String: JSONValue] = [
                "jql": .string(jql),
                "maxResults": .int(maxResults),
                "fields": .array(fields.map { .string($0) }),
            ]
            if let pageToken, !pageToken.isEmpty { body["nextPageToken"] = .string(pageToken) }
            if !expand.isEmpty { body["expand"] = .string(expand.joined(separator: ",")) }
            let result = try await request("POST", "/rest/api/3/search/jql", body: .object(body))
            let isLast = result["isLast"]?.boolValue ?? true
            return SearchPage(
                issues: result["issues"]?.arrayValue ?? [],
                nextPageToken: isLast ? nil : result["nextPageToken"]?.stringValue,
                total: nil, note: note)
        } else {
            let startAt = Int(pageToken ?? "") ?? 0
            var body: [String: JSONValue] = [
                "jql": .string(jql),
                "startAt": .int(startAt),
                "maxResults": .int(maxResults),
                "fields": .array(fields.map { .string($0) }),
            ]
            if !expand.isEmpty { body["expand"] = .array(expand.map { .string($0) }) }
            let result = try await request("POST", "/rest/api/2/search", body: .object(body))
            let issues = result["issues"]?.arrayValue ?? []
            let total = result["total"]?.intValue
            let next = startAt + issues.count
            let hasMore = total.map { next < $0 } ?? (issues.count == maxResults)
            return SearchPage(
                issues: issues, nextPageToken: hasMore && !issues.isEmpty ? String(next) : nil,
                total: total, note: note)
        }
    }

    // MARK: Users

    /// Finds users by name, email or username.
    public func searchUsers(_ query: String, assignableToProject project: String? = nil, maxResults: Int = 20)
        async throws -> [JSONValue]
    {
        var params: [(String, String)] = [("maxResults", String(maxResults))]
        let path: String
        if let project {
            path = api("user/assignable/search")
            params.append(("project", project))
        } else {
            path = api("user/search")
        }
        if isCloud {
            params.append(("query", query))
        } else {
            params.append(("username", query))
        }
        let result = try await get(path, query: params)
        return result.arrayValue ?? []
    }

    /// Converts a user reference supplied by Claude into the JSON Jira expects
    /// for user fields: `{"accountId": …}` on Cloud, `{"name": …}` on Server/DC.
    /// Returns `.null` for "unassigned".
    ///
    /// Accepts: "me", "unassigned"/"none", an accountId, a username, an email
    /// address or a display name. Email addresses and display names must match
    /// exactly one user exactly (case-insensitive); near matches are listed in
    /// the error rather than picked.
    public func resolveUser(_ input: String) async throws -> JSONValue {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = value.lowercased()
        let idKey = isCloud ? "accountId" : "name"

        if ["", "none", "null", "unassigned", "nobody"].contains(lower) { return .null }
        if ["me", "myself", "self", "currentuser()", "current user"].contains(lower) {
            let me = try await myself()
            guard let id = me[idKey]?.stringValue else {
                throw JiraError(status: nil, message: "Could not determine the current user's \(idKey).")
            }
            return [idKey: .string(id)]
        }
        if isCloud && Self.looksLikeAccountId(value) { return ["accountId": .string(value)] }
        if !isCloud && !value.contains(" ") && !value.contains("@") { return ["name": .string(value)] }

        let candidates = try await searchUsers(value)
        guard !candidates.isEmpty else {
            throw JiraError(status: nil, message: "No Jira user matches “\(value)”. Use jira_search_users to find the right person.")
        }
        // Only exact matches count: Jira's user search is fuzzy, and picking
        // its only result could assign "John" to "Johnathan Smith".
        let exact = candidates.filter { u in
            [u["emailAddress"], u["displayName"], u["name"], u["accountId"]]
                .compactMap { $0?.stringValue?.lowercased() }.contains(lower)
        }
        guard !exact.isEmpty else {
            throw JiraError(
                status: nil,
                message: "No Jira user exactly matches “\(value)”. Similar users: \(Self.describeUsers(candidates, idKey: idKey)). "
                    + "Ask the user which one they mean, then pass the exact \(idKey), email address or display name.")
        }
        let active = exact.filter { $0["active"]?.boolValue ?? true }
        let pool = active.isEmpty ? exact : active
        guard pool.count == 1, let id = pool[0][idKey]?.stringValue else {
            throw JiraError(
                status: nil,
                message: "“\(value)” matches several users: \(Self.describeUsers(pool, idKey: idKey)). Pass the exact \(idKey) instead.")
        }
        return [idKey: .string(id)]
    }

    /// "Name (accountId: …); …" for at most 10 users, for error messages.
    static func describeUsers(_ users: [JSONValue], idKey: String) -> String {
        let options = users.prefix(10).compactMap { u -> String? in
            guard let id = u[idKey]?.stringValue else { return nil }
            let name = u["displayName"]?.stringValue ?? id
            return "\(name) (\(idKey): \(id))"
        }
        return options.isEmpty ? "none with a usable \(idKey)" : options.joined(separator: "; ")
    }

    static func looksLikeAccountId(_ s: String) -> Bool {
        // Modern IDs look like "5b10ac8d82e05b22cc7d4ef5" or "712020:2d6b1c5e-…".
        if s.contains(" ") || s.contains("@") { return false }
        if s.contains(":") { return true }
        return s.count >= 20 && s.allSatisfy { $0.isHexDigit }
    }

    // MARK: Misc

    /// `{"id": …}` for numeric references, otherwise `{"name": …}`.
    static func idOrName(_ value: String) -> JSONValue {
        let v = value.trimmingCharacters(in: .whitespaces)
        return v.allSatisfy(\.isNumber) && !v.isEmpty ? ["id": .string(v)] : ["name": .string(v)]
    }

    /// Validates and normalises an issue key or numeric id.
    static func issueKey(_ raw: String) throws -> String {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let valid = key.range(of: #"^([A-Z][A-Z0-9_]*-\d+|\d+)$"#, options: .regularExpression) != nil
        guard valid else {
            throw ToolArgumentError("“\(raw)” is not a valid issue key. Issue keys look like ABC-123.")
        }
        return key
    }

    /// Converts ISO-8601 input into the timestamp format Jira expects
    /// (`2024-01-31T09:00:00.000+0000`). Unparseable input is passed through.
    static func jiraTimestamp(_ input: String) -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = iso.date(from: input) ?? isoFrac.date(from: input)
        guard let date else { return input }
        let out = DateFormatter()
        out.locale = Locale(identifier: "en_US_POSIX")
        out.timeZone = TimeZone(identifier: "UTC")
        out.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSZ"
        return out.string(from: date)
    }
}
