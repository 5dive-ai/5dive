#!/usr/bin/env bash
# DIVE-9650 — the early quota-reset probe and the resume after a wall, for CODEX
# seats.
#
# What the row needs, and the arm that closes each:
#   A. the reading a Codex probe decides on is the seat's own rollout, and only
#      a seat walled BEFORE its printed reset is probed, once per login;
#   B. the turn is `codex exec --ephemeral` AS THE SEAT, and its echoed prompt
#      can never be read as a served turn (MUTANT: unredacted, an auth error
#      beside the echoed prompt reads `live`);
#   C. a served probe releases every walled seat on that login WITHOUT a
#      restart, through the un-park, and an operator park outranks it;
#   D. the resume: after the release the rollout still says "refused, resets at
#      <printed>". The arm that separates the trees is the supervisor's join on
#      the SAME rollout before and after: `live` (re-park) without the record,
#      `lapsed` (resume) with it. A stale record never hides a newer wall.
#
# Fixture-only: no provider, no sudo, no systemd, no live registry.
# Run: bash tests/heartbeat_codex_quota_probe_unit.sh
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src
TMP="$(mktemp -d /tmp/hb-cx-qprobe.XXXXXX)"

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh lib/quota_wall.sh lib/codex_quota.sh \
         cmd_auth.sh cmd_task.sh cmd_org.sh cmd_project.sh cmd_account.sh \
         cmd_supervisor.sh cmd_heartbeat.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
set +e
STATE_DIR="$TMP"
CODEX_EARLY_RESET_DIR="$TMP/early"

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok   — $1"; }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL — $1"; }
check(){ if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (want '$3', got '$2')"; fi; }
grepok(){ if grep -qF -- "$2" "$3" 2>/dev/null; then ok "$1"; else bad "$1 (no '$2' in $3)"; fi; }
US=$'\037'
field() { tr "$US" '\n' | sed -n "${1}p"; }

# MUTANT=<n> loads tests/mutants/DIVE-9650.sh and applies mutant_<n>.
if [[ -n "${MUTANT:-}" ]]; then
  . tests/mutants/DIVE-9650.sh && "mutant_${MUTANT}" && echo "  (MUTANT ${MUTANT} applied)"
fi
for f in codex_quota_early_reset_mark codex_quota_early_reset_get codex_quota_with_early \
         codex_quota_read_seat _hb_quota_probe_codex_walled _hb_quota_probe_run_codex \
         _hb_quota_probe_release_codex _hb_quota_probe_codex_pass _sup_codex_quota_join; do
  declare -F "$f" >/dev/null || { bad "$f is not defined by the module"; echo "PASS=$PASS FAIL=$FAIL"; exit 1; }
done
ok "every function the row adds is defined by the sourced modules"

NOW=1789369000
R5H=$((NOW + 3600))           # the printed reset: an hour ahead
R7D=$((NOW + 400000))
WALL=$((NOW - 600))           # the refusal, ten minutes ago
iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%S.000Z; }
tc() { printf '{"timestamp":"%s","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":%s,"window_minutes":300,"resets_at":%s},"secondary":{"used_percent":%s,"window_minutes":10080,"resets_at":%s},"plan_type":"plus"}}}\n' "$(iso "$1")" "$2" "$3" "$4" "$5"; }
tc_premium() { printf '{"timestamp":"%s","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"premium","primary":null,"secondary":null}}}\n' "$(iso "$1")"; }
done_ok()  { printf '{"timestamp":"%s","type":"event_msg","payload":{"type":"task_complete","last_agent_message":"ok"}}\n' "$(iso "$1")"; }
done_err() { printf '{"timestamp":"%s","type":"event_msg","payload":{"type":"task_complete","error":{"message":"You have hit your usage limit. try again at 7:00 AM.","codex_error_info":"usage_limit_exceeded"}}}\n' "$(iso "$1")"; }
seat() { local d="$TMP/home/agent-$1/.codex/sessions/2026/09/14"; rm -rf "$TMP/home/agent-$1"; mkdir -p "$d"; cat >"$d/rollout-2026-09-14T00-00-00-x.jsonl"; }
walled_rollout() { { tc $((WALL - 60)) 99 "$R5H" 40 "$R7D"; tc_premium "$WALL"; done_err "$WALL"; } | seat "$1"; }
home_of() { printf '%s/home/agent-%s' "$TMP" "$1"; }

echo "== D. the early-reset record, folded into the measurement =="
walled_rollout cx1
M=$(codex_quota_read "$(home_of cx1)")
check "the plain reading is exhausted on the printed reset" \
  "$(codex_quota_state "$M" "$NOW" | field 1)|$(codex_quota_state "$M" "$NOW" | field 4)" "exhausted|$R5H"
E=$((NOW - 60))
F=$(codex_quota_with_early "$M" "$E")
check "a probe served AFTER the refusal is folded in" "$(jq -r '.earlyResetAt' <<<"$F")" "$E"
check "and the state is recovered at the measured instant, not the printed one" \
  "$(codex_quota_state "$F" "$NOW" | field 1)|$(codex_quota_state "$F" "$NOW" | field 4)" "recovered|$E"
check "a probe from BEFORE the refusal is inert (it answered an older wall)" \
  "$(codex_quota_with_early "$M" $((WALL - 1)) | jq -r '.earlyResetAt // "none"')" "none"
check "a non-numeric record is inert and the measurement passes through unchanged" \
  "$(codex_quota_with_early "$M" "x1")" "$M"
{ tc $((NOW - 100)) 20 "$R5H" 40 "$R7D"; done_ok $((NOW - 90)); } | seat cxok
MO=$(codex_quota_read "$(home_of cxok)")
check "a seat whose newest turn was SERVED never carries the record" \
  "$(codex_quota_with_early "$MO" "$NOW" | jq -r '.earlyResetAt // "none"')" "none"
check "the account row reports the early-reset window rolled (0), not 99" \
  "$(codex_quota_ratelimits "$F" "$NOW" | jq -r '.fiveHourPct')" "0"
check "and the untouched 7d window keeps its reading" \
  "$(codex_quota_ratelimits "$F" "$NOW" | jq -r '.sevenDayPct')" "40"

echo "== D. the record on disk =="
check "an unsafe seat name is refused" "$(codex_quota_early_reset_mark '../x' "$NOW"; echo $?)" "1"
codex_quota_early_reset_mark cx1 "$E"
check "mark then get round-trips" "$(codex_quota_early_reset_get cx1)" "$E"
check "a seat with no record reads nothing" "$(codex_quota_early_reset_get cx9)" ""
check "codex_quota_read_seat folds it" \
  "$(codex_quota_read_seat cx1 "$(home_of cx1)" | jq -r '.earlyResetAt')" "$E"
rm -f "$TMP/early/cx1"

echo "== D. the supervisor join on the SAME rollout: re-park vs resume =="
J() { _sup_codex_quota_join "$1" "$NOW" "" unknown "" "" | tr '\037' '|'; }
check "without the record: live on the printed reset (the next tick RE-PARKS)" \
  "$(J "$M" | cut -d'|' -f1-2)" "live|$R5H"
check "with it: lapsed at the measured instant, wall cleared (the seat resumes)" \
  "$(J "$F")" "lapsed|$E|"
# A new wall after the probe: the old record must not hide it.
{ tc $((WALL - 60)) 99 "$R5H" 40 "$R7D"; done_err "$WALL"; tc $((NOW - 50)) 99 "$R5H" 40 "$R7D"; done_err $((NOW - 30)); } | seat cx2
codex_quota_early_reset_mark cx2 $((NOW - 120))
check "a refusal NEWER than the record reads exhausted again (a stale record never hides a wall)" \
  "$(codex_quota_state "$(codex_quota_read_seat cx2 "$(home_of cx2)")" "$NOW" | field 1)" "exhausted"

echo "== B. the turn, and reading it back =="
_SUP_QUOTA_PAT_SRC="$(sed -n "s/^\[\[ -n \"\$_SUP_QUOTA_PAT\" \]\] || _SUP_QUOTA_PAT='\(.*\)'$/\1/p" src/cmd_supervisor.sh)"
CL() { printf '%s' "$1" | _SUP_QUOTA_PAT="$_SUP_QUOTA_PAT_SRC" _hb_quota_probe_classify FIVEDIVEQUOTAPROBEOK; }
# The served shape, measured live on poke-two 2026-11-30 (codex-cli 0.172.0):
# the transcript ECHOES the prompt, and the reply comes back after it.
SERVED=$'user\nReply with exactly this word and nothing else: [probe-word]\ncodex\n[probe-word]\ntokens used\n2,152\n[probe-word]\n\nFIVEDIVEQUOTAPROBEOK'
check "the measured served transcript (redacted) + its -o reply reads live" "$(CL "$SERVED")" "live"
check "Codex's own wall text reads walled" \
  "$(CL $'user\nReply ... [probe-word]\nERROR: You\'ve hit your usage limit. Upgrade to Pro or try again at 7:00 AM.\n')" "walled"
AUTHFAIL_RED=$'user\nReply with exactly this word and nothing else: [probe-word]\nERROR: unexpected status 401 Unauthorized\n'
check "an auth failure beside the REDACTED echo reads unknown" "$(CL "$AUTHFAIL_RED")" "unknown"
check "MUTANT: the same failure with the echo NOT redacted reads live (redaction is load-bearing)" \
  "$(CL "${AUTHFAIL_RED//\[probe-word\]/FIVEDIVEQUOTAPROBEOK}")" "live"
# The built command: as the seat, ephemeral, no user config, reply from -o,
# the sentinel redacted out of the transcript.
CMDOUT=$( _hb_quota_probe_seat_user() { printf 'agent-%s' "$1"; }
          auth_probe_output() { printf 'TYPE=%s PROFILE=%s USER=%s\n%s\n' "$1" "$2" "$5" "$4"; }
          _HB_QUOTA_PROBE_SENTINEL=FIVEDIVEQUOTAPROBEOK _hb_quota_probe_run_codex cx1 acctA )
grepok "the probe runs as the seat's own user, under its login" "TYPE=codex PROFILE=acctA USER=agent-cx1" <(printf '%s' "$CMDOUT")
for flag in "exec --ephemeral" "--ignore-user-config" "-s read-only" '-o "$f"' "sed 's/FIVEDIVEQUOTAPROBEOK/[probe-word]/g'"; do
  grepok "the probe command carries: $flag" "$flag" <(printf '%s' "$CMDOUT")
done
# auth_probe_output: default user unchanged; a bad run-as never reaches sudo.
AP=$( sudo() { printf 'SUDO %s %s\n' "$1" "$2"; }
      auth_probe_output codex "" 5 "true"; auth_probe_output codex "" 5 "true" agent-cx1
      auth_probe_output codex "" 5 "true" 'root;id'; echo "rc=$?" )
grepok "auth_probe_output still runs as claude by default" "SUDO -u claude" <(printf '%s' "$AP")
grepok "and as the named seat when asked" "SUDO -u agent-cx1" <(printf '%s' "$AP")
grepok "an unsafe run-as is refused (rc 2) before sudo" "rc=2" <(printf '%s' "$AP")

echo "== A + C. the pass =="
# Logins: acctA has two walled seats (cx1, cx3), acctB one walled seat whose
# printed reset has passed (cxlate), a claude seat is walled too, cxok is fine.
walled_rollout cx3
{ tc $((NOW - 9000)) 99 $((NOW - 100)) 40 "$R7D"; done_err $((NOW - 8000)); } | seat cxlate
REG='{"agents":{"cx1":{"type":"codex","authProfile":"acctA"},"cx3":{"type":"codex","authProfile":"acctA"},
                "cxlate":{"type":"codex","authProfile":"acctB"},"cxok":{"type":"codex","authProfile":"acctC"},
                "cl":{"type":"claude","authProfile":"walled"}}}'
drive() {  # [PROBE_OUT] [PARKED] — echoes "<fired> <reset> <walled> <unknown> <skipped>"
  ( : >"$TMP/log"; : >"$TMP/probed"; : >"$TMP/unparked"; : >"$TMP/restarts"; rm -rf "$TMP/early"
    db() { printf 'cx1\ncx3\ncxlate\ncl\n'; }
    _hb_log() { printf '%s\n' "$*" >>"$TMP/log"; }
    _HB_QUOTA_PROBE_HOME_ROOT="$TMP/home"
    _hb_quota_probe_run_codex() { printf '%s %s\n' "$1" "$2" >>"$TMP/probed"; printf '%s' "${1:+$PROBE_OUT}"; }
    _hb_quota_probe_correct_deadline() { printf '1'; }
    [[ "${MUTANT:-}" == 4 ]] || _hb_agent_is_parked() { [[ " ${PARKED:-} " == *" $1 "* ]]; }
    _hb_quota_unpark() { printf '%s %s\n' "$1" "$2" >>"$TMP/unparked"; }
    systemctl() { printf '%s\n' "$*" >>"$TMP/restarts"; }
    _HB_QPROBE_FIRED=0; _HB_QPROBE_SKIPPED=0; _HB_QPROBE_RESET=0; _HB_QPROBE_UNKNOWN=0; _HB_QPROBE_WALLED=0
    _hb_quota_probe_codex_pass "$NOW" "$REG" "$(date +%s)" 180
    printf '%s %s %s %s %s\n' "$_HB_QPROBE_FIRED" "$_HB_QPROBE_RESET" "$_HB_QPROBE_WALLED" \
      "$_HB_QPROBE_UNKNOWN" "$_HB_QPROBE_SKIPPED" )
}
check "only codex seats are listed, grouped by login" \
  "$( db() { printf 'cx1\ncx3\ncxlate\ncl\n'; }; _hb_quota_probe_codex_walled "$REG" | tr '\t\n' ':,' )" \
  "acctA:cx1,acctA:cx3,acctB:cxlate,"
PROBE_OUT=$'ERROR: You\'ve hit your usage limit. try again at 7:00 AM.'
check "still walled: ONE probe for the two-seat login, the past-reset login skipped" "$(drive)" "1 0 1 0 1"
check "the probe ran as one seat of acctA" "$(cat "$TMP/probed")" "cx1 acctA"
grepok "the past-reset login is left to the un-park, and the log says so" "the heartbeat's own un-park owns that transition" "$TMP/log"
check "a walled probe releases nobody" "$(wc -l <"$TMP/unparked")" "0"
grepok "the cost is stated" "SPENDING ONE SHORT TURN" "$TMP/log"

PROBE_OUT="$SERVED"
check "served: counted as an early reset" "$(drive)" "1 1 0 0 1"
check "BOTH seats on the login are handed to the un-park, zero grace" "$(tr '\n' ',' <"$TMP/unparked")" "cx1 0,cx3 0,"
check "and NOTHING is restarted (a codex seat does not wait on its own clock)" "$(wc -l <"$TMP/restarts")" "0"
check "the measured instant is recorded for each seat" \
  "$(cat "$TMP/early/cx1" "$TMP/early/cx3" 2>/dev/null | tr '\n' ' ')" "$NOW $NOW "
grepok "the log names it an early reset" "codex login 'acctA' EARLY RESET" "$TMP/log"

PARKED="cx3"
drive >/dev/null
check "an operator-parked seat keeps its record but is NOT woken" "$(tr '\n' ',' <"$TMP/unparked")" "cx1 0,"
grepok "and the log says why" "parked by operator intent" "$TMP/log"
PARKED=""

PROBE_OUT=""
check "an empty probe is could-not-determine: nothing released, nothing recorded" \
  "$(drive)|$(wc -l <"$TMP/unparked")|$(ls "$TMP/early" 2>/dev/null | wc -l)" "1 0 0 1 1|0|0"

echo "== the pass is wired into the hourly sweep =="
check "the sweep calls the codex pass after the claude loop" \
  "$(awk '/^_hb_quota_probe_sweep\(\) \{/,/^\}/' src/cmd_heartbeat.sh | grep -c '_hb_quota_probe_codex_pass "\$now" "\$reg" "\$started" "\$budget"')" "1"
check "the supervisor reads the seat-aware measurement" \
  "$(grep -c 'codex_quota=$(codex_quota_read_seat "$name" "$home")' src/cmd_supervisor.sh)" "1"
check "the account snapshot reads it too" \
  "$(grep -c 'codex_quota_ratelimits "$(codex_quota_read_seat "$agent"' src/cmd_account.sh)" "1"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
