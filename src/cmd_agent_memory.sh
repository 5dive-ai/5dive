# -------- agent memory (DIVE-9578) --------
#
# «What {name} remembers»: what one agent has stored about its owner and the
# business, one plain line per fact, newest first, and a way to delete any line.
# The app's agent settings open it (my.5dive.ai); lodar filed it 2026-11-30.
#
#   5dive agent memory <name> [--json]               list, newest first
#   5dive agent memory <name> --forget=<id> [--json] delete that one fact
#   5dive agent memory <name> --search=<text> [--json] every fact that matches
#
# WHAT IS READ. Claude Code keeps one fact per file in
# ~/.claude/projects/<project>/memory/*.md, with a `description:` line in the
# frontmatter; every <project> is read, so a seat that worked in two folders
# shows both. The line shown is the description (or, with none, the first line
# of the body): the fact, never a file name or frontmatter. MEMORY.md and the
# index_*.md overflow files are indexes, not facts, and are never listed.
#
# THE ID is the first 16 hex of sha1("<project>/<file>"), so the app never sees
# a path and a forged id can only ever match a file that is already listed.
#
# FORGET removes the fact's file and every index line that points at it
# (MEMORY.md and index_*.md in that folder, by "(<file>)" link, or an entry
# starting `slug` or [[slug]], slug being the file stem or its name:). The
# agent loads its index at the start of every conversation and searches the
# files live (`5dive memory search` reads the files each time; there is no
# cache to go stale), so a deleted fact is gone from the next conversation.
# The running one is told too, in one line, so it stops using it now and does
# not write it back.
#
# SEARCH (DIVE-9859) runs over the WHOLE store, not the newest batch the list
# shows: at 1,000 facts the owner cannot scroll to the one to delete. A fact
# matches when its line (the full description, before the list's 240-character
# cut) holds every word of the search, in any order and any case (Unicode
# casefold, so it works in ru too). A word matches inside a longer word,
# so "pay" finds "pays" and "payment": one word shows every copy of a lesson
# saved several times in different words. Matches come newest first, at most
# the list's cap; `matched` is the full count. Only the shown line is searched,
# never the hidden body, so every result visibly holds what was typed.
#
# OTHER HARNESSES. Codex keeps its memory as a few long documents, not as one
# fact per file, and OpenClaw/Hermes have no store 5dive reads yet: those return
# supported:false with the harness name, and the app says the memory cannot be
# shown. Nothing is guessed.

AGENT_MEMORY_MAX_ITEMS=300

_am_home() { printf '%s/agent-%s' "${AGENT_HOME_ROOT:-/home}" "$1"; }

_am_type() {
  jq -r --arg n "$1" '.agents[$n].type // "claude"' "$REGISTRY" 2>/dev/null || printf 'claude\n'
}

# _am_scan <projects-root> [<search>] → JSON array of every fact, newest first:
# {id, text, at (unix), type, rel (project/file) and name (the frontmatter
# name:, which index lines may use instead of the file name); rel and name
# never leave the box}. With <search>, only the facts whose line holds every
# word of it (casefolded, before the 240-character cut).
_am_scan() {
  python3 -I - "$1" "${2:-}" <<'PY'
import hashlib, json, os, re, sys
root = sys.argv[1]
words = [w.casefold() for w in sys.argv[2].split()]
out = []
try:
    projects = sorted(os.listdir(root))
except OSError:
    projects = []
def clean(s):
    s = s.strip()
    if len(s) >= 2 and s[0] == s[-1] and s[0] in "\"'":
        s = s[1:-1]
    s = s.replace('\\"', '"')
    s = re.sub(r"\[\[([^\]]+)\]\]", r"\1", s)
    s = re.sub(r"[`*_]{1,3}", "", s)
    s = re.sub(r"\s+", " ", s).strip()
    return s
for p in projects:
    d = os.path.join(root, p, "memory")
    if not os.path.isdir(d) or os.path.islink(d):
        continue
    for f in os.listdir(d):
        if not f.endswith(".md") or f == "MEMORY.md" or f.startswith("index_") or f.startswith("."):
            continue
        path = os.path.join(d, f)
        if not os.path.isfile(path) or os.path.islink(path):
            continue
        try:
            with open(path, encoding="utf-8", errors="replace") as fh:
                raw = fh.read(65536)
            st = os.stat(path)
        except OSError:
            continue
        desc, typ, slug, body = "", "", "", raw
        if raw.startswith("---"):
            end = raw.find("\n---", 3)
            if end != -1:
                fm, body = raw[3:end], raw[end + 4:]
                m = re.search(r"^name:\s*(.+)$", fm, re.M)
                if m:
                    slug = m.group(1).strip().strip("\"'").strip()
                m = re.search(r"^description:\s*(.+)$", fm, re.M)
                if m:
                    desc = clean(m.group(1))
                m = re.search(r"^\s*type:\s*([A-Za-z_-]+)", fm, re.M)
                if m:
                    typ = m.group(1)
        if not desc:
            for line in body.splitlines():
                line = clean(line.lstrip("#>-* "))
                if line:
                    desc = line
                    break
        if not desc:
            continue
        if words:
            hay = desc.casefold()
            if not all(w in hay for w in words):
                continue
        if len(desc) > 240:
            desc = desc[:237].rstrip() + "…"
        rel = p + "/" + f
        out.append({"id": hashlib.sha1(rel.encode()).hexdigest()[:16], "text": desc,
                    "at": int(st.st_mtime), "type": typ, "rel": rel, "name": slug})
out.sort(key=lambda x: (-x["at"], x["id"]))
json.dump(out, sys.stdout)
PY
}

# _am_unindex <memory-dir> <file> [<name>] — drop every index line that points
# at <file>: a "(<file>)" link anywhere in the line, or an entry that starts
# with `<slug>` or [[<slug>]], where <slug> is the file stem or the fact's
# frontmatter name: (the router's newest-atoms lines use the name, and on a
# real seat about a third of facts have a name that is not the file stem).
# The slug forms only match at the start of a list entry, so another fact's
# line that merely mentions this one is kept.
_am_unindex() {
  python3 -I - "$1" "$2" "${3:-}" <<'PY'
import os, re, sys
d, f, name = sys.argv[1], sys.argv[2], sys.argv[3]
slugs = {f[:-3]}
if name:
    slugs.add(name)
alt = "|".join(re.escape(s) for s in sorted(slugs))
entry = re.compile(r"^\s*(?:[-*+]|\d+\.)\s+(?:`(?:" + alt + r")`|\[\[(?:" + alt + r")\]\])")
link = "(" + f + ")"
def points_here(l):
    return link in l or entry.match(l) is not None
for idx in os.listdir(d):
    if not (idx == "MEMORY.md" or (idx.startswith("index_") and idx.endswith(".md"))):
        continue
    p = os.path.join(d, idx)
    if os.path.islink(p) or not os.path.isfile(p):
        continue
    with open(p, encoding="utf-8", errors="surrogateescape") as fh:
        lines = fh.readlines()
    keep = [l for l in lines if not points_here(l)]
    if len(keep) != len(lines):
        st = os.stat(p)
        tmp = p + ".5dive-forget"
        with open(tmp, "w", encoding="utf-8", errors="surrogateescape") as fh:
            fh.writelines(keep)
        try:
            os.chown(tmp, st.st_uid, st.st_gid)
        except OSError:
            pass
        os.chmod(tmp, st.st_mode & 0o7777)
        os.replace(tmp, p)
PY
}

# Tell the running conversation, best-effort: the next one never sees the fact.
_am_tell_agent() {   # <name> <text>
  [[ -n "${FIVEDIVE_MEMORY_NO_NOTICE:-}" ]] && return 0
  declare -F cmd_send >/dev/null || return 0
  ( _5DIVE_SYSTEM_NOTICE=1 cmd_send "$1" --from="owner-app" \
      --message="Your owner deleted this from your memory in the app: «$2». Stop using it, and do not save it again unless they tell you it again." ) >/dev/null 2>&1 || true
}

cmd_agent_memory() {
  local name="" forget="" search="" searching=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --json) JSON_MODE=1 ;;
      --forget=*) forget="${1#--forget=}" ;;
      --search=*) search="${1#--search=}"; searching=1 ;;
      -h|--help)
        cat <<'HELP'
5dive agent memory <name> [--json]
    What the agent has stored about you and your business, one line per fact,
    newest first.
5dive agent memory <name> --forget=<id> [--json]
    Delete that one fact from the agent's memory; it stops using it.
5dive agent memory <name> --search=<text> [--json]
    Every fact in the agent's whole memory whose line holds every word of
    <text>, in any order and any case, newest first. Each comes with the id
    --forget takes.
HELP
        return 0 ;;
      -*) fail "$E_USAGE" "unknown flag: $1" ;;
      *) [[ -z "$name" ]] || fail "$E_USAGE" "one agent at a time: 5dive agent memory <name>"
         name="$1" ;;
    esac
    shift
  done
  [[ -n "$name" ]] || fail "$E_USAGE" "name the agent: 5dive agent memory <name> [--forget=<id>]"
  name="${name#agent-}"
  [[ "$name" =~ ^[a-z0-9][a-z0-9_-]{0,63}$ ]] || fail "$E_VALIDATION" "not an agent name: $name"
  [[ -z "$forget" || "$forget" =~ ^[0-9a-f]{16}$ ]] || fail "$E_VALIDATION" "--forget takes the 16-character id from the list"
  if (( searching )); then
    [[ -z "$forget" ]] || fail "$E_USAGE" "--search and --forget are separate: search first, then forget the id it gives"
    search=$(tr -s '[:space:]' ' ' <<<"$search"); search="${search# }"; search="${search% }"
    [[ -n "$search" ]] || fail "$E_VALIDATION" "--search needs a word to look for"
    # bytes, not characters, so the box's locale cannot change the answer: the
    # app sends at most 100 characters, and 100 of any alphabet fit in 400 bytes
    (( $(LC_ALL=C; printf '%s' "${#search}") <= 400 )) || fail "$E_VALIDATION" "--search is too long"
    [[ "$search" != *[[:cntrl:]]* ]] || fail "$E_VALIDATION" "--search takes one line of text"
  fi
  jq -e --arg n "$name" '.agents[$n] != null' "$REGISTRY" >/dev/null 2>&1 \
    || fail "$E_NOT_FOUND" "no agent named ${name} on this box"

  local type root
  type=$(_am_type "$name")
  root="$(_am_home "$name")/.claude/projects"
  if [[ "$type" != "claude" ]]; then
    [[ -z "$forget" ]] || fail "$E_VALIDATION" "${name} runs on ${type}; its memory cannot be changed from here yet"
    ok "${name} runs on ${type}; its memory cannot be shown here yet. Ask it in chat what it remembers." \
      '{agent:$a, harness:$h, supported:false, total:0, items:[]}' --arg a "$name" --arg h "$type"
    return 0
  fi

  local all
  all=$(_am_scan "$root") || all='[]'

  if (( searching )); then
    local hits total
    hits=$(_am_scan "$root" "$search") || hits='[]'
    total=$(jq length <<<"$all")
    if (( JSON_MODE )); then
      jq -c --arg a "$name" --arg q "$search" --argjson total "$total" --argjson max "$AGENT_MEMORY_MAX_ITEMS" \
        '{ok:true, data:{agent:$a, harness:"claude", supported:true, total:$total, query:$q,
          matched:length, items:(.[:$max] | map({id, text, at, type}))}}' <<<"$hits"
      return 0
    fi
    local m; m=$(jq length <<<"$hits")
    if (( m == 0 )); then
      echo "No notes in ${name}'s memory match \"${search}\" (${total} searched)."
      return 0
    fi
    echo "${m} of ${name}'s ${total} notes match \"${search}\" (newest first):"
    jq -r --argjson max "$AGENT_MEMORY_MAX_ITEMS" \
      '.[:$max][] | "  \(.id)  \(.at | strftime("%Y-%m-%d"))  \(.text)"' <<<"$hits"
    return 0
  fi

  if [[ -n "$forget" ]]; then
    local rel text slug
    rel=$(jq -r --arg i "$forget" 'map(select(.id == $i))[0].rel // empty' <<<"$all")
    [[ -n "$rel" ]] || fail "$E_NOT_FOUND" "${name} has no memory with that id (it may already be deleted)"
    text=$(jq -r --arg i "$forget" 'map(select(.id == $i))[0].text' <<<"$all")
    slug=$(jq -r --arg i "$forget" 'map(select(.id == $i))[0].name // ""' <<<"$all")
    local dir="$root/${rel%/*}/memory" file="${rel##*/}"
    rm -f -- "$dir/$file" || fail "$E_GENERIC" "could not delete it"
    [[ ! -e "$dir/$file" ]] || fail "$E_GENERIC" "could not delete it"
    _am_unindex "$dir" "$file" "$slug" || true
    _am_tell_agent "$name" "$text"
    ok "Deleted from ${name}'s memory: ${text}" \
      '{agent:$a, harness:"claude", forgot:$i, text:$t}' --arg a "$name" --arg i "$forget" --arg t "$text"
    return 0
  fi

  if (( JSON_MODE )); then
    jq -c --arg a "$name" --argjson max "$AGENT_MEMORY_MAX_ITEMS" \
      '{ok:true, data:{agent:$a, harness:"claude", supported:true, total:length,
        items:(.[:$max] | map({id, text, at, type}))}}' <<<"$all"
    return 0
  fi
  local n; n=$(jq length <<<"$all")
  if (( n == 0 )); then
    echo "${name} has not stored anything yet."
    return 0
  fi
  echo "What ${name} remembers (${n}, newest first):"
  jq -r --argjson max "$AGENT_MEMORY_MAX_ITEMS" \
    '.[:$max][] | "  \(.id)  \(.at | strftime("%Y-%m-%d"))  \(.text)"' <<<"$all"
}
