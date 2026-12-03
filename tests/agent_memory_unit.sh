#!/usr/bin/env bash
# DIVE-9578 isolated unit harness for `5dive agent memory <name> [--forget=<id>]`:
# the app's «What {name} remembers». A throwaway Claude Code seat gets a few
# memory facts in two project folders; the arms read the list back (fact text,
# newest first, no file names, indexes not listed), delete one fact by id and
# grep the store and its index for it, and check other harnesses say the memory
# cannot be shown instead of reading as empty.
# DIVE-9859 adds --search: every fact in the whole store holding every word.
# Run: bash tests/agent_memory_unit.sh (no root, no network).
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src
TMP="$(mktemp -d /tmp/agent-memory-unit.XXXXXX)"
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh cmd_agent_memory.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
REGISTRY="$TMP/agents.json"
printf '{"agents":{"ann":{"type":"claude"},"cody":{"type":"codex"},"eve":{"type":"claude"}}}\n' >"$REGISTRY"
export AGENT_HOME_ROOT="$TMP/home"
M1="$AGENT_HOME_ROOT/agent-ann/.claude/projects/-work/memory"
M2="$AGENT_HOME_ROOT/agent-ann/.claude/projects/-shop/memory"
mkdir -p "$M1" "$M2" "$AGENT_HOME_ROOT/agent-eve"
SENT="$TMP/sent.log"; : >"$SENT"
cmd_send() { printf '%s\n' "$*" >>"$SENT"; }
set +e
PASS=0; FAIL=0
t() { if [[ "$2" == "$3" ]]; then PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; else FAIL=$((FAIL+1)); printf 'FAIL - %s\n   want: %s\n   got:  %s\n' "$1" "$2" "$3"; fi; }
mem() { ( JSON_MODE=1; cmd_agent_memory "$@" ) 2>"$TMP/err"; }
rc_of() { ( JSON_MODE=1; cmd_agent_memory "$@" ) >/dev/null 2>&1; echo $?; }

printf -- '---\nname: pays-on-5th\ndescription: "The client pays invoices on the 5th"\nmetadata:\n  type: project\n---\n\nAcme pays on the 5th.\n' >"$M1/project_pays_on_5th.md"
printf -- '---\nname: owner-likes-short\ndescription: Owner wants **short** replies, see [[pays-on-5th]]\nmetadata:\n  type: feedback\n---\nShort.\n' >"$M1/feedback_owner_likes_short.md"
printf '# Shop opens at 9\n\nThe shop opens at 9 on weekdays.\n' >"$M2/shop_hours.md"
printf -- '- [Pays on 5th](project_pays_on_5th.md) — invoices\n- [Short](feedback_owner_likes_short.md) — replies\n' >"$M1/MEMORY.md"
printf -- '- `project_pays_on_5th` overflow\n- keep me\n' >"$M1/index_more.md"
touch -d '2026-11-01' "$M1/project_pays_on_5th.md"
touch -d '2026-11-10' "$M2/shop_hours.md"
touch -d '2026-11-20' "$M1/feedback_owner_likes_short.md"

# 1. the list: every fact, newest first, the fact's words and never a file name
out=$(mem ann --json)
t "list: ok"                       "true"   "$(jq '.ok' <<<"$out")"
t "list: supported"                "true"   "$(jq '.data.supported' <<<"$out")"
t "list: three facts (indexes are not facts)" "3" "$(jq '.data.total' <<<"$out")"
t "list: newest first, both folders" \
  '["Owner wants short replies, see pays-on-5th","Shop opens at 9","The client pays invoices on the 5th"]' \
  "$(jq -c '[.data.items[].text]' <<<"$out")"
t "list: no file name or path leaves the box" "none" \
  "$(grep -qE '\.md|/memory|project_|rel' <<<"$out" && echo leaked || echo none)"
t "list: ids are 16 hex"           "true"   "$(jq '[.data.items[].id|test("^[0-9a-f]{16}$")]|all' <<<"$out")"
t "list: type kept"                "feedback" "$(jq -r '.data.items[0].type' <<<"$out")"

# 2. forget one: the file and every index line pointing at it go; the rest stay
id=$(jq -r '.data.items[2].id' <<<"$out")
fo=$(mem ann --forget="$id" --json)
t "forget: ok"                     "true"   "$(jq '.ok' <<<"$fo")"
t "forget: names the fact"         "The client pays invoices on the 5th" "$(jq -r '.data.text' <<<"$fo")"
t "forget: file gone"              "gone"   "$([[ -e "$M1/project_pays_on_5th.md" ]] && echo there || echo gone)"
t "forget: grep finds it nowhere in the store" "0" \
  "$(grep -rl 'pays invoices on the 5th\|project_pays_on_5th' "$AGENT_HOME_ROOT/agent-ann/.claude/projects" | wc -l | tr -d ' ')"
t "forget: other index lines kept" "1"      "$(grep -c 'feedback_owner_likes_short.md' "$M1/MEMORY.md")"
t "forget: overflow index keeps its other lines" "1" "$(grep -c 'keep me' "$M1/index_more.md")"
t "forget: the other facts stay"   "2"      "$(mem ann --json | jq '.data.total')"
t "forget: the running agent is told" "1"   "$(grep -c '^ann --from=owner-app --message=Your owner deleted this from your memory in the app: «The client pays invoices on the 5th»' "$SENT")"
t "forget again: not found"        "$E_NOT_FOUND" "$(rc_of ann --forget="$id")"

# 2b. a fact whose name: is not its file name, indexed by the name the way the
#     router's newest-atoms lines are (- `<name>` — <fact>): forget drops that
#     line and a [[<name>]] entry too, and keeps a line that only mentions it
printf -- '---\nname: owner-home-address\ndescription: Owner lives at 12 Elm St\nmetadata:\n  type: user\n---\nHome.\n' >"$M1/user_owner_home_address.md"
printf -- '- `owner-home-address` — Owner lives at 12 Elm St\n- see `owner-home-address` for where to ship — keep me too\n' >>"$M1/MEMORY.md"
printf -- '  * [[owner-home-address]] — Elm St again\n' >>"$M1/index_more.md"
hid=$(mem ann --json | jq -r '.data.items[] | select(.text == "Owner lives at 12 Elm St") | .id')
t "forget by name: ok"             "true"   "$(mem ann --forget="$hid" --json | jq '.ok')"
t "forget by name: fact text gone from MEMORY.md" "0" "$(grep -c 'Owner lives at 12 Elm St' "$M1/MEMORY.md")"
t "forget by name: [[name]] entry gone from overflow" "0" "$(grep -c 'Elm St again' "$M1/index_more.md")"
t "forget by name: a line that only mentions it is kept" "1" "$(grep -c 'keep me too' "$M1/MEMORY.md")"
t "forget by name: unrelated index lines kept" "1 1" \
  "$(grep -c 'feedback_owner_likes_short.md' "$M1/MEMORY.md") $(grep -c 'keep me$' "$M1/index_more.md")"
t "forget by name: the name never left the box" "none" \
  "$(grep -q 'owner-likes-short' <<<"$(mem ann --json)" && echo leaked || echo none)"

# 3. refusals: a forged id, a path, an unknown agent
t "forget: a made-up id matches nothing" "$E_NOT_FOUND" "$(rc_of ann --forget=0123456789abcdef)"
t "forget: a path is refused"      "$E_VALIDATION" "$(rc_of ann --forget=../../etc/passwd)"
t "unknown agent refused"          "$E_NOT_FOUND" "$(rc_of zed)"
t "bad name refused"               "$E_VALIDATION" "$(rc_of 'A;b')"

# 4. other harnesses and empty stores say so
co=$(mem cody --json)
t "codex: not supported, named"    "false codex" "$(jq -r '"\(.data.supported) \(.data.harness)"' <<<"$co")"
t "codex: forget refused"          "$E_VALIDATION" "$(rc_of cody --forget=0123456789abcdef)"
t "empty claude seat: supported, zero" "true 0" "$(mem eve --json | jq -r '"\(.data.supported) \(.data.total)"')"

# 5. prose mode shows the fact, not the file
pr=$(JSON_MODE=0 cmd_agent_memory ann 2>&1)
t "prose: header"                  "What ann remembers (2, newest first):" "$(head -1 <<<"$pr")"

# 6. search (DIVE-9859): the WHOLE store, not the newest batch the list shows.
#    A store bigger than the list's cap: the one fact holding "zebra" is the
#    oldest, so the list never shows it; the search does, and forget takes its id.
S="$AGENT_HOME_ROOT/agent-sam/.claude/projects/-big/memory"
mkdir -p "$S"
jq '.agents.sam = {"type":"claude"}' "$REGISTRY" >"$TMP/r2" && mv "$TMP/r2" "$REGISTRY"
for i in $(seq 1 305); do
  printf -- '---\nname: f%s\ndescription: Routine fact number %s\n---\n' "$i" "$i" >"$S/f$i.md"
  touch -d "@$((1700000000 + i * 60))" "$S/f$i.md"
done
printf -- '---\nname: zoo\ndescription: The zebra crossing is by the Shop door\n---\nzebra\n' >"$S/zoo.md"
touch -d '@1600000000' "$S/zoo.md"
printf -- '---\nname: dup1\ndescription: Always send the Invoice before noon\n---\n' >"$S/dup1.md"
printf -- '---\nname: dup2\ndescription: invoices go out before 12, every time\n---\n' >"$S/dup2.md"
printf -- '---\nname: dup3\ndescription: Send INVOICES early on Fridays\n---\n' >"$S/dup3.md"
printf -- '---\nname: ru\ndescription: Клиент платит СЧЁТ пятого числа\n---\n' >"$S/ru.md"
printf -- '---\nname: hidden\ndescription: A plain line\n---\nthe body says zebra too\n' >"$S/hidden.md"
touch -d '@1600000100' "$S/dup1.md"; touch -d '@1600000200' "$S/dup2.md"; touch -d '@1600000300' "$S/dup3.md"
touch -d '@1600000050' "$S/ru.md" "$S/hidden.md"
long="$(printf 'word%.0s ' $(seq 1 60))needle at the very end"
printf -- '---\nname: long\ndescription: %s\n---\n' "$long" >"$S/long.md"
touch -d '@1600000010' "$S/long.md"
lst=$(mem sam --json)
t "search: the list is capped, so the old fact is not in it" "312 300 0" \
  "$(jq -r '"\(.data.total) \(.data.items|length) \([.data.items[].text|select(test("zebra"))]|length)"' <<<"$lst")"
sr=$(mem sam --search=zebra --json)
t "search: ok"                     "true"   "$(jq '.ok' <<<"$sr")"
t "search: finds the fact older than the newest batch" '["The zebra crossing is by the Shop door"]' "$(jq -c '[.data.items[].text]' <<<"$sr")"
t "search: matched and total"      "1 312 zebra" "$(jq -r '"\(.data.matched) \(.data.total) \(.data.query)"' <<<"$sr")"
t "search: the hidden body is never searched" "0" "$(jq '[.data.items[].text|select(.=="A plain line")]|length' <<<"$sr")"
t "search: no file name or path leaves the box" "none" \
  "$(grep -qE '\.md|/memory|"rel"|"name"|zoo' <<<"$sr" && echo leaked || echo none)"
t "search: any case, inside longer words, newest first: every copy of a lesson" \
  '["Send INVOICES early on Fridays","invoices go out before 12, every time","Always send the Invoice before noon"]' \
  "$(mem sam --search=INVOICE --json | jq -c '[.data.items[].text]')"
t "search: every word, any order" '["Always send the Invoice before noon"]' \
  "$(mem sam --search='noon   invoice' --json | jq -c '[.data.items[].text]')"
t "search: the query is tidied"    "noon invoice" "$(mem sam --search='  noon   invoice ' --json | jq -r '.data.query')"
t "search: Unicode case (Russian)" '["Клиент платит СЧЁТ пятого числа"]' \
  "$(mem sam --search='счёт' --json | jq -c '[.data.items[].text]')"
t "search: past the list's 240-character cut" "1" "$(mem sam --search=needle --json | jq '.data.matched')"
t "search: no match is an empty list, not an error" "true 0 0" \
  "$(mem sam --search=platypus --json | jq -r '"\(.ok) \(.data.matched) \(.data.items|length)"')"
many=$(mem sam --search=routine --json)
t "search: many matches keep the cap, matched is the full count" "305 300 Routine fact number 305" \
  "$(jq -r '"\(.data.matched) \(.data.items|length) \(.data.items[0].text)"' <<<"$many")"
zid=$(jq -r '.data.items[0].id' <<<"$sr")
t "search: forget takes the id a search gave" "true" "$(mem sam --forget="$zid" --json | jq '.ok')"
t "search: the fact is gone from the store" "0" "$(grep -rl 'zebra crossing' "$S" | wc -l | tr -d ' ')"
t "search: and from the next search" "0" "$(mem sam --search=zebra --json | jq '.data.matched')"
t "search: empty text refused"     "$E_VALIDATION" "$(rc_of sam --search='   ')"
t "search: 100 Russian letters pass (bytes, not the locale's characters)" "0" "$(rc_of sam --search="$(printf 'я%.0s' $(seq 1 100))")"
t "search: over 400 bytes refused" "$E_VALIDATION" "$(rc_of sam --search="$(printf 'x%.0s' $(seq 1 401))")"
t "search: with forget refused"    "$E_USAGE" "$(rc_of sam --search=x --forget=0123456789abcdef)"
t "search: codex says not supported" "false codex" "$(mem cody --search=x --json | jq -r '"\(.data.supported) \(.data.harness)"')"
ps=$(JSON_MODE=0 cmd_agent_memory sam --search=invoice 2>&1)
t "search prose: header"           "3 of sam's 311 notes match \"invoice\" (newest first):" "$(head -1 <<<"$ps")"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
