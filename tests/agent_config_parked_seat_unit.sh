#!/usr/bin/env bash
# DIVE-9999 — `agent config <seat> set …` no longer starts a seat the operator
# stopped.
#
# THE BUG (teal-fox daily report 2026-12-04): cmd_config always ended with a
# deferred `systemctl restart` of the seat's unit, and `systemctl restart`
# STARTS an inactive unit. The post-update email rollout set channels= on every
# seat and brought 4 parked seats (desiredState=stopped) back up.
#
# The fake systemctl below MODELS the unit, it does not just record argv:
# `restart` leaves the unit active whatever it was, `try-restart` restarts an
# active unit and does nothing to an inactive one (systemctl(1)). systemd-run
# runs the queued command at once. So the arms read the unit's END STATE.
#
#   A  parked seat (inactive, desiredState=stopped), set model=: saved, the
#      unit is still inactive, try-restart queued and never restart, and the
#      envelope/step say it was not started
#   B  running seat, set model=: the unit was restarted (it re-reads config)
#   C  DIVE-7747 account move (set auth-profile=) on a parked seat: the move
#      lands (registry names the target), its restart is queued, the seat
#      stays stopped; on a running seat it is restarted; an unqueueable
#      restart still rolls the move back
#   M  mutation: the same file with try-restart put back to restart — arm A's
#      seat comes up (the bug), so A bites
#
# Pure: no root, no systemd, no network. Also run tests/rotation_move_atomic_unit.sh
# for the account-move cut arms.
# Run: bash tests/agent_config_parked_seat_unit.sh
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
TMP=""
trap 'rc=$?; [[ -n "$TMP" ]] && rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1
SRC=src

for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/models.sh \
         lib/agent_setup.sh lib/state.sh lib/registry.sh lib/audit.sh \
         cmd_agent.sh cmd_agent_runtime.sh cmd_agent_config.sh; do
  source "$SRC/$f"
done
set +e

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n       %s\n' "$1" "${2:-}"; }
eq_t()  { [[ "$2" == "$3" ]] && ok_t "$1" || bad_t "$1" "expected [$2], got [$3]"; }

TMP=$(mktemp -d)
AUTH_PROFILES_DIR="$TMP/profiles"
AGENT_HOME_ROOT="$TMP/home"
STATE_DIR="$TMP/state"; CONNECTORS_DIR="$TMP/connectors"; mkdir -p "$STATE_DIR" "$CONNECTORS_DIR" "$TMP/units"
for p in acct-a acct-b; do
  mkdir -p "$AUTH_PROFILES_DIR/$p"; printf 'CLAUDE_CODE_OAUTH_TOKEN=oat-test\n' >"$AUTH_PROFILES_DIR/$p/combined.env"
done

printf '%s' '{"agents":{}}' >"$TMP/reg"
require_root() { :; }
registry_read() { cat "$TMP/reg"; }
registry_write() { cat >"$TMP/reg"; }
sudo() { while [[ "${1:-}" == -* || "${1:-}" == "$(id -un)" ]]; do [[ "$1" == "-u" ]] && shift; shift; done; "$@"; }
chown() { :; }
ensure_state() { :; }
audit_log() { :; }
write_agent_env() { :; }
link_agent_profile() { :; }
agent_profile_on_disk() { local p; p=$(registry_read | jq -r --arg n "$1" '.agents[$n].authProfile // empty'); printf '%s\t%s\n' "$p" "$p"; }
account_binding_record() { :; }
install_channel_for_agent() { :; }

unit() { printf '5dive-agent@%s.service' "$1"; }   # the seat's unit name

# ── the unit model ──────────────────────────────────────────────────────────
# $TMP/units/<unit> exists = active; its byte count counts the (re)starts.
systemctl() {
  local verb="$1"; shift
  [[ "${1:-}" == --quiet ]] && shift
  local u="${1:-}"
  printf '%s %s\n' "$verb" "$u" >>"$TMP/sysctl"
  case "$verb" in
    is-active)   [[ -f "$TMP/units/$u" ]] ;;
    restart)     printf 'x' >>"$TMP/units/$u" ;;                       # starts it if stopped
    try-restart) [[ -f "$TMP/units/$u" ]] && printf 'x' >>"$TMP/units/$u"; return 0 ;;
    start)       printf 'x' >>"$TMP/units/$u" ;;
    stop)        rm -f "$TMP/units/$u" ;;
    *)           return 0 ;;
  esac
}
# --on-active=1 … /bin/systemctl <verb> <unit>: record it, then fire it now.
sdrun_fire() {
  local -a a=("$@"); local i
  for (( i=0; i<${#a[@]}; i++ )); do [[ "${a[$i]}" == /bin/systemctl ]] && break; done
  printf '%s\n' "${a[*]:$((i+1))}" >>"$TMP/queued"
  systemctl "${a[@]:$((i+1))}"
}
systemd-run() { sdrun_fire "$@"; }

seat() { # <name> running|stopped [profile]
  mkdir -p "$TMP/home/agent-$1/.claude"
  jq -n '{model:"claude-sonnet-5-5", permissions:{defaultMode:"bypassPermissions"}}' \
    >"$TMP/home/agent-$1/.claude/settings.json"
  jq --arg n "$1" --arg d "$2" --arg p "${3:-acct-a}" \
    '.agents[$n] = {type:"claude", channels:"none", authProfile:$p, desiredState:$d}' \
    "$TMP/reg" >"$TMP/reg.n" && mv "$TMP/reg.n" "$TMP/reg"
  rm -f "$TMP/units/$(unit "$1")" "$TMP/queued" "$TMP/sysctl"
  [[ "$2" == running ]] && : >"$TMP/units/$(unit "$1")"
}
state()    { [[ -f "$TMP/units/$(unit "$1")" ]] && echo active || echo inactive; }
starts()   { local f; f="$TMP/units/$(unit "$1")"; [[ -f "$f" ]] && wc -c <"$f" | tr -d ' ' || echo 0; }
queued()   { paste -sd'|' "$TMP/queued" 2>/dev/null; }
cfg()      { local n="$1"; shift; ( JSON_MODE=1; cmd_config "$n" set "$@" ) >"$TMP/out" 2>"$TMP/err"; echo $?; }
model_of() { jq -r '.model' "$TMP/home/agent-$1/.claude/settings.json"; }

arm_parked() { # <label> -> the parked-seat checks against whatever cmd_config is loaded
  seat pk stopped
  local rc; rc=$(cfg pk model=opus)
  eq_t "$1 parked seat, set model=opus: rc 0" 0 "$rc"
  eq_t "$1 ...the model is saved" opus "$(model_of pk)"
  eq_t "$1 ...the unit is still stopped (RED before DIVE-9999: active)" inactive "$(state pk)"
}

echo '== A. a parked seat is saved, not started =='
arm_parked A
eq_t 'A the queued command is try-restart, never restart' "try-restart $(unit pk)" "$(queued)"
grep -q '^restart ' "$TMP/sysctl" && bad_t 'A no bare restart reached systemctl' "$(cat "$TMP/sysctl")" \
  || ok_t 'A no bare restart reached systemctl'
eq_t 'A the envelope says restart:not-running' not-running "$(jq -r '.data.restart' "$TMP/out" 2>/dev/null)"
seat pk stopped; ( JSON_MODE=0; cmd_config pk set model=opus ) >"$TMP/hout" 2>&1
grep -q 'not running and was not started' "$TMP/hout" \
  && ok_t 'A the human ok line says the seat was not started' || bad_t 'A ok line' "$(cat "$TMP/hout")"
grep -q 'saved; applies at next start' "$TMP/err" \
  && ok_t 'A the step line says it applies at the next start' || bad_t 'A step line' "$(cat "$TMP/err")"
eq_t 'A the registry park is untouched' stopped "$(jq -r '.agents.pk.desiredState' "$TMP/reg")"

echo '== B. a running seat is still restarted =='
seat rn running
rc=$(cfg rn model=opus)
eq_t 'B running seat, set model=opus: rc 0' 0 "$rc"
eq_t 'B ...queued try-restart' "try-restart $(unit rn)" "$(queued)"
eq_t 'B ...and it WAS restarted (start count 0 -> 1)' 1 "$(starts rn)"
eq_t 'B ...still active' active "$(state rn)"
eq_t 'B the envelope says restart:queued' queued "$(jq -r '.data.restart' "$TMP/out" 2>/dev/null)"
grep -q 'Restarting agent to apply' "$TMP/err" && ok_t 'B the step line says restarting' || bad_t 'B step line' "$(cat "$TMP/err")"

echo '== C. DIVE-7747 account move on a parked and a running seat =='
seat mv stopped acct-a
rc=$(cfg mv auth-profile=acct-b)
eq_t 'C1 parked seat, set auth-profile=acct-b: rc 0 (the move closes)' 0 "$rc"
eq_t 'C1 ...the registry names the target' acct-b "$(jq -r '.agents.mv.authProfile' "$TMP/reg")"
eq_t "C1 ...its restart is QUEUED (the move's done-condition)" "try-restart $(unit mv)" "$(queued)"
eq_t 'C1 ...and the seat stays stopped' inactive "$(state mv)"
seat mr running acct-a
rc=$(cfg mr auth-profile=acct-b)
eq_t 'C2 running seat, set auth-profile=acct-b: rc 0' 0 "$rc"
eq_t 'C2 ...the registry names the target' acct-b "$(jq -r '.agents.mr.authProfile' "$TMP/reg")"
eq_t 'C2 ...and it was restarted onto it' 1 "$(starts mr)"
seat mf stopped acct-a
systemd-run() { return 1; }
rc=$(cfg mf auth-profile=acct-b)
eq_t 'C3 a restart that cannot be queued still rolls the move back (DIVE-7747)' "1 acct-a" \
  "$(( rc != 0 )) $(jq -r '.agents.mf.authProfile' "$TMP/reg")"
systemd-run() { sdrun_fire "$@"; }

echo '== M. mutation: try-restart put back to restart, arm A goes red =='
sed 's#/bin/systemctl try-restart #/bin/systemctl restart #' "$SRC/cmd_agent_config.sh" >"$TMP/mutant.sh"
eq_t 'M the mutant has both deferred arms back on restart' 2 "$(grep -c '/bin/systemctl restart ' "$TMP/mutant.sh")"
source "$TMP/mutant.sh"
seat pk stopped
rc=$(cfg pk model=opus)
eq_t 'M with restart, the parked seat comes UP (the bug, so arm A bites)' active "$(state pk)"
source "$SRC/cmd_agent_config.sh"
arm_parked 'M restored:'

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
