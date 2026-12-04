import Foundation
import XCTest

@testable import JiraMCPCore

/// A grant store whose reads and writes always fail (e.g. Keychain locked).
private struct FailingGrantStore: AccessGrantStore {
    func readGrant() throws -> AccessGrant? { throw AccessGrantStoreError("locked") }
    func saveGrant(_ grant: AccessGrant) throws { throw AccessGrantStoreError("locked") }
}

private func permissions(_ url: URL) -> Int? {
    let number = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? NSNumber
    return number.map { $0.intValue & 0o777 }
}

final class AccessGrantTests: XCTestCase {
    private let readWriteDeleteJSON =
        #"{"jiraURL":"https://x.atlassian.net","username":"a@b.c","accessMode":"readWrite","allowDelete":true}"#
    private let readWriteJSON =
        #"{"jiraURL":"https://x.atlassian.net","username":"a@b.c","accessMode":"readWrite","allowDelete":false}"#

    private func makeStore(in dir: URL = Fixtures.tempDirectory()) -> ConfigStore {
        ConfigStore(fileURL: dir.appendingPathComponent("config.json"))
    }

    private func resolver(_ store: ConfigStore, environment: [String: String] = [:]) -> SettingsResolver {
        SettingsResolver(configStore: store, tokenStore: InMemoryTokenStore(), environment: environment)
    }

    /// Edits config.json the way another program would, bypassing ConfigStore.
    private func tamper(_ store: ConfigStore, _ json: String) throws {
        try FileManager.default.createDirectory(
            at: store.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(json.utf8).write(to: store.fileURL)
    }

    private func config(_ mode: AccessMode, allowDelete: Bool = false) -> AppConfig {
        AppConfig(jiraURL: "https://x.atlassian.net", username: "a@b.c", accessMode: mode, allowDelete: allowDelete)
    }

    // MARK: - Where the grant lives

    func testCustomLocationsNeverUseTheKeychain() {
        let store = makeStore()
        XCTAssertTrue(store.grantStore is FileAccessGrantStore)
        XCTAssertEqual(
            (store.grantStore as? FileAccessGrantStore)?.fileURL,
            store.fileURL.deletingLastPathComponent().appendingPathComponent("access-grant"))

        // The default path, but with the directory override set: still a file.
        let overridden = ConfigStore.defaultGrantStore(
            for: AppPaths.configFile(environment: [:]), environment: ["JIRA_MCP_CONFIG_DIR": "/tmp/x"])
        XCTAssertTrue(overridden is FileAccessGrantStore)

        #if canImport(Security)
            // Only constructed here, never read or written.
            let real = ConfigStore.defaultGrantStore(for: AppPaths.configFile(environment: [:]), environment: [:])
            XCTAssertTrue(real is KeychainAccessGrantStore)
        #endif
    }

    // MARK: - Tampering

    func testTamperedConfigWithoutGrantIsReadOnly() throws {
        let store = makeStore()
        try tamper(store, readWriteDeleteJSON)

        let r = resolver(store)
        XCTAssertEqual(r.policy(), .readOnly)
        XCTAssertEqual(r.effectiveConfig().accessMode, .readOnly)
        XCTAssertEqual(r.effectiveConfig().jiraURL, "https://x.atlassian.net", "Non-access settings are unaffected")
        XCTAssertEqual(try store.load()?.accessMode, .readOnly)
        XCTAssertEqual(try store.load()?.allowDelete, false)
        XCTAssertEqual(try store.loadUnverified()?.accessMode, .readWrite)

        let limited = r.accessLimitedByGrant()
        XCTAssertEqual(limited?.requested, .readWriteDelete)
        XCTAssertEqual(limited?.allowed, .readOnly)
    }

    func testTamperingAfterSavingReadOnlyStaysReadOnly() throws {
        let store = makeStore()
        try store.save(config(.readOnly))
        try tamper(store, readWriteJSON)
        XCTAssertEqual(resolver(store).policy(), .readOnly)
    }

    // MARK: - Granting through the app

    func testSavingReadWriteGrantsIt() throws {
        let store = makeStore()
        try store.save(config(.readWrite))
        let r = resolver(store)
        XCTAssertEqual(r.policy(), AccessPolicy(mode: .readWrite, allowDelete: false))
        XCTAssertNil(r.accessLimitedByGrant())
        XCTAssertEqual(try store.grantStore.readGrant(), .readWrite)
        XCTAssertEqual(try store.load(), config(.readWrite))
    }

    func testLoweringRevokesTheGrant() throws {
        let dir = Fixtures.tempDirectory()
        let store = makeStore(in: dir)
        try store.save(config(.readWrite, allowDelete: true))
        let r = resolver(store)
        XCTAssertTrue(r.policy().allows(.delete))

        // Lowered by "the app" (a separate ConfigStore, as in another process).
        let app = makeStore(in: dir)
        try app.save(config(.readOnly))
        XCTAssertEqual(r.policy(), .readOnly)
        XCTAssertEqual(try store.grantStore.readGrant(), .readOnly)

        // The old grant must not come back when the file is edited again,
        // even though `r` cached it while it was valid.
        try tamper(store, readWriteDeleteJSON)
        XCTAssertEqual(r.policy(), .readOnly)
    }

    func testLoweringToNoDeleteRevokesDelete() throws {
        let store = makeStore()
        try store.save(config(.readWrite, allowDelete: true))
        try store.save(config(.readWrite))
        try tamper(store, readWriteDeleteJSON)
        XCTAssertEqual(resolver(store).policy(), AccessPolicy(mode: .readWrite, allowDelete: false))
    }

    func testDeleteNeedsTheDeleteGrant() throws {
        let store = makeStore()
        try store.save(config(.readWrite))
        try tamper(store, readWriteDeleteJSON)
        let policy = resolver(store).policy()
        XCTAssertTrue(policy.allows(.write))
        XCTAssertFalse(policy.allows(.delete))
        XCTAssertEqual(resolver(store).accessLimitedByGrant()?.allowed, .readWrite)

        try store.save(config(.readWrite, allowDelete: true))
        XCTAssertTrue(resolver(store).policy().allows(.delete))
        XCTAssertEqual(try store.grantStore.readGrant(), .readWriteDelete)
    }

    // MARK: - Failures are read-only

    func testCorruptGrantIsReadOnly() throws {
        let store = makeStore()
        try store.save(config(.readWrite))
        let grantFile = try XCTUnwrap(store.grantStore as? FileAccessGrantStore).fileURL
        try Data("readWriteDelete-please".utf8).write(to: grantFile)
        // A fresh store (no cached grant), as a newly started server would have.
        XCTAssertEqual(resolver(makeStore(in: store.fileURL.deletingLastPathComponent())).policy(), .readOnly)
    }

    func testUnreadableGrantIsReadOnlyAndNeverThrows() throws {
        let dir = Fixtures.tempDirectory()
        try tamper(makeStore(in: dir), readWriteDeleteJSON)
        let store = ConfigStore(fileURL: dir.appendingPathComponent("config.json"), grantStore: FailingGrantStore())
        XCTAssertEqual(resolver(store).policy(), .readOnly)
        XCTAssertEqual(try store.load()?.accessMode, .readOnly)
        XCTAssertEqual(store.grantedAccess(), .readOnly)
    }

    func testRaisingFailsCleanlyIfTheGrantCannotBeSaved() throws {
        let dir = Fixtures.tempDirectory()
        let store = ConfigStore(fileURL: dir.appendingPathComponent("config.json"), grantStore: FailingGrantStore())
        XCTAssertThrowsError(try store.save(config(.readWrite)))
        XCTAssertNil(try store.loadUnverified(), "The config must not be written if the grant wasn't")
    }

    func testInMemoryGrantStore() throws {
        let grants = InMemoryAccessGrantStore()
        let store = ConfigStore(fileURL: Fixtures.tempDirectory().appendingPathComponent("config.json"), grantStore: grants)
        try store.save(config(.readWrite))
        XCTAssertEqual(try grants.readGrant(), .readWrite)
        XCTAssertEqual(resolver(store).policy().mode, .readWrite)
        try grants.saveGrant(.readOnly)
        try tamper(store, readWriteJSON)  // changes the file, so the cached grant is dropped
        XCTAssertEqual(resolver(store).policy(), .readOnly)
    }

    // MARK: - Environment variables

    func testEnvironmentOverridesConfigAndGrant() throws {
        let store = makeStore()
        try tamper(store, readWriteDeleteJSON)  // no grant

        let rw = resolver(store, environment: ["JIRA_ACCESS_MODE": "read-write"])
        XCTAssertEqual(rw.policy(), AccessPolicy(mode: .readWrite, allowDelete: false), "Delete still needs a grant")
        XCTAssertEqual(rw.accessEnvironmentOverrides(), ["JIRA_ACCESS_MODE"])

        let rwd = resolver(store, environment: ["JIRA_READ_ONLY": "false", "JIRA_ALLOW_DELETE": "true"])
        XCTAssertTrue(rwd.policy().allows(.delete))
        XCTAssertEqual(rwd.accessEnvironmentOverrides(), ["JIRA_READ_ONLY", "JIRA_ALLOW_DELETE"])

        try store.save(config(.readWrite, allowDelete: true))
        let ro = resolver(store, environment: ["JIRA_ACCESS_MODE": "read-only"])
        XCTAssertEqual(ro.policy(), .readOnly)

        XCTAssertEqual(resolver(store).accessEnvironmentOverrides(), [])
        XCTAssertEqual(resolver(store, environment: ["JIRA_READ_ONLY": "maybe"]).accessEnvironmentOverrides(), [])
    }

    func testDiagnosticsReportsOverridesAndMissingGrant() async throws {
        let store = makeStore()
        try tamper(store, readWriteJSON)

        let items = await Diagnostics.run(resolver: resolver(store), transport: MockTransport(), executablePath: nil)
        XCTAssertTrue(items.contains { $0.level == .problem && $0.message.contains("re-select the access level") })
        XCTAssertFalse(items.contains { $0.message.contains("environment variable") })

        let overridden = await Diagnostics.run(
            resolver: resolver(store, environment: ["JIRA_ALLOW_DELETE": "false"]), transport: MockTransport(),
            executablePath: nil)
        XCTAssertTrue(overridden.contains { $0.level == .info && $0.message.contains("JIRA_ALLOW_DELETE") })

        try store.save(config(.readWrite))
        let granted = await Diagnostics.run(resolver: resolver(store), transport: MockTransport(), executablePath: nil)
        XCTAssertFalse(granted.contains { $0.message.contains("re-select the access level") })
    }

    // MARK: - File permissions

    func testSavedFilesArePrivate() throws {
        let dir = Fixtures.tempDirectory()
        let store = makeStore(in: dir)
        try store.save(config(.readWrite))
        XCTAssertEqual(permissions(store.fileURL), 0o600)
        XCTAssertEqual(permissions(dir.appendingPathComponent("access-grant")), 0o600)

        let tokens = FileTokenStore(fileURL: dir.appendingPathComponent("token"))
        try tokens.saveToken("secret")
        XCTAssertEqual(permissions(tokens.fileURL), 0o600)

        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".tmp") }
        XCTAssertEqual(leftovers, [], "No temporary files may be left behind")
    }

    func testSecureWriteNarrowsAnExistingWideFile() throws {
        let url = Fixtures.tempDirectory().appendingPathComponent("token")
        try Data("old".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        try SecureFile.writeAtomically(Data("new".utf8), to: url)
        XCTAssertEqual(permissions(url), 0o600)
        XCTAssertEqual(String(decoding: try Data(contentsOf: url), as: UTF8.self), "new")
    }

    func testSecureWriteFailsWithoutLeavingTheTarget() {
        let url = Fixtures.tempDirectory().appendingPathComponent("missing-dir/file")
        XCTAssertThrowsError(try SecureFile.writeAtomically(Data("x".utf8), to: url))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testClaudeIntegrationPreservesPrivatePermissions() throws {
        let url = Fixtures.tempDirectory().appendingPathComponent("Claude/claude_desktop_config.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"mcpServers":{"other":{"command":"x","env":{"API_KEY":"secret"}}}}"#.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)

        let backup = try XCTUnwrap(try ClaudeIntegration.installInClaudeDesktop(executablePath: "/x/JiraMCP", configURL: url))
        XCTAssertEqual(permissions(url), 0o600)
        XCTAssertEqual(permissions(backup), 0o600)
        XCTAssertNil(try JSONValue.decode(Data(contentsOf: backup))["mcpServers"]?["jira"])

        try ClaudeIntegration.uninstallFromClaudeDesktop(configURL: url)
        XCTAssertEqual(permissions(url), 0o600)
    }

    func testClaudeIntegrationKeepsExistingModeAndNarrowsBackup() throws {
        let url = Fixtures.tempDirectory().appendingPathComponent("claude_desktop_config.json")
        try Data("{}".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        let backup = try XCTUnwrap(try ClaudeIntegration.installInClaudeDesktop(executablePath: "/x/JiraMCP", configURL: url))
        XCTAssertEqual(permissions(url), 0o644, "The user's chosen mode is kept, not widened or changed")
        XCTAssertEqual(permissions(backup), 0o600, "The backup is owner-only")
    }

    func testClaudeIntegrationCreatesNewFilePrivate() throws {
        let url = Fixtures.tempDirectory().appendingPathComponent("Claude/claude_desktop_config.json")
        XCTAssertNil(try ClaudeIntegration.installInClaudeDesktop(executablePath: "/x/JiraMCP", configURL: url))
        XCTAssertEqual(permissions(url), 0o600)
    }
}
