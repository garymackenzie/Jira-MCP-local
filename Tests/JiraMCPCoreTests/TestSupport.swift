import Foundation
import XCTest

@testable import JiraMCPCore

/// Records requests and answers them with a handler.
final class MockTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [HTTPRequest] = []
    var handler: @Sendable (HTTPRequest) throws -> HTTPResponse

    init(handler: @escaping @Sendable (HTTPRequest) throws -> HTTPResponse = { _ in HTTPResponse(status: 200, body: Data("{}".utf8)) }) {
        self.handler = handler
    }

    var requests: [HTTPRequest] {
        lock.lock()
        defer { lock.unlock() }
        return _requests
    }

    private func record(_ request: HTTPRequest) {
        lock.lock()
        defer { lock.unlock() }
        _requests.append(request)
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        record(request)
        return try handler(request)
    }
}

extension HTTPResponse {
    static func json(_ value: JSONValue, status: Int = 200) -> HTTPResponse {
        HTTPResponse(status: status, headers: ["Content-Type": "application/json"], body: try! value.encodedData())
    }
}

extension HTTPRequest {
    var path: String { url.path }
    var queryItems: [String: String] {
        var out: [String: String] = [:]
        for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] {
            out[item.name] = item.value ?? ""
        }
        return out
    }
    var jsonBody: JSONValue? { body.flatMap { try? JSONValue.decode($0) } }
}

final class PolicyBox: @unchecked Sendable {
    var policy: AccessPolicy
    init(_ policy: AccessPolicy) { self.policy = policy }
}

struct MockProvider: JiraClientProvider {
    let jiraClient: JiraClient
    let box: PolicyBox
    func policy() -> AccessPolicy { box.policy }
    func client() throws -> JiraClient { jiraClient }
    func connectionSummary() -> String { "example.atlassian.net (Jira Cloud)" }
}

enum Fixtures {
    static let cloudSettings = ConnectionSettings(
        baseURL: URL(string: "https://example.atlassian.net")!, deployment: .cloud, authMethod: .basic,
        username: "me@example.com", token: "secret-token")

    static let dcSettings = ConnectionSettings(
        baseURL: URL(string: "https://jira.example.com/jira")!, deployment: .dataCenter, authMethod: .bearer,
        username: "", token: "pat-token")

    static func client(
        _ settings: ConnectionSettings = cloudSettings, transport: MockTransport,
        policy: PolicyBox = PolicyBox(AccessPolicy(mode: .readWrite, allowDelete: true))
    ) -> JiraClient {
        JiraClient(settings: settings, transport: transport, sleep: { _ in }, policy: { policy.policy })
    }

    static func tempDirectory() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("jira-mcp-tests-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
