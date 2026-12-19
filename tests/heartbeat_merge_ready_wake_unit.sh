#!/usr/bin/env bash
# DIVE-10982 — a graded merge that turned green wakes its merge owner within one
# tick, ahead of the seat's cadence and ahead of its other rows.
#
# THE ROW THIS REPRODUCES, measured 2026-12-19: DIVE-10940 (lodar/5dive-frontend
# #1773) was CI-graded at 07:06:54Z (graded_by=ci:small, merge_owner=ops, hold
# 'ci-graded: merge once required checks are green at the graded sha',
# status=todo, assignee=ops). Its last check went green at 07:38:55Z. ops was not
# due (30-minute cadence) and, when due, picked three urgent rows first. It sat
# green and clean for 45 minutes until a forced wake.
#
# WHAT THIS GRADES. The real `cmd_heartbeat_tick`, on a throwaway tasks.db and
# registry, with `_hb_wake` stubbed to record WHICH row it was handed. The green
# transition is the devteam plugin's merge-tick stamp (task_prefs
# merge_ready_<id> = the epoch it went ready); it is written here by hand, the
# way the plugin writes it, because the forge read is the plugin's half and its
# own harness grades it (5dive-plugins tests/devteam/merge_tick_ready_stamp_unit.sh).
#
# RED ON THE PRE-FIX TREE: arms W2 and W3 (and P2) fail on origin/main before
# DIVE-10982 — the not-due seat is never woken and the urgent row is picked.
# tests/mutants/DIVE-10982.sh reverts each half and must red this file.
#
# Run: bash tests/heartbeat_merge_ready_wake_unit.sh   (no root, no network).
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1
SRC=src
TMP="$(mktemp -d /tmp/hb-merge-ready.XXXXXX)"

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

WOKE=""
_hb_wake() { WOKE+="${WOKE:+,}$3"; return 0; }

SEAT=ops
PR=https://github.com/lodar/5dive-frontend/pull/1773
NOW=$(date +%s)
LAST=$((NOW - 120))        # ops woke two minutes ago: 28 minutes from due

seed_reg() { # <lastRunAt>
  jq -n --argjson t "$1" --arg s "$SEAT" \
    '{agents:{($s):{authProfile:"acct-ops",heartbeat:{enabled:true,everyMin:30,fresh:true,lastRunAt:$t}}}}' > "$REGISTRY"
}
reset_rows() { db "UPDATE tasks SET status='todo', started_at=NULL;"; }

# THE GRADED ROW, as task deliver's CI-graded write left DIVE-10940 (delivery.sh
# _task_deliver_ci_graded): created hours before the seat's last wake, so the
# created-since early wake can never fire for it.
db "INSERT INTO tasks (ident,title,body,priority,assignee,created_by,kind,status,created_at,
      maker_agent,delivery_ref,delivered_sha,handoff_delivered_at,graded_at,graded_by,
      graded_verdict,graded_verdict_at,merge_owner,merge_hold_reason)
    VALUES ('DIVE-10940','homepage line','','high','$SEAT','marketing','standard','todo',
      datetime('now','-7 hours'),'$SEAT','$PR','19438f17','2026-12-19 07:06:53',
      datetime('now','-40 minutes'),'ci:small','pass',datetime('now','-40 minutes'),'$SEAT',
      'ci-graded: merge once required checks are green at the graded sha');"
G=$(db "SELECT id FROM tasks WHERE ident='DIVE-10940';")
# THE COMPETITOR: an urgent row on the same seat, also filed before the last wake.
db "INSERT INTO tasks (ident,title,body,priority,assignee,created_by,kind,status,created_at)
    VALUES ('DIVE-10952','urgent build','','urgent','$SEAT','main','standard','todo',datetime('now','-7 hours'));"
U=$(db "SELECT id FROM tasks WHERE ident='DIVE-10952';")

[[ "$(db "SELECT COUNT(*) FROM tasks WHERE id=${G} AND (${_TASKS_TFV_SQL});")" == "1" ]] \
  && ok_t "F0 the fixture is graded-and-waiting by the board's own predicate (graded->merge:$SEAT)" \
  || bad_t "F0 fixture must satisfy _TASKS_TFV_SQL" ""

# --- W1: checks still running (no stamp) -> the cadence holds, nobody is woken --
seed_reg "$LAST"; WOKE=""; : > "$HB_LOG"
cmd_heartbeat_tick >/dev/null 2>&1
[[ -z "$WOKE" ]] && grep -q "\[$SEAT\] not due" "$HB_LOG" \
  && ok_t "W1 checks still pending (no green stamp): the seat is not due and is not woken — no wasted session" \
  || bad_t "W1 no stamp must not wake" "woke=[$WOKE] log=[$(tr '\n' ' ' < "$HB_LOG" | cut -c1-300)]"

# --- W2/W3: checks turn green AFTER the grade -> one tick dispatches the merge --
db "INSERT INTO task_prefs (key,value) VALUES ('merge_ready_${G}', '$((NOW - 30))');"
seed_reg "$LAST"; WOKE=""; : > "$HB_LOG"; reset_rows
cmd_heartbeat_tick >/dev/null 2>&1
[[ -n "$WOKE" ]] \
  && ok_t "W2 the green transition wakes the not-due merge owner on the very next tick" \
  || bad_t "W2 THE DEFECT: green stamp newer than the last wake must wake the seat" "log=[$(tr '\n' ' ' < "$HB_LOG" | cut -c1-400)]"
[[ "$WOKE" == "$G" ]] \
  && ok_t "W3 ...and it is handed the graded merge (DIVE-10940), not the urgent row ahead of it in priority" \
  || bad_t "W3 the merge must be picked first" "woke=[$WOKE] merge=$G urgent=$U"
grep -q "graded merge(s) this seat owes turned green" "$HB_LOG" \
  && ok_t "W3a the log names why the seat woke early" || bad_t "W3a early-wake reason logged" "$(tr '\n' ' ' < "$HB_LOG" | cut -c1-300)"

# --- W4: one dispatch per green transition — after its turn, back to plain order -
# The seat took its turn (lastRunAt now past the stamp) and did not merge.
seed_reg "$NOW"; WOKE=""; : > "$HB_LOG"; reset_rows
cmd_heartbeat_tick >/dev/null 2>&1
[[ -z "$WOKE" ]] \
  && ok_t "W4 once the seat has had its turn, the same stamp does not re-wake it every tick" \
  || bad_t "W4 an old stamp must not re-wake" "woke=[$WOKE]"
P=$(_hb_pick_tasks "$SEAT" 1 "$NOW")
[[ "$P" == "$U" ]] \
  && ok_t "W4a ...and on its next due wake plain priority is back (urgent first)" \
  || bad_t "W4a old stamp must not keep the merge at the head" "picked=[$P]"

# --- P: the picker on its own ---------------------------------------------------
[[ "$(_hb_pick_tasks "$SEAT" 1)" == "$U" ]] \
  && ok_t "P1 every caller that passes no last wake keeps the old order (urgent first)" \
  || bad_t "P1 two-arg picker order changed" "picked=[$(_hb_pick_tasks "$SEAT" 1)]"
[[ "$(_hb_pick_tasks "$SEAT" 1 "$LAST")" == "$G" ]] \
  && ok_t "P2 with the last wake passed, a merge that went green since sorts first" \
  || bad_t "P2 ready merge first" "picked=[$(_hb_pick_tasks "$SEAT" 1 "$LAST")]"
[[ "$(_hb_pick_tasks "$SEAT" 1 "not-a-number")" == "$U" ]] \
  && ok_t "P3 a junk last-wake value reads as none (no SQL built from it)" || bad_t "P3 junk since" ""

# --- N: the stamp moves only the seat that owes the merge ------------------------
[[ "$(_hb_merge_ready_count other "$LAST")" == "0" ]] \
  && ok_t "N1 another seat does not count a merge it does not owe" || bad_t "N1 other seat" ""
db "UPDATE tasks SET need_type='decision', need_answered_at=NULL WHERE id=${G};"
[[ "$(_hb_merge_ready_count "$SEAT" "$LAST")" == "0" ]] \
  && ok_t "N2 an open human gate on the row keeps it out (the picker's own rule)" || bad_t "N2 gated row counted" ""
db "UPDATE tasks SET need_type=NULL WHERE id=${G};"
db "UPDATE tasks SET handoff_delivered_at=datetime('now') WHERE id=${G};"
[[ "$(_hb_merge_ready_count "$SEAT" "$LAST")" == "0" ]] \
  && ok_t "N3 a re-delivery after the grade (not graded-and-waiting any more) is not a ready merge" || bad_t "N3 redelivered row counted" ""

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
