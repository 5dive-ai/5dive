#!/usr/bin/env bash
# DIVE-1490: +1h then 24h receipt-backed, button-bearing batched gate re-nags.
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
TMP=$(mktemp -d /tmp/gate-renag.XXXXXX)

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh cmd_task.sh cmd_org.sh cmd_agent.sh cmd_heartbeat.sh; do
  source "$SRC/$f"
done
set +e
STATE_DIR="$TMP"; TASKS_DIR="$TMP/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"
mkdir -p "$TASKS_DIR"
tasks_db_init; _tasks_db_migrate
db "INSERT INTO agents_org (name,reports_to,role) VALUES ('main',NULL,'coordinator'),('dev','main',NULL);"

SEND_LOG="$TMP/sends"; : >"$SEND_LOG"
CHANNEL_LOG="$TMP/channels"; : >"$CHANNEL_LOG"
LAST_TEXT="$TMP/text"; LAST_MARKUP="$TMP/markup"
FAIL_SEND=0
_task_agent_channel() {
  printf '%s\n' "$1" >>"$CHANNEL_LOG"
  TASK_CH_TYPE=claude TASK_CH_TOKEN=x TASK_CH_ACCESS=/dev/null
  return 0
}
_task_send_owner() {
  local text="$1" markup="$2" ids="$3"
  printf '%s\n' "$ids" >>"$SEND_LOG"
  printf '%s' "$text" >"$LAST_TEXT"; printf '%s' "$markup" >"$LAST_MARKUP"
  TASK_SEND_MESSAGE_IDS="901"
  if [[ "$FAIL_SEND" == "1" ]]; then TASK_SEND_DELIVERED=0; return 0; fi
  TASK_SEND_DELIVERED=1
  db "UPDATE tasks SET gate_pinged_at=datetime('now') WHERE id IN (${ids});"
}
audit_log() { :; }
_hb_log() { :; }

# DIVE-2587 — the agent rail. `cmd_send` is REAL in this harness (cmd_agent.sh is
# sourced above), so an unstubbed rail would try to inject into live tmux panes
# from a unit test. Stubbed to a log + a settable rc, which is also what lets the
# fallback arm drive a failing rail deterministically.
AGENT_SEND_LOG="$TMP/agent_sends"; : >"$AGENT_SEND_LOG"
LAST_AGENT_TEXT="$TMP/agent_text"; : >"$LAST_AGENT_TEXT"
FAIL_AGENT_SEND=0
cmd_send() {
  local to="$1" a msg=""; shift
  for a in "$@"; do [[ "$a" == --message=* ]] && msg="${a#--message=}"; done
  printf '%s\n' "$to" >>"$AGENT_SEND_LOG"
  printf '%s' "$msg" >"$LAST_AGENT_TEXT"
  return "$FAIL_AGENT_SEND"
}
DELIV_LOG="$TMP/deliv"; : >"$DELIV_LOG"
_task_gate_delivery_log() { printf '%s|%s|%s\n' "$1" "$2" "$3" >>"$DELIV_LOG"; return 0; }

PASS=0; FAIL=0
ok_t() { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
nsends() { grep -c . "$SEND_LOG"; }
pinged() { db "SELECT CASE WHEN gate_pinged_at IS NULL THEN 'NULL' ELSE 'SET' END FROM tasks WHERE id=$1;"; }
nagent() { grep -c . "$AGENT_SEND_LOG"; }
reset() { db "DELETE FROM tasks;"; : >"$SEND_LOG"; : >"$CHANNEL_LOG"; : >"$LAST_TEXT"; : >"$LAST_MARKUP"; FAIL_SEND=0
          : >"$AGENT_SEND_LOG"; : >"$LAST_AGENT_TEXT"; : >"$DELIV_LOG"; FAIL_AGENT_SEND=0; }
mk_gate() { # ident tier type asked_modifier ping_modifier options recommend routed
  local ping="NULL"; [[ "$5" != "NULL" ]] && ping="datetime('now','$5')"
  local routed="NULL"; [[ -n "${8:-}" ]] && routed="$(sqlq "$8")"
  db "INSERT INTO tasks (ident,title,priority,assignee,created_by,kind,status,need_type,tier,ask,need_options,recommend,need_asked_at,gate_pinged_at,routed_reviewer)
      VALUES ($(sqlq "$1"),'gate','high','dev','dev','standard','blocked',$(sqlq "$3"),$2,'choose now',$(sqlq "$6"),$(sqlq "$7"),datetime('now','$4'),${ping},${routed});
      SELECT last_insert_rowid();"
}

# Before one hour: never re-ping.
reset
early=$(mk_gate DIVE-10 2 decision '-30 minutes' '-29 minutes' 'A|B' A '')
_hb_gate_renag_sweep
[[ "$(nsends)" == "0" && "$(pinged "$early")" == "SET" ]] \
  && ok_t "no re-ping before +1h" || bad_t "early gate was re-pinged" "sends=$(nsends)"

# Two gates past +1h collapse into ONE message with working button rows.
reset
g1=$(mk_gate DIVE-11 2 decision '-2 hours' '-119 minutes' 'A|B' A '')
g2=$(mk_gate DIVE-12 2 approval '-2 hours' '-119 minutes' '' approved '')
_hb_gate_renag_sweep
rows=$(jq '.inline_keyboard | length' "$LAST_MARKUP" 2>/dev/null)
grep -q "tna:${g1}:0" "$LAST_MARKUP"; has_d=$?
approval_cb=$(jq -r --arg p "tna:${g2}:approved:" '[.inline_keyboard[][] | .callback_data | select(startswith($p))][0] // empty' "$LAST_MARKUP")
approval_nonce=${approval_cb##*:}
stored=$(db "SELECT COALESCE(human_nonce_hash,'') FROM tasks WHERE id=${g2};")
[[ "$(nsends)" == "1" && "$rows" -ge 2 && "$has_d" == "0" && -n "$approval_nonce" && "$stored" == "$(_human_nonce_sha "$approval_nonce")" ]] \
  && ok_t "two +1h gates -> ONE batch with valid per-gate tap buttons" \
  || bad_t "batched buttons invalid" "sends=$(nsends) rows=$rows decision=$has_d approval=$approval_cb"
[[ "$(pinged "$g1")" == "SET" && "$(pinged "$g2")" == "SET" ]] \
  && ok_t "confirmed batch stamps both delivery receipts" || bad_t "batch receipt missing"

# DIVE-2356: the re-nag mint is "hard-human TYPE **or** tier>=2", so g1 — a tier-2
# DECISION, which minted nothing before — now gets a hash rotated in on a confirmed
# send. This sweep is the rescue path for the 43 tier-2 decision gates measured
# nonce-less in DIVE-2355: they acquire evidence on their next reminder instead of
# waiting to be re-filed. Asserts the STORED HASH only, not a button.
#
# DIVE-2269: the reason that USED to be given here — "the decision keyboard carries
# no nonce, telegram-pi's TNA_RE is greedy and would swallow it" — is spent twice
# over. DIVE-2233 put the nonce on decision buttons too, and DIVE-2374 brought
# telegram-pi/telegram-opencode to the tolerant regex (pinned empty by S12e in
# tests/gate_t2_nonce_proof_unit.sh). So this arm is now weaker than it could be,
# not blocked from being stronger: pairing g1's decision callback_data to the stored
# hash the way the APPROVAL arm above does is a live option, deliberately NOT taken
# in this comment-only change because it was not re-derived here. What DIVE-2356
# owns is the stored hash, and that is what this asserts.
[[ "$(db "SELECT COALESCE(human_nonce_hash,'') FROM tasks WHERE id=${g1};")" =~ ^[0-9a-f]{64}$ ]] \
  && ok_t "tier-2 DECISION gate gets a nonce rotated in by the re-nag (DIVE-2356)" \
  || bad_t "tier-2 decision re-nag mint" "hash='$(db "SELECT COALESCE(human_nonce_hash,'') FROM tasks WHERE id=${g1};")'"
# (The tier-1 ANCHOR for this lives at the END of the file: it needs its own
# `reset`, and resetting here would pull the gates out from under the +24h
# throttle assertions that follow.)

# Immediate second tick is idempotent; then a 24h-old reminder stamp re-arms.
: >"$SEND_LOG"
_hb_gate_renag_sweep
[[ "$(nsends)" == "0" ]] && ok_t "no duplicate before 24h" || bad_t "immediate duplicate" "sends=$(nsends)"
db "UPDATE tasks SET need_asked_at=datetime('now','-3 days'), gate_pinged_at=datetime('now','-25 hours');"
_hb_gate_renag_sweep
[[ "$(nsends)" == "1" ]] && ok_t "subsequent reminder fires after 24h" || bad_t "24h reminder missing" "sends=$(nsends)"

# T1 reminder resolves to the org lead's channel. DIVE-2587 moved the DEFAULT for
# an on-chart reviewer onto the agent rail, so this arm now pins the human-channel
# lane explicitly — the routing it grades (which channel a T1 falls back to) is
# still live and is exactly what the rail's fallback and backstop land on.
reset
t1=$(mk_gate DIVE-13 1 decision '-2 hours' '-119 minutes' 'yes|no' yes main)
FIVEDIVE_GATE_RENAG_AGENT_RAIL=0 _hb_gate_renag_sweep
[[ "$(nsends)" == "1" && "$(tail -1 "$CHANNEL_LOG")" == "main" && "$(pinged "$t1")" == "SET" ]] \
  && ok_t "T1 re-nag routes to org lead" \
  || bad_t "T1 route wrong" "sends=$(nsends) channels=$(tr '\n' ',' <"$CHANNEL_LOG")"

# An unconfirmed transport never advances the throttle or rotates the nonce.
reset
bad=$(mk_gate DIVE-14 2 approval '-2 hours' NULL '' approved '')
oldhash=$(db "SELECT COALESCE(human_nonce_hash,'') FROM tasks WHERE id=${bad};")
FAIL_SEND=1 _hb_gate_renag_sweep
newhash=$(db "SELECT COALESCE(human_nonce_hash,'') FROM tasks WHERE id=${bad};")
[[ "$(pinged "$bad")" == "NULL" && "$newhash" == "$oldhash" ]] \
  && ok_t "failed re-nag leaves receipt and nonce unchanged for retry" \
  || bad_t "failed re-nag mutated delivery state" "pinged=$(pinged "$bad") old=$oldhash new=$newhash"

# DIVE-2356 ANCHOR (last, because it needs its own `reset`): a tier-1 decision must
# NOT acquire a nonce — the widened condition is tier>=2, not "every decision".
# Green on BOTH the fixed and unfixed tree; red here means the mint over-widened
# and tier-1 gates started dragging human-gate machinery around.
# DIVE-2587 pins the human lane here ON PURPOSE: the mint lives in
# _hb_gate_renag_batch, so letting this gate take the agent rail would make the
# anchor pass because the mint never RAN — a vacuous green on the exact assertion
# that exists to catch an over-widened mint.
reset
t1d=$(mk_gate DIVE-14 1 decision '-2 hours' '-119 minutes' 'A|B' A '')
FIVEDIVE_GATE_RENAG_AGENT_RAIL=0 _hb_gate_renag_sweep
[[ -z "$(db "SELECT COALESCE(human_nonce_hash,'') FROM tasks WHERE id=${t1d};")" ]] \
  && ok_t "anchor: tier-1 decision gets NO nonce from the re-nag (DIVE-2356)" \
  || bad_t "anchor: tier-1 decision re-nag mint (DIVE-2356)" "over-widened — got a hash"

# ─────────────────────────────────────────────────────────────────────────────
# DIVE-2587 — the re-nag is what converts a correctly lead-routed gate back into
# a human push. Measured on the prod board: the file-time routed rail leaves
# gate_pinged_at NULL and hands off over `5dive agent send`; every T1 gate that
# reached the human that day was stamped at a heartbeat tick with a matching
# `[gate-renag] delivered <row> via <lead>` line. Routing was already correct —
# the lead's PAIRED CHANNEL is the human's phone, so this sweep undid it.
reset
a1=$(mk_gate DIVE-15 1 approval '-2 hours' '-119 minutes' '' approved main)
_hb_gate_renag_sweep
[[ "$(nagent)" == "1" && "$(tail -1 "$AGENT_SEND_LOG")" == "main" \
   && "$(nsends)" == "0" && "$(pinged "$a1")" == "SET" ]] \
  && ok_t "DIVE-2587: an agent-routed T1 re-nag takes the agent rail, no human send" \
  || bad_t "DIVE-2587: agent-routed T1 re-nag still pushed to the human" \
           "agent=$(nagent) human=$(nsends) pinged=$(pinged "$a1")"

# The assertion above passes on an EMPTY message. A reminder the lead cannot act
# on is a buzz, not a handoff — so grade the payload, not just the destination.
grep -q 'DIVE-15' "$LAST_AGENT_TEXT" \
  && ok_t "DIVE-2587: the agent-rail reminder names the gate" \
  || bad_t "DIVE-2587: agent-rail reminder does not name the gate" "text=$(cat "$LAST_AGENT_TEXT")"

# gate_pinged_at is the throttle as well as the receipt. An unstamped agent-rail
# send would re-fire on EVERY tick — trading the human's phone for the lead's
# terminal at 5-minute cadence. Non-differential BY DESIGN: this grades a risk
# that only EXISTS on the fixed tree, so it is paired with a liveness arm below
# rather than with a red on origin/main.
: >"$AGENT_SEND_LOG"; : >"$SEND_LOG"
_hb_gate_renag_sweep
[[ "$(nagent)" == "0" && "$(nsends)" == "0" ]] \
  && ok_t "DIVE-2587: the agent-rail send stamps the receipt, so the next tick is quiet" \
  || bad_t "DIVE-2587: agent rail re-fired on the next tick" "agent=$(nagent) human=$(nsends)"

# LIVENESS for the arm above — "quiet" must mean throttled, not wedged. Drop the
# receipt and the same sweep fires again, so the zero above is the stamp's doing.
db "UPDATE tasks SET gate_pinged_at=NULL WHERE id=${a1};"
_hb_gate_renag_sweep
[[ "$(nagent)" == "1" ]] \
  && ok_t "DIVE-2587: clearing the receipt re-arms the rail (the quiet tick was throttled, not dead)" \
  || bad_t "DIVE-2587: rail did not re-fire after the receipt was cleared" "agent=$(nagent)"

# A rail that cannot deliver hands its rows BACK to the human channel. This is
# the property that makes the change quieting rather than silencing.
reset
a2=$(mk_gate DIVE-16 1 approval '-2 hours' '-119 minutes' '' approved main)
FAIL_AGENT_SEND=1 _hb_gate_renag_sweep
[[ "$(nagent)" == "1" && "$(nsends)" == "1" && "$(tail -1 "$CHANNEL_LOG")" == "main" \
   && "$(pinged "$a2")" == "SET" ]] \
  && ok_t "DIVE-2587: a failed agent rail falls back to the human channel — never dropped" \
  || bad_t "DIVE-2587: failed agent rail dropped the gate" \
           "agent=$(nagent) human=$(nsends) pinged=$(pinged "$a2")"

# The backstop: in-band nagging that has not worked for a day stops being quiet.
reset
a3=$(mk_gate DIVE-17 1 approval '-30 hours' '-25 hours' '' approved main)
_hb_gate_renag_sweep
[[ "$(nagent)" == "0" && "$(nsends)" == "1" ]] \
  && ok_t "DIVE-2587: past the 24h backstop the gate reaches the human again" \
  || bad_t "DIVE-2587: backstop did not surface a day-old lead-routed gate" \
           "agent=$(nagent) human=$(nsends)"

# One reviewer, one fresh gate and one stale one: the age split must send BOTH,
# on their own rails. A split that loses a row is the failure this arm exists for.
reset
m1=$(mk_gate DIVE-18 1 approval '-2 hours' '-119 minutes' '' approved main)
m2=$(mk_gate DIVE-19 1 approval '-30 hours' '-25 hours' '' approved main)
_hb_gate_renag_sweep
[[ "$(nagent)" == "1" && "$(nsends)" == "1" \
   && "$(pinged "$m1")" == "SET" && "$(pinged "$m2")" == "SET" ]] \
  && ok_t "DIVE-2587: a mixed-age batch splits across both rails, losing neither" \
  || bad_t "DIVE-2587: mixed-age batch lost a row" \
           "agent=$(nagent) human=$(nsends) fresh=$(pinged "$m1") stale=$(pinged "$m2")"

# Only an agent has a terminal to read the rail in. A reviewer who is not on the
# org chart keeps the human channel.
reset
n1=$(mk_gate DIVE-20 1 approval '-2 hours' '-119 minutes' '' approved ghost)
_hb_gate_renag_sweep
[[ "$(nagent)" == "0" && "$(nsends)" == "1" && "$(tail -1 "$CHANNEL_LOG")" == "ghost" ]] \
  && ok_t "DIVE-2587: an off-chart reviewer is not an agent — human channel kept" \
  || bad_t "DIVE-2587: off-chart reviewer took the agent rail" \
           "agent=$(nagent) human=$(nsends)"

# Off-switch restores the pre-2587 behaviour exactly (and is what the two arms
# above pin, so it must be load-bearing rather than decorative).
reset
o1=$(mk_gate DIVE-21 1 approval '-2 hours' '-119 minutes' '' approved main)
FIVEDIVE_GATE_RENAG_AGENT_RAIL=0 _hb_gate_renag_sweep
[[ "$(nagent)" == "0" && "$(nsends)" == "1" ]] \
  && ok_t "DIVE-2587: FIVEDIVE_GATE_RENAG_AGENT_RAIL=0 restores the human ping" \
  || bad_t "DIVE-2587: off-switch did not restore the human ping" \
           "agent=$(nagent) human=$(nsends)"

# ANCHOR — the T2 human floor is NOT what is being changed. A tier-2 gate goes to
# the paired human whatever its filer's org position; this arm is green on both
# trees and reds only if the rail ever widened past tier 1.
reset
z1=$(mk_gate DIVE-22 2 approval '-2 hours' '-119 minutes' '' approved '')
_hb_gate_renag_sweep
[[ "$(nagent)" == "0" && "$(nsends)" == "1" ]] \
  && ok_t "anchor: the T2 human floor still re-nags the paired human (DIVE-2587)" \
  || bad_t "anchor: the agent rail leaked into the T2 floor (DIVE-2587)" \
           "agent=$(nagent) human=$(nsends)"

# DIVE-3742 — ONE SENDER for the paired human. Two tier-2 gates filed by two
# different agents used to be pushed down two different bots, so the human's
# phone buzzed once per FILING AGENT for the same backlog ("Gate reminder -
# unanswered gates (paired human) from you and Olivia", lodar 2026-08-26). The
# rows are unchanged; only the cardinality of the push is. Asserts BOTH halves —
# one send, and the channel it took is the coordinator's, not a filer's — because
# "one send" alone is also what a silently-dropped partition looks like.
reset
s1=$(mk_gate DIVE-23 2 approval '-2 hours' '-119 minutes' '' approved '')
s2=$(mk_gate DIVE-24 2 decision '-2 hours' '-119 minutes' 'A|B' A '')
db "UPDATE tasks SET created_by='olivia' WHERE id=${s1};
    UPDATE tasks SET created_by='dev' WHERE id=${s2};"
_hb_gate_renag_sweep
[[ "$(nsends)" == "1" && "$(tail -1 "$CHANNEL_LOG")" == "main" \
   && "$(pinged "$s1")" == "SET" && "$(pinged "$s2")" == "SET" ]] \
  && ok_t "DIVE-3742: two filers' T2 gates re-nag ONCE, on the coordinator's channel" \
  || bad_t "DIVE-3742: T2 re-nag still fans out per filing agent" \
           "sends=$(nsends) channels=$(tr '\n' ',' <"$CHANNEL_LOG") a=$(pinged "$s1") b=$(pinged "$s2")"

# FAIL OPEN, NEVER QUIET. An unresolvable coordinator is the DIVE-2031 state that
# killed the needs-you banner fleet-wide; a re-nag is a worse thing to lose than a
# pin, so it must degrade to the OLD duplicate fan-out rather than to silence.
# Both rows must still be delivered and stamped.
reset
f1=$(mk_gate DIVE-25 2 approval '-2 hours' '-119 minutes' '' approved '')
f2=$(mk_gate DIVE-26 2 approval '-2 hours' '-119 minutes' '' approved '')
db "UPDATE tasks SET created_by='olivia' WHERE id=${f1};
    UPDATE tasks SET created_by='dev' WHERE id=${f2};"
_orig_coord=$(declare -f _task_resolve_coordinator)
_task_resolve_coordinator() { printf ''; }
_hb_gate_renag_sweep
eval "$_orig_coord"
[[ "$(nsends)" == "2" && "$(pinged "$f1")" == "SET" && "$(pinged "$f2")" == "SET" ]] \
  && ok_t "DIVE-3742: no coordinator -> falls back to per-filer fan-out, drops nothing" \
  || bad_t "DIVE-3742: unresolvable coordinator silenced the re-nag" \
           "sends=$(nsends) a=$(pinged "$f1") b=$(pinged "$f2")"

# DIVE-5307 — the row's own pull request LANDED after the gate was asked (the
# DIVE-632 shape: a tier-2 "please merge" gate, forge-poll recorded the merge, and
# the owner was still paged daily). Nothing reaches the human; ONE agent-rail
# message reaches the assignee, naming the sha and the withdraw-then-close exit.
mk_landed() { # id landed_modifier
  db "UPDATE tasks SET delivery_ref='https://github.com/o/r/pull/1155',
        merge_landed_ref='https://github.com/o/r/pull/1155',
        merge_landed_sha='2839f57ca9f0abcdef', merge_landed_at=datetime('now','$2')
      WHERE id=$1;"
}
reset
l1=$(mk_gate DIVE-27 2 manual '-50 hours' '-25 hours' '' '' '')
mk_landed "$l1" '-49 hours'
_hb_gate_renag_sweep
[[ "$(nsends)" == "0" && "$(nagent)" == "1" && "$(tail -1 "$AGENT_SEND_LOG")" == "dev" \
   && "$(pinged "$l1")" == "SET" ]] \
  && ok_t "DIVE-5307: landed-after-ask T2 gate -> no human send, one agent-rail message to the assignee" \
  || bad_t "DIVE-5307: landed-after-ask gate still paged the human / missed the assignee" \
           "human=$(nsends) agent=$(nagent) to=$(tail -1 "$AGENT_SEND_LOG") pinged=$(pinged "$l1")"
grep -q '2839f57ca9f0' "$LAST_AGENT_TEXT" && grep -q 'task need <ident> --withdraw' "$LAST_AGENT_TEXT" \
  && grep -q '\[DIVE-27\]' "$LAST_AGENT_TEXT" \
  && ok_t "DIVE-5307: the assignee message names the row, the merge sha and the withdraw-then-close exit" \
  || bad_t "DIVE-5307: assignee message incomplete" "$(cat "$LAST_AGENT_TEXT")"
grep -q "^ok|${l1}|agent:dev$" "$DELIV_LOG" \
  && ok_t "DIVE-5307: the reroute is recorded in the gate delivery log" \
  || bad_t "DIVE-5307: no delivery-log receipt for the reroute" "$(cat "$DELIV_LOG")"
# Throttle: the receipt holds it for 24h, exactly like every other re-nag.
: >"$AGENT_SEND_LOG"; _hb_gate_renag_sweep
[[ "$(nagent)" == "0" && "$(nsends)" == "0" ]] \
  && ok_t "DIVE-5307: the next tick sends nothing (gate_pinged_at throttles the reroute)" \
  || bad_t "DIVE-5307: reroute re-sent inside 24h" "agent=$(nagent) human=$(nsends)"

# NEGATIVE CONTROL — the same gate with NO landing re-nags the human as today.
reset
l2=$(mk_gate DIVE-28 2 manual '-50 hours' '-25 hours' '' '' '')
_hb_gate_renag_sweep
[[ "$(nsends)" == "1" && "$(nagent)" == "0" ]] \
  && ok_t "DIVE-5307 control: a gate with no landing still re-nags the human" \
  || bad_t "DIVE-5307 control: an unlanded gate lost its human re-nag" "human=$(nsends) agent=$(nagent)"

# A gate asked AFTER the landing is asking something the merge cannot have
# answered: it keeps the human lane.
reset
l3=$(mk_gate DIVE-29 2 decision '-2 hours' '-119 minutes' 'A|B' A '')
mk_landed "$l3" '-3 hours'
_hb_gate_renag_sweep
[[ "$(nsends)" == "1" && "$(nagent)" == "0" ]] \
  && ok_t "DIVE-5307: a gate filed after the landing still re-nags the human" \
  || bad_t "DIVE-5307: a post-landing gate was rerouted" "human=$(nsends) agent=$(nagent)"

# A landing on a binding the row no longer carries is a different PR: human lane.
reset
l4=$(mk_gate DIVE-30 2 manual '-50 hours' '-25 hours' '' '' '')
mk_landed "$l4" '-49 hours'
db "UPDATE tasks SET delivery_ref='https://github.com/o/r/pull/2000' WHERE id=${l4};"
_hb_gate_renag_sweep
[[ "$(nsends)" == "1" && "$(nagent)" == "0" ]] \
  && ok_t "DIVE-5307: a landing on a stale binding is not this row's landing — human lane kept" \
  || bad_t "DIVE-5307: a stale-binding landing rerouted the gate" "human=$(nsends) agent=$(nagent)"

# LOUD, NEVER DROPPED: a failed rail, or an assignee off the org chart, leaves the
# row in the human lane.
reset
l5=$(mk_gate DIVE-31 2 manual '-50 hours' '-25 hours' '' '' '')
mk_landed "$l5" '-49 hours'
FAIL_AGENT_SEND=1
_hb_gate_renag_sweep
[[ "$(nsends)" == "1" && "$(pinged "$l5")" == "SET" ]] \
  && ok_t "DIVE-5307: a failed assignee rail falls back to the human re-nag" \
  || bad_t "DIVE-5307: a failed assignee rail dropped the gate" "human=$(nsends) pinged=$(pinged "$l5")"
reset
l6=$(mk_gate DIVE-32 2 manual '-50 hours' '-25 hours' '' '' '')
mk_landed "$l6" '-49 hours'
db "UPDATE tasks SET assignee='ghost' WHERE id=${l6};"
_hb_gate_renag_sweep
[[ "$(nsends)" == "1" && "$(nagent)" == "0" ]] \
  && ok_t "DIVE-5307: an off-chart assignee keeps the human lane" \
  || bad_t "DIVE-5307: an off-chart assignee swallowed the gate" "human=$(nsends) agent=$(nagent)"

# A mixed batch: the landed row reroutes, the unlanded one still reaches the human,
# and the human message does not carry the rerouted row.
reset
l7=$(mk_gate DIVE-33 2 manual '-50 hours' '-25 hours' '' '' '')
mk_landed "$l7" '-49 hours'
l8=$(mk_gate DIVE-34 2 approval '-2 hours' '-119 minutes' '' approved '')
_hb_gate_renag_sweep
[[ "$(nagent)" == "1" && "$(nsends)" == "1" && "$(tail -1 "$SEND_LOG")" == "$l8" ]] \
  && ok_t "DIVE-5307: mixed batch — landed row to the assignee, the other alone to the human" \
  || bad_t "DIVE-5307: mixed batch mis-split" "agent=$(nagent) human=$(nsends) human_ids=$(tail -1 "$SEND_LOG")"

# DIVE-10193: two overlapping ticks on one due gate send ONE reminder. The send
# stub is slowed so the second sweep starts while the first is still mid-send —
# the shape measured on prod (two ticks, 1s apart, two messages).
renag_race() { # <lock path> -> leaves the send log
  reset
  mk_gate DIVE-35 2 approval '-2 hours' '-119 minutes' '' approved '' >/dev/null
  eval "$(declare -f _task_send_owner | sed '1,2s/{/{ sleep 1;/')"
  FIVEDIVE_GATE_RENAG_LOCK="$1" _hb_gate_renag_sweep & local p1=$!
  sleep 0.3
  FIVEDIVE_GATE_RENAG_LOCK="$1" _hb_gate_renag_sweep & local p2=$!
  wait "$p1" "$p2"
  eval "$(declare -f _task_send_owner | sed 's/{ sleep 1;/{/')"
}
renag_race "$TMP/renag.lock"
[[ "$(nsends)" == "1" && ! -e "$TMP/renag.lock" ]] \
  && ok_t "DIVE-10193: two concurrent sweeps on one due gate send exactly one reminder, lock released" \
  || bad_t "DIVE-10193: concurrent sweeps double-sent" "sends=$(nsends) lock_left=$([[ -e $TMP/renag.lock ]] && echo yes || echo no)"
# DIVE-11285: uutils' mkdir (Ubuntu 26.04) can say yes to the loser too.
mkdir() { command mkdir -p "$@"; }; renag_race "$TMP/renag.lock"; unset -f mkdir
[[ "$(nsends)" == "1" && ! -e "$TMP/renag.lock" ]] \
  && ok_t "DIVE-11285: a mkdir that tells both sweeps yes still sends one reminder" \
  || bad_t "DIVE-11285: double-sent when mkdir says yes twice" "sends=$(nsends)"
# Control: with no lock possible (parent missing) the sweep runs unlocked — and
# the same race double-sends, so the arm above can go red.
renag_race "$TMP/no-such-dir/renag.lock"
[[ "$(nsends)" == "2" ]] \
  && ok_t "DIVE-10193 control: an unlockable path runs unlocked (never silent) and the race reproduces" \
  || bad_t "DIVE-10193 control: race did not reproduce unlocked" "sends=$(nsends)"
# A lock left by a dead tick is taken over; one held by a live sweep is respected.
reset
mk_gate DIVE-36 2 approval '-2 hours' '-119 minutes' '' approved '' >/dev/null
mkdir "$TMP/renag.lock"; ( exit 0 ) & deadpid=$!; wait "$deadpid"; echo "$deadpid" >"$TMP/renag.lock/pid"
FIVEDIVE_GATE_RENAG_LOCK="$TMP/renag.lock" _hb_gate_renag_sweep
s_dead=$(nsends)
reset
mk_gate DIVE-37 2 approval '-2 hours' '-119 minutes' '' approved '' >/dev/null
mkdir "$TMP/renag.lock"; echo "$$" >"$TMP/renag.lock/pid"
FIVEDIVE_GATE_RENAG_LOCK="$TMP/renag.lock" _hb_gate_renag_sweep
s_live=$(nsends); rm -rf "$TMP/renag.lock"
[[ "$s_dead" == "1" && "$s_live" == "0" ]] \
  && ok_t "DIVE-10193: a dead holder's lock is taken over, a live holder's is respected" \
  || bad_t "DIVE-10193: stale/live lock handling" "dead_holder_sends=$s_dead live_holder_sends=$s_live"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
