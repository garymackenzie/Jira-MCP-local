import Foundation
import XCTest

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@testable import JiraMCPCore

final class UpdateTests: XCTestCase {
    private let base = "https://github.com/garymackenzie/Jira-MCP-local/releases/download"

    private func releaseJSON(
        tag: String = "v1.2.0", zipURL: String? = nil, checksumURL: String? = nil, size: JSONValue = 1_200_000,
        draft: Bool = false, prerelease: Bool = false, includeChecksum: Bool = true
    ) -> JSONValue {
        let version = String(tag.dropFirst())
        var assets: [JSONValue] = [
            [
                "name": .string("JiraMCP-\(version).zip"), "size": size,
                "browser_download_url": .string(zipURL ?? "\(base)/\(tag)/JiraMCP-\(version).zip"),
            ],
            // Unrelated files are ignored, wherever they point.
            ["name": "notes.txt", "size": 3, "browser_download_url": "https://example.com/notes.txt"],
        ]
        if includeChecksum {
            assets.append([
                "name": .string("JiraMCP-\(version).zip.sha256"), "size": 84,
                "browser_download_url": .string(checksumURL ?? "\(base)/\(tag)/JiraMCP-\(version).zip.sha256"),
            ])
        }
        return ["tag_name": .string(tag), "draft": .bool(draft), "prerelease": .bool(prerelease), "assets": .array(assets)]
    }

    // MARK: - Versions

    func testVersionParsing() {
        XCTAssertEqual(SemanticVersion("1.2.3"), SemanticVersion(major: 1, minor: 2, patch: 3))
        XCTAssertEqual(SemanticVersion("v10.0.12")?.description, "10.0.12")
        for bad in ["", "1.2", "1.2.3.4", "1.2.x", "1.2.3-beta", "1..3", " 1.2.3", "+1.2.3", "1.-2.3", "V1.2.3", "1.2.3\n", "1.2.99999999999999999999"] {
            XCTAssertNil(SemanticVersion(bad), bad)
        }
    }

    func testVersionOrderingIsNumeric() {
        XCTAssertTrue(SemanticVersion("1.9.0")! < SemanticVersion("1.10.0")!)
        XCTAssertTrue(SemanticVersion("1.1.9")! < SemanticVersion("1.2.0")!)
        XCTAssertTrue(SemanticVersion("1.9.9")! < SemanticVersion("2.0.0")!)
        XCTAssertFalse(SemanticVersion("1.1.0")! < SemanticVersion("1.1.0")!)
    }

    func testIsNewer() {
        XCTAssertTrue(UpdateCheck.isNewer(SemanticVersion("1.2.0")!, than: "1.1.0"))
        XCTAssertFalse(UpdateCheck.isNewer(SemanticVersion("1.1.0")!, than: "1.1.0"))
        XCTAssertFalse(UpdateCheck.isNewer(SemanticVersion("1.0.0")!, than: "1.1.0"), "never downgrade")
        XCTAssertFalse(UpdateCheck.isNewer(SemanticVersion("9.0.0")!, than: "dev"), "development builds are left alone")
    }

    func testCurrentVersionIsAPlainVersion() {
        XCTAssertNotNil(SemanticVersion(JiraMCPVersion.current))
    }

    // MARK: - Release record

    func testParsesRelease() throws {
        let release = try UpdateCheck.parseRelease(releaseJSON())
        XCTAssertEqual(release.version.description, "1.2.0")
        XCTAssertEqual(release.tag, "v1.2.0")
        XCTAssertEqual(release.zipName, "JiraMCP-1.2.0.zip")
        XCTAssertEqual(release.zipURL.absoluteString, "\(base)/v1.2.0/JiraMCP-1.2.0.zip")
        XCTAssertEqual(release.checksumURL.absoluteString, "\(base)/v1.2.0/JiraMCP-1.2.0.zip.sha256")
        XCTAssertEqual(release.zipSize, 1_200_000)
        XCTAssertEqual(release.pageURL.absoluteString, "https://github.com/garymackenzie/Jira-MCP-local/releases/tag/v1.2.0")
    }

    func testRejectsUnexpectedReleases() {
        let bad: [JSONValue] = [
            releaseJSON(tag: "1.2.0"),
            releaseJSON(tag: "v1.2"),
            releaseJSON(tag: "v1.2.0-beta"),
            releaseJSON(tag: "v01.2.0"),
            releaseJSON(draft: true),
            releaseJSON(prerelease: true),
            releaseJSON(includeChecksum: false),
            releaseJSON(size: 0),
            releaseJSON(size: .int(UpdateCheck.maxDownloadBytes + 1)),
            releaseJSON(zipURL: "https://evil.example/JiraMCP-1.2.0.zip"),
            releaseJSON(zipURL: "http://github.com/garymackenzie/Jira-MCP-local/releases/download/v1.2.0/JiraMCP-1.2.0.zip"),
            releaseJSON(zipURL: "https://github.com/someone-else/Jira-MCP-local/releases/download/v1.2.0/JiraMCP-1.2.0.zip"),
            releaseJSON(zipURL: "\(base)/v1.1.0/JiraMCP-1.2.0.zip"),
            releaseJSON(zipURL: "https://github.com@evil.example/garymackenzie/Jira-MCP-local/releases/download/v1.2.0/JiraMCP-1.2.0.zip"),
            releaseJSON(checksumURL: "https://evil.example/JiraMCP-1.2.0.zip.sha256"),
            ["tag_name": "v1.2.0"],
            [:],
        ]
        for (i, json) in bad.enumerated() {
            XCTAssertThrowsError(try UpdateCheck.parseRelease(json), "case \(i)")
        }
    }

    // MARK: - Download hosts

    func testTrustedDownloadHosts() {
        for ok in [
            "https://github.com/garymackenzie/Jira-MCP-local/releases/download/v1.2.0/JiraMCP-1.2.0.zip",
            "https://objects.githubusercontent.com/github-production-release-asset/1?x=y",
            "https://release-assets.githubusercontent.com/a/b",
            "https://GitHub.com:443/x",
        ] {
            XCTAssertTrue(UpdateCheck.isTrustedDownloadHost(URL(string: ok)!), ok)
        }
        for bad in [
            "http://github.com/x", "https://github.com.evil.example/x", "https://evilgithubusercontent.com/x",
            "https://githubusercontent.com.evil.example/x", "https://user@github.com/x", "https://github.com:8443/x",
            "https://example.com/github.com", "file:///tmp/x", "https://api.github.com/x",
        ] {
            XCTAssertFalse(UpdateCheck.isTrustedDownloadHost(URL(string: bad)!), bad)
        }
    }

    // MARK: - Checksum file

    func testParsesChecksumFile() {
        let hash = String(repeating: "ab12", count: 16)
        XCTAssertEqual(UpdateCheck.parseChecksum("\(hash)  JiraMCP-1.2.0.zip\n", fileName: "JiraMCP-1.2.0.zip"), hash)
        XCTAssertEqual(UpdateCheck.parseChecksum("\(hash.uppercased()) *JiraMCP-1.2.0.zip", fileName: "JiraMCP-1.2.0.zip"), hash)
        XCTAssertNil(UpdateCheck.parseChecksum("\(hash)  Other.zip\n", fileName: "JiraMCP-1.2.0.zip"))
        XCTAssertNil(UpdateCheck.parseChecksum("\(hash.dropLast())  JiraMCP-1.2.0.zip", fileName: "JiraMCP-1.2.0.zip"))
        XCTAssertNil(UpdateCheck.parseChecksum(String(repeating: "zz", count: 32) + "  JiraMCP-1.2.0.zip", fileName: "JiraMCP-1.2.0.zip"))
        XCTAssertNil(UpdateCheck.parseChecksum("<html>Not Found</html>", fileName: "JiraMCP-1.2.0.zip"))
        XCTAssertNil(UpdateCheck.parseChecksum("", fileName: "JiraMCP-1.2.0.zip"))
    }

    // MARK: - Asking GitHub

    func testNewerReleaseAsksGitHubAnonymously() async throws {
        let json = releaseJSON()
        let transport = MockTransport { _ in .json(json) }
        let release = try await UpdateCheck.newerRelease(than: "1.1.0", transport: transport)
        XCTAssertEqual(release?.version.description, "1.2.0")

        XCTAssertEqual(transport.requests.count, 1)
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.url.absoluteString, "https://api.github.com/repos/garymackenzie/Jira-MCP-local/releases/latest")
        XCTAssertNil(request.body)
        XCTAssertFalse(request.headers.keys.contains { $0.lowercased() == "authorization" }, "no credentials are sent")
    }

    func testNoUpdateWhenAlreadyCurrentOrNewer() async throws {
        let json = releaseJSON()
        let transport = MockTransport { _ in .json(json) }
        let same = try await UpdateCheck.newerRelease(than: "1.2.0", transport: transport)
        XCTAssertNil(same)
        let ahead = try await UpdateCheck.newerRelease(than: "2.0.0", transport: transport)
        XCTAssertNil(ahead)
    }

    func testNoReleasesYet() async throws {
        let transport = MockTransport { _ in HTTPResponse(status: 404, body: Data("{}".utf8)) }
        let release = try await UpdateCheck.newerRelease(than: "1.1.0", transport: transport)
        XCTAssertNil(release)
    }

    func testErrorsAreExplained() async {
        for status in [403, 429, 500, 302] {
            let transport = MockTransport { _ in HTTPResponse(status: status, body: Data()) }
            do {
                _ = try await UpdateCheck.newerRelease(than: "1.1.0", transport: transport)
                XCTFail("expected an error for HTTP \(status)")
            } catch {
                XCTAssertTrue(error is UpdateError, "HTTP \(status): \(error)")
            }
        }
        let offline = MockTransport { _ in throw URLError(.notConnectedToInternet) }
        do {
            _ = try await UpdateCheck.newerRelease(than: "1.1.0", transport: offline)
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue((error as? UpdateError)?.message.contains("internet") == true)
        }
        let garbage = MockTransport { _ in HTTPResponse(status: 200, body: Data("<html>".utf8)) }
        do {
            _ = try await UpdateCheck.newerRelease(than: "1.1.0", transport: garbage)
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue(error is UpdateError)
        }
    }
}
