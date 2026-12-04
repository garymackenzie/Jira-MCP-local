import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

public struct HTTPRequest: Sendable {
    public var method: String
    public var url: URL
    public var headers: [String: String]
    public var body: Data?

    public init(method: String, url: URL, headers: [String: String] = [:], body: Data? = nil) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
    }
}

public struct HTTPResponse: Sendable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    /// Case-insensitive header lookup.
    public func header(_ name: String) -> String? {
        let lower = name.lowercased()
        return headers.first { $0.key.lowercased() == lower }?.value
    }
}

/// Abstraction over the network so the Jira client can be tested offline.
public protocol HTTPTransport: Sendable {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse
}

/// Production transport backed by an ephemeral `URLSession` (no cookies,
/// cache or credentials persisted to disk).
///
/// HTTP redirects are never followed: a 3xx response is handed back to the
/// caller unchanged, so the Authorization header can never be replayed to
/// whatever address a (possibly hostile or misconfigured) server points at.
public final class URLSessionTransport: HTTPTransport, @unchecked Sendable {
    private let session: URLSession
    private let delegate: TransportSessionDelegate

    /// Process-wide transport used by default. Sharing one session lets
    /// connections be reused and avoids creating (and leaking, until
    /// invalidation) a session per client. Being a `static let`, it lives for
    /// the whole process, so its `deinit` (and `finishTasksAndInvalidate`)
    /// never runs: in-flight requests are never cut off by a client going
    /// away. Requests are independent (each has its own per-task state), so
    /// sharing is safe across clients and threads.
    public static let shared = URLSessionTransport()

    public init(timeout: TimeInterval = 30) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout * 4
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let delegate = TransportSessionDelegate()
        self.delegate = delegate
        // Delegate-based (not completion-handler) tasks are used on purpose:
        // swift-corelibs-foundation only consults the session delegate about
        // redirects for delegate-based tasks.
        session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    deinit {
        // URLSession retains its delegate until invalidated; let in-flight
        // tasks finish, then release everything.
        session.finishTasksAndInvalidate()
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        // Never start a request for a task that is already cancelled.
        try Task.checkCancellation()

        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        for (k, v) in request.headers { urlRequest.setValue(v, forHTTPHeaderField: k) }

        let state = TransportRequestState()
        let session = self.session
        let delegate = self.delegate

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<HTTPResponse, Error>) in
                let task = session.dataTask(with: urlRequest)
                delegate.register(state, for: task)
                if state.attach(task: task, continuation: continuation) {
                    task.resume()
                } else {
                    // Cancelled between the check above and now: the request
                    // never goes out.
                    _ = delegate.unregister(task)
                    task.cancel()
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            state.cancel()
        }
    }
}

/// Per-request state shared between `send`, its cancellation handler and the
/// session delegate. All mutable state is protected by `lock`; the
/// continuation is resumed exactly once (whoever takes it first wins).
final class TransportRequestState: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?
    private var continuation: CheckedContinuation<HTTPResponse, Error>?
    private var cancelled = false
    private var finished = false
    private var data = Data()

    /// Stores the task and continuation. Returns `false` (storing nothing) if
    /// the request was already cancelled; the caller must then resume the
    /// continuation itself and must not start the task.
    func attach(task: URLSessionTask, continuation: CheckedContinuation<HTTPResponse, Error>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelled || finished { return false }
        self.task = task
        self.continuation = continuation
        return true
    }

    func append(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        data.append(chunk)
    }

    /// Called by the session delegate when the task completes.
    func complete(response: URLResponse?, error: Error?) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        self.task = nil
        finished = true
        let body = data
        lock.unlock()

        guard let continuation else { return }
        if let error {
            continuation.resume(throwing: error)
        } else if let http = response as? HTTPURLResponse {
            continuation.resume(returning: Self.makeResponse(http, body: body))
        } else {
            continuation.resume(throwing: URLError(.badServerResponse))
        }
    }

    /// Called from the Swift task's cancellation handler (any thread, possibly
    /// before `attach`).
    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        let continuation = self.continuation
        self.task = nil
        self.continuation = nil
        lock.unlock()

        task?.cancel()
        continuation?.resume(throwing: CancellationError())
    }

    static func makeResponse(_ http: HTTPURLResponse, body: Data) -> HTTPResponse {
        var headers: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            if let k = k as? String { headers[k] = "\(v)" }
        }
        return HTTPResponse(status: http.statusCode, headers: headers, body: body)
    }
}

/// Session delegate: collects response bodies, reports completion and
/// refuses every HTTP redirect.
final class TransportSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var states: [Int: TransportRequestState] = [:]

    func register(_ state: TransportRequestState, for task: URLSessionTask) {
        lock.lock()
        defer { lock.unlock() }
        states[task.taskIdentifier] = state
    }

    func unregister(_ task: URLSessionTask) -> TransportRequestState? {
        lock.lock()
        defer { lock.unlock() }
        return states.removeValue(forKey: task.taskIdentifier)
    }

    private func state(for task: URLSessionTask) -> TransportRequestState? {
        lock.lock()
        defer { lock.unlock() }
        return states[task.taskIdentifier]
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        state(for: dataTask)?.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        unregister(task)?.complete(response: task.response, error: error)
    }

    /// Never follow redirects: passing `nil` makes URLSession deliver the 3xx
    /// response itself as the final response.
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
