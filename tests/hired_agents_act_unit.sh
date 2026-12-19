#!/usr/bin/env bash
# DIVE-5396: a hired agent can act without root. It hires by LINK (never agent
# create), publishes its own app (route add) and installs a system package
# (pkg install) through two exact-path, stdin-fed root primitives, and installs
# its own npm/pip tools into ~/.local with no sudo.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" || true
cd "$(dirname "$0")/.."
SRC=src; TMP=$(mktemp -d /tmp/hired-agents.XXXXXX)
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
export STATE_DIR="$TMP/state"
mkdir -p "$STATE_DIR"
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/agent_setup.sh \
  lib/state.sh lib/audit.sh lib/registry.sh lib/actor.sh cmd_agent_create.sh \
  lib/verify_policy.sh cmd_route.sh cmd_pkg.sh lib/box_token.sh cmd_hire_link.sh; do
  source "$SRC/$f"
done
set +e
P=0; F=0
ok(){ P=$((P+1)); printf 'ok   %s\n' "$1"; }
bad(){ F=$((F+1)); printf 'FAIL %s\n' "$1" >&2; }
check(){ local label="$1"; shift; if "$@"; then ok "$label"; else bad "$label"; fi; }
# output.sh's ok() is shadowed by the harness ok(); the verbs' own answers go
# through this one, restored inside each subshell run.
cli_ok(){ local prose="${1:-}"; shift || true
  if (( ${JSON_MODE:-0} )); then local e="${1:-}"; [[ $# -gt 0 ]] && shift; jq -cn "$@" "{ok:true, data: (${e:-{\}})}"
  else [[ -n "$prose" ]] && echo "OK — $prose"; fi; return 0; }
audit_log(){ printf 'AUDIT %s\n' "$*" >>"$TMP/audit"; }

# ── the grant ────────────────────────────────────────────────────────────────
SUD=$(render_standard_sudoers agent-tap 0 0)
for v in _route_do _pkg_do; do
  [[ $(grep -cE "^agent-tap ALL=\(root\) NOPASSWD: /usr/local/bin/5dive ${v}\$" <<<"$SUD") == 1 ]] \
    && ok "exact-path $v grant rendered once, no args" || bad "exact-path $v grant rendered once, no args"
done
grep -qE '/usr/bin/apt|apt-get|5dive-write-caddyfile|systemctl' <<<"$(grep -v '^#' <<<"$SUD")" \
  && bad 'no raw apt / caddyfile / systemctl grant' || ok 'no raw apt / caddyfile / systemctl grant'
[[ "$(classify_sudo_grant <<<"$SUD")" == 'cli-scoped|root|0' ]] \
  && ok 'rendered standard grant still classifies cli-scoped, extra=0' \
  || bad "rendered standard grant classifies cli-scoped, extra=0 (got $(classify_sudo_grant <<<"$SUD"))"
grep -qF '"/usr/local/bin/5dive _route_do", "/usr/local/bin/5dive _pkg_do"' "$SRC/cmd_agent.sh" \
  && ok 'python agent-list classifier knows both verbs' || bad 'python agent-list classifier knows both verbs'
VERBS=$(sed -n 's/^readonly FIVEDIVE_BUILTIN_VERBS="\(.*\)"$/\1/p' "$SRC/cmd_plugin.sh")
for v in hire-link route _route_do pkg _pkg_do; do
  [[ " $VERBS " == *" $v "* ]] && ok "builtin verb list has $v" || bad "builtin verb list has $v"
done

# ── route: a box Caddyfile in the shape services.sh writes ───────────────────
CF="$TMP/Caddyfile"; PROV="$TMP/provisioning.env"
cat >"$CF" <<'EOF'
{
    email ops@example.com
}

box.example.com {
    handle /shell/* {
        reverse_proxy localhost:3101
    }
    handle /s/* {
        reverse_proxy 127.0.0.1:3106
    }
    handle /files/* {
        reverse_proxy localhost:3101
    }
    handle {
        respond "Setting up" 503
    }
}

secrets.box.example.com {
    reverse_proxy 127.0.0.1:3127
}
EOF
cp "$CF" "$TMP/Caddyfile.orig"
printf 'FIVE_DOMAIN=box.example.com\n' >"$PROV"
cat >"$TMP/caddy" <<'EOF'
#!/usr/bin/env bash
# validate stub: a file containing BADVALIDATE fails, anything else passes
[[ "$1" == validate ]] || exit 2
! grep -q BADVALIDATE "$3"
EOF
chmod +x "$TMP/caddy"
export ROUTE_CADDYFILE="$CF" ROUTE_PROVISIONING="$PROV" ROUTE_CADDY_BIN="$TMP/caddy" ROUTE_LOCK="$TMP/route.lock"
export ROUTE_RELOAD_CMD="true"
_gate_uid_to_agent(){ case "$1" in 1042) printf olivia ;; 1043) printf marcus ;; *) printf '' ;; esac; }
_gate_is_root(){ return 0; }
LISTEN_UID=1042
_route_port_owner_ok(){ [[ "$1" == 3200 || "$1" == 3300 ]] && [[ "$2" == "$LISTEN_UID" ]]; }
# rr <sudo_uid> <wire...> — the root half in a subshell (fail exits), wire on stdin
rr(){ local uid="$1"; shift
  ( ok(){ cli_ok "$@"; }; export SUDO_UID="$uid"; printf '%s\0' "$@" | cmd_route_delegated ) >"$TMP/out" 2>&1; }

rr 1042 json add app 3200; rc=$?
[[ $rc == 0 ]] && ok 'route add app --port=3200 as a standard seat succeeds' || bad "route add app (rc=$rc: $(cat "$TMP/out"))"
grep -qF '"url":"https://app.box.example.com/"' "$TMP/out" && ok 'answers the subdomain url' || bad "answers the url ($(cat "$TMP/out"))"
B=$(sed -n '/# 5dive-route:begin app /,/# 5dive-route:end app/p' "$CF")
[[ "$B" == *'port=3200 by=olivia'* && "$B" == *'app.box.example.com {'* && "$B" == *'reverse_proxy 127.0.0.1:3200'* ]] \
  && ok 'block fenced, owned by the SUDO_UID seat, proxies to loopback' || bad "block shape ($B)"
grep -q 'AUDIT _route_do add ok 0 -- by=olivia app --port=3200' "$TMP/audit" && ok 'add audited root-side' || bad "add audited ($(cat "$TMP/audit" 2>/dev/null))"
[[ "$(_route_list_lines)" == 'app 3200 olivia' ]] && ok 'route ls reads it back' || bad "route ls ($(_route_list_lines))"

neg(){ local label="$1"; shift; cp "$CF" "$TMP/before"; rr "$@"; local r=$?
  if [[ $r != 0 ]] && cmp -s "$CF" "$TMP/before"; then ok "refused, file untouched: $label"; else bad "refused: $label (rc=$r, $(cat "$TMP/out"))"; fi; }
neg 'route add shell'                 1042 json add shell 3200
neg 'route add secrets'               1042 json add secrets 3200
neg 'route add /shell'                1042 json add /shell 3200
neg 'route add /files'                1042 json add /files 3200
neg "shelld's port 3101"              1042 json add other 3101
neg 'a port nobody of yours listens on' 1042 json add other 3999
neg "another seat's listener"         1043 json add other 3200
neg 'a name already routed'           1042 json add app 3300
neg 'a privileged port'               1042 json add other 80
neg 'an uppercase/odd name'           1042 json add 'App;x' 3200
neg 'a caller that is not a seat'     1777 json add other 3200
neg 'an op other than add/rm'         1042 json write 'x {}'
neg 'extra wire fields'               1042 json add other 3200 extra
grep -q "secrets.box.example.com {" "$CF" && ok 'the box block a reserved name names is still there' || bad 'secrets block survived'

rr 1042 json add /tool 3300; rc=$?
P_BLOCK=$(sed -n '/# 5dive-route:begin \/tool /,/# 5dive-route:end \/tool/p' "$CF")
[[ $rc == 0 && "$P_BLOCK" == *'handle_path /tool/* {'* && "$P_BLOCK" == *'redir /tool /tool/ 308'* ]] \
  && ok 'path route inserted as handle_path in the main site' || bad "path route ($(cat "$TMP/out"))"
awk '/# 5dive-route:end \/tool/{e=NR} /handle \/files\/\*/{f=NR} END{exit !(e && f && e < f)}' "$CF" \
  && ok 'path route sits before the /files/* handle' || bad 'path route position'
neg 'rm by a seat that does not own it' 1043 json rm app
neg 'rm of a block the verb did not write' 1042 json rm secrets
rr 1042 json rm /tool; rr 1042 json rm app; rc=$?
cmp -s "$CF" "$TMP/Caddyfile.orig" && ok 'rm of both restores the original byte for byte' || bad "rm restores ($(diff "$TMP/Caddyfile.orig" "$CF"))"

cp "$CF" "$TMP/before"
ROUTE_CADDY_BIN_SAVE="$ROUTE_CADDY_BIN"; export ROUTE_CADDY_BIN="$TMP/caddy-fail"
printf '#!/usr/bin/env bash\nexit 1\n' >"$TMP/caddy-fail"; chmod +x "$TMP/caddy-fail"
rr 1042 json add app 3200; rc=$?
[[ $rc != 0 ]] && cmp -s "$CF" "$TMP/before" && ok 'a failed validate leaves the live file untouched' || bad 'failed validate'
export ROUTE_CADDY_BIN="$ROUTE_CADDY_BIN_SAVE" ROUTE_RELOAD_CMD="false"
rr 1042 json add app 3200; rc=$?
[[ $rc != 0 ]] && cmp -s "$CF" "$TMP/before" && ok 'a failed reload puts the previous file back' || bad "failed reload ($(cat "$TMP/out"))"
export ROUTE_RELOAD_CMD="true"
ls "$TMP"/Caddyfile.new.* "$TMP"/Caddyfile.route.* >/dev/null 2>&1 && bad 'no staging files left behind' || ok 'no staging files left behind'

# ── DIVE-9579: a route is PRIVATE unless --public ────────────────────────────
cmp -s "$CF" "$TMP/Caddyfile.orig" || bad 'DIVE-9579 arms start from the original file'
rr 1042 json add app 3200; rc=$?
B=$(sed -n '/# 5dive-route:begin app /,/# 5dive-route:end app/p' "$CF"); K=$(_route_key app)
[[ $rc == 0 && "$K" =~ ^[0-9a-f]{32}$ ]] && ok 'a plain add is private: its block carries a 128-bit key' || bad "private key (rc=$rc key=$K $(cat "$TMP/out"))"
[[ "$B" == *"@5dive_in_app header Cookie *5dive_app_app=${K}*"* && "$B" == *'handle @5dive_in_app {'*'reverse_proxy 127.0.0.1:3200'* ]] \
  && ok 'only a browser holding the key cookie reaches the app' || bad "cookie gate ($B)"
[[ "$B" == *"@5dive_open_app query 5dive_key=${K}"* && "$B" == *"Set-Cookie \"5dive_app_app=${K}; Path=/;"*'HttpOnly; Secure; SameSite=Lax"'* && "$B" == *'redir * / 303'* ]] \
  && ok 'the open link sets the cookie and redirects with an explicit * matcher' || bad "open link ($B)"
[[ "$B" == *'This app is private'*'" 403'* ]] && ok 'anyone else gets the private page, 403' || bad "fallback ($B)"
[[ "$(grep -c 'reverse_proxy 127.0.0.1:3200' <<<"$B")" == 2 && "$B" == *'@5dive_icon_app path /favicon.ico'*'handle @5dive_icon_app {'*'reverse_proxy 127.0.0.1:3200'* ]] \
  && ok 'the app is proxied in exactly two handlers: the key cookie, and its icon path alone' || bad "proxy handlers ($B)"
grep -qF '"private":true' "$TMP/out" && ok 'add answers private:true' || bad "add private flag ($(cat "$TMP/out"))"
[[ "$(_route_list_lines)" == 'app 3200 olivia' ]] && ok 'the begin line keeps the shape older CLIs parse' || bad "list lines ($(_route_list_lines))"
rr 1042 json add pub 3300 public; rc=$?
PB=$(sed -n '/# 5dive-route:begin pub /,/# 5dive-route:end pub/p' "$CF")
[[ $rc == 0 && -z "$(_route_key pub)" && "$PB" == *'pub.box.example.com {'*'reverse_proxy 127.0.0.1:3300'* && "$PB" != *5dive_key* ]] \
  && ok "--public writes the old open block, no key" || bad "public block (rc=$rc $PB)"
grep -qF '"private":false' "$TMP/out" && ok 'a public add answers private:false' || bad "public flag ($(cat "$TMP/out"))"
neg 'a fifth wire field other than public' 1042 json add other 3200 publicx
( ok(){ cli_ok "$@"; }; cmd_route ls --json ) >"$TMP/ls" 2>&1
jq -e --arg k "$K" '[.. | objects | select(.name? == "app")][0] | .private == true and .by == "olivia"
    and .open_url == ("https://app.box.example.com/?5dive_key=" + $k)' "$TMP/ls" >/dev/null \
  && ok 'route ls --json hands the owner a one-tap open_url with the key' || bad "ls private ($(cat "$TMP/ls"))"
jq -e '[.. | objects | select(.name? == "pub")][0] | .private == false and .open_url == "https://pub.box.example.com/"' "$TMP/ls" >/dev/null \
  && ok 'a public route opens on its plain address' || bad "ls public ($(cat "$TMP/ls"))"
( cmd_route ls ) >"$TMP/lst" 2>&1
grep -qE '^app .* private ' "$TMP/lst" && grep -qE '^pub .* public ' "$TMP/lst" && ! grep -qF "$K" "$TMP/lst" \
  && ok 'text ls says private/public and never prints a key' || bad "text ls ($(cat "$TMP/lst"))"
rr 1042 json add /tool 3300; rc=$?
P_BLOCK=$(sed -n '/# 5dive-route:begin \/tool /,/# 5dive-route:end \/tool/p' "$CF"); PK=$(_route_key /tool)
[[ $rc == 0 && "$PK" =~ ^[0-9a-f]{32}$ && "$PK" != "$K" && "$P_BLOCK" == *'handle_path /tool/* {'* \
   && "$P_BLOCK" == *"Path=/tool/;"* && "$P_BLOCK" == *'redir * /tool/ 303'* && "$P_BLOCK" == *"*5dive_app_tool=${PK}*"* \
   && "$P_BLOCK" == *'This app is private'*'\"'* ]] \
  && ok 'a private path route: own key, cookie scoped to its path, page escapes intact' || bad "private path ($P_BLOCK)"
rr 1042 json rm /tool; rr 1042 json rm pub; rr 1042 json rm app; rc=$?
cmp -s "$CF" "$TMP/Caddyfile.orig" && ok 'rm of private and public routes restores the original byte for byte' || bad "private rm restores ($(diff "$TMP/Caddyfile.orig" "$CF"))"

# ── DIVE-9579 redesign: title, icon, and route set (the owner's Make private/public, Rename) ──
cmp -s "$CF" "$TMP/Caddyfile.orig" || bad 'DIVE-9579 set arms start from the original file'
rr 1042 json add files 3200 'title=Мои файлы' icon=/icon-192.png; rc=$?
FB=$(sed -n '/# 5dive-route:begin files /,/# 5dive-route:end files/p' "$CF"); FK=$(_route_key files)
[[ $rc == 0 && "$(_route_meta files title)" == 'Мои файлы' && "$(_route_meta files icon)" == /icon-192.png \
   && "$FB" == *'@5dive_icon_files path /icon-192.png'* && "$FK" =~ ^[0-9a-f]{32}$ ]] \
  && ok 'add records a title and an icon path, and lets that icon path through the gate' || bad "title/icon add (rc=$rc $FB)"
[[ "$(_route_list_lines)" == 'files 3200 olivia' ]] && ok 'title and icon lines leave the begin line older CLIs parse' || bad "list lines ($(_route_list_lines))"
( ok(){ cli_ok "$@"; }; cmd_route ls --json ) >"$TMP/ls" 2>&1
jq -e '[.. | objects | select(.name? == "files")][0] | .title == "Мои файлы" and .icon_url == "https://files.box.example.com/icon-192.png"' "$TMP/ls" >/dev/null \
  && ok 'ls --json carries the title and the icon url' || bad "ls title/icon ($(cat "$TMP/ls"))"
neg 'a title with a newline'          1042 json add other 3200 $'title=a\nb'
neg 'an icon path with ..'            1042 json add other 3200 icon=/../etc/passwd
neg 'an icon that is not a path'      1042 json add other 3200 icon=https://evil.example/x.png
neg 'add with private'                1042 json add other 3200 private
neg 'two titles'                      1042 json add other 3200 title=a title=b
neg 'set by a seat that does not own it' 1043 json set files public
neg 'set with nothing to change'      1042 json set files
neg 'set public and private at once'  1042 json set files public private
neg 'set of a block the verb did not write' 1042 json set secrets public
neg 'set with a port'                 1042 json set files 3300
rr 1042 json set files 'title=Files'; rc=$?
[[ $rc == 0 && "$(_route_meta files title)" == Files && "$(_route_key files)" == "$FK" && "$(_route_meta files icon)" == /icon-192.png ]] \
  && ok 'rename changes the title only: the key (the owner cookie) and the icon stay' || bad "rename (rc=$rc $(cat "$TMP/out"))"
rr 1042 json set files public; rc=$?
FB=$(sed -n '/# 5dive-route:begin files /,/# 5dive-route:end files/p' "$CF")
[[ $rc == 0 && -z "$(_route_key files)" && "$FB" != *5dive_key* && "$FB" == *'reverse_proxy 127.0.0.1:3200'* && "$(_route_meta files title)" == Files ]] \
  && grep -qF '"private":false' "$TMP/out" && ok 'make public drops the gate and keeps the title' || bad "make public (rc=$rc $FB)"
[[ "$(_route_list_lines)" == 'files 3200 olivia' ]] && ok 'set keeps the port and the owner seat' || bad "set owner ($(_route_list_lines))"
rr 0 json set files private; rc=$?
NK=$(_route_key files)
[[ $rc == 0 && "$NK" =~ ^[0-9a-f]{32}$ && "$NK" != "$FK" && "$(_route_list_lines)" == 'files 3200 olivia' ]] \
  && grep -qF '"private":true' "$TMP/out" && ok "make private (from the owner's app, root) gates it with a fresh key, owner kept" || bad "make private (rc=$rc $(cat "$TMP/out"))"
rr 1042 json add /tool 3300 title=Tool; rc=$?
rr 1042 json set /tool public; rc2=$?
TB=$(sed -n '/# 5dive-route:begin \/tool /,/# 5dive-route:end \/tool/p' "$CF")
[[ $rc == 0 && $rc2 == 0 && "$TB" == *'# 5dive-route:title Tool'* && "$TB" == *'handle_path /tool/* {'* && "$TB" != *5dive_key* ]] \
  && awk '/# 5dive-route:end \/tool/{e=NR} /handle \/files\/\*/{f=NR} END{exit !(e && f && e < f)}' "$CF" \
  && ok 'set on a path route rewrites it in the main site, before /files/*' || bad "path set ($TB)"
rr 1042 json rm /tool; rr 1042 json rm files; rc=$?
cmp -s "$CF" "$TMP/Caddyfile.orig" && ok 'rm after set restores the original byte for byte' || bad "rm after set ($(diff "$TMP/Caddyfile.orig" "$CF"))"

# ── DIVE-9714/9823: `config unbranded-links=on` hands links and a page with no brand ──
cmp -s "$CF" "$TMP/Caddyfile.orig" || bad 'DIVE-9714 arms start from the original file'
REG_SAVE="${REGISTRY}.9714"; [[ -e "$REGISTRY" ]] && cp "$REGISTRY" "$REG_SAVE"
mkdir -p "$(dirname "$REGISTRY")"
export BOX_CONFIG="$TMP/box9823.json"; rm -f "$BOX_CONFIG"
printf '{"agents":{"olivia":{"type":"claude"}}}\n' >"$REGISTRY"
box_unbranded_links && bad 'unset: links keep the brand' || ok 'unset: links keep the brand'
rr 1042 json add old 3200; OK5=$(_route_key old)
OB=$(sed -n '/# 5dive-route:begin old /,/# 5dive-route:end old/p' "$CF")
[[ "$OB" == *"query 5dive_key=${OK5}"* && "$OB" == *'my.5dive.ai'* ]] \
  && ok "a box with the setting unset keeps 5dive_key and its page" || bad "default box block ($OB)"
# DIVE-9823: core reads only the setting. A sysadmin seat alone changes nothing.
printf '{"agents":{"olivia":{"type":"claude"},"sysadmin":{"type":"claude"}}}\n' >"$REGISTRY"
box_unbranded_links && bad 'a sysadmin seat alone does not unbrand' || ok 'a sysadmin seat alone does not unbrand'
printf '{"agents":{"olivia":{"type":"claude"}}}\n' >"$REGISTRY"
printf '{"unbranded_links":"on"}\n' >"$BOX_CONFIG"
box_unbranded_links && ok 'unbranded-links=on with no sysadmin seat unbrands' || bad 'unbranded-links=on with no sysadmin seat unbrands'
rr 1042 json add fam 3300; rc=$?
FB=$(sed -n '/# 5dive-route:begin fam /,/# 5dive-route:end fam/p' "$CF"); FK=$(_route_key fam)
[[ $rc == 0 && "$FK" =~ ^[0-9a-f]{32}$ && "$FB" == *"@5dive_open_fam query app_key=${FK}"* && "$FB" != *5dive_key* ]] \
  && ok 'a private app on an unbranded box opens with app_key' || bad "unbranded open matcher (rc=$rc $FB)"
[[ "$FB" == *'This app is private'*'" 403'* && "$FB" != *'my.5dive.ai'* && "$FB" != *'5dive app'* && "$FB" != *'Open 5dive'* ]] \
  && ok "an unbranded box's private page names no one" || bad "unbranded page ($FB)"
( ok(){ cli_ok "$@"; }; cmd_route ls --json ) >"$TMP/ls" 2>&1
jq -e --arg k "$FK" --arg o "$OK5" '([.. | objects | select(.name? == "fam")][0].open_url == ("https://fam.box.example.com/?app_key=" + $k))
    and ([.. | objects | select(.name? == "old")][0].open_url == ("https://old.box.example.com/?5dive_key=" + $o))' "$TMP/ls" >/dev/null \
  && ok 'ls hands each app the parameter its own block checks (old links keep working)' || bad "unbranded ls ($(cat "$TMP/ls"))"
rr 1042 json set old 'title=Old'; rc=$?
OB=$(sed -n '/# 5dive-route:begin old /,/# 5dive-route:end old/p' "$CF")
[[ $rc == 0 && "$(_route_key old)" == "$OK5" && "$OB" == *"query app_key=${OK5}"* && "$OB" != *'my.5dive.ai'* ]] \
  && ok 'set on an unbranded box rewrites an old block unbranded, same key' || bad "unbranded set ($OB)"
# A guest's link (DIVE-9679 invites): unbranded too, and it survives a re-render.
rr 1042 json invite fam to=Mom; rc=$?
GO=$(grep -o '"open_url":"[^"]*"' "$TMP/out" | tail -1); GK="${GO##*=}"; GK="${GK%\"}"
[[ $rc == 0 && "$GK" =~ ^[0-9a-f]{32}$ && "$GK" != "$FK" && "$GO" == "\"open_url\":\"https://fam.box.example.com/?app_key=$GK\"" ]] \
  && ok "invite on an unbranded box answers an app_key link" || bad "unbranded invite reply (rc=$rc $(cat "$TMP/out"))"
FB=$(sed -n '/# 5dive-route:begin fam /,/# 5dive-route:end fam/p' "$CF")
[[ "$FB" == *"@5dive_open_fam_1 query app_key=${GK}"* && "$FB" != *5dive_key* ]] \
  && ok "the guest's open matcher on an unbranded box checks app_key" || bad "unbranded guest matcher ($FB)"
( ok(){ cli_ok "$@"; }; cmd_route ls --json ) >"$TMP/ls" 2>&1
jq -e --arg k "$GK" '[.. | objects | select(.name? == "fam")][0].guests == [{n:1, label:"Mom", open_url:("https://fam.box.example.com/?app_key=" + $k)}]' "$TMP/ls" >/dev/null \
  && ok "ls hands an unbranded guest's link with app_key" || bad "unbranded ls guests ($(cat "$TMP/ls"))"
rr 1042 json set fam 'title=Fam'; rc=$?
FB=$(sed -n '/# 5dive-route:begin fam /,/# 5dive-route:end fam/p' "$CF")
[[ $rc == 0 && "$(_route_guests fam | cut -d' ' -f1,2)" == "1 $GK" && "$FB" == *"@5dive_open_fam_1 query app_key=${GK}"* && "$(_route_key fam)" == "$FK" ]] \
  && ok "set on an unbranded box keeps the guest's link (its key and app_key matcher)" || bad "unbranded set drops guest ($FB)"
# DIVE-9823: a block already written with app_key keeps it, and its plain page, on any rewrite while
# the setting is unset or off, so the owner's and every guest's link already handed out keeps opening.
rm -f "$BOX_CONFIG"
rr 1042 json set fam 'title=Fam2'; rc=$?
FB=$(sed -n '/# 5dive-route:begin fam /,/# 5dive-route:end fam/p' "$CF")
[[ $rc == 0 && "$(_route_key fam)" == "$FK" && "$FB" == *"@5dive_open_fam query app_key=${FK}"* && "$FB" == *"@5dive_open_fam_1 query app_key=${GK}"* \
   && "$FB" != *5dive_key* && "$FB" != *'my.5dive.ai'* ]] \
  && ok 'unset: a rewrite keeps an app_key block (owner and guest links, same keys) and its plain page' || bad "sticky unbranded set ($FB)"
printf '{"unbranded_links":"off"}\n' >"$BOX_CONFIG"
rr 1042 json invite fam to=Dad; rc=$?
GO2=$(grep -o '"open_url":"[^"]*"' "$TMP/out" | tail -1); GK2="${GO2##*=}"; GK2="${GK2%\"}"
FB=$(sed -n '/# 5dive-route:begin fam /,/# 5dive-route:end fam/p' "$CF")
[[ $rc == 0 && "$GO2" == "\"open_url\":\"https://fam.box.example.com/?app_key=$GK2\"" && "$FB" == *"@5dive_open_fam_2 query app_key=${GK2}"* \
   && "$FB" == *"@5dive_open_fam_1 query app_key=${GK}"* && "$FB" != *5dive_key* ]] \
  && ok 'off: an invite on an app_key block hands app_key and keeps the earlier guest' || bad "sticky unbranded invite (rc=$rc $FB)"
printf '{"unbranded_links":"on"}\n' >"$BOX_CONFIG"
rr 1042 json rm fam; rr 1042 json rm old
# An app made before the setting, then the owner's private switch (route set
# public, then private: the path the app's private toggle takes).
rm -f "$BOX_CONFIG"
rr 1042 json add rt 3200; RK=$(_route_key rt)
RB=$(sed -n '/# 5dive-route:begin rt /,/# 5dive-route:end rt/p' "$CF")
[[ "$RB" == *"query 5dive_key=${RK}"* && "$RB" == *'my.5dive.ai'* ]] \
  && ok 'before the setting the app is written branded' || bad "pre-setting block ($RB)"
printf '{"unbranded_links":"on"}\n' >"$BOX_CONFIG"
rr 1042 json set rt public; rc=$?; rr 1042 json set rt private; rc2=$?
RB=$(sed -n '/# 5dive-route:begin rt /,/# 5dive-route:end rt/p' "$CF"); RK=$(_route_key rt)
[[ $rc == 0 && $rc2 == 0 && "$RK" =~ ^[0-9a-f]{32}$ && "$RB" == *"@5dive_open_rt query app_key=${RK}"* && "$RB" != *5dive_key* ]] \
  && ok 'the private switch after the setting writes an app_key link' || bad "private switch matcher (rc=$rc/$rc2 $RB)"
[[ "$RB" == *'Only its owner can open it'*'" 403'* && "$RB" != *'my.5dive.ai'* && "$RB" != *'Open 5dive'* ]] \
  && ok "the switched app's private page names no one" || bad "switched page ($RB)"
( ok(){ cli_ok "$@"; }; cmd_route ls --json ) >"$TMP/ls" 2>&1
jq -e --arg k "$RK" '[.. | objects | select(.name? == "rt")][0].open_url == ("https://rt.box.example.com/?app_key=" + $k)' "$TMP/ls" >/dev/null \
  && ok 'ls hands the switched app an app_key link' || bad "switched ls ($(cat "$TMP/ls"))"
printf '{"unbranded_links":"off"}\n' >"$BOX_CONFIG"
box_unbranded_links && bad 'unbranded-links=off is off' || ok 'unbranded-links=off is off'
printf '{"unbranded_links":"yes"}\n' >"$BOX_CONFIG"
box_unbranded_links && bad 'a hand-edited value is not on' || ok 'a hand-edited value is not on'
rr 1042 json rm rt; rm -f "$BOX_CONFIG"; unset BOX_CONFIG
# `5dive config unbranded-links=` stores, reports and clears it.
CFG9823=$(
  export BOX_CONFIG="$TMP/box9823c.json"
  for f in lib/state.sh lib/audit.sh cmd_box_config.sh; do source "$SRC/$f"; done
  require_root() { return 0; }; ok(){ cli_ok "$@"; }
  JSON_MODE=1 cmd_box_config 2>/dev/null | jq -r '"read=\(.data.unbranded_links)"'
  JSON_MODE=1 cmd_box_config unbranded-links=on 2>/dev/null >/dev/null; printf 'stored=%s\n' "$(jq -r .unbranded_links "$BOX_CONFIG")"
  JSON_MODE=1 cmd_box_config 2>/dev/null | jq -r '"reread=\(.data.unbranded_links)"'
  ( JSON_MODE=0 cmd_box_config unbranded-links=yes ) >/dev/null 2>&1; printf 'bad=%s\n' "$?"
  JSON_MODE=0 cmd_box_config unbranded-links=default >/dev/null 2>&1; printf 'cleared=%s\n' "$(jq -r '.unbranded_links // "absent"' "$BOX_CONFIG")"
  h=$(cmd_box_config --help 2>&1); grep -q 'unbranded-links=on|off|default' <<<"$h" && echo help=1
)
[[ "$CFG9823" == *'read=off'* && "$CFG9823" == *'stored=on'* && "$CFG9823" == *'reread=on'* \
   && "$CFG9823" =~ bad=[1-9] && "$CFG9823" == *'cleared=absent'* && "$CFG9823" == *'help=1'* ]] \
  && ok 'config unbranded-links=on|off|default stores, reports and clears it' || bad "config unbranded-links ($CFG9823)"
cmp -s "$CF" "$TMP/Caddyfile.orig" && ok 'unbranded arms leave the original file' || bad "unbranded rm ($(diff "$TMP/Caddyfile.orig" "$CF"))"
if [[ -e "$REG_SAVE" ]]; then mv "$REG_SAVE" "$REGISTRY"; else rm -f "$REGISTRY"; fi

# the REAL listener check, against a fake ss naming this shell's own pid
ss(){ printf 'LISTEN 0 511 127.0.0.1:3200 0.0.0.0:* users:(("node",pid=%s,fd=19))\n' "$$"; }
unset -f _route_port_owner_ok; source <(sed -n '/^_route_port_owner_ok() {/,/^}/p' "$SRC/cmd_route.sh")
_route_port_owner_ok 3200 "$(id -u)" && ok 'listener owned by the caller uid passes' || bad 'listener owned by caller'
_route_port_owner_ok 3200 99999 && bad 'listener owned by another uid is refused' || ok 'listener owned by another uid is refused'
ss(){ :; }
_route_port_owner_ok 3200 "$(id -u)" && bad 'no listener is refused' || ok 'no listener is refused'
unset -f ss

# the caller half pipes the operation to the exact-path primitive, nothing on argv
sudo(){ printf '%s\n' "$*" >"$TMP/sudo-argv"; tr '\0' '|' >"$TMP/sudo-stdin"; return 0; }
( cmd_route add app --port=3200 ) >/dev/null 2>&1 || true
if [[ $EUID -ne 0 ]]; then
  [[ "$(cat "$TMP/sudo-argv")" == '-n /usr/local/bin/5dive _route_do' && "$(cat "$TMP/sudo-stdin")" == 'text|add|app|3200|' ]] \
    && ok 'non-root route add crosses _route_do with the op on stdin' || bad "caller half ($(cat "$TMP/sudo-argv") / $(cat "$TMP/sudo-stdin"))"
  ( cmd_route add pub --port=3300 --public ) >/dev/null 2>&1 || true
  [[ "$(cat "$TMP/sudo-stdin")" == 'text|add|pub|3300|public|' ]] \
    && ok 'route add --public carries public as the fifth wire field' || bad "public caller half ($(cat "$TMP/sudo-stdin"))"
  ( cmd_route set files --private --title='My files' --json ) >/dev/null 2>&1 || true
  [[ "$(cat "$TMP/sudo-stdin")" == 'json|set|files|private|title=My files|' ]] \
    && ok 'route set carries its changes as wire fields' || bad "set caller half ($(cat "$TMP/sudo-stdin"))"
  : >"$TMP/sudo-stdin"
  ( cmd_route set files ) >/dev/null 2>&1 || true
  [[ ! -s "$TMP/sudo-stdin" ]] && ok 'route set with no change never reaches the root half' || bad "empty set crossed ($(cat "$TMP/sudo-stdin"))"
  ( cmd_pkg install jq ffmpeg --json ) >/dev/null 2>&1 || true
  [[ "$(cat "$TMP/sudo-argv")" == '-n /usr/local/bin/5dive _pkg_do' && "$(cat "$TMP/sudo-stdin")" == 'json|install|jq|ffmpeg|' ]] \
    && ok 'non-root pkg install crosses _pkg_do with the names on stdin' || bad "pkg caller half ($(cat "$TMP/sudo-argv") / $(cat "$TMP/sudo-stdin"))"
fi
unset -f sudo

# ── pkg: names only, install only ────────────────────────────────────────────
pneg(){ local label="$1"; shift; ( cmd_pkg "$@" ) >"$TMP/out" 2>&1 && bad "pkg refused: $label" || ok "pkg refused: $label"; }
pneg 'a flag'                install --allow-unauthenticated jq
pneg 'an apt -o option'      install -o APT::Get::AllowUnauthenticated=1 jq
pneg 'a .deb path'           install /tmp/evil.deb
pneg 'a version pin'         install jq=1.6
pneg 'a release selector'    install jq/noble
pneg 'a URL'                 install http://x/y.deb
pneg 'remove'                remove jq
pneg 'purge'                 purge jq
pneg 'nothing to install'    install
APT_LOG="$TMP/apt.log"
cat >"$TMP/apt-get" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$APT_LOG"
printf 'DEBIAN_FRONTEND=%s NEEDRESTART_SUSPEND=%s\n' "\${DEBIAN_FRONTEND:-}" "\${NEEDRESTART_SUSPEND:-}" >>"$APT_LOG"
case "\$*" in
  *missingpkg*) [[ -f "$TMP/updated" ]] || { echo "E: Unable to locate package missingpkg"; exit 100; } ;;
  *conflicting*) echo "E: Packages need to be removed but remove is disabled."; exit 100 ;;
esac
[[ "\$1" == update ]] && touch "$TMP/updated"
exit 0
EOF
chmod +x "$TMP/apt-get"; export PKG_APT_GET="$TMP/apt-get"
# apt-cache stub: `pkgnames -- <prefix>` over a fixed list, prefix-matched like
# the real one; missingpkg exists only once the lists are updated.
cat >"$TMP/apt-cache" <<EOF
#!/usr/bin/env bash
[[ "\$1" == pkgnames && "\$2" == -- ]] || exit 100
names="jq jqp g++ conflicting x11-apps x11-utils openssh-server"
[[ -f "$TMP/updated" ]] && names="\$names missingpkg"
for n in \$names; do [[ "\$n" == "\$3"* ]] && echo "\$n"; done
exit 0
EOF
chmod +x "$TMP/apt-cache"; export PKG_APT_CACHE="$TMP/apt-cache"
pr(){ local uid="$1"; shift; : >"$APT_LOG"
  ( ok(){ cli_ok "$@"; }; export SUDO_UID="$uid"; printf '%s\0' "$@" | cmd_pkg_delegated ) >"$TMP/out" 2>&1; }
pr 1042 json install jq; rc=$?
L1=$(head -1 "$APT_LOG")
[[ $rc == 0 && "$L1" == 'install -y -q --no-install-recommends --no-remove '*' -- jq' ]] \
  && ok 'pkg install jq runs apt-get install --no-install-recommends --no-remove -- jq' || bad "apt argv ($L1; $(cat "$TMP/out"))"
grep -q 'DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1' "$APT_LOG" && ok 'non-interactive, needrestart suspended' || bad 'apt env'
grep -q 'AUDIT _pkg_do install ok 0 -- by=olivia jq' "$TMP/audit" && ok 'install audited root-side under the seat' || bad 'install audited'
pr 1042 json install missingpkg; rc=$?
[[ $rc == 0 ]] && grep -q '^update ' "$APT_LOG" && ok 'stale lists: one apt-get update, then the install succeeds' || bad "stale-list retry ($(cat "$TMP/out"))"
rm -f "$TMP/updated"
pr 1042 json install conflicting; rc=$?
[[ $rc != 0 ]] && grep -q 'would remove other packages' "$TMP/out" && ok 'an install that would remove a package aborts and says so' || bad "no-remove ($(cat "$TMP/out"))"
pkgneg(){ local label="$1"; shift; pr "$@"; local r=$?
  [[ $r != 0 && ! -s "$APT_LOG" ]] && ok "_pkg_do refused before apt: $label" || bad "_pkg_do refused: $label (rc=$r)"; }
pkgneg 'op remove'          1042 json remove jq
pkgneg 'flag-shaped name'   1042 json install --reinstall
pkgneg 'path-shaped name'   1042 json install ./x.deb
pkgneg 'no package'         1042 json install
pkgneg 'bad output mode'    1042 yaml install jq
# apt-get reads a name with no exact match as a REGEX: 'x11-.+' would install
# every x11-* package (708 on a real box). Only an exact package name reaches it.
nonexact(){ local label="$1"; shift; pr 1042 json install "$@"; local r=$?
  [[ $r != 0 ]] && ! grep -q '^install ' "$APT_LOG" && grep -q 'no package is named exactly' "$TMP/out" \
    && ok "pkg refused, no install ran: $label" || bad "pkg non-exact: $label (rc=$r; $(cat "$TMP/out"))"
  rm -f "$TMP/updated"; }
nonexact "regex 'x11-.+'"            'x11-.+'
nonexact "regex 'o.+'"               'o.+'
nonexact "a prefix of a real package" 'openssh'
nonexact "regex 'jq.'"              'jq.'
nonexact 'one regex among exact names' jq 'x11-.+'
grep -q 'AUDIT _pkg_do install refused' "$TMP/audit" && ok 'a non-exact name is audited as refused' || bad 'non-exact audited'
pr 1042 json install g++; rc=$?
[[ $rc == 0 ]] && grep -q -- '-- g++$' "$APT_LOG" && ok "an exact name with regex characters (g++) still installs" || bad "g++ ($(cat "$TMP/out"))"
# The same refusal against the REAL apt-cache, where the box has one.
if command -v apt-cache >/dev/null 2>&1; then
  PKG_APT_CACHE=apt-cache; nonexact "regex 'x11-.+' (real apt-cache)" 'x11-.+'; PKG_APT_CACHE="$TMP/apt-cache"
fi
# Under sudo the root half ignores its test seams: env_reset strips them today,
# and nothing here depends on that.
v=$( export SUDO_UID=1042 PKG_APT_GET=/tmp/evil PKG_APT_CACHE=/tmp/evil; _pkg_trust_env 0; printf '%s %s' "$PKG_APT_GET" "$PKG_APT_CACHE" )
[[ "$v" == 'apt-get apt-cache' ]] && ok 'root under sudo ignores PKG_APT_GET / PKG_APT_CACHE from the env' || bad "pkg seams under sudo ($v)"
v=$( export SUDO_UID=1042 ROUTE_RELOAD_CMD='touch /tmp/pwn' ROUTE_CADDYFILE=/tmp/cf ROUTE_CADDY_BIN=/tmp/evil; _route_trust_env 0
  printf '%s|%s|%s' "${ROUTE_RELOAD_CMD-unset}" "$ROUTE_CADDYFILE" "$ROUTE_CADDY_BIN" )
[[ "$v" == 'unset|/etc/caddy/Caddyfile|caddy' ]] && ok 'root under sudo ignores ROUTE_RELOAD_CMD and the ROUTE_* paths' || bad "route seams under sudo ($v)"
v=$( export SUDO_UID=1042 PKG_APT_GET=/x/apt-get; _pkg_trust_env 1007; printf '%s' "$PKG_APT_GET" )
[[ "$v" == /x/apt-get ]] && ok 'a non-root run keeps the seams (the harness itself)' || bad "seams off root ($v)"

# ── hire-link ────────────────────────────────────────────────────────────────
_tg_app_api(){ printf 'https://api.example.com'; }
_tg_app_env_file(){ printf '%s' "$TMP/connectord.env"; }
printf 'CONNECTORD_TOKEN=tok\n' >"$TMP/connectord.env"
_marketplace_index(){ printf '{"packs":[{"slug":"marcus"},{"slug":"olivia"}]}'; }
HL_CODE=200; HL_BODY='{"channel":"miniapp","url":"https://t.me/FiveDiveBot?startapp=agent-marcus"}'
# DIVE-9677: the stub drains its stdin. _hire_link_call pipes the auth header
# into curl under the harness's pipefail; a stub that never reads it lets the
# printf take SIGPIPE when it writes after the stub has exited, and the call
# reads as no answer (~1 call in 75; it reddened partner box on main 17a304d3).
curl(){ cat >/dev/null; printf '%s\n%s' "$HL_BODY" "$HL_CODE"; }
hl(){ ( ok(){ cli_ok "$@"; }; cmd_hire_link "$@" ) >"$TMP/out" 2>&1; }
hl marcus; rc=$?
[[ $rc == 0 && "$(cat "$TMP/out")" == 'https://t.me/FiveDiveBot?startapp=agent-marcus' ]] \
  && ok 'hire-link marcus prints the startapp link (Telegram owner)' || bad "hire-link miniapp ($(cat "$TMP/out"))"
HL_BODY='{"channel":"web","url":"https://5dive.example/dashboard/agents/new"}'
hl marcus --json; grep -qF '"status":"ready"' "$TMP/out" && grep -qF '"channel":"web"' "$TMP/out" \
  && ok 'a web owner still gets the dashboard link from an API that has not moved' || bad "hire-link web ($(cat "$TMP/out"))"
# DIVE-9895: the classic dashboard is retiring; a web owner hires on the app's own page.
HL_BODY='{"channel":"web","url":"https://my.5dive.ai/hire/marcus"}'
hl marcus; rc=$?
[[ $rc == 0 && "$(cat "$TMP/out")" == 'https://my.5dive.ai/hire/marcus' ]] \
  && ok "a web owner gets the app's hire page for that agent (DIVE-9895)" || bad "hire-link app ($(cat "$TMP/out"))"
HL_BODY='{"channel":"web","url":"https://my.5dive.ai/hire/olivia"}'
hl marcus --json; grep -qF '"status":"error"' "$TMP/out" && ok "the app's page for a different agent is not passed on" || bad "mismatched app link ($(cat "$TMP/out"))"
for u in 'https://evil.example/hire/marcus' 'http://my.5dive.ai/hire/marcus' 'https://my.5dive.ai.evil.example/hire/marcus' 'https://my.5dive.ai/hire/marcus?x=1' 'https://my.5dive.ai/hire/marcus/'; do
  HL_BODY=$(jq -nc --arg u "$u" '{channel:"web",url:$u}')
  hl marcus --json; grep -qF '"status":"error"' "$TMP/out" && ok "an off-app web link is not passed on ($u)" || bad "foreign web link $u ($(cat "$TMP/out"))"
done
HL_BODY='{"channel":"miniapp","url":"https://my.5dive.ai/hire/marcus"}'
hl marcus --json; grep -qF '"status":"error"' "$TMP/out" && ok "the app's page under channel miniapp is not passed on" || bad "app link as miniapp ($(cat "$TMP/out"))"
# DIVE-10622: a Market Publishers buyer hires in MP's own app; the CLI asks with brand:true and passes on
# that app's page, and only the listed app hosts.
HL_BODY='{"channel":"web","url":"https://live.marketpublishers.com/hire/marcus"}'
hl marcus; rc=$?
[[ $rc == 0 && "$(cat "$TMP/out")" == 'https://live.marketpublishers.com/hire/marcus' ]] \
  && ok "an MP buyer gets MP's own app hire page (DIVE-10622)" || bad "hire-link mp app ($(cat "$TMP/out"))"
for u in 'https://live.marketpublishers.com/hire/olivia' 'http://live.marketpublishers.com/hire/marcus' 'https://live.marketpublishers.com.evil.example/hire/marcus' 'https://evil.live.marketpublishers.com/hire/marcus' 'https://marketpublishers.com/hire/marcus' 'https://live.marketpublishers.com/hire/marcus?x=1'; do
  HL_BODY=$(jq -nc --arg u "$u" '{channel:"web",url:$u}')
  hl marcus --json; grep -qF '"status":"error"' "$TMP/out" && ok "an off-list partner-app link is not passed on ($u)" || bad "foreign mp link $u ($(cat "$TMP/out"))"
done
HL_BODY='{"channel":"miniapp","url":"https://live.marketpublishers.com/hire/marcus"}'
hl marcus --json; grep -qF '"status":"error"' "$TMP/out" && ok "MP's page under channel miniapp is not passed on" || bad "mp link as miniapp ($(cat "$TMP/out"))"
# The request says it takes the account's own app (brand:true) alongside web:"app".
curl(){ cat >/dev/null; printf '%s\n' "$@" >"$TMP/curl-args"; printf '%s\n%s' "$HL_BODY" "$HL_CODE"; }
HL_BODY='{"channel":"web","url":"https://my.5dive.ai/hire/marcus"}'
hl marcus
grep -F -- '"brand":true' "$TMP/curl-args" >/dev/null && grep -F -- '"web":"app"' "$TMP/curl-args" >/dev/null \
  && ok 'hire-link asks with web:"app" and brand:true (DIVE-10622)' || bad "hire-link request body ($(cat "$TMP/curl-args"))"
curl(){ cat >/dev/null; printf '%s\n%s' "$HL_BODY" "$HL_CODE"; }
HL_BODY='{"channel":"miniapp","url":"https://t.me/FiveDiveBot?startapp=agent-olivia"}'
hl marcus --json; grep -qF '"status":"error"' "$TMP/out" && ok 'a link for a different agent is not passed on' || bad "mismatched link ($(cat "$TMP/out"))"
HL_BODY='{"channel":"miniapp","url":"https://evil.example/?startapp=agent-marcus"}'
hl marcus --json; grep -qF '"status":"error"' "$TMP/out" && ok 'a link off t.me is not passed on' || bad "foreign link ($(cat "$TMP/out"))"
HL_CODE=403; HL_BODY='{"error":"partner_box"}'
hl marcus --json; grep -qF '"status":"partner_box"' "$TMP/out" && ok 'a partner box is told to hire in the partner app' || bad 'partner box'
HL_CODE=200
# The prose is the text answer (--json carries the status); the old arm grepped
# 'custom' and matched the slug itself.
hl mycustombot --json; grep -qF '"status":"not_catalogue"' "$TMP/out" \
  && hl mycustombot && grep -qF 'hire-link --create' "$TMP/out" && ! grep -qiE 'web|dashboard' "$TMP/out" \
  && ok 'a non-catalogue slug names --create, never the web dashboard (DIVE-5722)' || bad "not catalogue ($(cat "$TMP/out"))"
( cmd_hire_link 'a/b' ) >/dev/null 2>&1 && bad 'a malformed slug is refused' || ok 'a malformed slug is refused'

# ── DIVE-5722: a lead makes a custom agent from chat ─────────────────────────
# The API answers by path; every call is logged (method, path, body) and the
# token must arrive on curl's stdin config, never argv.
CID=abcdef123456
CA_CODE=201
CA_BODY='{"id":"abcdef123456","pack":"custom-abcdef123456","name":"Ivy","role":"Accounts manager","skills":["follow-up-ladder","copywriting"],"cardUrl":"https://api.example.com/custom-agent/abcdef123456/card.svg?v=0123456789"}'
LK_CODE=200; LK_BODY='{"channel":"miniapp","url":"https://t.me/FiveDiveBot?startapp=agent-custom-abcdef123456"}'
HR_CODE=202; HR_BODY='{"state":"hiring"}'
POLLS=('{"state":"hiring"}' '{"state":"hired","name":"ivy"}')
curl(){
  local a method=POST url="" data="" cfg
  cfg=$(cat)
  while (( $# )); do case "$1" in -X) method="$2"; shift ;; --data-binary) data="$2"; shift ;; https://*) url="$1" ;; esac; shift; done
  [[ "$cfg" == *'Bearer tok'* ]] || { printf 'NO-TOKEN %s\n' "$url" >>"$TMP/calls"; }
  printf '%s %s %s\n' "$method" "${url#https://api.example.com}" "$data" >>"$TMP/calls"
  case "$method ${url#https://api.example.com}" in
    "POST /server/custom-agents") printf '%s\n%s' "$CA_BODY" "$CA_CODE" ;;
    "POST /server/telegram/hire-link") printf '%s\n%s' "$LK_BODY" "$LK_CODE" ;;
    "POST /server/custom-agents/$CID/hire") printf '%s\n%s' "$HR_BODY" "$HR_CODE" ;;
    "GET /server/custom-agents/$CID/hire")
      local n; n=$(grep -c "^GET " "$TMP/calls"); local i=$(( n - 1 ))
      (( i < ${#POLLS[@]} )) || i=$(( ${#POLLS[@]} - 1 ))
      printf '%s\n%s' "${POLLS[$i]}" "${POLL_CODE:-200}" ;;
    *) printf 'nope\n404' ;;
  esac
}
export HIRE_LINK_POLL_S=0
hlc(){ : >"$TMP/calls"; hl "$@"; }

hlc --create --name='Ivy Chase' '--description=Chases unpaid invoices, politely, every week.'
OUT=$(cat "$TMP/out")
[[ "$OUT" == *'Draft: Ivy — Accounts manager'* && "$OUT" == *'Skills: follow-up-ladder, copywriting'* \
   && "$OUT" == *'Card: https://t.me/FiveDiveBot?startapp=agent-custom-abcdef123456'* ]] \
  && ok '--create prints the draft: name, role, the skills picked for it, and its card link' || bad "create draft ($OUT)"
# DIVE-5974 (lodar: "lead agent should hire by himself if human asks"): the
# owner's ask is the go-ahead, so admin is told to hire now and then tell them,
# never to wait for a yes; standard still shows the card for the owner's tap.
[[ "$OUT" == *'Nothing is hired yet'* && "$OUT" == *'Standard-tier: show your owner this draft and the card; they tap Hire on it.'* \
   && "$OUT" == *"Admin-tier: your owner's ask is the go-ahead, so run 5dive hire-link custom-abcdef123456 --hire now, then tell them who you hired."* ]] \
  && ok '--create tells admin to hire now and tell the owner, and standard to send the card' || bad "create next ($OUT)"
grep -qiE 'their yes|clear yes|not a yes' <<<"$OUT" && bad '--create never tells admin to wait for a yes' "$OUT" \
  || ok '--create never tells admin to wait for a yes'

grep -qxF 'POST /server/custom-agents {"name":"Ivy Chase","description":"Chases unpaid invoices, politely, every week."}' "$TMP/calls" \
  && ok '--create sends the name and the need as written, to the Mini App create' || bad "create body ($(cat "$TMP/calls"))"
grep -qxF 'POST /server/telegram/hire-link {"slug":"custom-abcdef123456","web":"app","brand":true}' "$TMP/calls" \
  && ok 'the card link is the hire-link of custom-<id>, and says it takes the app page and its own app (DIVE-9895, DIVE-10622)' || bad "card lookup ($(cat "$TMP/calls"))"
grep -qE '/hire( |$)' "$TMP/calls" && bad '--create hires nothing' "$(cat "$TMP/calls")" || ok '--create hires nothing'
grep -q 'NO-TOKEN' "$TMP/calls" && bad 'every call carries the box token on stdin' || ok 'every call carries the box token on stdin'
grep -qE 'skills' <(grep '^POST /server/custom-agents ' "$TMP/calls") \
  && bad 'the agent never sends skills of its own' || ok 'the agent never sends skills of its own'

hlc --create --name=Ivy '--description=Chases unpaid invoices, politely.' --json
jq -e '.data.status == "made" and .data.slug == "custom-abcdef123456" and .data.role == "Accounts manager"
       and (.data.skills | length) == 2 and .data.channel == "miniapp"
       and (.data.url | endswith("startapp=agent-custom-abcdef123456"))' "$TMP/out" >/dev/null \
  && ok '--create --json: status made, the slug, role, skills and card link' || bad "create json ($(cat "$TMP/out"))"

LK_CODE=409; LK_BODY='{"error":"no_hire_card"}'
hlc --create --name=Ivy '--description=Chases unpaid invoices, politely.'
OUT=$(cat "$TMP/out")
[[ "$OUT" == *'Card: none (your owner signs in to 5dive on the web'* && "$OUT" == *'--hire now'* && "$OUT" != *'they tap'* ]] \
  && ok 'a web owner gets the draft with no card, and the admin route' || bad "web owner draft ($OUT)"
LK_CODE=200; LK_BODY='{"channel":"miniapp","url":"https://t.me/FiveDiveBot?startapp=agent-custom-zzzzzz999999"}'
hlc --create --name=Ivy '--description=Chases unpaid invoices, politely.'
[[ "$(cat "$TMP/out")" == *'Card: none'* ]] && ok 'a card link for another agent is not passed on' || bad "foreign card ($(cat "$TMP/out"))"
LK_BODY='{"channel":"web","url":"https://5dive.example/dashboard/agents/new"}'
hlc --create --name=Ivy '--description=Chases unpaid invoices, politely.'
[[ "$(cat "$TMP/out")" == *'Card: none'* ]] && ok 'a made agent is never sent to the web dashboard' || bad "web dashboard card ($(cat "$TMP/out"))"
# DIVE-9895: should the API ever send a made agent's own app page, it is its card.
LK_BODY='{"channel":"web","url":"https://my.5dive.ai/hire/custom-abcdef123456"}'
hlc --create --name=Ivy '--description=Chases unpaid invoices, politely.'
[[ "$(cat "$TMP/out")" == *'Card: https://my.5dive.ai/hire/custom-abcdef123456'* ]] \
  && ok "a made agent's own app page is its card" || bad "app card ($(cat "$TMP/out"))"
LK_BODY='{"channel":"miniapp","url":"https://t.me/FiveDiveBot?startapp=agent-custom-abcdef123456"}'

CA_CODE=400; CA_BODY='{"error":"invalid_description"}'
hlc --create --name=Ivy --description=short --json
jq -e '.data.status == "invalid" and .data.error == "invalid_description"' "$TMP/out" >/dev/null \
  && ok "the API's refusal of the words comes back as invalid, with the reason" || bad "invalid ($(cat "$TMP/out"))"
CA_CODE=429; CA_BODY='{"error":"Too many requests"}'
hlc --create --name=Ivy '--description=Chases unpaid invoices, politely.' --json
jq -e '.data.status == "limit"' "$TMP/out" >/dev/null && ok "the owner's spent day reads as limit" || bad "limit ($(cat "$TMP/out"))"
CA_CODE=403; CA_BODY='{"error":"partner_box"}'
hlc --create --name=Ivy '--description=Chases unpaid invoices, politely.' --json
jq -e '.data.status == "partner_box"' "$TMP/out" >/dev/null && ok 'a partner box makes nothing from chat' || bad "partner create ($(cat "$TMP/out"))"
CA_CODE=201; CA_BODY='{"id":"../../etc","name":"x"}'
hlc --create --name=Ivy '--description=Chases unpaid invoices, politely.' --json
jq -e '.data.status == "error"' "$TMP/out" >/dev/null && ! grep -q 'hire-link {"slug"' "$TMP/calls" \
  && ok 'an answer without a well-formed id is an error, and nothing is looked up by it' || bad "bad id ($(cat "$TMP/out"))"
CA_BODY='{"id":"abcdef123456","pack":"custom-abcdef123456","name":"Ivy","role":"Accounts manager","skills":["follow-up-ladder"],"cardUrl":"https://api.example.com/c.svg"}'
for args in "--create" "--create custom-abcdef123456 --name=a --description=bbbbbbbbbbb" "--create --name=a --description=bbbbbbbbbbbb --hire" "marcus --name=x"; do
  # shellcheck disable=SC2086
  ( cmd_hire_link $args ) >/dev/null 2>&1 && bad "usage refused: $args" || ok "usage refused: $args"
done

hlc custom-abcdef123456
[[ "$(cat "$TMP/out")" == 'https://t.me/FiveDiveBot?startapp=agent-custom-abcdef123456' ]] && ! grep -q '^GET\|/hire ' "$TMP/calls" \
  && ok 'hire-link custom-<id> prints its card link, skipping the catalogue' || bad "custom link ($(cat "$TMP/out"))"
LK_CODE=404; LK_BODY='{"error":"not_found"}'
hlc custom-abcdef123456 --json
jq -e '.data.status == "not_found"' "$TMP/out" >/dev/null && ok "another owner's made agent is not_found" || bad "custom 404 ($(cat "$TMP/out"))"
LK_CODE=200; LK_BODY='{"channel":"miniapp","url":"https://t.me/FiveDiveBot?startapp=agent-custom-abcdef123456"}'

# --hire: the Mini App's Hire, only for an admin-tier seat. `id -un` and the
# registry are stubbed; under root (CI) the asker is SUDO_USER.
hlh(){ local tier="$1"; shift; : >"$TMP/calls"
  ( ok(){ cli_ok "$@"; }; id(){ printf 'agent-lead\n'; }; export SUDO_USER=agent-lead
    actor_registry_agent(){ ACTOR_AGENT=lead; ACTOR_TIER="$tier"; }
    cmd_hire_link "$@" ) >"$TMP/out" 2>&1; }
hlh admin custom-abcdef123456 --hire
[[ "$(cat "$TMP/out")" == 'Hired: ivy is on the team.'* ]] \
  && grep -qxF "POST /server/custom-agents/$CID/hire " "$TMP/calls" && [[ $(grep -c "^GET /server/custom-agents/$CID/hire" "$TMP/calls") == 2 ]] \
  && ok 'admin --hire hires, waiting through the import the way the Mini App polls' || bad "admin hire ($(cat "$TMP/out") | $(cat "$TMP/calls"))"
hlh beyond-admin custom-abcdef123456 --hire --json
jq -e '.data.status == "hired" and .data.name == "ivy"' "$TMP/out" >/dev/null && ok 'beyond-admin hires too (--json)' || bad "beyond-admin ($(cat "$TMP/out"))"
for t in standard unknown:no-tier unknown:registry-unreadable; do
  hlh "$t" custom-abcdef123456 --hire --json
  jq -e '.data.status == "tier"' "$TMP/out" >/dev/null && [[ ! -s "$TMP/calls" ]] \
    && ok "a $t seat is refused --hire before any call, and told to send the card" || bad "tier $t ($(cat "$TMP/out") | $(cat "$TMP/calls"))"
done
( ok(){ cli_ok "$@"; }; id(){ printf 'agent-temp\n'; }; export SUDO_USER=agent-temp
  actor_registry_agent(){ ACTOR_AGENT=""; ACTOR_TIER=unknown:unregistered; }
  : >"$TMP/calls"; cmd_hire_link custom-abcdef123456 --hire --json ) >"$TMP/out" 2>&1
jq -e '.data.status == "tier"' "$TMP/out" >/dev/null && ok 'an unregistered agent-* name is not trusted with a hire' || bad "unregistered agent ($(cat "$TMP/out"))"
( cmd_hire_link marcus --hire ) >/dev/null 2>&1 && bad '--hire on a catalogue slug is refused (agent import hires those)' \
  || ok '--hire on a catalogue slug is refused (agent import hires those)'
POLLS=('{"state":"hiring"}'); HIRE_LINK_WAIT_S=0 hlh admin custom-abcdef123456 --hire --json
jq -e '.data.status == "hiring"' "$TMP/out" >/dev/null && ok 'a hire still importing when the wait ends says hiring, run it again' || bad "hiring ($(cat "$TMP/out"))"
POLLS=('{"state":"failed","error":"import_failed","message":"pack rejected"}'); POLL_CODE=502
hlh admin custom-abcdef123456 --hire --json
jq -e '.data.status == "error" and (.data.message | contains("pack rejected"))' "$TMP/out" >/dev/null \
  && ok "the box's refusal reaches the agent" || bad "hire failed ($(cat "$TMP/out"))"
POLL_CODE=200; HR_CODE=200; HR_BODY='{"state":"hired","name":"ivy"}'
hlh admin custom-abcdef123456 --hire
[[ "$(cat "$TMP/out")" == 'Hired: ivy'* ]] && ! grep -q '^GET' "$TMP/calls" && ok 'an already hired agent answers its name with no wait' || bad "already hired ($(cat "$TMP/out"))"
HR_CODE=404; HR_BODY='{"error":"not found"}'
hlh admin custom-abcdef123456 --hire --json
jq -e '.data.status == "not_found"' "$TMP/out" >/dev/null && ok "--hire of another owner's agent is not_found" || bad "hire 404 ($(cat "$TMP/out"))"
unset -f curl

# ── the tool-env shim: user-level installs with no sudo ──────────────────────
SHIM=$(sed -n "/cat > \"\$_te_tmp\" <<'TOOLENV'/,/^TOOLENV\$/p" install.sh | sed '1d;$d')
printf '%s\n' "$SHIM" >"$TMP/tool-env.sh"
H="$TMP/home"; mkdir -p "$H"
OUT=$(env -i HOME="$H" PATH=/usr/bin:/bin bash -c ". '$TMP/tool-env.sh'; printf '%s|%s|%s' \"\$NPM_CONFIG_PREFIX\" \"\$PIP_BREAK_SYSTEM_PACKAGES\" \"\$PATH\"")
if [[ $EUID -ne 0 ]]; then
  [[ "$OUT" == "$H/.local|1|$H/.local/bin:/usr/bin:/bin" ]] && ok 'a seat gets npm prefix ~/.local, pip --user allowed, ~/.local/bin on PATH' || bad "shim env ($OUT)"
  mkdir -p "$H/.nvm"; echo x >"$H/.nvm/nvm.sh"
  OUT=$(env -i HOME="$H" PATH=/usr/bin:/bin bash -c ". '$TMP/tool-env.sh'; printf '%s' \"\${NPM_CONFIG_PREFIX:-unset}\"")
  [[ "$OUT" == unset ]] && ok 'an nvm seat keeps its own npm prefix' || bad "nvm seat ($OUT)"
fi
ERR=$(env -i HOME="$H" PATH=/usr/bin:/bin bash -c ". '$TMP/tool-env.sh'" 2>&1)
[[ -z "$ERR" ]] && ok 'the shim stays silent' || bad "shim noise ($ERR)"

# ── the instructions every seat on a 5dive-built box loads ───────────────────
# Rendered the way a 5dive-built box gets it: the API writes the file, then
# install.sh's own sync_managed_block puts the block in. The CLI header above
# the blocks never reaches such a box, so every rule here must live IN the block.
eval "$(sed -n '/^sync_managed_block()/,/^}$/p' install.sh)"
LIVE="$TMP/box-CLAUDE.md"
printf '# Your machine\n\n- `claude` has full sudo; other agents work without root.\n' >"$LIVE"
sync_managed_block "$LIVE" prompts/projects-CLAUDE.md 5dive:hired-agents
BLOCK=$(sed -n '/<!-- 5dive:hired-agents:begin/,/<!-- 5dive:hired-agents:end/p' "$LIVE")
# DIVE-5823: on exact-swallow an admin lead told "I need someone to chase unpaid
# invoices" imported a catalogue pack on the need alone. The owner's ask is the
# go-ahead, but a need is not a yes to a pack the lead picked: the market line
# itself says the hire waits for it (the custom path's --create output already did).
for want in 'Standard-tier never creates agents' 'Standard-tier: send `5dive hire-link <slug>`' \
            '5dive pkg install' '5dive route add <name> --port=<port>' 'Standard-tier: ask your lead, `5dive agent send <lead>' 'npm i -g' \
            '**Blank teammates**, admin: `sudo 5dive agent create' '--type=claude|codex|grok|antigravity' \
            "(uses the box's sign-in)" '**`5dive market` hires**, admin:' \
            "its Telegram bot: your human's Connect tap (Mini App, Team)" \
            '**None fits:** `5dive hire-link --create --name=<Name> --description=<need>`'; do
  [[ "$BLOCK" == *"$want"* ]] && ok "hired-agents block says: $want" || bad "hired-agents block says: $want"
done

# DIVE-5449 (lodar: "if user ask something do it ... that logic should apply to
# all"): the owner's ask is the authorisation. One general line says so, and it
# reaches the box.
GENERAL="- **Your owner's ask IS the go-ahead:** do what your tier can, no link/tap/gate; else say why, then the Standard-tier route. **Hires too:** hire your pick, tell them who (\"fire <name>\" undoes it); one needing a plan upgrade waits for a yes."
grep -qxF -- "$GENERAL" "$LIVE" && ok 'the rendered box file carries the general owner-ask line' \
  || bad 'the rendered box file carries the general owner-ask line' "no '$GENERAL'"
# DIVE-5974 reverses DIVE-5722/5823/5824's yes rule (lodar: "no need for
# unnecessary human gate to confirm what human already asked for"). A hire rides
# the go-ahead, graded INSIDE the go-ahead line (DIVE-5824: a general line beats a
# specific rule under it). The only wait left is money: a plan upgrade.
GOLINE=$(grep -F "**Your owner's ask IS the go-ahead:**" "$LIVE")
for want in '**Hires too:** hire your pick' 'tell them who' '"fire <name>" undoes it' 'one needing a plan upgrade waits for a yes'; do
  [[ "$GOLINE" == *"$want"* ]] && ok "the go-ahead line covers a hire: $want" \
    || bad "the go-ahead line covers a hire: $want" "$GOLINE"
done
# Negative control: no hire exception survives anywhere in the block (the 10-09
# "Except a hire: wait for their yes" line, or a need/grant "is not a yes").
if grep -niE 'except a hire|their yes|clear yes|not a yes|is not one' <<<"$BLOCK" >"$TMP/yes"; then
  bad 'no hire waits for a yes beyond the plan-upgrade case' "$(head -2 "$TMP/yes")"
else ok 'no hire waits for a yes beyond the plan-upgrade case'; fi
# Negative control: the block as an ADMIN seat reads it. Every standard-tier
# route is written "Standard-tier…" and runs to the end of its bullet, so cut
# those; what is left is what admin is told to do. It must not bounce an owner's
# ask with a link, a tap, a gate or a hand-off for work admin runs itself. The one
# tap left is a real limit, not a guardrail: the new agent's Telegram bot is made
# by the owner's own Telegram account (Connect), which no seat holds.
# DIVE-5722: the verb's own name (`5dive hire-link --create …`) is cut too: running
# it is not answering the owner with a link, and what it prints is graded above.
ADMIN=$(grep '^- ' <<<"$BLOCK" | grep -vxF -- "$GENERAL" | sed 's/Standard-tier.*$//' \
        | sed "s/its Telegram bot: your human's Connect tap (Mini App, Team)//" | sed 's/`5dive hire-link --create [^`]*`//')
if grep -niE 'link|tap|gate|approv|sysadmin|task add|your lead|ask (an|your)|send your human' <<<"$ADMIN" >"$TMP/bounce"; then
  bad 'an admin seat is never told to answer its owner with a link, tap or hand-off' "$(head -3 "$TMP/bounce")"
else ok 'an admin seat is never told to answer its owner with a link, tap or hand-off'; fi
for want in 'sudo 5dive agent import <slug>' 'sudo 5dive agent create <name>' '**Root**, admin: `sudo 5dive`.'; do
  [[ "$ADMIN" == *"$want"* ]] && ok "admin reads: $want" || bad "admin reads: $want"
done

# DIVE-5449: an admin seat hires a catalogue pack itself, with the Mini App's own
# argv (5dive-frontend hireCalls: agent import <slug> --as= --isolation= and the
# owner's signed-in account). Olivia refused, citing billing: there is none on a
# box that is up, so the block names none.
grep -qiE 'bill|pay|stars|charge|cost' <<<"$BLOCK" \
  && bad "the hired-agents block names no billing ($(grep -oiE 'bill|pay|stars|charge|cost' <<<"$BLOCK" | head -1))" \
  || ok 'the hired-agents block names no billing'
HIRE=$(grep -F '**`5dive market` hires**' <<<"$BLOCK" | grep -oE '`sudo 5dive agent import [^`]*`' | tr -d '`')
[[ "$HIRE" == 'sudo 5dive agent import <slug> --as=<name> --auth-profile=<5dive account list>' ]] \
  && ok 'the admin hire is one exact sudo agent import line' || bad "admin hire verb ($HIRE)"
CAT=$(grep -F '**`5dive market` hires**' <<<"$BLOCK")
# DIVE-7143: the box's by-role default makes a lone import admin, so the line
# passes no tier (a hand-picked one would undo the rule) and says what comes up.
grep -qF -- '--isolation' <<<"$CAT" \
  && bad 'the admin hire passes no --isolation (the by-role default decides)' || ok 'the admin hire passes no --isolation (the by-role default decides)'
grep -qF '(a lone hire comes up admin)' <<<"$CAT" \
  && ok 'the admin hire says a lone hire comes up admin' || bad 'the admin hire says a lone hire comes up admin'
# Drive the REAL cmd_import with that line (placeholders filled the way an agent
# fills them) up to cmd_create, which records its argv and stops: nothing is made.
L=${HIRE#sudo 5dive agent import }; L=${L//<slug>/dario}; L=${L//<name>/dario}
L=${L//<5dive account list>/mark}
read -r -a HARGV <<<"$L"
imp(){ ( source "$SRC/cmd_pack.sh"; set +e
  printf '%s\n' '{"packFormat":1,"agentName":"dario","config":{"type":"claude"},"includes":{"memory":false}}' >"$TMP/m.json"
  : >"$TMP/dario.tar.gz"
  require_root(){ :; }; registry_read(){ printf '{"agents":{}}\n'; }; _agents_md_is(){ return 1; }
  _marketplace_fetch_pack(){ [[ "$1" == dario ]] && printf '%s' "$TMP/dario.tar.gz"; }
  _pack_safe_extract(){ cp "$TMP/m.json" "$2/manifest.json"; }
  _pack_harness_targets(){ printf 'claude\n'; }; _pack_targets_declared(){ return 1; }
  _pack_disclosure_json(){ printf '{}\n'; }; _pack_disclosure_print(){ :; }; _pack_rename_persona(){ :; }
  resolve_model_alias(){ printf '%s' "$1"; }; is_known_type(){ [[ "$1" == claude ]]; }; step(){ :; }
  cmd_create(){ printf '%s\n' "$@" >"$TMP/create.argv"; return 1; }
  cmd_import "$@" ) >/dev/null 2>&1; }
rm -f "$TMP/create.argv"; imp "${HARGV[@]}" --isolation=admin
A=$(tr '\n' ' ' <"$TMP/create.argv" 2>/dev/null)
[[ "$A" == 'dario --type=claude '* && " $A" == *' --isolation=admin '* && " $A" == *' --auth-profile=mark '* ]] \
  && ok 'the block line imports pack dario as dario, admin seat, on the owner account' || bad "import argv ($A)"
# Control: the same import without --auth-profile binds the new agent to its own
# empty login, which never answers. That is why the line carries the flag.
rm -f "$TMP/create.argv"; imp dario --as=dario
A=$(tr '\n' ' ' <"$TMP/create.argv" 2>/dev/null)
[[ " $A" == *' --auth-profile=dario '* ]] && ok 'control: no --auth-profile binds the agent to its own empty login' \
  || bad "control argv ($A)"
grep -q 'sync_managed_block /home/claude/projects/CLAUDE.md "$REPO/${PIN_PROMPTS}projects-CLAUDE.md" 5dive:hired-agents' install.sh \
  && ok 'install.sh syncs the block on every install' || bad 'install.sh syncs the block'

# DIVE-5823/5974: the pick is made reading `5dive market`, so the hire rule is
# printed there too, by the real cmd_market / cmd_market_show over a stubbed index:
# admin hires then tells, standard sends the link.
mkt(){ ( source "$SRC/cmd_pack.sh"; set +e; JSON_MODE=0
  _marketplace_index(){ printf '%s' '{"packs":[{"slug":"tally","name":"Tally","rarity":"rare","character":"Accountant","tagline":"sends and chases invoices","tags":["invoices"],"skills":["emails"],"path":"packs/tally"}]}'; }
  _marketplace_slug(){ echo test/registry; }; _marketplace_base(){ echo https://example.invalid; }
  _pack_targets_from(){ echo claude; }; resolve_model_alias(){ printf '%s' "$1"; }; curl(){ return 22; }
  "$@" ) 2>&1; }
YES="your owner's ask is the go-ahead: admin, hire your pick, then tell them who (\"fire <name>\" undoes it); Standard-tier, send them 5dive hire-link <slug>"
for v in "cmd_market invoice" "cmd_market_show tally"; do
  o=$(mkt $v)
  grep -q 'tally' <<<"$o" && grep -qxF "  $YES" <<<"$o" && ok "$v lists the pack and says admin hires then tells, standard sends the link" \
    || bad "$v lists the pack and says admin hires then tells, standard sends the link ($(tail -2 <<<"$o" | tr '\n' ' '))"
done
# Control: a search that matches nothing names no pick, so it prints no yes line.
o=$(mkt cmd_market vegetable)
grep -qF 'go-ahead' <<<"$o" && bad 'control: an empty search prints no hire line' || ok 'control: an empty search prints no hire line'

printf '\n%d passed, %d failed\n' "$P" "$F"
(( F == 0 ))
