#!/usr/bin/env bash
#
# One-step install from source:  ./install.sh
#
# Builds Jira MCP, installs it into /Applications (or ~/Applications), and
# opens it so you can enter your Jira details.
set -euo pipefail
cd "$(dirname "$0")"

bold() { printf '\033[1m%s\033[0m\n' "$*"; }

if [[ "$(uname)" != "Darwin" ]]; then
  echo "Jira MCP's app is for macOS. On other systems, run: swift build -c release && .build/release/JiraMCP setup"
  exit 1
fi

MACOS_MAJOR="$(sw_vers -productVersion | cut -d. -f1)"
if (( MACOS_MAJOR < 13 )); then
  echo "Jira MCP needs macOS 13 (Ventura) or later. You have $(sw_vers -productVersion)."
  exit 1
fi

if ! command -v swift >/dev/null 2>&1 || ! swift --version >/dev/null 2>&1; then
  bold "Apple's developer tools are needed to build Jira MCP."
  echo "A window will open asking to install the Command Line Tools. Click Install,"
  echo "wait for it to finish, then run ./install.sh again."
  xcode-select --install 2>/dev/null || true
  exit 1
fi

bold "Building Jira MCP (this takes a minute or two the first time)…"
scripts/build-app.sh

DEST_DIR="/Applications"
if [[ ! -w "$DEST_DIR" ]]; then
  DEST_DIR="$HOME/Applications"
  mkdir -p "$DEST_DIR"
fi
DEST="$DEST_DIR/JiraMCP.app"

# Quit the menu bar app if it's running (Claude's server processes are left alone).
osascript -e 'tell application id "local.jiramcp.JiraMCP" to quit' >/dev/null 2>&1 || true
sleep 1

bold "Installing to $DEST"
rm -rf "$DEST"
ditto dist/JiraMCP.app "$DEST"

echo
bold "Done! Opening Jira MCP…"
echo "Look for the ticket icon in your menu bar (top-right of the screen)."
echo "If you had already connected Claude Desktop, restart Claude to use the new version."
open "$DEST"
