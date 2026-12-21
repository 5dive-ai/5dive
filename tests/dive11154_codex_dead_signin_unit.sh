#!/usr/bin/env bash
# DIVE-11154 (report 4213) — a Codex seat whose sign-in died reads as dead: it holds
# dispatch, tells the owner once, is skipped as a grader, refuses rows and verifier
# handoffs with a plain reason, and a forced wake says why instead of "forced wake".
#
# Customer box, 2026-12-21: two Codex seats on one ChatGPT sign-in, access token
# expired 2026-12-10, woken many times since, zero turns, zero closes; `agent info`
# said "refreshable credential (not a login failure)" and rows kept landing.
#
# The positive arms are red on origin/main (codex_signin_dead does not exist there).
set -uo pipefail
# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
TMP=""
trap 'rc=$?; [[ -n "$TMP" ]] && rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1
# shellcheck source=/dev/null
source src/lib/seat_refusal.sh

TMP="$(mktemp -d)"
pass=0; failn=0
ok()  { pass=$((pass+1)); printf 'ok   %s\n' "$1"; }
bad() { failn=$((failn+1)); printf 'FAIL %s\n' "$1"; }

NOW=1766300000                       # fixed clock
DAY=86400
export SEAT_NOW=$NOW AGENT_HOME_ROOT="$TMP/home"
REGISTRY="$TMP/agents.json"

b64url() { printf '%s' "$1" | base64 -w0 | tr '+/' '-_' | tr -d '='; }
jwt() { printf '%s.%s.sig' "$(b64url '{"alg":"none"}')" "$(b64url "{\"exp\":$1}")"; }

# seat <name> <type> <access-exp> <refresh: yes|no> <lastRunAt> [route]
seat() {
  local n="$1" type="$2" exp="$3" refresh="$4" wake="$5" route="${6:-}"
  local h="$AGENT_HOME_ROOT/agent-$n/.codex"
  mkdir -p "$h/sessions"
  local rt='"rt-placeholder"'; [[ "$refresh" == yes ]] || rt='""'
  printf '{"tokens":{"id_token":"%s","access_token":"%s","refresh_token":%s}}\n' "$(jwt $((NOW - 60)))" "$(jwt "$exp")" "$rt" >"$h/auth.json"
  [[ -n "$route" ]] && printf 'model_provider = "%s"\n[x]\n' "$route" >"$h/config.toml"
  local reg='{"agents":{}}'; [[ -s "$REGISTRY" ]] && reg=$(cat "$REGISTRY")
  jq --arg n "$n" --arg t "$type" --argjson w "$wake" '.agents[$n] = {type: $t, heartbeat: {enabled: true, lastRunAt: $w}}' <<<"$reg" >"$REGISTRY"
}

# 1. dead: expired 11 days ago, woken yesterday, never renewed.
seat critic codex $((NOW - 11*DAY)) yes $((NOW - DAY))
export SEAT_CODEX_SESSIONS_ROOT="$AGENT_HOME_ROOT/agent-critic/.codex/sessions"
if d=$(codex_signin_dead critic); then ok "expired + woken after: dead ($d)"; else bad "expired + woken after should read dead"; fi
t=$(seat_turn_trouble critic 0) && [[ "${t%%$'\t'*}" == refused && "$t" == *"Codex sign-in expired on"*"Sign in again"* ]] \
  && ok "seat_turn_trouble reads refused with the plain reason" || bad "seat_turn_trouble: got '${t:-<none>}'"

# 2. idle: expired 11 days ago, last woken before it expired. Aged, not dead.
seat idle codex $((NOW - 11*DAY)) yes $((NOW - 12*DAY))
SEAT_CODEX_SESSIONS_ROOT="$AGENT_HOME_ROOT/agent-idle/.codex/sessions" codex_signin_dead idle >/dev/null \
  && bad "an idle seat whose token aged must not read dead" || ok "idle seat with an aged token: not dead"

# 3. rollout after expiry is a use too (no heartbeat wake).
seat roll codex $((NOW - 3*DAY)) yes 0
mkdir -p "$AGENT_HOME_ROOT/agent-roll/.codex/sessions/2026/12/20"
touch -d "@$((NOW - DAY))" "$AGENT_HOME_ROOT/agent-roll/.codex/sessions/2026/12/20/rollout-x.jsonl"
SEAT_CODEX_SESSIONS_ROOT="$AGENT_HOME_ROOT/agent-roll/.codex/sessions" codex_signin_dead roll >/dev/null \
  && ok "a rollout written after expiry counts as a use" || bad "rollout after expiry should read dead"

# 4. inside the grace: expired 2 h ago, woken 1 h ago. Not yet.
seat fresh codex $((NOW - 7200)) yes $((NOW - 3600))
SEAT_CODEX_SESSIONS_ROOT="$AGENT_HOME_ROOT/agent-fresh/.codex/sessions" codex_signin_dead fresh >/dev/null \
  && bad "inside the grace must not read dead" || ok "inside the grace: not dead"

# 5. a valid token: not dead whatever the wakes.
seat live codex $((NOW + 5*DAY)) yes $((NOW - 60))
SEAT_CODEX_SESSIONS_ROOT="$AGENT_HOME_ROOT/agent-live/.codex/sessions" codex_signin_dead live >/dev/null \
  && bad "a valid token must not read dead" || ok "valid token: not dead"

# 6. a claude seat with an old Codex auth.json beside it: not its sign-in.
seat switched claude $((NOW - 11*DAY)) yes $((NOW - DAY))
SEAT_CODEX_SESSIONS_ROOT="$AGENT_HOME_ROOT/agent-switched/.codex/sessions" codex_signin_dead switched >/dev/null \
  && bad "a non-codex seat must not read dead" || ok "seat switched off Codex: not dead"

# 7. your own AI / included AI: signs in with a key, not this file.
seat ownai codex $((NOW - 11*DAY)) yes $((NOW - DAY)) fivedive-custom
SEAT_CODEX_SESSIONS_ROOT="$AGENT_HOME_ROOT/agent-ownai/.codex/sessions" codex_signin_dead ownai >/dev/null \
  && bad "a fivedive-custom route must not read dead" || ok "own-AI route: not dead"

# 8. no refresh token: graded `expired` by the credential check already, not here.
seat norefresh codex $((NOW - 11*DAY)) no $((NOW - DAY))
SEAT_CODEX_SESSIONS_ROOT="$AGENT_HOME_ROOT/agent-norefresh/.codex/sessions" codex_signin_dead norefresh >/dev/null \
  && bad "no refresh token is not this check's" || ok "no refresh token: left to the credential check"

# 9. unreadable registry: unknown is not dead.
( REGISTRY="$TMP/missing.json" codex_signin_dead critic >/dev/null ) \
  && bad "no registry must not read dead" || ok "no registry: not dead"

# 10. the filing refusal names the reason and the way out.
fail() { printf '%s\n' "$2"; exit 9; }
E_VALIDATION=3
eval "$(sed -n '/^_task_refuse_dead_seat() {/,/^}/p' src/task/routing.sh)"
out=$( _task_refuse_dead_seat critic verifier ); rc=$?
[[ $rc == 9 && "$out" == *"'critic' can't be this row's verifier"*"Sign in again"*"Pick another agent"* ]] \
  && ok "task add/assign/verifier refuse a dead seat with a plain reason" || bad "refusal: rc=$rc out='$out'"
( _task_refuse_dead_seat live assignee ) && ok "a live seat is not refused" || bad "a live seat was refused"

# 11. the lane predicate: a dead Codex seat is not wakeable (graders skip it).
STATE_DIR="$TMP"   # its agents.json is the fixture registry above
eval "$(sed -n '/^_task_doctor_lane_wakeable() {/,/^}/p' src/task/doctor.sh)"
_task_doctor_lane_wakeable critic; rc=$?
[[ $rc == 1 ]] && ok "dead Codex seat: lane not wakeable" || bad "lane wakeable rc=$rc for the dead seat"
_task_doctor_lane_wakeable live && ok "live Codex seat: lane wakeable" || bad "live seat read not wakeable"

# 12. the owner's one message is plain words.
eval "$(sed -n '/^_hb_dead_signin_text() {/,/^}/p' src/cmd_heartbeat.sh)"
msg=$(_hb_dead_signin_text codex "critic-gpt, design-critic")
[[ "$msg" == *'The Codex sign-in "codex" has expired. critic-gpt, design-critic can'*"Settings → AI subscriptions"* ]] \
  && ok "owner notice names the sign-in, the seats and the fix" || bad "owner notice: '$msg'"
grep -q '\[dead-signin\] told the owner' src/cmd_heartbeat.sh && grep -q 'dead\[\$key\]+=' src/cmd_heartbeat.sh \
  && ok "stuck-login sweep collects dead sign-ins and stamps one message per login" || bad "sweep wiring missing"
grep -q 'forced wake NOT sent onto' src/cmd_heartbeat.sh \
  && ok "wake-task names the dead sign-in instead of 'forced wake'" || bad "wake-task wiring missing"

printf '\n%d passed, %d failed\n' "$pass" "$failn"
(( failn == 0 ))
