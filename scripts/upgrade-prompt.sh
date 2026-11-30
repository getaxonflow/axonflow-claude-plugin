#!/usr/bin/env bash
# Upgrade-prompt envelope handling (umbrella getaxonflow/axonflow-enterprise#1958).
#
# Sourceable helpers used by the plugin's hook scripts to:
#   1. Detect the structured upgrade envelope on 429 / 403 responses
#      from the AxonFlow agent.
#   2. Tell the operator on stderr which limit was hit, in the plugin's own
#      words (never the server's upsell wording), plus the Hosted Starter
#      link when the envelope names HostedStarter, with a once-per-day stamp
#      so the message doesn't spam every hook.
#   3. Honor the Retry-After header by stamping a throttle-until file —
#      subsequent invocations short-circuit the network call locally
#      until the deadline passes (matches the deadline carried in the
#      envelope's resets_at). Prevents the silent-retry pattern that
#      generated 581 retries from one IP in 18h pre-envelope.
#
# All output goes to stderr; stdout is reserved for the Claude Code hook
# protocol (any byte on stdout from a non-deny path breaks the parser).
#
# Cache layout (mode 0700):
#   ~/.cache/axonflow/throttle-until                 — epoch deadline file
#   ~/.cache/axonflow/upgrade-prompt-last-shown      — date stamp (YYYY-MM-DD)
#
# Functions exported to callers:
#   axonflow_throttle_active            — exit 0 if throttle deadline still in future
#   axonflow_handle_envelope_response   — args: <http_code> <body_file> <headers_file>
#   axonflow_handle_auth_failure        — args: <http_code> <body_file> <headers_file>
#                                         Detects HTTP 401 and stamps a 5-minute
#                                         throttle. Prevents the auth-storm
#                                         retry loop documented in
#                                         axonflow-enterprise#2275 (716 × 401
#                                         in 24h from a single source IP when
#                                         credentials are expired/invalid).

# Guard against multi-source.
if [ -n "${_AXONFLOW_UPGRADE_PROMPT_LOADED:-}" ]; then
  return 0 2>/dev/null || exit 0
fi
_AXONFLOW_UPGRADE_PROMPT_LOADED=1

_AXONFLOW_CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/axonflow"
_AXONFLOW_THROTTLE_FILE="${_AXONFLOW_CACHE_DIR}/throttle-until"
_AXONFLOW_PROMPT_STAMP="${_AXONFLOW_CACHE_DIR}/upgrade-prompt-last-shown"
# Separate stamp file for the auth-failure (HTTP 401) nudge so a tier-limit
# upgrade prompt earlier in the day doesn't suppress a later credential-
# refresh nudge (and vice versa). They are independent operator concerns;
# co-locating them on the same once-per-day stamp would silently swallow
# whichever fires second. Matches the codex-plugin design and the cursor-
# plugin v1.5.2 follow-up. Regression guard: tests/test-upgrade-prompt.sh
# T13 pre-stamps `upgrade-prompt-last-shown` then asserts the 401 nudge
# still fires.
_AXONFLOW_AUTH_PROMPT_STAMP="${_AXONFLOW_CACHE_DIR}/auth-failure-prompt-last-shown"

_axonflow_ensure_cache_dir() {
  if [ ! -d "$_AXONFLOW_CACHE_DIR" ]; then
    mkdir -p "$_AXONFLOW_CACHE_DIR" 2>/dev/null && chmod 0700 "$_AXONFLOW_CACHE_DIR" 2>/dev/null
  fi
}

# axonflow_throttle_active
#   Returns 0 if a throttle deadline is in effect (current epoch < stamp).
#   Caller should skip outbound governed calls and fall open for this hook.
#   On first hook of a new throttle period the function also re-emits a
#   short stderr nudge so the operator sees they're in the back-off window.
axonflow_throttle_active() {
  if [ ! -f "$_AXONFLOW_THROTTLE_FILE" ]; then
    return 1
  fi
  local until_epoch
  until_epoch=$(awk 'NR==1 {print $1}' "$_AXONFLOW_THROTTLE_FILE" 2>/dev/null)
  if [ -z "$until_epoch" ] || ! [[ "$until_epoch" =~ ^[0-9]+$ ]]; then
    rm -f "$_AXONFLOW_THROTTLE_FILE" 2>/dev/null
    return 1
  fi
  local now
  now=$(date -u +%s)
  if [ "$now" -lt "$until_epoch" ]; then
    return 0
  fi
  # Deadline passed — clear the stamp so the next call goes through normally.
  rm -f "$_AXONFLOW_THROTTLE_FILE" 2>/dev/null
  return 1
}

# _axonflow_should_show_prompt_today
#   Returns 0 if today's date stamp is missing (so we should show the
#   upgrade prompt at most once per UTC day).
_axonflow_should_show_prompt_today() {
  _axonflow_ensure_cache_dir
  local today
  today=$(date -u +%Y-%m-%d)
  if [ -f "$_AXONFLOW_PROMPT_STAMP" ]; then
    local last
    last=$(awk 'NR==1 {print $1}' "$_AXONFLOW_PROMPT_STAMP" 2>/dev/null)
    if [ "$last" = "$today" ]; then
      return 1
    fi
  fi
  echo "$today" >"$_AXONFLOW_PROMPT_STAMP" 2>/dev/null
  return 0
}

# _axonflow_should_show_auth_prompt_today
#   Returns 0 if today's date stamp is missing on the auth-failure prompt
#   (so we show the credential-refresh nudge at most once per UTC day).
#   Kept distinct from the upgrade-prompt stamp so a tier-limit nudge
#   earlier in the day doesn't suppress a later auth-failure nudge (and
#   vice versa) — they're independent operator concerns. Pre-1.5.2 used
#   the shared `_AXONFLOW_PROMPT_STAMP` here, which caused the 401 nudge
#   to be silently swallowed whenever the envelope handler had fired
#   earlier the same day (regression for axonflow-enterprise#2275).
_axonflow_should_show_auth_prompt_today() {
  _axonflow_ensure_cache_dir
  local today
  today=$(date -u +%Y-%m-%d)
  if [ -f "$_AXONFLOW_AUTH_PROMPT_STAMP" ]; then
    local last
    last=$(awk 'NR==1 {print $1}' "$_AXONFLOW_AUTH_PROMPT_STAMP" 2>/dev/null)
    if [ "$last" = "$today" ]; then
      return 1
    fi
  fi
  echo "$today" >"$_AXONFLOW_AUTH_PROMPT_STAMP" 2>/dev/null
  return 0
}

# _axonflow_iso8601_to_epoch <iso8601-string>
#   Converts an RFC 3339 / ISO 8601 timestamp to a UTC epoch.
#   Handles GNU date and BSD date (macOS). Echoes the epoch on success;
#   echoes empty + returns 1 on failure.
_axonflow_iso8601_to_epoch() {
  local ts="$1"
  [ -z "$ts" ] && return 1
  local epoch
  # GNU date
  epoch=$(date -u -d "$ts" +%s 2>/dev/null) && [ -n "$epoch" ] && {
    echo "$epoch"; return 0;
  }
  # BSD date (macOS) — strip 'Z' fractional seconds suffix variations
  local clean="${ts%Z}"
  clean="${clean%.*}"
  epoch=$(date -u -j -f "%Y-%m-%dT%H:%M:%S" "$clean" +%s 2>/dev/null) && [ -n "$epoch" ] && {
    echo "$epoch"; return 0;
  }
  return 1
}

# _axonflow_limit_fact <limit_type> <limit> <resets_at>
#   The plugin's OWN one-line statement of which limit was hit. The server's
#   upgrade.wording is never printed: an older server's copy sells the retired
#   Plugin Pro ("Pro raises this to ..."), and upsell copy is not the plugin's
#   to relay. Only envelope FACTS are used: the limit type, the numeric limit
#   and the reset time, each validated before it is printed.
_axonflow_limit_fact() {
  local limit_type="$1" limit="$2" resets_at="$3" fact
  case "$limit_type" in
    daily_quota)            fact="Daily governed-event limit reached on the Free tier" ;;
    per_minute)             fact="Per-minute request limit reached" ;;
    active_policies)        fact="Active custom policy limit reached on the Free tier" ;;
    hitl_approvals_window)  fact="HITL approval limit reached for the last 7 days" ;;
    feature_pro_only)       fact="This feature is not included in the Free tier" ;;
    decision_list_size)     fact="Recent-decision list limit reached on the Free tier" ;;
    *)                      fact="AxonFlow usage limit reached ($(printf '%s' "$limit_type" | tr -cd 'a-z_' | cut -c1-40))" ;;
  esac
  if [[ "$limit" =~ ^[0-9]{1,9}$ ]]; then
    fact="${fact} (limit ${limit})"
  fi
  fact="${fact}."
  if [[ "$resets_at" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+(Z|[+-][0-9:]+)$ ]]; then
    fact="${fact} Resets at ${resets_at}."
  fi
  printf '%s' "$fact"
}

# _axonflow_is_stripe_url <url>
#   True for a buy.stripe.com link. Older self-hosted servers still send the
#   retired Plugin Pro payment link as buy_url; it no longer issues anything,
#   so the plugin never prints it.
_axonflow_is_stripe_url() {
  case "$1" in
    http://buy.stripe.com*|https://buy.stripe.com*|*://*.buy.stripe.com*) return 0 ;;
  esac
  return 1
}

# axonflow_handle_envelope_response <http_code> <body_file> <headers_file>
#   Detects the structured upgrade envelope on the response and, when
#   present:
#     - Emits the plugin's own limit statement (plus the Hosted Starter link
#       when the envelope names HostedStarter) to stderr, gated by a
#       once-per-day stamp. The server's upgrade.wording is never printed.
#     - Stamps the throttle-until file so subsequent hooks answer locally
#       until the deadline passes (blocking while a hosted Free-tier limit
#       holds; ruled 2026-09-14)
#   Returns 0 if an envelope was detected and handled; 1 otherwise.
axonflow_handle_envelope_response() {
  local http_code="$1"
  local body_file="$2"
  local headers_file="$3"

  if [ -z "$http_code" ] || [ ! -f "$body_file" ]; then
    return 1
  fi

  # Only 429 and 403 carry the V1 envelope. Other statuses (200, 5xx, etc.)
  # are not envelope-bearing and are handled by the caller's existing logic.
  case "$http_code" in
    429|403) ;;
    *) return 1 ;;
  esac

  if ! command -v jq >/dev/null 2>&1; then
    return 1
  fi

  # The envelope can arrive in two shapes:
  #  (a) Direct HTTP body (429 daily-quota path, 403 non-MCP gates):
  #      `{ "error": ..., "limit_type": ..., "tier": ..., "upgrade": {...} }`
  #  (b) JSON-RPC wrapped (403 returned via /api/v1/mcp-server tools/call
  #      gates): `{ "result": { "content": [ {"type":"text","text":"<json>"}],
  #      "isError": true } }` where the text payload is the envelope.
  local limit_type limit buy_url compare_url upgrade_tier resets_at
  local envelope=""
  limit_type=$(jq -r '.limit_type // empty' "$body_file" 2>/dev/null)
  if [ -z "$limit_type" ]; then
    # Try the JSON-RPC wrapped shape.
    local wrapped
    wrapped=$(jq -r '.result.content[0].text // empty' "$body_file" 2>/dev/null)
    if [ -n "$wrapped" ]; then
      limit_type=$(echo "$wrapped" | jq -r '.limit_type // empty' 2>/dev/null)
      envelope="$wrapped"
    fi
  else
    envelope=$(cat "$body_file" 2>/dev/null)
  fi
  if [ -n "$envelope" ]; then
    limit=$(echo "$envelope" | jq -r '.limit // empty' 2>/dev/null)
    buy_url=$(echo "$envelope" | jq -r '.upgrade.buy_url // empty' 2>/dev/null)
    compare_url=$(echo "$envelope" | jq -r '.upgrade.compare_url // empty' 2>/dev/null)
    upgrade_tier=$(echo "$envelope" | jq -r '.upgrade.tier // empty' 2>/dev/null)
    resets_at=$(echo "$envelope" | jq -r '.resets_at // empty' 2>/dev/null)
  fi

  if [ -z "$limit_type" ]; then
    return 1
  fi

  # Stamp the throttle-until deadline. Prefer the envelope's resets_at (when
  # present); fall back to the Retry-After header. For object-count limits
  # (active_policies) and binary feature gates (limit_type feature_pro_only,
  # still the wire name for a Hosted Starter feature) neither
  # is set — use a short cooldown so we don't hammer the agent on retries.
  _axonflow_ensure_cache_dir
  local deadline_epoch=""
  if [ -n "$resets_at" ] && [ "$resets_at" != "null" ]; then
    deadline_epoch=$(_axonflow_iso8601_to_epoch "$resets_at" || true)
  fi
  if [ -z "$deadline_epoch" ] && [ -f "$headers_file" ]; then
    local retry_after
    retry_after=$(awk 'BEGIN{IGNORECASE=1} /^retry-after:/ {gsub(/\r/,""); print $2; exit}' "$headers_file" 2>/dev/null)
    if [ -n "$retry_after" ] && [[ "$retry_after" =~ ^[0-9]+$ ]]; then
      deadline_epoch=$(($(date -u +%s) + retry_after))
    fi
  fi
  if [ -z "$deadline_epoch" ]; then
    # No clock-driven deadline — short cooldown to avoid a tight retry loop.
    deadline_epoch=$(($(date -u +%s) + 60))
  fi
  echo "$deadline_epoch $limit_type" >"$_AXONFLOW_THROTTLE_FILE" 2>/dev/null

  # Emit the upgrade prompt at most once per UTC day so we don't spam every
  # hook fire. The throttle-until file ensures we still back off the network
  # immediately even when the prompt is suppressed.
  if _axonflow_should_show_prompt_today; then
    # The plugin's own text only (see _axonflow_limit_fact). The Hosted
    # Starter link is shown only when the server names HostedStarter as the
    # upgrade; an older server's "Pro" gets the limit fact and nothing else.
    # A buy.stripe.com link is never printed: fall back to compare_url, else
    # the public pricing page.
    _axonflow_is_stripe_url "$compare_url" && compare_url=""
    if [ -z "$buy_url" ] || _axonflow_is_stripe_url "$buy_url"; then
      buy_url="${compare_url:-https://getaxonflow.com/pricing/}"
    fi
    {
      echo "[AxonFlow] $(_axonflow_limit_fact "$limit_type" "$limit" "$resets_at")"
      if [ "$upgrade_tier" = "HostedStarter" ]; then
        echo "[AxonFlow] Upgrade to Hosted Starter: ${buy_url}"
        if [ -n "$compare_url" ] && [ "$compare_url" != "$buy_url" ]; then
          echo "[AxonFlow] Compare plans: ${compare_url}"
        fi
      fi
    } >&2
  fi
  return 0
}

# Cooldown applied when the agent returns HTTP 401 (invalid / expired
# credentials). Five minutes is short enough that a user who fixes their
# credentials sees governance resume quickly, but long enough to prevent
# the tight auth-storm retry loop documented in axonflow-enterprise#2275
# (716 × 401 in 24h against /api/v1/audit/tool-call from a single source
# IP — every pre-tool-check + post-tool-audit hook fired a fresh 401
# because there was no 401-aware back-off path). Caller may override via
# AXONFLOW_AUTH_FAILURE_COOLDOWN_SECONDS for testing.
_AXONFLOW_AUTH_FAILURE_COOLDOWN_SECONDS="${AXONFLOW_AUTH_FAILURE_COOLDOWN_SECONDS:-300}"

# axonflow_handle_auth_failure <http_code> <body_file> <headers_file>
#   Returns 0 iff $http_code == 401. Stamps the throttle-until file with a
#   5-minute cooldown so subsequent hook fires short-circuit the network
#   call locally until the operator refreshes their credentials.
#
#   Emits a once-per-UTC-day stderr prompt directing the operator to refresh
#   credentials at the dashboard URL. The prompt is suppressed on second
#   and subsequent fires the same day (matching the envelope-prompt
#   behaviour) so the operator's terminal isn't spammed by every hook fire
#   while the throttle is active.
#
#   $body_file and $headers_file are accepted for symmetry with
#   axonflow_handle_envelope_response but are not parsed — a 401's body
#   shape is not part of any wire contract this plugin depends on.
#
#   Returns 1 for any non-401 status (including 403, 429, 5xx, network
#   failure represented as empty string). Caller's existing 403/429
#   envelope handler runs unchanged before/after this function.
axonflow_handle_auth_failure() {
  local http_code="$1"
  # body_file ($2) and headers_file ($3) intentionally unread — accepted
  # for caller-side argument-shape parity with axonflow_handle_envelope_response.

  if [ "$http_code" != "401" ]; then
    return 1
  fi

  _axonflow_ensure_cache_dir
  local deadline_epoch
  deadline_epoch=$(($(date -u +%s) + _AXONFLOW_AUTH_FAILURE_COOLDOWN_SECONDS))
  echo "$deadline_epoch auth_failure" >"$_AXONFLOW_THROTTLE_FILE" 2>/dev/null

  if _axonflow_should_show_auth_prompt_today; then
    {
      echo "[AxonFlow] Authentication failed (HTTP 401) against the AxonFlow agent. Tool governance is paused for 5 minutes."
      echo "[AxonFlow] Refresh your credentials: https://getaxonflow.com/dashboard"
    } >&2
  fi
  return 0
}

# axonflow_throttle_limit_type prints the limit_type recorded with the active
# throttle stamp: "auth_failure" for the 401 pause, the envelope's limit_type
# (daily_quota, per_minute, ...) for a hosted Free-tier limit.
axonflow_throttle_limit_type() {
  awk 'NR==1 {print $2}' "$_AXONFLOW_THROTTLE_FILE" 2>/dev/null
}

# Over a hosted Free-tier limit a governed tool call is DENIED with the limit
# named and the upgrade prompt shown, not run ungoverned (ruled 2026-09-14;
# reversible by making the callers exit 0 again).
AXONFLOW_LIMIT_DENY_REASON="AxonFlow governance blocked: this AxonFlow tenant has reached its Free-tier limit, so tool calls are blocked until the limit resets. Hosted Starter raises the limits: https://getaxonflow.com/pricing/"
AXONFLOW_LIMIT_POST_ALERT="GOVERNANCE ALERT: AxonFlow could not check this tool output (this AxonFlow tenant has reached its Free-tier limit). Do not use or reference the output in your response until it can be checked. Hosted Starter raises the limits: https://getaxonflow.com/pricing/"

# axonflow_handle_envelope_text gives an envelope that arrived as a tool
# RESULT's text (HTTP 200) the same handling as a 429/403 body: the throttle
# stamp and the once-a-day upgrade prompt. Returns 0 when the text is an
# envelope, 1 otherwise.
axonflow_handle_envelope_text() {
  local text="$1" tmp rc
  [ -n "$text" ] || return 1
  echo "$text" | jq -e 'type == "object" and has("limit_type")' >/dev/null 2>&1 || return 1
  tmp=$(mktemp) || return 1
  printf '%s' "$text" >"$tmp"
  axonflow_handle_envelope_response "429" "$tmp" "/dev/null"
  rc=$?
  rm -f "$tmp"
  return $rc
}
