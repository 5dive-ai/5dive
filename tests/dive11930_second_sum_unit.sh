#!/usr/bin/env bash
# DIVE-11930: two false reds that stopped the nightly release or hid a real red.
#   1. init-smoke asked the test model one sum, once: one wrong number refused the
#      release. A wrong NUMBER now earns one new sum; no reply, an error, prose or
#      a second wrong number stays red. The shipped blocks run here on stubs.
#   2. offline-update built and installed a file on a night release-cut cut
#      nothing, signed with a key the tag's 5dive refuses. The shipped "Pick the
#      tag" step runs here for every event, and the `if:` of every later step is read.
# Run: bash tests/dive11930_second_sum_unit.sh (no root, no network, ~7s)
set -uo pipefail
# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
TMP=$(mktemp -d)
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1
PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); echo "ok   $1"; }
bad_t() { FAIL=$((FAIL+1)); echo "FAIL $1${2:+ — $2}"; }

# --- 1. the reply checks --------------------------------------------------------
SM=scripts/init-smoke.sh
R="$TMP/replies.jsonl"
fn() { sed -n "/^$1() {/,/^}/p" "$SM"; }
{
  echo 'set -uo pipefail'
  grep -E "^(QUOTA_RE|CREDIT_RE)='" "$SM"
  grep -E '^cell_(key|type)\(\) ' "$SM"
  fn new_sum; fn wrong_number; fn webchat_sum; fn first_openclaw_sum
  echo 'reply_step() { local type=codex rc=0 a b want out said first=""'
  sed -n '/^  # A sum, so the answer is in no text/,/^  finish fail$/p' "$SM"
  echo '}'
} | sed "s#/tmp/webchat-replies.jsonl#$R#g" > "$TMP/lib.sh"
cat > "$TMP/stubs.sh" <<'STUB'
CELL=codex OS=t NAME=x STEP=reply DETAIL=""
finish() { echo "RESULT $1 $DETAIL"; exit 0; }
show_seat() { :; }; step() { :; }; sleep() { :; }; sudo() { :; }
cell_has_webchat() { return 1; }; cell_has_readme() { return 1; }
hermes_webchat_why() { :; }
# say <question>: what the model answers, one word of $PLAN per question asked.
say() {
  local n w s; n=$(( $(cat "$TMP/n") + 1 )); echo "$n" > "$TMP/n"; echo "$1" >> "$TMP/asked"
  w=$(cut -d' ' -f"$n" <<<"$PLAN")
  s=$(sed -n 's/^What is \([0-9]*\) + \([0-9]*\)?.*/\1 + \2/p' <<<"$1")
  case "$w" in
    right) echo $((s)) ;; wrong) echo $((s + 100)) ;; first) cat "$TMP/first" ;;
    prose) echo "I cannot do sums today." ;; approve) echo "needs your OK. Reply /approve" ;;
    error) echo "error: seat is gone 500"; return 1 ;; errnum) echo $((s + 100)); return 1 ;; *) : ;;
  esac
  [[ "$n" == 1 && -n "$s" ]] && echo $((s)) > "$TMP/first"; return 0
}
timeout() { say "$6"; }       # timeout 400 5dive agent ask <name> <question>
drop_inbox() { local t; t=$(say "$2") || true; [[ -z "$t" ]] || jq -cn --arg b "$t" '{body:$b}' >> "$R"; }
STUB
run() { # <function> <plan>: sets OUT (the log) and ASKED (questions asked)
  echo 0 > "$TMP/n"; : > "$TMP/asked"; : > "$R"
  OUT=$(PLAN="$2" TMP="$TMP" R="$R" bash -c '. "$TMP/lib.sh"; . "$TMP/stubs.sh"
    if [[ "$1" == reply_step ]]; then reply_step; else "$1" inbox home && finish pass; finish fail; fi' _ "$1" 2>&1)
  ASKED=$(wc -l < "$TMP/asked")
}
want_t() { # <name> <function> <plan> <pass|fail> <questions asked>
  run "$2" "$3"
  [[ "$OUT" == *"RESULT $4"* && "$ASKED" == "$5" ]] && ok_t "$2: $1" || bad_t "$2: $1 (asked $ASKED, want $5)" "$OUT"
}
for f in reply_step webchat_sum first_openclaw_sum; do
  want_t "right first is green, one question"        "$f" "right"       pass 1
  want_t "wrong then right is green, two questions"  "$f" "wrong right" pass 2
  [[ $(sort -u "$TMP/asked" | wc -l) == 2 && "$OUT" == *"asking one new sum"* ]] \
    && ok_t "$f: the second question is a new sum, and the log says so" || bad_t "$f: no new sum" "$OUT"
  want_t "wrong twice is red, never a third question" "$f" "wrong wrong right" fail 2
  n1=$(sed -n '1s/^What is \([0-9 +]*\)?.*/\1/p' "$TMP/asked"); n2=$(sed -n '2s/^What is \([0-9 +]*\)?.*/\1/p' "$TMP/asked")
  [[ "$OUT" == *"$((n1 + 100))"* && "$OUT" == *"$((n2 + 100))"* ]] \
    && ok_t "$f: both wrong answers are in the log" || bad_t "$f: an answer is missing from the log" "$OUT"
  want_t "no reply is red, not asked again"          "$f" "none right"  fail 1
  want_t "prose is red, not asked again"             "$f" "prose right" fail 1
  want_t "wrong, then no reply is red"               "$f" "wrong none"  fail 2
  want_t "the first sum's answer does not pass the second" "$f" "wrong first" fail 2
done
want_t "an error is red, not asked again" reply_step "error right" fail 1
want_t "a number from a failed ask is red, not asked again" reply_step "errnum right" fail 1
want_t "approval, wrong, then right is green" webchat_sum "approve wrong right" pass 3

# --- 2. offline-update: what runs for each event ---------------------------------
WF=.github/workflows/offline-update.yml
awk '/^      - name: Pick the tag$/{s=1} s && /^        run: \|$/{r=1; next} r && /^      - /{exit} r{sub(/^          /, ""); print}' "$WF" > "$TMP/pick.sh"
awk '/^      - name: /{if (n) print n "\t" c; n=$0; sub(/^      - name: /, "", n); c=""} /^        if: /{c=$0; sub(/^        if: /, "", c)} END{print n "\t" c}' "$WF" > "$TMP/steps"
mkdir -p "$TMP/repo" "$TMP/bin"
( cd "$TMP/repo" && git init -q . && : > .release-hold && git add . \
  && git -c user.name=t -c user.email=t@example.com commit -qm x && git tag v1.2.3 ) || bad_t "fixture repo"
printf '#!/bin/bash\n[[ -z "$ASSETS" ]] || printf "%%s\\n" "$ASSETS"\n' > "$TMP/bin/gh"; chmod +x "$TMP/bin/gh"
steps_for() { # <event> <release assets>: the steps that run, "|"-joined
  local build publish usb="" key="" name cond on out=""
  : > "$TMP/gho"
  ( cd "$TMP/repo" && PATH="$TMP/bin:$PATH" EVENT="$1" ASSETS="$2" WANT="" GITHUB_OUTPUT="$TMP/gho" bash "$TMP/pick.sh" ) >/dev/null \
    || { echo "pick step failed"; return; }
  build=$(sed -n 's/^build=//p' "$TMP/gho"); publish=$(sed -n 's/^publish=//p' "$TMP/gho")
  while IFS=$'\t' read -r name cond; do
    case "$cond" in
      ""|"always()") on=1 ;;
      "steps.p.outputs.build == 'true'") [[ "$build" == true ]] && on=1 || on=0 ;;
      "env.SIGN_KEY != ''") [[ -n "$key" ]] && on=1 || on=0 ;;
      "steps.usb.outputs.build == 'true'") [[ -n "$usb" ]] && on=1 || on=0 ;;
      "steps.p.outputs.publish == 'true' && env.SIGN_KEY != ''") [[ "$publish" == true && -n "$key" ]] && on=1 || on=0 ;;
      *) echo "unknown condition on '$name': $cond"; return ;;
    esac
    (( on )) || continue
    [[ "$name" == "Signing key" ]] && key=1
    [[ "$name" == "USB file — system packages" ]] && usb=1
    out+="$name|"
  done < "$TMP/steps"
  printf '%s' "$out"
}
all=$(cut -f1 "$TMP/steps" | tr '\n' '|')
noattach=${all/Attach to the release|/}
idle="Pick the tag|Forget the key|"
carried="5dive-offline-1.2.3.tar"
ev_t() { local got; got=$(steps_for "$2" "$3"); [[ "$got" == "$4" ]] && ok_t "offline-update: $1" || bad_t "offline-update: $1" "$got"; }
[[ "$all" == *"install on a fresh server"* && "$noattach" != "$all" ]] || bad_t "the workflow's steps were not read" "$all"
ev_t "a pull request builds and runs every arm, attaches nothing" pull_request "" "$noattach"
ev_t "a pull request does so when the tag carries its file too"   pull_request "$carried" "$noattach"
ev_t "a workflow_dispatch builds, runs every arm and attaches"    workflow_dispatch "$carried" "$all"
ev_t "a release cut with a new tag builds, runs every arm and attaches" workflow_run "" "$all"
ev_t "a release cut that cut nothing builds nothing and runs no arm" workflow_run "$carried" "$idle"

echo "$PASS passed, $FAIL failed"
(( FAIL == 0 ))
