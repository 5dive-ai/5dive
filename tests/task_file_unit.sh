#!/usr/bin/env bash
# DIVE-11021 — `task file <id> [<path>|--clear]`: a step's latest output file.
#
# The app's Tasks tab promised a video team "the latest file" for each step, and a
# row had nowhere to keep one (result is text, delivery_ref is a pull request).
# This verb records ONE absolute path + time per row; a new attach replaces the
# last; `task ls --json` and `task show --json` always carry both keys.
#
# Run: bash tests/task_file_unit.sh   (no root, no network)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src
TMP="$(mktemp -d /tmp/task-file.XXXXXX)"
# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh cmd_task.sh cmd_org.sh cmd_agent.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
STATE_DIR="$TMP"; TASKS_DIR="$STATE_DIR/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"
JSON_MODE=0
mkdir -p "$TASKS_DIR"; set +e
tasks_db_init; _tasks_db_migrate
cmd_send() { return 0; }; audit_log() { return 0; }
AUDIT_ROWS="$TMP/audit_rows"; : >"$AUDIT_ROWS"
_task_store_audit_log() { printf '%s\n' "$*" >>"$AUDIT_ROWS"; return 0; }

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
eq_t()  { if [[ "$2" == "$3" ]]; then ok_t "$1"; else bad_t "$1" "want [$3] got [$2]"; fi; }
has_t() { if [[ "$2" == *"$3"* ]]; then ok_t "$1"; else bad_t "$1" "[$2] lacks [$3]"; fi; }
field() { db "SELECT COALESCE($2,'∅') FROM tasks WHERE ident='$1';"; }
seed()  { db "INSERT INTO tasks (ident,title,priority,assignee,created_by,kind,status)
               VALUES ('$1','Cut the teaser','medium','theo','main','standard','${2:-in_progress}');"; }

mkdir -p "$TMP/cuts"; printf 'v2' >"$TMP/cuts/teaser-v2.mp4"; printf 'v3' >"$TMP/cuts/teaser-v3.mp4"
# The app opens files under /home only (the API's file download); TMP is under
# /tmp, so the accept arms stand $TMP in for /home through the verb's seam. R5
# drops the seam and proves the real default refuses the same /tmp file.
_TASK_FILE_ROOT="$TMP"
seed T-1

OUT=$( (cmd_task_file T-1) 2>&1 ); RC=$?
eq_t "A1: no path on a bare row reads 'no file' (rc 0)" "$RC" "0"
has_t "A1b: ... and says how to attach one" "$OUT" "task file T-1 <path>"

# A relative path is resolved against the caller's cwd and stored absolute: the
# app opens it from another process, where a relative path means nothing.
OUT=$( (cd "$TMP/cuts" && cmd_task_file T-1 teaser-v2.mp4) 2>&1 ); RC=$?
eq_t "A2: attach a relative path (rc 0)" "$RC" "0"
eq_t "A2b: ... stored absolute" "$(field T-1 file_path)" "$(realpath "$TMP/cuts/teaser-v2.mp4")"
[[ "$(field T-1 file_at)" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9:]{8}$ ]] && ok_t "A2c: ... with its time (UTC, the CLI's stamp)" || bad_t "A2c: file_at" "$(field T-1 file_at)"
has_t "A2d: the receipt says not to move it" "$OUT" "do not move or delete it"

# One file per step, the newest: the second attach replaces the first, and the
# audit row keeps the prior path so nothing is lost from the record.
: >"$AUDIT_ROWS"
OUT=$( (cmd_task_file T-1 "$TMP/cuts/teaser-v3.mp4") 2>&1 ); RC=$?
eq_t "A3: a second attach succeeds (rc 0)" "$RC" "0"
eq_t "A3b: ... and replaces the first" "$(field T-1 file_path)" "$(realpath "$TMP/cuts/teaser-v3.mp4")"
has_t "A3c: the receipt names what it replaced" "$OUT" "replaces teaser-v2.mp4"
has_t "A3d: the audit row keeps the prior path" "$(cat "$AUDIT_ROWS")" "prior=$(realpath "$TMP/cuts/teaser-v2.mp4")"

# Refusals: a dead link on the owner's phone is worse than no link.
OUT=$( (cmd_task_file T-1 "$TMP/cuts/nope.mp4") 2>&1 ); RC=$?
[[ $RC -ne 0 ]] && ok_t "R1: a missing file is refused (rc $RC)" || bad_t "R1: missing file accepted" "$OUT"
eq_t "R1b: ... and the stored file is unchanged" "$(field T-1 file_path)" "$(realpath "$TMP/cuts/teaser-v3.mp4")"
OUT=$( (cmd_task_file T-1 "$TMP/cuts") 2>&1 ); RC=$?
[[ $RC -ne 0 ]] && ok_t "R2: a folder is refused (rc $RC)" || bad_t "R2: folder accepted" "$OUT"
has_t "R2b: ... saying to attach the file itself" "$OUT" "not a regular file"
OUT=$( (cmd_task_file T-1 a b) 2>&1 ); RC=$?
[[ $RC -ne 0 ]] && ok_t "R3: two paths are refused (one file per step)" || bad_t "R3: two paths accepted" "$OUT"
OUT=$( (cmd_task_file T-1 "$TMP/cuts/teaser-v2.mp4" --clear) 2>&1 ); RC=$?
[[ $RC -ne 0 ]] && ok_t "R4: a path with --clear is refused" || bad_t "R4: path+clear accepted" "$OUT"

# Outside /home: the app's download answers 403, so the line would show a file
# that never opens. R5 runs with the REAL root (/home) on a file under /tmp.
OUT=$( (unset _TASK_FILE_ROOT; cmd_task_file T-1 "$TMP/cuts/teaser-v2.mp4") 2>&1 ); RC=$?
[[ $RC -ne 0 ]] && ok_t "R5: a file outside /home is refused (rc $RC)" || bad_t "R5: file outside /home accepted" "$OUT"
eq_t "R5b: ... and the stored file is unchanged" "$(field T-1 file_path)" "$(realpath "$TMP/cuts/teaser-v3.mp4")"
has_t "R5c: ... saying where to save it" "$OUT" "under /home only"
# A link inside the root whose target is outside it: the check reads the
# RESOLVED path, so it is refused the same way.
OUTSIDE="$(mktemp -d /tmp/task-file-out.XXXXXX)"; printf 'x' >"$OUTSIDE/cut.mp4"
ln -s "$OUTSIDE/cut.mp4" "$TMP/cuts/linked.mp4"
OUT=$( (cmd_task_file T-1 "$TMP/cuts/linked.mp4") 2>&1 ); RC=$?
[[ $RC -ne 0 ]] && ok_t "R5d: a link inside the root to a file outside it is refused (rc $RC)" || bad_t "R5d: escaping link accepted" "$OUT"
eq_t "R5e: ... and the stored file is unchanged" "$(field T-1 file_path)" "$(realpath "$TMP/cuts/teaser-v3.mp4")"
rm -rf "$OUTSIDE"

# A closed step still takes its final cut (not set-title's refusal).
seed T-2 done
OUT=$( (cmd_task_file T-2 "$TMP/cuts/teaser-v2.mp4") 2>&1 ); RC=$?
eq_t "C1: a done row takes a file (rc 0)" "$RC" "0"

# The JSON the app reads: both keys always, null when unset.
seed T-3 todo
LS=$(JSON_MODE=1 cmd_task_ls --all 2>/dev/null)
eq_t "J1: task ls --json carries file_path" "$(jq -r '.data.tasks[] | select(.ident=="T-1") | .file_path' <<<"$LS")" "$(realpath "$TMP/cuts/teaser-v3.mp4")"
eq_t "J1b: ... and file_at" "$(jq -r '.data.tasks[] | select(.ident=="T-1") | (.file_at|type)' <<<"$LS")" "string"
eq_t "J2: a row with no file has both keys, null" "$(jq -c '.data.tasks[] | select(.ident=="T-3") | [has("file_path"), has("file_at"), .file_path, .file_at]' <<<"$LS")" '[true,true,null,null]'
SH=$(JSON_MODE=1 cmd_task_show T-1 2>/dev/null)
eq_t "J3: task show --json carries file_path" "$(jq -r '.data.task.file_path' <<<"$SH")" "$(realpath "$TMP/cuts/teaser-v3.mp4")"
SH=$(JSON_MODE=1 cmd_task_show T-3 2>/dev/null)
eq_t "J4: task show --json on a bare row: both keys, null" "$(jq -c '.data.task | [has("file_path"), .file_path, .file_at]' <<<"$SH")" '[true,null,null]'
SH=$( (cmd_task_show T-1) 2>&1 )
has_t "S1: task show prints the file line" "$SH" "teaser-v3.mp4 · attached"
SH=$( (cmd_task_show T-3) 2>&1 )
[[ "$SH" != *" file = "* ]] && ok_t "S2: no file line on a bare row" || bad_t "S2: file line on a bare row" "$SH"

OUT=$( (cmd_task_file T-1 --clear) 2>&1 ); RC=$?
eq_t "X1: --clear (rc 0)" "$RC" "0"
eq_t "X1b: ... empties both columns" "$(field T-1 file_path)|$(field T-1 file_at)" "∅|∅"

printf '\n%d pass, %d fail\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
