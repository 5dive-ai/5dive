# -------- DIVE-5190: box disk — the SAFE sweep and the low-disk alarm --------
#
# 2026-09-29 05:15Z lodar's own box (exact-swallow, 38G) hit 100%. What filled it
# was not user data: /tmp held 3.0G of Chrome leftovers — 256 entries of
# `.com.google.Chrome.*` (9.7M each) and `scoped_dir*` (52M each). Chrome leaves
# them when it is KILLED rather than closed, so a day of browser use grows the
# disk by gigabytes. main cleared it by hand (100% -> 87%) with the Chrome temp
# entries, the npm and nvm download caches, apt's archive cache and disabled snap
# revisions. This file is that hand-clear, made safe enough to run unattended.
#
# lodar, same thread: "deleting users storage unattended is not good idea can end
# up deleting something useful" / "so should be safe logic only". So:
#
# AN ALLOWLIST, NEVER A DENYLIST. Each class below is named, and anything not
# named is never touched — no home, no project, no agent memory or transcript,
# no model cache, no reaped-agent backup, no node version. A class is on the list
# only if a tool REBUILDS it on its own:
#
#   chrome-tmp  top-level entries of /tmp named `.com.google.Chrome.*`,
#               `.org.chromium.Chromium.*` or `scoped_dir*`, older than 60 min
#               (nothing inside modified since) AND not held by any process —
#               no open fd, no cwd, no memory map (Chrome MAPS its shared-memory
#               files, so an fd scan alone would call a live browser's file dead).
#               Regular files and directories only; a symlink is never followed.
#   npm         `npm cache clean --force`, per user, as that user — never rm on a
#               path. Skipped for a user with an npm/npx running right now.
#   nvm         `nvm cache clear`, per user, as that user.
#   apt         `apt-get clean`.
#   snap        `snap remove <name> --revision=<rev>` for revisions snapd itself
#               lists as `disabled`.
#   codex-releases  old Codex release dirs, `~/.codex/packages/<pkg>/releases/<ver>`
#               (DIVE-6329: 9 of them, ~3.7G, on chill-gorge). KEPT: the release the
#               `current` pointer names, the newest one (a rollback, or an update the
#               pointer has not moved to yet), any release a process runs from or
#               holds, anything touched in the last 60 min, and any name that is
#               not a plain version. No resolvable `current` -> the package is
#               skipped whole (UNKNOWN keeps). Claude Code's own version dirs are
#               not here: its installer already keeps only two.
#   chrome-cache  `~/.cache/tmp.XXXXXXXXXX` / `playwright_chromiumdev_profile-XXXXXX`
#               dirs holding NOTHING but `Default/` with Chrome's cache dirs in it:
#               the cache half of a throwaway browser profile, leaked before the
#               browser plugin's 1.42.1 (DIVE-6327; 473 dirs, ~3.1G on chill-gorge).
#               Same three states and holder scan as chrome-tmp.
#   pip         `pip cache purge`, per user, as that user — never rm on a path.
#               Skipped for a user with a pip running right now.
#   journald is NOT swept: install.sh already caps it with a SystemMaxUse drop-in
#               (DIVE-948), which is the bound the row asks for.
#
# THE ONE EXCEPTION, agent-tmp (DIVE-11346). No tool rebuilds an agent's scratch
# files, so this class is on the list by lodar's word and not by the rule above.
# He approved it on 2026-12-23 04:04Z, in these terms and no wider: on customer
# servers, when under 10% of the disk is free, also clear temp files of finished
# agent sessions, only if untouched for 7 days, always keeping unsaved code.
# Widening any of these needs a new yes from him:
#   when        only under the pressure line, measured again before each removal,
#               and only if the temp folder is on the disk that is low.
#   what        /tmp/claude-<uid>/<project>/<session uuid>/ and the newer
#               /tmp/claude-<uid>/s/<12 digits>/, of a 5dive agent's own uid. Loose
#               files and every other name are never touched. The CLI sets no TMPDIR
#               for a seat, so there is no second place to look.
#   only if ALL hold: no process has it open; nothing in it was written in 7 days;
#               no transcript written in 7 days names it, nor does the newest
#               transcript of any project (an idle agent's current session); no
#               git copy in it may hold unsaved work (_disk_unsaved_git).
#   no answer to any of these keeps the folder. Root only: nobody else sees every
#               process. Symlinks are never followed. git and rm run as the agent,
#               never as root. Each removal is logged: agent, size, path.
#
# THREE STATES for a chrome-tmp entry, and only one of them deletes: DEAD (old and
# unheld) is removed; LIVE (held) and YOUNG are kept; UNKNOWN is kept. UNKNOWN is
# what an unprivileged run sees for any entry whose owner has processes it cannot
# read — the cron runs as root, where the /proc scan is complete. The scan reads
# `Permission denied` specifically (LC_ALL=C): /proc churns while it is walked and
# a vanished pid is a race, not blindness (community/wiki/a-scoped-reclaim-behind-
# an-unscoped-alarm-can-only-offer-spend.md). A non-root run ignores root-owned
# holders it cannot see; it can only unlink its OWN entries anyway (sticky /tmp).
#
# THE ALARM. Under 5% free (lodar 2026-09-30: tell them at 95% full, not 90%)
# the box owner is told through the same paired chat the gate alerts use. After
# that tell the alarm stays quiet while the disk holds steady (no daily nag about
# a disk the owner chose to live with), but it tells again when free space drops
# DISK_RETELL_DROP points (2) below the last told value, and always once at 1%
# (DIVE-11122: one message 13 days before a full-box outage was too thin). The
# episode ends, and the alarm re-arms, when the disk recovers past the re-arm line.
# A tick that cannot deliver does not mark the episode told, so it retries next
# hour rather than going silent.
#
# CADENCE: /etc/cron.d/5dive-disk runs `disk tick` hourly. The tick sweeps once a
# day, or every hour while the disk is under the pressure line (10% free), then
# checks the alarm.

DISK_TMP_ROOT="${FIVEDIVE_DISK_TMP_ROOT:-/tmp}"
# Test seam: the harness points this at a proc tree of its own holders (plus a
# planted unreadable pid) so blindness is a fixture, not whatever else this uid
# happens to run. IGNORED as root: an empty proc root would make every entry read
# as unheld, and the cron is root.
DISK_PROC="/proc"
if [[ -n "${FIVEDIVE_DISK_PROC_ROOT:-}" && "$EUID" -ne 0 ]]; then DISK_PROC="$FIVEDIVE_DISK_PROC_ROOT"; fi
DISK_CHROME_MIN_AGE="${FIVEDIVE_DISK_CHROME_MIN_AGE_MIN:-60}"
DISK_AGENT_TMP_DAYS=7   # lodar's number (DIVE-11346), so deliberately not an env knob
DISK_SWEEP_LOG="${FIVEDIVE_DISK_SWEEP_LOG:-/var/log/5dive/disk-sweep.log}"
DISK_ALARM_PATH="${FIVEDIVE_DISK_ALARM_PATH:-/}"
DISK_ALARM_PCT="${FIVEDIVE_DISK_ALARM_PCT:-5}"
DISK_REARM_PCT="${FIVEDIVE_DISK_REARM_PCT:-10}"
DISK_RETELL_DROP="${FIVEDIVE_DISK_RETELL_DROP:-2}"   # DIVE-11122: points below the last tell that earn another
DISK_LAST_PCT=1                                        # always told once on reaching this
DISK_PRESSURE_PCT="${FIVEDIVE_DISK_PRESSURE_PCT:-10}"   # hourly sweeps start here, ahead of the alarm
DISK_SWEEP_EVERY="${FIVEDIVE_DISK_SWEEP_EVERY_S:-82800}"   # ~daily; the cron is hourly
DISK_PRESSURE_SWEEP_EVERY="${FIVEDIVE_DISK_PRESSURE_SWEEP_EVERY_S:-3600}"

_disk_state_file() { printf '%s/disk.json' "$STATE_DIR"; }
_disk_is_root()    { [[ "${FIVEDIVE_DISK_EUID:-$EUID}" -eq 0 ]]; }

_disk_log() {
  local line; line="$(date -u '+%Y-%m-%dT%H:%M:%SZ') $*"
  printf '%s\n' "$line"
  mkdir -p "$(dirname "$DISK_SWEEP_LOG")" 2>/dev/null || true
  printf '%s\n' "$line" >>"$DISK_SWEEP_LOG" 2>/dev/null || true
}

# Percent of the filesystem still free to write, the way df's Use% counts it
# (used/(used+avail)), so this and `df -h` never disagree. Test seam: a fake
# "<used_kb> <avail_kb>" pair.
_disk_free_pct() {
  local used avail
  if [[ -n "${FIVEDIVE_DISK_FAKE_DF:-}" ]]; then read -r used avail <<<"$FIVEDIVE_DISK_FAKE_DF"
  else read -r used avail < <(df -P -k "$1" 2>/dev/null | awk 'NR==2{print $3, $4}'); fi
  [[ "${used:-}" =~ ^[0-9]+$ && "${avail:-}" =~ ^[0-9]+$ ]] || return 1
  (( used + avail > 0 )) || return 1
  printf '%s' $(( avail * 100 / (used + avail) ))
}

_disk_kb() { local k; k=$(du -sk -x -- "$1" 2>/dev/null | awk '{print $1}') || true; printf '%s' "${k:-0}"; }
_disk_dry_tag() { if [[ "$1" == 1 ]]; then printf ' dry_run=1'; fi; }

# _disk_scan_holders [<root>] — every path under <root> (default DISK_TMP_ROOT)
# that a live process holds (fd, cwd, exe or memory map) goes into _DISK_HELD; the uid of every process we could
# not read goes into _DISK_BLIND. Globals, not stdout: `x=$(fn)` would run this in
# a subshell and lose the blind set, which is a flag about the measurement.
declare -gA _DISK_HELD=()
declare -gA _DISK_BLIND=()
_disk_scan_holders() {
  _DISK_HELD=() _DISK_BLIND=()
  local root="${1:-$DISK_TMP_ROOT}" errf p pid uid
  errf=$(mktemp) || return 1
  while IFS= read -r p; do
    [[ -n "$p" ]] && _DISK_HELD["$p"]=1
  done < <(
    LC_ALL=C find "$DISK_PROC"/[0-9]*/fd "$DISK_PROC"/[0-9]*/cwd "$DISK_PROC"/[0-9]*/exe -maxdepth 1 -lname "$root/*" -printf '%l\n' 2>>"$errf"
    LC_ALL=C grep -hF -- " $root/" "$DISK_PROC"/[0-9]*/maps 2>>"$errf" \
      | awk -v r="$root/" '{i=index($0, r); if (i) { s=substr($0, i); sub(/ \(deleted\)$/, "", s); print s }}'
  )
  while IFS= read -r pid; do
    # EFFECTIVE uid: it is what owns /proc/<pid>/fd, and so what we are blind to.
    uid=$(awk '/^Uid:/{print $3; exit}' "$DISK_PROC/$pid/status" 2>/dev/null) || uid=""
    [[ -n "$uid" ]] && _DISK_BLIND["$uid"]=1
  done < <(grep -F 'Permission denied' "$errf" | grep -oE "^[a-z]+: '?$DISK_PROC/[0-9]+/" | grep -oE '[0-9]+/$' | tr -d / | sort -u)
  rm -f "$errf"
}

# _disk_held <entry> — is the entry, or anything under it, held by a process?
_disk_held() {
  local e="$1" p
  [[ -n "${_DISK_HELD[$e]:-}" ]] && return 0
  for p in "${!_DISK_HELD[@]}"; do
    [[ "$p" == "$e/"* ]] && return 0
  done
  return 1
}

# _disk_sweep_chrome_tmp <dry> — the one class that deletes by path, so it carries
# every guard. Prints one summary line.
_disk_sweep_chrome_tmp() {
  local dry="$1" e kb owner mode me freed=0 removed=0 live=0 young=0 unknown=0 failed=0 blind_other=0 u
  me=$(id -u)
  [[ -d "$DISK_TMP_ROOT" ]] || { _disk_log "disk-sweep class=chrome-tmp skipped=no-dir root=$DISK_TMP_ROOT"; return 0; }
  _disk_scan_holders || { _disk_log "disk-sweep class=chrome-tmp skipped=scan-failed"; return 0; }
  for u in "${!_DISK_BLIND[@]}"; do [[ "$u" != 0 ]] && blind_other=1; done
  while IFS= read -r -d '' e; do
    owner=$(stat -c %u -- "$e" 2>/dev/null) || continue
    mode=$(stat -c %a -- "$e" 2>/dev/null) || continue
    if ! _disk_is_root && [[ "$owner" != "$me" ]]; then continue; fi
    # UNKNOWN: a process we could not read could be holding it.
    if [[ -n "${_DISK_BLIND[$owner]:-}" ]] || { (( 10#${mode: -2} != 0 )) && (( blind_other )); }; then
      unknown=$((unknown + 1)); continue
    fi
    if [[ -n "$(find "$e" -mmin "-$DISK_CHROME_MIN_AGE" -print -quit 2>/dev/null)" ]]; then
      young=$((young + 1)); continue
    fi
    if _disk_held "$e"; then live=$((live + 1)); continue; fi
    kb=$(_disk_kb "$e")
    if [[ "$dry" == 1 ]]; then
      removed=$((removed + 1)); freed=$((freed + kb))
    elif rm -rf --one-file-system -- "$e" 2>/dev/null && [[ ! -e "$e" ]]; then
      removed=$((removed + 1)); freed=$((freed + kb))
    else
      failed=$((failed + 1))
    fi
  done < <(find "$DISK_TMP_ROOT" -mindepth 1 -maxdepth 1 \( -type f -o -type d \) \
             \( -name '.com.google.Chrome.*' -o -name '.org.chromium.Chromium.*' -o -name 'scoped_dir*' \) \
             -print0 2>/dev/null)
  _DISK_FREED_KB=$(( _DISK_FREED_KB + freed ))
  _disk_log "disk-sweep class=chrome-tmp freed_kb=$freed removed=$removed kept_live=$live kept_young=$young kept_unknown=$unknown failed=$failed$(_disk_dry_tag "$dry")"
}

# Users whose caches the sweep may clean, as "name:home" lines: root and real
# login accounts (uid >= 1000), never nobody. Test seam: FIVEDIVE_DISK_USERS.
_disk_users() {
  if [[ -n "${FIVEDIVE_DISK_USERS:-}" ]]; then tr ' ' '\n' <<<"$FIVEDIVE_DISK_USERS"; return 0; fi
  getent passwd | awk -F: '($3 == 0 || $3 >= 1000) && $3 != 65534 && $6 != "" {print $1 ":" $6}'
}

# _disk_as <user> <cmd...> — run a cleaner as the cache's owner, so it can never
# write a root-owned file into a user's home.
_disk_as() {
  local u="$1"; shift
  if [[ "$u" == "$(id -un)" ]]; then "$@"; else sudo -n -u "$u" -H "$@"; fi
}

# The npm a user would get: their nvm's newest, else the one on PATH. Any npm
# cleans the same ~/.npm cache; node has to sit next to it on PATH.
_disk_npm_for() {
  local home="$1" n
  n=$(ls -1d "$home"/.nvm/versions/node/*/bin/npm 2>/dev/null | sort -V | tail -1) || n=""
  [[ -n "$n" && -x "$n" ]] || n=$(command -v npm 2>/dev/null) || n=""
  printf '%s' "$n"
}

_disk_sweep_node_caches() {
  local dry="$1" line u home npm before after freed=0 cleaned=0 busy=0 skipped=0 nvm_freed=0 nvm_cleaned=0
  while IFS= read -r line; do
    u="${line%%:*}" home="${line#*:}"
    [[ -n "$u" && -d "$home" ]] || continue
    if ! _disk_is_root && [[ "$u" != "$(id -un)" ]]; then continue; fi
    if [[ -d "$home/.npm/_cacache" ]]; then
      npm=$(_disk_npm_for "$home")
      if [[ -z "$npm" ]]; then skipped=$((skipped + 1))
      elif pgrep -u "$u" -f 'npm-cli\.js|npx-cli\.js|/bin/npm( |$)|/bin/npx( |$)' >/dev/null 2>&1; then busy=$((busy + 1))
      else
        before=$(_disk_kb "$home/.npm/_cacache")
        if [[ "$dry" == 1 ]]; then freed=$((freed + before)); cleaned=$((cleaned + 1))
        elif _disk_as "$u" env HOME="$home" PATH="$(dirname "$npm"):/usr/local/bin:/usr/bin:/bin" \
               timeout 600 "$npm" cache clean --force >/dev/null 2>&1; then
          after=$(_disk_kb "$home/.npm/_cacache"); freed=$((freed + (before > after ? before - after : 0))); cleaned=$((cleaned + 1))
        else skipped=$((skipped + 1)); fi
      fi
    fi
    if [[ -s "$home/.nvm/nvm.sh" && -d "$home/.nvm/.cache" ]]; then
      # `nvm cache clear` recreates .cache: under root cron's umask it came back
      # group-writable every hour (DIVE-11188).
      before=$(_disk_kb "$home/.nvm/.cache")
      if [[ "$dry" == 1 ]]; then nvm_freed=$((nvm_freed + before)); nvm_cleaned=$((nvm_cleaned + 1))
      elif _disk_as "$u" env HOME="$home" NVM_DIR="$home/.nvm" timeout 300 bash -c \
             'umask 022; . "$NVM_DIR/nvm.sh" --no-use >/dev/null 2>&1 && nvm cache clear' >/dev/null 2>&1; then
        after=$(_disk_kb "$home/.nvm/.cache"); nvm_freed=$((nvm_freed + (before > after ? before - after : 0))); nvm_cleaned=$((nvm_cleaned + 1))
      fi
    fi
  done < <(_disk_users)
  _DISK_FREED_KB=$(( _DISK_FREED_KB + freed + nvm_freed ))
  _disk_log "disk-sweep class=npm freed_kb=$freed users_cleaned=$cleaned users_busy=$busy users_skipped=$skipped"
  _disk_log "disk-sweep class=nvm freed_kb=$nvm_freed users_cleaned=$nvm_cleaned"
}

# _disk_uid_of <user> — numeric uid, empty when unknown. Test seam: the harness
# lists only its own user.
_disk_uid_of() { id -u "$1" 2>/dev/null || true; }

# _disk_old <path> — nothing at or under it modified in the last
# DISK_CHROME_MIN_AGE minutes (the same hour chrome-tmp waits).
_disk_old() { [[ -z "$(find "$1" -mmin "-$DISK_CHROME_MIN_AGE" -print -quit 2>/dev/null)" ]]; }

# _disk_rm <dry> <path> <kb> — delete one swept entry; bumps the caller's
# freed/removed/failed counters (bash dynamic scope).
_disk_rm() {
  if [[ "$1" == 1 ]]; then removed=$((removed + 1)); freed=$((freed + $3))
  elif rm -rf --one-file-system -- "$2" 2>/dev/null && [[ ! -e "$2" ]]; then removed=$((removed + 1)); freed=$((freed + $3))
  else failed=$((failed + 1)); fi
}

# _disk_codex_current <pkg dir> — the release dir the `current` pointer names
# (`<pkg>/current` or `<pkg>/releases/current`, a symlink to the release or to a
# file inside it), printed as a path directly under <pkg>/releases. Nothing
# printed when no pointer resolves: the caller then keeps the whole package.
_disk_codex_current() {
  local pkg="$1" ptr t rel="$1/releases"
  for ptr in "$pkg/current" "$rel/current"; do
    [[ -L "$ptr" ]] || continue
    t=$(readlink -f -- "$ptr" 2>/dev/null) || continue
    [[ -e "$t" ]] || continue
    rel=$(readlink -f -- "$pkg/releases" 2>/dev/null) || return 0
    [[ "$t" == "$rel/"* ]] || continue
    t="${t#"$rel/"}"; t="${t%%/*}"
    [[ -n "$t" && -d "$pkg/releases/$t" ]] && { printf '%s' "$pkg/releases/$t"; return 0; }
  done
  return 0
}

# A release dir's name: a version, optionally followed by a build suffix. The
# real dirs carry the target triple, `0.162.1-x86_64-unknown-linux-musl`, and the
# `_` in it is why the suffix class has one (DIVE-6329, chill-gorge box arm).
DISK_CODEX_VER_RE='^v?[0-9]+(\.[0-9]+)+([-+.][0-9A-Za-z._-]+)?$'

# _disk_sweep_codex_releases <dry> — DIVE-6329. Old Codex release dirs under
# ~/.codex/packages/<pkg>/releases. Deletes by path, so every keep is checked.
_disk_sweep_codex_releases() {
  local dry="$1" line u home uid pkg cur newest e name kb freed=0 removed=0 failed=0
  local current=0 newest_n=0 live=0 young=0 unknown=0 other=0 pkgs=0
  while IFS= read -r line; do
    u="${line%%:*}" home="${line#*:}"
    [[ -n "$u" && -d "$home/.codex/packages" ]] || continue
    if ! _disk_is_root && [[ "$u" != "$(id -un)" ]]; then continue; fi
    uid=$(_disk_uid_of "$u")
    for pkg in "$home"/.codex/packages/*; do
      [[ -d "$pkg/releases" && ! -L "$pkg" && ! -L "$pkg/releases" ]] || continue
      # The real path: /proc names what a process holds by it, so a home reached
      # through a symlink would otherwise never match a holder.
      pkg=$(readlink -f -- "$pkg" 2>/dev/null) || continue
      pkgs=$((pkgs + 1))
      cur=$(_disk_codex_current "$pkg")
      newest=$(find "$pkg/releases" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null \
                 | grep -E "$DISK_CODEX_VER_RE" | sort -V | tail -1) || newest=""
      if [[ -z "$cur" ]] || ! _disk_scan_holders "$pkg/releases" || [[ -z "$uid" || -n "${_DISK_BLIND[$uid]:-}" ]]; then
        unknown=$((unknown + $(find "$pkg/releases" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l)))
        _disk_log "disk-sweep class=codex-releases kept-package=$pkg reason=$([[ -z "$cur" ]] && echo no-current || echo holders-unreadable)"
        continue
      fi
      while IFS= read -r -d '' e; do
        name="${e##*/}"
        if [[ "$e" == "$cur" ]]; then current=$((current + 1)); continue; fi
        if ! [[ "$name" =~ $DISK_CODEX_VER_RE ]]; then other=$((other + 1)); continue; fi
        if [[ "$name" == "$newest" ]]; then newest_n=$((newest_n + 1)); continue; fi
        if _disk_held "$e"; then live=$((live + 1)); continue; fi
        if ! _disk_old "$e"; then young=$((young + 1)); continue; fi
        kb=$(_disk_kb "$e"); _disk_rm "$dry" "$e" "$kb"
      done < <(find "$pkg/releases" -mindepth 1 -maxdepth 1 -type d -print0 2>/dev/null)
    done
  done < <(_disk_users)
  _DISK_FREED_KB=$(( _DISK_FREED_KB + freed ))
  _disk_log "disk-sweep class=codex-releases freed_kb=$freed removed=$removed kept_current=$current kept_newest=$newest_n kept_live=$live kept_young=$young kept_unknown=$unknown kept_other=$other failed=$failed packages=$pkgs$(_disk_dry_tag "$dry")"
}

# _disk_chrome_cache_shape <dir> — true only for the cache half of a throwaway
# Chrome profile: nothing in it but `Default/`, and nothing in that but Chrome's
# cache dirs. The same test the browser plugin's own reaper uses (DIVE-6327); a
# dir holding a cookie, a login or anything else is not this class.
_disk_chrome_cache_shape() {
  local d="$1" e
  for e in "$d"/* "$d"/.[!.]*; do
    [[ -e "$e" || -L "$e" ]] || continue
    [[ "$e" == "$d/Default" && -d "$e" && ! -L "$e" ]] || return 1
  done
  [[ -d "$d/Default" ]] || return 1
  for e in "$d"/Default/* "$d"/Default/.[!.]*; do
    [[ -e "$e" || -L "$e" ]] || continue
    [[ -d "$e" && ! -L "$e" ]] || return 1
    case "${e##*/}" in
      Cache|'Code Cache'|Storage|GPUCache|DawnCache|DawnGraphiteCache|DawnWebGPUCache) ;;
      *) return 1 ;;
    esac
  done
  return 0
}

# _disk_sweep_chrome_cache <dry> — DIVE-6329. Leaked throwaway-profile caches in
# each user's ~/.cache. Three states, as chrome-tmp: DEAD (old, cache-shaped,
# unheld) deletes; LIVE / YOUNG / UNKNOWN keep.
_disk_sweep_chrome_cache() {
  local dry="$1" line u home uid c e kb freed=0 removed=0 failed=0 live=0 young=0 unknown=0 shape=0
  while IFS= read -r line; do
    u="${line%%:*}" home="${line#*:}" c="${line#*:}/.cache"
    [[ -n "$u" && -d "$c" && ! -L "$c" ]] || continue
    if ! _disk_is_root && [[ "$u" != "$(id -un)" ]]; then continue; fi
    uid=$(_disk_uid_of "$u")
    [[ -n "$(find "$c" -mindepth 1 -maxdepth 1 -type d \( -name 'tmp.??????????' -o -name 'playwright_chromiumdev_profile-??????' \) -print -quit 2>/dev/null)" ]] || continue
    c=$(readlink -f -- "$c" 2>/dev/null) || continue   # /proc names holders by real path
    if ! _disk_scan_holders "$c"; then _disk_log "disk-sweep class=chrome-cache skipped=scan-failed home=$home"; continue; fi
    while IFS= read -r -d '' e; do
      if [[ -z "$uid" || "$(stat -c %u -- "$e" 2>/dev/null)" != "$uid" ]]; then shape=$((shape + 1)); continue; fi
      if ! _disk_chrome_cache_shape "$e"; then shape=$((shape + 1)); continue; fi
      if [[ -n "${_DISK_BLIND[$uid]:-}" ]]; then unknown=$((unknown + 1)); continue; fi
      if ! _disk_old "$e"; then young=$((young + 1)); continue; fi
      if _disk_held "$e"; then live=$((live + 1)); continue; fi
      kb=$(_disk_kb "$e"); _disk_rm "$dry" "$e" "$kb"
    done < <(find "$c" -mindepth 1 -maxdepth 1 -type d \( -name 'tmp.??????????' -o -name 'playwright_chromiumdev_profile-??????' \) -print0 2>/dev/null)
  done < <(_disk_users)
  _DISK_FREED_KB=$(( _DISK_FREED_KB + freed ))
  _disk_log "disk-sweep class=chrome-cache freed_kb=$freed removed=$removed kept_live=$live kept_young=$young kept_unknown=$unknown kept_not_cache=$shape failed=$failed$(_disk_dry_tag "$dry")"
}

# The pip a user would get: their own ~/.local one, else the one on PATH. Any
# pip purges the same ~/.cache/pip.
_disk_pip_for() {
  local home="$1" n
  for n in "$home/.local/bin/pip3" "$home/.local/bin/pip" "$(command -v pip3 2>/dev/null)" "$(command -v pip 2>/dev/null)"; do
    [[ -n "$n" && -x "$n" ]] && { printf '%s' "$n"; return 0; }
  done
  return 0
}

# _disk_sweep_pip <dry> — DIVE-6329. `pip cache purge` as the user, never rm.
_disk_sweep_pip() {
  local dry="$1" line u home pip before after freed=0 cleaned=0 busy=0 skipped=0
  while IFS= read -r line; do
    u="${line%%:*}" home="${line#*:}"
    [[ -n "$u" && -d "$home/.cache/pip" && ! -L "$home/.cache/pip" ]] || continue
    if ! _disk_is_root && [[ "$u" != "$(id -un)" ]]; then continue; fi
    pip=$(_disk_pip_for "$home")
    if [[ -z "$pip" ]]; then skipped=$((skipped + 1)); continue; fi
    if pgrep -u "$u" -f '(^|/)pip[0-9.]*( |$)|-m pip( |$)' >/dev/null 2>&1; then busy=$((busy + 1)); continue; fi
    before=$(_disk_kb "$home/.cache/pip")
    if [[ "$dry" == 1 ]]; then freed=$((freed + before)); cleaned=$((cleaned + 1))
    elif _disk_as "$u" env -u XDG_CACHE_HOME -u PIP_CACHE_DIR HOME="$home" PATH="$(dirname "$pip"):/usr/local/bin:/usr/bin:/bin" \
           timeout 600 "$pip" cache purge >/dev/null 2>&1; then
      after=$(_disk_kb "$home/.cache/pip"); freed=$((freed + (before > after ? before - after : 0))); cleaned=$((cleaned + 1))
    else skipped=$((skipped + 1)); fi
  done < <(_disk_users)
  _DISK_FREED_KB=$(( _DISK_FREED_KB + freed ))
  _disk_log "disk-sweep class=pip freed_kb=$freed users_cleaned=$cleaned users_busy=$busy users_skipped=$skipped$(_disk_dry_tag "$dry")"
}

_disk_sweep_system() {
  local dry="$1" before after freed name rev removed=0
  if ! _disk_is_root; then _disk_log "disk-sweep class=apt skipped=not-root"; _disk_log "disk-sweep class=snap skipped=not-root"; return 0; fi
  if command -v apt-get >/dev/null 2>&1; then
    before=$(_disk_kb /var/cache/apt/archives)
    if [[ "$dry" == 1 ]]; then freed=$before
    else timeout 300 apt-get clean >/dev/null 2>&1 || true; after=$(_disk_kb /var/cache/apt/archives); freed=$(( before > after ? before - after : 0 )); fi
    _DISK_FREED_KB=$(( _DISK_FREED_KB + freed ))
    _disk_log "disk-sweep class=apt freed_kb=$freed"
  fi
  # DIVE-7574 (N3): `snap list` wakes snapd, and a woken snapd asks the Snap
  # Store for its catalog: on a local-only box that is an outside lookup from a
  # cron job. Old snap revisions wait for the box to be online again.
  if command -v snap >/dev/null 2>&1 && declare -F local_only_on >/dev/null && local_only_on; then
    _disk_log "disk-sweep class=snap skipped=local-only"
  elif command -v snap >/dev/null 2>&1; then
    before=$(_disk_kb /var/lib/snapd/snaps)
    while read -r name rev; do
      [[ -n "$name" && "$rev" =~ ^[0-9]+$ ]] || continue
      if [[ "$dry" == 1 ]] || timeout 300 snap remove "$name" --revision="$rev" >/dev/null 2>&1; then removed=$((removed + 1)); fi
    done < <(LC_ALL=C snap list --all 2>/dev/null | awk 'NR>1 && $NF ~ /(^|,)disabled(,|$)/ {print $1, $3}')
    after=$(_disk_kb /var/lib/snapd/snaps); freed=$(( before > after ? before - after : 0 ))
    _DISK_FREED_KB=$(( _DISK_FREED_KB + freed ))
    _disk_log "disk-sweep class=snap freed_kb=$freed revisions_removed=$removed$(_disk_dry_tag "$dry")"
  fi
}

# -------- agent-tmp (DIVE-11346): finished sessions' temp folders --------
# Its limits are lodar's; they are in this file's header.

# The 5dive agents among _disk_users: a person's own login on the box is not one.
_disk_seats() {
  if [[ -n "${FIVEDIVE_DISK_USERS:-}" ]]; then _disk_users; return 0; fi
  _disk_users | grep -E '^(claude|agent-[^:]+):' || true
}

# _disk_week_old <dir> — true only when find answered and nothing was written in it.
_disk_week_old() {
  local o
  o=$(find "$1" -xdev -mmin "-$((DISK_AGENT_TMP_DAYS * 1440))" -print -quit 2>/dev/null) || return 1
  [[ -z "$o" ]]
}

# _disk_scan_transcripts <file of session ids, one per line> — the ids that a transcript written
# in the last 7 days names, or the newest transcript of any project does, go into
# _DISK_NAMED. Every user's transcripts are read. Returns 1 when any did not answer.
declare -gA _DISK_NAMED=()
_disk_scan_transcripts() {
  _DISK_NAMED=()
  local ids="$1" users list cut line r t us f rel slug i rc out
  local -a roots=() files=()
  local -A nt nf
  users=$(_disk_users) && [[ -n "$users" ]] || return 1
  while IFS= read -r line; do roots+=("${line#*:}/.claude/projects"); done <<<"$users" || return 1
  for r in "$AUTH_PROFILES_DIR"/*/claude/projects; do roots+=("$r"); done
  cut=$(( $(date +%s) - DISK_AGENT_TMP_DAYS * 86400 ))
  list=$(mktemp) || return 1
  for r in "${roots[@]}"; do
    [[ -e "$r" || -L "$r" ]] || continue
    nt=() nf=()
    find -L "$r" -type f -name '*.jsonl' -printf '%T@ %p\0' >"$list" 2>/dev/null || { rm -f "$list"; return 1; }
    while IFS= read -r -d '' line; do
      t="${line%% *}" f="${line#* }"; rel="${f#"$r"/}" slug="${rel%%/*}"
      us="${t#*.}"; us="${t%%.*}${us:0:6}"; t="${t%%.*}"
      if (( t >= cut )); then files+=("$f"); fi
      if [[ "$rel" == */* && "$rel" != */*/* ]] && (( 10#$us >= 10#${nt[$slug]:-0} )); then nt[$slug]="$us" nf[$slug]="$f"; fi
    done <"$list"
    files+=("${nf[@]}")
  done
  rm -f "$list"
  for f in "${files[@]}"; do f="${f##*/}"; _DISK_NAMED["${f%.jsonl}"]=1; done
  for (( i = 0; i < ${#files[@]}; i += 500 )); do
    rc=0
    out=$(set -o pipefail; LC_ALL=C grep -aohF -f "$ids" -- "${files[@]:i:500}" 2>/dev/null | sort -u) || rc=$?
    (( rc <= 1 )) || return 1   # 1 = no id named; anything above = a file did not answer
    while IFS= read -r t; do if [[ -n "$t" ]]; then _DISK_NAMED["$t"]=1; fi; done <<<"$out" || return 1
  done
  return 0
}

# _disk_unsaved_git <user> <dir> — 0 = something git-shaped under <dir> may hold work
# that exists nowhere else, or a question did not answer. Ported from ops
# host-bin/5dive-tmp-sweep holds_unsaved_git (747dc0bd); keep the two alike.
# HOLDS: any ref (branch, tag, stash) or HEAD not on a remote; changed or untracked files;
# ignored files other than rebuildable output, e.g. .env or notes; a repo that a worktree
# OUTSIDE <dir> still lives on; and every bare or mirror repo, which has no refs/remotes
# to prove anything by. Added here: a repo whose config hides its untracked files, one
# with assume-unchanged or skip-worktree files (git does not report their changes), and
# one that <user> does not own (git runs as <user>, never as root).
# On a full disk bash cannot make the temp file behind a big `<<<`, and the command
# then never runs. So each answer below is read in a form where "did not run" keeps
# the folder; `x=$(grep … <<<"$y") || x=""` would read it as "nothing unsaved".
DISK_REBUILDABLE='(^|/)(node_modules|\.next|\.turbo|\.vite|\.parcel-cache|\.cache|dist|build|target|coverage|__pycache__|\.pytest_cache)(/|$)|\.tsbuildinfo$|(^|/)next-env\.d\.ts$'
_disk_unsaved_git() {
  local list rc=0
  list=$(mktemp) || return 0
  find "$2" -xdev -name node_modules -prune -o -name .git -print0 -prune \
    -o -type f -name HEAD -print0 >"$list" 2>/dev/null || { rm -f "$list"; return 0; }
  _disk_any_unsaved_git "$1" "$2" <"$list" || rc=$?
  rm -f "$list"; return $rc
}
_disk_any_unsaved_git() {
  local u="$1" root g d n st wt common refs run
  root=$(readlink -f -- "$2") || return 0
  while IFS= read -r -d '' g; do
    d="${g%/*}"
    if [[ "${g##*/}" == HEAD ]]; then
      [[ -e "$d/objects" || -e "$d/refs" ]] && return 0
      continue
    fi
    [[ "$(stat -c %U -- "$d" 2>/dev/null)" == "$u" ]] || return 0
    run=(_disk_as "$u" env GIT_OPTIONAL_LOCKS=0 timeout 120 git -c core.fsmonitor=false -C "$d")
    common=$("${run[@]}" rev-parse --path-format=absolute --git-common-dir 2>/dev/null </dev/null) || return 0
    common=$(readlink -f -- "$common") || return 0
    if [[ "$common/" == "$root/"* ]]; then
      refs=(HEAD --all)
      wt=$("${run[@]}" worktree list --porcelain 2>/dev/null </dev/null) || return 0
      while IFS= read -r n; do
        n="${n#worktree }"; [[ -e "$n" && "$(readlink -f -- "$n")/" != "$root/"* ]] && return 0
      done < <(grep '^worktree ' <<<"$wt")
    else
      refs=(HEAD)   # a linked worktree: its branches, tags and stashes stay in the parent
    fi
    n=$("${run[@]}" rev-list --count "${refs[@]}" --not --remotes 2>/dev/null </dev/null) || return 0
    [[ "$n" == 0 ]] || return 0
    n=$("${run[@]}" ls-files -v 2>/dev/null </dev/null) || return 0
    [[ "$(LC_ALL=C grep -cE '^[a-zS] ' <<<"$n")" == 0 ]] || return 0
    st=$("${run[@]}" -c core.quotePath=false status --porcelain --ignored --untracked-files=normal 2>/dev/null </dev/null) || return 0
    while IFS= read -r n; do
      [[ -z "$n" || ( "$n" == '!! '* && "${n#!! }" =~ $DISK_REBUILDABLE ) ]] || return 0
    done <<<"$st" || return 0
  done
  return 1
}

# _disk_sweep_agent_tmp <dry> — the cheap questions first; the process scan and a
# second look at the age come last, right before the removal they protect.
_disk_sweep_agent_tmp() {
  local dry="$1" tag="disk-sweep class=agent-tmp" pct line u home uid root base proj e sid ids tx i kb why=""
  local freed=0 removed=0 failed=0 live=0 young=0 named=0 unsaved=0 unknown=0 other=0 roomy=0
  local -a cand=() who=() ref=() dead=() dead_who=()
  pct=$(_disk_free_pct "$DISK_ALARM_PATH") || { _disk_log "$tag skipped=free-space-unreadable"; return 0; }
  if (( pct >= DISK_PRESSURE_PCT )); then
    _disk_log "$tag skipped=disk-not-low free_pct=$pct runs_under_pct=$DISK_PRESSURE_PCT"; return 0
  fi
  if ! _disk_is_root; then _disk_log "$tag skipped=not-root"; return 0; fi
  root=$(readlink -f -- "$DISK_TMP_ROOT") && [[ -d "$root" ]] || { _disk_log "$tag skipped=no-dir root=$DISK_TMP_ROOT"; return 0; }
  if [[ "$(stat -c %d -- "$root" 2>/dev/null)" != "$(stat -c %d -- "$DISK_ALARM_PATH" 2>/dev/null)" ]]; then
    _disk_log "$tag skipped=not-on-the-low-disk root=$root"; return 0
  fi
  while IFS= read -r line; do
    u="${line%%:*}" home="${line#*:}"
    uid=$(_disk_uid_of "$u"); base="$root/claude-$uid"
    [[ -n "$uid" && -d "$base" && ! -L "$base" ]] || continue
    # An agent with no transcript at all: they are somewhere we do not look, so
    # "no transcript names it" would be no answer. One missing transcript is fine:
    # Claude deletes its own after a month, and the folder stays behind.
    tx=$(find -L "$home/.claude/projects" -maxdepth 2 -type f -name '*.jsonl' -print -quit 2>/dev/null) || tx=""
    while IFS= read -r -d '' e; do
      sid="${e##*/}" proj="${e%/*}"
      if [[ "$(stat -c %u -- "$base" "$proj" "$e" 2>/dev/null | sort -u)" != "$uid" ]]; then other=$((other + 1)); continue; fi
      if ! [[ "$sid" =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ || "${proj##*/}/$sid" =~ ^s/[0-9]{12}$ ]]; then
        other=$((other + 1)); continue
      fi
      if [[ -z "$tx" ]]; then unknown=$((unknown + 1)); continue; fi
      if ! _disk_week_old "$e"; then young=$((young + 1)); continue; fi
      cand+=("$e"); who+=("$u")
      # A short id is searched for as s/<id>: 12 bare digits also end many a uuid.
      if [[ "${proj##*/}" == s ]]; then ref+=("s/$sid"); else ref+=("$sid"); fi
    done < <(find "$base" -mindepth 2 -maxdepth 2 -type d -print0 2>/dev/null)
  done < <(_disk_seats)

  if (( ${#cand[@]} )); then
    if ids=$(mktemp) && printf '%s\n' "${ref[@]}" >"$ids" && _disk_scan_transcripts "$ids"; then
      for i in "${!cand[@]}"; do
        if [[ -n "${_DISK_NAMED[${ref[i]}]:-}" ]]; then named=$((named + 1))
        elif _disk_unsaved_git "${who[i]}" "${cand[i]}"; then unsaved=$((unsaved + 1))
        else dead+=("${cand[i]}"); dead_who+=("${who[i]}"); fi
      done
    else why=" unknown_reason=transcripts-unreadable"; unknown=$((unknown + ${#cand[@]})); fi
    rm -f "${ids:-}"
  fi
  if (( ${#dead[@]} )); then
    if ! readlink "$DISK_PROC/$$/cwd" >/dev/null 2>&1 || ! _disk_scan_holders "$root" || (( ${#_DISK_BLIND[@]} )); then
      why=" unknown_reason=holders-unreadable"; unknown=$((unknown + ${#dead[@]})); dead=()
    fi
  fi
  for i in "${!dead[@]}"; do
    e="${dead[i]}" u="${dead_who[i]}"
    pct=$(_disk_free_pct "$DISK_ALARM_PATH") || pct=100
    if (( pct >= DISK_PRESSURE_PCT )); then roomy=$((roomy + 1)); continue; fi
    if _disk_held "$e"; then live=$((live + 1)); continue; fi
    if ! _disk_week_old "$e"; then young=$((young + 1)); continue; fi
    kb=$(_disk_kb "$e")
    if [[ "$dry" == 1 ]]; then
      removed=$((removed + 1)); freed=$((freed + kb)); _disk_log "$tag would-remove agent=$u kb=$kb path=$(printf %q "$e")"
    elif _disk_as "$u" rm -rf --one-file-system -- "$e" 2>/dev/null && [[ ! -e "$e" ]]; then
      removed=$((removed + 1)); freed=$((freed + kb)); _disk_log "$tag removed agent=$u kb=$kb path=$(printf %q "$e")"
    else
      failed=$((failed + 1)); _disk_log "$tag FAILED agent=$u kb=$kb path=$(printf %q "$e")"
    fi
  done
  _DISK_FREED_KB=$(( _DISK_FREED_KB + freed ))
  _disk_log "$tag freed_kb=$freed removed=$removed kept_live=$live kept_young=$young kept_named=$named kept_unsaved_git=$unsaved kept_unknown=$unknown kept_other=$other kept_enough_space=$roomy failed=$failed$why$(_disk_dry_tag "$dry")"
}

_DISK_FREED_KB=0
cmd_disk_sweep() {
  local dry=0 a pct_before pct_after
  for a in "$@"; do
    case "$a" in
      --dry-run) dry=1 ;;
      -h|--help) echo "usage: 5dive disk sweep [--dry-run]   # clear rebuildable caches, and old session temp folders when the disk is nearly full (see: 5dive disk --help)"; return 0 ;;
      *) die "disk sweep: unknown flag '$a'" ;;
    esac
  done
  _DISK_FREED_KB=0
  pct_before=$(_disk_free_pct "$DISK_ALARM_PATH" || echo '?')
  _disk_sweep_chrome_tmp "$dry"
  _disk_sweep_node_caches "$dry"
  _disk_sweep_codex_releases "$dry"
  _disk_sweep_chrome_cache "$dry"
  _disk_sweep_pip "$dry"
  _disk_sweep_system "$dry"
  _disk_sweep_agent_tmp "$dry"   # last: it runs only if the caches above left the disk still low
  pct_after=$(_disk_free_pct "$DISK_ALARM_PATH" || echo '?')
  _disk_log "disk-sweep total freed_kb=$_DISK_FREED_KB free_pct_before=$pct_before free_pct_after=$pct_after$(_disk_dry_tag "$dry")"
}

# The owner's normal channel: the paired chat of the first telegram-enabled seat,
# the same resolution `digest tick` uses. Returns 0 only on a Bot API receipt.
# DIVE-9491: "telegram-enabled" = the token file EXISTS. Run by a seat (not the
# root cron), every other seat's file is unreadable once the group read is gone;
# a -r test skipped them all and logged "no paired chat answered". Now a blind
# seat is counted in _DISK_ALARM_BLIND and the alarm stays un-stamped, so the
# hourly ROOT tick (cron.d/5dive-disk) tells the owner — and the log says so.
_DISK_ALARM_BLIND=0
_disk_alarm_deliver() {
  local msg="$1" name names
  _DISK_ALARM_BLIND=0
  names=$(jq -r '.agents | keys[]' "$REGISTRY" 2>/dev/null)   # captured: the loop returns early
  while IFS= read -r name; do
    [[ -n "$name" && -e "${CONNECTORS_DIR}/telegram-${name}.env" ]] || continue
    if ! _task_agent_channel "$name"; then
      [[ "${TASK_CH_BLIND:-0}" == 1 ]] && _DISK_ALARM_BLIND=$((_DISK_ALARM_BLIND + 1))
      continue
    fi
    _task_send_owner "$msg"
    [[ "${TASK_SEND_DELIVERED:-0}" == 1 ]] && return 0
  done <<<"$names"
  return 1
}

_disk_state_get() { jq -r "$1 // empty" "$(_disk_state_file)" 2>/dev/null || true; }
_disk_state_set() { # <jq filter> [--arg k v]...
  local f; f="$(_disk_state_file)"; local cur='{}'
  [[ -s "$f" ]] && cur=$(cat "$f" 2>/dev/null)
  mkdir -p "$(dirname "$f")" 2>/dev/null || true
  # Never fatal: under the bundle's `set -e` a failed state write would kill the
  # tick before the alarm ran. A lost stamp costs one extra sweep, nothing more.
  { jq "${@:2}" "$1" <<<"$cur" >"$f.tmp" && mv -f "$f.tmp" "$f"; } 2>/dev/null || _disk_log "disk-state write failed: $f"
}

cmd_disk_alarm() {
  local pct told last msg host
  pct=$(_disk_free_pct "$DISK_ALARM_PATH") || { _disk_log "disk-alarm unreadable path=$DISK_ALARM_PATH"; return 0; }
  told=$(_disk_state_get '.alarm_told')
  if (( pct >= DISK_REARM_PCT )); then
    if [[ "$told" == true ]]; then _disk_state_set '.alarm_told=false'; _disk_log "disk-alarm re-armed free_pct=$pct"; fi
    return 0
  fi
  (( pct < DISK_ALARM_PCT )) || return 0
  host=$(hostname -s 2>/dev/null || echo 'your box')
  if [[ "$told" == true ]]; then
    # DIVE-11122: told already this episode. Quiet while it holds; tell again
    # only when it got worse: DISK_RETELL_DROP points under the last tell, or
    # the first time it reaches DISK_LAST_PCT. A state written before this fix
    # may lack alarm_free_pct: measure from the alarm line then.
    last=$(_disk_state_get '.alarm_free_pct')
    [[ "$last" =~ ^[0-9]+$ ]] || last=$DISK_ALARM_PCT
    if (( pct > last - DISK_RETELL_DROP )) && ! (( pct <= DISK_LAST_PCT && last > DISK_LAST_PCT )); then
      _disk_log "disk-alarm low free_pct=$pct already_told=1 told_at_pct=$last"; return 0
    fi
    msg="Your 5dive box ${host} is still filling up: ${pct}% free now, down from ${last}% when I last told you. When it reaches 0, agents and the browser stop working. Ask your agent what is using the space and what you would like to remove."
  else
    msg="Your 5dive box ${host} is almost out of disk space: ${pct}% free. I already cleared the caches that are safe to delete, and it is still low. When it reaches 0, agents and the browser stop working. Ask your agent what is using the space and what you would like to remove."
  fi
  if _disk_alarm_deliver "$msg"; then
    _disk_state_set '.alarm_told=true | .alarm_told_at=$t | .alarm_free_pct=($p|tonumber)' --arg t "$(date -u +%FT%TZ)" --arg p "$pct"
    _disk_log "disk-alarm told owner free_pct=$pct${last:+ previous_told_pct=$last}"
  else
    if (( ${_DISK_ALARM_BLIND:-0} > 0 )); then
      _disk_log "disk-alarm UNDELIVERED free_pct=$pct (${_DISK_ALARM_BLIND} seat bot(s) readable only by root; handed to the root tick, cron.d/5dive-disk)"
    else
      _disk_log "disk-alarm UNDELIVERED free_pct=$pct (no paired chat answered; retrying next tick)"
    fi
  fi
}

# -------- DIVE-8491: grow the root filesystem into a disk that got bigger --------
#
# The partner disk trigger (5dive-api, DIVE-8212) moves a nearly full box to the
# next server type with upgrade_disk: Hetzner hands it an 80 GB disk. On a box
# whose image boots cloud-init, growpart/resizefs then fill it. The 2026-10-17
# cx43->cx23 disk clones (frank-lake, zen-spruce and four more) carry
# /etc/cloud/cloud-init.disabled, so they kept a 40 GB root on an 80 GB disk:
# frank-lake read "used 11.6 of 40.0 GB" after its 01:25Z 11-15 move, a move that
# bills more and delivers no space. Nobody may log into a client box (lodar
# 10-30), so the box grows itself, here, on the hourly tick.
#
# It does what cloud-init's growpart + resizefs modules do, and nothing more:
#   - root only, and only on a box 5dive built (provisioning.env). A self-hosted
#     box may leave space unallocated on purpose; that is its owner's call.
#   - / must be ext4 on a plain partition of a whole disk (resize2fs grows it
#     online, no reboot). LVM, RAID, overlay, xfs, btrfs: skipped, logged.
#   - that partition must be the LAST one on its disk: Hetzner puts sda14/15 at
#     the front and sda1 (root) at the end. Anything after it -> skipped.
#   - nothing to grow (under 1 GiB of slack) -> nothing runs.
# Then `growpart <disk> <n>` and `resize2fs <part>`. A filesystem smaller than its
# partition (a growpart that ran, a resize2fs that did not) is grown alone.
#
# Test seams: FIVEDIVE_DISK_SYSFS (a fake /sys/class/block), FIVEDIVE_DISK_ROOT_DEV
# and FIVEDIVE_DISK_ROOT_FSTYPE (what findmnt would say). FIVEDIVE_DISK_GROW=0
# turns the step off (the sweep harness sets it: it must never reach a CI disk).
DISK_SYSFS="${FIVEDIVE_DISK_SYSFS:-/sys/class/block}"
DISK_GROW_MIN_SECTORS=$(( 1024 * 1024 * 2 ))   # 1 GiB in 512-byte sectors

_disk_grow_managed() { [[ -f "${SELF_UPDATE_PROVISIONING:-/etc/5dive/provisioning.env}" ]]; }

# Filesystem size in 512-byte sectors, from the superblock. Empty if unreadable.
_disk_fs_sectors() {
  local dev="$1" bc bs
  read -r bc bs < <(LC_ALL=C dumpe2fs -h "$dev" 2>/dev/null \
    | awk -F: '/^Block count:/{gsub(/ /,"",$2); c=$2} /^Block size:/{gsub(/ /,"",$2); s=$2} END{print c, s}')
  [[ "${bc:-}" =~ ^[0-9]+$ && "${bs:-}" =~ ^[0-9]+$ ]] || return 0
  printf '%s' $(( bc * bs / 512 ))
}

cmd_disk_grow() {
  local dry=0 a src fstype part disk n start size total p pstart end slack fs
  for a in "$@"; do
    case "$a" in
      --dry-run) dry=1 ;;
      -h|--help) echo "usage: 5dive disk grow [--dry-run]   # grow / into free space after a bigger disk (see: 5dive disk --help)"; return 0 ;;
      *) die "disk grow: unknown flag '$a'" ;;
    esac
  done
  if ! _disk_is_root; then _disk_log "disk-grow skipped=not-root"; return 0; fi
  if ! _disk_grow_managed; then _disk_log "disk-grow skipped=self-hosted"; return 0; fi
  src="${FIVEDIVE_DISK_ROOT_DEV:-$(findmnt -no SOURCE / 2>/dev/null)}"
  fstype="${FIVEDIVE_DISK_ROOT_FSTYPE:-$(findmnt -no FSTYPE / 2>/dev/null)}"
  if [[ "$fstype" != ext4 ]]; then _disk_log "disk-grow skipped=fstype:${fstype:-unknown}"; return 0; fi
  part="${src#/dev/}"
  if [[ "$src" != /dev/* || -z "$part" || "$part" == */* || ! -r "$DISK_SYSFS/$part/partition" ]]; then
    _disk_log "disk-grow skipped=not-a-partition:${src:-unknown}"; return 0
  fi
  # The parent disk is the sysfs dir the partition sits under.
  disk=$(basename "$(dirname "$(readlink -f "$DISK_SYSFS/$part")")")
  n=$(cat "$DISK_SYSFS/$part/partition" 2>/dev/null)
  start=$(cat "$DISK_SYSFS/$part/start" 2>/dev/null)
  size=$(cat "$DISK_SYSFS/$part/size" 2>/dev/null)
  total=$(cat "$DISK_SYSFS/$disk/size" 2>/dev/null)
  if [[ ! "$n" =~ ^[0-9]+$ || ! "$start" =~ ^[0-9]+$ || ! "$size" =~ ^[0-9]+$ || ! "$total" =~ ^[0-9]+$ || ! -d "$DISK_SYSFS/$disk" ]]; then
    _disk_log "disk-grow skipped=unreadable part=$part disk=$disk"; return 0
  fi
  for p in "$DISK_SYSFS/$disk"/*/partition; do
    [[ -e "$p" ]] || continue
    pstart=$(cat "$(dirname "$p")/start" 2>/dev/null)
    if [[ "$pstart" =~ ^[0-9]+$ ]] && (( pstart > start )); then
      _disk_log "disk-grow skipped=root-not-last part=$part after=$(basename "$(dirname "$p")")"; return 0
    fi
  done
  end=$(( start + size )); slack=$(( total - end ))
  if (( slack >= DISK_GROW_MIN_SECTORS )); then
    if ! command -v growpart >/dev/null 2>&1; then _disk_log "disk-grow skipped=no-growpart part=$part slack_mb=$(( slack / 2048 ))"; return 0; fi
    if [[ "$dry" == 1 ]]; then _disk_log "disk-grow would-grow part=$part disk=$disk slack_mb=$(( slack / 2048 )) dry_run=1"; return 0; fi
    if ! LC_ALL=C timeout 120 growpart "/dev/$disk" "$n" >/dev/null 2>&1; then
      _disk_log "disk-grow FAILED step=growpart part=$part disk=$disk slack_mb=$(( slack / 2048 ))"; return 0
    fi
    size=$(cat "$DISK_SYSFS/$part/size" 2>/dev/null)
    _disk_log "disk-grow grew-partition part=$part disk=$disk from_mb=$(( (end - start) / 2048 )) to_mb=$(( ${size:-0} / 2048 ))"
  fi
  fs=$(_disk_fs_sectors "/dev/$part")
  if [[ ! "$fs" =~ ^[0-9]+$ ]]; then _disk_log "disk-grow skipped=fs-size-unreadable part=$part"; return 0; fi
  (( size - fs >= DISK_GROW_MIN_SECTORS )) || return 0
  if [[ "$dry" == 1 ]]; then _disk_log "disk-grow would-resize part=$part fs_mb=$(( fs / 2048 )) part_mb=$(( size / 2048 )) dry_run=1"; return 0; fi
  if LC_ALL=C timeout 600 resize2fs "/dev/$part" >/dev/null 2>&1; then
    _disk_log "disk-grow resized part=$part fs_mb_before=$(( fs / 2048 )) part_mb=$(( size / 2048 ))"
  else
    _disk_log "disk-grow FAILED step=resize2fs part=$part fs_mb=$(( fs / 2048 )) part_mb=$(( size / 2048 ))"
  fi
  return 0
}

# Hourly from /etc/cron.d/5dive-disk. Always returns 0: a cron that fails loudly
# every hour mails root and fixes nothing.
cmd_disk_tick() {
  local now last pct
  # DIVE-8491: first, so a box just moved to a bigger disk is read at its new size.
  if [[ "${FIVEDIVE_DISK_GROW:-1}" != 0 ]]; then cmd_disk_grow || true; fi
  now=$(date +%s); last=$(_disk_state_get '.last_sweep_at'); [[ "$last" =~ ^[0-9]+$ ]] || last=0
  pct=$(_disk_free_pct "$DISK_ALARM_PATH" || echo 100)
  if (( now - last >= DISK_SWEEP_EVERY )) || { (( pct < DISK_PRESSURE_PCT )) && (( now - last >= DISK_PRESSURE_SWEEP_EVERY )); }; then
    cmd_disk_sweep || true
    _disk_state_set '.last_sweep_at=($t|tonumber)' --arg t "$now"
  fi
  cmd_disk_alarm || true
  return 0
}

cmd_disk() {
  local sub="${1:-}"; shift || true
  case "$sub" in
    sweep) cmd_disk_sweep "$@" ;;
    alarm) cmd_disk_alarm "$@" ;;
    tick)  cmd_disk_tick "$@" ;;
    grow)  cmd_disk_grow "$@" ;;
    ""|-h|--help|help)
      cat <<'EOF'
usage: 5dive disk sweep [--dry-run]   delete caches a tool rebuilds on its own:
                                      old, unheld Chrome temp files in /tmp and leaked
                                      Chrome cache dirs in ~/.cache; old Codex releases
                                      (never the current or newest one); npm, nvm and
                                      pip download caches (via npm/nvm/pip); apt-get
                                      clean; disabled snap revisions. Logs what it freed.
                                      Under 10% free it also clears temp folders of
                                      finished agent sessions untouched for 7 days, and
                                      keeps any that hold unsaved code.
       5dive disk alarm               tell the box owner when the disk is under 5% free, again if it keeps dropping
       5dive disk grow [--dry-run]    on a box 5dive built: grow / (ext4, last partition)
                                      into the rest of its disk after a move to a bigger
                                      server; does nothing when there is nothing to grow
       5dive disk tick                the hourly cron driver: grow, daily sweep (hourly
                                      under pressure), then the alarm
Never touched: homes, projects, agent memory and transcripts, model caches,
reaped-agent backups, node versions. Log: /var/log/5dive/disk-sweep.log
EOF
      ;;
    *) die "disk: unknown subcommand '$sub' (try: 5dive disk --help)" ;;
  esac
}
