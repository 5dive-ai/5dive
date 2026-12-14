#!/usr/bin/env bash
# DIVE-10644 — the DIVE-4297 redaction never reached the rows written before it.
#
# A box report (teal-fox, sig dc8a878f471c) found 7 Telegram bot tokens from
# June in cleartext in /var/log/5dive/agent-audit.log (640 root:claude, every
# seat reads it), 2 of them live. audit_log redacts new rows; nothing rewrote
# the old ones. `5dive _audit_scrub` (run once by install.sh --upgrade) does.
#
#   S1  a token row is redacted (key kept), and every other row is
#       byte-identical, in the same order; owner and mode are kept
#   S2  PARITY: for every argument shape, the scrub's result is the row
#       audit_log itself writes today (one rule, two writers)
#   S3  a second run rewrites 0 rows and does not replace the file (same inode)
#   S4  a file with nothing to scrub is never rewritten (same inode)
#   S5  rotations: .1 (plain) and .2.gz (compressed, still gzip) are scrubbed
#   S6  audit_scrub_legacy drops a marker and then skips; --force runs again
#   S7  rows appended WHILE the scrub runs are all kept, in order: writers lock
#       the file and re-open it if it was swapped (_audit_append_line)
#   S8  the upgrade runs it (install.sh), and the verb is root-only
# Run: bash tests/audit_legacy_scrub_unit.sh   (no root, no network)
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; [[ -n "${APP_PID:-}" ]] && kill "$APP_PID" 2>/dev/null; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC="${ALS_SRC_DIR:-src}"
TMP="$(mktemp -d /tmp/audit-legacy-scrub.XXXXXX)"
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq absent"; exit 0; }
command -v python3 >/dev/null 2>&1 || { echo "SKIP: python3 absent"; exit 0; }

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/audit.sh; do
  source "$SRC/$f"
done
set +e   # AFTER sourcing: header.sh turns `set -e` back on.

REALLOG=/var/log/5dive/agent-audit.log
REAL_SUM=""; [[ -r "$REALLOG" ]] && REAL_SUM=$(stat -c '%i' "$REALLOG")

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

mkdir -p "$TMP/log/notify"
AUDIT_LOG="$TMP/log/agent-audit.log"
AUDIT_SCRUB_MARK="$TMP/state/.audit-scrub-dive10644"; mkdir -p "$TMP/state"
# A reserved FAKE in the bot-token shape (1234567890 is the reserved test id).
FAKE='1234567890:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
FAKE2='9876543210:AAbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'

# The pre-DIVE-4297 rows, as jq -c wrote them then (args verbatim).
row() { # <cmd> <args...> -> one row, args verbatim
  local c="$1"; shift
  jq -cn --arg c "$c" '{ts:"2026-06-01T00:00:00+00:00",user:"agent-main",cmd:$c,result:"ok",code:0,args:$ARGS.positional}' --args -- "$@"
}
{
  row "account add" personal
  row "agent config" leo set "telegram.token=$FAKE"
  printf 'not json, a stray line\n'
  row "agent create" bob --type=claude "--telegram-token=$FAKE2" --channels=telegram
  row "agent config" leo set channels=telegram
  row "task need" DIVE-1 '--ask=say "hi" = there' --type=decision
  row "auth submit" s1 --code=123456
  row "agent config" leo set telegram.token='<redacted>'
  row "secret write" 'DB_PASSWORD=p@ss"w=rd' 'API_KEY=ünïcode-ключ'
  printf '{"ts":"2026-06-02T00:00:00+00:00","user":"x","cmd":"y","result":"ok","code":0,"args":[]}\n'
} > "$AUDIT_LOG"
chmod 640 "$AUDIT_LOG"
cp "$AUDIT_LOG" "$TMP/before.log"

# --- S1 ---------------------------------------------------------------------
n=$(audit_scrub_file "$AUDIT_LOG"); rc=$?
[[ $rc -eq 0 && "$n" == 4 ]] && ok_t "S1 four rows rewritten (two tokens, a --code, a password+key row)" || bad_t "S1 count" "rc=$rc n=$n"
! grep -qE '[0-9]{8,10}:AA[A-Za-z0-9_-]{30,}' "$AUDIT_LOG" \
  && ok_t "S1 the row's own check: no bot-token-shaped string is left" || bad_t "S1 token left" "$(grep -nE '[0-9]{8,10}:AA' "$AUDIT_LOG")"
[[ "$(sed -n 2p "$AUDIT_LOG" | jq -c .args)" == '["leo","set","telegram.token=<redacted>"]' ]] \
  && ok_t "S1 telegram.token=<redacted>, key kept" || bad_t "S1 row 2" "$(sed -n 2p "$AUDIT_LOG")"
[[ "$(sed -n 4p "$AUDIT_LOG" | jq -c .args)" == '["bob","--type=claude","--telegram-token=<redacted>","--channels=telegram"]' ]] \
  && ok_t "S1 --telegram-token=<redacted>, its neighbours intact" || bad_t "S1 row 4" "$(sed -n 4p "$AUDIT_LOG")"
[[ "$(sed -n 9p "$AUDIT_LOG" | jq -c .args)" == '["DB_PASSWORD=<redacted>","API_KEY=<redacted>"]' ]] \
  && ok_t "S1 a value with quotes, = and non-ASCII is redacted whole" || bad_t "S1 row 9" "$(sed -n 9p "$AUDIT_LOG")"
same=1; changed_lines=""
for i in $(seq 1 "$(wc -l < "$TMP/before.log")"); do
  a=$(sed -n "${i}p" "$TMP/before.log"); b=$(sed -n "${i}p" "$AUDIT_LOG")
  if [[ "$a" != "$b" ]]; then changed_lines+="$i "; fi
done
[[ "$changed_lines" == "2 4 7 9 " && "$(wc -l < "$AUDIT_LOG")" == "$(wc -l < "$TMP/before.log")" ]] \
  && ok_t "S1 every other row (1 3 5 6 8 10) is byte-identical, same count and order" || bad_t "S1 untouched rows" "changed: $changed_lines"
for i in 2 4 7 9; do
  [[ "$(sed -n "${i}p" "$AUDIT_LOG" | jq -c 'del(.args)')" == "$(sed -n "${i}p" "$TMP/before.log" | jq -c 'del(.args)')" ]] || same=0
done
(( same )) && ok_t "S1 a rewritten row changes in args only" || bad_t "S1 other fields moved"
[[ "$(stat -c '%a %u %g' "$AUDIT_LOG")" == "640 $(id -u) $(id -g)" ]] \
  && ok_t "S1 owner and mode are kept (640)" || bad_t "S1 owner/mode" "$(stat -c '%a %u %g' "$AUDIT_LOG")"
[[ -z "$(find "$TMP/log" -name '.*scrub*')" ]] && ok_t "S1 no temp file left" || bad_t "S1 temp" "$(ls -A "$TMP/log")"

# --- S2: parity with audit_log ---------------------------------------------
PAR="$TMP/parity.log"; : > "$PAR"
ARGS=( "telegram.token=$FAKE" "TELEGRAM.TOKEN=$FAKE" api_key=x --auth-secret=y db_password=z
       my_passwd=a aws_credentials=b --api-key=c --telegram-token=d --discord-token=e --code=f
       --token=g --sort-key=name channels=telegram token set --branch=probe "x=" "=v"
       --Code=keep 'note=a"b' )
AUDIT_LOG="$PAR" audit_log "parity" ok 0 -- "${ARGS[@]}"
row "parity" "${ARGS[@]}" > "$TMP/parity-raw.log"
audit_scrub_file "$TMP/parity-raw.log" >/dev/null
want=$(jq -c .args "$PAR"); got=$(jq -c .args "$TMP/parity-raw.log")
[[ -n "$want" && "$want" == "$got" ]] \
  && ok_t "S2 PARITY: the scrub gives every argument exactly what audit_log writes today (${#ARGS[@]} shapes)" \
  || bad_t "S2 parity" "audit_log: $want"$'\n   '"scrub:     $got"

# --- S3: a second run ---------------------------------------------------------
sum=$(sha256sum < "$AUDIT_LOG"); ino=$(stat -c %i "$AUDIT_LOG")
n=$(audit_scrub_file "$AUDIT_LOG")
[[ "$n" == 0 && "$(sha256sum < "$AUDIT_LOG")" == "$sum" && "$(stat -c %i "$AUDIT_LOG")" == "$ino" ]] \
  && ok_t "S3 a second run rewrites 0 rows and leaves the file in place" || bad_t "S3 idempotent" "n=$n"

# --- S4: a clean file is not rewritten ---------------------------------------
row "account add" work > "$TMP/clean.log"; ino=$(stat -c %i "$TMP/clean.log")
n=$(audit_scrub_file "$TMP/clean.log")
[[ "$n" == 0 && "$(stat -c %i "$TMP/clean.log")" == "$ino" ]] \
  && ok_t "S4 a file with nothing to scrub is never rewritten" || bad_t "S4 clean" "n=$n"

# --- S5: rotations ------------------------------------------------------------
row "agent config" a set "telegram.token=$FAKE" > "$AUDIT_LOG.1"
{ row "account add" x; row "agent config" b set "telegram.token=$FAKE2"; } | gzip -c > "$AUDIT_LOG.2.gz"
chmod 600 "$AUDIT_LOG.2.gz"
out=$(audit_scrub_legacy); rc=$?
[[ $rc -eq 0 ]] && ! grep -q "$FAKE" "$AUDIT_LOG.1" && grep -q 'telegram.token=<redacted>' "$AUDIT_LOG.1" \
  && ok_t "S5 a plain rotation (.1) is scrubbed" || bad_t "S5 .1" "rc=$rc out=$out $(cat "$AUDIT_LOG.1")"
gz=$(gzip -dc "$AUDIT_LOG.2.gz" 2>&1); gzrc=$?
[[ $gzrc -eq 0 && "$gz" != *"$FAKE2"* && "$gz" == *'telegram.token=<redacted>'* && "$(sed -n 1p <<<"$gz")" == "$(row "account add" x)" && "$(stat -c %a "$AUDIT_LOG.2.gz")" == 600 ]] \
  && ok_t "S5 a compressed rotation (.2.gz) is scrubbed, still gzip, mode kept, its clean row identical" || bad_t "S5 .gz" "rc=$gzrc $gz"
[[ "$out" == *"agent-audit.log.1: 1 row(s)"* && "$out" == *"agent-audit.log.2.gz: 1 row(s)"* && "$out" != *"agent-audit.log: "* ]] \
  && ok_t "S5 it says which files it rewrote (and not the already-clean live log)" || bad_t "S5 output" "$out"

# --- S6: the marker -----------------------------------------------------------
[[ -e "$AUDIT_SCRUB_MARK" ]] && ok_t "S6 a clean pass drops its marker" || bad_t "S6 marker" "missing"
row "agent config" c set "telegram.token=$FAKE" >> "$AUDIT_LOG"
audit_scrub_legacy >/dev/null
grep -q "$FAKE" "$AUDIT_LOG" && ok_t "S6 with the marker, the next upgrade does not re-read the log" || bad_t "S6 skipped" "scrubbed anyway"
audit_scrub_legacy --force >/dev/null
! grep -q "$FAKE" "$AUDIT_LOG" && ok_t "S6 --force runs it again" || bad_t "S6 force" "token left"

# --- S7: appends during the scrub are kept --------------------------------------
BIG="$TMP/big.log"
python3 - "$BIG" "$FAKE" <<'PY'
import json, sys
with open(sys.argv[1], 'w') as f:
    for i in range(60000):
        a = ["s%d" % i, "set", ("telegram.token=" + sys.argv[2]) if i % 1000 == 0 else "channels=telegram"]
        f.write(json.dumps({"ts": "t", "user": "u", "cmd": "agent config", "result": "ok", "code": 0, "args": a}, separators=(',', ':')) + "\n")
PY
# The appender writes the way every audit writer does (_audit_append_line).
( for i in $(seq 1 300); do _audit_append_line "$BIG" "{\"n\":$i}"; sleep 0.005; done ) & APP_PID=$!
n=$(audit_scrub_file "$BIG")
wait "$APP_PID"; APP_PID=""
appended=$(grep -c '^{"n":' "$BIG"); order=$(grep '^{"n":' "$BIG" | jq -r .n | paste -sd, -)
[[ "$n" == 60 && "$appended" == 300 && "$order" == "$(seq -s, 1 300)" && "$(wc -l < "$BIG")" == 60300 ]] \
  && ok_t "S7 60 rows redacted while 300 rows were appended: all 300 kept, in order" \
  || bad_t "S7 concurrent appends" "n=$n appended=$appended lines=$(wc -l < "$BIG") order=$order"

# --- S8: the upgrade runs it; the verb is root-only -----------------------------
grep -q '"\$BIN_DIR/5dive" _audit_scrub 2>&1' install.sh \
  && awk '/^if \[\[ "\$\{1:-\}" == "--upgrade" \]\]/{u=1} u && /_audit_scrub/{f=1} /^# --- Install \(default\)/{u=0} END{exit !f}' install.sh \
  && ok_t "S8 install.sh --upgrade runs 5dive _audit_scrub" || bad_t "S8 upgrade hook" "not in the --upgrade branch"
_verb=$(grep -A6 '^    _audit_scrub)' "$SRC/main.sh")
grep -qF 'EUID -eq 0 ]] || fail "$E_PERMISSION"' <<<"$_verb" \
  && ok_t "S8 the verb refuses a non-root caller" || bad_t "S8 root-only" "no EUID check"

# Suite guard: the fleet's real log was never touched.
[[ -z "$REAL_SUM" || "$(stat -c '%i' "$REALLOG")" == "$REAL_SUM" ]] \
  && ok_t "guard: the real audit log was not replaced" || bad_t "guard" "the real log's inode changed"

printf '\naudit legacy scrub unit: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]] || exit 1
