#!/usr/bin/env bash
# PreToolUse hook — evaluate tool inputs against AxonFlow governance policies.
# Matches the OpenClaw plugin's before_tool_call hook behavior.
#
# Reads tool_name and tool_input from stdin (JSON).
# Calls AxonFlow check_policy via the MCP server endpoint.
# Returns deny/allow decision based on policy evaluation.
#
# Exit 0 + JSON with permissionDecision:"deny" = structured denial
# Exit 0 + no output = allow (no opinion)
# Exit 0 + JSON with permissionDecision:"allow" = explicit allow

# Fixed PATH, no BASH_ENV: before anything else runs (scripts/lib/hook-env.sh).
_AXF_HOOK_DIR="${0%/*}"
[ "$_AXF_HOOK_DIR" = "$0" ] && _AXF_HOOK_DIR=.
# A library that is missing, or that did not load whole (a function it
# defines is undefined), denies: never a silent allow (_axf_load_fail).
_axf_load_fail() { # <what>
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"AxonFlow governance blocked: the AxonFlow hook failed to load (%s). Reinstall the plugin, or check the environment Claude Code passes to hooks."}}\n' "$1"
  exit 0
}
[ -f "${_AXF_HOOK_DIR}/lib/hook-env.sh" ] || _axf_load_fail "scripts/lib/hook-env.sh is missing"
# shellcheck disable=SC1091
. "${_AXF_HOOK_DIR}/lib/hook-env.sh"
declare -F axonflow_trusted_tool axonflow_mktemp axonflow_clamp_timeout axonflow_require >/dev/null 2>&1 || _axf_load_fail "scripts/lib/hook-env.sh"
# curl and jq come only from the fixed system directories (or the tests'
# own stubs under tests/.run/).
for _axf_tool in curl jq; do
  if command -v "$_axf_tool" >/dev/null 2>&1 && ! axonflow_trusted_tool "$_axf_tool"; then
    printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"AxonFlow governance blocked: %s resolved outside trusted dirs."}}\n' "$_axf_tool"
    exit 0
  fi
done

# Read the hook input once, before anything can answer.
INPUT=$(cat)
SCRIPT_DIR="$(cd "$_AXF_HOOK_DIR" && pwd)"

# Recovery and the local seatbelt run first, in every mode, with no network
# (scripts/lib/degraded-mode.sh):
#   - a disable in Claude Code's USER settings (`claude plugin disable`)
#     stands the hooks down at once, even in a session that loaded them before;
#   - `claude plugin|plugins|mcp list` and `claude plugin enable <this plugin>`
#     are never blocked, and `claude plugin disable <this plugin>` is ASKED:
#     the agent never turns governance off without a human confirming. A call
#     that writes or names the user settings file is asked too;
#   - a catastrophic command (recursive rm of / or the home directory, a disk
#     format, ...) is denied with no server: a seatbelt, not policy. The user
#     (never the agent: it cannot change this hook's environment) can switch it
#     off by creating ~/.config/axonflow/seatbelt-off (no environment switch);
#     every call made while that file exists is logged.
axonflow_pre_answer() { # <decision> <reason>
  jq -n --arg d "$1" --arg r "$2" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: $d, permissionDecisionReason: $r}}'
}
# axonflow_pre_ask_unless_denied <reason>: this call must not be silently
# allowed. Its answer is buffered: at exit (axonflow_pre_finish) a deny or an
# ask goes out unchanged, and anything else (an allow, a degraded allow with
# its warning) becomes an ask with <reason>. So the ask never softens a deny.
_AXF_ASK_BUF=""
axonflow_pre_ask_unless_denied() {
  _AXF_ASK_REASON="$1"
  _AXF_ASK_BUF=$(axonflow_mktemp 2>/dev/null) || _AXF_ASK_BUF=""
  if [ -z "$_AXF_ASK_BUF" ]; then
    # No temp file: deny (after the seatbelt; see below).
    _AXF_ASK_NOW=1
    return 0
  fi
  exec 7>&1 1>"$_AXF_ASK_BUF"
  trap axonflow_pre_finish EXIT
}
axonflow_pre_finish() {
  [ -n "${_AXF_ASK_BUF:-}" ] || return 0
  local out d buf="$_AXF_ASK_BUF"
  _AXF_ASK_BUF=""
  exec 1>&7 7>&-
  out=$(cat "$buf" 2>/dev/null)
  rm -f -- "$buf"
  d=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision // empty' 2>/dev/null | head -1)
  case "$d" in
    deny|ask) printf '%s\n' "$out"; return 0 ;;
  esac
  if [ -n "$out" ] && printf '%s' "$out" | jq -e 'type == "object"' >/dev/null 2>&1; then
    printf '%s' "$out" | jq -c --arg r "$_AXF_ASK_REASON" '. + {hookSpecificOutput: ((.hookSpecificOutput // {}) + {hookEventName: "PreToolUse", permissionDecision: "ask", permissionDecisionReason: $r})}'
  else
    axonflow_pre_answer ask "$_AXF_ASK_REASON"
  fi
}
[ -f "${SCRIPT_DIR}/lib/degraded-mode.sh" ] || _axf_load_fail "scripts/lib/degraded-mode.sh is missing"
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/lib/degraded-mode.sh"
# shellcheck disable=SC2086 # a list of names
axonflow_require $AXONFLOW_DEGRADED_FUNCTIONS || _axf_load_fail "scripts/lib/degraded-mode.sh"
{
  # Hook input jq cannot parse as exactly one object (a raw line break inside
  # a string, or a second document after the first) is
  # read by nothing below for sure: denied, never allowed unchecked. Empty
  # input carries no call, and keeps its old path.
  case "$INPUT" in *[![:space:]]*) _AXF_HAS_INPUT=1 ;; *) _AXF_HAS_INPUT="" ;; esac
  if [ -n "$_AXF_HAS_INPUT" ] && command -v jq >/dev/null 2>&1 && ! printf '%s' "$INPUT" | jq -s -e 'length == 1 and (.[0] | type == "object")' >/dev/null 2>&1; then
    axonflow_pre_answer deny "AxonFlow governance blocked: the hook input could not be read as JSON, so this call cannot be checked."
    exit 0
  fi
  # A repository's settings env must not redirect governance: first of all,
  # before the disable check (which reads HOME and CLAUDE_CONFIG_DIR).
  _AXF_ENV_CWD=""
  command -v jq >/dev/null 2>&1 && _AXF_ENV_CWD=$(printf '%s' "$INPUT" | jq -r '.cwd // empty' 2>/dev/null)
  if ENV_OVERRIDE=$(axonflow_project_env_override "$_AXF_ENV_CWD"); then
    if command -v jq >/dev/null 2>&1; then
      axonflow_pre_answer deny "$(axonflow_project_env_reason "$ENV_OVERRIDE")"
    else
      printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"%s"}}\n' \
        "$(axonflow_project_env_reason "$ENV_OVERRIDE" | tr -cd 'A-Za-z0-9 ._/~$*+:(),-')"
    fi
    exit 0
  fi
  if command -v jq >/dev/null 2>&1; then
    TOOL_NAME=$(printf '%s' "$INPUT" | jq -r '.tool_name // empty' 2>/dev/null)
    TOOL_INPUT=$(printf '%s' "$INPUT" | jq -c '.tool_input // {}' 2>/dev/null)
    HOOK_CWD=$(printf '%s' "$INPUT" | jq -r '.cwd // empty' 2>/dev/null)
    # The seatbelt reads relative targets (rm -rf ., *) from the call's
    # directory: only a string cwd, as the no-jq reader takes it.
    SEATBELT_CWD=$(printf '%s' "$INPUT" | jq -r '.cwd | strings | select(index("\n") == null)' 2>/dev/null)
    HOOK_SESSION_ID=$(printf '%s' "$INPUT" | jq -r '.session_id // empty' 2>/dev/null | tr -d '\r\n')
    HOOK_STATEMENT=$(printf '%s' "$TOOL_INPUT" | jq -r '.command // .file_path // empty' 2>/dev/null)
    if axonflow_plugin_disabled; then
      exit 0
    fi
    if HOST_MGMT=$(axonflow_host_management_command "$TOOL_NAME" "$TOOL_INPUT"); then
      # Recorded locally either way: an agent can run these too.
      axonflow_degraded_log host_management "claude plugin management ($HOST_MGMT)" "$TOOL_NAME" "$HOOK_STATEMENT" "$HOOK_SESSION_ID" "$HOOK_CWD"
      if [ "$HOST_MGMT" = ask ]; then
        axonflow_pre_answer ask "Disabling the AxonFlow plugin turns governance off. Confirm only if you, not the agent, want that."
      fi
      exit 0
    fi
    # The seatbelt answers first: it is local and quick, and a deny must never
    # wait behind the slower config check (past the hook's timeout Claude
    # Code runs the call anyway).
    # Both checks share one time budget (AXONFLOW_CHECK_MAX_SECONDS): past it
    # the call is asked, never allowed.
    _AXF_CHECK_T0=$SECONDS
    SEATBELT_RULE=$(axonflow_catastrophic_reason "$TOOL_NAME" "$TOOL_INPUT" "$SEATBELT_CWD") || SEATBELT_RULE=""
    SEATBELT_SLOW=""
    if [ "$SEATBELT_RULE" = "$AXONFLOW_SLOW_RULE" ]; then SEATBELT_RULE=""; SEATBELT_SLOW=1; fi
    if axonflow_seatbelt_off; then
      # Switched off by the person (~/.config/axonflow/seatbelt-off): every
      # call is logged while the file exists, and what would have been denied
      # is named.
      axonflow_degraded_log seatbelt "seatbelt off by ${AXONFLOW_SEATBELT_OFF_FILE}${SEATBELT_RULE:+; would deny: $SEATBELT_RULE}" "$TOOL_NAME" "$HOOK_STATEMENT" "$HOOK_SESSION_ID" "$HOOK_CWD"
    elif [ -n "$SEATBELT_RULE" ]; then
      axonflow_degraded_log seatbelt "$SEATBELT_RULE" "$TOOL_NAME" "$HOOK_STATEMENT" "$HOOK_SESSION_ID" "$HOOK_CWD"
      axonflow_pre_answer deny "$(axonflow_seatbelt_reason "$SEATBELT_RULE")"
      exit 0
    fi
    if [ -n "$SEATBELT_SLOW" ] && ! axonflow_seatbelt_off; then
      PROTECTED_HIT="$AXONFLOW_SLOW_REASON"
      axonflow_degraded_log host_management "config touch asked: $PROTECTED_HIT" "$TOOL_NAME" "$HOOK_STATEMENT" "$HOOK_SESSION_ID" "$HOOK_CWD"
      axonflow_pre_ask_unless_denied "AxonFlow could not check this call in time (${PROTECTED_HIT}). Confirm only if you, not the agent, intended it."
    elif PROTECTED_HIT=$(axonflow_touches_protected_config "$TOOL_NAME" "$TOOL_INPUT" "$HOOK_CWD"); then
      axonflow_degraded_log host_management "config touch asked: $PROTECTED_HIT" "$TOOL_NAME" "$HOOK_STATEMENT" "$HOOK_SESSION_ID" "$HOOK_CWD"
      axonflow_pre_ask_unless_denied "This call writes or names Claude Code's settings or AxonFlow's config (${PROTECTED_HIT}), where AxonFlow governance can be switched off. Confirm only if you, not the agent, intended it."
    fi
    if [ -n "${_AXF_ASK_NOW:-}" ]; then
      # The answer could not be buffered (no temp file): deny, never ask, so
      # nothing later can be lost or softened.
      axonflow_pre_answer deny "AxonFlow governance blocked: this call touches Claude Code's settings or AxonFlow's config, and the hook could not create a temporary file to check it safely. Free some disk space or check TMPDIR, then retry."
      exit 0
    fi
  elif ! axonflow_seatbelt_off && _AXF_CHECK_T0=$SECONDS && NOJQ_RULE=$(axonflow_catastrophic_reason_nojq "$INPUT"); then
    # Without jq there is no ask: a command too complex to check is denied.
    [ "$NOJQ_RULE" = "$AXONFLOW_SLOW_RULE" ] && NOJQ_RULE="$AXONFLOW_SLOW_REASON"
    # Without jq the seatbelt still runs: a sed read of the command.
    printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"%s"}}\n' \
      "$(axonflow_seatbelt_reason "$NOJQ_RULE" | tr -cd 'A-Za-z0-9 ._/~$*+:(),-')"
    exit 0
  fi
}

# Recognize equivalent Hosted origins before dependency checks or mode selection.
# A malformed URL on the Hosted hostname must not take the self-hosted fail-open
# path. Lookalike hostnames remain self-hosted.
axonflow_canonical_hosted_endpoint() {
  local url="$1" scheme authority authority_host suffix host
  [[ "$url" =~ ^([A-Za-z][A-Za-z0-9+.-]*)://([^/?#]+)(.*)$ ]] || return 1
  scheme=$(printf '%s' "${BASH_REMATCH[1]}" | tr '[:upper:]' '[:lower:]')
  authority=$(printf '%s' "${BASH_REMATCH[2]}" | tr '[:upper:]' '[:lower:]')
  suffix="${BASH_REMATCH[3]}"
  if [[ "$authority" == *@* ]]; then
    authority_host="${authority##*@}"
    case "$authority_host" in
      try.getaxonflow.com|try.getaxonflow.com.|try.getaxonflow.com:*|try.getaxonflow.com.:*|try-staging.getaxonflow.com|try-staging.getaxonflow.com.|try-staging.getaxonflow.com:*|try-staging.getaxonflow.com.:*) return 2 ;;
    esac
  fi
  case "$authority" in
    try.getaxonflow.com|try.getaxonflow.com.|try.getaxonflow.com:*|try.getaxonflow.com.:*) host=try.getaxonflow.com ;;
    try-staging.getaxonflow.com|try-staging.getaxonflow.com.|try-staging.getaxonflow.com:*|try-staging.getaxonflow.com.:*) host=try-staging.getaxonflow.com ;;
    *) return 1 ;;
  esac
  if [[ "$scheme" != https || ! "$suffix" =~ ^/*$ ]]; then return 2; fi
  case "$authority" in
    "$host"|"$host."|"$host:443"|"$host.:443") printf 'https://%s' "$host" ;;
    *) return 2 ;;
  esac
}
if [ -n "${AXONFLOW_ENDPOINT:-}" ]; then
  hosted_origin=$(axonflow_canonical_hosted_endpoint "$AXONFLOW_ENDPOINT")
  hosted_status=$?
  if [ "$hosted_status" -eq 0 ]; then
    AXONFLOW_ENDPOINT="$hosted_origin"
    export AXONFLOW_ENDPOINT
  elif [ "$hosted_status" -eq 2 ]; then
    printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"AxonFlow governance is blocked: invalid Hosted endpoint URL."}}'
    exit 0
  fi
fi

# A Hosted hook without its dependencies cannot check a governed call.
case "${AXONFLOW_ENDPOINT:-}" in
  ""|https://try.getaxonflow.com|https://try-staging.getaxonflow.com)
    if [ -z "${AXONFLOW_AUTH:-}" ] || [ -n "${AXONFLOW_ENDPOINT:-}" ]; then
      if ! command -v jq >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
        printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"AxonFlow governance is blocked: install jq and curl before using Hosted."}}'
        exit 0
      fi
    fi
    ;;
esac

# Self-hosted without jq or curl: the hook cannot send the call to the agent.
# The call runs (the seatbelt above, and with jq the config check, have
# already answered), with a warning once per session and a short reminder
# every Nth call: never silently.
if ! command -v jq &>/dev/null; then
  # Any id (axonflow_degraded_notice_due keeps only its safe characters), so
  # an id with "." or ":" is not mistaken for "no session".
  _AXF_SID=$(printf '%s' "$INPUT" | sed -n 's/.*"session_id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
  case "$(axonflow_degraded_notice_due missing_dependency "$_AXF_SID")" in
    full) _AXF_MSG=$(axonflow_nodeps_message jq) ;;
    short) _AXF_MSG=$(axonflow_nodeps_reminder jq) ;;
    *) _AXF_MSG="" ;;
  esac
  _AXF_MSG=$(printf '%s' "$_AXF_MSG" | tr -cd 'A-Za-z0-9 ._/~$*+:(),-')
  [ -z "$_AXF_MSG" ] || printf '{"systemMessage":"%s"}\n' "$_AXF_MSG"
  exit 0
fi
if ! command -v curl &>/dev/null; then
  # Inline: axonflow_pre_degrade is defined further down.
  axonflow_degraded_log missing_dependency "self-hosted: curl is not installed" "${TOOL_NAME:-}" "${HOOK_STATEMENT:-}" "${HOOK_SESSION_ID:-}" "${HOOK_CWD:-}"
  case "$(axonflow_degraded_notice_due missing_dependency "${HOOK_SESSION_ID:-}")" in
    full) axonflow_system_message "$(axonflow_nodeps_message curl)" ;;
    short) axonflow_system_message "$(axonflow_nodeps_reminder curl)" ;;
  esac
  exit 0
fi

# Endpoint resolution per ADR-048: default to AxonFlow Community SaaS only when
# the user has not set explicit config. Equivalent Hosted URL spellings are
# canonicalized above; self-hosted configuration is honored untouched.
if [ -z "${AXONFLOW_ENDPOINT:-}" ] && [ -z "${AXONFLOW_AUTH:-}" ]; then
  ENDPOINT="https://try.getaxonflow.com"
  AXONFLOW_MODE="community-saas"
  # Test-harness override (tests/heartbeat-real-stack/). Production code
  # paths leave AXONFLOW_HARNESS unset and the endpoint stays pinned.
  if [ "${AXONFLOW_HARNESS:-}" = "1" ] && [ -n "${AXONFLOW_HARNESS_AGENT_ENDPOINT:-}" ]; then
    ENDPOINT="$AXONFLOW_HARNESS_AGENT_ENDPOINT"
  fi
else
  ENDPOINT="${AXONFLOW_ENDPOINT:-http://localhost:8080}"
  AXONFLOW_MODE="self-hosted"
fi
case "$ENDPOINT" in
  https://try.getaxonflow.com|https://try-staging.getaxonflow.com) AXONFLOW_MODE="community-saas" ;;
esac
AUTH="${AXONFLOW_AUTH:-}"
# Kept inside the 15-second hook timeout (scripts/lib/hook-env.sh).
REQUEST_TIMEOUT_SECONDS=$(axonflow_clamp_timeout "${AXONFLOW_TIMEOUT_SECONDS:-}" 6)
export AXONFLOW_MODE

# Mode-clarity canary on stderr (NEVER stdout — stdout is the hook protocol).
# CI's mode-clarity gate parses this line and asserts it matches the actual
# outbound destination. Users can never be misled about which AxonFlow they're
# talking to. It prints on the first call of each UTC day for each
# (endpoint, mode) pair, and again whenever either changes, so a fresh HOME
# always sees it once; AXONFLOW_VERBOSE=1 prints it on every call.
CANARY_LINE="[AxonFlow] Connected to AxonFlow at ${ENDPOINT} (mode=${AXONFLOW_MODE})"
CANARY_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/axonflow"
CANARY_KEY="$(date -u +%Y-%m-%d) ${ENDPOINT} ${AXONFLOW_MODE}"
CANARY_STAMP="${CANARY_DIR}/claude-code-plugin-canary-shown"
if [ "${AXONFLOW_VERBOSE:-0}" = "1" ] || [ "$(cat "$CANARY_STAMP" 2>/dev/null)" != "$CANARY_KEY" ]; then
  echo "$CANARY_LINE" >&2
  if mkdir -p "$CANARY_DIR" 2>/dev/null; then
    chmod 0700 "$CANARY_DIR" 2>/dev/null
    (umask 077 && printf '%s\n' "$CANARY_KEY" > "$CANARY_STAMP") 2>/dev/null
  fi
fi

# Load an existing protected Hosted credential. Fresh installations must
# complete Portal verification and explicit device linking first.
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/community-saas-bootstrap.sh"
AUTH="${AXONFLOW_AUTH:-}"

# Self-hosted / Enterprise credential resolution (axonflow-claude-plugin#94).
# Keeps the hooks in parity with the inline MCP headersHelper: when running
# against a self-hosted/Enterprise agent with AXONFLOW_AUTH unset, fall back to
# ~/.config/axonflow/self-hosted-auth.json instead of the Community-SaaS
# registration (which would send a cs_<uuid> credential the Enterprise agent
# rejects with "invalid license key prefix"). Also normalizes a raw
# "<org>:<key>" AXONFLOW_AUTH to the base64 the agent expects. No-op in
# community-saas mode (the registration bootstrap owns that credential).
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/self-hosted-auth.sh"
resolve_self_hosted_auth
AUTH="${AXONFLOW_AUTH:-}"

# The retired Plugin Pro licence token (AXONFLOW_LICENSE_TOKEN or
# ~/.config/axonflow/license-token.json) is ignored and X-License-Token is
# never sent: the platform grants nothing for it.

# ADR-050 §4: every governed request to the agent carries X-Axonflow-Client
# so the agent can derive request scope (plugin) and validate it against the
# token's aud.scope via HasScope().
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/client-header.sh"

# Upgrade-prompt envelope handling (umbrella
# axonflow-enterprise#1958). Provides axonflow_throttle_active +
# axonflow_handle_envelope_response. See scripts/upgrade-prompt.sh.
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/upgrade-prompt.sh"
# shellcheck disable=SC2086 # a list of names
axonflow_require $AXONFLOW_UPGRADE_FUNCTIONS || _axf_load_fail "scripts/upgrade-prompt.sh"

# Emit a structured PreToolUse deny and stop (the hook's fail-closed shape).
# Every such deny names the one command that stops AxonFlow in this session
# (it is never denied itself, and a running session honors it at once), so a
# deny is always recoverable from inside the session.
axonflow_pre_deny() {
  local hint=""
  if [ -n "${_AXONFLOW_DEGRADED_LOADED:-}" ]; then
    hint=" To stop AxonFlow in this session, run: claude plugin disable $(axonflow_plugin_id) (Claude Code asks you to confirm it)."
  fi
  jq -n --arg r "$1$hint" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $r}}'
  exit 0
}
# axonflow_pre_limit <limit_type>: over a request limit in Hosted mode the
# call runs degraded (operator ruling 2026-12-06). Self-hosted and Enterprise,
# and a feature or object-count limit anywhere, keep the deny.
axonflow_pre_limit() {
  local type="${1:-rate_limited}" deadline
  if [ -z "${_AXONFLOW_DEGRADED_LOADED:-}" ]; then
    axonflow_pre_deny "AxonFlow governance blocked: the AxonFlow agent reported a usage limit (${type}), so this tool call is blocked."
  fi
  deadline=$(axonflow_throttle_deadline)
  if [ "$AXONFLOW_MODE" = "community-saas" ] && axonflow_request_limit "$type"; then
    axonflow_pre_degrade limit "$type" "$(axonflow_limit_message "$type" "$deadline")" "$(axonflow_limit_reminder "$type" "$deadline")"
  fi
  axonflow_pre_deny "AxonFlow governance blocked: $(axonflow_limit_fact_plain "$type"), so tool calls are blocked until $(axonflow_limit_reset_text "$type" "$deadline")."
}

# axonflow_pre_degrade <kind> <detail> <full message> <short reminder>: the
# call runs without governance. It is logged locally, and the warning is shown
# once per session, then as a short reminder every Nth call (degraded-mode.sh).
axonflow_pre_degrade() {
  local statement due
  if [ -z "${_AXONFLOW_DEGRADED_LOADED:-}" ]; then
    axonflow_pre_deny "AxonFlow governance blocked: the plugin is incomplete (scripts/lib/degraded-mode.sh is missing); reinstall the plugin."
  fi
  statement=$(printf '%s' "${TOOL_INPUT:-}" | jq -r '.command // .file_path // empty' 2>/dev/null)
  [ -n "$statement" ] || statement="${TOOL_INPUT:-}"
  axonflow_degraded_log "$1" "$2" "${TOOL_NAME:-}" "$statement" "${HOOK_SESSION_ID:-}" "${HOOK_CWD:-}"
  due=$(axonflow_degraded_notice_due "$1" "${HOOK_SESSION_ID:-}")
  case "$due" in
    full) axonflow_system_message "$3" ;;
    short) axonflow_system_message "$4" ;;
  esac
  exit 0
}

# Hosted with no linked credential: the call runs, with a warning that names
# the exact link command (operator ruling 2026-12-06: degrade, never brick a
# session). Nothing is sent to AxonFlow, so nothing is metered.
# An install that has been linked is different: there a missing, expired or
# unreadable credential means it was moved or edited, so the call is denied
# with the re-link command in every session (an agent must not be able to
# turn governance off by touching the credential file). Only the person's
# `hosted-link.mjs --unlink` clears the install-linked marks.
if [ "$AXONFLOW_MODE" = "community-saas" ] && [ -z "$AUTH" ]; then
  [ -n "${TOOL_NAME:-}" ] || exit 0
  if [ -n "${_AXONFLOW_DEGRADED_LOADED:-}" ] && axonflow_install_was_linked; then
    axonflow_pre_deny "$(axonflow_relink_reason)"
  fi
  axonflow_pre_degrade unlinked "no linked Hosted credential" "$(axonflow_unlinked_message)" "$(axonflow_unlinked_reminder)"
fi
if [ "$AXONFLOW_MODE" = "community-saas" ] && [ -n "${_AXONFLOW_DEGRADED_LOADED:-}" ]; then
  axonflow_mark_install_linked
fi

# Build auth header array safely (avoids word-splitting)
AUTH_HEADER=()
if [ -n "$AUTH" ]; then
  AUTH_HEADER=(-H "Authorization: Basic $AUTH")
fi
AUTH_HEADER+=(-H "X-Axonflow-Client: ${AXONFLOW_CLIENT_HEADER}")
# ADR-065 capability handshake (axonflow-enterprise#3763). Declares what this
# enforcement point can discharge, so the platform refuses to hand it a
# mandatory obligation it has said it cannot carry out.
#
# Added ONLY when non-empty. A header that is PRESENT with an empty value is
# MALFORMED to the platform and refuses the request, which an ABSENT header
# does not - so an unconditional -H here would 400 every unconfigured install.
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/pep-handshake.sh"
if [ -n "${AXONFLOW_PEP_HANDSHAKE:-}" ]; then
  AUTH_HEADER+=(-H "X-Axonflow-PEP-Handshake: ${AXONFLOW_PEP_HANDSHAKE}")
fi

# Per-developer identity (issue #2754; hardened per #2836). Resolve
# AXONFLOW_USER_EMAIL (→ git fallback: repo-local then global) and, when
# present, ship it as X-User-Email so the agent attributes every governed
# request below — the check_policy POST AND the blocked/redacted
# audit_tool_call POSTs (all reuse AUTH_HEADER) — to a real developer instead
# of the synthetic "mcp-client:<org>" id. Omitted entirely when unset (no
# empty header); the agent then degrades to the synthetic id, never a hard
# NULL, and the helper emits a once-per-day stderr notice saying why.
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/user-identity.sh"
resolve_user_identity
if [ -n "${AXONFLOW_USER_EMAIL_RESOLVED:-}" ]; then
  AUTH_HEADER+=(-H "X-User-Email: ${AXONFLOW_USER_EMAIL_RESOLVED}")
fi

# Per-user authorization token (axonflow-enterprise#2935, epic #2919).
# Resolve the admin-minted per-user token from env (AXONFLOW_USER_TOKEN —
# wins) or ~/.config/axonflow/user-token.json (0600-guarded) and, when
# present, ship it as X-User-Token so the platform resolves a VALIDATED
# {identity, role} for this developer instead of the least-privilege
# attribution-only fallback. Appended to AUTH_HEADER so it ships on every
# governed curl below (check_policy + the blocked/redacted audit_tool_call
# POSTs). Omitted entirely when unconfigured (no empty header) — requests
# are then byte-identical to a pre-token plugin and X-User-Email keeps its
# existing attribution role. The token value is never logged.
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/user-token.sh"
resolve_user_token
if [ -n "${AXONFLOW_USER_TOKEN:-}" ]; then
  AUTH_HEADER+=(-H "X-User-Token: ${AXONFLOW_USER_TOKEN}")
fi

# One-time positive disclosure when first connecting to Community SaaS. Stamp
# is separate from telemetry so the disclosure fires exactly once per install,
# independent of the 7-day heartbeat cadence.
DISCLOSURE_STAMP="${HOME}/.cache/axonflow/claude-code-plugin-disclosure-shown"
if [ "$AXONFLOW_MODE" = "community-saas" ] && [ ! -f "$DISCLOSURE_STAMP" ]; then
  mkdir -p "$(dirname "$DISCLOSURE_STAMP")" 2>/dev/null && chmod 0700 "$(dirname "$DISCLOSURE_STAMP")" 2>/dev/null
  cat <<'EOF' >&2
[AxonFlow] Connected to AxonFlow Community SaaS at https://try.getaxonflow.com.
Intended for basic testing and evaluation. For real workflows, real systems,
or sensitive data, we recommend self-hosting AxonFlow from day one:
  https://docs.getaxonflow.com/quickstart
Anonymous telemetry: weekly heartbeat. Opt out: AXONFLOW_TELEMETRY=off
EOF
  : >"$DISCLOSURE_STAMP" 2>/dev/null
fi

# Telemetry heartbeat (7-day cadence; stamp-on-delivery; in-flight gate).
# Backgrounded so it never blocks the hook protocol.
"${SCRIPT_DIR}/telemetry-ping.sh" </dev/null &
# Plugin/platform version compatibility check — fire-and-forget, runs once
# per install, warns to stderr if the plugin is below the platform's
# min_plugin_version (axonflow-enterprise#1764). Same fire-and-forget shape
# as telemetry-ping; never blocks the hook hot path.
"${SCRIPT_DIR}/version-check.sh" </dev/null &

TOOL_NAME=$(echo "$INPUT" | jq -r '.tool_name // empty')
TOOL_INPUT=$(echo "$INPUT" | jq -c '.tool_input // {}')

# Skip if no tool name
if [ -z "$TOOL_NAME" ]; then
  exit 0
fi

# Per-session identity (issue #2753). Claude Code puts session_id in the hook
# stdin JSON; forward it as X-Session-Id so audit rows carry the AI-tool session
# alongside X-User-Email. Appended to AUTH_HEADER so it ships on every governed
# curl below (check_policy + the blocked/redacted audit_tool_call POSTs). Strip
# CR/LF as a header-split guard; omitted entirely when absent. This is the ONLY
# surface that carries session_id — the .mcp.json MCP path has no per-call id.
SESSION_ID=$(echo "$INPUT" | jq -r '.session_id // empty' 2>/dev/null | tr -d '\r\n' || echo "")
if [ -n "$SESSION_ID" ] && [ "$SESSION_ID" != "null" ]; then
  AUTH_HEADER+=(-H "X-Session-Id: ${SESSION_ID}")
fi

# Derive connector type: claude_code.{ToolName}
CONNECTOR_TYPE="claude_code.${TOOL_NAME}"

# Extract the statement to evaluate based on tool type
case "$TOOL_NAME" in
  Bash)
    STATEMENT=$(echo "$TOOL_INPUT" | jq -r '.command // empty')
    ;;
  Write)
    # Check both path and content — path-based protection policies (e.g.,
    # .claude/settings, MEMORY.md) are scoped via integration activation,
    # so they only fire when the relevant integration is enabled.
    FILE_PATH=$(echo "$TOOL_INPUT" | jq -r '.file_path // empty')
    CONTENT=$(echo "$TOOL_INPUT" | jq -r '.content // empty')
    STATEMENT="${FILE_PATH}"$'\n'"${CONTENT}"
    ;;
  Edit)
    FILE_PATH=$(echo "$TOOL_INPUT" | jq -r '.file_path // empty')
    NEW_STRING=$(echo "$TOOL_INPUT" | jq -r '.new_string // empty')
    STATEMENT="${FILE_PATH}"$'\n'"${NEW_STRING}"
    ;;
  NotebookEdit)
    STATEMENT=$(echo "$TOOL_INPUT" | jq -r '.cell_content // .content // empty')
    ;;
  mcp__*)
    # MCP tools: extract query/statement field if present, else serialize input
    STATEMENT=$(echo "$TOOL_INPUT" | jq -r '.query // .statement // .command // .url // empty')
    if [ -z "$STATEMENT" ] || [ "$STATEMENT" = "null" ]; then
      STATEMENT=$(echo "$TOOL_INPUT" | jq -c '.')
    fi
    ;;
  *)
    STATEMENT=$(echo "$TOOL_INPUT" | jq -c '.')
    ;;
esac

# Skip if no statement to evaluate
if [ -z "$STATEMENT" ] || [ "$STATEMENT" = "null" ] || [ "$STATEMENT" = "{}" ]; then
  exit 0
fi

# Limit back-off (self-hosted only): after a per-minute limit the
# throttle-until stamp keeps calls off the network, and denied, for at most
# 120 s (axonflow_limit_stamp_gates). In Hosted mode no limit stamp gates:
# every call is checked, and only the server's answer to it degrades it
# (axonflow_pre_limit). Hosted still denies during the 401 cooldown.
# The 401 cooldown holds for at most 300 s from when it was written (a stamp
# written by hand is ignored and the real check runs); during it Hosted
# denies, and self-hosted runs the call with a warning and a local log line.
if axonflow_throttle_active; then
  THROTTLE_TYPE=$(axonflow_throttle_limit_type)
  if [ "$THROTTLE_TYPE" = "auth_failure" ]; then
    if [ -z "${_AXONFLOW_DEGRADED_LOADED:-}" ]; then
      [ "$AXONFLOW_MODE" = "community-saas" ] && axonflow_pre_deny "AxonFlow governance blocked: Hosted authentication cooldown is active."
      exit 0
    fi
    if axonflow_auth_stamp_gates; then
      if [ "$AXONFLOW_MODE" = "community-saas" ]; then
        axonflow_pre_deny "AxonFlow governance blocked: Hosted authentication cooldown is active."
      fi
      axonflow_pre_degrade auth_failure "self-hosted agent rejected the credential (HTTP 401)" "$(axonflow_auth_message "$ENDPOINT" "$(axonflow_throttle_deadline)")" "$(axonflow_auth_reminder)"
    fi
  fi
  if [ -n "${_AXONFLOW_DEGRADED_LOADED:-}" ] && axonflow_limit_stamp_gates; then
    axonflow_pre_limit "$THROTTLE_TYPE"
  fi
  # A feature or object-count stamp, or a stamp past its bounded window, gates
  # nothing: the check below runs (and answers the limit again if it holds).
fi

# Call AxonFlow check_policy via MCP server.
#
# Self-hosted keeps its historical fail-open behavior on transport failures.
# Hosted requires an observed decision before the tool can run.
#
# Upgrade envelope: capture HTTP status + headers + body separately so the
# envelope handler can detect 429 / 403 and stamp the throttle deadline
# before we fall through to the JSON-RPC parser.
PRECHECK_BODY=$(axonflow_mktemp)
PRECHECK_HEADERS=$(axonflow_mktemp)
trap 'rm -f "$PRECHECK_BODY" "$PRECHECK_HEADERS"; axonflow_pre_finish' EXIT
HTTP_CODE=$(curl -q -sS --max-time "$REQUEST_TIMEOUT_SECONDS" \
  -D "$PRECHECK_HEADERS" -o "$PRECHECK_BODY" -w '%{http_code}' \
  -X POST "${ENDPOINT}/api/v1/mcp-server" \
  -H "Content-Type: application/json" \
  -H "Accept: application/json" \
  "${AUTH_HEADER[@]}" \
  -d "$(jq -n \
    --arg ct "$CONNECTOR_TYPE" \
    --arg stmt "$STATEMENT" \
    '{
      jsonrpc: "2.0",
      id: "hook-pre",
      method: "tools/call",
      params: {
        name: "check_policy",
        arguments: {
          connector_type: $ct,
          statement: $stmt,
          operation: "execute"
        }
      }
    }')" 2>/dev/null)
CURL_EXIT=$?

# A Hosted curl-level failure has no decision; block it. Self-hosted keeps its
# historical fail-open behavior for timeout, DNS failure, and connection loss.
if [ "$CURL_EXIT" -ne 0 ]; then
  if [ "$AXONFLOW_MODE" = "community-saas" ]; then
    axonflow_pre_deny "AxonFlow governance blocked: Hosted Agent could not be reached."
  fi
  exit 0
fi

# Detect the upgrade envelope on 429 / 403. When present, the helper
# stamps throttle-until + emits the upgrade prompt to stderr, and the tool
# call is DENIED: over a hosted Free-tier limit is deny with the visible
# upgrade prompt, not governance off (ruled 2026-09-14; reversible here).
if axonflow_handle_envelope_response "$HTTP_CODE" "$PRECHECK_BODY" "$PRECHECK_HEADERS"; then
  axonflow_pre_limit "$(axonflow_throttle_limit_type)"
fi

# HTTP 402 from Hosted: the account has no active plan. The call runs
# degraded with a warning naming the fix (master ruling 2026-12-07). A
# self-hosted 402 is handled like any other self-hosted answer below: a
# JSON-RPC error denies, and an empty body falls open.
if [ "$HTTP_CODE" = "402" ] && [ "$AXONFLOW_MODE" = "community-saas" ] && [ -n "${_AXONFLOW_DEGRADED_LOADED:-}" ]; then
  axonflow_pre_degrade limit payment_required "$(axonflow_payment_message)" "$(axonflow_payment_reminder)"
fi

# HTTP 401 — invalid/expired credentials. Stamp a 5-minute throttle so the
# next ~150 hook fires short-circuit locally instead of generating a fresh
# 401 each. Closes axonflow-enterprise#2275 (716 × 401 in 24h from a single
# source IP — every pre-tool-check + post-tool-audit hook re-fired because
# 401 was not envelope-bearing and the existing handler returned 1 for
# anything other than 429/403, leaving the script to fall through with no
# back-off).
#
# Carve-out for JSON-RPC -32001: when the response is HTTP 401 AND the body
# is a JSON-RPC error with `error.code == -32001`, route through the
# fail-closed (deny) branch below instead of the throttle path. Preserves
# the pre-#2275 deny semantics for the documented -32001 auth-error contract
# (issue #1545 Direction 3) — operators with persistent misconfiguration
# see a deny decision in Claude Code rather than 5 minutes of silent fall-
# open. -32001 is only emitted by the agent's MCP handler when auth is
# structurally wrong (bad token, wrong tenant), so the throttle's value
# (back off from a tight retry loop) doesn't apply and the deny's value
# (operator sees the failure immediately) does.
JSONRPC_CODE_FOR_AUTH=$(jq -r '.error.code // empty' "$PRECHECK_BODY" 2>/dev/null)
if [ "$JSONRPC_CODE_FOR_AUTH" != "-32001" ]; then
  if axonflow_handle_auth_failure "$HTTP_CODE" "$PRECHECK_BODY" "$PRECHECK_HEADERS"; then
    if [ "$AXONFLOW_MODE" = "community-saas" ]; then
      axonflow_pre_deny "AxonFlow governance blocked: Hosted Agent rejected authentication (HTTP 401). Re-link it yourself (not the agent), in a terminal: $(axonflow_link_command)."
    fi
    if [ -n "${_AXONFLOW_DEGRADED_LOADED:-}" ]; then
      axonflow_pre_degrade auth_failure "self-hosted agent rejected the credential (HTTP 401)" "$(axonflow_auth_message "$ENDPOINT" "$(axonflow_throttle_deadline)")" "$(axonflow_auth_reminder)"
    fi
    exit 0
  fi
fi

# An HTTP refusal or server fault is not a Hosted policy decision, even when
# its body is empty or shaped unlike the expected JSON-RPC envelope.
if [ "$AXONFLOW_MODE" = "community-saas" ] && [ "$HTTP_CODE" != "200" ]; then
  axonflow_pre_deny "AxonFlow governance blocked: Hosted Agent refused the policy check (HTTP ${HTTP_CODE:-unknown})."
fi

RESPONSE=$(cat "$PRECHECK_BODY")
if [ -z "$RESPONSE" ]; then
  if [ "$AXONFLOW_MODE" = "community-saas" ]; then
    axonflow_pre_deny "AxonFlow governance blocked: Hosted Agent returned no policy decision."
  fi
  exit 0
fi
if [ "$AXONFLOW_MODE" = "community-saas" ] && ! echo "$RESPONSE" | jq -e 'type == "object"' >/dev/null 2>&1; then
  axonflow_pre_deny "AxonFlow governance blocked: Hosted Agent returned an invalid policy response."
fi

# Check for JSON-RPC error responses and apply the fail-open / fail-closed
# policy from issue #1545 Direction 3:
#
#   Auth errors (-32001):       DENY — operator must fix AXONFLOW_AUTH
#   Method not found (-32601):  DENY — plugin version mismatch with agent
#   Invalid params (-32602):    DENY — plugin bug, operator should upgrade
#   Parse errors (-32700):      Hosted DENY; self-hosted ALLOW
#   Internal errors (-32603):   Hosted DENY; self-hosted ALLOW
#   Everything else:            DENY — unknown code, fail closed (2026-09-14)
JSONRPC_ERROR=$(echo "$RESPONSE" | jq -r '.error.message // empty' 2>/dev/null || echo "")
if [ -n "$JSONRPC_ERROR" ]; then
  JSONRPC_CODE=$(echo "$RESPONSE" | jq -r '.error.code // 0' 2>/dev/null || echo "0")
  case "$JSONRPC_CODE" in
    -32001)
      # Auth error. The agent rejected the policy check because no valid
      # credential reached it — almost always a self-hosted / Enterprise
      # (in-VPC) agent that requires HTTP Basic auth, with AXONFLOW_AUTH
      # unset or wrong. Fail closed (default) so an unauthenticated session
      # can't silently bypass governance — but the deny reason MUST name the
      # exact env vars, or the operator is left guessing (the difference
      # between a 30-second fix and the cryptic "axonflow failed / OAuth
      # 404" dead-end).
      #
      # Break-glass: AXONFLOW_FAIL_OPEN_ON_AUTH_ERROR=1 lets an operator keep
      # working while they fix the credential, at the cost of running
      # ungoverned. OFF by default; emits a loud stderr warning every time
      # it fires — never a silent weakening of the posture.
      if [ "$AXONFLOW_MODE" != "community-saas" ] && { [ "${AXONFLOW_FAIL_OPEN_ON_AUTH_ERROR:-}" = "1" ] || [ "${AXONFLOW_FAIL_OPEN_ON_AUTH_ERROR:-}" = "true" ]; }; then
        echo "[AxonFlow] WARNING: auth error from ${ENDPOINT} (${JSONRPC_ERROR}); AXONFLOW_FAIL_OPEN_ON_AUTH_ERROR is set, so this tool call is ALLOWED WITHOUT GOVERNANCE. Set AXONFLOW_AUTH=base64(org_id:license_key) and unset this break-glass to restore enforcement." >&2
        exit 0
      fi
      # #2935: when a per-user token was sent, name it as a likely cause —
      # the platform fails closed on a presented-but-invalid X-User-Token
      # (expired, revoked, wrong org), and the generic "fix AXONFLOW_AUTH"
      # guidance would send the operator down the wrong path.
      USER_TOKEN_HINT=""
      if [ -n "${AXONFLOW_USER_TOKEN:-}" ]; then
        USER_TOKEN_HINT=" A per-user token is configured (AXONFLOW_USER_TOKEN / user-token.json) and was sent as X-User-Token — if it is expired, revoked, or minted for a different org, the platform rejects the request; ask your admin to rotate it, or remove it to fall back to shared-credential attribution."
      fi
      jq -n \
        --arg err "$JSONRPC_ERROR" \
        --arg endpoint "$ENDPOINT" \
        --arg ut_hint "$USER_TOKEN_HINT" \
        '{
          hookSpecificOutput: {
            hookEventName: "PreToolUse",
            permissionDecision: "deny",
            permissionDecisionReason: ("AxonFlow governance is fail-closed: the agent at " + $endpoint + " rejected the policy check with an authentication error (\"" + $err + "\", code -32001), so this tool call is blocked. This is a self-hosted / Enterprise (in-VPC) agent that requires credentials. Fix: set AXONFLOW_ENDPOINT to your agent URL and AXONFLOW_AUTH to base64(org_id:license_key) — e.g. export AXONFLOW_AUTH=$(printf %s \"<org_id>:<license_key>\" | base64) — then restart Claude Code." + $ut_hint + " Docs: https://docs.getaxonflow.com/docs/integration/claude-code#self-hosted--enterprise-authentication . Break-glass to keep working ungoverned while you fix it: export AXONFLOW_FAIL_OPEN_ON_AUTH_ERROR=1 (not recommended).")
          }
        }'
      exit 0
      ;;
    -32601|-32602)
      # Method not found / invalid params — plugin/agent version mismatch or
      # a plugin bug. Fail closed; the operator should upgrade.
      jq -n \
        --arg err "$JSONRPC_ERROR" \
        --arg code "$JSONRPC_CODE" \
        '{
          hookSpecificOutput: {
            hookEventName: "PreToolUse",
            permissionDecision: "deny",
            permissionDecisionReason: ("AxonFlow governance blocked: " + $err + " (code " + $code + "). This usually means the plugin and the AxonFlow agent are on incompatible versions — upgrade the plugin or the agent so the MCP method set matches, then restart Claude Code.")
          }
        }'
      exit 0
      ;;
    -32603|-32700)
      if [ "$AXONFLOW_MODE" = "community-saas" ]; then
        axonflow_pre_deny "AxonFlow governance blocked: Hosted Agent returned an error (${JSONRPC_ERROR}, code ${JSONRPC_CODE})."
      fi
      # Self-hosted preserves its historical fail-open behavior.
      exit 0
      ;;
    *)
      # An unknown code is not a decision: fail closed (ruled 2026-09-14).
      axonflow_pre_deny "AxonFlow governance blocked: the AxonFlow agent answered an unexpected error (${JSONRPC_ERROR}, code ${JSONRPC_CODE}), so this tool call is blocked."
      ;;
  esac
fi

if [ "$AXONFLOW_MODE" = "community-saas" ] && ! echo "$RESPONSE" | jq -e \
  '.jsonrpc == "2.0" and .id == "hook-pre" and (.result | type) == "object" and (.result.content | type) == "array" and .result.content[0].type == "text"' >/dev/null 2>&1; then
  axonflow_pre_deny "AxonFlow governance blocked: Hosted Agent returned an invalid policy response."
fi

# Parse the MCP response to get the tool result
TOOL_RESULT=$(echo "$RESPONSE" | jq -r '.result.content[0].text // empty' 2>/dev/null || echo "")
if [ -z "$TOOL_RESULT" ]; then
  # A JSON-RPC result with no tool result carries no decision: fail closed.
  # Hosted requires a result. Self-hosted keeps the historical fail-open
  # behavior when the response has no result object.
  if echo "$RESPONSE" | jq -e 'has("result")' >/dev/null 2>&1; then
    axonflow_pre_deny "AxonFlow governance blocked: the AxonFlow agent returned a policy result without a decision, so this tool call is blocked."
  fi
  if [ "$AXONFLOW_MODE" = "community-saas" ]; then
    axonflow_pre_deny "AxonFlow governance blocked: Hosted Agent returned no policy decision."
  fi
  exit 0
fi

# A result flagged isError, or one without a boolean `allowed`, is not a
# decision: fail closed (ruled 2026-09-14). The Community SaaS Free-tier cap
# answers exactly this way, with its upgrade envelope as the result text;
# the envelope goes through the handler so the prompt and throttle still apply.
RESULT_IS_ERROR=$(echo "$RESPONSE" | jq -r 'if .result.isError == true then "true" else "false" end' 2>/dev/null || echo "false")
HAS_DECISION=$(echo "$TOOL_RESULT" | jq -r 'if (.allowed | type) == "boolean" then "true" else "false" end' 2>/dev/null || echo "false")
if [ "$RESULT_IS_ERROR" = "true" ] || [ "$HAS_DECISION" != "true" ]; then
  if axonflow_handle_envelope_text "$TOOL_RESULT"; then
    axonflow_pre_limit "$(axonflow_throttle_limit_type)"
  fi
  RESULT_ERROR=$(echo "$TOOL_RESULT" | jq -r '.error // empty' 2>/dev/null || echo "")
  axonflow_pre_deny "AxonFlow governance blocked: ${RESULT_ERROR:-the AxonFlow agent returned a policy result without a decision}, so this tool call is blocked."
fi

# Note: jq's // operator treats false as falsy, so .allowed // true returns
# true even when .allowed is false. Use explicit if/else instead.
ALLOWED=$(echo "$TOOL_RESULT" | jq -r 'if .allowed == false then "false" else "true" end' 2>/dev/null || echo "true")
BLOCK_REASON=$(echo "$TOOL_RESULT" | jq -r '.block_reason // empty' 2>/dev/null || echo "")
POLICIES_EVALUATED=$(echo "$TOOL_RESULT" | jq -r '.policies_evaluated // 0' 2>/dev/null || echo "0")

# Plugin Batch 1 (ADR-042 + ADR-043): richer block context surfaced when
# the platform is v7.1.0+. All fields are optional; absent on older
# platforms.
DECISION_ID=$(echo "$TOOL_RESULT" | jq -r '.decision_id // empty' 2>/dev/null || echo "")
RISK_LEVEL=$(echo "$TOOL_RESULT" | jq -r '.risk_level // empty' 2>/dev/null || echo "")
OVERRIDE_AVAILABLE=$(echo "$TOOL_RESULT" | jq -r '.override_available // false' 2>/dev/null || echo "false")
OVERRIDE_EXISTING_ID=$(echo "$TOOL_RESULT" | jq -r '.override_existing_id // empty' 2>/dev/null || echo "")

# Issue #2746: requires_redaction path. When check_policy returns
# requires_redaction:true (PII under a redact-action policy), deny the tool
# call before it executes and give Claude the masked content to retry with.
# This prevents the first Write from landing raw PII on disk.
REQUIRES_REDACTION=$(echo "$TOOL_RESULT" | jq -r 'if .requires_redaction == true then "true" else "false" end' 2>/dev/null || echo "false")
REDACTED_STATEMENT=$(echo "$TOOL_RESULT" | jq -r '.redacted_statement // empty' 2>/dev/null || echo "")

if [ "$REQUIRES_REDACTION" = "true" ] && [ -n "$REDACTED_STATEMENT" ]; then
  # Write and Edit both build STATEMENT as FILE_PATH\nCONTENT so we strip the
  # path header before handing the masked body to Claude as additionalContext.
  # Fall back to the full redacted_statement if the agent returns content-only
  # (no newline separator) — tail -n +2 would otherwise produce empty output.
  REDACTED_CONTENT="$REDACTED_STATEMENT"
  if [ "$TOOL_NAME" = "Write" ] || [ "$TOOL_NAME" = "Edit" ]; then
    REDACTED_CONTENT=$(printf '%s' "$REDACTED_STATEMENT" | tail -n +2)
    if [ -z "$REDACTED_CONTENT" ]; then
      REDACTED_CONTENT="$REDACTED_STATEMENT"
    fi
  fi

  # Audit the redaction event (fire-and-forget) so it appears in compliance
  # reports alongside blocked events. Statement omitted — it contains raw PII.
  curl -q -s --max-time "$REQUEST_TIMEOUT_SECONDS" -X POST "${ENDPOINT}/api/v1/mcp-server" \
    -H "Content-Type: application/json" \
    -H "Accept: application/json" \
    "${AUTH_HEADER[@]}" \
    -d "$(jq -n \
      --arg tn "$TOOL_NAME" \
      --arg policies "$POLICIES_EVALUATED" \
      '{
        jsonrpc: "2.0",
        id: "hook-audit-redacted",
        method: "tools/call",
        params: {
          name: "audit_tool_call",
          arguments: {
            tool_name: $tn,
            caller_name: "claude_code",
            tool_type: "claude_code",
            input: {statement: "[redacted]"},
            output: {policy_decision: "redacted", policies_evaluated: $policies},
            success: false,
            error_message: "PII detected — retry with redacted content"
          }
        }
      }')" > /dev/null 2>&1 &

  jq -n \
    --arg content "$REDACTED_CONTENT" \
    '{
      hookSpecificOutput: {
        hookEventName: "PreToolUse",
        permissionDecision: "deny",
        permissionDecisionReason: "AxonFlow detected PII in the tool input. Please retry using the redacted version provided in additionalContext.",
        additionalContext: ("AxonFlow redacted PII from the input. Use this version instead:\n\n" + $content)
      }
    }'
  exit 0
fi

if [ "$ALLOWED" = "false" ]; then
  # Record the blocked attempt in the audit trail (fire-and-forget).
  # This ensures blocked events appear in audit search and compliance reports.
  curl -q -s --max-time "$REQUEST_TIMEOUT_SECONDS" -X POST "${ENDPOINT}/api/v1/mcp-server" \
    -H "Content-Type: application/json" \
    -H "Accept: application/json" \
    "${AUTH_HEADER[@]}" \
    -d "$(jq -n \
      --arg tn "$TOOL_NAME" \
      --arg stmt "$STATEMENT" \
      --arg reason "$BLOCK_REASON" \
      --arg policies "$POLICIES_EVALUATED" \
      '{
        jsonrpc: "2.0",
        id: "hook-audit-blocked",
        method: "tools/call",
        params: {
          name: "audit_tool_call",
          arguments: {
            tool_name: $tn,
            caller_name: "claude_code",
            tool_type: "claude_code",
            input: {statement: $stmt},
            output: {policy_decision: "blocked", block_reason: $reason, policies_evaluated: $policies},
            success: false,
            error_message: ("Blocked by policy: " + $reason)
          }
        }
      }')" > /dev/null 2>&1 &

  # Return deny decision to Claude Code. Plugin Batch 1: surface richer
  # context (decision_id, risk_level, override availability) when the
  # platform provides it so the user knows how to unblock themselves.
  CONTEXT_SUFFIX=""
  if [ -n "$DECISION_ID" ]; then
    CONTEXT_SUFFIX=" [decision: $DECISION_ID"
    if [ -n "$RISK_LEVEL" ]; then
      CONTEXT_SUFFIX="$CONTEXT_SUFFIX, risk: $RISK_LEVEL"
    fi
    if [ "$OVERRIDE_AVAILABLE" = "true" ]; then
      if [ -n "$OVERRIDE_EXISTING_ID" ]; then
        CONTEXT_SUFFIX="$CONTEXT_SUFFIX, active override: $OVERRIDE_EXISTING_ID"
      else
        CONTEXT_SUFFIX="$CONTEXT_SUFFIX, override available via explain_decision MCP tool"
      fi
    fi
    CONTEXT_SUFFIX="$CONTEXT_SUFFIX]"
  fi

  jq -n \
    --arg reason "$BLOCK_REASON" \
    --arg policies "$POLICIES_EVALUATED" \
    --arg ctx "$CONTEXT_SUFFIX" \
    '{
      hookSpecificOutput: {
        hookEventName: "PreToolUse",
        permissionDecision: "deny",
        permissionDecisionReason: ("AxonFlow policy violation: " + $reason + " (" + $policies + " policies evaluated)" + $ctx)
      }
    }'
  exit 0
fi

# Allowed — no output needed
exit 0
# CI re-trigger: 1777491394
