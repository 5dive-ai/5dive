#!/usr/bin/env bash
# DIVE-10595 — the nightly update adds Codex to an old box's included AI.
#
# Measured in DIVE-10661 (real-prod e2e of v0.160.0, Hetzner and OVH): a box
# with its Codex route stripped kept it absent through the customer nightly,
# because the nightly runs install.sh --upgrade and never `5dive self-update`,
# the only caller of `account _codex_backfill`. The verb itself is graded by
# tests/dive10595_codex_backfill_unit.sh; this grades install.sh's wiring, by
# running the block it adds against a stub bundle.
#
#  C1  the bundle carries the verb -> install.sh runs `account _codex_backfill`
#      once, and its summary line reaches the log
#  C2  the bundle predates the verb (an older pin) -> nothing runs, nothing printed
#  C3  the verb fails -> a warn naming the manual re-run; install.sh goes on
#  C4  it sits in refresh_managed_files (install AND --upgrade), after the
#      bundle swap, and is not behind the heartbeat-driver opt-out
#  C5  NEGATIVE CONTROL: with the block removed, C1's stub is never called
#
# Throwaway dirs only; no root, no network.
# Run: bash tests/install_codex_backfill_unit.sh
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1
I=install.sh
TMP="$(mktemp -d /tmp/install-codex-backfill-unit.XXXXXX)"

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

# The block under test, read from install.sh so the test cannot drift from it.
BLOCK=$(awk '/# DIVE-10595: a box built before/{p=1} p{print} p && /^  fi$/{exit}' "$I")
[[ -n "$BLOCK" ]] || { bad_t "block not found in $I"; printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"; exit 1; }

# stub <dir> <has-verb:y|n> <rc>: a fake bundle that logs every call.
stub() {
  mkdir -p "$1"
  {
    echo '#!/usr/bin/env bash'
    [[ "$2" == y ]] && echo '# cmd_account_codex_backfill() {'
    echo "printf '%s\n' \"\$*\" >> '$1/calls'"
    echo "echo '  ✓ Codex route backfill: openrouter'"
    echo "exit $3"
  } > "$1/5dive"
  chmod +x "$1/5dive"
}
run_block() { BIN_DIR="$1" bash -c "$2"' ; echo "AFTER-BLOCK"' 2>&1; }

# C1
B="$TMP/c1"; stub "$B" y 0
out=$(run_block "$B" "$BLOCK")
{ [[ "$(cat "$B/calls" 2>/dev/null)" == "account _codex_backfill" ]] \
    && [[ "$out" == *"Codex route backfill: openrouter"* ]] \
    && [[ "$out" != *warn:* ]] && [[ "$out" == *AFTER-BLOCK* ]]; } \
  && ok_t "C1 a bundle with the verb: the backfill runs once and its line reaches the log" \
  || bad_t "C1" "calls=$(cat "$B/calls" 2>/dev/null) out=$out"

# C2
B="$TMP/c2"; stub "$B" n 2
out=$(run_block "$B" "$BLOCK")
{ [[ ! -e "$B/calls" ]] && [[ "$out" == AFTER-BLOCK ]]; } \
  && ok_t "C2 an older pin without the verb: nothing runs, nothing printed" \
  || bad_t "C2" "calls=$(cat "$B/calls" 2>/dev/null) out=$out"

# C3
B="$TMP/c3"; stub "$B" y 1
out=$(run_block "$B" "$BLOCK")
{ [[ -e "$B/calls" ]] && [[ "$out" == *"warn: Codex on the included AI was not added; run 'sudo 5dive account _codex_backfill'"* ]] \
    && [[ "$out" == *AFTER-BLOCK* ]]; } \
  && ok_t "C3 the verb fails: one warn naming the re-run, and install.sh carries on" \
  || bad_t "C3" "out=$out"

# C4 — placement.
RMF=$(awk '/^refresh_managed_files\(\) \{/{p=1} p{print} p && /^\}$/{exit}' "$I")
swap_ln=$(grep -n 'cmd_heartbeat_install' <<<"$RMF" | head -1 | cut -d: -f1)
cb_ln=$(grep -n 'cmd_account_codex_backfill' <<<"$RMF" | head -1 | cut -d: -f1)
{ [[ -n "$cb_ln" ]] && [[ -n "$swap_ln" ]] && (( cb_ln > swap_ln )) \
    && ! grep -q 'heartbeat-driver.off' <<<"$BLOCK" \
    && [[ $(grep -c '^  refresh_managed_files$\|^refresh_managed_files$' "$I") -ge 2 ]]; } \
  && ok_t "C4 inside refresh_managed_files (install and --upgrade), after the bundle swap, not behind the driver opt-out" \
  || bad_t "C4" "swap_ln=$swap_ln cb_ln=$cb_ln"

# C5 — negative control: the same stub, with the block taken out, is never called.
B="$TMP/c5"; stub "$B" y 0
run_block "$B" ":" >/dev/null
[[ ! -e "$B/calls" ]] \
  && ok_t "C5 negative control: without the block the stub is never called (C1 is not vacuous)" \
  || bad_t "C5" "called without the block"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
