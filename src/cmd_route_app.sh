# ── DIVE-9814: one app as its own .gz — route export / import / inspect ──────
#
# An app .gz is an agent pack's app shape, alone (DIVE-9644/9720):
#
#   manifest.json  {"appFormat": 1,
#                   "apps": [ONE entry, the keys a pack's apps[] takes:
#                            name, title, icon, dir, start, port],
#                   "note": "<= 2 KB of markdown, optional",
#                   "files": {"apps/<name>/<path>": "<sha256>", ...}}
#   apps/<name>/   the app's files
#
#   route export <name> [-o <path>]   the app as <name>.app.tar.gz. Only what an
#        agent export can pack travels: a pack app (its unit gives the start
#        command) or a seat's static python http.server. Its data/ folder (the
#        owner's own data) never travels, nor node_modules/.git/venv. The secret
#        tripwire runs over the stage, so a .env refuses the export.
#   route import <file|https-url|slug> [--agent=<seat>] [--as=<name>]
#        installs it as an app OF that agent (default: the box's lead) through
#        the seat install path agent import uses (_pack_install_app): files
#        copied as the seat, unit 5dive-app@agent-<seat>.<name>, a private route
#        whose builder is that agent. A taken name is refused with a free one.
#   route inspect <file|https-url|slug>   read-only: what import would do.
#
# The note is what the looking-after agent must do for the app. Import appends
# it to that agent's instructions file inside a fenced section headed with the
# app's name; `route rm` takes the section out (agent rm removes the whole home).
# Export carries the section back out, so the note survives a second move.

ROUTE_APP_FORMAT=1
ROUTE_APP_NOTE_MAX=2048
ROUTE_APP_SKIP_TOP=(data)

_route_app_usage() {
  printf '%s\n' \
    "usage: sudo 5dive route export <name> [-o <path>] [--note-file=<file.md>] [--json]" \
    "       sudo 5dive route import <file|https-url|slug> [--agent=<seat>] [--as=<name>] [--json]" \
    "       5dive route inspect <file|https-url|slug> [--json]" \
    "" \
    "  export   writes <name>.app.tar.gz: the app's files (not data/, node_modules, .git)," \
    "           how it starts, its title and icon, and the note for the agent that runs it." \
    "  import   installs it as an app of --agent (default: the box's lead), private, in My apps." \
    "  inspect  shows what import would do, and installs nothing."
}

# Test seams: who looks after an imported app by default, and the agent's type.
_route_app_lead() { declare -F _task_resolve_planner >/dev/null 2>&1 && _task_resolve_planner 2>/dev/null; }
_route_app_seat_type() {
  local t; t=$(registry_read 2>/dev/null | jq -r --arg n "$1" '.agents[$n].type // empty' 2>/dev/null)
  printf '%s' "${t:-claude}"
}
_route_app_doc_path() {
  PERSONA_HOME_ROOT="$PACK_APP_HOME_ROOT" persona_target "$1" "$(_route_app_seat_type "$1")" 2>/dev/null
}

# _route_app_note_ok <text> — empty when the note can go into instructions, else why.
_route_app_note_why() {
  local t="$1"
  (( $(printf '%s' "$t" | wc -c) <= ROUTE_APP_NOTE_MAX )) || { echo "the note is over $ROUTE_APP_NOTE_MAX bytes"; return; }
  [[ "$t" != *5dive:app-note* ]] || { echo "the note may not contain '5dive:app-note'"; return; }
  [[ "$(printf '%s' "$t" | tr -d '\n\t' | LC_ALL=C tr -d '\040-\176\200-\377')" == "" ]] \
    || { echo "the note holds control characters"; return 0; }
  return 0
}

_route_app_fence() { printf '<!-- 5dive:app-note:%s:%s -->' "$1" "$2"; }

# _route_app_note_section <name> <title> <note> — the block import appends.
_route_app_note_section() {
  printf '\n%s\n## App: %s (%s)\n\n%s\n%s\n' "$(_route_app_fence "$1" begin)" "${2:-$1}" "$(_route_url "$1")" \
    "$3" "$(_route_app_fence "$1" end)"
}

# _route_app_doc_strip <name> — stdin minus that app's fenced section.
_route_app_doc_strip() {
  awk -v b="$(_route_app_fence "$1" begin)" -v e="$(_route_app_fence "$1" end)" '
    $0 == b { skip = 1; if (held) held = 0; next }
    skip && $0 == e { skip = 0; next }
    skip { next }
    { if (held) print ""; held = 0 }
    $0 == "" { held = 1; next }
    { print }
    END { if (held) print "" }'
}

# _route_app_note_read <seat> <name> — the note body of that app's section, or nothing.
_route_app_note_read() {
  local f; f=$(_route_app_doc_path "$1") || return 0
  _pack_as "$1" cat -- "$f" 2>/dev/null | awk -v b="$(_route_app_fence "$2" begin)" -v e="$(_route_app_fence "$2" end)" '
    $0 == b { inb = 1; hdr = 2; next }
    inb && $0 == e { exit }
    inb && hdr == 2 && /^## App: / { hdr = 1; next }
    inb && hdr == 1 && $0 == "" { hdr = 0; next }
    inb { hdr = 0; print }' || true
  return 0
}

# _route_app_doc_write <seat> <name> <section|""> — rewrite the seat's
# instructions without that app's section, then with <section> appended. The
# file is read and written AS the seat. 0 when written (or nothing to remove).
_route_app_doc_write() {
  local seat="$1" name="$2" section="$3" f tmp mode=644
  f=$(_route_app_doc_path "$seat") || return 1
  _pack_live_ok "$f" || return 1
  if ! _pack_as "$seat" test -f "$f" 2>/dev/null; then
    [[ -n "$section" ]] || return 0
    _pack_as "$seat" mkdir -p -- "$(dirname "$f")" 2>/dev/null || return 1
  else
    mode=--reference
    [[ -n "$section" ]] || _pack_as "$seat" grep -qxF "$(_route_app_fence "$name" begin)" -- "$f" 2>/dev/null || return 0
  fi
  tmp=$(mktemp) || return 1
  { _pack_as "$seat" cat -- "$f" 2>/dev/null | _route_app_doc_strip "$name"; printf '%s' "$section"; } >"$tmp"
  if [[ "$mode" == --reference ]]; then _pack_write_as "$seat" "$tmp" "$f" --reference
  else _pack_write_as "$seat" "$tmp" "$f" 644; fi
  local rc=$?
  rm -f "$tmp"
  return "$rc"
}

# route rm's root half calls this once the route is gone. Never fails it.
_route_app_note_remove() {
  local seat="$1" name="${2#/}"
  [[ -n "$seat" && "$seat" != root && "$seat" != claude ]] || return 0
  id -u "agent-$seat" >/dev/null 2>&1 || return 0
  _route_app_doc_write "$seat" "$name" "" || warn "could not take app '$name' out of ${seat}'s instructions; remove its 5dive:app-note section by hand"
  return 0
}

# ── reading an app .gz ───────────────────────────────────────────────────────

# _route_app_fetch_slug <slug> <stage> — an app from the marketplace's apps
# index (DIVE-9816 adds it): index.json .apps[] {slug, path}, each listing an
# unpacked app .gz whose manifest names every file. rc 1 = not listed.
_route_app_fetch_slug() {
  local slug="$1" stage="$2" base idx path p tmp
  base=$(_marketplace_base)
  idx=$(_marketplace_index 2>/dev/null) || return 1
  path=$(jq -r --arg s "$slug" '(.apps // [])[]? | select(.slug == $s) | .path // empty' <<<"$idx" 2>/dev/null | head -1)
  [[ -n "$path" ]] && _pack_app_relpath_ok "$path" || return 1
  _marketplace_get_required "$base/$path/manifest.json" "$stage/manifest.json" || return 2
  jq -e '.files | type == "object"' "$stage/manifest.json" >/dev/null 2>&1 || return 2
  # Captured first, read from a herestring: an early return out of a
  # `done < <(…)` loop SIGPIPEs its writer (epipe_corpus_guard C3).
  local files; files=$(jq -r '.files | keys[]' "$stage/manifest.json") || return 2
  while IFS= read -r p; do
    [[ -n "$p" ]] || continue
    [[ "$p" == apps/* ]] && _pack_app_relpath_ok "$(dirname "$p")" && [[ "$(basename "$p")" =~ ^[A-Za-z0-9_.][A-Za-z0-9._-]{0,127}$ && "$p" != *..* ]] || return 2
    mkdir -p "$stage/$(dirname "$p")" && _marketplace_get_required "$base/$path/$p" "$stage/$p" || return 2
  done <<<"$files"
  return 0
}

# _route_app_open <src> <stage> — unpack a file, an https link or a slug into
# <stage>. Fails (with the reason) when it cannot.
_route_app_open() {
  local src="$1" stage="$2" file="" tmp="" rc=0
  if [[ -f "$src" ]]; then
    _own_rights_take file "$src" || fail "$E_NOT_FOUND" "no app file $src that your account can read"
  elif [[ "$src" == https://* ]]; then
    tmp=$(_pack_fetch_url "$src") || fail "$E_GENERIC" "could not download the app from $(_pack_url_host "$src")"
    file="$tmp"
  elif [[ "$src" == *://* ]]; then
    fail "$E_USAGE" "only https links are fetched"
  elif [[ "$src" =~ ^[a-z0-9][a-z0-9_-]{0,63}$ ]]; then
    _route_app_fetch_slug "$src" "$stage" || rc=$?
    (( rc == 0 )) || fail "$E_NOT_FOUND" "$( (( rc == 1 )) && printf "no app '%s' in the marketplace" "$src" || printf "app '%s' could not be read from the marketplace" "$src")"
    return 0
  else
    fail "$E_NOT_FOUND" "no app file $src"
  fi
  _pack_safe_extract "$file" "$stage" || rc=$?
  [[ -n "$tmp" ]] && rm -f "$tmp"
  (( rc == 0 )) && return 0
  (( rc == 2 )) && fail "$E_VALIDATION" "app rejected: it holds unsafe members (a path outside it, or a link)"
  fail "$E_GENERIC" "could not read the app (expected a .app.tar.gz from route export)"
}

# _route_app_entry <stage> — check the stage's manifest; sets _RA_ENTRY to its
# one entry, with dir made explicit. Fails with the reason.
_route_app_entry() {
  local stage="$1" mf="$1/manifest.json" e why rel note
  _RA_ENTRY=""
  [[ -f "$mf" ]] && jq -e 'type == "object"' "$mf" >/dev/null 2>&1 || fail "$E_VALIDATION" "not an app: no manifest.json"
  jq -e --argjson f "$ROUTE_APP_FORMAT" '.appFormat == $f' "$mf" >/dev/null \
    || fail "$E_VALIDATION" "not an app .gz (appFormat $ROUTE_APP_FORMAT); an agent pack goes in with agent import"
  jq -e '(.apps | type == "array") and (.apps | length == 1) and (.apps[0] | type == "object")' "$mf" >/dev/null \
    || fail "$E_VALIDATION" "an app .gz carries exactly one app"
  e=$(jq -c '.apps[0]' "$mf")
  why=$(_pack_app_spec_why "$e"); [[ -z "$why" ]] || fail "$E_VALIDATION" "the app is not usable: $why"
  rel=$(jq -r '.dir // ("apps/" + .name) | tostring' <<<"$e"); rel="${rel%/}"
  [[ -d "$stage/$rel" && ! -L "$stage/$rel" ]] || fail "$E_VALIDATION" "the app has no folder $rel"
  if jq -e 'has("note")' "$mf" >/dev/null; then
    jq -e '.note | type == "string"' "$mf" >/dev/null || fail "$E_VALIDATION" "note: markdown text"
    note=$(jq -r '.note' "$mf")
    why=$(_route_app_note_why "$note"); [[ -z "$why" ]] || fail "$E_VALIDATION" "$why"
  fi
  _RA_ENTRY=$(jq -c --arg d "$rel" '. + {dir:$d}' <<<"$e")
}

# _route_app_free_name <name> — <name>, or the first <name>-N nobody uses.
_route_app_name_free() {
  local n="$1" seat="${2:-}" r rn rp rb
  _route_name_ok "$n" && [[ "$ROUTE_RESERVED_SUBS" != *" $n "* ]] || return 1
  r=$(_route_list_lines)
  while read -r rn rp rb; do [[ -n "$rn" && "${rn#/}" == "$n" ]] && return 1; done <<<"$r"
  if [[ -n "$seat" ]]; then
    [[ ! -e "$PACK_APP_HOME_ROOT/agent-$seat/apps/$n" && ! -e "$PACK_APP_UNIT_DIR/$(_pack_app_unit_name "$seat" "$n")" ]] || return 1
  fi
  return 0
}
_route_app_free_name() {
  local base="${1:0:28}" seat="${2:-}" i
  base="${base%-}"
  for (( i = 2; i < 100; i++ )); do
    _route_app_name_free "$base-$i" "$seat" && { printf '%s' "$base-$i"; return 0; }
  done
  return 1
}

# _route_app_plan <stage> <agent|""> <as|""> — sets _RA_PLAN: what import
# would do, as JSON. Fails only on an unusable app; a clash or a missing agent
# is in the plan.
_route_app_plan() {
  local stage="$1" agent="$2" as="$3" e name files bytes note agent_why="" clash=false suggest="" trip=true
  _route_app_entry "$stage"; e="$_RA_ENTRY"
  name=$(jq -r .name <<<"$e")
  [[ -n "$as" ]] && name="$as"
  if [[ -z "$agent" ]]; then
    agent=$(_route_app_lead) || agent=""
    [[ -n "$agent" ]] || agent_why="no lead on this box to look after it; pass --agent=<seat>"
  fi
  [[ -z "$agent" || -n "$agent_why" ]] || id -u "agent-$agent" >/dev/null 2>&1 || agent_why="no agent '$agent' on this box"
  if ! _route_app_name_free "$name" "$([[ -z "$agent_why" ]] && printf '%s' "$agent")"; then
    clash=true; suggest=$(_route_app_free_name "$name" "$([[ -z "$agent_why" ]] && printf '%s' "$agent")") || suggest=""
  fi
  files=$(find "$stage/$(jq -r .dir <<<"$e")" -type f | wc -l)
  bytes=$(find "$stage/$(jq -r .dir <<<"$e")" -type f -printf '%s\n' | awk '{s+=$1} END {print s+0}')
  note=$(jq -r '.note // ""' "$stage/manifest.json")
  _pack_secret_tripwire "$stage" 2>/dev/null || trip=false
  _RA_PLAN=$(jq -cn --argjson e "$e" --arg n "$name" --arg a "$agent" --arg aw "$agent_why" --argjson c "$clash" --arg s "$suggest" \
     --argjson f "$files" --argjson b "$bytes" --arg note "$note" --argjson t "$trip" --arg u "$(_route_url "$name")" \
    '{app:($e + {name:$n}), url:$u, agent:(if $a == "" then null else $a end), agent_problem:(if $aw == "" then null else $aw end),
      name_taken:$c, free_name:(if $s == "" then null else $s end), files:$f, bytes:$b,
      note:(if $note == "" then null else $note end), secrets_clean:$t, private:true}')
}

# _route_app_stage — a fresh private stage in _RA_STAGE, removed on any exit.
_route_app_stage() {
  _RA_STAGE=$(mktemp -d) || fail "$E_GENERIC" "could not make a stage"
  chmod 700 "$_RA_STAGE"
  declare -F push_exit_handler >/dev/null 2>&1 && push_exit_handler 'rm -rf "${_RA_STAGE:-/nonexistent}" 2>/dev/null'
  return 0
}

_route_app_parse() {
  _RA_SRC="" _RA_OUT="" _RA_AGENT="" _RA_AS="" _RA_NOTE=""
  local a sub="$1"; shift
  while (( $# )); do
    a="$1"
    case "$a" in
      --json) JSON_MODE=1 ;;
      -o) [[ "$sub" == export ]] || fail "$E_USAGE" "-o is for route export"; shift; [[ $# -gt 0 ]] || fail "$E_USAGE" "-o needs a path"; _RA_OUT="$1" ;;
      --out=*) [[ "$sub" == export ]] || fail "$E_USAGE" "--out is for route export"; _RA_OUT="${a#*=}" ;;
      --note-file=*) [[ "$sub" == export ]] || fail "$E_USAGE" "--note-file is for route export"; _RA_NOTE="${a#*=}" ;;
      --agent=*) [[ "$sub" != export ]] || fail "$E_USAGE" "--agent is for route import"; _RA_AGENT="${a#*=}"; _RA_AGENT="${_RA_AGENT#agent-}" ;;
      --as=*) [[ "$sub" != export ]] || fail "$E_USAGE" "--as is for route import"; _RA_AS="${a#*=}"
              _route_name_ok "$_RA_AS" || fail "$E_USAGE" "--as: lowercase letters, digits and dashes, up to 32" ;;
      -h|--help) _route_app_usage; exit 0 ;;
      -*) fail "$E_USAGE" "unknown flag: $a" ;;
      *) [[ -z "$_RA_SRC" ]] || fail "$E_USAGE" "one app at a time"; _RA_SRC="$a" ;;
    esac
    shift
  done
  [[ -n "$_RA_SRC" ]] || { _route_app_usage >&2; fail "$E_USAGE" "route $sub needs $([[ "$sub" == export ]] && echo "an app's name (route ls lists them)" || echo "an app file, an https link or a marketplace name")"; }
  [[ -z "$_RA_AGENT" ]] || [[ "$_RA_AGENT" =~ ^[a-z0-9][a-z0-9_-]{0,31}$ ]] || fail "$E_USAGE" "--agent: an agent's name"
}

# ── route export ─────────────────────────────────────────────────────────────
cmd_route_export() {
  _route_app_parse export "$@"
  require_root
  local name="${_RA_SRC#/}" n p by seat="" rname="" lines
  _route_name_ok "$name" || fail "$E_USAGE" "route export <name>: an app's name (route ls lists them)"
  lines=$(_route_list_lines)
  while read -r n p by; do [[ -n "$n" && "${n#/}" == "$name" ]] && { seat="$by"; rname="$n"; }; done <<<"$lines"
  [[ -n "$seat" ]] || fail "$E_NOT_FOUND" "no app '$name' (route ls lists them)"
  [[ "$seat" != root && "$seat" != claude ]] && id -u "agent-$seat" >/dev/null 2>&1 \
    || fail "$E_VALIDATION" "app '$name' is not an agent's app (built by $seat); only an agent's app is exported"
  local note=""
  if [[ -n "$_RA_NOTE" ]]; then
    [[ -f "$_RA_NOTE" ]] || fail "$E_NOT_FOUND" "no note file $_RA_NOTE"
    note=$(_own_rights_cat "$_RA_NOTE") || fail "$E_NOT_FOUND" "no note file $_RA_NOTE that your account can read"
  else
    note=$(_route_app_note_read "$seat" "$name")
  fi
  local why; why=$(_route_app_note_why "$note"); [[ -z "$why" ]] || fail "$E_VALIDATION" "$why"

  local stage err apps out
  stage=$(mktemp -d) || fail "$E_GENERIC" "could not make a stage"
  err=$(mktemp) || { rm -rf "$stage"; fail "$E_GENERIC" "could not make a stage"; }
  apps=$(_pack_export_apps "$seat" "$stage" "$rname" "${ROUTE_APP_SKIP_TOP[@]}" 2>"$err") || apps='[]'
  if ! jq -e 'length == 1' <<<"$apps" >/dev/null 2>&1; then
    why=$(sed -n "s/^.*app '$name' not packed: //p" "$err" | tail -1)
    rm -rf "$stage" "$err"
    fail "$E_VALIDATION" "app '$name' cannot be exported: ${why:-nothing of it could be packed}"
  fi
  grep -v "^.*apps added " "$err" >&2 || true
  rm -f "$err"
  jq -n --argjson f "$ROUTE_APP_FORMAT" --argjson a "$apps" --arg note "$note" --arg by "$seat" \
    '{appFormat:$f, apps:$a} + (if $note == "" then {} else {note:$note} end)
     + {created_at:(now | todate), source_harness:"5dive"}' >"$stage/manifest.json"
  local fm; fm=$(mktemp)
  if ! _pack_files_sha_map "$stage" >"$fm" || ! jq --slurpfile files "$fm" '. + {files:$files[0]}' "$stage/manifest.json" >"$stage/m.$$"; then
    rm -rf "$stage" "$fm"; fail "$E_GENERIC" "could not write the app's manifest"
  fi
  mv "$stage/m.$$" "$stage/manifest.json"; rm -f "$fm"
  if ! _pack_secret_tripwire "$stage"; then
    rm -rf "$stage"
    fail "$E_GENERIC" "refusing to export: a file of the app looks like it holds a secret (file:line above). Move it out of the app's folder (keep secrets in data/ or outside the app). Nothing written."
  fi
  out="${_RA_OUT:-$PWD/$name.app.tar.gz}"
  [[ -d "$out" ]] && out="${out%/}/$name.app.tar.gz"
  local made="$stage/.app.tar.gz"
  if ! tar -czf "$made" -C "$stage" manifest.json apps 2>/dev/null || ! _own_rights_write "$out" 022 644 <"$made"; then
    rm -rf "$stage"; fail "$E_GENERIC" "could not write $out (it is written with your own access)"
  fi
  local files bytes
  files=$(jq '.files | length' "$stage/manifest.json"); bytes=$(stat -c %s "$made")
  rm -rf "$stage"
  ok "app '$name' exported: $out ($files file(s), $(_pack_app_human_size "$bytes")$([[ -n "$note" ]] && printf ', with its note'); data/ left out). Install it: sudo 5dive route import $out" \
    '{name:$n, path:$o, files:$f, bytes:$b, by:$by, note:($note != ""), entry:$e}' \
    --arg n "$name" --arg o "$out" --argjson f "$files" --argjson b "$bytes" --arg by "$seat" --arg note "$note" --argjson e "$(jq -c '.[0]' <<<"$apps")"
}

# ── route inspect ────────────────────────────────────────────────────────────
cmd_route_inspect() {
  _route_app_parse inspect "$@"
  local plan
  _route_app_stage
  _route_app_open "$_RA_SRC" "$_RA_STAGE"
  _route_app_plan "$_RA_STAGE" "$_RA_AGENT" "$_RA_AS"; plan="$_RA_PLAN"
  rm -rf "$_RA_STAGE"
  if (( ${JSON_MODE:-0} )); then
    ok "" '{plan:$p}' --argjson p "$plan"
    return 0
  fi
  jq -r '
    "App \(.app.name)\(if .app.title then " — " + .app.title else "" end)",
    "  runs:      \(if .app.start then .app.start + "   (as the agent that looks after it)" else "its files, served as a static site" end)",
    "  files:     \(.files)",
    "  opens at:  \(.url)  (private: only you, from My apps)",
    "  looked after by: \(.agent // "?")\(if .agent_problem then "  — " + .agent_problem else "" end)",
    (if .name_taken then "  name taken on this box\(if .free_name then "; import it --as=" + .free_name else "" end)" else empty end),
    (if .secrets_clean then empty else "  REFUSED: a file looks like it holds a secret (route import will not install it)" end),
    (if .note then "  note added to the agent'"'"'s instructions:\n" + (.note | split("\n") | map("    | " + .) | join("\n")) else "  no note for the agent" end)
  ' <<<"$plan"
  echo "  install with: sudo 5dive route import $_RA_SRC$([[ -n "$_RA_AGENT" ]] && printf ' --agent=%s' "$_RA_AGENT")$([[ -n "$_RA_AS" ]] && printf ' --as=%s' "$_RA_AS")"
}

# ── route import ─────────────────────────────────────────────────────────────
cmd_route_import() {
  _route_app_parse import "$@"
  require_root
  local stage plan e agent name title note r
  _route_app_stage; stage="$_RA_STAGE"
  _route_app_open "$_RA_SRC" "$stage"
  _route_app_plan "$stage" "$_RA_AGENT" "$_RA_AS"; plan="$_RA_PLAN"
  _rai_fail() { fail "$@"; }
  agent=$(jq -r '.agent // ""' <<<"$plan"); name=$(jq -r .app.name <<<"$plan")
  [[ "$(jq -r '.agent_problem // ""' <<<"$plan")" == "" ]] || _rai_fail "$E_NOT_FOUND" "$(jq -r .agent_problem <<<"$plan")"
  if jq -e .name_taken <<<"$plan" >/dev/null; then
    local s; s=$(jq -r '.free_name // ""' <<<"$plan")
    _rai_fail "$E_CONFLICT" "an app named '$name' is already on this box$([[ -n "$s" ]] && printf '; import it under another name: --as=%s' "$s")"
  fi
  if ! _pack_secret_tripwire "$stage"; then
    _rai_fail "$E_VALIDATION" "refusing to install: a file of the app looks like it holds a secret (file:line above)"
  fi
  _pack_bundle_verify "$stage"
  e=$(jq -c .app <<<"$plan"); title=$(jq -r '.title // ""' <<<"$e")
  note=$(jq -r '.note // ""' <<<"$plan")
  r=$(_pack_install_app "$agent" "$stage" "$e")
  rm -rf "$stage"
  if ! jq -e '.routed == true' <<<"$r" >/dev/null 2>&1; then
    fail "$E_GENERIC" "app '$name' did not reach My apps: $(jq -r '.why // "unknown"' <<<"$r")"
  fi
  local noted=false
  if [[ -n "$note" ]]; then
    if _route_app_doc_write "$agent" "$name" "$(_route_app_note_section "$name" "$title" "$note")"; then noted=true
    else warn "could not add the app's note to ${agent}'s instructions; tell $agent what it says: 5dive route inspect"; fi
  fi
  declare -F audit_log >/dev/null 2>&1 && audit_log "route import" ok 0 -- "by=$agent" "$name"
  ok "app '$name' installed for $agent, private in My apps: $(jq -r .url <<<"$r")$([[ "$noted" == true ]] && printf '; its note is in %s'"'"'s instructions' "$agent")" \
    '{name:$n, agent:$a, url:$u, port:$p, private:true, note_added:$nt}' \
    --arg n "$name" --arg a "$agent" --arg u "$(jq -r .url <<<"$r")" --argjson p "$(jq .port <<<"$r")" --argjson nt "$noted"
}
