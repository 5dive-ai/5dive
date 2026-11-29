#!/usr/bin/env bash
# DIVE-9543 — the heartbeat never cuts off a task that is still making
# progress. Only a task that has gone quiet is reaped, and an 8h backstop
# catches a runaway.
#
# Before: rule (c) of _hb_reclaim requeued any row in_progress past the budget
# (3x every, floor 45m) whenever rule (b) could not call the seat idle, i.e.
# while the seat may still have been working. 91 November reaps, 90 at 45m.
#
# After: past the stall window a row is reaped only when the seat has written
# NO session output (its transcript files, the supervisor's per-runtime roots)
# for that window. A row still producing output runs to the backstop: 8h, or
# the seat's --max-task when set. A seat whose output cannot be read keeps the
# old age rule.
#
# Arms:
#   H1-H2  helpers: backstop default/override/clamp; quiet-minutes probe reads
#          the newest transcript (subagent files included) and says "could not
#          tell" (rc 1) when there is nothing to read;
#   R1-R9  _hb_reclaim on real transcript files (see each arm);
#   T1-T2  the REAL tick: a working row survives, a silent one is requeued;
#   X1     the new reasons still classify as rule (c) for the reflex ledger
#          and still forbid a carryover resume.
# Mutation: tests/mutants/DIVE-9543.sh — each mutant must turn this harness red.
#
# Same isolation contract as tests/heartbeat_max_task_time_unit.sh: source
# src/ directly, throwaway tasks.db, registry and seat homes; no tmux/network/root.
# Run: bash tests/heartbeat_reap_stalled_only_unit.sh
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src

TMP="$(mktemp -d /tmp/hb-reap-stalled.XXXXXX)"
STATE_DIR="$TMP"

for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh cmd_task.sh cmd_org.sh cmd_project.sh \
         cmd_heartbeat.sh cmd_supervisor.sh lib/reflex.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
source "$SRC/lib/pace.sh"
_pace_open_meter(){ printf '{"agents":[{"account":"acct-dev","sevenDayPct":0,"sevenDayResetsAt":99999999999}]}'; }
_PACE_USAGE_CMD=_pace_open_meter
_merge_landed_probe(){ printf 'OPEN\x1fOPEN\n'; }
if [[ -n "${MUTANT:-}" ]]; then
  # shellcheck source=/dev/null
  source tests/mutants/DIVE-9543.sh
  "mutant_${MUTANT}"
fi

STATE_DIR="$TMP"
TASKS_DIR="$STATE_DIR/tasks"
TASKS_DB="$TASKS_DIR/tasks.db"
REGISTRY="$TMP/registry.json"
HB_LOG="$TMP/heartbeat.log"
JSON_MODE=1
_HB_SEAT_HOME_ROOT="$TMP/home"
SEAT="$_HB_SEAT_HOME_ROOT/agent-dev"
mkdir -p "$TASKS_DIR"
set +e

tasks_db_init

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

require_root()          { :; }
require_agent()         { :; }
agent_type()            { echo claude; }
registry_read()         { cat "$REGISTRY"; }
registry_write()        { cat > "$REGISTRY"; }
with_registry_lock()    { local fn="$1"; shift; "$fn" "$@"; }
_hb_log()               { printf '%s\n' "$1" >> "$HB_LOG"; }
_hb_send_line()         { return 0; }
_hb_agent_idle()        { return 1; }          # never a confident idle -> rule (b) never fires
_hb_claude_started()    { echo ""; }           # no proc time -> rule (a) never fires
_hb_quota_parked()      { return 1; }
_hb_pane_fingerprint()  { echo "fp"; }
_hb_mark_active_defer() { echo 0; }
_hb_clear_active_defer(){ :; }
_hb_wake_budget_ok()    { return 0; }
_hb_wake_budget_inc()   { :; }
_hb_usage_limit_frozen(){ return 1; }
agent_tier()            { echo admin; }
tier_unmeasured()       { return 1; }
cmd_send()              { :; }
cmd_task_escalate()     { :; }
_run_close_for_task()   { :; }
_HB_SLEPT=0; _HB_SLEEP_ARMED=0
for _sweep in _hb_materialize_recurring _hb_gate_renag_sweep _hb_gate_ttl_sweep \
              _hb_autosleep_sweep _hb_capability_reverify_sweep _hb_blocked_sweep \
              _hb_gate_shipped_sweep _hb_council_rot_sweep _hb_stall_sweep \
              _hb_loop_ceiling_sweep _hb_budget_sweep _hb_poller_liveness_sweep \
              _hb_objective_reconcile; do
  eval "${_sweep}() { :; }"
done
_hb_wake() { return 1; }
# Record every reclaim reason, then run the real reclaim.
WHY_LOG="$TMP/why.log"
eval "$(declare -f _hb_reclaim_to_todo | sed '1s/^_hb_reclaim_to_todo/_orig_hb_reclaim_to_todo/')"
_hb_reclaim_to_todo() { printf '%s\n' "$3" >> "$WHY_LOG"; _orig_hb_reclaim_to_todo "$@"; }

seed_reg() { # seed_reg <everyMin> [<maxTaskMin>]
  if [[ -n "${2:-}" ]]; then
    jq -n --argjson e "$1" --argjson m "$2" \
      '{agents:{dev:{type:"claude",authProfile:"acct-dev",heartbeat:{enabled:true,everyMin:$e,fresh:false,lastRunAt:0,maxTaskMin:$m}}}}' > "$REGISTRY"
  else
    jq -n --argjson e "$1" \
      '{agents:{dev:{type:"claude",authProfile:"acct-dev",heartbeat:{enabled:true,everyMin:$e,fresh:false,lastRunAt:0}}}}' > "$REGISTRY"
  fi
}
mk_running() { # mk_running <age-minutes> -> id of an in_progress row on dev
  db "DELETE FROM tasks;"
  db "INSERT INTO tasks (title, body, priority, assignee, created_by, kind, status, started_at)
      VALUES ('long task', '', 'high', 'dev', 'dev', 'standard', 'in_progress', datetime('now','-$1 minutes'));
      SELECT last_insert_rowid();"
}
# out <minutes-ago> [<relpath>]: the seat last wrote session output N minutes ago.
out() {
  rm -rf "$SEAT"
  local f="$SEAT/.claude/projects/-home-claude-projects/${2:-s1.jsonl}"
  mkdir -p "$(dirname "$f")"; echo '{}' > "$f"
  touch -d "-$1 minutes" "$f"
}
no_home() { rm -rf "$SEAT"; }
status_of() { db "SELECT status FROM tasks WHERE id=$1;"; }
last_why()  { tail -1 "$WHY_LOG" 2>/dev/null; }
reclaim()   { : > "$WHY_LOG"; read -r RC_ _ < <(_hb_reclaim dev "$@"); }
bs_of()     { local b; _hb_task_backstop_into b "$@"; printf '%s' "$b"; }

# --- H: helpers -----------------------------------------------------------------
[[ "$(bs_of "")" == 480 && "$(bs_of 240)" == 240 && "$(bs_of 99999)" == "$_HB_MAX_TASK_MIN_CEIL" && "$(bs_of abc)" == 480 ]] \
  && ok_t "H1 backstop: 480 unset/junk, the seat's --max-task when set, clamped to the ceiling" \
  || bad_t "H1 backstop helper" "unset=$(bs_of "") 240=$(bs_of 240) huge=$(bs_of 99999) junk=$(bs_of abc)"
out 7; Q1=""; _hb_session_quiet_min_into Q1 dev; R1=$?
out 90 s1.jsonl; f2="$SEAT/.claude/projects/-home-claude-projects/s1/subagents/agent-a.jsonl"
mkdir -p "$(dirname "$f2")"; echo '{}' > "$f2"; touch -d "-3 minutes" "$f2"
Q2=""; _hb_session_quiet_min_into Q2 dev; R2=$?
no_home; Q3=""; _hb_session_quiet_min_into Q3 dev; R3=$?
(( R1 == 0 && R2 == 0 && R3 == 1 )) && [[ "$Q1" == 7 && "$Q2" == 3 && -z "$Q3" ]] \
  && ok_t "H2 quiet probe: 7m from the newest transcript, 3m when only a subagent file is fresh, rc 1 with no transcript" \
  || bad_t "H2 quiet probe" "q1=$Q1/$R1 q2=$Q2/$R2 q3=$Q3/$R3"

# --- R: _hb_reclaim ------------------------------------------------------------
seed_reg 15
# R1: working past the old cap -> kept, and the log says why.
T=$(mk_running 100); out 2; : > "$HB_LOG"; reclaim 15
[[ "$(status_of "$T")" == in_progress && "${RC_:-1}" == 0 ]] && grep -q "still producing output (last 2m ago)" "$HB_LOG" \
  && ok_t "R1 a 100-minute task still writing output (2m ago) on a 15m seat is NOT cut off; the log names why" \
  || bad_t "R1 working task reaped" "status=$(status_of "$T") reclaimed=${RC_:-?} log=$(cat "$HB_LOG")"
# R2: silent past the window -> reaped as stalled.
T=$(mk_running 100); out 60; reclaim 15
[[ "$(status_of "$T")" == todo && "${RC_:-0}" == 1 && "$(last_why)" == "stalled 60m "* ]] \
  && ok_t "R2 the same task with no output for 60m IS requeued, reason 'stalled 60m …'" \
  || bad_t "R2 silent task not reaped as stalled" "status=$(status_of "$T") reclaimed=${RC_:-?} why=$(last_why)"
# R3: quiet but inside the window -> kept (44m quiet < 45m window).
T=$(mk_running 100); out 44; reclaim 15
[[ "$(status_of "$T")" == in_progress ]] \
  && ok_t "R3 44m of silence is inside the 45m stall window: kept" \
  || bad_t "R3 reaped inside the stall window" "status=$(status_of "$T") why=$(last_why)"
# R4: producing output past 8h -> backstop.
T=$(mk_running 500); out 1; reclaim 15
[[ "$(status_of "$T")" == todo && "$(last_why)" == "hit the 8h backstop"* ]] \
  && ok_t "R4 a task still writing output at 500m hits the 8h backstop and is requeued" \
  || bad_t "R4 backstop did not fire" "status=$(status_of "$T") why=$(last_why)"
# R5: --max-task is the backstop when set.
T=$(mk_running 250); out 1; reclaim 15 240
S1=$(status_of "$T"); W1=$(last_why)
T=$(mk_running 200); out 1; reclaim 15 240
S2=$(status_of "$T")
[[ "$S1" == todo && "$W1" == "hit the 4h backstop"* && "$S2" == in_progress ]] \
  && ok_t "R5 --max-task=240 is the backstop: working at 250m requeued ('hit the 4h backstop'), at 200m kept" \
  || bad_t "R5 max-task not the backstop" "250:$S1 ($W1) 200:$S2"
# R6: with --max-task set a silent task is still reaped at the stall window.
T=$(mk_running 100); out 60; reclaim 15 240
[[ "$(status_of "$T")" == todo && "$(last_why)" == "stalled 60m "* ]] \
  && ok_t "R6 --max-task=240 does not shelter a stalled task: 60m silent at 100m is requeued" \
  || bad_t "R6 stalled task sheltered by max-task" "status=$(status_of "$T") why=$(last_why)"
# R7: output unreadable -> the old age rule, exactly.
T=$(mk_running 100); no_home; reclaim 15
S1=$(status_of "$T"); W1=$(last_why)
T=$(mk_running 100); no_home; reclaim 15 240
S2=$(status_of "$T")
[[ "$S1" == todo && "$W1" == "overran 45m budget"* && "$S2" == in_progress ]] \
  && ok_t "R7 no readable transcript: the old rule holds (reaped at 45m unset, kept under --max-task=240)" \
  || bad_t "R7 unmeasured fallback moved" "unset:$S1 ($W1) max240:$S2"
# R8: a slow-waking seat is never cut sooner than before (backstop >= window).
seed_reg 360
T=$(mk_running 600); out 1; reclaim 360
[[ "$(status_of "$T")" == in_progress ]] \
  && ok_t "R8 a 6h-wake seat (window 1080m) keeps a working 600m task: the default backstop never undercuts the old cap" \
  || bad_t "R8 slow seat cut by backstop" "status=$(status_of "$T") why=$(last_why)"
seed_reg 15
# R9: the reap counter and escalation are unchanged — a 2nd stall blocks + escalates.
T=$(mk_running 100); out 60; reclaim 15
db "UPDATE tasks SET status='in_progress', started_at=datetime('now','-100 minutes') WHERE id=$T;"
reclaim 15
[[ "$(status_of "$T")" == blocked ]] && db "SELECT result FROM tasks WHERE id=$T;" | grep -q "last: stalled 60m" \
  && ok_t "R9 a row that stalls twice is blocked + escalated as before, and the result says it stalled" \
  || bad_t "R9 escalation path moved" "status=$(status_of "$T") result=$(db "SELECT result FROM tasks WHERE id=$T;")"

# --- T: the real tick ------------------------------------------------------------
seed_reg 15
T=$(mk_running 100); out 3
cmd_heartbeat_tick >/dev/null 2>&1
[[ "$(status_of "$T")" == in_progress ]] \
  && ok_t "T1 a real tick leaves a 100-minute task that is still writing output alone" \
  || bad_t "T1 tick reaped a working task" "status=$(status_of "$T")"
T=$(mk_running 100); out 60; seed_reg 15
cmd_heartbeat_tick >/dev/null 2>&1
[[ "$(status_of "$T")" == todo ]] \
  && ok_t "T2 [control] the same tick requeues it once it has been silent for 60m" \
  || bad_t "T2 tick did not reap a stalled task" "status=$(status_of "$T")"

# --- X: downstream readers of the reason -------------------------------------------
C=$(jq -rn "${_REFLEX_JQ_DEFS} [\"stalled 60m (x)\", \"hit the 8h backstop (x)\", \"overran 45m budget\"] | map(rx_reap_class) | join(\",\")")
grep -q '"overran "\*|"stalled "\*|"hit the "\*) return 1' src/cmd_heartbeat.sh; G=$?
[[ "$C" == "budget,budget,budget" && "$G" == 0 ]] \
  && ok_t "X1 'stalled …' and 'hit the … backstop' classify as rule (c) in the reflex ledger and still forbid a carryover resume" \
  || bad_t "X1 reason readers" "classes=$C carryover-grep=$G"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
