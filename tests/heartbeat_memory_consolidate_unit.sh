#!/usr/bin/env bash
# DIVE-3628 unit harness for _hb_memory_consolidate_sweep — THE SCHEDULER.
#
# The verb was already covered by tests/memory_consolidate_unit.sh. What was
# never covered, and what quinn bounced iteration 1 for, is that anything FIRES
# it: "a verb with no scheduler is not an async pipeline". So every arm here is
# about the firing decision, not about distillation.
#
# The arms that matter are the ones that would let COST run away, because that is
# the failure this sweep is one tick away from at all times (the tick fires every
# 5 minutes; a distiller call costs real money and takes ~35s):
#   - the cadence gate is proved by a SECOND call in the same window making no
#     further invocation — a gate that let everything through would still pass a
#     "did it run at all" arm.
#   - the stamp is written BEFORE the run, proved by a distiller that FAILS
#     still leaving a stamp. Stamping after would re-enter a wedged pass on
#     every tick and multiply the spend by however many ticks it outlives.
#   - the off switch is proved by zero invocations, not by a flag being read.
#   - a failing seat is proved to be COUNTED, not swallowed: a fleet auth lapse
#     must not read as a quiet box (the same succeeding-in-appearance trap the
#     verb's own DISTILLER FAILED class exists for).
# Run: bash tests/heartbeat_memory_consolidate_unit.sh
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src
TMP="$(mktemp -d /tmp/hb-consol-unit.XXXXXX)"

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok   — $1"; }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL — $1"; }
check(){ if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (want '$3', got '$2')"; fi; }

# --- Extract the sweep + its constants from the module ------------------------
# cmd_heartbeat.sh is ~4000 lines and sourcing it whole drags in a registry, a
# DB and root checks. The sweep is self-contained, so the harness lifts exactly
# it. Extraction is ASSERTED (not assumed): if the function is renamed or moved,
# this harness fails loudly instead of testing an empty string and going green.
SWEEP_SRC=$(awk '/^_hb_memory_consolidate_sweep\(\) \{/,/^\}/' "$SRC/cmd_heartbeat.sh")
if [ -z "$SWEEP_SRC" ]; then
  echo "  FAIL — could not extract _hb_memory_consolidate_sweep from $SRC/cmd_heartbeat.sh"
  echo "PASS=0 FAIL=1"; exit 1
fi
# DIVE-4562 iteration 2: the sweep now shares its seat-user resolution with the
# reap, so the helper comes across too. Asserted, not assumed — the sweep calls
# it, so a silently-empty extraction would take every seat out of the loop and
# still report "0 failures".
SEATUSER_SRC=$(awk '/^_hb_consolidate_seat_user\(\) \{/,/^\}/' "$SRC/cmd_heartbeat.sh")
if [ -z "$SEATUSER_SRC" ]; then
  echo "  FAIL — could not extract _hb_consolidate_seat_user from $SRC/cmd_heartbeat.sh"
  echo "PASS=0 FAIL=1"; exit 1
fi
grep -q '^_HB_CONSOLIDATE_EVERY_MIN=' "$SRC/cmd_heartbeat.sh" \
  && ok "the cadence constant _HB_CONSOLIDATE_EVERY_MIN is defined in the module" \
  || bad "_HB_CONSOLIDATE_EVERY_MIN is not defined in the module"
grep -q '^_HB_CONSOLIDATE_TIMEOUT_S=' "$SRC/cmd_heartbeat.sh" \
  && ok "the timeout constant _HB_CONSOLIDATE_TIMEOUT_S is defined in the module" \
  || bad "_HB_CONSOLIDATE_TIMEOUT_S is not defined in the module"
grep -q '^_HB_CONSOLIDATE_NOTX_AFTER=' "$SRC/cmd_heartbeat.sh" \
  && ok "the not-transacting threshold _HB_CONSOLIDATE_NOTX_AFTER is defined in the module (DIVE-4562)" \
  || bad "_HB_CONSOLIDATE_NOTX_AFTER is not defined in the module"

eval "$SWEEP_SRC"
eval "$SEATUSER_SRC"
_HB_CONSOLIDATE_EVERY_MIN=360
_HB_CONSOLIDATE_TIMEOUT_S=300
_HB_CONSOLIDATE_NOTX_AFTER=4
STATE_DIR="$TMP/state"
# DIVE-4648: the sweep now also sources the SHARED connector, so the harness has
# to own that path. Pinning it into $TMP is not tidiness — left unset the sweep
# falls back to /etc/5dive/connectors/anthropic.env, which on a real box EXISTS
# and is group-readable by the user running the tests. Every arm below would
# then be handed a live production token: the "no auth file" control would go
# red for the right reason and the wrong one at once, and a real credential
# would be written into $TOKEN_SEEN under /tmp.
CONNECTORS_DIR="$TMP/connectors"
SELF_BIN="$TMP/fake-5dive"
CALLS="$TMP/calls.log"
# The far end of the sudo payload. It records whether the seat's token actually
# ARRIVED in its environment — the half of the fix an argv grep cannot see — and
# then speaks the JSON the sweep grades.
export TOKEN_SEEN="$TMP/token-seen"
cat > "$SELF_BIN" <<'BINEOF'
#!/usr/bin/env bash
printf '%s\n' "${CLAUDE_CODE_OAUTH_TOKEN:-<absent>}" >> "$TOKEN_SEEN"
# DIVE-9653: the argv the CLI was handed, per seat, so the harness can see
# whether a Codex seat was told it is one.
[ -n "${ARGV_SEEN:-}" ] && printf '%s\t%s\n' "${STUB_USER:-}" "$*" >> "$ARGV_SEEN"
# DIVE-6287: one seat can be given its own answer (STUB_OUT_BOB/STUB_RC_BOB) so
# a codex seat and a broken Claude seat can sit in the same sweep.
if [ "${STUB_USER:-}" = agent-bob ] && [ -n "${STUB_OUT_BOB+x}" ]; then
  printf '%s' "$STUB_OUT_BOB"; exit "${STUB_RC_BOB:-0}"
fi
printf '%s' "${STUB_OUT:-}"
exit "${STUB_RC:-0}"
BINEOF
chmod +x "$SELF_BIN"

_hb_log() { :; }
# The default-value expansion here used to leave a stray `\}}` glued onto the
# JSON, so EVERY arm ran against a registry that does not parse. Nothing noticed:
# the sweep only ever read it with `jq -r ... 2>/dev/null` inside `$( )`, which
# prints the keys and then throws away the parse error. `jq -e` does not, so
# DIVE-4562's reap tripped over it. Keep the default in a variable.
_REG_DEFAULT='{"agents":{}}'
registry_read() { printf '%s' "${REG:-$_REG_DEFAULT}"; }
# Stub the whole invocation chain. `timeout` and `sudo` are the two commands the
# sweep shells out through, so both are replaced by recorders — otherwise a
# "green" arm could be green because sudo refused.
timeout() { shift; "$@"; }
# DIVE-3711 iteration 2 (quinn): the recorder now RUNS the payload it recorded.
# The previous version returned STUB_OUT itself, so `bash -c '<payload>' _ <authenv>
# <selfbin>` was never executed — and deleting the whole auth fix out of the
# payload survived 52/52, because the authenv path stayed on the command line as
# a now-unused positional. A grep over an argv proves a string was PASSED, never
# that it was USED. So: strip sudo's own flags, record the argv as before, then
# exec the real `bash -c`. STUB_OUT/STUB_RC are exported and spoken by $SELF_BIN
# at the far end, which is where the CLI would be.
sudo()    { local u=""; while [ $# -gt 0 ]; do case "$1" in -u) u="$2"; shift 2;; -n|-H) shift;; *) break;; esac; done
            printf '%s\t%s\n' "$u" "$*" >> "$CALLS"
            STUB_USER="$u" "$@"; }
id()      { case "${2:-}" in agent-alice|agent-bob) return 0;; *) return 1;; esac; }

REG='{"agents":{"alice":{},"bob":{}}}'
# Default: a healthy pass that actually produced something. Every arm that is
# not about failure inherits this, so "green" means "the sweep saw atoms".
_STUB_OK='{"ok":true,"data":{"atoms_written":2,"processed":1,"distiller_failed":0}}'
reset() { rm -rf "$STATE_DIR" "$CONNECTORS_DIR" "$CALLS"; : > "$CALLS"; : > "$TOKEN_SEEN"; STUB_RC=0; STUB_OUT="$_STUB_OK"; unset MEMORY_CONSOLIDATE MEMORY_CONSOLIDATE_EVERY_MIN; }
STUB_OUT="$_STUB_OK"; STUB_RC=0
export STUB_OUT STUB_RC   # spoken by $SELF_BIN, which is a real child process now
ncalls() { wc -l < "$CALLS" | tr -d ' '; }
NOW=1000000000

echo "== scheduler fires at all =="
reset
_hb_memory_consolidate_sweep "$NOW"
check "both enrolled seats get exactly one pass on a cold start" "$(ncalls)" "2"
check "_HB_CONS_RAN counts them"                                 "$_HB_CONS_RAN" "2"
grep -q '^agent-alice	' "$CALLS" && ok "the pass runs as the SEAT's user (agent-alice), not root" \
  || bad "the pass did not run as agent-alice"
grep -q 'memory consolidate --max-sessions=1' "$CALLS" \
  && ok "the pass is bounded to ONE session per run (the cost bound)" \
  || bad "the invocation is not capped at --max-sessions=1"

echo "== the cadence gate (the runaway-cost arm) =="
_hb_memory_consolidate_sweep "$NOW"
check "a second tick inside the window invokes NOTHING further" "$(ncalls)" "2"
check "and reports the seats as not-due"                        "$_HB_CONS_SKIPPED" "2"
_hb_memory_consolidate_sweep "$((NOW + 359*60))"
check "one minute short of the cadence is still not due"        "$(ncalls)" "2"
_hb_memory_consolidate_sweep "$((NOW + 361*60))"
check "past the cadence it runs again"                          "$(ncalls)" "4"

echo "== NEGATIVE CONTROL: the gate is a clock, not a constant refusal =="
# Without this arm, "invokes nothing further" is satisfied by a sweep that is
# simply broken after its first call.
reset
MEMORY_CONSOLIDATE_EVERY_MIN=1
_hb_memory_consolidate_sweep "$NOW"
_hb_memory_consolidate_sweep "$((NOW + 120))"
check "a 1-minute cadence DOES re-fire two minutes later"       "$(ncalls)" "4"

echo "== the off switch =="
reset
MEMORY_CONSOLIDATE=off
_hb_memory_consolidate_sweep "$NOW"
check "MEMORY_CONSOLIDATE=off invokes nothing"                  "$(ncalls)" "0"
check "and leaves no stamp behind to skew the next run"         "$(ls "$STATE_DIR/memory-consolidate" 2>/dev/null | wc -l | tr -d ' ')" "0"

echo "== stamp BEFORE the run, so a wedged pass cannot be re-entered =="
reset
STUB_RC=1; STUB_OUT=""
_hb_memory_consolidate_sweep "$NOW"
check "a FAILING pass is counted, not swallowed"                "$_HB_CONS_FAILED" "2"
check "and still stamped (a failure must not re-run every 5m)"  "$(ls "$STATE_DIR/memory-consolidate"/*.stamp 2>/dev/null | wc -l | tr -d ' ')" "2"
STUB_RC=0; STUB_OUT="$_STUB_OK"
_hb_memory_consolidate_sweep "$NOW"
check "so the very next tick invokes nothing"                   "$(ncalls)" "2"

echo "== DIVE-3711: the success bucket must be able to produce a negative =="
# THE regression arm for this row. A pass that exits ZERO having written nothing
# — because the distiller could not answer — must not land in the bucket the log
# calls "distilled". rc 0 is deliberately kept here: if this arm passes only
# because the verb now also exits non-zero, the sweep is still counting attempts.
reset
STUB_OUT='{"ok":false,"data":{"atoms_written":0,"processed":1,"distiller_failed":1}}'
STUB_RC=0
_hb_memory_consolidate_sweep "$NOW"
check "a zero-atom distiller failure is NOT counted as distilled" "$_HB_CONS_RAN"    "0"
check "it lands in its own third bucket"                          "$_HB_CONS_DFAIL"  "2"
check "and contributes no atoms to the headline number"           "$_HB_CONS_ATOMS"  "0"
check "and is not conflated with could-not-invoke"                "$_HB_CONS_FAILED" "0"
reset
STUB_OUT='{"ok":false,"data":{"atoms_written":0,"processed":1,"distiller_failed":1}}'
STUB_RC=6
_hb_memory_consolidate_sweep "$NOW"
check "same verdict when the verb ALSO exits non-zero"            "$_HB_CONS_DFAIL"  "2"

echo "== NEGATIVE CONTROL: a producing pass is still counted =="
# Without this, "not counted as distilled" is satisfied by a sweep that counts
# nothing at all.
reset
STUB_OUT='{"ok":true,"data":{"atoms_written":3,"processed":1,"distiller_failed":0}}'
_hb_memory_consolidate_sweep "$NOW"
check "a pass that wrote atoms IS counted distilled"              "$_HB_CONS_RAN"    "2"
check "and its atoms are summed across seats"                     "$_HB_CONS_ATOMS"  "6"
check "with both failure buckets empty"                           "$((_HB_CONS_DFAIL + _HB_CONS_FAILED))" "0"

echo "== 'ran, nothing to distil' is not 'distilled' =="
reset
STUB_OUT='{"ok":true,"data":{"atoms_written":0,"processed":0,"distiller_failed":0}}'
_hb_memory_consolidate_sweep "$NOW"
check "an empty backlog does not inflate the distilled count"     "$_HB_CONS_RAN"    "0"
check "it is its own bucket"                                      "$_HB_CONS_IDLE"   "2"
check "and it is NOT a failure either"                            "$((_HB_CONS_DFAIL + _HB_CONS_FAILED))" "0"

echo "== DIVE-4284: the index-regrowth counters come off the same envelope =="
# The number that matters 24h after a fleet compaction is how many indexes are
# STILL over the loader limit — an index past it is loaded with its TAIL dropped
# and no error, which is the defect DIVE-4222 measured regrowing in 4.5 hours.
reset
STUB_OUT='{"ok":true,"data":{"atoms_written":0,"processed":0,"distiller_failed":0,"index_over_limit":true,"index_rerouted":true,"index_still_over_limit":false}}'
_hb_memory_consolidate_sweep "$NOW"
check "a seat brought back under the limit is counted re-routed" "$_HB_CONS_ROUTED" "2"
check "and is NOT counted as still over"                         "$_HB_CONS_OVER"   "0"
# The one the fleet check reads: re-routed and still-over are different events,
# and an index the router could not shrink must not hide inside the fixed count.
reset
STUB_OUT='{"ok":true,"data":{"atoms_written":0,"processed":0,"distiller_failed":0,"index_over_limit":true,"index_rerouted":false,"index_still_over_limit":true}}'
_hb_memory_consolidate_sweep "$NOW"
check "an index the router could not shrink is counted STILL OVER" "$_HB_CONS_OVER"   "2"
check "and never as re-routed"                                     "$_HB_CONS_ROUTED" "0"
# CONTROL: a healthy seat must move NEITHER counter, or the fleet number climbs
# on the seats that are fine and the signal is worthless.
reset
STUB_OUT='{"ok":true,"data":{"atoms_written":0,"processed":0,"distiller_failed":0,"index_over_limit":false,"index_rerouted":false,"index_still_over_limit":false}}'
_hb_memory_consolidate_sweep "$NOW"
check "CONTROL: an under-limit seat moves neither counter" "$((_HB_CONS_ROUTED + _HB_CONS_OVER))" "0"
# CONTROL: an older seat binary sends no index fields at all. Absent is neither
# — it must not be read as "still over" (a false fleet alarm) nor as "re-routed".
reset
STUB_OUT='{"ok":true,"data":{"atoms_written":1,"processed":1,"distiller_failed":0}}'
_hb_memory_consolidate_sweep "$NOW"
check "CONTROL: a pre-4284 envelope moves neither counter" "$((_HB_CONS_ROUTED + _HB_CONS_OVER))" "0"
check "CONTROL: and still grades as distilled"             "$_HB_CONS_RAN" "2"

echo "== DIVE-4562: a refused turn is not a completed move, and it gets LOUD =="
# The scheduler could already see that a pass failed. What it could not see is
# that the SAME seat had been failing for sixteen days, because every pass reset
# the question. These arms are about the STREAK, not about one tick.
LOG="$TMP/hb.log"
_hb_log() { printf '%s\n' "$*" >> "$LOG"; }
notxdir() { echo "$STATE_DIR/memory-consolidate"; }
run_streak() { # <n passes> — each one a cadence apart, so none is skipped as not-due
  local i
  for ((i=0; i<$1; i++)); do _hb_memory_consolidate_sweep "$((NOW + i*361*60))"; done
}
reset; : > "$LOG"
STUB_OUT='{"ok":false,"data":{"atoms_written":0,"processed":1,"distiller_failed":1,"distiller_unauthed":1}}'
STUB_RC=6
_hb_memory_consolidate_sweep "$NOW"
check "an API-refused pass is counted as a seat that could not transact" "$_HB_CONS_UNAUTH" "2"
check "it is STILL a distiller failure (the old bucket is not stolen)"   "$_HB_CONS_DFAIL"  "2"
check "and it is never counted as distilled"                             "$_HB_CONS_RAN"    "0"
check "one refusal alone does not yet declare the seat not-transacting"  "$_HB_CONS_NOTX"   "0"
grep -q 'NOT TRANSACTING' "$LOG" \
  && bad "a single refusal wrongly raised the standing alarm" \
  || ok "a single refusal does not raise the standing alarm (a limit resets, a token rotates)"
check "the streak is persisted, not held in the tick" "$(cat "$(notxdir)/alice.notx" 2>/dev/null)" "1"

# THE row's arm: four consecutive refused passes = one full day at the 6h
# cadence, and the seat is named out loud. Before this, that state was reached
# and then reached again 62 more times with nothing said anywhere.
reset; : > "$LOG"
STUB_OUT='{"ok":false,"data":{"atoms_written":0,"processed":1,"distiller_failed":1,"distiller_unauthed":1}}'
STUB_RC=6
run_streak 4
check "four consecutive refusals declare BOTH seats not-transacting" "$_HB_CONS_NOTX" "2"
grep -q 'SEAT NOT TRANSACTING: alice' "$LOG" \
  && ok "the alarm NAMES the seat (a count is not something an operator can act on)" \
  || bad "the alarm does not name the seat"
grep -q 'restore the seat.s auth or raise the limit' "$LOG" \
  && ok "and says what a human has to do — retrying is explicitly not it" \
  || bad "the alarm does not say what clears it"

# CONTROL 1 — the counter is CONSECUTIVE. One pass that got through must clear
# it, or a healthy fleet drifts into a permanent alarm and the signal dies.
STUB_OUT='{"ok":true,"data":{"atoms_written":1,"processed":1,"distiller_failed":0,"distiller_unauthed":0}}'
STUB_RC=0
_hb_memory_consolidate_sweep "$((NOW + 4*361*60))"
check "CONTROL: a pass that got through clears the streak" \
  "$(cat "$(notxdir)/alice.notx" 2>/dev/null || echo gone)" "gone"
check "CONTROL: and the seat stops being counted not-transacting" "$_HB_CONS_NOTX" "0"
: > "$LOG"
STUB_OUT='{"ok":false,"data":{"atoms_written":0,"processed":1,"distiller_failed":1,"distiller_unauthed":1}}'
STUB_RC=6
_hb_memory_consolidate_sweep "$((NOW + 5*361*60))"
check "CONTROL: so the next refusal starts from one, not from five" \
  "$(cat "$(notxdir)/alice.notx" 2>/dev/null)" "1"
grep -q 'NOT TRANSACTING' "$LOG" \
  && bad "CONTROL: a cleared seat re-alarmed on its first fresh refusal" \
  || ok "CONTROL: a cleared seat does not re-alarm on its first fresh refusal"

# CONTROL 2 — THE DISCRIMINATOR. An ordinary distiller failure (the model was
# reached and rambled) must move NEITHER new counter. Without this arm, a change
# that called every failure a refusal is green — and that change would page a
# human every time a model answered badly, which is how an alarm gets ignored.
reset; : > "$LOG"
STUB_OUT='{"ok":false,"data":{"atoms_written":0,"processed":1,"distiller_failed":1}}'
STUB_RC=6
run_streak 5
check "CONTROL: a plain distiller failure is never a refusal" "$_HB_CONS_UNAUTH" "0"
check "CONTROL: and five of them never declare a seat not-transacting" "$_HB_CONS_NOTX" "0"
check "CONTROL: while still landing in the distiller-failed bucket" "$_HB_CONS_DFAIL" "2"
grep -q 'NOT TRANSACTING' "$LOG" \
  && bad "CONTROL: a rambling model raised the not-transacting alarm" \
  || ok "CONTROL: a rambling model raises no not-transacting alarm"

# CONTROL 3 — a seat on a pre-4562 binary sends no field at all. Absent is zero,
# never an alarm: a fleet mid-upgrade must not light up every seat.
reset; : > "$LOG"
STUB_OUT='{"ok":true,"data":{"atoms_written":1,"processed":1,"distiller_failed":0}}'
run_streak 5
check "CONTROL: a pre-4562 envelope raises nothing" "$((_HB_CONS_UNAUTH + _HB_CONS_NOTX))" "0"
check "CONTROL: and still grades as distilled"      "$_HB_CONS_RAN" "2"

echo "== DIVE-4562 iteration 2: a counter for a seat that is GONE must be reaped =="
# quinn, iteration 1 (blocking): the counter is deleted only by a pass that gets
# through, and this loop only ever visits seats the registry still lists. So a
# seat removed WHILE it was refusing left a counter nothing could ever clear, and
# doctor would have named a seat nobody can restore, forever. Likeliest exactly
# when the incident is fleet-wide auth: five seats refusing at once, remove one.
reset; : > "$LOG"
mkdir -p "$(notxdir)"
printf '63\n' > "$(notxdir)/ghost-seat.notx"
printf '%s\n' "$NOW"  > "$(notxdir)/ghost-seat.stamp"
printf '2\n'  > "$(notxdir)/alice.notx"
_hb_memory_consolidate_sweep "$NOW"
[ -e "$(notxdir)/ghost-seat.notx" ] \
  && bad "a counter for a seat absent from the registry survived the sweep" \
  || ok "a counter for a seat absent from the registry is reaped"
[ -e "$(notxdir)/ghost-seat.stamp" ] \
  && bad "its cadence stamp survived too" \
  || ok "and its cadence stamp goes with it"
grep -q "reaped a stale not-transacting counter for 'ghost-seat'" "$LOG" \
  && ok "the reap is logged, not silent (a file vanishing unexplained is its own defect)" \
  || bad "the reap is silent"

# CONTROL — the reap must remove the ghost and NOTHING else. A reap that cleared
# every counter would pass the arm above while quietly deleting the whole signal:
# alice is enrolled, was at 2, and this pass got through, so her counter is gone
# for the RIGHT reason — assert on a seat that is still refusing instead.
reset; : > "$LOG"
mkdir -p "$(notxdir)"
printf '63\n' > "$(notxdir)/ghost-seat.notx"
printf '3\n'  > "$(notxdir)/alice.notx"
STUB_OUT='{"ok":false,"data":{"atoms_written":0,"processed":1,"distiller_failed":1,"distiller_unauthed":1}}'
STUB_RC=6
_hb_memory_consolidate_sweep "$NOW"
check "CONTROL: an ENROLLED seat's streak is untouched by the reap and still counts up" \
  "$(cat "$(notxdir)/alice.notx" 2>/dev/null)" "4"
check "CONTROL: and it still crosses the threshold" "$_HB_CONS_NOTX" "1"
[ -e "$(notxdir)/ghost-seat.notx" ] \
  && bad "CONTROL: the ghost survived a refusing pass" \
  || ok "CONTROL: the ghost is reaped on a refusing pass too"

# CONTROL — a registry that cannot be read reaps NOTHING. Unknown is not "gone":
# deleting a fleet's counters on a transient registry error would erase the
# standing condition this row exists to make visible.
reset; : > "$LOG"
mkdir -p "$(notxdir)"
printf '63\n' > "$(notxdir)/ghost-seat.notx"
_saved_rr=$(declare -f registry_read)
registry_read() { return 1; }
_hb_memory_consolidate_sweep "$NOW"
[ -e "$(notxdir)/ghost-seat.notx" ] \
  && ok "CONTROL: an unreadable registry reaps nothing" \
  || bad "CONTROL: an unreadable registry wiped the counters"
eval "$_saved_rr"
# And the nastier half: a registry that READS but does not PARSE. The sweep
# survives that by design (the seat loop swallows jq's error inside `$( )` and
# simply visits nobody), so the reap must not read the resulting empty answer as
# "the registry knows no seats" and delete every counter on the box.
REG='not json'
_hb_memory_consolidate_sweep "$((NOW + 361*60))"
[ -e "$(notxdir)/ghost-seat.notx" ] \
  && ok "CONTROL: an UNPARSEABLE registry reaps nothing either (unknown is not empty)" \
  || bad "CONTROL: an unparseable registry wiped the counters"
REG='{"agents":{"alice":{},"bob":{}}}'
rm -rf "$(notxdir)"

_hb_log() { :; }

echo "== TWO envelopes on the stream still grade as one result =="
# On a non-zero exit the CLI's EXIT-trap backstop appends its own
# {"ok":false,"error":{...}} after the real result. A naive `jq -r .data.x` over
# both prints "0\nnull", fails the numeric test, and files every distiller
# failure under could-not-run — this row's defect, moved one bucket left.
reset
STUB_OUT='{"ok":false,"data":{"atoms_written":0,"processed":1,"distiller_failed":1}}
{"ok":false,"error":{"code":6,"class":"generic","message":"exited 6 without reporting a reason"}}'
STUB_RC=6
_hb_memory_consolidate_sweep "$NOW"
check "a trailing error envelope does not hide the real result" "$_HB_CONS_DFAIL"  "2"
check "and it is not misfiled as could-not-run"                 "$_HB_CONS_FAILED" "0"

echo "== unparseable output is a failure, never a silent success =="
reset
STUB_OUT='not json'; STUB_RC=0
_hb_memory_consolidate_sweep "$NOW"
check "garbage on stdout with rc 0 counts as could-not-run"       "$_HB_CONS_FAILED" "2"
check "and never as distilled"                                    "$_HB_CONS_RAN"    "0"

echo "== the seat's own auth env reaches the distiller =="
# `sudo -H` resets the environment, so the seat's CLAUDE_CODE_OAUTH_TOKEN never
# reached the CLI and every call answered "Not logged in" — the cause behind the
# zero atoms. This is the half of the fix that makes atoms appear at all, so it
# is asserted on ARRIVAL, not on the argv: only `alice` gets an auth file, and
# the distiller has to come out of the payload holding her token.
#
# Reserved-fake value only (CLAUDE.md) — the shape is irrelevant, the arrival is
# the claim.
reset
AUTH_FIXTURE='not-a-real-token-1234567890'
mkdir -p "$STATE_DIR/agents.d"
printf 'CLAUDE_CODE_OAUTH_TOKEN=%s\n' "$AUTH_FIXTURE" > "$STATE_DIR/agents.d/alice-auth.env"
_hb_memory_consolidate_sweep "$NOW"
check "the seat's own token ARRIVES in the distiller's environment" \
  "$(grep -c -F -- "$AUTH_FIXTURE" "$TOKEN_SEEN")" "1"
# CONTROL, and it is what makes the line above mean anything: `bob` has no auth
# file, and his call must come out with NOTHING. Without it the arm is equally
# green if the token merely leaked from this harness's own environment into every
# child, which is the one way it could pass with the sourcing deleted.
check "CONTROL: the seat with no auth file gets no token at all" \
  "$(grep -c -F -- '<absent>' "$TOKEN_SEEN")" "1"
grep -q 'alice-auth.env' "$CALLS" \
  && ok "the invocation carries the SEAT's own auth env path" \
  || bad "the invocation does not reference <seat>-auth.env — sudo -H drops the token"
grep -q -- '--json' "$CALLS" \
  && ok "the pass is invoked with --json (the counter reads output, not rc)" \
  || bad "the pass is not invoked with --json"
case "$(cat "$CALLS")" in
  *CLAUDE_CODE_OAUTH_TOKEN*) bad "the token is passed as an ARGUMENT — visible in ps to every user" ;;
  *) ok "and no secret is placed on the command line" ;;
esac

echo "== DIVE-4648: an UNBOUND seat is authed by the SHARED connector, not by a profile =="
# The defect: a seat with no auth profile bound has NO `<name>-auth.env`, ever.
# The old payload sourced only that file, `[ -r ]` silently skipped it, and the
# distiller ran with no credential — "Not logged in" on every pass, memory
# silently lost, and doctor blaming a credential that probes healthy.
#
# This is asserted on ARRIVAL for the same reason the arm above is: the argv
# proves a path was passed, never that anything was read out of it. Neither seat
# has a profile here, so BOTH have to come out of the payload holding the shared
# token and NEITHER may report `<absent>`.
reset
SHARED_FIXTURE='not-a-real-shared-token-1234567890'
mkdir -p "$CONNECTORS_DIR"
printf 'CLAUDE_CODE_OAUTH_TOKEN=%s\n' "$SHARED_FIXTURE" > "$CONNECTORS_DIR/anthropic.env"
_hb_memory_consolidate_sweep "$NOW"
check "both unbound seats reach the distiller holding the shared token" \
  "$(grep -c -F -- "$SHARED_FIXTURE" "$TOKEN_SEEN")" "2"
check "and neither unbound seat runs credential-less" \
  "$(grep -c -F -- '<absent>' "$TOKEN_SEEN")" "0"
# The OUTCOME, not just the environment: an unbound seat has to TRANSACT. With
# the sourcing deleted the stub still answers, so this alone would not catch the
# bug — it is here because the row's acceptance is about atoms, not about env.
check "an unbound seat's pass transacts (atoms counted)" "$_HB_CONS_ATOMS" "4"
check "and no unbound seat is filed as not-transacting"  "$_HB_CONS_UNAUTH" "0"
grep -q 'anthropic.env' "$CALLS" \
  && ok "the invocation carries the shared connector path" \
  || bad "the invocation never references the shared connector — an unbound seat gets no credential"
case "$(cat "$CALLS")" in
  *"$SHARED_FIXTURE"*) bad "the shared token is passed as an ARGUMENT — visible in ps to every user" ;;
  *) ok "and the shared token is not on the command line either" ;;
esac

echo "== DIVE-4648: the profile overlay still WINS over the shared connector =="
# Order, not presence. `systemd/5dive-agent@.service` loads the shared
# anthropic.env first and the `%i`-auth overlay LAST, and `5dive-agent-start`
# replays that order before first launch; two same-type seats run against
# different accounts only because the overlay is last. Sourcing the shared file
# second would silently move every profiled seat back onto the shared account —
# a billing-visible regression that the arm above cannot see.
reset
mkdir -p "$CONNECTORS_DIR" "$STATE_DIR/agents.d"
printf 'CLAUDE_CODE_OAUTH_TOKEN=%s\n' "$SHARED_FIXTURE" > "$CONNECTORS_DIR/anthropic.env"
printf 'CLAUDE_CODE_OAUTH_TOKEN=%s\n' "$AUTH_FIXTURE"   > "$STATE_DIR/agents.d/alice-auth.env"
_hb_memory_consolidate_sweep "$NOW"
check "the PROFILED seat keeps its own account (overlay sourced last)" \
  "$(grep -c -F -- "$AUTH_FIXTURE" "$TOKEN_SEEN")" "1"
check "CONTROL: the unbound seat on the same box still gets the shared token" \
  "$(grep -c -F -- "$SHARED_FIXTURE" "$TOKEN_SEEN")" "1"

echo "== DIVE-4648: a genuinely tokenless box still surfaces as FAILED =="
# The fix must not paper over the real outage it resembles. No connector and no
# profile is a box with no credential at all: the distiller has to run empty and
# the refusal has to be COUNTED, or this change would have traded a silent loss
# for a silent success.
reset
STUB_OUT='{"ok":true,"data":{"atoms_written":0,"processed":0,"distiller_failed":1,"distiller_unauthed":1}}'
_hb_memory_consolidate_sweep "$NOW"
check "no connector and no profile: both seats run credential-less" \
  "$(grep -c -F -- '<absent>' "$TOKEN_SEEN")" "2"
check "and both refusals are counted, not swallowed" "$_HB_CONS_UNAUTH" "2"
check "the standing not-transacting counter is written for alice" \
  "$(cat "$STATE_DIR/memory-consolidate/alice.notx" 2>/dev/null)" "1"

echo "== DIVE-6287: a seat with no memory store is its own bucket, not could-not-run =="
LOG="$TMP/hb6287.log"
_hb_log() { printf '%s\n' "$*" >> "$LOG"; }
CDIR="$STATE_DIR/memory-consolidate"
# What a codex seat really answers (exact-swallow, 2026-10-15), plus the EXIT-trap
# backstop's second envelope the CLI appends on a non-zero exit.
_NOSTORE='{"ok":false,"error":{"code":4,"class":"not_found","message":"no memory store found under ~/.claude/projects/*/memory"}}'
reset; : > "$LOG"
STUB_RC=4; STUB_OUT="$_NOSTORE
$_NOSTORE"
_hb_memory_consolidate_sweep "$NOW"
check "a no-store answer lands in the no-store bucket"            "${_HB_CONS_NOSTORE:-unset}" "2"
check "and NOT in could-not-run"                                  "$_HB_CONS_FAILED" "0"
check "it leaves a .nostore marker for doctor"                    "$(ls "$CDIR"/*.nostore 2>/dev/null | wc -l | tr -d ' ')" "2"
check "and no could-not-run marker"                               "$(ls "$CDIR"/*.norun 2>/dev/null | wc -l | tr -d ' ')" "0"
grep -q 'could not run' "$LOG" && bad "a no-store seat is logged as could-not-run" \
  || ok "a no-store seat is never logged as could-not-run"

# NEGATIVE CONTROL: `not_found` is ALSO what a seat with no claude CLI answers.
# That seat cannot distil and IS a could-not-run; the class alone must not hide it.
reset; : > "$LOG"
STUB_RC=4; STUB_OUT='{"ok":false,"error":{"code":4,"class":"not_found","message":"no distiller: pass --distiller=<cmd> or install the claude CLI"}}'
_hb_memory_consolidate_sweep "$NOW"
check "CONTROL: a not_found that is NOT 'no store' is still could-not-run" "$_HB_CONS_FAILED" "2"
check "CONTROL: and is not counted as no store"                    "${_HB_CONS_NOSTORE:-unset}" "0"
grep -q 'could not run: alice (not_found: no distiller' "$LOG" \
  && ok "the could-not-run line names the seat AND the verb's reason" \
  || bad "the could-not-run line does not name alice with its reason: $(cat "$LOG")"

echo "== DIVE-6287: every could-not-run names its seat; doctor reads the marker =="
# The reporter's shape: one codex seat with no store (alice) beside one Claude seat
# whose sudo call dies with nothing on stdout (bob) — the lost-grant case.
reset; : > "$LOG"
STUB_RC=4; STUB_OUT="$_NOSTORE"
export STUB_OUT_BOB="" STUB_RC_BOB=1
_hb_memory_consolidate_sweep "$NOW"
check "the codex seat is no-store"                                "${_HB_CONS_NOSTORE:-unset}" "1"
check "the broken Claude seat is could-not-run"                   "$_HB_CONS_FAILED" "1"
grep -q '^\[memory-consolidate\] could not run: bob (no output, exit 1' "$LOG" \
  && ok "the log names bob and why (no output, exit 1)" \
  || bad "the log does not name bob: $(cat "$LOG")"
grep -q 'could not run: alice' "$LOG" && bad "alice (no store) is named as could-not-run" \
  || ok "and does not name the no-store seat"
check "bob's .norun marker starts its streak at 1"               "$(sed -n 1p "$CDIR/bob.norun" 2>/dev/null)" "1"
# doctor, over the SAME directory the sweep just wrote. Run in a subshell so the
# doctor module's globals never leak into the rest of this harness.
doctor_row() {
  ( . src/header.sh; . src/lib/error_codes.sh; . src/lib/output.sh; . src/cmd_doctor.sh; set +e
    doctor_consolidate_known_seats() { printf 'alice\nbob\n'; }
    DOCTOR_CHECKS='[]'; doctor_check_consolidate_transacting "$CDIR" 4
    jq -c '.[0]' <<<"$DOCTOR_CHECKS" ) 2>/dev/null
}
ROW=$(doctor_row)
jq -e '.severity == "warn" and (.message | test("bob")) and (.message | test("every enrolled seat") | not)' <<<"$ROW" >/dev/null \
  && ok "doctor WARNS and names bob after a could-not-run (red on the pre-fix tree: it said ok)" \
  || bad "doctor did not warn naming bob: $ROW"
# A second failed pass grows the streak; a pass that parses clears it.
_hb_memory_consolidate_sweep "$((NOW + 360*60))"
check "a second could-not-run grows bob's streak to 2"            "$(sed -n 1p "$CDIR/bob.norun" 2>/dev/null)" "2"
unset STUB_OUT_BOB STUB_RC_BOB
STUB_RC=0; STUB_OUT="$_STUB_OK"
_hb_memory_consolidate_sweep "$((NOW + 2*360*60))"
check "a parseable pass deletes the .norun marker"                "$(ls "$CDIR"/*.norun 2>/dev/null | wc -l | tr -d ' ')" "0"
check "and the .nostore marker of a seat that now has a store"    "$(ls "$CDIR"/*.nostore 2>/dev/null | wc -l | tr -d ' ')" "0"
# CONTROL: the codex seat ALONE leaves doctor ok — and the ok says what it skipped.
reset; : > "$LOG"
STUB_RC=4; STUB_OUT="$_NOSTORE"
export STUB_OUT_BOB="$_STUB_OK" STUB_RC_BOB=0
_hb_memory_consolidate_sweep "$NOW"
ROW=$(doctor_row)
jq -e '.severity == "ok" and (.message | test("no memory store to distil: alice"))' <<<"$ROW" >/dev/null \
  && ok "CONTROL: a codex seat with no store alone leaves doctor ok, and names it as skipped" \
  || bad "a no-store seat alone did not leave doctor ok: $ROW"
unset STUB_OUT_BOB STUB_RC_BOB
LOGLINE=$(grep 'memory-consolidate\] ${_HB_CONS_ATOMS' "$SRC/cmd_heartbeat.sh")
case "$LOGLINE" in
  *'${_HB_CONS_NOSTORE:-0} no store'*) ok "the tick summary carries the no-store count" ;;
  *) bad "the tick summary does not carry the no-store count" ;;
esac
_hb_log() { :; }
STUB_RC=0; STUB_OUT="$_STUB_OK"

echo "== the log line reports the ARTIFACT, not the attempt =="
LOGLINE=$(grep -n 'memory-consolidate\]' "$SRC/cmd_heartbeat.sh" | grep _hb_log)
case "$LOGLINE" in
  *_HB_CONS_ATOMS*) ok "the tick summary names the atom count" ;;
  *) bad "the tick summary still reports only attempt counts" ;;
esac
case "$LOGLINE" in
  *_HB_CONS_DFAIL*) ok "and surfaces the distiller-failed bucket" ;;
  *) bad "the distiller-failed bucket never reaches the log" ;;
esac

case "$LOGLINE" in
  *_HB_CONS_OVER*) ok "and the tick summary carries the still-over-limit index count (DIVE-4284)" ;;
  *) bad "a truncated index never reaches the tick log" ;;
esac

echo "== a seat with no unix user is skipped, not run as root =="
reset
REG='{"agents":{"alice":{},"ghost":{}}}'
_hb_memory_consolidate_sweep "$NOW"
check "only the resolvable seat runs"                           "$(ncalls)" "1"
grep -q 'ghost' "$CALLS" && bad "the unresolvable seat was invoked anyway" \
  || ok "the unresolvable seat was skipped"
# DIVE-4562: and because it is skipped, its not-transacting counter can never be
# cleared by a passing run either — being IN the registry is not enough. The
# registry row and the unix account can outlive each other, so the reap uses the
# same two-part rule the loop does: if this sweep will not visit the seat, its
# counter is reaped rather than left to wedge doctor's alarm forever.
mkdir -p "$(dirname "$STATE_DIR/memory-consolidate")/memory-consolidate"
printf '63\n' > "$STATE_DIR/memory-consolidate/ghost.notx"
_hb_memory_consolidate_sweep "$((NOW + 361*60))"
[ -e "$STATE_DIR/memory-consolidate/ghost.notx" ] \
  && bad "a registry seat with no unix account keeps an unclearable counter" \
  || ok "a registry seat with no unix account has its counter reaped too"
REG='{"agents":{"alice":{},"bob":{}}}'

echo "== a broken registry is survivable =="
reset
REG='not json'
_hb_memory_consolidate_sweep "$NOW"; rc=$?
check "an unparseable registry returns 0 (never aborts the tick)" "$rc" "0"
check "and invokes nothing"                                       "$(ncalls)" "0"
REG='{"agents":{"alice":{},"bob":{}}}'

echo "== the tick actually CALLS the sweep (the whole point) =="
grep -q '_hb_memory_consolidate_sweep "\$now"' "$SRC/cmd_heartbeat.sh" \
  && ok "cmd_heartbeat_tick invokes _hb_memory_consolidate_sweep" \
  || bad "the sweep exists but the tick never calls it — a verb with no scheduler"
# NOT `awk ... | grep -q`. This harness runs under `set -o pipefail` (corpus
# convention) and `grep -q` exits on its FIRST match, SIGPIPEing awk — so the
# pipeline reports 141 and the arm reads FALSE on code that is present and
# correct. Cost the first time: two red arms accusing correct code. Buffer the
# text, then match it.
TICK_BODY=$(awk '/^cmd_heartbeat_tick\(\) /,/^\}/' "$SRC/cmd_heartbeat.sh")
case "$TICK_BODY" in
  *_hb_memory_consolidate_sweep*) ok "and the call is INSIDE cmd_heartbeat_tick, not merely in the file" ;;
  *) bad "the call is not inside cmd_heartbeat_tick" ;;
esac
case "$TICK_BODY" in
  *"_hb_memory_consolidate_sweep \"\$now\" || _hb_log"*) ok "the call carries the non-fatal isolation contract every sweep owes" ;;
  *) bad "the sweep call is not isolated — a failure could abort the wake loop" ;;
esac

echo "== DIVE-9653: a Codex seat is told to distil as Codex =="
# The far end must SEE the flag, not just the sudo argv: the payload has to
# forward its extra positionals to the CLI, or the flag is passed and dropped.
reset
export ARGV_SEEN="$TMP/argv-seen"; : > "$ARGV_SEEN"
REG='{"agents":{"alice":{"type":"claude"},"bob":{"type":"codex"}}}'
_hb_memory_consolidate_sweep "$NOW"
grep -q '^agent-bob	memory consolidate --max-sessions=1 --json --harness=codex$' "$ARGV_SEEN" \
  && ok "the codex seat's CLI receives --harness=codex" \
  || bad "the codex seat's CLI did not receive --harness=codex: $(cat "$ARGV_SEEN")"
grep -q '^agent-alice	memory consolidate --max-sessions=1 --json$' "$ARGV_SEEN" \
  && ok "the claude seat's argv is unchanged (no harness flag)" \
  || bad "the claude seat's argv changed: $(cat "$ARGV_SEEN")"
check "both seats still counted as distilled" "$_HB_CONS_RAN" "2"
REG='{"agents":{"alice":{},"bob":{}}}'
_hb_memory_consolidate_sweep "$((NOW + 361*60))"
[ "$(grep -c -- '--harness' "$ARGV_SEEN")" = 1 ] \
  && ok "a seat with no type in the registry gets no flag (the CLI decides)" \
  || bad "an untyped seat was handed a harness flag"
unset ARGV_SEEN

echo "== the instruction surfaces describe the POST-pipeline workflow =="
# lodar's acceptance: "a reviewer can read each surface and see it describes the
# post-pipeline workflow". Asserted mechanically so the text cannot silently
# revert to the pre-pipeline wording.
surf() {
  if grep -q "memory consolidate" "$1"; then ok "$2 names the pipeline"; else bad "$2 does not name the pipeline"; fi
}
surf "$SRC/cmd_heartbeat.sh"     "the knowledge-task nudge (cmd_heartbeat.sh)"
surf "$SRC/cmd_agent_create.sh"  "the seeded per-seat MEMORY.md (cmd_agent_create.sh)"
surf "$SRC/task/crud.sh"         "the filing-cap guidance (task/crud.sh)"
surf "prompts/telegram-agent-CLAUDE.md"  "the shipped per-seat CLAUDE.md template"
# ...and STILL tell agents to hand-compile judgement. lodar: "It must NOT tell
# agents to stop compiling." A surface that only announced the pipeline would
# pass the arm above and fail the intent.
for f in "$SRC/cmd_heartbeat.sh" "$SRC/cmd_agent_create.sh" "prompts/telegram-agent-CLAUDE.md"; do
  grep -qi "compile" "$f" && ok "$(basename "$f") still instructs hand-compiling" \
    || bad "$(basename "$f") dropped the hand-compile instruction"
done
grep -q 'MEMORY_CONSOLIDATE=off' "$SRC/cmd_memory.sh" \
  && ok "the help states the off switch" || bad "the help does not state the off switch"
grep -qE '\$0\.(244|081)' "$SRC/cmd_memory.sh" \
  && ok "the help states the MEASURED per-session cost" || bad "the help does not state a measured cost"

echo
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
