# Advanced setup & development

## How it fits together

```
┌──────────────────┐   stdio (JSON-RPC)   ┌────────────────────────┐   HTTPS   ┌────────────┐
│ Claude Desktop / │ ───────────────────▶ │ JiraMCP mcp            │ ────────▶ │ Your Jira  │
│ Claude Code      │ ◀─────────────────── │ (MCP server)           │ ◀──────── │ site       │
└──────────────────┘                      └────────────────────────┘           └────────────┘
                                                 ▲ reads (on every call)
                                                 │
                     ┌───────────────────────────┴──────────────┐
                     │ config.json (settings) + Keychain (token) │
                     └───────────────────────────▲──────────────┘
                                                 │ writes
                                          ┌──────┴───────┐
                                          │ JiraMCP      │  menu bar app
                                          │ (no args)    │
                                          └──────────────┘
```

- There's a **single executable**. Run with no arguments, it's the menu bar app. Run with `mcp`, it's the MCP server Claude launches. Run with `doctor` or `setup`, it's a command-line tool.
- The server reads the settings file and Keychain **on every call**, so menu bar changes apply immediately. It also checks the settings every 2 seconds and sends `notifications/tools/list_changed` when the visible tool set changes.
- The server is stateless apart from a cached HTTP client, and exits when Claude closes its stdin.

### Source layout

| Path | Contents |
|---|---|
| `Sources/JiraMCPCore/MCP/` | MCP protocol (JSON-RPC 2.0, protocol version negotiation, tools, cancellation, list-changed) and the stdio transport |
| `Sources/JiraMCPCore/Jira/` | HTTP client with access-policy enforcement, retries and friendly errors; Cloud vs Server/DC differences; ADF ⇄ Markdown conversion; response formatting |
| `Sources/JiraMCPCore/Tools/` | Tool definitions (read, write, raw API) and registry |
| `Sources/JiraMCPCore/Support/` | Settings, Keychain, URL normalisation, access policy, Claude integration, diagnostics, logging |
| `Sources/JiraMCP/` | Executable: entry point and CLI, plus `App/` (SwiftUI menu bar app, macOS only) |
| `Tests/JiraMCPCoreTests/` | Unit tests, using a mock HTTP transport (no network needed) |
| `scripts/` | App bundling, icon, smoke test |

The core library is platform-neutral and builds and tests on Linux too (CI checks this). Only the menu bar UI and the Keychain are macOS-specific.

### Design decisions

- **Swift, no dependencies.** A native app installs and runs without Python or Node.js. With no dependencies, a credential-handling tool has a minimal supply chain. The MCP subset a tools-only server needs is small and fully tested here.
- **Curated tools plus a raw API tool.** The curated tools cover common work with compact, LLM-friendly output. `jira_api_request` covers everything else the token allows, under the same access policy.
- **Defence in depth for read-only.** Write tools are hidden, checked again when called, and every HTTP request is classified (`GET` = read, `DELETE` = delete, `POST` = write unless it's on a query-only allow-list) before it's sent.
- **Errors as tool results.** Jira errors are returned as `isError: true` results with plain-language guidance, so Claude can explain them or fix its call.

## Building

Requirements: macOS 13+, Swift 5.9+ (Xcode 15+ or the Command Line Tools).

```bash
make build      # swift build
make test       # unit tests
make smoke      # end-to-end test of the real stdio server
make app        # dist/JiraMCP.app + dist/JiraMCP-<version>.zip
make install    # build and install into /Applications, then open it
make doctor     # run the setup check with a debug build
```

To run the server by hand and talk to it:

```bash
swift build
echo '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"me","version":"1"}}}' \
  | .build/debug/JiraMCP mcp
```

The [MCP Inspector](https://github.com/modelcontextprotocol/inspector) is handy for interactive testing:

```bash
npx @modelcontextprotocol/inspector "$(swift build --show-bin-path)/JiraMCP" mcp
```

## Configuring without the app

### Terminal setup

```bash
/Applications/JiraMCP.app/Contents/MacOS/JiraMCP setup
```

This asks the same questions as the Settings window and stores the token in the Keychain.

### Environment variables (headless / CI / Linux)

When `JIRA_URL` is set, connection settings come from the environment instead of the saved settings:

| Variable | Meaning |
|---|---|
| `JIRA_URL` | Jira base URL |
| `JIRA_EMAIL` / `JIRA_USERNAME` | Email (Cloud) or username (Server/DC basic auth) |
| `JIRA_API_TOKEN` | API token (basic auth) |
| `JIRA_PERSONAL_TOKEN` | Server/DC personal access token (bearer auth) |
| `JIRA_DEPLOYMENT` | `cloud` or `datacenter` (guessed from the URL if absent) |
| `JIRA_ACCESS_MODE` | `read-only` (default) or `read-write` |
| `JIRA_ALLOW_DELETE` | `true` to allow deletes (also needs `read-write`) |
| `JIRA_MCP_CONFIG_DIR` | Use a different settings folder |
| `JIRA_MCP_DEBUG` | Any value: log every HTTP request (never headers or bodies) |

> Putting a token in an MCP client's config file stores it in plain text. On a Mac, prefer the app or `JiraMCP setup`, which use the Keychain.

On Linux, `JiraMCP setup` stores the token in `~/.config/jira-mcp/token` (mode 600).

### Claude Desktop config by hand

`~/Library/Application Support/Claude/claude_desktop_config.json`:

```json
{
  "mcpServers": {
    "jira": {
      "command": "/Applications/JiraMCP.app/Contents/MacOS/JiraMCP",
      "args": ["mcp"]
    }
  }
}
```

## Releases

1. Update `VERSION` and `Sources/JiraMCPCore/Support/Version.swift` (the build fails if they differ), and add an entry to `CHANGELOG.md`.
2. Merge that change to `main`. Because `VERSION` changed, the **Release** workflow starts by itself and creates the tag `v<VERSION>` on the merged commit. You don't push a tag.
   - To release the version already on `main` (for example after a failed run), open **Actions → Release → Run workflow** and choose `main`.
   - Pushing a tag by hand still works: `git tag v1.2.3 && git push origin v1.2.3`. The tagged commit must be on `main` and the tag must match `VERSION`.
   - If a release for that version already exists, the workflow does nothing. If the tag exists on a different commit, it fails; bump `VERSION` instead.
3. The **Release** workflow tests, builds a universal app and attaches `JiraMCP-<version>.zip` plus `JiraMCP-<version>.zip.sha256` to a GitHub release. The SHA-256 is also printed at the top of the release notes; users can check a download with `shasum -a 256 -c JiraMCP-<version>.zip.sha256` in the folder holding both files.

The app's own updater depends on this layout: the tag `v<version>`, the files `JiraMCP-<version>.zip` and `JiraMCP-<version>.zip.sha256` on the release, and the app named `JiraMCP.app` at the top of the zip. Changing any of them stops installed copies from updating (`Sources/JiraMCPCore/Support/Updates.swift`, `Sources/JiraMCP/App/AppUpdater.swift`).

If the signing secrets below aren't configured, the release still ships, but ad-hoc signed and not notarized: the job shows a "Release is not notarized" warning and the release notes start with a notice telling users how to open the app (pointing to the README's [Download the app](../README.md#option-a-download-the-app) steps). When the built app is Developer ID signed with a stapled notarization ticket, the notes say "Signed and notarized" instead. The workflow checks the built app, not just which secrets exist.

For local builds, `CODESIGN_IDENTITY` can also name a free self-signed code-signing certificate (see [Troubleshooting](TROUBLESHOOTING.md#macos-keeps-asking-for-keychain-access)); the app is then signed without a secure timestamp and isn't notarized.

To have release builds **signed and notarized** (so users don't see a Gatekeeper warning), add these secrets to a GitHub environment named `release` (recommended: allow only the `main` branch and `v*` tags to deploy to it, and add yourself as a required reviewer), or as repository secrets: `MACOS_CERTIFICATE_P12` (base64 Developer ID Application certificate), `MACOS_CERTIFICATE_PASSWORD`, `CODESIGN_IDENTITY`, and for notarization `APPLE_ID`, `APPLE_TEAM_ID`, `APPLE_APP_PASSWORD` (an app-specific password). The release job runs in the `release` environment, so with a required reviewer each release waits for your approval before it can use the signing certificate. The certificate is imported into a temporary keychain that only `codesign` may use, and that keychain is deleted at the end of the job, even if it fails.

Locally: `CODESIGN_IDENTITY="Developer ID Application: …" NOTARY_PROFILE=<notarytool profile> scripts/build-app.sh`.

## Protocol support

- MCP protocol versions `2025-11-25`, `2025-06-18`, `2025-03-26` and `2024-11-05` (negotiated).
- `initialize` (with server `instructions`), `ping`, `tools/list`, `tools/call`, `notifications/cancelled`, `notifications/tools/list_changed`; empty `resources/list` and `prompts/list` for clients that ask anyway.
- Tool annotations: `readOnlyHint`, `destructiveHint`, `idempotentHint`, `openWorldHint`, `title`.
- stdout carries only protocol messages. Logs go to stderr and the log file.
