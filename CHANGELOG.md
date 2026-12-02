# Changelog

## 1.0.1

- Fix building with only Apple's Command Line Tools (no Xcode) on the newest macOS SDKs, where `./install.sh` failed with "external macro implementation type 'SwiftUIMacros.StateMacro' could not be found".
- CI now also builds with Command Line Tools only on the newest macOS.

## 1.0.0

First release.

- Local MCP server for Jira Cloud and Jira Server/Data Center.
- macOS menu bar app for settings, with the token stored in the Keychain.
- Read-only by default. Read & write and deleting are separate opt-ins, enforced on every request.
- 25 curated tools, plus a policy-checked raw REST API tool.
- One-click Claude Desktop setup and a copyable Claude Code command.
- `doctor` and `setup` commands for troubleshooting and headless use.
