#!/usr/bin/env bash
# DIVE-12187: an agent that takes its own next task sees the dispatcher's order.
#
# A webhook made with --start-now promises that its task is the agent's next one,
# and that several calls start in the order they came. Only the dispatcher kept
# that. Seen on a client's server: three such tasks waited (medium, high, medium),
# the agent read `task ls --assignee` and started the newest.
#
# The real verbs, picker and store, on a throwaway board. Nothing is stubbed but
# who is calling (task_actor).
#
# Run: bash tests/task_start_now_order_unit.sh   (no root, no network).
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1
SRC=src
TMP="$(mktemp -d "${TMPDIR:-/tmp}/start-now-order.XXXXXX")"

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh cmd_task.sh cmd_org.sh cmd_project.sh cmd_heartbeat.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
STATE_DIR="$TMP"; TASKS_DIR="$STATE_DIR/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"
AUDIT_LOG="$TMP/audit.log"; JSON_MODE=0
mkdir -p "$TASKS_DIR"
echo '{"agents":{"jane":{"heartbeat":{"enabled":true}},"bob":{"heartbeat":{"enabled":true}}}}' > "$STATE_DIR/agents.json"
set +e
tasks_db_init
ACTOR=jane
task_actor() { printf '%s' "$ACTOR"; }

PASS=0; FAIL=0
is() { if [[ "$2" == "$3" ]]; then PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; else FAIL=$((FAIL+1)); printf 'FAIL - %s\n   want=[%s] got=[%s]\n' "$1" "$2" "$3"; fi; }

NOW=$(date +%s)
row() { # <ident> <priority> <created_by> [stamp epoch] [assignee]
  db "INSERT INTO tasks (ident,title,body,priority,assignee,created_by,kind,status,created_at)
      VALUES ('$1','title $1','','$2','${5:-jane}','$3','standard','todo',datetime('now','-1 hour'));"
  local id; id=$(db "SELECT id FROM tasks WHERE ident='$1';")
  [[ -z "${4:-}" ]] || db "INSERT INTO task_prefs (key,value) VALUES ('start_now_$id','$4');"
  printf '%s' "$id"
}
fresh() { db "DELETE FROM task_deps; DELETE FROM tasks; DELETE FROM task_prefs WHERE key GLOB 'start_now_*';"; ACTOR=jane; }
stamp() { db "SELECT COUNT(*) FROM task_prefs WHERE key='start_now_$1';"; }
st() { db "SELECT status FROM tasks WHERE id=$1;"; }
ls_json() { ( JSON_MODE=1; cmd_task_ls "$@" 2>/dev/null ); }
idents() { jq -r '[.data.tasks[].ident] | join(",")'; }
picks() { local i out=""; for i in $(_hb_pick_tasks jane 20); do out+="${out:+,}$(db "SELECT ident FROM tasks WHERE id=$i;")"; done; printf '%s' "$out"; }
start() { ( cmd_task_start "$1" --no-preflight ) 2>"$TMP/err" >"$TMP/out"; RC=$?; }
note() { grep -c 'should go first' "$TMP/err"; }

# --- the list: the client's case, plus ordinary work ---------------------------------
seed() { fresh; U=$(row T-1 urgent main); A=$(row T-2 medium trigger "$NOW"); B=$(row T-3 high trigger "$NOW"); C=$(row T-4 medium trigger "$NOW"); L=$(row T-5 low main); }
seed
is 'L1 one agent: webhook tasks first, in arrival order whatever their priority, then the rest' 'T-2,T-3,T-4,T-1,T-5' "$(ls_json --assignee=jane | idents)"
is 'L2 the dispatcher has the same order' 'T-2,T-3,T-4,T-1,T-5' "$(picks)"
is 'L3 --json marks them, and says false on the others' 'true,true,true,false,false' "$(ls_json --assignee=jane | jq -r '[.data.tasks[].start_now|tostring] | join(",")')"
TXT=$(cmd_task_ls --assignee=jane 2>/dev/null)
is 'L4 the text list marks them too' 'T-2,T-3,T-4' "$(grep 'todo (start now)' <<<"$TXT" | grep -o 'T-[0-9]' | sort -u | paste -sd,)"
is 'L5 --mine is the same list' 'T-2,T-3,T-4,T-1,T-5' "$(ls_json --mine | idents)"
is 'L6 the whole board keeps its order, marked' 'T-1,T-3,T-2,T-4,T-5 3' "$(ls_json | idents) $(ls_json | jq '[.data.tasks[]|select(.start_now)]|length')"

# A row that cannot be started now is not marked and not first, here and there.
fresh; U=$(row T-1 urgent main); A=$(row T-2 medium trigger "$NOW"); row T-3 medium trigger "$((NOW-90000))" >/dev/null
row T-4 medium bob "$NOW" >/dev/null; row T-5 medium trigger >/dev/null
db "INSERT INTO task_deps (task_id,blocked_by) VALUES ($A,$U);"
is 'L7 blocked, a day old, not from a webhook, or without the mark: none is first or marked' 'T-1/0/T-1' \
  "$(ls_json --assignee=jane | jq -r '.data.tasks[0].ident')/$(ls_json --assignee=jane | jq '[.data.tasks[]|select(.start_now)]|length')/$(picks | cut -d, -f1)"

# --- task start -------------------------------------------------------------------
seed; start T-4
is 'S1 starting the newest works, and one line names the one that should go first' "0/in_progress/1/T-2" "$RC/$(st "$C")/$(note)/$(grep -o 'T-[0-9]* should go first' "$TMP/err" | cut -d' ' -f1)"
is 'S2 nothing of it on stdout' 0 "$(grep -c 'should go first' "$TMP/out")"
seed; start T-1
is 'S3 so does starting an urgent ordinary row' "0/in_progress/1" "$RC/$(st "$U")/$(note)"
seed; start T-2
is 'S4 starting the first one says nothing' "0/in_progress/0" "$RC/$(st "$A")/$(note)"
seed; db "UPDATE tasks SET status='in_progress', started_at=datetime('now') WHERE id=$U;"; start T-1
is 'S5 nor does a start on a row the dispatcher has already claimed' "0/0" "$RC/$(note)"
seed; row T-9 medium main "" bob >/dev/null; ACTOR=bob; start T-9
is "S6 nor does another agent's start" "0/0" "$RC/$(note)"
seed; ACTOR=cli; start T-1
is 'S7 a caller nobody can name: the row'"'"'s own agent is asked about' "0/1" "$RC/$(note)"
seed; ( JSON_MODE=1; cmd_task_start T-1 --no-preflight ) 2>/dev/null >"$TMP/out"
is 'S8 --json stays one JSON answer' true "$(jq -r .ok "$TMP/out" 2>/dev/null)"

# --- the mark is spent ------------------------------------------------------------
seed; start T-2; is 'M1 a start spends the mark' 0 "$(stamp "$A")"
db "UPDATE tasks SET status='todo', started_at=NULL WHERE id=$A;"
is 'M2 so a row put back to todo waits its normal turn' 'T-3,T-4,T-1,T-2,T-5' "$(picks)"
seed; ( cmd_task_done T-2 --result=answered ) >/dev/null 2>&1; is 'M3 so does a close without a start' "done/0" "$(st "$A")/$(stamp "$A")"
seed; ( cmd_task_cancel T-2 --result=spam ) >/dev/null 2>&1; is 'M4 and a cancel' "cancelled/0" "$(st "$A")/$(stamp "$A")"
seed; _hb_claim_task jane "$A"; is 'M5 and the dispatcher'"'"'s claim' "in_progress/0" "$(st "$A")/$(stamp "$A")"
seed; db "UPDATE tasks SET assignee='bob', handoff_delivered_at=datetime('now') WHERE id=$A;"
is 'M6 and a delivery to a grader, which leaves the row todo' "todo/0" "$(st "$A")/$(stamp "$A")"
seed; db "UPDATE tasks SET status='blocked' WHERE id=$A; UPDATE tasks SET status='todo', priority='low' WHERE id=$A;"
is 'M7 waiting on something and coming back keeps it: nobody has started the work' 1 "$(stamp "$A")"
is 'M8 the other marks are untouched' "1/1" "$(stamp "$B")/$(stamp "$C")"

# --- a store from before this ------------------------------------------------------
seed; db "DROP TRIGGER tasks_start_now_spent_au; UPDATE tasks SET status='done' WHERE id=$A;
          UPDATE task_prefs SET value='11979-1' WHERE key='schema_epoch';"
is 'G1 control: without the trigger the mark stays' 1 "$(stamp "$A")"
( tasks_db_init ) >/dev/null 2>&1
is 'G2 an existing store gets the trigger, the leftover mark goes, a waiting one stays' "1/0/1/$_TASKS_SCHEMA_EPOCH" \
  "$(db "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND name='tasks_start_now_spent_au';")/$(stamp "$A")/$(stamp "$B")/$(db "SELECT value FROM task_prefs WHERE key='schema_epoch';")"
db "UPDATE tasks SET status='cancelled' WHERE id=$B;"; is 'G3 and it works there' 0 "$(stamp "$B")"

echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
