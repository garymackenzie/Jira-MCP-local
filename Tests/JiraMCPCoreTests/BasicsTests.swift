import Foundation
import XCTest

@testable import JiraMCPCore

final class JSONValueTests: XCTestCase {
    func testRoundTrip() throws {
        let text = #"{"a":1,"b":2.5,"c":"x","d":[true,null],"e":{"f":"g"}}"#
        let value = try JSONValue.decode(text)
        XCTAssertEqual(value["a"], .int(1))
        XCTAssertEqual(value["b"], .double(2.5))
        XCTAssertEqual(value["d"]?[0], .bool(true))
        XCTAssertEqual(value["d"]?[1], .null)
        XCTAssertEqual(value.encodedString(), text)
    }

    func testLenientAccessors() {
        XCTAssertEqual(JSONValue.string("42").intValue, 42)
        XCTAssertEqual(JSONValue.double(3).intValue, 3)
        XCTAssertNil(JSONValue.double(3.5).intValue)
        XCTAssertEqual(JSONValue.string("true").boolValue, true)
        XCTAssertEqual(JSONValue.string("no").boolValue, false)
    }

    func testCompacted() {
        let value: JSONValue = ["a": 1, "b": .null, "c": [], "d": ["e": .null], "f": ""]
        XCTAssertEqual(value.compacted(), ["a": 1])
    }
}

final class JiraURLTests: XCTestCase {
    func testNormalizesCloudURLs() throws {
        XCTAssertEqual(try JiraURL.normalize("acme.atlassian.net").absoluteString, "https://acme.atlassian.net")
        XCTAssertEqual(try JiraURL.normalize("  https://ACME.atlassian.net/  ").absoluteString, "https://acme.atlassian.net")
        XCTAssertEqual(
            try JiraURL.normalize("https://acme.atlassian.net/jira/software/projects/ABC/boards/1?x=1").absoluteString,
            "https://acme.atlassian.net")
        XCTAssertEqual(try JiraURL.normalize("https://acme.atlassian.net/browse/ABC-12").absoluteString, "https://acme.atlassian.net")
    }

    func testKeepsContextPathForSelfHosted() throws {
        XCTAssertEqual(try JiraURL.normalize("https://example.com/jira").absoluteString, "https://example.com/jira")
        XCTAssertEqual(try JiraURL.normalize("https://example.com/jira/browse/ABC-1").absoluteString, "https://example.com/jira")
        XCTAssertEqual(
            try JiraURL.normalize("jira.example.com/secure/Dashboard.jspa").absoluteString, "https://jira.example.com")
    }

    func testRejectsGarbage() {
        XCTAssertThrowsError(try JiraURL.normalize(""))
        XCTAssertThrowsError(try JiraURL.normalize("ftp://example.com"))
        XCTAssertThrowsError(try JiraURL.normalize("not a url"))
    }

    func testGuessesDeployment() throws {
        XCTAssertEqual(JiraURL.guessDeployment(for: try JiraURL.normalize("acme.atlassian.net")), .cloud)
        XCTAssertEqual(JiraURL.guessDeployment(for: try JiraURL.normalize("jira.acme.com")), .dataCenter)
    }
}

final class AccessPolicyTests: XCTestCase {
    func testClassification() {
        XCTAssertEqual(AccessPolicy.classify(method: "GET", path: "/rest/api/2/issue/A-1"), .read)
        XCTAssertEqual(AccessPolicy.classify(method: "POST", path: "/rest/api/3/search/jql"), .read)
        XCTAssertEqual(AccessPolicy.classify(method: "POST", path: "/rest/api/2/search"), .read)
        XCTAssertEqual(AccessPolicy.classify(method: "POST", path: "/rest/api/2/issue"), .write)
        XCTAssertEqual(AccessPolicy.classify(method: "POST", path: "/rest/api/2/search/../issue"), .write)
        XCTAssertEqual(AccessPolicy.classify(method: "PUT", path: "/rest/api/2/issue/A-1"), .write)
        XCTAssertEqual(AccessPolicy.classify(method: "PATCH", path: "/rest/api/2/issue/A-1"), .write)
        XCTAssertEqual(AccessPolicy.classify(method: "DELETE", path: "/rest/api/2/issue/A-1"), .delete)
    }

    func testReadOnlyIsDefault() {
        let policy = AccessPolicy()
        XCTAssertTrue(policy.allows(.read))
        XCTAssertFalse(policy.allows(.write))
        XCTAssertFalse(policy.allows(.delete))
        XCTAssertEqual(AppConfig().policy, .readOnly)
    }

    func testDeleteRequiresWrite() {
        XCTAssertFalse(AccessPolicy(mode: .readOnly, allowDelete: true).allows(.delete))
        XCTAssertFalse(AccessPolicy(mode: .readWrite, allowDelete: false).allows(.delete))
        XCTAssertTrue(AccessPolicy(mode: .readWrite, allowDelete: true).allows(.delete))
        XCTAssertThrowsError(try AccessPolicy(mode: .readWrite).check(.delete)) { error in
            XCTAssertEqual(error as? AccessDeniedError, .deleteDisabled)
        }
        XCTAssertThrowsError(try AccessPolicy().check(.write)) { error in
            XCTAssertEqual(error as? AccessDeniedError, .readOnly)
        }
    }
}

final class ConfigTests: XCTestCase {
    func testTolerantDecodingDefaultsToReadOnly() throws {
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(#"{"jiraURL":"https://x.atlassian.net","accessMode":"bogus"}"#.utf8))
        XCTAssertEqual(config.jiraURL, "https://x.atlassian.net")
        XCTAssertEqual(config.accessMode, .readOnly)
        XCTAssertFalse(config.allowDelete)
    }

    func testSaveAndLoadWithPrivatePermissions() throws {
        let dir = Fixtures.tempDirectory()
        let store = ConfigStore(fileURL: dir.appendingPathComponent("sub/config.json"))
        XCTAssertNil(try store.load())
        let config = AppConfig(jiraURL: "https://x.atlassian.net", username: "a@b.c", accessMode: .readWrite)
        try store.save(config)
        XCTAssertEqual(try store.load(), config)
        let perms = (try FileManager.default.attributesOfItem(atPath: store.fileURL.path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)
        let saved = String(decoding: try Data(contentsOf: store.fileURL), as: UTF8.self)
        XCTAssertFalse(saved.lowercased().contains("token"), "The token must never be written to the config file")
    }

    func testResolverUsesTokenStore() throws {
        let dir = Fixtures.tempDirectory()
        let store = ConfigStore(fileURL: dir.appendingPathComponent("config.json"))
        try store.save(AppConfig(jiraURL: "acme.atlassian.net", username: "me@acme.com"))
        let resolver = SettingsResolver(configStore: store, tokenStore: InMemoryTokenStore(token: " tok \n"), environment: [:])
        let settings = try resolver.connection()
        XCTAssertEqual(settings.baseURL.absoluteString, "https://acme.atlassian.net")
        XCTAssertEqual(settings.token, "tok")
        XCTAssertEqual(settings.authorizationHeader, "Basic " + Data("me@acme.com:tok".utf8).base64EncodedString())
    }

    func testResolverExplainsMissingPieces() throws {
        let dir = Fixtures.tempDirectory()
        let store = ConfigStore(fileURL: dir.appendingPathComponent("config.json"))
        let empty = SettingsResolver(configStore: store, tokenStore: InMemoryTokenStore(), environment: [:])
        XCTAssertThrowsError(try empty.connection()) { XCTAssertEqual($0 as? ConfigurationError, .notConfigured) }

        try store.save(AppConfig(jiraURL: "acme.atlassian.net", username: "me@acme.com"))
        XCTAssertThrowsError(try empty.connection()) { XCTAssertEqual($0 as? ConfigurationError, .missingToken) }

        try store.save(AppConfig(jiraURL: "acme.atlassian.net", username: ""))
        let withToken = SettingsResolver(configStore: store, tokenStore: InMemoryTokenStore(token: "t"), environment: [:])
        XCTAssertThrowsError(try withToken.connection()) { XCTAssertEqual($0 as? ConfigurationError, .missingUsername) }
    }

    func testEnvironmentOverrides() throws {
        let dir = Fixtures.tempDirectory()
        let resolver = SettingsResolver(
            configStore: ConfigStore(fileURL: dir.appendingPathComponent("none.json")),
            tokenStore: InMemoryTokenStore(),
            environment: ["JIRA_URL": "https://jira.corp.example", "JIRA_PERSONAL_TOKEN": "pat", "JIRA_ACCESS_MODE": "read-write"])
        let settings = try resolver.connection()
        XCTAssertEqual(settings.deployment, .dataCenter)
        XCTAssertEqual(settings.authMethod, .bearer)
        XCTAssertEqual(settings.authorizationHeader, "Bearer pat")
        XCTAssertEqual(resolver.policy().mode, .readWrite)
        XCTAssertFalse(resolver.policy().allowDelete)
    }

    func testFileTokenStore() throws {
        let store = FileTokenStore(fileURL: Fixtures.tempDirectory().appendingPathComponent("token"))
        XCTAssertNil(try store.readToken())
        try store.saveToken("abc")
        XCTAssertEqual(try store.readToken(), "abc")
        try store.deleteToken()
        XCTAssertNil(try store.readToken())
    }
}

final class ClaudeIntegrationTests: XCTestCase {
    func testInstallPreservesOtherSettings() throws {
        let url = Fixtures.tempDirectory().appendingPathComponent("Claude/claude_desktop_config.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"globalShortcut":"Cmd+K","mcpServers":{"other":{"command":"npx","args":["x"]}}}"#.utf8).write(to: url)

        XCTAssertEqual(ClaudeIntegration.desktopStatus(executablePath: "/Applications/JiraMCP.app/Contents/MacOS/JiraMCP", configURL: url), .notInstalled)
        let backup = try ClaudeIntegration.installInClaudeDesktop(executablePath: "/Applications/JiraMCP.app/Contents/MacOS/JiraMCP", configURL: url)
        XCTAssertNotNil(backup)

        let config = try JSONValue.decode(Data(contentsOf: url))
        XCTAssertEqual(config["globalShortcut"], "Cmd+K")
        XCTAssertEqual(config["mcpServers"]?["other"]?["command"], "npx")
        XCTAssertEqual(config["mcpServers"]?["jira"]?["command"], "/Applications/JiraMCP.app/Contents/MacOS/JiraMCP")
        XCTAssertEqual(config["mcpServers"]?["jira"]?["args"], ["mcp"])
        XCTAssertEqual(ClaudeIntegration.desktopStatus(executablePath: "/Applications/JiraMCP.app/Contents/MacOS/JiraMCP", configURL: url), .installed)
        XCTAssertEqual(ClaudeIntegration.desktopStatus(executablePath: "/elsewhere/JiraMCP", configURL: url), .otherCommand("/Applications/JiraMCP.app/Contents/MacOS/JiraMCP"))

        try ClaudeIntegration.uninstallFromClaudeDesktop(configURL: url)
        let after = try JSONValue.decode(Data(contentsOf: url))
        XCTAssertNil(after["mcpServers"]?["jira"])
        XCTAssertNotNil(after["mcpServers"]?["other"])
    }

    func testCreatesConfigWhenMissing() throws {
        let url = Fixtures.tempDirectory().appendingPathComponent("Claude/claude_desktop_config.json")
        XCTAssertNil(try ClaudeIntegration.installInClaudeDesktop(executablePath: "/x/JiraMCP", configURL: url))
        XCTAssertEqual(ClaudeIntegration.desktopStatus(executablePath: "/x/JiraMCP", configURL: url), .installed)
    }

    func testRefusesToOverwriteInvalidJSON() throws {
        let url = Fixtures.tempDirectory().appendingPathComponent("claude_desktop_config.json")
        try Data("{ not json".utf8).write(to: url)
        XCTAssertThrowsError(try ClaudeIntegration.installInClaudeDesktop(executablePath: "/x", configURL: url))
        XCTAssertEqual(String(decoding: try Data(contentsOf: url), as: UTF8.self), "{ not json")
        if case .unreadable = ClaudeIntegration.desktopStatus(executablePath: "/x", configURL: url) {} else {
            XCTFail("Expected unreadable status")
        }
    }

    func testClaudeCodeCommandQuotesPaths() {
        XCTAssertEqual(
            ClaudeIntegration.claudeCodeCommand(executablePath: "/Applications/JiraMCP.app/Contents/MacOS/JiraMCP"),
            "claude mcp add --scope user jira -- /Applications/JiraMCP.app/Contents/MacOS/JiraMCP mcp")
        XCTAssertEqual(
            ClaudeIntegration.claudeCodeCommand(executablePath: "/Users/o'neil/My Apps/JiraMCP"),
            #"claude mcp add --scope user jira -- '/Users/o'\''neil/My Apps/JiraMCP' mcp"#)
    }
}
