#!/usr/bin/env bash
# DIVE-12045 — the saved-key guard reaches every claude and codex agent on a
# customer's server: one rule of the mod plugin's guard, as a plain command hook.
# The rule itself is graded in 5dive-plugins (test/dive12045-key-guard.test.ts);
# this grades that it is staged, wired, and never the reason an agent stops.
#
#   J  the one jq filter: adds, re-points, takes out, keeps every other hook
#   C  the wired command: passes a refusal through, and a missing file lets the call run
#   V  agent _wire_key_guard over existing seats, both kinds; a second pass changes nothing
#   B  the codex block is byte for byte what 5dive-agent-start writes at boot, and it
#      moves the update's restart fingerprint (that is how a codex seat gets it tonight)
#   S  install.sh stages those files only, and a miss keeps the previous copy
#   W  the four places that call it
#   M  mutants: each named arm goes red without its line
#
# Run: bash tests/dive12045_key_guard_unit.sh   (no root, no network)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
TMP="$(mktemp -d /tmp/d12045.XXXXXX)"
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
is()    { [[ "$2" == "$3" ]] && ok_t "$1" || bad_t "$1" "want [$2] got [$3]"; }
fn_of() { sed -n "/^$1() {/,/^}/p" "$2"; }

# ── the shipped code, taken out of its files ────────────────────────────────
KEY_GUARD_DIR="$TMP/lib/mod/key-guard"
export BOX_CONFIG="$TMP/box.json"; echo '{}' >"$BOX_CONFIG"
eval "$(fn_of key_guard_on src/lib/agent_setup.sh)"
eval "$(grep '^key_guard_command() {' src/lib/agent_setup.sh)"
eval "$(sed -n "/^KEY_GUARD_HOOK_JQ='/,/end'\$/p" src/lib/agent_setup.sh)"
verb=$(fn_of cmd_agent_wire_key_guard src/cmd_agent.sh)
eval "$verb"
require_root() { :; }
warn() { printf 'warn: %s\n' "$1"; }
ok() { printf '%s\n' "$1"; }
fail() { printf 'fail: %s\n' "$2"; exit 1; }
E_USAGE=2
mkdir -p "$KEY_GUARD_DIR/hooks" "$KEY_GUARD_DIR/.codex-plugin"
H="$KEY_GUARD_DIR/hooks/key-guard.sh"
printf '#!/usr/bin/env bash\nin=$(cat)\n[[ "$in" == *refuse* ]] || exit 0\necho "Not run" >&2\nexit 2\n' >"$H"; chmod 755 "$H"
echo '{"name":"key-guard","fivedive":{"codex_hooks":[{"event":"PreToolUse","command":"hooks/key-guard.sh","timeout":10}]}}' >"$KEY_GUARD_DIR/.codex-plugin/plugin.json"
CMD=$(key_guard_command)

# ── J ───────────────────────────────────────────────────────────────────────
f() { jq -c --arg c "$1" "$KEY_GUARD_HOOK_JQ"; }
s0='{"model":"m","hooks":{"Stop":[{"hooks":[{"type":"command","command":"s.sh"}]}],"PreToolUse":[{"matcher":"X","hooks":[{"type":"command","command":"mine.sh"}]}]}}'
s1=$(f "$CMD" <<<"$s0")
is "J1 added beside the owner's own hook, for Bash and Read" "X:mine.sh|Bash|Read:$CMD" \
  "$(jq -r '[.hooks.PreToolUse[] | "\(.matcher):\(.hooks[0].command)"] | join("|")' <<<"$s1")"
is "J1b other events and keys stay" "m s.sh" "$(jq -r '"\(.model) \(.hooks.Stop[0].hooks[0].command)"' <<<"$s1")"
is "J2 a second time changes nothing" "$s1" "$(f "$CMD" <<<"$s1")"
is "J3 an old path is replaced, not doubled" "$s1" "$(f "$CMD" <<<"$(f "exec /old/mod/key-guard/hooks/key-guard.sh" <<<"$s0")")"
is "J4 taken out again: the owner's file is as it was" "$s0" "$(f "" <<<"$s1")"
is "J5 empty settings" "$CMD" "$(f "$CMD" <<<'{}' | jq -r '.hooks.PreToolUse[0].hooks[0].command')"

# ── C ───────────────────────────────────────────────────────────────────────
run_cmd() { printf '%s' "$1" | sh -c "$CMD" 2>&1; echo "rc=$?"; }
is "C1 a refusal gets through: exit 2 and the reason" $'Not run\nrc=2' "$(run_cmd refuse)"
is "C2 any other call runs" "rc=0" "$(run_cmd fine)"
mv "$H" "$H.off"
is "C3 the file is gone: the call runs" "rc=0" "$(run_cmd refuse)"
key_guard_on; is "C4 ...and a new agent is not wired to it" 1 "$?"
mv "$H.off" "$H"
key_guard_on; is "C5 control: with the file it is on" 0 "$?"
echo '{"mod_seat":"on"}' >"$BOX_CONFIG"
key_guard_on; is "C6 a box with the whole guard gets no second one" 1 "$?"
echo '{}' >"$BOX_CONFIG"

# ── V ───────────────────────────────────────────────────────────────────────
export AGENT_HOME_ROOT="$TMP/home"
for n in cl own cx pane grok link; do mkdir -p "$AGENT_HOME_ROOT/agent-$n/.claude" "$AGENT_HOME_ROOT/agent-$n/.codex"; done
echo '{"model":"m"}' >"$AGENT_HOME_ROOT/agent-cl/.claude/settings.json"
echo "$s0" >"$AGENT_HOME_ROOT/agent-own/.claude/settings.json"
printf 'model = "g"\n\n[[hooks.PreToolUse]]\n\n[[hooks.PreToolUse.hooks]]\ntype = "command"\ncommand = "/home/me/own"\n' \
  | tee "$AGENT_HOME_ROOT/agent-cx/.codex/config.toml" >"$AGENT_HOME_ROOT/agent-pane/.codex/config.toml"
echo '{}' >"$AGENT_HOME_ROOT/agent-grok/.claude/settings.json"
echo '{}' >"$TMP/target.json"; ln -s "$TMP/target.json" "$AGENT_HOME_ROOT/agent-link/.claude/settings.json"
registry_read() { echo '{"agents":{"cl":{"channels":"telegram"},"own":{"type":"claude","channels":"none"},"cx":{"type":"codex","channels":"telegram,dashboard"},"pane":{"type":"codex","channels":"none"},"grok":{"type":"grok","channels":"telegram"},"link":{"type":"claude"}}}'; }
CX="$AGENT_HOME_ROOT/agent-cx/.codex/config.toml"; cp "$CX" "$TMP/cx.orig"

LIB_DIR="$TMP/nolib"; TYPE_PERSONA_FILE=(); skills_install_dirs_all() { :; }
eval "$(fn_of _agent_payload_fingerprint src/cmd_selfupdate.sh)"
before=$(_agent_payload_fingerprint "$AGENT_HOME_ROOT/agent-cx" "" codex)
is "V1 three seats changed" "saved-key guard: 3 agent(s) changed" "$(cmd_agent_wire_key_guard)"
after=$(_agent_payload_fingerprint "$AGENT_HOME_ROOT/agent-cx" "" codex)
has() { grep -c 'key-guard/hooks/key-guard.sh' "$1"; }
is "V2 claude, with and without a channel" "1 1" "$(has "$AGENT_HOME_ROOT/agent-cl/.claude/settings.json") $(has "$AGENT_HOME_ROOT/agent-own/.claude/settings.json")"
is "V3 codex behind a channel, once" 1 "$(has "$CX")"
is "V4 not: codex with no channel, another kind of agent, a link out of the home" "0 0 0" \
  "$(has "$AGENT_HOME_ROOT/agent-pane/.codex/config.toml") $(has "$AGENT_HOME_ROOT/agent-grok/.claude/settings.json") $(has "$TMP/target.json")"
is "V5 the files stay private" "600 600" "$(stat -c %a "$AGENT_HOME_ROOT/agent-cl/.claude/settings.json" "$CX" | xargs)"
is "V6 the next night changes nothing" "saved-key guard: 0 agent(s) changed" "$(cmd_agent_wire_key_guard)"

# ── B ───────────────────────────────────────────────────────────────────────
START=bin/5dive-agent-start
eval "$(grep -m1 '^CODEX_PLUGIN_HOOK_MARK=' "$START")"
eval "$(fn_of codex_plugin_hooks_sync "$START")"
NAME=fx; export FIVEDIVE_PLUGIN_STORE="$TMP/store"; mkdir -p "$TMP/store/enabled"; echo '{}' >"$TMP/store/installed.json"
cp "$TMP/cx.orig" "$TMP/boot.toml"
codex_plugin_hooks_sync "$TMP/boot.toml" "key-guard=$KEY_GUARD_DIR"
cmp -s "$TMP/boot.toml" "$CX" && ok_t "B1 the update writes exactly what the boot writes" || bad_t "B1" "$(diff "$TMP/boot.toml" "$CX")"
is "B2 the dispatcher is handed this command to trust" "$H" "${CODEX_PLUGIN_HOOK_CMDS[*]}"
python3 -I - "$CX" "$H" <<'PY' && ok_t "B3 valid TOML, the owner's hook and ours both load" || bad_t "B3"
import sys, tomllib
d = tomllib.load(open(sys.argv[1], "rb"))
got = [h["command"] for g in d["hooks"]["PreToolUse"] for h in g["hooks"]]
sys.exit(0 if got == ["/home/me/own", sys.argv[2]] else 1)
PY
[[ -n "$before" && -n "$after" && "$before" != "$after" ]] && ok_t "B4 the restart fingerprint moved" || bad_t "B4" "$before $after"
codex_plugin_hooks_sync "$TMP/boot.toml"
cmp -s "$TMP/boot.toml" "$TMP/cx.orig" && ok_t "B5 a boot without it takes it out" || bad_t "B5"
echo '{"mod_seat":"on"}' >"$BOX_CONFIG"
cmd_agent_wire_key_guard >/dev/null
is "V7 the whole guard turned on: claude seats lose this one, the owner's hook stays" "0 $s0" \
  "$(has "$AGENT_HOME_ROOT/agent-cl/.claude/settings.json") $(jq -c . "$AGENT_HOME_ROOT/agent-own/.claude/settings.json")"
echo '{}' >"$BOX_CONFIG"

# ── S ───────────────────────────────────────────────────────────────────────
SRC="$TMP/src/5dive-plugins-main/plugins/mod"
mkdir -p "$SRC/hooks" "$SRC/policy" "$SRC/key-guard/hooks" "$SRC/key-guard/.codex-plugin" "$SRC/.claude-plugin"
touch "$SRC/hooks/"{guard,codex-guard,register,panel}.ts "$SRC/hooks/hooks.json" "$SRC/policy/guard.json" "$SRC/.claude-plugin/plugin.json" \
  "$SRC/key-guard/hooks/key-guard.ts" "$SRC/key-guard/.codex-plugin/plugin.json"
cp "$H" "$SRC/key-guard/hooks/"; chmod 777 "$SRC/key-guard/hooks/key-guard.sh"
stage_src=$(sed -n '/^  _kg_tmp=\$(mktemp -d)$/,/^  rm -rf "\$_kg_tmp"$/p' install.sh)
eval "$(fn_of plugin_subtrees install.sh)"
stage() { # stage <tarball> -> what install.sh prints
  ( LIB_DIR="$TMP/lib2"; CODEX_PLUGIN_TARBALL="file://$1"; mkdir -p "$LIB_DIR"; eval "$stage_src" ) 2>&1; }
mkdir -p "$TMP/a/payload" "$TMP/b/payload"
tar -czf "$TMP/a/payload/plugins.tar.gz" -C "$TMP/src" 5dive-plugins-main
is "S1 staged" "saved-key guard" "$(stage "$TMP/a/payload/plugins.tar.gz")"
want="hooks/codex-guard.ts hooks/guard.ts key-guard/.codex-plugin/plugin.json key-guard/hooks/key-guard.sh key-guard/hooks/key-guard.ts policy/guard.json"
is "S2 those files and no other part of the plugin" "$want" "$(cd "$TMP/lib2/mod" && find . -type f -printf '%P\n' | LC_ALL=C sort | xargs)"
is "S3 every agent can run it, none can write it" "755 0" "$(stat -c %a "$TMP/lib2/mod/key-guard/hooks/key-guard.sh") $(find "$TMP/lib2/mod" -perm /022 | wc -l)"
rm -rf "$SRC/key-guard"; tar -czf "$TMP/b/payload/plugins.tar.gz" -C "$TMP/src" 5dive-plugins-main
out=$(stage "$TMP/b/payload/plugins.tar.gz")
[[ "$out" == warn:*"previous copy"* && -x "$TMP/lib2/mod/key-guard/hooks/key-guard.sh" ]] && ok_t "S4 a tarball without it: said, and the copy here stays" || bad_t "S4" "$out"

# ── W ───────────────────────────────────────────────────────────────────────
l=$(grep -nF 'settings=$(jq --arg c "$(key_guard_command)" "$KEY_GUARD_HOOK_JQ" <<<"$settings")' src/lib/agent_setup.sh | cut -d: -f1)
[[ -n "$l" && "$(head -n "$l" src/lib/agent_setup.sh | grep -oE '^[a-z_]+\(\) \{' | tail -1)" == 'preseed_claude_agent() {' ]] \
  && ok_t "W1 a new claude agent is made with it" || bad_t "W1"
grep -qF 'cmd_agent_wire_key_guard "$@" ;;' src/main.sh && ok_t "W2 the verb is dispatched" || bad_t "W2"
st=$(grep -n '"$LIB_DIR/mod.new" "$LIB_DIR/mod"' install.sh | cut -d: -f1); wi=$(grep -n '"$BIN_DIR/5dive" agent _wire_key_guard >' install.sh | cut -d: -f1)
[[ -n "$st" && -n "$wi" && $st -lt $wi ]] && ok_t "W3 every update stages it, then wires it" || bad_t "W3" "$st $wi"
kg=$(grep -n '_cph_extra+=("key-guard=$_kg_dir")' "$START" | cut -d: -f1); sy=$(grep -n 'codex_plugin_hooks_sync "$AGENT_CODEX_HOME/config.toml"' "$START" | cut -d: -f1)
[[ -n "$kg" && -n "$sy" && $kg -lt $sy ]] && grep -q 'codex_dispatcher_enabled.*mod_seat.*!= on' <<<"$(sed -n "$((kg-3)),$((kg))p" "$START" | tr -d '\n')" \
  && ok_t "W4 every codex boot behind a channel wires it, not beside the whole guard" || bad_t "W4" "$kg $sy"

# ── M ───────────────────────────────────────────────────────────────────────
is "M1 without the file test, a removed folder is an error on every call (C3)" "rc=127" \
  "$(printf refuse | sh -c "exec $TMP/gone/key-guard.sh" 2>/dev/null; echo "rc=$?")"
cp "$TMP/cx.orig" "$CX"
( eval "$(sed 's/ && ! -L "$file"//' <<<"$verb")"; cmd_agent_wire_key_guard >/dev/null )
[[ ! -L "$AGENT_HOME_ROOT/agent-link/.claude/settings.json" ]] && ok_t "M2 without the link test, a linked file is followed (V4)" || bad_t "M2"
cp "$TMP/cx.orig" "$CX"
( eval "$(sed 's/ && "$chans" == bridge//' <<<"$verb")"; cmd_agent_wire_key_guard >/dev/null )
is "M3 without the channel test, a codex seat nobody can answer is wired (V4)" 1 "$(has "$AGENT_HOME_ROOT/agent-pane/.codex/config.toml")"

echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
