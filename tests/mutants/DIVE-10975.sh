# DIVE-10975 negative control, run from the tree root (task deliver's computed
# grade, DIVE-4825). Each must red tests/start_folder_guard_unit.sh.
set -uo pipefail
# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
. "$(dirname "${BASH_SOURCE[0]}")/../lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
# m1: the git config drops out of the checked list -> a planted core.fsmonitor in .git/config starts an admin seat there.
m1() { sed -i 's|for p in "\$gd" "\$gd/config.worktree" "\$cd" "\$cd/config" "\$cd/hooks" "\$cd/hooks"/\*; do|for p in "$gd" "$gd/config.worktree" "$cd" "$cd/hooks" "$cd/hooks"/*; do|' bin/5dive-agent-start; }
# m2: the tier line becomes "anyone else" -> a standard seat is refused its own team's shared checkout.
m2() { sed -i 's|    (( r < self_rank )) \|\| return 1|    (( r < 9 )) \|\| return 1|' bin/5dive-agent-start; }
# m3: the launcher warns but keeps the unsafe start folder.
m3() { sed -i 's|^  WORKDIR="\$_sfg_to"$|  : WORKDIR="$_sfg_to"|' bin/5dive-agent-start; }
