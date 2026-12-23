#!/usr/bin/env bash
# DIVE-5190 — `5dive disk sweep|alarm|tick`: the SAFE box-disk sweep and the
# low-disk alarm, told once per episode and again if it keeps dropping (src/cmd_disk.sh).
#
# The sweep DELETES, so every guard is graded twice: the arm on the real code,
# and a MUTATION arm that sources a copy with that guard removed and must see the
# same case go wrong. A delete path whose guards pass with the guard gone is green
# by construction (community/wiki/a-scoped-reclaim-behind-an-unscoped-alarm-can-
# only-offer-spend.md). Holders are REAL processes read through the real /proc:
# an open fd, a cwd inside a scoped_dir, and a memory map with the fd closed
# (how Chrome holds its shared-memory files).
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
HOLDERS=()
trap 'rc=$?; for p in "${HOLDERS[@]}"; do kill "$p" 2>/dev/null; done; chmod -R u+rwX "${TMP:-}" 2>/dev/null; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT   # DIVE-2692
cd "$(dirname "$0")/.."
SRC=src

TMP="$(mktemp -d /tmp/disk-sweep-unit.XXXXXX)"
TT=-x86_64-unknown-linux-musl   # the codex release-dir suffix on a real box
ME="$(id -un)"
export FIVEDIVE_DISK_TMP_ROOT="$TMP/tmp"
export FIVEDIVE_DISK_SWEEP_LOG="$TMP/log/disk-sweep.log"
export FIVEDIVE_DISK_USERS="$ME:$TMP/home"
export STATE_DIR="$TMP/state"
export FIVEDIVE_DISK_GROW=0   # DIVE-8491: the grow step is graded in disk_grow_unit.sh and must never reach a CI disk
mkdir -p "$FIVEDIVE_DISK_TMP_ROOT" "$TMP/home" "$STATE_DIR"

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh; do source "$SRC/$f"; done
set +e

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
check() { if eval "$2"; then ok_t "$1"; else bad_t "$1" "${3:-assertion: $2}"; fi; }

T="$FIVEDIVE_DISK_TMP_ROOT"
old() { touch -h -d '3 hours ago' "$@"; }

# plant — a fresh fixture: every case the sweep must decide, plus real holders.
plant() {
  local p; for p in "${HOLDERS[@]}"; do kill "$p" 2>/dev/null; done; HOLDERS=()
  rm -rf "$T" "$TMP/home"; mkdir -p "$T" "$TMP/home"
  head -c 65536 /dev/zero >"$T/.com.google.Chrome.DEAD01"; old "$T/.com.google.Chrome.DEAD01"
  head -c 65536 /dev/zero >"$T/.org.chromium.Chromium.DEAD02"; old "$T/.org.chromium.Chromium.DEAD02"
  mkdir -p "$T/scoped_dirDEAD03/sub"; echo x >"$T/scoped_dirDEAD03/sub/f"; old "$T/scoped_dirDEAD03/sub/f" "$T/scoped_dirDEAD03/sub" "$T/scoped_dirDEAD03"
  echo held >"$T/.com.google.Chrome.HELDFD"; old "$T/.com.google.Chrome.HELDFD"
  ( exec 3<"$T/.com.google.Chrome.HELDFD"; exec sleep 300 ) & HOLDERS+=($!)
  head -c 8192 /dev/zero >"$T/.com.google.Chrome.HELDMAP"; old "$T/.com.google.Chrome.HELDMAP"
  # A raw libc mmap, then close(fd): Python's own mmap module dup()s the fd and
  # would make this a second fd holder, grading nothing about the maps scan.
  python3 -c 'import ctypes,os,sys,time
libc=ctypes.CDLL(None); libc.mmap.restype=ctypes.c_void_p
libc.mmap.argtypes=[ctypes.c_void_p,ctypes.c_size_t,ctypes.c_int,ctypes.c_int,ctypes.c_int,ctypes.c_long]
fd=os.open(sys.argv[1],os.O_RDWR); p=libc.mmap(None,8192,3,1,fd,0); os.close(fd)
assert p not in (None, ctypes.c_void_p(-1).value); time.sleep(300)' "$T/.com.google.Chrome.HELDMAP" & HOLDERS+=($!)
  mkdir -p "$T/scoped_dirHELDCWD"; old "$T/scoped_dirHELDCWD"
  ( cd "$T/scoped_dirHELDCWD" && exec sleep 300 ) & HOLDERS+=($!)
  echo young >"$T/.com.google.Chrome.YOUNG"
  mkdir -p "$T/scoped_dirYOUNGINSIDE"; echo y >"$T/scoped_dirYOUNGINSIDE/new"; old "$T/scoped_dirYOUNGINSIDE"
  echo keep >"$T/notchrome.txt"; old "$T/notchrome.txt"
  echo keep >"$T/.com.google.Chromium-lookalike"; old "$T/.com.google.Chromium-lookalike"
  mkdir -p "$TMP/home/victim"; echo precious >"$TMP/home/victim/data"
  ln -s "$TMP/home/victim" "$T/scoped_dirSYMLINK"; old "$T/scoped_dirSYMLINK"
  mkdir -p "$TMP/home/project" "$TMP/home/.npm/_cacache/content" "$TMP/home/.npm/_npx"
  echo precious >"$TMP/home/project/important.txt"; old "$TMP/home/project/important.txt"
  head -c 65536 /dev/zero >"$TMP/home/.npm/_cacache/content/blob"
  echo npx >"$TMP/home/.npm/_npx/keep"
  # The npm the sweep finds is the user's nvm one; this stub is it. It records
  # its argv and empties the cache the way `npm cache clean --force` does.
  mkdir -p "$TMP/home/.nvm/versions/node/v20.0.0/bin"
  cat >"$TMP/home/.nvm/versions/node/v20.0.0/bin/npm" <<'NPM'
#!/usr/bin/env bash
echo "npm $*" >>"$HOME/npm-calls"
[[ "$*" == "cache clean --force" ]] && rm -rf "$HOME/.npm/_cacache"
exit 0
NPM
  chmod +x "$TMP/home/.nvm/versions/node/v20.0.0/bin/npm"
  # DIVE-11188: `nvm cache clear` removes .cache and makes it again, as here.
  mkdir -p "$TMP/home/.nvm/.cache/bin"; head -c 65536 /dev/zero >"$TMP/home/.nvm/.cache/bin/blob"
  cat >"$TMP/home/.nvm/nvm.sh" <<'NVM'
nvm() { [[ "$*" == "cache clear" ]] && rm -rf "$NVM_DIR/.cache" && mkdir -p "$NVM_DIR/.cache"; }
NVM
  # DIVE-6329 codex-releases: the layout ops cleared by hand on chill-gorge.
  # 0.160.0 is CURRENT but not newest, so the two keeps are graded apart; the
  # HELD release runs a real process from its own binary (exe + map), the way
  # the live daemon holds its release. `standalone` has no current pointer.
  CR="$TMP/home/.codex/packages/app-server-daemon/releases"
  # Real release dirs carry the target triple (ops, chill-gorge, DIVE-6329 it1):
  # `_` in x86_64 is what the first regex rejected, so every fixture has it.
  mkdir -p "$CR"/{0.157.1$TT,0.158.0$TT,0.159.0$TT,0.160.0$TT,0.162.1$TT,.tmp-staging}
  for v in 0.157.1$TT 0.158.0$TT 0.159.0$TT 0.160.0$TT 0.162.1$TT .tmp-staging; do head -c 65536 /dev/zero >"$CR/$v/codex"; done
  # DIVE-7940: copy BASH, not sleep. On ubuntu-26.04 runners /bin/sleep is a
  # multi-call coreutils binary that dispatches on its own name, so a copy named
  # codex-held printed "coreutils: unknown program" and no holder ever ran.
  # bash runs under any name; it waits on a builtin read of an O_RDWR fifo, so
  # no child replaces it and exe + map stay on the copied file.
  cp /bin/bash "$CR/0.158.0$TT/codex-held"
  mkfifo "$TMP/codex-held.fifo"
  ln -s releases/0.160.0$TT "$TMP/home/.codex/packages/app-server-daemon/current"
  mkdir -p "$TMP/home/.codex/packages/standalone/releases"/{0.1.0,0.2.0}
  echo x >"$TMP/home/.codex/packages/standalone/releases/0.1.0/codex"
  find "$TMP/home/.codex" -mindepth 1 -not -path "$CR/0.159.0$TT*" -exec touch -h -d '3 hours ago' {} +
  ( exec -a codex-daemon "$CR/0.158.0$TT/codex-held" -c 'read -r -t 300 _ <>"$1"' _ "$TMP/codex-held.fifo" ) & HOLDERS+=($!)
  # DIVE-6329 chrome-cache: what a pre-1.42.1 browser plugin left in ~/.cache.
  CC="$TMP/home/.cache"
  for d in tmp.DEADAAAAAA playwright_chromiumdev_profile-DEADBB tmp.HELDAAAAAA tmp.YOUNGAAAAA tmp.COOKIEAAAA tmp.ROOTFILEAA; do
    mkdir -p "$CC/$d/Default/Cache/Cache_Data" "$CC/$d/Default/Code Cache/js"
    head -c 65536 /dev/zero >"$CC/$d/Default/Cache/Cache_Data/data_1"
  done
  echo cookie >"$CC/tmp.COOKIEAAAA/Default/Cookies"
  echo '{}' >"$CC/tmp.ROOTFILEAA/Local State"
  mkdir -p "$TMP/home/victim2/Default/Cache"; echo precious >"$TMP/home/victim2/Default/Cache/data"
  ln -s "$TMP/home/victim2" "$CC/tmp.SYMLINKAAA"
  mkdir -p "$CC/tmp.notmatch"; echo keep >"$CC/tmp.notmatch/f"
  find "$CC" -mindepth 1 -not -path "$CC/tmp.YOUNGAAAAA*" -exec touch -h -d '3 hours ago' {} +
  ( cd "$CC/tmp.HELDAAAAAA/Default/Cache" && exec sleep 300 ) & HOLDERS+=($!)
  # DIVE-6329 pip: the stub records argv and purges the way `pip cache purge` does.
  mkdir -p "$CC/pip/http-v2" "$TMP/home/.local/bin"; head -c 65536 /dev/zero >"$CC/pip/http-v2/blob"
  cat >"$TMP/home/.local/bin/pip3" <<'PIP'
#!/usr/bin/env bash
echo "pip $*" >>"$HOME/pip-calls"
[[ "$*" == "cache purge" ]] && rm -rf "$HOME/.cache/pip/"*
exit 0
PIP
  chmod +x "$TMP/home/.local/bin/pip3"
  # Chrome's real modes (mkstemp 0600, mkdtemp 0700). An unprivileged run keeps a
  # group/other-readable entry as UNKNOWN while other uids' processes are unreadable.
  chmod 600 "$T"/.com.google.Chrome.* "$T"/.org.chromium.Chromium.*
  chmod 700 "$T"/scoped_dirDEAD03 "$T"/scoped_dirHELDCWD "$T"/scoped_dirYOUNGINSIDE
  old "$T"/.com.google.Chrome.[DH]* "$T"/.org.chromium.Chromium.* "$T"/scoped_dirDEAD03 "$T"/scoped_dirHELDCWD "$T"/scoped_dirYOUNGINSIDE
  sleep 0.5   # let the holders open/map/cd before the scan
  mkproc
}

# mkproc [<blind euid>] — the proc tree the sweep scans: the REAL /proc entries of
# this harness's holders, plus (optionally) one planted pid whose fd dir and maps
# are unreadable, running as <blind euid>. That is what an unprivileged scan sees
# of another uid's process, made deterministic.
export FIVEDIVE_DISK_PROC_ROOT="$TMP/proc"
mkproc() {
  local p; chmod -R u+rwX "$TMP/proc" 2>/dev/null; rm -rf "$TMP/proc"; mkdir -p "$TMP/proc"
  for p in "${HOLDERS[@]}" "$$"; do ln -s "/proc/$p" "$TMP/proc/$p"; done
  if [[ -n "${1:-}" ]]; then
    mkdir -p "$TMP/proc/999999/fd"; : >"$TMP/proc/999999/maps"
    printf 'Name:\tchrome\nUid:\t%s\t%s\t%s\t%s\n' "$1" "$1" "$1" "$1" >"$TMP/proc/999999/status"
    chmod 000 "$TMP/proc/999999/fd" "$TMP/proc/999999/maps"
  fi
}

mutant() {
  sed -E "$1" "$SRC/cmd_disk.sh" >"$TMP/mut.sh"
  if cmp -s "$SRC/cmd_disk.sh" "$TMP/mut.sh"; then bad_t "mutation '$1' matched nothing — the guard it targets moved"; return 1; fi
  if ! bash -n "$TMP/mut.sh" 2>/dev/null; then bad_t "mutation '$1' broke the syntax — it would 'pass' by deleting nothing"; return 1; fi
}
run_sweep() { ( source "${1:-$SRC/cmd_disk.sh}"; cmd_disk_sweep "${@:2}" ) >"$TMP/out" 2>&1; }

echo "== sweep on the real code"
plant
run_sweep "$SRC/cmd_disk.sh"
check "old unheld Chrome temp file is removed"            '[[ ! -e $T/.com.google.Chrome.DEAD01 ]]'
check "old unheld Chromium temp file is removed"          '[[ ! -e $T/.org.chromium.Chromium.DEAD02 ]]'
check "old unheld scoped_dir is removed"                  '[[ ! -e $T/scoped_dirDEAD03 ]]'
check "old file HELD OPEN by a process is kept"           '[[ -e $T/.com.google.Chrome.HELDFD ]]'
check "old file held only by a MEMORY MAP is kept"        '[[ -e $T/.com.google.Chrome.HELDMAP ]]'
check "old scoped_dir that is a process CWD is kept"      '[[ -e $T/scoped_dirHELDCWD ]]'
check "young Chrome temp file is kept"                    '[[ -e $T/.com.google.Chrome.YOUNG ]]'
check "scoped_dir with a young file inside is kept"       '[[ -e $T/scoped_dirYOUNGINSIDE/new ]]'
check "non-allowlisted /tmp file is never touched"        '[[ -e $T/notchrome.txt && -e $T/.com.google.Chromium-lookalike ]]'
check "a scoped_dir SYMLINK is not followed (target kept)" '[[ -e $TMP/home/victim/data && -L $T/scoped_dirSYMLINK ]]'
check "a planted file under the user's home survives"     '[[ -e $TMP/home/project/important.txt ]]'
check "npm cache is cleaned through npm itself"           'grep -qx "npm cache clean --force" "$TMP/home/npm-calls" 2>/dev/null && [[ ! -e $TMP/home/.npm/_cacache ]]'
check "npm's _npx dir (not the download cache) survives"  '[[ -e $TMP/home/.npm/_npx/keep ]]'
( umask 002; run_sweep "$SRC/cmd_disk.sh" )
check "nvm: the cache is emptied through nvm itself"      '[[ -d $TMP/home/.nvm/.cache && ! -e $TMP/home/.nvm/.cache/bin ]]'
check "nvm: under umask 002 the new cache folder is still not group-writable" '[[ $(stat -c %a "$TMP/home/.nvm/.cache") == 755 ]]' "$(stat -c %a "$TMP/home/.nvm/.cache")"
check "codex: an old, unheld, non-current release is removed"   '[[ ! -e $CR/0.157.1$TT ]]'
check "codex: the CURRENT release is kept (negative control)"     '[[ -e $CR/0.160.0$TT/codex ]]'
check "codex: the NEWEST release is kept"                         '[[ -e $CR/0.162.1$TT/codex ]]'
check "codex: a release a process runs from is kept"              '[[ -e $CR/0.158.0$TT/codex-held ]]'
check "codex: a release touched in the last hour is kept"         '[[ -e $CR/0.159.0$TT/codex ]]'
check "codex: a non-version name is never touched"                '[[ -e $CR/.tmp-staging/codex ]]'
check "codex: a package with no current pointer is kept whole"    '[[ -e $TMP/home/.codex/packages/standalone/releases/0.1.0/codex ]]'
check "codex: the log line counts every state"                    'grep -qE "class=codex-releases freed_kb=[1-9][0-9]* removed=1 kept_current=1 kept_newest=1 kept_live=1 kept_young=1 kept_unknown=2 kept_other=1 failed=0" "$FIVEDIVE_DISK_SWEEP_LOG"' "$(grep codex "$FIVEDIVE_DISK_SWEEP_LOG")"
check "chrome-cache: old unheld cache-only tmp.* dir is removed"  '[[ ! -e $CC/tmp.DEADAAAAAA ]]'
check "chrome-cache: old unheld playwright profile cache is removed" '[[ ! -e $CC/playwright_chromiumdev_profile-DEADBB ]]'
check "chrome-cache: a dir a process holds is kept (negative control)" '[[ -e $CC/tmp.HELDAAAAAA/Default/Cache/Cache_Data/data_1 ]]'
check "chrome-cache: a young dir is kept"                         '[[ -e $CC/tmp.YOUNGAAAAA ]]'
check "chrome-cache: a dir holding Cookies is not cache — kept"   '[[ -e $CC/tmp.COOKIEAAAA/Default/Cookies ]]'
check "chrome-cache: a dir with a top-level file is not cache — kept" '[[ -e "$CC/tmp.ROOTFILEAA/Local State" ]]'
check "chrome-cache: a symlink is not followed (target kept)"     '[[ -e $TMP/home/victim2/Default/Cache/data && -L $CC/tmp.SYMLINKAAA ]]'
check "chrome-cache: a name off the pattern is never touched"     '[[ -e $CC/tmp.notmatch/f ]]'
check "chrome-cache: the log line counts every state"             'grep -qE "class=chrome-cache freed_kb=[1-9][0-9]* removed=2 kept_live=1 kept_young=1 kept_unknown=0 kept_not_cache=2 failed=0" "$FIVEDIVE_DISK_SWEEP_LOG"' "$(grep chrome-cache "$FIVEDIVE_DISK_SWEEP_LOG")"
check "pip cache is purged through pip itself"                    'grep -qx "pip cache purge" "$TMP/home/pip-calls" 2>/dev/null && [[ ! -e $CC/pip/http-v2 ]] && grep -qE "class=pip freed_kb=[1-9][0-9]* users_cleaned=1 " "$FIVEDIVE_DISK_SWEEP_LOG"' "$(grep class=pip "$FIVEDIVE_DISK_SWEEP_LOG")"
check "the log names what it freed, per class"            'grep -qE "class=chrome-tmp freed_kb=[1-9][0-9]* removed=3 kept_live=3 kept_young=2 kept_unknown=0 failed=0" "$FIVEDIVE_DISK_SWEEP_LOG" && grep -qE "class=npm freed_kb=[1-9]" "$FIVEDIVE_DISK_SWEEP_LOG" && grep -q "disk-sweep total freed_kb=" "$FIVEDIVE_DISK_SWEEP_LOG"' "$(cat "$FIVEDIVE_DISK_SWEEP_LOG" 2>/dev/null)"

echo "== blindness: a process the scan cannot read keeps what it could be holding"
plant; mkproc "$(id -u)"; : >"$FIVEDIVE_DISK_SWEEP_LOG"
run_sweep "$SRC/cmd_disk.sh"
check "an unreadable process of the OWNER's uid -> old entries kept as UNKNOWN" '[[ -e $T/.com.google.Chrome.DEAD01 && -e $T/scoped_dirDEAD03 ]] && grep -qE "class=chrome-tmp .*kept_unknown=[1-9]" "$FIVEDIVE_DISK_SWEEP_LOG"' "$(cat "$FIVEDIVE_DISK_SWEEP_LOG")"
check "an unreadable process of the OWNER's uid -> chrome-cache keeps its dead dir as UNKNOWN" '[[ -e $CC/tmp.DEADAAAAAA ]] && grep -qE "class=chrome-cache .*kept_unknown=[1-9]" "$FIVEDIVE_DISK_SWEEP_LOG"'
check "an unreadable process of the OWNER's uid -> codex keeps every release" '[[ -e $CR/0.157.1$TT ]] && grep -q "kept-package=.*app-server-daemon reason=holders-unreadable" "$FIVEDIVE_DISK_SWEEP_LOG"'
plant; mkproc 4242; : >"$FIVEDIVE_DISK_SWEEP_LOG"
echo shared >"$T/.com.google.Chrome.WORLDREAD"; chmod 644 "$T/.com.google.Chrome.WORLDREAD"; old "$T/.com.google.Chrome.WORLDREAD"
run_sweep "$SRC/cmd_disk.sh"
check "another uid unreadable: a 0600 entry is still swept"              '[[ ! -e $T/.com.google.Chrome.DEAD01 ]]'
check "another uid unreadable: a world-readable entry is kept (UNKNOWN)" '[[ -e $T/.com.google.Chrome.WORLDREAD ]] && grep -qE "class=chrome-tmp .*kept_unknown=1 " "$FIVEDIVE_DISK_SWEEP_LOG"' "$(cat "$FIVEDIVE_DISK_SWEEP_LOG")"
if mutant 's/if \[\[ -n "\$\{_DISK_BLIND\[\$owner\]:-\}" \]\] \|\|/if false ||/'; then
  plant; mkproc "$(id -u)"; run_sweep "$TMP/mut.sh"
  check "MUTANT no-blind-owner-check deletes under blindness (guard is load-bearing)" '[[ ! -e $T/.com.google.Chrome.DEAD01 ]]'
fi

echo "== dry run deletes nothing"
plant; : >"$FIVEDIVE_DISK_SWEEP_LOG"
run_sweep "$SRC/cmd_disk.sh" --dry-run
check "--dry-run removes no Chrome entry"                 '[[ -e $T/.com.google.Chrome.DEAD01 && -e $T/scoped_dirDEAD03 ]]'
check "--dry-run runs no npm"                             '[[ ! -e $TMP/home/npm-calls && -e $TMP/home/.npm/_cacache/content/blob ]]'
check "--dry-run removes no codex release and no cache dir"  '[[ -e $CR/0.157.1$TT && -e $CC/tmp.DEADAAAAAA ]]'
check "--dry-run runs no pip"                                 '[[ ! -e $TMP/home/pip-calls && -e $CC/pip/http-v2/blob ]]'
check "--dry-run lists the new classes' candidates"           'grep -qE "class=codex-releases freed_kb=[1-9][0-9]* removed=1 .*dry_run=1" "$FIVEDIVE_DISK_SWEEP_LOG" && grep -qE "class=chrome-cache freed_kb=[1-9][0-9]* removed=2 .*dry_run=1" "$FIVEDIVE_DISK_SWEEP_LOG" && grep -qE "class=pip freed_kb=[1-9][0-9]* users_cleaned=1 .*dry_run=1" "$FIVEDIVE_DISK_SWEEP_LOG"' "$(grep -E 'codex|cache|pip' "$FIVEDIVE_DISK_SWEEP_LOG")"
check "--dry-run still reports what it would free"        'grep -qE "class=chrome-tmp freed_kb=[1-9][0-9]* removed=3 .*dry_run=1" "$FIVEDIVE_DISK_SWEEP_LOG"'

echo "== mutation arms: each guard removed must let its case go wrong"
if mutant '/if _disk_held "\$e"; then live=/d'; then
  plant; run_sweep "$TMP/mut.sh"
  check "MUTANT no-holder-check deletes the held file (guard is load-bearing)" '[[ ! -e $T/.com.google.Chrome.HELDFD ]]'
fi
if mutant '/grep -hF -- " \$root\/" "\$DISK_PROC"/,/awk -v r=/d'; then
  plant; run_sweep "$TMP/mut.sh"
  check "MUTANT no-maps-scan deletes the mmapped file (maps scan is load-bearing)" '[[ ! -e $T/.com.google.Chrome.HELDMAP && -e $T/.com.google.Chrome.HELDFD ]]'
fi
if mutant '/-mmin "-\$DISK_CHROME_MIN_AGE"/,+2d'; then
  plant; run_sweep "$TMP/mut.sh"
  check "MUTANT no-age-check deletes the young file (age guard is load-bearing)" '[[ ! -e $T/.com.google.Chrome.YOUNG ]]'
fi
if mutant 's/\\\( -type f -o -type d \\\) //'; then
  plant; run_sweep "$TMP/mut.sh"
  check "MUTANT no-type-filter follows the symlink (type filter is load-bearing)" '[[ ! -e $TMP/home/victim/data || ! -L $T/scoped_dirSYMLINK ]]'
fi

echo "== pip busy: a running pip keeps the cache"
plant; : >"$FIVEDIVE_DISK_SWEEP_LOG"
( exec -a pip3 sleep 300 ) & HOLDERS+=($!); sleep 0.3
run_sweep "$SRC/cmd_disk.sh"
check "a user with a pip running is skipped, cache untouched"  '[[ ! -e $TMP/home/pip-calls && -e $CC/pip/http-v2/blob ]] && grep -qE "class=pip freed_kb=0 users_cleaned=0 users_busy=1" "$FIVEDIVE_DISK_SWEEP_LOG"' "$(grep class=pip "$FIVEDIVE_DISK_SWEEP_LOG")"

if mutant "s/'umask 022; /'/"; then
  plant; ( umask 002; run_sweep "$TMP/mut.sh" )
  check "MUTANT no-umask leaves the nvm cache folder group-writable (umask is load-bearing)" '[[ $(stat -c %a "$TMP/home/.nvm/.cache") == 775 ]]'
fi
echo "== DIVE-6329 mutation arms"
if mutant '/if \[\[ "\$e" == "\$cur" \]\]; then current=/d'; then
  plant; run_sweep "$TMP/mut.sh"
  check "MUTANT no-current-keep deletes the current release (guard is load-bearing)" '[[ ! -e $CR/0.160.0$TT ]]'
fi
if mutant '/if \[\[ "\$name" == "\$newest" \]\]; then newest_n=/d'; then
  plant; run_sweep "$TMP/mut.sh"
  check "MUTANT no-newest-keep deletes the newest release (guard is load-bearing)" '[[ ! -e $CR/0.162.1$TT ]]'
fi
if mutant "s/\\[0-9A-Za-z\\._-\\]/[0-9A-Za-z.-]/"; then
  plant; : >"$FIVEDIVE_DISK_SWEEP_LOG"; run_sweep "$TMP/mut.sh"
  check "MUTANT no-underscore version regex keeps the dead triple-named release (the it1 box finding)" '[[ -e $CR/0.157.1$TT ]] && grep -qE "class=codex-releases .*removed=0 .*kept_other=[1-9]" "$FIVEDIVE_DISK_SWEEP_LOG"'
fi
if mutant 's/if \[\[ -z "\$cur" \]\] \|\| /if /'; then
  plant; run_sweep "$TMP/mut.sh"
  check "MUTANT no-current-skip deletes in a package with no pointer (guard is load-bearing)" '[[ ! -e $TMP/home/.codex/packages/standalone/releases/0.1.0 ]]'
fi
if mutant '/^ {6,}if _disk_held "\$e"; then live=/d'; then
  plant; run_sweep "$TMP/mut.sh"
  check "MUTANT no-holder-check deletes the running codex release and the held cache dir" '[[ ! -e $CR/0.158.0$TT && ! -e $CC/tmp.HELDAAAAAA ]]'
fi
if mutant 's/if ! _disk_chrome_cache_shape "\$e"; then shape=\$\(\(shape \+ 1\)\); continue; fi//'; then
  plant; run_sweep "$TMP/mut.sh"
  check "MUTANT no-shape-check deletes the dir holding Cookies (shape test is load-bearing)" '[[ ! -e $CC/tmp.COOKIEAAAA ]]'
fi

echo "== agent-tmp: finished sessions' temp folders, only when the disk is nearly full (DIVE-11346)"
# Ported from ops host-bin/5dive-tmp-sweep.test.sh (1-9 and 13a-13g), with their
# mutations. One fixture is built once and restored before each run. The other
# classes are stubbed: this grades agent-tmp through the real `disk sweep` verb.
for p in "${HOLDERS[@]}"; do kill "$p" 2>/dev/null; done; HOLDERS=()
rm -rf "${T:?}" "${TMP:?}/home"; mkdir -p "$T" "$TMP/home"
AB="$T/claude-$(id -u)"; AP="$AB/-proj"; AS="$AB/s"; TX="$TMP/home/.claude/projects/-proj"
U=00000000-0000-4000-8000-0000000000   # reserved-fake session ids, two digits short
aold() { find "$1" -exec touch -h -d "-${2:-8} days" {} +; }
agit() { git -c user.name=t -c user.email=t@example.com -C "$@"; }
apushed() { # <dir> <branch> — a fully pushed clone whose exclude file ignores .env and build output
  git init -q "$1"; echo x >"$1/f"; printf 'node_modules/\n.next/\n.env\n' >"$1/.git/info/exclude"
  git -C "$1" add f; agit "$1" commit -q -m a; git -C "$1" remote add origin "$TMP/up.git"
  git -C "$1" push -q origin "HEAD:refs/heads/$2"; git -C "$1" fetch -q origin
}
mkdir -p "$TX" "$TMP/home/victim"; echo precious >"$TMP/home/victim/data"; aold "$TMP/home/victim"
for i in 01 02 03 04 05 06; do mkdir -p "$AP/$U$i"; echo x >"$AP/$U$i/f"; [[ $i == 04 ]] || echo '{}' >"$TX/$U$i.jsonl"; done
aold "$TX" 20                                                      # 04: its own transcript is already cleaned up
touch -d '-9 days' "$TX/${U}03.jsonl"                              # 03: the newest transcript here, itself old
mkdir -p "$TMP/home/.claude/projects/-other" "$TMP/home/.claude/projects/-idle"
echo "{\"cwd\":\"/x/${U}05/y\"}" >"$TMP/home/.claude/projects/-other/${U}99.jsonl"    # 05: named by a fresh transcript ...
echo '/s/000000000002/scratchpad' >>"$TMP/home/.claude/projects/-other/${U}99.jsonl"  # ... and so is short id 02
echo '/s/000000000021/scratchpad' >"$TMP/home/.claude/projects/-idle/${U}98.jsonl"    # 21: an idle agent's current session
aold "$TMP/home/.claude/projects/-idle" 30
mkdir -p "$AP/not-a-session" "$AB/loose-dir"; echo x >"$AP/not-a-session/f"; echo x >"$AB/loose-file"; echo x >"$AS-lookalike"
ln -s "$TMP/home/victim" "$AP/${U}07"; echo '{}' >"$TX/${U}07.jsonl"; touch -d '-20 days' "$TX/${U}07.jsonl"
ln -s "$TMP/home/victim" "$AP/${U}01/link"
git init -q --bare "$TMP/up.git"
for i in 01 02 03 04 05 06 07 08 09 10 11 12 13 14 15 16 21; do mkdir -p "$AS/0000000000$i/scratchpad"; echo x >"$AS/0000000000$i/scratchpad/f"; done
ar() { printf '%s' "$AS/0000000000$1/scratchpad/r"; }
for i in 03 05 06 07 09 10 11 12 13 14 15 16; do apushed "$(ar $i)" "b$i"; done
agit "$(ar 03)" commit -q --allow-empty -m unpushed
echo y >"$(ar 06)/f"; agit "$(ar 06)" stash -q
agit "$(ar 07)" commit -q --allow-empty -m tagged; git -C "$(ar 07)" tag only; git -C "$(ar 07)" reset -q --hard HEAD~1
git clone -q --bare "$(ar 05)" "$AS/000000000008/scratchpad/b.git"
echo SECRET=1 >"$(ar 09)/.env"
mkdir -p "$(ar 10)/node_modules/x" "$(ar 10)/.next"; echo x >"$(ar 10)/node_modules/x/i.js"; echo x >"$(ar 10)/.next/o"
git -C "$(ar 11)" worktree add -q --detach "$TMP/outside-wt"
echo z >"$(ar 12)/new-file"
echo z >"$(ar 13)/new-file"; git -C "$(ar 13)" config status.showUntrackedFiles no
echo z >"$(ar 14)/f"; git -C "$(ar 14)" update-index --assume-unchanged f
echo z >"$(ar 15)/f"; git -C "$(ar 15)" update-index --skip-worktree f
: >"$(ar 16)/.git/HEAD"                                            # a copy git cannot read
aold "$AB"; aold "$AP/${U}06" 6; touch "$AS/000000000004/scratchpad/f"
cp -a "$AB" "$TMP/ab.keep"
AALL="u01 u02 u03 u04 u05 u06 s01 s02 s03 s04 s05 s06 s07 s08 s09 s10 s11 s12 s13 s14 s15 s16 s21"
apath() { if [[ $1 == u* ]]; then printf '%s' "-proj/$U${1#u}"; else printf '%s' "s/0000000000${1#s}"; fi; }
# arestore [<ids>] — put the fixture back: all of it, or only these folders, so a
# mutation arm pays git for the repos it grades and no others. u02 stays in place
# throughout: a process holds it, and /proc names what is held by path.
arestore() {
  local id p; ASET="${1:-$AALL}"
  for id in $AALL; do p="$(apath "$id")"; [[ $id == u02 ]] || rm -rf "${AB:?}/${p:?}"; done
  for id in $ASET; do p="$(apath "$id")"; [[ $id == u02 && -e "$AB/$p" ]] || cp -a "$TMP/ab.keep/$p" "$AB/$p"; done
  : >"$FIVEDIVE_DISK_SWEEP_LOG"
}
# asweep [<source>] [<flag>] — DF is "<used> <avail>"; errexit is ON, as in the bundle.
asweep() {
  ( export FIVEDIVE_DISK_EUID=0 FIVEDIVE_DISK_FAKE_DF="${DF:-91 9}" FIVEDIVE_DISK_ALARM_PATH="${ALARM_PATH:-$TMP}"
    source "${1:-$SRC/cmd_disk.sh}"
    for f in chrome_tmp node_caches codex_releases chrome_cache pip system; do eval "_disk_sweep_$f() { :; }"; done
    eval "${SHIM:-}"; set -e; cmd_disk_sweep ${2:+"$2"}; echo COMPLETED ) >"$TMP/out" 2>&1
}
# agone — which of the restored folders are gone.
agone() { local id out=""; for id in $ASET; do [[ -e "$AB/$(apath "$id")" ]] || out+="$id "; done; printf '%s' "${out% }"; }
alog() { grep agent-tmp "$FIVEDIVE_DISK_SWEEP_LOG"; }

arestore; ( exec 3<"$AP/${U}02/f"; exec sleep 300 ) & HOLDERS+=($!)
sleep 0.5; mkproc
arestore; DF="89 11" asweep
check "agent-tmp: at 11% free nothing is deleted, and the log says why" '[[ -z "$(agone)" ]] && grep -q "skipped=disk-not-low free_pct=11 runs_under_pct=10" <<<"$(alog)"' "gone=$(agone) $(cat "$TMP/out")"
DF="90 10" asweep
check "agent-tmp: at exactly 10% free nothing is deleted"               '[[ -z "$(agone)" ]]' "gone=$(agone)"
SHIM='_disk_is_root() { return 1; }' asweep
check "agent-tmp: a run that is not root deletes nothing"               '[[ -z "$(agone)" ]] && grep -q skipped=not-root <<<"$(alog)"' "$(alog)"
ALARM_PATH=/proc asweep
check "agent-tmp: a temp folder on another disk than the low one is left alone" '[[ -z "$(agone)" ]] && grep -q skipped=not-on-the-low-disk <<<"$(alog)"' "$(alog)"
asweep "" --dry-run
check "agent-tmp: --dry-run deletes nothing and names what it would"    '[[ -z "$(agone)" ]] && [[ $(alog | grep -c "would-remove agent=$ME kb=[0-9]* path=") == 5 ]]' "$(alog)"
arestore; asweep
WANT="u01 u04 s01 s05 s10"
check "agent-tmp: at 9% free exactly the finished, week-old, fully saved folders go" '[[ "$(agone)" == "$WANT" ]] && grep -q COMPLETED "$TMP/out"' "want '$WANT' got '$(agone)' $(cat "$TMP/out")"
while read -r id what; do
  check "agent-tmp: keeps $what" '[[ -e "$AB/$(apath "$id")" ]]'
done <<'L'
u02 a folder a process has open
u03 the agent's newest (current) session, however old
u05 a session a fresh transcript names
u06 a folder written 6 days ago
s02 a short id a fresh transcript names
s21 a short id an idle agent's current session names
s03 an unpushed commit
s04 a folder written just now
s06 a stash
s07 a commit only a tag names
s08 a bare clone
s09 an ignored .env in a pushed clone
s11 a repo that a worktree elsewhere still uses
s12 an untracked file
s13 an untracked file the repo's own config hides
s14 a change hidden by assume-unchanged
s15 a change hidden by skip-worktree
s16 a git copy git cannot read
L
check "agent-tmp: loose files and any other name are never touched"     '[[ -e $AB/loose-file && -e $AB/loose-dir && -e $AS-lookalike && -e $AP/not-a-session/f ]]'
check "agent-tmp: a symlink is not followed, as the folder or inside it" '[[ -L $AP/${U}07 && -e $TMP/home/victim/data ]]'
check "agent-tmp: each removal is logged with agent, size and path"     'grep -qE " removed agent=$ME kb=[1-9][0-9]* path=$AP/${U}01$" <<<"$(alog)" && [[ $(alog | grep -c " removed agent=") == 5 ]]' "$(alog)"
check "agent-tmp: the summary counts every state"                       'grep -qE "freed_kb=[1-9][0-9]* removed=5 kept_live=1 kept_young=2 kept_named=4 kept_unsaved_git=11 kept_unknown=0 kept_other=1 kept_enough_space=0 failed=0$" <<<"$(alog)"' "$(alog | tail -1)"
arestore; SHIM='_disk_as() { echo "$*" >>"$TMP/as"; shift; "$@"; }' asweep
check "agent-tmp: every git and every rm runs as the folder's owner"    '[[ $(grep -c "^$ME rm -rf " "$TMP/as") == 5 ]] && grep -q "^$ME env .* git .* status " "$TMP/as" && ! grep -vq "^$ME " "$TMP/as"' "$(head -3 "$TMP/as")"
arestore; SHIM='_disk_free_pct() { if [[ -e "$AP/${U}01" && -e "$AP/${U}04" && -e "$AS/000000000001" && -e "$AS/000000000005" && -e "$AS/000000000010" ]]; then echo 9; else echo 10; fi; }' asweep
check "agent-tmp: it stops as soon as 10% is free again"                '[[ $(agone | wc -w) == 1 ]] && grep -qE "removed=1 .*kept_enough_space=[4-9]" <<<"$(alog)"' "gone=$(agone) $(alog)"

echo "== agent-tmp: no answer keeps everything"
arestore "u01 s01"; mkproc 0; asweep
check "agent-tmp: one process it cannot read, whoever owns it -> all kept" '[[ -z "$(agone)" ]] && grep -q "unknown_reason=holders-unreadable" <<<"$(alog)"' "gone=$(agone) $(alog)"
arestore "u01 s01"; chmod -R u+rwX "$TMP/proc" 2>/dev/null; rm -rf "${TMP:?}/proc"; mkdir "$TMP/proc"; asweep
check "agent-tmp: no process list at all -> all kept"                   '[[ -z "$(agone)" ]] && grep -q "unknown_reason=holders-unreadable" <<<"$(alog)"' "gone=$(agone)"
arestore "u01 s01"; mkproc; chmod 000 "$TMP/home/.claude/projects/-other/${U}99.jsonl"; asweep; chmod 600 "$TMP/home/.claude/projects/-other/${U}99.jsonl"
check "agent-tmp: a transcript it cannot read -> all kept"              '[[ -z "$(agone)" ]] && grep -q "unknown_reason=transcripts-unreadable" <<<"$(alog)"' "gone=$(agone)"
arestore "u01 s01"; chmod 000 "$TMP/home/.claude/projects/-other"; asweep; chmod 700 "$TMP/home/.claude/projects/-other"
check "agent-tmp: a transcript folder it cannot read -> all kept"       '[[ -z "$(agone)" ]] && grep -q "unknown_reason=transcripts-unreadable" <<<"$(alog)"' "gone=$(agone)"
arestore "u01 s01"; mv "$TMP/home/.claude" "$TMP/home/.claude-away"; asweep
check "agent-tmp: an agent with no transcripts at all -> all kept"      '[[ -z "$(agone)" ]] && grep -qE "removed=0 .*kept_unknown=3 " <<<"$(alog)"' "gone=$(agone) $(alog)"
mutant '/if \[\[ -z "\$tx" \]\]; then unknown=/d' && { arestore "u01 s01"; asweep "$TMP/mut.sh"; }
check "MUTANT agent-tmp without the no-transcripts check deletes: u01"  '[[ ! -e $AP/${U}01 ]]' "gone=$(agone)"
mv "$TMP/home/.claude-away" "$TMP/home/.claude"
arestore "u01 s01"; chmod 000 "$AP/${U}01"; asweep; chmod 700 "$AP/${U}01" 2>/dev/null
check "agent-tmp: a folder it cannot look into is kept"                 '[[ -e $AP/${U}01 && ! -e $AS/000000000001 ]]' "gone=$(agone)"
arestore "u01 s01"; DF="x y" asweep
check "agent-tmp: free space it cannot read -> all kept"                '[[ -z "$(agone)" ]] && grep -q skipped=free-space-unreadable <<<"$(alog)"' "gone=$(agone)"

# A full disk: bash cannot write the temp file behind a big `<<<`, so the command
# reading it never runs. `ulimit -f` with SIGXFSZ ignored fails that write the same
# way, without root. s17 hides one untracked file and s18 one hidden change, each in
# an answer over the limit.
AFULL='trap "" XFSZ; ulimit -f 80'
for i in 17 18; do
  mkdir -p "$AS/0000000000$i/scratchpad"; apushed "$(ar $i)" "b$i"
  ( cd "$(ar $i)" && seq -f "a-long-file-name-so-that-the-listing-passes-the-limit-%05g" 1 1500 | xargs touch )
done
git -C "$(ar 18)" add .; agit "$(ar 18)" commit -q -m many; git -C "$(ar 18)" push -q origin HEAD:refs/heads/b18; git -C "$(ar 18)" fetch -q origin
echo z >"$(ar 18)/f"; git -C "$(ar 18)" update-index --assume-unchanged f
mkdir "$TMP/full.keep"; mv "$AS/000000000017" "$AS/000000000018" "$TMP/full.keep/"; aold "$TMP/full.keep"
afull() { # <source> — both folders fresh, then one sweep on the "full disk"
  arestore "s01"; rm -rf "${AS:?}/000000000017" "${AS:?}/000000000018"
  cp -a "$TMP/full.keep/." "$AS/"; SHIM="$AFULL" asweep "$1"
}
afull ""
check "agent-tmp: a full disk that hides git's answer keeps the folder"  '[[ -e $(ar 17) && -e $(ar 18) && ! -e $AS/000000000001 ]] && grep -q "cannot create temp file" "$TMP/out"' "$(tail -5 "$TMP/out")"
if mutant 's/done <<<"\$st" \|\| return 0/done <<<"$st"/; s/\[\[ "\$\((LC_ALL=C grep) -cE (.*) <<<"\$n"\)" == 0 \]\] \|\| return 0/\1 -qE \2 <<<"$n" \&\& return 0/'; then
  afull "$TMP/mut.sh"
  check "MUTANT agent-tmp reading 'did not run' as 'nothing unsaved' deletes: s17 s18" '[[ ! -e $(ar 17) && ! -e $(ar 18) ]]' "$(tail -5 "$TMP/out")"
fi
rm -rf "$AS/000000000017" "$AS/000000000018"

echo "== agent-tmp mutation arms: each guard removed must let its folder go"
# amut <sed-expr> <ids that must now be gone> <guard>
amut() {
  mutant "$1" || return 0
  arestore "$2"; asweep "$TMP/mut.sh"; local id miss=""
  for id in $2; do [[ " $(agone) " == *" $id "* ]] || miss+="$id "; done
  check "MUTANT agent-tmp without $3 deletes: $2" '[[ -z "$miss" ]]' "still kept: $miss gone=$(agone) $(tail -3 "$TMP/out")"
}
amut 's/if ! _disk_week_old "\$e"; then/if false; then/'                           "u06 s04" "the 7-day check"
amut 's/DISK_AGENT_TMP_DAYS=7 /DISK_AGENT_TMP_DAYS=5 /'                            "u06"     "the full 7 days"
amut 's/^    files\+=\("\$\{nf\[@\]\}"\)$//'                                       "u03 s21" "the current-session check"
amut 's/if \[\[ -n "\$\{_DISK_NAMED\[.*named=.*$/if false; then :/'                "u03 u05 s02 s21" "the transcript check"
amut 's/elif _disk_unsaved_git .*; then unsaved=/elif false; then unsaved=/'       "s03 s06 s07 s08 s09 s11 s12 s13 s14 s15 s16" "the git check"
amut 's/refs=\(HEAD --all\)/refs=(HEAD --branches)/'                               "s06 s07" "stash and tag refs"
amut 's/ --untracked-files=normal//'                                               "s13"     "--untracked-files=normal"
amut '/grep -cE .\^\[a-zS\] /d'                                                    "s14 s15" "the hidden-change check"
amut 's/-e "\$d\/objects" \|\| -e "\$d\/refs"/-e "$d\/none"/'                      "s08"     "the bare-repo check"
amut 's/n="\$\{n#worktree \}"; .*$/:/'                                             "s11"     "the outside-worktree check"
amut 's/=~ \$DISK_REBUILDABLE/=~ ./'                                                "s09"     "the ignored-file check"
if mutant 's/if \(\( pct >= DISK_PRESSURE_PCT \)\); then$/if false; then/; s/if \(\( pct >= DISK_PRESSURE_PCT \)\); then roomy=.*$//'; then
  arestore "$WANT"; DF="89 11" asweep "$TMP/mut.sh"
  check "MUTANT agent-tmp without the 10% line deletes at 11% free" '[[ "$(agone)" == "$WANT" ]]' "gone=$(agone)"
fi
amut '/^ +if _disk_held "\$e"; then live=/d'                                       "u02"     "the open-file check"   # last: it removes the held folder
check "agent-tmp: only 5dive agents' folders are looked at, never a person's own login" \
  '[[ "$(source "$SRC/cmd_disk.sh"; unset FIVEDIVE_DISK_USERS; getent() { printf "%s\n" root:x:0:0::/root: ubuntu:x:1000:1000::/home/ubuntu: claude:x:1001:1001::/home/claude: agent-ann:x:1002:1002::/home/agent-ann: agentsmith:x:1003:1003::/home/agentsmith:; }; _disk_seats | cut -d: -f1 | tr "\n" " ")" == "claude agent-ann " ]]'
for p in "${HOLDERS[@]}"; do kill "$p" 2>/dev/null; done; HOLDERS=()

echo "== alarm: once per low episode, re-armed on recovery, retried if undelivered"
for p in "${HOLDERS[@]}"; do kill "$p" 2>/dev/null; done; HOLDERS=()
rm -f "$STATE_DIR/disk.json"
alarm() {
  ( source "${ALARM_SRC:-$SRC/cmd_disk.sh}"
    _disk_alarm_deliver() { echo "SENT $1" >>"$TMP/sent"; return "${DELIVER_RC:-0}"; }
    cmd_disk_alarm ) >>"$TMP/alarm.out" 2>&1
}
sent() { grep -c '^SENT' "$TMP/sent" 2>/dev/null || echo 0; }
: >"$TMP/sent"
FIVEDIVE_DISK_FAKE_DF="91 9"  alarm
FIVEDIVE_DISK_FAKE_DF="95 5"  alarm
check "at 9% and 5% free (the old 10% line) nobody is told" '! grep -q "^SENT" "$TMP/sent"'
FIVEDIVE_DISK_FAKE_DF="96 4"  alarm
FIVEDIVE_DISK_FAKE_DF="97 3"  alarm
check "under 5% free the owner is told exactly once"       '[[ $(sent) == 1 ]]' "sent=$(sent)"
check "the message names the free percentage, plainly"     'grep -q "SENT Your 5dive box .* 4% free" "$TMP/sent"'
FIVEDIVE_DISK_FAKE_DF="93 7"  alarm
check "between the alarm and re-arm lines stays quiet"      '[[ $(sent) == 1 ]]'
FIVEDIVE_DISK_FAKE_DF="50 50" alarm
FIVEDIVE_DISK_FAKE_DF="96 4"  alarm
check "after recovery a new low episode alarms again"      '[[ $(sent) == 2 ]]' "sent=$(sent)"
rm -f "$STATE_DIR/disk.json"; : >"$TMP/sent"
FIVEDIVE_DISK_FAKE_DF="96 4" DELIVER_RC=1 alarm
FIVEDIVE_DISK_FAKE_DF="96 4" DELIVER_RC=0 alarm
FIVEDIVE_DISK_FAKE_DF="96 4" DELIVER_RC=0 alarm
check "an undelivered alarm is retried, then told once"    '[[ $(sent) == 2 ]] && grep -q UNDELIVERED "$TMP/alarm.out"' "sent=$(sent)"

echo "== alarm: told again when it keeps dropping, never for holding steady (DIVE-11122)"
# retell_walk — the chill-gorge shape: told at 4%, then it sits, then slides to 0.
# Prints the SENT count after each step so one walk grades every rule.
retell_walk() {
  rm -f "$STATE_DIR/disk.json"; : >"$TMP/sent"; local df out=""
  for df in "96 4" "96 4" "96 4" "96 4" "97 3" "98 2" "98 2" "98 2" "99 1" "99 1" "100 0" "100 0"; do
    FIVEDIVE_DISK_FAKE_DF="$df" alarm; out+="$(sent) "
  done
  printf '%s' "$out"
}
W=$(retell_walk)
#                 4 4 4 4 3 2 2 2 1 1 0 0
check "holding at 4% after the tell sends nothing more (no daily nag)" '[[ "$W" == "1 1 1 1 "* ]]' "walk=$W"
check "one point lower (3%) is not yet a repeat"                     '[[ "$(cut -d" " -f5 <<<"$W")" == 1 ]]' "walk=$W"
check "two points under the last tell (4% -> 2%) tells again"         '[[ "$(cut -d" " -f6 <<<"$W")" == 2 ]]' "walk=$W"
check "holding at 2% after that repeat sends nothing more"            '[[ "$(cut -d" " -f7-8 <<<"$W")" == "2 2" ]]' "walk=$W"
check "reaching 1% always tells, once"                               '[[ "$(cut -d" " -f9-10 <<<"$W")" == "3 3" ]]' "walk=$W"
check "0% after the 1% tell adds nothing (1% was the last word)"      '[[ "$W" == *"3 3 3 3 " ]]' "walk=$W"
check "the repeat says it is still filling and from where"           'grep -q "SENT Your 5dive box .* still filling up: 2% free now, down from 4%" "$TMP/sent"'
check "the 1% repeat measures from the last tell (2%), not the first" 'grep -q "1% free now, down from 2%" "$TMP/sent"'
check "the log records the told value it compares against"           'grep -q "already_told=1 told_at_pct=4" "$TMP/alarm.out"'
rm -f "$STATE_DIR/disk.json"; : >"$TMP/sent"
FIVEDIVE_DISK_FAKE_DF="97 3" alarm; FIVEDIVE_DISK_FAKE_DF="99 1" alarm; FIVEDIVE_DISK_FAKE_DF="99 1" alarm
check "a jump from 3% straight to 1% is one repeat, not two"          '[[ $(sent) == 2 ]]' "sent=$(sent)"
FIVEDIVE_DISK_FAKE_DF="93 7" alarm; FIVEDIVE_DISK_FAKE_DF="50 50" alarm; FIVEDIVE_DISK_FAKE_DF="96 4" alarm
check "the 10% re-arm is unchanged: 7% stays quiet, recovery then 4% is a fresh first alarm" \
  '[[ $(sent) == 3 ]] && [[ "$(tail -1 "$TMP/sent")" == *"almost out of disk space: 4% free"* ]] && grep -q "disk-alarm re-armed free_pct=50" "$TMP/alarm.out"' "sent=$(sent)"
rm -f "$STATE_DIR/disk.json"; : >"$TMP/sent"
FIVEDIVE_DISK_FAKE_DF="96 4" alarm
FIVEDIVE_DISK_FAKE_DF="98 2" DELIVER_RC=1 alarm; FIVEDIVE_DISK_FAKE_DF="98 2" alarm; FIVEDIVE_DISK_FAKE_DF="98 2" alarm
check "an undelivered repeat is retried next tick, then told once"   '[[ $(sent) == 3 ]] && [[ "$(jq -r .alarm_free_pct "$STATE_DIR/disk.json")" == 2 ]]' "sent=$(sent) state=$(cat "$STATE_DIR/disk.json")"
printf '{"alarm_told":true}' >"$STATE_DIR/disk.json"; : >"$TMP/sent"
FIVEDIVE_DISK_FAKE_DF="96 4" alarm; FIVEDIVE_DISK_FAKE_DF="97 3" alarm
check "a state from before this fix (no told value) measures from the 5% line" '[[ $(sent) == 1 ]] && grep -q "down from 5%" "$TMP/sent"' "sent=$(sent)"
# Mutation arm: the pre-fix one-shot (told -> return) must fail the same walk.
if mutant 's/^  if \[\[ "\$told" == true \]\]; then$/  if [[ "$told" == true ]]; then _disk_log "disk-alarm low free_pct=$pct already_told=1"; return 0; fi; if false; then/'; then
  W=$(ALARM_SRC="$TMP/mut.sh" retell_walk)
  check "MUTANT one-shot alarm (pre-DIVE-11122) stays silent from 4% down to 0" '[[ "$W" == "1 1 1 1 1 1 1 1 1 1 1 1 " ]]' "walk=$W"
fi

echo "== tick: sweeps daily, hourly under pressure"
rm -f "$STATE_DIR/disk.json"; : >"$FIVEDIVE_DISK_SWEEP_LOG"
tick() { ( source "$SRC/cmd_disk.sh"; _disk_alarm_deliver() { return 0; }; cmd_disk_tick ) >/dev/null 2>&1; }
sweeps() { grep -c 'disk-sweep total' "$FIVEDIVE_DISK_SWEEP_LOG" 2>/dev/null || echo 0; }
FIVEDIVE_DISK_FAKE_DF="50 50" tick; FIVEDIVE_DISK_FAKE_DF="50 50" tick
check "with room, two ticks in a row sweep once"            '[[ $(sweeps) == 1 ]]' "sweeps=$(sweeps)"
jq '.last_sweep_at -= 7200' "$STATE_DIR/disk.json" >"$STATE_DIR/d" && mv "$STATE_DIR/d" "$STATE_DIR/disk.json"
FIVEDIVE_DISK_FAKE_DF="95 5" tick
check "at 5% free (under the pressure line, not yet the alarm) a tick sweeps again after 1h"  '[[ $(sweeps) == 2 ]]' "sweeps=$(sweeps)"

echo "== local-only: the snap class never wakes snapd (DIVE-7574 N3)"
(
  mkdir -p "$TMP/snapbin"; printf '#!/usr/bin/env bash\necho "snap $*" >>"%s/snap-calls"\n' "$TMP" >"$TMP/snapbin/snap"
  chmod +x "$TMP/snapbin/snap"; export PATH="$TMP/snapbin:$PATH"; : >"$TMP/snap-calls"
  source "$SRC/cmd_disk.sh"
  _disk_is_root() { return 0; }; apt-get() { return 0; }
  local_only_on() { return 0; }
  _DISK_FREED_KB=0; _disk_sweep_system 0 >/dev/null
  grep -q 'class=snap skipped=local-only' "$DISK_SWEEP_LOG" && [[ ! -s "$TMP/snap-calls" ]] || exit 1
  local_only_on() { return 1; }
  _disk_sweep_system 0 >/dev/null; grep -q 'snap list --all' "$TMP/snap-calls"
); rc=$?
check "local-only on: the sweep runs no snap command (snap list woke snapd → Snap Store lookups); off: it still sweeps snaps" '[[ $rc == 0 ]]' "rc=$rc calls=$(cat "$TMP/snap-calls" 2>&1)"

echo "== wiring"
check "build.sh bundles src/cmd_disk.sh"                   'grep -qx "  src/cmd_disk.sh" build.sh'
check "main dispatches the disk verb"                      'grep -qE "^    disk\)" src/main.sh && grep -q "cmd_disk \"\$@\"" src/main.sh'
check "install.sh writes the hourly cron, gated on the bundle" 'grep -q "grep -q '"'"'cmd_disk_tick'"'"' \"\$BIN_DIR/5dive\"" install.sh && grep -q "root /usr/local/bin/5dive disk tick" install.sh'

echo
echo "disk_sweep_unit: $PASS passed, $FAIL failed ($((PASS + FAIL)) arms)"
(( FAIL == 0 ))
