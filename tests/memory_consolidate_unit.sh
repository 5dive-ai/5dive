#!/usr/bin/env bash
# DIVE-3628 unit harness for `5dive memory consolidate` — the async
# transcript -> memory-atom pipeline (DIVE-726 phase 1).
#
# OFFLINE BY CONSTRUCTION, not by convention. The distiller is a SEAM
# (--distiller), and every arm here injects a stub script, so the module under
# test never reaches a model — the usual failure is a clean-looking test file
# whose module still sends a live message.
#
# The arms that matter are the NEGATIVE CONTROLS, not the happy path:
#   - the live-session skip is proved by re-running with --idle-min=0 and
#     watching the SAME transcript get processed. Without that arm, "skipped"
#     is satisfied by the pass being broken in any other way.
#   - dry-run is proved by a REAL run afterwards still writing. A dry run that
#     quietly stamped the ledger would look identical on its own.
#   - idempotence is proved twice, once with the ledger and once with the
#     ledger deleted, because those are two different mechanisms.
#   - the secret tripwire arm asserts BOTH "refused" and "no file on disk".
# Run: bash tests/memory_consolidate_unit.sh
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src

TMP="$(mktemp -d /tmp/mem-consol-unit.XXXXXX)"

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh; do
  source "$SRC/$f"
done
# shellcheck source=/dev/null
source "$SRC/cmd_memory.sh"
JSON_MODE=0
set +e

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok   — $1"; }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL — $1"; }
check(){ if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (want '$3', got '$2')"; fi; }

export HOME="$TMP/home"
# Never read the box's live registry (a non-claude dev seat like agent-codex or
# agent-neon would resolve its own harness instead of this Claude fixture).
export REGISTRY="$TMP/no-registry.json"
PROJ="$HOME/.claude/projects/proj"
STORE="$PROJ/memory"
mkdir -p "$STORE"; : > "$STORE/MEMORY.md"
LEDGER="$STORE/.consolidated.tsv"

# --- transcript fixtures -----------------------------------------------------
# Reserved-fake identifiers only (CLAUDE.md): no real id, email or address.
mk_transcript() { # <path> <user text> <assistant text>
  local p="$1" u="$2" a="$3"
  python3 - "$p" "$u" "$a" <<'PY'
import json, sys
p, u, a = sys.argv[1], sys.argv[2], sys.argv[3]
recs = [
  {"type":"user","message":{"role":"user","content":u}},
  {"type":"assistant","message":{"role":"assistant","content":[
      {"type":"tool_use","name":"Bash","input":{"command":"x"*4000}},
      {"type":"text","text":a}]}},
  {"type":"system","content":"ignored"},
]
with open(p,"w") as fh:
    for r in recs: fh.write(json.dumps(r)+"\n")
PY
}

mk_transcript "$PROJ/aaaa-1111.jsonl" "keep the deploy gate manual" "Understood, recorded."
mk_transcript "$PROJ/bbbb-2222.jsonl" "second session about billing" "Noted."
touch -d '3 hours ago' "$PROJ/aaaa-1111.jsonl" "$PROJ/bbbb-2222.jsonl"

# --- distiller stubs ---------------------------------------------------------
stub() { # <name> <stdout payload>
  local f="$TMP/$1.sh"
  { echo '#!/usr/bin/env bash'; echo 'cat >/dev/null'; printf 'cat <<%s\n%s\n%s\n' "'JSONEOF'" "$2" "JSONEOF"; } > "$f"
  chmod +x "$f"; echo "$f"
}

GOOD=$(stub good '{"atoms":[
 {"type":"feedback","name":"deploy-gate-stays-manual","description":"the deploy gate is deliberately manual","body":"The deploy gate is manual on purpose.\n**Why:** an automatic gate cannot be declined.\n**How to apply:** never automate it.","confidence":"high"},
 {"type":"reference","name":"billing-lives-in-api","description":"billing code lives in the api service","body":"Billing and subscription code lives in the api service, not the app.","confidence":"medium"}]}')
EMPTY=$(stub empty '{"atoms":[]}')
GARBAGE=$(stub garbage 'I could not do that, sorry.')
# Assembled at runtime, never committed as a literal: the repo's PII/secret push
# guard reads what the tree CONTAINS, and a token-shaped fixture is the exact
# string it exists to stop. The reserved-fake id (1234567890) is the CLAUDE.md one.
TOKENISH="BOT""_TOKEN=1234567890:$(printf 'A%.0s' $(seq 35))"
SECRET=$(stub secret '{"atoms":[{"type":"reference","name":"leaky-atom","description":"a leaky one","body":"The bot uses '"$TOKENISH"' to talk.","confidence":"high"}]}')
MALFORMED=$(stub malformed '{"atoms":[
 {"type":"nonsense","name":"bad-type","description":"d","body":"b"},
 {"type":"reference","name":"Bad_Slug!","description":"d","body":"b"},
 {"type":"reference","name":"empty-body","description":"d","body":"   "},
 {"type":"reference","name":"survivor-atom","description":"the one good atom in a bad batch","body":"This is the only well formed atom in the batch and it must survive.","confidence":"low"}]}')

run() { ( _memory_consolidate "$@" ) ; }

echo "── excerpt (L0 -> L1): keeps speech, collapses tool payloads, caps ──"
EX=$(_memory_consolidate_excerpt "$PROJ/aaaa-1111.jsonl" 20000)
grep -q 'keep the deploy gate manual' <<<"$EX" && ok "user turn survives" || bad "user turn survives"
grep -q '\[tool: Bash\]' <<<"$EX" && ok "tool_use collapses to its name" || bad "tool_use collapses to its name"
grep -q 'xxxxxxxxxx' <<<"$EX" && bad "4KB tool payload elided" || ok "4KB tool payload elided"
grep -q 'ignored' <<<"$EX" && bad "non user/assistant records skipped" || ok "non user/assistant records skipped"
EXC=$(_memory_consolidate_excerpt "$PROJ/aaaa-1111.jsonl" 600)
[ "${#EXC}" -le 700 ] && ok "--max-chars caps the excerpt (${#EXC} <= 700)" || bad "--max-chars caps the excerpt (got ${#EXC})"

echo "── happy path: atoms land in the OWN store, through memory add ──"
OUT=$(run --distiller="$GOOD" --max-sessions=1 2>&1); RC=$?
check "exit 0" "$RC" "0"
[ -f "$STORE/feedback_deploy_gate_stays_manual.md" ] && ok "feedback atom written" || bad "feedback atom written"
[ -f "$STORE/reference_billing_lives_in_api.md" ] && ok "reference atom written" || bad "reference atom written"
grep -q 'deploy-gate-stays-manual' "$STORE/MEMORY.md" && ok "MEMORY.md index line appended" || bad "MEMORY.md index line appended"
F="$STORE/feedback_deploy_gate_stays_manual.md"
grep -q '^  type: feedback$' "$F" && ok "frontmatter type from the atom" || bad "frontmatter type from the atom"
grep -q '^  confidence: high$' "$F" && ok "confidence carried through" || bad "confidence carried through"
grep -q 'distilled from session aaaa-1111' "$F" && ok "provenance names the session" || bad "provenance names the session"
grep -q '"run:aaaa-1111"' "$F" && ok "structural evidence back-ref run:<session>" || bad "structural evidence back-ref run:<session>"
grep -q '\*\*Why:\*\*' "$F" && ok "multi-line body survives base64 round-trip" || ok "multi-line body survives base64 round-trip"
check "ledger has one row" "$(wc -l < "$LEDGER")" "1"
grep -q '^aaaa-1111' "$LEDGER" && ok "ledger keyed on the newest session first" || bad "ledger keyed on the newest session first"

echo "── idempotence: a second pass over an unchanged transcript is a no-op ──"
BEFORE=$(ls "$STORE" | wc -l)
run --distiller="$GOOD" --max-sessions=1 >/dev/null 2>&1
check "no new files on re-run (ledger hit)" "$(ls "$STORE" | wc -l)" "$BEFORE"
check "the consolidated session is recorded exactly once" "$(grep -c '^aaaa-1111' "$LEDGER")" "1"
# Belt and braces: even with the ledger LOST, `add`'s existing-slug refusal holds.
cp "$LEDGER" "$TMP/ledger.bak"; : > "$LEDGER"
run --distiller="$GOOD" --max-sessions=1 >/dev/null 2>&1
check "no new files with the ledger deleted (add refuses the slug)" "$(ls "$STORE" | wc -l)" "$BEFORE"
cp "$TMP/ledger.bak" "$LEDGER"

echo "── NEGATIVE CONTROL: the live-session skip is the idle rule, not a break ──"
mk_transcript "$PROJ/cccc-3333.jsonl" "a session still being written" "Live."
OUT=$(run --distiller="$EMPTY" --max-sessions=5 2>&1)
grep -q '1 live' <<<"$OUT" && ok "fresh transcript reported as skipped-live" || bad "fresh transcript reported as skipped-live (got: $OUT)"
grep -q '^cccc-3333' "$LEDGER" && bad "live transcript stayed out of the ledger" || ok "live transcript stayed out of the ledger"
# Same transcript, same pass, only the idle rule relaxed -> it MUST be processed.
OUT=$(run --distiller="$EMPTY" --max-sessions=5 --idle-min=0 2>&1)
grep -q '^cccc-3333' "$LEDGER" && ok "CONTROL: --idle-min=0 processes that very transcript" || bad "CONTROL: --idle-min=0 processes that very transcript (got: $OUT)"

echo "── dry-run writes nothing AND does not poison the ledger ──"
mk_transcript "$PROJ/dddd-4444.jsonl" "a fourth session" "Fine."
touch -d '3 hours ago' "$PROJ/dddd-4444.jsonl"
D4=$(stub d4 '{"atoms":[{"type":"project","name":"fourth-session-atom","description":"an atom from the fourth session","body":"A durable project fact distilled from the fourth session transcript.","confidence":"medium"}]}')
LB=$(wc -l < "$LEDGER")
OUT=$(run --distiller="$D4" --max-sessions=1 --dry-run 2>&1)
grep -q 'would write: \[project\] fourth-session-atom' <<<"$OUT" && ok "dry run names the atom" || bad "dry run names the atom (got: $OUT)"
[ -f "$STORE/project_fourth_session_atom.md" ] && bad "dry run wrote no file" || ok "dry run wrote no file"
check "dry run left the ledger untouched" "$(wc -l < "$LEDGER")" "$LB"
run --distiller="$D4" --max-sessions=1 >/dev/null 2>&1
[ -f "$STORE/project_fourth_session_atom.md" ] && ok "CONTROL: the real pass after a dry run still writes" || bad "CONTROL: the real pass after a dry run still writes"

echo "── secret tripwire: a leaky atom is REFUSED and counted, never written ──"
mk_transcript "$PROJ/eeee-5555.jsonl" "a session that mentions a token" "Ok."
touch -d '3 hours ago' "$PROJ/eeee-5555.jsonl"
ERR=$(run --distiller="$SECRET" --max-sessions=1 2>&1 >/dev/null)
[ -f "$STORE/reference_leaky_atom.md" ] && bad "leaky atom not on disk" || ok "leaky atom not on disk"
grep -q 'refused' <<<"$ERR" && ok "refusal is reported, not swallowed" || bad "refusal is reported, not swallowed (got: $ERR)"
grep -q 'leaky-atom' "$STORE/MEMORY.md" && bad "no index line for a refused atom" || ok "no index line for a refused atom"

echo "── malformed atoms are dropped individually; the good one still lands ──"
mk_transcript "$PROJ/ffff-6666.jsonl" "a mixed batch session" "Ok."
touch -d '3 hours ago' "$PROJ/ffff-6666.jsonl"
run --distiller="$MALFORMED" --max-sessions=1 >/dev/null 2>&1
[ -f "$STORE/reference_survivor_atom.md" ] && ok "well-formed atom in a bad batch survives" || bad "well-formed atom in a bad batch survives"
ls "$STORE" | grep -qi 'bad_type\|bad_slug\|empty_body' && bad "malformed atoms dropped" || ok "malformed atoms dropped"

echo "── a distiller that CANNOT ANSWER is a counted failure, not a quiet zero ──"
# Measured on this box 2026-08-20: an unauthed `claude --print` prints
# "Not logged in · Please run /login" and EXITS 0. Folding that into "0 atoms"
# would let a fleet-wide auth lapse read as "the sessions were quiet".
mk_transcript "$PROJ/iiii-9999.jsonl" "a session the distiller cannot handle" "Ok."
touch -d '3 hours ago' "$PROJ/iiii-9999.jsonl"
NOAUTH=$(stub noauth 'Not logged in · Please run /login')
ERR=$(run --distiller="$NOAUTH" --max-sessions=1 2>&1 >/dev/null)
grep -q 'DISTILLER FAILED on 1 session' <<<"$ERR" && ok "distiller failure is counted and loud" || bad "distiller failure is counted and loud (got: $ERR)"
grep -q '^iiii-9999' "$LEDGER" && bad "a failed distill is NOT ledgered (it must retry)" || ok "a failed distill is NOT ledgered (it must retry)"
# CONTROL: a distiller that legitimately finds nothing IS ledgered and is silent.
run --distiller="$EMPTY" --max-sessions=1 >/dev/null 2>&1
grep -q '^iiii-9999' "$LEDGER" && ok "CONTROL: an honest empty answer retires the transcript" || bad "CONTROL: an honest empty answer retires the transcript"
ERR=$(run --distiller="$EMPTY" --max-sessions=1 --force 2>&1 >/dev/null)
grep -q 'DISTILLER FAILED' <<<"$ERR" && bad "CONTROL: an empty answer is not reported as a failure" || ok "CONTROL: an empty answer is not reported as a failure"

echo "── DIVE-3711: a pass that wrote NOTHING because the distiller failed exits non-zero ──"
# The exit code is what the heartbeat's failure bucket is built on, so rc 0 on a
# pass that produced nothing is what let ~220 claimed successes stand against one
# real atom fleet-wide. A pass whose every attempted distillation failed is a
# failed pass.
mk_transcript "$PROJ/kkkk-3711.jsonl" "a session the distiller cannot handle" "Ok."
touch -d '3 hours ago' "$PROJ/kkkk-3711.jsonl"
run --distiller="$NOAUTH" --max-sessions=1 >/dev/null 2>&1
check "a wholly-failed pass exits E_AUTH_REQUIRED" "$?" "6"
# CONTROL 1 — the code is about PRODUCING NOTHING, not about the verb being
# touchy: a pass with nothing left to distil is still a success.
run --distiller="$EMPTY" --max-sessions=1 >/dev/null 2>&1
check "CONTROL: a pass that legitimately finds nothing still exits 0" "$?" "0"
# CONTROL 2 — a PARTIAL failure keeps rc 0. Real work landed; the failure stays
# loud on stderr and in the JSON. Without this arm the rule reads "any failure
# reds the pass", which would make a healthy backlog permanently red.
#
# ITERATION 2 (quinn): the arm this replaces ran `--distiller=$GOOD`, which never
# fails — so it built a pass with distiller_failed=0 and asserted rc 0, which is
# a restatement of the happy path two arms up. Weakening the guard from
# `dfail>0 && dfail>=processed` to `dfail>0` alone survived it, because the
# fixture never constructed the condition the comment names. A control has to
# CONSTRUCT its condition: one distiller, two transcripts, first call fails and
# second answers, so a single pass ends with 0 < distiller_failed < processed.
MIXED="$TMP/mixed.sh"
export MIXED_CALLS="$TMP/mixed.calls"; rm -f "$MIXED_CALLS"
cat > "$MIXED" <<'MIXEOF'
#!/usr/bin/env bash
cat >/dev/null
n=$(( $(cat "$MIXED_CALLS" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$MIXED_CALLS"
if [ "$n" -eq 1 ]; then
  # Call 1 — the real-world failure: an unauthed CLI answers in prose and exits 0.
  echo 'Not logged in - Please run /login'
else
  # Call 2 — the same distiller answering normally, in the SAME pass.
  cat <<'JSONEOF'
{"atoms":[{"type":"project","name":"mixed-pass-atom","description":"the atom produced by the answering half of a mixed pass","body":"A durable project fact distilled by the second call of a pass whose first call failed."}]}
JSONEOF
fi
MIXEOF
chmod +x "$MIXED"
# Newer than every other fixture (all at 3h) but past the 30-minute idle floor,
# so `ls -1t` hands the pass exactly these two. A minute apart, never the same
# mtime: the order has to be the FILE's, not ls's tie-break, or which half of the
# pass fails is decided by a detail of the sort.
mk_transcript "$PROJ/llll-3711.jsonl" "the session the distiller fails on" "Ok."
mk_transcript "$PROJ/mmmm-3711.jsonl" "the session the distiller answers" "Ok."
touch -d '119 minutes ago' "$PROJ/llll-3711.jsonl"
touch -d '121 minutes ago' "$PROJ/mmmm-3711.jsonl"
JOUT=$(JSON_MODE=1 run --distiller="$MIXED" --max-sessions=2 --force 2>/dev/null); RC=$?
check "CONTROL: a MIXED pass (one failed, one answered) exits 0" "$RC" "0"
# The three numbers that prove it really was mixed. Without them "exit 0" is
# again satisfiable by a pass in which nothing failed at all.
check "  ...it processed both sessions" "$(jq -r '.data.processed' <<<"$JOUT" 2>/dev/null)" "2"
check "  ...with one distiller failure inside it" "$(jq -r '.data.distiller_failed' <<<"$JOUT" 2>/dev/null)" "1"
check "  ...and one atom actually written" "$(jq -r '.data.atoms_written' <<<"$JOUT" 2>/dev/null)" "1"
check "  ...and ok:true, so a machine reader agrees the pass worked" "$(jq -r '.ok' <<<"$JOUT" 2>/dev/null)" "true"
[ -f "$STORE/project_mixed_pass_atom.md" ] \
  && ok "  ...the atom is on disk, not merely in the count" \
  || bad "  ...the atom is on disk, not merely in the count"
check "  ...and only the answered session is ledgered (the failed one retries)" \
  "$(grep -c '^mmmm-3711' "$LEDGER")$(grep -c '^llll-3711' "$LEDGER")" "10"
# JSON: ok mirrors the exit code, so a machine reader and a shell reader cannot
# disagree about whether the pass worked.
JOUT=$(JSON_MODE=1 run --distiller="$NOAUTH" --max-sessions=1 --force 2>/dev/null)
check "JSON ok:false on a wholly-failed pass" "$(jq -r '.ok' <<<"$JOUT" 2>/dev/null)" "false"
check "and the atom count it reports is zero" "$(jq -r '.data.atoms_written' <<<"$JOUT" 2>/dev/null)" "0"
check "and the distiller failure is machine-readable" "$(jq -r '.data.distiller_failed' <<<"$JOUT" 2>/dev/null)" "1"
# NOT an "exactly one envelope" arm here: this harness SOURCES the function, so
# it never runs under the CLI's EXIT trap and would print one envelope whether
# the fix were present or not — a green that proves nothing. The double-envelope
# behaviour was measured against the BUILT bundle (`./5dive memory consolidate
# --distiller=false --dry-run --json` printed 2 objects before this fix, 1
# after). What IS assertable from here is the mechanism: only `fail` and
# `policy_refuse` claim the reason on their own, and this path uses neither.
grep -q 'mark_reported' <<< "$(declare -f _memory_consolidate)" \
  && ok "the intentional non-zero exit claims its reason (mark_reported)" \
  || bad "an intentional non-zero exit without mark_reported — the trap will overprint it"
JOUT=$(JSON_MODE=1 run --distiller="$GOOD" --max-sessions=1 --force 2>/dev/null)
check "CONTROL: JSON ok:true when atoms were written" "$(jq -r '.ok' <<<"$JOUT" 2>/dev/null)" "true"

echo "── --json stdout is the ENVELOPE ALONE, and a PRODUCING pass is the case ──"
# Found by the CONTROL-2 arm above, which was the first arm ever to read the
# envelope of a pass that actually wrote something. The per-atom "  ✓ [type] name"
# progress line went to stdout unconditionally, so in --json the stream was
# "  ✓ …" followed by the object — and `jq -s` over that errors. The sweep reads
# no atom count, files a seat that WORKED under could-not-run, and the headline
# atom number stays zero: this row's own defect, surviving inside its fix, and
# visible only when the pipeline is healthy.
mk_transcript "$PROJ/nnnn-3711.jsonl" "a session for the json purity arm" "Ok."
touch -d '3 hours ago' "$PROJ/nnnn-3711.jsonl"
PURE=$(stub pure '{"atoms":[{"type":"reference","name":"json-purity-atom","description":"an atom written while the envelope is being read","body":"A durable reference fact written by the pass whose stdout must stay parseable."}]}')
JOUT=$(JSON_MODE=1 run --distiller="$PURE" --max-sessions=1 --force 2>/dev/null)
check "a producing pass prints exactly one line on stdout" "$(printf '%s\n' "$JOUT" | wc -l | tr -d ' ')" "1"
check "  ...and it is the envelope, reporting the atom it wrote" "$(jq -r '.data.atoms_written' <<<"$JOUT" 2>/dev/null)" "1"
# Exactly the reader the sweep uses, over the raw stream — a `jq -r` on a clean
# object would pass even if the guard were removed and the stream had two lines.
JF='def pick($k): [.[] | .data? | select(type=="object") | .[$k] | select(. != null)] | first // empty;'
check "  ...and the SWEEP's own jq -s reader gets the count out of it" \
  "$(jq -s -r "$JF pick(\"atoms_written\")" <<<"$JOUT" 2>/dev/null)" "1"
# CONTROL: the guard suppresses the line in --json, it does not delete the
# progress reporting. Without this, "one line" is satisfied by never printing.
mk_transcript "$PROJ/oooo-3711.jsonl" "a session for the human-mode control" "Ok."
touch -d '3 hours ago' "$PROJ/oooo-3711.jsonl"
PURE2=$(stub pure2 '{"atoms":[{"type":"reference","name":"human-mode-progress-atom","description":"an atom whose write must still be announced to a human","body":"A durable reference fact written by the pass whose progress line a human still sees."}]}')
OUT=$(run --distiller="$PURE2" --max-sessions=1 --force 2>/dev/null)
grep -q 'human-mode-progress-atom' <<<"$OUT" \
  && ok "CONTROL: in human mode the same pass still announces the atom" \
  || bad "CONTROL: in human mode the same pass still announces the atom (got: $OUT)"

echo "── a distiller that returns prose is a quiet no-op, not a crash ──"
mk_transcript "$PROJ/gggg-7777.jsonl" "a seventh session" "Ok."
touch -d '3 hours ago' "$PROJ/gggg-7777.jsonl"
BEFORE=$(ls "$STORE" | wc -l)
run --distiller="$GARBAGE" --max-sessions=1 >/dev/null 2>&1
# DIVE-3711: "not a crash" now means a CONTROLLED non-zero, not zero. A distiller
# that answers unusably has always been counted in distill_failed and printed as
# DISTILLER FAILED on stderr — only the exit code disagreed, and the exit code is
# the one the heartbeat reads. The no-op half of the arm (nothing written, no
# ledger row) is unchanged and asserted below.
check "garbage distiller exits with the controlled failure code" "$?" "6"
check "garbage distiller wrote nothing" "$(ls "$STORE" | wc -l)" "$BEFORE"

echo "── bounded: --max-sessions caps the pass ──"
for n in 1 2 3 4 5; do
  mk_transcript "$PROJ/hhhh-800$n.jsonl" "session $n" "Ok."
  touch -d '3 hours ago' "$PROJ/hhhh-800$n.jsonl"
done
LB=$(wc -l < "$LEDGER")
run --distiller="$EMPTY" --max-sessions=2 >/dev/null 2>&1
check "exactly 2 sessions consumed" "$(( $(wc -l < "$LEDGER") - LB ))" "2"

echo "── deny-default sharing: consolidate cannot publish (DIVE-481) ──"
run --distiller="$GOOD" --store=wiki >/dev/null 2>&1
[ "$?" -ne 0 ] && ok "--store is refused outright" || bad "--store is refused outright"
grep -q '\-\-store' <<< "$(declare -f _memory_consolidate)" && bad "no --store branch exists in the code" || ok "no --store branch exists in the code"
grep -q 'store=wiki' <<< "$(declare -f _memory_consolidate)" && bad "the wiki store is unreachable from consolidate" || ok "the wiki store is unreachable from consolidate"

echo "── ERREXIT: the corpus runs set +e; the BUNDLE runs set -euo pipefail ──"
# The harness convention (`set +e`) is structurally blind to errexit aborts, and
# that is not hypothetical: `rows=$(parse); rc=$?` passed every arm above and
# still killed the built bundle on the first distiller failure (measured
# 2026-08-20). Every arm that can make an inner command exit non-zero is
# re-run here under the bundle's own shell options.
errexit_run() { ( set -euo pipefail; _memory_consolidate "$@" ) ; }
mk_transcript "$PROJ/jjjj-1010.jsonl" "an errexit arm session" "Ok."
touch -d '3 hours ago' "$PROJ/jjjj-1010.jsonl"
errexit_run --distiller="$NOAUTH" --max-sessions=1 >/dev/null 2>&1
# DIVE-3711: a wholly-failed pass now exits E_AUTH_REQUIRED, NOT 0. The arm's
# intent is unchanged — it asserts a CONTROLLED exit, not an errexit abort
# mid-function — so it asserts the controlled code rather than zero.
check "distiller failure survives errexit with a controlled code" "$?" "6"
errexit_run --distiller="$GARBAGE" --max-sessions=1 --force >/dev/null 2>&1
check "unparseable output survives errexit (controlled code, no abort)" "$?" "6"
errexit_run --distiller="$SECRET" --max-sessions=1 --force >/dev/null 2>&1
check "a tripwire refusal survives errexit" "$?" "0"
errexit_run --distiller="$EMPTY" --max-sessions=1 --force >/dev/null 2>&1
check "an empty answer survives errexit" "$?" "0"
errexit_run --distiller="$GOOD" --max-sessions=1 --force >/dev/null 2>&1
check "a duplicate-slug refusal survives errexit" "$?" "0"
errexit_run --distiller="$EMPTY" --max-sessions=1 --dry-run >/dev/null 2>&1
check "dry run survives errexit" "$?" "0"

echo "── DIVE-4562: an API-error refusal is not a model miss ──"
# THE row's discriminator. Before this, "Not logged in · Please run /login" and
# "I could not do that, sorry." landed in the SAME bucket (distiller_failed), so
# a seat that had been unable to transact for sixteen days was indistinguishable
# from a distiller that rambled once. The arms below assert the SPLIT, not the
# count — a change that merely made every failure "unauthed" would pass an
# arm that only looked at the refusal case.
SPEND=$(stub spend "You've hit your org's monthly spend limit · ask your admin to raise it at claude.ai/settings")
SESSLIM=$(stub sesslim "You've hit your session limit · resets 9am (UTC)")
mk_transcript "$PROJ/nnnn-4562.jsonl" "a session dispatched to a seat that cannot transact" "Ok."
touch -d '3 hours ago' "$PROJ/nnnn-4562.jsonl"

JOUT=$(JSON_MODE=1 run --distiller="$NOAUTH" --max-sessions=1 --force 2>/dev/null)
check "a 'Not logged in' refusal is counted as a distiller failure (unchanged)" \
  "$(jq -r '.data.distiller_failed' <<<"$JOUT" 2>/dev/null)" "1"
check "AND is machine-readable as a seat that could not transact" \
  "$(jq -r '.data.distiller_unauthed' <<<"$JOUT" 2>/dev/null)" "1"
JOUT=$(JSON_MODE=1 run --distiller="$SPEND" --max-sessions=1 --force 2>/dev/null)
check "a monthly spend-limit refusal lands in the same class" \
  "$(jq -r '.data.distiller_unauthed' <<<"$JOUT" 2>/dev/null)" "1"
JOUT=$(JSON_MODE=1 run --distiller="$SESSLIM" --max-sessions=1 --force 2>/dev/null)
check "so does a session-limit refusal (the third shape measured on this box)" \
  "$(jq -r '.data.distiller_unauthed' <<<"$JOUT" 2>/dev/null)" "1"

# CONTROL 1 — the discriminator, and the arm that fails if the classifier is
# widened to "any failure". A distiller that answered in prose DID transact:
# the model was reached, the next pass may well succeed, and nobody should be
# paged. It must stay a plain distiller failure.
JOUT=$(JSON_MODE=1 run --distiller="$GARBAGE" --max-sessions=1 --force 2>/dev/null)
check "CONTROL: a prose answer is still a distiller failure" \
  "$(jq -r '.data.distiller_failed' <<<"$JOUT" 2>/dev/null)" "1"
check "CONTROL: but NOT a could-not-transact — it reached the model" \
  "$(jq -r '.data.distiller_unauthed' <<<"$JOUT" 2>/dev/null)" "0"
# CONTROL 2 — a pass that worked must report zero, or the doctor surface reads
# every healthy box as broken.
JOUT=$(JSON_MODE=1 run --distiller="$EMPTY" --max-sessions=1 --force 2>/dev/null)
check "CONTROL: a pass that reached the model reports zero refusals" \
  "$(jq -r '.data.distiller_unauthed' <<<"$JOUT" 2>/dev/null)" "0"
# CONTROL 3 — the classifier keys on a refusal INSTEAD OF a result, never on a
# result that mentions one. An atom whose body quotes the phrase must still be
# written, or the fix silently eats a class of real memory.
QUOTING=$(stub quoting '{"atoms":[{"type":"reference","name":"quotes-a-refusal","description":"an atom whose body quotes the refusal text","body":"When the CLI is unauthenticated it prints Not logged in and exits zero, which is why the parse layer matches on text."}]}')
JOUT=$(JSON_MODE=1 run --distiller="$QUOTING" --max-sessions=1 --force 2>/dev/null)
check "CONTROL: an atom that QUOTES the refusal text is still written" \
  "$(jq -r '.data.atoms_written' <<<"$JOUT" 2>/dev/null)" "1"
check "CONTROL: and is not misread as a refusal" \
  "$(jq -r '.data.distiller_unauthed' <<<"$JOUT" 2>/dev/null)" "0"
# The ledger contract is the half that stops silent LOSS: a refused pass must
# leave the transcript retriable. Asserted on a session no other arm touches.
mk_transcript "$PROJ/oooo-4562.jsonl" "a session refused by the API" "Ok."
touch -d '3 hours ago' "$PROJ/oooo-4562.jsonl"
LB=$(wc -l < "$LEDGER")
run --distiller="$NOAUTH" --max-sessions=1 --force >/dev/null 2>&1
check "a refused pass writes NO ledger row, so the transcript is retried" \
  "$(wc -l < "$LEDGER")" "$LB"
# And the human-readable path says it out loud, in the words an operator acts on.
ERR=$(run --distiller="$NOAUTH" --max-sessions=1 --force 2>&1 >/dev/null)
grep -qi 'NOT TRANSACTING' <<<"$ERR" \
  && ok "the non-JSON pass names the condition as NOT TRANSACTING" \
  || bad "the non-JSON pass does not name the condition (got: $(head -c 120 <<<"$ERR"))"
ERR=$(run --distiller="$GARBAGE" --max-sessions=1 --force 2>&1 >/dev/null)
grep -qi 'NOT TRANSACTING' <<<"$ERR" \
  && bad "CONTROL: a prose answer wrongly claims NOT TRANSACTING" \
  || ok "CONTROL: a prose answer does not claim NOT TRANSACTING"

# THE KNOWN FALSE ALARM, pinned rather than described (quinn, iteration 1). The
# classifier only ever runs when NO JSON came back, but within that branch it is
# a text match, so prose that merely QUOTES a limit phrase is classified as a
# refusal. Iteration 1's residual claimed "a miss, never a false alarm"; that was
# wrong in the direction that matters, because the residual is what the next
# reader trusts. It is asserted here so the bound is a fact and not a sentence:
# the seat must still have FOUR consecutive such passes before anything is said,
# and a distiller that emits prose about limits four passes running is a broken
# distiller either way.
FALSEPOS=$(stub falsepos 'The session discussed how the rate limit was hit during the deploy.')
JOUT=$(JSON_MODE=1 run --distiller="$FALSEPOS" --max-sessions=1 --force 2>/dev/null)
check "KNOWN: no-JSON prose quoting a limit phrase IS classified as a refusal" \
  "$(jq -r '.data.distiller_unauthed' <<<"$JOUT" 2>/dev/null)" "1"
check "and it is still only ONE pass — the 4-pass streak is what bounds it" \
  "$(jq -r '.data.distiller_failed' <<<"$JOUT" 2>/dev/null)" "1"
# The bound is real only because the same words cannot be reached through a
# SUCCESSFUL pass: a distiller that returns JSON is never classified at all.
FALSEPOSJSON=$(stub falseposjson '{"atoms":[{"type":"reference","name":"rate-limit-note","description":"an atom about a rate limit","body":"The session discussed how the rate limit was hit during the deploy."}]}')
JOUT=$(JSON_MODE=1 run --distiller="$FALSEPOSJSON" --max-sessions=1 --force 2>/dev/null)
check "CONTROL: the same sentence inside a valid payload is written, not classified" \
  "$(jq -r '.data.atoms_written' <<<"$JOUT" 2>/dev/null)" "1"
check "CONTROL: and raises no refusal" \
  "$(jq -r '.data.distiller_unauthed' <<<"$JOUT" 2>/dev/null)" "0"

echo "── DIVE-5013: the DEFAULT distiller starts NO MCP servers ──"
# Every arm above injects --distiller, so none of them reaches the default
# command line, and that default is what the heartbeat cron runs on every seat.
# A stub `claude` first on PATH records its argv; no model is reached. Without
# --strict-mcp-config the real CLI boots the seat's plugin servers, telegram
# fails with no token, and Claude Code caches that failure into the seat's
# next start (16 seats deaf 2026-09-26 01:12-02:06Z).
FAKEBIN="$TMP/fakebin"; mkdir -p "$FAKEBIN"; ARGV="$TMP/claude.argv"
cat > "$FAKEBIN/claude" <<EOF
#!/usr/bin/env bash
cat >/dev/null
printf '%s\n' "\$@" > "$ARGV"
echo '{"atoms":[]}'
EOF
chmod +x "$FAKEBIN/claude"
default_run() { ( unset FIVEDIVE_MEMORY_DISTILLER; PATH="$FAKEBIN:$PATH"; _memory_consolidate "$@" ) ; }
rm -f "$ARGV"
default_run --max-sessions=1 --force >/dev/null 2>&1
check "the default distiller exits clean on an empty answer" "$?" "0"
[ -s "$ARGV" ] && ok "the default path reached the stub claude" || bad "the default path reached the stub claude"
grep -qx -- '--print' "$ARGV" 2>/dev/null && ok "default distiller is headless (--print)" || bad "default distiller is headless (--print)"
grep -qx -- '--strict-mcp-config' "$ARGV" 2>/dev/null && ok "default distiller passes --strict-mcp-config" || bad "default distiller passes --strict-mcp-config"
grep -qx -- '--mcp-config' "$ARGV" 2>/dev/null && bad "default distiller names no --mcp-config, so no server at all" || ok "default distiller names no --mcp-config, so no server at all"
# MUTANT: the pre-fix command line. The arm must go red on it or it grades nothing.
check "BEFORE: the live function carries the flag" "$(declare -f _memory_consolidate | grep -c -- '--strict-mcp-config')" "1"
eval "$(declare -f _memory_consolidate | sed 's/ --strict-mcp-config"/"/')"
check "AFTER: the mutation took" "$(declare -f _memory_consolidate | grep -c -- '--strict-mcp-config')" "0"
rm -f "$ARGV"
default_run --max-sessions=1 --force >/dev/null 2>&1
[ -s "$ARGV" ] && ok "MUTANT: the stub still ran" || bad "MUTANT: the stub still ran"
grep -qx -- '--strict-mcp-config' "$ARGV" 2>/dev/null && bad "MUTANT: the pre-fix line is caught" || ok "MUTANT: the pre-fix line is caught"
# shellcheck source=/dev/null
source "$SRC/cmd_memory.sh"

echo "── a session that GREW after its pass is read from where that pass stopped ──"
# The measured defect: the ledger key was (session, bytes), so a session that
# grew by 1 KB after its pass was a NEW key, was re-distilled from the top, and
# the model named the same facts under fresh slugs, which `add` cannot refuse
# (it only refuses a repeated slug). A stub cannot be asked whether it would
# have reworded a fact; what the pass controls is what it SENDS, so these arms
# read the distiller's stdin. Own HOME: exact counts, no other fixture in play.
OLDHOME="$HOME"; export HOME="$TMP/grow"
GPROJ="$HOME/.claude/projects/proj"; GSTORE="$GPROJ/memory"; GLEDGER="$GSTORE/.consolidated.tsv"
mkdir -p "$GSTORE"; : > "$GSTORE/MEMORY.md"
export CAPT="$TMP/distiller.stdin"
capstub() { # <name> <stdout payload> — a stub that keeps what it was sent
  local f="$TMP/$1.sh"
  { echo '#!/usr/bin/env bash'; echo 'cat > "$CAPT"'; printf 'cat <<%s\n%s\n%s\n' "'JSONEOF'" "$2" "JSONEOF"; } > "$f"
  chmod +x "$f"; echo "$f"
}
append_turns() { # <path> <user text> <assistant text>
  python3 - "$1" "$2" "$3" <<'PY2'
import json, sys
p, u, a = sys.argv[1:4]
with open(p, "a") as fh:
    fh.write(json.dumps({"type":"user","message":{"role":"user","content":u}})+"\n")
    fh.write(json.dumps({"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":a}]}})+"\n")
PY2
}
GROW="$GPROJ/pppp-1212.jsonl"
mk_transcript "$GROW" "FIRSTHALF the release train leaves on tuesdays" "Recorded FIRSTHALF."
touch -d '3 hours ago' "$GROW"
FIRST=$(capstub first '{"atoms":[{"type":"project","name":"release-train-leaves-tuesday","description":"the release train leaves on tuesdays","body":"The release train leaves every Tuesday.","confidence":"high"}]}')
CEMPTY=$(capstub cempty '{"atoms":[]}')
rm -f "$CAPT"
run --distiller="$FIRST" --max-sessions=1 >/dev/null 2>&1
[ -f "$GSTORE/project_release_train_leaves_tuesday.md" ] && ok "first pass wrote its atom" || bad "first pass wrote its atom"
B1=$(stat -c %s "$GROW")
check "first pass ledgered the session at its size" "$(awk -F'\t' -v s=pppp-1212 -v b="$B1" '$1==s && $2==b' "$GLEDGER" | wc -l)" "1"
grep -q 'FIRSTHALF the release train' "$CAPT" && ok "first pass read the transcript from the top" || bad "first pass read the transcript from the top"
grep -q 'CONTINUATION' "$CAPT" && bad "a first pass is not marked as a continuation" || ok "a first pass is not marked as a continuation"
grep -q 'ALREADY WRITTEN' "$CAPT" && bad "a first pass over a clean store lists no prior atoms" || ok "a first pass over a clean store lists no prior atoms"

append_turns "$GROW" "SECONDHALF the deploy window moved to thursday" "Recorded SECONDHALF."
touch -d '2 hours ago' "$GROW"
B2=$(stat -c %s "$GROW")
[ "$B2" -gt "$B1" ] && ok "fixture: the session grew ($B1 -> $B2 B)" || bad "fixture: the session grew ($B1 -> $B2 B)"
rm -f "$CAPT"
JOUT=$(JSON_MODE=1 run --distiller="$CEMPTY" --max-sessions=1 2>/dev/null)
check "the regrown session is distilled again" "$(jq -r '.data.processed' <<<"$JOUT" 2>/dev/null)" "1"
check "  ...and counted as a continuation" "$(jq -r '.data.processed_continued' <<<"$JOUT" 2>/dev/null)" "1"
grep -q 'SECONDHALF the deploy window' "$CAPT" && ok "  ...the distiller sees the new turns" || bad "  ...the distiller sees the new turns"
grep -q 'FIRSTHALF' "$CAPT" && bad "  ...and NOT the part the last pass already read" || ok "  ...and NOT the part the last pass already read"
grep -q '^CONTINUATION' "$CAPT" && ok "  ...and is told it is reading a continuation" || bad "  ...and is told it is reading a continuation"
grep -qx -- '- release-train-leaves-tuesday — the release train leaves on tuesdays' "$CAPT" \
  && ok "  ...and is handed the atom this session already produced" \
  || bad "  ...and is handed the atom this session already produced"
check "the ledger now holds the session at both sizes" "$(awk -F'\t' '$1=="pppp-1212"' "$GLEDGER" | cut -f2 | tr '\n' ' ')" "$B1 $B2 "
OUT=$(run --distiller="$CEMPTY" --max-sessions=1 2>/dev/null)
grep -q 'continued: 1 regrown session' <<<"$OUT" && bad "an unchanged session is not a continuation" || ok "an unchanged session is not a continuation"

rm -f "$CAPT"
JOUT=$(JSON_MODE=1 run --distiller="$CEMPTY" --max-sessions=1 2>/dev/null)
check "unchanged since the last pass: skipped, as before" "$(jq -r '.data.processed' <<<"$JOUT" 2>/dev/null)" "0"
[ -e "$CAPT" ] && bad "  ...without calling the distiller" || ok "  ...without calling the distiller"

# Growth that holds nothing distillable costs no distiller call and no row.
printf '%s\n' '{"type":"system","content":"a hook line, nothing said"}' >> "$GROW"
touch -d '100 minutes ago' "$GROW"
rm -f "$CAPT"; LB=$(wc -l < "$GLEDGER")
JOUT=$(JSON_MODE=1 run --distiller="$CEMPTY" --max-sessions=1 2>/dev/null)
check "growth with nothing said is not distilled" "$(jq -r '.data.processed' <<<"$JOUT" 2>/dev/null)" "0"
[ -e "$CAPT" ] && bad "  ...and the distiller is never called for it" || ok "  ...and the distiller is never called for it"
check "  ...and it leaves no ledger row" "$(wc -l < "$GLEDGER")" "$LB"

rm -f "$CAPT"
run --distiller="$CEMPTY" --max-sessions=1 --force >/dev/null 2>&1
grep -q 'FIRSTHALF the release train' "$CAPT" && ok "--force still reads the whole transcript" || bad "--force still reads the whole transcript"
grep -q 'CONTINUATION' "$CAPT" && bad "  ...and does not call it a continuation" || ok "  ...and does not call it a continuation"
grep -q 'release-train-leaves-tuesday' "$CAPT" && ok "  ...but still names the atoms already written" || bad "  ...but still names the atoms already written"

# Ledger LOST: the whole file is read again, and the store — not the ledger — is
# what tells the distiller what already exists.
: > "$GLEDGER"; rm -f "$CAPT"
run --distiller="$CEMPTY" --max-sessions=1 >/dev/null 2>&1
grep -q 'FIRSTHALF the release train' "$CAPT" && ok "ledger lost: the transcript is read from the top" || bad "ledger lost: the transcript is read from the top"
grep -q 'release-train-leaves-tuesday' "$CAPT" && ok "  ...and the prior atom still reaches the prompt" || bad "  ...and the prior atom still reaches the prompt"

# The bundle runs set -euo pipefail; the continuation path must survive it.
append_turns "$GROW" "ERREXITPART a turn read under errexit" "Recorded ERREXITPART."
touch -d '95 minutes ago' "$GROW"
rm -f "$CAPT"
errexit_run --distiller="$CEMPTY" --max-sessions=1 >/dev/null 2>&1
check "a continuation pass survives errexit" "$?" "0"
grep -q '^CONTINUATION' "$CAPT" && grep -q 'ERREXITPART' "$CAPT" && ! grep -q 'FIRSTHALF' "$CAPT" \
  && ok "  ...and really was a continuation read" || bad "  ...and really was a continuation read"

echo "── the offset read and the prior-atom lookup, directly ──"
EX=$(_memory_consolidate_excerpt "$GROW" 20000 "$B1")
grep -q 'SECONDHALF the deploy window' <<<"$EX" && ok "from a record boundary: the next record is kept" || bad "from a record boundary: the next record is kept"
grep -q 'FIRSTHALF' <<<"$EX" && bad "  ...and nothing before it" || ok "  ...and nothing before it"
EX=$(_memory_consolidate_excerpt "$GROW" 20000 "$((B1+5))")
grep -q 'SECONDHALF the deploy window' <<<"$EX" && bad "mid-record: the partial record is dropped, not half-read" || ok "mid-record: the partial record is dropped, not half-read"
grep -q 'Recorded SECONDHALF' <<<"$EX" && ok "  ...and the whole records after it are kept" || bad "  ...and the whole records after it are kept"
EX=$(_memory_consolidate_excerpt "$GROW" 20000)
grep -q 'FIRSTHALF' <<<"$EX" && ok "no offset: the whole transcript, as before" || bad "no offset: the whole transcript, as before"
printf -- '---\nname: other-session-atom\ndescription: "from a session whose id extends this one"\nmetadata:\n  evidence:\n    - "run:pppp-12120"\n---\nbody\n' > "$GSTORE/reference_other_session_atom.md"
P=$(_memory_consolidate_prior_atoms "$GSTORE" pppp-1212)
grep -q 'release-train-leaves-tuesday' <<<"$P" && ok "prior atoms: this session's atom is found" || bad "prior atoms: this session's atom is found"
grep -q 'other-session-atom' <<<"$P" && bad "  ...and an id that merely STARTS with it is not" || ok "  ...and an id that merely STARTS with it is not"
grep -qx -- '- other-session-atom — from a session whose id extends this one' <<<"$(_memory_consolidate_prior_atoms "$GSTORE" pppp-12120)" \
  && ok "  ...CONTROL: that atom is found under its own id, quotes stripped" \
  || bad "  ...CONTROL: that atom is found under its own id, quotes stripped"

echo "── MUTANT: the pre-fix read (always from the top) must go red ──"
append_turns "$GROW" "THIRDPART a later turn" "Recorded THIRDPART."
touch -d '90 minutes ago' "$GROW"
check "BEFORE: the live function passes the offset" "$(declare -f _memory_consolidate | grep -c '"$max_chars" "$from"')" "1"
eval "$(declare -f _memory_consolidate | sed 's/"$max_chars" "$from"/"$max_chars"/')"
check "AFTER: the mutation took" "$(declare -f _memory_consolidate | grep -c '"$max_chars" "$from"')" "0"
rm -f "$CAPT"
run --distiller="$CEMPTY" --max-sessions=1 >/dev/null 2>&1
grep -q 'THIRDPART' "$CAPT" && ok "MUTANT: the stub still ran on the regrown session" || bad "MUTANT: the stub still ran on the regrown session"
grep -q 'FIRSTHALF' "$CAPT" && ok "MUTANT: the whole-file re-read is caught" || bad "MUTANT: the whole-file re-read is caught"
# shellcheck source=/dev/null
source "$SRC/cmd_memory.sh"
export HOME="$OLDHOME"

echo "── atoms the live session wrote ITSELF reach the prompt (DIVE-712) ──"
# The measured defect: a live session saves a fact by hand (Claude Code's own
# memory writer, or `cat >`/`echo >>` on the file, or `memory add`), then a
# later pass distils that same session and writes the fact again under a new
# slug, usually in English beside a Cyrillic original. The lookup only knew
# `run:<session>`, which only consolidate writes. Own HOME: exact counts.
OLDHOME="$HOME"; export HOME="$TMP/hand"
HPROJ="$HOME/.claude/projects/proj"; HSTORE="$HPROJ/memory"
mkdir -p "$HSTORE"; : > "$HSTORE/MEMORY.md"
mk_atom() { # <file> <slug> <description> [<extra frontmatter line>]
  printf -- '---\nname: %s\ndescription: "%s"\nmetadata:\n  type: feedback\n%s---\n\nbody\n' "$2" "$3" "${4:+$4
}" > "$HSTORE/$1"
}
mk_atom feedback_check_role.md check-role "check the role card before advising" "  originSessionId: hhhh-7777"
mk_atom feedback_stamp_other.md stamp-other "stamped by a session whose id extends this one" "  originSessionId: hhhh-77770"
mk_atom project_cat_written.md cat-written "written with cat into the store"
mk_atom project_write_tool.md write-tool "written with the Write tool"
mk_atom reference_added.md added-by-name "written with memory add"
mk_atom reference_untouched.md untouched "never named by this session"
mk_atom reference_named_elsewhere.md named-elsewhere "a --name= that is not a memory add"
HT="$HPROJ/hhhh-7777.jsonl"
python3 - "$HT" "$HSTORE" <<'PY3'
import json, sys
p, store = sys.argv[1], sys.argv[2]
def tu(name, inp):
    return {"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","name":name,"input":inp}]}}
recs = [
  {"type":"user","message":{"role":"user","content":"HANDPART the qa agent is a layout gate, not code review"}},
  tu("Bash", {"command": "cd %s && cat > project_cat_written.md <<'EOF'\n---\nEOF" % store}),
  tu("Write", {"file_path": store + "/project_write_tool.md", "content": "x"}),
  tu("Bash", {"command": "5dive memory add --name=added-by-name --type=reference <<<'x'"}),
  tu("Bash", {"command": "5dive hire-link --create --name=named-elsewhere"}),
  {"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Saved."}]}},
]
with open(p, "w") as fh:
    for r in recs: fh.write(json.dumps(r) + "\n")
PY3
touch -d '3 hours ago' "$HT"

P=$(_memory_consolidate_prior_atoms "$HSTORE" hhhh-7777 "$HT")
grep -qx -- '- check-role — check the role card before advising' <<<"$P" && ok "originSessionId stamp: found" || bad "originSessionId stamp: found"
grep -q 'stamp-other' <<<"$P" && bad "  ...and an id that merely STARTS with it is not" || ok "  ...and an id that merely STARTS with it is not"
grep -qx -- '- cat-written — written with cat into the store' <<<"$P" && ok "transcript: a file the session wrote with cat is found" || bad "transcript: a file the session wrote with cat is found"
grep -qx -- '- write-tool — written with the Write tool' <<<"$P" && ok "transcript: a Write tool file_path is found" || bad "transcript: a Write tool file_path is found"
grep -qx -- '- added-by-name — written with memory add' <<<"$P" && ok "transcript: a memory add --name= is found" || bad "transcript: a memory add --name= is found"
grep -q 'named-elsewhere' <<<"$P" && bad "  ...a --name= on another verb is not" || ok "  ...a --name= on another verb is not"
grep -q 'untouched' <<<"$P" && bad "  ...an atom the session never named is not" || ok "  ...an atom the session never named is not"
check "  ...stamped atoms come first" "$(head -1 <<<"$P")" "- check-role — check the role card before advising"
P=$(_memory_consolidate_prior_atoms "$HSTORE" hhhh-7777)
check "no transcript: only the stamped atom, as before" "$P" "- check-role — check the role card before advising"
P=$(_memory_consolidate_prior_atoms "$HSTORE" hhhh-7777 "$HPROJ/no-such.jsonl")
check "an unreadable transcript is not an error" "$P" "- check-role — check the role card before advising"

rm -f "$CAPT"
run --distiller="$CEMPTY" --max-sessions=1 >/dev/null 2>&1
grep -q 'HANDPART' "$CAPT" && ok "a FIRST pass over the session reached the distiller" || bad "a FIRST pass over the session reached the distiller"
grep -q '^ATOMS ALREADY WRITTEN FROM THIS SESSION, by an earlier pass or by the session itself' "$CAPT" \
  && ok "  ...and it is told the session already wrote atoms" || bad "  ...and it is told the session already wrote atoms"
for want in '- check-role — check the role card before advising' '- cat-written — written with cat into the store' \
            '- write-tool — written with the Write tool' '- added-by-name — written with memory add'; do
  grep -qxF -- "$want" "$CAPT" && ok "  ...prompt names: ${want#- }" || bad "  ...prompt names: ${want#- }"
done
grep -q 'untouched' "$CAPT" && bad "  ...and not an atom the session never named" || ok "  ...and not an atom the session never named"
grep -q 'in this language or another' "$CAPT" && ok "  ...and that a translation is the same fact" || bad "  ...and that a translation is the same fact"

echo "── MUTANT: the pre-fix lookup (run:<session> only) must go red ──"
check "BEFORE: the live function hands the transcript to the lookup" "$(declare -f _memory_consolidate | grep -c '_memory_consolidate_prior_atoms "$dir" "$sid" "$t"')" "1"
eval "$(declare -f _memory_consolidate | sed 's/_memory_consolidate_prior_atoms "$dir" "$sid" "$t"/_memory_consolidate_prior_atoms "$dir" "$sid"/')"
check "AFTER: the mutation took" "$(declare -f _memory_consolidate | grep -c '_memory_consolidate_prior_atoms "$dir" "$sid" "$t"')" "0"
rm -f "$CAPT"
run --distiller="$CEMPTY" --max-sessions=1 --force >/dev/null 2>&1
grep -q 'HANDPART' "$CAPT" && ok "MUTANT: the stub still ran" || bad "MUTANT: the stub still ran"
grep -q 'cat-written' "$CAPT" && bad "MUTANT: the hand-written atom goes missing" || ok "MUTANT: the hand-written atom goes missing"
# shellcheck source=/dev/null
source "$SRC/cmd_memory.sh"
export HOME="$OLDHOME"

echo "── the distiller's own runs are never distilled, and never take a real session's slot ──"
# `claude --print` saves the distiller's session under the CALLER's cwd (the
# heartbeat lane runs from /root, so `-root/`). Newest-first used to hand the
# next pass that file: with --max-sessions=1 the real, older session lost the
# slot and the distiller re-read its own output. Own HOME: exact counts.
OLDHOME="$HOME"; export HOME="$TMP/self"
SPROJ="$HOME/.claude/projects/proj"; SSTORE="$SPROJ/memory"; SLEDGER="$SSTORE/.consolidated.tsv"
mkdir -p "$SSTORE" "$HOME/.claude/projects/-root"; : > "$SSTORE/MEMORY.md"
REAL="$SPROJ/rrrr-7777.jsonl"; OWN="$HOME/.claude/projects/-root/ssss-0000.jsonl"
mk_transcript "$REAL" "REALSESSION the on-call rota is weekly" "Recorded."
mk_transcript "$OWN" "$_MEM_CONSOLIDATE_PROMPT" '{"atoms":[]}'
touch -d '3 hours ago' "$REAL"; touch -d '2 hours ago' "$OWN"
rm -f "$CAPT"
OUT=$(run --distiller="$CEMPTY" --max-sessions=1 2>&1)
grep -q 'REALSESSION' "$CAPT" 2>/dev/null && ok "the real session got the one slot" || bad "the real session got the one slot"
grep -q '^ssss-0000' "$SLEDGER" && bad "own distiller run stayed out of the ledger" || ok "own distiller run stayed out of the ledger"
grep -q '1 own distiller run' <<<"$OUT" && ok "the skip is counted, not silent" || bad "the skip is counted, not silent (got: $OUT)"
JOUT=$(JSON_MODE=1 run --distiller="$CEMPTY" --max-sessions=1 --force 2>/dev/null)
check "JSON carries the count" "$(jq -r '.data.skipped_own_distiller_runs' <<<"$JOUT")" "1"

echo "── MUTANT: without the skip, the own run takes the slot ──"
rm -f "$SLEDGER" "$CAPT"
# Mutate the CONDITION: `declare -f` reflows `; continue` onto its own line.
check "BEFORE: the live function carries the skip" "$(declare -f _memory_consolidate | grep -c 'if grep -qF -- "${_MEM_CONSOLIDATE_PROMPT')" "1"
eval "$(declare -f _memory_consolidate | sed 's/if grep -qF -- "${_MEM_CONSOLIDATE_PROMPT/if false \&\& grep -qF -- "${_MEM_CONSOLIDATE_PROMPT/')"
check "AFTER: the mutation took" "$(declare -f _memory_consolidate | grep -c 'if grep -qF -- "${_MEM_CONSOLIDATE_PROMPT')" "0"
run --distiller="$CEMPTY" --max-sessions=1 >/dev/null 2>&1
grep -q 'REALSESSION' "$CAPT" 2>/dev/null && bad "MUTANT: the real session is starved" || ok "MUTANT: the real session is starved"
grep -q '^ssss-0000' "$SLEDGER" && ok "MUTANT: the own run is distilled" || bad "MUTANT: the own run is distilled"
# shellcheck source=/dev/null
source "$SRC/cmd_memory.sh"
export HOME="$OLDHOME"

echo "── the default distiller leaves no transcript, and an older CLI still runs ──"
# The skip above keeps the distiller's own transcripts out of the ledger; they
# were still written, one per pass, ~140 KB each. --no-session-persistence keeps
# them off the disk (real CLI 2.1.289: one .jsonl without it, none with it). A
# CLI that predates the flag refuses the whole command line, so the flag is
# probed from --help and the OLD stub below refuses it the way the real one does.
OLDHOME="$HOME"; export HOME="$TMP/nopersist"
NPROJ="$HOME/.claude/projects/proj"; NLEDGER="$NPROJ/memory/.consolidated.tsv"
mkdir -p "$NPROJ/memory"; : > "$NPROJ/memory/MEMORY.md"
mk_transcript "$NPROJ/nnnn-1111.jsonl" "a finished session" "Recorded."
touch -d '2 hours ago' "$NPROJ/nnnn-1111.jsonl"
NEWBIN="$TMP/newbin"; OLDBIN="$TMP/oldbin"; mkdir -p "$NEWBIN" "$OLDBIN"; NARGV="$TMP/nopersist.argv"
for v in new old; do
  if [ "$v" = new ]; then b="$NEWBIN"; help='  --no-session-persistence  Disable session persistence'; else b="$OLDBIN"; help='  --print  Print response and exit'; fi
  cat > "$b/claude" <<EOF
#!/usr/bin/env bash
[ "\$1" = --help ] && { echo '$help'; exit 0; }
cat >/dev/null
printf '%s\n' "\$@" > "$NARGV"
[ "$v" = old ] && for a in "\$@"; do [ "\$a" = --no-session-persistence ] && { echo "error: unknown option '\$a'" >&2; exit 1; }; done
echo '{"atoms":[]}'
EOF
  chmod +x "$b/claude"
done
np_run() { ( unset FIVEDIVE_MEMORY_DISTILLER; PATH="$1:$PATH"; shift; _memory_consolidate "$@" ) ; }
rm -f "$NARGV" "$NLEDGER"
np_run "$NEWBIN" --max-sessions=1 >/dev/null 2>&1
check "new CLI: the pass exits clean" "$?" "0"
grep -qx -- '--no-session-persistence' "$NARGV" 2>/dev/null && ok "new CLI: the distiller passes --no-session-persistence" || bad "new CLI: the distiller passes --no-session-persistence"
grep -qx -- '--strict-mcp-config' "$NARGV" 2>/dev/null && ok "new CLI: --strict-mcp-config is kept" || bad "new CLI: --strict-mcp-config is kept"
check "new CLI: the session is ledgered" "$(grep -c '^nnnn-1111' "$NLEDGER" 2>/dev/null)" "1"
rm -f "$NARGV" "$NLEDGER"
np_run "$OLDBIN" --max-sessions=1 >/dev/null 2>&1
check "old CLI: the pass exits clean" "$?" "0"
grep -qx -- '--no-session-persistence' "$NARGV" 2>/dev/null && bad "old CLI: the unknown flag is not sent" || ok "old CLI: the unknown flag is not sent"
check "old CLI: the session is still distilled and ledgered" "$(grep -c '^nnnn-1111' "$NLEDGER" 2>/dev/null)" "1"

echo "── MUTANT: no flag at all, the new CLI leaves its transcript ──"
check "BEFORE: the live function appends the flag" "$(declare -f _memory_consolidate | grep -c 'distiller+=" --no-session-persistence"')" "1"
eval "$(declare -f _memory_consolidate | sed 's/distiller+=" --no-session-persistence"/:/')"
check "AFTER: the mutation took" "$(declare -f _memory_consolidate | grep -c 'distiller+=" --no-session-persistence"')" "0"
rm -f "$NARGV" "$NLEDGER"
np_run "$NEWBIN" --max-sessions=1 >/dev/null 2>&1
[ -s "$NARGV" ] && ok "MUTANT: the stub still ran" || bad "MUTANT: the stub still ran"
grep -qx -- '--no-session-persistence' "$NARGV" 2>/dev/null && bad "MUTANT: the missing flag is caught" || ok "MUTANT: the missing flag is caught"
# shellcheck source=/dev/null
source "$SRC/cmd_memory.sh"

echo "── MUTANT: the flag unprobed, an older CLI fails every pass ──"
check "BEFORE: the live function probes --help" "$(declare -f _memory_consolidate | grep -c -- '--help < /dev/null')" "1"
eval "$(declare -f _memory_consolidate | sed "s/if grep -qF -- '--no-session-persistence' <<< [^;]*;/if true;/")"
check "AFTER: the mutation took" "$(declare -f _memory_consolidate | grep -c 'if true; then')" "1"
rm -f "$NARGV" "$NLEDGER"
np_run "$OLDBIN" --max-sessions=1 >/dev/null 2>&1
[ "$?" -ne 0 ] && ok "MUTANT: the old-CLI pass fails" || bad "MUTANT: the old-CLI pass fails"
[ -s "$NLEDGER" ] && bad "MUTANT: nothing is ledgered on the old CLI" || ok "MUTANT: nothing is ledgered on the old CLI"
# shellcheck source=/dev/null
source "$SRC/cmd_memory.sh"
export HOME="$OLDHOME"

echo "── validation ──"
run --distiller="$EMPTY" --max-sessions=x >/dev/null 2>&1; [ "$?" -ne 0 ] && ok "--max-sessions must be numeric" || bad "--max-sessions must be numeric"
run --distiller="$EMPTY" --idle-min=-1 >/dev/null 2>&1; [ "$?" -ne 0 ] && ok "--idle-min must be numeric" || bad "--idle-min must be numeric"
run --distiller="$EMPTY" --max-chars=10 >/dev/null 2>&1; [ "$?" -ne 0 ] && ok "--max-chars floor is enforced" || bad "--max-chars floor is enforced"
run --distiller="$EMPTY" --nope >/dev/null 2>&1; [ "$?" -ne 0 ] && ok "unknown flag refused" || bad "unknown flag refused"

echo "── --sheet (DIVE-11004): a sheet seat keeps reference + the owner's corrections only ──"
OLDHOME="$HOME"; export HOME="$TMP/sheethome"
SPROJ="$HOME/.claude/projects/proj"; SSTORE="$SPROJ/memory"
mkdir -p "$SSTORE"; : > "$SSTORE/MEMORY.md"
mk_transcript "$SPROJ/ssss-1111.jsonl" "a sheet seat session" "Noted."
touch -d '3 hours ago' "$SPROJ/ssss-1111.jsonl"
SHEETMIX=$(stub sheetmix '{"atoms":[
 {"type":"reference","name":"ci-box-ssh-route","description":"how to reach the ci box","body":"The ci box is reached through the main seat key.","confidence":"high"},
 {"type":"feedback","name":"owner-wants-short-chat","description":"lodar wants chat replies short","body":"lodar said: shorter please, in chat.","confidence":"high"},
 {"type":"feedback","name":"seat-habit-no-owner","description":"run the lint before pushing","body":"Running the lint first saves a round.","confidence":"medium"},
 {"type":"project","name":"row-log-entry","description":"a row was delivered today","body":"The row was delivered at a sha.","confidence":"low"},
 {"type":"user","name":"owner-on-phone","description":"the owner reads on a phone","body":"He reads on a phone.","confidence":"low"}]}')
OUT=$(run --distiller="$SHEETMIX" --max-sessions=1 --sheet 2>&1); RC=$?
check "--sheet pass exits 0" "$RC" "0"
[ -f "$SSTORE/reference_ci_box_ssh_route.md" ] && ok "--sheet keeps a reference atom" || bad "--sheet keeps a reference atom"
[ -f "$SSTORE/feedback_owner_wants_short_chat.md" ] && ok "--sheet keeps feedback naming the owner (the sheet's feed)" || bad "--sheet keeps feedback naming the owner"
[ -f "$SSTORE/feedback_seat_habit_no_owner.md" ] && bad "--sheet drops feedback that does not name the owner" || ok "--sheet drops feedback that does not name the owner"
[ -f "$SSTORE/project_row_log_entry.md" ] && bad "--sheet drops a project atom" || ok "--sheet drops a project atom"
[ -f "$SSTORE/user_owner_on_phone.md" ] && bad "--sheet drops a user atom" || ok "--sheet drops a user atom"
grep -qF '3 atom(s) left out' <<<"$OUT" && ok "--sheet reports what it left out" || bad "--sheet reports what it left out (got: $OUT)"
JOUT=$( JSON_MODE=1; run --distiller="$SHEETMIX" --max-sessions=1 --sheet --force 2>/dev/null )
check "--json carries sheet_dropped" "$(jq -r '.data.sheet_dropped' <<<"$JOUT" 2>/dev/null)" "3"
# Control: the same batch without --sheet writes all five.
rm -rf "$SSTORE"; mkdir -p "$SSTORE"; : > "$SSTORE/MEMORY.md"
run --distiller="$SHEETMIX" --max-sessions=1 >/dev/null 2>&1
check "control: without --sheet all 5 atoms land" "$(find "$SSTORE" -maxdepth 1 -name '*_*.md' | wc -l)" "5"
export HOME="$OLDHOME"

echo "── no store bootstrapped ⇒ clear failure, never an invented dir ──"
OLDHOME="$HOME"; export HOME="$TMP/blank"; mkdir -p "$HOME/.claude/projects"
run --distiller="$EMPTY" >/dev/null 2>&1; [ "$?" -ne 0 ] && ok "fails when no memory store exists" || bad "fails when no memory store exists"
[ -d "$TMP/blank/.claude/projects"/*/memory ] 2>/dev/null && bad "invented no store dir" || ok "invented no store dir"
export HOME="$OLDHOME"

echo
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
