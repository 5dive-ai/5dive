#!/usr/bin/env bash
# DIVE-12236: what `--where='payload.<field> in [...]'` counts as a match: whole
# values only, in a form and in a JSON body, at any depth. Its sibling
# trigger_field_filter_unit.sh holds the option itself, the log and the repeats.
#
# Run: bash tests/trigger_field_match_unit.sh   (no root, no network).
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
amo(){ form "$1" "account[subdomain]=test" "message[add][0][id]=$2" "message[add][0][text]=${4:-hello $2}" "message[add][0][origin]=$3" "message[add][0][type]=incoming"; }
add max "$LINK" --auth=link --where='payload.origin == "pro.wappi.3"' >/dev/null 2>&1
add exact "$LINK" --auth=link --where='payload.message[add][0][origin] == "pro.wappi.3"' --where='payload.type == "incoming"' >/dev/null 2>&1
for v in pro.wappi.33 PRO.WAPPI.3 'pro.wappi.3 ' 'x","pro.wappi.3' 'pro_wappi_3' ''; do
  amo "$TMP/v" "near-${#v}-$RANDOM-0000000000" "$v"; chk "not the value: '$v'" filtered "$(outcome max "$TMP/v")"
done

# --- JSON, and bodies without the field ----------------------------------------------------
j(){ printf '%s' "$2" > "$TMP/j"; outcome "$1" "$TMP/j"; }
chk "JSON, top level" accepted "$(j max '{"origin":"pro.wappi.3","text":"j1"}')"
chk "JSON, nested, in a list" accepted "$(j max '[{"message":{"add":[{"origin":"pro.wappi.3"}]}}]')"
chk "JSON, the longer path" accepted "$(j exact '{"message":{"add":[{"origin":"pro.wappi.3","type":"incoming"}]}}')"
chk "the longer path elsewhere is not it" filtered "$(j exact '{"origin":"pro.wappi.3","type":"incoming"}')"
chk "every --where must match" filtered "$(j exact '{"message":{"add":[{"origin":"pro.wappi.3","type":"outgoing"}]}}')"
chk "an object is not its text" filtered "$(j max '{"origin":{"name":"pro.wappi.3"}}')"
add num "$LINK" --auth=link --where='payload.status_id in ["142","true"]' >/dev/null 2>&1
chk "a number and true compare as written" "accepted accepted filtered" "$(j num '{"status_id":142}') $(j num '{"status_id":true}') $(j num '{"status_id":1420}')"
chk "no such field" filtered "$(j max '{"text":"no channel"}')"
chk "the log says it was not in the call" 'filtered|filter mismatch: payload.origin is not in the call|null' "$(last max)"
chk "plain text has no fields" filtered "$(j max 'origin is pro.wappi.3')"
chk "a very deep body is still answered" filtered "$(j max "$(python3 -c 'print("{\"a\":"*600+"1"+"}"*600)')")"

# --- the old filters read the same way, and a wrong secret is never a filtered call ------------
add who "$LINK" --auth=link --where='actor == "service"' >/dev/null 2>&1
chk "an actor filter: filtered too" "filtered accepted" "$(j who '{"actor":"someone"}') $(j who '{"actor":"service"}')"
BAD="${LINK%?}0"; recv max "$TMP/j" "$BAD" >/dev/null 2>&1; chk "a wrong secret is refused before the filter" 6 "$?"

summary
(( F == 0 ))
