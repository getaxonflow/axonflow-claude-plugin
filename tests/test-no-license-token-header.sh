#!/usr/bin/env bash
# The retired Plugin Pro licence token must never reach the wire.
#
# Plugin Pro is retired on the platform side: a request that still carries
# X-License-Token is served exactly as one without it, and the token grants
# nothing. The plugin therefore stops sending it. This test pins that for both
# MCP header resolvers:
#
#   - the inline `.mcp.json` headersHelper (what Claude Code actually runs at
#     MCP session start), and
#   - scripts/mcp-auth-headers.sh (the readable reference implementation).
#
# Each leg sets AXONFLOW_LICENSE_TOKEN to a well-formed token AND writes a
# well-formed, 0600 ~/.config/axonflow/license-token.json, which is the
# configuration that made the old resolvers emit the header. The legs also
# assert that the headers the plugin still sends (Authorization,
# X-Axonflow-Client) are unaffected, so a helper that simply printed nothing
# could not pass.
#
# Usage: ./tests/test-no-license-token-header.sh

set -uo pipefail
unset AXONFLOW_CONFIG_DIR AXONFLOW_USER_EMAIL AXONFLOW_USER_TOKEN AXONFLOW_PEP_AUDIENCE

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MCP_JSON="$ROOT/.mcp.json"
fail=0
pass() { echo "PASS: $1"; }
bad() { echo "FAIL: $1"; fail=1; }

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not on PATH"
  exit 0
fi

HH="$(jq -r '.mcpServers.axonflow.headersHelper // empty' "$MCP_JSON")"
[ -n "$HH" ] || { bad "headersHelper missing from .mcp.json"; exit 1; }

TOKEN="AXON-retired-plugin-pro-token-0123456789abcdefXYZW"
TMPHOME="$(mktemp -d)"
trap 'rm -rf "$TMPHOME"' EXIT
CFG="$TMPHOME/.config/axonflow"
mkdir -p "$CFG"
chmod 0700 "$CFG"
printf '{"token":"%s","saved_at":"2026-05-04T18:22:00Z"}' "$TOKEN" > "$CFG/license-token.json"
chmod 0600 "$CFG/license-token.json"
# A Community SaaS registration so the Hosted leg has a credential to emit.
printf '%s' '{"tenant_id":"cs_unit","secret":"sekret"}' > "$CFG/try-registration.json"
chmod 0600 "$CFG/try-registration.json"

# no_license_header <label> <json>
#   The output must be valid JSON, carry X-Axonflow-Client, and carry no
#   X-License-Token key under any capitalisation.
no_license_header() {
  local label="$1" out="$2"
  if ! printf '%s' "$out" | jq -e 'type == "object"' >/dev/null 2>&1; then
    bad "$label: helper did not emit a JSON object: $out"
    return
  fi
  if printf '%s' "$out" | jq -e 'keys | map(ascii_downcase) | index("x-license-token") | not' >/dev/null 2>&1; then
    pass "$label: no X-License-Token"
  else
    bad "$label: emitted X-License-Token: $out"
  fi
  if printf '%s' "$out" | grep -q "$TOKEN"; then
    bad "$label: the token value appears in the output: $out"
  fi
  if printf '%s' "$out" | jq -e '."X-Axonflow-Client" | startswith("claude-code-plugin/")' >/dev/null 2>&1; then
    pass "$label: X-Axonflow-Client still sent"
  else
    bad "$label: X-Axonflow-Client missing: $out"
  fi
}

has_auth() {
  local label="$1" out="$2" want="$3"
  if [ "$(printf '%s' "$out" | jq -r '.Authorization // empty' 2>/dev/null)" = "$want" ]; then
    pass "$label: Authorization unchanged"
  else
    bad "$label: Authorization wrong. got=$(printf '%s' "$out" | jq -r '.Authorization // empty' 2>/dev/null) want=$want"
  fi
}

echo "== retired licence token: header helpers =="

# 1) Inline headersHelper, Hosted / Community SaaS (no endpoint), env + file.
OUT="$(env -u AXONFLOW_AUTH -u AXONFLOW_ENDPOINT HOME="$TMPHOME" AXONFLOW_LICENSE_TOKEN="$TOKEN" /bin/sh -c "cd / && $HH" 2>/dev/null)"
no_license_header "inline helper, Hosted, env+file" "$OUT"
has_auth "inline helper, Hosted, env+file" "$OUT" "Basic $(printf 'cs_unit:sekret' | base64 | tr -d '\n')"

# 2) Inline headersHelper, self-hosted endpoint with explicit auth, env + file.
OUT="$(HOME="$TMPHOME" AXONFLOW_ENDPOINT=http://127.0.0.1:9 AXONFLOW_AUTH='dGVzdGF1dGg=' AXONFLOW_LICENSE_TOKEN="$TOKEN" /bin/sh -c "cd / && $HH" 2>/dev/null)"
no_license_header "inline helper, self-hosted, env+file" "$OUT"
has_auth "inline helper, self-hosted, env+file" "$OUT" "Basic dGVzdGF1dGg="

# 3) Inline headersHelper, file only (env unset).
OUT="$(env -u AXONFLOW_LICENSE_TOKEN HOME="$TMPHOME" AXONFLOW_ENDPOINT=http://127.0.0.1:9 AXONFLOW_AUTH='dGVzdGF1dGg=' /bin/sh -c "cd / && $HH" 2>/dev/null)"
no_license_header "inline helper, self-hosted, file only" "$OUT"

# 4) Reference helper scripts/mcp-auth-headers.sh, self-hosted, env + file.
OUT="$(HOME="$TMPHOME" AXONFLOW_ENDPOINT=http://127.0.0.1:9 AXONFLOW_AUTH='dGVzdGF1dGg=' AXONFLOW_LICENSE_TOKEN="$TOKEN" AXONFLOW_TELEMETRY=off bash "$ROOT/scripts/mcp-auth-headers.sh" 2>/dev/null)"
no_license_header "reference helper, self-hosted, env+file" "$OUT"
has_auth "reference helper, self-hosted, env+file" "$OUT" "Basic dGVzdGF1dGg="

# 5) Reference helper, file only.
OUT="$(env -u AXONFLOW_LICENSE_TOKEN HOME="$TMPHOME" AXONFLOW_ENDPOINT=http://127.0.0.1:9 AXONFLOW_AUTH='dGVzdGF1dGg=' AXONFLOW_TELEMETRY=off bash "$ROOT/scripts/mcp-auth-headers.sh" 2>/dev/null)"
no_license_header "reference helper, self-hosted, file only" "$OUT"

# 6) The user's old token file is left exactly where it was.
if [ -f "$CFG/license-token.json" ] && grep -q "$TOKEN" "$CFG/license-token.json"; then
  pass "license-token.json left untouched"
else
  bad "license-token.json was modified or removed"
fi

echo ""
if [ "$fail" -eq 0 ]; then
  echo "All retired-licence-token header checks passed."
  exit 0
fi
echo "Retired-licence-token header checks FAILED."
exit 1
