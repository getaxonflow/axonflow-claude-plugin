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
    daily_quota)            fact="Daily governed-event limit reached" ;;
    monthly_governed_events) fact="Monthly governed-event allowance reached" ;;
    per_minute)             fact="Per-minute request limit reached" ;;
    rate_limited)           fact="AxonFlow request rate limit reached" ;;
    active_policies)        fact="Active custom policy limit reached" ;;
    hitl_approvals_window)  fact="HITL approval limit reached for the last 7 days" ;;
    feature_pro_only)       fact="This feature is not included in this AxonFlow plan" ;;
    decision_list_size)     fact="Recent-decision list limit reached" ;;
    *)                      fact="AxonFlow usage limit reached ($(printf '%s' "$limit_type" | tr -cd 'a-z_' | cut -c1-40))" ;;
  esac
  if [[ "$limit" =~ ^[0-9]{1,9}$ ]]; then
    fact="${fact} (limit ${limit})"
  fi
  fact="${fact}."
  if _axonflow_rfc3339_ok "$resets_at"; then
    fact="${fact} Resets at ${resets_at}."
  fi
  printf '%s' "$fact"
}

# --- Hosted plan named in the limit envelope -----------------------------------
# A Hosted server's limit envelope names the plan (plan_display_name: "Free",
# "Hosted Starter", "Hosted Team", "Hosted Scale"), when governance resumes
# (period_resets_at) and where to upgrade (upgrade_url). The handler below
# stores sanitised copies in these variables for the hook's warning; each is
# empty when the envelope does not carry it (an older server), and the warning
# then keeps its earlier wording. No server string is printed as sent.
AXONFLOW_LIMIT_PLAN=""
AXONFLOW_LIMIT_RESUMES_AT=""
AXONFLOW_LIMIT_UPGRADE_LINK=""
# Where the upgrade link points when the envelope's upgrade_url is missing or
# is not an https getaxonflow.com URL.
AXONFLOW_HOSTED_PRICING_URL="https://getaxonflow.com/saas-pricing/"

# _axonflow_plan_name <raw>: letters, digits and single spaces only, at most 40
# characters; empty when nothing is left.
_axonflow_plan_name() {
  printf '%s' "$1" | tr -cd 'A-Za-z0-9 ' | tr -s ' ' | cut -c1-40 | sed 's/^ //; s/ $//'
}

# _axonflow_rfc3339_ok <value>: 0 for a plain RFC 3339 timestamp with every
# field in range: month 01-12, a day that exists in that month (29 February
# only in a leap year), hour 00-23, minute and second 00-59, and an offset of
# 00-23 hours and 00-59 minutes. The length (at most 40) is checked before
# the pattern, so a server-sent value of any size never reaches the regex or
# the output.
_axonflow_rfc3339_ok() {
  local v="$1" re='^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})(\.[0-9]{1,9})?(Z|[+-]([0-9]{2}):([0-9]{2}))$'
  [ "${#v}" -le 40 ] || return 1
  [[ "$v" =~ $re ]] || return 1
  local y=$((10#${BASH_REMATCH[1]})) mo=$((10#${BASH_REMATCH[2]})) d=$((10#${BASH_REMATCH[3]})) h=$((10#${BASH_REMATCH[4]})) mi=$((10#${BASH_REMATCH[5]})) se=$((10#${BASH_REMATCH[6]}))
  local oh=$((10#${BASH_REMATCH[9]:-0})) om=$((10#${BASH_REMATCH[10]:-0})) dim
  [ "$mo" -ge 1 ] && [ "$mo" -le 12 ] || return 1
  case "$mo" in
    2) if [ $((y % 4)) -eq 0 ] && { [ $((y % 100)) -ne 0 ] || [ $((y % 400)) -eq 0 ]; }; then dim=29; else dim=28; fi ;;
    4|6|9|11) dim=30 ;;
    *) dim=31 ;;
  esac
  [ "$d" -ge 1 ] && [ "$d" -le "$dim" ] && [ "$h" -le 23 ] && [ "$mi" -le 59 ] && [ "$se" -le 59 ] && [ "$oh" -le 23 ] && [ "$om" -le 59 ]
}

# _axonflow_plan_resumes_at <limit_type> <period_resets_at>: the period reset
# time when it is a plain RFC 3339 timestamp. A per-minute or plain rate limit
# resets within the minute, so the billing period's end is not its resume time.
_axonflow_plan_resumes_at() {
  case "$1" in per_minute|rate_limited) return 0 ;; esac
  if _axonflow_rfc3339_ok "$2"; then
    printf '%s' "$2"
  fi
}

# _axonflow_upgrade_link <raw>: the envelope's upgrade_url when it is an https
# URL on getaxonflow.com with a plain path; the public pricing page otherwise.
_axonflow_upgrade_link() {
  local re='^https://([a-z0-9][a-z0-9-]*[.])*getaxonflow[.]com(/[A-Za-z0-9._~/?=&%-]*)?$'
  if [ "${#1}" -le 200 ] && [[ "$1" =~ $re ]]; then
    printf '%s' "$1"
  else
    printf '%s' "$AXONFLOW_HOSTED_PRICING_URL"
  fi
}

# _axonflow_request_limit_type <limit_type>: 0 for a limit on request volume,
# the kind that stops Hosted governance until it resets.
_axonflow_request_limit_type() {
  case "$1" in per_minute|rate_limited|daily_quota|monthly_governed_events) return 0 ;; esac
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
  AXONFLOW_LIMIT_PLAN=""; AXONFLOW_LIMIT_RESUMES_AT=""; AXONFLOW_LIMIT_UPGRADE_LINK=""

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
  local limit_type limit upgrade_tier resets_at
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
    upgrade_tier=$(echo "$envelope" | jq -r '.upgrade.tier // empty' 2>/dev/null)
    resets_at=$(echo "$envelope" | jq -r '.resets_at // empty' 2>/dev/null)
    AXONFLOW_LIMIT_PLAN=$(_axonflow_plan_name "$(echo "$envelope" | jq -r '.plan_display_name // empty | strings' 2>/dev/null)")
  fi
  if [ -n "$AXONFLOW_LIMIT_PLAN" ]; then
    AXONFLOW_LIMIT_RESUMES_AT=$(_axonflow_plan_resumes_at "$limit_type" "$(echo "$envelope" | jq -r '.period_resets_at // empty | strings' 2>/dev/null)")
    AXONFLOW_LIMIT_UPGRADE_LINK=$(_axonflow_upgrade_link "$(echo "$envelope" | jq -r '.upgrade_url // empty | strings' 2>/dev/null)")
  fi

  # Any HTTP 429 is a limit, even without the envelope. The Hosted MCP route's
  # monthly cap answers 429 with JSON-RPC -32043 and the limit only in the
  # X-Axonflow-Tier-Limit header; a plain 429 is a rate limit.
  if [ -z "$limit_type" ] && [ "$http_code" = "429" ]; then
    limit_type=$(tr '[:upper:]' '[:lower:]' <"$headers_file" 2>/dev/null | awk '$1=="x-axonflow-tier-limit:" {gsub(/\r/,""); print $2; exit}' | tr -cd 'a-z_' | cut -c1-40)
    [ -n "$limit_type" ] || limit_type="rate_limited"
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
  # Only a checked timestamp is parsed: an unchecked value can be any size,
  # and the date conversion is slow on a long one (bash 3.2).
  if _axonflow_rfc3339_ok "$resets_at"; then
    deadline_epoch=$(_axonflow_iso8601_to_epoch "$resets_at" || true)
  fi
  if [ -z "$deadline_epoch" ] && [ -f "$headers_file" ]; then
    local retry_after
    # Header names are case-insensitive; IGNORECASE is gawk-only (macOS awk
    # ignores it), so lowercase the headers first.
    retry_after=$(tr '[:upper:]' '[:lower:]' <"$headers_file" 2>/dev/null | awk '/^retry-after:/ {gsub(/\r/,""); print $2; exit}')
    if [ -n "$retry_after" ] && [[ "$retry_after" =~ ^[0-9]+$ ]]; then
      deadline_epoch=$(($(date -u +%s) + retry_after))
    fi
  fi
  if [ -z "$deadline_epoch" ] && [ "$limit_type" = "monthly_governed_events" ]; then
    # No deadline on the wire: back off five minutes, then re-probe.
    deadline_epoch=$(($(date -u +%s) + 300))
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
    # Starter pointer is shown only when the server names HostedStarter as
    # the upgrade; an older server's "Pro" gets the limit fact and nothing
    # else. The link is always the public pricing page: the envelope's
    # buy_url and compare_url are never printed (an older server's buy_url is
    # the retired buy.stripe.com payment link).
    # A Hosted envelope that names the plan gets the plan-named line: which
    # plan, which limit, and (for a request limit in Hosted mode, where calls
    # run ungoverned) when governance resumes. Without plan_display_name (an
    # older server) the earlier lines are printed unchanged.
    if [ -n "$AXONFLOW_LIMIT_PLAN" ]; then
      if _axonflow_request_limit_type "$limit_type" && [ "${AXONFLOW_MODE:-}" = "community-saas" ]; then
        local fact_reset="$resets_at"
        [ -n "$AXONFLOW_LIMIT_RESUMES_AT" ] && fact_reset=""
        echo "[AxonFlow] Your ${AXONFLOW_LIMIT_PLAN} plan reached its limit: $(_axonflow_limit_fact "$limit_type" "$limit" "$fact_reset") AxonFlow is not governing calls until ${AXONFLOW_LIMIT_RESUMES_AT:-the limit resets} or an upgrade: ${AXONFLOW_LIMIT_UPGRADE_LINK}" >&2
      else
        echo "[AxonFlow] Your ${AXONFLOW_LIMIT_PLAN} plan reached a limit: $(_axonflow_limit_fact "$limit_type" "$limit" "$resets_at") Upgrade: ${AXONFLOW_LIMIT_UPGRADE_LINK}" >&2
      fi
      return 0
    fi
    {
      echo "[AxonFlow] $(_axonflow_limit_fact "$limit_type" "$limit" "$resets_at")"
      if [ "$upgrade_tier" = "HostedStarter" ]; then
        echo "[AxonFlow] Upgrade to Hosted Starter: https://getaxonflow.com/pricing/"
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

# axonflow_handle_envelope_text gives an envelope that arrived as a tool
# RESULT's text (HTTP 200) the same handling as a 429/403 body: the throttle
# stamp and the once-a-day upgrade prompt. Returns 0 when the text is an
# envelope, 1 otherwise.
axonflow_handle_envelope_text() {
  local text="$1" tmp rc
  [ -n "$text" ] || return 1
  echo "$text" | jq -e 'type == "object" and has("limit_type")' >/dev/null 2>&1 || return 1
  tmp=$(axonflow_mktemp 2>/dev/null || mktemp) || return 1
  printf '%s' "$text" >"$tmp"
  axonflow_handle_envelope_response "429" "$tmp" "/dev/null"
  rc=$?
  rm -f "$tmp"
  return $rc
}
