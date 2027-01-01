#!/usr/bin/env bash
# model-latest-pr.sh — the daily loop's PR half (DIVE-10882). Run by
# .github/workflows/model-latest.yml on a clean checkout of main. No model call
# and no agent session anywhere: git, gh and scripts/model-latest.sh only.
#
#   1. scripts/model-latest.sh --apply edits every `bump` pin (same family,
#      same price). Nothing to bump: exit 0.
#   2. One branch per set of new ids (model-latest/<sha1 of the bump lines>):
#      a bump already open as a PR is not opened twice.
#   3. Commit, push, `gh pr create`.
#   4. The create-an-agent smoke: dispatch init-smoke.yml on the branch for the
#      runtimes the bump touches, and wait for it.
#   5. Smoke green: `gh pr merge --auto --squash`, then wait for CI and the merge.
#      The nightly release carries it; no grader row, no human merge.
#   6. Anything red (smoke, CI, merge not reached in time): leave the PR open and
#      open ONE issue titled "Model bump is red …" naming the PR, for dev. That
#      is the only path here that costs a person or an agent anything.
#   `held` and `report` lines never edit: they go in an informational issue.
#
# Env: GH (gh binary, default gh), MODEL_LATEST_CATALOG (a saved catalog, the
# dry-run seam), MODEL_LATEST_WAIT_SECS (merge wait, default 5400),
# MODEL_LATEST_POLL_SECS (default 30), MODEL_LATEST_SMOKE (0 skips the smoke:
# for the dry run's red arm only). Prints `pr=<url>`, `merged=<url>` or
# `red=<issue-url>` as its last line.
set -uo pipefail
GH="${GH:-gh}"
wait_secs="${MODEL_LATEST_WAIT_SECS:-5400}"
poll="${MODEL_LATEST_POLL_SECS:-30}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$here" || exit 2

args=(--apply)
[[ -n "${MODEL_LATEST_CATALOG:-}" ]] && args+=(--catalog="$MODEL_LATEST_CATALOG")
out="$(bash scripts/model-latest.sh "${args[@]}")"; rc=$?
printf '%s\n' "$out"
(( rc == 2 )) && { echo "::error::model-latest could not read the pins or the catalog"; exit 2; }

note="$(grep -E '^(held|report) ' <<<"$out" || true)"
NOTE_TITLE='Model pins a person should weigh (DIVE-10882)'
note_num() { "$GH" issue list --state open --limit 50 --json number,title --jq ".[] | select(.title == \"$NOTE_TITLE\") | .number" | head -1; }
if [[ -n "$note" ]]; then
  {
    echo "OpenRouter's catalog has a newer model in the same family for these pins, but the daily loop does not bump them by itself."
    echo
    echo '```'; echo "$note"; echo '```'
    echo
    echo "\`held\`: the new id is priced differently, so a seat on a default would change bill. \`report\`: the id is resolved by a list this catalog is not (openclaw's own catalog, DeepSeek's or a Token Plan's names), or it is a cost decision. Bump by hand in a normal PR if it is right."
    echo
    echo "<sub>Rewritten daily by \`.github/workflows/model-latest.yml\`.</sub>"
  } > note-body.md
  num="$(note_num)"
  if [[ -n "$num" ]]; then "$GH" issue edit "$num" --body-file note-body.md >/dev/null
  else "$GH" issue create --title "$NOTE_TITLE" --body-file note-body.md >/dev/null; fi
  rm -f note-body.md
else
  # Nothing left to weigh: an open note would go on naming pins already moved.
  num="$(note_num)"
  [[ -z "$num" ]] || "$GH" issue close "$num" --comment "Every pin listed here is current now." >/dev/null
fi

(( rc == 1 )) || { echo "nothing to bump"; exit 0; }
bumps="$(grep '^bump ' <<<"$out")"
labels="$(awk '{ print $2 }' <<<"$bumps" | paste -sd, -)"
ids="$(awk '{ print $5 }' <<<"$bumps" | paste -sd' ' -)"
branch="model-latest/$(printf '%s' "$bumps" | sha1sum | cut -c1-12)"

open="$("$GH" pr list --head "$branch" --state open --json url --jq '.[0].url // empty')"
if [[ -n "$open" ]]; then
  echo "already open: $open"; git checkout -q -- . ; exit 0
fi

# What the smoke must create: one agent per runtime the bump touches.
cells=""
grep -q '^bump codex-' <<<"$bumps" && cells+="codex,"
grep -q '^bump claude-' <<<"$bumps" && cells+="claude,"
grep -q '^bump hermes-' <<<"$bumps" && cells+="hermes-standard,"
cells="${cells%,}"

frag="changelog.d/model-latest-$(printf '%s' "$branch" | cut -d/ -f2).md"
{
  echo "## Unreleased — fix(models): new agents start on the newest model of the same family ($labels)"
  echo
  echo "The daily model check found a newer model in the same family and the same price, and moved the default: $(awk '{ printf "%s`%s` → `%s`", (NR > 1 ? ", " : ""), $3, $5 }' <<<"$bumps"). Agents on a default move to it at the update after a live test of the new model answers, where the rollout is on. A model you picked is never changed."
} > "$frag"

git checkout -q -b "$branch"
git add -A
git -c user.name="5dive model-latest" -c user.email="model-latest@users.noreply.github.com" \
  commit -q -m "fix(models): bump $labels to the newest of each family (DIVE-10882)" \
  -m "$bumps" -m "Opened by .github/workflows/model-latest.yml; merges itself when CI and the create-an-agent smoke are green." \
  || { echo "::error::nothing committed"; exit 2; }
git push -q origin "$branch" || { echo "::error::push of $branch failed"; exit 2; }

{
  echo "The daily model check (DIVE-10882) found a newer model **in the same family, at the same price**:"
  echo
  echo '```'; echo "$bumps"; echo '```'
  echo
  echo "It merges itself when CI and the create-an-agent smoke (\`init-smoke\`, cells: ${cells:-none}) are green; the nightly release carries it. Agents on a default move at the update after a live probe of the new id answers, where the rollout flag is on. If it goes red, an issue is opened for dev and this PR stays open."
  case "$labels" in *claude-*) echo; echo "A Claude bump: also bump the API's model setting (lodar/5dive-api src/lib/claude-models.ts)." ;; esac
} > pr-body.md
pr="$("$GH" pr create --head "$branch" --base main --title "fix(models): bump $labels to the newest of each family (DIVE-10882)" --body-file pr-body.md)" \
  || { echo "::error::gh pr create failed"; exit 2; }
rm -f pr-body.md
echo "pr=$pr"

red() { # <why>
  local title="Model bump is red: $labels (DIVE-10882)" body
  body="The daily model check opened $pr to move $ids, and it did not go green on its own: $1. The PR stays open. Fix the pin or the test it broke on the branch; it merges itself once green. If the new model cannot be used, close the PR."
  local n
  n="$("$GH" issue list --state open --limit 50 --json number,title --jq ".[] | select(.title == \"$title\") | .number" | head -1)"
  if [[ -n "$n" ]]; then "$GH" issue comment "$n" --body "$body" >/dev/null; echo "red=issue#$n"
  else echo "red=$("$GH" issue create --title "$title" --body "$body")"; fi
  exit 1
}

if [[ "${MODEL_LATEST_SMOKE:-1}" != 0 && -n "$cells" ]]; then
  "$GH" workflow run init-smoke.yml --ref "$branch" -f cells="$cells" -f os=24.04 \
    || red "the create-an-agent smoke could not be started"
  run=""
  for _ in $(seq 1 20); do
    run="$("$GH" run list --workflow init-smoke.yml --branch "$branch" --event workflow_dispatch --limit 1 --json databaseId --jq '.[0].databaseId // empty')"
    [[ -n "$run" ]] && break; sleep "$poll"
  done
  [[ -n "$run" ]] || red "the create-an-agent smoke never started"
  "$GH" run watch "$run" --exit-status >/dev/null || red "the create-an-agent smoke failed (run $run, cells $cells)"
  echo "smoke=green run=$run cells=$cells"
fi

"$GH" pr merge "$pr" --auto --squash || red "auto-merge could not be enabled"
"$GH" pr checks "$pr" --watch --fail-fast >/dev/null 2>&1 || red "CI failed"
deadline=$(( $(date +%s) + wait_secs ))
while :; do
  state="$("$GH" pr view "$pr" --json state --jq .state)"
  [[ "$state" == MERGED ]] && { echo "merged=$pr"; exit 0; }
  [[ "$state" == CLOSED ]] && red "the PR was closed before it merged"
  (( $(date +%s) < deadline )) || red "CI was green but the PR did not merge within $((wait_secs / 60)) minutes"
  sleep "$poll"
done
