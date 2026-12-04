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

    /// Formats a date the way Jira expects worklog timestamps
    /// (`2024-01-31T09:00:00.000+0000`, always in UTC).
    static func jiraTimestamp(_ date: Date) -> String {
        // Whole milliseconds since the epoch (rounded, so a parsed ".123"
        // doesn't become ".122" through floating-point error), split into
        // seconds and milliseconds.
        let millis = Int64((date.timeIntervalSince1970 * 1000).rounded())
        var seconds = millis / 1000
        var ms = millis % 1000
        if ms < 0 {
            ms += 1000
            seconds -= 1
        }
        let c = JiraTimestampParser.utcCalendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second], from: Date(timeIntervalSince1970: TimeInterval(seconds)))
        func pad(_ n: Int?, _ width: Int) -> String {
            let s = String(n ?? 0)
            return String(repeating: "0", count: max(0, width - s.count)) + s
        }
        return "\(pad(c.year, 4))-\(pad(c.month, 2))-\(pad(c.day, 2))T\(pad(c.hour, 2)):\(pad(c.minute, 2)):\(pad(c.second, 2))"
            + ".\(pad(Int(ms), 3))+0000"
    }

    /// Converts ISO-8601 input into the timestamp format Jira expects
    /// (`2024-01-31T09:00:00.000+0000`).
    ///
    /// Accepts `2024-05-01T09:00:00Z`, `…+02:00` / `…+0200`, optional
    /// fractional seconds, optional seconds, a space instead of `T`, a
    /// zone-less date-time (taken as UTC) and a bare date (00:00 UTC).
    /// Anything else throws, so Claude can correct the value instead of
    /// getting a generic HTTP 400 from Jira.
    static func jiraTimestamp(_ input: String) throws -> String {
        guard let date = JiraTimestampParser.parse(input.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw ToolArgumentError(
                "“\(input)” is not a recognised date/time. Use ISO 8601, e.g. 2024-05-01T09:00:00Z, "
                    + "2024-05-01T09:00:00+02:00, 2024-05-01T09:00:00 (UTC) or 2024-05-01 (midnight UTC).")
        }
        return jiraTimestamp(date)
    }
}

/// Strict, formatter-free ISO 8601 parsing (behaves identically on macOS and
/// Linux Foundation, which differ in how leniently their formatters parse).
enum JiraTimestampParser {
    static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    // 1-3 date, 4-6 time (seconds optional), 7 fraction, 8 zone.
    private static let pattern = try! NSRegularExpression(
        pattern: #"^(\d{4})-(\d{2})-(\d{2})(?:[T ](\d{2}):(\d{2})(?::(\d{2})(?:[.,](\d{1,9}))?)?(Z|z|[+-]\d{2}(?::?\d{2})?)?)?$"#)

    static func parse(_ input: String) -> Date? {
        let ns = input as NSString
        guard let m = pattern.firstMatch(in: input, range: NSRange(location: 0, length: ns.length)) else { return nil }
        func group(_ n: Int) -> String? {
            let r = m.range(at: n)
            return r.location == NSNotFound ? nil : ns.substring(with: r)
        }
        func number(_ n: Int) -> Int? { group(n).flatMap { Int($0) } }

        guard let year = number(1), let month = number(2), let day = number(3) else { return nil }
        let hour = number(4) ?? 0
        let minute = number(5) ?? 0
        let second = number(6) ?? 0
        guard (1...12).contains(month), (1...31).contains(day), (0...23).contains(hour), (0...59).contains(minute),
            (0...59).contains(second)
        else { return nil }

        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        guard let base = utcCalendar.date(from: components) else { return nil }
        // Reject dates the calendar silently rolls over (e.g. 2024-02-31).
        let check = utcCalendar.dateComponents([.year, .month, .day], from: base)
        guard check.year == year, check.month == month, check.day == day else { return nil }

        var offset = 0
        if let zone = group(8), zone != "Z", zone != "z" {
            let sign = zone.hasPrefix("-") ? -1 : 1
            let digits = String(zone.dropFirst().filter { $0 != ":" })
            guard let hh = Int(digits.prefix(2)), let mm = digits.count > 2 ? Int(digits.dropFirst(2)) : 0,
                hh <= 18, mm <= 59
            else { return nil }
            offset = sign * (hh * 3600 + mm * 60)
        }
        var fraction = 0.0
        if let f = group(7), let value = Double("0." + f) { fraction = value }
        return base.addingTimeInterval(fraction - TimeInterval(offset))
    }
}
