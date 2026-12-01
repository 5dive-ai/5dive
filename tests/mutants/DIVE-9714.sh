# DIVE-9714 negative controls, run from the tree root (task deliver's computed
# grade, DIVE-4825). Each must red tests/hired_agents_act_unit.sh.
set -uo pipefail
# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
. "$(dirname "${BASH_SOURCE[0]}")/../lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
# m1: a partner's box writes the branded parameter -> the client's link names 5dive.
m1() { sed -i "s/^_route_new_key_param() { if _route_partner_box; then printf 'app_key'; else printf '5dive_key'; fi; }$/_route_new_key_param() { printf '5dive_key'; }/" src/cmd_route.sh; }
# m2: a partner's box shows 5dive's page -> it links my.5dive.ai.
m2() { sed -i 's/^  _route_partner_box && page="\$ROUTE_PRIVATE_PAGE_NEUTRAL"$/  :/' src/cmd_route.sh; }
# m3: ls always hands 5dive_key -> a partner app's tap hits the 403 page.
m3() { sed -i 's/^        kp=\$(_route_key_param "\$n")$/        kp=5dive_key/' src/cmd_route.sh; }
# m4: the key reader knows only 5dive_key -> a set re-keys an app_key route, the owner's cookie stops.
m4() { sed -i 's/query (5dive_key|app_key)=\[0-9a-f\]+\$\/ { sub/query 5dive_key=[0-9a-f]+$\/ { sub/' src/cmd_route.sh; }
# m5: ls hands a guest's link with 5dive_key -> a partner client's invite link names 5dive and hits the 403 page.
m5() { sed -i 's/open_url:(\$u + "?" + \$kp + "=" + \.k)}/open_url:($u + "?5dive_key=" + .k)}/' src/cmd_route.sh; }
# m6: the invite reply hands 5dive_key -> the link the owner sends opens nothing on a partner box.
m6() { sed -i 's/gopen="\$(_route_url "\$name")?\$(_route_key_param "\$name")=\${gkey}"/gopen="$(_route_url "$name")?5dive_key=${gkey}"/' src/cmd_route.sh; }
# m7: a guest's handlers lose the key parameter -> its matcher is 5dive_key on a partner box.
m7() { sed -i 's/^    _route_key_handlers "\$i" "\$id" "_\$gn" "\$p" "\$gk" "\$home" "\$cpath" "\$kp"$/    _route_key_handlers "$i" "$id" "_$gn" "$p" "$gk" "$home" "$cpath"/' src/cmd_route.sh; }
# m8: the guest reader knows only 5dive_key -> a set on a partner box drops every guest's link, silently.
m8() { sed -i 's/_\[0-9\]+ query (5dive_key|app_key)=\[0-9a-f\]+\$\/ {/_[0-9]+ query 5dive_key=[0-9a-f]+$\/ {/' src/cmd_route.sh; }
