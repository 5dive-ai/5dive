#!/usr/bin/env bash
# TIER: core
#
# DIVE-9795 — `agent send` must not exit 12 "not delivered … safe to re-send"
# for a message the seat ACCEPTED, just because its transcript record reached
# disk late.
#
# Measured on a box 2026-12-01 (CLI 0.147.0, which carries DIVE-9484's retry
# loop): the recipient's transcript gained a new-prompt `file-history-snapshot`
# ~1.9 s after the submit and the payload's user record ~2.8 s after it; the
# send had already exited 12. With DIVE-9767 (merged after that cut) the same
# miss also said "sending it again once is safe" — so the job runs twice.
#
# The fix is a POSITIVE witness, not a longer timer: bytes past the mark that
# open a new prompt mean the seat took a submit, so the wait extends (bounded),
# and a miss after a witness is landed=unknown, "do not re-send".
#
# What runs REAL here: cmd_send, cmd_deliver, inject_and_submit,
# _agent_send_landed, _agent_send_next_step, _agent_send_audit_keys and the
# heartbeat's _hb_landed_mark / _hb_landed_check / _hb_landed_submit_seen. What
# is faked: tmux (sudo is a function), the pane readers (the composer ALWAYS
# reads unsent after two Enters — the pane misfire DIVE-9373 measured) and a
# transcript store under $TMP that the fake seat writes to after the SECOND
# Enter, on the arm's schedule (a background writer, real wall-clock delays).
#
#   W arms — a submit is witnessed
#     W1 (accept 1) snapshot +1.9 s, payload record +2.8 s: exit 0, sent:true
#     W2 (accept 3) snapshot, the payload record never comes: exit 12,
#        landed:"unknown", cleared:true, next_step "do not re-send …"
#     W3 an unrelated user record (another sender, or a Codex prompt): unknown
#   N arms (accept 2) — no witness: exit 12 within today's bound, and the
#     receipt says "not delivered … safe" (landed:false + composer cleared)
#     N1 nothing appended, N2 only assistant/tool records, N3 a snapshot
#     UPDATE (isSnapshotUpdate:true), N4 a meta user record
#   A arms (accept 4) — the audit row of an exit 12 names the missed arm
#
# W1's base bound is pinned to 2.5 s (_HB_LANDED_RETRIES=3): on the box the exit
# came no later than +2.8 s, and a fake with no sudo/stat latency would let the
# default 3.0 s bound race the 2.8 s write. The same knobs on origin/main b6227661
# give exit 12 for W1 and "safe" for W2 (run this file against that tree).
#
# Reserved-fake values only: seat 'seatx' does not exist; no live pane or
# transcript is touched.
set -uo pipefail
trap 'rc=$?; [[ -n "${BGPID:-}" ]] && kill "$BGPID" 2>/dev/null; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.." || exit 1
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not present"; exit 0; }
TMP=$(mktemp -d /tmp/send-witness.XXXXXX)
A2A_ROUND_LEDGER="$TMP/ledger"; export A2A_ROUND_LEDGER
# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/state.sh \
         cmd_agent_runtime.sh cmd_heartbeat.sh; do
  source "src/$f"
done
set +e
STATE_DIR="$TMP/state"; mkdir -p "$STATE_DIR"

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
is() { if [[ "$3" == "$2" ]]; then ok_t "$1"; else bad_t "$1" "want=[$2] got=[$3]"; fi; }
has() { if [[ "$3" == *"$2"* ]]; then ok_t "$1"; else bad_t "$1" "want substring [$2] in [$3]"; fi; }

PAYLOAD='[5dive-msg from=lead id=feed9795] HANDOFF 9795: take the nightly migration, run it once on staging and report the row counts back'

# ---- the fake transcript store ------------------------------------------------
ROOT="$TMP/projects"; PROJ="$ROOT/-home-seatx"
_HB_TRANSCRIPT_ROOT="$ROOT"; _AGENT_SEND_LANDED_SEC=0
OLD="$PROJ/aaaa-old.jsonl"
rec_user()  { jq -cn --arg t "$1" '{type:"user",message:{role:"user",content:$t}}'; }
rec_tool()  { jq -cn --arg t "$1" '{type:"user",message:{role:"user",content:[{type:"tool_result",tool_use_id:"toolu_1",content:$t}]}}'; }
rec_asst()  { jq -cn '{type:"assistant",message:{role:"assistant",content:"working"}}'; }
rec_meta()  { jq -cn --arg t "$1" '{type:"user",isMeta:true,message:{role:"user",content:$t}}'; }
# The shape measured on the box (and on this host's own transcripts).
rec_snap()  { jq -cn --argjson u "$1" '{type:"file-history-snapshot",messageId:"84742189-0000",snapshot:{messageId:"84742189-0000",trackedFileBackups:{},timestamp:"2026-12-01T15:11:29.393Z"},isSnapshotUpdate:$u}'; }
# What a mid-turn submit writes instead of a user record (DIVE-11666, the box).
rec_queue() { jq -cn --arg o "$1" --arg t "$2" '{type:"queue-operation",operation:$o,timestamp:"2026-12-26T08:15:56.707Z",sessionId:"d1565db3",content:$t}'; }
reset_store() { rm -rf "$ROOT"; mkdir -p "$PROJ"; { rec_user 'an earlier, unrelated turn'; rec_asst; } >"$OLD"; }

# What the seat writes after the SECOND Enter (the submit the pane misread).
#   late      — snapshot at +1.9 s, payload record at +2.8 s   (the box)
#   snap-only — snapshot now, the payload record never comes
#   other     — a user record that is not this payload
#   nothing / noise / snap-update / meta — no witness
land() {
  # what was really typed (cmd_deliver frames the message): the fake seat
  # records THAT, the way Claude Code would.
  local PAYLOAD; PAYLOAD=$(cat "$TYPED")
  case "${LAND:-nothing}" in
    late)        ( sleep 1.9; rec_snap false >>"$OLD"; sleep 0.9; rec_user "$PAYLOAD" >>"$OLD" ) & BGPID=$! ;;
    snap-only)   rec_snap false >>"$OLD" ;;
    other)       rec_user 'another sender: please also check the cron' >>"$OLD" ;;
    nothing)     : ;;
    noise)       { rec_asst; rec_tool "grep hit: $PAYLOAD"; } >>"$OLD" ;;
    snap-update) rec_snap true >>"$OLD" ;;
    queued)      rec_queue enqueue "$PAYLOAD" >>"$OLD" ;;
    queued-other) rec_queue enqueue 'another sender: please also check the cron' >>"$OLD" ;;
    queue-quoted) rec_tool "$(rec_queue enqueue "$PAYLOAD")" >>"$OLD" ;;
    meta)        rec_meta 'hook output' >>"$OLD" ;;
  esac
}

# ---- boundaries ---------------------------------------------------------------
ENTERS="$TMP/enters"; CLEARED="$TMP/cleared"; TYPED="$TMP/typed"
sudo() {
  while [[ "${1:-}" == -* ]]; do case "$1" in -u) shift 2 ;; *) shift ;; esac; done
  if [[ "${1:-}" == tmux ]]; then
    [[ "${*: -2:1}" == -- ]] && printf '%s' "${*: -1}" >>"$TYPED"
    if [[ "$*" == *" Enter" ]]; then
      local n; n=$(( $(cat "$ENTERS" 2>/dev/null || echo 0) + 1 )); echo "$n" >"$ENTERS"
      (( n == 2 )) && land
    fi
    return 0
  fi
  "$@"
}
require_root()               { :; }
require_agent()              { :; }
a2a_needs_scoped()           { return 1; }
wait_agent_input_ready()     { return 0; }
mirror_interagent_outbound() { :; }
envelope_tier()              { printf 'standard\n'; }
envelope_via()               { :; }
envelope_provenance()        { printf 'unclaimed\n'; }
actor_routing_agent()        { return 1; }
auto_sender_from_sudo()      { printf 'maker\n'; }
_envelope_caller()           { printf 'maker\n'; }
gen_msg_id()                 { printf 'feed9795\n'; }
_a2a_queue_depth()           { printf '0\n'; }
_agent_delivery_inbox()      { return 1; }
_a2a_should_queue()          { return 1; }
_agent_pane_safe_to_type()   { return 0; }
_hb_claude_pid()             { printf '4242\n'; }
_hb_composer_scrub()         { return 0; }
_hb_submit_settled()         { _HB_COMPOSER_UNSENT="$PAYLOAD"; return 1; }
# The composer reads empty after the clear (the message left it on submit).
_hb_composer_clear()         { echo 1 >"$CLEARED"; return 0; }
export SUDO_USER=agent-maker

# run <site> <LAND> — in THIS shell, so AUDIT_ARGS can be read after it.
# Sets RC, OUT, ELAPSED (ms), AUDIT (newline-joined AUDIT_ARGS).
run() {
  local site="$1" t0 t1
  reset_store; rm -f "$ENTERS" "$CLEARED" "$TYPED"; _wedge_clear seatx; BGPID=""
  AUDIT_ARGS=()
  t0=$(date +%s%3N)
  if [[ "$site" == send ]]; then
    LAND="$2" JSON_MODE=1 cmd_send seatx "$PAYLOAD" --raw >"$TMP/out" 2>"$TMP/err"; RC=$?
  else
    LAND="$2" JSON_MODE=1 cmd_deliver seatx "$PAYLOAD" >"$TMP/out" 2>"$TMP/err"; RC=$?
  fi
  t1=$(date +%s%3N); ELAPSED=$(( t1 - t0 ))
  [[ -n "$BGPID" ]] && { wait "$BGPID" 2>/dev/null; BGPID=""; }
  OUT=$(cat "$TMP/out"); AUDIT=$(printf '%s\n' "${AUDIT_ARGS[@]+"${AUDIT_ARGS[@]}"}")
}
key() { [[ "$1" == send ]] && echo sent || echo delivered; }
SAFE='not delivered; the typed text was cleared; sending it again once is safe'

# ---- W1 (accept 1): the box's timing — witness at +1.9 s, record at +2.8 s
for site in send deliver; do
  k=$(key "$site")
  _HB_LANDED_WAIT_SEC=1 _HB_LANDED_POLL_SEC=0.5 _HB_LANDED_RETRIES=3 run "$site" late
  is "W1 $site [late record]: exits 0" 0 "$RC"
  is "W1 $site [late record]: receipt $k:true" true "$(jq -r ".data.$k" <<<"$OUT")"
  is "W1 $site [late record]: no unconfirmed reason" false "$(jq -r '.data|has("reason")' <<<"$OUT")"
  is "W1 $site [late record]: the composer was not cleared under a landed message" no "$([[ -f "$CLEARED" ]] && echo yes || echo no)"
  (( ELAPSED < 6000 )) && ok_t "W1 $site [late record]: returned once the record came (${ELAPSED} ms), not at the 10 s ceiling" \
                      || bad_t "W1 $site [late record]: returned once the record came" "elapsed ${ELAPSED} ms"
done

# From here the polls are instant: the arms below test the VERDICT, and the
# timing arms set their own knobs.
_HB_LANDED_WAIT_SEC=0; _HB_LANDED_POLL_SEC=0

# ---- Q (DIVE-11666): the seat was mid-turn, so the message was QUEUED
for site in send deliver; do
  k=$(key "$site")
  run "$site" queued
  is "Q $site [queued mid-turn]: exits 0, receipt $k:true" "0 true" "$RC $(jq -r ".data.$k" <<<"$OUT")"
  is "Q $site [queued mid-turn]: the composer clear (its Up would recall the message) did not run" no "$([[ -f "$CLEARED" ]] && echo yes || echo no)"
  for lm in queued-other queue-quoted; do
    run "$site" "$lm"
    is "Q $site [$lm]: another message, or a quoted record, is not a receipt" 12 "$RC"
  done
done

# ---- W2 (accept 3) / W3: a submit was witnessed, this payload's record never came
for site in send deliver; do
  for lm in snap-only other; do
    run "$site" "$lm"
    is "W $site [$lm]: exits E_UNCONFIRMED (12)" 12 "$RC"
    is "W $site [$lm]: landed is \"unknown\", never false" unknown "$(jq -r '.data.landed' <<<"$OUT")"
    is "W $site [$lm]: the composer clear ran and read empty" true "$(jq -r '.data.cleared' <<<"$OUT")"
    ns=$(jq -r '.data.next_step' <<<"$OUT")
    [[ "$ns" == "do not re-send;"* ]] && ok_t "W $site [$lm]: next_step says do not re-send" \
                                       || bad_t "W $site [$lm]: next_step says do not re-send" "got [$ns]"
    has "W $site [$lm]: next_step names the accepted submit" "accepted a submit" "$ns"
    has "W $site [$lm]: audit row names the missed arm" "miss=submit-no-record" "$AUDIT"
    has "W $site [$lm]: audit row carries landed=unknown" "landed=unknown" "$AUDIT"
  done
done

# ---- N (accept 2): no witness — exactly the DIVE-9767 "safe" receipt
for site in send deliver; do
  for lm in nothing noise snap-update meta; do
    run "$site" "$lm"
    is "N $site [$lm]: exits E_UNCONFIRMED (12)" 12 "$RC"
    is "N $site [$lm]: landed:false" false "$(jq -r '.data.landed' <<<"$OUT")"
    is "N $site [$lm]: cleared:true" true "$(jq -r '.data.cleared' <<<"$OUT")"
    is "N $site [$lm]: next_step is the safe re-send" "$SAFE" "$(jq -r '.data.next_step' <<<"$OUT")"
    want=$([[ "$lm" == nothing ]] && echo no-bytes || echo no-match)
    has "N $site [$lm]: audit row names the missed arm (miss=$want)" "miss=$want" "$AUDIT"
    has "N $site [$lm]: audit row carries landed=false" "landed=false" "$AUDIT"
  done
done

# ---- N: "safe" needs the clear too — a composer that kept text is never safe
_hb_composer_clear() { echo 1 >"$CLEARED"; return 1; }
run send nothing
is "N send [clear failed]: cleared:false" false "$(jq -r '.data.cleared' <<<"$OUT")"
ns=$(jq -r '.data.next_step' <<<"$OUT")
[[ "$ns" == "do not re-send;"* ]] && ok_t "N send [clear failed]: next_step says do not re-send" \
                                   || bad_t "N send [clear failed]: next_step says do not re-send" "got [$ns]"
_hb_composer_clear() { echo 1 >"$CLEARED"; return 0; }

# ---- timing (accept 2): no witness stays within TODAY's bound (defaults)
unset _HB_LANDED_WAIT_SEC _HB_LANDED_POLL_SEC
for lm in nothing noise; do
  run send "$lm"
  is "T send [$lm, default knobs]: exits 12" 12 "$RC"
  (( ELAPSED < 5500 )) && ok_t "T send [$lm, default knobs]: no extension without a witness (${ELAPSED} ms, today's bound: ~3 s of reads plus the two Enters' settle)" \
                      || bad_t "T send [$lm, default knobs]: no extension without a witness" "elapsed ${ELAPSED} ms"
done
# ---- timing: a witness extends the wait, and the extension is BOUNDED (~10 s)
run send snap-only
is "T send [snap-only, default knobs]: exits 12 once the bound runs out" 12 "$RC"
(( ELAPSED >= 8000 && ELAPSED < 13000 )) && ok_t "T send [snap-only, default knobs]: waited the bounded ~10 s (${ELAPSED} ms)" \
                                          || bad_t "T send [snap-only, default knobs]: waited the bounded ~10 s" "elapsed ${ELAPSED} ms"

printf 'agent_send_submit_witness_unit: %d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
