import Foundation

/// A release version such as `1.2.3`. Only plain three-part versions are
/// accepted; anything else (pre-releases, build metadata) is not a version the
/// app updates to.
public struct SemanticVersion: Comparable, Hashable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    /// Parses `1.2.3` or `v1.2.3`. Returns nil for anything else.
    public init?(_ text: String) {
        var s = Substring(text)
        if s.hasPrefix("v") { s = s.dropFirst() }
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var numbers: [Int] = []
        for part in parts {
            // ASCII digits only, no signs or spaces, and short enough not to overflow.
            guard !part.isEmpty, part.count <= 9, part.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }), let n = Int(part)
            else { return nil }
            numbers.append(n)
        }
        self.init(major: numbers[0], minor: numbers[1], patch: numbers[2])
    }

    public var description: String { "\(major).\(minor).\(patch)" }

    public static func < (a: SemanticVersion, b: SemanticVersion) -> Bool {
        (a.major, a.minor, a.patch) < (b.major, b.minor, b.patch)
    }
}

/// A published release the app can update to.
public struct UpdateRelease: Equatable, Sendable {
    public let version: SemanticVersion
    public let tag: String
    /// The release's page on GitHub, for people who prefer to download by hand.
    public let pageURL: URL
    public let zipName: String
    public let zipURL: URL
    public let zipSize: Int
    public let checksumURL: URL
}

public struct UpdateError: Error, LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Finds new releases of Jira MCP on GitHub.
///
/// This is the only code that talks to anything other than the configured
/// Jira site. It sends no credentials and nothing about the user: one
/// anonymous request for the public "latest release" record. Only the menu
/// bar app uses it; the MCP server never checks for updates.
public enum UpdateCheck {
    public static let repository = "garymackenzie/Jira-MCP-local"

    /// Largest download the updater accepts (the app is about 1 MB zipped).
    public static let maxDownloadBytes = 100 * 1024 * 1024

    public static var latestReleaseURL: URL {
        URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
    }

    public static var releasesPageURL: URL {
        URL(string: "https://github.com/\(repository)/releases/latest")!
    }

    /// Asks GitHub for the latest release. Returns nil when there is none yet.
    public static func latestRelease(transport: HTTPTransport = URLSessionTransport.shared) async throws -> UpdateRelease? {
        let request = HTTPRequest(
            method: "GET", url: latestReleaseURL,
            headers: [
                "Accept": "application/vnd.github+json",
                "X-GitHub-Api-Version": "2022-11-28",
                "User-Agent": "JiraMCP/\(JiraMCPVersion.current)",
            ])
        let response: HTTPResponse
        do {
            response = try await transport.send(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw UpdateError("Couldn't reach GitHub to check for updates. Check your internet connection and try again.")
        }
        switch response.status {
        case 200:
            break
        case 404:
            return nil
        case 403, 429:
            throw UpdateError("GitHub is limiting update checks from your network at the moment. Try again later.")
        default:
            throw UpdateError("GitHub answered the update check with HTTP \(response.status). Try again later.")
        }
        guard let json = try? JSONValue.decode(response.body) else {
            throw UpdateError("GitHub's answer to the update check could not be read.")
        }
        return try parseRelease(json)
    }

    /// The latest release, if it is newer than `current`.
    public static func newerRelease(
        than current: String = JiraMCPVersion.current, transport: HTTPTransport = URLSessionTransport.shared
    ) async throws -> UpdateRelease? {
        guard let release = try await latestRelease(transport: transport) else { return nil }
        return isNewer(release.version, than: current) ? release : nil
    }

    /// `false` when `current` isn't a plain version (e.g. a development build):
    /// such a build is never replaced automatically.
    public static func isNewer(_ candidate: SemanticVersion, than current: String) -> Bool {
        guard let currentVersion = SemanticVersion(current) else { return false }
        return candidate > currentVersion
    }

    /// Reads GitHub's release record. Throws if it isn't a normal release with
    /// the two expected files at the expected addresses.
    public static func parseRelease(_ json: JSONValue) throws -> UpdateRelease {
        guard let tag = json["tag_name"]?.stringValue, tag.hasPrefix("v"), let version = SemanticVersion(tag) else {
            throw UpdateError("The latest release on GitHub has an unexpected version name.")
        }
        if json["draft"]?.boolValue == true || json["prerelease"]?.boolValue == true {
            throw UpdateError("The latest release on GitHub is not a final release.")
        }
        // Built here, not taken from the response.
        let canonicalTag = "v\(version)"
        guard tag == canonicalTag, let pageURL = URL(string: "https://github.com/\(repository)/releases/tag/\(canonicalTag)") else {
            throw UpdateError("The latest release on GitHub has an unexpected version name.")
        }
        let zipName = "JiraMCP-\(version).zip"
        let checksumName = zipName + ".sha256"
        var archive: (url: URL, size: Int)?
        var checksum: URL?
        for asset in json["assets"]?.arrayValue ?? [] {
            guard let name = asset["name"]?.stringValue, name == zipName || name == checksumName else { continue }
            guard let text = asset["browser_download_url"]?.stringValue, let url = URL(string: text),
                isReleaseAssetURL(url, tag: canonicalTag, name: name)
            else {
                throw UpdateError("The release's download address for \(name) is not the expected GitHub address.")
            }
            if name == zipName {
                guard let size = asset["size"]?.intValue, size > 0, size <= maxDownloadBytes else {
                    throw UpdateError("The release's download has an unexpected size.")
                }
                archive = (url, size)
            } else {
                checksum = url
            }
        }
        guard let archive, let checksum else {
            throw UpdateError("Release \(version) has no download for this app yet. Try again in a few minutes.")
        }
        return UpdateRelease(
            version: version, tag: canonicalTag, pageURL: pageURL, zipName: zipName, zipURL: archive.url, zipSize: archive.size,
            checksumURL: checksum)
    }

    /// `true` only for the exact address GitHub serves this repository's
    /// release file from.
    static func isReleaseAssetURL(_ url: URL, tag: String, name: String) -> Bool {
        url.absoluteString == "https://github.com/\(repository)/releases/download/\(tag)/\(name)"
    }

    /// Where a download may be redirected to: GitHub serves release files from
    /// its own storage hosts. HTTPS only, default port, no login in the URL.
    public static func isTrustedDownloadHost(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased(), url.user == nil, url.password == nil,
            url.port == nil || url.port == 443
        else { return false }
        return host == "github.com" || host.hasSuffix(".githubusercontent.com")
    }

    /// Extracts the SHA-256 for `fileName` from the text of a `.sha256` file
    /// (`<64 hex digits>  <file name>`, as written by `shasum -a 256`).
    public static func parseChecksum(_ text: String, fileName: String) -> String? {
        for line in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count == 2 else { continue }
            var name = fields[1]
            if name.hasPrefix("*") { name = name.dropFirst() }  // binary-mode marker
            let hash = fields[0].lowercased()
            guard name == fileName, hash.utf8.count == 64,
                hash.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) })
            else { continue }
            return hash
        }
        return nil
    }
}
