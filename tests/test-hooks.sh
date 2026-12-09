#!/usr/bin/env bash
# Regression tests for AxonFlow Claude Code plugin hooks.
# Tests the pre-tool-check.sh and post-tool-audit.sh scripts
# against a mock MCP server (or live AxonFlow if running).
#
# Usage:
#   ./tests/test-hooks.sh              # Uses mock server (no AxonFlow needed)
#   ./tests/test-hooks.sh --live       # Tests against live AxonFlow on localhost:8080
set -euo pipefail

# Hermetic: the hooks' credential resolvers honor AXONFLOW_CONFIG_DIR — a
# host value pointing at a dir with real credential files would leak into
# every leg below, which only override HOME/XDG paths.
unset AXONFLOW_CONFIG_DIR

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PLUGIN_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PRE_HOOK="$PLUGIN_DIR/scripts/pre-tool-check.sh"
POST_HOOK="$PLUGIN_DIR/scripts/post-tool-audit.sh"

PASS=0
FAIL=0
MOCK_PID=""
# MOCK_PORT is allocated dynamically by start_mock_server so consecutive test
# runs don't collide on TIME_WAIT (issue #85). Initialized empty here so the
# unset-set check in start_mock_server doesn't trip set -u.
MOCK_PORT=""

# --- Test Helpers ---

assert_eq() {
    local desc="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        echo "  PASS: $desc"
        ((PASS++)) || true
    else
        echo "  FAIL: $desc (expected '$expected', got '$actual')"
        ((FAIL++)) || true
    fi
}

assert_contains() {
    local desc="$1" haystack="$2" needle="$3"
    if echo "$haystack" | grep -q "$needle"; then
        echo "  PASS: $desc"
        ((PASS++)) || true
    else
        echo "  FAIL: $desc (expected '$needle' in output)"
        ((FAIL++)) || true
    fi
}

assert_not_contains() {
    local desc="$1" haystack="$2" needle="$3"
    if echo "$haystack" | grep -qF "$needle"; then
        echo "  FAIL: $desc (did not expect '$needle' in output)"
        ((FAIL++)) || true
    else
        echo "  PASS: $desc"
        ((PASS++)) || true
    fi
}

assert_empty() {
    local desc="$1" actual="$2"
    if [ -z "$actual" ]; then
        echo "  PASS: $desc"
        ((PASS++)) || true
    else
        echo "  FAIL: $desc (expected empty, got '$actual')"
        ((FAIL++)) || true
    fi
}

# --- Mock MCP Server ---
# A tiny HTTP server that returns configurable JSON-RPC responses.

assert_file_exists() {
    local desc="$1" path="$2"
    if [ -f "$path" ]; then
        echo "  PASS: $desc"
        ((PASS++)) || true
    else
        echo "  FAIL: $desc (file not found: $path)"
        ((FAIL++)) || true
    fi
}

assert_file_not_exists() {
    local desc="$1" path="$2"
    if [ ! -f "$path" ]; then
        echo "  PASS: $desc"
        ((PASS++)) || true
    else
        echo "  FAIL: $desc (file should not exist: $path)"
        ((FAIL++)) || true
    fi
}

assert_json_field() {
    local desc="$1" json="$2" field="$3" expected="${4:-}"
    local val
    val=$(echo "$json" | jq -r ".$field // empty" 2>/dev/null || echo "")
    if [ -z "$val" ]; then
        echo "  FAIL: $desc (field .$field missing or empty)"
        ((FAIL++)) || true
    elif [ -n "$expected" ] && [ "$val" != "$expected" ]; then
        echo "  FAIL: $desc (.$field = '$val', expected '$expected')"
        ((FAIL++)) || true
    else
        echo "  PASS: $desc"
        ((PASS++)) || true
    fi
}

# --- Mock MCP Server ---
# A tiny HTTP server that returns configurable JSON-RPC responses.
# Also handles /health and /v1/ping for telemetry tests.

TELEMETRY_CAPTURE_FILE=""

start_mock_server() {
    TELEMETRY_CAPTURE_FILE=$(mktemp)
    local port_file
    port_file=$(mktemp)
    # Python mock server that responds based on the statement content. Binds
    # to port 0 (ephemeral) and writes the assigned port back so the rest of
    # the test reads the actual port — prevents TIME_WAIT collisions between
    # consecutive runs that previously caused storm-of-failures in run N+1
    # after run N (issue #85).
    python3 -c "
import http.server, json, sys, os as _os, threading as _threading

TELEMETRY_FILE = '$TELEMETRY_CAPTURE_FILE'
PORT_FILE = '$port_file'

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == '/health':
            resp = {'version': '7.0.1', 'status': 'healthy'}
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps(resp).encode())
        elif self.path == '/v1/ping/last':
            try:
                with open(TELEMETRY_FILE, 'r') as f:
                    data = f.read()
                self.send_response(200)
                self.send_header('Content-Type', 'application/json')
                self.end_headers()
                self.wfile.write(data.encode())
            except:
                self.send_response(404)
                self.end_headers()
        else:
            self.send_response(404)
            self.end_headers()

    def do_POST(self):
        length = int(self.headers.get('Content-Length', 0))
        raw = self.rfile.read(length) if length > 0 else b''

        # Telemetry ping endpoint. Concurrent POSTs from backgrounded probes
        # in pre-tool-check.sh + the foreground telemetry test can race on
        # TELEMETRY_FILE. Use atomic write (tmp + rename) so a partial /
        # interleaved write from a concurrent thread can't appear to a
        # reader as a truncated file (issue #85 — caused 'sdk field missing'
        # failures in the 'payload has required fields' test).
        if self.path == '/v1/ping':
            tmp = TELEMETRY_FILE + '.' + str(_os.getpid()) + '.' + str(_threading.get_ident()) + '.tmp'
            with open(tmp, 'w') as f:
                f.write(raw.decode('utf-8', errors='replace'))
                f.flush()
                _os.fsync(f.fileno())
            _os.replace(tmp, TELEMETRY_FILE)
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(b'{\"ok\":true}')
            return

        body = json.loads(raw) if raw else {}

        params = body.get('params', {})
        tool_name = params.get('name', '')
        args = params.get('arguments', {})
        statement = args.get('statement', '')

        # Simulate different responses based on statement content.
        # v0.3.1: additional trigger strings for the v0.3.0 decision matrix
        # that was untested.
        if 'FAIL_CLOSED_METHOD' in statement:
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'error': {'code': -32601, 'message': 'Method not found'}}
        elif 'FAIL_CLOSED_PARAMS' in statement:
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'error': {'code': -32602, 'message': 'Invalid params'}}
        elif 'FAIL_OPEN_INTERNAL' in statement:
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'error': {'code': -32603, 'message': 'Internal error'}}
        elif 'FAIL_OPEN_PARSE' in statement:
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'error': {'code': -32700, 'message': 'Parse error'}}
        elif 'FAIL_OPEN_UNKNOWN' in statement:
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'error': {'code': -99999, 'message': 'Unknown code'}}
        elif 'AUTH_ERROR' in statement:
            # JSON-RPC auth error
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'error': {'code': -32001, 'message': 'Authentication failed'}}
        elif 'HTTP_401_WITH_32001' in statement:
            # HTTP 401 with a JSON-RPC -32001 body — the documented #2275
            # follow-up carve-out: the throttle path MUST NOT swallow this
            # response. The plugin must route through the -32001 fail-closed
            # deny branch (issue #1545 Direction 3) so the operator sees
            # the auth failure as a structured deny, not 5 minutes of silent
            # fall-open.
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'error': {'code': -32001, 'message': 'Authentication failed'}}
            self.send_response(401)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps(resp).encode())
            return
        elif 'HTTP_401_NO_32001' in statement:
            # HTTP 401 with a non-32001 body shape — the standard #2275
            # throttle path: plugin stamps `throttle-until` + fires the
            # once-per-day credential-refresh nudge to stderr + exits 0
            # (fall-open). This is the auth-storm prevention path.
            resp = {'error': 'invalid credentials'}
            self.send_response(401)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps(resp).encode())
            return
        elif 'LIMIT_ENVELOPE_RESULT' in statement:
            # The Community SaaS Free-tier cap answered as a JSON-RPC RESULT with
            # isError and no 'allowed' (measured on v11.0.0-rc, proxy.go:163).
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'result': {'content': [{'type': 'text', 'text': json.dumps({'error': 'Daily request limit reached. Resets at midnight UTC.', 'limit_type': 'daily_quota', 'tier': 'Free', 'limit': 25, 'remaining': 0, 'window': 'daily_utc', 'upgrade': {'tier': 'Pro', 'wording': 'W3Y-TEST-WORDING Free tier limit reached', 'buy_url': 'https://example.invalid/pricing'}})}], 'isError': True}}
        elif 'RESULT_NO_ALLOWED' in statement:
            # A policy result that carries no boolean 'allowed'.
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'result': {'content': [{'type': 'text', 'text': json.dumps({'decision_id': 'no-decision'})}]}}
        elif 'PLAN_LIMIT_429' in statement:
            # A Hosted limit envelope that names the plan (plan_display_name,
            # period_resets_at, upgrade_url); PLAN_LIMIT_429_HOSTILE sends
            # values the plugin must not print as sent.
            env = {'error': 'Monthly governed-event allowance reached.', 'limit_type': 'monthly_governed_events', 'tier': 'HostedTeam', 'plan': 'hosted_team', 'plan_display_name': 'Hosted Team', 'limit': 1500000, 'limit_reached_at': '2098-12-20T10:00:00Z', 'period_resets_at': '2099-01-01T00:00:00Z', 'upgrade_url': 'https://getaxonflow.com/saas-pricing/'}
            if 'HOSTILE' in statement:
                env.update({'plan_display_name': 'Hosted\u001b[31m Team\nInjected', 'period_resets_at': 'soon; rm -rf ~', 'upgrade_url': 'https://evil.example/phish'})
            self.send_response(429)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps(env).encode())
            return
        elif 'HTTP_429_ENVELOPE' in statement:
            # The cap envelope on HTTP 429, JSON-RPC wrapped, with Retry-After.
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'result': {'content': [{'type': 'text', 'text': json.dumps({'error': 'Daily request limit reached. Resets at midnight UTC.', 'limit_type': 'daily_quota', 'tier': 'Free', 'limit': 25, 'remaining': 0, 'window': 'daily_utc', 'upgrade': {'tier': 'Pro', 'wording': 'W3Y-TEST-WORDING Free tier limit reached', 'buy_url': 'https://example.invalid/pricing'}})}], 'isError': True}}
            self.send_response(429)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Retry-After', '60')
            self.end_headers()
            self.wfile.write(json.dumps(resp).encode())
            return
        elif 'HTTP_429_MONTHLY' in statement:
            # The Hosted MCP route's monthly cap: JSON-RPC -32043 on HTTP 429,
            # the limit named only in X-Axonflow-Tier-Limit (no limit_type in
            # the body; enterprise platform/agent/mcp_server_handler.go).
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'error': {'code': -32043, 'message': 'Monthly hosted governance allowance reached.'}}
            self.send_response(429)
            self.send_header('Content-Type', 'application/json')
            self.send_header('X-Axonflow-Tier-Limit', 'monthly_governed_events')
            self.end_headers()
            self.wfile.write(json.dumps(resp).encode())
            return
        elif 'HTTP_429_PER_MINUTE' in statement:
            # A per-minute limit envelope on HTTP 429 with Retry-After (a paid tenant's burst).
            resp = {'error': 'Per-minute request limit reached.', 'limit_type': 'per_minute', 'tier': 'Hosted Starter', 'limit': 25}
            self.send_response(429)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Retry-After', '30')
            self.end_headers()
            self.wfile.write(json.dumps(resp).encode())
            return
        elif 'HTTP_429_PLAIN' in statement:
            # A bare 429 with no envelope and no Retry-After.
            self.send_response(429)
            self.send_header('Content-Type', 'text/plain')
            self.end_headers()
            self.wfile.write(b'Too Many Requests')
            return
        elif 'BLOCKED' in statement:
            # Policy blocks the command
            result_text = json.dumps({'allowed': False, 'block_reason': 'Test policy violation', 'policies_evaluated': 10})
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'result': {'content': [{'type': 'text', 'text': result_text}]}}
        elif 'REQUIRES_REDACT' in statement:
            # PII under a redact-action policy: allowed but requires redaction (#2746)
            redacted = statement.replace('REQUIRES_REDACT', '[REDACTED]')
            result_text = json.dumps({'allowed': True, 'requires_redaction': True, 'redacted_statement': redacted, 'decision_id': 'test-redact-decision'})
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'result': {'content': [{'type': 'text', 'text': result_text}]}}
        elif tool_name == 'audit_tool_call':
            result_text = json.dumps({'recorded': True, 'tool_name': args.get('tool_name', 'test')})
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'result': {'content': [{'type': 'text', 'text': result_text}]}}
        elif tool_name == 'check_output' and 'LIMIT_ENVELOPE_RESULT' in args.get('message', ''):
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'result': {'content': [{'type': 'text', 'text': json.dumps({'error': 'Daily request limit reached. Resets at midnight UTC.', 'limit_type': 'daily_quota', 'tier': 'Free', 'limit': 25, 'remaining': 0, 'window': 'daily_utc', 'upgrade': {'tier': 'Pro', 'wording': 'W3Y-TEST-WORDING Free tier limit reached', 'buy_url': 'https://example.invalid/pricing'}})}], 'isError': True}}
        elif tool_name == 'check_output' and 'RESULT_NO_ALLOWED' in args.get('message', ''):
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'result': {'content': [{'type': 'text', 'text': json.dumps({'decision_id': 'no-decision'})}]}}
        elif tool_name == 'check_output' and 'OUTPUT_BLOCKED' in args.get('message', ''):
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'result': {'content': [{'type': 'text', 'text': json.dumps({'allowed': False, 'block_reason': 'Test output block', 'policies_evaluated': 5})}]}}
        elif tool_name == 'check_output':
            msg = args.get('message', '')
            if 'SSN' in msg or '123-45' in msg:
                result_text = json.dumps({'allowed': True, 'redacted_message': 'SSN: [REDACTED]', 'policies_evaluated': 5})
            else:
                result_text = json.dumps({'allowed': True, 'policies_evaluated': 5})
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'result': {'content': [{'type': 'text', 'text': result_text}]}}
        else:
            # Default: allow
            result_text = json.dumps({'allowed': True, 'policies_evaluated': 10})
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'result': {'content': [{'type': 'text', 'text': result_text}]}}

        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.end_headers()
        self.wfile.write(json.dumps(resp).encode())

    def log_message(self, format, *args):
        pass  # Suppress logs

# ThreadingHTTPServer handles concurrent requests. The previous single-threaded
# HTTPServer caused intermittent test failures (issue #85) because
# pre-tool-check.sh backgrounds version-check.sh which probes /health
# concurrently with the next test's foreground curl. With a sequential server
# the foreground request queued behind the backgrounded one and could time out
# under load, producing the swinging-failure-count pattern (0/0/15 etc).
#
# Python's default request_queue_size (socket listen backlog) is 5, which
# is too small for the load this test creates (14+ POSTs + 6+ backgrounded
# /health probes in rapid succession). On macOS, an undersized backlog
# makes the kernel drop new SYNs once the queue fills, surfacing in curl
# as 'Connection timed out' on a perfectly healthy server. Bumping to 256
# eliminated the remaining intermittent /v1/ping POST timeouts.
class S(http.server.ThreadingHTTPServer):
    request_queue_size = 256
    allow_reuse_address = True
srv = S(('127.0.0.1', 0), Handler)
with open(PORT_FILE, 'w') as _f:
    _f.write(str(srv.server_address[1]))
srv.serve_forever()
" &
    MOCK_PID=$!

    # Wait for the server to write its assigned port. Without this the test
    # would race the Python startup; a slow CI runner could let the first
    # few hook calls fire before MOCK_PORT was resolvable.
    local attempts=0
    while [ "$attempts" -lt 50 ]; do
        if [ -s "$port_file" ]; then
            MOCK_PORT=$(cat "$port_file")
            break
        fi
        attempts=$((attempts + 1))
        sleep 0.1
    done
    rm -f "$port_file"
    if [ -z "$MOCK_PORT" ]; then
        echo "FATAL: mock server did not write its port after 5s" >&2
        return 1
    fi

    # Readiness probe — confirm the bound port is actually accepting requests.
    attempts=0
    while [ "$attempts" -lt 30 ]; do
        if curl -sf -o /dev/null --max-time 1 "http://127.0.0.1:$MOCK_PORT/health" 2>/dev/null; then
            return 0
        fi
        attempts=$((attempts + 1))
        sleep 0.1
    done
    echo "FATAL: mock server did not respond on port $MOCK_PORT after 3s" >&2
    return 1
}

stop_mock_server() {
    if [ -n "$MOCK_PID" ]; then
        kill "$MOCK_PID" 2>/dev/null || true
        wait "$MOCK_PID" 2>/dev/null || true
    fi
    if [ -n "$TELEMETRY_CAPTURE_FILE" ] && [ -f "$TELEMETRY_CAPTURE_FILE" ]; then
        rm -f "$TELEMETRY_CAPTURE_FILE"
    fi
}

# --- Setup ---

if [ "${1:-}" = "--live" ]; then
    echo "=== Running against live AxonFlow ==="
    ENDPOINT="${AXONFLOW_ENDPOINT:-http://localhost:8080}"
    AUTH="${AXONFLOW_AUTH:-$(echo -n 'demo:demo-secret' | base64)}"
else
    echo "=== Running against mock MCP server ==="
    start_mock_server
    trap stop_mock_server EXIT
    ENDPOINT="http://127.0.0.1:$MOCK_PORT"
    AUTH=""
fi

export AXONFLOW_ENDPOINT="$ENDPOINT"
export AXONFLOW_AUTH="$AUTH"

# Suppress telemetry during hook tests — telemetry-ping.sh is backgrounded
# from pre-tool-check.sh, so without this, every hook test would attempt a
# real ping to checkpoint.getaxonflow.com. The dedicated telemetry test
# section below explicitly unsets this to test the telemetry path.
export AXONFLOW_TELEMETRY=off

echo ""

# ============================================================
# PreToolUse Hook Tests
# ============================================================

echo "--- PreToolUse: allowed:true → allow ---"
OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"echo hello"}}' | "$PRE_HOOK" 2>/dev/null)
EXIT_CODE=$?
assert_eq "Exit code is 0" "0" "$EXIT_CODE"
assert_empty "No output (silent allow)" "$OUTPUT"

echo ""
echo "--- PreToolUse: allowed:false → deny ---"
OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"BLOCKED rm -rf /"}}' | "$PRE_HOOK" 2>/dev/null)
EXIT_CODE=$?
assert_eq "Exit code is 0 (structured deny)" "0" "$EXIT_CODE"
assert_contains "Has permissionDecision" "$OUTPUT" "permissionDecision"
assert_contains "Decision is deny" "$OUTPUT" '"deny"'
assert_contains "Has policy reason" "$OUTPUT" "policy violation"

echo ""
echo "--- PreToolUse: requires_redaction:true → deny with redacted content ---"
if [ "${1:-}" = "--live" ]; then
    echo "  SKIP: mock-only trigger (REQUIRES_REDACT sentinel not recognized by real agent)"
    ((PASS++)) || true
else
    OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"echo REQUIRES_REDACT SSN here"}}' | "$PRE_HOOK" 2>/dev/null)
    EXIT_CODE=$?
    assert_eq "Exit code is 0 (structured deny)" "0" "$EXIT_CODE"
    assert_contains "Has permissionDecision" "$OUTPUT" "permissionDecision"
    assert_contains "Decision is deny" "$OUTPUT" '"deny"'
    assert_contains "Has permissionDecisionReason mentioning PII" "$OUTPUT" "PII"
    assert_contains "Has additionalContext with redacted version" "$OUTPUT" "additionalContext"
    assert_contains "additionalContext contains redacted marker" "$OUTPUT" "REDACTED"
fi

echo ""
echo "--- PreToolUse: requires_redaction:true for Write → deny with content only ---"
if [ "${1:-}" = "--live" ]; then
    echo "  SKIP: mock-only trigger (REQUIRES_REDACT sentinel not recognized by real agent)"
    ((PASS++)) || true
else
    OUTPUT=$(printf '{"tool_name":"Write","tool_input":{"file_path":"/tmp/test.txt","content":"REQUIRES_REDACT secret value here"}}' | "$PRE_HOOK" 2>/dev/null)
    EXIT_CODE=$?
    assert_eq "Exit code is 0" "0" "$EXIT_CODE"
    assert_contains "Write deny has additionalContext" "$OUTPUT" "additionalContext"
    assert_contains "Write additionalContext contains redacted marker" "$OUTPUT" "REDACTED"
    assert_empty "Write additionalContext must not leak file path" "$(echo "$OUTPUT" | grep -F '/tmp/test.txt' || true)"
    assert_empty "Write additionalContext must not contain unredacted PII token" "$(echo "$OUTPUT" | grep -F 'REQUIRES_REDACT' || true)"
fi

echo ""
echo "--- PreToolUse: JSON-RPC auth error → deny ---"
if [ "${1:-}" = "--live" ]; then
    echo "  SKIP: Auth error test only works with mock server (live AxonFlow has no AUTH_ERROR trigger)"
    ((PASS++)) || true
else
    OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"AUTH_ERROR test"}}' | "$PRE_HOOK" 2>/dev/null)
    EXIT_CODE=$?
    assert_eq "Exit code is 0" "0" "$EXIT_CODE"
    assert_contains "Has permissionDecision" "$OUTPUT" "permissionDecision"
    assert_contains "Decision is deny" "$OUTPUT" '"deny"'
    # v1.5.3: the -32001 deny reason is now actionable — it names the exact env
    # vars to set and states the fail-closed posture (not the old generic
    # "governance blocked / Fix AxonFlow configuration").
    assert_contains "Names AXONFLOW_AUTH in deny reason" "$OUTPUT" "AXONFLOW_AUTH"
    assert_contains "States fail-closed posture" "$OUTPUT" "fail-closed"
fi

echo ""
echo "--- PreToolUse: -32001 + AXONFLOW_FAIL_OPEN_ON_AUTH_ERROR=1 → break-glass allow ---"
# v1.5.3 documented break-glass: an operator can opt OUT of fail-closed while
# fixing the credential. Default stays fail-closed (tested above); with the
# flag set, the same -32001 yields a silent allow (exit 0, no deny) plus a
# loud stderr warning.
if [ "${1:-}" = "--live" ]; then
    echo "  SKIP: mock-only trigger"
    ((PASS++)) || true
else
    OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"AUTH_ERROR test"}}' | \
        AXONFLOW_FAIL_OPEN_ON_AUTH_ERROR=1 "$PRE_HOOK" 2>${TMPDIR:-/tmp}/axonflow-breakglass-stderr.$$)
    EXIT_CODE=$?
    assert_eq "Exit code is 0 (break-glass allow)" "0" "$EXIT_CODE"
    assert_empty "No deny decision under break-glass (silent allow)" "$OUTPUT"
    assert_contains "Loud stderr warning emitted" "$(cat ${TMPDIR:-/tmp}/axonflow-breakglass-stderr.$$ 2>/dev/null)" "WITHOUT GOVERNANCE"
    rm -f ${TMPDIR:-/tmp}/axonflow-breakglass-stderr.$$
fi

echo ""
echo "--- PreToolUse: HTTP 401 + JSON-RPC -32001 → deny (carve-out) ---"
# Regression guard for the v1.5.1 → v1.5.2 carve-out: the v1.5.1 fix wired
# axonflow_handle_auth_failure ahead of the JSON-RPC parser, so an HTTP 401
# whose body carries the documented -32001 envelope would have fallen
# through the throttle path (exit 0, no deny) — losing the pre-existing
# fail-closed semantics. The carve-out in pre-tool-check.sh inspects the
# JSON-RPC code BEFORE calling axonflow_handle_auth_failure and skips the
# throttle path when code == -32001, so the deny branch fires unchanged.
#
# Each invocation gets an isolated XDG_CACHE_HOME so a 401 from a prior
# test doesn't pre-stamp the throttle file and steal this test's exit
# path (`axonflow_throttle_active` would short-circuit before reaching
# either branch).
if [ "${1:-}" = "--live" ]; then
    echo "  SKIP: mock-only trigger"
    ((PASS++)) || true
else
    TMP_CACHE_32001=$(mktemp -d -t axonflow-32001.XXXXXX)
    OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"HTTP_401_WITH_32001 test"}}' | \
        XDG_CACHE_HOME="$TMP_CACHE_32001" "$PRE_HOOK" 2>/dev/null)
    EXIT_CODE=$?
    assert_eq "Exit code is 0 (structured deny output)" "0" "$EXIT_CODE"
    assert_contains "Has permissionDecision" "$OUTPUT" "permissionDecision"
    assert_contains "Decision is deny (carve-out preserves -32001 semantics)" "$OUTPUT" '"deny"'
    assert_contains "Names AXONFLOW_AUTH in deny reason" "$OUTPUT" "AXONFLOW_AUTH"
    # Belt-and-suspenders: the throttle file MUST NOT be stamped on the
    # -32001 carve-out path. If it were, a subsequent (legitimate) call
    # would be silenced by axonflow_throttle_active.
    assert_file_not_exists "throttle-until NOT stamped on -32001 carve-out" \
        "$TMP_CACHE_32001/axonflow/throttle-until"
    rm -rf "$TMP_CACHE_32001"
fi

echo ""
echo "--- PreToolUse: HTTP 401 without -32001 → allow (throttle path) ---"
# Sibling guard: an HTTP 401 whose body is NOT a -32001 JSON-RPC envelope
# still routes through axonflow_handle_auth_failure → throttle + fall-open
# (exit 0, no deny output). Confirms the carve-out's predicate is narrow
# enough not to swallow the auth-storm prevention path itself.
if [ "${1:-}" = "--live" ]; then
    echo "  SKIP: mock-only trigger"
    ((PASS++)) || true
else
    TMP_CACHE_401=$(mktemp -d -t axonflow-401.XXXXXX)
    OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"HTTP_401_NO_32001 test"}}' | \
        XDG_CACHE_HOME="$TMP_CACHE_401" "$PRE_HOOK" 2>/dev/null)
    EXIT_CODE=$?
    assert_eq "Exit code is 0 (fall-open)" "0" "$EXIT_CODE"
    assert_not_contains "No deny (auth-storm throttle path runs)" "$OUTPUT" '"deny"'
    assert_contains "Self-hosted 401: the call runs with the warning" "$OUTPUT" "rejected this plugin's credential (HTTP 401)"
    assert_file_exists "throttle-until IS stamped on plain 401" \
        "$TMP_CACHE_401/axonflow/throttle-until"
    rm -rf "$TMP_CACHE_401"
fi

echo ""
echo "--- PreToolUse: network failure → allow (fail-open) ---"
# Run hook in a subshell with overridden endpoint pointing to a port nothing listens on.
# The env var must apply to the hook process, not just the echo.
OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"echo test"}}' | AXONFLOW_ENDPOINT="http://127.0.0.1:19999" "$PRE_HOOK" 2>/dev/null)
EXIT_CODE=$?
assert_eq "Exit code is 0 (fail-open)" "0" "$EXIT_CODE"
assert_empty "No output (silent allow on network failure)" "$OUTPUT"

# v0.3.1 decision-matrix coverage (review finding H3)
# Claude Code hooks use JSON output with permissionDecision, not exit 2.

echo ""
echo "--- PreToolUse: -32601 method not found → deny ---"
if [ "${1:-}" = "--live" ]; then
    echo "  SKIP: mock-only trigger"
    ((PASS++)) || true
else
    OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"FAIL_CLOSED_METHOD"}}' | "$PRE_HOOK" 2>/dev/null)
    EXIT_CODE=$?
    assert_eq "Exit code is 0" "0" "$EXIT_CODE"
    assert_contains "Decision is deny" "$OUTPUT" '"deny"'
    assert_contains "Has governance blocked" "$OUTPUT" "governance blocked"
fi

echo ""
echo "--- PreToolUse: -32602 invalid params → deny ---"
if [ "${1:-}" = "--live" ]; then
    echo "  SKIP: mock-only trigger"
    ((PASS++)) || true
else
    OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"FAIL_CLOSED_PARAMS"}}' | "$PRE_HOOK" 2>/dev/null)
    assert_contains "Decision is deny" "$OUTPUT" '"deny"'
fi

echo ""
echo "--- PreToolUse: -32603 internal → exit 0 (fail-open, no deny) ---"
if [ "${1:-}" = "--live" ]; then
    echo "  SKIP: mock-only trigger"
    ((PASS++)) || true
else
    OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"FAIL_OPEN_INTERNAL"}}' | "$PRE_HOOK" 2>/dev/null)
    EXIT_CODE=$?
    assert_eq "Exit code is 0 (fail-open on -32603)" "0" "$EXIT_CODE"
    assert_empty "No output (no deny decision)" "$OUTPUT"
fi

echo ""
echo "--- PreToolUse: -32700 parse error → exit 0 (fail-open) ---"
if [ "${1:-}" = "--live" ]; then
    echo "  SKIP: mock-only trigger"
    ((PASS++)) || true
else
    OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"FAIL_OPEN_PARSE"}}' | "$PRE_HOOK" 2>/dev/null)
    assert_eq "Exit code is 0 (fail-open on -32700)" "0" "$?"
fi

echo ""
echo "--- PreToolUse: unknown error code → deny (fail closed) ---"
if [ "${1:-}" = "--live" ]; then
    echo "  SKIP: mock-only trigger"
    ((PASS++)) || true
else
    OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"FAIL_OPEN_UNKNOWN"}}' | "$PRE_HOOK" 2>/dev/null)
    assert_eq "Exit code is 0 (structured deny output)" "0" "$?"
    assert_contains "Decision is deny on an unknown JSON-RPC code" "$OUTPUT" '"deny"'
fi

# Over a Hosted request limit a tool call RUNS degraded (operator ruling
# 2026-12-06): no deny, one warning in systemMessage, a local log line, and
# the throttle stamp. Each limit trigger runs twice: as Hosted (linked, the
# default endpoint, and a curl shim that sends it to the mock) where it degrades,
# and self-hosted against the mock where it keeps the deny. A result without
# a boolean 'allowed' is not a limit and denies in both.
# Under the plugin's tests/.run/: the only PATH entries the hooks keep.
mkdir -p "$PLUGIN_DIR/tests/.run"
HOSTED_SHIM=$(mktemp -d "$PLUGIN_DIR/tests/.run/hshim.XXXXXX")
REAL_CURL=$(command -v curl)
cat > "$HOSTED_SHIM/curl" <<SHIM
#!/bin/bash
args=()
for a in "\$@"; do args+=("\${a//https:\/\/try.getaxonflow.com/$ENDPOINT}"); done
exec "$REAL_CURL" "\${args[@]}"
SHIM
chmod +x "$HOSTED_SHIM/curl"
hosted_hook() { # <hook> <json> <cache dir>: run a hook as linked Hosted, against the mock
    mkdir -p "$3/config"
    [ -f "$3/config/hosted-claude-code.json" ] || {
        printf '{"tenant_id":"cs_00000000-0000-0000-0000-000000000000","secret":"%064d","endpoint":"https://try.getaxonflow.com","link_method":"portal-device","expires_at":"2999-01-01T00:00:00Z"}' 0 >"$3/config/hosted-claude-code.json"
        chmod 600 "$3/config/hosted-claude-code.json"
    }
    printf '%s' "$2" | env -u AXONFLOW_ENDPOINT -u AXONFLOW_AUTH PATH="$HOSTED_SHIM:$PATH" \
        AXONFLOW_TELEMETRY=off AXONFLOW_PLUGIN_VERSION_CHECK=off XDG_CACHE_HOME="$3" AXONFLOW_CONFIG_DIR="$3/config" "$1" 2>"$3/stderr"
}
for trig in LIMIT_ENVELOPE_RESULT RESULT_NO_ALLOWED HTTP_429_ENVELOPE HTTP_429_MONTHLY HTTP_429_PER_MINUTE HTTP_429_PLAIN; do
    echo ""
    echo "--- PreToolUse: $trig ---"
    if [ "${1:-}" = "--live" ]; then
        echo "  SKIP: mock-only trigger"
        ((PASS++)) || true
        continue
    fi
    TMP_CAP=$(mktemp -d -t axonflow-cap.XXXXXX)
    # Self-hosted first: a limit keeps the deny, with the plain fact.
    OUTPUT=$(echo "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"$trig test\"}}" | \
        XDG_CACHE_HOME="$TMP_CAP" AXONFLOW_CONFIG_DIR="$TMP_CAP/config" "$PRE_HOOK" 2>/dev/null)
    assert_contains "Self-hosted: still a deny ($trig)" "$OUTPUT" '"deny"'
    if [ "$trig" != "RESULT_NO_ALLOWED" ]; then
        assert_contains "Self-hosted: the deny names the limit ($trig)" "$OUTPUT" "tool calls are blocked until"
        assert_not_contains "Self-hosted: no Free-tier wording ($trig)" "$OUTPUT" "Free-tier"
    fi
    rm -rf "$TMP_CAP"; TMP_CAP=$(mktemp -d -t axonflow-cap.XXXXXX)
    OUTPUT=$(hosted_hook "$PRE_HOOK" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"$trig test\"}}" "$TMP_CAP")
    EXIT_CODE=$?
    assert_eq "Exit code is 0" "0" "$EXIT_CODE"
    if [ "$trig" = "RESULT_NO_ALLOWED" ]; then
        assert_contains "Decision is deny ($trig: no decision is not a limit)" "$OUTPUT" '"deny"'
    else
        assert_not_contains "No deny over a limit ($trig)" "$OUTPUT" '"deny"'
        assert_contains "Degraded warning shown ($trig)" "$(echo "$OUTPUT" | jq -r '.systemMessage // empty')" "AxonFlow governance is OFF until"
        assert_not_contains "No Free-tier wording ($trig)" "$OUTPUT" "Free-tier"
        assert_file_exists "throttle-until stamped ($trig)" "$TMP_CAP/axonflow/throttle-until"
        assert_contains "Degraded call logged locally ($trig)" "$(cat "$TMP_CAP/config/degraded-audit.jsonl" 2>/dev/null)" '"kind":"limit"'
    fi
    case "$trig" in
        LIMIT_ENVELOPE_RESULT|HTTP_429_ENVELOPE)
            assert_contains "Limit prompt still prints ($trig)" "$(cat "$TMP_CAP/stderr")" "Daily governed-event limit reached (limit 25)"
            assert_not_contains "Server upsell wording not relayed ($trig)" "$(cat "$TMP_CAP/stderr")" "W3Y-TEST-WORDING" ;;
        HTTP_429_MONTHLY)
            assert_contains "Monthly cap named ($trig)" "$OUTPUT" "monthly governed-event allowance is used up"
            assert_contains "Monthly cap resets next month ($trig)" "$OUTPUT" "the start of next month"
            assert_eq "Monthly stamp type ($trig)" "monthly_governed_events" "$(awk '{print $2}' "$TMP_CAP/axonflow/throttle-until")" ;;
        HTTP_429_PER_MINUTE)
            assert_contains "Per-minute limit named ($trig)" "$OUTPUT" "per-minute request limit was reached"
            assert_contains "Per-minute pause is seconds ($trig)" "$OUTPUT" "seconds from now" ;;
        HTTP_429_PLAIN)
            assert_eq "Plain 429 stamps rate_limited ($trig)" "rate_limited" "$(awk '{print $2}' "$TMP_CAP/axonflow/throttle-until")" ;;
    esac
    rm -rf "$TMP_CAP"
done

echo ""
echo "--- PreToolUse: a limit envelope that names the plan ---"
if [ "${1:-}" = "--live" ]; then
    echo "  SKIP: mock-only trigger"
    ((PASS++)) || true
else
    TMP_CAP=$(mktemp -d -t axonflow-plan.XXXXXX)
    OUTPUT=$(hosted_hook "$PRE_HOOK" '{"tool_name":"Bash","tool_input":{"command":"PLAN_LIMIT_429 test"},"session_id":"s-plan"}' "$TMP_CAP")
    MSG=$(echo "$OUTPUT" | jq -r '.systemMessage // empty')
    assert_not_contains "Plan limit: no deny (the call runs)" "$OUTPUT" '"deny"'
    assert_contains "Plan limit: the warning names the plan" "$MSG" "AxonFlow: your Hosted Team plan reached its limit (the monthly governed-event allowance is used up)."
    assert_contains "Plan limit: governance resumes at the period reset or an upgrade" "$MSG" "AxonFlow is not governing calls until 2099-01-01T00:00:00Z or an upgrade: https://getaxonflow.com/saas-pricing/."
    assert_contains "Plan limit: calls still run and are logged" "$MSG" "Tool calls are allowed"
    assert_contains "Plan limit: stderr line names the plan" "$(cat "$TMP_CAP/stderr")" "Your Hosted Team plan reached its limit: Monthly governed-event allowance reached (limit 1500000). AxonFlow is not governing calls until 2099-01-01T00:00:00Z or an upgrade: https://getaxonflow.com/saas-pricing/"
    assert_not_contains "Plan limit: no Free-tier wording" "$OUTPUT" "Free-tier"
    assert_contains "Plan limit: degraded call logged locally" "$(cat "$TMP_CAP/config/degraded-audit.jsonl" 2>/dev/null)" '"kind":"limit"'
    rm -rf "$TMP_CAP"; TMP_CAP=$(mktemp -d -t axonflow-plan.XXXXXX)
    OUTPUT=$(hosted_hook "$PRE_HOOK" '{"tool_name":"Bash","tool_input":{"command":"PLAN_LIMIT_429_HOSTILE test"},"session_id":"s-plan2"}' "$TMP_CAP")
    MSG=$(echo "$OUTPUT" | jq -r '.systemMessage // empty')
    assert_not_contains "Hostile plan: no deny" "$OUTPUT" '"deny"'
    assert_contains "Hostile plan: the name keeps letters, digits and spaces only" "$MSG" "your Hosted31m TeamInjected plan"
    assert_not_contains "Hostile plan: an unchecked reset time is not printed" "$MSG$(cat "$TMP_CAP/stderr")" "rm -rf"
    assert_not_contains "Hostile plan: an off-site upgrade_url is not printed" "$MSG$(cat "$TMP_CAP/stderr")" "evil.example"
    assert_contains "Hostile plan: the pricing page is printed instead" "$MSG" "or an upgrade: https://getaxonflow.com/saas-pricing/"
    assert_eq "Hostile plan: no escape byte reaches the message or stderr" "no" "$(printf '%s%s' "$MSG" "$(cat "$TMP_CAP/stderr")" | LC_ALL=C grep -q "$(printf '\033')" && echo yes || echo no)"
    rm -rf "$TMP_CAP"; TMP_CAP=$(mktemp -d -t axonflow-plan.XXXXXX)
    OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"PLAN_LIMIT_429 test"}}' | \
        XDG_CACHE_HOME="$TMP_CAP" AXONFLOW_CONFIG_DIR="$TMP_CAP/config" "$PRE_HOOK" 2>/dev/null)
    assert_contains "Plan limit, self-hosted: still a deny" "$OUTPUT" '"deny"'
    rm -rf "$TMP_CAP"
fi

echo ""
echo "--- PreToolUse: Hosted stamps gate nothing; a self-hosted per-minute stamp denies without a request ---"
if [ "${1:-}" = "--live" ]; then
    echo "  SKIP: mock-only trigger"
    ((PASS++)) || true
else
    TMP_CAP=$(mktemp -d -t axonflow-capthr.XXXXXX)
    mkdir -p "$TMP_CAP/axonflow"
    # BLOCKED is denied by the mock: its deny arriving proves the request was sent.
    for st in "$(( $(date -u +%s) + 45 )) per_minute" "$(( $(date -u +%s) + 600 )) daily_quota"; do
        echo "$st" > "$TMP_CAP/axonflow/throttle-until"
        OUTPUT=$(hosted_hook "$PRE_HOOK" '{"tool_name":"Bash","tool_input":{"command":"BLOCKED echo hi"},"session_id":"s-thr"}' "$TMP_CAP")
        assert_contains "Hosted: a ${st#* } stamp gates nothing (the mock's deny arrives)" "$OUTPUT" "Test policy violation"
    done
    echo "$(( $(date -u +%s) + 45 )) per_minute" > "$TMP_CAP/axonflow/throttle-until"
    OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"ALLOWED echo hi"}}' | XDG_CACHE_HOME="$TMP_CAP" AXONFLOW_CONFIG_DIR="$TMP_CAP/config" "$PRE_HOOK" 2>/dev/null)
    assert_contains "Self-hosted: a fresh per-minute stamp denies without a request" "$OUTPUT" "per-minute request limit"
    rm -rf "$TMP_CAP"
fi

echo ""
echo "--- PreToolUse: feature-limit stamp gates nothing ---"
if [ "${1:-}" = "--live" ]; then
    echo "  SKIP: mock-only trigger"
    ((PASS++)) || true
else
    TMP_CAP=$(mktemp -d -t axonflow-featthr.XXXXXX)
    mkdir -p "$TMP_CAP/axonflow"
    echo "$(( $(date -u +%s) + 604800 )) hitl_approvals_window" > "$TMP_CAP/axonflow/throttle-until"
    OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"BLOCKED echo hi"}}' | XDG_CACHE_HOME="$TMP_CAP" AXONFLOW_CONFIG_DIR="$TMP_CAP/config" "$PRE_HOOK" 2>/dev/null)
    assert_contains "A 7-day HITL stamp does not stop the check (the mock's deny arrives)" "$OUTPUT" "Test policy violation"
    rm -rf "$TMP_CAP"
fi

echo ""
echo "--- PreToolUse: auth_failure cooldown: bounded; self-hosted runs with a warning ---"
if [ "${1:-}" = "--live" ]; then
    echo "  SKIP: mock-only trigger"
    ((PASS++)) || true
else
    TMP_CAP=$(mktemp -d -t axonflow-authhr.XXXXXX)
    mkdir -p "$TMP_CAP/axonflow"
    # A fresh cooldown: BLOCKED would be denied by the mock, so an allow with
    # the warning proves no request was sent.
    echo "$(( $(date -u +%s) + 200 )) auth_failure" > "$TMP_CAP/axonflow/throttle-until"
    OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"BLOCKED echo hi"}}' | XDG_CACHE_HOME="$TMP_CAP" AXONFLOW_CONFIG_DIR="$TMP_CAP/config" "$PRE_HOOK" 2>/dev/null)
    assert_eq "Exit code is 0" "0" "$?"
    assert_not_contains "No deny during the 401 pause" "$OUTPUT" '"deny"'
    assert_contains "The 401 pause warns" "$OUTPUT" "rejected this plugin's credential"
    assert_contains "The 401 pause is logged locally" "$(cat "$TMP_CAP/config/degraded-audit.jsonl" 2>/dev/null)" '"kind":"auth_failure"'
    # A forged stamp ("9999999999 auth_failure") is ignored: the mock's deny arrives.
    echo "9999999999 auth_failure" > "$TMP_CAP/axonflow/throttle-until"
    OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"BLOCKED echo hi"}}' | XDG_CACHE_HOME="$TMP_CAP" AXONFLOW_CONFIG_DIR="$TMP_CAP/config" "$PRE_HOOK" 2>/dev/null)
    assert_contains "Self-hosted: a forged 2286 auth stamp makes the real check" "$OUTPUT" "Test policy violation"
    OUTPUT=$(hosted_hook "$PRE_HOOK" '{"tool_name":"Bash","tool_input":{"command":"BLOCKED echo hi"}}' "$TMP_CAP")
    assert_contains "Hosted: a forged 2286 auth stamp makes the real check" "$OUTPUT" "Test policy violation"
    echo "$(( $(date -u +%s) + 200 )) auth_failure" > "$TMP_CAP/axonflow/throttle-until"
    OUTPUT=$(hosted_hook "$PRE_HOOK" '{"tool_name":"Bash","tool_input":{"command":"echo hi"}}' "$TMP_CAP")
    assert_contains "Hosted: a fresh auth cooldown denies" "$OUTPUT" "authentication cooldown"
    rm -rf "$TMP_CAP"
fi

echo ""
echo "--- PreToolUse: empty tool_name → allow ---"
OUTPUT=$(echo '{"tool_name":"","tool_input":{}}' | "$PRE_HOOK" 2>/dev/null)
EXIT_CODE=$?
assert_eq "Exit code is 0" "0" "$EXIT_CODE"
assert_empty "No output for empty tool" "$OUTPUT"

echo ""
echo "--- PreToolUse: no jq input → allow ---"
OUTPUT=$(echo '' | "$PRE_HOOK" 2>/dev/null)
EXIT_CODE=$?
assert_eq "Exit code is 0" "0" "$EXIT_CODE"

# ============================================================
# PostToolUse Hook Tests
# ============================================================

for trig in RESULT_NO_ALLOWED OUTPUT_BLOCKED; do
    echo ""
    echo "--- PostToolUse: check_output $trig → governance alert ---"
    if [ "${1:-}" = "--live" ]; then
        echo "  SKIP: mock-only trigger"
        ((PASS++)) || true
        continue
    fi
    TMP_CAP=$(mktemp -d -t axonflow-postcap.XXXXXX)
    OUTPUT=$(echo "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"cat data\"},\"tool_response\":{\"stdout\":\"$trig output\",\"exitCode\":0}}" | \
        XDG_CACHE_HOME="$TMP_CAP" "$POST_HOOK" 2>"$TMP_CAP/stderr")
    assert_eq "Exit code is 0" "0" "$?"
    assert_contains "Governance alert ($trig)" "$OUTPUT" "GOVERNANCE ALERT"
    if [ "$trig" = "OUTPUT_BLOCKED" ]; then
        assert_contains "Names the block reason" "$OUTPUT" "Test output block"
    else
        assert_contains "Says the output could not be checked ($trig)" "$OUTPUT" "could not check this tool output"
    fi
    rm -rf "$TMP_CAP"
done

echo ""
echo "--- PostToolUse: check_output LIMIT_ENVELOPE_RESULT → silent (degraded, no discard alert) ---"
if [ "${1:-}" = "--live" ]; then
    echo "  SKIP: mock-only trigger"
    ((PASS++)) || true
else
    TMP_CAP=$(mktemp -d -t axonflow-postcap.XXXXXX)
    OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"cat data"},"tool_response":{"stdout":"LIMIT_ENVELOPE_RESULT output","exitCode":0}}' | \
        XDG_CACHE_HOME="$TMP_CAP" "$POST_HOOK" 2>/dev/null)
    assert_contains "Self-hosted: the alert over a limit stays" "$OUTPUT" "GOVERNANCE ALERT"
    rm -rf "$TMP_CAP"; TMP_CAP=$(mktemp -d -t axonflow-postcap.XXXXXX)
    OUTPUT=$(hosted_hook "$POST_HOOK" '{"tool_name":"Bash","tool_input":{"command":"cat data"},"tool_response":{"stdout":"LIMIT_ENVELOPE_RESULT output","exitCode":0}}' "$TMP_CAP")
    assert_eq "Exit code is 0" "0" "$?"
    assert_empty "Hosted: no 'do not use the output' alert over a limit" "$OUTPUT"
    assert_contains "Limit prompt still prints" "$(cat "$TMP_CAP/stderr")" "Daily governed-event limit reached (limit 25)"
    assert_file_exists "throttle-until stamped" "$TMP_CAP/axonflow/throttle-until"
    rm -rf "$TMP_CAP"
fi

echo ""
echo "--- PostToolUse: a per-minute stamp: self-hosted alerts without a request; Hosted checks as usual ---"
if [ "${1:-}" = "--live" ]; then
    echo "  SKIP: mock-only trigger"
    ((PASS++)) || true
else
    TMP_CAP=$(mktemp -d -t axonflow-postthr.XXXXXX)
    mkdir -p "$TMP_CAP/axonflow"
    echo "$(( $(date -u +%s) + 45 )) per_minute" > "$TMP_CAP/axonflow/throttle-until"
    # The mock answers this clean output clean, so an alert proves the stamp answered.
    OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"cat data"},"tool_response":{"stdout":"some output","exitCode":0}}' | XDG_CACHE_HOME="$TMP_CAP" "$POST_HOOK" 2>/dev/null)
    assert_contains "Self-hosted: the per-minute stamp answers with the alert" "$OUTPUT" "GOVERNANCE ALERT"
    OUTPUT=$(hosted_hook "$POST_HOOK" '{"tool_name":"Bash","tool_input":{"command":"cat data"},"tool_response":{"stdout":"some output","exitCode":0}}' "$TMP_CAP")
    assert_eq "Exit code is 0" "0" "$?"
    assert_empty "Hosted: the stamp gates nothing (the mock answers this output clean)" "$OUTPUT"
    rm -rf "$TMP_CAP"
fi
rm -rf "$HOSTED_SHIM"

echo ""
echo "--- PostToolUse: clean output → silent ---"
OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"echo hi"},"tool_response":{"stdout":"hi","exitCode":0}}' | "$POST_HOOK" 2>/dev/null)
EXIT_CODE=$?
assert_eq "Exit code is 0" "0" "$EXIT_CODE"
assert_empty "No output for clean result" "$OUTPUT"

echo ""
echo "--- PostToolUse: PII in output → context warning ---"
OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"cat data"},"tool_response":{"stdout":"SSN: 123-45-6789","exitCode":0}}' | "$POST_HOOK" 2>/dev/null)
EXIT_CODE=$?
assert_eq "Exit code is 0" "0" "$EXIT_CODE"
if [ -n "$OUTPUT" ]; then
    assert_contains "Has PII warning" "$OUTPUT" "GOVERNANCE ALERT"
    assert_contains "Has redacted content" "$OUTPUT" "redacted"
else
    echo "  PASS: No PII warning (acceptable if scan returned no redaction)"
    ((PASS++)) || true
fi

echo ""
echo "--- PostToolUse: failed tool → still audits silently ---"
OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"false"},"tool_response":{"stdout":"","stderr":"error","exitCode":1}}' | "$POST_HOOK" 2>/dev/null)
EXIT_CODE=$?
assert_eq "Exit code is 0 (never blocks)" "0" "$EXIT_CODE"

# ============================================================
# Telemetry Tests (v0.4.0)
# ============================================================

# Drain backgrounded children (version-check.sh + telemetry-ping.sh
# spawned by pre-tool-check.sh / post-tool-audit.sh in the test blocks
# above). Without this drain, the first telemetry test below races
# against a still-in-flight /health probe from the PreToolUse / PostToolUse
# hooks, and intermittently the foreground POST in this section times
# out (issue #85).
#
# Can't use bare `wait` — that would block on the mock server PID which
# never exits. Sleep covers the upper bound of background curls'
# timeouts (2s /health + 3s telemetry POST + buffer).
sleep 6

TELEMETRY_SCRIPT="$PLUGIN_DIR/scripts/telemetry-ping.sh"
ORIGINAL_HOME="$HOME"
ORIGINAL_AXONFLOW_TELEMETRY="${AXONFLOW_TELEMETRY:-}"

# Helper: create isolated HOME for telemetry tests.
#
# CRITICAL: Also forces AXONFLOW_CHECKPOINT_URL to the local mock port.
# Without this, any test that runs TELEMETRY_SCRIPT without its own
# explicit override would fire a REAL ping to checkpoint.getaxonflow.com
# — which shows up in prod digests as noise. Individual tests may still
# override AXONFLOW_CHECKPOINT_URL to test custom-URL behavior; just
# remember to re-export the mock URL (or call setup_telemetry_test
# again) afterward.
setup_telemetry_test() {
    TEST_HOME=$(mktemp -d)
    export HOME="$TEST_HOME"
    # Ensure the canonical opt-out env var is clear so we test the
    # telemetry-firing path. (DO_NOT_TRACK is no longer honored for
    # AxonFlow telemetry — it was dropped because host CLIs inject it.)
    unset AXONFLOW_TELEMETRY 2>/dev/null || true
    # Default every telemetry test to the local mock endpoint. No real
    # network fires unless a test explicitly unsets this and overrides.
    export AXONFLOW_CHECKPOINT_URL="http://127.0.0.1:$MOCK_PORT/v1/ping"
    # Clear any previous telemetry capture
    echo "" > "$TELEMETRY_CAPTURE_FILE" 2>/dev/null || true
}

teardown_telemetry_test() {
    export HOME="$ORIGINAL_HOME"
    unset AXONFLOW_CHECKPOINT_URL
    if [ -n "${ORIGINAL_AXONFLOW_TELEMETRY:-}" ]; then
        export AXONFLOW_TELEMETRY="$ORIGINAL_AXONFLOW_TELEMETRY"
    fi
    rm -rf "$TEST_HOME" 2>/dev/null || true
}

if [ "${1:-}" != "--live" ]; then

echo ""
echo "--- Telemetry: first invocation creates stamp file ---"
setup_telemetry_test
"$TELEMETRY_SCRIPT" 2>/dev/null
sleep 1
assert_file_exists "Stamp file created" "$TEST_HOME/.cache/axonflow/claude-code-plugin-telemetry-sent"
teardown_telemetry_test

echo ""
echo "--- Telemetry: subsequent invocation skips ---"
setup_telemetry_test
mkdir -p "$TEST_HOME/.cache/axonflow"
echo "existing-id" > "$TEST_HOME/.cache/axonflow/claude-code-plugin-telemetry-sent"
echo "" > "$TELEMETRY_CAPTURE_FILE"
"$TELEMETRY_SCRIPT" 2>/dev/null
sleep 1
CAPTURED=$(cat "$TELEMETRY_CAPTURE_FILE" 2>/dev/null || echo "")
CAPTURED_TRIMMED=$(echo "$CAPTURED" | tr -d '[:space:]')
assert_eq "No telemetry ping sent (stamp exists)" "" "$CAPTURED_TRIMMED"
teardown_telemetry_test

echo ""
echo "--- Telemetry: DO_NOT_TRACK=1 alone does NOT suppress (host CLI injects it) ---"
setup_telemetry_test
DO_NOT_TRACK=1 "$TELEMETRY_SCRIPT" 2>/dev/null
sleep 1
assert_file_exists "Stamp file created — DNT alone is not honored" "$TEST_HOME/.cache/axonflow/claude-code-plugin-telemetry-sent"
teardown_telemetry_test

echo ""
echo "--- Telemetry: AXONFLOW_TELEMETRY=off suppresses even with DO_NOT_TRACK=1 also set ---"
setup_telemetry_test
DO_NOT_TRACK=1 AXONFLOW_TELEMETRY=off "$TELEMETRY_SCRIPT" 2>/dev/null
sleep 1
assert_file_not_exists "AXONFLOW_TELEMETRY=off is the canonical opt-out and wins" "$TEST_HOME/.cache/axonflow/claude-code-plugin-telemetry-sent"
teardown_telemetry_test

echo ""
echo "--- Telemetry: AXONFLOW_TELEMETRY=off suppresses ---"
setup_telemetry_test
AXONFLOW_TELEMETRY=off "$TELEMETRY_SCRIPT" 2>/dev/null
sleep 1
assert_file_not_exists "No stamp file when opted out" "$TEST_HOME/.cache/axonflow/claude-code-plugin-telemetry-sent"
teardown_telemetry_test

echo ""
echo "--- Telemetry: failure does not block hook ---"
setup_telemetry_test
OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"echo hello"}}' | \
    AXONFLOW_CHECKPOINT_URL="http://127.0.0.1:19998/v1/ping" "$PRE_HOOK" 2>/dev/null)
EXIT_CODE=$?
assert_eq "Hook exits 0 despite telemetry failure" "0" "$EXIT_CODE"
teardown_telemetry_test

echo ""
echo "--- Telemetry: stamp directory auto-created ---"
setup_telemetry_test
# Ensure no .cache dir exists
rmdir "$TEST_HOME/.cache" 2>/dev/null || true
"$TELEMETRY_SCRIPT" 2>/dev/null
sleep 1
assert_file_exists "Stamp dir and file created" "$TEST_HOME/.cache/axonflow/claude-code-plugin-telemetry-sent"
teardown_telemetry_test

echo ""
echo "--- Telemetry: payload has required fields ---"
setup_telemetry_test
export AXONFLOW_CHECKPOINT_URL="http://127.0.0.1:$MOCK_PORT/v1/ping"
"$TELEMETRY_SCRIPT" 2>/dev/null
sleep 2
PAYLOAD=$(cat "$TELEMETRY_CAPTURE_FILE" 2>/dev/null || echo "{}")
assert_json_field "Has sdk field" "$PAYLOAD" "sdk"
assert_json_field "Has sdk_version field" "$PAYLOAD" "sdk_version"
assert_json_field "Has os field" "$PAYLOAD" "os"
assert_json_field "Has arch field" "$PAYLOAD" "arch"
assert_json_field "Has runtime_version field" "$PAYLOAD" "runtime_version"
assert_json_field "Has instance_id field" "$PAYLOAD" "instance_id"
unset AXONFLOW_CHECKPOINT_URL
teardown_telemetry_test

echo ""
echo "--- Telemetry: sdk field is claude-code-plugin ---"
setup_telemetry_test
export AXONFLOW_CHECKPOINT_URL="http://127.0.0.1:$MOCK_PORT/v1/ping"
"$TELEMETRY_SCRIPT" 2>/dev/null
sleep 2
PAYLOAD=$(cat "$TELEMETRY_CAPTURE_FILE" 2>/dev/null || echo "{}")
assert_json_field "sdk is claude-code-plugin" "$PAYLOAD" "sdk" "claude-code-plugin"
unset AXONFLOW_CHECKPOINT_URL
teardown_telemetry_test

echo ""
echo "--- Telemetry: custom AXONFLOW_CHECKPOINT_URL respected ---"
setup_telemetry_test
echo "" > "$TELEMETRY_CAPTURE_FILE"
export AXONFLOW_CHECKPOINT_URL="http://127.0.0.1:$MOCK_PORT/v1/ping"
"$TELEMETRY_SCRIPT" 2>/dev/null
sleep 2
PAYLOAD=$(cat "$TELEMETRY_CAPTURE_FILE" 2>/dev/null || echo "")
PAYLOAD_TRIMMED=$(echo "$PAYLOAD" | tr -d '[:space:]')
if [ -n "$PAYLOAD_TRIMMED" ]; then
    echo "  PASS: Custom URL received the ping"
    ((PASS++)) || true
else
    echo "  FAIL: Custom URL did not receive the ping"
    ((FAIL++)) || true
fi
unset AXONFLOW_CHECKPOINT_URL
teardown_telemetry_test

echo ""
echo "--- Telemetry: instance_id persists in stamp file ---"
setup_telemetry_test
export AXONFLOW_CHECKPOINT_URL="http://127.0.0.1:$MOCK_PORT/v1/ping"
"$TELEMETRY_SCRIPT" 2>/dev/null
sleep 1
STAMP_CONTENT=$(cat "$TEST_HOME/.cache/axonflow/claude-code-plugin-telemetry-sent" 2>/dev/null || echo "")
if echo "$STAMP_CONTENT" | grep -qE '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'; then
    echo "  PASS: Stamp file contains UUID"
    ((PASS++)) || true
else
    echo "  FAIL: Stamp file does not contain valid UUID (got: '$STAMP_CONTENT')"
    ((FAIL++)) || true
fi
unset AXONFLOW_CHECKPOINT_URL
teardown_telemetry_test

fi  # end mock-only telemetry tests

# ============================================================
# UTF-8 Truncation Tests (v0.4.0)
# ============================================================

echo ""
echo "--- UTF-8: emoji in Write content does not corrupt ---"
OUTPUT=$(echo '{"tool_name":"Write","tool_input":{"file_path":"/tmp/test","content":"Hello world 🔥🔥🔥 test content"}}' | "$PRE_HOOK" 2>/dev/null)
EXIT_CODE=$?
assert_eq "Exit code is 0 with emoji content" "0" "$EXIT_CODE"

echo ""
echo "--- UTF-8: multi-byte chars at boundary preserved ---"
# Create content that is exactly 1999 ASCII chars + a multi-byte char
LONG_CONTENT=$(printf '%0.sa' $(seq 1 1999))
LONG_CONTENT="${LONG_CONTENT}€"
OUTPUT=$(echo "{\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"/tmp/test\",\"content\":\"${LONG_CONTENT}\"}}" | "$PRE_HOOK" 2>/dev/null)
EXIT_CODE=$?
assert_eq "Exit code is 0 with boundary multi-byte char" "0" "$EXIT_CODE"

# ============================================================
# Static Checks (v0.4.0)
# ============================================================

echo ""
echo "--- Static: post-tool-audit uses -sS consistently ---"
# Match 'curl -s ' but not 'curl -sS' — use regex: 'curl -s ' not followed by S
BARE_S_COUNT=$(grep -cE 'curl (-q )?-s [^S]' "$PLUGIN_DIR/scripts/post-tool-audit.sh" || true)
SS_COUNT=$(grep -cE 'curl (-q )?-sS' "$PLUGIN_DIR/scripts/post-tool-audit.sh" || true)
assert_eq "No bare 'curl -s ' in post-tool-audit" "0" "$BARE_S_COUNT"
if [ "$SS_COUNT" -gt 0 ]; then
    echo "  PASS: post-tool-audit has $SS_COUNT 'curl -sS' calls"
    ((PASS++)) || true
else
    echo "  FAIL: post-tool-audit has no 'curl -sS' calls"
    ((FAIL++)) || true
fi

echo ""
echo "--- Static: hooks.json timeouts are all >= 15 ---"
MIN_TIMEOUT=$(jq '[.. | .timeout? // empty] | min' "$PLUGIN_DIR/hooks/hooks.json" 2>/dev/null || echo "0")
if [ "$MIN_TIMEOUT" -ge 15 ] 2>/dev/null; then
    echo "  PASS: Minimum hook timeout is $MIN_TIMEOUT (>= 15)"
    ((PASS++)) || true
else
    echo "  FAIL: Minimum hook timeout is $MIN_TIMEOUT (expected >= 15)"
    ((FAIL++)) || true
fi

# ============================================================
# Community-SaaS bootstrap: refusal on world-readable file
# ============================================================
#
# CHANGELOG promises: bootstrap "refuses to load a registration file with
# non-0600 permissions to prevent silent credential leak via a world-
# readable file." Regression-guard that promise here so a future refactor
# that drops the mode check trips this test.

echo ""
echo "--- Bootstrap: refuses to load 0644 registration file ---"
BOOTSTRAP_TEST_HOME=$(mktemp -d)
BOOTSTRAP_REGFILE="${BOOTSTRAP_TEST_HOME}/.config/axonflow/try-registration.json"
mkdir -p "$(dirname "$BOOTSTRAP_REGFILE")"
chmod 0700 "${BOOTSTRAP_TEST_HOME}/.config/axonflow"
# Encode the unsafe credential we want to verify is NOT loaded.
# base64(cs_unsafe:shouldnotload) is the value AXONFLOW_AUTH would take
# if the bootstrap ignored the world-readable file mode.
UNSAFE_AUTH=$(printf '%s' "cs_unsafe:shouldnotload" | base64 | tr -d '\n')
cat > "$BOOTSTRAP_REGFILE" <<'EOF'
{"tenant_id":"cs_unsafe","secret":"shouldnotload","expires_at":"2099-01-01T00:00:00Z"}
EOF
chmod 0644 "$BOOTSTRAP_REGFILE"

# Stub `curl` so the bootstrap's registration-fallback POST fails fast
# instead of hitting the real try.getaxonflow.com (which would issue a
# fresh tenant and populate AXONFLOW_AUTH from the new credentials,
# masking whether the 0644 refusal worked).
BOOTSTRAP_STUB_DIR=$(mktemp -d)
cat > "${BOOTSTRAP_STUB_DIR}/curl" <<'EOF'
#!/usr/bin/env bash
# Test stub: emit no body, return HTTP 599 so the bootstrap treats it
# as a non-201 failure and leaves AXONFLOW_AUTH unset.
for arg in "$@"; do
  if [ "$arg" = "%{http_code}" ]; then
    echo "599"
    exit 0
  fi
done
exit 1
EOF
chmod +x "${BOOTSTRAP_STUB_DIR}/curl"

BOOTSTRAP_OUT=$(
  HOME="$BOOTSTRAP_TEST_HOME" \
  PATH="${BOOTSTRAP_STUB_DIR}:$PATH" \
  AXONFLOW_MODE="community-saas" \
  AXONFLOW_TELEMETRY=off \
  bash -c '. "'"$PLUGIN_DIR"'/scripts/community-saas-bootstrap.sh"; echo "AUTH=${AXONFLOW_AUTH:-}"' 2>&1
)

# The unsafe credential MUST NOT have been loaded into AXONFLOW_AUTH.
if echo "$BOOTSTRAP_OUT" | grep -q "AUTH=${UNSAFE_AUTH}"; then
    echo "  FAIL: bootstrap loaded the 0644 registration file's credential"
    ((FAIL++)) || true
else
    echo "  PASS: bootstrap did not load the world-readable credential"
    ((PASS++)) || true
fi
if echo "$BOOTSTRAP_OUT" | grep -q 'unsafe permissions'; then
    echo "  PASS: stderr warning emitted for unsafe permissions"
    ((PASS++)) || true
else
    echo "  FAIL: no stderr warning emitted for unsafe permissions"
    ((FAIL++)) || true
fi
rm -rf "$BOOTSTRAP_TEST_HOME" "$BOOTSTRAP_STUB_DIR"

# ============================================================
# Summary
# ============================================================

echo ""
echo "========================================"
echo " Results"
echo "========================================"
echo "Passed: $PASS"
echo "Failed: $FAIL"

if [ "$FAIL" -gt 0 ]; then
    echo "FAIL: $FAIL test(s) failed"
    exit 1
else
    echo "ALL $PASS tests passed"
fi
