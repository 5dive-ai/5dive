#!/usr/bin/env bash
# DIVE-7118 — the README's fresh-box path gives a head agent that can work, and a
# seat whose own turns are refused reads not-ok.
#
# Live QA 2026-10-27 (marketing/selfhost-real-2026-10-27/qa-olivia-secrets-ssl.md,
# gaps 6 and 7), on a fresh self-hosted box:
#
#   I  `sudo 5dive init` saved an Anthropic key into the box's SHARED login, then
#      `sudo 5dive agent import olivia --as=olivia` (the README's next line) made
#      her a new EMPTY account and deferred her login, and gave her the pack's
#      `standard` where create gives the first agent on a box `admin`.
#   R  Every interactive turn came back "Credit balance is too low" while
#      `auth status --probe` (headless) said ok, `agent list`/`info` said
#      AUTH ok / STATE ready, and the heartbeat kept dispatching into the seat.
#
#   F/D/L  witty-palm 2026-10-27 (customer-hit): four seats on one login woke
#      every 30 min and stopped with no reply (StopFailure 'stop'), every status
#      read ok, nobody was told (DIVE-6734), and the lead could not move them.
#
# Every positive arm is red on origin/main; every control is green on both
# trees. The counts are in the delivery.
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
TMP=""
trap 'rc=$?; [[ -n "$TMP" ]] && rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1

# shellcheck source=/dev/null
source src/lib/error_codes.sh
# shellcheck source=/dev/null
source src/lib/output.sh
# shellcheck source=/dev/null
source src/lib/validation.sh
STATE_DIR="$(mktemp -d)"   # cmd_auth.sh reads it at source time; never the live /var/lib/5dive
# shellcheck source=/dev/null
source src/cmd_auth.sh
# shellcheck source=/dev/null
source src/cmd_pack.sh
[[ -r src/lib/seat_refusal.sh ]] && source src/lib/seat_refusal.sh
set +e

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n       %s\n' "$1" "${2:-}"; }
eq_t()  { [[ "$2" == "$3" ]] && ok_t "$1" || bad_t "$1" "expected [$2], got [$3]"; }

TMP=$(mktemp -d); rm -rf "$STATE_DIR"
AUTH_PROFILES_DIR="$TMP/auth-profiles"
CONNECTORS_DIR="$TMP/connectors"
mkdir -p "$AUTH_PROFILES_DIR" "$CONNECTORS_DIR"
declare -A TYPE_AUTH=([claude]="$CONNECTORS_DIR/anthropic.env:ANTHROPIC_API_KEY")
declare -A TYPE_API_FILE=([claude]="anthropic.env")

echo '== I: init, then agent import (the real cmd_import seam) =='
printf '%s\n' '{"packFormat":1,"agentName":"olivia","config":{"type":"claude","isolation":"standard"},"includes":{"memory":false}}' > "$TMP/manifest.json"
printf '%s\n' '{"packFormat":1,"agentName":"olivia","config":{"type":"claude","isolation":"sandboxed"},"includes":{"memory":false}}' > "$TMP/manifest-sandboxed.json"
: > "$TMP/olivia.tar.gz"
export I_MANIFEST="$TMP/manifest.json" I_AGENTS='{"agents":{}}'
require_root() { :; }
registry_read() { printf '%s\n' "$I_AGENTS"; }
_agents_md_is() { return 1; }
_pack_safe_extract() { cp "$I_MANIFEST" "$2/manifest.json"; }
_pack_harness_targets() { printf '%s\n' claude codex; }
_pack_targets_declared() { return 1; }
_pack_disclosure_json() { printf '%s\n' '{}'; }
_pack_disclosure_print() { :; }
_pack_rename_persona() { :; }
resolve_model_alias() { printf '%s' "$1"; }
resolve_model_for_profile() { printf '%s' "$1"; }
is_known_type() { [[ "$1" == claude || "$1" == codex ]]; }
box_seat_isolation() { printf ''; }
step() { :; }
cmd_create() { printf '%s\n' "$@" > "$I_REC"; return 1; }
import_argv() { # <label> <args>... — the argv cmd_create got, one per line
  export I_REC="$TMP/$1.argv"; shift
  rm -f "$I_REC"
  ( cmd_import "$TMP/olivia.tar.gz" "$@" ) >/dev/null 2>&1
  cat "$I_REC" 2>/dev/null || echo "(cmd_create not reached)"
}
has() { grep -qxF -- "$2" <<<"$1" && echo yes || echo no; }

# The fresh box: init's "Anthropic API key" step wrote the shared login.
printf 'ANTHROPIC_API_KEY=sk-ant-api03-fixture\n' > "$CONNECTORS_DIR/anthropic.env"
A=$(import_argv fresh --as=olivia)
eq_t "I1 first agent on an empty box: a pack's 'standard' becomes admin" yes "$(has "$A" --isolation=admin)"
eq_t "I2 the shared login init saved is used: no per-agent account" no "$(grep -c '^--auth-profile=' <<<"$A" | sed 's/^0$/no/; s/^[1-9].*/yes/')"
eq_t "I3 ...and the login is not deferred" no "$(has "$A" --defer-auth)"

A=$(import_argv explicit --as=olivia --isolation=standard)
eq_t "I4 control: an explicit --isolation=standard is kept" yes "$(has "$A" --isolation=standard)"
export I_AGENTS='{"agents":{"lead":{"type":"claude"}}}'
A=$(import_argv second --as=olivia)
eq_t "I5 control: a second agent keeps the pack's standard" yes "$(has "$A" --isolation=standard)"
export I_AGENTS='{"agents":{}}' I_MANIFEST="$TMP/manifest-sandboxed.json"
A=$(import_argv sandboxed --as=olivia)
eq_t "I6 control: a pack that asks to be sandboxed stays sandboxed" yes "$(has "$A" --isolation=sandboxed)"
export I_MANIFEST="$TMP/manifest.json"
rm -f "$CONNECTORS_DIR/anthropic.env"
A=$(import_argv nologin --as=olivia)
eq_t "I7 control: no shared login -> the per-agent account, deferred, as before" "yes|yes" \
  "$(has "$A" --auth-profile=olivia)|$(has "$A" --defer-auth)"
printf 'ANTHROPIC_API_KEY=sk-ant-api03-fixture\n' > "$CONNECTORS_DIR/anthropic.env"
A=$(import_argv named --as=olivia --auth-profile=work)
eq_t "I8 control: a named account is never replaced by the shared login" yes "$(has "$A" --auth-profile=work)"

echo '== R: the seat'"'"'s own last turn =='
T="$TMP/home/agent-olivia/.claude/projects/-home-claude-projects"
mkdir -p "$T"
user_rec()  { printf '{"type":"user","timestamp":"%s","message":{"role":"user","content":"hi"}}\n' "$1"; }
err_rec()   { printf '{"type":"assistant","isApiErrorMessage":true,"timestamp":"%s","error":"%s","message":{"model":"<synthetic>","content":[{"type":"text","text":"%s"}]}}\n' "$1" "$2" "$3"; }
ok_rec()    { printf '{"type":"assistant","timestamp":"%s","message":{"model":"claude-opus-5-6","content":[{"type":"text","text":"ok"}]}}\n' "$1"; }
export SEAT_TRANSCRIPT_ROOT="$TMP/home/agent-olivia/.claude/projects"
refusal() { seat_account_refusal olivia "${1:-0}" 2>/dev/null || echo none; }
T0=$(date -u -d '2026-10-27T10:18:33Z' +%s)

{ printf 'not json, a record cut by tail\n'; user_rec 2026-10-27T10:18:32Z; err_rec 2026-10-27T10:18:33.123Z billing_error "Credit balance is too low"; } > "$T/s1.jsonl"
eq_t "R1 a billing refusal is read off the seat's own transcript" "Credit balance is too low" "$(refusal)"
eq_t "R2 control: a refusal from before the seat last started does not count" none "$(refusal $((T0 + 60)))"
{ user_rec 2026-10-27T10:18:32Z; err_rec 2026-10-27T10:18:33Z rate_limit "You've hit your session limit"; } > "$T/s1.jsonl"
eq_t "R3 control: a rate limit is not an account refusal (it rolls back on its own)" none "$(refusal)"
{ err_rec 2026-10-27T10:18:33Z billing_error "Credit balance is too low"; user_rec 2026-10-27T10:20:00Z; ok_rec 2026-10-27T10:20:05Z; } > "$T/s1.jsonl"
eq_t "R4 control: a later turn that got through clears it" none "$(refusal)"
{ err_rec 2026-10-27T10:18:33Z authentication_failed "Invalid API key · Fix external API key"; } > "$T/s1.jsonl"
eq_t "R5 an authentication refusal counts too" "Invalid API key · Fix external API key" "$(refusal)"
ORG403="Your organization has disabled Claude subscription access for Claude Code · Use an Anthropic API key instead, or ask your admin to enable access"
{ user_rec 2026-10-27T10:18:32Z; err_rec 2026-10-27T10:18:33Z oauth_org_not_allowed "$ORG403"; } > "$T/s1.jsonl"
eq_t "R5b DIVE-10106: the company switching the sign-in off is a refusal on the first turn" "$ORG403" "$(refusal)"
{ user_rec 2026-10-27T10:18:32Z; err_rec 2026-10-27T10:18:33Z "" "$ORG403"; } > "$T/s1.jsonl"
eq_t "R5c ...read by its words too, when the turn carries no error tag" "$ORG403" "$(refusal)"
rm -f "$T"/*.jsonl
eq_t "R6 control: no transcript is no reading, not a refusal" none "$(refusal)"

{ err_rec 2026-10-27T10:18:33Z billing_error "Credit balance is too low"; } > "$T/s1.jsonl"
seat_started_epoch() { echo 0; }
AH=$(agent_auth_health opencode "" olivia)
eq_t "R7 agent_auth_health: a refused seat reads 'refused', not ok" refused "${AH%%|*}"
eval "$(awk '$0 ~ /^_agent_operational_state\(\) \{/ { on = 1 } on { print } on && $0 == "}" { exit }' src/cmd_agent.sh)"
eq_t "R8 ...and its operational verdict is degraded, not ready" degraded "$(_agent_operational_state active refused clear)"
eq_t "R8b control: an ok credential with a clear start stays ready" ready "$(_agent_operational_state active ok clear)"

PY="$TMP/snapshot.py"
awk '/^# __5DIVE_AGENT_LIST_PY_BEGIN__$/ { emit=1; next } /^# __5DIVE_AGENT_LIST_PY_END__$/ { exit } emit { print }' src/cmd_agent.sh > "$PY"
mkdir -p "$TMP/profiles" "$TMP/sudoers"
# A seat name no host runs: the snapshot reads the REAL unit's start time, and a
# live 5dive-agent@olivia (poke-two has one) would filter the fixture's turns.
ln -s agent-olivia "$TMP/home/agent-qa7118"
printf '%s\n' '{"agents":{"qa7118":{"type":"opencode","channels":"none","workdir":"/work","isolation":"admin","heartbeat":{"enabled":false},"createdAt":"2026-10-27T10:16:59Z"}}}' > "$TMP/agents.json"
snap() { python3 "$PY" "$TMP/agents.json" "$TMP/profiles" "$TMP/connectors" "$TMP/home" "$TMP/sudoers" /default 2>/dev/null; }
OUT=$(snap)
eq_t "R9 agent list (the snapshot) shows AUTH refused, with what the account said" "refused|Credit balance is too low" \
  "$(jq -r '.[0].health.auth | "\(.state)|\(.refusal)"' <<<"$OUT")"
{ err_rec 2026-10-27T10:18:33Z oauth_org_not_allowed "$ORG403"; } > "$T/s1.jsonl"
eq_t "R9a DIVE-10106: the snapshot shows the company's refusal as AUTH refused" refused "$(snap | jq -r '.[0].health.auth.state')"
{ err_rec 2026-10-27T10:18:33Z rate_limit "You've hit your session limit"; } > "$T/s1.jsonl"
eq_t "R9b control: the snapshot leaves a rate-limited seat's auth ok" ok "$(snap | jq -r '.[0].health.auth.state')"
{ err_rec 2026-10-27T10:18:33Z billing_error "Credit balance is too low"; } > "$T/s1.jsonl"

# auth status --agent --probe: the probe passes (headless), the seat's turn did not.
registry_read_checked() { printf '%s\n' '{"agents":{"olivia":{"type":"claude"}}}'; }
auth_status_one() { echo ok; }
_agent_startup_credential_health() { echo 'clear|'; }
out=$(JSON_MODE=1 cmd_auth_status --agent=olivia --probe 2>/dev/null)
eq_t "R10 auth status --agent --probe: ok turns stale when the seat's own turn was refused" "stale|Credit balance is too low" \
  "$(jq -r '"\(.data.claude)|\(.seat.reason)"' <<<"$out" 2>/dev/null)"
rm -f "$T"/*.jsonl
out=$(JSON_MODE=1 cmd_auth_status --agent=olivia --probe 2>/dev/null)
eq_t "R10b control: with no refusal the probe's ok stands" ok "$(jq -r '.data.claude' <<<"$out" 2>/dev/null)"

# The heartbeat hold sits above the task pick, beside the spend-cap hold.
hb_hold=$(awk '/DIVE-7118 account-refusal hold/,/^    fi$/' src/cmd_heartbeat.sh)
pick_ln=$(grep -n 'Wake the agent against ONE concrete todo' src/cmd_heartbeat.sh | cut -d: -f1)
hold_ln=$(grep -n 'DIVE-7118 account-refusal hold' src/cmd_heartbeat.sh | cut -d: -f1)
[[ -n "$hold_ln" && -n "$pick_ln" ]] && (( hold_ln < pick_ln )) && grep -q 'seat_turn_trouble "$name" "$(seat_started_epoch "$name")"' <<<"$hb_hold" && grep -q 'continue' <<<"$hb_hold" \
  && ok_t "R11 the heartbeat skips a refused seat before it picks a row" \
  || bad_t "R11 the heartbeat skips a refused seat before it picks a row" "hold at ${hold_ln:-none}, pick at ${pick_ln:-none}"
grep -qx '  src/lib/seat_refusal.sh' build.sh \
  && ok_t "R12 the reader is in the bundle" || bad_t "R12 the reader is in the bundle" "build.sh does not list src/lib/seat_refusal.sh"

echo '== F: a run of turns that stop on an API error (witty-palm, StopFailure stop) =='
S="$TMP/stamps"; mkdir -p "$S"; export SEAT_STOP_STAMP_DIR="$S"
trouble() { local t; t=$(seat_turn_trouble olivia "${1:-0}" 2>/dev/null) || { echo none; return; }; printf '%s\n' "${t%%$'\t'*}"; }
seat_started_epoch() { echo 0; }
ms() { echo $(( $(date -u -d "$1" +%s) * 1000 )); }
api_err() { err_rec "$1" "${2:-unknown}" "${3:-API Error: 400 invalid_request_error}"; }
clear_t() { rm -f "${T:?}"/*.jsonl; }
clear_s() { rm -f "${S:?}"/*.stamp; }
wakes() { # <kind: err|rl|ovl|none> — three heartbeat wakes, a new transcript each, an hour apart
  local i
  for i in 1 2 3; do
    { user_rec "2026-10-27T0${i}:00:00Z"
      case "$1" in
        err) api_err "2026-10-27T0${i}:00:05Z" ;;
        rl)  err_rec "2026-10-27T0${i}:00:05Z" rate_limit "You've hit your session limit" ;;
        ovl) err_rec "2026-10-27T0${i}:00:05Z" unknown "API Error: 529 Overloaded" ;;
      esac; } > "$T/w$i.jsonl"
    touch -d "2026-10-27T0${i}:00:05Z" "$T/w$i.jsonl"
  done
}
clear_t; wakes err
eq_t "F1 three wakes in a row that end in an API error read failing (across transcripts)" failing "$(trouble)"
eq_t "F1b ...and the reason names the run" yes "$(seat_account_refusal olivia 0 2>/dev/null | grep -q '^3 turns in a row failed since 2026-10-27T01:00:05Z' && echo yes || echo no)"
clear_t; wakes none
eq_t "F3 control: wakes with no reply and no stop stamp are not failures (in flight, or interrupted)" none "$(trouble)"
ms 2026-10-27T03:00:07Z > "$S/notify-ningidrin_stop_autonomous-silent-noepoch.stamp"
eq_t "F2 wakes with no reply and the hook's 'stop' stamp after them read failing (the witty-palm shape)" failing "$(trouble)"
eq_t "F2b control: a restart after the last stop clears it" none "$(trouble "$(date -u -d 2026-10-27T03:30:00Z +%s)")"
clear_s; ms 2026-10-27T03:00:07Z > "$S/notify-ningidrin_ratelimit_autonomous-silent-r1761555600.stamp"
eq_t "F2c control: a rate-limit stamp is not a stop stamp" none "$(trouble)"
clear_s; clear_t; wakes rl
eq_t "F4 control: three rate limits in a row are not a stuck login" none "$(trouble)"
clear_t; wakes ovl
eq_t "F5 control: three overloads in a row are a passing outage, not a stuck login" none "$(trouble)"
clear_t
{ user_rec 2026-10-27T01:00:00Z; api_err 2026-10-27T01:00:05Z; user_rec 2026-10-27T01:10:00Z; api_err 2026-10-27T01:10:05Z; } > "$T/w1.jsonl"
eq_t "F6 control: two failures ten minutes apart are not yet a run" none "$(trouble)"
{ user_rec 2026-10-27T01:00:00Z; api_err 2026-10-27T01:00:05Z; user_rec 2026-10-27T02:10:00Z; api_err 2026-10-27T02:10:05Z; } > "$T/w1.jsonl"
eq_t "F7 ...two failures over an hour apart are" failing "$(trouble)"
{ user_rec 2026-10-27T01:00:00Z; api_err 2026-10-27T01:00:05Z; user_rec 2026-10-27T02:10:00Z; api_err 2026-10-27T02:10:05Z; user_rec 2026-10-27T02:40:00Z; ok_rec 2026-10-27T02:40:05Z; } > "$T/w1.jsonl"
eq_t "F8 control: a turn that got through ends the run" none "$(trouble)"
{ user_rec 2026-10-27T01:00:00Z; api_err 2026-10-27T01:00:05Z; user_rec 2026-10-27T02:10:00Z; api_err 2026-10-27T02:10:05Z; } > "$T/w1.jsonl"
AH=$(agent_auth_health opencode "" olivia)
eq_t "F9 agent_auth_health reads failing, and the verdict is degraded" "failing|degraded" "${AH%%|*}|$(_agent_operational_state active "${AH%%|*}" clear)"
eq_t "F10 agent list (the snapshot) reads failing too, with the run" "failing|2 turns in a row failed since 2026-10-27T01:00:05Z" \
  "$(snap | jq -r '.[0].health.auth | "\(.state)|\((.refusal // "") | sub(": API Error.*$"; ""))"')"
clear_t; wakes none
R="$TMP/home/agent-olivia/.cache/5dive-telegram/resume"; mkdir -p "$R"
ms 2026-10-27T03:00:07Z > "$R/notify-ningidrin_stop_autonomous-silent-noepoch.stamp"
eq_t "F11 the snapshot reads the stop stamp the same way" failing "$(snap | jq -r '.[0].health.auth.state')"
rm -f "${R:?}"/*.stamp
eq_t "F11b control: the snapshot with no stamp leaves it ok" ok "$(snap | jq -r '.[0].health.auth.state')"
hb_hold=$(awk '/DIVE-7118 account-refusal hold/,/^    fi$/' src/cmd_heartbeat.sh)
grep -qF '"${_refusal%%$'"'"'\t'"'"'*}" == refused' <<<"$hb_hold" \
  && ok_t "F12 the heartbeat holds only a refused seat; a failing one keeps its wakes" \
  || bad_t "F12 the heartbeat holds only a refused seat; a failing one keeps its wakes" "the hold does not check the kind"
clear_t

echo '== D: the owner is told once per stuck login (the exception to DIVE-6734) =='
eval "$(awk '/^_hb_stuck_login_text\(\) \{/,/^}$/' src/cmd_heartbeat.sh)"
eval "$(awk '/^_hb_stuck_login_deliver\(\) \{/,/^}$/' src/cmd_heartbeat.sh)"
eval "$(awk '/^_hb_stuck_login_sweep\(\) \{/,/^}$/' src/cmd_heartbeat.sh)"
export HB_STUCK_LOGIN_DIR="$TMP/stuck" HB_STUCK_LOGIN_EVERY_SEC=0
clear_sent() { rm -f "${HB_STUCK_LOGIN_DIR:?}"/sent-*; }
any_sent() { ls "$HB_STUCK_LOGIN_DIR"/sent-* >/dev/null 2>&1 && echo yes || echo no; }
REGISTRY="$TMP/registry.json"
printf '%s\n' '{"agents":{"claude-boss":{"type":"claude"},"claude-mario":{"type":"claude","authProfile":"ningidrin"},"claude-oleg":{"type":"claude","authProfile":"ningidrin"},"claude-artem":{"type":"claude","authProfile":"ningidrin"},"claude-ruslan":{"type":"claude","authProfile":"ningidrin"}}}' > "$REGISTRY"
for n in claude-boss claude-mario claude-oleg claude-artem claude-ruslan; do : > "$CONNECTORS_DIR/telegram-$n.env"; done
DM="$TMP/dm.log"; : > "$DM"
_hb_log() { :; }
_task_agent_channel() { D_BOT="$1"; [[ "${D_UNREACHABLE:-0}" == 0 ]]; }
_task_send_owner() { printf 'bot=%s\t%s\n' "$D_BOT" "${1//$'\n'/ }" >> "$DM"; TASK_SEND_DELIVERED=1; }
STUCK=" claude-mario claude-oleg claude-artem claude-ruslan "
seat_turn_trouble() { [[ "$STUCK" == *" $1 "* ]] && printf 'failing\t3 turns in a row failed\n'; }
sweep() { _hb_stuck_login_sweep "$(date +%s)" "$(cat "$REGISTRY")"; }
sweep
eq_t "D1 four stuck seats on one login: ONE message" 1 "$(wc -l < "$DM")"
eq_t "D1b ...naming the login, the seats and the fix, sent through a bot that is not stuck" yes \
  "$(grep -q 'bot=claude-boss.*"ningidrin" has stopped working\. .*claude-mario.*claude-ruslan.*Settings → AI subscriptions' "$DM" && echo yes || echo no)"
sweep; sweep
eq_t "D2 later passes while still stuck: no second message" 1 "$(wc -l < "$DM")"
STUCK=" "; sweep
eq_t "D3 the login works again: its stamp goes" no "$(any_sent)"
STUCK=" claude-oleg "; sweep
eq_t "D3b ...so the next episode is told, once" 2 "$(wc -l < "$DM")"
STUCK=" claude-boss "; : > "$DM"; clear_sent; sweep
eq_t "D4 the box's shared login is named as that" yes "$(grep -q "shared AI login has stopped working" "$DM" && echo yes || echo no)"
: > "$DM"; clear_sent; STUCK=" claude-mario "; D_UNREACHABLE=1 sweep
eq_t "D5 control: an owner who could not be reached is retried next pass (no stamp)" "0|no" "$(wc -l < "$DM")|$(any_sent)"
# The real reader behind the sweep: a rate-limited seat must never send it.
unset -f seat_turn_trouble; source src/lib/seat_refusal.sh; seat_started_epoch() { echo 0; }
printf '%s\n' '{"agents":{"olivia":{"type":"claude","authProfile":"work"}}}' > "$REGISTRY"
: > "$CONNECTORS_DIR/telegram-olivia.env"
: > "$DM"; clear_sent; clear_t; wakes rl; sweep
eq_t "D6 control: three rate limits in a row send nothing" 0 "$(wc -l < "$DM")"
clear_t; wakes err; sweep
eq_t "D7 ...and the same seat stuck on a real error sends one, end to end through the reader" 1 "$(grep -c '"work" has stopped working' "$DM")"
grep -q '_hb_stuck_login_sweep "$now" "$reg"' src/cmd_heartbeat.sh \
  && ok_t "D8 the heartbeat tick runs the sweep" || bad_t "D8 the heartbeat tick runs the sweep" "no call in cmd_heartbeat_tick"
clear_t

echo '== V: Anthropic asks the account to verify itself (DIVE-11957) =='
eval "$(awk '/^_hb_verify_account_text\(\) \{/,/^}$/' src/cmd_heartbeat.sh)"
# A new stamp directory per arm: nothing is told yet, and nothing is deleted.
VN=0; fresh_stamps() { VN=$((VN + 1)); HB_STUCK_LOGIN_DIR="$TMP/stuck-v$VN"; }
VL='https://portal.anthropic.com/verify?org=00000000-0000-4000-8000-000000000000'
vline() { printf "Your account can't receive replies from Claude right now. You can find the next step in the Anthropic Verification Portal: %s" "$1"; }
vturn() { { user_rec 2026-10-27T04:00:00Z; err_rec 2026-10-27T04:00:05Z "${2-verification_required}" "$(vline "$1")"; } > "$T/v.jsonl"; }
vread() { seat_turn_trouble olivia 0 2>/dev/null | tr '\t' '|'; }
vsnap() { snap | jq -r '.[0].health.auth | "\(.state)|\(.refusal)"'; }
WANT="failing|Anthropic needs to verify this account: $VL"
vturn "$VL"
eq_t "V1 one verification_required turn is enough, with its link" "$WANT" "$(vread)"
eq_t "V1b ...and the agent list snapshot reads the same" "$WANT" "$(vsnap)"
vturn "$VL." ""
eq_t "V1c ...read by its words too, a closing full stop left off the link" "$WANT|$WANT" "$(vread)|$(vsnap)"
for bad in 'https://portal.anthropic.com.example.com/verify' 'https://notanthropic.com/verify' 'https://portal.anthropic.com@example.com/verify' \
           'https://portal.anthropic.com:8443/verify' 'http://portal.anthropic.com/verify' 'https://example.com/?u=https://portal.anthropic.com/verify'; do
  vturn "$bad"
  eq_t "V2 not Anthropic's own https page, so the link is dropped: $bad" \
    "failing|Anthropic needs to verify this account|failing|Anthropic needs to verify this account" "$(vread)|$(vsnap)"
done
vturn "$VL"; : > "$DM"; fresh_stamps; sweep; sweep; sweep
eq_t "V3 the sweep tells the owner once, with the link" "1|1" "$(wc -l < "$DM")|$(grep -cF "Anthropic needs to verify the account behind the AI login \"work\". olivia can't answer until that's done.  To fix it, open this page and follow the steps: $VL" "$DM")"
eq_t "V3b ...and never says to sign in" 0 "$(grep -ciE 'sign in|stopped working' "$DM")"
{ user_rec 2026-10-27T05:00:00Z; ok_rec 2026-10-27T05:00:05Z; } >> "$T/v.jsonl"; sweep
eq_t "V4 a turn that got through ends the episode" "none|no" "$(trouble)|$(ls "$HB_STUCK_LOGIN_DIR"/verify-* >/dev/null 2>&1 && echo yes || echo no)"
vturn "$VL"; sweep
eq_t "V4b ...so the next one is told again" 2 "$(wc -l < "$DM")"
vturn 'https://example.com/verify'; : > "$DM"; fresh_stamps; sweep
eq_t "V5 a foreign link never reaches the owner; the message still says why" "1|0" "$(grep -c "complete the check with Anthropic" "$DM")|$(grep -c 'example.com' "$DM")"
clear_t; wakes err; : > "$DM"; fresh_stamps; sweep
eq_t "V6 control: any other stuck login still says sign in again" 1 "$(grep -c 'sign in to it again' "$DM")"
# Two seats on one login, one of them failing with no text: one message, the right one.
printf '%s\n' '{"agents":{"olivia":{"type":"claude","authProfile":"work"},"ward":{"type":"claude","authProfile":"work"}}}' > "$REGISTRY"
seat_turn_trouble() { [[ "$1" == olivia ]] && printf 'failing\tAnthropic needs to verify this account: %s\n' "$VL" || printf 'failing\t3 turns in a row failed\n'; }
: > "$DM"; fresh_stamps; sweep; sweep
eq_t "V7 a second stuck seat on that login adds no sign-in message" "1|1" "$(wc -l < "$DM")|$(grep -cF "$VL" "$DM")"
unset -f seat_turn_trouble; source src/lib/seat_refusal.sh; seat_started_epoch() { echo 0; }
printf '%s\n' '{"agents":{"olivia":{"type":"claude","authProfile":"work"}}}' > "$REGISTRY"
HB_STUCK_LOGIN_DIR="$TMP/stuck"; clear_t
# The jq test agent info picks its warning by.
vrow='{"health":{"auth":{"state":"failing","refusal":"Anthropic needs to verify this account"}}}'
vwarn=$(sed -n 's/^      (if \(.health.auth.state == "failing" and .*\) then$/\1/p' src/cmd_agent.sh)
eq_t "V8 agent info takes the account-check line for it, and not for another stuck login" "true|false" \
  "$(jq -r "$vwarn" <<<"$vrow")|$(jq -r "$vwarn" <<<"${vrow/Anthropic needs to verify this account/3 turns in a row failed}")"

_syn=""; for f in src/cmd_agent.sh src/cmd_auth.sh src/cmd_heartbeat.sh src/cmd_account.sh src/main.sh src/lib/seat_refusal.sh; do bash -n "$f" 2>/dev/null || _syn+=" $f"; done
eq_t "S1 every file this row touches parses (a quote inside a single-quoted jq program broke agent info once)" "" "$_syn"

echo '== L: the lead moves a stuck seat to another login, without root =='
source src/cmd_account.sh 2>/dev/null
LREC="$TMP/lead.rec"
with_registry_lock() { "$@"; }
cmd_agent_set_account() { printf 'set %s %s\n' "$1" "$2" >> "$LREC"; }
cmd_restart() { printf 'restart %s\n' "$1" >> "$LREC"; }
registry_read() { printf '%s\n' '{"agents":{"claude-boss":{"isolation":"admin"},"claude-pal":{"isolation":"standard"},"claude-mario":{"isolation":"standard"}}}'; }
_gate_uid_to_agent() { case "$1" in 1001) echo claude-boss ;; 1002) echo claude-pal ;; esac; }
mark_reported() { :; }
rc1() { sed 's/^rc=[1-9][0-9]*/rc=1/'; }
root_half() { # <sudo uid> <wire...>
  local uid="$1"; shift; : > "$LREC"
  ( _gate_is_root() { return 0; }; SUDO_UID="$uid"; printf '%s\0' "$@" | cmd_lead_account_delegated ) >/dev/null 2>&1
  echo "rc=$?|$(tr '\n' ';' < "$LREC")"
}
eq_t "L1 an admin seat moves a stuck seat to another login (set-account, which restarts it)" "rc=0|set claude-mario work;" "$(root_half 1001 text set claude-mario work)"
eq_t "L2 ...or just restarts it" "rc=0|restart claude-mario;" "$(root_half 1001 text restart claude-mario)"
eq_t "L3 control: a standard seat is refused, nothing runs" "rc=1|" "$(root_half 1002 text set claude-mario work | rc1)"
eq_t "L4 control: a uid that is not a seat is refused" "rc=1|" "$(root_half 4242 text restart claude-mario | rc1)"
eq_t "L5 control: anything but restart/set is refused" "rc=1|" "$(root_half 1001 text rm claude-mario | rc1)"
eq_t "L5b control: a bad account name is refused" "rc=1|" "$(root_half 1001 text set claude-mario '../x' | rc1)"
WIRE="$TMP/wire"
caller_half() { # <grant 0|1> <args...>
  local g="$1"; shift; : > "$WIRE"; : > "$LREC"
  ( _gate_is_root() { return 1; }
    sudo() { if [[ "$1 $2" == "-n -l" ]]; then (( g )); return; fi; [[ "$*" == "-n /usr/local/bin/5dive _lead_account" ]] && tr '\0' '|' > "$WIRE"; }
    cmd_agent_recover "$@" ) >/dev/null 2>&1
  echo "rc=$?|$(cat "$WIRE")|$(tr '\n' ';' < "$LREC")"
}
eq_t "L6 a non-root seat with the grant crosses the rail with the operation on stdin" "rc=0|text|set|claude-mario|work||" "$(caller_half 1 claude-mario --to=work)"
eq_t "L6b ...restart when no login is named" "rc=0|text|restart|claude-mario||" "$(caller_half 1 claude-mario)"
eq_t "L7 control: a seat whose grant does not reach the rail is refused before anything runs" "rc=1||" "$(caller_half 0 claude-mario --to=work | rc1)"
grep -q 'cmd_agent_recover "\$@"' src/main.sh && grep -q 'cmd_lead_account_delegated "\$@"' src/main.sh && grep -q ' _lead_account ' src/cmd_plugin.sh \
  && ok_t "L8 main dispatches agent recover and the hidden _lead_account" || bad_t "L8 main dispatches agent recover and the hidden _lead_account" "dispatch or builtin verb missing"
echo '== T: the start time on Ubuntu 22.04 (systemd 249, DIVE-7331) =='
# A systemctl that answers `show` the way each systemd does. 249 (22.04) refuses
# --timestamp=unix and the whole call with it ("Invalid value: unix.", rc 1, no
# stdout, measured on 249.11-0ubuntu3.23) and prints --timestamp=utc as below.
FB="$TMP/fakebin"; mkdir -p "$FB"
cat > "$FB/systemctl" <<'STUB'
#!/usr/bin/env bash
ts="" value=0 units=()
for a in "$@"; do
  case "$a" in
    --timestamp=*) ts="${a#*=}" ;; --value) value=1 ;;
    show|-p|--no-page|--property=*|ActiveEnterTimestamp) ;; *) units+=("$a") ;;
  esac
done
if [[ "$ts" == unix && "${SD_MODE:-255}" == 249 ]]; then echo "Invalid value: unix." >&2; exit 1; fi
case "$ts" in unix) stamp="@${SD_EPOCH}" ;; *) stamp="${SD_UTC}" ;; esac
if (( value )); then printf '%s\n' "$stamp"; exit 0; fi
for u in "${units[@]}"; do printf 'Id=%s\nActiveState=active\nUnitFileState=enabled\nActiveEnterTimestamp=%s\n\n' "$u" "$stamp"; done
STUB
chmod +x "$FB/systemctl"
export SD_EPOCH="$T0" SD_UTC="Tue 2026-10-27 10:18:33 UTC"
started() { ( PATH="$FB:$PATH"; unset -f seat_started_epoch; source src/lib/seat_refusal.sh; SD_MODE="$1" seat_started_epoch qa7331 ); }
eq_t "T1 22.04: the seat's start time is read (utc fallback), not 0" "$T0" "$(started 249)"
eq_t "T2 control: systemd 251+ reads it from --timestamp=unix as before" "$T0" "$(started 255)"
eq_t "T3 control: a start time that is not one ('n/a', never started) reads 0" 0 "$(SD_UTC=n/a started 249)"
sed "s#\"/usr/bin/systemctl\"#\"$FB/systemctl\"#" "$PY" > "$TMP/snapshot-sd.py"
snap_sd() { SD_MODE="$1" python3 "$TMP/snapshot-sd.py" "$TMP/agents.json" "$TMP/profiles" "$TMP/connectors" "$TMP/home" "$TMP/sudoers" /default 2>/dev/null; }
eq_t "T4 22.04: agent list shows the unit's real state and enabled, not unknown" "active|enabled" "$(snap_sd 249 | jq -r '.[0] | "\(.active)|\(.enabled)"')"
eq_t "T4b control: the same on systemd 251+" "active|enabled" "$(snap_sd 255 | jq -r '.[0] | "\(.active)|\(.enabled)"')"
# A refusal written before the seat last started is fixed (the start is the fix).
{ err_rec 2026-10-27T10:00:00Z billing_error "Credit balance is too low"; } > "$T/s1.jsonl"
eq_t "T5 22.04: a refusal from before the start no longer counts in agent list" ok "$(snap_sd 249 | jq -r '.[0].health.auth.state')"
eq_t "T5b ...nor in the bash reader" none "$(refusal "$(started 249)")"
eq_t "T5c control: on systemd 251+ it does not count either" ok "$(snap_sd 255 | jq -r '.[0].health.auth.state')"
{ err_rec 2026-10-27T10:30:00Z billing_error "Credit balance is too low"; } > "$T/s1.jsonl"
eq_t "T6 control: a refusal after the start still counts on 22.04" refused "$(snap_sd 249 | jq -r '.[0].health.auth.state')"
rm -f "$T"/*.jsonl

echo '== C: a run of safety-filter refusals is a refused conversation, not a stuck login (DIVE-7527) =='
# teal-fox 2026-10-31: 8 records like this in one conversation, 21:08Z-23:07Z; the
# sweep told the owner login-1 had stopped working; a restart (new session) fixed it.
SAFE="API Error: Opus 4.8's safeguards flagged this message. Please start a new session."
sg_wakes() { # <last: safe|plain> — three wakes an hour apart; the first two refused by the filter
  local i txt
  for i in 1 2 3; do
    txt="$SAFE"; [[ "$i" == 3 && "$1" == plain ]] && txt="API Error: 400 invalid_request_error"
    { user_rec "2026-10-31T2${i}:00:00Z"; err_rec "2026-10-31T2${i}:00:05Z" invalid_request "$txt"; } > "$T/c$i.jsonl"
    touch -d "2026-10-31T2${i}:00:05Z" "$T/c$i.jsonl"
  done
}
clear_t; clear_s; sg_wakes safe
eq_t "C1 three turns ending in a safeguards refusal read content-refused, not failing" content-refused "$(trouble)"
eq_t "C1b ...and the reason names the safety filter and the run" yes \
  "$(seat_account_refusal olivia 0 2>/dev/null | grep -q '^3 turns in a row were refused by the AI safety filter since 2026-10-31T21:00:05Z: API Error: Opus 4.8' && echo yes || echo no)"
eq_t "C2 the agent list twin (python) returns the same kind" "content-refused|3 turns in a row were refused by the AI safety filter since 2026-10-31T21:00:05Z" \
  "$(snap | jq -r '.[0].health.auth | "\(.state)|\((.refusal // "") | sub(": API Error.*$"; ""))"')"
AH=$(agent_auth_health opencode "" olivia)
eq_t "C3 agent_auth_health reads content-refused, and the verdict is degraded (the seat cannot answer)" "content-refused|degraded" \
  "${AH%%|*}|$(_agent_operational_state active "${AH%%|*}" clear)"
eq_t "C3b control: a restart (a new conversation) clears it" none "$(trouble "$(date -u -d 2026-10-31T23:30:00Z +%s)")"
sg_wakes plain
eq_t "C4 control: the same run ending in a plain invalid_request is still a stuck login" failing "$(trouble)"
eq_t "C4b ...in the python twin too" failing "$(snap | jq -r '.[0].health.auth.state')"
clear_t
{ user_rec 2026-10-31T21:00:00Z; err_rec 2026-10-31T21:00:05Z invalid_request "$SAFE"; user_rec 2026-10-31T21:10:00Z; err_rec 2026-10-31T21:10:05Z invalid_request "$SAFE"; } > "$T/c1.jsonl"
eq_t "C5 control: two refusals ten minutes apart are not yet a run (both twins)" "none|ok" "$(trouble)|$(snap | jq -r '.[0].health.auth.state')"
{ user_rec 2026-10-31T21:00:00Z; err_rec 2026-10-31T21:00:05Z invalid_request "$SAFE"; user_rec 2026-10-31T21:10:00Z; ok_rec 2026-10-31T21:10:05Z; } > "$T/c1.jsonl"
eq_t "C5b control: a turn that got through after a refusal ends it" none "$(trouble)"

# auth status: the credential is fine, so ok stays ok and nothing says sign in.
sg_wakes safe
out=$(JSON_MODE=1 cmd_auth_status --agent=olivia --probe 2>/dev/null)
eq_t "C6 auth status: the credential stays ok, the seat line names content-refused" "ok|content-refused" \
  "$(jq -r '"\(.data.claude)|\(.seat.state)"' <<<"$out" 2>/dev/null)"
err=$(cmd_auth_status --agent=olivia --probe 2>&1 >/dev/null)
eq_t "C6b ...and the human line points at a restart, not a sign-in" "yes|no" \
  "$(grep -q 'safety filter.*5dive agent restart olivia' <<<"$err" && echo yes || echo no)|$(grep -qi 'sign' <<<"$err" && echo yes || echo no)"
sg_wakes plain
out=$(JSON_MODE=1 cmd_auth_status --agent=olivia --probe 2>/dev/null)
eq_t "C6c control: a stuck login still turns ok stale" "stale|degraded" "$(jq -r '"\(.data.claude)|\(.seat.state)"' <<<"$out" 2>/dev/null)"

# The sweep: one message per seat per episode, naming the restart; never the sign-in.
eval "$(awk '/^_hb_content_refused_text\(\) \{/,/^}$/' src/cmd_heartbeat.sh)"
eval "$(awk '/^_hb_stuck_login_sweep\(\) \{/,/^}$/' src/cmd_heartbeat.sh)"
any_c() { ls "$HB_STUCK_LOGIN_DIR"/content-* >/dev/null 2>&1 && echo yes || echo no; }
: > "$DM"; clear_sent; rm -f "$HB_STUCK_LOGIN_DIR"/content-*; sg_wakes safe; sweep
eq_t "C7 a safety-filter run sends ONE message, end to end through the reader" 1 "$(wc -l < "$DM")"
eq_t "C7b ...naming the seat, the filter and the restart, and NOT the sign-in" "yes|no" \
  "$(grep -q 'olivia keeps having its conversation refused by the AI.s safety filter\..*5dive agent restart olivia' "$DM" && echo yes || echo no)|$(grep -qE 'has stopped working|Settings → AI subscriptions' "$DM" && echo yes || echo no)"
eq_t "C7c ...stamped per seat, and no stuck-login stamp" "yes|no" "$(any_c)|$(any_sent)"
sweep; sweep
eq_t "C8 later passes in the same episode: no second message" 1 "$(wc -l < "$DM")"
clear_t; sweep
eq_t "C8b the seat answers again (no reading): its stamp goes" no "$(any_c)"
sg_wakes safe; sweep
eq_t "C8c ...so the next episode is told, once" 2 "$(wc -l < "$DM")"
: > "$DM"; rm -f "$HB_STUCK_LOGIN_DIR"/content-*; sg_wakes safe; D_UNREACHABLE=1 sweep
eq_t "C8d control: an owner who could not be reached is retried next pass (no stamp)" "0|no" "$(wc -l < "$DM")|$(any_c)"
: > "$DM"; clear_sent; rm -f "$HB_STUCK_LOGIN_DIR"/content-*; sg_wakes plain; sweep
eq_t "C9 control: a run ending in a plain invalid_request still sends the stuck-login message" "1|0" \
  "$(grep -c '"work" has stopped working' "$DM")|$(grep -c 'safety filter' "$DM")"
: > "$DM"; clear_sent; clear_t; wakes rl; sweep; clear_t; wakes ovl; sweep
eq_t "C9b control: rate limits and overloads still send nothing" 0 "$(wc -l < "$DM")"
clear_t; clear_sent

# Every place that turns `failing` into "sign in again" says restart for the new kind.
info_w=$(grep -A1 'health.auth.state == "content-refused" then' src/cmd_agent.sh | tail -1)
legend=$(grep -F 'AUTH content-refused =' src/cmd_agent.sh)
eq_t "C10 agent info and the agent list legend name the restart, not a sign-in" "yes|yes|no" \
  "$(grep -q 'agent restart' <<<"$info_w" && echo yes || echo no)|$(grep -q 'agent restart' <<<"$legend" && echo yes || echo no)|$(grep -qE 'Sign (the|that) login' <<<"$info_w$legend" && echo yes || echo no)"
grep -qF '"${_ha%%|*}" == content-refused' src/cmd_agent.sh \
  && ok_t "C10b agent info reads the reason for the new kind" || bad_t "C10b agent info reads the reason for the new kind" "the _ha_refusal guard does not list content-refused"
# shellcheck source=/dev/null
source src/cmd_agent_runtime.sh 2>/dev/null
sg_wakes safe
d=$(_ask_timeout_diag m1 /nonexistent 0 0 olivia)
eq_t "C11 agent ask's timeout names the safety filter and a restart, not a credit or login problem" "yes|no" \
  "$(grep -q 'safety filter.*agent restart olivia' <<<"$d" && echo yes || echo no)|$(grep -q 'credit or login problem, not' <<<"$d" && echo yes || echo no)"
clear_t; { user_rec 2026-10-27T10:18:32Z; err_rec 2026-10-27T10:18:33Z billing_error "Credit balance is too low"; } > "$T/s1.jsonl"
d=$(_ask_timeout_diag m1 /nonexistent 0 0 olivia)
eq_t "C11b control: a billing refusal still reads as an account refusal" yes "$(grep -q 'AI account REFUSED the turn (Credit balance is too low)' <<<"$d" && echo yes || echo no)"
clear_t
_syn=""; for f in src/cmd_agent.sh src/cmd_auth.sh src/cmd_heartbeat.sh src/cmd_agent_runtime.sh src/lib/seat_refusal.sh; do bash -n "$f" 2>/dev/null || _syn+=" $f"; done
eq_t "C12 every file this row touches parses" "" "$_syn"

echo
printf 'DIVE-7118/7527 self-host head agent: %d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
