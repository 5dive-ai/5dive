#!/usr/bin/env bash
# TIER: nightly — the recurring-template materializer runs on a cron, not on a PR. 9.1s of fixture setup for a rail whose regression surfaces on the next scheduled materialisation and in the nightly sweep (DIVE-4465).
# DIVE-2055 isolated unit harness for the recurring-template materializer's
# fire predicate.
#
# The materializer used to key on kind='recurring' AND schedule IS NOT NULL
# alone — no status check — so a template moved to cancelled/blocked (via
# `task cancel`, `task block`, or `task park`, all of which write a non-todo
# status) kept firing on schedule forever. This exercises _hb_materialize_
# recurring directly against a throwaway tasks.db, one template per status,
# all sharing a schedule that always matches "now". Asserts: only the
# status='todo' template fires (spawns a standard instance + last_fired_at);
# cancelled/blocked/done templates spawn nothing.
# Run: bash tests/heartbeat_materialize_recurring_unit.sh (no root, no network).
set -uo pipefail

# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
# Three-state: if the helper is unreachable (a staged copy that did not carry
# tests/lib/), the log says NO TREE WAS NAMED rather than falling silent, and a
# `set -e` harness is not killed by a failed source.
# NOTE the absence of `2>/dev/null`. The obvious hardening -- redirect the
# source's stderr so bash's "No such file" does not litter the log -- also
# swallows the helper's own stderr line, which IS the payload. That silenced all
# 210 harnesses at once while every other check in this change stayed green.
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT   # DIVE-2692: fires on every exit path (incl. SKIP/precondition-fail early-exits); folds in tempdir cleanup so the two EXIT traps don't clobber each other.
cd "$(dirname "$0")/.."
SRC=src

TMP="$(mktemp -d /tmp/hb-materializer-unit.XXXXXX)"

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh cmd_task.sh cmd_org.sh cmd_project.sh cmd_heartbeat.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done

STATE_DIR="$TMP"
TASKS_DIR="$STATE_DIR/tasks"
TASKS_DB="$TASKS_DIR/tasks.db"
JSON_MODE=1
mkdir -p "$TASKS_DIR"
set +e   # header.sh enabled `set -e`; asserts below deliberately probe states

tasks_db_init

LOG="$TMP/log"; : >"$LOG"
_hb_log() { printf '%s\n' "$*" >>"$LOG"; }

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

# Every minute (5-field cron '* * * * *') so it always matches whatever `now`
# the materializer is called with.
mk_template() {  # mk_template <title> <status> -> row id
  local title="$1" status="$2"
  db "INSERT INTO tasks (title, body, priority, assignee, created_by, kind, schedule, status)
      VALUES ($(sqlq "$title"), '', 'medium', 'main', 'main', 'recurring', '* * * * *', $(sqlq "$status"));
      SELECT last_insert_rowid();"
}

instances_of() {  # instances_of <template_id> -> count of spawned standard todos
  db "SELECT COUNT(*) FROM tasks WHERE from_template_id=${1};"
}

last_fired_of() { db "SELECT COALESCE(last_fired_at,'') FROM tasks WHERE id=${1};"; }

t_todo=$(mk_template "todo template"      todo)
t_cancelled=$(mk_template "cancelled template" cancelled)
t_blocked=$(mk_template "blocked template"     blocked)
t_done=$(mk_template "done template"           done)

now=$(date -u +%s)
_hb_materialize_recurring "$now"

if [[ "$(instances_of "$t_todo")" == "1" ]]; then
  ok_t "todo template fires"
else
  bad_t "todo template fires" "expected 1 spawned instance, got $(instances_of "$t_todo")"
fi
if [[ -n "$(last_fired_of "$t_todo")" ]]; then
  ok_t "todo template stamps last_fired_at"
else
  bad_t "todo template stamps last_fired_at" "last_fired_at still empty"
fi

for pair in "cancelled:$t_cancelled" "blocked:$t_blocked" "done:$t_done"; do
  name="${pair%%:*}"; tid="${pair##*:}"
  if [[ "$(instances_of "$tid")" == "0" ]]; then
    ok_t "$name template does NOT fire"
  else
    bad_t "$name template does NOT fire" "expected 0 spawned instances, got $(instances_of "$tid")"
  fi
  if [[ -z "$(last_fired_of "$tid")" ]]; then
    ok_t "$name template last_fired_at stays unset"
  else
    bad_t "$name template last_fired_at stays unset" "got $(last_fired_of "$tid")"
  fi
done

# DIVE-2055 defect 2: `task ls --recurring` must key on the same live
# predicate as the materializer — default listing shows only the todo
# template; --all shows every template regardless of status.
default_list=$(cmd_task_ls --recurring)
all_list=$(cmd_task_ls --recurring --all)

if grep -q "todo template" <<<"$default_list" && ! grep -q "cancelled template" <<<"$default_list" \
   && ! grep -q "blocked template" <<<"$default_list" && ! grep -q "done template" <<<"$default_list"; then
  ok_t "task ls --recurring default shows only the live template"
else
  bad_t "task ls --recurring default shows only the live template" "$default_list"
fi

if grep -q "todo template" <<<"$all_list" && grep -q "cancelled template" <<<"$all_list" \
   && grep -q "blocked template" <<<"$all_list" && grep -q "done template" <<<"$all_list"; then
  ok_t "task ls --recurring --all shows every template"
else
  bad_t "task ls --recurring --all shows every template" "$all_list"
fi

# ---------------------------------------------------------------------------
# DIVE-2237: a SKIP must leave a trace on the row, not only in _hb_log.
#
# The dedup itself is unchanged and is not under test here — what is under test
# is whether the board can tell "the materializer looked at this template and
# declined" apart from "the scheduler never reached it". Before this change both
# readings were the same one: a stale last_fired_at.
#
# NOTE ON THE CLOCK. _hb_materialize_recurring has a same-minute guard that
# `continue`s BEFORE the dedup check, so two passes in one wall-clock minute
# would never reach the skip branch and every arm below would be vacuously
# green. Each pass is therefore handed a `now` two minutes after the last, and
# the cron is '* * * * *' so it still matches.
last_skipped_of() { db "SELECT COALESCE(last_skipped_at,'') FROM tasks WHERE id=${1};"; }
ident_of_instance() { db "SELECT ident FROM tasks WHERE from_template_id=${1} ORDER BY id LIMIT 1;"; }

t_sup=$(mk_template "suppressed template" todo)
t0=$(date -u +%s)

# Pass 1 — nothing open yet, so it fires. This is also the ANCHOR for the skip
# stamp: the FIRE path must not touch last_skipped_at, or a non-empty value
# below would prove nothing about the skip path.
_hb_materialize_recurring "$t0"
if [[ "$(instances_of "$t_sup")" == "1" ]]; then
  ok_t "2237 anchor: first pass fires (one instance)"
else
  bad_t "2237 anchor: first pass fires (one instance)" "got $(instances_of "$t_sup")"
fi
if [[ -z "$(last_skipped_of "$t_sup")" ]]; then
  ok_t "2237 anchor: a FIRE does not stamp last_skipped_at"
else
  bad_t "2237 anchor: a FIRE does not stamp last_skipped_at" "got $(last_skipped_of "$t_sup")"
fi

# Differential for the last_fired arm. Both passes land in the same wall-clock
# second, so "unchanged" would be trivially true even if the skip path DID
# write last_fired_at = datetime('now'). Park it on a sentinel first: any write
# by the skip path now shows up as a value that is obviously not the sentinel.
# (The sentinel is far in the past, so the same-minute guard still lets the
# pass through to the dedup.)
SENTINEL='2000-01-01 00:00:00'
db "UPDATE tasks SET last_fired_at='${SENTINEL}' WHERE id=${t_sup};" >/dev/null

# Pass 2 — the pass-1 instance is still open, so this is the skip.
_hb_materialize_recurring "$((t0 + 120))"
if [[ "$(instances_of "$t_sup")" == "1" ]]; then
  ok_t "2237 skip: open instance still suppresses the fire (dedup unchanged)"
else
  bad_t "2237 skip: open instance still suppresses the fire (dedup unchanged)" \
        "expected 1 instance, got $(instances_of "$t_sup")"
fi
if [[ "$(last_fired_of "$t_sup")" == "$SENTINEL" ]]; then
  ok_t "2237 skip: last_fired_at is NOT advanced by a skip"
else
  bad_t "2237 skip: last_fired_at is NOT advanced by a skip" \
        "sentinel was '${SENTINEL}', now '$(last_fired_of "$t_sup")'"
fi
skipped_after_skip=$(last_skipped_of "$t_sup")
if [[ -n "$skipped_after_skip" ]]; then
  ok_t "2237 skip: last_skipped_at IS stamped"
else
  bad_t "2237 skip: last_skipped_at IS stamped" "still empty after a skipped tick"
fi

# The listing is the surface. Both renderers, because this harness runs with
# JSON_MODE=1 and would otherwise never execute the -box branch at all.
inst_ident=$(ident_of_instance "$t_sup")
json_list=$(cmd_task_ls --recurring)
JSON_MODE=0 box_list=$(cmd_task_ls --recurring)

if grep -q '"last_skipped_at"' <<<"$json_list" \
   && [[ "$(jq -r --arg i "$inst_ident" '.data.tasks[] | select(.title=="suppressed template") | .blocked_by' <<<"$json_list")" == "$inst_ident" ]]; then
  ok_t "2237 surface: --json carries last_skipped_at + names the blocking instance"
else
  bad_t "2237 surface: --json carries last_skipped_at + names the blocking instance" "$json_list"
fi
if grep -q 'last_skipped' <<<"$box_list" && grep -q 'blocked_by' <<<"$box_list" \
   && grep -q "$inst_ident" <<<"$box_list"; then
  ok_t "2237 surface: task ls --recurring table shows the skip + the blocker"
else
  bad_t "2237 surface: task ls --recurring table shows the skip + the blocker" "$box_list"
fi
# Liveness for that box arm: a template with NO open instance must NOT be
# reported as blocked, or the two greps above would pass on a table that marks
# everything.
if [[ "$(awk -v t='todo template' '$0 ~ t' <<<"$box_list" | grep -c "$inst_ident")" == "0" ]]; then
  ok_t "2237 surface: an unblocked template is not marked blocked"
else
  bad_t "2237 surface: an unblocked template is not marked blocked" "$box_list"
fi

# Pass 3 — close the blocker; the template must fire again, and the historical
# skip stamp must survive (it records what happened, it is not a live flag).
db "UPDATE tasks SET status='done' WHERE from_template_id=${t_sup};" >/dev/null
_hb_materialize_recurring "$((t0 + 240))"
if [[ "$(instances_of "$t_sup")" == "2" ]]; then
  ok_t "2237 recovery: closing the blocker lets the template fire again"
else
  bad_t "2237 recovery: closing the blocker lets the template fire again" \
        "expected 2 instances, got $(instances_of "$t_sup")"
fi
if [[ "$(last_fired_of "$t_sup")" != "$SENTINEL" ]]; then
  ok_t "2237 recovery: a real fire DOES advance last_fired_at"
else
  bad_t "2237 recovery: a real fire DOES advance last_fired_at" "still on the sentinel"
fi
if [[ "$(last_skipped_of "$t_sup")" == "$skipped_after_skip" ]]; then
  ok_t "2237 recovery: the fire leaves the skip history intact"
else
  bad_t "2237 recovery: the fire leaves the skip history intact" \
        "was '${skipped_after_skip}', now '$(last_skipped_of "$t_sup")'"
fi

# ---------------------------------------------------------------------------
# DIVE-2273: a FAILED count read is NOT a suppression.
#
# The materializer decided "an open instance exists" from
#   open=$(db "SELECT COUNT(*) ..." 2>/dev/null || echo 1)
# so an unreadable DB was absorbed into the legitimate magnitude 1, took the
# skip branch, and — since DIVE-2237 — STAMPED last_skipped_at. That forges a
# suppression the scheduler never observed, and the DIVE-2237 reading table
# sends a human to close a blocker that does not exist.
#
# A healthy DB cannot see any of this, so these arms FORCE THE READ TO FAIL.
# The stub intercepts by the materializer's own query text keyed to ONE
# template id, which buys the control below: a second template in the SAME pass
# reads normally and must still fire. Without that control, "did not spawn"
# would also be satisfied by a pass that did nothing at all.
eval "orig_db() $(declare -f db | tail -n +2)"
DB_FAIL_MATCH=''      # substring of the SQL to intercept; '' disables the stub
DB_FAIL_MODE='error'  # error = stderr + non-zero rc | empty = rc 0, no output
db() {
  if [[ -n "$DB_FAIL_MATCH" && "$1" == *"$DB_FAIL_MATCH"* ]]; then
    if [[ "$DB_FAIL_MODE" == 'error' ]]; then
      printf 'Error: database disk image is malformed\n' >&2
      return 11
    fi
    return 0   # the other half of the old collapse: `${open:-1}` made "" mean 1
  fi
  orig_db "$1"
}

t_err=$(mk_template "unreadable-count template" todo)
t_ctl=$(mk_template "healthy control template"  todo)
# Park both on the sentinel so "nothing was stamped" is a real observation
# rather than two writes that happen to land in the same second.
db "UPDATE tasks SET last_fired_at='${SENTINEL}' WHERE id IN (${t_err}, ${t_ctl});" >/dev/null
: >"$LOG"

DB_FAIL_MATCH="from_template_id=${t_err} AND status NOT IN"
DB_FAIL_MODE='error'
_hb_materialize_recurring "$((t0 + 360))"
DB_FAIL_MATCH=''

# Grade the guard's own decision first: if the stub never fired, every arm
# below is vacuous and this one is the only thing that says so.
if grep -q 'UNREADABLE' "$LOG"; then
  ok_t "2273 read-error: the failed count is logged AS a failed read"
else
  bad_t "2273 read-error: the failed count is logged AS a failed read" "$(cat "$LOG")"
fi
if [[ "$(last_skipped_of "$t_err")" == "" ]]; then
  ok_t "2273 read-error: NO last_skipped_at — an error is not a suppression"
else
  bad_t "2273 read-error: NO last_skipped_at — an error is not a suppression" \
        "forged suppression stamped at '$(last_skipped_of "$t_err")'"
fi
if [[ "$(instances_of "$t_err")" == "0" ]]; then
  ok_t "2273 read-error: still skips (fire decision unchanged, deliberately)"
else
  bad_t "2273 read-error: still skips (fire decision unchanged, deliberately)" \
        "expected 0 instances, got $(instances_of "$t_err")"
fi
if [[ "$(last_fired_of "$t_err")" == "$SENTINEL" ]]; then
  ok_t "2273 read-error: last_fired_at untouched (the tick stamped nothing)"
else
  bad_t "2273 read-error: last_fired_at untouched (the tick stamped nothing)" \
        "sentinel was '${SENTINEL}', now '$(last_fired_of "$t_err")'"
fi
# The control. Same pass, same clock, read NOT intercepted.
if [[ "$(instances_of "$t_ctl")" == "1" && "$(last_fired_of "$t_ctl")" != "$SENTINEL" ]]; then
  ok_t "2273 control: a healthy template in the SAME pass still fires"
else
  bad_t "2273 control: a healthy template in the SAME pass still fires" \
        "instances=$(instances_of "$t_ctl") last_fired=$(last_fired_of "$t_ctl")"
fi

# Second forging input: rc 0 with EMPTY output. `${open:-1}` turned that into 1
# too, so it forged a suppression down a path the rc check alone never touches.
: >"$LOG"
DB_FAIL_MATCH="from_template_id=${t_err} AND status NOT IN"
DB_FAIL_MODE='empty'
_hb_materialize_recurring "$((t0 + 480))"
DB_FAIL_MATCH=''
if grep -q 'UNREADABLE' "$LOG" && [[ "$(last_skipped_of "$t_err")" == "" ]] \
   && [[ "$(instances_of "$t_err")" == "0" ]]; then
  ok_t "2273 empty read: rc 0 with no output is also NOT a suppression"
else
  bad_t "2273 empty read: rc 0 with no output is also NOT a suppression" \
        "log=$(cat "$LOG") last_skipped='$(last_skipped_of "$t_err")' instances=$(instances_of "$t_err")"
fi

# THE DIFFERENTIAL. With the stub off and nothing else changed, the same
# template must fire. This is what makes the three arms above mean "the read
# failure suppressed it" instead of "something else made it ineligible" — a
# wrong-target success looks identical to a right one until you show the target
# recovers when the injected fault is removed.
_hb_materialize_recurring "$((t0 + 600))"
if [[ "$(instances_of "$t_err")" == "1" ]]; then
  ok_t "2273 differential: the same template fires once the read recovers"
else
  bad_t "2273 differential: the same template fires once the read recovers" \
        "expected 1 instance, got $(instances_of "$t_err")"
fi
if [[ "$(last_skipped_of "$t_err")" == "" ]]; then
  ok_t "2273 differential: no suppression was ever recorded for it"
else
  bad_t "2273 differential: no suppression was ever recorded for it" \
        "got '$(last_skipped_of "$t_err")'"
fi

# ---------------------------------------------------------------------------
# DIVE-2271: a FAILED skip stamp must be visible without aborting the tick.
#
# last_skipped_at is telemetry, so its write remains best-effort. The old
# `2>/dev/null || true` got the non-fatal half right but discarded sqlite's
# only explanation for a NULL stamp. Force this exact UPDATE to fail, then
# prove both halves of the contract: the pass completes and the error reaches
# _hb_log. The recovery pass is the differential proving the stub hit the
# intended write rather than making the template ineligible.
t_stamp=$(mk_template "failed-stamp template" todo)
_hb_materialize_recurring "$((t0 + 720))"
db "UPDATE tasks SET last_fired_at='${SENTINEL}' WHERE id=${t_stamp};" >/dev/null
: >"$LOG"

DB_FAIL_MATCH="UPDATE tasks SET last_skipped_at=datetime('now'), last_skip_reason='open instance' WHERE id=${t_stamp}"
DB_FAIL_MODE='error'
_hb_materialize_recurring "$((t0 + 840))"
DB_FAIL_MATCH=''

if grep -q 'last_skipped_at stamp FAILED: Error: database disk image is malformed' "$LOG"; then
  ok_t "2271 stamp-error: failed last_skipped_at write is visible in _hb_log"
else
  bad_t "2271 stamp-error: failed last_skipped_at write is visible in _hb_log" "$(cat "$LOG")"
fi
if grep -q 'pass done' "$LOG" && [[ "$(instances_of "$t_stamp")" == "1" ]] \
   && [[ -z "$(last_skipped_of "$t_stamp")" ]]; then
  ok_t "2271 stamp-error: failure is non-fatal and does not forge a stamp"
else
  bad_t "2271 stamp-error: failure is non-fatal and does not forge a stamp" \
        "log=$(cat "$LOG") instances=$(instances_of "$t_stamp") last_skipped='$(last_skipped_of "$t_stamp")'"
fi

_hb_materialize_recurring "$((t0 + 960))"
if [[ -n "$(last_skipped_of "$t_stamp")" ]]; then
  ok_t "2271 differential: the same skip stamps after the write recovers"
else
  bad_t "2271 differential: the same skip stamps after the write recovers"
fi

# ===========================================================================
# DIVE-2272: the per-template overlap policy (--on-overlap=skip|spawn).
#
# The arms below are ordered so the DANGEROUS one is not vacuous. Arm 4 is the
# ticket's non-negotiable requirement: FORCE THE COUNT READ TO FAIL under
# on_overlap='spawn' and assert the tick neither spawns nor stamps. Exercising a
# healthy read proves nothing about the property that matters, because the whole
# hazard is that promoting `open` from a BOOLEAN to a MAGNITUDE re-aims its error
# sentinel — the old `|| echo 1` is conservative against "nonzero -> skip" and
# PERMISSIVE against "1 < 3 -> spawn", and the bound that is supposed to backstop
# spawn is computed from the very read that is failing.
mk_tmpl_policy() {  # mk_tmpl_policy <title> <skip|spawn> [bound] -> row id
  local tid; tid=$(mk_template "$1" todo)
  db "UPDATE tasks SET on_overlap=$(sqlq "$2"), overlap_bound=${3:-NULL} WHERE id=${tid};" >/dev/null
  printf '%s' "$tid"
}
open_of() { db "SELECT COUNT(*) FROM tasks WHERE from_template_id=${1} AND status NOT IN ('done','cancelled');"; }

# --- Arm 1: the NO-OP MIGRATION. A template with on_overlap NULL (every template
# that predates this column) must behave byte-for-byte as before: fire once, then
# be suppressed by its own open instance, stamping last_skipped_at.
t_legacy=$(mk_template "legacy NULL-policy template" todo)
_hb_materialize_recurring "$((t0 + 1080))"
legacy_after_first=$(instances_of "$t_legacy")
: >"$LOG"
_hb_materialize_recurring "$((t0 + 1200))"
if [[ "$legacy_after_first" == "1" && "$(instances_of "$t_legacy")" == "1" \
      && -n "$(last_skipped_of "$t_legacy")" ]]; then
  ok_t "2272 no-op migration: on_overlap NULL still dedups and stamps (today's behaviour)"
else
  bad_t "2272 no-op migration: on_overlap NULL still dedups and stamps (today's behaviour)" \
        "first=${legacy_after_first} now=$(instances_of "$t_legacy") last_skipped='$(last_skipped_of "$t_legacy")'"
fi

# --- Arm 2: an EXPLICIT skip is identical to NULL. Stored as a value (not left
# NULL) so "classified as skip" and "never classified" stay distinguishable, but
# the SCHEDULER must not be able to tell them apart.
t_skip=$(mk_tmpl_policy "explicit skip template" skip)
_hb_materialize_recurring "$((t0 + 1320))"
_hb_materialize_recurring "$((t0 + 1440))"
if [[ "$(instances_of "$t_skip")" == "1" && -n "$(last_skipped_of "$t_skip")" ]]; then
  ok_t "2272 explicit skip: behaves exactly like the NULL default"
else
  bad_t "2272 explicit skip: behaves exactly like the NULL default" \
        "instances=$(instances_of "$t_skip") last_skipped='$(last_skipped_of "$t_skip")'"
fi

# --- Arm 3: spawn fires DESPITE open instances, up to the bound, and at the bound
# degrades to EXACTLY today's skip-and-stamp rather than new alarm machinery.
t_spawn=$(mk_tmpl_policy "spawn template (bound 3)" spawn 3)
_hb_materialize_recurring "$((t0 + 1560))"
_hb_materialize_recurring "$((t0 + 1680))"
if [[ "$(instances_of "$t_spawn")" == "2" ]]; then
  ok_t "2272 spawn: fires a SECOND instance while the first is still open"
else
  bad_t "2272 spawn: fires a SECOND instance while the first is still open" \
        "expected 2 instances, got $(instances_of "$t_spawn")"
fi
_hb_materialize_recurring "$((t0 + 1800))"     # -> 3 open, i.e. AT the bound
spawn_at_bound=$(instances_of "$t_spawn")
db "UPDATE tasks SET last_skipped_at=NULL WHERE id=${t_spawn};" >/dev/null
: >"$LOG"
_hb_materialize_recurring "$((t0 + 1920))"     # the tick that must NOT fire
if [[ "$spawn_at_bound" == "3" && "$(instances_of "$t_spawn")" == "3" ]]; then
  ok_t "2272 spawn bound: the 4th slot does NOT fire — 3 open is the ceiling"
else
  bad_t "2272 spawn bound: the 4th slot does NOT fire — 3 open is the ceiling" \
        "at_bound=${spawn_at_bound} after=$(instances_of "$t_spawn")"
fi
if [[ -n "$(last_skipped_of "$t_spawn")" ]] && grep -q 'skip (bounded)' "$LOG"; then
  ok_t "2272 spawn bound: degrades to skip AND stamps last_skipped_at (the legible path)"
else
  bad_t "2272 spawn bound: degrades to skip AND stamps last_skipped_at (the legible path)" \
        "last_skipped='$(last_skipped_of "$t_spawn")' log=$(cat "$LOG")"
fi
# The differential: closing one instance drops below the bound and the beat resumes.
db "UPDATE tasks SET status='done' WHERE id=(SELECT MIN(id) FROM tasks WHERE from_template_id=${t_spawn});" >/dev/null
_hb_materialize_recurring "$((t0 + 2040))"
if [[ "$(open_of "$t_spawn")" == "3" && "$(instances_of "$t_spawn")" == "4" ]]; then
  ok_t "2272 spawn differential: back under the bound, the beat fires again"
else
  bad_t "2272 spawn differential: back under the bound, the beat fires again" \
        "open=$(open_of "$t_spawn") total=$(instances_of "$t_spawn")"
fi

# --- Arm 4 (THE REQUIRED ONE): FORCE THE COUNT READ TO FAIL under spawn.
#
# This is the arm the ticket says cannot be omitted. Under the OLD collapse the
# read failure became the literal 1; 1 < 3, so the bound would not trip and the
# tick would SPAWN on a DB it could not read — a fail-open that WRITES, and one
# the bound cannot backstop because the bound is derived from the same read.
# Both forging inputs are exercised: a non-zero exit AND rc 0 with empty output.
t_spawn_err=$(mk_tmpl_policy "spawn template, unreadable count" spawn 3)
t_spawn_ctl=$(mk_tmpl_policy "spawn control, healthy read"      spawn 3)
_hb_materialize_recurring "$((t0 + 2160))"     # one real instance each
db "UPDATE tasks SET last_fired_at='${SENTINEL}', last_skipped_at=NULL WHERE id IN (${t_spawn_err}, ${t_spawn_ctl});" >/dev/null
err_before=$(instances_of "$t_spawn_err")

for mode in error empty; do
  : >"$LOG"
  DB_FAIL_MATCH="from_template_id=${t_spawn_err} AND status NOT IN"
  DB_FAIL_MODE="$mode"
  _hb_materialize_recurring "$((t0 + 2280))"
  DB_FAIL_MATCH=''
  # Grade the stub itself first: if it never fired, every assertion below is
  # vacuous and this is the only line that would say so.
  if grep -q 'UNREADABLE' "$LOG"; then
    ok_t "2272 spawn read-fail (${mode}): the failed count is logged AS a failed read"
  else
    bad_t "2272 spawn read-fail (${mode}): the failed count is logged AS a failed read" "$(cat "$LOG")"
  fi
  if [[ "$(instances_of "$t_spawn_err")" == "$err_before" ]]; then
    ok_t "2272 spawn read-fail (${mode}): does NOT spawn — the failure never reaches the bound"
  else
    bad_t "2272 spawn read-fail (${mode}): does NOT spawn — the failure never reaches the bound" \
          "the fail-open reversed direction and WROTE: ${err_before} -> $(instances_of "$t_spawn_err")"
  fi
  if [[ -z "$(last_skipped_of "$t_spawn_err")" ]]; then
    ok_t "2272 spawn read-fail (${mode}): stamps NO suppression — an error is not a dedup decision"
  else
    bad_t "2272 spawn read-fail (${mode}): stamps NO suppression — an error is not a dedup decision" \
          "forged suppression at '$(last_skipped_of "$t_spawn_err")'"
  fi
  if [[ "$(last_fired_of "$t_spawn_err")" == "$SENTINEL" ]]; then
    ok_t "2272 spawn read-fail (${mode}): last_fired_at untouched — the tick stamped nothing"
  else
    bad_t "2272 spawn read-fail (${mode}): last_fired_at untouched — the tick stamped nothing" \
          "sentinel '${SENTINEL}', now '$(last_fired_of "$t_spawn_err")'"
  fi
  db "UPDATE tasks SET last_fired_at='${SENTINEL}' WHERE id=${t_spawn_ctl};" >/dev/null
done

# The control + the differential, together: a healthy spawn template in the SAME
# passes kept firing (so the fault was targeted, not global), and the injured one
# recovers the moment the stub is removed (so the arms above measured the fault
# and not some unrelated ineligibility).
if [[ "$(instances_of "$t_spawn_ctl")" -gt 1 ]]; then
  ok_t "2272 spawn control: a healthy spawn template in the SAME pass still fires"
else
  bad_t "2272 spawn control: a healthy spawn template in the SAME pass still fires" \
        "instances=$(instances_of "$t_spawn_ctl")"
fi
_hb_materialize_recurring "$((t0 + 2400))"
if [[ "$(instances_of "$t_spawn_err")" -gt "$err_before" ]]; then
  ok_t "2272 spawn differential: the same template fires once the read recovers"
else
  bad_t "2272 spawn differential: the same template fires once the read recovers" \
        "still ${err_before}"
fi

# --- Arm 5: the default bound applies when the template sets none, and it is the
# SHARED constant — not a second copy that can drift from `task ls --recurring`.
t_dflt=$(mk_tmpl_policy "spawn template, default bound" spawn)
for i in 1 2 3 4 5; do _hb_materialize_recurring "$((t0 + 2520 + i * 120))"; done
if [[ "$(instances_of "$t_dflt")" == "${TASKS_OVERLAP_BOUND_DEFAULT}" ]]; then
  ok_t "2272 default bound: an unset overlap_bound stops at TASKS_OVERLAP_BOUND_DEFAULT (${TASKS_OVERLAP_BOUND_DEFAULT})"
else
  bad_t "2272 default bound: an unset overlap_bound stops at TASKS_OVERLAP_BOUND_DEFAULT (${TASKS_OVERLAP_BOUND_DEFAULT})" \
        "expected ${TASKS_OVERLAP_BOUND_DEFAULT} instances, got $(instances_of "$t_dflt")"
fi

# --- Arm 6: the LISTING must not tell a different story than the SCHEDULER.
# The DIVE-2055 rule for this table, load-bearing now that there are two policies
# for it to disagree about. `blocked_by` under skip names the blocking instance
# (covered above); under spawn an open instance blocks NOTHING until the bound, so
# naming it would send a reader to close a row that is suppressing nothing — the
# same wasted trip DIVE-2273's forged last_skipped_at sends them on.
t_disp=$(mk_tmpl_policy "display-policy spawn template" spawn 2)
_hb_materialize_recurring "$((t0 + 3240))"      # 1 open, UNDER the bound
# NB: the 2237 surface arms above ran `JSON_MODE=0 box_list=$(...)`, which is TWO
# ASSIGNMENTS, not a prefixed command — so JSON_MODE stayed 0 from there on. Set
# the renderer explicitly here rather than inheriting whatever the last arm left.
JSON_MODE=1
disp_json=$(cmd_task_ls --recurring)
disp_under=$(jq -r '.data.tasks[] | select(.title=="display-policy spawn template") | .blocked_by' <<<"$disp_json")
disp_pol=$(jq -r '.data.tasks[] | select(.title=="display-policy spawn template") | .on_overlap' <<<"$disp_json")
if [[ "$disp_under" == "null" || -z "$disp_under" ]]; then
  ok_t "2272 display: under the bound, a spawn template is NOT reported blocked"
else
  bad_t "2272 display: under the bound, a spawn template is NOT reported blocked" \
        "blocked_by='${disp_under}' — the listing claims a suppression the scheduler is not applying"
fi
if [[ "$disp_pol" == "spawn" ]]; then
  ok_t "2272 display: the policy itself is on the row, not left to be inferred"
else
  bad_t "2272 display: the policy itself is on the row, not left to be inferred" "got '${disp_pol}'"
fi
# AT the bound the scheduler really does skip, so now the listing must say so.
_hb_materialize_recurring "$((t0 + 3360))"      # 2 open == bound
JSON_MODE=1
disp_at=$(jq -r '.data.tasks[] | select(.title=="display-policy spawn template") | .blocked_by' <<<"$(cmd_task_ls --recurring)")
# And the same fact through the OTHER renderer, which is the one a human reads.
JSON_MODE=0 && disp_box=$(cmd_task_ls --recurring); JSON_MODE=1
: >"$LOG"
_hb_materialize_recurring "$((t0 + 3480))"
if [[ "$disp_at" == "bound 2/2" ]] && grep -q 'skip (bounded)' "$LOG"; then
  ok_t "2272 display: AT the bound the listing reports 'bound 2/2' and the scheduler agrees it skipped"
else
  bad_t "2272 display: AT the bound the listing reports 'bound 2/2' and the scheduler agrees it skipped" \
        "blocked_by='${disp_at}' log=$(cat "$LOG")"
fi
if grep -q 'bound 2/2' <<<"$disp_box" && grep -q 'on_overlap' <<<"$disp_box"; then
  ok_t "2272 display: the box renderer carries the same bound + a policy column"
else
  bad_t "2272 display: the box renderer carries the same bound + a policy column" "$disp_box"
fi

# ---------------------------------------------------------------------------
# DIVE-5218: BOUNDED CATCH-UP. A template due in a minute that NO pass evaluated
# (the tick overran 60s) used to be dropped: DIVE-1236's `0 3 * * *` on
# 2026-09-29, passes at 02:59:09 and 03:01:05. Every arm below drives the pass
# minute through the durable last-pass file, the same way two ticks would.
#
# THE CLOCK: these arms run two days in the PAST. last_fired_at is stamped with
# the real datetime('now'), so a past slot reads as "already fired" once the
# template has fired -- which is what the re-fire arm needs -- and a fresh
# template (empty last_fired_at) is never blocked by it.
db "UPDATE tasks SET status='cancelled' WHERE kind='recurring';"   # earlier arms' every-minute templates out of the way
LP="$(_hb_mz_last_pass_file)"
B=$(( ($(date -u +%s) - 2*86400) / 3600 * 3600 ))      # an hour boundary, two days ago
cron_at() {  # cron_at <epoch> -> a cron that matches ONLY that minute (that day)
  local M H d m; read -r M H d m < <(date -u -d "@$1" +'%M %H %d %m')
  printf '%d %d %d %d *' "$((10#$M))" "$((10#$H))" "$((10#$d))" "$((10#$m))"
}
mk_at() {  # mk_at <title> <cron> [on_overlap] [bound] -> row id
  db "INSERT INTO tasks (title, body, priority, assignee, created_by, kind, schedule, status, on_overlap, overlap_bound)
      VALUES ($(sqlq "$1"), '', 'medium', 'main', 'main', 'recurring', $(sqlq "$2"), 'todo',
              $( [[ -n "${3:-}" ]] && sqlq "$3" || echo NULL ), $( [[ -n "${4:-}" ]] && echo "$4" || echo NULL ));
      SELECT last_insert_rowid();"
}

# K1 — THE ROW. Slot at B+30m; passes at B+29m and B+31m+5s, none in B+30m.
k1=$(mk_at "5218 missed-minute template" "$(cron_at $((B + 1800)))")
printf '%s\n' "$((B + 1740))" >"$LP"; : >"$LOG"
_hb_materialize_recurring "$((B + 1865))"
if [[ "$(instances_of "$k1")" == "1" ]]; then
  ok_t "5218 K1: a slot between two passes 2 min apart fires exactly once"
else
  bad_t "5218 K1: a slot between two passes 2 min apart fires exactly once" "instances=$(instances_of "$k1") log=$(cat "$LOG")"
fi
slot_hm=$(date -u -d "@$((B + 1800))" +'%Y-%m-%d %H:%M')
if grep -q "fired -> new standard todo (catch-up: slot ${slot_hm} UTC" "$LOG" && grep -q 'catch-up: 1 minute(s)' "$LOG"; then
  ok_t "5218 K1: the catch-up fire logs its slot minute"
else
  bad_t "5218 K1: the catch-up fire logs its slot minute" "$(cat "$LOG")"
fi
if [[ "$(cat "$LP")" == "$((B + 1860))" ]]; then
  ok_t "5218 K1: the pass records its own minute durably for the next pass"
else
  bad_t "5218 K1: the pass records its own minute durably for the next pass" "last-pass=$(cat "$LP" 2>&1)"
fi

# K2 — NO RE-FIRE. Close the instance so the dedup cannot be what holds it,
# then: a second pass in the same minute, the next minute, and a pass whose
# window is FORCED back over the slot (only the last_fired_at guard stops that).
db "UPDATE tasks SET status='done' WHERE from_template_id=${k1};"
_hb_materialize_recurring "$((B + 1900))"
_hb_materialize_recurring "$((B + 1925))"
printf '%s\n' "$((B + 1740))" >"$LP"
_hb_materialize_recurring "$((B + 1870))"
if [[ "$(instances_of "$k1")" == "1" ]]; then
  ok_t "5218 K2: later passes over the same window do not re-fire the slot"
else
  bad_t "5218 K2: later passes over the same window do not re-fire the slot" "instances=$(instances_of "$k1")"
fi

# K3 — THE BOUND. 17 minutes with no pass is an outage: nothing backfilled.
k3=$(mk_at "5218 over-bound template" "$(cron_at $((B + 9000)))")
printf '%s\n' "$((B + 9000 - 17*60))" >"$LP"; : >"$LOG"
_hb_materialize_recurring "$((B + 9065))"
if [[ "$(instances_of "$k3")" == "0" ]] && grep -q 'NOT backfilling' "$LOG"; then
  ok_t "5218 K3: a gap over the ${_HB_MZ_CATCHUP_MIN}m bound does not backfill, and says so"
else
  bad_t "5218 K3: a gap over the ${_HB_MZ_CATCHUP_MIN}m bound does not backfill, and says so" "instances=$(instances_of "$k3") log=$(cat "$LOG")"
fi
# ...and exactly AT the bound (15 missed minutes) it still catches up.
k3b=$(mk_at "5218 at-bound template" "$(cron_at $((B + 14400)))")
printf '%s\n' "$((B + 14400 - 15*60))" >"$LP"
_hb_materialize_recurring "$((B + 14400 + 65))"
if [[ "$(instances_of "$k3b")" == "1" ]]; then
  ok_t "5218 K3: a gap of exactly ${_HB_MZ_CATCHUP_MIN} missed minutes is still caught up"
else
  bad_t "5218 K3: a gap of exactly ${_HB_MZ_CATCHUP_MIN} missed minutes is still caught up" "instances=$(instances_of "$k3b")"
fi

# K4 — THE PACING FLOOR. A catch-up slot inside a held band is NOT fired, and
# since DIVE-5364 it STAMPS last_skipped_at with the pace reason (it used to
# stamp nothing, which left a team held for a day reading healthy on the board).
# last_fired_at is still untouched. Stubs in a subshell: this harness does not
# source grader_pool.sh.
k4=$(mk_at "5218 paced template" "$(cron_at $((B + 18000)))")
printf '%s\n' "$((B + 18000 - 60))" >"$LP"; : >"$LOG"
( _HB_PACE_USAGE='{}'
  _pace_band()      { printf 'pace: acct blind (stub)'; return 2; }
  _pace_admits()    { return 1; }
  _pace_band_name() { printf 'soft'; }
  registry_read()   { printf '{"agents":{}}'; }
  _hb_materialize_recurring "$((B + 18065))" )
k4_lf=$(last_fired_of "$k4"); k4_ls=$(last_skipped_of "$k4")
k4_why=$(db "SELECT COALESCE(last_skip_reason,'') FROM tasks WHERE id=${k4};")
k4_slot=$(date -u -d "@$((B + 18000))" +'%Y-%m-%d %H:%M')
# Its cron is a fixed date, so since DIVE-6807 the hold also says the slot is owed.
if [[ "$(instances_of "$k4")" == "0" && -z "$k4_lf" && -n "$k4_ls" && "$k4_why" == "pace soft on @self:main, owed ${k4_slot} UTC | acct blind (stub)" ]] \
   && grep -q "NOT fired — pacing floor soft.*Stamped last_skipped with the pace reason.*(catch-up: slot" "$LOG"; then
  ok_t "5364 K4: a paced catch-up slot logs NOT fired, leaves last_fired alone, and stamps last_skipped with the pace reason"
else
  bad_t "5364 K4: a paced catch-up slot logs NOT fired, leaves last_fired alone, and stamps last_skipped with the pace reason" \
        "instances=$(instances_of "$k4") last_fired='${k4_lf}' last_skipped='${k4_ls}' reason='${k4_why}' log=$(cat "$LOG")"
fi
# ...and `task ls --recurring` names the hold under blocked_by — there is no
# instance to close, so it must not read '-' (healthy) or an ident.
k4_row=$(JSON_MODE=0 cmd_task_ls --recurring --all 2>&1 | grep "5218 paced template")
if [[ "$k4_row" == *"pace soft on @self:main"* && "$k4_row" != *"acct blind (stub)"* ]]; then
  ok_t "5364 K4: task ls --recurring prints the pace hold under blocked_by (the short form, not the verdict)"
else
  bad_t "5364 K4: task ls --recurring prints the pace hold under blocked_by" "row=[${k4_row}] all=[$(JSON_MODE=0 cmd_task_ls --recurring --all 2>&1 | tail -5)]"
fi
# ...and once the template FIRES again the stale pace reason stops showing.
db "UPDATE tasks SET last_fired_at=datetime('now','+1 minute') WHERE id=${k4};"
k4_row=$(JSON_MODE=0 cmd_task_ls --recurring --all 2>&1 | grep "5218 paced template")
if [[ -n "$k4_row" && "$k4_row" != *"pace soft"* ]]; then
  ok_t "5364 K4: a fire newer than the hold clears the pace reason from blocked_by"
else
  bad_t "5364 K4: a fire newer than the hold clears the pace reason from blocked_by" "row=[${k4_row}]"
fi
# ...and a slot that ALREADY FIRED is never stamped as skipped, even if the
# floor holds on a later pass over the same window.
k4b=$(mk_at "5364 fired-then-paced template" "$(cron_at $((B + 19800)))")
db "UPDATE tasks SET last_fired_at=datetime('now') WHERE id=${k4b};"
printf '%s\n' "$((B + 19800 - 60))" >"$LP"
( _HB_PACE_USAGE='{}'
  _pace_band()      { printf 'pace: held (stub)'; return 3; }
  _pace_admits()    { return 1; }
  _pace_band_name() { printf 'hard'; }
  registry_read()   { printf '{"agents":{}}'; }
  _hb_materialize_recurring "$((B + 19865))" )
if [[ -z "$(last_skipped_of "$k4b")" ]]; then
  ok_t "5364 K4: an already-fired slot is not stamped as skipped by a later held pass"
else
  bad_t "5364 K4: an already-fired slot is not stamped as skipped by a later held pass" "last_skipped=$(last_skipped_of "$k4b")"
fi

# K5 — NO STATE, NO GUESS. With no last-pass record (first pass after install)
# only `now` is evaluated: a slot one minute back is not invented.
k5=$(mk_at "5218 no-state template" "$(cron_at $((B + 21600)))")
rm -f "$LP"
_hb_materialize_recurring "$((B + 21665))"
if [[ "$(instances_of "$k5")" == "0" && "$(cat "$LP" 2>/dev/null)" == "$((B + 21660))" ]]; then
  ok_t "5218 K5: with no last-pass record only now is evaluated, and the record is created"
else
  bad_t "5218 K5: with no last-pass record only now is evaluated, and the record is created" "instances=$(instances_of "$k5") last-pass=$(cat "$LP" 2>&1)"
fi

# K6 — ONCE PER PASS. An every-minute spawn template (no dedup to lean on) over
# a 6-minute window fires ONE instance, not six.
k6=$(mk_at "5218 every-minute spawn template" '* * * * *' spawn 50)
printf '%s\n' "$((B + 25200))" >"$LP"
_hb_materialize_recurring "$((B + 25200 + 6*60 + 5))"
if [[ "$(instances_of "$k6")" == "1" ]]; then
  ok_t "5218 K6: a multi-minute window fires a template at most once per pass"
else
  bad_t "5218 K6: a multi-minute window fires a template at most once per pass" "instances=$(instances_of "$k6")"
fi

# ---------------------------------------------------------------------------
# K7 — DIVE-6807: A HELD SLOT WITH NO NEXT SLOT FOR A DAY FIRES LATE. galina's
# yearly owner reminder (DIVE-14, "38 20 23 10 *") had its only slot held by
# the pacing floor on 2026-10-23 and "the next matching slot" was 2027. Such a
# hold is now stamped owed, stays quiet while the floor still holds, and fires
# once on the first pass the meter admits. A daily template keeps DIVE-4430's
# rule: skip, and the next slot re-asks the meter.
held_pass() {  # held_pass <now> — one pass with the floor holding every account
  ( _HB_PACE_USAGE='{}'
    _pace_band()      { printf 'pace: held (stub)'; return 3; }
    _pace_admits()    { return 1; }
    _pace_band_name() { printf 'hard'; }
    registry_read()   { printf '{"agents":{}}'; }
    _hb_materialize_recurring "$1" )
}
why_of() { db "SELECT COALESCE(last_skip_reason,'') FROM tasks WHERE id=${1};"; }
S7=$((B + 30000)); s7_hm=$(date -u -d "@${S7}" +'%Y-%m-%d %H:%M')
k7=$(mk_at "6807 yearly reminder" "$(cron_at "$S7")")
printf '%s\n' "$((S7 - 60))" >"$LP"; : >"$LOG"
held_pass "$((S7 + 5))"
if [[ "$(instances_of "$k7")" == "0" && -z "$(last_fired_of "$k7")" \
      && "$(why_of "$k7")" == "pace hard on @self:main, owed ${s7_hm} UTC | held (stub)" ]] \
   && grep -q "fires late once the meter allows (DIVE-6807)" "$LOG"; then
  ok_t "6807 K7: a held fixed-date slot is not fired and is stamped owed, with its slot"
else
  bad_t "6807 K7: a held fixed-date slot is not fired and is stamped owed, with its slot" \
        "instances=$(instances_of "$k7") reason='$(why_of "$k7")' log=$(cat "$LOG")"
fi
k7_row=$(JSON_MODE=0 cmd_task_ls --recurring --all 2>&1 | grep "6807 yearly reminder")
if [[ "$k7_row" == *"owed ${s7_hm} UTC"* ]]; then
  ok_t "6807 K7: task ls --recurring shows the owed slot under blocked_by"
else
  bad_t "6807 K7: task ls --recurring shows the owed slot under blocked_by" "row=[${k7_row}]"
fi
# Still held an hour later: nothing fires and nothing is re-stamped or logged.
: >"$LOG"
held_pass "$((S7 + 3600))"
if [[ "$(instances_of "$k7")" == "0" && "$(why_of "$k7")" == *"owed ${s7_hm} UTC"* ]] && ! grep -q "$(_hb_ident "$k7")" "$LOG"; then
  ok_t "6807 K7: while the floor still holds, an owed slot stays owed and quiet"
else
  bad_t "6807 K7: while the floor still holds, an owed slot stays owed and quiet" "instances=$(instances_of "$k7") log=$(cat "$LOG")"
fi
# The band clears two hours after the slot: the owed slot fires, late, once.
: >"$LOG"
_hb_materialize_recurring "$((S7 + 7200))"
if [[ "$(instances_of "$k7")" == "1" && -n "$(last_fired_of "$k7")" && "$(why_of "$k7")" == "pace hard on @self:main | held (stub)" ]] \
   && grep -q "$(_hb_ident "$k7") fired -> new standard todo (late: slot ${s7_hm} UTC was held by the pacing floor" "$LOG"; then
  ok_t "6807 K7: once the meter admits, the owed slot fires late and the owed marker is cleared"
else
  bad_t "6807 K7: once the meter admits, the owed slot fires late and the owed marker is cleared" \
        "instances=$(instances_of "$k7") reason='$(why_of "$k7")' log=$(cat "$LOG")"
fi
db "UPDATE tasks SET status='done' WHERE from_template_id=${k7};"
_hb_materialize_recurring "$((S7 + 7260))"
if [[ "$(instances_of "$k7")" == "1" ]]; then
  ok_t "6807 K7: a paid owed slot never fires a second time"
else
  bad_t "6807 K7: a paid owed slot never fires a second time" "instances=$(instances_of "$k7")"
fi
# A DAILY template keeps today's rule: held, not owed, and nothing fires late.
S7d=$((B + 36000))
read -r _dM _dH < <(date -u -d "@${S7d}" +'%M %H')
k7d=$(mk_at "6807 daily beat" "$((10#$_dM)) $((10#$_dH)) * * *")
printf '%s\n' "$((S7d - 60))" >"$LP"
held_pass "$((S7d + 5))"
_hb_materialize_recurring "$((S7d + 7200))"
if [[ "$(instances_of "$k7d")" == "0" && "$(why_of "$k7d")" == "pace hard on @self:main | held (stub)" ]]; then
  ok_t "6807 K7: a held daily slot is not owed and does not fire late (the next slot re-asks the meter)"
else
  bad_t "6807 K7: a held daily slot is not owed and does not fire late" "instances=$(instances_of "$k7d") reason='$(why_of "$k7d")'"
fi
# A fixed date that repeats within the day (twice an hour on it) is not owed:
# the scan finds its next slot.
S7r=$((B + 43200))
read -r _rH _rd _rm < <(date -u -d "@${S7r}" +'%H %d %m')
k7r=$(mk_at "6807 twice an hour on one date" "0,30 $((10#$_rH)) $((10#$_rd)) $((10#$_rm)) *")
printf '%s\n' "$((S7r - 60))" >"$LP"
held_pass "$((S7r + 5))"
if [[ "$(why_of "$k7r")" == "pace hard on @self:main | held (stub)" ]]; then
  ok_t "6807 K7: a fixed-date template with another slot within the day is not owed"
else
  bad_t "6807 K7: a fixed-date template with another slot within the day is not owed" "reason='$(why_of "$k7r")' sched=$(db "SELECT schedule FROM tasks WHERE id=${k7r};")"
fi
# A local-zone yearly reminder (the row's own shape) is owed the same way.
S7z=$((B + 50400))
read -r _zM _zH _zd _zm < <(TZ=Asia/Bangkok date -d "@${S7z}" +'%M %H %d %m')
k7z=$(mk_at "6807 Bangkok yearly reminder" "$((10#$_zM)) $((10#$_zH)) $((10#$_zd)) $((10#$_zm)) *")
db "UPDATE tasks SET schedule_tz='Asia/Bangkok' WHERE id=${k7z};"
printf '%s\n' "$((S7z - 60))" >"$LP"
held_pass "$((S7z + 5))"
_hb_materialize_recurring "$((S7z + 600))"
if [[ "$(instances_of "$k7z")" == "1" ]]; then
  ok_t "6807 K7: a held yearly reminder in a local zone fires late once the floor clears"
else
  bad_t "6807 K7: a held yearly reminder in a local zone fires late once the floor clears" "instances=$(instances_of "$k7z") reason='$(why_of "$k7z")'"
fi

# ---------------------------------------------------------------------------
# DIVE-11363: TWO HEARTBEAT RUNS AT ONCE FIRE A SLOT ONCE. Cron starts a tick
# while the last one still runs; on 2026-12-23 06:15:16Z two of them each logged
# "DIVE-11180 fired". Two real processes per round, held at a barrier right after
# the open-instance count, so both have read the template as due before either
# writes. Without the claim every round makes two.
db "UPDATE tasks SET status='cancelled' WHERE kind='recurring';"
eval "_db_real() $(declare -f db | sed 1d)"
N=$(( $(date -u +%s) / 60 * 60 ))
race_pass() {  # race_pass <now> <barrier dir> — one tick, in its own process
  local bdir="$2"
  db() {
    local rc=0 i
    _db_real "$@" || rc=$?
    if [[ "$1" == "SELECT COUNT(*) FROM tasks WHERE from_template_id="* ]]; then
      : >"$bdir/$BASHPID"
      for (( i = 0; i < 1000; i++ )); do
        (( $(ls "$bdir" | wc -l) >= 2 )) && { : >"$bdir.met"; break; }
        sleep 0.01
      done
    fi
    return "$rc"
  }
  _hb_materialize_recurring "$1"
}
race() {  # race <now>
  local bdir; bdir=$(mktemp -d "$TMP/barrier.XXXXXX")
  printf '%s\n' "$(( $1 - 60 ))" >"$LP"
  ( race_pass "$1" "$bdir" ) & ( race_pass "$1" "$bdir" ) & wait
  [[ -e "$bdir.met" ]] && met=$((met + 1))
}
for policy in skip spawn; do
  bad=""; met=0; : >"$LOG"
  for r in 1 2 3 4 5 6 7 8 9 10; do
    k=$(mk_at "11363 ${policy} race ${r}" "$(cron_at "$N")" "$policy" 3)
    race "$N"
    [[ "$(instances_of "$k")" == "1" ]] || bad+=" round${r}=$(instances_of "$k")"
    db "UPDATE tasks SET status='cancelled' WHERE id=${k};"
  done
  if [[ -z "$bad" && "$met" == "10" && "$(grep -c 'fired -> new' "$LOG")" == "10" && "$(grep -c 'already fired by another heartbeat run' "$LOG")" == "10" ]]; then
    ok_t "11363 ${policy}: two runs at once make one instance, 10 rounds of 10"
  else
    bad_t "11363 ${policy}: two runs at once make one instance, 10 rounds of 10" "met=${met}${bad} log=$(tail -6 "$LOG")"
  fi
done

# A template due twice in one hour still fires twice, each time under a race.
N2=$((N + 1800)); met=0
k=$(mk_at "11363 twice an hour" "$(date -u -d "@$N" +%-M),$(date -u -d "@$N2" +%-M) * * * *")
race "$N";  a=$(instances_of "$k")
db "UPDATE tasks SET status='done' WHERE from_template_id=${k};"
# The stamp is the wall clock and this test is not 30 minutes long: put the gap back.
db "UPDATE tasks SET last_fired_at=datetime(last_fired_at,'-30 minutes') WHERE id=${k};"
race "$N2"; b=$(instances_of "$k")
if [[ "$a/$b/$met" == "1/2/2" ]]; then
  ok_t "11363: a template due twice in one hour fires once per slot"
else
  bad_t "11363: a template due twice in one hour fires once per slot" "after slot1=$a after slot2=$b met=$met"
fi
db "UPDATE tasks SET status='cancelled' WHERE id=${k};"

# The slower run counts open instances AFTER the faster one fired: it must not
# record that brand-new instance as a blocker ("open instance") on the template.
k=$(mk_at "11363 late reader" "$(cron_at "$N")"); printf '%s\n' "$((N - 60))" >"$LP"
( db() {
    if [[ "$1" == "SELECT COUNT(*) FROM tasks WHERE from_template_id="* && ! -e "$TMP/other-ran" ]]; then
      : >"$TMP/other-ran"; ( _hb_materialize_recurring "$N" )
    fi
    _db_real "$@"
  }
  _hb_materialize_recurring "$N" )
if [[ -e "$TMP/other-ran" && "$(instances_of "$k")" == "1" && -z "$(last_skipped_of "$k")" ]]; then
  ok_t "11363: a run that lost the slot stamps no skip on the template"
else
  bad_t "11363: a run that lost the slot stamps no skip on the template" "instances=$(instances_of "$k") last_skipped=$(last_skipped_of "$k")"
fi

# A fire that cannot insert leaves the slot unclaimed, so the next pass retries.
k=$(mk_at "11363 insert fails" "$(cron_at "$((N + 60))")"); printf '%s\n' "$N" >"$LP"; : >"$LOG"
db "CREATE TRIGGER t11363 BEFORE INSERT ON tasks WHEN NEW.from_template_id=${k} BEGIN SELECT RAISE(ABORT,'stub 11363'); END;"
_hb_materialize_recurring "$((N + 60))"
lf=$(last_fired_of "$k"); db "DROP TRIGGER t11363;"
printf '%s\n' "$N" >"$LP"; _hb_materialize_recurring "$((N + 60))"
if [[ -z "$lf" && "$(instances_of "$k")" == "1" ]] && grep -q 'insert failed (.*stub 11363' "$LOG"; then
  ok_t "11363: a failed insert does not use up the slot, and logs why"
else
  bad_t "11363: a failed insert does not use up the slot, and logs why" "last_fired after failure='${lf}' instances=$(instances_of "$k") log=$(cat "$LOG")"
fi

echo "-- ${PASS} passed, ${FAIL} failed --"
[[ $FAIL -eq 0 ]]
