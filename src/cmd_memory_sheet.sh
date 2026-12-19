# DIVE-11003 — `5dive memory sheet`: run a seat on a short corrections sheet
# instead of its whole stored memory.
#
# DIVE-10909 measured it (3 blind judges, 20 briefs): marketing WITH its stored
# memory loaded was usable as is 28/60, fresh with none 50/60, fresh + a 30-line
# sheet of the owner's corrections 46/60, at a fifth of the tokens. So a seat in
# "sheet" mode:
#   - does not load its stored memory (Claude Code autoMemoryEnabled=false in
#     the seat's OWN settings.json) and gets no memory citations in its wake
#     (the heartbeat skips _hb_recall_cite for it);
#   - carries one managed block in its ~/.claude/CLAUDE.md: the owner's newest
#     corrections, one line each, at most 30 lines in all;
#   - keeps every memory file on disk, still reachable by `memory search`.
#
# The sheet UPDATES ITSELF: the heartbeat runs `refresh` for every sheet seat,
# which takes each new feedback atom that names the owner (the consolidate pass
# writes those from finished transcripts) as a new line; `add` takes a line from
# any other capture (marketing's preference dataset). Past the cap the oldest
# line drops. The full history stays in the log.
#
# State, all under ${STATE_DIR}/corrections (root-owned, world-readable):
#   <seat>.log         one entry per line: YYYY-MM-DD<TAB>text (oldest first)
#   <seat>.seen        feedback atom file names already taken into the log
#   <seat>.prev-automem  what autoMemoryEnabled was before `on` (restored by `off`)
# The switch itself is the registry key .agents[<seat>].memoryMode = "sheet".

_MSHEET_BEGIN='<!-- 5dive:corrections-sheet:begin (written by `5dive memory sheet`; edits inside are replaced) -->'
_MSHEET_END='<!-- 5dive:corrections-sheet:end -->'
_MSHEET_CAP_DEFAULT=28   # entry lines; + heading + note = 30 lines in all

_msheet_dir()  { printf '%s\n' "${STATE_DIR:-/var/lib/5dive}/corrections"; }
_msheet_home() { printf '%s\n' "${AGENT_HOME_ROOT:-/home}/agent-$1"; }

# The seat's owner name for matching corrections. Defaults to this fleet's
# owner; a box sets MEMORY_SHEET_OWNER to its own.
_msheet_owner() { printf '%s\n' "${MEMORY_SHEET_OWNER:-lodar}"; }

_msheet_cap() {
  local v="${MEMORY_SHEET_CAP:-$_MSHEET_CAP_DEFAULT}"
  [[ "$v" =~ ^[0-9]+$ ]] && (( v > 0 && v <= 28 )) || v="$_MSHEET_CAP_DEFAULT"
  printf '%s\n' "$v"
}

# Is this seat in sheet mode? Reads the registry once; any read error = no.
_msheet_is_on() {
  local name="$1" reg="${2:-}"
  [[ -n "$reg" ]] || reg=$(registry_read 2>/dev/null) || return 1
  [[ "$(jq -r --arg n "$name" '.agents[$n].memoryMode // ""' <<<"$reg" 2>/dev/null)" == "sheet" ]]
}

# Write $2 (a path to new content) over file $1 keeping its owner and mode;
# a missing file is created owned by the seat user.
_msheet_put() {
  local dst="$1" src="$2" user="$3"
  if [[ -e "$dst" ]]; then
    cat "$src" > "$dst"
  else
    install -m 0644 "$src" "$dst"
    chown "$user:$user" "$dst" 2>/dev/null || true
  fi
}

# One log line from a feedback atom, or nothing when it does not qualify:
# type feedback, names the owner, has a description. The owner's own words are
# appended when the body quotes him (*"..."* or «...»).
_msheet_atom_line() {
  local f="$1" owner desc quote
  owner="$(_msheet_owner)"
  grep -qiE '^[[:space:]]*type:[[:space:]]*"?feedback' "$f" 2>/dev/null || return 0
  grep -qi -- "$owner" "$f" 2>/dev/null || return 0
  desc=$(grep -m1 -E '^description:' "$f" | sed -E 's/^description:[[:space:]]*//; s/^"(.*)"$/\1/; s/^'"'"'(.*)'"'"'$/\1/')
  [[ -n "$desc" ]] || return 0
  quote=$(grep -oE '\*"[^"]{6,160}"\*|«[^»]{6,160}»' "$f" | head -n1 | sed -E 's/^\*"(.*)"\*$/\1/; s/^«(.*)»$/\1/')
  if [[ -n "$quote" ]]; then
    printf '%s He said: "%s"\n' "$desc" "$quote"
  else
    printf '%s\n' "$desc"
  fi
}

# Take every not-yet-seen feedback atom of the seat into the log, oldest first
# (by file time), so the newest correction is the last line. --mark-only records
# them as seen without logging (used when a seed sheet starts the log).
_msheet_ingest() {
  local name="$1" mode="${2:-log}" dir home f base line today
  dir="$(_msheet_dir)"; home="$(_msheet_home "$name")"
  touch "$dir/$name.seen" "$dir/$name.log"
  today=$(date -u +%F)
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    base=$(basename "$f")
    [[ "$base" == MEMORY.md ]] && continue
    grep -qxF -- "$base" "$dir/$name.seen" && continue
    echo "$base" >> "$dir/$name.seen"
    [[ "$mode" == mark ]] && continue
    line=$(_msheet_atom_line "$f")
    [[ -n "$line" ]] || continue
    grep -qF -- $'\t'"$line" "$dir/$name.log" && continue
    printf '%s\t%s\n' "$today" "$line" >> "$dir/$name.log"
  done < <(ls -1tr "$home"/.claude/projects/*/memory/*.md 2>/dev/null)
}

# The managed block: heading, one note, the newest <cap> entries newest first.
_msheet_render() {
  local name="$1" dir cap
  dir="$(_msheet_dir)"; cap="$(_msheet_cap)"
  printf '%s\n' "$_MSHEET_BEGIN"
  printf "## Your owner's corrections: read before every task\n"
  printf "Your stored memory is not loaded. Look a past fact up with \`5dive memory search\` only when a task needs one.\n"
  [[ -s "$dir/$name.log" ]] && tail -n "$cap" "$dir/$name.log" | tac | cut -f2- | sed 's/^/- /'
  printf '%s\n' "$_MSHEET_END"
}

# Replace (or append) the managed block in the seat's ~/.claude/CLAUDE.md.
# With $2 = remove, take it out instead.
_msheet_write_block() {
  local name="$1" what="${2:-write}" home md tmp user
  home="$(_msheet_home "$name")"; md="$home/.claude/CLAUDE.md"; user="agent-$name"
  [[ -d "$home/.claude" ]] || return 1
  tmp=$(mktemp)
  if [[ -f "$md" ]]; then
    awk -v b="$_MSHEET_BEGIN" -v e="$_MSHEET_END" '
      $0 == b { skip = 1; next }
      skip && $0 == e { skip = 0; next }
      !skip { print }' "$md" > "$tmp"
    # drop trailing blank lines left where the block was
    sed -i -e ':a' -e '/^\n*$/{$d;N;ba' -e '}' "$tmp"
  fi
  if [[ "$what" != remove ]]; then
    [[ -s "$tmp" ]] && printf '\n' >> "$tmp"
    _msheet_render "$name" >> "$tmp"
  fi
  _msheet_put "$md" "$tmp" "$user"
  rm -f "$tmp"
}

# autoMemoryEnabled in the seat's own settings.json: false | restore <prev>.
_msheet_set_automem() {
  local name="$1" want="$2" home sj tmp user
  home="$(_msheet_home "$name")"; sj="$home/.claude/settings.json"; user="agent-$name"
  tmp=$(mktemp)
  [[ -s "$sj" ]] || echo '{}' > "$tmp.in"
  [[ -s "$sj" ]] && cp "$sj" "$tmp.in"
  case "$want" in
    false)  jq '.autoMemoryEnabled = false' "$tmp.in" > "$tmp" ;;
    absent) jq 'del(.autoMemoryEnabled)' "$tmp.in" > "$tmp" ;;
    true)   jq '.autoMemoryEnabled = true' "$tmp.in" > "$tmp" ;;
  esac || { rm -f "$tmp" "$tmp.in"; return 1; }
  _msheet_put "$sj" "$tmp" "$user"
  rm -f "$tmp" "$tmp.in"
}

_msheet_usage() {
  cat <<'EOF'
5dive memory sheet — run a seat on a short sheet of its owner's corrections
instead of loading its whole stored memory (DIVE-11003; DIVE-10909 measured it).

  5dive memory sheet on <seat> [--seed=<file>]   # root. Stop loading its memory, add the sheet
  5dive memory sheet off <seat>                  # root. Back to full memory; the sheet is removed
  5dive memory sheet refresh <seat>|--all        # root. Take new corrections in, rewrite the sheet
  5dive memory sheet add <seat> "<correction>"   # root. Add one line (newest first on the sheet)
  5dive memory sheet show <seat>                 # print the sheet as the seat sees it
  5dive memory sheet ls                          # which seats run on a sheet

The memory files stay on disk. The sheet keeps the newest 28 corrections
(MEMORY_SHEET_CAP), so heading + note + lines = 30. New lines come from
feedback memories that name the owner (MEMORY_SHEET_OWNER) and from `add`.
--seed starts an empty log from a file, one correction per line (top line
shows first); the seat's existing memories are then skipped, not taken in.
The heartbeat refreshes every sheet seat each MEMORY_SHEET_EVERY_MIN (360).
A running seat picks the change up on its next restart.
EOF
}

_memory_sheet() {
  local sub="${1:-}"; shift 2>/dev/null || true
  local name="" seed="" all=0 text="" a
  for a in "$@"; do
    case "$a" in
      --seed=*) seed="${a#*=}" ;;
      --all)    all=1 ;;
      -h|--help) _msheet_usage; return 0 ;;
      *) if [[ -z "$name" ]]; then name="$a"; else text="$a"; fi ;;
    esac
  done
  case "$sub" in ""|-h|--help) _msheet_usage; return 0 ;; esac

  local dir reg
  dir="$(_msheet_dir)"
  if [[ "$sub" == ls ]]; then
    reg=$(registry_read) || fail "$E_GENERIC" "cannot read the agent registry"
    jq -r '.agents | to_entries[] | select(.value.memoryMode == "sheet") | .key' <<<"$reg"
    return 0
  fi
  if [[ "$sub" == refresh && $all -eq 1 ]]; then
    require_root
    reg=$(registry_read) || fail "$E_GENERIC" "cannot read the agent registry"
    local s n=0
    while IFS= read -r s; do
      [[ -n "$s" ]] || continue
      _msheet_ingest "$s" && _msheet_write_block "$s" && n=$((n+1))
    done < <(jq -r '.agents | to_entries[] | select(.value.memoryMode == "sheet") | .key' <<<"$reg")
    ok "refreshed $n sheet(s)." '{refreshed:$n}' --argjson n "$n"
    return 0
  fi

  [[ -n "$name" ]] || { _msheet_usage; fail "$E_USAGE" "memory sheet $sub: name the seat"; }
  [[ "$name" =~ ^[a-z][a-z0-9_-]{0,31}$ ]] || fail "$E_VALIDATION" "invalid seat name '$name'"

  if [[ "$sub" == show ]]; then
    [[ -r "$dir/$name.log" ]] || fail "$E_NOT_FOUND" "seat '$name' has no corrections sheet (run: sudo 5dive memory sheet on $name)"
    _msheet_render "$name" | sed '1d;$d'
    return 0
  fi

  require_root
  reg=$(registry_read) || fail "$E_GENERIC" "cannot read the agent registry"
  local type
  type=$(jq -r --arg n "$name" '.agents[$n].type // ""' <<<"$reg")
  [[ -n "$type" ]] || fail "$E_NOT_FOUND" "no agent named '$name'"
  [[ "$type" == claude ]] || fail "$E_VALIDATION" "agent '$name' is type $type; the corrections sheet works on Claude agents only"
  [[ -d "$(_msheet_home "$name")/.claude" ]] || fail "$E_NOT_FOUND" "agent '$name' has no ~/.claude yet (has it ever started?)"
  mkdir -p "$dir" && chmod 0755 "$dir"

  case "$sub" in
    on)
      if [[ ! -e "$dir/$name.prev-automem" ]]; then
        jq -r 'if has("autoMemoryEnabled") then (.autoMemoryEnabled|tostring) else "absent" end' \
          "$(_msheet_home "$name")/.claude/settings.json" 2>/dev/null > "$dir/$name.prev-automem" \
          || echo absent > "$dir/$name.prev-automem"
        [[ -s "$dir/$name.prev-automem" ]] || echo absent > "$dir/$name.prev-automem"
      fi
      if [[ -n "$seed" && ! -s "$dir/$name.log" ]]; then
        [[ -r "$seed" ]] || fail "$E_NOT_FOUND" "seed file '$seed' not readable"
        local today; today=$(date -u +%F)
        grep -vE '^[[:space:]]*(#|$)' "$seed" | tac | sed "s/^/${today}\t/" > "$dir/$name.log"
        _msheet_ingest "$name" mark
      else
        _msheet_ingest "$name"
      fi
      _msheet_set_automem "$name" false || fail "$E_GENERIC" "could not write autoMemoryEnabled into $name's settings.json"
      _msheet_write_block "$name" || fail "$E_GENERIC" "could not write the sheet into $name's CLAUDE.md"
      reg=$(jq --arg n "$name" '.agents[$n].memoryMode = "sheet"' <<<"$reg")
      echo "$reg" | registry_write
      chmod 0644 "$dir/$name".* 2>/dev/null || true
      ok "agent '$name' now runs on its corrections sheet ($(wc -l < "$dir/$name.log") logged, newest $(_msheet_cap) shown). It takes effect on its next restart." \
        '{name:$n, memoryMode:"sheet"}' --arg n "$name"
      ;;
    off)
      local prev; prev=$(cat "$dir/$name.prev-automem" 2>/dev/null || echo absent)
      case "$prev" in true|false|absent) ;; *) prev=absent ;; esac
      _msheet_set_automem "$name" "$prev" || fail "$E_GENERIC" "could not restore autoMemoryEnabled in $name's settings.json"
      _msheet_write_block "$name" remove || true
      rm -f "$dir/$name.prev-automem"
      reg=$(jq --arg n "$name" 'del(.agents[$n].memoryMode)' <<<"$reg")
      echo "$reg" | registry_write
      ok "agent '$name' is back on its full memory (the corrections log is kept). It takes effect on its next restart." \
        '{name:$n, memoryMode:"full"}' --arg n "$name"
      ;;
    refresh)
      _msheet_is_on "$name" "$reg" || fail "$E_VALIDATION" "agent '$name' is not on a corrections sheet"
      _msheet_ingest "$name"
      _msheet_write_block "$name"
      ok "sheet refreshed for '$name'." '{name:$n}' --arg n "$name"
      ;;
    add)
      [[ -n "$text" ]] || fail "$E_USAGE" "memory sheet add $name \"<correction>\""
      text=$(printf '%s' "$text" | tr '\n\t' '  ')
      if ! grep -qF -- $'\t'"$text" "$dir/$name.log" 2>/dev/null; then
        printf '%s\t%s\n' "$(date -u +%F)" "$text" >> "$dir/$name.log"
        chmod 0644 "$dir/$name.log"
      fi
      _msheet_is_on "$name" "$reg" && _msheet_write_block "$name"
      ok "added to '$name' corrections." '{name:$n}' --arg n "$name"
      ;;
    *) _msheet_usage; fail "$E_USAGE" "memory sheet: unknown subcommand: $sub" ;;
  esac
}
