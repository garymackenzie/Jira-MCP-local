import Foundation

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// Writes newline-delimited JSON-RPC messages to stdout, one at a time.
///
/// Uses `write(2)` directly rather than `FileHandle`, which raises an
/// Objective-C exception (crash) if Claude closes the pipe.
public final class StdoutWriter: @unchecked Sendable {
    private let lock = NSLock()

    public init() {}

    public func write(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        var bytes = Array(line.utf8)
        bytes.append(0x0A)
        var offset = 0
        while offset < bytes.count {
            let n = bytes.withUnsafeBytes { buf in
                #if canImport(Darwin)
                    return Darwin.write(STDOUT_FILENO, buf.baseAddress! + offset, buf.count - offset)
                #else
                    return Glibc.write(STDOUT_FILENO, buf.baseAddress! + offset, buf.count - offset)
                #endif
            }
            if n < 0 {
                if errno == EINTR { continue }
                // Client went away (EPIPE): nothing more to do.
                Log.shared.info("stdout closed; exiting")
                Log.shared.flush()
                exit(0)
            }
            offset += n
        }
    }
}

/// Runs an `MCPServer` over stdin/stdout until stdin closes.
public enum StdioServerRunner {
    public static func run(provider: JiraClientProvider = DefaultClientProvider(), registry: ToolRegistry = .standard) -> Never {
        signal(SIGPIPE, SIG_IGN)
        let writer = StdoutWriter()
        let server = MCPServer(registry: registry, provider: provider, activity: ActivityLog(), send: { writer.write($0) })

        // Watch for settings changes made in the menu bar app.
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { Task { await server.checkForToolListChanges() } }
        timer.resume()

        // One ordered consumer: the reader thread only queues lines, and a
        // single task hands them to the server one at a time, in order. The
        // server answers most messages at once and runs tool calls
        // concurrently, so a slow tool call does not hold up later messages
        // (such as a cancellation of that call).
        var capturedContinuation: AsyncStream<String>.Continuation?
        let lines = AsyncStream<String> { capturedContinuation = $0 }
        guard let continuation = capturedContinuation else {
            fatalError("AsyncStream did not provide a continuation")
        }
        let drained = DispatchSemaphore(value: 0)
        Task.detached {
            for await line in lines {
                await server.receive(line: line)
            }
            // stdin closed: let in-flight requests finish.
            await server.waitUntilIdle()
            drained.signal()
        }

        Thread.detachNewThread {
            while let line = readLine(strippingNewline: true) {
                if line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
                continuation.yield(line)
            }
            // stdin closed: the client has disconnected. Let queued and
            // in-flight requests finish (briefly), then exit.
            Log.shared.info("stdin closed; shutting down")
            continuation.finish()
            _ = drained.wait(timeout: .now() + 5)
            timer.cancel()
            Log.shared.flush()
            exit(0)
        }
        dispatchMain()
    }
}
