# DIVE-9724 negative controls, run from the tree root (task deliver's computed
# grade, DIVE-4825). Each must red tests/pack_demo_unit.sh.
set -uo pipefail
# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
. "$(dirname "${BASH_SOURCE[0]}")/../lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
# m1: export forgets the demo -> an author's re-export loses it.
m1() { sed -i '/_pack_demo_export "\$cdir" "\$stage"$/d' src/cmd_pack.sh; }
# m2: import forgets the demo -> the next export has none.
m2() { sed -i '/_pack_demo_import "\$stage" "\$cdir" "agent-\${as}"$/d' src/cmd_pack.sh; }
# m3: a link in a third-party pack is followed -> a root copy reads any file on the box.
m3() { sed -i 's/\[\[ -f "\$f" && ! -L "\$f" \]\] || continue/[[ -f "$f" ]] || continue/' src/cmd_pack_demo.sh; }
# m4: no size cap -> a pack can fill the seat's disk.
m4() { sed -i 's/if (( n > PACK_DEMO_MAX_FILES || bytes > PACK_DEMO_MAX_BYTES )); then/if false; then/' src/cmd_pack_demo.sh; }
# m5: a refused copy leaves its half-copied folder behind.
m5() { sed -i '0,/      rm -rf "\$dest"$/{/      rm -rf "\$dest"$/d}' src/cmd_pack_demo.sh; }
