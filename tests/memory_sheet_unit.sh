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

. src/lib/board_hop.sh   # DIVE-12087: how a named file is read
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
check "log has the 2 credited feedback atoms" "$(wc -l < "$STATE_DIR/corrections/mk.log")" 2
grep -q 'keep me' "$H/.claude/CLAUDE.md" && ok "CLAUDE.md content outside the block kept" || bad "CLAUDE.md lost its content"
sheet=$(run show mk)
first=$(grep -m1 '^- ' <<<"$sheet")
check "newest correction shows first, with his words" "$first" '- Plain words only He said: "so cryptic. so bad"'
grep -q 'way too long, pls shorten' <<<"$sheet" && ok "*\"...\"* quote style extracted" || bad "*\"...\"* quote missing"
grep -q 'Some reference\|A rule from main' <<<"$sheet" && bad "non-feedback or non-owner atom leaked in" || ok "reference and non-owner atoms left out"
check "one managed block" "$(grep -c '5dive:corrections-sheet:begin' "$H/.claude/CLAUDE.md")" 1

echo "== owner credit: his name alone (repo slug, token, author line, condition) is not a correction"
atom slug-only feedback "Push through the landing account" 'Every push goes to lodar/5dive-api#62 via the bot.'
atom token-only feedback "Use the read token" 'Set GH_READ_TOKEN_LODAR before the fetch; lodar-bot posts the result.'
atom author-only feedback "Commits carry the house author" 'Author every commit as lodar <markounik@gmail.com> for the trail.'
atom code-only feedback "Actor stays the user" 'The actor field stays `lodar` so is_bot stays false.'
atom cond-only feedback "Route decisions first" 'Before surfacing a decision to lodar, check the owner. When lodar asks for changes, pass them on.'
atom tell-only feedback "Ping rows end with main" 'A "tell lodar: X is live" row wakes the wrong seat.'
atom ask-for feedback "Keep going on asked builds" 'Answer keep-or-drop gates yourself when the work is what lodar asked for himself.'
atom cli-quote feedback "Read the refusal" 'push refused with *"no approval gate on this row"*; lodar was paged twice.'
atom other-quote feedback "Main has the last word" 'main said *"ship it now and stop asking"* about the lodar gate.'
atom retired-fb feedback "Old rule" 'RETIRED 12-14. lodar said *"keep it weekly"* once.'
atom dive-log feedback "DIVE-9348 close pass 11-26 REJECT" 'lodar said *"redo it"* on the pass.'
atom he-quote feedback "Answer lodar in one line" 'I sent a plan. He replied "i dont need your plan, just ack" the same hour.'
printf -- '---\nname: esc-fb\ndescription: "Say \\"usable\\" in plain words"\nmetadata:\n  type: feedback\n---\n\nlodar, 2026-12-01: keep it plain.\n' > "$STORE/esc-fb.md"; sleep 0.01
run refresh mk >/dev/null
sheet=$(run show mk)
for k in "Push through the landing" "Use the read token" "house author" "Actor stays" "Route decisions" "Ping rows end" "Keep going on asked" "Read the refusal" "Main has the last" "Old rule" "DIVE-9348"; do
  grep -qF -- "$k" <<<"$sheet" && bad "uncredited atom taken in: $k" || ok "uncredited atom left out: $k"
done
grep -qF -- '- Answer lodar in one line He said: "i dont need your plan, just ack"' <<<"$sheet" && ok "\"he replied\" quote taken, atom names him" || bad "he-replied quote missing"
grep -qF -- '- Say "usable" in plain words' <<<"$sheet" && ok '\" unescaped in the description' || bad '\" not unescaped'
grep -q '\\"' <<<"$sheet" && bad 'a literal \" left on the sheet' || ok 'no literal \" on the sheet'
grep -q 'ship it now' <<<"$sheet" && bad "someone else's quote credited to him" || ok "someone else's quote not credited to him"
seen_n=$(wc -l < "$STATE_DIR/corrections/mk.seen")
run refresh mk >/dev/null
check "refresh with nothing new reads no file twice" "$(wc -l < "$STATE_DIR/corrections/mk.seen")" "$seen_n"

echo "== refresh: a new atom lands on top, a re-run adds nothing, block not duplicated"
atom newer-fb feedback "Link the thing you name" 'lodar: *"you forgot to hyperlink the package"*'
run refresh mk >/dev/null
check "log grows by one" "$(wc -l < "$STATE_DIR/corrections/mk.log")" 5
run refresh mk >/dev/null
check "second refresh adds nothing" "$(wc -l < "$STATE_DIR/corrections/mk.log")" 5
check "still one managed block" "$(grep -c '5dive:corrections-sheet:begin' "$H/.claude/CLAUDE.md")" 1
check "newest first after refresh" "$(run show mk | grep -m1 '^- ' | cut -c1-25)" "- Link the thing you name"

echo "== add + cap: past the cap the oldest drops, whole block stays <= 30 lines"
for i in $(seq 1 40); do run add mk "correction number $i" >/dev/null; done
lines=$(run show mk | wc -l)
[ "$lines" -le 30 ] && ok "sheet is $lines lines (<= 30)" || bad "sheet is $lines lines (> 30)"
check "newest add on top" "$(run show mk | grep -m1 '^- ')" "- correction number 40"
out=$(run show mk); grep -q 'Plain words only' <<<"$out" && bad "oldest line did not drop" || ok "oldest line dropped past the cap"
run add mk "correction number 40" >/dev/null
check "duplicate add ignored" "$(grep -c 'correction number 40$' "$STATE_DIR/corrections/mk.log")" 1

echo "== off: restores memory, removes the block, keeps the log"
run off mk >/dev/null
check "registry key removed" "$(jq -r '.agents.mk.memoryMode // "none"' "$REG")" none
check "autoMemoryEnabled back to absent" "$(jq -r 'has("autoMemoryEnabled")' "$H/.claude/settings.json")" false
check "block removed" "$(grep -c '5dive:corrections-sheet' "$H/.claude/CLAUDE.md")" 0
grep -q 'keep me' "$H/.claude/CLAUDE.md" && ok "CLAUDE.md content kept after off" || bad "off lost CLAUDE.md content"
[ -s "$STATE_DIR/corrections/mk.log" ] && ok "log kept after off" || bad "log removed by off"

echo "== on with --seed: seed pinned, shown first, existing atoms skipped"
rm -f "$STATE_DIR/corrections/mk.log" "$STATE_DIR/corrections/mk.seen" "$STATE_DIR/corrections/mk.seed"
printf '# comment\nWIDEST: show the widest true capability\n\nCLEAR: plain and logical\nFACT: check every product fact\n' > "$TMP/seed.md"
run on mk --seed="$TMP/seed.md" >/dev/null
check "seed lines pinned" "$(wc -l < "$STATE_DIR/corrections/mk.seed")" 3
check "nothing logged from the existing store" "$(wc -c < "$STATE_DIR/corrections/mk.log")" 0
check "top seed line shows first" "$(run show mk | grep -m1 '^- ')" "- WIDEST: show the widest true capability"
run refresh mk >/dev/null
check "existing atoms not taken in after a seed" "$(wc -c < "$STATE_DIR/corrections/mk.log")" 0

echo "== a seeded sheet keeps its seed after 30 auto ingests and 10 adds"
for i in $(seq 1 30); do atom "auto-$i" feedback "Auto correction $i" "lodar said *\"auto words $i\"* today"; done
run refresh mk >/dev/null
for i in $(seq 1 10); do run add mk "added correction $i" >/dev/null; done
sheet=$(run show mk)
for k in "WIDEST: show the widest" "CLEAR: plain and logical" "FACT: check every product fact"; do
  grep -qF -- "- $k" <<<"$sheet" && ok "seed line kept: $k" || bad "seed line evicted: $k"
done
check "seed still on top" "$(grep -m1 '^- ' <<<"$sheet")" "- WIDEST: show the widest true capability"
check "sheet is 30 lines with seed + 25 newest" "$(wc -l <<<"$sheet")" 30
grep -qF -- '- added correction 10' <<<"$sheet" && ok "newest add shown" || bad "newest add missing"
grep -qF -- 'Auto correction 1 ' <<<"$sheet" && bad "oldest auto line not dropped" || ok "oldest auto line dropped, seed kept"
check "30 auto atoms logged" "$(grep -c 'Auto correction' "$STATE_DIR/corrections/mk.log")" 30

echo "== --cap (DIVE-11004): a seat's own sheet size, 3..40 lines in all; MEMORY.md backed up once"
run off mk >/dev/null
echo '# index before the sheet' > "$STORE/MEMORY.md"
rm -f "$STORE/MEMORY.md.bak-sheet"
out=$(run on mk --seed="$TMP/seed.md" --cap=40 2>&1); rc=$?
check "on --cap=40 exits 0" "$rc" 0
check "cap stored for the seat" "$(cat "$STATE_DIR/corrections/mk.cap")" 40
check "MEMORY.md backed up" "$(cat "$STORE/MEMORY.md.bak-sheet")" "# index before the sheet"
check "MEMORY.md itself untouched" "$(cat "$STORE/MEMORY.md")" "# index before the sheet"
for i in $(seq 1 50); do run add mk "cap line $i" >/dev/null; done
sheet=$(run show mk)
check "sheet is 40 lines at --cap=40" "$(wc -l <<<"$sheet")" 40
check "seed still first at --cap=40" "$(grep -m1 '^- ' <<<"$sheet")" "- WIDEST: show the widest true capability"
check "rendered block in CLAUDE.md is 40 lines + 2 markers" \
  "$(awk '/5dive:corrections-sheet:begin/{f=1} f{n++} /5dive:corrections-sheet:end/{f=0} END{print n}' "$H/.claude/CLAUDE.md")" 42
echo '# index changed while on the sheet' > "$STORE/MEMORY.md"
run on mk >/dev/null
check "a second on keeps the first backup" "$(cat "$STORE/MEMORY.md.bak-sheet")" "# index before the sheet"
check "a second on without --cap keeps the seat's cap" "$(run show mk | wc -l)" 40
( run on mk --cap=41 ) >/dev/null 2>&1; check "--cap=41 refused" "$?" 3
( run on mk --cap=2 ) >/dev/null 2>&1; check "--cap=2 refused" "$?" 3
( run on mk --cap=x ) >/dev/null 2>&1; check "--cap=x refused" "$?" 3
( run refresh mk --cap=35 ) >/dev/null 2>&1; check "--cap only with on" "$?" 2
check "a refused --cap changed nothing" "$(cat "$STATE_DIR/corrections/mk.cap")" 40
run off mk >/dev/null
[ -e "$STATE_DIR/corrections/mk.cap" ] && bad "off left the seat's cap behind" || ok "off removes the seat's cap"
run on mk >/dev/null
check "back on without --cap: the default 30" "$(run show mk | wc -l)" 30
MEMORY_SHEET_CAP=10 run show mk > "$TMP/cap10.txt"
check "MEMORY_SHEET_CAP still sets the default" "$(wc -l < "$TMP/cap10.txt")" 12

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
grep -q '_msheet_is_on "$name" "$reg" 2>/dev/null && harg+=("--sheet")' src/cmd_heartbeat.sh && ok "consolidate lane passes --sheet for a sheet seat (DIVE-11004)" || bad "consolidate lane does not pass --sheet"
grep -q '^  _hb_memory_sheet_sweep "\$now"' src/cmd_heartbeat.sh && ok "sweep is called from the tick" || bad "sweep is never called"
atom sweep-fb feedback "Sweep picks this up" 'lodar: *"one point per post"*'
rm -f "$STATE_DIR/corrections/.last-refresh"; : > "$STATE_DIR/corrections/mk.seen.tmp"
NOW=$(date +%s)
_hb_memory_sheet_sweep "$NOW" >/dev/null
out=$(run show mk); grep -q 'Sweep picks this up' <<<"$out" && ok "due sweep refreshes the sheet" || bad "due sweep did not refresh"
atom sweep-fb2 feedback "Not yet due" 'lodar: *"later one"*'
_hb_memory_sheet_sweep "$((NOW+60))" >/dev/null
out=$(run show mk); grep -q 'Not yet due' <<<"$out" && bad "sweep ran inside its window" || ok "second sweep inside the window does nothing"
MEMORY_SHEET=off _hb_memory_sheet_sweep "$((NOW+999999))" >/dev/null
out=$(run show mk); grep -q 'Not yet due' <<<"$out" && bad "MEMORY_SHEET=off still refreshed" || ok "MEMORY_SHEET=off stops the sweep"
_hb_memory_sheet_sweep "$((NOW+21601))" >/dev/null
out=$(run show mk); grep -q 'Not yet due' <<<"$out" && ok "sweep runs again after the cadence" || bad "sweep did not run after the cadence"

echo "== a date credit without the year counts (DIVE-11003 iter 3)"
atom mmdd-comma feedback "Comma date credit" 'lodar, 11-19: no box size outside Your server.'
atom mmdd-paren feedback "Paren date credit" 'Heavy node runs are killed (lodar 11-19) on this host.'
atom mmdd-poss feedback "Possessive date credit" "lodar's 11-19 RAM rule: builds run in CI."
atom mmdd-not feedback "Not a date credit" 'Sent lodar 13-45 items in the digest.'
run refresh mk >/dev/null
out=$(run show mk)
for k in "Comma date credit" "Paren date credit" "Possessive date credit"; do
  grep -qF -- "- $k" <<<"$out" && ok "MM-DD credit taken: $k" || bad "MM-DD credit missed: $k"
done
grep -qF -- "Not a date credit" <<<"$out" && bad "a non-date number read as a credit" || ok "13-45 is not a date credit"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
