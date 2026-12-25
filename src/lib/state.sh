
ensure_state() {
  require_root
  mkdir -p "$STATE_DIR" "$ENV_DIR"
  chown root:claude "$STATE_DIR" "$ENV_DIR"
  chmod 2750 "$STATE_DIR" "$ENV_DIR"
  if [[ ! -f "$REGISTRY" ]]; then
    jq -cn --argjson v "$REGISTRY_SCHEMA_VERSION" \
      '{schemaVersion:$v, agents:{}}' > "$REGISTRY"
  else
    # v0 -> current migration. Pre-version registries had no top-level
    # schemaVersion; stamp it in place. Pure jq so no extra deps needed.
    local current
    current=$(jq -r '.schemaVersion // 0' "$REGISTRY" 2>/dev/null || echo 0)
    if (( current < REGISTRY_SCHEMA_VERSION )); then
      local tmp
      tmp=$(mktemp "${REGISTRY}.XXXXXX")
      # v1 -> v2 (DIVE-1002): least-privilege isolation default. Pre-v2 agents
      # had no explicit `isolation` field and were provisioned as full-sudo
      # admins (create_agent_user's old default). Stamp them explicit-admin so
      # the new standard-by-default logic never silently downgrades a live
      # admin: their tier is now recorded, not inferred. Existing sudoers files
      # are untouched — this only makes the registry honest about what they are.
      jq --argjson v "$REGISTRY_SCHEMA_VERSION" \
        '.schemaVersion = $v
         | (.agents // {}) |= with_entries(.value.isolation //= "admin")' \
        "$REGISTRY" > "$tmp"
      chown root:claude "$tmp"
      chmod 640 "$tmp"
      mv "$tmp" "$REGISTRY"
    fi
  fi
  chown root:claude "$REGISTRY"
  chmod 640 "$REGISTRY"
  # Touch the lock file so flock -x has a target even on first run.
  [[ -f "$REGISTRY_LOCK" ]] || : > "$REGISTRY_LOCK"
  chown root:claude "$REGISTRY_LOCK"
  chmod 640 "$REGISTRY_LOCK"
  # The tasks/org store. DIVE-9001: on the production board this is
  # root:5dive-board 2770, a group no agent is in, and the CLI reaches it by
  # re-running itself with that group (src/lib/board_hop.sh). Any other store
  # (a harness, a scratch dir) keeps the old root:claude 2770. setgid keeps the
  # db and its -wal/-shm sidecars in the dir's group. tasks_db_init (re)applies
  # the schema lazily on first use.
  mkdir -p "$TASKS_DIR"
  board_lockdown "$TASKS_DIR"
  audit_init
}

# Read-only counterpart to ensure_state for pure-read commands (e.g.
# `account list`). ensure_state requires root because it mkdir/chown/chmods
# the state tree — overkill for a command that only reads the registry and
# auth-profile metadata, all of which is already group-`claude` readable
# (agents.json 640, auth-profiles 2750, combined.env 640). So a non-root
# agent that hit `account list` failed at ensure_state's require_root even
# though it could read everything (DIVE-1035: ceo /account "Failed to list
# accounts"). When the registry already exists we simply return — no root,
# no mutation. Only when state was never initialized do we fall back to the
# root-requiring path, since creating it is genuinely an admin action.
ensure_state_ro() {
  [[ -r "$REGISTRY" ]] && return 0
  ensure_state
}

# Initialise the append-only audit log. Readable by group `claude` so the
# dashboard process (which runs as `claude`) can `tail` it without sudo.

# --- DIVE-4642: the composer-wedge ledger -------------------------------------
#
# A seat whose composer holds an unsubmitted payload is simultaneously ALIVE,
# IDLE and PERMANENTLY STUCK, and nothing anywhere pages: the row it was handed
# stays `in_progress`, so every later tick reads `busy — 1 in_progress, skip`,
# which is the very thing that stops it ever being re-woken. Measured on quinn
# 2026-09-19: DIVE-4628 (urgent, a green approved PR) sat ungraded for 9.5h.
#
# The injector ALREADY knows when this happens — it prints `submit unverified`.
# That line went to a log nobody reads. This ledger is how that knowledge leaves
# the injector: one file per wedged seat, written by whoever measured the wedge,
# read by `5dive supervisor` (class `composer-wedged`) so the seat is reported
# UNHEALTHY BY NAME within one tick instead of being reported busy forever.
#
# Deliberately a FILE and not a db row: the writer is the heartbeat injector,
# which runs inside `_hb_send_line` under a registry lock on some paths, and a
# sqlite write there would be a new lock-ordering edge on the one path that must
# never hang. Group-READABLE (2750 root:claude) so a non-root seat can read its
# own verdict — the plugin-floor log being root-only is why that is spelled out.
# DIVE-10950: NOT group-writable. It was 2770, and root writes the seat's own
# composer text here: a seat that swapped its file for a link to
# /etc/ld.so.preload got that text written there as root. Every writer of the
# ledger is root OR goes through root: the heartbeat and a scoped `agent send`
# (`_deliver`) are root already; a full-trust seat that runs `agent send` as
# ITSELF (a2a_needs_scoped returns 1 for it) cannot write a 2750 root dir, so
# `_wedge_mark`/`_wedge_clear` hand its write to root through `sudo -n 5dive
# agent _wedge` (it holds sudo -n by definition). A non-root caller with NO root
# sudo (a grant that reaches `sudo -u agent-X` and not root) is NOT recorded:
# its mark is dropped and a stale mark it should clear stays until the next
# root writer (heartbeat wake, restart verbs, verified root submit) clears it.
_wedge_dir() { printf '%s\n' "${STATE_DIR}/composer-wedge"; }

# Record that <seat>'s composer is holding text nobody submitted.
# args: <seat> <chars> <excerpt> [<cleared|residual>]
# Best-effort by construction: a ledger write must never fail a wake.
# Written to a fresh temp file, then renamed over the seat's entry: a rename
# replaces a planted link or file instead of following it, and the mode is set
# on the temp file, never on a path a seat could have swapped. A seat name with
# a slash, or a dir that is itself a link, is refused.
_wedge_mark() {
  local seat="$1" chars="${2:-0}" excerpt="${3:-}" disp="${4:-residual}" d
  [[ -n "$seat" && "$seat" != */* && "$seat" != .* ]] || return 0
  excerpt="${excerpt//$'\n'/ }"; excerpt="${excerpt:0:120}"
  d="$(_wedge_dir)"
  # Non-root and the ledger is not ours to write (2750 root:claude, or a parent
  # we cannot make it in): root writes it for us. A dir we can write (an older
  # 2770 box, a harness STATE_DIR) is written directly: a non-root write there
  # escalates nothing.
  [[ $EUID -ne 0 && ! -e "$d" && ! -L "$d" ]] && mkdir -p "$d" 2>/dev/null
  if [[ $EUID -ne 0 ]] && { [[ -L "$d" ]] || [[ ! -d "$d" ]] || [[ ! -w "$d" ]]; }; then
    printf '%s' "$excerpt" | _wedge_via_root mark "$seat" "$chars" "$disp"
    return 0
  fi
  _wedge_mark_local "$seat" "$chars" "$excerpt" "$disp"
}

# The write itself, in the caller's own uid. Root's path, and the `_wedge` verb's.
_wedge_mark_local() {
  local seat="$1" chars="${2:-0}" excerpt="${3:-}" disp="${4:-residual}" d t
  [[ -n "$seat" && "$seat" != */* && "$seat" != .* ]] || return 0
  d="$(_wedge_dir)"
  [[ -L "$d" ]] && return 0
  mkdir -p "$d" 2>/dev/null || return 0
  [[ -d "$d" && ! -L "$d" ]] || return 0
  chown root:claude "$d" 2>/dev/null || true
  chmod 2750 "$d" 2>/dev/null || true
  excerpt="${excerpt//$'\n'/ }"
  t=$(mktemp "${d}/.${seat}.XXXXXX" 2>/dev/null) || return 0
  if ! printf '%s\x1f%s\x1f%s\x1f%s\n' "$(date -u +%s)" "$chars" "$disp" "${excerpt:0:120}" > "$t" 2>/dev/null; then
    rm -f "$t" 2>/dev/null; return 0
  fi
  chmod 640 "$t" 2>/dev/null || true
  chgrp claude "$t" 2>/dev/null || true
  mv -fT "$t" "${d}/${seat}" 2>/dev/null || rm -f "$t" 2>/dev/null
  return 0
}

# Forget the wedge. Called on every VERIFIED submit, so the ledger ages out by
# the seat working again rather than by a timer — a timer would clear a wedge
# that is still live, which is the failure this whole row exists to remove.
# A non-root caller that cannot remove the entry hands the clear to root, but
# only when there IS an entry (the dir is group-readable): a clear runs on every
# verified submit, and a sudo per send for nothing is not free.
_wedge_clear() {
  local seat="$1" f
  [[ -n "$seat" && "$seat" != */* && "$seat" != .* ]] || return 0
  f="$(_wedge_dir)/${seat}"
  rm -f "$f" 2>/dev/null || true
  if [[ $EUID -ne 0 ]] && { [[ -e "$f" ]] || [[ -L "$f" ]]; }; then
    _wedge_via_root clear "$seat" </dev/null
  fi
  return 0
}

# Hand one ledger write to root. Fail-closed (`sudo -n` never prompts) and
# best-effort (a ledger write must never fail a wake): no root sudo means the
# write is not recorded, the case the header spells out. The excerpt travels on
# STDIN, never argv, so it is not an argument the CLI could read as a flag and
# not a line in the audit log.
_wedge_via_root() {
  sudo -n /usr/local/bin/5dive agent _wedge "$@" >/dev/null 2>&1 || true
  return 0
}

# `5dive agent _wedge mark <seat> <chars> <residual|cleared>` (excerpt on stdin)
# `5dive agent _wedge clear <seat>`
# DIVE-10950: root-only. The root end of _wedge_via_root, so a full-trust seat
# that sends as itself still lands its mark/clear while the ledger stays 2750.
# Nothing in it is new power: every caller that reaches it already holds root
# sudo, it writes only <ledger>/<seat> through the same temp+rename, and the
# seat name is refused unless it is a plain seat name.
cmd_agent_wedge() {
  local usage="usage: 5dive agent _wedge mark <seat> <chars> <residual|cleared>   (excerpt on stdin) | _wedge clear <seat>"
  [[ "${1:-}" == --help || "${1:-}" == -h ]] && { printf '%s\n' "$usage"; return 0; }
  require_root "agent _wedge"
  local op="${1:-}" seat="${2:-}" chars disp excerpt=""
  [[ "$seat" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || fail "$E_USAGE" "$usage"
  case "$op" in
    mark)
      [[ $# -eq 4 ]] || fail "$E_USAGE" "$usage"
      chars="$3"; disp="$4"
      [[ "$chars" =~ ^[0-9]{1,9}$ ]] || fail "$E_USAGE" "$usage (chars is a count)"
      [[ "$disp" == residual || "$disp" == cleared ]] || fail "$E_USAGE" "$usage"
      [[ -t 0 ]] || excerpt="$(head -c 480)"
      _wedge_mark_local "$seat" "$chars" "$excerpt" "$disp" ;;
    clear)
      [[ $# -eq 2 ]] || fail "$E_USAGE" "$usage"
      rm -f "$(_wedge_dir)/${seat}" 2>/dev/null || true ;;
    *) fail "$E_USAGE" "$usage" ;;
  esac
  return 0
}

# Human-readable detail for <seat>, or rc 1 when the seat is not wedged.
# args: <seat> [<since-epoch>]
#
# DIVE-9304: <since-epoch> is when the seat's unit last came up. A mark written
# BEFORE that belongs to a session that no longer exists: the restart threw the
# composer and its unsent text away, so the verdict is about a pane nobody can
# see any more. Without this the supervisor kept calling a freshly restarted
# seat `composer-wedged / submit-unverified`, with a growing age, until a later
# wake happened to verify a submit, and a seat with no row is never woken, so
# that was forever (box report 1450). The restart verbs also clear the mark
# (`_wedge_clear` in cmd_restart/cmd_start/cmd_rm); this is the half that
# covers a restart by any other route (systemd's own Restart=, a box reboot, a
# raw systemctl). A seat still wedged after the restart is re-marked by the
# next injector that measures it, with a fresh timestamp, so it is named again.
_wedge_read() {
  local seat="$1" since="${2:-}" line ts chars disp excerpt
  [[ -L "$(_wedge_dir)/${seat}" ]] && return 1   # DIVE-10950: never read through a planted link
  line=$(cat "$(_wedge_dir)/${seat}" 2>/dev/null) || return 1
  [[ -n "$line" ]] || return 1
  IFS=$'\x1f' read -r ts chars disp excerpt <<<"$line"
  [[ "$ts" =~ ^[0-9]+$ ]] || return 1
  if [[ "$since" =~ ^[0-9]+$ ]] && (( since > 0 && ts < since )); then
    return 1
  fi
  local age=$(( $(date -u +%s) - ts ))
  (( age < 0 )) && age=0
  if [[ "$disp" == "cleared" ]]; then
    printf 'a dispatched payload could not be submitted %dm ago (%s chars, since cleared from the composer): %s\n' \
      $(( age / 60 )) "$chars" "${excerpt:0:80}"
  else
    printf 'the composer has held %s chars of UNSENT text for %dm — the seat is idle, its row reads in_progress, and nothing is running: %s\n' \
      "$chars" $(( age / 60 )) "${excerpt:0:80}"
  fi
}

# The text a seat's composer was still holding the last time a submit was
# verified — set by the heartbeat's `_hb_verify_submit`, read by the heartbeat's
# failure/alarm lines AND by `inject_and_submit` in cmd_agent_runtime, which
# needs to know what it failed to send before it clears the draft.
#
# WHY THE DECLARATION LIVES HERE AND NOT BESIDE ITS WRITER. It is unsent-draft
# state, so it belongs with `_wedge_mark`/`_wedge_clear` above on subject matter
# alone — but the reason it MOVED is mechanical. Its column-0 assignment used to
# sit in `src/cmd_heartbeat.sh`, which made cmd_heartbeat the lazy-dispatch
# PROVIDER of the name; cmd_agent_runtime reading it therefore recorded a
# `cmd_agent_runtime -> cmd_heartbeat` edge, and since cmd_agent_runtime is in
# the universal provider set that edge closed over every verb in the CLI —
# `whoami` 8 -> 12 modules, `task ls` 16 -> 20, dragging in cmd_goal,
# cmd_objective and task__loops (DIVE-4642; same shape as DIVE-4585, DIVE-4087).
# state.sh is CORE, parsed on every invocation, so a name declared here is free
# to read from any module and creates no edge at all. A cross-module global
# belongs in core; only its writer belongs in the module.
_HB_COMPOSER_UNSENT=""

# DIVE-11632 — read another account's git folder WITHOUT running git in it.
#
# git loads the config and hooks of the repo it is pointed at, and config can
# name programs (core.fsmonitor, gpg.program, a pager, a textconv). So `git -C
# <folder a seat can write>` run by root is that seat running code as root. Git's
# own guard ("dubious ownership") stops it, until someone sets safe.directory —
# and it never covered worktrees: a worktree its caller owns passes the guard and
# still loads the config of the shared clone it hangs off.
#
# These read the folder as DATA instead. Refs and worktree records are plain files.
# History is read by a git whose repo is an empty one made for the call, borrowing
# only the other folder's OBJECTS, so nothing in that folder is ever executed. No
# safe.directory is needed or used. Everything here fails closed (non-zero, silent).

# git_ro_common_dir <checkout> — the `.git` a clone or a linked worktree uses.
git_ro_common_dir() {
  local d="$1" g c
  if [[ -d "$d/.git" ]]; then g="$d/.git"
  elif [[ -f "$d/.git" ]]; then
    IFS= read -r g < "$d/.git" 2>/dev/null || [[ -n "$g" ]] || return 1
    [[ "$g" == "gitdir: "* ]] || return 1
    g="${g#gitdir: }"; [[ "$g" == /* ]] || g="$d/$g"
  else return 1; fi
  if [[ -f "$g/commondir" ]]; then
    IFS= read -r c < "$g/commondir" 2>/dev/null || [[ -n "$c" ]] || return 1
    [[ "$c" == /* ]] || c="$g/$c"
    g="$c"
  fi
  [[ -d "$g/objects" ]] || return 1
  (cd -- "$g" 2>/dev/null || exit 1; pwd -P)
}

# git_ro_ref <common dir> <full ref name> — the sha a ref points at. Loose first,
# then packed-refs, which is git's own order. One symbolic hop (origin/HEAD).
git_ro_ref() {
  local g="$1" ref="$2" v="" hop="${3:-}"
  [[ "$ref" == refs/* && "$ref" != *..* ]] || return 1
  if [[ -f "$g/$ref" ]]; then IFS= read -r v < "$g/$ref" 2>/dev/null || true; fi
  if [[ "$v" == "ref: "* && -z "$hop" ]]; then git_ro_ref "$g" "${v#ref: }" 1; return; fi
  if [[ -z "$v" && -f "$g/packed-refs" ]]; then
    v=$(awk -v r="$ref" '$2 == r { print $1; exit }' "$g/packed-refs" 2>/dev/null) || v=""
  fi
  [[ "$v" =~ ^[0-9a-f]{40}$ ]] || return 1
  printf '%s\n' "$v"
}

# git_ro_head <git dir> [<common dir>] — the sha HEAD resolves to.
git_ro_head() {
  local g="$1" common="${2:-$1}" h=""
  [[ -f "$g/HEAD" ]] || return 1
  IFS= read -r h < "$g/HEAD" 2>/dev/null || true
  if [[ "$h" == "ref: "* ]]; then git_ro_ref "$common" "${h#ref: }"; return; fi
  [[ "$h" =~ ^[0-9a-f]{40}$ ]] || return 1
  printf '%s\n' "$h"
}

# git_ro_rev <common dir> <name> — the sha a ref name means, in git's own order:
# HEAD, a full ref, a tag, a branch, a remote branch, a remote's default branch.
# A name only: no `~1`, no short sha.
git_ro_rev() {
  local g="$1" n="$2" r
  if [[ "$n" == HEAD ]]; then git_ro_head "$g"; return; fi
  [[ "$n" == refs/* ]] && { git_ro_ref "$g" "$n"; return; }
  for r in "refs/$n" "refs/tags/$n" "refs/heads/$n" "refs/remotes/$n" "refs/remotes/$n/HEAD"; do
    git_ro_ref "$g" "$r" && return 0
  done
  return 1
}

# git_ro_log <common dir> <git args...> — run a history read (log, rev-list,
# cat-file) over that folder's objects. Name commits by SHA: the empty repo has
# no refs of its own.
git_ro_log() {
  local g="$1" t rc=0; shift
  [[ -d "$g/objects" ]] || return 1
  t=$(mktemp -d "${TMPDIR:-/tmp}/5dive-gitro.XXXXXX") || return 1
  mkdir "$t/objects" "$t/refs" && printf 'ref: refs/heads/none\n' > "$t/HEAD" || { rm -rf "$t"; return 1; }
  env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR -u GIT_OBJECT_DIRECTORY -u GIT_INDEX_FILE \
      -u GIT_CONFIG_PARAMETERS -u GIT_CONFIG_COUNT \
      GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 \
      GIT_ALTERNATE_OBJECT_DIRECTORIES="$g/objects" \
      git --no-pager --git-dir="$t" "$@" || rc=$?
  rm -rf "$t"
  return "$rc"
}

# git_ro_worktree_of <common dir> <branch> — the live checkout that has <branch>
# checked out: the clone itself, or any linked worktree. The same facts `git
# worktree list` prints, read from the files it reads.
git_ro_worktree_of() {
  local g="$1" branch="$2" a h wt
  for a in "$g" "$g"/worktrees/*; do
    [[ -f "$a/HEAD" ]] || continue
    h=""; IFS= read -r h < "$a/HEAD" 2>/dev/null || true
    [[ "$h" == "ref: refs/heads/$branch" ]] || continue
    if [[ "$a" == "$g" ]]; then
      [[ "${g##*/}" == .git ]] || continue
      wt="${g%/.git}"
    else
      [[ -f "$a/gitdir" ]] || continue
      wt=""; IFS= read -r wt < "$a/gitdir" 2>/dev/null || true
      [[ "$wt" == */.git ]] || continue
      [[ "$wt" == /* ]] || wt="$a/$wt"
      wt="${wt%/.git}"
    fi
    # The path is pasted into a seat's prompt: one plain line or nothing.
    [[ -d "$wt" && ! "$wt" =~ [[:cntrl:]] ]] && { printf '%s' "$wt"; return 0; }
  done
  return 1
}
