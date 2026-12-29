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
# which takes each new feedback atom that the owner is positively credited with
# (his quoted words, or "he said/asked/ruled…"; see _MSHEET_AWK) as a new line;
# the consolidate pass writes those from finished transcripts. `add` takes a
# line from any other capture (marketing's preference dataset). Past the cap
# the oldest logged line drops; seed lines are pinned and never drop. The full
# history stays in the log.
#
# State, all under ${STATE_DIR}/corrections (root-owned, world-readable):
#   <seat>.seed        pinned lines from --seed, shown first, never evicted
#   <seat>.log         one entry per line: YYYY-MM-DD<TAB>text (oldest first)
#   <seat>.seen        atom file names already looked at (taken in or not)
#   <seat>.prev-automem  what autoMemoryEnabled was before `on` (restored by `off`)
#   <seat>.cap         the seat's own sheet size in lines, from `on --cap=N`
#                      (DIVE-11004: main's sheet is 40 lines, the default 30)
# `on` also copies each MEMORY.md of the seat to MEMORY.md.bak-sheet once,
# before it stops being loaded (DIVE-11004).
# The switch itself is the registry key .agents[<seat>].memoryMode = "sheet".

_MSHEET_BEGIN='<!-- 5dive:corrections-sheet:begin (written by `5dive memory sheet`; edits inside are replaced) -->'
_MSHEET_END='<!-- 5dive:corrections-sheet:end -->'
_MSHEET_CAP_DEFAULT=28   # entry lines; + heading + note = 30 lines in all

_msheet_dir()  { printf '%s\n' "${STATE_DIR:-/var/lib/5dive}/corrections"; }
_msheet_home() { printf '%s\n' "${AGENT_HOME_ROOT:-/home}/agent-$1"; }

# The seat's owner name for matching corrections. Defaults to this fleet's
# owner; a box sets MEMORY_SHEET_OWNER to its own.
_msheet_owner() { printf '%s\n' "${MEMORY_SHEET_OWNER:-lodar}"; }

_MSHEET_LINES_MAX=40     # DIVE-11004: `on --cap` takes 3..40 lines in all

# Entry lines shown for seat $1: its own `--cap` (lines in all, minus heading
# and note) when set, else MEMORY_SHEET_CAP, else 28.
_msheet_cap() {
  local name="${1:-}" v="" f
  if [[ -n "$name" ]]; then
    f="$(_msheet_dir)/$name.cap"
    [[ -r "$f" ]] && v=$(head -n1 "$f" 2>/dev/null)
    if [[ "$v" =~ ^[0-9]+$ ]] && (( v >= 3 && v <= _MSHEET_LINES_MAX )); then
      printf '%s\n' "$(( v - 2 ))"; return 0
    fi
  fi
  v="${MEMORY_SHEET_CAP:-$_MSHEET_CAP_DEFAULT}"
  [[ "$v" =~ ^[0-9]+$ ]] && (( v > 0 && v <= 28 )) || v="$_MSHEET_CAP_DEFAULT"
  printf '%s\n' "$v"
}

# Copy every MEMORY.md of the seat to MEMORY.md.bak-sheet, once (an existing
# backup is the pre-sheet one and is kept). Owner and mode come along.
_msheet_backup_index() {
  local home f
  home="$(_msheet_home "$1")"
  for f in "$home"/.claude/projects/*/memory/MEMORY.md; do
    [[ -f "$f" ]] || continue
    [[ -e "$f.bak-sheet" ]] || cp -p -- "$f" "$f.bak-sheet" || return 1
  done
  return 0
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

# The qualifier: one awk pass over every not-yet-seen atom (one process, not a
# fork per file: 5582 atoms took 31s that way). Reads the file list on stdin,
# oldest first; prints "<file name><TAB><sheet line>" for each atom that is the
# owner's correction, and appends EVERY new name to the seen file.
#
# An atom counts only on POSITIVE attribution to the owner, never because his
# name appears somewhere (iter-1 finding: repo slugs, token names and the git
# author line turned seat-ops notes into "corrections"). Before matching, each
# line loses its `code spans`, e-mail addresses, the "<owner> <...>" author
# line, and every word where the owner's name is glued to a path, token or
# identifier (<owner>/<repo>, GH_TOKEN_<OWNER>, <owner>-bot). What then
# qualifies, on one line:
#   - an explicit credit: "<owner> said/asked/wants/ruled/caught/…",
#     "<owner>'s words/rule/correction/…", "per <owner>", "<owner> (2026-…",
#     "<owner>, 2026-…", "<owner>, 11-19" / "<owner> 11-19)" / "<owner>'s 11-19 …"
#     (a date without the year, DIVE-11003 iter 3), "<owner> TG", "<owner>: " (not after when/if/once…:
#     a condition is not a credit);
#   - his quoted words: *"…"*, «…» or "…" right after such a credit (80
#     characters, same sentence), or opening the line after "<owner> …:".
#     "he said/replied …" + quote counts too, in an atom that names him.
#     A bare quote, or one after someone else's name, does not count.
# Never taken: a type other than feedback, no description, a description that
# opens with a row ident (a project log), an atom marked RETIRED/SUPERSEDED.
# The sheet line is the description, \" unescaped, plus his quote if any.
# shellcheck disable=SC1112,SC2016  # an awk program: ’ is matched on purpose
_MSHEET_AWK='
function clean(t,   o, t2, i, j, n, k, w, lw, p, pre, post, out) {
  o = OWN
  gsub(/`[^`]*`/, " ", t)
  gsub(/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]+/, " ", t)
  t2 = tolower(t)
  while ((i = index(t2, o " <")) > 0) {
    j = index(substr(t2, i), ">"); if (!j) break
    t = substr(t, 1, i - 1) " " substr(t, i + j); t2 = tolower(t)
  }
  n = split(t, w, /[ \t]+/)
  out = ""
  for (k = 1; k <= n; k++) {
    lw = tolower(w[k])
    p = index(lw, o)
    if (p) {
      pre = substr(lw, 1, p - 1); post = substr(lw, p + length(o))
      if (pre ~ /[a-z0-9_\/.@-]$/ || post ~ /^[a-z0-9_\/.@-]/) continue
    }
    out = out " " w[k]
  }
  return out
}
# Where on lc (lower case, cleaned) the owner is credited: the position just
# after the first credited mention, or 0. "When/if <owner> asks…" is a
# condition, not a credit; "from <owner>" is too loose to count.
function credit_at(lc,   p, off, pre, post) {
  off = 0
  while ((p = index(substr(lc, off + 1), OWN)) > 0) {
    p += off; off = p + length(OWN) - 1
    pre = substr(lc, 1, p - 1); post = substr(lc, p + length(OWN))
    if (pre ~ /(^|[^a-z])(when|whenever|if|once|unless|until|before|after|whether|in case) $/) continue
    # "<owner> asked for <a build>" is a request, not a correction.
    if (post ~ /^ asked for /) continue
    if (post ~ CRED || pre ~ /(^|[^a-z])per $/) return p + length(OWN)
    # "<owner>: …" heads his words; "tell <owner>: …" is a message to him.
    if (post ~ /^:/ && pre !~ /[a-z] $/) return p + length(OWN)
  }
  return 0
}
# His words on line t: a quote (*"…"*, «…», "…") that starts after a credited
# mention on that line, within 80 characters and with no sentence break; or,
# when the line before ended crediting him ("<owner> 2026-08-12:"), a quote
# that opens this line.
function quote_of(t, prevcred, he,   lc, at, r, q, s0) {
  lc = tolower(t); q = ""; s0 = ""
  at = credit_at(lc)
  if (!at && he && match(lc, /(^|[^a-z])he (said|says|replied|wrote|asked|answered|added|told [a-z]+|called it)[^a-z]/))
    at = RSTART + RLENGTH - 1
  if (at) {
    r = substr(t, at, 80)
    if (match(r, /\*"[^"]+"\*|«[^»]+»|"[^"]+"/) && substr(r, 1, RSTART) !~ /[.!?] /) s0 = substr(r, RSTART)
  } else if (prevcred && match(t, /^[ \t>*_-]*(\*"[^"]+"\*|«[^»]+»|"[^"]+")/)) {
    s0 = substr(t, RSTART, RLENGTH); sub(/^[ \t>_-]*/, "", s0); sub(/^\*\*"/, "*\"", s0)
  }
  if (s0 == "") return ""
  if (match(s0, /^\*"[^"]+"\*/))  q = substr(s0, 3, RLENGTH - 4)
  else if (match(s0, /^«[^»]+»/)) q = substr(s0, 1 + length("«"), RLENGTH - length("«") - length("»"))
  else if (match(s0, /^"[^"]+"/)) q = substr(s0, 2, RLENGTH - 2)
  if (length(q) < 6 || length(q) > 200) return ""
  return q
}
function unesc(t) { gsub(/\\\\/, "\001", t); gsub(/\\"/, "\"", t); gsub(/\001/, "\\", t); return t }
BEGIN {
  OWN = tolower(OWNER)
  verbs = "said|says|wrote|asked|wants|wanted|ruled|rules|corrected|caught|flagged|rejected|told|prefers|preferred|decided|insisted|pushed back|complained|objected|replied|killed|vetoed|banned|hates|dislikes|liked|demanded|instructed|critici[sz]ed|pointed out|warned|reminded|called it|overruled|reverted|nudged|clarified|stressed|repeated"
  nouns = "words|rule|correction|corrections|instruction|standing instruction|feedback|complaint|verdict|preference|order|reply"
  CRED = "^ (" verbs ")([^a-z]|$)" \
         "|^('\''s|’s) (" nouns ")([^a-z]|$)" \
         "|^,? \\(?(20[0-9][0-9]-|(0[1-9]|1[0-2])-[0-3][0-9]([^0-9]|$))" \
         "|^('\''s|’s) (0[1-9]|1[0-2])-[0-3][0-9] " \
         "|^ \\(?(tg|telegram|in chat)([^a-z]|$)"
  while ((getline l < SEEN) > 0) seen[l] = 1
  close(SEEN)
  while ((getline l < LOG) > 0) { sub(/^[^\t]*\t/, "", l); have[l] = 1 }
  while ((getline l < SEED) > 0) have[l] = 1
}
{
  f = $0; b = f; sub(/.*\//, "", b)
  if (b == "MEMORY.md" || b == "" || (b in seen)) next
  seen[b] = 1; print b >> SEEN
  fm = 0; isfb = 0; desc = ""; dead = 0; ok = 0; q = ""; ln = 0; nb = 0; split("", body)
  while ((getline l < f) > 0) {
    ln++
    if (ln == 1 && l == "---") { fm = 1; continue }
    if (fm) {
      if (l == "---") { fm = 0; continue }
      if (l ~ /^[ \t]*type:[ \t]*"?feedback/) isfb = 1
      if (l ~ /^description:/) { desc = l; sub(/^description:[ \t]*/, "", desc) }
      continue
    }
    if (l ~ /(^|[^A-Za-z])(RETIRED|SUPERSEDED)([^A-Za-z]|$)/) dead = 1
    c = clean(l); nb++; body[nb] = c
    if (credit_at(tolower(c))) ok = 1
  }
  # "he said …" is his only in an atom that names or credits him.
  he = ok || index(tolower(clean(desc)), OWN) > 0
  prevcred = 0
  for (k = 1; k <= nb && q == ""; k++) {
    c = body[k]; lc = tolower(c)
    qq = quote_of(c, prevcred, he); if (qq != "") { q = qq; ok = 1 }
    if (c !~ /^[ \t]*$/) { cr = credit_at(lc); prevcred = (cr && substr(lc, cr) ~ /^[^a-z]*$/) }
  }
  close(f)
  if (!isfb || dead || !ok) next
  if (desc ~ /^".*"$/) desc = substr(desc, 2, length(desc) - 2)
  else if (desc ~ /^\047.*\047$/) desc = substr(desc, 2, length(desc) - 2)
  desc = unesc(desc)
  if (desc == "" || desc ~ /^DIVE-[0-9]+/ || desc ~ /(^|[^A-Za-z])(RETIRED|SUPERSEDED)([^A-Za-z]|$)/) next
  q = unesc(q)
  line = desc
  if (q != "" && index(desc, q) == 0) line = desc " He said: \"" q "\""
  gsub(/[\t\r\n]/, " ", line)
  if (line in have) next
  have[line] = 1
  print b "\t" line
}'

# Take every not-yet-seen atom of the seat into the log, oldest first (by file
# time), so the newest correction is the last line. With $2 = mark the atoms
# are only recorded as seen (a seed sheet starts the log).
_msheet_ingest() {
  local name="$1" mode="${2:-log}" dir home today seen
  dir="$(_msheet_dir)"; home="$(_msheet_home "$name")"
  touch "$dir/$name.seen" "$dir/$name.log"
  today=$(date -u +%F)
  seen="$dir/$name.seen"
  if [[ "$mode" == mark ]]; then
    { cat "$seen"; find "$home"/.claude/projects/*/memory/ -maxdepth 1 -name '*.md' ! -name MEMORY.md -printf '%f\n' 2>/dev/null; } \
      | sort -u > "$seen.tmp" && cat "$seen.tmp" > "$seen"
    rm -f "$seen.tmp"
    return 0
  fi
  ls -1dtr "$home"/.claude/projects/*/memory/*.md 2>/dev/null \
    | awk -v OWNER="$(_msheet_owner)" -v SEEN="$seen" -v LOG="$dir/$name.log" -v SEED="$dir/$name.seed" "$_MSHEET_AWK" \
    | cut -f2- | sed "s/^/${today}\t/" >> "$dir/$name.log"
}

# The managed block: heading, one note, the pinned seed lines (never evicted,
# in seed order), then the newest logged lines newest first; <cap> in all.
_msheet_render() {
  local name="$1" dir cap nseed=0 room
  dir="$(_msheet_dir)"; cap="$(_msheet_cap "$name")"
  [[ -s "$dir/$name.seed" ]] && nseed=$(wc -l < "$dir/$name.seed")
  (( nseed > cap )) && nseed=$cap
  room=$(( cap - nseed ))
  printf '%s\n' "$_MSHEET_BEGIN"
  printf "## Your owner's corrections: read before every task\n"
  printf "Your stored memory is not loaded. Look a past fact up with \`5dive memory search\` only when a task needs one.\n"
  (( nseed )) && head -n "$nseed" "$dir/$name.seed" | sed 's/^/- /'
  (( room )) && [[ -s "$dir/$name.log" ]] && tail -n "$room" "$dir/$name.log" | tac | cut -f2- | sed 's/^/- /'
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

  5dive memory sheet on <seat> [--seed=<file>] [--cap=N]
                                                 # root. Stop loading its memory, add the sheet
  5dive memory sheet off <seat>                  # root. Back to full memory; the sheet is removed
  5dive memory sheet refresh <seat>|--all        # root. Take new corrections in, rewrite the sheet
  5dive memory sheet add <seat> "<correction>"   # root. Add one line (newest first on the sheet)
  5dive memory sheet show <seat>                 # print the sheet as the seat sees it
  5dive memory sheet ls                          # which seats run on a sheet

The memory files stay on disk; `on` first copies MEMORY.md to
MEMORY.md.bak-sheet. The sheet shows 28 corrections at most
(MEMORY_SHEET_CAP), so heading + note + lines = 30. --cap=N sets this
seat's sheet to N lines in all (3-40), kept until `off`. New lines come from
`add` and from feedback memories that credit the owner (MEMORY_SHEET_OWNER)
with the correction: his quoted words, or "he said / asked / ruled ...".
His name in a repo path, token name or commit author does not count.
--seed pins lines from a file, one correction per line (top line shows
first): they are never pushed off by new lines, which fill the rest. On a
new sheet the seat's existing memories are then skipped, not taken in.
The heartbeat refreshes every sheet seat each MEMORY_SHEET_EVERY_MIN (360).
A running seat picks the change up on its next restart.
EOF
}

_memory_sheet() {
  local sub="${1:-}"; shift 2>/dev/null || true
  local name="" seed="" all=0 text="" a cap=""
  for a in "$@"; do
    case "$a" in
      --seed=*) seed="${a#*=}" ;;
      --cap=*)  cap="${a#*=}" ;;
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
    [[ -r "$dir/$name.log" || -r "$dir/$name.seed" ]] || fail "$E_NOT_FOUND" "seat '$name' has no corrections sheet (run: sudo 5dive memory sheet on $name)"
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

  if [[ -n "$cap" ]]; then
    [[ "$sub" == on ]] || fail "$E_USAGE" "--cap goes with: memory sheet on $name --cap=N"
    [[ "$cap" =~ ^[0-9]+$ ]] && (( cap >= 3 && cap <= _MSHEET_LINES_MAX )) \
      || fail "$E_VALIDATION" "--cap is the sheet's lines in all: 3 to $_MSHEET_LINES_MAX"
  fi

  case "$sub" in
    on)
      _msheet_backup_index "$name" || fail "$E_GENERIC" "could not back up $name's MEMORY.md; nothing changed"
      [[ -n "$cap" ]] && printf '%s\n' "$cap" > "$dir/$name.cap"
      if [[ ! -e "$dir/$name.prev-automem" ]]; then
        jq -r 'if has("autoMemoryEnabled") then (.autoMemoryEnabled|tostring) else "absent" end' \
          "$(_msheet_home "$name")/.claude/settings.json" 2>/dev/null > "$dir/$name.prev-automem" \
          || echo absent > "$dir/$name.prev-automem"
        [[ -s "$dir/$name.prev-automem" ]] || echo absent > "$dir/$name.prev-automem"
      fi
      if [[ -n "$seed" ]]; then
        _own_rights_take seed "$seed" && [[ -r "$seed" ]] || fail "$E_NOT_FOUND" "seed file '$seed' not readable"
        # Pinned: seed lines are never evicted by new ones (they are what
        # DIVE-10909 measured); new corrections fill the rest of the cap.
        grep -vE '^[[:space:]]*(#|$)' "$seed" | tr '\t' ' ' > "$dir/$name.seed"
        [[ -s "$dir/$name.log" ]] || _msheet_ingest "$name" mark
      else
        _msheet_ingest "$name"
      fi
      _msheet_set_automem "$name" false || fail "$E_GENERIC" "could not write autoMemoryEnabled into $name's settings.json"
      _msheet_write_block "$name" || fail "$E_GENERIC" "could not write the sheet into $name's CLAUDE.md"
      reg=$(jq --arg n "$name" '.agents[$n].memoryMode = "sheet"' <<<"$reg")
      echo "$reg" | registry_write
      chmod 0644 "$dir/$name".* 2>/dev/null || true
      ok "agent '$name' now runs on its corrections sheet ($(wc -l < "$dir/$name.log") logged, newest $(_msheet_cap "$name") shown). It takes effect on its next restart." \
        '{name:$n, memoryMode:"sheet"}' --arg n "$name"
      ;;
    off)
      local prev; prev=$(cat "$dir/$name.prev-automem" 2>/dev/null || echo absent)
      case "$prev" in true|false|absent) ;; *) prev=absent ;; esac
      _msheet_set_automem "$name" "$prev" || fail "$E_GENERIC" "could not restore autoMemoryEnabled in $name's settings.json"
      _msheet_write_block "$name" remove || true
      rm -f "$dir/$name.prev-automem" "$dir/$name.cap"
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
