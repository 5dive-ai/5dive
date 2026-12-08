#!/usr/bin/env bash
# TIER: core — 0.5s measured on the 5dive control plane (agent-dev seat), and it
# does not grow under load: 0.45s x3 idle, and 48 runs at 16-way concurrency on
# 4 cores with 4 spinners were green. Mostly pure string/awk grading, plus
# staged decoys (two for the environ opt-out, a zombie and the holder that keeps
# it unreaped, one live). The holder is nominally long-lived — it has to outlast
# the arm it serves — but every staged pid is killed by PID from the EXIT trap
# on every path, so nothing survives the run. No DB, no network, no `ps` of the
# real seat, and nothing it kills is not its own.
#
# DIVE-3503 — the reaper's predicate, graded on a FABRICATED process table.
#
# Why fabricated and not `ps`: the incident's processes are gone (they were
# killed by hand before this row was filed), so the live host cannot reproduce
# them, and a test that read the real table would grade whatever happened to be
# running. Every row below is a VERBATIM command line from the incident capture
# in DIVE-3503's body, or from the `ps -eo user,pid,ppid,etimes,args` sweep
# across all 18 seats that chose the predicate.
#
# The three things a green here must mean:
#   1. Both incident shapes are reaped.               (positive control)
#   2. NOTHING a seat legitimately runs long is.      (the safety claim)
#   3. The caller and its whole ancestor chain are exempt — `5dive task done`
#      runs inside one of these shells, so a reaper that missed this would kill
#      the command asking for the reap and, walking up, the runtime.
#
# Arm 0 is a PINNED-EMPTY positive control: if the selector is broken shut, the
# "nothing legitimate is reaped" arms pass vacuously and the file is worthless.
set -uo pipefail
trap 'rc=$?; rm -f "${ZF:-}"; echo "HARNESS-RC=$rc"' EXIT   # DIVE-2692: fires on every exit path (incl. SKIP/precondition-fail early-exits); folds in tempdir cleanup so the two EXIT traps don't clobber each other.

# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
# Three-state: if the helper is unreachable (a staged copy that did not carry
# tests/lib/), the log says NO TREE WAS NAMED rather than falling silent, and a
# `set -e` harness is not killed by a failed source.
# NOTE the absence of `2>/dev/null`. Redirecting the source's stderr would also
# swallow the helper's own stderr line, which IS the payload.
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2

cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1

. src/lib/reap.sh

pass=0; fail=0
ok()   { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
bad()  { fail=$((fail+1)); printf '  FAIL %s\n' "$1"; }
is()   { [[ "$2" == "$3" ]] && ok "$1" || bad "$1 — expected [$3], got [$2]"; }

# ---------------------------------------------------------------- class arms --
reapable() {   # name, cmdline
  if _reap_is_agent_shell "$2"; then ok "reapable: $1"; else bad "reapable: $1 — classified SAFE, should be reaped"; fi
}
spared() {
  if _reap_is_agent_shell "$2"; then bad "spared: $1 — classified REAPABLE, would have been killed"; else ok "spared: $1"; fi
}

echo "== class predicate: the two incident shapes =="
# dev/dev2/dev3 — the self-matching pgrep waiter, verbatim from the body.
reapable "dev pgrep-self waiter" \
  $'bash -c ... eval "until ! pgrep -f \'timeout 300 bash tests/\' >/dev/null 2>&1; do sleep 20; done; cat $O"'
# quinn — the sentinel waiter whose producer died first.
reapable "quinn sentinel waiter" \
  'bash -c until [ -f /tmp/b6geqofb0.output ] && grep -q "== done ==" /tmp/b6geqofb0.output; do sleep 10; done'
reapable "quinn two-sentinel waiter" \
  'bash -c until grep -q "== M4 ==" /tmp/bc3fnp200.output && grep -q "done" /tmp/b6geqofb0.output; do sleep 15; done'
reapable "sh -c form"   'sh -c while true; do sleep 5; done'
reapable "absolute path" '/bin/bash -c until false; do sleep 1; done'

echo "== class predicate: everything a seat legitimately runs long =="
# Verbatim shapes from the fleet-wide ps sweep (see src/lib/reap.sh header).
spared "seat unit"      'bash /usr/local/bin/5dive-agent-start community'
spared "tmux session"   '/usr/bin/tmux new-session -d -s agent-community -c /home/claude/projects/5dive/community bash --login -c unset CLAUDE_CONFIG_DIR'
spared "run loop"       "bash --login -c unset CLAUDE_CONFIG_DIR OPENAI_API_KEY; export DISABLE_UPDATES=1; RUN_CMD=/home/claude/.local/bin/claude AGENT_NAME=community source /usr/local/lib/5dive/run-loop.sh"
spared "the runtime"    '/home/claude/.local/bin/claude --dangerously-skip-permissions --channels plugin:telegram@5dive-plugins'
spared "plugin MCP"     '/usr/local/bin/bun server.ts'
spared "plugin start"   'bun run --cwd /home/agent-olivia/.claude/plugins/cache/5dive-plugins/telegram/0.5.48 --shell=bun --silent start'
spared "resume hook"    'bun /home/agent-marketing/.claude/plugins/cache/5dive-plugins/telegram/0.5.48/hooks/resume-after-reset.ts 1786856400'
spared "discord bot"    '/home/claude/projects/5dive/marketing/scripts/discord/venv/bin/python -u /home/claude/projects/5dive/marketing/scripts/discord/welcome_bot.py'
spared "node server"    '/usr/bin/node src/server.js'
spared "empty cmdline"  ''

echo "== class predicate: the named opt-out beats every reapable shape =="
# A token literally in argv. This arm is a LITERAL on purpose — it grades the
# pure string function, and a shell can really produce this command line.
spared "opt-out token in argv" \
  $'bash -c FIVEDIVE_KEEP_ALIVE=1; until ! pgrep -f \'timeout 300 bash tests/\'; do sleep 20; done'
spared "legacy spelling in argv" \
  $'bash -c 5DIVE_KEEP_ALIVE=1; until ! pgrep -f \'timeout 300 bash tests/\'; do sleep 20; done'

echo "== the opt-out, driven by REAL staged processes =="
#
# WHY THIS SECTION IS NOT LITERALS. Iteration 2 asserted
#   spared "opt-out env" 'bash -c 5DIVE_KEEP_ALIVE=1 nohup ./long-build.sh'
# — a command line the documented invocation CANNOT produce. A variable
# assignment is consumed by the shell and never lands in argv, so the arm graded
# its own fixture, stayed green, and the escape hatch was dead: quinn staged the
# documented form on this host and the reaper killed it (DIVE-3503 it.2). So
# every claim below is read off a real /proc/<pid>/cmdline and /proc/<pid>/environ.
#
# It also turned out the old spelling never ran at all — `5DIVE_KEEP_ALIVE` is
# not a valid shell identifier (leading digit) — which is graded here too.
A=""; B=""; holder=""
# NOTE: this trap REPLACES the one set at the top of the file, so everything
# this harness stages has to be ended from here — including the zombie holder
# staged below, which by design outlives the arm that consumes it. A harness
# for "your background shell outlives your task" must not leak one itself.
cleanup_staged() { local p; for p in $A $B $holder; do kill -KILL "$p" 2>/dev/null; done; }
trap 'rc=$?; cleanup_staged; rm -f "${ZF:-}"; echo "HARNESS-RC=$rc"' EXIT

# ---- staged here, graded ~45 arms below (see "Zombie arm") ------------------
# Staging a zombie is itself a wait on a producer, so it obeys this row's own
# rule, and the first cut of it broke both halves of that rule (measured flaky
# by quinn on the verifier seat: 2 reds in 16 sequential runs and 2 in 6
# concurrent, always `state=reaped-early`). Three things make it deterministic:
#
#   1. `exec sleep` — the holder becomes a process that never calls wait(), so
#      the zombie cannot be reaped out from under the poll. A bash holder that
#      merely slept longer is NOT the fix: it exits at the end of its lifetime
#      and hands the zombie to init, which reaps it instantly.
#      `exec` alone is not enough, though, and this cost a measured 1 red in 18
#      concurrent runs before it was fixed:
#   2. The child must not die while its parent is STILL BASH. Non-interactive
#      bash reaps background children in its SIGCHLD handler, so a child that
#      exits inside the window between the `&` and the `exec` is reaped by the
#      holder itself and never becomes visible. The child therefore waits for
#      the holder to BECOME the non-waiting process — /proc/<ppid>/comm flips
#      from `bash` to `sleep` at the exec — and only then exits. That is an
#      ordering, not a margin: there is no race left to lose under any load,
#      rather than one made rarer by a longer sleep.
#   3. It is staged HERE and consumed ~45 arms below, so the staging cost
#      overlaps the rest of the file. This is TIER: core — every idle second in
#      it is paid on every unrelated PR.
ZHOLD=60      # holder lifetime; >= 10x ZDEADLINE, and ended by cleanup_staged
ZDEADLINE=5   # wall-clock budget for each poll at the arm
# Bounded like everything else here: if the exec never happens the child gives
# up after ~5s rather than waiting forever, and the arm below then reports what
# it actually saw.
ZWAIT='n=0; while [ "$(cat /proc/$PPID/comm 2>/dev/null)" != sleep ] && [ $n -lt 500 ]; do n=$((n+1)); sleep 0.01; done'
ZF=$(mktemp) || ZF=""
if [[ -n "$ZF" ]]; then
  ZF="$ZF" ZWAIT="$ZWAIT" bash -c 'bash -c "$ZWAIT" & echo $! >"$ZF"; exec sleep '"$ZHOLD" & holder=$!
  disown "$holder" 2>/dev/null || true
fi

# Unique sentinel embedded in the decoy's OWN command, so the poll below can tell
# the STAGED argv (post-execve) apart from the PARENT harness argv the kernel
# shows during the fork-before-exec window. `nohup bash -c "$WEDGE"` reads back
# the parent's argv (`bash tests/reap_stale_agent_shells_unit.sh`) between fork()
# and execve() — that is NON-EMPTY, so the old "poll until non-empty" broke too
# early and graded the parent's argv, not the decoy's (DIVE-3986, main's it.2
# finding). `: <token>` is a no-op that leaves the wedge's behaviour identical
# while placing the token in the decoy's argv and nowhere in the parent's.
STAGE_TOKEN='DIVE3986_STAGED_ARGV'
WEDGE=": $STAGE_TOKEN; until [ -f /nonexistent/5dive-never ]; do sleep 1; done"
if [[ ! -r /proc/self/cmdline ]]; then
  bad "STAGING: /proc is not readable — the environ opt-out cannot be graded on this host"
else
  # A: the DOCUMENTED invocation, spelled exactly as projects-CLAUDE.md spells it.
  #    Written inline rather than through a helper: an assignment prefix on a
  #    FUNCTION call persists in the calling shell in bash, which would leak the
  #    token into B and turn the negative control green for the wrong reason.
  FIVEDIVE_KEEP_ALIVE=1 nohup bash -c "$WEDGE" >/dev/null 2>&1 &
  A=$!
  # B: the identical wedge with NO opt-out. Negative control: without it, an arm
  #    that spared everything would read exactly like a working opt-out.
  nohup bash -c "$WEDGE" >/dev/null 2>&1 &
  B=$!
  disown "$A" "$B" 2>/dev/null || true   # else the EXIT kill prints "Killed" job notices
  # Wait for the kernel to populate /proc/<pid>/cmdline for the freshly exec'd
  # decoys. Right after fork+exec the argv can read back EMPTY, and an empty
  # cmdline is "I could not read the process yet", NOT "the token is absent from
  # it" — reading it too early (a fixed sleep that lost the race) is what let
  # iteration 2's three dependent arms grade an UNSTAGED process and pass
  # vacuously (DIVE-3986). And "non-empty" is NOT enough: in the fork-before-exec
  # window the argv reads back as the PARENT harness argv (non-empty), so poll
  # until both argvs carry the decoy's sentinel and have left nohup's own
  # pre-exec image, bounded ~5s.
  # nohup has its own pre-exec argv. It already contains the sentinel but is
  # not the staged bash image, so require both the token and the final shape.
  _staged_argv() { [[ "$1" == *"$STAGE_TOKEN"* && "$1" != nohup\ * ]]; }
  A_CMD=""; B_CMD=""
  for _try in $(seq 1 50); do
    kill -0 "$A" 2>/dev/null && kill -0 "$B" 2>/dev/null || break
    A_CMD=$(tr '\0' ' ' <"/proc/$A/cmdline" 2>/dev/null); A_CMD="${A_CMD% }"
    B_CMD=$(tr '\0' ' ' <"/proc/$B/cmdline" 2>/dev/null); B_CMD="${B_CMD% }"
    _staged_argv "$A_CMD" && _staged_argv "$B_CMD" && break
    sleep 0.1
  done
  if ! kill -0 "$A" 2>/dev/null || ! kill -0 "$B" 2>/dev/null; then
    bad "STAGING: could not stage the decoys (A=$A B=$B) — the arms below cannot be graded"
  elif ! _staged_argv "$A_CMD" || ! _staged_argv "$B_CMD"; then
    bad "STAGING: staged argv never reached the decoy after ~5s (A_CMD='$A_CMD' B_CMD='$B_CMD') — /proc/<pid>/cmdline was EMPTY, still the parent harness argv (fork-before-exec), or still nohup's own pre-exec argv (DIVE-4169); refusing to grade the opt-out arms on an unstaged process (DIVE-3986)"
  else

    # The fact iteration 2's fixture got wrong, asserted directly.
    if [[ "$A_CMD" == *KEEP_ALIVE* ]]; then
      bad "the token is ABSENT from argv — fixture assumption, must hold for the rest to mean anything (got: $A_CMD)"
    else
      ok "the token is ABSENT from the opted-out process's argv (real cmdline: $A_CMD)"
    fi
    # ...so the string predicate MUST call it reapable. If it did not, the
    # environ arm below would pass for the wrong reason.
    if _reap_is_agent_shell "$A_CMD"; then
      ok "string predicate alone would REAP the opted-out process (so only environ can spare it)"
    else
      bad "string predicate spared the opted-out process on its own — the environ arm is vacuous"
    fi

    if _reap_keep_alive_env "$A"; then ok "environ opt-out SEEN on the staged opted-out pid"
    else bad "environ opt-out NOT seen on the staged opted-out pid — the documented escape is inert"; fi
    if _reap_keep_alive_env "$B"; then bad "environ opt-out claimed on the UNPROTECTED twin — it spares everything"
    else ok "NEGATIVE CONTROL: environ opt-out not claimed on the unprotected twin"; fi

    # The composition the acting reaper applies, on the real pid + real cmdline.
    if _reap_is_reapable "$A" "$A_CMD"; then
      bad "COMPOSITION: the documented opt-out would be REAPED — this is the it.2 blocker, unfixed"
    else
      ok "COMPOSITION: the documented opt-out is spared"
    fi
    if _reap_is_reapable "$B" "$B_CMD"; then
      ok "COMPOSITION: the unprotected twin is reaped"
    else
      bad "COMPOSITION: the unprotected twin was spared — the reaper selects nothing"
    fi

    # An unreadable environ must NOT read as an opt-out, or a missing /proc
    # silently disables the whole reaper while every arm still reads green.
    if _reap_keep_alive_env 999999999; then
      bad "an unreadable environ was treated as an opt-out — /proc absent would disable the reaper"
    else
      ok "an unreadable environ is NOT an opt-out"
    fi
  fi

  # The name itself, which is why the docs changed: a leading digit is not a
  # valid identifier, so the OLD invocation never started the job.
  bash -c '5DIVE_KEEP_ALIVE=1 true' >/dev/null 2>&1
  is "old spelling is not an assignment — the documented job exited 127" "$?" "127"
  bash -c 'FIVEDIVE_KEEP_ALIVE=1 true' >/dev/null 2>&1
  is "new spelling is a valid assignment prefix — the job runs" "$?" "0"
fi

# ------------------------------------------------------------- selector arms --
# Table columns: PID \t PPID \t ELAPSED_SECONDS \t COMMAND
#
#   1     init
#   100   the seat unit            (child of 1)
#   200   tmux                     (child of 1)
#   300   the run loop             (child of 200)
#   400   the claude runtime       (child of 300)
#   500   THE CALLER's shell       (child of 400)   <- `5dive task done` runs here
#   501   the caller itself        (child of 500)
#   600   a wedged waiter          (child of 400)   <- must be reaped
#   601   its spinning child       (child of 600)   <- must ride the tree
#   700   a young shell            (child of 400)   <- under the grace age
TABLE=$(printf '%s\n' \
  $'1\t0\t99999\t/sbin/init' \
  $'100\t1\t72204\tbash /usr/local/bin/5dive-agent-start dev' \
  $'200\t1\t72203\t/usr/bin/tmux new-session -d -s agent-dev' \
  $'300\t200\t72203\tbash --login -c source /usr/local/lib/5dive/run-loop.sh' \
  $'400\t300\t72200\t/home/claude/.local/bin/claude --dangerously-skip-permissions' \
  $'500\t400\t3600\tbash -c 5dive task done DIVE-3503 --result=...' \
  $'501\t500\t3600\tbash -c 5dive task done DIVE-3503 --result=...' \
  $'600\t400\t4029\tbash -c until ! pgrep -f timeout 300 bash tests/; do sleep 20; done' \
  $'601\t600\t4029\tsleep 20' \
  $'700\t400\t30\tbash -c until false; do sleep 1; done')

sel() { printf '%s\n' "$TABLE" | _reap_select "$1" "$2" "${@:3}" | cut -f1 | sort -n | tr '\n' ' ' | sed 's/ $//'; }

echo "== selector =="
# ARM 0 — POSITIVE CONTROL. Caller is 501, grace 900s. If this comes back empty
# the selector is broken shut and every "spared" arm below is vacuous.
got=$(sel 501 900)
if [[ -z "$got" ]]; then
  bad "POSITIVE CONTROL: selector returned nothing — every arm below is vacuous"
else
  ok "POSITIVE CONTROL: selector fires (selected: $got)"
fi

# The caller's own chain: 501, 500, 400, 300, 200 (and 1) must never appear.
for p in 1 200 300 400 500 501; do
  if grep -qE "(^| )$p( |$)" <<<"$got"; then bad "caller-chain pid $p selected — the reaper would kill its own caller"; else ok "caller-chain pid $p exempt"; fi
done
# The young shell is under the floor.
if grep -qE '(^| )700( |$)' <<<"$got"; then bad "700 selected despite being 30s old (floor 900s)"; else ok "age floor holds (700 spared)"; fi
# The wedged waiter IS selected.
if grep -qE '(^| )600( |$)' <<<"$got"; then ok "wedged waiter 600 selected"; else bad "wedged waiter 600 NOT selected — the bug this fixes goes unfixed"; fi

# Explicit protection list is honoured on top of the ancestor walk.
got2=$(sel 501 900 600)
if grep -qE '(^| )600( |$)' <<<"$got2"; then bad "--protect 600 ignored"; else ok "explicit protection honoured"; fi

# Age floor is a real dial, not a constant: at floor 10 the young shell joins.
got3=$(sel 501 10)
if grep -qE '(^| )700( |$)' <<<"$got3"; then ok "age floor is a dial (700 joins at floor=10)"; else bad "age floor is not honoured as a parameter"; fi

echo "== descendants =="
# The spinning child must be in hand BEFORE the parent is signalled: in the
# incident it survived SIGTERM to its parent and reparented to init, and could
# only be ended by a direct SIGKILL on a PID already collected.
desc=$(printf '%s\n' "$TABLE" | _reap_descendants 600 | sort -n | tr '\n' ' ' | sed 's/ $//')
is "descendants of 600 include the reparenting child" "$desc" "600 601"
desc2=$(printf '%s\n' "$TABLE" | _reap_descendants 400 | sort -n | tr '\n' ' ' | sed 's/ $//')
is "descendants of the runtime are the whole subtree" "$desc2" "400 500 501 600 601 700"

# ------------------------------------------------- heartbeat escalation memo --
# DIVE-3503 layer 3: _hb_mark_active_defer rewrites activeDefer every deferred
# tick. It MUST merge, or .escFp — the record of what the last force-nudge was
# aimed at — is dropped one tick after the escalation writes it and the
# repeat-detection can never match. Graded here as the jq expression, so this
# does not need a registry or a live agent.
echo "== heartbeat: escFp survives a counter tick =="
merged=$(jq -c -n --arg fp "PANE-B" --argjson c 2 '
  {agents:{dev:{heartbeat:{activeDefer:{fp:"PANE-A",n:1,escFp:"PANE-A"}}}}}
  | .agents.dev.heartbeat.activeDefer = ((.agents.dev.heartbeat.activeDefer // {}) + {fp:$fp, n:$c})
  | .agents.dev.heartbeat.activeDefer')
is "escFp survives, fp/n advance" "$merged" '{"fp":"PANE-B","n":2,"escFp":"PANE-A"}'
# Negative control: the pre-fix expression drops it. If this ever stops dropping,
# the arm above is grading nothing.
dropped=$(jq -c -n --arg fp "PANE-B" --argjson c 2 '
  {activeDefer:{fp:"PANE-A",n:1,escFp:"PANE-A"}}
  | .activeDefer = {fp:$fp, n:$c} | .activeDefer')
is "NEGATIVE CONTROL: bare assignment drops escFp" "$dropped" '{"fp":"PANE-B","n":2}'

# ------------------------------------------------ did the kill actually work --
# The reaper counts what it ENDED, not what it signalled, so the discriminator
# it uses gets graded. A bare `kill -0` would answer "still running" for a
# zombie — a process that is over but whose parent has not waited yet — and our
# victims' parents are runtimes that may not wait for seconds, so that reads as
# a failed kill on a successful one.
echo "== _reap_pid_ended =="
_reap_pid_ended "$$" && bad "_reap_pid_ended says THIS shell has ended" \
                     || ok "a running process is not ended"

sleep 0 & gone=$!; wait "$gone" 2>/dev/null || true
_reap_pid_ended "$gone" && ok "a reaped pid is ended" \
                        || bad "_reap_pid_ended says a fully-exited pid is still running"

# Zombie arm — the reason _reap_pid_ended is not a bare `kill -0`, so it is the
# arm that must not be skipped. Staged in a GRANDCHILD: a direct child of this
# shell is waited on and never lingers as Z, so the zombie has to belong to a
# parent that is still alive and not waiting — which is also the real case (our
# victims' parents are runtimes that wait late or not at all).
#
# The holder was staged at the top of the file; only the wait for it lives here.
# That wait was the second half of quinn's flake and it is bounded the way this
# row says a wait must be: by the CLOCK, not by an iteration count (the old
# 50 x 0.02s was 1s of sleep plus ~100 forks whose cost is load-dependent, a
# budget that cannot be compared with the holder's lifetime), and it observes
# the PRODUCER (`kill -0 $holder`) and not only the /proc proxy — so "the holder
# died first" is reported AS THAT instead of as "reaped-early".
z=""; zstate=""
zend=$(( SECONDS + ZDEADLINE ))
while [[ -n "$ZF" ]]; do
  z=$(cat "$ZF" 2>/dev/null || true); [[ -n "$z" ]] && break
  kill -0 "$holder" 2>/dev/null || { zstate="holder-died-before-it-published-a-pid"; break; }
  (( SECONDS >= zend )) && { zstate="timed-out-after-${ZDEADLINE}s-waiting-for-the-pid"; break; }
  sleep 0.02
done
if [[ -n "$z" ]]; then
  zend=$(( SECONDS + ZDEADLINE ))
  while :; do
    zraw=$(cat "/proc/$z/stat" 2>/dev/null) || { zstate="reaped-early"; break; }
    zraw="${zraw##*) }"; zstate="${zraw%% *}"
    [[ "$zstate" == "Z" ]] && break
    kill -0 "$holder" 2>/dev/null || { zstate="holder-died-first(last-state=$zstate)"; break; }
    (( SECONDS >= zend )) && { zstate="timed-out-after-${ZDEADLINE}s(last-state=$zstate)"; break; }
    sleep 0.02
  done
fi
if [[ "$zstate" == "Z" ]]; then
  _reap_pid_ended "$z" && ok "a zombie is ended (a bare kill -0 would say still running)" \
                       || bad "_reap_pid_ended reports a zombie as still running — a successful kill would read as failed"
  kill -0 "$z" 2>/dev/null && ok "NEGATIVE CONTROL: bare kill -0 does answer 'running' for it" \
                          || bad "NEGATIVE CONTROL: kill -0 already says gone — the arm above grades nothing"
else
  bad "zombie arm NOT STAGED (state=${zstate:-no-pid}) — the zombie branch went ungraded"
fi
# End it as soon as the arm is done with it; the EXIT trap (cleanup_staged) is
# the backstop for every path that does not reach here. No `wait` — it was
# disowned at staging, so it is no longer a job this shell can wait for.
[[ -z "$holder" ]] || kill -TERM "$holder" 2>/dev/null || true

# --- DIVE-9184: an environ that `-r` passes and open() refuses prints NOTHING --
# Every successful `task done` printed "/proc/<pid>/environ: Permission denied":
# bash applies `<file` before `2>/dev/null`, so a refused open reached the caller.
# `-r` is access(), and it can pass while open() is refused (on a box: root's
# CAP_DAC_OVERRIDE passes access(), the ptrace check refuses the open).
# _mut9184 is the pre-fix function, literally: each arm runs it on the same input
# so the arm is shown able to see the defect, not vacuously quiet.
_mut9184() {
  local p="$1" env_raw
  [[ -r "/proc/$p/environ" ]] || return 1
  env_raw=$(tr '\0' '\n' <"/proc/$p/environ" 2>/dev/null) || return 1
  grep -qE '^(FIVEDIVE|5DIVE)_KEEP_ALIVE=' <<<"$env_raw"
}
# _9184_run <fn> <pid> — the function's stderr and its rc, folded onto one line.
_9184_run() { local e; e=$( { "$1" "$2"; echo "rc=$?" >&3; } 3>&1 2>&1 >/dev/null ); echo "" $e; }

# PORTABLE arm (every host, no privilege): a unix socket file passes `-r`, and
# open() on it fails (ENXIO). `p` is a path segment, so `../<dir>` reaches it.
_d9184=$(mktemp -d)
mkdir -p "$_d9184/sock" "$_d9184/keep"
if python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$_d9184/sock/environ" 2>/dev/null \
   && [[ -r "/proc/..$_d9184/sock/environ" ]]; then
  # DIVE-10088 changed the rc from 1 (reap) to 2 (unverifiable: spared and named);
  # the DIVE-9184 property graded here — EMPTY stderr — is unchanged.
  is "DIVE-9184: an environ -r passes and open() refuses returns 2 (unverifiable) with EMPTY stderr" \
     "$(_9184_run _reap_keep_alive_env "..$_d9184/sock")" " rc=2"
  _m=$(_9184_run _mut9184 "..$_d9184/sock")
  if [[ "$_m" == *"No such device or address"*" rc=1" ]]; then
    ok "DIVE-9184 MUTANT: the pre-fix redirect order prints the open error on the same input"
  else
    bad "DIVE-9184 MUTANT: pre-fix order printed no open error (got: $_m) — the arm above is vacuous"
  fi
  printf 'PATH=/usr/bin\0FIVEDIVE_KEEP_ALIVE=1\0' >"$_d9184/keep/environ"
  is "DIVE-9184 NEGATIVE CONTROL: a readable FIVEDIVE_KEEP_ALIVE=1 environ still returns 0" \
     "$(_9184_run _reap_keep_alive_env "..$_d9184/keep")" " rc=0"
else
  bad "DIVE-9184 STAGING: could not make a socket file that -r passes — the portable arm grades nothing"
fi
rm -rf "$_d9184"

# REAL /proc arm, where the kernel refuses it: root with CAP_SYS_PTRACE dropped
# reading a `nobody` process. Measured: poke-two (6.8) refuses the open; GitHub's
# runner kernel opens it anyway (CI it.2, CapEff without bit 19, OPEN=ok), so
# there it is a named SKIP and the portable arm above carries the grade.
if sudo -n true 2>/dev/null && command -v setpriv >/dev/null 2>&1; then
  # shellcheck disable=SC2016
  _r9184=$(sudo -n setpriv --inh-caps=-sys_ptrace --bounding-set=-sys_ptrace \
    bash -c "$(declare -f _mut9184 _9184_run)"'
      . src/lib/reap.sh
      setpriv --reuid=65534 --regid=65534 --clear-groups sleep 30 & v=$!
      for _i in $(seq 1 50); do [[ "$(tr "\0" " " </proc/$v/cmdline 2>/dev/null)" == "sleep 30 " && "$(stat -c %u /proc/$v 2>/dev/null)" == 65534 ]] && break; sleep 0.1; done
      echo "DIAG: uid=$(stat -c %u /proc/$v 2>/dev/null) $(grep CapEff /proc/self/status)"
      [[ -r /proc/$v/environ ]] && echo "R=pass" || echo "R=fail"
      ( : <"/proc/$v/environ" ) 2>/dev/null && echo "OPEN=ok" || echo "OPEN=refused"
      echo "FIX:$(_9184_run _reap_keep_alive_env "$v")"
      echo "MUT:$(_9184_run _mut9184 "$v")"
      kill "$v" 2>/dev/null
    ' 2>&1)
  if [[ "$_r9184" != *R=pass* || "$_r9184" != *OPEN=refused* ]]; then
    printf '  SKIP DIVE-9184 real-/proc arm: this kernel does not refuse the staged open (%s)\n' "${_r9184//$'\n'/ | }"
  else
    is "DIVE-9184 real /proc: open-refused environ returns 2 (unverifiable, DIVE-10088) with EMPTY stderr" \
       "$(sed -n 's/^FIX://p' <<<"$_r9184")" " rc=2"
    _m=$(sed -n 's/^MUT://p' <<<"$_r9184")
    [[ "$_m" == *"Permission denied"*" rc=1" ]] \
      && ok "DIVE-9184 real /proc MUTANT: the pre-fix order prints Permission denied on the same pid" \
      || bad "DIVE-9184 real /proc MUTANT: pre-fix order printed nothing (got: $_m) — the arm above is vacuous"
  fi
else
  printf '  SKIP DIVE-9184 real-/proc arm: needs passwordless sudo and setpriv\n'
fi

# --- DIVE-10088: the opt-out survives the board hop ---------------------------
# `task done` reaps INSIDE `sudo -g 5dive-board` (DIVE-9001): same uid, other
# primary group. The kernel's ptrace READ check compares gids, so the open of a
# seat job's environ is refused there while `-r` and `kill` both pass — and the
# pre-fix function read that as "no opt-out" (box report 2419). The hop now
# reads the opt-out first, in the seat's creds (_board_reap_hop_args), and the
# reaper takes that list as authoritative; with no list, a refused open is 2.
. src/lib/board_hop.sh
_mut10088() {   # the pre-fix function, literally (origin/main before this row)
  local p="$1" env_raw
  [[ -r "/proc/$p/environ" ]] || return 1
  env_raw=$(tr '\0' '\n' 2>/dev/null <"/proc/$p/environ") || return 1
  grep -qE '^(FIVEDIVE|5DIVE)_KEEP_ALIVE=' <<<"$env_raw"
}
_rc() { local r=0; "$@" 2>/dev/null || r=$?; printf '%s' "$r"; }

echo "== DIVE-10088: the list the hop carries =="
_dh=$(mktemp -d)
mkdir -p "$_dh/proc/101" "$_dh/proc/102" "$_dh/proc/103" "$_dh/proc/104"
printf 'PATH=/usr/bin\0FIVEDIVE_KEEP_ALIVE=1\0' >"$_dh/proc/101/environ"
printf 'PATH=/usr/bin\0NOT_FIVEDIVE_KEEP_ALIVE=1\0X=a FIVEDIVE_KEEP_ALIVE=1\0' >"$_dh/proc/102/environ"
printf 'PATH=/usr/bin\0005DIVE_KEEP_ALIVE=1\0' >"$_dh/proc/104/environ"
if python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$_dh/proc/103/environ" 2>/dev/null; then
  _BOARD_PROC="$_dh/proc" FIVEDIVE_REAP_MIN_AGE='' _board_reap_hop_args
  is "DIVE-10088 scan: token at a record start is kept, a token inside another record is not, an unreadable own environ is ?<pid>, the legacy spelling counts" \
     "${_BOARD_REAP_ARGS[*]}" "--reap-keep=101,?103,104"
else
  bad "DIVE-10088 STAGING: no socket file for the unreadable-environ entry"
fi
rm -f "$_dh/proc/103/environ"; printf 'PATH=/usr/bin\0' >"$_dh/proc/103/environ"
_BOARD_PROC="$_dh/proc" FIVEDIVE_REAP_MIN_AGE=0 _board_reap_hop_args
is "DIVE-10088 scan: FIVEDIVE_REAP_MIN_AGE rides along, and the list is still there" \
   "${_BOARD_REAP_ARGS[*]}" "--reap-min-age=0 --reap-keep=101,104"
_BOARD_PROC="$_dh/proc" FIVEDIVE_REAP=0 FIVEDIVE_REAP_MIN_AGE='' _board_reap_hop_args
is "DIVE-10088 scan: FIVEDIVE_REAP=0 becomes --reap-keep=off" "${_BOARD_REAP_ARGS[*]}" "--reap-keep=off"
_hr() { _board_hop_reaps "$@" && echo yes || echo no; }
is "DIVE-10088 the reaping verbs scan, nothing else does" \
   "$(_hr task done X) $(_hr task close X) $(_hr task cancel X) $(_hr task deliver X) $(_hr --json task done X) $(_hr task ls) $(_hr task show X) $(_hr goal done X) $(_hr done)" \
   "yes yes yes yes yes no no no no"
_ha() { ( unset FIVE_REAP_KEEP_PIDS FIVEDIVE_REAP_MIN_AGE; _board_reap_arg "$1"; printf '%s|%s' "${FIVE_REAP_KEEP_PIDS-UNSET}" "${FIVEDIVE_REAP_MIN_AGE-UNSET}" ); }
is "DIVE-10088 hopped side accepts its own shapes only" \
   "$(_ha --reap-keep=1,?2,3) $(_ha --reap-keep=) $(_ha --reap-keep=off) $(_ha '--reap-keep=1;rm') $(_ha --reap-keep=all) $(_ha --reap-min-age=60) $(_ha --reap-min-age=x)" \
   "1,?2,3|UNSET |UNSET off|UNSET UNSET|UNSET UNSET|UNSET UNSET|60 UNSET|UNSET"

echo "== DIVE-10088: the reaper reads the list =="
mkdir -p "$_dh/sock" "$_dh/keep" "$_dh/plain"
python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$_dh/sock/environ" 2>/dev/null
printf 'PATH=/usr/bin\0FIVEDIVE_KEEP_ALIVE=1\0' >"$_dh/keep/environ"
printf 'PATH=/usr/bin\0' >"$_dh/plain/environ"
S="..$_dh/sock"
is "DIVE-10088 refused open, no list: 2 (unverifiable)"            "$(unset FIVE_REAP_KEEP_PIDS; _rc _reap_keep_alive_env "$S")" 2
is "DIVE-10088 refused open, the hop's list names it: 0 (opted out)" "$(FIVE_REAP_KEEP_PIDS="7,$S" _rc _reap_keep_alive_env "$S")" 0
is "DIVE-10088 refused open, absent from the hop's list: 1 (the seat read it, no token)" "$(FIVE_REAP_KEEP_PIDS="7" _rc _reap_keep_alive_env "$S")" 1
is "DIVE-10088 refused open, EMPTY hop list: 1"                     "$(FIVE_REAP_KEEP_PIDS="" _rc _reap_keep_alive_env "$S")" 1
is "DIVE-10088 refused open, the seat could not read it either: 2" "$(FIVE_REAP_KEEP_PIDS="?$S" _rc _reap_keep_alive_env "$S")" 2
is "DIVE-10088 readable token still 0 with an unrelated list"      "$(FIVE_REAP_KEEP_PIDS="7" _rc _reap_keep_alive_env "..$_dh/keep")" 0
is "DIVE-10088 readable, no token, no list: 1"                     "$(unset FIVE_REAP_KEEP_PIDS; _rc _reap_keep_alive_env "..$_dh/plain")" 1
is "DIVE-10088 the list matches whole pids only (12 is not 123)"   "$(FIVE_REAP_KEEP_PIDS="123,?99" _rc _reap_keep_alive_env 12)" 1
is "DIVE-10088 _reap_is_reapable passes 2 through for the shell class" \
   "$(unset FIVE_REAP_KEEP_PIDS; _rc _reap_is_reapable "$S" 'bash -c sleep 9')" 2
is "DIVE-10088 ...and a non-shell is still plain 1"                "$(unset FIVE_REAP_KEEP_PIDS; _rc _reap_is_reapable "$S" '/usr/bin/node x.js')" 1
is "DIVE-10088 --reap-keep=off turns the task-boundary reaper off" "$(FIVE_REAP_KEEP_PIDS=off _rc _reap_enabled)" 1
is "DIVE-10088 ...and an ordinary list does not"                   "$(FIVE_REAP_KEEP_PIDS=1 _rc _reap_enabled)" 0
rm -rf "$_dh"

echo "== DIVE-10088: the acting reaper spares and NAMES an unverifiable opt-out =="
# A fabricated table for the caller's own seat; the "pid" is a path segment that
# reaches a socket file (-r passes, open refused), so no real process is staged
# and nothing can be signalled: --dry-run, and the kill loop is never reached.
_da=$(mktemp -d); mkdir -p "$_da/u" "$_da/k"
python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$_da/u/environ" 2>/dev/null
python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$_da/k/environ" 2>/dev/null
_U="..$_da/u"; _K="..$_da/k"
_seat_tab() { printf '%s\t1\t5000\tbash -c sleep 900; :\n%s\t1\t5000\tbash -c sleep 901; :\n' "$_U" "$_K"; }
_cg() { printf '0::/seat.slice\n'; }
# A FIXED seat, never the runner's own name: on CI the runner is `runner`, the
# reaper resolves that to `agent-runner`, `id -u` finds no such user and it
# returns 0 before reading the table (DIVE-10088 it.1: green on every seat, red
# on CI). `id` is stubbed for this one name only; the seat's own cgroup is _cg.
_me=agent-reapfixture
_act() {   # <keep-list or UNSET> -> "n=<count> | <stderr> | uf=<unverifiable file>"
  ( _reap_seat_table() { _seat_tab; }
    id() { [[ "$*" == "-u $_me" ]] && { echo 64999; return 0; }; command id "$@"; }
    _REAP_CGROUP_CMD=_cg _REAP_SELF_CGROUP_CMD=_cg USER="$_me"
    [[ "$1" == UNSET ]] && unset FIVE_REAP_KEEP_PIDS || FIVE_REAP_KEEP_PIDS="$1"
    uf=$(mktemp); n=$(_reap_stale_shells "$_me" --dry-run --min-age=0 --unverifiable-file="$uf" 2>"$uf.err")
    printf 'n=%s | %s | uf=%s' "$n" "$(tr '\n' ' ' <"$uf.err")" "$(cat "$uf")"; rm -f "$uf" "$uf.err" )
}
_o=$(_act UNSET)
[[ "$_o" == "n=0 | "*"spared, keep-alive unverifiable (environ refused): "*"$_U:bash -c sleep 900"*"$_K:bash -c sleep 901"*"| uf=$_U:"* && "$_o" != *"reaping stale"* ]] \
  && ok "DIVE-10088 no hop list: both refused shells are spared, named on stderr and in the audit drop file, none reaped" \
  || bad "DIVE-10088 no hop list: got [$_o]"
_o=$(_act "$_K")
[[ "$_o" == "n=1 | "*"reaping stale agent shell pid=$_U "* && "$_o" != *"pid=$_K "* && "$_o" != *unverifiable* ]] \
  && ok "DIVE-10088 with the hop's list: the listed (opted-out) shell is spared, the unlisted one is reaped, nothing called unverifiable" \
  || bad "DIVE-10088 with the hop's list: got [$_o]"
rm -rf "$_da"

echo "== DIVE-10088 it.2: the caller's own shell is spared across a root-owned link =="
# The board hop runs `task done` under a root-owned sudo, which `ps -u <seat>`
# does not list, so the table-only ancestor walk stopped there and the seat's
# `bash -c '... 5dive task done'` was reaped by the verb it ran (CI R7b, rc 143).
# Fake /proc: $$ -> 700001 (root sudo, NOT in the table) -> 700002 (the seat's
# stale wrapper, IN the table) -> 1. Comm carries ") " to pin the stat parse.
_dp=$(mktemp -d); mkdir -p "$_dp/$$" "$_dp/700001" "$_dp/700002"
printf '%s (bash) S 700001 1 1 0\n' "$$" >"$_dp/$$/stat"
printf '700001 (sudo) x) S 700002 1 1 0\n' >"$_dp/700001/stat"
printf '700002 (bash) S 1 1 1 0\n' >"$_dp/700002/stat"
is "DIVE-10088 it.2 _reap_proc_ancestors walks through a pid the seat table lacks, stops at 1" \
  "$(_REAP_PROC="$_dp" _reap_proc_ancestors "$$")" "700001 700002"
is "DIVE-10088 it.2 _reap_proc_ancestors stops at the first unreadable link" \
  "$(_REAP_PROC="$_dp" _reap_proc_ancestors 700009)" ""
_anc_act() {   # <proc dir> -> "n=<count> | <stderr>"
  ( _reap_seat_table() { printf '700002\t1\t5000\tbash -c cd /tmp && 5dive task done X\n700003\t1\t5000\tbash -c sleep 902; :\n'; }
    id() { [[ "$*" == "-u $_me" ]] && { echo 64999; return 0; }; command id "$@"; }
    _reap_keep_alive_env() { return 1; }
    _REAP_CGROUP_CMD=_cg _REAP_SELF_CGROUP_CMD=_cg USER="$_me" _REAP_PROC="$1"
    n=$(_reap_stale_shells "$_me" --dry-run --min-age=0 2>"$_dp/err")
    printf 'n=%s | %s' "$n" "$(tr '\n' ' ' <"$_dp/err")" )
}
_o=$(_anc_act "$_dp")
[[ "$_o" == "n=1 | "*"pid=700003 "* && "$_o" != *"pid=700002 "* ]] \
  && ok "DIVE-10088 it.2 the caller's wrapper above a root-owned sudo is spared; a stale sibling is still reaped" \
  || bad "DIVE-10088 it.2 ancestor across sudo: got [$_o]"
# Mutant: the pre-it.2 walk (no /proc chain) reaps the caller's own wrapper.
_o=$(_anc_act "$_dp/none")
[[ "$_o" == "n=2 | "*"pid=700002 "* ]] \
  && ok "DIVE-10088 it.2 MUTANT: without the /proc chain the verb's own wrapper is reaped — the R7b rc 143" \
  || bad "DIVE-10088 it.2 mutant did not reproduce the self-reap: got [$_o]"
rm -rf "$_dp"

# REAL /proc, the reported shape: a FIVEDIVE_KEEP_ALIVE=1 job of this user, read
# with this uid and ANOTHER primary group (what `sudo -g 5dive-board` does).
# Needs root to stage the creds; elsewhere a named SKIP. The mutant is the
# pre-fix function on the same pid: it must say "reap", or the arm is vacuous.
if sudo -n true 2>/dev/null && command -v setpriv >/dev/null 2>&1; then
  _me=$(id -u); _og=$(getent group nogroup 2>/dev/null | cut -d: -f3); _og=${_og:-65534}
  FIVEDIVE_KEEP_ALIVE=1 nohup bash -c 'sleep 60; :' >/dev/null 2>&1 & _kv=$!
  nohup bash -c 'sleep 61; :' >/dev/null 2>&1 & _tv=$!
  for _i in $(seq 1 50); do [[ "$(tr '\0' ' ' </proc/$_kv/cmdline 2>/dev/null)" == "bash -c sleep 60; : " ]] && break; sleep 0.1; done
  _BOARD_PROC=/proc _board_reap_hop_args   # in OUR creds, as the hop does before sudo
  _list="${_BOARD_REAP_ARGS[-1]#--reap-keep=}"
  # shellcheck disable=SC2016
  _rh=$(sudo -n setpriv --reuid="$_me" --regid="$_og" --init-groups bash --norc -c "$(declare -f _mut10088 _rc)"'
    . src/lib/reap.sh
    k=$1 t=$2 list=$3
    ( : <"/proc/$k/environ" ) 2>/dev/null && echo "OPEN=ok" || echo "OPEN=refused"
    [[ -r /proc/$k/environ ]] && echo "R=pass"
    echo "MUT=$(_rc _mut10088 "$k")"
    echo "NOLIST=$(unset FIVE_REAP_KEEP_PIDS; _rc _reap_is_reapable "$k" "bash -c sleep 60; :")"
    echo "KEEP=$(FIVE_REAP_KEEP_PIDS=$list _rc _reap_is_reapable "$k" "bash -c sleep 60; :")"
    echo "TWIN=$(FIVE_REAP_KEEP_PIDS=$list _rc _reap_is_reapable "$t" "bash -c sleep 61; :")"
    kill -0 "$k" 2>/dev/null && echo "KILL=allowed"
  ' _ "$_kv" "$_tv" "$_list" 2>&1)
  kill "$_kv" "$_tv" 2>/dev/null
  if [[ "$_rh" != *OPEN=refused* || "$_rh" != *R=pass* ]]; then
    printf '  SKIP DIVE-10088 real-/proc arm: this kernel did not refuse the other-group open (%s)\n' "${_rh//$'\n'/ | }"
  else
    [[ "$_rh" == *"MUT=1"* && "$_rh" == *KILL=allowed* ]] \
      && ok "DIVE-10088 real /proc MUTANT: the pre-fix read says 'no opt-out' for an opted-out job, and kill is allowed — the reported kill" \
      || bad "DIVE-10088 real /proc MUTANT did not show the defect — the arms below are vacuous (${_rh//$'\n'/ | })"
    is "DIVE-10088 real /proc: the hop's list (read before the group change) spares the opted-out job" "$(sed -n 's/^KEEP=//p' <<<"$_rh")" 1
    is "DIVE-10088 real /proc: the unopted twin is still reapable" "$(sed -n 's/^TWIN=//p' <<<"$_rh")" 0
    is "DIVE-10088 real /proc: with no list the refused open is unverifiable (spared, named)" "$(sed -n 's/^NOLIST=//p' <<<"$_rh")" 2
  fi
else
  printf '  SKIP DIVE-10088 real-/proc arm: needs passwordless sudo and setpriv\n'
fi

printf '\n%s passed, %s failed\n' "$pass" "$fail"
(( fail == 0 ))
