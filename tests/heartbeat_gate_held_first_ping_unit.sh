#!/usr/bin/env bash
# TIER: nightly — 25.5s measured on agent-dev 2026-12-14, almost all of it real waiting on a
#   5s hold the filing child must outlive or die inside (same cost shape as gate_undo_window_unit.sh,
#   nightly for that reason, DIVE-4250); the changed-harnesses job still runs it on its own PR.
# DIVE-10642: a tier-2 gate's phone ping is HELD for the lead review and sent by a
# detached child of the filing process. A seat restart inside the hold kills that
# child, and with re-nags off (FIVEDIVE_GATE_RENAG=0) nothing ever sent the ping.
# This harness grades the heartbeat's first-ping pass: the child is really killed
# (its whole session, as a cgroup stop would), the tick after the hold sends
# exactly one ping, logged, whatever FIVEDIVE_GATE_RENAG says; and the negative
# controls: withdrawn / answered inside the hold page nobody, a gate the living
# child already pinged is not pinged twice, the pass never outruns the hold, and
# with re-nags off a gate pinged once gets no reminder.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; [[ -n "${KILL_SID:-}" ]] && pkill -KILL -s "$KILL_SID" 2>/dev/null; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
ROOT=$PWD
SRC=src
TMP=$(mktemp -d /tmp/gate-first-ping.XXXXXX)
export ROOT TMP

FILES="header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh lib/tasks_db.sh lib/actor.sh cmd_task.sh cmd_org.sh cmd_agent.sh cmd_heartbeat.sh"
export FILES
# shellcheck disable=SC1090
for f in $FILES; do source "$SRC/$f"; done
set +e
export STATE_DIR="$TMP" TASKS_DIR="$TMP/tasks" TASKS_DB="$TMP/tasks/tasks.db"
mkdir -p "$TASKS_DIR"
tasks_db_init; _tasks_db_migrate
db "INSERT INTO agents_org (name,reports_to,role) VALUES ('main',NULL,'coordinator'),('dev','main',NULL);"

export FIVEDIVE_NO_HUMAN_SEND=1
export FIVEDIVE_GATE_NOTIFY_LOG="$TMP/gate-notify.log"; : >"$FIVEDIVE_GATE_NOTIFY_LOG"
export FIVEDIVE_GATE_RENAG_LOCK="$TMP/renag.lock"
export _5DIVE_GATE_UNDO_WINDOW_SECS=5        # the hold (600s shipped)
export FIVEDIVE_GATE_FIRST_PING_MARGIN_SECS=1 # the margin past it (60s shipped)
# The heartbeat reads these at source time; re-read them under the harness values.
_HB_GATE_FIRST_PING_MARGIN_SECS=1
export MARK="$TMP/delivered"; : >"$MARK"
export FAIL_FILE="$TMP/fail"; : >"$FAIL_FILE"

# The deliverer every path ends in, stubbed in BOTH processes (the filer's child
# and the heartbeat): it records the ping in a FILE (the child is another process),
# stamps the receipt the real one stamps, and writes the delivery row the real one
# writes, with the path the env names.
STUBS='
_task_need_notify_deliver_now() {
  if [[ -s "$FAIL_FILE" ]]; then
    _task_gate_delivery_log error "$1" "" "" "stub: no bot could deliver"
    TASK_SEND_DELIVERED=0; return 1
  fi
  printf "%s\n" "$1" >>"$MARK"
  TASK_SEND_DELIVERED=1
  db "UPDATE tasks SET gate_pinged_at=datetime(\"now\") WHERE ident=$(sqlq "$1");"
  _task_gate_delivery_log ok "$1" "chat-1" "77" "confirmed Bot API send (stub)"
  return 0
}
audit_log() { :; }
'
eval "$STUBS"
export STUBS
HBLOG="$TMP/hb.log"; : >"$HBLOG"
_hb_log() { printf '%s\n' "$*" >>"$HBLOG"; }
# The heartbeat's transport, stubbed at the LAST hop (the Bot API post), as in
# dive6760_first_contact_gate_unit.sh: everything above it — notifier choice,
# first-ask rendering, nonce, receipt stamp, delivery row — is the real code.
# Each post records whether the first-ping pass sent it (1) or the re-nag (0).
mkdir -p "$TMP/ch/dev" "$TMP/ch/main"
printf '{"allowFrom":["1234567890"]}' >"$TMP/ch/dev/access.json"
printf '{"allowFrom":["1234567890"]}' >"$TMP/ch/main/access.json"
_task_agent_channel() {
  TASK_CH_TOKEN="" TASK_CH_ACCESS="" TASK_CH_TYPE="" TASK_CH_AGENT=""
  [[ -n "$1" && -d "$TMP/ch/$1" ]] || return 1
  TASK_CH_TOKEN="tok-$1" TASK_CH_ACCESS="$TMP/ch/$1/access.json" TASK_CH_TYPE=claude TASK_CH_AGENT="$1"
}
_task_agent_paired() { [[ -d "$TMP/ch/$1" ]]; }
_human_registry_active() { return 1; }
local_only_on() { return 1; }   # src/lib/local_only.sh is not in this harness's source list
_task_human_send_allowed() { return 0; }
POSTS="$TMP/posts"; : >"$POSTS"; LAST_TEXT="$TMP/text"
_task_post_owner_target() { # token chat thread text access markup ids
  # The real one writes the delivery row for the post; so does this.
  if [[ -s "$FAIL_FILE" ]]; then
    TASK_SEND_DELIVERED=0; _task_gate_delivery_log error "$7" "$2" "" "unconfirmed Bot API send (stub)"; return 1
  fi
  local i; for i in ${7//,/ }; do printf '%s|%s\n' "${TASK_GATE_HELD_SWEEP:-0}" "$i" >>"$POSTS"; done
  _task_gate_delivery_log ok "$7" "$2" 901 "confirmed Bot API send (stub)"
  printf '%s' "$4" >"$LAST_TEXT"
  TASK_SEND_DELIVERED=1 TASK_SEND_MESSAGE_IDS=901
}

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
id_of() { db "SELECT id FROM tasks WHERE ident=$(sqlq "$1");"; }
child_pings() { grep -cx "$1" "$MARK"; }
first_pings() { grep -cx "1|$(id_of "$1")" "$POSTS"; }
reminders()   { grep -cx "0|$(id_of "$1")" "$POSTS"; }
pings() { echo $(( $(child_pings "$1") + $(first_pings "$1") + $(reminders "$1") )); }

mkgate() { # ident [asked modifier] [tier] [urgent]
  db "INSERT INTO tasks (ident,title,status,priority,assignee,created_by,gate_filed_by)
      VALUES ($(sqlq "$1"),'first ping fixture','blocked','high','dev','dev','dev');"
  db "UPDATE tasks SET need_asked_at=datetime('now','${2:-+0 seconds}'), need_type='manual',
        ask='please do the thing', tier=${3:-2}, gate_urgent=${4:-0}
      WHERE ident=$(sqlq "$1");"
}

# File the gate's ping the way `task need` does, in a NEW SESSION, so the whole
# filing process tree (the detached hold child included) can be killed at once
# the way a seat restart stops its cgroup. Prints the session id.
file_in_session() { # ident
  setsid bash -c '
    cd "$ROOT"; for f in $FILES; do source "src/$f"; done; set +e
    eval "$STUBS"
    TASK_GATE_FILER=dev task_need_notify "$1" manual "please do the thing" "" "" "" "" "" "" >/dev/null 2>&1
    sleep 30   # the filing seat lives on until it is restarted
  ' _ "$1" </dev/null >/dev/null 2>&1 &
  local pid=$!
  local i; for i in $(seq 1 50); do
    grep -q "tasks=$1 chat=hold:lead-review" "$FIVEDIVE_GATE_NOTIFY_LOG" 2>/dev/null && break
    sleep 0.2
  done
  ps -o sid= -p "$pid" 2>/dev/null | tr -d ' '
}
wait_age() { # ident seconds
  local i; for i in $(seq 1 60); do
    (( $(db "SELECT CAST((julianday('now')-julianday(need_asked_at))*86400 AS INT) FROM tasks WHERE ident=$(sqlq "$1");") >= $2 )) && return 0
    sleep 0.5
  done
}
tick() { _hb_gate_renag_sweep; }

# ── A. THE CHILD DIES INSIDE THE HOLD; re-nags OFF; the tick sends it ONCE ─────
mkgate DIVE-9601
KILL_SID=$(file_in_session DIVE-9601)
grep -q 'tasks=DIVE-9601 chat=hold:lead-review' "$FIVEDIVE_GATE_NOTIFY_LOG" \
  && ok_t "A0 the filing path HELD the ping (hold:lead-review row), so the child exists" \
  || bad_t "A0 no hold row" "$(cat "$FIVEDIVE_GATE_NOTIFY_LOG")"
[[ "$KILL_SID" =~ ^[0-9]+$ ]] && pkill -KILL -s "$KILL_SID"; KILL_SID=""
# Inside the hold the pass must not outrun it.
FIVEDIVE_GATE_RENAG=0 tick
[[ "$(pings DIVE-9601)" == 0 ]] \
  && ok_t "A1 a tick INSIDE the hold sends nothing (the pass never outruns the lead review)" \
  || bad_t "A1 pinged inside the hold" "$(cat "$MARK")"
wait_age DIVE-9601 7; sleep 1
[[ "$(pings DIVE-9601)" == 0 ]] \
  && ok_t "A2 the killed child never sent (the defect: the ping is lost)" \
  || bad_t "A2 the child was not killed" "$(cat "$MARK")"
FIVEDIVE_GATE_RENAG=0 tick
[[ "$(pings DIVE-9601)" == 1 && "$(first_pings DIVE-9601)" == 1 ]] \
  && ok_t "A3 with FIVEDIVE_GATE_RENAG=0 the tick after the hold sends the FIRST ping" \
  || bad_t "A3 pings=$(pings DIVE-9601), want 1" "$(cat "$HBLOG")"
[[ "$(cat "$LAST_TEXT")" != *[Rr]eminder* && "$(cat "$LAST_TEXT")" == *DIVE-9601* ]] \
  && ok_t "A3b it reads as the ask, not as a reminder (the DIVE-6760 first-ask rendering)" \
  || bad_t "A3b text: $(cat "$LAST_TEXT")"
grep -q 'result=ok tasks=DIVE-9601 .*path=held-sweep' "$FIVEDIVE_GATE_NOTIFY_LOG" \
  && ok_t "A4 the send is LOGGED as a delivery row on its own path (path=held-sweep)" \
  || bad_t "A4 no held-sweep delivery row" "$(grep DIVE-9601 "$FIVEDIVE_GATE_NOTIFY_LOG")"
grep -q '\[gate-first-ping\] DIVE-9601' "$HBLOG" \
  && ok_t "A5 the heartbeat log names the gate it sent" || bad_t "A5 no heartbeat log line" "$(cat "$HBLOG")"
[[ -n "$(db "SELECT human_nonce_hash FROM tasks WHERE ident='DIVE-9601';")" ]] \
  && ok_t "A6 the new alert's buttons are armed (a fresh nonce hash is stored)" \
  || bad_t "A6 no nonce hash after the send"
FIVEDIVE_GATE_RENAG=0 tick; FIVEDIVE_GATE_RENAG=0 tick
[[ "$(pings DIVE-9601)" == 1 ]] \
  && ok_t "A7 more ticks send nothing more (gate_pinged_at dedupes)" \
  || bad_t "A7 pings=$(pings DIVE-9601) after extra ticks"

# ── B. WITHDRAWN / ANSWERED INSIDE THE HOLD: nobody is paged ──────────────────
mkgate DIVE-9602; mkgate DIVE-9603
KILL_SID=$(file_in_session DIVE-9602); pkill -KILL -s "$KILL_SID"
KILL_SID=$(file_in_session DIVE-9603); pkill -KILL -s "$KILL_SID"; KILL_SID=""
db "UPDATE tasks SET need_type=NULL, need_asked_at=NULL, ask=NULL, status='todo' WHERE ident='DIVE-9602';"   # withdraw
db "UPDATE tasks SET need_answer='done', need_answered_at=datetime('now'), status='todo' WHERE ident='DIVE-9603';"
wait_age DIVE-9603 8
tick; FIVEDIVE_GATE_RENAG=0 tick
[[ "$(pings DIVE-9602)" == 0 ]] && ok_t "B1 a gate withdrawn inside the hold pages nobody" \
  || bad_t "B1 withdrawn gate was pinged"
[[ "$(pings DIVE-9603)" == 0 ]] && ok_t "B2 a gate answered inside the hold pages nobody" \
  || bad_t "B2 answered gate was pinged"

# ── C. THE CHILD LIVES: it pings, and the tick does not ping again ────────────
mkgate DIVE-9604
KILL_SID=$(file_in_session DIVE-9604)
wait_age DIVE-9604 7; sleep 1
[[ "$(pings DIVE-9604)" == 1 ]] && ok_t "C1 the living child sent the ping at the hold's end (fast path kept)" \
  || bad_t "C1 child pings=$(pings DIVE-9604)"
tick; FIVEDIVE_GATE_RENAG=0 tick
[[ "$(pings DIVE-9604)" == 1 ]] && ok_t "C2 a gate the fast path already pinged is not pinged twice" \
  || bad_t "C2 pings=$(pings DIVE-9604)"
pkill -KILL -s "$KILL_SID"; KILL_SID=""

# ── D. RE-NAGS OFF: a gate pinged once gets no reminder (and ON, it does) ─────
mkgate DIVE-9605 '-3 hours'
db "UPDATE tasks SET gate_pinged_at=datetime('now','-150 minutes') WHERE ident='DIVE-9605';"
FIVEDIVE_GATE_RENAG=0 tick
[[ "$(pings DIVE-9605)" == 0 ]] \
  && ok_t "D1 FIVEDIVE_GATE_RENAG=0: a gate already pinged once gets no reminder" \
  || bad_t "D1 reminded with re-nags off" "posts=$(cat "$POSTS")"
tick
[[ "$(reminders DIVE-9605)" == 1 && "$(first_pings DIVE-9605)" == 0 ]] \
  && ok_t "D2 positive control: with re-nags on the same gate IS reminded, by the re-nag not the first-ping pass" \
  || bad_t "D2 posts=$(cat "$POSTS")"

# ── E. SCOPE: only a held gate the child could have lost ──────────────────────
# DIVE-11117: a tier-1 gate ROUTED to a lead is the lead's (agent rail), never a
# phone ping. An UNROUTED tier-1 gate sits on a person and its file-time ping is
# held and can be lost like a tier-2 one, so it is this pass's (DIVE-9607).
mkgate DIVE-9606 '-2 hours' 1        # tier 1, routed to a lead
db "UPDATE tasks SET routed_reviewer='main' WHERE ident='DIVE-9606';"
mkgate DIVE-9608 '-25 hours'         # older than the lookback: doctor's, not a page
mkgate DIVE-9607 '-2 hours' 1        # tier 1, unrouted: a person's gate
FIVEDIVE_GATE_RENAG=0 tick
for g in 9606 9608; do
  [[ "$(pings DIVE-$g)" == 0 ]] && ok_t "E DIVE-$g (routed tier 1 / past the lookback) is not the first-ping pass's" \
    || bad_t "E DIVE-$g was pinged by the first-ping pass"
done
[[ "$(first_pings DIVE-9607)" == 1 ]] && ok_t "E DIVE-9607 an unrouted tier-1 gate's lost ping is sent once by the first-ping pass (DIVE-11117)" \
  || bad_t "E DIVE-9607 unrouted tier 1 not first-pinged" "posts=$(cat "$POSTS")"
# Two never-asked gates past the hold go in ONE message (the DIVE-6760 batch).
mkgate DIVE-9611 '-2 minutes'; mkgate DIVE-9612 '-2 minutes'
n0=$(grep -c . "$POSTS")
FIVEDIVE_GATE_RENAG=0 tick
[[ "$(first_pings DIVE-9611)" == 1 && "$(first_pings DIVE-9612)" == 1 && "$(cat "$LAST_TEXT")" == *DIVE-9611*DIVE-9612* ]] \
  && ok_t "E2 two lost first pings go out together, in one first-ask message" \
  || bad_t "E2 posts: $(tail -n +$((n0+1)) "$POSTS")" "text: $(cat "$LAST_TEXT")"

# ── F. NO BOT REACHES ANYONE: one attempt per ask, not one per tick ───────────
mkgate DIVE-9610 '-1 minutes'
printf 1 >"$FAIL_FILE"
FIVEDIVE_GATE_RENAG=0 tick; FIVEDIVE_GATE_RENAG=0 tick
n=$(grep -c 'result=error tasks=DIVE-9610 ' "$FIVEDIVE_GATE_NOTIFY_LOG")
[[ "$n" == 1 ]] && ok_t "F1 an undeliverable first ping is tried once and logged as an error, not every tick" \
  || bad_t "F1 error rows=$n, want 1"
[[ -n "$(db "SELECT gate_renag_failed_at FROM tasks WHERE ident='DIVE-9610';")" ]] \
  && ok_t "F2 the miss is stamped (gate_renag_failed_at) for doctor and the re-nag backoff" \
  || bad_t "F2 no failure stamp"
: >"$FAIL_FILE"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
