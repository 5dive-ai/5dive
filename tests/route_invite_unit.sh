#!/usr/bin/env bash
# DIVE-9679: the owner invites one person to a private app (a second key on the
# same cookie gate), takes the link back (that key only), and keeps a pack's app
# when its agent is removed (unit and route move to the claude seat, same link).
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" || true
cd "$(dirname "$0")/.."
SRC=src; TMP=$(mktemp -d /tmp/route-invite.XXXXXX)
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
audit_log(){ printf 'AUDIT %s\n' "$*" >>"$TMP/audit"; }
AT='@'
un(){ printf '5dive-app%s%s.%s.service' "$AT" "$1" "$2"; }

CF="$TMP/Caddyfile"; PROV="$TMP/provisioning.env"
cat >"$CF" <<'EOF'
box.example.com {
    handle /shell/* {
        reverse_proxy localhost:3101
    }
    handle /files/* {
        reverse_proxy localhost:3101
    }
}
EOF
printf 'FIVE_DOMAIN=box.example.com\n' >"$PROV"
printf '#!/usr/bin/env bash\n[[ "$1" == validate ]]\n' >"$TMP/caddy"; chmod +x "$TMP/caddy"
export ROUTE_CADDYFILE="$CF" ROUTE_PROVISIONING="$PROV" ROUTE_CADDY_BIN="$TMP/caddy" ROUTE_LOCK="$TMP/route.lock" ROUTE_RELOAD_CMD=true
export PACK_APP_UNIT_DIR="$TMP/units" PACK_APP_HOME_ROOT="$TMP/home" PACK_APP_WAIT=0
mkdir -p "$PACK_APP_UNIT_DIR" "$TMP/home/agent-felix" "$TMP/home/agent-olivia" "$TMP/home/claude"
_gate_uid_to_agent(){ case "$1" in 1042) printf felix ;; 1043) printf olivia ;; *) printf '' ;; esac; }
id(){ [[ "$1" == -u ]] || return 1; case "$2" in agent-felix) echo 1042 ;; agent-olivia) echo 1043 ;; *) return 1 ;; esac; }
chown(){ printf 'CHOWN %s\n' "$*" >>"$TMP/chown"; }
_pack_app_as(){ printf 'AS %s\n' "$*" >>"$TMP/as"; shift; "$@"; }
: >"$TMP/listening"
_pack_app_port_busy(){ grep -qx "$1" "$TMP/listening"; }
_pack_app_systemctl(){ printf 'SYSTEMCTL %s\n' "$*" >>"$TMP/systemctl"
  if [[ "$1" == restart ]]; then sed -n 's/^Environment=PORT=\([0-9]*\) .*/\1/p' "$PACK_APP_UNIT_DIR/$2" >>"$TMP/listening"; fi; return 0; }
_route_port_owner_ok(){ grep -qx "$1" "$TMP/listening" && [[ "$2" == 1042 || "$2" == 1043 ]]; }
# run <uid> <op> … — the root half, as a JSON answer (fail exits, so in a subshell).
run(){ ( JSON_MODE=1; _route_exec "$@" ) 2>&1 | grep '^{' | tail -1; }
blk(){ awk -v n="$1" 'index($0, "# 5dive-route:begin " n " ") { f = 1 } f { print } f && $0 ~ ("# 5dive-route:end " n "$") { f = 0 }' "$CF"; }
lsj(){ ( JSON_MODE=1; cmd_route ls --json ) 2>&1 | grep '^{' | tail -1; }

# ── a pack app: felix's private route ───────────────────────────────────────
ST="$TMP/stage"; mkdir -p "$ST/apps/family"
printf '<h1>Our family</h1>\n' >"$ST/apps/family/index.html"
printf '{"apps":[{"name":"family","title":"Family tree"}]}' >"$ST/manifest.json"
_pack_install_apps felix "$ST" >/dev/null 2>"$TMP/err"
K=$(_route_key family)
[[ "$K" =~ ^[0-9a-f]{32}$ ]] && pass 'setup: felix has a private app' || bad "setup ($(cat "$TMP/err"))"

# ── invite ───────────────────────────────────────────────────────────────────
R=$(run 1042 invite family to=Mom)
G1=$(jq -r '.data.guest.open_url | sub(".*5dive_key="; "")' <<<"$R")
jq -e '.ok and .data.guest.n == 1 and .data.guest.label == "Mom"' <<<"$R" >/dev/null && [[ "$G1" =~ ^[0-9a-f]{32}$ && "$G1" != "$K" ]] \
  && pass 'invite answers a new link with its own key (never the owner key)' || bad "invite ($R)"
B=$(blk family)
[[ "$B" == *"@5dive_open_family_1 query 5dive_key=$G1"* && "$B" == *"@5dive_in_family_1 header Cookie *5dive_app_family=$G1*"* ]] \
  && pass "the guest key opens the gate: its open link sets the app's cookie, the cookie passes" || bad "guest handlers ($B)"
[[ "$(awk '/@5dive_in_family_1 header/{f=1} f && /handle @5dive_in_family_1 \{/{g=1} g && /reverse_proxy 127\.0\.0\.1:20000/{print "y"; exit}' <<<"$B")" == y ]] \
  && pass "the guest's cookie handler proxies to the app" || bad 'guest proxy'
[[ "$(_route_key family)" == "$K" && "$B" == *"@5dive_in_family header Cookie *5dive_app_family=$K*"* ]] \
  && pass "the owner's key is unchanged" || bad "owner key moved ($(_route_key family) vs $K)"
grep -qx '# 5dive-route:guest 1 Mom' <<<"$B" && [[ "$(_route_list_lines)" == 'family 20000 felix' ]] \
  && pass 'the label is a guest line inside the fence; the begin line keeps its shape' || bad "guest line ($B)"
[[ "$(grep -c '^    handle {$' <<<"$B")" == 1 && "$B" == *'This app is private'* ]] \
  && pass 'everyone else still gets the private page' || bad 'private page'
R=$(run 1042 invite family to="Uncle Bob")
G2=$(jq -r '.data.guest.open_url | sub(".*5dive_key="; "")' <<<"$R")
jq -e '.data.guest.n == 2' <<<"$R" >/dev/null && [[ "$G2" != "$G1" ]] && pass 'a second invite is link 2, its own key' || bad "second ($R)"
L=$(lsj)
jq -e --arg a "$G1" --arg b "$G2" '.data.routes[0].guests == [
    {n:1, label:"Mom", open_url:("https://family.box.example.com/?5dive_key=" + $a)},
    {n:2, label:"Uncle Bob", open_url:("https://family.box.example.com/?5dive_key=" + $b)}]' <<<"$L" >/dev/null \
  && pass 'route ls --json .guests lists who has a link' || bad "ls guests ($L)"

# ── re-render keeps them, public drops them ──────────────────────────────────
run 1042 set family title=Our\ tree >/dev/null
[[ "$(_route_guests family | cut -d' ' -f1,2 | tr '\n' ' ')" == "1 $G1 2 $G2 " && "$(_route_key family)" == "$K" ]] \
  && pass 'route set (rename) carries both links across the re-render' || bad "set keeps guests ($(_route_guests family))"

# ── remove one ───────────────────────────────────────────────────────────────
R=$(run 1042 invite family rm=1)
B=$(blk family)
jq -e '.data.removed == 1' <<<"$R" >/dev/null && [[ "$B" != *"$G1"* && "$B" != *'guest 1 '* ]] \
  && pass 'Remove revokes that key: it appears nowhere, so its cookie gets the private page' || bad "rm guest ($R)"
[[ "$B" == *"5dive_app_family=$G2*"* && "$(_route_key family)" == "$K" && "$B" == *"5dive_app_family=$K*"* ]] \
  && pass "the other guest and the owner are untouched" || bad 'rm collateral'
jq -e '.ok == false' <<<"$(run 1042 invite family rm=1)" >/dev/null && pass 'removing a link twice is refused' || bad 'rm twice'
R=$(run 1042 invite family to=Ann)
jq -e '.data.guest.n == 3' <<<"$R" >/dev/null && pass 'a number is never reused after a Remove' || bad "n reuse ($R)"

# ── who may invite ───────────────────────────────────────────────────────────
jq -e '.ok == false and (.error.message | test("belongs to felix"))' <<<"$(run 1043 invite family to=Eve)" >/dev/null \
  && pass "another agent cannot invite to felix's app" || bad 'other seat'
jq -e '.ok' <<<"$(run 0 invite family to=Zed)" >/dev/null && pass 'root (the owner through the app) can' || bad 'root invite'
jq -e '.ok == false' <<<"$(run 1042 invite family to=$'a\nb')" >/dev/null && pass 'a two-line label is refused' || bad 'label newline'
run 1042 set family public >/dev/null
[[ -z "$(_route_guests family)" && "$(blk family)" != *'5dive-route:guest'* ]] && pass 'making it public drops every link' || bad 'public drop'
jq -e '.ok == false and (.error.message | test("public"))' <<<"$(run 1042 invite family to=Mom)" >/dev/null \
  && pass 'a public app needs no invite: refused' || bad 'public invite'
run 1042 set family private >/dev/null
[[ -z "$(_route_guests family)" ]] && pass 'made private again, no old link comes back' || bad 'private again'
K=$(_route_key family)

# ── a path route ─────────────────────────────────────────────────────────────
echo 20500 >>"$TMP/listening"
run 1043 add /notes 20500 >/dev/null
R=$(run 1043 invite /notes to=Mom); G3=$(jq -r '.data.guest.open_url | sub(".*5dive_key="; "")' <<<"$R")
B=$(blk /notes)
[[ "$B" == *"@5dive_in_notes_1 header Cookie *5dive_app_notes=$G3*"* && "$B" == *'Path=/notes/;'* ]] \
  && jq -e '.data.guest.open_url | startswith("https://box.example.com/notes/?5dive_key=")' <<<"$R" >/dev/null \
  && pass 'a path app gets the same invite, its cookie scoped to its path' || bad "path invite ($R)"

# ── the wire ─────────────────────────────────────────────────────────────────
grep -q 'invite) (( ${#wire\[@\]} == 4 ))' <(sed -n '/^cmd_route_delegated() {/,/^}/p' "$SRC/cmd_route.sh") \
  && pass '_route_do lets invite through with exactly one field' || bad 'delegated wire'
( cmd_route invite family ) >/dev/null 2>&1; [[ $? -ne 0 ]] && pass 'route invite with no --to/--rm is a usage error' || bad 'usage'

# ── keep the app when its agent goes ─────────────────────────────────────────
H=$TMP/home/agent-felix/apps/family
ln -s /etc/hostname "$H/leak"; mkfifo "$H/pipe"
G4=$(jq -r '.data.guest.open_url | sub(".*5dive_key="; "")' <<<"$(run 0 invite family to=Mom)")
KR=$(_pack_apps_keep felix 2>"$TMP/err")
NU="$PACK_APP_UNIT_DIR/$(un claude family)"
jq -e 'length == 1 and .[0].kept and .[0].url == "https://family.box.example.com/"' <<<"$KR" >/dev/null \
  && pass 'keep answers the app as kept, same address' || bad "keep ($KR; $(cat "$TMP/err"))"
[[ "$(_route_list_lines)" == *'family 20000 claude'* && "$(_route_key family)" == "$K" && "$(_route_guests family | cut -d' ' -f2)" == "$G4" ]] \
  && pass "the route is claude's now; owner key and the guest link both still work" || bad "rehome ($(_route_list_lines))"
grep -qx 'User=claude' "$NU" && grep -qx "WorkingDirectory=$TMP/home/claude/apps/family" "$NU" \
  && grep -qx "ExecStart=/usr/bin/env python3 -m http.server 20000 --bind 127.0.0.1 --directory $TMP/home/claude/apps/family" "$NU" \
  && ! grep -q agent-felix "$NU" && pass 'the unit runs as claude from its own copy, same port' || bad "new unit ($(cat "$NU" 2>/dev/null))"
grep -qx "SYSTEMCTL enable $(un claude family)" "$TMP/systemctl" && grep -qx "SYSTEMCTL stop $(un agent-felix family)" "$TMP/systemctl" \
  && pass 'the old unit is stopped, the kept one enabled' || bad "systemctl ($(cat "$TMP/systemctl"))"
cmp -s "$H/index.html" "$TMP/home/claude/apps/family/index.html" && [[ ! -e "$TMP/home/claude/apps/family/leak" && ! -e "$TMP/home/claude/apps/family/pipe" ]] \
  && pass "the files move; a link or pipe the agent left is dropped (claude's app never serves what it points at)" || bad "copy ($(ls -la "$TMP/home/claude/apps/family"))"
grep -q "^AS agent-felix cp -R $H/\. " "$TMP/as" && pass 'the files are read AS the agent (only what it could read)' || bad "read as seat ($(cat "$TMP/as"))"
route_remove_seat felix >/dev/null 2>&1
[[ "$(_route_list_lines)" == *'family 20000 claude'* ]] && pass "agent rm's route sweep leaves the kept app up" || bad 'swept'
_pack_apps_remove_units felix
[[ -e "$NU" ]] && pass "agent rm's unit sweep leaves the kept unit" || bad 'kept unit swept'
grep -q 'keep_apps=1' "$SRC/cmd_agent_lifecycle.sh" \
  && awk '/_pack_apps_keep "\$name"/{a=NR} /^  delete_agent_user "\$name" "\$purge_home"$/{d=NR} END{exit !(a && d && a < d)}' "$SRC/cmd_agent_lifecycle.sh" \
  && pass 'agent rm --keep-apps keeps them before the seat is torn down' || bad 'rm wiring'
KR=$(_pack_apps_keep olivia 2>/dev/null)
[[ "$KR" == '[]' ]] && pass 'a seat with no app keeps nothing' || bad "olivia ($KR)"

printf '\n%d passed, %d failed\n' "$P" "$F"
(( F == 0 ))
