#!/usr/bin/env bash
# TIER: nightly — 13.1s measured (DIVE-9510), same shape as loop_spawn/loop_grade: too slow for the 300s PR core; changed-harnesses runs it on its own PR.
# DIVE-9510 isolated unit harness: a fire-and-forget loop (spawn/grade/panel
# WITHOUT --wait) reaches a terminal status once its children finish.
#
# Before the fix, the only code that wrote loop_runs.status/result_json was each
# driver's --wait tail, so `loop status` reported status:"running", result:null
# beside childCounts.done=1 forever (report 1631). Sources src/ libs, points
# STATE_DIR at a throwaway dir — never touches the live tasks.db.
# Run: bash tests/loop_finalize_unit.sh  (no root, no network).
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src
TMP="$(mktemp -d /tmp/loop-finalize-unit.XXXXXX)"

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh cmd_task.sh cmd_org.sh cmd_project.sh cmd_loop.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done

STATE_DIR="$TMP"
TASKS_DIR="$STATE_DIR/tasks"
TASKS_DB="$TASKS_DIR/tasks.db"
JSON_MODE=1
LOOP_POLL_SECS=1
export LOOP_POLL_SECS
mkdir -p "$TASKS_DIR"
set +e
# No usage registry in a unit harness: keep tokens_spent as stored.
_loop_refresh_spend() { db "SELECT COALESCE(tokens_spent,0) FROM loop_runs WHERE loop_id='$1';"; }
# The wake is a backgrounded sudo call — irrelevant here.
_loop_wake_agent() { return 0; }

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
# Under the bundle's real `set -euo pipefail` (src/header.sh), so a probe that
# would kill the verb in production kills it here too (stdout then empty → red).
status_of()  { ( set -euo pipefail; cmd_loop_status --handle="$1" ) 2>>"$TMP"/err; }
spawn_nowait() { ( cmd_loop_spawn --role=worker --agent=main --prompt="$1" ) 2>>"$TMP"/err; }
row_status() { db "SELECT status FROM loop_runs WHERE loop_id='$1';"; }

tasks_db_init

# --- F0: schema — params_json on a fresh store AND added to an existing one
has=$(db "SELECT 1 FROM pragma_table_info('loop_runs') WHERE name='params_json';")
[[ "$has" == "1" ]] && ok_t "fresh store: loop_runs.params_json present" || bad_t "F0 fresh" "missing"
OLD="$TMP/old"; mkdir -p "$OLD/tasks"
cp "$TASKS_DB" "$OLD/tasks/tasks.db"
sqlite3 "$OLD/tasks/tasks.db" "ALTER TABLE loop_runs DROP COLUMN params_json;"
# stamp the previous epoch, as a box on the last release carries
sqlite3 "$OLD/tasks/tasks.db" "UPDATE task_prefs SET value='8035-1' WHERE key='schema_epoch';"
gone=$(sqlite3 "$OLD/tasks/tasks.db" "SELECT COUNT(*) FROM pragma_table_info('loop_runs') WHERE name='params_json';")
( TASKS_DIR="$OLD/tasks"; TASKS_DB="$OLD/tasks/tasks.db"; STATE_DIR="$OLD"; tasks_db_init ) >/dev/null 2>&1
back=$(sqlite3 "$OLD/tasks/tasks.db" "SELECT COUNT(*) FROM pragma_table_info('loop_runs') WHERE name='params_json';")
[[ "$gone" == "0" && "$back" == "1" ]] && ok_t "existing store: migration adds params_json (was $gone → $back)" \
  || bad_t "F0 migrate" "before=$gone after=$back"

# --- F1: no-wait spawn, child still open → stays running (finalize is a no-op)
out=$(spawn_nowait "UNIQ_f1")
L1=$(jq -r '.data.loopId' <<<"$out"); T1=$(jq -r '.data.taskId' <<<"$out")
s=$(status_of "$L1")
[[ "$(jq -r '.data.status' <<<"$s")" == "running" && "$(jq -r '.data.result' <<<"$s")" == "null" ]] \
  && ok_t "open child → loop status still running" || bad_t "F1" "$s $(cat "$TMP"/err)"
db "UPDATE tasks SET status='in_progress' WHERE id=$T1;"
s=$(status_of "$L1")
[[ "$(jq -r '.data.status' <<<"$s")" == "running" ]] && ok_t "in_progress child → still running" || bad_t "F1b" "$s"

# --- F2: child done → status done with the task's result (the report-1631 repro)
db "UPDATE tasks SET status='done', result='shipped UNIQ_r2' WHERE id=$T1;"
s=$(status_of "$L1")
st=$(jq -r '.data.status' <<<"$s"); res=$(jq -r '.data.result' <<<"$s")
cd_=$(jq -r '.data.childCounts.done' <<<"$s"); stk=$(jq -r '.data.stuck' <<<"$s")
[[ "$st" == "done" && "$res" == "shipped UNIQ_r2" && "$cd_" == "1" && "$stk" == "false" ]] \
  && ok_t "done child → loop status done, result returned, not stuck" || bad_t "F2" "$s"

# --- F3: idempotent — a second read changes nothing in the row
before=$(db "SELECT status||'|'||updated_at||'|'||COALESCE(result_json,'') FROM loop_runs WHERE loop_id='$L1';")
sleep 1
s2=$(status_of "$L1")
after=$(db "SELECT status||'|'||updated_at||'|'||COALESCE(result_json,'') FROM loop_runs WHERE loop_id='$L1';")
[[ "$before" == "$after" && "$(jq -c '.data|del(.ageSecs)' <<<"$s")" == "$(jq -c '.data|del(.ageSecs)' <<<"$s2")" ]] \
  && ok_t "second status read is a no-op (row + output unchanged)" || bad_t "F3" "before=$before after=$after"
# a later change to the CHILD must not rewrite a finalized loop either
db "UPDATE tasks SET result='edited later' WHERE id=$T1;"
s3=$(status_of "$L1")
[[ "$(jq -r '.data.result' <<<"$s3")" == "shipped UNIQ_r2" ]] && ok_t "finalized loop is not re-finalized" || bad_t "F3b" "$s3"

# --- F4: child cancelled → escalated; rejected → escalated
out=$(spawn_nowait "UNIQ_f4"); L4=$(jq -r '.data.loopId' <<<"$out"); T4=$(jq -r '.data.taskId' <<<"$out")
db "UPDATE tasks SET status='cancelled' WHERE id=$T4;"
s=$(status_of "$L4")
[[ "$(jq -r '.data.status' <<<"$s")" == "escalated" ]] && ok_t "cancelled child → escalated" || bad_t "F4" "$s"
out=$(spawn_nowait "UNIQ_f4b"); L4b=$(jq -r '.data.loopId' <<<"$out"); T4b=$(jq -r '.data.taskId' <<<"$out")
db "UPDATE tasks SET status='rejected' WHERE id=$T4b;"
s=$(status_of "$L4b")
[[ "$(jq -r '.data.status' <<<"$s")" == "escalated" ]] && ok_t "rejected child → escalated" || bad_t "F4b" "$s"

# --- F5: kill requested on a no-wait loop, child then finishes → killed
out=$(spawn_nowait "UNIQ_f5"); L5=$(jq -r '.data.loopId' <<<"$out"); T5=$(jq -r '.data.taskId' <<<"$out")
db "UPDATE loop_runs SET kill_requested=1 WHERE loop_id='$L5';"
db "UPDATE tasks SET status='done', result='late' WHERE id=$T5;"
s=$(status_of "$L5")
[[ "$(jq -r '.data.status' <<<"$s")" == "killed" ]] && ok_t "kill-requested loop → killed (kill wins, as in the --wait tail)" || bad_t "F5" "$s"

# --- F6: loop collect writes it; collect and status agree
out=$(spawn_nowait "UNIQ_f6"); L6=$(jq -r '.data.loopId' <<<"$out"); T6=$(jq -r '.data.taskId' <<<"$out")
db "UPDATE tasks SET status='done', result='{\"n\":6}' WHERE id=$T6;"
c=$( ( cmd_loop_collect --handles="$L6" --timeout=5 ) 2>>"$TMP"/err )
rs=$(row_status "$L6")
s=$(status_of "$L6")
[[ "$(jq -r '.data.ok' <<<"$c")" == "1" && "$rs" == "done" && "$(jq -r '.data.status' <<<"$s")" == "done" \
   && "$(jq -c '.data.results[0]' <<<"$c")" == "$(jq -c '.data.result' <<<"$s")" ]] \
  && ok_t "collect finalizes the row; collect and status agree (status=done, same result)" \
  || bad_t "F6" "row=$rs collect=$c status=$s"

# --- F7: grade without --wait → done + scorecard using the STORED threshold
out=$(JSON_MODE=1 cmd_task_add "build it" --assignee=dev --accept="UNIQ_AC must compile" 2>>"$TMP"/err)
TGT=$(jq -r '.data.ident' <<<"$out")
g=$( ( cmd_loop_grade --target="$TGT" --verifier=main --threshold=85 ) 2>>"$TMP"/err )
LG=$(jq -r '.data.loopId' <<<"$g"); GT=$(jq -r '.data.graderTask' <<<"$g")
s=$(status_of "$LG")
[[ "$(jq -r '.data.status' <<<"$s")" == "running" && "$(jq -r '.data.scorecard' <<<"$s")" == "null" ]] \
  && ok_t "grade: open grader → running, no scorecard" || bad_t "F7a" "$s $g"
db "UPDATE tasks SET status='done', result='{\"overall\":80,\"criteria\":[{\"name\":\"c\",\"score\":80}]}' WHERE id=$GT;"
s=$(status_of "$LG")
[[ "$(jq -r '.data.status' <<<"$s")" == "done" && "$(jq -r '.data.scorecard.overall' <<<"$s")" == "80" \
   && "$(jq -r '.data.scorecard.threshold' <<<"$s")" == "85" && "$(jq -r '.data.scorecard.verdict' <<<"$s")" == "fail" \
   && "$(jq -r '.data.scorecard.target' <<<"$s")" == "$TGT" && "$(jq -r '.data.scorecard.grader' <<<"$s")" == "main" ]] \
  && ok_t "grade: finished grader → done, scorecard 80 vs stored threshold 85 → fail" || bad_t "F7b" "$s"
# a grader that answered garbage escalates (never a silent pass)
g=$( ( cmd_loop_grade --target="$TGT" --verifier=main ) 2>>"$TMP"/err )
LG2=$(jq -r '.data.loopId' <<<"$g"); GT2=$(jq -r '.data.graderTask' <<<"$g")
db "UPDATE tasks SET status='done', result='not json' WHERE id=$GT2;"
s=$(status_of "$LG2")
[[ "$(jq -r '.data.status' <<<"$s")" == "escalated" && "$(jq -r '.data.scorecard.verdict' <<<"$s")" == "escalated" ]] \
  && ok_t "grade: unparseable scorecard → escalated" || bad_t "F7c" "$s"

# --- F8: panel without --wait → running until every grader is done, then voted
p=$( ( cmd_loop_panel --agent=main --claim="UNIQ_claim" --n=3 --quorum=3 ) 2>>"$TMP"/err )
LP=$(jq -r '.data.loopId' <<<"$p")
mapfile -t PT < <(jq -r '.data.members[].taskId' <<<"$p")
db "UPDATE tasks SET status='done', result='{\"verdict\":\"pass\"}' WHERE id=${PT[0]};"
db "UPDATE tasks SET status='done', result='{\"verdict\":\"pass\"}' WHERE id=${PT[1]};"
s=$(status_of "$LP")
[[ "$(jq -r '.data.status' <<<"$s")" == "running" ]] && ok_t "panel: 2 of 3 graders done → still running" || bad_t "F8a" "$s $p"
db "UPDATE tasks SET status='done', result='{\"verdict\":\"fail\"}' WHERE id=${PT[2]};"
s=$(status_of "$LP")
[[ "$(jq -r '.data.status' <<<"$s")" == "done" && "$(jq -r '.data.result.verdict' <<<"$s")" == "fail" \
   && "$(jq -r '.data.result.quorum' <<<"$s")" == "3" && "$(jq -r '.data.result.pass' <<<"$s")" == "2" ]] \
  && ok_t "panel: all done → done, 2 pass vs stored quorum 3 → fail" || bad_t "F8b" "$s"

# --- F9: a store whose migration never added params_json still spawns and finalizes
NOP="$TMP/nop"; mkdir -p "$NOP/tasks"; cp "$TASKS_DB" "$NOP/tasks/tasks.db"
sqlite3 "$NOP/tasks/tasks.db" "ALTER TABLE loop_runs DROP COLUMN params_json;"
r9=$( TASKS_DIR="$NOP/tasks"; TASKS_DB="$NOP/tasks/tasks.db"; STATE_DIR="$NOP"
      _tasks_db_needs_migrate() { return 1; }; tasks_db_init() { return 0; }
      p=$( ( cmd_loop_panel --agent=main --claim="UNIQ_nocol" --n=2 --quorum=2 ) 2>/dev/null )
      lp=$(jq -r '.data.loopId' <<<"$p")
      for t in $(jq -r '.data.members[].taskId' <<<"$p"); do
        db "UPDATE tasks SET status='done', result='{\"verdict\":\"pass\"}' WHERE id=$t;"
      done
      ( cmd_loop_status --handle="$lp" ) 2>/dev/null | jq -r '.data.status + "/" + (.data.result.verdict // "-")' )
[[ "$r9" == "done/pass" ]] && ok_t "no params_json column: panel still spawns and finalizes on defaults" || bad_t "F9" "got '$r9'"

# --- F10: --wait spawn output unchanged for a clean done; a cancelled child is escalated
( cmd_loop_spawn --agent=main --prompt="UNIQ_wdone" --wait=20 >"$TMP"/wdone.out 2>&1 ) &
bg=$!
for _ in $(seq 1 100); do wt=$(db "SELECT id FROM tasks WHERE body LIKE '%UNIQ_wdone%' LIMIT 1;"); [[ -n "$wt" ]] && break; sleep 0.1; done
db "UPDATE tasks SET status='done', result='clean' WHERE id=$wt;"
wait $bg
[[ "$(jq -c '.data|keys' "$TMP"/wdone.out)" == '["ceiling","haltReason","handle","loopId","result","role","status","taskId","taskIdent","tokensSpent"]' \
   && "$(jq -r '.data.status+"/"+.data.haltReason+"/"+.data.result' "$TMP"/wdone.out)" == "done/done/clean" ]] \
  && ok_t "--wait spawn done: same keys and values as before" || bad_t "F10a" "$(cat "$TMP"/wdone.out)"
( cmd_loop_spawn --agent=main --prompt="UNIQ_wcanc" --wait=20 >"$TMP"/wcanc.out 2>&1 ) &
bg=$!
for _ in $(seq 1 100); do wt=$(db "SELECT id FROM tasks WHERE body LIKE '%UNIQ_wcanc%' LIMIT 1;"); [[ -n "$wt" ]] && break; sleep 0.1; done
db "UPDATE tasks SET status='cancelled' WHERE id=$wt;"
wait $bg
[[ "$(jq -r '.data.status+"/"+.data.haltReason' "$TMP"/wcanc.out)" == "escalated/cancelled" ]] \
  && ok_t "--wait spawn cancelled child → escalated (haltReason cancelled)" || bad_t "F10b" "$(cat "$TMP"/wcanc.out)"

# --- F11: other topologies and childless rows are never touched
now=$(date +%s)
db "INSERT INTO loop_runs (loop_id, topology, status, child_task_ids, started_at, updated_at)
    VALUES ('L-map','map','running','[$T1]',$now,$now), ('L-none','spawn','running',NULL,$now,$now);"
_loop_finalize L-map; _loop_finalize L-none
[[ "$(row_status L-map)" == "running" && "$(row_status L-none)" == "running" ]] \
  && ok_t "map loop and childless spawn row left running" || bad_t "F11" "map=$(row_status L-map) none=$(row_status L-none)"

# --- F12: the heartbeat sweep settles finished loops without anyone reading them
out=$(spawn_nowait "UNIQ_f12"); L12=$(jq -r '.data.loopId' <<<"$out"); T12=$(jq -r '.data.taskId' <<<"$out")
out=$(spawn_nowait "UNIQ_f12open"); L12o=$(jq -r '.data.loopId' <<<"$out")
db "UPDATE tasks SET status='done', result='swept' WHERE id=$T12;"
eval "$(sed -n '/^_hb_loop_finalize_sweep() {/,/^}/p' "$SRC/cmd_heartbeat.sh")"
_hb_log() { :; }
if declare -F _hb_loop_finalize_sweep >/dev/null; then
  _hb_loop_finalize_sweep
  [[ "$(row_status "$L12")" == "done" && "$(row_status "$L12o")" == "running" ]] \
    && ok_t "heartbeat sweep: finished loop → done, open loop left running" \
    || bad_t "F12" "done-row=$(row_status "$L12") open-row=$(row_status "$L12o")"
else
  bad_t "F12" "_hb_loop_finalize_sweep not found in src/cmd_heartbeat.sh"
fi
grep -q '_hb_loop_finalize_sweep ||' "$SRC/cmd_heartbeat.sh" \
  && ok_t "heartbeat tick calls the finalize sweep" || bad_t "F12b" "no call site in cmd_heartbeat_tick"

echo "-----"; echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
