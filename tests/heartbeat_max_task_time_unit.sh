#!/usr/bin/env bash
# DIVE-9507 — a seat's max task time is its own setting, apart from the wake
# interval.
#
# Before: rule (c) of _hb_reclaim requeued any row in_progress past
# everyMin * _HB_STALE_MULT (floor _HB_STALE_MIN_MINUTES). A seat that wakes
# every 15m therefore could not run a task longer than 45m, and the only way to
# allow a long task was to slow the whole queue down.
#
# After: `heartbeat set <name> --max-task=<dur>` stores .heartbeat.maxTaskMin,
# bounded to _HB_MAX_TASK_MIN_FLOOR.._HB_MAX_TASK_MIN_CEIL. When set it is the
# budget; when unset the old rule holds exactly.
#
# Arms:
#   B1-B4  the budget helper: unset = 3x/floor, set = the setting, a hand-edited
#          out-of-range value is clamped on read, junk falls back to the default;
#   S1-S6  `heartbeat set`: stores minutes, accepts 2h / 1h30m, refuses
#          below-floor / above-ceiling / junk without writing, `default` clears,
#          and nothing else in the heartbeat object moves;
#   R1-R3  _hb_reclaim: a 100-minute row on a 15m seat survives with
#          maxTaskMin=240, is reaped at 250 minutes, and is reaped at 100
#          minutes when unset (control: the old cap);
#   T1-T2  the REAL tick reads the setting from the registry and passes it on
#          (a 100-minute row on a 15m seat survives a tick with the setting,
#          and is reclaimed by a tick without it);
#   L1     `heartbeat ls --json` reports maxTaskMin and the effective budget.
# Mutation: tests/mutants/DIVE-9507.sh — each mutant must turn this harness red.
#
# Same isolation contract as tests/heartbeat_dispatcher_claim_unit.sh: source
# src/ directly, throwaway tasks.db and registry, no tmux/network/root.
# Run: bash tests/heartbeat_max_task_time_unit.sh
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src

TMP="$(mktemp -d /tmp/hb-max-task-time.XXXXXX)"

for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh cmd_task.sh cmd_org.sh cmd_project.sh cmd_heartbeat.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
source "$SRC/lib/pace.sh"
_pace_open_meter(){ printf '{"agents":[{"account":"acct-dev","sevenDayPct":0,"sevenDayResetsAt":99999999999}]}'; }
_PACE_USAGE_CMD=_pace_open_meter
_merge_landed_probe(){ printf 'OPEN\x1fOPEN\n'; }
_HB_SEAT_HOME_ROOT="$TMP/no-seat-homes"   # DIVE-9543: no transcript -> the age rule these arms grade
# Mutant hook: tests/mutants/DIVE-9507.sh sets MUTANT=<n> and this applies it
# AFTER the real source, so every arm runs against the mutated function.
if [[ -n "${MUTANT:-}" ]]; then
  # shellcheck source=/dev/null
  source tests/mutants/DIVE-9507.sh
  "mutant_${MUTANT}"
fi

STATE_DIR="$TMP"
TASKS_DIR="$STATE_DIR/tasks"
TASKS_DB="$TASKS_DIR/tasks.db"
REGISTRY="$TMP/registry.json"
HB_LOG="$TMP/heartbeat.log"
JSON_MODE=1
mkdir -p "$TASKS_DIR"
set +e

tasks_db_init

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

require_root()          { :; }
require_agent()         { :; }
registry_read()         { cat "$REGISTRY"; }
registry_write()        { cat > "$REGISTRY"; }
with_registry_lock()    { local fn="$1"; shift; "$fn" "$@"; }
_hb_log()               { printf '%s\n' "$1" >> "$HB_LOG"; }
_hb_send_line()         { return 0; }
_hb_agent_idle()        { return 1; }          # never a confident idle -> rule (b) never fires
_hb_claude_started()    { echo ""; }           # no proc time -> rule (a) never fires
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
_run_close_for_task()   { :; }   # run ledger lives in a lazily loaded module; not under test here
_HB_SLEPT=0; _HB_SLEEP_ARMED=0
for _sweep in _hb_materialize_recurring _hb_gate_renag_sweep _hb_gate_ttl_sweep \
              _hb_autosleep_sweep _hb_capability_reverify_sweep _hb_blocked_sweep \
              _hb_gate_shipped_sweep _hb_council_rot_sweep _hb_stall_sweep \
              _hb_loop_ceiling_sweep _hb_budget_sweep _hb_poller_liveness_sweep \
              _hb_objective_reconcile; do
  eval "${_sweep}() { :; }"
done
# The wake fails, so a reclaimed row stays in todo where the arm can see it.
_hb_wake() { return 1; }

seed_reg() { # seed_reg <everyMin> [<maxTaskMin>]
  if [[ -n "${2:-}" ]]; then
    jq -n --argjson e "$1" --argjson m "$2" \
      '{agents:{dev:{authProfile:"acct-dev",heartbeat:{enabled:true,everyMin:$e,fresh:false,lastRunAt:0,maxTaskMin:$m}}}}' > "$REGISTRY"
  else
    jq -n --argjson e "$1" \
      '{agents:{dev:{authProfile:"acct-dev",heartbeat:{enabled:true,everyMin:$e,fresh:false,lastRunAt:0}}}}' > "$REGISTRY"
  fi
}
mk_running() { # mk_running <age-minutes> -> id of an in_progress row on dev
  db "DELETE FROM tasks;"
  db "INSERT INTO tasks (title, body, priority, assignee, created_by, kind, status, started_at)
      VALUES ('long task', '', 'high', 'dev', 'dev', 'standard', 'in_progress', datetime('now','-$1 minutes'));
      SELECT last_insert_rowid();"
}
status_of() { db "SELECT status FROM tasks WHERE id=$1;"; }
budget_of() { local b; _hb_task_budget_into b "$@"; printf '%s' "$b"; }
hb_json()   { jq -c '.agents.dev.heartbeat' "$REGISTRY"; }

# --- B: the budget helper -----------------------------------------------------
[[ "$(budget_of 15 "")" == 45 && "$(budget_of 30 "")" == 90 && "$(budget_of 5 "")" == 45 ]] \
  && ok_t "B1 unset: budget = 3x every, floor 45 (15->45, 30->90, 5->45) — unchanged from before" \
  || bad_t "B1 unset budget moved" "15->$(budget_of 15 "") 30->$(budget_of 30 "") 5->$(budget_of 5 "")"
[[ "$(budget_of 15 240)" == 240 && "$(budget_of 360 60)" == 60 ]] \
  && ok_t "B2 set: budget = the setting, both above and below 3x every (240 on 15m, 60 on 6h)" \
  || bad_t "B2 setting ignored" "15/240->$(budget_of 15 240) 360/60->$(budget_of 360 60)"
[[ "$(budget_of 15 5)" == "$_HB_MAX_TASK_MIN_FLOOR" && "$(budget_of 15 99999)" == "$_HB_MAX_TASK_MIN_CEIL" ]] \
  && ok_t "B3 a hand-edited out-of-range value is clamped on read (5->${_HB_MAX_TASK_MIN_FLOOR}, 99999->${_HB_MAX_TASK_MIN_CEIL}): the backstop holds" \
  || bad_t "B3 out-of-range not clamped" "5->$(budget_of 15 5) 99999->$(budget_of 15 99999)"
[[ "$(budget_of 15 abc)" == 45 && "$(budget_of 15 0)" == 45 && "$(budget_of 15 null)" == 45 ]] \
  && ok_t "B4 junk / 0 / null fall back to the default rule" \
  || bad_t "B4 junk not defaulted" "abc->$(budget_of 15 abc) 0->$(budget_of 15 0) null->$(budget_of 15 null)"

# --- S: heartbeat set ----------------------------------------------------------
seed_reg 15
OUT=$( ( cmd_heartbeat_set dev --max-task=240 ) 2>&1 ); RC=$?
(( RC == 0 )) && [[ "$(hb_json)" == '{"enabled":true,"everyMin":15,"fresh":false,"lastRunAt":0,"maxTaskMin":240}' ]] \
  && ok_t "S1 --max-task=240 stores maxTaskMin=240 and leaves enabled/everyMin/fresh/lastRunAt alone" \
  || bad_t "S1 set did not store cleanly" "rc=$RC out=$OUT hb=$(hb_json)"
( cmd_heartbeat_set dev --max-task=2h ) >/dev/null 2>&1; A=$(jq '.agents.dev.heartbeat.maxTaskMin' "$REGISTRY")
( cmd_heartbeat_set dev --max-task=1h30m ) >/dev/null 2>&1; B=$(jq '.agents.dev.heartbeat.maxTaskMin' "$REGISTRY")
[[ "$A" == 120 && "$B" == 90 ]] && ok_t "S2 accepts 2h (120) and 1h30m (90)" \
  || bad_t "S2 duration forms" "2h->$A 1h30m->$B"
REFUSED=1; WHY=""
for bad in 14 1441 25h abc 0 -5; do
  seed_reg 15 300
  ( cmd_heartbeat_set dev --max-task="$bad" ) >/dev/null 2>&1 && { REFUSED=0; WHY+=" $bad:rc0"; }
  [[ "$(jq '.agents.dev.heartbeat.maxTaskMin' "$REGISTRY")" == 300 ]] || { REFUSED=0; WHY+=" $bad:wrote"; }
done
(( REFUSED )) && ok_t "S3 out-of-range / junk values (14, 1441, 25h, abc, 0, -5) are refused and write nothing" \
  || bad_t "S3 a bad value got through" "$WHY"
seed_reg 15
( cmd_heartbeat_set dev --max-task=15 ) >/dev/null 2>&1; A=$(jq '.agents.dev.heartbeat.maxTaskMin' "$REGISTRY")
( cmd_heartbeat_set dev --max-task=24h ) >/dev/null 2>&1; B=$(jq '.agents.dev.heartbeat.maxTaskMin' "$REGISTRY")
[[ "$A" == 15 && "$B" == 1440 ]] && ok_t "S4 both ends of the range are accepted (15m, 24h)" \
  || bad_t "S4 range ends" "15->$A 24h->$B"
seed_reg 15 300
OUT=$( ( cmd_heartbeat_set dev --max-task=default ) 2>&1 ); RC=$?
(( RC == 0 )) && [[ "$(hb_json)" == '{"enabled":true,"everyMin":15,"fresh":false,"lastRunAt":0}' ]] \
  && [[ "$(jq -r '.data.taskBudgetMin' <<<"$OUT")" == 45 ]] \
  && ok_t "S5 --max-task=default removes the key and reports the 45m default budget" \
  || bad_t "S5 default did not clear" "rc=$RC out=$OUT hb=$(hb_json)"
( cmd_heartbeat_set dev ) >/dev/null 2>&1; R1=$?
( cmd_heartbeat_set --max-task=60 ) >/dev/null 2>&1; R2=$?
( cmd_heartbeat_set dev --every=60 ) >/dev/null 2>&1; R3=$?
(( R1 != 0 && R2 != 0 && R3 != 0 )) && ok_t "S6 missing flag / missing name / unknown flag are usage errors" \
  || bad_t "S6 usage errors" "noflag=$R1 noname=$R2 unknown=$R3"

# --- R: _hb_reclaim ------------------------------------------------------------
T=$(mk_running 100)
read -r RC_ _ < <(_hb_reclaim dev 15 240)
[[ "$(status_of "$T")" == in_progress && "${RC_:-1}" == 0 ]] \
  && ok_t "R1 a 100-minute task on a 15m seat with maxTaskMin=240 is NOT cut off" \
  || bad_t "R1 long task reaped despite the setting" "status=$(status_of "$T") reclaimed=${RC_:-?}"
T=$(mk_running 250)
read -r RC_ _ < <(_hb_reclaim dev 15 240)
[[ "$(status_of "$T")" == todo && "${RC_:-0}" == 1 ]] \
  && ok_t "R2 the same seat past 240 minutes IS requeued: the backstop still fires" \
  || bad_t "R2 overrun not reaped" "status=$(status_of "$T") reclaimed=${RC_:-?}"
T=$(mk_running 100)
read -r RC_ _ < <(_hb_reclaim dev 15)
[[ "$(status_of "$T")" == todo && "${RC_:-0}" == 1 ]] \
  && ok_t "R3 [control] unset: the 100-minute task on a 15m seat is reaped at the old 45m cap" \
  || bad_t "R3 default cap moved" "status=$(status_of "$T") reclaimed=${RC_:-?}"

# --- T: the real tick reads the registry --------------------------------------
T=$(mk_running 100); seed_reg 15 240
cmd_heartbeat_tick >/dev/null 2>&1
[[ "$(status_of "$T")" == in_progress ]] \
  && ok_t "T1 the tick passes the registry's maxTaskMin on: the 100-minute task survives a real tick" \
  || bad_t "T1 the tick ignored the setting" "status=$(status_of "$T")"
T=$(mk_running 100); seed_reg 15
cmd_heartbeat_tick >/dev/null 2>&1
[[ "$(status_of "$T")" == todo ]] \
  && ok_t "T2 [control] without the setting the same tick reclaims it" \
  || bad_t "T2 control tick did not reclaim" "status=$(status_of "$T")"

# --- L: heartbeat ls ------------------------------------------------------------
db "DELETE FROM tasks;"
jq -n '{agents:{dev:{heartbeat:{enabled:true,everyMin:15,fresh:false,lastRunAt:0,maxTaskMin:240}},
               ops:{heartbeat:{enabled:true,everyMin:30,fresh:false,lastRunAt:0}}}}' > "$REGISTRY"
LS=$(cmd_heartbeat_ls 2>/dev/null)
D=$(jq -c '.data.agents[] | select(.name=="dev") | [.maxTaskMin,.taskBudgetMin]' <<<"$LS")
O=$(jq -c '.data.agents[] | select(.name=="ops") | [.maxTaskMin,.taskBudgetMin]' <<<"$LS")
[[ "$D" == "[240,240]" && "$O" == "[null,90]" ]] \
  && ok_t "L1 ls --json: set seat [240,240], unset seat [null,90]" \
  || bad_t "L1 ls fields" "dev=$D ops=$O"

# L2: the table keeps every pre-existing column at its awk position (FRESH is
# $4, read that way by team_import_heartbeat_fresh_unit.sh) and MAX-TASK is the
# last column, one token per cell. A mutant that puts it back mid-row or makes
# it two words ("90m (auto)") fails here.
TBL=$(JSON_MODE=0 cmd_heartbeat_ls 2>/dev/null)
HDR=$(awk 'NR==1{print $4" "$NF}' <<<"$TBL")
DR=$(awk '$1=="dev"{print $4" "$NF}' <<<"$TBL")
OR=$(awk '$1=="ops"{print $4" "$NF}' <<<"$TBL")
[[ "$HDR" == "FRESH MAX-TASK" && "$DR" == "no 240m" && "$OR" == "no 480m(auto)" ]] \
  && ok_t "L2 ls table: FRESH stays \$4, MAX-TASK is the last one-token column (240m / 480m(auto): the backstop, DIVE-9543)" \
  || bad_t "L2 ls table columns moved" "hdr=$HDR dev=$DR ops=$OR tbl=$TBL"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
