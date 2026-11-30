#!/usr/bin/env bash
# /axonflow-login slash-command implementation.
#
# One mode:
#   login.sh --self-hosted <org_id> <license_key>
#     Persists a self-hosted / Enterprise Basic-auth credential to
#     ~/.config/axonflow/self-hosted-auth.json so the MCP headersHelper AND the
#     hooks can authenticate even when AXONFLOW_AUTH is not exported into every
#     subprocess (axonflow-claude-plugin#94). Mirrors the durable on-disk
#     credential Community-SaaS already has via try-registration.json.
#
# The former `login.sh <AXON-token>` mode saved a Plugin Pro licence token.
# Plugin Pro is retired and the platform grants nothing for that token, so the
# mode is gone: an AXON- argument is refused with a pointer to Hosted Starter,
# and nothing is written. An existing license-token.json is left in place.
#
# Invoked by the user's agent via a Bash tool call dispatched from a slash
# command. Output is line-oriented for easy parsing:
#   OK    <details>
#   ERR   <message>
# The slash command renders this output back to the user.
#
# Exit codes:
#   0 — saved (line "OK ...")
#   1 — invalid argument or write failure (line "ERR ...")

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/self-hosted-auth.sh"

# --self-hosted <org_id> <license_key> — Enterprise Basic-auth credential.
if [ "${1:-}" = "--self-hosted" ]; then
  ORG_ID="${2:-}"
  LICENSE_KEY="${3:-}"
  if [ -z "$ORG_ID" ] || [ -z "$LICENSE_KEY" ]; then
    echo "ERR  Usage: /axonflow-login --self-hosted <org_id> <license_key>" >&2
    exit 1
  fi
  if save_self_hosted_auth_to_file "$ORG_ID" "$LICENSE_KEY"; then
    echo "OK  self_hosted org_id=${ORG_ID} key_length=${#LICENSE_KEY} path=${SELF_HOSTED_AUTH_FILE}"
    echo "    Enterprise Basic-auth credential saved. Precedence: AXONFLOW_AUTH env var still wins; this file is the fallback."
    echo "    Restart any open Claude Code session for the credential to take effect on the MCP server connection (headersHelper only fires at session start)."
    exit 0
  else
    echo "ERR  Failed to write ${SELF_HOSTED_AUTH_FILE}. Check perms on the config dir (${AXONFLOW_CONFIG_DIR:-~/.config/axonflow})." >&2
    exit 1
  fi
fi

case "${1:-}" in
  AXON-*|--token)
    echo "ERR  Plugin Pro licence tokens are retired and are no longer saved or sent. Hosted Starter is the paid Hosted plan: subscribe in the AxonFlow portal and link this installation with scripts/hosted-link.mjs. For a self-hosted or Enterprise agent use: /axonflow-login --self-hosted <org_id> <license_key>" >&2
    exit 1
    ;;
esac

echo "ERR  Usage: /axonflow-login --self-hosted <org_id> <license_key>" >&2
exit 1
