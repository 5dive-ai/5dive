#!/usr/bin/env bash
# DIVE-9507 mutants. Sourced by tests/heartbeat_max_task_time_unit.sh when
# MUTANT=<n> is set; each must turn that harness red. Run all:
#   for m in 1 2 3 4; do MUTANT=$m bash tests/heartbeat_max_task_time_unit.sh >/dev/null && echo "m$m SURVIVED" || echo "m$m killed"; done
set -uo pipefail
# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
. "$(dirname "${BASH_SOURCE[0]}")/../lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2

# m1: the budget ignores the setting (the pre-fix rule, always).
mutant_1() {
  _hb_task_budget_into() {
    local _b=$(( $2 * _HB_STALE_MULT ))
    (( _b < _HB_STALE_MIN_MINUTES )) && _b=$_HB_STALE_MIN_MINUTES
    printf -v "$1" '%s' "$_b"
  }
}

# m2: no clamp on read — a hand-edited value disables the backstop.
mutant_2() {
  _hb_task_budget_into() {
    local _b
    if [[ "${3:-}" =~ ^[0-9]+$ ]] && (( 10#$3 > 0 )); then _b=$(( 10#$3 ))
    else _b=$(( $2 * _HB_STALE_MULT )); (( _b < _HB_STALE_MIN_MINUTES )) && _b=$_HB_STALE_MIN_MINUTES; fi
    printf -v "$1" '%s' "$_b"
  }
}

# m3: the tick drops the third argument (setting stored, never used).
mutant_3() {
  eval "$(declare -f cmd_heartbeat_tick | sed 's/_hb_reclaim "\$name" "\$everyMin" "\$maxTaskMin"/_hb_reclaim "$name" "$everyMin"/')"
}

# m4: set skips the range check.
mutant_4() {
  eval "$(declare -f cmd_heartbeat_set | sed 's/m < _HB_MAX_TASK_MIN_FLOOR || m > _HB_MAX_TASK_MIN_CEIL/0/')"
}
