# DIVE-10982 negative controls, run from the tree root. Each must red
# tests/heartbeat_merge_ready_wake_unit.sh.
set -uo pipefail
# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
. "$(dirname "${BASH_SOURCE[0]}")/../lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
# m1: the cadence gate no longer counts a merge that turned green -> W2 reds
# (the not-due merge seat is never woken).
m1() { sed -i 's/|| ready_merges=$(_hb_merge_ready_count "$name" "$lastRun")/|| ready_merges=0/' src/cmd_heartbeat.sh; }
# m2: the tick stops passing the last wake to the picker -> W3 reds (the
# urgent row is picked ahead of the green merge).
m2() { sed -i 's/_hb_pick_tasks "$name" "$_HB_PICK_SCAN" "$lastRun"/_hb_pick_tasks "$name" "$_HB_PICK_SCAN"/' src/cmd_heartbeat.sh; }
# m3: the stamp is read without its newer-than-the-last-wake bound -> W4 reds
# (the seat is re-woken onto the same merge every tick).
m3() { sed -i 's/AND CAST(mr.value AS INTEGER) > %s) )/AND CAST(mr.value AS INTEGER) > 0 + 0*%s) )/' src/cmd_heartbeat.sh; }
# m4: the default sort key is a bare integer again (a column index) -> P1 reds.
m4() { sed -i "s/ready_first='CASE WHEN 0 THEN 0 ELSE 1 END'/ready_first='1'/" src/cmd_heartbeat.sh; }
