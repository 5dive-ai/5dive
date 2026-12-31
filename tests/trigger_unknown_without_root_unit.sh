#!/usr/bin/env bash
# DIVE-12188: `trigger ls` and `show` say unknown, never hmac / false, to a caller
# that cannot see the root-only settings. On a real server the PARENT folder is
# closed too, so the settings folder looks absent rather than unreadable.
#
# Run: bash tests/trigger_unknown_without_root_unit.sh   (no root, no network).
set -uo pipefail
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; chmod -R u+rwX "${TMP:-/nonexistent}" 2>/dev/null; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1
# shellcheck disable=SC1091
. tests/lib/trigger_link_fixture.sh
# Set here too: CI's verdict probe looks for the counter in this file.
P=0; F=0; S=0
(( EUID != 0 )) || bail "root reads closed folders, so there is nothing to grade"

T="$STATE_DIR/triggers"
ls_of(){ "$FIVE" trigger ls --json | jq -c --arg n "$1" '.data.triggers[]|select(.name==$n)|[.auth,.start_now]'; }
show_of(){ "$FIVE" trigger show "$1" --json | jq -c '.data.trigger|[.auth,.start_now]'; }
text_of(){ "$FIVE" trigger show "$1" | sed -n 's/^\(auth\|starts at once\) = //p' | paste -sd/; }
row_of(){ "$FIVE" trigger ls | grep -F " $1 "; }
modes(){ "$FIVE" trigger ls --json | jq -c '.data.auth_modes'; }

chk 'no webhook yet: ls answers with an empty list' '[]' "$("$FIVE" trigger ls --json | jq -c '.data.triggers')"
"$FIVE" trigger ls >/dev/null 2>&1; chk 'and the text form exits 0' 0 "$?"

add fast "$LINK" --auth=link --start-now >/dev/null
add plain "$LINK" >/dev/null
chk 'a caller that can read: ls' '["link",true]/["hmac",false]' "$(ls_of fast)/$(ls_of plain)"
chk 'a caller that can read: show' '["link",true]/["hmac",false]' "$(show_of fast)/$(show_of plain)"
chk 'a caller that can read: show, text' 'link/yes hmac/no' "$(text_of fast) $(text_of plain)"
chk 'a caller that can read: ls, text' '1/1/0' "$(has "$(row_of fast)" ' link ')/$(has "$(row_of fast)" ' yes ')/$(has "$(row_of fast)" unknown)"

closed(){ # <what is closed>
  chk "$1: ls says unknown" '[null,null]/[null,null]' "$(ls_of fast)/$(ls_of plain)"
  chk "$1: show says unknown" '[null,null]/[null,null]' "$(show_of fast)/$(show_of plain)"
  chk "$1: show, text" 'unknown (needs sudo)/unknown (needs sudo)' "$(text_of fast)"
  chk "$1: ls, text" 2 "$(row_of fast | grep -o 'unknown (needs sudo)' | wc -l)"
}
chmod 000 "$T/secrets"; closed 'settings folder closed'; chmod 700 "$T/secrets"
chmod 000 "$T"; closed 'parent folder closed, as on a server'; chmod 700 "$T"
chk 'opened again, the answer is back' '["link",true]' "$(ls_of fast)"

mkdir "$TMP/caddy"; export FIVE_TRIGGER_CADDYFILE="$TMP/caddy/Caddyfile"
chk 'auth_modes: no web front here' '["hmac","bearer","link"]' "$(modes)"
printf 'handle /hooks/* {\n}\n' > "$FIVE_TRIGGER_CADDYFILE"
chk 'auth_modes: a front that would log links' '["hmac","bearer"]' "$(modes)"
chmod 000 "$FIVE_TRIGGER_CADDYFILE"; chk 'auth_modes: its config is unreadable' null "$(modes)"
chmod 000 "$TMP/caddy"; chk 'auth_modes: its folder is closed' null "$(modes)"
add late "$LINK" --auth=link >/dev/null 2>&1; chk 'and add --auth=link refuses' 0 "$(sq "SELECT COUNT(*) FROM event_triggers WHERE name='late';")"
summary
(( F == 0 ))
