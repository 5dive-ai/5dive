#!/usr/bin/env bash
# DIVE-9720: `agent export` packs the seat's OWN apps (the other half of
# DIVE-9644). A pack app (unit) carries its folder + start command, a static
# python http.server on a folder in the seat's home carries that folder, and a
# hand-run process with no unit is named and left out. Files are read as the
# seat, links dropped, node_modules/.git skipped, and a .env still trips the
# export's secret tripwire. Round trip: what export stages, import installs on
# another seat, owned and private there.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" || true
cd "$(dirname "$0")/.."
SRC=src; TMP=$(mktemp -d /tmp/pack-apps-export.XXXXXX)
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
export STATE_DIR="$TMP/state"
mkdir -p "$STATE_DIR"
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/state.sh lib/audit.sh \
  lib/registry.sh lib/verify_policy.sh cmd_route.sh cmd_pack_apps.sh; do
  source "$SRC/$f"
done
set +e
P=0; F=0
ok(){ P=$((P+1)); printf 'ok   %s\n' "$1"; }
bad(){ F=$((F+1)); printf 'FAIL %s\n' "$1" >&2; }
cli_ok(){ local prose="${1:-}"; shift || true
  if (( ${JSON_MODE:-0} )); then local e="${1:-}"; [[ $# -gt 0 ]] && shift; jq -cn "$@" "{ok:true, data: (${e:-{\}})}"
  else [[ -n "$prose" ]] && echo "OK — $prose"; fi; return 0; }
audit_log(){ :; }
AT='@'
un(){ printf '5dive-app%sagent-%s.%s.service' "$AT" "$1" "$2"; }

# ── the box ──────────────────────────────────────────────────────────────────
CF="$TMP/Caddyfile"; PROV="$TMP/provisioning.env"
printf 'box.example.com {\n    handle /shell/* {\n        reverse_proxy localhost:3101\n    }\n}\n' >"$CF"
printf 'FIVE_DOMAIN=box.example.com\n' >"$PROV"
printf '#!/usr/bin/env bash\n[[ "$1" == validate ]]\n' >"$TMP/caddy"; chmod +x "$TMP/caddy"
export ROUTE_CADDYFILE="$CF" ROUTE_PROVISIONING="$PROV" ROUTE_CADDY_BIN="$TMP/caddy" ROUTE_LOCK="$TMP/route.lock" ROUTE_RELOAD_CMD=true
export PACK_APP_UNIT_DIR="$TMP/units" PACK_APP_HOME_ROOT="$TMP/home" PACK_APP_WAIT=0
H="$TMP/home/agent-felix"; H2="$TMP/home/agent-clone"
mkdir -p "$PACK_APP_UNIT_DIR" "$H" "$H2" "$TMP/home/agent-olivia"
_gate_uid_to_agent(){ case "$1" in 1042) printf felix ;; 1043) printf olivia ;; 1044) printf clone ;; *) printf '' ;; esac; }
id(){ [[ "$1" == -u ]] || return 1; case "$2" in agent-felix) echo 1042 ;; agent-olivia) echo 1043 ;; agent-clone) echo 1044 ;; *) return 1 ;; esac; }
_pack_app_as(){ printf 'AS %s\n' "$1" >>"$TMP/as"; shift; "$@"; }
: >"$TMP/listening"
_pack_app_port_busy(){ grep -qx "$1" "$TMP/listening"; }
_pack_app_systemctl(){ [[ "$1" == restart ]] && sed -n 's/^Environment=PORT=\([0-9]*\) .*/\1/p' "$PACK_APP_UNIT_DIR/$2" >>"$TMP/listening"; return 0; }
_route_port_owner_ok(){ grep -qx "$1" "$TMP/listening"; }
# What listens on a port a seat started by hand: uid, cwd, argv.
declare -A LISTENER=()
_pack_app_listener(){ [[ -n "${LISTENER[$1]:-}" ]] || return 1; printf '%s\n' "${LISTENER[$1]}"; }
hand_route(){ echo "$2" >>"$TMP/listening"; ( JSON_MODE=1; _route_exec "$3" add "$1" "$2" ) >/dev/null 2>&1; }

# ── felix's apps, made the way they are made on a box ────────────────────────
# 1+2: pack apps, installed by the real import path (units + routes).
ST="$TMP/in"; mkdir -p "$ST/apps/family/node_modules/dep" "$ST/apps/family/.git" "$ST/srv"
printf '<!doctype html><h1>Our family</h1>\n' >"$ST/apps/family/index.html"
printf 'PNG\n' >"$ST/apps/family/icon.png"
printf 'module.exports=1\n' >"$ST/apps/family/node_modules/dep/index.js"
printf 'ref: refs/heads/main\n' >"$ST/apps/family/.git/HEAD"
printf 'require("http")\n' >"$ST/srv/server.js"
cat >"$ST/manifest.json" <<'EOF'
{"apps":[{"name":"family","title":"Family tree","icon":"/icon.png"},
         {"name":"notes","dir":"srv","start":"node server.js --port \"$PORT\" --gc 50% \\x"}]}
EOF
_pack_install_apps felix "$ST" >/dev/null 2>&1
# the agent kept working on its installed app: dependencies, a link out, a big file
mkdir -p "$H/apps/family/node_modules/more"; echo x >"$H/apps/family/node_modules/more/a.js"
ln -s /etc/hostname "$H/apps/family/leak"
truncate -s 11M "$H/apps/family/video.mp4"
# 3: a static server the agent started by hand on a folder in its home
mkdir -p "$H/site/blog"; printf '<h1>blog</h1>\n' >"$H/site/blog/index.html"
LISTENER[20100]=$'1042\n'"$H/site"$'\n/usr/bin/python3\n-m\nhttp.server\n20100\n--directory\nblog'
hand_route blog 20100 1042
# 4: a hand-run node process: no unit, no folder to trust
LISTENER[20101]=$'1042\n'"$H/chat"$'\nnode\nserver.js'
hand_route chat 20101 1042
# 5: olivia's app is hers, never felix's
LISTENER[20102]=$'1043\n'"$TMP/home/agent-olivia"$'\n/usr/bin/python3\n-m\nhttp.server'
hand_route olive 20102 1043
# 6: a fourth packable app, past the cap
mkdir -p "$H/site/extra"; echo x >"$H/site/extra/index.html"
LISTENER[20103]=$'1042\n'"$H/site/extra"$'\npython3.12\n-m\nhttp.server\n20103'
hand_route extra 20103 1042
# 7: a static server on a folder OUTSIDE the home
mkdir -p "$TMP/outside"; echo x >"$TMP/outside/index.html"
LISTENER[20104]=$'1042\n/\npython3\n-m\nhttp.server\n--directory='"$TMP/outside"
hand_route away 20104 1042
RL=$(_route_list_lines)
[[ $(grep -c ' felix$' <<<"$RL") == 6 && $(grep -c ' olivia$' <<<"$RL") == 1 ]] \
  && ok "fixture: felix builds 6 routes, olivia 1" || bad "fixture routes ($RL)"

# ── export ───────────────────────────────────────────────────────────────────
OUT="$TMP/out"; mkdir -p "$OUT"; : >"$TMP/as"
A=$(_pack_export_apps felix "$OUT" 2>"$TMP/err")
jq -e 'map(.name) == ["family","notes","blog"]' <<<"$A" >/dev/null \
  && ok "export packs felix's two pack apps and his static server, in My apps order, 3 max" || bad "apps ($A; $(cat "$TMP/err"))"
jq -e '.[0] == {name:"family", title:"Family tree", icon:"/icon.png", port:20000}' <<<"$A" >/dev/null \
  && ok "a static pack app: its title, icon and port, no start" || bad "family entry ($(jq -c '.[0]' <<<"$A"))"
jq -e '.[1].start == "node server.js --port \"$PORT\" --gc 50% \\x" and .[1].port == 20001' <<<"$A" >/dev/null \
  && ok 'a start command is read back from the unit byte for byte ($ % " \ unescaped)' || bad "notes start ($(jq -c '.[1]' <<<"$A"))"
jq -e '.[2] == {name:"blog", port:20100}' <<<"$A" >/dev/null && cmp -s "$H/site/blog/index.html" "$OUT/apps/blog/index.html" \
  && ok 'a hand-run python http.server carries its --directory folder (relative to its cwd), static' || bad "blog ($(jq -c '.[2]' <<<"$A"))"
grep -q "app 'chat' not packed: no start command; run it as a pack app first" "$TMP/err" && [[ ! -e "$OUT/apps/chat" ]] \
  && ok 'a hand-run app with no unit is named, with its fix, and left out' || bad "chat refusal ($(cat "$TMP/err"))"
grep -q "app 'extra' not packed: a pack carries at most 3 apps" "$TMP/err" && [[ ! -e "$OUT/apps/extra" ]] \
  && ok 'a fourth app is named and left out (the cap import holds)' || bad "cap ($(cat "$TMP/err"))"
grep -q "app 'away' not packed: its folder .* is not inside $H" "$TMP/err" && [[ ! -e "$OUT/apps/away" ]] \
  && ok 'a folder outside the seat home never travels' || bad "outside ($(cat "$TMP/err"))"
! grep -q olive <<<"$A$(ls "$OUT/apps")" && ok "another seat's app is never in this seat's pack" || bad 'olivia leaked'
[[ ! -e "$OUT/apps/family/node_modules" && ! -e "$OUT/apps/family/.git" ]] \
  && ok 'node_modules and .git are skipped' || bad "skips ($(find "$OUT/apps/family"))"
[[ ! -e "$OUT/apps/family/video.mp4" ]] && grep -q 'left out 1 file(s) over 10 MB' "$TMP/err" \
  && ok 'a file over 10 MB is named and never copied' || bad "big file ($(ls -la "$OUT/apps/family"))"
[[ ! -e "$OUT/apps/family/leak" && -z "$(find "$OUT" ! -type f ! -type d)" ]] \
  && ok 'a link the agent planted is dropped (a pack never carries one)' || bad 'link kept'
grep -qx 'AS agent-felix' "$TMP/as" && ! grep -qv '^AS agent-felix$' "$TMP/as" \
  && ok 'the app folders are read AS the seat' || bad "as ($(sort -u "$TMP/as"))"
grep -q "app 'notes' packed (unit, start: node server.js" "$TMP/err" && grep -q 'apps added .* to the pack' "$TMP/err" \
  && ok 'the export prints each app packed and the size added' || bad "size line ($(cat "$TMP/err"))"
X='"node a.js \"$x\" 100% \\y"'; [[ "$(_pack_app_exec_unquote "$(_pack_app_exec_quote "$(_pack_app_exec_unquote "$X")")")" == "$(_pack_app_exec_unquote "$X")" ]] \
  && ok 'unquote inverts quote' || bad 'unquote'

# ── the export's own gates over the staged apps ──────────────────────────────
for f in lib/agent_setup.sh cmd_pack.sh; do source "$SRC/$f" 2>/dev/null; done
printf '{}' >"$OUT/manifest.json"
OPENAGENT_BUNDLE_VERSION=1 OPENAGENT_BUNDLE_SPEC=x _pack_bundle_manifest "$OUT" false
want=$(sha256sum "$OUT/apps/blog/index.html" | cut -d' ' -f1)
jq -e --arg w "$want" '.files["apps/blog/index.html"] == $w and (.files | keys | map(select(startswith("apps/"))) | length) == 4' "$OUT/manifest.json" >/dev/null \
  && ok "each app file gets its sha256 in the manifest's files" || bad "files ($(jq -c .files "$OUT/manifest.json"))"
_pack_secret_tripwire "$OUT" 2>/dev/null && ok 'a clean app folder passes the secret tripwire' || bad 'clean tripwire'
printf 'API_KEY=abcdefghijklmnopqrstuvwx\n' >"$H/apps/family/.env"
OUT3="$TMP/out3"; mkdir -p "$OUT3"
_pack_export_apps felix "$OUT3" >/dev/null 2>&1
[[ -f "$OUT3/apps/family/.env" ]] && ! _pack_secret_tripwire "$OUT3" 2>"$TMP/trip" && grep -q '^apps/family/.env: credential-file' "$TMP/trip" \
  && ok 'a .env in an app folder is staged and trips the export tripwire, named by path' || bad "tripwire ($(cat "$TMP/trip"))"
rm -f "$H/apps/family/.env"

# ── cmd_export wiring ────────────────────────────────────────────────────────
EXP=$(sed -n '/^cmd_export() {/,/^}/p' "$SRC/cmd_pack.sh")
awk '/apps_j=\$\(_pack_export_apps "\$name" "\$stage"\)/{a=NR} /_pack_bundle_manifest "\$stage"/{b=NR} /_pack_secret_tripwire "\$stage"/{if(!t) t=NR} END{exit !(a && a < b && b < t)}' <<<"$EXP" \
  && ok 'cmd_export stages apps before the sha256 manifest and before the tripwire' || bad 'export wiring'
grep -q -- '--no-apps)          with_apps=0' <<<"$EXP" && grep -q 'with_apps )); then' <<<"$EXP" \
  && ok '--no-apps turns it off' || bad 'no-apps'

# ── round trip: the exported pack installs on another seat ───────────────────
# Another box: its own Caddyfile, nothing listening yet.
jq -n --argjson a "$A" '{apps: $a}' >"$OUT/manifest.json"
: >"$TMP/listening"
printf 'box2.example.com {\n}\n' >"$TMP/Caddyfile2"; export ROUTE_CADDYFILE="$TMP/Caddyfile2"
mkdir -p "$TMP/units2"; export PACK_APP_UNIT_DIR="$TMP/units2"
R=$(_pack_install_apps clone "$OUT" 2>"$TMP/err")
jq -e 'map(select(.routed and .private)) | map(.name) == ["family","notes","blog"]' <<<"$R" >/dev/null \
  && ok 'import of the exported pack brings all three up, private, in My apps' || bad "round trip ($R; $(cat "$TMP/err"))"
[[ "$(_route_list_lines | awk '{print $1 "/" $3}' | tr '\n' ' ')" == 'family/clone notes/clone blog/clone ' ]] \
  && ok "each route is the new seat's own (its builder)" || bad "clone routes ($(_route_list_lines))"
grep -qxF 'ExecStart=/bin/sh -c "node server.js --port \"$$PORT\" --gc 50%% \\x"' "$PACK_APP_UNIT_DIR/$(un clone notes)" \
  && grep -qx "WorkingDirectory=$H2/apps/notes" "$PACK_APP_UNIT_DIR/$(un clone notes)" \
  && ok "the start command survives export + import unchanged, in the new seat's home" || bad "clone unit ($(cat "$PACK_APP_UNIT_DIR/$(un clone notes)"))"
grep -q '^ExecStart=/usr/bin/env python3 -m http.server .* --directory '"$H2"'/apps/blog$' "$PACK_APP_UNIT_DIR/$(un clone blog)" \
  && cmp -s "$H/site/blog/index.html" "$H2/apps/blog/index.html" \
  && ok 'the hand-run static site comes back as a static pack app' || bad "clone blog ($(cat "$PACK_APP_UNIT_DIR/$(un clone blog)"))"
printf '\n%d passed, %d failed\n' "$P" "$F"
(( F == 0 ))
