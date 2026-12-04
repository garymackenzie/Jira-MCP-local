import Foundation
import XCTest

@testable import JiraMCPCore

final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) {
        lock.lock()
        lines.append(line)
        lock.unlock()
    }

    var messages: [JSONValue] {
        lock.lock()
        defer { lock.unlock() }
        return lines.compactMap { try? JSONValue.decode($0) }
    }

    func clear() {
        lock.lock()
        lines.removeAll()
        lock.unlock()
    }
}

final class MCPServerTests: XCTestCase {
    /// A server that has already answered `initialize` (with
    /// `protocolVersion`, unless that is nil), with the output cleared.
    private func makeServer(
        policy: AccessPolicy = .readOnly,
        transport: MockTransport = MockTransport { _ in .json(["displayName": "Ann", "accountId": "1"]) },
        protocolVersion: String? = MCPServer.supportedProtocolVersions[0]
    ) async -> (MCPServer, OutputCollector, PolicyBox) {
        let box = PolicyBox(policy)
        let client = Fixtures.client(transport: transport, policy: box)
        let output = OutputCollector()
        let server = MCPServer(provider: MockProvider(jiraClient: client, box: box), send: { output.append($0) })
        if let protocolVersion {
            let initialize: JSONValue = [
                "jsonrpc": "2.0", "id": "setup", "method": "initialize",
                "params": ["protocolVersion": .string(protocolVersion), "capabilities": [:], "clientInfo": ["name": "test", "version": "1"]],
            ]
            await server.handle(line: initialize.encodedString())
            output.clear()
        }
        return (server, output, box)
    }

    private func request(_ server: MCPServer, _ output: OutputCollector, id: Int, method: String, params: JSONValue? = nil)
        async -> JSONValue?
    {
        var message: [String: JSONValue] = ["jsonrpc": "2.0", "id": .int(id), "method": .string(method)]
        if let params { message["params"] = params }
        await server.handle(line: JSONValue.object(message).encodedString())
        return output.messages.last { $0["id"] == .int(id) }
    }

    func testInitializeNegotiatesVersion() async throws {
        let (server, output, _) = await makeServer(protocolVersion: nil)
        let response = await request(
            server, output, id: 1, method: "initialize",
            params: ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "test", "version": "1"]])
        let result = try XCTUnwrap(response?["result"])
        XCTAssertEqual(result["protocolVersion"], "2025-06-18")
        XCTAssertEqual(result["serverInfo"]?["name"], "jira-mcp")
        XCTAssertEqual(result["capabilities"]?["tools"]?["listChanged"], true)
        XCTAssertTrue(result["instructions"]?.stringValue?.contains("READ-ONLY") ?? false)

        let future = await request(server, output, id: 2, method: "initialize", params: ["protocolVersion": "2099-01-01"])
        XCTAssertEqual(future?["result"]?["protocolVersion"]?.stringValue, MCPServer.supportedProtocolVersions[0])
    }

    func testToolsListDependsOnPolicy() async throws {
        let (server, output, box) = await makeServer()
        let readOnly = await request(server, output, id: 1, method: "tools/list")
        let roNames = (readOnly?["result"]?["tools"]?.arrayValue ?? []).compactMap { $0["name"]?.stringValue }
        XCTAssertTrue(roNames.contains("jira_get_issue"))
        XCTAssertFalse(roNames.contains("jira_create_issue"))
        let raw = readOnly?["result"]?["tools"]?.arrayValue?.first { $0["name"] == "jira_api_request" }
        XCTAssertEqual(raw?["annotations"]?["readOnlyHint"], true)

        box.policy = AccessPolicy(mode: .readWrite)
        let readWrite = await request(server, output, id: 2, method: "tools/list")
        let tools = readWrite?["result"]?["tools"]?.arrayValue ?? []
        let create = tools.first { $0["name"] == "jira_create_issue" }
        XCTAssertEqual(create?["annotations"]?["readOnlyHint"], false)
        XCTAssertEqual(create?["annotations"]?["destructiveHint"], false)
        XCTAssertNotNil(create?["inputSchema"]?["properties"]?["summary"])
    }

    func testToolCallReturnsContent() async throws {
        let (server, output, _) = await makeServer()
        let response = await request(server, output, id: 3, method: "tools/call", params: ["name": "jira_whoami", "arguments": [:]])
        let result = try XCTUnwrap(response?["result"])
        XCTAssertEqual(result["isError"], false)
        let text = try XCTUnwrap(result["content"]?[0]?["text"]?.stringValue)
        XCTAssertTrue(text.contains("Ann"))
        XCTAssertTrue(text.contains("Read-only"))
    }

    func testWriteToolBlockedInReadOnlyEvenIfCalledDirectly() async throws {
        let transport = MockTransport()
        let (server, output, _) = await makeServer(transport: transport)
        let response = await request(
            server, output, id: 4, method: "tools/call",
            params: ["name": "jira_add_comment", "arguments": ["issue_key": "A-1", "body": "hi"]])
        XCTAssertEqual(response?["result"]?["isError"], true)
        XCTAssertTrue(response?["result"]?["content"]?[0]?["text"]?.stringValue?.contains("read-only") ?? false)
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testToolErrorsAreReportedAsResults() async throws {
        let (server, output, _) = await makeServer(transport: MockTransport { _ in HTTPResponse(status: 401) })
        let response = await request(server, output, id: 5, method: "tools/call", params: ["name": "jira_whoami"])
        XCTAssertEqual(response?["result"]?["isError"], true)
        XCTAssertNil(response?["error"])
    }

    func testProtocolErrors() async throws {
        let (server, output, _) = await makeServer()
        await server.handle(line: "{not json")
        XCTAssertEqual(output.messages.last?["error"]?["code"], -32700)

        let unknown = await request(server, output, id: 6, method: "does/not/exist")
        XCTAssertEqual(unknown?["error"]?["code"], -32601)

        let badTool = await request(server, output, id: 7, method: "tools/call", params: ["name": "nope"])
        XCTAssertEqual(badTool?["error"]?["code"], -32602)

        let ping = await request(server, output, id: 8, method: "ping")
        XCTAssertEqual(ping?["result"], [:])
    }

    func testNotificationsGetNoResponse() async {
        let (server, output, _) = await makeServer()
        await server.handle(line: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        XCTAssertTrue(output.messages.isEmpty)
    }

    func testListChangedNotificationWhenPolicyChanges() async {
        let (server, output, box) = await makeServer()
        await server.handle(line: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        await server.checkForToolListChanges()
        XCTAssertTrue(output.messages.isEmpty)
        box.policy = AccessPolicy(mode: .readWrite)
        await server.checkForToolListChanges()
        XCTAssertEqual(output.messages.last?["method"], "notifications/tools/list_changed")
        output.clear()
        await server.checkForToolListChanges()
        XCTAssertTrue(output.messages.isEmpty)
    }

    func testBatchRequests() async {
        // Batches exist only in protocol versions before 2025-06-18.
        let (server, output, _) = await makeServer(protocolVersion: "2025-03-26")
        await server.handle(line: #"[{"jsonrpc":"2.0","id":1,"method":"ping"},{"jsonrpc":"2.0","id":2,"method":"ping"}]"#)
        XCTAssertEqual(output.messages.last?.arrayValue?.count, 2)
    }
}
