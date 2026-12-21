#!/usr/bin/env bash
# TIER: core
#
# DIVE-11118 — A PARK THAT ENDS ON SCHEDULE IS A FRESH START.
#
# Defect (teal-fox triage DIVE-11116, sig e6d003cd22e1): a row its seat parks with
# `task park --wake` came back out of the park still carrying
#   (a) its pre-park nudge count — _hb_mark_run's prune only runs at the seat's NEXT
#       nudge, and by then the unparked row is 'todo' again, so the count climbed
#       to the _HB_STARVE_AFTER WARN and toward the DIVE-3218 bump/REASSIGN rungs;
#   (b) its creation date as the stranded clock — so the (a6) rail pinged it
#       "[stranded] todo 7d" in the same tick that unparked it (78 of 258 pings).
#
# Arms, each with the negative control the row asks for:
#   U1/U2  the scheduled unpark clears that row's nudge entry (and only that one)
#          and stamps unparked_at; the next nudge counts from 1.
#   U3     an unparked 8-day-old row is NOT stranded in the same tick.
#   U4     NEGATIVE CONTROL: a never-parked todo row idle 8d IS still stranded.
#   U5     NEGATIVE CONTROL: real starvation (never parked) still reaches the WARN count.
#   U6     the unpark clock still expires: unparked 25h ago -> stranded, and the
#          sentence says it came out of a park rather than "never started".
#   U7     manual `task unpark` stamps unparked_at and clears the nudge entry too,
#          and only on a parked row (a never-parked row keeps both).
# Run: bash tests/heartbeat_unpark_fresh_start_unit.sh (no root, no network).
set -uo pipefail
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2

cd "$(dirname "$0")/.."
SRC=src
command -v sqlite3 >/dev/null 2>&1 || { echo "SKIP: sqlite3 not present"; exit 0; }
command -v jq      >/dev/null 2>&1 || { echo "SKIP: jq not present"; exit 0; }
TMP=$(mktemp -d /tmp/unpark-fresh.XXXXXX)

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh cmd_task.sh cmd_org.sh cmd_heartbeat.sh; do
  source "$SRC/$f"
done
set +e
STATE_DIR="$TMP"; TASKS_DIR="$TMP/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"
DIGEST_SPOOL="$TMP/heartbeat-ops-digest.tsv"; : >"$DIGEST_SPOOL"
JSON_MODE=1
mkdir -p "$TASKS_DIR"
tasks_db_init; _tasks_db_migrate

SEND_LOG="$TMP/sent"; : >"$SEND_LOG"
cmd_send() { local to="$1" a msg=""; shift
  for a in "$@"; do [[ "$a" == --message=* ]] && msg="${a#--message=}"; done
  printf '%s\t%s\n' "$to" "$msg" >>"$SEND_LOG"; return 0; }
HB_LOG="$TMP/hb.log"; : >"$HB_LOG"
_hb_log() { printf '%s\n' "$*" >>"$HB_LOG"; }
audit_log() { :; }
# Session probe: never reach real tmux (same posture as heartbeat_stall_sweep_unit.sh).
_hb_agent_idle() { return 0; }

# Registry rail is real; bypass the lock (single process) and redirect the write,
# exactly as heartbeat_nudge_enforce_unit.sh does.
IN_REGISTRY_LOCK=1
REGISTRY="$TMP/registry.json"
registry_write() { cat > "$REGISTRY"; }
echo '{"agents":{"dev":{"heartbeat":{"enabled":true,"everyMin":15}}}}' >"$REGISTRY"

db "INSERT INTO agents_org (name, role, reports_to) VALUES ('ops','DevOps / SRE',NULL);"

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

col()   { db "SELECT COALESCE($2,'NULL') FROM tasks WHERE id=$1;"; }
# A stamp is a DATE, not "anything but NULL": on a tree without the column the
# query errors to an empty string, and `!= NULL` would pass it (fail-open).
isdate() { [[ "$1" =~ ^20[0-9]{2}-[0-9]{2}-[0-9]{2}\ [0-9:]{8}$ ]]; }
mkrow() { # $1 title, $2 status -> id
  db "INSERT INTO tasks (title, assignee, status, priority, created_at)
      VALUES ($(sqlq "$1"), 'dev', '$2', 'high', datetime('now','-8 days'));
      SELECT last_insert_rowid();"
}
park_due() { # park a row the way `task park --wake` leaves it, with the wake already passed
  db "UPDATE tasks SET status='blocked', parked_at=datetime('now','-2 days'),
        park_reason='waiting on a window', wake_at=datetime('now','-1 minute') WHERE id=$1;"
}
seed_nudges() { # $1 JSON object of id->count for dev
  jq --argjson m "$1" '.agents.dev.heartbeat.nudges = $m' "$REGISTRY" >"$REGISTRY.n" && mv "$REGISTRY.n" "$REGISTRY"
}
nudge_of() { jq -r --arg t "$1" '.agents.dev.heartbeat.nudges[$t] // "absent"' "$REGISTRY"; }
strandmsg() { local n; n=$(grep -c $'\tstranded-row\t' "$DIGEST_SPOOL" 2>/dev/null); printf '%s' "${n:-0}"; }
strandtxt() { grep $'\tstranded-row\t' "$DIGEST_SPOOL" 2>/dev/null | head -1; }
reset_all() {
  db "DELETE FROM tasks; DELETE FROM task_prefs;"
  : >"$SEND_LOG"; : >"$HB_LOG"; rm -f "$DIGEST_SPOOL" "$DIGEST_SPOOL.last"; : >"$DIGEST_SPOOL"
  echo '{"agents":{"dev":{"heartbeat":{"enabled":true,"everyMin":15}}}}' >"$REGISTRY"
}
busy_seat() { local b; b=$(mkrow "what dev is actually doing" in_progress); printf '%s' "$b"; }

# --- U1: the scheduled unpark clears THAT row's nudge entry and stamps unparked_at
reset_all
p=$(mkrow "re-parks after every wake" todo)
other=$(mkrow "another todo row on the seat" todo)
park_due "$p"
seed_nudges "{\"$p\":2,\"$other\":1}"
_hb_gate_ttl_sweep >/dev/null 2>&1
[[ "$(col "$p" status)" == "todo" && "$(col "$p" parked_at)" == "NULL" ]] \
  && ok_t "U1 fixture: the sweep unparked the row back to todo" \
  || bad_t "U1 fixture: row not unparked" "status=$(col "$p" status) parked_at=$(col "$p" parked_at)"
[[ "$(nudge_of "$p")" == "absent" ]] \
  && ok_t "U1 the unpark clears the row's nudge counter" \
  || bad_t "U1 nudge counter survived the park" "nudges[$p]=$(nudge_of "$p")"
[[ "$(nudge_of "$other")" == "1" ]] \
  && ok_t "U1 ...and only that row's (the seat's other counter is kept)" \
  || bad_t "U1 cleared a counter it does not own" "nudges[$other]=$(nudge_of "$other")"
isdate "$(col "$p" unparked_at)" \
  && ok_t "U1 the unpark stamps unparked_at" \
  || bad_t "U1 unparked_at not stamped" ""

# --- U2: the next nudge after the unpark counts from 1, so no starvation WARN
n=$(_hb_mark_run dev "$(date +%s)" "$p")
[[ "$n" == "1" ]] \
  && ok_t "U2 the first nudge after an unpark is #1 (below _HB_STARVE_AFTER=${_HB_STARVE_AFTER})" \
  || bad_t "U2 the nudge count carried across the park" "nudge #$n"

# --- U3: an unparked 8-day-old row is not stranded in the tick that unparked it
reset_all
p=$(mkrow "parked a week on purpose" todo)
busy_seat >/dev/null
park_due "$p"
_hb_gate_ttl_sweep >/dev/null 2>&1
_hb_stall_sweep >/dev/null 2>&1
[[ "$(strandmsg)" == "0" && "$(col "$p" stranded_pinged_at)" == "NULL" ]] \
  && ok_t "U3 a row is not pinged stranded in the same tick that unparks it" \
  || bad_t "U3 false [stranded] on the unpark tick" "spool=[$(cat "$DIGEST_SPOOL")]"

# --- U4: NEGATIVE CONTROL — never parked, todo, idle 8d -> still stranded
reset_all
q=$(mkrow "never parked, never picked" todo)
busy_seat >/dev/null
_hb_stall_sweep >/dev/null 2>&1
[[ "$(strandmsg)" -ge 1 ]] && isdate "$(col "$q" stranded_pinged_at)" \
  && ok_t "U4 a never-parked todo row idle 8d still gets its stranded ping" \
  || bad_t "U4 the fix silenced real stranding" "spool=[$(cat "$DIGEST_SPOOL")]"

# --- U5: NEGATIVE CONTROL — real starvation (claimed, requeued, never parked) still counts up
reset_all
s=$(mkrow "claimed then requeued, no park" todo)
for i in $(seq 1 "$_HB_STARVE_AFTER"); do n=$(_hb_mark_run dev "$(date +%s)" "$s"); done
_hb_gate_ttl_sweep >/dev/null 2>&1
[[ "$n" -ge "$_HB_STARVE_AFTER" && "$(nudge_of "$s")" == "$n" ]] \
  && ok_t "U5 real starvation still reaches the WARN count (${n} >= ${_HB_STARVE_AFTER}) and the sweep leaves it alone" \
  || bad_t "U5 real starvation count lost" "n=$n registry=$(nudge_of "$s")"

# --- U6: the unpark clock still expires — unparked 25h ago, then idle -> stranded,
#     and the sentence names the park, not "without ever being started"
reset_all
u=$(mkrow "unparked yesterday, still not picked" todo)
busy_seat >/dev/null
db "UPDATE tasks SET unparked_at=datetime('now','-${_HB_STRANDED_HOURS} hours','-1 hour') WHERE id=$u;"
_hb_stall_sweep >/dev/null 2>&1
[[ "$(strandmsg)" -ge 1 ]] \
  && ok_t "U6 a row idle past the window AFTER its unpark is still stranded" \
  || bad_t "U6 unparked_at silenced the rail for good" "spool=[$(cat "$DIGEST_SPOOL")]"
[[ "$(strandtxt)" == *"came out of a park"* && "$(strandtxt)" != *"without ever being started"* ]] \
  && ok_t "U6 ...and its sentence dates it from the park, not from creation" \
  || bad_t "U6 sentence over-claims" "$(strandtxt)"
[[ "$(strandtxt)" == *"Stranded 1d"* ]] \
  && ok_t "U6 ...and the day count is from the unpark (1d), not creation (8d)" \
  || bad_t "U6 day count from creation" "$(strandtxt)"

# --- U7: manual `task unpark` stamps unparked_at on a parked row, and only there
reset_all
m=$(mkrow "parked by hand" todo)
park_due "$m"; db "UPDATE tasks SET wake_at=NULL WHERE id=$m;"
v=$(mkrow "never parked" todo)
seed_nudges "{\"$m\":2,\"$v\":3}"
( cmd_task_unpark "$m" ) >/dev/null 2>&1
isdate "$(col "$m" unparked_at)" && [[ "$(col "$m" status)" == "todo" ]] \
  && ok_t "U7 a manual unpark stamps unparked_at" \
  || bad_t "U7 manual unpark did not stamp" "unparked_at=$(col "$m" unparked_at) status=$(col "$m" status)"
[[ "$(nudge_of "$m")" == "absent" ]] \
  && ok_t "U7 a manual unpark clears the row's nudge counter" \
  || bad_t "U7 nudge counter survived a manual unpark" "nudges[$m]=$(nudge_of "$m")"
( cmd_task_unpark "$v" ) >/dev/null 2>&1
[[ "$(col "$v" unparked_at)" == "NULL" ]] \
  && ok_t "U7 ...and an unpark of a row that was not parked stamps nothing" \
  || bad_t "U7 unpark of an unparked row moved the clock" "unparked_at=$(col "$v" unparked_at)"
[[ "$(nudge_of "$v")" == "3" ]] \
  && ok_t "U7 ...nor clears its nudge counter (real starvation keeps counting)" \
  || bad_t "U7 unpark of a never-parked row cleared its count" "nudges[$v]=$(nudge_of "$v")"

echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
