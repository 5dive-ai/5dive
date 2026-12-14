#!/usr/bin/env bash
# DIVE-10390 unit: a codex start clears a sign-in failure note it did not write.
#
# A claude seat that failed its credential wait leaves ~/.5dive-cred-seed-failed.
# `agent switch --to=codex` keeps the same home, and the codex seed block only
# cleared the note when it re-copied auth.json, which a seat on your own AI or
# the included AI never does. So the seat read DEGRADED forever (box report 2865).
#
# Runs the real codex seed block, cut from the real script, with sudo stubbed
# to fail. Pure, no root, no network:
#   bash tests/dive10390_codex_stale_breadcrumb_unit.sh
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
START=bin/5dive-agent-start
TMP="$(mktemp -d /tmp/dive10390-unit.XXXXXX)"

fail=0
check() { if [[ "$2" == "$3" ]]; then echo "ok: $1"; else echo "FAIL: $1 (want=$3 got=$2)"; fail=1; fi; }

mkdir -p "$TMP/bin"
printf '#!/bin/sh\nexit 1\n' > "$TMP/bin/sudo"; chmod +x "$TMP/bin/sudo"

extract_fn() { # <name>
  awk -v m="$1() {" 'substr($0,1,length(m))==m { on=1 } on { print } on && $0 == "}" { exit }' "$START"
}
HELPER=""
for _fn in cred_seed_breadcrumb_path cred_seed_breadcrumb_write cred_seed_failed cred_seed_ok cred_src_readable cred_seed_why; do
  _def="$(extract_fn "$_fn")"
  [[ -n "$_def" ]] || { echo "FAIL: could not extract $_fn from $START"; exit 1; }
  HELPER+="$_def"$'\n'
done
# DIVE-10659: the seed block calls the parked-login helpers.
HELPER+="$(awk '/^# >>> codex parked login \(DIVE-10659\) >>>$/ { on=1 } on { print } /^# <<< codex parked login \(DIVE-10659\) <<<$/ { exit }' "$START")"$'\n'
grep -q '^codex_restore_login() ' <<<"$HELPER" || { echo "FAIL: could not cut the parked-login block out of $START"; exit 1; }

# The codex block from its guard to the end of the seed verdict; the rest of
# the block (config.toml, plugins) is not this test's business.
BLOCK="$(awk '$0 == "if [[ \"$TYPE\" == \"codex\" ]]; then" { on=1 }
              on { print }
              on && $0 == "  unset _CODEX_SEED_FAILED" { exit }' "$START")"
grep -q 'unset _CODEX_SEED_FAILED' <<<"$BLOCK" \
  || { echo "FAIL: could not cut the codex seed block out of $START"; exit 1; }
BLOCK+=$'\nfi'

STALE='claude credential absent after 45s wait — launched DEGRADED and cannot reach its provider; supply a credential and restart'
run() { # <home> <profile-dir> <env...>
  local home="$1" prof="$2"; shift 2
  env -i PATH="$TMP/bin:$PATH" TYPE=codex HOME="$home" PROFILE_STATE_DIR="$prof" "$@" \
    bash -c "set -uo pipefail
$HELPER
$BLOCK" >/dev/null 2>&1
}
seat() { # <name> -> fresh home with the stale claude note
  local h="$TMP/home-$1"; mkdir -p "$h"; printf '%s\n' "$STALE" >"$h/.5dive-cred-seed-failed"; printf '%s' "$h"
}
note() { [[ -e "$1/.5dive-cred-seed-failed" ]] && cat "$1/.5dive-cred-seed-failed"; }

EMPTY="$TMP/profile-empty"; mkdir -p "$EMPTY"

# (a) your own AI, no ChatGPT login anywhere: the claude note goes.
H=$(seat custom)
run "$H" "$EMPTY" FIVEDIVE_CUSTOM_HARNESS=codex FIVEDIVE_CUSTOM_BASE_URL=https://ai.example/v1
check "a: a seat on your own AI drops the old claude note" "$(note "$H")" ""

# (a2) the included AI route: same.
H=$(seat included)
run "$H" "$EMPTY" FIVEDIVE_CODEX_PROVIDER=openrouter FIVEDIVE_CODEX_BASE_URL=https://ai.example/v1
check "a2: a seat on the included AI drops the old claude note" "$(note "$H")" ""

# (a3) a ChatGPT login already copied and current: same, with nothing re-copied.
PROF="$TMP/profile-chatgpt"; mkdir -p "$PROF"
printf '{"auth_mode":"chatgpt"}\n' >"$PROF/auth.json"
H=$(seat current); mkdir -p "$H/.codex"
cp "$PROF/auth.json" "$H/.codex/auth.json"; touch -d '+1 min' "$H/.codex/auth.json"
run "$H" "$PROF"
check "a3: a current local login drops the old claude note" "$(note "$H")" ""

# (c) no route and no login at all: nothing proves the seat healthy, the note stays.
H=$(seat bare)
run "$H" "$EMPTY"
check "c: with no sign-in of any kind the note is kept" "$(note "$H")" "$STALE"

# (b) a real codex seed failure still writes its own note, even on a provider route.
if [[ $EUID -ne 0 ]]; then
  PROF2="$TMP/profile-locked"; mkdir -p "$PROF2"
  printf '{"auth_mode":"chatgpt"}\n' >"$PROF2/auth.json"; chmod 000 "$PROF2/auth.json"
  H=$(seat locked)
  run "$H" "$PROF2" FIVEDIVE_CUSTOM_HARNESS=codex FIVEDIVE_CUSTOM_BASE_URL=https://ai.example/v1
  got=$(note "$H")
  check "b: an unreadable ChatGPT login still leaves a codex failure note" \
        "$([[ "$got" == "could not seed codex auth.json from $PROF2/auth.json"* ]] && echo yes)" yes
  chmod 600 "$PROF2/auth.json"
else
  echo "SKIP: b (root reads any file)"
fi

(( fail == 0 )) && echo "PASS" || echo "FAILED"
exit "$fail"
