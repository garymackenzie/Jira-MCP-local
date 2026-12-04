import Foundation

/// Supplies a Jira client for each tool call. Resolved fresh every time so
/// that changes made in the menu bar app apply without restarting Claude.
public protocol JiraClientProvider: Sendable {
    func policy() -> AccessPolicy
    func client() throws -> JiraClient
    /// One-line description of the connection for the server instructions.
    func connectionSummary() -> String
}

/// Default provider: config file + Keychain (+ optional environment variables).
public final class DefaultClientProvider: JiraClientProvider, @unchecked Sendable {
    private let resolver: SettingsResolver
    private let transport: HTTPTransport
    private let lock = NSLock()
    private var cached: (ConnectionSettings, JiraClient)?

    public init(resolver: SettingsResolver = SettingsResolver(), transport: HTTPTransport = URLSessionTransport.shared) {
        self.resolver = resolver
        self.transport = transport
    }

    public func policy() -> AccessPolicy { resolver.policy() }

    public func client() throws -> JiraClient {
        let settings = try resolver.connection()
        lock.lock()
        defer { lock.unlock() }
        if let cached, cached.0 == settings { return cached.1 }
        let resolver = self.resolver
        let client = JiraClient(settings: settings, transport: transport, policy: { resolver.policy() })
        cached = (settings, client)
        return client
    }

    public func connectionSummary() -> String {
        let config = resolver.effectiveConfig()
        guard let url = try? JiraURL.normalize(config.jiraURL) else { return "not configured yet" }
        return "\(url.host ?? url.absoluteString) (\(config.deployment.displayName))"
    }
}

/// A Model Context Protocol server (JSON-RPC 2.0), independent of transport.
///
/// Implements the subset of MCP a tools-only server needs: `initialize`,
/// `ping`, `tools/list`, `tools/call`, cancellation and
/// `notifications/tools/list_changed`.
///
/// Messages are processed strictly in arrival order (`receive(line:)` is
/// synchronous on the actor). Only `tools/call` executions run concurrently:
/// each is registered as running before the next message is looked at, so a
/// `notifications/cancelled` that follows its request always finds it.
public actor MCPServer {
    public static let supportedProtocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    public static let serverName = "jira-mcp"
    /// JSON-RPC batching was removed from MCP in this protocol version.
    static let firstVersionWithoutBatches = "2025-06-18"

    private let registry: ToolRegistry
    private let provider: JiraClientProvider
    private let send: @Sendable (String) -> Void
    /// Where finished tool calls are noted for the menu bar app (nil in tests).
    private let activity: ActivityLog?

    /// Set by `notifications/initialized`; enables list_changed notifications.
    private var initialized = false
    /// Set once an `initialize` request has been answered; other requests
    /// (except `ping`) are refused until then.
    private var initializeHandled = false
    private var negotiatedVersion = MCPServer.supportedProtocolVersions[0]
    /// Running tool calls by request id (JSON-encoded). Each task emits its
    /// own response (unless it is part of a batch) and removes itself.
    private var running: [String: Task<JSONValue?, Never>] = [:]
    /// Requests the client cancelled while they were running. Per MCP, the
    /// server sends no response for them.
    private var cancelledRequests: Set<String> = []
    /// Batches still waiting for tool calls, so shutdown can wait for them.
    private var pendingBatches: [Int: Task<JSONValue?, Never>] = [:]
    private var nextBatchToken = 0
    private var lastAdvertisedToolNames: [String]?

    public init(
        registry: ToolRegistry = .standard, provider: JiraClientProvider, activity: ActivityLog? = nil,
        send: @escaping @Sendable (String) -> Void
    ) {
        self.registry = registry
        self.provider = provider
        self.activity = activity
        self.send = send
    }

    /// The result of processing one message.
    private enum Outcome: Sendable {
        /// Nothing to send (notifications, client responses, cancelled requests).
        case noResponse
        /// The response, available immediately.
        case response(JSONValue)
        /// A running tool call; its value is the response (nil if cancelled).
        case pending(Task<JSONValue?, Never>)
    }

    // MARK: - Entry points

    /// Handles one line of input (a JSON-RPC message or batch) and waits until
    /// everything it started has finished and been answered.
    public func handle(line: String) async {
        if let work = receive(line: line) {
            _ = await work.value
        }
    }

    /// Processes one line of input in order and returns without waiting for
    /// tool calls. Responses to everything except tool calls are sent before
    /// this returns; tool calls (and batches containing them) send their
    /// response when they finish. Returns that still-running work, if any.
    @discardableResult
    public func receive(line: String) -> Task<JSONValue?, Never>? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let message: JSONValue
        do {
            message = try JSONValue.decode(trimmed)
        } catch {
            emit(Self.errorResponse(id: .null, code: -32700, message: "Parse error: invalid JSON"))
            return nil
        }
        if let batch = message.arrayValue {
            return receive(batch: batch)
        }
        switch process(message, emitsOwnResponse: true) {
        case .noResponse:
            return nil
        case .response(let response):
            emit(response)
            return nil
        case .pending(let task):
            return task
        }
    }

    /// Waits until no tool call or batch is running (used at shutdown).
    public func waitUntilIdle() async {
        while let task = running.values.first ?? pendingBatches.values.first {
            _ = await task.value
        }
    }

    /// Called periodically; tells the client when the visible tool set changes
    /// (e.g. the user switched between read-only and read & write).
    public func checkForToolListChanges() {
        guard initialized else { return }
        let names = registry.visibleTools(for: provider.policy()).map(\.name)
        if let last = lastAdvertisedToolNames, last != names {
            Log.shared.info("Access setting changed; notifying client that the tool list changed")
            lastAdvertisedToolNames = names
            emit(["jsonrpc": "2.0", "method": "notifications/tools/list_changed"])
        }
    }

    // MARK: - Batches

    /// `true` once a protocol version without JSON-RPC batching was negotiated.
    private var batchesRejected: Bool {
        initializeHandled && negotiatedVersion >= Self.firstVersionWithoutBatches
    }

    private func receive(batch: [JSONValue]) -> Task<JSONValue?, Never>? {
        if batchesRejected {
            emit(Self.errorResponse(
                id: .null, code: -32600,
                message: "Invalid Request: JSON-RPC batches are not supported in MCP protocol version \(negotiatedVersion)"))
            return nil
        }
        guard !batch.isEmpty else {
            emit(Self.errorResponse(id: .null, code: -32600, message: "Invalid Request: empty batch"))
            return nil
        }
        // Every item is processed now, in order (tool calls are started and
        // registered); the combined response is sent once all have finished.
        let outcomes = batch.map { process($0, emitsOwnResponse: false) }
        let hasPending = outcomes.contains { if case .pending = $0 { return true } else { return false } }
        guard hasPending else {
            let responses: [JSONValue] = outcomes.compactMap { if case .response(let r) = $0 { return r } else { return nil } }
            if !responses.isEmpty { emit(.array(responses)) }
            return nil
        }
        let token = nextBatchToken
        nextBatchToken += 1
        let collector = Task.detached { [self] () -> JSONValue? in
            var responses: [JSONValue] = []
            for outcome in outcomes {
                switch outcome {
                case .noResponse: break
                case .response(let response): responses.append(response)
                case .pending(let task): if let response = await task.value { responses.append(response) }
                }
            }
            let combined: JSONValue? = responses.isEmpty ? nil : .array(responses)
            await self.finishBatch(token: token, response: combined)
            return combined
        }
        pendingBatches[token] = collector
        return collector
    }

    private func finishBatch(token: Int, response: JSONValue?) {
        pendingBatches[token] = nil
        if let response { emit(response) }
    }

    // MARK: - Dispatch

    private func process(_ message: JSONValue, emitsOwnResponse: Bool) -> Outcome {
        guard case .object(let obj) = message, obj["jsonrpc"]?.stringValue == "2.0" else {
            return .response(Self.errorResponse(id: message["id"] ?? .null, code: -32600, message: "Invalid Request"))
        }
        let id = obj["id"]
        guard let method = obj["method"]?.stringValue else {
            // A response from the client (we never send requests): ignore.
            if obj["result"] != nil || obj["error"] != nil { return .noResponse }
            return .response(Self.errorResponse(id: id ?? .null, code: -32600, message: "Invalid Request: missing method"))
        }
        let params = obj["params"]

        // Notifications (no id): never answered.
        guard let id, !id.isNull else {
            handleNotification(method, params: params)
            return .noResponse
        }

        if !initializeHandled && method != "initialize" && method != "ping" {
            return .response(Self.errorResponse(
                id: id, code: -32002, message: "Server not initialized: send an initialize request first"))
        }

        if method == "tools/call" {
            return startToolCall(params, id: id, emitsOwnResponse: emitsOwnResponse)
        }
        do {
            let result = try handleRequest(method, params: params)
            return .response(["jsonrpc": "2.0", "id": id, "result": result])
        } catch let error as RPCError {
            return .response(Self.errorResponse(id: id, code: error.code, message: error.message))
        } catch {
            return .response(Self.errorResponse(id: id, code: -32603, message: "Internal error: \(error.localizedDescription)"))
        }
    }

    private func handleNotification(_ method: String, params: JSONValue?) {
        switch method {
        case "notifications/initialized":
            initialized = true
            lastAdvertisedToolNames = registry.visibleTools(for: provider.policy()).map(\.name)
        case "notifications/cancelled":
            if let requestId = params?["requestId"] {
                let key = requestId.encodedString()
                // Only requests still running are tracked, so unknown or
                // late cancellations cannot grow the set.
                if let task = running[key] {
                    cancelledRequests.insert(key)
                    task.cancel()
                    Log.shared.debug("Cancelled request \(key)")
                }
            }
        default:
            break
        }
    }

    /// Requests answered immediately (everything except `tools/call`).
    private func handleRequest(_ method: String, params: JSONValue?) throws -> JSONValue {
        switch method {
        case "initialize":
            return initialize(params)
        case "ping":
            return [:]
        case "tools/list":
            let policy = provider.policy()
            let tools = registry.visibleTools(for: policy)
            lastAdvertisedToolNames = tools.map(\.name)
            return ["tools": .array(tools.map { $0.listing(for: policy) })]
        case "resources/list":
            return ["resources": []]
        case "resources/templates/list":
            return ["resourceTemplates": []]
        case "prompts/list":
            return ["prompts": []]
        case "logging/setLevel":
            return [:]
        default:
            throw RPCError(code: -32601, message: "Method not found: \(method)")
        }
    }

    // MARK: - initialize

    private func initialize(_ params: JSONValue?) -> JSONValue {
        let requested = params?["protocolVersion"]?.stringValue ?? ""
        negotiatedVersion = Self.supportedProtocolVersions.contains(requested) ? requested : Self.supportedProtocolVersions[0]
        initializeHandled = true
        let client = params?["clientInfo"]
        // Client-supplied strings: keep them short (Log also strips control characters).
        let clientName = Log.sanitize(client?["name"]?.stringValue ?? "unknown", maxLength: 64)
        let clientVersion = Log.sanitize(client?["version"]?.stringValue ?? "", maxLength: 32)
        Log.shared.info("Client connected: \(clientName) \(clientVersion) (protocol \(negotiatedVersion))")
        return [
            "protocolVersion": .string(negotiatedVersion),
            "capabilities": ["tools": ["listChanged": true]],
            "serverInfo": [
                "name": .string(Self.serverName),
                "title": "Jira",
                "version": .string(JiraMCPVersion.current),
            ],
            "instructions": .string(instructions()),
        ]
    }

    func instructions() -> String {
        let policy = provider.policy()
        let access: String
        switch (policy.mode, policy.allowDelete) {
        case (.readOnly, _):
            access = "READ-ONLY: you can search and read, but cannot create, edit or delete anything. If the user asks for a change, explain that they can enable “Read & write” from the Jira MCP icon in the macOS menu bar."
        case (.readWrite, false):
            access = "READ & WRITE: you can create and edit issues, comments, etc. Deleting is disabled. Confirm with the user before making bulk changes."
        case (.readWrite, true):
            access = "READ & WRITE with deleting allowed. Always confirm with the user before deleting anything; deletes cannot be undone."
        }
        return """
            Tools for the user's Jira site: \(provider.connectionSummary()).
            Access: \(access)
            Tips: find issues with jira_search_issues (JQL); read one with jira_get_issue. Before creating issues, use \
            jira_get_create_metadata to learn required fields. Use jira_list_fields to find custom field ids. \
            When showing issues to the user, include their keys and links.
            """
    }

    // MARK: - tools/call

    /// Validates a `tools/call` request and starts it. The call is registered
    /// in `running` before this returns, so a cancellation that arrives next
    /// finds it.
    private func startToolCall(_ params: JSONValue?, id: JSONValue, emitsOwnResponse: Bool) -> Outcome {
        guard let name = params?["name"]?.stringValue else {
            return .response(Self.errorResponse(id: id, code: -32602, message: "Invalid params: missing tool name"))
        }
        guard let tool = registry.tool(named: name) else {
            return .response(Self.errorResponse(id: id, code: -32602, message: "Unknown tool: \(name)"))
        }
        let key = id.encodedString()
        guard running[key] == nil else {
            return .response(Self.errorResponse(
                id: id, code: -32600, message: "Invalid Request: a request with this id is still in progress"))
        }
        let arguments = ToolArguments(params?["arguments"])
        let provider = self.provider
        let activity = self.activity
        // Detached: the tool runs off the actor, so other messages (including
        // a cancellation of this call) are processed while it runs.
        // Cancelling this task cancels the tool's Jira requests.
        let task = Task.detached { [self] () -> JSONValue? in
            let result = await Self.execute(tool: tool, arguments: arguments, provider: provider, activity: activity)
            return await self.finishToolCall(key: key, id: id, result: result, emitsOwnResponse: emitsOwnResponse)
        }
        running[key] = task
        return .pending(task)
    }

    /// Unregisters a finished tool call and returns (and, unless it belongs
    /// to a batch, sends) its response; nil if the client cancelled it.
    private func finishToolCall(key: String, id: JSONValue, result: JSONValue, emitsOwnResponse: Bool) -> JSONValue? {
        running[key] = nil
        // The client cancelled this request: MCP says not to respond.
        if cancelledRequests.remove(key) != nil { return nil }
        let response: JSONValue = ["jsonrpc": "2.0", "id": id, "result": result]
        if emitsOwnResponse { emit(response) }
        return response
    }

    static func execute(
        tool: Tool, arguments: ToolArguments, provider: JiraClientProvider, activity: ActivityLog? = nil
    ) async -> JSONValue {
        let started = Date()
        do {
            let policy = provider.policy()
            // Enforced even if the client cached an older tool list.
            try policy.check(tool.kind)
            let client = try provider.client()
            let output = try await tool.handler(arguments, ToolContext(client: client, policy: policy))
            Log.shared.info("\(tool.name) ok (\(Int(Date().timeIntervalSince(started) * 1000)) ms)")
            activity?.record(tool: tool.name, ok: true)
            return toolResult(output.renderedText, isError: false)
        } catch is CancellationError {
            return toolResult("Cancelled.", isError: true)
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            // The message goes back to Claude, but is not logged: it can
            // contain Jira's response text and what the user asked for.
            Log.shared.info("\(tool.name) failed: \(failureReason(error)) (\(Int(Date().timeIntervalSince(started) * 1000)) ms)")
            activity?.record(tool: tool.name, ok: false)
            return toolResult(message, isError: true)
        }
    }

    /// A coarse, content-free description of a failure for the log: the
    /// error's type and, for Jira errors, the HTTP status.
    static func failureReason(_ error: Error) -> String {
        if let jira = error as? JiraError {
            return jira.status.map { "JiraError, HTTP \($0)" } ?? "JiraError"
        }
        return String(describing: type(of: error))
    }

    static func toolResult(_ text: String, isError: Bool) -> JSONValue {
        ["content": [["type": "text", "text": .string(text)]], "isError": .bool(isError)]
    }

    // MARK: - Helpers

    private func emit(_ message: JSONValue) {
        send(message.encodedString())
    }

    static func errorResponse(id: JSONValue, code: Int, message: String) -> JSONValue {
        ["jsonrpc": "2.0", "id": id, "error": ["code": .int(code), "message": .string(message)]]
    }
}

struct RPCError: Error {
    let code: Int
    let message: String
}
