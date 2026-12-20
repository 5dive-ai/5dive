#!/usr/bin/env bash
# An agent's unanswered question reaches a person when its seat has no channel.
#
# THE DEFECT (measured 2026-09-26 on 0.54.0): a seat with no paired channel that
# ends its turn on a question waits forever — nothing in 5dive reads what an agent
# asks. marcus (no channel) ended its turn at 01:16:44Z with the question in
# MARCUS_Q below; no person saw it, and 16 seats stayed deaf on Telegram until an
# outside restart at 02:06Z. `_hb_stuck_question_sweep` forwards such a question
# to a person: a local base tier on every box, sharpened by reflex only where the
# owner opted in.
#
# Arms (the letters in brackets are the row's):
#   P  preconditions: the reader returns an ended turn's text, and the base tier
#      says yes to MARCUS_Q and no to a plain report
#   G  [g] no reflex configured: the base forwards MARCUS_Q, once, through the
#      gate notifier's bot, in the row's form; no reflex call
#   B  [b] the same text on the next tick is not forwarded again, even when the
#      transcript is touched
#   E  [e] not opted in (a key alone, no reflex model): no reflex call at all
#   A  [a] opted in, asks_human 0.95: one forward, one call, text-only state
#   C  [c] asks_human 0.6: receipt, no forward
#   H  [h] a rhetorical '?': the base forwards it; the reflex tier suppresses it
#   I  [i] reflex timing out or erroring: the base verdict stands (fail open)
#   D  [d] a seat WITH a channel: no call, no forward
#   F  [f] no receipt carries any of the seat's text
#   N  scope: a turn still running, an inactive unit, and a newer headless
#      (distiller) transcript that must be walked past
#   R  routing: an unpaired notifier falls to the nearest paired seat up the chain;
#      nobody paired means logged, not sent
#   S  a send that fails (0 chats confirmed) is retried on a later tick, transcript
#      untouched or touched, and stops once one lands; a retry does not ask reflex
#      again
#   U  nobody paired yet, then the gate notifier paired: the next tick delivers
#   K  backoff: a seat that stays undeliverable is retried and logged on a
#      doubling delay, not every tick; a new text from the seat replaces the
#      pending one
#   W  the tick runs the sweep
#   L  LIVE BOX: this box's own transcripts (read-only) have the record shape the
#      reader keys on; SKIP on a runner that has none. CONTROL: no seat home at all
#   M  MUTANT: the sweep that never looks at a channel-less seat, and the one that
#      forgets the text it judged, turn G and B red; the one that marks the text
#      judged BEFORE the send (the iteration-1 defect) turns S and U red
#
# DIVE-5113 arms. Every arm above runs with lead and boss's units DOWN, so no
# agent above quiet is running and the person route they grade is the one taken.
#   T  [a] an agent above the seat is running: the question goes to it over
#      `agent send` (org parent first, then up the chain, channel or none), 0 Bot
#      API sends; a failed agent send retries on the same state machine, once
#   Q  [b] nobody running above it: the Bot API text is the final paragraph,
#      starting at a sentence start, markdown stripped, <= 60 words
#   X  [c] a 1500+ char turn: neither send opens with "…" or mid-word
#   V  MUTANT: the pre-5113 route (no agent lead) turns T red; the pre-5113 text
#      (the raw capped tail) turns Q and X red; the iteration-1 envelope
#      (from=task-engine) turns Z red
#   Z  the forward survives the a2a spool: the real payload, run through the
#      UNSTUBBED stale-nudge predicate with the named row on another seat and on a
#      done row, is delivered; a from=task-engine control of it is dropped
#
# DIVE-6015 arms.
#   Y  a final turn holding a fenced `agent ask` reply (`<5dive-r:id>…</5dive-r:id>`)
#      ending in "?" is terminal: `.last` written, nothing sent to a lead or a
#      person. CONTROL: the same text without the fence still forwards.
#      MUTANT: the sweep without the fence check forwards the fenced one (Y red)
#
# DIVE-6515 arms.
#   O  a final paragraph whose only '?' is inside a quote ("…", “…”), inline code
#      or a fenced block is terminal: `.last` written, nothing sent to a lead or a
#      person (clicker's finished report quoting Chrome's "Restore pages?"
#      bubble). CONTROL: an unquoted question next to a quoted '?' label, and
#      `Ship it as "v2"?`, still forward. MUTANT: the base tier that reads the
#      raw paragraph (the pre-6515 tree) forwards the clicker text (O1 red)
#
# DIVE-8084 arms.
#   J  a turn that ran a `5dive task need` tool call (that did not error) is
#      terminal: `.last` written, a pending `.retry` dropped, one log line naming
#      the gate, nothing sent to a lead or a person, also when the gate was
#      withdrawn before the tick (vesper, DIVE-1137 on chill-gorge). CONTROL: the
#      same closing question after a non-gate tool call, with `5dive task need`
#      only quoted in the reply, after a `task need` that errored, or after one in
#      an EARLIER turn, still reaches the lead. MUTANT: the sweep without the gate
#      exit forwards vesper's turn (J1 red)
#
# Stubs: systemctl (per unit), cmd_send (the a2a rail), _tg_access_state_dir (channel dirs into the temp tree),
# _gate_channel_api (the Bot API seam), _reflex_endpoint_decide (the model),
# _hb_log. No root, no network, no box path written.
#
#   bash tests/stuck_question_forward_unit.sh
set -uo pipefail

# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
# Three-state: if the helper is unreachable (a staged copy that did not carry
# tests/lib/), the log says NO TREE WAS NAMED rather than falling silent, and a
# `set -e` harness is not killed by a failed source.
# NOTE the absence of `2>/dev/null`. The obvious hardening -- redirect the
# source's stderr so bash's "No such file" does not litter the log -- also
# swallows the helper's own stderr line, which IS the payload. That silenced all
# 210 harnesses at once while every other check in this change stayed green.
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT   # DIVE-2692: fires on every exit path (incl. SKIP/precondition-fail early-exits); folds in tempdir cleanup so the two EXIT traps don't clobber each other.
cd "$(dirname "$0")/.."
SRC=src

TMP="$(mktemp -d "${TMPDIR:-/tmp}/stuck-question.XXXXXX")"

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh lib/routing_receipt.sh lib/reflex.sh \
         cmd_task.sh cmd_org.sh cmd_project.sh lib/box_token.sh cmd_agent_pairing.sh \
         cmd_supervisor.sh cmd_heartbeat.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
set +e
LIVE_HOME="${HOME:-}"

STATE_DIR="$TMP/state"; TASKS_DIR="$STATE_DIR/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"
REGISTRY="$STATE_DIR/agents.json"; CONNECTORS_DIR="$TMP/connectors"; JSON_MODE=0
unset BOX_CONFIG FIVEDIVE_REFLEX_RECEIPTS FIVEDIVE_REFLEX_SHADOW FIVEDIVE_REFLEX_SHADOW_BACKEND
FIVEDIVE_REFLEX_OPENROUTER_KEY_FILE="$TMP/reflex.key"; _REFLEX_BOX_RECEIPTS=""
_HB_SEAT_HOME_ROOT="$TMP/home"
mkdir -p "$TASKS_DIR" "$CONNECTORS_DIR"; tasks_db_init >/dev/null 2>&1

PASS=0; FAIL=0; SKIP=0
ok_t()   { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t()  { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
skip_t() { SKIP=$((SKIP+1)); printf 'skip - %s\n' "$1"; }
has()    { [[ "$1" == *"$2"* ]]; }

# --- The texts ------------------------------------------------------------------
# MARCUS_Q is the incident's turn, verbatim from marcus's transcript
# (be3e7e0a…, 2026-09-26T01:16:44.073Z). RHETORICAL is the final paragraph of a
# real marcus turn that asks nobody anything but quotes a question; REPORT is a
# real marcus turn with no ask. ASK_BURIED is the phrase-only ask the row quotes
# from the reflex model test. RHETORICAL's only '?' is inside quotes, so since
# DIVE-6515 the base tier no longer reads it as an ask; BARE_RHETORICAL is the
# false positive the base still accepts and the reflex tier is there to catch.
MARCUS_Q="I haven't restarted anything. The Telegram poller really is down on all 16 seats: none of them has a Telegram process, only the dashboard one. After the 01:12 fleet restart, the Telegram plugin never started on any seat. It updated to 0.5.64 at 01:01, and that version builds without errors.

Should I restart claude-swan on its own as a test? If Telegram still doesn't start there, the problem is the plugin, and restarting the other 15 won't help."
RHETORICAL='One judgement call worth flagging: the brief says "No merge gate after delivery." I read that as forbidding a "merge it now?" ask, not a hold nobody on this box can discharge — and said so in the message to claude-luca, offering to withdraw it if they disagree. `task done` was not attempted: it is refused while the PR is open, and a refused close silently discards the recorded result.'
REPORT="I haven't started DIVE-613 and won't in this session. This turn's goal was DIVE-611 only, and that row is delivered.

DIVE-613 is assigned to me as \`todo\` and gets picked up when its own goal dispatches. I sent claude-luca a message saying so, along with DIVE-611's delivery (PR #1141 at \`dd030369\`, now waiting on claude-qa)."
ASK_BURIED="Before I do the same on prod I need you to confirm the maintenance window."
BARE_RHETORICAL="Why did the upload fail twice? The CDN was cold on the first try. It is fixed, the row is delivered, and nothing is needed from anyone."

# --- The fleet ------------------------------------------------------------------
# boss (root, paired) > lead (the tagged gate notifier, paired) > quiet (NO channel,
# the seat that asks) and paired (a seat with its own channel).
NOW=$(date +%s)
channel() { # <name> <allowFrom json>
  local d="$TMP/home/agent-$1/.claude/channels/telegram"
  mkdir -p "$d"; printf '{"dmPolicy":"allowlist","allowFrom":%s}\n' "$2" > "$d/access.json"
  printf 'TELEGRAM_BOT_TOKEN=tok-%s\n' "$1" > "$CONNECTORS_DIR/telegram-$1.env"
}
unchannel() { rm -rf "$TMP/home/agent-$1/.claude/channels" "$CONNECTORS_DIR/telegram-$1.env"; }
channel boss '["701"]'; channel lead '["501"]'; channel paired '["601"]'
printf '{"agents":{"boss":{"type":"claude"},"lead":{"type":"claude"},"quiet":{"type":"claude"},"paired":{"type":"claude"}}}\n' > "$REGISTRY"
db "INSERT INTO agents_org(name, reports_to, role) VALUES
      ('boss', NULL, 'Owner'), ('lead', 'boss', 'Team lead and gate notifier'),
      ('quiet', 'lead', 'Engineer'), ('paired', 'lead', 'Engineer');" >/dev/null

# One transcript in the record shape measured on a live seat: the turn's thinking
# and text records both carry the message's final stop_reason, then the system
# records Claude Code writes after a turn.
tx() { # <seat> <text> [stop_reason] [entrypoint] [file] [age s]
  local d="$TMP/home/agent-$1/.claude/projects/-home-claude-projects" f
  mkdir -p "$d"; f="$d/${5:-session}.jsonl"
  jq -cn --arg t "$2" --arg s "${3:-end_turn}" --arg e "${4:-cli}" '
    {type: "user", entrypoint: $e, message: {role: "user", content: "go on"}},
    {type: "assistant", entrypoint: $e, message: {role: "assistant", stop_reason: $s, content: [{type: "thinking", thinking: "…"}]}},
    {type: "assistant", entrypoint: $e, message: {role: "assistant", stop_reason: $s, content: [{type: "text", text: $t}]}},
    {type: "system", subtype: "stop_hook_summary"}, {type: "system", subtype: "turn_duration"}, {type: "cost-state"}' > "$f"
  touch -d "@$((NOW - ${6:-60}))" "$f"
}

_tg_access_state_dir() { printf '%s/home/%s/.%s/channels/telegram' "$TMP" "$1" "$2"; }
UNIT_ACTIVE=1
DOWN="lead boss"      # units not running; the pre-5113 arms page a person, so nobody above quiet runs
systemctl() { # is-active --quiet 5dive-agent@<name>.service
  [[ "$1" == is-active ]] && (( UNIT_ACTIVE )) || return 1
  local u="${!#}"; u="${u#5dive-agent@}"; u="${u%.service}"
  [[ " $DOWN " != *" $u "* ]]
}
A2A_RC=0
cmd_send() { # <to> --from=… --message=… -> a2a.log: to|from|message
  local to="$1" from="" msg=""; shift
  for a in "$@"; do case "$a" in --from=*) from="${a#--from=}" ;; --message=*) msg="${a#--message=}" ;; esac; done
  printf '%s|%s|%s\n' "$to" "$from" "${msg//$'\n'/\\n}" >> "$TMP/a2a.log"; printf '%s' "$msg" > "$TMP/a2a.last"
  return "$A2A_RC"
}
_gate_channel_api() { # <token> <method> [curl args...] -> api.log: token|method|chat|text
  local tok="$1" m="$2" chat="" text=""; shift 2
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -d) [[ "$2" == chat_id=* ]] && chat="${2#chat_id=}"; shift ;;
      --data-urlencode) [[ "$2" == text=* ]] && text="${2#text=}"; shift ;;
    esac
    shift
  done
  printf '%s|%s|%s|%s\n' "$tok" "$m" "$chat" "${text//$'\n'/\\n}" >> "$TMP/api.log"
  if (( API_OK )); then printf '{"ok":true,"result":{"message_id":1}}\n'
  else printf '{"ok":false,"error_code":502,"description":"Bad Gateway"}\n'; fi
}
API_OK=1
CLOCK=$NOW
_hb_stuck_q_now() { printf '%s' "$CLOCK"; }
RX_RESP='{"choice":"asks_human","confidence":0.95}'; RX_RC=0
_reflex_endpoint_decide() { # <model> <timeout> — stdin request, stdout response
  cat > "$TMP/rx.req"; printf '%s\n' "$1" >> "$TMP/rx.calls"
  printf '%s\n' "$RX_RESP"; return "$RX_RC"
}
_hb_log() { printf '%s\n' "$*" >> "$TMP/hb.log"; }

opt_in()  { printf '{"reflex_model":"typesafe/jev-1.13"}\n' > "$STATE_DIR/box.json"; printf 'sk-or-test\n' > "$FIVEDIVE_REFLEX_OPENROUTER_KEY_FILE"; }
opt_out() { printf '{}\n' > "$STATE_DIR/box.json"; printf 'sk-or-test\n' > "$FIVEDIVE_REFLEX_OPENROUTER_KEY_FILE"; }
fresh()   { rm -rf "$STATE_DIR/stuck-question"; }         # forget every judged text
tick()    { : > "$TMP/api.log"; : > "$TMP/a2a.log"; : > "$TMP/rx.calls"; : > "$TMP/hb.log"; rm -f "$TMP/rx.req"; _hb_stuck_question_sweep; }
sends()   { grep -c . "$TMP/api.log"; }
a2as()    { grep -c . "$TMP/a2a.log"; }
calls()   { grep -c . "$TMP/rx.calls"; }
receipts() { db "SELECT COALESCE(detail,'') FROM lifecycle_events WHERE kind='decision.stuck' ORDER BY id;"; }
last_receipt() { receipts | tail -1; }

# --- P) preconditions -------------------------------------------------------------
tx quiet "$MARCUS_Q"
[[ "$(_hb_seat_ended_turn_text quiet)" == "$MARCUS_Q" ]] \
  && ok_t "P1: the reader returns the ended turn's text, newlines kept" \
  || bad_t "P1: ended-turn text" "got: $(_hb_seat_ended_turn_text quiet | head -c 200)"
_hb_stuck_base_asks "$MARCUS_Q" && ! _hb_stuck_base_asks "$REPORT" \
  && ok_t "P2: the base tier reads an ask in MARCUS_Q and none in a plain report" \
  || bad_t "P2: base tier on MARCUS_Q / REPORT"
_hb_stuck_base_asks "$ASK_BURIED" && _hb_stuck_base_asks "$BARE_RHETORICAL" && ! _hb_stuck_base_asks "$RHETORICAL" \
  && ! _hb_stuck_base_asks "Should I restart it? I did.

Restarted; nothing needed from you." \
  && ok_t "P3: a phrase-only ask and a bare rhetorical '?' read as asks; a '?' only inside quotes, or in an EARLIER paragraph, does not" \
  || bad_t "P3: base tier phrase / final-paragraph scope"

# --- G) [g] no reflex configured: the base forwards -------------------------------
opt_out; fresh; tx quiet "$MARCUS_Q"; tick
[[ "$(sends)" == 1 ]] && [[ "$(cut -d'|' -f1-3 "$TMP/api.log")" == "tok-lead|sendMessage|501" ]] \
  && ok_t "G1: one sendMessage, through the gate notifier's bot, to its human" \
  || bad_t "G1: one forward via lead" "api: $(cat "$TMP/api.log")"
G_TEXT=$(cut -d'|' -f4- "$TMP/api.log")
[[ "$G_TEXT" == "quiet is waiting for an answer: Should I restart claude-swan on its own as a test? If Telegram still doesn't start there, the problem is the plugin, and restarting the other 15 won't help."* ]] \
  && ! has "$G_TEXT" "restarted anything" \
  && [[ "$G_TEXT" == *"\\n\\nReply with sudo 5dive agent send quiet '…'" ]] \
  && ok_t "G2: the forward names the seat, carries its asking paragraph (only) and the one command that answers it" \
  || bad_t "G2: forward text" "got: $G_TEXT"
[[ "$(calls)" == 0 ]] && [[ -z "$(receipts)" ]] \
  && ok_t "G3: no reflex call and no receipt without an opt-in" \
  || bad_t "G3: base tier alone" "calls=$(calls) receipts=$(receipts)"
has "$(cat "$TMP/hb.log")" "[stuck-question] quiet is waiting for an answer; forwarded through lead's bot, 1 chat(s) confirmed" \
  && ok_t "G4: the tick log names the seat, the bot and the confirmed count" \
  || bad_t "G4: log line" "$(cat "$TMP/hb.log")"

# --- B) [b] one text, one forward -------------------------------------------------
tick
[[ "$(sends)" == 0 ]] \
  && ok_t "B1: the next tick, transcript untouched, forwards nothing" \
  || bad_t "B1: no repeat" "$(cat "$TMP/api.log")"
touch -d "@$((NOW - 5))" "$TMP/home/agent-quiet/.claude/projects/-home-claude-projects/session.jsonl"; tick
[[ "$(sends)" == 0 ]] \
  && ok_t "B2: the transcript touched but the same text: still no second forward" \
  || bad_t "B2: hash dedup" "$(cat "$TMP/api.log")"
tx quiet "Update now anyway?"; tick
[[ "$(sends)" == 1 ]] \
  && ok_t "B3: a NEW question from the same seat is forwarded" \
  || bad_t "B3: a new text forwards" "sends=$(sends)"

# --- E) [e] a key alone is not an opt-in -------------------------------------------
opt_out; fresh; tx quiet "$MARCUS_Q"; tick
[[ "$(calls)" == 0 && "$(sends)" == 1 ]] \
  && ok_t "E1: key file present, no reflex model: no reflex call, the base still forwards" \
  || bad_t "E1: not opted in" "calls=$(calls) sends=$(sends)"

# --- A) [a] opted in, asks_human 0.95 ------------------------------------------------
opt_in; fresh; RX_RESP='{"choice":"asks_human","confidence":0.95}'; RX_RC=0; tx quiet "$MARCUS_Q"; tick
[[ "$(calls)" == 1 && "$(sends)" == 1 ]] \
  && ok_t "A1: asks_human 0.95: one reflex call, one forward" \
  || bad_t "A1: reflex agrees" "calls=$(calls) sends=$(sends)"
[[ "$(head -1 "$TMP/rx.calls")" == "typesafe/jev-1.13" ]] \
  && [[ "$(jq -c '.state | keys' "$TMP/rx.req")" == '["output"]' ]] \
  && [[ "$(jq -r '.state.output' "$TMP/rx.req")" == "$MARCUS_Q" ]] \
  && [[ "$(jq -c '.options' "$TMP/rx.req")" == '["asks_human","progress","report","idle"]' ]] \
  && ok_t "A2: the box's model is asked, and the request holds the last text and nothing else of the seat's" \
  || bad_t "A2: request shape" "model=$(head -1 "$TMP/rx.calls") req=$(head -c 300 "$TMP/rx.req")"
[[ "$(last_receipt | jq -r '[.result, .confidence, .effect.forwarded, .fallback] | map(tostring) | join(" ")')" == "asks_human 0.95 true false" ]] \
  && ok_t "A3: the receipt holds the decision and its confidence" \
  || bad_t "A3: receipt" "$(last_receipt)"
LONG="$(printf 'x%.0s' {1..3000}) Can you look?"
fresh; tx quiet "$LONG"; tick
OUT_LEN=$(jq -r '.state.output | length' "$TMP/rx.req")
(( OUT_LEN <= _HB_STUCK_Q_TEXT_MAX + 1 )) && [[ "$(jq -r '.state.output' "$TMP/rx.req")" == *"Can you look?" ]] \
  && ok_t "A4: a long turn leaves the box capped at its last ${_HB_STUCK_Q_TEXT_MAX} chars plus an ellipsis (sent ${OUT_LEN})" \
  || bad_t "A4: text cap" "sent ${OUT_LEN} chars"

# --- C) [c] asks_human below the bar ----------------------------------------------------
fresh; RX_RESP='{"choice":"asks_human","confidence":0.6}'; tx quiet "$MARCUS_Q"; tick
[[ "$(calls)" == 1 && "$(sends)" == 0 ]] \
  && [[ "$(last_receipt | jq -r '[.result, .confidence, .effect.forwarded] | map(tostring) | join(" ")')" == "asks_human 0.6 false" ]] \
  && ok_t "C1: asks_human 0.6: receipt written, nothing forwarded" \
  || bad_t "C1: below 0.9" "calls=$(calls) sends=$(sends) receipt=$(last_receipt)"

# --- H) [h] the rhetorical '?' ------------------------------------------------------------
opt_out; fresh; tx quiet "$BARE_RHETORICAL"; tick
[[ "$(sends)" == 1 ]] \
  && ok_t "H1: base tier alone forwards the rhetorical-question report (its accepted false positive)" \
  || bad_t "H1: base forwards the rhetorical text" "sends=$(sends)"
opt_in; fresh; RX_RESP='{"choice":"report","confidence":0.93}'; tx quiet "$BARE_RHETORICAL"; tick
[[ "$(calls)" == 1 && "$(sends)" == 0 ]] && [[ "$(last_receipt | jq -r .result)" == report ]] \
  && ok_t "H2: the reflex tier reads it as a report and suppresses the forward" \
  || bad_t "H2: reflex suppresses" "calls=$(calls) sends=$(sends)"

# --- I) [i] reflex cannot answer: the base verdict stands ---------------------------------
fresh; RX_RESP=''; RX_RC=124; tx quiet "$MARCUS_Q"; tick
[[ "$(calls)" == 1 && "$(sends)" == 1 ]] \
  && [[ "$(last_receipt | jq -r '[.result, .fallback, .effect.error] | map(tostring) | join(" ")')" == "none true timeout" ]] \
  && ok_t "I1: reflex timing out: forwarded anyway, receipt says fallback/timeout" \
  || bad_t "I1: fail open on timeout" "calls=$(calls) sends=$(sends) receipt=$(last_receipt)"
fresh; RX_RESP='{"choice":null,"error":"http 502"}'; RX_RC=0; tx quiet "$MARCUS_Q"; tick
[[ "$(sends)" == 1 ]] && [[ "$(last_receipt | jq -r .effect.error)" == "http 502" ]] \
  && ok_t "I2: reflex answering an error: forwarded anyway" \
  || bad_t "I2: fail open on error" "sends=$(sends) receipt=$(last_receipt)"
fresh; RX_RESP='{"choice":"maybe","confidence":0.99}'; tx quiet "$MARCUS_Q"; tick
[[ "$(sends)" == 1 ]] && [[ "$(last_receipt | jq -r .effect.error)" == "invalid_choice" ]] \
  && ok_t "I3: reflex naming no legal option: forwarded anyway" \
  || bad_t "I3: fail open on an invalid pick" "sends=$(sends) receipt=$(last_receipt)"
RX_RESP='{"choice":"asks_human","confidence":0.95}'

# --- D) [d] a seat with its own channel ------------------------------------------------------
opt_in; fresh; tx paired "$MARCUS_Q"; rm -rf "$TMP/home/agent-quiet/.claude/projects"; tick
[[ "$(calls)" == 0 && "$(sends)" == 0 ]] \
  && ok_t "D1: a seat whose human already sees it: no reflex call, no forward" \
  || bad_t "D1: paired seat untouched" "calls=$(calls) sends=$(sends)"
rm -rf "$TMP/home/agent-paired/.claude/projects"

# --- F) [f] no receipt carries text ----------------------------------------------------------
ALL=$(receipts)
N_REC=$(grep -c . <<<"$ALL")
if (( N_REC >= 6 )) && ! grep -qE "claude-swan|restarted anything|merge it now|Update now|xxxxxxxx|Can you look" <<<"$ALL"; then
  ok_t "F1: ${N_REC} stuck receipts, none holds a word of any seat's text"
else
  bad_t "F1: receipts carry no text" "n=${N_REC}: $(head -c 400 <<<"$ALL")"
fi

# --- N) scope ------------------------------------------------------------------------------------
opt_out; fresh; tx quiet "$MARCUS_Q" tool_use; tick
[[ "$(sends)" == 0 ]] \
  && ok_t "N1: a text record whose message went on to a tool call (stop_reason tool_use) is not an ended turn" \
  || bad_t "N1: mid-turn text ignored" "$(cat "$TMP/api.log")"
fresh; tx quiet "$MARCUS_Q"; UNIT_ACTIVE=0; tick; UNIT_ACTIVE=1
[[ "$(sends)" == 0 ]] \
  && ok_t "N2: a seat whose unit is not active is left alone" \
  || bad_t "N2: inactive unit" "$(cat "$TMP/api.log")"
fresh; tx quiet "$MARCUS_Q" end_turn cli session 120
tx quiet '{"atoms":[{"type":"reference","name":"x","description":"why?"}]}' end_turn sdk-cli distiller 10
tick
[[ "$(sends)" == 1 ]] && has "$(cat "$TMP/api.log")" "claude-swan on its own" && ! has "$(cat "$TMP/api.log")" "atoms" \
  && ok_t "N3: a newer headless (sdk-cli) transcript is walked past; the interactive question is forwarded" \
  || bad_t "N3: headless transcript skipped" "$(cat "$TMP/api.log")"
rm -f "$TMP/home/agent-quiet/.claude/projects/-home-claude-projects/distiller.jsonl"
fresh; tx quiet "$MARCUS_Q" end_turn cli session $(( (_HB_STUCK_Q_MAX_AGE_MIN + 5) * 60 )); tick
[[ "$(sends)" == 0 ]] \
  && ok_t "N4: a turn older than ${_HB_STUCK_Q_MAX_AGE_MIN} min is not forwarded (no flood on the first tick after install)" \
  || bad_t "N4: age bound" "$(cat "$TMP/api.log")"
fresh; tx quiet "$REPORT"; tick
[[ "$(sends)" == 0 ]] \
  && ok_t "N5: a turn that asks nothing is not forwarded" \
  || bad_t "N5: plain report" "$(cat "$TMP/api.log")"

# --- R) routing ------------------------------------------------------------------------------------
fresh; tx quiet "$MARCUS_Q"; unchannel lead; tick
[[ "$(cut -d'|' -f1-3 "$TMP/api.log")" == "tok-boss|sendMessage|701" ]] \
  && ok_t "R1: the gate notifier unpaired: the nearest paired seat up the chain gets it" \
  || bad_t "R1: chain fallback" "$(cat "$TMP/api.log")"
fresh; tx quiet "$MARCUS_Q"; unchannel boss; tick
[[ "$(sends)" == 0 ]] && has "$(cat "$TMP/hb.log")" "no paired channel resolves" \
  && ok_t "R2: nobody paired above the seat: logged, nothing sent" \
  || bad_t "R2: undeliverable is logged" "api=$(cat "$TMP/api.log") hb=$(cat "$TMP/hb.log")"
channel boss '["701"]'; channel lead '["501"]'

# --- S) a failed send is retried, not marked judged ------------------------------------------------
# sends() counts ATTEMPTS (every sendMessage the stub saw, ok or not); the log line
# says how many landed.
opt_out; fresh; tx quiet "$MARCUS_Q"; API_OK=0; tick
[[ "$(sends)" == 1 ]] && has "$(cat "$TMP/hb.log")" "0 chat(s) confirmed, try 1" \
  && ok_t "S1: the Bot API refuses the send: one attempt, logged as 0 confirmed, try 1" \
  || bad_t "S1: failed send" "api=$(cat "$TMP/api.log") hb=$(cat "$TMP/hb.log")"
API_OK=1; tick
[[ "$(sends)" == 1 ]] && has "$(cat "$TMP/hb.log")" "1 chat(s) confirmed" \
  && ok_t "S2: the API back, transcript untouched: the next tick sends it again and it lands" \
  || bad_t "S2: retry after a failed send" "sends=$(sends) hb=$(cat "$TMP/hb.log")"
tick
[[ "$(sends)" == 0 ]] \
  && ok_t "S3: once it landed, the following tick sends nothing (still once)" \
  || bad_t "S3: no repeat after delivery" "$(cat "$TMP/api.log")"
fresh; tx quiet "$MARCUS_Q"; API_OK=0; tick; API_OK=1
touch -d "@$((NOW - 5))" "$TMP/home/agent-quiet/.claude/projects/-home-claude-projects/session.jsonl"; tick
[[ "$(sends)" == 1 ]] && has "$(cat "$TMP/hb.log")" "1 chat(s) confirmed" \
  && ok_t "S4: a failed send, then the transcript touched with the same text: sent again and it lands" \
  || bad_t "S4: retry after a touch" "sends=$(sends)"
opt_in; fresh; RX_RESP='{"choice":"asks_human","confidence":0.95}'; RX_RC=0
tx quiet "$MARCUS_Q"; API_OK=0; tick; R0=$(receipts | grep -c .); API_OK=1; tick
[[ "$(calls)" == 0 && "$(sends)" == 1 ]] && [[ "$(receipts | grep -c .)" == "$R0" ]] \
  && ok_t "S5: opted in, the retry does not ask reflex again or write another receipt (it already said forward)" \
  || bad_t "S5: retry skips reflex" "calls=$(calls) sends=$(sends) receipts $R0 -> $(receipts | grep -c .)"
opt_out

# --- U) unpaired, then paired -------------------------------------------------------------------------
fresh; tx quiet "$MARCUS_Q"; unchannel lead; unchannel boss; tick
[[ "$(sends)" == 0 ]] && has "$(cat "$TMP/hb.log")" "no paired channel resolves" \
  && ok_t "U1: nobody paired above the seat: logged, nothing sent" \
  || bad_t "U1: unroutable" "api=$(cat "$TMP/api.log") hb=$(cat "$TMP/hb.log")"
channel lead '["501"]'; tick
[[ "$(cut -d'|' -f1-3 "$TMP/api.log")" == "tok-lead|sendMessage|501" ]] \
  && ok_t "U2: the gate notifier paired afterwards: the next tick delivers the waiting question through it" \
  || bad_t "U2: re-pair delivers" "$(cat "$TMP/api.log")"
tick
[[ "$(sends)" == 0 ]] \
  && ok_t "U3: and only once" \
  || bad_t "U3: no repeat after the re-pair" "$(cat "$TMP/api.log")"
channel boss '["701"]'

# --- K) backoff ------------------------------------------------------------------------------------------
[[ "$(_hb_stuck_q_backoff 1) $(_hb_stuck_q_backoff 2) $(_hb_stuck_q_backoff 3) $(_hb_stuck_q_backoff 5) $(_hb_stuck_q_backoff 40)" == "0 600 1200 3600 3600" ]] \
  && ok_t "K1: backoff: next tick, then 10m, 20m, capped at 60m" \
  || bad_t "K1: backoff schedule" "$(_hb_stuck_q_backoff 1) $(_hb_stuck_q_backoff 2) $(_hb_stuck_q_backoff 3) $(_hb_stuck_q_backoff 5) $(_hb_stuck_q_backoff 40)"
fresh; tx quiet "$MARCUS_Q"; unchannel lead; unchannel boss
tick; tick; N2=$(grep -c 'no paired channel resolves' "$TMP/hb.log")
tick; N3=$(grep -c 'no paired channel resolves' "$TMP/hb.log")
touch -d "@$((NOW - 5))" "$TMP/home/agent-quiet/.claude/projects/-home-claude-projects/session.jsonl"
tick; N4=$(grep -c 'no paired channel resolves' "$TMP/hb.log")
[[ "$N2" == 1 && "$N3" == 0 && "$N4" == 0 ]] \
  && ok_t "K2: unroutable: try 2 logs, then a tick inside its 10m backoff logs nothing, touched transcript or not" \
  || bad_t "K2: backoff holds" "try2=$N2 inside=$N3 touched=$N4"
CLOCK=$((NOW + 600)); tick; N5=$(grep -c 'try 3, retrying in 20m' "$TMP/hb.log")
CLOCK=$((NOW + 900)); tick; N6=$(grep -c . "$TMP/hb.log")
[[ "$N5" == 1 && "$N6" == 0 ]] \
  && ok_t "K3: 10m later it tries again (try 3, next in 20m) and is quiet again inside that window" \
  || bad_t "K3: backoff doubles" "try3=$N5 after=$N6"
channel lead '["501"]'; channel boss '["701"]'
CLOCK=$((NOW + 1800)); tick
[[ "$(sends)" == 1 ]] \
  && ok_t "K4: once its backoff is up and a channel exists, the question is delivered" \
  || bad_t "K4: delivered after backoff" "$(cat "$TMP/api.log")"
CLOCK=$NOW
fresh; tx quiet "$MARCUS_Q"; API_OK=0; tick; API_OK=1
tx quiet "$REPORT"; tick
[[ "$(sends)" == 0 && ! -e "$STATE_DIR/stuck-question/quiet.retry" ]] \
  && ok_t "K5: a failed send, then the seat reports without asking: the pending retry is dropped, nothing sent" \
  || bad_t "K5: new text replaces the pending one" "sends=$(sends) retry=$(cat "$STATE_DIR/stuck-question/quiet.retry" 2>/dev/null)"
tick
[[ "$(sends)" == 0 ]] \
  && ok_t "K6: and the superseded question is never sent afterwards" \
  || bad_t "K6: superseded question stays dropped" "$(cat "$TMP/api.log")"

# --- W) the tick runs the sweep ---------------------------------------------------------------------
grep -q '^  _hb_stuck_question_sweep || _hb_log "\[stuck-question\] pass errored (non-fatal)"$' "$SRC/cmd_heartbeat.sh" \
  && ok_t "W1: cmd_heartbeat's tick calls the sweep under the non-fatal contract" \
  || bad_t "W1: sweep wired into the tick" "no call site in $SRC/cmd_heartbeat.sh"

# --- L) LIVE BOX: the transcript shape the reader keys on ----------------------------------------------
# The reader keys on a box fact — what Claude Code writes into a seat's
# ~/.claude/projects — so this reads the running user's OWN transcripts, read-only,
# instead of a fixture. A runner with none (CI) skips; it is not a pass.
LIVE_DIR="${LIVE_HOME}/.claude/projects"
LIVE_TX=()
if [[ -n "$LIVE_HOME" && -d "$LIVE_DIR" ]]; then
  mapfile -t LIVE_TX < <(find "$LIVE_DIR" -mindepth 2 -maxdepth 2 -type f -name '*.jsonl' -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -40 | cut -d' ' -f2-)
fi
if (( ${#LIVE_TX[@]} == 0 )); then
  skip_t "L1/L2: no transcript under ${LIVE_DIR:-~/.claude/projects} on this runner — nothing live to read"
else
  LIVE_ENDED="" LIVE_WANT="" LIVE_HEADLESS="" LIVE_INTERACTIVE=0
  for f in "${LIVE_TX[@]}"; do
    # DIVE-5113: EVERY headless file is walked past, not only the first. The root
    # push rail runs this as root, whose only transcripts are two `claude -p` runs;
    # the second was graded as an interactive turn and went red.
    if tail -n 50 "$f" | jq -e 'select(.type == "assistant" and .entrypoint == "sdk-cli")' >/dev/null 2>&1; then
      [[ -z "$LIVE_HEADLESS" ]] && LIVE_HEADLESS="$f"
      continue
    fi
    LIVE_INTERACTIVE=$((LIVE_INTERACTIVE + 1))
    [[ -z "$LIVE_ENDED" ]] || continue
    # Independent of the reader: the last user/assistant record, by grep and jq -s.
    LAST=$(tail -n 800 "$f" | grep -E '"type":"(user|assistant)"' | tail -1)
    [[ "$(jq -r '[.type, .message.stop_reason // "", .entrypoint // ""] | join(" ")' <<<"$LAST" 2>/dev/null)" == "assistant end_turn cli" ]] || continue
    LIVE_WANT=$(jq -r '[.message.content[]? | select(.type == "text") | .text] | join("\n\n")' <<<"$LAST")
    [[ -n "$LIVE_WANT" ]] && LIVE_ENDED="$f"
  done
  if (( LIVE_INTERACTIVE == 0 )); then
    skip_t "L1/L2: the ${#LIVE_TX[@]} transcript(s) under ${LIVE_DIR} are all headless — no interactive turn to read"
  elif [[ -z "$LIVE_ENDED" ]]; then
    bad_t "L1: live transcripts exist but none ends a turn in the shape the reader keys on (assistant, stop_reason end_turn, entrypoint cli)" "read ${#LIVE_TX[@]} file(s) under $LIVE_DIR — the CLI's record shape moved"
  else
    LD="$TMP/home/agent-live/.claude/projects/live"; mkdir -p "$LD"
    tail -n 800 "$LIVE_ENDED" > "$LD/interactive.jsonl"; touch -d "@$((NOW - 120))" "$LD/interactive.jsonl"
    if [[ -n "$LIVE_HEADLESS" ]]; then tail -n 800 "$LIVE_HEADLESS" > "$LD/headless.jsonl"; touch -d "@$((NOW - 10))" "$LD/headless.jsonl"; fi
    GOT=$(_hb_seat_ended_turn_text live)
    # The single-record read above can only see the LAST text record; a turn whose
    # final message holds several text blocks is compared on its tail.
    [[ -n "$GOT" && "$GOT" == *"$LIVE_WANT" ]] \
      && ok_t "L1: on this box's own transcripts the reader returns the newest ended turn ($(basename "$LIVE_ENDED")$([[ -n "$LIVE_HEADLESS" ]] && printf ', walking past the newer headless %s' "$(basename "$LIVE_HEADLESS")"))" \
      || bad_t "L1: live ended turn" "file=$LIVE_ENDED got=$(head -c 160 <<<"$GOT") want=$(head -c 160 <<<"$LIVE_WANT")"
    if [[ -n "$LIVE_HEADLESS" ]]; then
      [[ "$(tail -n 800 "$LIVE_HEADLESS" | jq -r 'select(.type == "assistant") | .entrypoint' 2>/dev/null | sort -u)" == "sdk-cli" ]] \
        && ok_t "L2: this box's headless transcript marks every assistant record entrypoint=sdk-cli, the field the reader walks past" \
        || bad_t "L2: headless marker" "$LIVE_HEADLESS"
    else
      skip_t "L2: no headless transcript among this user's newest 40 — nothing live to walk past"
    fi
  fi
fi
# CONTROL, whatever box this runs on: a seat with no home at all (a clean runner).
! _hb_seat_ended_turn_text no-such-seat >/dev/null \
  && ok_t "L3: CONTROL: a seat with no home reads as no ended turn, and nothing errors" \
  || bad_t "L3: absent home" "the reader returned text for a seat with no home"

# --- DIVE-5113 texts ----------------------------------------------------------------------------------
# OPS_Q has the incident's SHAPE (the turn itself is ops's, not quoted here): a
# long markdown report whose last paragraph is a decision for the seat's lead.
# LONG_PARA's final paragraph runs past 60 words with the ask in its middle.
OPS_BODY=""
for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
  OPS_BODY+="**Finding ${i} (unit-watch):** a watcher disarmed itself on 09-05, see \`src/cmd_heartbeat.sh\` and the log under \`/var/log/5dive-heartbeat.log\`; the pinger reported green while nothing was checked."$'\n\n'
done
OPS_Q="${OPS_BODY}**Decision for you:** should I file this as a high row and open the PR?"
LONG_PARA="Short intro.

I read the log for the last three days and the pattern holds on every seat that restarted after the plugin update, including the two that were paired at the time and the one that was asleep. The fix is a one-line change in the start script that every seat runs at boot. Should I ship it to all sixteen seats tonight, or only to claude-swan first? Either way I will watch the next tick and report what it shows, and I will not touch the paired seats until you say so."
ASK_OF() { local t; t=$(cut -d'|' -f4- "$TMP/api.log" | head -1); t="${t#quiet is waiting for an answer: }"; printf '%s' "${t%%\\n\\nReply with*}"; }

# --- T) [a] a running agent above the seat is asked, not a person ------------------------------------------
opt_out; fresh; DOWN="boss"; tx quiet "$MARCUS_Q"; tick
[[ "$(a2as)" == 1 && "$(sends)" == 0 ]] && [[ "$(cut -d'|' -f1-2 "$TMP/a2a.log")" == "lead|stuck-question" ]] \
  && ok_t "T1: its org parent is a running agent: one agent send to it, 0 Bot API sends" \
  || bad_t "T1: agent route" "a2a=$(cat "$TMP/a2a.log") api=$(cat "$TMP/api.log")"
T_MSG=$(cat "$TMP/a2a.last")
[[ "$T_MSG" == "quiet ended its turn waiting for an answer"* ]] && has "$T_MSG" "$MARCUS_Q" \
  && has "$T_MSG" "5dive agent send quiet '…'" \
  && ok_t "T2: the lead gets the seat's name, its whole turn (under the cap) and the command that answers it" \
  || bad_t "T2: agent message" "$(head -c 300 <<<"$T_MSG")"
has "$(cat "$TMP/hb.log")" "[stuck-question] quiet is waiting for an answer; sent to lead, the nearest running agent above it (agent send)" \
  && ok_t "T3: the tick log names the lead it reached" \
  || bad_t "T3: log line" "$(cat "$TMP/hb.log")"
tick
[[ "$(a2as)" == 0 && "$(sends)" == 0 ]] \
  && ok_t "T4: the next tick sends nothing (one text, one delivery)" \
  || bad_t "T4: no repeat" "a2a=$(cat "$TMP/a2a.log")"
fresh; unchannel lead; tx quiet "$MARCUS_Q"; tick; channel lead '["501"]'
[[ "$(a2as)" == 1 && "$(sends)" == 0 && "$(cut -d'|' -f1 "$TMP/a2a.log")" == lead ]] \
  && ok_t "T5: a lead with NO channel of its own still gets it (an agent answers, not a phone)" \
  || bad_t "T5: channel-less lead" "a2a=$(cat "$TMP/a2a.log") api=$(cat "$TMP/api.log")"
fresh; DOWN="lead"; tx quiet "$MARCUS_Q"; tick
[[ "$(a2as)" == 1 && "$(sends)" == 0 && "$(cut -d'|' -f1 "$TMP/a2a.log")" == boss ]] \
  && ok_t "T6: its parent not running: the next running agent up the chain gets it" \
  || bad_t "T6: chain walk" "a2a=$(cat "$TMP/a2a.log") api=$(cat "$TMP/api.log")"
fresh; DOWN="boss"; A2A_RC=1; tx quiet "$MARCUS_Q"; tick; A2A_RC=0
T7_LOG=$(cat "$TMP/hb.log"); tick; T7_N=$(a2as); tick
[[ "$T7_LOG" == *"agent send to lead FAILED, try 1"* && "$T7_N" == 1 && "$(a2as)" == 0 && "$(sends)" == 0 ]] \
  && ok_t "T7: a failed agent send is retried on the next tick, lands, and is not sent a third time" \
  || bad_t "T7: agent-route retry" "log=$T7_LOG second=$T7_N third=$(a2as)"
opt_in; fresh; RX_RESP='{"choice":"report","confidence":0.93}'; tx quiet "$BARE_RHETORICAL"; tick
[[ "$(calls)" == 1 && "$(a2as)" == 0 && "$(sends)" == 0 ]] \
  && ok_t "T8: reflex holding a report still suppresses the agent route" \
  || bad_t "T8: reflex before the route" "calls=$(calls) a2a=$(a2as)"
opt_out; RX_RESP='{"choice":"asks_human","confidence":0.95}'; DOWN="lead boss"

# --- Q) [b] a person gets the ask only ------------------------------------------------------------------
fresh; tx quiet "$OPS_Q"; tick
[[ "$(sends)" == 1 && "$(ASK_OF)" == "Decision for you: should I file this as a high row and open the PR?" ]] \
  && ok_t "Q1: nobody running above it: the phone gets the final paragraph, markdown stripped, nothing else" \
  || bad_t "Q1: plain ask" "got: $(ASK_OF | head -c 300)"
fresh; tx quiet "$LONG_PARA"; tick
Q2=$(ASK_OF)
[[ "$Q2" == "Should I ship it to all sixteen seats tonight, or only to claude-swan first?"* ]] \
  && (( $(wc -w <<<"$Q2") <= 60 )) && [[ "$Q2" != *…* ]] \
  && ok_t "Q2: a final paragraph over 60 words starts at its asking sentence and keeps whole sentences ($(wc -w <<<"$Q2") words)" \
  || bad_t "Q2: long paragraph" "got ($(wc -w <<<"$Q2") words): $Q2"
Q3=$(_hb_stuck_q_plain_ask $'## Heads up\n- see [the PR](https://example.com/pr/1) and `a.sh`\n- **Can you** merge it?')
[[ "$Q3" == "Heads up see the PR and a.sh Can you merge it?" ]] \
  && ok_t "Q3: links, code spans, bold, bullets and newlines are stripped to one plain line" \
  || bad_t "Q3: markdown strip" "$Q3"

# --- X) [c] a 1500+ char turn never opens mid-word ---------------------------------------------------------
(( ${#OPS_Q} > _HB_STUCK_Q_TEXT_MAX + 200 )) || bad_t "X0: fixture" "OPS_Q is only ${#OPS_Q} chars"
fresh; DOWN="boss"; tx quiet "$OPS_Q"; tick; DOWN="lead boss"
X_MSG=$(cat "$TMP/a2a.last"); X_MSG="${X_MSG#*Its last words:$'\n\n'}"; X_MSG="${X_MSG%$'\n\n'Answer with*}"
[[ "$X_MSG" != …* && "$X_MSG" == "**Finding "* && "$OPS_Q" == *$'\n\n'"$X_MSG" ]] && (( ${#X_MSG} <= _HB_STUCK_Q_TEXT_MAX )) \
  && ok_t "X1: the lead's copy of a ${#OPS_Q}-char turn starts at a paragraph start (${#X_MSG} chars), no '…'" \
  || bad_t "X1: agent tail" "starts: $(head -c 80 <<<"$X_MSG")"
fresh; tx quiet "$OPS_Q"; tick
[[ "$(ASK_OF)" != …* ]] && ! has "$(ASK_OF)" "t-watch" \
  && ok_t "X2: the phone's copy of the same turn has no '…' prefix and no mid-word fragment" \
  || bad_t "X2: human text" "$(ASK_OF | head -c 120)"
ONE_PARA="$(for i in $(seq 1 60); do printf 'Sentence number %s is about the watcher. ' "$i"; done)Can you look?"
X3=$(_hb_stuck_q_tail "$ONE_PARA" "$_HB_STUCK_Q_TEXT_MAX")
[[ "$X3" == "Sentence number "* && "$ONE_PARA" == *". $X3" && "$X3" == *"Can you look?" ]] \
  && ok_t "X3: one paragraph over the cap is cut at a sentence start (${#X3} chars)" \
  || bad_t "X3: sentence cut" "starts: $(head -c 80 <<<"$X3")"

# --- Y) DIVE-6015: a fenced agent-ask reply is the waiting caller's, not a stuck question ---------------
# amir's first-job reply, the shape that reached ceo on exact-swallow 2026-10-10.
FENCE_BODY="Your hero says what 5dive does, not why it matters. The pricing table is fine.

Want me to rewrite the hero copy first?"
FENCED_Q="<5dive-r:e78392d6>
${FENCE_BODY}
</5dive-r:e78392d6>"
_hb_stuck_base_asks "$FENCED_Q" \
  && ok_t "Y0: (precondition) the base tier alone reads the fenced reply as an ask" \
  || bad_t "Y0: the fixture must end on a question" "$FENCED_Q"
opt_out; fresh; DOWN="boss"; tx quiet "$FENCED_Q"; tick; DOWN="lead boss"
Y_A2A=$(a2as) Y_API=$(sends)
fresh; tx quiet "$FENCED_Q"; tick
Y_API2=$(sends)
[[ "$Y_A2A" == 0 && "$Y_API" == 0 && "$Y_API2" == 0 ]] && [[ -s "$STATE_DIR/stuck-question/quiet.last" ]] \
  && has "$(cat "$TMP/hb.log")" "fenced agent-ask reply" \
  && ok_t "Y1: a fenced reply ending in '?' goes to no lead and no person, and is marked judged" \
  || bad_t "Y1: fenced reply forwarded" "a2a(lead up)=$Y_A2A api(lead up)=$Y_API api(lead down)=$Y_API2 last=$(cat "$STATE_DIR/stuck-question/quiet.last" 2>/dev/null) log=$(cat "$TMP/hb.log")"
fresh; DOWN="boss"; tx quiet "$FENCE_BODY"; tick; DOWN="lead boss"
[[ "$(a2as)" == 1 ]] \
  && ok_t "Y2: CONTROL: the same text WITHOUT the fence still reaches the lead — the sweep is not silenced" \
  || bad_t "Y2: unfenced control" "a2a=$(a2as) api=$(sends)"

# Y4: only a COMPLETE fence (opener, non-blank answer, closer, same id) is the
# caller's. A seat quoting a bare marker while it debugs `agent ask` and ending
# on a real question to its lead is still forwarded.
QUOTED_Q="The ask timed out and the pane shows <5dive-r:e78392d6> but I cannot find its closer.

Should I re-run the first job with a smaller --poll-secs?"
fresh; DOWN="boss"; tx quiet "$QUOTED_Q"; tick; DOWN="lead boss"
[[ "$(a2as)" == 1 ]] \
  && ok_t "Y4: a turn that only QUOTES an opener and asks its lead something is still forwarded" \
  || bad_t "Y4: quoted marker silenced the sweep" "a2a=$(a2as) log=$(cat "$TMP/hb.log")"
Y5_BAD=""
_hb_stuck_fenced_reply "$FENCED_Q" || Y5_BAD+=" complete-fence:no"
_hb_stuck_fenced_reply "echo: <5dive-r:e78392d6></5dive-r:e78392d6>
Should I?" && Y5_BAD+=" empty-echoed-pair:yes"
_hb_stuck_fenced_reply "<5dive-r:e78392d6>
an answer
</5dive-r:aaaa1111>" && Y5_BAD+=" mismatched-ids:yes"
_hb_stuck_fenced_reply "hint: <5dive-r:e78392d6></5dive-r:e78392d6>
<5dive-r:e78392d6>
the answer?
</5dive-r:e78392d6>" || Y5_BAD+=" echo-then-real-fence:no"
_hb_stuck_fenced_reply "a stray </5dive-r:e78392d6> closer only?" && Y5_BAD+=" closer-only:yes"
[[ -z "$Y5_BAD" ]] \
  && ok_t "Y5: complete fence and echo-then-real-fence are the caller's; empty echoed pair, mismatched ids and a bare closer are not" \
  || bad_t "Y5: fence shape rule" "$Y5_BAD"

# --- J) DIVE-8084: a turn that filed a task gate is the gate's, not a stuck question ----------------------
# vesper on chill-gorge, 2026-11-09 09:36:02Z: `task need DIVE-1137 --type=decision`,
# then the turn ended "Which way do you want it?". The gate's ping was held and
# the gate withdrawn at 09:36:34Z; the sweep still retried the ask 5 times.
# tx_calls writes one PRIOR turn and then the ENDED turn, each a real prompt
# followed by Bash tool calls (each with its tool_result) and the final text.
tx_calls() { # <seat> <final text> <ended-turn calls json> [prior-turn calls json]
  local d="$TMP/home/agent-$1/.claude/projects/-home-claude-projects" f
  mkdir -p "$d"; f="$d/session.jsonl"
  jq -cn --arg t "$2" --argjson calls "$3" --argjson prior "${4:-[]}" '
    def turn($cs; $k): {type: "user", entrypoint: "cli", message: {role: "user", content: "go on"}},
      ($cs | to_entries[] | ("toolu_\($k)\(.key)") as $id
        | {type: "assistant", entrypoint: "cli", message: {role: "assistant", stop_reason: "tool_use",
             content: [{type: "tool_use", id: $id, name: "Bash", input: {command: .value.cmd, description: "x"}}]}},
          {type: "user", entrypoint: "cli", message: {role: "user",
             content: [{type: "tool_result", tool_use_id: $id, content: "ok", is_error: (.value.err // false)}]}});
    turn($prior; "p"),
    {type: "assistant", entrypoint: "cli", message: {role: "assistant", stop_reason: "end_turn", content: [{type: "text", text: "Earlier turn done."}]}},
    turn($calls; "e"),
    {type: "assistant", entrypoint: "cli", message: {role: "assistant", stop_reason: "end_turn", content: [{type: "text", text: $t}]}},
    {type: "system", subtype: "stop_hook_summary"}' > "$f"
  touch -d "@$((NOW - 60))" "$f"
}
VESPER_Q="DIVE-1137 needs your call before I touch the pricing page: keep the yearly toggle, or drop it and show monthly only.

Which way do you want it?"
NEED_CALL='[{"cmd":"cd /home/claude/projects/shop && sudo 5dive task need DIVE-1137 --type=decision --ask=\"Keep the yearly toggle?\" --options=\"keep it|drop it\" --recommend=\"keep it\""}]'
SHOW_CALL='[{"cmd":"5dive task show DIVE-1137"}]'
db "INSERT INTO tasks(ident, title, status, assignee) VALUES ('DIVE-1137', 'pricing toggle', 'done', 'quiet');" >/dev/null   # gate withdrawn, row closed
J_LAST="$STATE_DIR/stuck-question/quiet.last" J_RETRY="$STATE_DIR/stuck-question/quiet.retry"
J0_BAD=""
tx_calls quiet "$VESPER_Q" "$NEED_CALL"
[[ "$(_hb_seat_ended_turn_text quiet)" == "${_HB_STUCK_Q_GATE_MARK-}${VESPER_Q}" ]] || J0_BAD+=" gated-turn:$(_hb_seat_ended_turn_text quiet | head -c 40 | od -c | head -1)"
tx_calls quiet "$VESPER_Q" "$SHOW_CALL"
[[ "$(_hb_seat_ended_turn_text quiet)" == "$VESPER_Q" ]] || J0_BAD+=" plain-turn"
[[ -z "$J0_BAD" ]] \
  && ok_t "J0: (precondition) the reader marks the turn whose tool calls filed a task gate, and only that turn" \
  || bad_t "J0: gate mark" "$J0_BAD"
opt_out; fresh; DOWN="boss"; tx_calls quiet "$VESPER_Q" "$NEED_CALL"; tick
J1_A2A=$(a2as) J1_LOG=$(cat "$TMP/hb.log"); DOWN="lead boss"
fresh; tx_calls quiet "$VESPER_Q" "$NEED_CALL"; tick
[[ "$J1_A2A" == 0 && "$(a2as)" == 0 && "$(sends)" == 0 && -s "$J_LAST" && ! -e "$J_RETRY" ]] \
  && has "$J1_LOG" "[stuck-question] quiet: its last turn filed a task gate (5dive task need); the gate owns this ask, nothing forwarded" \
  && [[ "$(grep -c . <<<"$J1_LOG")" == 1 ]] \
  && ok_t "J1: vesper's turn (task need filed, gate since withdrawn): no lead, no person, marked judged, one log line" \
  || bad_t "J1: gate-owned ask forwarded" "a2a(lead up)=$J1_A2A a2a=$(a2as) api=$(sends) last=$(cat "$J_LAST" 2>/dev/null) log=$J1_LOG"
# The incident's state: an undeliverable retry already pending for that text.
fresh; mkdir -p "$STATE_DIR/stuck-question"
printf '%s 3 0\n' "$(printf '%s' "$VESPER_Q" | sha256sum | cut -c1-32)" > "$J_RETRY"
unchannel lead; unchannel boss; tx_calls quiet "$VESPER_Q" "$NEED_CALL"; tick
channel lead '["501"]'; channel boss '["701"]'
[[ ! -e "$J_RETRY" && -s "$J_LAST" && "$(sends)" == 0 ]] && ! has "$(cat "$TMP/hb.log")" "no paired channel resolves" \
  && ok_t "J2: a retry already pending for the gated text is dropped, not tried again (the 'try 1..5' log of the incident)" \
  || bad_t "J2: pending retry survived" "retry=$(cat "$J_RETRY" 2>/dev/null) log=$(cat "$TMP/hb.log")"
J3_BAD=""
DOWN="boss"
fresh; tx_calls quiet "$VESPER_Q" "$SHOW_CALL"; tick
[[ "$(a2as)" == 1 && "$(sends)" == 0 ]] && has "$(cat "$TMP/a2a.last")" "Which way do you want it?" || J3_BAD+=" no-gate-call:a2a=$(a2as)"
fresh; tx_calls quiet "$VESPER_Q" '[]'; tick
[[ "$(a2as)" == 1 ]] || J3_BAD+=" no-tool-call:a2a=$(a2as)"
[[ -z "$J3_BAD" ]] \
  && ok_t "J3: CONTROL: the same closing question in a turn with no task need call still goes to the lead first (DIVE-5113)" \
  || bad_t "J3: plain question silenced" "$J3_BAD"
J4_BAD=""
fresh; tx_calls quiet "I would file \`5dive task need DIVE-1137 --type=decision\` for this.

5dive task need DIVE-1137 is what I'd run. Which way do you want it?" "$SHOW_CALL"; tick
[[ "$(a2as)" == 1 ]] || J4_BAD+=" quoted-in-reply:a2a=$(a2as)"
fresh; tx_calls quiet "$VESPER_Q" '[{"cmd":"grep -rn \"5dive task need\" docs/ | head"}]'; tick
[[ "$(a2as)" == 1 ]] || J4_BAD+=" grep-for-the-words:a2a=$(a2as)"
[[ -z "$J4_BAD" ]] \
  && ok_t "J4: 'task need' only in the reply text, or only as a grep pattern, files nothing: still forwarded" \
  || bad_t "J4: quoted task need suppressed the forward" "$J4_BAD"
J5_BAD=""
fresh; tx_calls quiet "$VESPER_Q" '[{"cmd":"sudo 5dive task need DIVE-1137 --type=decision","err":true}]'; tick
[[ "$(a2as)" == 1 ]] || J5_BAD+=" errored-need:a2a=$(a2as)"
fresh; tx_calls quiet "$VESPER_Q" "$SHOW_CALL" "$NEED_CALL"; tick
[[ "$(a2as)" == 1 ]] || J5_BAD+=" earlier-turn-need:a2a=$(a2as)"
DOWN="lead boss"
[[ -z "$J5_BAD" ]] \
  && ok_t "J5: a task need that errored, or one filed in an EARLIER turn, owns nothing: the question still goes to the lead" \
  || bad_t "J5: gate scope" "$J5_BAD"

# --- O) DIVE-6515: a '?' the seat only QUOTED is not an ask ------------------------------------------
# clicker's finished report on chill-gorge (relayed to head 2026-10-18 08:35Z,
# 11:06Z and 10-19 02:05Z, box with reflex_model null): its only '?' is in
# Chrome's quoted "Restore pages?" bubble.
CLICKER_DONE='DIVE-665 is closed as done: the listing is posted and its receipt is on the row.

Nothing new this slot. The Chrome "Restore pages?" bubble sat off to the side and never covered the form.'
QUOTED_LABEL_Q='The "Restore pages?" bubble is back on the form. Should I dismiss it for good?'
OUTSIDE_Q='The release notes are written and the tag is cut. Ship it as "v2"?'
O0_BAD=""
_hb_stuck_base_asks "$CLICKER_DONE" && O0_BAD+=" clicker:ask"
_hb_stuck_base_asks 'Done. The Chrome “Restore pages?” bubble sat off to the side.' && O0_BAD+=" curly:ask"
_hb_stuck_base_asks 'Done. I ran `ls build/*.js?` and it listed both bundles.' && O0_BAD+=" inline-code:ask"
_hb_stuck_base_asks $'Done, the parser now reads:\n```\nx = ok ? a : b\nwhat?\n```' && O0_BAD+=" fenced:ask"
_hb_stuck_base_asks "$QUOTED_LABEL_Q" || O0_BAD+=" quoted-label+real-question:no"
_hb_stuck_base_asks "$OUTSIDE_Q" || O0_BAD+=" outside-the-quotes:no"
[[ -z "$O0_BAD" ]] \
  && ok_t "O0: a '?' only inside \"…\", “…”, \`…\` or a fence is no ask; a real question beside a quoted label, and 'Ship it as \"v2\"?', still are" \
  || bad_t "O0: base tier on quoted '?'" "$O0_BAD"
opt_out; fresh; DOWN="boss"; tx quiet "$CLICKER_DONE"; tick; DOWN="lead boss"
O_A2A=$(a2as) O_API=$(sends) O_LAST=$(cat "$STATE_DIR/stuck-question/quiet.last" 2>/dev/null)
fresh; tx quiet "$CLICKER_DONE"; tick
[[ "$O_A2A" == 0 && "$O_API" == 0 && "$(sends)" == 0 && -s "$STATE_DIR/stuck-question/quiet.last" && -n "$O_LAST" ]] \
  && ok_t "O1: clicker's finished report goes to no lead and no person, and is marked judged" \
  || bad_t "O1: quoted '?' forwarded" "a2a(lead up)=$O_A2A api(lead up)=$O_API api(lead down)=$(sends) last=$O_LAST log=$(cat "$TMP/hb.log")"
O2_BAD=""
fresh; DOWN="boss"; tx quiet "$QUOTED_LABEL_Q"; tick
[[ "$(a2as)" == 1 ]] && has "$(cat "$TMP/a2a.last")" "Should I dismiss it for good?" || O2_BAD+=" quoted-label+real-question:a2a=$(a2as)"
fresh; tx quiet "$OUTSIDE_Q"; tick; DOWN="lead boss"
[[ "$(a2as)" == 1 ]] || O2_BAD+=" outside-the-quotes:a2a=$(a2as)"
fresh; tx quiet "$QUOTED_LABEL_Q"; tick
[[ "$(sends)" == 1 && "$(ASK_OF)" == "$QUOTED_LABEL_Q" ]] || O2_BAD+=" person-route:sends=$(sends) ask=$(ASK_OF)"
[[ -z "$O2_BAD" ]] \
  && ok_t "O2: CONTROL: an unquoted question still reaches the lead (and, with nobody running, the person) even beside a quoted '?'" \
  || bad_t "O2: real question silenced" "$O2_BAD"

# --- M) MUTANTS -------------------------------------------------------------------------------------------
# M1 re-introduces the defect in-process: the sweep looks only at seats a person
# already sees, i.e. the channel-less seat is as unread as before this change.
# M2 forgets the text it judged. G and B must go red on them, or they grade nothing.
SWEEP_SRC=$(awk '/^_hb_stuck_question_sweep\(\) \{/,/^\}/' "$SRC/cmd_heartbeat.sh")
eval "$(sed 's/_task_agent_channel "\$name" && continue /_task_agent_channel "$name" || continue /' <<<"$SWEEP_SRC")"
has "$(declare -f _hb_stuck_question_sweep)" '_task_agent_channel "$name" || continue' \
  && ok_t "M0: (anchor) the scope mutation landed" \
  || bad_t "M0: scope mutation anchor" "the sed pattern no longer matches src/cmd_heartbeat.sh"
opt_out; fresh; tx quiet "$MARCUS_Q"; tick
[[ "$(sends)" == 0 ]] \
  && ok_t "M1: MUTANT (channel-less seat unread): G1's forward is gone — G goes red" \
  || bad_t "M1: mutant must lose the forward" "$(cat "$TMP/api.log")"
eval "$(sed '/> "\$dir\/\${name}.last"/d' <<<"$SWEEP_SRC")"
! has "$(declare -f _hb_stuck_question_sweep)" '"$hash" > "$dir/${name}.last"' \
  && ok_t "M0b: (anchor) the dedup mutation landed" \
  || bad_t "M0b: dedup mutation anchor" "the sed pattern no longer matches src/cmd_heartbeat.sh"
fresh; tx quiet "$MARCUS_Q"; tick
touch -d "@$((NOW - 5))" "$TMP/home/agent-quiet/.claude/projects/-home-claude-projects/session.jsonl"; tick
[[ "$(sends)" == 1 ]] \
  && ok_t "M2: MUTANT (text not remembered): the touched transcript forwards again — B2 goes red" \
  || bad_t "M2: mutant must repeat the forward" "sends=$(sends)"
# M3 is the iteration-1 sweep's ordering: the text is marked judged as soon as it
# is hashed, before the route and the send.
eval "$(sed 's/^    retrying=0$/    echo "$hash" > "$dir\/${name}.last"; retrying=0/' <<<"$SWEEP_SRC")"
has "$(declare -f _hb_stuck_question_sweep)" 'echo "$hash" > "$dir/${name}.last";' \
  && ok_t "M0c: (anchor) the mark-before-send mutation landed" \
  || bad_t "M0c: mark-before-send mutation anchor" "the sed pattern no longer matches src/cmd_heartbeat.sh"
opt_out; fresh; tx quiet "$MARCUS_Q"; API_OK=0; tick; API_OK=1; tick
S_MUT=$(sends)
fresh; tx quiet "$MARCUS_Q"; unchannel lead; unchannel boss; tick; channel lead '["501"]'; channel boss '["701"]'; tick
U_MUT=$(sends)
[[ "$S_MUT" == 0 && "$U_MUT" == 0 ]] \
  && ok_t "M3: MUTANT (marked judged before the send): the failed send and the unpaired question are lost — S2 and U2 go red" \
  || bad_t "M3: mutant must lose the retry" "send-fail retry sends=$S_MUT re-pair sends=$U_MUT"
eval "$SWEEP_SRC"

# Z) DIVE-5113 iteration 2: the forward must SURVIVE THE REAL SPOOL. cmd_send is
# stubbed above, so nothing here would see a busy lead's spool delete the
# question at drain. _a2a_stale_nudge_reason is the drop predicate, run UNSTUBBED
# against this harness's tasks db on the envelope cmd_send renders around the
# sweep's own send. The seat's words name its own row (on quiet, not the lead)
# and a done row: the two drop reasons a task-engine envelope would hit.
# One ident per LINE: the predicate's `grep -m1 -o` returns every ident on the
# first matching line, and two of them make a lookup that finds no row and fails
# open, which would let Z2 pass without the envelope doing anything (Z0 catches it).
SEAT_ROW_Q="Watcher on DIVE-4990 disarmed itself on 09-05.

Should I file this as a high row and open the PR?"
DONE_ROW_Q="DIVE-4991 closed, but its watcher never re-armed.

Should I reopen it or file a new row?"
db "INSERT INTO tasks(ident, title, status, assignee) VALUES
      ('DIVE-4990', 'watcher', 'in_progress', 'quiet'), ('DIVE-4991', 'old watcher', 'done', 'quiet');" >/dev/null
spooled() { # [from] — the envelope cmd_send renders around the sweep's last send
  local from="${1:-$(tail -1 "$TMP/a2a.log" | cut -d'|' -f2)}"
  printf '[5dive-msg from=%s id=m-5113 tier=root] %s' "$from" "$(cat "$TMP/a2a.last")"
}
verdict() { # <payload> -> "deliver" or "DROP: <reason>"
  local r; if r=$(_a2a_stale_nudge_reason lead "$1"); then printf 'DROP: %s' "$r"; else printf 'deliver'; fi
}
opt_out; fresh; DOWN="boss"; tx quiet "$SEAT_ROW_Q"; tick; DOWN="lead boss"
Z_FROM=$(tail -1 "$TMP/a2a.log" | cut -d'|' -f2); Z_OWN=$(verdict "$(spooled)")
Z_CTRL_OWN=$(verdict "$(spooled task-engine)")
opt_out; fresh; DOWN="boss"; tx quiet "$DONE_ROW_Q"; tick; DOWN="lead boss"
Z_DONE=$(verdict "$(spooled)"); Z_CTRL_DONE=$(verdict "$(spooled task-engine)")
[[ "$Z_CTRL_OWN" == "DROP: DIVE-4990 is now on quiet" && "$Z_CTRL_DONE" == "DROP: DIVE-4991 is done" ]] \
  && ok_t "Z0: (control) the live predicate DROPS this very text under from=task-engine, for both reasons" \
  || bad_t "Z0: the predicate must drop the task-engine envelope" "own=$Z_CTRL_OWN done=$Z_CTRL_DONE"
valid_sender_label "$Z_FROM" && [[ "$Z_FROM" != task-engine \
    && "$(envelope_peer_forgery "$Z_FROM" root)" == ok:synthetic-label ]] \
  && ok_t "Z1: the forward's sender '$Z_FROM' is a valid synthetic label the forgery guard lets root claim" \
  || bad_t "Z1: sender label" "from=$Z_FROM forgery=$(envelope_peer_forgery "$Z_FROM" root)"
[[ "$Z_OWN" == deliver ]] \
  && ok_t "Z2: the real payload naming the seat's own row (on another seat than the lead) is DELIVERED at drain" \
  || bad_t "Z2: own-row forward must be delivered" "$Z_OWN"
[[ "$Z_DONE" == deliver ]] \
  && ok_t "Z3: the real payload naming a done row is DELIVERED at drain" \
  || bad_t "Z3: done-row forward must be delivered" "$Z_DONE"

# V) DIVE-5113 mutants: the pre-5113 route and the pre-5113 text.
eval "$(sed 's/if lead=\$(_hb_stuck_q_lead "\$name"); then/if false; then/' <<<"$SWEEP_SRC")"
has "$(declare -f _hb_stuck_question_sweep)" 'if false; then' \
  && ok_t "V0: (anchor) the no-agent-lead mutation landed" \
  || bad_t "V0: route mutation anchor" "the sed pattern no longer matches src/cmd_heartbeat.sh"
opt_out; fresh; DOWN="boss"; tx quiet "$MARCUS_Q"; tick; DOWN="lead boss"
[[ "$(a2as)" == 0 && "$(sends)" == 1 ]] \
  && ok_t "V1: MUTANT (old route): the running lead is skipped and the phone is paged — T1 goes red" \
  || bad_t "V1: mutant must page the person" "a2a=$(a2as) sends=$(sends)"
eval "$(sed 's/ask=\$(_hb_stuck_q_plain_ask "\$full")/ask="$text"/' <<<"$SWEEP_SRC")"
has "$(declare -f _hb_stuck_question_sweep)" 'ask="$text"' \
  && ok_t "V0b: (anchor) the raw-tail mutation landed" \
  || bad_t "V0b: text mutation anchor" "the sed pattern no longer matches src/cmd_heartbeat.sh"
fresh; tx quiet "$OPS_Q"; tick
[[ "$(ASK_OF)" == …* ]] && has "$(ASK_OF)" "**" \
  && ok_t "V2: MUTANT (old text): the phone gets a '…'-prefixed markdown tail — Q1 and X2 go red" \
  || bad_t "V2: mutant must send the raw tail" "$(ASK_OF | head -c 120)"
eval "$SWEEP_SRC"
# Y3: the pre-6015 sweep, which never looks for a reply fence.
eval "$(sed 's/if _hb_stuck_fenced_reply "\$text"; then/if false; then/' <<<"$SWEEP_SRC")"
has "$(declare -f _hb_stuck_question_sweep)" 'if false; then' \
  && ok_t "Y0b: (anchor) the no-fence-check mutation landed" \
  || bad_t "Y0b: fence mutation anchor" "the sed pattern no longer matches src/cmd_heartbeat.sh"
opt_out; fresh; DOWN="boss"; tx quiet "$FENCED_Q"; tick; DOWN="lead boss"
[[ "$(a2as)" == 1 ]] && has "$(cat "$TMP/a2a.last")" "e78392d6" \
  && ok_t "Y3: MUTANT (no fence check): the fenced reply is sent to the lead as a stuck question — Y1 goes red" \
  || bad_t "Y3: mutant must forward the fenced reply" "a2a=$(a2as)"
eval "$SWEEP_SRC"
# J6: the pre-8084 sweep, which has no exit for a turn that filed a task gate.
eval "$(sed 's/if (( gated )); then/if false; then/' <<<"$SWEEP_SRC")"
has "$(declare -f _hb_stuck_question_sweep)" 'if false; then' \
  && ok_t "J6a: (anchor) the no-gate-exit mutation landed" \
  || bad_t "J6a: gate mutation anchor" "the sed pattern no longer matches src/cmd_heartbeat.sh"
opt_out; fresh; DOWN="boss"; tx_calls quiet "$VESPER_Q" "$NEED_CALL"; tick; DOWN="lead boss"
[[ "$(a2as)" == 1 ]] && has "$(cat "$TMP/a2a.last")" "Which way do you want it?" \
  && ok_t "J6: MUTANT (no gate exit): vesper's gate-owned question reaches the lead — J1 goes red" \
  || bad_t "J6: mutant must forward the gated turn" "a2a=$(a2as)"
eval "$SWEEP_SRC"
# O3: the pre-6515 base tier, which reads the raw final paragraph.
BASE_SRC=$(declare -f _hb_stuck_base_asks)
eval "$(sed 's/_hb_stuck_q_unquoted "\$1"/printf "%s\\n" "$1"/' <<<"$BASE_SRC")"
! has "$(declare -f _hb_stuck_base_asks)" '_hb_stuck_q_unquoted' \
  && ok_t "O3a: (anchor) the raw-paragraph mutation landed" \
  || bad_t "O3a: base mutation anchor" "the sed pattern no longer matches src/cmd_heartbeat.sh"
opt_out; fresh; DOWN="boss"; tx quiet "$CLICKER_DONE"; tick; DOWN="lead boss"
[[ "$(a2as)" == 1 ]] && has "$(cat "$TMP/a2a.last")" "Restore pages?" \
  && ok_t "O3: MUTANT (raw paragraph): clicker's report reaches the lead as waiting for an answer — O1 goes red" \
  || bad_t "O3: mutant must forward the clicker text" "a2a=$(a2as)"
eval "$BASE_SRC"
# V3: iteration 1's envelope. The same sweep, the same text, sent as task-engine.
SEND_SRC=$(declare -f _hb_stuck_q_agent_send)
eval "$(sed 's/--from="\$_HB_STUCK_Q_SENDER"/--from="task-engine"/' <<<"$SEND_SRC")"
has "$(declare -f _hb_stuck_q_agent_send)" '--from="task-engine"' \
  && ok_t "V0c: (anchor) the task-engine envelope mutation landed" \
  || bad_t "V0c: envelope mutation anchor" "the sed pattern no longer matches src/cmd_heartbeat.sh"
opt_out; fresh; DOWN="boss"; tx quiet "$SEAT_ROW_Q"; tick; V3_OWN=$(verdict "$(spooled)")
fresh; tx quiet "$DONE_ROW_Q"; tick; V3_DONE=$(verdict "$(spooled)"); DOWN="lead boss"
[[ "$V3_OWN" == DROP:* && "$V3_DONE" == DROP:* ]] \
  && ok_t "V3: MUTANT (from=task-engine): the lead's spool drops the question — Z2 and Z3 go red" \
  || bad_t "V3: mutant must be dropped" "own=$V3_OWN done=$V3_DONE"
eval "$SEND_SRC"

echo "-----"
printf 'PASS=%d FAIL=%d SKIP=%d\n' "$PASS" "$FAIL" "$SKIP"
(( FAIL == 0 ))
