#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
hook_shell=${AXONFLOW_TEST_BASH:-bash}
tmp=$(mktemp -d -t axonflow-hosted-url.XXXXXX)
# The hooks keep only PATH entries under the plugin's tests/.run/
# (scripts/lib/hook-env.sh): the curl stub lives there, linked as $tmp/bin.
mkdir -p "$root/tests/.run"
stub=$(mktemp -d "$root/tests/.run/hosted.XXXXXX")
trap 'rm -rf "$tmp" "$stub"' EXIT
mkdir -p "$tmp/config" "$tmp/cache"
ln -s "$stub" "$tmp/bin"
printf '#!/bin/sh\nexit 7\n' > "$tmp/bin/curl"
chmod +x "$tmp/bin/curl"
# Offline by construction. Every probe below names a real Hosted host
# (try.getaxonflow.com, try-staging.getaxonflow.com), so the hook's curl must
# never reach the network: the PATH shim above answers every call with a
# transport failure, the proxy variables below send any curl that escapes the
# shim to a closed local port, and the run refuses to start unless the shim
# is the curl the hook will resolve.
offline_env=(https_proxy=http://127.0.0.1:9 HTTPS_PROXY=http://127.0.0.1:9
  http_proxy=http://127.0.0.1:9 HTTP_PROXY=http://127.0.0.1:9
  ALL_PROXY=http://127.0.0.1:9 all_proxy=http://127.0.0.1:9 NO_PROXY= no_proxy=
  AXONFLOW_TELEMETRY=off DO_NOT_TRACK=1 AXONFLOW_PLUGIN_VERSION_CHECK=off)
if [ "$(PATH="$tmp/bin:$PATH" command -v curl)" != "$tmp/bin/curl" ]; then
  echo "FAIL: the curl shim does not resolve first; refusing to probe real Hosted hosts" >&2
  exit 1
fi
printf '%s\n' '{"tenant_id":"cs_12345678-1234-1234-1234-123456789abc","secret":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","expires_at":"2099-01-01T00:00:00Z","endpoint":"https://try.getaxonflow.com","link_method":"portal-device"}' > "$tmp/config/hosted-claude-code.json"
chmod 700 "$tmp/config"
chmod 600 "$tmp/config/hosted-claude-code.json"

probe() {
  local endpoint=$1 expected_decision=$2 expected_mode=$3 decision
  printf '%s\n' '{"tool_name":"Bash","tool_input":{"command":"echo synthetic"}}' |
    env -u AXONFLOW_AUTH -u AXONFLOW_USER_TOKEN -u AXONFLOW_MCP_AUTHORIZATION \
      "${offline_env[@]}" \
      AXONFLOW_ENDPOINT="$endpoint" AXONFLOW_CONFIG_DIR="$tmp/config" \
      XDG_CACHE_HOME="$tmp/cache" AXONFLOW_TELEMETRY=off \
      AXONFLOW_PLUGIN_VERSION_CHECK=off AXONFLOW_VERBOSE=1 PATH="$tmp/bin:$PATH" \
      "$hook_shell" "$root/scripts/pre-tool-check.sh" > "$tmp/stdout" 2> "$tmp/stderr"
  decision=$(jq -r '.hookSpecificOutput.permissionDecision // empty' "$tmp/stdout" 2>/dev/null || true)
  [ "$decision" = "$expected_decision" ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; exit 1; }
  if [ -n "$expected_mode" ]; then
    grep -q "mode=$expected_mode" "$tmp/stderr"
  else
    grep -q 'invalid Hosted endpoint URL' "$tmp/stdout"
  fi
}

probe 'https://try.getaxonflow.com/' deny community-saas
probe 'https://try.getaxonflow.com.' deny community-saas
probe 'https://try.getaxonflow.com:443/' deny community-saas
probe 'https://try-staging.getaxonflow.com/' deny community-saas
probe 'https://try.getaxonflow.com/unexpected' deny ''
probe 'http://try.getaxonflow.com' deny ''
probe 'https://user:pass@try.getaxonflow.com/' deny ''
probe 'https://try.getaxonflow.com.evil.test' '' self-hosted
printf '%s\n' 'PASS Hosted URL spellings deny transport failure; lookalike remains self-hosted'
