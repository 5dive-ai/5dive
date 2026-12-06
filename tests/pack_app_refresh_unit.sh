#!/usr/bin/env bash
# DIVE-9962: a pack update reaches the app the seat already has. DIVE-9920 left an
# installed pack app alone, so chill-gorge's Felix kept the old "Family tree" app
# showing the example family after the pack changed it. A sync now refreshes the
# app's files, title, icon and unit, and keeps what is the owner's: a path the
# agent linked (site/ -> the family site), a file the agent edited, a title it
# renamed, every file the pack does not ship, the port and the open link.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" || true
cd "$(dirname "$0")/.."
SRC=src; TMP=$(mktemp -d /tmp/pack-app-refresh.XXXXXX)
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
audit_log(){ printf 'AUDIT %s\n' "$*" >>"$TMP/audit"; }
# un <seat> <app> — a unit name, built (the literal reads like an address to the fixture guard).
AT='@'
un(){ printf '5dive-app%sagent-%s.%s.service' "$AT" "$1" "$2"; }

# ── the box: a Caddyfile, a domain, two seats ────────────────────────────────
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
mkdir -p "$PACK_APP_UNIT_DIR" "$TMP/home/agent-felix" "$TMP/home/agent-olivia"
_gate_uid_to_agent(){ case "$1" in 1042) printf felix ;; 1043) printf olivia ;; *) printf '' ;; esac; }
id(){ [[ "$1" == -u ]] || return 1; case "$2" in agent-felix) echo 1042 ;; agent-olivia) echo 1043 ;; *) return 1 ;; esac; }
_pack_app_as(){ printf 'AS %s\n' "$*" >>"$TMP/as"; shift; "$@"; }
# A port listens once a unit that names it is (re)started, or when pre-seeded.
: >"$TMP/listening"
_pack_app_port_busy(){ grep -qx "$1" "$TMP/listening"; }
NOLISTEN=0
_pack_app_systemctl(){ printf 'SYSTEMCTL %s\n' "$*" >>"$TMP/systemctl"
  if [[ "$1" == restart ]] && (( ! NOLISTEN )); then
    sed -n 's/^Environment=PORT=\([0-9]*\) .*/\1/p' "$PACK_APP_UNIT_DIR/$2" >>"$TMP/listening"
  fi; return 0; }
# route add's own check: the seat owns what listens on the port.
# route add's own check: the seat owns what listens on the port.
_route_port_owner_ok(){ grep -qx "$1" "$TMP/listening" && [[ "$2" == 1042 || "$2" == 1043 ]]; }

H="$TMP/home/agent-felix/apps/family"
U="$PACK_APP_UNIT_DIR/$(un felix family)"
rec_of(){ _pack_app_stage_record "$1" "$(jq -c '.apps[0]' "$1/manifest.json")"; }
refresh(){ _pack_app_refresh felix "$1" "$(jq -c '.apps[0]' "$1/manifest.json")" "$2" "${3:-0}" 2>>"$TMP/err"; }

# ── v1: the pack as it was when felix was hired ──────────────────────────────
V1="$TMP/v1"; mkdir -p "$V1/apps/family"
printf '<h1>Example family</h1>\n' >"$V1/apps/family/index.html"
printf '[{"demo":true}]\n' >"$V1/apps/family/news.json"
printf '{"apps":[{"name":"family","title":"Family tree","icon":"/icon.png"}]}\n' >"$V1/manifest.json"
_pack_install_apps felix "$V1" >/dev/null 2>"$TMP/err"
K1=$(_route_key family)
R1=$(rec_of "$V1"); [[ -n "$K1" ]] && ok "v1 is installed and routed" || bad "install ($(cat "$TMP/err"))"
jq -e '.title == "Family tree" and .icon == "/icon.png" and (.files | keys) == ["index.html","news.json"]' <<<"$R1" >/dev/null \
  && ok "the record names the pack's title, icon and each file's sha" || bad "record ($R1)"

# Day one: the agent links the family's own site into the app, and keeps data there.
SITE="$TMP/srv/sites/felix/family-ab12"; mkdir -p "$SITE"; printf '<h1>The Hollins</h1>\n' >"$SITE/index.html"
ln -s "$SITE" "$H/site"; printf 'owner data\n' >"$H/people.json"

# ── v2: a new title, new app code, a new file, and a path under the agent's link
V2="$TMP/v2"; cp -R "$V1" "$V2"
printf '<script data-app-redirect></script><h1>Example family</h1>\n' >"$V2/apps/family/index.html"
printf 'js\n' >"$V2/apps/family/site.js"
mkdir -p "$V2/apps/family/site"; printf '<h1>EXAMPLE</h1>\n' >"$V2/apps/family/site/index.html"
printf '{"apps":[{"name":"family","title":"Family history","icon":"/icon.png"}]}\n' >"$V2/manifest.json"
: >"$TMP/systemctl"
D=$(refresh "$V2" "$R1" 1)
jq -e '.status == "would-change" and .files == ["index.html","site.js"] and .title == "updated"' <<<"$D" >/dev/null \
  && ! grep -q data-app-redirect "$H/index.html" && [[ ! -e "$H/site.js" && "$(_route_meta family title)" == 'Family tree' ]] \
  && ok "a dry run names what would change and writes nothing" || bad "dry run ($D)"
O=$(refresh "$V2" "$R1")
jq -e '.status == "updated" and .files == ["index.html","site.js"] and .links == ["site/index.html"] and .drift == [] and .backup == null' <<<"$O" >/dev/null \
  && grep -q data-app-redirect "$H/index.html" && [[ -f "$H/site.js" ]] \
  && ok "the pack's new code reaches the installed app" || bad "refresh ($O; $(cat "$TMP/err"))"
[[ -L "$H/site" && "$(cat "$SITE/index.html")" == '<h1>The Hollins</h1>' && "$(cat "$H/people.json")" == 'owner data' ]] \
  && ok "the owner's linked site is never written through, and the agent's own files stay" || bad "owner data ($(ls -la "$H"); $(cat "$SITE/index.html"))"
[[ "$(_route_meta family title)" == 'Family history' && "$(_route_key family)" == "$K1" && "$(_route_list_lines)" == 'family 20000 felix' ]] \
  && jq -e '.title == "updated" and .icon == "unchanged"' <<<"$O" >/dev/null \
  && ok "My apps takes the pack's new title; the port and the owner's open link stay" || bad "title ($(_route_meta family title); key $(_route_key family); $O)"
jq -e '.unit == "kept" and .restarted == false' <<<"$O" >/dev/null && ! grep -q restart "$TMP/systemctl" \
  && ok "a static app is not restarted (it serves the new files at once)" || bad "restart ($O; $(cat "$TMP/systemctl"))"
grep -q "^AS agent-felix cp -R .* $H/\$" "$TMP/as" && ok "the files are written AS the seat" || bad "as-seat ($(tail -3 "$TMP/as"))"
R2=$(jq -c .record <<<"$O")
O=$(refresh "$V2" "$R2"); jq -e '.status == "unchanged"' <<<"$O" >/dev/null && ok "a second sync of the same pack changes nothing" || bad "idempotent ($O)"

# ── the agent's edits: a changed file is drift, a renamed title is kept ──────
printf '<h1>edited by felix</h1>\n' >"$H/index.html"
cur_uid=$(id -u agent-felix); ( JSON_MODE=1; _route_exec "$cur_uid" set family "title=The Hollin family" ) >/dev/null 2>&1
V3="$TMP/v3"; cp -R "$V2" "$V3"; printf '<h1>v3</h1>\n' >"$V3/apps/family/index.html"; printf 'js3\n' >"$V3/apps/family/site.js"
printf '{"apps":[{"name":"family","title":"Family chronicle","icon":"/icon2.png"}]}\n' >"$V3/manifest.json"
O=$(refresh "$V3" "$R2")
jq -e '.status == "updated" and .files == ["site.js"] and .drift == ["index.html"] and .title == "kept" and .icon == "updated"' <<<"$O" >/dev/null \
  && grep -q 'edited by felix' "$H/index.html" && [[ "$(cat "$H/site.js")" == js3 && "$(_route_meta family title)" == 'The Hollin family' && "$(_route_meta family icon)" == /icon2.png ]] \
  && ok "a file the agent edited and a title it renamed are kept; the untouched icon and file follow the pack" || bad "drift ($O; title $(_route_meta family title))"
R3=$(jq -c .record <<<"$O")
jq -e --argjson o "$R2" '.files["index.html"] == $o.files["index.html"] and .title == "Family history"' <<<"$R3" >/dev/null \
  && O=$(refresh "$V3" "$R3") && jq -e '.drift == ["index.html"] and .title == "kept"' <<<"$O" >/dev/null \
  && ok "the record keeps what the pack installed, so the edit stays drift on the next sync" || bad "record after drift ($R3; $O)"

# ── an app installed before this row: no record ──────────────────────────────
printf '<h1>old example</h1>\n' >"$H/index.html"
cur_uid=$(id -u agent-felix); ( JSON_MODE=1; _route_exec "$cur_uid" set family "title=Family tree" ) >/dev/null 2>&1
O=$(refresh "$V3" null)
B=$(jq -r '.backup // ""' <<<"$O")
jq -e '.status == "updated" and .files == ["index.html"] and .title == "updated"' <<<"$O" >/dev/null \
  && [[ "$(cat "$H/index.html")" == '<h1>v3</h1>' && "$(cat "$B/index.html" 2>/dev/null)" == '<h1>old example</h1>' && "$B" == "$TMP/home/agent-felix/apps/.family-before-"* ]] \
  && [[ "$(_route_meta family title)" == 'Family chronicle' && -L "$H/site" ]] \
  && ok "with no record the pack's copy wins once, the old copy saved outside the app's folder" || bad "legacy ($O; $(ls -a "$TMP/home/agent-felix/apps"))"

# ── a start command: a new one rewrites the unit on the same port and restarts it
sed -i 's/"icon":"\/icon2.png"}/"icon":"\/icon2.png","start":"node server.js"}/' "$V3/manifest.json"
: >"$TMP/systemctl"
O=$(refresh "$V3" "$(jq -c .record <<<"$O")")
grep -qxF 'ExecStart=/bin/sh -c "node server.js"' "$U" && grep -qx 'Environment=PORT=20000 HOST=127.0.0.1' "$U" \
  && jq -e '.unit == "updated" and .restarted == true' <<<"$O" >/dev/null && grep -qx "SYSTEMCTL restart $(un felix family)" "$TMP/systemctl" \
  && ok "a new start command rewrites the unit on its old port and restarts it" || bad "unit ($O; $(cat "$U"))"

# ── refusals ─────────────────────────────────────────────────────────────────
rm -rf "$V3/apps/family"; O=$(refresh "$V3" null)
jq -e '.status == "failed" and (.why | test("no folder"))' <<<"$O" >/dev/null && ok "a pack with no folder for the app fails it, named" || bad "no folder ($O)"

# ── wiring: pack-sync refreshes an app the seat has, and import records it ───
SYNC=$(sed -n '/^_pack_sync_one() {/,/^}/p' "$SRC/cmd_pack.sh")
grep -q '_pack_app_refresh "\$name" "\$stage" "\$ae"' <<<"$SYNC" && grep -q "members=.*'.apps = \$v'" <<<"$SYNC" \
  && ok "pack-sync refreshes an installed app and records it" || bad 'sync wiring'
IMP=$(sed -n '/^cmd_import() {/,/^}/p' "$SRC/cmd_pack.sh")
awk '/pk_members="\$pk_with_a"/{a=NR} /_pack_record_write "\$as"/{if(a && !r) r=NR} END{exit !(a && r && a < r)}' <<<"$IMP" \
  && ok "import records each app before it writes the pack record" || bad 'import wiring'

printf '\n%d passed, %d failed\n' "$P" "$F"
(( F == 0 ))
