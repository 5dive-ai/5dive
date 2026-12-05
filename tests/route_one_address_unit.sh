#!/usr/bin/env bash
# DIVE-9865: a box whose only name is <name>.5dive.app has ONE address (one
# certificate, no wildcard record). There `route add myapp` and a pack's app are
# the PATH /myapp on that name, never a myapp.<name>.5dive.app site; /secret is
# reserved for secret links. A 5dive.com box keeps subdomain routes as before.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" || true
cd "$(dirname "$0")/.."
SRC=src; TMP=$(mktemp -d /tmp/route-one-address.XXXXXX)
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
export STATE_DIR="$TMP/state"
mkdir -p "$STATE_DIR"
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/state.sh lib/audit.sh \
  lib/registry.sh lib/verify_policy.sh cmd_route.sh cmd_pack_apps.sh; do
  source "$SRC/$f"
done
set +e
P=0; F=0
pass(){ P=$((P+1)); printf 'ok   %s\n' "$1"; }
bad(){ F=$((F+1)); printf 'FAIL %s\n' "$1" >&2; }
audit_log(){ :; }

CF="$TMP/Caddyfile"; PROV="$TMP/provisioning.env"
box(){ # <domain> — a fresh main site for that name
  cat >"$CF" <<EOF
$1 {
    handle /shell/* {
        reverse_proxy localhost:3101
    }
    handle /files/* {
        reverse_proxy localhost:3101
    }
}
EOF
  printf 'FIVE_DOMAIN=%s\n' "$1" >"$PROV"
}
printf '#!/usr/bin/env bash\n[[ "$1" == validate ]]\n' >"$TMP/caddy"; chmod +x "$TMP/caddy"
export ROUTE_CADDYFILE="$CF" ROUTE_PROVISIONING="$PROV" ROUTE_CADDY_BIN="$TMP/caddy" ROUTE_LOCK="$TMP/route.lock" ROUTE_RELOAD_CMD=true
export PACK_APP_UNIT_DIR="$TMP/units" PACK_APP_HOME_ROOT="$TMP/home" PACK_APP_WAIT=0
mkdir -p "$PACK_APP_UNIT_DIR" "$TMP/home/agent-felix" "$TMP/home/claude"
_gate_uid_to_agent(){ case "$1" in 1042) printf felix ;; *) printf '' ;; esac; }
id(){ [[ "$1" == -u ]] || return 1; case "$2" in agent-felix) echo 1042 ;; *) return 1 ;; esac; }
chown(){ :; }
_pack_app_as(){ shift; "$@"; }
: >"$TMP/listening"
_pack_app_port_busy(){ grep -qx "$1" "$TMP/listening"; }
_pack_app_systemctl(){ if [[ "$1" == restart ]]; then sed -n 's/^Environment=PORT=\([0-9]*\) .*/\1/p' "$PACK_APP_UNIT_DIR/$2" >>"$TMP/listening"; fi; return 0; }
_route_port_owner_ok(){ return 0; }
run(){ ( JSON_MODE=1; _route_exec "$@" ) 2>&1 | grep '^{' | tail -1; }

# ── a 5dive.app box: one address ────────────────────────────────────────────
box maple-fox.5dive.app
out=$(run 0 add myapp 4100)
[[ $(jq -r '.ok' <<<"$out") == true ]] && pass "A1 route add myapp is accepted on an .app box" || bad "A1 add: $out"
grep -q '^/myapp 4100 root$' <<<"$(_route_list_lines)" && pass "A2 it is stored as the path /myapp" || bad "A2 stored: $(_route_list_lines)"
grep -q 'myapp\.maple-fox\.5dive\.app' "$CF" && bad "A3 a myapp.<name>.5dive.app site was written" || pass "A3 no second hostname in the Caddyfile"
[[ $(_route_url myapp) == https://maple-fox.5dive.app/myapp/ ]] && pass "A4 its link is https://maple-fox.5dive.app/myapp/" || bad "A4 url: $(_route_url myapp)"
out=$(run 0 rm myapp)
[[ $(jq -r '.ok' <<<"$out") == true ]] && ! grep -q myapp <<<"$(_route_list_lines)" && pass "A5 route rm myapp finds and removes /myapp" || bad "A5 rm: $out"
out=$(run 0 add /secret 4101)
[[ $(jq -r '.ok' <<<"$out") != true ]] && pass "A6 /secret is reserved (the box's secret links)" || bad "A6 /secret was accepted"
out=$(run 0 add secret 4101)
[[ $(jq -r '.ok' <<<"$out") != true ]] && pass "A7 a bare 'secret' (= /secret here) is refused too" || bad "A7 secret accepted"

ST="$TMP/stage"; mkdir -p "$ST/apps/family"
printf '<h1>Our family</h1>\n' >"$ST/apps/family/index.html"
printf '{"apps":[{"name":"family","title":"Family tree"}]}' >"$ST/manifest.json"
res=$(_pack_install_apps felix "$ST" 2>"$TMP/err")
grep -q '^/family [0-9]* felix$' <<<"$(_route_list_lines)" && pass "A8 a pack's app is the path /family" || bad "A8 pack app: $(_route_list_lines) $(cat "$TMP/err")"
[[ $(jq -r '.[0].url // .[0].link // empty' <<<"$res" 2>/dev/null) == https://maple-fox.5dive.app/family/ || "$res" == *'https://maple-fox.5dive.app/family/'* ]] \
  && pass "A9 the pack app's link is on the one name" || bad "A9 link: $res"
res2=$(_pack_install_apps felix "$ST" 2>"$TMP/err2")
[[ "$res2" == *'https://maple-fox.5dive.app/family/'* ]] && [[ $(_route_list_lines | grep -c family) == 1 ]] \
  && pass "A10 a re-import keeps the same /family route" || bad "A10 reimport: $res2 / $(_route_list_lines)"

# ── a partner box with one name (FIVE_ONE_NAME=1) ───────────────────────────
box even-branch.example.me; printf 'FIVE_ONE_NAME=1\n' >>"$PROV"
out=$(run 0 add myapp 4100)
grep -q '^/myapp 4100 root$' <<<"$(_route_list_lines)" && pass "O1 on a one-name partner box myapp is the path /myapp" || bad "O1 stored: $out / $(_route_list_lines)"
grep -q 'myapp\.even-branch' "$CF" && bad "O2 a myapp.<name> site was written" || pass "O2 no second hostname in the Caddyfile"
[[ $(_route_url myapp) == https://even-branch.example.me/myapp/ ]] && pass "O3 its link is https://even-branch.example.me/myapp/" || bad "O3 url: $(_route_url myapp)"
box even-branch.example.com
out=$(run 0 add myapp 4100)
grep -q '^myapp 4100 root$' <<<"$(_route_list_lines)" && [[ $(_route_url myapp) == https://myapp.even-branch.example.com/ ]] \
  && pass "O4 control: a two-name partner box with no FIVE_ONE_NAME keeps subdomain routes" || bad "O4: $out / $(_route_list_lines)"
box even-branch.example.com; printf 'FIVE_ONE_NAME=\n' >>"$PROV"
[[ $(_route_url myapp) == https://myapp.even-branch.example.com/ ]] && pass "O5 an empty FIVE_ONE_NAME (every two-name box) changes nothing" || bad "O5 url: $(_route_url myapp)"

# ── control: a 5dive.com box keeps subdomain routes ──────────────────────────
box maple-fox.5dive.com
out=$(run 0 add myapp 4100)
grep -q '^myapp 4100 root$' <<<"$(_route_list_lines)" && grep -q '^myapp\.maple-fox\.5dive\.com' "$CF" \
  && pass "C1 on a 5dive.com box myapp stays a subdomain" || bad "C1: $out / $(_route_list_lines)"
[[ $(_route_url myapp) == https://myapp.maple-fox.5dive.com/ ]] && pass "C2 its link is unchanged" || bad "C2 url: $(_route_url myapp)"

printf '\n%d passed, %d failed\n' "$P" "$F"
(( F == 0 ))
