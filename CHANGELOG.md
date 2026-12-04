# Changelog

## Unreleased

- The menu bar icon pulses while Claude is using Jira (a tool call in the last two minutes), and the menu shows when the last request was, with a **Recent Requests** list of the last 10 tool calls (time, tool, and whether it failed).

## 1.2.0

- The menu bar app can update itself. It looks for a new release on GitHub once a day (and from **Check for Updates…** in the menu), asks before installing, verifies the download, replaces the app and restarts. **Check for Updates Automatically** in the menu turns the daily check off. The MCP server still connects only to your Jira site. Details in [docs/SECURITY.md](docs/SECURITY.md#updates).

## 1.1.0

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
- `jira_search_issues` returns requested standard fields such as `components`, `fixVersions` and `description`; they were silently dropped before.
- `jira_assign_issue` no longer unassigns when `assignee` is missing or empty; use "unassigned" to unassign.
- Markdown quotes containing headings, `---` or nested quotes no longer make Jira Cloud reject a comment or description.
- Markdown keeps nested lists, `~~strike~~`, `- [ ]` / `- [x]` task lists and ordered lists that start above 1, so editing a description no longer flattens them. A line starting with a year ("2024. …") is no longer treated as a list.
- `jira_add_worklog` accepts a plain date or a time without a zone for `started` (taken as UTC), and explains the accepted formats instead of failing with HTTP 400.
- `jira_api_request` rejects a `body` that looks like JSON but isn't, instead of sending it as text.
- Messages are handled strictly in the order they arrive, so cancelling a call right after starting it always works.
- Requests sent before `initialize` are refused, JSON-RPC batches are refused under protocol 2025-06-18 and later, and a call reusing the id of one still running is rejected.

Performance

- Settings are cached per version of `config.json`: an unchanged file costs one file-status check per request, with no read, decode or Keychain lookup. Changes still apply on the next request.
- JSON is parsed in one pass by a small built-in parser, replacing type-by-type probing.
- `jira_get_comments` makes one request instead of two for short discussions.
- One HTTP session is reused, and saving settings tests the connection once.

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
