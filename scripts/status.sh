#!/usr/bin/env bash
# /axonflow-status slash-command implementation.
#
# Prints a one-screen status block for the AxonFlow Claude Code plugin so
# the user can:
#   1. find their `client_id` (the Hosted / Community SaaS identity, useful
#      for support and for the `axonflow_get_tenant_id` MCP tool), and
#   2. confirm which endpoint the hooks will reach and where to upgrade.
#
# The paid plan is resolved by the server, not by this script. Plugin Pro
# (an `AXON-` licence token sent as X-License-Token) is retired: the plugin no
# longer reads AXONFLOW_LICENSE_TOKEN or ~/.config/axonflow/license-token.json.
# When either is still present the status block says once that it is retired
# and can be deleted. This script never deletes user files.
#
# v1.5.0 terminology: the label is `client_id`; on-disk the field is still
# stored as `tenant_id` in the protected Hosted or legacy registration file (kept
# for file-format compat with the installed base). Same value, new
# user-facing name. See CHANGELOG v1.5.0.
#
# Output is line-oriented to match login.sh / recover.sh:
#   OK  endpoint=<url>
#   OK  client_id=<id>           (or:  WARN client_id=<empty>  recovery hint)
#   OK  tier=resolved by the AxonFlow server (...)
#   OK  upgrade_url=<url>
#   NOTE retired_license_token=<path or env>   (only when one is present)
#
# Exit codes:
#   0 — status printed (always, even with an empty client_id; the recovery
#       hint is enough — no point failing the slash command on a missing
#       file the user would then have to debug).
#   1 — wholly unexpected internal failure (jq missing, etc.)

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# Endpoint resolution — mirror pre-tool-check.sh / recover.sh exactly so
# the output reflects the same endpoint a governed call would hit.
if [ -z "${AXONFLOW_ENDPOINT:-}" ] && [ -z "${AXONFLOW_AUTH:-}" ]; then
  ENDPOINT="https://try.getaxonflow.com"
else
  ENDPOINT="${AXONFLOW_ENDPOINT:-http://localhost:8080}"
fi

# Registration file — honour AXONFLOW_CONFIG_DIR override (used by
# tests + air-gapped users who keep credentials elsewhere) before falling
# back to the canonical ~/.config/axonflow path.
CONFIG_DIR="${AXONFLOW_CONFIG_DIR:-${HOME}/.config/axonflow}"
REG_FILE="${CONFIG_DIR}/hosted-claude-code.json"
[ -e "$REG_FILE" ] || REG_FILE="${CONFIG_DIR}/try-registration.json"

# Resolve client_id from the registration file. The JSON field is still
# `tenant_id` on disk (file-format compat with existing installs from
# v1.4.0 and earlier); we read it under its old key but surface it under
# the new label. Don't enforce 0600 here: /axonflow-status is a read-only
# diagnostic. If the file is world-readable we still want to show the
# client_id (the user needs it for support) but emit a stderr
# warning so they know to chmod it.
CLIENT_ID=""
if [ -f "$REG_FILE" ]; then
  if command -v jq >/dev/null 2>&1; then
    CLIENT_ID=$(jq -r '.tenant_id // empty' "$REG_FILE" 2>/dev/null || true)
  fi
  # Permission probe — same portability dance as self-hosted-auth.sh.
  mode=$(stat -c %a "$REG_FILE" 2>/dev/null) || mode=""
  case "$mode" in
    ''|*[!0-9]*) mode=$(stat -f %Lp "$REG_FILE" 2>/dev/null) || mode="" ;;
  esac
  case "$mode" in
    ''|*[!0-9]*) mode="" ;;
  esac
  if [ -n "$mode" ] && [ "$mode" != "600" ] && [ "$mode" != "0600" ]; then
    echo "WARN $REG_FILE has unsafe permissions ($mode); chmod 600 to harden" >&2
  fi
fi

UPGRADE_URL="${AXONFLOW_UPGRADE_URL:-https://getaxonflow.com/pricing/}"

# Retired Plugin Pro licence token: detect only, never read the value, never
# delete the file.
RETIRED_TOKEN_FILE="${CONFIG_DIR}/license-token.json"
RETIRED_TOKEN_SOURCES=""
if [ -n "${AXONFLOW_LICENSE_TOKEN:-}" ]; then
  RETIRED_TOKEN_SOURCES="AXONFLOW_LICENSE_TOKEN"
fi
if [ -e "$RETIRED_TOKEN_FILE" ]; then
  RETIRED_TOKEN_SOURCES="${RETIRED_TOKEN_SOURCES:+${RETIRED_TOKEN_SOURCES} and }${RETIRED_TOKEN_FILE}"
fi

# Emit the status block.
echo "OK  endpoint=${ENDPOINT}"
if [ -n "$CLIENT_ID" ]; then
  echo "OK  client_id=${CLIENT_ID}  (formerly tenant_id)"
else
  echo "WARN client_id=<not found at ${REG_FILE}>  (formerly tenant_id)"
  echo "    Open https://portal.try.getaxonflow.com/hosted/start and run scripts/hosted-link.mjs to link this installation."
  echo "    Existing legacy users can run /axonflow-recover <email> to recover their old registration."
fi
echo "OK  tier=resolved by the AxonFlow server (ask Claude to call axonflow_get_tenant_id)"
echo "OK  upgrade_url=${UPGRADE_URL}"
echo "    Hosted Starter is the paid Hosted plan: subscribe in the AxonFlow portal, then link"
echo "    this installation with scripts/hosted-link.mjs."
if [ -n "$RETIRED_TOKEN_SOURCES" ]; then
  echo "NOTE retired_license_token=${RETIRED_TOKEN_SOURCES}"
  echo "    Plugin Pro licence tokens are retired and are no longer read or sent; you can remove it."
fi

exit 0
