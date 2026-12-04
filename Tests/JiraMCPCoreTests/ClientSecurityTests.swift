import Foundation
import XCTest

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@testable import JiraMCPCore

final class ClientSecurityTests: XCTestCase {
    // MARK: - Path validation

    func testRejectsEncodedTraversalAndPathParameters() async {
        let paths = [
            "/rest/%2e%2e/secure/Admin.jspa",
            "/rest/%2E%2E/secure/Admin.jspa",
            "/rest/api/2/%2e./secure",
            "/rest/api/2/.%2e/secure",
            "/rest/api%2f2/myself",
            "/rest/api%2F..%2Fsecure",
            "/rest/api/2/x%5c..%5cadmin",
            "/rest/api/2/x%00",
            "/rest/api/2/x%0a",
            "/rest/api/2/x%7f",
            "/rest/%252e%252e/secure/Admin.jspa",
            "/rest/%25252e%25252e/secure",
            "/rest/api/2/%c0%ae%c0%ae/secure",
            "/rest/api/2/%e0%80%ae/secure",
            "/rest/api/2/issue;jsessionid=abc",
            "/rest/..;/secure/Admin.jspa",
            "/rest/api/2/x%3b/y",
            "/rest/api/2/x%3f.json",
            "/rest/api/2/x%23frag",
            "/rest/api/2/x%",
            "/rest/api/2/x%2",
            "/rest/api/2/x%zz",
            "/rest/api/2/x%ff",
        ]
        let transport = MockTransport()
        let client = Fixtures.client(transport: transport)
        for path in paths {
            XCTAssertThrowsError(try JiraClient.validate(path: path), "Expected \(path) to be rejected") { error in
                XCTAssertTrue(error is JiraError, "\(path): \(error)")
            }
            do {
                try await client.request("GET", path)
                XCTFail("Expected \(path) to be rejected")
            } catch {
                XCTAssertTrue(error is JiraError, "\(path): \(error)")
            }
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testAcceptsNormalAndSegmentEncodedPaths() async throws {
        let transport = MockTransport { _ in .json([:]) }
        let client = Fixtures.client(transport: transport)
        let paths = [
            "/rest/api/3/myself",
            "/rest/agile/1.0/board/12/sprint",
            "/rest/api/3/search/jql?jql=project%20%3D%20A%20AND%20text~%22a.b%22",
            "/rest/api/2/search?jql=summary~%2e%2e",
            client.api("issue/\(JiraClient.segment("ABC-123"))"),
            client.api("project/\(JiraClient.segment("My Project"))"),
            client.api("issue/ABC-1/comment/\(JiraClient.segment("10 01"))"),
            client.api("project/\(JiraClient.segment("x+y,z"))"),
            client.api("project/\(JiraClient.segment("€uro"))"),
        ]
        // Unescaped non-ASCII letters (segment() keeps them) pass validation.
        XCTAssertNoThrow(try JiraClient.validate(path: client.api("project/\(JiraClient.segment("Café"))")))
        for path in paths {
            XCTAssertNoThrow(try JiraClient.validate(path: path), path)
            try await client.request("GET", path)
        }
        XCTAssertEqual(transport.requests.count, paths.count)
        XCTAssertTrue(transport.requests.contains { $0.url.absoluteString.hasSuffix("/rest/api/3/project/My%20Project") })
    }

    func testKeepsExplicitPortOfBaseURL() async throws {
        let settings = ConnectionSettings(
            baseURL: URL(string: "https://jira.example.com:8443/jira")!, deployment: .dataCenter, authMethod: .bearer,
            username: "", token: "pat-token")
        let transport = MockTransport { _ in .json([:]) }
        let client = Fixtures.client(settings, transport: transport)
        _ = try await client.myself()
        XCTAssertEqual(transport.requests.first?.url.absoluteString, "https://jira.example.com:8443/jira/rest/api/2/myself")
    }

    // MARK: - Headers

    func testDoesNotDisableXSRFCheck() async throws {
        let transport = MockTransport { _ in .json([:]) }
        let client = Fixtures.client(transport: transport)
        try await client.request("POST", "/rest/api/3/issue", body: [:])
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertFalse(request.headers.keys.contains { $0.lowercased() == "x-atlassian-token" })
    }

    // MARK: - Redirects

    func testRedirectBecomesClearError() async {
        let transport = MockTransport { _ in
            HTTPResponse(status: 302, headers: ["Location": "https://sso.evil.example/login?token=abc123&user=me"])
        }
        let client = Fixtures.client(transport: transport)
        do {
            _ = try await client.myself()
            XCTFail("Expected a redirect error")
        } catch let error as JiraError {
            XCTAssertEqual(error.status, 302)
            XCTAssertTrue(error.message.contains("redirected"), error.message)
            XCTAssertTrue(error.message.contains("https://sso.evil.example"), error.message)
            XCTAssertFalse(error.message.contains("token"), error.message)
            XCTAssertFalse(error.message.contains("abc123"), error.message)
            XCTAssertFalse(error.message.contains("/login"), error.message)
        } catch {
            XCTFail("Unexpected error \(error)")
        }
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testRedirectWithoutLocationStillErrors() async {
        let transport = MockTransport { _ in HTTPResponse(status: 307) }
        let client = Fixtures.client(transport: transport)
        do {
            _ = try await client.myself()
            XCTFail("Expected a redirect error")
        } catch let error as JiraError {
            XCTAssertEqual(error.status, 307)
            XCTAssertTrue(error.message.contains("redirected"), error.message)
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }

    func testSessionDelegateRefusesRedirects() {
        final class Captured: @unchecked Sendable {
            var called = false
            var request: URLRequest?
        }
        let captured = Captured()
        let delegate: URLSessionTaskDelegate = TransportSessionDelegate()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let url = URL(string: "https://example.atlassian.net/rest/api/3/myself")!
        let target = URL(string: "https://evil.example/collect")!
        let task = session.dataTask(with: url)
        let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": target.absoluteString])!
        // Called through the protocol so this fails if the method does not
        // actually satisfy the requirement (and a default that follows
        // redirects were used instead).
        #if canImport(FoundationNetworking)
            delegate.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: URLRequest(url: target),
                completionHandler: { request in
                    captured.called = true
                    captured.request = request
                })
        #else
            delegate.urlSession?(session, task: task, willPerformHTTPRedirection: response, newRequest: URLRequest(url: target),
                completionHandler: { request in
                    captured.called = true
                    captured.request = request
                })
        #endif
        XCTAssertTrue(captured.called)
        XCTAssertNil(captured.request)
    }

    // MARK: - Retries

    func testPolicyIsRecheckedBeforeEachRetry() async {
        let box = PolicyBox(AccessPolicy(mode: .readWrite, allowDelete: false))
        let transport = MockTransport { _ in
            // The user switches back to read-only while the write is being
            // rate-limited.
            box.policy = .readOnly
            return HTTPResponse(status: 429, headers: ["Retry-After": "1"])
        }
        let client = Fixtures.client(transport: transport, policy: box)
        do {
            try await client.request("POST", "/rest/api/3/issue", body: [:])
            XCTFail("Expected the retry to be blocked")
        } catch {
            XCTAssertEqual(error as? AccessDeniedError, .readOnly)
        }
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testCancellationDuringBackoffStopsRetrying() async {
        let transport = MockTransport { _ in HTTPResponse(status: 429) }
        let client = JiraClient(
            settings: Fixtures.cloudSettings, transport: transport, maxAttempts: 5,
            sleep: { _ in withUnsafeCurrentTask { $0?.cancel() } },
            policy: { AccessPolicy(mode: .readWrite) })
        let task = Task { try await client.get("/rest/api/3/myself") }
        switch await task.result {
        case .success:
            XCTFail("Expected cancellation")
        case .failure(let error):
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testDefaultSleepDoesNotSwallowCancellation() async {
        // Uses the real default sleep: a cancelled Task.sleep returns at once,
        // and the client must then stop instead of re-sending.
        let transport = MockTransport { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return HTTPResponse(status: 503, headers: ["Retry-After": "30"])
        }
        let client = JiraClient(settings: Fixtures.cloudSettings, transport: transport, policy: { .readOnly })
        let started = Date()
        let task = Task { try await client.get("/rest/api/3/myself") }
        switch await task.result {
        case .success:
            XCTFail("Expected cancellation")
        case .failure(let error):
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    // MARK: - URLSessionTransport cancellation

    func testURLSessionTransportDoesNotStartWhenAlreadyCancelled() async {
        let transport = URLSessionTransport(timeout: 5)
        let request = HTTPRequest(method: "GET", url: URL(string: "https://127.0.0.1:9/rest/api/2/myself")!)
        let task = Task { () async throws -> HTTPResponse in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await transport.send(request)
        }
        switch await task.result {
        case .success:
            XCTFail("Expected cancellation")
        case .failure(let error):
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    func testRequestStateRefusesAttachAfterCancel() async {
        let state = TransportRequestState()
        state.cancel()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: URL(string: "https://127.0.0.1:9/")!)
        do {
            _ = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<HTTPResponse, Error>) in
                if state.attach(task: task, continuation: continuation) {
                    XCTFail("attach must fail after cancel")
                    continuation.resume(throwing: URLError(.unknown))
                } else {
                    continuation.resume(throwing: CancellationError())
                }
            }
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    func testRequestStateResumesExactlyOnce() async {
        let state = TransportRequestState()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: URL(string: "https://127.0.0.1:9/")!)
        do {
            _ = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<HTTPResponse, Error>) in
                XCTAssertTrue(state.attach(task: task, continuation: continuation))
                state.cancel()
                // A late completion from URLSession must be ignored (a second
                // resume would trap).
                state.complete(response: nil, error: URLError(.cancelled))
                state.cancel()
            }
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }
}
