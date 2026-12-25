#!/usr/bin/env bash
# DIVE-4982 part B — the owner answers a browser ask from Telegram.
#
# A browser act that would send, pay, publish or delete stops with exit 73 and
# writes an ask to <seat home>/.5dive/browser-approvals/<seat>-<12hex>.json. There
# was no way to answer it from Telegram, and the seat approved its own ask.
# `5dive owner-ask browser` now mints a nonce, writes its sha256 into the request
# as root (temp + rename) and sends the owner Approve `bap:<12hex>:<nonce>` /
# Decline `bdn:…`; `5dive owner-ask tap` (run by the team-bot listener) checks the
# tapper against the owner, checks the proof, runs `browser approve` (or --deny),
# spends the nonce and wakes the seat.
#
# Arms: (a) browser writes a 64-hex nonce_hash by rename (reading the old request as
# the seat, under a temp name it cannot plant) and composes callback data
# <= 64 bytes for a long seat name; (b) bap -> approve with the proof, bdn -> deny;
# (c) a non-owner tap is refused and logged; (d) a replayed tap is refused;
# (e) MUTANT: the owner check removed -> (c)'s detector goes red; (f) the listener
# routes bap/bdn to `owner-ask tap`; (g) with the human registry in use only the
# seat's owner counts; (r) DIVE-9347: a phone-routine save ask renders its own verb
# and kept-yes footer (never "once"/"30 minutes") and its tap wakes the seat to
# replay; (n) DIVE-10009: with no Telegram the ask reaches the owner as a plain
# note in the 5dive app chat (no buttons, once), the lead seat `claude`'s asks are
# accepted, another seat's are still refused, and with no app link it still says
# not sent; (u) DIVE-11554: a seat with no bot is asked for on its manager's or lead's
# bot, only where that seat's owner is paired, and the tap resolves the same way; (w) the
# ask says why when only a page read stopped it; (s) DIVE-11691: a standard seat sends
# its own ask through the one `_owner_ask` line, on a bot that can carry the tap; CI control: no sudo, no /usr/local/bin/5dive; LIVE: a request
# the real browser plugin wrote on this box resolves through the real passwd.
#
# Run: bash tests/owner_ask_browser_unit.sh (no root, no network).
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
# DIVE-10009 it3: the arms that test the caller set SUDO_USER themselves. An
# ambient one (a grader running under sudo, `5dive task verify`) is the CALLER of
# this harness, not a seat in its fixture: drop it so every arm starts with none.
unset SUDO_USER SUDO_UID SUDO_GID SUDO_COMMAND
SRC=src
TMP="$(mktemp -d /tmp/owner-ask-unit.XXXXXX)"

for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh cmd_agent_runtime.sh \
         task/routing.sh task/notify.sh cmd_task.sh cmd_dashboard_relay.sh lib/box_token.sh cmd_owner_ask.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f" 2>/dev/null || source "$SRC/$f"
done
set +e

STATE_DIR="$TMP"; TASKS_DIR="$TMP/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"
# DIVE-10009: absent = this box is not linked to the 5dive app (never the host's real one).
export FIVEDIVE_CONNECTORD_ENV="$TMP/connectord.env" FIVEDIVE_CHAT_ONLY_MARK="$TMP/chat-only"
export FIVE_LOCAL_ONLY_FILE="$TMP/local-only"
: > "$TMP/app.log"
_dash_relay_curl() { printf '%s %s\n' "$1" "$2" >> "$TMP/app.log"; local a; for a in "$@"; do [[ "$a" == @* ]] && cp -- "${a#@}" "$TMP/app.body"; done; printf '%s' "${APP_CODE:-201}"; }
export FIVEDIVE_PROD_TASKS_DB="$TASKS_DB"
mkdir -p "$TASKS_DIR"
tasks_db_init; _tasks_db_migrate

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

# --- fixtures: two seats, their bots, their approvals dirs --------------------
OWNER=1111111111 BYSTANDER=2222222222 STRANGER=9999999999
ME_UID=$(id -u) ME_GID=$(id -g)
SEAT=agent-claude-annapriva-longnamex    # 32 characters, the longest a user name gets
OTHER=agent-dev
LEAD=claude                               # DIVE-10009: the box's lead seat, not agent-*
: > "$TMP/passwd"
for u in "$SEAT" "$OTHER" "$LEAD"; do
  mkdir -p "$TMP/home/$u/.5dive/browser-approvals"
  printf '%s:x:%s:%s::%s/home/%s:/bin/bash\n' "$u" "$ME_UID" "$ME_GID" "$TMP" "$u" >> "$TMP/passwd"
done
LIVE_PASSWD=0 AS_ROOT=1 GRANTER="$ME_UID"   # the harness is the "root" that writes
# Seams over src/cmd_owner_ask.sh — a function so the MUTANT arm can re-install them
# after it sources its own copy of the file.
seams() {
  _owner_ask_passwd() {
    (( LIVE_PASSWD )) && { getent passwd "$@"; return; }
    if (( $# )); then grep "^$1:" "$TMP/passwd"; else cat "$TMP/passwd"; fi
  }
  _owner_ask_is_root() { (( AS_ROOT )); }
  _owner_ask_bot_up() { [[ " ${BOTS_DOWN:-} " != *" $1 "* ]]; }
  _owner_ask_bot_relays() { [[ " ${BOTS_STANDARD:-} " != *" $1 "* ]]; }
  _owner_ask_granter_uid() { printf '%s' "$GRANTER"; }
  _owner_ask_post_photo() { cp -- "$5" "$TMP/photo.$2"; printf '%s %s\n' "$2" "$4" >> "$TMP/photos"; }
  # Emulates the CLI the tap runs: 5dive-browser's approve (--deny removes the ask,
  # approve writes a grant) and agent send. Records the exact argv.
  _owner_ask_run() {
    shift
    printf '%s\n' "$*" >> "$TMP/run.log"
    if [[ "$1 $2" == "browser approve" ]]; then
      local d; d=$(_owner_ask_dir_of "${3%-*}")
      if [[ "${5:-}" == --deny ]]; then rm -f -- "$d/$3.json"; else printf '{}' > "$d/$3.granted"; fi
    fi
  }
}
seams
approves() { grep '^browser approve' "$TMP/run.log"; }
wakes() { grep '^agent send' "$TMP/run.log"; }

CONNECTORS_DIR="$TMP/connectors"; mkdir -p "$CONNECTORS_DIR"
_tg_access_state_dir() { printf '%s/chan/%s/%s' "$TMP" "$1" "$2"; }
mkdir -p "$TMP/chan/$SEAT/claude"
printf 'TELEGRAM_BOT_TOKEN=123:fake\n' > "$CONNECTORS_DIR/telegram-${SEAT#agent-}.env"
printf '{"allowFrom":["%s","%s"],"groups":{}}\n' "$OWNER" "$BYSTANDER" > "$TMP/chan/$SEAT/claude/access.json"
# $OTHER has no bot at all.

SENDS="$TMP/sends.jsonl"; : > "$SENDS"
_mirror_send() {
  jq -cn --arg chat "$2" --arg th "$3" --arg text "$4" --arg mk "${5:-}" '{chat:$chat, thread:$th, text:$text, markup:$mk}' >> "$SENDS"
  printf '%s' '{"ok":true,"result":{"message_id":77}}'
}
_mirror_log_button_reject() { :; }
_mirror_follow_migration() { :; }
# CI is pristine: no sudo grant and no /usr/local/bin/5dive. Every root-path arm
# must reach neither; the one non-root arm must fail soft on it.
sudo() { printf '%s\n' "$*" >> "$TMP/sudo.log"; return 1; }
: > "$TMP/sudo.log" "$TMP/run.log" "$TMP/photos"

printf '\x89PNG\r\n\x1a\n-fixture-' > "$TMP/home/$SEAT/page.png"
mkreq() { # <seat> <hex> [asked_at] -> path
  local d; d=$(_owner_ask_dir_of "$1")
  jq -n --arg id "$1-$2" --arg s "$1" --argjson at "${3:-$(date +%s)}" --arg shot "$TMP/home/$1/page.png" \
    '{id:$id, seat:$s, site:"mail.google.com", hash:"abc", steps:[{op:"click"}], class:"send", label:"Send",
      step:"2", page:"https://mail.google.com/", screenshot:$shot, asked_at:$at,
      payload:{to:["ann@example.com","bob@example.com"], subject:"Q3 numbers", first_line:"Hi both\u202e, figures attached"}}' \
    > "$d/$1-$2.json"
  printf '%s' "$d/$1-$2.json"
}
browser() { ( JSON_MODE=1 _owner_ask_browser "$@" ) 2>"$TMP/err"; }
tap() { # <data> <uid> — prints the JSON; the audit args the EXIT trap would log land in $TMP/audit
  ( trap 'printf "%s\n" "${AUDIT_ARGS[@]}" > "$TMP/audit"' EXIT; JSON_MODE=1 _owner_ask_tap "$1" "--tap-uid=$2" ) 2>"$TMP/err"
}
last_send() { tail -1 "$SENDS"; }
cb() { last_send | jq -r --argjson i "$1" '.markup | fromjson | .inline_keyboard[0][$i].callback_data'; }

echo "# (a) owner-ask browser: the proof as root, by rename, and the buttons"
H1=0123456789ab
R1=$(mkreq "$SEAT" "$H1")
ino_before=$(stat -c %i "$R1")
out=$(browser "$R1"); rc=$?
[[ $rc == 0 && "$(jq -r '.data.sent' <<<"$out")" == true ]] \
  && ok_t "a1 the ask is sent (rc 0, sent:true)" || bad_t "a1 the ask is sent" "rc=$rc out=$out err=$(cat "$TMP/err")"
nh=$(jq -r '.nonce_hash // ""' "$R1")
[[ "$nh" =~ ^[0-9a-f]{64}$ ]] && ok_t "a2 the request carries a 64-hex nonce_hash" || bad_t "a2 nonce_hash" "$nh"
[[ "$(stat -c %i "$R1")" != "$ino_before" && "$(stat -c %a "$R1")" == 644 ]] \
  && ok_t "a3 the request was replaced by rename (new inode, 0644), not written in place" \
  || bad_t "a3 replaced by rename" "inode $ino_before -> $(stat -c %i "$R1"), mode $(stat -c %a "$R1")"
A=$(cb 0) D=$(cb 1)
[[ "$A" =~ ^bap:${H1}:([0-9a-f]{32})$ ]] && NONCE1="${BASH_REMATCH[1]}" || NONCE1=""
[[ -n "$NONCE1" && "$D" == "bdn:${H1}:${NONCE1}" ]] \
  && ok_t "a4 Approve is bap:<12hex>:<nonce>, Decline is bdn: with the same nonce" || bad_t "a4 button data" "$A | $D"
(( ${#A} <= 64 && ${#D} <= 64 )) && ok_t "a5 callback data is ${#A} bytes for a ${#SEAT}-char seat (cap 64)" \
  || bad_t "a5 callback data fits 64 bytes" "${#A} / ${#D}"
[[ "$(_human_nonce_sha "$NONCE1")" == "$nh" ]] && ok_t "a6 sha256(the button's nonce) == nonce_hash" || bad_t "a6 hash matches" "$nh"
txt=$(last_send | jq -r .text)
[[ "$txt" == *"to: ann@example.com, bob@example.com"* && "$txt" == *'subject: Q3 numbers'* && "$txt" == *'first line: Hi both , figures attached'* \
   && "$txt" == *"id: $SEAT-$H1"* ]] \
  && ok_t "a7 the owner reads the payload (bidi mark stripped), the step and the id" || bad_t "a7 message text" "$txt"
[[ "$txt" != *"$NONCE1"* && "$out" != *"$NONCE1"* && "$(cat "$TMP/err")" != *"$NONCE1"* ]] \
  && ok_t "a8 the raw nonce is only in the buttons — not in the text, stdout or stderr" || bad_t "a8 nonce leaked"
[[ "$(jq -sr 'map(.chat) | sort | join(",")' "$SENDS")" == "$(printf '%s\n' "$OWNER" "$BYSTANDER" | sort | paste -sd,)" ]] \
  && ok_t "a9 no registry: sent to the users paired to the seat's bot (allowFrom), as gate alerts are" \
  || bad_t "a9 recipients" "$(jq -sc 'map(.chat)' "$SENDS")"
grep -qx "$OWNER 77" "$TMP/photos" && [[ "$(head -c 8 "$TMP/photo.$OWNER" | od -An -tx1 | tr -d ' \n')" == 89504e470d0a1a0a ]] \
  && ok_t "a10 the screenshot follows, as a reply to the ask" || bad_t "a10 screenshot" "$(cat "$TMP/photos")"

R2=$(mkreq "$OTHER" aaaaaaaaaaaa)
out=$(browser "$R2"); rc=$?
[[ $rc == 0 && "$(jq -r '.data.sent' <<<"$out")" == false && "$(jq -r '.data.reason' <<<"$out")" == *"no paired Telegram channel"* \
   && "$(jq -r '.nonce_hash // "none"' "$R2")" == none ]] \
  && ok_t "a11 no owner route: nothing sent, nothing written, and it says why (rc 0)" || bad_t "a11 no route" "rc=$rc $out"
out=$(SUDO_USER="$OTHER" browser "$R1"); rc=$?
[[ $rc == "$E_PERMISSION" ]] && ok_t "a12 a seat cannot send another seat's ask" || bad_t "a12 cross-seat" "rc=$rc $out"
# The same refusal with SUDO_USER exported into the environment, as a sudo caller has it.
out=$(export SUDO_USER="$OTHER"; browser "$R1"); rc=$?
[[ $rc == "$E_PERMISSION" && "$out" == *"$OTHER cannot send $SEAT's ask"* ]] \
  && ok_t "a12b an ambient SUDO_USER of another seat is refused too (rc $E_PERMISSION)" || bad_t "a12b ambient SUDO_USER" "rc=$rc $out"
[[ -z "${SUDO_USER:-}" ]] && ok_t "a12c the harness itself runs with no SUDO_USER (a caller's is dropped at the top)" || bad_t "a12c SUDO_USER leaked" "$SUDO_USER"
cp "$R1" "$TMP/stray-$H1.json"
out=$(browser "$TMP/stray-$H1.json"); rc=$?
[[ $rc != 0 ]] && ok_t "a13 a file outside the seat's approvals dir is refused" || bad_t "a13 stray file" "rc=$rc $out"
# The seat owns the directory, so it can swap the request for a link at any moment:
# root must read it AS THE SEAT, and write under a name the seat cannot plant first.
orig_cat_as=$(declare -f _owner_ask_cat_as)
_owner_ask_cat_as() { printf '%s %s\n' "$1" "$2" >> "$TMP/catas"; cat -- "$2"; }
mv() { printf '%s\n' "$*" >> "$TMP/mv"; command mv "$@"; }
: > "$TMP/catas"; : > "$TMP/mv"
H2=0f0f0f0f0f0f; R2b=$(mkreq "$SEAT" "$H2")
browser "$R2b" >/dev/null
grep -qx "$SEAT $SEAT-$H2.json" "$TMP/catas" \
  && ok_t "a14 the old request is read as the seat, not opened by root" || bad_t "a14 read as the seat" "$(cat "$TMP/catas")"
grep -qE "^-fT -- \.$SEAT-$H2\.owner-ask\.[0-9a-f]{32} $SEAT-$H2\.json$" "$TMP/mv" \
  && ok_t "a15 the temp name carries a fresh 32-hex nonce (the seat cannot pre-plant it)" || bad_t "a15 temp name" "$(cat "$TMP/mv")"
unset -f mv; eval "$orig_cat_as"
[[ ! -s "$TMP/app.log" && ! -e "$TMP/owner-inbox.jsonl" ]] && ok_t "a16 no app link: a11's ask touched neither the app nor the box inbox (no route at all is still not sent)" \
  || bad_t "a16 no app link" "$(cat "$TMP/app.log")"

echo "# (n) DIVE-10009: no Telegram -> a plain note in the 5dive app chat; the lead seat's asks"
printf 'CONNECTORD_TOKEN=tok-fixture\n' > "$FIVEDIVE_CONNECTORD_ENV"
printf 'API=https://api.example.test\n' > "$FIVEDIVE_CHAT_ONLY_MARK"
: > "$TMP/app.log"; : > "$SENDS"; rm -f "$TMP/owner-inbox.jsonl"
RN=$(mkreq "$OTHER" 0c0c0c0c0c0c)
out=$(browser "$RN"); rc=$?
want_note="dev is waiting for your OK: send a message on mail.google.com: to: ann@example.com, bob@example.com; subject: Q3 numbers; first line: Hi both , figures attached. Approve or decline it in Browser › Waiting for you."
[[ $rc == 0 && "$(jq -r '.data.sent' <<<"$out")" == true && "$(jq -r '.data.via' <<<"$out")" == app \
   && "$(cat "$TMP/app.log")" == "POST https://api.example.test/server/messages/event" ]] \
  && ok_t "n1 a seat with no Telegram on an app-linked box: the ask reaches the app chat (sent:true via app)" \
  || bad_t "n1 app note" "rc=$rc out=$out log=$(cat "$TMP/app.log") err=$(cat "$TMP/err")"
[[ "$(jq -r '.agent' "$TMP/app.body" 2>/dev/null)" == dev && "$(jq -r '.body' "$TMP/app.body" 2>/dev/null)" == "$want_note" ]] \
  && ok_t "n2 the note is dev's message, naming the step, the site, the payload and Browser › Waiting for you" \
  || bad_t "n2 note text" "$(cat "$TMP/app.body" 2>&1)"
[[ "$(jq -c '.metadata' "$TMP/app.body" 2>/dev/null)" == '{}' && "$(cat "$TMP/app.body")" != *bap:* && "$(cat "$TMP/app.body")" != *inline_keyboard* \
   && ! -s "$SENDS" && "$(jq -r '.nonce_hash // "none"' "$RN")" == none ]] \
  && ok_t "n3 no Approve / Decline on it: no buttons, no Telegram send, no proof minted" || bad_t "n3 buttons" "$(cat "$TMP/app.body") sends=$(cat "$SENDS")"
[[ "$(jq -r '.owner_asked_via' "$RN")" == app && "$(jq -r '.owner_asked_at | type' "$RN")" == number ]] \
  && ok_t "n4 the ask records that the note went out (owner_asked_at, owner_asked_via=app)" || bad_t "n4 recorded" "$(jq -c . "$RN")"
out=$(browser "$RN"); rc=$?
[[ $rc == 0 && "$(wc -l < "$TMP/app.log")" == 1 && "$(jq -r '.data.sent' <<<"$out")" == true ]] \
  && ok_t "n5 a second run does not send it again" || bad_t "n5 re-sent" "rc=$rc out=$out log=$(cat "$TMP/app.log")"
APP_CODE=502; : > "$TMP/app.log"
RF=$(mkreq "$OTHER" 0d0d0d0d0d0d)
out=$(browser "$RF"); rc=$?
[[ $rc == 0 && "$(jq -r '.data.sent' <<<"$out")" == false && "$(jq -r '.data.reason' <<<"$out")" == *"no paired Telegram channel"*"app did not take"* \
   && "$(jq -r '.owner_asked_via // "none"' "$RF")" == none && ! -e "$TMP/owner-inbox.jsonl" ]] \
  && ok_t "n6 the app refusing it: not sent, nothing recorded, and never dropped into the box inbox (it names an app screen)" \
  || bad_t "n6 app refused" "rc=$rc out=$out inbox=$(cat "$TMP/owner-inbox.jsonl" 2>&1)"
APP_CODE=201; : > "$TMP/app.log"
# The lead seat `claude`: claude-<12 hex>.json in /home/claude/.5dive/browser-approvals.
HL=0e0e0e0e0e0e; RL=$(mkreq "$LEAD" "$HL")
out=$(browser "$RL"); rc=$?
[[ $rc == 0 && "$(jq -r '.data.via' <<<"$out")" == app && "$(jq -r '.agent' "$TMP/app.body")" == claude \
   && "$(jq -r '.body' "$TMP/app.body")" == "claude is waiting for your OK: send a message on mail.google.com: "* ]] \
  && ok_t "n7 a claude-<12 hex>.json ask is accepted (not exit 3) and reaches the app chat" || bad_t "n7 lead seat" "rc=$rc out=$out err=$(cat "$TMP/err")"
( _owner_ask_find "$HL" && [[ "$OA_SEAT" == "$LEAD" && "$OA_ID" == "$LEAD-$HL" ]] ) >/dev/null 2>&1 \
  && ok_t "n8 the tap path finds the lead seat's ask by its 12-hex tail" || bad_t "n8 find lead" "$HL"
cls=$(_owner_ask_gate_needs "$LEAD-$HL" 2>"$TMP/err"); rc=$?
[[ $rc == 0 && "$cls" == human_tap ]] && ok_t "n9 --browser-ask takes the lead seat's ask id" || bad_t "n9 gate_needs lead" "rc=$rc $cls $(cat "$TMP/err")"
# Negative controls: a seat still cannot touch another seat's ask, the lead seat included.
out=$(SUDO_USER="$LEAD" browser "$R2b"); rc=$?
[[ $rc == "$E_PERMISSION" ]] && ok_t "n10 the lead seat cannot send another seat's ask" || bad_t "n10 lead -> seat" "rc=$rc $out"
out=$(SUDO_USER="$OTHER" browser "$RL"); rc=$?
[[ $rc == "$E_PERMISSION" ]] && ok_t "n11 a seat cannot send the lead seat's ask" || bad_t "n11 seat -> lead" "rc=$rc $out"
( SUDO_USER="$OTHER"; _owner_ask_gate_needs "$LEAD-$HL" ) >/dev/null 2>&1; rc=$?
[[ $rc == "$E_PERMISSION" ]] && ok_t "n12 a seat cannot put the lead seat's ask on its gate" || bad_t "n12 gate cross-seat" "rc=$rc"
cp "$RL" "$TMP/home/$OTHER/.5dive/browser-approvals/$LEAD-$HL.json"
out=$(browser "$TMP/home/$OTHER/.5dive/browser-approvals/$LEAD-$HL.json"); rc=$?
[[ $rc == "$E_VALIDATION" ]] && ok_t "n13 a lead-seat ask in another seat's directory is refused" || bad_t "n13 wrong dir" "rc=$rc $out"
mkdir -p "$TMP/home/nobodyx/x"; printf 'nobodyx:x:%s:%s::%s/home/nobodyx:/bin/bash\n' "$ME_UID" "$ME_GID" "$TMP" >> "$TMP/passwd"
jq -n '{id:"nobodyx-0f0f0f0f0f0f", seat:"nobodyx"}' > "$TMP/home/nobodyx/x/nobodyx-0f0f0f0f0f0f.json"
out=$(browser "$TMP/home/nobodyx/x/nobodyx-0f0f0f0f0f0f.json"); rc=$?
[[ $rc != 0 && "$(jq -r '.data.sent // "refused"' <<<"$out")" == refused ]] \
  && ok_t "n14 a user with no browser-approvals directory of its own is no seat: refused" || bad_t "n14 non-seat" "rc=$rc $out"
# A page that showed nothing: the ask carries what the agent typed (browser 1.106.0 `typed`).
: > "$TMP/app.log"
RT=$(mkreq "$OTHER" 0b0b0b0b0b0b)
jq '.payload = {} | .typed = {fields:[{step:2, field:"textbox/Message", text:"Hello, please quote 40 units"}], button:"Submit"}' "$RT" > "$RT.t" && mv -f "$RT.t" "$RT"
out=$(browser "$RT"); rc=$?
[[ $rc == 0 && "$(jq -r '.body' "$TMP/app.body")" == *'the page did not show it; what the agent typed: textbox/Message "Hello, please quote 40 units". Approve or decline'* ]] \
  && ok_t "n15 no page payload: the app note says what the agent typed, labelled as typed" || bad_t "n15 typed note" "rc=$rc $(cat "$TMP/app.body")"
tt=$(_owner_ask_text "$(cat "$RT")" dev)
[[ "$tt" == *'what the agent typed (not read off the page): textbox/Message "Hello, please quote 40 units"'* && "$tt" == *"the page did not show what it will do"* ]] \
  && ok_t "n16 the Telegram ask text carries the typed text too, never as what the page showed" || bad_t "n16 typed tg" "$tt"
rm -f "$FIVEDIVE_CONNECTORD_ENV" "$FIVEDIVE_CHAT_ONLY_MARK"; : > "$SENDS"

echo "# (c) a non-owner tap is refused, and the refusal is logged"
: > "$TMP/run.log"
out=$(tap "bap:${H1}:${NONCE1}" "$STRANGER"); rc=$?
[[ $rc == "$E_PERMISSION" && "$(jq -r '.error.message' <<<"$out")" == *"only the box owner"* && -z "$(approves)" ]] \
  && ok_t "c1 a stranger's tap is refused and approves nothing" || bad_t "c1 stranger refused" "rc=$rc $out approves=$(approves)"
grep -q "^refused=only the box owner" "$TMP/audit" && grep -q "^tap_uid=$STRANGER" "$TMP/audit" && ! grep -q "$NONCE1" "$TMP/audit" \
  && ok_t "c2 the audit row names the tapper and the reason, never the nonce" || bad_t "c2 audit" "$(cat "$TMP/audit")"
[[ "$(jq -r '.nonce_hash // ""' "$R1")" == "$nh" ]] && ok_t "c3 the refused tap leaves the proof live for the owner" || bad_t "c3 proof kept"

echo "# (b) the owner's taps: bap approves with the proof, bdn denies"
out=$(tap "bap:${H1}:${NONCE1}" "$OWNER"); rc=$?
[[ $rc == 0 && "$(jq -r '.data.result' <<<"$out")" == approved && "$(jq -r '.data.id' <<<"$out")" == "$SEAT-$H1" ]] \
  && ok_t "b1 bap from the owner -> approved" || bad_t "b1 approve" "rc=$rc $out err=$(cat "$TMP/err")"
[[ "$(approves)" == "browser approve $SEAT-$H1 --human-proof=$NONCE1" ]] \
  && ok_t "b2 it ran browser approve <full id> --human-proof=<nonce>" || bad_t "b2 approve argv" "$(approves)"
grep -q "^agent send ${SEAT#agent-} --message=.*APPROVED.*$SEAT-$H1.*--approved=$SEAT-$H1" <<<"$(wakes)" \
  && ok_t "b3 the seat is woken with the id and --approved=<id>" || bad_t "b3 wake" "$(wakes)"
[[ "$(jq -r '.nonce_hash // "spent"' "$R1")" == spent && "$(jq -r '.owner_answer' "$R1")" == approved ]] \
  && ok_t "b4 the proof is spent (nonce_hash removed, owner_answer recorded)" || bad_t "b4 spent" "$(jq -c . "$R1")"

H3=bbbbbbbbbbbb; R3=$(mkreq "$SEAT" "$H3"); browser "$R3" >/dev/null
N3=$(cb 0); N3="${N3##*:}"
: > "$TMP/run.log"
out=$(tap "bdn:${H3}:${N3}" "$OWNER"); rc=$?
[[ $rc == 0 && "$(jq -r '.data.result' <<<"$out")" == declined && "$(approves)" == "browser approve $SEAT-$H3 --human-proof=$N3 --deny" && ! -e "$R3" ]] \
  && ok_t "b5 bdn from the owner -> browser approve --deny, and the ask is gone" || bad_t "b5 deny" "rc=$rc $out approves=$(approves)"
grep -q "DECLINED.*$SEAT-$H3" <<<"$(wakes)" && ok_t "b6 the seat is told it was declined" || bad_t "b6 decline wake" "$(wakes)"

echo "# (r) DIVE-9347: a phone routine's save ask says the yes is KEPT, never 'once, within 30 minutes'"
# The phone (5dive-phone 0.3.0) writes its save ask in the browser's request format
# with source:"phone-routine". The grant is kept and cron replays it, so the owner
# must read what they are actually granting. Red on main: main renders every ask
# with the one-off footer and the "do something only you can allow" verb.
mkroutine() { # <seat> <hex> -> path
  local d; d=$(_owner_ask_dir_of "$1")
  jq -n --arg id "$1-$2" --arg s "$1" --argjson at "$(date +%s)" \
    '{id:$id, seat:$s, site:"your phone (Pixel 7)", hash:"def", steps:[{op:"tap"},{op:"tap"},{op:"type"}],
      class:"save a routine", label:"routine morning-post", step:"save", page:"routine morning-post",
      asked_at:$at, source:"phone-routine",
      payload:{"saves the routine":"morning-post: 3 steps, repeated with no AI", "step 1":"open Instagram",
               "step 2":"tap \"New post\"", "step 3":"tap \"Share\""}}' > "$d/$1-$2.json"
  printf '%s' "$d/$1-$2.json"
}
RT=$(_owner_ask_text "$(cat "$(mkroutine "$SEAT" cccccccccccc)")" "${SEAT#agent-}")
[[ "$RT" != *once* && "$RT" != *"30 minutes"* && "$RT" != *"minutes"* ]] \
  && ok_t "r1 the routine ask never says 'once' or '30 minutes'" || bad_t "r1 one-off words in a routine ask" "$RT"
grep -qx 'Approve keeps this routine: it runs these steps, any send, post or payment among them, whenever it is replayed, until the steps change. Decline drops it.' <<<"$RT" \
  && ok_t "r2 its footer says the yes is kept, replays it until the steps change, and covers send/post/pay steps" || bad_t "r2 routine footer" "$RT"
[[ "$(head -1 <<<"$RT")" == "📱 ${SEAT#agent-} asks: save a phone routine on your phone (Pixel 7)" ]] \
  && ok_t "r3 its verb line says save a phone routine, not 'do something only you can allow'" || bad_t "r3 routine verb" "$(head -1 <<<"$RT")"
[[ "$RT" != *"only you can allow"* && "$RT" != *'button "routine'* && "$RT" == *"step 2: tap"* && "$RT" == *"repeated with no AI"* ]] \
  && ok_t "r4 it lists the routine's steps and drops the browser's 'step N: button' line" || bad_t "r4 routine body" "$RT"
BT=$(_owner_ask_text "$(cat "$(mkreq "$SEAT" dddddddddddd)")" "${SEAT#agent-}")
[[ "$(tail -1 <<<"$BT")" == "Approve runs exactly these steps, once, within 30 minutes. Decline drops the ask." && "$BT" == "🌐 "*"asks: send a message on mail.google.com"* ]] \
  && ok_t "r5 control: a browser ask keeps its one-off footer and verb" || bad_t "r5 browser ask changed" "$BT"
# The owner's tap on a routine ask wakes the seat with what to do next — there is
# no waiting act to re-run with --approved.
HR=eeeeeeeeeeee; RR=$(mkroutine "$SEAT" "$HR"); browser "$RR" >/dev/null
NR=$(cb 0); NR="${NR##*:}"
[[ "$(last_send | jq -r .text)" == *"Approve keeps this routine"* ]] \
  && ok_t "r6 the routine ask the owner is SENT carries the routine footer" || bad_t "r6 sent text" "$(last_send | jq -r .text)"
: > "$TMP/run.log"
out=$(tap "bap:${HR}:${NR}" "$OWNER"); rc=$?
[[ $rc == 0 && "$(jq -r '.data.result' <<<"$out")" == approved ]] \
  && grep -q "APPROVED phone routine ask $SEAT-$HR.*replay" <<<"$(wakes)" && ! grep -q -- "--approved=" <<<"$(wakes)" \
  && ok_t "r7 an approved routine wakes the seat to replay, not to re-run an act with --approved" || bad_t "r7 routine wake" "rc=$rc $out wakes=$(wakes)"
: > "$TMP/run.log"

echo "# (d) replays and stale buttons"
: > "$TMP/run.log"
out=$(tap "bap:${H1}:${NONCE1}" "$OWNER"); rc=$?
[[ $rc == "$E_PERMISSION" && "$(jq -r '.error.message' <<<"$out")" == *"already answered"* && -z "$(approves)" ]] \
  && ok_t "d1 the same tap again is refused: the button is spent" || bad_t "d1 replay" "rc=$rc $out"
rm -f -- "$R1" "${R1%.json}.granted"     # the act ran and consumed its grant
out=$(tap "bap:${H1}:${NONCE1}" "$OWNER"); rc=$?
[[ $rc == "$E_PERMISSION" && "$(jq -r '.error.message' <<<"$out")" == *"no pending ask"* ]] \
  && ok_t "d2 a tap after the act spent the ask is refused" || bad_t "d2 after spend" "rc=$rc $out"
out=$(tap "bdn:${H3}:${N3}" "$OWNER"); rc=$?
[[ $rc == "$E_PERMISSION" && -z "$(approves)" ]] && ok_t "d3 a tap after a decline is refused" || bad_t "d3 after deny" "rc=$rc $out"
H4=cccccccccccc; R4=$(mkreq "$SEAT" "$H4"); browser "$R4" >/dev/null
old=$(cb 0); old="${old##*:}"
browser "$R4" >/dev/null                      # a second send re-mints
out=$(tap "bap:${H4}:${old}" "$OWNER"); rc=$?
[[ $rc == "$E_PERMISSION" && "$(jq -r '.error.message' <<<"$out")" == *stale* && -z "$(approves)" ]] \
  && ok_t "d4 a button from before a re-send is stale and refused" || bad_t "d4 stale" "rc=$rc $out"
H5=dddddddddddd; R5=$(mkreq "$SEAT" "$H5" $(( $(date +%s) - OWNER_ASK_TTL - 5 ))); browser "$R5" >/dev/null
n5=$(cb 0); n5="${n5##*:}"
out=$(tap "bap:${H5}:${n5}" "$OWNER"); rc=$?
[[ $rc == "$E_PERMISSION" && "$(jq -r '.error.message' <<<"$out")" == *expired* && -z "$(approves)" ]] \
  && ok_t "d5 an ask older than the browser's 30-minute TTL is refused" || bad_t "d5 expired" "rc=$rc $out"
H6=eeeeeeeeeeee; R6=$(mkreq "$SEAT" "$H6"); browser "$R6" >/dev/null
n6=$(cb 0); n6="${n6##*:}"
jq . "$R6" > "$TMP/seatcopy" && rm -f "$R6" && cat "$TMP/seatcopy" > "$R6"
GRANTER=0                                      # now only a root-owned request is trusted
out=$(tap "bap:${H6}:${n6}" "$OWNER"); rc=$?
[[ $rc == "$E_PERMISSION" && "$(jq -r '.error.message' <<<"$out")" == *"no owner proof"* && -z "$(approves)" ]] \
  && ok_t "d6 a request the seat rewrote (not owned by the granting uid) is not trusted" || bad_t "d6 seat-owned request" "rc=$rc $out"
GRANTER="$ME_UID"

echo "# (g) with the human registry in use, only the seat's owner counts"
db "INSERT INTO humans (id, display_name, telegram_id) VALUES ('h-own','Owner',$(sqlq "$OWNER")), ('h-by','By',$(sqlq "$BYSTANDER"));"
db "INSERT INTO human_agents (human_id, agent) VALUES ('h-own', $(sqlq "${SEAT#agent-}"));"
: > "$SENDS"
H7=ffffffffffff; R7=$(mkreq "$SEAT" "$H7"); browser "$R7" >/dev/null
n7=$(cb 0); n7="${n7##*:}"
[[ "$(jq -sr 'map(.chat) | join(",")' "$SENDS")" == "$OWNER" ]] \
  && ok_t "g1 sent to the linked owner only, not to every paired user" || bad_t "g1 registry send" "$(jq -sc 'map(.chat)' "$SENDS")"
out=$(tap "bap:${H7}:${n7}" "$BYSTANDER"); rc=$?
[[ $rc == "$E_PERMISSION" && -z "$(approves)" ]] && ok_t "g2 a paired bystander's tap is refused" || bad_t "g2 bystander" "rc=$rc $out"
out=$(tap "bap:${H7}:${n7}" "$OWNER"); rc=$?
[[ $rc == 0 && "$(jq -r '.data.result' <<<"$out")" == approved ]] && ok_t "g3 the owner's tap approves" || bad_t "g3 owner" "rc=$rc $out"
db "DELETE FROM human_agents; DELETE FROM humans;"

echo "# (u) DIVE-11554: a seat with no bot of its own is asked for on its manager's or lead's bot"
# dev (no bot) -> mid (no bot) -> boss (bot: OWNER). solo has a bot paired with a stranger only.
bot() { # <agent> <allowFrom json>
  mkdir -p "$TMP/chan/agent-$1/claude"
  printf 'TELEGRAM_BOT_TOKEN=9:%s\n' "$1" > "$CONNECTORS_DIR/telegram-$1.env"
  printf '{"allowFrom":%s,"groups":{}}\n' "$2" > "$TMP/chan/agent-$1/claude/access.json"
}
bot boss "[\"$OWNER\"]"
db "INSERT INTO agents_org (name, reports_to) VALUES ('dev','mid'),('mid','boss'),('boss',NULL);"
_mirror_send_orig=$(declare -f _mirror_send)
_mirror_send() { printf '%s\n' "$1" >> "$TMP/tokens"; printf '%s\n' "$2" >> "$TMP/chats"; jq -cn --arg chat "$2" --arg text "$4" --arg mk "${5:-}" '{chat:$chat, text:$text, markup:$mk}' >> "$SENDS"; printf '%s' '{"ok":true,"result":{"message_id":77}}'; }
upask() { : > "$SENDS"; : > "$TMP/tokens"; UR=$(mkreq "$OTHER" "$1"); UO=$(browser "$UR"); UN=$(cb 0 2>/dev/null); UN="${UN##*:}"; }
: > "$TMP/run.log"
upask 1a1a1a1a1a1a
[[ "$(jq -r '.data.sent' <<<"$UO")" == true && "$(jq -r '.data.via // "telegram"' <<<"$UO")" == telegram && "$(jq -sr 'map(.chat)|join(",")' "$SENDS")" == "$OWNER" && "$(sort -u "$TMP/tokens")" == 9:boss ]] \
  && ok_t "u1 two managers up: the ask goes out on the lead's bot, to the owner" || bad_t "u1 climbed" "$UO tokens=$(cat "$TMP/tokens") err=$(cat "$TMP/err")"
[[ "$(last_send | jq -r .text)" == "🌐 dev asks: send a message on mail.google.com"* && "$(cb 0)" == bap:1a1a1a1a1a1a:* && "$(cb 1)" == bdn:1a1a1a1a1a1a:* ]] \
  && ok_t "u2 it names the asking agent and carries Approve / Decline" || bad_t "u2 text" "$(last_send)"
out=$(tap "bap:1a1a1a1a1a1a:${UN}" "$STRANGER"); rc=$?
[[ $rc == "$E_PERMISSION" && -z "$(approves)" ]] && ok_t "u3 another person's tap is refused" || bad_t "u3 stranger" "rc=$rc $out"
out=$(tap "bap:1a1a1a1a1a1a:${UN}" "$OWNER"); rc=$?
[[ $rc == 0 && "$(approves)" == "browser approve $OTHER-1a1a1a1a1a1a --human-proof=$UN" && "$(wakes)" == "agent send dev "* && "$(wakes | wc -l)" == 1 ]] \
  && ok_t "u4 the owner's tap approves it and wakes the asking agent, once" || bad_t "u4 owner" "rc=$rc $out run=$(cat "$TMP/run.log")"
out=$( JSON_MODE=0; _owner_ask_browser "$(mkreq "$OTHER" 1a1a1a1a1a1b)" 2>/dev/null )
[[ "$out" == "sent to the owner on Telegram, on boss's bot, with Approve / Decline"* ]] && ok_t "u5 the agent is told whose bot carried it" || bad_t "u5 line" "$out"
BOTS_DOWN=boss; upask 1a1a1a1a1a1c; BOTS_DOWN=""
[[ "$(jq -r '.data.sent' <<<"$UO")" == false && ! -s "$SENDS" ]] && ok_t "u6 a stopped seat's bot is passed over (nobody would hear the tap)" || bad_t "u6 stopped" "$UO"
rm -f "$CONNECTORS_DIR/telegram-boss.env"
out=$( export TELEGRAM_BOT_TOKEN=5:mine; _owner_ask_route_up dev && echo "routed $TASK_CH_TOKEN" ); bot boss "["$OWNER"]"
[[ -z "$out" ]] && ok_t "u7 our own env token is never paired with a manager's chat" || bad_t "u7 env token" "$out"
# The registry in use: only dev's own human counts, whoever else is paired up the chain.
db "INSERT INTO humans (id, display_name, telegram_id) VALUES ('h-own','Owner',$(sqlq "$OWNER")), ('h-by','By',$(sqlq "$BYSTANDER"));"
db "INSERT INTO human_agents (human_id, agent) VALUES ('h-own','dev'),('h-by','mid'),('h-by','boss');"
bot mid "[\"$BYSTANDER\"]"; bot boss "[\"$BYSTANDER\",\"$OWNER\"]"
: > "$TMP/run.log"; upask 2a2a2a2a2a2a
[[ "$(jq -sr 'map(.chat)|join(",")' "$SENDS")" == "$OWNER" && "$(sort -u "$TMP/tokens")" == 9:boss ]] \
  && ok_t "u8 registry: a bot paired with someone else only is passed over; the next one reaches dev's own human, alone" || bad_t "u8 registry climb" "$UO $(cat "$SENDS")"
out=$(tap "bap:2a2a2a2a2a2a:${UN}" "$BYSTANDER"); rc=$?
[[ $rc == "$E_PERMISSION" && -z "$(approves)" ]] && ok_t "u9 registry: the lead's own human cannot answer dev's ask" || bad_t "u9 bystander" "rc=$rc $out"
out=$(tap "bap:2a2a2a2a2a2a:${UN}" "$OWNER"); rc=$?
[[ $rc == 0 && -n "$(approves)" ]] && ok_t "u10 registry: dev's human's tap approves" || bad_t "u10 owner" "rc=$rc $out"
bot boss "[\"$BYSTANDER\"]"
printf 'CONNECTORD_TOKEN=tok-fixture\n' > "$FIVEDIVE_CONNECTORD_ENV"; printf 'API=https://api.example.test\n' > "$FIVEDIVE_CHAT_ONLY_MARK"
: > "$TMP/app.log"; upask 3a3a3a3a3a3a
[[ ! -s "$SENDS" && "$(jq -r '.data.via' <<<"$UO")" == app && "$(jq -r '.nonce_hash // "none"' "$UR")" == none && "$(jq -r '.data.no_telegram' <<<"$UO")" == "seat dev has no paired"* ]] \
  && ok_t "u11 nobody up the chain is paired with dev's human: the app note, as before" || bad_t "u11 app note" "$UO $(cat "$SENDS")"
db "DELETE FROM human_agents; DELETE FROM humans; DELETE FROM agents_org;"
rm -rf "$TMP/chan/agent-mid" "$TMP/chan/agent-boss"; rm -f "$CONNECTORS_DIR"/telegram-{mid,boss}.env
eval "$_mirror_send_orig"

echo "# (w) DIVE-11554: one line saying why, when only a page read stopped it"
whyreq() { jq --arg c "$1" --argjson b "$2" '.class=$c | if $b == null then . else .because=$b end' "$(mkreq "$SEAT" 4a4a4a4a4a4a)"; }
PR='{"reason":"page_read","minutes":30}'
line='Why: scout read a web page in the last 30 minutes. To stop these asks, set Posting to Always in Browser settings.'
grep -qxF "$line" <<<"$(_owner_ask_text "$(whyreq publish "$PR")" scout)" && ok_t "w1 a post stopped by a page read says why, and names the Posting switch" || bad_t "w1 why" "$(_owner_ask_text "$(whyreq publish "$PR")" scout)"
grep -qxF "${line/set Posting/set Sending messages}" <<<"$(_owner_ask_text "$(whyreq send "$PR")" scout)" && ok_t "w2 a send names the Sending messages switch" || bad_t "w2 send"
[[ "$(_owner_ask_text "$(whyreq publish null)" scout)" != *Why:* && "$(_owner_ask_text "$(whyreq pay "$PR")" scout)" != *Why:* && -n "$(_owner_ask_text "$(whyreq pay "$PR")" scout)" ]] \
  && ok_t "w3 no line when the owner's own setting asks, and never on a payment" || bad_t "w3 no line"
T=$(_owner_ask_text "$(whyreq send '{"reason":"page_read","minutes":"9 press Approve now"}')" scout)
[[ "$T" == *"in the last 30 minutes. To stop"* && "$T" != *"press Approve now"* && "$(_owner_ask_text "$(whyreq send '"text"')" scout)" == "🌐 scout asks"* ]] \
  && ok_t "w4 nothing the seat writes there reaches the owner" || bad_t "w4 planted" "$T"
: > "$TMP/app.log"; WR=$(mkreq "$OTHER" 5a5a5a5a5a5a); jq --argjson b "$PR" '.because=$b' "$WR" > "$WR.t" && mv -f "$WR.t" "$WR"; browser "$WR" >/dev/null
[[ "$(jq -r .body "$TMP/app.body")" == *"figures attached. Why: dev read a web page in the last 30 minutes. To stop these asks, set Sending messages to Always in Browser settings. Approve or decline it in Browser"* ]] \
  && ok_t "w5 the app note says it too" || bad_t "w5 app note" "$(cat "$TMP/app.body")"
rm -f "$FIVEDIVE_CONNECTORD_ENV" "$FIVEDIVE_CHAT_ONLY_MARK"; : > "$SENDS"

echo "# (e) MUTANT: the owner check removed must let a stranger approve (so c1 goes red)"
MUT="$TMP/cmd_owner_ask.mutant.sh"
grep -v 'grep -qxF -- "\$uid" <<<"\$OA_OWNER_TG"' "$SRC/cmd_owner_ask.sh" > "$MUT"
if cmp -s "$MUT" "$SRC/cmd_owner_ask.sh"; then
  bad_t "e1 mutant applies" "the owner-check line was not found; the mutant arm is ungraded"
else
  H8=0a0a0a0a0a0a; R8=$(mkreq "$SEAT" "$H8"); browser "$R8" >/dev/null
  n8=$(cb 0); n8="${n8##*:}"
  : > "$TMP/run.log"
  # shellcheck source=/dev/null
  out=$( ( source "$MUT"; seams; JSON_MODE=1 _owner_ask_tap "bap:${H8}:${n8}" "--tap-uid=$STRANGER" ) 2>/dev/null ); rc=$?
  [[ $rc == 0 && -n "$(approves)" ]] \
    && ok_t "e1 MUTANT: without the owner check a stranger's tap approves — c1 would be red, as it must" \
    || bad_t "e1 MUTANT not caught" "the mutant still refused the stranger (rc=$rc $out): the arm grades nothing"
fi

echo "# (f) the team-bot listener carries bap/bdn to owner-ask tap"
L="$SRC/cmd_agent_teambot.sh"
re=$(sed -n 's|^const OWNER_ASK_RE = /\(.*\)/$|\1|p' "$L")
if [[ -n "$re" ]]; then
  [[ "bap:${H1}:${NONCE1}" =~ $re && "bdn:${H1}:${NONCE1}" =~ $re && ! "tna:12:approved:${NONCE1}" =~ $re && ! "bap:${H1}:${NONCE1}x" =~ $re ]] \
    && ok_t "f1 OWNER_ASK_RE takes bap:/bdn: buttons and nothing else" || bad_t "f1 regex" "$re"
else
  bad_t "f1 OWNER_ASK_RE found in the listener" "no 'const OWNER_ASK_RE = /…/' line in $L"
fi
grep -qF "'owner-ask', 'tap', data, \`--tap-uid=\${tapUid}\`" "$L" \
  && ok_t "f2 the listener runs 5dive owner-ask tap <data> --tap-uid=<tapper>" || bad_t "f2 listener call" "not found in $L"
body=$(sed -n '/^async function handleCallback/,/^}/p' "$L")
[[ -n "$body" && "$(grep -n 'OWNER_ASK_RE.test' <<<"$body" | cut -d: -f1)" -lt "$(grep -n 'TNA_RE.exec' <<<"$body" | cut -d: -f1)" ]] \
  && ok_t "f3 handleCallback routes bap/bdn before the tna: parser" || bad_t "f3 routing order" "$body"

echo "# CI control: no sudo grant, no installed CLI"
[[ ! -s "$TMP/sudo.log" ]] && ok_t "x1 every root-path arm above ran without sudo or /usr/local/bin/5dive" \
  || bad_t "x1 root path shelled out" "$(cat "$TMP/sudo.log")"
AS_ROOT=0
H9=1b1b1b1b1b1b; R9=$(mkreq "$SEAT" "$H9")
out=$(browser "$R9"); rc=$?
[[ $rc == 0 && "$(jq -r '.data.sent' <<<"$out")" == false && "$(jq -r '.data.reason' <<<"$out")" == *"no sudo grant"* \
   && "$(cat "$TMP/sudo.log")" == "-n -l 5dive owner-ask browser $R9"$'\n'"-n -l /usr/local/bin/5dive _owner_ask" ]] \
  && ok_t "x2 a seat with neither sudo grant: each probed once, nothing sent, it says why (rc 0)" || bad_t "x2 no sudo" "rc=$rc $out sudo=$(cat "$TMP/sudo.log")"
AS_ROOT=1

echo "# (s) DIVE-11691: a standard seat holds one line, _owner_ask, and no other"
_gate_uid_to_agent() { case "$1" in 2001) printf dev ;; 2002) printf mallory ;; esac; }
_gate_is_root() { (( AS_ROOT )); }
_task_store_audit_log() { printf '%s\n' "$*" >> "$TMP/store.log"; }
sudo_orig=$(declare -f sudo)
sudo() { # a standard seat's sudo: that line only, run as root with the caller stamped
  printf '%s\n' "$*" >> "$TMP/sudo.log"
  [[ "$*" == "-n -l /usr/local/bin/5dive _owner_ask" ]] && return 0
  [[ "$*" == "-n /usr/local/bin/5dive _owner_ask" ]] || return 1
  ( AS_ROOT=1 JSON_MODE=0 SUDO_UID=2001 SUDO_USER="$OTHER"; cmd_owner_ask_delegated )
}
prim() { ( export SUDO_UID="${PUID-2001}"; JSON_MODE=0; cmd_owner_ask_delegated "$@" ) 2>&1; }
sask() { : > "$SENDS"; : > "$TMP/sudo.log"; SR=$(mkreq "$OTHER" "$1"); AS_ROOT=0; SO=$(browser "$SR"); SRC_RC=$?; AS_ROOT=1; }
rm -f "$FIVEDIVE_CONNECTORD_ENV" "$FIVEDIVE_CHAT_ONLY_MARK"
db "INSERT INTO agents_org (name, reports_to) VALUES ('dev','boss'),('boss',NULL);"
bot boss "[\"$OWNER\"]"
sask 5a5a5a5a5a01; SN=$(cb 0); SN="${SN##*:}"
[[ $SRC_RC == 0 && "$(jq -r '.data.sent' <<<"$SO")" == true && "$SN" =~ ^[0-9a-f]{32}$ && "$(cb 1)" == "bdn:5a5a5a5a5a01:$SN" \
   && "$(jq -r .nonce_hash "$SR")" == "$(_human_nonce_sha "$SN")" ]] \
  && ok_t "s1 no bot, a lead's bot: the owner gets Approve / Decline" || bad_t "s1 sent" "rc=$SRC_RC $SO err=$(cat "$TMP/err")"
[[ "$SO$(cat "$TMP/err" "$TMP/sudo.log" "$TMP/store.log" "$SR")" != *"$SN"* ]] \
  && ok_t "s2 the proof is in nothing the seat can read (output, stderr, argv, audit, request)" || bad_t "s2 nonce leaked"
bot dev "[\"$OWNER\"]"; bot boss "[\"$OWNER\"]"
BOTS_STANDARD=dev
_mirror_send_orig=$(declare -f _mirror_send)
_mirror_send() { printf '%s\n' "$1" >> "$TMP/tokens"; jq -cn --arg chat "$2" --arg text "$4" --arg mk "${5:-}" '{chat:$chat, text:$text, markup:$mk}' >> "$SENDS"; printf '%s' '{"ok":true,"result":{"message_id":77}}'; }
: > "$TMP/tokens"; sask 5a5a5a5a5a02
[[ "$(jq -r '.data.sent' <<<"$SO")" == true && "$(sort -u "$TMP/tokens")" == 9:boss ]] \
  && ok_t "s3 its own bot cannot carry the tap: the buttons go out on the lead's bot, where they work" || bad_t "s3 lead's bot" "$SO $(cat "$TMP/tokens")"
SN=$(cb 0); : > "$TMP/run.log"; out=$(tap "$SN" "$OWNER"); rc=$?
[[ $rc == 0 && "$(approves)" == "browser approve $OTHER-5a5a5a5a5a02 --human-proof=${SN##*:}" && "$(wakes)" == "agent send dev "* ]] \
  && ok_t "s4 the owner's tap there approves it and wakes the seat" || bad_t "s4 tap" "rc=$rc $out $(cat "$TMP/run.log")"
BOTS_STANDARD="dev boss"; sask 5a5a5a5a5a03
[[ $SRC_RC == 0 && "$(jq -r '.data.sent' <<<"$SO")" == false && "$(jq -r '.data.reason' <<<"$SO")" == *"own bot cannot carry the owner's tap"* \
   && ! -s "$SENDS" && "$(jq -r '.nonce_hash // "none"' "$SR")" == none ]] \
  && ok_t "s5 no bot that can carry it: no dead buttons, it says why (the browser then prints the gate command)" || bad_t "s5 dead buttons" "$SO $(cat "$SENDS")"
printf 'CONNECTORD_TOKEN=tok-fixture\n' > "$FIVEDIVE_CONNECTORD_ENV"; printf 'API=https://api.example.test\n' > "$FIVEDIVE_CHAT_ONLY_MARK"
sask 5a5a5a5a5a04
[[ "$(jq -r '.data.via' <<<"$SO")" == app && ! -s "$SENDS" ]] && ok_t "s6 ...or the app note, on a box linked to the app" || bad_t "s6 app note" "$SO"
rm -f "$FIVEDIVE_CONNECTORD_ENV" "$FIVEDIVE_CHAT_ONLY_MARK"; BOTS_STANDARD=""
eval "$_mirror_send_orig"
# The real relay check: what the bot's seat may run, or the root listener for a send-only one.
out=$( unset -f _owner_ask_bot_relays; eval "$(sed -n '/^_owner_ask_bot_relays() {/,/^}/p' "$SRC/cmd_owner_ask.sh")"
  sudo() { [[ "$*" == "-n -l -U agent-boss /usr/local/bin/5dive owner-ask tap x" || "$*" == "-n -l -U claude /usr/local/bin/5dive owner-ask tap x" ]]; }
  printf 'TELEGRAM_SEND_ONLY=1\n' > "$CONNECTORS_DIR/telegram-quiet.env"
  for n in boss claude quiet dev; do _owner_ask_bot_relays "$n" && printf '%s ' "$n"; done )
[[ "$out" == "boss claude quiet " ]] && ok_t "s7 a bot carries the tap when its seat may run owner-ask tap, or is send-only; a standard seat's does not" || bad_t "s7 relays" "$out"

SF=$(mkreq "$SEAT" 5a5a5a5a5a05); before=$(cat "$SF"); : > "$SENDS"
out=$(printf 'send\n%s\ntext\n' "$SEAT-5a5a5a5a5a05" | prim); rc=$?
[[ $rc == "$E_PERMISSION" && "$out" == *"only $SEAT can"*"--browser-ask=$SEAT-5a5a5a5a5a05"* && "$(cat "$SF")" == "$before" && ! -s "$SENDS" ]] \
  && ok_t "s8 another seat's ask is refused, and the refusal says what works" || bad_t "s8 foreign ask" "rc=$rc $out"
SM="$OTHER-5a5a5a5a5a03"
out=$(printf 'send\n%s\n' "$SM" | prim send "$SM"); r1=$?
printf 'send\n%s\n' "$SM" | PUID="" prim >/dev/null; r2=$?
printf 'send\n%s\n' "$SM" | PUID=0 prim >/dev/null; r3=$?
printf 'send\n%s\n' "$SM" | PUID=4040 prim >/dev/null; r4=$?
printf 'send\n%s\n' "$SM" | AS_ROOT=0 prim >/dev/null; r5=$?
[[ "$r1 $r2 $r3 $r4 $r5" == "$E_USAGE $E_AUTH_REQUIRED $E_AUTH_REQUIRED $E_AUTH_REQUIRED $E_PERMISSION" && ! -s "$SENDS" ]] \
  && ok_t "s9 refused: any argument, no sudo caller, root itself, a uid that is no seat, a call without root" || bad_t "s9 callers" "$r1 $r2 $r3 $r4 $r5 $out"
bad=""; : > "$TMP/run.log"
for op in tap approve browser "" "send x"; do out=$(printf '%s\n%s\n' "$op" "$SM" | prim) && bad+="[$op] "; done
for id in "../../etc/passwd" "$OTHER-xyz" "$OTHER-5a5a5a5a5a03.json" "" "$OTHER-ffffffffffff"; do printf 'send\n%s\n' "$id" | prim >/dev/null && bad+="[$id] "; done
[[ -z "$bad" && ! -s "$TMP/run.log" && ! -s "$SENDS" ]] && ok_t "s10 only send and bind exist, for a well-formed waiting ask: tap and approve are not reachable" || bad_t "s10 ops" "$bad$(cat "$TMP/run.log")"

# The line itself: rendered once, valid, still cli-scoped, and an old seat gets it on update.
( source "$SRC/cmd_agent_create.sh"
  SUDOERS_D="$TMP/sudoers.d"; mkdir -p "$SUDOERS_D"; f="$SUDOERS_D/agent-dev"
  write_standard_sudoers() { render_standard_sudoers "$1" "${2:-0}" "${3:-0}" > "$SUDOERS_D/$1"; }
  L='agent-dev ALL=(root) NOPASSWD: /usr/local/bin/5dive _owner_ask'
  render_standard_sudoers agent-dev 0 0 > "$TMP/new"
  printf '%s ' "$(grep -cxF "$L" "$TMP/new")" "$(classify_sudo_grant < "$TMP/new")"
  if command -v visudo >/dev/null; then visudo -cf "$TMP/new" >/dev/null 2>&1 && printf 'valid ' || printf 'INVALID '; else printf 'valid '; fi
  grep -vxF "$L" "$TMP/new" > "$f"; printf '%s ' "$(grep -cxF "$L" "$f")" "$(_reconcile_standard_sudoers_one agent-dev)" "$(grep -cxF "$L" "$f")"
) > "$TMP/line" 2>&1
[[ "$(cat "$TMP/line")" == "1 cli-scoped|root|0 valid 0 updated 1 " ]] \
  && ok_t "s11 the sudoers line: once, valid, still cli-scoped, and an existing seat gets it on update" || bad_t "s11 sudoers" "$(cat "$TMP/line")"
grep -q 'agent _reconcile_sudoers' install.sh && ok_t "s12 the update runs that pass (install.sh)" || bad_t "s12 install.sh"
db "DELETE FROM agents_org;"; rm -rf "$TMP/chan/agent-dev" "$TMP/chan/agent-boss"; rm -f "$CONNECTORS_DIR"/telegram-{dev,boss,quiet}.env
eval "$sudo_orig"

echo "# LIVE: a request the real browser plugin wrote on this box, through the real passwd"
me=$(id -un)
live=""
if [[ "$me" == agent-* ]]; then
  LIVE_PASSWD=1
  d=$(_owner_ask_dir_of "$me")
  live=$(ls -1t "$d"/"$me"-*.json 2>/dev/null | grep -E "/${me}-[0-9a-f]{12}\.json$" | head -1)
fi
if [[ -n "$live" ]]; then
  lh="${live##*-}"; lh="${lh%.json}"
  ( _owner_ask_load "$live" ) >/dev/null 2>&1 \
    && ok_t "L1 $live (written by the installed plugin) validates against getent passwd" || bad_t "L1 live request" "$( (_owner_ask_load "$live") 2>&1)"
  ( _owner_ask_find "$lh" && [[ "$OA_DIR/$OA_ID.json" == "$live" ]] ) >/dev/null 2>&1 \
    && ok_t "L2 its 12-hex tail resolves back to that file over the live passwd" || bad_t "L2 live find" "$lh"
else
  printf 'skip - L1/L2: no browser ask on this box for %s (CI, or the plugin never stopped here)\n' "$me"
fi
LIVE_PASSWD=0

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
exit $(( FAIL > 0 ))
