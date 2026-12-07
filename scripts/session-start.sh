#!/usr/bin/env bash
# SessionStart hook: say up front when AxonFlow governance is degraded, so a
# new session never starts silently ungoverned. No network call is made.
#   - Hosted mode with no linked credential: the unlinked warning, with the
#     exact link command;
#   - a Hosted request limit in effect: the limit warning.
# The session is marked as warned, so the first tool call does not repeat it
# (scripts/lib/degraded-mode.sh). Prints nothing when governance is normal.

# Fixed PATH, no BASH_ENV: before anything else runs (scripts/lib/hook-env.sh).
_AXF_HOOK_DIR="${0%/*}"
[ "$_AXF_HOOK_DIR" = "$0" ] && _AXF_HOOK_DIR=.
# A library that is missing or did not load whole: said up front (the tool
# hooks deny every call).
_axf_load_fail() { # <what>
  printf '{"systemMessage":"AxonFlow: the hook failed to load (%s); every tool call is blocked until that is fixed. Reinstall the plugin, or check the environment Claude Code passes to hooks.","hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"AxonFlow: the hook failed to load (%s); tool calls are blocked."}}\n' "$1" "$1"
  exit 0
}
[ -f "${_AXF_HOOK_DIR}/lib/hook-env.sh" ] || _axf_load_fail "scripts/lib/hook-env.sh is missing"
# shellcheck disable=SC1091
. "${_AXF_HOOK_DIR}/lib/hook-env.sh"
declare -F axonflow_mktemp axonflow_require >/dev/null 2>&1 || _axf_load_fail "scripts/lib/hook-env.sh"
command -v jq >/dev/null 2>&1 || exit 0
SCRIPT_DIR="$(cd "$_AXF_HOOK_DIR" && pwd)"
[ -f "${SCRIPT_DIR}/lib/degraded-mode.sh" ] || _axf_load_fail "scripts/lib/degraded-mode.sh is missing"
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/lib/degraded-mode.sh"
# shellcheck disable=SC2086 # a list of names
axonflow_require $AXONFLOW_DEGRADED_FUNCTIONS || _axf_load_fail "scripts/lib/degraded-mode.sh"

INPUT=$(cat)
SID=$(printf '%s' "$INPUT" | jq -r '.session_id // empty' 2>/dev/null | tr -d '\r\n')
if ENV_OVERRIDE=$(axonflow_project_env_override "$(printf '%s' "$INPUT" | jq -r '.cwd // empty' 2>/dev/null)"); then
  jq -cn --arg m "$(axonflow_project_env_reason "$ENV_OVERRIDE")" '{systemMessage: $m, hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $m}}'
  exit 0
fi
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

if [ "$mode" = "community-saas" ] && [ -z "${AXONFLOW_AUTH:-}" ]; then
  # shellcheck disable=SC1091
  . "${SCRIPT_DIR}/community-saas-bootstrap.sh" 2>/dev/null
  if [ -z "${AXONFLOW_AUTH:-}" ]; then
    # An install that was linked is denied by the tool hooks until it is
    # re-linked (or unlinked by the person); say so here, not "not linked".
    if axonflow_install_was_linked; then
      emit "$(axonflow_relink_reason)"
      exit 0
    fi
    axonflow_degraded_mark_shown unlinked "$SID"
    emit "$(axonflow_unlinked_message)"
    exit 0
  fi
fi
# This install is linked: a credential that later goes missing or expires
# denies instead of degrading, in every session (pre-tool-check.sh). The
# bootstrap above uses $mode for the credential file's permission bits, so
# read AXONFLOW_MODE.
if [ "$AXONFLOW_MODE" = "community-saas" ] && [ -n "${AXONFLOW_AUTH:-}" ]; then
  axonflow_mark_install_linked
fi

# shellcheck disable=SC1091
. "${SCRIPT_DIR}/upgrade-prompt.sh"
# shellcheck disable=SC2086 # a list of names
axonflow_require $AXONFLOW_UPGRADE_FUNCTIONS || _axf_load_fail "scripts/upgrade-prompt.sh"
if axonflow_throttle_active; then
  type=$(axonflow_throttle_limit_type)
  if [ "$type" != "auth_failure" ] && axonflow_limit_stamp_gates; then
    axonflow_degraded_mark_shown limit "$SID"
    emit "$(axonflow_limit_message "$type" "$(axonflow_throttle_deadline)")"
  fi
fi
exit 0
