#!/usr/bin/env bash
# DIVE-9723 — `agent import --allow-hooks` must ADD a pack's hooks to the seat's,
# never replace them.
#
# THE BUG THIS GUARDS (box bug 1798): cmd_create writes 5dive's own hooks into a
# claude seat's settings.json — SessionStart (resume context, DIVE-726) and, on a
# seat with no channel, the PreToolUse headless-question guard (DIVE-4293). The
# import then layered the pack with `. + {hooks:$hooks}`, which swaps the WHOLE
# hooks object, so a pack carrying one Stop hook cost the agent both. The same
# line did `+ {enabledPlugins:$plugins}`, which could drop the seat's channel
# plugin the same way.
#
# Runs the import's OWN jq program (_pack_claude_settings_jq), not a copy of it,
# over settings shaped the way agent_setup.sh writes them. No root, no network.
# Run: bash tests/pack_import_hooks_merge_unit.sh
set -uo pipefail

# DIVE-2211: name the tree this harness grades. No 2>/dev/null — the helper's
# stderr line IS the payload.
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; echo "HARNESS-RC=$rc"' EXIT   # DIVE-2692
cd "$(dirname "$0")/.." || exit 1
SRC=src

for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/models.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
# cmd_pack.sh is function-defs-only at source time.
# shellcheck source=/dev/null
source "$SRC/cmd_pack.sh"
set +e   # header.sh enabled `set -e`; arms probe non-zero paths

pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
no()  { printf '  FAIL %s\n' "$1"; fail=$((fail+1)); }
is()  { [[ "$2" == "$3" ]] && ok "$1" || no "$1 (got '$2', want '$3')"; }

if ! declare -F _pack_claude_settings_jq >/dev/null; then
  no "cmd_pack.sh has no _pack_claude_settings_jq — the import still swaps hooks/plugins whole (pre-DIVE-9723 tree)"
  printf '\n%d passed, %d failed\n' "$pass" "$fail"
  exit 1
fi

# layer <cur-settings> <pack-hooks> <pack-plugins> -> the settings an import writes
layer() {
  jq -n --argjson cur "$1" --arg model "" --arg effort "" --argjson effort_ids '[]' \
        --argjson hooks "$2" --argjson plugins "$3" "$(_pack_claude_settings_jq)"
}

SS='/usr/local/lib/5dive/sessionstart-resume-context.sh'
GUARD='/usr/local/lib/5dive/pretool-headless-question.sh'
# A no-channel seat, as agent_setup.sh writes it (SessionStart + headless guard).
SEAT_HEADLESS=$(jq -cn --arg ss "$SS" --arg g "$GUARD" '{
  hooks: {
    SessionStart: [{hooks: [{type: "command", command: $ss, timeout: 10}]}],
    PreToolUse:   [{matcher: "AskUserQuestion|ExitPlanMode",
                    hooks: [{type: "command", command: $g, timeout: 10}]}]
  }}')
# A telegram seat: channel plugin enabled, SessionStart only (no guard).
SEAT_TG=$(jq -cn --arg ss "$SS" '{
  enabledPlugins: {"telegram@5dive-plugins": true},
  hooks: {SessionStart: [{hooks: [{type: "command", command: $ss, timeout: 10}]}]}}')
# The pack from bug 1798's shape: a Stop hook, plus a PreToolUse group of its own.
PACK_HOOKS='{
  "Stop":       [{"hooks": [{"type": "command", "command": "/opt/felix/on-stop.sh"}]}],
  "PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "/opt/felix/pre-bash.sh"}]}]
}'

echo "== 1. --allow-hooks on a no-channel seat: 5dive's hooks stay, the pack's are added =="
R1=$(layer "$SEAT_HEADLESS" "$PACK_HOOKS" '[]')
is "SessionStart resume hook kept"  "$(jq -r '.hooks.SessionStart[0].hooks[0].command' <<<"$R1")" "$SS"
is "headless-question guard kept"   "$(jq -r --arg g "$GUARD" '[.hooks.PreToolUse[] | select(.hooks[0].command == $g)] | length' <<<"$R1")" "1"
is "pack Stop hook added"           "$(jq -r '.hooks.Stop[0].hooks[0].command' <<<"$R1")" "/opt/felix/on-stop.sh"
is "pack PreToolUse group added"    "$(jq -r '[.hooks.PreToolUse[] | select(.matcher == "Bash")] | length' <<<"$R1")" "1"
is "guard first, pack group after"  "$(jq -r '[.hooks.PreToolUse[].matcher] | join(",")' <<<"$R1")" "AskUserQuestion|ExitPlanMode,Bash"
is "no enabledPlugins invented"     "$(jq -r 'has("enabledPlugins")' <<<"$R1")" "false"

echo "== 2. the same pack again over it: nothing doubles =="
R2=$(layer "$R1" "$PACK_HOOKS" '[]')
is "re-import is a no-op"           "$(jq -S . <<<"$R2")" "$(jq -S . <<<"$R1")"
is "Stop has one group"             "$(jq -r '.hooks.Stop | length' <<<"$R2")" "1"
is "PreToolUse has two groups"      "$(jq -r '.hooks.PreToolUse | length' <<<"$R2")" "2"

echo "== 3. negative control: WITHOUT --allow-hooks the import passes {} and the seat is untouched =="
R3=$(layer "$SEAT_HEADLESS" '{}' '[]')
is "seat settings byte-identical"   "$(jq -S . <<<"$R3")" "$(jq -S . <<<"$SEAT_HEADLESS")"
# The strip that turns a pack's hooks into {} is cmd_import's, and must stay ahead
# of the merge (DIVE-995). Graded behaviourally in tests/pack_disclosure_unit.sh;
# here we only pin that the gate and its warning still exist in cmd_import.
grep -q 'if (( ! allow_hooks )) && { (( disc_hooks > 0 )) || \[\[ "\$disc_hooks_nonempty" == "true" \]\]; }; then' "$SRC/cmd_pack.sh" \
  && ok "the --allow-hooks strip gate is still in cmd_import" || no "the --allow-hooks strip gate is gone from cmd_import"
grep -q "stripped the pack's hooks (arbitrary shell auto-run on tool events)" "$SRC/cmd_pack.sh" \
  && ok "the strip warning is still printed" || no "the strip warning is gone"

echo "== 4. an exported pack carries its source seat's 5dive hooks verbatim: no double SessionStart =="
EXPORTED=$(jq -c '.hooks + {Stop: [{hooks: [{type: "command", command: "/opt/felix/on-stop.sh"}]}]}' <<<"$SEAT_HEADLESS")
R4=$(layer "$SEAT_HEADLESS" "$EXPORTED" '[]')
is "SessionStart once"              "$(jq -r '.hooks.SessionStart | length' <<<"$R4")" "1"
is "guard once"                     "$(jq -r '.hooks.PreToolUse | length' <<<"$R4")" "1"
is "Stop added"                     "$(jq -r '.hooks.Stop | length' <<<"$R4")" "1"

echo "== 5. edge shapes =="
R5=$(layer '{}' "$PACK_HOOKS" '[]')
is "seat with no hooks gets the pack's" "$(jq -r '.hooks | keys | join(",")' <<<"$R5")" "PreToolUse,Stop"
R6=$(layer "$SEAT_HEADLESS" '{"Stop": "not-an-array", "Notification": [{"hooks": [{"type": "command", "command": "x"}]}]}' '[]')
is "a non-array event is left out"  "$(jq -r '.hooks | has("Stop")' <<<"$R6")" "false"
is "a valid event beside it lands"  "$(jq -r '.hooks.Notification | length' <<<"$R6")" "1"

echo "== 6. plugins merge too: the seat's channel plugin survives a pack's list =="
R7=$(layer "$SEAT_TG" '{}' '{"felix-tools@mkt": true}')
is "telegram channel plugin kept"   "$(jq -r '.enabledPlugins["telegram@5dive-plugins"]' <<<"$R7")" "true"
is "pack plugin added"              "$(jq -r '.enabledPlugins["felix-tools@mkt"]' <<<"$R7")" "true"
R8=$(layer "$SEAT_TG" '{}' '{"telegram@5dive-plugins": false}')
is "a pack cannot switch the seat's channel off" "$(jq -r '.enabledPlugins["telegram@5dive-plugins"]' <<<"$R8")" "true"
R9=$(layer "$SEAT_HEADLESS" '{}' '{"telegram@5dive-plugins": true, "discord@claude-plugins-official": true, "dashboard@5dive-plugins": true}')
is "nor switch a channel on a seat created without it" "$(jq -r 'has("enabledPlugins")' <<<"$R9")" "false"
R10=$(layer "$SEAT_TG" '{}' '["felix-tools@mkt", {"name": "other@mkt"}]')
is "a name-array manifest becomes an object" "$(jq -r '.enabledPlugins | type' <<<"$R10")" "object"
is "both names enabled, channel kept" "$(jq -r '.enabledPlugins | keys | join(",")' <<<"$R10")" "felix-tools@mkt,other@mkt,telegram@5dive-plugins"

echo "== 7. STRUCTURAL: cmd_import runs this program and no whole-object swap is left =="
grep -q '"$(_pack_claude_settings_jq)"' "$SRC/cmd_pack.sh" \
  && ok "cmd_import writes settings through _pack_claude_settings_jq" || no "cmd_import no longer uses _pack_claude_settings_jq"
grep -qE '\{hooks:\$hooks\}|\{enabledPlugins:\$plugins\}' "$SRC/cmd_pack.sh" \
  && no "a whole-object hooks/enabledPlugins swap is back in cmd_pack.sh" || ok "no whole-object hooks/enabledPlugins swap"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
