#!/usr/bin/env bash
# DIVE-11003 unit harness for `5dive memory sheet` and the heartbeat's two
# touch points (no memory citations for a sheet seat; the cadence-gated refresh).
# Runs on a fake seat home + a stub registry: no root, no real seat touched.
# Run: bash tests/memory_sheet_unit.sh
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1
TMP="$(mktemp -d /tmp/memory-sheet-unit.XXXXXX)"

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok   — $1"; }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL — $1"; }
check(){ if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (want '$3', got '$2')"; fi; }

# --- stubs --------------------------------------------------------------------
E_GENERIC=1; E_USAGE=2; E_VALIDATION=3; E_NOT_FOUND=4
fail() { echo "FAIL[$1]: $2" >&2; exit "$1"; }
# the module's ok() collides with the harness's; the module is run in subshells
# that redefine it, see run() below.
require_root() { :; }
REG="$TMP/registry.json"
registry_read()  { cat "$REG"; }
registry_write() { cat > "$REG"; }
chown() { :; }   # not root here
export STATE_DIR="$TMP/state" AGENT_HOME_ROOT="$TMP/home"

. src/cmd_memory_sheet.sh
run() { ( ok() { echo "OK: $1"; }; _memory_sheet "$@" ); }

H="$AGENT_HOME_ROOT/agent-mk"
STORE="$H/.claude/projects/-p/memory"
mkdir -p "$STORE" "$STATE_DIR"
echo '{"agents":{"mk":{"type":"claude"},"cx":{"type":"codex"}}}' > "$REG"
echo '{"model":"opus","hooks":{}}' > "$H/.claude/settings.json"
printf '# Team rules\n\nkeep me\n' > "$H/.claude/CLAUDE.md"

atom() { # slug type desc body
  printf -- '---\nname: %s\ndescription: "%s"\nmetadata:\n  type: %s\n---\n\n%s\n' "$1" "$3" "$2" "$4" > "$STORE/$1.md"
  sleep 0.01
}
atom old-fb feedback "Keep posts short" 'lodar said *"way too long, pls shorten"* on the post'
atom ref-x  reference "Some reference" 'lodar mentioned this'
atom fb-main feedback "A rule from main" 'main asked for it'
atom new-fb feedback "Plain words only" 'lodar: «so cryptic. so bad»'
echo '# index' > "$STORE/MEMORY.md"

echo "== on (no seed): takes owner-naming feedback atoms only"
out=$(run on mk 2>&1); rc=$?
check "on exits 0" "$rc" 0
check "registry marks the seat sheet" "$(jq -r '.agents.mk.memoryMode' "$REG")" sheet
check "settings.json autoMemoryEnabled=false" "$(jq -r '.autoMemoryEnabled' "$H/.claude/settings.json")" false
check "settings.json other keys kept" "$(jq -r '.model' "$H/.claude/settings.json")" opus
check "log has the 2 qualifying atoms" "$(wc -l < "$STATE_DIR/corrections/mk.log")" 2
grep -q 'keep me' "$H/.claude/CLAUDE.md" && ok "CLAUDE.md content outside the block kept" || bad "CLAUDE.md lost its content"
sheet=$(run show mk)
first=$(grep -m1 '^- ' <<<"$sheet")
check "newest correction shows first, with his words" "$first" '- Plain words only He said: "so cryptic. so bad"'
grep -q 'way too long, pls shorten' <<<"$sheet" && ok "*\"...\"* quote style extracted" || bad "*\"...\"* quote missing"
grep -q 'Some reference\|A rule from main' <<<"$sheet" && bad "non-feedback or non-owner atom leaked in" || ok "reference and non-owner atoms left out"
check "one managed block" "$(grep -c '5dive:corrections-sheet:begin' "$H/.claude/CLAUDE.md")" 1

echo "== refresh: a new atom lands on top, a re-run adds nothing, block not duplicated"
atom newer-fb feedback "Link the thing you name" 'lodar: *"you forgot to hyperlink the package"*'
run refresh mk >/dev/null
check "log grows by one" "$(wc -l < "$STATE_DIR/corrections/mk.log")" 3
run refresh mk >/dev/null
check "second refresh adds nothing" "$(wc -l < "$STATE_DIR/corrections/mk.log")" 3
check "still one managed block" "$(grep -c '5dive:corrections-sheet:begin' "$H/.claude/CLAUDE.md")" 1
check "newest first after refresh" "$(run show mk | grep -m1 '^- ' | cut -c1-25)" "- Link the thing you name"

echo "== add + cap: past the cap the oldest drops, whole block stays <= 30 lines"
for i in $(seq 1 40); do run add mk "correction number $i" >/dev/null; done
lines=$(run show mk | wc -l)
[ "$lines" -le 30 ] && ok "sheet is $lines lines (<= 30)" || bad "sheet is $lines lines (> 30)"
check "newest add on top" "$(run show mk | grep -m1 '^- ')" "- correction number 40"
run show mk | grep -q 'Plain words only' && bad "oldest line did not drop" || ok "oldest line dropped past the cap"
run add mk "correction number 40" >/dev/null
check "duplicate add ignored" "$(grep -c 'correction number 40$' "$STATE_DIR/corrections/mk.log")" 1

echo "== off: restores memory, removes the block, keeps the log"
run off mk >/dev/null
check "registry key removed" "$(jq -r '.agents.mk.memoryMode // "none"' "$REG")" none
check "autoMemoryEnabled back to absent" "$(jq -r 'has("autoMemoryEnabled")' "$H/.claude/settings.json")" false
check "block removed" "$(grep -c '5dive:corrections-sheet' "$H/.claude/CLAUDE.md")" 0
grep -q 'keep me' "$H/.claude/CLAUDE.md" && ok "CLAUDE.md content kept after off" || bad "off lost CLAUDE.md content"
[ -s "$STATE_DIR/corrections/mk.log" ] && ok "log kept after off" || bad "log removed by off"

echo "== on with --seed: seed order shown, existing atoms skipped"
rm -f "$STATE_DIR/corrections/mk.log" "$STATE_DIR/corrections/mk.seen"
printf '# comment\nWIDEST: show the widest true capability\n\nCLEAR: plain and logical\n' > "$TMP/seed.md"
run on mk --seed="$TMP/seed.md" >/dev/null
check "seed lines only" "$(wc -l < "$STATE_DIR/corrections/mk.log")" 2
check "top seed line shows first" "$(run show mk | grep -m1 '^- ')" "- WIDEST: show the widest true capability"
run refresh mk >/dev/null
check "existing atoms not taken in after a seed" "$(wc -l < "$STATE_DIR/corrections/mk.log")" 2

echo "== refusals"
( run on cx ) >/dev/null 2>&1; check "codex seat refused" "$?" 3
( run on nosuch ) >/dev/null 2>&1; check "unknown seat refused" "$?" 4
( run on 'Bad/Name' ) >/dev/null 2>&1; check "bad name refused" "$?" 3

echo "== heartbeat: recall skipped for a sheet seat; sweep cadence-gated"
grep -q '_msheet_is_on "$name"' src/cmd_heartbeat.sh && ok "nudge checks sheet mode before citing memory" || bad "nudge does not check sheet mode"
SWEEP=$(awk '/^_hb_memory_sheet_sweep\(\) \{/,/^\}/' src/cmd_heartbeat.sh)
[ -n "$SWEEP" ] || { bad "could not extract _hb_memory_sheet_sweep"; echo "PASS=$PASS FAIL=$FAIL"; exit 1; }
eval "$SWEEP"
_hb_log() { echo "LOG: $*"; }
grep -q '^  _hb_memory_sheet_sweep "\$now"' src/cmd_heartbeat.sh && ok "sweep is called from the tick" || bad "sweep is never called"
atom sweep-fb feedback "Sweep picks this up" 'lodar: *"one point per post"*'
rm -f "$STATE_DIR/corrections/.last-refresh"; : > "$STATE_DIR/corrections/mk.seen.tmp"
NOW=$(date +%s)
_hb_memory_sheet_sweep "$NOW" >/dev/null
run show mk | grep -q 'Sweep picks this up' && ok "due sweep refreshes the sheet" || bad "due sweep did not refresh"
atom sweep-fb2 feedback "Not yet due" 'lodar: *"later one"*'
_hb_memory_sheet_sweep "$((NOW+60))" >/dev/null
run show mk | grep -q 'Not yet due' && bad "sweep ran inside its window" || ok "second sweep inside the window does nothing"
MEMORY_SHEET=off _hb_memory_sheet_sweep "$((NOW+999999))" >/dev/null
run show mk | grep -q 'Not yet due' && bad "MEMORY_SHEET=off still refreshed" || ok "MEMORY_SHEET=off stops the sweep"
_hb_memory_sheet_sweep "$((NOW+21601))" >/dev/null
run show mk | grep -q 'Not yet due' && ok "sweep runs again after the cadence" || bad "sweep did not run after the cadence"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
