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
# DIVE-11285 (once, and named):
#   C1  two passes started together, on a sender that takes a while: one message,
#       one push; the pass that lost the race says skipped:true.
#   C5  the same race where mkdir says yes to a directory that is already there, as
#       uutils' mkdir (Ubuntu 26.04) does to the loser: still one message.
#   C6  a lock that cannot be written (full disk) runs unlocked, never as "held".
#   N3  NEGATIVE CONTROL: the same two passes with the lock off send twice.
#   C2  a choice the owner makes while a pass is sending survives that pass, and
#       so does the pass's own record of what it sent.
#   C3  a lock left by a dead pass does not silence the next one.
#   C4  --dry-run still reports while a pass is running; no lock is left behind.
#   W1  one agent of 16: its name, never "your team", in all three events.
#   W2  every agent on the account: "Your team". W3 two/three: names. W4 more: a count.
#   W5  an unknown total never claims the team; a one-agent box names its agent.
#   W6  _la_accounts counts every agent on the box, with or without an account.
#   W7  the push body carries at most 3 names, the count and the total.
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
fx_accounts() { jq -cn '[{account:"max1", type:"claude", agents:[range(0;28)|"seat\(.)"], total:28}]'; }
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

# The real lock, from the file it lives in (DIVE-10193).
_hb_log() { :; }
eval "$(sed -n '/^_hb_gate_renag_lock_take() {/,/^}/p' src/cmd_heartbeat.sh)"
declare -F _hb_gate_renag_lock_take >/dev/null || bad_ LOCK "_hb_gate_renag_lock_take not found in src/cmd_heartbeat.sh"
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
if ! grep -q '%' "$LOG" && grep -q "until ${want_t}\. 6 tasks are waiting\." "$LOG" && grep -q '^SEND Your team is close to the Claude limit' "$LOG"; then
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
_LA_TOKEN_FILE="$TMP/cd.env" _la_push max1 out "Claude (max1)" "Your team is paused until 14:00 UTC (Claude limit)." 0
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

# ── C1–C6, N3: DIVE-11285 one pass at a time ─────────────────────────────────
load src/lib/limit_alerts.sh
fx_send_slow() { fx_send "$@"; sleep 1; }
race() {  # two passes started together; their answers land in $TMP/p1 and $TMP/p2
  fresh; meter 100 "$R1"; _LA_SEND_CMD=fx_send_slow
  ( limit_alerts_check 0 >"$TMP/p1" 2>/dev/null ) & ( limit_alerts_check 0 >"$TMP/p2" 2>/dev/null ) & wait
  _LA_SEND_CMD=fx_send
}
race
skips=$(cat "$TMP/p1" "$TMP/p2" | jq -s '[.[]|select(.skipped == true)]|length')
[[ "$(cnt SEND)" == 1 && "$(cnt PUSH)" == 1 && "$skips" == 1 ]] \
  && ok_ "C1 two passes at once: 1 message, 1 push, the other pass skipped" || bad_ C1 "skips=$skips $(cat "$LOG")"
mkdir() { command mkdir -p "$@"; }; race; unset -f mkdir
skips=$(cat "$TMP/p1" "$TMP/p2" | jq -s '[.[]|select(.skipped == true)]|length')
[[ "$(cnt SEND)" == 1 && "$(cnt PUSH)" == 1 && "$skips" == 1 ]] \
  && ok_ "C5 a mkdir that tells both passes yes: still 1 message, 1 push, 1 skip" || bad_ C5 "skips=$skips $(cat "$LOG")"
# A dangling link stands in for the full disk (it stops root too): no pid file, and none can be made.
mkdir "$TMP/full.lock"; ln -s "$TMP/nowhere/pid" "$TMP/full.lock/pid"
_hb_gate_renag_lock_take "$TMP/full.lock" t >/dev/null 2>&1; lr=$?; rm -rf "$TMP/full.lock"
[[ "$lr" == 2 ]] && ok_ "C6 a lock that cannot be written runs unlocked, never reads as held" || bad_ C6 "rc=$lr"
fx_nolock() { return 2; }
_LA_LOCK_CMD=fx_nolock; race; _LA_LOCK_CMD=_hb_gate_renag_lock_take
[[ "$(cnt SEND)" == 2 ]] && ok_ "N3 with the lock off the same two passes send twice (C1 is real)" || bad_ N3 "$(cat "$LOG")"

fresh; meter 100 "$R1"; _LA_SEND_CMD=fx_send_slow
( limit_alerts_check 0 >/dev/null 2>&1 ) &
for _ in $(seq 50); do [[ "$(cnt SEND)" == 1 ]] && break; sleep 0.05; done
dry=$(limit_alerts_check 1)
limit_alerts_set max1 back=true out=false >/dev/null
wait; _LA_SEND_CMD=fx_send
[[ "$(jq -c '[.settings.max1.back, .settings.max1.out, (.state.max1.sent.out != null), .state.max1.episode.mid]' "$TMP/store.json")" == '[true,false,true,"100"]' ]] \
  && ok_ "C2 a choice made while a pass is sending is kept, and so is what the pass sent" || bad_ C2 "$(cat "$TMP/store.json")"
left=$(find "$TMP" -maxdepth 1 -name 'store.json*lock' | wc -l)
[[ "$(jq -r '.fired[0].event' <<<"$dry")" == out && "$left" == 0 ]] \
  && ok_ "C4 --dry-run reports during a pass; no lock is left behind" || bad_ C4 "dry=$dry left=$left"

fresh; meter 100 "$R1"; ( : ) & dead=$!; wait "$dead"
mkdir "$TMP/store.json.lock" "$TMP/store.json.write.lock"
printf '%s\n' "$dead" | tee "$TMP/store.json.lock/pid" >"$TMP/store.json.write.lock/pid"
limit_alerts_check 0 >/dev/null 2>&1
[[ "$(cnt SEND)" == 1 && "$(jq -r '.state.max1.sent.out != null' "$TMP/store.json")" == true && ! -e "$TMP/store.json.lock" ]] \
  && ok_ "C3 a dead pass's lock is taken over: the alert goes out and is recorded" || bad_ C3 "$(cat "$LOG")"

# ── W1–W7: DIVE-11285 who is paused ──────────────────────────────────────────
said() {  # <agents-json> <total|null> → what the owner read for waiting, out, back
  fx_accounts() { jq -cn --argjson a "$SAID_A" --argjson t "$SAID_T" '[{account:"codex", type:"codex", agents:$a, total:$t}]'; }
  SAID_A="$1" SAID_T="$2"; fresh
  limit_alerts_set codex waiting=true out=true back=true >/dev/null
  meter 96 "$R1"; limit_alerts_check 0 >/dev/null; meter 100 "$R1"; limit_alerts_check 0 >/dev/null
  meter 100 "$(( NOW - 60 ))"; limit_alerts_check 0 >/dev/null
  grep -E '^(SEND|EDIT)' "$LOG" | sed -E 's/^SEND //; s/^EDIT chat1 [0-9]+ //'
}
w=$(said '["leo"]' 16)
want="Leo is close to the ChatGPT limit, so new work waits until ${want_t}. 6 tasks are waiting.
Leo is paused until ${want_t} (ChatGPT limit). 6 tasks are waiting.
Leo is back at work."
[[ "$w" == "$want" ]] && ! grep -qi 'your team' "$LOG" \
  && ok_ "W1 one agent of 16: Leo, never «your team», for waiting, out and back" || bad_ W1 "$w"
w=$(said '["leo","mia"]' 2)
[[ "$(grep -c '^Your team is ' <<<"$w")" == 3 ]] && ok_ "W2 every agent on the account: «Your team»" || bad_ W2 "$w"
w2=$(said '["mia","leo"]' 16); w3=$(said '["mia","leo","zoe"]' 16)
[[ "$w2" == *"Leo and Mia are back at work." && "$w3" == *"Leo, Mia and Zoe are paused until"* ]] \
  && ok_ "W3 two or three agents: their names" || bad_ W3 "$w2 / $w3"
w=$(said '["a","b","c","d","e","f","g","h","i"]' 16)
[[ "$(grep -c '^9 of your 16 agents are ' <<<"$w")" == 3 ]] && ok_ "W4 many: 9 of your 16 agents" || bad_ W4 "$w"
w=$(said '["a","b","c","d"]' null); w1=$(said '["leo"]' 1)
[[ "$w" == "4 of your agents are"* && "$w1" == "Leo is"* && "$w$w1" != *"our team"* ]] \
  && ok_ "W5 unknown total never claims the team; a one-agent box names it" || bad_ W5 "$w / $w1"
registry_read() { printf '{"agents":{"leo":{"type":"codex","authProfile":"codex"},"dev":{"type":"claude","authProfile":"mp"},"bare":{"type":"claude"}}}'; }
[[ "$(_la_accounts | jq -c 'map([.account,.agents,.total])')" == '[["codex",["leo"],3],["mp",["dev"],3]]' ]] \
  && ok_ "W6 the total counts every agent on the box" || bad_ W6 "$(_la_accounts)"
unset -f registry_read
curl() { printf '%s\n' "$@" >"$TMP/curl"; cat >/dev/null; }
_LA_TOKEN_FILE="$TMP/cd.env" _la_push mp out "Claude (mp)" "x" 1 "$R1" '["d","c","b","a"]' 16 >/dev/null; b=$(grep '^{' "$TMP/curl")
unset -f curl
[[ "$(jq -c '[.agents,.agentCount,.agentTotal]' <<<"$b")" == '[["a","b","c"],4,16]' ]] \
  && ok_ "W7 push body: 3 names at most, the count and the total" || bad_ W7 "$b"

printf '\n%d pass, %d fail\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
