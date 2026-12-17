#!/usr/bin/env bash
# DIVE-10752 — a spooled a2a message is delivered at the seat's OWN turn end,
# the seat can read its spool, and `agent list` stops calling a busy seat idle.
#
# Box report 3661: two sends to a seat its owner was chatting with spooled at
# 17:53Z and were typed in at 19:25Z and ~19:45Z — the heartbeat drain only ever
# caught that seat busy. `agent list` said `idle (no work), 2 spooled` the whole
# time, and no verb could show the seat what was waiting.
#
# ARMS
#   H1-H4  the Stop hook: spawns the drain only when something is spooled, only
#          for an agent-* uid, detached, and always exits 0 silently.
#   D1-D6  _a2a_turn_end_drain: waits out a busy turn then delivers ONE; never
#          types over the owner's draft; respects the flush lock; empty = no-op.
#   M1     MUTATION: the draft check removed -> D3 goes red (it delivers).
#   C1-C4  cmd_agent_a2a_turn_end derives the seat from SUDO_USER, never argv.
#   S1-S5  the spool reader: delivery order, guard/vouch fields, read-only,
#          another seat's spool refused to a non-root caller.
#   W1-W4  settings wiring (one jq filter for create and the migration) and the
#          standard-seat sudoers line.
#   B1-B2  the heartbeat sweep records a seat it could not deliver to as busy,
#          so the no-work branch labels it `mid-turn`.
# Boundaries only are stubbed (sudo, tmux, the idle/composer reads, the
# injector). Run: bash tests/a2a_turn_end_drain_unit.sh (no root, no network).
# shellcheck disable=SC2218  # arm C re-stubs _a2a_turn_end_drain after arm D used the real one
set -uo pipefail

# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.." || exit 1
ROOT="$PWD"

TMPROOT="$(mktemp -d)"
trap 'rc=$?; rm -rf "${TMPROOT:-/nonexistent-10752}"; echo "HARNESS-RC=$rc"' EXIT

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
is() { if [[ "$3" == "$2" ]]; then ok_t "$1"; else bad_t "$1" "want=[$2] got=[$3]"; fi; }
# Wall-clock in ms. `date +%s` is whole seconds, so a 20 ms call that crosses a
# second tick reads as 1 s and "at once" goes red (DIVE-10886: D4 at
# 15:46:43.988 -> 44.008). The poll is 1 s, so "< 900 ms" still catches a drain
# that waits even one poll on an empty spool or a held account.
now_ms() { local t=${EPOCHREALTIME//[.,]/}; echo $(( t / 1000 )); }
has() { if [[ "$3" == *"$2"* ]]; then ok_t "$1"; else bad_t "$1" "want substring [$2] in [$3]"; fi; }

command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not available"; exit 0; }
command -v flock >/dev/null 2>&1 || { echo "SKIP: flock not available"; exit 0; }

# ── H: the Stop hook ─────────────────────────────────────────────────────────
HOOK="$ROOT/hooks/stop-a2a-drain.sh"
[[ -x "$HOOK" ]] && ok_t "H0: hook ships executable" || bad_t "H0: hook ships executable" "$HOOK"
HB="$TMPROOT/hookbin"; mkdir -p "$HB"
SPAWNLOG="$TMPROOT/spawn.log"
cat >"$HB/setsid" <<EOF
#!/usr/bin/env bash
[[ "\$1" == "-f" ]] && shift
printf '%s\n' "\$*" >>"$SPAWNLOG"
EOF
cat >"$HB/id" <<'EOF'
#!/usr/bin/env bash
[[ "$1" == "-un" ]] && { printf '%s\n' "${FAKE_USER:-agent-derek}"; exit 0; }
exec /usr/bin/id "$@"
EOF
printf '#!/bin/sh\nexit 0\n' >"$HB/5dive"
chmod 755 "$HB"/*
HHOME="$TMPROOT/hhome"; mkdir -p "$HHOME/.5dive/a2a-queue"
runhook() { : >"$SPAWNLOG"; HOME="$HHOME" PATH="$HB:$PATH" FIVEDIVE_BIN="$HB/5dive" bash "$HOOK" </dev/null; }

out=$(runhook); rc=$?
is  "H1: empty spool -> exit 0" "0" "$rc"
is  "H1: empty spool -> nothing spawned" "" "$(cat "$SPAWNLOG")"
is  "H1: hook prints nothing" "" "$out"
printf 'hello' >"$HHOME/.5dive/a2a-queue/1700000000000000000-1-1.msg"
out=$(runhook); rc=$?
is  "H2: spooled -> exit 0" "0" "$rc"
is  "H2: spooled -> the detached drain is the exact no-arg verb" \
    "sudo -n $HB/5dive agent _a2a_turn_end" "$(cat "$SPAWNLOG")"
is  "H2: hook prints nothing" "" "$out"
: >"$SPAWNLOG"; HOME="$HHOME" PATH="$HB:$PATH" FIVEDIVE_BIN="$HB/5dive" FAKE_USER=claude bash "$HOOK" </dev/null
is  "H3: a non-agent uid never spawns" "" "$(cat "$SPAWNLOG")"
printf 'part' >"$HHOME/.5dive/a2a-queue/.x.msg.part"; rm -f "$HHOME/.5dive/a2a-queue/"*.msg
runhook >/dev/null
is  "H4: a half-written .part is not mail" "" "$(cat "$SPAWNLOG")"

# ── load the runtime ─────────────────────────────────────────────────────────
# shellcheck disable=SC1091
source src/header.sh; source src/lib/error_codes.sh; source src/lib/output.sh
# shellcheck disable=SC1091
source src/lib/validation.sh; source src/lib/agent_setup.sh; source src/cmd_agent_runtime.sh
set +e

export STATE_DIR="$TMPROOT/state"; mkdir -p "$STATE_DIR"
_a2a_queue_dir() { printf '%s\n' "${TMPROOT}/agent-${1}/.5dive/a2a-queue"; }
sudo() {
  local -a a=("$@")
  [[ "${a[0]:-}" == "-n" ]] && a=("${a[@]:1}")
  [[ "${a[0]:-}" == "-u" ]] && a=("${a[@]:2}")
  "${a[@]}"
}
TYPED="$TMPROOT/typed.log"
inject_and_submit() { printf '%s\n' "$2" >>"$TYPED"; return 0; }
_a2a_spool_held() { return 1; }
_hb_log() { :; }
# Idle readings are a script: one rc per call, the last one repeats.
IDLE_SEQ="$TMPROOT/idle.seq"
_hb_agent_idle() {
  local rc; rc=$(head -1 "$IDLE_SEQ")
  (( $(wc -l <"$IDLE_SEQ") > 1 )) && sed -i 1d "$IDLE_SEQ"
  return "$rc"
}
DRAFT=""
_hb_composer_unsent() { printf '%s' "$DRAFT"; }
export FIVE_A2A_TURN_END_POLL_SEC=1 FIVE_A2A_TURN_END_WAIT_SEC=4

spool2() {
  rm -rf "$TMPROOT/agent-derek"; : >"$TYPED"
  _a2a_queue_put derek "first message" >/dev/null
  sleep 0.01
  _a2a_queue_put derek "second message" >/dev/null
}

# ── D: the drain ─────────────────────────────────────────────────────────────
spool2; printf '1\n1\n0\n' >"$IDLE_SEQ"; DRAFT=""
_a2a_turn_end_drain derek; rc=$?
is  "D1: busy, busy, idle -> rc 0 (delivered)" "0" "$rc"
is  "D1: exactly ONE message typed, the OLDEST" "first message" "$(cat "$TYPED")"
is  "D1: the other stays spooled" "1" "$(_a2a_queue_depth derek | tr -d ' ')"
is  "D1: the depth marker agent list reads is updated" "1" "$(_a2a_spool_marked derek)"

spool2; printf '1\n' >"$IDLE_SEQ"
t0=$(date +%s); _a2a_turn_end_drain derek; rc=$?; t1=$(date +%s)
is  "D2: never idle -> rc 1" "1" "$rc"
is  "D2: nothing typed" "" "$(cat "$TYPED")"
[[ $((t1 - t0)) -le 6 ]] && ok_t "D2: gives up at its deadline" || bad_t "D2: gives up at its deadline" "$((t1 - t0))s"

spool2; printf '0\n' >"$IDLE_SEQ"; DRAFT="half a sentence from the owner"
_a2a_turn_end_drain derek; rc=$?
is  "D3: idle but the owner's draft is in the composer -> nothing typed" "" "$(cat "$TYPED")"
is  "D3: rc 1 and both still spooled" "1:2" "$rc:$(_a2a_queue_depth derek | tr -d ' ')"
DRAFT=""

rm -rf "$TMPROOT/agent-derek"; : >"$TYPED"; printf '0\n' >"$IDLE_SEQ"
t0=$(now_ms); _a2a_turn_end_drain derek; rc=$?; t1=$(now_ms)
is  "D4: empty spool -> rc 1, at once" "1:fast" "$rc:$( (( t1 - t0 < 900 )) && echo fast || echo "$((t1 - t0))ms")"

# D5: the flush lock. A drain already holding it (the heartbeat sweep, say)
# means this one types nothing.
spool2; printf '0\n' >"$IDLE_SEQ"
exec {LK}>>"$STATE_DIR/a2a-spool/.derek.flush.lock"; flock -n "$LK"
FIVE_A2A_TURN_END_WAIT_SEC=1 _a2a_turn_end_drain derek; rc=$?
is  "D5: lock held elsewhere -> nothing typed" "" "$(cat "$TYPED")"
exec {LK}>&-
_a2a_turn_end_drain derek; rc=$?
is  "D5: lock released -> delivers" "first message" "$(cat "$TYPED")"

# D6: a held account (flush rc 2) does not wait out the deadline.
spool2; printf '0\n' >"$IDLE_SEQ"
_a2a_spool_held() { return 0; }
t0=$(now_ms); FIVE_A2A_TURN_END_WAIT_SEC=10 _a2a_turn_end_drain derek; rc=$?; t1=$(now_ms)
is  "D6: held account -> rc 1 at once, nothing typed" "1:fast:" "$rc:$( (( t1 - t0 < 900 )) && echo fast || echo "$((t1 - t0))ms"):$(cat "$TYPED")"
_a2a_spool_held() { return 1; }

# ── M1: mutation — drop the draft check, D3 must go red ──────────────────────
mut=$(declare -f _a2a_turn_end_drain | sed '/_hb_composer_unsent/d')
[[ "$mut" != *_hb_composer_unsent* && "$mut" == *a2a_queue_flush_one* ]] || bad_t "M1: mutant not built" "$mut"
(
  eval "$mut"
  spool2; printf '0\n' >"$IDLE_SEQ"; DRAFT="half a sentence from the owner"
  _a2a_turn_end_drain derek
  [[ -n "$(cat "$TYPED")" ]]
) && ok_t "M1: without the draft check the owner's draft WOULD be typed over (D3 is load-bearing)" \
  || bad_t "M1: mutation did not change the outcome" "D3 is not grading the draft check"

# ── C: the root verb's caller derivation ─────────────────────────────────────
require_root() { :; }
require_agent() { [[ "$1" == derek ]] || { echo "no agent named '$1'"; exit 4; }; }
_a2a_turn_end_drain() { echo "DRAIN:$1"; return 0; }
out=$(SUDO_USER=agent-derek cmd_agent_a2a_turn_end 2>&1); rc=$?
is  "C1: seat comes from SUDO_USER" "0:DRAIN:derek" "$rc:$out"
out=$(SUDO_USER=agent-derek cmd_agent_a2a_turn_end quinn 2>&1); rc=$?
[[ $rc -ne 0 && "$out" != *DRAIN* ]] && ok_t "C2: an argv target is refused" || bad_t "C2: an argv target is refused" "$rc:$out"
out=$(SUDO_USER=root cmd_agent_a2a_turn_end 2>&1); rc=$?
[[ $rc -ne 0 && "$out" != *DRAIN* ]] && ok_t "C3: root/no agent caller is refused" || bad_t "C3" "$rc:$out"
out=$(SUDO_USER=agent-derek FIVE_A2A_QUEUE=off cmd_agent_a2a_turn_end 2>&1); rc=$?
is  "C4: the queue kill-switch also stops the turn-end drain" "0:" "$rc:$out"

# ── S: the spool reader ──────────────────────────────────────────────────────
spool2
d="$(_a2a_queue_dir derek)"
second=$(ls "$d"/*.msg | sort | tail -1)
printf 'verifier_unacked:DIVE-1' >"${second%.msg}.guard"; touch "${second%.msg}.vouch"
list=$(_a2a_spool_list_json derek)
is  "S1: two messages, oldest first" "first message|second message" "$(jq -r '[.[].message] | join("|")' <<<"$list")"
is  "S2: guard and vouch are reported" "verifier_unacked:DIVE-1:true" "$(jq -r '.[1].guard + ":" + (.[1].vouched|tostring)' <<<"$list")"
has "S2: spooledAt is a timestamp" "T" "$(jq -r '.[0].spooledAt' <<<"$list")"
is  "S3: reading deletes nothing" "2" "$(_a2a_queue_depth derek | tr -d ' ')"
id() { if [[ "${1:-}" == "-un" ]]; then echo agent-quinn; elif [[ "${1:-}" == "-u" ]]; then echo 1001; else command id "$@"; fi; }
out=$(cmd_agent_spool derek 2>&1); rc=$?
[[ $rc -ne 0 && "$out" == *"only seat 'derek'"* ]] && ok_t "S4: another seat's spool is refused to a non-root seat" || bad_t "S4" "$rc:$out"
id() { if [[ "${1:-}" == "-un" ]]; then echo agent-derek; elif [[ "${1:-}" == "-u" ]]; then echo 1002; else command id "$@"; fi; }
out=$(cmd_agent_spool 2>&1); rc=$?
is  "S5: no name = your own seat, human text lists both" "0" "$rc"
has "S5: names the count" "2 message(s) waiting for derek" "$out"
has "S5: shows the body" "second message" "$out"
out=$(cmd_agent_spool --json 2>&1)
is  "S5: --json carries the list" "2" "$(jq -r '.data.spooled | length' <<<"$out")"
unset -f id

# ── W: wiring ────────────────────────────────────────────────────────────────
c=/usr/local/lib/5dive/stop-a2a-drain.sh
s0='{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"other.sh"}]}],"PreToolUse":[{"matcher":"X","hooks":[]}]}}'
s1=$(jq -c --arg c "$c" "$A2A_DRAIN_HOOK_JQ" <<<"$s0")
is  "W1: appends one Stop entry, keeps the existing one" "other.sh|$c" "$(jq -r '[.hooks.Stop[].hooks[].command] | join("|")' <<<"$s1")"
is  "W1: other hook events untouched" "X" "$(jq -r '.hooks.PreToolUse[0].matcher' <<<"$s1")"
s2=$(jq -c --arg c "$c" "$A2A_DRAIN_HOOK_JQ" <<<"$s1")
is  "W2: idempotent" "$s1" "$s2"
is  "W3: empty settings get the hook" "$c" "$(jq -r --arg c "$c" "$A2A_DRAIN_HOOK_JQ"' | .hooks.Stop[0].hooks[0].command' <<<'{}')"
# shellcheck disable=SC1091
source src/cmd_agent_create.sh
set +e
sud=$(render_standard_sudoers agent-derek 0 0)
has "W4: standard seats get the exact no-arg grant" "agent-derek ALL=(root) NOPASSWD: /usr/local/bin/5dive agent _a2a_turn_end"$'\n' "$sud"$'\n'

# ── B: the heartbeat's busy record ───────────────────────────────────────────
# shellcheck disable=SC1091
source src/cmd_heartbeat.sh
set +e
_hb_log() { :; }
registry_read() { printf '{"agents":{"derek":{},"quinn":{}}}'; }
systemctl() { return 0; }
_a2a_queue_depth() { case "$1" in derek) echo 2 ;; quinn) echo "${QD:-1}" ;; esac; }
a2a_queue_flush_one() { case "$1" in derek) return 1 ;; quinn) QD=0; return 0 ;; esac; }
_HB_A2A_DRAIN_BUDGET_SEC=0; _HB_A2A_DRAIN_POLL_SEC=0
QD=1; _hb_a2a_queue_sweep
has "B1: a seat the sweep could not deliver to is recorded busy" " derek " "$_HB_A2A_BUSY_SEATS"
[[ "$_HB_A2A_BUSY_SEATS" != *" quinn "* ]] && ok_t "B2: a seat it delivered to is not" || bad_t "B2" "[$_HB_A2A_BUSY_SEATS]"
{ grep -q '\[\[ "${_HB_A2A_BUSY_SEATS:- }" == \*" ${name} "\* \]\] && _nw_label="mid-turn"' src/cmd_heartbeat.sh \
  && grep -q '_hb_mark_seen "$name" "$now" "$_nw_label"' src/cmd_heartbeat.sh; } \
  && ok_t "B3: the no-work branch reads the busy record (one stamp, label chosen)" || bad_t "B3: the no-work branch reads the busy record"

echo
echo "TESTS pass=$PASS fail=$FAIL"
(( FAIL == 0 ))
