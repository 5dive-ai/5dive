#!/usr/bin/env bash
# DIVE-10645: the moonshot (Kimi) catalog row named kimi-k2.5 on all three claude
# tiers, which the international Moonshot API answers 404. `--model` overrides
# only opus+sonnet (DIVE-1103), so the haiku slot stayed on k2.5 and every
# background turn of a Kimi seat 404'd. This harness pins the row to ids on
# Moonshot's current list and grades the write path with and without --model.
# No root, network, credentials, users, or runtime state are touched.
set -uo pipefail
trap 'rc=$?; rm -f "${capture:-}"; echo "HARNESS-RC=$rc"' EXIT   # DIVE-2692

# DIVE-2211: name the tree this harness grades.
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.." || exit 7
SRC=src
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/agent_setup.sh cmd_agent_create.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f" 2>/dev/null || { echo "source FAIL: $f"; exit 7; }
done
set +e

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

# 1. The row names Moonshot's current models (platform.kimi.ai/docs/models,
#    same list on platform.kimi.com, read 2026-12-14).
for pair in "OPUS kimi-k3.1-pro" "SONNET kimi-k3.1-pro" "HAIKU kimi-k3"; do
  set -- $pair; declare -n tbl="CLAUDE_PROVIDER_$1_MODEL"
  [[ "${tbl[moonshot]:-}" == "$2" ]] \
    && ok_t "CLAUDE_PROVIDER_$1_MODEL[moonshot] = $2" \
    || bad_t "CLAUDE_PROVIDER_$1_MODEL[moonshot] wrong" "got: '${tbl[moonshot]:-}'"
  unset -n tbl
done
[[ "${HERMES_PROVIDER_MODEL[moonshot]:-}" == "kimi-k3" ]] \
  && ok_t "HERMES_PROVIDER_MODEL[moonshot] = kimi-k3" \
  || bad_t "HERMES_PROVIDER_MODEL[moonshot] wrong" "got: '${HERMES_PROVIDER_MODEL[moonshot]:-}'"

# 2. No moonshot default is a K2-series id: Moonshot retires the whole K2 series
#    by end of December 2026 (k2.5 and k2-turbo-preview already 404; k2.6 is closed
#    to accounts made after 2026-11-01). Catches a "bump to k2.6" regression too.
for v in "${CLAUDE_PROVIDER_OPUS_MODEL[moonshot]:-}" "${CLAUDE_PROVIDER_SONNET_MODEL[moonshot]:-}" \
         "${CLAUDE_PROVIDER_HAIKU_MODEL[moonshot]:-}" "${HERMES_PROVIDER_MODEL[moonshot]:-}"; do
  [[ -n "$v" && "$v" != kimi-k2* ]] \
    && ok_t "moonshot default '$v' is not a retiring K2-series id" \
    || bad_t "moonshot default is empty or K2-series" "got: '$v'"
done

# 3. The write path, as `agent auth set claude --provider=moonshot [--model=x]`
#    reaches it. Stub the writer and read back.
capture=$(mktemp)
step() { :; }
profile_set_var() {
  local profile="$1" var="$2" value
  value=$(cat)
  printf '%s %s=%s\n' "$profile" "$var" "$value" >>"$capture"
}
_apply_byo_claude moonshot sk-kimi-test-1 qa-kimi ""
_apply_byo_claude moonshot sk-kimi-test-2 qa-kimi-m "kimi-k3.1-pro-highspeed"
for want in \
  "qa-kimi ANTHROPIC_BASE_URL=https://api.moonshot.ai/anthropic" \
  "qa-kimi ANTHROPIC_DEFAULT_OPUS_MODEL=kimi-k3.1-pro" \
  "qa-kimi ANTHROPIC_DEFAULT_SONNET_MODEL=kimi-k3.1-pro" \
  "qa-kimi ANTHROPIC_DEFAULT_HAIKU_MODEL=kimi-k3" \
  "qa-kimi-m ANTHROPIC_DEFAULT_OPUS_MODEL=kimi-k3.1-pro-highspeed" \
  "qa-kimi-m ANTHROPIC_DEFAULT_SONNET_MODEL=kimi-k3.1-pro-highspeed" \
  "qa-kimi-m ANTHROPIC_DEFAULT_HAIKU_MODEL=kimi-k3" \
; do
  grep -qxF "$want" "$capture" \
    && ok_t "_apply_byo_claude writes: $want" \
    || bad_t "_apply_byo_claude did not write" "$want  (capture: $(grep -c . "$capture") lines)"
done
# The reported bug, stated as its own arm: with --model, haiku is still a served id.
! grep -qE '^qa-kimi(-m)? ANTHROPIC_DEFAULT_[A-Z]+_MODEL=kimi-k2' "$capture" \
  && ok_t "no tier of either profile is written a K2-series id (with or without --model)" \
  || bad_t "a tier was written a K2-series id" "$(grep 'kimi-k2' "$capture")"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
