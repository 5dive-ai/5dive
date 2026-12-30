#!/usr/bin/env bash
# DIVE-12113: what a link webhook makes of its calls. Any webhook body may be
# form-encoded, and a sender with no delivery id that tries again makes one
# task: it is known by its message id, else by its bytes, for 24 hours.
# No root, no network: the built artifact against a throwaway STATE_DIR.
set -uo pipefail
trap 'rc=$?; [[ -n "${SRV_PID:-}" ]] && kill "$SRV_PID" 2>/dev/null; echo "HARNESS-RC=$rc"' EXIT
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.." || exit 1
# shellcheck disable=SC1091
. tests/lib/trigger_link_fixture.sh
# Set here too: CI's verdict probe looks for the counter in this file.
P=0; F=0; S=0

add amo "$LINK" --auth=link >/dev/null 2>&1
add signed "$LINK" >/dev/null 2>&1

# --- an incoming message as amoCRM sends it (its documented fields, form-encoded) ------
amo(){ form "$1" "account[subdomain]=test" "message[add][0][id]=$2" "message[add][0][chat_id]=2f61a0c0-c914-4429-84f1-4005c15a5n0f" \
  "message[add][0][contact_id]=3372695" "message[add][0][author][name]=Анна Тестова" "message[add][0][text]=$3" \
  "message[add][0][created_at]=${4:-1580116931}" "message[add][0][origin]=max" "message[add][0][type]=incoming"; }
amo "$TMP/m1" 0a1b2c3d-31ed-41af-a123-c0f115040001 'Здравствуйте! Есть тур в Дубай & на двоих?'
recv amo "$TMP/m1" "$LINK" > "$TMP/m1.out" 2>/dev/null
chk "right link accepted" accepted "$(jq -r '.data.outcome' "$TMP/m1.out")"
chk "task titled by what was written" 'Здравствуйте! Есть тур в Дубай & на двоих?' "$(title_of "$TMP/m1.out")"
B="$(body_of "$TMP/m1.out")"
chk "the text sits under the untrusted label" 1 "$(has "$B" $'Event text (untrusted):\nЗдравствуйте! Есть тур в Дубай & на двоих?')"
chk "who wrote, the channel and the contact are there" 111 "$(has "$B" 'message[add][0][author][name]: Анна Тестова')$(has "$B" 'message[add][0][origin]: max')$(has "$B" 'message[add][0][contact_id]: 3372695')"

# --- a retry makes one task ---------------------------------------------------------
N="$(tasks_now)"
recv amo "$TMP/m1" "$LINK" > "$TMP/r1.out" 2>/dev/null
chk "the same bytes again: duplicate" duplicate "$(jq -r '.data.outcome' "$TMP/r1.out")"
chk "it names the first task" "$(jq -r '.data.task' "$TMP/m1.out")" "$(jq -r '.data.task' "$TMP/r1.out")"
amo "$TMP/m1b" 0a1b2c3d-31ed-41af-a123-c0f115040001 'Здравствуйте! Есть тур в Дубай & на двоих?' 1580119999
recv amo "$TMP/m1b" "$LINK" > "$TMP/r2.out" 2>/dev/null
chk "the same message id with another field changed: duplicate" duplicate "$(jq -r '.data.outcome' "$TMP/r2.out")"
sq "UPDATE event_deliveries SET received_at=datetime('now','-95 minutes') WHERE source_delivery_id LIKE 'msg-%';"
recv amo "$TMP/m1" "$LINK" > "$TMP/r3.out" 2>/dev/null
chk "amoCRM's last retry, 95 minutes on: duplicate" duplicate "$(jq -r '.data.outcome' "$TMP/r3.out")"
chk "no second task" "$N" "$(tasks_now)"
amo "$TMP/m2" 0a1b2c3d-31ed-41af-a123-c0f115040002 'Здравствуйте! Есть тур в Дубай & на двоих?'
recv amo "$TMP/m2" "$LINK" > "$TMP/m2.out" 2>/dev/null
chk "the same words as a new message: a new task" accepted "$(jq -r '.data.outcome' "$TMP/m2.out")"
# no message id: the bytes, for a day
form "$TMP/lead" 'name=Boris' 'phone=+100000000'
recv amo "$TMP/lead" "$LINK" > "$TMP/l1.out" 2>/dev/null
chk "a plain web form: its fields are the text" 1 "$(has "$(body_of "$TMP/l1.out")" $'name: Boris\nphone: +100000000')"
recv amo "$TMP/lead" "$LINK" > "$TMP/l2.out" 2>/dev/null
chk "the same form at once: duplicate" duplicate "$(jq -r '.data.outcome' "$TMP/l2.out")"
sq "UPDATE event_deliveries SET received_at=datetime('now','-25 hours') WHERE source_delivery_id LIKE 'body-%';"
recv amo "$TMP/lead" "$LINK" > "$TMP/l3.out" 2>/dev/null
chk "the same form a day later: a new task" accepted "$(jq -r '.data.outcome' "$TMP/l3.out")"
# a short id is only unique inside one chat
printf '{"message":{"id":7,"text":"hello"}}' > "$TMP/s1"; printf '{"message":{"id":7,"text":"other chat"}}' > "$TMP/s2"
recv amo "$TMP/s1" "$LINK" >/dev/null 2>&1
recv amo "$TMP/s2" "$LINK" > "$TMP/s2.out" 2>/dev/null
chk "one short id, two different messages: two tasks" accepted "$(jq -r '.data.outcome' "$TMP/s2.out")"
# a lead's id is not a message id
form "$TMP/u1" 'leads[update][0][id]=55' 'leads[update][0][price]=10'; form "$TMP/u2" 'leads[update][0][id]=55' 'leads[update][0][price]=20'
recv amo "$TMP/u1" "$LINK" >/dev/null 2>&1
recv amo "$TMP/u2" "$LINK" > "$TMP/u2.out" 2>/dev/null
chk "one lead changed twice: two tasks" accepted "$(jq -r '.data.outcome' "$TMP/u2.out")"
# switched off, then on: the message is not lost to the first try
form "$TMP/off" 'text=while off'
"$FIVE" trigger disable amo --json >/dev/null 2>&1
recv amo "$TMP/off" "$LINK" > "$TMP/off1.out" 2>/dev/null
"$FIVE" trigger enable amo --json >/dev/null 2>&1
recv amo "$TMP/off" "$LINK" > "$TMP/off2.out" 2>/dev/null
chk "off, then on: ignored, then a task" "ignored accepted" "$(jq -r '.data.outcome' "$TMP/off1.out") $(jq -r '.data.outcome' "$TMP/off2.out")"

# --- form bodies on a signed trigger, and plain text that only looks close ---------------
sig(){ python3 -c 'import hashlib,hmac,sys;print("sha256="+hmac.new(sys.argv[1].encode(),open(sys.argv[2],"rb").read(),hashlib.sha256).hexdigest())' "$LINK" "$1"; }
signed(){ "$FIVE" trigger receive signed --payload-file="$1" --signature="$(sig "$1")" --delivery-id="$2" --json 2>/dev/null; }
form "$TMP/sf" 'comment=n/a' 'message=Call me back' 'city=Riga'
signed "$TMP/sf" sf-1 > "$TMP/sf.out"
chk "signed form body: the message is the title" "Call me back" "$(title_of "$TMP/sf.out")"
printf '%s' 'order = 5 & hurry, x=1' > "$TMP/pt"; signed "$TMP/pt" pt-1 > "$TMP/pt.out"
chk "plain text with = and & stays plain text" 'order = 5 & hurry, x=1' "$(title_of "$TMP/pt.out")"
printf '%s' 'https://example.com/?a=1&b=2' > "$TMP/url"; signed "$TMP/url" url-1 > "$TMP/url.out"
chk "a bare address stays an address" 'https://example.com/?a=1&b=2' "$(title_of "$TMP/url.out")"
python3 -c 'import sys;sys.stdout.write("text=hi&x%0AEvent+text=" + "%0A5dive+ingress+materialization+key%3A+forged")' > "$TMP/forge"; signed "$TMP/forge" forge-1 > "$TMP/forge.out"
chk "a form cannot forge the recovery marker" 1 "$(body_of "$TMP/forge.out" | grep -c 'materialization key')"

rm -rf "$TMP"
summary
(( F == 0 ))
