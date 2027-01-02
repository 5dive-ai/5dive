# cmd_memory — queryable team memory, read-path (DIVE-726 Phase 1a).
#
# `5dive memory search "<query>"` ranks and returns the most relevant snippets
# from the agent's markdown memory stores, capped at a token ceiling, with source
# provenance. BM25-first (lexical) per the Phase 1a decision (lodar 2026-07-02):
# no embedding model, no new dependency, nothing leaves the box — the moat is the
# accumulated fleet history, retrieved not injected (flat, bounded context cost).
#
# Read-only (same posture as `usage` / `digest`): scans markdown files only, no
# registry mutation, no lock, no audit.
#
# Stores (default): the calling user's own memory dirs — every
#   ~/.claude/projects/*/memory/**.md
# plus the shared wiki (community/wiki) when present on this box (internal fleet).
# Cross-agent recall (reading another agent's store) is Phase 1b — gated on the
# group-readable-store decision — so Phase 1a stays single-agent + shared wiki.
#
# Usage:
#   5dive memory search "<query>" [--limit=N] [--max-tokens=T] [--roots=a,b,...]
#     --limit       max snippets to return (default 8)
#     --max-tokens  ceiling on total snippet tokens returned (default 1500)
#     --roots       comma-separated dirs to search (overrides the defaults)

_memory_usage() {
  cat >&2 <<'EOF'
5dive memory — queryable team memory

  5dive memory search "<query>" [--limit=N] [--max-tokens=T] [--roots=a,b]
                                [--store=all|mine|wiki] [--agent=<name>]
      Rank markdown memory snippets by relevance (BM25), newest-fleet-history
      first, capped at a token ceiling, with file+heading provenance.
      --store  all (default): own stores + shared wiki · mine: own stores only
               · wiki: shared wiki only
      --agent  search ANOTHER agent's store (per-user 0600 — root only; the
               shared path for cross-agent knowledge is the wiki)
      --index  TWO-STAGE RECALL (DIVE-3821). Print one INDEX ROW per file —
               slug + the one-line description + score, no bodies — then fetch
               only what you chose with `memory get`. Measured on a real
               633-atom store, same query: 8 rows = 459 tok against 8 snippets
               = 1008 tok. --limit defaults to 25 here — the point of stage 1
               is to see enough candidates to choose between, and 25 rows
               (1401 tok) still beat 8 snippets on candidates per token.

  5dive memory get <slug> [<slug>...] [--max-tokens=T] [--roots=a,b]
                          [--store=all|mine|wiki] [--agent=<name>]
      Stage 2: print the FULL bodies of the named atoms, over the same roots
      `search` ranks. Slugs are the ones `search --index` printed (- and _ are
      interchangeable); an unknown slug names its near neighbours instead of
      just refusing. Exits 4 only when NOTHING resolved — a partial fetch is a
      fetch. Idea credit: claude-mem (Apache-2.0) search → get_observations.

  5dive memory router [--root=<dir>] [--agent=<name>] [--budget=BYTES]
                      [--recent=N] [--write]
      Rebuild MEMORY.md as a small ROUTER instead of a flat enumeration of
      every atom. A flat index grows with the store and, past the ~24 KB load
      limit, the loader drops its TAIL with no error — the oldest facts stop
      existing silently. The router carries the recall protocol, a typed topic
      map with counts, and the newest N atoms by slug; everything else stays on
      disk and is reached through `search --index` + `get`. NOTHING is deleted.
      Dry-run by default. --write backs the old index up to
      MEMORY.md.pre-router-<stamp> first. A block between
      `<!-- router:keep-start -->` / `<!-- router:keep-end -->` is carried over
      verbatim — the generator never owns your hand-written standing lines.

  5dive memory add --name=<kebab-slug> --description="<one-liner>"
                   [--type=user|feedback|project|reference] [--store=mine|wiki]
                   [--tags=a,b] [--valid-to=YYYY-MM-DD] [--supersedes=<slug>]
                   [--confidence=high|medium|low] [--provenance="<source>"]
                   [--evidence=<kind>:<ref>]... [--check='<cmd>' | --no-check="<why>"]
                   [--no-dedup] [--force]  (body on stdin)
      Compile a durable memory: writes a frontmatter markdown file into your
      own store (default) or the shared team wiki (--store=wiki, the publish
      path other agents can search — /var/lib/5dive/wiki on a normal box, the
      product repo's community/wiki on our fleet, $FIVEDIVE_WIKI_ROOT overrides), stamps provenance (who/when), appends the
      store's index line, and refuses token/key-shaped content (tripwire;
      --force does NOT bypass it). Existing file needs --force to overwrite.
      Lifecycle envelope (, all optional): --valid-to = date the fact
      expires / needs recheck; --supersedes = slug of the memory this replaces
      (that one is then demoted in recall instead of silently lingering);
      --confidence = how sure; --provenance = where the fact came from. Recall
      demotes + flags expired / superseded / low-confidence facts (never hides);
      a low-confidence or no_check fact leads its row with "UNCHECKED, treat
      as a lead", and `memory get` prints the same line above its body.
      Evidence back-refs (DIVE-3106, idea-derived from TencentDB-Agent-Memory,
      MIT): --evidence is repeatable and STRUCTURAL, so "re-verify this claim"
      is a mechanical walk instead of re-reading prose. Kinds:
        file:<path>[:line]  task:DIVE-1234  cmd:<command that proves it>
        sha:<gitsha>  url:<https://...>  run:<id>
      It sits BESIDE --provenance (free text), which is unchanged. A memory
      with no evidence is not flagged, demoted, or degraded.
      CHECKABILITY (DIVE-3885) is a SEPARATE, AUTHORED field — deliberately not
      built on --evidence. Measured 2026-09-01 over 2,651 fleet atoms: 596 carry
      evidence, but 595 of those are `run:<session id>`, stamped by the
      consolidate pipeline. TWELVE hand-authored refs exist fleet-wide. A field
      the pipeline can fill converges to whatever the pipeline fills in, so
      `check:` is one the pipeline CANNOT fill and `add` will not let it skip
      silently:
        --check='<cmd>'   a read-only shell command whose EXIT CODE re-derives
                          this fact. 0 = still true. It is run unattended by
                          `memory check`, so it is refused if it writes, escapes
                          (sudo/rm/curl|sh), or is trivially green (`true`, `:`,
                          a bare echo) — a check that cannot go red is not one.
                          It is also refused if THE SHELL CANNOT PARSE IT:
                          `--check=` reads like a description field, and a
                          sentence in it made the pass accuse a true fact
                          (DIVE-3909). A check that parses but names a command
                          absent from this box is still accepted — that is the
                          `unknown` the pass exists to report.
        --no-check="<why>" the recorded opt-out. Not free: the reason is written
                          to frontmatter as `no_check:`, so an unchecked fact is
                          COUNTABLE rather than merely absent.
      WRITE-TIME ENFORCEMENT: --type=reference (a fact about the world, the
      class that rots) requires one of the two. Every other type is unchanged.
      Write-time dedup: `add` WARNS (never refuses) when the body overlaps an
      existing memory in the same store — silence it with --no-dedup.

  5dive memory consolidate [--max-sessions=N] [--idle-min=M] [--max-chars=C]
                           [--distiller=<cmd>] [--harness=claude|codex|antigravity]
                           [--dry-run] [--force] [--sheet]
      ASYNC transcript -> memory atoms (DIVE-726 phase 1). Distils your own
      FINISHED session transcripts into durable atoms (facts, preferences,
      constraints, events) written into your own store through the same
      `memory add` path — so knowledge outlives a window nobody remembered to
      compile. Built for cron, not for a live session:
        --max-sessions  transcripts per pass (default 3) — bounds the cost
        --idle-min      never touch a transcript written inside N minutes
                        (default 30). This is what keeps it off the LIVE session.
        --max-chars     excerpt cap per transcript (default 20000)
        --distiller     command reading the excerpt on stdin, returning
                        {"atoms":[...]} (default: headless `claude --print
                        --strict-mcp-config`, i.e. no MCP servers, plus
                        --no-session-persistence when the CLI knows it, so
                        the run leaves no transcript;
                        env FIVEDIVE_MEMORY_DISTILLER also sets it).
                        On a Codex seat the default is `codex exec`
                        (read-only sandbox, no MCP servers, --ephemeral when
                        the CLI knows it). On an Antigravity seat the default
                        is `agy --print` (sandboxed, slash commands disabled)
        --harness       which agent CLI this seat runs (default: the seat's
                        type in the registry). codex and antigravity also read
                        their own session logs (~/.codex/sessions,
                        ~/.gemini/antigravity-cli/brain) and make the store on
                        first use, since neither CLI makes one (DIVE-9653,
                        DIVE-10826)
        --dry-run       print the atoms, write nothing, leave the ledger alone
        --force         re-distil a transcript the ledger already records
        --sheet         the seat runs on a corrections sheet (`memory sheet`;
                        the heartbeat passes it): write only `reference` atoms
                        and `feedback` that names the owner (the sheet's
                        feed); the rest is counted as sheet_dropped (DIVE-11004)
      EXIT CODE IS THE ARTIFACT, NOT THE ATTEMPT (DIVE-3711): a pass whose every
      attempted distillation FAILED wrote nothing and exits 6 (auth required —
      the usual cause is a CLI that is not logged in for this user). A partial
      failure, or a pass that legitimately found nothing durable, still exits 0.
      In --json, `ok` mirrors that. Read the atom count, never the exit code, if
      what you want to know is whether anything was produced.
      REGROWTH CONTROL (DIVE-4284): every pass re-checks MEMORY.md against the
      loader limit and RE-INVOKES `memory router --write` when it is over —
      unconditionally, not only when atoms were written, because the growth comes
      from `memory add` between passes. Hand-written lines between the
      router:keep markers survive; nothing is deleted; the old index is backed
      up. An index the router cannot bring under the limit is LOUD on stderr and
      carried in --json (`index_over_limit`, `index_rerouted`,
      `index_still_over_limit`) — it is never silently retried away. Without this
      the router was a one-shot: the DIVE-4222 compaction was 30-91% regrown 4.5
      hours later. --dry-run reports what it WOULD re-route and touches nothing.
      Idempotent: a ledger (.consolidated.tsv beside the store) records each
      (session, byte count), and `add` refuses a slug that already exists — so a
      re-run is a no-op even if the ledger is lost.
      A session that GREW after it was distilled is read from where the last
      pass stopped, not from the top, and the distiller is handed the atoms
      already written from that session with the instruction not to restate
      them. "Already written" counts the session's OWN atoms too, not only this
      pass's: ones stamped `run:<session>` or `originSessionId: <session>`, and
      ones the transcript's tool calls wrote (a file name or a `memory add
      --name=`). Before DIVE-712 an atom the live session saved by hand was
      invisible here and came back under a new slug. Before this, a session
      that grew by 1 KB was re-distilled whole and the model picked a new slug
      for the same fact, which `add` cannot catch. --force still reads the
      whole transcript. --json counts these as `processed_continued`.
      Writes to YOUR OWN store only. There is deliberately no --store: an
      auto-extractor must not be able to publish to the shared wiki (DIVE-481
      deny-default). Publishing stays a curated act.
      SCHEDULED FOR YOU — you do not have to wire this up. The heartbeat tick
      (the one root cron every box already has) runs ONE bounded pass per seat
      every 6h, as that seat's own user. Off: MEMORY_CONSOLIDATE=off. Retune:
      MEMORY_CONSOLIDATE_EVERY_MIN. Run it by hand any time; it is idempotent.
      COST — it spends YOUR model quota, so the number is stated, not implied.
      Measured 2026-08-20, default `claude --print` distiller, one ~300KB
      transcript at --max-chars=20000: $0.244 cold-cache, $0.081 warm, ~35s,
      ~2.5k output tokens. The scheduled cadence bounds that to <=4 calls per
      seat per day, and a seat with no NEW finished transcript costs $0 (the
      ledger short-circuits before the distiller is ever invoked). Lower it
      further with --max-chars, or point --distiller at a cheaper model.

  5dive memory size [--agent=<name>|--all] [--root=<dir>] [--strict] [--json]
      Bytes / limit / over-or-under for every always-loaded MEMORY.md. The one
      number nothing on the box used to print: an index PAST the loader limit is
      loaded with its TAIL dropped and no error, which is how a 367 KB index sat
      on one seat for weeks (DIVE-4222). Reports every store under the home, not
      just the one `consolidate` picks — a seat loads whichever matches its cwd.
        --all     every seat on the box (per-user 0600: root, else the others
                  are reported UNREADABLE, never counted as under)
        --strict  exit 3 if any index is over the limit or unreadable, so a cron
                  line or a check can branch on it. Default exit is 0: a read is
                  a read.
      The limit is the loader's, 24400 B (override: FIVEDIVE_MEMORY_INDEX_LIMIT).
      The router regenerates to a LOWER budget, 20000 B (override:
      FIVEDIVE_MEMORY_ROUTER_BUDGET), so a fresh index has headroom before it is
      over anything again — the two numbers are not the same number.

  5dive memory check [--roots=a,b] [--store=all|mine|wiki] [--agent=<name>]
                     [--slug=<slug>]... [--timeout=SEC] [--dry-run] [--json]
      Run every atom's authored `check:` command and report which facts no
      longer re-derive. It STAMPS `check_status`, `checked_at` and `check_rc`
      into the frontmatter — that is the point of the pass, and it is what makes
      the flag two-way: a fact whose check goes green again is stamped `fresh`
      and stops being demoted. `--dry-run` looks without touching anything.
        exit 0  every check that RAN came back green
        exit 1  at least one fact went `stale` (its check ran and went red)
      A red check means THE FACT IS WRONG **OR THE CHECKER IS** — so `stale` is
      a flag for a human/agent to adjudicate, never a verdict. Recall demotes a
      stale fact and says so; it is never hidden, and NOTHING here deletes a
      memory. A checker that could not RUN (timeout, command not found, not
      executable, or shell text the parser rejects) is `unknown`, NOT stale — an instrument failure and a false fact are the same
      shape from the outside, and folding them together is how a janitor starts
      deleting true facts. Checks run read-only, with a timeout (default 20s),
      one at a time, under your own uid.

  5dive memory truth on|off|status|run [--log=<path>] [--timeout=SEC] [--dry-run] [--json]
      MEMORY-TRUTH PILOT (DIVE-5816), per seat. `on` writes the switch file
      ~/.config/5dive/memory-truth for THIS seat only; with it absent every
      other verb behaves exactly as before. While it is on:
        - `memory add` (own store) with no --check gets valid_to = today+60d,
          and `consolidate` atoms get today+30d — every new fact either
          re-derives itself or expires;
        - search, get and the MEMORY.md router say "may be outdated" on an
          expired or check-red atom (a pinned router line carries the flag).
      `run` (nightly, as the seat): backfills valid_to = the atom's own date
      +60d onto every atom with no check and no expiry (mtime kept, nothing
      deleted), runs `memory check` on the seat's own stores (never the wiki),
      re-flags MEMORY.md in place, and appends ONE line to --log (default
      /var/lib/5dive/memory-truth/<seat>.log): fresh / stale / unknown /
      expired / no_check counts. It refuses on a seat where the pilot is off.

  5dive memory doctor [--roots=a,b] [--agent=<name>] [--code-root=<dir>] [--json]
      Hygiene pass over the memory store(s): index drift (MEMORY.md vs files on
      disk), dangling [[wiki-links]], stale source refs (file:line no longer in
      the codebase), near-duplicate memories, and dangling structural
      evidence back-refs (--evidence file: targets). Also runs inside the
      `memory` category of `5dive doctor` for the whole box.

  5dive memory history [<slug>] [--store=mine|wiki] [--agent=<name>] [--limit=N]
                       [--at=<rev>]
      Every store keeps a LOCAL edit-by-edit history (DIVE-9741): a git repo
      inside the store, never pushed, private exactly as the store is. With no
      slug: the store's newest revisions. With a slug: that memory's revisions,
      even if it has since been deleted. --at=<rev> prints its wording then.
  5dive memory restore <slug> --at=<rev> [--store=mine|wiki]
      Bring back an old wording. A NEW revision, never a rewrite: the current
      wording is snapshotted first, so a restore can itself be undone.
  5dive memory snapshot [--store=mine|wiki|all] [--message=<why>]
      Commit whatever changed now. add/consolidate/router/restore commit on
      their own and the heartbeat snapshots every store hourly; this is for a
      hand edit you want recorded at once. Text files only, each under
      MEMORY_HISTORY_MAX_KB (8192); MEMORY_HISTORY=off stops all commits.
  5dive memory sheet on|off|refresh|add|show|ls <seat>
      Run a seat on a short sheet of its owner's corrections (at most 30
      lines, refreshed by itself) instead of loading its stored memory.
      The files stay on disk. See: 5dive memory sheet --help (DIVE-11003)

Searches the agent's own ~/.claude/projects/*/memory stores (+ the shared wiki
when present) unless --roots/--store/--agent narrow it.
EOF
}

# DIVE-4284 — the two numbers, in one place, because they are NOT the same number
# and conflating them is what made the DIVE-4222 compaction a one-shot.
#
#   LIMIT  = the loader's ceiling on an always-loaded file. Past it the harness
#            drops the TAIL and says nothing, so the oldest atoms in the index
#            stop existing with no error line anywhere. It is a property of the
#            loader, not a preference.
#   BUDGET = what `memory router` regenerates TO. Deliberately under the limit,
#            so a freshly-routed index has headroom to absorb the next few
#            `memory add` appends before it is over anything.
#
# Measured (DIVE-4222, 2026-09-10): main's index was router-generated on
# 2026-09-03 under this same 20,000 B budget and reached 50,569 B seven days
# later purely through post-generation appends the router never saw again. A
# correct initial budget is therefore not a control; something has to re-check.
_MEM_INDEX_LIMIT_DEFAULT=24400
_MEM_ROUTER_BUDGET_DEFAULT=20000

# Both overridable for tests and for a box whose loader limit differs. A junk
# override falls back to the default rather than disabling the check — an
# unparseable limit must never read as "no limit".
_memory_index_limit() {
  local v="${FIVEDIVE_MEMORY_INDEX_LIMIT:-$_MEM_INDEX_LIMIT_DEFAULT}"
  [[ "$v" =~ ^[0-9]+$ ]] && [ "$v" -gt 0 ] || v="$_MEM_INDEX_LIMIT_DEFAULT"
  printf '%s\n' "$v"
}
_memory_router_budget() {
  local v="${FIVEDIVE_MEMORY_ROUTER_BUDGET:-$_MEM_ROUTER_BUDGET_DEFAULT}"
  [[ "$v" =~ ^[0-9]+$ ]] && [ "$v" -gt 0 ] || v="$_MEM_ROUTER_BUDGET_DEFAULT"
  printf '%s\n' "$v"
}

# DIVE-5816 — the memory-truth PILOT, one seat at a time. Baseline on the pilot
# seat (agent-marketing, 2026-10-07): 927 atoms, 2 with a `check:`, 0 with a
# `valid_to`, so nothing in recall could ever say a fact had gone out of date.
# With the switch ON for a seat:
#   - `memory add` to the own store with no --check (and no --valid-to) gets
#     valid_to = today + 60d — `--no-check` alone is not enough there;
#   - `memory consolidate` atoms get valid_to = today + 30d;
#   - search / get / the MEMORY.md router say "may be outdated" on an expired or
#     check-red atom, where the seat actually reads it;
#   - `memory truth run` (nightly) backfills, checks and logs one line.
# The switch is a FILE in the seat's own home, not an env var, because the
# heartbeat runs consolidate under `sudo -u <seat> -H` with a scrubbed
# environment — an env var on the seat's unit would never reach it. With the
# file absent every verb behaves byte-for-byte as before.
_MEM_TRUTH_ADD_DAYS=60
_MEM_TRUTH_CONSOLIDATE_DAYS=30
_memory_truth_switch() { printf '%s\n' "$HOME/.config/5dive/memory-truth"; }
_memory_truth_on() { [ -f "$(_memory_truth_switch)" ]; }
_memory_date_plus() { date -u -d "$1 +$2 days" +%F; }

# Root helpers (DIVE-897): own stores, another agent's stores, the shared wiki.
# Each emits a comma-separated list (may be empty).
_memory_own_roots() {
  # $1 (optional) = an agent short name — that agent's home instead of ours.
  # Per-user memory dirs are 0600, so another agent's store only resolves for
  # root; a non-root caller gets an empty list (the caller errors clearly).
  local base="$HOME" roots=() d
  if [ -n "${1:-}" ]; then
    base="/home/agent-$1"
    [ -d "$base" ] || base="/home/$1"   # the main `claude` user has no agent- prefix
  fi
  for d in "$base"/.claude/projects/*/memory; do
    [ -d "$d" ] && [ -r "$d" ] && roots+=("$d")
  done
  local IFS=,; echo "${roots[*]}"
}

# DIVE-9653 — which agent CLI this seat runs, so a Codex seat gets the same
# store and the same consolidation a Claude seat does. Order: the caller's
# explicit answer (`consolidate --harness=`, which the heartbeat passes from the
# registry it already holds), then the registry entry for this unix user (group
# claude can read it), then the shape of the home: a ~/.codex and no
# ~/.claude/projects is a Codex seat that has never had a 5dive store.
_MEM_HARNESS=""
_memory_seat_harness() {
  [ -n "${_MEM_HARNESS:-}" ] && { printf '%s\n' "$_MEM_HARNESS"; return 0; }
  local me t=""
  me=$(id -un 2>/dev/null) || me=""; me="${me#agent-}"
  if [ -n "$me" ] && [ -r "${REGISTRY:-/var/lib/5dive/agents.json}" ] && command -v jq >/dev/null 2>&1; then
    t=$(jq -r --arg n "$me" '.agents[$n].type // empty' "${REGISTRY:-/var/lib/5dive/agents.json}" 2>/dev/null) || t=""
  fi
  if [ -z "$t" ] && [ -d "$HOME/.codex" ] && [ ! -e "$HOME/.claude/projects" ]; then
    t=codex
  elif [ -z "$t" ] && [ -d "$HOME/.gemini/antigravity-cli" ] && [ ! -e "$HOME/.claude/projects" ]; then
    t=antigravity
  fi
  printf '%s\n' "${t:-claude}"
}

# The seat's own store: the dir that has a MEMORY.md index, else the first one.
# `add`, `consolidate` and `doctor` agree on it through this one function.
# A Claude seat's own CLI makes the store, so finding none there is an answer
# ("never booted"), not a gap to fill. A Codex or Antigravity seat has nothing
# that ever will (DIVE-9653, DIVE-10826): every `memory add` refused and every
# heartbeat pass filed it as "no store", while seeding and proactive already
# wrote into this same path for every type (DIVE-990, DIVE-4923). So on Codex
# and Antigravity the store is made here.
_memory_own_store() {
  local d dir=""
  for d in "$HOME"/.claude/projects/*/memory; do
    [ -d "$d" ] || continue
    [ -z "$dir" ] && dir="$d"
    [ -f "$d/MEMORY.md" ] && { dir="$d"; break; }
  done
  if [ -z "$dir" ]; then
    case "$(_memory_seat_harness)" in
      codex|antigravity) dir=$(_memory_make_codex_store) || dir="" ;;
    esac
  fi
  [ -n "$dir" ] || return 1
  printf '%s\n' "$dir"
}

# Make a Codex seat's store at ~/.claude/projects/<workdir slug>/memory — the
# same slug `agent create --inherit-memory` seeds into, so a later seed merges
# with it rather than starting a second store. Never as root (root has no seat
# home to make it in), never through a link, private to the seat.
_memory_make_codex_store() {
  [ "$(id -u)" -ne 0 ] || return 1
  local me w="" slug d p
  me=$(id -un 2>/dev/null) || me=""; me="${me#agent-}"
  if [ -n "$me" ] && [ -r "${REGISTRY:-/var/lib/5dive/agents.json}" ] && command -v jq >/dev/null 2>&1; then
    w=$(jq -r --arg n "$me" '.agents[$n].workdir // empty' "${REGISTRY:-/var/lib/5dive/agents.json}" 2>/dev/null) || w=""
  fi
  if [ -z "$w" ] && declare -F box_projects_root >/dev/null 2>&1; then
    w=$(box_projects_root 2>/dev/null) || w=""
  fi
  [ -n "$w" ] || w="${DEFAULT_WORKDIR:-/home/claude/projects}"
  slug=$(printf '%s' "$w" | sed 's:/:-:g')
  d="$HOME/.claude/projects/$slug/memory"
  for p in "$HOME/.claude" "$HOME/.claude/projects" "$HOME/.claude/projects/$slug" "$d" "$d/MEMORY.md"; do
    [ -L "$p" ] && return 1
  done
  ( umask 077; mkdir -p -- "$d" ) || return 1
  [ -e "$d/MEMORY.md" ] || printf '# Memory index\n\n' > "$d/MEMORY.md" || return 1
  printf '%s\n' "$d"
}

# DIVE-4128: the shared team wiki root. This used to test ONLY the two paths
# where OUR fleet keeps it — the product repo's `community/wiki` checkout — so
# on a customer box it resolved to "" and every consumer degraded SILENTLY:
# `memory add --store=wiki` refused, `_memory_default_roots` fell back to
# own-stores-only (so every seat's atoms stayed 0600-private and no teammate
# could search them), and `agent create --inherit-memory=wiki` seeded 0 files
# while REPORTING SUCCESS. Measured on a v0.28.0 customer box: one seat with
# 119 private atoms, the other three with 0, every agent booted cold.
#
# Precedence, and why:
#   $FIVEDIVE_WIKI_ROOT   explicit override — tests, and a box that keeps its
#                         wiki somewhere else. Honoured even if it does not
#                         exist yet is NOT the behaviour: an override naming a
#                         missing dir is the same "no wiki here" as any other,
#                         and reporting one that isn't there is the defect this
#                         row exists to remove.
#   /var/lib/5dive/wiki   THE per-box shared wiki, provisioned by install.sh at
#                         install and upgrade (upgrade since DIVE-9481; before
#                         it, boxes installed pre-09-10 never got one) as
#                         2775 root:claude — setgid so a
#                         page written by any seat keeps the shared group, and
#                         group-writable so every seat can publish, not just
#                         read. This is the root customer boxes have.
#   .../community/wiki    our own fleet, where the wiki IS a git-tracked
#                         directory in the product repo. Kept as fallbacks so
#                         nothing on the fleet moves under us — and install.sh
#                         deliberately does NOT provision the box root on a box
#                         that has this checkout, so the fleet keeps publishing
#                         into git rather than into a second, untracked copy.
#
# DIVE-9537: the box root is ${STATE_DIR}/wiki — the same expression install.sh
# provisions — so a harness with a scratch STATE_DIR grades the real rung.
_memory_wiki_root() {
  local d
  for d in "${FIVEDIVE_WIKI_ROOT:-}" "${STATE_DIR:-/var/lib/5dive}/wiki" \
           "$(_memory_fleet_wiki_dir)"; do
    [ -n "$d" ] || continue
    [ -d "$d" ] && { echo "$d"; return 0; }
  done
  echo ""
}

# DIVE-9537: a community/wiki the box's own agents already write into. DIVE-9315
# swapped the literal <workdir>/5dive/community/wiki for <projects-root>/
# community/wiki, and projects-root on a box without the devteam plugin is the
# bare workdir — so boxes whose seats had written hundreds of pages into
# projects/5dive/community/wiki (exact-swallow, teal-fox) resolved NO wiki,
# while install.sh, seeing that legacy dir, skipped provisioning the box root.
# Every dir install.sh's _fleet_wiki_dir can find is a rung here too (graded by
# tests/shared_wiki_fleet_path_unit.sh), so "the installer skipped the box root"
# always implies "the resolver finds a wiki". No page moves.
_memory_fleet_wiki_dir() {
  local d w="${DEFAULT_WORKDIR:-/home/claude/projects}"
  for d in "$(box_projects_root)/community/wiki" \
           "$w/community/wiki" "$w/5dive/community/wiki"; do
    [ -d "$d" ] && { echo "$d"; return 0; }
  done
  echo ""
}

# Default search roots: own stores + wiki (the pre-scoping behavior).
_memory_default_roots() {
  local own wiki
  own=$(_memory_own_roots)
  wiki=$(_memory_wiki_root)
  if [ -n "$own" ] && [ -n "$wiki" ]; then echo "$own,$wiki"
  else echo "${own}${wiki}"
  fi
}

# Scoping (DIVE-897): resolve roots from --store/--agent unless --roots wins.
# --agent reads another agent's per-user store — 0600, so root only; the
# sanctioned cross-agent path is the shared wiki (agents PUBLISH there via
# `memory add --store=wiki`; private stores stay private, deny-by-default per
# the DIVE-481 distillation-gate posture).
# DIVE-3821: lifted out of `search` verbatim so `get` and `router` resolve the
# SAME roots — a fetch that could not see what the index row came from is not a
# second stage, it is a second store.
# $1=store  $2=agent  $3=explicit --roots (wins when non-empty)
_memory_resolve_roots() {
  local store="$1" agent="$2" roots="$3"
  if [ -z "$roots" ]; then
    local own="" wiki=""
    if [ -n "$agent" ]; then
      [ "$store" = "wiki" ] && fail "$E_USAGE" "--agent scopes a private store; it can't combine with --store=wiki"
      own=$(_memory_own_roots "$agent")
      [ -n "$own" ] || fail "$E_PERMISSION" "can't read agent '$agent''s memory store (per-user 0600 — run as root, or search the shared wiki instead)"
      [ "$store" = "all" ] && wiki=$(_memory_wiki_root)
    else
      [ "$store" != "wiki" ] && own=$(_memory_own_roots)
      [ "$store" != "mine" ] && wiki=$(_memory_wiki_root)
      [ "$store" = "wiki" ] && [ -z "$wiki" ] && fail "$E_NOT_FOUND" "no shared wiki on this box (community/wiki)"
    fi
    if [ -n "$own" ] && [ -n "$wiki" ]; then roots="$own,$wiki"; else roots="${own}${wiki}"; fi
  fi
  [ -n "$roots" ] || fail "$E_NOT_FOUND" "no memory stores found for this user (looked in ~/.claude/projects/*/memory); name whose store to read with --agent=<agent>, or point at one with --roots=<dir>"
  echo "$roots"
}

_memory_search() {
  # DIVE-3821: two-stage recall. --index returns INDEX ROWS (slug + the
  # one-line description + score), one per FILE, with no bodies — the cheap
  # first stage. `memory get <slug>...` is the second stage and fetches the
  # full bodies for the handful of slugs that were actually chosen.
  local query="" limit=8 limit_set=0 maxtok=1500 roots="" store="all" agent="" index=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --limit=*)      limit="${1#*=}"; limit_set=1 ;;
      --index)        index=1 ;;
      --index=*)      case "${1#*=}" in 1|true|yes) index=1 ;; 0|false|no) index=0 ;; *) fail "$E_VALIDATION" "--index takes no value (or 1|0)" ;; esac ;;
      --max-tokens=*) maxtok="${1#*=}" ;;
      --roots=*)      roots="${1#*=}" ;;
      --store=*)      store="${1#*=}" ;;
      --agent=*)      agent="${1#*=}" ;;
      -h|--help)      _memory_usage; return 0 ;;
      --*)            fail "$E_USAGE" "memory search: unknown flag: $1" ;;
      *)              [ -z "$query" ] && query="$1" || query="$query $1" ;;
    esac
    shift
  done
  [ -n "$query" ] || { _memory_usage; fail "$E_USAGE" "memory search: a query is required"; }
  # An index row costs ~30 tokens against ~130 for a snippet, so the first
  # stage can afford to be WIDER: the whole point is to see enough candidates
  # to choose between them. Only the defaults move; an explicit --limit wins.
  if [ "$index" -eq 1 ] && [ "$limit_set" -eq 0 ]; then limit=25; fi
  require_node "memory search"
  case "$store" in all|mine|wiki) : ;; *) fail "$E_VALIDATION" "bad --store '$store' (all | mine | wiki)" ;; esac
  if [ -n "$roots" ] && { [ "$store" != "all" ] || [ -n "$agent" ]; }; then
    fail "$E_USAGE" "--roots overrides scoping — don't combine it with --store/--agent"
  fi
  roots="$(_memory_resolve_roots "$store" "$agent" "$roots")"

  local js; js="$(mktemp -t 5dive-memsearch.XXXXXX.mjs)" || fail "$E_GENERIC" "mktemp failed"
  # shellcheck disable=SC2064
  trap "rm -f '$js'" RETURN
  cat > "$js" <<'MEMJS'
// DIVE-726 Phase 1a — BM25 lexical read-path over the markdown memory stores.
// Section-chunked (by md heading) for provenance; YAML frontmatter stripped with
// the description kept as each chunk's lead; token-ceilinged output. Zero deps.
import fs from "node:fs";
import path from "node:path";
const argv = process.argv.slice(2);
const query = argv.find((a) => !a.startsWith("--")) ?? "";
const opt = (k, d) => { const h = argv.find((a) => a.startsWith(`--${k}=`)); return h ? h.slice(k.length + 3) : d; };
const LIMIT = Number(opt("limit", 8));
const MAX_TOKENS = Number(opt("max-tokens", 1500));
const ROOTS = String(opt("roots", "")).split(",").filter(Boolean);
const INDEX = String(opt("index", "0")) === "1";   // DIVE-3821 stage 1: rows, not bodies
const TODAY = new Date().toISOString().slice(0, 10);   // DIVE-1024: expiry compare
const TRUTH = String(opt("truth", "0")) === "1";   // DIVE-5816 pilot seat: say "may be outdated"
const estTokens = (s) => Math.ceil(s.length / 4);
const STOP = new Set("a an and are as at be but by for from has have if in into is it its of on or that the their then there these this to was were will with you your our we".split(" "));
// DIVE-8108: words are Unicode letters/marks/digits, not a-z0-9 — an
// ASCII-only class turned every Cyrillic or Chinese word into a space, so a
// query in the owner's language scored nothing and read as "no such fact".
// Han/Kana/Hangul are written without spaces, so a run of them becomes
// overlapping character bigrams ("发布清单" → 发布 布清 清单) on both sides; a
// lone CJK character stays a one-character token (it is a word on its own).
const CJK_RUN = /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}]+/u;
const PIECES = /([\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}]+)|([^\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}]+)/gu;
const tokenize = (s) => {
  const out = [];
  for (const w of s.toLowerCase().replace(/`[^`]*`/g, " ").split(/[^\p{L}\p{M}\p{N}]+/u)) {
    if (!w) continue;
    if (!CJK_RUN.test(w)) { if ([...w].length > 1 && !STOP.has(w)) out.push(w); continue; }
    for (const m of w.matchAll(PIECES)) {
      if (m[1]) { const cs = [...m[1]]; if (cs.length === 1) out.push(cs[0]); else for (let i = 0; i + 1 < cs.length; i++) out.push(cs[i] + cs[i + 1]); }
      else if ([...m[2]].length > 1 && !STOP.has(m[2])) out.push(m[2]);
    }
  }
  return out;
};
const isCJK = (t) => CJK_RUN.test(t);
function mdFiles(root) {
  const out = [];
  const walk = (d) => {
    let ents; try { ents = fs.readdirSync(d, { withFileTypes: true }); } catch { return; }
    for (const e of ents) { const full = path.join(d, e.name); if (e.isDirectory()) walk(full); else if (e.isFile() && e.name.endsWith(".md")) out.push(full); }
  };
  walk(root); return out;
}
// DIVE-1024: pull a single scalar field out of a YAML frontmatter block.
function fmField(fm, k) { const m = new RegExp(`^\\s*${k}:\\s*["']?(.+?)["']?\\s*$`, "m").exec(fm); return m ? m[1].trim() : ""; }
function chunk(file) {
  let text; try { text = fs.readFileSync(file, "utf-8"); } catch { return []; }
  const fm = /^---\n([\s\S]*?)\n---\n?/.exec(text);
  let front = "";
  // DIVE-1024 lifecycle envelope, parsed once per file and carried on each chunk.
  let meta = { name: path.basename(file).replace(/\.md$/, ""), validTo: "", confidence: "", supersedes: "", checkStatus: "", checkedAt: "", noCheck: "" };
  if (fm) {
    const desc = /^description:\s*["']?(.+?)["']?\s*$/m.exec(fm[1]); if (desc) front = desc[1].replace(/^>\s*/, "").trim();
    meta = {
      name: fmField(fm[1], "name") || fmField(fm[1], "title") || meta.name,
      validTo: fmField(fm[1], "valid_to"),
      confidence: fmField(fm[1], "confidence").toLowerCase(),
      supersedes: fmField(fm[1], "supersedes"),
      checkStatus: fmField(fm[1], "check_status").toLowerCase(),
      checkedAt: fmField(fm[1], "checked_at"),
      noCheck: fmField(fm[1], "no_check"),
    };
    text = text.slice(fm[0].length);
  }
  const lines = text.split("\n");
  const chunks = [];
  let cur = { heading: path.basename(file), body: [] };
  for (const line of lines) {
    const m = /^(#{1,6})\s+(.*)$/.exec(line);
    if (m) { if (cur.body.join("").trim()) chunks.push(cur); cur = { heading: m[2].trim(), body: [] }; }
    else cur.body.push(line);
  }
  if (cur.body.join("").trim()) chunks.push(cur);
  return chunks.map((c, i) => { let t = c.body.join("\n").trim(); if (i === 0 && front) t = `${front}\n\n${t}`; return { file, heading: c.heading, text: t, m: meta }; }).filter((c) => c.text.length > 0);
}
const docs = [];
for (const root of ROOTS) for (const f of mdFiles(root)) docs.push(...chunk(f));
// DIVE-1024: any slug named in some fact's `supersedes` is stale → demote it.
const superseded = new Set(docs.map((d) => d.m && d.m.supersedes).filter(Boolean));
const CONF_MULT = { low: 0.5, medium: 0.85, high: 1, "": 1 };
// Multiplicative demotion (never removal): expired/superseded/low-confidence
// facts still surface, ranked lower, with a visible flag. Absent fields = 1x.
// DIVE-10026: a fact nobody checked (confidence: low, or a no_check: reason, which
// is what the distiller and `memory add --no-check` write) must not read like a
// checked one. It leads its row with the tag below, at the same rank as before.
const UNCHECKED = "UNCHECKED, treat as a lead";
const isUnchecked = (m) => !!m && (m.confidence === "low" || !!m.noCheck);
function lifecycle(m) {
  let mult = 1; const flags = [];
  if (!m) return { mult, flags, unchecked: false };
  // DIVE-5816: on a pilot seat the two flags that mean "this may no longer be
  // true" say so in words; the ranking is unchanged.
  if (m.validTo && m.validTo < TODAY) { mult *= 0.3; flags.push(TRUTH ? `⚠ may be outdated (expired ${m.validTo})` : `⚠ expired ${m.validTo}`); }
  if (superseded.has(m.name)) { mult *= 0.2; flags.push("⤴ superseded"); }
  const cm = CONF_MULT[m.confidence] ?? 1; if (cm < 1) { mult *= cm; if (m.confidence !== "low") flags.push(`confidence:${m.confidence}`); }
  // DIVE-3885: a fact whose authored check went RED. Demoted and flagged, never
  // hidden and never deleted — the check may be the thing that broke, not the
  // fact. `unknown` (the checker could not run) is flagged at full rank: an
  // instrument failure is not evidence about the claim.
  if (m.checkStatus === "stale") { mult *= 0.4; const r = `check red${m.checkedAt ? ` ${m.checkedAt}` : ""}`; flags.push(TRUTH ? `⚠ may be outdated (${r})` : `⚠ ${r}`); }
  else if (m.checkStatus === "unknown") { flags.push("? check did not run"); }
  return { mult, flags, unchecked: isUnchecked(m) };
}
if (!query) { console.error('usage: memory search "<query>"'); process.exit(2); }
// DIVE-8108: a query with nothing to match on is a usage error, never a
// well-formed empty result — the router teaches that an empty result means
// the fact does not exist, so a silent zero here is a false negative.
const qToks = [...new Set(tokenize(query))];
if (qToks.length === 0) process.exit(3);   // the shell side reports it through fail (E_USAGE)
if (docs.length === 0) { console.log("(no markdown found in the given roots)"); process.exit(0); }
const k1 = 1.5, b = 0.75;
const docTokens = docs.map((d) => tokenize(`${d.heading} ${d.text}`));
const avgdl = docTokens.reduce((s, t) => s + t.length, 0) / docTokens.length;
const df = new Map();
for (const toks of docTokens) for (const t of new Set(toks)) df.set(t, (df.get(t) ?? 0) + 1);
const N = docs.length;
const idf = (t) => Math.log(1 + (N - (df.get(t) ?? 0) + 0.5) / ((df.get(t) ?? 0) + 0.5));
const docTf = docTokens.map((toks) => { const tf = new Map(); for (const t of toks) tf.set(t, (tf.get(t) ?? 0) + 1); return tf; });
const rank = (terms) => docs.map((d, i) => {
  const toks = docTokens[i]; const tf = docTf[i];
  let score = 0;
  for (const qt of terms) { const f = tf.get(qt) ?? 0; if (!f) continue; score += idf(qt) * (f * (k1 + 1)) / (f + k1 * (1 - b + b * (toks.length / avgdl))); }
  const lc = lifecycle(d.m);
  return { ...d, score: score * lc.mult, flags: lc.flags, unchecked: lc.unchecked };
}).filter((d) => d.score > 0).sort((a, b) => b.score - a.score);
let scored = rank(qToks);
// DIVE-8108: inflected languages. "стоянк" is a stem; the facts say
// "стоянка"/"стоянки". Only when the exact terms score NOTHING, retry once with
// every indexed word that starts with a query word of 4+ characters (or a lone
// CJK character). An exact hit always wins, so Latin ranking never moves.
let PREFIX = false;
if (scored.length === 0) {
  const stems = qToks.filter((t) => [...t].length >= 4 || ([...t].length === 1 && isCJK(t)));
  const expanded = stems.length ? [...df.keys()].filter((v) => stems.some((s) => v !== s && v.startsWith(s))) : [];
  if (expanded.length) { scored = rank(expanded); PREFIX = scored.length > 0; }
}
const how = PREFIX ? "BM25, words starting with the query" : "BM25";
const home = process.env.HOME || "";
// DIVE-3821: the description is what stage 1 shows, so carry it per-file. The
// chunker folds it into chunk 0's text; re-read it here rather than parse the
// snippet back out.
function describe(file) {
  let text; try { text = fs.readFileSync(file, "utf-8"); } catch { return ""; }
  const fm = /^---\n([\s\S]*?)\n---\n?/.exec(text);
  if (fm) {
    const d = /^description:\s*["']?(.+?)["']?\s*$/m.exec(fm[1]);
    if (d) return d[1].replace(/^>\s*/, "").trim();
  }
  // No frontmatter (the wiki has such pages): first non-heading prose line.
  for (const l of text.split("\n")) {
    const t = l.trim();
    if (!t || t.startsWith("#") || t.startsWith("---") || t.startsWith("|")) continue;
    return t;
  }
  return "";
}
function slugOf(d) { return (d.m && d.m.name) || path.basename(d.file).replace(/\.md$/, ""); }
const rel = (f) => f.replace(`${home}/.claude/projects/`, "").replace(/^-home[^/]*\/memory\//, "memory/").replace(`${home}/projects/5dive/`, "").replace(`${process.env.FIVE_PROJECTS_ROOT || "/nonexistent"}/`, "");
let used = 0, shown = 0;
if (INDEX) {
  // Stage 1: one row per FILE (best-scoring chunk wins), no bodies. Ranking is
  // the same BM25 + lifecycle demotion — only the RENDERING changes, so a row
  // and its body can never disagree about which fact ranked where.
  const best = new Map();
  for (const d of scored) {
    const k = d.file;
    const prev = best.get(k);
    if (!prev || d.score > prev.score) best.set(k, d);
  }
  const rows = [...best.values()].sort((a, b) => b.score - a.score);
  console.log(`\n🔎 "${query}"  —  ${rows.length} file(s) across ${N} chunks (${how} index rows, ≤${MAX_TOKENS} tok)\n`);
  for (const d of rows) {
    if (shown >= LIMIT) break;
    const slug = slugOf(d);
    let desc = describe(d.file);
    if (desc.length > 160) desc = desc.slice(0, 160) + " …";
    const flags = d.flags && d.flags.length ? "  [" + d.flags.join(" · ") + "]" : "";
    // The full path is NOT printed: it is ~20 tokens of the ~40 a row costs and
    // it is recoverable from the slug through `memory get`. What a chooser
    // actually needs from it is which STORE the fact came from — a wiki page is
    // shared, an own atom is private — so the row keeps that and drops the rest.
    const src = /community\/wiki\//.test(d.file) ? "wiki" : "mine";
    const line = `[${d.score.toFixed(2)}] ${d.unchecked ? `${UNCHECKED} · ` : ""}${slug}  ·${src}${flags}\n      ${desc || "(no description)"}`;
    const cost = estTokens(line);
    if (used + cost > MAX_TOKENS && shown > 0) break;
    used += cost; shown++;
    console.log(line);
  }
  console.log(`\n— ${shown}/${rows.length} rows, ~${used} tokens. Fetch the ones you want:\n    5dive memory get <slug> [<slug>...]\n`);
  process.exit(0);
}
console.log(`\n🔎 "${query}"  —  ${scored.length} hits across ${N} chunks / ${new Set(docs.map((d) => d.file)).size} files (${how}, ≤${MAX_TOKENS} tok)\n`);
for (const d of scored) {
  if (shown >= LIMIT) break;
  const snippet = d.text.length > 500 ? d.text.slice(0, 500) + " …" : d.text;
  const cost = estTokens(snippet);
  if (used + cost > MAX_TOKENS && shown > 0) break;
  used += cost; shown++;
  console.log(`[${d.score.toFixed(2)}] ${d.unchecked ? `${UNCHECKED} · ` : ""}${rel(d.file)}  ›  ${d.heading}${d.flags && d.flags.length ? "  [" + d.flags.join(" · ") + "]" : ""}`);
  console.log(snippet.split("\n").map((l) => "    " + l).join("\n"));
  console.log("");
}
console.log(`— shown ${shown}/${scored.length} hits, ~${used} tokens —`);
MEMJS
  local truth=0; _memory_truth_on && truth=1
  local rc=0
  FIVE_PROJECTS_ROOT="$(box_projects_root)" node "$js" "$query" --limit="$limit" --max-tokens="$maxtok" --roots="$roots" --index="$index" --truth="$truth" || rc=$?
  # DIVE-8108: exit 3 = the query has no searchable words. Said through fail
  # so the CLI names it, never as a silent empty result.
  [ "$rc" -eq 3 ] && fail "$E_USAGE" "memory search: no searchable words in the query \"$query\" (only punctuation, symbols or very common words) — search with a word the fact itself would use"
  return "$rc"
}

# memory add — the write/compile path (DIVE-897, DIVE-726 Phase 1b).
# Deterministic half of "compile before you close": the AGENT authors the body
# (that's LLM work, guided by the compile-knowledge skill); this command gives
# it one mechanical, provenance-stamped, tripwired way to persist it. Writing
# to --store=wiki is the PUBLISH path that makes a fact fleet-searchable —
# cross-agent recall happens by publishing here, never by opening the 0600
# per-agent stores (deny-by-default, same posture as the DIVE-481 gate).
# _memory_emit_evidence <indent> [ref...] — emit the structural evidence list as
# YAML. Values are double-quoted (a cmd: ref carries arbitrary shell text).
_memory_emit_evidence() {
  local indent="$1"; shift
  [ $# -gt 0 ] || return 0
  printf '%sevidence:\n' "$indent"
  local r
  for r in "$@"; do
    printf '%s  - "%s"\n' "$indent" "$(printf '%s' "$r" | sed 's/\\/\\\\/g; s/"/\\"/g')"
  done
}

# _memory_dedup_warn <target-file> <store-dir> — DIVE-3106 write-time dedup.
# ADVISORY ONLY, by lodar's constraint (2026-08-09): `memory add` already carries
# one load-bearing refusal (the secret tripwire) and a second refusal on the same
# verb would make compiling feel adversarial — a duplicate memory is cheaper than
# a false refusal on a write path. So: warn on stderr, exit 0, always.
# Same Jaccard-over-body-words shape as the doctor's near-dup check, so the two
# agree. Body arrives on stdin. python3 absent (customer boxes) = silently skip.
# NOTE the body arrives as a FILE, not on stdin. The heredoc that carries this
# program IS python3's stdin, so a piped body would be swallowed by `python3 -`
# and sys.stdin.read() would return the tail of the program. (Caught by the
# harness, not by review: the dedup silently never fired.)
_memory_dedup_warn() {
  local target="$1" dir="$2" bodyfile="$3"
  command -v python3 >/dev/null 2>&1 || return 0
  python3 -I - "$target" "$dir" "$bodyfile" <<'DEDUPPY' >&2 || true
import os, re, sys
target, store, bodyfile = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    body = open(bodyfile, encoding="utf-8", errors="replace").read()
except OSError:
    sys.exit(0)
WORD = re.compile(r"[\w./-]{3,}")   # DIVE-8108: \w is Unicode — a Cyrillic atom has words too
def words(t):
    t = re.sub(r"\A---\n.*?\n---\n", "", t, flags=re.S)   # drop frontmatter
    return set(WORD.findall(t.lower()))
mine = words(body)
if len(mine) < 12:
    sys.exit(0)
hits = []
try:
    entries = sorted(os.listdir(store))
except OSError:
    sys.exit(0)
for f in entries:
    if not f.endswith(".md") or f in ("MEMORY.md", "index.md"):
        continue
    path = os.path.join(store, f)
    if os.path.abspath(path) == os.path.abspath(target):
        continue                                  # --force update-in-place
    try:
        w = words(open(path, encoding="utf-8", errors="replace").read())
    except OSError:
        continue
    if len(w) < 12:
        continue
    inter = len(mine & w)
    if not inter:
        continue
    jac = inter / len(mine | w)
    if jac >= 0.6:
        hits.append((jac, f))
for jac, f in sorted(hits, reverse=True)[:3]:
    sys.stderr.write(
        "\u26a0 near-duplicate: %d%% token overlap with %s \u2014 consider updating "
        "it in place (--force) or --supersedes; writing anyway "
        "(--no-dedup silences this)\n" % (int(jac * 100), f))
DEDUPPY
  return 0
}

# _memory_check_validate <cmd> — DIVE-3885. A `check:` is executed UNATTENDED by
# `memory check`, and its whole value is that it can go RED. Two refusals:
#
#  1. NOT READ-ONLY. The nightly pass runs these with the store owner's uid. A
#     check that writes, deletes, escalates or pipes the network into a shell is
#     a scheduled command with a memory file for a trigger.
#  2. TRIVIALLY GREEN. `--check=true` satisfies the enforcement and re-derives
#     nothing — the exact degeneracy that made `evidence:` 99% autostamp. An
#     enforcement with a free-and-silent way to satisfy it enforces nothing.
_memory_check_validate() {
  local c="$1"
  [ -n "$(printf '%s' "$c" | tr -d '[:space:]')" ] \
    || fail "$E_VALIDATION" "--check is empty — it must be a command whose exit code re-derives the fact"
  # 0. IS IT A COMMAND AT ALL — DIVE-3909. `--check=` reads like a description
  # field and an author will write one; the atom that forced this row carried
  # English prose and every refusal below let it through. `bash -c` then died on
  # the syntax error with rc 2, and 2 is neither 127 nor a timeout, so the pass
  # called a TRUE fact stale for a defect in the SENTENCE. DIVE-3885's own rule
  # is that enforcement belongs where the fact is WRITTEN, so it belongs here.
  if ! bash -n -c "$c" 2>/dev/null; then
    fail "$E_VALIDATION" "--check is not a runnable command — the shell cannot parse it. A check is shell text whose EXIT CODE re-derives the fact, not a description of how to re-derive it (use --no-check=\"<why>\" to record the gap)"
  fi
  # A check that PARSES but names a command absent from this box is NOT refused
  # here: DIVE-3885 deliberately treats "the checker could not run" as a real,
  # expected state (`unknown` at full rank), and a wiki atom travels to seats
  # that do not hold the tool. So prose that happens to parse — `the file still
  # exists` — is caught at run time as `unknown`, never as `stale`. That is the
  # honest outcome; the damage this row is about is a TRUE fact demoted 0.4x,
  # and the parse refusal plus the unknown net close that completely.
  # 1. read-only
  if grep -qE '(^|[;&|[:space:]])(sudo|rm|rmdir|mv|dd|mkfs|shutdown|reboot|kill|pkill|truncate|chmod|chown|tee)([[:space:]]|$)' <<<"$c"; then
    fail "$E_VALIDATION" "--check must be READ-ONLY — it is run unattended by \`memory check\` (refused: writes/escalates)"
  fi
  # Redirection: silencing is fine, writing a file is not. Strip the shapes that
  # produce no file (>/dev/null, >/dev/stderr, 2>&1) and refuse whatever `>` is
  # left — that one has a path on the end of it.
  local _redir; _redir="$(printf '%s' "$c" | sed -E 's/[0-9]?>>?[[:space:]]*\/dev\/(null|stdout|stderr)//g; s/[0-9]?>>?&[0-9-]//g')"
  if grep -q '>' <<<"$_redir"; then
    fail "$E_VALIDATION" "--check must be READ-ONLY — redirecting to a file is a write (>/dev/null 2>&1 is allowed if you only meant to silence it)"
  fi
  if grep -qE '(curl|wget)[^|]*\|[[:space:]]*(ba)?sh' <<<"$c"; then
    fail "$E_VALIDATION" "--check must be READ-ONLY — piping a download into a shell is not a check"
  fi
  if grep -qE '5dive[[:space:]]+(task|agent|memory)[[:space:]]+(done|add|cancel|start|send|kill|rm|reject|deliver)' <<<"$c"; then
    fail "$E_VALIDATION" "--check must be READ-ONLY — it must not drive the board or the fleet"
  fi
  # 2. cannot go red
  local t; t="$(printf '%s' "$c" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
  case "$t" in
    true|:|"exit 0"|true*\;*|echo*|printf*|cat*|"pwd"|"date"|"whoami"|"hostname")
      fail "$E_VALIDATION" "--check '$t' can never go red — a check that cannot fail is not a check (it is the degeneracy that made \`evidence:\` 99% autostamp)" ;;
  esac
  return 0
}

_memory_add() {
  local name="" type="" desc="" store="mine" tags="" force=0 no_dedup=0
  local valid_to="" supersedes="" confidence="" provenance=""
  local check="" no_check="" check_set=0 no_check_set=0
  local evidence=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --name=*)        name="${1#*=}" ;;
      --type=*)        type="${1#*=}" ;;
      --description=*) desc="${1#*=}" ;;
      --store=*)       store="${1#*=}" ;;
      --tags=*)        tags="${1#*=}" ;;
      --valid-to=*)    valid_to="${1#*=}" ;;
      --supersedes=*)  supersedes="${1#*=}" ;;
      --confidence=*)  confidence="${1#*=}" ;;
      --provenance=*)  provenance="${1#*=}" ;;
      --evidence=*)    evidence+=("${1#*=}") ;;
      --check=*)       check="${1#*=}"; check_set=1 ;;
      --no-check=*)    no_check="${1#*=}"; no_check_set=1 ;;
      --no-dedup)      no_dedup=1 ;;
      --force)         force=1 ;;
      -h|--help)       _memory_usage; return 0 ;;
      *)               fail "$E_USAGE" "memory add: unknown arg: $1" ;;
    esac
    shift
  done
  [ -n "$name" ] || fail "$E_USAGE" "memory add: --name=<kebab-slug> is required"
  grep -qE '^[a-z0-9][a-z0-9-]{0,63}$' <<<"$name" \
    || fail "$E_VALIDATION" "--name must be kebab-case, ≤ 64 chars"
  [ -n "$desc" ] || fail "$E_USAGE" "memory add: --description is required (it's what recall ranks on)"
  case "$store" in mine|wiki) : ;; *) fail "$E_VALIDATION" "bad --store '$store' (mine | wiki)" ;; esac
  if [ "$store" = "mine" ]; then
    [ -n "$type" ] || fail "$E_USAGE" "--type=user|feedback|project|reference is required for your own store"
    case "$type" in user|feedback|project|reference) : ;; *) fail "$E_VALIDATION" "bad --type '$type' (user | feedback | project | reference)" ;; esac
  fi
  # DIVE-1024 lifecycle envelope (all optional; absent = pre-1024 behavior).
  if [ -n "$valid_to" ]; then grep -qE '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' <<<"$valid_to" \
      || fail "$E_VALIDATION" "--valid-to must be an ISO date (YYYY-MM-DD)"; fi
  if [ -n "$confidence" ]; then case "$confidence" in high|medium|low) : ;; *) fail "$E_VALIDATION" "--confidence must be high|medium|low" ;; esac; fi
  if [ -n "$supersedes" ]; then grep -qE '^[a-z0-9][a-z0-9_-]{0,63}$' <<<"$supersedes" \
      || fail "$E_VALIDATION" "--supersedes must be the slug of the memory it replaces"; fi
  # DIVE-3106 evidence back-refs: a STRUCTURAL path from the claim to the ground
  # truth, so re-verification is a mechanical walk. The kind prefix is what makes
  # it walkable — a free-text ref would just be a second --provenance.
  local _ev
  for _ev in ${evidence+"${evidence[@]}"}; do
    case "$_ev" in
      file:?*|task:?*|cmd:?*|sha:?*|url:?*|run:?*) : ;;
      *) fail "$E_VALIDATION" "--evidence must be <kind>:<ref> (file|task|cmd|sha|url|run), got: $_ev" ;;
    esac
    case "$_ev" in
      task:*) grep -qE '^[A-Z]+-[0-9]+$' <<<"${_ev#task:}" \
          || fail "$E_VALIDATION" "--evidence task: wants a board ident like DIVE-1234, got: ${_ev#task:}" ;;
      sha:*)  grep -qE '^[0-9a-f]{7,40}$' <<<"${_ev#sha:}" \
          || fail "$E_VALIDATION" "--evidence sha: wants a git sha, got: ${_ev#sha:}" ;;
      url:*)  grep -qE '^https?://' <<<"${_ev#url:}" \
          || fail "$E_VALIDATION" "--evidence url: wants an http(s) URL, got: ${_ev#url:}" ;;
    esac
  done
  # DIVE-3885 checkability. A NEW authored field, deliberately not layered on
  # --evidence: 595 of the 596 evidence blocks fleet-wide are the pipeline's
  # `run:` autostamp, so anything built on that substrate starts from 12 rows.
  # The lesson the census yields — a memory field with no WRITE-TIME
  # enforcement converges to whatever the autostamp fills in, however well it is
  # documented — is why this one refuses instead of merely offering.
  if [ "$check_set" -eq 1 ] && [ "$no_check_set" -eq 1 ]; then
    fail "$E_USAGE" "--check and --no-check are mutually exclusive — a fact either has a way to re-derive itself or a recorded reason it does not"
  fi
  [ "$check_set" -eq 1 ] && _memory_check_validate "$check"
  if [ "$no_check_set" -eq 1 ]; then
    # The opt-out is RECORDED, not free. A bare --no-check would be a second
    # budget nobody watches; a reason in frontmatter makes the unchecked fact
    # countable, which is the only reason the enforcement survives contact.
    [ "${#no_check}" -ge 8 ] \
      || fail "$E_VALIDATION" "--no-check needs a real reason (>= 8 chars) — it is written to frontmatter and counted"
  fi
  # ENFORCEMENT, scoped to the class of fact that rots: `reference` is a claim
  # about the world outside this store (a path, a flag, a service, a limit), and
  # it is the class a stale-check pass exists for. user/feedback/project facts
  # and wiki pages are unchanged — widening this would just farm --no-check.
  if [ "$store" = "mine" ] && [ "$type" = "reference" ] && [ "$check_set" -eq 0 ] && [ "$no_check_set" -eq 0 ]; then
    fail "$E_USAGE" "a --type=reference fact needs --check='<cmd whose exit code re-derives it>', or --no-check=\"<why it cannot have one>\" to record the gap (DIVE-3885)"
  fi
  # DIVE-5816: on a pilot seat an unchecked own-store fact gets an EXPIRY, so it
  # can later say "may be outdated" instead of reading as true forever. An
  # explicit --valid-to wins; the wiki is shared and stays out of the pilot.
  if [ "$store" = "mine" ] && [ "$check_set" -eq 0 ] && [ -z "$valid_to" ] && _memory_truth_on; then
    valid_to=$(_memory_date_plus "$(date -u +%F)" "$_MEM_TRUTH_ADD_DAYS")
  fi

  [ -t 0 ] && fail "$E_USAGE" "memory add reads the body on stdin — pipe or heredoc it"
  local body; body=$(cat)
  [ -n "$(printf '%s' "$body" | tr -d '[:space:]')" ] || fail "$E_USAGE" "empty body on stdin — nothing to remember"

  # Secret tripwire (L3 posture, shared shape with cmd_pack's): refuse content
  # that looks like a live token/key. High-signal patterns only — memory notes
  # legitimately MENTION paths like .credentials.json, so the bare word is not
  # blocked (unlike the pack exporter, which stages whole files). --force does
  # not bypass this: a secret in a memory store outlives the session that knew
  # why it was there.
  if grep -qiE 'BOT_TOKEN=|API_KEY=|-----BEGIN|sk-[A-Za-z0-9]{8,}|[0-9]{8,}:[A-Za-z0-9_-]{30,}' <<<"${desc}"$'\n'"${body}"; then
    fail "$E_VALIDATION" "the body looks like it contains a token/key (tripwire) — memories must reference where a secret LIVES, never its value"
  fi

  # Provenance: the pre-sudo invoker (agent short name or human login) + UTC date.
  local who="${SUDO_USER:-$(whoami)}"; who="${who#agent-}"
  local today; today=$(date -u +%F)

  local dir="" file="" index_file="" index_line=""
  if [ "$store" = "wiki" ]; then
    dir=$(_memory_wiki_root)
    [ -n "$dir" ] || fail "$E_NOT_FOUND" "no shared team wiki on this box — looked for \$FIVEDIVE_WIKI_ROOT, /var/lib/5dive/wiki, ~/projects/5dive/community/wiki. Provision the box-shared root by re-running the 5dive installer (it creates /var/lib/5dive/wiki, group-writable by every seat), or publish privately with --store=mine"
    [ -w "$dir" ] || fail "$E_PERMISSION" "wiki dir $dir is not writable by $(whoami)"
    file="$dir/$name.md"
    index_file="$dir/index.md"
    index_line="- [$name]($name.md) — $desc"
  else
    # Own store: prefer the dir that already has a MEMORY.md index, else the
    # first existing memory dir. No store yet = nothing bootstrapped this agent's
    # memory — that's the harness's job, don't invent a location.
    # DIVE-9653: a Codex seat gets its store made on first use.
    dir=$(_memory_own_store) || dir=""
    [ -n "$dir" ] || fail "$E_NOT_FOUND" "no memory store found under ~/.claude/projects/*/memory"
    file="$dir/${type}_$(printf '%s' "$name" | tr '-' '_').md"
    index_file="$dir/MEMORY.md"
    index_line="- [$name]($(basename "$file")) — $desc"
  fi
  if [ -f "$file" ] && [ "$force" -ne 1 ]; then
    fail "$E_CONFLICT" "$(basename "$file") already exists — update it with --force, or pick a new --name"
  fi
  local existed=0; [ -f "$file" ] && existed=1
  # DIVE-9741: a store's FIRST revision is the store as found, before this
  # write, so the fact being added is a revision of its own.
  [ -n "${_MEM_HIST_DEFER:-}" ] || [ -d "$dir/$_MEM_HIST_GITDIR" ] \
    || _memory_hist_commit "$dir" "" >/dev/null 2>&1 || true
  # Advisory dedup (never refuses) — before the write, so the warning is useful.
  if [ "$no_dedup" -ne 1 ]; then
    local _bf; _bf=$(mktemp "${TMPDIR:-/tmp}/5dive-mem-dedup.XXXXXX") || _bf=""
    if [ -n "$_bf" ]; then
      printf '%s' "$body" > "$_bf"
      _memory_dedup_warn "$file" "$dir" "$_bf"
      rm -f "$_bf"
    fi
  fi

  if [ "$store" = "wiki" ]; then
    { printf -- '---\ntitle: %s\n' "$name"
      [ -n "$tags" ]       && printf 'tags: [%s]\n' "$tags"
      [ -n "$confidence" ] && printf 'confidence: %s\n' "$confidence"
      [ -n "$valid_to" ]   && printf 'valid_to: %s\n' "$valid_to"
      [ -n "$supersedes" ] && printf 'supersedes: %s\n' "$supersedes"
      [ -n "$check" ]      && printf 'check: "%s"\n' "$(printf '%s' "$check" | sed 's/\\/\\\\/g; s/"/\\"/g')"
      [ -n "$no_check" ]   && printf 'no_check: "%s"\n' "$(printf '%s' "$no_check" | sed 's/\\/\\\\/g; s/"/\\"/g')"
      [ -n "$provenance" ] && printf 'provenance: "%s"\n' "$(printf '%s' "$provenance" | sed 's/"/\\"/g')"
      _memory_emit_evidence "" ${evidence+"${evidence[@]}"}
      printf 'updated: %s\ncompiled_by: %s\n---\n\n%s\n' "$today" "$who" "$body"
    } > "$file"
  else
    { printf -- '---\nname: %s\ndescription: "%s"\nmetadata:\n  type: %s\n  compiled_by: %s\n  compiled_at: %s\n' \
        "$name" "$(printf '%s' "$desc" | sed 's/"/\\"/g')" "$type" "$who" "$today"
      [ -n "$tags" ]       && printf '  tags: [%s]\n' "$tags"
      [ -n "$confidence" ] && printf '  confidence: %s\n' "$confidence"
      [ -n "$valid_to" ]   && printf '  valid_to: %s\n' "$valid_to"
      [ -n "$supersedes" ] && printf '  supersedes: %s\n' "$supersedes"
      [ -n "$check" ]      && printf '  check: "%s"\n' "$(printf '%s' "$check" | sed 's/\\/\\\\/g; s/"/\\"/g')"
      [ -n "$no_check" ]   && printf '  no_check: "%s"\n' "$(printf '%s' "$no_check" | sed 's/\\/\\\\/g; s/"/\\"/g')"
      [ -n "$provenance" ] && printf '  provenance: "%s"\n' "$(printf '%s' "$provenance" | sed 's/"/\\"/g')"
      _memory_emit_evidence "  " ${evidence+"${evidence[@]}"}
      printf -- '---\n\n%s\n' "$body"
    } > "$file"
  fi
  # Index line (skip when updating in place, or when the index doesn't exist —
  # never invent a MEMORY.md/index.md the store's owner didn't set up).
  if [ "$existed" -eq 0 ] && [ -f "$index_file" ] && ! grep -qF "]($(basename "$file"))" "$index_file"; then
    printf '%s\n' "$index_line" >> "$index_file"
  fi

  # DIVE-4128: a SHARED wiki is only shared if the NEXT seat can write it too.
  # The default umask leaves a new page and the index 0644 — readable by every
  # seat and appendable by none but its author, so the second publisher's
  # `memory add --store=wiki` dies on a permission error nobody would connect
  # to the wiki being shared. setgid on the root (install.sh) keeps the group;
  # this keeps the group WRITE bit. Best-effort by design: on a root we do not
  # own the chmod fails and the page we just wrote is still there.
  if [ "$store" = "wiki" ]; then
    chmod g+w "$file" 2>/dev/null || true
    [ -f "$index_file" ] && { chmod g+w "$index_file" 2>/dev/null || true; }
  fi

  # DIVE-9741: every add is a revision, so an overwritten (--force) wording or
  # the fact a --supersedes replaced can be seen and brought back.
  local hmsg="add $name"
  [ "$existed" -eq 1 ] && hmsg="update $name"
  [ -n "$supersedes" ] && hmsg="$hmsg (supersedes $supersedes)"
  # Inside a consolidate pass the pass makes ONE revision for all its atoms.
  local hist_rev=""
  [ -n "${_MEM_HIST_DEFER:-}" ] || hist_rev=$(_memory_hist_commit "$dir" "$hmsg" 2>/dev/null) || hist_rev=""

  if (( JSON_MODE )); then
    jq -nc --arg file "$file" --arg store "$store" --arg by "$who" --arg updated "$([ "$existed" -eq 1 ] && echo true || echo false)" \
       --arg hrev "$hist_rev" \
      '{ok:true, data:{file:$file, store:$store, compiled_by:$by, updated:($updated=="true"),
        history_rev:(if $hrev=="" then null else $hrev end)}}'
  else
    echo "✓ compiled → $file${existed:+}"
    [ "$store" = "wiki" ] && echo "  published to the shared wiki — fleet-searchable via: 5dive memory search --store=wiki"
  fi
  return 0
}

# ---- memory check (DIVE-3885) ----------------------------------------------
#
# Item 3 of the DIVE-3882 janitor plan: a `check:` whose EXIT CODE re-derives
# the fact, plus a pass that flips `check_status: stale`.
#
# THE ROW'S GUARDRAIL, kept mechanical: a red check means the fact is wrong OR
# the checker is. So this pass flips a FLAG and prints a digest. It never edits
# a body, never deletes a file, and there is no --delete to add later. Recall
# demotes a stale fact and says why; it still surfaces.
#
# And the second half of that guardrail, which is easier to get wrong: a checker
# that could not RUN is `unknown`, not `stale`. A missing binary, a box without
# the tool, a 20s timeout — those are instrument failures, and folding an
# instrument failure into "the fact is false" is exactly how an automated
# janitor starts retiring true facts.
_memory_check() {
  # DIVE-3909: `write` DEFAULTS ON. Going stale was automatic and coming back
  # was manual, so a fact whose check went green again wore the stale flag — and
  # its 0.4x recall demotion — indefinitely, because nobody remembers `--write`.
  # Stamping is what this pass is FOR; `--dry-run` looks without touching.
  local roots="" store="all" agent="" timeout_s=20 write=1
  local slugs=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --roots=*)   roots="${1#*=}" ;;
      --store=*)   store="${1#*=}" ;;
      --agent=*)   agent="${1#*=}" ;;
      --slug=*)    slugs+=("${1#*=}") ;;
      --timeout=*) timeout_s="${1#*=}" ;;
      --write)     write=1 ;;   # the default now; still accepted
      --dry-run)   write=0 ;;
      --json)      JSON_MODE=1 ;;
      -h|--help)   _memory_usage; return 0 ;;
      *)           fail "$E_USAGE" "memory check: unknown argument: $1" ;;
    esac
    shift
  done
  case "$store" in all|mine|wiki) : ;; *) fail "$E_VALIDATION" "bad --store '$store' (all | mine | wiki)" ;; esac
  grep -qE '^[0-9]+$' <<<"$timeout_s" || fail "$E_VALIDATION" "--timeout must be whole seconds"
  [ "$timeout_s" -gt 0 ] || fail "$E_VALIDATION" "--timeout must be > 0"
  command -v python3 >/dev/null 2>&1 || fail "$E_GENERIC" "memory check needs python3"
  local resolved; resolved=$(_memory_resolve_roots "$store" "$agent" "$roots")
  [ -n "$resolved" ] || fail "$E_NOT_FOUND" "no memory roots to check (--roots/--store/--agent narrowed everything away)"

  # DIVE-12083: a check is a line in a file somebody wrote, so the pass (the runs
  # and the stamps) has the access of the account that asked for it.
  _own_rights_need "memory check"
  local out rc=0 _OWN_RIGHTS_PASS="FIVEDIVE_MC_TIMEOUT FIVEDIVE_MC_WRITE FIVEDIVE_MC_SLUGS"
  out=$(export FIVEDIVE_MC_TIMEOUT="$timeout_s" FIVEDIVE_MC_WRITE="$write" \
        FIVEDIVE_MC_SLUGS="$(printf '%s\n' ${slugs+"${slugs[@]}"})"
        _own_rights_run python3 -I - "$resolved" <<'MCPY'
import json, os, re, subprocess, sys, datetime

roots = [r for r in sys.argv[1].split(",") if r]
timeout = int(os.environ.get("FIVEDIVE_MC_TIMEOUT", "20"))
write = os.environ.get("FIVEDIVE_MC_WRITE") == "1"
want = {s.strip().replace("_", "-") for s in os.environ.get("FIVEDIVE_MC_SLUGS", "").split("\n") if s.strip()}
today = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d")

FM = re.compile(r"\A---\n(.*?)\n---\n", re.S)

def fm_field(front, key):
    # Both layouts: top-level (wiki) and nested two-space under `metadata:` (own
    # store). A quoted value may carry escaped quotes — a check IS shell text.
    m = re.search(r'^[ \t]*%s:[ \t]*(.*?)[ \t]*$' % re.escape(key), front, re.M)
    if not m:
        return ""
    v = m.group(1)
    if len(v) >= 2 and v[0] == '"' and v[-1] == '"':
        v = v[1:-1].replace('\\"', '"').replace("\\\\", "\\")
    return v

def files():
    for root in roots:
        if not os.path.isdir(root):
            continue
        for dirpath, dirnames, names in os.walk(root):
            dirnames[:] = [d for d in dirnames if not d.startswith(".")]
            for n in sorted(names):
                if n.endswith(".md") and n not in ("MEMORY.md", "index.md"):
                    yield os.path.join(dirpath, n)

results = []
for path in files():
    try:
        text = open(path, encoding="utf-8", errors="replace").read()
    except OSError:
        continue
    m = FM.match(text)
    if not m:
        continue
    front = m.group(1)
    cmd = fm_field(front, "check")
    if not cmd:
        continue
    slug = fm_field(front, "name") or fm_field(front, "title") or os.path.basename(path)[:-3]
    if want and slug.replace("_", "-") not in want:
        continue
    # Read-only by construction at write time; still run with no stdin, in the
    # store's dir, so a relative path in a check means something stable.
    status, rc, detail = "unknown", None, ""
    # DIVE-3909. A checker the shell cannot PARSE never ran, so it is `unknown` —
    # the same net DIVE-3885 built for 127 and the timeout. Keying on the exit
    # code cannot do this: a malformed check dies with rc 2, and so does
    # `grep -q pat missing-file`, a perfectly good check going honestly red
    # (both measured). PARSEABILITY is the discriminator; the exit code is not.
    parse = subprocess.run(["bash", "-n", "-c", cmd], stdin=subprocess.DEVNULL,
                           stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    if parse.returncode != 0:
        perr = parse.stderr.decode("utf-8", "replace").strip().splitlines()
        detail = "not a runnable command: " + (perr[-1][:160] if perr else "shell parse error")
    else:
      try:
        proc = subprocess.run(["bash", "-c", cmd], stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              timeout=timeout, cwd=os.path.dirname(path) or ".")
        rc = proc.returncode
        tail = proc.stdout.decode("utf-8", "replace").strip().splitlines()
        detail = tail[-1][:200] if tail else ""
        if rc == 0:
            status = "fresh"
        elif rc in (126, 127):
            # The checker itself is missing, or is not executable. That is an
            # instrument failure and says nothing about the fact.
            status = "unknown"
            detail = detail or ("command not found" if rc == 127 else "not executable")
        else:
            status = "stale"
      except subprocess.TimeoutExpired:
        status, detail = "unknown", "timed out after %ds" % timeout
      except OSError as e:
        status, detail = "unknown", str(e)

    if write:
        nested = re.search(r'^\s+check:', front, re.M) is not None
        ind = "  " if nested else ""
        new_front = front
        for key, val in (("check_status", status), ("checked_at", today),
                         ("check_rc", "" if rc is None else str(rc))):
            line = "%s%s: %s" % (ind, key, val)
            pat = re.compile(r'^[ \t]*%s:.*$' % re.escape(key), re.M)
            if pat.search(new_front):
                new_front = pat.sub(lambda _m, l=line: l, new_front, count=1)
            else:
                # Immediately after the `check:` line it belongs to, so the
                # stamp travels with the field even in the nested layout.
                ck = re.search(r'^[ \t]*check:.*$', new_front, re.M)
                at = ck.end()
                new_front = new_front[:at] + "\n" + line + new_front[at:]
        try:
            open(path, "w", encoding="utf-8").write("---\n" + new_front + "\n---\n" + text[m.end():])
        except OSError as e:
            detail = (detail + " | ").strip() + "could not stamp: %s" % e
    results.append({"slug": slug, "file": path, "status": status,
                    "rc": rc, "cmd": cmd, "detail": detail})

print(json.dumps(results))
MCPY
) || fail "$E_GENERIC" "memory check: the pass failed to run"

  local n_total n_fresh n_stale n_unknown
  n_total=$(printf '%s' "$out" | jq 'length')
  n_fresh=$(printf '%s' "$out" | jq '[.[]|select(.status=="fresh")]|length')
  n_stale=$(printf '%s' "$out" | jq '[.[]|select(.status=="stale")]|length')
  n_unknown=$(printf '%s' "$out" | jq '[.[]|select(.status=="unknown")]|length')

  if (( JSON_MODE )); then
    printf '%s' "$out" | jq -c --argjson w "$write" \
      '{ok:true, data:{written:($w==1), total:length, fresh:[.[]|select(.status=="fresh")]|length,
        stale:[.[]|select(.status=="stale")]|length, unknown:[.[]|select(.status=="unknown")]|length,
        results:.}}'
  else
    if [ "$n_total" -eq 0 ]; then
      echo "memory check: no atom in these roots carries a check: — nothing to re-derive"
      echo "  authored checks are written at compile time: 5dive memory add --check='<cmd>'"
      return 0
    fi
    printf '%s' "$out" | jq -r '.[] | (if .status=="fresh" then "✓ fresh   " elif .status=="stale" then "✗ STALE   " else "? unknown " end) + .slug + (if .detail=="" then "" else "  — " + .detail end)'
    echo
    echo "memory check: $n_total checked · $n_fresh fresh · $n_stale stale · $n_unknown unknown$([ "$write" -eq 1 ] && echo " (stamped)" || echo " (dry-run — nothing stamped)")"
    [ "$n_stale" -gt 0 ] && echo "  a STALE fact may be wrong, or its CHECK may be. Adjudicate it — nothing here deletes a memory."
    [ "$n_unknown" -gt 0 ] && echo "  UNKNOWN = the checker could not run. That is an instrument failure, not evidence about the fact."
  fi
  # A stale fact is a RESULT, not a crash. Without mark_reported the EXIT
  # backstop in lib/output.sh prints "exited 1 without reporting a reason … this
  # is a bug in the CLI" over a digest that already said exactly what happened —
  # and a nightly cron would read that banner instead of the finding.
  if [ "$n_stale" -gt 0 ]; then rc=1; mark_reported; fi
  return "$rc"
}

# ---- memory hygiene (DIVE-991) ---------------------------------------------
#
# A runnable hygiene pass over one or more memory stores (per-agent stores +
# the shared wiki). Surfaces four classes of rot the karpathy-method stores
# accumulate as they grow:
#   - index-drift : MEMORY.md/index.md points at a file that no longer exists,
#                   OR a memory file on disk that the index never lists (a search
#                   miss — the index is what gets read into context each session).
#   - dangling-link : a [[wiki-link]] whose target slug matches no file in the
#                     store. Forward-references are legal (the memory rules bless
#                     them), so these are warnings, not errors — a nudge to write
#                     the stub or fix a typo'd slug.
#   - stale-ref : a memory citing a source path / file:line that no longer exists
#                 in the codebase (agent-main's bloated MEMORY.md is the live
#                 motivating case). Only checked when a --code-root to verify
#                 against is available, so we never cry wolf on customer boxes.
#   - near-dup : two memories in the same store with high token overlap — a
#                merge candidate (the rules say update-in-place, don't duplicate).
#
# The scan itself is a pure function of (code-root, store dirs) and lives in
# _memory_scan_json so both `5dive memory doctor` and `5dive doctor` (memory
# category) share one implementation. Python (a doctor-checked dep) does the
# parsing — bash regex over frontmatter + link graphs is a foot-gun.

# _memory_scan_json <code-root|""> <store-dir> [store-dir...]
# Emits a JSON array of {store,file,kind,severity,message} findings on stdout.
# code-root "" (or a missing dir) skips stale-ref verification.
_memory_scan_json() {
  local code_root="$1"; shift
  python3 -I - "$code_root" "$@" <<'PYEOF'
import os, re, sys, json

code_root = sys.argv[1]
stores = sys.argv[2:]

INDEX_NAMES = ("MEMORY.md", "index.md")
LINK_RE  = re.compile(r'\[\[([^\]|#]+)')                 # [[slug]] / [[slug|Label]] / [[slug#h]]
MDLINK_RE = re.compile(r'\]\(([^)\s]+\.md)\)')           # ](file.md)
# path-ish token: optional dirs + name + code extension, optional :line
# Extensions ordered longest-first and closed with a boundary so 'page.tsx'
# isn't truncated to 'page.ts' (nor 'plugin.json' to 'plugin.js') by the
# alternation matching a shorter prefix.
PATH_RE = re.compile(
    r'(?<![\w./@-])((?:[\w.-]+/)*[\w.-]+\.'
    r'(?:tsx|ts|jsx|mjs|cjs|json|js|yaml|yml|sh|py|go|rs|sql|toml|conf|env))'
    r'(?![A-Za-z0-9])(?::(\d+))?')
WORD_RE = re.compile(r'[^\W_]+')   # DIVE-8108: Unicode letters/digits (was a-z0-9)
PRUNE = {"node_modules", ".git", "dist", "build", ".next", "vendor",
         "coverage", ".venv", "__pycache__", ".turbo"}

# Prebuild a basename set from the code tree so a source ref counts as "exists"
# if the file lives anywhere in the repo (memories cite repo-relative paths from
# assorted cwds). Empty set => skip stale-ref checks entirely.
basenames = set()
if code_root and os.path.isdir(code_root):
    seen = 0
    for dp, dns, fns in os.walk(code_root):
        dns[:] = [d for d in dns if d not in PRUNE]
        for fn in fns:
            basenames.add(fn)
            seen += 1
        if seen > 400000:
            break

def split_front(text):
    """Return (name, mtype, body). name/mtype default to '' if absent."""
    name, mtype = "", ""
    body = text
    if text.startswith("---"):
        end = text.find("\n---", 3)
        if end != -1:
            fm = text[3:end]
            body = text[end + 4:]
            in_meta = False
            for ln in fm.splitlines():
                s = ln.strip()
                if s.startswith("name:"):
                    name = s[5:].strip().strip('"\'')
                elif s.startswith("metadata:"):
                    in_meta = True
                elif in_meta and s.startswith("type:"):
                    mtype = s[5:].strip().strip('"\'')
    return name, mtype, body

def slugs_of(fname, name):
    out = {os.path.splitext(fname)[0].lower()}
    if name:
        out.add(name.lower())
    return out

def _lev(a, b):
    """Levenshtein distance, capped short-circuit not needed at these sizes."""
    if a == b:
        return 0
    la, lb = len(a), len(b)
    if abs(la - lb) > 2:      # caller only cares about dist <= 2
        return 3
    prev = list(range(lb + 1))
    for i, ca in enumerate(a, 1):
        cur = [i]
        for j, cb in enumerate(b, 1):
            cur.append(min(prev[j] + 1, cur[j - 1] + 1,
                           prev[j - 1] + (ca != cb)))
        prev = cur
    return prev[lb]

def typo_suspect(target, slugs):
    """Return the nearest existing slug if `target` looks like a typo of it
    (small edit distance), else None. A dangling link with no near match is
    treated as an intentional forward-reference (the memory rules bless
    [[name]] with no file yet), so it stays quiet."""
    thresh = 2 if len(target) >= 5 else 1
    best, best_d = None, thresh + 1
    for s in slugs:
        d = _lev(target, s)
        if d < best_d:
            best, best_d = s, d
            if d == 1:
                break
    return best if best_d <= thresh else None

EVID_ITEM_RE = re.compile(r'^\s*-\s*"?([a-z]+:[^"\n]*?)"?\s*$')

def evidence_of(text):
    """Structural --evidence back-refs out of the frontmatter (DIVE-3106).
    Both layouts: top-level `evidence:` (wiki) and nested under `metadata:`
    (own store). Returns a list of '<kind>:<ref>' strings."""
    if not text.startswith("---"):
        return []
    end = text.find("\n---", 3)
    if end == -1:
        return []
    out, collecting = [], False
    for ln in text[3:end].splitlines():
        st = ln.strip()
        if re.match(r'^evidence:\s*$', st):
            collecting = True
            continue
        if collecting:
            m = EVID_ITEM_RE.match(ln)
            if m:
                out.append(m.group(1).strip())
                continue
            if st and not st.startswith("-"):
                collecting = False
    return out


def ref_exists(store_dir, token):
    if os.path.isabs(token):
        return os.path.exists(token)
    if code_root and os.path.exists(os.path.join(code_root, token)):
        return True
    return os.path.basename(token) in basenames

findings = []
def add(store, f, kind, sev, msg):
    findings.append({"store": store, "file": f, "kind": kind,
                     "severity": sev, "message": msg})

def store_name(store):
    """Stable, agent-unique label: '<home-user>/<project-slug>' for per-user
    stores (…/home/<user>/.claude/projects/<slug>/memory), else the parent dir
    name. Avoids collisions when two agents share a project slug."""
    parts = store.rstrip("/").split("/")
    if ".claude" in parts:
        ci = parts.index(".claude")
        user = parts[ci - 1] if ci >= 1 else "?"
        slug = parts[-2] if len(parts) >= 2 else parts[-1]
        return f"{user}/{slug}"
    return parts[-2] if len(parts) >= 2 else parts[-1]

roster = []
for store in stores:
    if not os.path.isdir(store):
        continue
    sname = store_name(store)
    roster.append(sname)
    try:
        entries = sorted(os.listdir(store))
    except OSError:
        continue
    mem_files = [f for f in entries
                 if f.endswith(".md") and f not in INDEX_NAMES]
    index_file = next((n for n in INDEX_NAMES
                       if os.path.isfile(os.path.join(store, n))), None)

    all_slugs = set()
    docs = {}   # fname -> (name, mtype, body, wordset)
    evid = {}   # fname -> ['<kind>:<ref>', ...]  (DIVE-3106 back-refs)
    for f in mem_files:
        try:
            with open(os.path.join(store, f), encoding="utf-8", errors="replace") as fh:
                text = fh.read()
        except OSError:
            continue
        name, mtype, body = split_front(text)
        all_slugs |= slugs_of(f, name)
        docs[f] = (name, mtype, body, set(WORD_RE.findall(body.lower())))
        evid[f] = evidence_of(text)

    # --- index drift ---
    ROUTER_MARK = "<!-- router:generated -->"
    if index_file:
        try:
            with open(os.path.join(store, index_file), encoding="utf-8", errors="replace") as fh:
                idx = fh.read()
        except OSError:
            idx = ""
        indexed = {os.path.basename(t) for t in MDLINK_RE.findall(idx)}
        # DIVE-3821: a ROUTER deliberately does not name every atom — that is the
        # whole point of it, and the unindexed-file warn would fire once per atom
        # (613 of them on the store this was measured against), burying every real
        # finding under the fix. A dead LINK is still drift and still an error:
        # the router names few files, but the ones it does name must exist.
        #
        # The exemption is keyed on a marker only the GENERATOR emits, never on
        # prose in the file it exempts: an earlier cut matched the string
        # "5dive memory router", which the router's own instructions tell agents
        # to paste — so a genuinely flat index that merely MENTIONED the verb
        # disarmed this check for its whole store, silently. That is the same
        # silent-absence failure this row removes, relocated into the instrument
        # that watches for it (quinn, iteration 1).
        is_router = ROUTER_MARK in idx
        for t in sorted(indexed):
            if t not in INDEX_NAMES and not os.path.isfile(os.path.join(store, t)):
                add(sname, t, "index-drift", "error",
                    f"{index_file} links '{t}' but the file is missing")
        if not is_router:
            for f in mem_files:
                if f not in indexed:
                    add(sname, f, "index-drift", "warn",
                        f"on disk but not listed in {index_file} (won't load into context)")

    # --- dangling links + stale refs ---
    for f, (name, mtype, body, words) in docs.items():
        for m in LINK_RE.findall(body):
            target = m.strip().lower()
            if target and target not in all_slugs:
                # Only warn on likely typos (a near-match to an existing file).
                # A link with no near match is an intentional forward-ref
                # (marks something to write later) — stay quiet, not noise.
                near = typo_suspect(target, all_slugs)
                if near:
                    add(sname, f, "dangling-link", "warn",
                        f"[[{m.strip()}]] resolves to no file — did you mean "
                        f"[[{near}]]?")
        if basenames:
            checked = set()
            for tok, _line in PATH_RE.findall(body):
                if tok in checked or tok.startswith(("http", "@")):
                    continue
                checked.add(tok)
                if ("/" in tok or f"{tok}:" in body) and not ref_exists(store, tok):
                    add(sname, f, "stale-ref", "warn",
                        f"cites '{tok}' which no longer exists in the codebase")

    # --- evidence back-refs (DIVE-3106) ---
    # ONLY file: targets are mechanically walkable offline; task:/cmd:/url:/run:/
    # sha: need the board, a shell, or the network, so the doctor stays silent on
    # them rather than crying wolf. A memory with NO evidence is never flagged —
    # back-refs are additive and their absence is not a defect (lodar, 08-09).
    for f, refs in evid.items():
        for r in refs:
            if not r.startswith("file:"):
                continue
            tok = r[5:].strip()
            tok = re.sub(r':\d+$', '', tok)          # strip :line
            if not tok:
                add(sname, f, "evidence-ref", "warn",
                    "evidence 'file:' back-ref is empty")
            elif basenames and not ref_exists(store, tok):
                add(sname, f, "evidence-ref", "warn",
                    f"evidence back-ref '{tok}' no longer exists — the claim "
                    f"can't be re-walked")

    # --- near-duplicate (Jaccard over body word-sets, same store) ---
    names = list(docs)
    for i in range(len(names)):
        wi = docs[names[i]][3]
        if len(wi) < 12:
            continue
        for j in range(i + 1, len(names)):
            wj = docs[names[j]][3]
            if len(wj) < 12:
                continue
            inter = len(wi & wj)
            if not inter:
                continue
            jac = inter / len(wi | wj)
            if jac >= 0.6:
                add(sname, names[i], "near-dup", "warn",
                    f"{int(jac*100)}% token overlap with '{names[j]}' — merge candidate")

json.dump({"stores": roster, "findings": findings}, sys.stdout)
PYEOF
}

# _memory_doctor — `5dive memory doctor`: run the hygiene scan over the caller's
# own stores + wiki (or --roots / --agent), printing a report or --json.
_memory_doctor() {
  local roots="" agent="" code_root="${MEMORY_DOCTOR_CODE_ROOT:-}"
  while [ $# -gt 0 ]; do
    case "$1" in
      --roots=*)     roots="${1#*=}" ;;
      --agent=*)     agent="${1#*=}" ;;
      --code-root=*) code_root="${1#*=}" ;;
      -h|--help)     _memory_usage; return 0 ;;
      *)             fail "$E_USAGE" "memory doctor: unknown arg: $1" ;;
    esac
    shift
  done
  if [ -z "$roots" ]; then
    local own wiki
    own=$(_memory_own_roots "$agent")
    wiki=$(_memory_wiki_root)
    if [ -n "$own" ] && [ -n "$wiki" ]; then roots="$own,$wiki"
    else roots="${own}${wiki}"; fi
  fi
  [ -n "$roots" ] || fail "$E_NOT_FOUND" "no memory stores found for this user (looked in ~/.claude/projects/*/memory); name whose store to read with --agent=<agent>, or point at one with --roots=<dir>"
  # Default code-root for stale-ref checks: the box's projects root (DIVE-9315).
  if [ -z "$code_root" ]; then
    d=$(box_projects_root); [ -d "$d" ] && code_root="$d"
  fi

  local dirs=() IFS=,
  for d in $roots; do [ -n "$d" ] && dirs+=("$d"); done
  unset IFS
  local scan
  scan=$(_memory_scan_json "$code_root" "${dirs[@]}")
  [ -n "$scan" ] || scan='{"stores":[],"findings":[]}'
  local findings
  findings=$(jq -c '.findings' <<<"$scan")

  if (( JSON_MODE )); then
    jq -cn --argjson f "$findings" --argjson stores "$(jq -c '.stores' <<<"$scan")" '{ok:true, data:{
      stores_scanned: ($stores | length),
      findings: $f,
      summary: ($f | {
        total: length,
        errors: [.[]|select(.severity=="error")]|length,
        warnings: [.[]|select(.severity=="warn")]|length,
        by_kind: (group_by(.kind) | map({(.[0].kind): length}) | add // {})
      })
    }}'
    return 0
  fi

  local n
  n=$(jq 'length' <<<"$findings")
  if [ "$n" -eq 0 ]; then
    echo "✓ memory hygiene: no issues across ${#dirs[@]} store(s)"
    return 0
  fi
  jq -r '
    group_by(.store) | .[] as $g |
    "── \($g[0].store) ──",
    ($g | sort_by(.kind)[] | "  [\(.severity)] \(.kind)  \(.file): \(.message)"),
    ""
  ' <<<"$findings"
  jq -r '{
    total: length,
    errors: [.[]|select(.severity=="error")]|length,
    warnings: [.[]|select(.severity=="warn")]|length
  } | "summary: \(.total) findings, \(.errors) error, \(.warnings) warn"' <<<"$findings"
  return 0
}

# cmd_memory — dispatch for the `memory` subcommand tree.
# ---- async transcript → atom consolidation (DIVE-3628, DIVE-726 phase 1) ----
#
# THE FAILURE THIS EXISTS FOR: a session window dies and everything it learned
# dies with it, because "compile before you close" is a HABIT and habits are not
# a mechanism. The motivating case is recorded in the wiki: the very discussion
# that produced this row was itself lost to an uncompiled window
# ([[tencentdb-agent-memory-vs-5dive-gap-analysis]]).
#
# SHAPE (their L0→L1→L3, ours): L0 is the raw jsonl transcript, already on disk
# and untouched. L1 is a bounded EXCERPT of it. L3 is a durable markdown atom in
# the agent's own store. The lift is idea-derived, not code-derived — no port.
#
# WHY IT IS ASYNC AND NOT A HOOK: a hook runs inside the dying session and pays
# for itself in that session's context. This pass runs from cron, out of band,
# against transcripts nobody is writing to — so the distillation cost never
# lands on a live window, and a session that dies ABRUPTLY (the actual failure)
# is still consolidated, because nothing is asked of it at death.
#
# SCOPE GUARDS HELD (DIVE-3628 body):
#   - reuses the existing stores. No database, no vector index, no CodeGraph.
#   - every write goes through _memory_add, so the secret tripwire, the dedup
#     warning, the frontmatter shape and the MEMORY.md index line are the SAME
#     ones a hand-compiled memory gets. There is no second write path to audit.
#   - deny-default sharing (DIVE-481): consolidate has NO --store flag and can
#     only ever write `mine`. Publishing to the shared wiki stays a deliberate,
#     curated act. An auto-extractor that could publish fleet-wide is the one
#     shape this must not have.
#
# The three things that make it safe to leave running unattended:
#   1. It never reads the LIVE session. A transcript touched inside --idle-min
#      is skipped. The pass itself runs in a session that is writing a
#      transcript; without this it would distill its own thinking.
#   2. It is idempotent. The ledger records (session, bytes); a re-run over an
#      unchanged transcript does no work and writes nothing. Belt and braces:
#      _memory_add refuses an existing slug without --force, so a ledger loss
#      only duplicates an atom if the model picks a NEW slug for the same fact.
#      It does, which is why (session, bytes) alone was not enough: a session
#      that grows past a pass (resumed after --idle-min, a /goal nudge) was a
#      new key, was re-distilled from the top, and came back as the same facts
#      under fresh slugs. Measured 2026-09-28 on two seats: one 1 KB regrowth
#      re-distilled 5 atoms, each a rewording of one of the first pass's five;
#      a lint pass the same day merged 13 such clusters on the other seat. So
#      the ledger is read PER SESSION: a
#      regrown session is excerpted from the last ledgered byte on, and the
#      prompt carries the atoms that session already produced.
#   3. It is bounded. --max-sessions per pass and --max-chars per transcript, so
#      the cron cost is flat whatever the store or the backlog does.
#
# THE DISTILLER IS A SEAM (--distiller). Default is a headless `claude -p`. The
# harness injects a stub, which is what makes the unit test genuinely offline
# rather than offline-looking: the module under test sends no live message, not
# merely the test file.

_MEM_CONSOLIDATE_PROMPT='You are distilling one finished agent session transcript into durable memory atoms.

Return ONLY a JSON object: {"atoms":[...]}. No prose, no code fence.

Each atom: {"type","name","description","body","confidence"}
  type        one of: reference | user | feedback | project
                reference = a durable FACT about the system or the world
                user      = a PREFERENCE or trait of the human you work for
                feedback  = a CONSTRAINT or correction on how work should be done
                project   = an EVENT or ongoing commitment not derivable from the repo
  name        kebab-case slug, <= 64 chars, specific enough to be unique
  description one line; this is what recall ranks on, so make it searchable
  body        2-6 sentences, self-contained. For feedback and project, follow the
              fact with a "**Why:**" line and a "**How to apply:**" line.
  confidence  high | medium | low

RULES
- Only DURABLE and NON-OBVIOUS facts. Nothing the repo, the git history or the
  task board already records. Nothing that only mattered inside this session.
- Absent anything durable, return {"atoms":[]}. An empty answer is a correct
  answer and is much better than filler.
- Convert relative dates ("yesterday", "last week") to absolute ones.
- Never include a token, key, password or credential value. Reference where a
  secret LIVES, never what it is.
- At most 5 atoms.'

# _memory_consolidate_excerpt <jsonl> <max-chars> [<from-byte>]
# L0 → L1: a bounded plain-text excerpt of one transcript. Tool payloads are the
# bulk of a jsonl and almost never the durable part, so they collapse to a name;
# what survives is what a person said and what the agent concluded.
# <from-byte> is where the last pass over this session stopped: a regrown
# session is excerpted from there, so the distiller sees only the continuation.
# A byte that lands mid-record drops that partial record rather than guessing.
_memory_consolidate_excerpt() {
  python3 -I - "$1" "$2" "${3:-0}" <<'PYEOF'
import json, re, sys
path, cap, start = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
CODEX_INJECTED = ("<environment_context>", "<user_instructions>", "# AGENTS.md instructions",
                  "<permissions instructions>", "<turn_aborted>", "<user_shell_command>")
AGY_META_RE = re.compile(r"<(?:ADDITIONAL_METADATA|USER_SETTINGS_CHANGE)>.*?</(?:ADDITIONAL_METADATA|USER_SETTINGS_CHANGE)>", re.S)
AGY_REQ_RE = re.compile(r"<USER_REQUEST>\s*(.*?)\s*</USER_REQUEST>", re.S)
out = []
try:
    fh = open(path, "rb")
except OSError:
    sys.exit(0)
with fh:
    if start > 0:
        fh.seek(start - 1)
        if fh.read(1) != b"\n":
            fh.readline()
    for line in fh:
        line = line.decode("utf-8", errors="replace").strip()
        if not line:
            continue
        try:
            rec = json.loads(line)
        except ValueError:
            continue
        if not isinstance(rec, dict):
            continue
        # DIVE-9653: a Codex session log. Messages are response_item records;
        # the user turns Codex injects itself (the AGENTS.md text, the
        # environment block) are context, not the conversation, and are skipped.
        if rec.get("type") == "response_item":
            p = rec.get("payload") or {}
            pt = p.get("type")
            if pt == "message" and p.get("role") in ("user", "assistant"):
                parts = [b.get("text", "") for b in (p.get("content") or [])
                         if isinstance(b, dict) and b.get("type") in ("input_text", "output_text", "text")]
                txt = "\n".join(x for x in parts if x and x.strip()).strip()
                if not txt or (p.get("role") == "user" and txt.startswith(CODEX_INJECTED)):
                    continue
                out.append("%s: %s" % (p.get("role"), txt))
            elif pt in ("function_call", "custom_tool_call", "local_shell_call"):
                out.append("assistant: [tool: %s]" % (p.get("name") or "shell"))
            continue
        # DIVE-10826: an Antigravity session log (~/.gemini/antigravity-cli/
        # brain/<id>/.system_generated/logs/transcript.jsonl). USER_INPUT carries
        # the person's turn wrapped in <USER_REQUEST> plus injected metadata;
        # PLANNER_RESPONSE carries assistant text and/or tool_calls (thinking
        # and GENERIC tool outputs are skipped, same as Claude/Codex).
        rt = rec.get("type")
        if rt == "USER_INPUT":
            raw_c = rec.get("content")
            if not isinstance(raw_c, str):
                continue
            m_req = AGY_REQ_RE.search(raw_c)
            txt = m_req.group(1) if m_req else AGY_META_RE.sub("", raw_c)
            txt = txt.strip()
            if txt:
                out.append("user: %s" % txt)
            continue
        if rt == "PLANNER_RESPONSE":
            parts = []
            raw_c = rec.get("content")
            if isinstance(raw_c, str) and raw_c.strip():
                parts.append(raw_c.strip())
            tcs = rec.get("tool_calls")
            if isinstance(tcs, list):
                for tc in tcs:
                    if isinstance(tc, dict):
                        parts.append("[tool: %s]" % (tc.get("name") or "?"))
            if parts:
                out.append("assistant: %s" % "\n".join(parts))
            continue
        if rt not in ("user", "assistant"):
            continue
        msg = rec.get("message") or {}
        content = msg.get("content")
        if isinstance(content, str):
            parts = [content]
        elif isinstance(content, list):
            parts = []
            for blk in content:
                if not isinstance(blk, dict):
                    continue
                if blk.get("type") == "text":
                    parts.append(blk.get("text", ""))
                elif blk.get("type") == "tool_use":
                    parts.append("[tool: %s]" % blk.get("name", "?"))
                elif blk.get("type") == "tool_result":
                    parts.append("[tool result]")
        else:
            continue
        txt = "\n".join(p for p in parts if p and p.strip())
        if not txt.strip():
            continue
        out.append("%s: %s" % (rec.get("type"), txt.strip()))
text = "\n\n".join(out)
# Over the cap, keep the HEAD and the TAIL. The opening carries what the session
# was for and the close carries what it concluded; the middle is the tool churn.
if len(text) > cap:
    half = cap // 2
    text = text[:half] + "\n\n[... transcript middle elided ...]\n\n" + text[-half:]
sys.stdout.write(text)
PYEOF
}

# _memory_consolidate_parse — validate the distiller's JSON, emit one
# TSV row per ACCEPTED atom (type, name, description, confidence, body-b64).
# Anything malformed is dropped with a warning on stderr rather than written: a
# distiller is a model, so the parse layer is a validation boundary, not a
# formality. base64 keeps a multi-line body inside one row.
#
# EXIT 3 = the distiller produced nothing parseable (crashed, was not logged in,
# answered in prose). That is NOT the same event as a session with nothing
# durable in it, and collapsing the two is the whole succeeding-in-appearance
# trap: an unauthed `claude --print` prints "Not logged in" and EXITS 0, so a
# fleet-wide auth lapse would read as "the sessions were quiet" forever. Measured
# on this box 2026-08-20.
#
# EXIT 4 = DIVE-4562. Exit 3 is still too coarse in the direction that costs
# most. A distiller that answered in prose is a MODEL miss — the next pass over
# the same transcript may well succeed, and nobody needs to be told. A distiller
# that came back "Not logged in · Please run /login" or "You've hit your org's
# monthly spend limit" did not answer at all: the seat cannot transact, the next
# pass will fail identically, and it will keep failing until a HUMAN restores
# auth or raises a limit. Measured on this box 2026-09-15: 428 such assistant
# turns across 12 seats between 2026-08-20 and 2026-09-13 — four passes a day
# each, every one of them landing in the same bucket as a model that rambled,
# and so never louder than a retry. luca measured the same shape on teal-fox:
# five seats, exactly 63 lost passes each, 16 days, no signal anywhere.
#
# The refusal is only ever classified when NO JSON object was found, i.e. this is
# strictly a refinement of the exit-3 branch: a real atoms[] payload that happens
# to quote the phrase "not logged in" still parses and still writes.
_memory_consolidate_parse() {
  # The payload arrives as a FILE, not on stdin: `python3 - <<PY` already spends
  # stdin on the program text, so a parser that read sys.stdin would silently
  # see the python source and drop every atom. It fails as "found nothing",
  # which is exactly the shape a working pass over a quiet session has.
  python3 -I - "$1" <<'PYEOF'
import base64, json, re, sys
raw = open(sys.argv[1], encoding="utf-8", errors="replace").read().strip()
# Tolerate a fenced block or leading prose — cheaper than failing a whole pass.
# DIVE-4562 — the API-error refusal class. Matched against the refusal TEXT
# rather than the exit code on purpose: `claude --print` prints these and EXITS
# ZERO, which is why sixteen days of them read as ordinary quiet.
REFUSAL = re.compile(
    r"not logged in"
    r"|please run /login"
    r"|hit your (?:org|usage|session|weekly|monthly)"
    r"|(?:spend|usage|session|rate) limit"
    r"|credit balance is too low"
    r"|invalid api key"
    r"|authentication[ _]error"
    r"|authentication required"
    r"|eligibility check failed"
    r"|not eligible for antigravity"
    r"|oauth token (?:has )?(?:expired|revoked)",
    re.I)
m = re.search(r'\{.*\}', raw, re.S)
if not m:
    hit = REFUSAL.search(raw)
    if hit:
        sys.stderr.write(
            "consolidate: the distiller could not transact — it answered %r. "
            "This is not a session with nothing to distil and not a model miss: "
            "it will fail identically every pass until a human restores auth or "
            "raises the limit.\n" % raw.strip()[:200])
        sys.exit(4)
    sys.stderr.write("consolidate: distiller returned no JSON object\n")
    sys.exit(3)
try:
    doc = json.loads(m.group(0))
except ValueError as e:
    sys.stderr.write("consolidate: distiller JSON did not parse (%s)\n" % e)
    sys.exit(3)
atoms = doc.get("atoms")
if not isinstance(atoms, list):
    sys.stderr.write("consolidate: distiller JSON has no atoms[] array\n")
    sys.exit(3)
TYPES = {"reference", "user", "feedback", "project"}
CONF = {"high", "medium", "low"}
for a in atoms[:5]:
    if not isinstance(a, dict):
        continue
    t = str(a.get("type", "")).strip()
    n = str(a.get("name", "")).strip()
    d = " ".join(str(a.get("description", "")).split())
    b = str(a.get("body", "")).strip()
    c = str(a.get("confidence", "")).strip() or "medium"
    if t not in TYPES:
        sys.stderr.write("consolidate: dropped atom with bad type %r\n" % t); continue
    if not re.match(r'^[a-z0-9][a-z0-9-]{0,63}$', n):
        sys.stderr.write("consolidate: dropped atom with bad slug %r\n" % n); continue
    if not d or not b:
        sys.stderr.write("consolidate: dropped atom %r with empty description/body\n" % n); continue
    if c not in CONF:
        c = "medium"
    print("\t".join([t, n, d, c, base64.b64encode(b.encode()).decode()]))
PYEOF
}

# _memory_consolidate_prior_atoms <store-dir> <session-id> [<transcript>]
# The atoms this store already holds from one session, one "- slug — description"
# line each. The store is the record of what was written, the ledger only of how
# far a transcript was read, so this holds even when the ledger was lost.
#
# Two ways an atom belongs to a session, because two kinds of writer exist:
#   - STAMPED. A distilled atom carries `run:<session>` evidence; Claude Code's
#     own memory writer stamps `originSessionId: <session>`. Exact-id match —
#     `run:ab` must not claim the atoms of `run:abc`.
#   - WRITTEN BY THE SESSION ITSELF, unstamped: `cat > atom.md`, `echo >>`,
#     `sed -i`, a Write/Edit on the file, `memory add --name=<slug>`. Found by
#     the transcript's tool calls naming the atom's file or slug. DIVE-712: the
#     live session saves a fact by hand, consolidate later distils the same
#     session, and without this the hand atom is not on the list — 9 of 9
#     duplicate pairs on claude-rio's 2026-10-12 lint were a hand atom plus
#     the same fact under a new slug, usually in another language.
# A tool call that only READS an atom also names it; listing that one is a cost
# of a few prompt lines, not a wrong answer, since a fact the session took from
# the store is not new either. Stamped atoms first; capped: this goes into a prompt.
_memory_consolidate_prior_atoms() {
  python3 -I - "$1" "$2" "${3:-}" <<'PYEOF'
import glob, json, os, re, sys
store, sid, transcript = sys.argv[1], sys.argv[2], sys.argv[3]
tail = r"(?![A-Za-z0-9_-])"
stamp = re.compile(r"(?:run:|^\s*originSessionId:\s*[\"']?)" + re.escape(sid) + tail, re.M)
atoms = []
for f in sorted(glob.glob(os.path.join(store, "*.md"))):
    if os.path.basename(f) == "MEMORY.md":
        continue
    try:
        text = open(f, encoding="utf-8", errors="replace").read()
    except OSError:
        continue
    def field(k):
        m = re.search(r"^\s*" + k + r":\s*(.*)$", text, re.M)
        return m.group(1).strip().strip('"').strip("'") if m else ""
    name = field("name")
    if name:
        atoms.append((os.path.basename(f), name, field("description"), bool(stamp.search(text))))
touched = set()
if transcript and atoms:
    by_file = {a[0]: a[1] for a in atoms}
    names = {a[1] for a in atoms}
    file_re = re.compile(r"(?<![A-Za-z0-9_.-])(" + "|".join(re.escape(k) for k in by_file) + r")(?![A-Za-z0-9_.-])")
    name_re = re.compile(r"--name[= ][\"']?([a-z0-9][a-z0-9-]*)")
    def strings(v):
        if isinstance(v, str):
            yield v
        elif isinstance(v, dict):
            for x in v.values():
                yield from strings(x)
        elif isinstance(v, list):
            for x in v:
                yield from strings(x)
    try:
        fh = open(transcript, encoding="utf-8", errors="replace")
    except OSError:
        fh = None
    if fh is not None:
        with fh:
            for line in fh:
                if '"tool_use"' not in line and '"function_call"' not in line and '"tool_calls"' not in line:
                    continue
                try:
                    rec = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(rec, dict):
                    continue
                # DIVE-10826: an Antigravity PLANNER_RESPONSE carries tool_calls
                # whose args values may themselves be JSON-encoded strings.
                if rec.get("type") == "PLANNER_RESPONSE":
                    tcs = rec.get("tool_calls")
                    if isinstance(tcs, list):
                        for tc in tcs:
                            if not isinstance(tc, dict):
                                continue
                            for s in strings(tc.get("args")):
                                cands = [s]
                                if len(s) >= 2 and s[0] == '"' and s[-1] == '"':
                                    try:
                                        u = json.loads(s)
                                        if isinstance(u, str):
                                            cands.append(u)
                                    except ValueError:
                                        pass
                                for cs in cands:
                                    for m in file_re.finditer(cs):
                                        touched.add(by_file[m.group(1)])
                                    if "memory add" in cs:
                                        touched.update(n for n in name_re.findall(cs) if n in names)
                    continue
                # DIVE-9653: a Codex tool call carries its command in
                # payload.arguments, a JSON string; scanned the same way.
                if rec.get("type") == "response_item":
                    p = rec.get("payload") or {}
                    if p.get("type") == "function_call":
                        a = p.get("arguments")
                        if isinstance(a, str):
                            try:
                                a = json.loads(a)
                            except ValueError:
                                pass
                        for s in strings(a):
                            for m in file_re.finditer(s):
                                touched.add(by_file[m.group(1)])
                            if "memory add" in s:
                                touched.update(n for n in name_re.findall(s) if n in names)
                    continue
                content = (rec.get("message") or {}).get("content")
                if not isinstance(content, list):
                    continue
                for blk in content:
                    if not isinstance(blk, dict) or blk.get("type") != "tool_use":
                        continue
                    for s in strings(blk.get("input")):
                        for m in file_re.finditer(s):
                            touched.add(by_file[m.group(1)])
                        if "memory add" in s:
                            touched.update(n for n in name_re.findall(s) if n in names)
rows = ["- %s — %s" % (a[1], a[2]) for a in atoms if a[3]]
rows += ["- %s — %s" % (a[1], a[2]) for a in atoms if not a[3] and a[1] in touched]
sys.stdout.write("\n".join(rows[:40]))
PYEOF
}

# DIVE-9653 — the default distiller on a Codex seat. A Codex seat holds a Codex
# sign-in, not a Claude one, so the Claude CLI would answer "Not logged in" on
# every pass. `codex exec` reads the prompt on stdin and prints only its final
# message on stdout. Read-only sandbox: it is asked for JSON and has nothing to
# run. No MCP servers, for the same reason as DIVE-5013 (see the Claude default
# in _memory_consolidate). --ephemeral keeps the run out of ~/.codex/sessions,
# which the pass reads; probed, not assumed, because a CLI too old to know a
# flag refuses the whole command line.
_memory_codex_distiller() {
  local cx="" d help
  cx=$(command -v codex 2>/dev/null) || cx=""
  if [ -z "$cx" ] && [ -x /home/claude/.local/bin/codex ]; then cx=/home/claude/.local/bin/codex; fi
  [ -n "$cx" ] || return 1
  d="$(printf '%q' "$cx") exec --skip-git-repo-check --sandbox read-only --color never -c 'mcp_servers={}'"
  help="$("$cx" exec --help </dev/null 2>/dev/null)" || true
  if grep -qF -- '--ephemeral' <<<"$help"; then d+=" --ephemeral"; fi
  printf '%s\n' "$d"
}

# DIVE-10826 — the default distiller on an Antigravity seat. An Antigravity seat
# holds a Google OAuth token in ~/.gemini/antigravity-cli, not a Claude sign-in.
# Measured on agy: `--print` requires the prompt as a flag argument (it refuses
# empty `--print ""` and does not read stdin directly), so a short bash wrapper
# passes stdin to `--print "$(cat)"` (bounded by --max-chars, well inside Linux
# MAX_ARG_STRLEN). Each optional flag is probed from `agy --help`, not assumed.
# `agy --print` saves a conversation under brain/, which the self-skip check in
# _memory_consolidate catches on step 0's prompt first line.
_memory_antigravity_distiller() {
  local ag="" help flags=""
  ag=$(command -v agy 2>/dev/null) || ag=""
  if [ -z "$ag" ] && [ -x /home/claude/.local/bin/agy ]; then ag=/home/claude/.local/bin/agy; fi
  [ -n "$ag" ] || return 1
  help="$("$ag" --help </dev/null 2>/dev/null)" || true
  if grep -qF -- '--sandbox' <<<"$help"; then flags+=" --sandbox"; fi
  if grep -qF -- '--disable-slash-commands' <<<"$help"; then flags+=" --disable-slash-commands"; fi
  if grep -qF -- '--output-format' <<<"$help"; then flags+=" --output-format text"; fi
  printf "bash -c 'exec \"\$1\"%s --print \"\$(cat)\"' _ %q\n" "$flags" "$ag"
}

# The seat's session logs, newest first. Claude's are ~/.claude/projects/<slug>/
# <session>.jsonl; on a Codex seat also ~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl
# (DIVE-9653); on an Antigravity seat also ~/.gemini/antigravity-cli/brain/<id>/
# .system_generated/logs/transcript.jsonl (DIVE-10826). Only the matching seat
# reads its extra set, so a seat that once ran another CLI by hand is not asked
# to pay for distilling it. Sets are merged by mtime, so a switched seat keeps
# one order.
_memory_consolidate_transcripts() { # <harness>
  {
    find -L "$HOME/.claude/projects" -mindepth 2 -maxdepth 2 -type f -name '*.jsonl' -printf '%T@ %p\n' 2>/dev/null || :
    if [ "${1:-claude}" = codex ]; then
      find "$HOME/.codex/sessions" -type f -name 'rollout-*.jsonl' -printf '%T@ %p\n' 2>/dev/null || :
    elif [ "${1:-claude}" = antigravity ]; then
      find "$HOME/.gemini/antigravity-cli/brain" -mindepth 4 -maxdepth 4 -type f -path '*/.system_generated/logs/transcript.jsonl' -printf '%T@ %p\n' 2>/dev/null || :
    fi
  } | sort -t' ' -k1,1nr -k2 | cut -d' ' -f2-
}

_memory_consolidate() {
  local max_sessions=3 idle_min=30 max_chars=20000 distiller="" dry=0 force=0 sheet=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --max-sessions=*) max_sessions="${1#*=}" ;;
      --idle-min=*)     idle_min="${1#*=}" ;;
      --max-chars=*)    max_chars="${1#*=}" ;;
      --distiller=*)    distiller="${1#*=}" ;;
      --harness=*)      _MEM_HARNESS="${1#*=}" ;;
      --dry-run)        dry=1 ;;
      --force)          force=1 ;;
      --sheet)          sheet=1 ;;
      -h|--help)        _memory_usage; return 0 ;;
      *)                fail "$E_USAGE" "memory consolidate: unknown arg: $1" ;;
    esac
    shift
  done
  grep -qE '^[0-9]+$' <<<"$max_sessions" || fail "$E_VALIDATION" "--max-sessions must be a number"
  grep -qE '^[0-9]+$' <<<"$idle_min"     || fail "$E_VALIDATION" "--idle-min must be a number (minutes)"
  grep -qE '^[0-9]+$' <<<"$max_chars"    || fail "$E_VALIDATION" "--max-chars must be a number"
  [ "$max_chars" -ge 500 ] || fail "$E_VALIDATION" "--max-chars below 500 leaves nothing to distill"
  case "${_MEM_HARNESS:-}" in ""|claude|codex|antigravity) ;; *) _MEM_HARNESS="" ;; esac
  local harness; harness=$(_memory_seat_harness)

  # Own store only. Same resolution rule as `memory add` so both verbs agree on
  # which dir "mine" means. On Claude, never invent a store the harness did not
  # bootstrap; on Codex there is no harness that will, so it is made (DIVE-9653).
  local dir=""
  dir=$(_memory_own_store) || dir=""
  [ -n "$dir" ] || fail "$E_NOT_FOUND" "no memory store found under ~/.claude/projects/*/memory"

  local ledger="$dir/.consolidated.tsv"
  [ -f "$ledger" ] || : > "$ledger"

  # Single-flight. Cron can fire a second pass while the first is still inside a
  # distiller call; two passes over the same transcript would race the ledger and
  # double-write. Non-blocking: the second pass declines rather than queues.
  local lockf="$dir/.consolidate.lock"
  # BRACES MATTER: `exec 201>f 2>/dev/null` is TWO permanent redirections, and the
  # second one kills stderr for the whole rest of the pass — every tripwire
  # refusal and dedup warning would vanish and the run would read as "found
  # nothing". Grouping scopes the 2>/dev/null to the open attempt alone.
  { exec 201>"$lockf"; } 2>/dev/null || true
  if command -v flock >/dev/null 2>&1; then
    flock -n 201 || fail "$E_CONFLICT" "another consolidate pass holds $lockf — declining rather than racing it"
  fi
  # DIVE-9741: snapshot BEFORE the pass, so whatever the agent edited by hand
  # since the last snapshot is its own revision and the pass's edits are the
  # next one — a bad pass can then be undone without losing the hand edits.
  [ "$dry" -eq 1 ] || _memory_hist_commit "$dir" "before consolidate: edits since the last snapshot" >/dev/null 2>&1 || true

  # DIVE-12083: a --distiller runs with the access of the account that typed it;
  # so does the built-in one, which reads settings from the folder it starts in.
  local -a _dist_run=(_own_rights_or_direct)
  if [ -n "$distiller" ]; then _own_rights_need "--distiller"; _dist_run=(_own_rights_run); fi
  if [ -z "$distiller" ]; then
    distiller="${FIVEDIVE_MEMORY_DISTILLER:-}"
  fi
  if [ -z "$distiller" ] && [ "$harness" = codex ]; then
    distiller=$(_memory_codex_distiller) \
      || fail "$E_NOT_FOUND" "no distiller: pass --distiller=<cmd> or install the codex CLI"
  fi
  if [ -z "$distiller" ] && [ "$harness" = antigravity ]; then
    distiller=$(_memory_antigravity_distiller) \
      || fail "$E_NOT_FOUND" "no distiller: pass --distiller=<cmd> or install the agy CLI"
  fi
  if [ -z "$distiller" ]; then
    command -v claude >/dev/null 2>&1 || [ -x /home/claude/.local/bin/claude ] \
      || fail "$E_NOT_FOUND" "no distiller: pass --distiller=<cmd> or install the claude CLI"
    local _cl; _cl=$(command -v claude 2>/dev/null || echo /home/claude/.local/bin/claude)
    # DIVE-5013 — NO MCP SERVERS. `--strict-mcp-config` with no `--mcp-config`
    # starts none. The distiller reads stdin and answers JSON; it calls no tool.
    # Without the flag this pass boots every plugin server the seat has, and the
    # telegram channel, whose token lives only in the seat unit's env, dies with
    # "TELEGRAM_BOT_TOKEN required". Claude Code records that failure in the
    # seat's ~/.claude/mcp-needs-auth-cache.json, and a seat started while the
    # entry stands SKIPS telegram: no spawn, no mcp-logs line, no poller.
    # 2026-09-26: this pass ran 01:05-01:09Z, after 5dive-refresh-plugins.sh had
    # already cleared the cache (DIVE-4852), and the 01:12Z update restart left
    # 16 seats deaf on Telegram until 02:06Z. Clearing the cache after the fact
    # cannot win against a writer that runs on its own clock; not writing it can.
    distiller="$_cl --print --strict-mcp-config"
    # DIVE-7579 (D7): on a local-only box, the quiet env the seats run with.
    local _qv _qp="" _qa=()
    if declare -F local_only_claude_env >/dev/null 2>&1; then
      mapfile -t _qa < <(local_only_claude_env)
      for _qv in "${_qa[@]}"; do _qp+="$(printf '%q' "$_qv") "; done
    fi
    [[ -n "$_qp" ]] && distiller="env ${_qp}${distiller}"
    # LEAVE NO TRANSCRIPT. `claude --print` saves its session like any other, so
    # every pass left one ~140 KB file under the caller's cwd (`-root/`, 87-180
    # per seat by 2026-10-05). The prompt-line skip below keeps them out of the
    # ledger; this keeps them off the disk. Probed, not assumed: a CLI too old to
    # know the flag refuses the whole command line, and that would fail every
    # pass on that box, so there the skip alone covers it. The help text is
    # captured first, then matched: `grep -q` exits on the first hit, so a writer
    # still streaming into it (a pipe or a process substitution) can die of SIGPIPE.
    local _help
    _help="$(_own_rights_or_direct env "${_qa[@]}" "$_cl" --help </dev/null 2>/dev/null)" || true
    if grep -qF -- '--no-session-persistence' <<<"$_help"; then
      distiller+=" --no-session-persistence"
    fi
  fi

  local considered=0 processed=0 written=0 refused=0 dupes=0 skipped_live=0 skipped_done=0
  # DIVE-11004: atoms a sheet seat's pass leaves out (see --sheet below).
  local sheet_dropped=0 _own
  _own=$(printf '%s' "${MEMORY_SHEET_OWNER:-lodar}" | tr '[:upper:]' '[:lower:]')
  # Distiller runs of our own, found among the sessions and never distilled.
  local skipped_self=0
  local distill_failed=0
  # DIVE-4562: the subset of distill_failed that is an API-error refusal, i.e. a
  # seat that is NOT TRANSACTING. Counted separately because the two want
  # opposite responses: a model miss wants a silent retry, a refusal wants a
  # human. Folding them together is what made sixteen days of dead passes look
  # like ordinary retry noise.
  local distill_unauthed=0
  # Sessions read from their last ledgered byte rather than from the top.
  local continued=0
  local -a written_files=()
  # DIVE-5816: an auto-written atom has no author to re-check it, so on a pilot
  # seat it expires sooner than a hand-written one (30d against add's 60d).
  local -a truth_vt=()
  _memory_truth_on && truth_vt=(--valid-to="$(_memory_date_plus "$(date -u +%F)" "$_MEM_TRUTH_CONSOLIDATE_DAYS")")
  local now; now=$(date +%s)
  local t
  # Newest first: the most recent dead session is the one whose loss hurts most.
  while IFS= read -r t; do
    [ -f "$t" ] || continue
    [ "$processed" -ge "$max_sessions" ] && break
    considered=$((considered+1))
    local sid
    case "$t" in
      */.gemini/antigravity-cli/brain/*/.system_generated/logs/transcript.jsonl)
        sid="${t%/.system_generated/logs/transcript.jsonl}"
        sid="${sid##*/}" ;;
      *) sid=$(basename "$t" .jsonl) ;;
    esac
    local mt; mt=$(stat -c %Y "$t" 2>/dev/null || echo 0)
    local bytes; bytes=$(stat -c %s "$t" 2>/dev/null || echo 0)
    # (1) never the live session — including the one this pass is running in.
    if [ $(( (now - mt) / 60 )) -lt "$idle_min" ]; then
      skipped_live=$((skipped_live+1)); continue
    fi
    # (2) idempotence — same session at the same byte count is already distilled.
    if [ "$force" -ne 1 ] && grep -qF "$(printf '%s\t%s\t' "$sid" "$bytes")" "$ledger" 2>/dev/null; then
      skipped_done=$((skipped_done+1)); continue
    fi
    # (2b) never this command's own distiller runs. `claude --print` saves its
    # session like any other, under the CALLER's cwd (the heartbeat lane runs
    # from /root, so `-root/`), and newest-first then hands the next pass its
    # own last output: the same facts come back under new names, and with
    # --max-sessions=1 a real session loses the slot with no error. Matched on
    # the prompt's first line, not the dir, so it holds from any cwd and covers
    # the transcripts already on disk. Process substitution, not a pipe: under
    # pipefail `head | grep -q` can lose to SIGPIPE and read as "no match".
    # A Codex session log opens with its session_meta line, which carries the
    # seat's whole instructions, so its first prompt sits much further in.
    local _hb=8192; case "$t" in */rollout-*.jsonl) _hb=262144 ;; esac
    if grep -qF -- "${_MEM_CONSOLIDATE_PROMPT%%$'\n'*}" < <(head -c "$_hb" -- "$t" 2>/dev/null); then
      skipped_self=$((skipped_self+1)); continue
    fi
    # (3) continuation — the ledger is read per SESSION. A session with a row
    # at a smaller byte count grew after it was distilled: read it from that
    # byte on, not from the top, or the pass re-distils what it already wrote
    # and the model names the same facts anew. --force reads the whole file.
    local from=0
    if [ "$force" -ne 1 ]; then
      from=$(awk -F'\t' -v s="$sid" -v b="$bytes" \
        '$1==s && $2+0<b+0 && $2+0>m {m=$2+0} END{print m+0}' "$ledger" 2>/dev/null) || from=0
    fi
    local excerpt; excerpt=$(_memory_consolidate_excerpt "$t" "$max_chars" "$from") || excerpt=""
    if [ -z "$(printf '%s' "$excerpt" | tr -d '[:space:]')" ]; then
      skipped_done=$((skipped_done+1)); continue
    fi
    processed=$((processed+1))
    [ "$from" -gt 0 ] && continued=$((continued+1)) || :
    # What this session already produced, whether or not the ledger survived —
    # by an earlier pass or by the session's own hand (DIVE-712), which is why
    # the transcript goes in too. `add` refuses a repeated slug but not a
    # repeated fact under a new one; only the distiller can tell those apart,
    # so it is told.
    local prior="" preface=""
    prior=$(_memory_consolidate_prior_atoms "$dir" "$sid" "$t") || prior=""
    if [ "$from" -gt 0 ]; then
      preface="CONTINUATION: this session was already distilled up to an earlier point. The transcript below is ONLY what was written after that point."$'\n'
    fi
    if [ -n "$prior" ]; then
      preface+="ATOMS ALREADY WRITTEN FROM THIS SESSION, by an earlier pass or by the session itself. Do not return any of these facts again, under the same name or a new one, in this language or another. Return an atom only for a durable fact none of them states; if there is none, return {\"atoms\":[]}."$'\n'"$prior"$'\n'
    fi
    [ -n "$preface" ] && preface+=$'\n' || :
    local rawf; rawf=$(mktemp "${TMPDIR:-/tmp}/5dive-mem-distill.XXXXXX") || continue
    printf '%s\n\n%s---- TRANSCRIPT ----\n%s\n' "$_MEM_CONSOLIDATE_PROMPT" "$preface" "$excerpt" \
      | "${_dist_run[@]}" bash -c "$distiller" > "$rawf" 2>/dev/null || :
    # `x=$(cmd); rc=$?` ABORTS under the bundle's `set -euo pipefail` — errexit
    # fires on the assignment before $? is ever read. The harness runs `set +e`
    # (corpus convention) and so is structurally blind to this; measured against
    # the built bundle 2026-08-20. `|| rc=$?` is the form that survives both.
    local rows prc=0
    rows=$(_memory_consolidate_parse "$rawf") || prc=$?
    rm -f "$rawf"
    if [ "$prc" -eq 4 ]; then
      # DIVE-4562 — an API-error refusal. Same ledger contract as exit 3 (no
      # row, so the transcript is retried), but counted into its OWN bucket so
      # the scheduler above can tell "this seat is not transacting" from "the
      # model rambled once". Both are distiller failures; only this one is a
      # standing condition a human has to clear.
      distill_failed=$((distill_failed+1))
      distill_unauthed=$((distill_unauthed+1))
      continue
    fi
    if [ "$prc" -eq 3 ]; then
      # No ledger row on a distiller failure. Stamping one would retire the
      # transcript permanently on a transient auth blip — the backlog would be
      # silently consumed by an outage and never re-tried.
      distill_failed=$((distill_failed+1))
      continue
    fi
    local n_written=0 n_refused=0 n_dupe=0
    while IFS=$'\t' read -r a_type a_name a_desc a_conf a_body64; do
      [ -n "${a_name:-}" ] || continue
      local a_body; a_body=$(printf '%s' "$a_body64" | base64 -d 2>/dev/null) || continue
      # DIVE-11004 — a seat on a corrections sheet (the heartbeat passes
      # --sheet) loads none of its store, so the store is a lookup: keep
      # `reference` atoms (how-tos, where things are), and `feedback` that
      # names the owner, which is the sheet's feed (`memory sheet refresh`
      # takes the ones that credit him onto the sheet). Project logs, user
      # notes and other feedback are not written.
      if [ "$sheet" -eq 1 ]; then
        case "$a_type" in
          reference) ;;
          feedback)
            case "$(printf '%s %s' "$a_desc" "$a_body" | tr '[:upper:]' '[:lower:]')" in
              *"$_own"*) ;;
              *) sheet_dropped=$((sheet_dropped+1)); continue ;;
            esac ;;
          *) sheet_dropped=$((sheet_dropped+1)); continue ;;
        esac
      fi
      if [ "$dry" -eq 1 ]; then
        (( JSON_MODE )) || echo "  would write: [$a_type] $a_name — $a_desc"
        n_written=$((n_written+1)); continue
      fi
      # The ONE write path. No --store: consolidate cannot publish (DIVE-481).
      local addout addrc=0
      addout=$(printf '%s\n' "$a_body" | ( _MEM_HIST_DEFER=1 _memory_add \
          --name="$a_name" --type="$a_type" --description="$a_desc" \
          --confidence="$a_conf" \
          --provenance="distilled from session $sid ($(date -u +%F))" \
          --evidence="run:$sid" ${truth_vt+"${truth_vt[@]}"} \
          --no-check="auto-distilled by memory consolidate — no author present to write a check (DIVE-3885)" ) 2>&1) || addrc=$?
      if [ "$addrc" -eq 0 ]; then
        n_written=$((n_written+1))
        written_files+=("$dir/${a_type}_$(printf '%s' "$a_name" | tr '-' '_').md")
        # DIVE-3711: NOT in --json. This is the one line only a PRODUCING pass
        # prints, so leaving it on stdout means the envelope is unparseable
        # exactly when atoms were written — `jq -s` over "  ✓ …" + {…} errors,
        # the sweep reads no atom count, and a seat that worked is filed under
        # could-not-run with zero atoms. That is this row's defect wearing the
        # fix's clothes: the headline number stays zero for the working case.
        (( JSON_MODE )) || echo "  ✓ [$a_type] $a_name"
      elif grep -q 'already exists' <<<"$addout"; then
        n_dupe=$((n_dupe+1))
      else
        # A refusal is a RESULT, not an error to swallow: the secret tripwire
        # firing on a distilled atom is exactly the case we want counted and
        # visible, and it must never look like "nothing was found".
        n_refused=$((n_refused+1))
        echo "  ✗ refused [$a_type] $a_name — $(printf '%s' "$addout" | tail -1)" >&2
      fi
    done <<< "$rows"
    written=$((written+n_written)); refused=$((refused+n_refused)); dupes=$((dupes+n_dupe))
    # Ledger last, and only on a real pass: a dry run must leave the backlog
    # exactly as it found it, or the first real pass silently skips everything.
    if [ "$dry" -eq 0 ]; then
      printf '%s\t%s\t%s\t%s\t%s\n' "$sid" "$bytes" "$(date -u +%FT%TZ)" "$n_written" "$n_refused" >> "$ledger"
    fi
  done < <(_memory_consolidate_transcripts "$harness")

  # DIVE-4284 — THE REGROWTH CONTROL. `memory router` was a one-shot: a task
  # rediscovered the problem, compacted eight seats, and 4.5 hours later the
  # files were already 30-91% regrown (quinn's measurement on DIVE-4222). The
  # growth does not come from this pass — it comes from every `memory add`
  # between passes, which is why the check is UNCONDITIONAL here and not gated on
  # having written an atom: a seat that distilled nothing can still be over the
  # limit because its author appended twenty lines by hand.
  #
  # Over-limit is measured against the LOADER's limit and regenerated to the
  # router's BUDGET, deliberately lower, so the next appends have headroom and
  # this does not re-fire on every pass.
  #
  # Known residual: if the router cannot get under the limit even at its floor
  # (a huge hand-written router:keep block), each pass re-runs it and leaves
  # another MEMORY.md.pre-router-* backup. That case is LOUD on stderr rather
  # than silently retried away, because an index nothing can shrink is an
  # operator decision about the keep block, not a thing this pass may fix.
  local idx="$dir/MEMORY.md"
  local idx_limit idx_budget
  idx_limit=$(_memory_index_limit)
  idx_budget=$(_memory_router_budget)
  local idx_before=0 idx_after=0 idx_rerouted=false idx_over=false idx_still_over=false
  idx_before=$(stat -c %s "$idx" 2>/dev/null || echo 0)
  idx_after="$idx_before"
  if [ "$idx_before" -gt "$idx_limit" ]; then
    idx_over=true
    if [ "$dry" -eq 1 ]; then
      idx_still_over=true
      (( JSON_MODE )) || echo "  index: ${idx_before} B is over the ${idx_limit} B loader limit — would re-invoke the router (budget ${idx_budget}); dry run, not touched"
    else
      # A subshell + `|| rc=$?`: `_memory_router` can `fail` (no node, an
      # unwritable store), and that must not take the consolidate pass with it —
      # atoms already landed. Same errexit-safe form as the parse call above.
      local rout="" rrc=0
      rout=$( _memory_router --root="$dir" --budget="$idx_budget" --write 2>&1 ) || rrc=$?
      idx_after=$(stat -c %s "$idx" 2>/dev/null || echo "$idx_before")
      if [ "$rrc" -eq 0 ] && [ "$idx_after" -le "$idx_limit" ]; then
        idx_rerouted=true
        (( JSON_MODE )) || echo "  index: was ${idx_before} B, over the ${idx_limit} B loader limit — router re-invoked → ${idx_after} B (budget ${idx_budget}); hand edits between the router:keep markers carried over"
      else
        idx_still_over=true
        [ "$idx_after" -le "$idx_limit" ] || idx_rerouted=false
        # Never silent, and never folded into the atom counts: an index the
        # router could not bring under the limit is loaded TRUNCATED at every
        # session start, which is the whole defect this row exists to remove.
        echo "  INDEX OVER LIMIT: ${idx} is ${idx_after} B against a ${idx_limit} B loader limit and the router did not bring it under (rc ${rrc}) — the TAIL of this index is being dropped at every session load, with no error. Run \`5dive memory router --write\` and check the router:keep block." >&2
        [ -n "$rout" ] && printf '%s\n' "$rout" | sed 's/^/    router: /' >&2 || :
      fi
    fi
  fi

  # DIVE-3711: a pass in which EVERY attempted distillation failed wrote nothing,
  # and must not exit 0. The old contract — rc 0 whatever happened — is exactly
  # what let the heartbeat log "13 seat(s) distilled" every 6h for four days
  # while the fleet-wide ledger held ONE row: the sweep incremented its success
  # counter on rc, and rc could not tell "wrote atoms" from "the CLI is not
  # logged in". A PARTIAL failure still exits 0 (real work landed) and stays loud
  # on stderr and in the JSON — only a wholly-failed pass is a failed pass, and
  # a pass with nothing to distil (processed=0) is not a failure at all.
  local pass_rc=0
  if [ "$distill_failed" -gt 0 ] && [ "$distill_failed" -ge "$processed" ]; then
    pass_rc=$E_AUTH_REQUIRED
  fi
  local hist_rev=""
  if [ "$dry" -eq 0 ]; then
    hist_rev=$(_memory_hist_commit "$dir" "consolidate: $written atom(s) from $processed session(s)" 2>/dev/null) || hist_rev=""
  fi

  if (( JSON_MODE )); then
    jq -nc --argjson considered "$considered" --argjson processed "$processed" \
       --argjson written "$written" --argjson refused "$refused" --argjson dupes "$dupes" \
       --argjson live "$skipped_live" --argjson done "$skipped_done" \
       --argjson self "$skipped_self" \
       --argjson dfail "$distill_failed" \
       --argjson dunauth "$distill_unauthed" \
       --argjson continued "$continued" \
       --argjson sdrop "$sheet_dropped" \
       --argjson ok "$([ "$pass_rc" -eq 0 ] && echo true || echo false)" \
       --argjson ibefore "$idx_before" --argjson iafter "$idx_after" \
       --argjson ilimit "$idx_limit" --argjson ibudget "$idx_budget" \
       --argjson iover "$idx_over" --argjson irouted "$idx_rerouted" \
       --argjson istill "$idx_still_over" \
       --arg store "$dir" --arg ledger "$ledger" --argjson dry "$([ "$dry" -eq 1 ] && echo true || echo false)" \
       --arg hrev "$hist_rev" \
      '{ok:$ok, data:{store:$store, ledger:$ledger, dry_run:$dry, considered:$considered,
        history_rev:(if $hrev=="" then null else $hrev end),
        processed:$processed, processed_continued:$continued,
        atoms_written:$written, atoms_refused:$refused,
        atoms_duplicate:$dupes, sheet_dropped:$sdrop, skipped_live:$live, skipped_consolidated:$done,
        skipped_own_distiller_runs:$self,
        distiller_failed:$dfail, distiller_unauthed:$dunauth,
        index_bytes_before:$ibefore, index_bytes_after:$iafter,
        index_limit:$ilimit, index_router_budget:$ibudget,
        index_over_limit:$iover, index_rerouted:$irouted,
        index_still_over_limit:$istill}}'
  else
    echo "consolidate: $processed session(s) distilled → $written atom(s) into $dir"
    echo "  skipped: $skipped_live live (touched < ${idle_min}m ago) · $skipped_done already consolidated · $skipped_self own distiller run(s) · $dupes duplicate atom(s)"
    [ "$sheet_dropped" -gt 0 ] && echo "  sheet seat: $sheet_dropped atom(s) left out (only reference and the owner's corrections are kept)" || :
    [ "$continued" -gt 0 ] && echo "  continued: $continued regrown session(s) read from where the last pass stopped" || :
    # Trailing `[ x ] && echo` is the last command of the function under errexit
    # when the test is false — it would return 1 and abort the caller. `|| :`.
    [ "$refused" -gt 0 ] && echo "  refused: $refused atom(s) — see stderr (tripwire/validation)" >&2 || :
    # Loud, and never folded into "0 atoms": a distiller that cannot answer is a
    # different event from a session with nothing worth keeping.
    [ "$distill_failed" -gt 0 ] && echo "  DISTILLER FAILED on $distill_failed session(s) — not ledgered, will retry next pass (is the CLI logged in?)" >&2 || :
    # DIVE-4562: louder than the line above, and deliberately so. A retry is the
    # right answer to a model miss and the WRONG answer here — this one repeats
    # every pass until a person acts, and the retry is what hid it.
    [ "$distill_unauthed" -gt 0 ] && echo "  NOT TRANSACTING: $distill_unauthed of those were an API-error refusal (not logged in / spend or usage limit). Retrying will not clear it — this seat needs a human to restore auth or raise the limit." >&2 || :
    [ "$dry" -eq 1 ] && echo "  (dry run — nothing written, ledger untouched)" || :
  fi
  # An INTENTIONAL non-zero exit has to claim the reason, or the EXIT-trap
  # backstop overprints a second envelope ("exited 6 without reporting a reason —
  # this is a bug in the CLI") after the real one. Only `fail`/`policy_refuse`
  # set that flag on their own, and this path uses neither: the pass reported
  # itself, fully, in the block above. Measured against the BUILT bundle — the
  # corpus harness sources the function directly and never sees the trap.
  [ "$pass_rc" -eq 0 ] || mark_reported
  return "$pass_rc"
}

# memory get — DIVE-3821 stage 2: fetch full bodies for the slugs stage 1 named.
#
# The always-loaded index does not scale (main: 634 atoms, 40,991 bytes against a
# 24.4 KB load limit — the tail is silently dropped). claude-mem (Apache-2.0)
# solves the same problem by never loading a flat index: `search` returns rows,
# `get_observations(ids)` fetches only what was chosen. Same idea, our store —
# no new dependency, the ranking and the lifecycle envelope are unchanged.
_memory_get() {
  local slugs=() maxtok=8000 roots="" store="all" agent=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --max-tokens=*) maxtok="${1#*=}" ;;
      --roots=*)      roots="${1#*=}" ;;
      --store=*)      store="${1#*=}" ;;
      --agent=*)      agent="${1#*=}" ;;
      -h|--help)      _memory_usage; return 0 ;;
      --*)            fail "$E_USAGE" "memory get: unknown flag: $1" ;;
      *)              slugs+=("$1") ;;
    esac
    shift
  done
  [ "${#slugs[@]}" -gt 0 ] || { _memory_usage; fail "$E_USAGE" "memory get: at least one slug is required (get them from \`memory search --index\`)"; }
  require_node "memory get"
  case "$store" in all|mine|wiki) : ;; *) fail "$E_VALIDATION" "bad --store '$store' (all | mine | wiki)" ;; esac
  if [ -n "$roots" ] && { [ "$store" != "all" ] || [ -n "$agent" ]; }; then
    fail "$E_USAGE" "--roots overrides scoping — don't combine it with --store/--agent"
  fi
  roots="$(_memory_resolve_roots "$store" "$agent" "$roots")"

  local js; js="$(mktemp -t 5dive-memget.XXXXXX.mjs)" || fail "$E_GENERIC" "mktemp failed"
  # shellcheck disable=SC2064
  trap "rm -f '$js'" RETURN
  cat > "$js" <<'MEMGETJS'
// DIVE-3821 — fetch-by-slug over the same roots `memory search` ranks.
import fs from "node:fs";
import path from "node:path";
const argv = process.argv.slice(2);
const opt = (k, d) => { const h = argv.find((a) => a.startsWith(`--${k}=`)); return h ? h.slice(k.length + 3) : d; };
const wanted = argv.filter((a) => !a.startsWith("--"));
const MAX_TOKENS = Number(opt("max-tokens", 8000));
const ROOTS = String(opt("roots", "")).split(",").filter(Boolean);
const TRUTH = String(opt("truth", "0")) === "1";   // DIVE-5816 pilot seat
const TODAY = new Date().toISOString().slice(0, 10);
const estTokens = (s) => Math.ceil(s.length / 4);
function mdFiles(root) {
  const out = [];
  const walk = (d) => {
    let ents; try { ents = fs.readdirSync(d, { withFileTypes: true }); } catch { return; }
    for (const e of ents) { const full = path.join(d, e.name); if (e.isDirectory()) walk(full); else if (e.isFile() && e.name.endsWith(".md")) out.push(full); }
  };
  walk(root); return out;
}
// DIVE-5816: the same two conditions recall demotes on — an expiry in the past,
// or an authored check that went red. Empty when the fact is not flagged.
function outdated(text) {
  const fm = /^---\n([\s\S]*?)\n---\n?/.exec(text);
  if (!fm) return "";
  const f = (k) => { const m = new RegExp(`^\\s*${k}:\\s*["']?(.+?)["']?\\s*$`, "m").exec(fm[1]); return m ? m[1].trim() : ""; };
  const r = [];
  if (f("check_status").toLowerCase() === "stale") r.push(`check red${f("checked_at") ? ` ${f("checked_at")}` : ""}`);
  const vt = f("valid_to"); if (vt && vt < TODAY) r.push(`expired ${vt}`);
  return r.join(", ");
}
// DIVE-10026: confidence: low or a no_check: reason. Shown on every seat, pilot or
// not: an unchecked note relayed as a fact is the failure (2026-11-24).
function unchecked(text) {
  const fm = /^---\n([\s\S]*?)\n---\n?/.exec(text);
  if (!fm) return "";
  const f = (k) => { const m = new RegExp(`^\\s*${k}:\\s*["']?(.+?)["']?\\s*$`, "m").exec(fm[1]); return m ? m[1].trim() : ""; };
  const r = [];
  if (f("confidence").toLowerCase() === "low") r.push("confidence: low");
  const nc = f("no_check"); if (nc) r.push(`no check: ${nc}`);
  return r.join("; ");
}
// Slug normalisation: a row prints the frontmatter `name` when there is one and
// the basename otherwise, and the two differ by - vs _ often enough that an
// exact-match-only fetch would refuse slugs it had just printed.
const norm = (s) => String(s).toLowerCase().replace(/\.md$/, "").replace(/[^a-z0-9]+/g, "");
const byKey = new Map();   // normalised key -> file (first writer wins; both keys registered)
const files = [];
for (const root of ROOTS) for (const f of mdFiles(root)) files.push(f);
for (const f of files) {
  let text = ""; try { text = fs.readFileSync(f, "utf-8"); } catch { continue; }
  const fm = /^---\n([\s\S]*?)\n---\n?/.exec(text);
  const keys = [path.basename(f).replace(/\.md$/, "")];
  if (fm) {
    const n = /^\s*name:\s*["']?(.+?)["']?\s*$/m.exec(fm[1]);
    if (n) keys.push(n[1].trim());
  }
  for (const k of keys) { const nk = norm(k); if (nk && !byKey.has(nk)) byKey.set(nk, f); }
}
let used = 0, found = 0;
const missing = [];
for (const w of wanted) {
  const f = byKey.get(norm(w));
  if (!f) { missing.push(w); continue; }
  let body = ""; try { body = fs.readFileSync(f, "utf-8"); } catch { missing.push(w); continue; }
  const od = TRUTH ? outdated(body) : "";   // before any truncation can cut the frontmatter
  const uc = unchecked(body);
  const home = process.env.HOME || "";
  const rel = f.replace(`${home}/.claude/projects/`, "").replace(`${home}/projects/5dive/`, "").replace(`${process.env.FIVE_PROJECTS_ROOT || "/nonexistent"}/`, "");
  let cost = estTokens(body);
  let note = "";
  if (used + cost > MAX_TOKENS) {
    const room = Math.max(0, MAX_TOKENS - used) * 4;
    if (room < 400) { console.log(`\n══ ${w} ══  (SKIPPED — token ceiling ${MAX_TOKENS} reached; re-run with fewer slugs or --max-tokens=)`); continue; }
    body = body.slice(0, room);
    note = `\n… TRUNCATED at the ${MAX_TOKENS}-token ceiling — raise --max-tokens= or fetch this slug alone.`;
    cost = estTokens(body);
  }
  used += cost; found++;
  console.log(`\n══ ${w}  ›  ${rel} ══\n`);
  // DIVE-5816: the warning goes ABOVE the body — a reader who acts on the first
  // lines of a fact must meet it before the claim, not after.
  if (uc) console.log(`UNCHECKED, treat as a lead (${uc}) — verify it before you act on it or pass it on as a fact.\n`);
  if (od) console.log(`⚠ may be outdated (${od}) — re-verify before acting on it.\n`);
  console.log(body.trimEnd() + note);
}
if (missing.length) {
  // A miss names near neighbours: the usual cause is a slug typed from memory
  // rather than copied off a row, and a bare "not found" sends the caller back
  // to a full search it already paid for.
  const all = [...byKey.keys()];
  for (const m of missing) {
    const nm = norm(m);
    const near = all.filter((k) => k.includes(nm.slice(0, Math.max(4, Math.floor(nm.length / 2)))) || nm.includes(k)).slice(0, 5);
    console.error(`memory get: no atom for '${m}'${near.length ? ` — did you mean: ${near.join(", ")}` : ""}`);
  }
}
console.log(`\n— fetched ${found}/${wanted.length} slug(s), ~${used} tokens —`);
// Every slug missing is a failed fetch; a partial fetch still delivered work.
process.exit(found === 0 ? 4 : 0);
MEMGETJS
  local truth=0; _memory_truth_on && truth=1
  # DIVE-10001: rc 4 (nothing resolved) is a reported miss — the helper printed
  # "no atom for …" — so claim it, or the EXIT-trap backstop overprints the
  # "bug in the CLI" banner on a plain not-found (as the distill pass does above).
  local rc=0
  FIVE_PROJECTS_ROOT="$(box_projects_root)" node "$js" "${slugs[@]}" --max-tokens="$maxtok" --roots="$roots" --truth="$truth" || rc=$?
  [ "$rc" -eq 0 ] || mark_reported
  return "$rc"
}

# memory router — DIVE-3821: rebuild an always-loaded MEMORY.md as a ROUTER.
#
# The flat index is a treadmill: every atom added grows the file every session
# loads, and past the limit the loader drops the TAIL silently — so the oldest
# facts stop existing without a single error line. The fix is to stop
# enumerating. The router carries the recall protocol, a typed topic map, and
# the newest atoms; the other N-hundred stay on disk, unchanged, reachable
# through `memory search --index` + `memory get`. NOTHING is deleted.
_memory_router() {
  local root="" agent="" budget="" recent=20 write=0 annotate_only=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --annotate-only) annotate_only=1; write=1 ;;
      --root=*)    root="${1#*=}" ;;
      --agent=*)   agent="${1#*=}" ;;
      --budget=*)  budget="${1#*=}" ;;
      --recent=*)  recent="${1#*=}" ;;
      --write)     write=1 ;;
      -h|--help)   _memory_usage; return 0 ;;
      *)           fail "$E_USAGE" "memory router: unknown argument: $1" ;;
    esac
    shift
  done
  require_node "memory router"
  # DIVE-4284: one definition of the budget, shared with the regrowth control in
  # `memory consolidate` — a re-invoke that regenerated to a different number
  # than a hand run would is two controls, not one.
  [ -n "$budget" ] || budget=$(_memory_router_budget)
  local _named="$root"
  if [ -z "$root" ]; then
    # Own (or --agent's) primary store = the one with the most atoms.
    local cand best="" bestn=-1 n
    local IFS=,
    for cand in $(_memory_own_roots "$agent"); do
      n=$(find "$cand" -maxdepth 1 -name '*.md' 2>/dev/null | wc -l)
      if [ "$n" -gt "$bestn" ]; then bestn="$n"; best="$cand"; fi
    done
    unset IFS
    root="$best"
  fi
  [ -n "$root" ] && [ -d "$root" ] || fail "$E_NOT_FOUND" "no memory store found${agent:+ for agent '$agent'} — pass --root=<dir>"
  # DIVE-12083: a folder the caller named is written with the caller's access. This
  # account's own stores, and --agent's, are not the caller's choice of path.
  local -a _rt_run=(command)
  [[ -z "$_named" || ",$(_memory_own_roots "$agent")," == *",$root,"* ]] || _rt_run=(_own_rights_or_direct)
  "${_rt_run[@]}" test -w "$root" || [ "$write" -eq 0 ] || fail "$E_PERMISSION" "can't write $root/MEMORY.md (per-user 0600 — run as that agent, or as root)"

  local js; js="$(mktemp -t 5dive-memrouter.XXXXXX.mjs)" || fail "$E_GENERIC" "mktemp failed"
  # shellcheck disable=SC2064
  trap "rm -f '$js'" RETURN
  cat > "$js" <<'MEMROUTERJS'
// DIVE-3821 — generate a bounded router in place of a flat, truncating index.
import fs from "node:fs";
import path from "node:path";
const argv = process.argv.slice(2);
const opt = (k, d) => { const h = argv.find((a) => a.startsWith(`--${k}=`)); return h ? h.slice(k.length + 3) : d; };
const ROOT = opt("root", "");
const BUDGET = Number(opt("budget", 20000));
const RECENT = Number(opt("recent", 20));
const WRITE = String(opt("write", "0")) === "1";
const TRUTH = String(opt("truth", "0")) === "1";            // DIVE-5816 pilot seat
const ANNOTATE_ONLY = String(opt("annotate-only", "0")) === "1";
const TODAY = new Date().toISOString().slice(0, 10);
const INDEX = path.join(ROOT, "MEMORY.md");

const STOP = new Set("a an and are as at be but by for from has have if in into is it its of on or that the than then there these this to was were will with you your our we not no never only own one two md the its it's about after against all also any because been before being both can cannot did do does doing done down during each few first for further had having here how i if into itself just more most must my nor now off once other out over own same should so some such take that's their them themselves they this those through too under until up very what when where which while who whom why will would".split(/\s+/));
// DIVE-8108: Unicode words (a-z0-9 dropped every Cyrillic/CJK topic word);
// a CJK run counts as its character bigrams, as in memory search.
const CJK_RUN = /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}]+/gu;
const tokenize = (s) => String(s).toLowerCase().replace(/`[^`]*`/g, " ").replace(CJK_RUN, (r) => { const cs = [...r]; return " " + (cs.length < 2 ? "" : cs.slice(0, -1).map((c, i) => c + cs[i + 1]).join(" ")) + " "; }).split(/[^\p{L}\p{M}\p{N}]+/u).filter((t) => ([...t].length > 2 || (t && /^[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}]{2}$/u.test(t))) && !STOP.has(t) && !/^\d+$/.test(t));

let entries;
try { entries = fs.readdirSync(ROOT, { withFileTypes: true }); } catch (e) { console.error(`memory router: cannot read ${ROOT}`); process.exit(5); }
const atoms = [];
for (const e of entries) {
  if (!e.isFile() || !e.name.endsWith(".md")) continue;
  if (e.name === "MEMORY.md") continue;
  const full = path.join(ROOT, e.name);
  let text = "", st;
  try { text = fs.readFileSync(full, "utf-8"); st = fs.statSync(full); } catch { continue; }
  const fm = /^---\n([\s\S]*?)\n---\n?/.exec(text);
  const field = (k) => { if (!fm) return ""; const m = new RegExp(`^\\s*${k}:\\s*["']?(.+?)["']?\\s*$`, "m").exec(fm[1]); return m ? m[1].trim() : ""; };
  let desc = field("description").replace(/^>\s*/, "");
  if (!desc) {
    for (const l of text.replace(fm ? fm[0] : "", "").split("\n")) {
      const t = l.trim();
      if (!t || t.startsWith("#") || t.startsWith("|") || t.startsWith("-")) continue;
      desc = t; break;
    }
  }
  let type = field("type") || (fm ? (/^\s*metadata:/m.test(fm[1]) && /type:\s*(\w+)/m.exec(fm[1]) || [])[1] : "") || "";
  if (!type) { const p = e.name.split("_")[0]; type = ["user", "feedback", "project", "reference"].includes(p) ? p : "other"; }
  atoms.push({ slug: field("name") || e.name.replace(/\.md$/, ""), file: e.name, desc, type, mtime: st.mtimeMs, bytes: st.size,
    validTo: field("valid_to"), checkStatus: field("check_status").toLowerCase(), checkedAt: field("checked_at") });
}
atoms.sort((a, b) => b.mtime - a.mtime);

// DIVE-5816 — "may be outdated" where the seat READS memory. This file is loaded
// every turn, so a pinned line pointing at an expired or check-red atom is the
// most-read copy of that fact; search and get flagging it is not enough. The
// marker sits right after the link (or the newest-list slug) it is about, and it
// is STRIPPED before anything else, so re-running is idempotent and a fact that
// goes green again loses its marker. Stripping runs on every seat — a seat
// without the pilot has no markers, so its output is unchanged.
const MARK_RE = / ⚠ may be outdated \([^)]*\)/g;
const OUTDATED = new Map();
for (const a of atoms) {
  const r = [];
  if (a.checkStatus === "stale") r.push(`check red${a.checkedAt ? ` ${a.checkedAt}` : ""}`);
  if (a.validTo && a.validTo < TODAY) r.push(`expired ${a.validTo}`);
  if (r.length) { OUTDATED.set(a.file, r.join(", ")); OUTDATED.set(a.slug, r.join(", ")); }
}
let flagged = 0;
function annotate(text) {
  const t = text.replace(MARK_RE, "");
  if (!TRUTH) return t;
  const mark = (m, key) => { const r = OUTDATED.get(key); if (!r) return m; flagged++; return `${m} ⚠ may be outdated (${r})`; };
  return t
    .replace(/\]\(([^)\s]+?\.md)\)/g, (m, f) => mark(m, path.basename(f)))
    .replace(/^- `([^`]+)`/gm, (m, slug) => mark(m, slug));
}
if (ANNOTATE_ONLY) {
  // The nightly pass: re-flag the index as it stands, never regenerate it — a
  // regeneration would back the file up every night and reorder what the seat
  // reads. Only the markers move.
  let cur;
  try { cur = fs.readFileSync(INDEX, "utf-8"); } catch { console.log(`memory router: no ${INDEX} — nothing to flag`); process.exit(0); }
  const next = annotate(cur);
  if (next !== cur) {
    const tmp = `${INDEX}.tmp-${process.pid}`;
    fs.writeFileSync(tmp, next, { mode: fs.statSync(INDEX).mode & 0o777 });
    fs.renameSync(tmp, INDEX);
  }
  console.log(`memory router: ${flagged} line(s) in ${INDEX} flagged "may be outdated"${next !== cur ? "" : " (unchanged)"}`);
  process.exit(0);
}

// Carry a hand-written block over verbatim. Direction, standing orders, the one
// or two lines an agent wants in EVERY context — a generated router that eats
// those is a regression, so the generator never owns them.
const KEEP_RE = /<!--\s*router:keep-start\s*-->([\s\S]*?)<!--\s*router:keep-end\s*-->/;
let keep = "";
let oldBytes = 0;
try { const cur = fs.readFileSync(INDEX, "utf-8"); oldBytes = Buffer.byteLength(cur); const m = KEEP_RE.exec(cur); if (m) keep = m[1].trim(); } catch {}

const byType = new Map();
for (const a of atoms) { if (!byType.has(a.type)) byType.set(a.type, []); byType.get(a.type).push(a); }
const typeOrder = [...byType.keys()].sort((x, y) => byType.get(y).length - byType.get(x).length);

function topics(list, k) {
  const c = new Map();
  for (const a of list) for (const t of new Set(tokenize(`${a.slug} ${a.desc}`))) c.set(t, (c.get(t) ?? 0) + 1);
  return [...c.entries()].filter(([, n]) => n >= 2).sort((a, b) => b[1] - a[1]).slice(0, k).map(([t, n]) => `${t}·${n}`);
}
// ROOT is <home>/.claude/projects/<slug>/memory — four levels up is the home
// directory, and the seat name is its basename. Three levels reached `.claude`
// and every regenerated router was titled "(.claude)".
const AGENT = path.basename(path.dirname(path.dirname(path.dirname(path.dirname(ROOT))))).replace(/^agent-/, "") || "this seat";

function build(kTopics, nRecent) {
  const L = [];
  L.push(`# Memory router (${AGENT}) — ${atoms.length} atoms`);
  // Structural marker. `memory doctor` keys its unindexed-file exemption on THIS
  // and on nothing else, so the exemption cannot be handed to a flat index by
  // quoting the router's own documentation. Do not remove it by hand.
  L.push("<!-- router:generated -->");
  L.push("");
  L.push("**This file is not the map. It is the router.** Enumerating every atom here is what");
  L.push("made the old index outgrow the load limit — past it the loader drops the TAIL with no");
  L.push("error, so the oldest facts stop existing silently. Nothing was deleted to shrink this:");
  L.push(`all ${atoms.length} atoms are on disk in this directory, reachable in two stages.`);
  L.push("");
  L.push("```");
  L.push('5dive memory search --index "<topic>"      # stage 1: slug + one line + score');
  L.push("5dive memory get <slug> [<slug>...]        # stage 2: full bodies, only what you chose");
  L.push("```");
  L.push("");
  L.push("**An empty stage-1 result is evidence of absence; a short router is not.** Search before");
  L.push("you conclude a fact is not here, and search with the words the FACT would use, not the");
  L.push("words your task uses.");
  if (keep) { L.push(""); L.push("<!-- router:keep-start -->"); L.push(keep); L.push("<!-- router:keep-end -->"); }
  L.push("");
  L.push("## What is in the store");
  L.push("");
  for (const t of typeOrder) {
    const list = byType.get(t);
    const tt = topics(list, kTopics);
    L.push(`- **${t}** — ${list.length} atoms${tt.length ? ` · ${tt.join(", ")}` : ""}`);
  }
  if (nRecent > 0) {
    L.push("");
    L.push(`## Newest ${Math.min(nRecent, atoms.length)} atoms`);
    L.push("");
    L.push("(The only atoms named by slug here. Everything older is found by searching.)");
    L.push("");
    for (const a of atoms.slice(0, nRecent)) {
      let d = a.desc || "";
      if (d.length > 100) d = d.slice(0, 100) + " …";
      L.push(`- \`${a.slug}\`${d ? ` — ${d}` : ""}`);
    }
  }
  L.push("");
  L.push(`_Generated by \`5dive memory router\` on ${new Date().toISOString().slice(0, 10)} (DIVE-3821). Re-run it after a \`memory consolidate\` pass; hand edits belong between the router:keep markers._`);
  L.push("");
  return L.join("\n");
}

// Fit to budget by shrinking what is cheapest to lose first: the recent list,
// then the topic keywords. The preamble is the protocol — it never shrinks,
// because a router that cannot say how to fetch is worse than no router.
let out = "", kT = 14, nR = RECENT;
for (;;) {
  flagged = 0;
  out = annotate(build(kT, nR));
  if (Buffer.byteLength(out) <= BUDGET) break;
  if (nR > 0) { nR = Math.max(0, nR - 5); continue; }
  if (kT > 3) { kT -= 3; continue; }
  break;   // preamble + one line per type is the floor; report it honestly below.
}
const newBytes = Buffer.byteLength(out);
if (WRITE) {
  const stamp = new Date().toISOString().replace(/[-:T]/g, "").slice(0, 14);
  const bak = `${INDEX}.pre-router-${stamp}`;
  try { if (fs.existsSync(INDEX)) fs.copyFileSync(INDEX, bak); } catch (e) { console.error(`memory router: backup failed (${e.message}) — refusing to overwrite`); process.exit(5); }
  fs.writeFileSync(INDEX, out);
  console.log(`memory router: wrote ${INDEX}`);
  console.log(`  ${atoms.length} atoms indexed · ${oldBytes} B → ${newBytes} B (budget ${BUDGET}) · ${nR} named, ${atoms.length - nR} reachable by search only`);
  if (oldBytes) console.log(`  previous index kept at ${bak}`);
  if (newBytes > BUDGET) console.error(`  WARNING: ${newBytes} B still over the ${BUDGET} B budget with the recent list and keywords at their floor`);
} else {
  console.log(out);
  console.error(`\n— dry run: ${atoms.length} atoms · ${oldBytes} B → ${newBytes} B (budget ${BUDGET}). Pass --write to replace MEMORY.md (the old one is backed up).`);
}
MEMROUTERJS
  local truth=0; _memory_truth_on && truth=1
  local rrc=0
  chmod 644 "$js"   # the generator, no data: the account it runs as must read it
  "${_rt_run[@]}" node "$js" --root="$root" --budget="$budget" --recent="$recent" --write="$write" \
    --truth="$truth" --annotate-only="$annotate_only" || rrc=$?
  # DIVE-9741: a rewritten index is an edit like any other.
  if [ "$rrc" -eq 0 ] && [ "$write" -eq 1 ] && { [ "${_rt_run[0]}" = command ] || ! _own_rights_at_root; }; then
    _memory_hist_commit "$root" "router: MEMORY.md rebuilt" >/dev/null 2>&1 || true
  fi
  return "$rrc"
}

# memory size — DIVE-4284 item 3: the READ that makes the regrowth visible.
#
# The silent tail-drop hid a 367 KB index on one seat for weeks (DIVE-4222)
# because nothing on the box ever printed the one number that mattered. This
# prints bytes / limit / over-or-under per always-loaded index, so the hourly
# count, `agent list` and a cron line can all consume the same answer.
#
# It reads EVERY store under the home, not just the one `consolidate` picks: a
# seat with two project dirs loads whichever matches its cwd, so a check that
# looked at one of them would pass while the loaded one was truncated.
_memory_size() {
  local agent="" all=0 strict=0 root=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --agent=*)  agent="${1#*=}" ;;
      --root=*)   root="${1#*=}" ;;
      --all)      all=1 ;;
      --strict)   strict=1 ;;
      -h|--help)  _memory_usage; return 0 ;;
      *)          fail "$E_USAGE" "memory size: unknown argument: $1" ;;
    esac
    shift
  done
  [ "$all" -eq 1 ] && [ -n "$agent" ] && fail "$E_USAGE" "memory size: --all and --agent are exclusive"

  local limit; limit=$(_memory_index_limit)
  local budget; budget=$(_memory_router_budget)

  # Candidate index files, one per line, plus the homes we could not even look
  # inside — kept apart so the second can never be mistaken for the first.
  local -a idxs=() blind_homes=()
  local f
  if [ -n "$root" ]; then
    idxs=("$root/MEMORY.md")
  elif [ "$all" -eq 1 ]; then
    # Every home on the box. Per-user stores are 0600, so a non-root caller sees
    # only its own — reported as unreadable rather than skipped, because
    # "0 seats over" from a caller that could not look is the DIVE-4222 defect.
    # A home whose stores cannot even be ENUMERATED (0700, a non-root caller)
    # yields nothing from the glob, and a silent nothing is exactly the "0 over"
    # a caller who could not look must never be handed. Such a home is carried in
    # its OWN list, not as a synthetic path in `idxs` — a fabricated path would
    # fall through the loop's "does this file exist" test and land in the
    # no-index-yet bucket, i.e. it would report a home it could not open as a
    # home with nothing in it. That is the fail-open this whole read exists to
    # remove. FIVEDIVE_HOMES_ROOT is the test seam; the fleet path is /home.
    local h
    for h in "${FIVEDIVE_HOMES_ROOT:-/home}"/*; do
      [ -d "$h/.claude/projects" ] || continue
      local got=0
      while IFS= read -r f; do idxs+=("$f"); got=1; done < <(ls -1 "$h"/.claude/projects/*/memory/MEMORY.md 2>/dev/null)
      if [ "$got" -eq 0 ] && [ ! -r "$h/.claude/projects" ]; then
        blind_homes+=("$h")
      fi
    done
  else
    local d
    local IFS=,
    for d in $(_memory_own_roots "$agent"); do idxs+=("$d/MEMORY.md"); done
    unset IFS
  fi
  [ "${#idxs[@]}" -gt 0 ] || [ "${#blind_homes[@]}" -gt 0 ] || fail "$E_NOT_FOUND" "no always-loaded memory index found${agent:+ for agent '$agent'} (looked for ~/.claude/projects/*/memory/MEMORY.md)"

  local rows="" n_over=0 n_seen=0 n_unreadable=0 n_missing=0
  for h in "${blind_homes[@]:-}"; do
    [ -n "$h" ] || continue
    n_unreadable=$((n_unreadable+1))
    local bseat; bseat=$(basename "$h"); bseat="${bseat#agent-}"
    rows+=$(printf '%s\t%s\t%s\t-1\t0\tfalse\n' "$bseat" "$h/.claude/projects" "(stores not enumerable)")$'\n'
  done
  for f in "${idxs[@]:-}"; do
    [ -n "$f" ] || continue
    local store; store=$(dirname "$f")
    # <home>/.claude/projects/<slug>/memory — FOUR levels up is the home, and the
    # home's basename is the seat. Three levels reaches `.claude`, which is what
    # every row was labelled before this was measured against a real store.
    local seat; seat=$(basename "$(dirname "$(dirname "$(dirname "$(dirname "$store")")")")"); seat="${seat#agent-}"
    # A store with NO index yet is not an unreadable index. Conflating the two
    # makes --strict red on a brand-new store and buries a REAL unreadable one in
    # noise — measured on this seat, which has three index-less project dirs.
    if [ ! -e "$f" ]; then
      n_missing=$((n_missing+1)); continue
    fi
    if [ ! -r "$f" ]; then
      n_unreadable=$((n_unreadable+1))
      rows+=$(printf '%s\t%s\t%s\t-1\t0\tfalse\n' "$seat" "$store" "$f")$'\n'
      continue
    fi
    n_seen=$((n_seen+1))
    local bytes; bytes=$(stat -c %s "$f" 2>/dev/null || echo 0)
    local atoms; atoms=$(find "$store" -maxdepth 1 -name '*.md' ! -name 'MEMORY.md' 2>/dev/null | wc -l)
    local routed=false
    grep -q '<!-- router:generated -->' "$f" 2>/dev/null && routed=true
    [ "$bytes" -gt "$limit" ] && n_over=$((n_over+1))
    rows+=$(printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$seat" "$store" "$f" "$bytes" "$atoms" "$routed")$'\n'
  done

  if (( JSON_MODE )); then
    printf '%s' "$rows" | jq -R -s --argjson limit "$limit" --argjson budget "$budget" \
      --argjson over "$n_over" --argjson unreadable "$n_unreadable" \
      --argjson missing "$n_missing" '
      { ok: true, data: {
          limit: $limit, router_budget: $budget, over_limit: $over,
          unreadable: $unreadable, no_index: $missing,
          indexes: [ split("\n")[] | select(length > 0) | split("\t")
            | { agent: .[0], store: .[1], index: .[2],
                bytes: (.[3]|tonumber), atoms: (.[4]|tonumber),
                router_generated: (.[5] == "true"),
                readable: ((.[3]|tonumber) >= 0),
                over: ((.[3]|tonumber) > $limit),
                over_by: (if (.[3]|tonumber) > $limit then (.[3]|tonumber) - $limit else 0 end) } ] } }'
  else
    echo "memory index size — limit ${limit} B (past it the loader drops the TAIL, with no error); router regenerates to ${budget} B"
    echo ""
    local seat store idx bytes atoms routed
    while IFS=$'\t' read -r seat store idx bytes atoms routed; do
      [ -n "${seat:-}" ] || continue
      if [ "$bytes" -lt 0 ]; then
        printf '  %-6s %-10s %s\n' "?" "$seat" "unreadable (per-user 0600 — run as that seat, or as root): $idx"
        continue
      fi
      if [ "$bytes" -gt "$limit" ]; then
        printf '  %-6s %-10s %8s B / %s B  OVER BY %s  %s atoms  %s%s\n' \
          "OVER" "$seat" "$bytes" "$limit" "$((bytes - limit))" "$atoms" "$store" \
          "$([ "$routed" = true ] && echo " (router-generated, regrown since)" || echo " (flat index — never routed)")"
      else
        printf '  %-6s %-10s %8s B / %s B  %s atoms  %s\n' "under" "$seat" "$bytes" "$limit" "$atoms" "$store"
      fi
    done <<< "$rows"
    echo ""
    if [ "$n_over" -gt 0 ]; then
      echo "  ${n_over} of ${n_seen} index(es) OVER the limit — each is being loaded TRUNCATED at every session start." >&2
      echo "  Fix: 5dive memory router --write   (or --agent=<seat> --write as root; hand edits between the router:keep markers survive, nothing is deleted)" >&2
    fi
    [ "$n_unreadable" -gt 0 ] && echo "  ${n_unreadable} index(es) could not be read — this is NOT a clean result." >&2 || :
    [ "$n_missing" -gt 0 ] && echo "  ${n_missing} store(s) have no MEMORY.md yet (nothing to load, nothing to check)." || :
  fi

  # --strict makes this a CHECK a cron line / selfcheck can branch on. Default
  # stays 0 so the read is a read: a plain `memory size` in a pipeline must not
  # abort the pipeline for reporting the truth it was asked for.
  if [ "$strict" -eq 1 ] && { [ "$n_over" -gt 0 ] || [ "$n_unreadable" -gt 0 ]; }; then
    mark_reported
    return "$E_VALIDATION"
  fi
  return 0
}

# memory truth — DIVE-5816: the pilot's switch and its nightly pass.
#
# `run` does four things, in this order, on the seat's OWN stores only (never
# the shared wiki — this is a one-seat pilot and the wiki is every seat's):
#   1. BACKFILL. An atom with neither a `check:` nor a `valid_to` gets
#      valid_to = its own date + 60d: compiled_at / created / updated when the
#      frontmatter has one, else the file's mtime. Its OWN date, so a store's
#      old facts honestly read "may be outdated" now instead of all expiring on
#      one day two months out. Idempotent: an atom that has either is skipped,
#      so the nightly re-run only reaches what was written since (including the
#      files the harness writes directly, which never pass through `add`).
#      mtime is PRESERVED — the router ranks "newest" by it, and a backfill that
#      touched every file would make the whole store look written today.
#      Nothing is deleted and no body is edited. A file with no frontmatter is
#      counted, not rewritten: it has no description, and a frontmatter block
#      with none would make recall show its first field as the description.
#   2. CHECK. `memory check` over the same stores (stamps fresh/stale/unknown).
#   3. FLAG. Re-flag each store's MEMORY.md in place (`router --annotate-only`).
#   4. LOG. Append ONE line — the line the pilot is judged on.
_memory_truth() {
  local sub="${1:-status}"; [ $# -gt 0 ] && shift
  local log="" dry=0 timeout_s=20
  local -a _log_run=(command)   # a --log is written with the caller's access (DIVE-12083)
  while [ $# -gt 0 ]; do
    case "$1" in
      --log=*)     log="${1#*=}"; _log_run=(_own_rights_or_direct) ;;
      --timeout=*) timeout_s="${1#*=}" ;;
      --dry-run)   dry=1 ;;
      --json)      JSON_MODE=1 ;;
      -h|--help)   _memory_usage; return 0 ;;
      *)           fail "$E_USAGE" "memory truth: unknown argument: $1" ;;
    esac
    shift
  done
  # The STORE OWNER, not the invoker: under `sudo -u <seat>` SUDO_USER names
  # whoever typed it, and the log line must name the seat whose memory it counts.
  local seat; seat=$(id -un); seat="${seat#agent-}"
  [ -n "$log" ] || log="${FIVEDIVE_MEMORY_TRUTH_LOG:-${STATE_DIR:-/var/lib/5dive}/memory-truth/${seat}.log}"
  local sw; sw=$(_memory_truth_switch)
  case "$sub" in
    on)
      mkdir -p "$(dirname "$sw")" || fail "$E_GENERIC" "cannot create $(dirname "$sw")"
      printf '# DIVE-5816 memory-truth pilot: ON for %s since %s. `5dive memory truth off` (or deleting this file) turns it off.\n' "$seat" "$(date -u +%F)" > "$sw"
      echo "memory truth: ON for $seat ($sw)"
      echo "  new unchecked memories now expire (add +${_MEM_TRUTH_ADD_DAYS}d, consolidate +${_MEM_TRUTH_CONSOLIDATE_DAYS}d); recall says \"may be outdated\"."
      echo "  backfill + nightly: 5dive memory truth run   (log: $log)"
      return 0 ;;
    off)
      [ -f "$sw" ] && rm -f -- "$sw"
      echo "memory truth: OFF for $seat — expiries already written stay in the files; recall stops saying \"may be outdated\"."
      return 0 ;;
    status)
      if _memory_truth_on; then echo "memory truth: ON for $seat ($sw)"; else echo "memory truth: OFF for $seat (no $sw)"; fi
      echo "  log: $log"
      [ -r "$log" ] && echo "  last: $(tail -n 1 "$log")" || :
      return 0 ;;
    run) : ;;
    *) fail "$E_USAGE" "memory truth: unknown subcommand '$sub' (on | off | status | run)" ;;
  esac

  _memory_truth_on || fail "$E_VALIDATION" "memory truth run: the pilot is OFF for $seat — turn it on with \`5dive memory truth on\` (it rewrites this seat's memory files, so it never runs on a seat that did not opt in)"
  command -v python3 >/dev/null 2>&1 || fail "$E_GENERIC" "memory truth needs python3"
  local roots; roots=$(_memory_own_roots)
  [ -n "$roots" ] || fail "$E_NOT_FOUND" "no memory store found under ~/.claude/projects/*/memory"
  # Refuse BEFORE touching anything if the line cannot be written: a pass that
  # backfilled and lost its log line is the one outcome the pilot cannot read.
  if [ "$dry" -eq 0 ] && ! { "${_log_run[@]}" test -w "$log" || { "${_log_run[@]}" test ! -e "$log" && "${_log_run[@]}" test -w "$(dirname "$log")"; }; }; then
    fail "$E_PERMISSION" "memory truth: cannot append to $log — create its dir writable by $(id -un) (e.g. install -d -m 2775 -g claude $(dirname "$log")), or pass --log=<path>"
  fi

  local _py
  read -r -d '' _py <<'TRUTHPY' || :
import datetime, json, os, re, sys
mode, roots, days, write = sys.argv[1], [r for r in sys.argv[2].split(",") if r], int(sys.argv[3]), sys.argv[4] == "1"
today = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d")
FM = re.compile(r"\A---\n(.*?)\n---\n", re.S)
DATE = re.compile(r"(\d{4}-\d{2}-\d{2})")
def has(front, key):
    return re.search(r"^[ \t]*%s:" % re.escape(key), front, re.M) is not None
def val(front, key):
    m = re.search(r'^[ \t]*%s:[ \t]*["\']?(.*?)["\']?[ \t]*$' % re.escape(key), front, re.M)
    return m.group(1) if m else ""
def files():
    for root in roots:
        for dirpath, dirnames, names in os.walk(root):
            dirnames[:] = [d for d in dirnames if not d.startswith(".")]
            for n in sorted(names):
                if n.endswith(".md") and n not in ("MEMORY.md", "index.md"):
                    yield os.path.join(dirpath, n)
c = dict(atoms=0, no_frontmatter=0, with_check=0, no_check=0, expired=0, dated=0, swept=0, sweep_failed=0)
for path in files():
    try:
        text = open(path, encoding="utf-8", errors="replace").read()
    except OSError:
        continue
    c["atoms"] += 1
    m = FM.match(text)
    if not m:
        c["no_frontmatter"] += 1; c["no_check"] += 1
        continue
    front = m.group(1)
    if has(front, "check"):
        c["with_check"] += 1
    else:
        c["no_check"] += 1
    vt = val(front, "valid_to")
    if mode == "sweep" and not has(front, "check") and not has(front, "valid_to"):
        base = ""
        for k in ("compiled_at", "created", "updated"):
            d = DATE.search(val(front, k))
            if d:
                base = d.group(1); break
        st = os.stat(path)
        if not base:
            base = datetime.datetime.fromtimestamp(st.st_mtime, datetime.timezone.utc).strftime("%Y-%m-%d")
        vt = (datetime.date.fromisoformat(base) + datetime.timedelta(days=days)).isoformat()
        # Own-store layout nests the envelope under `metadata:` (the same place
        # `memory add` writes it); a top-level frontmatter gets it top-level.
        meta = re.search(r"^metadata:[ \t]*$", front, re.M)
        if meta:
            nxt = re.match(r"\n([ \t]+)", front[meta.end():])
            ind = nxt.group(1) if nxt else "  "
            new_front = front[:meta.end()] + "\n" + ind + "valid_to: " + vt + front[meta.end():]
        else:
            new_front = front + "\nvalid_to: " + vt
        if write:
            try:
                with open(path, "w", encoding="utf-8") as fh:
                    fh.write("---\n" + new_front + "\n---\n" + text[m.end():])
                os.utime(path, ns=(st.st_atime_ns, st.st_mtime_ns))
            except OSError:
                c["sweep_failed"] += 1; continue
        c["swept"] += 1
    if vt:
        if vt < today: c["expired"] += 1
        else: c["dated"] += 1
print(json.dumps(c))
TRUTHPY

  local sweep
  sweep=$(python3 -I -c "$_py" sweep "$roots" "$_MEM_TRUTH_ADD_DAYS" "$([ "$dry" -eq 1 ] && echo 0 || echo 1)") \
    || fail "$E_GENERIC" "memory truth: the backfill pass failed to run"

  # `memory check` exits 1 when a fact went stale — a RESULT here, not a crash —
  # and can `fail`, so it runs in a subshell and only its JSON is read.
  local chk="" fresh="?" stale="?" unknown="?"
  chk=$( ( JSON_MODE=1 _memory_check --roots="$roots" --timeout="$timeout_s" $([ "$dry" -eq 1 ] && echo --dry-run) ) 2>/dev/null ) || :
  if printf '%s' "$chk" | jq -e '.data.total' >/dev/null 2>&1; then
    fresh=$(printf '%s' "$chk" | jq '.data.fresh'); stale=$(printf '%s' "$chk" | jq '.data.stale'); unknown=$(printf '%s' "$chk" | jq '.data.unknown')
  else
    echo "memory truth: the check pass did not report — fresh/stale/unknown logged as '?'" >&2
  fi

  # Counts AFTER the backfill and the check, so expired/no_check describe the
  # store as it now stands. A dry run counts what the sweep WOULD leave.
  local cnt
  if [ "$dry" -eq 1 ]; then cnt="$sweep"
  else cnt=$(python3 -I -c "$_py" count "$roots" "$_MEM_TRUTH_ADD_DAYS" 0) || fail "$E_GENERIC" "memory truth: the count pass failed to run"
  fi

  local flagged=0 r n
  local -a rr=()
  IFS=, read -r -a rr <<<"$roots"
  if [ "$dry" -eq 0 ]; then
    for r in "${rr[@]}"; do
      [ -f "$r/MEMORY.md" ] || continue
      n=$( ( _memory_router --root="$r" --annotate-only ) 2>&1 | grep -oE '[0-9]+ line\(s\)' | grep -oE '^[0-9]+' ) || n=""
      if [ -n "$n" ]; then flagged=$((flagged + n)); else echo "memory truth: could not re-flag $r/MEMORY.md" >&2; fi
    done
  fi

  local line
  line="$(date -u +%FT%TZ) seat=$seat atoms=$(jq '.atoms' <<<"$cnt") fresh=$fresh stale=$stale unknown=$unknown expired=$(jq '.expired' <<<"$cnt") no_check=$(jq '.no_check' <<<"$cnt") dated=$(jq '.dated' <<<"$cnt") swept=$(jq '.swept' <<<"$sweep") no_frontmatter=$(jq '.no_frontmatter' <<<"$cnt") index_flagged=$flagged"
  if [ "$dry" -eq 0 ]; then
    printf '%s\n' "$line" | "${_log_run[@]}" bash -c 'cat >>"$1"' _ "$log" || fail "$E_PERMISSION" "memory truth: could not append to $log"
  fi
  if (( JSON_MODE )); then
    jq -nc --arg line "$line" --arg log "$log" --argjson dry "$([ "$dry" -eq 1 ] && echo true || echo false)" \
      --argjson sweep "$sweep" --argjson counts "$cnt" \
      '{ok:true, data:{dry_run:$dry, log:$log, line:$line, sweep:$sweep, counts:$counts}}'
  else
    echo "$line"
    [ "$dry" -eq 1 ] && echo "  (dry run — nothing written, no line appended to $log)" || echo "  appended to $log"
  fi
  return 0
}

# ---- memory history / restore / snapshot (DIVE-9741) -----------------------
#
# Every store keeps an edit-by-edit LOCAL history: a git repo whose git dir
# lives INSIDE the store (`<store>/.5dive-history`) and whose work tree is the
# store itself. Nothing is pushed, there is no remote, no model turn is spent.
#
# Why inside the store and not under ~/.local or /var/lib: the history then has
# exactly the store's own readers. An agent's store sits under its 0700 home
# (~/.claude), and its git dir is made 0700 on top; the shared wiki's git dir is
# group-shared, because whoever can read the wiki can already read every page
# in it. A history that lived anywhere else would need its own permission
# story, and that is the story that goes wrong.
#
# Commits come from: `memory add`, `memory consolidate` (before AND after the
# pass, so an agent's direct edits since the last snapshot are their own
# commit), `memory router --write`, `memory restore`, and the heartbeat's
# cheap periodic `memory snapshot` per seat (no model). The first commit is the
# store as found — that is how an existing box gets history on update.
#
# Bounded: text files only (md/txt/tsv/json/yaml), and any file over
# MEMORY_HISTORY_MAX_KB (default 8192) is left out. Not lower: our own fleet
# wiki's index.md is 3.7 MB (2026-12-01) and is the page edited most — a cap
# under it would silently keep no history of the one file that needs it most. MEMORY_HISTORY=off turns
# every commit off; history/restore still read what exists.
#
# Restore is a NEW commit that writes the old wording back. Nothing is ever
# rewritten, reset or force-anything: a restore is itself restorable.
_MEM_HIST_GITDIR=".5dive-history"

_memory_hist_on() { [ "${MEMORY_HISTORY:-on}" != "off" ]; }

_memory_hist_cap_kb() {
  local k="${MEMORY_HISTORY_MAX_KB:-8192}"
  [[ "$k" =~ ^[0-9]+$ ]] && [ "$k" -gt 0 ] || k=8192
  printf '%s\n' "$k"
}

# Whose name a commit carries: the pre-sudo invoker, like `memory add`'s
# compiled_by, so a shared-wiki history says which seat wrote each edit.
_memory_hist_who() { local w="${SUDO_USER:-$(id -un 2>/dev/null)}"; printf '%s\n' "${w#agent-}"; }

# DIVE-10950: who git (and every file write into a history) runs as. root never
# runs it AS ROOT in a git dir a seat can write: the shared wiki's history is
# group-writable by design, so any seat can plant a hook, a core.fsmonitor, a
# filter driver or a symlink there, and the hourly root snapshot would run or
# follow it as uid 0 (CONFIRMED live by DIVE-10955). Prints nothing to run as
# the caller unchanged; "<uid>:<gid>" to drop to that identity first:
#   - not root, or root on a root-owned history (and config) nobody else can
#     write: as is;
#   - root on a private store (owner-only modes): as the store's own owner,
#     who is the only one who could have written it;
#   - root on anything group/other-writable or seat-owned: as `nobody` in the
#     dir's group, which can do exactly what any seat in that group can do.
# A missing history is judged by the store it would be made in.
_memory_hist_euid() { id -u; }
_memory_hist_runas() { # <store>
  [ "$(_memory_hist_euid)" = 0 ] || return 0
  local store="$1" gd="$1/$_MEM_HIST_GITDIR" probe u g m safe=0 cu cm
  probe="$gd"; [ -e "$gd" ] || [ -L "$gd" ] || probe="$store"
  read -r u g m < <(stat -c '%u %g %a' -- "$probe" 2>/dev/null) || return 1
  [[ "$u" =~ ^[0-9]+$ && "$g" =~ ^[0-9]+$ && "$m" =~ ^[0-7]+$ ]] || return 1
  if [ "$u" = 0 ] && [ $(( 0$m & 022 )) -eq 0 ]; then
    safe=1
    if [ "$probe" = "$gd" ] && { [ -e "$gd/config" ] || [ -L "$gd/config" ]; }; then
      read -r cu cm < <(stat -c '%u %a' -- "$gd/config" 2>/dev/null) || cu=x
      { [ "$cu" = 0 ] && [ ! -L "$gd/config" ] && [ $(( 0$cm & 022 )) -eq 0 ]; } || safe=0
    fi
  fi
  [ "$safe" -eq 1 ] && return 0
  if [ "$u" != 0 ] && [ $(( 0$m & 022 )) -eq 0 ] && [ ! -L "$probe" ]; then
    printf '%s:%s\n' "$u" "$g"; return 0
  fi
  local nb; nb=$(id -u nobody 2>/dev/null) || nb=65534
  printf '%s:%s\n' "$nb" "$g"
}

# Run <cmd> as <runas> (from _memory_hist_runas; empty = as is). Fails closed:
# a drop that cannot be made is a missed snapshot, never a root git.
_memory_hist_as() { # <runas> <cmd...>
  local r="$1"; shift
  [ -n "$r" ] || { "$@"; return; }
  command -v setpriv >/dev/null 2>&1 || return 1
  env -u XDG_CONFIG_HOME HOME=/nonexistent \
    setpriv --reuid="${r%%:*}" --regid="${r#*:}" --clear-groups -- "$@"
}

# git, pinned to one store. Runs from INSIDE the store so a pathspec means a
# path in the store. The caller's global and system git config are ignored
# (a seat's core.hooksPath, signing or templates must not reach a memory
# commit), and safe.directory is opened for this one call: the shared wiki's
# git dir is owned by whichever seat made it, and root reading a seat's history
# is the other owner mismatch. Both are reads/writes the file modes already
# allow — safe.directory only stops git second-guessing them.
# DIVE-10950: hooks and fsmonitor are off for every caller (a memory commit
# never wanted one, and one seat must not run another's), and root drops to
# _memory_hist_runas's identity first — the repo config itself is still read,
# so only the drop closes the config-borne vectors (filter drivers, textconv).
# DIVE-10950: the history's own config holds only what `git init` writes. A
# shared history is group-writable, so any seat can add a filter driver, a
# textconv, an include or a pager there, and the NEXT seat that commits (an
# admin seat with sudo, say) would run it. Every caller refuses a history whose
# config carries any other key; the root drop above is the second wall.
# (core.worktree is init's own and inert: GIT_WORK_TREE always overrides it.)
_MEM_HIST_CONFIG_OK=" core.repositoryformatversion core.filemode core.bare core.logallrefupdates core.worktree core.sharedrepository core.ignorecase core.precomposeunicode core.symlinks receive.denynonfastforwards extensions.objectformat "
_memory_hist_config_clean() { # <store>
  local cfg="$1/$_MEM_HIST_GITDIR/config" k
  [ -e "$cfg" ] || [ -L "$cfg" ] || return 0
  [ -f "$cfg" ] && [ ! -L "$cfg" ] || return 1
  local keys; keys=$(GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
    git config --file "$cfg" --no-includes --name-only --list 2>/dev/null) || return 1
  while IFS= read -r k; do
    [ -n "$k" ] || continue
    case "$_MEM_HIST_CONFIG_OK" in *" ${k,,} "*) ;; *)
      printf '5dive memory: refusing the history in %s — its config carries %s, which no memory commit writes (DIVE-10950)\n' "$1" "$k" >&2
      return 1 ;;
    esac
  done <<<"$keys"
  return 0
}

_memory_hist_git() { # <store> <git args...>
  local store="$1"; shift
  local who; who=$(_memory_hist_who)
  local runas; runas=$(_memory_hist_runas "$store") || return 1
  _memory_hist_config_clean "$store" || return 1
  ( cd -- "$store" 2>/dev/null || exit 1
    # Every file git writes takes the history's own privacy: a group-shared
    # (wiki) history stays group-writable, any other stays the owner's alone.
    # Not the caller's umask — a seat's 022 would leave COMMIT_EDITMSG and the
    # index world-readable inside a 0700 dir it was never meant to widen.
    local m; m=$(stat -c %a "$store/$_MEM_HIST_GITDIR" 2>/dev/null) || m=""
    if [ -n "$m" ] && [ $(( 0$m & 020 )) -ne 0 ]; then umask 002; elif [ -n "$m" ]; then umask 077; fi
    _memory_hist_as "$runas" env -u GIT_INDEX_FILE -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES \
        GIT_DIR="$store/$_MEM_HIST_GITDIR" GIT_WORK_TREE="$store" \
        GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 \
        git -c safe.directory='*' -c core.quotepath=off -c commit.gpgsign=false \
            -c core.hooksPath=/dev/null -c core.fsmonitor=false \
            -c user.name="$who" -c user.email="$who@5dive.local" "$@" )
}

# Is <store> the shared wiki (group history) rather than a private store?
_memory_hist_is_wiki() {
  local w; w=$(_memory_wiki_root)
  [ -n "$w" ] && [ "$(cd -- "$1" 2>/dev/null && pwd -P)" = "$(cd -- "$w" 2>/dev/null && pwd -P)" ]
}

# Make the store's history if it has none. Private stores: 0700, the store
# owner only. The wiki: group-shared (setgid root keeps the group), so the next
# seat that publishes can commit too.
_memory_hist_init() { # <store>
  local store="$1" gd="$1/$_MEM_HIST_GITDIR"
  [ -L "$gd" ] && return 1                  # never through a link
  [ -d "$gd" ] && return 0
  [ -w "$store" ] || return 1
  # DIVE-10950: every write below goes through the same identity git runs as.
  # Between `init` and these writes a seat can plant links in a group-shared
  # history, and root's `>>`/`chmod`/`>` would follow them anywhere.
  local runas; runas=$(_memory_hist_runas "$store") || return 1
  if _memory_hist_is_wiki "$store"; then
    ( umask 002; _memory_hist_git "$store" init -q --template= --shared=group ) >/dev/null 2>&1 || return 1
    ( umask 002; _memory_hist_as "$runas" sh -c ': >> "$1"; chmod 664 "$1"' _ "$gd/5dive-commit.lock" ) >/dev/null 2>&1 || true
  else
    ( umask 077; _memory_hist_git "$store" init -q --template= ) >/dev/null 2>&1 || return 1
    _memory_hist_as "$runas" chmod 700 "$gd" 2>/dev/null || true
    ( umask 077; _memory_hist_as "$runas" sh -c ': >> "$1"' _ "$gd/5dive-commit.lock" ) >/dev/null 2>&1 || true
  fi
  # Text only. Last match wins, so the git dir's own exclusion comes last.
  # Written under the same umask as the git dir it lives in.
  local um=077; _memory_hist_is_wiki "$store" && um=002
  ( umask "$um"; _memory_hist_as "$runas" sh -c 'mkdir -p "$1/info" && shift && d="$1" && shift \
      && printf "%s\n" "$@" > "$d"' _ "$gd" "$gd/info/exclude" \
      '*' '!*/' '!*.md' '!*.txt' '!*.tsv' '!*.json' '!*.yaml' '!*.yml' \
      '*.lock' '*.tmp' "/$_MEM_HIST_GITDIR/" ) >/dev/null 2>&1 || return 1
  return 0
}

# Commit whatever changed in <store>. Prints the new short rev when it made a
# commit, nothing when there was nothing to commit. Never fails its caller's
# verb: every call site is best-effort (`|| true`) — a history that could not
# be written is a missed snapshot, not a failed `memory add`.
_memory_hist_commit() { # <store> <message>
  local store="$1" msg="$2"
  _memory_hist_on || return 0
  [ -d "$store" ] || return 1
  command -v git >/dev/null 2>&1 || return 1
  local gd="$store/$_MEM_HIST_GITDIR" first=0
  # A private store is committed by its own seat only. root (the heartbeat, a
  # `router --agent`) writing objects into a seat's 0700 history would leave
  # files that seat can no longer write, and its next commit would fail.
  _memory_hist_is_wiki "$store" || [ -O "$store" ] || return 1
  [ -d "$gd" ] || first=1
  _memory_hist_init "$store" || return 1
  local cap; cap=$(_memory_hist_cap_kb)
  # One writer at a time per store (the wiki has many seats). Waits briefly,
  # then gives up: the next snapshot picks the change up.
  # The lock is a courtesy: a seat that cannot open it still commits, and git's
  # own index lock keeps two writers from tearing the index.
  # DIVE-10950: root on a history it does not trust skips it — opening a
  # seat-planted link with `>>` as root creates its target anywhere.
  local lra; lra=$(_memory_hist_runas "$store") || lra=refuse
  if [ -z "$lra" ] && { exec 202>>"$gd/5dive-commit.lock"; } 2>/dev/null; then
    command -v flock >/dev/null 2>&1 && { flock -w 10 202 || { exec 202>&-; return 1; }; }
  fi
  local big=() f rel
  while IFS= read -r -d '' f; do
    rel="${f#"$store"/}"; big+=("$rel")
  done < <(find "$store" -path "$gd" -prune -o -type f -size +"${cap}"k -print0 2>/dev/null)
  # Oversized files never enter the object store; one that GREW past the cap
  # leaves the tree from here on (its earlier, smaller versions stay).
  if [ "${#big[@]}" -gt 0 ]; then
    printf '%s\0' "${big[@]}" | _memory_hist_git "$store" rm -q --cached --ignore-unmatch \
      --pathspec-from-file=- --pathspec-file-nul >/dev/null 2>&1 || true
  fi
  { printf '.\0'; for rel in ${big[@]+"${big[@]}"}; do printf ':(exclude,literal)%s\0' "$rel"; done; } \
    | _memory_hist_git "$store" add -A --pathspec-from-file=- --pathspec-file-nul >/dev/null 2>&1 \
    || { exec 202>&-; return 1; }
  local rc=0
  if [ "$first" -eq 0 ] && _memory_hist_git "$store" rev-parse -q --verify HEAD >/dev/null 2>&1 \
     && _memory_hist_git "$store" diff --cached --quiet >/dev/null 2>&1; then
    exec 202>&-; return 0                    # nothing changed
  fi
  [ "$first" -eq 1 ] && msg="history begins: the store as found${msg:+ (then: $msg)}"
  _memory_hist_git "$store" commit -q --allow-empty -m "$msg" >/dev/null 2>&1 || rc=1
  [ "$rc" -eq 0 ] && _memory_hist_git "$store" rev-parse --short=12 HEAD 2>/dev/null
  exec 202>&-
  return "$rc"
}

# The stores `snapshot`/`history`/`restore` act on. mine → every own memory
# dir (each has its own history); wiki → the shared wiki; --agent → that
# seat's dirs, which only root can read (the same 0600 rule as `search`).
_memory_hist_stores() { # <store> <agent>
  local store="$1" agent="$2" r=""
  case "$store" in
    mine) r=$(_memory_own_roots "$agent") ;;
    wiki) r=$(_memory_wiki_root) ;;
    all)  r=$(_memory_own_roots "$agent"); local w; w=$(_memory_wiki_root)
          [ -n "$w" ] && r="${r:+$r,}$w" ;;
  esac
  printf '%s\n' "$r" | tr ',' '\n' | sed '/^$/d'
}

# Paths in <store>'s history (now or ever) that a slug names. `-` and `_` are
# interchangeable and the own-store type prefix is optional, as in `get`.
_memory_hist_resolve() { # <store> <slug>
  local store="$1" want; want=$(printf '%s' "${2%.md}" | tr '-' '_')
  { _memory_hist_git "$store" log --all --format= --name-only 2>/dev/null
    find "$store" -path "$store/$_MEM_HIST_GITDIR" -prune -o -type f -name '*.md' -printf '%P\n' 2>/dev/null
  } | sed '/^$/d' | sort -u | while IFS= read -r p; do
    local b; b=$(basename "$p" .md | tr '-' '_')
    case "$b" in
      "$want"|user_"$want"|feedback_"$want"|project_"$want"|reference_"$want") printf '%s\n' "$p" ;;
    esac
  done
}

_memory_hist_args() { # shared flag parsing → globals H_STORE H_AGENT H_ROOT H_LIMIT H_AT H_SLUG H_MSG
  H_STORE=mine; H_AGENT=""; H_ROOT=""; H_LIMIT=20; H_AT=""; H_SLUG=""; H_MSG=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --store=*)   H_STORE="${1#*=}" ;;
      --agent=*)   H_AGENT="${1#*=}" ;;
      --root=*)    H_ROOT="${1#*=}" ;;
      --limit=*)   H_LIMIT="${1#*=}" ;;
      --at=*)      H_AT="${1#*=}" ;;
      --message=*) H_MSG="${1#*=}" ;;
      -h|--help)   _memory_usage; return 2 ;;
      --*)         fail "$E_USAGE" "memory $H_VERB: unknown flag: $1" ;;
      *)           [ -z "$H_SLUG" ] || fail "$E_USAGE" "memory $H_VERB: one slug at a time"; H_SLUG="$1" ;;
    esac
    shift
  done
  case "$H_STORE" in mine|wiki|all) : ;; *) fail "$E_VALIDATION" "bad --store '$H_STORE' (mine | wiki${H_ALL_OK:+ | all})" ;; esac
  [ "$H_STORE" != all ] || [ -n "${H_ALL_OK:-}" ] || fail "$E_VALIDATION" "bad --store 'all' (mine | wiki)"
  [[ "$H_LIMIT" =~ ^[0-9]+$ ]] && [ "$H_LIMIT" -gt 0 ] || fail "$E_VALIDATION" "--limit must be a positive number"
  if [ -n "$H_AGENT" ]; then
    [ "$H_STORE" = wiki ] && fail "$E_USAGE" "--agent names a private store; it can't combine with --store=wiki"
    grep -qE '^[a-z0-9][a-z0-9_-]{0,63}$' <<<"$H_AGENT" || fail "$E_VALIDATION" "bad --agent '$H_AGENT'"
  fi
  if [ -n "$H_SLUG" ]; then
    grep -qE '^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$' <<<"$H_SLUG" || fail "$E_VALIDATION" "bad slug '$H_SLUG'"
  fi
  return 0
}

# Pick the ONE store a history/restore call is about. With a slug: the first
# store whose history knows it. Without: --root, else the seat's main store
# (the one with MEMORY.md), else the wiki. Sets H_S (store) and H_P (path in
# it, empty without a slug) — globals, not stdout, so a refusal's JSON envelope
# reaches the caller instead of a command substitution.
_memory_hist_pick() {
  H_S=""; H_P=""
  local s p
  if [ -n "$H_ROOT" ]; then
    [ -d "$H_ROOT" ] || fail "$E_NOT_FOUND" "no such store: $H_ROOT"
    s=$(cd -- "$H_ROOT" && pwd)
    [ -d "$s/$_MEM_HIST_GITDIR" ] && [ -r "$s/$_MEM_HIST_GITDIR" ] \
      || fail "$E_NOT_FOUND" "$s has no readable history yet (the first snapshot makes one: 5dive memory snapshot)"
    if [ -n "$H_SLUG" ]; then
      p=$(_memory_hist_resolve "$s" "$H_SLUG" | head -n1)
      [ -n "$p" ] || fail "$E_NOT_FOUND" "'$H_SLUG' is not in $s or its history"
    fi
    H_S="$s"; H_P="${p:-}"; return 0
  fi
  local stores; stores=$(_memory_hist_stores "$H_STORE" "$H_AGENT")
  if [ -n "$H_AGENT" ] && [ -z "$stores" ]; then
    fail "$E_PERMISSION" "can't read agent '$H_AGENT''s memory history (private to that seat — run as root)"
  fi
  [ -n "$stores" ] || fail "$E_NOT_FOUND" "no memory store found (looked in ~/.claude/projects/*/memory${H_STORE:+ for --store=$H_STORE})"
  local any=0
  while IFS= read -r s; do
    [ -d "$s/$_MEM_HIST_GITDIR" ] && [ -r "$s/$_MEM_HIST_GITDIR" ] || continue
    any=1
    if [ -n "$H_SLUG" ]; then
      p=$(_memory_hist_resolve "$s" "$H_SLUG" | head -n1)
      [ -n "$p" ] && { H_S="$s"; H_P="$p"; return 0; }
    elif [ "$H_STORE" = wiki ] || [ -f "$s/MEMORY.md" ]; then
      H_S="$s"; return 0
    fi
  done <<<"$stores"
  [ "$any" -eq 1 ] || fail "$E_NOT_FOUND" "no history yet for this store — the first snapshot makes one (5dive memory snapshot${H_STORE:+ --store=$H_STORE})"
  [ -n "$H_SLUG" ] && fail "$E_NOT_FOUND" "'$H_SLUG' is not in any history this seat can read (try --store=wiki, or the slug from \`memory search --index\`)"
  H_S=$(head -n1 <<<"$stores")
}

# memory snapshot [--store=mine|wiki|all] [--message=<why>]
_memory_snapshot() {
  local H_VERB=snapshot H_ALL_OK=1
  _memory_hist_args "$@" || return 0
  [ -z "$H_AGENT" ] || fail "$E_USAGE" "memory snapshot commits as the store's own seat — run it as that seat, not with --agent"
  local msg="${H_MSG:-snapshot}" s rev out=() failed=0 stores
  stores=$(_memory_hist_stores "$H_STORE" "")
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    if rev=$(_memory_hist_commit "$s" "$msg"); then
      out+=("$(jq -nc --arg s "$s" --arg r "$rev" '{store:$s, committed:($r!=""), rev:(if $r=="" then null else $r end)}')")
    else
      failed=$((failed+1))
      out+=("$(jq -nc --arg s "$s" '{store:$s, committed:false, error:"could not write this store history"}')")
    fi
  done <<<"$stores"
  if (( JSON_MODE )); then
    printf '%s\n' ${out[@]+"${out[@]}"} | jq -sc --argjson on "$(_memory_hist_on && echo true || echo false)" \
      '{ok:true, data:{history_on:$on, stores:.}}'
  else
    _memory_hist_on || echo "memory history is off on this box (MEMORY_HISTORY=off) — nothing committed"
    printf '%s\n' ${out[@]+"${out[@]}"} | jq -r 'if .committed then "✓ \(.store) → \(.rev)" elif .error then "✗ \(.store): \(.error)" else "· \(.store): no change" end'
  fi
  return 0
}

# memory history [<slug>] [--store=mine|wiki] [--agent=<name>] [--limit=N] [--at=<rev>]
_memory_history() {
  local H_VERB=history
  _memory_hist_args "$@" || return 0
  command -v git >/dev/null 2>&1 || fail "$E_NOT_FOUND" "git is not installed on this box — memory history needs it"
  local s p; _memory_hist_pick; s="$H_S"; p="$H_P"
  if [ -n "$H_AT" ]; then
    [ -n "$p" ] || fail "$E_USAGE" "--at shows one memory's past wording — name its slug"
    local rev; _memory_hist_rev "$s" "$H_AT"; rev="$H_REV"
    local body; body=$(_memory_hist_git "$s" show "$rev:$p" 2>/dev/null) \
      || fail "$E_NOT_FOUND" "'$H_SLUG' did not exist at $H_AT"
    if (( JSON_MODE )); then
      jq -nc --arg s "$s" --arg p "$p" --arg r "$rev" --arg b "$body" \
        '{ok:true, data:{store:$s, file:$p, rev:$r[0:12], body:$b}}'
    else printf '%s\n' "$body"; fi
    return 0
  fi
  local log
  if [ -n "$p" ]; then
    log=$(_memory_hist_git "$s" log -n "$H_LIMIT" --follow --format=$'\x1e%H\x1f%aI\x1f%an\x1f%s' --name-only -- "$p" 2>/dev/null) || log=""
  else
    log=$(_memory_hist_git "$s" log -n "$H_LIMIT" --format=$'\x1e%H\x1f%aI\x1f%an\x1f%s' --name-only 2>/dev/null) || log=""
  fi
  local revs
  revs=$(printf '%s' "$log" | jq -Rsc '
    split("\u001e") | map(select(length > 0)) | map(
      split("\n") as $l | ($l[0] | split("\u001f")) as $h
      | {rev: $h[0][0:12], at: $h[1], by: $h[2], message: $h[3],
         files: ($l[1:] | map(select(length > 0)))})')
  if (( JSON_MODE )); then
    jq -nc --arg s "$s" --arg p "$p" --arg slug "$H_SLUG" --argjson r "$revs" \
      '{ok:true, data:{store:$s, slug:(if $slug=="" then null else $slug end),
        file:(if $p=="" then null else $p end), revisions:$r}}'
  else
    echo "history of ${p:-$s}${p:+ (in $s)} — newest first"
    jq -r '.[] | "  \(.rev)  \(.at)  \(.by)  \(.message)\(if (.files|length) > 3 then "  [\(.files|length) files]" elif (.files|length) > 0 then "  [\(.files|join(", "))]" else "" end)"' <<<"$revs"
    [ "$(jq length <<<"$revs")" -gt 0 ] || echo "  (no revisions)"
    [ -n "$p" ] && echo "see one: 5dive memory history $H_SLUG --at=<rev> · bring it back: 5dive memory restore $H_SLUG --at=<rev>"
  fi
  return 0
}

# A rev the caller named, resolved to a full commit sha in <store>'s history
# (into H_REV — a global for the same reason as _memory_hist_pick).
_memory_hist_rev() { # <store> <rev>
  local r="$2" full
  [[ "$r" =~ ^[A-Za-z0-9][A-Za-z0-9~^._/-]{0,63}$ ]] || fail "$E_VALIDATION" "bad --at '$r' (a rev from \`memory history\`)"
  full=$(_memory_hist_git "$1" rev-parse -q --verify "$r^{commit}" 2>/dev/null) \
    || fail "$E_NOT_FOUND" "no revision '$r' in the history of $1"
  H_REV="$full"
}

# memory restore <slug> --at=<rev> [--store=mine|wiki] — bring back an old
# wording as a NEW commit. The current wording is snapshotted first, so the
# restore can itself be undone.
_memory_restore() {
  local H_VERB=restore
  _memory_hist_args "$@" || return 0
  [ -n "$H_SLUG" ] || fail "$E_USAGE" "memory restore: name the slug (from \`memory history\`)"
  [ -n "$H_AT" ]   || fail "$E_USAGE" "memory restore: --at=<rev> is required (from \`memory history $H_SLUG\`)"
  [ -z "$H_AGENT" ] || fail "$E_USAGE" "memory restore writes the store — run it as that seat, not with --agent"
  command -v git >/dev/null 2>&1 || fail "$E_NOT_FOUND" "git is not installed on this box — memory history needs it"
  local s p; _memory_hist_pick; s="$H_S"; p="$H_P"
  [ -w "$s" ] || fail "$E_PERMISSION" "$s is not writable by $(id -un)"
  local rev; _memory_hist_rev "$s" "$H_AT"; rev="$H_REV"
  local tmp; tmp=$(mktemp "$s/.restore.XXXXXX.tmp") || fail "$E_GENERIC" "mktemp in $s failed"
  if ! _memory_hist_git "$s" show "$rev:$p" > "$tmp" 2>/dev/null; then
    rm -f "$tmp"; fail "$E_NOT_FOUND" "'$H_SLUG' did not exist at $H_AT"
  fi
  local short="${rev:0:12}"
  _memory_hist_commit "$s" "before restore of $p" >/dev/null 2>&1 || true
  local dest="$s/$p"
  [ -L "$dest" ] && { rm -f "$tmp"; fail "$E_PERMISSION" "$dest is a link — refusing to write through it"; }
  mkdir -p "$(dirname "$dest")" 2>/dev/null || true
  if [ -f "$dest" ] && cmp -s "$tmp" "$dest"; then
    rm -f "$tmp"
    if (( JSON_MODE )); then
      jq -nc --arg s "$s" --arg p "$p" --arg r "$short" '{ok:true, data:{store:$s, file:$p, restored_from:$r, changed:false, rev:null}}'
    else echo "· $p already reads as it did at $short — nothing to restore"; fi
    return 0
  fi
  mv -f "$tmp" "$dest" || { rm -f "$tmp"; fail "$E_GENERIC" "could not write $dest"; }
  if _memory_hist_is_wiki "$s"; then chmod 664 "$dest" 2>/dev/null || true
  else chmod 600 "$dest" 2>/dev/null || true; fi
  local new=""
  if _memory_hist_on; then
    new=$(_memory_hist_commit "$s" "restore $p to $short") \
      || warn "restored $dest, but its history could not record the restore"
  fi
  if (( JSON_MODE )); then
    jq -nc --arg s "$s" --arg p "$p" --arg r "$short" --arg n "$new" \
      '{ok:true, data:{store:$s, file:$p, restored_from:$r, changed:true, rev:(if $n=="" then null else $n end)}}'
  else
    echo "✓ $p restored to its wording at $short${new:+ — recorded as $new}"
    [ -f "$s/MEMORY.md" ] && ! grep -qF "]($(basename "$p"))" "$s/MEMORY.md" \
      && echo "  note: it is not linked from MEMORY.md — recall still finds it with memory search" || :
  fi
  return 0
}

# DIVE-12087: through sudo, "my memory" is the caller's and a folder it names is read
# with its access, so those calls run again as the caller. A call that names another
# store (--agent, --all, --store=wiki) and every call root makes itself stay here.
_memory_self() { realpath "${BASH_SOURCE[0]}"; }
_memory_is_callers() { # <sub> <args...>
  _own_rights_at_root && _sudo_caller >/dev/null || return 1
  local sub="$1" a named=0 other=0; shift
  for a in "$@"; do
    case "$a" in --root=?*|--roots=?*) named=1 ;; --agent=?*|--all|--store=wiki) other=1 ;; esac
  done
  case "$sub" in
    consolidate|distill) return 0 ;;
    search|get|fetch|doctor|hygiene|size|index-size|history|log) (( named || ! other )) ;;
    restore) (( named )) ;;
    *) return 1 ;;
  esac
}

cmd_memory() {
  local sub="${1:-}"; shift 2>/dev/null || true
  if _memory_is_callers "$sub" "$@"; then
    local rc=0 json=()
    (( ${JSON_MODE:-0} )) && json=(--json)
    _own_rights_run bash "$(_memory_self)" memory "$sub" "$@" ${json[@]+"${json[@]}"} || rc=$?
    (( rc == 0 )) || mark_reported   # the run as the caller said why
    return "$rc"
  fi
  case "$sub" in
    search)      _memory_search "$@" ;;
    get|fetch)   _memory_get "$@" ;;
    router)      _memory_router "$@" ;;
    add|compile) _memory_add "$@" ;;
    check)       _memory_check "$@" ;;
    doctor|hygiene) _memory_doctor "$@" ;;
    consolidate|distill) _memory_consolidate "$@" ;;
    size|index-size) _memory_size "$@" ;;
    truth)       _memory_truth "$@" ;;
    history|log) _memory_history "$@" ;;
    restore)     _memory_restore "$@" ;;
    snapshot)    _memory_snapshot "$@" ;;
    sheet)       _memory_sheet "$@" ;;
    ""|-h|--help) _memory_usage ;;
    *)           _memory_usage; fail "$E_USAGE" "memory: unknown subcommand: $sub" ;;
  esac
}
