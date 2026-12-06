#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
hook_shell=${AXONFLOW_TEST_BASH:-bash}
tmp=$(mktemp -d -t axonflow-hosted-decision.XXXXXX)
# The hooks keep only PATH entries under the plugin's tests/.run/
# (scripts/lib/hook-env.sh): the curl stub lives there, linked as $tmp/bin.
mkdir -p "$root/tests/.run"
stub=$(mktemp -d "$root/tests/.run/hosted.XXXXXX")
trap 'rm -rf "$tmp" "$stub"' EXIT
mkdir -p "$tmp/config" "$tmp/cache"
ln -s "$stub" "$tmp/bin"
printf '%s\n' '{"tenant_id":"cs_12345678-1234-1234-1234-123456789abc","secret":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","expires_at":"2099-01-01T00:00:00Z","endpoint":"https://try.getaxonflow.com","link_method":"portal-device"}' > "$tmp/config/hosted-claude-code.json"
chmod 700 "$tmp/config"
chmod 600 "$tmp/config/hosted-claude-code.json"
cat > "$tmp/bin/curl" <<'FAKE_CURL'
#!/bin/sh
headers=''; body=''
while [ "$#" -gt 0 ]; do
  case "$1" in
    -D) headers=$2; shift 2 ;;
    -o) body=$2; shift 2 ;;
    *) shift ;;
  esac
done
case "$AXONFLOW_FAKE_SCENARIO" in
  bare401) code=401; payload='' ;;
  bare402) code=402; payload='' ;;
  server500) code=500; payload='{"jsonrpc":"2.0","id":"hook-pre","error":{"code":-32603,"message":"server error"}}' ;;
  empty200) code=200; payload='' ;;
  malformed200) code=200; payload='not json' ;;
  parse200) code=200; payload='{"jsonrpc":"2.0","id":"hook-pre","error":{"code":-32700,"message":"parse error"}}' ;;
  internal200) code=200; payload='{"jsonrpc":"2.0","id":"hook-pre","error":{"code":-32603,"message":"internal error"}}' ;;
  allow200) code=200; payload='{"jsonrpc":"2.0","id":"hook-pre","result":{"content":[{"type":"text","text":"{\"allowed\":true}"}]}}' ;;
  *) exit 90 ;;
esac
printf 'HTTP/1.1 %s\r\n\r\n' "$code" > "$headers"
printf '%s' "$payload" > "$body"
printf '%s' "$code"
FAKE_CURL
chmod +x "$tmp/bin/curl"

probe() {
  local scenario=$1 endpoint=$2 expected=$3 decision
  printf '%s\n' '{"tool_name":"Bash","tool_input":{"command":"echo synthetic"}}' |
    env -u AXONFLOW_AUTH -u AXONFLOW_USER_TOKEN -u AXONFLOW_MCP_AUTHORIZATION \
      AXONFLOW_ENDPOINT="$endpoint" AXONFLOW_FAKE_SCENARIO="$scenario" \
      AXONFLOW_CONFIG_DIR="$tmp/config" XDG_CACHE_HOME="$tmp/cache/$scenario-$expected" \
      AXONFLOW_TELEMETRY=off AXONFLOW_PLUGIN_VERSION_CHECK=off PATH="$tmp/bin:$PATH" \
      "$hook_shell" "$root/scripts/pre-tool-check.sh" > "$tmp/stdout" 2> "$tmp/stderr"
  decision=$(jq -r '.hookSpecificOutput.permissionDecision // empty' "$tmp/stdout" 2>/dev/null || true)
  [ "$decision" = "$expected" ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; exit 1; }
}

for scenario in bare401 server500 empty200 malformed200 parse200 internal200; do
  probe "$scenario" 'https://try.getaxonflow.com' deny
done
probe allow200 'https://try.getaxonflow.com' ''
# A Hosted 402 (no active plan) runs degraded with the checkout warning
# (ruled 2026-12-07). A self-hosted 402 is unchanged.
probe bare402 'https://try.getaxonflow.com' ''
grep -q 'no active plan' "$tmp/stdout" || { cat "$tmp/stdout" >&2; exit 1; }
for scenario in server500 empty200 parse200 internal200; do
  probe "$scenario" 'https://try.getaxonflow.com.evil.test' ''
done
printf '%s\n' 'PASS Hosted no-decision/refusal matrix; Hosted 402 degrades; self-hosted fallback retained'
