#!/usr/bin/env bash
# DIVE-9563 isolated unit harness for `5dive agent activity <name> [--days=N]`:
# the app's "What {name} did". Every line must come from a record the box
# already keeps — the lifecycle ledger, the telegram msglog, the audit log, the
# browser's approvals dir, usage_collect's per-day turns — so each arm seeds one
# source in a throwaway STATE_DIR / home and reads the line it makes back.
# Run: bash tests/agent_activity_unit.sh (no root, no network).
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src
TMP="$(mktemp -d /tmp/agent-activity-unit.XXXXXX)"
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh cmd_usage.sh cmd_agent_activity.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
STATE_DIR="$TMP"; TASKS_DIR="$STATE_DIR/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"; JSON_MODE=1
export FIVE_BOX_TZ=UTC TZ=UTC
mkdir -p "$TASKS_DIR"
set +e
PASS=0; FAIL=0
t() { if [[ "$2" == "$3" ]]; then PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; else FAIL=$((FAIL+1)); printf 'FAIL - %s\n   want: %s\n   got:  %s\n' "$1" "$2" "$3"; fi; }
tasks_db_init

REGISTRY="$TMP/agents.json"
printf '{"agents":{"ann":{"type":"claude","authProfile":"work"},"bob":{"type":"claude","authProfile":"work"}}}\n' >"$REGISTRY"
export AGENT_HOME_ROOT="$TMP/home"
H="$AGENT_HOME_ROOT/agent-ann"
mkdir -p "$H/.claude/channels/telegram/msglog" "$H/.5dive/browser-approvals"
AUDIT_LOG="$TMP/audit.log"; : >"$AUDIT_LOG"

# DIVE-9590: today's rows sit just BEFORE now, never at a fixed clock time — a
# fixed 08:00-12:00 is in the future (and dropped) every morning before noon.
# Rank k (1..17) lands at NOW-(18-k)*STEP: in order, in the past, and on today's
# UTC date at any time of day (STEP shrinks to fit after midnight; the first and
# last ~40 s of the day are waited out so "today" cannot be empty or roll over).
NOW=$(date -u +%s); S=$(( NOW % 86400 ))
if (( S < 40 )); then sleep $(( 41 - S )); elif (( S > 86400 - 40 )); then sleep $(( 86441 - S )); fi
NOW=$(date -u +%s); S=$(( NOW % 86400 ))
STEP=$(( (S - 5) / 20 )); (( STEP > 600 )) && STEP=600; (( STEP < 1 )) && STEP=1
at_k() { echo $(( NOW - (18 - $1) * STEP )); }
sql_k() { date -u -d "@$(at_k "$1")" '+%F %T'; }
iso_k() { date -u -d "@$(at_k "$1")" "+%FT%T$2"; }
TODAY=$(date -u -d "@$NOW" +%F); Y=$(date -u -d "$TODAY -1 day" +%F); OLD=$(date -u -d "$TODAY -9 days" +%F)
db "INSERT INTO tasks (ident,title,status,assignee) VALUES
  ('T-1','Write the March invoices','done','ann'),
  ('T-2','Answer the support inbox','in_progress','ann'),
  ('T-3','Somebody else''s job','todo','bob');"
ev() { db "INSERT INTO lifecycle_events (ts,kind,ident,actor,idem_key,detail) VALUES ('$1','$2','$3','$4','$RANDOM-$RANDOM-$2-$1','${5:-}');"; }
ev "$Y 09:00:00"     task.started   T-1 ann
ev "$Y 09:15:00"     task.started   T-1 ann        # a re-dispatch: still one "started"
ev "$Y 10:00:00"     task.delivered T-1 ann
ev "$Y 11:00:00"     task.rejected  T-1 quinn "rejected by quinn at iteration 1/2, bounced back to maker ann; prior_result=superseded"
ev "$(sql_k 4)"     task.delivered T-1 ann
ev "$(sql_k 5)"     task.done      T-1 quinn
ev "$(sql_k 6)"     task.started   T-2 ann
ev "$(sql_k 7)"     gate.filed     T-2 ann
ev "$(sql_k 8)"     task.started   T-3 bob        # not ann's
ev "$(sql_k 9)"     task.rejected  T-3 quinn "bounced back to maker bob;"
ev "$OLD 09:00:00"   task.done      T-1 ann        # outside the 7 days

# messages: two to the owner today, one yesterday, one inbound (not counted)
printf '%s\n' \
  "{\"ts\":\"${Y}T12:00:00.000Z\",\"dir\":\"out\",\"text\":\"x\"}" \
  "{\"ts\":\"$(iso_k 1 .000Z)\",\"dir\":\"in\",\"text\":\"x\"}" \
  "{\"ts\":\"$(iso_k 2 .000Z)\",\"dir\":\"out\",\"text\":\"x\"}" \
  "{\"ts\":\"$(iso_k 3 .000Z)\",\"dir\":\"out\",\"text\":\"x\"}" \
  >"$H/.claude/channels/telegram/msglog/1.jsonl"
# audit: two sends to teammates, one failed send, one browser use, bob's use
printf '%s\n' \
  "{\"ts\":\"$(iso_k 10 +00:00)\",\"user\":\"agent-ann\",\"cmd\":\"agent send\",\"result\":\"ok\",\"args\":[\"to=bob\"],\"derived\":\"agent-ann\"}" \
  "{\"ts\":\"$(iso_k 11 +00:00)\",\"user\":\"agent-ann\",\"cmd\":\"agent send\",\"result\":\"ok\",\"args\":[\"to=main\"],\"derived\":\"agent-ann\"}" \
  "{\"ts\":\"$(iso_k 12 +00:00)\",\"user\":\"agent-ann\",\"cmd\":\"agent send\",\"result\":\"error\",\"args\":[\"to=main\"],\"derived\":\"agent-ann\"}" \
  "{\"ts\":\"$(iso_k 13 +00:00)\",\"user\":\"agent-ann\",\"cmd\":\"plugin-verb\",\"result\":\"start\",\"args\":[\"verb=browser\",\"plugin=browser@5dive-browser\"],\"derived\":\"agent-ann\"}" \
  "{\"ts\":\"$(iso_k 14 +00:00)\",\"user\":\"agent-bob\",\"cmd\":\"plugin-verb\",\"result\":\"start\",\"args\":[\"verb=browser\"],\"derived\":\"agent-bob\"}" \
  >>"$AUDIT_LOG"
# browser: one step the policy let through, one Pay ask the owner approved
at=$(at_k 15)
printf '{"at":%s,"seat":"agent-ann","site":"mail.example","class":"send","label":"Send","step":"2"}\n' "$at" >"$H/.5dive/browser-approvals/allowed.jsonl"
printf '{"id":"agent-ann-1","site":"shop.example","class":"pay","label":"Pay","asked_at":%s}\n' "$(at_k 16)" >"$H/.5dive/browser-approvals/agent-ann-1.json"
: >"$H/.5dive/browser-approvals/agent-ann-1.granted"

# usage: ann and bob share the account "work" (7-day figure 30%); ann moved
# 600 of the account's 1000 plan tokens, 400 of them today.
usage_collect() {
  printf '{"agents":[{"name":"ann","account":"work","quota":600,"sevenDayPct":30,"days":{"%s":{"total":40,"quota":400,"turns":4},"%s":{"total":20,"quota":200,"turns":2}}},{"name":"bob","account":"work","quota":400,"sevenDayPct":30,"days":{}}]}\n' "$TODAY" "$Y"
}

A() { ( cmd_agent_activity "$@" ) 2>"$TMP/err"; }
out=$(A ann --json)
d0() { jq -r ".data.days[0] | $1" <<<"$out"; }
d1() { jq -r ".data.days[1] | $1" <<<"$out"; }

t "A1 seven days, newest first" "7|$TODAY|$Y" "$(jq -r '.data.days | "\(length)|\(.[0].date)|\(.[1].date)"' <<<"$out")"
t "A2 today's task lines, newest first" "asked:T-2|started:T-2|accepted:T-1|handed_in:T-1" \
  "$(d0 '[.items[] | select(.task) | "\(.kind):\(.task)"] | join("|")')"
t "A3 yesterday: one started (re-dispatch folded), handed in, sent back" "sent_back:T-1|handed_in:T-1|started:T-1" \
  "$(d1 '[.items[] | select(.task) | "\(.kind):\(.task)"] | join("|")')"
t "A4 a line carries the task's title and local time" "Write the March invoices|$(date -u -d "@$(at_k 5)" +%H:%M)" \
  "$(d0 '.items[] | select(.kind=="accepted") | "\(.title)|\(.at)"')"
t "A5 bob's rows never show on ann's page" "0" "$(jq '[.data.days[].items[] | select(.task=="T-3")] | length' <<<"$out")"
t "A6 an event older than the window is left out" "0" "$(jq '[.data.days[].items[] | select(.kind=="finished")] | length' <<<"$out")"
t "A7 messages to the owner: outbound only, per day" "2|1" \
  "$(jq -r '[.data.days[0,1].items[] | select(.kind=="messaged_owner") | .count] | join("|")' <<<"$out")"
t "A8 messages to teammates: ok sends only, with who" "2|bob,main" \
  "$(d0 '.items[] | select(.kind=="messaged_team") | "\(.count)|\(.to|join(","))"')"
t "A9 browser uses are ann's only" "1" "$(d0 '.items[] | select(.kind=="browser") | .count')"
t "A10 a step the policy let through" "send|Send|mail.example" \
  "$(d0 '.items[] | select(.kind=="browser_step") | "\(.class)|\(.label)|\(.site)"')"
t "A11 a Pay ask, and the owner's yes" "pay|shop.example|true" \
  "$(d0 '.items[] | select(.kind=="browser_ask") | "\(.class)|\(.site)|\(.approved)"')"
# 400 of the account's 1000 tokens x 30% = 12%; 200/1000 x 30 = 6%.
t "A12 cost: share of the weekly limit, split by plan tokens" "120|400|60" \
  "$(jq -r '"\(.data.days[0].cost.weekPct*10|round)|\(.data.days[0].cost.tokens)|\(.data.days[1].cost.weekPct*10|round)"' <<<"$out")"
t "A13 a day with no turns has no cost" "null" "$(jq -r '.data.days[2].cost' <<<"$out")"
t "A14 every source read" "[]|true" "$(jq -c '.data.unread' <<<"$out")|$(jq -r '.data.limitKnown' <<<"$out")"

# DIVE-11766: ~/.5dive is 0700, so a reader with another uid must hear "not read", never a quiet day.
if [[ $EUID -ne 0 ]]; then
  chmod 000 "$H/.5dive"; x=$(A ann --json); chmod 700 "$H/.5dive"
  t "A15 a closed ~/.5dive is named as unread" '["browser"]' "$(jq -c '.data.unread' <<<"$x")"
fi

# No provider figure: tokens, never a guessed percentage.
usage_collect() { printf '{"agents":[{"name":"ann","account":"k","quota":600,"sevenDayPct":null,"days":{"%s":{"total":4,"quota":400,"turns":4}}}]}\n' "$TODAY"; }
out=$(A ann --json)
t "B1 no provider figure: tokens only" "null|400|false" "$(jq -r '"\(.data.days[0].cost.weekPct)|\(.data.days[0].cost.tokens)|\(.data.limitKnown)"' <<<"$out")"

out=$(A ann --days=2 --json); t "B2 --days=2" "2" "$(jq '.data.days | length' <<<"$out")"
A ann --days=9 --json >/dev/null; t "B3 --days past 7 refused" "1" "$([[ $? -ne 0 ]] && echo 1)"
A nobody --json >/dev/null; t "B4 an unknown agent is refused" "1" "$([[ $? -ne 0 ]] && echo 1)"
A agent-ann --json >/dev/null; t "B5 the unix name works too" "0" "$?"
txt=$(JSON_MODE=0; A ann); t "B6 plain output reads as words" "1" "$(grep -c 'sent back to fix: Write the March invoices' <<<"$txt")"

# The per-day buckets usage_collect now carries come from the same turns as
# its totals: run the real collector on a one-turn transcript.
unset -f usage_collect; source "$SRC/cmd_usage.sh"
mkdir -p "$H/.claude/projects/-w"
printf '{"type":"assistant","timestamp":"%s","sessionId":"s1","requestId":"r1","message":{"id":"m1","model":"claude-x","usage":{"input_tokens":1,"output_tokens":2,"cache_creation_input_tokens":3,"cache_read_input_tokens":4}}}\n' "$(iso_k 17 Z)" >"$H/.claude/projects/-w/s1.jsonl"
u=$(USAGE_HOME_ROOT="$AGENT_HOME_ROOT" usage_collect "$(( $(date +%s) - 86400 ))" 2>/dev/null)
t "C1 usage_collect: a day bucket equal to the turn" "10|6|1" \
  "$(jq -r --arg d "$TODAY" '.agents[] | select(.name=="ann") | .days[$d] | "\(.quota)|\(.total)|\(.turns)"' <<<"$u")"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
