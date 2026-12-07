#!/usr/bin/env bash
# free-tier-cap-deny: runtime E2E for the Claude Code plugin hooks. Since the
# 2026-12-06 operator ruling the hooks DEGRADE over a limit instead of denying:
# the call runs with one warning, is logged locally, and the back-off keeps the
# next calls off the network. The directory keeps its name for CI references.
#
# Fires the plugin's REAL hook scripts (scripts/pre-tool-check.sh and
# scripts/post-tool-audit.sh) with Claude Code's hook JSON on stdin against a REAL
# local AxonFlow stack in Community SaaS mode. A freshly registered Free
# tenant is pushed past its per-minute limit by the hooks' own MCP calls: no
# mocks, no stubs, no recorded responses. See README.md.
#
# Usage: AXONFLOW_ENDPOINT=http://localhost:8080 bash runtime-e2e/free-tier-cap-deny/test.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PLUGIN_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PRE_HOOK="$PLUGIN_DIR/scripts/pre-tool-check.sh"
POST_HOOK="$PLUGIN_DIR/scripts/post-tool-audit.sh"

ENDPOINT="${AXONFLOW_ENDPOINT:-http://localhost:8080}"
MAX_CALLS="${AXONFLOW_E2E_CAP_MAX_CALLS:-60}"
EVIDENCE="${AXONFLOW_E2E_EVIDENCE_DIR:-$(mktemp -d -t free-tier-cap-deny.XXXXXX)}"

# The texts the hooks use over the limit (scripts/lib/degraded-mode.sh), and the
# upgrade prompt's own line on stderr.
LIMIT_WARNING="AxonFlow governance is OFF until"
POST_ALERT="could not check this tool output"
DEGRADED_LOG="$EVIDENCE/sandbox/home/.config/axonflow/degraded-audit.jsonl"
PROMPT_LINE="[AxonFlow] Upgrade to Hosted Starter: "

PASS=0
FAIL=0
pass() { echo "PASS: $*"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $*"; FAIL=$((FAIL + 1)); }

echo "=== Over a limit: degrade, not deny (Claude Code hooks) ==="
echo "Endpoint: $ENDPOINT"
echo "Evidence: $EVIDENCE"
mkdir -p "$EVIDENCE" || exit 1

for tool in curl jq; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "SKIP: $tool not on PATH"
    exit 0
  fi
done
if ! curl -sSf -o /dev/null --max-time 5 "$ENDPOINT/health"; then
  echo "SKIP: AxonFlow stack not reachable at $ENDPOINT"
  exit 0
fi

# A fresh Free tenant through the Community SaaS registration route, which
# exists only in community-saas mode. The secret is a credential: it stays in
# this shell and is never printed or written.
REG_LABEL="free-tier-cap-deny-claude-$(date +%s)-$RANDOM"
REG=$(curl -s -w '\n%{http_code}' -X POST "$ENDPOINT/api/v1/register" \
  -H 'Content-Type: application/json' \
  -d "{\"label\":\"$REG_LABEL\",\"email\":\"$REG_LABEL@axonflow-test.invalid\"}")
REG_CODE="${REG##*$'\n'}"
REG_JSON="${REG%$'\n'*}"
if [ "$REG_CODE" = "404" ]; then
  echo "SKIP: /api/v1/register answered 404, so this stack is not in community-saas mode"
  echo "      (docker compose -f docker-compose.yml -f docker-compose.community-saas.yml up -d)"
  exit 0
fi
TENANT_ID=$(printf '%s' "$REG_JSON" | jq -r '.tenant_id // empty' 2>/dev/null)
SECRET=$(printf '%s' "$REG_JSON" | jq -r '.secret // empty' 2>/dev/null)
if [ -z "$TENANT_ID" ] || [ -z "$SECRET" ]; then
  echo "FAIL: registration answered HTTP $REG_CODE without a tenant_id and secret"
  echo "  body: $(printf '%s' "$REG_JSON" | jq -c 'del(.secret?)' 2>/dev/null | cut -c1-300)"
  exit 1
fi
AUTH_B64=$(printf '%s:%s' "$TENANT_ID" "$SECRET" | base64 | tr -d '\n')
unset SECRET REG REG_JSON
pass "registered Free tenant $TENANT_ID (HTTP $REG_CODE; the secret is not printed)"

SANDBOX="$EVIDENCE/sandbox"
mkdir -p "$SANDBOX/home/.config/axonflow" || exit 1

# fire <hook> <tag> <cache dir> <hook JSON>: runs the hook the way Claude Code
# does, as a subprocess with the hook JSON on stdin, and keeps what it saw.
fire() {
  local hook="$1" tag="$2" cache="$3"
  printf '%s' "$4" > "$EVIDENCE/$tag.stdin.json"
  (
    cd "$PLUGIN_DIR" || exit 97
    env -u AXONFLOW_USER_TOKEN -u AXONFLOW_LICENSE_TOKEN -u AXONFLOW_PEP_AUDIENCE -u AXONFLOW_MODE \
      HOME="$SANDBOX/home" AXONFLOW_CONFIG_DIR="$SANDBOX/home/.config/axonflow" XDG_CACHE_HOME="$cache" \
      AXONFLOW_ENDPOINT="$ENDPOINT" AXONFLOW_AUTH="$AUTH_B64" \
      AXONFLOW_TELEMETRY=off AXONFLOW_PLUGIN_VERSION_CHECK=off AXONFLOW_IDENTITY_NOTICE=off \
      bash "$hook"
  ) < "$EVIDENCE/$tag.stdin.json" > "$EVIDENCE/$tag.stdout" 2> "$EVIDENCE/$tag.stderr"
  echo "$?" > "$EVIDENCE/$tag.rc"
}

pre_json() { jq -nc --arg c "$1" '{tool_name: "Bash", tool_input: {command: $c}, session_id: "free-tier-cap-deny"}'; }
post_json() { jq -nc --arg o "$1" '{tool_name: "Bash", tool_input: {command: "cat notes.txt"}, tool_response: {stdout: $o, exitCode: 0}, session_id: "free-tier-cap-deny"}'; }
# Claude Code blocks on a permissionDecision "deny" object on stdout (exit 0).
is_block() { [ "$(cat "$EVIDENCE/$1.rc")" = 0 ] && jq -e '.hookSpecificOutput.permissionDecision == "deny"' "$EVIDENCE/$1.stdout" >/dev/null 2>&1; }
block_reason() { jq -r '.hookSpecificOutput.permissionDecisionReason // empty' "$EVIDENCE/$1.stdout" 2>/dev/null; }
is_allow() { [ "$(cat "$EVIDENCE/$1.rc")" = 0 ] && ! is_block "$1"; }
post_alert() { jq -r '.hookSpecificOutput.additionalContext // empty' "$EVIDENCE/$1.stdout" 2>/dev/null; }
warning() { jq -r '.systemMessage // empty' "$EVIDENCE/$1.stdout" 2>/dev/null; }
is_degraded() { is_allow "$1" && grep -qF "$LIMIT_WARNING" <<<"$(warning "$1")"; }
log_lines() { if [ -f "$DEGRADED_LOG" ]; then wc -l < "$DEGRADED_LOG" | tr -d ' '; else echo 0; fi; }

# trip <cache dir> <tag prefix>: fires the pre hook with a harmless command
# until it answers degraded (allowed, with the limit warning). A deny fails the
# leg: over a limit nothing is denied. Sets ALLOWED and BLOCK_TAG (the first
# degraded call).
trip() {
  local cache="$1" prefix="$2" i tag
  ALLOWED=0
  BLOCK_TAG=""
  for i in $(seq 1 "$MAX_CALLS"); do
    tag=$(printf '%s-%02d' "$prefix" "$i")
    fire "$PRE_HOOK" "$tag" "$cache" "$(pre_json "echo free-tier-cap-deny $i")"
    if is_degraded "$tag"; then
      BLOCK_TAG="$tag"
      return 0
    fi
    if ! is_allow "$tag"; then
      echo "  $tag: exit $(cat "$EVIDENCE/$tag.rc"), not allowed: $(block_reason "$tag" | head -1)"
      return 1
    fi
    ALLOWED=$((ALLOWED + 1))
    sleep 1   # the pre hook backgrounds an audit call; let it land
  done
  return 1
}

# post_quiet <cache dir> <tag>: 0 when the post hook passed the output with no
# "do not use the output" alert.
post_quiet() {
  fire "$POST_HOOK" "$2" "$1" "$(post_json "total 0")"
  [ "$(cat "$EVIDENCE/$2.rc")" = 0 ] || return 1
  case "$(post_alert "$2")" in
    *"$POST_ALERT"*) return 1 ;;
  esac
  return 0
}

echo ""
echo "--- 1. the pre hook, under the limit and then over it ---"
CACHE1="$SANDBOX/cache-1"
if ! trip "$CACHE1" pre; then
  fail "no degraded answer within $MAX_CALLS pre-hook calls ($ALLOWED allowed)"
else
  if [ "$ALLOWED" -ge 1 ]; then
    pass "$ALLOWED pre-hook call(s) governed under the limit before the first degraded one"
  else
    fail "the first pre-hook call was already degraded: $(warning "$BLOCK_TAG" | head -1)"
  fi
  WARN=$(warning "$BLOCK_TAG")
  pass "$BLOCK_TAG ran degraded with the warning: $WARN"
  case "$WARN" in
    *Free-tier*) fail "the warning carries tier wording: $WARN" ;;
  esac
  if grep -qF "$PROMPT_LINE" "$EVIDENCE/$BLOCK_TAG.stderr"; then
    pass "the upgrade prompt printed: $(grep -B1 -F "$PROMPT_LINE" "$EVIDENCE/$BLOCK_TAG.stderr" | head -1)"
  else
    echo "  NOTE: no upgrade prompt ($PROMPT_LINE...) on stderr; it prints at most once a day"
  fi
  if [ "$(log_lines)" -ge 1 ] && tail -1 "$DEGRADED_LOG" | jq -e '.kind == "limit"' >/dev/null 2>&1; then
    pass "the degraded call is logged locally: $(tail -1 "$DEGRADED_LOG" | jq -c '{kind, detail, tool_name}')"
  else
    fail "no limit line in $DEGRADED_LOG"
  fi
  THROTTLE="$CACHE1/axonflow/throttle-until"
  if [ -f "$THROTTLE" ]; then
    DEADLINE=$(awk 'NR==1 {print $1}' "$THROTTLE")
    LIMIT_TYPE=$(awk 'NR==1 {print $2}' "$THROTTLE")
    NOW=$(date -u +%s)
    if [ "${DEADLINE:-0}" -gt "$NOW" ] && [ -n "$LIMIT_TYPE" ] && [ "$LIMIT_TYPE" != "auth_failure" ]; then
      pass "the back-off is stamped: limit_type=$LIMIT_TYPE, $((DEADLINE - NOW)) s ahead"
    else
      fail "the throttle stamp is not a Free-tier back-off: $(cat "$THROTTLE")"
    fi
  else
    fail "no throttle-until stamp in $CACHE1/axonflow"
  fi
fi

if [ -n "$BLOCK_TAG" ]; then
  echo ""
  echo "--- 2. the platform's answer over the limit (recorded, not asserted) ---"
  OBS_CODE=$(curl -s -o "$EVIDENCE/observed-answer.json" -w '%{http_code}' -X POST "$ENDPOINT/api/v1/mcp-server" \
    -H 'Content-Type: application/json' -H 'Accept: application/json' -H "Authorization: Basic $AUTH_B64" \
    -d '{"jsonrpc":"2.0","id":"observe","method":"tools/call","params":{"name":"check_policy","arguments":{"connector_type":"shell","statement":"echo observe","operation":"execute"}}}')
  echo "OBSERVED: HTTP $OBS_CODE, result.isError=$(jq -r '.result.isError // false' "$EVIDENCE/observed-answer.json" 2>/dev/null), limit_type=$(jq -r '((.result.content[0].text // "{}") | fromjson? | .limit_type) // .limit_type // empty' "$EVIDENCE/observed-answer.json" 2>/dev/null)"

  echo ""
  echo "--- 3. the post hook's own check over the limit ---"
  if post_quiet "$SANDBOX/cache-2" post-net; then
    pass "the post hook passed the output with no discard alert"
  else
    fail "the post hook alerted or failed over the limit: $(cat "$EVIDENCE/post-net.stdout")"
  fi

  echo ""
  echo "--- 4. while the back-off holds ---"
  BEFORE=$(log_lines)
  fire "$PRE_HOOK" pre-held "$CACHE1" "$(pre_json "echo free-tier-cap-deny held")"
  if is_allow pre-held && [ "$(log_lines)" -gt "$BEFORE" ]; then
    pass "the pre hook runs degraded and logs while the back-off holds (warning shown once per session)"
  else
    fail "the pre hook did not run degraded while the back-off holds (exit $(cat "$EVIDENCE/pre-held.rc")): $(cat "$EVIDENCE/pre-held.stdout")"
  fi
  if post_quiet "$CACHE1" post-held && [ ! -s "$EVIDENCE/post-held.stdout" ]; then
    pass "the post hook is silent while the back-off holds"
  else
    fail "the post hook answered while the back-off holds: $(cat "$EVIDENCE/post-held.stdout")"
  fi
fi

echo ""
echo "=== Over a limit: degrade, not deny (Claude Code hooks): $PASS passed, $FAIL failed ==="
echo "Evidence: $EVIDENCE"
if [ "$FAIL" -gt 0 ]; then
  exit 1
fi
exit 0
