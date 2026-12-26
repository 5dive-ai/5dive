#!/usr/bin/env bash
# DIVE-1380: post-install output promotes the supported self-update command,
# no longer offers a root crontab (DIVE-6799: `self-update --on` replaces it),
# and preserves the raw installer upgrade as a fallback. DIVE-7333: its next
# step is `sudo 5dive init`, after a one-line health result.
set -uo pipefail

# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
# Three-state: if the helper is unreachable (a staged copy that did not carry
# tests/lib/), the log says NO TREE WAS NAMED rather than falling silent, and a
# `set -e` harness is not killed by a failed source.
# NOTE the absence of `2>/dev/null`. The obvious hardening -- redirect the
# source's stderr so bash's "No such file" does not litter the log -- also
# swallows the helper's own stderr line, which IS the payload. That silenced all
# 210 harnesses at once while every other check in this change stayed green.
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; echo "HARNESS-RC=$rc"' EXIT   # DIVE-2692: fires on every exit path (incl. SKIP/precondition-fail early-exits); folds in tempdir cleanup so the two EXIT traps don't clobber each other.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"; cd "$ROOT" || exit 1
PASS=0; FAIL=0
ok_t(){ PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t(){ FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

if bash -n install.sh; then
  ok_t "install.sh parses"
else
  bad_t "install.sh syntax"
fi

# Execute only the side-effect-free final echo block so assertions cover the
# rendered user-facing text (including variable expansion), not just source.
output="$(sed -n '/^# DIVE-7333: one step, the wizard/,$p' install.sh \
  | REPO=https://example.invalid/5dive GH_ORG=5dive-ai bash)"

# DIVE-7333: the one next step is the wizard, and the install no longer ends on
# the full doctor report (~50 checks, ~15 expected warnings on a fresh box).
if [[ "$(head -2 <<<"$output" | tail -1)" == "  sudo 5dive init" ]]; then
  ok_t "the next step on screen is sudo 5dive init"
else
  bad_t "next step is not the wizard" "$output"
fi
if ! grep -Eq 'doctor --repair|agent create my-agent' <<<"$output"; then
  ok_t "the old three-command list is gone"
else
  bad_t "old next-steps list still printed" "$output"
fi
if ! grep -Eq '^5dive doctor( \|\| true)?$' install.sh && grep -Fq '5dive doctor --json' install.sh; then
  ok_t "install prints a one-line health result, not the doctor report"
else
  bad_t "install still dumps the doctor report" "$(grep -n '5dive doctor' install.sh)"
fi

if grep -Fq 'To upgrade later: sudo 5dive self-update' <<<"$output"; then
  ok_t "self-update is the primary upgrade path"
else
  bad_t "primary self-update hint" "$output"
fi
# DIVE-6799: the pasted-crontab advice is gone — it scheduled a nightly run that
# restarted agents with no 24h lag. `5dive self-update --on` replaces it, and the
# installer's last line (5dive _self_update_hint) recommends it.
if ! grep -Fq '0 4 * * * /usr/local/bin/5dive self-update' <<<"$output"; then
  ok_t "the root-crontab example is no longer offered"
else
  bad_t "crontab advice still printed" "$output"
fi
if grep -Fq 'Fallback: curl -fsSL https://example.invalid/5dive/install.sh | sudo bash -s -- --upgrade' <<<"$output"; then
  ok_t "curl installer upgrade remains as fallback"
else
  bad_t "curl fallback" "$output"
fi

primary_line="$(grep -nF 'To upgrade later: sudo 5dive self-update' <<<"$output" | cut -d: -f1)"
fallback_line="$(grep -nF 'Fallback: curl -fsSL' <<<"$output" | cut -d: -f1)"
if [[ -n "$primary_line" && -n "$fallback_line" && "$primary_line" -lt "$fallback_line" ]]; then
  ok_t "supported command appears before fallback"
else
  bad_t "upgrade hint ordering" "$output"
fi

echo
echo "$PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
