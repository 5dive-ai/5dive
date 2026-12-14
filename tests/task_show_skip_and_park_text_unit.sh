#!/usr/bin/env bash
# TIER: core
# DIVE-10646 — the text `task show` prints what a lead needs that only --json
# carried: a recurring template's last fire and newer skip (with the skip's first
# clause, as `task ls --recurring` shows it), and a parked row's wake time and
# reason. A standard, unparked row prints none of it, and --json is untouched.
# Run: bash tests/task_show_skip_and_park_text_unit.sh   (no root, no network)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src
TMP="$(mktemp -d /tmp/show-skip-park-unit.XXXXXX)"
# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh cmd_task.sh cmd_org.sh cmd_project.sh cmd_heartbeat.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
STATE_DIR="$TMP"; TASKS_DIR="$STATE_DIR/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"
JSON_MODE=0
mkdir -p "$TASKS_DIR"; set +e
tasks_db_init; _tasks_db_migrate
cmd_send() { return 0; }; audit_log() { return 0; }
_task_store_audit_log() { return 0; }

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
has_t() { if [[ "$2" == *"$3"* ]]; then ok_t "$1"; else bad_t "$1" "[$2] lacks [$3]"; fi; }
not_t() { if [[ "$2" != *"$3"* ]]; then ok_t "$1"; else bad_t "$1" "[$2] has [$3]"; fi; }

mk() {  # mk <title> [recurring-cron] -> ident
  local kind="'standard'" sched="NULL"
  [[ -n "${2:-}" ]] && { kind="'recurring'"; sched=$(sqlq "$2"); }
  db "INSERT INTO tasks (title, body, priority, assignee, created_by, kind, schedule, schedule_tz, status)
      VALUES ($(sqlq "$1"), 'b', 'medium', 'main', 'main', ${kind}, ${sched}, 'Asia/Bangkok', 'todo');"
  db "SELECT ident FROM tasks WHERE title=$(sqlq "$1");"
}
show() { (cmd_task_show "$1") 2>&1; }

# ── A. a template whose latest skip is newer than its latest fire ────────────
t=$(mk "daily digest" "0 10 * * *")
db "UPDATE tasks SET last_fired_at='2026-12-10 03:00:00', last_skipped_at='2026-12-13 03:00:00',
    last_skip_reason='pace hard on acct at 100% of its week (hard floor 95%) — urgent only | pace: hold' WHERE ident='$t';"
S=$(show "$t")
has_t "A1: last_fired printed on a template"           "$S" "      last_fired = 2026-12-10 03:00:00 UTC"
has_t "A2: newer skip printed with its first clause"   "$S" "    last_skipped = 2026-12-13 03:00:00 UTC — pace hard on acct at 100% of its week (hard floor 95%) — urgent only"
not_t "A3: the clause after ' | ' is cut, as ls does"  "$S" "pace: hold"
LS=$( (cmd_task_ls --recurring --all) 2>&1 )
has_t "A4: ls --recurring shows the same clause"       "$LS" "pace hard on acct at 100% of its week (hard floor 95%) — urgent only"

# ── B. a skip OLDER than the last fire is not printed ────────────────────────
db "UPDATE tasks SET last_fired_at='2026-12-14 03:00:00' WHERE ident='$t';"
S=$(show "$t")
has_t "B1: last_fired moves to the newer fire"         "$S" "last_fired = 2026-12-14 03:00:00 UTC"
not_t "B2: an older skip is not printed"               "$S" "last_skipped ="

# ── C. a template that never fired, skipped without a reason ─────────────────
t2=$(mk "weekly sweep" "0 9 * * 1")
db "UPDATE tasks SET last_skipped_at='2026-12-08 02:00:00' WHERE ident='$t2';"
S=$(show "$t2")
has_t "C1: never-fired reads never"                    "$S" "last_fired = never"
has_t "C2: a reasonless skip says so"                  "$S" "last_skipped = 2026-12-08 02:00:00 UTC — no reason recorded"

# ── D. a parked row, timed and untimed ───────────────────────────────────────
p=$(mk "waiting on vendor")
(cmd_task_park "$p" --reason="vendor replies Monday" --wake="2026-12-21 09:00") >/dev/null 2>&1
W=$(db "SELECT wake_at FROM tasks WHERE ident='$p';")
S=$(show "$p")
has_t "D1: parked row prints wake time and reason"     "$S" "          parked = until ${W} UTC — vendor replies Monday"
after_gate=$(printf '%s\n' "$S" | awk 'p {print; exit} /^ *gate = / {p=1}')
has_t "D1b: ... on the line right under gate"          "$after_gate" "parked = until ${W} UTC"
NB=$( (cmd_task_show "$p" --no-body) 2>&1 )
has_t "D1c: --no-body prints it too"                   "$NB" "parked = until ${W} UTC — vendor replies Monday"
eq1=$(printf '%s\n' "$S" | grep -c 'parked = ')
[[ "$eq1" == 1 ]] && ok_t "D1d: printed exactly once" || bad_t "D1d: printed exactly once" "count=$eq1"
p2=$(mk "parked forever")
db "UPDATE tasks SET status='blocked', parked_at=datetime('now'), park_reason='paused itself' WHERE ident='$p2';"
has_t "D2: an untimed park says it has no wake time"   "$(show "$p2")" "parked = until unparked (no wake time) — paused itself"
(cmd_task_unpark "$p") >/dev/null 2>&1
not_t "D3: an unparked row prints no parked line"      "$(show "$p")" "parked ="

# ── E. negative controls ─────────────────────────────────────────────────────
s=$(mk "standard row")
S=$(show "$s")
for k in "last_fired =" "last_skipped =" "parked ="; do not_t "E1: standard row has no '$k'" "$S" "$k"; done
J=$( (JSON_MODE=1; cmd_task_show "$t") 2>&1 )
has_t "E2: --json still carries last_skip_reason raw"  "$J" '"last_skip_reason":"pace hard on acct at 100% of its week (hard floor 95%) — urgent only | pace: hold"'
not_t "E3: --json gains no 'parked' text key"          "$J" '"parked":'

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
