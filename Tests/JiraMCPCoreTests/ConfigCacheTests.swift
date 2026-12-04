import Foundation
import XCTest

@testable import JiraMCPCore

/// Counts how often a `ConfigStore` actually reads its file.
private final class ReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return reads
    }

    func read(_ url: URL) throws -> Data {
        lock.lock()
        reads += 1
        lock.unlock()
        return try Data(contentsOf: url)
    }
}

final class ConfigCacheTests: XCTestCase {
    private let readOnlyJSON =
        #"{"jiraURL":"https://one.atlassian.net","username":"a@b.c","accessMode":"readOnly","allowDelete":false}"#
    private let otherJSON =
        #"{"jiraURL":"https://two.atlassian.net","username":"a@b.c","accessMode":"readOnly","allowDelete":false}"#

    private func configURL(in dir: URL = Fixtures.tempDirectory()) -> URL {
        dir.appendingPathComponent("config.json")
    }

    /// A store with an in-memory grant whose file reads are counted. With
    /// `minimumAge` 0 even a file written a moment ago is cached.
    private func countingStore(
        _ url: URL, grants: AccessGrantStore = InMemoryAccessGrantStore(), minimumAge: TimeInterval = 0
    ) -> (ConfigStore, ReadCounter) {
        let counter = ReadCounter()
        let store = ConfigStore(
            fileURL: url, grantStore: grants, readData: { try counter.read($0) }, cacheMinimumAge: minimumAge)
        return (store, counter)
    }

    private func resolver(_ store: ConfigStore) -> SettingsResolver {
        SettingsResolver(configStore: store, tokenStore: InMemoryTokenStore(), environment: [:])
    }

    /// Replaces the file the way another program would: write a new file, rename it over.
    private func replaceExternally(_ url: URL, _ text: String) throws {
        try Data(text.utf8).write(to: url, options: .atomic)
    }

    private func config(_ mode: AccessMode, allowDelete: Bool = false) -> AppConfig {
        AppConfig(jiraURL: "https://x.atlassian.net", username: "a@b.c", accessMode: mode, allowDelete: allowDelete)
    }

    // MARK: - Unchanged file

    func testRepeatedLoadsReturnTheSameConfigAndReadOnce() throws {
        let url = configURL()
        try replaceExternally(url, readOnlyJSON)
        let (store, counter) = countingStore(url)

        let first = try store.load()
        XCTAssertEqual(first?.jiraURL, "https://one.atlassian.net")
        for _ in 0..<5 {
            XCTAssertEqual(try store.load(), first)
            XCTAssertEqual(try store.loadUnverified(), first)
        }
        _ = resolver(store).policy()
        _ = resolver(store).effectiveConfig()
        XCTAssertEqual(counter.count, 1, "An unchanged file is decoded only once")
    }

    func testEmptyFileIsNilAndCached() throws {
        let url = configURL()
        try replaceExternally(url, "")
        let (store, counter) = countingStore(url)
        XCTAssertNil(try store.load())
        XCTAssertNil(try store.load())
        XCTAssertEqual(counter.count, 1)
    }

    // MARK: - Changes are seen on the next call

    func testExternalRewriteIsSeenOnTheNextLoad() throws {
        let url = configURL()
        try replaceExternally(url, readOnlyJSON)
        let (store, counter) = countingStore(url)
        XCTAssertEqual(try store.load()?.jiraURL, "https://one.atlassian.net")

        // Same length as before, so only the file's identity tells them apart.
        try replaceExternally(url, otherJSON)
        XCTAssertEqual(try store.load()?.jiraURL, "https://two.atlassian.net")
        XCTAssertEqual(try store.load()?.jiraURL, "https://two.atlassian.net")
        XCTAssertEqual(counter.count, 2)
    }

    /// Same inode, same size, and quite possibly the same ctime (Linux uses
    /// a coarse clock for file times): only the default minimum age, which
    /// keeps just-written files out of the cache, makes this reliable.
    func testInPlaceRewriteRightAfterAWriteIsSeen() throws {
        let url = configURL()
        try replaceExternally(url, readOnlyJSON)
        let (store, counter) = countingStore(url, minimumAge: ConfigStoreCache.defaultMinimumAge)
        XCTAssertEqual(try store.load()?.jiraURL, "https://one.atlassian.net")
        XCTAssertEqual(try store.load()?.jiraURL, "https://one.atlassian.net")
        XCTAssertEqual(counter.count, 2, "A file changed a moment ago is not cached")

        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data(otherJSON.utf8))
        try handle.close()
        XCTAssertEqual(try store.load()?.jiraURL, "https://two.atlassian.net")
    }

    func testOnlySettledFilesAreCached() throws {
        let cache = ConfigStoreCache(minimumAge: 2)
        let url = configURL()
        try replaceExternally(url, readOnlyJSON)
        let stamp = try XCTUnwrap(FileStamp(path: url.path))
        let written = Date(timeIntervalSince1970: stamp.changeTime)

        cache.storeConfig(AppConfig(), for: stamp, now: written.addingTimeInterval(0.5))
        XCTAssertTrue(cache.config(for: stamp) == nil)
        cache.storeGrant(.readWrite, for: stamp, now: written.addingTimeInterval(0.5))
        XCTAssertNil(cache.grant(for: stamp, now: written.addingTimeInterval(0.6)))

        cache.storeConfig(AppConfig(), for: stamp, now: written.addingTimeInterval(3))
        XCTAssertEqual(cache.config(for: stamp), .some(AppConfig()))
        cache.storeGrant(.readWrite, for: stamp, now: written.addingTimeInterval(3))
        XCTAssertEqual(cache.grant(for: stamp, now: written.addingTimeInterval(4)), .readWrite)
        XCTAssertNil(cache.grant(for: stamp, now: written.addingTimeInterval(3 + ConfigStoreCache.maxAge)))

        cache.invalidate()
        XCTAssertTrue(cache.config(for: stamp) == nil)
        XCTAssertNil(cache.grant(for: stamp, now: written.addingTimeInterval(4)))
    }

    func testDeletedFileIsNil() throws {
        let url = configURL()
        try replaceExternally(url, readOnlyJSON)
        let (store, counter) = countingStore(url)
        XCTAssertNotNil(try store.load())

        try FileManager.default.removeItem(at: url)
        XCTAssertNil(try store.load())
        XCTAssertNil(try store.loadUnverified())
        XCTAssertEqual(resolver(store).effectiveConfig(), AppConfig())
        XCTAssertEqual(counter.count, 1, "A missing file is never read")
    }

    func testFileThatAppearsLaterIsSeen() throws {
        let url = configURL()
        let (store, counter) = countingStore(url)
        XCTAssertNil(try store.load())
        XCTAssertNil(try store.load())
        XCTAssertEqual(counter.count, 0)

        try replaceExternally(url, readOnlyJSON)
        XCTAssertEqual(try store.load()?.jiraURL, "https://one.atlassian.net")
        XCTAssertEqual(counter.count, 1)
    }

    func testCorruptFileIsNotCachedAndAFixIsSeen() throws {
        let url = configURL()
        try replaceExternally(url, "{ not json")
        let (store, counter) = countingStore(url)
        XCTAssertThrowsError(try store.load())
        XCTAssertThrowsError(try store.load())
        XCTAssertEqual(counter.count, 2, "Decode errors are not cached")
        XCTAssertEqual(resolver(store).effectiveConfig(), AppConfig(), "Unreadable means defaults")

        try replaceExternally(url, readOnlyJSON)
        XCTAssertEqual(try store.load()?.jiraURL, "https://one.atlassian.net")
    }

    func testCorruptingACachedFileIsNoticed() throws {
        let url = configURL()
        try replaceExternally(url, readOnlyJSON)
        let (store, _) = countingStore(url)
        XCTAssertNotNil(try store.load())
        try replaceExternally(url, "{ not json")
        XCTAssertThrowsError(try store.load())
    }

    // MARK: - Access level

    func testTamperingIsCappedEvenAfterCaching() throws {
        let url = configURL()
        let grants = InMemoryAccessGrantStore()
        let (store, _) = countingStore(url, grants: grants)
        try store.save(config(.readWrite))
        XCTAssertEqual(try store.load()?.accessMode, .readWrite)
        XCTAssertEqual(try store.load()?.accessMode, .readWrite)

        try replaceExternally(url, #"{"jiraURL":"https://x.atlassian.net","accessMode":"readWrite","allowDelete":true}"#)
        XCTAssertEqual(resolver(store).policy(), AccessPolicy(mode: .readWrite, allowDelete: false))
        XCTAssertEqual(try store.loadUnverified()?.allowDelete, true)
    }

    func testSaveIsSeenByTheSameStore() throws {
        let url = configURL()
        let (store, _) = countingStore(url)
        try store.save(config(.readOnly))
        XCTAssertEqual(try store.load(), config(.readOnly))
        var changed = config(.readWrite)
        changed.username = "someone@else.c"
        try store.save(changed)
        XCTAssertEqual(try store.load(), changed)
    }

    func testPolicyReflectsAnotherInstancesSaveImmediately() throws {
        let dir = Fixtures.tempDirectory()
        let server = ConfigStore(fileURL: configURL(in: dir))
        let r = resolver(server)
        let app = ConfigStore(fileURL: configURL(in: dir))  // as in another process

        try app.save(config(.readWrite, allowDelete: true))
        XCTAssertTrue(r.policy().allows(.delete))
        XCTAssertTrue(r.policy().allows(.delete))

        try app.save(config(.readOnly))
        XCTAssertEqual(r.policy(), .readOnly)

        try app.save(config(.readWrite))
        XCTAssertEqual(r.policy(), AccessPolicy(mode: .readWrite, allowDelete: false))

        var renamed = config(.readWrite)
        renamed.jiraURL = "https://y.atlassian.net"
        try app.save(renamed)
        XCTAssertEqual(r.effectiveConfig().jiraURL, "https://y.atlassian.net")
    }
}
