import Foundation
import XCTest

@testable import JiraMCPCore

final class JiraClientTests: XCTestCase {
    func testSendsAuthAndHeaders() async throws {
        let transport = MockTransport { _ in .json(["displayName": "Ann"]) }
        let client = Fixtures.client(transport: transport)
        let me = try await client.myself()
        XCTAssertEqual(me["displayName"], "Ann")
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.url.absoluteString, "https://example.atlassian.net/rest/api/3/myself")
        XCTAssertEqual(request.headers["Authorization"], "Basic " + Data("me@example.com:secret-token".utf8).base64EncodedString())
        XCTAssertEqual(request.headers["Accept"], "application/json")
    }

    func testDataCenterUsesBearerV2AndContextPath() async throws {
        let transport = MockTransport { _ in .json([:]) }
        let client = Fixtures.client(Fixtures.dcSettings, transport: transport)
        _ = try await client.myself()
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.url.absoluteString, "https://jira.example.com/jira/rest/api/2/myself")
        XCTAssertEqual(request.headers["Authorization"], "Bearer pat-token")
    }

    func testReadOnlyBlocksWritesBeforeAnyRequest() async {
        let transport = MockTransport()
        let client = Fixtures.client(transport: transport, policy: PolicyBox(.readOnly))
        do {
            try await client.request("POST", "/rest/api/3/issue", body: ["fields": [:]])
            XCTFail("Expected the write to be blocked")
        } catch {
            XCTAssertEqual(error as? AccessDeniedError, .readOnly)
        }
        XCTAssertTrue(transport.requests.isEmpty, "No HTTP request may be sent in read-only mode")
    }

    func testReadOnlyAllowsSearchPost() async throws {
        let transport = MockTransport { _ in .json(["issues": []]) }
        let client = Fixtures.client(transport: transport, policy: PolicyBox(.readOnly))
        try await client.request("POST", "/rest/api/3/search/jql", body: ["jql": "project = A"])
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testRejectsUnsafePaths() async {
        let transport = MockTransport()
        let client = Fixtures.client(transport: transport)
        for path in ["https://evil.example/rest/api/2/myself", "/rest/../admin", "//evil.example/rest", "/secure/Admin.jspa", "/rest/api/2/x\n"] {
            do {
                try await client.request("GET", path)
                XCTFail("Expected \(path) to be rejected")
            } catch let error as JiraError {
                // Rejected by path validation, before any request (no HTTP status).
                XCTAssertNil(error.status, path)
                XCTAssertTrue(error.message.lowercased().contains("path"), "\(path): \(error.message)")
            } catch {
                XCTFail("Expected a JiraError for \(path), got \(error)")
            }
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testEncodesQueryParameters() async throws {
        let transport = MockTransport { _ in .json([:]) }
        let client = Fixtures.client(transport: transport)
        try await client.request("GET", "/rest/api/3/user/search", query: [("query", "a+b c&d=e")])
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.queryItems["query"], "a+b c&d=e")
        XCTAssertTrue(request.url.absoluteString.contains("a%2Bb%20c%26d%3De"))
    }

    func testRetriesOn429ThenSucceeds() async throws {
        final class Counter: @unchecked Sendable { var n = 0 }
        let counter = Counter()
        let transport = MockTransport { _ in
            counter.n += 1
            return counter.n == 1 ? HTTPResponse(status: 429, headers: ["Retry-After": "1"]) : .json(["ok": true])
        }
        let client = Fixtures.client(transport: transport)
        let result = try await client.get("/rest/api/3/myself")
        XCTAssertEqual(result["ok"], true)
        XCTAssertEqual(transport.requests.count, 2)
    }

    func testDoesNotRetryNonIdempotentWritesOnServerError() async {
        let transport = MockTransport { _ in HTTPResponse(status: 503) }
        let client = Fixtures.client(transport: transport)
        do {
            try await client.request("POST", "/rest/api/3/issue", body: [:])
            XCTFail("Expected failure")
        } catch {}
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testFriendlyErrorMessages() async {
        let transport = MockTransport { _ in
            .json(["errorMessages": ["Issue does not exist"], "errors": [:]], status: 404)
        }
        let client = Fixtures.client(transport: transport)
        do {
            _ = try await client.get("/rest/api/3/issue/ABC-1")
            XCTFail("Expected failure")
        } catch let error as JiraError {
            XCTAssertEqual(error.status, 404)
            XCTAssertTrue(error.message.contains("Not found"))
            XCTAssertTrue(error.message.contains("Issue does not exist"))
        } catch {
            XCTFail("Unexpected error \(error)")
        }

        let unauthorized = Fixtures.client(transport: MockTransport { _ in HTTPResponse(status: 401) })
        do {
            _ = try await unauthorized.myself()
            XCTFail("Expected HTTP 401 to fail")
        } catch let error as JiraError {
            XCTAssertEqual(error.status, 401)
            XCTAssertTrue(error.message.contains("API token"))
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }

    func testDetectsHTMLLoginPages() async {
        let transport = MockTransport { _ in
            HTTPResponse(status: 200, headers: ["Content-Type": "text/html"], body: Data("<html>Login</html>".utf8))
        }
        let client = Fixtures.client(transport: transport)
        do {
            _ = try await client.myself()
            XCTFail("Expected failure")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("web page"))
        }
    }

    func testSecretNeverAppearsInErrors() async {
        let transport = MockTransport { _ in HTTPResponse(status: 401) }
        let client = Fixtures.client(transport: transport)
        do {
            _ = try await client.myself()
            XCTFail("Expected HTTP 401 to fail")
        } catch let error as JiraError {
            XCTAssertEqual(error.status, 401)
            XCTAssertFalse(error.message.contains("secret-token"))
            XCTAssertFalse(error.localizedDescription.contains("secret-token"))
            XCTAssertFalse(String(describing: error).contains("secret-token"))
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }
}

final class ToolTests: XCTestCase {
    private func run(
        _ name: String, _ args: JSONValue, client: JiraClient,
        policy: AccessPolicy = AccessPolicy(mode: .readWrite, allowDelete: true)
    ) async throws -> JSONValue {
        let tool = try XCTUnwrap(ToolRegistry.standard.tool(named: name))
        let output = try await tool.handler(ToolArguments(args), ToolContext(client: client, policy: policy))
        switch output {
        case .json(let v): return v
        case .text(let s): return .string(s)
        }
    }

    func testCloudSearchUsesEnhancedSearchEndpoint() async throws {
        let transport = MockTransport { _ in
            .json([
                "issues": [[
                    "key": "ABC-1",
                    "fields": ["summary": "Fix login", "status": ["name": "To Do"], "assignee": .null, "customfield_1": ["value": "Gold"]],
                ]],
                "nextPageToken": "tok2", "isLast": false,
            ])
        }
        let client = Fixtures.client(transport: transport)
        let result = try await run("jira_search_issues", ["jql": "project = ABC", "max_results": "10", "fields": ["customfield_1"]], client: client)
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/rest/api/3/search/jql")
        XCTAssertEqual(request.jsonBody?["jql"], "project = ABC")
        XCTAssertEqual(request.jsonBody?["maxResults"], 10)
        XCTAssertEqual(result["next_page_token"], "tok2")
        let issue = try XCTUnwrap(result["issues"]?[0])
        XCTAssertEqual(issue["key"], "ABC-1")
        XCTAssertEqual(issue["url"], "https://example.atlassian.net/browse/ABC-1")
        XCTAssertEqual(issue["status"], "To Do")
        XCTAssertEqual(issue["assignee"], "Unassigned")
        XCTAssertEqual(issue["customfield_1"], "Gold")
    }

    func testCloudSearchBoundsEmptyQueries() async throws {
        let transport = MockTransport { _ in .json(["issues": [], "isLast": true]) }
        let result = try await run("jira_search_issues", ["jql": "ORDER BY created DESC"], client: Fixtures.client(transport: transport))
        XCTAssertEqual(transport.requests.first?.jsonBody?["jql"], "updated >= -365d ORDER BY created DESC")
        XCTAssertNotNil(result["note"])
    }

    func testDataCenterSearchPaging() async throws {
        let transport = MockTransport { _ in
            .json(["startAt": 0, "maxResults": 1, "total": 5, "issues": [["key": "X-1", "fields": ["summary": "a"]]]])
        }
        let client = Fixtures.client(Fixtures.dcSettings, transport: transport)
        let result = try await run("jira_search_issues", ["jql": "project = X", "max_results": 1], client: client)
        XCTAssertEqual(transport.requests.first?.path, "/jira/rest/api/2/search")
        XCTAssertEqual(result["total"], 5)
        XCTAssertEqual(result["next_page_token"], "1")
        XCTAssertEqual(result["issues"]?[0]?["url"], "https://jira.example.com/jira/browse/X-1")
    }

    func testGetIssueFormatsDetail() async throws {
        let transport = MockTransport { _ in
            .json([
                "id": "10001", "key": "ABC-7",
                "names": ["customfield_10016": "Story Points"],
                "fields": [
                    "summary": "Do it",
                    "description": ["type": "doc", "version": 1, "content": [["type": "paragraph", "content": [["type": "text", "text": "Body"]]]]],
                    "customfield_10016": 5,
                    "comment": ["total": 3, "comments": [
                        ["id": "1", "body": "first", "author": ["displayName": "A"]],
                        ["id": "2", "body": "second", "author": ["displayName": "B"]],
                        ["id": "3", "body": "third", "author": ["displayName": "C"]],
                    ]],
                ],
            ])
        }
        let result = try await run("jira_get_issue", ["issue_key": "abc-7", "comment_limit": 2], client: Fixtures.client(transport: transport))
        XCTAssertEqual(transport.requests.first?.path, "/rest/api/3/issue/ABC-7")
        XCTAssertEqual(result["description"], "Body")
        XCTAssertEqual(result["otherFields"]?["Story Points (customfield_10016)"], 5)
        XCTAssertEqual(result["comments"]?.arrayValue?.count, 2)
        XCTAssertEqual(result["comments"]?[1]?["body"], "third")
        XCTAssertNotNil(result["commentsNote"])
    }

    func testInvalidIssueKeyIsRejected() async throws {
        let transport = MockTransport()
        do {
            _ = try await run("jira_get_issue", ["issue_key": "../../admin"], client: Fixtures.client(transport: transport))
            XCTFail("Expected rejection")
        } catch is ToolArgumentError {}
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testCreateIssueOnCloudUsesADFAndResolvesMe() async throws {
        let transport = MockTransport { request in
            if request.path.hasSuffix("/myself") { return .json(["accountId": "acc-123"]) }
            return .json(["id": "1", "key": "ABC-9"], status: 201)
        }
        let result = try await run(
            "jira_create_issue",
            ["project_key": "abc", "issue_type": "Bug", "summary": "Broken", "description": "Steps:\n- one", "assignee": "me",
             "labels": "a, b", "fields": ["customfield_10016": 3]],
            client: Fixtures.client(transport: transport))
        XCTAssertEqual(result["created"], "ABC-9")
        let create = try XCTUnwrap(transport.requests.last)
        XCTAssertEqual(create.path, "/rest/api/3/issue")
        let fields = try XCTUnwrap(create.jsonBody?["fields"])
        XCTAssertEqual(fields["project"]?["key"], "ABC")
        XCTAssertEqual(fields["issuetype"]?["name"], "Bug")
        XCTAssertEqual(fields["assignee"]?["accountId"], "acc-123")
        XCTAssertEqual(fields["labels"], ["a", "b"])
        XCTAssertEqual(fields["customfield_10016"], 3)
        XCTAssertEqual(fields["description"]?["type"], "doc")
    }

    func testCreateIssueOnDataCenterUsesPlainText() async throws {
        let transport = MockTransport { _ in .json(["id": "1", "key": "X-2"]) }
        _ = try await run(
            "jira_create_issue", ["project_key": "X", "issue_type": "10001", "summary": "s", "description": "h1. Title", "assignee": "jdoe"],
            client: Fixtures.client(Fixtures.dcSettings, transport: transport))
        let fields = try XCTUnwrap(transport.requests.last?.jsonBody?["fields"])
        XCTAssertEqual(fields["description"], "h1. Title")
        XCTAssertEqual(fields["issuetype"]?["id"], "10001")
        XCTAssertEqual(fields["assignee"]?["name"], "jdoe")
    }

    func testTransitionMatchesByTargetStatus() async throws {
        let transport = MockTransport { request in
            if request.method == "GET" && request.path.hasSuffix("/transitions") {
                return .json(["transitions": [
                    ["id": "11", "name": "Start", "to": ["name": "In Progress"]],
                    ["id": "31", "name": "Finish", "to": ["name": "Done"]],
                ]])
            }
            if request.method == "POST" { return HTTPResponse(status: 204) }
            return .json(["fields": ["status": ["name": "Done"]]])
        }
        let result = try await run(
            "jira_transition_issue", ["issue_key": "A-1", "transition": "done", "comment": "Shipped"], client: Fixtures.client(transport: transport))
        let post = try XCTUnwrap(transport.requests.first { $0.method == "POST" })
        XCTAssertEqual(post.jsonBody?["transition"]?["id"], "31")
        XCTAssertNotNil(post.jsonBody?["update"]?["comment"])
        XCTAssertEqual(result["newStatus"], "Done")
    }

    func testTransitionListsOptionsWhenNoMatch() async throws {
        let transport = MockTransport { _ in .json(["transitions": [["id": "11", "name": "Start", "to": ["name": "In Progress"]]]]) }
        do {
            _ = try await run("jira_transition_issue", ["issue_key": "A-1", "transition": "Closed"], client: Fixtures.client(transport: transport))
            XCTFail("Expected failure")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Start → In Progress"))
        }
    }

    func testLinkIssuesHandlesInwardPhrase() async throws {
        let transport = MockTransport { request in
            if request.method == "GET" {
                return .json(["issueLinkTypes": [["name": "Blocks", "inward": "is blocked by", "outward": "blocks"]]])
            }
            return HTTPResponse(status: 201)
        }
        let result = try await run(
            "jira_link_issues", ["issue_key": "A-1", "link_type": "is blocked by", "target_issue_key": "A-2"], client: Fixtures.client(transport: transport))
        let post = try XCTUnwrap(transport.requests.last)
        XCTAssertEqual(post.jsonBody?["type"]?["name"], "Blocks")
        XCTAssertEqual(post.jsonBody?["inwardIssue"]?["key"], "A-2")
        XCTAssertEqual(post.jsonBody?["outwardIssue"]?["key"], "A-1")
        XCTAssertEqual(result["linked"], "A-2 blocks A-1")
    }

    func testRawRequestRespectsPolicy() async throws {
        let transport = MockTransport { _ in .json(["ok": true]) }
        let box = PolicyBox(.readOnly)
        let client = Fixtures.client(transport: transport, policy: box)
        let read = try await run("jira_api_request", ["method": "GET", "path": "/rest/api/2/serverInfo", "query": ["a": 1]], client: client)
        XCTAssertEqual(read["ok"], true)
        XCTAssertEqual(transport.requests.first?.queryItems["a"], "1")
        do {
            _ = try await run("jira_api_request", ["method": "PUT", "path": "/rest/api/2/issue/A-1", "body": [:]], client: client)
            XCTFail("Expected read-only block")
        } catch {
            XCTAssertEqual(error as? AccessDeniedError, .readOnly)
        }
        box.policy = AccessPolicy(mode: .readWrite, allowDelete: false)
        do {
            _ = try await run("jira_api_request", ["method": "DELETE", "path": "/rest/api/2/issue/A-1"], client: client)
            XCTFail("Expected delete block")
        } catch {
            XCTAssertEqual(error as? AccessDeniedError, .deleteDisabled)
        }
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testRegistryHidesToolsByPolicy() {
        let registry = ToolRegistry.standard
        let readOnly = Set(registry.visibleTools(for: .readOnly).map(\.name))
        XCTAssertTrue(readOnly.contains("jira_search_issues"))
        XCTAssertTrue(readOnly.contains("jira_api_request"))
        XCTAssertFalse(readOnly.contains("jira_create_issue"))
        XCTAssertFalse(readOnly.contains("jira_delete_issue"))

        let write = Set(registry.visibleTools(for: AccessPolicy(mode: .readWrite)).map(\.name))
        XCTAssertTrue(write.contains("jira_create_issue"))
        XCTAssertFalse(write.contains("jira_delete_issue"))

        let all = Set(registry.visibleTools(for: AccessPolicy(mode: .readWrite, allowDelete: true)).map(\.name))
        XCTAssertTrue(all.contains("jira_delete_issue"))
        XCTAssertEqual(all.count, registry.tools.count)
    }

    func testToolDefinitionsAreWellFormed() {
        var names = Set<String>()
        for tool in ToolRegistry.standard.tools {
            XCTAssertTrue(names.insert(tool.name).inserted, "Duplicate tool \(tool.name)")
            XCTAssertNotNil(tool.name.range(of: "^[a-z][a-z0-9_]{0,63}$", options: .regularExpression), tool.name)
            XCTAssertFalse(tool.description.isEmpty)
            XCTAssertEqual(tool.inputSchema["type"], "object")
            let props = tool.inputSchema["properties"]?.objectValue ?? [:]
            for required in tool.inputSchema["required"]?.arrayValue ?? [] {
                XCTAssertNotNil(props[required.stringValue ?? ""], "\(tool.name) requires undeclared \(required)")
            }
        }
    }
}
