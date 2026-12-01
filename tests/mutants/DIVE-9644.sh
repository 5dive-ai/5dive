# DIVE-9644 negative controls, run from the tree root (task deliver's computed
# grade, DIVE-4825). Each must red tests/pack_apps_unit.sh.
set -uo pipefail
# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
. "$(dirname "${BASH_SOURCE[0]}")/../lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
# m1: the route is added as root, not as the pack's seat -> builder is root, Edit has no agent.
m1() { sed -i 's/out=\$( JSON_MODE=1; _route_exec "\$uid" add/out=$( JSON_MODE=1; _route_exec 0 add/' src/cmd_pack_apps.sh; }
# m2: the pack's app goes up PUBLIC -> the family data is on the open internet.
m2() { sed -i 's/local -a fields=()$/local -a fields=(public)/' src/cmd_pack_apps.sh; }
# m3: re-import is not idempotent: the seat's own route is not recognised -> a conflict, routed false.
m3() { sed -i 's/if \[\[ "\$owner" == "\$seat" \]\]; then/if [[ "$owner" == "-" ]]; then/' src/cmd_pack_apps.sh; }
# m4: re-import forgets the unit's port -> a new port, the route points at the old one.
m4() { sed -i 's/port=\$(_pack_app_unit_port "\$ufile") || port=/port=/' src/cmd_pack_apps.sh; }
# m5: a start command's $ is left for systemd to expand -> $PORT arrives empty.
m5() { sed -i 's/ s="\${s\/\/\\\$\/\\\$\\\$}"$//' src/cmd_pack_apps.sh; }
# m6: agent rm leaves the unit files behind.
m6() { sed -i '/_pack_apps_remove_units "\$name"$/d' src/cmd_agent_create.sh; }
# m7: an app that never listens is routed anyway -> a dead tile in My apps.
m7() { sed -i 's/  if ! _pack_app_wait_port "\$port"; then/  if false; then/' src/cmd_pack_apps.sh; }
# m8: root writes into the seat's home directly -> a link the agent left there redirects a root write.
m8() { sed -i 's/&& _pack_app_as "\$user" cp -R "\$tmpd\/\." "\$dest\/"/\&\& cp -R "$tmpd\/." "$dest\/"/' src/cmd_pack_apps.sh; }
