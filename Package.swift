// swift-tools-version:5.9
//
// Jira MCP — a local Model Context Protocol server for Jira, with a macOS
// menu bar app for settings.
//
// Layout:
//   JiraMCPCore  – platform-neutral library: MCP protocol, Jira client, tools,
//                  configuration, Claude integration helpers. No third-party
//                  dependencies (keeps the supply chain of a credential-handling
//                  tool as small as possible).
//   JiraMCP      – the single executable. With the `mcp` argument it runs the
//                  stdio MCP server (this is what Claude launches). Without
//                  arguments, on macOS, it runs the menu bar settings app.

import PackageDescription

let package = Package(
    name: "JiraMCP",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "JiraMCP", targets: ["JiraMCP"]),
        .library(name: "JiraMCPCore", targets: ["JiraMCPCore"]),
    ],
    targets: [
        .target(
            name: "JiraMCPCore",
            path: "Sources/JiraMCPCore"
        ),
        .executableTarget(
            name: "JiraMCP",
            dependencies: ["JiraMCPCore"],
            path: "Sources/JiraMCP"
        ),
        .testTarget(
            name: "JiraMCPCoreTests",
            dependencies: ["JiraMCPCore"],
            path: "Tests/JiraMCPCoreTests"
        ),
    ]
)
