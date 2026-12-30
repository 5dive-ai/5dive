#!/usr/bin/env bash
# DIVE-9814: one app as its own .gz. `route export <name>` writes
# <name>.app.tar.gz (appFormat 1, one apps[] entry, a sha256 per file, its data/
# left behind, a .env refused); `route import` installs it as an app OF the agent
# picked (or the box's lead), through the same seat install path agent import
# uses: owned by that seat, private, a taken name refused with a free one; its
# note goes into that agent's instructions and `route rm` takes it out again.
# `route inspect` says all of it and installs nothing.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" || true
cd "$(dirname "$0")/.."
SRC=src; TMP=$(mktemp -d /tmp/route-app-gz.XXXXXX)
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
export STATE_DIR="$TMP/state"
# run() below is a subshell, so a refused import's own cleanup does not run:
# its folders land in here and go with $TMP (DIVE-12085).
export TMPDIR="$TMP/tmp"
mkdir -p "$STATE_DIR" "$TMPDIR"
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/state.sh lib/audit.sh \
  lib/registry.sh lib/agent_setup.sh cmd_pack.sh cmd_route.sh cmd_pack_apps.sh cmd_route_app.sh; do
  source "$SRC/$f" 2>/dev/null
done
set +e
P=0; F=0
ok_(){ P=$((P+1)); printf 'ok   %s\n' "$1"; }
bad(){ F=$((F+1)); printf 'FAIL %s\n' "$1" >&2; }
audit_log(){ :; }
require_root(){ :; }
registry_read(){ printf '{"agents":{"felix":{"type":"claude"},"olivia":{"type":"claude"},"clone":{"type":"codex"}}}'; }
AT='@'
un(){ printf '5dive-app%sagent-%s.%s.service' "$AT" "$1" "$2"; }

# ── the box ──────────────────────────────────────────────────────────────────
CF="$TMP/Caddyfile"; PROV="$TMP/provisioning.env"
printf 'box.example.com {\n    handle /shell/* {\n        reverse_proxy localhost:3101\n    }\n}\n' >"$CF"
printf 'FIVE_DOMAIN=box.example.com\n' >"$PROV"
printf '#!/usr/bin/env bash\n[[ "$1" == validate ]]\n' >"$TMP/caddy"; chmod +x "$TMP/caddy"
export ROUTE_CADDYFILE="$CF" ROUTE_PROVISIONING="$PROV" ROUTE_CADDY_BIN="$TMP/caddy" ROUTE_LOCK="$TMP/route.lock" ROUTE_RELOAD_CMD=true
export PACK_APP_UNIT_DIR="$TMP/units" PACK_APP_HOME_ROOT="$TMP/home" PACK_APP_WAIT=0
H="$TMP/home/agent-felix"; HO="$TMP/home/agent-olivia"; HC="$TMP/home/agent-clone"
mkdir -p "$PACK_APP_UNIT_DIR" "$H/.claude" "$HO" "$HC"
_gate_uid_to_agent(){ case "$1" in 1042) printf felix ;; 1043) printf olivia ;; 1044) printf clone ;; *) printf '' ;; esac; }
id(){ [[ "$1" == -u ]] || return 1; case "$2" in agent-felix) echo 1042 ;; agent-olivia) echo 1043 ;; agent-clone) echo 1044 ;; *) return 1 ;; esac; }
_pack_app_as(){ printf 'AS %s\n' "$1" >>"$TMP/as"; shift; "$@"; }
: >"$TMP/listening"
_pack_app_port_busy(){ grep -qx "$1" "$TMP/listening"; }
_pack_app_systemctl(){ [[ "$1" == restart ]] && sed -n 's/^Environment=PORT=\([0-9]*\) .*/\1/p' "$PACK_APP_UNIT_DIR/$2" >>"$TMP/listening"; return 0; }
_route_port_owner_ok(){ grep -qx "$1" "$TMP/listening"; }
_pack_app_listener(){ return 1; }
LEAD=olivia; _route_app_lead(){ printf '%s' "$LEAD"; }
_marketplace_index(){ printf '{"packs":[]}'; }
# Each verb runs as the CLI does: in its own process, fail() exits it.
run(){ ( JSON_MODE=1; "$@" ) 2>"$TMP/err"; }

# ── felix's two apps, installed by the agent-import path ─────────────────────
ST="$TMP/in"; mkdir -p "$ST/apps/family" "$ST/srv"
printf '<!doctype html><h1>Our family</h1>\n' >"$ST/apps/family/index.html"
printf 'PNG\n' >"$ST/apps/family/icon.png"
printf 'require("http")\n' >"$ST/srv/server.js"
cat >"$ST/manifest.json" <<'EOF'
{"apps":[{"name":"family","title":"Family tree","icon":"/icon.png"},
         {"name":"notes","dir":"srv","start":"node server.js --port \"$PORT\" --gc 50%"}]}
EOF
_pack_install_apps felix "$ST" >/dev/null 2>&1
# what the owner put in them since: letters in data/, dependencies, a data folder deeper in the code
mkdir -p "$H/apps/family/data" "$H/apps/family/node_modules/x" "$H/apps/family/lib/data"
echo 'dear olivia' >"$H/apps/family/data/letter-1.txt"
echo 'x' >"$H/apps/family/node_modules/x/i.js"
echo '[]' >"$H/apps/family/lib/data/seed.json"
printf '# felix\n\nBe kind.\n' >"$H/.claude/CLAUDE.md"
printf 'Every day check data/last-tap.\nA week late: email the letters.\n' >"$TMP/note.md"

# ── export ───────────────────────────────────────────────────────────────────
cd "$TMP"
O=$(run cmd_route_export family --note-file="$TMP/note.md")
G="$TMP/family.app.tar.gz"
[[ -f "$G" ]] && jq -e '.ok and .data.path == "'"$G"'" and .data.by == "felix" and .data.note' <<<"$O" >/dev/null \
  && ok_ "route export writes <name>.app.tar.gz in the current folder" || bad "export ($O; $(cat "$TMP/err"))"
mkdir "$TMP/x1"; tar -xzf "$G" -C "$TMP/x1"
M="$TMP/x1/manifest.json"
jq -e '.appFormat == 1 and (.apps | length) == 1 and .apps[0].name == "family" and .apps[0].title == "Family tree" and .apps[0].icon == "/icon.png"' "$M" >/dev/null \
  && ok_ "the manifest is appFormat 1 with the one app's pack entry" || bad "manifest ($(cat "$M"))"
[[ ! -e "$TMP/x1/apps/family/data" && ! -e "$TMP/x1/apps/family/node_modules" && -f "$TMP/x1/apps/family/lib/data/seed.json" ]] \
  && ok_ "the app's data/ and node_modules stay home; a data folder deeper in the code travels" || bad "skips ($(cd "$TMP/x1" && find . -type f))"
want=$(sha256sum <"$TMP/x1/apps/family/index.html" | cut -d' ' -f1)
jq -e --arg w "$want" '.files["apps/family/index.html"] == $w and (.files | length) == 3' "$M" >/dev/null \
  && ok_ "a sha256 per file, like a pack" || bad "files ($(jq -c .files "$M"))"
jq -e '.note == "Every day check data/last-tap.\nA week late: email the letters."' "$M" >/dev/null \
  && ok_ "--note-file puts the note in the manifest" || bad "note ($(jq .note "$M"))"
O=$(run cmd_route_export notes -o "$TMP/notes.gz")
tar -xzf "$TMP/notes.gz" -C "$TMP" manifest.json 2>/dev/null
jq -e '.apps[0] == {name:"notes", start:"node server.js --port \"$PORT\" --gc 50%", port:20001} and (has("note") | not)' "$TMP/manifest.json" >/dev/null \
  && ok_ "a start-command app carries its start command; -o names the file" || bad "notes export ($O; $(cat "$TMP/manifest.json"))"
printf 'API_KEY=abcdefghijklmnopqrstuvwx\n' >"$H/apps/family/.env"
O=$(run cmd_route_export family -o "$TMP/leak.gz")
[[ ! -e "$TMP/leak.gz" ]] && jq -e '.ok == false' <<<"$O" >/dev/null && grep -q 'apps/family/.env: credential-file' "$TMP/err" \
  && ok_ "a .env in the app folder refuses the export, named by path, nothing written" || bad ".env export ($O; $(cat "$TMP/err"))"
rm -f "$H/apps/family/.env"
O=$(run cmd_route_export nosuch); jq -e '.error.message == "no app '"'nosuch'"' (route ls lists them)"' <<<"$O" >/dev/null \
  && ok_ "an unknown app is named" || bad "unknown ($O)"

# ── inspect ──────────────────────────────────────────────────────────────────
O=$(run cmd_route_inspect "$G")
jq -e '.data.plan | .app.name == "family" and .agent == "olivia" and .name_taken and .free_name == "family-2"
       and .files == 3 and .secrets_clean and (.note | startswith("Every day")) and .private' <<<"$O" >/dev/null \
  && ok_ "inspect: the lead by default, the clash with its free name, the note" || bad "inspect ($O; $(cat "$TMP/err"))"
[[ ! -e "$HO/apps" ]] && ok_ "inspect installs nothing" || bad "inspect wrote"
T=$( ( JSON_MODE=0; cmd_route_inspect "$G" --agent=clone ) 2>&1 )
grep -q 'looked after by: clone' <<<"$T" && grep -q 'import it --as=family-2' <<<"$T" && grep -q '| A week late: email the letters.' <<<"$T" \
  && ok_ "inspect's text names the agent, the free name and quotes the note" || bad "inspect text ($T)"

# ── import ───────────────────────────────────────────────────────────────────
O=$(run cmd_route_import "$G")
jq -e '.ok == false and (.error.message | test("already on this box; import it under another name: --as=family-2"))' <<<"$O" >/dev/null && [[ ! -e "$HO/apps" ]] \
  && ok_ "a taken name is refused with the free --as suggestion" || bad "clash ($O)"
: >"$TMP/as"
O=$(run cmd_route_import "$G" --as=family-2)
jq -e '.ok and .data.agent == "olivia" and .data.private and .data.note_added and .data.url == "https://family-2.box.example.com/"' <<<"$O" >/dev/null \
  && ok_ "import installs it for the box's lead by default" || bad "import ($O; $(cat "$TMP/err"))"
grep -q '^family-2 [0-9]* olivia$' <<<"$(_route_list_lines)" && [[ -n "$(_route_key family-2)" ]] \
  && ok_ "route ls shows by=olivia, private" || bad "route ($(_route_list_lines))"
[[ -f "$PACK_APP_UNIT_DIR/$(un olivia family-2)" ]] && cmp -s "$H/apps/family/index.html" "$HO/apps/family-2/index.html" \
  && [[ ! -e "$HO/apps/family-2/data" ]] && grep -qx 'AS agent-olivia' "$TMP/as" \
  && ok_ "files copied AS the seat into its apps/family-2, with the seat's own app unit" || bad "install ($(ls "$PACK_APP_UNIT_DIR"))"
D="$HO/.claude/CLAUDE.md"
grep -qx '<!-- 5dive:app-note:family-2:begin -->' "$D" && grep -qx '## App: Family tree (https://family-2.box.example.com/)' "$D" \
  && grep -qx 'A week late: email the letters.' "$D" \
  && ok_ "the note is in olivia's instructions under a heading naming the app" || bad "note in doc ($(cat "$D" 2>&1))"
O=$(run cmd_route_import "$TMP/notes.gz" --agent=clone --as=notes2)
grep -q '^notes2 [0-9]* clone$' <<<"$(_route_list_lines)" \
  && grep -qxF 'ExecStart=/bin/sh -c "node server.js --port \"$$PORT\" --gc 50%%"' "$PACK_APP_UNIT_DIR/$(un clone notes2)" \
  && grep -qx "WorkingDirectory=$HC/apps/notes2" "$PACK_APP_UNIT_DIR/$(un clone notes2)" \
  && jq -e '.data.note_added == false' <<<"$O" >/dev/null && [[ ! -e "$HC/.codex/AGENTS.md" ]] \
  && ok_ "--agent: a start-command app runs as that agent, start byte for byte; no note, no instructions touched" || bad "notes import ($O; $(cat "$TMP/err"))"
O=$(run cmd_route_import "$G" --agent=ghost --as=g1)
jq -e '.error.message == "no agent '"'ghost'"' on this box"' <<<"$O" >/dev/null && ok_ "an agent that is not here is refused" || bad "ghost ($O)"
O=$( LEAD=""; run cmd_route_import "$G" --as=g1 )
jq -e '.error.message | test("pass --agent")' <<<"$O" >/dev/null && ok_ "no lead and no --agent: refused with the fix" || bad "no lead ($O)"

# a second move carries the note back out from the instructions
O=$(run cmd_route_export family-2 -o "$TMP/again.gz")
tar -xzOf "$TMP/again.gz" manifest.json | jq -e '.note == "Every day check data/last-tap.\nA week late: email the letters."' >/dev/null \
  && ok_ "exporting an imported app carries its note again (read from the instructions)" || bad "re-export note ($O)"

# route rm takes the note out, and leaves the rest of the file as it was
printf '\n# my own rule\n' >>"$D"
before=$(_route_app_doc_strip family-2 <"$D")
( JSON_MODE=1; _route_exec 1043 rm family-2 ) >/dev/null 2>&1
! grep -q 'app-note:family-2' "$D" && [[ "$(cat "$D")" == "$before" ]] && grep -qx '# my own rule' "$D" \
  && ! grep -q '^family-2 ' <<<"$(_route_list_lines)" \
  && ok_ "route rm takes the note out of the agent's instructions, the rest untouched" || bad "rm note ($(cat "$D"))"

# ── what import refuses ──────────────────────────────────────────────────────
mk(){ local d="$TMP/mk.$1"; rm -rf "$d"; mkdir -p "$d/apps/$3"; echo hi >"$d/apps/$3/index.html"; printf '%s' "$2" >"$d/manifest.json"
      [[ -z "${4:-}" ]] || printf '%s\n' "$4" >"$d/apps/$3/.env"; tar -czf "$TMP/$1.gz" -C "$d" .; }
mk two '{"appFormat":1,"apps":[{"name":"a"},{"name":"b"}]}' a
O=$(run cmd_route_import "$TMP/two.gz" --agent=clone); jq -e '.error.message == "an app .gz carries exactly one app"' <<<"$O" >/dev/null \
  && ok_ "an .gz with two apps is refused" || bad "two ($O)"
mk pack '{"packFormat":1,"agentName":"x","apps":[{"name":"a"}]}' a
O=$(run cmd_route_import "$TMP/pack.gz"); jq -e '.error.message | test("agent import")' <<<"$O" >/dev/null \
  && ok_ "an agent pack is sent to agent import" || bad "pack ($O)"
mk env '{"appFormat":1,"apps":[{"name":"envapp"}]}' envapp 'API_KEY=abcdefghijklmnopqrstuvwx'
O=$(run cmd_route_import "$TMP/env.gz" --agent=clone)
jq -e '.error.message | test("holds a secret")' <<<"$O" >/dev/null && [[ ! -e "$HC/apps/envapp" ]] \
  && ok_ "a .env in an app .gz is refused before anything is installed" || bad "env import ($O)"
mk bignote "$(jq -cn --arg n "$(head -c 3000 /dev/zero | tr '\0' a)" '{appFormat:1,apps:[{name:"a"}],note:$n}')" a
O=$(run cmd_route_import "$TMP/bignote.gz" --agent=clone); jq -e '.error.message | test("over 2048 bytes")' <<<"$O" >/dev/null \
  && ok_ "a note over 2 KB is refused" || bad "big note ($O)"
O=$(run cmd_route_import "http://example.com/a.gz"); jq -e '.error.message == "only https links are fetched"' <<<"$O" >/dev/null \
  && ok_ "http is refused: https only" || bad "http ($O)"
O=$(run cmd_route_import death-button); jq -e '.error.message == "no app '"'death-button'"' in the marketplace"' <<<"$O" >/dev/null \
  && ok_ "a slug the marketplace does not list answers not found, cleanly" || bad "slug ($O)"

# ── wiring ───────────────────────────────────────────────────────────────────
cd - >/dev/null
grep -qx '  src/cmd_route_app.sh' build.sh && ok_ 'build.sh bundles cmd_route_app.sh' || bad 'build list'
grep -q 'export|import|inspect) "cmd_route_$sub" "$@"; return ;;' src/cmd_route.sh && ok_ 'route dispatches export/import/inspect' || bad 'dispatch'
printf '\n%d passed, %d failed\n' "$P" "$F"
(( F == 0 ))
