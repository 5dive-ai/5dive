#!/usr/bin/env bash
# DIVE-11963 — an owner who only uses Telegram gets the messages and the buttons of an
# agent that has no bot (Root), on the lead's bot.
#
# Every server is linked to the 5dive app, so `agent send owner` put the message in the
# app chat and called it sent; an owner who never opens the app read nothing. Real
# route, real registry, real send path up to the Bot API seam (_mirror_send).
#
# Arms: (a) own bot: unchanged; (b) no bot, owner paired to the lead: text, file and
# button in Telegram, and the agent and the lead are told; (c) several owners: only this
# agent's; (d) no Telegram anywhere: the app only; (e) an owner who uses the app gets no
# second copy; (h) DIVE-11979: a fresh server has no org chart: the one bot that reaches
# the owner; (i) a request whose card no Telegram got is sent when asked for again, and
# the answer says where a card went, not where one would go now; (f) MUTANTS: without the climb (b) and (c) go red, without the
# last-seen check (e) does.
#
# Run: bash tests/owner_note_via_lead_unit.sh (no root, no network).
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
unset SUDO_USER SUDO_UID SUDO_GID SUDO_COMMAND TELEGRAM_BOT_TOKEN FIVEDIVE_NOTIFY_DRYRUN
SRC=src
TMP="$(mktemp -d /tmp/owner-note-lead.XXXXXX)"
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh lib/local_only.sh \
         lib/tasks_db.sh lib/actor.sh cmd_agent_runtime.sh \
         task/routing.sh task/notify.sh task/inbox.sh cmd_task.sh cmd_dashboard_relay.sh lib/box_token.sh \
         cmd_people.sh cmd_agent_create.sh cmd_owner_ask.sh cmd_guard.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f" 2>/dev/null || source "$SRC/$f"
done
set +e
JSON_MODE=0
STATE_DIR="$TMP"; TASKS_DIR="$TMP/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"
export FIVEDIVE_CONNECTORD_ENV="$TMP/connectord.env" FIVEDIVE_CHAT_ONLY_MARK="$TMP/chat-only"
export FIVE_LOCAL_ONLY_FILE="$TMP/local-only" FIVEDIVE_PROD_TASKS_DB="$TASKS_DB"
mkdir -p "$TASKS_DIR"; tasks_db_init; _tasks_db_migrate

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

OWNER=1111111111 OTHERMAN=2222222222
SENDS="$TMP/sends.jsonl" FILES="$TMP/files.jsonl" RUNLOG="$TMP/run.log" APPLOG="$TMP/app.log"
CONNECTORS_DIR="$TMP/connectors"; mkdir -p "$CONNECTORS_DIR"
# --- seams: the Bot API, the app, systemd, the CLI that tells a seat
_tg_access_state_dir() { printf '%s/chan/%s/%s' "$TMP" "$1" "$2"; }
_mirror_send() { jq -cn --arg tok "$1" --arg chat "$2" --arg text "$4" --arg mk "${5:-}" '{tok:$tok, chat:$chat, text:$text, markup:$mk}' >> "$SENDS"; printf '%s' '{"ok":true,"result":{"message_id":77}}'; }
_mirror_log_button_reject() { :; }; _mirror_follow_migration() { :; }
_dash_relay_curl() { printf '%s %s\n' "$1" "$2" >> "$APPLOG"; printf '%s' "$APP_ANSWER" > "$4"; printf '%s' "$APP_CODE"; }
_owner_ask_bot_up() { [[ " ${BOTS_DOWN:-} " != *" $1 "* ]]; }
_owner_ask_run() { shift; printf '%s\n' "$*" >> "$RUNLOG"; }
_owner_note_post_file_real=$(declare -f _owner_note_post_file)
_owner_note_post_file() { jq -cn --arg tok "$1" --arg chat "$2" --arg re "$4" --arg name "$6" --rawfile body "$5" '{tok:$tok, chat:$chat, reply:$re, name:$name, body:$body}' >> "$FILES"; return "${FILE_RC:-0}"; }
_gate_is_root() { return 0; }; audit_log() { :; }
registry_read() { printf '{"agents":{"root":{"channels":"dashboard"}}}'; }
sudo() { return 1; }; systemctl() { return 1; }

bot() { # <agent> <allowFrom json>
  mkdir -p "$TMP/chan/agent-$1/claude"
  printf 'TELEGRAM_BOT_TOKEN=9:%s\n' "$1" > "$CONNECTORS_DIR/telegram-$1.env"
  printf '{"allowFrom":%s,"groups":{}}\n' "$2" > "$TMP/chan/agent-$1/claude/access.json"
}
nobot() { rm -rf "$TMP/chan/agent-$1" "$CONNECTORS_DIR/telegram-$1.env"; }
ago() { date -u -d "@$(( $(date +%s) - $1 ))" +%Y-%m-%dT%H:%M:%S.000Z; }
app_on() { # <seconds since the owner used the app | none>
  printf 'CONNECTORD_TOKEN=tok-fixture\n' > "$FIVEDIVE_CONNECTORD_ENV"
  APP_CODE=200 APP_ANSWER='{"ok":true,"id":5,"conversation":7,"owner_active_at":null}'
  [[ "$1" == none ]] || APP_ANSWER=$(jq -cn --arg a "$(ago "$1")" '{ok:true, id:5, conversation:7, owner_active_at:$a}')
}
fresh() { : > "$SENDS"; : > "$FILES"; : > "$RUNLOG"; : > "$APPLOG"; }
note() { fresh; OUT=$(_owner_note_send root "$1" 2>&1); RC=$?; settle; }
settle() { local _; for _ in 1 2 3 4 5; do [[ -s "$RUNLOG" ]] && break; sleep 0.05; done; }
chats() { jq -sr 'map(.chat)|join(",")' "$SENDS"; }
toks() { jq -sr 'map(.tok)|unique|join(",")' "$SENDS"; }
text() { jq -sr '.[-1].text // ""' "$SENDS"; }
DAY=86400
db "INSERT INTO agents_org (name, reports_to) VALUES ('root','main'),('main',NULL);"

echo "# (a) its own bot: as before"
bot root "[\"$OWNER\"]"; bot main "[\"$OWNER\"]"; app_on none
note "The backups run."
[[ "$OUT" == *"in your 5dive app chat"* && ! -s "$SENDS" ]] && ok_t "a1 own bot, app linked: the app takes it, nothing else goes out" || bad_t "a1" "$OUT $(cat "$SENDS")"
rm -f "$FIVEDIVE_CONNECTORD_ENV"; note "The backups run."
[[ "$OUT" == "OK — sent to the owner on Telegram" && "$(toks)" == 9:root && "$(text)" == "💬 root: The backups run." && ! -s "$RUNLOG" ]] \
  && ok_t "a2 own bot, no app: on its own bot, nobody else is told" || bad_t "a2" "$OUT $(cat "$SENDS" "$RUNLOG")"
nobot root

echo "# (b) no bot, the owner is on Telegram with the lead"
app_on $((9 * DAY)); note "SSH takes passwords. I can turn that off."
[[ "$(chats)" == "$OWNER" && "$(toks)" == 9:main && "$(text)" == "💬 Root: SSH takes passwords. I can turn that off." && -s "$APPLOG" ]] \
  && ok_t "b1 it reaches them on the lead's bot, under Root's name" || bad_t "b1" "$OUT $(cat "$SENDS")"
[[ "$OUT" == *"in their Telegram, from main's bot"*"Do not send them to the app"* && ! -s "$FILES" ]] \
  && ok_t "b2 the agent is told where it landed; a short message has no file" || bad_t "b2" "$OUT"
grep -q '^agent send main --from=root --message=.*«SSH takes passwords\. I can turn that off\.».*5dive agent send root ' "$RUNLOG" && [[ $(wc -l < "$RUNLOG") == 1 ]] \
  && ok_t "b3 the lead is told once who wrote and how the owner's answer gets back" || bad_t "b3" "$(cat "$RUNLOG")"
LONG="Two holes on this server, one is urgent."$'\n\n'"$(printf 'line %s of the report\n' $(seq 1 200))"
note "$LONG"
[[ "$(text)" == "💬 Root: Two holes on this server, one is urgent."$'\n\n'"The full report is in the file below." \
   && "$(jq -r .body "$FILES")" == "$LONG" && "$(jq -r '.tok+" "+.chat+" "+.reply' "$FILES")" == "9:main $OWNER 77" && "$(jq -r .name "$FILES")" =~ ^root-[0-9-]+\.txt$ ]] \
  && ok_t "b4 a long report: the finding in the message, every word in the file under it" || bad_t "b4" "$OUT $(text | head -c 300) $(head -c 300 "$FILES")"
FILE_RC=1; note "$LONG"; FILE_RC=0
[[ "$OUT" == *"full report did NOT attach"* ]] && ok_t "b5 a file that did not go is said, not hidden" || bad_t "b5" "$OUT"
app_on none; note "It holds."
[[ "$(chats)" == "$OWNER" ]] && ok_t "b6 the app cannot say when they were last there: Telegram gets it too" || bad_t "b6" "$OUT"
APP_CODE=502; note "It holds."
[[ "$(chats)" == "$OWNER" && "$OUT" == *"in their Telegram, from main's bot." ]] && ok_t "b7 the app down: Telegram, and no word of an app copy" || bad_t "b7" "$OUT"
BOTS_DOWN=main; app_on $((9 * DAY)); note "It holds."; BOTS_DOWN=""
[[ "$(chats)" == "$OWNER" ]] && ok_t "b8 the lead is stopped: the owner still gets it" || bad_t "b8" "$OUT"
fix() { fresh; OUT=$(_guard_run root fix ip "$1" --why="guessing passwords" 2>&1); RC=$?; settle; }
fix 198.51.100.7
[[ "$(chats)" == "$OWNER" && "$(toks)" == 9:main && "$(jq -r '.markup|fromjson|.inline_keyboard[0][0].callback_data' "$SENDS")" == gfx:*:* && "$OUT" == *"in their Telegram, from main's bot"* ]] \
  && ok_t "b9 the Apply button goes out on the lead's bot, and the agent is told so" || bad_t "b9" "rc=$RC $OUT $(cat "$SENDS")"
fix 198.51.100.7
[[ ! -s "$SENDS" && "$OUT" == *"already waiting"*"from main's bot"* ]] && ok_t "b10 asked again: the same place, no second button" || bad_t "b10" "$OUT"
printf 'TELEGRAM_SEND_ONLY=1\n' >> "$CONNECTORS_DIR/telegram-main.env"; fix 198.51.100.8
[[ ! -s "$SENDS" && "$OUT" != *Telegram.* ]] && ok_t "b11 a send-only bot's listener cannot carry the tap: no dead button" || bad_t "b11" "$OUT $(cat "$SENDS")"
bot main "[\"$OWNER\"]"
[[ "$(_guard_answer_words root)" == *"5dive agent send owner"* ]] && ok_t "b12 after the tap it is told to say whether it holds" || bad_t "b12"

echo "# (c) several owners on one server"
# Two teams: root's lead is boss2. main's bot is paired with someone else only, boss2's with both.
db "INSERT INTO agents_org (name, reports_to) VALUES ('boss2',NULL); UPDATE agents_org SET reports_to='main' WHERE name='root'; UPDATE agents_org SET reports_to='boss2' WHERE name='main';"
db "INSERT INTO humans (id, display_name, telegram_id) VALUES ('h-own','Own','$OWNER'), ('h-oth','Oth','$OTHERMAN');
    INSERT INTO human_agents (human_id, agent) VALUES ('h-own','root'),('h-oth','main'),('h-oth','boss2');"
bot main "[\"$OTHERMAN\"]"; bot boss2 "[\"$OTHERMAN\",\"$OWNER\"]"
app_on $((9 * DAY)); note "SSH takes passwords."
[[ "$(chats)" == "$OWNER" && "$(toks)" == 9:boss2 ]] && ok_t "c1 only this agent's owner gets the message" || bad_t "c1" "$OUT $(cat "$SENDS")"
fix 198.51.100.9
[[ "$(chats)" == "$OWNER" && "$(toks)" == 9:boss2 ]] && ok_t "c2 only this agent's owner gets the button" || bad_t "c2" "$OUT $(cat "$SENDS")"
app_on 3600; note "SSH takes passwords."
[[ "$(chats)" == "$OWNER" ]] && ok_t "c3 the account holder being in the app says nothing about this owner" || bad_t "c3" "$OUT"
db "UPDATE humans SET role='owner' WHERE id='h-own';"; note "SSH takes passwords."
[[ ! -s "$SENDS" ]] && ok_t "c4 ...unless this owner is the one named owner" || bad_t "c4" "$(cat "$SENDS")"
bot boss2 "[\"$OTHERMAN\"]"; app_on $((9 * DAY)); note "SSH takes passwords."; N="$OUT"; fix 198.51.100.10
[[ ! -s "$SENDS" && "$N" == *"in your 5dive app chat"* && "$OUT" != *Telegram.* ]] && ok_t "c5 no bot reaches them: nobody else gets either" || bad_t "c5" "$N / $OUT $(cat "$SENDS")"
db "DELETE FROM human_agents; DELETE FROM humans; DELETE FROM agents_org WHERE name='boss2'; UPDATE agents_org SET reports_to=NULL WHERE name='main';"; nobot boss2

echo "# (d) no Telegram anywhere"
nobot main; app_on $((9 * DAY)); note "It holds."
[[ "$OUT" == "OK — sent to the owner in your 5dive app chat" && ! -s "$SENDS" && ! -s "$RUNLOG" ]] && ok_t "d1 the app only, as today" || bad_t "d1" "$OUT"
bot main "[\"$OWNER\"]"; touch "$FIVE_LOCAL_ONLY_FILE"; note "It holds."; rm -f "$FIVE_LOCAL_ONLY_FILE"
[[ ! -s "$SENDS" && ! -s "$RUNLOG" ]] && ok_t "d2 a local-only box: nothing goes to Telegram" || bad_t "d2" "$OUT"

echo "# (e) an owner who uses the app"
app_on 3600; note "It holds."
[[ "$OUT" == "OK — sent to the owner in your 5dive app chat" && ! -s "$SENDS" && ! -s "$RUNLOG" ]] && ok_t "e1 in the app an hour ago: no second copy" || bad_t "e1" "$OUT $(cat "$SENDS")"
app_on $((3 * DAY - 600)); note "It holds."; A=$(chats); app_on $((3 * DAY + 600)); note "It holds."
[[ -z "$A" && "$(chats)" == "$OWNER" ]] && ok_t "e2 the line is three days" || bad_t "e2" "before=$A after=$(chats)"
fresh; OUT=$(_owner_note_send root "waiting for your OK" chat-only 2>&1); settle
[[ ! -s "$SENDS" && "$OUT" == *"app chat"* ]] && ok_t "e3 a browser ask's app note stays where it was" || bad_t "e3" "$OUT"

echo "# (h) DIVE-11979: no org chart, as the app leaves a fresh server"
db "DELETE FROM agents_org; DELETE FROM guard_requests;"; app_on $((9 * DAY)); note "SSH takes passwords."
[[ "$(chats)" == "$OWNER" && "$(toks)" == 9:main && "$OUT" == *"from main's bot"* ]] && ok_t "h1 empty chart, one other bot paired to the owner: the message goes out on it" || bad_t "h1" "$OUT $(cat "$SENDS")"
fix 198.51.100.20
[[ "$(chats)" == "$OWNER" && "$(toks)" == 9:main && "$(jq -r '.markup|fromjson|.inline_keyboard[0][0].callback_data' "$SENDS")" == gfx:*:* ]] && ok_t "h2 ...and so does the Apply button" || bad_t "h2" "$OUT $(cat "$SENDS")"
db "INSERT INTO agents_org (name, reports_to) VALUES ('root',NULL);"; note "SSH takes passwords."; db "DELETE FROM agents_org;"
[[ "$(chats)" == "$OWNER" ]] && ok_t "h3 a chart that names only Root is no chart either" || bad_t "h3" "$OUT"
bot shop "[\"$OTHERMAN\"]"; note "SSH takes passwords."; N="$OUT"; fix 198.51.100.21
[[ ! -s "$SENDS" && "$N" == *"in your 5dive app chat"* && "$OUT" != *Telegram.* ]] && ok_t "h4 two bots with somebody paired: not guessed, nothing goes out" || bad_t "h4" "$N / $OUT $(cat "$SENDS")"
db "INSERT INTO humans (id, display_name, telegram_id) VALUES ('h-own','Own','$OWNER'), ('h-oth','Oth','$OTHERMAN'); INSERT INTO human_agents (human_id, agent) VALUES ('h-own','root'),('h-oth','shop');"
note "SSH takes passwords."
[[ "$(chats)" == "$OWNER" && "$(toks)" == 9:main ]] && ok_t "h5 ...unless the people on record say which one reaches Root's owner" || bad_t "h5" "$OUT $(cat "$SENDS")"
db "DELETE FROM human_agents; DELETE FROM humans;"; nobot shop
db "INSERT INTO agents_org (name, reports_to) VALUES ('main',NULL),('shop',NULL);"; note "SSH takes passwords."; db "DELETE FROM agents_org;"
[[ ! -s "$SENDS" ]] && ok_t "h6 a chart with other people in it that does not lead from Root: no guess" || bad_t "h6" "$OUT $(cat "$SENDS")"

bot main "[\"$OWNER\",\"$OTHERMAN\"]"; note "SSH takes passwords."; bot main "[\"$OWNER\"]"
[[ ! -s "$SENDS" ]] && ok_t "h7 one bot, two people paired, nobody on record: not sent to both" || bad_t "h7" "$OUT $(cat "$SENDS")"
( _owner_ask_bot_relays() { return 0; }; _owner_ask_route_up root ask ) && bad_t "h8 a browser ask took the fallback" || ok_t "h8 a browser ask keeps its own rule"

echo "# (i) DIVE-11979: a waiting button says where it went, and goes out if it never did"
hash_of() { db "SELECT nonce_hash FROM guard_requests WHERE target='$1' AND status='pending';"; }
nonce_sent() { jq -r '.markup|fromjson|.inline_keyboard[0][0].callback_data' "$SENDS" | cut -d: -f3; }
db "DELETE FROM guard_requests;"; nobot main; fix 198.51.100.30
[[ ! -s "$SENDS" && "$OUT" == *"in your chat in the 5dive app."* && "$OUT" != *"in their Telegram"* ]] && ok_t "i1 no bot yet: the button is in the app only, and that is what Root is told" || bad_t "i1" "$OUT"
bot main "[\"$OWNER\"]"; H0=$(hash_of 198.51.100.30); eval "$(declare -f _mirror_send | sed '1s/_mirror_send/_mirror_send_real/')"
_mirror_send() { printf '{"ok":false}'; return 1; }; fix 198.51.100.30; _mirror_send() { _mirror_send_real "$@"; }
[[ "$(hash_of 198.51.100.30)" == "$H0" && "$OUT" == *"already waiting"* && "$OUT" != *"in their Telegram"* ]] && ok_t "i2 a send that fails is not claimed, and the first button's proof stands" || bad_t "i2" "$OUT"
fix 198.51.100.30
[[ "$(chats)" == "$OWNER" && "$(jq -r .text "$SENDS")" == *"Root"*"found: guessing passwords."* && "$OUT" == *"sent there just now"*"in their Telegram, from main's bot"* \
   && "$(_human_nonce_sha "$(nonce_sent)")" == "$(hash_of 198.51.100.30)" ]] && ok_t "i3 the lead is there now: asked again, the button goes out with a proof that works" || bad_t "i3" "$OUT $(cat "$SENDS")"
fix 198.51.100.30
[[ ! -s "$SENDS" && "$OUT" == *"already waiting"*"from main's bot"* ]] && ok_t "i4 asked a third time: no second button" || bad_t "i4" "$OUT"
bot shop "[\"$OWNER\"]"; db "INSERT INTO agents_org (name, reports_to) VALUES ('root','shop'),('shop',NULL);"; fix 198.51.100.30
[[ ! -s "$SENDS" && "$OUT" == *"from main's bot"* && "$OUT" != *"shop's bot"* ]] && ok_t "i5 the lead changed since: the answer names the bot that carried it" || bad_t "i5" "$OUT"
db "DELETE FROM agents_org;"; nobot shop; nobot main
ask() { fresh; OUT=$(_guard_run root ask ip --why="$1" 2>&1); RC=$?; settle; }
ask "many guesses"; A="$OUT"; bot main "[\"$OWNER\"]"; ask again
[[ "$A" != *"in their Telegram"* && "$(chats)" == "$OWNER" && "$(jq -r .text "$SENDS")" == *"Why: many guesses"* && "$(nonce_sent)" =~ ^[0-9a-f]{32}$ && "$OUT" == *"sent there just now"* ]] && ok_t "i6 the Turn on question does the same, and a waiting fix is not taken for it" || bad_t "i6" "$A / $OUT $(cat "$SENDS")"

echo "# (j) DIVE-11979: Root is told the way that reaches them, and nothing it cannot know"
fix 198.51.100.40; N="$OUT"; fix 198.51.100.40
[[ "$N" == *"5dive agent send owner"*"app only"* && "$OUT" == *"5dive agent send owner"* ]] && ok_t "j1 the fix answer names the command for his report, first time and again" || bad_t "j1" "$N / $OUT"
bot root "[\"$OWNER\"]"; fix 198.51.100.41; nobot root
[[ "$OUT" == *"in their Telegram, and in your chat"* && "$OUT" != *"agent send owner"* ]] && ok_t "j2 an agent with its own bot is told nothing more" || bad_t "j2" "$OUT"
app_on none; note "It holds."; N="$OUT"; app_on $((9 * DAY)); note "It holds."
[[ "$N" == *"cannot tell when they last used"* && "$N" != *"lately"* && "$OUT" == *"have not been in the 5dive app lately"* ]] && ok_t "j3 no date from the app: it says it cannot tell" || bad_t "j3" "$N / $OUT"
db "INSERT INTO humans (id, display_name, telegram_id) VALUES ('h-own','Own','$OWNER'), ('h-oth','Oth','$OTHERMAN'); INSERT INTO human_agents (human_id, agent) VALUES ('h-own','root');"
app_on 3600; note "It holds."; db "DELETE FROM human_agents; DELETE FROM humans;"
[[ "$(chats)" == "$OWNER" && "$OUT" == *"cannot tell when they last used"* ]] && ok_t "j4 the date is somebody else's: it cannot tell either" || bad_t "j4" "$OUT"
db "INSERT INTO agents_org (name, reports_to) VALUES ('root','main'),('main',NULL);"

echo "# (g) the file leaves with the token off the command line"
eval "$_owner_note_post_file_real"
curl() { printf '%s\n' "$*" > "$TMP/curl.argv"; cat > "$TMP/curl.in"; }
_owner_note_post_file 9:main "$OWNER" "" 77 "$SENDS" root-x.txt; unset -f curl
[[ "$(cat "$TMP/curl.argv")" == *"chat_id=$OWNER"*"filename=root-x.txt"*"reply_to_message_id=77"* && "$(cat "$TMP/curl.argv")" != *9:main* && "$(cat "$TMP/curl.in")" == *"bot9:main/sendDocument"* ]] \
  && ok_t "g1 chat, name and reply on argv, the bot token on stdin" || bad_t "g1" "$(cat "$TMP/curl.argv" "$TMP/curl.in")"

echo "# (f) MUTANTS"
app_on $((9 * DAY))
( _owner_ask_route_up() { _owner_ask_route "$1"; }; note "x"; fix 198.51.100.11; [[ ! -s "$SENDS" ]] ) \
  && ok_t "f1 without the climb nothing reaches Telegram: b1, b9 and c1 catch it" || bad_t "f1 mutant did not bite"
app_on 3600
( _owner_note_in_app() { return 1; }; note "x"; [[ -s "$SENDS" ]] ) && ok_t "f2 without the last-seen check the app user gets two: e1 catches it" || bad_t "f2 mutant did not bite"

app_on $((9 * DAY)); db "DELETE FROM agents_org;"
( _owner_ask_only_bot() { return 1; }; note "x"; fix 198.51.100.50; [[ ! -s "$SENDS" ]] ) && ok_t "f3 without the empty-chart fallback nothing reaches Telegram: h1 and h2 catch it" || bad_t "f3 mutant did not bite"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
