import Foundation

enum ReadTools {
    static var all: [Tool] {
        [
            whoAmI, searchIssues, getIssue, getComments, getTransitions, listProjects, getProject,
            searchUsers, getCreateMetadata, listFields, listLinkTypes, listBoards, listSprints, getSprintIssues,
        ]
    }

    // MARK: - Identity

    static let whoAmI = Tool(
        name: "jira_whoami",
        title: "Who am I",
        description: "Shows which Jira site and account this server is connected to, and whether changes are allowed (read-only or read & write). Use this to check the connection.",
        kind: .read,
        inputSchema: Schema.object([:])
    ) { _, ctx in
        let me = try await ctx.client.myself()
        var out: [String: JSONValue] = [
            "site": .string(ctx.client.settings.baseURL.absoluteString),
            "deployment": .string(ctx.client.deployment.displayName),
            "accessMode": .string(ctx.policy.mode.displayName),
            "deletingAllowed": .bool(ctx.policy.allowDelete),
        ]
        out["user"] = JiraFormat.user(me)
        out["timeZone"] = me["timeZone"]
        return .json(.object(out))
    }

    // MARK: - Issues

    static let searchIssues = Tool(
        name: "jira_search_issues",
        title: "Search issues (JQL)",
        description: """
            Searches Jira issues with JQL (Jira Query Language) and returns a compact summary of each match.
            Examples: `project = ABC AND status != Done ORDER BY updated DESC`, `assignee = currentUser() AND resolution = Unresolved`, `text ~ "login bug" AND created >= -14d`.
            Results are paged: pass `next_page_token` from the previous result to get more.
            """,
        kind: .read,
        inputSchema: Schema.object(
            [
                "jql": Schema.string("JQL query. Include at least one condition (e.g. project = ABC)."),
                "max_results": Schema.integer("Results per page (1-100).", minimum: 1, maximum: 100, default: 25),
                "fields": Schema.stringArray(
                    "Extra fields to include, e.g. [\"customfield_10016\", \"components\"]. Common fields are always included."),
                "next_page_token": Schema.string("Token from a previous result to fetch the next page."),
            ], required: ["jql"])
    ) { args, ctx in
        let jql = try args.optionalString("jql") ?? ""
        let max = try args.int("max_results", default: 25, range: 1...100)
        let extra = try args.stringList("fields") ?? []
        let fields = Array(Set(JiraFormat.defaultSearchFields + extra)).sorted()
        let page = try await ctx.client.search(
            jql: jql, fields: fields, maxResults: max, pageToken: try args.optionalString("next_page_token"))
        var out: [String: JSONValue] = [
            "issues": .array(page.issues.map { JiraFormat.issueSummary($0, baseURL: ctx.client.settings.baseURL, extraFields: extra) }),
            "count": .int(page.issues.count),
        ]
        if let total = page.total { out["total"] = .int(total) }
        if let next = page.nextPageToken { out["next_page_token"] = .string(next) } else { out["is_last_page"] = true }
        if let note = page.note { out["note"] = .string(note) }
        return .json(.object(out))
    }

    static let getIssue = Tool(
        name: "jira_get_issue",
        title: "Get issue",
        description: "Gets full details of one issue: description, status, people, dates, sub-tasks, links, attachments, the latest comments and all non-empty custom fields (with their names). Optionally includes the recent change history.",
        kind: .read,
        inputSchema: Schema.object(
            [
                "issue_key": Schema.string("Issue key, e.g. ABC-123."),
                "comment_limit": Schema.integer("How many of the latest comments to include (0-50).", minimum: 0, maximum: 50, default: 10),
                "include_history": Schema.boolean("Include the recent change history (who changed what, when).", default: false),
                "raw": Schema.boolean("Return Jira's raw JSON instead of the summarised view (large).", default: false),
            ], required: ["issue_key"])
    ) { args, ctx in
        let key = try JiraClient.issueKey(try args.string("issue_key"))
        var expand = ["names"]
        if try args.bool("include_history", default: false) { expand.append("changelog") }
        let issue = try await ctx.client.get(
            ctx.client.api("issue/\(JiraClient.segment(key))"),
            query: [("expand", expand.joined(separator: ","))])
        if try args.bool("raw", default: false) { return .json(issue) }
        let limit = try args.int("comment_limit", default: 10, range: 0...50)
        return .json(JiraFormat.issueDetail(issue, baseURL: ctx.client.settings.baseURL, commentLimit: limit))
    }

    static let getComments = Tool(
        name: "jira_get_comments",
        title: "Get comments",
        description: "Lists comments on an issue, newest last. Use `start_at` to page through long discussions.",
        kind: .read,
        inputSchema: Schema.object(
            [
                "issue_key": Schema.string("Issue key, e.g. ABC-123."),
                "max_results": Schema.integer("Comments to return (1-100).", minimum: 1, maximum: 100, default: 50),
                "start_at": Schema.integer("Index of the first comment (0 = oldest). Defaults to showing the latest comments.", minimum: 0),
            ], required: ["issue_key"])
    ) { args, ctx in
        let key = try JiraClient.issueKey(try args.string("issue_key"))
        let limit = try args.int("max_results", default: 50, range: 1...100)
        let path = ctx.client.api("issue/\(JiraClient.segment(key))/comment")
        func fetch(_ startAt: Int) async throws -> JSONValue {
            try await ctx.client.get(path, query: [("startAt", String(startAt)), ("maxResults", String(limit))])
        }
        var startAt = 0
        var result: JSONValue
        if let requested = try args.optionalInt("start_at") {
            startAt = max(0, requested)
            result = try await fetch(startAt)
        } else {
            // Default to the most recent comments: the first page is all of
            // them unless there are more than `limit`, in which case fetch
            // the last page instead.
            result = try await fetch(0)
            if let total = result["total"]?.intValue, total > limit {
                startAt = total - limit
                result = try await fetch(startAt)
            }
        }
        let comments = result["comments"]?.arrayValue ?? []
        return .json([
            "issue": .string(key),
            "total": result["total"] ?? .int(startAt + comments.count),
            "startAt": .int(startAt),
            "comments": .array(comments.map(JiraFormat.comment)),
        ])
    }

    static let getTransitions = Tool(
        name: "jira_get_transitions",
        title: "Get available transitions",
        description: "Lists the workflow transitions currently available for an issue (e.g. “Start Progress”, “Done”) and the status each leads to, including any fields the transition requires.",
        kind: .read,
        inputSchema: Schema.object(["issue_key": Schema.string("Issue key, e.g. ABC-123.")], required: ["issue_key"])
    ) { args, ctx in
        let key = try JiraClient.issueKey(try args.string("issue_key"))
        let result = try await ctx.client.get(
            ctx.client.api("issue/\(JiraClient.segment(key))/transitions"), query: [("expand", "transitions.fields")])
        let transitions = (result["transitions"]?.arrayValue ?? []).map { t -> JSONValue in
            var required: [JSONValue] = []
            for (fieldId, field) in t["fields"]?.objectValue ?? [:] where field["required"]?.boolValue == true {
                required.append(.string("\(field["name"]?.stringValue ?? fieldId) (\(fieldId))"))
            }
            return JSONValue.object([
                "id": t["id"] ?? .null,
                "name": t["name"] ?? .null,
                "toStatus": t["to"]?["name"] ?? .null,
                "requiredFields": .array(required),
            ]).compacted()
        }
        return .json(["issue": .string(key), "transitions": .array(transitions)])
    }

    // MARK: - Projects & metadata

    static let listProjects = Tool(
        name: "jira_list_projects",
        title: "List projects",
        description: "Lists Jira projects visible to the user, optionally filtered by name or key.",
        kind: .read,
        inputSchema: Schema.object([
            "query": Schema.string("Optional text to filter project names/keys."),
            "max_results": Schema.integer("Maximum projects to return (1-200).", minimum: 1, maximum: 200, default: 50),
        ])
    ) { args, ctx in
        let query = try args.optionalString("query")?.trimmingCharacters(in: .whitespaces) ?? ""
        let max = try args.int("max_results", default: 50, range: 1...200)
        var projects: [JSONValue]
        if ctx.client.isCloud {
            var params: [(String, String)] = [("maxResults", String(max)), ("orderBy", "name")]
            if !query.isEmpty { params.append(("query", query)) }
            let result = try await ctx.client.get("/rest/api/3/project/search", query: params)
            projects = result["values"]?.arrayValue ?? []
        } else {
            let result = try await ctx.client.get("/rest/api/2/project")
            projects = result.arrayValue ?? []
            if !query.isEmpty {
                let q = query.lowercased()
                projects = projects.filter {
                    ($0["name"]?.stringValue?.lowercased().contains(q) ?? false)
                        || ($0["key"]?.stringValue?.lowercased().contains(q) ?? false)
                }
            }
        }
        let list = projects.prefix(max).map { p in
            JSONValue.object([
                "key": p["key"] ?? .null,
                "name": p["name"] ?? .null,
                "id": p["id"] ?? .null,
                "type": p["projectTypeKey"] ?? .null,
                "category": p["projectCategory"]?["name"] ?? .null,
            ]).compacted()
        }
        return .json(["projects": .array(Array(list)), "count": .int(list.count)])
    }

    static let getProject = Tool(
        name: "jira_get_project",
        title: "Get project",
        description: "Gets a project's details: lead, issue types, components and versions.",
        kind: .read,
        inputSchema: Schema.object(["project_key": Schema.string("Project key, e.g. ABC.")], required: ["project_key"])
    ) { args, ctx in
        let key = try args.string("project_key").uppercased()
        let p = try await ctx.client.get(ctx.client.api("project/\(JiraClient.segment(key))"))
        let issueTypes = (p["issueTypes"]?.arrayValue ?? []).map { t in
            JSONValue.object(["id": t["id"] ?? .null, "name": t["name"] ?? .null, "subtask": t["subtask"] ?? .null]).compacted()
        }
        let components = (p["components"]?.arrayValue ?? []).map { c in
            JSONValue.object(["id": c["id"] ?? .null, "name": c["name"] ?? .null]).compacted()
        }
        let versions = (p["versions"]?.arrayValue ?? []).suffix(30).map { v in
            JSONValue.object([
                "id": v["id"] ?? .null, "name": v["name"] ?? .null, "released": v["released"] ?? .null,
                "releaseDate": v["releaseDate"] ?? .null,
            ]).compacted()
        }
        return .json(
            JSONValue.object([
                "key": p["key"] ?? .null,
                "name": p["name"] ?? .null,
                "id": p["id"] ?? .null,
                "description": p["description"].map { JSONValue.string(ADF.text(from: $0)) } ?? .null,
                "lead": JiraFormat.user(p["lead"]) ?? .null,
                "type": p["projectTypeKey"] ?? .null,
                "issueTypes": .array(issueTypes),
                "components": .array(components),
                "versions": .array(Array(versions)),
            ]).compacted())
    }

    static let searchUsers = Tool(
        name: "jira_search_users",
        title: "Search users",
        description: "Finds Jira users by name, email or username. Returns the accountId (Cloud) or username (Server/DC) needed for assigning issues. Optionally limit to users who can be assigned issues in a project.",
        kind: .read,
        inputSchema: Schema.object(
            [
                "query": Schema.string("Name, email address or username to search for."),
                "assignable_to_project": Schema.string("Optional project key: only return users who can be assigned issues there."),
                "max_results": Schema.integer("Maximum users (1-50).", minimum: 1, maximum: 50, default: 20),
            ], required: ["query"])
    ) { args, ctx in
        let users = try await ctx.client.searchUsers(
            try args.string("query"),
            assignableToProject: try args.optionalString("assignable_to_project")?.uppercased(),
            maxResults: try args.int("max_results", default: 20, range: 1...50))
        return .json(["users": .array(users.compactMap { JiraFormat.user($0) })])
    }

    static let getCreateMetadata = Tool(
        name: "jira_get_create_metadata",
        title: "Get fields for creating issues",
        description: """
            Shows what is needed to create an issue in a project. Without `issue_type` it lists the project's issue types; \
            with `issue_type` it lists that type's fields (required ones first) with allowed values. \
            Use this before jira_create_issue to find required and custom fields.
            """,
        kind: .read,
        inputSchema: Schema.object(
            [
                "project_key": Schema.string("Project key, e.g. ABC."),
                "issue_type": Schema.string("Issue type name or id, e.g. Bug, Story, Task."),
            ], required: ["project_key"])
    ) { args, ctx in
        let project = try args.string("project_key").uppercased()
        let base = ctx.client.api("issue/createmeta/\(JiraClient.segment(project))/issuetypes")
        let typesResult = try await ctx.client.get(base, query: [("maxResults", "100")])
        let types = typesResult["issueTypes"]?.arrayValue ?? typesResult["values"]?.arrayValue ?? []

        guard let wanted = try args.optionalString("issue_type")?.trimmingCharacters(in: .whitespaces), !wanted.isEmpty else {
            return .json([
                "project": .string(project),
                "issueTypes": .array(types.map { t in
                    JSONValue.object(["id": t["id"] ?? .null, "name": t["name"] ?? .null, "subtask": t["subtask"] ?? .null]).compacted()
                }),
            ])
        }
        guard let type = types.first(where: {
            $0["id"]?.stringValue == wanted || $0["name"]?.stringValue?.lowercased() == wanted.lowercased()
        }), let typeId = type["id"]?.stringValue else {
            let names = types.compactMap { $0["name"]?.stringValue }.joined(separator: ", ")
            throw ToolArgumentError("Issue type “\(wanted)” not found in \(project). Available: \(names)")
        }
        let fieldsResult = try await ctx.client.get(
            "\(base)/\(JiraClient.segment(typeId))", query: [("maxResults", "200")])
        let fields = fieldsResult["fields"]?.arrayValue ?? fieldsResult["values"]?.arrayValue ?? []
        let formatted = fields.map { f -> (Bool, JSONValue) in
            let required = f["required"]?.boolValue ?? false
            var o: [String: JSONValue] = [
                "id": f["fieldId"] ?? f["key"] ?? .null,
                "name": f["name"] ?? .null,
                "required": .bool(required),
                "type": f["schema"]?["type"] ?? .null,
            ]
            if let items = f["schema"]?["items"] { o["itemType"] = items }
            if let allowed = f["allowedValues"]?.arrayValue, !allowed.isEmpty {
                o["allowedValues"] = .array(allowed.prefix(50).compactMap { $0["name"] ?? $0["value"] ?? $0["key"] })
                if allowed.count > 50 { o["allowedValuesNote"] = .string("\(allowed.count - 50) more not shown") }
            }
            if f["hasDefaultValue"]?.boolValue == true { o["hasDefault"] = true }
            return (required, JSONValue.object(o).compacted())
        }
        let sorted = formatted.filter { $0.0 }.map { $0.1 } + formatted.filter { !$0.0 }.map { $0.1 }
        return .json([
            "project": .string(project),
            "issueType": type["name"] ?? .string(wanted),
            "fields": .array(sorted),
        ])
    }

    static let listFields = Tool(
        name: "jira_list_fields",
        title: "List fields",
        description: "Lists Jira fields with their ids (e.g. find that “Story Points” is customfield_10016). Filter by name with `query`.",
        kind: .read,
        inputSchema: Schema.object([
            "query": Schema.string("Optional text to match field names or ids."),
            "custom_only": Schema.boolean("Only list custom fields.", default: false),
        ])
    ) { args, ctx in
        let q = try args.optionalString("query")?.lowercased().trimmingCharacters(in: .whitespaces) ?? ""
        let customOnly = try args.bool("custom_only", default: false)
        let result = try await ctx.client.get(ctx.client.api("field"))
        let fields = (result.arrayValue ?? []).filter { f in
            if customOnly && f["custom"]?.boolValue != true { return false }
            guard !q.isEmpty else { return true }
            return (f["name"]?.stringValue?.lowercased().contains(q) ?? false)
                || (f["id"]?.stringValue?.lowercased().contains(q) ?? false)
        }.map { f in
            JSONValue.object([
                "id": f["id"] ?? .null,
                "name": f["name"] ?? .null,
                "custom": f["custom"] ?? .null,
                "type": f["schema"]?["type"] ?? .null,
            ]).compacted()
        }
        return .json(["fields": .array(fields), "count": .int(fields.count)])
    }

    static let listLinkTypes = Tool(
        name: "jira_list_link_types",
        title: "List issue link types",
        description: "Lists issue link types (e.g. Blocks: “blocks” / “is blocked by”) for use with jira_link_issues.",
        kind: .read,
        inputSchema: Schema.object([:])
    ) { _, ctx in
        let result = try await ctx.client.get(ctx.client.api("issueLinkType"))
        let types = (result["issueLinkTypes"]?.arrayValue ?? []).map { t in
            JSONValue.object(["name": t["name"] ?? .null, "outward": t["outward"] ?? .null, "inward": t["inward"] ?? .null])
        }
        return .json(["linkTypes": .array(types)])
    }

    // MARK: - Agile

    static let listBoards = Tool(
        name: "jira_list_boards",
        title: "List boards",
        description: "Lists Scrum and Kanban boards, optionally for one project or matching a name.",
        kind: .read,
        inputSchema: Schema.object([
            "project_key": Schema.string("Optional project key."),
            "name": Schema.string("Optional text the board name must contain."),
            "max_results": Schema.integer("Maximum boards (1-100).", minimum: 1, maximum: 100, default: 50),
        ])
    ) { args, ctx in
        var params: [(String, String)] = [("maxResults", String(try args.int("max_results", default: 50, range: 1...100)))]
        if let p = try args.optionalString("project_key"), !p.isEmpty { params.append(("projectKeyOrId", p.uppercased())) }
        if let n = try args.optionalString("name"), !n.isEmpty { params.append(("name", n)) }
        let result = try await ctx.client.get("/rest/agile/1.0/board", query: params)
        let boards = (result["values"]?.arrayValue ?? []).map { b in
            JSONValue.object([
                "id": b["id"] ?? .null, "name": b["name"] ?? .null, "type": b["type"] ?? .null,
                "project": b["location"]?["projectKey"] ?? .null,
            ]).compacted()
        }
        return .json(["boards": .array(boards)])
    }

    static let listSprints = Tool(
        name: "jira_list_sprints",
        title: "List sprints",
        description: "Lists sprints on a Scrum board (use jira_list_boards to find the board id).",
        kind: .read,
        inputSchema: Schema.object(
            [
                "board_id": Schema.integer("Board id."),
                "state": Schema.string("Comma-separated states to include.", enum: ["active", "future", "closed", "active,future", "active,future,closed"]),
                "max_results": Schema.integer("Maximum sprints (1-50).", minimum: 1, maximum: 50, default: 20),
            ], required: ["board_id"])
    ) { args, ctx in
        guard let board = try args.optionalInt("board_id") else { throw ToolArgumentError("Missing required argument “board_id”.") }
        let state = try args.optionalString("state") ?? "active,future"
        let max = try args.int("max_results", default: 20, range: 1...50)
        let path = "/rest/agile/1.0/board/\(board)/sprint"
        var result = try await ctx.client.get(path, query: [("state", state), ("maxResults", String(max))])
        // Closed sprints accumulate; show the most recent ones.
        if state.contains("closed"), result["isLast"]?.boolValue == false, let total = result["total"]?.intValue, total > max {
            result = try await ctx.client.get(
                path, query: [("state", state), ("maxResults", String(max)), ("startAt", String(total - max))])
        }
        let sprints = (result["values"]?.arrayValue ?? []).map { s in
            JSONValue.object([
                "id": s["id"] ?? .null, "name": s["name"] ?? .null, "state": s["state"] ?? .null,
                "start": s["startDate"] ?? .null, "end": s["endDate"] ?? .null, "goal": s["goal"] ?? .null,
            ]).compacted()
        }
        return .json(["boardId": .int(board), "sprints": .array(sprints)])
    }

    static let getSprintIssues = Tool(
        name: "jira_get_sprint_issues",
        title: "Get sprint issues",
        description: "Lists the issues in a sprint, optionally narrowed with extra JQL.",
        kind: .read,
        inputSchema: Schema.object(
            [
                "sprint_id": Schema.integer("Sprint id (from jira_list_sprints)."),
                "jql": Schema.string("Optional extra JQL filter, e.g. assignee = currentUser()."),
                "max_results": Schema.integer("Maximum issues (1-100).", minimum: 1, maximum: 100, default: 50),
                "start_at": Schema.integer("Index of the first issue, for paging.", minimum: 0, default: 0),
            ], required: ["sprint_id"])
    ) { args, ctx in
        guard let sprint = try args.optionalInt("sprint_id") else { throw ToolArgumentError("Missing required argument “sprint_id”.") }
        let max = try args.int("max_results", default: 50, range: 1...100)
        let startAt = try args.int("start_at", default: 0, range: 0...100_000)
        var params: [(String, String)] = [
            ("maxResults", String(max)), ("startAt", String(startAt)),
            ("fields", JiraFormat.defaultSearchFields.joined(separator: ",")),
        ]
        if let jql = try args.optionalString("jql"), !jql.isEmpty { params.append(("jql", jql)) }
        let result = try await ctx.client.get("/rest/agile/1.0/sprint/\(sprint)/issue", query: params)
        let issues = result["issues"]?.arrayValue ?? []
        var out: [String: JSONValue] = [
            "sprintId": .int(sprint),
            "issues": .array(issues.map { JiraFormat.issueSummary($0, baseURL: ctx.client.settings.baseURL) }),
        ]
        if let total = result["total"]?.intValue {
            out["total"] = .int(total)
            if startAt + issues.count < total { out["next_start_at"] = .int(startAt + issues.count) }
        }
        return .json(.object(out))
    }
}
