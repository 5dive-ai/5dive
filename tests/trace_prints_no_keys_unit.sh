#!/usr/bin/env bash
# DIVE-12364: `bash -x 5dive` must not print a key, and the crash message must not
# ask for a trace.
#
# The leak was real: the board hop walks the environment of every process the seat
# owns (src/lib/board_hop.sh), and a trace printed each one, values included. The
# old crash message asked for exactly that trace.
#
# A made-up canary key stands in for a real one, in the environ file of a fake
# process. Each trace arm has a control: the same bundle without the header block,
# which must show the canary. Without that, an arm that never reached the walk
# would pass.
#
# Run: bash tests/trace_prints_no_keys_unit.sh   (no root, no network.)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
. "$(dirname "${BASH_SOURCE[0]}")/lib/env_isolation.sh" 2>/dev/null || true
trap 'rc=$?; chmod 700 "${TMP:-/nonexistent}/tasks" 2>/dev/null; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
declare -F _five_env_isolate >/dev/null && _five_env_isolate
cd "$(dirname "$0")/.." || exit 1
unset BASH_ENV   # this seat's own keys file; it has its own arms below

TMP="$(mktemp -d /tmp/trace-no-keys.XXXXXX)"
PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

CANARY="canary-$RANDOM$RANDOM-not-a-key"
if ! BUILD_OUT="$TMP/built" bash build.sh >"$TMP/build.log" 2>&1; then
  bad_t 'build a bundle to grade' "$(tail -3 "$TMP/build.log")"; exit 1
fi

# `new` is the shipped bundle with the hop's two paths pointed at itself, so the
# walk runs here. `old` is the same file without the header block.
for v in new old; do
  sed -e "s#^FIVEDIVE_BOARD_BIN=.*#FIVEDIVE_BOARD_BIN='$TMP/$v'#" \
      -e "s#^FIVEDIVE_BOARD_HOP_PATH=.*#FIVEDIVE_BOARD_HOP_PATH='$TMP/$v.hop'#" "$TMP/built" >"$TMP/$v"
  ln -s "$TMP/$v" "$TMP/$v.hop"
done
sed -i '/^if \[\[ \$- == \*\[xv\]\* \]\]; then$/,/^fi$/d' "$TMP/old"
chmod +x "$TMP/new" "$TMP/old"
[[ "$(wc -l <"$TMP/new")" -eq $(( $(wc -l <"$TMP/old") + 4 )) ]] \
  || bad_t 'build the control' 'the header block was not removed, so the controls grade nothing'

mkdir -p "$TMP/bin" "$TMP/tasks" "$TMP/proc/4242"
printf 'HOME=/x\0MADE_UP_API_KEY=%s\0' "$CANARY" >"$TMP/proc/4242/environ"
printf '#!/bin/bash\nexit 0\n' >"$TMP/bin/sudo"; chmod +x "$TMP/bin/sudo"

# trace <new|old> <bash flag>: `task done` under that flag. OUT = both streams.
trace() {
  OUT=$(PATH="$TMP/bin:$PATH" _BOARD_PROD_DIR="$TMP/tasks" _BOARD_PROC="$TMP/proc" \
        TASKS_DIR="$TMP/tasks" TASKS_DB="$TMP/tasks/tasks.db" MADE_UP_API_KEY="$CANARY" \
        bash "$2" "$TMP/$1" task done DIVE-0 2>&1)
}

if (( EUID != 0 )); then
  chmod 0 "$TMP/tasks"
  trace old -x
  [[ "$OUT" == *"$CANARY"* ]] \
    && ok_t 'control: without the header block, bash -x prints the canary key' \
    || bad_t 'control must leak' "the walk was not reached: [${OUT: -300}]"
  trace new -x
  [[ "$OUT" != *"$CANARY"* && "$OUT" == *"tracing is off"* ]] \
    && ok_t 'bash -x of `5dive task done` does not print the canary key, and says why' \
    || bad_t 'the trace must not print the key' "[${OUT:0:300}]"
  OUT=$(PATH="$TMP/bin:$PATH" _BOARD_PROD_DIR="$TMP/tasks" _BOARD_PROC="$TMP/proc" \
        TASKS_DIR="$TMP/tasks" TASKS_DB="$TMP/tasks/tasks.db" \
        env SHELLOPTS=xtrace "$TMP/new" task done DIVE-0 2>&1)
  [[ "$OUT" != *"$CANARY"* && "$OUT" == *"tracing is off"* ]] \
    && ok_t 'nor when tracing comes in through an exported SHELLOPTS' \
    || bad_t 'SHELLOPTS=xtrace must not print the key' "[${OUT:0:300}]"
  chmod 700 "$TMP/tasks"
else
  echo 'skip - the hop arms (root does not hop)'
fi

# Nothing at all is traced after the block, so a future line that handles a key is
# covered too. BASH_XTRACEFD keeps the trace apart from the command's own output.
n_trace() { { BASH_XTRACEFD=7 bash -x "$TMP/$1" --version >/dev/null 2>&1; } 7>"$TMP/trace.$1"; wc -l <"$TMP/trace.$1"; }
n_new=$(n_trace new); n_old=$(n_trace old)
(( n_new <= 3 && n_old > 100 )) \
  && ok_t "the whole run is untraced ($n_new lines, $n_old without the block)" \
  || bad_t 'tracing must stop at the header' "new=$n_new old=$n_old: $(tail -2 "$TMP/trace.new")"
OUT=$("$TMP/new" --version 2>&1)
[[ "$OUT" != *tracing* ]] && ok_t 'a normal run says nothing about tracing' || bad_t 'normal run' "[$OUT]"

# The header block comes before every other command of the bundle.
first=$(grep -nvE '^[[:space:]]*(#|$)' "$TMP/built" | head -1)
[[ "$first" == *'if [[ $- == *[xv]* ]]; then' ]] \
  && ok_t 'the block is the first command in the bundle' || bad_t 'block must be first' "$first"

# --- the keys file every agent's bash reads first (BASH_ENV, written by install.sh) ---
mkdir -p "$TMP/conn/teams" "$TMP/conn/keys"
for k in tools teams/a keys/b; do printf "export K_%s='%s'\n" "${k##*/}" "$CANARY" >"$TMP/conn/$k.sh"; done
sed -n "/<<'TOOLENV'$/,/^TOOLENV$/p" install.sh | sed '1d;$d' | sed "s#/etc/5dive/connectors#$TMP/conn#g" >"$TMP/shim.new"
sed 's/^case \$_5d_flags in .*/:/' "$TMP/shim.new" >"$TMP/shim.old"
printf '%s\n' ': after-the-keys' '(( ${#K_tools} && ${#K_a} && ${#K_b} )) && echo have-all' >"$TMP/own.sh"
shim() { # <new|old> <flag>: OUT = the trace of own.sh, which also checks it got the keys
  OUT=$(env -i HOME="$TMP" PATH="$PATH" BASH_ENV="$TMP/shim.$1" bash "$2" "$TMP/own.sh" 2>&1)
}
for f in -x -v; do
  shim old "$f"
  [[ "$OUT" == *"$CANARY"* ]] && ok_t "control: the old keys file prints the canary under bash $f" || bad_t "shim control $f" "[$OUT]"
  shim new "$f"
  [[ "$OUT" != *"$CANARY"* && "$OUT" == *have-all* ]] \
    && ok_t "the keys file prints no key under bash $f, and still hands them over" || bad_t "shim $f" "[$OUT]"
done
shim new -x
[[ "$OUT" == *'+ : after-the-keys'* ]] && ok_t 'the trace of your own script comes back after the keys' || bad_t 'trace must resume' "[$OUT]"

# --- the crash message ---
# die <function> <line to put at its top> <args...>: the message of that death.
die() {
  local fn="$1" code="$2"; shift 2
  awk -v f="$fn() {" -v c="$code" '{print} index($0,f)==1 {print "  :"; print c}' "$TMP/built" >"$TMP/dead"
  OUT=$(MADE_UP_API_KEY="$CANARY" bash "$TMP/dead" "$@" 2>&1 >/dev/null)
}
grepfail='  q=$(printf %s "$MADE_UP_API_KEY" | grep zzz-no-match)'
die cmd_whoami "$grepfail" whoami
[[ "$OUT" == *'without reporting a reason'* && "$OUT" == *'`cmd_whoami`, line 3 of that function'* ]] \
  && ok_t 'the crash message names the function and the line' || bad_t 'name the line' "[$OUT]"
[[ "$OUT" != *'bash -x'* && "$OUT" != *"$CANARY"* && "$OUT" == *'5dive bug'* ]] \
  && ok_t 'it asks for no trace, prints no value, and still offers 5dive bug' || bad_t 'no trace advice' "[$OUT]"
die cmd_disk "$grepfail" disk
[[ "$OUT" == *'`cmd_disk`, line 3 of that function'* ]] \
  && ok_t 'the line is right in a lazily loaded module too' || bad_t 'lazy module line' "[$OUT]"
die cmd_whoami '  exit 7' whoami
[[ "$OUT" == *'It stopped in `cmd_whoami`. '* ]] \
  && ok_t 'a bare exit names the function' || bad_t 'bare exit' "[$OUT]"
die cmd_whoami '  set +e; (exit 7); set -e; exit 7' whoami
[[ "$OUT" == *'It stopped in `cmd_whoami`. '* ]] \
  && ok_t 'a failure tolerated under set +e is not blamed' || bad_t 'set +e failure blamed' "[$OUT]"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
