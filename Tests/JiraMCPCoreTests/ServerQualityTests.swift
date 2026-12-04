import Foundation
import XCTest

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@testable import JiraMCPCore

// MARK: - JSON parsing

final class JSONParserTests: XCTestCase {
    func testBooleansAreNotNumbers() throws {
        XCTAssertEqual(try JSONValue.decode("[true,1,false,0]"), [.bool(true), .int(1), .bool(false), .int(0)])
        XCTAssertEqual(try JSONValue.decode(#"{"a":true,"b":1}"#), ["a": .bool(true), "b": .int(1)])
    }

    func testIntegers() throws {
        XCTAssertEqual(try JSONValue.decode("0"), .int(0))
        XCTAssertEqual(try JSONValue.decode("-0"), .int(0))
        XCTAssertEqual(try JSONValue.decode("-42"), .int(-42))
        XCTAssertEqual(try JSONValue.decode("9223372036854775807"), .int(Int.max))
        XCTAssertEqual(try JSONValue.decode("-9223372036854775808"), .int(Int.min))
        // Too large for Int: kept as a Double.
        XCTAssertEqual(try JSONValue.decode("9223372036854775808"), .double(9.223372036854775808e18))
        XCTAssertEqual(try JSONValue.decode("100000000000000000000"), .double(1e20))
    }

    func testDoubles() throws {
        XCTAssertEqual(try JSONValue.decode("2.5"), .double(2.5))
        XCTAssertEqual(try JSONValue.decode("-0.125e1"), .double(-1.25))
        XCTAssertEqual(try JSONValue.decode("1.5E300"), .double(1.5e300))
        XCTAssertEqual(try JSONValue.decode("1e-2"), .double(0.01))
        // Whole numbers written with a fraction or exponent become integers
        // (as JSONDecoder used to decode them).
        XCTAssertEqual(try JSONValue.decode("5.0"), .int(5))
        XCTAssertEqual(try JSONValue.decode("1e3"), .int(1000))
    }

    func testStringsAndEscapes() throws {
        XCTAssertEqual(try JSONValue.decode(#""plain""#), .string("plain"))
        XCTAssertEqual(try JSONValue.decode(#""a\"b\\c\/d\b\f\n\r\t""#), .string("a\"b\\c/d\u{08}\u{0C}\n\r\t"))
        XCTAssertEqual(try JSONValue.decode(#""é€😀""#), .string("é€😀"))
        XCTAssertEqual(try JSONValue.decode(#""Zoë 😀 日本""#), .string("Zoë 😀 日本"))
        XCTAssertEqual(try JSONValue.decode(#""""#), .string(""))
    }

    func testNestedStructures() throws {
        let text = #" { "a" : [ 1 , { "b" : [ ] , "c" : { } } , null ] , "d" : { "e" : [ [ "x" ] ] } } "#
        let expected: JSONValue = ["a": [1, ["b": [], "c": [:]], .null], "d": ["e": [["x"]]]]
        XCTAssertEqual(try JSONValue.decode(text), expected)

        let deep = String(repeating: "[", count: 100) + String(repeating: "]", count: 100)
        XCTAssertNoThrow(try JSONValue.decode(deep))
    }

    func testTopLevelFragments() throws {
        XCTAssertEqual(try JSONValue.decode(#""x""#), .string("x"))
        XCTAssertEqual(try JSONValue.decode("42"), .int(42))
        XCTAssertEqual(try JSONValue.decode(" true\n"), .bool(true))
        XCTAssertEqual(try JSONValue.decode("false"), .bool(false))
        XCTAssertEqual(try JSONValue.decode("null"), .null)
        // A UTF-8 byte order mark is tolerated.
        XCTAssertEqual(try JSONValue.decode(Data([0xEF, 0xBB, 0xBF]) + Data("[1]".utf8)), [1])
    }

    func testInvalidJSONThrows() {
        let invalid = [
            "", "   ", "{", "}", "[", "[1,]", "[1 2]", #"{"a":1,}"#, #"{"a" 1}"#, #"{a:1}"#, "{'a':1}",
            "01", "1.", ".5", "-", "+1", "1e", "1e+", "0x10", "NaN", "Infinity", "1e400",
            "tru", "nul", "True", "[1] x", "1 2",
            #""unterminated"#, "\"a\nb\"", #""\x""#, #""\u12""#, #""\ud800""#, #""\udc00""#, #""\ud800A""#,
        ]
        for text in invalid {
            XCTAssertThrowsError(try JSONValue.decode(text), "Expected \(text.debugDescription) to be rejected")
        }
        // Invalid UTF-8 inside a string.
        XCTAssertThrowsError(try JSONValue.decode(Data([0x22, 0xFF, 0x22])))
        XCTAssertThrowsError(try JSONValue.decode(Data([0x22, 0xF0, 0x90, 0x80, 0x22])))
        // Nesting limit.
        let tooDeep = String(repeating: "[", count: JSONValueParser.maxDepth + 1)
            + String(repeating: "]", count: JSONValueParser.maxDepth + 1)
        XCTAssertThrowsError(try JSONValue.decode(tooDeep))
    }

    func testRoundTripThroughEncoder() throws {
        let text = #"{"a":[true,1,-2.5,"x",null,{}],"b":false,"c":0}"#
        XCTAssertEqual(try JSONValue.decode(text).encodedString(), text)
    }

    func testCodableDecodingAgreesWithParser() throws {
        let text = #"{"a":[true,1,false,0,"s",null,2.5,{"b":[]}]}"#
        let viaCodable = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        XCTAssertEqual(viaCodable, try JSONValue.decode(text))
    }
}

// MARK: - Jira URL normalisation

final class JiraURLMarkerTests: XCTestCase {
    func testUIMarkersAreMatchedCaseInsensitively() throws {
        XCTAssertEqual(
            try JiraURL.normalize("https://jira.example.com/JIRA/Browse/ABC-1").absoluteString, "https://jira.example.com/JIRA")
        // The earliest marker wins, whatever order the markers are listed in.
        XCTAssertEqual(
            try JiraURL.normalize("https://jira.example.com/ctx/Secure/Dashboard.jspa").absoluteString,
            "https://jira.example.com/ctx")
        XCTAssertEqual(try JiraURL.normalize("https://jira.example.com/ctx/").absoluteString, "https://jira.example.com/ctx")
    }
}

// MARK: - MCP server: ordering, batches, initialization

final class ServerQualityTests: XCTestCase {
    private func makeServer(
        transport: HTTPTransport = MockTransport { _ in .json(["displayName": "Ann", "accountId": "1"]) },
        protocolVersion: String? = MCPServer.supportedProtocolVersions[0]
    ) async -> (MCPServer, OutputCollector) {
        let box = PolicyBox(.readOnly)
        let client = JiraClient(settings: Fixtures.cloudSettings, transport: transport, sleep: { _ in }, policy: { box.policy })
        let output = OutputCollector()
        let server = MCPServer(provider: MockProvider(jiraClient: client, box: box), send: { output.append($0) })
        if let protocolVersion {
            await server.handle(line: Self.initialize(id: 0, version: protocolVersion))
            output.clear()
        }
        return (server, output)
    }

    private static func initialize(id: Int, version: String) -> String {
        let message: JSONValue = [
            "jsonrpc": "2.0", "id": .int(id), "method": "initialize",
            "params": ["protocolVersion": .string(version), "capabilities": [:], "clientInfo": ["name": "test", "version": "1"]],
        ]
        return message.encodedString()
    }

    private static func toolCall(id: Int, tool: String = "jira_whoami") -> String {
        #"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call","params":{"name":"\#(tool)","arguments":{}}}"#
    }

    private static func cancel(id: Int) -> String {
        #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":\#(id)}}"#
    }

    private static func ping(id: Int) -> String {
        #"{"jsonrpc":"2.0","id":\#(id),"method":"ping"}"#
    }

    // MARK: Ordering

    func testCancelRightAfterToolCallIsAlwaysHonoured() async throws {
        let transport = HangingTransport()
        let (server, output) = await makeServer(transport: transport)
        for id in 1...25 {
            // Exactly what the stdio consumer does: lines handed over one after
            // another, without waiting for the tool call.
            let work = await server.receive(line: Self.toolCall(id: id))
            await server.receive(line: Self.cancel(id: id))
            let task = try XCTUnwrap(work, "A tool call returns its running work")
            let response = await task.value
            XCTAssertNil(response, "Cancelled call \(id) must not produce a response")
        }
        XCTAssertTrue(output.messages.isEmpty, "Cancelled requests get no response")

        await server.handle(line: Self.ping(id: 100))
        XCTAssertEqual(output.messages.count, 1)
        XCTAssertEqual(output.messages.last?["id"], 100)
    }

    func testLaterMessagesAreAnsweredWhileAToolCallRuns() async throws {
        let transport = HangingTransport()
        let (server, output) = await makeServer(transport: transport)
        let started = await server.receive(line: Self.toolCall(id: 1))
        let work = try XCTUnwrap(started)
        // The ping is answered at once, although the tool call still runs.
        await server.receive(line: Self.ping(id: 2))
        XCTAssertEqual(output.messages.map { $0["id"] }, [.int(2)])

        await server.receive(line: Self.cancel(id: 1))
        _ = await work.value
        await server.waitUntilIdle()
        XCTAssertEqual(output.messages.count, 1)
    }

    func testToolCallResponseIsSentByTheRunningCall() async throws {
        let (server, output) = await makeServer()
        let started = await server.receive(line: Self.toolCall(id: 7))
        let work = try XCTUnwrap(started)
        let response = await work.value
        XCTAssertEqual(response?["id"], 7)
        XCTAssertEqual(output.messages.count, 1)
        XCTAssertEqual(output.messages.last?["id"], 7)
        XCTAssertEqual(output.messages.last?["result"]?["isError"], false)
    }

    func testDuplicateIdOfARunningCallIsRejected() async throws {
        let transport = HangingTransport()
        let (server, output) = await makeServer(transport: transport)
        let started = await server.receive(line: Self.toolCall(id: 5))
        let work = try XCTUnwrap(started)
        await server.receive(line: Self.toolCall(id: 5))
        XCTAssertEqual(output.messages.last?["error"]?["code"], -32600)
        await server.receive(line: Self.cancel(id: 5))
        let response = await work.value
        XCTAssertNil(response)
    }

    func testWaitUntilIdleWaitsForRunningCalls() async {
        let (server, output) = await makeServer()
        await server.receive(line: Self.toolCall(id: 1))
        await server.receive(line: Self.toolCall(id: 2))
        await server.waitUntilIdle()
        XCTAssertEqual(Set(output.messages.compactMap { $0["id"]?.intValue }), [1, 2])
    }

    // MARK: Batches

    func testBatchesRejectedFromProtocol20250618() async {
        for version in ["2025-06-18", "2025-11-25"] {
            let (server, output) = await makeServer(protocolVersion: version)
            await server.handle(line: "[\(Self.ping(id: 1)),\(Self.ping(id: 2))]")
            XCTAssertEqual(output.messages.count, 1, version)
            let message = output.messages.last
            XCTAssertNil(message?.arrayValue, "A batch gets a single error, not a batch response (\(version))")
            XCTAssertEqual(message?["error"]?["code"], -32600, version)
            XCTAssertEqual(message?["id"], .null, version)
        }
    }

    func testBatchesAcceptedForOlderProtocolVersions() async {
        for version in ["2025-03-26", "2024-11-05"] {
            let (server, output) = await makeServer(protocolVersion: version)
            await server.handle(line: "[\(Self.ping(id: 1)),\(Self.ping(id: 2))]")
            XCTAssertEqual(output.messages.last?.arrayValue?.count, 2, version)
        }
    }

    func testBatchBeforeInitializeIsAccepted() async {
        let (server, output) = await makeServer(protocolVersion: nil)
        await server.handle(line: "[\(Self.initialize(id: 1, version: "2024-11-05")),\(Self.ping(id: 2))]")
        let responses = output.messages.last?.arrayValue ?? []
        XCTAssertEqual(responses.map { $0["id"] }, [.int(1), .int(2)])
        XCTAssertEqual(responses.first?["result"]?["protocolVersion"], "2024-11-05")
    }

    func testBatchWithToolCallAnswersEverythingInOrder() async {
        let (server, output) = await makeServer(protocolVersion: "2025-03-26")
        await server.handle(line: "[\(Self.toolCall(id: 1)),\(Self.ping(id: 2))]")
        XCTAssertEqual(output.messages.count, 1, "One combined response for the batch")
        let responses = output.messages.last?.arrayValue ?? []
        XCTAssertEqual(responses.map { $0["id"] }, [.int(1), .int(2)])
        XCTAssertEqual(responses.first?["result"]?["isError"], false)
    }

    // MARK: Initialization

    func testRequestsBeforeInitializeAreRefused() async {
        let transport = MockTransport { _ in .json(["displayName": "Ann"]) }
        let (server, output) = await makeServer(transport: transport, protocolVersion: nil)

        await server.handle(line: #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
        XCTAssertEqual(output.messages.last?["error"]?["code"], -32002)
        XCTAssertEqual(output.messages.last?["id"], 1)

        await server.handle(line: Self.toolCall(id: 2))
        XCTAssertEqual(output.messages.last?["error"]?["code"], -32002)
        XCTAssertTrue(transport.requests.isEmpty, "A refused tool call never reaches Jira")

        // ping is allowed at any time; notifications are never answered.
        await server.handle(line: Self.ping(id: 3))
        XCTAssertEqual(output.messages.last?["result"], [:])
        output.clear()
        await server.handle(line: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        XCTAssertTrue(output.messages.isEmpty)

        await server.handle(line: Self.initialize(id: 4, version: "2025-06-18"))
        XCTAssertEqual(output.messages.last?["result"]?["protocolVersion"], "2025-06-18")
        await server.handle(line: #"{"jsonrpc":"2.0","id":5,"method":"tools/list"}"#)
        XCTAssertNotNil(output.messages.last?["result"]?["tools"]?.arrayValue)
    }
}

// MARK: - Client reuse and transport logging

final class ClientReuseTests: XCTestCase {
    func testDefaultClientProviderReusesClientForIdenticalSettings() throws {
        let dir = Fixtures.tempDirectory()
        let store = ConfigStore(fileURL: dir.appendingPathComponent("config.json"))
        try store.save(AppConfig(jiraURL: "acme.atlassian.net", username: "me@acme.com"))
        let tokens = InMemoryTokenStore(token: "tok")
        let provider = DefaultClientProvider(
            resolver: SettingsResolver(configStore: store, tokenStore: tokens, environment: [:]), transport: MockTransport())

        let first = try provider.client()
        let second = try provider.client()
        XCTAssertTrue(first === second, "Identical settings reuse the same client")

        try tokens.saveToken("new-token")
        let third = try provider.client()
        XCTAssertFalse(first === third, "Changed settings get a new client")
        XCTAssertEqual(third.settings.token, "new-token")
        XCTAssertTrue(third === (try provider.client()))
    }

    func testSharedTransportIsASingleInstance() {
        XCTAssertTrue(URLSessionTransport.shared === URLSessionTransport.shared)
    }

    func testTransportFailureReasonHasNoDetails() {
        XCTAssertEqual(JiraClient.transportFailureReason(URLError(.timedOut)), "URLError \(URLError.Code.timedOut.rawValue)")
        struct SecretError: Error, LocalizedError {
            var errorDescription: String? { "failed for https://example.atlassian.net/rest/api/3/search?jql=secret" }
        }
        let reason = JiraClient.transportFailureReason(SecretError())
        XCTAssertEqual(reason, "SecretError")
        XCTAssertFalse(reason.contains("secret"))
    }
}
