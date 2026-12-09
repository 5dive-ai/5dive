#!/usr/bin/env bash
# TIER: nightly — 91.8s measured on the 5dive host, agent-dev worktree, 2026-12-07 (DIVE-10137, one
# sample, load 1.1, 110 arms). CI read 58.1s on full-pristine(3) of run 47824264150 the same day, so
# the host figure again keeps every runner under the claim. Was 38.0s from DIVE-4244 (which
# re-claimed it; was 20.3s from DIVE-2525, and 12.4s before DIVE-2207 added 14 arms — the (a3) post-gate-answer rail
# and the gap#3 label/parked-term arms — each of which drives a full _hb_stall_sweep). Three serial
# host samples: 39.4 / 39.0 / 37.3s. The CI runner reads it lower (26.7s and 28.8s on
# full-pristine(1) and full-installed-host(1) of run 34491480280), so the host number is the one that
# keeps both runners under the claim. Does not fit the 300s PR core; the nightly sweep runs it.
# DIVE-6726 added 8 more full sweeps (B12-B16): 60.5s on the host (one sample, loaded box).
# DIVE-1416 isolated unit harness for _hb_stall_sweep (cmd_heartbeat.sh) —
# fleet-stall self-heal gaps #2 and #3 (gap #1 is _hb_blocked_sweep, covered by
# tests/task_cascade_unblock_unit.sh):
#   (a) gap#2 — surface a maker->verifier delivery that's sat unacknowledged
#       past _HB_VERIFY_STALE_MIN (handoff_delivered_at, stamped by
#       _task_route_to_verifier), throttled once per delivery.
#   (b) gap#3 core — fleet-idle-while-actionable-work-is-open, alarms only once
#       the condition has PERSISTED past _HB_STALL_MIN_MINUTES, re-alarms on
#       the same cadence while it holds, clears when it resolves.
#   (c) gap#3 canary — pinger liveness: eligible-for-ping gates existing while
#       gate_pinged_at hasn't advanced fleet-wide in over an hour.
# Same isolation contract as the other harnesses: source src/ directly,
# throwaway tasks.db (STATE_DIR -> tmp), cmd_send stubbed so no tmux/network is
# touched. Run: bash tests/heartbeat_stall_sweep_unit.sh (no root, no network).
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

TMP="$(mktemp -d /tmp/hb-stall-sweep.XXXXXX)"

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh cmd_task.sh cmd_org.sh cmd_heartbeat.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
. "$(dirname "${BASH_SOURCE[0]}")/lib/gate_seam.sh" \
  || printf 'gate seam: UNRESOLVED (tests/lib/gate_seam.sh not reachable); a refusal inside cmd_task_need will abort this harness\n' >&2

STATE_DIR="$TMP"
fixture_box_verify_policy always || exit 1
TASKS_DIR="$STATE_DIR/tasks"
TASKS_DB="$TASKS_DIR/tasks.db"
DIGEST_SPOOL="$STATE_DIR/heartbeat-ops-digest.tsv"
JSON_MODE=1
mkdir -p "$TASKS_DIR"
set +e

# --- stubs: record pings, never touch tmux/network ---------------------------
SEND_LOG="$TMP/sent"; : >"$SEND_LOG"; : >"$DIGEST_SPOOL"
cmd_send() {  # $1 = target agent; --message=… carries the body
  local tgt="$1" msg=""; shift
  for a in "$@"; do case "$a" in --message=*) msg="${a#--message=}";; esac; done
  printf '%s\t%s\n' "$tgt" "$msg" >>"$SEND_LOG"
}
audit_log() { return 0; }

# DIVE-2122 — the stall alarm now probes agent SESSIONS directly, so these must be
# stubbed for the whole run or the sweep reaches the REAL registry and REAL tmux
# panes: measured, the unstubbed probe found a live host agent mid-turn and
# correctly suppressed the alarm, turning two pre-existing arms red. A harness that
# reaches the host is not isolated, and the arm it breaks is the one you trust least.
# Default: an EMPTY fleet (probe unavailable) — the pre-DIVE-2122 behaviour of
# alarming, so every arm above this point grades exactly what it graded before.
PROBE_LOG="$TMP/probe"; : >"$PROBE_LOG"
FLEET='{"agents":{}}'
IDLE_MAP=""
registry_read() { printf '%s' "$FLEET"; }
# rc contract mirrors the real _hb_agent_idle: 0 idle, 1 busy/mid-turn, 2 unknown,
# 3 blocked. Every probed name is logged so the EARLY EXIT is gradeable.
_hb_agent_idle() {
  local n="$1" e
  printf '%s\n' "$n" >>"$PROBE_LOG"
  for e in $IDLE_MAP; do [[ "${e%%:*}" == "$n" ]] && return "${e##*:}"; done
  return 0
}
mkfleet() { local n out='{"agents":{' first=1
  for n in "$@"; do [[ $first == 1 ]] || out+=','; out+="\"$n\":{\"heartbeat\":{\"enabled\":true}}"; first=0; done
  printf '%s}}' "$out"; }


tasks_db_init

# DIVE-4554: the housekeeping notices below no longer address a seat by name —
# they ask `_hb_ops_recipient` who holds that job on THIS chart. An empty
# `agents_org` therefore resolves nobody, and the notice is audited instead of
# sent, which is the correct product behaviour and makes every "the coordinator
# is told" arm below vacuous. So the fixture now states the chart it always
# assumed: one ops seat, the one these notices went to unconditionally before.
db "INSERT INTO agents_org (name, role, reports_to) VALUES ('ops','DevOps / SRE',NULL);"

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

addt()  { ( cmd_task_add "$@" ) 2>/dev/null | jq -r '.data.id'; }
# DIVE-4826: the three ops housekeeping rails (stranded / recurring-stall /
# blocked-no-reason) no longer cmd_send at all — they append to this spool, which
# the tick flushes as ONE batched notice per window. So for those rails the SEND
# LOG IS THE WRONG INSTRUMENT: it now reads empty whether the rail fired or was
# deleted. Every arm that grades one of them reads the spool instead, and the
# send log keeps its job of proving no LIVE turn was produced.
reset_all() {
  db "DELETE FROM tasks; DELETE FROM loop_runs; DELETE FROM task_prefs;"
  : >"$SEND_LOG"
  rm -f "$DIGEST_SPOOL" "$DIGEST_SPOOL.last"
}

# =============================================================================
# (a) gap#2 — stale maker->verifier delivery surfacing
# =============================================================================

# --- A1: fresh handoff via the real routing path stamps handoff_delivered_at,
#     clears any stale-ping flag, and is untouched by the sweep (too fresh)
reset_all
a=$(addt --assignee=dev --verifier=olivia -- "ship the widget")
( cmd_task_done "$a" --result="closed in fixture setup (DIVE-2773: a first close must carry a reason)" ) >/dev/null 2>&1
delivered=$(db "SELECT COALESCE(handoff_delivered_at,'NULL') FROM tasks WHERE id=${a};")
[[ "$delivered" != "NULL" ]] \
  && ok_t "task done to a verifier stamps handoff_delivered_at" \
  || bad_t "handoff_delivered_at not stamped" "got $delivered"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
[[ ! -s "$SEND_LOG" || "$(cut -f2 "$SEND_LOG" | grep -c 'delivered to you')" == "0" ]] \
  && ok_t "fresh delivery is not surfaced yet (under _HB_VERIFY_STALE_MIN)" \
  || bad_t "fresh delivery surfaced early" "sent=[$(tr '\n' ',' <"$SEND_LOG")]"

# --- A2: backdate the delivery past the staleness window -> verifier + main pinged, flag stamped
db "UPDATE tasks SET handoff_delivered_at=datetime('now','-${_HB_VERIFY_STALE_MIN} minutes','-5 minutes') WHERE id=${a};"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
# DIVE-4826 INVERTED this arm too, for the reason DIVE-4206 gave about the ops
# copy and which finishes here. The row this sweep selects is `status NOT IN
# ('done','cancelled') AND assignee=verifier` — the dispatcher's own predicate —
# so the verifier is already woken onto it, and the send is spooled to that same
# idle and could never arrive first. 68 user turns in 7d repeating the /goal.
# What is graded now: the sweep still SELECTS and STAMPS the row (below), and
# produces NO live turn for anyone.
[[ ! -s "$SEND_LOG" ]] \
  && ok_t "stale delivery produces NO a2a at all — the dispatcher already wakes the verifier onto the row (DIVE-4826)" \
  || bad_t "the delivered-unacked nag is back" "$(cat "$SEND_LOG")"
[[ "$(cut -f2 "$SEND_LOG" | grep -c 'delivered to you')" == "0" ]] \
  && ok_t "...specifically, no seat receives the 'delivered to you … still unacknowledged' text" \
  || bad_t "the nag text is back" "$(cat "$SEND_LOG")"
# DIVE-4206 INVERTED this assertion. It used to demand a COPY to ops on every
# stale delivery in the fleet — 295 of them in ops's session log over two days,
# none of them ops's move, each one landing as a user turn in the middle of the
# row ops was working. The verifier ping above is the one that reaches a seat
# that can act; the board carries the rest. So the copy is now a REGRESSION, and
# this is the assertion that keeps it from coming back.
[[ "$(cut -f1 "$SEND_LOG" | grep -c '^ops$')" == "0" ]] \
  && ok_t "stale delivery does NOT copy a third seat — only the verifier is pinged (DIVE-4206)" \
  || bad_t "the ops copy is back" "$(cat "$SEND_LOG")"
[[ "$(db "SELECT COALESCE(handoff_stale_pinged_at,'NULL') FROM tasks WHERE id=${a};")" != "NULL" ]] \
  && ok_t "stale-ping flag stamped" || bad_t "flag not stamped" ""

# --- A3: throttle — a second sweep does not re-ping the same delivery
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
[[ ! -s "$SEND_LOG" ]] \
  && ok_t "already-flagged delivery is not re-pinged" \
  || bad_t "delivery re-pinged" "$(cat "$SEND_LOG")"

# --- A4: acknowledged deliveries (handoff_ack_at set) are never surfaced
reset_all
b=$(addt --assignee=dev --verifier=olivia -- "ship the gadget")
( cmd_task_done "$b" --result="closed in fixture setup (DIVE-2773: a first close must carry a reason)" ) >/dev/null 2>&1
db "UPDATE tasks SET handoff_delivered_at=datetime('now','-999 minutes'),
       handoff_ack_at=datetime('now') WHERE id=${b};"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
[[ ! -s "$SEND_LOG" ]] \
  && ok_t "acknowledged handoff is never surfaced" \
  || bad_t "acked handoff surfaced" "$(cat "$SEND_LOG")"

# =============================================================================
# (a3) DIVE-2207 — the POST-GATE-ANSWER predicate
#
# THE FIXTURE IS THE POINT. Every arm below starts from a row that defeats every
# OTHER exclusion in this sweep at once: delivered, ack STAMPED, gate ANSWERED, and
# handoff_stale_pinged_at ALREADY BURNED. That is not a contrived shape — it is the
# shape of the rows actually on the board (30 fleet-wide had burned the throttle
# when this was written, including the live specimen DIVE-2146). If any arm here
# goes green with the new predicate deleted, the row was caught for another reason
# and the arm proves nothing.
# =============================================================================

# --- A5: the load-bearing arm. Nothing else in this sweep can see this row.
reset_all
ag=$(addt --assignee=dev --verifier=olivia -- "graded after a gate")
( cmd_task_done "$ag" ) >/dev/null 2>&1
db "UPDATE tasks SET handoff_delivered_at=datetime('now','-999 minutes'),
       handoff_ack_at=datetime('now','-500 minutes'),
       handoff_stale_pinged_at=datetime('now','-400 minutes'),
       need_type='decision', need_asked_at=datetime('now','-300 minutes'),
       need_answered_at=datetime('now','-${_HB_VERIFY_STALE_MIN} minutes','-5 minutes')
     WHERE id=${ag};"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
# DIVE-4296 iteration 2 (DO 5) REPOINTED THIS WHOLE BLOCK, and the reason matters
# more than the edit. The arm's observable used to be the a2a SEND; the send is
# now deleted, because DIVE-4253 made a gate-answered row dispatchable through
# the queue and the ping became a duplicate that arrived late (101 minutes late,
# for DIVE-4276, at a seat that no longer graded it). What survives is the arm's
# real proposition: this sweep SELECTS exactly these rows and stamps them.
#
# THE NEGATIVE ARMS BELOW HAD TO MOVE WITH IT OR THEY GRADE NOTHING. A8 (open
# gate), A9 (too fresh) and A10 (parked) all asserted "no ANSWERED text in the
# send log"; with no send in any case they pass whatever the predicate does. A10
# carries its own control and that control is what caught it. They now grade the
# STAMP, which is the effect the predicate still has.
stamped() { [[ "$(db "SELECT COALESCE(gate_answered_nudged_at,'NULL') FROM tasks WHERE id=${1};")" != "NULL" ]]; }
db "UPDATE tasks SET gate_answered_nudged_at=NULL WHERE id=${ag};"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
stamped "$ag" \
  && ok_t "A5 the answered-gate row is SELECTED by the arm (ack stamped, old throttle burned)" \
  || bad_t "A5 answered-gate row not picked up" "$(db "SELECT gate_answered_nudged_at FROM tasks WHERE id=${ag};")"
grep -q 'ANSWERED\|Answered-gate' "$SEND_LOG" \
  && bad_t "A5 (DIVE-4296) the arm still sends a2a — the queue is the delivery now" "$(cat "$SEND_LOG")" \
  || ok_t "A5 (DIVE-4296) it sends NO a2a — neither the verifier nor ops is pinged"

# --- A6: no message means gap#2's false text cannot be reused. The original arm
#     guarded the WORDING of a nudge ("still unacknowledged" is false here — the
#     verifier did act, and DIVE-2196 proves a false nudge costs more than a
#     missing one). With the send deleted the guarantee is strictly stronger and
#     is what this arm now states.
grep -q 'still unacknowledged' "$SEND_LOG" \
  && bad_t "A6 post-answer nudge reused gap#2's false 'still unacknowledged' text" "$(cat "$SEND_LOG")" \
  || ok_t "A6 no post-answer nudge exists to carry gap#2's false text (DIVE-4296)"

# --- A7: throttle is the NEW column, and it is stamped
[[ "$(db "SELECT COALESCE(gate_answered_nudged_at,'NULL') FROM tasks WHERE id=${ag};")" != "NULL" ]] \
  && ok_t "A7 gate_answered_nudged_at stamped" || bad_t "A7 new throttle not stamped" ""
_a7_first="$(db "SELECT gate_answered_nudged_at FROM tasks WHERE id=${ag};")"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
# The throttle is what stops the arm re-examining the row every tick. Graded on
# the stamp rather than on a send (DIVE-4296): an unchanged stamp means the
# second sweep did not select the row again.
[[ "$(db "SELECT gate_answered_nudged_at FROM tasks WHERE id=${ag};")" == "$_a7_first" ]] \
  && ok_t "A7 throttled — a second sweep does not re-select the row" \
  || bad_t "A7 answered-gate row re-selected despite its throttle" "was=${_a7_first} now=$(db "SELECT gate_answered_nudged_at FROM tasks WHERE id=${ag};")"

# --- A8: THE SAFETY ARM. While the gate is still OPEN this rail must be silent.
#     Nudging here prescribes closing a row whose human question is undecided —
#     literally the DIVE-2196 defect this whole thread exists to avoid.
reset_all
ah=$(addt --assignee=dev --verifier=olivia -- "still blocked on a human")
( cmd_task_done "$ah" ) >/dev/null 2>&1
db "UPDATE tasks SET handoff_delivered_at=datetime('now','-999 minutes'),
       handoff_ack_at=datetime('now','-500 minutes'),
       handoff_stale_pinged_at=datetime('now','-400 minutes'),
       need_type='decision', need_asked_at=datetime('now','-300 minutes'),
       need_answered_at=NULL WHERE id=${ah};"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
stamped "$ah" \
  && bad_t "A8 selected a row whose gate is STILL OPEN (DIVE-2196 defect)" "stamped" \
  || ok_t "A8 an OPEN gate is never selected — the rail is post-answer only"

# --- A9: answered, but not yet past the window -> not yet
db "UPDATE tasks SET need_answered_at=datetime('now') WHERE id=${ah};"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
stamped "$ah" \
  && bad_t "A9 selected a gate answered seconds ago" "stamped" \
  || ok_t "A9 a freshly-answered gate waits out _HB_VERIFY_STALE_MIN first"

# --- A10: parked rows are left alone. One clause beyond the DIVE-2207 spec,
#     mirroring the (a2) rail; 22 parked rows were live fleet-wide when it was added.
db "UPDATE tasks SET need_answered_at=datetime('now','-${_HB_VERIFY_STALE_MIN} minutes','-5 minutes'),
       parked_at=datetime('now') WHERE id=${ah};"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
stamped "$ah" \
  && bad_t "A10 selected a PARKED row" "stamped" \
  || ok_t "A10 a parked row is not selected"
db "UPDATE tasks SET parked_at=NULL WHERE id=${ah};"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
stamped "$ah" \
  && ok_t "A10 CONTROL un-parking the same row makes it fire (A10 was not vacuous)" \
  || bad_t "A10 control failed — the row never fires, so A10 proved nothing" "not stamped"

# =============================================================================
# (b) gap#3 core — fleet-idle-while-actionable-work-is-open, persisting
# =============================================================================

# --- B1: fleet busy (an in_progress task exists) -> no alarm regardless of backlog
reset_all
busy=$(addt --assignee=dev -- "grinding"); ( cmd_task_start "$busy" ) >/dev/null 2>&1
strand=$(addt --assignee=bob -- "stranded todo")
_hb_stall_sweep >/dev/null 2>&1
[[ -z "$(db "SELECT value FROM task_prefs WHERE key='stall_first_seen_at';")" ]] \
  && ok_t "fleet busy (in_progress>0) never starts the stall clock" \
  || bad_t "stall clock started while busy" ""

# --- B2: fleet idle + stranded todo -> starts the persistence clock, no alarm yet
reset_all
strand=$(addt --assignee=bob -- "stranded todo")
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
[[ -n "$(db "SELECT value FROM task_prefs WHERE key='stall_first_seen_at';")" ]] \
  && ok_t "fleet-idle-with-stranded-work starts the persistence clock" \
  || bad_t "clock not started" ""
[[ ! -s "$SEND_LOG" ]] \
  && ok_t "no alarm yet — condition hasn't persisted _HB_STALL_MIN_MINUTES" \
  || bad_t "alarmed too early" "$(cat "$SEND_LOG")"

# --- B3: backdate the persistence clock past the threshold -> alarms ops
db "UPDATE task_prefs SET value=datetime('now','-${_HB_STALL_MIN_MINUTES} minutes','-1 minutes')
    WHERE key='stall_first_seen_at';"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
grep -q $'^ops\t.*fleet-stall' "$SEND_LOG" \
  && ok_t "persisted stall (past _HB_STALL_MIN_MINUTES) alarms ops" \
  || bad_t "no stall alarm" "$(cat "$SEND_LOG")"
[[ -n "$(db "SELECT value FROM task_prefs WHERE key='stall_alerted_at';")" ]] \
  && ok_t "stall alert throttle key stamped" || bad_t "throttle key missing" ""

# --- B4: throttle — re-running immediately does not re-alarm
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
[[ ! -s "$SEND_LOG" ]] \
  && ok_t "stall alarm throttled (no re-alarm within the window)" \
  || bad_t "re-alarmed" "$(cat "$SEND_LOG")"

# --- B5: condition resolves (agent starts the stranded task) -> clock clears
( cmd_task_start "$strand" ) >/dev/null 2>&1
_hb_stall_sweep >/dev/null 2>&1
[[ -z "$(db "SELECT value FROM task_prefs WHERE key='stall_first_seen_at';")" ]] \
  && ok_t "stall clears once fleet is busy again" || bad_t "clock not cleared" ""

# --- B6: open FLEET-ACTIONABLE gate (decision defaults tier=1) also counts as
#     stranded work, same as an unclaimed todo
reset_all
gate_task=$(addt --assignee=bob -- "needs a call")
( cmd_task_need "$gate_task" --type=decision --options="X|Y" --ask-ok="fixture gate: the options ARE the input under test, not prose a person reads (DIVE-4462)" --ask="pick" ) >/dev/null 2>&1
_hb_stall_sweep >/dev/null 2>&1
[[ -n "$(db "SELECT value FROM task_prefs WHERE key='stall_first_seen_at';")" ]] \
  && ok_t "an open tier<=1 (fleet-actionable) gate alone starts the stall clock" \
  || bad_t "gate not counted as stranded" ""

# --- B7 GUARDRAIL: a PINGED tier-2 gate genuinely awaiting the human (e.g.
#     overnight) is PARKED, not stranded — must NOT start the stall clock, or
#     an idle night re-alarms ops every _HB_STALL_MIN_MINUTES for no reason
#     (the alert-fatigue class this design already killed once).
reset_all
g=$(addt --assignee=dev -- "human's court")
db "UPDATE tasks SET status='blocked', need_type='approval', tier=2,
       need_asked_at=datetime('now','-2 days'), gate_pinged_at=datetime('now','-1 days')
     WHERE id=${g};"
_hb_stall_sweep >/dev/null 2>&1
[[ -z "$(db "SELECT value FROM task_prefs WHERE key='stall_first_seen_at';")" ]] \
  && ok_t "idle fleet + a PINGED tier-2 gate only -> no stall clock (parked, not stranded)" \
  || bad_t "pinged tier-2 gate wrongly counted as stranded" ""

# --- B8: an UNpinged-but-already-asked tier-2 gate is also not stranded — the
#     initial notify already reached the human at file time (a separate
#     transport from the reminder batch); need_asked_at being set is what
#     distinguishes it from a truly-never-surfaced row.
reset_all
g=$(addt --assignee=dev -- "human's court, not yet reminder-due")
db "UPDATE tasks SET status='blocked', need_type='approval', tier=2,
       need_asked_at=datetime('now','-2 days'), gate_pinged_at=NULL
     WHERE id=${g};"
_hb_stall_sweep >/dev/null 2>&1
[[ -z "$(db "SELECT value FROM task_prefs WHERE key='stall_first_seen_at';")" ]] \
  && ok_t "idle fleet + an asked-but-unpinged tier-2 gate -> still no stall clock" \
  || bad_t "asked tier-2 gate wrongly counted as stranded" ""

# --- B9: a tier-2 gate that was NEVER surfaced at all (need_asked_at AND
#     gate_pinged_at both NULL — a legacy/malformed row) DOES count: nobody
#     was ever told, so it's genuinely stranded, not parked.
reset_all
g=$(addt --assignee=dev -- "legacy gate, never surfaced")
db "UPDATE tasks SET status='blocked', need_type='approval', tier=2,
       need_asked_at=NULL, gate_pinged_at=NULL
     WHERE id=${g};"
_hb_stall_sweep >/dev/null 2>&1
[[ -n "$(db "SELECT value FROM task_prefs WHERE key='stall_first_seen_at';")" ]] \
  && ok_t "a never-surfaced tier-2 gate (no need_asked_at, no gate_pinged_at) counts as stranded" \
  || bad_t "never-surfaced gate not counted" ""

# --- B10/B11 DIVE-2207: the RENDERED LABELS, and the parked term that must not
#     reach the arithmetic. Fixture: 2 assigned-but-unstarted todos (so the alarm
#     fires at all) + 3 PINGED tier-2 gates (parked). The correct alert says
#     "2 stranded ... (2 assigned-but-unstarted, 0 fleet-actionable gate(s)) ...
#     3 parked on the human". The number that must NOT move is the 2.
reset_all
p1=$(addt --assignee=dev -- "unstarted one"); p2=$(addt --assignee=bob -- "unstarted two")
for _i in 1 2 3; do
  pg=$(addt --assignee=dev -- "parked gate $_i")
  db "UPDATE tasks SET status='blocked', need_type='approval', tier=2,
         need_asked_at=datetime('now','-2 days'), gate_pinged_at=datetime('now','-1 days')
       WHERE id=${pg};"
done
_hb_stall_sweep >/dev/null 2>&1
db "UPDATE task_prefs SET value=datetime('now','-${_HB_STALL_MIN_MINUTES} minutes','-1 minutes')
    WHERE key='stall_first_seen_at';"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
_alert=$(grep $'^ops\t' "$SEND_LOG" | grep 'fleet-stall' | head -1)

[[ -n "$_alert" ]] \
  && ok_t "B10 the stall alert fired (fixture is live, the label arms below are not vacuous)" \
  || bad_t "B10 no alert — every label arm below would pass vacuously" "$(cat "$SEND_LOG")"

[[ "$_alert" == *"assigned-but-unstarted"* && "$_alert" != *"unclaimed todo"* ]] \
  && ok_t "B10 stranded_todo renders as 'assigned-but-unstarted', not the disjoint 'unclaimed todo'" \
  || bad_t "B10 wrong stranded_todo label" "$_alert"

[[ "$_alert" == *"fleet-actionable gate(s)"* && "$_alert" != *"open gate(s)"* ]] \
  && ok_t "B10 open_gates renders as 'fleet-actionable gate(s)', not the superset 'open gate(s)'" \
  || bad_t "B10 wrong open_gates label" "$_alert"

[[ "$_alert" == *"3 parked on the human"* ]] \
  && ok_t "B11 the parked count is rendered as its own term" \
  || bad_t "B11 parked term missing or miscounted" "$_alert"

# THE LOAD-BEARING ONE. 3 parked gates are present; total_stranded must still be 2.
# If parked_gates ever reaches the sum, this reads 5 and the alert re-alarms every
# _HB_STALL_MIN_MINUTES on a night whose only "work" is waiting on a human — the
# alert-fatigue regression DIVE-2207 exists to avoid while still surfacing the count.
[[ "$_alert" == *"2 stranded actionable item(s)"* ]] \
  && ok_t "B11 parked gates do NOT feed total_stranded (2, not 5)" \
  || bad_t "B11 parked gates leaked into total_stranded" "$_alert"

# --- B12..B16 DIVE-6726: tier<=1 is not "an agent can clear it" for a HUMAN-CLASS
#     gate with no routed_reviewer — cmd_task_answer refuses every agent on it. Live
#     on teal-fox 2026-10-21: one un-routed, pinged tier-1 approval re-alarmed the
#     lead 3x in ~70 min. gate_alert runs the sweep past the persistence window and
#     prints the alert line ("" = no alert); the gate row is the only work present.
gate_alert() {  # $1 need_type  $2 tier  $3 routed_reviewer ('' = none)  $4 surfaced (1|0)
  reset_all
  local g asked=NULL pinged=NULL
  [[ "$4" == 1 ]] && { asked="datetime('now','-2 days')"; pinged="datetime('now','-1 days')"; }
  g=$(addt --assignee=dev -- "gate $1 t$2 r=${3:-none} s=$4")
  db "UPDATE tasks SET status='blocked', need_type='$1', tier=$2, routed_reviewer=NULLIF('$3',''),
         need_asked_at=${asked}, gate_pinged_at=${pinged} WHERE id=${g};"
  db "INSERT INTO task_prefs (key,value) VALUES ('stall_first_seen_at', datetime('now','-${_HB_STALL_MIN_MINUTES} minutes','-1 minutes'));"
  : >"$SEND_LOG"; : >"$DIGEST_SPOOL"
  _hb_stall_sweep >/dev/null 2>&1
  grep $'^ops\t' "$SEND_LOG" | grep 'fleet-stall' | head -1
}

# --- B12: THE REPORTED ROW. Un-routed, pinged, tier-1 approval, nothing else on the
#     board. Pre-fix: "1 fleet-actionable gate(s)" and an alert. Post-fix: parked.
_alert=$(gate_alert approval 1 '' 1)
[[ -z "$_alert" ]] \
  && ok_t "B12 an un-routed, pinged tier-1 approval alone does NOT raise the stall alert (a human holds it)" \
  || bad_t "B12 human-held tier-1 approval still counted as fleet-actionable" "$_alert"
[[ -z "$(db "SELECT value FROM task_prefs WHERE key='stall_first_seen_at';")" ]] \
  && ok_t "B12 ...and the stall clock is cleared, not left running on it" \
  || bad_t "B12 stall clock still set" "$(db "SELECT value FROM task_prefs WHERE key='stall_first_seen_at';")"

# --- B13: the same gate is rendered as PARKED. It cannot be read from a silent
#     sweep, so one assigned-but-unstarted todo makes the alert fire; the gate must
#     then land in the parked term, not the actionable one.
reset_all
_t=$(addt --assignee=bob -- "unstarted beside a human-held gate")
_g=$(addt --assignee=dev -- "human-held tier-1 approval")
db "UPDATE tasks SET status='blocked', need_type='approval', tier=1, routed_reviewer=NULL,
       need_asked_at=datetime('now','-2 days'), gate_pinged_at=datetime('now','-1 days') WHERE id=${_g};"
db "INSERT INTO task_prefs (key,value) VALUES ('stall_first_seen_at', datetime('now','-${_HB_STALL_MIN_MINUTES} minutes','-1 minutes'));"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
_alert=$(grep $'^ops\t' "$SEND_LOG" | grep 'fleet-stall' | head -1)
[[ "$_alert" == *"1 stranded actionable item(s) (1 assigned-but-unstarted, 0 fleet-actionable gate(s))"* \
   && "$_alert" == *"1 parked on the human"* ]] \
  && ok_t "B13 the human-held tier-1 approval is counted as parked (parked_gates=1), not actionable" \
  || bad_t "B13 wrong split for a human-held tier-1 gate" "${_alert:-<no alert>}"

# --- B14..B16: what must STILL count as fleet-actionable.
_alert=$(gate_alert approval 1 main 1)
[[ "$_alert" == *"(0 assigned-but-unstarted, 1 fleet-actionable gate(s))"* && "$_alert" == *"0 parked on the human"* ]] \
  && ok_t "B14 a tier-1 approval WITH routed_reviewer still counts (the routed lead may clear it)" \
  || bad_t "B14 routed tier-1 approval dropped from open_gates" "${_alert:-<no alert>}"
_alert=$(gate_alert decision 1 '' 1)
[[ "$_alert" == *"(0 assigned-but-unstarted, 1 fleet-actionable gate(s))"* && "$_alert" == *"0 parked on the human"* ]] \
  && ok_t "B15 an un-routed, pinged tier-1 DECISION still counts (decision is not a human class)" \
  || bad_t "B15 tier-1 decision dropped from open_gates" "${_alert:-<no alert>}"
_alert=$(gate_alert approval 1 '' 0)
[[ "$_alert" == *"(0 assigned-but-unstarted, 1 fleet-actionable gate(s))"* && "$_alert" == *"0 parked on the human"* ]] \
  && ok_t "B16 a NEVER-surfaced un-routed tier-1 approval still counts (nobody was told)" \
  || bad_t "B16 never-surfaced human-class gate dropped" "${_alert:-<no alert>}"
for _ty in secret manual access; do
  _alert=$(gate_alert "$_ty" 1 '' 1)
  [[ -z "$_alert" ]] \
    && ok_t "B12 an un-routed, pinged tier-1 ${_ty} gate is parked too (whole human class)" \
    || bad_t "B12 tier-1 ${_ty} still counted" "$_alert"
done

# --- B17..B21 DIVE-8965: a todo row assigned to a PERSON (an id in `humans`) is
#     not stranded-actionable — no seat can start it, and counting it paged the
#     teal-fox lead 32x in ~15.5 h on one row. It is context in the parked term.
#     An assignee that is neither seat nor human must STILL alarm. todo_alert runs
#     the sweep past the persistence window and prints the alert line ("" = none).
db "INSERT OR IGNORE INTO humans (id, display_name, role) VALUES ('person1','Person One','owner');"
todo_alert() {  # $@ assignees, one todo row each
  reset_all
  local a
  for a in "$@"; do addt --assignee="$a" -- "todo for $a" >/dev/null; done
  db "INSERT INTO task_prefs (key,value) VALUES ('stall_first_seen_at', datetime('now','-${_HB_STALL_MIN_MINUTES} minutes','-1 minutes'));"
  : >"$SEND_LOG"; : >"$DIGEST_SPOOL"
  _hb_stall_sweep >/dev/null 2>&1
  grep $'^ops\t' "$SEND_LOG" | grep 'fleet-stall' | head -1
}

# --- B17: THE REPORTED ROW. One todo assigned to a person, nothing else -> silent.
_alert=$(todo_alert person1)
[[ -n "$(db "SELECT 1 FROM tasks WHERE assignee='person1' AND status='todo';")" ]] \
  && ok_t "B17 fixture live: the person-assigned todo row exists" \
  || bad_t "B17 fixture row missing — the arm below would pass vacuously" ""
[[ -z "$_alert" ]] \
  && ok_t "B17 a todo row assigned to a person alone does NOT raise the stall alert" \
  || bad_t "B17 person-assigned todo still counted as assigned-but-unstarted" "$_alert"
[[ -z "$(db "SELECT value FROM task_prefs WHERE key='stall_first_seen_at';")" ]] \
  && ok_t "B17 ...and the stall clock is cleared, not left running on it" \
  || bad_t "B17 stall clock still set" ""

# --- B18: the person's row is rendered in the PARKED term. One seat todo makes the
#     alert fire; the person's row must land in parked, not in the 1 that alarms.
_alert=$(todo_alert person1 ops)
[[ "$_alert" == *"1 stranded actionable item(s) (1 assigned-but-unstarted, 0 fleet-actionable gate(s))"* \
   && "$_alert" == *"1 parked on the human (0 gate(s), 1 todo row(s) assigned to a person"* ]] \
  && ok_t "B18 the person-assigned todo is counted as parked (1), not as assigned-but-unstarted" \
  || bad_t "B18 wrong split for a person-assigned todo" "${_alert:-<no alert>}"

# --- B19: negative control — the same row assigned to a SEAT (on the chart, not in
#     humans) alarms exactly as before.
_alert=$(todo_alert ops)
[[ "$_alert" == *"1 stranded actionable item(s) (1 assigned-but-unstarted, 0 fleet-actionable gate(s))"* \
   && "$_alert" == *"0 parked on the human"* ]] \
  && ok_t "B19 a todo assigned to a seat still alarms (1 assigned-but-unstarted)" \
  || bad_t "B19 seat-assigned todo dropped from stranded_todo" "${_alert:-<no alert>}"

# --- B20: second negative — an assignee in NEITHER table (deleted seat, sentinel)
#     is genuinely stranded and keeps alarming.
_alert=$(todo_alert ghost-seat)
[[ "$_alert" == *"1 stranded actionable item(s) (1 assigned-but-unstarted, 0 fleet-actionable gate(s))"* \
   && "$_alert" == *"0 parked on the human"* ]] \
  && ok_t "B20 a todo assigned to an id that is neither seat nor human still alarms" \
  || bad_t "B20 unknown-assignee todo dropped from stranded_todo" "${_alert:-<no alert>}"

# --- B21: a NULL humans.id (TEXT PRIMARY KEY allows it in SQLite) must not silence
#     the alarm. This is what an `assignee NOT IN (SELECT id FROM humans)` predicate
#     gets wrong: one NULL makes NOT IN unknown for every row.
db "INSERT INTO humans (id, display_name) VALUES (NULL, 'null-id person');"
if [[ -n "$(db "SELECT 1 FROM humans WHERE id IS NULL;")" ]]; then
  _alert=$(todo_alert ghost-seat)
  [[ "$_alert" == *"(1 assigned-but-unstarted, 0 fleet-actionable gate(s))"* ]] \
    && ok_t "B21 a NULL id in humans does not silence the alarm for a non-human assignee" \
    || bad_t "B21 NULL humans.id silenced stranded_todo" "${_alert:-<no alert>}"
else
  bad_t "B21 fixture: could not insert a NULL humans.id — the arm would be vacuous" ""
fi
db "DELETE FROM humans WHERE id IS NULL;"

# --- B22..B28 DIVE-9607: a todo row on a REGISTERED seat the heartbeat never
#     wakes (a "dead lane") is not fleet-actionable. The session probe walks only
#     heartbeat.enabled seats, so the page said "N idle" about a population that
#     never held the assignee — 40 pages in 25h on teal-fox for one row. The row is
#     named as context instead, from `task doctor`'s own dead-lane predicate.
#     Fixture registry, written ON DISK because both `_task_roster` and
#     `_task_doctor_lane_wakeable` read ${STATE_DIR}/agents.json directly:
#       ops     enrolled (heartbeat.enabled true)    -> wakeable
#       seat-a  registered, heartbeat.enabled false  -> dead lane
#       seat-b  registered, no heartbeat key at all  -> dead lane
#     ghost-seat is in NEITHER the registry nor humans -> must keep alarming.
#     Rows are added BEFORE the registry is written: once a roster exists
#     `task add` refuses an unregistered assignee, and ghost-seat is the point.
DL_LOG="$TMP/dl-sweep.log"
dl_alert() {  # $@ assignees, one todo row each; prints the ops alert line ("" = none)
  reset_all
  rm -f "$STATE_DIR/agents.json"
  local a
  for a in "$@"; do addt --assignee="$a" -- "todo for $a" >/dev/null; done
  cat >"$STATE_DIR/agents.json" <<'JSON'
{"agents":{"ops":{"heartbeat":{"enabled":true}},
           "seat-a":{"heartbeat":{"enabled":false}},
           "seat-b":{}}}
JSON
  FLEET=$(mkfleet ops)
  _TASK_ROSTER_STATE=""; _TASK_ROSTER=""; _TASK_ROSTER_REG=""
  db "INSERT INTO task_prefs (key,value) VALUES ('stall_first_seen_at', datetime('now','-${_HB_STALL_MIN_MINUTES} minutes','-1 minutes'));"
  : >"$SEND_LOG"; : >"$DIGEST_SPOOL"
  _hb_stall_sweep >/dev/null 2>"$DL_LOG"
  grep $'^ops\t' "$SEND_LOG" | grep 'fleet-stall' | head -1
}
dl_ident() { db "SELECT ident FROM tasks WHERE assignee='$1' AND status='todo' LIMIT 1;"; }

# --- B22: THE REPORTED ROW (criterion 1). One todo on a registered,
#     heartbeat-disabled seat on an idle fleet -> no page; the sweep's log line
#     names the row and the seat.
_alert=$(dl_alert seat-a); _i=$(dl_ident seat-a)
[[ -n "$_i" ]] \
  && ok_t "B22 fixture live: the dead-lane todo row exists (${_i})" \
  || bad_t "B22 fixture row missing — the arms below would pass vacuously" ""
[[ -z "$_alert" ]] \
  && ok_t "B22 a todo on a heartbeat-disabled seat does NOT raise the fleet-stall page" \
  || bad_t "B22 dead-lane todo still pages" "$_alert"
grep -q "no page: 1 todo row(s) on a dead lane.*${_i} → seat-a: \`5dive heartbeat on seat-a\`, or reassign" "$DL_LOG" \
  && ok_t "B22 ...and the sweep's line names the row and its seat as dead-lane context" \
  || bad_t "B22 dead-lane context line missing or unnamed" "$(grep stall-sweep "$DL_LOG" | head -3)"
[[ -z "$(db "SELECT value FROM task_prefs WHERE key='stall_first_seen_at';")" ]] \
  && ok_t "B22 ...and the stall clock is cleared, not left running on it" \
  || bad_t "B22 stall clock still set" ""

# --- B23: heartbeat key ABSENT (not false) is the same dead lane.
_alert=$(dl_alert seat-b)
[[ -z "$_alert" ]] && grep -q "$(dl_ident seat-b) → seat-b" "$DL_LOG" \
  && ok_t "B23 a registered seat with no heartbeat key at all is a dead lane too (no page, named)" \
  || bad_t "B23 heartbeat-absent seat still pages or is unnamed" "${_alert:-<no alert>} / $(grep stall-sweep "$DL_LOG" | head -2)"

# --- B24: NEGATIVE CONTROL (criterion 2) — the same row on an ENROLLED idle seat
#     still counts and still pages.
_alert=$(dl_alert ops)
[[ "$_alert" == *"1 stranded actionable item(s) (1 assigned-but-unstarted, 0 fleet-actionable gate(s))"* \
   && "$_alert" != *"dead lane"* ]] \
  && ok_t "B24 a todo on an enrolled idle seat still pages (1 assigned-but-unstarted, no dead-lane clause)" \
  || bad_t "B24 enrolled-seat todo dropped or mislabelled" "${_alert:-<no alert>}"

# --- B25: NEGATIVE CONTROL (criterion 3) — an assignee that is neither a
#     registered seat nor a human still pages, with a roster present.
_alert=$(dl_alert ghost-seat)
[[ "$_alert" == *"(1 assigned-but-unstarted, 0 fleet-actionable gate(s))"* && "$_alert" != *"dead lane"* ]] \
  && ok_t "B25 a todo on an unregistered name still pages (DIVE-8965's case stays alarming)" \
  || bad_t "B25 unregistered-assignee todo dropped from stranded_todo" "${_alert:-<no alert>}"

# --- B26: mixed board — an enrolled-seat row makes the page fire; the dead-lane
#     row is OUT of the count and IN the page, by name.
_alert=$(dl_alert seat-a ops); _i=$(dl_ident seat-a)
[[ "$_alert" == *"(1 assigned-but-unstarted, 0 fleet-actionable gate(s))"* \
   && "$_alert" == *"1 todo row(s) on a dead lane"*"${_i} → seat-a"*"context, not counted"* ]] \
  && ok_t "B26 the page counts only the enrolled-seat row and names the dead-lane row as context" \
  || bad_t "B26 wrong split on a mixed board" "${_alert:-<no alert>}"

# --- B27: SHARED PREDICATE (criterion 4). On one fixture holding every lane
#     shape, the rows the sweep names as dead-lane must be EXACTLY the rows
#     `task doctor` labels dead-lane whose assignee is a registered seat. A second
#     predicate in the sweep (or a drift in doctor's) turns this red.
_alert=$(dl_alert seat-a seat-b ops ghost-seat person1)
_doc=$( ( cmd_task_doctor ) 2>/dev/null | tail -n1 )
_want=$(printf '%s' "$_doc" | jq -r '.data.rows[]? | select(.reason=="dead-lane")
          | select(.assignee=="seat-a" or .assignee=="seat-b" or .assignee=="ops") | .ident' 2>/dev/null | sort | tr '\n' ' ')
_got=$(grep -o 'DIVE-[0-9]* → [a-z-]*' <<<"$_alert" | cut -d' ' -f1 | sort | tr '\n' ' ')
_ghost_doc=$(printf '%s' "$_doc" | jq -r --arg i "$(dl_ident ghost-seat)" '.data.rows[]? | select(.ident==$i) | .reason' 2>/dev/null)
[[ -n "$_want" && "$_want" == "$_got" && "$(wc -w <<<"$_got")" == "2" ]] \
  && ok_t "B27 sweep's dead-lane rows == task doctor's dead-lane rows on registered seats (${_got% })" \
  || bad_t "B27 sweep and task doctor disagree on dead-lane rows" "doctor=[${_want}] sweep=[${_got}] alert=${_alert:-<none>}"
# 2 = the enrolled seat (ops) + ghost-seat; seat-a/seat-b are context, person1 is parked.
[[ "$_ghost_doc" == "dead-lane" && "$_alert" == *"(2 assigned-but-unstarted"* \
   && "$_alert" != *"$(dl_ident ghost-seat) → "* ]] \
  && ok_t "B27 ...doctor's unregistered sub-case (ghost-seat) is the one the sweep keeps alarming on, by design" \
  || bad_t "B27 ghost-seat split unexpected" "doctor=${_ghost_doc:-<none>} alert=${_alert:-<none>}"

# --- B28: FAILS OPEN (criterion 5). If the dead-lane read errors, the sweep
#     falls back to the pre-DIVE-9607 count (over-alarm), never 0.
eval "_saved_dead_seat_sql() $(declare -f _task_doctor_dead_seat_sql | tail -n +2)"
_task_doctor_dead_seat_sql() { return 1; }
_alert=$(dl_alert seat-a)
[[ "$_alert" == *"(1 assigned-but-unstarted, 0 fleet-actionable gate(s))"* ]] \
  && ok_t "B28 dead-lane helper errors -> the row is counted (over-alarm), not dropped" \
  || bad_t "B28 helper error silenced the alarm" "${_alert:-<no alert>}"
_task_doctor_dead_seat_sql() { printf '(tasks.assignee IN (broken'; }
_alert=$(dl_alert seat-a)
[[ "$_alert" == *"(1 assigned-but-unstarted, 0 fleet-actionable gate(s))"* ]] \
  && ok_t "B28 dead-lane SQL errors -> the row is counted (over-alarm), not dropped" \
  || bad_t "B28 SQL error silenced the alarm" "${_alert:-<no alert>}"
eval "_task_doctor_dead_seat_sql() $(declare -f _saved_dead_seat_sql | tail -n +2)"
_alert=$(dl_alert seat-a)
[[ -z "$_alert" ]] \
  && ok_t "B28 helper restored: the dead-lane row is context again (the two arms above graded the fallback, not a broken fixture)" \
  || bad_t "B28 restore failed" "$_alert"
rm -f "$STATE_DIR/agents.json"; FLEET='{"agents":{}}'
_TASK_ROSTER_STATE=""; _TASK_ROSTER=""; _TASK_ROSTER_REG=""

# =============================================================================
# (c) gap#3 canary — pinger liveness
# =============================================================================

# --- C1: no eligible gates -> no alarm, no tripped record
reset_all
_hb_stall_sweep >/dev/null 2>&1
[[ -z "$(db "SELECT value FROM task_prefs WHERE key='pinger_canary_alerted_at';")" ]] \
  && ok_t "no eligible gates -> canary never trips" || bad_t "canary tripped with nothing eligible" ""

# --- C2: an eligible (stale, unpinged) T2 gate exists + gate_pinged_at has never
#     advanced fleet-wide -> canary trips, alarms ops
reset_all
g=$(addt --assignee=dev -- "stale gate")
db "UPDATE tasks SET status='blocked', need_type='approval', tier=2,
       need_asked_at=datetime('now','-10 days'), gate_pinged_at=NULL
     WHERE id=${g};"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
grep -q $'^ops\t.*pinger-liveness canary tripped' "$SEND_LOG" \
  && ok_t "eligible gate + no fleet-wide gate_pinged_at advance -> canary trips" \
  || bad_t "canary did not trip" "$(cat "$SEND_LOG")"
[[ -n "$(db "SELECT value FROM task_prefs WHERE key='pinger_canary_alerted_at';")" ]] \
  && ok_t "canary trip is stamped" || bad_t "trip not stamped" ""

# --- C3: throttle — re-running immediately does not re-alarm
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
[[ ! -s "$SEND_LOG" ]] \
  && ok_t "canary alarm throttled (no re-alarm within the window)" \
  || bad_t "canary re-alarmed" "$(cat "$SEND_LOG")"

# --- C4: gate_pinged_at HAS advanced recently fleet-wide -> pinger looks alive, no trip
reset_all
g=$(addt --assignee=dev -- "stale gate but pinger alive")
db "UPDATE tasks SET status='blocked', need_type='approval', tier=2,
       need_asked_at=datetime('now','-10 days'), gate_pinged_at=NULL
     WHERE id=${g};"
other=$(addt --assignee=dev -- "some other already-pinged gate")
db "UPDATE tasks SET status='blocked', need_type='approval', tier=2,
       need_asked_at=datetime('now','-10 days'), gate_pinged_at=datetime('now','-5 minutes')
     WHERE id=${other};"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
[[ ! -s "$SEND_LOG" ]] \
  && ok_t "recent fleet-wide gate_pinged_at -> pinger looks alive, canary does not trip" \
  || bad_t "canary false-tripped while pinger is alive" "$(cat "$SEND_LOG")"

# --- C5 (DIVE-7384): an UNDELIVERABLE gate inside the batch's 24h back-off is not
#     evidence of a dead batch. The batch stamped gate_renag_failed_at 1h ago and
#     is deliberately skipping it (DIVE-4911); nothing else was pinged in 2h.
#     Pre-fix this tripped "batch looks dead" ~4x/day on teal-fox (70 trips).
reset_all
g=$(addt --assignee=dev -- "undeliverable gate, batch backing off")
db "UPDATE tasks SET status='blocked', need_type='manual', tier=2,
       need_asked_at=datetime('now','-4 days'), gate_pinged_at=NULL,
       gate_renag_failed_at=datetime('now','-1 hour'), gate_renag_failed_via='filer'
     WHERE id=${g};"
other=$(addt --assignee=dev -- "a gate pinged long ago")
db "UPDATE tasks SET status='blocked', need_type='approval', tier=2,
       need_asked_at=datetime('now','-10 days'), gate_pinged_at=datetime('now','-2 hours'),
       need_answered_at=datetime('now','-1 hour')
     WHERE id=${other};"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
! grep -q 'pinger-liveness canary tripped' "$SEND_LOG" \
  && [[ -z "$(db "SELECT value FROM task_prefs WHERE key='pinger_canary_alerted_at';")" ]] \
  && ok_t "C5 undeliverable gate inside its 24h back-off -> canary does not trip" \
  || bad_t "C5 canary tripped on a gate the batch is deliberately backing off" "$(cat "$SEND_LOG")"

# --- C6 (DIVE-7384): NEGATIVE CONTROL — same gate, stamp 26h old. The batch should
#     have re-tried and re-stamped by now; it did not, so it may be dead -> trip.
#     This is why the clause is a WINDOW, not `gate_renag_failed_at IS NULL`.
#     The throttle stamp is cleared so this arm grades the predicate alone, not C5's outcome.
db "UPDATE tasks SET gate_renag_failed_at=datetime('now','-26 hours') WHERE id=${g};"
db "DELETE FROM task_prefs WHERE key='pinger_canary_alerted_at';"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
grep -q $'^ops\t.*pinger-liveness canary tripped' "$SEND_LOG" \
  && ok_t "C6 NEGATIVE CONTROL: back-off stamp 26h old (not re-stamped) -> canary trips" \
  || bad_t "C6 canary blind to a dead batch when the only stale gate is undeliverable" "$(cat "$SEND_LOG")"

# --- C7-C9 (DIVE-8974, box report 1297): a tier-1 APPROVAL with a recommendation,
#     past 48h. The TTL never applies a human-class gate (DIVE-2235) and the re-nag
#     dropped every tier-1+recommendation gate at 48h, so after its last reminder
#     nobody reminded or stamped it and it tripped "batch looks dead" for ever.
#     These arms run a whole tick's gate passes (re-nag, TTL, stall) in a subshell
#     with the channel layer stubbed, so no real bot or pane is reached.
GATE_SEND_LOG="$TMP/gate_sends"
db "INSERT INTO agents_org (name, role, reports_to) VALUES ('main','coordinator',NULL),('dev',NULL,'main');"
t1_approval() {
  reset_all; : >"$GATE_SEND_LOG"
  local g; g=$(addt --assignee=dev -- "tier-1 approval, waiting 9 days")
  db "UPDATE tasks SET status='blocked', need_type='approval', tier=1, recommend='approve',
         ask='ship it?', created_by='dev', gate_filed_by='dev', routed_reviewer=NULL,
         need_asked_at=datetime('now','-9 days'), gate_pinged_at=datetime('now','-8 days')
       WHERE id=${g};"
  printf '%s' "$g"
}
one_tick() { # <paired seat or ''>: every seat unpaired except the named one
  ( PAIRED="$1"
    _task_agent_channel() { [[ -n "$PAIRED" && "$1" == "$PAIRED" ]]; }
    _task_chain_channel() { return 1; }
    _task_send_gate_owner() {
      printf '%s\n' "$3" >>"$GATE_SEND_LOG"
      if [[ -n "$PAIRED" ]]; then TASK_SEND_DELIVERED=1; _task_stamp_confirmed_delivery "$3"
      else TASK_SEND_DELIVERED=0; fi
      return 0
    }
    _hb_gate_renag_sweep; _hb_gate_ttl_sweep; _hb_stall_sweep ) >/dev/null 2>&1
}
fresh() { db "SELECT COUNT(*) FROM tasks WHERE id=$1 AND $2 >= datetime('now','-5 minutes');"; }

# C7: nobody paired (the box: the assignee has no bot, nor does its lead).
g=$(t1_approval); : >"$SEND_LOG"; : >"$DIGEST_SPOOL"
one_tick ""
! grep -q 'pinger-liveness canary tripped' "$SEND_LOG" \
  && [[ -z "$(db "SELECT value FROM task_prefs WHERE key='pinger_canary_alerted_at';")" ]] \
  && ok_t "C7 a tier-1 approval past 48h that nobody can reach does not trip the canary" \
  || bad_t "C7 [pinger-canary] TRIPPED on a tier-1 approval past 48h" "$(cat "$SEND_LOG")"
[[ "$(fresh "$g" gate_renag_failed_at)" == 1 ]] \
  && ok_t "C7 ...because the re-nag tried it and stamped the miss (gate_renag_failed_at = now)" \
  || bad_t "C7 the gate was neither re-nagged nor stamped" \
           "sends=$(tr '\n' ',' <"$GATE_SEND_LOG") row=$(db "SELECT gate_pinged_at||' / '||COALESCE(gate_renag_failed_at,'NULL') FROM tasks WHERE id=${g};")"

# C8: the lead's bot works -> the approval is actually REMINDED again, not just quiet.
g=$(t1_approval); : >"$SEND_LOG"; : >"$DIGEST_SPOOL"
one_tick main
[[ "$(fresh "$g" gate_pinged_at)" == 1 ]] && ! grep -q 'pinger-liveness canary tripped' "$SEND_LOG" \
  && ok_t "C8 a reachable lead gets the daily reminder for a tier-1 approval past 48h (gate_pinged_at = now)" \
  || bad_t "C8 tier-1 approval past 48h was not re-nagged" \
           "sends=$(tr '\n' ',' <"$GATE_SEND_LOG") row=$(db "SELECT gate_pinged_at FROM tasks WHERE id=${g};")"

# C9: NEGATIVE CONTROL — the miss stamp is 26h old and nothing re-stamped it: a dead
#     batch must still trip. Stall sweep only, so nothing in the tick can re-stamp.
g=$(t1_approval)
db "UPDATE tasks SET gate_renag_failed_at=datetime('now','-26 hours'), gate_renag_failed_via='main' WHERE id=${g};"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
grep -q $'^ops\t.*pinger-liveness canary tripped' "$SEND_LOG" \
  && ok_t "C9 NEGATIVE CONTROL: the same approval with a 26h-old, un-renewed miss stamp still trips" \
  || bad_t "C9 canary blind to a dead batch on a tier-1 approval" "$(cat "$SEND_LOG")"
db "DELETE FROM agents_org WHERE name IN ('main','dev');"

# --- C10-C13 (DIVE-9547, teal-fox report sig 83d39885e4ee): reminders switched OFF
#     with the documented lever (FIVEDIVE_GATE_RENAG=0) stop the batch on purpose,
#     so no back-off stamp renews and the gate re-enters the eligible set. The
#     canary paged "batch looks dead" every 6h for it (9 pages in 2 days).
#     Seed: an undeliverable gate whose 24h back-off stamp stopped renewing 3 days
#     ago, nothing pinged in 2 days, and a STALE throttle stamp so the arm also
#     proves the canary clears it rather than merely being throttled.
canary_off_seed() {
  reset_all
  local g; g=$(addt --assignee=dev -- "undeliverable gate, reminders switched off")
  db "UPDATE tasks SET status='blocked', need_type='manual', tier=2,
         need_asked_at=datetime('now','-10 days'), gate_pinged_at=datetime('now','-8 days'),
         gate_renag_failed_at=datetime('now','-3 days'), gate_renag_failed_via='filer'
       WHERE id=${g};"
  db "INSERT INTO task_prefs (key,value) VALUES ('pinger_canary_alerted_at', datetime('now','-7 hours'))
      ON CONFLICT(key) DO UPDATE SET value=excluded.value;"
  : >"$SEND_LOG"; : >"$DIGEST_SPOOL"
}
CANARY_ERR="$TMP/canary.err"

# C10: switch set -> no page, throttle stamp cleared, one skip line naming the lever.
canary_off_seed
( FIVEDIVE_GATE_RENAG=0; _hb_stall_sweep ) >/dev/null 2>"$CANARY_ERR"
! grep -q 'pinger-liveness canary tripped' "$SEND_LOG" \
  && ok_t "C10 FIVEDIVE_GATE_RENAG=0 + a stale eligible gate -> canary does not page" \
  || bad_t "C10 canary paged 'batch looks dead' while reminders are off on purpose" "$(cat "$SEND_LOG")"
[[ -z "$(db "SELECT value FROM task_prefs WHERE key='pinger_canary_alerted_at';")" ]] \
  && ok_t "C10 ...and pinger_canary_alerted_at is cleared" \
  || bad_t "C10 throttle stamp left in place" "$(db "SELECT value FROM task_prefs WHERE key='pinger_canary_alerted_at';")"
grep -q '\[pinger-canary\] skipped: gate reminders off (env: FIVEDIVE_GATE_RENAG=0)' "$CANARY_ERR" \
  && ! grep -q '\[pinger-canary\] TRIPPED' "$CANARY_ERR" \
  && ok_t "C10 ...and the skip is logged with its source" \
  || bad_t "C10 skip line missing" "$(grep pinger-canary "$CANARY_ERR")"

# C11: NEGATIVE CONTROL — the identical seed with the switch UNSET still trips: a
#      real dead batch on a box that never turned reminders off still pages.
canary_off_seed
( unset FIVEDIVE_GATE_RENAG; _hb_stall_sweep ) >/dev/null 2>"$CANARY_ERR"
grep -q $'^ops\t.*pinger-liveness canary tripped' "$SEND_LOG" \
  && grep -q '\[pinger-canary\] TRIPPED' "$CANARY_ERR" \
  && ok_t "C11 NEGATIVE CONTROL: same seed, switch unset -> canary still trips" \
  || bad_t "C11 canary blind to a dead batch with reminders on" "$(cat "$SEND_LOG")"

# C12/C13: `daily` mode. The batch re-tries an undeliverable gate only at the daily
#      slot under a strict 24h back-off, so a slot a few seconds early skips it to
#      the next slot and a live stamp reaches ~48h. 30h old must not trip; 50h old
#      (a missed second slot) must.
BOX_JSON="$(_box_config_path)"; cp "$BOX_JSON" "$TMP/box.json.orig"
jq '.gate_reminders="daily@9"' "$TMP/box.json.orig" >"$BOX_JSON"
canary_off_seed
db "UPDATE tasks SET gate_renag_failed_at=datetime('now','-30 hours') WHERE need_type='manual';"
( unset FIVEDIVE_GATE_RENAG; _hb_stall_sweep ) >/dev/null 2>"$CANARY_ERR"
! grep -q 'pinger-liveness canary tripped' "$SEND_LOG" \
  && ok_t "C12 daily mode: a 30h-old miss stamp (one slot skipped by the strict 24h back-off) -> no trip" \
  || bad_t "C12 canary false-tripped in daily mode on a live batch's 30h-old stamp" "$(cat "$SEND_LOG")"
canary_off_seed
db "UPDATE tasks SET gate_renag_failed_at=datetime('now','-50 hours') WHERE need_type='manual';"
( unset FIVEDIVE_GATE_RENAG; _hb_stall_sweep ) >/dev/null 2>"$CANARY_ERR"
grep -q $'^ops\t.*pinger-liveness canary tripped' "$SEND_LOG" \
  && ok_t "C13 NEGATIVE CONTROL: daily mode, 50h-old un-renewed stamp -> canary still trips" \
  || bad_t "C13 canary blind to a dead batch in daily mode" "$(cat "$SEND_LOG")"
cp "$TMP/box.json.orig" "$BOX_JSON"


# =============================================================================
# (d) DIVE-2122 — the alarm must MEASURE idleness, not infer it from a proxy
#
# in_progress==0 means "nobody used the task verb recently", not "nothing is
# happening". Measured 2026-07-26: the alarm fired while the fleet ran 257 commands
# in ten minutes and dev's last `task start` was 7.5 HOURS earlier. Fifth instance of
# the same false positive. These arms pin the direct session probe that now gates it.
# =============================================================================
# the otherwise-firing condition: one stranded todo, persisted well past the window
arm() { reset_all; local t; t=$(addt --assignee=dev -- "a stranded todo")
  db "INSERT INTO task_prefs (key,value) VALUES ('stall_first_seen_at', datetime('now','-60 minutes'));"
  : >"$SEND_LOG"; : >"$PROBE_LOG"; }
stallmsg() { grep -c 'fleet-stall' "$SEND_LOG"; }

# --- D1: THE FALSE POSITIVE. One agent actively working -> no alarm.
FLEET=$(mkfleet dev olivia); IDLE_MAP="dev:1"; arm
_hb_stall_sweep >/dev/null 2>&1
[[ "$(stallmsg)" == "0" ]] \
  && ok_t "D1 an ACTIVE agent session suppresses the alarm (in_progress is a proxy, the session is the artifact)" \
  || bad_t "D1 active fleet must not alarm" "$(cat "$SEND_LOG")"
[[ -z "$(db "SELECT value FROM task_prefs WHERE key='stall_first_seen_at';")" ]] \
  && ok_t "D1 the idle clock is RESET on observed activity (an 'idle 60m+' claim we just disproved is not carried forward)" \
  || bad_t "D1 clock must reset" "still $(db "SELECT value FROM task_prefs WHERE key='stall_first_seen_at';")"
[[ "$(wc -l <"$PROBE_LOG")" == "1" ]] \
  && ok_t "D1 the probe EARLY-EXITS on the first active agent (the common path costs one pane sample, not eleven)" \
  || bad_t "D1 early exit" "probed: $(tr '\n' ',' <"$PROBE_LOG")"

# --- D2: a genuinely idle fleet still alarms, and says what it measured.
FLEET=$(mkfleet dev olivia); IDLE_MAP=""; arm
_hb_stall_sweep >/dev/null 2>&1
[[ "$(stallmsg)" == "1" ]] \
  && ok_t "D2 a genuinely idle fleet STILL alarms (the fix must not silence the detector)" \
  || bad_t "D2 idle fleet must alarm" "$(cat "$SEND_LOG")"
grep -q 'probed 2 agent session(s): 2 idle' "$SEND_LOG" \
  && ok_t "D2 the alarm NAMES what it checked (an alert that will not name its measurement reads like one that measured nothing)" \
  || bad_t "D2 alarm must name its measurement" "$(cat "$SEND_LOG")"

# --- D3: BLOCKED is not idle. It is the actual root in two recorded recurrences.
FLEET=$(mkfleet dev olivia); IDLE_MAP="olivia:3"; arm
_hb_stall_sweep >/dev/null 2>&1
grep -q '1 BLOCKED (olivia)' "$SEND_LOG" \
  && ok_t "D3 a BLOCKED agent is counted and NAMED, not bucketed with idle (frozen dialog does not self-clear)" \
  || bad_t "D3 blocked must be named" "$(cat "$SEND_LOG")"

# --- D4: UNMEASURABLE is a THIRD state. An uncapturable pane did not prove idleness.
FLEET=$(mkfleet dev olivia); IDLE_MAP="olivia:2"; arm
_hb_stall_sweep >/dev/null 2>&1
grep -q 'UNMEASURABLE' "$SEND_LOG" && grep -q 'did not prove those idle' "$SEND_LOG" \
  && ok_t "D4 an uncapturable pane reads UNMEASURABLE, never idle" \
  || bad_t "D4 unmeasurable must not fold into idle" "$(cat "$SEND_LOG")"
grep -q ': 1 idle' "$SEND_LOG" \
  && ok_t "D4 ...and the idle COUNT excludes it (1 of 2, not 2 of 2)" \
  || bad_t "D4 idle count must exclude the unmeasurable one" "$(cat "$SEND_LOG")"

# --- D5: probe unavailable must still alarm, and must say the idleness is UNVERIFIED.
# Fail-loud, not fail-silent: an unmeasurable probe cannot bless OR suppress.
FLEET='{"agents":{}}'; IDLE_MAP=""; arm
_hb_stall_sweep >/dev/null 2>&1
[[ "$(stallmsg)" == "1" ]] && grep -q 'UNVERIFIED' "$SEND_LOG" \
  && ok_t "D5 an unavailable probe still alarms and marks the idleness UNVERIFIED (never a silent pass)" \
  || bad_t "D5 unavailable probe" "$(cat "$SEND_LOG")"

# --- D6: a DELIVERED maker->verifier row is not 'stranded'. It is awaiting a grade,
# it is on gap#2's clock already, and three of them padded the 2026-07-26 count.
FLEET=$(mkfleet dev); IDLE_MAP=""
reset_all
d=$(addt --assignee=dev --verifier=olivia -- "delivered, awaiting the grade")
( cmd_task_done "$d" --result="closed in fixture setup (DIVE-2773: a first close must carry a reason)" ) >/dev/null 2>&1
db "INSERT INTO task_prefs (key,value) VALUES ('stall_first_seen_at', datetime('now','-60 minutes'));"
: >"$SEND_LOG"; : >"$PROBE_LOG"
_hb_stall_sweep >/dev/null 2>&1
[[ "$(stallmsg)" == "0" ]] \
  && ok_t "D6 a delivered-awaiting-verifier row is NOT stranded actionable work (status=todo assigned to the VERIFIER)" \
  || bad_t "D6 delivered row must not count as stranded" "$(cat "$SEND_LOG")"
[[ "$(db "SELECT status||'/'||assignee FROM tasks WHERE id=${d};")" == "todo/olivia" ]] \
  && ok_t "D6 ...and that row really is the todo/verifier shape the alarm used to miscount" \
  || bad_t "D6 fixture shape" "got $(db "SELECT status||'/'||assignee FROM tasks WHERE id=${d};")"


# =============================================================================
# (e) DIVE-3483 — A ROW STRANDED ON A **BUSY** SEAT.
#
# The arm exists because both pre-existing rails take IDLENESS as a precondition
# (the supervisor needs the SEAT idle, (b) needs the whole FLEET idle), so the one
# shape neither can see is a live seat holding a row it never chooses. Every arm
# below therefore keeps a seat ACTIVE — an in_progress row for the same assignee —
# because a fixture with an idle seat would pass against the old code too and
# grade nothing.
# =============================================================================
# DIVE-4826: reads the batch spool, not the send log. Column 2 is the class, so
# this cannot be satisfied by some other rail's text that happens to say "Stranded".
strandmsg() { local n; n=$(grep -c $'\tstranded-row\t' "$DIGEST_SPOOL" 2>/dev/null); printf '%s' "${n:-0}"; }
strandtxt() { grep $'\tstranded-row\t' "$DIGEST_SPOOL" 2>/dev/null | head -1; }
# The rail must produce NO live turn — that is the whole change. Asserted once
# here and re-asserted at the arm that proves the notice still exists (E1).
strandlive() { local n; n=$(grep -c 'Stranded' "$SEND_LOG" 2>/dev/null); printf '%s' "${n:-0}"; }

# --- E1: todo, past the window, on a seat that is demonstrably ACTIVE -> surfaced
reset_all
e=$(addt --assignee=dev -- "stranded row")
ebusy=$(addt --assignee=dev -- "what dev is actually doing")
db "UPDATE tasks SET status='in_progress' WHERE id=${ebusy};"
db "UPDATE tasks SET created_at=datetime('now','-${_HB_STRANDED_HOURS} hours','-1 hour') WHERE id=${e};"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
[[ "$(strandmsg)" -ge 1 ]] \
  && ok_t "E1 a row stranded past the window on an ACTIVE seat is surfaced (the shape both old rails miss)" \
  || bad_t "E1 stranded row not surfaced" "spool=[$(cat "$DIGEST_SPOOL" 2>/dev/null)]"
[[ "$(strandlive)" == "0" ]] \
  && ok_t "E1 ...and it is BATCHED, not typed into a live seat turn (DIVE-4826)" \
  || bad_t "E1 the stranded notice is still a live send" "$(cat "$SEND_LOG")"
[[ "$(db "SELECT COALESCE(stranded_pinged_at,'NULL') FROM tasks WHERE id=${e};")" != "NULL" ]] \
  && ok_t "E1 ...and the per-row stamp is set" || bad_t "E1 stamp not set" ""

# --- E2: it NAMES THE LANE — the active row and the seat's other load. Without
#     this the reader has to re-investigate, which is the cost the row was filed over.
grep -q 'ACTIVE on' <<<"$(strandtxt)" \
  && ok_t "E2 the alert names what the seat is actively doing" \
  || bad_t "E2 lane not named" "$(strandtxt)"
grep -q 'LANE problem' <<<"$(strandtxt)" \
  && ok_t "E2 ...and says it is a lane problem, not a priority problem" \
  || bad_t "E2 remedy not named" "$(strandtxt)"

# --- E3: THROTTLE. This is the whole design — naive surfacing emits thousands of
#     pings, gets muted, and recreates the silent-monitoring defect of DIVE-3460.
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
[[ "$(strandmsg)" == "0" ]] \
  && ok_t "E3 THROTTLE: a second sweep does not re-ping the same row (once per row, not once per sweep)" \
  || bad_t "E3 re-pinged" "$(cat "$SEND_LOG")"

# --- E4: under the window -> silent. Proves the arm can produce a NEGATIVE at all,
#     so E1 is evidence of a working predicate rather than an unconditional send.
reset_all
f=$(addt --assignee=dev -- "young row")
fbusy=$(addt --assignee=dev -- "seat is busy")
db "UPDATE tasks SET status='in_progress' WHERE id=${fbusy};"
db "UPDATE tasks SET created_at=datetime('now','-1 hour') WHERE id=${f};"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
[[ "$(strandmsg)" == "0" ]] \
  && ok_t "E4 a row inside the window is NOT surfaced (the instrument can return a negative)" \
  || bad_t "E4 young row surfaced" "$(cat "$SEND_LOG")"

# --- E5: a RECURRING instance is (a2)'s row, not this arm's. Two rails announcing
#     one row is how a monitor earns its mute.
reset_all
g=$(addt --assignee=dev -- "recurring instance")
gbusy=$(addt --assignee=dev -- "seat is busy")
db "UPDATE tasks SET status='in_progress' WHERE id=${gbusy};"
db "UPDATE tasks SET created_at=datetime('now','-${_HB_STRANDED_HOURS} hours','-1 hour'),
                     from_template_id=${gbusy} WHERE id=${g};"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
[[ "$(strandmsg)" == "0" ]] \
  && ok_t "E5 a recurring instance is left to the (a2) rail, not double-announced here" \
  || bad_t "E5 recurring instance double-announced" "$(cat "$SEND_LOG")"

# --- E6: a delivery awaiting its verifier is gap#2's row, not this arm's.
reset_all
h=$(addt --assignee=dev --verifier=olivia -- "delivered, awaiting grade")
( cmd_task_done "$h" --result="closed in fixture setup" ) >/dev/null 2>&1
db "UPDATE tasks SET created_at=datetime('now','-${_HB_STRANDED_HOURS} hours','-1 hour'),
                     handoff_stale_pinged_at=datetime('now') WHERE id=${h};"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
[[ "$(strandmsg)" == "0" ]] \
  && ok_t "E6 a maker->verifier delivery is left to gap#2, not double-announced here" \
  || bad_t "E6 delivery double-announced" "$(cat "$SEND_LOG")"

# --- E7: waiting on a HUMAN is not stranded — the remedy is not the seat's, and
#     nagging the seat about it is the DIVE-2196 harm.
reset_all
i=$(addt --assignee=dev -- "blocked on a human gate")
ibusy=$(addt --assignee=dev -- "seat is busy")
db "UPDATE tasks SET status='in_progress' WHERE id=${ibusy};"
db "UPDATE tasks SET created_at=datetime('now','-${_HB_STRANDED_HOURS} hours','-1 hour'),
                     need_type='approval', need_answered_at=NULL WHERE id=${i};"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
[[ "$(strandmsg)" == "0" ]] \
  && ok_t "E7 a row with an unanswered human gate is NOT surfaced as stranded" \
  || bad_t "E7 gated row surfaced" "$(cat "$SEND_LOG")"

# --- E8: a PARKED row is a deliberate quiet wait, not a stall.
reset_all
j=$(addt --assignee=dev -- "parked on purpose")
jbusy=$(addt --assignee=dev -- "seat is busy")
db "UPDATE tasks SET status='in_progress' WHERE id=${jbusy};"
db "UPDATE tasks SET created_at=datetime('now','-${_HB_STRANDED_HOURS} hours','-1 hour'),
                     parked_at=datetime('now') WHERE id=${j};"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
[[ "$(strandmsg)" == "0" ]] \
  && ok_t "E8 a parked row is a deliberate wait, not a stall" \
  || bad_t "E8 parked row surfaced" "$(cat "$SEND_LOG")"

# --- E9: THE REGRESSION THIS ARM WAS FILED FOR, end to end. A row DROPPED after
#     one start (first_started_at set, started_at NULL) on a seat that is alive and
#     working elsewhere. That is DIVE-3330's exact shape: it sat 3 days while every
#     rail read healthy. Measured from the DROP, not from creation.
reset_all
k=$(addt --assignee=codex -- "started once, dropped, never resumed")
kbusy=$(addt --assignee=codex -- "codex is alive and doing other work")
db "UPDATE tasks SET status='in_progress' WHERE id=${kbusy};"
db "UPDATE tasks SET created_at=datetime('now','-9 days'),
                     first_started_at=datetime('now','-${_HB_STRANDED_HOURS} hours','-1 hour'),
                     started_at=NULL WHERE id=${k};"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
[[ "$(strandmsg)" -ge 1 ]] \
  && ok_t "E9 REGRESSION (DIVE-3330 shape): a dropped row on a live, busy seat is surfaced" \
  || bad_t "E9 dropped row not surfaced" "$(cat "$SEND_LOG")"

# --- E10: and the drop clock is the one that governs — a row dropped RECENTLY is
#     silent even though it was CREATED long ago. Without this, E9 would also pass
#     on a naive created_at-only predicate.
reset_all
l=$(addt --assignee=codex -- "old row, restarted recently")
lbusy=$(addt --assignee=codex -- "codex is busy")
db "UPDATE tasks SET status='in_progress' WHERE id=${lbusy};"
db "UPDATE tasks SET created_at=datetime('now','-9 days'),
                     first_started_at=datetime('now','-1 hour'), started_at=NULL WHERE id=${l};"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
[[ "$(strandmsg)" == "0" ]] \
  && ok_t "E10 the DROP clock governs, not created_at (a 9-day-old row touched an hour ago is silent)" \
  || bad_t "E10 stale created_at drove the alert" "$(cat "$SEND_LOG")"

# =============================================================================
# E11-E14 (ops, 2026-08-19) — THE ALARM'S SENTENCE MUST NOT ASSERT MORE THAN ITS
# QUERY MEASURED. Precision audit over every firing in the board's history: 6
# post-backfill pings, 0 of them the shape the arm exists to detect. Three
# separate over-claims, each graded below with a POSITIVE CONTROL, because
# "the clause is gone" and "the clause is conditional" pass identically
# otherwise and only one of them is the fix.
# =============================================================================

# --- E11: SELF-COUNT. The stranded row is itself todo, so an unfiltered COUNT()
#     on the seat returns 1 and the sentence called it "1 OTHER todo row" — the
#     alarm offering the row as evidence of its own lane congestion. Measured on
#     DIVE-3375 (olivia): it was the ONLY support the verdict had.
reset_all
m=$(addt --assignee=dev -- "stranded, and the seat's only todo")
mbusy=$(addt --assignee=dev -- "seat is busy")
db "UPDATE tasks SET status='in_progress' WHERE id=${mbusy};"
db "UPDATE tasks SET created_at=datetime('now','-${_HB_STRANDED_HOURS} hours','-1 hour') WHERE id=${m};"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
[[ "$(strandmsg)" -ge 1 ]] && ! grep -q 'other todo row' <<<"$(strandtxt)" \
  && ok_t "E11 a seat whose ONLY todo row is the stranded one claims no OTHER load" \
  || bad_t "E11 the row was counted as its own lane evidence" "$(strandtxt)"

# --- E11b: POSITIVE CONTROL for E11. Real other load must still be reported, or
#     E11 would pass just as well against a deleted clause.
reset_all
n=$(addt --assignee=dev -- "stranded row")
nbusy=$(addt --assignee=dev -- "seat is busy")
nother=$(addt --assignee=dev -- "genuine second todo on the same seat")
db "UPDATE tasks SET status='in_progress' WHERE id=${nbusy};"
db "UPDATE tasks SET created_at=datetime('now','-${_HB_STRANDED_HOURS} hours','-1 hour') WHERE id=${n};"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
grep -q 'holds 1 other todo row' <<<"$(strandtxt)" \
  && ok_t "E11b POSITIVE CONTROL: genuine other load is still counted, and counted correctly" \
  || bad_t "E11b real lane load went unreported" "$(strandtxt)"

# --- E12: "WITHOUT BEING STARTED" IS FALSE FOR HALF THE POPULATION. E9 selects a
#     started-then-dropped row on purpose and dates it from the DROP, so the fixed
#     sentence contradicted the arm's own predicate. 4 of the 6 post-backfill
#     firings hit rows already started — one 5 days before its "never started"
#     ping. It fails expensively: "untouched" is what makes a reader reach for
#     cancel. (DIVE-2207, one field over.)
reset_all
o=$(addt --assignee=codex -- "started once, dropped, never resumed")
obusy=$(addt --assignee=codex -- "codex is busy elsewhere")
db "UPDATE tasks SET status='in_progress' WHERE id=${obusy};"
db "UPDATE tasks SET created_at=datetime('now','-9 days'),
                     first_started_at=datetime('now','-${_HB_STRANDED_HOURS} hours','-1 hour'),
                     started_at=NULL WHERE id=${o};"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
[[ "$(strandmsg)" -ge 1 ]] && ! grep -q 'without ever being started' <<<"$(strandtxt)" \
  && grep -q 'was started' <<<"$(strandtxt)" \
  && ok_t "E12 a DROPPED row is described as started-and-not-moved, not as never-started" \
  || bad_t "E12 a started row was announced as never started" "$(strandtxt)"

# --- E12b: POSITIVE CONTROL for E12 — the genuinely untouched row must still say so.
reset_all
q=$(addt --assignee=codex -- "never touched at all")
qbusy=$(addt --assignee=codex -- "codex is busy elsewhere")
db "UPDATE tasks SET status='in_progress' WHERE id=${qbusy};"
db "UPDATE tasks SET created_at=datetime('now','-${_HB_STRANDED_HOURS} hours','-1 hour'),
                     first_started_at=NULL WHERE id=${q};"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
grep -q 'without ever being started' <<<"$(strandtxt)" \
  && ok_t "E12b POSITIVE CONTROL: a never-started row is still called never-started" \
  || bad_t "E12b never-started row mis-described" "$(strandtxt)"

# --- E13: WITHHOLD A VERDICT THAT WAS NOT MEASURED. sbusy and sload are the only
#     evidence behind "LANE problem, not a priority problem". With both empty the
#     clause is a guess — and it was the clause that prescribed reassign-or-cancel
#     on DIVE-3375, a row that started 17s later exactly as its body said it would.
reset_all
r=$(addt --assignee=quinn -- "stranded on a seat with no other load and nothing in flight")
db "UPDATE tasks SET created_at=datetime('now','-${_HB_STRANDED_HOURS} hours','-1 hour') WHERE id=${r};"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
[[ "$(strandmsg)" -ge 1 ]] && ! grep -q 'LANE problem, not a priority problem' <<<"$(strandtxt)" \
  && grep -q 'READ THE ROW' <<<"$(strandtxt)" \
  && ok_t "E13 with neither lane signal present the verdict is withheld, not asserted" \
  || bad_t "E13 asserted a lane cause it did not measure" "$(strandtxt)"

# --- E13b: POSITIVE CONTROL for E13 — with real evidence the verdict still fires.
#     E2 covers the busy-seat half; this covers load-without-an-in-progress-row.
reset_all
u=$(addt --assignee=quinn -- "stranded row")
uother=$(addt --assignee=quinn -- "genuine second todo, seat has nothing in flight")
db "UPDATE tasks SET created_at=datetime('now','-${_HB_STRANDED_HOURS} hours','-1 hour') WHERE id=${u};"
: >"$SEND_LOG"; : >"$DIGEST_SPOOL"
_hb_stall_sweep >/dev/null 2>&1
grep -q 'LANE problem, not a priority problem' <<<"$(strandtxt)" \
  && ok_t "E13b POSITIVE CONTROL: measured load alone still earns the lane verdict" \
  || bad_t "E13b withheld a verdict it had evidence for" "$(strandtxt)"

# --- E14: the remedy list offers the THIRD branch. Both original branches are
#     wrong for a row waiting on a date or an event, in opposite directions:
#     reassign re-strands it on the next seat, cancel destroys live work. Measured
#     three times in two days (DIVE-3429 started 9s after its ping, DIVE-3375 17s,
#     DIVE-2037 was event-blocked) — every one a wait written only in the body.
grep -q 'task park --wake=' <<<"$(strandtxt)" \
  && ok_t "E14 the remedy names the park verb, so a body-only wait has a structured fix" \
  || bad_t "E14 remedy still offers only reassign-or-cancel" "$(strandtxt)"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
