#!/usr/bin/env bash
# DIVE-10262 (E): removing an agent on an office archives its chat. A new agent
# with the same name showed the old agent's messages in the office app.
#
#   R. the REAL office server on bun (loopback, throwaway cert): bob has a chat
#      and a member granted bob; `admin chat-archive bob` runs against the live
#      db while the server serves (as `agent rm` does). Then bob is off every
#      list, his chat is empty, the grant is gone, the rows are kept under a name
#      no screen reads, and a new bob (its first poll) is back with an empty chat.
#   L. /me says whether the office is local-only (the app hides work-account
#      sign-in then: it needs Microsoft's or Google's servers).
#   W. the wiring: `agent rm` calls it, and it is a no-op off an office / not root.
#
# Needs bun, openssl, curl, jq.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.."
PASS=0; FAIL=0
ok_(){ PASS=$((PASS+1)); printf 'ok   %s\n' "$1"; }
bad_(){ FAIL=$((FAIL+1)); printf 'FAIL %s — %s\n' "$1" "${2:-}"; }
check(){ if eval "$2" >/dev/null 2>&1; then ok_ "$1"; else bad_ "$1" "$2"; fi; }

TMPD="$(mktemp -d "${TMPDIR:-/tmp}/office-rm.XXXXXX")"
SRV_PID=""
trap 'rc=$?; [[ -n "$SRV_PID" ]] && kill "$SRV_PID" 2>/dev/null; rm -rf "$TMPD"; echo "HARNESS-RC=$rc"' EXIT
for f in header.sh lib/error_codes.sh lib/output.sh cmd_local_chat_server.sh cmd_local_chat.sh; do source "src/$f"; done
set +e

BUN=$(command -v bun || echo /usr/local/bin/bun)
if [[ ! -x "$BUN" ]]; then bad_ 'R0 bun present' "no bun"; echo "PASS=$PASS FAIL=$FAIL"; exit 1; fi
_local_chat_server_ts >"$TMPD/server.ts"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 -subj "/CN=t" \
  -addext "subjectAltName=IP:127.0.0.1" -keyout "$TMPD/key.pem" -out "$TMPD/cert.pem" >/dev/null 2>&1
printf 'CONNECTORD_TOKEN="boxtok-123"\n' >"$TMPD/connectord.env"
# The file is written at server start; bob is in it (removed later, no restart).
printf '["alice","bob"]\n' >"$TMPD/agents.json"
STATE="$TMPD/state"; mkdir -p "$STATE"

LAN=$((20000 + RANDOM % 20000)); LOOP=$((LAN + 1))
LC_STATE="$STATE" LC_LAN_ADDR=127.0.0.1 LC_LAN_PORT=$LAN LC_LOOP_PORT=$LOOP LC_CERT="$TMPD/cert.pem" LC_KEY="$TMPD/key.pem" \
  LC_TOKEN_FILE="$TMPD/connectord.env" LC_AGENTS_FILE="$TMPD/agents.json" LC_UPLOADS="$TMPD/uploads" LC_PANEL_SOCK="$TMPD/none.sock" \
  LC_LOCAL_ONLY_FILE="$TMPD/local-only" "$BUN" "$TMPD/server.ts" serve >"$TMPD/server.log" 2>&1 & SRV_PID=$!
for _ in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:$LOOP/" && break; sleep 0.1; done

B="http://127.0.0.1:$LOOP"; W="https://127.0.0.1:$LAN"; X="$W/api/proxy"
as_(){ local j="$1"; shift; curl -sSk -b "$TMPD/$j" -c "$TMPD/$j" -H "origin: $W" -H 'content-type: application/json' "$@"; }
box(){ curl -sS -H "Authorization: Bearer boxtok-123" -H 'content-type: application/json' "$@"; }
admin_(){ LC_STATE="$STATE" "$BUN" "$TMPD/server.ts" admin "$@"; }
convs_(){ as_ "$1" "$X/server/conversations" | jq -c '[.conversations[].dmAgent]'; }

# An owner device, then a member granted bob only.
OWNER=ownerCookie0123456789abcdefABCDEF
"$BUN" -e '
import { Database } from "bun:sqlite";
import { createHash } from "node:crypto";
const db = new Database(process.argv[1] + "/chat.db");
db.query("INSERT INTO people (id, name, role, created) VALUES (?, ?, ?, 1)").run("bb0000000001", "Boss", "owner");
db.query("INSERT INTO devices (id, name, cookie_hash, created, last_seen, role, person) VALUES (?, ?, ?, 1, 1, ?, ?)")
  .run("dd0000000001", "Boss laptop", createHash("sha256").update(process.argv[2]).digest("hex"), "owner", "bb0000000001");
' "$STATE" "$OWNER"
printf '127.0.0.1\tFALSE\t/\tTRUE\t0\tlc_dev\t%s\n' "$OWNER" >"$TMPD/boss"
L=$(as_ boss -X POST -d '{"name":"Dana","agents":["bob"]}' "$X/team/invite" | jq -r .link)
as_ dana -X POST -d "{\"token\":\"${L#*#}\"}" "$X/team/accept" >/dev/null

as_ boss -X POST -d '{"agent":"bob","body":"old question for bob"}' "$X/server/messages" >/dev/null
box "$B/server/messages/pending?agent=bob" >/dev/null
box -d '{"agent":"bob","body":"old answer from bob"}' "$B/server/messages/event" >/dev/null
box -d '{"agent":"alice","body":"alice keeps hers"}' "$B/server/messages/event" >/dev/null
check 'R0 before: the owner sees bob and alice; bob has his chat; Dana has bob' \
  '[[ "$(convs_ boss)" == "[\"alice\",\"bob\"]" && "$(as_ boss "$X/server/messages?agent=bob" | jq ".messages | length")" == 2 && "$(convs_ dana)" == "[\"bob\"]" ]]'

r=$(admin_ chat-archive bob)
check 'R1 admin chat-archive bob answers ok with the rows it moved' '[[ "$(jq -c "[.ok,.archived]" <<<"$r")" == "[true,2]" ]]'
check 'R2 bob is off the owner'"'"'s list at once, no restart; alice stays' '[[ "$(convs_ boss)" == "[\"alice\"]" ]]'
check 'R3 bob'"'"'s old messages are not served' '[[ "$(as_ boss "$X/server/messages?agent=bob" | jq ".messages | length")" == 0 ]]'
check 'R4 alice'"'"'s chat is untouched' '[[ "$(as_ boss "$X/server/messages?agent=alice" | jq -r ".messages[0].body")" == "alice keeps hers" ]]'
check 'R5 Dana'"'"'s grant to bob went with him' '[[ "$(convs_ dana)" == "[]" ]]'
check 'R6 the rows are kept on the box under a name no screen reads (bob~<time>)' \
  '[[ "$("$BUN" -e "import { Database } from \"bun:sqlite\"; const d = new Database(process.argv[1] + \"/chat.db\"); console.log(d.query(\"SELECT COUNT(*) AS n FROM messages WHERE agent LIKE ?\").get(\"bob~%\").n)" "$STATE")" == 2 ]]'
check 'R7 an agent name that is not one is refused (no write)' '! admin_ chat-archive "../x" >/dev/null 2>&1'

# A new bob: its first poll puts it back on the team, with an empty chat.
box "$B/server/messages/pending?agent=bob" >/dev/null
check 'R8 a new bob (first poll) is listed again' '[[ "$(convs_ boss)" == "[\"alice\",\"bob\"]" ]]'
check 'R9 ...and its chat starts empty' '[[ "$(as_ boss "$X/server/messages?agent=bob" | jq ".messages | length")" == 0 ]]'
check 'R10 ...and Dana does not inherit it (the owner grants it again)' '[[ "$(convs_ dana)" == "[]" ]]'
box -d '{"agent":"bob","body":"hi, I am the new bob"}' "$B/server/messages/event" >/dev/null
check 'R11 the new bob'"'"'s messages show, only them' '[[ "$(as_ boss "$X/server/messages?agent=bob" | jq -c "[.messages[].body]")" == "[\"hi, I am the new bob\"]" ]]'

# ── L. local-only on /me ──────────────────────────────────────────────────────
check 'L1 /me says localOnly false while the switch file is absent' '[[ "$(as_ boss "$X/me" | jq -c .localOnly)" == false ]]'
touch "$TMPD/local-only"
check 'L2 ...and true once it exists, no restart' '[[ "$(as_ boss "$X/me" | jq -c .localOnly)" == true ]]'

# ── W. the wiring ─────────────────────────────────────────────────────────────
RM_BODY=$(awk '/^cmd_rm\(\)/,/^}/' src/cmd_agent_lifecycle.sh); ARCH_BODY=$(declare -f _lc_chat_archive)
check 'W1 agent rm archives the office chat' 'grep -qF "_lc_chat_archive \"\$name\"" <<<"$RM_BODY"'
check 'W2 off an office (no server staged) it returns before running anything' 'grep -qF "server.ts\" ]] || return 0" <<<"$ARCH_BODY"'
check 'W3 not root: a no-op, rc 0' '[[ "$(id -u)" != 0 ]] && _lc_chat_archive bob && [[ -z "$(_lc_chat_archive bob 2>&1)" ]]'

echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
