# DIVE-9679 negative controls, run from the tree root (task deliver's computed
# grade, DIVE-4825). Each must red tests/route_invite_unit.sh.
set -uo pipefail
# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
. "$(dirname "${BASH_SOURCE[0]}")/../lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
# m1: a guest's key is recorded but gets no handlers -> the invite link opens the private page.
m1() { sed -i 's/^    _route_key_handlers "\$i" "\$id" "_\$gn"/    : _route_key_handlers "$i" "$id" "_$gn"/' src/cmd_route.sh; }
# m2: Remove leaves the key in place -> a revoked guest still opens the app.
m2() { sed -i "s/guests=\$(awk -v g=\"\$gn\" '\$1 != g' <<<\"\$guests\")/guests=\$(awk '1' <<<\"\$guests\")/" src/cmd_route.sh; }
# m3: the invite hands out the OWNER's key -> removing the guest would lock the owner out.
m3() { sed -i 's/^        gkey=\$(_route_new_key)$/        gkey="$key"/; s/ && "\$gkey" != "\$key" \]\]/ ]]/' src/cmd_route.sh; }
# m4: a re-render (rename) forgets the guests -> every invite dies on a rename.
m4() { sed -i 's/"\$found" "\$key" "\$title" "\$icon" "\$domain" "\$guests" > "\$cand"/"$found" "$key" "$title" "$icon" "$domain" "" > "$cand"/' src/cmd_route.sh; }
# m5: keep copies the agent's links too -> claude's app serves what a link points at.
m5() { sed -i 's/ && find "\$tmpd" -mindepth 1 ! -type f ! -type d -delete//' src/cmd_pack_apps.sh; }
# m6: the kept app's route stays the agent's -> agent rm's sweep takes it down anyway.
m6() { sed -i 's/{ sub(\/ by=\[a-z0-9_-\]+\$\/, " by=" t) }/{ }/' src/cmd_route.sh; }
# m7: agent rm never calls keep -> --keep-apps does nothing.
m7() { sed -i 's/_kept_apps=\$(_pack_apps_keep "\$name") || _kept_apps/_kept_apps=$(echo "[]") || _kept_apps/' src/cmd_agent_lifecycle.sh; }
# m8: making the app public keeps the guest lines -> a stale "who has a link" list.
m8() { sed -i 's/^  \[\[ -n "\$key" \]\] || guests=""$/  :/' src/cmd_route.sh; }
