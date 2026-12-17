#!/usr/bin/env bash
# DIVE-3172: `5dive self-update` used to `systemctl restart` EVERY running agent
# unconditionally, on a nightly schedule. A restart mid-turn drops the agent's
# session and its in-flight work, and leaves no record distinguishable from an
# agent that simply went quiet — lodar reported it as "our nightly updates kills
# some active agents mid tasks" (2026-08-10).
#
# The restart was buying nothing on most nights: the 5dive CLI is exec'd per
# command, so a binary swap propagates with zero restarts (MEASURED on the host,
# 0.19.10 -> 0.19.14, every agent reporting the new version on its next
# invocation). Only what the agent PROCESS holds — plugins, skills, CLAUDE.md,
# settings — needs a bounce.
#
# So the predicate is a CONTENT fingerprint of that payload, taken before and
# after the upgrade. This harness grades the two ways it can be wrong, and they
# fail in opposite directions:
#
#   FALSE CHANGE  — the predicate fires when nothing moved, and the fleet gets
#                   restarted every night exactly as before, but now behind a
#                   conditional that makes it LOOK fixed. The live trap is real
#                   and specific: install.sh's refresh_managed_files() swaps the
#                   managed files in unconditionally (`mv -f`), so mtime and
#                   ctime move every single night on files whose bytes did not.
#   FALSE SAME    — the predicate stays quiet when the payload DID move, and a
#                   plugin fix ships but never loads. That is the quieter and
#                   worse failure, so the unreadable/empty cases are graded to
#                   restart rather than to skip.
#
# Hermetic in the shape DIVE-2042 established: the predicate block is extracted
# VERBATIM from src/cmd_selfupdate.sh between its fence markers and run as the
# shipped bytes, against temp directories. sha256sum/find/getent are the REAL
# ones; no systemd, no network, no agent is touched.
set -uo pipefail

# DIVE-2211: name the tree this harness grades. NO `2>/dev/null` — the helper's
# stderr line IS the payload.
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${WORK:-}"; echo "HARNESS-RC=$rc"' EXIT
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"; cd "$ROOT" || exit 1
PASS=0; FAIL=0
ok_t(){ PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t(){ FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

block="$(sed -n '/^# >>> DIVE-3172 agent payload fingerprint/,/^# <<< DIVE-3172 agent payload fingerprint/p' \
  src/cmd_selfupdate.sh)"
if [[ -n "$block" ]] && grep -q '_agent_payload_fingerprint()' <<<"$block" && grep -q '_agent_home()' <<<"$block"; then
  ok_t "predicate block is extractable from src/cmd_selfupdate.sh"
else
  bad_t "predicate block missing" "markers '# >>> / # <<< DIVE-3172 agent payload fingerprint' not found"
  echo; echo "$PASS passed, $FAIL failed"; exit 1
fi

# The predicate DERIVES its payload paths from the installer's own per-type maps, so
# the harness must supply the real ones or it would grade a .claude-only fallback and
# reproduce the blind spot it exists to catch. Extracted VERBATIM from src/header.sh
# for the same reason the function block is: a map restated here could drift from the
# map the installer actually writes through, and the drift would be invisible.
maps="$(sed -n '/^declare -A SKILLS_INSTALL_DIR=(/,/^)$/p; /^declare -A TYPE_PERSONA_FILE=(/,/^)$/p' \
  src/header.sh)"
# DIVE-2609: the block no longer reads SKILLS_INSTALL_DIR itself — it asks
# `skills_install_dirs_all`, which asks the resolver. Both functions therefore have to
# come across with the maps, and their ABSENCE has to be fatal HERE rather than
# silently degrading. If they were missing, the enumeration would yield nothing, the
# fingerprint would fall back to its documented `.claude/*` set, and the derived-path
# arms below would pass while grading exactly the blind spot this harness exists to
# catch. That is the same vacuous-pass trap the map extraction above guards, one
# dependency further along.
resolver="$(sed -n '/^skills_install_dir() {/,/^}$/p; /^skills_install_dirs_all() {/,/^}$/p' \
  src/header.sh)"
if grep -q 'SKILLS_INSTALL_DIR=(' <<<"$maps" && grep -q 'TYPE_PERSONA_FILE=(' <<<"$maps" \
   && grep -q '\.agents/skills' <<<"$maps" && grep -q '\.codex/AGENTS\.md' <<<"$maps" \
   && grep -q 'skills_install_dir() {' <<<"$resolver" \
   && grep -q 'skills_install_dirs_all() {' <<<"$resolver"; then
  ok_t "per-type payload maps + the skills-dir resolver/enumerator are extractable from src/header.sh (non-.claude paths present)"
else
  bad_t "per-type payload maps or the skills-dir resolver missing" \
        "SKILLS_INSTALL_DIR / TYPE_PERSONA_FILE / skills_install_dir / skills_install_dirs_all not extractable — the derived-path arms below would grade a .claude-only fallback and pass vacuously"
  echo; echo "$PASS passed, $FAIL failed"; exit 1
fi

WORK="$(mktemp -d)"

# fp <home> <lib> -> the fingerprint, running the SHIPPED bytes.
fp() {
  bash -c "set -uo pipefail
$maps
$resolver
$block
_agent_payload_fingerprint \"\$1\" \"\$2\"" _ "$1" "$2"
}
home_of() {
  bash -c "set -uo pipefail
$block
_agent_home \"\$1\"" _ "$1"
}

# ---- a populated agent home + shared lib, the shape a real box has ----------
H="$WORK/home/agent-fixture"
L="$WORK/lib"
# MIXED ON PURPOSE. creative and marketing are real, live examples of a type=claude
# agent that carries BOTH .claude/skills and .agents/skills (measured 2026-08-10:
# creative 15/7, marketing 3/8). A fix that merely swaps one literal for another
# passes an .agents-only fixture and breaks exactly this case, so the primary home
# is mixed and the .agents-only shape is graded separately below.
mkdir -p "$H/.claude/plugins" "$H/.claude/skills/demo" "$H/.agents/skills/agentsdemo" \
         "$H/.codex" "$L/skills/notify-user"
printf 'agents-dir skill body\n'                  > "$H/.agents/skills/agentsdemo/SKILL.md"
printf '# codex agent rules\n'                    > "$H/.codex/AGENTS.md"
printf '{"plugins":{"telegram@5dive":"0.4.1"}}\n' > "$H/.claude/plugins/installed_plugins.json"
printf 'model: opus\n'                            > "$H/.claude/settings.json"
printf '# agent rules\n'                          > "$H/.claude/CLAUDE.md"
printf 'skill body\n'                             > "$H/.claude/skills/demo/SKILL.md"
printf 'notify\n'                                 > "$L/skills/notify-user/SKILL.md"

base="$(fp "$H" "$L")"
if [[ -n "$base" && "$base" =~ ^[0-9a-f]{64}$ ]]; then
  ok_t "a populated home fingerprints to a sha256"
else
  bad_t "populated home did not fingerprint" "got '${base}'"
fi

if [[ "$(fp "$H" "$L")" == "$base" ]]; then
  ok_t "the fingerprint is stable across calls (no clock, no ordering wobble)"
else
  bad_t "fingerprint is not deterministic" "two calls on an untouched tree disagreed"
fi

# ---- ACCEPTANCE 1: a CLI-ONLY update must move nothing ----------------------
# The CLI binary is not part of the payload, so replacing it — and touching every
# managed file the way `mv -f` does — must leave the fingerprint where it was.
printf '#!/usr/bin/env bash\nreadonly FIVE_VERSION="0.19.14"\n' > "$WORK/5dive-binary"
if [[ "$(fp "$H" "$L")" == "$base" ]]; then
  ok_t "ACCEPTANCE 1 — a CLI-only update leaves the payload fingerprint unchanged (0 restarts)"
else
  bad_t "CLI-only update moved the fingerprint" "the predicate would restart the fleet on a CLI-only night"
fi

# The sharp half of the same case. install.sh rewrites the managed files
# unconditionally, so re-writing IDENTICAL bytes with a fresh mtime is what a
# real nightly does to a file nobody changed.
for f in "$H/.claude/settings.json" "$H/.claude/CLAUDE.md" "$L/skills/notify-user/SKILL.md"; do
  cp "$f" "$f.tmp" && mv -f "$f.tmp" "$f"
done
touch -d '2030-01-01 00:00:00' "$H/.claude/settings.json" "$L/skills/notify-user/SKILL.md"
if [[ "$(fp "$H" "$L")" == "$base" ]]; then
  ok_t "an unconditional rewrite of identical bytes (new mtime/ctime) does NOT count as a change"
else
  bad_t "the predicate reads mtime, not content" \
        "refresh_managed_files() mv -f's every file every night — this restarts the whole fleet nightly"
fi

# ---- ACCEPTANCE 2: the positive controls — a real payload change DOES fire --
# Without these the conditional could pass acceptance 1 by simply never being
# true, which is the failure mode that ships a plugin fix nobody loads.
assert_moves() {  # assert_moves <label> <mutation-cmd...>
  local label="$1"; shift
  local prev; prev="$(fp "$H" "$L")"
  "$@"
  local now; now="$(fp "$H" "$L")"
  if [[ -n "$now" && "$now" != "$prev" ]]; then
    ok_t "POSITIVE CONTROL — $label moves the fingerprint (agent is restarted)"
  else
    bad_t "$label did NOT move the fingerprint" "a payload change would ship dormant"
  fi
}
assert_moves "a plugin version repoint in installed_plugins.json" \
  bash -c 'printf "{\"plugins\":{\"telegram@5dive\":\"0.5.0\"}}\n" > "$1"' _ "$H/.claude/plugins/installed_plugins.json"
assert_moves "an edit to a staged shared skill" \
  bash -c 'printf "notify v2\n" > "$1"' _ "$L/skills/notify-user/SKILL.md"
assert_moves "a NEW skill file appearing" \
  bash -c 'mkdir -p "$(dirname "$1")" && printf "new\n" > "$1"' _ "$L/skills/added/SKILL.md"
assert_moves "a skill file being REMOVED" \
  rm -f "$L/skills/added/SKILL.md"
assert_moves "an edit to the agent's CLAUDE.md" \
  bash -c 'printf "# agent rules v2\n" > "$1"' _ "$H/.claude/CLAUDE.md"
assert_moves "an edit to the agent's settings.json" \
  bash -c 'printf "model: sonnet\n" > "$1"' _ "$H/.claude/settings.json"

# ---- DERIVED PATHS: the defect the .claude-only fixture could not see ------
# The predicate used to hash ".claude/skills" and ".claude/CLAUDE.md" as literals.
# Skills and the instructions doc are resolved PER TYPE (SKILLS_INSTALL_DIR /
# TYPE_PERSONA_FILE), so for every non-claude type it watched the wrong directory
# and those agents compared EQUAL forever — skipped every night, silently, which is
# the FALSE SAME failure this file's header calls the worse of the two.
# MEASURED on the fleet 2026-08-10: andy 2, codex 5, ocqa 2 skill dirs under
# .agents/skills with ZERO under .claude/skills; 5 of 13 running agents affected.
# These arms run against the MIXED home above — a .claude-shaped payload is present
# and unchanged throughout, so a fix that swapped one literal for another fails here.
assert_moves "a skill change under .agents/skills, in a home that ALSO has .claude/skills" \
  bash -c 'printf "agents-dir skill v2\n" > "$1"' _ "$H/.agents/skills/agentsdemo/SKILL.md"
assert_moves "a NEW skill appearing under .agents/skills (mixed home)" \
  bash -c 'mkdir -p "$(dirname "$1")" && printf "new\n" > "$1"' _ "$H/.agents/skills/added/SKILL.md"
assert_moves "a skill being REMOVED from .agents/skills (mixed home)" \
  rm -rf "$H/.agents/skills/added"
assert_moves "an edit to a codex agent's .codex/AGENTS.md (the CLAUDE.md analogue)" \
  bash -c 'printf "# codex agent rules v2\n" > "$1"' _ "$H/.codex/AGENTS.md"

# The 100%-invisible shape, graded on its own: a codex/opencode-type home with NO
# .claude directory at all (andy, codex and ocqa are exactly this on the live fleet).
# Under the old literals this home hashed nothing but the shared lib dir, so every
# agent of that shape was permanently unrestartable.
A="$WORK/home/agent-agentsonly"
mkdir -p "$A/.agents/skills/only"
printf 'only\n' > "$A/.agents/skills/only/SKILL.md"
a_base="$(fp "$A" "$L")"
if [[ -n "$a_base" && "$a_base" =~ ^[0-9a-f]{64}$ ]]; then
  ok_t "an .agents-only home (no ~/.claude at all) fingerprints to a sha256 rather than reading as unreadable"
else
  bad_t "an .agents-only home did not fingerprint" "got '${a_base}' — a codex/opencode agent would be invisible to the predicate"
fi
printf 'only v2\n' > "$A/.agents/skills/only/SKILL.md"
if [[ "$(fp "$A" "$L")" != "$a_base" ]]; then
  ok_t "POSITIVE CONTROL — a skill change in an .agents-only home moves the fingerprint (agent is restarted)"
else
  bad_t "an .agents-only home's skill change did NOT move the fingerprint" \
        "andy/codex/ocqa would be SKIPPED every night forever — a plugin fix ships dormant"
fi

# ---- DETERMINISM ACROSS THE DERIVED SET ------------------------------------
# The path list is now built by iterating bash associative arrays, whose order is
# not a contract. If it came out differently on the second snapshot the hash would
# move on an UNCHANGED payload and restart the whole fleet — the FALSE CHANGE
# failure, reintroduced by the fix for the other one. The predicate sorts for this
# reason; this arm is what proves the sort is actually there.
det="$(fp "$H" "$L")"; det_stable=1
for _ in 1 2 3 4 5; do [[ "$(fp "$H" "$L")" == "$det" ]] || det_stable=0; done
if (( det_stable )); then
  ok_t "the derived path set hashes identically across repeated calls (map iteration order cannot leak in)"
else
  bad_t "the derived path set is not order-stable" \
        "an unchanged payload would fingerprint differently between the before and after snapshot and restart every agent"
fi

# ---- UNREADABLE IS NOT UNCHANGED -------------------------------------------
# An empty fingerprint is the caller's signal to fall back to restarting. If a
# home with nothing readable in it returned a hash instead, it would compare
# equal to itself forever and that agent would never be restarted again.
if [[ -z "$(fp "$WORK/home/does-not-exist" "$WORK/lib-does-not-exist")" ]]; then
  ok_t "a home with no readable payload fingerprints EMPTY (caller restarts rather than skips)"
else
  bad_t "an unreadable home returned a hash" "it would compare equal to itself and never restart"
fi
if [[ -z "$(fp "" "$L")" ]]; then
  ok_t "an empty home argument fingerprints EMPTY"
else
  bad_t "empty home argument returned a hash" "got a value where the reading was impossible"
fi

# ---- a path with a space must not split into two hashed entries -------------
S="$WORK/home/agent-spacey"
mkdir -p "$S/.claude/skills/a dir"
printf 'x\n' > "$S/.claude/skills/a dir/SKILL one.md"
sp1="$(fp "$S" "$WORK/lib-none")"
printf 'y\n' > "$S/.claude/skills/a dir/SKILL one.md"
sp2="$(fp "$S" "$WORK/lib-none")"
if [[ -n "$sp1" && -n "$sp2" && "$sp1" != "$sp2" ]]; then
  ok_t "paths containing spaces are hashed whole (edit is still detected)"
else
  bad_t "a spaced path broke the fingerprint" "sp1='$sp1' sp2='$sp2'"
fi

# ---- _agent_home ------------------------------------------------------------
# The root seat runs as `claude` out of /home/claude; assembling
# /home/agent-claude would name a directory that does not exist, read as
# unreadable, and restart that agent every night.
if [[ "$(home_of "claude")" == "$(getent passwd claude 2>/dev/null | cut -d: -f6)" \
   || -z "$(getent passwd claude 2>/dev/null)" ]]; then
  ok_t "_agent_home resolves a real passwd entry rather than assembling /home/agent-<name>"
else
  bad_t "_agent_home ignored passwd for 'claude'" "got '$(home_of claude)'"
fi
if [[ "$(home_of "nosuchagent-xyz")" == "/home/agent-nosuchagent-xyz" ]]; then
  ok_t "_agent_home falls back to the conventional path for an unknown name"
else
  bad_t "_agent_home fallback wrong" "got '$(home_of nosuchagent-xyz)'"
fi

# ---- the caller wires the predicate in the right ORDER ----------------------
# The BEFORE snapshot has to be taken before `--upgrade` runs; after it there is
# nothing left to compare against. A diff that moved the snapshot below the
# installer would pass every case above and skip nobody, forever.
snap_line=$(grep -n '_agent_payload_fingerprint "$(_agent_home' src/cmd_selfupdate.sh | head -1 | cut -d: -f1)
upg_line=$(grep -n 'bash "$installer" --upgrade' src/cmd_selfupdate.sh | head -1 | cut -d: -f1)
if [[ -n "$snap_line" && -n "$upg_line" ]] && (( snap_line < upg_line )); then
  ok_t "the BEFORE fingerprint is taken above the --upgrade call"
else
  bad_t "snapshot order wrong" "before-snapshot line '$snap_line' is not above --upgrade line '$upg_line'"
fi
if grep -q 'skipped+=("$name")' src/cmd_selfupdate.sh \
   && grep -q 'skipped_count' src/cmd_selfupdate.sh; then
  ok_t "skips are reported (a quiet night is distinguishable from an empty box)"
else
  bad_t "skips are not reported" "0-restarts is emitted by both a CLI-only night and a box with no agents"
fi

# ---- NON-DERIVABLE CONFIG TYPES MUST NOT BE SKIPPED -------------------------
# The fingerprint hashes ~/.claude/settings.json as a literal and there is no map to
# derive the others (~/.codex/config.toml, ~/.grok/config.toml, ~/.pi/agent/settings.json).
# TODAY's unconditional restart picks a config-only change up on those types — loudly
# and wastefully, but correctly. A conditional that cannot see the file would compare
# them EQUAL and SKIP them, which is a NEW silent failure this change would introduce,
# not a pre-existing gap. So an unmeasurable type is never claimed unchanged.
#
# WHICH OF THESE ARMS ACTUALLY DISCRIMINATE — MEASURED, because the obvious guess was
# wrong. Two controls, and they are not the same control:
#
#   (a) against f914d0f's source, where the helper does not exist: 7 of 7 new arms fail.
#       That is WEAK evidence. They fail on a 127 — the function is absent — which says
#       nothing about whether the old decision differed. Absence-failure is not
#       behaviour-failure and must not be counted as it.
#   (b) against a TYPE-BLIND helper carrying the old semantics verbatim (skip whenever
#       both fingerprints are non-empty and equal, no type consulted): 32 passed,
#       8 FAILED. Those 8 are the behavioural discriminators — the six
#       `_agent_config_hashable` arms plus `codex, identical fingerprints` and
#       `unknown/empty type`. They are exactly the regression this commit removes.
#
# The other three (claude skips, changed payload restarts, unreadable restarts) pass
# under both, correctly: they are unchanged behaviour, so they are regression cover
# rather than proof of this change.
rn() {
  bash -c "set -uo pipefail
$block
_agent_restart_needed \"\$1\" \"\$2\" \"\$3\"" _ "$1" "$2" "$3"
}
ch() {
  bash -c "set -uo pipefail
$block
_agent_config_hashable \"\$1\"" _ "$1"
}

if grep -q '_agent_restart_needed()' <<<"$block" && grep -q '_agent_config_hashable()' <<<"$block"; then
  ok_t "the skip/restart decision is inside the extracted block (graded as shipped bytes, not restated)"
else
  bad_t "decision helpers missing from the block" \
        "_agent_restart_needed / _agent_config_hashable not found between the fence markers"
fi

if ch claude; then ok_t "_agent_config_hashable: claude is measurable (~/.claude/settings.json is hashed)"
else bad_t "claude reported unmeasurable" "the literal settings.json entry is in the payload set"; fi

# DIVE-9623: codex is measurable now (its config.toml and plugins are hashed when
# the type is passed); graded in tests/codex_parity_dive9623_unit.sh.
if ch codex; then ok_t "_agent_config_hashable: codex is measurable (~/.codex/config.toml is hashed)"
else bad_t "codex reported unmeasurable" "DIVE-9623 hashes its config.toml and plugins"; fi
# DIVE-10826: antigravity is measurable now (its settings.json and plugins are
# hashed when the type is passed); graded in tests/antigravity_parity_dive10826_unit.sh.
if ch antigravity; then ok_t "_agent_config_hashable: antigravity is measurable (~/.gemini/antigravity-cli/settings.json is hashed)"
else bad_t "antigravity reported unmeasurable" "DIVE-10826 hashes its settings.json and plugins"; fi
for t in grok pi opencode ""; do
  if ch "$t"; then
    bad_t "_agent_config_hashable: '${t:-<empty>}' claimed measurable" \
          "no map derives that type's config file, so it must not be treated as hashable"
  else
    ok_t "_agent_config_hashable: '${t:-<empty>}' is not measurable"
  fi
done

# The two discriminating arms: equal fingerprints DO skip, but only for a type whose
# config we can actually hash.
if rn "$base" "$base" claude; then
  bad_t "claude with an unchanged payload was restarted" "the conditional buys nothing if it never skips"
else
  ok_t "SKIP: claude, identical fingerprints — the saving this change exists for"
fi
if rn "$base" "$base" grok; then
  ok_t "RESTART: grok, identical fingerprints — non-derivable config, fails loud per type"
else
  bad_t "grok was SKIPPED on identical fingerprints" \
        "a ~/.grok/config.toml change ships today and would stop shipping — a regression this change would introduce"
fi

# Regression cover (vacuous against the old tree, by the note above).
if rn "$base" "$base" ""; then
  ok_t "RESTART: unknown/empty type — a registry miss is unmeasurable, not unchanged"
else
  bad_t "an agent with no resolvable type was skipped" "an unreadable type must take the unmeasurable branch"
fi
if rn "$base" "${base%?}x" claude; then
  ok_t "RESTART: claude, fingerprints differ — a real payload change still bounces"
else
  bad_t "a changed payload did not restart" "the FALSE SAME failure, on the type we can measure"
fi
if rn "" "$base" claude && rn "$base" "" claude; then
  ok_t "RESTART: an empty reading on either side — unreadable is not unchanged"
else
  bad_t "an unreadable fingerprint was treated as unchanged" "this is the FALSE SAME failure the harness header names"
fi

# ---- DIVE-5866: a nightly skills re-pull with NO upstream change -------------
# On an OSS box every night from 2026-09-29 printed "skills refresh done: 0 changed"
# and "build identity unchanged", then "restarted guru (payload changed)". The
# re-pull runs the manifest block below for every default skill, every night, and
# it stamped a fresh installed_at into .skills-manifest.json, which sits inside a
# hashed skills dir. So the fingerprint could never match. This replays that night:
# the SHIPPED DIVE-2282 manifest block from src/cmd_skill.sh, run twice over the same
# skill body with the clock moved, a fingerprint taken around the second run.
mblock="$(sed -n '/# >>> DIVE-2282 skill manifest block/,/# <<< DIVE-2282 skill manifest block/p' \
  src/cmd_skill.sh | sed '1d;$d')"
if grep -q 'installed_at' <<<"$mblock" && grep -q '.skills-manifest.json' <<<"$mblock"; then
  ok_t "DIVE-5866: the skill manifest block is extractable from src/cmd_skill.sh"
else
  bad_t "DIVE-5866: skill manifest block missing" "fence '# >>> DIVE-2282 skill manifest block' not found; the re-pull arms below would grade nothing"
fi
# A `date` shim so the second run is a later night without sleeping. The block calls
# a bare `date`, which is what this shadows.
mkdir -p "$WORK/clock"
printf '#!/bin/sh\necho "$FAKE_NOW"\n' > "$WORK/clock/date"; chmod +x "$WORK/clock/date"
repull() {  # repull <home> <skill> <now>
  env HOME="$1" INSTALL_DIR=".claude/skills" SKILL="$2" SOURCE="5dive-ai/skills" \
      RESOLVED_SHA="1111111111111111111111111111111111111111" RESULT_FILE="" \
      FAKE_NOW="$3" PATH="$WORK/clock:$PATH" \
      bash -c "set -euo pipefail
$mblock" >/dev/null 2>&1
}
R="$WORK/home/agent-repull"
mkdir -p "$R/.claude/skills/compile-knowledge" "$R/.claude/skills/5dive-cli"
printf 'compile body\n' > "$R/.claude/skills/compile-knowledge/SKILL.md"
printf 'cli body\n'     > "$R/.claude/skills/5dive-cli/SKILL.md"
repull "$R" compile-knowledge 2026-10-07T00:30:50Z
repull "$R" 5dive-cli         2026-10-07T00:30:45Z
r_before="$(fp "$R" "$L")"
m_before="$(cat "$R/.claude/skills/.skills-manifest.json" 2>/dev/null)"
repull "$R" compile-knowledge 2026-10-08T00:30:50Z
repull "$R" 5dive-cli         2026-10-08T00:30:45Z
r_after="$(fp "$R" "$L")"
m_after="$(cat "$R/.claude/skills/.skills-manifest.json" 2>/dev/null)"
if [[ -n "$r_before" && "$r_before" == "$r_after" ]]; then
  ok_t "DIVE-5866 ACCEPTANCE — two skills re-pulls with no upstream change leave the fingerprint equal (agent skipped)"
else
  bad_t "DIVE-5866: an unchanged skills re-pull moved the fingerprint" \
        "before='$r_before' after='$r_after' — every nightly self-update restarts every agent"
fi
if [[ -n "$m_before" && "$m_before" == "$m_after" ]]; then
  ok_t "DIVE-5866: an unchanged re-pull leaves .skills-manifest.json byte-identical (installed_at kept)"
else
  bad_t "DIVE-5866: an unchanged re-pull rewrote the manifest" "$(diff <(printf '%s\n' "$m_before") <(printf '%s\n' "$m_after") | head -6)"
fi
# The exclusion on its own, independent of the writers: ANY manifest-only rewrite
# (a writer that still stamps, a pack sync, an older CLI) must not read as a change.
printf '{"compile-knowledge":{"installed_at":"2099-01-01T00:00:00Z"}}\n' > "$R/.claude/skills/.skills-manifest.json"
if [[ "$(fp "$R" "$L")" == "$r_before" ]]; then
  ok_t "DIVE-5866: a manifest-only rewrite does not move the fingerprint"
else
  bad_t "DIVE-5866: the fingerprint still hashes .skills-manifest.json" "provenance a restart cannot change is driving restarts"
fi
# Positive control: the same re-pull with a CHANGED skill body must still restart.
printf 'compile body v2\n' > "$R/.claude/skills/compile-knowledge/SKILL.md"
repull "$R" compile-knowledge 2026-10-09T00:30:50Z
if [[ "$(fp "$R" "$L")" != "$r_before" ]] \
   && [[ "$(jq -r '."compile-knowledge".installed_at' "$R/.claude/skills/.skills-manifest.json" 2>/dev/null)" == 2026-10-09T00:30:50Z ]]; then
  ok_t "DIVE-5866 POSITIVE CONTROL — a re-pull that changes a skill body moves the fingerprint and re-stamps installed_at"
else
  bad_t "DIVE-5866: a changed skill body was missed" "fingerprint or installed_at did not move on a real change (FALSE SAME)"
fi

# The caller must USE the helper rather than re-deciding inline, or the arms above
# grade a function nothing calls.
if grep -q '_agent_restart_needed "$before" "$after" "$atype"' src/cmd_selfupdate.sh \
   && grep -q 'atype=$(agent_type "$name"' src/cmd_selfupdate.sh; then
  ok_t "cmd_self_update calls the decision helper with the agent's resolved type"
else
  bad_t "the caller does not use _agent_restart_needed with a resolved type" \
        "the decision arms above would grade dead code"
fi

echo; echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
