#if os(macOS)
    import AppKit
    import CryptoKit
    import Foundation
    import JiraMCPCore
    import Security

    /// Downloads a release, checks it, and replaces the running app with it.
    ///
    /// What is checked before anything is replaced:
    ///   - every address is this repository's release on github.com, over
    ///     HTTPS, and redirects may only go to GitHub's own storage hosts;
    ///   - the download has the size GitHub lists and the SHA-256 published
    ///     with the release;
    ///   - the unpacked app is Jira MCP (bundle identifier), is exactly the
    ///     announced version, and that version is newer than this one;
    ///   - its code signature is intact, and if this app is signed by a
    ///     developer team, the new one is signed by the same team.
    ///
    /// Releases that aren't signed with a Developer ID can't be tied to a
    /// publisher by macOS, so for those the trust rests on GitHub: whoever can
    /// publish a release in the repository can publish an update.
    enum AppUpdater {
        struct Failure: LocalizedError {
            let message: String
            init(_ message: String) { self.message = message }
            var errorDescription: String? { message }
        }

        // MARK: - Where this app is installed

        /// The app bundle to replace, or a reason why it can't be replaced.
        static func installLocation() throws -> URL {
            let bundleURL = Bundle.main.bundleURL.standardizedFileURL
            let path = bundleURL.path
            guard path.hasSuffix(".app") else {
                throw Failure("This copy of Jira MCP wasn't started from an app, so it can't update itself.")
            }
            guard !path.contains("/AppTranslocation/") else {
                throw Failure("Move Jira MCP to your Applications folder and open it from there first; macOS is running this copy from a temporary, read-only place.")
            }
            let parent = bundleURL.deletingLastPathComponent().path
            guard FileManager.default.isWritableFile(atPath: parent), FileManager.default.isWritableFile(atPath: path) else {
                throw Failure("Jira MCP doesn't have permission to replace itself in \(parent).")
            }
            return bundleURL
        }

        // MARK: - Download

        /// Downloads the release's zip and checks its size and SHA-256.
        static func download(_ release: UpdateRelease) async throws -> Data {
            let checksumData = try await fetch(release.checksumURL, limit: 4096)
            guard let expected = UpdateCheck.parseChecksum(String(decoding: checksumData, as: UTF8.self), fileName: release.zipName)
            else {
                throw Failure("The release's checksum file could not be read.")
            }
            let zip = try await fetch(release.zipURL, limit: release.zipSize)
            guard zip.count == release.zipSize else {
                throw Failure("The download is incomplete (\(zip.count) of \(release.zipSize) bytes).")
            }
            let actual = SHA256.hash(data: zip).map { String(format: "%02x", $0) }.joined()
            guard actual == expected else {
                throw Failure("The download doesn't match the checksum published with the release, so it was not installed.")
            }
            return zip
        }

        private static func fetch(_ url: URL, limit: Int) async throws -> Data {
            guard UpdateCheck.isTrustedDownloadHost(url) else {
                throw Failure("The download address is not on GitHub.")
            }
            var request = URLRequest(url: url)
            request.setValue("JiraMCP/\(JiraMCPVersion.current)", forHTTPHeaderField: "User-Agent")
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await DownloadSession.shared.session.data(for: request)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw Failure("The download failed: \(error.localizedDescription)")
            }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                throw Failure("The download failed (HTTP \(status)).")
            }
            guard let finalURL = http.url, UpdateCheck.isTrustedDownloadHost(finalURL) else {
                throw Failure("The download came from an unexpected address.")
            }
            guard data.count <= limit else {
                throw Failure("The download is larger than the release says it should be.")
            }
            return data
        }

        // MARK: - Install

        /// Unpacks `zip`, checks the app inside, and puts it where the running
        /// app is. Returns the installed app's location.
        static func install(_ release: UpdateRelease, zip: Data) throws -> URL {
            let destination = try installLocation()
            let fm = FileManager.default

            // A scratch folder on the same disk as the app, so the final step
            // is a rename rather than a copy.
            let staging: URL
            do {
                staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
            } catch {
                throw Failure("Couldn't create a temporary folder for the update: \(error.localizedDescription)")
            }
            var keepStaging = false
            defer { if !keepStaging { try? fm.removeItem(at: staging) } }

            let zipURL = staging.appendingPathComponent(release.zipName)
            let unpacked = staging.appendingPathComponent("unpacked", isDirectory: true)
            do {
                try zip.write(to: zipURL, options: .atomic)
                try fm.createDirectory(at: unpacked, withIntermediateDirectories: false)
            } catch {
                throw Failure("Couldn't save the update: \(error.localizedDescription)")
            }
            try run("/usr/bin/ditto", ["-x", "-k", zipURL.path, unpacked.path], failure: "The update could not be unpacked.")

            let newApp = unpacked.appendingPathComponent("\(AppPaths.appName).app", isDirectory: true)
            try verify(newApp, is: release)

            // Swap: move this app aside, move the new one in, and put the old
            // one back if that fails.
            let previous = staging.appendingPathComponent("previous.app", isDirectory: true)
            do {
                try fm.moveItem(at: destination, to: previous)
            } catch {
                throw Failure("Couldn't replace the app: \(error.localizedDescription)")
            }
            do {
                try fm.moveItem(at: newApp, to: destination)
            } catch {
                do {
                    try fm.moveItem(at: previous, to: destination)
                } catch {
                    // Leave the old app where it is rather than deleting it.
                    keepStaging = true
                    throw Failure("The update failed part-way. The previous app is at \(previous.path); move it back to \(destination.path).")
                }
                throw Failure("Couldn't put the new app in place: \(error.localizedDescription)")
            }
            return destination
        }

        /// Checks that `app` is the announced release of Jira MCP and that its
        /// signature is acceptable.
        static func verify(_ app: URL, is release: UpdateRelease) throws {
            let fm = FileManager.default
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: app.path, isDirectory: &isDirectory), isDirectory.boolValue,
                (try? app.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true
            else {
                throw Failure("The update doesn't contain the Jira MCP app.")
            }
            let plistURL = app.appendingPathComponent("Contents/Info.plist")
            guard let info = NSDictionary(contentsOf: plistURL) as? [String: Any],
                info["CFBundleIdentifier"] as? String == AppPaths.bundleIdentifier,
                info["CFBundleExecutable"] as? String == AppPaths.appName
            else {
                throw Failure("The update doesn't contain the Jira MCP app.")
            }
            guard let versionText = info["CFBundleShortVersionString"] as? String, let version = SemanticVersion(versionText),
                version == release.version
            else {
                throw Failure("The update isn't the version it claims to be.")
            }
            guard UpdateCheck.isNewer(version, than: JiraMCPVersion.current) else {
                throw Failure("The update isn't newer than this version.")
            }

            let newSignature = try signature(of: app)
            guard newSignature.valid else {
                throw Failure("The update's code signature is missing or broken, so it was not installed.")
            }
            // If this app is signed by a developer team, the update must be too.
            if let current = try? signature(of: Bundle.main.bundleURL), current.valid, let team = current.teamID {
                guard newSignature.teamID == team else {
                    throw Failure("The update isn't signed by the same developer as this app, so it was not installed.")
                }
            }
        }

        struct Signature {
            let valid: Bool
            let teamID: String?
        }

        static func signature(of app: URL) throws -> Signature {
            var code: SecStaticCode?
            guard SecStaticCodeCreateWithPath(app as CFURL, SecCSFlags(), &code) == errSecSuccess, let code else {
                throw Failure("The app's code signature could not be read.")
            }
            let checks = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
            let valid = SecStaticCodeCheckValidity(code, checks, nil) == errSecSuccess
            var information: CFDictionary?
            var teamID: String?
            if SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
                let dictionary = information as? [String: Any]
            {
                teamID = dictionary[kSecCodeInfoTeamIdentifier as String] as? String
            }
            return Signature(valid: valid, teamID: teamID?.isEmpty == false ? teamID : nil)
        }

        private static func run(_ tool: String, _ arguments: [String], failure: String) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                throw Failure(failure)
            }
            process.waitUntilExit()
            guard process.terminationReason == .exit, process.terminationStatus == 0 else { throw Failure(failure) }
        }
    }

    /// The session used for update downloads: nothing kept on disk, and
    /// redirects are only followed to GitHub's hosts over HTTPS.
    private final class DownloadSession: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        static let shared = DownloadSession()

        private(set) var session: URLSession!

        override private init() {
            super.init()
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 300
            config.httpShouldSetCookies = false
            config.httpCookieAcceptPolicy = .never
            config.urlCache = nil
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            if let url = request.url, UpdateCheck.isTrustedDownloadHost(url) {
                completionHandler(request)
            } else {
                completionHandler(nil)
            }
        }
    }
#endif
