#!/usr/bin/env bash
# DIVE-11121 — `agent send --wake` from a seat that cannot `sudo -u` the target
# (a2a_needs_scoped) goes through require_root, like every other root-only verb:
#   * a seat whose sudo grant covers `5dive agent send … --wake` is RE-RUN under
#     `sudo -n 5dive <same argv>` (a customer's admin seat on cli-root had 334
#     cron alerts refused by a bare fail that never asked sudo);
#   * a seat without that grant (only the a2a `_deliver` grant) is still refused,
#     with require_root's message — not the old untrue "holds only the a2a grant"
#     line, which it printed to the first kind of seat too.
#
# Each arm runs the REAL cmd_send and the REAL require_root in a fresh bash
# process (require_root execs only at BASH_SUBSHELL 0, and an exec must not take
# the harness with it). Only the boundaries are stubbed: sudo is a script that
# answers `-n -l` from ALLOW and records an exec; a2a_needs_scoped is forced on.
#   bash tests/agent_send_wake_elevation_unit.sh
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
# shellcheck disable=SC2154
trap 'rc=$?; rm -rf "${TMPD:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1
REPO=$PWD

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

TMPD=$(mktemp -d)
A2A_ROUND_LEDGER="$TMPD/ledger"; export A2A_ROUND_LEDGER

# Fake sudo: `-n -l <bin> <argv…>` is the policy probe (ALLOW=1 admits it);
# `-n <bin> <argv…>` is the re-exec — record its argv and stop there.
cat >"$TMPD/sudo" <<'SH'
#!/usr/bin/env bash
if [[ "$1" == -n && "$2" == -l ]]; then
  printf 'PROBE %s\n' "${*:3}" >>"$FAKE_LOG"
  [[ "${ALLOW:-0}" == 1 ]]; exit
fi
if [[ "$1" == -n ]]; then printf 'REEXEC %s\n' "${*:2}" >>"$FAKE_LOG"; exit 0; fi
# anything else (sudo -u agent-x … from deeper paths) — deny, never reached here
exit 1
SH
chmod +x "$TMPD/sudo"

# The driver IS the "5dive binary" for require_root's `$0 -ef $FIVE_ROOT_BIN`.
cat >"$TMPD/driver.sh" <<SH
#!/usr/bin/env bash
set -uo pipefail
export FIVEDIVE_SUDO="$TMPD/sudo" FIVEDIVE_BIN="\$0" FIVE_ROOT_ASKING=1
cd "$REPO"
source src/header.sh
source src/lib/error_codes.sh
source src/lib/output.sh
source src/lib/validation.sh
source src/cmd_agent_runtime.sh
a2a_needs_scoped()      { return 0; }
require_agent()         { :; }
_owner_is_send_target() { return 1; }
_team_self_send()       { echo "REACHED-PAST-WAKE-GATE"; return 0; }
FIVE_ARGV=(agent send ada --message=ping --wake)
cmd_send ada --message=ping --wake
echo "RETURNED rc=\$?"
SH

run_arm() { # <ALLOW> → sets OUT ERR LOG RC
  : >"$TMPD/log"
  ALLOW="$1" FAKE_LOG="$TMPD/log" bash "$TMPD/driver.sh" >"$TMPD/out" 2>"$TMPD/err"
  RC=$?; OUT=$(<"$TMPD/out"); ERR=$(<"$TMPD/err"); LOG=$(<"$TMPD/log")
}

# Arm 1 — the grant covers it: re-run under sudo with the caller's own argv.
run_arm 1
if [[ "$LOG" == *"REEXEC $TMPD/driver.sh agent send ada --message=ping --wake"* && "$RC" == 0 ]]; then
  ok_t 'A1 a seat whose sudo grant covers --wake is re-run under sudo -n with the same argv'
else
  bad_t 'A1 granted seat was not re-run under sudo' "rc=$RC log=[$LOG] err=[$ERR]"
fi
[[ "$LOG" == *"PROBE $TMPD/driver.sh agent send ada --message=ping --wake"* ]] \
  && ok_t 'A2 the grant is asked with sudo -n -l on the exact argv, not assumed' \
  || bad_t 'A2 no policy probe on the exact argv' "log=[$LOG]"
[[ "$ERR" != *"holds only the a2a delivery grant"* ]] \
  && ok_t 'A3 the granted seat is not told it holds only the a2a grant' \
  || bad_t 'A3 granted seat still gets the untrue a2a-grant refusal' "$ERR"

# Arm 2 (negative control) — only the a2a _deliver grant: still refused, exit 10.
run_arm 0
if [[ "$RC" == "$(. src/lib/error_codes.sh; echo "$E_PERMISSION")" && "$LOG" != *REEXEC* && "$OUT" != *REACHED-PAST-WAKE-GATE* ]]; then
  ok_t 'A4 a seat without the grant is still refused (E_PERMISSION), nothing re-run, nothing sent'
else
  bad_t 'A4 ungranted seat was not refused' "rc=$RC out=[$OUT] log=[$LOG]"
fi
[[ "$ERR" == *"must run as root, and this agent does not have it"* ]] \
  && ok_t 'A5 the refusal is require_root'"'"'s accurate one' \
  || bad_t 'A5 refusal text' "$ERR"

printf 'agent_send_wake_elevation_unit: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
