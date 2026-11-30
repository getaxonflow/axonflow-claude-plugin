#!/usr/bin/env bash
# /axonflow-login (scripts/login.sh): the retired Plugin Pro token mode is gone.
#
# Plugin Pro is retired, so `login.sh <AXON-token>` must refuse the token,
# point at Hosted Starter, exit 1 and write nothing. The self-hosted mode
# (`login.sh --self-hosted <org_id> <license_key>`) must keep working.
#
# Usage: bash tests/test-login.sh

set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LOGIN="$ROOT/scripts/login.sh"
PASS=0
FAIL=0
pass() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

TOKEN="AXON-retired-plugin-pro-token-0123456789abcdefXYZW"

# refused <label> <args...>
refused() {
  local label="$1"; shift
  local cfg out rc
  cfg="$(mktemp -d)"
  out="$(AXONFLOW_CONFIG_DIR="$cfg" HOME="$cfg" bash "$LOGIN" "$@" 2>&1)"
  rc=$?
  [ "$rc" -eq 1 ] && pass "$label: exits 1" || fail "$label: exit $rc (want 1)"
  if printf '%s' "$out" | grep -q '^ERR' && printf '%s' "$out" | grep -q 'retired' && printf '%s' "$out" | grep -q 'Hosted Starter'; then
    pass "$label: ERR names the retirement and Hosted Starter"
  else
    fail "$label: output does not refuse with a Hosted Starter pointer: $out"
  fi
  if [ -z "$(ls -A "$cfg" 2>/dev/null)" ]; then
    pass "$label: nothing written to the config dir"
  else
    fail "$label: wrote $(ls -A "$cfg" | tr '\n' ' ')"
  fi
  if printf '%s' "$out" | grep -qF "$TOKEN"; then
    fail "$label: echoed the token value"
  else
    pass "$label: does not echo the token value"
  fi
  rm -rf "$cfg"
}

echo "== /axonflow-login =="
refused "AXON- token argument" "$TOKEN"
refused "--token AXON- argument" --token "$TOKEN"

# The self-hosted mode still saves a 0600 credential.
CFG="$(mktemp -d)"
OUT="$(AXONFLOW_CONFIG_DIR="$CFG" HOME="$CFG" bash "$LOGIN" --self-hosted org1 key1 2>&1)"
RC=$?
[ "$RC" -eq 0 ] && pass "--self-hosted: exits 0" || fail "--self-hosted: exit $RC: $OUT"
if [ -f "$CFG/self-hosted-auth.json" ]; then
  MODE=$(stat -c %a "$CFG/self-hosted-auth.json" 2>/dev/null || stat -f %Lp "$CFG/self-hosted-auth.json" 2>/dev/null)
  [ "$MODE" = "600" ] && pass "--self-hosted: self-hosted-auth.json is 0600" || fail "--self-hosted: mode $MODE"
else
  fail "--self-hosted: self-hosted-auth.json not written"
fi
[ ! -e "$CFG/license-token.json" ] && pass "--self-hosted: no license-token.json" || fail "--self-hosted: wrote license-token.json"
rm -rf "$CFG"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
