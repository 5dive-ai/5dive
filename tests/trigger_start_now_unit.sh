#!/usr/bin/env bash
# DIVE-12113: `trigger add webhook --start-now`: the choice is per webhook, kept
# out of the group-writable database, and a call marks its task and starts the
# waiter. What the waiter and the tick do with the mark is graded in
# heartbeat_start_now_unit.sh.
#
# Run: bash tests/trigger_start_now_unit.sh   (no root, no network).
set -uo pipefail
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1
# shellcheck disable=SC1091
. tests/lib/trigger_link_fixture.sh
# Set here too: CI's verdict probe looks for the counter in this file.
P=0; F=0; S=0

marks(){ sq "SELECT COUNT(*) FROM task_prefs WHERE key LIKE 'start\_now\_%' ESCAPE '\\';"; }
flag(){ "$FIVE" trigger ls --json | jq -r --arg n "$1" '.data.triggers[]|select(.name==$n)|.start_now'; }
# The waiter is started through setsid: a stand-in records what it is asked to run.
mkdir "$TMP/bin"; printf '#!/bin/sh\nshift\necho "$2 $3 $4" >> "%s"\n' "$TMP/kicks" > "$TMP/bin/setsid"; chmod +x "$TMP/bin/setsid"; : > "$TMP/kicks"
export PATH="$TMP/bin:$PATH"

add fast "$LINK" --auth=link --start-now > "$TMP/a1"
add slow "$LINK" --auth=link > "$TMP/a2"
chk 'add says it starts at once' true "$(jq -r '.data.start_now' "$TMP/a1")"
chk 'without the flag it does not' false "$(jq -r '.data.start_now' "$TMP/a2")"
chk 'ls says so for each' true/false "$(flag fast)/$(flag slow)"
chk 'ls says this server can' true "$("$FIVE" trigger ls --json | jq -r '.data.can_start_now')"
chk 'the choice sits in the root-only folder, mode 600' 600 "$(stat -c %a "$STATE_DIR/triggers/secrets/fast.start")"
chk 'show says so' 1 "$("$FIVE" trigger show fast | grep -c '^starts at once = yes')"
printf '%s\n' "$LINK" | "$FIVE" trigger add github --name=gh --event=push --repo=a/b --assignee=alpha --secret-from-stdin --start-now >/dev/null 2>&1
chk 'a GitHub trigger does not take it' 3 "$?"

form "$TMP/m1" 'message[add][0][id]=m1' 'message[add][0][text]=Hello'
recv slow "$TMP/m1" "$LINK" > "$TMP/r0"
chk 'an ordinary webhook marks nothing and starts nobody' 'accepted/0/0' "$(jq -r '.data.outcome' "$TMP/r0")/$(marks)/$(wc -l < "$TMP/kicks")"
recv fast "$TMP/m1" "$LINK" > "$TMP/r1"
chk 'a call marks its own task' 1 "$(sq "SELECT COUNT(*) FROM task_prefs p JOIN tasks t ON p.key='start_now_'||t.id WHERE t.ident='$(jq -r .data.task "$TMP/r1")' AND t.created_by='trigger';")"
chk 'and starts the waiter for its agent' 'heartbeat start-now alpha' "$(cat "$TMP/kicks")"
recv fast "$TMP/m1" "$LINK" > "$TMP/r2"
chk 'a retry starts nothing again' 'duplicate/1/1' "$(jq -r '.data.outcome' "$TMP/r2")/$(marks)/$(wc -l < "$TMP/kicks")"
recv fast "$TMP/m1" "$NEW" > "$TMP/r3" 2>&1
chk 'a wrong link starts nothing' '1/1' "$(marks)/$(wc -l < "$TMP/kicks")"
"$FIVE" trigger rm fast --json >/dev/null
add fast "$LINK" --auth=link >/dev/null
chk 'a deleted webhook leaves the choice behind for nobody' false "$(flag fast)"
summary
(( F == 0 ))
