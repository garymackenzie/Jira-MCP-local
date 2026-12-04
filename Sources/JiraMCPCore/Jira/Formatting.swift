import Foundation

/// Turns verbose Jira JSON into compact, readable structures. Raw Jira
/// responses are huge (avatars, self links, schema metadata); trimming them
/// keeps Claude's context focused on what matters.
public enum JiraFormat {
    public static let defaultSearchFields = [
        "summary", "status", "issuetype", "priority", "assignee", "reporter", "created", "updated",
        "labels", "parent", "project", "resolution", "duedate",
    ]

    static let knownFields: Set<String> = Set(defaultSearchFields + [
        "description", "comment", "subtasks", "issuelinks", "attachment", "components", "fixVersions",
        "versions", "timetracking", "watches", "votes", "environment", "worklog", "creator",
        "statuscategorychangedate", "lastViewed", "aggregateprogress", "progress", "workratio",
        "aggregatetimespent", "aggregatetimeestimate", "aggregatetimeoriginalestimate", "timespent",
        "timeestimate", "timeoriginalestimate", "security", "resolutiondate", "issuerestriction",
        "thumbnail", "statusCategory",
    ])

    public static func browseURL(_ key: String, baseURL: URL) -> String {
        var base = baseURL.absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        return "\(base)/browse/\(key)"
    }

    /// A short representation of a user (Cloud: accountId; Server/DC: username).
    public static func user(_ value: JSONValue?) -> JSONValue? {
        guard let value, !value.isNull else { return nil }
        var out: [String: JSONValue] = [:]
        if let n = value["displayName"]?.stringValue { out["name"] = .string(n) }
        if let id = value["accountId"]?.stringValue { out["accountId"] = .string(id) }
        if let username = value["name"]?.stringValue { out["username"] = .string(username) }
        if let email = value["emailAddress"]?.stringValue, !email.isEmpty { out["email"] = .string(email) }
        if let active = value["active"], active == .bool(false) { out["active"] = false }
        return out.isEmpty ? nil : .object(out)
    }

    static func userName(_ value: JSONValue?) -> JSONValue? {
        guard let value, !value.isNull else { return nil }
        if let name = value["displayName"]?.stringValue { return .string(name) }
        return user(value)
    }

    /// Reduces arbitrary field values (custom fields etc.) to their essence.
    public static func simplify(_ value: JSONValue) -> JSONValue {
        switch value {
        case .object(let o):
            if o["type"]?.stringValue == "doc" { return .string(ADF.text(from: value)) }
            if let d = o["displayName"]?.stringValue { return .string(d) }
            if let key = o["key"]?.stringValue, o["fields"] != nil {
                let summary = o["fields"]?["summary"]?.stringValue
                return summary.map { .string("\(key): \($0)") } ?? .string(key)
            }
            if let v = o["value"] {
                if let child = o["child"]?["value"]?.stringValue, let s = v.stringValue { return .string("\(s) → \(child)") }
                return simplify(v)
            }
            if let n = o["name"]?.stringValue { return .string(n) }
            if let k = o["key"]?.stringValue { return .string(k) }
            var out: [String: JSONValue] = [:]
            for (k, v) in o where !["self", "avatarUrls", "iconUrl", "expand"].contains(k) {
                out[k] = simplify(v)
            }
            return .object(out)
        case .array(let a):
            return .array(a.map(simplify))
        default:
            return value
        }
    }

    /// Compact summary used in search results and lists.
    public static func issueSummary(_ issue: JSONValue, baseURL: URL, extraFields: [String] = []) -> JSONValue {
        let f = issue["fields"] ?? [:]
        let key = issue["key"]?.stringValue ?? ""
        var out: [String: JSONValue] = [
            "key": .string(key),
            "url": .string(browseURL(key, baseURL: baseURL)),
        ]
        out["summary"] = f["summary"]
        out["status"] = f["status"]?["name"]
        out["type"] = f["issuetype"]?["name"]
        out["priority"] = f["priority"]?["name"]
        if let assignee = userName(f["assignee"]) {
            out["assignee"] = assignee
        } else if f["assignee"] != nil {
            out["assignee"] = .string("Unassigned")
        }
        out["reporter"] = userName(f["reporter"])
        out["created"] = f["created"]
        out["updated"] = f["updated"]
        out["due"] = f["duedate"]
        out["resolution"] = f["resolution"]?["name"]
        out["project"] = f["project"]?["key"]
        if let labels = f["labels"]?.arrayValue, !labels.isEmpty { out["labels"] = .array(labels) }
        if let parent = f["parent"], let pk = parent["key"]?.stringValue {
            let ps = parent["fields"]?["summary"]?.stringValue
            out["parent"] = .string(ps.map { "\(pk): \($0)" } ?? pk)
        }
        // Default fields are already shown above under friendlier names; any
        // other requested field (custom or standard, e.g. components) is added
        // in simplified form (ADF rich text becomes plain text).
        let alreadyShown = Set(defaultSearchFields)
        for field in extraFields where !alreadyShown.contains(field) {
            if let v = f[field], !v.isNull { out[field] = simplify(v) }
        }
        return JSONValue.object(out).compacted()
    }

    /// Detailed view of a single issue.
    public static func issueDetail(_ issue: JSONValue, baseURL: URL, commentLimit: Int = 10) -> JSONValue {
        let f = issue["fields"] ?? [:]
        guard case .object(var out) = issueSummary(issue, baseURL: baseURL) else { return issue }
        out["id"] = issue["id"]

        if let d = f["description"], !d.isNull { out["description"] = .string(ADF.text(from: d)) }
        if let e = f["environment"], !e.isNull { out["environment"] = .string(ADF.text(from: e)) }
        out["components"] = names(f["components"])
        out["fixVersions"] = names(f["fixVersions"])
        out["affectsVersions"] = names(f["versions"])
        out["resolved"] = f["resolutiondate"]
        out["creator"] = userName(f["creator"])

        if let tt = f["timetracking"]?.objectValue, !tt.isEmpty {
            var t: [String: JSONValue] = [:]
            t["originalEstimate"] = tt["originalEstimate"]
            t["remaining"] = tt["remainingEstimate"]
            t["spent"] = tt["timeSpent"]
            out["timeTracking"] = .object(t)
        }

        if let subtasks = f["subtasks"]?.arrayValue, !subtasks.isEmpty {
            out["subtasks"] = .array(subtasks.map { st in
                JSONValue.object([
                    "key": st["key"] ?? .null,
                    "summary": st["fields"]?["summary"] ?? .null,
                    "status": st["fields"]?["status"]?["name"] ?? .null,
                ]).compacted()
            })
        }

        if let links = f["issuelinks"]?.arrayValue, !links.isEmpty {
            out["links"] = .array(links.compactMap { link -> JSONValue? in
                let type = link["type"]
                if let o = link["outwardIssue"] {
                    return .object([
                        "relation": type?["outward"] ?? .null, "key": o["key"] ?? .null,
                        "summary": o["fields"]?["summary"] ?? .null, "status": o["fields"]?["status"]?["name"] ?? .null,
                    ]).compacted()
                }
                if let i = link["inwardIssue"] {
                    return .object([
                        "relation": type?["inward"] ?? .null, "key": i["key"] ?? .null,
                        "summary": i["fields"]?["summary"] ?? .null, "status": i["fields"]?["status"]?["name"] ?? .null,
                    ]).compacted()
                }
                return nil
            })
        }

        if let attachments = f["attachment"]?.arrayValue, !attachments.isEmpty {
            out["attachments"] = .array(attachments.map { a in
                JSONValue.object([
                    "id": a["id"] ?? .null,
                    "filename": a["filename"] ?? .null,
                    "size": a["size"] ?? .null,
                    "mimeType": a["mimeType"] ?? .null,
                    "created": a["created"] ?? .null,
                    "author": userName(a["author"]) ?? .null,
                ]).compacted()
            })
        }

        if let commentField = f["comment"] {
            let all = commentField["comments"]?.arrayValue ?? []
            let total = commentField["total"]?.intValue ?? all.count
            let shown = all.suffix(max(0, commentLimit))
            if !shown.isEmpty { out["comments"] = .array(shown.map(comment)) }
            if total > shown.count {
                out["commentsNote"] = .string("Showing the latest \(shown.count) of \(total) comments. Use jira_get_comments for more.")
            }
        }

        if let changelog = issue["changelog"]?["histories"]?.arrayValue, !changelog.isEmpty {
            out["recentChanges"] = .array(changelog.suffix(20).map(history))
        }

        let fieldNames = issue["names"]?.objectValue ?? [:]
        var custom: [String: JSONValue] = [:]
        for (k, v) in f.objectValue ?? [:] where !knownFields.contains(k) && !v.isNull {
            let simplified = simplify(v)
            if case .array(let a) = simplified, a.isEmpty { continue }
            let label = fieldNames[k]?.stringValue.map { "\($0) (\(k))" } ?? k
            custom[label] = simplified
        }
        if !custom.isEmpty { out["otherFields"] = .object(custom) }
        return JSONValue.object(out).compacted()
    }

    public static func comment(_ c: JSONValue) -> JSONValue {
        var out: [String: JSONValue] = [:]
        out["id"] = c["id"]
        out["author"] = userName(c["author"])
        out["created"] = c["created"]
        if let u = c["updated"], u != c["created"] { out["updated"] = u }
        out["body"] = .string(ADF.text(from: c["body"]))
        if let vis = c["visibility"]?["value"] { out["visibility"] = vis }
        return JSONValue.object(out).compacted()
    }

    static func history(_ h: JSONValue) -> JSONValue {
        let items = (h["items"]?.arrayValue ?? []).map { item in
            JSONValue.object([
                "field": item["field"] ?? .null,
                "from": item["fromString"] ?? .null,
                "to": item["toString"] ?? .null,
            ]).compacted()
        }
        return JSONValue.object([
            "author": userName(h["author"]) ?? .null,
            "created": h["created"] ?? .null,
            "changes": .array(items),
        ]).compacted()
    }

    static func names(_ value: JSONValue?) -> JSONValue? {
        guard let arr = value?.arrayValue, !arr.isEmpty else { return nil }
        return .array(arr.compactMap { $0["name"] ?? $0["value"] })
    }
}
