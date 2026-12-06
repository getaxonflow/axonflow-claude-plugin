#!/usr/bin/env bash
set -euo pipefail

TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
PLUGIN_DIR="${AXONFLOW_TEST_PLUGIN_ROOT:-$(cd "$TEST_DIR/.." && pwd)}"
TEST_HOME=$(mktemp -d)
trap 'rm -rf "$TEST_HOME"' EXIT
export HOME="$TEST_HOME" AXONFLOW_TELEMETRY=off
export AXONFLOW_CONFIG_DIR="$TEST_HOME/.config/axonflow"
unset AXONFLOW_ENDPOINT AXONFLOW_AUTH AXONFLOW_MCP_AUTHORIZATION

# A fresh hook may tell the user where to start, but cannot create a tenant.
AXONFLOW_MODE=community-saas bash -c '. "$1"; test -z "${AXONFLOW_AUTH:-}"' _ "$PLUGIN_DIR/scripts/community-saas-bootstrap.sh"
test ! -e "$HOME/.config/axonflow/try-registration.json"
printf '%s\n' '{"tool_name":"Bash","tool_input":{"command":"echo hi"}}' | bash "$PLUGIN_DIR/scripts/pre-tool-check.sh" >"$TEST_HOME/cold.out" 2>"$TEST_HOME/cold.err"
# A cold (unlinked) install runs degraded: no deny, and the warning names the
# Portal and the exact link command (operator ruling 2026-12-06).
jq -e '(.hookSpecificOutput.permissionDecision // "") != "deny" and (.systemMessage | contains("https://portal.try.getaxonflow.com/hosted/start") and contains("hosted-link.mjs"))' "$TEST_HOME/cold.out" >/dev/null
mkdir -p "$PLUGIN_DIR/tests/.run"
NODEPS=$(mktemp -d "$PLUGIN_DIR/tests/.run/nodeps.XXXXXX")
: > "$NODEPS/.path-only"   # the hooks then see only this empty directory (scripts/lib/hook-env.sh)
env PATH="$NODEPS" HOME="$TEST_HOME" /bin/bash "$PLUGIN_DIR/scripts/pre-tool-check.sh" </dev/null >"$TEST_HOME/no-deps.out" 2>"$TEST_HOME/no-deps.err"
jq -e '.hookSpecificOutput.permissionDecision == "deny" and (.hookSpecificOutput.permissionDecisionReason | contains("install jq and curl"))' "$TEST_HOME/no-deps.out" >/dev/null
rm -rf -- "$NODEPS"

export AXONFLOW_LINK_HARNESS=1
export AXONFLOW_LINK_FETCH_LOG="$TEST_HOME/fetch.log"
NODE_OPTIONS="--import=$TEST_DIR/hosted-link-fetch.mjs" node "$PLUGIN_DIR/scripts/hosted-link.mjs" >"$TEST_HOME/link.out"
file="$HOME/.config/axonflow/hosted-claude-code.json"
file_mode=$(stat -c %a "$file" 2>/dev/null) || file_mode=""
case "$file_mode" in ''|*[!0-9]*) file_mode=$(stat -f %Lp "$file" 2>/dev/null) || file_mode="" ;; esac
test "$file_mode" = 600
jq -e '.tenant_id == "cs_12345678-1234-1234-1234-123456789abc" and .link_method == "portal-device" and .endpoint == "https://try.getaxonflow.com" and (.secret | test("^[0-9a-f]{64}$"))' "$file" >/dev/null
test "$(cat "$AXONFLOW_LINK_FETCH_LOG")" = "$(printf 'start\npoll')"
secret=$(jq -r .secret "$file")
if grep -qF "$secret" "$TEST_HOME/link.out"; then
  echo 'FAIL: link command printed the reusable secret' >&2
  exit 1
fi
test "$(shasum -a 256 "$file" | cut -d' ' -f1)" = "$(NODE_OPTIONS="--import=$TEST_DIR/hosted-link-fetch.mjs" node "$PLUGIN_DIR/scripts/hosted-link.mjs" >/dev/null 2>&1 || true; shasum -a 256 "$file" | cut -d' ' -f1)"
test "$(cat "$AXONFLOW_LINK_FETCH_LOG")" = "$(printf 'start\npoll')"

# Cached credentials and explicit user config remain intact.
AXONFLOW_MODE=community-saas bash -c '. "$1"; test -n "${AXONFLOW_AUTH:-}"' _ "$PLUGIN_DIR/scripts/community-saas-bootstrap.sh"
AXONFLOW_MODE=self-hosted AXONFLOW_AUTH=existing bash -c '. "$1"; test "$AXONFLOW_AUTH" = existing' _ "$PLUGIN_DIR/scripts/community-saas-bootstrap.sh"
bash -c 'source "$1"; test "$AXONFLOW_ENDPOINT" = https://try.getaxonflow.com; test "$AXONFLOW_MCP_AUTHORIZATION" = "Basic $AXONFLOW_AUTH"' _ "$PLUGIN_DIR/scripts/hosted-env.sh"
AXONFLOW_AUTH=existing bash -c 'source "$1" >/dev/null 2>&1 && exit 1; test "$AXONFLOW_AUTH" = existing' _ "$PLUGIN_DIR/scripts/hosted-env.sh"
AXONFLOW_MCP_AUTHORIZATION=existing bash -c 'source "$1" >/dev/null 2>&1 && exit 1; test "$AXONFLOW_MCP_AUTHORIZATION" = existing' _ "$PLUGIN_DIR/scripts/hosted-env.sh"

# A plugin link takes precedence only for this plugin. The old shared file
# stays usable when no plugin-specific link exists.
# The MCP side reads the linked credential itself for the default Hosted
# origin (no hosted-env.sh step), and never for another endpoint.
linked_basic="Basic $(printf '%s:%s' "$(jq -r .tenant_id "$file")" "$(jq -r .secret "$file")" | base64 | tr -d '\n')"
headers=$(bash "$PLUGIN_DIR/scripts/mcp-auth-headers.sh" 2>/dev/null)
test "$(printf '%s' "$headers" | jq -r '.Authorization // empty')" = "$linked_basic"
inline=$(sh -c "$(jq -r '.mcpServers.axonflow.headersHelper' "$PLUGIN_DIR/.mcp.json")")
test "$(printf '%s' "$inline" | jq -r '.Authorization // empty')" = "$linked_basic"
headers=$(AXONFLOW_ENDPOINT=https://try-staging.getaxonflow.com bash "$PLUGIN_DIR/scripts/mcp-auth-headers.sh" 2>/dev/null)
printf '%s' "$headers" | jq -e 'has("Authorization") | not' >/dev/null
inline=$(AXONFLOW_ENDPOINT=https://try-staging.getaxonflow.com sh -c "$(jq -r '.mcpServers.axonflow.headersHelper' "$PLUGIN_DIR/.mcp.json")")
printf '%s' "$inline" | jq -e 'has("Authorization") | not' >/dev/null
inline=$(AXONFLOW_ENDPOINT=http://localhost:8080 sh -c "$(jq -r '.mcpServers.axonflow.headersHelper' "$PLUGIN_DIR/.mcp.json")")
printf '%s' "$inline" | jq -e 'has("Authorization") | not' >/dev/null
test "$(jq -r '.mcpServers.axonflow.url' "$PLUGIN_DIR/.mcp.json")" = '${AXONFLOW_ENDPOINT:-https://try.getaxonflow.com}/api/v1/mcp-server'
grep -qF 'restart Claude Code to connect its AxonFlow MCP tools' "$TEST_HOME/link.out"
# The link marks the install (scripts/lib/degraded-mode.sh install-linked).
test -f "$HOME/.config/axonflow/install-linked"
test -f "$HOME/.cache/axonflow/install-linked"
if grep -qF 'hosted-env.sh' "$TEST_HOME/link.out"; then
  echo 'FAIL: a default-endpoint link still asks for a manual hosted-env.sh step' >&2
  exit 1
fi

# Neither MCP helper may send a saved Hosted credential anywhere but the exact
# Hosted origin, or send one that is not a live, protected Portal device link
# for it (master R3 F2/F3/F4 on #137). Every case must end with NO
# Authorization header, from the inline helper AND the reference script.
inline_hh=$(jq -r '.mcpServers.axonflow.headersHelper' "$PLUGIN_DIR/.mcp.json")
no_auth() { # <label> <config dir> [env...]
  local label="$1" cfgdir="$2" out_i out_r; shift 2
  out_i=$(env -u AXONFLOW_AUTH -u AXONFLOW_ENDPOINT AXONFLOW_CONFIG_DIR="$cfgdir" "$@" sh -c "cd / && $inline_hh")
  out_r=$(env -u AXONFLOW_AUTH -u AXONFLOW_ENDPOINT -u AXONFLOW_MODE AXONFLOW_CONFIG_DIR="$cfgdir" "$@" bash "$PLUGIN_DIR/scripts/mcp-auth-headers.sh" 2>/dev/null)
  if ! printf '%s' "$out_i" | jq -e 'has("Authorization") | not' >/dev/null; then
    echo "FAIL: inline headersHelper sent a credential: $label" >&2; exit 1
  fi
  if ! printf '%s' "$out_r" | jq -e 'has("Authorization") | not' >/dev/null; then
    echo "FAIL: mcp-auth-headers.sh sent a credential: $label" >&2; exit 1
  fi
}
good_link() { # <path> [jq filter]
  jq "${2:-.}" "$file" > "$1" && chmod 600 "$1"
}
# Lookalike and non-HTTPS endpoints, with a valid link AND a legacy
# registration on disk (the legacy secret used to match by substring).
L="$TEST_HOME/cfg-lookalike"; mkdir -p "$L"; chmod 700 "$L"
good_link "$L/hosted-claude-code.json"
printf '%s' '{"tenant_id":"cs_legacy","secret":"legacy-secret","expires_at":"2099-01-01T00:00:00Z"}' > "$L/try-registration.json"; chmod 600 "$L/try-registration.json"
for ep in https://try.getaxonflow.com.evil.com https://try.getaxonflow.com@evil.com http://try.getaxonflow.com 'https://evil.test/?x=try.getaxonflow.com' https://evil.test/try.getaxonflow.com; do
  no_auth "endpoint $ep" "$L" AXONFLOW_ENDPOINT="$ep"
done
# A linked file that is not a live, protected Portal link for the Hosted
# origin, on the default endpoint (no legacy file, so nothing else applies).
V="$TEST_HOME/cfg-variants"
for variant in mode644 expired other_endpoint other_method no_method no_endpoint; do
  rm -rf "$V"; mkdir -p "$V"; chmod 700 "$V"
  case "$variant" in
    mode644) good_link "$V/hosted-claude-code.json"; chmod 644 "$V/hosted-claude-code.json" ;;
    expired) good_link "$V/hosted-claude-code.json" '.expires_at = "2001-01-01T00:00:00Z"' ;;
    other_endpoint) good_link "$V/hosted-claude-code.json" '.endpoint = "https://evil.test"' ;;
    other_method) good_link "$V/hosted-claude-code.json" '.link_method = "manual"' ;;
    no_method) good_link "$V/hosted-claude-code.json" 'del(.link_method)' ;;
    no_endpoint) good_link "$V/hosted-claude-code.json" 'del(.endpoint)' ;;
  esac
  no_auth "linked file $variant" "$V"
done
# The positive control for the same harness: the untouched link is sent.
rm -rf "$V"; mkdir -p "$V"; chmod 700 "$V"; good_link "$V/hosted-claude-code.json"
if ( no_auth "control" "$V" ) 2>/dev/null; then
  echo 'FAIL: the negative-matrix harness cannot see a credential (positive control)' >&2
  exit 1
fi
legacy="$HOME/.config/axonflow/try-registration.json"
printf '%s' '{"tenant_id":"cs_legacy","secret":"legacy-secret","expires_at":"2099-01-01T00:00:00Z"}' > "$legacy"
chmod 0600 "$legacy"
linked_auth=$(printf '%s:%s' "$(jq -r .tenant_id "$file")" "$(jq -r .secret "$file")" | base64 | tr -d '\n')
AXONFLOW_MODE=community-saas EXPECTED_AUTH="$linked_auth" bash -c '. "$1"; test "$AXONFLOW_AUTH" = "$EXPECTED_AUTH"' _ "$PLUGIN_DIR/scripts/community-saas-bootstrap.sh"
mv "$file" "$file.saved"
legacy_auth=$(printf '%s' 'cs_legacy:legacy-secret' | base64 | tr -d '\n')
AXONFLOW_MODE=community-saas EXPECTED_AUTH="$legacy_auth" bash -c '. "$1"; test "$AXONFLOW_AUTH" = "$EXPECTED_AUTH"' _ "$PLUGIN_DIR/scripts/community-saas-bootstrap.sh"
mv "$file.saved" "$file"
chmod 0644 "$file"
AXONFLOW_MODE=community-saas bash -c '. "$1"; test -z "${AXONFLOW_AUTH:-}"' _ "$PLUGIN_DIR/scripts/community-saas-bootstrap.sh" 2>"$TEST_HOME/unsafe.err"
grep -qF 'unsafe permissions' "$TEST_HOME/unsafe.err"
chmod 0600 "$file"

echo 'PASS: Hosted device link, protected persistence, precedence, and cold setup'
