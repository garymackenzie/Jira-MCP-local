import Foundation
import XCTest

@testable import JiraMCPCore

// MARK: - Log sanitising

final class LogSanitizeTests: XCTestCase {
    func testControlCharactersBecomeSpaces() {
        XCTAssertEqual(Log.sanitize("a\r\nb\tc"), "a  b c")
        XCTAssertEqual(Log.sanitize("x\u{0}y\u{1B}[31mz\u{7F}"), "x y [31mz ")
        XCTAssertEqual(Log.sanitize("c1\u{85}control"), "c1 control")
    }

    func testCannotForgeLogLines() {
        let forged = "jira_get_issue ok\n2026-01-01T00:00:00.000Z [ERROR] fake"
        let clean = Log.sanitize(forged)
        XCTAssertFalse(clean.contains("\n"))
        XCTAssertFalse(clean.contains("\r"))
    }

    func testUnicodeSeparatorsAndBidiOverridesAreReplaced() {
        XCTAssertEqual(Log.sanitize("a\u{2028}b\u{2029}c"), "a b c")
        XCTAssertEqual(Log.sanitize("evil\u{202E}txt.exe"), "evil txt.exe")
        XCTAssertEqual(Log.sanitize("\u{2066}x\u{2069}"), " x ")
    }

    func testOrdinaryTextIsUnchanged() {
        XCTAssertEqual(Log.sanitize("GET /rest/api/3/myself -> HTTP 200 (12 ms)"), "GET /rest/api/3/myself -> HTTP 200 (12 ms)")
        XCTAssertEqual(Log.sanitize("Zoë 😀 日本"), "Zoë 😀 日本")
        XCTAssertEqual(Log.sanitize(""), "")
    }

    func testLengthIsCapped() {
        let long = String(repeating: "x", count: 600)
        let clean = Log.sanitize(long)
        XCTAssertEqual(clean.unicodeScalars.count, Log.maxMessageLength + 1)
        XCTAssertTrue(clean.hasSuffix("…"))

        let exact = String(repeating: "y", count: Log.maxMessageLength)
        XCTAssertEqual(Log.sanitize(exact), exact, "A message at the limit is not cut")

        XCTAssertEqual(Log.sanitize("abcdef", maxLength: 3), "abc…")
    }

    func testFileLoggingTightensPermissions() throws {
        let dir = Fixtures.tempDirectory().appendingPathComponent("logs")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let file = dir.appendingPathComponent("server.log")
        FileManager.default.createFile(atPath: file.path, contents: Data(), attributes: [.posixPermissions: 0o644])

        Log.shared.enableFileLogging(at: file)
        Log.shared.info("permission test")
        Log.shared.flush()

        let fileMode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        let dirMode = try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(fileMode?.intValue, 0o600)
        XCTAssertEqual(dirMode?.intValue, 0o700)
        let contents = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(contents.contains("permission test"))
    }
}

// MARK: - Failed tool calls are logged without their message

final class ToolFailureLogTests: XCTestCase {
    func testFailureReasonHasNoErrorText() {
        let jira = JiraError(status: 400, message: "Field 'summary' is required: SECRET-PROJECT text from the user")
        XCTAssertEqual(MCPServer.failureReason(jira), "JiraError, HTTP 400")
        XCTAssertEqual(MCPServer.failureReason(JiraError(status: nil, message: "network down at secret.example")), "JiraError")

        let arg = ToolArgumentError("“super secret input” is not a valid issue key.")
        let reason = MCPServer.failureReason(arg)
        XCTAssertEqual(reason, "ToolArgumentError")
        XCTAssertFalse(reason.contains("secret"))
    }

    func testFailedToolStillReturnsFullMessageToClient() async throws {
        let transport = MockTransport { _ in
            .json(["errorMessages": ["Issue does not exist or you do not have permission to see it."]], status: 404)
        }
        let box = PolicyBox(.readOnly)
        let provider = MockProvider(jiraClient: Fixtures.client(transport: transport, policy: box), box: box)
        let tool = try XCTUnwrap(ToolRegistry.standard.tool(named: "jira_get_issue"))
        let result = await MCPServer.execute(tool: tool, arguments: ToolArguments(["issue_key": "ABC-1"]), provider: provider)
        XCTAssertEqual(result["isError"], true)
        XCTAssertFalse(result["content"]?[0]?["text"]?.stringValue?.isEmpty ?? true)
    }
}

// MARK: - Assignee resolution requires an exact match

final class ResolveUserTests: XCTestCase {
    private func cloudClient(users: [JSONValue]) -> (JiraClient, MockTransport) {
        let transport = MockTransport { request in
            if request.path.hasSuffix("/user/search") { return .json(.array(users)) }
            return .json(["accountId": "me-id", "name": "me"])
        }
        return (Fixtures.client(transport: transport), transport)
    }

    func testFuzzySoleResultIsNotUsed() async {
        let (client, _) = cloudClient(users: [
            ["accountId": "acc-john", "displayName": "Johnathan Smith", "emailAddress": "jsmith@example.com", "active": true]
        ])
        do {
            _ = try await client.resolveUser("John")
            XCTFail("A fuzzy match must not be used")
        } catch let error as JiraError {
            XCTAssertTrue(error.message.contains("No Jira user exactly matches"))
            XCTAssertTrue(error.message.contains("Johnathan Smith (accountId: acc-john)"))
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }

    func testCandidateListIsCappedAtTen() async {
        let users: [JSONValue] = (1...15).map { i in
            ["accountId": .string("acc-\(i)"), "displayName": .string("John \(i)")]
        }
        let (client, _) = cloudClient(users: users)
        do {
            _ = try await client.resolveUser("Jo")
            XCTFail("Expected an error")
        } catch let error as JiraError {
            XCTAssertTrue(error.message.contains("acc-10"))
            XCTAssertFalse(error.message.contains("acc-11"))
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }

    func testExactDisplayNameMatchIsCaseInsensitive() async throws {
        let (client, _) = cloudClient(users: [
            ["accountId": "acc-john", "displayName": "John Smith", "active": true],
            ["accountId": "acc-johnny", "displayName": "John Smithers", "active": true],
        ])
        let user = try await client.resolveUser("john smith")
        XCTAssertEqual(user, ["accountId": "acc-john"])
    }

    func testExactEmailMatch() async throws {
        let (client, _) = cloudClient(users: [
            ["accountId": "acc-ann", "displayName": "Ann", "emailAddress": "Ann@Example.com"]
        ])
        let user = try await client.resolveUser("ann@example.com")
        XCTAssertEqual(user, ["accountId": "acc-ann"])
    }

    func testInactiveDuplicateIsIgnored() async throws {
        let (client, _) = cloudClient(users: [
            ["accountId": "old", "displayName": "Ann Lee", "active": false],
            ["accountId": "new", "displayName": "Ann Lee", "active": true],
        ])
        let user = try await client.resolveUser("Ann Lee")
        XCTAssertEqual(user, ["accountId": "new"])
    }

    func testSeveralExactMatchesAreAmbiguous() async {
        let (client, _) = cloudClient(users: [
            ["accountId": "a1", "displayName": "Ann Lee", "active": true],
            ["accountId": "a2", "displayName": "Ann Lee", "active": true],
        ])
        do {
            _ = try await client.resolveUser("Ann Lee")
            XCTFail("Expected an ambiguity error")
        } catch let error as JiraError {
            XCTAssertTrue(error.message.contains("matches several users"))
            XCTAssertTrue(error.message.contains("a1") && error.message.contains("a2"))
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }

    func testNoResults() async {
        let (client, _) = cloudClient(users: [])
        do {
            _ = try await client.resolveUser("Nobody Here")
            XCTFail("Expected an error")
        } catch let error as JiraError {
            XCTAssertTrue(error.message.contains("No Jira user matches"))
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }

    func testShortcutsSkipSearch() async throws {
        let (client, transport) = cloudClient(users: [])
        let unassigned = try await client.resolveUser("unassigned")
        XCTAssertEqual(unassigned, .null)
        let byId = try await client.resolveUser("712020:2d6b1c5e-1234-4abc-9def-0123456789ab")
        XCTAssertEqual(byId, ["accountId": "712020:2d6b1c5e-1234-4abc-9def-0123456789ab"])
        XCTAssertTrue(transport.requests.isEmpty)

        let me = try await client.resolveUser("me")
        XCTAssertEqual(me, ["accountId": "me-id"])
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertTrue(transport.requests[0].path.hasSuffix("/myself"))
    }

    func testDataCenterUsernameShortcutAndExactName() async throws {
        let transport = MockTransport { request in
            .json([["name": "jdoe", "displayName": "Jane Doe", "active": true]])
        }
        let client = Fixtures.client(Fixtures.dcSettings, transport: transport)
        let byUsername = try await client.resolveUser("jdoe")
        XCTAssertEqual(byUsername, ["name": "jdoe"])
        XCTAssertTrue(transport.requests.isEmpty)

        let byName = try await client.resolveUser("Jane Doe")
        XCTAssertEqual(byName, ["name": "jdoe"])

        do {
            _ = try await client.resolveUser("Jane D")
            XCTFail("A partial display name must not be used")
        } catch let error as JiraError {
            XCTAssertTrue(error.message.contains("Jane Doe (name: jdoe)"))
        }
    }
}

// MARK: - Cancelled requests get no response

/// A transport whose requests never finish until their task is cancelled.
final class HangingTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return _count
    }

    private func record() {
        lock.lock()
        _count += 1
        lock.unlock()
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        record()
        try await Task.sleep(nanoseconds: 60_000_000_000)
        return .json(["displayName": "Too late"])
    }
}

final class CancellationTests: XCTestCase {
    func testCancelledToolCallGetsNoResponse() async throws {
        let transport = HangingTransport()
        let box = PolicyBox(.readOnly)
        let client = JiraClient(settings: Fixtures.cloudSettings, transport: transport, sleep: { _ in }, policy: { box.policy })
        let output = OutputCollector()
        let server = MCPServer(provider: MockProvider(jiraClient: client, box: box), send: { output.append($0) })
        // Requests are only served after initialize; its response is message 1.
        await server.handle(
            line: #"{"jsonrpc":"2.0","id":"setup","method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#)
        XCTAssertEqual(output.messages.count, 1)

        let call = Task {
            await server.handle(
                line: #"{"jsonrpc":"2.0","id":42,"method":"tools/call","params":{"name":"jira_whoami","arguments":{}}}"#)
        }
        let deadline = Date().addingTimeInterval(10)
        while transport.count == 0 && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(transport.count, 1, "The tool call should have reached the transport")

        await server.handle(line: #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":42,"reason":"user"}}"#)
        await call.value
        XCTAssertEqual(output.messages.count, 1, "A cancelled request must not get a response")

        // The server keeps working, and an unknown cancellation is harmless.
        await server.handle(line: #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":999}}"#)
        await server.handle(line: #"{"jsonrpc":"2.0","id":43,"method":"ping"}"#)
        XCTAssertEqual(output.messages.count, 2)
        XCTAssertEqual(output.messages.last?["id"], 43)
    }
}
