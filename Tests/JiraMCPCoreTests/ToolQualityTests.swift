import Foundation
import XCTest

@testable import JiraMCPCore

/// Tool behaviour and argument handling: search fields, assignment,
/// comment paging, worklog timestamps, argument leniency and output limits.
final class ToolQualityTests: XCTestCase {
    private func run(_ name: String, _ args: JSONValue, client: JiraClient) async throws -> JSONValue {
        let tool = try XCTUnwrap(ToolRegistry.standard.tool(named: name))
        let output = try await tool.handler(
            ToolArguments(args), ToolContext(client: client, policy: AccessPolicy(mode: .readWrite, allowDelete: true)))
        switch output {
        case .json(let v): return v
        case .text(let s): return .string(s)
        }
    }

    // MARK: - Search fields

    func testSearchReturnsRequestedStandardFields() async throws {
        let response = try JSONValue.decode(
            #"""
            {"isLast":true,"issues":[{"key":"ABC-1","fields":{
              "summary":"Fix login",
              "status":{"name":"To Do","id":"1"},
              "components":[{"name":"Backend","id":"10"},{"name":"API","id":"11"}],
              "description":{"type":"doc","version":1,"content":[{"type":"paragraph","content":[{"type":"text","text":"Body"}]}]}
            }}]}
            """#)
        let transport = MockTransport { _ in .json(response) }
        let result = try await run(
            "jira_search_issues", ["jql": "project = ABC", "fields": ["components", "description", "status"]],
            client: Fixtures.client(transport: transport))
        let requested = transport.requests.first?.jsonBody?["fields"]?.arrayValue ?? []
        XCTAssertTrue(requested.contains("components"))
        let issue = try XCTUnwrap(result["issues"]?[0])
        XCTAssertEqual(issue["components"], ["Backend", "API"])
        XCTAssertEqual(issue["description"], "Body")
        // Default fields keep their compact form instead of being re-added raw.
        XCTAssertEqual(issue["status"], "To Do")
    }

    // MARK: - Assign

    func testAssignWithoutAssigneeIsRejected() async throws {
        let cases: [JSONValue] = [
            ["issue_key": "A-1"],
            ["issue_key": "A-1", "assignee": JSONValue.null],
            ["issue_key": "A-1", "assignee": "   "],
        ]
        for args in cases {
            let transport = MockTransport()
            do {
                _ = try await run("jira_assign_issue", args, client: Fixtures.client(transport: transport))
                XCTFail("Expected rejection for \(args)")
            } catch let error as ToolArgumentError {
                XCTAssertTrue(error.message.contains("assignee"))
            }
            XCTAssertTrue(transport.requests.isEmpty, "No request may be sent for \(args)")
        }
    }

    func testAssignUnassignedIsExplicit() async throws {
        let transport = MockTransport { _ in HTTPResponse(status: 204) }
        let result = try await run(
            "jira_assign_issue", ["issue_key": "A-1", "assignee": "unassigned"], client: Fixtures.client(transport: transport))
        let put = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(put.method, "PUT")
        XCTAssertEqual(put.path, "/rest/api/3/issue/A-1/assignee")
        XCTAssertEqual(put.jsonBody?["accountId"], JSONValue.null)
        XCTAssertEqual(result["assignee"], "Unassigned")
    }

    // MARK: - Comments paging

    private func commentTransport(total: Int) -> MockTransport {
        MockTransport { request in
            let startAt = Int(request.queryItems["startAt"] ?? "0") ?? 0
            let maxResults = Int(request.queryItems["maxResults"] ?? "50") ?? 50
            let end = min(total, startAt + maxResults)
            let comments: [JSONValue] = startAt < end
                ? (startAt..<end).map { ["id": .string(String($0)), "body": .string("comment \($0)")] }
                : []
            return .json(["startAt": .int(startAt), "maxResults": .int(maxResults), "total": .int(total), "comments": .array(comments)])
        }
    }

    func testGetCommentsWithFewCommentsUsesOneRequest() async throws {
        let transport = commentTransport(total: 3)
        let result = try await run("jira_get_comments", ["issue_key": "A-1"], client: Fixtures.client(transport: transport))
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(transport.requests.first?.queryItems["startAt"], "0")
        XCTAssertEqual(transport.requests.first?.queryItems["maxResults"], "50")
        XCTAssertEqual(result["comments"]?.arrayValue?.count, 3)
        XCTAssertEqual(result["startAt"], 0)
        XCTAssertEqual(result["total"], 3)
    }

    func testGetCommentsWithManyCommentsFetchesLatestPage() async throws {
        let transport = commentTransport(total: 120)
        let result = try await run(
            "jira_get_comments", ["issue_key": "A-1", "max_results": 50], client: Fixtures.client(transport: transport))
        XCTAssertEqual(transport.requests.count, 2)
        XCTAssertEqual(transport.requests.last?.queryItems["startAt"], "70")
        XCTAssertEqual(result["startAt"], 70)
        XCTAssertEqual(result["comments"]?.arrayValue?.count, 50)
        XCTAssertEqual(result["comments"]?[49]?["body"], "comment 119")
    }

    func testGetCommentsWithStartAtUsesOneRequest() async throws {
        let transport = commentTransport(total: 120)
        let result = try await run(
            "jira_get_comments", ["issue_key": "A-1", "start_at": 10, "max_results": 5], client: Fixtures.client(transport: transport))
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(transport.requests.first?.queryItems["startAt"], "10")
        XCTAssertEqual(result["comments"]?[0]?["body"], "comment 10")
    }

    // MARK: - Worklog timestamps

    func testJiraTimestampAcceptsISOVariants() throws {
        XCTAssertEqual(try JiraClient.jiraTimestamp("2024-05-01T09:00:00Z"), "2024-05-01T09:00:00.000+0000")
        XCTAssertEqual(try JiraClient.jiraTimestamp("2024-05-01T11:30:00+02:00"), "2024-05-01T09:30:00.000+0000")
        XCTAssertEqual(try JiraClient.jiraTimestamp("2024-05-01T04:00:00-0500"), "2024-05-01T09:00:00.000+0000")
        XCTAssertEqual(try JiraClient.jiraTimestamp("2024-05-01T09:00:00.250Z"), "2024-05-01T09:00:00.250+0000")
        XCTAssertEqual(try JiraClient.jiraTimestamp("2024-05-01T09:00:00.123Z"), "2024-05-01T09:00:00.123+0000")
        // Zone-less input is UTC; a bare date is midnight UTC.
        XCTAssertEqual(try JiraClient.jiraTimestamp("2024-05-01T09:00:00"), "2024-05-01T09:00:00.000+0000")
        XCTAssertEqual(try JiraClient.jiraTimestamp("2024-05-01T09:00"), "2024-05-01T09:00:00.000+0000")
        XCTAssertEqual(try JiraClient.jiraTimestamp("2024-05-01"), "2024-05-01T00:00:00.000+0000")
        XCTAssertEqual(try JiraClient.jiraTimestamp(" 2024-05-01 "), "2024-05-01T00:00:00.000+0000")
        XCTAssertEqual(JiraClient.jiraTimestamp(Date(timeIntervalSince1970: 0)), "1970-01-01T00:00:00.000+0000")
    }

    func testJiraTimestampRejectsUnparseableInput() {
        for input in ["yesterday", "01/05/2024", "2024-13-01", "2024-02-30", "2024-05-01T25:00:00Z", "2024-05-01T09:00:00 UTC"] {
            XCTAssertThrowsError(try JiraClient.jiraTimestamp(input), input) { error in
                XCTAssertTrue(error is ToolArgumentError, input)
                XCTAssertTrue(error.localizedDescription.contains("2024-05-01T09:00:00Z"), input)
            }
        }
    }

    func testAddWorklogTimestamps() async throws {
        let transport = MockTransport { _ in .json(["id": "100", "timeSpent": "1h"], status: 201) }
        let client = Fixtures.client(transport: transport)
        _ = try await run("jira_add_worklog", ["issue_key": "A-1", "time_spent": "1h", "started": "2024-05-01"], client: client)
        XCTAssertEqual(transport.requests.last?.jsonBody?["started"], "2024-05-01T00:00:00.000+0000")

        _ = try await run("jira_add_worklog", ["issue_key": "A-1", "time_spent": "1h"], client: client)
        let defaultStarted = try XCTUnwrap(transport.requests.last?.jsonBody?["started"]?.stringValue)
        XCTAssertNotNil(
            defaultStarted.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}\+0000$"#, options: .regularExpression),
            defaultStarted)

        let before = transport.requests.count
        do {
            _ = try await run("jira_add_worklog", ["issue_key": "A-1", "time_spent": "1h", "started": "last tuesday"], client: client)
            XCTFail("Expected rejection")
        } catch is ToolArgumentError {}
        XCTAssertEqual(transport.requests.count, before)
    }

    // MARK: - ToolArguments

    func testStringListTrimsAndDropsEmptiesInEveryForm() throws {
        let args = ToolArguments([
            "array": [" a ", "", "b"],
            "json": #" [" a ", "", "b "] "#,
            "commas": "a, ,b,",
            "number": 5,
        ])
        XCTAssertEqual(try args.stringList("array"), ["a", "b"])
        XCTAssertEqual(try args.stringList("json"), ["a", "b"])
        XCTAssertEqual(try args.stringList("commas"), ["a", "b"])
        XCTAssertNil(try args.stringList("missing"))
        XCTAssertThrowsError(try args.stringList("number"))
    }

    func testJSONArgument() throws {
        let args = ToolArguments([
            "object": #"{"a": 1}"#,
            "array": "[1, 2]",
            "bad": "{not json",
            "plain": "hello",
            "native": ["x": true],
        ])
        XCTAssertEqual(try args.json("object"), ["a": 1])
        XCTAssertEqual(try args.json("array"), [1, 2])
        XCTAssertEqual(try args.json("plain"), "hello")
        XCTAssertEqual(try args.json("native"), ["x": true])
        XCTAssertNil(try args.json("missing"))
        XCTAssertThrowsError(try args.json("bad")) { error in
            XCTAssertTrue(error is ToolArgumentError)
            XCTAssertTrue(error.localizedDescription.contains("“bad” is not valid JSON"))
        }
    }

    func testRawAPIRejectsInvalidJSONBodyWithoutSending() async throws {
        let transport = MockTransport()
        do {
            _ = try await run(
                "jira_api_request", ["method": "POST", "path": "/rest/api/3/issue", "body": "{\"fields\": "],
                client: Fixtures.client(transport: transport))
            XCTFail("Expected rejection")
        } catch is ToolArgumentError {}
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testArgumentLeniency() throws {
        let args = ToolArguments(["n": "42", "neg": -3, "b": "yes", "word": "abc", "d": 7.0])
        XCTAssertEqual(try args.optionalInt("n"), 42)
        XCTAssertEqual(try args.optionalInt("d"), 7)
        XCTAssertEqual(try args.int("n", default: 5, range: 1...10), 10)
        XCTAssertEqual(try args.int("neg", default: 5, range: 1...10), 1)
        XCTAssertEqual(try args.int("missing", default: 5, range: 1...10), 5)
        XCTAssertEqual(try args.bool("b", default: false), true)
        XCTAssertEqual(try args.bool("missing", default: true), true)
        XCTAssertThrowsError(try args.optionalInt("word"))
        XCTAssertThrowsError(try args.string("missing"))
    }

    // MARK: - Output size

    func testRenderedTextTruncationBoundary() {
        let max = ToolOutput.maxCharacters
        let exact = String(repeating: "a", count: max)
        XCTAssertEqual(ToolOutput.text(exact).renderedText, exact)

        let over = ToolOutput.text(exact + "b").renderedText
        XCTAssertTrue(over.hasPrefix(exact))
        XCTAssertFalse(over.hasPrefix(exact + "b"))
        XCTAssertTrue(over.contains("[Output truncated"))

        // Multi-byte characters: more UTF-8 bytes than the limit, but not
        // more characters, so nothing is cut.
        let accented = String(repeating: "\u{E9}", count: max)
        XCTAssertEqual(ToolOutput.text(accented).renderedText, accented)
        let accentedOver = ToolOutput.text(accented + "\u{E9}").renderedText
        XCTAssertTrue(accentedOver.hasPrefix(accented))
        XCTAssertTrue(accentedOver.contains("[Output truncated"))
    }
}
