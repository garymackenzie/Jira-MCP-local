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
        let server = MCPServer(registry: registry, provider: provider, send: { writer.write($0) })

        // Watch for settings changes made in the menu bar app.
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { Task { await server.checkForToolListChanges() } }
        timer.resume()

        let group = DispatchGroup()
        Thread.detachNewThread {
            while let line = readLine(strippingNewline: true) {
                if line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
                group.enter()
                Task {
                    await server.handle(line: line)
                    group.leave()
                }
            }
            // stdin closed: the client has disconnected. Let in-flight
            // requests finish (briefly), then exit.
            Log.shared.info("stdin closed; shutting down")
            _ = group.wait(timeout: .now() + 5)
            timer.cancel()
            Log.shared.flush()
            exit(0)
        }
        dispatchMain()
    }
}
