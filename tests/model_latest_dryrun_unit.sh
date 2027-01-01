#!/usr/bin/env bash
# DIVE-10882: the daily model loop, end to end, unattended, against a FAKE
# catalog with a newer sol. scripts/model-latest-pr.sh runs exactly as the
# workflow runs it, on a clone whose `origin` is a local bare repo, with `gh`
# replaced by a stand-in that keeps PR state on disk:
#   - `pr checks --watch` is CI: it checks the PR branch out and runs that
#     tree's tests/*_unit.sh for real;
#   - `run watch` is the smoke stand-in: the branch's models.sh must source
#     and name a codex default that is a gpt-<v>-sol id (the real smoke,
#     init-smoke.yml, creates one agent per runtime on a fresh VM);
#   - `pr merge --auto` merges (squash, into the bare repo's main) once CI is
#     green, the way GitHub's auto-merge does.
# Arms: green (PR opened, passing, merged; main carries the new pin), red (a
# test the bump breaks: PR stays open, one issue for dev, main untouched),
# idempotent (an open bump is not opened twice), nothing to bump.
set -uo pipefail
# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.." || exit 1
. tests/lib/model_pins_fixture.sh   # model-latest: frozen — the ids below are fixtures, not today's pins
SRC="$PWD"
PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }
TMP="$(mktemp -d)"; trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

# ---- the gh stand-in ------------------------------------------------------
mkdir -p "$TMP/bin"
cat >"$TMP/bin/gh" <<'SHIM'
#!/usr/bin/env bash
# State: $GHS/log (every call), $GHS/pr-<n>.{branch,state,auto}, $GHS/issues.
set -uo pipefail
S="$GHS"; echo "gh $*" >>"$S/log"
flag() { local k="$1"; shift; while (($#)); do [[ "$1" == "$k" ]] && { echo "$2"; return; }; shift; done; }
url() { echo "https://github.com/5dive-ai/5dive/pull/$1"; }
num() { echo "${1##*/}"; }
ci() { # <branch> -> rc of that tree's unit tests
  local d; d="$(mktemp -d)"
  git clone -q --branch "$1" "$ORIGIN" "$d" || return 1
  local t rc=0
  for t in "$d"/tests/*_unit.sh; do bash "$t" >>"$S/ci.log" 2>&1 || rc=1; done
  rm -rf "$d"; return "$rc"
}
case "$1 $2" in
  "issue list") touch "$S/issues"
                jq -R 'split("\t") | select(.[2] == "open") | {number: (.[0] | tonumber), title: .[1]}' "$S/issues" \
                  | jq -s . | jq -r "$(flag --jq "$@")" ;;
  "issue create") touch "$S/issues"; n=$(( $(wc -l <"$S/issues") + 100 ))
                  printf '%s\t%s\topen\n' "$n" "$(flag --title "$@")" >>"$S/issues"
                  echo "https://github.com/5dive-ai/5dive/issues/$n" ;;
  "issue edit"|"issue comment") : ;;
  "issue close") sed -i "s/^\($3\t.*\t\)open$/\1closed/" "$S/issues" ;;
  "pr list")   b="$(flag --head "$@")"
               for f in "$S"/pr-*.branch; do [[ -f "$f" ]] || continue
                 n="${f##*/pr-}"; n="${n%.branch}"
                 [[ "$(cat "$f")" == "$b" && "$(cat "$S/pr-$n.state")" == OPEN ]] && url "$n"; done ;;
  "pr create") n=$(( $(ls "$S"/pr-*.branch 2>/dev/null | wc -l) + 1 ))
               b="$(flag --head "$@")"
               git ls-remote --exit-code "$ORIGIN" "refs/heads/$b" >/dev/null || { echo "no branch $b" >&2; exit 1; }
               echo "$b" >"$S/pr-$n.branch"; echo OPEN >"$S/pr-$n.state"; url "$n" ;;
  "workflow run") echo "$(flag --ref "$@")" >"$S/smoke.ref" ;;
  "run list")  [[ -f "$S/smoke.ref" ]] && echo 101 ;;
  "run watch") d="$(mktemp -d)"; git clone -q --branch "$(cat "$S/smoke.ref")" "$ORIGIN" "$d" || exit 1
               ( set +u; source "$d/src/lib/models.sh" && [[ "$(codex_model_default)" =~ ^gpt-[0-9.]+-sol$ ]] ); rc=$?
               rm -rf "$d"; exit "$rc" ;;
  "pr merge")  n="$(num "$3")"; echo 1 >"$S/pr-$n.auto" ;;
  "pr checks") n="$(num "$3")"; b="$(cat "$S/pr-$n.branch")"
               ci "$b" || { echo FAILED >"$S/pr-$n.ci"; exit 1; }
               echo GREEN >"$S/pr-$n.ci"
               if [[ -f "$S/pr-$n.auto" ]]; then   # GitHub's auto-merge, squash
                 d="$(mktemp -d)"; git clone -q "$ORIGIN" "$d"
                 ( cd "$d" && git merge -q --squash "origin/$b" && git commit -qm "squash $b (#$n)" && git push -q origin main ) \
                   && echo MERGED >"$S/pr-$n.state"; rm -rf "$d"
               fi ;;
  "pr view")   cat "$S/pr-$(num "$3").state" ;;
  *) echo "gh stand-in: unhandled: $*" >&2; exit 1 ;;
esac
SHIM
chmod +x "$TMP/bin/gh"

# ---- a repo with the shipped pins, the loop, and one pin-naming test -------
seed() { # <dir> [extra-test-body]
  local d="$1"
  rm -rf "$d" "$TMP/origin.git"; mkdir -p "$d/src/lib" "$d/scripts" "$d/tests" "$d/changelog.d"
  cp "$SRC/src/lib/models.sh" "$d/src/lib/"; cp "$SRC/src/header.sh" "$d/src/"
  freeze_pins "$d"
  cp "$SRC/scripts/model-latest.sh" "$SRC/scripts/model-latest-pr.sh" "$d/scripts/"
  cat >"$d/tests/pin_unit.sh" <<'T'
#!/usr/bin/env bash
cd "$(dirname "$0")/.."; set +u; source src/lib/models.sh
want="gpt-6.4-sol"   # rewritten by the bump from its old id
[[ "$(codex_model_default)" == "$want" || "$(codex_model_default)" == "gpt-6.2-sol" ]] || exit 1
grep -q "\"$(codex_model_default)\"" tests/pin_unit.sh
T
  sed -i 's/want="gpt-6.4-sol"/want="gpt-6.2-sol"/' "$d/tests/pin_unit.sh"
  [[ -n "${2:-}" ]] && printf '%s\n' "$2" >"$d/tests/breaks_unit.sh"
  git init -q -b main "$TMP/origin.git" --bare
  ( cd "$d" && git init -q -b main && git add -A && git commit -qm seed \
      && git remote add origin "$TMP/origin.git" && git push -q origin main )
}
catalog() { # <file> <id>=<price>...
  printf '%s\n' "${@:2}" | jq -R 'split("=") | {id: .[0], pricing: {prompt: (.[1] | split("/")[0]), completion: (.[1] | split("/")[1])}}' \
    | jq -s '{data: .}' >"$1"
}
loop() { # <work dir> <catalog> -> the loop's output, then rc=
  ( cd "$1" && GH="$TMP/bin/gh" MODEL_LATEST_CATALOG="$2" MODEL_LATEST_POLL_SECS=0 MODEL_LATEST_WAIT_SECS=5 \
      bash scripts/model-latest-pr.sh 2>&1; echo "rc=$?" )
}
main_pin() { git --git-dir="$TMP/origin.git" show main:src/lib/models.sh | sed -n "s/^codex_model_default() { printf '%s' \"\\(.*\\)\"; }$/\\1/p"; }
export ORIGIN="$TMP/origin.git" GHS="$TMP/ghs"
BASE=(openai/gpt-6.2-sol=1/2 openai/gpt-6-luna=1/2 anthropic/claude-opus-5.5=1/2 anthropic/claude-sonnet-5.5=1/2
      anthropic/claude-fable-5.2=1/2 anthropic/claude-haiku-5.5=1/2 google/gemini-3.5-flash=1/2
      moonshotai/kimi-k3=1/2 moonshotai/kimi-k3.1-pro=1/2)
catalog "$TMP/fake.json" "${BASE[@]}" openai/gpt-6.4-sol=1/2 openai/gpt-7-astra=8/40
catalog "$TMP/same.json" "${BASE[@]}"

echo "== A. green: a newer sol in a fake catalog -> PR opened, passing, merged, unattended =="
rm -rf "$GHS"; mkdir -p "$GHS"; seed "$TMP/w"
out="$(loop "$TMP/w" "$TMP/fake.json")"; printf '%s\n' "$out" | sed 's/^/     | /'
grep -q '^bump codex-default gpt-6.2-sol -> gpt-6.4-sol$' <<<"$out" && ok_t "the loop finds the newer sol, not astra" || bad_t "no sol bump"
grep -q '^pr=https://github.com/5dive-ai/5dive/pull/1$' <<<"$out" && ok_t "PR opened" || bad_t "no PR opened"
grep -q '^gh workflow run init-smoke.yml --ref model-latest/[0-9a-f]* -f cells=codex -f os=24.04$' "$GHS/log" \
  && ok_t "the create-an-agent smoke ran on the bump branch, codex cell" || bad_t "smoke not dispatched: $(cat "$GHS/log")"
grep -q '^smoke=green' <<<"$out" && ok_t "smoke green" || bad_t "smoke not green"
grep -q '^gh pr merge https://github.com/5dive-ai/5dive/pull/1 --auto --squash$' "$GHS/log" && ok_t "auto-merge turned on" || bad_t "auto-merge not enabled"
[[ "$(cat "$GHS/pr-1.ci")" == GREEN ]] && ok_t "CI (the branch's own unit tests) passed" || bad_t "CI did not pass"
grep -q '^merged=https://github.com/5dive-ai/5dive/pull/1$' <<<"$out" && grep -q '^rc=0$' <<<"$out" \
  && ok_t "merged, rc 0" || bad_t "not merged"
[[ "$(main_pin)" == gpt-6.4-sol ]] && ok_t "main now pins gpt-6.4-sol" || bad_t "main pins '$(main_pin)'"
grep -q '^want="gpt-6.4-sol"' <<<"$(git --git-dir="$TMP/origin.git" show main:tests/pin_unit.sh)" \
  && ok_t "the test naming the pin moved with it" || bad_t "the pin test was not rewritten"
grep -q '^changelog.d/model-latest-' <<<"$(git --git-dir="$TMP/origin.git" ls-tree --name-only main changelog.d/)" \
  && ok_t "a changelog fragment rides the merge" || bad_t "no changelog fragment"
! grep -q 'Model bump is red' "$GHS/issues" && ok_t "no red issue, no row: nobody was asked for anything" || bad_t "a red issue was opened on a green bump"
grep -q $'\tModel pins a person should weigh (DIVE-10882)\topen$' "$GHS/issues" \
  && ok_t "the report-only pin (openclaw moonshot k2.6 -> k3) goes to an informational issue, never a PR" || bad_t "no note issue"
grep -q '^squash model-latest/' <<<"$(git --git-dir="$TMP/origin.git" log -1 --format=%s main)" && ok_t "merged as one squash commit" || bad_t "merge shape"

echo "== B. red: the bump breaks a test -> PR stays open, ONE issue for dev, main untouched =="
rm -rf "$GHS"; mkdir -p "$GHS"
seed "$TMP/w" $'#!/usr/bin/env bash\ncd "$(dirname "$0")/.."; set +u; source src/lib/models.sh; [[ "$(codex_model_default)" == gpt-6.2-* ]]'
out="$(loop "$TMP/w" "$TMP/fake.json")"; printf '%s\n' "$out" | sed 's/^/     | /'
grep -q '^pr=' <<<"$out" && ok_t "PR opened" || bad_t "no PR"
[[ "$(cat "$GHS/pr-1.ci" 2>/dev/null)" == FAILED ]] && ok_t "CI red" || bad_t "CI not red"
grep -q '^red=https://github.com/5dive-ai/5dive/issues/101$' <<<"$out" && grep -q '^rc=1$' <<<"$out" \
  && ok_t "one issue opened, rc 1" || bad_t "no red issue"
[[ "$(grep -c 'Model bump is red: codex-default (DIVE-10882)' "$GHS/issues")" == 1 ]] && ok_t "exactly one red issue, naming the pin" || bad_t "issue title: $(cat "$GHS/issues")"
[[ "$(cat "$GHS/pr-1.state")" == OPEN ]] && ok_t "the PR stays open for the fix" || bad_t "PR state $(cat "$GHS/pr-1.state")"
[[ "$(main_pin)" == gpt-6.2-sol ]] && ok_t "main keeps gpt-6.2-sol" || bad_t "main moved on a red bump"

echo "== C. the next day: the open bump is not opened again =="
rm -rf "$TMP/w2"; git clone -q "$TMP/origin.git" "$TMP/w2"
out="$(loop "$TMP/w2" "$TMP/fake.json")"
grep -q '^already open: https://github.com/5dive-ai/5dive/pull/1$' <<<"$out" && grep -q '^rc=0$' <<<"$out" \
  && ok_t "already open -> no second PR" || bad_t "a second PR: $out"
[[ "$(ls "$GHS"/pr-*.branch | wc -l)" == 1 ]] && ok_t "still exactly one PR" || bad_t "PR count"
[[ -z "$(git -C "$TMP/w2" status --porcelain)" ]] && ok_t "the checkout is left clean" || bad_t "dirty checkout"

echo "== D. nothing newer: nothing opened =="
rm -rf "$GHS"; mkdir -p "$GHS"; seed "$TMP/w"
out="$(loop "$TMP/w" "$TMP/same.json")"
grep -q '^nothing to bump$' <<<"$out" && ! grep -q 'pr create' "$GHS/log" 2>/dev/null \
  && ok_t "no PR when every pin is current" || bad_t "opened something: $out"

echo "== E. the note: open while a pin is listed, closed once none is =="
note_is() { grep -q $'\tModel pins a person should weigh (DIVE-10882)\t'"$1"'$' "$GHS/issues"; }
printf '900\tSome other issue\topen\n' >>"$GHS/issues"
note_is open && ok_t "D's run left the note open (k2.6 -> k3 is still listed)" || bad_t "no open note: $(cat "$GHS/issues")"
out="$(loop "$TMP/w" "$TMP/nope.json")"
note_is open && ok_t "an unreadable catalog does not close it" || bad_t "closed on a failed read: $out"
catalog "$TMP/quiet.json" "${BASE[@]/moonshotai\/kimi-k3=*/moonshotai/kimi-k2.6=1/2}"
out="$(loop "$TMP/w" "$TMP/quiet.json")"
! grep -qE '^(held|report) ' <<<"$out" && note_is closed && ! note_is open && grep -q '^rc=0$' <<<"$out" \
  && ok_t "nothing listed: the note is closed, rc 0" || bad_t "note not closed: $out $(cat "$GHS/issues")"
grep -q $'^900\tSome other issue\topen$' "$GHS/issues" && ok_t "other issues are left alone" || bad_t "closed another issue"
: >"$GHS/log"; out="$(loop "$TMP/w" "$TMP/quiet.json")"
! grep -q 'issue close' "$GHS/log" && grep -q '^rc=0$' <<<"$out" && ok_t "no open note: nothing to close" || bad_t "closed twice: $(cat "$GHS/log")"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
