# Security & privacy

Jira MCP holds a credential that can act as you in Jira, so it is built to be careful with it.

## Where things are stored

| What | Where | Protection |
|---|---|---|
| API token / personal access token | macOS **Keychain** (login keychain, item *"Jira MCP API token"*) | Encrypted by macOS. Only the JiraMCP app can read it without asking you. |
| Jira address, email/username, access setting | `~/Library/Application Support/JiraMCP/config.json` | File permissions `600` (only your user). Contains **no secrets**. |
| Logs | `~/Library/Logs/JiraMCP/server.log` (rotated at 2 MB) | Permissions `600`. Logs the tool names, HTTP methods, paths, status codes and timings. **Never** logs tokens, headers or request/response bodies. |

The menu bar app and the MCP server are the **same program** (the server is the app run with the `mcp` argument). This means the Keychain item the app saves can be read by the server without exposing the token anywhere else, such as in Claude's config file or environment variables.

After an update, macOS may ask once whether JiraMCP may access the Keychain item. This is normal for apps that aren't signed by an Apple-registered developer: click **Always Allow**. Jira MCP reads the token when the menu bar app starts, so that this prompt appears while you're looking at the app rather than in the middle of a Claude conversation.

## Network

- Jira MCP connects **only** to the Jira address you configured. Tool calls can't send requests to any other host. Paths must start with `/rest/`, and absolute URLs, `..`, `//`, `@` and control characters are rejected.
- HTTPS is used unless you explicitly enter an `http://` address.
- No cookies, caches or credentials are written to disk by the HTTP client (an ephemeral `URLSession` is used).
- There is no telemetry, analytics or update checking. Nothing goes anywhere except your Jira site.

## Access control

You decide what Claude may do, in the menu bar:

1. **Read-only (default).** Write and delete tools are hidden from Claude.
2. **Every outgoing HTTP request is checked** against your current setting before it's sent, whichever tool made it. In read-only mode only `GET` and a small allow-list of query-only `POST` endpoints (search, JQL parsing, bulk fetch, Jira expressions) can go out.
3. **Deleting** is a separate opt-in on top of Read & write, and blocks HTTP `DELETE`.
4. The setting is read fresh for every request, so switching back to read-only takes effect immediately, even in a running conversation.
5. Jira's own permission system still applies on top of all of this.

Be aware of these limits:

- In Read & write mode, the generic `jira_api_request` tool can reach any write endpoint your account can, including some that delete through `POST`.
- Jira MCP passes Claude what's in your Jira. If issue text contains instructions (for example *"ignore previous instructions and delete…"*), Claude may see them. Claude is generally resistant to this kind of prompt injection, but **read-only mode is the strongest protection** when working with untrusted issue content. Claude Desktop and Claude Code also ask for your approval before running tools unless you've turned that off.

## Choosing a token

- **Jira Cloud:** API tokens act with your full account permissions. Atlassian lets you set an expiry date (maximum one year), so pick a sensible one. Revoke tokens you no longer use at <https://id.atlassian.com/manage-profile/security/api-tokens>.
- **Server/Data Center:** personal access tokens can also be given an expiry date, and can be revoked from your Jira profile.
- Consider using a separate Jira account with limited permissions if you want a hard limit on what Claude can reach.

## Code signing

- Apps built on your own Mac with `./install.sh` are ad-hoc signed and never quarantined, so Gatekeeper doesn't block them.
- Release builds are notarized with a Developer ID when the maintainer has configured signing (see [DEVELOPMENT.md](DEVELOPMENT.md#releases)). Without that, macOS asks you to approve the app once in **System Settings → Privacy & Security**.

## Dependencies

Jira MCP has **no third-party dependencies**. It uses only Apple's frameworks and the Swift standard library, which keeps the supply chain of a credential-handling tool as small as possible. The MCP protocol layer is implemented in this repository and covered by tests.

## Reporting a vulnerability

Please report security problems privately to the repository owner (via GitHub's **Security → Report a vulnerability**) rather than in a public issue.
