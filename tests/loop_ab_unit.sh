#!/usr/bin/env bash
# DIVE-9554 isolated unit harness: an outcome loop with "test changes before
# keeping them" on tries a change against its current instructions before the
# change stays. Stall -> the lead's suggestion becomes B -> B and A take turns,
# 3 runs each -> the bigger average gain in the number stays; a tie or a missing
# reading keeps A; the owner gets one plain line. The clock is faked by moving
# the stored `since` back, as tests/loop_outcome_unit.sh does.
# Throwaway STATE_DIR — never touches the live tasks.db. Run: bash tests/loop_ab_unit.sh
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src
TMP="$(mktemp -d /tmp/loop-ab-unit.XXXXXX)"
chmod 755 "$TMP"
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh cmd_task.sh cmd_org.sh cmd_project.sh cmd_loop.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
STATE_DIR="$TMP"; TASKS_DIR="$STATE_DIR/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"; JSON_MODE=1
mkdir -p "$TASKS_DIR"
cmd_send() { :; }   # no agent bus in the harness
# The owner's line: the seat's bot "delivers" it into a file.
_task_agent_channel() { return 0; }
_task_send_owner() { printf '%s\n' "$1" >> "$TMP/told"; TASK_SEND_DELIVERED=1; }
set +e
PASS=0; FAIL=0
t() { if [[ "$2" == "$3" ]]; then PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; else FAIL=$((FAIL+1)); printf 'FAIL - %s\n   want: %s\n   got:  %s\n' "$1" "$2" "$3"; fi; }
tasks_db_init

ME=$(id -un)
mk_tpl() { db "INSERT INTO tasks (title, body, assignee, created_by, kind, schedule, status)
               VALUES ($(sqlq "$1"), 'Post the listing.', $(sqlq "$ME"), 'owner', 'recurring', '0 9 * * *', 'todo');
               SELECT ident FROM tasks WHERE id=last_insert_rowid();"; }
mk_run() { db "INSERT INTO tasks (title, body, assignee, created_by, kind, from_template_id, status)
               SELECT title, body, assignee, created_by, 'standard', id, 'in_progress' FROM tasks WHERE ident=$(sqlq "$1");
               SELECT ident FROM tasks WHERE id=last_insert_rowid();"; }
# run <loop> <number after the run>: the run is materialized from the template
# (so it carries whichever arm the template holds), the number moves, it closes.
run() { local r; r=$(mk_run "$1"); echo "$2" > "$COUNT"; ( AGENT_NAME="$ME" cmd_task_done "$r" --result="ran" ) >/dev/null 2>&1; printf '%s' "$r"; }
body() { db "SELECT body FROM tasks WHERE ident='$1';"; }
ab() { _loop_pref_get "loop.ab.$1"; }
rewind() { _loop_pref_set "loop.outcome.$1" "$(_loop_pref_get "loop.outcome.$1" | jq -c --arg s "$(db "SELECT datetime('now', '-$2 days');")" '.since=$s')"; }
parked() { db "SELECT CASE WHEN parked_at IS NULL THEN 'live' ELSE 'parked' END FROM tasks WHERE ident='$1';"; }
told() { tail -n1 "$TMP/told" 2>/dev/null; }
COUNT="$TMP/stars"; echo 10 > "$COUNT"; chmod 644 "$COUNT"

# A1 — the switch needs a number; --help answers.
L=$(mk_tpl "GitHub stars")
( cmd_task_loop_ab "$L" on ) >/dev/null 2>&1; t "A1 refused without an outcome number" "1" "$([[ $? -ne 0 ]] && echo 1)"
msg=$( ( JSON_MODE=0 cmd_task_loop_ab "$L" on ) 2>&1 )
t "A1 the refusal says it needs a number to score by" "1" "$(grep -c 'needs a number to score by' <<<"$msg")"
h=$( JSON_MODE=0 cmd_task_loop ab --help 2>&1 ); rc=$?
t "A1 task loop ab --help answers" "0|1" "$rc|$(grep -c 'try --b=' <<<"$h" | awk '{print ($1>0)}')"
h=$( JSON_MODE=0 cmd_task loop ab --help 2>&1 ); rc=$?
t "A1 5dive task loop ab --help (the task dispatcher) answers with ab's block" "0|1" "$rc|$(grep -c 'loop ab <loop> try --b=' <<<"$h")"
t "A1 task loop --help names ab" "1" "$(JSON_MODE=0 cmd_task_loop --help | grep -c 'loop ab <loop> on|off')"
cmd_task_loop_outcome "$L" --cmd="cat $COUNT" >/dev/null
t "A1 on with a number" "true" "$(cmd_task_loop_ab "$L" on | jq -r .data.ab)"
t "A1 board carries the switch" "true" "$(cmd_task_loop_scores | jq -r ".data.loops[]|select(.ident==\"$L\")|.ab.on")"

# A2 — stall: the loop pauses and its lead is asked for ONE change to TEST,
# not the owner asked what to do.
run "$L" 10 >/dev/null
rewind "$L" 3; run "$L" 10 >/dev/null
t "A2 stalled: paused" "parked" "$(parked "$L")"
t "A2 lead asked for a change to test" "1" "$(db "SELECT COUNT(*) FROM tasks WHERE title='Suggest a change to loop $L' AND body LIKE '%TRIED against the current instructions%';")"
t "A2 no 'tell your owner it paused' row" "0" "$(db "SELECT COUNT(*) FROM tasks WHERE title='Tell your owner loop $L paused itself';")"

# A3 — the lead's suggestion becomes B: tested, not applied; the loop restarts.
out=$(cmd_task_loop_suggest "$L" --body="Post in r/selfhosted." --reason="new lane")
t "A3 suggestion is being tested" "testing" "$(jq -r .data.status <<<"$out")"
t "A3 no pending Apply" "" "$(_loop_pref_get "loop.suggest.$L")"
t "A3 B runs first" "Post in r/selfhosted." "$(body "$L")"
t "A3 the loop runs again" "live" "$(parked "$L")"
t "A3 the test's first 'before' is the number now" "10" "$(ab "$L" | jq -r .trial.last_reading)"
( cmd_task_loop_ab "$L" try --b="Third idea." ) >/dev/null 2>&1; t "A3 a second test is refused while one runs" "1" "$([[ $? -ne 0 ]] && echo 1)"

# A4 — six alternating runs; B gains +5 a run, A +2.
ls_ab() { cmd_task_ls --recurring | jq -c ".data.tasks[]|select(.ident==\"$1\")|.ab"; }
R1=$(run "$L" 15)
t "A4 task ls --recurring: testing, 1 of 6 (what the app reads)" '{"on":true,"scored":true,"testing":{"runs":1,"of":6},"last":null}' "$(ls_ab "$L")"
t "A4 run 1 counted for B, +5" "b|5" "$(ab "$L" | jq -r '.trial.runs[0] | "\(.arm)|\(.gain)"')"
t "A4 A runs next" "Post the listing." "$(body "$L")"
run "$L" 17 >/dev/null
t "A4 status line: 2 of 6 runs" "  testing a change · 2 of 6 runs" "$(JSON_MODE=0 cmd_task_loop_ab "$L" status | sed -n 2p)"
rewind "$L" 5
run "$L" 22 >/dev/null
t "A4 the stall clock waits while testing" "live" "$(parked "$L")"
run "$L" 24 >/dev/null; run "$L" 29 >/dev/null
t "A4 5 of 6 runs, still testing" "5|b,a,b,a,b" "$(ab "$L" | jq -r '"\(.trial.runs|length)|\([.trial.runs[].arm]|join(","))"')"
run "$L" 31 >/dev/null
t "A4 B kept: it gained more" "Post in r/selfhosted." "$(body "$L")"
t "A4 test closed, both scores and the losing text on record" "null|b|5|2|Post the listing." \
  "$(ab "$L" | jq -r '"\(.trial)|\(.history[-1].kept)|\(.history[-1].b_avg)|\(.history[-1].a_avg)|\(.history[-1].a)"')"
t "A4 task ls --recurring: test over, last result" '{"on":true,"scored":true,"testing":null,"last":{"kept":"b","a_avg":2,"b_avg":5}}' "$(ls_ab "$L")"
t "A4 owner told in one line" 'Your "GitHub stars" loop tried a new plan: +5 a run vs +2 before, so the new plan stays.' "$(told)"
t "A4 the kept text gets a fresh window" "1" "$(db "SELECT julianday('now') - julianday($(sqlq "$(_loop_pref_get "loop.outcome.$L" | jq -r .since)")) < 0.01;")"

# A5 — NEGATIVE CONTROL: by hand, every run +3 for both: a tie keeps A.
echo 0 > "$COUNT"
L2=$(mk_tpl "Newsletter sign-ups")
cmd_task_loop_outcome "$L2" --cmd="cat $COUNT" >/dev/null
out=$(cmd_task_loop_ab "$L2" try --b="Send a weekly digest." --runs=3)
t "A5 try by hand starts a test" "true|3" "$(jq -r '"\(.data.testing)|\(.data.runs)"' <<<"$out")"
n=0; for i in 1 2 3 4 5 6; do n=$((n+3)); run "$L2" "$n" >/dev/null; done
t "A5 tie: A kept" "Post the listing.|a|a tie keeps the current instructions" "$(body "$L2")|$(ab "$L2" | jq -r '"\(.history[-1].kept)|\(.history[-1].why)"')"
t "A5 owner told the old plan stays" 'Your "Newsletter sign-ups" loop tried a new plan: +3 a run vs +3 before, so the old plan stays.' "$(told)"

# A6 — a number that grows by itself (+10 between every run) does not crown
# whoever ran last: B adds 1, A adds 3, so A stays.
echo 100 > "$COUNT"
L3=$(mk_tpl "Followers")
cmd_task_loop_outcome "$L3" --cmd="cat $COUNT" >/dev/null
cmd_task_loop_ab "$L3" try --b="Reply to mentions." >/dev/null
n=100; for arm in b a b a b a; do n=$((n+10)); [[ $arm == b ]] && n=$((n+1)) || n=$((n+3)); run "$L3" "$n" >/dev/null; done
t "A6 drift shared by both arms: A kept" "Post the listing.|a|11|13" "$(body "$L3")|$(ab "$L3" | jq -r '"\(.history[-1].kept)|\(.history[-1].b_avg)|\(.history[-1].a_avg)"')"

# A7 — a missing reading keeps A, even when B looks better.
echo 0 > "$COUNT"
L4=$(mk_tpl "Downloads")
cmd_task_loop_outcome "$L4" --cmd="cat $COUNT" >/dev/null
cmd_task_loop_ab "$L4" try --b="Post a demo video." >/dev/null
run "$L4" 50 >/dev/null; run "$L4" "oops" >/dev/null
for v in 60 61 90 91; do run "$L4" "$v" >/dev/null; done
t "A7 missing reading: A kept" "Post the listing.|a|a reading was missing" "$(body "$L4")|$(ab "$L4" | jq -r '"\(.history[-1].kept)|\(.history[-1].why)"')"
t "A7 owner told why" 'Your "Downloads" loop tried a new plan, but a reading of its number was missing, so the old plan stays.' "$(told)"

# A8 — off mid-test: A stays, nobody is told; a run whose text was edited by
# hand counts for neither arm.
echo 0 > "$COUNT"
L5=$(mk_tpl "Reviews")
cmd_task_loop_outcome "$L5" --cmd="cat $COUNT" >/dev/null
cmd_task_loop_ab "$L5" on >/dev/null
cmd_task_loop_ab "$L5" try --b="Ask happy users." >/dev/null
r=$(mk_run "$L5"); db "UPDATE tasks SET body='hand edit' WHERE ident='$r';"; db "UPDATE tasks SET body='hand edit' WHERE ident='$L5';"
( AGENT_NAME="$ME" cmd_task_done "$r" --result="ran" ) >/dev/null 2>&1
t "A8 a hand-edited run counts for neither arm" "0" "$(ab "$L5" | jq -r '.trial.runs|length')"
db "UPDATE tasks SET body='Ask happy users.' WHERE ident='$L5';"
rewind "$L5" 5; run "$L5" 0 >/dev/null
t "A8 a flat run 5 days on does not pause a loop under test" "live|1" "$(parked "$L5")|$(ab "$L5" | jq -r '.trial.runs|length')"
lines=$(wc -l < "$TMP/told")
out=$(cmd_task_loop_ab "$L5" off)
t "A8 off stops the test, A stays" "true|Post the listing.|false" "$(jq -r .data.stopped <<<"$out")|$(body "$L5")|$(ab "$L5" | jq -r .on)"
t "A8 nobody told about a stopped test" "$lines" "$(wc -l < "$TMP/told")"

# A9 — clearing the number stops a running test.
cmd_task_loop_ab "$L5" try --b="Ask happy users." >/dev/null
cmd_task_loop_outcome "$L5" --clear >/dev/null
t "A9 no number, no test" "Post the listing.|null|false" "$(body "$L5")|$(ab "$L5" | jq -r '"\(.trial)|\(.on)"')"

# A10 — without the switch, a stalled loop's suggestion still waits for Apply.
echo 0 > "$COUNT"
L6=$(mk_tpl "Plain")
cmd_task_loop_outcome "$L6" --cmd="cat $COUNT" >/dev/null
t "A10 switch off: suggestion pending as before" "pending" "$(cmd_task_loop_suggest "$L6" --body="Other." | jq -r .data.status)"
t "A10 instructions unchanged" "Post the listing." "$(body "$L6")"
L7=$(mk_tpl "No number")
t "A10 task ls --recurring: a loop with no number and no switch" '{"on":false,"scored":false,"testing":null,"last":null}' "$(ls_ab "$L7")"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
