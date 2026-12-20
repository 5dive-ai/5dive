#!/usr/bin/env bash
# DIVE-9778 unit: limit alerts — one quiet, self-updating heads-up per subscription.
#
# Fixture: ONE subscription (max1) with 28 seats on it, meter driven through
# 96% → 100% → reset → next window. Asserted:
#   L1  waiting fires once: 1 Telegram message, 1 push — for 28 seats.
#   L2  the same reading again (a second crossing in the same window) sends nothing.
#   L3  running out EDITS that same message (no new one); push again under the same tag.
#   L4  the reset EDITS it to "back"; exactly 1 message was ever sent for the pause.
#   L5  plain words: no percentage, reset time and waiting-task count named.
#   L6  defaults (only «runs out»): 96% sends nothing, 100% sends one, reset sends nothing.
#   L7  the next window is a NEW pause: one new message.
#   L8  the push body: tag limit-<account>, hasChat flag, to /server/push/limit.
#   L9  --dry-run reports the alert but neither sends nor saves.
#   N1  NEGATIVE CONTROL: with the window dedupe removed from a copy of the lib,
#       L2's repeat reading fires again — so L2 is testing the dedupe.
# DIVE-9894 (a partner's box: the cabinet speaks, the box's English line stays home):
#   S1  {skipChat:true} in the push answer: no Telegram send or edit for the whole
#       pause, and the episode keeps no chat/mid.
#   S2  no answer, an error answer, or skipChat:false is today's path (one message).
#   S3  every push carries the window's reset (epoch s); `back` carries the closed one's.
#   S4  the push body: canSkipChat:true, resetAt a number only when given and numeric.
#   N2  NEGATIVE CONTROL: with the skipChat check removed, S1's box sends its line.
# Run: bash tests/limit_alerts_unit.sh (no root, no network).
set -uo pipefail
# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.."
TMP="$(mktemp -d "${TMPDIR:-/tmp}/limit-alerts.XXXXXX")"
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
PASS=0; FAIL=0
ok_(){ PASS=$((PASS+1)); printf 'ok   %s\n' "$1"; }
bad_(){ FAIL=$((FAIL+1)); printf 'FAIL %s — %s\n' "$1" "${2:-}"; }

LOG="$TMP/log"
fx_accounts() { jq -cn '[{account:"max1", type:"claude", agents:[range(0;28)|"seat\(.)"]}]'; }
fx_reading()  { cat "$TMP/reading"; }
fx_chan()     { return 0; }
fx_send()     { local n; n=$(( $(grep -c '^SEND' "$LOG" 2>/dev/null) + 100 )); printf 'SEND %s\n' "$1" >>"$LOG"; printf 'chat1 %s' "$n"; }
fx_edit()     { printf 'EDIT %s %s %s\n' "$1" "$2" "$3" >>"$LOG"; return 0; }
fx_push()     { printf 'PUSH %s %s haschat=%s reset=%s\n' "$1" "$2" "$5" "${6:-}" >>"$LOG"; [[ -s "$TMP/answer" ]] && cat "$TMP/answer"; return 0; }
fx_waiting()  { echo 6; }
_pace_floors_load() { _PACE_FLOOR_5H=95; _PACE_FLOOR_7D_HARD=95; _PACE_5H_OFF=0; _PACE_WEEK_OFF=0; }

load() {  # <lib-file>
  export LIMIT_ALERTS_FILE="$TMP/store.json"
  _LA_ACCOUNTS_CMD=fx_accounts _LA_READING_CMD=fx_reading _LA_CHANNEL_CMD=fx_chan
  _LA_SEND_CMD=fx_send _LA_EDIT_CMD=fx_edit _LA_PUSH_CMD=fx_push _LA_WAITING_CMD=fx_waiting
  # shellcheck disable=SC1090
  source "$1"
  _LA_ACCOUNTS_CMD=fx_accounts _LA_READING_CMD=fx_reading _LA_CHANNEL_CMD=fx_chan
  _LA_SEND_CMD=fx_send _LA_EDIT_CMD=fx_edit _LA_PUSH_CMD=fx_push _LA_WAITING_CMD=fx_waiting
}
NOW=$(date +%s); R1=$(( (NOW / 600 + 12) * 600 )); R2=$(( R1 + 18000 ))
meter() { jq -cn --argjson p "$1" --argjson r "$2" --argjson a "$NOW" \
  '{asOf:$a, fiveHourPct:$p, fiveResetsAt:$r, sevenDayPct:40, sevenResetsAt:($a+86400*3)}' >"$TMP/reading"; }
fresh() { rm -f "$TMP/store.json" "$LOG" "$TMP/answer"; : >"$LOG"; }
cnt() { grep -c "^$1" "$LOG" 2>/dev/null || true; }

source src/lib/box_token.sh   # DIVE-11001: _la_push reads the key through _box_api_key_for
load src/lib/limit_alerts.sh

# ── L1–L5: all three events on ────────────────────────────────────────────────
fresh
limit_alerts_set max1 waiting=true out=true back=true >/dev/null
meter 96 "$R1"; o1=$(limit_alerts_check 0)
[[ "$(cnt SEND)" == 1 && "$(cnt PUSH)" == 1 && "$(jq -r '.fired|map(.event)|join(",")' <<<"$o1")" == waiting ]] \
  && ok_ "L1 waiting: 1 message + 1 push for 28 seats" || bad_ L1 "$(cat "$LOG"; echo "$o1")"
meter 97 "$R1"; o2=$(limit_alerts_check 0)
[[ "$(cnt SEND)" == 1 && "$(cnt PUSH)" == 1 && "$(jq -r '.fired|length' <<<"$o2")" == 0 ]] \
  && ok_ "L2 second crossing in the same window sends nothing" || bad_ L2 "$(cat "$LOG")"
meter 100 "$R1"; limit_alerts_check 0 >/dev/null; limit_alerts_check 0 >/dev/null
[[ "$(cnt SEND)" == 1 && "$(cnt EDIT)" == 1 && "$(grep -c '^EDIT chat1 100 .*paused until' "$LOG")" == 1 && "$(cnt PUSH)" == 2 ]] \
  && ok_ "L3 ran out: the same message is edited, push again, once" || bad_ L3 "$(cat "$LOG")"
meter 100 "$(( NOW - 60 ))"; limit_alerts_check 0 >/dev/null; limit_alerts_check 0 >/dev/null
[[ "$(cnt SEND)" == 1 && "$(cnt EDIT)" == 2 && "$(grep -c '^EDIT chat1 100 .*back at work' "$LOG")" == 1 && "$(cnt PUSH)" == 3 ]] \
  && ok_ "L4 back: edits the same message; 1 message for the whole pause" || bad_ L4 "$(cat "$LOG")"
want_t=$(TZ=UTC date -d "@$R1" '+%H:%M UTC')
if ! grep -q '%' "$LOG" && grep -q "until ${want_t}\. 6 tasks are waiting\." "$LOG" && grep -q '^SEND Claude (max1): ' "$LOG"; then
  ok_ "L5 plain words: no percentage, reset time and 6 waiting tasks named"
else bad_ L5 "$(cat "$LOG")"; fi

# ── L6/L7: shipped defaults (only «runs out») ─────────────────────────────────
fresh
meter 96 "$R1"; limit_alerts_check 0 >/dev/null; a=$(cnt SEND)
meter 100 "$R1"; limit_alerts_check 0 >/dev/null; b=$(cnt SEND)
meter 100 "$(( NOW - 60 ))"; limit_alerts_check 0 >/dev/null; c=$(( $(cnt SEND) + $(cnt EDIT) ))
[[ "$a" == 0 && "$b" == 1 && "$c" == 1 ]] && ok_ "L6 defaults: only «runs out» speaks (0/1/0)" || bad_ L6 "a=$a b=$b c=$c $(cat "$LOG")"
meter 100 "$R2"; limit_alerts_check 0 >/dev/null
[[ "$(cnt SEND)" == 2 && "$(cnt EDIT)" == 0 ]] && ok_ "L7 next window is a new pause: one new message" || bad_ L7 "$(cat "$LOG")"

# ── L8: the push body ─────────────────────────────────────────────────────────
printf 'CONNECTORD_TOKEN=tok-9778\n' >"$TMP/cd.env"
curl() { printf '%s\n' "$@" >"$TMP/curl"; cat >"$TMP/curl.stdin"; }
_LA_TOKEN_FILE="$TMP/cd.env" _la_push max1 out "Claude (max1)" "your team is paused until 14:00 UTC." 0
body=$(grep '^{' "$TMP/curl")
if grep -q '/server/push/limit$' "$TMP/curl" && [[ "$(cat "$TMP/curl.stdin")" == "Authorization: Bearer tok-9778" ]] \
   && [[ "$(jq -r '[.tag,.event,.hasChat,.title]|map(tostring)|join("|")' <<<"$body")" == "limit-max1|out|false|Claude (max1)" ]]; then
  ok_ "L8 push: one tag per subscription, hasChat flag, /server/push/limit"
else bad_ L8 "$(cat "$TMP/curl")"; fi
# L8s (DIVE-10951): the box token rides curl's stdin (-H @-), never its argv.
if ! grep -q 'tok-9778' "$TMP/curl" && grep -qx -- '@-' "$TMP/curl"; then
  ok_ "L8s push: the box token is on curl's stdin, never in its argv"
else bad_ L8s "$(cat "$TMP/curl")"; fi
unset -f curl

# ── L9: dry-run ───────────────────────────────────────────────────────────────
fresh; meter 100 "$R1"; o=$(limit_alerts_check 1)
[[ "$(jq -r '.fired[0].event' <<<"$o")" == out && "$(cnt SEND)" == 0 && ! -e "$TMP/store.json" ]] \
  && ok_ "L9 --dry-run reports, sends nothing, saves nothing" || bad_ L9 "$o"

# ── N1: negative control ──────────────────────────────────────────────────────
sed 's/if \$sent\[\$d.level\] == \$key or/if false and/' src/lib/limit_alerts.sh >"$TMP/mut.sh"
if cmp -s "$TMP/mut.sh" src/lib/limit_alerts.sh; then bad_ N1 "mutation did not apply"
else
  load "$TMP/mut.sh"; fresh
  limit_alerts_set max1 waiting=true >/dev/null
  meter 96 "$R1"; limit_alerts_check 0 >/dev/null; meter 97 "$R1"; limit_alerts_check 0 >/dev/null
  (( $(cnt PUSH) >= 2 )) && ok_ "N1 without the window dedupe the repeat reading fires again (L2 is real)" \
    || bad_ N1 "mutant stayed quiet: $(cat "$LOG")"
fi

# ── S1–S4, N2: DIVE-9894 skipChat + resetAt ──────────────────────────────────
pause() {  # waiting → out → back with all three on; the log is what the box did
  fresh; printf '%s' "${1:-}" >"$TMP/answer"
  limit_alerts_set max1 waiting=true out=true back=true >/dev/null
  meter 96 "$R1"; limit_alerts_check 0 >/dev/null
  ep_mid=$(jq -r '.state.max1.episode.mid // "none"' "$TMP/store.json")
  meter 100 "$R1"; limit_alerts_check 0 >/dev/null
  meter 100 "$(( NOW - 60 ))"; limit_alerts_check 0 >/dev/null
}
load src/lib/limit_alerts.sh
pause '{"ok":true,"sent":0,"email":"partner-sent","skipChat":true}'
[[ "$(cnt PUSH)" == 3 && "$(cnt SEND)" == 0 && "$(cnt EDIT)" == 0 && "$ep_mid" == none ]] \
  && ok_ "S1 skipChat: 3 pushes, no Telegram send or edit, the episode keeps no message" \
  || bad_ S1 "mid=$ep_mid $(cat "$LOG")"
s2=""
for a in "" 'curl: (28) Operation timed out' '{"error":"invalid body"}' '{"ok":true,"sent":1,"email":"pushed","skipChat":false}'; do
  pause "$a"
  [[ "$(cnt SEND)" == 1 && "$(cnt EDIT)" == 2 && "$ep_mid" == 100 ]] || s2+=" [${a:-none}] $(tr '\n' ';' <"$LOG")"
done
[[ -z "$s2" ]] && ok_ "S2 no answer, an error, or skipChat:false: today's path (1 message, 2 edits)" || bad_ S2 "$s2"
pause ""
[[ "$(grep -c "^PUSH max1 waiting haschat=1 reset=$R1\$" "$LOG")" == 1 && "$(grep -c "^PUSH max1 out haschat=1 reset=$R1\$" "$LOG")" == 1 \
   && "$(grep -c "^PUSH max1 back haschat=1 reset=$R1\$" "$LOG")" == 1 ]] \
  && ok_ "S3 every push carries the window's reset; back carries the closed one's" || bad_ S3 "R1=$R1 $(cat "$LOG")"
curl() { printf '%s\n' "$@" >"$TMP/curl"; printf '{"ok":true,"skipChat":true}'; }
a1=$(_LA_TOKEN_FILE="$TMP/cd.env" _la_push max1 out "Claude (max1)" "paused." 1 "$R1"); b1=$(grep '^{' "$TMP/curl")
_LA_TOKEN_FILE="$TMP/cd.env" _la_push max1 out "Claude (max1)" "paused." 1 >/dev/null; b2=$(grep '^{' "$TMP/curl")
_LA_TOKEN_FILE="$TMP/cd.env" _la_push max1 out "Claude (max1)" "paused." 1 "soon" >/dev/null; b3=$(grep '^{' "$TMP/curl")
unset -f curl
if [[ "$(jq -c '[.resetAt, .canSkipChat, .hasChat]' <<<"$b1")" == "[$R1,true,true]" \
   && "$(jq -c '[has("resetAt"), .canSkipChat]' <<<"$b2")" == '[false,true]' \
   && "$(jq -c 'has("resetAt")' <<<"$b3")" == false && "$(jq -r '.skipChat' <<<"$a1")" == true ]]; then
  ok_ "S4 push body: canSkipChat, resetAt a number only when given; the answer is printed"
else bad_ S4 "b1=$b1 b2=$b2 b3=$b3 a1=$a1"; fi
sed 's/if jq -e .\.skipChat == true. <<<"\$ans"/if false/' src/lib/limit_alerts.sh >"$TMP/mut2.sh"
if cmp -s "$TMP/mut2.sh" src/lib/limit_alerts.sh; then bad_ N2 "mutation did not apply"
else
  load "$TMP/mut2.sh"; pause '{"ok":true,"skipChat":true}'
  (( $(cnt SEND) >= 1 )) && ok_ "N2 without the skipChat check the partner box sends its English line (S1 is real)" \
    || bad_ N2 "mutant stayed quiet: $(cat "$LOG")"
fi

printf '\n%d pass, %d fail\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
