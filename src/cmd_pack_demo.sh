# shellcheck shell=bash
# DIVE-9724: a pack's demo page — demo/ holds demo.json plus the short video and the
# pictures it names (schema: DEMO.md in 5dive-ai/5dive-marketplace). The 5dive app
# shows it as «See it work» on the pack's listing.
#
# `agent import` keeps a pack's demo/ with the agent, at ~/.claude/demo/, and
# `agent export` puts it back into the pack. So an author who packs their own agent
# keeps its demo through export and import, and through every re-export after.
# A team's demo belongs to the team (teams/demos/<slug>/ in the registry), never to
# a member's pack, so nothing here touches teams.

PACK_DEMO_MAX_FILES=12
PACK_DEMO_MAX_BYTES=$((12 * 1024 * 1024))

# _pack_demo_copy <src-dir> <dest-dir>
# Copy a demo folder. demo.json must be a JSON object; only regular files with plain
# names travel (never a link, a subfolder or a dot file), at most PACK_DEMO_MAX_FILES
# files and PACK_DEMO_MAX_BYTES bytes in all. The pack is third-party input on
# import, so a refusal removes whatever was copied.
# Returns 0 copied, 1 nothing to copy (no demo/, or no demo.json), 2 refused.
_pack_demo_copy() {
  local src="$1" dest="$2" f name n=0 bytes=0 sz
  [[ -d "$src" && ! -L "$src" ]] || return 1
  [[ -f "$src/demo.json" && ! -L "$src/demo.json" ]] || return 1
  jq -e 'type == "object"' "$src/demo.json" >/dev/null 2>&1 || return 2
  rm -rf "$dest"
  mkdir -p "$dest" || return 2
  for f in "$src"/*; do
    name="${f##*/}"
    [[ -f "$f" && ! -L "$f" ]] || continue
    [[ "$name" =~ ^[a-z0-9][a-z0-9._-]{0,63}$ ]] || continue
    sz=$(stat -c%s "$f" 2>/dev/null) || sz=0
    n=$((n + 1)); bytes=$((bytes + sz))
    if (( n > PACK_DEMO_MAX_FILES || bytes > PACK_DEMO_MAX_BYTES )); then
      rm -rf "$dest"
      return 2
    fi
    cp "$f" "$dest/$name" || { rm -rf "$dest"; return 2; }
  done
  return 0
}

# _pack_demo_export <cdir> <stage> — export side: ~/.claude/demo → <pack>/demo.
_pack_demo_export() {
  local rc=0
  _pack_demo_copy "$1/demo" "$2/demo" || rc=$?
  (( rc == 2 )) && warn "left the demo page out of the pack: $1/demo has a demo.json that is not JSON, or is over ${PACK_DEMO_MAX_FILES} files / $((PACK_DEMO_MAX_BYTES / 1024 / 1024)) MB"
  return 0
}

# _pack_demo_import <stage> <cdir> <seat-user> — import side: <pack>/demo → ~/.claude/demo,
# owned by the seat. A pack with no demo leaves an existing one alone.
_pack_demo_import() {
  local stage="$1" cdir="$2" user="$3" rc=0
  [[ -d "$stage/demo" ]] || return 0
  _pack_demo_copy "$stage/demo" "$cdir/demo" || rc=$?
  case "$rc" in
    0)
      chown -R "$user:$user" "$cdir/demo" 2>/dev/null || true
      chmod -R u=rwX,go=rX "$cdir/demo" 2>/dev/null || true
      ;;
    2) warn "the pack's demo page was not kept: its demo.json is not JSON, or it is over ${PACK_DEMO_MAX_FILES} files / $((PACK_DEMO_MAX_BYTES / 1024 / 1024)) MB" ;;
  esac
  return 0
}
