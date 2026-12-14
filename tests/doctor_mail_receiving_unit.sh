#!/usr/bin/env bash
# DIVE-10643 unit harness for doctor_check_mail_receiving.
#
# The bug it locks down: on teal-fox the box's own mail server could not take
# port 25 for 5.5 days (postfix held 127.0.0.1:25), 43 agent addresses got no
# mail, and `5dive doctor` had no mail check at all. The check reads the mail
# server's own word (mx.state) and how long its unit has run; no row at all on
# a box without the email plugin's server.
#
# No systemd: `systemctl` is a function; mx.state and server.json sit in a temp dir.
# Run: bash tests/doctor_mail_receiving_unit.sh
set -uo pipefail
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.."
SRC=src

eval "$(awk '/^doctor_add\(\) \{/,/^\}/' "$SRC/cmd_doctor.sh")"
eval "$(awk '/^doctor_check_mail_receiving\(\) \{/,/^\}/' "$SRC/cmd_doctor.sh")"
step() { :; }

TMP=$(mktemp -d)
PASS=0; FAIL=0
check() { # desc expected actual
  if [[ "$2" == "$3" ]]; then PASS=$((PASS+1)); echo "PASS: $1";
  else FAIL=$((FAIL+1)); echo "FAIL: $1 — expected [$2] got [$3]"; fi
}
export DOCTOR_MAIL_ETC="$TMP/etc" DOCTOR_MAIL_SPOOL="$TMP/spool"
mkdir -p "$TMP/etc" "$TMP/spool"

UNIT_STATE=active; STARTED_AGO=3600
systemctl() {
  case "$1" in
    is-active) echo "$UNIT_STATE"; [[ "$UNIT_STATE" == active ]] ;;
    show) date -d "@$(( $(date +%s) - STARTED_AGO ))" ;;
  esac
}
row() { DOCTOR_CHECKS='[]'; doctor_check_mail_receiving; jq -r '.[] | select(.name == "email-receiving") | "\(.severity)|\(.message)"' <<<"$DOCTOR_CHECKS"; }
rows() { DOCTOR_CHECKS='[]'; doctor_check_mail_receiving; jq 'length' <<<"$DOCTOR_CHECKS"; }

# A1 — no mail server on this box (no email plugin, or firm mailboxes only): no row.
check "A1 no server.json: no doctor row at all" "0" "$(rows)"

printf '{"domain":"box-1.5dive.app","agents":{},"signer":{"url":"x"}}' >"$TMP/etc/server.json"

# A2 — the teal-fox state: down for an hour behind a loopback-only holder.
printf 'down\t0.0.0.0:25\tanother program already holds port 25\n' >"$TMP/spool/mx.state"
r=$(row)
check "A2 down an hour: error" "error" "${r%%|*}"
check "A2b the reason, how long, and the one fix line" \
  "agent mail cannot come in for 60 min: another program already holds port 25 (0.0.0.0:25). Fix: sudo 5dive email server setup --5dive-app" "${r#*|}"

# A3 — down, but the server started a minute ago: within the grace, not an error.
STARTED_AGO=60; r=$(row)
check "A3 down one minute after start: not an error yet" "ok" "${r%%|*}"
STARTED_AGO=3600

# A4 — up on the box's outside addresses (the DIVE-10643 fix): ok.
printf 'up\t192.0.2.5:25 [2001:db8::5]:25\n' >"$TMP/spool/mx.state"
check "A4 up on the outside addresses: ok" "ok" "$(row | cut -d'|' -f1)"

# A5 — the mail server is not running at all: error with the fix.
UNIT_STATE=failed; r=$(row)
check "A5 unit failed: error" "error|agent mail cannot come in: the box's mail server is not running. Fix: sudo 5dive email server setup --5dive-app" "$r"
UNIT_STATE=activating
check "A5b unit restarting: not an error" "ok" "$(row | cut -d'|' -f1)"
UNIT_STATE=active

# A6 — own domain (no 5dive signer): the fix line drops --5dive-app.
printf '{"domain":"example.com","agents":{}}' >"$TMP/etc/server.json"
printf 'down\t0.0.0.0:25\tnot allowed to use port 25\n' >"$TMP/spool/mx.state"
r=$(row)
check "A6 own domain: fix without --5dive-app" "Fix: sudo 5dive email server setup" "${r##*. }"

echo
echo "$PASS passed, $FAIL failed"
(( FAIL == 0 ))
