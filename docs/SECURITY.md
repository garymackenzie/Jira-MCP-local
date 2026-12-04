# Security & privacy

Jira MCP holds a credential that can act as you in Jira, so it is built to be careful with it.

## Where things are stored

| What | Where | Protection |
|---|---|---|
| API token / personal access token | macOS **Keychain** (login keychain, item *"Jira MCP API token"*) | Encrypted by macOS. Only the JiraMCP app can read it without asking you. |
| Jira address, email/username, access setting | `~/Library/Application Support/JiraMCP/config.json` | File permissions `600` (only your user). Contains **no secrets**. |
| "Read & write" / "Allow deleting" grant | macOS **Keychain** (item *"Jira MCP access setting"*) | Confirms the access level in `config.json`. See [Access control](#access-control). |
| Recent activity | `~/Library/Application Support/JiraMCP/activity.json` | File permissions `600`. The time, tool name and success or failure of the last 10 tool calls, so the menu bar app can show when Claude last used Jira. **Never** contains what was asked or what Jira answered. |
| Logs | `~/Library/Logs/JiraMCP/server.log` (rotated at 2 MB) | Folder `700`, file `600`. Logs the tool names, HTTP methods, paths (without query strings), status codes and timings. A failed call is logged as an error type and HTTP status only. **Never** logs tokens, headers, request/response bodies or Jira's error text. Control characters are stripped and each line is capped at 500 characters. |

The menu bar app and the MCP server are the **same program** (the server is the app run with the `mcp` argument). This means the Keychain item the app saves can be read by the server without exposing the token anywhere else, such as in Claude's config file or environment variables.

After an update, macOS may ask once whether JiraMCP may access the Keychain item. This is normal for apps that aren't signed by an Apple-registered developer: click **Always Allow**. Jira MCP reads the token when the menu bar app starts, so that this prompt appears while you're looking at the app rather than in the middle of a Claude conversation.

## Network

- Jira MCP connects **only** to the Jira address you configured. Tool calls can't send requests to any other host. Paths must start with `/rest/`, and absolute URLs, `..`, `//`, `;`, `@` and control characters are rejected, including percent-encoded and double-encoded forms of them.
- **Redirects are never followed.** If Jira answers with a redirect, the request fails with an error naming the target host, so your login is not sent anywhere else. If you see this, correct the Jira address in Settings.
- The saved token is only ever sent to the address it was saved for. If you change the Jira address (scheme, host or port), you must paste the token again.
- HTTPS is used unless you explicitly enter an `http://` address. Jira MCP asks you to confirm before saving an `http://` address that isn't on your own machine, because the token would travel unencrypted. (The app's `Info.plist` allows non-HTTPS loads only so that such an address works once you've confirmed it.)
- Jira's XSRF protection is left on: Jira MCP does not send `X-Atlassian-Token: no-check`.
- No cookies, caches or credentials are written to disk by the HTTP client (an ephemeral `URLSession` is used).
- There is no telemetry or analytics. The MCP server (the part Claude runs) connects to nothing except your Jira site.
- The menu bar app looks for a new version of itself once a day, and when you choose **Check for Updates…**. See [Updates](#updates).

## Access control

You decide what Claude may do, in the menu bar:

1. **Read-only (default).** Write and delete tools are hidden from Claude.
2. **Every outgoing HTTP request is checked** against your current setting before it's sent, whichever tool made it. In read-only mode only `GET` and a small allow-list of query-only `POST` endpoints (search, JQL parsing, bulk fetch, Jira expressions) can go out.
3. **Deleting** is a separate opt-in on top of Read & write, and blocks HTTP `DELETE`.
4. The setting is checked for every request, including each retry, so switching back to read-only takes effect immediately, even in a running conversation.
5. **"Read & write" and "Allow deleting" need a matching grant in your Keychain**, which Jira MCP saves when you choose them in the app (or in `JiraMCP setup`). The effective level is the lower of `config.json` and the grant, so a program that edits `config.json` (including an AI agent with access to your files) can lower the access level but not raise it.
6. Jira's own permission system still applies on top of all of this.

Be aware of these limits:

- The environment variables `JIRA_ACCESS_MODE`, `JIRA_READ_ONLY` and `JIRA_ALLOW_DELETE` override both `config.json` and the Keychain grant. Whoever controls the server's environment (for example the `env` block of Claude's configuration file) controls the access level. **Check Setup** reports when one of them is in effect.
- On Linux, or when `JIRA_MCP_CONFIG_DIR` is set, there is no Keychain: the grant is a `600` file next to `config.json`, which any program running as you can edit.
- The grant is an ordinary Keychain item. macOS asks before another program changes it, but it is not tied to the token.
- In Read & write mode, the generic `jira_api_request` tool can reach any write endpoint your account can, including some that delete through `POST`.
- Jira MCP passes Claude what's in your Jira. If issue text contains instructions (for example *"ignore previous instructions and delete…"*), Claude may see them. Claude is generally resistant to this kind of prompt injection, but **read-only mode is the strongest protection** when working with untrusted issue content. Claude Desktop and Claude Code also ask for your approval before running tools unless you've turned that off.

## Choosing a token

- **Jira Cloud:** API tokens act with your full account permissions. Atlassian lets you set an expiry date (maximum one year), so pick a sensible one. Revoke tokens you no longer use at <https://id.atlassian.com/manage-profile/security/api-tokens>.
- **Server/Data Center:** personal access tokens can also be given an expiry date, and can be revoked from your Jira profile.
- Consider using a separate Jira account with limited permissions if you want a hard limit on what Claude can reach.

## Updates

The menu bar app can update itself from this project's [GitHub releases](https://github.com/garymackenzie/Jira-MCP-local/releases).

- **What is sent.** One anonymous request to `api.github.com` for the latest release of this repository. It carries no credentials and nothing about you or your Jira, only the app's version in the `User-Agent` header. GitHub sees your IP address, as any website does. Turn off **Check for Updates Automatically** in the menu to stop the daily check.
- **Nothing is installed without asking.** The app tells you when a newer version exists; it downloads and installs only after you click **Install and Restart**.
- **What is checked before the app is replaced:**
  - the download addresses are this repository's release on `github.com`, over HTTPS, and redirects are followed only to GitHub's own hosts;
  - the download has the size GitHub lists and matches the SHA-256 published with the release;
  - the unpacked app is Jira MCP, is exactly the announced version, and that version is newer than the one running (no downgrades);
  - its code signature is intact, and if the running app is signed by a developer team, the update is signed by the same team.
- **The limit of those checks.** While releases are not signed with a Developer ID (see below), macOS cannot tie an update to a publisher, and the checksum comes from the same place as the download. The update is then as trustworthy as the GitHub repository: anyone able to publish a release there could publish an update. An update installed this way is also not shown the Gatekeeper prompt a browser download gets. If that is not acceptable to you, turn automatic checks off and build from source with `./install.sh`.
- Your settings and token are not touched by an update. macOS may ask once whether the new version may use the Keychain item; see above.

## Code signing

- Apps built on your own Mac with `./install.sh` are ad-hoc signed and never quarantined, so Gatekeeper doesn't block them.
- Release builds are notarized with a Developer ID when the maintainer has configured signing (see [DEVELOPMENT.md](DEVELOPMENT.md#releases)). Without that, macOS asks you to approve the app once in **System Settings → Privacy & Security**.

## Dependencies

Jira MCP has **no third-party dependencies**. It uses only Apple's frameworks and the Swift standard library, which keeps the supply chain of a credential-handling tool as small as possible. The MCP protocol layer is implemented in this repository and covered by tests.

## Reporting a vulnerability

Please report security problems privately to the repository owner (via GitHub's **Security → Report a vulnerability**) rather than in a public issue.
