# DIVE-9823 negative control, run from the tree root (task deliver's computed
# grade, DIVE-4825). It must red tests/hired_agents_act_unit.sh.
set -uo pipefail
# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
. "$(dirname "${BASH_SOURCE[0]}")/../lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
# m1: a rewrite forgets the block's own parameter -> with the setting unset, a title change turns the
# owner's and every guest's app_key matcher into 5dive_key, and the links already handed out hit the locked page.
m1() { sed -i 's/^_route_unbranded() { \[\[ "\${_ROUTE_KEEP_UNBRANDED:-}" == 1 \]\] \&\& return 0; box_unbranded_links; }$/_route_unbranded() { box_unbranded_links; }/' src/cmd_route.sh; }
