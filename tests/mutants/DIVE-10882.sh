# DIVE-10882 negative controls, run from the tree root (task deliver's computed
# grade, DIVE-4825). m1-m4 must red tests/provider_model_float_unit.sh; m5-m6
# must red tests/model_latest_loop_unit.sh (and m6 the dry run).
set -uo pipefail
# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
. "$(dirname "${BASH_SOURCE[0]}")/../lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
# m1: the move crosses families (a sol pin pulls an astra seat) -> "astra seat stays astra" red.
m1() { sed -i 's/\[\[ "\$cur_fam" == "\$pin_fam" && "\$cur" != "\$pin" \]\] || continue/[[ "$cur" != "$pin" ]] || continue/' src/cmd_agent.sh; }
# m2: the live probe is skipped -> "probe failed: the seat keeps its model" red.
m2() { sed -i 's/if ! _codex_model_probe "\$name" "\$pin" "\$prof"; then/if false; then/' src/cmd_agent.sh; }
# m3: the rollout flag is ignored -> "flag absent: nothing moved" red.
m3() { sed -i 's/if \[\[ "\$(head -1 "\$flag_file" 2>\/dev\/null)" != on \]\]; then/if false; then/' src/cmd_agent.sh; }
# m4: the create-time catalog resolver comes back -> "no src/ line reads a model catalog" red.
m4() { printf 'u="https://openrouter.ai/api/v1/models"\n' >src/lib/model_catalog.sh; }
# m5: the price guard is dropped -> "a pricier sol is held, not bumped" red.
m5() { sed -i 's/if \[\[ -z "\$old_price" || "\$old_price" != "\$new_price" \]\]; then/if false; then/' scripts/model-latest.sh; }
# m6: the loop never turns on auto-merge -> the dry run's "auto-merge turned on" and "merged" red.
m6() { sed -i 's/^"\$GH" pr merge "\$pr" --auto --squash || red/true || red/' scripts/model-latest-pr.sh; }
