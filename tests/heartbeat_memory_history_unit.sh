#!/usr/bin/env bash
# DIVE-9741 unit harness: the heartbeat's periodic memory-history snapshot.
#
# An agent that edits its store with its own file tools commits nothing, so the
# tick snapshots every seat's store and the shared wiki once per cadence. What
# is graded: each seat's snapshot runs AS THAT SEAT (root's objects in a 0700
# history would lock the seat out of its own next commit), the wiki runs as its
# owner, the cadence holds, the off switch holds, and a child that answered
# nothing is COUNTED as could-not-run, never as a snapshot.
#
# MUTANT ARMS (HBH_MUTANT=<name>) must each go RED; the harness drives itself.
# Run: bash tests/heartbeat_memory_history_unit.sh
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; [ -n "${HBH_MUTANT:-}" ] || echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1
SRC=src
SELF="$(pwd)/tests/heartbeat_memory_history_unit.sh"
TMP="$(mktemp -d /tmp/hb-memhist-unit.XXXXXX)"

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok   — $1"; }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL — $1"; }
check(){ if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (want '$3', got '$2')"; fi; }

SWEEP_SRC=$(awk '/^_hb_memory_history_sweep\(\) \{/,/^\}/' "$SRC/cmd_heartbeat.sh")
SEATUSER_SRC=$(awk '/^_hb_consolidate_seat_user\(\) \{/,/^\}/' "$SRC/cmd_heartbeat.sh")
[ -n "$SWEEP_SRC" ] && [ -n "$SEATUSER_SRC" ] || { echo "  FAIL — could not extract the sweep"; exit 1; }
grep -q '^_HB_MEMHIST_EVERY_MIN=' "$SRC/cmd_heartbeat.sh" && ok "the cadence constant is defined in the module" \
  || bad "_HB_MEMHIST_EVERY_MIN is not defined"
grep -q '_hb_memory_history_sweep "\$now" || _hb_log' "$SRC/cmd_heartbeat.sh" && ok "the tick calls the sweep, non-fatally" \
  || bad "the tick does not call _hb_memory_history_sweep under the isolation contract"

mutate() {
  grep -qF -- "$1" <<<"$SWEEP_SRC" || { echo "MUTANT DID NOT APPLY: $HBH_MUTANT" >&2; exit 3; }
  SWEEP_SRC=${SWEEP_SRC/"$1"/"$2"}
}
case "${HBH_MUTANT:-}" in
  "") ;;
  as-root)    mutate 'sudo -n -u "$user" -H "$bin" memory snapshot --store=mine' '"$bin" memory snapshot --store=mine' ;;
  no-cadence) mutate '(( now - last >= every * 60 )) || return 0' ':' ;;
  no-off)     mutate '[[ "${MEMORY_HISTORY:-on}" == "off" ]] && return 0' ':' ;;
  count-rc)   mutate 'else _HB_MEMHIST_FAILED=$((_HB_MEMHIST_FAILED + 1)); fi' 'fi' ;;
  *) echo "unknown mutant" >&2; exit 3 ;;
esac
eval "$SWEEP_SRC"
eval "$SEATUSER_SRC"

_HB_MEMHIST_EVERY_MIN=60
STATE_DIR="$TMP/state"
SELF_BIN="$TMP/fake-5dive"
CALLS="$TMP/calls.log"
cat > "$SELF_BIN" <<'BINEOF'
#!/usr/bin/env bash
printf '%s\t%s\n' "${STUB_USER:-<self>}" "$*" >> "$CALLS"
[ "${STUB_USER:-}" = agent-bob ] && [ -n "${STUB_DEAD_BOB:-}" ] && exit 1
printf '{"ok":true,"data":{"history_on":true,"stores":[{"store":"/s","committed":true,"rev":"abc"}]}}\n'
BINEOF
chmod +x "$SELF_BIN"
export CALLS

_hb_log() { :; }
registry_read() { printf '%s' '{"agents":{"alice":{},"bob":{}}}'; }
timeout() { shift; "$@"; }
sudo()    { local u=""; while [ $# -gt 0 ]; do case "$1" in -u) u="$2"; shift 2;; -n|-H) shift;; *) break;; esac; done
            STUB_USER="$u" "$@"; }
id()      { case "${1:-}" in -un) echo root ;; -u) case "${2:-}" in agent-alice|agent-bob) return 0;; *) return 1;; esac ;; esac; }
WIKI="$TMP/wiki"; mkdir -p "$WIKI"
WIKI_OWNER=agent-community
_memory_wiki_root() { printf '%s\n' "$WIKI"; }
stat()    { [ "$1" = -c ] && [ "$2" = %U ] && { echo "$WIKI_OWNER"; return 0; }; command stat "$@"; }
reset()   { rm -rf "$STATE_DIR"; : > "$CALLS"; unset MEMORY_HISTORY STUB_DEAD_BOB; }
NOW=1000000000

echo "== every seat, as itself, plus the wiki as its owner =="
reset
_hb_memory_history_sweep "$NOW"
check "three snapshots: two seats + the wiki" "$(wc -l < "$CALLS")" "3"
grep -qxF "agent-alice	memory snapshot --store=mine --message=periodic snapshot --json" "$CALLS" \
  && ok "alice's store is snapshotted AS agent-alice" || bad "alice not run as herself: $(cat "$CALLS")"
grep -qxF "agent-bob	memory snapshot --store=mine --message=periodic snapshot --json" "$CALLS" \
  && ok "bob's store is snapshotted AS agent-bob" || bad "bob not run as himself"
grep -qxF "agent-community	memory snapshot --store=wiki --message=periodic snapshot --json" "$CALLS" \
  && ok "the wiki is snapshotted as the wiki dir's owner" || bad "wiki not run as its owner: $(cat "$CALLS")"
grep -q '^<self>' "$CALLS" && bad "a snapshot ran as root" || ok "no snapshot ran as root"
check "commits counted from the children's JSON" "$_HB_MEMHIST_COMMITS" "3"

echo "== cadence and the off switch =="
: > "$CALLS"
_hb_memory_history_sweep "$((NOW + 59*60))"
check "inside the cadence nothing runs" "$(wc -l < "$CALLS")" "0"
_hb_memory_history_sweep "$((NOW + 60*60))"
check "at the cadence it runs again" "$(wc -l < "$CALLS")" "3"
reset; MEMORY_HISTORY=off
_hb_memory_history_sweep "$NOW"
check "MEMORY_HISTORY=off runs nothing" "$(wc -l < "$CALLS")" "0"

echo "== a child that answers nothing is a failure, counted =="
reset; export STUB_DEAD_BOB=1
_hb_memory_history_sweep "$NOW"
check "bob's dead child is counted as could-not-run" "$_HB_MEMHIST_FAILED" "1"
check "the others still count as snapshots" "$_HB_MEMHIST_COMMITS" "2"

echo "== a root-owned wiki (customer box) is snapshotted by root itself =="
reset; WIKI_OWNER=root
_hb_memory_history_sweep "$NOW"
grep -qxF "<self>	memory snapshot --store=wiki --message=periodic snapshot --json" "$CALLS" \
  && ok "root-owned wiki: run directly, no sudo" || bad "root-owned wiki not snapshotted: $(cat "$CALLS")"

echo
echo "heartbeat memory history: $PASS pass, $FAIL fail${HBH_MUTANT:+ (mutant: $HBH_MUTANT)}"
[ -n "${HBH_MUTANT:-}" ] && { [ "$FAIL" -eq 0 ]; exit $?; }

echo "== mutant arms =="
MFAIL=0
for m in as-root no-cadence no-off count-rc; do
  HBH_MUTANT="$m" bash "$SELF" >/dev/null 2>&1; mrc=$?
  if [ "$mrc" -eq 3 ]; then MFAIL=$((MFAIL+1)); echo "  FAIL — mutant $m did not apply"
  elif [ "$mrc" -ne 0 ]; then echo "  ok   — mutant $m goes red"
  else MFAIL=$((MFAIL+1)); echo "  FAIL — mutant $m stayed GREEN"; fi
done
[ "$FAIL" -eq 0 ] && [ "$MFAIL" -eq 0 ]
