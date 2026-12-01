#!/usr/bin/env bash
# DIVE-9651 mutants. Sourced by tests/codex_seat_replies_unit.sh when MUTANT=<n>
# is set; each must turn that harness red. Run all:
#   for m in 1 2 3 4 5 6 7; do MUTANT=$m bash tests/codex_seat_replies_unit.sh >/dev/null && echo "m$m SURVIVED" || echo "m$m killed"; done
set -uo pipefail
# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
. "$(dirname "${BASH_SOURCE[0]}")/../lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2

# m1: the ask reader skips Codex rollouts (the pre-fix reader).
mutant_1() {
  eval "$(declare -f _ask_transcript_reply | sed 's/"output_text"/"never_text"/')"
}
# m2: the receipt globs read ~/.claude/projects only (the pre-fix mark).
mutant_2() {
  _hb_transcript_globs() { printf '%s/*/*.jsonl' "${_HB_TRANSCRIPT_ROOT:-/home/agent-${1}/.claude/projects}"; }
}
# m3: a user record is Claude's shape only (the pre-fix grep).
mutant_3() {
  _HB_USER_RECORD_RE='"type"[[:space:]]*:[[:space:]]*"user"'
}
# m4: the turn error is read from the whole file, not since the mark.
mutant_4() {
  eval "$(declare -f _hb_landed_turn_error | sed 's/tail -c "+\$(( _HB_LANDED_SIZE + 1 ))"/cat/')"
}
# m5: seat_turn_trouble ignores Codex turn markers.
mutant_5() {
  eval "$(declare -f seat_turn_trouble | sed 's/cx("task_complete")/cx("never")/')"
}
# m6: a usage-limit wall counts as a failing turn.
mutant_6() {
  eval "$(declare -f seat_turn_trouble | sed 's/"usage_limit_exceeded", //')"
}
# m7: the sweep lists Claude transcripts only (the pre-fix find).
mutant_7() {
  _hb_seat_transcripts() { find "${_HB_SEAT_HOME_ROOT}/agent-${1}/.claude/projects" -mindepth 2 -maxdepth 2 -type f -name '*.jsonl' -printf '%T@ %s %p\n' 2>/dev/null | sort -rn; }
}
# m8: codex exec rollouts are not walked past.
mutant_8() {
  eval "$(declare -f _hb_codex_ended_turn_text | sed 's/\.source == "exec" or \.originator == "codex_exec"/false/')"
}
