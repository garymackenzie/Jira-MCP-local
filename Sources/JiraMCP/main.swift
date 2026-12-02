import Foundation
import JiraMCPCore

// One executable, several roles:
//
//   JiraMCP              → the menu bar settings app (macOS)
//   JiraMCP mcp          → the MCP server Claude launches (stdio)
//   JiraMCP doctor       → checks the setup and prints a report
//   JiraMCP setup        → terminal setup (no GUI), mainly for Linux/headless use
//   JiraMCP --version
//
// Using the same executable for the app and the server means the Keychain
// item saved by the app is readable by the server without extra prompts.

let arguments = Array(CommandLine.arguments.dropFirst())

switch arguments.first {
case "mcp", "serve", "--mcp", "--stdio":
    Log.shared.enableFileLogging()
    Log.shared.info("Jira MCP \(JiraMCPVersion.current) starting (pid \(ProcessInfo.processInfo.processIdentifier))")
    StdioServerRunner.run()

case "doctor", "check", "--doctor":
    exit(CLI.doctor())

case "setup", "configure":
    exit(CLI.setup())

case "--version", "-v", "version":
    print("Jira MCP \(JiraMCPVersion.current)")

case "--help", "-h", "help":
    print(CLI.usage)

default:
    #if os(macOS)
        // Finder may pass -psn_… or -NS… arguments; anything else unknown
        // also just opens the app.
        JiraMCPApp.main()
    #else
        print(CLI.usage)
        exit(arguments.isEmpty ? 0 : 64)
    #endif
}
