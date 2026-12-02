#!/usr/bin/env bash
# DIVE-9644: a pack ships its own app. On import the CLI copies the app's files
# to the seat, runs it as a unit under the seat's user, and adds it as the seat's
# PRIVATE route, so it shows in My apps with the pack's agent as its builder.
# Re-running it is idempotent; agent rm takes the unit file down.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" || true
cd "$(dirname "$0")/.."
SRC=src; TMP=$(mktemp -d /tmp/pack-apps.XXXXXX)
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
_route_port_owner_ok(){ grep -qx "$1" "$TMP/listening" && [[ "$2" == 1042 || "$2" == 1043 ]]; }

# ── a test pack with a one-file app ──────────────────────────────────────────
ST="$TMP/stage"; mkdir -p "$ST/apps/family"
printf '<!doctype html><title>Family tree</title><h1>Our family</h1>\n' >"$ST/apps/family/index.html"
printf 'PNG\n' >"$ST/apps/family/icon.png"
cat >"$ST/manifest.json" <<'EOF'
{"name":"felix","apps":[{"name":"family","title":"Family tree","icon":"/icon.png"}]}
EOF

R=$(_pack_install_apps felix "$ST" 2>"$TMP/err")
B=$(sed -n '/# 5dive-route:begin family /,/# 5dive-route:end family/p' "$CF")
K1=$(_route_key family)
[[ "$(_route_list_lines)" == 'family 20000 felix' ]] \
  && ok "the app is the pack agent's route (its builder), on a picked port" || bad "route line ($(_route_list_lines); $(cat "$TMP/err"))"
[[ "$K1" =~ ^[0-9a-f]{32}$ && "$B" == *'@5dive_in_family header Cookie *5dive_app_family='"$K1"'*'* && "$B" == *'This app is private'* ]] \
  && ok 'the route is PRIVATE: keyed, cookie-gated, a stranger gets the private page' || bad "private block ($B)"
[[ "$(_route_meta family title)" == 'Family tree' && "$(_route_meta family icon)" == /icon.png ]] \
  && ok "title and icon come from the manifest (My apps shows them)" || bad "meta ($(_route_meta family title) / $(_route_meta family icon))"
jq -e 'length == 1 and .[0].name == "family" and .[0].routed == true and .[0].private == true
       and .[0].url == "https://family.box.example.com/" and .[0].port == 20000' <<<"$R" >/dev/null \
  && ok 'the import answer lists the app as in My apps' || bad "result ($R)"
( ok(){ cli_ok "$@"; }; JSON_MODE=1; cmd_route ls --json ) >"$TMP/ls" 2>&1
jq -e --arg k "$K1" '.data.routes[0] | .name == "family" and .by == "felix" and .private and .title == "Family tree"
       and .open_url == ("https://family.box.example.com/?5dive_key=" + $k) and .icon_url == "https://family.box.example.com/icon.png"' "$TMP/ls" >/dev/null \
  && ok 'route ls --json (what My apps reads) shows it with its open link' || bad "ls ($(cat "$TMP/ls"))"
cmp -s "$ST/apps/family/index.html" "$TMP/home/agent-felix/apps/family/index.html" \
  && ok "the app's files land in the seat's ~/apps/family" || bad 'files copied'
grep -q "^AS agent-felix cp -R .*/\. $TMP/home/agent-felix/apps/family/\$" "$TMP/as" && ! grep -qv '^AS agent-' "$TMP/as" \
  && ok "the files are written into the home AS the seat (its own files; a planted link gains nothing)" || bad "as-seat copy ($(cat "$TMP/as"))"
U="$PACK_APP_UNIT_DIR/$(un felix family)"
[[ -f "$U" ]] && grep -qx 'User=agent-felix' "$U" && grep -qx 'Environment=PORT=20000 HOST=127.0.0.1' "$U" \
  && grep -qx "ExecStart=/usr/bin/env python3 -m http.server 20000 --bind 127.0.0.1 --directory $TMP/home/agent-felix/apps/family" "$U" \
  && grep -qx 'Restart=always' "$U" \
  && ok 'a static app runs as the seat, on loopback, from its folder' || bad "unit ($(cat "$U" 2>/dev/null))"
grep -qx "SYSTEMCTL enable $(un felix family)" "$TMP/systemctl" \
  && ok 'the unit is enabled (it comes back after a reboot)' || bad "enable ($(cat "$TMP/systemctl"))"
[[ "$(un felix family)" == *"${AT}agent-felix."* ]] \
  && ok "the unit name is in the *@agent-<seat>.* set agent rm disables" || bad 'unit name in the rm set'
grep -q 'AUDIT _route_do add ok 0 -- by=felix family --port=20000' "$TMP/audit" \
  && ok 'route add audited with the seat as builder' || bad "audit ($(cat "$TMP/audit"))"

# ── re-import: idempotent ────────────────────────────────────────────────────
printf '<!doctype html><title>Family tree</title><h1>v2</h1>\n' >"$ST/apps/family/index.html"
R2=$(_pack_install_apps felix "$ST" 2>"$TMP/err")
[[ "$(_route_list_lines)" == 'family 20000 felix' && "$(_route_key family)" == "$K1" ]] \
  && ok "re-import keeps one route, its port and its key (the owner's link still opens it)" || bad "re-import route ($(_route_list_lines); key $(_route_key family) vs $K1)"
jq -e '.[0].routed == true and .[0].port == 20000' <<<"$R2" >/dev/null && grep -q v2 "$TMP/home/agent-felix/apps/family/index.html" \
  && ok "re-import syncs the pack's files and answers routed" || bad "re-import result ($R2; $(cat "$TMP/err"))"

# ── a start command, a wanted port, quoting ──────────────────────────────────
mkdir -p "$ST/srv"; printf 'x\n' >"$ST/srv/server.js"
echo 20001 >>"$TMP/listening"   # the pack's wanted port is busy
cat >"$ST/manifest.json" <<'EOF'
{"apps":[{"name":"notes","dir":"srv/","start":"node server.js --port \"$PORT\" --gc 50% \\x","port":20001}]}
EOF
R3=$(_pack_install_apps olivia "$ST" 2>"$TMP/err")
U3="$PACK_APP_UNIT_DIR/$(un olivia notes)"
grep -qxF 'ExecStart=/bin/sh -c "node server.js --port \"$$PORT\" --gc 50%% \\x"' "$U3" \
  && ok 'a start command reaches sh byte for byte ($ % " \ escaped for systemd)' || bad "exec quote ($(grep ExecStart "$U3"))"
grep -qx "WorkingDirectory=$TMP/home/agent-olivia/apps/notes" "$U3" && jq -e '.[0].port == 20002 and .[0].routed' <<<"$R3" >/dev/null \
  && grep -q 'port 20001 is taken, using 20002' "$TMP/err" \
  && ok "a busy wanted port moves to a free one, said aloud" || bad "port pick ($R3; $(cat "$TMP/err"))"

# ── refusals and failures never sink the import ──────────────────────────────
cat >"$ST/manifest.json" <<'EOF'
{"apps":[{"name":"family"},{"name":"Bad_Name"},{"name":"shell"},{"name":"x1","dir":"../etc"}]}
EOF
R4=$(_pack_install_apps olivia "$ST" 2>"$TMP/err")
jq -e '.[0].routed == false and (.[0].why | test("name taken by felix"))' <<<"$R4" >/dev/null && [[ "$(_route_list_lines | grep -c '^family ')" == 1 ]] \
  && ok "another seat's app name is never taken over" || bad "taken ($R4)"
jq -e 'map(.routed) == [false,false,false]' <<<"$R4" >/dev/null \
  && grep -q 'only the first 3 are installed' "$TMP/err" && ok 'at most 3 apps per pack' || bad "cap ($R4)"
X='{"name":"x","dir":"../etc"}'; [[ "$(_pack_app_spec_why "$X")" == dir:* ]] && ok 'a dir outside the pack is refused' || bad "dir traversal ($(_pack_app_spec_why "$X"))"
X='{"name":"x","start":"a\nb"}'; [[ "$(_pack_app_spec_why "$X")" == start:* ]] && ok 'a multi-line start command is refused' || bad 'start newline'
X='{"name":"x","port":3101}'; [[ "$(_pack_app_spec_why "$X")" == *"box's own"* ]] && ok "the box's own ports are refused" || bad 'reserved port'
X='{"name":"shell"}'; [[ "$(_pack_app_spec_why "$X")" == *reserved* ]] && ok "the box's own names are refused" || bad 'reserved name'
printf '{"apps":[{"name":"ghost"}]}' >"$ST/manifest.json"
R5=$(_pack_install_apps olivia "$ST" 2>"$TMP/err")
jq -e '.[0].routed == false and (.[0].why | test("no folder"))' <<<"$R5" >/dev/null && ok 'an app with no folder is skipped and named' || bad "no folder ($R5)"
mkdir -p "$ST/apps/slow"; echo x >"$ST/apps/slow/index.html"
printf '{"apps":[{"name":"slow"}]}' >"$ST/manifest.json"
NOLISTEN=1; R6=$(_pack_install_apps olivia "$ST" 2>"$TMP/err"); NOLISTEN=0
RL6=$(_route_list_lines)
jq -e '.[0].routed == false and (.[0].why | test("not listening"))' <<<"$R6" >/dev/null && ! grep -q '^slow ' <<<"$RL6" \
  && ok 'an app that never listens gets no route (no dead tile in My apps)' || bad "no listen ($R6)"

# ── disclosure: the import says it before it runs anything ───────────────────
for f in lib/agent_setup.sh cmd_pack.sh; do source "$SRC/$f" 2>/dev/null; done
_pack_harness_targets(){ echo claude; }
printf '{"apps":[{"name":"family"},{"name":"notes","start":"node s.js"}]}' >"$ST/manifest.json"
D=$(_pack_disclosure_json "$ST")
jq -e '.apps == [{"name":"family","start":"static files"},{"name":"notes","start":"node s.js"}]' <<<"$D" >/dev/null \
  && grep -q 'apps:    family (static files), notes (node s.js)  \[runs as the agent; private, in My apps\]' <<<"$(_pack_disclosure_print "$D" 2>/dev/null)" \
  && ok 'the install-time disclosure names each app and what it runs' || bad "disclosure ($D)"

# ── wiring: import calls it, agent rm takes the unit file down ───────────────
IMP=$(sed -n '/^cmd_import() {/,/^}/p' "$SRC/cmd_pack.sh")
awk '/_pack_install_apps "\$as" "\$stage"/{a=NR} /^  rm -rf "\$stage"$/{if(a && !r) r=NR} END{exit !(a && r && a < r)}' <<<"$IMP" \
  && ok 'cmd_import installs the apps before it drops the stage' || bad 'import wiring'
grep -q '_pack_apps_remove_units "\$name"' <(sed -n '/^_rm_disable_seat_units() {/,/^}/p' "$SRC/cmd_agent_create.sh") \
  && ok '_rm_disable_seat_units removes the unit files' || bad 'rm wiring'
grep -qx '  src/cmd_pack_apps.sh' build.sh && ok 'build.sh bundles cmd_pack_apps.sh' || bad 'build list'
touch "$PACK_APP_UNIT_DIR/$(un felixx family)"
_pack_apps_remove_units felix
[[ ! -e "$U" && -e "$PACK_APP_UNIT_DIR/$(un felixx family)" && -e "$U3" ]] \
  && ok "agent rm felix removes felix's unit file only (not felixx's, not olivia's)" || bad "remove units ($(ls "$PACK_APP_UNIT_DIR"))"

printf '\n%d passed, %d failed\n' "$P" "$F"
(( F == 0 ))
