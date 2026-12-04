import Foundation
import XCTest

@testable import JiraMCPCore

final class ActivityLogTests: XCTestCase {
    private func makeLog() -> ActivityLog {
        ActivityLog(fileURL: Fixtures.tempDirectory().appendingPathComponent("activity.json"))
    }

    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    func testEmptyWhenNothingRecorded() {
        let log = makeLog()
        XCTAssertEqual(log.entries(), [])
        XCTAssertFalse(ActivityLog.isInUse(log.entries()))
    }

    func testRecordsNewestFirstAndKeepsOnlyTheLatest() {
        let log = makeLog()
        for i in 0..<(ActivityLog.maxEntries + 5) {
            log.record(tool: "tool_\(i)", ok: i % 2 == 0, at: base.addingTimeInterval(Double(i)))
        }
        let entries = log.entries()
        XCTAssertEqual(entries.count, ActivityLog.maxEntries)
        XCTAssertEqual(entries.first?.tool, "tool_\(ActivityLog.maxEntries + 4)")
        XCTAssertEqual(entries.first?.ok, true)
        XCTAssertEqual(entries.last?.tool, "tool_5")
        XCTAssertEqual(entries.map(\.at), entries.map(\.at).sorted(by: >))
    }

    func testAnotherProcessSeesTheSameFile() {
        let log = makeLog()
        log.record(tool: "jira_whoami", ok: true, at: base)
        // A second instance on the same file stands in for the menu bar app.
        let reader = ActivityLog(fileURL: log.fileURL)
        XCTAssertEqual(reader.entries(), [ActivityEntry(at: base, tool: "jira_whoami", ok: true)])
    }

    func testFileIsPrivateAndHoldsOnlyTimeToolAndOutcome() throws {
        let log = makeLog()
        log.record(tool: "jira_whoami", ok: false, at: base)
        XCTAssertEqual(SecureFile.permissions(of: log.fileURL), 0o600)
        let json = try JSONValue.decode(Data(contentsOf: log.fileURL))
        let entry = try XCTUnwrap(json["entries"]?[0]?.objectValue)
        XCTAssertEqual(Set(entry.keys), ["at", "tool", "ok"])
    }

    func testUnreadableFileIsTreatedAsEmptyAndReplaced() throws {
        let log = makeLog()
        try Data("not json".utf8).write(to: log.fileURL)
        XCTAssertEqual(log.entries(), [])
        log.record(tool: "jira_whoami", ok: true, at: base)
        XCTAssertEqual(log.entries().count, 1)
    }

    func testRecordingToAnUnwritablePlaceDoesNothing() {
        let log = ActivityLog(fileURL: URL(fileURLWithPath: "/dev/null/nope/activity.json"))
        log.record(tool: "jira_whoami", ok: true)
        XCTAssertEqual(log.entries(), [])
    }

    func testInUseWindow() {
        let entries = [ActivityEntry(at: base, tool: "jira_whoami", ok: true)]
        XCTAssertTrue(ActivityLog.isInUse(entries, now: base))
        XCTAssertTrue(ActivityLog.isInUse(entries, now: base.addingTimeInterval(ActivityLog.inUseWindow - 1)))
        XCTAssertFalse(ActivityLog.isInUse(entries, now: base.addingTimeInterval(ActivityLog.inUseWindow)))
        XCTAssertTrue(ActivityLog.isInUse(entries, now: base.addingTimeInterval(-5)), "small clock adjustments still count")
        XCTAssertFalse(ActivityLog.isInUse(entries, now: base.addingTimeInterval(-3600)))
        XCTAssertFalse(ActivityLog.isInUse([], now: base))
    }

    // MARK: - Server

    func testToolCallsAreRecordedWithTheirOutcome() async throws {
        let log = makeLog()
        let box = PolicyBox(.readOnly)
        let ok = MockTransport { _ in .json(["displayName": "Ann", "accountId": "1"]) }
        let whoami = try XCTUnwrap(ToolRegistry.standard.tool(named: "jira_whoami"))
        _ = await MCPServer.execute(
            tool: whoami, arguments: ToolArguments([:]),
            provider: MockProvider(jiraClient: Fixtures.client(transport: ok, policy: box), box: box), activity: log)

        let failing = MockTransport { _ in HTTPResponse(status: 404, body: Data("{}".utf8)) }
        let getIssue = try XCTUnwrap(ToolRegistry.standard.tool(named: "jira_get_issue"))
        _ = await MCPServer.execute(
            tool: getIssue, arguments: ToolArguments(["issue_key": "SECRET-1"]),
            provider: MockProvider(jiraClient: Fixtures.client(transport: failing, policy: box), box: box), activity: log)

        let entries = log.entries()
        XCTAssertEqual(entries.map(\.tool), ["jira_get_issue", "jira_whoami"])
        XCTAssertEqual(entries.map(\.ok), [false, true])
        let text = try String(contentsOf: log.fileURL, encoding: .utf8)
        XCTAssertFalse(text.contains("SECRET-1"), "arguments are never written")
        XCTAssertFalse(text.contains("Ann"), "Jira's answers are never written")
    }

    func testNothingIsRecordedWithoutAnActivityLog() async throws {
        let box = PolicyBox(.readOnly)
        let transport = MockTransport { _ in .json(["displayName": "Ann", "accountId": "1"]) }
        let whoami = try XCTUnwrap(ToolRegistry.standard.tool(named: "jira_whoami"))
        let result = await MCPServer.execute(
            tool: whoami, arguments: ToolArguments([:]),
            provider: MockProvider(jiraClient: Fixtures.client(transport: transport, policy: box), box: box))
        XCTAssertEqual(result["isError"], false)
    }
}
