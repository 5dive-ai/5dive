
# -------- 5dive agent export / import — portable agent packs (DIVE-39) -----
#
# A pack is a versioned tarball capturing an agent's portable IDENTITY so it can
# be shared cross-user / published (unlike `agent clone`, which is a same-host
# full-fidelity copy — DIVE-331). Two flavours, user's choice at export:
#   - config pack (default)      : manifest + per-agent CLAUDE.md + skill refs +
#                                  a sanitized settings subset + optional template/
#   - with-memory pack (--with-memory): the above PLUS the agent's persona memory,
#                                  but ONLY through the opt-in + redaction + a
#                                  MANDATORY human review gate (never auto-publish).
#
# SECURITY: a pack NEVER carries secrets. Hard-excluded: channel tokens, API
# keys, SSH keys, .credentials.json, sessions/history/transcripts, caches. We
# build the manifest from a sanitized view of the registry + settings, and copy
# only an allowlist of files — never a blanket dir.
#
# Reuses the Claude Code plugin/skill spec for skills (we record source refs and
# re-add on import) rather than inventing a format.

PACK_FORMAT_VERSION=1
# DIVE-6202: a --format=pack export IS an OpenAgent agent bundle (openagent
# SPEC.md, "Agent bundle"): the same manifest.json also carries bundle_version,
# openagent, source_harness, created_at, persona and a sha256 per member, and
# skill BODIES travel under skills/<id>/. `openagent import` reads it; an
# `openagent export` reads back in here. 5dive's own keys stay on top.
OPENAGENT_BUNDLE_VERSION=1
OPENAGENT_BUNDLE_SPEC="0.51.0"

# -------- character-pack git registry (DIVE-473/509) -----------------------
# The marketplace is a curated GitHub repo (<org>/5dive-marketplace) that the CLI
# reads directly — no api.5dive.com dependency, same pattern as <org>/skills.
# A bare slug to `agent import` resolves here; `agent marketplace ls` browses it.

# One definition of the registry repo lives in src/lib/marketplace.sh (FIVE_MARKETPLACE_REPO).
_marketplace_base() { _marketplace_raw_base; }

# DIVE-644: opt-in import telemetry (the ONLY api.5dive.com touchpoint on the
# pack path, and only when the user passes `agent import <slug> --report-import`;
# default OFF, so the marketplace stays a zero-backend git registry by default).
# We POST just the slug to an increment-only, ZERO-PII counter so the OpenAgent
# gallery can rank "Most-imported". Best-effort: short timeout, all errors
# swallowed — a down/blocked endpoint must never affect the import outcome.
_oa_api_base() { echo "${FIVE_API_BASE:-https://api.5dive.com}"; }
_report_import() {
  local slug="$1"
  [[ "$slug" =~ ^[a-z0-9][a-z0-9._-]{0,63}$ ]] || return 1
  curl -fsS --max-time 5 -X POST "$(_oa_api_base)/openagent/imports" \
    -H "Content-Type: application/json" \
    -d "{\"slug\":\"$slug\"}" >/dev/null 2>&1
}

# Fetch one required marketplace object while preserving the failure class.
# Returns: 0=2xx, 1=HTTP 404, 2=other HTTP non-2xx, 3=timeout, 4=transport.
_marketplace_get_required() {
  local url="$1" out="$2" http rc
  if http=$(curl -sSL --max-time 20 -o "$out" -w '%{http_code}' "$url" 2>/dev/null); then
    case "$http" in
      2??) return 0 ;;
      404) return 1 ;;
      *)   return 2 ;;
    esac
  else
    rc=$?
    (( rc == 28 )) && return 3
    return 4
  fi
}

_marketplace_index() {
  local tmp rc
  tmp=$(mktemp)
  if _marketplace_get_required "$(_marketplace_base)/index.json" "$tmp"; then
    cat "$tmp"
    rm -f "$tmp"
    return 0
  else
    rc=$?
    rm -f "$tmp"
    return "$rc"
  fi
}

# DIVE-5162: the member a registry pack carries its persona.yaml as (5dive-api
# partner-registry.ts REGISTRY_PERSONA builds the same member for a partner pack).
REGISTRY_PERSONA="registry-persona.yaml"

# _pack_install_registry_persona <stage> <cdir> <owner> [group] — install a registry
# pack's persona as <cdir>/persona.yaml, the file the voice engine reads the
# agent's own voice from. Only when the pack carries no persona.yaml of its own
# (that one is installed by cmd_import itself) and the persona names no signing
# key. 0 = installed, 1 = nothing to install, 2 = refused.
_pack_install_registry_persona() {
  local stage="$1" cdir="$2" owner="$3" group="${4:-$3}" src="$1/$REGISTRY_PERSONA"
  [[ -f "$src" && ! -f "$stage/persona.yaml" ]] || return 1
  grep -qF "signing_key" "$src" && return 2
  install -o "$owner" -g "$group" -m 644 "$src" "$cdir/persona.yaml" 2>/dev/null || return 2
}

# Resolve registry pack <slug> → a local .tar.gz (same shape `agent export` writes,
# so cmd_import's existing flow is unchanged). Echoes the path. The return value
# deliberately preserves WHICH registry step failed so callers never turn a
# transient fetch failure into the much stronger claim that the slug does not exist:
#   1 = the fetched, valid index has no such slug
#   2/3/4/5 = index HTTP 404 / other non-2xx / timeout / transport
#   6 = the fetched index is malformed
#   7/8/9/10 = manifest HTTP 404 / other non-2xx / timeout / transport
#   11 = the fetched files could not be assembled locally
_marketplace_fetch_pack() {
  local slug="$1" base idx entry path rc
  base=$(_marketplace_base)
  if idx=$(_marketplace_index); then
    :
  else
    rc=$?
    case "$rc" in
      1) return 2 ;;
      2) return 3 ;;
      3) return 4 ;;
      *) return 5 ;;
    esac
  fi
  jq -e '.packs | type == "array"' >/dev/null 2>&1 <<<"$idx" || return 6
  entry=$(jq -e --arg s "$slug" '.packs[] | select(.slug==$s)' <<<"$idx" 2>/dev/null) || return 1
  path=$(jq -r '.path // empty' <<<"$entry"); [[ -n "$path" ]] || return 6
  local dl; dl=$(mktemp -d)
  if _marketplace_get_required "$base/$path/manifest.json" "$dl/manifest.json"; then
    :
  else
    rc=$?
    rm -rf "$dl"
    case "$rc" in
      1) return 7 ;;
      2) return 8 ;;
      3) return 9 ;;
      *) return 10 ;;
    esac
  fi
  local f
  for f in CLAUDE.md card.md avatar.png; do
    curl -fsSL --max-time 20 "$base/$path/$f" -o "$dl/$f" 2>/dev/null || true
  done
  # DIVE-5162: the character's persona, for its voice (voice.audio). Carried as
  # REGISTRY_PERSONA, never as persona.yaml: that name makes cmd_import re-render
  # the agent from the persona, and a registry agent is rendered from the pack's
  # own CLAUDE.md, as it always was. One naming a signing key is dropped here.
  if curl -fsSL --max-time 20 "$base/$path/persona.yaml" -o "$dl/$REGISTRY_PERSONA" 2>/dev/null; then
    grep -qF "signing_key" "$dl/$REGISTRY_PERSONA" && rm -f "$dl/$REGISTRY_PERSONA"
  else
    rm -f "$dl/$REGISTRY_PERSONA"
  fi
  # Bundled skill bodies (manifest.skills[] names → skills/<id>/SKILL.md), so a
  # pack imports self-contained even if a skill isn't in a published repo.
  # DIVE-11179: what the registry has and this fetch could not bring is written to
  # $PACK_GAPS_FILE in the pack, never swallowed: an update then changes nothing,
  # and a hire names it.
  local id tree="" prc
  while IFS= read -r id; do
    [[ -z "$id" ]] && continue
    id="${id##*#}"; id="${id##*/}"
    # DIVE-2370: this WAS a bare `[[ "$id" =~ ^[A-Za-z0-9._-]+$ ]]` — the same character
    # class DIVE-2338 proved insufficient, because it accepts "." and ".." and the caller
    # supplies the separator. It matters here and not only cosmetically: `mkdir -p
    # "$dl/skills/.."` resolves to $dl itself and the mv then plants $dl/SKILL.md, which is
    # exactly the file the import step at _install_bundled_skill probes for. Refusing the id
    # here breaks the chain at its first link.
    valid_skill_id "$id" || continue
    skill_target_within "$dl/skills" "$id" || continue
    prc=0; _marketplace_get_required "$base/$path/skills/$id/SKILL.md" "$dl/.probe" || prc=$?
    if (( prc == 0 )); then
      mkdir -p "$dl/skills/$id"; mv "$dl/.probe" "$dl/skills/$id/SKILL.md"
      # DIVE-6796: the rest of the skill — scripts, references/, evals/. Only
      # SKILL.md used to travel, so mail/mail.py never reached an agent.
      [[ -n "$tree" ]] || tree=$(_marketplace_tree) || tree="-"
      if [[ "$tree" == "-" ]]; then
        printf 'list %s\n' "$id" >>"$dl/$PACK_GAPS_FILE"
      else
        _marketplace_fetch_skill_files "$base" "$path" "$id" "$dl/skills/$id" <<<"$tree" \
          || printf 'fetch %s\n' "$id" >>"$dl/$PACK_GAPS_FILE"
      fi
    elif (( prc != 1 )); then   # 1 = HTTP 404: a skill the pack names but does not bundle
      printf 'fetch %s\n' "$id" >>"$dl/$PACK_GAPS_FILE"
    fi
  done < <(jq -r '.skills[]? // empty' "$dl/manifest.json" 2>/dev/null)
  rm -f "$dl/.probe"
  # DIVE-9644: an app's folder (apps[].dir, default apps/<name>) rides the same tree listing.
  local app_dir app_dirs
  app_dirs=$(jq -r '(.apps // []) | if type == "array" then .[:3][] else empty end | objects
                  | (.dir // ("apps/" + (.name // "" | tostring))) | tostring | sub("/+$"; "")' "$dl/manifest.json" 2>/dev/null) || app_dirs=""
  while IFS= read -r app_dir; do
    [[ -n "$app_dir" ]] || continue
    _pack_app_relpath_ok "$app_dir" || continue
    [[ -n "$tree" ]] || tree=$(_marketplace_tree) || tree="-"
    if [[ "$tree" == "-" ]]; then
      printf 'list %s\n' "$app_dir" >>"$dl/$PACK_GAPS_FILE"; continue
    fi
    mkdir -p "$dl/$app_dir"
    _marketplace_fetch_dir_files "$base" "$path/$app_dir/" "$dl/$app_dir" "" <<<"$tree" \
      || printf 'fetch %s\n' "$app_dir" >>"$dl/$PACK_GAPS_FILE"
  done <<<"$app_dirs"
  # DIVE-472 distilled memory: curl can't list a dir, so the manifest names its
  # memory files (memoryFiles[]). Fetch them + the MEMORY.md index when the pack
  # declares distilled memory, so cmd_import seeds them into the new agent.
  if [[ "$(jq -r '.includes.memory // "false"' "$dl/manifest.json" 2>/dev/null)" == "distilled" ]]; then
    mkdir -p "$dl/memory"
    curl -fsSL --max-time 20 "$base/$path/memory/MEMORY.md" -o "$dl/memory/MEMORY.md" 2>/dev/null || true
    local mf
    while IFS= read -r mf; do
      mf="${mf##*/}"   # basename only — no path traversal
      [[ "$mf" =~ ^[A-Za-z0-9._-]+\.md$ ]] || continue
      curl -fsSL --max-time 20 "$base/$path/memory/$mf" -o "$dl/memory/$mf" 2>/dev/null || true
    done < <(jq -r '.memoryFiles[]? // empty' "$dl/manifest.json" 2>/dev/null)
  fi
  local out; out=$(mktemp --suffix=.tar.gz)
  tar -czf "$out" -C "$dl" . 2>/dev/null || { rm -rf "$dl" "$out"; return 11; }
  rm -rf "$dl"; echo "$out"
}

# DIVE-6796: a pack skill is a DIRECTORY (SKILL.md + scripts + references/),
# and raw.githubusercontent cannot list one. The registry's git tree can: one
# call lists every file with its mode, so nothing has to be named twice in the
# manifest. Prints "<mode> <path>" per blob; fails when no source can list it.
#
# DIVE-11179: api.github.com allows 60 unauthenticated calls an hour per address.
# Past that the listing failed, silently, and an update wrote new SKILL.md files
# without the scripts they name. So a failed call falls back to git, which that
# limit does not cover: a depth-1 clone with no file contents (~200 KB, where the
# repo tarball is over 100 MB). With _MARKETPLACE_TREE_CACHE set to a file, one
# answer (a failure too) serves every agent of the run.
_marketplace_tree_url() {
  printf 'https://api.github.com/repos/%s/%s/git/trees/main?recursive=1' "$(gh_org)" "$FIVE_MARKETPLACE_REPO"
}
_marketplace_tree_api() {
  local raw
  raw=$(curl -fsSL --max-time 20 -H 'Accept: application/vnd.github+json' "$(_marketplace_tree_url)" 2>/dev/null) || return 1
  jq -e '(.tree | type == "array") and (.truncated != true)' >/dev/null 2>&1 <<<"$raw" || return 1
  jq -r '.tree[] | select(.type == "blob") | "\(.mode) \(.path)"' <<<"$raw"
}
_marketplace_tree_git() {
  local d out rc=0
  command -v git >/dev/null 2>&1 || return 1
  d=$(mktemp -d) || return 1
  out=$(GIT_TERMINAL_PROMPT=0 timeout 60 env -u SUDO_UID git clone -q --bare --depth 1 --single-branch --branch main --filter=blob:none \
          "https://github.com/$(_marketplace_slug).git" "$d/r" >/dev/null 2>&1 </dev/null \
        && git -C "$d/r" -c core.quotePath=false ls-tree -r main 2>/dev/null) || rc=1
  rm -rf "$d"
  (( rc == 0 )) && [[ -n "$out" ]] || return 1
  # "<mode> blob <sha>\t<path>" -> "<mode> <path>"
  sed -n $'s/^\\([0-9]*\\) blob [0-9a-f]*\t/\\1 /p' <<<"$out"
}
_marketplace_tree() {
  local cache="${_MARKETPLACE_TREE_CACHE:-}" out
  if [[ -n "$cache" && -s "$cache" ]]; then
    out=$(cat "$cache")
  else
    out=$(_marketplace_tree_api) || out=$(_marketplace_tree_git) || out="-"
    [[ -z "$cache" ]] || printf '%s\n' "$out" >"$cache"
  fi
  [[ "$out" != "-" ]] || return 1
  printf '%s\n' "$out"
}

# The member a registry fetch lists its gaps in: "list <what>" (no source could
# list the pack's files) or "fetch <what>" (a listed file did not download).
# <what> is a skill id or an app folder. Read only from a pack this CLI fetched
# from the registry itself, never from a pack file or a link.
PACK_GAPS_FILE=".5dive-fetch-gaps"
_pack_gaps_why() { # <stage>
  if grep -q '^list ' "$1/$PACK_GAPS_FILE" 2>/dev/null; then printf "could not list the pack's files"
  else printf "could not download all of the pack's files"; fi
}
_pack_gaps_json() { # <stage> -> ["<skill id or app folder>", ...]
  [[ -s "$1/$PACK_GAPS_FILE" ]] || { printf '[]'; return 0; }
  cut -d' ' -f2- "$1/$PACK_GAPS_FILE" | jq -R . | jq -cs 'unique'
}

# Caps on what one skill may bring: the listing is third-party input.
PACK_SKILL_MAX_FILES=200
PACK_SKILL_MAX_BYTES=$((5 * 1024 * 1024))

# DIVE-9724 (kept in this file so every harness that sources cmd_pack.sh has its
# call sites' helpers): a pack's demo page — demo/ holds demo.json plus the short video and the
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

# A path INSIDE a skill dir, from a third-party listing: relative, every segment
# a plain name (the valid_skill_id class), no dot-only segment, at most 8 deep.
_pack_skill_relpath_ok() {
  local rel="$1" seg n=0
  [[ -n "$rel" && "$rel" != /* && "$rel" != */ ]] || return 1
  local IFS=/
  for seg in $rel; do
    valid_skill_id "$seg" || return 1
    n=$((n + 1))
  done
  (( n <= 8 ))
}

# _marketplace_fetch_skill_files <base> <pack-path> <id> <dest-dir>  (tree on stdin)
# Fetch every file of skills/<id>/ but SKILL.md into <dest-dir>, mode 755 for an
# executable blob. A file that fails a guard is skipped; rc 1 = a file that passed
# them did not download.
_marketplace_fetch_skill_files() {
  _marketplace_fetch_dir_files "$1" "$2/skills/$3/" "$4" SKILL.md
}

# _marketplace_fetch_dir_files <base> <prefix/> <dest-dir> <skip-name|"">  (tree
# on stdin) — the same guards for any pack folder (DIVE-9644: an app's files).
_marketplace_fetch_dir_files() {
  local base="$1" pre="$2" dest="$3" skip="$4" mode p rel n=0 crc rc=0
  while read -r mode p; do
    [[ "$p" == "$pre"* ]] || continue
    rel="${p#"$pre"}"
    [[ -n "$skip" && "$rel" == "$skip" ]] && continue
    _pack_skill_relpath_ok "$rel" || continue
    [[ "$mode" == 100644 || "$mode" == 100755 ]] || continue   # never a link
    (( ++n > PACK_SKILL_MAX_FILES )) && break
    skill_target_within "$dest" "$rel" || continue
    mkdir -p "$(dirname "$dest/$rel")" || continue
    crc=0; curl -fsSL --max-time 20 --max-filesize "$PACK_SKILL_MAX_BYTES" "$base/$p" -o "$dest/$rel" 2>/dev/null || crc=$?
    if (( crc == 0 )); then
      [[ "$mode" == 100755 ]] && chmod 755 "$dest/$rel" || chmod 644 "$dest/$rel"
    else
      rm -f "$dest/$rel"
      (( crc == 63 )) || rc=1   # 63 = over the size cap: refused, not missing
    fi
  done
  return "$rc"
}

# DIVE-5114: `agent import --from-url` — download one pack tarball. The link is
# a signed, short-lived capability, so it is never echoed: messages name the
# host only. https end to end (no downgrade on a redirect), size-capped.
_pack_url_host() { local h="${1#*://}"; printf '%s' "${h%%[/?#]*}"; }
_pack_fetch_url() {
  local url="$1" out
  out=$(mktemp --suffix=.tar.gz) || return 1
  if curl -fsSL --proto '=https' --proto-redir '=https' --max-time 120 \
       --max-filesize $((64 * 1024 * 1024)) -o "$out" "$url" 2>/dev/null && [[ -s "$out" ]]; then
    echo "$out"
  else
    rm -f "$out"; return 1
  fi
}

# Render the classified fetch failure. Kept in one helper because both the
# read-only inspect path and the provisioning import path resolve registry slugs.
_marketplace_fetch_pack_fail() {
  local slug="$1" rc="$2"
  case "$rc" in
    1) fail "$E_NOT_FOUND" "no pack '$slug' in the registry index (browse: 5dive agent marketplace ls)" ;;
    2) fail "$E_NOT_FOUND" "character-pack registry index returned HTTP 404 ($(_marketplace_base)/index.json)" ;;
    3) fail "$E_GENERIC" "character-pack registry index returned a non-2xx HTTP response ($(_marketplace_base)/index.json)" ;;
    4) fail "$E_GENERIC" "timed out fetching the character-pack registry index ($(_marketplace_base)/index.json)" ;;
    5) fail "$E_GENERIC" "transport failure fetching the character-pack registry index ($(_marketplace_base)/index.json)" ;;
    6) fail "$E_GENERIC" "character-pack registry index is malformed ($(_marketplace_base))" ;;
    7) fail "$E_NOT_FOUND" "pack '$slug' is listed in the registry index, but its manifest returned HTTP 404 (registry is inconsistent)" ;;
    8) fail "$E_GENERIC" "pack '$slug' is listed in the registry index, but its manifest returned a non-2xx HTTP response" ;;
    9) fail "$E_GENERIC" "pack '$slug' is listed in the registry index, but its manifest fetch timed out" ;;
    10) fail "$E_GENERIC" "pack '$slug' is listed in the registry index, but its manifest had a transport failure" ;;
    11) fail "$E_GENERIC" "pack '$slug' was fetched, but could not be assembled locally" ;;
    *) fail "$E_GENERIC" "could not resolve pack '$slug' from the character-pack registry (unexpected fetch status $rc)" ;;
  esac
}

# _pack_skill_refs <skills-dir> -> JSON array of skill specs for the manifest.
#
# DIVE-2678. Export used to emit the bare directory names here. That is lossy in the
# one way that matters: import re-resolves a bare name through parse_skill_spec, which
# defaults to `<org>/skills` and tries NOTHING else, so a skill from any other repo
# came out of an export unresolvable and the importer could only skip it. Measured on
# two fresh seats from one exported AGENTS.md: 4 of 22 installed, and all 18 skipped
# were third-party (none published in 5dive-ai/skills — verified by fetching each).
# Provenance comes from `.skills-manifest.json`, written beside the skills by
# cmd_skill_add. Emit the qualified `<owner/repo>:<id>` form when the source is known
# and is not the default repo; keep the bare form otherwise, so the common case and the
# human-readable AGENTS.md rendering are unchanged.
#
# ITERATION 3 CORRECTS THE CLAIM ABOVE THIS LINE. The first cut said "the provenance was
# never missing, only unread". On this fleet it IS missing: MEASURED 2026-08-04,
# `find /home -name .skills-manifest.json` returns ZERO — not one seat has one, including
# agent-creative, the very seat whose export produced "added 4, skipped 18". The writer
# has been live since DIVE-2282/PR #291, so the reason is not that it is new: it lives
# only in `agent skill add`, and that is not how skills reach a seat. The create path
# (install_default_skill_for_agent) installed and recorded NOTHING. Reading a manifest
# therefore reached zero seats and could not have fixed the case it was filed against.
#
# So provenance is recovered in two tiers, and the fleet runs on the second:
#   1. the manifest, when there is one (authoritative — it carries third-party sources
#      this table cannot know). The create path now writes it, so new seats have one.
#   2. skill_default_source, for the 5dive defaults. No network, no manifest. This is
#      what recovers find-skills — installed on EVERY seat from vercel-labs/skills, and
#      one of the 18 skipped names on the measured export.
#
# HONEST SCOPE, because the fix is partial and the shape of the remainder matters:
# re-probed 2026-08-04, of those 18 exactly ONE (find-skills) is published anywhere
# reachable — `vercel-labs/skills` serves it under `skills/find-skills`. The other 17
# (animejs, gsap, the hyperframes family, lodar-voice, ...) 404 in both candidate repos
# under both layouts, so they are genuinely local-only and skipping them stays correct;
# no table or probe can reinstall a skill that is not published. Those keep exporting
# bare, and the import warning names each one with the command to seed it by hand.
_pack_skill_refs() {
  local sdir="$1"
  [[ -d "$sdir" ]] || { echo '[]'; return 0; }
  local mf='{}'
  if [[ -f "$sdir/.skills-manifest.json" ]]; then
    mf=$(jq -c 'if type == "object" then . else {} end' "$sdir/.skills-manifest.json" 2>/dev/null) || mf='{}'
    [[ -n "$mf" ]] || mf='{}'
  fi
  # Skills install as real dirs OR symlinks (per-agent skill layout), so match
  # both — -type d alone misses the symlinked majority.
  local ids
  ids=$(find "$sdir" -maxdepth 1 -mindepth 1 \( -type d -o -type l \) -printf '%f\n' 2>/dev/null | sort)
  # Tier 2, built only for the ids actually present: {"find-skills":"vercel-labs/skills"}.
  local defs='{}' id src
  while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    src=$(skill_default_source "$id") || continue
    defs=$(jq -c --arg k "$id" --arg v "$src" '.[$k] = $v' <<<"$defs" 2>/dev/null) || defs='{}'
  done <<<"$ids"
  printf '%s\n' "$ids" | sed '/^$/d' | jq -R . \
    | jq -cs --argjson m "$mf" --argjson d "$defs" --arg def "$(gh_org)/skills" '
        map(. as $id
            | (($m[$id].source // $d[$id] // "") | tostring) as $s
            | if ($s == "" or $s == $def) then $id else ($s + ":" + $id) end)' 2>/dev/null \
    || echo '[]'
}

# DIVE-6202: copy each skill's body into <stage>/skills/<id>/. A skill dir is
# often a symlink into a shared tree, so the top level is followed (find -H) and
# nothing below it is: a symlink inside a skill would carry a file from outside
# it. .git and node_modules stay behind, and so does any file over 10 MB.
_pack_stage_skill_bodies() {   # _pack_stage_skill_bodies <skills-dir> <stage>
  local sdir="$1" stage="$2" d id f rel
  [[ -d "$sdir" ]] || return 0
  while IFS= read -r d; do
    id=$(basename "$d")
    valid_skill_id "$id" || continue
    [[ -f "$d/SKILL.md" ]] || continue
    while IFS= read -r -d '' f; do
      rel="${f#"$d"/}"
      install -D -m 644 "$f" "$stage/skills/$id/$rel" 2>/dev/null || true
    done < <(find -H "$d" \( -name .git -o -name node_modules \) -prune -o -type f -size -10M -print0 2>/dev/null)
  done < <(find "$sdir" -maxdepth 1 -mindepth 1 \( -type d -o -type l \) ! -name '.*' 2>/dev/null | sort)
}

# DIVE-6202: add the OpenAgent bundle keys to a staged manifest.json. `files`
# lists every staged member but the manifest itself, each with its sha256, so it
# runs LAST, after everything is staged. No persona, no `persona` key: openagent
# then refuses the file by name rather than guessing an identity.
# _pack_files_sha_map <stage> — {"<path>": "<sha256>"} for every file of the
# stage but manifest.json (DIVE-9814: an app .gz carries the same map).
_pack_files_sha_map() {
  # DIVE-7813: one sha256sum over the whole list (xargs batches it), not two
  # processes per file — that was ~3ms a fact. sha256sum prints "<hash>  <path>"
  # and, for a name holding a backslash or a newline, a leading backslash with
  # the name escaped (backslash-backslash, backslash-n); jq undoes exactly that.
  (cd "$1" && find . -type f ! -path ./manifest.json -print0 | sort -z \
    | xargs -0 -r sha256sum -- \
    | jq -Rn '[inputs
        | (startswith("\\")) as $esc
        | (if $esc then .[1:] else . end)
        | capture("^(?<h>[0-9a-f]{64}) [ *](?<p>.*)$")
        | .p |= (if $esc then gsub("\\\\(?<c>.)"; if .c == "n" then "\n" elif .c == "r" then "\r" else .c end) else . end)
        | {(.p | ltrimstr("./")): .h}] | add // {}')
}

_pack_bundle_manifest() {   # _pack_bundle_manifest <stage> <has-persona:true|false>
  local stage="$1" has_persona="$2" fm
  # DIVE-7806: the checksum map goes to jq as a FILE, never an argument. A
  # memory pack of a long-lived seat lists thousands of facts, and one argv
  # string over 128 KB is "Argument list too long" (measured: a 2.8k-fact seat).
  # Outside the stage, or the map would checksum itself.
  fm=$(mktemp) || return 1
  _pack_files_sha_map "$stage" > "$fm" \
    || { rm -f "$fm"; return 1; }
  jq --argjson bv "$OPENAGENT_BUNDLE_VERSION" --arg oa "$OPENAGENT_BUNDLE_SPEC" \
     --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson hp "$has_persona" --slurpfile files "$fm" \
     '. + {bundle_version: $bv, openagent: $oa, source_harness: "5dive", created_at: $at}
        + (if $hp then {persona: "persona.yaml"} else {} end) + {files: $files[0]}' \
     "$stage/manifest.json" > "$stage/manifest.json.$$" || { rm -f "$stage/manifest.json.$$" "$fm"; return 1; }
  rm -f "$fm"
  mv "$stage/manifest.json.$$" "$stage/manifest.json"
}

# DIVE-6202: an OpenAgent bundle written by `openagent export` carries the bundle
# keys and none of 5dive's. Give its stage what the rest of cmd_import reads:
# packFormat 1, the persona at persona.yaml, agentName = the persona's id, the
# skill ids from skills/*/SKILL.md, and its memory as `raw` (a plain copy of a
# harness's memory files, which nothing has distilled). A 5dive pack is left as it
# is. Non-zero, with a reason on stderr, when the bundle is not one.
_pack_adopt_openagent_bundle() {   # _pack_adopt_openagent_bundle <stage>
  local stage="$1" mf="$1/manifest.json" bv pname id mem skills
  bv=$(jq -r '.bundle_version // empty' "$mf" 2>/dev/null)
  [[ "$bv" =~ ^[0-9]+$ ]] || { echo "pack manifest missing packFormat" >&2; return 1; }
  (( bv <= OPENAGENT_BUNDLE_VERSION )) \
    || { echo "agent bundle version $bv is newer than this CLI reads ($OPENAGENT_BUNDLE_VERSION) — upgrade 5dive" >&2; return 1; }
  pname=$(jq -r '.persona // empty' "$mf")
  [[ -n "$pname" && "$pname" != */* && "$pname" != .* && -f "$stage/$pname" ]] \
    || { echo "agent bundle names no persona file it carries" >&2; return 1; }
  if [[ "$pname" != "persona.yaml" ]]; then
    [[ -e "$stage/persona.yaml" ]] && { echo "agent bundle carries both $pname and persona.yaml" >&2; return 1; }
    mv "$stage/$pname" "$stage/persona.yaml"
  fi
  id=$(sed -n "s/^id:[[:space:]]*[\"']\{0,1\}\([A-Za-z0-9._-]*\).*/\1/p" "$stage/persona.yaml" | head -1)
  mem=false
  grep -q . < <(find "$stage/memory" -maxdepth 1 -type f -name '*.md' 2>/dev/null) && mem=raw
  skills=$(find "$stage/skills" -mindepth 2 -maxdepth 2 -type f -name SKILL.md -printf '%h\n' 2>/dev/null \
    | xargs -r -n1 basename | sort | jq -R . | jq -cs .)
  jq --arg id "$id" --arg mem "$mem" --argjson skills "${skills:-[]}" \
     '. + {packFormat: 1, agentName: (if $id == "" then null else $id end),
           includes: {memory: (if $mem == "false" then false else $mem end), memoryShape: "atoms", persona: true},
           config: (.config // {}), plugins: (.plugins // []), skills: $skills, hooks: {}}' \
     "$mf" > "$mf.$$" || { rm -f "$mf.$$"; return 1; }
  mv "$mf.$$" "$mf"
}

# DIVE-6202: the import's secret check. rc 1 = refuse. The transient signing-key
# file (the one sanctioned secret, already stripped out of persona.yaml) is set
# aside for the scan and put back. A 5dive RAW memory pack warns instead (see
# cmd_import); an adopted openagent bundle never does.
_pack_import_secret_gate() {   # _pack_import_secret_gate <stage> <mem_inc> <adopted:0|1> [<signing-keyfile>]
  local stage="$1" mem_inc="$2" adopted="$3" skf="${4:-}" aside="" rc=0
  if [[ -n "$skf" && -f "$skf" ]]; then aside=$(mktemp); mv "$skf" "$aside"; fi
  _pack_secret_tripwire "$stage" || rc=1
  [[ -n "$aside" ]] && mv "$aside" "$skf"
  (( rc == 0 )) && return 0
  if [[ "$mem_inc" == "raw" ]] && (( ! adopted )); then
    warn "RAW IMPORT: the lines above look like credentials and are in this backup. Rotate anything real that appears there."
    return 0
  fi
  return 1
}

# DIVE-6202: check a bundle's per-member sha256s. A mismatch WARNS rather than
# refuses: 5dive-api rewrites members of a partner pack after export (the brand
# scrub, partner-pack.ts), so a changed byte is not by itself a forged pack. The
# secret tripwire, not this, is the import's hard control.
_pack_bundle_verify() {   # _pack_bundle_verify <stage>
  local stage="$1" p want bad=()
  jq -e '.files | type == "object"' "$stage/manifest.json" >/dev/null 2>&1 || return 0
  while IFS=$'\t' read -r p want; do
    [[ -n "$p" ]] || continue
    if [[ "$p" == */../* || "$p" == ../* || "$p" == /* || ! -f "$stage/$p" ]]; then bad+=("$p (missing)")
    elif [[ "$(sha256sum <"$stage/$p" | cut -d' ' -f1)" != "$want" ]]; then bad+=("$p (changed)"); fi
  done < <(jq -r '.files | to_entries[] | "\(.key)\t\(.value)"' "$stage/manifest.json")
  (( ${#bad[@]} == 0 )) || warn "this bundle's members do not match its manifest: ${bad[*]} — it was changed after export"
  return 0
}

# DIVE-6796: <srcdir> plus every file <dest> has that <srcdir> lacks, built in a
# fresh root-owned dir (printed). A reinstall used to `rm -rf` + copy, wiping a
# script pushed by hand or one a SKILL.md-only pack never had, on every
# re-import and refresh. Built outside the agent's own dir; only REGULAR files
# are carried (find does not follow links), each READ AS THE AGENT, so a link
# swapped in under us can never make root copy out a file the agent could not
# read itself.
_pack_skill_merged() {
  local srcdir="$1" dest="$2" user="$3" merged rel
  merged=$(mktemp -d) && chmod 755 "$merged" || return 1
  cp -r "$srcdir/." "$merged/" || { rm -rf "$merged"; return 1; }
  if [[ -d "$dest" && ! -L "$dest" ]]; then
    while IFS= read -r -d '' rel; do
      rel="${rel#./}"
      _pack_skill_relpath_ok "$rel" || continue
      [[ -e "$merged/$rel" || -L "$merged/$rel" ]] && continue
      mkdir -p "$merged/$(dirname "$rel")" || continue
      if _pack_as_agent "$user" cat "$dest/$rel" >"$merged/$rel" 2>/dev/null; then
        [[ -x "$dest/$rel" ]] && chmod 755 "$merged/$rel" || chmod 644 "$merged/$rel"
      else
        rm -f "$merged/$rel"
      fi
    done < <(cd "$dest" && find . -type f -print0 2>/dev/null)
  fi
  printf '%s' "$merged"
}

# Install a bundled skill (a local <dir>/SKILL.md) directly into the agent's
# skills dir — used on import when the pack carries the skill body.
_install_bundled_skill() {
  local name="$1" id="$2" srcdir="$3"
  [[ -f "$srcdir/SKILL.md" ]] || return 1
  local user="agent-${name}" home="${AGENT_HOME_ROOT:-/home}/agent-${name}" type install_dir
  type=$(agent_type "$name"); [[ -n "$type" ]] || return 1
  # DIVE-2583: through the shared resolver, so the destination this function
  # actually writes to is the same value the export text quotes. Note what this
  # function does NOT do — it is not type-gated. It runs for EVERY type, which is
  # why "codex/opencode install none" was wrong in the import direction.
  install_dir=$(skills_install_dir "$type")
  # DIVE-2370 — THE DESTRUCTIVE SITE. $id reaches here from the pack manifest's skills[]
  # (jq over $stage/manifest.json, i.e. third-party content) via parse_skill_spec, which
  # splits on ":" and validates NOTHING. With id="..", dest resolves to $home/.claude and
  # the next line is `rm -rf` — settings, credentials, projects and memory, followed by a
  # cp -r + chown -R that leaves a plausible-looking directory behind. Same predicate as
  # cmd_skill_rm, one definition, in validation.sh.
  valid_skill_id "$id" || { warn "refusing bundled skill id '$id' (invalid)"; return 1; }
  skill_target_within "$home/$install_dir" "$id" \
    || { warn "refusing bundled skill id '$id' — escapes $install_dir (DIVE-2370)"; return 1; }
  local dest="$home/$install_dir/$id"
  # DIVE-6796: a reinstall KEEPS a file the bundle lacks (see _pack_skill_merged).
  local merged; merged=$(_pack_skill_merged "$srcdir" "$dest" "$user") || return 1
  # DIVE-7420: the dir chain as the seat, never root — a root-owned ~/.grok/skills
  # broke every later skill write the seat makes, notify-user's included.
  rm -rf "$dest"; agent_owned_dir "$user" "$home" "$home/$install_dir" || { rm -rf "$merged"; return 1; }
  cp -r "$merged" "$dest" || { rm -rf "$merged"; return 1; }
  rm -rf "$merged"
  chown -R "${user}:${user}" "$dest" 2>/dev/null || true
  return 0
}

# DIVE-6796: <live> lacks a file <stage> carries -> those relative paths, one per line.
_pack_skill_missing() {
  local stage="$1" live="$2" rel
  while IFS= read -r -d '' rel; do
    rel="${rel#./}"
    [[ -e "$live/$rel" || -L "$live/$rel" ]] || printf '%s\n' "$rel"
  done < <(cd "$stage" && find . -type f -print0 2>/dev/null)
  return 0
}

# 0 when every file <stage> carries that <live> also has is byte-identical —
# i.e. <live> differs from the pack only by MISSING files (or by extras).
_pack_skill_same_where_present() {
  local stage="$1" live="$2" rel
  while IFS= read -r -d '' rel; do
    rel="${rel#./}"
    [[ -e "$live/$rel" || -L "$live/$rel" ]] || continue
    [[ -f "$live/$rel" && ! -L "$live/$rel" ]] || return 1
    cmp -s "$stage/$rel" "$live/$rel" || return 1
  done < <(cd "$stage" && find . -type f -print0 2>/dev/null)
  return 0
}

# Run a command as the agent (stub seam for the harnesses).
_pack_as_agent() { local u="$1"; shift; runuser -u "$u" -- "$@"; }

# _pack_skill_backfill <agent> <stage-skill-dir> <live-skill-dir>
# Copy-if-missing: write each file <live> lacks, never touch one it has (an
# owner's edit included). The WRITE runs as the agent, so a link the agent
# planted in its own skill dir can never steer a root write outside it; root
# only reads the stage. +x when the pack ships it executable. Prints the
# relative paths it restored.
_pack_skill_backfill() {
  local name="$1" stage="$2" live="$3" user="agent-$1" rel missing
  missing=$(_pack_skill_missing "$stage" "$live")
  while IFS= read -r rel; do
    [[ -n "$rel" ]] || continue
    _pack_skill_relpath_ok "$rel" || continue
    local mode=644; [[ -x "$stage/$rel" ]] && mode=755
    # shellcheck disable=SC2016
    if _pack_as_agent "$user" sh -c 'set -e; if [ -e "$1" ] || [ -L "$1" ]; then exit 3; fi; mkdir -p "$(dirname "$1")"; cat > "$1"; chmod "$2" "$1"' \
         _ "$live/$rel" "$mode" <"$stage/$rel" 2>/dev/null; then
      printf '%s\n' "$rel"
    fi
  done <<<"$missing"
}

# When the importer renames a pack (--as differs from the pack's own name), the
# persona files still call the agent by the pack's name (e.g. import dario
# --as=cris leaves "You are Dario" in CLAUDE.md). Rewrite the persona name across
# the identity + memory docs so the imported agent owns its chosen name. Both the
# Capitalized display form (Dario) and the lowercase slug form (dario) are
# replaced. A lowercase slug is a complete lexical token here: apostrophe-linked
# continuations count as part of the token, so the agent `don` does not corrupt
# ordinary prose such as "don't". The display form deliberately permits a
# following apostrophe so possessives still rename (`Don's` -> `Cris's`).
_pack_rename_persona() {
  local dir="$1" old="$2" new="$3"
  local old_l="${old,,}" new_l="${new,,}"
  local old_c="${old_l^}" new_c="${new_l^}"
  [[ -n "$old_l" && "$old_l" != "$new_l" ]] || return 0
  local f
  for f in "$dir/CLAUDE.md" "$dir/card.md" "$dir/persona.yaml" "$dir"/memory/*.md; do
    [[ -f "$f" ]] || continue
    # `\b` splits at punctuation, including the apostrophe inside a contraction.
    # Lookarounds let adjacent names share a delimiter without consuming it, and
    # one combined substitution never re-processes a replacement that happens to
    # contain the old slug (e.g. `a` -> `a-one`). re.escape also keeps a malformed
    # third-party manifest value from becoming regex syntax.
    python3 -I - "$f" "$old_l" "$new_l" "$old_c" "$new_c" 2>/dev/null <<'PY' || true
import pathlib
import re
import sys

path = pathlib.Path(sys.argv[1])
old_l, new_l, old_c, new_c = sys.argv[2:]
pattern = re.compile(
    # Match the display name before a possessive suffix without consuming that
    # suffix, but reject every other apostrophe-linked continuation (notably a
    # sentence-leading contraction such as "Don't").
    rf"(?P<display>(?<![\w'’]){re.escape(old_c)}(?=(?:['’]s)?(?![\w'’])))"
    rf"|(?P<slug>(?<![\w'’]){re.escape(old_l)}(?![\w'’]))"
)
with path.open("r", encoding="utf-8", errors="surrogateescape", newline="") as handle:
    text = handle.read()
text = pattern.sub(lambda match: new_c if match.group("display") else new_l, text)
with path.open("w", encoding="utf-8", errors="surrogateescape", newline="") as handle:
    handle.write(text)
PY
  done
}

# -------- OpenAgent persona → live agent (DIVE-658 #2) ---------------------
# Bridge the OpenAgent identity spec (github.com/5dive-ai/openagent) to actual
# provisioning: a `<id>.persona.yaml` carries IDENTITY (name, role, look, voice,
# behavior) but no 5dive RUNTIME config (type, model, isolation, channels), so
# this synthesizes a v1 character pack from the persona — manifest + a CLAUDE.md
# identity doc + the portrait as avatar.png — and hands it to the normal
# cmd_import flow. Runtime config comes from flags (sane defaults), identity
# from the persona. Self-author (the openagent skill) → self-PROVISION (here).

# Build a pack tarball from an OpenAgent persona file. Echoes the .tar.gz path.
# Args: <persona-file> <type> <isolation> <model> <effort>. Parsing/synthesis is
# done in python (pyyaml) since the persona is YAML; we keep the schema's
# required-field contract as a structural gate (full validation lives in the
# openagent CLI / skill — run it before provisioning).

# DIVE-5900: the "Your card" section of an agent's identity doc. An agent asked
# "show me your card" guessed an A2A card, because nothing told it it HAS one.
# Both paths are where cmd_import installs them for every type (persona.yaml
# below; avatar.png, DIVE-5104). The tier is printed only when the persona names
# one. Args: <persona-file>. Prints the section; never fails.
_persona_card_section() {
  local tier
  tier=$(PERSONA_FILE="$1" python3 -I - 2>/dev/null <<'PY'
import os, yaml
try:
    p = yaml.safe_load(open(os.environ["PERSONA_FILE"])) or {}
    t = (p.get("rarity") or p.get("tier")) if isinstance(p, dict) else None
    print(t if isinstance(t, str) else "")
except Exception:
    pass
PY
  ) || tier=""
  tier="${tier//[^A-Za-z -]/}"
  printf '%s\n' "## Your card" \
    "Your card is your OpenAgent persona, \`~/.claude/persona.yaml\`. When your owner asks for your card, read it and show your name, role, tier${tier:+ ($tier)}, voice and behavior, plus your portrait (\`~/.claude/avatar.png\`, or \`5dive agent avatar get <your agent name>\`)." \
    '"Card" never means an A2A agent card unless they say A2A.'
}

# _persona_card_prefix_bytes <stage> — the size of the staged CLAUDE.md BEFORE the
# section _persona_card_ensure appended, or nothing when it ends some other way.
# pack-sync uses it to recognise an agent hired before DIVE-5900 with no record.
_persona_card_prefix_bytes() {
  local doc="$1/CLAUDE.md" persona="$1/persona.yaml" block size
  [[ -f "$persona" ]] || persona="$1/${REGISTRY_PERSONA:-registry-persona.yaml}"
  [[ -f "$doc" && -f "$persona" ]] || return 0
  block=$'\n'"$(_persona_card_section "$persona")"$'\n'
  size=$(wc -c <"$doc" | tr -d ' ')
  local LC_ALL=C; (( size > ${#block} )) || return 0
  [[ "$(tail -c "${#block}" "$doc")"$'\n' == "$block" ]] && echo $(( size - ${#block} ))
  return 0
}

# _persona_card_ensure <stage> — a pack that ships its OWN CLAUDE.md (every
# marketplace, partner and made agent: their persona rides as REGISTRY_PERSONA
# and is never rendered) still gets the card section, appended once. A doc that
# already has it (rendered from persona.yaml) is left alone. Called by cmd_import
# and the pack-sync re-render at the same step (last), so a sync compares like
# with like.
_persona_card_ensure() {
  local stage="$1" persona=""
  [[ -f "$stage/CLAUDE.md" ]] || return 0
  grep -qxF "## Your card" "$stage/CLAUDE.md" && return 0
  if [[ -f "$stage/persona.yaml" ]]; then persona="$stage/persona.yaml"
  elif [[ -f "$stage/${REGISTRY_PERSONA:-registry-persona.yaml}" ]]; then persona="$stage/${REGISTRY_PERSONA:-registry-persona.yaml}"
  else return 0; fi
  [[ -z "$(tail -c1 "$stage/CLAUDE.md")" ]] || printf '\n' >>"$stage/CLAUDE.md"
  { printf '\n'; _persona_card_section "$persona"; } >>"$stage/CLAUDE.md"
}

# DIVE-8723: does the pack carry its OWN instructions? A pack with a CLAUDE.md is
# installed from that text, persona.yaml or not, exactly as a catalogue hire is
# (pack text, then the card, then the seat's own blocks). persona.yaml renders the
# doc only for a pack that has none (a bare persona bundle, --from-persona's
# synth). Before this, any persona.yaml won: a partner or shared pack that carried
# both landed as a persona render, and every rule its CLAUDE.md kept was gone.
_pack_has_own_doc() {
  [[ -f "$1/CLAUDE.md" ]] || return 1
  if grep -q '[^[:space:]]' "$1/CLAUDE.md"; then return 0; fi
  return 1
}

# _pack_cut_seat_tail <file> — an exported instructions file is the WHOLE installed
# file: the pack's section, then the blocks this CLI starts every seat with (the
# telegram, model-choice and working-comms blocks, see _PACK_TAIL_MARKERS). The
# receiving box writes its own, so carried along they would be installed twice
# (persona_install_doc prepends the doc above the new seat's blocks). Cut the file
# at the first of them that opens a paragraph, the boundary pack-sync's reclaim
# already trusts. A file that STARTS with one has no section of its own: removed.
# No marker (a pack's own doc, an export from before this CLI wrote them): kept.
# Called on export, and on import for the packs already exported whole.
_pack_cut_seat_tail() {
  local f="$1" off tmp
  [[ -f "$f" ]] || return 0
  off=$(_pack_tail_offset "$f")
  [[ "$off" =~ ^[0-9]+$ ]] || return 0
  tmp=$(mktemp "${f}.XXXXXX") || return 1
  if ! head -c "$off" "$f" | awk 'BEGIN { RS = "\0" } { sub(/\n+$/, "\n"); printf "%s", $0 }' >"$tmp"; then
    rm -f "$tmp"; return 1
  fi
  if grep -q '[^[:space:]]' "$tmp"; then
    mv -f "$tmp" "$f" || { rm -f "$tmp"; return 1; }
  else
    rm -f "$tmp" "$f"
  fi
  return 0
}

# Render an OpenAgent persona file into a CLAUDE.md identity doc. SINGLE source of
# truth for persona -> identity rendering (DIVE-656), shared by `agent import
# --from-persona`, the synth path above, and `agent import <pack>` when the pack
# carries a persona.yaml. Args: <persona-file> <out-claude-md>. Non-zero on an
# invalid/unreadable persona so callers can fall back.
_persona_render_claudemd() {
  local persona="$1" out="$2"
  PERSONA_FILE="$persona" OUT_FILE="$out" CARD_MD="$(_persona_card_section "$persona")" python3 -I - <<'PY'
import os, sys
try:
    import yaml
except Exception as e:
    sys.stderr.write("pyyaml required: %s\n" % e); sys.exit(3)
with open(os.environ["PERSONA_FILE"]) as f:
    try:
        p = yaml.safe_load(f)
    except Exception as e:
        sys.stderr.write("persona is not valid YAML: %s\n" % e); sys.exit(2)
if not isinstance(p, dict):
    sys.stderr.write("persona must be a YAML mapping\n"); sys.exit(2)
name = p.get("name"); role = p.get("role"); behavior = p.get("behavior")
if not (name and role and behavior):
    sys.stderr.write("persona missing required name/role/behavior\n"); sys.exit(2)
face = p.get("face") or {}
voice = p.get("voice") or {}
written = voice.get("written") if isinstance(voice, dict) else None
audio = voice.get("audio") if isinstance(voice, dict) else None
written = written or {}; audio = audio or {}
lines = ["# %s" % name, "", "You are **%s**, %s." % (name, role), "", str(behavior).strip(), ""]
rules = (written.get("rules") if isinstance(written, dict) else None) or []
if rules:
    lines += ["## How you write"] + ["- %s" % r for r in rules] + [""]
sample = written.get("sample") if isinstance(written, dict) else None
if sample:
    lines += ['Sample line in your voice: "%s"' % sample, ""]
base = audio.get("base") if isinstance(audio, dict) else None
if base and base != "unset":
    style = audio.get("style")
    lines += ["## Voice (audio)", "Base: %s%s" % (base, (" — %s" % style) if style else ""), ""]
anchor = face.get("anchor") if isinstance(face, dict) else None
if anchor:
    lines += ["## Look", anchor, "Portrait: %s" % face.get("ref"), ""]
posts = p.get("posts_about") or []
if posts:
    lines += ["## You speak to", ", ".join(str(x) for x in posts), ""]
links = p.get("links") or {}
if isinstance(links, dict) and links:
    lines += ["## Links"] + ["- %s: %s" % (k, v) for k, v in links.items()] + [""]
card = os.environ.get("CARD_MD", "").strip()
if card:
    lines += [card, ""]
lines += ["---",
          "Provisioned from an OpenAgent persona (id: `%s`, spec %s). "
          "Identity standard: github.com/5dive-ai/openagent" % (p.get("id", ""), p.get("openagent", "0.1"))]
with open(os.environ["OUT_FILE"], "w") as f:
    f.write("\n".join(lines) + "\n")
PY
}

# Emit a conforming OpenAgent persona.yaml from a live agent's staged identity
# (DIVE-656). Makes every `agent export` pack spec-valid by construction and
# feeds the gallery for free. Field values are best-effort extracted from the
# staged CLAUDE.md, falling back to a minimal-but-valid (Common-tier) persona.
# Args: <agent-name> <stage-dir> <has-avatar:0|1>. Non-zero only on a hard error.
_agent_to_persona() {
  local name="$1" stage="$2" has_avatar="$3"
  A_NAME="$name" A_STAGE="$stage" A_AVATAR="$has_avatar" python3 -I - <<'PY'
import os, re, sys
try:
    import yaml
except Exception as e:
    sys.stderr.write("pyyaml required: %s\n" % e); sys.exit(3)
name = os.environ["A_NAME"]
stage = os.environ["A_STAGE"]
has_avatar = os.environ.get("A_AVATAR") == "1"
md = ""
cpath = os.path.join(stage, "CLAUDE.md")
if os.path.exists(cpath):
    with open(cpath) as f:
        md = f.read()

# id: agent slug — already kebab on 5dive; sanitize defensively to ^[a-z0-9-]+$.
pid = re.sub(r"[^a-z0-9-]+", "-", name.lower()).strip("-") or "agent"

# Display name + role: prefer a "You are **X**, <role>." line in the identity doc.
disp = (name[:1].upper() + name[1:]) if name else "Agent"
role = "5dive agent"
m = re.search(r"You are \*\*([^*]+)\*\*,\s*([^.\n]+)", md)
if m:
    disp = m.group(1).strip(); role = m.group(2).strip()
else:
    m2 = re.search(r"You are \*\*([^*]+)\*\*", md)
    if m2:
        disp = m2.group(1).strip()

# behavior: the CLAUDE.md body is the agent's operating instructions. Drop the
# leading "# Title" line; cap length so a persona stays a card, not a doc dump.
behavior = ""
if md:
    behavior = re.sub(r"^#[^\n]*\n", "", md.strip(), count=1).strip()
if not behavior:
    behavior = "%s is a 5dive agent. See the team conventions for how it operates." % disp
if len(behavior) > 1200:
    behavior = behavior[:1200].rstrip() + " …"

persona = {
    "openagent": "0.1",
    "id": pid,
    "name": disp,
    "role": role,
    "behavior": behavior,
    "face": {
        "ref": "avatar.png" if has_avatar else ("monogram:%s" % disp[:1].upper()),
        "anchor": "%s, a 5dive agent." % disp,
    },
    "voice": {
        "written": {
            "rules": ["Write in %s's consistent voice." % disp,
                      "Stay in role as %s." % role],
            "sample": "I'm %s — %s." % (disp, role),
        }
    },
}
with open(os.path.join(stage, "persona.yaml"), "w") as f:
    yaml.safe_dump(persona, f, sort_keys=False, allow_unicode=True, default_flow_style=False)
PY
}

_persona_to_pack() {
  local persona="$1" type="$2" isolation="$3" model="$4" effort="$5"
  [[ -f "$persona" ]] || { echo "persona file not found: $persona" >&2; return 1; }
  local stage; stage=$(mktemp -d)
  # Default skills every provisioned agent should carry — keep aligned with the
  # create-path defaults plus openagent so the new agent can iterate its own card.
  if ! PERSONA_FILE="$persona" P_TYPE="$type" P_ISO="$isolation" \
       P_MODEL="$model" P_EFFORT="$effort" P_VERSION="$FIVE_VERSION" P_STAGE="$stage" \
       python3 -I - <<'PY'
import os, sys, json, re
try:
    import yaml
except Exception as e:
    sys.stderr.write("python3 yaml (pyyaml) is required to import a persona: %s\n" % e); sys.exit(3)

stage = os.environ["P_STAGE"]
with open(os.environ["PERSONA_FILE"]) as f:
    try:
        p = yaml.safe_load(f)
    except Exception as e:
        sys.stderr.write("persona is not valid YAML: %s\n" % e); sys.exit(2)
if not isinstance(p, dict):
    sys.stderr.write("persona must be a YAML mapping\n"); sys.exit(2)

# Structural gate mirroring schema/persona.schema.json's required set.
def need(cond, msg):
    if not cond:
        sys.stderr.write("invalid persona: %s\n" % msg); sys.exit(2)

pid = p.get("id", "")
need(isinstance(pid, str) and re.match(r"^[a-z0-9-]+$", pid or ""), "id missing or not ^[a-z0-9-]+$")
name = p.get("name"); role = p.get("role"); behavior = p.get("behavior")
need(name and role and behavior, "name, role, behavior are all required")
face = p.get("face") or {}
need(isinstance(face, dict) and face.get("ref") and face.get("anchor"), "face.ref and face.anchor are required")
voice = p.get("voice") or {}
audio = voice.get("audio") or {}
written = voice.get("written") or {}
need(isinstance(voice, dict) and (audio or written), "voice needs audio and/or written")

# CLAUDE.md identity doc is rendered by _persona_render_claudemd (shared with the
# packed-persona import path, DIVE-656) after this python block returns.

# --- manifest.json: shape cmd_import consumes (packFormat 1) ---
cfg = {"type": os.environ["P_TYPE"], "isolation": os.environ["P_ISO"]}
if os.environ.get("P_MODEL"):  cfg["model"]  = os.environ["P_MODEL"]
if os.environ.get("P_EFFORT"): cfg["effort"] = os.environ["P_EFFORT"]
manifest = {
    "packFormat": 1,
    "agentName": name,
    "createdWith": os.environ["P_VERSION"],
    "source": "openagent-persona",
    "openagent": {"id": pid, "spec": str(p.get("openagent", "0.1"))},
    "includes": {"memory": False},
    "config": cfg,
    "plugins": [],
    # Resolved from <org>/skills by cmd_import; openagent lets the new agent
    # re-author/iterate its own persona card.
    "skills": ["find-skills", "5dive-cli", "compile-knowledge", "openagent"],
    "hooks": {},
    "avatar": None,
}
with open(os.path.join(stage, "manifest.json"), "w") as f:
    json.dump(manifest, f, indent=2)
# Sidecar for the bash side: the portrait ref, to fetch if it's a URL.
with open(os.path.join(stage, ".faceref"), "w") as f:
    f.write(face.get("ref", "") or "")
PY
  then
    rm -rf "$stage"; echo "could not synthesize pack from persona" >&2; return 1
  fi

  # Render the identity doc from the persona (shared renderer, DIVE-656) and carry
  # the persona itself into the pack so it round-trips and stays spec-valid by
  # construction — cmd_import re-derives identity from it.
  if ! _persona_render_claudemd "$persona" "$stage/CLAUDE.md"; then
    rm -rf "$stage"; echo "could not render identity doc from persona" >&2; return 1
  fi
  cp "$persona" "$stage/persona.yaml" 2>/dev/null || true

  # Fetch the portrait into avatar.png when face.ref is a public URL (local-only
  # paths can't travel cross-user, so we skip them — the card falls back to a
  # monogram, same contract as the openagent skill). The sidecar is consumed
  # here and removed so it never lands in the pack.
  local ref; ref=$(cat "$stage/.faceref" 2>/dev/null); rm -f "$stage/.faceref"
  if [[ "$ref" =~ ^https?:// ]]; then
    if curl -fsSL --max-time 20 "$ref" -o "$stage/avatar.png" 2>/dev/null; then
      jq '.avatar="avatar.png"' "$stage/manifest.json" > "$stage/m.$$" \
        && mv "$stage/m.$$" "$stage/manifest.json" || rm -f "$stage/m.$$"
    else
      rm -f "$stage/avatar.png"
    fi
  fi

  local out; out=$(mktemp --suffix=.tar.gz)
  tar -czf "$out" -C "$stage" . 2>/dev/null || { rm -rf "$stage" "$out"; return 1; }
  rm -rf "$stage"; echo "$out"
}

# Extract a bundled ed25519 signing key from a persona's sanctioned ext namespace
# (ext.5dive.signing_key — vendor-namespaced; a bare ext.deploy.signing_key is
# also accepted) into <keyfile>, and STRIP it from the persona IN PLACE so the
# private key never lands in the pack, the rendered CLAUDE.md, or a re-rendered
# card. Now-empty ext namespaces are pruned. Nothing is written to stdout, so the
# key is never logged. Rarity is untouched: it derives from the PUBLIC key under
# provenance.created_by.key (left intact), so a persona that carries only the
# public key still keeps its rarity, sign-less. Returns 0 if a key was extracted
# to <keyfile>; 9 if the persona carried none (file left byte-for-byte untouched).
# (DIVE-840 — the deploy-with-key import path; keystore adoption = no re-mint.)
_persona_strip_signing_key() {
  local persona="$1" keyfile="$2"
  PERSONA_FILE="$persona" KEY_OUT="$keyfile" python3 -I - <<'PY'
import os, sys
try:
    import yaml
except Exception as e:
    sys.stderr.write("pyyaml required to adopt a signing key: %s\n" % e); sys.exit(3)
with open(os.environ["PERSONA_FILE"]) as f:
    p = yaml.safe_load(f)
if not isinstance(p, dict):
    sys.exit(9)
ext = p.get("ext")
key = None
if isinstance(ext, dict):
    for ns in ("5dive", "deploy"):
        blk = ext.get(ns)
        if isinstance(blk, dict) and isinstance(blk.get("signing_key"), str) and blk["signing_key"].strip():
            key = blk["signing_key"].strip()
            blk.pop("signing_key", None)
            if not blk:            # prune a namespace we just emptied
                ext.pop(ns, None)
            break
    if not ext:                    # prune ext if that was its only content
        p.pop("ext", None)
if key is None:
    sys.exit(9)
# 0600 is pre-set on KEY_OUT by the caller; write with a trailing newline.
with open(os.environ["KEY_OUT"], "w") as f:
    f.write(key if key.endswith("\n") else key + "\n")
# Rewrite the sanitized persona only on the extract path (safe_dump preserves the
# authored key order via sort_keys=False); a keyless persona is never rewritten.
with open(os.environ["PERSONA_FILE"], "w") as f:
    yaml.safe_dump(p, f, sort_keys=False, allow_unicode=True)
sys.exit(0)
PY
}

# `5dive agent marketplace [ls]` — browse the character-pack registry.
cmd_marketplace() {
  local sub="${1:-ls}"; [[ $# -gt 0 ]] && shift
  case "$sub" in
    ls|list|browse)
      local idx; idx=$(_marketplace_index) \
        || fail "$E_GENERIC" "could not reach the character-pack registry ($(_marketplace_base))"
      jq -e '.packs' >/dev/null 2>&1 <<<"$idx" \
        || fail "$E_GENERIC" "registry index is malformed"
      if (( JSON_MODE )); then
        ok "" '{registry:$registry, packs:($idx.packs)}' \
           --arg registry "$(_marketplace_slug)" --argjson idx "$idx"
      else
        echo "Character packs — import any with: 5dive agent import <slug> --as=<name>"
        echo
        jq -r '.packs[] | "  \(.slug)\t\(.name) — \(.tagline)"' <<<"$idx" | column -t -s $'\t'
      fi
      ;;
    *) fail "$E_USAGE" "usage: 5dive agent marketplace [ls]" ;;
  esac
}

# `5dive market` (DIVE-1020) — the front door to the agent market: browse/search
# the character-pack registry (rarity-first) and preview a persona before hiring.
# Read-only (curls the public index; no root/lock/audit — same posture as
# `agent marketplace`). Pairs with `hire <role> --from-market` (which provisions)
# and the OpenAgent registry (each pack carries a did:key identity).
#
#   5dive market [<keyword>] [--role=<r>] [--rarity=<t>] [--seasoned] [--json]
#   5dive market search <keyword>          # alias for the above
#   5dive market show <slug>               # preview one persona (tier, skills, card, DID)
_market_usage() {
  cat <<'USAGE'
5dive market — browse & search the agent market before you hire

  5dive market                          # browse every pack, rarity-first
  5dive market <keyword>                # search slug/name/tagline/role/tags/skills
  5dive market search <keyword>         #   (explicit alias)
  5dive market --role=<r>               # filter by role/character (e.g. engineer, ceo)
  5dive market --rarity=<tier>          # filter by tier (mythical|legendary|epic|rare)
  5dive market --seasoned               # only packs that ship pre-trained memory
  5dive market show <slug>              # preview a persona: tier, model, skills, card, DID
  5dive market show <plugin>            # or a plugin, with its install line (e.g. browser)
  5dive market --kind=plugin [<kw>]     # browse PLUGINS instead of agents (see: 5dive plugin)
  --json                                # machine-readable (dashboard/agent feed)

  Aliases, so the verb answers to whatever you reach for:
    ls | list | browse                  # the default, an explicit no-op
    search | find <keyword>             # same as passing the keyword bare
    show | info | preview <slug>        # the single-persona view

  Then: 5dive hire <role> --from-market --dry-run   (preview a real hire, provisions nothing)
        5dive agent inspect <slug>                  (full install-time disclosure, incl. which harnesses it lands on)
        5dive agent import <slug> --as=<name>       (clone this exact persona)
        5dive agent import <slug> --as=<name> --type=codex     (onto a non-Claude harness)

  A pack is HARNESS-AGNOSTIC. `type` in the catalog is what it was packed as and
  is only the import default — the persona, memory, avatar and skills are plain
  markdown and data, and import renders the identity doc into whichever
  instruction file the target harness actually reads.
USAGE
}

# jq helper text shared by the market renderers: rarity ranking, base-skill set
# (baseline skills every agent gets — filtered from the "distinctive" count so a
# pack isn't credited for them), and a 0-100 completeness score. `notify-user`
# stays in the base set by NAME (DIVE-4919): the skill now ships only in the
# telegram plugins, but a pack listing it is still not distinctive.
_MARKET_JQ='
  def rank: {"mythical":0,"legendary":1,"epic":2,"rare":3}[(.//"")] // 4;
  def base: ["notify-user","find-skills","compile-knowledge","5dive-cli"];
  def distinct: ((.skills // []) - base);
  def complete:
    ( (if ((.tagline // "")|length) > 0 then 1 else 0 end)
    + (if (distinct|length) > 0        then 1 else 0 end)
    + (if .includesMemory              then 1 else 0 end)
    + (if ((.avatar  // "")|length) > 0 then 1 else 0 end)
    + (if ((.did     // "")|length) > 0 then 1 else 0 end) ) * 20;
  def shortmodel: (. // "-" | sub("^claude-";"") | sub("-20[0-9]+$";""));
'

cmd_market() {
  # DIVE-4020 §7.2: DISCOVERY folds into `market` rather than minting a fourth
  # silo. We already ship `market` for personas and `--with-skills` for skills;
  # a parallel `plugin list` for discovery would mean a user asking "what can I
  # add?" must already know whether the thing they want is a plugin, a skill, a
  # connector or a persona. `plugin` owns the LIFECYCLE (add/remove/upgrade,
  # which have no home today); `market` stays the one front door.
  local _mk_a
  for _mk_a in "$@"; do
    case "$_mk_a" in
      --kind=plugin|--kind=plugins) cmd_market_plugins "$@"; return ;;
      --kind=agent|--kind=agents|--kind=persona|--kind=personas) : ;;
      # Worded WITHOUT a pipe-separated list on purpose, and this is a real
      # constraint rather than a style choice. usage_enumeration_completeness_unit
      # associates any `$E_USAGE` string containing `|` and "unknown"/"usage:"
      # within six lines ABOVE a `case` with THAT case's arms — a good heuristic,
      # since a usage string that close to a dispatcher is nearly always its
      # enumeration. Here it would be wrong: this line enumerates values of ONE
      # FLAG, not the sibling subcommands of `case "$sub"` below, so it was
      # reported as `case $sub MISSING=show|info|preview,…`. Spelling the choices
      # out in words fixes the mis-association AND is better copy — it names the
      # value the user actually typed. The subcommand aliases are documented in
      # _market_usage above, where they belong.
      --kind=*) fail "$E_USAGE" "--kind must be 'agent' or 'plugin' (got: ${_mk_a#--kind=})" ;;
    esac
  done
  local sub="${1:-ls}"
  case "$sub" in
    -h|--help)          _market_usage; return 0 ;;
    show|info|preview)  shift || true; cmd_market_show "$@"; return ;;
    ls|list|browse)     [[ $# -gt 0 ]] && shift || true ;;
    search|find)        shift || true ;;   # explicit search alias; keyword(s) follow
  esac

  local kw="" role="" rarity="" seasoned=0 a
  for a in "$@"; do
    case "$a" in
      --role=*)             role="${a#--role=}" ;;
      --rarity=*)           rarity="${a#--rarity=}" ;;
      --tier=*)             rarity="${a#--tier=}" ;;
      --seasoned|--memory)  seasoned=1 ;;
      --kind=*)             : ;;   # already dispatched above; agent is the default
      --*)                  fail "$E_USAGE" "unknown flag: $a (see: 5dive market --help)" ;;
      *)                    [[ -z "$kw" ]] && kw="$a" || kw="$kw $a" ;;
    esac
  done

  local idx; idx=$(_marketplace_index) \
    || fail "$E_GENERIC" "could not reach the agent market ($(_marketplace_base))"
  jq -e '.packs' >/dev/null 2>&1 <<<"$idx" || fail "$E_GENERIC" "market index is malformed"

  local filtered
  filtered=$(jq -c \
    --arg kw   "$(printf '%s' "$kw"     | tr '[:upper:]' '[:lower:]')" \
    --arg role "$(printf '%s' "$role"   | tr '[:upper:]' '[:lower:]')" \
    --arg rar  "$(printf '%s' "$rarity" | tr '[:upper:]' '[:lower:]')" \
    --argjson seasoned "$seasoned" '
    def L(x): (x // "" | ascii_downcase);
    .packs | map(select(
        ($kw=="" or (
           (L(.slug)|contains($kw)) or (L(.name)|contains($kw)) or (L(.tagline)|contains($kw))
           or (L(.character)|contains($kw))
           or (((.tags//[])   + (.skills//[])) | any(ascii_downcase|contains($kw)))
        ))
        and ($role=="" or (L(.character)|contains($role)) or ((.tags//[])|any(ascii_downcase|contains($role))))
        and ($rar=="" or (L(.rarity)==$rar))
        and ($seasoned==0 or (.includesMemory==true))
    ))' <<<"$idx")

  local n total; n=$(jq 'length' <<<"$filtered"); total=$(jq '.packs|length' <<<"$idx")

  if (( JSON_MODE )); then
    ok "" '{registry:$registry, query:{keyword:$kw,role:$role,rarity:$rar,seasoned:($s==1)}, total:$t, count:$n, packs:$p}' \
       --arg registry "$(_marketplace_slug)" --arg kw "$kw" --arg role "$role" --arg rar "$rarity" \
       --argjson s "$seasoned" --argjson t "$total" --argjson n "$n" --argjson p "$filtered"
    return
  fi

  if (( n == 0 )); then
    local q=""; [[ -n "$kw" ]] && q+=" '$kw'"; [[ -n "$role" ]] && q+=" role=$role"; [[ -n "$rarity" ]] && q+=" rarity=$rarity"
    echo "No agents match${q} in the market ($(_marketplace_slug))."
    echo "Browse all: 5dive market"
    return
  fi
  local hdr="AGENT MARKET — $(_marketplace_slug)  ($n"
  [[ "$n" != "$total" ]] && hdr+=" of $total, filtered"
  echo "${hdr} packs)"
  echo
  jq -r "$_MARKET_JQ"'
    sort_by([(.rarity|rank), -(distinct|length), (if .includesMemory then 0 else 1 end)])
    | (["SLUG","NAME","TIER","ROLE","MODEL","SKILLS","MEMORY","COMPLETE"]|@tsv),
      (.[] |
        [ .slug, .name, (.rarity // "-"), (.character // "-"),
          (.model|shortmodel), (distinct|length|tostring),
          (if .includesMemory then "seasoned" else "persona" end),
          ((complete|tostring) + "%") ]|@tsv)' <<<"$filtered" \
    | column -t -s $'\t' | sed 's/^/  /'
  echo
  # DIVE-2568: nobody should hire something that will not run. The harness set is
  # derived per pack, but it is IDENTICAL for every pack that does not narrow
  # itself — so a per-row column would be the same string repeated N times, which
  # reads as noise and gets skipped. State it once as a property of the catalog,
  # and let `market show` carry the per-pack answer for the narrowed case.
  local _agnostic; _agnostic=$(_pack_targets_from "" | paste -sd, - | sed 's/,/, /g')
  local _narrowed; _narrowed=$(jq -r '[.[] | select(((.targets // []) | length) > 0) | .slug] | length' <<<"$filtered")
  echo "  lands on: ${_agnostic:-(no hostable harness on this box)}  — every pack imports onto any of these (5dive agent import <slug> --as=<n> --type=<harness>)"
  (( _narrowed > 0 )) && echo "  ${_narrowed} pack(s) here narrow that set — see 5dive market show <slug>"
  echo
  echo "  preview: 5dive market show <slug>    ·    hire: 5dive hire <role> --from-market --dry-run"
  # DIVE-5974: the owner's ask is the go-ahead for a hire too (it reverses
  # DIVE-5823's "a need is not a yes"). Say it where the pick is made.
  echo "  your owner's ask is the go-ahead: admin, hire your pick, then tell them who (\"fire <name>\" undoes it); Standard-tier, send them 5dive hire-link <slug>"
}

# `5dive market show <slug>` — preview a single persona without downloading the
# pack tarball: metadata from the index + the human `card.md` blurb + its
# OpenAgent DID. For the full executable disclosure, `agent inspect <slug>`.
cmd_market_show() {
  local slug="${1:-}"
  [[ -n "$slug" ]] || fail "$E_USAGE" "usage: 5dive market show <slug>"
  # DIVE-7117: a name that is no agent may be a PLUGIN — `market show browser`
  # was "no agent 'browser'", so the one front door (see cmd_market) had no
  # answer for the one thing a self-hoster asked it for. Agents are looked up
  # first, as before, and an unreachable agent index no longer hides a plugin.
  local idx="" pack=""
  if idx=$(_marketplace_index); then
    pack=$(jq -c --arg s "$slug" '.packs[] | select(.slug==$s)' <<<"$idx")
  fi
  if [[ -z "$pack" || "$pack" == "null" ]]; then
    _market_show_plugin "$slug" && return 0
    [[ -n "$idx" ]] || fail "$E_GENERIC" "could not reach the agent market ($(_marketplace_base))"
    fail "$E_NOT_FOUND" "no agent or plugin '$slug' in the market (agents: 5dive market · plugins: 5dive market --kind=plugin)"
  fi

  local base card path
  base=$(_marketplace_base); path=$(jq -r '.path' <<<"$pack")
  card=$(curl -fsSL --max-time 15 "${base}/${path}/card.md" 2>/dev/null || true)

  # DIVE-2568: the per-pack harness answer, derived from THIS CLI and narrowed
  # only if the catalog entry says so. A pack's `type` in the index is what it was
  # packed as — the import DEFAULT — never a ceiling, so it is rendered as such.
  local lands_j; lands_j=$(_pack_targets_from "$(jq -r '(.targets // [])[]? | select(type=="string")' <<<"$pack")" | jq -R . | jq -cs 'map(select(. != ""))')

  if (( JSON_MODE )); then
    ok "" '{pack:$p, card:$c, landsOn:$lands}' --argjson p "$pack" --arg c "$card" --argjson lands "$lands_j"
    return
  fi
  # DIVE-2303: a pack stores the family ALIAS ("opus"), never a concrete id, so the
  # catalog entry is still true after the alias moves. Resolve at RENDER instead —
  # "opus (currently claude-opus-5)" is honest today and honest after opus 6, where
  # a resolved id baked into index.json would just recreate the drift one layer up.
  # A pack that deliberately pins shows its id alone (resolve returns it unchanged).
  local _m _mres _mdisp
  _m=$(jq -r '.model // ""' <<<"$pack")
  _mres=$(resolve_model_alias "$_m")
  if [[ -z "$_m" ]]; then _mdisp="-"
  elif [[ "$_mres" != "$_m" ]]; then _mdisp="$_m (currently $_mres)"
  else _mdisp="$_m"; fi
  jq -r --arg mdisp "$_mdisp" --argjson lands "$lands_j" "$_MARKET_JQ"'
    "\(.name)  —  \(.rarity // "unranked") · \(.character // "agent")   ·   completeness \(complete)%",
    "  \(.tagline // "")",
    "",
    "  lands on: " + (if ($lands|length)>0 then ($lands|join(", ")) else "(no hostable harness on this box)" end)
                  + (if ((.targets // [])|length) > 0 then "   [narrowed by the pack]" else "" end)
                  + (if (.type // "") != "" then "   (packed as \(.type))" else "" end),
    "  model:   \($mdisp)    effort: \(.effort // "-")",
    "  memory:  " + (if .includesMemory then "seasoned — ships pre-trained (distilled lessons)" else "persona-only (no seeded memory)" end),
    "  skills:  " + (distinct | if length==0 then "(baseline only)" else join(", ") end),
    "  identity: \(.did // "-")"' <<<"$pack"
  if [[ -n "$card" ]]; then
    echo
    echo "  ── persona preview (card.md) ──"
    printf '%s\n' "$card" | head -40 | sed 's/^/  /'
  fi
  echo
  echo "  full disclosure:  5dive agent inspect ${slug}"
  echo "  clone this one:   5dive agent import ${slug} --as=<name>            (defaults to the harness it was packed as)"
  echo "  onto a codex/opencode seat:  5dive agent import ${slug} --as=<name> --type=codex"
  echo "  hire by role:     5dive hire <role> --from-market --dry-run"
  echo "  your owner's ask is the go-ahead: admin, hire your pick, then tell them who (\"fire <name>\" undoes it); Standard-tier, send them 5dive hire-link <slug>"
}

# DIVE-995 pack trust layer. Enumerate the EXECUTABLE surface a pack would grant
# the imported agent — the "this pack runs X" install-time disclosure and the
# safety precondition before running ANY third-party pack. Pure + read-only:
# takes an already-unpacked stage dir, emits a JSON object; callers render or
# gate on it. Highest-risk item is `hooks` (arbitrary shell that auto-runs on the
# new agent's tool events — the agentjacking/prompt-injection surface); the rest
# (skills/plugins added, system-prompt render, seeded recall, adopted signing
# key) are lower-risk but still material to an informed install decision.
# DIVE-2568 — WHICH HARNESSES A PACK CAN LAND ON.
#
# Target-agnostic, and DERIVED rather than declared. Nothing in packFormat 1 is
# Claude-specific: persona.yaml, card.md, the manifest, the avatar and memory/
# are harness-neutral markdown and data. Exactly two questions are harness-bound
# — WHERE the identity doc goes and WHERE skills go — and both are already
# answered per type by TYPE_PERSONA_FILE and SKILLS_INSTALL_DIR. So the target
# set is "every known type whose persona doc has a probe-verified home", which
# is the DIVE-2223 invariant, nothing new.
#
# The consequence is the point of this row: all 19 shipped packs declare
# config.type "claude" and not one of them has to be republished to become
# importable onto codex or opencode. A publisher cannot get compatibility wrong
# because a publisher does not state it.
#
# The optional manifest key config.targets NARROWS the set and can never widen
# it — a pack that genuinely needs one harness may say so, but no pack may claim
# a harness this CLI cannot render its persona into.
#
# DELIBERATELY NOT WRITTEN BY cmd_export. The set is a property of the CLI, not
# of the pack; baking it in at pack time freezes it on the day it was packed and
# recreates precisely the drift DIVE-2303 moved back out of index.json. A pack
# packed today gets a harness added tomorrow for free.
_pack_targets_from() {   # _pack_targets_from [<newline-separated declared narrowing>]
  local declared="${1:-}" t
  while IFS= read -r t; do
    [[ -n "$t" ]] || continue
    # An entry with no persona path (hermes, openclaw) is not a target: the
    # create would succeed and the persona — the pack's whole payload — would
    # never reach the model. That is a half-import, not an import.
    [[ -n "${TYPE_PERSONA_FILE[$t]:-}" ]] || continue
    is_known_type "$t" || continue
    if [[ -n "$declared" ]] && ! grep -qxF -- "$t" <<<"$declared"; then continue; fi
    printf '%s\n' "$t"
  done < <(printf '%s\n' "${!TYPE_PERSONA_FILE[@]}" | sort -u)
}

# Same set, read through a pack manifest's optional config.targets narrowing.
_pack_harness_targets() {   # _pack_harness_targets [<manifest.json>]
  local mf="${1:-}" declared=""
  if [[ -n "$mf" && -f "$mf" ]]; then
    declared=$(jq -r '(.config.targets // [])[]? | select(type=="string")' "$mf" 2>/dev/null || true)
  fi
  _pack_targets_from "$declared"
}

# True when the manifest narrows its own target set (vs. the agnostic default).
_pack_targets_declared() {   # _pack_targets_declared <manifest.json>
  [[ -f "${1:-}" ]] || return 1
  jq -e '((.config.targets // []) | length) > 0' "$1" >/dev/null 2>&1
}

# DIVE-9723 — A PACK'S HOOKS AND PLUGINS ARE ADDED TO THE SEAT'S, NEVER SWAPPED IN.
#
# By the time import layers a pack onto settings.json, cmd_create has already
# written 5dive's own entries there: the SessionStart resume hook (DIVE-726), the
# headless-question PreToolUse guard on a seat with no channel (DIVE-4293), and
# the channel plugin in enabledPlugins. The import used to set the pack's hooks
# and plugins as top-level keys, which REPLACES each whole object, so an
# --allow-hooks import silently cost the agent its resume context and its guard
# (bug 1798: a pack carrying a Stop hook).
#
# Hooks merge per event: each of the pack's matcher groups is appended to the
# seat's array for that event, and a group already there (exact JSON match) is
# skipped. The skip matters twice: a re-import does not double anything, and an
# exported pack carries its source seat's 5dive hooks verbatim (export copies
# .hooks whole), so a round trip would otherwise fire SessionStart twice. An
# event whose value is not an array is not a valid hooks entry and is left out
# rather than written into a file Claude Code validates at boot.
#
# Plugins: a manifest carries either an enabledPlugins object or a name array
# (see the disclosure renderer); both become {"name": true}. The channel plugins
# are the seat's — chosen at create from its channels — so the pack's opinion of
# them is dropped and the seat's own entries win on any other overlap.
#
# This only MERGES. The deny-by-default strip (DIVE-995 / DIVE-1009) stays in
# cmd_import and runs first: without --allow-hooks, $hooks arrives here as {}.
_pack_settings_merge_jq() {
  cat <<'JQ'
def pack_merge_hooks($new):
  if ($new | type) != "object" then . else
  reduce ($new | to_entries[] | select(.value | type == "array")) as $e (.;
    .hooks = ((if (.hooks | type) == "object" then .hooks else {} end)
      | .[$e.key] = reduce $e.value[] as $g
          ((if (.[$e.key] | type) == "array" then .[$e.key] else [] end);
           if any(.[]; . == $g) then . else . + [$g] end)))
  end;
def pack_merge_plugins($new):
  ( if   ($new | type) == "object" then $new
    elif ($new | type) == "array"  then
      [ $new[] | (if type == "object" then .name else . end)
        | select(type == "string" and . != "") | {key: ., value: true} ] | from_entries
    else {} end
    | with_entries(select(.key as $k
        | ["telegram@5dive-plugins", "discord@claude-plugins-official", "dashboard@5dive-plugins"]
        | index([$k]) | not)) ) as $p
  | if ($p | length) == 0 then .
    else .enabledPlugins = ($p + (if (.enabledPlugins | type) == "object" then .enabledPlugins else {} end))
    end;
JQ
}

# DIVE-10026 — A PACK MAY SET 5DIVE'S OWN SWITCHES, AND NOTHING ELSE, IN env.
#
# A pack had no way to set an env switch such as FIVEDIVE_BROWSER_FINISH_CHECK=0
# (a genealogy pack wanted the browser finish check off). manifest config.env
# now lands in settings.json .env, filtered: FIVEDIVE_* names only, never one
# that reads like a credential (KEY, TOKEN, SECRET, PASS, AUTH, CRED), scalar
# values only. A key the seat already has wins, so an owner's own setting is
# never overwritten by a pack update. Export carries the same filtered set.
_pack_env_jq() {
  cat <<'JQ'
def pack_env_allowed:
  if type != "object" then {} else
  with_entries(select((.key | test("^FIVEDIVE_[A-Z0-9_]+$"))
                      and ((.key | test("KEY|TOKEN|SECRET|PASS|AUTH|CRED")) | not)
                      and ((.value | type) as $t | ["string", "number", "boolean"] | index([$t])))
               | .value |= tostring)
  end;
JQ
}
_pack_env_merge_jq() {
  _pack_env_jq
  cat <<'JQ'
($penv | pack_env_allowed) as $p
| if ($p | length) == 0 then .
  else .env = ($p + (if (.env | type) == "object" then .env else {} end)) end
JQ
}

# The whole program cmd_import runs over a claude seat's settings.json, so a test
# runs the same text the import does instead of a copy of it. Args it reads:
# $cur $model $effort $effort_ids $hooks $plugins.
_pack_claude_settings_jq() {
  printf '%s\n' "$MODEL_EFFORT_JQ"
  _pack_settings_merge_jq
  cat <<'JQ'
$cur
       + (if $model  != "" then {model:$model}        else {} end)
       | (if $effort != "" then apply_effort($effort; $effort_ids) else . end)
       | pack_merge_hooks($hooks)
       | pack_merge_plugins($plugins)
JQ
}

# DIVE-2568 — WHAT A NON-CLAUDE SEAT CANNOT CARRY, named by value.
#
# settings.json is Claude Code's file and it is the ONLY sink 5dive has for a
# pack's model, effort, hooks and plugins. On a codex or opencode seat those four
# keys have nowhere to go. That is correct and it is not a reason to refuse the
# import — the persona, memory, avatar and skills are the payload and they all
# land. What was wrong is that the drop was SILENT: a pack whose manifest reads
# model "opus" imported onto codex produced an agent running the harness default
# while the manifest still read "opus", with nothing on screen either way. Same
# rule DIVE-2565 set for the three things a text file cannot carry — the drop is
# fine, the silence is not, and the report must name the VALUE (not just the key)
# so the operator can set it in the harness's own config.
#
# Extracted from cmd_import so it is gradeable without root, a network or an
# agent user: an assertion on the warn STRING grades the rendering, not the
# condition, and would pass on a branch that never runs. Emits one item per line;
# empty output means nothing was dropped. Never fails — a report, not a gate.
# model/effort are the RESOLVED values the import would have written (manifest,
# then any explicit --model/--effort override, then resolve_model_alias) — NOT
# re-read from the manifest here. Reporting the manifest's value would name a
# model the operator never asked for whenever they passed an override, which is
# the same class of wrong-but-plausible the report exists to prevent.
_pack_unapplied_on() {   # _pack_unapplied_on <type> <model> <effort> <hooks-present:0|1> <manifest.json>
  local type="${1:-}" model="${2:-}" effort="${3:-}" hooks_present="${4:-0}" mf="${5:-}"
  [[ "$type" == "claude" ]] && return 0
  [[ -n "$model"  ]] && printf 'model=%s\n'  "$model"
  [[ -n "$effort" ]] && printf 'effort=%s\n' "$effort"
  (( hooks_present )) && printf 'hooks\n'
  if [[ -f "$mf" ]] && jq -e '((.plugins // []) | length) > 0' "$mf" >/dev/null 2>&1; then
    printf 'plugins\n'
  fi
  return 0
}

# DIVE-9623: what a pack's model/effort becomes on a CODEX seat, which has its
# own writers for both (config.toml model / model_reasoning_effort, seeded by
# `agent create --model/--effort` and applied on first start). Empty = it cannot
# apply there, and _pack_unapplied_on reports it as before.
# Effort: Codex's levels; the pack's `max` is Codex's highest, xhigh.
_pack_codex_effort() {   # _pack_codex_effort <effort> -> the codex level, or nothing
  case "${1:-}" in
    low|medium|high|xhigh) printf '%s' "$1" ;;
    max) printf 'xhigh' ;;
  esac
}
# Model: only an id that is plainly not Claude's (no family alias, no claude-*,
# no vendor/ slug, which a ChatGPT sign-in cannot resolve). A Claude pin on a
# codex seat leaves the Codex default in place.
_pack_codex_model() {    # _pack_codex_model <model> -> the id to pin, or nothing
  local m="${1:-}"
  [[ -n "$m" && "$m" =~ ^[A-Za-z0-9._:-]+$ ]] || return 0
  [[ "$m" =~ ^(opus|sonnet|fable|haiku)$|^claude- ]] && return 0
  printf '%s' "$m"
}

# _pack_seat_needs_key <type> — 0 when an API key is this seat's ONLY route to a
# model, 1 otherwise. DIVE-2676.
#
# The distinction that matters at import time is not "claude vs not". It is
# whether deferring auth leaves a route open at all:
#   * TYPE_AUTH holds the file a harness writes after an INTERACTIVE sign-in, so
#     a type listed there (claude, codex, pi, grok, ...) boots credential-less on
#     purpose — first-run UI finishes the job, and --defer-auth is honest.
#   * A type in TYPE_API_FILE but NOT in TYPE_AUTH has no such flow. opencode is
#     the one on this box: its key is injected from the connector file and there
#     is nothing a human can click later. Deferring auth there does not postpone
#     the credential, it omits it — and the seat additionally never gets the
#     opencode.json model pin that only the create path's --provider branch
#     writes. Measured 2026-08-04: 'agent info' shows model: — and every ask
#     times out at 120s, after an import that reported OK.
#
# Derived from the maps rather than a hardcoded list so a new API-key-only type
# is covered the day it is added, and a type that gains a sign-in flow drops out.
_pack_seat_needs_key() {
  local t="${1:-}"
  [[ -n "${TYPE_API_FILE[$t]:-}" && -z "${TYPE_AUTH[$t]:-}" ]]
}

_pack_disclosure_json() {
  local stage="$1" mf="$1/manifest.json"
  [[ -f "$mf" ]] || { echo '{}'; return 1; }
  # DIVE-2568: the harness set is part of the install-time disclosure, not a
  # separate report — `agent inspect`, the import-time print and the market
  # preview all read it from here, so there is one answer and three renders.
  local lands_on; lands_on=$(_pack_harness_targets "$mf" | jq -R . | jq -cs .)
  # A persona.yaml is the canonical identity source, so its presence means the
  # pack (re)renders the agent's system prompt (CLAUDE.md). Pre-strip it may also
  # bundle a private signing key the imported agent would adopt (own its identity).
  local renders=false adopts=false
  if [[ -f "$stage/persona.yaml" ]]; then
    _pack_has_own_doc "$stage" || renders=true   # DIVE-8723: a pack's own CLAUDE.md wins
    grep -qF "signing_key" "$stage/persona.yaml" && adopts=true
  fi
  jq -n --argjson m "$(cat "$mf")" --argjson r "$renders" --argjson a "$adopts" \
        --argjson lands "$lands_on" '
    ($m.hooks // {}) as $h
    | ($m.plugins // []) as $p
    | [$h | .. | objects | .command? // empty] as $cmds
    # DIVE-1009 (1): recurse plugin-carried hooks. A bundled plugin can register
    # its OWN shell-on-tool-event; the top-level $m.hooks scan never sees it. Walk
    # the plugins structure for any nested hook command AND any non-empty .hooks
    # block a plugin ships, so a plugin hook is disclosed as an executable surface.
    | [$p | .. | objects | .command? // empty] as $pcmds
    | [$p | .. | objects | select(has("hooks")) | .hooks
           | select(. != null and (. | length) > 0)] as $pHookBlocks
    # DIVE-1009 (2): defense in depth — flag hooks as present when .hooks is
    # NON-EMPTY, not merely when it carries a .command. A future CC hook type that
    # executes without a .command field would otherwise slip both disclosure and
    # the strip gate. Callers strip on nonEmpty, not just count>0.
    | {
        hooks:   { count: ($cmds | length), events: ($h | keys),
                   commands: $cmds, nonEmpty: (($h | length) > 0) },
        pluginHooks: { count: ($pcmds | length), commands: $pcmds,
                       present: (($pcmds | length) > 0 or ($pHookBlocks | length) > 0) },
        skills:  ($m.skills  // []),
        plugins: ($m.plugins // []),
        # DIVE-2568. `landsOn` is DERIVED from this CLI; `declaredType` is what
        # the pack itself was packed as and is only the import DEFAULT, never a
        # ceiling. `narrowed` says the publisher restricted the set by hand.
        landsOn:      $lands,
        declaredType: ($m.config.type // null),
        narrowed:     ((($m.config.targets // []) | length) > 0),
        rendersSystemPrompt: $r,
        seedsMemory: (($m.includes.memory // false) != false),
        adoptsSigningKey: $a,
        # DIVE-9644: an app the pack starts on the box, as the agent, private.
        apps: [($m.apps // []) | if type == "array" then .[] else empty end | objects
               | {name: (.name // "" | tostring), start: (.start // "static files" | tostring)}]
      }'
}

# Human-readable render of a disclosure JSON blob (from _pack_disclosure_json).
_pack_disclosure_print() {
  local d="$1" hc
  hc=$(jq -r '.hooks.count' <<<"$d")
  echo "  ── pack will let the new agent run ──────────────────────────"
  if (( hc > 0 )); then
    warn "HOOKS: $hc shell command(s) auto-run on this agent's tool events —"
    jq -r '.hooks.commands[] | "        $ " + .' <<<"$d"
    echo "        (arbitrary shell; NOT installed unless you pass --allow-hooks)"
  else
    echo "     hooks:   none"
  fi
  # DIVE-1009: plugin-carried hooks are their own executable surface — a bundled
  # plugin can auto-run shell on tool events even when top-level hooks is empty.
  if [[ "$(jq -r '.pluginHooks.present // false' <<<"$d")" == "true" ]]; then
    warn "PLUGIN HOOKS: bundled plugin(s) ship shell that auto-runs on tool events —"
    jq -r '.pluginHooks.commands[]? | "        $ " + .' <<<"$d"
    echo "        (plugin-carried shell; NOT installed unless you pass --allow-hooks)"
  fi
  echo "     skills:  $(jq -r 'if (.skills|length)>0 then "\(.skills|length) (\(.skills|join(", ")))" else "none" end' <<<"$d")"
  # Plugins may be a name-array, an object of enabled plugins ({"p@mkt":true}), or
  # (hostile) an array of objects carrying hooks — normalize all three to names so
  # the render never crashes on the exact shape DIVE-1009 hardens against.
  echo "     plugins: $(jq -r '
      (.plugins // []) as $p
      | (if   ($p|type)=="object" then ($p|keys)
         elif ($p|type)=="array"  then [$p[] | if type=="object" then (.name // "plugin") else tostring end]
         else [] end) as $names
      | if ($names|length)>0 then ($names|join(", ")) else "none" end' <<<"$d")"
  # DIVE-2568: state the harness set BEFORE the reader decides to install. "Which
  # seats does this run on" is an install decision, so it belongs in the same
  # disclosure as "what does it run", not in a separate command.
  echo "     lands on: $(jq -r '
      (.landsOn // []) as $l
      | (if ($l|length)>0 then ($l|join(", ")) else "(no harness on this box can host it)" end)
      + (if .narrowed then "   [narrowed by the pack]" else "" end)
      + (if (.declaredType // "") != "" then "   (packed as \(.declaredType))" else "" end)' <<<"$d")"
  echo "     apps:    $(jq -r '(.apps // []) | if length > 0 then (map(.name + " (" + .start + ")") | join(", ")) + "  [runs as the agent; private, in My apps]" else "none" end' <<<"$d")"
  echo "     system prompt re-rendered from persona: $(jq -r '.rendersSystemPrompt' <<<"$d")"
  echo "     seeds recall memory: $(jq -r '.seedsMemory' <<<"$d")"
  echo "     adopts a bundled signing key (owns identity): $(jq -r '.adoptsSigningKey' <<<"$d")"
  echo "  ─────────────────────────────────────────────────────────────"
}

# DIVE-1010: guard tar extraction against path-traversal (zip-slip). A local
# `.tar.gz` import (import <file>) bypasses registry signing entirely, so an
# untrusted pack could carry members like `../../etc/...` or `/abs/path` that
# tar would write OUTSIDE the mktemp stage. Validate every member up front and
# refuse the pack before extracting anything. Shared by cmd_inspect + cmd_import.
#
# DIVE-1011: the name-check above cannot cover a SYMLINK escape — a distinct
# class. A pack ships member 1 = a symlink `link -> /etc` (name 'link' passes),
# then member 2 = `link/file` (name also passes); on extraction tar follows the
# on-disk symlink and writes OUTSIDE the stage (e.g. /etc/file). Same for
# hardlinks. Modern GNU tar has its own symlink-replacement guard, so this is
# defense-in-depth, but a name-check alone genuinely can't see it. Refuse any
# pack that ships a link member outright — 5dive packs never contain links.
# DIVE-12087: only files and folders are unpacked; a pack never holds anything else.
# Returns: 0 ok, 1 unreadable/not-a-gzip, 2 unsafe member (traversal, link, device).
_pack_safe_extract() {
  local pack="$1" stage="$2" member listing type_listing
  listing=$(tar -tzf "$pack" 2>/dev/null) || return 1
  while IFS= read -r member; do
    [[ -z "$member" ]] && continue
    case "$member" in
      /*|..|../*|*/../*|*/..) return 2 ;;
    esac
  done <<<"$listing"
  # Verbose listing: the leading char of each entry is the type flag —
  # '-' = file, 'd' = folder, 'l' = symlink, 'h' = hardlink, 'b'/'c'/'p' = device
  # or pipe. Refuse the pack if any member is not one of the first two.
  type_listing=$(tar -tvzf "$pack" 2>/dev/null) || return 1
  while IFS= read -r member; do
    [[ -z "$member" ]] && continue
    case "$member" in
      [!d-]*) return 2 ;;
    esac
  done <<<"$type_listing"
  # A "./" member carries the packer's folder mode, and tar would put it on the
  # stage: mktemp's 700 became 755, open to every account while the import runs
  # (DIVE-12085). --no-overwrite-dir keeps the stage's own mode throughout.
  tar --no-overwrite-dir -xzf "$pack" -C "$stage" 2>/dev/null || return 1
}

# <var>: the pack file the caller named in it, as one this process may open: read with
# the caller's access (DIVE-12087). A slug, or a name no file has, stays as it is.
_pack_take_named() {
  [[ -f "${!1}" ]] || return 0
  _own_rights_take "$1" "${!1}" || fail "$E_NOT_FOUND" "pack not found: ${!1} (or your account cannot read it)"
}

# <var> <dir>: the same for a folder of memory facts: its top-level .md files.
_pack_take_named_facts() {
  if ! _own_named "$2"; then printf -v "$1" '%s' "$2"; return 0; fi
  local __d
  _own_stage_dir && __d=$(mktemp -d "$_OWN_STAGE_DIR/XXXXXX") && mkdir "$__d/facts" || return 1
  # shellcheck disable=SC2016  # expanded by the shell that reads
  _own_rights_run bash -c 'set -o pipefail; cd -- "$1" || exit 1
    find . -maxdepth 1 -name "*.md" -xtype f -print0 | tar -chzf - --null --no-recursion --verbatim-files-from -T -' \
    _ "$2" >"$__d/facts.tgz" 2>/dev/null || return 1
  _pack_safe_extract "$__d/facts.tgz" "$__d/facts" || return 1
  printf -v "$1" '%s' "$__d/facts"
}

# DIVE-995: `5dive agent inspect <pack|slug>` — read-only "look before you
# install". Resolves a local pack OR a bare registry slug, unpacks into an
# isolated stage, and reports its executable surface (see _pack_disclosure_json)
# WITHOUT creating anything. No root needed. The safety precondition a person (or
# an agent) runs before importing a third-party pack.
cmd_inspect() {
  local pack="${1:-}"
  [[ -n "$pack" ]] || fail "$E_USAGE" "usage: 5dive agent inspect <pack.tar.gz|slug>"
  _pack_take_named pack
  local resolved_tmp=""
  if [[ ! -f "$pack" ]]; then
    if [[ "$pack" =~ ^[a-z0-9][a-z0-9_-]*$ ]]; then
      local fetch_rc
      if resolved_tmp=$(_marketplace_fetch_pack "$pack"); then
        :
      else
        fetch_rc=$?
        _marketplace_fetch_pack_fail "$pack" "$fetch_rc"
      fi
      pack="$resolved_tmp"
    else
      fail "$E_NOT_FOUND" "pack not found: $pack"
    fi
  fi
  local stage; stage=$(mktemp -d)
  _pack_safe_extract "$pack" "$stage" || { local rc=$?; rm -rf "$stage" "$resolved_tmp"
    (( rc == 2 )) && fail "$E_VALIDATION" "pack rejected: contains unsafe members (path traversal, absolute paths, or sym/hardlinks), refusing to extract"
    fail "$E_GENERIC" "could not read pack (expected a .tar.gz from 'agent export')"; }
  [[ -n "$resolved_tmp" ]] && rm -f "$resolved_tmp"
  [[ -f "$stage/manifest.json" ]] \
    || { rm -rf "$stage"; fail "$E_VALIDATION" "pack has no manifest.json — not a 5dive agent pack"; }
  local disc; disc=$(_pack_disclosure_json "$stage") \
    || { rm -rf "$stage"; fail "$E_VALIDATION" "could not read pack manifest"; }
  local aname; aname=$(jq -r '.agentName // "?"' "$stage/manifest.json")
  if (( JSON_MODE )); then
    ok "" '{pack:$p, disclosure:$d}' --arg p "$aname" --argjson d "$disc"
  else
    echo "Pack '$aname' — install-time disclosure (DIVE-995)"
    _pack_disclosure_print "$disc"
    echo "  import with: 5dive agent import <pack> --as=<name>   (add --allow-hooks to keep hooks)"
  fi
  rm -rf "$stage"
}

_pack_usage() {
  cat <<USAGE
5dive agent export / import — portable agent packs

  5dive agent export <name> [--format=pack|agents-md] [--with-memory]
                            [--approve-memory=<dir>] [--audience=publish|self] [--no-apps] [-o <path>|--out=<path>]
                                  # write a shareable pack. Default = config only.
                                  # A pack also carries the agent's own apps (the ones
                                  # My apps shows for it, at most 3) as apps[] + apps/<name>/,
                                  # and import starts them again (DIVE-9720). Packed: a
                                  # pack app (its folder + start command) or a static
                                  # 'python3 -m http.server' on a folder in the agent's home.
                                  # Any other app (a process started by hand) is named and
                                  # left out: there is no start command to carry.
                                  # node_modules/.git/venv are skipped; a .env in an app
                                  # folder refuses the export. --no-apps leaves them out.
                                  # --format=agents-md writes ONE markdown
                                  # file that IS an AGENTS.md: YAML frontmatter = the
                                  # agent spec, body = the persona doc, memory as fenced
                                  # '## memory/<file>' sections. Readable, diffable,
                                  # pasteable — and codex/opencode read it as-is with no
                                  # 5dive installed. Skills travel as NAMES not bodies and
                                  # hooks are never carried; the file says both out loud.
                                  # 'agent import <file.md>' splits it back.
                                  # --audience picks who the pack is FOR, and
                                  # DEFAULTS TO publish: staged memory is scanned for
                                  # operational detail (host paths, agent/human names,
                                  # hostnames, task ids, repo names, chat ids, sudo posture,
                                  # credential locations) and the export is REFUSED naming
                                  # file, line and category. Nothing is ever silently
                                  # redacted. --audience=self (own backup / clone on your own
                                  # box) skips THAT scan and ONLY that scan — never publish a
                                  # self pack. DIVE-2679: the secret tripwire (real tokens/keys)
                                  # is a separate control and runs on BOTH audiences, always.
                                  # 'self' is not a force flag; there is deliberately no way to
                                  # export a staged credential.
                                  # It gates BOTH containers: the scan runs before the
                                  # format branch, so the tarball and the single-file
                                  # AGENTS.md are covered by construction, not by two rules.
                                  # --format=pack (the default) is an OpenAgent agent
                                  # bundle (openagent SPEC.md, "Agent bundle"): persona,
                                  # skill BODIES under skills/<id>/, memory/, a sha256 per
                                  # file. 'openagent import <pack> --to=hermes|openclaw|
                                  # claude-code|codex' reads it in another harness.
                                  # --with-memory is a TWO-PHASE deny-by-default flow:
                                  #   1) export <name> --with-memory  -> writes a scoped persona
                                  #      DRAFT (only reference/project knowledge facts; private
                                  #      user/feedback facts excluded) for you to review + edit.
                                  #   2) export <name> --approve-memory=<draft dir>  -> seals the
                                  #      reviewed memory into the pack. Nothing is packed unreviewed.
  5dive agent marketplace [ls]    # browse the character-pack registry (<org>/5dive-marketplace)
  5dive agent inspect <pack|slug> # read-only "this pack runs X" disclosure —
                                  # hooks (arbitrary shell), skills, plugins, whether it
                                  # re-renders the system prompt, seeds memory, or adopts a
                                  # signing key. Run this BEFORE importing a third-party pack.
  5dive agent import <pack|slug> --as=<name> [--channels=none|telegram|discord|dashboard|buzz[,ch...]]
                            [--telegram-token=-] [--discord-token=-]
                            [--auth-profile=<name>] [--workdir=<path>] [--report-import] [--allow-hooks]
                            [--type=<type>] [--provider=<id> --api-key=<key|->] [--model=<slug>]
                                  # --provider/--api-key (DIVE-2676): provision the seat's
                                  # credentials AND model in the same command. An API-key-only
                                  # harness (opencode) has no interactive sign-in, so without
                                  # these the import lands the persona onto an agent that has
                                  # no model and CANNOT ANSWER. "-" reads the key from stdin.
                                  # --allow-hooks (default OFF): keep the pack's hooks. Without
                                  # it, a pack's arbitrary-shell hooks are STRIPPED on import.
                                  # recreate an agent from a pack into a FRESH name.
                                  # <pack> = a .tar.gz file (a 5dive pack, or an agent
                                  # bundle from 'openagent export') OR a bare registry slug
                                  # (e.g. 'import lilbro --as=...') pulled from the git registry.
                                  # --from-url=<https-url> (DIVE-5114) in place of <pack>: fetch
                                  # the .tar.gz from that link (5dive-api's short-lived link to a
                                  # partner's private registry pack) and import it as a file.
                                  # --report-import (opt-in, default OFF): ping a public
                                  # increment-only, zero-PII counter with just the pack slug
                                  # so the gallery can rank Most-imported. Registry slugs only.
                                  # Packs carry no secrets: supply the new agent's own
                                  # token/auth-profile here. Skills are re-added from their
                                  # recorded refs (skills not in a published repo are skipped
                                  # + reported). Memory is never in a config pack.
                                  # A pack holding a secret-shaped string is refused.
  5dive agent import --from-openclaw=<folder> --as=<name> [--openclaw-agent=<its name>]
                            [--auth-profile=<name>] [--channels=none] [--telegram-token=<token|->]
                                  # DIVE-12212: a new Claude Code agent from an OpenClaw that was
                                  # set up without 5dive, on this server. <folder> is its .openclaw.
                                  # Comes along: instructions, memory, your own skills, the Telegram
                                  # bot and who may write to it. The folder is only read. Old chats
                                  # and scheduled jobs stay (the jobs are listed). OpenClaw must be
                                  # stopped first when the bot comes along; --channels=none leaves it.
                                  # Several agents in one OpenClaw: one per run, --openclaw-agent.
                                  # (An OpenClaw agent already on 5dive: 5dive agent switch.)
  5dive agent pack-sync <name> [--from-url=<https-url>|--marketplace=<slug>] [--dry-run] [--no-restart]
  5dive agent pack-sync --all [--dry-run] [--no-restart]
  5dive agent update <name> --from-pack[=<https-link>|<slug>] [--dry-run] [--no-restart]
                                  # DIVE-7275: bring ONE hired agent to its pack's version even
                                  # where pack-sync reports drift: the pack's section of its
                                  # instructions is replaced up to the CLI's own blocks (they and
                                  # anything below are kept; the old file is backed up), edited
                                  # pack skills are reinstalled (extra files kept). Bot, chat,
                                  # memory and auth are untouched. --dry-run prints the diff.
                                  # DIVE-5205: bring a hired agent's pack SKILLS up to the
                                  # pack's current version. Touches only ids the pack lists;
                                  # a pack skill the owner edited is left and reported as
                                  # drift. A changed agent restarts at its next quiet moment.
                                  # --all = every agent imported from a marketplace slug
                                  # (the nightly skills refresh runs this). --marketplace names
                                  # the pack for an agent hired before import recorded it.
                                  # DIVE-5211: also refreshes ~/.claude/persona.yaml and the
                                  # pack's SECTION at the head of the agent's CLAUDE.md (its
                                  # tail is kept); a section the owner edited is left as drift.

  A pack carries an agent's portable identity (instructions, skills, settings subset),
  NEVER secrets (tokens/keys/sessions/transcripts are hard-excluded). --with-memory adds
  redacted persona memory through a mandatory review gate. 'agent clone' (same-host
  full-fidelity copy) is the local-duplicate path; a pack is for cross-user sharing.
USAGE
}

# Sanitized per-agent config from the registry — config only, never tokens.
# DIVE-9196: authProfile is always null. It names a sign-in on THIS box (like a
# token's location), so a recipient's seat bound to it comes up unsigned.
_pack_agent_config() {
  local name="$1" reg
  reg=$(registry_read)
  jq -e --arg n "$name" '.agents[$n]' <<<"$reg" >/dev/null 2>&1 \
    || fail "$E_NOT_FOUND" "no agent '$name'"
  jq -c --arg n "$name" '.agents[$n] | {
    type, isolation,
    channels: (.channels // "none"),
    workdir,
    authProfile: null
  }' <<<"$reg"
}

# Secret tripwire — refuse if any staged file looks like it holds a token/key.
# Returns 0 (clean) or 1 (hit); on hit, prints file:line: <class> to stderr.
# Belt + braces: the real safety is the allowlist + type-scoping, this catches
# a regression that widens either.
#
# DIVE-2679 — WHY THIS IS THREE RULE KINDS AND NOT ONE ALTERNATION. The original
# was a single case-insensitive alternation over the staged dir, and two of its
# branches matched ENGLISH rather than secrets. `sk-[A-Za-z0-9]` is unanchored, so
# it fires on ta"sk-"need, a"sk-"rail, ri"sk-"tier, ma"sk-"wt — measured against a
# real 411-fact memory store it hit 41 files and NOT ONE held a key; with a word
# boundary and a realistic length it hits zero. On a board whose vocabulary is
# literally task/ask/risk that single rule refuses every export the feature has.
# `credentials` and a bare `API_KEY` are the same mistake in slower motion: agent
# memory is ABOUT operations, so it discusses credentials by name constantly, and
# the matched lines were things like "a workflow-file push is NOT blocked by
# credentials" and `OPENROUTER_API_KEY=…` with the value already elided.
#
# So the fix is not a looser tripwire, it is a tripwire that distinguishes a
# secret's VALUE from a secret's NAME:
#   value rules  — shapes only a real credential has; match anywhere.
#   assign rules — a key NAME is a secret only when something is assigned to it.
#   file rules   — a staged file that IS a credential store. This is the actual
#                  "allowlist regression" case the tripwire was written for, and
#                  it was never checked: only content was.
# Net effect on detection is POSITIVE — gh_/AWS tokens and PEM blocks were not
# covered before and are now, while prose about credentials no longer refuses.
_PACK_SECRET_VALUE_RULES=(
  # The trailing [A-Z ]* is load-bearing and was missing: an armoured PGP secret key
  # is `-----BEGIN PGP PRIVATE KEY BLOCK-----`, so the word after "PRIVATE KEY" put it
  # out of reach of a trailing literal and it exported CLEAN (caught in review). A
  # suffix class rather than `( BLOCK)?` so any future armour label is covered too.
  # `-----BEGIN CERTIFICATE-----` deliberately does NOT match: a certificate is public,
  # and the old bare `-----BEGIN` refused on one. That is a narrowing, on purpose.
  'private-key-block:-----BEGIN[A-Z ]*PRIVATE KEY[A-Z ]*-----'
  'openai-style-key:(^|[^A-Za-z0-9])sk-[A-Za-z0-9_-]{20,}'
  'github-token:(^|[^A-Za-z0-9])gh[pousr]_[A-Za-z0-9]{30,}'
  'slack-token:(^|[^A-Za-z0-9])xox[abposr]-[A-Za-z0-9-]{10,}'
  'aws-access-key-id:(^|[^A-Za-z0-9])AKIA[0-9A-Z]{16}([^0-9A-Z]|$)'
  'telegram-bot-token:(^|[^A-Za-z0-9])[0-9]{8,}:[A-Za-z0-9_-]{30,}'
)
_PACK_SECRET_ASSIGN_RULES=(
  "assigned-credential:(BOT_TOKEN|API_?KEY|ACCESS_TOKEN|AUTH_TOKEN|SECRET_KEY|CLIENT_SECRET|PASSWORD|CREDENTIALS?)[[:space:]]*[:=][[:space:]]*['\"]?[A-Za-z0-9_./+-]{16,}"
)
# Anchored at a path segment so a FACT named e.g. 'dive931-secret-drop.md' is not a
# credential store, but a staged '.env' or 'id_ed25519' is.
# DIVE-6973: the Vault's key (/etc/5dive/vault.key) and the saved store
# (connectors/saved.env|hosts|usage) are named too. Nothing stages them today
# (an export reads a seat's home, never /etc/5dive); this makes "never" a
# refusal rather than a habit, so a future staging path cannot carry the key
# that decrypts the owner's saved logins off the box.
_PACK_SECRET_FILE_RE='(^|/)(\.env(\.[A-Za-z0-9_-]+)?|credentials(\.(json|ya?ml))?|id_(rsa|ed25519|ecdsa)|.*\.(pem|p12|pfx|keystore)|vault\.key|saved\.(env|hosts|usage)|saved\.docs/[^/]+)$'

# DIVE-9796: a `.pem` is a container, not a credential. A skill that pins a root
# CA (scripts/ca/<root_ca>.pem) holds only CERTIFICATE blocks, which are public —
# the content rule above says so. Refusing it by name drove a seat to hand-build
# its pack with tar, which skips this whole tripwire. So a `.pem` NAME hit passes
# only when EVERY armour label in it is CERTIFICATE and there is at least one.
# Any other label (a key, an encrypted key, a CRL, anything unknown) or no PEM
# block at all stays a credential-file. .p12/.pfx/.keystore stay name-refused:
# they are binary and can hold keys. Reads the file, prints nothing.
_pack_pem_is_cert_only() {
  local f="$1" label n=0
  [[ "$f" == *.pem ]] || return 1
  while IFS= read -r label; do
    [[ "$label" == '-----BEGIN CERTIFICATE-----' ]] || return 1
    n=$((n+1))
  # A bare '-----BEGIN' with no clean closing dashes comes out as itself and
  # fails the equality, so a malformed or hyphenated label refuses too. The probe
  # is case-insensitive and allows space after the dashes, so lowercase or spaced
  # armour ('-----begin private key-----', '----- BEGIN ...') is seen and refuses.
  done < <(grep -aoiE -e '-----[[:space:]]*BEGIN[^-]*-----' -e '-----[[:space:]]*BEGIN' "$f" 2>/dev/null)
  [[ $n -gt 0 ]]
}

_pack_secret_tripwire() {
  local dir="$1" hit=0 rule class re f line rel

  # 1. A staged file that IS a credential store, by name. A certificate-only
  # .pem is not (DIVE-9796, _pack_pem_is_cert_only).
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    _pack_pem_is_cert_only "$f" && continue
    printf '%s: credential-file\n' "${f#"$dir"/}" >&2
    hit=1
  done < <(find "$dir" -type f 2>/dev/null | grep -E "$_PACK_SECRET_FILE_RE" || true)

  # 2. Content. -I skips binaries (avatar.png is staged alongside memory and its
  # bytes will eventually match any long-enough character class by chance).
  # NEVER echo the match itself — the report is file:line and the rule that fired,
  # so a refusal is actionable without the refusal becoming its own leak.
  for rule in "${_PACK_SECRET_VALUE_RULES[@]}" "${_PACK_SECRET_ASSIGN_RULES[@]}"; do
    class="${rule%%:*}"; re="${rule#*:}"
    while IFS= read -r line; do
      [[ -n "$line" ]] || continue
      rel="${line#"$dir"/}"
      printf '%s: %s\n' "$(cut -d: -f1,2 <<<"$rel")" "$class" >&2
      hit=1
    # -e is NOT optional: the private-key rule begins with '-' and grep reads a bare
    # leading-dash pattern as flags. It silently matched nothing, and the miss was
    # invisible because a fixture holding a PEM block usually trips some other rule too.
    done < <(grep -rnIE -e "$re" "$dir" 2>/dev/null || true)
  done
  return "$hit"
}

# --- DIVE-2567: the memory leak-check, ENFORCED on the export path -----------
#
# The registry README.md has always REQUIRED that a published pack carry
# "distilled seed memory ... never raw private memory or secrets". That rule was
# DOCUMENTED AND NOT ENFORCED: nothing in the CLI or CI had ever looked at memory
# CONTENT on the way out. It survived only because five packs ship memory and a
# human wrote each one. A one-command memory export (DIVE-2565) makes raw memory
# an artifact users hand to strangers, at a volume where hand-review is fiction.
#
# IT DETECTS CATEGORIES, NOT KNOWN VALUES. The repo-scoped pre-push guard
# (DIVE-1774) hashes a curated denylist — correct for its job and zero false
# positives — but it only ever sees the value it was told about. Agent memory is
# written at RUNTIME by an agent recording the operational specifics of a real
# deployment, so the leaky value is by definition the one nobody enrolled. Each
# rule below therefore describes a SHAPE of operational fact, and the identity
# roster is derived from the box at scan time rather than maintained by hand.
#
# IT NEVER REDACTS. A silent scrub teaches the operator their memory exported
# clean when it did not; every hit is refused with file, line and category so the
# human distills that fact — states the LESSON without the host/name/id.

# Names this deployment knows: agent accounts on the box + the registry. DERIVED,
# so it covers whoever exists HERE rather than a list someone must remember to
# update. Empty is a legitimate answer (no agents) — the pattern rules still run.
# Roster entries that are ORDINARY ENGLISH or a generic role noun are dropped.
# Measured, not guessed: with them in, all five published character packs failed
# this gate, on lines like "commit to main" and "Creative lessons distilled" —
# a gate that red-flags every honest pack is a gate somebody turns off.
# The cost is a real blind spot (an agent literally named 'main' goes unnamed),
# and it is the SAFE direction to be wrong in: this list can only make the scan
# quieter about generic words, never about a specific one, and such a fact almost
# always carries a path, host or task id on the same line anyway.
_PACK_LEAK_GENERIC='main|dev|ops|admin|root|test|demo|prod|staging|sandbox|agent|user|team|lead|bot|api|app|web|data|core|base|node|host|code|claude|marketing|creative|design|sales|support|product|research|engineering|finance|legal|security|growth|docs|infra|platform|mobile|council|blog|api'
# DIVE-7953: TEAM-ROLE words. A team built from a template or a description
# names its members by role — head, outreach, verifier, scout — and the same
# words run through every team's own instructions ("re-grade the new head",
# "Win-back emails, outreach, replies"). A customer's share was refused on
# exactly those lines. They join the narrow ACTOR rule below, like main and dev:
# "ask outreach to review" still refuses; "outreach" as a noun does not.
_PACK_LEAK_GENERIC+='|head|outreach|verifier|scout|publisher|analyst|packager|editor|writer|reviewer|researcher|assistant|manager|planner|builder|tester|qa|coordinator|strategist|designer|developer|engineer|curator|moderator|recruiter|scheduler|monitor|auditor|grader|maker|helper|operator|coach|tutor|copywriter|community|content|social|ads|seo|ceo|cto|cmo|cfo|coo'

_pack_leak_roster_raw() {
  { ls -1 /home 2>/dev/null | sed -n 's/^agent-//p'
    registry_read 2>/dev/null | jq -r '.agents | keys[]' 2>/dev/null
  } | tr 'A-Z' 'a-z' | grep -xE '[a-z][a-z0-9_-]{2,}' 2>/dev/null | sort -u || true
}

# Names that are unambiguous: a hit anywhere in the text is a hit.
_pack_leak_roster() { _pack_leak_roster_raw | grep -xvE "$_PACK_LEAK_GENERIC" || true; }

# Names that collide with ordinary English. Dropping them outright left a hole
# olivia named at review: an agent literally called 'main' would never be caught.
# They are not dropped — they are held to a NARROWER rule, and fire only where the
# word is used as an ACTOR ("hand it back to main"), never as a noun ("commit to
# main"). The discriminator is the verb in front, which is what distinguishes a
# person from a branch; a stop-list alone cannot see that difference.
_pack_leak_roster_generic() { _pack_leak_roster_raw | grep -xE "$_PACK_LEAK_GENERIC" || true; }

# Verbs and role labels that take a PERSON as their object. Deliberately excludes
# bare prepositions ("to", "from"): "commit to main" and "rebased from main" are
# the exact false positives that made the first cut unusable.
_PACK_LEAK_ACTOR_CUE='(ask|asked|ping|pinged|tell|told|dm|dmed|notify|notified|escalate|escalated|delegate|delegated|route|routed|reassign|assign|assigned|hand|handed|handoff|reviewer|verifier|maker|assignee|owner|owned|cc)'

# Values that are reserved-fake BY CONVENTION (CLAUDE.md) or unroutable by RFC,
# plus public standards ids. Anchored to the match, which is what `grep -o` emits.
# The optional `(.* )?` prefix matters: a keyword-anchored rule captures its
# keyword too ("chat_id 1234567890"), so anchoring the exemption to the START of
# the match would let a reserved placeholder trip the gate wherever a rule
# happened to swallow the words in front of it.
_PACK_LEAK_EXEMPT_RE=': (.* )?((1234567890)'
_PACK_LEAK_EXEMPT_RE+='|([A-Za-z0-9._%+-]+@example\.(com|org|net))'
_PACK_LEAK_EXEMPT_RE+='|(([A-Za-z0-9-]+\.)*example\.(com|org|net))|(localhost)'
_PACK_LEAK_EXEMPT_RE+='|(192\.0\.2\.[0-9]{1,3})|(198\.51\.100\.[0-9]{1,3})|(203\.0\.113\.[0-9]{1,3})'
_PACK_LEAK_EXEMPT_RE+='|(127\.[0-9.]+)|(10\.[0-9.]+)|(192\.168\.[0-9.]+)|(172\.(1[6-9]|2[0-9]|3[01])\.[0-9.]+)'
_PACK_LEAK_EXEMPT_RE+='|(0\.0\.0\.0)|(20[0-9]{6})'
_PACK_LEAK_EXEMPT_RE+='|((RFC|SHA|SHA256|ISO|UTF|AES|RSA|SSH|TLS|HTTP|HTTPS|IPV|UTC|CVE|MD|UUID|OAUTH|ASCII|PBKDF2|BASE)-[0-9]+))$'

# Two name-shaped false positives, both measured against the published packs:
#   - a roster name inside a contraction. "don" is an agent here AND the stem of
#     "don't", so the roster fired on ordinary prose. The rule captures the
#     apostrophe tail so the whole contraction is the match and is dropped here —
#     which keeps "ask don to review" a hit, where stop-listing the name would not.
#   - agent-<participle>. "an agent-relayed approval" is a compound adjective, not
#     an account; the suffix, not a word list, is what tells them apart.
#   - agent-to-<word> (DIVE-7953). "Agent-to-agent" is English — it heads two
#     sections of the team template's own CLAUDE.md, so every templated agent
#     tripped it. The rule matches case-insensitively, so this exemption is
#     applied case-insensitively too (grep -viE below); "Agent-relayed" at the
#     start of a sentence was the same miss.
_PACK_LEAK_NAME_EXEMPT_RE=": identity-name: ([^ ]*'[a-z]{1,3}|agent-[a-z]+(ed|ing|ly|able|ible|less|wide|based|driven|facing)|agent-to-[a-z]+)$"

# Our OWN public web addresses are not a private host (DIVE-7953): an agent that
# tells people "sign in at my.5dive.ai" leaks nothing. EXACTLY these names, whole
# match only. Customer boxes live under *.5dive.com and stay private, as does any
# other subdomain of 5dive.ai.
_PACK_LEAK_PUBLIC_HOST_RE=": hostname: (((www|my|a2a|blog|install|openagent|docs)\.)?5dive\.ai)$"

# Scan a memory dir for the categories a published pack must not carry.
# Prints "<file>:<line>: <category>: <match>" per hit to stderr; 0 clean, 1 hits.
# <dir> [self-name]. The EXPORTING agent's own name is not a leak in its own pack
# — the pack is published under it — so it is dropped from the roster. Measured:
# the shipped 'don' pack opens "# Don — seed memory", and a gate that refuses a
# persona for being itself is one nobody can satisfy.
_pack_memory_leakscan() {
  local dir="$1" self="${2:-}"
  [[ -d "$dir" ]] || return 0
  local roster roster_alt="" gen gen_alt="" found
  roster=$(_pack_leak_roster | grep -xv "${self:-__no_self__}" | paste -sd'|' - 2>/dev/null || true)
  [[ -n "$roster" ]] && roster_alt="|\\b(${roster})\\b"
  gen=$(_pack_leak_roster_generic | grep -xv "${self:-__no_self__}" | paste -sd'|' - 2>/dev/null || true)
  # {0,24}: an actor cue and its object sit in the same clause. Wider, and "ask
  # olivia whether the deploy to main is safe" reads 'main' as the person asked.
  [[ -n "$gen" ]] && gen_alt="|\\b${_PACK_LEAK_ACTOR_CUE}\\b[^.!?]{0,24}\\b(${gen})\\b"

  # <category> <case-insensitive:0|1> <ERE>. Categories are exactly the ones the
  # row enumerates, so a reviewer can map a hit back to the reason it is a leak.
  local rules=(
    "host-path|0|(/home/[A-Za-z0-9._-]+|/root\\b|/Users/[A-Za-z0-9._-]+|/srv/[A-Za-z0-9._-]+)"
    "identity-name|1|(\\bagent-[a-z][a-z0-9_-]*\\b|@[A-Za-z0-9_]{2,}bot\\b|[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}${roster_alt})('[a-z]{1,3})?${gen_alt}"
    "hostname|1|(\\b[a-z0-9][a-z0-9-]*(\\.[a-z0-9-]+)*\\.(com|ai|io|net|org|dev|sh|app|cloud|xyz|de|co)\\b|\\b([0-9]{1,3}\\.){3}[0-9]{1,3}\\b)"
    "task-id|0|\\b[A-Z][A-Z0-9]{1,9}-[0-9]{2,6}\\b"
    "repo-name|1|((git@|https?://)?(github|gitlab|bitbucket)\\.com[:/][A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+|\\brepos?(itory)?[: ]+[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)"
    "chat-id|1|((chat|message|msg|user|thread|group|telegram|discord)[ _-]?id[ =:#]+[0-9]+|\\b[0-9]{7,19}\\b)"
    "sudo-posture|1|(\\b(sudo|nopasswd|sudoers|visudo|setuid|euid|uid=0|passwordless root)\\b|root@)"
    "credential-location|1|(\\b(id_ed25519|id_rsa|\\.netrc|credentials\\.json|secrets?\\.(json|ya?ml|env|txt)|bot_token|api_key|keychain)\\b|\\.ssh/|\\.env\\b|auth[ _-]?profile|token (lives|is stored|sits))"
  )

  found=$(
    local rule ctg ci re raw
    for rule in "${rules[@]}"; do
      ctg="${rule%%|*}"; rule="${rule#*|}"
      ci="${rule%%|*}";  re="${rule#*|}"
      if [[ "$ci" == "1" ]]; then raw=$(grep -rInioE "$re" "$dir" 2>/dev/null || true)
      else                        raw=$(grep -rInoE  "$re" "$dir" 2>/dev/null || true); fi
      [[ -n "$raw" ]] || continue
      # grep -o emits "<path>:<line>:<match>"; a match may itself contain colons,
      # so take the first two fields and treat the whole remainder as the match.
      printf '%s\n' "$raw" | awk -F: -v c="$ctg" -v d="$dir/" '
        { f=$1; l=$2; sub(/^[^:]*:[^:]*:/, "");
          sub("^" d, "", f); printf "%s:%s: %s: %s\n", f, l, c, $0 }'
    # Dedupe on the WHOLE finding, then sort STABLY by file+line. `sort -u` with a
    # field key would have deduped on <file>:<line> alone and silently dropped the
    # second category on a line that leaks two things — which is the common case
    # (a repo URL is also a hostname), so the report would under-name the work.
    done | grep -vE "$_PACK_LEAK_EXEMPT_RE" | grep -viE "$_PACK_LEAK_NAME_EXEMPT_RE" \
         | grep -viE "$_PACK_LEAK_PUBLIC_HOST_RE" \
         | awk '!seen[$0]++' | sort -t: -k1,1 -k2,2n -s
  ) || found=""

  [[ -n "$found" ]] || return 0
  printf '%s\n' "$found" >&2
  return 1
}

# Two audiences (DIVE-2565). A self-backup or clone-on-my-own-box never crosses
# the operator's trust boundary, so no scan is required; anything that may be
# PUBLISHED is scanned and fails closed. The CLI cannot know where a tarball
# ends up, so PUBLISH is the default and --audience=self is the explicit opt-out.
_pack_memory_publish_gate() {
  local audience="$1" dir="$2" self="${3:-}"
  if [[ "$audience" == "self" ]]; then
    warn "audience=self — memory leak-check SKIPPED. This pack is for YOUR OWN backup/clone; do not publish it or hand it to anyone else."
    return 0
  fi
  _pack_memory_leakscan "$dir" "$self"
}

# --- DIVE-4541: cross-harness memory ---------------------------------------
#
# Codex keeps its memory as THREE WHOLE DOCUMENTS, not one file per fact:
#   MEMORY.md         `# Task Group:` sections, each carrying `## Reusable
#                     knowledge` / `## Failures and how to do differently`
#                     (knowledge) alongside `## User preferences` and the
#                     per-task rollout ids (private/operational). 143 KB on the
#                     seat this was measured on.
#   memory_summary.md the user profile + preferences digest.
#   raw_memories.md   `## Thread <uuid>` stage-1 notes.
# A claude seat's store is the opposite shape: ONE atom per fact, frontmatter
# carrying name/description/metadata.type, and a MEMORY.md that is an INDEX.
#
# So moving memory across the two is a CONVERSION, never a copy. Two reasons,
# and the second is the one that bites silently: the deny-by-default export
# scoping keys on per-fact `metadata.type`, which a codex document does not
# have; and a verbatim 143 KB MEMORY.md dropped into a claude memory dir is
# past the loader's limit, where the loader drops the TAIL with NO error
# (DIVE-3821) — so the facts would be "landed" and not loaded.
_pack_agent_type() {
  local n="$1" t
  t=$(jq -r --arg n "$n" '.agents[$n].type // "claude"' <<<"$(registry_read 2>/dev/null || echo '{"agents":{}}')" 2>/dev/null) || t=""
  [[ -n "$t" && "$t" != "null" ]] || t="claude"
  printf '%s\n' "$t"
}

# The SHAPE of a seat's memory store, by harness type. `none` is a real answer
# and is returned rather than falling back to the claude path: a seat of some
# other type that happens to have a stray ~/.claude/projects does not keep its
# memory there, and reporting one is how a pack ships a directory nobody meant
# to export. Callers turn `none` into a refusal that names the type.
_pack_memory_kind() {
  case "$(_pack_agent_type "$1")" in
    claude) printf 'claude\n' ;;
    codex)  printf 'codex\n' ;;
    *)      printf 'none\n' ;;
  esac
}

# The store PATH for a seat, by harness type — deliberately WITHOUT a
# filesystem probe, so "which store does this harness use" is a question that
# can be asked, answered and graded on its own. _pack_memory_dir below is the
# probe. Exit 1 with no output when the harness has no store 5dive knows: a
# caller must not be able to read a claude path out of a non-claude seat.
_pack_memory_path() {
  local name="$1" kind
  kind=$(_pack_memory_kind "$name")
  case "$kind" in
    claude) printf '/home/agent-%s/.claude/projects\n' "$name" ;;
    codex)  printf '/home/agent-%s/.codex/memories\n'  "$name" ;;
    *)      return 1 ;;
  esac
}

# Split ONE codex document into atoms. <kind> selects the section boundary and
# the default type; <mode> is `all` (every section) or `knowledge` (inside a
# task group, keep only the two knowledge subsections — the codex-shaped
# equivalent of _pack_scope_memory's {reference,project} allowlist, since the
# per-fact type that allowlist reads does not exist here). Echoes the count.
_pack_codex_split() {   # _pack_codex_split <file> <outdir> <kind> <mode>
  local file="$1" out="$2" kind="$3" mode="${4:-all}" splitre type prefix
  case "$kind" in
    taskgroups) splitre='^# Task Group:' ; type=reference ; prefix=codex-tg ;;
    profile)    splitre='^## '           ; type=user      ; prefix=codex-profile ;;
    # raw_memories.md is the merged stage-1 text codex has NOT reviewed into
    # knowledge. It travels (raw is the operator's own backup) but it must not
    # travel typed `reference`: the export allowlist is {reference,project}, so
    # a thread atom landing inside it is text the NEXT distilled export of the
    # destination seat publishes. Same repair as a task group's private half —
    # `user` is the honest read of an unreviewed per-session trail, and raw
    # still carries everything, correctly typed.
    threads)    splitre='^## Thread '    ; type=user      ; prefix=codex-thread ;;
    *) return 1 ;;
  esac
  mkdir -p "$out"
  awk -v OUT="$out" -v KIND="$kind" -v MODE="$mode" -v SPLITRE="$splitre" \
      -v TYPE="$type" -v PREFIX="$prefix" -v SRC="$(basename "$file")" '
    function slug(s,   t) {
      t = tolower(s); gsub(/[^a-z0-9]+/, "-", t); gsub(/^-+/, "", t); gsub(/-+$/, "", t)
      if (length(t) > 60) t = substr(t, 1, 60)
      gsub(/-+$/, "", t); if (t == "") t = "section"
      return t
    }
    function esc(s,   t) {
      t = s; gsub(/["\\]/, "", t); gsub(/[[:space:]]+/, " ", t)
      sub(/^ /, "", t); sub(/ $/, "", t)
      if (length(t) > 180) t = substr(t, 1, 180)
      return t
    }
    # A description is read off the BODY THIS ATOM CARRIES, never off the
    # section it was cut from. The old capture ran before the keep test, so a
    # task group whose first prose line sat inside `## User preferences` put
    # that line into the atoms `description:` AND into the MEMORY.md index —
    # while the body itself was correctly clean. An exclusion that filters the
    # body and not the metadata derived from it excludes nothing.
    function firstprose(b,   i, a, m, l) {
      m = split(b, a, "\n")
      for (i = 1; i <= m; i++) {
        l = a[i]
        if (l ~ /^#/) continue
        if (l !~ /[^[:space:]]/) continue
        sub(/^scope:[[:space:]]*/, "", l)
        sub(/^[-*][[:space:]]+/, "", l)
        return l
      }
      return ""
    }
    function emit(ttl, bdy, ty, sfx, dsc,   f, nm, d) {
      if (ttl == "") return
      if (bdy ~ /^[[:space:]]*$/) return
      n++
      nm = sprintf("%s-%03d-%s%s", PREFIX, n, slug(ttl), sfx)
      d = (dsc != "" ? dsc : firstprose(bdy))
      if (d == "") d = ttl
      f = OUT "/" nm ".md"
      # QUOTED, like `5dive memory add` writes it (cmd_memory.sh): a codex
      # task-group title is `Task Group: <x>`, and an unquoted colon in a YAML
      # scalar is a parse error for any reader stricter than our own regex.
      printf("---\nname: %s\ndescription: \"%s\"\nmetadata:\n  type: %s\n  source: codex/%s\n---\n\n%s%s", nm, esc(d), ty, SRC, head, bdy) > f
      close(f)
    }
    function flush(   ty, dsc) {
      if (title == "") return
      ty = TYPE
      dsc = ""
      # memory_summary.md mixes the two private classes: the profile and the
      # stated preferences are `user`, everything else there is `feedback`
      # (how to work with them). Both are excluded by a distilled export, which
      # is why this file never reaches knowledge mode at all.
      if (KIND == "profile") ty = (title ~ /^User /) ? "user" : "feedback"
      # A thread atom is described by its section TITLE, never by its first
      # line. `description:` is copied into MEMORY.md, and MEMORY.md is ALWAYS
      # loaded — so firstprose over unreviewed text puts that text in the one
      # file no reader opts into. The title (`Thread <id>`) says nothing the
      # atom filename does not already say. NOTE: no apostrophes in here, the
      # awk program is a single-quoted bash string.
      if (KIND == "threads") dsc = title
      emit(title, body, ty, "", dsc)
      # ONE codex task group carries BOTH classes. The private half — the
      # stated preferences and the per-task rollout/thread ids — lands as its
      # OWN atom typed `user`, never folded into the `reference` atom: the
      # export allowlist keys on the atom type, so private text inside a
      # reference atom is private text the NEXT distilled export publishes.
      # Its description is the task-group title and not its first line: the
      # index is always loaded, and a private atom is reached by search.
      emit(title, priv, "user", "-private", title)
    }
    $0 ~ SPLITRE {
      flush()
      title = $0; sub(/^#+[[:space:]]*/, "", title)
      head = $0 "\n"; body = ""; priv = ""
      keep = (MODE == "knowledge" && KIND == "taskgroups") ? 0 : 1
      next
    }
    {
      if (title == "") next
      if (KIND == "taskgroups" && $0 ~ /^## /)
        keep = ($0 ~ /^## (Reusable knowledge|Failures and how to do differently)/) ? 1 : 0
      if (keep) body = body $0 "\n"
      else if (MODE != "knowledge") priv = priv $0 "\n"
    }
    END { flush(); printf("%d\n", n) }
  ' "$file"
}

# Convert a codex memory store (a dir holding those three documents) into
# frontmattered atoms under <outdir>. Echoes how many atoms were written.
_pack_codex_to_atoms() {   # _pack_codex_to_atoms <srcdir> <outdir> [all|knowledge]
  local src="$1" out="$2" mode="${3:-all}" total=0 c
  mkdir -p "$out"
  if [[ -f "$src/MEMORY.md" ]]; then
    c=$(_pack_codex_split "$src/MEMORY.md" "$out" taskgroups "$mode" 2>/dev/null) || c=0
    total=$((total + ${c:-0}))
  fi
  # knowledge mode stops here ON PURPOSE. memory_summary.md IS the user profile
  # and raw_memories.md is unreviewed stage-1 text; neither is knowledge, and a
  # distilled pack is the publishable kind. Raw is where they travel.
  if [[ "$mode" != "knowledge" ]]; then
    if [[ -f "$src/memory_summary.md" ]]; then
      c=$(_pack_codex_split "$src/memory_summary.md" "$out" profile "$mode" 2>/dev/null) || c=0
      total=$((total + ${c:-0}))
    fi
    if [[ -f "$src/raw_memories.md" ]]; then
      c=$(_pack_codex_split "$src/raw_memories.md" "$out" threads "$mode" 2>/dev/null) || c=0
      total=$((total + ${c:-0}))
    fi
  fi
  printf '%s\n' "$total"
}

# Write a ROUTER-shaped MEMORY.md over a dir of atoms: one line per atom, no
# bodies. `5dive memory router` renders the richer form and is the thing to
# re-run later; this stays inside cmd_pack.sh so neither export nor import
# grows a dependency on node (require_node) on a path where a missing
# interpreter would mean memory silently not landing.
#
# THE BUDGET IS THE POINT, not a nicety. MEMORY.md is ALWAYS loaded, the loader
# has a size limit, and past it it drops the TAIL with no error (DIVE-3821) — so
# an index that overflows does not fail, it silently stops indexing its oldest
# half. Measured on the codex seat this was built against: 104 atoms indexed
# with full descriptions came to 23 KB, over the limit. So the writer degrades
# in two declared steps rather than emitting something that reads fine and is
# truncated: descriptions are dropped first, then the listing itself is cut and
# the file SAYS how many atoms it did not name and how to reach them. An empty
# search is evidence of absence; a short router is not.
_PACK_INDEX_BUDGET="${_PACK_INDEX_BUDGET:-16000}"
# DIVE-4545: BYTE length, not character length. The budget the loader enforces
# is in bytes, and this file is full of em dashes — under a UTF-8 locale `${#s}`
# counts one per three bytes, so a character count silently under-reads exactly
# the text that overflows. Sets a global instead of echoing so the callers below
# can measure inside a loop without a subshell per line.
_PACK_BLEN=0
_pack_blen() {   # _pack_blen <string>  -> $_PACK_BLEN
  local LC_ALL=C
  _PACK_BLEN=${#1}
}

# The sampled rung's footer, rendered in one place because it is both WRITTEN
# and RESERVED (measured before the count it prints is known) — two renderings
# that drift is how a budget gets breached by exactly one line.
printf -v _PACK_INDEX_SLIM_NOTE 'Descriptions are omitted here to stay inside the always-loaded size limit — `5dive memory get <slug>` reads any of them.\n\n'
_PACK_INDEX_FOOTER=""
_pack_index_footer() {   # _pack_index_footer <unnamed> <listed> -> $_PACK_INDEX_FOOTER
  printf -v _PACK_INDEX_FOOTER '\n_%s of %s atoms are not named above. They are on disk in this directory and reachable with `5dive memory search --index "<topic>"`._\n' "$1" "$2"
}

_pack_atoms_index() {   # _pack_atoms_index <dir> [<title>]
  local dir="$1" title="${2:-Memory Index}" f nm desc
  local head_txt lines_full lines_slim total listed=0 shown=0 budget="$_PACK_INDEX_BUDGET"
  printf -v head_txt '# %s\n\nOrientation only. Each atom carries its own description; read the file.\nSearch before concluding a fact is absent:\n\n    5dive memory search --index "<topic>"\n    5dive memory get <slug>\n\n' "$title"
  lines_full=""; lines_slim=""
  for f in "$dir"/*.md; do
    [[ -e "$f" ]] || continue
    [[ "$(basename "$f")" == "MEMORY.md" ]] && continue
    nm=$(awk '/^---[[:space:]]*$/{n++; next} n==1 && /^name:[[:space:]]*/{sub(/^name:[[:space:]]*/,""); print; exit}' "$f")
    desc=$(awk '/^---[[:space:]]*$/{n++; next} n==1 && /^description:[[:space:]]*/{sub(/^description:[[:space:]]*/,""); gsub(/^"|"$/,""); print; exit}' "$f")
    [[ -n "$nm" ]] || continue
    listed=$((listed+1))
    lines_full+="$(printf -- '- [%s](%s) — %s' "$nm" "$(basename "$f")" "$desc")"$'\n'
    lines_slim+="$(printf -- '- [%s](%s)' "$nm" "$(basename "$f")")"$'\n'
  done
  _pack_blen "$head_txt$lines_full"; total=$_PACK_BLEN
  if (( total <= budget )); then
    printf '%s%s' "$head_txt" "$lines_full" > "$dir/MEMORY.md"
    return 0
  fi
  # The slim rung reserves its own preamble too: it is ~130 B of text that the
  # comparison used to leave out, so a store landing within 130 B of the budget
  # chose slim and wrote a file over it.
  _pack_blen "$head_txt$_PACK_INDEX_SLIM_NOTE$lines_slim"; total=$_PACK_BLEN
  if (( total <= budget )); then
    { printf '%s' "$head_txt"
      printf '%s' "$_PACK_INDEX_SLIM_NOTE"
      printf '%s' "$lines_slim"
    } > "$dir/MEMORY.md"
    return 0
  fi
  # Still over: name what fits, then say plainly what is not named. The atoms
  # are all on disk and all searchable; the one unacceptable outcome is a file
  # that looks complete and is not.
  #
  # DIVE-4545 — THIS RUNG MEASURES, LIKE THE TWO ABOVE IT. It used to ESTIMATE
  # (`${#head_txt} + shown * 80 > budget - 400`) and the estimate was wrong in
  # both directions at once. Real slug lines are ~135 B, not 80, so at 400
  # atoms the cap bound far too late and the file plateaued at ~26.7 kB — 1.67x
  # the budget. And below ~190 atoms the cap never bound AT ALL, so the
  # "sample" was the entire list the slim rung had just rejected plus a
  # preamble and a footer: strictly LARGER than the form it replaced (16.8 kB
  # at 120 atoms). Both reinstate the silent tail-cut this writer exists to
  # prevent, and neither showed up in grading, because the arms graded which
  # form was chosen and what it said — nothing weighed the artefact.
  #
  # So the rung renders its fixed parts, measures them, and admits a line only
  # while the ACTUAL byte total still fits. Two shrink levers in order: fewer
  # lines, then shorter lines. If not even one truncated slug fits, it says so
  # and returns non-zero rather than writing a file that will be cut.
  local pre_txt foot_txt body_txt ln fixed body_b out_txt
  printf -v pre_txt 'This store holds %s atoms — too many to name in an always-loaded file. The ones below are a sample; find the rest by searching, never by reading this list.\n\n' "$listed"
  # The footer's own length depends on the number it prints, so it is reserved
  # at its WORST case (`listed`, never shorter than `listed - shown`). The
  # assembled file can then only come in under what was reserved.
  _pack_index_footer "$listed" "$listed"; foot_txt="$_PACK_INDEX_FOOTER"
  _pack_blen "$head_txt$pre_txt$foot_txt"; fixed=$_PACK_BLEN
  body_txt=""; body_b=0
  while IFS= read -r ln; do
    [[ -z "$ln" ]] && continue
    _pack_blen "$ln"
    if (( fixed + body_b + _PACK_BLEN + 1 > budget )); then
      # Lever 1: fewer lines.
      (( shown > 0 )) && break
      # Lever 2: shorter lines — nothing fits at full width, so the floor is a
      # truncated slug rather than an index with no entries at all. Dropped one
      # CHARACTER at a time so a multi-byte slug is never split mid-character.
      ln="$ln…"
      while [[ -n "$ln" ]]; do
        ln="${ln%?}"
        _pack_blen "$ln"
        (( fixed + _PACK_BLEN + 1 <= budget )) && break
      done
      [[ -n "$ln" ]] || break
    fi
    body_txt+="$ln"$'\n'
    body_b=$(( body_b + _PACK_BLEN + 1 ))
    shown=$((shown+1))
  done <<< "$lines_slim"
  if (( shown == 0 )); then
    # A NAMED failure. The budget cannot hold the header, the disclosure and a
    # single slug, so there is no honest sample to write: say that in the file
    # and on stderr, and let the caller know by exit status.
    { printf '%s' "$head_txt"
      printf 'This store holds %s atoms and not one of them can be named inside the always-loaded size limit (%s B). Reach them by searching: `5dive memory search --index "<topic>"`.\n' "$listed" "$budget"
    } > "$dir/MEMORY.md"
    warn "memory index for $dir does not fit the always-loaded budget ($budget B) even with one entry — wrote a search-only index naming none of its $listed atom(s)"
    return 1
  fi
  # MEASURE THE ARTEFACT, not the plan for it. The accounting above is exact,
  # so this loop is expected never to fire — which is precisely why it is here:
  # it makes "the file fits" a property of the bytes written rather than of the
  # arithmetic that preceded them, the way the two rungs above already are.
  while :; do
    _pack_index_footer "$(( listed - shown ))" "$listed"; foot_txt="$_PACK_INDEX_FOOTER"
    out_txt="$head_txt$pre_txt$body_txt$foot_txt"
    _pack_blen "$out_txt"
    (( _PACK_BLEN <= budget )) && break
    (( shown > 1 )) || break
    body_txt="${body_txt%$'\n'}"; body_txt="${body_txt%$'\n'*}"$'\n'
    shown=$((shown-1))
  done
  printf '%s' "$out_txt" > "$dir/MEMORY.md"
}

# Locate an agent's persona-memory dir. Memory is keyed by project slug
# (~/.claude/projects/<slug>/memory/); a customer agent normally has one. If
# several exist we take the largest (the agent's primary working project).
_pack_memory_dir() {
  local name="$1" kind store
  # DIVE-4541: resolve per HARNESS. The claude path is not a universal default —
  # it is one harness's answer, and handing it to a seat that keeps its memory
  # elsewhere is what made `export codex --memory=raw` read as "has no persona
  # memory to export" while 1.8 MB of it sat in ~/.codex/memories.
  kind=$(_pack_memory_kind "$name")
  store=$(_pack_memory_path "$name") || return 1
  if [[ "$kind" == "codex" ]]; then
    [[ -d "$store" ]] || return 1
    # rollout_summaries/ is EXCLUDED, and by decision rather than by accident:
    # they are per-session transcript summaries whose content is already
    # distilled into the three top-level documents, and they carry rollout
    # paths and thread ids — operational detail a pack has no reason to move.
    # `find -maxdepth 1` in every consumer is what enforces it.
    printf '%s\n' "$store"
    return 0
  fi
  [[ -d "$store" ]] || return 1
  find "$store" -maxdepth 2 -type d -name memory 2>/dev/null \
    | while read -r d; do printf '%s\t%s\n' "$(find "$d" -maxdepth 1 -name '*.md' 2>/dev/null | wc -l)" "$d"; done \
    | sort -rn | head -1 | cut -f2-
}

# DENY-BY-DEFAULT memory scoping (L1). Copies into <outdir> ONLY facts that are
# safe-by-construction to share: frontmatter metadata.type in {reference,project}
# (a character's KNOWLEDGE), never {user,feedback} (who the human is / how to work
# with them — private by definition). Honors an explicit opt-out
# (export:false / private:true / share:false) on any fact. Regenerates a clean
# MEMORY.md index from what survived; the source MEMORY.md is never copied (it
# indexes private facts too). Echoes "<kept> <excluded>" counts.
# DIVE-3872 — THE RAW MODE. lodar, 2026-09-01: "some users just want raw memory.
# but warn them."
#
# This is the deliberate complement to _pack_scope_memory, NOT a hole in it. It
# copies the memory dir verbatim — every type, MEMORY.md included, no opt-out
# honoured — because the thing being asked for is a BACKUP of an agent, and a
# backup that silently drops 4 files in 6 is not one. Read the three properties
# that keep it honest, because they are the whole design:
#
#   1. SELF-ONLY, enforced in cmd_export. `--memory=raw --audience=publish`
#      REFUSES. A distilled pack is a publishable artefact; a raw one never is,
#      and that is a property of the bytes, not of the operator's intent.
#   2. THE TRIPWIRE STILL RUNS — it just WARNS instead of refusing (that is the
#      "but warn them"). The person gets told, by file and line, which facts
#      look like they carry a credential, and then gets their backup.
#   3. It counts what it took, so the warning can be specific rather than
#      atmospheric.
#
# Returns "<kept> <0>" to match _pack_scope_memory's contract; nothing is ever
# excluded here, and the second field exists so callers stay uniform.
# DIVE-4541: the DISCRIMINATOR the whole cross-harness landing turns on. It is
# read off the pack rather than guessed from the target, because the question is
# "what shape are these bytes", not "what does this seat want" — and a pack
# written before the field existed carries atoms, which is what every writer
# before now produced.
# Where the DRAFT phase writes the reviewable memory dir. A resolver rather than
# an inline path for the same reason as _pack_memory_path: it is the one write
# the draft phase makes outside the pack, so a harness that drives cmd_export
# has to be able to point it somewhere that is not a real seat's home.
_pack_draft_dir() {   # _pack_draft_dir <agent-name>
  printf '/home/agent-%s/.claude/pack-staging/memory-draft\n' "$1"
}

_pack_manifest_memory_shape() {   # _pack_manifest_memory_shape <stage>
  local stage="$1" sh
  sh=$(jq -r '.includes.memoryShape // "atoms"' "$stage/manifest.json" 2>/dev/null || echo atoms)
  [[ -n "$sh" && "$sh" != "null" ]] || sh="atoms"
  printf '%s\n' "$sh"
}

# DIVE-4923: which store an import seeds, from the shape of the staged bytes and
# the target's harness. Pure — no filesystem — so the negative ("claude atoms
# never land in codex's native dir") is gradeable without a seat. Two answers:
#   native-codex  a codex-shaped store onto a codex seat: codex loads it itself.
#   5dive-store   everything else: ~/.claude/projects/<slug>/memory, the store
#                 `5dive memory search` reads for any agent (_memory_own_roots).
_pack_import_memory_target() {   # _pack_import_memory_target <type> <shape>
  if [[ "${1:-}" == "codex" && "${2:-}" == "codex-docs" ]]; then
    printf 'native-codex\n'
  else
    printf '5dive-store\n'
  fi
}

# DIVE-7724: make <cdir>/projects/<slug>/memory with EVERY component owned by
# <owner>. `install -d -o <owner> <deep path>` owns only the last one: the
# leading ~/.claude it had to create was root's, and on a Codex seat (no
# ~/.claude before the import) that broke the app chat for good. Never follows
# a symlinked component.
_pack_seat_memdir_make() {   # _pack_seat_memdir_make <owner> <cdir> <mdir>
  local owner="$1" cdir="$2" mdir="$3" d rel part
  [[ "$mdir" == "$cdir"/* ]] || return 1
  d="$cdir"; rel="${mdir#"$cdir"/}"
  while :; do
    [[ -L "$d" ]] && return 1
    if [[ ! -e "$d" ]]; then
      install -d -m 700 -o "$owner" -g "$owner" "$d" 2>/dev/null || return 1
    elif [[ "$(stat -c %U "$d" 2>/dev/null)" != "$owner" ]]; then
      chown "$owner:$owner" "$d" 2>/dev/null || return 1
    fi
    [[ -n "$rel" ]] || break
    part="${rel%%/*}"
    [[ "$rel" == */* ]] && rel="${rel#*/}" || rel=""
    d="$d/$part"
  done
  return 0
}

# DIVE-4541: seed a CLAUDE seat's memory dir from a pack's staged memory, routed
# on the shape of the staged bytes. Extracted from cmd_import so the routing is
# executable without a seat: it is the branch that decides CONVERT vs verbatim
# copy, and a mutant that collapses it reinstates exactly the failure this change
# exists to prevent (a 143 KB codex MEMORY.md dropped into a claude memory dir,
# tail silently cut past the loader limit — DIVE-3821). Echoes the number of
# facts it intended to land.
_pack_seed_claude_memory() {   # _pack_seed_claude_memory <stage-memory-dir> <memdir> <shape>
  local smem="$1" mdir="$2" shape="$3" packed conv
  mkdir -p "$mdir"
  if [[ "$shape" == "codex-docs" ]]; then
    # CONVERT, never copy. The codex store is three whole documents; this seat's
    # store is one atom per fact plus an INDEX. A verbatim copy would put a
    # 143 KB MEMORY.md where the loader has a limit it exceeds silently, so the
    # facts would be present and not loaded — the worst of the two failures,
    # because it reads as success.
    conv=$(_pack_codex_to_atoms "$smem" "$mdir" all)
    _pack_atoms_index "$mdir" "Memory Index (imported from a codex store)"
    # +1 is the regenerated index, which the caller's `landed` counts as a file
    # too; the ratio it prints is a landing check, not an arithmetic claim.
    printf '%s\n' "$(( conv + 1 ))"
    return 0
  fi
  packed=$(find "$smem" -maxdepth 1 -type f -name '*.md' 2>/dev/null | wc -l)
  cp "$smem"/*.md "$mdir/" 2>/dev/null || true
  printf '%s\n' "$packed"
}

_pack_raw_memory() {
  local memdir="$1" outdir="$2" kept=0 f base
  mkdir -p "$outdir"
  while IFS= read -r f; do
    base=$(basename "$f")
    cp "$f" "$outdir/$base"; kept=$((kept+1))
  done < <(find "$memdir" -maxdepth 1 -name '*.md' 2>/dev/null | sort)
  printf '%s %s\n' "$kept" 0
}

_pack_scope_memory() {
  # DIVE-7813: ONE awk pass reads every fact's frontmatter (it was two awks, a
  # basename and a cp per file, and the index two awks more: ~20ms a fact, so a
  # 1600-fact share spent 33s here, twice, and pushed the core CI tier over its
  # budget). The awk reads the file LIST on stdin and opens each with getline,
  # so a big store never meets an argv limit and an empty or unreadable file is
  # still classified (no type -> left out), exactly as before. Same rules per
  # file: the first `type:` inside the leading frontmatter block, and any
  # `export:/share: false` or `private: true` there opts it out.
  local memdir="$1" outdir="$2" kept=0 excluded=0 line
  local -a keep=()
  mkdir -p "$outdir"
  while IFS= read -r line; do
    case "$line" in
      K$'\t'*) keep+=("${line#K$'\t'}"); kept=$((kept+1)) ;;
      X$'\t'*) excluded=$((excluded+1)) ;;
    esac
  done < <(find "$memdir" -maxdepth 1 -name '*.md' \( -xtype f -printf 'F%p\n' -o -printf 'O%p\n' \) 2>/dev/null | sort -k1.2 | awk '
    {
      # F = a regular file (or a link to one); O = anything else, left out
      # unread (mawk dies on a getline from a directory, gawk only warns).
      kind = substr($0, 1, 1); f = substr($0, 2); b = f; sub(/.*\//, "", b)
      if (b == "MEMORY.md") next
      if (kind != "F") { print "X\t" f; next }
      n = 0; type = ""; gotType = 0; optout = 0
      while ((getline l < f) > 0) {
        if (l ~ /^---[[:space:]]*$/) { n++; if (n >= 2) break; continue }
        if (n != 1) continue
        if (!gotType && l ~ /^[[:space:]]*type:[[:space:]]*/) {
          t = l; sub(/^[[:space:]]*type:[[:space:]]*/, "", t); gsub(/[[:space:]]+$/, "", t)
          type = t; gotType = 1
        }
        if (l ~ /^[[:space:]]*(export|share):[[:space:]]*false/ || l ~ /^[[:space:]]*private:[[:space:]]*true/) optout = 1
      }
      close(f)
      print (((type == "reference" || type == "project") && !optout) ? "K" : "X") "\t" f
    }')
  (( ${#keep[@]} )) && printf '%s\0' "${keep[@]}" | xargs -0 cp -t "$outdir" --
  # Clean index over only what we kept (same glob order, same line per fact).
  {
    echo "# Memory Index (distilled persona pack)"
    echo
    local f
    for f in "$outdir"/*.md; do
      [[ -f "$f" ]] || continue   # a dir here would end mawk's getline loop for every file
      [[ "${f##*/}" == "MEMORY.md" ]] && continue
      printf '%s\n' "$f"
    done | awk '
      {
        f = $0; b = f; sub(/.*\//, "", b)
        n = 0; nm = ""; desc = ""; gotNm = 0; gotDesc = 0
        while ((getline l < f) > 0) {
          if (l ~ /^---[[:space:]]*$/) { n++; if (n >= 2) break; continue }
          if (n != 1) continue
          if (!gotNm && l ~ /^name:[[:space:]]*/) { nm = l; sub(/^name:[[:space:]]*/, "", nm); gotNm = 1 }
          if (!gotDesc && l ~ /^description:[[:space:]]*/) {
            desc = l; sub(/^description:[[:space:]]*/, "", desc); gsub(/^"|"$/, "", desc); gotDesc = 1
          }
        }
        close(f)
        if (nm != "") print "- [" nm "](" b ") — " desc
      }'
  } > "$outdir/MEMORY.md"
  printf '%s %s\n' "$kept" "$excluded"
}

# -------- DIVE-2565: single-file agent export/import (AGENTS.md) -----------
#
# A tarball pack is a fine ARCHIVE and a poor ARTEFACT: you cannot read it, diff
# it, paste it into a chat, or hand it to a harness that has never heard of
# 5dive. This renders the very same staged pack as ONE markdown file that IS an
# AGENTS.md — YAML frontmatter carrying the agent spec, the persona doc as the
# body, and (opt-in) memory as fenced `## memory/<file>` sections.
#
# ONE RENDERER, NOT ONE ADAPTER PER HARNESS. Nothing in the format is
# Claude-specific: `type` is a field, and memory is plain markdown that needs no
# porting at all. `AGENTS.md -> CLAUDE.md` is already the convention, so codex or
# opencode reads the export as-is with no 5dive installed — the file degrades
# into something useful instead of a dead archive.
#
# SECURITY — this path invents NO new policy. It renders the stage cmd_export
# already built, so it inherits, unchanged: the deny-by-default {reference,
# project}-only memory scoping, the mandatory two-phase approve gate, and the
# secret tripwire (which runs over the whole stage BEFORE we render). Two things
# are deliberately NOT carried, and the file SAYS SO rather than dropping them
# silently:
#   - hooks: arbitrary shell auto-run on tool events. A pasteable single file is
#     the worst possible carrier for it, and import already strips hooks by
#     default anyway (DIVE-995), so carrying them would only ever be a trap.
#   - skill BODIES: names travel as refs (exactly as the tarball manifest does).
#     Inlining bodies would balloon a file whose whole value is being
#     human-sized, and every harness still gets the NAMES — visible in the
#     frontmatter, restated in a `## Skills` section, and warned about by name on
#     import. DIVE-2583: that is a claim about THIS CONTAINER only. It says
#     nothing about where import puts a body it CAN resolve — that answer is
#     skills_install_dir(<type>) and it is non-empty for every type.
AGENTS_MD_FORMAT_VERSION=1

# Sentinels are HTML comments: invisible in every markdown renderer, ignored by
# any harness reading the file as instructions, and exact for the parser — which
# is what lets the persona body stay UNFENCED (codex must read it verbatim)
# without its own `##` headings colliding with our section headings.
AGENTS_MD_S_SKILLS='<!-- 5dive:skills -->'
AGENTS_MD_S_MEMORY='<!-- 5dive:memory -->'

# Longest tilde-fence in <file>, so we can open a longer one and contain content
# that itself contains fences (memory facts routinely hold ``` code blocks).
_agents_md_fence() {
  local f="$1" n
  n=$(grep -oE '^~{3,}' "$f" 2>/dev/null | awk '{ if (length($0) > m) m = length($0) } END { print m + 0 }') || n=0
  (( n < 5 )) && n=5
  printf '%*s\n' "$((n + 1))" '' | tr ' ' '~'
}

# Render a staged pack (the dir cmd_export builds) as one AGENTS.md on stdout.
_agents_md_render() {
  local stage="$1"
  local mf="$stage/manifest.json"   # separate stmt: ${stage} aborts under set -u if same line
  [[ -f "$mf" ]] || return 1

  # Frontmatter. Every scalar goes through jq's @json: a JSON string is a valid
  # YAML 1.2 double-quoted scalar, so this is exact quoting with no YAML emitter
  # dependency — and it round-trips through `fromjson` on the parse side.
  local hasav=false
  [[ -f "$stage/avatar.png" ]] && hasav=true
  jq -r --argjson amf "$AGENTS_MD_FORMAT_VERSION" --argjson hasav "$hasav" '
    def s: if . == null or . == "" then "null" else (. | tostring | @json) end;
    [ "---",
      "agentsMdFormat: \($amf)",
      "packFormat: \(.packFormat)",
      "name: \(.agentName | s)",
      "type: \(.config.type | s)",
      "model: \(.config.model | s)",
      "effort: \(.config.effort | s)",
      "isolation: \(.config.isolation | s)",
      "channels: \(.config.channels | s)",
      "workdir: \(.config.workdir | s)",
      "createdWith: \(.createdWith | s)",
      "includesMemory: \(.includes.memory | if . == false then "false" else (. | @json) end)",
      "hooks: dropped   # never carried by a single-file export (see Skills note)",
      # The avatar is a PNG. A file whose whole value is being human-sized and
      # pasteable cannot carry it, and base64 would defeat the point — but a
      # QUIET drop is precisely the failure mode this format exists to avoid, so
      # the absence is declared. Export --format=pack keeps the real avatar.png.
      "avatar: \(if $hasav then "dropped   # binary; use --format=pack to carry avatar.png" else "none" end)"
    ]
    + (if ((.skills // []) | length) == 0 then ["skills: []"]
       else ["skills:"] + ((.skills // []) | map("  - " + @json)) end)
    + ["plugins: " + ((.plugins // []) | tojson), "---", ""]
    | .[]' "$mf" || return 1

  # Persona doc — verbatim and unfenced: this IS the AGENTS.md body a foreign
  # harness reads as its instructions.
  if [[ -f "$stage/CLAUDE.md" ]]; then
    cat "$stage/CLAUDE.md"
  else
    printf '# %s\n\n(no persona document in this export)\n' "$(jq -r '.agentName // "agent"' "$mf")"
  fi
  printf '\n'

  # Skills: names, never bodies — and say so, PER DIRECTION (DIVE-2583). One
  # sentence used to fuse two different mechanisms and got the joint wrong:
  #   - EXPORT (this file): carries refs, not bodies. True for EVERY harness.
  #   - the parenthetical "(codex, opencode)" have no skills directory: false
  #     about all of them. SKILLS_INSTALL_DIR maps every known type and unmapped
  #     types fall back, so the category the sentence named is empty.
  #   - IMPORT: _install_bundled_skill is NOT type-gated and cmd_skill_add resolves
  #     the same map, so a codex seat that imports DOES get bodies under $HOME.
  #     Telling that reader "NONE are installed" is the permissive, dangerous half.
  # So: name the direction, and take the destination from skills_install_dir —
  # the resolver the installer itself calls — instead of restating a type list.
  local nskills; nskills=$(jq -r '(.skills // []) | length' "$mf")
  if (( nskills > 0 )); then
    local sk_type sk_dir
    sk_type=$(jq -r '.config.type // "claude"' "$mf")
    sk_dir=$(skills_install_dir "$sk_type")
    printf '%s\n' "$AGENTS_MD_S_SKILLS"
    printf '## Skills\n\n'
    printf 'This agent expects the skills below. THIS FILE carries their NAMES, not\n'
    printf 'their bodies — the same refs the tarball pack records — so the file on its\n'
    printf 'own installs nothing, on any harness.\n\n'
    printf 'Importing it is the other direction. `5dive agent import` re-resolves each\n'
    printf 'name from its source repo, installs the ones it can and reports by name the\n'
    printf 'ones it could not; on a `%s` seat an installed body lands in\n' "$sk_type"
    printf '`~/%s/<skill>/`. Whether %s then LOADS that directory is the\n' "$sk_dir" "$sk_type"
    printf "harness's own behaviour and 5dive does not verify it — so treat this list as\n"
    printf 'the capabilities the agent was written to assume, not as proof it has them.\n\n'
    jq -r '(.skills // [])[] | "- `" + . + "`"' "$mf"
    printf '\n'
  fi

  # Memory: fenced, one section per fact, opt-in and already scoped upstream.
  _agents_md_render_memory "$stage"
}

# The memory half of the render, extracted VERBATIM so cmd_import can reuse it
# (DIVE-2568). Emits nothing when the stage carries no facts, so callers can call
# it unconditionally. tests/pack_agents_md_unit.sh grades the export format and is
# the check that this extraction changed no output — mutation-confirmed: breaking
# the delegation below reds 3 of its arms.
_agents_md_render_memory() {
  local stage="$1" shape
  [[ -d "$stage/memory" ]] || return 0
  grep -q . < <(find "$stage/memory" -maxdepth 1 -name '*.md' 2>/dev/null) || return 0
  # DIVE-4545: the header is ROUTED on the shape of the staged bytes, because
  # it makes a claim about them. Over a raw codex store the sections are three
  # whole documents (45 kB in one file, measured), not one fact each, and
  # "distilled" is the opposite of what --memory=raw stages — a reader told the
  # file is distilled has been told the tripwire scoped it, which is exactly the
  # thing raw mode warns it did not do.
  shape=$(_pack_manifest_memory_shape "$stage")
  printf '%s\n' "$AGENTS_MD_S_MEMORY"
  printf '# Memory\n\n'
  if [[ "$shape" == "codex-docs" ]]; then
    printf 'Persona memory as this agent keeps it: whole codex memory documents,\n'
    printf 'one section per FILE and not one per fact. `5dive agent import` writes\n'
    printf 'each back to `memory/<file>`; any other harness just reads them.\n\n'
  else
    printf 'Distilled persona memory, one fact per section. `5dive agent import`\n'
    printf 'writes each back to `memory/<file>`; any other harness just reads them.\n\n'
  fi
  local f base fence
  while IFS= read -r f; do
    base=$(basename "$f")
    fence=$(_agents_md_fence "$f")
    printf '<!-- 5dive:memory-file: %s -->\n' "$base"
    printf '## memory/%s\n\n' "$base"
    printf '%s\n' "$fence"
    cat "$f"
    # A fact not ending in a newline would swallow the closing fence.
    [[ -n "$(tail -c1 "$f")" ]] && printf '\n'
    printf '%s\n\n' "$fence"
  done < <(find "$stage/memory" -maxdepth 1 -name '*.md' 2>/dev/null | sort)
  return 0
}

# DIVE-2568 — MEMORY HAS TO BE IN EFFECT, NOT MERELY PRESENT.
#
# The row's acceptance criterion is that a pack hired onto a codex or opencode
# seat comes up with the persona AND any distilled memory in effect. cmd_import
# seeds facts to ~/.claude/projects/<slug>/memory — 5dive's own store, which
# `5dive memory search` reads for ANY agent, so the facts are reachable. They are
# not LOADED, though: it is the Claude Code harness that auto-injects that store's
# index each session. A codex seat reads .codex/AGENTS.md and nothing else, so on
# a foreign harness the memory would sit one command away from an agent with no
# reason to run it — present, and not in effect. Same shape as the settings.json
# drop, one layer up.
#
# This is what the DIVE-2565 renderer is FOR, applied to the import direction
# rather than the export one: inline the facts into the instruction file the
# target harness actually reads, using the same fenced sections and sentinels the
# single-file export emits. Claude is deliberately excluded — there the store IS
# auto-loaded, and duplicating every fact into CLAUDE.md would double the system
# prompt to fix a problem that harness does not have.
#
# Rewrites $stage/CLAUDE.md IN PLACE, before persona_install_doc routes it to the
# harness's own path. Returns 0 when it inlined, 1 when it did not (either not
# wanted, or it failed and said so) — so the caller reports the mechanism rather
# than inferring it. A separate function because the alternative is a branch
# inside cmd_import that only a live root import can reach: an assertion on its
# warn STRING grades the rendering, not the condition, and stays green on a
# branch that never runs.
_pack_inline_memory_into_doc() {   # _pack_inline_memory_into_doc <stage> <type> <mem_inc>
  local stage="${1:-}" type="${2:-}" mem_inc="${3:-}"
  local doc="$stage/CLAUDE.md"
  _PACK_INLINE_MODE="none"
  [[ -f "$doc" ]] || return 1
  # DIVE-3877: any memory mode that actually staged files inlines. Keying this
  # on "distilled" made a raw restore onto a non-claude seat silently load nothing.
  [[ "$type" != "claude" && "$mem_inc" != "false" ]] || return 1
  [[ -d "$stage/memory" ]] || return 1
  grep -q . < <(find "$stage/memory" -maxdepth 1 -name '*.md' 2>/dev/null) || return 1
  local inl="$doc.inline.$$" sec="$doc.memsec.$$" n budget sec_b
  n=$(find "$stage/memory" -maxdepth 1 -name '*.md' 2>/dev/null | wc -l)
  budget=$(_pack_inline_memory_budget "$doc")
  # DIVE-4923: the doc is ALWAYS-LOADED and has a byte limit (codex's project-doc
  # budget is 32 KiB), so the whole store is inlined only when it FITS. A raw
  # 662-atom claude store inlined 1,560,263 bytes and pushed the operating
  # baseline to line 20316 — present, and past the limit, which reads as success.
  # Over budget the section degrades, DECLARED, to a pointer plus a bounded index.
  if _agents_md_render_memory "$stage" > "$sec" 2>/dev/null && [[ -s "$sec" ]]; then
    sec_b=$(wc -c < "$sec")
    if (( sec_b <= budget )); then
      _PACK_INLINE_MODE="full"
    elif _agents_md_render_memory_pointer "$stage" "$type" "$budget" > "$sec" 2>/dev/null && [[ -s "$sec" ]]; then
      _PACK_INLINE_MODE="pointer"
    fi
  fi
  if [[ "$_PACK_INLINE_MODE" != "none" ]] \
     && { cat "$doc"; printf '\n'; cat "$sec"; } > "$inl" 2>/dev/null && [[ -s "$inl" ]]; then
    mv "$inl" "$doc"; rm -f "$sec"
    if [[ "$_PACK_INLINE_MODE" == "full" ]]; then
      step "Inlined $n $mem_inc memory fact(s) into the persona doc — a '$type' seat does not auto-load 5dive's memory store"
    else
      step "Memory too large to inline ($n file(s), $sec_b bytes > $budget-byte budget) — the persona doc carries a pointer and a bounded index instead"
    fi
    return 0
  fi
  rm -f "$inl" "$sec"
  _PACK_INLINE_MODE="none"
  # NEVER a silent failure: the facts are still seeded and searchable, but this
  # harness will not load them, and that difference is the whole point of the row.
  warn "could not inline $mem_inc memory into the persona doc for this '$type' seat — the facts are still seeded and reachable via '5dive memory search', but this harness will not load them automatically"
  return 1
}

# DIVE-4923 — THE BUDGET for memory in a non-claude persona doc. The doc it
# lands in is always-loaded and bounded: codex reads ~/.codex/AGENTS.md up to
# project_doc_max_bytes (32 KiB default) and persona_install_doc PREPENDS it
# above the operating baseline, which is ~12 KB on a live codex seat (12,023 B
# measured 2026-09-24). So memory gets what is left after the persona and a
# baseline reserve, capped at _PACK_INLINE_MEMORY_BUDGET, and never less than
# the floor a pointer needs — a huge persona still gets told where memory is.
_PACK_INLINE_MEMORY_BUDGET="${_PACK_INLINE_MEMORY_BUDGET:-8000}"
_PACK_HARNESS_DOC_LIMIT="${_PACK_HARNESS_DOC_LIMIT:-32768}"
_PACK_BASELINE_RESERVE="${_PACK_BASELINE_RESERVE:-14000}"
_PACK_INLINE_MEMORY_FLOOR=1200
_pack_inline_memory_budget() {   # _pack_inline_memory_budget <persona-doc> -> bytes
  local persona_b=0 room budget="$_PACK_INLINE_MEMORY_BUDGET"
  [[ -f "${1:-}" ]] && persona_b=$(wc -c < "$1")
  room=$(( _PACK_HARNESS_DOC_LIMIT - _PACK_BASELINE_RESERVE - persona_b ))
  (( room < budget )) && budget=$room
  (( budget < _PACK_INLINE_MEMORY_FLOOR )) && budget=$_PACK_INLINE_MEMORY_FLOOR
  printf '%s\n' "$budget"
}

# DIVE-4923 — the DEGRADED memory section: where the memory is, how to reach it,
# and a router listing bounded by the same writer the claude store uses
# (_pack_atoms_index, DIVE-4541/4545). NOT the export sentinel: that one tells
# _agents_md_explode "the fenced bodies follow", and a pointer carries none.
AGENTS_MD_S_MEMPTR='<!-- 5dive:memory-pointer -->'
_agents_md_render_memory_pointer() {   # _agents_md_render_memory_pointer <stage> <type> <budget>
  local stage="$1" type="$2" budget="$3" shape n bytes head idx tmpd f room
  shape=$(_pack_manifest_memory_shape "$stage")
  n=$(find "$stage/memory" -maxdepth 1 -name '*.md' ! -name MEMORY.md 2>/dev/null | wc -l)
  bytes=$(find "$stage/memory" -maxdepth 1 -name '*.md' -exec cat {} + 2>/dev/null | wc -c)
  if [[ "$type" == "codex" && "$shape" == "codex-docs" ]]; then
    printf -v head '%s\n# Memory\n\nThis agent'"'"'s memory (%s file(s), %s bytes) is too large to load from this file, so it is NOT inlined. It is in codex'"'"'s own memory store, `~/.codex/memories/`, which codex loads itself; read those files directly when you need more than it recalls.\n' \
      "$AGENTS_MD_S_MEMPTR" "$n" "$bytes"
    printf '%s' "$head"
    return 0
  fi
  printf -v head '%s\n# Memory\n\nThis agent'"'"'s memory (%s file(s), %s bytes) is too large to load from this file, so it is NOT inlined. It is in 5dive'"'"'s memory store for this seat, `~/.claude/projects/<slug>/memory/`, one fact per file. Search it before concluding a fact is absent:\n\n    5dive memory search --index "<topic>"\n    5dive memory get <slug>\n\n' \
    "$AGENTS_MD_S_MEMPTR" "$n" "$bytes"
  _pack_blen "$head"; room=$(( budget - _PACK_BLEN ))
  idx=""
  if (( room > 600 )); then
    tmpd=$(mktemp -d) || { printf '%s' "$head"; return 0; }
    for f in "$stage"/memory/*.md; do
      [[ -e "$f" && "$(basename "$f")" != "MEMORY.md" ]] && ln -s "$(readlink -f "$f")" "$tmpd/$(basename "$f")"
    done
    _PACK_INDEX_BUDGET="$room" _pack_atoms_index "$tmpd" "Memory index" >/dev/null 2>&1 || true
    # The index writer's own H1 is demoted so it reads as a subsection here.
    [[ -f "$tmpd/MEMORY.md" ]] && idx=$(sed '1s/^# /## /' "$tmpd/MEMORY.md")
    rm -rf "$tmpd"
    # A listing that names nothing (no frontmatter `name:` anywhere) is noise.
    grep -q '^- \[' <<<"$idx" || idx=""
    # Belt and braces: never let the listing breach the budget it was given.
    _pack_blen "$idx"; (( _PACK_BLEN > room )) && idx=""
  fi
  printf '%s' "$head"
  [[ -n "$idx" ]] && printf '%s\n' "$idx"
  return 0
}

# Is <file> a 5dive single-file agent export? Anchored on the frontmatter key we
# emit, so a persona.yaml or a plain hand-written AGENTS.md never misfires.
_agents_md_is() {
  local f="$1"
  [[ -f "$f" ]] || return 1
  [[ "$(head -c3 "$f" 2>/dev/null)" == "---" ]] || return 1
  awk 'NR==1 && $0 != "---" { exit 1 }
       NR>1 && /^---[[:space:]]*$/ { exit 1 }
       NR>1 && /^agentsMdFormat:[[:space:]]*[0-9]+[[:space:]]*$/ { exit 0 }
       NR>200 { exit 1 }' "$f"
}

# Explode a single-file export back into a pack STAGE at <outdir>: manifest.json,
# CLAUDE.md, memory/*.md. Deliberately reconstructs a v1 pack rather than a
# second import path, so everything downstream in cmd_import is untouched.
# _agents_md_tool_refs <rendered-file> — echo the harness-bound tool identifiers
# named in an exported body, space-separated and de-duplicated; empty if none.
#
# DIVE-2749. Pure and file-in/string-out ON PURPOSE: the warning it feeds lives
# inline in the export path, which no harness drives, so the detection is split
# out here where tests/pack_agents_md_unit.sh can grade it directly. A guard
# that cannot be graded is the class this whole ticket is about.
#
# NOT EXHAUSTIVE, and every caller must say so. Two shapes:
#   * `mcp__*` — structural, any MCP tool on any harness.
#   * a named set — the Claude-native pickers that actually appear in persona
#     bodies (measured on DIVE-2575's `creative` export).
# A hardcoded name list is brittle by construction, which is why the structural
# half carries most of the weight and why an empty result means "none of the
# shapes we look for", never "this body is portable".
_agents_md_tool_refs() {
  local f="$1"
  [[ -r "$f" ]] || return 0
  grep -oE 'mcp__[A-Za-z0-9_]+|\<(AskUserQuestion|ExitPlanMode|TodoWrite|NotebookEdit|SlashCommand)\>' "$f" 2>/dev/null \
    | sort -u | paste -sd' ' - 2>/dev/null || true
}

_agents_md_explode() {
  local file="$1" outdir="$2"
  _agents_md_is "$file" || return 1
  mkdir -p "$outdir" || return 1

  # --- frontmatter -> manifest.json
  local fm; fm=$(mktemp)
  awk 'NR==1 { next } /^---[[:space:]]*$/ { exit } { print }' "$file" > "$fm"

  local amf; amf=$(awk -F': *' '/^agentsMdFormat:/ { print $2; exit }' "$fm" | tr -d '[:space:]')
  [[ "$amf" =~ ^[0-9]+$ ]] || { rm -f "$fm"; return 1; }
  (( amf <= AGENTS_MD_FORMAT_VERSION )) || { rm -f "$fm"; return 1; }

  # Scalars were emitted as JSON, so `fromjson` unquotes exactly; a human who
  # hand-edited the file into a bare word still parses via the `// .` fallback.
  _amd_get() {
    awk -v k="$1" 'index($0, k ": ") == 1 { sub("^" k ": ", ""); sub(/[[:space:]]+#.*$/, ""); sub(/[[:space:]]+$/, ""); print; exit }' "$fm" \
      | jq -r 'fromjson? // .' 2>/dev/null
  }
  local pf name type model effort iso channels workdir cwith meminc
  pf=$(_amd_get packFormat);   [[ "$pf" =~ ^[0-9]+$ ]] || pf=1
  name=$(_amd_get name); type=$(_amd_get type); model=$(_amd_get model)
  effort=$(_amd_get effort); iso=$(_amd_get isolation); channels=$(_amd_get channels)
  workdir=$(_amd_get workdir); cwith=$(_amd_get createdWith); meminc=$(_amd_get includesMemory)
  local v; for v in name type model effort iso channels workdir cwith meminc; do
    [[ "${!v}" == "null" ]] && printf -v "$v" '%s' ''
  done
  [[ -n "$name" && -n "$type" ]] || { rm -f "$fm"; unset -f _amd_get; return 1; }

  # skills: block list OR inline `[]`.
  local skills
  skills=$(awk '/^skills:[[:space:]]*\[\][[:space:]]*$/ { exit }
                /^skills:[[:space:]]*$/ { inl = 1; next }
                inl && /^  - / { sub(/^  - /, ""); print; next }
                inl { exit }' "$fm" | jq -Rc 'fromjson? // .' 2>/dev/null | jq -cs '.' 2>/dev/null)
  [[ -n "$skills" ]] || skills='[]'
  local plugins
  plugins=$(awk 'index($0, "plugins: ") == 1 { sub(/^plugins: /, ""); print; exit }' "$fm")
  # settings.json's enabledPlugins is an OBJECT map in the field
  # ({"telegram@5dive-plugins":true}), not an array — an array-only check here
  # silently DROPPED every real agent's plugins on round-trip. Accept either;
  # cmd_import's `($plugins|length) > 0` works for both.
  jq -e 'type == "array" or type == "object"' <<<"$plugins" >/dev/null 2>&1 || plugins='[]'
  rm -f "$fm"; unset -f _amd_get

  # A single-file export never carries hooks (see the header) — reconstruct an
  # EMPTY hooks block rather than omitting the key, so the manifest stays v1-shaped.
  jq -n --argjson fmt "$pf" --arg name "$name" --arg ver "$cwith" \
        --arg type "$type" --arg iso "$iso" --arg ch "$channels" --arg wd "$workdir" \
        --arg model "$model" --arg effort "$effort" --arg mem "$meminc" \
        --argjson skills "$skills" --argjson plugins "$plugins" '
    def n: if . == "" then null else . end;
    { packFormat: $fmt, agentName: $name, createdWith: $ver,
      includes: { memory: (if $mem == "" or $mem == "false" then false else $mem end), persona: false },
      config: { type: $type, isolation: ($iso | n), channels: (if $ch == "" then "none" else $ch end),
                workdir: ($wd | n), authProfile: null, model: ($model | n), effort: ($effort | n) },
      plugins: $plugins, skills: $skills, hooks: {} }' > "$outdir/manifest.json" || return 1

  # --- persona body: everything between the frontmatter and the first sentinel.
  awk -v sk="$AGENTS_MD_S_SKILLS" -v me="$AGENTS_MD_S_MEMORY" '
    NR == 1 { next }
    !seen && /^---[[:space:]]*$/ { seen = 1; next }
    !seen { next }
    $0 == sk || $0 == me { exit }
    # Drop the blank line the renderer puts after the closing "---" (and any
    # others), so render->explode->render is byte-stable on the persona doc.
    !started && /^[[:space:]]*$/ { next }
    { started = 1; print }' "$file" > "$outdir/CLAUDE.md"
  # Trim the blank lines the renderer padded with, so a render->parse->render
  # round-trip is byte-stable.
  awk 'BEGIN { RS = "\0" } { sub(/\n+$/, "\n"); printf "%s", $0 }' "$outdir/CLAUDE.md" > "$outdir/.cm" \
    && mv "$outdir/.cm" "$outdir/CLAUDE.md"
  [[ -s "$outdir/CLAUDE.md" ]] || rm -f "$outdir/CLAUDE.md"

  # --- memory sections. The filename comes off the sentinel and is validated
  # here: it becomes a path, and this file may have crossed a trust boundary.
  if grep -qxF "$AGENTS_MD_S_MEMORY" "$file"; then
    mkdir -p "$outdir/memory"
    awk -v me="$AGENTS_MD_S_MEMORY" -v dir="$outdir/memory" '
      $0 == me { inmem = 1; next }
      !inmem { next }
      /^<!-- 5dive:memory-file: .* -->$/ {
        f = $0; sub(/^<!-- 5dive:memory-file: /, "", f); sub(/ -->$/, "", f)
        # Reject anything that is not a plain <name>.md — no traversal, no path.
        if (f !~ /^[A-Za-z0-9._-]+\.md$/ || f ~ /^\.\.?$/ || index(f, "..") > 0) { cur = ""; next }
        cur = dir "/" f; printf "" > cur; body = 0; fence = ""; next
      }
      cur == "" { next }
      fence == "" && /^~{3,}[[:space:]]*$/ { fence = $0; sub(/[[:space:]]+$/, "", fence); body = 1; next }
      body && $0 == fence { cur = ""; fence = ""; body = 0; next }
      body { print >> cur }' "$file"
    grep -q . < <(find "$outdir/memory" -maxdepth 1 -name '*.md' 2>/dev/null) || rm -rf "$outdir/memory"
  fi
  return 0
}

# Explode + re-tar into a v1 pack tarball; echoes the path. cmd_import then runs
# its existing safe-extract / manifest-validation / disclosure path over it, so a
# single-file import is graded by exactly the same gates as a tarball import.
_agents_md_to_pack() {
  local file="$1" stage tgz
  stage=$(mktemp -d) || return 1
  if ! _agents_md_explode "$file" "$stage"; then rm -rf "$stage"; return 1; fi
  tgz=$(mktemp -u /tmp/5dive-agentsmd-XXXXXX.tar.gz)
  if ! tar -czf "$tgz" -C "$stage" . 2>/dev/null; then rm -rf "$stage" "$tgz"; return 1; fi
  rm -rf "$stage"
  printf '%s\n' "$tgz"
}

cmd_export() {
  require_root
  local name="" with_memory=0 out="" approve_memory="" format="pack" audience="publish"
  # DIVE-9720: the seat's own apps ride a pack unless --no-apps.
  local with_apps=1
  # DIVE-3872: distilled (deny-by-default knowledge) or raw (verbatim backup).
  local memory_mode="distilled"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --with-memory)      with_memory=1 ;;
      --memory=*)         memory_mode="${1#--memory=}"; with_memory=1 ;;
      --approve-memory=*) approve_memory="${1#--approve-memory=}"; with_memory=1 ;;
      --audience=*)       audience="${1#--audience=}" ;;
      --no-apps)          with_apps=0 ;;
      --out=*)            out="${1#--out=}" ;;
      # DIVE-2565: -o is the spelling the single-file flow is documented with.
      -o)                 shift; [[ $# -gt 0 ]] || fail "$E_USAGE" "-o needs a path"; out="$1" ;;
      --format=*)         format="${1#--format=}" ;;
      -*)                 fail "$E_USAGE" "unknown flag: $1" ;;
      *)                  [[ -z "$name" ]] && name="$1" || fail "$E_USAGE" "extra arg: $1" ;;
    esac
    shift
  done
  [[ -n "$name" ]] || fail "$E_USAGE" "usage: 5dive agent export <name> [--format=pack|agents-md] [--with-memory] [--memory=distilled|raw] [--approve-memory=<dir>] [--audience=publish|self] [--no-apps] [-o <path>]"
  case "$memory_mode" in
    distilled|raw) ;;
    *) fail "$E_USAGE" "--memory must be 'distilled' (default, {reference,project} knowledge only) or 'raw' (verbatim backup, --audience=self only)" ;;
  esac
  # RAW IS SELF-ONLY, and this is a refusal rather than a warning on purpose: a
  # raw pack carries private {user,feedback} facts about a specific human and
  # whatever their agent wrote down. "Published" is not a thing it can safely be,
  # regardless of who is asking, so the audience is checked before any bytes move.
  if [[ "$memory_mode" == "raw" && "$audience" != "self" ]]; then
    fail "$E_USAGE" "--memory=raw is a personal backup and cannot be published: re-run with --audience=self (a distilled pack is the publishable one)"
  fi
  case "$format" in
    pack|agents-md) ;;
    *) fail "$E_USAGE" "unknown --format '$format' (known: pack, agents-md)" ;;
  esac
  # DIVE-2567: default is the STRICT audience. An operator who wants the scan off
  # has to say which audience they are exporting for; a typo is not a bypass.
  [[ "$audience" == "publish" || "$audience" == "self" ]] \
    || fail "$E_USAGE" "--audience must be 'publish' (default, memory leak-check enforced) or 'self' (own backup/clone, leak-check skipped; the secret tripwire still runs)"
  require_agent "$name"
  local user="agent-${name}" cdir="/home/agent-${name}/.claude"

  # The with-memory path is the public-leak surface. Architecture = DISTILL-TO-
  # PERSONA, deny-by-default (DIVE-472): a pack never carries raw memory. The
  # privacy guarantee is DETERMINISTIC — only {reference,project} KNOWLEDGE facts
  # are eligible, private {user,feedback} facts are excluded at source — plus a
  # MANDATORY two-phase human approve-gate. It is NOT entrusted to an LLM's
  # redaction judgement. Phase 1 (no --approve-memory) writes a scoped draft and
  # stops; phase 2 (--approve-memory=<reviewed dir>) seals the reviewed dir in.
  local mem_src="" mem_tmp=""   # SEAL phase: scoped temp dir of approved memory to pack
  local mem_shape="atoms"       # DIVE-4541: shape of the staged memory bytes
  local mem_kind_staged; mem_kind_staged=$(_pack_memory_kind "$name")
  local mem_zero=0              # DIVE-7380: --with-memory found 0 shareable facts
  if (( with_memory )); then
    if [[ -z "$approve_memory" ]]; then
      # --- DRAFT phase: scope (L1) + tripwire (L3), write a review draft, STOP.
      # DIVE-2680: _pack_memory_dir returns 1 (not just empty) when the agent has
      # no ~/.claude/projects dir at all — true of every non-claude-type seat
      # (opencode, codex never create it). Unguarded under set -e that assignment
      # killed the script before the very next line's fail() could print anything.
      local mem_kind; mem_kind=$(_pack_memory_kind "$name")
      local memdir; memdir=$(_pack_memory_dir "$name") || memdir=""
      if [[ -z "$memdir" ]]; then
        # DIVE-4541: say WHICH store was looked for. "has no persona memory" was
        # true of the lookup and false of the seat.
        if [[ "$mem_kind" == "none" ]]; then
          fail "$E_NOT_FOUND" "agent '$name' is a '$(_pack_agent_type "$name")' seat and 5dive knows no memory store for that harness (claude: ~/.claude/projects/<slug>/memory, codex: ~/.codex/memories). Export the config without --with-memory, or move the store by hand."
        fi
        fail "$E_NOT_FOUND" "agent '$name' has no persona memory to export (looked in the $mem_kind store)"
      fi
      local draft; draft=$(_pack_draft_dir "$name")
      rm -rf "$draft"; mkdir -p "$draft"
      local counts kept excluded
      if [[ "$memory_mode" == "raw" ]]; then
        counts=$(_pack_raw_memory "$memdir" "$draft")
      elif [[ "$mem_kind" == "codex" ]]; then
        # DIVE-4541: a codex store has no per-fact metadata.type, so
        # _pack_scope_memory's allowlist cannot decide anything about it and
        # would exclude all of it. Convert FIRST — one atom per task group,
        # knowledge subsections only, typed `reference` — and the ordinary
        # allowlist then holds over the result, including on the seal below,
        # unchanged. The private halves (the user profile, the stated
        # preferences, the raw thread notes) do not enter the draft at all.
        local ck cx
        ck=$(_pack_codex_to_atoms "$memdir" "$draft" knowledge)
        _pack_atoms_index "$draft" "Memory Index (distilled from a codex store)"
        # `grep -c` prints 0 AND exits 1 when a present file has no matches.
        # Two wrong guards, both measured: `|| echo 0` appends a SECOND zero and
        # the arithmetic below dies with "syntax error in expression"; piping
        # through `head -1` fixes the VALUE but not the STATUS — `head` exits 0,
        # pipefail still hands the pipeline rc 1, and the bare assignment dies
        # under the bundle's own `set -euo pipefail` with nothing on stdout or
        # stderr. Guard the ASSIGNMENT with the post-condition the arithmetic
        # below reads. (`|| true` suppresses the status without stating a value;
        # `local cxall=$(…)` masks the failure instead of handling it.)
        local cxall
        cxall=$(grep -c '^# Task Group:' "$memdir/MEMORY.md" 2>/dev/null) || cxall=0
        cx=$(( ${cxall:-0} - ck ))
        (( cx < 0 )) && cx=0
        counts="$ck $cx"
      else
        counts=$(_pack_scope_memory "$memdir" "$draft")
      fi
      kept="${counts%% *}"; excluded="${counts##* }"
      if (( kept == 0 )); then
        rm -rf "$draft"
        if [[ "$memory_mode" == "raw" ]]; then
          fail "$E_GENERIC" "agent '$name' has no memory files to export. Nothing written."
        fi
        # DIVE-7380: ZERO FACTS IS A DAY-ONE AGENT, NOT AN ERROR. The README's
        # `agent export <name> --with-memory` run on a fresh box's init agent
        # used to exit 1 here, so a new user's first export was a refusal. There
        # is nothing to review, so there is no draft to stop at: say why nothing
        # carried, then export the agent itself — the same config pack a plain
        # `agent export` writes. The deny-by-default filter is untouched; what
        # changes is only that an empty result is a pack, not a failure.
        warn "nothing shareable: 0 reference/project knowledge facts ($excluded private or opted-out). Only metadata.type 'reference' or 'project' facts are eligible — 'user' and 'feedback' are never exported. Exporting the agent without memory."
        mem_zero=1
      fi
      if (( ! mem_zero )); then
        # RAW WARNS, DISTILLED REFUSES (lodar, 2026-09-01: "but warn them"). The
        # scan is identical; only the consequence differs, because a distilled
        # pack is publishable and a raw one is the operator's own backup that they
        # have asked for by name. Warning without naming the files would be
        # atmospheric, so the tripwire's own file:line output is what they see.
        if [[ "$memory_mode" == "raw" ]]; then
          if ! _pack_secret_tripwire "$draft"; then
            warn "RAW EXPORT: the lines above look like credentials, and they WILL be in this file. It is a personal backup — do not publish it, do not paste it, and rotate anything real that appears there."
          fi
          warn "RAW EXPORT: this carries the agent's memory verbatim — including its private notes about you ('user'/'feedback' facts) and any fact tagged private, none of which a distilled pack contains."
        elif ! _pack_secret_tripwire "$draft"; then
          rm -rf "$draft"
          # DIVE-2679: name the ONE wrong turn this refusal invites. The reporter's next
          # move was --audience=self, because the usage text presents it as the escape
          # hatch; it is not one, and finding that out by re-running is a wasted cycle.
          fail "$E_GENERIC" "a scoped fact tripped the secret tripwire (file:line: rule above) — remove the credential or tag the fact 'private: true' (--audience=self does NOT bypass this)"
        fi
        # DIVE-2567: the draft exists to be REVIEWED, so here the leak-check REPORTS
        # rather than refuses — refusing to write the draft would leave the human
        # nothing to edit. The refusal is at seal time, over the same scan.
        local leaky=0
        if [[ "$audience" != "self" ]] && ! _pack_memory_leakscan "$draft" "$name"; then
          leaky=1
          warn "the lines above (file:line:category) carry operational detail a PUBLISHED pack must not: distill each one — state the LESSON without the host, name, id or path — or delete it. Sealing REFUSES while any remain (--audience=self exports it unscanned for your own backup)."
        fi
        chown -R "agent-${name}:agent-${name}" "/home/agent-${name}/.claude/pack-staging" 2>/dev/null || true
        ok "memory DRAFT ready for review — kept $kept knowledge fact(s), excluded $excluded private/opted-out (deny-by-default). REVIEW + EDIT: $draft — then SEAL: 5dive agent export $name --approve-memory=$draft. Nothing is packed until you approve." \
           '{name:$n, phase:"draft", draft:$d, kept:$k, excluded:$e, leakCheck:(if $lk==1 then "hits" elif $a=="self" then "skipped" else "clean" end)}' \
           --arg n "$name" --arg d "$draft" --argjson k "$kept" --argjson e "$excluded" \
           --argjson lk "$leaky" --arg a "$audience"
        return 0
      fi
    else
      # --- SEAL phase: the human reviewed/edited this dir; re-validate + pack it.
      # CRITICAL: re-apply deny-by-default scoping here too, so the type-gate holds
      # no matter what dir is passed — even the agent's RAW memory dir, or a draft
      # the human re-added a private fact to. Human review edits CONTENT; the tool
      # always re-enforces the {reference,project}-only filter + secret tripwire.
      _pack_take_named_facts approve_memory "$approve_memory" \
        || fail "$E_NOT_FOUND" "--approve-memory dir not found, or your account cannot read all of it: $approve_memory"
      [[ -d "$approve_memory" ]] || fail "$E_NOT_FOUND" "--approve-memory dir not found: $approve_memory"
      grep -q . < <(find "$approve_memory" -maxdepth 1 -name '*.md' 2>/dev/null) \
        || fail "$E_VALIDATION" "--approve-memory has no .md facts: $approve_memory"
      mem_tmp=$(mktemp -d)
      local scounts skept sexcl
      # The type-gate is re-enforced on seal for DISTILLED no matter what dir is
      # passed. For RAW the whole point is that it is not, so it copies verbatim
      # — the protection there is the audience refusal above, which already
      # guaranteed this pack cannot be a published one.
      if [[ "$memory_mode" == "raw" ]]; then
        scounts=$(_pack_raw_memory "$approve_memory" "$mem_tmp")
      else
        scounts=$(_pack_scope_memory "$approve_memory" "$mem_tmp")
      fi
      skept="${scounts%% *}"; sexcl="${scounts##* }"
      (( skept > 0 )) || { rm -rf "$mem_tmp"; fail "$E_GENERIC" "approved dir has 0 shareable knowledge facts after scoping ($sexcl excluded). Nothing sealed."; }
      if [[ "$memory_mode" == "raw" ]]; then
        _pack_secret_tripwire "$mem_tmp" \
          || warn "RAW EXPORT: sealing anyway — the credential-shaped lines above are going into the pack."
      elif ! _pack_secret_tripwire "$mem_tmp"; then
        rm -rf "$mem_tmp"
        fail "$E_GENERIC" "approved memory tripped the secret tripwire (file:line: rule above) — refusing to seal. Remove the credential from that fact, or tag it 'private: true', then retry. --audience=self does NOT bypass this (it only skips the operational-detail leak-check)."
      fi
      (( sexcl > 0 )) && warn "seal dropped $sexcl non-shareable fact(s) from the approved dir (type-gate re-enforced)"
      mem_src="$mem_tmp"
    fi
  fi

  # Stage an allowlist of identity files — NEVER a blanket copy (that would risk
  # sweeping in tokens/sessions/transcripts).
  local stage; stage=$(mktemp -d)
  local cfg model effort plugins
  cfg=$(_pack_agent_config "$name")
  # model/effort/plugins come from the agent's settings.json (no secrets there).
  model=$(jq -r '.model // empty'        "$cdir/settings.json" 2>/dev/null || true)
  # DIVE-4863: the effective level (per-model key first), not the legacy key.
  effort=$(settings_effective_effort <"$cdir/settings.json" 2>/dev/null || true)
  plugins=$(jq -c '.enabledPlugins // []' "$cdir/settings.json" 2>/dev/null || echo '[]')
  # DIVE-10026: the seat's own 5dive switches travel as config.env (filtered).
  local penv; penv=$(jq -c "$(_pack_env_jq) (.env // {}) | pack_env_allowed" "$cdir/settings.json" 2>/dev/null || echo '{}')
  [[ -n "$penv" && "$penv" != "{}" ]] && cfg=$(jq -c --argjson e "$penv" '. + {env: $e}' <<<"$cfg" 2>/dev/null || echo "$cfg")

  # Per-agent instructions (the identity doc) — copied verbatim if present.
  if [[ -f "$cdir/CLAUDE.md" ]]; then
    cp "$cdir/CLAUDE.md" "$stage/CLAUDE.md"
    # DIVE-8723: only the agent's own section travels; the seat blocks are re-made.
    _pack_cut_seat_tail "$stage/CLAUDE.md" || warn "could not trim the seat's own blocks from CLAUDE.md — exporting it whole"
  fi
  # Avatar (set on import/onboarding, DIVE-494) — carry it so the persona's
  # face.ref="avatar.png" round-trips and the gallery has a portrait.
  local has_avatar=0
  if [[ -f "$cdir/avatar.png" ]]; then
    cp "$cdir/avatar.png" "$stage/avatar.png" 2>/dev/null && has_avatar=1
  fi
  # DIVE-9724: the agent's demo page (~/.claude/demo) travels with it.
  _pack_demo_export "$cdir" "$stage"
  # Skills as source refs (reuse the skills spec; import re-adds them).
  #
  # DIVE-2678: this used to emit the skills DIRECTORY NAMES and nothing else, which
  # throws away the one fact import needs. A bare name is re-resolved by
  # parse_skill_spec against `<org>/skills` and NOWHERE else, so every skill that came
  # from any other repo became unresolvable the moment it was exported — the importer
  # then correctly, and silently-by-design, skipped it. Measured on two fresh seats:
  # 4 of 22 installed, the other 18 all third-party (none of them exist in
  # 5dive-ai/skills, verified by fetch). The skill's origin is not lost data: the
  # per-agent `.skills-manifest.json` already records the source cmd_skill_add
  # resolved it from. Carry it as the qualified `<owner/repo>:<id>` form whenever it
  # is NOT the default repo, and keep the short bare form when it is — so an
  # AGENTS.md stays readable and the common case is unchanged.
  local skills; skills=$(_pack_skill_refs "$cdir/skills")
  # DIVE-6202: and the BODIES, for the pack container only (a single-file export
  # still carries names). A bundle is read by harnesses with no skill registry to
  # re-resolve a ref from, so the body is what makes the skill arrive. The secret
  # tripwire below runs over these too.
  [[ "$format" == "pack" ]] && _pack_stage_skill_bodies "$cdir/skills" "$stage"
  # Hooks subset from settings (structure only; if a hook command embeds a
  # secret that is on the operator — we copy the hooks block verbatim from
  # settings, which by convention holds no tokens).
  local hooks; hooks=$(jq -c '.hooks // {}' "$cdir/settings.json" 2>/dev/null || echo '{}')

  # Stage approved persona memory (SEAL phase only). Deny-by-default already
  # filtered it; copy the human-approved facts under memory/.
  local mem_inc="false"
  if [[ -n "$mem_src" ]]; then
    mkdir -p "$stage/memory"
    cp "$mem_src"/*.md "$stage/memory/" 2>/dev/null || true
    # DIVE-3877: the LABEL is the mode that was actually staged. Hardcoding
    # "distilled" here shipped every raw pack describing itself as the
    # publishable kind — in the manifest, in --json, and in the success line —
    # so nothing on the wire distinguished a verbatim private backup from a
    # shareable pack. The refusal is a property of the bytes; the label has to
    # be one too, because the label is all a later reader has.
    mem_inc="$memory_mode"
    # DIVE-4541: the SHAPE of what is staged, which is not the same question as
    # the mode. A distilled codex export is already atoms (the draft converted
    # it); a RAW codex export is the three codex documents verbatim, and an
    # importer that does not know that will land a 143 KB MEMORY.md in a claude
    # memory dir and silently lose its tail. Old packs carry no field; `atoms`
    # is the right default for every pack written before this one.
    if [[ "$memory_mode" == "raw" && "$mem_kind_staged" == "codex" ]]; then
      mem_shape="codex-docs"
    fi
  fi

  # Emit a conforming OpenAgent persona.yaml (DIVE-656) so the pack is spec-valid
  # by construction and feeds the gallery. Derived from the staged identity doc;
  # never fatal — a pack without a persona is still importable.
  local has_persona="false"
  if _agent_to_persona "$name" "$stage" "$has_avatar" 2>/dev/null && [[ -f "$stage/persona.yaml" ]]; then
    has_persona="true"
  fi

  # DIVE-5559: WHICH marketplace persona this agent is (registry .pack.slug), so
  # the agent it is imported as is still that persona. Without it the importer
  # only had the new seat's name to go on, and a pack re-imported under any other
  # name ("agent" from agent.tar.gz) lost its role in the Mini App.
  local pack_slug; pack_slug=$(_pack_persona_slug_of "$name")

  # Build the manifest.
  jq -n \
    --argjson fmt "$PACK_FORMAT_VERSION" \
    --arg name "$name" \
    --arg ver "$FIVE_VERSION" \
    --argjson cfg "$cfg" \
    --arg model "$model" --arg effort "$effort" \
    --argjson plugins "$plugins" --argjson skills "$skills" --argjson hooks "$hooks" \
    --arg mem "$mem_inc" \
    --arg memshape "$mem_shape" \
    --argjson persona "$has_persona" \
    --arg packslug "$pack_slug" \
    '{
      packFormat: $fmt,
      agentName: $name,
      createdWith: $ver,
      includes: { memory: (if $mem=="false" then false else $mem end), memoryShape: (if $mem=="false" then null else $memshape end), persona: $persona },
      config: ($cfg + {
        model: (if $model=="" then null else $model end),
        effort: (if $effort=="" then null else $effort end)
      }),
      plugins: $plugins,
      skills: $skills,
      hooks: $hooks
    } + (if $packslug == "" then {} else {pack: {slug: $packslug}} end)' > "$stage/manifest.json"
  # DIVE-9720: the apps My apps shows for this seat, as apps[] + apps/<name>/
  # (the shape `agent import` installs, DIVE-9644). Staged BEFORE the bundle
  # manifest so each app file gets its sha256, and before the tripwire below so
  # an app folder's .env refuses the export like any other staged secret.
  local apps_j='[]'
  if [[ "$format" == "pack" ]] && (( with_apps )); then
    apps_j=$(_pack_export_apps "$name" "$stage") || apps_j='[]'
    jq -e 'type == "array"' <<<"$apps_j" >/dev/null 2>&1 || apps_j='[]'
    if [[ "$apps_j" != '[]' ]]; then
      jq --argjson a "$apps_j" '. + {apps: $a}' "$stage/manifest.json" > "$stage/manifest.json.$$" \
        && mv "$stage/manifest.json.$$" "$stage/manifest.json"
    fi
  fi
  [[ "$format" == "pack" ]] && _pack_bundle_manifest "$stage" "$has_persona"

  # A pack NEVER contains a token/key/credential — assert over the WHOLE stage
  # (incl. any memory/) before we tar so a future change can't silently leak.
  if ! _pack_secret_tripwire "$stage"; then
    rm -rf "$stage" "$mem_tmp"
    fail "$E_GENERIC" "refusing to export: a staged file looks like it contains a secret (safety tripwire). Nothing written.$([[ "$apps_j" != '[]' ]] && printf ' If it is under apps/, move the secret out of that app folder, or export with --no-apps.')"
  fi

  # DIVE-2567: memory CONTENT gate — ONE enforcement point, over the same staged
  # bytes both containers are built from, placed BEFORE the format branch below.
  # After DIVE-2565 memory can leave the box by two routes (the .tar.gz and the
  # single-file AGENTS.md); gating the stage rather than either writer is what
  # makes that two-and-only-two count irrelevant, and covers the third route the
  # next format adds. Fails closed for the publish audience.
  if [[ -d "$stage/memory" ]] && ! _pack_memory_publish_gate "$audience" "$stage/memory" "$name"; then
    rm -rf "$stage" "$mem_tmp"
    fail "$E_GENERIC" "refusing to export: staged memory carries operational detail (file:line above) — distill it, or use --audience=self"
  fi

  # DIVE-2565: same stage, different container. Renders AFTER the tripwire above,
  # so the single-file export can never carry something the tarball would refuse.
  if [[ "$format" == "agents-md" ]]; then
    # The default file may be there from an earlier export by another account.
    [[ -n "$out" ]] || { out="/tmp/${name}-AGENTS.md"; rm -f -- "/tmp/${name}-AGENTS.md"; }
    local made tool_refs; made=$(mktemp) || { rm -rf "$stage" "$mem_tmp"; fail "$E_GENERIC" "no temp file"; }
    if ! _agents_md_render "$stage" > "$made"; then
      rm -rf "$made" "$stage" "$mem_tmp"
      fail "$E_GENERIC" "failed to render the single-file export"
    fi
    tool_refs=$(_agents_md_tool_refs "$made")
    _own_rights_write "$out" 022 644 <"$made" \
      || { rm -rf "$made" "$stage" "$mem_tmp"; fail "$E_GENERIC" "could not write $out (it is written with your own access)"; }
    rm -f "$made"
    local n_hooks; n_hooks=$(jq -r '(.hooks // {}) | length' "$stage/manifest.json" 2>/dev/null || echo 0)
    local has_demo=0; [[ -d "$stage/demo" ]] && has_demo=1
    rm -rf "$stage"; [[ -n "$mem_tmp" ]] && rm -rf "$mem_tmp"
    (( has_avatar )) && warn "dropped the avatar (binary): a single-file export carries no image — use --format=pack to keep avatar.png"
    (( has_demo )) && warn "dropped the demo page (a video and pictures): a single-file export carries no media — use --format=pack to keep demo/"
    (( n_hooks > 0 )) && warn "dropped $n_hooks hook block(s): a single-file export never carries arbitrary shell (export --format=pack if you need them)"
    # DIVE-2749: hooks and avatar get a `dropped` declaration because they
    # VISIBLY cannot travel. Tool references inside the persona body get none,
    # because nothing knows they are harness-bound — so the body travels
    # byte-faithfully and instructs the reader to use tools it may not have.
    # Measured on DIVE-2575: `creative` is a claude agent, its exported body
    # names mcp__plugin_telegram_telegram__reply / AskUserQuestion /
    # ExitPlanMode, and a codex seat handed that file did NOT error — it
    # believed the instruction and asserted "the user reads my messages on
    # Telegram", false of a codex seat with channels none.
    #
    # NO EXISTING TEST CAN CATCH THIS CLASS: a round-trip test is
    # export/import/diff, and byte equality is MAXIMISED by exactly this
    # failure. The assertion that catches it is about the INTERSECTION with the
    # importing harness, which is a different question.
    #
    # We deliberately do NOT claim the target lacks these. Same discipline as
    # the skills warning below (DIVE-2583): at export time we do not know which
    # harness the file lands on, and unearned specificity is the mistake that
    # text already made once. The honest claim is narrower and still actionable
    # — these identifiers belong to THIS seat's harness, the file does not say
    # so, and a reader will follow them.
    #
    # Detection is two-part and NOT exhaustive, and the warning says so rather
    # than letting a clean run read as "no harness-bound references": `mcp__*`
    # is structural (any MCP tool, any harness), the named set is the Claude
    # pickers that actually show up in persona bodies. A silent pass here means
    # "none of the shapes we look for", never "portable".
    [[ -n "$tool_refs" ]] && warn "the body names harness-bound tool reference(s) and does not declare them as such: ${tool_refs} — these are identifiers of THIS seat's harness, they travel verbatim, and an importing harness that lacks them will not error, it will believe them (DIVE-2575). Verify each exists where you import, or edit the body. Detection covers mcp__* plus common native pickers and is NOT exhaustive"
    local skill_n; skill_n=$(jq -r 'length' <<<"$skills" 2>/dev/null || echo 0)
    # DIVE-2583: same correction as the rendered section — the FILE carries no
    # bodies (true everywhere); importing it still installs into the importing
    # seat's mapped skills dir, so do not tell the exporter that nothing lands
    # anywhere. No dir is named here on purpose: at export time we do not know
    # which type the file will be imported onto, and the old text's mistake was
    # exactly this kind of unearned specificity.
    (( skill_n > 0 )) && warn "skills travel as NAMES, not bodies ($skill_n listed in the file); the file says so. Importing it re-resolves each name from its source repo and installs what it can into the importing seat's skills dir — every harness has one"
    ok "exported '$name' as a single-file AGENTS.md (memory: $mem_inc) -> $out" \
       '{name:$n, file:$o, format:"agents-md", agentsMdFormat:$f, withMemory:($m != "false"), memory:$m, skills:$s, hooks:"dropped"}' \
       --arg n "$name" --arg o "$out" --argjson f "$AGENTS_MD_FORMAT_VERSION" --arg m "$mem_inc" --argjson s "$skills"
    return 0
  fi

  [[ -n "$out" ]] || { out="/tmp/${name}-pack-v${PACK_FORMAT_VERSION}.tar.gz"; rm -f -- "/tmp/${name}-pack-v${PACK_FORMAT_VERSION}.tar.gz"; }
  local made; made=$(mktemp) || { rm -rf "$stage" "$mem_tmp"; fail "$E_GENERIC" "no temp file"; }
  tar -czf "$made" -C "$stage" . 2>/dev/null || { rm -rf "$made" "$stage" "$mem_tmp"; fail "$E_GENERIC" "failed to write pack tarball"; }
  _own_rights_write "$out" 022 644 <"$made" \
    || { rm -rf "$made" "$stage" "$mem_tmp"; fail "$E_GENERIC" "could not write $out (it is written with your own access)"; }
  rm -f "$made"
  rm -rf "$stage"
  [[ -n "$mem_tmp" ]] && rm -rf "$mem_tmp"

  if [[ "$mem_inc" == "raw" ]]; then
    ok "exported '$name' (with RAW persona memory — self-only backup, do not publish) -> $out" \
       '{name:$n, pack:$o, withMemory:true, memory:$m, skills:$s, apps:($apps | map(.name))}' \
       --arg n "$name" --arg o "$out" --arg m "$mem_inc" --argjson s "$skills" --argjson apps "$apps_j"
  elif [[ "$mem_inc" == "distilled" ]]; then
    ok "exported '$name' (with distilled persona memory) -> $out" \
       '{name:$n, pack:$o, withMemory:true, memory:$m, skills:$s, apps:($apps | map(.name))}' \
       --arg n "$name" --arg o "$out" --arg m "$mem_inc" --argjson s "$skills" --argjson apps "$apps_j"
  elif (( mem_zero )); then
    ok "exported '$name' (0 memory facts carried — none shareable yet) -> $out" \
       '{name:$n, pack:$o, withMemory:false, memoryFacts:0, skills:$s, apps:($apps | map(.name))}' \
       --arg n "$name" --arg o "$out" --argjson s "$skills" --argjson apps "$apps_j"
  else
    ok "exported '$name' (config pack, no memory) -> $out" \
       '{name:$n, pack:$o, withMemory:false, skills:$s, apps:($apps | map(.name))}' \
       --arg n "$name" --arg o "$out" --argjson s "$skills" --argjson apps "$apps_j"
  fi
}

# ---- DIVE-4416: ONE flag table, two readers --------------------------------
# `hire <role> --from-market --dry-run` used to print the disclosure and exit 0
# on flags the real run rejects: hire collects everything it does not own into
# import_args and only ever hands them to cmd_import on the REAL run, so a
# preview graded nothing. The tables below are the single source of truth for
# what an import argv may contain; _import_parse_args walks an argv against
# them WITHOUT touching the box (the dry-run reader) and cmd_import's own loop
# defers to them for anything its explicit arms did not claim.
#
# Value flags are `=`-only, exactly as cmd_import's `--flag=*)` arms are: the
# space form (`--as nova`) falls through to "unknown flag" on the real run, so
# the validator must reject it too or the preview lies in the other direction.
_IMPORT_OWN_VALUE_FLAGS=(--as --channels --telegram-token --discord-token
                         --auth-profile --workdir --from-persona --type
                         --isolation --model --effort --provider --api-key
                         --from-url --from-openclaw --openclaw-agent)
_IMPORT_OWN_BOOL_FLAGS=(--report-import --allow-hooks)

# Create-only flags import FORWARDS verbatim into the cmd_create argv it already
# builds. hire's usage advertises "+ any 'agent import' flag" and an operator
# reasonably reads a hire as a create — the customer report that opened
# DIVE-4416 passed --heartbeat-every / --inherit-memory and got "unknown flag"
# from the real run only. These are the create flags that do not collide with
# something import computes itself (type/channels/isolation/model/auth-profile/
# workdir/tokens/--no-skills/--defer-auth/BYO), so forwarding them is additive.
# DIVE-4923: --human too. An imported seat's new bot came up in dmPolicy=pairing
# with allowFrom=[] and the owner's first DM got "Pairing required"; create
# already pre-pairs a named person (DIVE-4698), import simply never forwarded it.
_IMPORT_CREATE_PASSTHRU_VALUE_FLAGS=(--heartbeat-every --inherit-memory --base-url
                                     --telegram-home-channel --telegram-allowed-users
                                     --telegram-cos --telegram-cos-avatar --human
                                     --email-inbound --email-notices)
_IMPORT_CREATE_PASSTHRU_BOOL_FLAGS=(--no-heartbeat --no-team-bot --can-push --can-deploy)

# rc 0 if <arg> matches one of the <flag> names in value form (--flag=<v>).
_import_flag_is_value() {
  local a="$1"; shift; local f
  for f in "$@"; do [[ "$a" == "$f="* ]] && return 0; done
  return 1
}
# rc 0 if <arg> is exactly one of the <flag> names (boolean form).
_import_flag_is_bool() {
  local a="$1"; shift; local f
  for f in "$@"; do [[ "$a" == "$f" ]] && return 0; done
  return 1
}

# rc 0 if <arg> is a create-only flag import forwards into its cmd_create argv.
_import_create_passthru_ok() {
  _import_flag_is_value "$1" "${_IMPORT_CREATE_PASSTHRU_VALUE_FLAGS[@]}" && return 0
  _import_flag_is_bool  "$1" "${_IMPORT_CREATE_PASSTHRU_BOOL_FLAGS[@]}"  && return 0
  return 1
}

# DIVE-5820: the account a fresh box holds its free demo key in (5dive-api
# my5dive-profile.ts DEMO_AI_ACCOUNT; the Mini App's hireAccount reads the same).
IMPORT_DEMO_AI_ACCOUNT="demo-ai"

# _import_demo_ai_default <type> — rc 0 when an import with no --auth-profile
# should bind demo-ai: a claude seat, demo-ai holds a claude credential, and no
# other account and no shared login (connectors/anthropic.env) holds one. Any of
# those means the owner has an AI of their own, and the per-agent sign-in stays.
# DIVE-6843: never for an import an AGENT runs (cmd_agent_create.sh
# _create_caller_is_agent) — the demo AI is the owner's trial, and a lead's
# import keeps the per-agent sign-in so the owner is sent a link instead.
_import_demo_ai_default() {
  [[ "${1:-}" == "claude" && -n "${AUTH_PROFILES_DIR:-}" ]] || return 1
  declare -F _create_caller_is_agent >/dev/null && _create_caller_is_agent && return 1
  [[ -d "${AUTH_PROFILES_DIR}/${IMPORT_DEMO_AI_ACCOUNT}" ]] || return 1
  lazy_need auth_creds_present
  auth_creds_present claude "$IMPORT_DEMO_AI_ACCOUNT" >/dev/null 2>&1 || return 1
  auth_creds_present claude >/dev/null 2>&1 && return 1
  local d p
  for d in "${AUTH_PROFILES_DIR}"/*/; do
    [[ -d "$d" ]] || continue
    p=$(basename "$d")
    [[ "$p" == "$IMPORT_DEMO_AI_ACCOUNT" ]] && continue
    auth_creds_present claude "$p" >/dev/null 2>&1 && return 1
  done
  return 0
}

# DIVE-4414: an accepted --isolation value must either be applied or refused.
# Keep this validation shared with hire's validate-only path so --dry-run and a
# real import cannot disagree about whether a tier is valid.
_import_validate_isolation() {
  valid_isolation "$1" \
    || fail "$E_VALIDATION" "invalid --isolation (admin|standard|sandboxed)"
}

# Resolve the pack's tier without letting import's persona-only default replace
# a manifest value. The caller's value wins only when the flag was explicit.
# DIVE-6410: a box set to `seat-isolation=admin` outranks the manifest (a pack's
# tier is its author's guess; the box owner's setting is a decision), never the flag.
# DIVE-7143: under by-role (the default) an import on its own has no team lead:
# admin, which a manifest may narrow (an exported standard seat comes back
# standard) but never widen. Team import passes a member's tier explicitly.
_import_resolve_isolation() {
  local manifest_value="$1" requested_value="$2" requested_set="$3" rule=by-role
  declare -F box_seat_rule >/dev/null 2>&1 && rule=$(box_seat_rule)
  if (( requested_set )); then
    printf '%s' "$requested_value"
  elif [[ "$rule" == admin ]]; then
    printf 'admin'
  elif [[ "$rule" == by-role ]]; then
    case "$manifest_value" in standard|sandboxed) printf '%s' "$manifest_value" ;; *) printf 'admin' ;; esac
  else
    printf '%s' "$manifest_value"
  fi
}

# DIVE-4416 validate-only entry point. Walks an `agent import` argv and fails
# with the SAME message cmd_import's parser would, creating nothing and
# requiring no root. `hire --from-market` calls this before it resolves the
# market so a --dry-run preview and the real run agree on which flags are legal.
_import_parse_args() {
  local a
  for a in "$@"; do
    case "$a" in
      --isolation=*)
        _import_validate_isolation "${a#--isolation=}"
        ;;
      -*)
        _import_flag_is_value "$a" "${_IMPORT_OWN_VALUE_FLAGS[@]}" && continue
        _import_flag_is_bool  "$a" "${_IMPORT_OWN_BOOL_FLAGS[@]}"  && continue
        _import_create_passthru_ok "$a"                            && continue
        fail "$E_USAGE" "unknown flag: $a"
        ;;
      *) : ;;   # positional (the pack/slug) — the caller owns that check
    esac
  done
}

# DIVE-7848: does any login on this box sign a <type> seat in? The shared login
# (init's), or an account. Claude, Codex and Grok accounts are read per harness
# (_create_has_login); another type's account counts when it holds any key, as
# auth_creds_present reads it.
_import_box_has_ai() { # <type>
  local type="$1" d
  lazy_need _create_has_login
  _create_has_login "$type" && return 0
  [[ -n "${AUTH_PROFILES_DIR:-}" && -d "${AUTH_PROFILES_DIR}" ]] || return 1
  for d in "${AUTH_PROFILES_DIR}"/*/; do
    [[ -d "$d" ]] || continue
    _create_has_login "$type" "$(basename "$d")" && return 0
  done
  return 1
}

# DIVE-7848: a person at a terminal who can answer init's AI step. Never in
# --json, never off a TTY (the lead running the app's hire in chat), never
# when FIVEDIVE_NO_PROMPT is set.
_import_can_ask_ai() {
  [[ -t 0 && -t 2 ]] && (( ! ${JSON_MODE:-0} )) && [[ -z "${FIVEDIVE_NO_PROMPT:-}" ]] \
    && [[ "${EUID:-$(id -u)}" -eq 0 ]]
}

# DIVE-7848: ask once, then run init's AI step (_init_ai_step). A sign-in or a
# key it saves lands in the shared login, which the caller re-reads; a custom
# provider, or pi's or Codex-on-OpenRouter's key, comes back as the import's own
# --provider/--api-key (and --model), the create path init itself takes. The
# step runs in a subshell, so a sign-in that fails ends the step, not the import.
_import_connect_ai() { # <type> <agent>
  local type="$1" agent="$2" label now res
  lazy_need _init_ai_step _init_pick
  label="${type^}"
  case "$type" in
    claude) label="Claude Code" ;; codex) label="OpenAI Codex" ;; grok) label="xAI Grok CLI" ;;
    opencode) label="OpenCode" ;; openclaw) label="OpenClaw" ;; pi) label="Pi" ;;
  esac
  printf '\n  This server has no AI for %s yet. Without one, %s cannot think.\n\n' "$label" "$agent" >&2
  _init_pick now "Connect an AI now?" 1 \
    "now|Connect it now|Sign in or paste a key; $agent answers when this ends" \
    "later|Later|$agent starts by itself when you add an AI (sudo 5dive init)"
  [[ "$now" == now ]] || return 1
  if [[ ! -x "${TYPE_BIN[$type]:-/nonexistent}" ]]; then
    cmd_install "$type" >&2 || { warn "could not install the $label CLI — '$agent' waits for an AI instead"; return 1; }
  fi
  if ! res=$(
    auth_summary="" byo_provider="" byo_key="" create_provider="" create_key="" create_model=""
    { _init_ai_step "$type" "$label"; } >&2
    declare -p byo_provider byo_key create_provider create_key create_model
  ); then
    warn "the AI was not connected — '$agent' waits for one and starts by itself when you add it"
    return 1
  fi
  local byo_provider="" byo_key="" create_provider="" create_key="" create_model=""
  eval "$res"
  if [[ -n "$byo_provider" ]]; then
    p_provider="$byo_provider" p_api_key="$byo_key"
  elif [[ -n "$create_provider" ]]; then
    p_provider="$create_provider" p_api_key="$create_key"
    [[ -z "$create_model" ]] || { p_model="$create_model"; model="$create_model"; }
  fi
  return 0
}

# DIVE-11019: a pack declares its STANDING LOOPS, the recurring work an agent of
# that kind does from the moment it is hired (Root's watch, for one), in the
# manifest: "loops": [{"id","title","cron","prompt"[,"ceiling"]}]. Each becomes
# the same recurring row a team yaml's inline loop makes (_compose_apply_loops),
# with the same marker, so a later `team update` or `up` sees it as present and
# never doubles it. Only inline loops: a pack never pulls in another marketplace
# pack. A malformed entry is skipped with a warning; the import still succeeds,
# because a loop that will not register must not undo an agent that came up.
# DIVE-11060: a loop may say "atHire": true, and its first run fires at import
# instead of waiting for the first cron slot. That lets a watch run every 6 hours
# and still start the minute the agent is hired. The fire is the heartbeat
# materializer's: one standard todo cloned from the new template, with the
# template stamped last_fired_at, so the next slot's dedup sees it. It fires only
# for a loop this import registered, never on a re-import that found it there.
_PACK_LOOPS_MAX=8
_pack_loops_valid() {  # <manifest.json> -> JSON array of the well-formed loops
  jq -c '[(.loops // []) | if type == "array" then .[] else empty end
          | select(type == "object" and (.pack == null)
                   and ((.id // "") | type == "string" and test("^[a-z][a-z0-9-]{0,39}$"))
                   and ((.title // "") | type == "string" and length > 0 and length <= 120)
                   and ((.cron // "") | type == "string" and length > 0)
                   and ((.prompt // "") | type == "string" and length <= 4000)
                   and ((.atHire // false) | type == "boolean"))
          | {id, title, cron, prompt: (.prompt // ""), ceiling: (.ceiling // null), atHire: (.atHire == true)}]' "$1" 2>/dev/null || printf '[]'
}
# <agent> <loop id> -> rc 0 when the loop's first run was made. Materializes the
# template this import just registered exactly as a heartbeat fire does
# (_hb_materialize_recurring), unless an instance of it is already open.
_pack_loop_fire_now() {
  local as="$1" lid="$2" tid made
  tid=$(db "SELECT id FROM tasks WHERE kind='recurring' AND assignee=$(sqlq "$as")
              AND body LIKE '%'||$(sqlq "$(_compose_loop_marker "$lid")")||'%'
            ORDER BY id DESC LIMIT 1;" 2>/dev/null | head -1)
  [[ "$tid" =~ ^[0-9]+$ ]] || return 1
  # One transaction (DIVE-11363): a heartbeat tick between the insert and the
  # stamp would read the template as never fired and fire it again.
  made=$(db "BEGIN IMMEDIATE;
             INSERT INTO tasks (title, body, priority, assignee, created_by, kind, from_template_id, fresh)
               SELECT title, body, priority, assignee, created_by, 'standard', id, fresh FROM tasks
               WHERE id=${tid} AND NOT EXISTS (SELECT 1 FROM tasks i WHERE i.from_template_id=${tid}
                                                 AND i.status NOT IN ('done','cancelled'));
             UPDATE tasks SET last_fired_at=datetime('now') WHERE id=${tid} AND changes()=1;
             SELECT changes();
             COMMIT;" 2>/dev/null | tail -1)
  [[ "$made" == "1" ]]
}
_pack_apply_loops() {  # <manifest.json> <agent>
  local mf="$1" as="$2" all valid n_all n
  n_all=$(jq '(.loops // []) | if type == "array" then length else 1 end' "$mf" 2>/dev/null || echo 0)
  [[ "$n_all" =~ ^[0-9]+$ ]] && (( n_all > 0 )) || return 0
  valid=$(_pack_loops_valid "$mf"); n=$(jq 'length' <<<"$valid")
  (( n == n_all )) || warn "the pack declares $n_all loop(s) and $((n_all - n)) of them are malformed or name another pack: skipped"
  (( n > _PACK_LOOPS_MAX )) && { warn "the pack declares $n loops; only the first $_PACK_LOOPS_MAX are set up"; n=$_PACK_LOOPS_MAX; }
  lazy_need _compose_self _compose_loop_present _compose_loop_marker
  local self i L lid title cron prompt ceiling athire body made=0 had=0 bad=0 fired=0
  self=$(_compose_self)
  for (( i = 0; i < n; i++ )); do
    L=$(jq -c ".[$i]" <<<"$valid")
    lid=$(jq -r .id <<<"$L"); title=$(jq -r .title <<<"$L"); cron=$(jq -r .cron <<<"$L")
    prompt=$(jq -r .prompt <<<"$L"); ceiling=$(jq -r '.ceiling // empty' <<<"$L")
    athire=$(jq -r .atHire <<<"$L")
    if ! valid_cron_expr "$cron" 2>/dev/null; then
      warn "pack loop '$lid' has a schedule that is not a 5-field cron ('$cron'): skipped"; ((bad++)) || true; continue
    fi
    if _compose_loop_present "$as" "$lid" "$title"; then ((had++)) || true; continue; fi
    body="$prompt"; [[ -n "$body" ]] && body+=$'\n\n'
    body+="— $(_compose_loop_marker "$lid") runs on '${cron}'."
    [[ -n "$ceiling" ]] && body+=" advisory budget: ${ceiling} tokens/run (bound hard with: 5dive usage budget $as)."
    if bash "$self" task add --materialized "--body=$body" "--recurring=$cron" \
         "--assignee=$as" --no-verify -- "$title" </dev/null >/dev/null 2>&1; then
      ((made++)) || true
      if [[ "$athire" == "true" ]]; then
        if _pack_loop_fire_now "$as" "$lid"; then ((fired++)) || true
        else warn "pack loop '$lid' is set up but its first run did not start now: it starts at the first '$cron' slot"; fi
      fi
    else
      warn "pack loop '$lid' did not register: '$title' on '$cron' has no recurring row (re-run the import to retry)"
      ((bad++)) || true
    fi
  done
  local tail=""; (( fired > 0 )) && tail+=", $fired running now"; (( bad > 0 )) && tail+=", $bad failed"
  (( made + had + bad > 0 )) && step "Standing loops: $made set up, $had already there$tail"
  (( bad == 0 ))
}

cmd_import() {
  require_root
  local pack="" as="" channels="" tg_token="" dc_token="" profile="" workdir=""
  local report_import=0 import_slug="" allow_hooks=0
  # DIVE-658 #2: provision straight from an OpenAgent persona file. The persona
  # carries identity only; these flags supply the 5dive runtime config the pack
  # would otherwise hold (sane defaults; only consumed in --from-persona mode).
  # DIVE-1317: --type/--model/--effort must be honored for a PACK/marketplace
  # import too, not only --from-persona. Default p_type EMPTY so we can tell
  # "explicitly asked for <type>" apart from "took the pack's baked-in type";
  # the from-persona synth defaults it to claude locally below.
  local from_persona="" p_type="" p_iso="standard" p_iso_set=0 p_model="" p_effort=""
  local from_url="" from_share=0
  local from_openclaw="" oc_agent=""   # DIVE-12212
  # DIVE-2676: BYO credentials on the import path. Without these an import onto
  # an API-key-only seat provisions an agent that cannot reach a model at all.
  local p_provider="" p_api_key=""
  # DIVE-4416: create-only flags forwarded verbatim into the cmd_create argv.
  local -a create_passthru=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --as=*)              as="${1#--as=}" ;;
      --channels=*)        channels="${1#--channels=}" ;;
      --telegram-token=*)  tg_token="${1#--telegram-token=}" ;;
      --discord-token=*)   dc_token="${1#--discord-token=}" ;;
      --auth-profile=*)    profile="${1#--auth-profile=}" ;;
      --workdir=*)         workdir="${1#--workdir=}" ;;
      --from-persona=*)    from_persona="${1#--from-persona=}" ;;
      --from-url=*)        from_url="${1#--from-url=}" ;;
      --from-openclaw=*)   from_openclaw="${1#--from-openclaw=}"
                            [[ -n "$from_openclaw" ]] || fail "$E_USAGE" "--from-openclaw needs the folder, like --from-openclaw=~/.openclaw" ;;
      --openclaw-agent=*)  oc_agent="${1#--openclaw-agent=}" ;;
      --type=*)            p_type="${1#--type=}" ;;
      --isolation=*)       p_iso="${1#--isolation=}"; p_iso_set=1
                            _import_validate_isolation "$p_iso" ;;
      --model=*)           p_model="${1#--model=}" ;;
      --effort=*)          p_effort="${1#--effort=}" ;;
      --provider=*)        p_provider="${1#--provider=}" ;;
      --api-key=*)         p_api_key="${1#--api-key=}" ;;
      # DIVE-644: opt-in, default-OFF import telemetry. Only meaningful for a
      # registry-slug import (a local .tar.gz has no public slug to report).
      --report-import)     report_import=1 ;;
      # DIVE-995: hooks are arbitrary shell that auto-run on the new agent's tool
      # events (the agentjacking surface of third-party packs). Deny-by-default:
      # a pack's hooks are STRIPPED on import unless the importer opts in here.
      --allow-hooks)       allow_hooks=1 ;;
      # DIVE-4416: not one of ours — forward it to cmd_create if it is a create
      # flag we can pass through untouched, otherwise fail exactly as before.
      -*)                  if _import_create_passthru_ok "$1"; then
                             create_passthru+=("$1")
                           else
                             fail "$E_USAGE" "unknown flag: $1"
                           fi ;;
      *)                   [[ -z "$pack" ]] && pack="$1" || fail "$E_USAGE" "extra arg: $1" ;;
    esac
    shift
  done
  [[ -n "$as" ]]   || fail "$E_USAGE" "--as=<name> is required (the new agent's name)"
  # DIVE-12212: an OpenClaw set up without 5dive (cmd_import_openclaw.sh). It is
  # not a pack: nothing below this block applies to it.
  if [[ -n "$from_openclaw" ]]; then
    [[ -z "$pack$from_persona$from_url" ]] \
      || fail "$E_USAGE" "give ONE of a pack, --from-openclaw, --from-persona or --from-url"
    [[ -z "$p_type" || "$p_type" == claude ]] \
      || fail "$E_VALIDATION" "an OpenClaw agent comes over to Claude Code only for now (leave --type out)"
    [[ -z "$dc_token$p_provider$p_api_key" ]] && (( ! report_import && ! allow_hooks )) \
      || fail "$E_USAGE" "--from-openclaw does not take --discord-token, --provider, --api-key, --report-import or --allow-hooks"
    # A `~` after `=` reaches us as typed: it is the caller's home, not root's.
    if [[ "$from_openclaw" == "~" || "$from_openclaw" == "~/"* ]]; then
      local oc_who oc_home; oc_who=$(_sudo_caller) || oc_who=root
      oc_home=$(getent passwd "$oc_who" | cut -d: -f6); from_openclaw="$oc_home${from_openclaw:1}"
    fi
    [[ "$from_openclaw" == /* ]] || from_openclaw="$PWD/$from_openclaw"
    (( p_iso_set )) && create_passthru+=("--isolation=$p_iso")
    [[ -n "$workdir" ]] && create_passthru+=("--workdir=$workdir")
    [[ -n "$p_model" ]] && create_passthru+=("--model=$p_model")
    [[ -n "$p_effort" ]] && create_passthru+=("--effort=$p_effort")
    _import_from_openclaw "$from_openclaw" "$oc_agent" "$as" "$profile" "$channels" "$tg_token" ${create_passthru[@]+"${create_passthru[@]}"}
    return
  fi
  [[ -z "$oc_agent" ]] || fail "$E_USAGE" "--openclaw-agent goes with --from-openclaw=<folder>"
  _pack_take_named pack

  # DIVE-5114: a pack by URL. 5dive-api hands a partner box a short-lived signed
  # link to a pack from the partner's PRIVATE registry, so the box fetches one
  # tarball and never sees the registry or its credential. From here on it is a
  # local .tar.gz on the normal path (safe-extract, manifest checks, hook strip).
  local url_tmp=""
  if [[ -n "$from_url" ]]; then
    [[ -z "$pack" && -z "$from_persona" ]] \
      || fail "$E_USAGE" "give ONE of a pack, --from-persona or --from-url"
    [[ "$from_url" =~ ^https://[^[:space:]]+$ ]] \
      || fail "$E_VALIDATION" "--from-url must be an https URL"
    # DIVE-7782: a share link (https://<box>/a/<id>, as `agent share` prints it)
    # is a stranger's agent. Its pack sits beside the page; the copy is untrusted,
    # so it starts at standard (sandboxed is allowed, admin never) and its hooks
    # stay stripped whatever --allow-hooks says.
    if [[ "$from_url" =~ ^(https://[^[:space:]?#]+)/a/([A-Za-z0-9_-]{22})(/|/pack\.tar\.gz)?$ ]]; then
      from_share=1
      from_url="${BASH_REMATCH[1]}/a/${BASH_REMATCH[2]}/pack.tar.gz"
      [[ "$p_iso_set" == 1 && "$p_iso" == admin ]] \
        && fail "$E_VALIDATION" "a shared agent is community-made and starts at standard, never admin (grant it more later, once you trust it: 5dive agent grant <name> admin)"
      [[ "$p_iso_set" == 1 && "$p_iso" == sandboxed ]] || { p_iso=standard; p_iso_set=1; }
      allow_hooks=0
      step "A shared agent is community-made: it starts at standard isolation. Look it over, and connect your own keys."
    fi
    step "Fetching pack from $(_pack_url_host "$from_url")"
    url_tmp=$(_pack_fetch_url "$from_url") \
      || fail "$E_GENERIC" "could not fetch the pack from $(_pack_url_host "$from_url") (expired or unreachable link)"
    pack="$url_tmp"
  fi

  # Persona mode: synthesize a v1 pack from the OpenAgent persona, then fall into
  # the normal pack-import flow below (the synth tarball IS the pack).
  local persona_tmp=""
  if [[ -n "$from_persona" ]]; then
    [[ -z "$pack" ]] || fail "$E_USAGE" "give a pack OR --from-persona, not both"
    local persona_named="$from_persona"
    [[ -f "$from_persona" ]] && _own_rights_take from_persona "$from_persona" \
      || fail "$E_NOT_FOUND" "persona file not found: $from_persona"
    local synth_type="${p_type:-claude}"
    step "Synthesizing pack from OpenAgent persona '$persona_named' (type=$synth_type)"
    persona_tmp=$(_persona_to_pack "$from_persona" "$synth_type" "$p_iso" "$p_model" "$p_effort") \
      || fail "$E_VALIDATION" "could not build a pack from persona '$persona_named' (is it a valid OpenAgent persona?)"
    pack="$persona_tmp"
  fi
  [[ -n "$pack" ]] || fail "$E_USAGE" "usage: 5dive agent import <pack>|--from-persona=<file.persona.yaml>|--from-url=<https-url>|--from-openclaw=<folder> --as=<name> [--type=claude] [--isolation=admin|standard|sandboxed] [--channels=...] [--telegram-token=-] [--discord-token=-] [--auth-profile=...] [--workdir=...] [--human=<id>]"

  # DIVE-2565: a single-file AGENTS.md export is a pack too. Explode it back into
  # a v1 stage and re-tar, so EVERYTHING below — safe-extract, manifest
  # validation, the DIVE-995 disclosure, hook stripping, memory seeding, skill
  # re-add — runs on the identical path. One import flow, not two.
  local md_tmp=""
  if [[ -f "$pack" ]] && _agents_md_is "$pack"; then
    step "Reading single-file agent export '$pack' (AGENTS.md)"
    md_tmp=$(_agents_md_to_pack "$pack") \
      || fail "$E_VALIDATION" "could not parse '$pack' as a 5dive single-file agent export"
    pack="$md_tmp"
  fi

  # A bare slug (not a local file) → resolve from the character-pack git registry.
  local resolved_tmp=""
  if [[ ! -f "$pack" ]]; then
    if [[ "$pack" =~ ^[a-z0-9][a-z0-9_-]*$ ]]; then
      step "Resolving '$pack' from the character-pack registry"
      import_slug="$pack"   # remember the registry slug for opt-in --report-import
      local fetch_rc
      if resolved_tmp=$(_marketplace_fetch_pack "$pack"); then
        :
      else
        fetch_rc=$?
        _marketplace_fetch_pack_fail "$pack" "$fetch_rc"
      fi
      pack="$resolved_tmp"
    else
      fail "$E_NOT_FOUND" "pack not found: $pack"
    fi
  fi

  # Reject an existing target up front — import recreates, it never overlays.
  local reg; reg=$(registry_read)
  jq -e --arg n "$as" '.agents[$n]' <<<"$reg" >/dev/null 2>&1 \
    && fail "$E_VALIDATION" "agent '$as' already exists — pick a fresh --as=<name> (import never overlays an existing agent)"

  # Unpack into an isolated stage and validate the manifest before touching anything.
  local stage; stage=$(mktemp -d)
  _pack_safe_extract "$pack" "$stage" || { local rc=$?; rm -rf "$stage" "$resolved_tmp" "$persona_tmp" "$md_tmp" "$url_tmp"
    (( rc == 2 )) && fail "$E_VALIDATION" "pack rejected: contains unsafe members (path traversal, absolute paths, or sym/hardlinks), refusing to extract"
    fail "$E_GENERIC" "could not read pack (expected a .tar.gz from 'agent export')"; }
  # DIVE-11179: a hire goes on without files the registry could not hand over, and says so.
  local gaps_j='[]' gaps_why=""
  if [[ -n "$resolved_tmp" && -s "$stage/$PACK_GAPS_FILE" ]]; then
    gaps_j=$(_pack_gaps_json "$stage"); gaps_why=$(_pack_gaps_why "$stage")
  fi
  rm -f "$stage/$PACK_GAPS_FILE"
  [[ -n "$resolved_tmp" ]] && rm -f "$resolved_tmp"
  [[ -n "$persona_tmp" ]] && rm -f "$persona_tmp"
  [[ -n "$md_tmp" ]] && rm -f "$md_tmp"
  [[ -n "$url_tmp" ]] && rm -f "$url_tmp"
  [[ -f "$stage/manifest.json" ]] \
    || { rm -rf "$stage"; fail "$E_VALIDATION" "pack has no manifest.json — not a 5dive agent pack"; }

  local pf; pf=$(jq -r '.packFormat // empty' "$stage/manifest.json" 2>/dev/null)
  # DIVE-6202: an `openagent export` bundle has no packFormat; adopt it.
  # Before the adopt below, which moves the persona to persona.yaml.
  _pack_bundle_verify "$stage"
  local adopted=0
  if [[ -z "$pf" ]]; then
    adopted=1
    local adopt_err
    adopt_err=$(_pack_adopt_openagent_bundle "$stage" 2>&1) \
      || { rm -rf "$stage"; fail "$E_VALIDATION" "${adopt_err:-not a 5dive agent pack or OpenAgent bundle}"; }
    step "Reading an OpenAgent agent bundle (from $(jq -r '.source_harness // "?"' "$stage/manifest.json"))"
    pf=$(jq -r '.packFormat // empty' "$stage/manifest.json" 2>/dev/null)
  fi
  [[ "$pf" =~ ^[0-9]+$ ]] \
    || { rm -rf "$stage"; fail "$E_VALIDATION" "pack manifest missing packFormat"; }
  (( pf <= PACK_FORMAT_VERSION )) \
    || { rm -rf "$stage"; fail "$E_VALIDATION" "pack format v$pf is newer than this CLI supports (v$PACK_FORMAT_VERSION) — upgrade 5dive"; }

  # Memory mode: false (config pack), "distilled" (DIVE-472 — human-approved
  # knowledge facts under memory/, seeded after create) or "raw" (DIVE-3877 — a
  # verbatim self-only backup being restored). Reject anything else.
  local mem_inc; mem_inc=$(jq -r '.includes.memory // false' "$stage/manifest.json")
  if [[ "$mem_inc" != "false" && "$mem_inc" != "distilled" && "$mem_inc" != "raw" ]]; then
    rm -rf "$stage"; fail "$E_VALIDATION" "pack declares unsupported memory mode '$mem_inc'"
  fi
  # DIVE-3877: raw became nameable on the wire in the same change that made it
  # importable. Say what it is at the moment it lands, because the person doing
  # the import is not always the person the private facts are about.
  [[ "$mem_inc" == "raw" ]] && warn "this pack carries RAW memory — the source agent's facts verbatim, including its private 'user'/'feedback' notes about a specific person. That is a restore of someone's own backup, not a shareable pack: import it only if that person is you."

  # DIVE-840: a deploy-time persona may bundle its private ed25519 signing key
  # under the sanctioned ext namespace so an imported agent can OWN its identity
  # (sign) instead of just carrying a public-key rarity. Extract it into a
  # transient, agent-invisible file inside the 0700 stage dir and STRIP it from
  # persona.yaml NOW — before the CLAUDE.md render, the persona.yaml install, and
  # any card re-render below ever read the file, so the secret never persists in
  # the pack. The keystore install happens after the agent user exists (below);
  # every failure path already `rm -rf "$stage"`, which scrubs the transient key.
  local signing_keyfile="" has_signing_key=0
  if [[ -f "$stage/persona.yaml" ]]; then
    signing_keyfile="$stage/.signing_key"; : >"$signing_keyfile"; chmod 600 "$signing_keyfile"
    local _srk=0; _persona_strip_signing_key "$stage/persona.yaml" "$signing_keyfile" || _srk=$?
    if (( _srk == 0 )); then
      has_signing_key=1                                    # key extracted + stripped
    elif (( _srk == 9 )); then
      rm -f "$signing_keyfile"; signing_keyfile=""         # clean, no key — proceed sign-less
    else
      # FAIL CLOSED: the strip ERRORED (e.g. pyyaml missing, unreadable YAML), so
      # persona.yaml may STILL contain the private key. Never fall through to the
      # install below — abort the whole import rather than risk leaking the key.
      rm -f "$signing_keyfile"; rm -rf "$stage"
      fail "$E_GENERIC" "could not process the persona's signing key (rc=$_srk) — aborting import to avoid leaking a private key"
    fi
  fi

  # DIVE-6202: a pack carries no secrets, and that is now checked on the way IN
  # as well as out, because a bundle can come from `openagent export` or a hand,
  # not only from this CLI's own tripwired export. After the signing-key strip
  # above (that key is the one sanctioned secret, and it is out of the stage now);
  # the transient key file is set aside for the scan. A RAW memory pack is the
  # owner's own 5dive backup, which export already let through with a warning, so
  # it warns here too instead of refusing the restore. An adopted openagent bundle
  # is not one: its writer refuses secrets, so one found here was put in by hand.
  if ! _pack_import_secret_gate "$stage" "$mem_inc" "$adopted" "$signing_keyfile"; then
    rm -rf "$stage"
    fail "$E_VALIDATION" "refusing to import: a file in the pack looks like it holds a secret (file:line: rule above). A pack never carries one — remove it and re-export."
  fi

  # DIVE-8723: a pack exported (or shared) before export trimmed it carries the
  # source seat's own blocks under its section; they are re-made on this seat.
  _pack_cut_seat_tail "$stage/CLAUDE.md" || true

  # DIVE-656 + DIVE-8723: a pack's OpenAgent persona.yaml renders CLAUDE.md only
  # when the pack carries no CLAUDE.md of its own. A pack that has one (a partner
  # or marketplace-shaped pack, a share, an export) is installed from that text as
  # a catalogue hire is; the persona still lands at ~/.claude/persona.yaml below
  # for the card, the voice and the avatar. Runs before the rename below so the
  # name swap still applies to the rendered doc.
  if [[ -f "$stage/persona.yaml" ]] && ! _pack_has_own_doc "$stage"; then
    if _persona_render_claudemd "$stage/persona.yaml" "$stage/CLAUDE.md.oa.$$" 2>/dev/null; then
      mv "$stage/CLAUDE.md.oa.$$" "$stage/CLAUDE.md"
      step "Identity sourced from the pack's OpenAgent persona.yaml"
    else
      rm -f "$stage/CLAUDE.md.oa.$$"
      warn "pack's persona.yaml is not a valid OpenAgent persona — using the packed CLAUDE.md"
    fi
  fi

  # Rename the persona to the chosen --as name (CLAUDE.md + card + seed memory) so
  # an imported agent doesn't keep introducing itself by the pack's original name.
  local orig_name; orig_name=$(jq -r '.agentName // empty' "$stage/manifest.json")
  [[ -n "$orig_name" ]] && _pack_rename_persona "$stage" "$orig_name" "$as"

  # Derive create inputs from the manifest; explicit flags win.
  local type isolation m_workdir model effort
  type=$(jq -r '.config.type // empty'         "$stage/manifest.json")
  isolation=$(jq -r '.config.isolation // empty' "$stage/manifest.json")
  m_workdir=$(jq -r '.config.workdir // empty'    "$stage/manifest.json")
  # DIVE-9196: a pack's .config.authProfile is never read. Older packs carry
  # the exporter's sign-in name; this box's own defaults below pick the account.
  model=$(jq -r '.config.model // empty'         "$stage/manifest.json")
  effort=$(jq -r '.config.effort // empty'       "$stage/manifest.json")
  # DIVE-1317: explicit runtime flags override the pack's baked-in config so a
  # marketplace hire is harness-agnostic — `agent import <slug> --type=codex`
  # provisions a codex agent instead of silently taking the pack's claude type.
  # (from-persona already baked p_type into the manifest above, so p_type is
  # empty there and the manifest value stands.)
  [[ -n "$p_type" ]]   && type="$p_type"
  isolation=$(_import_resolve_isolation "$isolation" "$p_iso" "$p_iso_set")
  # DIVE-7118: the README's fresh-box path is `init`, then `agent import olivia`.
  # create makes the FIRST agent on an empty box admin so the box has a lead
  # (_create_default_isolation), but import always passed the pack's tier, and a
  # pack's `standard` is an explicit --isolation to create, so the head agent came
  # up unable to run the team. A pack tier is its author's guess (DIVE-6410), so
  # here the box's bootstrap rule wins over it; an explicit flag and a pack that
  # asks to be sandboxed are kept.
  if (( ! p_iso_set )) && [[ "$isolation" == standard ]] \
     && [[ "$(registry_read 2>/dev/null | jq -r '(.agents // {}) | length' 2>/dev/null || echo 1)" == 0 ]]; then
    isolation=admin
    step "First agent on this box: admin, so it can run the team (pass --isolation=standard to keep it least-privilege)"
  fi
  # DIVE-7782: a pack a share made says so in its manifest; however it got here
  # (a link, a downloaded file), it never comes up admin.
  if [[ "$from_share" == 1 ]] || jq -e '.share.community_made == true' "$stage/manifest.json" >/dev/null 2>&1; then
    [[ "$isolation" == admin || -z "$isolation" ]] && isolation=standard
  fi
  [[ -n "$p_model" ]]  && model="$p_model"
  [[ -n "$p_effort" ]] && effort="$p_effort"
  # DIVE-2303: resolve a family ALIAS to the full current id before it reaches
  # settings.json. A pack may legitimately carry model:"opus" — that is the whole
  # point, so a published character does not freeze on the id that was current the
  # day it was packed — but the value below is written RAW into a brand-new agent's
  # settings.json, and per src/lib/models.sh (DIVE-506/536) Claude Code >= 2.1.181
  # runs a startup migration that STRIPS a bare alias from a FRESH config dir. An
  # imported agent's config dir is always fresh, so without this the agent would
  # silently lose its pin on first boot and fall back to the runtime default —
  # while the manifest still read correctly, which is what makes it hard to see.
  # A full id passes through resolve_model_alias untouched, so this is a no-op for
  # packs that deliberately pin.
  # DIVE-5163: keep what the pack ASKED for — re-resolved against the bound
  # account below, once the profile is known.
  local model_req="$model"
  [[ -n "$model" ]] && model=$(resolve_model_alias "$model")
  [[ -n "$type" ]] || { rm -rf "$stage"; fail "$E_VALIDATION" "manifest has no agent type"; }
  is_known_type "$type" || { rm -rf "$stage"; fail "$E_NOT_FOUND" "unknown --type '$type' (known: ${!TYPE_BIN[*]})"; }
  # DIVE-2568: a pack is target-agnostic, but "agnostic" is not "unbounded" — the
  # persona has to have somewhere to land. Refuse an unhostable target HERE,
  # before cmd_create makes a unix account, a home and a systemd unit for an
  # agent that would come up with none of the character it was hired for.
  # is_known_type is not enough on its own: hermes and openclaw pass it and have
  # no TYPE_PERSONA_FILE entry, so today they provision and then silently drop
  # the entire payload (persona_install_doc warns and returns 1, import carries
  # on and reports success).
  local -a _lands=(); mapfile -t _lands < <(_pack_harness_targets "$stage/manifest.json")
  if ! grep -qxF -- "$type" < <(printf '%s\n' "${_lands[@]+"${_lands[@]}"}"); then
    local _why="this CLI has no probe-verified persona path for a '$type' seat, so the pack's identity doc would never reach the model (DIVE-2223)"
    if _pack_targets_declared "$stage/manifest.json"; then
      _why="the pack narrows itself to: $(jq -r '(.config.targets // []) | join(", ")' "$stage/manifest.json")"
    fi
    rm -rf "$stage"
    fail "$E_VALIDATION" "this pack cannot be imported onto a '$type' agent — ${_why}. It lands on: ${_lands[*]:-(nothing on this box)}"
  fi
  [[ -n "$workdir" ]] || workdir="$m_workdir"
  # DIVE-7152: a hire that names no account and no harness goes to the login
  # the owner added last, and its harness follows it: add ChatGPT next to Claude
  # and the next pack hired runs on Codex there. Only onto a harness the pack
  # lands on; a Claude-only model or effort pin is dropped on the way, as
  # `--type=` drops it. With no login added, the rules below are unchanged.
  # DIVE-8481: a Gemini default only for a pack that lands on antigravity; any
  # other pack skips it and gets what it got before Gemini was counted.
  if [[ -z "$profile" && -z "$p_type" && -z "$p_provider" && -z "$p_api_key" ]]; then
    lazy_need account_default_v
    local _dtypes=""
    grep -qxF antigravity < <(printf '%s\n' "${_lands[@]+"${_lands[@]}"}") || _dtypes="claude codex grok"
    if account_default_v "$_dtypes" \
       && grep -qxF -- "$ACCOUNT_DEFAULT_TYPE" < <(printf '%s\n' "${_lands[@]+"${_lands[@]}"}"); then
      profile="$ACCOUNT_DEFAULT_ACCOUNT"
      if [[ "$ACCOUNT_DEFAULT_TYPE" != "$type" ]]; then
        type="$ACCOUNT_DEFAULT_TYPE"
        if [[ "$type" != claude ]]; then
          [[ "$model_req" =~ ^(opus|sonnet|fable|haiku)$|^claude- ]] && { model=""; model_req=""; }
          # DIVE-9623: a codex seat keeps the effort (its own config key).
          if [[ "$type" == codex ]]; then effort=$(_pack_codex_effort "$effort"); else effort=""; fi
        elif [[ -n "$model_req" && ! "$model_req" =~ ^(opus|sonnet|fable|haiku)$|^claude- ]]; then
          model=""; model_req=""
        fi
      fi
      step "No --auth-profile: using '$profile', the login added last on this box ($type)"
    fi
  fi
  # DIVE-5820: a fresh box's only AI is the free demo-ai account. A hire that
  # names no account (an older dashboard, a script) used to get the empty
  # per-agent profile below and launch DEGRADED next to a working login. Bind
  # demo-ai instead, but only when nothing else on the box could be meant: a
  # claude seat, no BYO key, and no other account or shared login with claude.
  if [[ -z "$profile" && -z "$p_provider" && -z "$p_api_key" ]] \
     && _import_demo_ai_default "$type"; then
    profile="$IMPORT_DEMO_AI_ACCOUNT"
    step "No --auth-profile: using this box's free demo AI account '$profile' (connect your own AI to move it)"
  fi
  # DIVE-620: a dashboard marketplace import passes no --auth-profile and packs
  # carry no profile, so $profile is empty here. Without a profile the agent is
  # created with no authProfile binding AND no agents.d/<name>-auth.env symlink,
  # so it boots with no creds AND a later dashboard re-auth (which selects agents
  # by authProfile == <name>) matches nothing and never heals it. Default the
  # profile to the new agent's name and still defer auth (below) — create
  # pre-makes the empty profile dir + symlink, a harmless no-op until first
  # sign-in, and re-auth then targets authProfile=<name> correctly.
  # DIVE-7028: ...and a box with one signed-in Claude account of the owner's uses
  # it (the self-hoster's only AI), not an empty per-agent profile to sign in again.
  if [[ -z "$profile" && -z "$p_provider" && -z "$p_api_key" ]] \
     && declare -F _create_sole_account >/dev/null; then
    local _sole_account
    if _sole_account=$(_create_sole_account "$type"); then
      profile="$_sole_account"
      step "No --auth-profile: using this box's one signed-in AI account '$profile'"
    fi
  fi
  # DIVE-7118: `init`'s API-key and sign-in steps save into the box's SHARED
  # login, not an account, and _create_sole_account steps aside for it ("a seat
  # with no account uses that"). create does; import did not: the line below
  # gave the head agent a new, empty per-agent account and deferred its login,
  # beside the key init had just saved. With the shared login holding this
  # type's credential, the seat is created on it: no account, no deferral.
  local shared_login=0
  lazy_need auth_creds_present
  if [[ -z "$profile" && -z "$p_provider" && -z "$p_api_key" ]] \
     && auth_creds_present "$type" >/dev/null 2>&1; then
    shared_login=1
    step "No --auth-profile: using this box's shared AI login (the one 5dive init saved)"
  fi
  # DIVE-7848: no AI of this type anywhere on the box (a fresh self-hosted
  # server). At a terminal, run init's AI step here, so the agent answers when
  # this command ends. Off a terminal (the lead asked in chat), or when the
  # owner says later, the agent is marked as waiting, and the first AI added to
  # the box afterwards (`5dive init`, `account login`, `account set`, `agent auth
  # login|set`) moves it onto that login and starts it (adopt_ai_waiting_agents).
  local awaits_ai=0
  if (( ! shared_login )) && [[ -z "$profile" && -z "$p_provider" && -z "$p_api_key" ]] \
     && ! _import_box_has_ai "$type"; then
    if _import_can_ask_ai; then
      _import_connect_ai "$type" "$as" || true
      if [[ -z "$p_provider" ]] && auth_creds_present "$type" >/dev/null 2>&1; then
        shared_login=1
        step "Using the AI you just connected"
      fi
    fi
    (( shared_login )) || [[ -n "$p_provider" ]] || awaits_ai=1
  fi
  (( shared_login )) || [[ -n "$profile" ]] || profile="$as"

  # Build the create argv. Skills are re-added afterwards (best-effort) so one
  # unresolvable ref can't abort the import. Channels default to none unless the
  # importer supplies a token (a pack never carries secrets).
  # `--with-skills=` (empty), not --no-skills: that opts out of the default
  # skills too since DIVE-6751, and an imported agent keeps those.
  local -a cargs=("$as" "--type=$type" "--with-skills=")
  [[ -n "$isolation" ]] && cargs+=("--isolation=$isolation")
  [[ -n "$workdir" ]]   && cargs+=("--workdir=$workdir")
  # DIVE-620: bind the profile AND defer auth. These are NOT mutually exclusive —
  # cmd_create pre-creates the empty profile dir + symlink under --defer-auth
  # (cmd_agent.sh ensure_profile_dir + link_agent_profile), so the imported agent
  # gets authProfile=<profile> in the registry and the agents.d/<name>-auth.env
  # symlink from creation, while first-run UI still does the actual sign-in. With
  # FIX A above $profile is always set (defaults to $as), so the prior bare
  # --defer-auth (no profile, no symlink) branch is gone.
  #
  # DIVE-2676: ...unless the importer brought credentials. --defer-auth and
  # --provider/--api-key are mutually exclusive in cmd_create (BYO is the
  # ALTERNATIVE to signing in later), so the BYO branch must not add it. Going
  # through cmd_create rather than re-implementing here is the whole point: that
  # path already writes the connector key AND calls {pi,opencode}_apply_model_default,
  # which is the opencode.json model pin an import has never written.
  local byo=0
  if [[ -n "$p_provider" || -n "$p_api_key" ]]; then
    [[ -n "$p_provider" && -n "$p_api_key" ]] \
      || { rm -rf "$stage"; fail "$E_USAGE" "--provider and --api-key must be passed together"; }
    byo=1
  fi
  # DIVE-5163: a family alias on an alias-mapping account (the seeded OpenRouter
  # one on a partner box) lands as the ACCOUNT's id for that family, not
  # claude-sonnet-5 — Claude Code sends a full id past the account's map, and
  # OpenRouter bills it as real Claude. Anthropic accounts resolve exactly as the
  # line above did. BYO is left on that line: its profile is written by
  # cmd_create below, so there is no map to read yet, and the id is forwarded
  # to create as --model, which overrides the provider's tier map.
  # DIVE-7786: a custom pack carries the id its source account resolved (the
  # seeded OpenRouter slug), not a family. When the bound account maps a family
  # to exactly that id, the pack asked for that family, and it is recorded below
  # so `agent set-account` can move the seat later. A slug a Claude login cannot
  # run lands as Sonnet instead of a seat that refuses every message.
  if (( ! byo )) && [[ "$type" == claude && -n "$model_req" ]] && ! model_latest "$model_req" >/dev/null; then
    local _mr_fam
    _mr_fam=$(model_family_by_map "$model_req" "$profile")
    if [[ -n "$_mr_fam" ]]; then
      model_req="$_mr_fam"
    elif ! claude_model_ok_on_anthropic "$model_req" && profile_is_anthropic_login "$profile"; then
      step "The pack's model '$model_req' is not a Claude model, and account '$profile' is a Claude login: using Sonnet"
      model_req=sonnet
    fi
  fi
  if (( ! byo )) && [[ -n "$model_req" ]]; then
    model=$(resolve_model_for_profile "$model_req" "$profile")
  fi
  [[ -n "$profile" ]] && cargs+=("--auth-profile=$profile")
  if (( byo )); then
    cargs+=("--provider=$p_provider" "--api-key=$p_api_key")
    # Forward the model only when it can be MEANT for this seat: an explicit
    # --model=, or a claude seat where the pack's baked id is already native.
    # A pack's "claude-opus-5" is not a slug an openrouter-backed opencode seat
    # can resolve, and DIVE-1395 catalog validation hard-fails an unresolvable
    # one at create — so forwarding it blindly would turn a working import into
    # a failed one.
    if [[ -n "$model" ]] && { [[ -n "$p_model" ]] || [[ "$type" == "claude" ]]; }; then
      cargs+=("--model=$model")
    fi
  elif (( ! shared_login )); then
    cargs+=("--defer-auth")
  fi
  # DIVE-9623: on a codex seat the pack's effort and a non-Claude model pin land
  # through create's codex seed (config.toml on first start), not settings.json.
  local _cx_model="" _cx_effort=""
  if [[ "$type" == codex ]]; then
    _cx_effort=$(_pack_codex_effort "$effort")
    [[ -z "$_cx_effort" ]] || cargs+=("--effort=$_cx_effort")
    if (( byo )); then
      [[ -n "$model" && -n "$p_model" ]] && _cx_model="$model"   # forwarded just above
    else
      _cx_model=$(_pack_codex_model "$model")
      [[ -z "$_cx_model" ]] || cargs+=("--model=$_cx_model")
    fi
  fi
  # DIVE-8181: an import is a hire, so its seat starts with the app's chat on
  # (hire_app_chat, validation.sh) and the owner's first "Chat here" opens at
  # once. FIVEDIVE_HIRE_CHAT, set by `team import` per seat: 0 for a member (as
  # before), lead for its lead (added to the template's own channels too).
  # Unset is a single hire: an explicit --channels is kept as given.
  local hire_ch="$channels" hire_mode="${FIVEDIVE_HIRE_CHAT:-1}"
  if [[ -z "$hire_ch" ]]; then
    if [[ -n "$tg_token" ]]; then hire_ch=telegram
    elif [[ -n "$dc_token" ]]; then hire_ch=discord
    fi
    [[ "$hire_mode" == 0 ]] || hire_ch=$(hire_app_chat "$type" "$hire_ch")
  elif [[ "$hire_mode" == lead ]]; then
    hire_ch=$(hire_app_chat "$type" "$hire_ch")
  fi
  [[ -n "$hire_ch" ]] && cargs+=("--channels=$hire_ch")
  # DIVE-7028: no channel named -> none, chosen by cmd_create (which gives a seat
  # on a box linked to 5dive.app chat that chat).
  [[ -n "$tg_token" ]] && cargs+=("--telegram-token=$tg_token")
  [[ -n "$dc_token" ]] && cargs+=("--discord-token=$dc_token")
  # DIVE-4416: create-only flags the caller forwarded (--heartbeat-every,
  # --inherit-memory, --can-push, …). Appended last so they cannot be silently
  # overwritten by something import computed above.
  (( ${#create_passthru[@]} )) && cargs+=("${create_passthru[@]}")

  # DIVE-995: MANDATORY install-time disclosure — surface the pack's executable
  # surface (hooks/skills/plugins/prompt/signing-key) BEFORE we recreate anything,
  # so an import is never a silent grant of arbitrary capability.
  local disclosure; disclosure=$(_pack_disclosure_json "$stage" 2>/dev/null || echo '{}')
  local disc_hooks; disc_hooks=$(jq -r '.hooks.count // 0' <<<"$disclosure" 2>/dev/null || echo 0)
  # DIVE-1009: strip on a NON-EMPTY .hooks (not just command count) and cover
  # plugin-carried hooks — the top-level count alone under-reports the surface.
  local disc_hooks_nonempty; disc_hooks_nonempty=$(jq -r '.hooks.nonEmpty // false' <<<"$disclosure" 2>/dev/null || echo false)
  local disc_plugin_hooks;   disc_plugin_hooks=$(jq -r '.pluginHooks.present // false' <<<"$disclosure" 2>/dev/null || echo false)
  if ! (( JSON_MODE )); then
    _pack_disclosure_print "$disclosure"
  fi

  # Recreate via the canonical create path (its ok-envelope suppressed so import
  # emits a single envelope). The registry lock is reentrant, so this is safe.
  step "Recreating agent '$as' from pack (type=$type)"
  ( FIVEDIVE_CREATE_AWAITS_AI="$awaits_ai" cmd_create "${cargs[@]}" ) >/dev/null \
    || { rm -rf "$stage"; fail "$E_GENERIC" "create step failed while importing '$as'"; }
  # DIVE-7848: the seat waits for the box's first AI (see awaits_ai above).
  if (( awaits_ai )); then
    local _aw_reg; _aw_reg=$(registry_read)
    jq --arg n "$as" '.agents[$n].awaitsAi = true' <<<"$_aw_reg" | registry_write
    step "No AI on this server yet: '$as' starts by itself when you add one (sudo 5dive init, or the AI tab in the app)"
  fi
  # DIVE-5163: remember the family the pack asked for, so `agent set-account`
  # can re-derive the model for another account (see src/lib/models.sh).
  if [[ "$type" == "claude" ]] && model_latest "$model_req" >/dev/null; then
    local _mf_reg; _mf_reg=$(registry_read)
    jq --arg n "$as" --arg f "$model_req" '.agents[$n].modelFamily = $f' <<<"$_mf_reg" | registry_write
  fi

  # DIVE-5514: an opencode seat on an OpenRouter alias-mapping account (the seeded
  # one, on a partner box in a region Anthropic blocks) is pinned to the account's
  # model. Without a pin OpenCode picks its own default for the provider, which is
  # not the model the account — and the box's spend cap — is set up for.
  if [[ "$type" == "opencode" ]] && (( ! byo )); then
    local _oc_model; _oc_model=$(opencode_profile_model "$profile" "$model_req")
    if [[ -n "$_oc_model" ]]; then
      opencode_apply_model_default "$as" openrouter "$_oc_model" \
        || warn "could not pin '$as' to ${_oc_model} — it runs on OpenCode's default model"
    fi
  fi

  local cdir="${AGENT_HOME_ROOT:-/home}/agent-${as}/.claude"
  # DIVE-7724: a non-Claude seat has no ~/.claude yet. Make it the seat's now,
  # before the persona, avatar and memory below write under it as root.
  ! declare -F seat_claude_dir_ensure >/dev/null || seat_claude_dir_ensure "agent-${as}" || true

  # DIVE-2568: put distilled memory IN EFFECT for a harness that does not
  # auto-load 5dive's store. Must run BEFORE the install below, which routes this
  # same doc to the harness's own instruction path. See _pack_inline_memory_into_doc.
  local mem_effect="none"
  if _pack_inline_memory_into_doc "$stage" "$type" "$mem_inc"; then
    if [[ "$_PACK_INLINE_MODE" == "pointer" ]]; then
      mem_effect="pointer and bounded index in the persona doc (too large to inline)"
    else
      mem_effect="inlined into the persona doc"
    fi
  fi
  # DIVE-5900: a pack's own CLAUDE.md names the card too. Last, after the memory
  # inline, so the appended section is always the doc's final block.
  _persona_card_ensure "$stage"

  # Layer the identity doc into the file THIS harness actually reads (DIVE-2223).
  # persona.yaml / avatar.png / settings.json below stay under ~/.claude because
  # 5dive itself reads those; the persona DOC is the one that has to follow the
  # type, and on a codex seat it prepends above the DIVE-1410 return-channel doc.
  # DIVE-5211: remember exactly which section went in at the head of the file, so
  # `agent pack-sync` can swap in a later version and leave the tail alone.
  local pk_members='{}'
  if [[ -f "$stage/CLAUDE.md" ]]; then
    persona_install_doc "$as" "$type" "$stage/CLAUDE.md" \
      && pk_members=$(jq -nc --arg s "$(_pack_file_sha "$stage/CLAUDE.md")" --argjson b "$(wc -c <"$stage/CLAUDE.md" | tr -d ' ')" \
           '{claudeMd:{sha:$s, bytes:$b}}')
  fi

  # Preserve the OpenAgent persona.yaml (DIVE-656) so the imported agent owns its
  # canonical identity file — it can re-export, re-sign, or feed the gallery. The
  # rename above already swapped the pack's name/id to the --as name. (The signing
  # key, if any, was already stripped from this file above — it never persists here.)
  if [[ -f "$stage/persona.yaml" ]]; then
    # DIVE-840 fail-closed guard: no matter how the strip above went, a persona.yaml
    # that still mentions a signing_key must NEVER be installed. Abort if it does.
    if grep -qF "signing_key" "$stage/persona.yaml"; then
      rm -rf "$stage"; fail "$E_GENERIC" "refusing to install a persona.yaml that still contains a signing_key (fail-closed)"
    fi
    install -o "agent-${as}" -g "agent-${as}" -m 644 "$stage/persona.yaml" "$cdir/persona.yaml" 2>/dev/null || true
  fi
  # DIVE-5162: a registry pack's persona, for the agent's own voice. Never fatal:
  # the agent then speaks in the box's default voice, as before.
  local _rp=0; _pack_install_registry_persona "$stage" "$cdir" "agent-${as}" || _rp=$?
  (( _rp == 2 )) && warn "the pack's persona was not installed — '$as' speaks in the box's default voice"

  # DIVE-840: install the adopted signing key into the imported agent's keystore so
  # it OWNS its identity and signs as itself (no re-mint — rarity already rides in
  # provenance). Perms match the openagent lib/keystore contract: dir 0700, key
  # 0600, both owned by the agent user. Then securely scrub the transient key file.
  # If there was no bundled key the agent simply runs sign-less, rarity preserved.
  if (( has_signing_key )) && [[ -s "$signing_keyfile" ]]; then
    local kdir="${AGENT_HOME_ROOT:-/home}/agent-${as}/.openagent"
    install -d -o "agent-${as}" -g "agent-${as}" -m 700 "$kdir" 2>/dev/null || true
    if install -o "agent-${as}" -g "agent-${as}" -m 600 "$signing_keyfile" "$kdir/agent.key" 2>/dev/null; then
      step "Adopted the persona's signing key into the keystore (~/.openagent/agent.key) — agent owns its identity"
    else
      warn "could not install the adopted signing key; agent runs sign-less (rarity still preserved)"
    fi
  fi
  if [[ -n "$signing_keyfile" && -e "$signing_keyfile" ]]; then
    shred -u "$signing_keyfile" 2>/dev/null || rm -f "$signing_keyfile"
  fi

  # Stash the character avatar so the onboarding/Telegram flow (DIVE-494) can set
  # it as the agent's profile photo. We only preserve it here; we never set it.
  local avatar_note="none"
  if [[ -f "$stage/avatar.png" ]]; then
    install -o "agent-${as}" -g "agent-${as}" -m 644 "$stage/avatar.png" "$cdir/avatar.png" 2>/dev/null \
      && avatar_note="$cdir/avatar.png"
  fi
  # DIVE-9724: keep the pack's demo page with the agent, so its next export carries it.
  _pack_demo_import "$stage" "$cdir" "agent-${as}"

  # Layer model/effort/hooks/plugins into settings.json (claude-only keys; others
  # ignore them). settings.json may not exist until first boot.
  # DIVE-2568 — THE SILENT DROP THIS ROW EXISTS TO REMOVE. See _pack_unapplied_on
  # for the reasoning; the predicate lives there so it can be graded offline.
  local cross_dropped='[]'
  local _hp=0
  if (( disc_hooks > 0 )) || [[ "$disc_hooks_nonempty" == "true" || "$disc_plugin_hooks" == "true" ]]; then _hp=1; fi
  local -a _nc=()
  # DIVE-9623: what a codex seat already took (above) is not reported as dropped.
  local _um="$model" _ue="$effort"
  [[ -z "$_cx_model" ]]  || _um=""
  [[ -z "$_cx_effort" ]] || _ue=""
  mapfile -t _nc < <(_pack_unapplied_on "$type" "$_um" "$_ue" "$_hp" "$stage/manifest.json")
  if (( ${#_nc[@]} > 0 )); then
    warn "NOT applied on this '$type' seat (settings.json is Claude Code's file): ${_nc[*]} — set these in the harness's own config; the persona, memory and skills DID land"
    cross_dropped=$(printf '%s\n' "${_nc[@]}" | jq -R . | jq -cs .)
  fi

  # DIVE-2676: the warn above is about KEYS. This one is about whether the agent
  # we just built can think at all, which is a different — and strictly worse —
  # outcome, and the one an import has been reporting as success. Measured
  # 2026-08-04: import OK, persona byte-identical at the seat's own AGENTS.md,
  # 'agent info' model: — (empty), every ask "no idle reply within 120s". Every
  # step passed and the end-to-end result still failed, so the summary has to
  # carry the end-to-end verdict, not the per-step one. --provider/--api-key
  # above is the fix; this is what the operator sees when they skipped it.
  #
  # The fix names a RE-IMPORT rather than a repair, because there is no repair.
  # `agent auth set $type --api-key=` can still deliver the credential, but the
  # model pin has no post-hoc verb at all: `agent config <name> set model=`
  # accepts claude/codex/grok/antigravity ONLY and hard-fails "type '$type' does
  # not support 'model' config" for exactly the seats this branch fires on
  # (write_runtime_model has no opencode row). So the one command that produces a
  # thinking agent is the create path — which is why the flags were added above,
  # and why pointing at a nonexistent repair verb would just move the dead end.
  local can_think="yes" think_fix=""
  if (( ! byo )) && _pack_seat_needs_key "$type"; then
    can_think="no"
    think_fix="sudo 5dive agent rm $as && sudo 5dive agent import <pack> --as=$as --type=$type --provider=<id> --api-key=<key|-> --model=<slug>"
    warn "agent '$as' CANNOT ANSWER YET: a '$type' seat authenticates by API key only (no interactive sign-in), and this import deferred auth — so it has no credential AND no model pin, and this CLI has no verb that adds a model to a live '$type' seat. The persona landed; the agent behind it is inert. Re-run the import with credentials: $think_fix"
  fi
  if [[ "$type" == "claude" ]]; then
    local sfile="$cdir/settings.json" hooks plugins cur
    hooks=$(jq -c '.hooks // {}'     "$stage/manifest.json")
    plugins=$(jq -c '.plugins // []' "$stage/manifest.json")
    # DIVE-995: deny-by-default on the arbitrary-shell hooks surface. Unless the
    # importer explicitly passed --allow-hooks, drop the pack's hooks so a
    # third-party pack can't silently auto-run shell on the new agent's tool
    # events. Disclosed above; stripping is the enforced safety default.
    if (( ! allow_hooks )) && { (( disc_hooks > 0 )) || [[ "$disc_hooks_nonempty" == "true" ]]; }; then
      warn "stripped the pack's hooks (arbitrary shell auto-run on tool events) — re-import with --allow-hooks to keep them"
      hooks='{}'
    fi
    # DIVE-1009: deny-by-default also covers plugin-carried hooks. A bundled plugin
    # that ships its own shell-on-tool-event never reaches the $hooks strip above,
    # so scrub any .hooks block nested in the plugins structure too (no-op for the
    # common name-ref case; drops the surface for a hostile, hook-bearing plugin).
    if (( ! allow_hooks )) && [[ "$disc_plugin_hooks" == "true" ]]; then
      warn "stripped plugin-carried hook(s) from the pack — re-import with --allow-hooks to keep them"
      plugins=$(jq -c 'walk(if type == "object" then del(.hooks) else . end)' <<<"$plugins" 2>/dev/null || echo "$plugins")
    fi
    cur=$( [[ -f "$sfile" ]] && cat "$sfile" || echo '{}' )
    # DIVE-4863: effort lands in the top-level key AND modelSettings.<model>
    # (apply_effort) — Claude Code >= 2.1.280 ignores the top-level one alone.
    local effort_ids
    effort_ids=$(model_effort_ids_json "${model:-$(jq -r 'if (.model | type) == "string" then .model else "" end' <<<"$cur" 2>/dev/null)}")
    if jq -n --argjson cur "$cur" \
          --arg model "$model" --arg effort "$effort" --argjson effort_ids "$effort_ids" \
          --argjson hooks "$hooks" --argjson plugins "$plugins" \
      "$(_pack_claude_settings_jq)" \
      > "$sfile.imp.$$" 2>/dev/null; then
      # DIVE-10026: the pack's 5dive switches (config.env, filtered) join .env.
      local penv; penv=$(jq -c '.config.env // {}' "$stage/manifest.json" 2>/dev/null || echo '{}')
      if [[ "$penv" != "{}" ]] && jq --argjson penv "$penv" "$(_pack_env_merge_jq)" "$sfile.imp.$$" > "$sfile.env.$$" 2>/dev/null; then
        mv -f "$sfile.env.$$" "$sfile.imp.$$"
        local dropped; dropped=$(jq -r --argjson penv "$penv" "$(_pack_env_jq) (\$penv | keys) - (\$penv | pack_env_allowed | keys) | join(\", \")" -n 2>/dev/null || true)
        [[ -n "$dropped" ]] && warn "left out the pack's env key(s) $dropped — a pack may set only FIVEDIVE_* switches, never a credential"
      fi
      rm -f "$sfile.env.$$"
      install -o "agent-${as}" -g "agent-${as}" -m 600 "$sfile.imp.$$" "$sfile" 2>/dev/null || true
    fi
    rm -f "$sfile.imp.$$"
  fi

  # Optional template/ bootstrap → a FRESH project dir only (never overlay).
  # DIVE-3881: resolve the workdir the agent ACTUALLY has, not the one the pack
  # remembered. A manifest's `config.workdir` is null for every agent that was
  # never given an explicit --workdir — i.e. every agent on DEFAULT_WORKDIR,
  # which is the normal way agents are created. So `$workdir` is empty on the
  # COMMON path, and the memory seeding below is guarded on it: a pack carrying
  # 50 distilled facts seeded none and the import still returned success (lodar,
  # dashboard export->import, 2026-09-01).
  #
  # The registry is the right source and this is the right MOMENT to read it:
  # cmd_create has already run, so the agent's workdir is a fact rather than a
  # guess, and it stays correct even if DEFAULT_WORKDIR later moves. Same read as
  # the clone path in cmd_agent_runtime.sh. The `// $d` fallback covers the
  # ordinary case where create recorded no explicit workdir at all.
  local eff_workdir="$workdir"
  if [[ -z "$eff_workdir" ]]; then
    eff_workdir=$(jq -r --arg n "$as" --arg d "$DEFAULT_WORKDIR" \
      '.agents[$n].workdir // $d' <<<"$(registry_read)" 2>/dev/null) || eff_workdir=""
    [[ -n "$eff_workdir" && "$eff_workdir" != "null" ]] || eff_workdir="$DEFAULT_WORKDIR"
  fi

  # Deliberately still on $workdir, not $eff_workdir: an overlay WRITES files, and
  # pointing it at a resolved default would let a pack lay a template into a shared
  # projects dir nobody asked it to touch. Seeding memory into the new agent's own
  # config dir has no such reach. Widening this is its own decision, not this fix.
  local templated="none"
  if [[ -d "$stage/template" && -n "$workdir" ]]; then
    if [[ ! -e "$workdir" ]]; then
      install -d -o "agent-${as}" -g "agent-${as}" "$workdir"
      cp -a "$stage/template/." "$workdir/" 2>/dev/null && chown -R "agent-${as}:agent-${as}" "$workdir"
      templated="$workdir"
    else
      templated="skipped (workdir exists — never overlay)"
    fi
  fi

  # Seed distilled persona memory into the new agent's project memory dir. Memory
  # is keyed by project slug (the encoded workdir), which is why this needs a
  # workdir at all — see the DIVE-3881 resolution above for why the manifest's own
  # value is not one on the common path.
  local mem_seeded="none"
  # DIVE-4541: what shape are the staged bytes, and what shape does this seat
  # want? A pack written before this field exists carries atoms — that is what
  # every writer before now produced.
  local mem_shape_in; mem_shape_in=$(_pack_manifest_memory_shape "$stage")
  # DIVE-4923: WHERE the staged bytes land is routed on shape AND type — see
  # _pack_import_memory_target. Only a codex-shaped store onto a codex seat goes
  # into codex's native dir; claude-shaped atoms go to 5dive's own store on EVERY
  # type, because that is what `5dive memory search` reads, and because
  # ~/.codex/memories is owned by codex's native memory pipeline (it writes its
  # own MEMORY.md there — the name a claude router would land on).
  local mem_target; mem_target=$(_pack_import_memory_target "$type" "$mem_shape_in")
  if [[ "$mem_inc" != "false" && -d "$stage/memory" && "$mem_target" == "native-codex" ]]; then
    local codexdir="${AGENT_HOME_ROOT:-/home}/agent-${as}/.codex/memories" cpacked clanded
    cpacked=$(find "$stage/memory" -maxdepth 1 -type f -name '*.md' 2>/dev/null | wc -l)
    install -d -o "agent-${as}" -g "agent-${as}" "$codexdir" 2>/dev/null || true
    cp "$stage"/memory/*.md "$codexdir/" 2>/dev/null || true
    chown -R "agent-${as}:agent-${as}" "${AGENT_HOME_ROOT:-/home}/agent-${as}/.codex" 2>/dev/null || true
    clanded=$(find "$codexdir" -maxdepth 1 -type f -name '*.md' 2>/dev/null | wc -l)
    if (( clanded > 0 )); then
      mem_seeded="$codexdir ($cpacked file(s) copied, $clanded present)"
      [[ "$mem_effect" == "none" ]] && mem_effect="codex reads $codexdir"
    else
      mem_seeded="FAILED (0 of $cpacked files reached $codexdir)"
    fi
  elif [[ "$mem_inc" != "false" && -d "$stage/memory" ]]; then
    if [[ -n "$eff_workdir" ]]; then
      local slug mdir packed landed
      slug=$(printf '%s' "$eff_workdir" | sed 's#/#-#g')
      mdir="$cdir/projects/${slug}/memory"
      _pack_seat_memdir_make "agent-${as}" "$cdir" "$mdir" || true
      # DIVE-4541: the shape of the staged bytes decides convert-vs-copy, and
      # that routing lives in _pack_seed_claude_memory so it is gradeable
      # without a seat.
      packed=$(_pack_seed_claude_memory "$stage/memory" "$mdir" "$mem_shape_in")
      chown -R "agent-${as}:agent-${as}" "$cdir/projects" 2>/dev/null || true
      landed=$(find "$mdir" -maxdepth 1 -type f -name '*.md' 2>/dev/null | wc -l)
      # DIVE-3881 (fix B): COUNT what landed instead of assuming the cp worked.
      # Every write above is `|| true`, so before this the reported path was an
      # intention, not an outcome — the one string a reader would use to decide
      # the memory arrived was true even when nothing was written.
      if (( landed > 0 )); then
        mem_seeded="$mdir ($landed of $packed facts)"
      else
        mem_seeded="FAILED (0 of $packed facts reached $mdir)"
      fi
      # DIVE-2568: on a claude seat the store IS the loading mechanism; elsewhere
      # it is only the searchable one, and the inline above is what puts the facts
      # in front of the model. Say which happened rather than leaving the reader
      # to infer it from the type.
      [[ "$mem_effect" == "none" && "$type" == "claude" && $landed -gt 0 ]] && mem_effect="auto-loaded from $mdir"
    else
      mem_seeded="skipped (no workdir to resolve the memory slug)"
    fi
  fi

  # DIVE-3881 (fix B): a pack that CARRIES memory and seeds none must not read as
  # a plain success. The workdir-null bug survived to a customer because the skip
  # had no voice: it appeared only inside the ok line's parenthetical and in the
  # --json `memorySeeded` field, and the API lifts neither. A warn is on stderr,
  # is not the success sentence, and is what a caller relaying output will show.
  if [[ "$mem_inc" != "false" && -d "$stage/memory" ]] \
     && [[ "$mem_seeded" == skipped* || "$mem_seeded" == FAILED* ]]; then
    warn "this pack carries memory and NONE of it was seeded — $mem_seeded. The agent imported, but the facts you exported are not on it; re-run the import with an explicit --workdir=<path>, or copy the pack's memory/*.md into that agent's project memory dir by hand."
  fi

  # Re-add skills best-effort. Config packs record refs, not bodies, so skills not
  # in a published repo can't be reinstalled cross-user — report what we skipped.
  local -a added=() skipped=()
  local sk pair src id
  while IFS= read -r sk; do
    [[ -z "$sk" ]] && continue
    pair=$(parse_skill_spec "$sk" 2>/dev/null) || { skipped+=("$sk"); continue; }
    src="${pair% *}"; id="${pair#* }"
    # DIVE-2370: parse_skill_spec is a splitter, not a validator. Guard before the -f probe
    # so a traversal id is skipped-and-reported rather than reaching either install path.
    if ! valid_skill_id "$id"; then skipped+=("$sk"); continue; fi
    # Prefer a skill body bundled in the pack (self-contained); fall back to the
    # recorded source ref (resolved from a published repo).
    if [[ -f "$stage/skills/$id/SKILL.md" ]] && _install_bundled_skill "$as" "$id" "$stage/skills/$id"; then
      added+=("$id")
    elif ( cmd_skill_add "$as" --source="$src" --skill="$id" ) >/dev/null 2>&1; then
      added+=("$id")
    else
      skipped+=("$sk")
    fi
  done < <(jq -r '.skills[]? // empty' "$stage/manifest.json")

  # DIVE-2565: a silent skill drop is the bad outcome the single-file format was
  # explicitly not allowed to have. Name them, on every harness.
  #
  # DIVE-2678: naming them was not enough. "Skills added: 4, skipped: 18" reads as a
  # broken importer, and the reader's next move (re-run it, file a bug) is the wrong
  # one in both cases — the skip is CORRECT, the skill genuinely is not fetchable from
  # the repo that was tried. So say which repo was tried, why that one, and the exact
  # command that fixes it. A bare ref and a qualified ref fail for different reasons
  # and get different sentences.
  #
  # DIVE-2677: "the agent's instructions still assume them" used to close this line,
  # and it is false on EVERY type, not just opencode — _agents_md_explode truncates
  # stage/CLAUDE.md at the `<!-- 5dive:skills -->` sentinel before persona_install_doc
  # ever runs (this file, above), so the installed doc never carries that paragraph
  # for any seat. A claude seat only LOOKS unaffected because cmd_create seeds a
  # default CLAUDE.md whose own boilerplate happens to occupy the same line range
  # afterward — an artifact of persona_install_doc's prepend, not a surviving
  # reference to the skipped skill. Say what's actually true instead: the pack
  # recorded these as expected, and nothing installed now provides or mentions them.
  if (( ${#skipped[@]} > 0 )); then
    warn "skills NOT installed on this '$type' agent: ${skipped[*]} — the pack recorded these as expected skills, but nothing installed on this agent provides or references them now"
    local sk_
    for sk_ in "${skipped[@]}"; do
      if [[ "$sk_" == *:* ]]; then
        warn "  '${sk_#*:}' — '${sk_%%:*}' did not serve it (missing, private, or unreachable from this host)"
      else
        warn "  '$sk_' — no source recorded in the pack, so only '$(gh_org)/skills' was tried and it is not published there; re-add it by hand: 5dive agent skill $as add --source=<owner/repo> --skill=$sk_"
      fi
    done
  fi

  local gaps_note=""
  if [[ "$gaps_j" != '[]' ]]; then
    gaps_note=" Came without some of their files: $(jq -r 'join(", ")' <<<"$gaps_j")."
    warn "$gaps_why, so these came without some of their files: $(jq -r 'join(", ")' <<<"$gaps_j"). The nightly update adds them; to do it now: sudo 5dive agent update $as --from-pack"
  fi

  # DIVE-11019: the pack's standing loops (manifest .loops[]), after its skills,
  # so a hired agent starts its own recurring work with no owner step.
  _pack_apply_loops "$stage/manifest.json" "$as" || true

  # DIVE-5205: remember WHICH pack this agent came from and the exact skill
  # bodies it installed, so `agent pack-sync` can bring it up to the pack's later
  # versions and tell a pack update apart from an owner's edit. The signed
  # --from-url link is a live capability and is never stored — only its slug.
  local pk_src="file" pk_slug=""
  if [[ -n "$import_slug" ]]; then pk_src="marketplace"; pk_slug="$import_slug"
  elif [[ -n "$from_url" ]]; then pk_src="url"; pk_slug=$(_pack_url_slug "$from_url")
  else
    # DIVE-5559: a file pack keeps the persona its export recorded. The source
    # stays "file", so pack-sync still never re-fetches it (it cannot know where
    # these bytes came from); only WHO the agent is carries over.
    pk_slug=$(_pack_manifest_persona_slug "$stage/manifest.json")
  fi
  [[ -f "$cdir/persona.yaml" ]] \
    && pk_members=$(jq -c --arg s "$(_pack_file_sha "$cdir/persona.yaml")" '.persona = $s' <<<"$pk_members")
  # DIVE-9897: the helpers this pack may hire itself (helper hire), as the pack
  # named them at import. Root writes the registry; the seat cannot widen it.
  lazy_need _helper_manifest_helpers
  local pk_with_h
  pk_with_h=$(jq -c --argjson h "$(_helper_manifest_helpers "$stage/manifest.json")" '.helpers = $h' <<<"$pk_members" 2>/dev/null) \
    && pk_members="$pk_with_h"
  # DIVE-9962: what the pack installed for each app, so a later sync can tell
  # the pack's own file or title from one the agent changed.
  if jq -e '(.apps // []) | type == "array" and length > 0' "$stage/manifest.json" >/dev/null 2>&1; then
    local pk_apps='{}' pk_ae pk_an pk_with_a
    while IFS= read -r pk_ae; do
      [[ -n "$pk_ae" ]] || continue
      pk_an=$(jq -r '.name // "" | tostring' <<<"$pk_ae" 2>/dev/null)
      _route_name_ok "$pk_an" 2>/dev/null || continue
      pk_apps=$(jq -c --arg a "$pk_an" --argjson r "$(_pack_app_stage_record "$stage" "$pk_ae")" '.[$a] = $r' <<<"$pk_apps") || pk_apps='{}'
    done <<<"$(_pack_app_entries "$stage/manifest.json" 2>/dev/null)"
    pk_with_a=$(jq -c --argjson a "$pk_apps" '.apps = $a' <<<"$pk_members" 2>/dev/null) && pk_members="$pk_with_a"
  fi
  _pack_record_write "$as" "$pk_src" "$pk_slug" "$(_pack_skill_shas "$as" "${added[@]+"${added[@]}"}")" "$pk_members" \
    || warn "could not record the pack source for '$as' — 'agent pack-sync' will need the pack named explicitly"

  # DIVE-6701: in its Telegram groups the agent also answers to its card name.
  # A marker left by an agent of the same name that was removed is not this one's.
  local call_seeded=""
  if channel_in_list telegram "$(jq -r --arg n "$as" '.agents[$n].channels // "none"' <<<"$(registry_read)")"; then
    rm -f "$(_tg_call_names_marker "$as")"
    call_seeded=$(_tg_call_names_seed "$as" "$type" 2>/dev/null) || call_seeded=""
  fi

  # DIVE-9644: the pack's own app(s): started as the seat and put in My apps, private.
  local apps_j='[]'
  if jq -e '(.apps // []) | length > 0' "$stage/manifest.json" >/dev/null 2>&1; then
    apps_j=$(_pack_install_apps "$as" "$stage") || apps_j='[]'
    jq -e 'type == "array"' <<<"$apps_j" >/dev/null 2>&1 || apps_j='[]'
  fi

  rm -rf "$stage"

  # DIVE-644: fire opt-in import telemetry AFTER a fully successful import. Only
  # when --report-import was passed AND we know the registry slug (file imports
  # carry none). Best-effort and non-fatal — never let a counter hiccup taint a
  # green import.
  local reported="off"
  if (( report_import )); then
    if [[ -n "$import_slug" ]]; then
      _report_import "$import_slug" && reported="$import_slug" || reported="failed"
    else
      reported="skipped (no registry slug — local pack)"
    fi
  fi

  local added_j skipped_j
  added_j=$(printf '%s\n'   "${added[@]+"${added[@]}"}"   | jq -R . | jq -cs 'map(select(. != ""))')
  skipped_j=$(printf '%s\n' "${skipped[@]+"${skipped[@]}"}" | jq -R . | jq -cs 'map(select(. != ""))')
  local mem_note="no memory"
  [[ "$mem_inc" != "false" ]] && mem_note="$mem_inc memory -> $mem_seeded ($mem_effect)"
  local hooks_note="none"
  if (( disc_hooks > 0 )) || [[ "$disc_hooks_nonempty" == "true" || "$disc_plugin_hooks" == "true" ]]; then
    local _pn=""; [[ "$disc_plugin_hooks" == "true" ]] && _pn="+plugin"
    hooks_note="stripped($disc_hooks$_pn)"; (( allow_hooks )) && hooks_note="allowed($disc_hooks$_pn)"
  fi
  # DIVE-2568: `persona` is where the identity doc actually landed for THIS
  # harness, and `notApplied` is the machine-readable half of the warn above —
  # the dashboard renders a cross-harness hire from these two, so neither the
  # human nor the UI has to infer "did the persona reach a codex seat" from the
  # absence of an error.
  local persona_at; persona_at=$(persona_target "$as" "$type" 2>/dev/null || echo "")
  local lands_j; lands_j=$(printf '%s\n' "${_lands[@]+"${_lands[@]}"}" | jq -R . | jq -cs 'map(select(. != ""))')
  # DIVE-2676: canThink/thinkFix ride in the SAME envelope as the success text so
  # neither a human skimming the last line nor the dashboard rendering the JSON
  # can read an inert seat as a healthy hire. An import that cannot produce an
  # agent that answers is not a green import, and the summary line says so.
  local think_note=""
  [[ "$can_think" == "no" ]] && think_note=" INERT: no credential and no model on this '$type' seat — see the warning above."
  ok "imported '$as' from pack onto a '$type' seat ($mem_note). Skills added: ${#added[@]}, skipped: ${#skipped[@]}; template: $templated; avatar: $avatar_note; hooks: $hooks_note.$gaps_note$(jq -r 'map(select(.routed)) | if length > 0 then " In My apps: " + (map(.name) | join(", ")) + "." else "" end' <<<"$apps_j")$(jq -r 'map(select(.routed | not)) | if length > 0 then " Not in My apps: " + (map(.name + " (" + (.why // "did not start") + ")") | join(", ")) + "." else "" end' <<<"$apps_j" 2>/dev/null)${call_seeded:+ In groups it also answers to $call_seeded.}${think_note}" \
     '{name:$n, type:$t, callNameSeeded:$cs, persona:$pa, landsOn:$lands, notApplied:$nap, canThink:$ct, thinkFix:$tf, memory:$mem, memorySeeded:$ms, memoryInEffect:$me, skillsAdded:$a, skillsSkipped:$s, filesMissing:$gaps, template:$tpl, avatar:$av, reported:$ri, hooks:$hk, apps:$apps, disclosure:$disc}' \
     --argjson gaps "$gaps_j" --arg ct "$can_think" --arg tf "$think_fix" --arg cs "$call_seeded" \
     --arg n "$as" --arg t "$type" --arg pa "$persona_at" --argjson lands "$lands_j" --argjson nap "$cross_dropped" \
     --arg mem "$mem_inc" --arg ms "$mem_seeded" --arg me "$mem_effect" --argjson a "$added_j" --argjson s "$skipped_j" --arg tpl "$templated" --arg av "$avatar_note" --arg ri "$reported" --arg hk "$hooks_note" --argjson apps "$apps_j" --argjson disc "$disclosure"
}


# -------- 5dive agent pack-sync (DIVE-5205) ---------------------------------
# A pack was applied ONCE, at import, and nothing ever re-applied it: a fix to a
# marketplace pack reached a hired agent only by a root push per agent per box.
# `agent pack-sync <name>` brings the agent's pack SKILLS up to the pack's current
# version:
#   - only ids the pack's manifest lists are touched — a skill the owner or the
#     agent added under another id is never read, replaced or removed;
#   - a pack skill whose live body still equals what the pack last installed (or
#     that has no record — agents imported before this) is replaced when the pack
#     changed it; one the owner EDITED since is left alone and reported as drift;
#   - a changed agent is not restarted here: a pending-restart marker is written
#     and the heartbeat sweep bounces it at its next quiet moment (board idle AND
#     pane idle), so a client mid-conversation is never cut off.
# Where the pack comes from: `--from-url=<link>` (a partner box — 5dive-api mints
# a fresh signed link, the box never holds the registry), else the marketplace
# slug recorded at import. `--all` walks every agent with a recorded marketplace
# pack; it is what the nightly skills refresh runs.
# DIVE-5211 (the second half): the same sync also brings the two identity members
# up to date — ~/.claude/persona.yaml, and the pack's SECTION of the agent's
# instructions file (see _pack_sync_claudemd for why only the section).

# Tree hash, the same recipe cmd_skill_add records as content_sha256.
_pack_tree_sha() {
  [[ -d "$1" ]] || return 1
  (cd "$1" && find . -type f -print0 | sort -z | xargs -0 -r sha256sum | sha256sum | cut -d' ' -f1)
}

# `.../<slug>.tar.gz?e=…&sig=…` -> <slug>; empty when the URL names no pack file.
_pack_url_slug() {
  local p="${1%%[?#]*}"; p="${p##*/}"
  [[ "$p" =~ ^([a-z0-9][a-z0-9_-]{0,63})\.tar\.gz$ ]] && printf '%s' "${BASH_REMATCH[1]}"
  return 0
}

# A pack skill another reconciler already owns, so a sync must not fight it:
#   - a DEFAULT skill (DEFAULT_AGENT_SKILLS) is force re-pulled from its own repo
#     by the same nightly, so replacing it here would flip it back and forth and
#     restart the agent every night;
#   - notify-user on a seat whose telegram plugin carries it: the nightly RETIRES
#     core's copy there (DIVE-4919), and re-adding it would be the same loop.
_pack_sync_managed_elsewhere() {  # <agent-home> <id>
  local home="$1" id="$2" spec specs
  # default_agent_skill_specs, not the bare array: a tool-driven default
  # (TOOL_AGENT_SKILLS, DIVE-9740) is re-pulled by the same nightly.
  # Captured first, not read through a process substitution (procsub census).
  specs=$(default_agent_skill_specs)
  while IFS= read -r spec; do
    [[ -n "$spec" && "${spec#*:}" == "$id" ]] && return 0
  done <<<"$specs"
  if [[ "$id" == notify-user ]] \
    && jq -e '.enabledPlugins["telegram@5dive-plugins"] == true' "$home/.claude/settings.json" >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

# _pack_skill_shas <agent> <id>... -> {"<id>":"<sha of the installed body>"}
_pack_skill_shas() {
  local name="$1"; shift
  local type dir id sha out='{}'
  type=$(agent_type "$name" 2>/dev/null) || type=""
  dir="${AGENT_HOME_ROOT:-/home}/agent-${name}/$(skills_install_dir "${type:-claude}")"
  for id in "$@"; do
    valid_skill_id "$id" || continue
    sha=$(_pack_tree_sha "$dir/$id" 2>/dev/null) || continue
    out=$(jq -c --arg k "$id" --arg v "$sha" '.[$k] = $v' <<<"$out")
  done
  printf '%s\n' "$out"
}

# DIVE-5559 — the marketplace persona a seat IS travels in its export.
# _pack_persona_slug_of <agent>: the slug its registry record names, or empty.
_pack_persona_slug_of() {
  local s
  s=$(registry_read 2>/dev/null | jq -r --arg n "$1" '.agents[$n].pack.slug // empty | strings' 2>/dev/null) || s=""
  [[ "$s" =~ ^[a-z0-9][a-z0-9_-]{0,63}$ ]] && printf '%s' "$s"
  return 0
}
# _pack_manifest_persona_slug <manifest.json>: the slug an export recorded, or
# empty. Pack bytes are third-party, so anything but a plain slug is dropped.
_pack_manifest_persona_slug() {
  local s
  s=$(jq -r '.pack.slug // empty | strings' "$1" 2>/dev/null) || s=""
  [[ "$s" =~ ^[a-z0-9][a-z0-9_-]{0,63}$ ]] && printf '%s' "$s"
  return 0
}

# _pack_record_write <agent> <source> <slug> <skills-json> [<members-json>] — merge
# into .agents[<agent>].pack; importedAt is kept from the first write. The members
# object (DIVE-5211: `persona` = the installed persona.yaml's sha, `claudeMd` =
# {sha, bytes} of the pack section installed at the head of the instructions file)
# replaces only the keys it names, so a member left alone keeps its old record.
_pack_record_write() {
  local name="$1" src="$2" slug="$3" skills="${4:-}" members="${5:-}" reg now
  [[ -n "$skills" ]] || skills='{}'
  [[ -n "$members" ]] || members='{}'
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  reg=$(registry_read)
  jq -e --arg n "$name" '.agents[$n]' <<<"$reg" >/dev/null 2>&1 || return 1
  jq --arg n "$name" --arg s "$src" --arg g "$slug" --arg t "$now" --argjson k "$skills" --argjson m "$members" '
    .agents[$n].pack = ((.agents[$n].pack // {}) as $o
      | $o + {source:$s, slug:$g, skills:(($o.skills // {}) + $k), syncedAt:$t} + $m
      | .importedAt = ($o.importedAt // $t))' <<<"$reg" | registry_write
}

_pack_file_sha() { [[ -f "$1" ]] && sha256sum <"$1" | cut -d' ' -f1; }

# The nightly runs this sync as ROOT (5dive-refresh-skills.sh -> pack-sync --all),
# inside homes the agent owns. The agent can swap any name there for a link at any
# moment, so a root check-then-act on a path is a race root loses (quinn, DIVE-5211
# iter 1: persona.yaml -> a dir made `mv` drop the temp INTO it, and a chown by name
# on the temp was a chown of whatever the agent linked there). The avatar writer
# settled the same class (DIVE-5104, _agent_avatar_as): every root access to the
# CONTENT of an agent-home path runs AS the agent, where a swapped link reaches
# only what the agent could already reach. Root opens only its own stage.
_pack_is_root() { (( EUID == 0 )); }
_pack_as() { # <agent> <cmd...>
  local agent="$1"; shift
  if _pack_is_root; then
    command -v runuser >/dev/null 2>&1 || { printf 'runuser not found; refusing to touch agent-%s as root\n' "$agent" >&2; return 1; }
    runuser -u "agent-${agent}" -- "$@"
  else
    "$@"
  fi
}

# A live member the sync may replace: a regular file (or nothing) at <file>, in a
# parent that is not a link. An lstat snapshot that gives a planted link a clear
# status; the guard itself is that the write runs as the agent.
_pack_live_ok() { # <file>
  [[ ! -L "$(dirname "$1")" && ! -L "$1" ]] && { [[ ! -e "$1" ]] || [[ -f "$1" ]]; }
}

# sha of a live agent-home file, read as the agent; empty when it is not a file.
_pack_live_sha() { # <agent> <file>
  _pack_as "$1" test -f "$2" 2>/dev/null || return 1
  _pack_as "$1" cat -- "$2" 2>/dev/null | sha256sum | cut -d' ' -f1
}

# _pack_head_is <agent> <file> <bytes> <sha> -> 0 when <file> STARTS with exactly
# the section that hashes to <sha>, and the section ends where persona_install_doc
# ended it: at end of file, or at the newline it put between section and tail.
# The file is read as the agent.
_pack_head_is() {
  local a="$1" f="$2" n="$3" sha="$4" nb
  [[ "$n" =~ ^[0-9]+$ && -n "$sha" ]] || return 1
  _pack_as "$a" test -f "$f" 2>/dev/null || return 1
  [[ "$(_pack_as "$a" head -c "$n" -- "$f" 2>/dev/null | sha256sum | cut -d' ' -f1)" == "$sha" ]] || return 1
  nb=$(_pack_as "$a" tail -c +"$((n + 1))" -- "$f" 2>/dev/null | head -c1 | od -An -tx1 | tr -d ' ')
  [[ -z "$nb" || "$nb" == 0a ]]
}

# _pack_write_as <agent> <src> <dst> [<mode>|--reference] — install root's staged
# <src> at <dst> AS the agent: the bytes go in on stdin (the agent cannot read
# root's stage), the temp is created O_EXCL at a fixed name after an agent-side rm
# (a link planted there is removed, never followed), and mv -T renames over <dst>
# itself, never INTO a dir it resolves to. Mode: 644, or copied from the old <dst>.
_pack_write_as() {
  local a="$1" src="$2" dst="$3" mode="${4:-644}" tmp
  tmp="$(dirname "$dst")/.$(basename "$dst").pack-sync.$$"
  if { _pack_as "$a" rm -f -- "$tmp" \
       && _pack_as "$a" dd of="$tmp" conv=excl status=none <"$src" \
       && if [[ "$mode" == --reference ]]; then _pack_as "$a" chmod --reference="$dst" -- "$tmp"
          else _pack_as "$a" chmod "$mode" -- "$tmp"; fi \
       && _pack_as "$a" mv -fT -- "$tmp" "$dst"; } 2>/dev/null; then
    return 0
  fi
  _pack_as "$a" rm -f -- "$tmp" 2>/dev/null
  return 1
}

# _pack_sync_render_identity <stage> <agent> <type> — put a FETCHED pack's
# identity members in the shape cmd_import installed them, so a sync compares
# like with like: the signing key stripped out of persona.yaml (never adopted
# here — import already did that once), CLAUDE.md re-rendered from a valid
# persona.yaml (DIVE-656), the pack's name swapped for the agent's, and memory
# inlined on a seat that does not auto-load the store (DIVE-2568). The same
# functions import calls, in the same order. A registry persona (DIVE-5162's
# registry-persona.yaml) is installed as-is, as import does, and one naming a
# signing key is dropped. rc 2 = the persona could not be processed safely, and
# neither member may be synced from this pack.
_pack_sync_render_identity() {
  local stage="$1" name="$2" type="$3" mem_inc orig rc=0
  local rp="$stage/${REGISTRY_PERSONA:-registry-persona.yaml}"
  if [[ -f "$stage/persona.yaml" ]]; then
    _persona_strip_signing_key "$stage/persona.yaml" "$stage/.signing_key" >/dev/null 2>&1 || rc=$?
    [[ -e "$stage/.signing_key" ]] && { shred -u "$stage/.signing_key" 2>/dev/null || rm -f "$stage/.signing_key"; }
    (( rc == 0 || rc == 9 )) || return 2
    grep -qF "signing_key" "$stage/persona.yaml" && return 2
    _pack_cut_seat_tail "$stage/CLAUDE.md" || true      # DIVE-8723, as cmd_import does
    if ! _pack_has_own_doc "$stage" \
       && _persona_render_claudemd "$stage/persona.yaml" "$stage/CLAUDE.md.oa" 2>/dev/null; then
      mv "$stage/CLAUDE.md.oa" "$stage/CLAUDE.md"
    else
      rm -f "$stage/CLAUDE.md.oa"
    fi
    rm -f "$rp"
  elif [[ -f "$rp" ]]; then
    grep -qF "signing_key" "$rp" && rm -f "$rp"
    [[ -f "$rp" ]] && mv "$rp" "$stage/persona.yaml.registry"
  fi
  orig=$(jq -r '.agentName // empty' "$stage/manifest.json" 2>/dev/null)
  [[ -n "$orig" ]] && _pack_rename_persona "$stage" "$orig" "$name"
  [[ -f "$stage/persona.yaml.registry" ]] && mv "$stage/persona.yaml.registry" "$stage/persona.yaml"
  mem_inc=$(jq -r '.includes.memory // false' "$stage/manifest.json" 2>/dev/null)
  _pack_inline_memory_into_doc "$stage" "$type" "$mem_inc" >/dev/null 2>&1 || true
  _persona_card_ensure "$stage"   # DIVE-5900, last, as cmd_import does
  return 0
}

# _pack_sync_persona <stage> <agent> <rec> <dry> -> "<status> <sha>" on stdout.
# ~/.claude/persona.yaml (the voice engine and the avatar read it there, for
# every type). Same rule as a skill: replace when the live file is still what
# the pack installed — or there is no record (every agent hired before this) —
# and leave an owner's edit alone as drift.
_pack_sync_persona() {
  local stage="$1" name="$2" rec="$3" dry="$4" home live new rsha
  [[ -f "$stage/persona.yaml" ]] || { echo "absent -"; return 0; }
  home="${AGENT_HOME_ROOT:-/home}/agent-${name}"; live="$home/.claude/persona.yaml"
  new=$(_pack_file_sha "$stage/persona.yaml")
  _pack_live_ok "$live" || { echo "drift -"; return 0; }   # a link or a non-file: never written through
  local lsha; lsha=$(_pack_live_sha "$name" "$live") || lsha=""
  rsha=$(jq -r '.persona // ""' <<<"$rec")
  if [[ "$lsha" == "$new" ]]; then echo "unchanged $new"
  elif [[ -n "$lsha" && -n "$rsha" && "$lsha" != "$rsha" ]]; then echo "drift -"
  elif (( dry )); then [[ -z "$lsha" ]] && echo "added -" || echo "updated -"
  elif _pack_as "$name" mkdir -p -- "$home/.claude" 2>/dev/null && _pack_live_ok "$live" \
       && _pack_write_as "$name" "$stage/persona.yaml" "$live" 644; then
    [[ -z "$lsha" ]] && echo "added $new" || echo "updated $new"
  else
    echo "failed -"; return 1
  fi
}

# _pack_sync_claudemd <stage> <agent> <type> <rec> <dry> -> "<status> <sha> <bytes>"
# The instructions file is NOT the pack's CLAUDE.md: persona_install_doc PREPENDED
# the pack's section to whatever the seat already held, and the CLI appends its
# own blocks after it (role, reporting line, plugin sections). So the unit a sync
# may touch is the SECTION at the head of the file, never the file:
#   - the record holds the {sha, bytes} of the section as installed; while the file
#     still starts with exactly that section, the new section is swapped in and
#     every byte after it (the tail) is kept;
#   - a file that already starts with the pack's current section is in sync (a
#     by-hand push that already landed this version included) and is re-recorded;
#   - with no record (hired before this), a file that starts with the current
#     section is BASELINED; any other file is left alone, since an older pack
#     version and an owner's edit look the same without one;
#   - anything else was edited by the agent or its owner: left alone, `drift`.
_pack_sync_claudemd() {
  local stage="$1" name="$2" type="$3" rec="$4" dry="$5" reclaim="${6:-0}" md new nb osha ob
  [[ -s "$stage/CLAUDE.md" ]] || { echo "absent - -"; return 0; }
  md=$(PERSONA_HOME_ROOT="${AGENT_HOME_ROOT:-${PERSONA_HOME_ROOT:-/home}}" persona_target "$name" "$type" 2>/dev/null)     || { echo "failed - -"; return 1; }
  new=$(_pack_file_sha "$stage/CLAUDE.md"); nb=$(wc -c <"$stage/CLAUDE.md" | tr -d ' ')
  osha=$(jq -r '.claudeMd.sha // ""' <<<"$rec"); ob=$(jq -r '.claudeMd.bytes // ""' <<<"$rec")
  _pack_live_ok "$md" || { echo "drift-link - -"; return 0; }   # a link or a non-file: never written through
  # DIVE-5900: no record, and the head is exactly this pack's section as it was
  # installed before the card section existed -> unedited, so update it in.
  local pb; pb=$(_persona_card_prefix_bytes "$stage")
  if [[ -z "$osha" && -n "$pb" ]] && ! _pack_head_is "$name" "$md" "$nb" "$new" \
     && _pack_head_is "$name" "$md" "$pb" "$(head -c "$pb" "$stage/CLAUDE.md" | sha256sum | cut -d' ' -f1)"; then
    osha=$(head -c "$pb" "$stage/CLAUDE.md" | sha256sum | cut -d' ' -f1); ob=$pb
  fi
  if [[ -n "$osha" ]] && _pack_head_is "$name" "$md" "$ob" "$osha"; then
    if [[ "$osha" == "$new" ]]; then echo "unchanged $new $nb"; return 0; fi
    (( dry )) && { echo "updated - -"; return 0; }
    # The new file is assembled in root's stage: the pack section, then the tail
    # READ AS THE AGENT (a link swapped in after the head check yields only what
    # the agent could read), then installed as the agent with the old mode.
    if { cat "$stage/CLAUDE.md" && _pack_as "$name" tail -c +"$((ob + 1))" -- "$md"; } >"$stage/.md.new" 2>/dev/null \
       && _pack_write_as "$name" "$stage/.md.new" "$md" --reference; then
      echo "updated $new $nb"
    else
      echo "failed - -"; return 1
    fi
  elif _pack_head_is "$name" "$md" "$nb" "$new"; then
    [[ -n "$osha" ]] && echo "unchanged $new $nb" || echo "baselined $new $nb"
  elif (( reclaim )); then
    _pack_reclaim_claudemd "$stage" "$name" "$md" "$new" "$nb" "$dry"
  else
    [[ -n "$osha" ]] && echo "drift - -" || echo "drift-unrecorded - -"
  fi
}

# DIVE-7275: the lines the CLI itself starts a seat's instructions file with, before
# an import prepends the pack's section (agent_setup.sh: the telegram fragment, the
# model-tiering and working-comms blocks, the team block; a codex seat's baseline).
# The first of them that opens a paragraph is where the pack's section ENDED, edited
# or not — the one boundary a drifted file still carries.
_PACK_TAIL_MARKERS=(
  "# Telegram-paired agent"
  "# Subagent model choice"
  "# Working comms (chat / Telegram / team)"
  "<!-- 5dive:team:begin"
  # DIVE-8833: a codex seat's copy of ~/.claude/owner-rules.md, just above its
  # baseline (5dive-agent-start). The owner's rules are the seat's, never the pack's.
  "<!-- 5dive:owner-rules:begin"
  "<!-- ${CODEX_BASELINE_MARKER:-5dive:codex-operating-baseline}:begin"
)

# _pack_tail_offset <file> -> the byte offset of the FIRST line that opens with a
# marker. 0 = the file starts with the CLI's own block (no pack section above it);
# nothing = no marker, or the first one does not open a paragraph (no clean cut).
_pack_tail_offset() {
  LC_ALL=C awk -v list="$(printf '%s\n' "${_PACK_TAIL_MARKERS[@]}")" '
    BEGIN { n = split(list, mk, "\n") }
    { for (i = 1; i <= n; i++) if (mk[i] != "" && index($0, mk[i]) == 1) { if (NR == 1 || prev == "") print off + 0; exit } }
    { prev = $0; off += length($0) + 1 }' "$1"
}

# _pack_reclaim_claudemd <stage> <agent> <md> <sha> <bytes> <dry> -> "<status> <sha> <bytes>"
# `agent update` only: the head no longer matches any recorded section (a by-hand
# push or an older pack), so the sync would leave it as drift forever. Cut the file
# at the CLI's own first block instead: the pack's current section goes in above it,
# that block and everything after it (CLI blocks, lines the agent or owner added
# below) are kept byte for byte, and the old file is kept beside it as a backup.
# Refused (left alone) when there is no such block, or the new section itself
# carries one of the markers and the cut would be ambiguous next time.
_pack_reclaim_claudemd() {
  local stage="$1" name="$2" md="$3" new="$4" nb="$5" dry="$6" live off m bak
  for m in "${_PACK_TAIL_MARKERS[@]}"; do
    grep -qF -- "$m" "$stage/CLAUDE.md" && { echo "drift-noboundary - -"; return 0; }
  done
  live="$stage/.md.live"
  _pack_as "$name" cat -- "$md" >"$live" 2>/dev/null || { echo "failed - -"; return 1; }
  off=$(_pack_tail_offset "$live")
  # DIVE-11402: off 0 = no pack section above the CLI's own block. `team import`
  # finishing a cut import says so, and the section goes in; else left alone.
  [[ "$off" =~ ^[0-9]+$ ]] && (( off > 0 || ${FIVEDIVE_PACK_ADD_SECTION:-0} == 1 )) || { echo "drift-noboundary - -"; return 0; }
  { cat "$stage/CLAUDE.md"; printf '\n'; tail -c +"$((off + 1))" "$live"; } >"$stage/.md.new" || { echo "failed - -"; return 1; }
  if (( dry )); then
    # The diff --dry-run prints: what the swap would change, nothing written.
    diff -u --label "$md" --label "$md (after update)" "$live" "$stage/.md.new" >"$stage/.md.diff" 2>/dev/null
    echo "reclaimed - -"; return 0
  fi
  # The caller reads the backup's path from the stage (this runs in a subshell).
  bak="$md.bak-pack-$(date -u +%Y%m%dT%H%M%SZ)"
  _pack_write_as "$name" "$live" "$bak" 644 || { echo "failed - -"; return 1; }
  printf '%s' "$bak" >"$stage/.md.bak"
  if _pack_write_as "$name" "$stage/.md.new" "$md" --reference; then
    echo "reclaimed $new $nb"
  else
    echo "failed - -"; return 1
  fi
}

# _pack_sync_one <agent> <url> <dry:0|1> <restart:0|1> [<marketplace-slug>] [<reclaim:0|1>] [<pack-file>]
# — one JSON result on stdout. The slug names the pack for an agent hired before the
# record existed (5dive-api knows it; the box does not). <reclaim> is `agent update`
# (DIVE-7275): what the nightly leaves as drift is brought to the pack's version.
# rc 0 = synced or nothing to do; 1 = could not sync this agent.
_pack_sync_one() {
  local name="$1" url="$2" dry="$3" restart="$4" mslug="${5:-}" reclaim="${6:-0}" pfile="${7:-}"
  local res; res=$(jq -nc --arg n "$name" '{name:$n, status:"error"}')
  _ps_out() { jq -c "$@" <<<"$res"; }
  local reg rec src slug tgz="" rc fetched=0
  reg=$(registry_read)
  if ! jq -e --arg n "$name" '.agents[$n]' <<<"$reg" >/dev/null 2>&1; then
    _ps_out '.reason = "no such agent"'; return 1
  fi
  rec=$(jq -c --arg n "$name" '.agents[$n].pack // {}' <<<"$reg")
  src=$(jq -r '.source // ""' <<<"$rec"); slug=$(jq -r '.slug // ""' <<<"$rec")
  if [[ -n "$mslug" ]]; then
    [[ "$mslug" =~ ^[a-z0-9][a-z0-9_-]{0,63}$ ]] || { _ps_out '.reason = "--marketplace must be a pack slug"'; return 1; }
    if [[ -n "$slug" && "$slug" != "$mslug" ]]; then
      _ps_out --arg a "$slug" --arg b "$mslug" '.reason = "this agent was hired from pack \($a), not \($b) — refusing to overlay another pack"'
      return 1
    fi
    src="marketplace"; slug="$mslug"
  fi
  if [[ -n "$pfile" ]]; then
    # DIVE-9116: a pack FILE on this box (a premium team update carries every
    # member's pack inside it). Copied first: the stage below deletes its input.
    [[ -f "$pfile" && ! -L "$pfile" ]] || { _ps_out '.reason = "the pack file is not a regular file on this box"'; return 1; }
    tgz=$(mktemp --suffix=.tar.gz) && cp -- "$pfile" "$tgz" \
      || { rm -f "$tgz"; _ps_out '.reason = "could not read the pack file"'; return 1; }
    local fslug=""
    if fslug=$(tar -xzOf "$tgz" manifest.json 2>/dev/null || tar -xzOf "$tgz" ./manifest.json 2>/dev/null); then
      fslug=$(jq -r '.pack.slug // empty | strings' <<<"$fslug" 2>/dev/null) || fslug=""
      [[ "$fslug" =~ ^[a-z0-9][a-z0-9_-]{0,63}$ ]] || fslug=""
    else
      fslug=""
    fi
    if [[ -n "$slug" && -n "$fslug" && "$slug" != "$fslug" ]]; then
      rm -f "$tgz"
      _ps_out --arg a "$slug" --arg b "$fslug" '.reason = "this agent was hired from pack \($a), the file is for \($b) — refusing to overlay another pack"'
      return 1
    fi
    [[ -n "$src" ]] || src="file"
    [[ -n "$slug" ]] || slug="$fslug"
  elif [[ -n "$url" ]]; then
    local uslug; uslug=$(_pack_url_slug "$url")
    [[ "$url" =~ ^https://[^[:space:]]+$ && -n "$uslug" ]] \
      || { _ps_out '.reason = "--from-url must be an https link to <slug>.tar.gz"'; return 1; }
    if [[ -n "$slug" && "$slug" != "$uslug" ]]; then
      _ps_out --arg a "$slug" --arg b "$uslug" '.reason = "this agent was hired from pack \($a), the link is for \($b) — refusing to overlay another pack"'
      return 1
    fi
    src="url"; slug="$uslug"
    tgz=$(_pack_fetch_url "$url") \
      || { _ps_out --arg h "$(_pack_url_host "$url")" '.reason = "could not fetch the pack from \($h) (expired or unreachable link)"'; return 1; }
  elif [[ "$src" == "marketplace" && -n "$slug" ]]; then
    if tgz=$(_marketplace_fetch_pack "$slug"); then fetched=1; else
      rc=$?
      _ps_out --arg s "$slug" --argjson r "$rc" '.reason = "could not fetch marketplace pack \($s) (fetch rc \($r))"'; return 1
    fi
  else
    _ps_out --arg s "$src" '.status = "skipped" | .reason = (if $s == "url" then "partner pack — synced by 5dive-api with a fresh link" elif $s == "" then "no pack recorded for this agent" else "pack source \($s) cannot be re-fetched" end)'
    return 0
  fi
  res=$(jq -c --arg s "$src" --arg g "$slug" '.source = $s | .slug = $g' <<<"$res")

  local stage; stage=$(mktemp -d)
  if ! _pack_safe_extract "$tgz" "$stage" || [[ ! -f "$stage/manifest.json" ]]; then
    rm -rf "$stage" "$tgz"; _ps_out '.reason = "the fetched pack is unreadable or unsafe"'; return 1
  fi
  rm -f "$tgz"
  # DIVE-11179: never half a pack. New instructions without the scripts they name
  # are worse than the old version whole, so nothing is touched, the record
  # included, and the next pass tries again.
  if (( fetched )) && [[ -s "$stage/$PACK_GAPS_FILE" ]]; then
    res=$(jq -c --arg w "$(_pack_gaps_why "$stage")" --argjson m "$(_pack_gaps_json "$stage")" \
      '.status = "incomplete" | .missing = $m | .reason = $w + " (" + ($m | join(", ")) + "); nothing was changed, the next update tries again"' <<<"$res")
    rm -rf "$stage"; printf '%s\n' "$res"; return 1
  fi
  local pf; pf=$(jq -r '.packFormat // empty' "$stage/manifest.json" 2>/dev/null)
  if [[ ! "$pf" =~ ^[0-9]+$ ]] || (( pf > PACK_FORMAT_VERSION )); then
    rm -rf "$stage"; _ps_out '.reason = "pack format missing or newer than this CLI"'; return 1
  fi

  local type dir; type=$(agent_type "$name" 2>/dev/null) || type=""
  dir="${AGENT_HOME_ROOT:-/home}/agent-${name}/$(skills_install_dir "${type:-claude}")"
  local -a added=() updated=() unchanged=() drift=() failed=() managed=() backfilled=()
  local sk pair ssrc id live_sha rec_sha new_sha shas='{}'
  while IFS= read -r sk; do
    [[ -n "$sk" ]] || continue
    pair=$(parse_skill_spec "$sk" 2>/dev/null) || { failed+=("$sk"); continue; }
    ssrc="${pair% *}"; id="${pair#* }"
    valid_skill_id "$id" && skill_target_within "$dir" "$id" || { failed+=("$sk"); continue; }
    if _pack_sync_managed_elsewhere "${AGENT_HOME_ROOT:-/home}/agent-${name}" "$id"; then
      managed+=("$id"); continue
    fi
    live_sha=$(_pack_tree_sha "$dir/$id" 2>/dev/null) || live_sha=""
    rec_sha=$(jq -r --arg k "$id" '.skills[$k] // ""' <<<"$rec")
    if [[ -f "$stage/skills/$id/SKILL.md" ]]; then
      new_sha=$(_pack_tree_sha "$stage/skills/$id")
      if [[ "$live_sha" == "$new_sha" ]]; then
        unchanged+=("$id"); shas=$(jq -c --arg k "$id" --arg v "$new_sha" '.[$k] = $v' <<<"$shas")
      elif [[ -n "$live_sha" ]] && _pack_skill_same_where_present "$stage/skills/$id" "$dir/$id"; then
        # DIVE-6796: every file the agent has matches the pack; it only LACKS
        # some (agents imported when only SKILL.md travelled). Copy-if-missing,
        # and no restart: a skill's files are read per call.
        if [[ -z "$(_pack_skill_missing "$stage/skills/$id" "$dir/$id")" ]]; then
          unchanged+=("$id")
        elif (( dry )); then
          backfilled+=("$id")
        else
          _pack_skill_backfill "$name" "$stage/skills/$id" "$dir/$id" >/dev/null
          [[ -z "$(_pack_skill_missing "$stage/skills/$id" "$dir/$id")" ]] && backfilled+=("$id") || failed+=("$id")
        fi
        live_sha=$(_pack_tree_sha "$dir/$id" 2>/dev/null) \
          && shas=$(jq -c --arg k "$id" --arg v "$live_sha" '.[$k] = $v' <<<"$shas")
      elif (( ! reclaim )) && [[ -n "$live_sha" && -n "$rec_sha" && "$live_sha" != "$rec_sha" ]]; then
        drift+=("$id")   # edited since the pack installed it — not ours to clobber
        # DIVE-6796: ...but a file it LACKS is restored; the edit is never touched.
        if (( ! dry )) && [[ -n "$(_pack_skill_backfill "$name" "$stage/skills/$id" "$dir/$id")" ]]; then
          backfilled+=("$id")
        fi
      elif (( dry )); then
        [[ -z "$live_sha" ]] && added+=("$id") || updated+=("$id")
      elif _install_bundled_skill "$name" "$id" "$stage/skills/$id"; then
        [[ -z "$live_sha" ]] && added+=("$id") || updated+=("$id")
        # The live tree, not the pack's: a reinstall keeps files the pack lacks.
        new_sha=$(_pack_tree_sha "$dir/$id" 2>/dev/null) || new_sha=""
        shas=$(jq -c --arg k "$id" --arg v "$new_sha" '.[$k] = $v' <<<"$shas")
      else
        failed+=("$id")
      fi
    elif [[ -n "$live_sha" ]]; then
      # A ref with no bundled body: present is as far as a sync can judge it.
      unchanged+=("$id")
    elif (( dry )); then
      added+=("$id")
    elif ( cmd_skill_add "$name" --source="$ssrc" --skill="$id" ) >/dev/null 2>&1; then
      added+=("$id")
      live_sha=$(_pack_tree_sha "$dir/$id" 2>/dev/null) \
        && shas=$(jq -c --arg k "$id" --arg v "$live_sha" '.[$k] = $v' <<<"$shas")
    else
      failed+=("$sk")
    fi
  done < <(jq -r '.skills[]? // empty' "$stage/manifest.json")

  # DIVE-5211: the identity members — persona.yaml, and the pack's section of the
  # instructions file. Rendered first into the shape import installed them in.
  local members='{}' p_st="failed" p_sha="-" c_st="failed" c_sha="-" c_nb="-" mchanged=0
  if _pack_sync_render_identity "$stage" "$name" "${type:-claude}"; then
    read -r p_st p_sha < <(_pack_sync_persona "$stage" "$name" "$rec" "$dry")
    read -r c_st c_sha c_nb < <(_pack_sync_claudemd "$stage" "$name" "${type:-claude}" "$rec" "$dry" "$reclaim")
  fi
  # DIVE-9920: a pack app the seat does not have yet (a partner hire whose pack
  # came without its app folder, or an app the pack added later) is installed.
  # DIVE-9962: one the seat has is refreshed (_pack_app_refresh): the pack's
  # files, title and icon reach it; the agent's links (the owner's site), its
  # edits and every file the pack does not ship stay.
  local -a apps_added=() apps_updated=() apps_drift=() apps_e
  local apps_rec; apps_rec=$(jq -c '.apps // {} | if type == "object" then . else {} end' <<<"$rec" 2>/dev/null) || apps_rec='{}'
  if jq -e '(.apps // []) | type == "array" and length > 0' "$stage/manifest.json" >/dev/null 2>&1; then
    local ae an ar ad a_
    mapfile -t apps_e < <(_pack_app_entries "$stage/manifest.json" 2>/dev/null)
    for ae in "${apps_e[@]+"${apps_e[@]}"}"; do
      an=$(jq -r '.name // "" | tostring' <<<"$ae" 2>/dev/null)
      _route_name_ok "$an" 2>/dev/null || continue
      if [[ -e "${PACK_APP_HOME_ROOT:-/home}/agent-${name}/apps/$an" ]]; then
        ar=$(_pack_app_refresh "$name" "$stage" "$ae" "$(jq -c --arg a "$an" '.[$a] // null' <<<"$apps_rec")" "$dry" 2>/dev/null) || ar=""
        case "$(jq -r '.status // ""' <<<"$ar" 2>/dev/null)" in
          updated|would-change) apps_updated+=("$an") ;;
          unchanged) ;;
          *) failed+=("app $an: $(jq -r '.why // "did not update"' <<<"$ar" 2>/dev/null)"); continue ;;
        esac
        ad=$(jq -r '(.drift // [])[]' <<<"$ar" 2>/dev/null)
        [[ -n "$ad" ]] && while IFS= read -r a_; do apps_drift+=("app $an: $a_"); done <<<"$ad"
        (( dry )) || apps_rec=$(jq -c --arg a "$an" --argjson r "$(jq -c '.record' <<<"$ar")" '.[$a] = $r' <<<"$apps_rec")
        continue
      fi
      if (( dry )); then apps_added+=("$an"); continue; fi
      ar=$(_pack_install_app "$name" "$stage" "$ae" 2>/dev/null) || ar=""
      if jq -e '.routed == true' <<<"$ar" >/dev/null 2>&1; then
        apps_added+=("$an")
        apps_rec=$(jq -c --arg a "$an" --argjson r "$(_pack_app_stage_record "$stage" "$ae")" '.[$a] = $r' <<<"$apps_rec")
      else
        failed+=("app $an: $(jq -r '.why // "did not install"' <<<"$ar" 2>/dev/null)")
      fi
    done
  fi
  local c_diff="" c_bak=""
  [[ -f "$stage/.md.diff" ]] && c_diff=$(cat "$stage/.md.diff")
  [[ -f "$stage/.md.bak" ]] && c_bak=$(cat "$stage/.md.bak")
  rm -rf "$stage"
  [[ "$apps_rec" != '{}' ]] && members=$(jq -c --argjson v "$apps_rec" '.apps = $v' <<<"$members")
  [[ "$p_sha" != "-" ]] && members=$(jq -c --arg v "$p_sha" '.persona = $v' <<<"$members")
  [[ "$c_sha" != "-" ]] && members=$(jq -c --arg v "$c_sha" --argjson b "$c_nb" '.claudeMd = {sha:$v, bytes:$b}' <<<"$members")
  [[ "$p_st" == added || "$p_st" == updated ]] && mchanged=$((mchanged + 1))
  [[ "$c_st" == updated || "$c_st" == reclaimed ]] && mchanged=$((mchanged + 1))
  [[ "$p_st" == failed ]] && failed+=("persona.yaml")
  [[ "$c_st" == failed ]] && failed+=("CLAUDE.md")

  local changed=$(( ${#added[@]} + ${#updated[@]} + mchanged )) restart_note="none"
  if (( ! dry )); then
    _pack_record_write "$name" "$src" "$slug" "$shas" "$members" \
      || { failed+=("<pack record>"); warn "could not record the pack sync for '$name'"; }
    if (( changed > 0 && restart )); then
      if _pending_restart_mark "$name" "pack $slug updated (DIVE-5205/DIVE-5211)"; then
        restart_note="pending (next quiet moment)"
      else
        restart_note="mark-failed"
      fi
    fi
  fi
  _j() { printf '%s\n' "$@" | jq -R . | jq -cs 'map(select(. != ""))'; }
  res=$(jq -c --argjson a "$(_j "${added[@]+"${added[@]}"}")" --argjson u "$(_j "${updated[@]+"${updated[@]}"}")" \
      --argjson c "$(_j "${unchanged[@]+"${unchanged[@]}"}")" --argjson d "$(_j "${drift[@]+"${drift[@]}"}")" \
      --argjson f "$(_j "${failed[@]+"${failed[@]}"}")" --argjson m "$(_j "${managed[@]+"${managed[@]}"}")" \
      --argjson b "$(_j "${backfilled[@]+"${backfilled[@]}"}")" --argjson ap "$(_j "${apps_added[@]+"${apps_added[@]}"}")" \
      --argjson au "$(_j "${apps_updated[@]+"${apps_updated[@]}"}")" --argjson ad "$(_j "${apps_drift[@]+"${apps_drift[@]}"}")" \
      --arg r "$restart_note" --argjson dry "$dry" \
      --arg ps "$p_st" --arg cs "$c_st" --argjson mc "$mchanged" --arg cdiff "$c_diff" --arg cbak "$c_bak" \
      '.status = (if ($f|length) > 0 then "partial" elif (($a|length)+($u|length)+($b|length)+($ap|length)+($au|length)+$mc) > 0 then (if $dry == 1 then "would-change" else "changed" end) else "unchanged" end)
       | .added = $a | .updated = $u | .backfilled = $b | .appsAdded = $ap | .appsUpdated = $au | .unchanged = $c | .drift = ($d + $ad) | .failed = $f | .managedElsewhere = $m | .restart = $r
       | .persona = {status:$ps}
       | .claudeMd = ({status:(if $cs == "drift-unrecorded" or $cs == "drift-link" or $cs == "drift-noboundary" then "drift" else $cs end)}
           + (if $cdiff != "" then {diff:$cdiff} else {} end) + (if $cbak != "" then {backup:$cbak} else {} end)
           + (if $cs == "drift" then {reason:"edited since the pack installed it — left alone (`agent update --from-pack` replaces it)"}
              elif $cs == "drift-noboundary" then {reason:"cannot tell where the pack section ends (no 5dive block after it) — left alone"}
              elif $cs == "drift-link" then {reason:"the instructions file is a symlink or not a regular file — never written through, left alone"}
              elif $cs == "drift-unrecorded" then {reason:"no install record, and the file does not start with the current pack section — left alone"}
              else {} end))' <<<"$res")
  printf '%s\n' "$res"
  (( ${#failed[@]} == 0 ))
}

cmd_pack_sync() {
  require_root "agent pack-sync"
  local name="" url="" mslug="" all=0 dry=0 restart=1
  local usage="usage: 5dive agent pack-sync <name> [--from-url=<https-link>|--marketplace=<slug>] [--dry-run] [--no-restart] | --all [--dry-run] [--no-restart]"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --from-url=*)  url="${1#--from-url=}" ;;
      --marketplace=*) mslug="${1#--marketplace=}" ;;
      --all)         all=1 ;;
      --dry-run)     dry=1 ;;
      --no-restart)  restart=0 ;;
      -*)            fail "$E_USAGE" "unknown flag: $1 — $usage" ;;
      *)             [[ -z "$name" ]] && name="$1" || fail "$E_USAGE" "$usage" ;;
    esac
    shift
  done
  (( all )) && [[ -n "$name$url$mslug" ]] && fail "$E_USAGE" "--all takes no agent name, link or slug — $usage"
  [[ -n "$url" && -n "$mslug" ]] && fail "$E_USAGE" "give --from-url OR --marketplace, not both — $usage"
  (( all )) || [[ -n "$name" ]] || fail "$E_USAGE" "$usage"
  local -a names=()
  if (( all )); then
    mapfile -t names < <(registry_read | jq -r '.agents | to_entries[] | select(.value.pack.source == "marketplace") | .key')
  else
    valid_name "$name" || fail "$E_USAGE" "$usage"
    names=("$name")
  fi
  local n line results='[]' bad=0
  local _MARKETPLACE_TREE_CACHE; _MARKETPLACE_TREE_CACHE=$(mktemp) || _MARKETPLACE_TREE_CACHE=""   # one listing for the whole run
  for n in "${names[@]+"${names[@]}"}"; do
    [[ -n "$n" ]] || continue
    line=$(_pack_sync_one "$n" "$url" "$dry" "$restart" "$mslug") || bad=$((bad + 1))
    results=$(jq -c --argjson r "${line:-null}" '. + [$r]' <<<"$results")
    (( JSON_MODE )) || step "$(jq -r '"\(.name): \(.status)" + (if .reason then " — \(.reason)" else "" end)
      + (if (.added|length? // 0) > 0 then "; added \(.added|join(","))" else "" end)
      + (if (.updated|length? // 0) > 0 then "; updated \(.updated|join(","))" else "" end)
      + (if (.backfilled|length? // 0) > 0 then "; restored missing files in \(.backfilled|join(","))" else "" end)
      + (if (.appsAdded|length? // 0) > 0 then "; in My apps now: \(.appsAdded|join(","))" else "" end)
      + (if (.appsUpdated|length? // 0) > 0 then "; app updated: \(.appsUpdated|join(","))" else "" end)
      + (if (.drift|length? // 0) > 0 then "; LEFT (edited since install) \(.drift|join(","))" else "" end)
      + (if (.persona.status // "") | test("^(added|updated|drift)$") then "; persona.yaml \(.persona.status)" else "" end)
      + (if (.claudeMd.status // "") | test("^(updated|baselined|reclaimed|drift)$") then "; CLAUDE.md section \(.claudeMd.status)" + (if .claudeMd.reason then " (\(.claudeMd.reason))" else "" end) else "" end)
      + (if (.failed|length? // 0) > 0 then "; FAILED \(.failed|join(","))" else "" end)
      + (if (.restart // "none") != "none" then "; restart \(.restart)" else "" end)' <<<"${line:-null}")"
  done
  [[ -z "$_MARKETPLACE_TREE_CACHE" ]] || rm -f "$_MARKETPLACE_TREE_CACHE"
  if (( all == 0 && bad > 0 )); then
    fail "$E_GENERIC" "pack-sync '$name': $(jq -r '(.[0] | if .status == "incomplete" then "incomplete: " + .reason else .reason end) // ("failed: " + ((.[0].failed // []) | join(",")))' <<<"$results")"
  fi
  ok "pack-sync: ${#names[@]} agent(s), $bad not fully synced" '{agents:$r}' --argjson r "$results"
}

# -------- 5dive agent update --from-pack (DIVE-7275) ------------------------
# pack-sync never overwrites what it cannot prove the pack wrote: an instructions
# file pushed by hand (every partner agent, by the root bundles) or hired from an older
# pack is drift, and stays drift — so each pack change needed root on the box. This
# is the deliberate overwrite, run on ONE named agent by whoever ships the pack (the
# control plane over the exec tunnel, or the owner):
#   - the pack's section at the head of the instructions file is replaced even when
#     edited; the cut is the CLI's own first block (_pack_reclaim_claudemd), so the
#     CLI tail and anything written below it survive, and the old file is backed up;
#   - a pack skill edited since install is reinstalled from the pack, keeping files
#     the pack does not ship (_install_bundled_skill); other ids are never touched,
#     and a skill the pack dropped is not removed;
#   - bot binding, chat, memory, auth and persona.yaml edits are not touched;
#   - the record is rewritten, so the nightly pack-sync takes it from here.
# --from-pack alone uses the pack recorded at import; =<https-link> or =<slug>
# names it; =<file.tar.gz> (DIVE-9116) applies a pack file already on this box. An agent with no recorded pack and no named one is refused.
cmd_agent_update() {
  require_root "agent update"
  local name="" from="" have_from=0 dry=0 restart=1 url="" mslug=""
  local usage="usage: 5dive agent update <name> --from-pack[=<https-link>|<slug>|<file.tar.gz>] [--dry-run] [--no-restart]"
  local pfile=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --from-pack)   have_from=1 ;;
      --from-pack=*) have_from=1; from="${1#--from-pack=}" ;;
      --dry-run)     dry=1 ;;
      --no-restart)  restart=0 ;;
      -*)            fail "$E_USAGE" "unknown flag: $1 — $usage" ;;
      *)             [[ -z "$name" ]] && name="$1" || fail "$E_USAGE" "$usage" ;;
    esac
    shift
  done
  [[ -n "$name" ]] && valid_name "$name" || fail "$E_USAGE" "$usage"
  (( have_from )) || fail "$E_USAGE" "say where the update comes from: --from-pack — $usage"
  local reg; reg=$(registry_read)
  jq -e --arg n "$name" '.agents[$n]' <<<"$reg" >/dev/null 2>&1 || fail "$E_NOT_FOUND" "no agent named '$name'"
  if [[ "$from" == https://* ]]; then url="$from"
  elif [[ "$from" == */* || "$from" == *.tar.gz ]]; then
    # DIVE-9116: a pack file on this box — what a premium team update applies.
    [[ -f "$from" ]] && _own_rights_take pfile "$from" || fail "$E_NOT_FOUND" "no pack file at $from"
    pfile=$(realpath -e -- "$pfile")
  elif [[ -n "$from" ]]; then mslug="$from"
  elif ! jq -e --arg n "$name" '.agents[$n].pack.slug // empty' <<<"$reg" >/dev/null 2>&1; then
    fail "$E_VALIDATION" "'$name' was not hired from a pack — there is nothing to update it from (name one: --from-pack=<link|slug>)"
  elif [[ "$(jq -r --arg n "$name" '.agents[$n].pack.source // ""' <<<"$reg")" == url ]]; then
    fail "$E_VALIDATION" "'$name' came from a partner pack link — pass a fresh one: --from-pack=<https-link>"
  fi
  local line rc=0
  line=$(_pack_sync_one "$name" "$url" "$dry" "$restart" "$mslug" 1 "$pfile") || rc=1
  if (( ! JSON_MODE )); then
    step "$(jq -r '"\(.name): \(.status)" + (if .reason then " — \(.reason)" else "" end)
      + (if (.added|length? // 0) > 0 then "; added \(.added|join(","))" else "" end)
      + (if (.updated|length? // 0) > 0 then "; updated \(.updated|join(","))" else "" end)
      + (if (.claudeMd.status // "") | test("^(updated|reclaimed|drift)$") then "; instructions \(.claudeMd.status)" + (if .claudeMd.reason then " (\(.claudeMd.reason))" else "" end) else "" end)
      + (if .claudeMd.backup then "; old file kept at \(.claudeMd.backup)" else "" end)
      + (if (.failed|length? // 0) > 0 then "; FAILED \(.failed|join(","))" else "" end)
      + (if (.restart // "none") != "none" then "; restart \(.restart)" else "" end)' <<<"${line:-null}")"
    (( dry )) && jq -r '.claudeMd.diff // empty' <<<"${line:-null}"
  fi
  (( rc == 0 )) || fail "$E_GENERIC" "agent update '$name': $(jq -r '(if .status == "incomplete" then "incomplete: " + .reason else .reason end) // ("failed: " + ((.failed // []) | join(",")))' <<<"${line:-null}")"
  ok "agent update '$name': $(jq -r .status <<<"$line")" '{agent:$r}' --argjson r "$line"
}

# `5dive market --kind=plugin` (DIVE-4020 §7.2) — the discovery half of the
# plugin contract. Read-only and root-free by design: it curls the published
# marketplace index the same way `market` curls the character-pack index, so a
# customer can see what exists before deciding to install anything.
#
# It deliberately does NOT read the installed store. That store lives under
# STATE_DIR (root-owned, 0700 class) and reading it would make browsing a
# root-only act — a discovery surface that needs sudo is not a discovery
# surface. `5dive plugin list` is the authority on what is installed.
_plugin_market_base() { echo "https://raw.githubusercontent.com/$(gh_org)/5dive-plugins/main"; }

# DIVE-4466: every row carries `installs` — "agent" or "box".
#
# The listing's consumers could not tell the two install UNITS apart: a name, a
# category and a marketplace say nothing about whether `plugin add` is even the
# right verb. /dashboard/plugins offered all five rows with an Install button,
# and pressing it on telegram produced a dead box-wide install. `category` is not
# the missing field and cannot be made into it — telegram, dashboard and buzz are
# `productivity`, voice and browser are `channel`, which splits the wrong way.
#
# The value is DERIVED from FIVEDIVE_CHANNEL_PLUGINS_JSON, the same constant the
# refusal in `plugin add` reads, so the catalogue and the installer cannot
# disagree about which is which.
#
# ONE expression, both row builders. This listing assembles rows in two places —
# the registered clone on disk and the published manifest it fetches when a box
# has no clone — and the field shipped as two copies of the same jq. Two copies
# is how the catalogue starts disagreeing with ITSELF: the fetch path is the one
# a fresh box reads and the one no arm had been driving. Callers must pass
# --arg m (the marketplace) and --argjson c (the channel constant).
_PLUGIN_INSTALLS_JQ='installs:(if (.name as $n | any($c[]; .plugin==$n and .marketplace==$m)) then "agent" else "box" end)'

# DIVE-6934: a channel row whose manifest ALSO ships a box verb installs into the
# box (buzz, since its verbs left core), and `plugin add` agrees through the same
# _plugin_channel_ships_verb. Read from the registered clone only; a box with no
# clone keeps "agent", which is the unit `plugin add` would pick there too.
_market_channel_verb_rows() { # <rows-json>
  local rows="$1" n m
  while IFS=$'\t' read -r n m; do
    [[ -n "$n" ]] || continue
    _plugin_channel_ships_verb "$n" "$m" || continue
    rows=$(jq -c --arg n "$n" --arg m "$m" \
      'map(if .name == $n and .marketplace == $m then .installs = "box" else . end)' <<<"$rows")
  done < <(jq -r '.[] | select(.installs == "agent") | [.name, .marketplace] | @tsv' <<<"$rows" 2>/dev/null)
  printf '%s\n' "$rows"
}

# DIVE-4900: every row also carries `install` — the exact source `plugin add`
# takes for it. For a registry row that is `<name>@<marketplace>`, which is what
# consumers already build; for a standalone first-party repo it is `<org>/<repo>`,
# because its marketplace does not exist on a box until that install registers it.
_PLUGIN_INSTALL_REF_JQ='install:(.name + "@" + $m)'

# _market_standalone_rows <rows-json> — <rows-json> plus a row for every plugin
# in FIVEDIVE_STANDALONE_PLUGIN_REPOS that <rows-json> does not already name. A
# plugin listed in FIVEDIVE_MOVED_PLUGINS as `<name>:<this repo>` REPLACES the
# registry row of that name instead (DIVE-4964) — in place, so the order holds.
# Reads the registered clone when the box has one (ready:true), else the repo's
# published marketplace.json. A repo that cannot be read contributes nothing and
# never fails the listing — the registry rows are the listing's floor.
# Optional <repos> and <moved> stand in for the two constants; the plugin table
# passes the FIVEDIVE_BARE_ADD_REPO pairs through them (_market_offer_bare_add).
_market_standalone_rows() {
  local rows="$1" repos="${2-$FIVEDIVE_STANDALONE_PLUGIN_REPOS}" moved_pairs="${3-$FIVEDIVE_MOVED_PLUGINS}"
  local repo org idx mname ready
  org=$(gh_org)
  for repo in $repos; do
    idx="" ready=false
    local lp; lp="$(_plugin_mkt_dir)/${repo}/.claude-plugin/marketplace.json"
    if [[ -r "$lp" ]] && jq -e '.plugins' >/dev/null 2>&1 <"$lp"; then
      idx=$(cat "$lp"); ready=true
    else
      idx=$(curl -fsSL --max-time 10 "https://raw.githubusercontent.com/${org}/${repo}/main/.claude-plugin/marketplace.json" 2>/dev/null) || idx=""
      jq -e '.plugins' >/dev/null 2>&1 <<<"$idx" || continue
    fi
    # The marketplace name is the REPO name — what `plugin add <org>/<repo>`
    # registers it as (_plugin_add_foreign) — not the index's own `name` field,
    # so the row's key matches the installed key the box will report.
    mname="$repo"
    local moved="" mv
    for mv in $moved_pairs; do
      [[ "${mv#*:}" == "$repo" ]] && moved+="${moved:+ }${mv%%:*}"
    done
    rows=$(jq -c --arg m "$mname" --arg src "${org}/${repo}" --argjson r "$rows" --argjson rd "$ready" \
             --argjson c "$FIVEDIVE_CHANNEL_PLUGINS_JSON" --arg mv "$moved" \
      '($mv | split(" ") | map(select(. != ""))) as $moved
       | [.plugins[]? | {name, description:(.description//""), category:(.category//"-"), marketplace:$m, ready:$rd,
                         '"$_PLUGIN_INSTALLS_JQ"', install:$src}] as $mine
       | ($r | map(.name)) as $have
       | ($r | map(.name as $n | (if ($moved | index($n)) then ($mine | map(select(.name == $n)) | first) else null end) // .))
         + [$mine[] | select(.name as $n | $have | index($n) | not)]' <<<"$idx") || rows="$1"
  done
  printf '%s\n' "$rows"
}

# DIVE-7117: what a PERSON or an agent reading the table is offered for a plugin
# whose bare `plugin add <name>` installs from its own repo (FIVEDIVE_BARE_ADD_REPO,
# browser today): the repo row, in place of the registry mirror. The mirror's
# description opens "DEPRECATED — …", so the one place a self-hoster looks for a
# browser showed a stub with no install line (live QA, 2026-10-27).
# The --json feed keeps the registry row on purpose: it is the app's catalogue,
# and its install card and one-click allowlist still install browser@5dive-plugins
# (the reason FIVEDIVE_MOVED_PLUGINS leaves browser out).
_market_offer_bare_add() { # <rows-json>
  local repos="" p
  for p in ${FIVEDIVE_BARE_ADD_REPO:-}; do repos+="${repos:+ }${p#*:}"; done
  [[ -n "$repos" ]] || { printf '%s\n' "$1"; return 0; }
  _market_standalone_rows "$1" "$repos" "$FIVEDIVE_BARE_ADD_REPO"
}

# The one line that installs <row>: the plugin's own setup step rides along for
# browser, whose stack a self-hosted box does not have until `browser setup`.
_market_plugin_install_line() { # <row-json>
  local name inst
  name=$(jq -r '.name' <<<"$1"); inst=$(jq -r '.install // (.name + "@" + .marketplace)' <<<"$1")
  if [[ "$name" == browser && "$inst" == */5dive-browser ]]; then
    printf '%s\n' "$FIVEDIVE_BROWSER_INSTALL_CMD"
  else
    printf 'sudo 5dive plugin add %s\n' "$inst"
  fi
}

# Every installable plugin row, as one JSON array — the registered registry clone
# (else its published manifest), the standalone repos, and the channel rows — plus
# whether the registry could be read: {"remote":0|1,"rows":[…]}. Shared by the
# plugin table and `market show <plugin>`.
_market_plugin_catalog() {
  # ONE source, and that is the point rather than a simplification.
  #
  # DIVE-4202 moved `voice` and `browser` into 5dive-ai/5dive-plugins, so the
  # CLI no longer ships a second, BUNDLED marketplace of its own. Everything is
  # published to the registry, which means the discovery surface and the
  # installer now read the same manifest and cannot disagree — the failure this
  # listing was built to avoid, removed at the source instead of papered over
  # by showing two lists.
  #
  # Read the REGISTERED clone first (on disk, no network, and the exact tree
  # `plugin add` will resolve against), then fall back to fetching the published
  # manifest — a box that has not run a plugin verb yet has no clone, and
  # `plugin ls` must still show what is installable.
  local rows="[]" remote_ok=0 local_mkt=""
  local_mkt="$(_plugin_mkt_dir)/$(_plugin_registry_name)/.claude-plugin/marketplace.json"
  if [[ -r "$local_mkt" ]] && jq -e '.plugins' >/dev/null 2>&1 <"$local_mkt"; then
    remote_ok=1
    local lname; lname=$(jq -r '.name // "5dive-plugins"' "$local_mkt")
    rows=$(jq -c --arg m "$lname" --argjson r "$rows" --argjson c "$FIVEDIVE_CHANNEL_PLUGINS_JSON" \
      '$r + [.plugins[]? | {name, description:(.description//""), category:(.category//"-"), marketplace:$m, ready:true,
             '"$_PLUGIN_INSTALLS_JQ"', '"$_PLUGIN_INSTALL_REF_JQ"'}]' \
      "$local_mkt")
  fi

  local base idx
  base=$(_plugin_market_base)
  if (( ! remote_ok )) \
     && idx=$(curl -fsSL --max-time 15 "${base}/.claude-plugin/marketplace.json" 2>/dev/null) \
     && jq -e '.plugins' >/dev/null 2>&1 <<<"$idx"; then
    remote_ok=1
    local rname; rname=$(jq -r '.name // "5dive-plugins"' <<<"$idx")
    rows=$(jq -c --arg m "$rname" --argjson r "$rows" --argjson c "$FIVEDIVE_CHANNEL_PLUGINS_JSON" \
      '$r + [.plugins[]? | {name, description:(.description//""), category:(.category//"-"), marketplace:$m, ready:false,
             '"$_PLUGIN_INSTALLS_JQ"', '"$_PLUGIN_INSTALL_REF_JQ"'}]' \
      <<<"$idx")
  fi
  # DIVE-4900: and the first-party plugins that live in their own repo (council,
  # and voice, whose repo row replaces its registry row — DIVE-4964).
  rows=$(_market_standalone_rows "$rows")
  rows=$(_market_channel_verb_rows "$rows")
  jq -c --argjson r "$remote_ok" '{remote:$r, rows:.}' <<<"$rows"
}

# `market show <plugin>` — the plugin's line in the catalogue and the exact
# install line. Returns 1, printing nothing, when no plugin has that name.
_market_show_plugin() { # <name>
  local cat row line
  cat=$(_market_plugin_catalog) || return 1
  row=$(_market_offer_bare_add "$(jq -c '.rows' <<<"$cat")" \
        | jq -c --arg n "$1" 'map(select(.name == $n)) | first // empty')
  [[ -n "$row" ]] || return 1
  line=$(_market_plugin_install_line "$row")
  if (( JSON_MODE )); then
    ok "" '{plugin:$p, install:$i}' --argjson p "$row" --arg i "$line"
    return 0
  fi
  echo "PLUGIN  $(jq -r '.name' <<<"$row")  — from $(jq -r '.install // .marketplace' <<<"$row")"
  echo
  jq -r '.description // ""' <<<"$row" | fold -s -w 76 | sed 's/^/  /'
  echo
  echo "  install:  $line"
  if [[ "$(jq -r '.installs // "box"' <<<"$row")" == agent ]]; then
    echo "  it attaches to ONE agent, not the box:  5dive agent create <name> --channels=$(jq -r '.name' <<<"$row")"
  fi
  echo "  'plugin add' shows who published it and what it is handed before anything installs."
  return 0
}

cmd_market_plugins() {
  local kw="" a
  for a in "$@"; do
    case "$a" in
      --kind=*) : ;;
      ls|list|browse|search|find) : ;;
      --*) fail "$E_USAGE" "unknown flag: $a (see: 5dive plugin --help)" ;;
      *)   [[ -z "$kw" ]] && kw="$a" || kw="$kw $a" ;;
    esac
  done

  local cat rows remote_ok base
  cat=$(_market_plugin_catalog)
  rows=$(jq -c '.rows' <<<"$cat"); remote_ok=$(jq -r '.remote' <<<"$cat")
  base=$(_plugin_market_base)
  (( JSON_MODE )) || rows=$(_market_offer_bare_add "$rows")

  # With one registry there is no offline half-list to degrade to: either the
  # registered clone is on disk or the manifest fetch worked. Say which is
  # missing rather than printing an empty table.
  local total; total=$(jq 'length' <<<"$rows")
  (( total > 0 )) || fail "$E_GENERIC" "no plugins to show — the 5dive-plugins registry is not registered on this box and ${base} is unreachable"

  local filtered
  filtered=$(jq -c --arg kw "$(printf '%s' "$kw" | tr '[:upper:]' '[:lower:]')" '
    def L(x): (x // "" | ascii_downcase);
    map(select($kw=="" or (L(.name)|contains($kw)) or (L(.description)|contains($kw)) or (L(.category)|contains($kw))))
  ' <<<"$rows")

  local n; n=$(jq 'length' <<<"$filtered")
  if (( JSON_MODE )); then
    ok "" '{count:$n, remoteReachable:($r==1), plugins:$p}' \
       --argjson n "$n" --argjson r "$remote_ok" --argjson p "$filtered"
    return
  fi
  if (( n == 0 )); then
    echo "No plugins match${kw:+ \"$kw\"}."
    echo "Browse all: 5dive market --kind=plugin"
    return
  fi

  echo "PLUGINS  ($n)"
  echo
  # The review TIER is a property of each plugin's own manifest (contract §5),
  # never of the index that lists it — a publisher must not be able to award
  # themselves a tier in the same file that advertises them. So this table does
  # not carry a tier column at all: `plugin add` reads the manifest and shows the
  # real one on the consent screen, which is the moment it matters.
  { printf 'NAME\tFROM\tINSTALL NOW\tWHAT IT ADDS\n'
    jq -r '.[] | [ .name, .marketplace, (if .ready then "yes" else "add source" end),
                   ((.description // "") | split(". ")[0] | .[0:70]) ] | @tsv' <<<"$filtered"
  } | column -t -s $'\t' | sed 's/^/  /'
  echo
  echo "  install:  5dive plugin add <name>"
  local _standalone; _standalone=$(jq -r '[.[] | select(.install != null and (.install | contains("/"))) | "\(.name): 5dive plugin add \(.install)"] | join("; ")' <<<"$filtered")
  [[ -n "$_standalone" ]] && echo "  from its own repo — ${_standalone}"
  # DIVE-7117: browser needs its stack too, which `plugin add` does not install.
  local _br; _br=$(jq -c '[.[] | select(.name == "browser" and ((.install // "") | endswith("/5dive-browser")))] | first // empty' <<<"$filtered")
  [[ -n "$_br" ]] && echo "  browser, the whole install:  $(_market_plugin_install_line "$_br")"
  # A row whose install is <org>/<repo> registers its own source (the line
  # above names it), so only REGISTRY rows need the registry added first.
  local _notready; _notready=$(jq '[.[] | select((.ready|not) and ((.install // "") | contains("/") | not))] | length' <<<"$filtered")
  (( _notready > 0 )) && \
    echo "  the rows marked 'add source' need their marketplace first:  5dive plugin marketplace add $(gh_org)/5dive-plugins"
  # Truthful about the two install paths that currently coexist. telegram,
  # dashboard and buzz predate the plugin contract: they are wired per AGENT by
  # `agent create --channels=`, not per box by `plugin add`, and `plugin add`
  # says so rather than installing a second copy under a second mechanism.
  local _builtin; _builtin=$(jq -r '[.[] | select(.installs == "agent") | .name] | join(", ")' <<<"$filtered")
  [[ -n "$_builtin" ]] && \
    echo "  $_builtin ship with 5dive and attach to ONE agent, not the box:  5dive agent create <name> --channels=<channel>"
  echo "  Installing a plugin installs code that runs with your agent's access —"
  echo "  'plugin add' shows you who published it and what it is handed first."
}
