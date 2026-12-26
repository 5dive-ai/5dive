#!/usr/bin/env bash
# DIVE-11751 — a re-run smoke must be able to clear itself. init-smoke run
# 51866975242: attempt 2 passed all three failed cells and `verdict` still quoted
# attempt 1. A re-run adds an artifact beside the old one; both had one name, and
# of two with one name download-artifact keeps the higher id. Ids are not in time
# order (claude / 22.04: attempt 1 = 17880292182, attempt 2 = 17879589877).
#
# For both workflows the REAL "write the result" step and the REAL verdict step
# run, read out of the yml, with docker and gh stubbed. The artifact store
# between them is modelled as measured: same name, older attempt wins.
# WF_DIR=<dir> grades another tree's workflows (the negative control).
#
# Run: bash tests/smoke_verdict_newest_attempt_unit.sh (no root, no network)
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
TMP="$(mktemp -d)"
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1
WF_DIR="${WF_DIR:-.github/workflows}"

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n' "$1"; sed 's/^/   | /' <<<"${2:-}"; }

# parts <workflow>: write.sh, verdict.sh and the artifact name, out of the yml
parts() {
  python3 - "$WF_DIR/$1.yml" "$TMP/$1" <<'PY'
import os, sys, yaml
wf = yaml.safe_load(open(sys.argv[1])); out = sys.argv[2]; os.makedirs(out, exist_ok=True)
smoke = wf["jobs"]["smoke"]["steps"]; verdict = wf["jobs"]["verdict"]["steps"]
def one(xs):
    xs = list(xs); assert len(xs) == 1, xs; return xs[0]
open(out + "/write.sh", "w").write(one(s["run"] for s in smoke if "-smoke-result.json" in s.get("run", "")))
open(out + "/verdict.sh", "w").write(one(s["run"] for s in verdict if "run" in s))
open(out + "/name", "w").write(one(s["with"]["name"] for s in smoke if "upload-artifact" in s.get("uses", "")))
PY
}

mkdir -p "$TMP/stubs"
# `docker exec` is the arm (exit code = result); `docker cp` hands over its json.
cat > "$TMP/stubs/docker" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  exec) [ "$RESULT" = pass ] ;;
  cp) case "$2" in
        *-smoke-result.json) printf '{"step":"init","result":"%s","detail":"attempt %s"}\n' "$RESULT" "$GITHUB_RUN_ATTEMPT" > "$3" ;;
        *) exit 1 ;;
      esac ;;
esac
EOS
chmod +x "$TMP/stubs/docker"

# attempt <wf> <n> <cell>=<pass|fail>...: run those cells as attempt n and upload
attempt() {
  local wf="$1" n="$2" kv name; shift 2
  for kv in "$@"; do
    rm -rf "$BOX/result"; : > "$BOX/out"
    sed "s#/tmp/result\b#$BOX/result#g" "$TMP/$wf/write.sh" > "$BOX/write.sh"
    PATH="$TMP/stubs:$PATH" RESULT="${kv#*=}" GITHUB_RUN_ATTEMPT="$n" GITHUB_OUTPUT="$BOX/out" \
      CELL="${kv%=*}" TYPE="${kv%=*}" OS=22.04 OPENROUTER_KEY='' ANTHROPIC_KEY='' CLAUDE_TOKEN='' \
      bash -e "$BOX/write.sh" >/dev/null 2>&1
    name=$(sed -E "s/\\$\{\{ *matrix\.(cell|type) *\}\}/${kv%=*}/; s/\\$\{\{ *matrix\.os *\}\}/22.04/; s/\\$\{\{ *github\.run_attempt *\}\}/$n/" "$TMP/$wf/name")
    [[ -e "$BOX/store/$name" ]] || cp -r "$BOX/result" "$BOX/store/$name"
  done
}

# verdict <wf> <cell>...: merge the store as merge-multiple does, then grade it
verdict() {
  local wf="$1" d; shift
  rm -rf "$BOX/results"; mkdir -p "$BOX/results"
  for d in "$BOX/store/"*/; do cp -r "$d." "$BOX/results/"; done
  sed "s#/tmp/results\b#$BOX/results#g; s#/tmp/summary.md#$BOX/summary.md#g" "$TMP/$wf/verdict.sh" > "$BOX/verdict.sh"
  OUT=$(CELLS=$(printf '%s\n' "$@" | jq -Rnc '{include: [inputs | {cell: ., type: ., os: "22.04"}]}') \
    POST=false GITHUB_STEP_SUMMARY="$BOX/step" bash -e "$BOX/verdict.sh" 2>&1); RC=$?
}
fresh() { BOX=$(mktemp -d "$TMP/box.XXXXXX"); mkdir -p "$BOX/store"; }
want()  { if [[ "$RC" == "$2" ]]; then ok_t "$1"; else bad_t "$1 (want exit $2, got $RC)" "$OUT"; fi; }
quotes() { if grep -q "failed at step=init: $2\$" <<<"$OUT"; then ok_t "$1"; else bad_t "$1" "$OUT"; fi; }

for wf in init-smoke harness-smoke; do
  parts "$wf" || { bad_t "$wf: its steps were found"; continue; }

  fresh; attempt $wf 1 claude=pass codex=pass; verdict $wf claude codex
  want "$wf: one attempt, all pass: green" 0
  fresh; attempt $wf 1 claude=fail codex=pass; verdict $wf claude codex
  want "$wf: one attempt, one fail: red" 1
  attempt $wf 2 claude=pass; verdict $wf claude codex
  want "$wf: the failed cell passes on attempt 2, the other is not re-run: green" 0
  fresh; attempt $wf 1 claude=fail codex=pass; attempt $wf 2 claude=fail; verdict $wf claude codex
  want "$wf: it fails on both: red" 1
  quotes "$wf: and the red quotes attempt 2" "attempt 2"
  fresh; attempt $wf 1 claude=pass; attempt $wf 2 claude=fail; verdict $wf claude
  want "$wf: pass, then fail: red" 1
  fresh; attempt $wf 9 claude=fail; attempt $wf 10 claude=pass; verdict $wf claude
  want "$wf: attempt 10 is newer than attempt 9: green" 0
  verdict $wf claude codex
  want "$wf: a cell with no result at all: red" 1
done

echo "passed=$PASS failed=$FAIL"
[[ "$FAIL" -eq 0 ]]
