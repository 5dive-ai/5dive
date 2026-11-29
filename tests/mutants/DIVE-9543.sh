#!/usr/bin/env bash
# DIVE-9543 mutants. Sourced by tests/heartbeat_reap_stalled_only_unit.sh when
# MUTANT=<n> is set; each must turn that harness red. Run all:
#   for m in 1 2 3 4 5; do MUTANT=$m bash tests/heartbeat_reap_stalled_only_unit.sh >/dev/null && echo "m$m SURVIVED" || echo "m$m killed"; done
set -uo pipefail
# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
. "$(dirname "${BASH_SOURCE[0]}")/../lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2

# m1: rule (c) ignores the progress signal (the pre-fix age-only reap).
mutant_1() {
  eval "$(declare -f _hb_reclaim | sed 's/if _hb_session_quiet_min_into _cquiet "\$name"; then/if false; then/')"
}

# m2: the backstop ignores the seat's --max-task.
mutant_2() {
  _hb_task_backstop_into() { printf -v "$1" '%s' "$_HB_BACKSTOP_DEFAULT_MIN"; }
}

# m3: no runaway backstop at all.
mutant_3() {
  _hb_task_backstop_into() { printf -v "$1" '%s' 999999; }
}

# m4: the progress probe always reads "busy" (like the pane spinner on a hung tool).
mutant_4() {
  _hb_session_quiet_min_into() { printf -v "$1" '%s' 0; }
}

# m5: the default backstop is not floored at the stall window (slow seats cut sooner).
mutant_5() {
  eval "$(declare -f _hb_reclaim | sed 's/(( backstop < stall_budget )) \&\& backstop=\$stall_budget/:/')"
}
