# -------- agent history (DIVE-9564) --------
#
# "Changes to {name}": every change to an agent's SETUP is kept as a version,
# and the owner can put the agent back to any earlier version in one tap
# (my.5dive.ai, the agent's page). lodar filed it 2026-11-29 from a prospect's
# questions.
#
# WHAT IS SETUP. The files that decide how the agent behaves, and nothing else:
#   instructions  ~/.claude/CLAUDE.md, ~/.codex/AGENTS.md, ~/.gemini/GEMINI.md
#   skills        ~/.claude/skills/, ~/.codex/skills/, ~/.agents/skills/ (node_modules/.git skipped)
#   model         the model and effort keys of ~/.claude/settings.json,
#                 ~/.codex/config.toml and ~/.gemini/antigravity-cli/settings.json
#                 (the same files as settings; the split is only how a change is NAMED)
#   settings      the rest of those files
#   channels      ~/.claude/channels/*/access.json, ~/.gemini/channels/*/access.json — who may write to it
# NEVER memory, the work dir, chat logs, channel tokens (.env) or anything else
# under the home. A rollback cannot touch what was never kept, so "memory and
# work files are not touched" is a property of the list above, not a promise.
#
# HOW A CHANGE IS CAUGHT. A change can come from anywhere: the app, the classic
# dashboard, the agent editing its own CLAUDE.md, a teammate, a skill install.
# So there is no hook per writer; a root tick (/etc/cron.d/5dive-agent-history,
# every minute) snapshots each agent and keeps a version only when the bytes
# differ from the newest one. Reading the list and rolling back snapshot first,
# so the list is never a minute stale where the owner looks. Two changes inside
# one minute land as one version.
#
# STORE. ${STATE_DIR}/agent-history/<name>/<n>/{files/,meta.json,hash}, root
# 0700. The newest AGENT_HISTORY_KEEP versions are kept; older ones are pruned.
#
# ROLLBACK keeps the current setup as a version first, puts every setup path
# that differs back exactly as version <n> had it (a path <n> did not have is
# removed; node_modules/.git inside a skills dir are left in place), then
# records the result as a new version ("rolled back to n") — so a rollback is
# itself undoable — and checks the restored bytes hash to version <n>'s hash.
# A running agent is restarted so it reads the restored setup.

AGENT_HISTORY_KEEP="${AGENT_HISTORY_KEEP:-100}"
# Never kept, so a rollback never removes them (a skill's deps and git repo).
_AH_EXCL=(--exclude=node_modules --exclude=.git)

_ah_store()  { printf '%s/agent-history/%s' "${STATE_DIR:-/var/lib/5dive}" "$1"; }
_ah_home()   { printf '%s/agent-%s' "${AGENT_HOME_ROOT:-/home}" "$1"; }

# The setup paths, relative to the agent's home, one per line: "<part> <path>".
# A glob is expanded against the live home AND against every kept version, so a
# channel added or removed later is still put back or taken away by a rollback.
_ah_paths() {
  local home="$1" f
  printf 'instructions %s\n' .claude/CLAUDE.md .codex/AGENTS.md .gemini/GEMINI.md
  printf 'skills %s\n' .claude/skills .codex/skills .agents/skills
  printf 'settings %s\n' .claude/settings.json .codex/config.toml .gemini/antigravity-cli/settings.json
  for f in "$home"/.claude/channels/*/access.json "$home"/.gemini/channels/*/access.json; do
    [[ -e "$f" ]] && printf 'channels %s\n' "${f#"$home"/}"
  done
  return 0
}

# Every setup path any version of this agent ever had, plus the live ones.
_ah_all_paths() {
  local name="$1" home store v
  home=$(_ah_home "$name"); store=$(_ah_store "$name")
  {
    _ah_paths "$home"
    for v in "$store"/[0-9]*/files; do
      [[ -d "$v" ]] && _ah_paths "$v"
    done
  } | sort -u
}

# Copy the live setup of <name> into <dest> (a fresh dir), preserving owner,
# mode and symlinks (cp -a as root).
_ah_stage() {
  local name="$1" dest="$2" home part rel
  home=$(_ah_home "$name")
  while read -r part rel; do
    [[ -e "$home/$rel" || -L "$home/$rel" ]] || continue
    mkdir -p "$dest/$(dirname "$rel")"
    if [[ -d "$home/$rel" && ! -L "$home/$rel" ]]; then
      mkdir -p "$dest/$rel"
      ( cd "$home/$rel" && tar "${_AH_EXCL[@]}" -cf - . ) \
        | ( cd "$dest/$rel" && tar -xpf - ) || return 1
    else
      cp -a "$home/$rel" "$dest/$rel" || return 1
    fi
  done < <(_ah_paths "$home")
  # A dir left empty by the excludes (a skill that is only node_modules now) or
  # by nothing at all is not setup: drop it, so a restore that leaves excluded
  # entries in place still hashes equal to the version it restored.
  find "$dest" -mindepth 1 -depth -type d -empty -delete 2>/dev/null
  return 0
}

# A stable hash of a staged tree: names, bytes, modes and link targets; not
# times. Owner is left out on purpose — a chown is not a change of setup.
_ah_hash() {
  ( cd "$1" && tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner \
      -cf - . 2>/dev/null ) | sha256sum | cut -c1-64
}

_ah_latest() {
  local store="$1" v n=0
  for v in "$store"/[0-9]*; do
    [[ -f "$v/meta.json" ]] || continue
    v="${v##*/}"; (( v > n )) && n="$v"
  done
  printf '%s' "$n"
}

# Which parts differ between two staged trees (either may be missing).
_ah_changed_parts() {
  local a="$1" b="$2" parts=() rel
  _ah_tree_differs() {
    local x="$a/$1" y="$b/$1"
    [[ -e "$x" || -L "$x" ]] || { [[ -e "$y" || -L "$y" ]] && return 0 || return 1; }
    [[ -e "$y" || -L "$y" ]] || return 0
    ! diff -rq --no-dereference "$x" "$y" >/dev/null 2>&1
  }
  _ah_model_keys() {   # the model/effort slice of a settings file, or "" if none
    case "$1" in
      *.json) jq -cS '{model, selectedModel, effortLevel, modelSettings}' "$1" 2>/dev/null ;;
      *.toml) grep -E '^[[:space:]]*model' "$1" 2>/dev/null ;;
    esac
  }
  _ah_rest_keys() {
    case "$1" in
      *.json) jq -cS 'del(.model, .selectedModel, .effortLevel, .modelSettings)' "$1" 2>/dev/null ;;
      *.toml) grep -vE '^[[:space:]]*model' "$1" 2>/dev/null ;;
    esac
  }
  local p_ins=0 p_sk=0 p_mod=0 p_set=0 p_ch=0
  while read -r part rel; do
    _ah_tree_differs "$rel" || continue
    case "$part" in
      instructions) p_ins=1 ;;
      skills)       p_sk=1 ;;
      channels)     p_ch=1 ;;
      settings)
        if [[ "$(_ah_model_keys "$a/$rel")" != "$(_ah_model_keys "$b/$rel")" ]]; then p_mod=1; fi
        if [[ "$(_ah_rest_keys "$a/$rel")" != "$(_ah_rest_keys "$b/$rel")" ]]; then p_set=1; fi
        # a byte change that is neither slice (formatting) still counts as settings
        (( p_mod || p_set )) || p_set=1 ;;
    esac
  done < <({ _ah_paths "$a"; _ah_paths "$b"; } | sort -u)
  (( p_ins )) && parts+=(instructions)
  (( p_sk ))  && parts+=(skills)
  (( p_mod )) && parts+=(model)
  (( p_ch ))  && parts+=(channels)
  (( p_set )) && parts+=(settings)
  printf '%s\n' "${parts[@]}" | jq -R . | jq -sc 'map(select(. != ""))'
}

# _ah_snap <name> [<rollbackOf>] — keep a version if the setup changed.
# Prints the version number now newest. Caller holds the agent's lock.
_ah_snap() {
  local name="$1" rb="${2:-}" store tmp h n changed now
  store=$(_ah_store "$name")
  mkdir -p "$store"; chmod 700 "${store%/*}" "$store" 2>/dev/null || true
  tmp=$(mktemp -d "$store/.stage.XXXXXX") || return 1
  mkdir -p "$tmp/files"
  _ah_stage "$name" "$tmp/files" || { rm -rf "$tmp"; return 1; }
  h=$(_ah_hash "$tmp/files")
  n=$(_ah_latest "$store")
  if (( n > 0 )) && [[ "$(cat "$store/$n/hash" 2>/dev/null)" == "$h" && -z "$rb" ]]; then
    rm -rf "$tmp"; printf '%s' "$n"; return 0
  fi
  if (( n > 0 )); then
    changed=$(_ah_changed_parts "$store/$n/files" "$tmp/files")
  else
    changed='["first"]'
  fi
  now=$(date +%s)
  printf '%s\n' "$h" >"$tmp/hash"
  jq -nc --argjson n "$((n + 1))" --argjson at "$now" --argjson c "$changed" \
    --arg rb "$rb" '{n:$n, at:$at, changed:$c,
      rollbackOf:(if $rb=="" then null else ($rb|tonumber) end)}' >"$tmp/meta.json"
  mv "$tmp" "$store/$((n + 1))" || { rm -rf "$tmp"; return 1; }
  # retention
  local v keep_from=$(( n + 1 - AGENT_HISTORY_KEEP ))
  if (( keep_from > 0 )); then
    for v in "$store"/[0-9]*; do
      [[ "${v##*/}" =~ ^[0-9]+$ ]] && (( ${v##*/} <= keep_from )) && rm -rf "$v"
    done
  fi
  printf '%s' "$((n + 1))"
}

_ah_locked() {   # _ah_locked <name> <fn> [args...] — one writer per agent
  local name="$1"; shift
  local store; store=$(_ah_store "$name")
  mkdir -p "$store"; chmod 700 "${store%/*}" "$store" 2>/dev/null || true
  (
    flock -w 30 9 || exit 75
    "$@"
  ) 9>"$store/.lock"
}

_ah_list_json() {
  local name="$1" store cur v
  store=$(_ah_store "$name"); cur=$(_ah_latest "$store")
  for v in "$store"/[0-9]*/meta.json; do
    [[ -f "$v" ]] && cat "$v"
  done | jq -sc --argjson cur "${cur:-0}" --arg name "$name" \
    '{agent:$name, current:$cur,
      versions:(sort_by(-.n) | map(. + {current:(.n==$cur)})),
      kept:["instructions","skills","model","channels","settings"],
      neverTouched:["memory","work files","chat history","channel tokens"]}'
}

# The hash of one live or kept path, with the stage's excludes: equal hashes
# mean the path already is what version <n> kept, so restore leaves it alone.
_ah_path_hash() {
  [[ -e "$1" || -L "$1" ]] || { printf 'absent'; return 0; }
  ( cd "$(dirname "$1")" && tar "${_AH_EXCL[@]}" --sort=name --mtime=@0 \
      --owner=0 --group=0 --numeric-owner -cf - "$(basename "$1")" 2>/dev/null ) \
    | sha256sum | cut -c1-64
}

# Empty a live dir of everything the stage keeps, leaving node_modules and .git
# (never kept, so never ours to remove) exactly where they are.
_ah_clean_kept() {
  local d="$1"
  find "$d" -mindepth 1 \( -name node_modules -o -name .git \) -prune \
    -o ! -type d -exec rm -f {} + || return 1
  find "$d" -mindepth 1 -depth -type d -empty \
    ! -name node_modules ! -name .git \
    ! -path '*/node_modules/*' ! -path '*/.git/*' -delete || return 1
}

# _ah_restore <name> <n> — put setup back to version n. Only paths whose bytes
# differ from version n are touched. A setup dir (skills) is restored in place:
# its kept files are cleared and version n's extracted over it, so a skill's
# node_modules/.git — skipped when versions are kept — survive the rollback.
_ah_restore() {
  local name="$1" n="$2" home store part rel src live
  home=$(_ah_home "$name"); store=$(_ah_store "$name")
  src="$store/$n/files"
  while read -r part rel; do
    [[ "$rel" =~ ^\.(claude|codex|gemini|agents)/[A-Za-z0-9._/-]+$ && "$rel" != *..* ]] || return 1
    live="${home:?}/$rel"
    [[ "$(_ah_path_hash "$live")" == "$(_ah_path_hash "$src/$rel")" ]] && continue
    if [[ -d "$live" && ! -L "$live" ]] \
       && { [[ -d "$src/$rel" && ! -L "$src/$rel" ]] || [[ ! -e "$src/$rel" && ! -L "$src/$rel" ]]; }; then
      _ah_clean_kept "$live" || return 1
      if [[ -d "$src/$rel" ]]; then
        ( cd "$src/$rel" && tar -cf - . ) | ( cd "$live" && tar -xpf - ) || return 1
      else
        rmdir "$live" 2>/dev/null || true   # stays only if it holds node_modules/.git
      fi
      continue
    fi
    rm -rf "$live"
    if [[ -e "$src/$rel" || -L "$src/$rel" ]]; then
      mkdir -p "$(dirname "$live")"
      cp -a "$src/$rel" "$live" || return 1
    fi
  done < <(_ah_all_paths "$name")
  return 0
}

_ah_rollback() {   # runs under the agent's lock
  local name="$1" to="$2" store before after h_to h_now
  store=$(_ah_store "$name")
  before=$(_ah_snap "$name") || return 1
  h_to=$(cat "$store/$to/hash")
  if [[ "$(cat "$store/$before/hash")" == "$h_to" ]]; then
    printf 'same %s' "$before"; return 0
  fi
  _ah_restore "$name" "$to" || return 1
  after=$(_ah_snap "$name" "$to") || return 1
  h_now=$(cat "$store/$after/hash")
  [[ "$h_now" == "$h_to" ]] || { printf 'mismatch %s' "$after"; return 0; }
  printf 'ok %s' "$after"
}

cmd_agent_history() {
  local name="" to="" snap=0 all=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --json) JSON_MODE=1 ;;
      --to=*) to="${1#--to=}" ;;
      --snap) snap=1 ;;
      --all)  all=1 ;;
      -h|--help)
        cat <<'HELP'
5dive agent history <name> [--json]
    Every change to the agent's setup (instructions, skills, model and effort,
    who may write to it, settings), newest first, with when and what changed.
5dive agent history <name> --to=<n> [--json]
    Put the agent's setup back exactly as version <n> had it, and restart it if
    it is running. The current setup is kept as a version first, so this can be
    undone the same way. Memory, work files and chat history are never touched.
5dive agent history --snap --all
    The minute tick: keep a version for every agent whose setup changed.
HELP
        return 0 ;;
      -*) fail "$E_USAGE" "unknown flag: $1" ;;
      *) [[ -z "$name" ]] || fail "$E_USAGE" "one agent at a time: 5dive agent history <name>"
         name="$1" ;;
    esac
    shift
  done

  if (( snap && all )); then
    require_root
    local a
    for a in $(registry_read | jq -r '.agents | keys[]' 2>/dev/null); do
      [[ -d "$(_ah_home "$a")" ]] || continue
      _ah_locked "$a" _ah_snap "$a" >/dev/null 2>&1 || true
    done
    return 0
  fi

  [[ -n "$name" ]] || fail "$E_USAGE" "usage: 5dive agent history <name> [--to=<n>] [--json]"
  require_agent "$name"
  require_root
  [[ -d "$(_ah_home "$name")" ]] || fail "$E_NOT_FOUND" "agent '$name' has no home on this box"

  if [[ -n "$to" ]]; then
    [[ "$to" =~ ^[1-9][0-9]{0,8}$ ]] || fail "$E_USAGE" "--to must be a version number"
    [[ -f "$(_ah_store "$name")/$to/meta.json" ]] \
      || fail "$E_NOT_FOUND" "agent '$name' has no version $to (see: 5dive agent history $name)"
    local res state now
    res=$(_ah_locked "$name" _ah_rollback "$name" "$to") \
      || fail "$E_GENERIC" "could not roll '$name' back to version $to; its setup was kept as a version first, so nothing is lost"
    state="${res%% *}"; now="${res##* }"
    case "$state" in
      same)
        ok "${name}'s setup is already the same as version $to. Nothing changed." \
           '{agent:$a, to:($t|tonumber), version:($v|tonumber), changed:false, matches:true, restarted:false, memoryTouched:false}' \
           --arg a "$name" --arg t "$to" --arg v "$now"
        return 0 ;;
      mismatch)
        fail "$E_GENERIC" "restored ${name}'s setup but it does not match version $to (now version $now); check: 5dive agent history $name" ;;
    esac
    local restarted=false
    if [[ "$(systemctl is-active "5dive-agent@${name}.service" 2>/dev/null || true)" == active ]]; then
      systemctl restart --no-block "5dive-agent@${name}.service" >&2 2>/dev/null && restarted=true
    fi
    ok "${name}'s setup is back to version $to (kept as version $now). Memory and work files were not touched." \
       '{agent:$a, to:($t|tonumber), version:($v|tonumber), changed:true, matches:true, restarted:($r=="true"), memoryTouched:false}' \
       --arg a "$name" --arg t "$to" --arg v "$now" --arg r "$restarted"
    return 0
  fi

  _ah_locked "$name" _ah_snap "$name" >/dev/null \
    || fail "$E_GENERIC" "could not read ${name}'s setup"
  (( snap )) && { ok "snapshot taken" '{agent:$a}' --arg a "$name"; return 0; }
  local out; out=$(_ah_list_json "$name")
  if (( JSON_MODE )); then
    jq -c '{ok:true, data:.}' <<<"$out"
    return 0
  fi
  jq -r '"Changes to \(.agent) (newest first):",
    (.versions[] | "  v\(.n)  \(.at | strflocaltime("%Y-%m-%d %H:%M"))  "
      + (if .rollbackOf then "rolled back to v\(.rollbackOf)"
         elif .changed == ["first"] then "setup when history started"
         else (.changed | join(", ")) end)
      + (if .current then "  (now)" else "" end))' <<<"$out"
}
