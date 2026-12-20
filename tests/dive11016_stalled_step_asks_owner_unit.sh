#!/usr/bin/env bash
# TIER: core
# DIVE-11016 — A STALLED STEP REACHES ITS OWNER, AS A DECISION.
#
# A customer's video team (12-19): a step not picked up, or picked up and left,
# went nowhere and nobody told the owner. The heartbeat's ladder already retries
# (a reap requeues once; a todo is re-nudged every tick) and then calls
# `task escalate`. That ran as root, whose own chat is none, so
# `_task_owner_channel` came back empty and the human notice was never sent.
#
# Graded here:
#   A. escalate --ask on a channel-less member's row is sent through the nearest
#      chat up its org chart (the team lead's), once, and the text is the
#      decision: the title, then the ask; no ident, no priority band.
#   B. a member with its own chat gets it there.
#   C. no chat anywhere: nothing sent, human_notified false, still rc 0.
#   D. NEGATIVE CONTROL — the same row escalated WITHOUT --ask from an actor that
#      has no chat sends nothing: the old path, which is the bug.
#   E. the two decision texts the heartbeat sends: who, what happened, the
#      choices, no ident.
#   F. both heartbeat escalation sites pass --ask (no bare escalate left).
#
# Run: bash tests/dive11016_stalled_step_asks_owner_unit.sh   (no root, no network)
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src
TMP="$(mktemp -d /tmp/dive11016-stall-ask.XXXXXX)"

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh lib/verify_policy.sh cmd_task.sh cmd_org.sh cmd_agent.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done

STATE_DIR="$TMP"; TASKS_DIR="$STATE_DIR/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"
JSON_MODE=0
mkdir -p "$TASKS_DIR"
set +e
tasks_db_init
_tasks_db_migrate

# --- stubs: nothing leaves the box -------------------------------------------
SENT="$TMP/sent"; : >"$SENT"
AGENT_SENDS="$TMP/agent_sends"; : >"$AGENT_SENDS"
cmd_send()                 { printf '%s\n' "$*" >>"$AGENT_SENDS"; return 0; }
audit_log()                { return 0; }
_task_store_audit_log()    { return 0; }
_task_resolve_coordinator() { printf ''; }
actor_routing_agent()      { printf '%s' "${FAKE_ACTOR:-}"; [[ -n "${FAKE_ACTOR:-}" ]]; }
# Which agents hold a chat: a space-separated list, the rest hold none.
CHANNELS=""
_task_agent_channel() {
  TASK_CH_AGENT=""
  [[ -n "${1:-}" && " $CHANNELS " == *" $1 "* ]] || return 1
  TASK_CH_AGENT="$1"; TASK_CH_TOKEN="tok-$1"; TASK_CH_ACCESS="/dev/null"; return 0
}
_task_send_owner() {
  printf 'VIA=%s\n%s\n--END--\n' "$TASK_CH_AGENT" "$1" >>"$SENT"
  TASK_SEND_DELIVERED=1; return 0
}

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
eq_t()  { if [[ "$2" == "$3" ]]; then ok_t "$1"; else bad_t "$1" "want [$3] got [$2]"; fi; }
has_t() { if [[ "$2" == *"$3"* ]]; then ok_t "$1"; else bad_t "$1" "[$2] does not contain [$3]"; fi; }
not_t() { if [[ "$2" != *"$3"* ]]; then ok_t "$1"; else bad_t "$1" "[$2] contains [$3]"; fi; }

# The team: theo leads, cutter and grader report to theo. Only theo holds the bot.
db "INSERT INTO agents_org(name, reports_to) VALUES ('theo', NULL), ('cutter', 'theo'), ('grader', 'theo');" >/dev/null 2>&1 \
  || db "INSERT INTO agents_org(name, reports_to) VALUES ('theo', NULL); INSERT INTO agents_org(name, reports_to) VALUES ('cutter', 'theo'); INSERT INTO agents_org(name, reports_to) VALUES ('grader', 'theo');"
newrow() { # <title> <assignee> -> id
  db "INSERT INTO tasks(title, status, assignee, created_by, priority, kind) VALUES ($(sqlq "$1"), 'in_progress', $(sqlq "$2"), 'theo', 'high', 'standard'); SELECT last_insert_rowid();"
}
ASK='cutter started this step twice and stopped both times without finishing. What should happen: try it again, give it to someone else, or drop it? Answer here, or open Tasks in the app.'

echo "== A. a channel-less member's row reaches the owner through the lead =="
CHANNELS="theo"; FAKE_ACTOR=""; : >"$SENT"
ID=$(newrow "Cut the opening, 25 s" cutter)
JSON_MODE=1 OUT=$(cmd_task_escalate "$ID" --from=heartbeat --ask="$ASK" 2>"$TMP/err"); RC=$?
eq_t  "A rc 0" "$RC" "0"
eq_t  "A one notice sent" "$(grep -c -- '--END--' "$SENT")" "1"
has_t "A sent through the lead's chat" "$(cat "$SENT")" "VIA=theo"
eq_t  "A text is the title, then the decision" "$(sed -n '2,4p' "$SENT")" "⏳ Cut the opening, 25 s"$'\n\n'"$ASK"
not_t "A no priority band in the owner's text" "$(cat "$SENT")" "priority"
not_t "A no 'needs attention'" "$(cat "$SENT")" "needs attention"
has_t "A human_notified true" "$OUT" '"human_notified":true'
eq_t  "A priority still raised" "$(db "SELECT priority FROM tasks WHERE id=$ID;")" "urgent"

echo "== B. a member with its own chat gets it there =="
CHANNELS="theo cutter"; : >"$SENT"
ID=$(newrow "Grade the opening" cutter)
cmd_task_escalate "$ID" --from=heartbeat --ask="$ASK" >/dev/null 2>&1
has_t "B sent through the member's own chat" "$(cat "$SENT")" "VIA=cutter"
eq_t  "B once" "$(grep -c -- '--END--' "$SENT")" "1"

echo "== C. no chat anywhere =="
CHANNELS=""; : >"$SENT"
ID=$(newrow "Colour pass" cutter)
JSON_MODE=1 OUT=$(cmd_task_escalate "$ID" --from=heartbeat --ask="$ASK" 2>"$TMP/err"); RC=$?
eq_t  "C rc 0" "$RC" "0"
eq_t  "C nothing sent" "$(grep -c -- '--END--' "$SENT")" "0"
has_t "C human_notified false" "$OUT" '"human_notified":false'

echo "== D. negative control: no --ask, actor with no chat (the old path) =="
CHANNELS="theo"; FAKE_ACTOR=""; : >"$SENT"
ID=$(newrow "Subtitles" cutter)
JSON_MODE=1 OUT=$(cmd_task_escalate "$ID" --from=heartbeat 2>"$TMP/err")
eq_t  "D nothing reaches the owner without --ask" "$(grep -c -- '--END--' "$SENT")" "0"
has_t "D human_notified false" "$OUT" '"human_notified":false'
# and the old path is untouched when the actor HAS a chat
FAKE_ACTOR="theo"; : >"$SENT"
ID=$(newrow "Music" cutter)
cmd_task_escalate "$ID" --from=theo >/dev/null 2>&1
has_t "D an agent with a chat still sends the old notice" "$(cat "$SENT")" "needs attention"
FAKE_ACTOR=""

echo "== E. the decision texts the heartbeat sends =="
# shellcheck source=/dev/null
eval "$(awk '/^_hb_stall_ask\(\) \{/,/^}/' "$SRC/cmd_heartbeat.sh")"
declare -F _hb_stall_ask >/dev/null && ok_t "E _hb_stall_ask defined" || bad_t "E _hb_stall_ask defined" "not found in cmd_heartbeat.sh"
U=$(_hb_stall_ask unstarted cutter 16); S=$(_hb_stall_ask stopped cutter)
eq_t  "E stopped text" "$S" "$ASK"
eq_t  "E unstarted text" "$U" "cutter has not started this step after 16 reminders. What should happen: give it to someone else, change it, or drop it? Answer here, or open Tasks in the app."
not_t "E no ident in either" "$U$S" "DIVE-"
w=$(wc -w <<<"$U$S"); (( w < 70 )) && ok_t "E both short ($w words)" || bad_t "E both short" "$w words"

echo "== F. both heartbeat escalation sites pass --ask =="
HB=$(cat "$SRC/cmd_heartbeat.sh")
eq_t "F no bare heartbeat escalate left" "$(grep -cE 'cmd_task_escalate "\$t?id" --from=heartbeat \) ' <<<"$HB")" "0"
eq_t "F the reap site asks 'stopped'" "$(grep -c -- '--ask="$(_hb_stall_ask stopped "$name")"' <<<"$HB")" "1"
eq_t "F the nudge site asks 'unstarted'" "$(grep -c -- '--ask="$(_hb_stall_ask unstarted "${asg:-$name}" "$nudge_n")"' <<<"$HB")" "1"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
