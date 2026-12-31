#!/usr/bin/env bash
# Backfill default skills onto every existing agent user. New agents get the
# same set at create time (preseed_default_skills_for_type in the CLI); this
# script brings already-provisioned boxes up to it, so a newly-added default
# lands on agents created before it joined the list. Both halves read ONE list
# — see DIVE-4203 below. Idempotent.
#
# Per agent: for each default skill, force re-pull it via
# `5dive agent skill <name> add --force` (which resolves the agent's type,
# install dir, and sandbox strategy from the registry — no duplication here).
#
# FORCE RE-PULL, NOT install-if-missing (DIVE-698): these are pinned/managed
# skills, so an already-present copy may be a STALE version (e.g. an old
# openagent from before the v0.27 pin). Skipping on presence meant the pin only
# ever reached brand-new agents; --force drops the existing dir and re-pulls the
# current pinned version so upgrades actually land on existing boxes too.
#
# NEVER-BOOTED GOTCHA: on a claude seat `npx skills add` writes to the agent
# user's ~/.claude, which only exists after the agent's service has booted at
# least once. On a never-booted user the install errors and can leave a
# half-written tree, so we skip a seat whose skills dir is under ~/.claude while
# ~/.claude is absent — it'll get the skill from the create-path seed or the next
# refresh after it first boots.
#
# ONLY those seats (DIVE-6148). A codex/opencode/pi seat installs to
# ~/.agents/skills, which the add creates itself, and may never grow a ~/.claude
# at all: codex-elm ran 22 days with no default skills while every nightly
# summary counted it "awaiting first boot", so nobody looked. Every other type
# is attempted from its first night and lands in changed / first-install /
# failed. The dir comes from `5dive agent _skills_install_dir <name>` (the CLI's
# own resolver); a bundle too old to answer keeps the old guard for every seat.
#
# Called by the daily host/customer update cron (install.sh --upgrade path)
# right after 5dive-refresh-plugins.sh, before agents restart.
#
# Standalone usage:
#   sudo /usr/local/bin/5dive-refresh-skills.sh            # all agents
#   sudo /usr/local/bin/5dive-refresh-skills.sh dev        # one agent (sans agent- prefix)
#   REFRESH_SKILLS_PRINT_PLAN=1 /usr/local/bin/5dive-refresh-skills.sh  # list only, touch nothing

set -uo pipefail
# DIVE-7557: local-only mode — this refresh fetches from the internet, so skip.
if [[ -e "${FIVE_LOCAL_ONLY_FILE:-/etc/5dive/local-only}" ]]; then
  echo "$(basename "$0"): skipped — local-only mode is on"; exit 0
fi
# DIVE-7577: an update from a file (self-update --from) has no internet either.
if [[ "${FIVEDIVE_OFFLINE_UPDATE:-0}" == 1 ]]; then
  echo "$(basename "$0"): skipped — updating from a file"; exit 0
fi

FIVE_BIN="${FIVE_BIN:-/usr/local/bin/5dive}"
AGENTS_JSON="${FIVE_AGENTS_JSON:-/var/lib/5dive/agents.json}"

# THE DEFAULT-SKILLS LIST LIVES IN ONE PLACE, AND IT IS NOT HERE (DIVE-4203).
# It is DEFAULT_AGENT_SKILLS in the CLI's src/lib/agent_setup.sh, read back below
# via the hidden `5dive agent _default_skills` primitive.
#
# Why: this file used to carry its own hand-maintained DEFAULT_SKILLS array, and
# it had already drifted from the provisioner's — the create path seeded four
# skills, this array held one. The consequence was not cosmetic. DIVE-4130
# removed `openagent` from 16 of 16 on-type seats and PR #837 removed it from
# THIS array so the nightly force re-pull would stop reverting the deletion; the
# create path still seeded it, so the fleet-wide removal lasted exactly until the
# next `5dive agent create`. Fixing the reconciler does not fix the provisioner.
# One list, two consumers, and tests/default_skills_single_list_unit.sh diffs
# them so they cannot drift apart again.
#
# FORCE RE-PULL, NOT install-if-missing (DIVE-698) — see the header above; that
# is also why membership in this list makes a skill unremovable per seat, and why
# a removal has to be an edit to the LIST rather than N `rm`s.

[[ -x "$FIVE_BIN" ]] || { echo "no 5dive at $FIVE_BIN — skipping skills refresh" >&2; exit 0; }

# Read THE list. A bundle too old to know `_default_skills` prints nothing and
# exits non-zero; say so and refresh NOTHING rather than fall back to a second
# hardcoded copy — a silent fallback list is the drift this row exists to end,
# and the installer refreshes the bundle before it runs this script, so an empty
# read here means something is genuinely wrong.
mapfile -t DEFAULT_SKILLS < <("$FIVE_BIN" agent _default_skills 2>/dev/null || true)
if [[ ${#DEFAULT_SKILLS[@]} -eq 0 ]]; then
  echo "warn: '$FIVE_BIN agent _default_skills' returned no skills — refreshing nothing." >&2
  echo "      (bundle predates DIVE-4203? upgrade the CLI, then re-run this script.)" >&2
  exit 0
fi

# Plan seam (DIVE-4203): print the resolved list and stop, touching no agent.
# Two callers — an operator asking "what would tonight's refresh pull?", and
# tests/default_skills_single_list_unit.sh, which diffs THIS output against what
# the provisioner seeds. The drift arm needs the refresh half of the comparison
# to be readable without a box, 17 seats and a network.
if [[ -n "${REFRESH_SKILLS_PRINT_PLAN:-}" ]]; then
  printf '%s\n' "${DEFAULT_SKILLS[@]}"
  exit 0
fi

# DIVE-4919: retire core's stale notify-user copy from a claude seat. Core used
# to seed ~/.claude/skills/notify-user on every telegram seat; the telegram
# plugin ships the same skill as `telegram:notify-user`, so the seat loaded TWO
# playbooks and the core one (no ~60-word cap) was the older. The create path no
# longer seeds it; this removes the copy seats created before that. Keyed on the
# telegram plugin being ENABLED, so a seat is never left with no copy at all.
# Idempotent: nothing to remove is a silent no-op.
retire_core_notify_user() {
  local home="$1" dir="$1/.claude/skills/notify-user"
  [[ -e "$dir" || -L "$dir" ]] || return 0
  jq -e '.enabledPlugins["telegram@5dive-plugins"] == true' \
    "$home/.claude/settings.json" >/dev/null 2>&1 || return 0
  rm -rf "$dir" && echo "  removed stale core notify-user (telegram plugin carries it)"
}

# DIVE-12185: bring back skills stranded in a dir the harness does not read.
# `npx skills` moved Hermes installs to ~/.agents/skills, and our map had
# OpenClaw's at ~/skills. The defaults come back through the re-pull below; this
# copies what no list knows, a skill the owner added or a pack named.
#   - once per seat (the marker), so a skill removed later is not brought back;
#   - a name the right dir already holds, at any depth, is left alone;
#   - copy, not move: a sandboxed seat's old copies belong to root;
#   - as the seat, so a link planted in its home reaches nothing new.
adopt_stranded_skills() { # <user> <home> <type> <skills-dir>
  local old
  case "$3:$4" in
    hermes:.hermes/skills)   old=.agents/skills ;;
    openclaw:.agents/skills) old=skills ;;
    *) return 0 ;;
  esac
  sudo -u "$1" -H env HOME="$2" OLD="$old" NEW="$4" bash -s <<'ADOPT' || echo "  warn: could not bring back every stranded skill for $1 (continuing)" >&2
set -uo pipefail
cd "$HOME" || exit 1
mark="$NEW/.5dive-stranded-skills-adopted"
[ ! -e "$mark" ] || exit 0
rc=0
mkdir -p "$NEW" || exit 1
for d in "$OLD"/*/; do
  id=$(basename "$d")
  [ -f "$d/SKILL.md" ] || continue
  [ -z "$(find "$NEW" -mindepth 1 -maxdepth 3 -name "$id" -print -quit)" ] || continue
  tmp=$(mktemp -d "$NEW/.$id.new.XXXXXX") || { rc=1; continue; }
  if chmod 755 "$tmp" && cp -r "$d/." "$tmp/" && mv -T "$tmp" "$NEW/$id"; then
    echo "  brought back $id ($OLD -> $NEW)"
  else
    rm -rf "$tmp"; rc=1
  fi
done
[ "$rc" -ne 0 ] || : >"$mark"
exit "$rc"
ADOPT
}

# Resolve the requested agents: an explicit name argument, else every
# registered agent (registry first, /home/agent-* fallback like
# 5dive-refresh-plugins.sh).
if [[ $# -gt 0 ]]; then
  agents="$1"
elif [[ -r "$AGENTS_JSON" ]] && command -v jq >/dev/null 2>&1; then
  agents=$(jq -r '.agents | keys[]?' "$AGENTS_JSON" 2>/dev/null || true)
else
  agents=$(for d in /home/agent-*; do [[ -d "$d" ]] && basename "$d" | sed 's/^agent-//'; done)
fi
[[ -n "${agents// }" ]] || { echo "no agents to refresh"; exit 0; }

changed=0 unchanged=0 first_install=0 failed=0 booting=0
for ag in $agents; do
  user="agent-$ag"
  home=$(getent passwd "$user" | cut -d: -f6)
  [[ -n "$home" && -d "$home" ]] || continue

  skills_dir=$("$FIVE_BIN" agent _skills_install_dir "$ag" 2>/dev/null) || skills_dir=""
  adopt_stranded_skills "$user" "$home" \
    "$(jq -r --arg n "$ag" '.agents[$n].type // empty' "$AGENTS_JSON" 2>/dev/null)" "$skills_dir"

  # DIVE-6751: a seat created with --no-skills (registry noSkills) has opted out
  # of the defaults; re-pulling them nightly would undo the flag.
  if jq -e --arg n "$ag" '.agents[$n].noSkills == true' "$AGENTS_JSON" >/dev/null 2>&1; then
    echo "· $ag — created with --no-skills, skipping"
    continue
  fi

  # Never-booted guard: ~/.claude is created on first boot; skip until then —
  # but only where the skills land under it (see the header, DIVE-6148). An
  # empty answer (old bundle, unreadable registry) keeps the guard.
  if [[ ( -z "$skills_dir" || "$skills_dir" == .claude || "$skills_dir" == .claude/* ) \
        && ! -d "$home/.claude" ]]; then
    echo "· $ag — not booted yet (~/.claude absent), skipping"
    booting=$((booting+1))
    continue
  fi

  retire_core_notify_user "$home"

  # Force re-pull every managed default to its current pinned version. No
  # skip-if-present check: that's the whole point (DIVE-698) — an existing copy
  # might be stale, and `add --force` drops it before re-pulling.
  for spec in "${DEFAULT_SKILLS[@]}"; do
    source="${spec%%:*}" skill="${spec#*:}"
    echo "+ $ag — re-pulling $skill from $source"
    # DIVE-2282: --json so we can read back the content hash the installer now
    # records in the per-agent skills manifest. "N re-pulled" couldn't tell an
    # unchanged re-pull from a rewritten skill body — .data.changed and
    # .data.previous_content_sha256 can. Exit status still decides pass/fail
    # (jq only buckets), so a box without jq degrades but never miscounts a
    # failure. Progress chatter stays on stderr and still reaches the cron log.
    if out=$("$FIVE_BIN" agent skill "$ag" add --source="$source" --skill="$skill" --force --json); then
      prev=$(jq -r '.data.previous_content_sha256 // ""' <<<"$out" 2>/dev/null)
      if [[ -z "$prev" ]]; then
        echo "  first install (no previous hash on record)"
        first_install=$((first_install+1))
      elif [[ "$(jq -r '.data.changed // false' <<<"$out" 2>/dev/null)" == "true" ]]; then
        echo "  changed (content hash differs from previous)"
        changed=$((changed+1))
      else
        echo "  unchanged"
        unchanged=$((unchanged+1))
      fi
    else
      echo "  warn: $skill refresh failed for $ag (continuing)" >&2
      failed=$((failed+1))
    fi
  done
done

echo "skills refresh done: $changed changed, $unchanged unchanged, $first_install first-install, $failed failed, $booting awaiting first boot"

# DIVE-5205: hired agents get their marketplace PACK's later skill fixes too. A
# pack was applied once at import and nothing re-applied it. `pack-sync --all`
# walks every agent whose registry records a marketplace pack, touches only the
# ids that pack lists, and leaves an owner-edited pack skill alone. A changed
# agent restarts at its next quiet moment (heartbeat sweep), not here. Partner
# boxes (a private registry the box cannot read) are synced by 5dive-api with a
# fresh signed link instead. A bundle that predates the verb is skipped, not
# warned about: install.sh refreshes the bundle before this runs.
if [[ $# -eq 0 ]] && grep -q 'cmd_pack_sync' "$FIVE_BIN" 2>/dev/null; then
  "$FIVE_BIN" agent pack-sync --all || echo "warn: pack skills sync did not complete for every agent (continuing)" >&2
fi
