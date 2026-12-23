#!/usr/bin/env bash
# DIVE-11019 — a pack declares its standing loops, and `agent import` sets them up.
#
# THE DEFECT: a hired Root sat idle ("no new tasks, it takes tasks from the
# board"): a pack could name one-off first jobs but no recurring work, so nothing
# an agent of that kind does every day existed until the owner asked for it.
#
#   P1  every well-formed loop becomes ONE recurring row for the agent, through
#       the REAL `5dive task add` (this tree's built ./5dive on a scratch store), with
#       the team-yaml marker in its body and the cron as its schedule.
#   P2  a second import (or a team yaml that declares the same loop) makes no
#       second row: matched on the marker, as `up` does.
#   P3  malformed entries are skipped, not fatal: a bad id, no title, a 6-field
#       cron, and an entry naming another marketplace pack (a pack never pulls in
#       another one); the good loop beside them still lands.
#   P4  a manifest with no loops, or a non-array loops value, changes nothing.
#   P5  the import calls it after the skills land (source-level: the call sits
#       below the skills loop in cmd_import).
#   P6  DIVE-11060: a loop with "atHire": true starts its first run at import:
#       ONE standard todo cloned from the new template (from_template_id set),
#       and the template stamped last_fired_at, as a heartbeat fire leaves it.
#       A loop without the flag beside it gets no run until its cron slot.
#   P7  a re-import of the same pack fires nothing again (the loop was there).
#   P9  DIVE-11423: loops `agent rm` cancelled are not "already there": a second
#       hire under the same name gets live ones and its first run.
#   P8  "atHire" that is not true/false makes the entry malformed: skipped.
#
# Run: bash tests/pack_loops_unit.sh
set +e -o pipefail
# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; ROOT="$(cd "$HERE/.." && pwd)"
TMP="$(mktemp -d)"; trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
check() { if eval "$2"; then ok_t "$1"; else bad_t "$1" "${3:-}"; fi; }

export STATE_DIR="$TMP/state" TASKS_DIR="$TMP/state/tasks"; mkdir -p "$TASKS_DIR"
DB="$TASKS_DIR/tasks.db"
CLI="$ROOT/5dive"   # the built CLI (build.sh), as the e2e harnesses use it
if [[ ! -x "$CLI" ]] && ! { bash "$ROOT/build.sh" >/dev/null 2>&1 && [[ -x "$CLI" ]]; }; then
  echo "FAIL - P0 could not build ./5dive, so the real task add cannot be graded"; FAIL=1; exit 1
fi
# The verb under test, and the helpers it shares with compose, from THIS tree.
for f in src/lib/output.sh src/lib/tasks_db.sh; do . "$ROOT/$f" 2>/dev/null; done
eval "$(sed -n '/^_PACK_LOOPS_MAX=/,/^cmd_import() {/p' "$ROOT/src/cmd_pack.sh" | sed '$d')"
eval "$(sed -n '/^_compose_loop_marker()/p; /^_compose_loop_present() {/,/^}/p' "$ROOT/src/cmd_compose.sh")"
_compose_self() { printf '%s' "$CLI"; }
lazy_need() { :; }
step() { printf 'STEP %s\n' "$*" >>"$TMP/out"; }
warn() { printf 'WARN %s\n' "$*" >>"$TMP/out"; }
tasks_db_init >/dev/null 2>&1
rows() { sqlite3 "$DB" "SELECT COUNT(*) FROM tasks WHERE kind='recurring' AND assignee='$1';"; }

cat >"$TMP/m1.json" <<'J'
{"agentName":"root","loops":[
  {"id":"watch","title":"Root: watch this server","cron":"*/20 * * * *","prompt":"Run the watch skill."},
  {"id":"weekly-all-clear","title":"Root: weekly all clear","cron":"0 9 * * 1","prompt":"Send the week.","ceiling":200000}
]}
J
: >"$TMP/out"; _pack_apply_loops "$TMP/m1.json" root; P1RC=$?
P1=$(sqlite3 "$DB" "SELECT schedule||'|'||title FROM tasks WHERE kind='recurring' AND assignee='root' ORDER BY id;" | paste -sd'#')
P1B=$(sqlite3 "$DB" "SELECT body FROM tasks WHERE kind='recurring' AND assignee='root' AND title='Root: watch this server';")
check "P1 each loop is one recurring row through the real task add: cron as schedule, the declared-loop marker in the body" \
  '[[ $P1RC == 0 && "$P1" == "*/20 * * * *|Root: watch this server#0 9 * * 1|Root: weekly all clear" \
     && "$P1B" == *"Run the watch skill."* && "$P1B" == *"declared loop: watch (5dive.yaml)"* ]] && grep -q "STEP Standing loops: 2 set up, 0 already there" "$TMP/out"' \
  "rc=$P1RC rows=$P1 body=$P1B out=$(cat "$TMP/out")"

: >"$TMP/out"; _pack_apply_loops "$TMP/m1.json" root
check "P2 a second import makes no second row" \
  '[[ $(rows root) == 2 ]] && grep -q "STEP Standing loops: 0 set up, 2 already there" "$TMP/out"' "$(rows root) $(cat "$TMP/out")"

cat >"$TMP/m3.json" <<'J'
{"loops":[
  {"id":"Bad Id","title":"x","cron":"0 * * * *"},
  {"id":"no-title","cron":"0 * * * *"},
  {"id":"six-field","title":"six","cron":"0 0 * * * *"},
  {"id":"other","title":"pulls a pack","cron":"0 * * * *","pack":"ci-analyst"},
  {"id":"good","title":"the good one","cron":"15 * * * *","prompt":"p"}
]}
J
: >"$TMP/out"; _pack_apply_loops "$TMP/m3.json" ada; P3RC=$?
check "P3 malformed loops and one naming another pack are skipped with a warning; the good one still lands" \
  '[[ $(rows ada) == 1 && $(sqlite3 "$DB" "SELECT title FROM tasks WHERE assignee=\"ada\";") == "the good one" && $P3RC != 0 ]] \
   && grep -q "3 of them are malformed" "$TMP/out" && grep -q "six-field" "$TMP/out"' "rc=$P3RC $(cat "$TMP/out")"

printf '{"agentName":"x"}' >"$TMP/m4a.json"; printf '{"loops":"daily"}' >"$TMP/m4b.json"
: >"$TMP/out"; _pack_apply_loops "$TMP/m4a.json" bo; R4A=$?; _pack_apply_loops "$TMP/m4b.json" bo; R4B=$?
check "P4 no loops changes nothing; a non-array loops value is skipped with a warning" \
  '[[ $R4A == 0 && $(rows bo) == 0 ]] && ! grep -q "STEP" "$TMP/out" && grep -q "malformed" "$TMP/out"' "$R4A $R4B $(cat "$TMP/out")"

cat >"$TMP/m6.json" <<'J'
{"loops":[
  {"id":"root-watch","title":"Root: watch this server","cron":"0 */6 * * *","prompt":"Run the watch skill.","atHire":true},
  {"id":"weekly","title":"Root: weekly all clear","cron":"0 9 * * 1","prompt":"Send the week.","atHire":false}
]}
J
inst() { sqlite3 "$DB" "SELECT COUNT(*) FROM tasks i JOIN tasks t ON t.id=i.from_template_id WHERE i.kind='standard' AND i.assignee='$1' AND t.title='$2';"; }
: >"$TMP/out"; _pack_apply_loops "$TMP/m6.json" cy; P6RC=$?
P6I=$(sqlite3 "$DB" "SELECT i.status||'|'||i.title||'|'||(i.body=t.body) FROM tasks i JOIN tasks t ON t.id=i.from_template_id WHERE i.kind='standard' AND i.assignee='cy';")
P6F=$(sqlite3 "$DB" "SELECT title||'='||COALESCE(last_fired_at,'never') FROM tasks WHERE kind='recurring' AND assignee='cy' ORDER BY id;" | paste -sd'#')
check "P6 an atHire loop starts its first run at import: one todo cloned from the template, template stamped fired; the other waits for its slot" \
  '[[ $P6RC == 0 && $(rows cy) == 2 && "$P6I" == "todo|Root: watch this server|1" && $(inst cy "Root: weekly all clear") == 0 \
     && "$P6F" == "Root: watch this server=2"*"#Root: weekly all clear=never" ]] && grep -q "STEP Standing loops: 2 set up, 0 already there, 1 running now" "$TMP/out"' \
  "rc=$P6RC inst=$P6I fired=$P6F out=$(cat "$TMP/out")"

sqlite3 "$DB" "UPDATE tasks SET status='done' WHERE kind='standard' AND assignee='cy';"
: >"$TMP/out"; _pack_apply_loops "$TMP/m6.json" cy
check "P7 a re-import fires nothing again, even with the first run closed" \
  '[[ $(inst cy "Root: watch this server") == 1 && $(rows cy) == 2 ]] && grep -q "STEP Standing loops: 0 set up, 2 already there$" "$TMP/out"' \
  "inst=$(inst cy "Root: watch this server") $(cat "$TMP/out")"

# What `agent rm` does to the board (src/cmd_agent_lifecycle.sh), then a second hire.
sqlite3 "$DB" "UPDATE tasks SET status='cancelled', result='agent removed' WHERE assignee='cy' AND status NOT IN ('done','cancelled');"
: >"$TMP/out"; _pack_apply_loops "$TMP/m6.json" cy
live() { sqlite3 "$DB" "SELECT COUNT(*) FROM tasks WHERE assignee='cy' AND kind='$1' AND status='todo';"; }
check "P9 a second hire under a removed agent's name gets its own live loops, and the first run starts at once" \
  '[[ $(live recurring) == 2 && $(live standard) == 1 ]] && grep -q "STEP Standing loops: 2 set up, 0 already there, 1 running now" "$TMP/out"' "$(live recurring) $(live standard) $(cat "$TMP/out")"
check "P9b (source-level) agent rm still leaves the mark P9 relies on" 'grep -q "result='"'"'agent removed'"'"'" "$ROOT/src/cmd_agent_lifecycle.sh"'

printf '{"loops":[{"id":"w","title":"w","cron":"0 * * * *","atHire":"yes"}]}' >"$TMP/m8.json"
: >"$TMP/out"; _pack_apply_loops "$TMP/m8.json" dee
check "P8 an atHire that is not true/false is malformed: skipped with a warning, nothing registered or fired" \
  '[[ $(rows dee) == 0 && $(sqlite3 "$DB" "SELECT COUNT(*) FROM tasks WHERE assignee=\"dee\";") == 0 ]] && grep -q "1 of them are malformed" "$TMP/out"' "$(cat "$TMP/out")"

imp=$(grep -n '^cmd_import() {' "$ROOT/src/cmd_pack.sh" | cut -d: -f1)
sk=$(awk -v s="$imp" 'NR > s && index($0, "done < <(jq -r '"'"'.skills[]? // empty'"'"' \"$stage/manifest.json\")") { print NR; exit }' "$ROOT/src/cmd_pack.sh")
lp=$(grep -n '^  _pack_apply_loops "\$stage/manifest.json" "\$as"' "$ROOT/src/cmd_pack.sh" | cut -d: -f1)
check "P5 (source-level) cmd_import calls it once, after the skills loop" \
  '[[ -n "$sk" && -n "$lp" && $lp -gt $sk && $sk -gt $imp && $(grep -c "^  _pack_apply_loops " "$ROOT/src/cmd_pack.sh") == 1 ]]' "skills=$sk loops=$lp import=$imp"

printf '\npack_loops_unit: %d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
