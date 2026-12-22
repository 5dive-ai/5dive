#!/usr/bin/env bash
# DIVE-10882: the daily model loop's family rule, graded offline through
# scripts/model-latest.sh --catalog on a COPY of the shipped pins (--root).
# Replaces the codex-model-latest / claude-model-latest arms that lived in
# codex_default_model_unit.sh and model_aliases_unit.sh.
set -uo pipefail
# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.." || exit 1
. tests/lib/model_pins_fixture.sh   # model-latest: frozen — the ids below are fixtures, not today's pins
PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }
has()   { grep -qxF -- "$2" <<<"$3" && ok_t "$1" || bad_t "$1 — want line '$2' in: $(tr '\n' '|' <<<"$3")"; }
hasnt() { grep -qF -- "$2" <<<"$3" && bad_t "$1 — unexpected '$2' in: $(tr '\n' '|' <<<"$3")" || ok_t "$1"; }
eq_t()  { [[ "$2" == "$3" ]] && ok_t "$1" || bad_t "$1 — want '$2', got '$3'"; }

TMP="$(mktemp -d)"; trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
fresh() { # a copy of the pins, frozen, and a test that names them
  rm -rf "$TMP/r"; mkdir -p "$TMP/r/src/lib" "$TMP/r/tests"
  cp src/lib/models.sh "$TMP/r/src/lib/"; cp src/header.sh "$TMP/r/src/"
  freeze_pins "$TMP/r"
  # shellcheck disable=SC2016
  printf '%s\n' 'want="gpt-6.2-sol"' 'pro="gpt-6.2-sol-pro"' 'incl="openai/gpt-6-luna"' 'light="gpt-6-luna"' >"$TMP/r/tests/pin_names_unit.sh"
}
# cat_of <name> <id>[=<prompt>/<completion>]... — price defaults to 1/2.
cat_of() {
  local f="$TMP/$1.json"; shift
  printf '%s\n' "$@" | jq -R 'split("=") | {id: .[0], pricing: {prompt: ((.[1] // "1/2") | split("/")[0]), completion: ((.[1] // "1/2") | split("/")[1])}}' \
    | jq -s '{data: .}' >"$f"
  printf '%s' "$f"
}
run() { bash scripts/model-latest.sh --root="$TMP/r" "$@" 2>&1; echo "rc=$?"; }

# The frozen pins (tests/lib/model_pins_fixture.sh), each listed at price 1/2.
BASE=(openai/gpt-6.2-sol openai/gpt-6-luna anthropic/claude-opus-5.5 anthropic/claude-sonnet-5.5
      anthropic/claude-fable-5.2 anthropic/claude-haiku-5.5 google/gemini-3.5-flash moonshotai/kimi-k3
      moonshotai/kimi-k3.1-pro)

echo "== 1. every pin current =="
fresh
out="$(run --catalog="$(cat_of base "${BASE[@]}")")"
has   "current catalog: rc 0" "rc=0" "$out"
has   "codex default reads as current" "current codex-default gpt-6.2-sol" "$out"
hasnt "nothing bumps" "bump " "$out"

echo "== 2. sol stays sol: astra, -pro, :batch and dated ids are not a newer sol =="
out="$(run --catalog="$(cat_of sol "${BASE[@]}" openai/gpt-6.9-sol openai/gpt-6.10-sol openai/gpt-7.5-astra \
  openai/gpt-8-sol-pro openai/gpt-8-sol:batch openai/gpt-8-sol-20990101 openai/gpt-9-solar)")"
has   "newest sol by version (6.10 > 6.9), not astra" "bump codex-default gpt-6.2-sol -> gpt-6.10-sol" "$out"
hasnt "astra is never the codex default's target" "gpt-7.5-astra" "$out"
has   "a bump is rc 1" "rc=1" "$out"

echo "== 3. price guard: same family, different price is held for a person =="
out="$(run --catalog="$(cat_of price "${BASE[@]}" 'openai/gpt-6.4-sol=4/20')")"
has "a pricier sol is held, not bumped" "held codex-default gpt-6.2-sol -> gpt-6.4-sol (price 1/2 -> 4/20)" "$out"
has "held alone is rc 0" "rc=0" "$out"

echo "== 4. claude: dotted catalog slug -> dashed id; the old id goes to model_previous =="
fresh
out="$(run --apply --catalog="$(cat_of claude "${BASE[@]}" anthropic/claude-opus-5.7 anthropic/claude-opus-5.7:batch anthropic/claude-mythos-9)")"
has   "opus bump named" "bump claude-opus claude-opus-5-5 -> claude-opus-5-7" "$out"
hasnt "mythos (fable's gated twin) is not a new family" "new-claude-family" "$out"
( set +u; source "$TMP/r/src/lib/models.sh" 2>/dev/null
  eq_t "apply: model_latest opus is the new id" "claude-opus-5-7" "$(model_latest opus)"
  eq_t "apply: the old id heads model_previous opus" "claude-opus-5-5" "$(model_previous opus | head -1)"
  eq_t "apply: sonnet untouched" "claude-sonnet-5-5" "$(model_latest sonnet)"
) | tee "$TMP/sub"; n_ok=$(grep -c '^  ok' "$TMP/sub"); n_bad=$(grep -c '^  FAIL' "$TMP/sub"); PASS=$((PASS+n_ok)); FAIL=$((FAIL+n_bad))
out="$(run --catalog="$(cat_of fam "${BASE[@]}" anthropic/claude-tempo-1)")"
has "a Claude family we do not map is reported" "report new-claude-family anthropic/claude-tempo" "$out"

echo "== 5. kimi k-series and gemini flash keep their family =="
fresh
out="$(run --apply --catalog="$(cat_of kimi "${BASE[@]}" moonshotai/kimi-k3.2-pro moonshotai/kimi-k3.2-pro-highspeed \
  moonshotai/kimi-k4-code moonshotai/kimi-k3.5 google/gemini-3.9-flash google/gemini-4-flash-lite google/gemini-5-flash-preview google/gemini-4-carbon)")"
has "claude-on-moonshot opus -> newest kimi-k<v>-pro" "bump claude-on-moonshot-opus kimi-k3.1-pro -> kimi-k3.2-pro" "$out"
has "claude-on-moonshot haiku -> newest plain kimi-k<v>" "bump claude-on-moonshot-haiku kimi-k3 -> kimi-k3.5" "$out"
has "hermes moonshot -> newest plain kimi-k<v>" "bump hermes-moonshot kimi-k3 -> kimi-k3.5" "$out"
has "hermes google -> newest gemini-<v>-flash (not -lite, -preview, carbon)" "bump hermes-google gemini-3.5-flash -> gemini-3.9-flash" "$out"
grep -q '^  \[moonshot\]="kimi-k3.2-pro"$' <(awk '/^declare -A CLAUDE_PROVIDER_OPUS_MODEL=\(/,/^\)/' "$TMP/r/src/header.sh") \
  && ok_t "apply: the opus moonshot line moved" || bad_t "apply: the opus moonshot line did not move"
grep -q '^  \[moonshot\]="moonshot/kimi-k2.6"$' "$TMP/r/src/header.sh" \
  && ok_t "apply: a report pin (openclaw moonshot) is never edited" || bad_t "apply: openclaw moonshot was edited"
grep -q '^  \[google\]="google/gemini-3.5-flash"$' "$TMP/r/src/header.sh" \
  && ok_t "apply: openclaw google (report) untouched while hermes google moved" || bad_t "apply: openclaw google moved"

echo "== 6. never backwards, never on a broken catalog =="
fresh
out="$(run --catalog="$(cat_of older openai/gpt-5.6-sol anthropic/claude-opus-4.8 moonshotai/kimi-k2.6)")"
has   "a catalog of only older ids is current" "rc=0" "$out"
hasnt "and bumps nothing" "bump " "$out"
printf 'not json' >"$TMP/garbage.json"
has "garbage catalog: rc 2" "rc=2" "$(run --catalog="$TMP/garbage.json")"
has "no pinned family in the catalog: rc 2, never 'current'" "rc=2" "$(run --catalog="$(cat_of none openai/gpt-6.3-astra)")"
cp "$TMP/r/src/lib/models.sh" "$TMP/before"
run --apply --catalog="$TMP/garbage.json" >/dev/null
cmp -s "$TMP/before" "$TMP/r/src/lib/models.sh" && ok_t "rc 2 edits nothing" || bad_t "rc 2 edited models.sh"

echo "== 7. --apply: tests follow the exact old id only; a second run is a no-op =="
fresh
printf '%s\n' '# model-latest: frozen' 'want="gpt-6.2-sol"' >"$TMP/r/tests/fixture_unit.sh"
C="$(cat_of apply "${BASE[@]}" openai/gpt-6.4-sol openai/gpt-6.1-luna)"
run --apply --catalog="$C" >/dev/null
t="$(cat "$TMP/r/tests/pin_names_unit.sh")"
has "the exact pin in a test follows it" 'want="gpt-6.4-sol"' "$t"
has "a file marked frozen keeps its fixture ids (DIVE-11301)" 'want="gpt-6.2-sol"' "$(cat "$TMP/r/tests/fixture_unit.sh")"
has "a longer id (-pro) is left alone" 'pro="gpt-6.2-sol-pro"' "$t"
has "the included model (openai/…, a billing gate) is left alone" 'incl="openai/gpt-6-luna"' "$t"
has "the light pin's own test line follows it" 'light="gpt-6.1-luna"' "$t"
( set +u; source "$TMP/r/src/lib/models.sh" 2>/dev/null
  eq_t "apply: codex_model_default" "gpt-6.4-sol" "$(codex_model_default)"
  eq_t "apply: codex_included_model is never bumped" "openai/gpt-6-luna" "$(codex_included_model)"
) | tee "$TMP/sub"; n_ok=$(grep -c '^  ok' "$TMP/sub"); n_bad=$(grep -c '^  FAIL' "$TMP/sub"); PASS=$((PASS+n_ok)); FAIL=$((FAIL+n_bad))
has "second run against the same catalog: rc 0" "rc=0" "$(run --apply --catalog="$C")"
bash -n "$TMP/r/src/lib/models.sh" && bash -n "$TMP/r/src/header.sh" \
  && ok_t "the edited files still parse" || bad_t "an edited file no longer parses"

echo "== 8. the workflow =="
WF=.github/workflows/model-latest.yml
grep -q "cron:" "$WF" && grep -q 'bash scripts/model-latest-pr.sh' "$WF" \
  && ok_t "workflow: daily, runs the shipped loop" || bad_t "workflow: not scheduled or not running the loop"
[[ ! -e .github/workflows/codex-model-latest.yml && ! -e .github/workflows/claude-model-latest.yml ]] \
  && ok_t "the two one-table watchers are retired into it" || bad_t "an old watcher is still there"
grep -q 'secrets.GH_BOT_TOKEN' "$WF" && ok_t "workflow: bumps as the bot account, whose PRs start CI" || bad_t "workflow: GITHUB_TOKEN PRs never run CI"
! grep -q 'MODEL_LATEST_TOKEN' "$WF" && ok_t "workflow: names no secret that does not exist" || bad_t "workflow: still waits on MODEL_LATEST_TOKEN, which nobody set"
grep -q '\.permissions\.push' "$WF" && ok_t "workflow: a token without push rights stops before any PR" || bad_t "workflow: a dead token opens a PR that can never go green"
! grep -Eq 'GH_TOKEN: \$\{\{ *(secrets|github)\.GITHUB_TOKEN' "$WF" && ok_t "workflow: the loop never runs gh as GITHUB_TOKEN" || bad_t "workflow: gh runs as GITHUB_TOKEN"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
