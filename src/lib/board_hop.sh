
# -------- DIVE-9001: only the 5dive CLI opens the task board --------
#
# Before this, /var/lib/5dive/tasks was 2770 root:claude and tasks.db 0660, so
# every agent user (all in group `claude`) could run
# `sqlite3 tasks.db "update tasks set assignee=..."` and reassign a row, close
# its own row or clear a verifier. That made the maker/verifier split a habit,
# not a rule. The DIVE-2249 store fence (tasks_db.sh) only stops a SOURCED
# library caller; it could never stop a process that opens the file itself.
#
# THE SHAPE. The board dir belongs to a group no agent is in, `5dive-board`
# (root:5dive-board 2770), so an agent user cannot even get into the directory.
# When a board verb runs as a non-root seat, the CLI re-runs itself once through
# `sudo -g 5dive-board` (one rule in /etc/sudoers.d/5dive-board, for group
# `claude`, for the CLI only, through the symlink FIVEDIVE_BOARD_HOP_PATH).
#
# WHY A GROUP AND NOT A SEPARATE USER (the row left this to dev). `sudo -g`
# keeps the caller's UID, HOME, supplementary groups, tmux socket and Telegram
# files. Only the primary group changes. So:
#   * the actor is still the kernel's uid. task_actor already derives it from
#     $EUID (DIVE-2518), so it needs no SUDO_USER plumbing and cannot be spoofed;
#   * every side effect a task verb has today (agent send, notify via the seat's
#     own bot, heartbeat wake) runs as the same seat it always did.
# Switching to a board USER would have changed all of that in ~40 files.
#
# WHAT THE HOP CLEANS. sudo's env_reset drops the caller's environment and sets
# PATH to secure_path, so BASH_ENV, LD_PRELOAD, a PATH-shadowed jq or sqlite3 and
# every *_BIN override never reach the board-group process. The sudoers file
# keeps a short, named list of env vars the board verbs read (see
# board_sudoers_render). Inside the hop, sqlite3 always runs with `-init
# /dev/null`: it reads ~/.sqliterc from the passwd home (not $HOME), so without
# that one agent-written file would run arbitrary SQL on the next `task ls`.
#
# WHAT IT COVERS. A seat cannot open the board with its own sqlite3, python or
# node, a CLI verb that is not a board verb cannot run in the board group at all,
# and a command the seat supplies leaves the group first (DIVE-11187, below).
# Seats with full root sudo (admin tier) are root, so this does not constrain
# them.
#
# ONLY THE PRODUCTION STORE HOPS. A harness or a dev build pointing
# STATE_DIR/TASKS_DIR/TASKS_DB anywhere else never hops: sudo would drop those
# overrides and the run would land on the live board.

FIVEDIVE_BOARD_GROUP="5dive-board"
FIVEDIVE_BOARD_BIN="/usr/local/bin/5dive"
# The path the hop runs, a root-owned symlink to FIVEDIVE_BOARD_BIN. A DIFFERENT
# BASENAME ON PURPOSE: sudo matches a command by basename and then by inode, so a
# sudoers entry naming /usr/local/bin/5dive itself would also catch every
# `sudo 5dive ...` an admin seat runs as root, and the env_keep, !log_allowed
# and !pam_session below would silently apply to those root runs too. Naming
# the symlink keeps those settings on the hop alone.
FIVEDIVE_BOARD_HOP_PATH="/usr/local/lib/5dive/5dive-board"
FIVEDIVE_BOARD_SUDOERS="/etc/sudoers.d/5dive-board"
# DIVE-11187: the way back out of the hop, a root-owned symlink to bash. Its own
# basename for the reason above: the Defaults on it must not reach `sudo bash`.
FIVEDIVE_OWN_RIGHTS_PATH="/usr/local/lib/5dive/5dive-own-rights"
# Seams for tests/board_cli_only_writer_unit.sh. Moving them can only make this
# process decide NOT to hop, or hop to the one binary sudoers allows: the
# privilege boundary is the sudoers rule, not these names.
_BOARD_PROD_DIR="${_BOARD_PROD_DIR:-/var/lib/5dive/tasks}"

# The verbs that read or write the board as a non-root seat. A positive list:
# a verb missing here fails loudly ("cannot open the task board", tasks_db_init),
# while a verb wrongly ADDED here would run with the board group and a cleaned
# PATH. `gh` is deliberately absent: it hands its arguments to gh, whose aliases
# can run shell.
FIVEDIVE_BOARD_VERBS="task trigger triggers gate-proof org human humans people owner-ask board project projects loop goal objective objectives heartbeat liveness supervisor usage cost activity digest run runs reflex trace whoami company team account fleet helper proof push deploy"
# `agent` is mostly root-side or tmux-side; only these subverbs touch the board
# from a seat.
FIVEDIVE_BOARD_AGENT_SUBVERBS="proactive"

# The env vars a board verb reads from its caller (measured: grep of src/task,
# lib/tasks_db.sh, lib/runs.sh, cmd_loop.sh, cmd_wall.sh). Never PATH, never a
# *_BIN, never BASH_ENV or LD_*.
FIVEDIVE_BOARD_ENV_KEEP="AGENT_NAME CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN TELEGRAM_BOT_TOKEN FIVEDIVE_RUNTIME FIVEDIVE_WAKE_REASON FIVEDIVE_KEEP_ALIVE FIVE_TASK_ID TMUX TMUX_PANE COLUMNS NO_COLOR"

# What a command run with the seat's own rights keeps on top of that list. It is
# the seat's own process again, so these widen nothing; a gh call needs them.
FIVEDIVE_OWN_RIGHTS_ENV_KEEP="$FIVEDIVE_BOARD_ENV_KEEP ANTHROPIC_BASE_URL GH_TOKEN GH_CONFIG_DIR GH_PROMPT_DISABLED GIT_TERMINAL_PROMPT"

FIVE_BOARD_HOPPED=0

# The verb a command line names: the first word that is not the global --json.
_board_verb_of() {
  local a
  for a in "$@"; do
    [[ "$a" == "--json" ]] && continue
    printf '%s' "$a"; return 0
  done
  return 0
}

# Is `5dive <args>` a board command? Pure; no forks.
_board_is_board_cmd() {
  local verb sub="" a seen=0
  verb="$(_board_verb_of "$@")"
  [[ -n "$verb" ]] || return 1
  if [[ "$verb" == "agent" ]]; then
    for a in "$@"; do
      [[ "$a" == "--json" ]] && continue
      if (( seen )); then sub="$a"; break; fi
      [[ "$a" == "agent" ]] && seen=1
    done
    [[ -n "$sub" && " $FIVEDIVE_BOARD_AGENT_SUBVERBS " == *" $sub "* ]]
    return
  fi
  [[ " $FIVEDIVE_BOARD_VERBS " == *" $verb "* ]]
}

# Does this process point at the production board? Any override of the store
# path to somewhere else means no.
_board_store_is_prod() {
  local td db
  td="${TASKS_DIR:-${STATE_DIR:-/var/lib/5dive}/tasks}"
  db="${TASKS_DB:-$td/tasks.db}"
  [[ "$td" == "$_BOARD_PROD_DIR" && "$db" == "$_BOARD_PROD_DIR/tasks.db" ]]
}

# 0 = this invocation must re-run itself in the board group. Pure bash, no
# forks: it runs on every `5dive` call a seat makes.
#   <self> = $0 of the running bundle; the rest = its argv.
_board_hop_needed() {
  local self="$1"; shift
  (( ${_BOARD_EUID:-$EUID} != 0 )) || return 1
  (( FIVE_BOARD_HOPPED == 0 )) || return 1
  # Not a locked box (no board dir yet, or still the old root:claude 2770 one
  # this seat can enter): nothing to do.
  [[ -d "$_BOARD_PROD_DIR" && ! -x "$_BOARD_PROD_DIR" ]] || return 1
  _board_store_is_prod || return 1
  # sudoers allows exactly one binary. A dev build elsewhere does not hop; it
  # gets the plain "cannot open the board" error instead.
  [[ "$self" -ef "$FIVEDIVE_BOARD_BIN" ]] || return 1
  [[ "$FIVEDIVE_BOARD_HOP_PATH" -ef "$FIVEDIVE_BOARD_BIN" ]] || return 1
  _board_is_board_cmd "$@"
}

# -------- DIVE-10088: read the reaper's opt-outs BEFORE the group changes --------
#
# `task done|cancel|deliver` reap stale agent shells (src/lib/reap.sh), and on a
# locked box they do it INSIDE this hop. Two of the reaper's inputs do not
# survive it:
#   * FIVEDIVE_KEEP_ALIVE in a job's environment. The kernel refuses the open of
#     /proc/<pid>/environ when the reader's gid differs from the job's, and the
#     hop's whole point is a different primary group. So every opted-out job read
#     as opted in and was killed (box report 2419: a 2.5 h job, twice).
#   * FIVEDIVE_REAP=0 and FIVEDIVE_REAP_MIN_AGE in the caller. sudo's
#     env_reset drops both.
# So the seat reads them here, in its own creds, and passes them in argv right
# after --board-hopped (the sudoers rule already allows any arguments there, so
# no sudoers change and nothing to re-render on boxes):
#   --reap-keep=off            the caller set FIVEDIVE_REAP=0
#   --reap-keep=<pid>,<pid>    own processes whose environ carries the token
#                              (`?<pid>`: an own process the seat could not read;
#                              empty: the seat read them all, none opted out)
#   --reap-min-age=<sec>       the caller's FIVEDIVE_REAP_MIN_AGE, when set
# A seat that forges this can only spare more of its own shells, which it can
# already do with the token itself. The root heartbeat pass does not hop.
#
# Cost: one pass over /proc in pure bash, no fork, and only for the three
# reaping verbs. Measured on poke-two: 13 ms with 18 own processes of 349.

# 0 = this command is a task verb that reaps at its boundary. Pure, no forks.
_board_hop_reaps() {
  local a seen=0
  for a in "$@"; do
    [[ "$a" == "--json" ]] && continue
    if (( seen )); then
      case "$a" in done|close|cancel|deliver) return 0 ;; esac
      return 1
    fi
    [[ "$a" == "task" ]] || return 1
    seen=1
  done
  return 1
}

# Fills _BOARD_REAP_ARGS with the arguments above for this seat. A global, not
# stdout, so the hop costs no subshell. _BOARD_PROC is a seam for the harness.
_BOARD_REAP_ARGS=()
_board_reap_hop_args() {
  local f p kv out="" _e=()
  _BOARD_REAP_ARGS=()
  if [[ "${FIVEDIVE_REAP_MIN_AGE:-}" =~ ^[0-9]+$ ]]; then
    _BOARD_REAP_ARGS+=("--reap-min-age=${FIVEDIVE_REAP_MIN_AGE}")
  fi
  if [[ "${FIVEDIVE_REAP:-1}" == "0" ]]; then _BOARD_REAP_ARGS+=("--reap-keep=off"); return 0; fi
  for f in "${_BOARD_PROC:-/proc}"/[0-9]*/environ; do
    [[ -O "$f" ]] || continue
    p="${f%/environ}"; p="${p##*/}"
    _e=()
    if ! mapfile -d '' -t _e 2>/dev/null <"$f"; then
      out+="${out:+,}?${p}"; continue
    fi
    for kv in "${_e[@]}"; do
      [[ "$kv" == FIVEDIVE_KEEP_ALIVE=* || "$kv" == 5DIVE_KEEP_ALIVE=* ]] || continue
      out+="${out:+,}${p}"; break
    done
  done
  _BOARD_REAP_ARGS+=("--reap-keep=${out}")
}

# The hopped side, one argument at a time: accept a value only in its own
# shape, else drop it (the reaper then reads environ itself and names what it
# cannot read). Sets plain, unexported shell variables, so nothing a board verb
# starts inherits them; reap.sh is sourced after this file, so it sees them.
_board_reap_arg() {
  local v="${1#*=}"
  case "$1" in
    --reap-keep=*)
      # shellcheck disable=SC2034  # read by _reap_keep_alive_env (src/lib/reap.sh)
      [[ "$v" == "off" || "$v" =~ ^(\??[0-9]+)?(,\??[0-9]+)*$ ]] && FIVE_REAP_KEEP_PIDS="$v" ;;
    --reap-min-age=*)
      [[ "$v" =~ ^[0-9]+$ ]] && FIVEDIVE_REAP_MIN_AGE="$v" ;;
  esac
  return 0
}

# DIVE-11972: the signed reason for skipping the pre-push rail crosses the same
# way, for `push` alone. sudo's env_reset dropped FIVE_PUSH_OVERRIDE here, before
# cmd_push could read it, so an override through `5dive push` did nothing. argv
# and not env_keep, which would hand it to every board verb and need a new
# sudoers file on each box. The text is no secret: the push prints and logs it.
_BOARD_PUSH_ARGS=()
_board_push_hop_args() {
  _BOARD_PUSH_ARGS=()
  [[ "$(_board_verb_of "$@")" == push && -n "${FIVE_PUSH_OVERRIDE:-}" ]] || return 0
  _BOARD_PUSH_ARGS=("--push-override=${FIVE_PUSH_OVERRIDE}")
}

# The hopped side: take the hop's own flags off the front of argv. Sets
# _BOARD_HOP_SHIFT, the number of arguments used. FIVE_PUSH_OVERRIDE is a plain
# variable, unexported; cmd_push reads it in this process.
_BOARD_HOP_SHIFT=0
_board_hop_flags() {
  _BOARD_HOP_SHIFT=0
  while (( $# )); do
    case "$1" in
      --reap-*) _board_reap_arg "$1" ;;
      --push-override=*)
        # shellcheck disable=SC2034  # read by cmd_push (devteam@5dive-plugins)
        FIVE_PUSH_OVERRIDE="${1#*=}" ;;
      *) return 0 ;;
    esac
    _BOARD_HOP_SHIFT=$(( _BOARD_HOP_SHIFT + 1 )); shift
  done
}

# The seat's own config for the tools a board-group process starts.
#   sqlite3 reads ~/.sqliterc from the PASSWD home, not $HOME, so one file the
#   seat writes would run arbitrary SQL on its next `task ls`. `-init /dev/null`
#   replaces it. This must hold in nested `5dive` calls a board verb makes too
#   (they inherit the group without hopping), so it is defined for every non-root
#   process on a box that has a board, not only in the hopped one. Outside the
#   board group it changes nothing.
#   python3 would import usercustomize and .pth files from the seat's site dir.
#   git and gh read the seat's own config and the repo's, so in the board group
#   they run with the seat's own rights (DIVE-11187).
_board_neutralise_seat_config() {
  sqlite3() { command sqlite3 -init /dev/null "$@"; }
  export PYTHONNOUSERSITE=1
  if _board_in_group; then
    git() { _own_rights_run git "$@"; }
    # Only where gh exists: callers ask `command -v gh`, which finds a function.
    if type -P gh >/dev/null 2>&1; then gh() { _own_rights_run gh "$@"; }; fi
  fi
}

# Root started through sudo (DIVE-11682). git lets root trust a folder owned by the
# account that called sudo, which it reads from SUDO_UID, and then acts on that
# folder's config. Without the variable git checks the owner as for any other root
# process. Taken from git and gh only: the caller checks read SUDO_UID, and a nested
# 5dive that lost it would take the caller for root itself.
# A function does not reach `timeout N git`: write `timeout N env -u SUDO_UID git`
# (tests/own_rights_unit.sh O8 fails on one that does not).
_root_neutralise_caller_repo() {
  [[ $EUID -eq 0 && "${SUDO_UID:-0}" != 0 ]] || return 0
  git() { env -u SUDO_UID git "$@"; }
  if type -P gh >/dev/null 2>&1; then gh() { env -u SUDO_UID gh "$@"; }; fi
}

# -------- DIVE-11187: a command the caller supplied runs with the caller's rights --------
#
# The board group is for the CLI's own code. A stored check, a --probe, a metric
# or a model command belongs to the seat, so it runs in the seat's own groups.
# A process cannot leave a group by itself, and newgrp/sg only change the
# primary one, so this goes through sudo, which rebuilds the whole group list
# from the user database: same uid, group `claude`, no board group.
#
# EVERY caller-supplied command goes through _own_rights_run (or _or_direct, below);
# tests/own_rights_unit.sh fails on a new `bash -c "$var"` that does not.

# 0 = this process holds the board group only because of the hop. Pure bash:
# GROUPS is the kernel's list. Root and a real member of the group (the box's
# admin user) have nothing to drop. _BOARD_GROUP_FILE is a harness seam.
_board_in_group() {
  local line gid="" members=""
  (( ${_BOARD_EUID:-$EUID} != 0 )) || return 1
  while IFS= read -r line; do
    [[ "$line" == "${FIVEDIVE_BOARD_GROUP}:"* ]] || continue
    line="${line#*:*:}"; gid="${line%%:*}"; members="${line#*:}"; break
  done <"${_BOARD_GROUP_FILE:-/etc/group}" 2>/dev/null
  [[ -n "$gid" && " ${GROUPS[*]} " == *" $gid "* ]] || return 1
  [[ ",$members," != *",$(id -un 2>/dev/null),"* ]]
}

# -------- DIVE-12083: ...and so does one typed after `sudo 5dive` --------
#
# At root the caller is the account that called sudo, and its command runs as
# that account. Three entry points, by where the text came from:
#   _own_rights_run        text typed on the command line. Root with nobody behind
#                          it (a timer, a root login) does not run it (126); call
#                          _own_rights_need first, so that is said before any work.
#   _own_rights_or_direct  text from this process's own environment, or a program
#                          5dive picked. Root with nobody behind it runs it.
#   _own_rights_write      stdin to a path the caller named, the same way.

# A function and not a variable, so nothing in the environment can answer it.
_own_rights_at_root() { [[ $EUID -eq 0 ]]; }

# The account that called a root 5dive, or rc 1 when there is none: started by
# root itself. SUDO_UID is written by sudo, over anything the caller had there;
# the name must agree with it. Below root it is a plain variable: nobody.
_sudo_caller() {
  _gate_is_root || return 1
  local uid="${SUDO_UID:-}" name
  [[ "$uid" =~ ^[1-9][0-9]*$ ]] || return 1
  name=$(getent passwd "$uid" 2>/dev/null | cut -d: -f1) || return 1
  [[ -n "$name" && "$name" != root && "$name" == "${SUDO_USER:-}" ]] || return 1
  printf '%s' "$name"
}

# _own_rights_as <account> <argv...>: as root, run argv as <account> in the
# current directory. The environment is rebuilt and no open file above stderr is
# handed on, because both were root's. A caller that has one more variable to give
# names it in _OWN_RIGHTS_PASS; it goes in the environment, never in an argv.
_OWN_RIGHTS_PASS=""
_own_rights_as() {
  local who="$1" home; shift
  home=$(getent passwd "$who" 2>/dev/null | cut -d: -f6)
  [[ -n "$who" && "$who" != root ]] || return 126
  (
    keep=" TERM LANG LC_ALL TZ ${_OWN_RIGHTS_PASS:-} "
    while IFS= read -r v; do [[ "$keep" == *" $v "* ]] || export -n "${v?}"; done < <(compgen -e)
    while read -r _ _ v; do export -nf "${v?}"; done < <(declare -Fx)
    export HOME="${home:-/}" USER="$who" LOGNAME="$who" LANG="${LANG:-C.UTF-8}" \
      PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
    for fd in /proc/self/fd/*; do
      fd="${fd##*/}"
      # 255 is bash's own script file, closed by exec itself.
      [[ "$fd" =~ ^[0-9]+$ ]] && (( fd > 2 && fd != 255 )) && eval "exec ${fd}>&-" 2>/dev/null
    done
    runuser -u "$who" -- "$@"
  )
}

# _own_rights_need <what>: refuse now when _own_rights_run would.
_own_rights_need() {
  _own_rights_at_root || return 0
  _sudo_caller >/dev/null && return 0
  fail "$E_PERMISSION" "$1 runs with the access of the account that types it, and this was started by root itself. Nothing was run. Run it from an agent's or your own account."
}

_own_rights_or_direct() {
  if _own_rights_at_root && ! _sudo_caller >/dev/null; then command "$@"; return; fi
  _own_rights_run "$@"
}

# _own_rights_write <path> [<umask>] [<mode>]: stdin to <path>. _OWN_STAGE_OUT is
# the one path 5dive itself chose, inside its own stage (an export made as a part
# of a bigger one); it is set in this process only.
_OWN_STAGE_OUT=""
_own_rights_write() {
  if [[ -n "$_OWN_STAGE_OUT" && "$1" == "$_OWN_STAGE_OUT" ]]; then cat >"$1"; return; fi
  # shellcheck disable=SC2016  # expanded by the shell that writes
  _own_rights_or_direct bash -c 'umask "$2"; cat >"$1" || exit 1; [[ -z "$3" ]] || chmod "$3" -- "$1" 2>/dev/null || :' \
    _ "$1" "${2:-022}" "${3:-}"
}

# -------- DIVE-12087: ...and a file it names is read the same way --------
#
#   _own_rights_cat <path>         its content on stdout.
#   _own_rights_take <var> <path>  for a reader that needs a path: <var> becomes one
#                                  this process can open. Through sudo that is a
#                                  private copy, read once by the caller; otherwise
#                                  it is <path> itself.
# rc 2: the caller sees no such file. rc 1: it cannot be read, or is not a file.
#
# _OWN_STAGE_IN: ':'-separated paths 5dive made itself (an unpacked team, a fetched
# template), read as they are. Exported, because a team import starts 5dive again for
# each seat. sudo drops it from the caller's environment, and _own_rights_as does not
# pass it on.
_OWN_STAGE_IN="${_OWN_STAGE_IN:-}"
_own_stage_trust() {
  local d; d=$(realpath -m -- "$1") || return 1
  _OWN_STAGE_IN+="${_OWN_STAGE_IN:+:}$d"; export _OWN_STAGE_IN
}

# 0 = <path> must be read as the caller. The path is resolved first, so neither
# `..` nor a link leads out of a stage.
_own_named() {
  _own_rights_at_root && _sudo_caller >/dev/null || return 1
  [[ -n "$_OWN_STAGE_IN" ]] || return 0
  local real d; local -a own
  real=$(realpath -m -- "$1") || return 0
  IFS=: read -r -a own <<<"$_OWN_STAGE_IN"
  for d in "${own[@]}"; do
    [[ -n "$d" && ( "$real" == "$d" || "$real" == "$d"/* ) ]] && return 1
  done
  return 0
}

_own_rights_cat() {
  if ! _own_named "$1"; then cat -- "$1"; return; fi
  # shellcheck disable=SC2016  # expanded by the shell that reads
  _own_rights_run bash -c '[[ -e "$1" ]] || exit 2
    [[ -f "$1" || -p "$1" || -c "$1" ]] || exit 1
    exec cat <"$1"' _ "$1" 2>/dev/null
}

# The copies live in one private folder per process. Its name holds $$, which a
# subshell shares, so the exit handler (lib/output.sh) finds one a subshell made.
_OWN_STAGE_DIR=""
_own_stage_dir() {
  [[ -n "$_OWN_STAGE_DIR" && -d "$_OWN_STAGE_DIR" ]] && return 0
  _OWN_STAGE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/5dive-own.$$.XXXXXX") || return 1
  _own_stage_trust "$_OWN_STAGE_DIR"
}
_own_stage_drop() {
  _own_rights_at_root || return 0
  local d
  for d in "${TMPDIR:-/tmp}/5dive-own.$$."*; do
    [[ -d "$d" && ! -L "$d" && -O "$d" ]] && rm -rf -- "$d"
  done
  return 0
}

_own_rights_take() {
  local __d __rc=0
  if ! _own_named "$2"; then printf -v "$1" '%s' "$2"; return 0; fi
  _own_stage_dir && __d=$(mktemp -d "$_OWN_STAGE_DIR/XXXXXX") || return 1
  __d+="/$(basename -- "$2")"
  _own_rights_cat "$2" >"$__d" || __rc=$?
  (( __rc == 0 )) || { rm -f -- "$__d"; return "$__rc"; }
  printf -v "$1" '%s' "$__d"
}

# _own_rights_run <argv...>: run it with the caller's own groups; stdin, stdout,
# cwd and exit status are the command's. Outside the board group it just runs.
# A box that cannot drop the group does NOT run the command (126, said on
# stderr): put `timeout` in the argv, not around this, since a seat cannot
# signal sudo.
_own_rights_run() {
  if _own_rights_at_root; then
    local who
    if ! who=$(_sudo_caller); then
      printf 'not run: started by root itself, with no account to run it as (DIVE-12083)\n' >&2
      return 126
    fi
    _own_rights_as "$who" "$@"; return
  fi
  _board_in_group || { command "$@"; return; }
  if ! sudo -n -g claude -- "$FIVEDIVE_OWN_RIGHTS_PATH" -c : own-rights >/dev/null 2>&1 </dev/null; then
    printf 'not run: this box cannot start a command with your own rights yet (DIVE-11187). Once, as root: sudo 5dive task init\n' >&2
    return 126
  fi
  sudo -n -g claude -- "$FIVEDIVE_OWN_RIGHTS_PATH" -c 'exec "$@"' own-rights "$@"
}

# Inside the hop: refuse anything that is not a board verb, so `sudo -g
# 5dive-board 5dive gh ...` (or any other verb) cannot be used to get a
# board-group process that runs the seat's own code.
_board_hopped_enter() {
  FIVE_BOARD_HOPPED=1
  _board_neutralise_seat_config
  if ! _board_is_board_cmd "$@"; then
    printf 'error: 5dive %s does not run in the task-board group (DIVE-9001). Run it without sudo -g.\n' \
      "$(_board_verb_of "$@")" >&2
    exit 10   # E_PERMISSION (lib/error_codes.sh loads after this file)
  fi
}

# The sudoers drop-in. Pure (no I/O) so a harness can grade it without root;
# board_lockdown visudo-validates it before installing.
#
# The rule names the hop link WITH `--board-hopped *`, so sudo itself refuses
# `sudo -g 5dive-board <hop> gh ...`: the only thing a seat can start in the
# board group is a run that goes through _board_hopped_enter, which refuses
# every non-board verb. (Without the argument binding, a run with no
# --board-hopped never reached that check: inside the group the dir is +x, so
# _board_hop_needed said no and any verb ran with the board open.)
#
# Two variants, because a box may run either sudo:
#   full      sudo (Ubuntu <= 25.04): also skips the PAM session and the
#             per-call syslog line, which keeps a ~1000x/day hop cheap.
#   portable  sudo-rs (Ubuntu >= 25.10, and the CI runner's 26.04): it refuses
#             unknown settings outright ("unknown setting: 'pam_session'"), so
#             the file carries only what both parse.
# board_lockdown installs the first one the box's visudo accepts.
# Args: [full|portable] (default full).
board_sudoers_render() {
  cat <<SUDOERS
# Managed by 5dive (DIVE-9001). Lets an agent seat run the 5dive CLI with the
# task-board group, so the CLI is the only thing that opens the board.
# Same uid, primary group 5dive-board, environment reset except the named vars.
# Do not edit by hand; regenerated by install and self-update.
Cmnd_Alias FIVEDIVE_BOARD_CLI = ${FIVEDIVE_BOARD_HOP_PATH} --board-hopped *
Defaults!FIVEDIVE_BOARD_CLI env_keep += "${FIVEDIVE_BOARD_ENV_KEEP}"
# The way back: a command the seat supplied runs as the seat, in its own groups.
# It gives a seat nothing it does not already have.
Cmnd_Alias FIVEDIVE_OWN_RIGHTS = ${FIVEDIVE_OWN_RIGHTS_PATH} -c *
Defaults!FIVEDIVE_OWN_RIGHTS env_keep += "${FIVEDIVE_OWN_RIGHTS_ENV_KEEP}"
SUDOERS
  [[ "${1:-full}" == portable ]] || printf '%s\n' 'Defaults!FIVEDIVE_BOARD_CLI !pam_session, !log_allowed' \
    'Defaults!FIVEDIVE_OWN_RIGHTS !pam_session, !log_allowed'
  printf '%%claude ALL=(:%s) NOPASSWD: FIVEDIVE_BOARD_CLI\n' "$FIVEDIVE_BOARD_GROUP"
  printf '%%claude ALL=(:claude) NOPASSWD: FIVEDIVE_OWN_RIGHTS\n'
}

# -------- root side: putting the board behind the group --------

# Escape hatch for a box that must go back to the old shape (an older CLI is
# being reinstalled, or the hop misbehaves): with this file present every root
# pass puts the dir back to root:claude 2770 instead of locking it.
FIVEDIVE_BOARD_UNLOCK_MARKER="${FIVEDIVE_BOARD_UNLOCK_MARKER:-/etc/5dive/board-unlocked}"

_board_group_exists() {
  local g; g="$(</etc/group)" 2>/dev/null || return 1
  [[ $'\n'"$g" == *$'\n'"${FIVEDIVE_BOARD_GROUP}:"* ]]
}

_board_sudoers_current() {
  [[ -r "$FIVEDIVE_BOARD_SUDOERS" ]] || return 1
  local cur; cur="$(<"$FIVEDIVE_BOARD_SUDOERS")"
  [[ "$cur" == "$(board_sudoers_render full)" || "$cur" == "$(board_sudoers_render portable)" ]]
}

# Install the group, the sudoers rule and the dir perms. Idempotent, root only,
# never fails the caller: a box where any step does not land keeps the old
# root:claude 2770 shape, because a locked board without the hop rule would cut
# every seat off it. ORDER IS THE SAFETY: the rule is installed and validated
# BEFORE the dir changes group.
# Args: <dir> (default: the production board dir). Any other dir is a harness
# or scratch store and always gets the old shape.
board_lockdown() {
  local dir="${1:-$_BOARD_PROD_DIR}" grp="claude" tmp
  (( ${_BOARD_EUID:-$EUID} == 0 )) || return 0
  [[ -d "$dir" ]] || return 0
  if [[ "$dir" == "$_BOARD_PROD_DIR" && ! -e "$FIVEDIVE_BOARD_UNLOCK_MARKER" ]]; then
    grp="$FIVEDIVE_BOARD_GROUP"
    if ! _board_group_exists && ! groupadd --system "$FIVEDIVE_BOARD_GROUP" >/dev/null 2>&1; then
      warn "DIVE-9001: could not create group $FIVEDIVE_BOARD_GROUP; the task board stays open to group claude"
      grp="claude"
    fi
    if [[ "$grp" != claude ]] && ! [[ -L "$FIVEDIVE_BOARD_HOP_PATH" && "$FIVEDIVE_BOARD_HOP_PATH" -ef "$FIVEDIVE_BOARD_BIN" ]]; then
      mkdir -p "${FIVEDIVE_BOARD_HOP_PATH%/*}" \
        && ln -sfn "$FIVEDIVE_BOARD_BIN" "$FIVEDIVE_BOARD_HOP_PATH" \
        || { warn "DIVE-9001: could not link $FIVEDIVE_BOARD_HOP_PATH; the task board stays open to group claude"; grp="claude"; }
    fi
    if [[ "$grp" != claude ]] && ! [[ -L "$FIVEDIVE_OWN_RIGHTS_PATH" && "$FIVEDIVE_OWN_RIGHTS_PATH" -ef /bin/bash ]]; then
      ln -sfn /bin/bash "$FIVEDIVE_OWN_RIGHTS_PATH" \
        || warn "DIVE-11187: could not link $FIVEDIVE_OWN_RIGHTS_PATH; stored checks will not run for seats until it is there"
    fi
    if [[ "$grp" != claude ]] && ! _board_sudoers_current; then
      tmp="$(mktemp "${TMPDIR:-/tmp}/5dive-board-sudoers.XXXXXX")"
      local variant vout="" landed=0
      for variant in full portable; do
        board_sudoers_render "$variant" >"$tmp"
        if vout="$(visudo -cf "$tmp" 2>&1)"; then
          install -m 0440 -o root -g root "$tmp" "$FIVEDIVE_BOARD_SUDOERS" && landed=1
          break
        fi
      done
      if (( ! landed )); then
        warn "DIVE-9001: the sudoers rule for the task board did not install (visudo: ${vout//$'\n'/ | }); the board stays open to group claude"
        grp="claude"
      fi
      rm -f "$tmp"
    fi
    # The box's admin user is root-equivalent already (NOPASSWD ALL). Its
    # crons back the board up (5dive-tasks-backup.sh) and its dashboard reads
    # it, so it keeps direct access through membership.
    if [[ "$grp" != claude ]] && id claude >/dev/null 2>&1 \
       && [[ " $(id -nG claude 2>/dev/null) " != *" $FIVEDIVE_BOARD_GROUP "* ]]; then
      usermod -aG "$FIVEDIVE_BOARD_GROUP" claude >/dev/null 2>&1 || true
    fi
  fi
  chgrp -R "$grp" "$dir" 2>/dev/null || true
  find "$dir" -type d -exec chmod g+s {} + 2>/dev/null || true
  chown root:"$grp" "$dir"
  chmod 2770 "$dir"
}

# Top level of the built bundle only (a harness that sources this file has
# BASH_SOURCE != $0 and gets the functions without the side effects).
if [[ "${BASH_SOURCE[0]-}" == "$0" ]]; then
  # DIVE-10088: never inherited — only the hop's own argv sets it.
  unset FIVE_REAP_KEEP_PIDS
  if [[ "${1:-}" == "--board-hopped" ]]; then
    shift
    _board_hop_flags "$@"; shift "$_BOARD_HOP_SHIFT"
    _board_hopped_enter "$@"
  elif (( EUID != 0 )) && [[ -d "$_BOARD_PROD_DIR" ]]; then
    _board_neutralise_seat_config
  else
    _root_neutralise_caller_repo
  fi
  if (( FIVE_BOARD_HOPPED == 0 )) && _board_hop_needed "$0" "$@"; then
    if _board_hop_reaps "$@"; then
      _board_reap_hop_args
      exec sudo -n -g "$FIVEDIVE_BOARD_GROUP" -- "$FIVEDIVE_BOARD_HOP_PATH" --board-hopped \
        "${_BOARD_REAP_ARGS[@]}" "$@"
    fi
    _board_push_hop_args "$@"
    exec sudo -n -g "$FIVEDIVE_BOARD_GROUP" -- "$FIVEDIVE_BOARD_HOP_PATH" --board-hopped \
      "${_BOARD_PUSH_ARGS[@]}" "$@"
  fi
fi
