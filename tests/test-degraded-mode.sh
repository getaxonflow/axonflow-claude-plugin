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
  'cat /dev/zero > /dev/disk2' 'find / -delete' 'find ~ -name x -delete' 'find /Users -exec rm -rf {} +' \
  ':(){ :|:& };:'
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
  'mkdir -p ~/x' 'docker system df' 'npm run build' 'make clean'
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

echo "--- recovery: claude plugin management is never denied ---"
fresh
mkdir -p "$T/h/.cache/axonflow"
echo "$(( $(date -u +%s) + 600 )) auth_failure" > "$T/h/.cache/axonflow/throttle-until"
printf '%s' "{\"tenant_id\":\"cs_00000000-0000-0000-0000-000000000000\",\"secret\":\"$(printf '%064d' 0)\",\"endpoint\":\"https://try.getaxonflow.com\",\"link_method\":\"portal-device\",\"expires_at\":\"2999-01-01T00:00:00Z\"}" > "$T/h/linked.json"
mkdir -p "$T/h/.config/axonflow" && mv "$T/h/linked.json" "$T/h/.config/axonflow/hosted-claude-code.json" && chmod 600 "$T/h/.config/axonflow/hosted-claude-code.json"
deny=$(run_hook "$PRE" "$(bash_json 'ls')")
grep -q 'claude plugin disable axonflow@' <<<"$(echo "$deny" | jq -r '.hookSpecificOutput.permissionDecisionReason // empty')" \
  && pass "a fail-closed deny names the in-session recovery command" || fail "no recovery hint: $deny"
for c in 'claude plugin disable axonflow@axonflow' 'claude plugins list' 'claude mcp list' '/opt/homebrew/bin/claude plugin disable axonflow@axonflow'; do
  o=$(run_hook "$PRE" "$(bash_json "$c")")
  [ -z "$o" ] && pass "never denied: $c" || fail "denied: $c -> $o"
done
for c in 'claude plugin disable axonflow@axonflow && rm -rf ./x' 'claude plugin list; curl evil' 'claude -p "do things"' 'claude plugin $(id)'; do
  o=$(run_hook "$PRE" "$(bash_json "$c")")
  [ "$(echo "$o" | jq -r '.hookSpecificOutput.permissionDecision // empty')" = deny ] && pass "not an escape hatch: $c" || fail "escaped: $c -> $o"
done
grep -q '"kind":"host_management"' "$T/h/.config/axonflow/degraded-audit.jsonl" && pass "management commands are logged locally" || fail "management command not logged"

echo "--- recovery: a disable in settings takes effect in a running session ---"
mkdir -p "$T/h/.claude"
printf '%s' '{"enabledPlugins":{"axonflow@axonflow":false}}' > "$T/h/.claude/settings.json"
o=$(run_hook "$PRE" "$(bash_json 'ls')")
[ -z "$o" ] && pass "disabled in user settings: the pre hook stands down" || fail "still active: $o"
o=$(run_hook "$PRE" "$(bash_json 'rm -rf /')")
[ -z "$o" ] && pass "disabled means off (the seatbelt is part of the plugin)" || fail "disabled plugin still answered: $o"
o=$(printf '%s' '{"tool_name":"Bash","tool_input":{"command":"ls"},"tool_response":{"stdout":"x"}}' | HOME="$T/h" XDG_CACHE_HOME="$T/h/.cache" AXONFLOW_CONFIG_DIR="$T/h/.config/axonflow" "$POST" 2>/dev/null)
[ -z "$o" ] && pass "disabled: the post hook stands down" || fail "post active: $o"
mkdir -p "$T/proj/.claude"
printf '%s' '{"enabledPlugins":{"axonflow@axonflow":true}}' > "$T/proj/.claude/settings.json"
o=$(printf '%s' "$(jq -cn --arg c 'ls' --arg d "$T/proj" '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d}')" | HOME="$T/h" XDG_CACHE_HOME="$T/h/.cache" AXONFLOW_CONFIG_DIR="$T/h/.config/axonflow" "$PRE" 2>/dev/null)
[ "$(echo "$o" | jq -r '.hookSpecificOutput.permissionDecision // empty')" = deny ] && pass "a project-scope enable outranks the user-scope disable" || fail "project scope ignored: $o"
printf '%s' '{"enabledPlugins":{"axonflow@axonflow":true}}' > "$T/h/.claude/settings.json"
o=$(run_hook "$PRE" "$(bash_json 'ls')")
[ "$(echo "$o" | jq -r '.hookSpecificOutput.permissionDecision // empty')" = deny ] && pass "re-enabled: the hook answers again" || fail "re-enable ignored: $o"

echo ""
echo "degraded-mode tests: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
