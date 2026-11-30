#!/usr/bin/env bash
# DIVE-9630: per-task tokens for a CODEX seat.
#
# Before this row both per-task readers in cmd_loop.sh read `~/.claude/projects`
# only: `_spend_scan_task_ids` SKIPPED a codex seat (its rows read 0 spend), and
# a codex seat's segment had no session id at all (task_sessions.session_id came
# from CLAUDE_CODE_SESSION_ID only), so `_spend_scan_task_sessions` read
# NOT-REACHED for every codex row. This grades:
#   1. the segment writer takes CODEX_THREAD_ID when there is no Claude id,
#   2. the session reader finds the thread's rollout and charges each row only
#      its own turns, differencing the CUMULATIVE token_count counter,
#   3. cache reads are excluded (cached_input_tokens is a SUBSET of input),
#   4. a counter that goes down is a new epoch, not negative spend,
#   5. no rollout for the thread / an unreadable day dir reads NOT-REACHED,
#   6. the assignee-window reader now reads a codex seat instead of skipping it.
#
# Every number below is also checked against the pre-9630 answer in the arm's
# message, so a fixture that charged nothing cannot pass by printing 0.
#
# Run: bash tests/codex_task_tokens_unit.sh   (no root, no network.)
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; chmod -R u+rwx "${TMP:-/nonexistent}" 2>/dev/null; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
. "$(dirname "${BASH_SOURCE[0]}")/lib/actor_seam.sh"
as_agent() { local _w="$1"; shift; ( actor_seam_as "$_w"; "$@" ); }
SRC=src
TMP="$(mktemp -d /tmp/codex-task-tok.XXXXXX)"

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh lib/codex_rollout.sh cmd_task.sh cmd_org.sh \
         cmd_project.sh cmd_loop.sh; do
  source "$SRC/$f"
done

STATE_DIR="$TMP"; TASKS_DIR="$STATE_DIR/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"
JSON_MODE=1
mkdir -p "$TASKS_DIR"
set +e
tasks_db_init; _tasks_db_migrate

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
jf()    { jq -r "$1" 2>/dev/null; }

now=$(date +%s)
sqlts() { date -u -d "@$1" '+%F %T'; }
isots() { date -u -d "@$1" '+%FT%T.000Z'; }

REGISTRY="$TMP/registry.json"; export REGISTRY
HOMES_JSON="{}"; REG_SEATS=""
reg_write() {
  local j='{"agents":{' first=1 s
  for s in $REG_SEATS; do [[ $first == 1 ]] || j="$j,"; j="$j\"${s%%:*}\":{\"type\":\"${s##*:}\"}"; first=0; done
  printf '%s}}' "$j" > "$REGISTRY"
}
# mkhome <seat> <type> — sets $RDIR to today's rollout day dir. Not a $(...):
# the home map must land in THIS shell.
mkhome() {
  local seat="$1" type="$2" h="$TMP/home-$1"
  RDIR="$h/.codex/sessions/$(date -u +%Y/%m/%d)"
  mkdir -p "$RDIR" "$h/.claude/projects/p"
  HOMES_JSON=$(printf '%s' "$HOMES_JSON" | jq -c --arg k "$seat" --arg v "$h" '.[$k]=$v')
  LOOP_HOME_OVERRIDE_JSON="$HOMES_JSON"; export LOOP_HOME_OVERRIDE_JSON
  REG_SEATS="$REG_SEATS $seat:$type"; reg_write
}
# snap <file> <epoch> <input> <cached> <output> — one CUMULATIVE token_count.
snap() {
  printf '{"timestamp":"%s","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":%d,"cached_input_tokens":%d,"cache_write_input_tokens":0,"output_tokens":%d,"reasoning_output_tokens":0,"total_tokens":0}},"rate_limits":null}}\n' \
    "$(isots "$2")" "$3" "$4" "$5" >> "$1"
}
meta() { printf '{"timestamp":"%s","type":"session_meta","payload":{"id":"%s"}}\n' "$(isots "$2")" "$3" > "$1"; }
mkrow() {
  local out; out=$(as_agent "$1" cmd_task_add --assignee="$1" -- "$2" 2>"$TMP/err")
  printf '%s' "$out" | jf '.data.id'
}
setwin() { # setwin <tid> <sid> <seat> <start> <end|->
  local tid="$1" sid="$2" seat="$3" s="$4" e="$5" send="NULL"
  [[ "$e" != "-" ]] && send="'$(sqlts "$e")'"
  db "DELETE FROM task_sessions WHERE task_id=${tid};"
  db "INSERT INTO task_sessions (task_id,session_id,agent,started_at,ended_at)
      VALUES (${tid},'${sid}','${seat}','$(sqlts "$s")',${send});"
  db "UPDATE tasks SET assignee='${seat}', started_at='$(sqlts "$s")', done_at=${send} WHERE id=${tid};"
}
new() { local o rc; o=$(_spend_scan_task_sessions "[$1]" 2>"$TMP/new.err"); rc=$?; printf '%s:%s' "$rc" "$o"; }
win() { local o rc; o=$(_spend_scan_task_ids "[$1]" 2>"$TMP/win.err"); rc=$?; printf '%s:%s' "$rc" "$o"; }

# ============================================================================
# ARM 1 — the writer, through the real verb: a codex seat's segment names its
# thread. Pre-9630 this column was NULL for every codex row.
# ============================================================================
mkhome cxW codex
TIDW="019a0000-aaaa-7bbb-8ccc-000000000001"
tW=$(mkrow cxW "codex wiring")
unset CLAUDE_CODE_SESSION_ID
export CODEX_THREAD_ID="$TIDW"
as_agent cxW cmd_task_start "$tW" >/dev/null 2>"$TMP/err"
sidW=$(db "SELECT IFNULL(session_id,'NULL') FROM task_sessions WHERE task_id=${tW};")
[[ "$sidW" == "$TIDW" ]] \
  && ok_t "task start on a codex seat records CODEX_THREAD_ID as the segment's session" \
  || bad_t "codex segment carries no thread id (pre-9630: NULL)" "sid=$sidW err=$(cat "$TMP/err")"

export CLAUDE_CODE_SESSION_ID="11111111-aaaa-4bbb-8ccc-111111111111"
[[ "$(_task_session_env_id)" == "$CLAUDE_CODE_SESSION_ID" ]] \
  && ok_t "a Claude session id still wins when both are set" \
  || bad_t "CODEX_THREAD_ID displaced the Claude id" "$(_task_session_env_id)"
export CODEX_THREAD_ID="../../etc/*"; unset CLAUDE_CODE_SESSION_ID
[[ -z "$(_task_session_env_id)" ]] \
  && ok_t "a hostile CODEX_THREAD_ID ('../../etc/*') is treated as absent" \
  || bad_t "hostile thread id stored" "$(_task_session_env_id)"
unset CODEX_THREAD_ID

# ============================================================================
# ARM 2 — two rows in sequence on ONE thread: each gets its own turns only.
# Cumulative snapshots: 0 -> (1000 in, 900 cached, 50 out) -> (3000, 2000, 150)
# -> (3500, 2300, 200). Charges = (in-cached)+out per delta: 150, 1000, 250.
# Row A [t-300, t-150): first two snapshots = 1150. Row B [t-150, now): 250.
# ============================================================================
mkhome cxA codex
TIDA="019a0000-aaaa-7bbb-8ccc-00000000000a"
RA="$RDIR/rollout-2026-11-30T00-00-00-$TIDA.jsonl"
meta "$RA" $((now-400)) "$TIDA"
snap "$RA" $((now-250)) 1000 900 50
snap "$RA" $((now-200)) 3000 2000 150
snap "$RA" $((now-100)) 3500 2300 200
# a decoy thread on the same seat, inside both windows: must not be charged
snap "$RDIR/rollout-2026-11-30T00-00-01-019a0000-aaaa-7bbb-8ccc-0000000000ff.jsonl" $((now-120)) 90000 0 0
tA=$(mkrow cxA "codex row A"); tB=$(mkrow cxA "codex row B")
setwin "$tA" "$TIDA" cxA $((now-300)) $((now-150))
setwin "$tB" "$TIDA" cxA $((now-150)) -
rA=$(new "$tA"); rB=$(new "$tB")
[[ "$rA" == "0:1150" ]] \
  && ok_t "row A on a codex thread = 1150 (two snapshot deltas, cache reads excluded)" \
  || bad_t "row A wrong (pre-9630: 4:NOT-REACHED)" "got=$rA err=$(cat "$TMP/new.err")"
[[ "$rB" == "0:250" ]] \
  && ok_t "row B on the same thread = 250 (only its own delta, decoy thread not charged)" \
  || bad_t "row B wrong" "got=$rB err=$(cat "$TMP/new.err")"

# ============================================================================
# ARM 3 — a counter that goes DOWN (a new process on the same file) is a new
# epoch: its whole value is spend, never a negative delta clamped to 0.
# ============================================================================
mkhome cxE codex
TIDE="019a0000-aaaa-7bbb-8ccc-00000000000e"
RE="$RDIR/rollout-2026-11-30T00-00-00-$TIDE.jsonl"
snap "$RE" $((now-250)) 5000 0 0
snap "$RE" $((now-200)) 400 100 20
tE=$(mkrow cxE "epoch row")
setwin "$tE" "$TIDE" cxE $((now-300)) -
rE=$(new "$tE")
[[ "$rE" == "0:5320" ]] \
  && ok_t "a counter reset reads as a new epoch: 5000 + (400-100+20) = 5320" \
  || bad_t "epoch reset mis-read" "got=$rE"

# ============================================================================
# ARM 4 — no rollout for the thread: NOT-REACHED, never 0.
# ============================================================================
tM=$(mkrow cxE "missing thread row")
setwin "$tM" "019a0000-aaaa-7bbb-8ccc-0000000000aa" cxE $((now-300)) -
rM=$(new "$tM")
[[ "$rM" == "4:NOT-REACHED" ]] \
  && ok_t "a thread with no rollout reads NOT-REACHED (rc 4)" \
  || bad_t "missing rollout did not read NOT-REACHED" "got=$rM"

# ============================================================================
# ARM 5 — the assignee-window reader. Pre-9630 it skipped a codex seat, so the
# loop's spend ceiling never moved for one. Seat cxA's whole spend inside row
# A's window is its thread (1150) plus the decoy (90000, at now-120 -> outside
# A's window [t-300, t-150]) — so 1150.
# ============================================================================
rW=$(win "$tA")
[[ "$rW" == "0:1150" ]] \
  && ok_t "assignee-window reader now reads a codex seat (1150; pre-9630 skipped it -> 0)" \
  || bad_t "window reader on a codex seat" "got=$rW err=$(cat "$TMP/win.err")"

# ============================================================================
# ARM 6 — an unreadable day dir is a blind spot, not zero (non-root only).
# ============================================================================
if [[ $(id -u) -ne 0 ]]; then
  mkhome cxU codex
  TIDU="019a0000-aaaa-7bbb-8ccc-00000000000c"
  snap "$RDIR/rollout-2026-11-30T00-00-00-$TIDU.jsonl" $((now-100)) 100 0 0
  tU=$(mkrow cxU "unreadable row")
  setwin "$tU" "$TIDU" cxU $((now-300)) -
  chmod 000 "$RDIR"
  rU=$(new "$tU"); rU2=$(win "$tU")
  chmod 755 "$RDIR"
  [[ "$rU" == "4:NOT-REACHED" && "${rU2%%:*}" == "2" ]] \
    && ok_t "unreadable rollout day dir: session reader NOT-REACHED, window reader rc 2" \
    || bad_t "unreadable day dir read as a number" "session=$rU window=$rU2"
else
  ok_t "unreadable-dir arm skipped (running as root: chmod 000 does not bind)"
fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
