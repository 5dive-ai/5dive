#!/usr/bin/env bash
# DIVE-10723: on an unbranded box that names its own app (a partner's all-in
# buyer, e.g. Market Publishers), a private app's locked page says «Its owner
# opens it in the <name> app» with a link to that app, and never 5dive. With no
# name it stays the DIVE-9823 page that names no one; a branded box keeps 5dive's.
# The name and url are written into the Caddyfile, so the validators are the
# guard: anything that could leave the page's quotes never validates.
set -uo pipefail
# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.."
SRC=src; TMP=$(mktemp -d /tmp/route-appname.XXXXXX)
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
export STATE_DIR="$TMP/state" BOX_CONFIG="$TMP/box.json"
mkdir -p "$STATE_DIR"
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/state.sh lib/audit.sh \
  lib/registry.sh lib/verify_policy.sh cmd_route.sh; do
  source "$SRC/$f"
done
set +e
P=0; F=0
pass(){ P=$((P+1)); printf 'ok   %s\n' "$1"; }
bad(){ F=$((F+1)); printf 'FAIL %s\n' "$1" >&2; }
audit_log(){ :; }

page_of(){ local p="$ROUTE_PRIVATE_PAGE"; _route_unbranded && p=$(_route_private_page_neutral); printf '%s' "$p"; }

# ── validators ────────────────────────────────────────────────────────────────
for v in "Market Publishers" "A" "Acme Co." "x-y 2"; do
  box_app_name_valid "$v" && pass "name ok: $v" || bad "name refused: $v"
done
for v in "" " lead" 'Ac"me' "Ac{me}" "A&B" "<b>" "a'b" "$(printf 'a%.0s' {1..61})"; do
  box_app_name_valid "$v" && bad "name accepted: $v" || pass "name refused: ${v:0:20}"
done
for v in "https://live.marketpublishers.com" "https://a.b"; do
  box_app_url_valid "$v" && pass "url ok: $v" || bad "url refused: $v"
done
for v in "http://live.marketpublishers.com" "https://live.marketpublishers.com/" "https://x.com/a?b=1" 'https://x.com"' "https://x" "https://{env.HOME}.com" "javascript:alert(1)"; do
  box_app_url_valid "$v" && bad "url accepted: $v" || pass "url refused: $v"
done

# ── the page ──────────────────────────────────────────────────────────────────
rm -f "$BOX_CONFIG"
P0=$(page_of)
[[ "$P0" == "$ROUTE_PRIVATE_PAGE" && "$P0" == *"Open 5dive"* ]] && pass 'branded box: 5dive page unchanged' || bad "branded ($P0)"

printf '{"unbranded_links":"on"}\n' >"$BOX_CONFIG"
P1=$(page_of)
[[ "$P1" == "$ROUTE_PRIVATE_PAGE_NEUTRAL" ]] && pass 'unbranded, no app name: the page names no one (DIVE-9823 unchanged)' || bad "neutral ($P1)"

printf '{"unbranded_links":"on","unbranded_app_name":"Market Publishers","unbranded_app_url":"https://live.marketpublishers.com"}\n' >"$BOX_CONFIG"
P2=$(page_of)
[[ "$P2" == *'<p>Its owner opens it in the Market Publishers app.</p><p><a href=\"https://live.marketpublishers.com\">Open Market Publishers</a></p></body></html>' ]] \
  && pass 'named: the page says the partner app and links to it' || bad "named ($P2)"
grep -qi '5dive\|my apps' <<<"$P2" && bad "named page still says 5dive or My apps ($P2)" || pass 'named: no 5dive, no My apps'
[[ "${P2%%<h1>*}" == "${ROUTE_PRIVATE_PAGE_NEUTRAL%%<h1>*}" ]] && pass 'named: same head and style as the neutral page' || bad "head ($P2)"

printf '{"unbranded_links":"on","unbranded_app_name":"Market Publishers"}\n' >"$BOX_CONFIG"
P3=$(page_of)
[[ "$P3" == *'in the Market Publishers app.</p></body></html>' && "$P3" != *'<a '* ]] && pass 'name without url: no link' || bad "no url ($P3)"

# A value written by hand past the setter is still refused at read time.
printf '{"unbranded_links":"on","unbranded_app_name":"Evil\\\" } respond 200 {","unbranded_app_url":"https://x.com\\\" onclick=\\\"a"}\n' >"$BOX_CONFIG"
P4=$(page_of)
[[ "$P4" == "$ROUTE_PRIVATE_PAGE_NEUTRAL" ]] && pass 'a hand-written bad name/url falls back to the neutral page' || bad "hand-written ($P4)"

# Off: the name is ignored, 5dive's page.
printf '{"unbranded_app_name":"Market Publishers","unbranded_app_url":"https://live.marketpublishers.com"}\n' >"$BOX_CONFIG"
[[ "$(page_of)" == "$ROUTE_PRIVATE_PAGE" ]] && pass 'unbranded-links off: the name alone changes nothing' || bad "off ($(page_of))"

# ── rendered into a private route's block ────────────────────────────────────
printf '{"unbranded_links":"on","unbranded_app_name":"Market Publishers","unbranded_app_url":"https://live.marketpublishers.com"}\n' >"$BOX_CONFIG"
B=$(_route_private_body "    " family 3999 0123456789abcdef0123456789abcdef / /favicon.ico)
L=$(grep 'respond ".*" 403$' <<<"$B")
[[ "$L" == *'respond "<!DOCTYPE html>'*'Open Market Publishers</a></p></body></html>" 403' ]] && pass 'block: the respond line carries the named page, 403' || bad "block ($L)"
# The respond string has no unescaped quote inside it: strip \" and count what is left.
S=${L//\\\"/}; Q=${S//[^\"]/}
[[ ${#Q} -eq 2 ]] && pass 'block: exactly the two delimiting quotes are bare' || bad "quotes (${#Q}: $L)"
CADDY="${ROUTE_TEST_CADDY:-$(command -v caddy || true)}"
if [[ -n "$CADDY" ]]; then
  printf ':8080 {\n%s\n}\n' "$B" >"$TMP/Caddyfile"
  "$CADDY" validate --adapter caddyfile --config "$TMP/Caddyfile" >/dev/null 2>"$TMP/err" \
    && pass 'live: caddy validates the block' || bad "caddy validate ($(tail -3 "$TMP/err"))"
else
  echo 'SKIP live caddy validate (no caddy; ROUTE_TEST_CADDY=<bin>)'
fi

printf '%d passed, %d failed\n' "$P" "$F"
(( F == 0 ))
