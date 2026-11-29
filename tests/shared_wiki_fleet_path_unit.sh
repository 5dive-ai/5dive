#!/usr/bin/env bash
# DIVE-9537 — the installer and the wiki resolver agree on which community/wiki
# a box already uses.
#
# Since v0.143.0 (DIVE-9315) `_memory_wiki_root` looked for
# <projects-root>/community/wiki, and projects-root on a box WITHOUT the devteam
# plugin is the bare workdir. install.sh still checked the literal
# <workdir>/5dive/community/wiki, found it on exact-swallow and teal-fox (414
# pages their own seats wrote), skipped provisioning /var/lib/5dive/wiki, and
# the resolver found nothing: `memory search --store=wiki` said "no shared wiki
# on this box" and so did the MCP wiki tool.
#
# Each fixture is a whole box shape — scratch STATE_DIR, scratch DEFAULT_WORKDIR,
# no devteam plugin, no ambient projects-root — and runs the REAL installer block
# (extracted verbatim from install.sh, install/chown stubbed) and the REAL CLI
# resolver and search on it:
#   F1 legacy <workdir>/5dive/community/wiki, no box root  (exact-swallow, teal-fox)
#   F2 no community/wiki anywhere                          (an older customer box)
#   F3 a projects-root setting whose community/wiki exists
#   F4 <workdir>/community/wiki                            (DIVE-9315's default rung)
# and per fixture: installer and resolver name the SAME dir; the installer
# creates STATE_DIR/wiki only when no fleet dir exists; `memory search
# --store=wiki` finds the page. P1 is the property the row was about: on every
# fixture, "installer skipped the box root" implies "the resolver finds a wiki".
# [D] = red on the pre-fix tree (F1's resolver returned "", its search errored).
# Run: bash tests/shared_wiki_fleet_path_unit.sh   (no root, no network)
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 2
TMP="$(mktemp -d "${TMPDIR:-/tmp}/shared-wiki-fleet.XXXXXX")"
REPO="$PWD"

pass=0; fail=0
ok_t()  { pass=$((pass+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { fail=$((fail+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
eq() { [[ "$2" == "$3" ]] && ok_t "$1" || bad_t "$1" "want [$3] got [$2]"; }

BLOCK="$TMP/block.sh"
sed -n '/^# >>> DIVE-4128 shared wiki/,/^# <<< DIVE-4128 shared wiki/p' install.sh >"$BLOCK"
grep -q '^_fleet_wiki_dir()' "$BLOCK" && grep -q '^_shared_wiki_ensure()' "$BLOCK" \
  && ok_t "[D] install.sh's wiki block carries _fleet_wiki_dir and _shared_wiki_ensure" \
  || { bad_t "[D] install.sh's wiki block carries _fleet_wiki_dir" "not found between the markers"; echo "TESTS pass=$pass fail=$fail"; exit 1; }

# The box shape every fixture shares. FIVE_PROJECTS_ROOT / BOX_CONFIG /
# FIVEDIVE_WIKI_ROOT / FIVEDIVE_FLEET_WIKI_DIR are cleared so nothing from the
# grading host leaks in; STATE_DIR and DEFAULT_WORKDIR point at the fixture.
box_env() {  # <box dir>
  printf 'export STATE_DIR=%q DEFAULT_WORKDIR=%q HOME=%q\n' "$1/state" "$1/workdir" "$1/home"
  printf 'unset FIVE_PROJECTS_ROOT BOX_CONFIG FIVEDIVE_WIKI_ROOT FIVEDIVE_FLEET_WIKI_DIR\n'
}

# installer <box>: run install.sh's block. Prints its fleet dir on line 1, then
# its output. install/chown stubbed (no root); mode bits are real.
installer() {
  ( eval "$(box_env "$1")"
    ok() { echo "  ✓ $*"; }
    install() {
      local out=(); while (( $# )); do case "$1" in -o|-g) shift 2; continue ;; esac; out+=("$1"); shift; done
      command install "${out[@]}"
    }
    chown() { :; }
    # shellcheck source=/dev/null
    source "$BLOCK"
    printf '%s\n' "$(_fleet_wiki_dir)"
    _shared_wiki_ensure
  ) 2>&1
}

# cli <box> <bash snippet>: run the snippet with the CLI's own libraries loaded
# (core only — no devteam plugin, as on a customer box).
cli() {
  local box="$1" snippet="$2"
  bash -c '
    cd "$1" || exit 2
    for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
             lib/state.sh lib/audit.sh lib/registry.sh lib/verify_policy.sh cmd_memory.sh; do
      source "src/$f" || exit 2
    done
    set +e
    eval "$2"
    eval "$3"' _ "$REPO" "$(box_env "$box")" "$snippet" 2>&1
}

# page <dir> <slug>: a wiki page whose body carries the search word.
page() { mkdir -p "$1"; printf -- '---\nname: %s\ndescription: how the family business splits its accounts\n---\nThe family ledger lives in the shared drive.\n' "$2" >"$1/$2.md"; }

# run_fixture <name> <box> <expected dir> <expect box root created: y|n>
run_fixture() {
  local name="$1" box="$2" want="$3" want_created="$4" inst ifleet rroot search created=n
  inst=$(installer "$box")
  ifleet=$(head -1 <<<"$inst")
  [[ -d "$box/state/wiki" ]] && created=y
  rroot=$(cli "$box" '_memory_wiki_root')
  # The dir the installer settled on: the fleet dir it found, else the box root.
  eq "$name installer and resolver name the same dir" "${ifleet:-$box/state/wiki}" "$rroot"
  eq "$name resolver names the expected dir" "$rroot" "$want"
  eq "$name box root created only when no fleet wiki exists" "$created" "$want_created"
  if [[ "$created" == n && -z "$rroot" ]]; then
    bad_t "$name P1 installer skipped the box root -> resolver finds a wiki" "installer fleet=[$ifleet] resolver=[$rroot]"
  else
    ok_t "$name P1 installer skipped the box root -> resolver finds a wiki"
  fi
  # A page the box's agents already wrote, found by the real search verb.
  [[ "$want_created" == y ]] && page "$box/state/wiki" seeded-family-ledger
  search=$(cli "$box" '_memory_search --store=wiki family')
  if [[ "$search" == *family-ledger* && "$search" != *"no shared wiki"* ]]; then
    ok_t "$name memory search --store=wiki finds the page"
  else
    bad_t "$name memory search --store=wiki finds the page" "$(head -3 <<<"$search")"
  fi
}

mkbox() { local b="$TMP/$1"; mkdir -p "$b/state" "$b/workdir" "$b/home"; echo "$b"; }

# F1 — exact-swallow / teal-fox
B=$(mkbox f1); page "$B/workdir/5dive/community/wiki" family-ledger
run_fixture "[D] F1 legacy 5dive/community/wiki:" "$B" "$B/workdir/5dive/community/wiki" n

# F2 — an older customer box, no community/wiki anywhere
B=$(mkbox f2)
run_fixture "F2 no fleet wiki:" "$B" "$B/state/wiki" y

# F3 — a projects-root setting that names where the box keeps its checkouts
B=$(mkbox f3); mkdir -p "$B/srv"
printf '{"projects_root":"%s"}\n' "$B/srv" >"$B/state/box.json"
page "$B/srv/community/wiki" family-ledger
run_fixture "F3 projects-root setting:" "$B" "$B/srv/community/wiki" n

# F4 — DIVE-9315's default rung, <workdir>/community/wiki
B=$(mkbox f4); page "$B/workdir/community/wiki" family-ledger
run_fixture "F4 workdir/community/wiki:" "$B" "$B/workdir/community/wiki" n

# Non-vacuity: the core really loaded without the devteam plugin, so F1 graded
# the customer-box projects-root (the bare workdir), not 5dive's own default.
B="$TMP/f1"
eq "fixtures run with no devteam plugin (projects-root is the bare workdir)" \
  "$(cli "$B" 'declare -F devteam_box_default >/dev/null && echo plugin; box_projects_root')" "$B/workdir"

echo "TESTS pass=$pass fail=$fail"
[[ $fail -eq 0 ]]
