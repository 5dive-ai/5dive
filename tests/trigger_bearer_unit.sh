#!/usr/bin/env bash
# DIVE-9570: a webhook trigger made with --auth=bearer takes its secret as
# "Authorization: Bearer <secret>" — what a phone platform (Vapi, ElevenLabs,
# Retell) can send from a tool or server URL, where it cannot sign a body — and
# finds the caller's words inside each platform's wrapper.
#   * right token -> one task; wrong, empty or missing token -> no task, exit 6
#   * a trigger made WITHOUT --auth=bearer never takes a token, even the right one
#   * the token is never written to the task database; a replay re-verifies
#   * the CLI's own HTTP receiver passes the header on stdin, never argv
# No root, no network: the built artifact against a throwaway STATE_DIR.
set -uo pipefail
trap 'rc=$?; [[ -n "${SRV_PID:-}" ]] && kill "$SRV_PID" 2>/dev/null; echo "HARNESS-RC=$rc"' EXIT
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.."

P=0 F=0 S=0
chk(){ if [[ "$2" == "$3" ]]; then P=$((P+1)); printf 'ok   - %s\n' "$1"; else F=$((F+1)); printf 'FAIL: %s (want=%s got=%s)\n' "$1" "$2" "$3"; fi; }
summary(){ printf 'PASS=%s FAIL=%s SKIP=%s\n' "$P" "$F" "$S"; }
bail(){ S=$((S+1)); printf 'SKIP: %s\n' "$1"; summary; exit 0; }
for b in python3 jq sqlite3 flock install; do command -v "$b" >/dev/null 2>&1 || bail "$b unavailable"; done

TMP="$(mktemp -d "${TMPDIR:-/tmp}/trigger-bearer.XXXXXX")"
FIVE="$TMP/5dive"
BUILD_OUT="$FIVE" bash build.sh >/dev/null 2>&1 || bail "could not build 5dive"
export STATE_DIR="$TMP/state"
fixture_box_verify_policy always || exit 1
mkdir -p "$STATE_DIR/tasks"
"$FIVE" board --json >/dev/null 2>&1 || bail "could not initialize isolated task store"
DB="$STATE_DIR/tasks/tasks.db"
sq(){ sqlite3 "$DB" "$1"; }
sq "INSERT INTO agents_org(name,role,title) VALUES ('alpha','engineering','Alpha engineer');"
tasks_now(){ sq 'SELECT COUNT(*) FROM tasks;'; }

TOKEN='phoneTOKEN_0123456789abcdef'
# recv <trigger> <payload> <delivery> [token|--none]
recv(){
  local t="$1" p="$2" d="$3" tok="${4-}"
  if [[ "$tok" == "--none" ]]; then
    "$FIVE" trigger receive "$t" --payload-file="$p" --delivery-id="$d" --json
  else
    printf '%s\n' "$tok" | "$FIVE" trigger receive "$t" --payload-file="$p" --delivery-id="$d" --bearer-from-stdin --json
  fi
}

# --- add ------------------------------------------------------------------------
printf '%s\n' "$TOKEN" | "$FIVE" trigger add webhook --name=phone --event='*' --assignee=alpha \
  --auth=bearer --secret-from-stdin --json > "$TMP/add.json" 2>"$TMP/add.err"
chk "bearer webhook trigger created" bearer "$(jq -r '.data.auth' "$TMP/add.json")"
chk "auth mode file is owner-only" 600 "$(stat -c %a "$STATE_DIR/triggers/secrets/phone.auth" 2>/dev/null)"
printf '%s\n' "$TOKEN" | "$FIVE" trigger add webhook --name=signed --event='*' --assignee=alpha \
  --secret-from-stdin --json > "$TMP/add2.json" 2>/dev/null
chk "a trigger without --auth stays hmac" hmac "$(jq -r '.data.auth' "$TMP/add2.json")"
set +e
printf '%s\n' "$TOKEN" | "$FIVE" trigger add github --name=gh-bearer --event=issues.labeled --repo=a/b \
  --assignee=alpha --auth=bearer --secret-from-stdin --json >/dev/null 2>&1
chk "GitHub refuses --auth=bearer" 3 "$?"
printf '%s\n' 'has a space in it 1234' | "$FIVE" trigger add webhook --name=spacey --event='*' --assignee=alpha \
  --auth=bearer --secret-from-stdin --json >/dev/null 2>&1
chk "a bearer secret with a space is refused" 3 "$?"
set -e
chk "refused triggers not stored" 0 "$(sq "SELECT COUNT(*) FROM event_triggers WHERE name IN ('gh-bearer','spacey');")"

# --- a mid-call tool (ElevenLabs server tool: the body is the tool's params) -----
printf '%s' '{"text":"Book a table for two at 8pm\nname: Vasily"}' > "$TMP/el-tool.json"
recv phone "$TMP/el-tool.json" el-1 "$TOKEN" > "$TMP/el.out" 2>"$TMP/el.err"
chk "right token accepted" accepted "$(jq -r '.data.outcome' "$TMP/el.out")"
EL_TASK="$(jq -r '.data.task // empty' "$TMP/el.out")"
chk "task titled by the request" "Webhook: Book a table for two at 8pm" "$(sq "SELECT title FROM tasks WHERE ident='$EL_TASK';")"
chk "caller words under the untrusted label" 1 "$(sq "SELECT instr(body,'Event text (untrusted):
Book a table for two at 8pm')>0 FROM tasks WHERE ident='$EL_TASK';")"

# --- the token is never stored; the HMAC of the bytes is, and replay re-verifies --
chk "token not in the task database" 0 "$(sqlite3 "$DB" .dump | grep -c -- "$TOKEN")"
chk "delivery keeps the HMAC of its bytes" 1 "$(sq "SELECT signature LIKE 'sha256=%' FROM event_deliveries WHERE source_delivery_id='el-1';")"
DID="$(sq "SELECT id FROM event_deliveries WHERE source_delivery_id='el-1';")"
"$FIVE" trigger replay "$DID" --json > "$TMP/replay.out" 2>&1
chk "replay of a bearer delivery verifies through the signed path" accepted "$(jq -r '.data.outcome' "$TMP/replay.out")"
chk "replay found the same task, made no second" "$EL_TASK" "$(jq -r '.data.task' "$TMP/replay.out")"

# --- wrong / empty / missing token, and a token on an hmac trigger: no task ------
BEFORE="$(tasks_now)"
set +e
recv phone "$TMP/el-tool.json" bad-1 'phoneTOKEN_WRONG_wrongwrong' >/dev/null 2>&1; chk "wrong token is an auth failure" 6 "$?"
recv phone "$TMP/el-tool.json" bad-2 '' >/dev/null 2>&1;                            chk "empty token is an auth failure" 6 "$?"
recv phone "$TMP/el-tool.json" bad-3 --none >/dev/null 2>&1;                        chk "no token and no signature is an auth failure" 6 "$?"
recv phone "$TMP/el-tool.json" bad-4 "${TOKEN}x" >/dev/null 2>&1;                    chk "token with a suffix is an auth failure" 6 "$?"
recv signed "$TMP/el-tool.json" bad-5 "$TOKEN" >/dev/null 2>&1;                      chk "hmac-only trigger refuses even the right token" 6 "$?"
# tasks.db is group-writable; the mode is not in it, so no row edit turns bearer on.
sq "UPDATE event_triggers SET source='webhook' WHERE name='signed';"
recv signed "$TMP/el-tool.json" bad-6 "$TOKEN" >/dev/null 2>&1;                      chk "a database edit cannot enable bearer" 6 "$?"
set -e
chk "rejected tokens create no task" "$BEFORE" "$(tasks_now)"
chk "a rejected token is not stored either" 0 "$(sqlite3 "$DB" .dump | grep -c -- 'phoneTOKEN_WRONG')"

# --- the signed path still works on a bearer trigger -----------------------------
printf '%s' '{"text":"signed still works"}' > "$TMP/signed.json"
SIG="sha256=$(python3 -c 'import hashlib,hmac,sys;print(hmac.new(sys.argv[1].encode(),open(sys.argv[2],"rb").read(),hashlib.sha256).hexdigest())' "$TOKEN" "$TMP/signed.json")"
"$FIVE" trigger receive phone --payload-file="$TMP/signed.json" --signature="$SIG" --delivery-id=sig-1 --json > "$TMP/sig.out" 2>/dev/null
chk "HMAC still accepted on a bearer trigger" accepted "$(jq -r '.data.outcome' "$TMP/sig.out")"

# --- platform wrappers -----------------------------------------------------------
body_of(){ sq "SELECT body FROM tasks WHERE ident='$(jq -r '.data.task // empty' "$1")';"; }
title_of(){ sq "SELECT title FROM tasks WHERE ident='$(jq -r '.data.task // empty' "$1")';"; }
printf '%s' '{"message":{"type":"tool-calls","toolCallList":[{"id":"c1","function":{"name":"file_task","arguments":{"text":"Call Anna back about the visa"}}}],"call":{"customer":{"number":"+79001234567"}}}}' > "$TMP/vapi-tool.json"
recv phone "$TMP/vapi-tool.json" vapi-1 "$TOKEN" > "$TMP/vapi1.out" 2>/dev/null
chk "Vapi tool call: title is the argument" "Webhook: Call Anna back about the visa" "$(title_of "$TMP/vapi1.out")"
chk "Vapi tool call: caller number kept" 1 "$([[ "$(body_of "$TMP/vapi1.out")" == *$'Call Anna back about the visa\nCaller: +79001234567'* ]] && echo 1 || echo 0)"
printf '%s' '{"message":{"type":"tool-calls","toolCallList":[{"function":{"name":"file_task","arguments":"{\"request\":\"Send the price list\"}"}}]}}' > "$TMP/vapi-str.json"
recv phone "$TMP/vapi-str.json" vapi-2 "$TOKEN" > "$TMP/vapi2.out" 2>/dev/null
chk "Vapi tool call with string arguments" "Webhook: Send the price list" "$(title_of "$TMP/vapi2.out")"
printf '%s' '{"message":{"type":"end-of-call-report","analysis":{"summary":"Client asked for a Dubai tour quote."},"transcript":"long...","call":{"customer":{"number":"+79007654321"}}}}' > "$TMP/vapi-eoc.json"
recv phone "$TMP/vapi-eoc.json" vapi-3 "$TOKEN" > "$TMP/vapi3.out" 2>/dev/null
chk "Vapi end-of-call report: the summary" "Webhook: Client asked for a Dubai tour quote." "$(title_of "$TMP/vapi3.out")"
printf '%s' '{"type":"post_call_transcription","data":{"analysis":{"transcript_summary":"Caller wants a refund."},"metadata":{"phone_call":{"external_number":"+15550001111"}}}}' > "$TMP/el-post.json"
recv phone "$TMP/el-post.json" el-post "$TOKEN" > "$TMP/elp.out" 2>/dev/null
chk "ElevenLabs post-call: the summary" "Webhook: Caller wants a refund." "$(title_of "$TMP/elp.out")"
printf '%s' '{"call":{"from_number":"+4930123"},"name":"file_task","args":{"task":"Reschedule Friday"}}' > "$TMP/retell.json"
recv phone "$TMP/retell.json" retell-1 "$TOKEN" > "$TMP/retell.out" 2>/dev/null
chk "Retell function call: the argument" "Webhook: Reschedule Friday" "$(title_of "$TMP/retell.out")"
# the shape Retell sent in the live test (DIVE-9570): a chat-wrapped tool call
printf '%s' '{"chat":{"chat_id":"chat_x","chat_type":"api_chat","transcript":"User: hi"},"name":"file_task","args":{"text":"Call Vasily back at 10"}}' > "$TMP/retell-chat.json"
recv phone "$TMP/retell-chat.json" retell-chat-1 "$TOKEN" > "$TMP/retell-chat.out" 2>/dev/null
chk "Retell chat-wrapped function call: the argument" "Webhook: Call Vasily back at 10" "$(title_of "$TMP/retell-chat.out")"
printf '%s' '{"message":{"note":"no type here"},"text":"plain generic"}' > "$TMP/generic.json"
recv phone "$TMP/generic.json" gen-1 "$TOKEN" > "$TMP/gen.out" 2>/dev/null
chk "a non-platform body keeps the generic rule" "Webhook: plain generic" "$(title_of "$TMP/gen.out")"

# --- the CLI's HTTP receiver hands the Authorization header over ------------------
PORT="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')"
"$FIVE" trigger serve --listen="127.0.0.1:$PORT" >"$TMP/srv.out" 2>"$TMP/srv.err" &
SRV_PID=$!
python3 - "$PORT" "$TOKEN" <<'PY' > "$TMP/http.json"
import json, sys, time, urllib.request, urllib.error
port, token = sys.argv[1:]
def post(auth, delivery, text):
    raw = json.dumps({"text": text}).encode()
    h = {"Content-Type": "application/json", "X-5dive-Delivery": delivery}
    if auth: h["Authorization"] = auth
    req = urllib.request.Request("http://127.0.0.1:%s/hooks/phone" % port, data=raw, method="POST", headers=h)
    try:
        with urllib.request.urlopen(req, timeout=10) as r: return {"status": r.status, "body": r.read().decode()}
    except urllib.error.HTTPError as e: return {"status": e.code, "body": e.read().decode()}
for _ in range(80):
    try:
        urllib.request.urlopen("http://127.0.0.1:%s/healthz" % port, timeout=1); break
    except Exception: time.sleep(.05)
print(json.dumps([post("Bearer " + token, "http-1", "over http"), post("Bearer nope-nope-nope-nope", "http-2", "bad"),
                  post("", "http-3", "none"), post("bearer " + token, "http-4", "lower-case scheme")]))
PY
kill "$SRV_PID" 2>/dev/null || true; wait "$SRV_PID" 2>/dev/null || true; SRV_PID=""
chk "HTTP: Bearer token accepted" 202 "$(jq -r '.[0].status' "$TMP/http.json")"
chk "HTTP: wrong token answers not found" 404 "$(jq -r '.[1].status' "$TMP/http.json")"
chk "HTTP: no credential answers not found" 404 "$(jq -r '.[2].status' "$TMP/http.json")"
chk "HTTP: wrong-token body equals unknown-route body" '{"ok":false,"error":"not found"}' "$(jq -r '.[1].body' "$TMP/http.json")"
chk "HTTP: scheme is case-insensitive" 202 "$(jq -r '.[3].status' "$TMP/http.json")"
chk "HTTP: token not in the database" 0 "$(sqlite3 "$DB" .dump | grep -c -- "$TOKEN")"

# --- rotate keeps the mode and its header-safe rule --------------------------------
set +e
printf '%s\n' 'rotated with a space 12345' | "$FIVE" trigger rotate phone --secret-from-stdin --json >/dev/null 2>&1
chk "rotate refuses a non-header-safe bearer secret" 3 "$?"
set -e
printf '%s\n' 'phoneTOKEN_ROTATED_9876543210' | "$FIVE" trigger rotate phone --secret-from-stdin --json >/dev/null
recv phone "$TMP/signed.json" rot-1 'phoneTOKEN_ROTATED_9876543210' > "$TMP/rot.out" 2>/dev/null
chk "rotated token accepted (mode kept)" accepted "$(jq -r '.data.outcome' "$TMP/rot.out")"

rm -rf "$TMP"
summary
(( F == 0 ))
