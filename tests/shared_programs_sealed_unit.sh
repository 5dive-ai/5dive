#!/usr/bin/env bash
# DIVE-11187 — an install or update leaves no shared program writable by others.
#
# Runs install.sh's own staging blocks into a temp root, from archives with the
# loose modes the real ones have (0666 files, 0775 dirs), with a package step
# that adds more, then looks for anything group- or world-writable.
# Run: bash tests/shared_programs_sealed_unit.sh   (no root, no network)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; [[ -n "${TMP:-}" ]] && rm -rf "${TMP:?}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
TMP="$(mktemp -d /tmp/sealed.XXXXXX)" || exit 1
PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n       %s\n' "$1" "${2:-}"; }
loose() { find "$@" ! -type l -perm /022 2>/dev/null; }

# The five staging blocks, verbatim, plus the final sweep.
blocks=$(awk '/^  CODEX_PLUGIN_TARBALL=/{p=1} /^  # CLAUDE.md fragment that preseed_claude_agent/{p=0} p' install.sh)
sweep=$(sed -n '/^# >>> DIVE-11187 seal_shared/,/^# <<< DIVE-11187 seal_shared/p' install.sh)
n=$(grep -c 'bun install --production' <<<"$blocks")
(( n == 5 )) && ok_t "INSTRUMENT: all five staging blocks extracted" || bad_t "INSTRUMENT: staging blocks" "found $n"

# run <package step's exit status> [nosweep]: a fresh root each time, in $R.
run() {
  R="$(mktemp -d "$TMP/run.XXXXXX")" || exit 1
  mkdir -p "$R/lib" "$R/home/.local/bin" "$R/home/.local/share/x" "$R/home/.npm-global/lib"
  (
    umask 0
    BUN_RC=$1; LIB_DIR="$R/lib"; GH_ORG=x
    eval "$sweep"
    ok() { :; }
    offline_update() { return 1; }
    chown() { :; }
    id() { [[ "$*" == "-u claude" ]] && echo 1; }
    plugin_subtrees() {
      local d="$2" p; shift 2
      for p in "$@"; do
        mkdir -p "$d/plugins/$p"
        echo x >"$d/plugins/$p/server.ts"; echo x >"$d/plugins/$p/dispatcher.ts"
      done
      chmod -R a+rwX "$d/plugins"
    }
    # The package step (`sudo -u claude -H bash -lc "<cmd>"`), writing loose modes.
    sudo() {
      local c="${*: -1}" d
      for d in $(grep -oE "$LIB_DIR/[a-z-]+" <<<"$c"); do
        mkdir -p "$d/node_modules/dep"; echo x >"$d/node_modules/dep/i.js"
        chmod -R a+rwX "$d/node_modules"
      done
      return "$BUN_RC"
    }
    stage() { eval "$blocks"; }
    stage
    # What an older install left behind.
    echo x >"$LIB_DIR/dashboard/old.js"; echo x >"$R/home/.local/bin/tool"; echo x >"$R/home/.npm-global/lib/i.js"
    [[ "${2:-}" == nosweep ]] || seal_shared_programs "$LIB_DIR" "$R/home"
  ) >/dev/null 2>&1
}

run 0
[[ -f "$R/lib/telegram-pi/node_modules/dep/i.js" && -f "$R/lib/dashboard/server.ts" ]] \
  && ok_t "INSTRUMENT: the blocks staged files into the temp root" || bad_t "INSTRUMENT: nothing staged" "$(find "$R/lib" | head -5)"
l=$(loose "$R"/lib/* "$R/home/.local" "$R/home/.npm-global")
[[ -z "$l" ]] && ok_t "after an install nothing shared is group- or world-writable" || bad_t "left writable" "$(head -5 <<<"$l")"
[[ "$(stat -c %a "$R/lib/telegram-pi/node_modules/dep" "$R/lib/telegram-pi/node_modules/dep/i.js" | tr '\n' ' ')" == "755 644 " ]] \
  && ok_t "and every seat can still read and run it" || bad_t "over-tightened"

run 1
l=$(loose "$R"/lib/* "$R/home/.local" "$R/home/.npm-global")
[[ -z "$l" ]] && ok_t "the same when the package step fails half way" || bad_t "left writable after a failed package step" "$(head -5 <<<"$l")"
run 1 nosweep
[[ -n "$(loose "$R"/lib/*)" ]] && ok_t "CONTROL: without the final sweep that case goes red" || bad_t "CONTROL: the check cannot fail"

# DIVE-12069: root's cron starts the update in /root, and GNU find runs no -exec
# when it cannot come back to the folder it was started in.
from_closed() { # <sweep text>: prints what is still loose
  mkdir -p "$TMP/shared/d" "$TMP/noentry"; echo x >"$TMP/shared/d/f"; chmod 777 "$TMP/shared/d"; chmod 666 "$TMP/shared/d/f"
  ( eval "$1"; cd "$TMP/noentry" && chmod 000 . && seal_shared "$TMP/shared/d" ) >/dev/null 2>&1
  chmod 700 "$TMP/noentry"; loose "$TMP/shared/d"
}
if [[ $EUID -ne 0 ]]; then
  l=$(from_closed "$sweep")
  [[ -z "$l" ]] && ok_t "started from a folder the owner cannot enter, it still closes" || bad_t "left writable from a closed folder" "$l"
  [[ -n "$(from_closed "${sweep/( cd \/ && /( }")" ]] && ok_t "CONTROL: without the cd that case goes red" || bad_t "CONTROL: the closed folder does not bite"
fi

refresh=$(awk '/^refresh_managed_files\(\) \{/{p=1} /^# --- Subcommand dispatch/{p=0} p' install.sh)
grep -q '^  seal_shared_programs "\$LIB_DIR" /home/claude$' <<<"$refresh" \
  && ok_t "the sweep runs in refresh_managed_files (install and --upgrade)" || bad_t "the sweep is not called"
grep -q 'local prelude="umask 022; "' src/cmd_auth.sh && grep -q '"umask 022; \$recipe"' src/cmd_doctor.sh \
  && ok_t "agent CLIs install under umask 022" || bad_t "agent CLI installs keep the login umask"

echo "pass=$PASS fail=$FAIL"
(( FAIL == 0 ))
