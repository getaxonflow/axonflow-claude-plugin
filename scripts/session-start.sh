#!/usr/bin/env bash
# SessionStart hook: say up front when AxonFlow governance is degraded, so a
# new session never starts silently ungoverned. No network call is made.
#   - Hosted mode with no linked credential: the unlinked warning, with the
#     exact link command;
#   - a Hosted request limit in effect: the limit warning.
# The session is marked as warned, so the first tool call does not repeat it
# (scripts/lib/degraded-mode.sh). Prints nothing when governance is normal.

command -v jq >/dev/null 2>&1 || exit 0
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
[ -f "${SCRIPT_DIR}/lib/degraded-mode.sh" ] || exit 0
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/lib/degraded-mode.sh"

INPUT=$(cat)
SID=$(printf '%s' "$INPUT" | jq -r '.session_id // empty' 2>/dev/null | tr -d '\r\n')
if axonflow_plugin_disabled; then
  exit 0
fi

# Mode resolution mirrors pre-tool-check.sh: no endpoint and no auth means
# Hosted; the Hosted origins are Hosted whatever else is set.
mode="self-hosted"
if [ -z "${AXONFLOW_ENDPOINT:-}" ] && [ -z "${AXONFLOW_AUTH:-}" ]; then
  mode="community-saas"
fi
# The Hosted spellings pre-tool-check.sh canonicalizes (any case, a trailing
# dot or slash, :443).
case "$(printf '%s' "${AXONFLOW_ENDPOINT:-}" | tr '[:upper:]' '[:lower:]')" in
  https://try.getaxonflow.com|https://try.getaxonflow.com.|https://try.getaxonflow.com:443|https://try.getaxonflow.com.:443|https://try.getaxonflow.com/|https://try.getaxonflow.com./|https://try.getaxonflow.com:443/|https://try.getaxonflow.com.:443/) mode="community-saas" ;;
  https://try-staging.getaxonflow.com|https://try-staging.getaxonflow.com.|https://try-staging.getaxonflow.com:443|https://try-staging.getaxonflow.com.:443|https://try-staging.getaxonflow.com/|https://try-staging.getaxonflow.com./|https://try-staging.getaxonflow.com:443/|https://try-staging.getaxonflow.com.:443/) mode="community-saas" ;;
esac
AXONFLOW_MODE="$mode"
export AXONFLOW_MODE

emit() {
  jq -cn --arg m "$1" '{systemMessage: $m, hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $m}}'
}

axonflow_prune_linked_sessions
if [ "$mode" = "community-saas" ] && [ -z "${AXONFLOW_AUTH:-}" ]; then
  # shellcheck disable=SC1091
  . "${SCRIPT_DIR}/community-saas-bootstrap.sh" 2>/dev/null
  if [ -z "${AXONFLOW_AUTH:-}" ]; then
    # A resumed session that used a linked credential is denied by the tool
    # hooks until it is re-linked; say so here instead of "not linked".
    if axonflow_session_was_linked "$SID"; then
      emit "$(axonflow_relink_reason)"
      exit 0
    fi
    axonflow_degraded_mark_shown unlinked "$SID"
    emit "$(axonflow_unlinked_message)"
    exit 0
  fi
fi
# This session starts linked: a credential that later goes missing or expires
# in it denies instead of degrading (pre-tool-check.sh). The bootstrap above
# uses $mode for the credential file's permission bits, so read AXONFLOW_MODE.
if [ "$AXONFLOW_MODE" = "community-saas" ] && [ -n "${AXONFLOW_AUTH:-}" ]; then
  axonflow_mark_session_linked "$SID"
fi

# shellcheck disable=SC1091
. "${SCRIPT_DIR}/upgrade-prompt.sh"
if axonflow_throttle_active; then
  type=$(axonflow_throttle_limit_type)
  if [ "$type" != "auth_failure" ] && axonflow_limit_stamp_gates; then
    axonflow_degraded_mark_shown limit "$SID"
    emit "$(axonflow_limit_message "$type" "$(axonflow_throttle_deadline)")"
  fi
fi
exit 0
