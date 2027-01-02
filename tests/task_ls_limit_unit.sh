#!/usr/bin/env bash
# DIVE-12347 — `task ls --limit=N [--not-assignee=a,b]`: the newest N rows, cut in
# SQL, and no body/result read from the store when the caller dropped them.
#
# THE DEFECT. A 9,046-row board took over 40 s for `task ls --all --no-body
# --json`, so a partner's Tasks screen (which shows the newest 200) never opened.
#
#   A  --limit=N: exactly the N newest ids, newest first, open and closed alike
#   B  without --all it is the newest N OPEN rows
#   C  --not-assignee leaves seats out before the cut; an unassigned row stays
#   D  a limited row is the same object the full list carries
#   E  --no-body selects neither text column, --brief only `result`; full has both
#   F  bad values are refused (E_VALIDATION); the human board takes --limit too
#   G  `task loop ls --json` carries created_at
# Run: bash tests/task_ls_limit_unit.sh   (no root, no network)
set -uo pipefail
trap 'rc=$?; [[ -z "${TMP:-}" ]] || rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.."
SRC=src
TMP="$(mktemp -d /tmp/task-ls-limit.XXXXXX)"

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh cmd_task.sh cmd_org.sh cmd_project.sh; do
  source "$SRC/$f"
done

STATE_DIR="$TMP"
TASKS_DIR="$STATE_DIR/tasks"
TASKS_DB="$TASKS_DIR/tasks.db"
JSON_MODE=1
mkdir -p "$TASKS_DIR"
echo '{"agents":{"alice":{"heartbeat":{"enabled":true}}}}' > "$STATE_DIR/agents.json"
set +e

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

tasks_db_init
# 600 rows: ids 1..600, every 3rd open; sysadmin holds the newest 50; row 540 has no assignee.
db "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<600)
    INSERT INTO tasks (id, ident, title, status, priority, assignee, created_by, kind, body, result)
    SELECT i, 'BIG-'||i, 'row '||i, CASE WHEN i%3=0 THEN 'todo' ELSE 'done' END,
           CASE WHEN i%2=0 THEN 'low' ELSE 'urgent' END,
           CASE WHEN i>550 THEN 'sysadmin' WHEN i=540 THEN NULL ELSE 'alice' END,
           'alice', 'standard', 'body '||i, 'result '||i FROM n;"
ids() { jq -r '[.data.tasks[].id] | join(" ")'; }
is()  { [[ "$2" == "$3" ]] && ok_t "$1" || bad_t "$1" "got=[${2:0:200}] want=[${3:0:200}]"; }

is "A: the 200 newest, newest first" "$(cmd_task_ls --all --no-body --limit=200 | ids)" "$(seq -s' ' 600 -1 401)"
is "A: a limit past the board returns every row" "$(cmd_task_ls --all --no-body --limit=5000 | jq '.data.tasks|length')" "600"
is "B: open rows only without --all" "$(cmd_task_ls --no-body --limit=3 | ids)" "600 597 594"
is "C: one seat left out, still 200 rows" "$(cmd_task_ls --all --no-body --limit=200 --not-assignee=sysadmin | ids)" "$(seq -s' ' 550 -1 351)"
is "C: two seats left out, the unassigned row stays" "$(cmd_task_ls --all --no-body --not-assignee=sysadmin,alice | ids)" "540"

one='.data.tasks[] | select(.id==599)'
is "D: the same row as the full list" "$(cmd_task_ls --all --no-body --limit=5 | jq -cS "$one")" "$(cmd_task_ls --all --no-body | jq -cS "$one")"

# --- E: what the store was asked for, not only what came out ---
eval "_real_$(declare -f dbfmt)"
dbfmt() { printf '%s\n' "$2" >>"$TMP/sql"; _real_dbfmt "$@"; }
asked() { : >"$TMP/sql"; cmd_task_ls --all --limit=1 "$@" >"$TMP/out"; grep -oE 'done_at, (body, )?(result, )?delivery_ref' "$TMP/sql"; }
is "E: --no-body selects neither" "$(asked --no-body)" "done_at, delivery_ref"
is "E: --brief selects result only" "$(asked --brief)" "done_at, result, delivery_ref"
is "E: --brief still returns the result" "$(jq -r '.data.tasks[0].result' "$TMP/out")" "result 600"
is "E: the full read has both" "$(asked)" "done_at, body, result, delivery_ref"
is "E: and returns the body" "$(jq -r '.data.tasks[0].body' "$TMP/out")" "body 600"

for bad in --limit=0 --limit=-1 --limit= "--limit=1;x" --not-assignee= "--not-assignee=a'b" --not-assignee=a,,b; do
  ( cmd_task_ls --all "$bad" ) >"$TMP/out" 2>&1; rc=$?
  is "F: $bad is refused" "$rc" "$E_VALIDATION"
done
is "F: the human board is cut too" "$(JSON_MODE=0; cmd_task_ls --all --limit=4 2>/dev/null | grep -c 'BIG-')" "4"

db "INSERT INTO tasks (ident, title, status, priority, assignee, created_by, kind, body, created_at)
    VALUES ('RUN-1','a run','todo','medium','alice','alice','standard','x ${_LOOP_MARK}:run]] y','2026-10-04 15:12:40');"
is "G: a built loop says when it was created" "$(cmd_task_loop_ls | jq -r '.data.loops[0].created_at')" "2026-10-04 15:12:40"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
