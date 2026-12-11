#!/usr/bin/env bash
# DIVE-10398 — the nightly update re-checks workers' clean-start mode.
#
# Measured in DIVE-10395 (real-prod e2e of v0.157.1): a managed box's nightly runs
# install.sh --upgrade and never `5dive self-update`, so the fresh-sync that
# self-update runs (DIVE-10326) never reached a box's EXISTING workers: 0
# fresh-sync lines in the nightly log, the chat worker still fresh=off. The verb
# itself is graded by tests/heartbeat_fresh_default_unit.sh R1-R6; this grades
# install.sh's wiring, by running the block it adds against a stub bundle.
#
#  S1  the bundle carries the verb -> install.sh runs `heartbeat fresh-sync`
#      once, and the verb's own lines reach the log
#  S2  the bundle predates the verb -> nothing runs, nothing is printed
#  S3  the verb fails -> a warn naming the manual re-run; install.sh goes on
#  S4  it sits in refresh_managed_files (install AND --upgrade), runs after the
#      bundle swap, and is not tied to the heartbeat-driver opt-out
#  S5  NEGATIVE CONTROL: with the block removed, S1's stub is never called
#
# Throwaway dirs only; no root, no network.
# Run: bash tests/install_fresh_sync_unit.sh
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1
I=install.sh
TMP="$(mktemp -d /tmp/install-fresh-sync-unit.XXXXXX)"

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

# The block under test, read from install.sh so the test cannot drift from it.
BLOCK=$(awk '/# DIVE-10398: re-check each seat/{p=1} p{print} p && /^  fi$/{exit}' "$I")
[[ -n "$BLOCK" ]] || { bad_t "block not found in $I"; printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"; exit 1; }

# stub <dir> <has-verb:y|n> <rc>: a fake bundle that logs every call.
stub() {
  mkdir -p "$1"
  {
    echo '#!/usr/bin/env bash'
    [[ "$2" == y ]] && echo '# cmd_heartbeat_fresh_sync() {'
    echo "printf '%s\n' \"\$*\" >> '$1/calls'"
    echo "echo \"heartbeat for 'e2ework': fresh=on (reports to e2e10395)\" >&2"
    echo "echo '  ✓ heartbeat fresh-sync: 1 of 2 default-mode seat(s) changed'"
    echo "exit $3"
  } > "$1/5dive"
  chmod +x "$1/5dive"
}
run_block() { BIN_DIR="$1" bash -c "$2"' ; echo "AFTER-BLOCK"' 2>&1; }

# S1
B="$TMP/s1"; stub "$B" y 0
out=$(run_block "$B" "$BLOCK")
{ [[ "$(cat "$B/calls" 2>/dev/null)" == "heartbeat fresh-sync" ]] \
    && [[ "$out" == *"fresh=on"* ]] && [[ "$out" == *"heartbeat fresh-sync: 1 of 2"* ]] \
    && [[ "$out" != *warn:* ]] && [[ "$out" == *AFTER-BLOCK* ]]; } \
  && ok_t "S1 a bundle with the verb: fresh-sync runs once and its lines reach the log" \
  || bad_t "S1" "calls=$(cat "$B/calls" 2>/dev/null) out=$out"

# S2
B="$TMP/s2"; stub "$B" n 0
out=$(run_block "$B" "$BLOCK")
{ [[ ! -e "$B/calls" ]] && [[ "$out" == AFTER-BLOCK ]]; } \
  && ok_t "S2 a bundle that predates the verb: nothing runs, nothing printed" \
  || bad_t "S2" "calls=$(cat "$B/calls" 2>/dev/null) out=$out"

# S3
B="$TMP/s3"; stub "$B" y 3
out=$(run_block "$B" "$BLOCK")
{ [[ -e "$B/calls" ]] && [[ "$out" == *"warn: worker clean-start re-check did not finish; run 'sudo 5dive heartbeat fresh-sync'"* ]] \
    && [[ "$out" == *AFTER-BLOCK* ]]; } \
  && ok_t "S3 the verb fails: one warn naming the re-run, and install.sh carries on" \
  || bad_t "S3" "out=$out"

# S4 — placement.
RMF=$(awk '/^refresh_managed_files\(\) \{/{p=1} p{print} p && /^\}$/{exit}' "$I")
swap_ln=$(grep -n 'cmd_heartbeat_install' <<<"$RMF" | head -1 | cut -d: -f1)
fs_ln=$(grep -n 'cmd_heartbeat_fresh_sync' <<<"$RMF" | head -1 | cut -d: -f1)
{ [[ -n "$fs_ln" ]] && [[ -n "$swap_ln" ]] && (( fs_ln > swap_ln )) \
    && ! grep -q 'heartbeat-driver.off' <<<"$BLOCK" \
    && [[ $(grep -c '^  refresh_managed_files$\|^refresh_managed_files$' "$I") -ge 2 ]]; } \
  && ok_t "S4 inside refresh_managed_files (install and --upgrade), after the bundle swap, not behind the driver opt-out" \
  || bad_t "S4" "swap_ln=$swap_ln fs_ln=$fs_ln"

# S5 — negative control: the same stub, with the block taken out, is never called.
B="$TMP/s5"; stub "$B" y 0
run_block "$B" ":" >/dev/null
[[ ! -e "$B/calls" ]] \
  && ok_t "S5 negative control: without the block the stub is never called (S1 is not vacuous)" \
  || bad_t "S5" "called without the block"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
