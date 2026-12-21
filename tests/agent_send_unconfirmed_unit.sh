#!/usr/bin/env bash
# DIVE-2362 — a submit race must not end in a positive machine receipt.
#
# inject_and_submit rc=1 means the text was typed but the pane still looked
# idle after every Enter retry. The payload may have landed, so this is not a
# hard command failure; it is also not evidence for sent:true/delivered:true.
# Exercise the real cmd_send and cmd_deliver functions with only tmux, registry,
# and identity boundaries stubbed. Both JSON and the final prose line are part
# of the contract because callers automate the former and people trust the
# latter.
set -euo pipefail

# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
# shellcheck disable=SC2154
trap 'rc=$?; [[ -n "${SCOPED_DELIVER_ARGV:-}" ]] && rm -f "$SCOPED_DELIVER_ARGV"; [[ -n "${A2A_ROUND_LEDGER:-}" ]] && rm -f "$A2A_ROUND_LEDGER"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
# The verbs count a2a rounds; keep this harness's maker->ada sends off the
# host's real ledger (DIVE-6586 found 16 of them there).
A2A_ROUND_LEDGER=$(mktemp); export A2A_ROUND_LEDGER

# shellcheck disable=SC1091
source src/header.sh
# shellcheck disable=SC1091
source src/lib/error_codes.sh
# shellcheck disable=SC1091
source src/lib/output.sh
# shellcheck disable=SC1091
source src/lib/validation.sh
# shellcheck disable=SC1091
source src/cmd_agent_runtime.sh

PASS=0; FAIL=0; NOT_REACHED=0
REAL_SUDO=$(command -v sudo)
SCOPED_DELIVER_ARGV=$(mktemp)
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
not_reached_t() {
  NOT_REACHED=$((NOT_REACHED+1))
  printf 'NOT-REACHED - %s\n   %s\n' "$1" "${2:-}"
}
is() {
  local label="$1" want="$2" got="$3"
  if [[ "$got" == "$want" ]]; then
    ok_t "$label"
  else
    bad_t "$label" "want=[$want] got=[$got]"
  fi
}

# External boundaries only. The two command functions and output renderer stay
# real, so mutating either receipt boolean or the prose summary makes this red.
require_root()               { :; }
require_agent()              { :; }
a2a_needs_scoped()           { [[ "${USE_SCOPED:-0}" == 1 ]]; }
sudo() {
  # Do not encode the expected flag position in the stub: T16 owns that
  # assertion, so a source mutation can reach it and fail exactly there.
  if [[ "$*" == *"agent _deliver"* ]]; then
    printf '%s\n' "$*" >"$SCOPED_DELIVER_ARGV"
    if [[ "${INJECT_RC:-0}" == 4 ]]; then
      printf '%s\n' '{"ok":true,"data":{"delivered":false,"queued":true,"reason":"target is mid-attempt — queued, delivers at its next idle or wake (DIVE-4214)"}}'
    elif [[ "${INJECT_RC:-0}" == 1 ]]; then
      printf '%s\n' '{"ok":true,"data":{"delivered":false,"reason":"the composer still holds unsent text after two Enters — the payload was typed but the submit could not be verified (DIVE-4246; was the DIVE-147 paste-placeholder poll)"}}'
    else
      printf '%s\n' '{"ok":true,"data":{"delivered":true}}'
    fi
  fi
  return 0
}
wait_agent_input_ready()     { return 0; }
mirror_interagent_outbound() { :; }
envelope_tier()              { printf 'standard\n'; }
envelope_via()               { :; }
inject_and_submit() {
  [[ "${SET_READY:-0}" == 1 ]] && AGENT_WAKE_READY=proven
  return "${INJECT_RC:-0}"
}
_a2a_queue_depth()           { printf '2\n'; }
auto_sender_from_sudo()      { printf 'maker\n'; }
_envelope_caller()           { printf 'maker\n'; }
gen_msg_id()                 { printf 'feed2362\n'; }
export SUDO_USER=agent-maker

run_send_json() {
  JSON_MODE=1 INJECT_RC="$1" cmd_send ada ping --raw
}
run_send_confirmed_json() {
  JSON_MODE=1 INJECT_RC=0 SET_READY=1 cmd_send ada ping --from=maker --reply-to-chat=123 --reply-to-msg=1
}
run_deliver_json() {
  JSON_MODE=1 INJECT_RC="$1" cmd_deliver ada ping
}
run_send_text() {
  JSON_MODE=0 INJECT_RC="$1" cmd_send ada ping --raw
}
run_deliver_text() {
  JSON_MODE=0 INJECT_RC="$1" cmd_deliver ada ping
}
run_ask_json() {
  JSON_MODE=1 INJECT_RC="$1" USE_SCOPED="$2" cmd_ask ada ping --from=maker --timeout=1 --poll-secs=1
}
run_ask_text() {
  JSON_MODE=0 INJECT_RC="$1" USE_SCOPED="$2" cmd_ask ada ping --from=maker --timeout=1 --poll-secs=1
}

src=0; out=$(run_send_json 1) || src=$?
is 'T1 send rc=1 keeps the envelope usable' true "$(jq -r '.ok' <<<"$out")"
is 'T2 send rc=1 reports sent:false' false "$(jq -r '.data.sent' <<<"$out")"
is 'T3 send rc=1 carries the shared reason' \
  'the composer still holds unsent text after two Enters — the payload was typed but the submit could not be verified (DIVE-4246; was the DIVE-147 paste-placeholder poll)' \
  "$(jq -r '.data.reason' <<<"$out")"

drc=0; out=$(run_deliver_json 1) || drc=$?
is 'T4 scoped delivery rc=1 reports delivered:false' false "$(jq -r '.data.delivered' <<<"$out")"
is 'T5 scoped delivery rc=1 carries the same reason' \
  'the composer still holds unsent text after two Enters — the payload was typed but the submit could not be verified (DIVE-4246; was the DIVE-147 paste-placeholder poll)' \
  "$(jq -r '.data.reason' <<<"$out")"

out=$(run_send_text 1) || true
# DIVE-11121: the headline is error:, not "OK —" — exit 12 and `| tail -1`.
if [[ "$out" == *"error: send to agent 'ada' is unconfirmed"* && "$out" != *"OK —"* ]]; then
  ok_t 'T6 send rc=1 final prose carries the doubt, headed error: not OK'
else
  bad_t 'T6 send rc=1 final prose still looks successful' "$out"
fi
out=$(run_deliver_text 1) || true
if [[ "$out" == *"error: delivery to agent 'ada' is unconfirmed"* && "$out" != *"OK —"* ]]; then
  ok_t 'T7 scoped delivery rc=1 final prose carries the doubt, headed error: not OK'
else
  bad_t 'T7 scoped delivery rc=1 final prose still looks successful' "$out"
fi

# DIVE-11121 controls: a delivered and a QUEUED send still headline "OK —"
# (both are kept promises, exit 0); the not-delivered one is the only change.
for site in send deliver; do
  out=$(run_${site}_text 0) || true
  [[ "$out" == "OK — "* ]] && ok_t "T6c $site rc=0 (delivered) still prints OK —" \
    || bad_t "T6c $site rc=0 (delivered) lost its OK headline" "$out"
  out=$(run_${site}_text 4) || true
  [[ "$out" == "OK — queued for agent 'ada'"* ]] && ok_t "T6d $site rc=4 (queued) still prints OK —" \
    || bad_t "T6d $site rc=4 (queued) lost its OK headline" "$out"
done
# The JSON receipt of the not-delivered send is unchanged by the headline fix.
out=$(run_send_json 1) || true
is 'T6e send rc=1 JSON envelope stays ok:true sent:false' 'true|false' "$(jq -r '[.ok,.data.sent]|map(tostring)|join("|")' <<<"$out")"

# DIVE-8957: an unconfirmed submit EXITS 12 (E_UNCONFIRMED) on both doors, so a
# caller that reads only the exit code (ship-watch.sh) retries instead of
# logging «told». The receipt itself is unchanged (T1-T7). A spooled message
# keeps exit 0: the spool holds it.
is 'T31 send rc=1 exits E_UNCONFIRMED (12), not 0' 12 "$src"
is 'T32 scoped delivery rc=1 exits E_UNCONFIRMED (12), not 0' 12 "$drc"
qrc=0; JSON_MODE=1 INJECT_RC=4 cmd_send ada ping --raw >/dev/null 2>&1 || qrc=$?
is 'T33 send rc=4 (spooled) still exits 0' 0 "$qrc"
qrc=0; JSON_MODE=1 INJECT_RC=4 cmd_deliver ada ping >/dev/null 2>&1 || qrc=$?
is 'T34 scoped delivery rc=4 (spooled) still exits 0' 0 "$qrc"
is 'T35 exit 12 classes as unconfirmed, not generic' unconfirmed "$(err_class_for 12)"

# Positive controls: a confirmed submit keeps the existing public contract and
# does not grow a misleading empty reason field.
out=$(run_send_confirmed_json)
is 'T8 confirmed send remains sent:true' true "$(jq -r '.data.sent' <<<"$out")"
is 'T9 confirmed send omits reason' false "$(jq -r '.data | has("reason")' <<<"$out")"
out=$(run_deliver_json 0)
is 'T10 confirmed scoped delivery remains delivered:true' true "$(jq -r '.data.delivered' <<<"$out")"
is 'T11 confirmed scoped delivery omits reason' false "$(jq -r '.data | has("reason")' <<<"$out")"

# Ask has two dispatch paths. A direct caller invokes inject_and_submit here;
# a standard/scoped caller receives _deliver's non-fatal delivered:false JSON.
# Both must stop before reply polling and surface the same receipt.
out=$(run_ask_json 1 0)
is 'T12 direct ask rc=1 reports sent:false' false "$(jq -r '.data.sent' <<<"$out")"
is 'T13 direct ask rc=1 carries the shared reason' \
  'the composer still holds unsent text after two Enters — the payload was typed but the submit could not be verified (DIVE-4246; was the DIVE-147 paste-placeholder poll)' \
  "$(jq -r '.data.reason' <<<"$out")"
out=$(run_ask_json 1 1)
is 'T14 scoped ask propagates _deliver sent:false' false "$(jq -r '.data.sent' <<<"$out")"
is 'T15 scoped ask carries the shared reason' \
  'the composer still holds unsent text after two Enters — the payload was typed but the submit could not be verified (DIVE-4246; was the DIVE-147 paste-placeholder poll)' \
  "$(jq -r '.data.reason' <<<"$out")"
if [[ "$(<"$SCOPED_DELIVER_ARGV")" == "-n /usr/local/bin/5dive agent _deliver --json --id=feed2362 ada "* ]]; then
  ok_t 'T16 scoped ask keeps _deliver in the sudoers-granted argv position'
else
  bad_t 'T16 scoped ask argv cannot match the standard sudoers grant' "$(<"$SCOPED_DELIVER_ARGV")"
fi
# This is a bonus environment probe: T16 carries the source-connected regression.
# Only grade the live argv when this identity has an explicit 5dive sudoers grant.
# A generic CI runner has no such policy to measure, which is NOT-REACHED rather
# than evidence that the standard-agent grant denies the corrected argv.
live_policy=$("$REAL_SUDO" -n -l 2>/dev/null || true)
if ! grep -Eq '/usr/local/bin/5dive(,|[[:space:]]+\*|[[:space:]]+agent[[:space:]]+_deliver)' <<<"$live_policy"; then
  not_reached_t 'T17 live scoped-delivery policy probe' \
    'this identity has no explicit /usr/local/bin/5dive sudoers grant; T16 carries the environment-free regression'
elif "$REAL_SUDO" -n -l /usr/local/bin/5dive agent _deliver --json --id=feed2362 ada policy-probe >/dev/null 2>&1; then
  ok_t 'T17 exact scoped-delivery argv is admitted by the live non-executing policy probe'
else
  bad_t 'T17 exact scoped-delivery argv is denied by the live sudoers policy' 'sudo -n -l returned nonzero'
fi
out=$(run_ask_text 1 0)
if [[ "$out" == *"warn: question to agent 'ada' is unconfirmed"* && "$out" != *"OK —"* ]]; then
  ok_t 'T18 direct ask rc=1 final prose carries the doubt, headed warn: not OK'
else
  bad_t 'T18 direct ask rc=1 final prose still looks successful' "$out"
fi
out=$(run_ask_text 1 1)
if [[ "$out" == *"warn: question to agent 'ada' is unconfirmed"* && "$out" != *"OK —"* ]]; then
  ok_t 'T19 scoped ask rc=1 final prose carries the doubt, headed warn: not OK'
else
  bad_t 'T19 scoped ask rc=1 final prose still looks successful' "$out"
fi

# Approval condition: the rc=0 renderer stays the pinned expression. Still
# source-level, because the promise is the rendered shape and not merely an
# equivalent boolean after a jq rewrite.
#
# RE-PINNED on the ADDITIVE form (DIVE-2362's owner, 2026-09-22). The literal
# this used to pin annihilated its own object: `select` on an empty string is
# `empty`, and jq drops the WHOLE object when any constructed value is `empty`,
# so with AGENT_WAKE_READY unset and no --reply-to-* — nearly every send —
# `--json` printed nothing at all on stdout with rc 0. The keys and their order
# are unchanged; what changed is that an empty optional is now merely absent.
# tests/agent_send_json_receipt_unit.sh grades the rendered receipt, including a
# mutant arm that re-renders the old literal to show it printed nothing.
#
# Compared after folding the continuation lines, so the pin is on the expression
# and not on where it wraps.
SRC=src/cmd_agent_runtime.sh
src_folded="$(tr '\n' ' ' <"$SRC" | tr -s ' ')"
want_rc0='({name:$n, sent:true, bytes:($p|length), woken:($w=="1")} + (if ($rd|length) > 0 then {ready:$rd} else {} end) + (if ($s|length) > 0 then {from:$s} else {} end) + (if ($i|length) > 0 then {msg_id:$i} else {} end) + (if ($rc|length) > 0 then {reply_to_chat:$rc} else {} end) + (if ($rm|length) > 0 then {reply_to_msg:$rm} else {} end))'
if [[ "$src_folded" == *"$want_rc0"* ]]; then
  ok_t 'T20 confirmed send keeps the pinned rc=0 renderer byte-for-byte'
else
  bad_t 'T20 confirmed send renderer changed' 'rc=0 must stay on the additive expression'
fi
# The other direction, named rather than implied: the annihilating literal must
# not come back — not here, and not anywhere else in this source.
if ! grep -Fq 'ready:($rd|select(length>0))' "$SRC"; then
  ok_t 'T20b the annihilating select(length>0) receipt is gone from the source'
else
  bad_t 'T20b the annihilating select(length>0) receipt is back' 'an empty optional would delete the whole envelope again'
fi
if grep -Fq "'{name:\$n, delivered:true, from:\$s, tier:(\$t|select(length>0))}'" "$SRC"; then
  ok_t 'T21 confirmed scoped delivery keeps the pre-DIVE-2362 renderer byte-for-byte'
else
  bad_t 'T21 confirmed scoped delivery renderer changed' 'rc=0 must stay on the original expression'
fi

# DIVE-6414 (B): a SPOOLED message (inject rc 4) must say so on its AUDIT ROW.
# The rc stays 0 and the receipt was already honest; the row was not — it read
# `result=ok code=0` exactly like a typed delivery. Run in THIS shell (not $(…))
# so AUDIT_ARGS, which main.sh's EXIT trap writes, is still readable.
for site in cmd_deliver cmd_send; do
  AUDIT_ARGS=()
  if [[ "$site" == cmd_deliver ]]; then
    JSON_MODE=1 INJECT_RC=4 cmd_deliver ada ping >/dev/null 2>&1 || true
  else
    JSON_MODE=1 INJECT_RC=4 cmd_send ada ping --raw >/dev/null 2>&1 || true
  fi
  a=" ${AUDIT_ARGS[*]:-} "
  [[ "$a" == *" queued=1 "* && "$a" == *" spool_depth=2 "* ]] \
    && ok_t "T22 $site: a spooled message's audit row carries queued=1 spool_depth=2" \
    || bad_t "T22 $site: audit row cannot tell queued from delivered" "$a"
  AUDIT_ARGS=()
  if [[ "$site" == cmd_deliver ]]; then
    JSON_MODE=1 INJECT_RC=0 cmd_deliver ada ping >/dev/null 2>&1 || true
  else
    JSON_MODE=1 INJECT_RC=0 cmd_send ada ping --raw >/dev/null 2>&1 || true
  fi
  a=" ${AUDIT_ARGS[*]:-} "
  [[ "$a" != *"queued="* ]] \
    && ok_t "T23 $site: a typed delivery's audit row has no queued field (control)" \
    || bad_t "T23 $site: typed delivery marked queued" "$a"
done

# DIVE-6414: a scoped ask whose QUESTION was spooled says queued, not "unconfirmed".
out=$(run_ask_json 4 1)
is 'T24 scoped ask, question spooled: queued:true' true "$(jq -r '.data.queued' <<<"$out")"
is 'T24 scoped ask, question spooled: sent:false' false "$(jq -r '.data.sent' <<<"$out")"
out=$(run_ask_text 4 1)
[[ "$out" == *"OK — question to agent 'ada' is queued, not asked"* ]] \
  && ok_t 'T25 scoped ask, question spooled: prose says queued' \
  || bad_t 'T25 scoped ask, question spooled: prose' "$out"
out=$(run_ask_json 1 1)
is 'T25b an unconfirmed (not spooled) scoped ask has no queued key' false "$(jq -r '.data|has("queued")|tostring' <<<"$out")"

# DIVE-6414 (A), end to end through cmd_ask: a scoped ask that was DELIVERED
# (receipt delivered:true) and then saw an empty reply window must time out
# WITHOUT asserting a delivery failure or pointing at a warning nobody printed.
err=$( (JSON_MODE=0 INJECT_RC=0 USE_SCOPED=1 cmd_ask ada ping --from=maker --timeout=1 --poll-secs=1) 2>&1 >/dev/null || true)
if [[ "$err" == *"no idle reply from 'ada' within 1s"* && "$err" == *"not observable on the scoped path"* \
      && "$err" != *"DELIVERY failure"* && "$err" != *"warning above"* ]]; then
  ok_t 'T26 scoped ask timeout says delivery is unobservable, not a DELIVERY failure'
else
  bad_t 'T26 scoped ask timeout still asserts a delivery failure' "$err"
fi

# DIVE-6586: a RECEIPT read that fails after the message was spooled must not
# turn the send into rc 1. On a box (2026-10-19) the depth read failed under
# errexit: rc 1, empty stdout and stderr, an audit row with no queued=1, and
# the sender re-sent a message that was already in the spool, six times.
# Every arm above runs the verbs inside `$(…)` or behind `|| true`, and bash
# clears errexit in both, so none of them could see this. These run in a plain
# `( set -e; … )` with errexit in force, and the subshell's EXIT trap writes
# AUDIT_ARGS the way main.sh's does, so the row is graded as written.
_a2a_queue_depth() { printf '0\n'; return 1; }   # find/sudo non-zero, as on the box
d6586=$(mktemp -d)
for site in cmd_send cmd_deliver; do
  : >"$d6586/out"; : >"$d6586/err"; : >"$d6586/audit"
  set +e
  (
    set -e
    trap 'printf "%s\n" "${AUDIT_ARGS[*]:-}" >"$d6586/audit"' EXIT
    # Boundaries the lax arms above never reach: under errexit an unstubbed
    # lookup is rc 127 before the branch under test.
    envelope_provenance() { printf 'unclaimed\n'; }
    actor_routing_agent() { return 1; }
    AUDIT_ARGS=()
    if [[ "$site" == cmd_send ]]; then
      JSON_MODE=1 INJECT_RC=4 cmd_send ada ping --raw
    else
      JSON_MODE=1 INJECT_RC=4 cmd_deliver ada ping
    fi
  ) >"$d6586/out" 2>"$d6586/err"
  rc=$?
  set -e
  out=$(<"$d6586/out"); a=" $(<"$d6586/audit") "
  if [[ "$rc" == 0 ]]; then
    ok_t "T27 $site: spooled + failing depth read exits 0"
  else
    bad_t "T27 $site: spooled + failing depth read exits $rc" \
      "stdout=[$out] stderr=[$(<"$d6586/err")] audit=[$a]"
  fi
  if [[ "$site" == cmd_send ]]; then
    is "T28 $site: receipt says sent:false" false "$(jq -r '.data.sent' <<<"$out" 2>/dev/null)"
  else
    is "T28 $site: receipt says delivered:false" false "$(jq -r '.data.delivered' <<<"$out" 2>/dev/null)"
  fi
  is "T29 $site: receipt says queued:true" true "$(jq -r '.data.queued' <<<"$out" 2>/dev/null)"
  [[ "$a" == *" queued=1 "* && "$a" == *" spool_depth=unknown "* ]] \
    && ok_t "T30 $site: audit row carries queued=1 spool_depth=unknown" \
    || bad_t "T30 $site: audit row lost the queued fact" "$a"
done
rm -rf "$d6586"
_a2a_queue_depth() { printf '2\n'; }

# DIVE-9767: the reason is per branch, and the receipt names whether one more
# send is safe. The stub stands in for inject_and_submit's typed verdict.
inject_and_submit() {
  _AGENT_SEND_TUI="$V_TUI"; _AGENT_SEND_ENTERS="$V_ENTERS"
  _AGENT_SEND_CLEARED="$V_CLEARED"; _AGENT_SEND_LANDED_STATE="$V_LANDED"
  return 1
}
src=0; out=$(V_TUI=other V_ENTERS=5 V_CLEARED=1 V_LANDED=false run_send_json 1) || src=$?
is 'T31 non-claude miss: reason names Enters and no turn, not the composer' \
  'the seat never started a turn after 5 Enters — the payload was typed but the submit could not be verified (DIVE-9767)' \
  "$(jq -r '.data.reason' <<<"$out")"
is 'T32 non-claude miss, cleared: re-send is safe' \
  'false|true|not delivered; the typed text was cleared; sending it again once is safe' \
  "$(jq -r '[.data.landed, .data.cleared, .data.next_step]|map(tostring)|join("|")' <<<"$out")"
src=0; out=$(V_TUI=claude V_ENTERS=2 V_CLEARED=1 V_LANDED=unknown run_send_json 1) || src=$?
is 'T33 claude miss, transcript unreadable: do not re-send' \
  "unknown|true|do not re-send; the text may still be typed into ada's screen; the owner can clear it by restarting ada" \
  "$(jq -r '[.data.landed, .data.cleared, .data.next_step]|map(tostring)|join("|")' <<<"$out")"
out=$(V_TUI=claude V_ENTERS=2 V_CLEARED=0 V_LANDED=false run_send_text 1 2>/dev/null) || true
[[ "$out" == *"Next step: do not re-send; the text may still be typed into ada's screen"* ]] \
  && ok_t 'T34 prose line: an uncleared draft says do not re-send' \
  || bad_t 'T34 prose line: an uncleared draft says do not re-send' "$out"
out=$(V_TUI=other V_ENTERS=5 V_CLEARED=1 V_LANDED=false run_deliver_json 1) || true
is 'T35 cmd_deliver carries the same next_step' \
  'not delivered; the typed text was cleared; sending it again once is safe' "$(jq -r '.data.next_step' <<<"$out")"

printf 'agent_send_unconfirmed_unit: %d passed, %d failed, %d not reached\n' "$PASS" "$FAIL" "$NOT_REACHED"
[[ "$FAIL" -eq 0 ]]
