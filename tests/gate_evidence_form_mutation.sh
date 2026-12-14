#!/usr/bin/env bash
# TIER: nightly — 55.8s measured on the agent-dev seat, this host, 2026-08-17, at 10 mutants (DIVE-2752 added M9/M10). The number this replaces, 20.0s, was ubuntu-latest measured by the core/installed-host runner itself at 8 mutants (run 31292045115, 2026-08-09; the tier report's own top-10 line) — that box runs this file ~2.5x faster than this one, so expect a CI reading nearer 25s than 56s and re-stamp this line from a CI report rather than from a seat. Quote the environment when you replace this number. Demoted under the mutation-harness rule (DIVE-2867): a mutant-killing grader re-copies the source tree once per mutant, so its cost is arms x tree-copy by construction and does not shrink with tuning. Three of the six *_mutation.sh harnesses were already nightly; this makes the class uniform rather than picking files by size.
# DIVE-2799 mutation grader for tests/gate_evidence_form_unit.sh.
#
# WHY THIS FILE EXISTS. Most of the unit suite asserts a field is PRESENT and
# carries a particular string, and presence-assertions are the easiest kind to
# write vacuously: a suite that greps for `evidence=` stays green if the field is
# hardcoded, if a token is silently renamed, or if the separator changes — every
# one of which breaks the historical sweep the field exists to serve. Each mutant
# below removes ONE property from a copy of src and requires the NAMED arm to go
# red. A mutant that leaves the suite green means that arm grades nothing.
#
# M7 grades the ACCEPTANCE direction: a suite made only of "the field says nonce"
# arms would pass on code that hardcodes `nonce`, so one mutant forces the helper
# to a constant and requires the liveness arm to notice.
#
# Every mutant asserts its own application (exactly one occurrence, or the run
# fails loudly) — a mutation that silently no-ops after a refactor would otherwise
# read as a passing grade, and an unwritable worktree would downgrade a mutant to
# a control (DIVE-2799 dev3: measured that failure mode elsewhere).
# Run: bash tests/gate_evidence_form_mutation.sh
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
TMP="$(mktemp -d /tmp/gate-evform-mut.XXXXXX)"

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

# grade <name> <expected-red-arm-substring> <old> <new>
grade() {
  local name="$1" want="$2" old="$3" new="$4"
  local dir="$TMP/$name"; rm -rf "$dir"; mkdir -p "$dir"
  cp -r src "$dir/src"
  # DIVE-3278: `task` was split out of src/cmd_task.sh into src/task/*.sh, so an
  # anchor may live in any of them. Still require exactly ONE occurrence across
  # the WHOLE set — that is the property this check was protecting, and counting
  # per-file would let a duplicated anchor through.
  if ! OLD="$old" NEW="$new" D="$dir/src" python3 - <<'PY'
import os, sys, glob
d, old, new = os.environ["D"], os.environ["OLD"], os.environ["NEW"]
files = [os.path.join(d, "cmd_task.sh")] + sorted(glob.glob(os.path.join(d, "task", "*.sh")))
hits = [(p, open(p).read()) for p in files]
n = sum(s.count(old) for _, s in hits)
if n != 1:
    sys.stderr.write("mutation did not apply cleanly: %d occurrences of %r across %d files\n"
                     % (n, old[:90], len(files)))
    sys.exit(1)
for p, s in hits:
    if old in s:
        open(p, "w").write(s.replace(old, new))
PY
  then
    bad_t "$name — mutation applies to the current source" "the anchor is gone or duplicated; this mutant graded NOTHING"
    return
  fi
  # Prove the mutant actually differs on disk. An unwritable or unchanged copy
  # would run as a CONTROL and green identically to a killed mutant.
  if diff -qr src/cmd_task.sh "$dir/src/cmd_task.sh" >/dev/null 2>&1 \
     && diff -qr src/task "$dir/src/task" >/dev/null 2>&1; then
    bad_t "$name — mutant differs from the baseline on disk" "the copy is byte-identical to src: this mutant graded NOTHING"
    return
  fi
  local out rc
  out=$(EV_SRC_DIR="$dir/src" EV_MUTATED="$name" bash tests/gate_evidence_form_unit.sh 2>&1); rc=$?
  if [[ $rc -eq 0 ]]; then
    bad_t "$name — the suite must go RED" "suite stayed GREEN with the property removed: the '$want' arm grades nothing"
    return
  fi
  if grep -q "FAIL - .*${want}" <<<"$out"; then
    ok_t "$name — kills the '$want' arm"
  else
    bad_t "$name — kills the '$want' arm" "suite failed, but NOT on that arm: $(grep '^FAIL' <<<"$out" | head -3)"
  fi
}

# ── the field must reach the WRITE-SITE row (the whole-population sink) ───────
grade "M1-writesite-field-dropped" "EV1 the audit row's evidence= must equal" \
  '    "evidence=${_evform:-none}" "filer_answered=$(_gate_filer_answered "$id" "$_caller4")" \' \
  '    "filer_answered=$(_gate_filer_answered "$id" "$_caller4")" \'

# ── and the tier-2 evidence site, so ONE grep spans both ─────────────────────
grade "M2-t2site-field-dropped" "EV2 the tier-2 evidence site must carry evidence=" \
  '        "evidence=$(_gate_evidence_form "$_t2_hp" "$_t2_su" "$_t2_cs" 0 0 "$_dl_ok" "$_op_ok" "$_oa_ok")" \' \
  '        "human=$human" \'

# ── the VOCABULARY: a rename breaks the join to tasks.human_evidence ─────────
grade "M3-token-renamed" "EV6 sole-nonce must spell 'nonce' exactly" \
  'if [[ "${1:-0}" == "1" ]]; then out+="${out:++}nonce"; fi' \
  'if [[ "${1:-0}" == "1" ]]; then out+="${out:++}tap"; fi'

# ── the SEPARATOR: exact-match discrimination depends on it ──────────────────
# With a ',' separator the sole-nonce grep still works, but the compound arm's
# fixed-form assertion is what notices — which is the point: the historical sweep
# compares string literals, so the separator is part of the contract.
grade "M4-separator-changed" "EV3b compound order/separator is load-bearing" \
  'if [[ "${3:-0}" == "1" ]]; then out+="${out:++}channel-session"; fi' \
  'if [[ "${3:-0}" == "1" ]]; then out+="${out:+,}channel-session"; fi'

# ── the tier-2 DECISION record fix, which is the bug this change found ───────
# Reverting to the bare `_hp`/`_su` read is the pre-fix source. It must take the
# liveness arm red: a verified nonce on a tier-2 decision gate recorded `none`.
grade "M5-t2-decision-form-unrecorded" "EV0 liveness" \
  '    "$(( ${_hp:-0} || ${_t2_hp:-0} ))" "$(( ${_su:-0} || ${_t2_su:-0} ))" \' \
  '    "${_hp:-0}" "${_su:-0}" \'

# ── M5 IS A COMPOUND MUTANT, AND HALF OF IT WAS GRADING NOTHING (DIVE-2752) ──
# The line M5 reverts carries TWO independent ORs, one per evidence form, and M5
# removes both at once. EV0 dies on the nonce half alone, so M5 reported a kill
# while the sudo-uid half rode along uncovered: measured on d650adc, deleting
# `|| ${_t2_su:-0}` BY ITSELF left all 44 arms in the unit suite and in
# gate_channel_session_t2_unit.sh green. A mutant that removes N properties and
# names one arm grades exactly one of them — the rest are asserted by proximity.
# So the halves are split below, each against the arm that is specific to it.
grade "M9-t2-sudo-uid-form-unrecorded" "EV8 the sudo-uid form must reach the column" \
  '    "$(( ${_hp:-0} || ${_t2_hp:-0} ))" "$(( ${_su:-0} || ${_t2_su:-0} ))" \' \
  '    "$(( ${_hp:-0} || ${_t2_hp:-0} ))" "${_su:-0}" \'

grade "M10-t2-nonce-form-unrecorded" "EV6 sole-nonce must spell 'nonce' exactly" \
  '    "$(( ${_hp:-0} || ${_t2_hp:-0} ))" "$(( ${_su:-0} || ${_t2_su:-0} ))" \' \
  '    "${_hp:-0}" "$(( ${_su:-0} || ${_t2_su:-0} ))" \'

# ── a missing filer must not be reported as a measured 0 ─────────────────────
grade "M6-missing-filer-reads-zero" "EV5b a missing filer must not be reported" \
  "  if [[ -z \"\$_f\" ]]; then printf 'unknown'; return; fi" \
  '  if [[ -z "$_f" ]]; then printf 0; return; fi'

# ── ACCEPTANCE direction: the field must be COMPUTED, not constant ───────────
grade "M7-form-hardcoded-none" "EV0 liveness" \
  '  printf '"'"'%s'"'"' "${out:-none}"' \
  '  printf none'

# ── filer_answered must DISCRIMINATE, not always agree ──────────────────────
grade "M8-filer-always-true" "EV5c filer_answered must separate the filer" \
  '  if [[ "${2#agent-}" == "$_f" ]]; then printf '"'"'1'"'"'; else printf '"'"'0'"'"'; fi' \
  '  printf 1'

printf '\ngate_evidence_form_mutation: %d mutants killed, %d ungraded\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
