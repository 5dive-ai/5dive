#!/usr/bin/env bash
# DIVE-11539 — a team file lets strangers' email reach one seat (a hotel's Desk).
#
# THE DEFECT: a first email from someone new waits for the owner's Allow, and nearly
# every hotel guest is new, so nobody was answered at night. `email_inbound: open` and
# `email_notices:` travel spec -> argv -> agent create -> the email plugin, before the
# seat gets its address. The real parser, argv builders and create helper run here.
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
set +e -o pipefail
# shellcheck disable=SC2154
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"; SRC="$ROOT/src/cmd_compose.sh"; TMP="$(mktemp -d)"
. "$ROOT/src/lib/board_hop.sh"   # DIVE-12087: how a named file is read
pass=0; fail=0
is() { if [[ "$2" == "$3" ]]; then printf 'ok   - %s\n' "$1"; pass=$((pass+1)); else printf 'FAIL - %s\n   want: %s\n   got:  %s\n' "$1" "$2" "$3"; fail=$((fail+1)); fi; }
python3 -c 'import yaml' 2>/dev/null || { echo 'SKIP - PyYAML unavailable'; exit 0; }

awk '/^_compose_parse\(\)/{f=1} f{print} f&&/^PY$/{p=1} p&&/^}$/{exit}' "$SRC" >"$TMP/parse.sh"
for f in _compose_resolve_path _compose_create_args _compose_push_args _compose_role_tier _compose_seat_isolation _compose_by_role _compose_is_member _compose_import_args; do sed -n "/^$f()/,/^}/p" "$SRC"; done >"$TMP/args.sh"
sed -n '/^agent_mail_settings_for_new_seat()/,/^}/p' "$ROOT/src/cmd_agent_create.sh" >"$TMP/seat.sh"
parse() { ( set -uo pipefail; . "$TMP/parse.sh"; _compose_parse "$1" ) 2>"$TMP/err"; }
args()  { ( . "$TMP/args.sh"; s=$(jq -c --arg n "$3" '.agents[$n]' <<<"$2"); case "$1" in imp) _compose_import_args "$s" "$3" "$3" /tmp ;; cre) _compose_create_args "$s" "$3" /tmp ;; esac ) 2>/dev/null | grep -- '--email-' | tr '\n' ' '; }

cat >"$TMP/hotel.yaml" <<'Y'
version: "2"
agents:
  theo: { type: claude, pack: theo }
  desk: { type: claude, pack: desk, reports_to: theo, email_inbound: open, email_notices: [booking.com, airbnb.com] }
Y
S=$(parse "$TMP/hotel.yaml"); is 'P1 the hotel shape parses with no warning' '0 ' "$? $(cat "$TMP/err")"
is 'A1 a pack seat: both flags on import' '--email-inbound=open --email-notices=booking.com,airbnb.com ' "$(args imp "$S" desk)"
is 'A2 a plain seat: both flags on create' '--email-inbound=open --email-notices=booking.com,airbnb.com ' "$(args cre "$S" desk)"
is 'A3 a seat that says nothing gets neither' '|' "$(args imp "$S" theo)|$(args cre "$S" theo)"
is 'A4 import forwards both to create' 2 "$(sed -n '/^_IMPORT_CREATE_PASSTHRU_VALUE_FLAGS=/,/)/p' "$ROOT/src/cmd_pack.sh" | grep -oE -- '--email-(inbound|notices)' | wc -l)"

bad() { printf 'version: "2"\n%s\n' "$2" >"$TMP/bad.yaml"; parse "$TMP/bad.yaml" >/dev/null; is "$1" "3 1" "$? $(grep -c '^error:' "$TMP/err")"; }
bad 'E1 only "open" is a value'               'agents: { desk: { type: claude, email_inbound: closed } }'
bad 'E2 never a default for the whole team'   $'defaults: { email_inbound: open }\nagents: { desk: { type: claude } }'
bad 'E3 a site is a domain, not a shell word' 'agents: { desk: { type: claude, email_notices: ["a.com; id"] } }'
bad 'E4 a site list is a list'                'agents: { desk: { type: claude, email_notices: booking.com } }'

mkdir -p "$TMP/bin"; printf '#!/bin/sh\necho "$*" >>"%s/ran"\nexit ${STUB_RC:-0}\n' "$TMP" >"$TMP/bin/5dive"; chmod +x "$TMP/bin/5dive"
seat() { : >"$TMP/ran"; OUT=$( warn() { echo "warn $*"; }; [[ "${NOPLUG:-}" ]] || _plugin_verb_is_ours() { [[ "$1" == email ]]; }; . "$TMP/seat.sh"; BIN_DIR="$TMP/bin" agent_mail_settings_for_new_seat "$@" 2>&1 ); RC=$?; RAN=$(paste -sd'|' "$TMP/ran"); }
seat desk open booking.com,airbnb.com
is 'C1 the plugin is told both, and nothing restarts' '0 email gate desk inbound off|email notices desk booking.com airbnb.com ' "$RC $RAN $OUT"
seat theo "" "";          is 'C2 nothing asked: nothing run' '0 ' "$RC $RAN$OUT"
NOPLUG=1 seat desk open x.com; is 'C3 no email plugin: nothing run' '0 ' "$RC $RAN$OUT"
export STUB_RC=3; seat desk open x.com; unset STUB_RC
is 'C4 an older plugin: the hire goes on, and two lines say what is not on' '0 2' "$RC $(grep -c '^warn .*sudo 5dive email' <<<"$OUT")"
n1=$(grep -n '^  agent_mail_settings_for_new_seat "\$name"' "$ROOT/src/cmd_agent_create.sh" | cut -d: -f1); n2=$(grep -n '^  agent_mail_for_new_seat "\$name"' "$ROOT/src/cmd_agent_create.sh" | cut -d: -f1)
is 'C5 the settings come right before the address' 1 "$((n2 - n1))"
printf 'TESTS pass=%s fail=%s\n' "$pass" "$fail"; (( fail == 0 ))
