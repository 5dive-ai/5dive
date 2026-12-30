#!/usr/bin/env bash
# DIVE-12113: a task from a webhook made with --start-now starts at once, or
# right after the turn a busy agent is in, and never on top of it.
#
# The real tick, waiter, picker and claim, on a throwaway store and registry.
# Stubbed: what an agent's screen says (_hb_agent_idle) and typing into it
# (_hb_wake records the row it was handed). `trigger receive`, which stamps the
# row and starts the waiter, is graded in trigger_start_now_unit.sh.
#
# Run: bash tests/heartbeat_start_now_unit.sh   (no root, no network).
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1
SRC=src
TMP="$(mktemp -d ${TMPDIR:-/tmp}/hb-start-now.XXXXXX)"

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh cmd_task.sh cmd_org.sh cmd_project.sh cmd_heartbeat.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
source "$SRC/lib/pace.sh"
_pace_open_meter(){ printf '{"agents":[{"account":"acct-ops","sevenDayPct":0,"sevenDayResetsAt":99999999999}]}'; }
_PACE_USAGE_CMD=_pace_open_meter
_merge_landed_probe(){ printf 'OPEN\x1fOPEN\n'; }

STATE_DIR="$TMP"; TASKS_DIR="$STATE_DIR/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"
REGISTRY="$TMP/registry.json"; HB_LOG="$TMP/heartbeat.log"; AUDIT_LOG="$TMP/audit.log"
JSON_MODE=1
mkdir -p "$TASKS_DIR"
set +e
tasks_db_init

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

require_root()          { :; }
registry_read()         { cat "$REGISTRY"; }
registry_write()        { cat > "$REGISTRY"; }
with_registry_lock()    { local fn="$1"; shift; "$fn" "$@"; }
_hb_log()               { printf '%s\n' "$1" >> "$HB_LOG"; }
_hb_send_line()         { return 0; }
_hb_agent_idle()        { return 0; }
_hb_claude_started()    { echo ""; }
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
_HB_SLEPT=0; _HB_SLEEP_ARMED=0
for _sweep in _hb_materialize_recurring _hb_gate_renag_sweep _hb_gate_ttl_sweep \
              _hb_autosleep_sweep _hb_capability_reverify_sweep _hb_blocked_sweep \
              _hb_gate_shipped_sweep _hb_council_rot_sweep _hb_stall_sweep \
              _hb_loop_ceiling_sweep _hb_budget_sweep _hb_poller_liveness_sweep \
              _hb_objective_reconcile _hb_merge_tick_sweep _hb_forge_merge_sweep; do
  eval "${_sweep}() { :; }"
done


_HB_START_NOW_POLL_SEC=0.1
codex_signin_dead() { return 1; }
seat_turn_trouble() { return 1; }
IDLE_RC=0
_hb_agent_idle() { return "$IDLE_RC"; }
WOKE=""; WAKE_RC=0
_hb_wake() { WOKE+="${WOKE:+,}$3"; printf '%s\n' "$3" >> "$TMP/woke"; return "$WAKE_RC"; }
is() { if [[ "$2" == "$3" ]]; then ok_t "$1"; else bad_t "$1" "want=[$2] got=[$3] log=[$(tail -4 "$HB_LOG" 2>/dev/null | tr '\n' ' ' | cut -c1-400)]"; fi; }

NOW=$(date +%s); LAST=$((NOW - 60))     # woken a minute ago, 29 minutes from due
seed_reg() { # [enabled]
  jq -n --argjson t "$LAST" --argjson on "${1:-true}" '
    {agents:{jane:{authProfile:"acct",heartbeat:{enabled:$on,everyMin:30,fresh:false,lastRunAt:$t}},
             bob:{authProfile:"acct",heartbeat:{enabled:true,everyMin:30,fresh:false,lastRunAt:$t}}}}' > "$REGISTRY"
}
row() { # <ident> <priority> <created_by> [stamp epoch]
  db "INSERT INTO tasks (ident,title,body,priority,assignee,created_by,kind,status,created_at)
      VALUES ('$1','$1','','$2','jane','$3','standard','todo',datetime('now','-1 hour'));"
  local id; id=$(db "SELECT id FROM tasks WHERE ident='$1';")
  [[ -z "${4:-}" ]] || db "INSERT INTO task_prefs (key,value) VALUES ('start_now_$id','$4');"
  printf '%s' "$id"
}
fresh() { db "DELETE FROM tasks; DELETE FROM task_prefs;"; seed_reg; WOKE=""; WAKE_RC=0; IDLE_RC=0; : > "$HB_LOG"; : > "$TMP/woke"; }
st() { db "SELECT status FROM tasks WHERE id=$1;"; }
stamp() { db "SELECT COUNT(*) FROM task_prefs WHERE key='start_now_$1';"; }
held() { db "SELECT COUNT(*) FROM task_prefs WHERE key GLOB 'dispatching_*';"; }

# --- idle: started now, ahead of an urgent row ------------------------------------
fresh; U=$(row T-1 urgent main); W=$(row T-2 medium trigger "$NOW")
cmd_heartbeat_start_now jane
is 'I1 an idle agent is started on the webhook task, before its urgent row' "$W" "$WOKE"
is 'I2 the row is claimed' in_progress "$(st "$W")"
is 'I3 the mark is spent' 0 "$(stamp "$W")"
is 'I4 the dispatch hold is let go' 0 "$(held)"
is 'I5 the ordinary schedule is not moved' "$LAST" "$(jq -r '.agents.jane.heartbeat.lastRunAt' "$REGISTRY")"
is 'I6 the urgent row waits its normal turn' todo "$(st "$U")"

# --- busy: never interrupted, next when free --------------------------------------
fresh; C=$(row T-1 high main); db "UPDATE tasks SET status='in_progress',started_at=datetime('now') WHERE id=$C;"
row T-2 urgent main >/dev/null; A=$(row T-3 medium trigger "$NOW"); B=$(row T-4 medium trigger "$NOW")
( cmd_heartbeat_start_now jane ) & w=$!
sleep 0.6
is 'B1 a busy agent is not touched' '' "$(cat "$TMP/woke")"
# More calls while it works: each starts a waiter, each ends without a wake.
( cmd_heartbeat_start_now jane ) & w2=$!
db "UPDATE tasks SET status='done' WHERE id=$C;"
for _ in $(seq 60); do [[ -s "$TMP/woke" ]] && break; sleep 0.1; done
is 'B2 when its turn ends the first webhook task starts, before the urgent row' "$A" "$(paste -sd, "$TMP/woke")"
sleep 0.5
is 'B3 the second one waits for the first' "$A" "$(paste -sd, "$TMP/woke")"
db "UPDATE tasks SET status='done' WHERE id=$A;"
wait "$w" "$w2"
is 'B4 then the second, each started once' "$A,$B" "$(paste -sd, "$TMP/woke")"

fresh; W=$(row T-1 medium trigger "$NOW"); IDLE_RC=1
( _HB_START_NOW_MAX_SEC=1; cmd_heartbeat_start_now jane )
is 'B5 an agent in the middle of a chat is not touched either' "/todo/1" "$(cat "$TMP/woke")/$(st "$W")/$(stamp "$W")"

# --- left alone -----------------------------------------------------------------
fresh; seed_reg false; W=$(row T-1 medium trigger "$NOW"); cmd_heartbeat_start_now jane
is 'L1 an agent whose queue is paused is not started' "/todo" "$WOKE/$(st "$W")"
fresh; row T-1 medium trigger >/dev/null; cmd_heartbeat_start_now jane
is 'L2 a webhook task without the mark is not started' '' "$WOKE"
fresh; row T-1 medium bob "$NOW" >/dev/null; cmd_heartbeat_start_now jane
is "L3 a mark on another agent's own row does nothing" '' "$WOKE"
fresh; row T-1 medium trigger "$((NOW - 90000))" >/dev/null; cmd_heartbeat_start_now jane
is 'L4 a mark older than a day does nothing' '' "$WOKE"
fresh; W=$(row T-1 medium trigger "$NOW"); WAKE_RC=1; cmd_heartbeat_start_now jane
is 'L5 a failed start is tried once, and the row and its mark stay for the tick' "$W/todo/1/0" "$WOKE/$(st "$W")/$(stamp "$W")/$(held)"

# --- the tick is the fallback -----------------------------------------------------
fresh; U=$(row T-1 urgent main); W=$(row T-2 medium trigger "$NOW")
jq --argjson t "$NOW" '.agents.bob.heartbeat.lastRunAt=$t' "$REGISTRY" > "$TMP/r" && mv "$TMP/r" "$REGISTRY"
cmd_heartbeat_tick >/dev/null 2>&1
is 'T1 the tick starts it before the agent is due, first, although another agent on the account just woke' "$W" "$WOKE"
is 'T2 and spends the mark and the hold' '0/0' "$(stamp "$W")/$(held)"
fresh; row T-1 urgent main >/dev/null; cmd_heartbeat_tick >/dev/null 2>&1
is 'T3 control: without the mark the same agent is not due' '' "$WOKE"
fresh; W=$(row T-1 medium trigger "$NOW"); _hb_dispatch_take jane
cmd_heartbeat_tick >/dev/null 2>&1
is 'T4 while the waiter is starting the agent, the tick keeps off' "/todo" "$WOKE/$(st "$W")"
db "UPDATE task_prefs SET value='$((NOW - 400))' WHERE key='dispatching_jane';"
cmd_heartbeat_tick >/dev/null 2>&1
is 'T5 a hold left by a crash expires' "$W" "$WOKE"
fresh; _hb_dispatch_take jane; r1=$?; _hb_dispatch_take jane; r2=$?; _hb_dispatch_take bob; r3=$?
is 'T6 one hold per agent' '0/1/0' "$r1/$r2/$r3"

echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
