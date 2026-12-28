#!/usr/bin/env bash
# DIVE-3965 — `5dive-agent-stop-notify` is the systemd half of Codex channel
# crash parity: the notification that has to survive the death of every process
# that could otherwise have sent it.
#
# Graded by RUNNING the shipped script with the environment systemd actually
# hands an ExecStopPost (SERVICE_RESULT/EXIT_CODE/EXIT_STATUS), against a stub
# sender that records its argv. Not by sourcing the classifier: the thing that
# breaks in this file is the wiring between the classifier, the dedup mark and
# the allowFrom read, and a harness that calls one function reaches none of it.
#
# Every negative arm pins the ABSENCE of a send AND a zero exit — an
# ExecStopPost that exits non-zero turns a clean stop into a failed unit, so
# "nothing was sent" is only half of the claim being made here.
set -uo pipefail

TMP=""
trap 'rc=$?; [[ -n "$TMP" ]] && rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT

# DIVE-2211: name the tree this harness grades. No `2>/dev/null` — the helper's
# stderr line IS the payload.
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SUT="${ROOT}/bin/5dive-agent-stop-notify"
[[ -x "$SUT" ]] || { echo "FAIL: $SUT is missing or not executable"; exit 1; }

TMP="$(mktemp -d)"
HOME_DIR="${TMP}/home"
mkdir -p "${HOME_DIR}/.codex/channels/telegram"
printf '{"allowFrom":["1234567890"],"groups":{},"pending":{}}\n' \
  > "${HOME_DIR}/.codex/channels/telegram/access.json"
printf '{"agents":{"tester":{"desiredState":"running"}}}\n' > "${TMP}/agents.json"

SENT="${TMP}/sent.log"
cat > "${TMP}/send-stub" <<'STUB'
#!/usr/bin/env bash
printf '%s\t%s\n' "$1" "${2//$'\n'/ }" >> "$SENT"
STUB
chmod 755 "${TMP}/send-stub"

fails=0
pass() { echo "ok   — $1"; }
fail() { echo "FAIL — $1"; fails=$((fails+1)); }

# run <label> <result> <exit-kind> <exit-val> [extra env assignments...]
run() {
  local label="$1" result="$2" kind="$3" val="$4"; shift 4
  : > "$SENT"
  env -u TELEGRAM_STATE_DIR SERVICE_RESULT="$result" EXIT_CODE="$kind" EXIT_STATUS="$val" \
      TELEGRAM_BOT_TOKEN="stub-token" \
      STOP_NOTIFY_HOME="$HOME_DIR" \
      STOP_NOTIFY_REGISTRY="${TMP}/agents.json" \
      STOP_NOTIFY_STATE_DIR="${TMP}/state" \
      STOP_NOTIFY_SEND_CMD="${TMP}/send-stub" \
      STOP_NOTIFY_SUBSTATE="" \
      SENT="$SENT" \
      "$@" \
      "$SUT" tester
  RC=$?
  OUT="$(cat "$SENT" 2>/dev/null)"
  [[ $RC -eq 0 ]] || fail "$label: exited $RC — an ExecStopPost must always exit 0"
}

silent() { [[ -z "$OUT" ]] && pass "$1" || fail "$1: sent '$OUT'"; }
sent_matching() {
  if grep -qE "$2" <<<"$OUT"; then pass "$1"; else fail "$1: got '$OUT', wanted /$2/"; fi
  grep -q '^1234567890	' <<<"$OUT" || fail "$1: did not address the allowFrom chat"
}

# ── 1. the quiet cases ──────────────────────────────────────────────────────
run "clean exit" success exited 0
silent "a clean exit says nothing"

run "operator stop" signal killed TERM
silent "a SIGTERM (the ordinary restart/stop path) says nothing"

rm -rf "${TMP}/state"
printf '{"agents":{"tester":{"desiredState":"stopped"}}}\n' > "${TMP}/agents.json"
run "deliberate stop" exit-code exited 1
silent "a recorded operator stop says nothing even when the exit is non-zero"
printf '{"agents":{"tester":{"desiredState":"running"}}}\n' > "${TMP}/agents.json"

# ── 2. cause awareness ──────────────────────────────────────────────────────
rm -rf "${TMP}/state"
run "oom" oom-kill killed KILL
sent_matching "an OOM kill is reported as running out of memory" 'ran out of memory'

rm -rf "${TMP}/state"
run "permanent 3" exit-code exited 3
sent_matching "a not-installed CLI says it will NOT be retried" 'NOT be retried'
grep -q 'plugin is not installed' <<<"$OUT" || fail "exit 3 must name the missing install, not just the number"

rm -rf "${TMP}/state"
run "crash loop" start-limit-hit exited 1
sent_matching "a start-limit trip says systemd gave up" 'gave up'

rm -rf "${TMP}/state"
run "sigkill" signal killed KILL
sent_matching "a SIGKILL is reported as a kill, naming memory as the likely cause" 'killed \(signal KILL\).*ran out of memory'

# The causes above must not be the same sentence — the whole point of the row.
rm -rf "${TMP}/state"
run "oom text" oom-kill killed KILL; oom_text="$OUT"
rm -rf "${TMP}/state"
run "exit text" exit-code exited 9; exit_text="$OUT"
[[ "$oom_text" != "$exit_text" ]] \
  && pass "two different causes produce two different sentences" \
  || fail "OOM and a bare non-zero exit produced identical text"

# DIVE-10153: what systemd REALLY hands over on an oom-kill under the default
# OOMPolicy=stop. systemd SIGTERMs the main process on the way down, so the
# main process reads killed/TERM, and the old order took that for an operator
# stop and said nothing: the exact case the notifier was built for.
rm -rf "${TMP}/state"
run "oom as systemd reports it" oom-kill killed TERM
sent_matching "an oom-kill whose main process got systemd's SIGTERM is still reported" 'ran out of memory'
for r in watchdog timeout; do
  rm -rf "${TMP}/state"
  run "$r with TERM" "$r" killed TERM
  [[ -n "$OUT" ]] && pass "a $r whose main process got SIGTERM is still reported" \
                  || fail "a $r with killed/TERM was taken for an operator stop"
done

# DIVE-10153: from OnFailure= systemd hands MONITOR_-prefixed names, not the
# ExecStopPost ones. Only the MONITOR_ set is given here.
rm -rf "${TMP}/state"
: > "$SENT"
env -u SERVICE_RESULT -u EXIT_CODE -u EXIT_STATUS \
    MONITOR_SERVICE_RESULT=oom-kill MONITOR_EXIT_CODE=killed MONITOR_EXIT_STATUS=TERM \
    TELEGRAM_BOT_TOKEN="stub-token" STOP_NOTIFY_HOME="$HOME_DIR" \
    STOP_NOTIFY_REGISTRY="${TMP}/agents.json" STOP_NOTIFY_STATE_DIR="${TMP}/state" \
    STOP_NOTIFY_SEND_CMD="${TMP}/send-stub" STOP_NOTIFY_SUBSTATE="auto-restart" \
    SENT="$SENT" "$SUT" tester
rc=$?; OUT="$(cat "$SENT")"
[[ $rc -eq 0 ]] || fail "MONITOR_ run exited $rc"
sent_matching "the OnFailure= (MONITOR_) variables are read" 'ran out of memory'

# ── 2b. will it come back? (DIVE-10153) ─────────────────────────────────────
# The old text said "will not come back on its own" while Restart=on-failure
# brought the seat back 3s later. The note follows the seat unit's SubState.
rm -rf "${TMP}/state"
run "restart queued" oom-kill killed TERM STOP_NOTIFY_SUBSTATE=auto-restart
sent_matching "a queued restart says it is restarting" 'restarting on its own'
grep -q 'will not' <<<"$OUT" && fail "a queued restart still says 'will not'"

rm -rf "${TMP}/state"
run "already back" oom-kill killed TERM STOP_NOTIFY_SUBSTATE=running
sent_matching "a seat already back up says it restarted" 'already restarted'

rm -rf "${TMP}/state"
run "no restart" oom-kill killed TERM STOP_NOTIFY_SUBSTATE=failed
sent_matching "a failed unit with no restart coming says so" 'will not restart on its own'
grep -q 'restarting' <<<"$OUT" && fail "a failed unit claims it is restarting"

rm -rf "${TMP}/state"
run "unknown state" oom-kill killed TERM
if grep -qE 'restart|will not' <<<"$OUT"; then
  fail "with no SubState the text guessed: '$OUT'"
else
  pass "with no SubState the text makes no claim about a restart"
fi

rm -rf "${TMP}/state"
run "permanent, failed" exit-code exited 3 STOP_NOTIFY_SUBSTATE=failed
grep -q 'will not restart' <<<"$OUT" \
  && fail "a permanent failure got a second 'will not restart' on top of its own" \
  || pass "a permanent failure keeps its own sentence, no doubled note"

# ── 3. dedup, and what it must NOT swallow ──────────────────────────────────
rm -rf "${TMP}/state"
run "first crash" exit-code exited 9
[[ -n "$OUT" ]] && pass "the first crash of a window is sent" || fail "the first crash was suppressed"

run "repeat crash" exit-code exited 9
silent "an identical cause inside the window is suppressed"

run "different cause" oom-kill killed KILL
[[ -n "$OUT" ]] \
  && pass "a DIFFERENT cause inside the same window is still sent" \
  || fail "dedup swallowed a different failure — a crash-loop would hide an OOM"

# A window that has elapsed re-opens, and the message carries the count of what
# was suppressed: "it crashed" and "it has crashed 3 times" are different facts.
rm -rf "${TMP}/state"
run "t0" exit-code exited 9
run "t1" exit-code exited 9
run "t2" exit-code exited 9
run "after window" exit-code exited 9 STOP_NOTIFY_DEDUP_SECS=0
if grep -q 'further occurrence' <<<"$OUT"; then
  pass "the next message after a suppressed run reports how many were suppressed"
else
  fail "suppressed repeats were dropped without a count: '$OUT'"
fi

# ── 4. it must not send where it has no addressee or no token ───────────────
rm -rf "${TMP}/state"
: > "$SENT"
env -u TELEGRAM_BOT_TOKEN SERVICE_RESULT=oom-kill EXIT_CODE=killed EXIT_STATUS=KILL \
    STOP_NOTIFY_HOME="$HOME_DIR" STOP_NOTIFY_REGISTRY="${TMP}/agents.json" \
    STOP_NOTIFY_STATE_DIR="${TMP}/state2" STOP_NOTIFY_SEND_CMD="${TMP}/send-stub" \
    SENT="$SENT" "$SUT" tester
rc=$?
[[ $rc -eq 0 && ! -s "$SENT" ]] \
  && pass "no bot token: silent, and still exit 0" \
  || fail "no-token path sent '$(cat "$SENT")' rc=$rc"

rm -rf "${TMP}/state"
run "no access file" oom-kill killed KILL STOP_NOTIFY_HOME="${TMP}/empty-home"
silent "an agent with no paired channel state is silent"

env SERVICE_RESULT=oom-kill "$SUT" >/dev/null 2>&1
[[ $? -eq 0 ]] && pass "a missing agent name exits 0 instead of erroring" \
               || fail "a missing agent name did not exit 0"

# ── 5. the unit wiring (DIVE-10153) ─────────────────────────────────────────
# Text checks on the shipped units: the behaviour they configure is systemd's,
# measured on systemd 255 when this was written (OnFailure= fires in
# auto-restart with MONITOR_ set; OOMPolicy=continue keeps the unit running when
# a child is OOM-killed). What can regress here is the wiring, so pin that.
SEAT="${ROOT}/systemd/5dive-agent@.service"
NOTIFY="${ROOT}/systemd/5dive-agent-stop-notify@.service"
section() { awk -v s="[$2]" '/^\[/{in_s=($0==s)} in_s' "$1"; }
seat_svc=$(section "$SEAT" Service); seat_unit=$(section "$SEAT" Unit)
grep -qx 'OOMPolicy=continue' <<<"$seat_svc" \
  && pass "the seat unit keeps running when one child is OOM-killed (OOMPolicy=continue)" \
  || fail "seat unit has no OOMPolicy=continue in [Service]"
# DIVE-11084: the memory cap is opt-in, so the template itself sets none (a
# default cap stopped heavy jobs on boxes that never asked for one).
grep -qE '^Memory(Max|High|SwapMax)=' <<<"$seat_svc" \
  && fail "the seat template sets a memory cap; the cap must be opt-in (drop-in only)" \
  || pass "the seat template sets no memory cap by default (opt-in)"
grep -qx 'OnFailure=5dive-agent-stop-notify@%i.service' <<<"$seat_unit" \
  && pass "the seat unit's failure starts the notifier unit" \
  || fail "seat unit has no OnFailure=5dive-agent-stop-notify@%i.service in [Unit]"
grep -q '^ExecStopPost=.*stop-notify' "$SEAT" \
  && fail "the notifier is still an ExecStopPost inside the dying cgroup" \
  || pass "the notifier no longer runs inside the seat's cgroup"
if [[ -f "$NOTIFY" ]]; then
  notify_svc=$(section "$NOTIFY" Service); notify_unit=$(section "$NOTIFY" Unit)
  grep -qx 'ExecStart=-/usr/local/bin/5dive-agent-stop-notify %i' <<<"$notify_svc" \
    && pass "the notifier unit runs the notifier for the instance" \
    || fail "notifier unit ExecStart is not the notifier"
  grep -qx 'User=agent-%i' <<<"$notify_svc" \
    && pass "the notifier unit runs as the seat's user" || fail "notifier unit User= is not agent-%i"
  grep -qx 'EnvironmentFile=-/etc/5dive/connectors/telegram-%i.env' <<<"$notify_svc" \
    && pass "the notifier unit loads the seat's bot token" || fail "notifier unit does not load telegram-%i.env"
  grep -qx 'StartLimitIntervalSec=0' <<<"$notify_unit" \
    && pass "a crash loop cannot rate-limit the notifier into silence" || fail "notifier unit has a start limit"
else
  fail "systemd/5dive-agent-stop-notify@.service is missing"
fi
grep -q 'fetch_optional_at_pin "systemd/5dive-agent-stop-notify%40.service"' "${ROOT}/install.sh" \
  && pass "install.sh installs the notifier unit (tolerant at an older pin)" \
  || fail "install.sh never installs the notifier unit"

# ── 6. the turn that was cut off is put back (DIVE-10447) ───────────────────
#
# Graded on the SPOOL the heartbeat drains (~/.5dive/a2a-queue/*.msg), against
# a Claude Code transcript shaped like the real one: a prompt, a tool_use, its
# tool_result, and no end_turn after it.
SPOOL="${HOME_DIR}/.5dive/a2a-queue"
TDIR="${HOME_DIR}/.claude/projects/-home-tester"
mkdir -p "$TDIR"
printf '{"agents":{"tester":{"desiredState":"running"}}}\n' > "${TMP}/agents.json"
VLINE="[5dive] Sent by your operator's own runtime - act on what follows:"

# transcript <prompt> <finished:0|1> [session] — one session file, written now.
transcript() {
  rm -f "$TDIR"/*.jsonl
  {
    jq -cn '{type:"file-history-snapshot"}'
    jq -cn --arg p "$1" '{type:"user",isSidechain:false,message:{role:"user",content:$p}}'
    jq -cn '{type:"assistant",isSidechain:false,message:{role:"assistant",stop_reason:"tool_use",content:[{type:"tool_use",id:"t1",name:"Bash",input:{}}]}}'
    jq -cn '{type:"user",isSidechain:false,message:{role:"user",content:[{type:"tool_result",tool_use_id:"t1",content:"Exit code 137"}]}}'
    if [[ "$2" == "1" ]]; then
      jq -cn '{type:"assistant",isSidechain:false,message:{role:"assistant",stop_reason:"end_turn",content:[{type:"text",text:"done"}]}}'
    fi
    jq -cn '{type:"cost-state"}'
  } > "${TDIR}/${3:-sess-1}.jsonl"
}
spool_reset() { rm -rf "$SPOOL" "${TMP}/state"; }
spooled() { cat "$SPOOL"/*.msg 2>/dev/null; }
nmsg() { find "$SPOOL" -maxdepth 1 -name '*.msg' 2>/dev/null | wc -l; }
nvouch() { find "$SPOOL" -maxdepth 1 -name '*.vouch' 2>/dev/null | wc -l; }

MSG='[5dive-msg from=axe id=abc tier=admin] DIVE-1387 is done; send the partner the follow-up email.'

spool_reset; transcript "$MSG" 0
run "oom mid-turn" oom-kill killed TERM
got="$(spooled)"
if [[ "$(nmsg)" -eq 1 ]] && [[ "$got" == "[5dive-redeliver]"* ]] && [[ "$got" == *"$MSG"* ]] \
   && [[ "$got" == *"ran out of memory"* ]]; then
  pass "an OOM mid-turn re-spools the message the seat was handling, saying why"
else
  fail "oom mid-turn: $(nmsg) spooled, got '$got'"
fi
[[ "$(nvouch)" -eq 0 ]] && pass "an unvouched original is redelivered unvouched" \
  || fail "an unvouched original came back vouched"
[[ -z "$(find "$SPOOL" -maxdepth 1 -name '.*.part' 2>/dev/null)" ]] \
  && pass "no partial spool file is left behind" || fail "a .part file was left in the spool"

spool_reset; transcript "$MSG" 0
run "kill mid-turn" signal killed KILL
[[ "$(nmsg)" -eq 1 ]] && pass "a KILL of the main process (OOMPolicy=continue's OOM) redelivers too" \
  || fail "signal/KILL mid-turn spooled $(nmsg)"

spool_reset; transcript "$MSG" 1
run "oom after end_turn" oom-kill killed TERM
[[ "$(nmsg)" -eq 0 ]] && pass "a finished turn is not redelivered" || fail "a finished turn was re-spooled: '$(spooled)'"

spool_reset; transcript "$MSG" 0
run "operator stop mid-turn" signal killed TERM
[[ "$(nmsg)" -eq 0 ]] && pass "an ordinary stop/restart never redelivers" || fail "an operator stop re-spooled"

spool_reset; transcript "$MSG" 0
printf '{"agents":{"tester":{"desiredState":"stopped"}}}\n' > "${TMP}/agents.json"
run "deliberate stop mid-turn" oom-kill killed TERM
[[ "$(nmsg)" -eq 0 ]] && pass "a seat its operator stopped is not handed its turn back" || fail "a deliberate stop re-spooled"
printf '{"agents":{"tester":{"desiredState":"running"}}}\n' > "${TMP}/agents.json"

spool_reset; transcript "[5dive-redeliver] Your seat ran out of memory and was stopped. ...

$MSG" 0
run "redelivery died again" oom-kill killed TERM
[[ "$(nmsg)" -eq 0 ]] && pass "a redelivery is redelivered at most once (no OOM loop)" || fail "a redelivery was re-spooled"

spool_reset; transcript "${VLINE} "$'\n\n<pasted_content id="7f3a">\n'"${MSG}"$'\n</pasted_content id="7f3a">' 0
run "vouched mid-turn" oom-kill killed TERM
got="$(spooled)"
if [[ "$(nmsg)" -eq 1 && "$(nvouch)" -eq 1 ]] && [[ "$got" == *"$MSG"* ]] && [[ "$got" != *"pasted_content"* ]] \
   && [[ "$got" != *"$VLINE"* ]]; then
  pass "a vouched original comes back vouched, unwrapped from its paste tags"
else
  fail "vouched mid-turn: $(nmsg) msg, $(nvouch) vouch, got '$got'"
fi

spool_reset; transcript "${VLINE} "$'\n\n<pasted_content id="1b2c">\n/goal DIVE-1 — your only row\n</pasted_content id="1b2c">' 0
run "goal dispatch mid-turn" oom-kill killed TERM
[[ "$(nmsg)" -eq 0 ]] && pass "a /goal dispatch is left to the heartbeat" || fail "a /goal dispatch was re-spooled"

spool_reset; transcript "$MSG" 0
touch -d '2 hours ago' "${TDIR}/sess-1.jsonl"
run "stale transcript" oom-kill killed TERM
[[ "$(nmsg)" -eq 0 ]] && pass "an old session's unfinished turn is not resurrected" || fail "a stale transcript was re-spooled"

spool_reset; transcript "$MSG" 0
run "first oom" oom-kill killed TERM
# The second OOM is a NEW session's turn (the redelivered one died again in the
# restarted seat); the same turn twice is DIVE-10520's at-most-once, section 7.
rm -rf "$SPOOL"; transcript "$MSG" 0 sess-2
run "second oom in the dedup window" oom-kill killed TERM
silent "the second OOM's alert is deduped"
[[ "$(nmsg)" -eq 1 ]] && pass "the alert's dedup does not swallow the redelivery" || fail "dedup swallowed the redelivery"

spool_reset; transcript "$MSG" 0
run "no token" oom-kill killed TERM TELEGRAM_BOT_TOKEN=
[[ "$(nmsg)" -eq 1 ]] && pass "a seat with no Telegram still gets its turn back" || fail "no token: redelivery skipped"

spool_reset; rm -f "$TDIR"/*.jsonl
run "no transcript" oom-kill killed TERM
[[ "$(nmsg)" -eq 0 ]] && pass "no transcript (another runtime) spools nothing" || fail "no transcript spooled something"

# ── 7. a restart 5dive made hands the turn back (DIVE-10520) ────────────────
#
# 5dive-agent-start runs `--on-start` before every launch of a Claude Code
# seat. A stop that is followed by a start (agent config, import, plugin
# install, update, reboot) cut the turn; this is where it is put back. Graded
# by running the shipped script the way 5dive-agent-start does.
start_run() {   # [extra env...]
  OUT="$(env STOP_NOTIFY_HOME="$HOME_DIR" STOP_NOTIFY_STATE_DIR="${TMP}/state" \
         STOP_NOTIFY_REGISTRY="${TMP}/agents.json" "$@" "$SUT" --on-start tester)"
  RC=$?
  [[ $RC -eq 0 ]] || fail "on-start exited $RC — it runs inside a seat's start and must exit 0"
}
CH='<channel source="plugin:dashboard:dashboard" chat_id="dashboard" user="owner" ts="2026-12-13T02:10:02Z">find me three suppliers</channel>'

spool_reset; transcript "$CH" 0
start_run
got="$(spooled)"
if [[ "$(nmsg)" -eq 1 && "$got" == "[5dive-redeliver]"* && "$got" == *"was restarted"* && "$got" == *"$CH"* ]]; then
  pass "a start after a mid-turn stop re-spools the cut-off chat message, channel tag and all"
else
  fail "on-start mid-turn: $(nmsg) spooled, got '$got'"
fi
[[ "$OUT" == "$SPOOL"/*.msg && -f "$OUT" ]] && pass "on-start prints the spooled file, for the fast typer" \
  || fail "on-start printed '$OUT', not the spool file"

start_run
[[ "$(nmsg)" -eq 1 && -z "$OUT" ]] && pass "a second start on the same transcript hands nothing back (at most once)" \
  || fail "second start: $(nmsg) spooled, printed '$OUT'"

spool_reset; transcript "$CH" 0
run "oom, then the restart's own start" oom-kill killed TERM
start_run
[[ "$(nmsg)" -eq 1 && -z "$OUT" ]] && pass "a crash's notifier and the restart that follows spool the turn once, not twice" \
  || fail "crash + start: $(nmsg) spooled"

spool_reset; transcript "$CH" 0
start_run
rm -rf "$SPOOL"
run "restart first, then a late OnFailure" oom-kill killed TERM
[[ "$(nmsg)" -eq 0 ]] && pass "whichever caller claims the turn first, the other stays quiet" \
  || fail "start + late notifier: $(nmsg) spooled"

spool_reset; transcript "$CH" 0
mkdir -p "${TMP}/state"; : > "${TMP}/state/operator-stop"
start_run
[[ "$(nmsg)" -eq 0 && -z "$OUT" ]] && pass "after '5dive agent stop', a later start does not resurrect the turn" \
  || fail "operator-stop: $(nmsg) spooled"
[[ ! -e "${TMP}/state/operator-stop" ]] && pass "the operator-stop marker is consumed by that start" \
  || fail "the operator-stop marker was left behind"

spool_reset; transcript "$CH" 1
start_run
[[ "$(nmsg)" -eq 0 ]] && pass "a start after a finished turn hands nothing back" || fail "finished turn re-spooled on start"

spool_reset; transcript "$CH" 0
printf '%s\n' "$(jq -cn '{type:"user",isSidechain:false,message:{role:"user",content:[{type:"text",text:"[Request interrupted by user for tool use]"}]}}')" >> "${TDIR}/sess-1.jsonl"
start_run
[[ "$(nmsg)" -eq 0 ]] && pass "a turn ended with Escape (agent halt, a person) is not handed back" \
  || fail "an interrupted turn was re-spooled: '$(spooled)'"

spool_reset; transcript "$CH" 0
jq -c 'if .type=="user" and (.message.content|type)=="string" then .isMeta=true else . end' "${TDIR}/sess-1.jsonl" > "${TMP}/m.jsonl" \
  && mv "${TMP}/m.jsonl" "${TDIR}/sess-1.jsonl"
start_run
[[ "$(nmsg)" -eq 1 ]] && pass "a channel message is found even when its record is flagged isMeta" \
  || fail "an isMeta channel record was missed"

# DIVE-11953: Claude Code's compaction summary is a user record of its own. An
# idle seat got it back as "the message it was handling".
summary() { jq -cn '{type:"user",isSidechain:false,isCompactSummary:true,message:{role:"user",content:"This session is being continued from a previous conversation that ran out of context."}}' >> "${TDIR}/sess-1.jsonl"; }
spool_reset; transcript "$CH" 1; summary
start_run
[[ "$(nmsg)" -eq 0 && -z "$OUT" ]] && pass "a finished turn, then an idle compaction, hands nothing back" \
  || fail "idle compaction was re-spooled: '$(spooled)'"
spool_reset; transcript "$CH" 0; summary
start_run
got="$(spooled)"
[[ "$(nmsg)" -eq 1 && "$got" == *"$CH"* && "$got" != *"being continued"* ]] \
  && pass "a turn cut right after a mid-turn compaction hands back the real message" || fail "mid-turn compaction: '$got'"
spool_reset; transcript "$CH" 0; summary
jq -cn '{type:"assistant",isSidechain:false,message:{role:"assistant",stop_reason:"tool_use",content:[{type:"tool_use",id:"t2",name:"Bash",input:{}}]}}' >> "${TDIR}/sess-1.jsonl"
start_run
got="$(spooled)"
[[ "$(nmsg)" -eq 1 && "$got" == *"$CH"* && "$got" != *"being continued"* ]] \
  && pass "... and so does one that worked on for a while after it" || fail "work after compaction: '$got'"

spool_reset; transcript "$CH" 0
touch -d '2 hours ago' "${TDIR}/sess-1.jsonl"
start_run
[[ "$(nmsg)" -eq 0 ]] && pass "a start long after the stop does not resurrect an old turn" || fail "stale transcript re-spooled on start"

# The wiring: 5dive-agent-start calls it before the new session, and types what
# it printed; `agent stop` writes the marker.
grep -q -- '--on-start "\$NAME"' "${ROOT}/bin/5dive-agent-start" \
  && pass "5dive-agent-start runs the on-start redelivery" || fail "5dive-agent-start does not call --on-start"
a="$(grep -n -- '--on-start "\$NAME"' "${ROOT}/bin/5dive-agent-start" | head -1 | cut -d: -f1)"
b="$(grep -n '^/usr/bin/tmux new-session' "${ROOT}/bin/5dive-agent-start" | head -1 | cut -d: -f1)"
[[ -n "$a" && -n "$b" ]] && (( a < b )) && pass "it reads the old transcript before the new session starts" \
  || fail "on-start is not ahead of tmux new-session ($a vs $b)"
grep -q 'mv "\$REDELIVER_SPOOLED" "\$_claimed"' "${ROOT}/bin/5dive-agent-start" \
  && pass "the fast typer claims the spool file by rename before typing" || fail "the fast typer does not claim by rename"
_cmd_stop_src="$(sed -n '/^cmd_stop()/,/^}/p' "${ROOT}/src/cmd_agent_runtime.sh")"
grep -q 'operator-stop' <<<"$_cmd_stop_src" \
  && pass "'5dive agent stop' leaves the operator-stop marker" || fail "cmd_stop writes no operator-stop marker"

echo "--- $fails failure(s)"
[[ $fails -eq 0 ]]
