# Changelog

## Unreleased

**After updating:** if you had chosen "Read & write" (or "Allow deleting"), Jira MCP goes back to Read-only until you choose it again from the menu bar icon or run `JiraMCP setup`. This is the new Keychain grant described below.

Security

- "Read & write" and "Allow deleting" now need a matching grant in the Keychain, so editing `config.json` can only lower the access level, never raise it. Check Setup reports a mismatch, and reports when a `JIRA_*` environment variable overrides the access setting.
- Paths passed to `jira_api_request` are checked after percent-decoding; `;`, double encoding and encoded `.`, `/`, `\` are rejected.
- Redirects are no longer followed. A Jira address that relied on one (for example `http://` redirecting to `https://`) now fails with an error naming the target; correct the address in Settings.
- `X-Atlassian-Token: no-check` is no longer sent, so Jira's XSRF protection stays on.
- The saved token is never sent to a different address: changing the Jira address requires pasting the token again.
- Saving a non-local `http://` address asks for confirmation.
- The access setting is re-checked before each retry, and a cancelled request is never sent or retried.
- Logs no longer contain Jira's error text, user input or query strings; lines are stripped of control characters; the log folder is `700`.
- Settings, token and Claude Desktop config files are written with their final permissions from the start; the Claude Desktop config keeps its existing permissions.
- Releases publish a SHA-256 checksum, say whether the build is notarized, and must be tagged on `main`. CI actions and images are pinned.

Fixes

- `JiraMCP setup` no longer cuts off tokens longer than 128 characters on macOS.
- Assigning by a partial name no longer picks the only search result; it lists similar users and asks for the exact name, email or id.
- Cancelled requests get no response, as the MCP specification requires.
- Logging can no longer crash the server when stderr is closed or the disk is full.

## 1.0.1

- Fix building with only Apple's Command Line Tools (no Xcode) on the newest macOS SDKs, where `./install.sh` failed with "external macro implementation type 'SwiftUIMacros.StateMacro' could not be found".
- CI now also builds with Command Line Tools only on the newest macOS.
- `CODESIGN_IDENTITY` can name a free self-signed certificate, so locally built apps keep the same identity and macOS stops asking for Keychain access after each rebuild.
- README: how to open the downloaded app from Terminal, and the right-click shortcut on older macOS.
- Releases run in a protected `release` GitHub environment.

## 1.0.0

First release.

- Local MCP server for Jira Cloud and Jira Server/Data Center.
- macOS menu bar app for settings, with the token stored in the Keychain.
- Read-only by default. Read & write and deleting are separate opt-ins, enforced on every request.
- 25 curated tools, plus a policy-checked raw REST API tool.
- One-click Claude Desktop setup and a copyable Claude Code command.
- `doctor` and `setup` commands for troubleshooting and headless use.
