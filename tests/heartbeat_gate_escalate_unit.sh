#!/usr/bin/env bash
# OSS-12 isolated unit harness for gate SLA escalation in _hb_gate_ttl_sweep
# (cmd_heartbeat.sh). A T2 gate unanswered past _HB_GATE_ESCALATE_DAYS must, on
# the weekly stale-gate re-ping, ALSO loop in the filing agent's org-chart parent
# (agents_org.reports_to) — walking the chain instead of stalling on one lane.
# Never auto-answers: this only adds a recipient. Runs on a throwaway tasks.db
# (STATE_DIR -> tmp), stubbing the send helpers to capture who got pinged.
# Run: bash tests/heartbeat_gate_escalate_unit.sh  (no root, no network).
set -uo pipefail

# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
# Three-state: if the helper is unreachable (a staged copy that did not carry
# tests/lib/), the log says NO TREE WAS NAMED rather than falling silent, and a
# `set -e` harness is not killed by a failed source.
# NOTE the absence of `2>/dev/null`. The obvious hardening -- redirect the
# source's stderr so bash's "No such file" does not litter the log -- also
# swallows the helper's own stderr line, which IS the payload. That silenced all
# 210 harnesses at once while every other check in this change stayed green.
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT   # DIVE-2692: fires on every exit path (incl. SKIP/precondition-fail early-exits); folds in tempdir cleanup so the two EXIT traps don't clobber each other.
cd "$(dirname "$0")/.."
SRC=src

TMP="$(mktemp -d /tmp/hb-gate-esc.XXXXXX)"

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh cmd_task.sh cmd_org.sh cmd_agent.sh cmd_heartbeat.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done

STATE_DIR="$TMP"
TASKS_DIR="$STATE_DIR/tasks"
TASKS_DB="$TASKS_DIR/tasks.db"
JSON_MODE=1
mkdir -p "$TASKS_DIR"
set +e

tasks_db_init
# tasks_db_init only runs the ALTER migrations on the ELSE branch (store already
# exists); a fresh store gets the base _tasks_schema CREATE TABLE, which omits
# the additive columns (parked_at, wake_at, ...). In production init is called
# every command so the 2nd call migrates; a one-shot harness must migrate itself
# or pass 1 of the sweep (wake-parked) errors on a missing parked_at each tick.
_tasks_db_migrate

# --- stubs: capture escalation recipients instead of sending -----------------
ESC_LOG="$TMP/escalated"; : >"$ESC_LOG"
cmd_send()            { printf '%s\n' "$1" >>"$ESC_LOG"; }   # $1 = target agent
_task_agent_channel() { return 0; }                          # everyone has a channel
_task_send_owner()    { return 0; }                          # owner re-ping = no-op here
AUDIT_LOG_CALLS="$TMP/audit"; : >"$AUDIT_LOG_CALLS"
audit_log()           { printf '%s\n' "$*" >>"$AUDIT_LOG_CALLS"; return 0; }

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

# org chart: worker reports to boss; boss reports to nobody
db "INSERT INTO agents_org (name, reports_to) VALUES ('worker','boss'),('boss',NULL);"

# helper: a stale T2 gate assigned to <agent>, asked <n> days ago, not yet pinged
mk_gate() {  # <assignee> <days_old>
  db "INSERT INTO tasks (title, priority, assignee, created_by, kind, status,
                         need_type, tier, ask, need_asked_at, gate_pinged_at)
      VALUES ('stuck gate', 'medium', $(sqlq "$1"), 'main', 'standard', 'blocked',
              'decision', 2, 'need a human call', datetime('now','-$2 days'), NULL);
      SELECT last_insert_rowid();"
}
reset() { db "DELETE FROM tasks; DELETE FROM task_prefs WHERE key LIKE 'gate_escalated:%';"; : >"$ESC_LOG"; : >"$AUDIT_LOG_CALLS"; }

# --- Case 1: gate older than the SLA → org-parent escalated -------------------
reset
mk_gate worker 6 >/dev/null           # 6d > default 5d escalate threshold
_hb_gate_ttl_sweep
grep -qx 'boss' "$ESC_LOG" \
  && ok_t "6d-old T2 gate escalates to org-parent (boss pinged)" \
  || bad_t "expected boss escalation" "escalated=[$(tr '\n' ',' <"$ESC_LOG")]"

# --- Case 2: gate past 72h re-ping but under escalate SLA → NO escalation -----
reset
mk_gate worker 4 >/dev/null           # 4d: under the 5d escalate mark
_hb_gate_ttl_sweep
grep -qx 'boss' "$ESC_LOG" \
  && bad_t "4d gate must NOT escalate yet" "escalated=[$(tr '\n' ',' <"$ESC_LOG")]" \
  || ok_t "4d-old gate does NOT escalate up-chain"

# --- Case 3: filing agent has no org-parent → no escalation, no error ---------
reset
mk_gate boss 9 >/dev/null             # boss.reports_to is NULL
_hb_gate_ttl_sweep
[[ ! -s "$ESC_LOG" ]] \
  && ok_t "agent with no manager: aged gate does not escalate (graceful)" \
  || bad_t "no-manager gate must not escalate" "escalated=[$(tr '\n' ',' <"$ESC_LOG")]"

# --- Case 4: answered gate never escalates -----------------------------------
reset
gid=$(mk_gate worker 10)
db "UPDATE tasks SET need_answered_at=datetime('now') WHERE id=${gid};"
_hb_gate_ttl_sweep
[[ ! -s "$ESC_LOG" ]] \
  && ok_t "already-answered gate never escalates" \
  || bad_t "answered gate escalated" "escalated=[$(tr '\n' ',' <"$ESC_LOG")]"

# --- Case 5: never auto-answers — escalation leaves need_answered_at NULL -----
reset
gid=$(mk_gate worker 8)
_hb_gate_ttl_sweep
ans=$(db "SELECT COALESCE(need_answered_at,'NULL') FROM tasks WHERE id=${gid};")
[[ "$ans" == "NULL" ]] \
  && ok_t "escalation NEVER auto-answers the T2 gate (need_answered_at still NULL)" \
  || bad_t "T2 gate was auto-answered by escalation" "need_answered_at=$ans"

# --- DIVE-11956: the note has its own weekly stamp, and the human gets nothing --
HUMAN_LOG="$TMP/human"; : >"$HUMAN_LOG"
_task_send_gate_owner() { echo x >>"$HUMAN_LOG"; return 1; }
n_boss() { grep -cx boss "$ESC_LOG"; }
age_stamp() { db "UPDATE task_prefs SET value=datetime('now','$1') WHERE key='gate_escalated:worker';"; }
reset
gid=$(mk_gate worker 6)
db "UPDATE tasks SET gate_pinged_at=datetime('now','-1 hour') WHERE id=${gid};"   # the re-nag's daily receipt
_hb_gate_ttl_sweep; _hb_gate_ttl_sweep
[[ "$(n_boss)" == 1 ]] \
  && ok_t "a daily re-nag receipt does not mute the note, and two ticks send it once" \
  || bad_t "note count over two ticks" "want 1 got $(n_boss)"
age_stamp '-8 days'; _hb_gate_ttl_sweep
[[ "$(n_boss)" == 2 ]] && ok_t "the note goes again after a week" || bad_t "weekly repeat" "want 2 got $(n_boss)"
[[ ! -s "$HUMAN_LOG" ]] \
  && ok_t "this sweep sends the human no reminder (3 ticks, each with a live note path)" \
  || bad_t "the sweep still messages the human" "$(wc -l <"$HUMAN_LOG") sends"
reset; mk_gate worker 6 >/dev/null
FIVEDIVE_GATE_RENAG=0 _hb_gate_ttl_sweep
[[ "$(n_boss)" == 0 && ! -s "$HUMAN_LOG" ]] && ok_t "FIVEDIVE_GATE_RENAG=0 silences it" || bad_t "off switch ignored" "boss=$(n_boss)"
cmd_send() { printf '%s\n' "$1" >>"$ESC_LOG"; return 1; }
_hb_gate_ttl_sweep; _hb_gate_ttl_sweep
[[ "$(n_boss)" == 1 ]] && ok_t "a failed note is not retried on the next tick" || bad_t "failed note retried" "want 1 got $(n_boss)"
db "UPDATE task_prefs SET value=datetime(value,'-25 hours') WHERE key='gate_escalated:worker';"; _hb_gate_ttl_sweep
[[ "$(n_boss)" == 2 ]] && ok_t "a failed note is retried after 24h" || bad_t "failed note 24h retry" "want 2 got $(n_boss)"
cmd_send() { printf '%s\n' "$1" >>"$ESC_LOG"; }

# --- DIVE-1298: tier-1 48h TTL applies the recommendation -------------------
# The core "missed taps auto-resolve" contract (DIVE-891 pass 2 of the sweep):
# a tier-1 gate with a recommendation, unanswered past 48h, is auto-closed with
# provenance auto:ttl / uid 0 and the task is unblocked. Under 48h, or with no
# recommendation, it must NOT auto-apply.
mk_t1_gate() {  # <assignee> <hours_old> <recommend|-> ; echoes id
  local rec="NULL"; [[ "$3" != "-" ]] && rec="$(sqlq "$3")"
  db "INSERT INTO tasks (title, priority, assignee, created_by, kind, status,
                         need_type, tier, ask, recommend, need_asked_at)
      VALUES ('t1 gate', 'medium', $(sqlq "$1"), 'main', 'standard', 'blocked',
              'decision', 1, 'lead call', ${rec}, datetime('now','-$2 hours'));
      SELECT last_insert_rowid();"
}

# Case 6: tier-1 gate + rec, 60h old (>48h) → rec applied, auto:ttl, unblocked
reset
gid=$(mk_t1_gate worker 60 approve)
_hb_gate_ttl_sweep
row=$(db "SELECT COALESCE(need_answer,'x')||'|'||COALESCE(need_answered_by,'x')||'|'||COALESCE(need_answered_uid,'x')||'|'||status FROM tasks WHERE id=${gid};")
[[ "$row" == "approve|auto:ttl|0|todo" ]] \
  && ok_t "T1 gate >48h: rec applied via auto:ttl (uid 0) + task unblocked to todo" \
  || bad_t "T1 48h TTL did not apply the rec as expected" "got=[$row] want=[approve|auto:ttl|0|todo]"

# --- Case 6b (DIVE-2054): "gate ttl-auto" is fenced on STORE IDENTITY --------
# on the prod store the row is written as before; off the prod store it is
# withheld — proves _task_store_audit_log actually gates this call site.
unset _TASK_STORE_AUDIT_FENCED
reset
gid=$(mk_t1_gate worker 60 approve)
FIVEDIVE_PROD_TASKS_DB="$TASKS_DB" _hb_gate_ttl_sweep
grep -q "^gate ttl-auto ok" "$AUDIT_LOG_CALLS" \
  && ok_t "DIVE-2054: on the prod store, gate ttl-auto writes its audit row as before" \
  || bad_t "DIVE-2054: on-store row must still be written" "audit=[$(cat "$AUDIT_LOG_CALLS")]"
unset _TASK_STORE_AUDIT_FENCED
reset
gid=$(mk_t1_gate worker 60 approve)
FIVEDIVE_PROD_TASKS_DB="$TMP/somewhere-else/tasks.db" _hb_gate_ttl_sweep
[[ ! -s "$AUDIT_LOG_CALLS" ]] \
  && ok_t "DIVE-2054: off the prod store, gate ttl-auto writes NO audit row" \
  || bad_t "DIVE-2054: off-store must not audit" "audit=[$(cat "$AUDIT_LOG_CALLS")]"
unset _TASK_STORE_AUDIT_FENCED

# Case 7: tier-1 gate + rec, only 24h old (<48h) → left untouched
reset
gid=$(mk_t1_gate worker 24 approve)
_hb_gate_ttl_sweep
ans=$(db "SELECT COALESCE(need_answered_at,'NULL') FROM tasks WHERE id=${gid};")
[[ "$ans" == "NULL" ]] \
  && ok_t "T1 gate <48h: NOT auto-applied (still open)" \
  || bad_t "T1 gate auto-applied before 48h" "need_answered_at=$ans"

# Case 8: tier-1 gate with NO recommendation, 60h old → falls through, not applied
reset
gid=$(mk_t1_gate worker 60 -)
_hb_gate_ttl_sweep
ans=$(db "SELECT COALESCE(need_answered_at,'NULL') FROM tasks WHERE id=${gid};")
[[ "$ans" == "NULL" ]] \
  && ok_t "T1 gate w/o recommendation: never auto-applied (routes to T2 reminder)" \
  || bad_t "rec-less T1 gate was auto-applied" "need_answered_at=$ans"

# Case 9: pass 1 (wake-parked) — a parked, blocked task whose wake_at has passed
# is unparked and, with no open deps, flipped back to todo. Previously this pass
# errored non-fatally on the missing parked_at column and was never exercised.
reset
gid=$(db "INSERT INTO tasks (title, priority, assignee, created_by, kind, status,
                             parked_at, park_reason, wake_at)
          VALUES ('snoozed', 'medium', 'worker', 'main', 'standard', 'blocked',
                  datetime('now','-2 days'), 'waiting', datetime('now','-1 hours'));
          SELECT last_insert_rowid();")
_hb_gate_ttl_sweep
row=$(db "SELECT COALESCE(parked_at,'NULL')||'|'||COALESCE(wake_at,'NULL')||'|'||status FROM tasks WHERE id=${gid};")
[[ "$row" == "NULL|NULL|todo" ]] \
  && ok_t "wake-parked pass: due parked task unparked + unblocked to todo" \
  || bad_t "wake-parked pass did not fire" "got=[$row] want=[NULL|NULL|todo]"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
