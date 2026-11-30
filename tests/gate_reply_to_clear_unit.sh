#!/usr/bin/env bash
# DIVE-2818 isolated unit harness — the REPLY-TO-CLEAR prompt on high-stakes
# tier-2 gates, and the scope boundary lodar set on it.
#
# WHY THIS EXISTS (measured, DIVE-2802, 2026-08-05):
#   * `--channel-msg` is the one non-forgeable human clear on this rail: the cited
#     message is attested by Telegram, the single party the filing agent cannot
#     speak for. It shipped, it verifies, and it had ZERO callers — 0 of 94
#     deployed tna.ts emit the flag. The weak nonce path was the only REACHABLE
#     one, which is what made the gate class clearable by its own filer.
#   * The cheapest possible trial of the strong path was run and it LOST: lodar
#     was invited to answer DIVE-2802 by replying, with the exact string printed
#     in the ask, and he tapped the button anyway. `channel_session=0` still.
#     A path whose only invitation is a sentence competing with a button is not a
#     reachable path, so a PROMPT is the fix and documentation is not. (That the
#     prompt should also LEAD did not survive contact with the human it was for;
#     see THE RE-SCOPE below, which supersedes this line and nothing else here.)
#   * lodar then scoped it (DIVE-2802 gate, answered 20:41): HIGH-STAKES ONLY,
#     spend / secrets / irreversible. Not every tier-2 gate. The freshness window
#     is a hardcoded 3600s ceiling nobody may widen, so a mandatory strong path
#     would reject genuine human answers (DIVE-525: a real human tap is NEVER
#     rejected) and a universal prompt is a tax on the routine case.
#
# WHAT IS PINNED HERE, and the ordering is deliberate:
#   H1-H9  the DISCRIMINATOR. High-stakes is DECLARED (--needs=<sealed capability>
#          or --type=secret), never inferred from the ask's wording — DIVE-2629
#          measured what inference costs on this exact rail, where the word
#          `teardown` inside a git BRANCH NAME moved a gate's tier. H9 is the
#          scope boundary itself: a bare approval gate must NOT get the prompt.
#   C1-C5  the COPY names the exact string to send. Condition 5 of
#          `_gate_channel_session_ok` needs BOTH the ident AND the answer value,
#          so copy that says "reply to confirm" produces a refusal.
#   C6-C8  the COPY SHRINK (DIVE-3661, lodar 2026-08-21, superseding the
#          DIVE-2818/2824 order-and-framing arms: with the tap-instruction
#          sentence deleted outright there is no order left to grade). C6 pins
#          the ABSENCE of tap prose — the button is the affordance; C7 pins the
#          button-failure framing and the absence of the attestation paragraph
#          and the old superlative. C8 is the withheld-button case, unchanged.
#   R1-R4  THE ROUND TRIP, and it is the arm that matters. The string our DM tells
#          the human to send is fed to the REAL `_gate_channel_session_ok` with
#          only the Bot API stubbed. This grades the copy against the function
#          that will actually judge it, rather than against a re-implementation of
#          its rule — a mirrored comparison passes forever on the day the checker
#          tightens, which is precisely when a test should fail.
#   I1-I6  the WIRING. The helpers being correct proves nothing about whether the
#          composed alert carries them, and a suite that grades only its own new
#          functions would pass with the call sites never added. I5 re-grades the
#          DIVE-3661 shrink on the composed text, because the call sites are
#          where per-type boilerplate could reintroduce what the helper deleted;
#          I6 grades the withheld-button suppression end to end.
#
# THE RE-SCOPE, and why the copy reads the way it does (olivia on the parent
# DIVE-2818, 2026-08-06, after lodar ruled live: "asking user to type is not good
# ux"). Observed, not theorised: he tried the typed path, was refused for sending
# the answer without the ident, then tapped and it worked first press. So TAP IS
# PRIMARY on every gate, high-stakes included, and the reply string is the
# RECOVERY path for a button that is stale, already used, or a tap rail that is
# down. Non-forgeability is untouched by the reordering — condition 2 still wants
# the ident in the human's own words — so what changed is copy and order only,
# which is exactly why C6/C7 assert on ORDER and FRAMING rather than presence:
# every arm below C5 passed before the flip and would pass after a regression.
#
# Isolation matches the sibling harnesses: source src/ libs, throwaway STATE_DIR —
# the live shared tasks.db is NEVER touched, and no network is reached (the one
# call that would leave the box, `_gate_channel_api`, is stubbed by name).
# Fixture ids are the reserved fakes: chat/sender 1234567890, never a real one.
# Run: bash tests/gate_reply_to_clear_unit.sh   (no root, no network)
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC="${GRTC_SRC_DIR:-src}"
TMP="$(mktemp -d /tmp/grtc-unit.XXXXXX)"

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh cmd_task.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
STATE_DIR="$TMP"; TASKS_DIR="$STATE_DIR/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"
JSON_MODE=1
mkdir -p "$TASKS_DIR"; set +e

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

tasks_db_init

task_need_notify() { return 0; }

seed_gate() { # <ident> <need_type> [needs_capability] [options] [recommend]
  db "INSERT INTO tasks (ident, title, status, created_by, need_type, needs_capability, need_options, recommend)
      VALUES ('$1','t','blocked','main','$2',$( [[ -n "${3:-}" ]] && printf "'%s'" "$3" || printf 'NULL'),
              $( [[ -n "${4:-}" ]] && printf "'%s'" "$4" || printf 'NULL'),
              $( [[ -n "${5:-}" ]] && printf "'%s'" "$5" || printf 'NULL'));"
}
rid() { db "SELECT id FROM tasks WHERE ident='$1';"; }

# ==================== H: THE DISCRIMINATOR (declared, never guessed) ==========

seed_gate DIVE-9001 approval spend_authority
seed_gate DIVE-9002 secret   secret_provision
seed_gate DIVE-9003 decision human_tap "A|B" "A"
seed_gate DIVE-9004 secret   ""
seed_gate DIVE-9005 approval ""
seed_gate DIVE-9006 decision "" "A|B" ""
seed_gate DIVE-9007 manual   ""
seed_gate DIVE-9008 approval "Human-Tap"
seed_gate DIVE-9009 approval "delegated_push"

for spec in "DIVE-9001:spend_authority declares high-stakes" \
            "DIVE-9002:secret_provision declares high-stakes" \
            "DIVE-9003:human_tap declares high-stakes (lodar's 'irreversible')" \
            "DIVE-9004:--type=secret alone is high-stakes (the filer typed the type)"; do
  _i="${spec%%:*}"; _d="${spec#*:}"
  _task_gate_high_stakes "$(rid "$_i")" \
    && ok_t "H ${_d}" \
    || bad_t "H ${_d}" "expected high-stakes for $_i"
done

for spec in "DIVE-9005:a bare approval gate is NOT high-stakes (the scope boundary)" \
            "DIVE-9006:a bare decision gate is NOT high-stakes" \
            "DIVE-9007:a bare manual gate is NOT high-stakes"; do
  _i="${spec%%:*}"; _d="${spec#*:}"
  _task_gate_high_stakes "$(rid "$_i")" \
    && bad_t "H ${_d}" "$_i was treated as high-stakes; lodar scoped this OUT" \
    || ok_t "H ${_d}"
done

# The DIVE-2241 near-miss class, one layer up: `needs_capability` is stored
# VERBATIM, so a discriminator that compares against the sealed list directly
# would make a typo silently NOT high-stakes — the filer believes they declared
# spend and the prompt quietly does not appear.
_task_gate_high_stakes "$(rid DIVE-9008)" \
  && ok_t "H8 --needs=Human-Tap still declares high-stakes (case + separator normalised)" \
  || bad_t "H8 --needs=Human-Tap still declares high-stakes (case + separator normalised)" "normalisation not applied"

_task_gate_high_stakes "$(rid DIVE-9009)" \
  && bad_t "H9 an AGENT capability (delegated_push) is not high-stakes" "delegated_push must fall through untouched" \
  || ok_t "H9 an AGENT capability (delegated_push) is not high-stakes"

# ==================== A: THE ASK LINE (DIVE-3661) =============================
# quinn's iteration-1 mutant proof: replacing _task_gate_ask_line's body with the
# pre-fix `printf '%s' "${1:0:180}"` survived 138 arms green, because no arm
# named the new function. These arms are the kill. The budget is WORDS (the
# spec's unit), not characters — see
# community/wiki/a-char-budget-is-not-a-word-budget-render-the-real-corpus.md.

# A1 a long unpunctuated ask cuts at exactly 15 words + ellipsis, never mid-word.
_a="alpha bravo charlie delta echo foxtrot golf hotel india juliett kilo lima mike november oscar papa quebec romeo sierra tango uniform victor whiskey xray yankee"
_want="alpha bravo charlie delta echo foxtrot golf hotel india juliett kilo lima mike november oscar…"
_got=$(_task_gate_ask_line "$_a")
[[ "$_got" == "$_want" ]] \
  && ok_t "A1 _task_gate_ask_line cuts an unpunctuated ask at 15 words + ellipsis (kills the substr mutant)" \
  || bad_t "A1 _task_gate_ask_line cuts an unpunctuated ask at 15 words + ellipsis (kills the substr mutant)" "got: $_got"

# A2 a question that IS the first sentence survives whole, no ellipsis.
_a="Can you recreate a box so the fixed relay installer gets its one as-shipped run? tonic-drake was purged and never came back and this trailer pushes the total far past every budget the renderer knows about"
_got=$(_task_gate_ask_line "$_a")
[[ "$_got" == "Can you recreate a box so the fixed relay installer gets its one as-shipped run?" ]] \
  && ok_t "A2 a leading question is kept whole and the trailer is dropped" \
  || bad_t "A2 a leading question is kept whole and the trailer is dropped" "got: $_got"

# A3 a short ask is returned byte-identical (no ellipsis, no reflow).
_a="Approve the spend?"
[[ "$(_task_gate_ask_line "$_a")" == "$_a" ]] \
  && ok_t "A3 a short ask passes through byte-identical" \
  || bad_t "A3 a short ask passes through byte-identical" "got: $(_task_gate_ask_line "$_a")"

# A4 an abbreviation is not a sentence end (the latent class quinn's corpus
# audit named: 0 of 400 live asks trip it, so only an arm keeps it dead).
_a="Invite our build account to the Apple dev team, e.g. via App Store Connect, then pick a store name for the listing before the next build goes out tonight"
_got=$(_task_gate_ask_line "$_a")
[[ "$_got" == "Invite our build account to the Apple dev team, e.g. via App Store Connect, then…" ]] \
  && ok_t "A4 'e.g.' does not end the sentence — the cut is the word budget, not the abbreviation" \
  || bad_t "A4 'e.g.' does not end the sentence — the cut is the word budget, not the abbreviation" "got: $_got"

# A5 a sentence finishing between WORD_MAX and SOFT_MAX is kept whole — kills a
# mutant that applies the 15-word cut before scanning for the sentence end.
_a="one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen? and then a very long trailer that keeps going well past any budget"
_got=$(_task_gate_ask_line "$_a")
[[ "$_got" == "one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen?" ]] \
  && ok_t "A5 a 16-word sentence is finished, not chopped at 15 (soft budget)" \
  || bad_t "A5 a 16-word sentence is finished, not chopped at 15 (soft budget)" "got: $_got"

# ==================== C: THE COPY NAMES THE EXACT STRING =====================

# The 5th argument is the markup the CALLER computed. It is passed, never
# re-derived here, so the copy about the button cannot contradict the button;
# only its emptiness is read, so a representative keyboard stands in fine.
KB='{"inline_keyboard":[[{"text":"✅ Approve","callback_data":"tna:1:approved"}]]}'

txt=$(_task_gate_reply_cta DIVE-9001 approval "" "" "$KB")
[[ "$txt" == *"DIVE-9001 approved"* && "$txt" == *"DIVE-9001 denied"* ]] \
  && ok_t "C1 an approval CTA prints both exact strings (approved / denied)" \
  || bad_t "C1 an approval CTA prints both exact strings (approved / denied)" "text: $txt"

txt=$(_task_gate_reply_cta DIVE-9007 manual "" "" "$KB")
[[ "$txt" == *"DIVE-9007 done"* ]] \
  && ok_t "C2 a manual CTA prints the exact string (done)" \
  || bad_t "C2 a manual CTA prints the exact string (done)" "text: $txt"

# The secret CTA must offer `provided` — the tap path's own value — and must NEVER
# invite the credential into the chat log. DIVE-2232 is the live case: main nearly
# received a raw credential in a persistent DM.
txt=$(_task_gate_reply_cta DIVE-9002 secret "" "" "$KB")
[[ "$txt" == *"DIVE-9002 provided"* ]] && [[ "$txt" != *"paste"* ]] \
  && ok_t "C3 a secret CTA offers 'provided' and never invites the credential into chat" \
  || bad_t "C3 a secret CTA offers 'provided' and never invites the credential into chat" "text: $txt"

txt=$(_task_gate_reply_cta DIVE-9003 decision "A|B" "B" "$KB")
[[ "$txt" == *"DIVE-9003 B"* ]] \
  && ok_t "C4 a decision CTA leads with the RECOMMENDED option value" \
  || bad_t "C4 a decision CTA leads with the RECOMMENDED option value" "text: $txt"

txt=$(_task_gate_reply_cta DIVE-9006 decision "A|B" "" "$KB")
[[ "$txt" == *"DIVE-9006 A"* ]] \
  && ok_t "C5 a decision CTA with no recommendation falls back to the first option" \
  || bad_t "C5 a decision CTA with no recommendation falls back to the first option" "text: $txt"

# C6 NO TAP PROSE. DIVE-3661 (lodar) deleted the tap-instruction sentence
# outright — the button IS the affordance, so prose about it is boilerplate.
# The old positional arm (tap sentence before reply string, DIVE-2824) is
# subsumed: with no tap sentence there is no order to get wrong, and the
# negative needle here is exactly what reds on a revert to either old copy.
txt=$(_task_gate_reply_cta DIVE-9001 approval "" "" "$KB")
if [[ "$txt" != *"Tap a button"* && "$txt" != *"expected path"* ]]; then
  ok_t "C6 the CTA carries no tap-instruction prose — the button itself is the affordance (DIVE-3661)"
else
  bad_t "C6 the CTA carries no tap-instruction prose — the button itself is the affordance (DIVE-3661)" "text: $txt"
fi

# C7 THE FRAMING. The reply must read as the path for when the button FAILS —
# never a peer of the tap, never the "Strongest clear" the twice-withdrawn copy
# offered. Also pins the DIVE-3661 shrink: the attestation/citable paragraph is
# record-keeping prose and must not ride the chat message.
txt=$(_task_gate_reply_cta DIVE-9003 decision "A|B" "B" "$KB")
if [[ "$txt" == *"if the button fails"* && "$txt" != *"Strongest"* \
      && "$txt" != *"attested"* && "$txt" != *"citable"* ]]; then
  ok_t "C7 the reply string is framed as button-failure fallback, with no attestation prose (DIVE-3661)"
else
  bad_t "C7 the reply string is framed as button-failure fallback, with no attestation prose (DIVE-3661)" "text: $txt"
fi

# C8 THE WITHHELD BUTTON. DIVE-2411 withholds the ✅ Provided tap on a secret gate
# that names no delivery path, because the tap files "provided" over a payload
# that landed nowhere — a real human tapped exactly that on DIVE-2232. A typed
# "<ident> provided" clears the same gate the same way, so the prompt has to be
# withheld wherever the button was. The caller's markup is the predicate: empty
# markup, no prompt, and no second copy of the rule to drift.
txt=$(_task_gate_reply_cta DIVE-9002 secret "" "" "")
[[ -z "$txt" ]] \
  && ok_t "C8 no tap button (empty markup) means no reply prompt either (DIVE-2411)" \
  || bad_t "C8 no tap button (empty markup) means no reply prompt either (DIVE-2411)" "text: $txt"

# ==================== R: THE ROUND TRIP against the REAL checker ==============
# Only the Bot API is stubbed. Conditions 1-5 of `_gate_channel_session_ok` run
# for real against the very string the DM tells the human to send.
CHAT=1234567890
_gate_channel_proof_ok() { TASK_CH_TOKEN=stub-token; return 0; }
STUB_TEXT=""; STUB_AGE=0
_gate_channel_api() { # <token> <method> ...
  case "$2" in
    forwardMessage)
      printf '{"ok":true,"result":{"message_id":999,"text":%s,"forward_origin":{"type":"user","sender_user":{"id":%s},"date":%s}}}' \
        "$(printf '%s' "$STUB_TEXT" | jq -Rs .)" "$CHAT" "$(( $(date +%s) - STUB_AGE ))" ;;
    *) printf '{"ok":true}' ;;
  esac
}

# Extract the reply line our copy prints, exactly as a human would copy it.
cta_line() { # <ident> <need_type> <options> <recommend>
  _task_gate_reply_cta "$1" "$2" "${3:-}" "${4:-}" "$KB" \
    | grep -oE "$1 [^)]*" | head -1 | sed 's/[[:space:]]*$//'
}

STUB_TEXT="$(cta_line DIVE-9001 approval)"; STUB_AGE=60
if _gate_channel_session_ok "$CHAT" 4242 "approved" "DIVE-9001"; then
  ok_t "R1 the exact string our approval DM prints CLEARS the real checker (${STUB_TEXT})"
else
  bad_t "R1 the exact string our approval DM prints CLEARS the real checker" "text='$STUB_TEXT' reason=${TASK_CS_REASON:-}"
fi

STUB_TEXT="$(cta_line DIVE-9003 decision "A|B" "B")"; STUB_AGE=60
_gate_channel_session_ok "$CHAT" 4242 "B" "DIVE-9003" \
  && ok_t "R2 the exact string our decision DM prints CLEARS the real checker (${STUB_TEXT})" \
  || bad_t "R2 the exact string our decision DM prints CLEARS the real checker" "text='$STUB_TEXT' reason=${TASK_CS_REASON:-}"

# NON-VACUITY. If a bare "yes" also cleared, R1/R2 would be proving nothing about
# the copy's specificity — the whole reason the DM must print the value is that
# naming the gate alone leaves `--value` coming from the agent.
STUB_TEXT="DIVE-9001 yes"; STUB_AGE=60
_gate_channel_session_ok "$CHAT" 4242 "approved" "DIVE-9001" \
  && bad_t "R3 a reply naming the gate but NOT the answer is refused" "it cleared; the copy's specificity is not load-bearing" \
  || ok_t "R3 a reply naming the gate but NOT the answer is refused (${TASK_CS_REASON:0:48}...)"

# The 1-hour claim in our copy is a real bound, not decoration.
STUB_TEXT="$(cta_line DIVE-9001 approval)"; STUB_AGE=3700
_gate_channel_session_ok "$CHAT" 4242 "approved" "DIVE-9001" \
  && bad_t "R4 a reply older than the 3600s ceiling is refused" "a stale reply cleared" \
  || ok_t "R4 a reply older than the 3600s ceiling is refused (the copy's '1 hour' is real)"

unset -f _gate_channel_proof_ok _gate_channel_api

# ==================== I: THE WIRING ==========================================
# Helpers that are never called are a suite grading itself. These arms compose the
# real alert and read the text that would be sent.
CAPTURED=""; CAPTURED_KB=""
_task_send_owner() { CAPTURED="$1"; CAPTURED_KB="${2:-}"; TASK_SEND_DELIVERED=1; return 0; }
_task_owner_channel() { TASK_CH_TOKEN=stub; TASK_CH_ACCESS=/dev/null; TASK_CH_TYPE=claude; TASK_CH_AGENT=t; return 0; }

CAPTURED=""
_task_need_notify_deliver DIVE-9001 approval "approve the spend" "" "" "" "" "" >/dev/null 2>&1
if [[ "$CAPTURED" == *"High-stakes"* && "$CAPTURED" == *"DIVE-9001 approved"* ]]; then
  ok_t "I1 a high-stakes gate's ALERT TEXT carries the reply-to-clear prompt"
else
  bad_t "I1 a high-stakes gate's ALERT TEXT carries the reply-to-clear prompt" "text: ${CAPTURED:0:400}"
fi

# The tap must survive beside it. DIVE-525: a real human tap is NEVER rejected,
# and the 3600s ceiling guarantees some genuine answers must fall back to it.
[[ "$CAPTURED_KB" == *'"tna:'*':approved'* ]] \
  && ok_t "I2 the tap button survives alongside the prompt (the tap is the primary path)" \
  || bad_t "I2 the tap button survives alongside the prompt (the tap is the primary path)" "markup: $CAPTURED_KB"

# I5 the COMPOSED alert, not just the helper (DIVE-3661 re-scope of the old
# positional arm): the call site is where boilerplate can sneak back without
# touching the helper, so the absence has to be graded on the assembled text.
# Reuses the I1 capture, so it costs no second delivery.
if [[ "$CAPTURED" != *"Tap a button"* && "$CAPTURED" == *"if the button fails"* ]]; then
  ok_t "I5 the composed ALERT TEXT carries the compact fallback and no tap-instruction prose"
else
  bad_t "I5 the composed ALERT TEXT carries the compact fallback and no tap-instruction prose" "text: ${CAPTURED:0:400}"
fi

# I6 the withheld button, END TO END: DIVE-9002 is a secret gate with no
# secret_key/connector and no --out-of-band, so _task_gate_reply_markup emits
# nothing and the DIVE-2411 copy tells the human the gate must be RE-FILED. An
# alert that then printed "reply DIVE-9002 provided" would offer a clear for a
# credential with nowhere to go. C8 grades the helper's rule; this grades that the
# call site actually hands it the markup rather than a placeholder.
CAPTURED=""; CAPTURED_KB=""
_task_need_notify_deliver DIVE-9002 secret "hand over the credential" "" "" "" "" "" >/dev/null 2>&1
if [[ -z "$CAPTURED_KB" && "$CAPTURED" != *"High-stakes"* ]]; then
  ok_t "I6 a button-less secret gate's alert carries NO reply prompt (DIVE-2411 end to end)"
else
  bad_t "I6 a button-less secret gate's alert carries NO reply prompt (DIVE-2411 end to end)" "markup='$CAPTURED_KB' text: ${CAPTURED:0:400}"
fi

CAPTURED=""
_task_need_notify_deliver DIVE-9005 approval "approve the routine thing" "" "" "" "" "" >/dev/null 2>&1
[[ "$CAPTURED" != *"High-stakes"* ]] \
  && ok_t "I3 a routine tier-2 approval gate's alert does NOT carry the prompt (lodar's scope)" \
  || bad_t "I3 a routine tier-2 approval gate's alert does NOT carry the prompt (lodar's scope)" "text: ${CAPTURED:0:400}"

# I7 THE SECOND RENDER PATH. `_task_inbox_send` composes the batch re-nag alert
# itself rather than calling `_task_need_notify_deliver`, so every arm above it
# grades ONE of the two places this prompt is emitted. Measured, not assumed: a
# mutant that hands the batch site an empty markup — suppressing the prompt on
# every re-nag while the first delivery keeps it — passed the suite at 30/30
# before this arm existed. A re-nag is precisely when the button has had time to
# go stale, which is the case the recovery path is for, so a silently prompt-less
# re-nag is the failure the whole row is about.
#
# THREE STUBS, each neutralising a PRECONDITION of reaching the render loop and
# none of them the property under test (which is the emitted TEXT): root,
# DIVE-1506's prod-DB fence, and the paired channel already stubbed above. The
# subshell is not tidiness — `_task_inbox_send` finishes through `ok`, which
# exits the process — so the capture crosses back through files.
_INBOX_TXT="$TMP/inbox.txt"; _INBOX_KB="$TMP/inbox.kb"
: >"$_INBOX_TXT"; : >"$_INBOX_KB"
(
  require_root() { :; }
  _task_send_owner() { printf '%s' "$1" >"$_INBOX_TXT"; printf '%s' "${2:-}" >"$_INBOX_KB"; return 0; }
  FIVEDIVE_PROD_TASKS_DB="$TASKS_DB"
  _task_inbox_send "" "ident='DIVE-9001'" "ORDER BY created_at"
) >/dev/null 2>&1
_bt=$(cat "$_INBOX_TXT" 2>/dev/null); _bk=$(cat "$_INBOX_KB" 2>/dev/null)
if [[ "$_bt" == *"High-stakes"* && "$_bt" == *"DIVE-9001 approved"* \
      && "$_bt" == *"if the button fails"* && "$_bt" != *"Strongest"* && "$_bk" == *'"tna:'* ]]; then
  ok_t "I7 the batch RE-NAG alert carries the same recovery prompt, beside a real tap button"
else
  bad_t "I7 the batch RE-NAG alert carries the same recovery prompt, beside a real tap button" "markup='$_bk' text: ${_bt:0:400}"
fi

# I10/I11 THE RECOMMENDED LINE ON THE BATCH SITE. I8/I9 drive
# _task_need_notify_deliver, so reverting src/task/inbox.sh's predicate to
# unconditional survived the whole suite (quinn measured it on iteration 3's
# PASS — the exact mutant that kills I8 at the notify site left this one green
# at 38/0). The /inbox batch render is the surface the acceptance criterion
# names, so it gets its own arms, both directions, through the real
# _task_inbox_send (I7's scaffolding):
# community/wiki/a-regression-arm-must-land-on-the-render-path-the-acceptance-names.md
seed_gate DIVE-9011 approval spend_authority "" "merge it"
: >"$_INBOX_TXT"; : >"$_INBOX_KB"
(
  require_root() { :; }
  _task_send_owner() { printf '%s' "$1" >"$_INBOX_TXT"; printf '%s' "${2:-}" >"$_INBOX_KB"; return 0; }
  FIVEDIVE_PROD_TASKS_DB="$TASKS_DB"
  _task_inbox_send "" "ident='DIVE-9003'" "ORDER BY created_at"
) >/dev/null 2>&1
_bt=$(cat "$_INBOX_TXT" 2>/dev/null); _bk=$(cat "$_INBOX_KB" 2>/dev/null)
if [[ "$_bt" != *"✅ Recommended:"* && "$_bk" == *"⭐"* ]]; then
  ok_t "I10 the BATCH render of a decision gate carries the recommendation on the ⭐ button only"
else
  bad_t "I10 the BATCH render of a decision gate carries the recommendation on the ⭐ button only" "markup='$_bk' text: ${_bt:0:300}"
fi

: >"$_INBOX_TXT"; : >"$_INBOX_KB"
(
  require_root() { :; }
  _task_send_owner() { printf '%s' "$1" >"$_INBOX_TXT"; printf '%s' "${2:-}" >"$_INBOX_KB"; return 0; }
  FIVEDIVE_PROD_TASKS_DB="$TASKS_DB"
  _task_inbox_send "" "ident='DIVE-9011'" "ORDER BY created_at"
) >/dev/null 2>&1
_bt=$(cat "$_INBOX_TXT" 2>/dev/null); _bk=$(cat "$_INBOX_KB" 2>/dev/null)
if [[ "$_bt" == *"✅ Recommended: merge it"* && "$_bk" != *"merge it"* ]]; then
  ok_t "I11 the BATCH render of an approval gate KEEPS the Recommended line (verb buttons carry none)"
else
  bad_t "I11 the BATCH render of an approval gate KEEPS the Recommended line (verb buttons carry none)" "markup='$_bk' text: ${_bt:0:300}"
fi

# I8/I9 THE RECOMMENDED LINE, one arm per direction (DIVE-3661 iteration 3).
# The suppression predicate is the markup string itself, so the two gate types
# MUST diverge: a decision's ⭐ first button carries the recommended value
# verbatim (line suppressed — it was the same words twice), while an approval's
# buttons are generic verbs (line kept — it is the recommendation's only copy).
# One-direction coverage is how iteration 2 shipped the duplicate: see
# community/wiki/a-duplication-predicate-must-ask-what-the-other-surface-actually-says.md
eval "_task_owner_channel() { TASK_CH_TOKEN=stub; TASK_CH_ACCESS=/dev/null; TASK_CH_TYPE=claude; TASK_CH_AGENT=t; return 0; }"
CAPTURED=""; CAPTURED_KB=""
_task_need_notify_deliver DIVE-9003 decision "pick the migration path" "A|B" "B" "" "" "" >/dev/null 2>&1
if [[ "$CAPTURED" != *"✅ Recommended:"* && "$CAPTURED_KB" == *"⭐ B"* ]]; then
  ok_t "I8 a decision gate renders the recommended value ONCE — on the ⭐ button, no prose duplicate"
else
  bad_t "I8 a decision gate renders the recommended value ONCE — on the ⭐ button, no prose duplicate" "markup='$CAPTURED_KB' text: ${CAPTURED:0:300}"
fi

CAPTURED=""; CAPTURED_KB=""
_task_need_notify_deliver DIVE-9001 approval "approve the spend" "" "looks right — merge both" "" "" "" >/dev/null 2>&1
if [[ "$CAPTURED" == *"✅ Recommended: looks right — merge both"* && "$CAPTURED_KB" != *"looks right"* ]]; then
  ok_t "I9 an approval gate KEEPS the Recommended line — generic buttons carry no recommendation"
else
  bad_t "I9 an approval gate KEEPS the Recommended line — generic buttons carry no recommendation" "markup='$CAPTURED_KB' text: ${CAPTURED:0:300}"
fi

# A prompt on a channel whose plugin has no inbound handler is a dead affordance
# the human only discovers AFTER typing. This allowlist is NARROWER than the tap
# buttons' (claude|codex|grok|antigravity) because the DIVE-2818 inbound handler
# ships on the CLAUDE plugin and, since DIVE-9627, on telegram-codex only: the
# runtimes do not share a server (the generator builds agy/qwen from
# telegram-grok, and pi/opencode are separate trees again), so each fork is its
# own job.
eval "_task_owner_channel() { TASK_CH_TOKEN=stub; TASK_CH_ACCESS=/dev/null; TASK_CH_TYPE=codex; TASK_CH_AGENT=t; return 0; }"
CAPTURED=""
_task_need_notify_deliver DIVE-9001 approval "approve the spend" "" "" "" "" "" >/dev/null 2>&1
[[ "$CAPTURED" == *"High-stakes"* ]] \
  && ok_t "I4 codex gets the prompt (DIVE-9627: telegram-codex answers a typed reply)" \
  || bad_t "I4 codex gets the prompt (DIVE-9627: telegram-codex answers a typed reply)" "text: ${CAPTURED:0:400}"
for _ct in grok antigravity opencode; do
  eval "_task_owner_channel() { TASK_CH_TOKEN=stub; TASK_CH_ACCESS=/dev/null; TASK_CH_TYPE=$_ct; TASK_CH_AGENT=t; return 0; }"
  CAPTURED=""
  _task_need_notify_deliver DIVE-9001 approval "approve the spend" "" "" "" "" "" >/dev/null 2>&1
  [[ "$CAPTURED" != *"High-stakes"* ]] \
    && ok_t "I4 no prompt on channel type '$_ct' (tap handler yes, inbound handler no)" \
    || bad_t "I4 no prompt on channel type '$_ct' (tap handler yes, inbound handler no)" "text: ${CAPTURED:0:400}"
done

printf '\ngate reply-to-clear unit: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]] || exit 1
