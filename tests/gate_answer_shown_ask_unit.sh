#!/usr/bin/env bash
# TIER: core — ~4s measured. No root, no network, no tmux.
#
# DIVE-12320 — AN ANSWER LANDS ONLY ON THE ASK IT WAS GIVEN TO. An agent may re-file
# its own open ask while a screen still shows the old one, so a screen sends back the
# `ask_id` it read and `task answer --ask-id=` refuses when the row holds another ask.
#
# Every gate here is filed by the real `task need` and read by the real
# `task inbox|ls|show --json`; nothing writes the store by hand.
#
# Run: bash tests/gate_answer_shown_ask_unit.sh
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.."
SRC=src
TMP="$(mktemp -d /tmp/dive12320.XXXXXX)"
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh cmd_task.sh cmd_org.sh cmd_project.sh \
         cmd_heartbeat.sh; do
  source "$SRC/$f"
done
. "$(dirname "${BASH_SOURCE[0]}")/lib/gate_seam.sh" \
  || printf 'gate seam: UNRESOLVED (tests/lib/gate_seam.sh not reachable); a refusal inside cmd_task_need will abort this harness\n' >&2

STATE_DIR="$TMP"; TASKS_DIR="$STATE_DIR/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"
JSON_MODE=1; mkdir -p "$TASKS_DIR"; set +e
tasks_db_init
export FIVEDIVE_PROD_TASKS_DB="$TASKS_DB"   # so the audit fence ALLOWS (DIVE-2010)

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
is()    { [[ "$2" == "$3" ]] && ok_t "$1" || bad_t "$1" "want [$3] got [$2]"; }

AUDIT="$TMP/audit.calls"; : >"$AUDIT"
audit_log() { printf '%s\n' "$*" >>"$AUDIT"; }
task_need_notify() { return 0; }
_gate_proof_enforced() { return 1; }   # the evidence floor is a different row's subject
_gate_uid_to_agent() { printf ''; }    # the caller is the app: a non-agent uid

new_row() { ( cmd_task_add "$1" --assignee=dev ) 2>/dev/null | jq -r '.data.ident'; }
file_ask() { ( cmd_task_need "$1" --type=approval --ask="$2" --recommend=approve --tier=1 --from=dev ) >/dev/null 2>"$TMP/err" || { echo "filing failed: $(cat "$TMP/err")" >&2; return 1; }; }
inbox_id() { ( cmd_task_inbox ) 2>/dev/null | jq -r --arg i "$1" '.data.inbox[]|select(.ident==$i)|.ask_id // "none"'; }
answer()  { ( cmd_task_answer "$@" ) >"$TMP/out" 2>&1; }
col()     { db "SELECT COALESCE($2,'<NULL>') FROM tasks WHERE ident='$1';"; }

A=$(new_row "post the blog draft"); file_ask "$A" "Post the blog draft?"
seen=$(col "$A" need_asked_at)
is "A1 show names the open ask as the store holds it" "$( ( cmd_task_show "$A" ) 2>/dev/null | jq -r '.data.task.ask_id // "none"')" "$(col "$A" need_asked_at)"
is "A2 ls names the same ask" "$( ( cmd_task_ls ) 2>/dev/null | jq -r --arg i "$A" '[.. | objects | select(.ident? == $i)][0].ask_id // "none"')" "$seen"

I=$(new_row "in the owner's inbox"); ( cmd_task_need "$I" --type=decision --ask="Which one?" --options="the first one|the second one" --recommend="the first one" --tier=2 --needs=human_tap --from=dev ) >/dev/null 2>"$TMP/err"
is "A3 inbox, what the app reads, names it too" "$(inbox_id "$I")" "$(col "$I" need_asked_at)"

# The swap, in the same second: the stamp is the ask's name, so it must still move.
# Filing takes longer than a second here, so the first ask's stamp is put ahead of the clock.
db "UPDATE tasks SET need_asked_at=datetime('now','+20 seconds') WHERE ident='$A';"; seen=$(col "$A" need_asked_at)
file_ask "$A" "Delete the customer database?"
[[ "$(col "$A" need_asked_at)" > "$seen" ]] && ok_t "B1 a re-filed ask has a later name, even within one second" || bad_t "B1 a re-filed ask has a later name" "$seen -> $(col "$A" need_asked_at)"
answer "$A" --value=approved --human --ask-id="$seen"; rc=$?
[[ $rc -ne 0 ]] && ok_t "B2 a yes to the old ask is refused" || bad_t "B2 a yes to the old ask is refused" "rc=0 $(cat "$TMP/out")"
is "B3 and the new ask is still unanswered" "$(col "$A" need_answered_at)" "<NULL>"
grep -q "has changed since you opened it" "$TMP/out" && ok_t "B4 the refusal says why, in plain words" || bad_t "B4 the refusal says why" "$(cat "$TMP/out")"
grep -q "gate.answer-other-ask" "$AUDIT" && ok_t "B5 and it is on the record" || bad_t "B5 and it is on the record" "$(tail -3 "$AUDIT")"

answer "$A" --value=approved --human --ask-id="$(col "$A" need_asked_at)"; rc=$?
is "C1 a yes to the ask on the screen lands" "$rc:$(col "$A" need_answer)" "0:approved"

# A withdrawn ask clears the stamp; the next one must not take the old name.
B=$(new_row "withdrawn and asked again"); file_ask "$B" "First?"; first=$(col "$B" need_asked_at)
( cmd_task_need "$B" --withdraw --from=dev ) >/dev/null 2>&1; file_ask "$B" "Second?"
[[ "$(col "$B" need_asked_at)" > "$first" ]] && ok_t "D1 withdraw and ask again is a new ask" || bad_t "D1 withdraw and ask again is a new ask" "$first -> $(col "$B" need_asked_at)"

# The re-file that lands between the check and the write.
C=$(new_row "swapped under the answer"); file_ask "$C" "Send the invoice?"; seen=$(col "$C" need_asked_at)
( orig=$(declare -f db); eval "real_${orig}"
  db() { [[ "$1" == "UPDATE tasks SET need_answer="* ]] && real_db "UPDATE tasks SET ask='Wire the money?', need_asked_at=datetime(need_asked_at,'+1 second') WHERE ident='$C';"; real_db "$@"; }
  cmd_task_answer "$C" --value=approved --human --ask-id="$seen" ) >"$TMP/out" 2>&1; rc=$?
[[ $rc -ne 0 ]] && ok_t "E1 a swap during the answer is refused too" || bad_t "E1 a swap during the answer is refused too" "rc=0 $(cat "$TMP/out")"
is "E2 and nothing was recorded" "$(col "$C" need_answer)" "<NULL>"

D=$(new_row "a caller that names no ask"); file_ask "$D" "Go on?"
answer "$D" --value=approved --human; rc=$?
is "F1 an answer with no ask id works as before" "$rc:$(col "$D" need_answer)" "0:approved"

printf '\n%d pass, %d fail\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
