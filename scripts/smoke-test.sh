#!/usr/bin/env bash
#
# End-to-end check of the real stdio server: sends initialize, tools/list and a
# tools/call, and verifies the responses. Runs without a Jira site (uses an
# isolated, empty config) so it works in CI.
#
# Usage: scripts/smoke-test.sh [path-to-JiraMCP-binary]
set -euo pipefail
cd "$(dirname "$0")/.."

BIN="${1:-$(swift build --show-bin-path)/JiraMCP}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

export JIRA_MCP_CONFIG_DIR="$TMP"   # empty settings: "not configured"
unset JIRA_URL || true

OUT="$( {
  echo '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"smoke","version":"1"}}}'
  echo '{"jsonrpc":"2.0","method":"notifications/initialized"}'
  echo '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
  echo '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"jira_whoami","arguments":{}}}'
  sleep 1
} | "$BIN" mcp 2>"$TMP/stderr.log" )"

fail() { echo "SMOKE TEST FAILED: $1"; echo "--- stdout"; echo "$OUT"; echo "--- stderr"; cat "$TMP/stderr.log"; exit 1; }

[[ "$(echo "$OUT" | wc -l | tr -d ' ')" == "3" ]] || fail "expected exactly 3 response lines on stdout"
echo "$OUT" | grep -q '"protocolVersion":"2025-06-18"' || fail "initialize response missing"
echo "$OUT" | grep -q '"name":"jira_search_issues"' || fail "tools/list missing search tool"
if echo "$OUT" | grep -q '"name":"jira_create_issue"'; then fail "write tools must be hidden by default (read-only)"; fi
echo "$OUT" | grep -q 'not been set up' || fail "unconfigured tool call should explain how to set up"

echo "Smoke test passed."
