#!/usr/bin/env bash
# DIVE-11952: an agent its owner stopped is not a fault, and a healthy or idle
# agent is not reported as something it is not. Three CLI surfaces, each arm with
# the control that keeps the real fault visible:
#   S  doctor, `agent info` and the supervisor on a stopped seat's old handshake;
#      control: a crashed seat (enabled, not active) is still an error
#   V  doctor's "stale telegram plugin"; control: a real telegram update still warns
#   P  the browser login-check timer in `liveness` and `agent activity`;
#      control: a real browser use still counts
# (The email plugin's half is tested in 5dive-email.)
# The doctor blocks sit inside cmd_doctor, so they are cut out of the source by
# their first and last lines and run as they are.
# Run: bash tests/dive11952_stopped_and_healthy_seats_unit.sh (no root, no network)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src
TMP="$(mktemp -d /tmp/dive11952-unit.XXXXXX)" || exit 1
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/agent_setup.sh \
         lib/state.sh lib/audit.sh lib/registry.sh lib/tasks_db.sh cmd_usage.sh \
         cmd_liveness.sh cmd_agent_activity.sh cmd_agent.sh cmd_plugin.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
set +e
STATE_DIR="$TMP"; TASKS_DIR="$TMP/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"; JSON_MODE=1
export FIVEDIVE_PROD_TASKS_DB="$TASKS_DB" FIVE_BOX_TZ=UTC TZ=UTC
REGISTRY="$TMP/agents.json"; AUDIT_LOG="$TMP/audit.log"; : >"$AUDIT_LOG"
export AGENT_HOME_ROOT="$TMP/home"
mkdir -p "$TASKS_DIR"; tasks_db_init
PASS=0; FAIL=0
t()   { if [[ "$2" == "$3" ]]; then PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; else FAIL=$((FAIL+1)); printf 'FAIL - %s\n   want: %s\n   got:  %s\n' "$1" "$2" "$3"; fi; }
tc()  { if [[ "$3" == *"$2"* ]]; then PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; else FAIL=$((FAIL+1)); printf 'FAIL - %s\n   want it to contain: %s\n   got: %s\n' "$1" "$2" "$3"; fi; }
tnc() { if [[ "$3" != *"$2"* ]]; then PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; else FAIL=$((FAIL+1)); printf 'FAIL - %s\n   want it NOT to contain: %s\n   got: %s\n' "$1" "$2" "$3"; fi; }
cut_block() { # <first-line regex> <last-line regex> <file>, never an empty answer
  local b; b=$(sed -n "/$1/,/$2/p" "$3")
  [[ -n "$b" ]] || { echo "FAIL - could not cut the block at '$1' out of $3"; exit 1; }
  printf '%s\n' "$b"
}

# ---- S: stopped, crashed, running -----------------------------------------
# off: `agent stop`ped. crash: wanted running, unit failed. legacy: intent never
# recorded, unit disabled. legacycrash: the same, unit still enabled. live: up.
cat >"$REGISTRY" <<'J'
{"agents":{
 "off":{"type":"codex","channels":"telegram,email","desiredState":"stopped"},
 "crash":{"type":"codex","channels":"telegram,email","desiredState":"running"},
 "legacy":{"type":"codex","channels":"telegram,email"},
 "legacycrash":{"type":"codex","channels":"telegram,email"},
 "live":{"type":"codex","channels":"telegram,email","desiredState":"running"},
 "ann":{"type":"claude","authProfile":"work"}}}
J
systemctl() { # is-active / is-enabled, as systemd answers them
  local verb="$1" unit="${*: -1}" word=""; unit="${unit#5dive-agent@}"; unit="${unit%.service}"
  case "$verb" in
    is-active)  if [[ "$unit" == live ]]; then word=active; else word=inactive; fi ;;
    is-enabled) if [[ "$unit" == off || "$unit" == legacy ]]; then word=disabled; else word=enabled; fi ;;
  esac
  [[ " $* " == *" --quiet "* ]] || printf '%s\n' "$word"
  [[ "$word" == active || "$word" == enabled ]]
}
old=$(date -u -d '-1 day' +%FT%TZ)
_channel_health_read() { # every seat's last record says "bound": only its age differs
  local u="$old"; [[ "$1" != live ]] || u=$(date -u +%FT%TZ)
  jq -nc --arg u "$u" '{schema:1,pid:7,updatedAt:$u,heartbeatMs:15000,listening:["telegram","email"],bound:true,threadId:"t"}'
}
DOC="$TMP/doctor"
doctor_add() { printf '%s|%s|%s\n' "$2" "$3" "$4" >>"$DOC"; }
eval "bind_check() {
$(cut_block '^    local _dc_reg _dc_name' '^    done < .(jq ' "$SRC/cmd_doctor.sh")
}"
: >"$DOC"; bind_check
row() { grep "^binding-$1|" "$DOC"; }
t   "S1 doctor: a stopped agent is ok, not an error" "ok" "$(row off | cut -d'|' -f2)"
tc  "S2 ...and it says the agent is stopped" "the agent is stopped" "$(row off)"
tnc "S3 ...with no restart as the fix" "agent restart" "$(row off)"
t   "S4 control: a crashed agent is still an error" "error" "$(row crash | cut -d'|' -f2)"
tc  "S5 ...and still names the restart" "5dive agent restart crash" "$(row crash)"
t   "S6 no recorded intent, unit disabled: stopped" "ok" "$(row legacy | cut -d'|' -f2)"
t   "S7 control: no recorded intent, unit enabled: still an error" "error" "$(row legacycrash | cut -d'|' -f2)"
tc  "S8 control: a running agent still reads bound" "channels BOUND" "$(row live)"

# `agent info` reads the same verdict, through its own call in the source.
info_bind() { # <name>
  local name="$1" reg active _chan_declared _cb
  reg=$(cat "$REGISTRY"); active=$(systemctl is-active "5dive-agent@$name")
  eval "$(cut_block '^  _chan_declared=' '|| true)$' "$SRC/cmd_agent.sh")"
  printf '%s' "$_cb"
}
t   "S9 agent info: the same stopped agent reads stopped" "stopped" "$(info_bind off | cut -d'|' -f1)"
t   "S10 control: agent info on a crashed agent is still stale" "stale" "$(info_bind crash | cut -d'|' -f1)"

# The supervisor restarts on `repair`, so a stopped seat must never carry one.
sup_bind() { # <name> <desired>
  local name="$1" desired="$2" type=codex channels=telegram,email active=inactive chan_health
  _sup_channel_repair_history() { echo 0; }
  eval "$(cut_block '^  chan_health=\$(agent_channel_handshake' '|| true)$' "$SRC/cmd_supervisor.sh")"
  printf '%s' "$chan_health"
}
t   "S11 supervisor: no restart for a stopped agent" "stopped|none" "$(sup_bind off stopped | cut -d'|' -f1,3)"
t   "S12 control: a crashed one is still offered its restart" "stale|restart" "$(sup_bind crash running | cut -d'|' -f1,3)"

# ---- V: which plugin's update moved the file -------------------------------
eval "ver_check() { local name=ann user=agent-ann DOCTOR_REPAIR=\${REPAIR:-0}
$(cut_block '^        local manifest_f=.*installed_plugins' '^        fi$' "$SRC/cmd_doctor.sh" | sed "s|\"/home/|\"$TMP/home/|")
}"
doctor_seat_claude_pid() { echo 4242; }
ps() { echo "${UP:-3600}"; }                     # the agent started an hour ago
systemd-run() { echo "$*" >>"$TMP/restarts"; }
M="$TMP/home/agent-ann/.claude/plugins/installed_plugins.json"; mkdir -p "${M%/*}"
manifest() { # <telegram lastUpdated|"">; the file itself is written now, as another plugin's update does
  jq -nc --arg u "$1" --arg now "$(date -u +%FT%T.000Z)" '{plugins:{
    "telegram@5dive-plugins":[{version:"0.5.173"} + (if $u=="" then {} else {lastUpdated:$u} end)],
    "whatsapp@5dive-plugins":[{version:"0.1.0",lastUpdated:$now}]}}' >"$M"
}
ver() { : >"$DOC"; : >"$TMP/restarts"; ver_check; cut -d'|' -f2 "$DOC"; }
manifest "$(date -u -d '-2 hours' +%FT%T.885Z)"
t "V1 only another plugin was updated since the start: no warning" "ok" "$(ver)"
REPAIR=1; r=$(ver); t "V2 ...and --repair restarts nothing" "ok|0" "$r|$(wc -l <"$TMP/restarts")"; REPAIR=0
manifest "$(date -u -d '-10 minutes' +%FT%T.885Z)"
t "V3 control: telegram itself was updated since the start: warns" "warn" "$(ver)"
REPAIR=1; r=$(ver); t "V4 control: ...and --repair restarts it" "warn|1" "$r|$(wc -l <"$TMP/restarts")"; REPAIR=0
manifest ""; t "V5 no update time recorded: no verdict" "" "$(ver)"

# ---- P: the login-check timer is not the agent -----------------------------
# The rows come from the real dispatcher, not from a fixture of its output.
P="$TMP/plug"; mkdir -p "$P/bin"; printf '#!/bin/sh\nexit 0\n' >"$P/bin/browser"; chmod +x "$P/bin/browser"
eval "dispatch_audit() { local verb=browser key=browser@5dive-browser caller=\"\"
$(cut_block '^  if declare -F audit_log .*AUDIT_LOG' '^  fi$' "$SRC/cmd_plugin.sh")
}"
_actor_identity() { echo agent-ann; }; _actor_identity_derived() { echo agent-ann; }; _actor_identity_claim() { :; }
live()  { ( cmd_liveness --json --agent=ann --window=60 ) 2>/dev/null | jq -r '.data.seats[0].verdict'; }
usage_collect() { echo '{"agents":[]}'; }
used()  { ( cmd_agent_activity ann --json ) 2>/dev/null | jq -r '[.data.days[].items[] | select(.kind=="browser") | .count] | add // 0'; }
dispatch_audit probe-all
t  "P0 the timer's run is still in the log, by name" '["verb=browser","plugin=browser@5dive-browser","sub=probe-all"]' "$(jq -c .args "$AUDIT_LOG")"
t  "P1 liveness: a timer run alone is no sign of life" "no-effect" "$(live)"
t  "P2 activity: a timer run is not a browser use" "0" "$(used)"
dispatch_audit do example.com
t  "P3 control: a real browser use reads alive" "alive" "$(live)"
t  "P4 control: ...and is counted, once" "1" "$(used)"
dispatch_audit probe-all
t  "P5 a later timer run hides nothing" "alive|1" "$(live)|$(used)"
: >"$AUDIT_LOG"; dispatch_audit 'Passw0rd-not-a-word'
tnc "P6 an argument that is not a plain word is not logged" "Passw0rd" "$(cat "$AUDIT_LOG")"
t  "P7 ...and such a use still counts" "alive|1" "$(live)|$(used)"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
