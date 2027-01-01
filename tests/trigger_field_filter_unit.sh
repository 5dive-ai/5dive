#!/usr/bin/env bash
# DIVE-12236: `trigger add webhook --where='payload.<field> in [...]'`: one link
# per agent, each taking only its own channel's calls.
#   * a call whose field has none of the values: success, no task, "filtered"
#   * what is filtered out never stands in the way of a call that matches, and
#     repeats are still dropped per webhook
#
# What counts as a match is graded in trigger_field_match_unit.sh.
#
# Run: bash tests/trigger_field_filter_unit.sh   (no root, no network).
set -uo pipefail
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.." || exit 1
# shellcheck disable=SC1091
. tests/lib/trigger_link_fixture.sh
# Set here too: CI's verdict probe looks for the counter in this file.
P=0; F=0; S=0

outcome(){ recv "$1" "$2" "$LINK" 2>/dev/null | jq -r '.data.outcome'; }
last(){ "$FIVE" trigger deliveries "$1" --json | jq -r '.data.deliveries[0]|"\(.outcome)|\(.error)|\(.task)"'; }
# --- add ------------------------------------------------------------------------------
add max "$LINK" --auth=link --where='payload.origin == "pro.wappi.3"' >/dev/null 2>&1; chk "one value" 0 "$?"
add two "$LINK" --auth=link --where='payload.origin in ["pro.wappi.tg", "instagram_business"]' >/dev/null 2>&1; chk "a short list" 0 "$?"
add all "$LINK" --auth=link >/dev/null 2>&1
add exact "$LINK" --auth=link --where='payload.message[add][0][origin] == "pro.wappi.3"' --where='payload.type == "incoming"' >/dev/null 2>&1
"$FIVE" trigger ls --json > "$TMP/ls.json"
chk "ls says this server can" true "$(jq -r '.data.can_filter_payload' "$TMP/ls.json")"
chk "ls gives each filter" '{} {"payload.message.add.0.origin":["pro.wappi.3"],"payload.type":["incoming"]} {"payload.origin":["pro.wappi.3"]} {"payload.origin":["pro.wappi.tg","instagram_business"]}' \
  "$(jq -r '[.data.triggers[].filters]|join(" ")' "$TMP/ls.json")"
for bad in 'payload. == "x"' 'payload.origin in []' 'payload.origin == x' 'payload.origin != "x"' 'payload.origin =~ "x.*"' 'payload.a b == "x"' \
  'payload.origin in ["a","b"' "payload.origin in [$(printf '"v",%.0s' {1..20})\"v\"]" 'payload.origin == "a" or "b"' $'payload.origin == "a\tb"'; do
  add refused "$LINK" --auth=link --where="$bad" > "$TMP/bad" 2>&1
  chk "refused in the frozen words: ${bad:0:30}" 31 "$?$(has "$(cat "$TMP/bad")" 'unsupported --where')"
done
add refused "$LINK" --where='payload.origin == "a"' --where='payload[origin] == "b"' >/dev/null 2>&1; chk "payload[origin] is not a spelling we take" 3 "$?"
add refused "$LINK" --where='payload.a.b == "a"' --where='payload.a[b] == "b"' >/dev/null 2>&1; chk "one field twice is refused" 3 "$?"
printf '%s\n' "$LINK" | "$FIVE" trigger add github --name=gh --event=issues.labeled --repo=a/b --assignee=alpha \
  --where='payload.origin == "a"' --secret-from-stdin >/dev/null 2>&1; chk "GitHub takes no payload field" 3 "$?"

# --- amoCRM's form ----------------------------------------------------------------------
amo(){ form "$1" "account[subdomain]=test" "message[add][0][id]=$2" "message[add][0][text]=${4:-hello $2}" "message[add][0][origin]=$3" "message[add][0][type]=incoming"; }
amo "$TMP/m" 0a1b2c3d-31ed-41af-a123-c0f115040001 pro.wappi.3
amo "$TMP/i" 0a1b2c3d-31ed-41af-a123-c0f115040002 instagram_business
chk "MAX message: each webhook by its own channel" "accepted filtered accepted accepted" "$(outcome max "$TMP/m") $(outcome two "$TMP/m") $(outcome all "$TMP/m") $(outcome exact "$TMP/m")"
chk "Instagram message: the same" "filtered accepted accepted filtered" "$(outcome max "$TMP/i") $(outcome two "$TMP/i") $(outcome all "$TMP/i") $(outcome exact "$TMP/i")"
chk "five tasks, none for a filtered call" 5 "$(tasks_now)"
chk "the log says filtered, and the value it had" 'filtered|filter mismatch: payload.origin is "instagram_business"|null' "$(last max)"
chk "a repeat is dropped on the webhook that took it" duplicate "$(outcome two "$TMP/i")"
chk "a repeat of a filtered call is filtered again" filtered "$(outcome max "$TMP/i")"
chk "and neither made a task" 5 "$(tasks_now)"
form "$TMP/said" 'message[add][0][id]=0a1b2c3d-31ed-41af-a123-c0f115040003' 'message[add][0][text]=origin=pro.wappi.3&message[add][0][origin]=pro.wappi.3' 'message[add][0][origin]=instagram_business'
chk "what a customer writes is not a field" filtered "$(outcome max "$TMP/said")"
# A short id counts with the text: the same pair on another channel is another message.
amo "$TMP/s1" 7 instagram_business hi; amo "$TMP/s2" 7 pro.wappi.3 hi
chk "a filtered call does not make the next one a repeat" "filtered accepted" "$(outcome max "$TMP/s1") $(outcome max "$TMP/s2")"
form "$TMP/both" 'message[add][0][origin]=instagram_business' 'message[add][0][text]=a' 'message[add][1][origin]=pro.wappi.3' 'message[add][1][text]=b'
chk "two channels in one call: one match is enough" accepted "$(outcome max "$TMP/both")"

"$FIVE" trigger disable two >/dev/null 2>&1; amo "$TMP/off" 0a1b2c3d-31ed-41af-a123-c0f115040009 instagram_business
chk "switched off: ignored, as before" ignored "$(outcome two "$TMP/off")"

# --- over HTTP: a 2xx, so the sender does not try again ------------------------------------------
PORT="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')"
sed 's/^LINK_ANSWER_S = 1\.5$/LINK_ANSWER_S = 25/' "$FIVE" > "$TMP/patient"; chmod +x "$TMP/patient"
"$TMP/patient" trigger serve --listen="127.0.0.1:$PORT" --once >/dev/null 2>&1 & SRV=$!
chk "HTTP: 202, filtered" "202 filtered" "$(python3 - "$PORT" "/hooks/max/$LINK" "$TMP/i" <<'PY'
import json, sys, time, urllib.request
port, path, f = sys.argv[1:]
for _ in range(100):
    try:
        r = urllib.request.urlopen(urllib.request.Request("http://127.0.0.1:%s%s" % (port, path), data=open(f, "rb").read(), method="POST"), timeout=30)
        print(r.status, json.loads(r.read())["data"]["outcome"]); break
    except ConnectionError: time.sleep(.1)
    except urllib.error.URLError: time.sleep(.1)
PY
)"
kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null
summary
(( F == 0 ))
