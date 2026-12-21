#!/usr/bin/env bash
# DIVE-11084 unit: the agent memory cap is OPT-IN (lodar 2026-12-21).
#   DEFAULT. the seat template sets no Memory* cap.
#   ON.      `5dive config memory-cap=on` writes a drop-in with MemoryMax=90%
#            (a share of RAM, never a fixed size) and a small swap allowance.
#   OFF.     `memory-cap=off` removes the drop-in.
#   BAD.     any other value is refused by the validator.
set -uo pipefail
# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.."
PASS=0; FAIL=0
ok_(){ PASS=$((PASS+1)); printf 'ok   %s\n' "$1"; }
bad_(){ FAIL=$((FAIL+1)); printf 'FAIL %s\n' "$1"; }
TMPD="$(mktemp -d "${TMPDIR:-/tmp}/memcap.XXXXXX")"
trap 'rc=$?; rm -rf "$TMPD"; echo "--- ${FAIL} failure(s)"; echo "HARNESS-RC=$rc"' EXIT

svc=$(awk '/^\[Service\]/{s=1;next} /^\[/{s=0} s' systemd/5dive-agent@.service)
grep -qE '^Memory(Max|High|SwapMax)=' <<<"$svc" \
  && bad_ "DEFAULT: the seat template sets a memory cap" || ok_ "DEFAULT: the seat template sets no memory cap"

export MEMORY_CAP_DROPIN="$TMPD/5dive-agent@.service.d/50-memory-cap.conf" FIVE_NO_DAEMON_RELOAD=1
# shellcheck source=/dev/null
. src/cmd_box_config.sh
_memory_cap_apply on
grep -qx 'MemoryMax=90%' "$MEMORY_CAP_DROPIN" 2>/dev/null && ok_ "ON: drop-in caps each seat at MemoryMax=90%" || bad_ "ON: no MemoryMax=90% drop-in"
grep -qxE 'MemorySwapMax=[0-9]+M' "$MEMORY_CAP_DROPIN" 2>/dev/null && ok_ "ON: drop-in caps swap at a small allowance" || bad_ "ON: no MemorySwapMax"
grep -qE '^MemoryMax=[0-9.]+[KMGT]?$' "$MEMORY_CAP_DROPIN" 2>/dev/null && bad_ "ON: drop-in pins a fixed size" || ok_ "ON: drop-in pins no fixed size"
_memory_cap_apply off
[[ ! -e "$MEMORY_CAP_DROPIN" ]] && ok_ "OFF: drop-in removed" || bad_ "OFF: drop-in still there"
grep -qE 'memory-cap\|memory_cap\) \[\[ "\$v" == on \|\| "\$v" == off \]\]' src/cmd_box_config.sh \
  && ok_ "BAD: validator accepts only on/off" || bad_ "BAD: no on/off validator for memory-cap"
(( FAIL == 0 ))
