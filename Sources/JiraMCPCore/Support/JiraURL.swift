import Foundation

/// Helpers that turn whatever the user pasted into a usable Jira base URL.
public enum JiraURL {
    public enum ValidationError: Error, LocalizedError, Equatable {
        case empty
        case invalid(String)
        case unsupportedScheme(String)

        public var errorDescription: String? {
            switch self {
            case .empty:
                return "Enter your Jira address, e.g. https://your-company.atlassian.net"
            case .invalid(let s):
                return "“\(s)” doesn't look like a web address. It should look like https://your-company.atlassian.net"
            case .unsupportedScheme(let s):
                return "Only http:// and https:// addresses are supported (got “\(s)”)."
            }
        }
    }

    /// Path fragments that belong to Jira's web UI rather than the site root.
    /// Anything from one of these onwards is removed, so users can paste the
    /// URL of whatever Jira page they happen to have open.
    private static let uiPathMarkers = [
        "/browse/", "/secure/", "/projects/", "/issues/", "/plugins/servlet/",
        "/rest/", "/login.jsp", "/dashboard", "/servicedesk/", "/wiki/",
    ]

    /// Normalises user input into a base URL with no trailing slash.
    ///
    /// - Adds `https://` if no scheme was given.
    /// - Strips query strings, fragments and Jira UI paths
    ///   (e.g. `https://acme.atlassian.net/browse/ABC-1` → `https://acme.atlassian.net`).
    /// - Keeps a context path for self-hosted instances (`https://example.com/jira`).
    public static func normalize(_ input: String) throws -> URL {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ValidationError.empty }
        if !text.contains("://") { text = "https://" + text }

        guard var components = URLComponents(string: text),
            let scheme = components.scheme?.lowercased(),
            let host = components.host, !host.isEmpty, !host.contains(" ")
        else { throw ValidationError.invalid(input) }

        guard scheme == "https" || scheme == "http" else {
            throw ValidationError.unsupportedScheme(scheme)
        }

        components.scheme = scheme
        components.host = host.lowercased()
        components.query = nil
        components.fragment = nil
        components.user = nil
        components.password = nil

        var path = components.path
        // Find the earliest UI marker and cut the path there. The search runs
        // case-insensitively on the original string, so the resulting index is
        // always valid for `path` (lowercasing can change a string's length).
        var cut: String.Index?
        for marker in uiPathMarkers {
            if let range = path.range(of: marker, options: .caseInsensitive) {
                if let current = cut, current <= range.lowerBound { continue }
                cut = range.lowerBound
            }
        }
        if let cut { path = String(path[..<cut]) }
        while path.hasSuffix("/") { path.removeLast() }
        // Cloud sites never have a context path.
        if isCloudHost(host) { path = "" }
        components.path = path

        guard let url = components.url else { throw ValidationError.invalid(input) }
        return url
    }

    /// `true` for Atlassian-hosted Jira Cloud sites.
    public static func isCloudHost(_ host: String) -> Bool {
        let h = host.lowercased()
        return h.hasSuffix(".atlassian.net") || h.hasSuffix(".jira.com") || h.hasSuffix(".jira-dev.com")
    }

    /// Best guess at the deployment type from the address.
    public static func guessDeployment(for url: URL) -> Deployment {
        isCloudHost(url.host ?? "") ? .cloud : .dataCenter
    }

    /// Page where the user can create a token for this site.
    public static func tokenCreationPage(for url: URL?, deployment: Deployment) -> URL {
        switch deployment {
        case .cloud:
            return URL(string: "https://id.atlassian.com/manage-profile/security/api-tokens")!
        case .dataCenter:
            guard let url else {
                return URL(string: "https://confluence.atlassian.com/enterprise/using-personal-access-tokens-1026032365.html")!
            }
            return URL(string: url.absoluteString
                + "/secure/ViewProfile.jspa?selectedTab=com.atlassian.pats.pats-plugin:jira-user-personal-access-tokens")!
        }
    }
}
