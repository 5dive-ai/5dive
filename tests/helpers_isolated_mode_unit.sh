#!/usr/bin/env bash
# DIVE-12297 — every python helper the CLI starts runs in isolated mode (`-I`).
#
#   I1-I4  the four `agent ask` helpers use the standard modules, whatever files
#          the current folder holds.
#   I5     so does `5dive digest`.
#   I6     LINT: a new python3 call in src/ or bin/ without -I fails here.
#
# -I and not PYTHONSAFEPATH: python reads that variable from 3.11 on, and Ubuntu
# 22.04 ships 3.10.
#
# Run: bash tests/helpers_isolated_mode_unit.sh   (no root, no network)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; [[ -n "${TMP:-}" ]] && rm -rf "${TMP:?}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
TMP="$(mktemp -d /tmp/isolated-mode.XXXXXX)" || exit 1
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/agent_setup.sh \
         lib/state.sh lib/audit.sh lib/registry.sh lib/tasks_db.sh lib/actor.sh lib/codex_rollout.sh \
         cmd_task.sh cmd_org.sh cmd_project.sh cmd_agent_runtime.sh cmd_digest.sh; do
  # shellcheck source=/dev/null
  source "src/$f"
done
set +e
STATE_DIR="$TMP"; TASKS_DIR="$TMP/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"; REGISTRY="$TMP/agents.json"
mkdir -p "$TASKS_DIR"; tasks_db_init >/dev/null 2>&1
PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n       %s\n' "$1" "${2:-}"; }

# A folder whose files are named like standard modules. Each one notes its use.
HERE="$TMP/folder"; mkdir -p "$HERE"; export LOCAL_USED="$TMP/used"
for m in json pathlib re glob datetime; do
  printf 'import os\nopen(os.environ["LOCAL_USED"], "a").write(__name__ + " ")\n' >"$HERE/$m.py"
done
# in_folder <label> <command...>: run it there; the local files must stay unused.
in_folder() {
  local label="$1"; shift
  rm -f "$LOCAL_USED"
  ( cd "$HERE" && "$@" ) >"$TMP/out" 2>"$TMP/err"
  [[ ! -e "$LOCAL_USED" ]] && ok_t "$label" || bad_t "$label" "used local: $(<"$LOCAL_USED")"
}
# Control: without -I this python does pick them up, or the arms grade nothing.
( cd "$HERE" && python3 -c 'import json' ) 2>/dev/null
[[ -s "$LOCAL_USED" ]] && ok_t "I0 control: a plain python3 -c uses the local files" || bad_t "I0 control: the folder is inert"

MID=a1b2c3d4; PANE="$TMP/pane"; MSG="$TMP/msg"; : >"$MSG"
printf '[5dive-msg id=%s]\n<5dive-r:%s>\nhello\n</5dive-r:%s>\n' "$MID" "$MID" "$MID" >"$PANE"
accumulate() { _ask_accumulate "$TMP/acc" <"$PANE"; }
window()     { _ask_reply_window "$TMP/base" "$MSG" "$MID" <"$PANE"; }
: >"$TMP/base"
in_folder "I1 _ask_accumulate" accumulate
grep -q hello "$TMP/acc" 2>/dev/null && ok_t "I1 and it still kept the frame" || bad_t "I1 no frame kept" "$(<"$TMP/err")"
in_folder "I2 _ask_fence_opened" _ask_fence_opened "$MID" "$PANE"
in_folder "I3 _ask_reply_window" window
[[ "$(<"$TMP/out")" == *hello* ]] && ok_t "I3 and it still returns the reply" || bad_t "I3 no reply" "$(<"$TMP/err")"
# The seat's own read goes through sudo; run what sudo was given.
sudo() { while [[ "${1:-}" != python3 ]]; do (( $# )) || return 1; shift; done; : >"$TMP/reached"; "$@"; }
in_folder "I4 _ask_transcript_reply" _ask_transcript_reply nobody "$MID"
[[ -e "$TMP/reached" ]] && ok_t "I4 and its python was started" || bad_t "I4 never started python"
unset -f sudo

# The digest collects through the installed bundle and falls back to `bash "$0"`,
# which here is this file: give it a bundle with nothing to report.
printf '#!/bin/sh\nexit 0\n' >"$TMP/5dive"; chmod +x "$TMP/5dive"
five_self_bundle() { echo "$TMP/5dive"; }
in_folder "I5 5dive digest" cmd_digest
[[ -s "$TMP/out" ]] && ok_t "I5 and it still prints a digest" || bad_t "I5 empty digest" "$(tail -3 "$TMP/err")"

# A call is `python3` followed by an option, `-`, a heredoc or a quoted file.
# `-m http.server` is a pack app's own unit: its seat, its folder.
lint() { grep -nE '\bpython3 +(-|<<|"\$)' "$@" | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#|python3 -I |python3 -m http' ; }
mapfile -t FILES < <(find src bin -type f)
hits="$(lint "${FILES[@]}")"
[[ -z "$hits" ]] && ok_t "I6 every python3 call in src/ and bin/ has -I" || bad_t "I6 python3 without -I" "$(head -5 <<<"$hits")"
printf '%s\n' "x | python3 -c 'pass'" "  A=1 python3 - <<'PY'" "python3 <<'PY'" 'python3 "${a[@]}" &' "python3 -I -c 'pass'" "# python3 -c" >"$TMP/sample.sh"
[[ "$(lint "$TMP/sample.sh" /dev/null | wc -l)" == 4 ]] && ok_t "I6 the lint sees each form and nothing else" || bad_t "I6 lint" "$(lint "$TMP/sample.sh" /dev/null)"

echo "passed=$PASS failed=$FAIL"
(( FAIL == 0 ))
