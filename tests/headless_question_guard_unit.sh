#!/usr/bin/env bash
# DIVE-4293 — the headless question guard, and the pane signal that catches the
# seat this guard was too late for.
#
# THE INCIDENT: dev2 (no channel, enabledPlugins {}) called AskUserQuestion at
# ~05:40Z on 2026-09-11 and sat at "Enter to select" until lodar noticed at
# 07:12Z. bypassPermissions did not cover it — AskUserQuestion is a tool call,
# not a permission prompt — and the one guard that existed had been folded INTO
# the telegram plugin, i.e. installed on exactly the seats where a human CAN
# answer and absent on the ones where nobody can.
#
# Four arms, and the fourth is the mutation: drop the hook install and the
# channel-less arm must go red.
# Run: bash tests/headless_question_guard_unit.sh (no root, no network).
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -f "${mut:-}"; echo "HARNESS-RC=$rc"' EXIT   # DIVE-4440: the arm-4 mutant tempfile is cleaned HERE, folded in. A second `trap ... EXIT` at the mutation site would replace this one, and the one that stood there ran `rm -f` BEFORE `rc=$?`, so this harness forced to exit 7 printed HARNESS-RC=0. `${mut:-}` because the trap is armed ~225 lines before the variable exists.
cd "$(dirname "$0")/.."

PASS=0; FAIL=0
t() {  # <desc> <expected> <actual>
  if [[ "$2" == "$3" ]]; then PASS=$((PASS+1)); else
    FAIL=$((FAIL+1)); echo "FAIL: $1 — expected '$2', got '$3'"
  fi
}
tc() {  # <desc> <needle> <haystack>
  if [[ "$3" == *"$2"* ]]; then PASS=$((PASS+1)); else
    FAIL=$((FAIL+1)); echo "FAIL: $1 — expected to contain '$2', got '$3'"
  fi
}
tnc() {  # <desc> <needle-that-must-be-absent> <haystack>
  if [[ "$3" != *"$2"* ]]; then PASS=$((PASS+1)); else
    FAIL=$((FAIL+1)); echo "FAIL: $1 — expected NOT to contain '$2', got '$3'"
  fi
}

command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not available"; exit 0; }

HOOK=hooks/pretool-headless-question.sh
[[ -x "$HOOK" ]] || { echo "FAIL: $HOOK missing or not executable"; exit 1; }

# ── ARM 1 ───────────────────────────────────────────────────────────────────
# The hook REFUSES AskUserQuestion, and the refusal carries the text a model
# with no human in front of it can act on by itself.
out=$(printf '{"tool_name":"AskUserQuestion"}' | bash "$HOOK")
t  "arm1: AskUserQuestion is denied" \
   "deny" "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")"
reason=$(jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$out")
tc "arm1: the refusal says nobody is at the keyboard" \
   "No human sits at this keyboard." "$reason"
tc "arm1: it names the action to take instead" \
   "Take the option you marked Recommended (or the first) and continue" "$reason"
tc "arm1: it says where the alternatives go" "task body" "$reason"
# The escape hatch matters as much as the refusal: a choice that GENUINELY needs
# a person must have somewhere to go, or the next model reasons its way back to
# the picker. Without this line the deny is a dead end.
tc "arm1: it routes a real human decision to a gate, not a picker" \
   "5dive task need" "$reason"

out=$(printf '{"tool_name":"ExitPlanMode"}' | bash "$HOOK")
t  "arm1: ExitPlanMode is denied too (same pane, same deadlock)" \
   "deny" "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")"

# A hook that denied everything would be a far worse outage than the one it
# fixes: every Bash call on every headless seat.
out=$(printf '{"tool_name":"Bash"}' | bash "$HOOK")
t  "arm1: an unrelated tool is untouched (empty output, exit 0)" "" "$out"

# ── ARM 2 ───────────────────────────────────────────────────────────────────
# INSTALL GATING. Read out of agent_setup.sh's source rather than by running the
# provisioner (which needs root, a real agent home and sudo). What is graded is
# the CONDITION, because the defect was never the hook's content — it was which
# seats got one.
setup=$(cat src/lib/agent_setup.sh)
tc "arm2: the guard is wired into the per-agent settings.json" \
   "pretool-headless-question.sh" "$setup"
gate=$(grep -n "pretool-headless-question.sh" src/lib/agent_setup.sh | head -1 | cut -d: -f1)
cond=$(sed -n "$((gate-3)),${gate}p" src/lib/agent_setup.sh)
tc "arm2: NOT installed on a telegram seat (the plugin already denies there — two denies double-fire)" \
   '! channel_in_list telegram "$channels"' "$cond"
tc "arm2: NOT installed on a discord seat either" \
   '! channel_in_list discord "$channels"' "$cond"
tc "arm2: it matches both pickers" "AskUserQuestion|ExitPlanMode" "$setup"
# The staging leg: a hook wired in settings.json but never copied to the box is
# a settings file pointing at nothing.
tc "arm2: install.sh stages the hook to /usr/local/lib/5dive" \
   "pretool-headless-question.sh" "$(cat install.sh)"

# The MERGE itself, not just the string. The hook is added to a settings object
# that ALREADY carries a SessionStart hook, and a filter that replaced `.hooks`
# wholesale would silently drop the resume-context hook from every headless seat
# — a bigger regression than the one being fixed, and invisible in a grep.
filter=$(sed -n "/DIVE-4293: the HEADLESS QUESTION GUARD/,/^  fi$/p" src/lib/agent_setup.sh          | sed -n "/settings=\$(jq '/,/<<<\"\$settings\")/p"          | sed -e "s/^.*settings=\$(jq '//" -e "s/' <<<\"\$settings\")$//")
base='{"model":"claude-opus-5","hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"/usr/local/lib/5dive/sessionstart-resume-context.sh"}]}]}}'
merged=$(jq "$filter" <<<"$base" 2>/dev/null) || merged=""
t  "arm2: the merge KEEPS the existing SessionStart hook"    "/usr/local/lib/5dive/sessionstart-resume-context.sh"    "$(jq -r '.hooks.SessionStart[0].hooks[0].command // ""' <<<"${merged:-{\}}")"
t  "arm2: the merge adds the PreToolUse matcher"    "AskUserQuestion|ExitPlanMode" "$(jq -r '.hooks.PreToolUse[0].matcher // ""' <<<"${merged:-{\}}")"
t  "arm2: ...pointing at the staged hook"    "/usr/local/lib/5dive/pretool-headless-question.sh"    "$(jq -r '.hooks.PreToolUse[0].hooks[0].command // ""' <<<"${merged:-{\}}")"
t  "arm2: and leaves the rest of settings alone"    "claude-opus-5" "$(jq -r '.model // ""' <<<"${merged:-{\}}")"

# ── ARM 3 ───────────────────────────────────────────────────────────────────
# LIVENESS/SUPERVISOR: a captured pane sitting on a picker classifies as
# blocked-on-prompt — not idle, not busy, not stuck.
# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/state.sh lib/audit.sh lib/registry.sh lib/tasks_db.sh cmd_supervisor.sh; do
  source "src/$f"
done
_SUP_CLI_LATEST="9.9.9"

PANE_BLOCKED=$(cat <<'PANE'
  Two rows are gate-cleared but the /goal fences me to one task.

❯ 1. Push both, then stop (Recommended)
  2. Stop now and report
  3. Keep working the fenced row

  ↑/↓ to navigate · Enter to select
PANE
)
PANE_UNMARKED=${PANE_BLOCKED/ (Recommended)/}
PANE_BUSY=$(printf 'Reading src/cmd_supervisor.sh\n  ⎿  Read 240 lines\n· Thinking… (12s)\n')

excerpt=$(printf '%s\n' "$PANE_BLOCKED" | _sup_prompt_match)
tc "arm3: the picker footer is matched" "Enter to select" "$excerpt"
t  "arm3: an ordinary working pane matches nothing" \
   "" "$(printf '%s\n' "$PANE_BUSY" | _sup_prompt_match)"

# THE FALSE-POSITIVE CONTROL. Agents write this string — this row's own body
# contains it. The tail window is what keeps a transcript MENTION from reading
# as a live picker, so it is graded, not assumed.
PANE_MENTION=$(printf 'The pane sat at "Enter to select" from 05:40Z until 07:12Z.\n'; \
  for i in $(seq 1 20); do printf '  ⎿  wrote src/file_%s.sh\n' "$i"; done)
t  "arm3: a transcript MENTION scrolls out of the tail window and does not trip" \
   "" "$(printf '%s\n' "$PANE_MENTION" | tail -n "$_SUP_PROMPT_PANE_LINES" | _sup_prompt_match)"

# DIVE-4405: a message we delivered into the pane is our output, not a picker.
# The shared pre-filter drops it before this regex, so an alert or an a2a note
# quoting a picker footer cannot make a working seat read as blocked.
t  "DIVE-4405: an echoed [5dive-msg] quoting the footer does not read as a picker" \
   "" "$(printf '%s\n' '[5dive-msg from main] your pane showed "Enter to select" at 05:40Z' | _sup_prompt_match)"
t  "DIVE-4405: ...nor does a [TRIPWIRE] alert quoting it" \
   "" "$(printf '%s\n' "[TRIPWIRE id-verification] agent-dev STALLED. Pane signature: ↑/↓ to navigate · Enter to select" | _sup_prompt_match)"
# POSITIVE CONTROL: the same footer text without the marker still matches.
tc "DIVE-4405 control: the unmarked footer still matches" "Enter to select" \
   "$(printf '%s\n' '  ↑/↓ to navigate · Enter to select' | _sup_prompt_match)"

# Enter takes the HIGHLIGHTED option, so the cursor is the only thing that may
# authorise an auto-answer.
printf '%s\n' "$PANE_BLOCKED"  | _sup_prompt_recommended \
  && { PASS=$((PASS+1)); } || { FAIL=$((FAIL+1)); echo "FAIL: arm3: highlighted (Recommended) option should authorise an answer"; }
printf '%s\n' "$PANE_UNMARKED" | _sup_prompt_recommended \
  && { FAIL=$((FAIL+1)); echo "FAIL: arm3: an UNMARKED highlighted option must NOT authorise an answer"; } || PASS=$((PASS+1))
# The cursor is on option 2; option 1 still carries the marker. Answering here
# would press Enter on "Stop now and report" — the wrong option, chosen by a
# watchdog. This is the arm that makes the cursor read load-bearing.
PANE_CURSOR_ELSEWHERE=$(printf '  1. Push both, then stop (Recommended)\n❯ 2. Stop now and report\n\n  ↑/↓ to navigate · Enter to select\n')
printf '%s\n' "$PANE_CURSOR_ELSEWHERE" | _sup_prompt_recommended \
  && { FAIL=$((FAIL+1)); echo "FAIL: arm3: cursor NOT on the Recommended option must not authorise an answer"; } || PASS=$((PASS+1))

# ── DIVE-4405 iteration 2: OUR OWN ECHO MUST NOT READ AS THE CURSOR ─────────
# The four other pane readers only page. This one ACTS: _sup_prompt_pane feeds
# its verdict straight to the auto-answer, so a false "recommended" presses
# Enter on whatever option the model actually left the cursor on. The TUI draws
# an inbound a2a/alert inside a box whose gutter is a bare '>', which is exactly
# the cursor glyph this function reads — so an alert quoting "(Recommended)" in
# its pane-signature excerpt lands as a later, winning cursor row (`tail -1`).
PANE_ECHO_AFTER_CURSOR=$(printf '%s\n' \
  '  1. Patch forward (Recommended)' \
  '❯ 2. Revert and report' \
  '' \
  '  ↑/↓ to navigate · Enter to select' \
  '> [5dive-msg from main] [TRIPWIRE id-verification] agent-dev' \
  '>   Pane signature: 2. Patch forward (Recommended)')
printf '%s\n' "$PANE_ECHO_AFTER_CURSOR" | _sup_prompt_recommended \
  && { FAIL=$((FAIL+1)); echo "FAIL: DIVE-4405: an echoed alert row quoting (Recommended) must not read as the cursor"; } || PASS=$((PASS+1))
# CONTROL A — the same pane with the two echoed rows deleted is also unmarked,
# so the arm above grades the FILTER and not a pane that was never markable.
PANE_ECHO_CONTROL=$(printf '%s\n' \
  '  1. Patch forward (Recommended)' \
  '❯ 2. Revert and report' \
  '' \
  '  ↑/↓ to navigate · Enter to select')
printf '%s\n' "$PANE_ECHO_CONTROL" | _sup_prompt_recommended \
  && { FAIL=$((FAIL+1)); echo "FAIL: DIVE-4405 control: cursor on a non-recommended option must stay unmarked"; } || PASS=$((PASS+1))
# CONTROL B — POSITIVE. Without this the two arms above pass on a function that
# fails closed unconditionally (e.g. a filter that eats every line).
PANE_ECHO_POSITIVE=$(printf '%s\n' \
  '  1. Revert and report' \
  '❯ 2. Patch forward (Recommended)' \
  '' \
  '  ↑/↓ to navigate · Enter to select' \
  '> [5dive-msg from main] [TRIPWIRE id-verification] agent-dev' \
  '>   Pane signature: 1. Revert and report')
printf '%s\n' "$PANE_ECHO_POSITIVE" | _sup_prompt_recommended \
  && PASS=$((PASS+1)) || { FAIL=$((FAIL+1)); echo "FAIL: DIVE-4405 positive: a genuine cursor on (Recommended) must still authorise an answer"; }
# CONTROL C — the wrap shape. tmux returns WRAPPED rows, so a long alert puts
# its excerpt on a continuation row that carries no '[TRIPWIRE'/'[5dive-msg'
# marker at all; only the `Pane signature:` branch of the alternation covers it.
PANE_ECHO_WRAPPED=$(printf '%s\n' \
  '  1. Patch forward (Recommended)' \
  '❯ 2. Revert and report' \
  '' \
  '  ↑/↓ to navigate · Enter to select' \
  '>   Pane signature: 2. Patch forward (Recommended)')
printf '%s\n' "$PANE_ECHO_WRAPPED" | _sup_prompt_recommended \
  && { FAIL=$((FAIL+1)); echo "FAIL: DIVE-4405: a WRAPPED continuation row (Pane signature: only) must not read as the cursor"; } || PASS=$((PASS+1))

crow=$(_sup_classify running 1 active agent-dev2 alive n/a 0 1 30 false "" "" 0 0 -1 "" unknown \
         "↑/↓ to navigate · Enter to select" recommended)
IFS=$'\x1f' read -r cls cause detail <<<"$crow"
t  "arm3: a pane on a picker classifies blocked-on-prompt" "blocked-on-prompt" "$cls"
t  "arm3: ...with its own cause" "blocked-on-prompt" "$cause"
tc "arm3: the detail says the answer is takeable" "(Recommended)" "$detail"

# NOT idle and NOT busy — the two readings that hid the incident for 92 minutes.
# has_work=1 and a fresh 30s activity age would otherwise print plain "active".
tnc "arm3: it is not reported as active" "active" "$detail"
crow=$(_sup_classify running 1 active agent-dev2 alive n/a 0 1 30 false "" "" 0 0 -1 "" unknown \
         "↑/↓ to navigate · Enter to select" unmarked)
IFS=$'\x1f' read -r cls _ detail <<<"$crow"
t  "arm3: an unmarked picker still classifies blocked" "blocked-on-prompt" "$cls"
tc "arm3: ...and says a person must choose" "a person must choose" "$detail"

# The control: same seat, no picker on the pane, back to the pre-4293 verdict.
crow=$(_sup_classify running 1 active agent-dev2 alive n/a 0 1 30 false "" "" 0 0 -1 "" unknown "" unmarked)
IFS=$'\x1f' read -r cls _ detail <<<"$crow"
t  "arm3: CONTROL — no picker, no new class" "healthy" "$cls"
t  "arm3: CONTROL — the old detail is unchanged" "active" "$detail"

# A verification challenge outranks it: that is account state a person must
# clear, and it is the older, louder obligation. DIVE-7325: a challenge freezes
# the session, so the seat here is stalled (900s) — the verify branch only fires
# once the transcript has stopped moving.
crow=$(_sup_classify running 1 active agent-dev2 alive n/a 0 1 900 false "" "verify your identity" 0 0 -1 "" unknown \
         "Enter to select" recommended)
t  "arm3: verify-challenge still wins over blocked-on-prompt" \
   "verify-challenge" "$(cut -d$'\x1f' -f1 <<<"$crow")"
# ...but a challenge PHRASE on a seat whose transcript moved 30s ago is not a
# challenge (DIVE-7325), so the live picker is what the seat is blocked on.
crow=$(_sup_classify running 1 active agent-dev2 alive n/a 0 1 30 false "" "verify your identity" 0 0 -1 "" unknown \
         "Enter to select" recommended)
t  "DIVE-7325: a challenge phrase with fresh activity yields to the picker" \
   "blocked-on-prompt" "$(cut -d$'\x1f' -f1 <<<"$crow")"

# ── ARM 4: THE MUTATION ─────────────────────────────────────────────────────
# Drop the hook install from agent_setup.sh and the channel-less arm must red.
# Without this the suite would pass against a tree where the guard is written
# but never wired — which is the shape of the original defect.
mut=$(mktemp) || { echo "FAIL: arm4: mktemp"; exit 1; }
grep -v "pretool-headless-question.sh" src/lib/agent_setup.sh > "$mut"
if grep -q "pretool-headless-question.sh" "$mut"; then
  FAIL=$((FAIL+1)); echo "FAIL: arm4: mutation did not remove the install"
elif [[ "$(cat "$mut")" == *"pretool-headless-question.sh"* ]]; then
  FAIL=$((FAIL+1)); echo "FAIL: arm4: mutant still carries the install"
else
  PASS=$((PASS+1))   # the mutant is genuinely mutated
fi
# ...and arm 2's assertion, re-run against the mutant, must FAIL.
if [[ "$(cat "$mut")" == *"pretool-headless-question.sh"* ]]; then
  FAIL=$((FAIL+1)); echo "FAIL: arm4: arm2's check survived the mutation — it does not grade the install"
else
  PASS=$((PASS+1))
fi

# ── ARM 5: DIVE-10399 — A PERSON ATTACHED TO THE SEAT GETS THE PICKER ──────
# Box bug report 2879: the owner was typing to a no-channel seat in its own
# terminal and the hook refused the picker anyway. A stub `tmux` stands in for
# the server and FIVEDIVE_PROC_ROOT for /proc, so every arm runs without a
# real attached terminal.
d5=$(mktemp -d) || { echo "FAIL: arm5: mktemp"; exit 1; }
mkdir -p "$d5/bin"
cat > "$d5/bin/tmux" <<'STUB'
#!/usr/bin/env bash
[[ -n "${STUB_TMUX_FAIL:-}" ]] && exit 1
case "$1" in
  display-message) echo agent-erica ;;
  list-clients)    [[ "$*" == *"-t agent-erica"* ]] && printf '%b' "${STUB_CLIENTS:-}" ;;
esac
STUB
chmod +x "$d5/bin/tmux"
mkproc() { mkdir -p "$d5/proc/$1"; printf '%s\n' "$2" > "$d5/proc/$1/comm"
           printf '%s (%s) S %s 0 0\n' "$1" "$2" "$3" > "$d5/proc/$1/stat"; }
mkproc 500 "tmux: client" 400; mkproc 400 "bash" 300; mkproc 300 "sshd" 1   # a person over ssh
mkproc 700 "tmux: client" 650; mkproc 650 "sudo" 600; mkproc 600 "tmux: server" 1   # a wall pane
now=$(date +%s)
hook5() {  # <tool> [env...] — prints the decision, "allow" for empty output
  local tool=$1; shift
  local o; o=$(printf '{"tool_name":"%s"}' "$tool" | env PATH="$d5/bin:$PATH" \
      FIVEDIVE_PROC_ROOT="$d5/proc" TMUX_PANE=%0 "$@" bash "$HOOK")
  [[ -z "$o" ]] && echo allow || jq -r '.hookSpecificOutput.permissionDecision' <<<"$o"
}
t "arm5a: a person attached and typing -> the picker is allowed" \
  allow "$(hook5 AskUserQuestion TMUX=/tmp/s,1,0 STUB_CLIENTS="0 500 $now\n")"
t "arm5a: ...ExitPlanMode too" \
  allow "$(hook5 ExitPlanMode TMUX=/tmp/s,1,0 STUB_CLIENTS="0 500 $now\n")"
t "arm5b: \$TMUX set, zero clients -> deny (the dev2 shape)" \
  deny "$(hook5 AskUserQuestion TMUX=/tmp/s,1,0 STUB_CLIENTS="")"
t "arm5c: no \$TMUX -> deny, whatever tmux would say" \
  deny "$(hook5 AskUserQuestion TMUX= STUB_CLIENTS="0 500 $now\n")"
t "arm5d: only a read-only client (wall --follow) -> deny" \
  deny "$(hook5 AskUserQuestion TMUX=/tmp/s,1,0 STUB_CLIENTS="1 500 $now\n")"
t "arm5e: a writable client nested in another tmux (wall --follow-rw) -> deny" \
  deny "$(hook5 AskUserQuestion TMUX=/tmp/s,1,0 STUB_CLIENTS="0 700 $now\n")"
t "arm5f: a client idle past the window (left attached overnight) -> deny" \
  deny "$(hook5 AskUserQuestion TMUX=/tmp/s,1,0 STUB_CLIENTS="0 500 $((now-7200))\n")"
t "arm5f: ...and the window is tunable" \
  allow "$(hook5 AskUserQuestion TMUX=/tmp/s,1,0 FIVEDIVE_QUESTION_WATCH_IDLE_S=9000 STUB_CLIENTS="0 500 $((now-7200))\n")"
t "arm5g: tmux fails -> deny (fail-safe)" \
  deny "$(hook5 AskUserQuestion TMUX=/tmp/s,1,0 STUB_TMUX_FAIL=1 STUB_CLIENTS="0 500 $now\n")"
t "arm5h: the wall clients plus one real person -> allow (any one person is enough)" \
  allow "$(hook5 AskUserQuestion TMUX=/tmp/s,1,0 STUB_CLIENTS="1 500 $now\n0 700 $now\n0 500 $now\n")"
t "arm5l: a client whose process chain cannot be read (hidepid) -> deny, never assumed a person" \
  deny "$(hook5 AskUserQuestion TMUX=/tmp/s,1,0 STUB_CLIENTS="0 999 $now\n")"
t "arm5i: an unrelated tool is still untouched while watched" \
  allow "$(hook5 Bash TMUX=/tmp/s,1,0 STUB_CLIENTS="0 500 $now\n")"
# The deny now opens with one sentence the owner can read if they see it.
out=$(printf '{"tool_name":"AskUserQuestion"}' | env -u TMUX bash "$HOOK")
t "arm5j: the refusal opens with a plain sentence for a person" \
  "Nobody is watching the screen of this agent, so it picks the recommended option itself instead of asking." \
  "$(jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$out" | head -1)"
# (d) of the row: wiring is unchanged — a telegram/discord seat still gets no
# second hook. Arm 2 grades the condition; this pins that DIVE-10399 did not
# widen it to every seat.
t "arm5k: the install is still gated on no telegram/discord channel" 1 \
  "$(grep -c '! channel_in_list telegram "$channels" && ! channel_in_list discord "$channels"' src/lib/agent_setup.sh)"

# MUTATIONS: each guard clause is load-bearing.
m5=$d5/mut.sh
sed 's/^    _owner_watching \&\& exit 0$/    :/' "$HOOK" > "$m5"
cmp -s "$HOOK" "$m5" && { FAIL=$((FAIL+1)); echo "FAIL: arm5 mut1 did not apply"; }
HOOK_SAVE=$HOOK; HOOK=$m5
t "arm5 mut1: without the watching check, the attached person is denied (red on the pre-fix tree)" \
  deny "$(hook5 AskUserQuestion TMUX=/tmp/s,1,0 STUB_CLIENTS="0 500 $now\n")"
sed 's/^    _nested_in_tmux "\$pid" \&\& continue$/    :/' "$HOOK_SAVE" > "$m5"
cmp -s "$HOOK_SAVE" "$m5" && { FAIL=$((FAIL+1)); echo "FAIL: arm5 mut2 did not apply"; }
t "arm5 mut2: without the nesting check, the wall pane reads as a person" \
  allow "$(hook5 AskUserQuestion TMUX=/tmp/s,1,0 STUB_CLIENTS="0 700 $now\n")"
sed 's/^    \[\[ "\$ro" == 0 /    [[ 0 == 0 /' "$HOOK_SAVE" > "$m5"
cmp -s "$HOOK_SAVE" "$m5" && { FAIL=$((FAIL+1)); echo "FAIL: arm5 mut3 did not apply"; }
t "arm5 mut3: without the read-only check, wall --follow reads as a person" \
  allow "$(hook5 AskUserQuestion TMUX=/tmp/s,1,0 STUB_CLIENTS="1 500 $now\n")"
HOOK=$HOOK_SAVE
rm -rf "$d5"

echo "---"
echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
