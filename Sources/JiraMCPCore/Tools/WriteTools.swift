import Foundation

enum WriteTools {
    static var all: [Tool] {
        [
            createIssue, updateIssue, addComment, editComment, transitionIssue, assignIssue, linkIssues,
            addWorklog, moveToSprint, deleteComment, deleteIssue,
        ]
    }

    private static let textFormatNote =
        "Plain text; Markdown headings, lists (nested by indenting 2 spaces; `- [ ]` task lists), **bold**, *italic*, ~~strike~~, `code`, code blocks, > quotes and links are converted to Jira formatting on Jira Cloud. On Server/Data Center, Jira wiki markup is used as-is."

    // MARK: - Issues

    static let createIssue = Tool(
        name: "jira_create_issue",
        title: "Create issue",
        description: """
            Creates a new issue. If unsure which fields a project requires, call jira_get_create_metadata first. \
            Custom fields go in `fields`, e.g. {"customfield_10016": 5}. To create a sub-task, set `parent_key` and a sub-task issue type.
            """,
        kind: .write,
        destructive: false,
        inputSchema: Schema.object(
            [
                "project_key": Schema.string("Project key, e.g. ABC."),
                "issue_type": Schema.string("Issue type name or id, e.g. Task, Bug, Story, Epic, Sub-task."),
                "summary": Schema.string("One-line title."),
                "description": Schema.string("Description. " + textFormatNote),
                "assignee": Schema.string("Who to assign: \"me\", an email, display name, accountId (Cloud) or username (Server/DC)."),
                "priority": Schema.string("Priority name, e.g. High."),
                "labels": Schema.stringArray("Labels (no spaces)."),
                "components": Schema.stringArray("Component names."),
                "parent_key": Schema.string("Parent issue key (for sub-tasks, or the epic on Jira Cloud)."),
                "due_date": Schema.string("Due date as YYYY-MM-DD."),
                "fields": Schema.anyObject("Any other fields in Jira's REST format, keyed by field id."),
            ], required: ["project_key", "issue_type", "summary"])
    ) { args, ctx in
        let client = ctx.client
        var fields: [String: JSONValue] = [
            "project": ["key": .string(try args.string("project_key").uppercased())],
            "issuetype": JiraClient.idOrName(try args.string("issue_type")),
            "summary": .string(try args.string("summary")),
        ]
        if let d = try args.optionalString("description"), !d.isEmpty { fields["description"] = client.richText(d) }
        if let a = try args.optionalString("assignee"), !a.isEmpty { fields["assignee"] = try await client.resolveUser(a) }
        if let p = try args.optionalString("priority"), !p.isEmpty { fields["priority"] = JiraClient.idOrName(p) }
        if let l = try args.stringList("labels") { fields["labels"] = .array(l.map { .string($0) }) }
        if let c = try args.stringList("components") { fields["components"] = .array(c.map { JiraClient.idOrName($0) }) }
        if let parent = try args.optionalString("parent_key"), !parent.isEmpty {
            fields["parent"] = ["key": .string(try JiraClient.issueKey(parent))]
        }
        if let due = try args.optionalString("due_date"), !due.isEmpty { fields["duedate"] = .string(due) }
        for (k, v) in try args.object("fields") ?? [:] { fields[k] = v }

        let result = try await client.request("POST", client.api("issue"), body: ["fields": .object(fields)])
        let key = result["key"]?.stringValue ?? ""
        return .json(["created": .string(key), "id": result["id"] ?? .null, "url": .string(client.browseURL(key))])
    }

    static let updateIssue = Tool(
        name: "jira_update_issue",
        title: "Update issue",
        description: """
            Edits fields of an existing issue. Only the fields you pass are changed. \
            Use jira_transition_issue to change status and jira_assign_issue to change the assignee. \
            Custom fields go in `fields`, e.g. {"customfield_10016": 8}.
            """,
        kind: .write,
        idempotent: true,
        inputSchema: Schema.object(
            [
                "issue_key": Schema.string("Issue key, e.g. ABC-123."),
                "summary": Schema.string("New title."),
                "description": Schema.string("New description (replaces the old one). " + textFormatNote),
                "priority": Schema.string("Priority name."),
                "labels": Schema.stringArray("Replace all labels with these."),
                "add_labels": Schema.stringArray("Labels to add."),
                "remove_labels": Schema.stringArray("Labels to remove."),
                "components": Schema.stringArray("Replace components with these names."),
                "due_date": Schema.string("Due date as YYYY-MM-DD, or empty string to clear."),
                "fields": Schema.anyObject("Any other fields in Jira's REST format, keyed by field id."),
            ], required: ["issue_key"])
    ) { args, ctx in
        let client = ctx.client
        let key = try JiraClient.issueKey(try args.string("issue_key"))
        var fields: [String: JSONValue] = [:]
        var update: [String: JSONValue] = [:]
        if let s = try args.optionalString("summary"), !s.isEmpty { fields["summary"] = .string(s) }
        if let d = try args.optionalString("description") { fields["description"] = d.isEmpty ? .null : client.richText(d) }
        if let p = try args.optionalString("priority"), !p.isEmpty { fields["priority"] = JiraClient.idOrName(p) }
        if let l = try args.stringList("labels") { fields["labels"] = .array(l.map { .string($0) }) }
        if let c = try args.stringList("components") { fields["components"] = .array(c.map { JiraClient.idOrName($0) }) }
        if let due = try args.optionalString("due_date") { fields["duedate"] = due.isEmpty ? .null : .string(due) }
        var labelOps: [JSONValue] = []
        for l in try args.stringList("add_labels") ?? [] { labelOps.append(["add": .string(l)]) }
        for l in try args.stringList("remove_labels") ?? [] { labelOps.append(["remove": .string(l)]) }
        if !labelOps.isEmpty {
            if fields["labels"] != nil { throw ToolArgumentError("Use either “labels” or “add_labels”/“remove_labels”, not both.") }
            update["labels"] = .array(labelOps)
        }
        for (k, v) in try args.object("fields") ?? [:] { fields[k] = v }
        guard !fields.isEmpty || !update.isEmpty else {
            throw ToolArgumentError("Nothing to update: pass at least one field to change.")
        }
        var body: [String: JSONValue] = [:]
        if !fields.isEmpty { body["fields"] = .object(fields) }
        if !update.isEmpty { body["update"] = .object(update) }
        try await client.request("PUT", client.api("issue/\(JiraClient.segment(key))"), body: .object(body))
        return .json([
            "updated": .string(key), "url": .string(client.browseURL(key)),
            "changedFields": .array((Array(fields.keys) + Array(update.keys)).sorted().map { .string($0) }),
        ])
    }

    static let addComment = Tool(
        name: "jira_add_comment",
        title: "Add comment",
        description: "Adds a comment to an issue. " + textFormatNote,
        kind: .write,
        destructive: false,
        inputSchema: Schema.object(
            [
                "issue_key": Schema.string("Issue key, e.g. ABC-123."),
                "body": Schema.string("Comment text."),
            ], required: ["issue_key", "body"])
    ) { args, ctx in
        let client = ctx.client
        let key = try JiraClient.issueKey(try args.string("issue_key"))
        let result = try await client.request(
            "POST", client.api("issue/\(JiraClient.segment(key))/comment"), body: ["body": client.richText(try args.text("body"))])
        let id = result["id"]?.stringValue ?? ""
        return .json([
            "commented": .string(key), "commentId": .string(id),
            "url": .string(client.browseURL(key) + "?focusedCommentId=\(id)"),
        ])
    }

    static let editComment = Tool(
        name: "jira_edit_comment",
        title: "Edit comment",
        description: "Replaces the text of an existing comment. " + textFormatNote,
        kind: .write,
        idempotent: true,
        inputSchema: Schema.object(
            [
                "issue_key": Schema.string("Issue key, e.g. ABC-123."),
                "comment_id": Schema.string("Comment id (from jira_get_comments)."),
                "body": Schema.string("New comment text."),
            ], required: ["issue_key", "comment_id", "body"])
    ) { args, ctx in
        let client = ctx.client
        let key = try JiraClient.issueKey(try args.string("issue_key"))
        let id = try args.string("comment_id")
        try await client.request(
            "PUT", client.api("issue/\(JiraClient.segment(key))/comment/\(JiraClient.segment(id))"),
            body: ["body": client.richText(try args.text("body"))])
        return .json(["edited": .string(id), "issue": .string(key)])
    }

    static let transitionIssue = Tool(
        name: "jira_transition_issue",
        title: "Change issue status",
        description: """
            Moves an issue through its workflow (e.g. to “In Progress” or “Done”). `transition` can be the transition name, \
            its id, or the name of the target status. Use jira_get_transitions to see what is available.
            """,
        kind: .write,
        inputSchema: Schema.object(
            [
                "issue_key": Schema.string("Issue key, e.g. ABC-123."),
                "transition": Schema.string("Transition name or id, or target status name."),
                "comment": Schema.string("Optional comment to add with the transition."),
                "resolution": Schema.string("Optional resolution name, e.g. Done, Won't Do (when the transition asks for one)."),
                "fields": Schema.anyObject("Other fields the transition screen requires, keyed by field id."),
            ], required: ["issue_key", "transition"])
    ) { args, ctx in
        let client = ctx.client
        let key = try JiraClient.issueKey(try args.string("issue_key"))
        let wanted = try args.string("transition")
        let path = client.api("issue/\(JiraClient.segment(key))/transitions")
        let available = try await client.get(path)["transitions"]?.arrayValue ?? []
        let lower = wanted.lowercased()
        let match = available.first { $0["id"]?.stringValue == wanted }
            ?? available.first { $0["name"]?.stringValue?.lowercased() == lower }
            ?? available.first { $0["to"]?["name"]?.stringValue?.lowercased() == lower }
        guard let transition = match, let id = transition["id"]?.stringValue else {
            let options = available.compactMap { t -> String? in
                guard let n = t["name"]?.stringValue else { return nil }
                return "\(n) → \(t["to"]?["name"]?.stringValue ?? "?")"
            }
            throw ToolArgumentError(
                "No transition “\(wanted)” is available for \(key) right now. Available: \(options.isEmpty ? "none" : options.joined(separator: "; "))")
        }
        var body: [String: JSONValue] = ["transition": ["id": .string(id)]]
        var fields = try args.object("fields") ?? [:]
        if let r = try args.optionalString("resolution"), !r.isEmpty { fields["resolution"] = ["name": .string(r)] }
        if !fields.isEmpty { body["fields"] = .object(fields) }
        if let c = try args.optionalString("comment"), !c.isEmpty {
            body["update"] = ["comment": [["add": ["body": client.richText(c)]]]]
        }
        try await client.request("POST", path, body: .object(body))
        let status = try? await client.get(client.api("issue/\(JiraClient.segment(key))"), query: [("fields", "status")])
        return .json(
            JSONValue.object([
                "issue": .string(key),
                "transition": transition["name"] ?? .string(id),
                "newStatus": status?["fields"]?["status"]?["name"] ?? transition["to"]?["name"] ?? .null,
                "url": .string(client.browseURL(key)),
            ]).compacted())
    }

    static let assignIssue = Tool(
        name: "jira_assign_issue",
        title: "Assign issue",
        description: "Assigns an issue to someone, or unassigns it. `assignee` can be \"me\", \"unassigned\", an email, a display name, an accountId (Cloud) or a username (Server/DC).",
        kind: .write,
        idempotent: true,
        inputSchema: Schema.object(
            [
                "issue_key": Schema.string("Issue key, e.g. ABC-123."),
                "assignee": Schema.string("Who to assign, or \"unassigned\"."),
            ], required: ["issue_key", "assignee"])
    ) { args, ctx in
        let client = ctx.client
        let key = try JiraClient.issueKey(try args.string("issue_key"))
        // A missing or empty assignee must not silently unassign the issue;
        // unassigning takes an explicit "unassigned" (or "none").
        guard let assignee = try args.optionalString("assignee")?.trimmingCharacters(in: .whitespacesAndNewlines),
            !assignee.isEmpty
        else {
            throw ToolArgumentError(
                "Missing required argument “assignee”. Pass \"me\", an email, display name, accountId or username — or \"unassigned\" to remove the assignee.")
        }
        let user = try await client.resolveUser(assignee)
        let idKey = client.isCloud ? "accountId" : "name"
        let body: JSONValue = user.isNull ? .object([idKey: .null]) : user
        try await client.request("PUT", client.api("issue/\(JiraClient.segment(key))/assignee"), body: body)
        return .json(["issue": .string(key), "assignee": user.isNull ? "Unassigned" : user, "url": .string(client.browseURL(key))])
    }

    static let linkIssues = Tool(
        name: "jira_link_issues",
        title: "Link issues",
        description: """
            Links two issues. The link reads “<issue_key> <outward phrase> <target_issue_key>”, \
            e.g. with link_type “Blocks”: “ABC-1 blocks ABC-2”. Use jira_list_link_types to see the available types.
            """,
        kind: .write,
        destructive: false,
        inputSchema: Schema.object(
            [
                "issue_key": Schema.string("The issue the relationship starts from, e.g. ABC-1."),
                "link_type": Schema.string("Link type name, e.g. Blocks, Relates, Duplicate, Cloners."),
                "target_issue_key": Schema.string("The other issue, e.g. ABC-2."),
                "comment": Schema.string("Optional comment to add to the issue."),
            ], required: ["issue_key", "link_type", "target_issue_key"])
    ) { args, ctx in
        let client = ctx.client
        let from = try JiraClient.issueKey(try args.string("issue_key"))
        let to = try JiraClient.issueKey(try args.string("target_issue_key"))
        let typeName = try args.string("link_type")
        // Resolve the type by name or by its inward/outward phrase.
        let types = (try await client.get(client.api("issueLinkType")))["issueLinkTypes"]?.arrayValue ?? []
        let lower = typeName.lowercased()
        var found = types.first { $0["name"]?.stringValue?.lowercased() == lower }
            ?? types.first { $0["outward"]?.stringValue?.lowercased() == lower }
        var reversed = false
        if found == nil, let inward = types.first(where: { $0["inward"]?.stringValue?.lowercased() == lower }) {
            found = inward
            reversed = true  // "is blocked by" → swap the issues
        }
        guard let type = found, let name = type["name"]?.stringValue else {
            let names = types.compactMap { $0["name"]?.stringValue }.joined(separator: ", ")
            throw ToolArgumentError("Unknown link type “\(typeName)”. Available: \(names)")
        }
        let (subject, object) = reversed ? (to, from) : (from, to)
        // Jira's REST API names are counter-intuitive: the issue given as
        // `inwardIssue` is the one that shows the *outward* phrase.
        var body: [String: JSONValue] = [
            "type": ["name": .string(name)],
            "inwardIssue": ["key": .string(subject)],
            "outwardIssue": ["key": .string(object)],
        ]
        if let c = try args.optionalString("comment"), !c.isEmpty { body["comment"] = ["body": client.richText(c)] }
        try await client.request("POST", client.api("issueLink"), body: .object(body))
        let phrase = type["outward"]?.stringValue ?? name
        return .json(["linked": .string("\(subject) \(phrase) \(object)")])
    }

    static let addWorklog = Tool(
        name: "jira_add_worklog",
        title: "Log work",
        description: "Logs time spent on an issue.",
        kind: .write,
        destructive: false,
        inputSchema: Schema.object(
            [
                "issue_key": Schema.string("Issue key, e.g. ABC-123."),
                "time_spent": Schema.string("Duration in Jira format, e.g. \"1h 30m\", \"2d\", \"45m\"."),
                "started": Schema.string("When the work started (ISO 8601, e.g. 2024-05-01T09:00:00Z or 2024-05-01T09:00:00+02:00; a date like 2024-05-01 or a time without zone is taken as UTC). Defaults to now."),
                "comment": Schema.string("Optional description of the work."),
            ], required: ["issue_key", "time_spent"])
    ) { args, ctx in
        let client = ctx.client
        let key = try JiraClient.issueKey(try args.string("issue_key"))
        var body: [String: JSONValue] = ["timeSpent": .string(try args.string("time_spent"))]
        if let started = try args.optionalString("started")?.trimmingCharacters(in: .whitespacesAndNewlines), !started.isEmpty {
            body["started"] = .string(try JiraClient.jiraTimestamp(started))
        } else {
            body["started"] = .string(JiraClient.jiraTimestamp(Date()))
        }
        if let c = try args.optionalString("comment"), !c.isEmpty { body["comment"] = client.richText(c) }
        let result = try await client.request("POST", client.api("issue/\(JiraClient.segment(key))/worklog"), body: .object(body))
        return .json(["issue": .string(key), "worklogId": result["id"] ?? .null, "timeSpent": result["timeSpent"] ?? .null])
    }

    static let moveToSprint = Tool(
        name: "jira_move_issues_to_sprint",
        title: "Move issues to sprint",
        description: "Moves issues into a sprint, or back to the backlog (set `sprint_id` to \"backlog\").",
        kind: .write,
        idempotent: true,
        inputSchema: Schema.object(
            [
                "sprint_id": Schema.string("Sprint id (from jira_list_sprints), or \"backlog\"."),
                "issue_keys": Schema.stringArray("Issue keys to move (max 50)."),
            ], required: ["sprint_id", "issue_keys"])
    ) { args, ctx in
        let sprint = try args.string("sprint_id")
        let keys = try (args.stringList("issue_keys") ?? []).map(JiraClient.issueKey)
        guard !keys.isEmpty else { throw ToolArgumentError("“issue_keys” must contain at least one issue key.") }
        guard keys.count <= 50 else { throw ToolArgumentError("Jira accepts at most 50 issues per move.") }
        let body: JSONValue = ["issues": .array(keys.map { .string($0) })]
        if sprint.lowercased() == "backlog" {
            try await ctx.client.request("POST", "/rest/agile/1.0/backlog/issue", body: body)
        } else {
            guard let id = Int(sprint) else { throw ToolArgumentError("“sprint_id” must be a number or \"backlog\".") }
            try await ctx.client.request("POST", "/rest/agile/1.0/sprint/\(id)/issue", body: body)
        }
        return .json(["moved": .array(keys.map { .string($0) }), "to": .string(sprint.lowercased() == "backlog" ? "backlog" : "sprint \(sprint)")])
    }

    // MARK: - Deletes (separate opt-in)

    static let deleteComment = Tool(
        name: "jira_delete_comment",
        title: "Delete comment",
        description: "Permanently deletes a comment. This cannot be undone.",
        kind: .delete,
        idempotent: true,
        inputSchema: Schema.object(
            [
                "issue_key": Schema.string("Issue key, e.g. ABC-123."),
                "comment_id": Schema.string("Comment id (from jira_get_comments)."),
            ], required: ["issue_key", "comment_id"])
    ) { args, ctx in
        let key = try JiraClient.issueKey(try args.string("issue_key"))
        let id = try args.string("comment_id")
        try await ctx.client.request("DELETE", ctx.client.api("issue/\(JiraClient.segment(key))/comment/\(JiraClient.segment(id))"))
        return .json(["deletedComment": .string(id), "issue": .string(key)])
    }

    static let deleteIssue = Tool(
        name: "jira_delete_issue",
        title: "Delete issue",
        description: "Permanently deletes an issue. This cannot be undone — prefer closing it with jira_transition_issue unless the user explicitly asked to delete.",
        kind: .delete,
        idempotent: true,
        inputSchema: Schema.object(
            [
                "issue_key": Schema.string("Issue key, e.g. ABC-123."),
                "delete_subtasks": Schema.boolean("Also delete its sub-tasks (required if it has any).", default: false),
            ], required: ["issue_key"])
    ) { args, ctx in
        let key = try JiraClient.issueKey(try args.string("issue_key"))
        let subtasks = try args.bool("delete_subtasks", default: false)
        try await ctx.client.request(
            "DELETE", ctx.client.api("issue/\(JiraClient.segment(key))"), query: [("deleteSubtasks", subtasks ? "true" : "false")])
        return .json(["deleted": .string(key)])
    }
}

// MARK: - Raw API access

enum RawAPITool {
    static let tool = Tool(
        name: "jira_api_request",
        title: "Jira REST API request (advanced)",
        description: """
            Calls any Jira REST API endpoint directly, for anything the other tools don't cover \
            (e.g. watchers, versions, components, filters, dashboards, permissions). \
            `path` is relative to the Jira site and must start with /rest/, e.g. /rest/api/2/issue/ABC-1/watchers or /rest/agile/1.0/board/1/configuration. \
            Jira Cloud uses /rest/api/3 (rich text in Atlassian Document Format); Server/Data Center uses /rest/api/2. \
            The user's access setting is enforced: in read-only mode only GET requests (and query-only POSTs such as search) are allowed; \
            DELETE requires the separate “Allow deleting” setting.
            """,
        kind: .read,
        inputSchema: Schema.object(
            [
                "method": Schema.string("HTTP method.", enum: ["GET", "POST", "PUT", "DELETE"]),
                "path": Schema.string("Path starting with /rest/."),
                "query": Schema.anyObject("Query string parameters, e.g. {\"maxResults\": 10}."),
                "body": Schema.anyObject("JSON request body for POST/PUT."),
            ], required: ["method", "path"]),
        advertisedKind: { policy in
            policy.mode == .readOnly ? .read : (policy.allowDelete ? .delete : .write)
        }
    ) { args, ctx in
        let method = try args.string("method").uppercased()
        guard ["GET", "POST", "PUT", "DELETE"].contains(method) else {
            throw ToolArgumentError("“method” must be GET, POST, PUT or DELETE.")
        }
        let path = try args.string("path")
        var query: [(String, String)] = []
        for (k, v) in (try args.object("query") ?? [:]).sorted(by: { $0.key < $1.key }) {
            if let arr = v.arrayValue {
                query.append((k, arr.compactMap(\.displayString).joined(separator: ",")))
            } else if let s = v.displayString {
                query.append((k, s))
            }
        }
        let body = try args.json("body")
        if body != nil && (method == "GET" || method == "DELETE") {
            throw ToolArgumentError("A body can only be sent with POST or PUT.")
        }
        let result = try await ctx.client.request(method, path, query: query, body: body)
        if result.isNull { return .text("Success (HTTP 2xx, no content).") }
        return .json(result)
    }
}
