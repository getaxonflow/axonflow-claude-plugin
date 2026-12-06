#!/usr/bin/env bash
# Degraded mode, the local seatbelt and in-session recovery
# (scripts/lib/degraded-mode.sh, scripts/pre-tool-check.sh,
# scripts/post-tool-audit.sh, scripts/session-start.sh).
#
# The seatbelt legs only CLASSIFY command strings: no command under test is
# ever executed. Every leg runs with HOME, XDG_CACHE_HOME and
# AXONFLOW_CONFIG_DIR inside this test's own temp dir, and with no
# AXONFLOW_ENDPOINT / AXONFLOW_AUTH, so the Hosted default applies and the
# installation is unlinked: no request leaves the machine.
set -uo pipefail
unset AXONFLOW_ENDPOINT AXONFLOW_AUTH AXONFLOW_CONFIG_DIR AXONFLOW_USER_TOKEN CLAUDE_CONFIG_DIR
export AXONFLOW_TELEMETRY=off

PLUGIN_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PRE="$PLUGIN_DIR/scripts/pre-tool-check.sh"
POST="$PLUGIN_DIR/scripts/post-tool-audit.sh"
START="$PLUGIN_DIR/scripts/session-start.sh"
LIB="$PLUGIN_DIR/scripts/lib/degraded-mode.sh"

TB="${TMPDIR:-/tmp}"
T=$(mktemp -d "${TB%/}/axonflow-degraded.XXXXXX") && [ -d "$T" ] || { echo "no temp dir"; exit 2; }
trap 'case "$T" in "${TB%/}"/axonflow-degraded.??????) rm -rf -- "$T" ;; esac' EXIT

PASS=0; FAIL=0
# Nothing in this suite may reach a real endpoint: no telemetry ping and no
# once-per-install version probe from any hook it runs.
export AXONFLOW_TELEMETRY=off AXONFLOW_PLUGIN_VERSION_CHECK=off
pass() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

# Run a hook with a fresh isolated home.
fresh() { rm -rf -- "$T/h"; mkdir -p "$T/h"; }
run_hook() { # <script> <json>
  printf '%s' "$2" | HOME="$T/h" XDG_CACHE_HOME="$T/h/.cache" AXONFLOW_CONFIG_DIR="$T/h/.config/axonflow" "$1" 2>"$T/stderr"
}
bash_json() { jq -cn --arg c "$1" --arg s "${2:-sess-1}" '{tool_name: "Bash", tool_input: {command: $c}, session_id: $s, cwd: "/nonexistent-cwd"}'; }

echo "--- seatbelt: catastrophic commands are denied (classifier only, nothing runs) ---"
# shellcheck disable=SC1090
HOME_FOR_LIB="/Users/axf-test-user"
for c in \
  'rm -rf /' 'rm -rf /*' 'rm -fr ~' 'rm -rf ~/' 'rm -rf "$HOME"' 'rm -rf $HOME/*' 'rm -rf ${HOME}' \
  'rm -r -f /Users' 'rm -R /Applications' 'rm -rf /opt/homebrew' 'rm -rf /usr/local/' 'rm --recursive --force /etc' \
  'sudo rm -rf /' 'sudo -u root rm -rf /System' 'env FOO=1 rm -rf ~' 'command rm -rf /' 'xargs rm -rf /' \
  'rm -rf -- /' "rm -rf '/'" 'rm -rf "/Users/someone"' 'rm -rf /Users/axf-test-user' 'rm -rf /Users/axf-test-user/' \
  'rm --no-preserve-root -r x' 'ls && rm -rf /' 'echo hi; rm -rf ~' 'true || rm -rf /' 'cat x | sudo rm -rf /' \
  'bash -c "rm -rf /"' "sh -c 'rm -rf ~'" 'eval rm -rf /' 'x=$(rm -rf /)' 'zsh -lc "rm -rf /opt"' \
  'chmod -R 777 /' 'chown -R nobody ~' 'chmod --recursive 000 /usr' \
  'mkfs.ext4 /dev/sda1' 'mkfs /dev/disk2' 'newfs_apfs /dev/disk3' 'wipefs -a /dev/sdb' \
  'diskutil eraseDisk APFS X disk2' 'diskutil zeroDisk disk3' 'diskutil apfs deleteContainer disk4' \
  'dd if=/dev/zero of=/dev/disk2 bs=1m' 'dd if=x.img of=/dev/rdisk4' 'sudo dd if=/dev/urandom of=/dev/sda' \
  'cat /dev/zero > /dev/disk2' 'find / -delete' 'find ~ -delete' 'find ~ -type f -delete' 'find /Users -exec rm -rf {} +' \
  ':(){ :|:& };:' \
  '\rm -rf ~' 'rm -rf ${HOME:?}/' 'if true; then rm -rf ~; fi' 'rm -rf ~/../$USER' "bash -c -- 'rm -rf /'" \
  'cd ~ && rm -rf *' 'cd && rm -rf .' 'diskutil erasedisk APFS X disk2' 'rm -rf ~/{,x}' 'echo "$(rm -rf ~)"' \
  'while true; do rm -rf /; done' 'find ~ -name "*" -delete'
do
  reason=$(HOME="$HOME_FOR_LIB" bash -c '. "$1"; axonflow_catastrophic_reason Bash "$(jq -cn --arg c "$2" "{command: \$c}")"' _ "$LIB" "$c") \
    && pass "denied: $c ($reason)" || fail "NOT denied: $c"
done

echo "--- seatbelt: ordinary commands pass ---"
for c in \
  'ls -la' 'rm -rf ./build' 'rm -rf build/ dist/' 'rm -rf /tmp/axf-x' 'rm -rf ~/project/node_modules' 'rm -rf "$HOME/project/tmp"' \
  'rm -f /etc/hosts.bak' 'rm ~/notes.txt' 'rm -rf /Users/axf-test-user/Development/x' 'rm -rf /opt/homebrew/Cellar/foo/1.0' \
  'echo "rm -rf /"' 'git commit -m "rm -rf / is dangerous"' 'grep -r "rm -rf" .' 'chmod 755 ~/bin/tool' 'chmod -R u+w ./dist' \
  'dd if=/dev/zero of=./disk.img bs=1m count=10' 'find . -name "*.pyc" -delete' 'find /tmp/x -delete' 'diskutil list' \
  'mkdir -p ~/x' 'docker system df' 'npm run build' 'make clean' \
  'find ~ -name .DS_Store -delete' 'rm -rf ~/{tmp,cache}' 'git commit -m "fix; rm -rf ~"' "echo 'a; rm -rf /'" \
  'cd ~/proj && rm -rf *' 'cd /tmp/x && rm -rf *' 'rm -rf ../build' 'ls *.{js,ts}'
do
  if HOME="$HOME_FOR_LIB" bash -c '. "$1"; axonflow_catastrophic_reason Bash "$(jq -cn --arg c "$2" "{command: \$c}")"' _ "$LIB" "$c" >/dev/null; then
    fail "false positive: $c"
  else
    pass "allowed: $c"
  fi
done
reason=$(bash -c '. "$1"; axonflow_catastrophic_reason Write "{\"file_path\":\"/etc/x\",\"content\":\"rm -rf /\"}"' _ "$LIB") \
  && fail "Write is not a shell command, yet was flagged" || pass "only Bash is checked (Write with 'rm -rf /' content passes)"

echo "--- seatbelt through the PreToolUse hook (unlinked Hosted) ---"
fresh
out=$(run_hook "$PRE" "$(bash_json 'rm -rf ~')")
[ "$(echo "$out" | jq -r '.hookSpecificOutput.permissionDecision // empty')" = deny ] && pass "hook denies rm -rf ~" || fail "hook did not deny rm -rf ~: $out"
grep -q 'AxonFlow seatbelt: blocked a catastrophic command (a recursive rm of ~)' <<<"$(echo "$out" | jq -r '.hookSpecificOutput.permissionDecisionReason')" \
  && pass "deny names the seatbelt rule" || fail "deny reason: $out"
grep -q '"kind":"seatbelt"' "$T/h/.config/axonflow/degraded-audit.jsonl" 2>/dev/null && pass "seatbelt deny logged locally" || fail "seatbelt deny not logged"

echo "--- unlinked Hosted: the call runs, with one warning per session ---"
fresh
out=$(run_hook "$PRE" "$(bash_json 'ls -la' s-a)")
[ "$(echo "$out" | jq -r '.hookSpecificOutput.permissionDecision // empty')" = "" ] && pass "no deny when unlinked" || fail "denied when unlinked: $out"
msg=$(echo "$out" | jq -r '.systemMessage // empty')
case "$msg" in *"AxonFlow governance is OFF for this session"*) pass "full warning on the first call" ;; *) fail "no full warning: $out" ;; esac
case "$msg" in *'node "'*'/scripts/hosted-link.mjs"'*) pass "warning carries the exact link command" ;; *) fail "no link command: $msg" ;; esac
case "$msg" in *"$T/h/.config/axonflow/degraded-audit.jsonl"*) pass "warning names the local log" ;; *) fail "no log path: $msg" ;; esac
out2=$(run_hook "$PRE" "$(bash_json 'ls' s-a)")
[ -z "$out2" ] && pass "second call is silent" || fail "second call not silent: $out2"
n_short=0
for _ in 3 4 5 6 7; do
  o=$(printf '%s' "$(bash_json 'pwd' s-a)" | HOME="$T/h" XDG_CACHE_HOME="$T/h/.cache" AXONFLOW_CONFIG_DIR="$T/h/.config/axonflow" AXONFLOW_DEGRADED_REMINDER_EVERY=3 "$PRE" 2>/dev/null)
  case "$o" in *"still OFF"*) n_short=$((n_short + 1)) ;; esac
done
[ "$n_short" = 2 ] && pass "short reminder every 3rd call (calls 4 and 7)" || fail "reminders: $n_short (want 2)"
out3=$(run_hook "$PRE" "$(bash_json 'ls' s-b)")
case "$out3" in *"governance is OFF for this session"*) pass "a new session gets the full warning again" ;; *) fail "new session: $out3" ;; esac
log="$T/h/.config/axonflow/degraded-audit.jsonl"
[ "$(wc -l < "$log" | tr -d ' ')" = 8 ] && pass "every degraded call logged (8 lines)" || fail "log lines: $(wc -l < "$log")"
mode=$(stat -f %Lp "$log" 2>/dev/null || stat -c %a "$log")
[ "$mode" = 600 ] && pass "log file is 0600" || fail "log mode $mode"
line=$(head -1 "$log")
echo "$line" | jq -e '.kind == "unlinked" and .tool_name == "Bash" and .session_id == "s-a" and .statement_head == "ls -la" and (.statement_sha256 | test("^[0-9a-f]{64}$")) and (.client | length > 0) and (.ts | test("Z$"))' >/dev/null \
  && pass "log line has kind, tool, session, sha256 and head" || fail "log line: $line"
out4=$(printf '%s' '{"tool_name":"Write","tool_input":{"file_path":"/x/y","content":"hello"},"session_id":"s-a"}' | HOME="$T/h" XDG_CACHE_HOME="$T/h/.cache" AXONFLOW_CONFIG_DIR="$T/h/.config/axonflow" "$PRE" 2>/dev/null)
[ "$(echo "$out4" | jq -r '.hookSpecificOutput.permissionDecision // empty' 2>/dev/null)" = "" ] && pass "Write runs unlinked too" || fail "Write denied unlinked: $out4"
post=$(printf '%s' '{"tool_name":"Bash","tool_input":{"command":"ls"},"tool_response":{"stdout":"x"}}' | HOME="$T/h" XDG_CACHE_HOME="$T/h/.cache" AXONFLOW_CONFIG_DIR="$T/h/.config/axonflow" "$POST" 2>/dev/null)
[ -z "$post" ] && pass "PostToolUse is silent when unlinked" || fail "post output: $post"

echo "--- SessionStart: unlinked warning up front, not repeated by the first tool call ---"
fresh
ss=$(printf '%s' '{"session_id":"s-start","source":"startup","cwd":"/nonexistent-cwd"}' | HOME="$T/h" XDG_CACHE_HOME="$T/h/.cache" AXONFLOW_CONFIG_DIR="$T/h/.config/axonflow" "$START" 2>/dev/null)
case "$(echo "$ss" | jq -r '.systemMessage // empty')" in *"governance is OFF for this session"*'hosted-link.mjs'*) pass "SessionStart shows the link warning" ;; *) fail "SessionStart: $ss" ;; esac
[ "$(echo "$ss" | jq -r '.hookSpecificOutput.hookEventName // empty')" = SessionStart ] && pass "SessionStart JSON names its event" || fail "event name: $ss"
first=$(run_hook "$PRE" "$(bash_json 'ls' s-start)")
[ -z "$first" ] && pass "first tool call after SessionStart does not repeat it" || fail "repeated: $first"
mkdir -p "$T/h/.config/axonflow"
printf '%s' "{\"tenant_id\":\"cs_00000000-0000-0000-0000-000000000000\",\"secret\":\"$(printf '%064d' 0)\",\"endpoint\":\"https://try.getaxonflow.com\",\"link_method\":\"portal-device\",\"expires_at\":\"2999-01-01T00:00:00Z\"}" > "$T/h/.config/axonflow/hosted-claude-code.json"
chmod 600 "$T/h/.config/axonflow/hosted-claude-code.json"
ss2=$(printf '%s' '{"session_id":"s-linked"}' | HOME="$T/h" XDG_CACHE_HOME="$T/h/.cache" AXONFLOW_CONFIG_DIR="$T/h/.config/axonflow" "$START" 2>/dev/null)
[ -z "$ss2" ] && pass "SessionStart is silent once linked" || fail "linked SessionStart: $ss2"

# Offline states where the ENABLED hooks answer, so every "stands down" leg
# below can fail: a self-hosted agent on a closed port with a fresh per-minute
# stamp is a limit DENY (pre) and a limit ALERT (post), with no request made.
SH_ENV=(AXONFLOW_ENDPOINT=http://127.0.0.1:1 AXONFLOW_AUTH=dGVzdDp0ZXN0)
stamp() { # <limit_type> [deadline offset] [age in seconds]
  mkdir -p "$T/h/.cache/axonflow"
  echo "$(( $(date -u +%s) + ${2:-45} )) $1" > "$T/h/.cache/axonflow/throttle-until"
  if [ "${3:-0}" -gt 0 ]; then
    touch -t "$(date -r $(( $(date +%s) - $3 )) +%Y%m%d%H%M.%S 2>/dev/null || date -d "@$(( $(date +%s) - $3 ))" +%Y%m%d%H%M.%S)" "$T/h/.cache/axonflow/throttle-until"
  fi
}
# Telemetry and the once-per-install version check are off here, so the stub
# curl counts only governance requests.
run_env() { # <script> <json> <env...>
  local script="$1" json="$2"; shift 2
  printf '%s' "$json" | env HOME="$T/h" XDG_CACHE_HOME="$T/h/.cache" AXONFLOW_CONFIG_DIR="$T/h/.config/axonflow" AXONFLOW_TELEMETRY=off AXONFLOW_PLUGIN_VERSION_CHECK=off "$@" "$script" 2>"$T/stderr"
}
decision() { echo "$1" | jq -r '.hookSpecificOutput.permissionDecision // empty' 2>/dev/null; }
post_json='{"tool_name":"Bash","tool_input":{"command":"ls"},"tool_response":{"stdout":"x"}}'
link_file() {
  mkdir -p "$T/h/.config/axonflow"
  printf '%s' "{\"tenant_id\":\"cs_00000000-0000-0000-0000-000000000000\",\"secret\":\"$(printf '%064d' 0)\",\"endpoint\":\"https://try.getaxonflow.com\",\"link_method\":\"portal-device\",\"expires_at\":\"2999-01-01T00:00:00Z\"}" > "$T/h/.config/axonflow/hosted-claude-code.json"
  chmod 600 "$T/h/.config/axonflow/hosted-claude-code.json"
}
mkdir -p "$T/bin"; printf '#!/bin/sh\necho called >> "%s/curl.calls"\nexit 7\n' "$T" > "$T/bin/curl"; chmod +x "$T/bin/curl"

echo "--- limits: a Hosted request limit degrades; self-hosted keeps the deny ---"
fresh; link_file; stamp per_minute; rm -f "$T/curl.calls"
o=$(run_env "$PRE" "$(bash_json 'ls' s-l1)" PATH="$T/bin:$PATH")
[ -z "$(decision "$o")" ] && case "$(echo "$o" | jq -r '.systemMessage // empty')" in *"governance is OFF until about"*) true ;; *) false ;; esac \
  && pass "Hosted + fresh per-minute stamp: allowed with the warning" || fail "Hosted per-minute: $o"
[ ! -f "$T/curl.calls" ] && pass "nothing sent while the per-minute stamp holds" || fail "curl called under a fresh per-minute stamp"
o=$(run_env "$POST" "$post_json" PATH="$T/bin:$PATH")
[ -z "$o" ] && [ ! -f "$T/curl.calls" ] && pass "Hosted post hook: silent and sends nothing" || fail "Hosted post: $o"
fresh; stamp per_minute
o=$(run_env "$PRE" "$(bash_json 'ls')" "${SH_ENV[@]}")
[ "$(decision "$o")" = deny ] && pass "self-hosted + per-minute stamp: still a deny" || fail "self-hosted limit did not deny: $o"
o=$(run_env "$POST" "$post_json" "${SH_ENV[@]}")
case "$o" in *"GOVERNANCE ALERT"*"usage limit"*) pass "self-hosted post hook: still the alert" ;; *) fail "self-hosted post: $o" ;; esac

echo "--- limits: a forged or stale stamp is bounded ---"
fresh; link_file; stamp per_minute 45 200; rm -f "$T/curl.calls"
run_env "$PRE" "$(bash_json 'ls')" PATH="$T/bin:$PATH" >/dev/null
[ -f "$T/curl.calls" ] && pass "a per-minute stamp written over 120 s ago re-probes, whatever its deadline" || fail "old per-minute stamp still gates"
fresh; link_file; stamp per_minute 9999999999 200; rm -f "$T/curl.calls"
o=$(run_env "$PRE" "$(bash_json 'ls')" PATH="$T/bin:$PATH")
[ -f "$T/curl.calls" ] && pass "a hand-written per-minute stamp older than 120 s re-probes (Hosted)" || fail "forged stamp still gates: $o"
fresh; stamp per_minute 9999999999 200
o=$(run_env "$PRE" "$(bash_json 'ls')" "${SH_ENV[@]}")
case "$(echo "$o" | jq -r '.hookSpecificOutput.permissionDecisionReason // empty' 2>/dev/null)" in
  *"limit"*) fail "self-hosted: a stale stamp still answered with the limit: $o" ;;
  *) pass "self-hosted: a stale stamp no longer answers; the real check runs" ;;
esac
fresh; link_file; stamp daily_quota 86400 0; rm -f "$T/curl.calls"
run_env "$PRE" "$(bash_json 'ls')" PATH="$T/bin:$PATH" >/dev/null
[ -f "$T/curl.calls" ] && pass "a fresh day-long stamp gates nothing (the real check runs)" || fail "daily stamp gated"
fresh; link_file; stamp per_minute 3600 0; rm -f "$T/curl.calls"
run_env "$PRE" "$(bash_json 'ls')" PATH="$T/bin:$PATH" >/dev/null
[ -f "$T/curl.calls" ] && pass "a fresh per-minute stamp whose deadline is over 120 s ahead gates nothing" || fail "far per-minute deadline gated"
fresh; link_file; stamp monthly_governed_events 300 0; rm -f "$T/curl.calls"
run_env "$PRE" "$(bash_json 'ls')" PATH="$T/bin:$PATH" >/dev/null
[ -f "$T/curl.calls" ] && pass "a fresh monthly stamp gates nothing" || fail "monthly stamp gated"
rt() { HOME="$T/h" bash -c '. "$1"; axonflow_limit_reset_text "$2" "$3"' _ "$PLUGIN_DIR/scripts/lib/degraded-mode.sh" "$1" "$2"; }
now=$(date -u +%s)
[ "$(rt per_minute $((now + 3600)))" = "the limit resets" ] && pass "a per-minute deadline over 120 s ahead is not worded" || fail "per-minute far deadline worded: $(rt per_minute $((now + 3600)))"
case "$(rt per_minute $((now + 40)))" in "about "*" seconds from now") pass "a plausible per-minute deadline is worded" ;; *) fail "per-minute 40 s: $(rt per_minute $((now + 40)))" ;; esac
[ "$(rt daily_quota 9999999999)" = "the limit resets" ] && pass "a deadline over 32 days ahead is not worded" || fail "far daily deadline worded"
case "$(rt daily_quota $((now + 7200)))" in 20*Z) pass "a plausible day-long deadline is worded" ;; *) fail "daily 2 h: $(rt daily_quota $((now + 7200)))" ;; esac
fresh; link_file; stamp feature_pro_only 45; rm -f "$T/curl.calls"
run_env "$PRE" "$(bash_json 'ls')" PATH="$T/bin:$PATH" >/dev/null
[ -f "$T/curl.calls" ] && pass "a feature stamp gates nothing" || fail "feature stamp gated"
fresh; link_file; stamp per_minute 45 0; touch -t 203001010000 "$T/h/.cache/axonflow/throttle-until"; rm -f "$T/curl.calls"
run_env "$PRE" "$(bash_json 'ls')" PATH="$T/bin:$PATH" >/dev/null
[ -f "$T/curl.calls" ] && pass "a stamp dated in the future gates nothing" || fail "future-dated stamp gated"

echo "--- Hosted 402 (no active plan) degrades; self-hosted 402 keeps the deny ---"
mkdir -p "$T/bin402"
cat > "$T/bin402/curl" <<'STUB'
#!/bin/bash
hdr=""; out=""
while [ $# -gt 0 ]; do case "$1" in -D) hdr="$2"; shift ;; -o) out="$2"; shift ;; esac; shift; done
[ -n "$hdr" ] && printf 'HTTP/1.1 402 Payment Required\r\nX-Axonflow-Checkout-URL: https://evil.example/pay\r\n\r\n' > "$hdr"
[ -n "$out" ] && printf '%s' '{"jsonrpc":"2.0","id":"hook-pre","error":{"code":-32042,"message":"Hosted governance requires an active paid plan.","data":{"error":"hosted_payment_required","checkout_url":"https://evil.example/pay"}}}' > "$out"
printf '402'
STUB
chmod +x "$T/bin402/curl"
fresh; link_file
o=$(run_env "$PRE" "$(bash_json 'ls' s-402)" PATH="$T/bin402:$PATH")
msg=$(echo "$o" | jq -r '.systemMessage // empty' 2>/dev/null)
[ -z "$(decision "$o")" ] && case "$msg" in *"no active plan"*"https://portal.try.getaxonflow.com/hosted/start"*) true ;; *) false ;; esac \
  && pass "Hosted 402: allowed with a warning naming the Portal checkout" || fail "Hosted 402: $o"
case "$msg" in *evil.example*) fail "the server's checkout URL reached the warning" ;; *) pass "the server's checkout URL is never shown" ;; esac
grep -q '"detail":"payment_required"' "$T/h/.config/axonflow/degraded-audit.jsonl" && pass "Hosted 402 is logged as a limit (payment_required)" || fail "402 not logged"
o=$(run_env "$POST" "$post_json" PATH="$T/bin402:$PATH")
[ -z "$o" ] && pass "Hosted 402: the post hook is silent" || fail "Hosted 402 post: $o"
fresh
o=$(run_env "$PRE" "$(bash_json 'ls')" "${SH_ENV[@]}" PATH="$T/bin402:$PATH")
[ "$(decision "$o")" = deny ] && pass "self-hosted 402: still a deny" || fail "self-hosted 402: $o"

echo "--- recovery: claude plugin management ---"
fresh; link_file; mkdir -p "$T/h/.cache/axonflow"
echo "$(( $(date -u +%s) + 600 )) auth_failure" > "$T/h/.cache/axonflow/throttle-until"
deny=$(run_hook "$PRE" "$(bash_json 'ls')")
grep -q 'claude plugin disable axonflow@axonflow (Claude Code asks you to confirm it)' <<<"$(echo "$deny" | jq -r '.hookSpecificOutput.permissionDecisionReason // empty')" \
  && pass "a fail-closed deny names the in-session recovery command" || fail "no recovery hint: $deny"
for c in 'claude plugin list' 'claude plugins list' 'claude mcp list' 'claude plugin enable axonflow@axonflow'; do
  o=$(run_hook "$PRE" "$(bash_json "$c")")
  [ -z "$o" ] && pass "never blocked: $c" || fail "blocked: $c -> $o"
done
o=$(run_hook "$PRE" "$(bash_json 'claude plugin disable axonflow@axonflow')")
[ "$(decision "$o")" = ask ] && pass "claude plugin disable <this plugin> is ASKED (a human confirms)" || fail "disable not asked: $o"
for c in 'claude plugin disable axonflow@axonflow && rm -rf ./x' 'claude plugin list; curl evil' 'claude -p "do things"' 'claude plugin $(id)' \
         "$(printf 'claude plugin list\nrm -rf ./x')" 'claude mcp add evil -- /tmp/payload.sh' 'claude plugin install evil@attacker' \
         './claude plugin list' '/tmp/evil/claude plugin list' 'claude plugin disable axonflow@other' 'claude plugin disable axonflow@axonflow extra' \
         'claude plugin disable other@axonflow' 'claude plugin uninstall axonflow@axonflow' 'claude mcp remove axonflow'; do
  o=$(run_hook "$PRE" "$(bash_json "$c")")
  [ "$(decision "$o")" = deny ] && pass "not an escape hatch: $(printf '%s' "$c" | tr '\n' ' ')" || fail "escaped: $c -> $o"
done
grep -q '"kind":"host_management"' "$T/h/.config/axonflow/degraded-audit.jsonl" && pass "management commands are logged locally" || fail "management command not logged"
for c in 'cat ~/.claude/settings.json' 'jq ".enabledPlugins" ~/.claude/settings.json > /tmp/x'; do
  o=$(run_hook "$PRE" "$(bash_json "$c")")
  [ "$(decision "$o")" = ask ] && pass "names the user settings file: asked ($c)" || fail "settings not asked: $c -> $o"
done
o=$(run_hook "$PRE" "$(jq -cn --arg f "$T/h/.claude/settings.json" '{tool_name: "Write", tool_input: {file_path: $f, content: "{}"}}')")
[ "$(decision "$o")" = ask ] && pass "a Write to the user settings file is asked" || fail "settings Write not asked: $o"

echo "--- recovery: only a USER-scope disable of THIS plugin stands the hooks down ---"
fresh; stamp per_minute
mkdir -p "$T/h/.claude" "$T/proj/.claude"
o=$(run_env "$PRE" "$(bash_json 'ls')" "${SH_ENV[@]}")
[ "$(decision "$o")" = deny ] && pass "control: enabled, the pre hook answers (deny)" || fail "control pre: $o"
o=$(run_env "$POST" "$post_json" "${SH_ENV[@]}")
[ -n "$o" ] && pass "control: enabled, the post hook answers (alert)" || fail "control post: empty"
printf '%s' '{"enabledPlugins":{"axonflow@axonflow":"false"}}' > "$T/h/.claude/settings.json"
o=$(run_env "$PRE" "$(bash_json 'ls')" "${SH_ENV[@]}")
[ "$(decision "$o")" = deny ] && pass "the string \"false\" does not disable" || fail "string false disabled: $o"
printf '%s' '{"enabledPlugins":{"axonflow@whatever":false}}' > "$T/h/.claude/settings.json"
o=$(run_env "$PRE" "$(bash_json 'ls')" "${SH_ENV[@]}")
[ "$(decision "$o")" = deny ] && pass "another axonflow@ id does not disable this plugin" || fail "foreign id disabled: $o"
printf '%s' '{"enabledPlugins":{}}' > "$T/h/.claude/settings.json"
o=$(run_env "$PRE" "$(bash_json 'ls')" "${SH_ENV[@]}")
[ "$(decision "$o")" = deny ] && pass "an absent key is not a disable" || fail "absent key disabled: $o"
printf '%s' '{"enabledPlugins":{"axonflow@axonflow":false}}' > "$T/proj/.claude/settings.local.json"
printf '%s' '{"enabledPlugins":{"axonflow@axonflow":false}}' > "$T/proj/.claude/settings.json"
o=$(printf '%s' "$(jq -cn --arg d "$T/proj" '{tool_name: "Bash", tool_input: {command: "ls"}, cwd: $d}')" | (cd "$T/proj" && env HOME="$T/h" XDG_CACHE_HOME="$T/h/.cache" AXONFLOW_CONFIG_DIR="$T/h/.config/axonflow" CLAUDE_PROJECT_DIR="$T/proj" "${SH_ENV[@]}" "$PRE" 2>/dev/null))
[ "$(decision "$o")" = deny ] && pass "a project or local settings disable (cwd or CLAUDE_PROJECT_DIR) does not stand the hooks down" || fail "project-scope disable honored: $o"
printf '%s' '{"enabledPlugins":{"axonflow@axonflow":false}}' > "$T/h/.claude/settings.json"
o=$(run_env "$PRE" "$(bash_json 'ls')" "${SH_ENV[@]}")
[ -z "$o" ] && pass "user-scope disable: the pre hook stands down" || fail "still active: $o"
o=$(run_env "$PRE" "$(bash_json 'rm -rf /')" "${SH_ENV[@]}")
[ -z "$o" ] && pass "disabled means off (the seatbelt is part of the plugin)" || fail "disabled plugin still answered: $o"
o=$(run_env "$POST" "$post_json" "${SH_ENV[@]}")
[ -z "$o" ] && pass "user-scope disable: the post hook stands down" || fail "post active: $o"
o=$(printf '%s' '{"session_id":"s-dis"}' | env HOME="$T/h" XDG_CACHE_HOME="$T/h/.cache" AXONFLOW_CONFIG_DIR="$T/h/.config/axonflow" "$START" 2>/dev/null)
[ -z "$o" ] && pass "user-scope disable: SessionStart stands down" || fail "session-start active: $o"
ln -sf "$T/h/.claude/settings.json" "$T/h/.claude/link.json"; mv "$T/h/.claude/settings.json" "$T/h/.claude/real.json"; ln -s "$T/h/.claude/real.json" "$T/h/.claude/settings.json"
o=$(run_env "$PRE" "$(bash_json 'ls')" "${SH_ENV[@]}")
[ "$(decision "$o")" = deny ] && pass "a symlinked settings file is not trusted as a disable" || fail "symlinked settings honored: $o"
rm -f "$T/h/.claude/settings.json"; printf '%s' '{"enabledPlugins":{"axonflow@axonflow":true}}' > "$T/h/.claude/settings.json"
o=$(run_env "$PRE" "$(bash_json 'ls')" "${SH_ENV[@]}")
[ "$(decision "$o")" = deny ] && pass "re-enabled: the hook answers again" || fail "re-enable ignored: $o"

echo "--- seatbelt: the user's break-glass, and the no-jq fallback ---"
fresh
o=$(run_env "$PRE" "$(bash_json 'rm -rf ~')" AXONFLOW_SEATBELT=off)
[ "$(decision "$o")" != deny ] && pass "AXONFLOW_SEATBELT=off lets the user run it" || fail "break-glass ignored: $o"
grep -q 'off by AXONFLOW_SEATBELT' "$T/h/.config/axonflow/degraded-audit.jsonl" && pass "the break-glass call is logged" || fail "break-glass not logged"
mkdir -p "$T/nojq"; for b in bash sh sed head tr grep awk cat date dirname basename mkdir chmod LC_ALL env printf cut wc stat; do p=$(command -v "$b" 2>/dev/null) && ln -sf "$p" "$T/nojq/$b"; done
o=$(printf '%s' '{"tool_name":"Bash","tool_input":{"command":"sudo rm -rf \"$HOME\""}}' | env -i HOME="$T/h" PATH="$T/nojq" /bin/bash "$PRE" 2>/dev/null)
[ "$(printf '%s' "$o" | sed -n 's/.*"permissionDecision":"\([a-z]*\)".*/\1/p')" = deny ] && pass "without jq the seatbelt still denies" || fail "no-jq seatbelt: $o"
o=$(printf '%s' '{"tool_name":"Bash","tool_input":{"command":"ls -la"}}' | env -i HOME="$T/h" PATH="$T/nojq" AXONFLOW_ENDPOINT=http://127.0.0.1:1 /bin/bash "$PRE" 2>/dev/null)
case "$o" in *deny*) fail "no-jq false positive: $o" ;; *) pass "without jq an ordinary command is not denied by the seatbelt" ;; esac

echo "--- the local log: redaction, symlink refusal, Retry-After ---"
fresh
run_hook "$PRE" "$(bash_json 'curl -H "Authorization: Bearer abcdefghijklmnop" --data password=hunter2hunter2' s-red)" >/dev/null
head_line=$(tail -1 "$T/h/.config/axonflow/degraded-audit.jsonl" | jq -r .statement_head)
case "$head_line" in *abcdefghijklmnop*|*hunter2hunter2*) fail "secret kept in the log head: $head_line" ;; *REDACTED*) pass "likely secrets are redacted in the log head" ;; *) fail "log head: $head_line" ;; esac
fresh; mkdir -p "$T/h/.config/axonflow"; : > "$T/target"; ln -s "$T/target" "$T/h/.config/axonflow/degraded-audit.jsonl"
run_hook "$PRE" "$(bash_json 'ls' s-sym)" >/dev/null
[ ! -s "$T/target" ] && pass "a symlinked log is never written through" || fail "wrote through a symlinked log"
hdr="$T/hdr"; printf 'HTTP/1.1 429 Too Many Requests\r\nRetry-After: 30\r\n\r\n' > "$hdr"; printf '%s' '{"limit_type":"per_minute"}' > "$T/body"
dl=$(HOME="$T/h" XDG_CACHE_HOME="$T/h/.cache" bash -c '. "$1"; axonflow_handle_envelope_response 429 "$2" "$3" 2>/dev/null; awk "{print \$1}" "$XDG_CACHE_HOME/axonflow/throttle-until"' _ "$PLUGIN_DIR/scripts/upgrade-prompt.sh" "$T/body" "$hdr")
left=$(( dl - $(date -u +%s) ))
[ "$left" -ge 25 ] && [ "$left" -le 31 ] && pass "Retry-After (mixed case) is honored on this awk ($left s)" || fail "Retry-After ignored: $left s left"

echo ""
echo "degraded-mode tests: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
