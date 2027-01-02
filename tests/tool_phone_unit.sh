#!/usr/bin/env bash
# DIVE-9982: `5dive tool phone status|set|off <agent>` — the number an agent
# answers and calls from, which the app's Phone row reads.
#   * no record: number null, and which phone tools hold a key
#   * set: E.164 only (spaces/dashes dropped), a known platform only, 644 file
#   * off: the record is gone; set/off are root-only; an unknown agent is refused
# Isolation: src/ sourced into a throwaway state + connectors dir; no root, no network.
# Run: bash tests/tool_phone_unit.sh
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
TMP="$(mktemp -d /tmp/tool-phone-unit.XXXXXX)"
export FIVEDIVE_CONNECTOR_DIR="$TMP/connectors"
export TOOL_PHONE_DIR="$TMP/phone"
mkdir -p "$FIVEDIVE_CONNECTOR_DIR"
export FIVEDIVE_TAILSCALE_BIN="$TMP/no-tailscale"

export FIVE_TOOL_TRY_BASE="http://127.0.0.1:1"   # never a real service (DIVE-12303)
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh cmd_tool.sh; do
  # shellcheck source=/dev/null
  source "src/$f"
done
TOOLS_WRITE_LOCK="$TMP/lock"
TOOL_GCLOUD_CONFIG="$TMP/gcloud"
ROOT=1
require_root() { (( ROOT )) || fail "$E_PERMISSION" "must run as root"; }
registry_read() { printf '{"agents":{"bo":{"type":"claude"},"ann":{"type":"codex"}}}'; }
JSON_MODE=1
set +e

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
run() { ( cmd_tool "$@" ) 2>&1; }
field() { jq -c "$1" 2>/dev/null <<<"$2"; }

# --- P1: no record, no key -> number null, tools [] ---------------------------
out=$(run phone status bo --json); rc=$?
[[ $rc -eq 0 && "$(field '.data.number' "$out")" == null && "$(field '.data.tools' "$out")" == '[]' ]] \
  && ok_t "P1 no record: number null, no phone tool" || bad_t "P1" "rc=$rc $out"

# --- P2: a phone tool's key shows in tools; a non-phone key does not ----------
printf 'rk_FAKE_retell\n' | run set retell >/dev/null
printf 'ghp_FAKE123\n' | run set github >/dev/null
out=$(run phone status bo --json)
[[ "$(field '.data.tools' "$out")" == '["retell"]' ]] && ok_t "P2 tools lists retell only" || bad_t "P2" "$out"

# --- P2b (DIVE-9959): a telnyx key is a phone tool too ---------------------------
printf 'KEY_FAKE_telnyx\n' | run set telnyx >/dev/null
out=$(run phone status bo --json)
[[ "$(field '.data.tools | sort' "$out")" == '["retell","telnyx"]' ]] && ok_t "P2b tools lists telnyx beside retell" || bad_t "P2b" "$out"
out=$(run phone set ann --number=+14155550188 --platform=telnyx); rc=$?
[[ $rc -eq 0 && "$(field '.data.platform' "$out")" == '"telnyx"' ]] && ok_t "P2b telnyx is a phone platform" || bad_t "P2b platform" "rc=$rc $out"
run phone off ann >/dev/null; run rm telnyx >/dev/null

# --- P3: set records E.164, platform, texts; status reads it back -------------
out=$(run phone set bo --number="+1 (415) 555-0134" --platform=retell --texts); rc=$?
[[ $rc -eq 0 && "$(field '.data.number' "$out")" == '"+14155550134"' ]] && ok_t "P3 set normalizes to E.164" || bad_t "P3 set" "rc=$rc $out"
out=$(run phone status bo --json)
[[ "$(field '[.data.number,.data.platform,.data.texts]' "$out")" == '["+14155550134","retell",true]' ]] \
  && ok_t "P3 status reads number, platform, texts" || bad_t "P3 status" "$out"
[[ "$(stat -c %a "$TOOL_PHONE_DIR/bo.json")" == 644 ]] && ok_t "P3 record is 644" || bad_t "P3 mode" "$(stat -c %a "$TOOL_PHONE_DIR/bo.json")"
out=$(run phone status ann --json)
[[ "$(field '.data.number' "$out")" == null ]] && ok_t "P3 another agent still has none" || bad_t "P3 other" "$out"

# --- P4: refusals: not E.164, unknown platform, unknown flag, unknown agent ---
for bad in "--number=4155550134 --platform=retell" "--number=+0415555 --platform=retell" "--number=+14155550134 --platform=skype" \
           "--number=+14155550134 --platform=retell --oops"; do
  # shellcheck disable=SC2086
  out=$(run phone set ann $bad); rc=$?
  [[ $rc -eq $E_USAGE && ! -e "$TOOL_PHONE_DIR/ann.json" ]] && ok_t "P4 refused, nothing written: $bad" || bad_t "P4 $bad" "rc=$rc $out"
done
out=$(run phone status zed --json); rc=$?
[[ $rc -eq $E_NOT_FOUND ]] && ok_t "P4 unknown agent refused" || bad_t "P4 unknown agent" "rc=$rc $out"
out=$(run phone status ../etc --json); rc=$?
[[ $rc -eq $E_USAGE ]] && ok_t "P4 a path is not an agent name" || bad_t "P4 path" "rc=$rc $out"

# --- P5: set and off are root-only; status is not ----------------------------
ROOT=0
out=$(run phone off bo); rc=$?
[[ $rc -ne 0 && -e "$TOOL_PHONE_DIR/bo.json" ]] && ok_t "P5 off as non-root refused, record kept" || bad_t "P5 off non-root" "rc=$rc $out"
out=$(run phone set ann --number=+14155550199 --platform=vapi); rc=$?
[[ $rc -ne 0 && ! -e "$TOOL_PHONE_DIR/ann.json" ]] && ok_t "P5 set as non-root refused" || bad_t "P5 set non-root" "rc=$rc $out"
out=$(run phone status bo --json); rc=$?
[[ $rc -eq 0 && "$(field '.data.number' "$out")" == '"+14155550134"' ]] && ok_t "P5 status reads as non-root" || bad_t "P5 status" "rc=$rc $out"
ROOT=1

# --- P6: off forgets it; a broken record reads as none -------------------------
out=$(run phone off bo); rc=$?
[[ $rc -eq 0 && ! -e "$TOOL_PHONE_DIR/bo.json" && "$(field '.data.number' "$(run phone status bo --json)")" == null ]] \
  && ok_t "P6 off removes the record" || bad_t "P6 off" "rc=$rc $out"
printf 'not json' >"$TOOL_PHONE_DIR/ann.json"
out=$(run phone status ann --json); rc=$?
[[ $rc -eq 0 && "$(field '.data.number' "$out")" == null ]] && ok_t "P6 broken record reads as no number" || bad_t "P6 broken" "rc=$rc $out"

# --- P7: plain-text status for a person at a terminal --------------------------
run phone set bo --number=+14155550134 --platform=vapi >/dev/null
out=$(JSON_MODE=0; run phone status bo)
[[ "$out" == "bo: +14155550134 on vapi, calls" ]] && ok_t "P7 plain status line" || bad_t "P7" "$out"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
