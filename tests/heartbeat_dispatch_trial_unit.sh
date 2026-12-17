#!/usr/bin/env bash
# DIVE-10869 — the one-seat dispatch trial (audit DIVE-10868 #4/#5 and #8).
#
# WHAT THIS PINS. `.heartbeat.dispatchTrial` on ONE seat changes that seat's
# maker dispatch, and nothing else:
#   (1) unset / unknown value: the dispatch is byte-identical to a seat with no
#       registry entry at all (the fleet is untouched);
#   (2) done-when: "Self-audit before you close." is replaced by a check against
#       the row's own done-when line;
#   (3) deadline: the dispatch states the reaper's cut-off, from the SAME two
#       clocks _hb_reclaim uses (stall window, backstop), counted from the row's
#       started_at;
#   (4) both: both; (5) a grade wake on the trial seat is untouched;
#   (6) another seat on the same box is untouched.
# Run: bash tests/heartbeat_dispatch_trial_unit.sh  (no root, no network).
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src
TMP="$(mktemp -d /tmp/hb-dispatch-trial.XXXXXX)"

for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh cmd_task.sh cmd_org.sh cmd_project.sh cmd_heartbeat.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
STATE_DIR="$TMP"; TASKS_DIR="$STATE_DIR/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"; JSON_MODE=1
REGISTRY="$STATE_DIR/agents.json"
mkdir -p "$TASKS_DIR"; set +e; tasks_db_init >/dev/null 2>&1

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
has()   { [[ "$1" == *"$2"* ]]; }
reg()   { printf '%s' "$1" > "$REGISTRY"; }
mk() { db "INSERT INTO tasks (title, body, priority, assignee, created_by, kind, status)
           VALUES ($(sqlq "$1"), '', 'high', $(sqlq "$2"), 'main', 'standard', 'todo');
           SELECT last_insert_rowid();"; }

SA="Self-audit before you close."
DW="check the result against the row's own done-when or acceptance line"
CUT="This row is cut off at"

P=$(mk "a plain row" dev)

# (1) the fleet is untouched
rm -f "$REGISTRY"; base=$(_hb_nudge_text dev "$P" "DIVE-$P")
reg '{"agents":{"dev":{"heartbeat":{"everyMin":30}}}}'; n=$(_hb_nudge_text dev "$P" "DIVE-$P")
[[ "$n" == "$base" ]] && ok_t "1a no trial key: byte-identical dispatch" || bad_t "1a no trial key changed the dispatch" "[$n]"
has "$base" "$SA" && ok_t "1b the default keeps the self-audit" || bad_t "1b default lost the self-audit" "[$base]"
reg '{"agents":{"dev":{"heartbeat":{"dispatchTrial":"bogus"}}}}'; n=$(_hb_nudge_text dev "$P" "DIVE-$P")
[[ "$n" == "$base" ]] && ok_t "1c an unknown trial value is ignored" || bad_t "1c unknown value changed the dispatch" "[$n]"
reg '{"agents":{"dev":{"heartbeat":{"dispatchTrial":7}}}}'; n=$(_hb_nudge_text dev "$P" "DIVE-$P")
[[ "$n" == "$base" ]] && ok_t "1d a non-string trial value is ignored" || bad_t "1d non-string value changed the dispatch" "[$n]"

# (2) done-when
reg '{"agents":{"dev":{"heartbeat":{"dispatchTrial":"done-when"}}}}'; n=$(_hb_nudge_text dev "$P" "DIVE-$P")
! has "$n" "Self-audit" && has "$n" "$DW" && ! has "$n" "$CUT" \
  && ok_t "2 done-when: self-audit replaced by the done-when check, no deadline" \
  || bad_t "2 done-when variant wrong" "[$n]"
[[ "${n/"Before you close, $DW; fix or gate whatever it asks for that you have not shown. "/}" == "${base/"$SA "/}" ]] \
  && ok_t "2b done-when changes that one sentence and nothing else" || bad_t "2b done-when changed more than the sentence" "[$n]"

# (3) deadline: default clocks (everyMin 30 -> stall 90, backstop 480), row started 60 min ago.
# The clock is PINNED: _hb_deadline_line reads now from _HB_NOW, and started_at is
# written from that same epoch, so no wall-clock second between the write and the
# call can floor 60 min to 59 (quinn, it1: 5/25 red on arm 3b).
export _HB_NOW=$(date -u +%s)
reg '{"agents":{"dev":{"heartbeat":{"everyMin":30,"dispatchTrial":"deadline"}}}}'
db "UPDATE tasks SET status='in_progress', started_at='$(date -u -d "@$(( _HB_NOW - 3600 ))" '+%Y-%m-%d %H:%M:%S')' WHERE id=${P};"
want=$(date -u -d "@$(( _HB_NOW - 3600 + 480 * 60 ))" +%H:%M)
n=$(_hb_nudge_text dev "$P" "DIVE-$P")
has "$n" "$SA" && has "$n" "$CUT ${want}Z (7h from now)" && has "$n" "nothing for 90 min" \
  && ok_t "3a deadline: backstop counted from started_at (${want}Z, 7h), stall 90 min" \
  || bad_t "3a deadline line wrong (want ${want}Z, 7h, 90 min)" "[$n]"
# a seat max-task of 120 min: backstop 120, stall stays the default window (90)
reg '{"agents":{"dev":{"heartbeat":{"everyMin":30,"maxTaskMin":120,"dispatchTrial":"deadline"}}}}'
n=$(_hb_nudge_text dev "$P" "DIVE-$P")
has "$n" "(60 min from now)" && has "$n" "nothing for 90 min" \
  && ok_t "3b maxTaskMin is the backstop, as the reaper reads it" || bad_t "3b maxTaskMin not honoured" "[$n]"
# a row not yet started counts from now
db "UPDATE tasks SET status='todo', started_at=NULL WHERE id=${P};"
reg '{"agents":{"dev":{"heartbeat":{"everyMin":10,"dispatchTrial":"deadline"}}}}'
n=$(_hb_nudge_text dev "$P" "DIVE-$P")
has "$n" "(8h from now)" && has "$n" "nothing for 45 min" \
  && ok_t "3c unstarted row: counted from now; stall floor 45 min" || bad_t "3c unstarted row wrong" "[$n]"

unset _HB_NOW
# 3d the override is the only thing pinned: a junk _HB_NOW falls back to the wall clock
_HB_NOW=junk; n=$(_hb_nudge_text dev "$P" "DIVE-$P"); unset _HB_NOW
has "$n" "(8h from now)" && ok_t "3d a non-numeric _HB_NOW falls back to the wall clock" || bad_t "3d junk _HB_NOW broke the line" "[$n]"

# (4) both
reg '{"agents":{"dev":{"heartbeat":{"dispatchTrial":"both"}}}}'; n=$(_hb_nudge_text dev "$P" "DIVE-$P")
! has "$n" "Self-audit" && has "$n" "$DW" && has "$n" "$CUT" \
  && ok_t "4 both: done-when and deadline" || bad_t "4 both variant wrong" "[$n]"

# (5) a grade wake on the trial seat is untouched
G=$(mk "a delivered row to grade" dev)
db "UPDATE tasks SET verifier='dev', maker_agent='main', status='in_progress' WHERE id=${G};"
rm -f "$REGISTRY"; gbase=$(_hb_nudge_text dev "$G" "DIVE-$G")
reg '{"agents":{"dev":{"heartbeat":{"dispatchTrial":"both"}}}}'; n=$(_hb_nudge_text dev "$G" "DIVE-$G")
[[ "$n" == "$gbase" ]] && _hb_is_grade_wake dev "$G" \
  && ok_t "5 a grade wake keeps the default dispatch" || bad_t "5 trial leaked into a grade wake" "[$n]"

# (6) another seat is untouched
O=$(mk "another seat's row" ops)
rm -f "$REGISTRY"; obase=$(_hb_nudge_text ops "$O" "DIVE-$O")
reg '{"agents":{"dev":{"heartbeat":{"dispatchTrial":"both"}},"ops":{"heartbeat":{"everyMin":30}}}}'
n=$(_hb_nudge_text ops "$O" "DIVE-$O")
[[ "$n" == "$obase" ]] && ok_t "6 another seat's dispatch is unchanged" || bad_t "6 trial leaked to another seat" "[$n]"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
