#!/usr/bin/env bash
# DIVE-9646 — a box plugin's own Codex hooks (fivedive.codex_hooks) on a Codex seat.
#
# Claude seats get a plugin's hooks through the plugin system. Codex has no plugin
# hook loader, so 5dive-agent-start writes each ENABLED plugin's declared hooks into
# the seat's config.toml on every boot (codex_plugin_hooks_sync).
#
#   H1-H3  hooks land as Codex [[hooks.<Event>]] tables; .ts runs under bun; the
#          file is valid TOML that the real codex binary loads (when installed)
#   H4     a restart changes nothing (byte-identical)
#   H5     a disabled plugin's hooks are taken out; the owner's and telegram's stay
#   H6     a moved plugin dir is re-pointed, never duplicated
#   H7     refused: a path out of the plugin, a missing file, a non-executable, an
#          event 5dive does not wire
#   H8     CODEX_PLUGIN_HOOK_CMDS is exactly what was wired (the dispatcher trusts it)
#   H9e-f  the Telegram bridge's own manifest hook (DIVE-10452), dispatcher seats only
#   W1-W2  agent-start calls it on every codex boot and hands the list to the dispatcher
#   M1     mutant: without the drop step a disabled plugin's hook survives (H5 grades)
#
# Run: bash tests/dive9646_codex_plugin_hooks_unit.sh   (no root, no network)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
TMP="$(mktemp -d /tmp/d9646.XXXXXX)"
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
START=bin/5dive-agent-start
PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
fn_of() { sed -n "/^$1() {/,/^}/p" "$2"; }

eval "$(grep -m1 '^CODEX_PLUGIN_HOOK_MARK=' "$START")"
src_fn=$(fn_of codex_plugin_hooks_sync "$START")
[[ -n "$src_fn" ]] || { bad_t "codex_plugin_hooks_sync not found in $START"; echo "PASS=$PASS FAIL=$FAIL"; exit 1; }
eval "$src_fn"
NAME=fixture

P="$TMP/plugins"; mkdir -p "$P/enabled"; export FIVEDIVE_PLUGIN_STORE="$P"; echo '{}' >"$P/installed.json"
fixture() { # fixture <key> <plugin> <enabled> <fivedive json>
  mkdir -p "$P/enabled/$1/.claude-plugin" "$P/enabled/$1/hooks"
  jq -n --arg p "$2" --argjson f "$4" '{name:$p, version:"0.0.1", fivedive:$f}' >"$P/enabled/$1/.claude-plugin/plugin.json"
  jq --arg k "$1" --arg p "$2" --argjson e "$3" '.[$k] = {plugin:$p, marketplace:"m", enabled:$e}' "$P/installed.json" >"$P/i.tmp" && mv "$P/i.tmp" "$P/installed.json"
}
set_enabled() { jq --arg k "$1" --argjson e "$2" '.[$k].enabled = $e' "$P/installed.json" >"$P/i.tmp" && mv "$P/i.tmp" "$P/installed.json"; }

fixture browser@m browser true '{"codex_hooks":[{"event":"PostToolUse","command":"hooks/fetch-nudge","timeout":5},{"event":"Stop","command":"hooks/finish-check","timeout":10}]}'
printf '#!/bin/sh\nexit 0\n' >"$P/enabled/browser@m/hooks/fetch-nudge"; cp "$P/enabled/browser@m/hooks/fetch-nudge" "$P/enabled/browser@m/hooks/finish-check"
chmod +x "$P/enabled/browser@m/hooks/"*
fixture mod@m mod true '{"codex_hooks":[{"event":"PreToolUse","command":"hooks/codex-guard.ts"}]}'
touch "$P/enabled/mod@m/hooks/codex-guard.ts"
fixture bad@m bad true '{"codex_hooks":[{"event":"PreToolUse","command":"../mod@m/hooks/codex-guard.ts"},{"event":"PreToolUse","command":"hooks/missing"},{"event":"PreToolUse","command":"hooks/noexec"},{"event":"Notification","command":"hooks/ok"},"junk"]}'
touch "$P/enabled/bad@m/hooks/noexec"; printf '#!/bin/sh\n' >"$P/enabled/bad@m/hooks/ok"; chmod +x "$P/enabled/bad@m/hooks/ok"
fixture plain@m plain true '{}'

CFG="$TMP/codex/config.toml"; mkdir -p "$TMP/codex"
cat >"$CFG" <<'TOML'
model = "gpt-x"

[mcp_servers.telegram]
command = "bun"
args = ["/srv/telegram-codex/server.ts"]

[[hooks.Stop]]

[[hooks.Stop.hooks]]
type = "command"
command = "bun /srv/telegram-codex/hooks/notify-stop.ts"
async = false

[[hooks.PreToolUse]]
matcher = "owner"

[[hooks.PreToolUse.hooks]]
type = "command"
command = "/home/me/my-own-hook"
TOML
cp "$CFG" "$TMP/orig.toml"

codex_plugin_hooks_sync "$CFG" 2>"$TMP/err"
FN="$P/enabled/browser@m/hooks/fetch-nudge"; FC="$P/enabled/browser@m/hooks/finish-check"; MG="$P/enabled/mod@m/hooks/codex-guard.ts"

# --- H1-H3 --------------------------------------------------------------------
toml_cmds() { # toml_cmds <event> -> every hook command under that event, one per line
  python3 -I - "$CFG" "$1" <<'PY'
import sys, tomllib
d = tomllib.load(open(sys.argv[1], "rb"))
for g in d.get("hooks", {}).get(sys.argv[2], []):
    for h in g.get("hooks", []):
        print(h.get("command"), h.get("timeout", "-"))
PY
}
if python3 -I -c 'import tomllib' 2>/dev/null; then
  post=$(toml_cmds PostToolUse); stop=$(toml_cmds Stop); pre=$(toml_cmds PreToolUse)
  [[ "$post" == "$FN 5" ]] && ok_t "H1 browser's PostToolUse hook is a Codex hook table, timeout kept" || bad_t "H1" "$post"
  [[ "$stop" == *"bun /srv/telegram-codex/hooks/notify-stop.ts -"* && "$stop" == *"$FC 10"* ]] \
    && ok_t "H1b its Stop hook sits beside telegram's, both load" || bad_t "H1b" "$stop"
  [[ "$pre" == *"bun $MG 30"* && "$pre" == *"/home/me/my-own-hook"* ]] \
    && ok_t "H2 a .ts hook runs under bun, default timeout 30; the owner's own hook stays" || bad_t "H2" "$pre"
else
  bad_t "H1-H2 python3 tomllib missing: cannot parse the TOML"
fi
CODEX_BIN_REAL=$(command -v codex || true)
if [[ -n "$CODEX_BIN_REAL" ]]; then
  out=$(CODEX_HOME="$TMP/codex" timeout 30 codex features list 2>&1); rc=$?
  [[ $rc == 0 && "$out" == *hooks* ]] && ok_t "H3 the real codex binary loads the written config.toml" || bad_t "H3 codex refused the config" "rc=$rc ${out:0:300}"
else
  ok_t "H3 (skipped: no codex binary here; tomllib parse above is the check)"
fi

# --- H4 -----------------------------------------------------------------------
cp "$CFG" "$TMP/first.toml"
codex_plugin_hooks_sync "$CFG" 2>/dev/null
cmp -s "$CFG" "$TMP/first.toml" && ok_t "H4 a restart leaves config.toml byte-identical" || bad_t "H4" "$(diff "$TMP/first.toml" "$CFG")"

# --- H5 -----------------------------------------------------------------------
set_enabled browser@m false; set_enabled mod@m false; set_enabled bad@m false
codex_plugin_hooks_sync "$CFG" 2>/dev/null
cmp -s "$CFG" "$TMP/orig.toml" && ok_t "H5 with every plugin off, config.toml is back to the owner's bytes" \
  || bad_t "H5" "$(diff "$TMP/orig.toml" "$CFG")"
set_enabled browser@m true; set_enabled mod@m true; set_enabled bad@m true

# --- H6 -----------------------------------------------------------------------
codex_plugin_hooks_sync "$CFG" 2>/dev/null
mv "$P/enabled/browser@m" "$P/enabled/browser@m2"
jq '.["browser@m2"] = .["browser@m"] | del(.["browser@m"])' "$P/installed.json" >"$P/i.tmp" && mv "$P/i.tmp" "$P/installed.json"
codex_plugin_hooks_sync "$CFG" 2>/dev/null
n_old=$(grep -c "enabled/browser@m/" "$CFG"); n_new=$(grep -c "enabled/browser@m2/hooks/fetch-nudge\"" "$CFG")
[[ $n_old == 0 && $n_new == 1 ]] && ok_t "H6 a moved plugin dir is re-pointed, once" || bad_t "H6" "old=$n_old new=$n_new"
FN="$P/enabled/browser@m2/hooks/fetch-nudge"; FC="$P/enabled/browser@m2/hooks/finish-check"

# --- H7 -----------------------------------------------------------------------
err=$(cat "$TMP/err")
! grep -q 'enabled/bad@m' "$CFG" && ok_t "H7 nothing of the bad plugin is wired" || bad_t "H7" "$(grep 'bad@m' "$CFG")"
[[ "$err" == *"'../mod@m/hooks/codex-guard.ts' is not a file inside the plugin"* && "$err" == *"'hooks/missing' is not a file inside the plugin"* \
   && "$err" == *"'hooks/noexec' is not executable"* && "$err" == *"event 'Notification' is not one 5dive wires"* ]] \
  && ok_t "H7b each refusal is said out loud" || bad_t "H7b" "$err"

# --- H8 -----------------------------------------------------------------------
got=$(printf '%s\n' "${CODEX_PLUGIN_HOOK_CMDS[@]}" | sort); want=$(printf '%s\n' "$FN" "$FC" "bun $MG" | sort)
[[ "$got" == "$want" ]] && ok_t "H8 CODEX_PLUGIN_HOOK_CMDS is exactly the wired commands" || bad_t "H8" "got=$got want=$want"

# --- H9: a channel plugin the seat runs from outside the store (the web chat) ----
DB="$TMP/lib/dashboard"; mkdir -p "$DB/.claude-plugin" "$DB/hooks"
jq -n '{name:"dashboard", fivedive:{codex_hooks:[{event:"Stop",command:"hooks/codex-turn-end.ts",timeout:5}]}}' >"$DB/.claude-plugin/plugin.json"
touch "$DB/hooks/codex-turn-end.ts"
codex_plugin_hooks_sync "$CFG" "dashboard=$DB" 2>/dev/null
[[ $(grep -c "^command = \"bun $DB/hooks/codex-turn-end.ts\"$" "$CFG") == 1 && $(grep -c "5dive-codex-plugin-hook: dashboard Stop" "$CFG") == 1 ]] \
  && ok_t "H9 a channel plugin dir passed as <plugin>=<dir> is wired too" || bad_t "H9" "$(grep -n dashboard "$CFG")"
codex_plugin_hooks_sync "$CFG" 2>/dev/null
! grep -q "codex-turn-end" "$CFG" && ok_t "H9b ...and taken out when the seat stops running that channel" || bad_t "H9b"
grep -q '_cph_extra+=("dashboard=$_c")' "$START" && ok_t "H9c agent-start passes the dashboard dir on a seat with the web chat" || bad_t "H9c"
grep -q '_cph_extra+=("mod=$_mod_dir")' "$START" && grep -q '.mod_seat // empty' "$START" \
  && ok_t "H9d ...and the mod guard's dir when the box seats mod (box.json mod_seat on)" || bad_t "H9d"
codex_plugin_hooks_sync "$CFG" 2>/dev/null
# DIVE-10452: the Telegram bridge (a .codex-plugin manifest, staged outside the
# store) wires its wait-loop guard the same way, on dispatcher seats only.
TC="$TMP/lib/telegram-codex"; mkdir -p "$TC/.codex-plugin" "$TC/hooks"
jq -n '{name:"telegram-codex", fivedive:{codex_hooks:[{event:"PreToolUse",command:"hooks/wait-loop-guard.ts",timeout:5}]}}' >"$TC/.codex-plugin/plugin.json"
touch "$TC/hooks/wait-loop-guard.ts"
codex_plugin_hooks_sync "$CFG" "telegram-codex=$TC" 2>/dev/null
[[ $(grep -c "^command = \"bun $TC/hooks/wait-loop-guard.ts\"$" "$CFG") == 1 && " ${CODEX_PLUGIN_HOOK_CMDS[*]} " == *" bun $TC/hooks/wait-loop-guard.ts "* ]] \
  && ok_t "H9e a .codex-plugin manifest passed as <plugin>=<dir> is wired and handed to the dispatcher" || bad_t "H9e" "$(grep -n telegram "$CFG")"
blk=$(grep -n -A4 'DIVE-10452: the Telegram bridge' "$START"; grep -n '_cph_extra+=("telegram-codex=$_c")' "$START")
grep -q 'if \[\[ ",$CHANNELS," == \*",telegram,"\* \]\] && codex_dispatcher_enabled "$CHANNELS"; then' "$START" \
  && grep -q '_cph_extra+=("telegram-codex=$_c")' "$START" \
  && ok_t "H9f agent-start passes the telegram-codex dir on a dispatcher seat with Telegram" || bad_t "H9f" "$blk"
codex_plugin_hooks_sync "$CFG" 2>/dev/null

# --- W ------------------------------------------------------------------------
call=$(grep -nF 'codex_plugin_hooks_sync "$AGENT_CODEX_HOME/config.toml" "${_cph_extra[@]}"' "$START" | cut -d: -f1)
mem=$(grep -n 'codex_ensure_feature "$AGENT_CODEX_HOME/config.toml" memories' "$START" | cut -d: -f1)
ovr=$(grep -n '^  CODEX_OVERRIDE="export CODEX_HOME=' "$START" | cut -d: -f1)
[[ -n "$call" && -n "$mem" && -n "$ovr" && $call -gt $mem && $call -lt $ovr ]] \
  && ok_t "W1 called on every codex boot, beside the memories feature (not behind a channel)" || bad_t "W1" "call=$call mem=$mem"
grep -q 'for _h in "${CODEX_PLUGIN_HOOK_CMDS\[@\]}"; do _trust=$(jq -c --arg c "$_h"' "$START" \
  && ok_t "W2 the dispatcher is told to trust exactly these commands" || bad_t "W2"

# --- M1 -----------------------------------------------------------------------
mut=$(sed 's/index($0, b) == 1 { skip = 1; next }/index($0, b) == 1 { next }/' <<<"$src_fn")
[[ "$mut" != "$src_fn" ]] || bad_t "M1 the mutation did not land"
( eval "$mut"; set_enabled mod@m false; codex_plugin_hooks_sync "$CFG" 2>/dev/null; grep -q "codex-guard.ts" "$CFG" ) \
  && ok_t "M1 without the drop step a disabled plugin's hook survives (H5 is not vacuous)" || bad_t "M1 mutant did not survive"

echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
