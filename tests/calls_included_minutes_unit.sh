#!/usr/bin/env bash
# DIVE-10442 — `5dive calls` places the calls a plan includes through 5dive's
# phone account (the API's /server/calls, DIVE-10269) with the box identity.
#
# Graded on the wire: a mock API on 127.0.0.1 records the method, path, bearer
# and body of every request and answers with a status/body the arm sets.
# Arms:
#   1 allowance: ready / not_included / not_ready from the API's two booleans,
#     minutes passed through; bearer is the box token, GET /server/calls/allowance.
#   2 place: only the six named string fields reach the API (an extra key and a
#     non-string are dropped); each API answer maps to its status (200 placed,
#     400 bad_call+why, 402 week_used_up+resets_at, 403, 503, 502).
#   3 place refuses non-JSON stdin with NO request sent.
#   4 status: digits-only id reaches GET /server/calls/<id>; a non-digit id is
#     refused with no request; 404 -> not_found.
#   5 no box identity -> unavailable, no request.
#   6 the standard sudoers template grants `5dive calls *` and still classifies
#     cli-scoped with no extra entries.
set -uo pipefail

TMP=""; SRV_PID=""
trap 'rc=$?; [[ -n "$SRV_PID" ]] && kill "$SRV_PID" 2>/dev/null; [[ -n "$TMP" ]] && rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2

PASS=0; FAIL=0
ok_t()   { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
fail_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n' "$1"; }
chk()    { if [[ "$2" == "$3" ]]; then ok_t "$1"; else fail_t "$1 (expected '$2', got '$3')"; fi }

if ! command -v python3 >/dev/null || ! command -v curl >/dev/null; then
  ok_t "SKIP: no python3/curl on this host for the mock endpoint"
  printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"; exit 0
fi

TMP=$(mktemp -d)
mkdir -p "$TMP/reqs"
printf 'CONNECTORD_TOKEN=box-tok-0000\n' > "$TMP/connectord.env"
export FIVE_CONNECTORD_ENV="$TMP/connectord.env" FIVE_API_BASE_FILE="$TMP/no-api-base"
unset CONNECTORD_TOKEN

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/box_token.sh cmd_agent_create.sh cmd_calls.sh; do
  source "src/$f"
done
set +e

PORT=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')
python3 - "$TMP" "$PORT" >/dev/null 2>&1 <<'PY' &
import http.server, json, os, sys
d, port = sys.argv[1], int(sys.argv[2])
class H(http.server.BaseHTTPRequestHandler):
    def handle_any(self, method):
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n).decode() if n else ""
        i = len(os.listdir(os.path.join(d, "reqs")))
        with open(os.path.join(d, "reqs", "%03d.json" % i), "w") as f:
            json.dump({"method": method, "path": self.path,
                       "auth": self.headers.get("Authorization") or "", "body": body}, f)
        try: status = int(open(os.path.join(d, "status")).read().strip())
        except Exception: status = 200
        try: out = open(os.path.join(d, "answer")).read()
        except Exception: out = "{}"
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(out.encode())
    def do_GET(self): self.handle_any("GET")
    def do_POST(self): self.handle_any("POST")
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", port), H).serve_forever()
PY
SRV_PID=$!
export FIVE_API_BASE="http://127.0.0.1:$PORT"
for _ in $(seq 1 50); do curl -s "http://127.0.0.1:$PORT/" >/dev/null 2>&1 && break; sleep 0.1; done
rm -f "$TMP"/reqs/*

answer() { printf '%s' "$1" > "$TMP/status"; printf '%s' "$2" > "$TMP/answer"; rm -f "$TMP"/reqs/*; }
nreq()   { ls "$TMP/reqs" | wc -l | tr -d ' '; }
lastreq() { jq -r "$1" "$(ls -d "$TMP"/reqs/* | tail -1)"; }
run()    { ( JSON_MODE=0; cmd_calls "$@" ) 2>"$TMP/err"; }

# ── 1 allowance ──────────────────────────────────────────────────────────────
answer 200 '{"included":true,"ready":true,"limit_minutes":30,"used_minutes":18,"left_minutes":12,"left_seconds":720,"resets_at":"2026-12-14T00:00:00.000Z"}'
out=$(run allowance --json)
chk "1a allowance ready" ready "$(jq -r .data.status <<<"$out")"
chk "1b minutes left passed through" 12 "$(jq -r .data.left_minutes <<<"$out")"
chk "1c GET /server/calls/allowance" "GET /server/calls/allowance" "$(lastreq '.method + " " + .path')"
chk "1d box token as bearer" "Bearer box-tok-0000" "$(lastreq .auth)"
answer 200 '{"included":false,"ready":true,"limit_minutes":30,"used_minutes":0,"left_minutes":30,"left_seconds":1800,"resets_at":"x"}'
chk "1e not_included" not_included "$(run allowance --json | jq -r .data.status)"
answer 200 '{"included":true,"ready":false,"limit_minutes":30,"used_minutes":0,"left_minutes":30,"left_seconds":1800,"resets_at":"x"}'
chk "1f not_ready" not_ready "$(run allowance --json | jq -r .data.status)"
answer 500 '{"error":"boom"}'
chk "1g API error -> error" error "$(run allowance --json | jq -r .data.status)"

# ── 2 place ──────────────────────────────────────────────────────────────────
CALL='{"to":"+4930123456","owner_name":"Ana","goal":"ask the price of 1 t","opening_line":"Hallo, hier ist ein KI-Assistent für Ana.","facts":"","language":"de","extra":"x","bad":5}'
answer 200 '{"id":7,"max_seconds":720,"left_seconds":0,"resets_at":"r"}'
out=$(run place --json <<<"$CALL")
chk "2a placed" placed "$(jq -r .data.status <<<"$out")"
chk "2b id back" 7 "$(jq -r .data.id <<<"$out")"
chk "2c POST /server/calls" "POST /server/calls" "$(lastreq '.method + " " + .path')"
chk "2d only the six named fields reach the API" "facts,goal,language,opening_line,owner_name,to" \
  "$(lastreq .body | jq -r 'keys | join(",")')"
chk "2e words unchanged" "Hallo, hier ist ein KI-Assistent für Ana." "$(lastreq .body | jq -r .opening_line)"
answer 400 '{"error":"bad_call","why":"to: a phone number in international form"}'
out=$(run place --json <<<"$CALL")
chk "2f 400 -> bad_call" bad_call "$(jq -r .data.status <<<"$out")"
chk "2g why passed through" "to: a phone number in international form" "$(jq -r .data.why <<<"$out")"
answer 402 '{"error":"week_used_up","resets_at":"2026-12-14T00:00:00.000Z"}'
out=$(run place --json <<<"$CALL")
chk "2h 402 -> week_used_up" week_used_up "$(jq -r .data.status <<<"$out")"
chk "2i reset passed through" "2026-12-14T00:00:00.000Z" "$(jq -r .data.resets_at <<<"$out")"
answer 403 '{"error":"not_included"}';      chk "2j 403" not_included "$(run place --json <<<"$CALL" | jq -r .data.status)"
answer 503 '{"error":"calls_unavailable"}'; chk "2k 503" not_ready    "$(run place --json <<<"$CALL" | jq -r .data.status)"
answer 502 '{"error":"call_failed"}';       chk "2l 502" failed       "$(run place --json <<<"$CALL" | jq -r .data.status)"

# ── 3 bad stdin ──────────────────────────────────────────────────────────────
answer 200 '{}'
( JSON_MODE=1; cmd_calls place <<<"not json" ) >/dev/null 2>&1; rc=$?
chk "3a non-JSON refused (non-zero)" 1 "$(( rc != 0 ))"
chk "3b nothing sent" 0 "$(nreq)"
( JSON_MODE=1; cmd_calls place <<<'["+49"]' ) >/dev/null 2>&1; rc=$?
chk "3c a JSON array refused" 1 "$(( rc != 0 ))"
chk "3d nothing sent" 0 "$(nreq)"

# ── 4 status ─────────────────────────────────────────────────────────────────
answer 200 '{"id":7,"status":"ended","ended_reason":"customer-ended-call","summary":"Price 400 EUR/t.","transcript":"...","seconds":95}'
out=$(run status 7 --json)
chk "4a GET /server/calls/7" "GET /server/calls/7" "$(lastreq '.method + " " + .path')"
chk "4b call_status" ended "$(jq -r .data.call_status <<<"$out")"
chk "4c summary" "Price 400 EUR/t." "$(jq -r .data.summary <<<"$out")"
answer 200 '{}'
( JSON_MODE=1; cmd_calls status '7/../../x' ) >/dev/null 2>&1; rc=$?
chk "4d non-digit id refused" 1 "$(( rc != 0 ))"
chk "4e nothing sent" 0 "$(nreq)"
answer 404 '{"error":"not_found"}'
chk "4f 404 -> not_found" not_found "$(run status 9 --json | jq -r .data.status)"

# ── 5 no box identity ────────────────────────────────────────────────────────
answer 200 '{}'
out=$(FIVE_CONNECTORD_ENV="$TMP/none.env"; run allowance --json)
chk "5a unavailable" unavailable "$(jq -r .data.status <<<"$out")"
chk "5b nothing sent" 0 "$(nreq)"

# ── 6 the seat grant ─────────────────────────────────────────────────────────
pol=$(render_standard_sudoers agent-x 0 0)
chk "6a standard seats hold 5dive calls *" 1 "$(grep -c '^agent-x ALL=(root) NOPASSWD: /usr/local/bin/5dive calls \*$' <<<"$pol")"
chk "6b still cli-scoped, no extra" "cli-scoped|root|0" "$(classify_sudo_grant <<<"$pol")"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
