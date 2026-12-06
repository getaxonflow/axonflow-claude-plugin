#!/usr/bin/env bash
# Generate auth headers for the AxonFlow MCP server connection.
#
# NOTE (claude#56 follow-up): this script is NO LONGER referenced by
# `.mcp.json`'s `headersHelper`. Claude Code does not expand
# `${CLAUDE_PLUGIN_ROOT}` (or any env var) in the `headersHelper` field — only
# in command/args/env/url/headers — so pointing headersHelper at
# `${CLAUDE_PLUGIN_ROOT}/scripts/mcp-auth-headers.sh` resolved to a bad path,
# the helper never ran, and the MCP connection collapsed into OAuth discovery
# + the agent's plaintext "404 page not found". `.mcp.json` now inlines a
# self-contained, path-independent resolver that implements the SAME contract
# as this script. This file is retained as the readable reference impl and as
# the header-forwarding target for tests/host-cli-shim; keep the two in sync —
# tests/test-mcp-headers.sh pins the inline's behavior.
#
# Resolution order (ADR-048):
#   1. AXONFLOW_AUTH already exported by the user, with AXONFLOW_ENDPOINT set
#      → use it (self-hosted / enterprise / explicit credential). With
#      AXONFLOW_ENDPOINT UNSET the MCP URL is the Hosted default, while the
#      hooks send that credential to localhost: it is never sent to Hosted,
#      and no Authorization header is emitted (set AXONFLOW_ENDPOINT).
#   2. No explicit AXONFLOW_AUTH, and the MCP URL is the default Hosted
#      origin (AXONFLOW_ENDPOINT unset or https://try.getaxonflow.com) → load
#      this plugin's linked credential (hosted-claude-code.json, which must
#      name that same endpoint), else the legacy shared registration. A link to
#      any other endpoint still needs hosted-env.sh, so the credential never
#      reaches a URL it was not issued for.
#   3. No credential → emit no Authorization header. The user must complete
#      verified signup and device linking before using Hosted governance.

# An explicit credential with no explicit endpoint belongs to a self-hosted
# agent on localhost (the hooks' default); the MCP URL is the Hosted origin, so
# that credential must not go there, and no Hosted credential is loaded either.
MCP_NO_AUTH=0
if [ -z "${AXONFLOW_ENDPOINT:-}" ] && [ -n "${AXONFLOW_AUTH:-}" ]; then
  MCP_NO_AUTH=1
fi

# When this script is invoked by Claude Code's headersHelper, AXONFLOW_MODE
# is not yet set; resolve it the same way pre-tool-check.sh does so the
# bootstrap helper makes the right call.
if [ -z "${AXONFLOW_MODE:-}" ]; then
  if [ -z "${AXONFLOW_ENDPOINT:-}" ] && [ -z "${AXONFLOW_AUTH:-}" ]; then
    AXONFLOW_MODE="community-saas"
  else
    AXONFLOW_MODE="self-hosted"
  fi
  case "${AXONFLOW_ENDPOINT:-}" in
    https://try.getaxonflow.com|https://try-staging.getaxonflow.com) AXONFLOW_MODE="community-saas" ;;
  esac
  export AXONFLOW_MODE
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# .mcp.json's URL defaults to the Hosted origin, so the linked credential is
# loaded for it (community-saas-bootstrap.sh still checks the file's endpoint).
# For any other endpoint the linked file is skipped here: hosted-env.sh
# exports the matching endpoint and credential together.
case "${AXONFLOW_ENDPOINT%/}" in
  ""|https://try.getaxonflow.com) ;;
  *) export AXONFLOW_MCP_HEADERS_HELPER=1 ;;
esac
if [ "$MCP_NO_AUTH" = 0 ]; then
  # shellcheck disable=SC1091
  . "${SCRIPT_DIR}/community-saas-bootstrap.sh"
fi

# The retired Plugin Pro licence token is NOT sent. AXONFLOW_LICENSE_TOKEN and
# ~/.config/axonflow/license-token.json are ignored: the platform no longer
# grants anything for X-License-Token. tests/test-no-license-token-header.sh
# pins this for both this script and the .mcp.json inline resolver.

# ADR-050 §4: every governed request to the agent carries X-Axonflow-Client
# so the agent can derive request scope (plugin) and validate it against the
# token's aud.scope via HasScope(). Sourced from .claude-plugin/plugin.json
# (no env override — the consumer doesn't get to spoof its own client identity).
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/client-header.sh"

# Per-developer identity (issue #2754; hardened per #2836): resolve
# AXONFLOW_USER_EMAIL (→ git fallback: repo-local then global) so MCP-server
# traffic carries X-User-Email and the agent attributes the audit row to a
# real developer. Same env-then-git precedence as the hooks; the identity-
# absent diagnostic goes to stderr only (stdout here is the headers JSON).
# SYNC NOTE: the .mcp.json inline resolver ports the same hardened resolution
# (sanitize-first fall-through, git probe + Darwin shim guard, merged→global
# read) as POSIX sh, but deliberately OMITS the stderr notice — headersHelper
# stderr is not surfaced by Claude Code, so the hooks own the operator-visible
# diagnostic. tests/test-mcp-headers.sh pins the inline's behavior.
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/user-identity.sh"
resolve_user_identity

# Per-user authorization token (axonflow-enterprise#2935, epic #2919): resolve
# the admin-minted token (env AXONFLOW_USER_TOKEN wins, else 0600-guarded
# ~/.config/axonflow/user-token.json) so MCP-server traffic carries
# X-User-Token and the platform resolves a validated {identity, role} for the
# developer. Same env-then-file precedence as the hooks. SYNC NOTE: the
# .mcp.json inline resolver ports the same resolution (strip-check-validate
# the env candidate first; if missing OR dropped as wire-unsafe, fall back to
# the 0600 file, whose value is strip-checked too — matching
# resolve_user_token exactly, #108) as POSIX sh but OMITS the stderr
# warnings — headersHelper stderr is not surfaced by Claude Code, so the
# hooks own the operator-visible diagnostics. tests/test-mcp-headers.sh pins
# the inline's behavior; tests/test-user-token.sh pins this reference impl's.
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/user-token.sh"
resolve_user_token

AUTH="${AXONFLOW_AUTH:-}"
if [ "$MCP_NO_AUTH" = 1 ]; then
  AUTH=""
fi
CLIENT_HEADER="${AXONFLOW_CLIENT_HEADER}"
USER_EMAIL="${AXONFLOW_USER_EMAIL_RESOLVED:-}"
USER_TOKEN="${AXONFLOW_USER_TOKEN:-}"

# Build the JSON header object via jq when available so values are json-escaped
# correctly. Each optional header is added only when its value is non-empty, so
# X-User-Email (issue #2754) is omitted cleanly when no identity resolves —
# never an empty header. X-Axonflow-Client always ships (ADR-050 §4). Without
# jq, fall back to a hand-quoted shape.
if command -v jq &>/dev/null; then
  jq -nc \
    --arg auth "$AUTH" --arg ch "$CLIENT_HEADER" --arg ue "$USER_EMAIL" --arg ut "$USER_TOKEN" \
    '{}
     | (if $auth != "" then . + {"Authorization": ("Basic " + $auth)} else . end)
     | (if $ue   != "" then . + {"X-User-Email": $ue} else . end)
     | (if $ut   != "" then . + {"X-User-Token": $ut} else . end)
     | . + {"X-Axonflow-Client": $ch}'
else
  ue_frag=""
  if [ -n "$USER_EMAIL" ]; then
    ue_frag=", \"X-User-Email\": \"$USER_EMAIL\""
  fi
  # X-User-Token is safe to hand-quote on the no-jq path: resolve_user_token
  # only exports values that pass the wire-safety check (no quote/backslash/
  # whitespace/control bytes), and the env path needs no jq.
  ut_frag=""
  if [ -n "$USER_TOKEN" ]; then
    ut_frag=", \"X-User-Token\": \"$USER_TOKEN\""
  fi
  if [ -n "$AUTH" ]; then
    echo "{\"Authorization\": \"Basic $AUTH\"${ue_frag}${ut_frag}, \"X-Axonflow-Client\": \"$CLIENT_HEADER\"}"
  else
    echo "{\"X-Axonflow-Client\": \"$CLIENT_HEADER\"${ue_frag}${ut_frag}}"
  fi
fi
