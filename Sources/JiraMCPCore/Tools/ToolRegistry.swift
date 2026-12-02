import Foundation

/// The complete set of tools, filtered by the current access policy.
public struct ToolRegistry: Sendable {
    public let tools: [Tool]

    public init(tools: [Tool]) {
        self.tools = tools
    }

    public init() {
        self.tools = ReadTools.all + WriteTools.all + [RawAPITool.tool]
    }

    public static let standard = ToolRegistry()

    /// Tools that are usable under `policy`. In read-only mode, write and
    /// delete tools are hidden entirely, so Claude doesn't even try them.
    public func visibleTools(for policy: AccessPolicy) -> [Tool] {
        tools.filter { policy.allows($0.kind) }
    }

    public func tool(named name: String) -> Tool? {
        tools.first { $0.name == name }
    }
}
