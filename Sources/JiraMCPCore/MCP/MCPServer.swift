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
public actor MCPServer {
    public static let supportedProtocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    public static let serverName = "jira-mcp"

    private let registry: ToolRegistry
    private let provider: JiraClientProvider
    private let send: @Sendable (String) -> Void

    private var initialized = false
    private var negotiatedVersion = MCPServer.supportedProtocolVersions[0]
    private var running: [String: Task<JSONValue, Never>] = [:]
    /// Requests the client cancelled while they were running. Per MCP, the
    /// server sends no response for them.
    private var cancelledRequests: Set<String> = []
    private var lastAdvertisedToolNames: [String]?

    public init(registry: ToolRegistry = .standard, provider: JiraClientProvider, send: @escaping @Sendable (String) -> Void) {
        self.registry = registry
        self.provider = provider
        self.send = send
    }

    // MARK: - Entry point

    /// Handles one line of input (a JSON-RPC message or batch).
    public func handle(line: String) async {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let message: JSONValue
        do {
            message = try JSONValue.decode(trimmed)
        } catch {
            emit(Self.errorResponse(id: .null, code: -32700, message: "Parse error: invalid JSON"))
            return
        }
        if let batch = message.arrayValue {
            guard !batch.isEmpty else {
                emit(Self.errorResponse(id: .null, code: -32600, message: "Invalid Request: empty batch"))
                return
            }
            var responses: [JSONValue] = []
            for item in batch {
                if let r = await process(item) { responses.append(r) }
            }
            if !responses.isEmpty { emit(.array(responses)) }
        } else if let response = await process(message) {
            emit(response)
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

    // MARK: - Dispatch

    private func process(_ message: JSONValue) async -> JSONValue? {
        guard case .object(let obj) = message, obj["jsonrpc"]?.stringValue == "2.0" else {
            return Self.errorResponse(id: message["id"] ?? .null, code: -32600, message: "Invalid Request")
        }
        let id = obj["id"]
        guard let method = obj["method"]?.stringValue else {
            // A response from the client (we never send requests): ignore.
            if obj["result"] != nil || obj["error"] != nil { return nil }
            return Self.errorResponse(id: id ?? .null, code: -32600, message: "Invalid Request: missing method")
        }
        let params = obj["params"]

        // Notifications (no id): never answered.
        guard let id, !id.isNull else {
            await handleNotification(method, params: params)
            return nil
        }

        do {
            let result = try await handleRequest(method, params: params, id: id)
            return ["jsonrpc": "2.0", "id": id, "result": result]
        } catch is RequestCancelled {
            // The client cancelled this request: MCP says not to respond.
            return nil
        } catch let error as RPCError {
            return Self.errorResponse(id: id, code: error.code, message: error.message)
        } catch {
            return Self.errorResponse(id: id, code: -32603, message: "Internal error: \(error.localizedDescription)")
        }
    }

    private func handleNotification(_ method: String, params: JSONValue?) async {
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

    private func handleRequest(_ method: String, params: JSONValue?, id: JSONValue) async throws -> JSONValue {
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
        case "tools/call":
            return try await callTool(params, id: id)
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

    private func callTool(_ params: JSONValue?, id: JSONValue) async throws -> JSONValue {
        guard let name = params?["name"]?.stringValue else {
            throw RPCError(code: -32602, message: "Invalid params: missing tool name")
        }
        guard let tool = registry.tool(named: name) else {
            throw RPCError(code: -32602, message: "Unknown tool: \(name)")
        }
        let arguments = ToolArguments(params?["arguments"])
        let provider = self.provider
        let key = id.encodedString()

        let task = Task<JSONValue, Never> {
            await Self.execute(tool: tool, arguments: arguments, provider: provider)
        }
        running[key] = task
        let result = await task.value
        running[key] = nil
        if cancelledRequests.remove(key) != nil { throw RequestCancelled() }
        return result
    }

    static func execute(tool: Tool, arguments: ToolArguments, provider: JiraClientProvider) async -> JSONValue {
        let started = Date()
        do {
            let policy = provider.policy()
            // Enforced even if the client cached an older tool list.
            try policy.check(tool.kind)
            let client = try provider.client()
            let output = try await tool.handler(arguments, ToolContext(client: client, policy: policy))
            Log.shared.info("\(tool.name) ok (\(Int(Date().timeIntervalSince(started) * 1000)) ms)")
            return toolResult(output.renderedText, isError: false)
        } catch is CancellationError {
            return toolResult("Cancelled.", isError: true)
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            // The message goes back to Claude, but is not logged: it can
            // contain Jira's response text and what the user asked for.
            Log.shared.info("\(tool.name) failed: \(failureReason(error)) (\(Int(Date().timeIntervalSince(started) * 1000)) ms)")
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

/// Thrown internally for a request the client cancelled; it gets no response.
struct RequestCancelled: Error {}

struct RPCError: Error {
    let code: Int
    let message: String
}
