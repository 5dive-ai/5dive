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
  (cd -- "$g" 2>/dev/null && [[ -d objects ]] && pwd -P)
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
