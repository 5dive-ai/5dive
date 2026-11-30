#!/usr/bin/env bash
# TIER: core
#
# DIVE-9651 — the four readers that answered "what did the seat say?" read
# ~/.claude/projects only, so on a Codex seat every one of them saw nothing:
#
#   A  `agent ask` reply   _ask_transcript_reply: the fenced reply, from the
#                          rollout's assistant `output_text` (a dispatcher seat
#                          has no pane, so this is its only reply read);
#   B  send receipts       _hb_landed_mark / _hb_landed_check / _agent_send_landed:
#                          a role-user record carrying the payload is the
#                          receipt; _hb_landed_turn_error names a task_complete
#                          error written AFTER the mark;
#   C  refusal detection   seat_turn_trouble: task_started / task_complete are
#                          the turns; unauthorized refuses, a usage-limit wall
#                          passes like a rate limit, a run of other errors fails;
#   D  stuck-question sweep _hb_seat_ended_turn_text: an ended turn's
#                          last_agent_message, a busy or errored turn is not,
#                          `codex exec` rollouts are walked past, a gate filed
#                          in the turn marks the text.
#
# Record shapes are copied from a live rollout (leo, codex-cli 0.172.0,
# 2026-11-30). Reserved-fake seat 'seatx'; no live seat or file is touched.
# Mutants: MUTANT=<n> sources tests/mutants/DIVE-9651.sh; each must turn this red.
set -uo pipefail
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.." || exit 1
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not present"; exit 0; }
TMP=$(mktemp -d /tmp/codex-replies.XXXXXX)
A2A_ROUND_LEDGER="$TMP/ledger"; export A2A_ROUND_LEDGER
# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/state.sh lib/seat_refusal.sh lib/codex_rollout.sh \
         cmd_agent_runtime.sh cmd_heartbeat.sh; do
  source "src/$f"
done
set +e
STATE_DIR="$TMP/state"; mkdir -p "$STATE_DIR"
if [[ -n "${MUTANT:-}" ]]; then
  # shellcheck disable=SC1091
  . tests/mutants/DIVE-9651.sh; "mutant_${MUTANT}"
fi
set +e
# The fakes come AFTER the mutants file: it re-sources the shared test lib.
sudo() { while [[ "${1:-}" == -* ]]; do case "$1" in -u) shift 2 ;; *) shift ;; esac; done; "$@"; }
_hb_log() { :; }
agent_type() { printf 'codex\n'; }

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
is() { if [[ "$3" == "$2" ]]; then ok_t "$1"; else bad_t "$1" "want=[$2] got=[$3]"; fi; }
rc_is() { if [[ "$3" == "$2" ]]; then ok_t "$1"; else bad_t "$1" "want rc=$2 got rc=$3"; fi; }

# ---- Codex rollout records (live shapes) -------------------------------------
T0="2026-11-30T07:09:42.000Z"
meta()    { jq -cn --arg s "${1:-vscode}" --arg o "${2:-5dive_channel_dispatcher}" '{timestamp:"2026-11-30T07:09:36.000Z",type:"session_meta",payload:{id:"01a2",source:$s,originator:$o,cli_version:"0.172.0"}}'; }
user()    { jq -cn --arg t "$1" --arg ts "${2:-$T0}" '{timestamp:$ts,type:"response_item",payload:{type:"message",role:"user",content:[{type:"input_text",text:$t}]}}'; }
asst()    { jq -cn --arg t "$1" --arg ts "${2:-$T0}" '{timestamp:$ts,type:"response_item",payload:{type:"message",status:"completed",role:"assistant",content:[{type:"output_text",text:$t,annotations:[]}],phase:"final_answer"}}'; }
toolout() { jq -cn --arg t "$1" '{timestamp:"2026-11-30T07:09:51.000Z",type:"response_item",payload:{type:"custom_tool_call_output",call_id:"call_1",output:[{type:"input_text",text:$t}]}}'; }
started() { jq -cn --arg ts "${1:-$T0}" '{timestamp:$ts,type:"event_msg",payload:{type:"task_started",turn_id:"t1"}}'; }
done_ok() { jq -cn --arg t "$1" --arg ts "${2:-$T0}" '{timestamp:$ts,type:"event_msg",payload:{type:"task_complete",turn_id:"t1",last_agent_message:$t}}'; }
done_err() { jq -cn --arg k "$1" --arg m "$2" --arg ts "${3:-$T0}" '{timestamp:$ts,type:"event_msg",payload:{type:"task_complete",turn_id:"t1",last_agent_message:null,error:{message:$m,codex_error_info:$k}}}'; }
execd()   { jq -cn --arg c "$1" --argjson x "${2:-0}" '{timestamp:"2026-11-30T07:09:51.000Z",type:"event_msg",payload:{type:"item_completed",item:{type:"CommandExecution",command:["/bin/bash","-lc",$c],status:"completed",exit_code:$x}}}'; }
USAGE_MSG='You have hit your usage limit. Try again at 7:38 AM.'

# ============================ A: ask reply ====================================
CS="$TMP/a/home/.codex/sessions"; D="$CS/2026/11/30"; mkdir -p "$D" "$TMP/a/claude" "$TMP/a/grok"
export FIVE_ASK_TRANSCRIPT_ROOT="$TMP/a/claude" FIVE_ASK_GROK_SESSIONS_ROOT="$TMP/a/grok" FIVE_ASK_CODEX_HOME="$TMP/a/home"
MID=ab12CD34ef
RF="$D/rollout-2026-11-30T07-09-36-01a2.jsonl"
{ meta; user "[5dive-msg from=main id=${MID}] who are you? Reply inside <5dive-r:${MID}></5dive-r:${MID}>"
  started; asst "Checking."; asst "<5dive-r:${MID}>
I am Leo, the Codex marketing seat.
</5dive-r:${MID}>"; done_ok "<5dive-r:${MID}> ... (repeat)"; } >"$RF"
got=$(_ask_transcript_reply seatx "$MID"); rc=$?
rc_is "A1 codex reply read from the rollout (rc)" 0 "$rc"
is "A1 codex reply is the fenced text, once" "I am Leo, the Codex marketing seat." "$got"
{ meta; user "[5dive-msg from=main id=${MID}] who are you? Reply inside <5dive-r:${MID}></5dive-r:${MID}>"; started; } >"$RF"
got=$(_ask_transcript_reply seatx "$MID"); rc=$?
rc_is "A2 the question alone (fence only in the user record) is no reply" 1 "$rc"
{ meta; user "q"; toolout "<5dive-r:${MID}>
scraped from a tool
</5dive-r:${MID}>"; } >"$RF"
got=$(_ask_transcript_reply seatx "$MID"); rc=$?
rc_is "A3 a fence quoted in a tool output is no reply" 1 "$rc"

# ============================ B: send receipts ================================
_HB_TRANSCRIPT_ROOT="$TMP/b/claude"; _HB_CODEX_SESSIONS_ROOT="$TMP/b/sessions"
mkdir -p "$_HB_TRANSCRIPT_ROOT" "$_HB_CODEX_SESSIONS_ROOT/2026/11/30"
_HB_LANDED_WAIT_SEC=0; _HB_LANDED_POLL_SEC=0; _HB_LANDED_RETRIES=0; _AGENT_SEND_LANDED_SEC=0
BF="$_HB_CODEX_SESSIONS_ROOT/2026/11/30/rollout-2026-11-30T05-15-39-01b1.jsonl"
PAYLOAD='DAILY-REPORT trigger 9651: grade the delivered evidence for the open row'
b_reset() { { meta; user "earlier turn"; started; done_ok "done earlier"; } >"$BF"; touch -d '-10 min' "$BF"; }

b_reset; _hb_landed_mark seatx
is "B1 the mark lands on the codex rollout" "$BF" "$_HB_LANDED_FILE"
user "$PAYLOAD" >>"$BF"
_hb_landed_check seatx "$PAYLOAD"; rc_is "B2 a role-user record carrying the payload is the receipt" 0 "$?"

b_reset; _hb_landed_mark seatx
toolout "grep hit: $PAYLOAD" >>"$BF"
_hb_landed_check seatx "$PAYLOAD"; rc_is "B3 a tool output quoting the payload is NOT a receipt" 1 "$?"

b_reset
{ started; done_err usage_limit_exceeded "an OLD wall"; } >>"$BF"     # before the mark
_hb_landed_mark seatx
{ user "$PAYLOAD"; started; done_err usage_limit_exceeded "$USAGE_MSG"; } >>"$BF"
got=$(_hb_landed_turn_error seatx); rc=$?
rc_is "B4 the turn the payload opened closed on an error (rc)" 0 "$rc"
is "B4 the error is the one AFTER the mark" "$USAGE_MSG" "$got"
b_reset; { started; done_err usage_limit_exceeded "an OLD wall"; } >>"$BF"; _hb_landed_mark seatx
user "$PAYLOAD" >>"$BF"; done_ok "fine" >>"$BF"
_hb_landed_turn_error seatx >/dev/null; rc_is "B5 an error from before the mark is never pinned on this payload" 1 "$?"

# rotation: a NEW rollout opened by the payload, behind AGENTS.md + environment context
b_reset; _hb_landed_mark seatx
NF="$_HB_CODEX_SESSIONS_ROOT/2026/11/30/rollout-2026-11-30T07-09-36-01b2.jsonl"
{ meta; user "# AGENTS.md instructions

<INSTRUCTIONS>you are seatx</INSTRUCTIONS>"; user "<environment_context>
  <cwd>/home</cwd>
</environment_context>"; user "$PAYLOAD"; } >"$NF"
_saved_check=$(declare -f _hb_landed_check)
eval '_hb_landed_check() { return 1; }'    # the same-file arm misses: the file rotated
_agent_send_landed seatx "$PAYLOAD"; rc_is "B6 a new rollout opened by the payload is a receipt" 0 "$?"
{ meta; user "# AGENTS.md instructions

x"; user "another sender got there first"; user "$PAYLOAD"; } >"$NF"
_agent_send_landed seatx "$PAYLOAD"; rc_is "B7 a new rollout opened by another message is not" 1 "$?"
eval "$_saved_check"

# ============================ C: refusal ======================================
export SEAT_TRANSCRIPT_ROOT="$TMP/c/claude" SEAT_CODEX_SESSIONS_ROOT="$TMP/c/sessions" SEAT_STOP_STAMP_DIR="$TMP/c/stamps" \
       HERMES_AGENT_DIR="$TMP/c/no-hermes"
mkdir -p "$SEAT_TRANSCRIPT_ROOT" "$SEAT_CODEX_SESSIONS_ROOT/2026/11/30" "$SEAT_STOP_STAMP_DIR"
seat_pane_refusal() { return 1; }
CF="$SEAT_CODEX_SESSIONS_ROOT/2026/11/30/rollout-2026-11-30T07-09-36-01c1.jsonl"
turns() { # <kind|ok> x3
  local k i=0; meta
  for k in "$@"; do i=$((i + 1))
    started "2026-11-30T07:1${i}:00.000Z"
    if [[ "$k" == ok ]]; then done_ok "all good" "2026-11-30T07:1${i}:05.000Z"
    else done_err "$k" "$( [[ "$k" == unauthorized ]] && echo 'Your access token could not be refreshed. Please log in again.' || echo "turn failed: $k")" "2026-11-30T07:1${i}:05.000Z"; fi
  done
}
turns ok ok unauthorized >"$CF"
got=$(seat_turn_trouble seatx 0); rc=$?
rc_is "C1 an unauthorized turn is a refusal (rc)" 0 "$rc"
is "C1 kind is refused" "refused" "${got%%$'\t'*}"
turns usage_limit_exceeded usage_limit_exceeded usage_limit_exceeded >"$CF"
seat_turn_trouble seatx 0 >/dev/null; rc_is "C2 a usage-limit wall is the plan window, not a stuck login" 1 "$?"
turns bad_request bad_request bad_request >"$CF"
got=$(seat_turn_trouble seatx 0); rc=$?
rc_is "C3 three failed turns in a row (rc)" 0 "$rc"
is "C3 kind is failing" "failing" "${got%%$'\t'*}"
turns bad_request bad_request ok >"$CF"
seat_turn_trouble seatx 0 >/dev/null; rc_is "C4 a healthy last turn is no trouble" 1 "$?"
turns internal_server_error internal_server_error internal_server_error >"$CF"
seat_turn_trouble seatx 0 >/dev/null; rc_is "C5 transient server errors pass like an overload" 1 "$?"

# ============================ D: stuck-question sweep =========================
_HB_SEAT_HOME_ROOT="$TMP/d"; _HB_CARRYOVER_TAIL_LINES=400; _HB_STUCK_Q_MAX_AGE_MIN=60
DD="$TMP/d/agent-seatx/.codex/sessions/2026/11/30"; mkdir -p "$DD"
DF="$DD/rollout-2026-11-30T07-09-36-01d1.jsonl"; XF="$DD/rollout-2026-11-30T07-30-00-01d2.jsonl"
ASK='Should I restart the seat on its own as a test?'
{ meta; user "go"; started; asst "$ASK"; done_ok "$ASK"; } >"$DF"
got=$(_hb_seat_ended_turn_text seatx); rc=$?
rc_is "D1 an ended codex turn yields its text (rc)" 0 "$rc"
is "D1 text is last_agent_message" "$ASK" "$got"
key=$(_hb_seat_transcripts seatx | head -1)
is "D2 the sweep key watches the codex rollout" "$DF" "${key#* * }"
{ meta exec codex_exec; user "consolidate memory"; started; done_ok "Consolidated."; } >"$XF"; touch "$XF"
got=$(_hb_seat_ended_turn_text seatx)
is "D3 a codex exec rollout is walked past to the seat's own" "$ASK" "$got"
rm -f "$XF"
{ meta; user "go"; started; asst "$ASK"; } >"$DF"
_hb_seat_ended_turn_text seatx >/dev/null; rc_is "D4 an open turn is busy, not a question" 1 "$?"
{ meta; user "go"; started; done_err usage_limit_exceeded "$USAGE_MSG"; } >"$DF"
_hb_seat_ended_turn_text seatx >/dev/null; rc_is "D5 an errored turn is not a question" 1 "$?"
{ meta; user "go"; started; execd "5dive task need DIVE-1 --type=decision --ask=x" 0; done_ok "$ASK"; } >"$DF"
got=$(_hb_seat_ended_turn_text seatx)
is "D6 a gate filed in the turn marks the text" "${_HB_STUCK_Q_GATE_MARK}${ASK}" "$got"
{ meta; user "go"; execd "5dive task need DIVE-1 --type=decision" 0; done_ok "old"; started; execd "5dive task need DIVE-1 --type=decision" 1; done_ok "$ASK"; } >"$DF"
got=$(_hb_seat_ended_turn_text seatx)
is "D7 a failed gate call, or one from an EARLIER turn, marks nothing" "$ASK" "$got"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
