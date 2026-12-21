#!/usr/bin/env bash
# DIVE-11163: a recurring TEMPLATE's own assignee closed it and its schedule
# stopped with no signal (chill-gorge: a body edit woke the seat ON the
# template, its text said "end this row", the seat ran `task done <template>`,
# the next day's run never fired). Grades the three arms of the fix:
#   T1 `task done` on an open template is refused, for any caller
#   T2 `task cancel` by the template's assignee (not its filer) is refused
#      without --stop-schedule=<why>; with it, it cancels
#   T3 the filer (and any other seat) still cancels it — DIVE-2055's stop lever
#   T4 a RUN of the template closes normally, as its assignee
#   T5 `_hb_wake` never wakes a seat on a template
#   T6 `task rearm` puts a closed template's schedule back; refuses a run,
#      an open template, and a missing reason
# Isolated: throwaway STATE_DIR; the live tasks.db is never touched.
# Run: bash tests/recurring_template_close_guard_unit.sh  (no root, no network).
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src
TMP="$(mktemp -d /tmp/rt-close-guard-unit.XXXXXX)"

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh cmd_task.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
STATE_DIR="$TMP"; TASKS_DIR="$STATE_DIR/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"
GATE_PROOF_KEY="$STATE_DIR/gate-proof.key"
GATE_PROOF_ENFORCE="$STATE_DIR/gate-proof.enforce"
JSON_MODE=1
mkdir -p "$TASKS_DIR"; set +e

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

tasks_db_init
audit_log() { :; }
ACTOR="vesper"
task_actor() { [[ -n "${1:-}" ]] && { printf '%s' "$1"; return; }; printf '%s' "$ACTOR"; }

seed_tmpl() { db "INSERT INTO tasks (ident, title, status, created_by, assignee, kind, schedule) VALUES ('$1','daily check','todo','claude','vesper','recurring','0 10 * * *');"; }
seed_run()  { local t; t=$(db "SELECT id FROM tasks WHERE ident='$2';")
              db "INSERT INTO tasks (ident, title, status, created_by, assignee, kind, from_template_id) VALUES ('$1','daily check','todo','claude','vesper','standard',$t);"; }
statusof()  { db "SELECT status FROM tasks WHERE ident='$1';"; }

# --- T1: done on an open template is refused, for the assignee AND for others.
seed_tmpl DIVE-501; seed_run DIVE-502 DIVE-501
ACTOR=vesper
out=$( (cmd_task_done DIVE-501 --result="SUMMARY ok" --no-preflight) 2>&1); rc=$?
[[ $rc -ne 0 && "$(statusof DIVE-501)" == "todo" ]] \
  && ok_t "T1 done on a template by its assignee is refused; template stays todo" \
  || bad_t "T1 assignee done refused" "rc=$rc status=$(statusof DIVE-501) out=$out"
[[ "$out" == *"DIVE-502"* && "$out" == *"task cancel DIVE-501"* ]] \
  && ok_t "T1 refusal names the open run and how to stop the schedule on purpose" \
  || bad_t "T1 refusal text" "out=$out"
ACTOR=main
out=$( (cmd_task_done DIVE-501 --result="SUMMARY ok" --no-preflight) 2>&1); rc=$?
[[ $rc -ne 0 && "$(statusof DIVE-501)" == "todo" ]] \
  && ok_t "T1 done on a template by another seat is refused too" \
  || bad_t "T1 other done refused" "rc=$rc status=$(statusof DIVE-501) out=$out"

# --- T2: cancel by the assignee needs --stop-schedule=<why>.
ACTOR=vesper
out=$( (cmd_task_cancel DIVE-501 --result="ending this row") 2>&1); rc=$?
[[ $rc -ne 0 && "$(statusof DIVE-501)" == "todo" ]] \
  && ok_t "T2 cancel by the assignee without --stop-schedule is refused" \
  || bad_t "T2 assignee cancel refused" "rc=$rc status=$(statusof DIVE-501) out=$out"
[[ "$out" == *"--stop-schedule"* ]] \
  && ok_t "T2 refusal names --stop-schedule" || bad_t "T2 refusal text" "out=$out"
out=$( (cmd_task_cancel DIVE-501 --result="retiring the check" --stop-schedule="owner asked to stop") 2>&1); rc=$?
[[ $rc -eq 0 && "$(statusof DIVE-501)" == "cancelled" ]] \
  && ok_t "T2 cancel by the assignee WITH --stop-schedule cancels" \
  || bad_t "T2 stated-intent cancel" "rc=$rc status=$(statusof DIVE-501) out=$out"

# --- T3: the filer, and any other seat, cancel as before (DIVE-2055).
seed_tmpl DIVE-503
ACTOR=claude
cmd_task_cancel DIVE-503 --result="retiring" >/dev/null 2>&1
[[ "$(statusof DIVE-503)" == "cancelled" ]] \
  && ok_t "T3 the filer cancels a template unchanged" || bad_t "T3 filer cancel" "status=$(statusof DIVE-503)"
seed_tmpl DIVE-504
ACTOR=main
cmd_task_cancel DIVE-504 --result="retiring" >/dev/null 2>&1
[[ "$(statusof DIVE-504)" == "cancelled" ]] \
  && ok_t "T3 another seat cancels a template unchanged" || bad_t "T3 other cancel" "status=$(statusof DIVE-504)"
db "INSERT INTO tasks (ident, title, status, created_by, assignee, kind, schedule) VALUES ('DIVE-505','own reminder','todo','vesper','vesper','recurring','0 9 * * *');"
ACTOR=vesper
cmd_task_cancel DIVE-505 --result="no longer needed" >/dev/null 2>&1
[[ "$(statusof DIVE-505)" == "cancelled" ]] \
  && ok_t "T3 a seat cancels a template it filed for itself" || bad_t "T3 self-filed cancel" "status=$(statusof DIVE-505)"

# --- T4: the RUN closes normally as its assignee.
ACTOR=vesper
out=$( (cmd_task_done DIVE-502 --result="SUMMARY all green" --no-preflight --no-pr) 2>&1); rc=$?
[[ "$(statusof DIVE-502)" == "done" ]] \
  && ok_t "T4 a run of the template closes normally" || bad_t "T4 run done" "rc=$rc status=$(statusof DIVE-502) out=$out"

# --- T5: _hb_wake never wakes a seat on a template.
# shellcheck source=/dev/null
source "$SRC/cmd_heartbeat.sh"
HBLOG=""; _hb_log() { HBLOG+="$*"$'\n'; }
_hb_wake_start_unit_if_needed() { echo "REACHED"; return 9; }
seed_tmpl DIVE-506
tid=$(db "SELECT id FROM tasks WHERE ident='DIVE-506';")
out=$(_hb_wake vesper false "$tid" DIVE-506 2>&1; echo "rc=$?")
[[ "$out" != *REACHED* && "$out" == *"rc=0"* ]] \
  && ok_t "T5 a wake on a template injects nothing" || bad_t "T5 template wake skipped" "out=$out"
seed_run DIVE-507 DIVE-506
rid=$(db "SELECT id FROM tasks WHERE ident='DIVE-507';")
out=$(_hb_wake vesper false "$rid" DIVE-507 2>&1; echo "rc=$?")
[[ "$out" == *REACHED* ]] \
  && ok_t "T5 a wake on a run of it still proceeds" || bad_t "T5 run wake proceeds" "out=$out"

# --- T6: rearm.
ACTOR=claude
out=$( (cmd_task_rearm DIVE-501) 2>&1); rc=$?
[[ $rc -ne 0 && "$(statusof DIVE-501)" == "cancelled" ]] \
  && ok_t "T6 rearm without --reason is refused" || bad_t "T6 reason required" "rc=$rc out=$out"
out=$( (cmd_task_rearm DIVE-501 --reason="closed by mistake") 2>&1); rc=$?
[[ $rc -eq 0 && "$(statusof DIVE-501)" == "todo" \
   && -z "$(db "SELECT COALESCE(done_at,'') FROM tasks WHERE ident='DIVE-501';")" \
   && "$(db "SELECT schedule FROM tasks WHERE ident='DIVE-501';")" == "0 10 * * *" ]] \
  && ok_t "T6 rearm puts the template back to todo, clears done_at, keeps the schedule" \
  || bad_t "T6 rearm" "rc=$rc status=$(statusof DIVE-501) out=$out"
[[ "$(db "SELECT result FROM tasks WHERE ident='DIVE-501';")" == *"rearmed"*"closed by mistake"* ]] \
  && ok_t "T6 rearm leaves a note on the row" || bad_t "T6 rearm note" "$(db "SELECT result FROM tasks WHERE ident='DIVE-501';")"
out=$( (cmd_task_rearm DIVE-501 --reason=x) 2>&1); rc=$?
[[ $rc -ne 0 ]] && ok_t "T6 rearm on an open template is refused" || bad_t "T6 open refused" "out=$out"
out=$( (cmd_task_rearm DIVE-502 --reason=x) 2>&1); rc=$?
[[ $rc -ne 0 && "$(statusof DIVE-502)" == "done" ]] \
  && ok_t "T6 rearm on a run (not a template) is refused" || bad_t "T6 run refused" "rc=$rc out=$out"

echo "-----"
printf 'recurring_template_close_guard_unit: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
