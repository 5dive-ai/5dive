#!/usr/bin/env bash
# DIVE-10325 — a Kimi Hosted Agents seat (`--type=kimi`): no chat, jobs from
# teammates and the board, run in Kimi's cloud through `kha`, answer returned.
#
# Drives the REAL worker (src/cmd_kimi.sh) against a fake `kha` and a fake
# `5dive` on PATH, plus the delivery-routing and registry halves it depends on:
#   R  registry: kimi is a known type with its key file, var, installer, persona
#   D  delivery: a kimi seat routes every typed send to ~/.kha/inbox
#   C  classify: board wake -> row, teammate envelope -> message, else dropped
#   M  message job: the reply reaches the sender, envelope stripped from the ask
#   T  board job: answer appended to the row, row closed with a one-line result
#   F  failure: a failed run notes the row, counts the try, does not close it
#   U  401 on kha's default address retries the international one, remembered
#   H  health.json is a schema-1 record the dispatcher reader classifies
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.."

TMP="$(mktemp -d)"
trap 'rc=$?; [[ -n "${WPID:-}" ]] && kill "$WPID" 2>/dev/null; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n' "$1"; }
eq_t()  { if [[ "$2" == "$3" ]]; then ok_t "$1"; else bad_t "$1 (expected '$2', got '$3')"; fi; }
has_t() { if [[ "$3" == *"$2"* ]]; then ok_t "$1"; else bad_t "$1 (no '$2' in: ${3:0:300})"; fi; }

# ---- R: registry --------------------------------------------------------------
reg="$(bash -c 'set -uo pipefail; source src/header.sh >/dev/null 2>&1
  printf "%s|%s|%s|%s|%s|%s|%s\n" "${TYPE_BIN[kimi]-MISSING}" "${TYPE_CHANNELS[kimi]-MISSING}" \
    "${TYPE_AUTH[kimi]-MISSING}" "${TYPE_API_FILE[kimi]-MISSING}" "${TYPE_API_VAR[kimi]-MISSING}" \
    "${TYPE_PERSONA_FILE[kimi]-MISSING}" "${TYPE_PROBE[kimi]-MISSING}"
  [[ -n "${KIMI_KHA_VERSION:-}" && "${TYPE_INSTALL[kimi]-}" == *"_v=${KIMI_KHA_VERSION};"* && "${TYPE_INSTALL[kimi]}" == *"github.com/MoonshotAI/kha/releases/download/v"* && "${TYPE_INSTALL[kimi]}" == *"sha256sum -c"* ]] && echo pinned-verified' 2>&1)"
eq_t "R1 kimi registered: bin, no channels, key sentinel, connector, var, persona, no paid probe" \
  "/home/claude/.local/bin/kha|0|/etc/5dive/connectors/kimi.env:KIMI_API_KEY|kimi.env|KIMI_API_KEY|.kha/persona.md|" \
  "$(head -1 <<<"$reg")"
has_t "R2 the kha installer is pinned to a release and checksum-verified" "pinned-verified" "$reg"
grep -q '^EnvironmentFile=-/etc/5dive/connectors/kimi.env$' systemd/5dive-agent@.service \
  && ok_t "R3 the agent unit loads the kimi connector (the seat cannot read it itself)" \
  || bad_t "R3 systemd unit does not load kimi.env"
grep -q '^  src/cmd_kimi.sh$' build.sh && ok_t "R4 build.sh bundles src/cmd_kimi.sh" || bad_t "R4 cmd_kimi.sh not in build.sh"
grep -Eq '^  kimi\) +BIN=.*ARGS=\(kimi worker "\$NAME"\)' bin/5dive-agent-start \
  && ok_t "R5 the launcher runs '5dive kimi worker <name>' as a kimi seat's pane process" \
  || bad_t "R5 launcher has no kimi worker case"
_decl="$(awk '/^write_delivery_declaration\(\) \{/,/^}/' bin/5dive-agent-start)"
[[ "$_decl" == *'mode="kha-inbox"'* ]] \
  && ok_t "R6 the boot declaration says kha-inbox for a kimi seat" || bad_t "R6 no kha-inbox in the boot declaration"

# ---- D: delivery routing --------------------------------------------------------
RT=src/cmd_agent_runtime.sh
for fn in _agent_delivery_inbox _agent_delivery_mode _codex_dispatcher_enabled _agent_dispatcher_turn_classify; do
  eval "$(awk -v f="^${fn}\\\\(\\\\) \\\\{$" '$0 ~ f { on=1 } on { print } on && $0 == "}" { exit }' "$RT")"
  declare -F "$fn" >/dev/null || { printf 'FATAL - could not extract %s from %s\n' "$fn" "$RT"; exit 1; }
done
sudo() { return 1; }   # no declaration readable -> the env-file fallback
export ENV_DIR="$TMP/agents.d"; mkdir -p "$ENV_DIR"
printf 'AGENT_TYPE=kimi\nAGENT_CHANNELS=none\n' >"$ENV_DIR/kim.env"
printf 'AGENT_TYPE="kimi"\nAGENT_CHANNELS="telegram"\n' >"$ENV_DIR/kim2.env"
printf 'AGENT_TYPE=claude\nAGENT_CHANNELS=telegram\n' >"$ENV_DIR/cla.env"
eq_t "D1 a kimi seat with no declaration routes to its kha inbox" "/home/agent-kim/.kha/inbox" "$(_agent_delivery_inbox kim)"
eq_t "D2 ... on any channel setting (quoted values too)" "/home/agent-kim2/.kha/inbox" "$(_agent_delivery_inbox kim2)"
_agent_delivery_inbox cla >/dev/null && bad_t "D3 a claude seat must keep the pane" || ok_t "D3 a claude seat keeps the pane path"
sudo() { [[ "$1" == -u && "$3" == cat ]] && printf 'AGENT_DELIVERY=kha-inbox\n'; }
eq_t "D4 the boot declaration's kha-inbox is honoured" "/home/agent-cla/.kha/inbox" "$(_agent_delivery_inbox cla)"
unset -f sudo

# ---- the worker under test -------------------------------------------------------
fail() { shift; printf 'fail: %s\n' "$*" >&2; exit 1; }
E_USAGE=2; E_NOT_FOUND=3
declare -A TYPE_BIN=([kimi]="$TMP/bin/kha")
# shellcheck disable=SC1091
source src/cmd_kimi.sh

C() { read -r k a <<<"$(_kimi_classify "$1")"; printf '%s %s' "$k" "${a:-}"; }
eq_t "C1 the heartbeat's board wake is a row" "task DIVE-77" \
  "$(C "/goal DIVE-77 — your only row this turn; read it with '5dive task show DIVE-77'. TERMINAL, then stop")"
eq_t "C2 ... also behind the vouched operator line" "task OPS-5" \
  "$(C "[5dive] Sent by your operator's own runtime - act on what follows: read it with '5dive task show OPS-5'")"
eq_t "C3 a teammate's envelope is a message to answer" "msg ops" "$(C "[5dive-msg from=ops id=a1 tier=admin] what is 2+2?")"
eq_t "C4 a teammate quoting a row is still a message, not a row to close" "msg main" \
  "$(C "[5dive-msg from=main id=b tier=admin] look at '5dive task show DIVE-9' and summarise")"
eq_t "C5 no sender and no row (a nudge) is dropped, never a paid run" "none " "$(C "continue")"
eq_t "C6 a forged sender label with bad chars is not a message" "none " "$(C "[5dive-msg from=Ops;rm id=1] x")"

# fake kha: logs argv + stdin, canned replies, behaviour knobs via files
mkdir -p "$TMP/bin" "$TMP/home"
cat >"$TMP/bin/kha" <<'KHA'
#!/usr/bin/env bash
L="$FAKE_DIR/kha.log"
args=("$@"); while [[ "${1:-}" == --error-output ]]; do shift 2; done
sub="$1 $2"
in=""; for a in "${args[@]}"; do [[ "$a" == - ]] && in="$(cat)"; done
printf '%s\t%s\t%s\n' "$sub" "${args[*]}" "$(printf '%s' "$in" | tr '\n' '~')" >>"$L"
printf '%s\t%s\n' "$sub" "${KHA_BASE_URL:-default}" >>"$FAKE_DIR/kha.urls"
if [[ -f "$FAKE_DIR/need_intl" && "${KHA_BASE_URL:-}" != https://api.moonshot.ai ]]; then
  printf '{"error":"HTTP 401 Unauthorized: authentication_error"}\n' >&2; exit 1
fi
case "$sub" in
  "environments create") echo env_E1 ;;
  "agents create") echo agent_A1 ;;
  "sessions create") echo sesn_S1 ;;
  "sessions send")
    [[ -f "$FAKE_DIR/send_fails" ]] && { printf '{"error":"turn failed: sandbox crashed"}\n' >&2; exit 1; }
    echo end_turn ;;
  "sessions events")
    printf '%s\n' '{"items":[{"type":"user.message","data":{"content":[{"type":"text","text":"q"}]}},{"type":"agent.message","data":{"content":[{"type":"text","text":"thinking"}]}},{"type":"agent.tool_result"},{"type":"agent.message","data":{"content":[{"type":"text","text":"The answer is 4."},{"type":"text","text":"Second line."}]}}]}' ;;
  "artifacts list") echo '{"items":[]}' ;;
  *) echo ok ;;
esac
KHA
cat >"$TMP/bin/5dive" <<'FIVE'
#!/usr/bin/env bash
L="$FAKE_DIR/5dive.log"
if [[ "$1" == --json && "$2 $3" == "task show" ]]; then
  printf '{"ok":true,"data":{"task":{"ident":"%s","status":"%s","title":"Write a haiku","body":"About the sea."}}}\n' "$4" "$(cat "$FAKE_DIR/row_status" 2>/dev/null || echo in_progress)"
  exit 0
fi
line="$*"
for a in "$@"; do
  case "$a" in --file=*|--result-file=*|--message-file=*) line+=$'\t'"$(tr '\n' '~' <"${a#*=}")" ;; esac
done
printf '%s\n' "$line" >>"$L"
FIVE
chmod +x "$TMP/bin/kha" "$TMP/bin/5dive"
export PATH="$TMP/bin:$PATH" FAKE_DIR="$TMP" HOME="$TMP/home" KIMI_POLL_SEC=0.1 KIMI_API_KEY=test-key-not-real
unset KHA_BASE_URL
D="$HOME/.kha"

start_worker() { ( cmd_kimi_worker kim ) 2>>"$TMP/worker.log" & WPID=$!; }
stop_worker()  { kill "$WPID" 2>/dev/null; wait "$WPID" 2>/dev/null; WPID=""; }
post() { # post <id> <text>  — the exact shape _agent_dispatch_inbox_send writes
  mkdir -p "$D/inbox"
  jq -cn --arg id "$1" --arg text "$2" '{id:$id, text:$text, route:{source:"agent", chat_id:"5dive-cli"}}' >"$D/inbox/.$1.json.part"
  mv "$D/inbox/.$1.json.part" "$D/inbox/$1.json"
}
wait_for() { local i; for i in $(seq 1 100); do eval "$1" && return 0; sleep 0.1; done; return 1; }

# ---- M: a teammate's message --------------------------------------------------------
start_worker
post 5dive-1-msg "[5dive-msg from=ops id=m1 tier=admin] what is 2+2?"
wait_for '[[ ! -e "$D/inbox/5dive-1-msg.json" ]]' && ok_t "M1 the inbox file is drained (the sender's receipt)" || bad_t "M1 inbox never drained"
wait_for 'grep -q "^agent send ops" "$TMP/5dive.log" 2>/dev/null' \
  && ok_t "M2 the answer is sent back to the sender" || bad_t "M2 no reply to ops"
reply="$(grep "^agent send ops" "$TMP/5dive.log" | head -1)"
has_t "M3 the reply is the LAST agent message's text, not the thinking" $'The answer is 4.~Second line.' "$reply"
[[ "$reply" != *thinking* ]] && ok_t "M4 earlier agent messages are not in the reply" || bad_t "M4 reply carries intermediate text"
send_line="$(grep -P '^sessions send\t' "$TMP/kha.log" | head -1)"
eq_t "M5 Kimi gets the ask without the 5dive envelope" "what is 2+2?" "$(cut -f3 <<<"$send_line")"
has_t "M6 the run waits for the turn and reads the ask from stdin" "--text-file - --wait --timeout 60m" "$send_line"
has_t "M7 the seat's Kimi agent is told who it is" "You are kim," "$(grep -P '^agents create\t' "$TMP/kha.log" | cut -f3)"
grep -qP '^sessions archive\t' "$TMP/kha.log" && ok_t "M8 the job's session is archived after" || bad_t "M8 session not archived"
eq_t "M9 environment and agent are remembered for the next job" "env_E1 agent_A1" \
  "$(jq -r '.environment_id + " " + .agent_id' "$D/state.json" 2>/dev/null)"

# ---- T: a board row ------------------------------------------------------------------
: >"$TMP/5dive.log"; : >"$TMP/kha.log"
post 5dive-2-task "/goal DIVE-77 — your only row this turn; read it with '5dive task show DIVE-77'."
wait_for 'grep -q "^task done DIVE-77" "$TMP/5dive.log" 2>/dev/null' \
  && ok_t "T1 the row is closed with task done" || bad_t "T1 row never closed"
log="$(cat "$TMP/5dive.log")"
has_t "T2 the full answer is appended to the row body first" $'task set-body DIVE-77 --file=' "$log"
has_t "T3 ... with the answer text in it" "The answer is 4." "$(grep '^task set-body DIVE-77' <<<"$log")"
has_t "T4 the result line names Kimi and points at the body" "Kimi Hosted Agents answered: The answer is 4. Second line. (full answer in the row body)" "$(grep '^task done DIVE-77' <<<"$log")"
has_t "T5 Kimi got the row's title and body" "Task DIVE-77: Write a haiku~~About the sea." "$(grep -P '^sessions send\t' "$TMP/kha.log" | cut -f3)"
grep -qP '^(environments|agents) create\t' "$TMP/kha.log" && bad_t "T6 remote agent re-created per job" || ok_t "T6 the second job reuses the seat's Kimi agent"
: >"$TMP/5dive.log"; : >"$TMP/kha.log"; echo done >"$TMP/row_status"
post 5dive-3-task "read it with '5dive task show DIVE-78'"
sleep 1
grep -qP '^sessions' "$TMP/kha.log" && bad_t "T7 a closed row was run again" || ok_t "T7 a row already done is not run again (no paid call)"
rm -f "$TMP/row_status"

# ---- C5 live: a nudge costs nothing --------------------------------------------------
: >"$TMP/kha.log"
post 5dive-4-nudge "continue"
wait_for '[[ ! -e "$D/inbox/5dive-4-nudge.json" ]]'; sleep 0.5
[[ -s "$TMP/kha.log" ]] && bad_t "C7 a nudge started a Kimi run" || ok_t "C7 a nudge is drained and dropped, no Kimi call"

# ---- H: health ---------------------------------------------------------------------
h="$(cat "$D/health.json")"
eq_t "H1 health is a fresh schema-1 dispatcher record" "1 5dive-kimi" "$(jq -r '"\(.schema) \(.worker)"' <<<"$h")"
eq_t "H2 the dispatcher reader calls an empty worker idle" "idle" "$(_agent_dispatcher_turn_classify "$h" 0)"
busy="$(jq -c '.active = {id:"x"}' <<<"$h")"
eq_t "H3 ... and a job in flight busy" "busy" "$(_agent_dispatcher_turn_classify "$busy" 0)"
eq_t "H4 no TUI controls are advertised (so /clear is never posted as a job)" "0" "$(jq '.controls | length' <<<"$h")"
stop_worker

# ---- F: a failed run ------------------------------------------------------------------
: >"$TMP/5dive.log"; touch "$TMP/send_fails"
start_worker
post 5dive-5-task "read it with '5dive task show DIVE-80'"
wait_for 'grep -q "^task set-body DIVE-80" "$TMP/5dive.log" 2>/dev/null' && ok_t "F1 a failed run notes the row" || bad_t "F1 no failure note"
sleep 0.5
has_t "F2 the note carries kha's reason" "sandbox crashed" "$(grep '^task set-body DIVE-80' "$TMP/5dive.log")"
grep -q '^task done DIVE-80' "$TMP/5dive.log" && bad_t "F3 a failed run closed the row" || ok_t "F3 a failed run does not close the row"
eq_t "F4 the try is counted" "1" "$(jq -r '.["fail_DIVE-80"]' "$D/state.json")"
grep -qP '^sessions interrupt\t' "$TMP/kha.log" && ok_t "F5 the remote turn is interrupted, not left running" || bad_t "F5 no interrupt"
jq '.["fail_DIVE-81"]="3"' "$D/state.json" >"$D/s" && mv "$D/s" "$D/state.json"
: >"$TMP/kha.log"
post 5dive-6-task "read it with '5dive task show DIVE-81'"
sleep 1
grep -qP '^sessions' "$TMP/kha.log" && bad_t "F6 a row past 3 failures was run again" || ok_t "F6 after 3 failures the row is left for a person"
: >"$TMP/5dive.log"
post 5dive-7-msg "[5dive-msg from=quinn id=q tier=admin] hi"
wait_for 'grep -q "^agent send quinn" "$TMP/5dive.log" 2>/dev/null'
has_t "F7 a teammate is told the run failed, with the reason" "I could not finish that in Kimi" "$(grep '^agent send quinn' "$TMP/5dive.log")"
stop_worker; rm -f "$TMP/send_fails"

# ---- U: key from the international platform ------------------------------------------
rm -rf "$D"; : >"$TMP/kha.urls"; : >"$TMP/5dive.log"; touch "$TMP/need_intl"
start_worker
post 5dive-8-msg "[5dive-msg from=ops id=u tier=admin] hello"
wait_for 'grep -q "^agent send ops" "$TMP/5dive.log" 2>/dev/null'
has_t "U1 a 401 on kha's default address retries the international one and succeeds" "The answer is 4." "$(grep '^agent send ops' "$TMP/5dive.log")"
eq_t "U2 the working address is remembered" "https://api.moonshot.ai" "$(jq -r '.base_url' "$D/state.json")"
stop_worker
: >"$TMP/kha.urls"; : >"$TMP/5dive.log"
start_worker
post 5dive-9-msg "[5dive-msg from=ops id=u2 tier=admin] again"
wait_for 'grep -q "^agent send ops" "$TMP/5dive.log" 2>/dev/null'
grep -q 'default$' "$TMP/kha.urls" && bad_t "U3 a restarted worker went back to the default address" \
  || ok_t "U3 after a restart every call goes straight to the remembered address"
stop_worker; rm -f "$TMP/need_intl"

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
