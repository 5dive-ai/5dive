# DIVE-9579 negative controls, run from the tree root (task deliver's computed
# grade, DIVE-4825). Each must red tests/hired_agents_act_unit.sh.
set -uo pipefail
# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
. "$(dirname "${BASH_SOURCE[0]}")/../lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
# m1: every route is public again (the pre-fix default) -> the private arms red.
m1() { sed -i 's/^  (( public )) || key=\$(_route_new_key)$/  key=""/' src/cmd_route.sh; }
# m2: the open link's redirect loses its * matcher -> Caddy reads "/" as a path
# matcher and redirects to "303" (measured on caddy 2.8.4).
m2() { sed -i "s/redir \* %s 303/redir %s 303/" src/cmd_route.sh; }
# m3: ls hands the plain address for a private route -> the owner's tap hits the 403 page.
m3() { sed -i 's/open_url:(if \$k != "" then \$u + "?" + \$kp + "=" + \$k else \$u end)/open_url:$u/' src/cmd_route.sh; }
# m4: the key cookie is scoped to the whole host on a path route.
m4() { sed -i 's/^  \[\[ "\$n" == \/\* \]\] && cpath="\$n\/"$/  :/' src/cmd_route.sh; }
# m5: a rename (route set --title) re-keys a private route -> the owner's cookie stops opening it.
m5() { sed -i 's/^    elif \[\[ "\$_RF_VIS" == private && -z "\$key" \]\]; then key=\$(_route_new_key)$/    elif [[ -n "$key" || "$_RF_VIS" == private ]]; then key=$(_route_new_key)/' src/cmd_route.sh; }
# m6: the icon path is not let through the gate -> My apps cannot draw a private app's icon.
m6() { sed -i "s/^  printf '%shandle @5dive_icon_%s {\\\\n' \"\$i\" \"\$id\"$/  printf '%shandle @5dive_icon_none {\\\\n' \"\$i\"/" src/cmd_route.sh; }
