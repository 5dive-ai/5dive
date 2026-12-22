#!/usr/bin/env bash
# TIER: core — pure bash + awk, no tmux, no agent, no network (<1s).
# DIVE-9634 unit: a codex seat carries the owner's autonomy mode (yolo/full).
#
# Claude gets yolo/full as --append-system-prompt, which survives /clear. Codex
# has no such flag and the mode used to be "ignored" on it. 5dive-agent-start
# now writes the SAME directive into a marker block of ~/.codex/AGENTS.md at
# every start (codex re-reads that file for every new session and thread).
# Runs the REAL function and block, extracted from the real script by their
# exact first lines, against a fake $HOME.
#   bash tests/codex_autonomy_unit.sh
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.."
START=bin/5dive-agent-start
TMP="$(mktemp -d "${TMPDIR:-/tmp}/codex-autonomy-unit.XXXXXX")"
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT

pass=0; fail=0
check() { if [[ "$2" == "$3" ]]; then echo "ok: $1"; pass=$((pass+1)); else echo "FAIL: $1 (want=$3 got=$2)"; fail=$((fail+1)); fi; }

FN_MARK='autonomy_directive() { # autonomy_directive <mode>'
BLK_MARK='if [[ "$TYPE" == codex && -d "$HOME/.codex" ]]; then  # DIVE-9634 autonomy block'
OR_MARK='if [[ "$TYPE" == "codex" && -d "$HOME/.codex" ]]; then'
extract() { awk -v m="$2" -v end="$3" '$0 == m {on=1} on {print} on && $0 == end {exit}' "$1"; }
FN="$(extract "$START" "$FN_MARK" "}")"
BLOCK="$(extract "$START" "$BLK_MARK" "fi")"
ORBLOCK="$(extract "$START" "$OR_MARK" "fi")"
check "function marker present exactly once" "$(grep -cFx "$FN_MARK" "$START")" "1"
check "block marker present exactly once" "$(grep -cFx "$BLK_MARK" "$START")" "1"
check "extracted block is non-empty and closed" \
  "$([[ -n "$BLOCK" && "$(tail -1 <<<"$BLOCK")" == "fi" ]] && echo yes || echo no)" "yes"

# The claude path and the codex path read ONE text: the claude ARGS lines call
# the same function, so the two harnesses can never drift.
check "claude yolo uses the shared directive" \
  "$(grep -c 'ARGS+=(--append-system-prompt "$(autonomy_directive yolo)")' "$START")" "1"
check "claude full uses the shared directive" \
  "$(grep -c 'ARGS+=(--append-system-prompt "$(autonomy_directive full)")' "$START")" "1"
eval "$FN"
check "yolo keeps the hard gates" "$(autonomy_directive yolo | grep -c 'HARD GATE')" "1"
check "son-of-anton is yolo" "$(autonomy_directive son-of-anton)" "$(autonomy_directive yolo)"
# DIVE-11268: keys and logins inside the team are not a gate; access for an outsider still is.
check "yolo: access for an outsider is a gate" "$(autonomy_directive yolo | grep -c 'HARD GATE: .* giving anyone outside the team a login, key or access · ')" "1"
check "yolo: keys inside the team are not a gate" "$(autonomy_directive yolo | grep -c 'Keys and logins inside the team are not a gate: .*Ask only for one you cannot get yourself')" "1"
check "full is YOLO team freedom" "$(autonomy_directive FULL | grep -c '^AUTONOMY MODE: full')" "1"
check "standard is empty" "$(autonomy_directive standard)" ""
check "unknown is empty" "$(autonomy_directive bogus)" ""

BASE='<!-- 5dive:codex-operating-baseline:begin v1 -->
# 5dive managed operating baseline
body
<!-- 5dive:codex-operating-baseline:end -->'
PACK='# Pack section
You are Anna, the bookkeeper.'
ORIG="$PACK

$BASE"

home() { local h="$TMP/$1"; mkdir -p "$h/.codex" "$h/.claude"; printf '%s' "$h"; }
# boot <home> <type> <autonomy> [block]: one agent start, under set -e like the real script
boot() {
  ( set -euo pipefail; HOME="$1"; TYPE="$2"; AGENT_AUTONOMY="$3"; eval "$FN"; eval "${4:-$BLOCK}" ) 2>"$1/.stderr"
  echo "$?"
}
A() { printf '%s' "$1/.codex/AGENTS.md"; }

# 1. full: the directive is in the instructions codex loads, above the baseline
h=$(home full); printf '%s\n' "$ORIG" >"$(A "$h")"
check "boot exits 0" "$(boot "$h" codex full)" "0"
check "full directive in AGENTS.md" "$(grep -c '^AUTONOMY MODE: full' "$(A "$h")")" "1"
check "pack head kept byte for byte" \
  "$(head -c "$(printf '%s\n' "$PACK" | wc -c)" "$(A "$h")" | cmp -s - <(printf '%s\n' "$PACK") && echo yes || echo no)" "yes"
check "block sits right above the baseline" \
  "$(awk '/5dive:autonomy:end/ {e=NR} /5dive:codex-operating-baseline:begin/ {b=NR} END {print b-e}' "$(A "$h")")" "2"
check "baseline kept" "$(grep -c 'codex-operating-baseline:end' "$(A "$h")")" "1"
check "AGENTS.md mode 600" "$(stat -c %a "$(A "$h")")" "600"

# 2. idempotent
cp "$(A "$h")" "$TMP/first"; boot "$h" codex full >/dev/null
check "second start is a no-op" "$(cmp -s "$TMP/first" "$(A "$h")" && echo yes || echo no)" "yes"

# 3. the owner moves full -> yolo: one block, the new text
boot "$h" codex yolo >/dev/null
check "one block only" "$(grep -c '5dive:autonomy:begin' "$(A "$h")")" "1"
check "now yolo" "$(grep -c '^AUTONOMY MODE: yolo' "$(A "$h")"):$(grep -c '^AUTONOMY MODE: full' "$(A "$h")")" "1:0"

# 4. back to standard: the file is back to its exact bytes
boot "$h" codex standard >/dev/null
check "standard restores the original bytes" "$(cmp -s <(printf '%s\n' "$ORIG") "$(A "$h")" && echo yes || echo no)" "yes"

# 5. no AGENTS.md yet: standard creates nothing, yolo creates the block
h=$(home fresh)
boot "$h" codex standard >/dev/null
check "standard on a bare seat writes no file" "$([[ -e "$(A "$h")" ]] && echo yes || echo no)" "no"
boot "$h" codex yolo >/dev/null
check "yolo on a bare seat writes the block" "$(grep -c '^AUTONOMY MODE: yolo' "$(A "$h")" 2>/dev/null)" "1"

# 6. a symlinked AGENTS.md is never written through
h=$(home link); printf '%s\n' "$ORIG" >"$TMP/target.md"; ln -s "$TMP/target.md" "$(A "$h")"
check "symlink boot exits 0" "$(boot "$h" codex full)" "0"
check "symlink target untouched" "$(cmp -s <(printf '%s\n' "$ORIG") "$TMP/target.md" && echo yes || echo no)" "yes"
check "symlink warned" "$(grep -c 'is a symlink' "$h/.stderr")" "1"

# 7. a claude seat is never touched by this block (it has the system prompt)
h=$(home claude); printf '%s\n' "$ORIG" >"$(A "$h")"
boot "$h" claude full >/dev/null
check "claude seat: no block written" "$(grep -c '5dive:autonomy' "$(A "$h")")" "0"

# 8. with the owner's rules too: both blocks, both kept, baseline last
h=$(home both); printf '%s\n' "$ORIG" >"$(A "$h")"; echo 'answer in ru' >"$h/.claude/owner-rules.md"
boot "$h" codex full "$ORBLOCK
$BLOCK" >/dev/null
check "owner rules kept beside autonomy" \
  "$(grep -c 'answer in ru' "$(A "$h")"):$(grep -c '^AUTONOMY MODE: full' "$(A "$h")")" "1:1"
check "baseline still last" "$(tail -1 "$(A "$h")")" "<!-- 5dive:codex-operating-baseline:end -->"

# M1 mutant: drop the directive lookup — the block must then write nothing,
# proving check 1 reads the function's output and not a constant.
MUT=$(sed 's/_aub="$(autonomy_directive "${AGENT_AUTONOMY:-standard}")"/_aub=""/' <<<"$BLOCK")
check "M1 the mutation landed" "$(grep -c '_aub=""' <<<"$MUT")" "1"
h=$(home mut); printf '%s\n' "$ORIG" >"$(A "$h")"
boot "$h" codex full "$MUT" >/dev/null
check "M1 without the directive nothing is written (check 1 is not vacuous)" "$(grep -c 'AUTONOMY MODE' "$(A "$h")")" "0"

echo "codex_autonomy_unit: $pass passed, $fail failed"
(( fail == 0 ))
