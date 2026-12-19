# DIVE-10990 negative controls, run from the tree root. Each must red
# tests/objective_metric_never_root_unit.sh.
set -uo pipefail
# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
. "$(dirname "${BASH_SOURCE[0]}")/../lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
# m1: root no longer drops to the owner seat -> D1-D5, T1-T3 red.
m1() { sed -i 's/if (( EUID == 0 )) || \[\[ "${_OBJ_METRIC_FORCE_DROP:-}" == 1 \]\]; then/if false; then/' src/cmd_objective.sh; }
# m2: the claude owner is trusted again -> D3 reds (claude holds NOPASSWD sudo).
m2() { sed -i 's/ \&\& "\$owner" != claude//' src/cmd_objective.sh; sed -i 's/local u="agent-\$owner"/local u="$owner"; [[ $owner == claude ]] || u="agent-$owner"/' src/cmd_objective.sh; }
# m3: the caller's environment leaks into the metric -> D6 reds.
m3() { sed -i 's/-- env -i HOME=/-- env HOME=/' src/cmd_objective.sh; }
# m4: tick stops passing the owner -> T1, T2 red.
m4() { sed -i 's/res=$(_objective_metric_run "$cmd" "$owner")/res=$(_objective_metric_run "$cmd")/' src/cmd_objective.sh; }
