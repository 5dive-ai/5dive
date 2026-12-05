#!/usr/bin/env bash
# DIVE-9971 — owner sends are plain text unless the caller opts into HTML.
#
# WHAT WENT WRONG. The knock card builds its text escaped, with the person's
# name in <b>…</b>, but `_mirror_send` never set parse_mode, so the owner read
# «<b>Theo at 5dive (…)</b> emailed Bo…» with the tags showing (lodar,
# 2026-12-04, through the gate notifier's bot).
#
#   N1  default: no parse_mode on the wire (every other send stays plain text);
#   N2  FIVEDIVE_NOTIFY_HTML=1: parse_mode=HTML is sent;
#   N3  a keyboard rejected under HTML: the keyboard-less retry sends the PLAIN
#       variant with parse_mode OFF (a name holding "<" cannot fail it);
#   N4  under HTML with no plain variant, the retry re-sends the same HTML text
#       and keeps parse_mode (today's retry shape, unchanged).
#
# Only `curl` is stubbed: `_mirror_send` and `_mirror_post` are the shipped code.
# Run: bash tests/notify_html_opt_in_unit.sh   (no root, no network)
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src
TMP=$(mktemp -d /tmp/notify-html.XXXXXX)

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh cmd_agent_runtime.sh; do
  source "$SRC/$f"
done
set +e
unset FIVEDIVE_NOTIFY_DRYRUN FIVEDIVE_NOTIFY_HTML FIVEDIVE_NOTIFY_SILENT
audit_log() { :; }
_mirror_log_button_reject() { :; }
ACCESS="$TMP/access.json"; printf '%s\n' '{"allowFrom":["999"]}' >"$ACCESS"

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

# The stub: one line per POST — parse_mode, keyboard present, the text sent.
# REJECT_MARKUP=1 makes a keyboard-bearing send fail with a 400.
SENT="$TMP/sent"; REJECT_MARKUP=0
curl() {
  local pm=none mk=n txt="" a
  while [[ $# -gt 0 ]]; do
    a="$1"; shift
    [[ "$a" == --data-urlencode ]] || continue
    a="$1"; shift
    case "$a" in
      parse_mode=*)    pm="${a#parse_mode=}" ;;
      reply_markup*)   mk=y ;;
      text@*)          txt=$(cat "${a#text@}") ;;
      text=*)          txt="${a#text=}" ;;
    esac
  done
  printf 'pm=%s mk=%s text=%s\n' "$pm" "$mk" "$txt" >>"$SENT"
  if [[ "$REJECT_MARKUP" == 1 && "$mk" == y ]]; then
    printf '%s' '{"ok":false,"error_code":400,"description":"Bad Request: fixture keyboard reject"}'
  else
    printf '%s' '{"ok":true,"result":{"message_id":7}}'
  fi
}
KB='{"inline_keyboard":[[{"text":"Allow","callback_data":"kn:1:allow:x"}]]}'

# N1
: >"$SENT"
_mirror_post tok 999 "" "<b>Theo</b> emailed Bo" "$ACCESS" "$KB" "Theo emailed Bo"
[[ "$MIRROR_POST_DELIVERED" == 1 && "$(cat "$SENT")" == "pm=none mk=y text=<b>Theo</b> emailed Bo" ]] \
  && ok_t "N1 default send carries no parse_mode (plain text, as every other owner send)" \
  || bad_t "N1 default" "$(cat "$SENT")"

# N2
: >"$SENT"
FIVEDIVE_NOTIFY_HTML=1 _mirror_post tok 999 "" "<b>Theo</b> emailed Bo" "$ACCESS" "$KB" "Theo emailed Bo"
[[ "$MIRROR_POST_DELIVERED" == 1 && "$(cat "$SENT")" == "pm=HTML mk=y text=<b>Theo</b> emailed Bo" ]] \
  && ok_t "N2 FIVEDIVE_NOTIFY_HTML=1 sends parse_mode=HTML, so <b> renders bold" \
  || bad_t "N2 html" "$(cat "$SENT")"

# N3
: >"$SENT"; REJECT_MARKUP=1
FIVEDIVE_NOTIFY_HTML=1 _mirror_post tok 999 "" "<b>Pat &lt;b&gt;</b> emailed Bo" "$ACCESS" "$KB" "Pat <b> emailed Bo"
N3_1=$(sed -n 1p "$SENT"); N3_2=$(sed -n 2p "$SENT")
[[ "$MIRROR_POST_DELIVERED" == 1 && "$(wc -l <"$SENT")" == 2 \
   && "$N3_1" == "pm=HTML mk=y text=<b>Pat &lt;b&gt;</b> emailed Bo" \
   && "$N3_2" == "pm=none mk=n text=Pat <b> emailed Bo" ]] \
  && ok_t "N3 keyboard rejected under HTML: the retry sends the plain variant with parse_mode off" \
  || bad_t "N3 html retry" "$(cat "$SENT")"

# N4
: >"$SENT"
FIVEDIVE_NOTIFY_HTML=1 _mirror_post tok 999 "" "<b>x</b>" "$ACCESS" "$KB"
[[ "$(sed -n 2p "$SENT")" == "pm=HTML mk=n text=<b>x</b>" ]] \
  && ok_t "N4 no plain variant: the retry re-sends the same HTML text with parse_mode kept" \
  || bad_t "N4 html retry without plain" "$(cat "$SENT")"
REJECT_MARKUP=0

printf '%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" == "0" ]]
