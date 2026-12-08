#!/usr/bin/env bash
# The telemetry instance id is always a real UUID and persists across pings,
# also where neither uuidgen nor /proc/sys/kernel/random/uuid exists (Git
# Bash on Windows). Before the fix such installs all sent the literal
# "unknown" (axonflow-claude-plugin#139).
#
# Runs offline: AXONFLOW_CHECKPOINT_URL points at a local stub; no ping
# leaves the machine. The scripts it runs start with #!/usr/bin/env bash, so
# they run under the first bash on PATH: running this file with /bin/bash -p
# alone does not exercise the stock macOS bash 3.2. For that, put a bash ->
# /bin/bash link first on PATH:
#   B=$(mktemp -d); ln -s /bin/bash "$B/bash"; PATH="$B:$PATH" /bin/bash -p tests/test-telemetry-instance-id.sh
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/scripts/telemetry-ping.sh"
STAMP_NAME=$(sed -n 's/^STAMP_FILE="\${STAMP_DIR}\/\(.*\)"$/\1/p' "$SCRIPT")
[ -n "$STAMP_NAME" ] || { echo "FAIL: cannot read STAMP_FILE from $SCRIPT"; exit 1; }
WORK=$(mktemp -d)
PASS=0; FAIL=0
cleanup() { if [ -n "${STUB_PID:-}" ]; then kill "$STUB_PID" 2>/dev/null; wait "$STUB_PID" 2>/dev/null; fi; rm -rf "$WORK"; }
trap cleanup EXIT

python3 - "$WORK" <<'PY' &
import http.server, sys, os, json
work = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        with open(os.path.join(work, "captured"), "ab") as f:
            f.write(json.dumps(json.loads(body)).encode() + b"\n")
        self.send_response(200); self.end_headers(); self.wfile.write(b"{}")
    def log_message(self, *a): pass
s = http.server.HTTPServer(("127.0.0.1", 0), H)
open(os.path.join(work, "port"), "w").write(str(s.server_port))
s.serve_forever()
PY
STUB_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$WORK/port" ] && break; sleep 0.3; done
AXONFLOW_CHECKPOINT_URL="http://127.0.0.1:$(cat "$WORK/port")/v1/ping"
export AXONFLOW_CHECKPOINT_URL
# The script also probes the platform for its version; keep that local too.
AXONFLOW_ENDPOINT="http://127.0.0.1:$(cat "$WORK/port")"
export AXONFLOW_ENDPOINT
unset AXONFLOW_TELEMETRY AXONFLOW_MODE AXONFLOW_AUTH AXONFLOW_TRY AXONFLOW_HARNESS

# A PATH where uuidgen exists but fails, as on a host without one.
mkdir -p "$WORK/shim"
printf '#!/bin/sh\nexit 1\n' > "$WORK/shim/uuidgen"; chmod +x "$WORK/shim/uuidgen"

UUID_RE='^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
ANY_UUID_RE='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
ok() { PASS=$((PASS+1)); echo "  PASS: $1"; }
ko() { FAIL=$((FAIL+1)); echo "  FAIL: $1"; }
last_id() { tail -1 "$WORK/captured" 2>/dev/null | python3 -c 'import json,sys; t=sys.stdin.read().strip(); print(json.loads(t).get("instance_id","") if t else "")'; }
run_ping() { HOME="$1" PATH="$2" "$SCRIPT" >/dev/null 2>&1; }
age_stamp() { touch -t 202001010000 "$1/.cache/axonflow/$STAMP_NAME"; }

echo "--- no usable uuidgen: the id is a v4 UUID, never 'unknown' ---"
H1="$WORK/h1"; mkdir -p "$H1"; : > "$WORK/captured"
run_ping "$H1" "$WORK/shim:$PATH"
ID1=$(last_id)
if [ -e /proc/sys/kernel/random/uuid ]; then RE="$ANY_UUID_RE"; else RE="$UUID_RE"; fi
echo "$ID1" | grep -Eq "$RE" && ok "id is a UUID ($ID1)" || ko "id is not a UUID: '$ID1'"
[ "$(head -1 "$H1/.cache/axonflow/$STAMP_NAME" 2>/dev/null)" = "$ID1" ] && ok "stamp holds the sent id" || ko "stamp does not hold the sent id"

echo "--- the id persists across the next weekly ping ---"
age_stamp "$H1"; run_ping "$H1" "$WORK/shim:$PATH"
ID2=$(last_id)
[ -n "$ID1" ] && [ "$ID2" = "$ID1" ] && ok "second ping reuses the id" || ko "second ping id '$ID2' != '$ID1'"

echo "--- an old stamp holding 'unknown' is replaced by a real UUID that then sticks ---"
H2="$WORK/h2"; mkdir -p "$H2/.cache/axonflow"; echo unknown > "$H2/.cache/axonflow/$STAMP_NAME"; age_stamp "$H2"
run_ping "$H2" "$WORK/shim:$PATH"
ID3=$(last_id)
echo "$ID3" | grep -Eq "$ANY_UUID_RE" && ok "legacy 'unknown' stamp upgraded ($ID3)" || ko "legacy stamp sent '$ID3'"
age_stamp "$H2"; run_ping "$H2" "$WORK/shim:$PATH"
[ "$(last_id)" = "$ID3" ] && ok "upgraded id persists" || ko "upgraded id did not persist"

echo "--- two installs get different ids ---"
H3="$WORK/h3"; mkdir -p "$H3"; run_ping "$H3" "$WORK/shim:$PATH"
[ "$(last_id)" != "$ID1" ] && ok "distinct installs, distinct ids" || ko "two installs share an id"

echo ""
echo "instance-id tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
