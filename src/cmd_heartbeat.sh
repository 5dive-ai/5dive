
# -------- 5dive heartbeat — wake agents that have queued work --------
#
# A per-agent "heartbeat": a single host cron runs `5dive heartbeat tick`
# every few minutes. For each enrolled agent the tick asks one question —
# "does this agent have a todo task on the shared board?" — and acts:
#
#   * no todo            -> do nothing. The agent never wakes, so it burns
#                           zero tokens and never starts its 5h usage window.
#   * already in_progress -> skip. The agent is still chewing on its last
#                           task; piling on a second nudge would interleave work.
#   * has todo + due      -> ensure the agent is running, optionally /clear it
#                           for a fresh context, then inject ONE nudge telling
#                           it to do a single task and then idle — and CLAIM
#                           that task (status=in_progress + started_at) in the
#                           same breath. DIVE-2244: the claim is the dispatcher's
#                           job, not the agent's. Until it was, the "already
#                           in_progress" arm above and the entire recovery layer
#                           (reaper / orphan reclaim / unwedge / stall detector)
#                           read a field nothing ever wrote — see _hb_claim_task.
#
# "One task per tick" is the whole point: 1 nudge = 1 task. The next tick (no
# sooner than the agent's `everyMin`) picks up the next one. The agent process
# stays running between ticks (cheap tmux session) — `fresh` sends `/clear`
# before the nudge so each task starts from a clean conversation without the
# cold-start cost of a full restart.
#
# Config lives per-agent in the registry under .agents[<name>].heartbeat:
#   { enabled: bool, everyMin: int, fresh: bool, lastRunAt: <epoch> }
# lastRunAt throttles *wakes* (not checks): a no-work agent is re-checked every
# tick (a cheap sqlite count) but only counts against everyMin when it actually
# wakes. So everyMin is "minimum minutes between real wakes", honoured even
# though the cron fires more often.

_HB_DEFAULT_EVERY=30
# Deterministic hard cap for the /goal loop. A task left in_progress longer than
# everyMin * _HB_STALE_MULT minutes is force-closed by the tick (see the reaper
# in cmd_heartbeat_tick): /goal clear to stop any runaway loop, then auto-cancel.
# This is the real backstop — /goal's own "stop after N turns" is model-judged
# and was observed to overrun (see _hb_wake). Min floor keeps short everyMin sane.
_HB_STALE_MULT=3
_HB_STALE_MIN_MINUTES=45
# DIVE-9507: a seat may set its own max task time (.heartbeat.maxTaskMin, via
# `heartbeat set <name> --max-task=<dur>`), so a long task is not cut short just
# because the seat wakes often. Unset keeps the rule above exactly. The setting
# is bounded both ways: below the floor the cap would reap honest work, above
# the ceiling the runaway backstop stops being one. A registry value outside
# the range (hand edit) is clamped on read, so the backstop always holds.
_HB_MAX_TASK_MIN_FLOOR=15
_HB_MAX_TASK_CEIL_H=24
_HB_MAX_TASK_MIN_CEIL=$(( _HB_MAX_TASK_CEIL_H * 60 ))

# Budget in minutes for rule (c), written into the variable named by $1 (no
# subshell: the tick calls it once per seat). <everyMin> [<maxTaskMin>]
_hb_task_budget_into() {
  local _out="$1" _every="$2" _max="${3:-}" _b
  if [[ "$_max" =~ ^[0-9]+$ ]] && (( 10#$_max > 0 )); then
    _b=$(( 10#$_max ))
    (( _b < _HB_MAX_TASK_MIN_FLOOR )) && _b=$_HB_MAX_TASK_MIN_FLOOR
    (( _b > _HB_MAX_TASK_MIN_CEIL )) && _b=$_HB_MAX_TASK_MIN_CEIL
  else
    _b=$(( _every * _HB_STALE_MULT ))
    (( _b < _HB_STALE_MIN_MINUTES )) && _b=$_HB_STALE_MIN_MINUTES
  fi
  printf -v "$_out" '%s' "$_b"
}
# DIVE-9543: rule (c) reaps a task that has STOPPED MAKING PROGRESS, not one
# that is merely long. Two clocks replace the single age cap:
#   * stall: no new session output (the seat's transcript files, the same
#     per-runtime roots the supervisor reads in _sup_activity_epoch) for the
#     default budget (3x every, floor 45m). Transcript growth, not the pane: a
#     spinner animates on a hung tool too, a transcript does not grow.
#   * backstop: a task still producing output is cut off only at
#     _HB_BACKSTOP_DEFAULT_MIN, or at the seat's maxTaskMin when set (DIVE-9507).
# A seat whose output cannot be read (unknown runtime, unreadable home) keeps
# the old rule exactly: reaped at _hb_task_budget_into's budget. "Could not
# tell" never buys a task more time than it had before.
_HB_BACKSTOP_DEFAULT_MIN=480

# Backstop in minutes, written into the variable named by $1. [<maxTaskMin>]
_hb_task_backstop_into() {
  # _bstop, not _b: _hb_task_budget_into's own local is _b, and printf -v
  # would write that local instead of ours.
  local _out="$1" _max="${2:-}" _bstop
  if [[ "$_max" =~ ^[0-9]+$ ]] && (( 10#$_max > 0 )); then
    _hb_task_budget_into _bstop 0 "$_max"
  else
    _bstop=$_HB_BACKSTOP_DEFAULT_MIN
  fi
  printf -v "$_out" '%s' "$_bstop"
}

# Minutes since the seat last wrote session output, into the variable named by
# $1. rc 1 = could not measure (no probe for the runtime, no transcript, an
# unreadable home): the caller falls back to the old age rule, never a guess.
_hb_session_quiet_min_into() { # <out> <agent>
  local _out="$1" name="$2" _type _home _ep _now
  declare -F _sup_activity_epoch >/dev/null 2>&1 || return 1
  _type=$(agent_type "$name" 2>/dev/null) || _type=""
  [[ -n "$_type" ]] || _type=claude
  _home="${_HB_SEAT_HOME_ROOT}/agent-${name}"
  _ep=$(_sup_activity_epoch "$_type" "$_home" 2>/dev/null) || _ep=""
  [[ "$_ep" =~ ^[0-9]+$ ]] || return 1
  _now=$(date +%s)
  (( _ep > _now )) && _ep=$_now
  printf -v "$_out" '%s' $(( (_now - _ep) / 60 ))
}
# Starvation signal: a task nudged this many times without ever reaching 'done'
# is almost certainly being starved — e.g. the codex/grok listen-loop watchdog
# yanking the agent off the task right after the nudge. Per-task nudge counts
# live in the registry under .agents[<name>].heartbeat.nudges and are pruned once
# a task leaves todo.
#
# DIVE-2244 changed the MECHANISM this detects, not the conclusion. Before, the
# dispatcher never claimed, so a starved task simply sat in 'todo' and got
# re-nudged every cadence; this counter was the only thing that noticed. Now the
# dispatcher claims at the nudge, so reaching this count means the task was
# claimed and then RECLAIMED back to todo (rule a/b/c) that many times. Either
# way: nudges are not converting into finished work, and re-nudging forever
# without saying so is the failure. Note the counter still works only because
# the claim is stamped AFTER _hb_mark_run — see the call site.
_HB_STARVE_AFTER=3

# DIVE-3218 — nudge-threshold ENFORCEMENT, the rung above _HB_STARVE_AFTER.
#
# _hb_mark_run has echoed a per-task nudge count since DIVE-1486 "so the caller
# can decide whether the task is being starved". Until now the only caller that
# read it LOGGED (the WARN under _HB_STARVE_AFTER, at the call site) and changed
# nothing. Measured 2026-08-11: dev3 was woken about ONE urgent row, DIVE-2896,
# 173 times over 3.5 days with zero state change — every wake a full fresh-context
# opus session that re-read the same stale in-row note, re-derived the same "wait"
# conclusion and exited, with no memory that it had done so 172 times already.
# A counter nobody consumes is detection, not enforcement:
#   community/wiki/a-nudge-counter-nobody-consumes-is-detection-not-enforcement.md
#
# _HB_STARVE_AFTER STAYS AS IT IS. It is a cheap, early, per-tick observation at
# n>=3 feeding the `starved` tally in the tick summary; this ladder is a separate,
# far higher bar that ACTS. Lowering the log threshold to meet the action, or
# raising it to hide it, would silently redefine an emitted signal — the readers
# of `starved` are the tick summary line and its JSON, both in this file, and
# neither is touched here.
#
# THRESHOLDS ARE PER PRIORITY BAND: the cost of a wasted wake is identical across
# bands but the tolerable latency is not — an urgent row must cross in HOURS, a
# low one may take a day. They count NUDGES, not hours, because the count is the
# burn: a row nudged 8 times has cost 8 whole sessions whatever the wall clock
# says. At the common 15-minute cadence these are roughly 2h / 4h / 8h / 16h to
# the first rung, and double that to the second.
_HB_NUDGE_ENFORCE_AFTER_URGENT=8
_HB_NUDGE_ENFORCE_AFTER_HIGH=16
_HB_NUDGE_ENFORCE_AFTER_MEDIUM=32
_HB_NUDGE_ENFORCE_AFTER_LOW=64

# Resolve the first-rung threshold N for a priority band. Registry
# `.config.heartbeat.nudgeEnforceAfter.<band>` wins when it is a positive
# integer; otherwise the compiled default above. Config rather than a bare
# hardcode (DIVE-3218) because the right N is fleet-shaped — it moves with tick
# cadence and roster size — and must be tunable without a release cut.
#
# A MISSING OR GARBLED CONFIG FALLS BACK TO THE DEFAULT, NEVER TO "OFF". An
# unreadable registry silently restoring the 173-wake world is the exact failure
# this ladder exists to end, so there is deliberately no value that disables it
# from config; raise N instead.
_hb_nudge_enforce_after() {
  local band="$1" reg="${2:-}" v="" dflt
  case "$band" in
    urgent) dflt=$_HB_NUDGE_ENFORCE_AFTER_URGENT ;;
    high)   dflt=$_HB_NUDGE_ENFORCE_AFTER_HIGH ;;
    low)    dflt=$_HB_NUDGE_ENFORCE_AFTER_LOW ;;
    *)      dflt=$_HB_NUDGE_ENFORCE_AFTER_MEDIUM ;;
  esac
  [[ -n "$reg" ]] || reg=$(registry_read 2>/dev/null) || reg=""
  if [[ -n "$reg" ]]; then
    v=$(jq -r --arg b "$band" '.config.heartbeat.nudgeEnforceAfter[$b] // empty' <<<"$reg" 2>/dev/null || echo "")
  fi
  if [[ "$v" =~ ^[0-9]+$ ]] && (( v > 0 )); then printf '%s' "$v"; else printf '%s' "$dflt"; fi
}

# DIVE-2716 — how many of an agent's runnable todos the wake loop will step
# through looking for one the tier guard clears. Bounded on purpose: each
# candidate costs two small queries plus a registry read, and a queue where the
# first 25 rows are ALL held is a tier misconfiguration, not a scheduling
# problem. Hitting the cap is logged loudly (it means runnable rows past it were
# never examined) rather than passed off as "nothing to do".
_HB_PICK_SCAN=25

# A reaped task (in_progress past the budget) is requeued to todo, never
# cancelled — silently losing real mid-flight work is worse than a re-run
# (DIVE-482/200). But a task that keeps overrunning even after a clean requeue
# is genuinely stuck: after this many reaps it's blocked + escalated (pings the
# owner & paired human) so it surfaces instead of churning. Still never cancelled.
_HB_REAP_ESCALATE_AFTER=2
# OSS-12: gate SLA escalation. A T2 gate unanswered for this many days doesn't
# just keep re-pinging the same recipient — a weekly note ALSO goes to the
# assignee's org-chart parent (agents_org.reports_to), so an
# unanswered gate walks the chain instead of stalling on one lane. NEVER
# auto-answers a T2 gate: escalation changes WHO is pinged, not what clears.
_HB_GATE_ESCALATE_DAYS="${HEARTBEAT_GATE_ESCALATE_DAYS:-5}"
[[ "$_HB_GATE_ESCALATE_DAYS" =~ ^[0-9]+$ ]] || _HB_GATE_ESCALATE_DAYS=5
# DIVE-1140 gate-shipped sweep. Which repos' origin/main to scan for a merged
# commit referencing an OPEN gate's ident (space- or comma-separated stems under
# _HB_REPO_BASE). A DIVE-id can land in any of ~a dozen repos, so this is a
# deliberate allow-list, not a guess — default just the CLI where most gate work
# lands. Grep is on the LOCAL origin/main tracking ref (no fetch: cheap +
# credential-free), so freshness = last time an agent pulled that repo.
_HB_GATE_SHIPPED_REPOS="${HEARTBEAT_GATE_SHIPPED_REPOS:-5dive-cli}"
_HB_REPO_BASE="${HEARTBEAT_REPO_BASE:-$(box_projects_root 2>/dev/null || printf %s "${DEFAULT_WORKDIR:-/home/claude/projects}")}"   # DIVE-9315: `projects-root`
_HB_GATE_SHIPPED_REF="${HEARTBEAT_GATE_SHIPPED_REF:-origin/main}"
# DIVE-1416 fleet-stall self-heal (gaps #2/#3 — gap #1 is _hb_blocked_sweep
# above). How long a maker->verifier delivery may sit unacknowledged
# (handoff_delivered_at) before the stall sweep surfaces it (gap#2); how long
# the fleet-idle-while-actionable-work-is-open condition must persist before
# it alarms (gap#3 core, "K min" in the design). Both env-overridable, same
# escape-hatch pattern as _HB_GATE_ESCALATE_DAYS.
_HB_VERIFY_STALE_MIN="${HEARTBEAT_VERIFY_STALE_MIN:-60}"
[[ "$_HB_VERIFY_STALE_MIN" =~ ^[0-9]+$ ]] || _HB_VERIFY_STALE_MIN=60
# DIVE-2693: how long a materialized RECURRING instance may sit todo-and-never-
# started before the sweep surfaces it. Hours, not minutes: a daily beat is
# allowed to be worked late in its own day, and only becomes a fault once it has
# outlived its own cadence and started suppressing the NEXT slot.
_HB_RECURRING_STALL_HOURS="${HEARTBEAT_RECURRING_STALL_HOURS:-24}"
[[ "$_HB_RECURRING_STALL_HOURS" =~ ^[0-9]+$ ]] || _HB_RECURRING_STALL_HOURS=24
# DIVE-3483: how long a NON-recurring row may sit todo on a seat before arm (a6)
# says so once. 24h is deliberately generous — a row untouched for a full day on a
# live seat is not "busy today", and the two rows that forced this arm had sat 3
# and 4 days. Tighten it and the arm starts announcing rows that are merely queued.
_HB_STRANDED_HOURS="${HEARTBEAT_STRANDED_HOURS:-24}"
[[ "$_HB_STRANDED_HOURS" =~ ^[0-9]+$ ]] || _HB_STRANDED_HOURS=24
# DIVE-11118: the stranded rail's age clock. The later of the drop/creation clock
# and the end of the row's last park (unparked_at). SQLite's multi-arg MAX() is
# NULL if any argument is, hence the inner COALESCE.
_HB_STRANDED_CLOCK_SQL="MAX(COALESCE(first_started_at,created_at), COALESCE(unparked_at, first_started_at, created_at))"
# DIVE-2853: how long AFTER that one-shot notice an instance may still sit
# todo-and-never-started before the ladder CHANGES HANDS. Same default window as
# the first rung, so a daily beat gets one full extra cadence with its original
# assignee before the row moves. Detection bounds how long an outage is invisible;
# only this rung bounds the outage.
_HB_RECURRING_ESCALATE_HOURS="${HEARTBEAT_RECURRING_ESCALATE_HOURS:-24}"
[[ "$_HB_RECURRING_ESCALATE_HOURS" =~ ^[0-9]+$ ]] || _HB_RECURRING_ESCALATE_HOURS=24
# DIVE-2272: the fleet-wide fallback bound for on_overlap='spawn' templates that
# do not set their own overlap_bound. Defined ONCE in lib/tasks_db.sh because the
# scheduler and `task ls --recurring` must not be able to disagree about it — the
# DIVE-2055 rule for that table is that the listing cannot tell a different story
# than the materializer, and two independently-defaulted constants is exactly how
# that drifts.
_HB_OVERLAP_BOUND_DEFAULT="${TASKS_OVERLAP_BOUND_DEFAULT:-3}"
# DIVE-5218: how many minutes back the recurring materializer will catch up a
# slot that no pass evaluated (the tick overran a minute). Past this, the gap is
# an outage, not a slow tick, and nothing is backfilled -- a host down for hours
# must not fire a day of beats on boot.
_HB_MZ_CATCHUP_MIN="${HEARTBEAT_MATERIALIZER_CATCHUP_MIN:-15}"
[[ "$_HB_MZ_CATCHUP_MIN" =~ ^[0-9]+$ ]] || _HB_MZ_CATCHUP_MIN=15
# DIVE-9316: the default is the 20 the reaper has always used. A hard
# `_HB_STALL_MIN_MINUTES=20` further down used to override this line, so
# HEARTBEAT_STALL_MIN_MINUTES was dead; the env value now holds.
_HB_STALL_MIN_MINUTES="${HEARTBEAT_STALL_MIN_MINUTES:-20}"
[[ "$_HB_STALL_MIN_MINUTES" =~ ^[0-9]+$ ]] || _HB_STALL_MIN_MINUTES=20
# Orphan reclaim. An in_progress task whose claiming claude session is GONE — the
# agent's claude process started AFTER the task did (rotation, service restart,
# crash, a context reset that exited the process) — is reclaimed to 'todo'
# immediately rather than waiting out the _HB_STALE_MULT hard cap: nobody is
# working it, and the work still needs doing. _HB_PROC_SKEW_SEC absorbs the small
# gap between a process starting and the `task start` it then runs.
_HB_PROC_SKEW_SEC=20
# Backstop for the same-process abandon case (agent claimed a task, then went
# idle without closing it — its claiming process is unchanged, so the restart
# rule above can't see it). Reclaim to 'todo' once the task has sat in_progress
# past this grace (_HB_STALL_MIN_MINUTES, set above) AND the agent is idle right now.
# DIVE-6040: a verifier-held delivery with NO verdict is exempt from (b) and (c)
# (DIVE-2560, verifier think-time). Past this many minutes with the seat at rest
# that think-time is over: the grading session ended without a verdict, and the
# row goes back to the same verifier's queue. Env-overridable.
_HB_GRADE_ORPHAN_MIN="${HEARTBEAT_GRADE_ORPHAN_MIN:-60}"
[[ "$_HB_GRADE_ORPHAN_MIN" =~ ^[1-9][0-9]*$ ]] || _HB_GRADE_ORPHAN_MIN=60
# DIVE-1486 active-defer reconciliation. The no-clobber guard defers a nudge on a
# confident "active" (rc 1) reading so it never /clears an agent mid-turn. But an
# attached-but-idle session can read "active" indefinitely (a blinking
# cursor/spinner leaves the pane byte-unstable, or the native signal lags), so a
# real todo sits deferred forever while the supervisor calls the same agent
# "idle-stranded" — the two signals disagree and the self-heal never fires
# (the live 2026-07-19 stall this task re-files). Reconcile with output progress:
# fingerprint the pane each active-defer; if it is UNCHANGED across this many
# consecutive deferred ticks (zero output progress) while a dispatchable todo
# waits, the session is idle-stranded, not mid-turn — stop deferring and
# force-nudge. A genuinely working agent streams output, so its fingerprint moves
# and the counter resets, never reaching the ceiling. Env-overridable.
_HB_ACTIVE_DEFER_ESCALATE="${HEARTBEAT_ACTIVE_DEFER_ESCALATE:-3}"
[[ "$_HB_ACTIVE_DEFER_ESCALATE" =~ ^[0-9]+$ ]] || _HB_ACTIVE_DEFER_ESCALATE=3
# DIVE-1666 usage-limit self-heal. A genuine permission/plan dialog is real
# in-flight work, so the no-clobber guard defers its nudge (rc 3) and never
# reclaims — correct. But the Claude Code USAGE/SPEND-LIMIT dialog ("You've hit
# your monthly spend limit / 1. Stop and wait for limit to reset  2. Upgrade
# your plan") is a DEAD-END: it never self-clears, so the same defer rule
# freezes the session permanently even after the account's 5h window rolls back
# to headroom (root cause of the 2026-07-21 ~4h fleet-stall). The heartbeat
# CLASSIFIES the open dialog: a usage-limit match is a reclaimable frozen
# session (agents are fresh:true → restart loses no context), throttled to this
# many minutes between self-heal restarts of the same agent so a still-limited
# account can't be churn-restarted every tick. Env-overridable.
_HB_USAGE_HEAL_THROTTLE_MIN="${HEARTBEAT_USAGE_HEAL_THROTTLE_MIN:-25}"
[[ "$_HB_USAGE_HEAL_THROTTLE_MIN" =~ ^[0-9]+$ ]] || _HB_USAGE_HEAL_THROTTLE_MIN=25
# DIVE-1677 — when a healthy peer proves the account has headroom (there's no
# real limit to reset), prefer PRESS-CONTINUE-in-place over a hard restart: the
# stale dialog is dismissed and the SAME session resumes (no /clear, no restart
# → conversation + context preserved). This many consecutive press-continue
# attempts (one per tick) may fire before we give up and fall back to the v1
# hard restart; keeps "resume in place, else restart within a couple ticks".
_HB_USAGE_PRESS_MAX="${HEARTBEAT_USAGE_PRESS_MAX:-2}"
[[ "$_HB_USAGE_PRESS_MAX" =~ ^[0-9]+$ ]] || _HB_USAGE_PRESS_MAX=2
# Idle probe window. An agent whose pane is byte-identical across this gap (and
# still shows its input prompt) is at rest; a working agent streams output or
# animates a spinner, so its pane changes between two samples. Deliberately dumb
# and CLI-agnostic — see _hb_agent_idle. Used to (a) never /clear+nudge an agent
# mid-turn/conversation and (b) gate idle-stall reclaim.
_HB_IDLE_SAMPLE_SEC=3

# --- DIVE-1858 Phase-1 wake-on-alert: opt-in wake_mode + wake-budget ----------
# Stage 1 (main 2026-07-24, staged plan A): a per-agent opt-in wake mode plus a
# wakes/day budget cap with cost-per-wake visibility. There is NO live auto-sleep
# here — that is Stage 2, held for main's pre-run lead review on a disposable
# non-critical test agent. The always-on dispatcher IS cmd_heartbeat_tick, which
# is already self-monitored (DIVE-1434 poller-liveness canary); Stage 1 only
# teaches it to respect the flag + budget so a chatty trigger can't thrash a
# cold agent into repeated cold-start wakes. always_on / un-capped agents are
# wholly unaffected — every gate below is additive and defaults to the current
# behaviour when no wake config exists.
_HB_WAKE_DEFAULT_CAP="${HEARTBEAT_WAKE_CAP:-24}"   # default wakes/day per cold agent
[[ "$_HB_WAKE_DEFAULT_CAP" =~ ^[0-9]+$ ]] || _HB_WAKE_DEFAULT_CAP=24
# Cost-per-wake display estimate (cold-start cost). DISPLAY ONLY — Phase 1 carries
# ZERO billing surface (olivia condition 4); pay-per-wake billing is a firewalled
# future lodar-only SPEND gate.
_HB_WAKE_COST_EST="${HEARTBEAT_WAKE_COST_EST:-cold-start (est. tokens; billing is Phase 2)}"

# Agents that must NEVER go cold (olivia condition 3: customer-facing/critical
# stay always-on): the box's `wake-protected` setting (DIVE-9315; 5dive's own
# boxes get theirs from the devteam plugin), plus the space-separated
# HEARTBEAT_WAKE_PROTECTED env. Read once per run. Returns 0 when protected.
_HB_WAKE_PROTECTED_LIST=""; _HB_WAKE_PROTECTED_READ=0
_hb_wake_protected() {
  local name="$1" p
  if (( ! _HB_WAKE_PROTECTED_READ )); then
    _HB_WAKE_PROTECTED_READ=1
    _HB_WAKE_PROTECTED_LIST=$(box_named_setting wake_protected 2>/dev/null || true)
  fi
  for p in $_HB_WAKE_PROTECTED_LIST ${HEARTBEAT_WAKE_PROTECTED:-}; do
    [[ "$name" == "$p" ]] && return 0
  done
  return 1
}

# Echo an agent's wake mode (always_on | cold); defaults always_on when unset.
# Arg2 optional registry snapshot to avoid a re-read in hot paths.
_hb_wake_mode() {
  jq -r --arg n "$1" '.agents[$n].wake.mode // "always_on"' \
    <<<"${2:-$(registry_read)}" 2>/dev/null || echo always_on
}

# Budget check: return 0 if this agent may wake now, 1 if a cold agent has spent
# today's cap. always_on agents and cold agents with no cap set are never
# budgeted (return 0). Arg2 = today (YYYY-MM-DD), Arg3 = optional reg snapshot.
_hb_wake_budget_ok() {
  local name="$1" today="$2" reg="${3:-$(registry_read)}"
  [[ "$(_hb_wake_mode "$name" "$reg")" == "cold" ]] || return 0
  local cap day used
  cap=$(jq -r --arg n "$name" '.agents[$n].wake.budget.capPerDay // empty' <<<"$reg")
  [[ "$cap" =~ ^[0-9]+$ ]] || return 0   # no numeric cap => unlimited
  day=$(jq -r --arg n "$name" '.agents[$n].wake.budget.day // ""' <<<"$reg")
  used=$(jq -r --arg n "$name" '.agents[$n].wake.budget.wakesToday // 0' <<<"$reg")
  [[ "$day" == "$today" ]] || used=0     # a new day resets the counter
  [[ "$used" =~ ^[0-9]+$ ]] || used=0
  (( used < cap ))
}

# Record a wake against today's budget (day-rollover aware). No-op for
# always_on agents. Call under with_registry_lock, like _hb_mark_run.
_hb_wake_budget_inc() {
  local name="$1" today="$2"
  local reg; reg=$(registry_read)
  [[ "$(_hb_wake_mode "$name" "$reg")" == "cold" ]] || return 0
  jq --arg n "$name" --arg d "$today" --argjson defcap "$_HB_WAKE_DEFAULT_CAP" '
      ( .agents[$n].wake.budget // {} ) as $b
      | .agents[$n].wake.budget = {
          capPerDay: ($b.capPerDay // $defcap),
          day: $d,
          wakesToday: (if ($b.day // "") == $d then (($b.wakesToday // 0) + 1) else 1 end)
        }' <<<"$reg" | registry_write
}

# --- DIVE-1858 Phase-1 Stage 2: live auto-sleep -------------------------------
# Stage 2 (held for main's pre-run lead review): the reactive path's second half.
# The WAKE half already exists — _hb_wake does `systemctl start` on a stopped unit,
# so the tick already wakes a cold agent that has a due todo (budget-gated). What
# was missing is the SLEEP half: a cold + running agent that is confidently idle
# with NO open work is stopped after N idle minutes, so an on-demand agent isn't
# left burning a session between triggers. Every guard below is additive and only
# ever touches wake_mode=cold agents:
#   · always_on agents are never considered (default) — zero behaviour change;
#   · protected agents (main/marketing/HEARTBEAT_WAKE_PROTECTED) are never slept
#     even if mis-flagged cold (olivia condition 3, belt-and-suspenders);
#   · sleep fires ONLY on a CONFIRMED idle reading (_hb_agent_idle rc 0) with no
#     open assigned task — a busy/blocked/unknown pane disarms the timer;
#   · the dispatcher (this tick) stays always-on + self-monitored via the shipped
#     DIVE-1434 poller-liveness canary (olivia condition 2), so a slept agent with
#     a later trigger is always woken by a subsequent tick.
_HB_SLEEP_AFTER_MIN="${HEARTBEAT_SLEEP_AFTER_MIN:-15}"   # idle minutes before a cold agent sleeps
# DIVE-3628 memory-consolidation cadence. 6h => <=4 distiller calls/seat/day; see
# _hb_memory_consolidate_sweep for the measured per-call cost this bounds.
_HB_CONSOLIDATE_EVERY_MIN="${MEMORY_CONSOLIDATE_EVERY_MIN:-360}"
# A distiller call measured ~35s; 300s is generous headroom without letting a
# wedged model call sit on the tick.
_HB_CONSOLIDATE_TIMEOUT_S="${MEMORY_CONSOLIDATE_TIMEOUT_S:-300}"
# DIVE-9741 memory-history snapshot cadence. No model call: one `git add -A` +
# commit per store, a no-op when nothing changed.
_HB_MEMHIST_EVERY_MIN="${MEMORY_HISTORY_EVERY_MIN:-60}"
# DIVE-4562 — how many CONSECUTIVE API-error refusals before the seat is called
# not-transacting out loud (and by `5dive doctor`). 4 at the 6h cadence is one
# full day: long enough that a single expired token refreshed by the next sweep
# never raises it, short enough that nobody loses sixteen days of consolidation
# the way five teal-fox seats did. The counter is CONSECUTIVE, so one successful
# pass clears it — a seat that is transacting can never accumulate toward the
# threshold no matter how long it runs.
_HB_CONSOLIDATE_NOTX_AFTER="${MEMORY_CONSOLIDATE_NOTX_AFTER:-4}"
[[ "$_HB_CONSOLIDATE_NOTX_AFTER" =~ ^[0-9]+$ ]] || _HB_CONSOLIDATE_NOTX_AFTER=4
[[ "$_HB_SLEEP_AFTER_MIN" =~ ^[0-9]+$ ]] || _HB_SLEEP_AFTER_MIN=15

# Per-agent idle-before-sleep threshold (minutes); falls back to the global default.
_hb_sleep_after_min() {
  local name="$1" reg="${2:-$(registry_read)}" v
  v=$(jq -r --arg n "$name" '.agents[$n].wake.sleepAfterMin // empty' <<<"$reg" 2>/dev/null)
  if [[ "$v" =~ ^[0-9]+$ ]] && (( v > 0 )); then echo "$v"; else echo "$_HB_SLEEP_AFTER_MIN"; fi
}

# Does this agent have open work that should keep it awake? A still-open assigned
# task (todo or in_progress) means keep the session up. Fail-closed: on any db
# error we report "has work" (echo via return 0) so a transient error never
# sleeps an agent mid-flight.
_hb_agent_has_work() {
  local name="$1" n
  n=$(db "SELECT COUNT(*) FROM tasks WHERE assignee=$(sqlq "$name") AND status IN ('todo','in_progress') AND kind='standard';" 2>/dev/null) || return 0
  [[ "$n" =~ ^[0-9]+$ ]] || return 0
  (( n > 0 ))
}

# Registry mutations (run under with_registry_lock, like _hb_mark_run): arm/disarm
# the idle timer and stamp the last sleep for observability.
_hb_autosleep_arm()    { local name="$1" now="$2" reg; reg=$(registry_read); jq --arg n "$name" --argjson t "$now" '.agents[$n].wake.idleSince = $t' <<<"$reg" | registry_write; }
_hb_autosleep_disarm() { local name="$1" reg; reg=$(registry_read); jq --arg n "$name" 'if .agents[$n].wake then .agents[$n].wake |= del(.idleSince) else . end' <<<"$reg" | registry_write; }
_hb_mark_slept()       { local name="$1" now="$2" reg; reg=$(registry_read); jq --arg n "$name" --argjson t "$now" '.agents[$n].wake |= ((. // {}) + {lastSleptAt: $t}) | .agents[$n].wake |= del(.idleSince)' <<<"$reg" | registry_write; }

# The auto-sleep pass. Runs once per tick (isolated by the caller — a failure here
# must NEVER abort the wake loop). Arms an idle timer the first idle+no-work tick,
# then `systemctl stop`s the unit once idle has persisted past the threshold.
# Returns the count via the _HB_SLEPT/_HB_SLEEP_ARMED globals for the tick summary.
_HB_SLEPT=0; _HB_SLEEP_ARMED=0
_hb_autosleep_sweep() {
  local now="$1" reg name mode since after irc
  _HB_SLEPT=0; _HB_SLEEP_ARMED=0
  reg=$(registry_read) || return 0
  for name in $(jq -r '.agents | keys[]' <<<"$reg" 2>/dev/null); do
    mode=$(_hb_wake_mode "$name" "$reg")
    [[ "$mode" == "cold" ]] || continue
    _hb_wake_protected "$name" && continue
    since=$(jq -r --arg n "$name" '.agents[$n].wake.idleSince // 0' <<<"$reg" 2>/dev/null)
    [[ "$since" =~ ^[0-9]+$ ]] || since=0
    # A stopped unit needs no timer — clean up any stale arm and move on.
    if ! systemctl is-active --quiet "5dive-agent@${name}.service" 2>/dev/null; then
      (( since != 0 )) && { with_registry_lock _hb_autosleep_disarm "$name" >/dev/null 2>&1 || true; }
      continue
    fi
    # Open work OR not-confidently-idle => stay awake; disarm the timer.
    if _hb_agent_has_work "$name"; then
      (( since != 0 )) && { with_registry_lock _hb_autosleep_disarm "$name" >/dev/null 2>&1 || true; }
      continue
    fi
    _hb_agent_idle "$name" 0.4; irc=$?
    if (( irc != 0 )); then
      (( since != 0 )) && { with_registry_lock _hb_autosleep_disarm "$name" >/dev/null 2>&1 || true; }
      continue
    fi
    after=$(_hb_sleep_after_min "$name" "$reg")
    if (( since == 0 )); then
      with_registry_lock _hb_autosleep_arm "$name" "$now" >/dev/null 2>&1 || true
      _HB_SLEEP_ARMED=$((_HB_SLEEP_ARMED + 1))
      _hb_log "[$name] cold + idle + no open work — arming auto-sleep (fires after ${after}m idle)"
    elif (( now - since >= after * 60 )); then
      _hb_log "[$name] cold + idle ${after}m+ with no open work — sleeping (systemctl stop)"
      if systemctl stop "5dive-agent@${name}.service" 2>/dev/null; then
        with_registry_lock _hb_mark_slept "$name" "$now" >/dev/null 2>&1 || true
        _HB_SLEPT=$((_HB_SLEPT + 1))
      else
        _hb_log "[$name] systemctl stop failed — will retry next tick"
      fi
    fi
  done
  _hb_log "[autosleep] pass done — ${_HB_SLEPT} slept, ${_HB_SLEEP_ARMED} armed"
  return 0
}

# DIVE-4214: drain the a2a spool. A send to a seat that was mid-attempt was
# written to /home/agent-<name>/.5dive/a2a-queue instead of being typed into the
# running turn (see the queue block in cmd_agent_runtime.sh); this is the other
# half — the seat's next idle, which is also its next wake, since a woken seat is
# idle before its first turn.
#
# ONE MESSAGE PER IDLE OBSERVATION — and the observation is no longer the CRON
# TICK (DIVE-4296). Typing the second message straight after the first would land
# it inside the turn the first just started, so the drain must re-ask the idle
# question before every delivery; what it must NOT do is wait five minutes to ask.
# Measured 2026-09-11 07:35-07:40Z: quinn held 15 then 16 spooled messages, a
# 75-80 minute backlog at one per tick, and olivia force-woke ops to get round it.
# So the pass now ROUND-ROBINS every seat with a spool, delivering at most one per
# seat per round, sleeping _HB_A2A_DRAIN_POLL_SEC between rounds (which is both the
# idle re-poll interval and the settle window that stops round N+1 typing into the
# turn round N started), until every spool is empty or the pass budget is spent.
# The budget is what keeps a tick bounded: an empty or busy fleet costs one round.
#
# RESIDUAL, named: a seat whose turns run longer than the remaining budget still
# carries its backlog into the next tick — bounded now by the seat's own turn
# length rather than by cron. DIVE-10752 closed it for claude seats: a Stop hook
# drains at the seat's own turn end (hooks/stop-a2a-drain.sh -> _a2a_turn_end).
# This sweep stays the drain for every other runtime and the backstop for that
# hook (a sandboxed seat, an owner's draft that outlived the hook's wait).
#
# ORDERED BEFORE THE AUTOSLEEP SWEEP in the tick: a seat with mail waiting must
# not be stopped with it still spooled. The spool survives a stop (it is a file
# in the seat's home), but the seat would then sleep until something else woke
# it, which turns a queued message into an indefinitely deferred one.
#
# Same isolation contract as every other sweep — a failure here must NEVER abort
# the wake loop.
_HB_A2A_FLUSHED=0
# Seconds the whole drain pass may spend waiting for seats to go idle, and the
# gap between rounds. Both overridable so a fleet can tune or neutralise the
# in-tick drain (BUDGET=0 restores the pre-4296 one-round behaviour exactly)
# without a revert.
_HB_A2A_DRAIN_BUDGET_SEC="${FIVE_A2A_DRAIN_BUDGET_SEC:-90}"
_HB_A2A_DRAIN_POLL_SEC="${FIVE_A2A_DRAIN_POLL_SEC:-5}"
# DIVE-4296 iteration 2 — IS THIS SPOOLED MESSAGE STILL WORTH TYPING?
#
# The faster drain shrinks the window between "correct when written" and
# "stale on arrival"; it does not close it. A seat busy for two hours still
# receives a two-hour-old nudge. Measured 2026-09-11: the answered-gate nudge
# for DIVE-4284 was written at 07:55:09Z, spooled behind quinn's 15-18 deep
# backlog, and typed at 10:00:11Z — after main2 closed the row at 09:56:47Z.
# quinn, 10:00Z: "Fifth false wake. DIVE-4284 was closed four minutes before the
# message reached me." Eight such nudges reached quinn between 07:25 and 09:55Z.
#
# THREE WAYS A MACHINE NUDGE GOES STALE IN THE SPOOL, all measured on quinn's
# live spool at 10:15Z (main, 10:10Z + 10:20Z):
#   1. the row it names is done or cancelled;
#   2. the row is no longer ASSIGNED to the recipient (4 of quinn's 15: DIVE-4288
#      had moved to ops, DIVE-4293 to main2, two nudges each);
#   3. a newer nudge for the same row is already spooled behind it (3 older
#      duplicates) — delivering both spends two rounds to say one thing.
#
# ONLY from=task-engine, AND THAT IS THE WHOLE SAFETY ARGUMENT. A rail that
# relays words an agent wrote must therefore use another sender (DIVE-5113's
# stuck-question forward sends as from=stuck-question for exactly this reason). A machine nudge
# is a re-derivable statement about a row's state, so re-deriving it at delivery
# time and finding it false makes it noise. A human- or agent-authored message is
# not re-derivable and is NEVER dropped: it may be a question, a correction, or
# the only copy of something. This predicate returns "deliver" for anything it
# cannot positively prove stale — an unreadable row, an unparseable ident, a db
# that does not answer. It fails OPEN, in the direction of delivering twice
# rather than losing one.
#
# Prints the reason and returns 0 when the message should be DROPPED; returns 1
# when it should be delivered.
_a2a_nudge_ident() {
  local payload="$1" id
  case "$payload" in
    '[5dive-msg from=task-engine '*|'[5dive-msg from=task-engine]'*) ;;
    *) return 1 ;;
  esac
  # DIVE-8295: any prefix this board mints (TASK-N on a new box), not DIVE alone —
  # a DIVE-only pattern found nothing on a TASK board and every stale nudge went out.
  # A bash match rather than a grep pipe: no pipefail exposure, and it yields the
  # FIRST ident even when the nudge names two (`grep -m1 -o` caps lines, not matches).
  local ere; ere="$(task_ident_ere)"
  [[ "$payload" =~ $ere ]] || return 1
  id="${BASH_REMATCH[0]}"
  [[ -n "$id" ]] || return 1
  printf '%s' "$id"
}

_a2a_stale_nudge_reason() {
  local seat="$1" payload="$2"; shift 2
  local ident row status asg later lmsg lident
  ident="$(_a2a_nudge_ident "$payload")" || return 1
  row="$(db "SELECT COALESCE(status,'')||x'1f'||COALESCE(assignee,'')
              FROM tasks WHERE COALESCE(ident,'DIVE-'||id)=$(sqlq "$ident");" 2>/dev/null)" || row=""
  # No row, or a db that did not answer: deliver. Never drop on a failed read.
  [[ -n "$row" ]] || return 1
  IFS=$'\x1f' read -r status asg <<<"$row"
  case "$status" in
    done|cancelled) printf '%s is %s' "$ident" "$status"; return 0 ;;
  esac
  if [[ -n "$asg" && "$asg" != "$seat" ]]; then
    printf '%s is now on %s' "$ident" "$asg"; return 0
  fi
  # (3) A NEWER nudge for the same row sits behind this one. The caller passes the
  # rest of the spool in delivery order, so anything here is strictly newer.
  for later in "$@"; do
    lmsg="$(sudo -u "agent-${seat}" cat "$later" 2>/dev/null)" || continue
    lident="$(_a2a_nudge_ident "$lmsg")" || continue
    [[ "$lident" == "$ident" ]] || continue
    printf 'a newer nudge for %s is already spooled behind it' "$ident"; return 0
  done
  return 1
}

# DIVE-10752: seats this tick's sweep left with mail still spooled because they
# never read idle (space-padded list). The dispatch loop reads it so a seat with
# no board work but a live turn is recorded `mid-turn`, not `idle (no work)` —
# box report 3661: `idle (no work), 2 spooled` for 3h while the owner chatted.
_HB_A2A_BUSY_SEATS=" "
_hb_a2a_queue_sweep() {
  local reg name depth deadline rounds=0
  local -a seats=() remaining=()
  _HB_A2A_FLUSHED=0
  _HB_A2A_BUSY_SEATS=" "
  declare -F a2a_queue_flush_one >/dev/null 2>&1 || return 0
  reg=$(registry_read) || return 0
  for name in $(jq -r '.agents | keys[]' <<<"$reg" 2>/dev/null); do
    depth=$(_a2a_queue_depth "$name")
    [[ "$depth" =~ ^[0-9]+$ ]] || continue
    # DIVE-7307: every seat, every tick, BEFORE the skips below — this is what
    # clears a marker the spool's own writers did not (a drained or hand-emptied
    # spool, a stopped seat's), so `agent list` is never more than a tick stale.
    _a2a_spool_mark "$name" "$depth"
    (( depth > 0 )) || continue
    systemctl is-active --quiet "5dive-agent@${name}.service" 2>/dev/null || continue
    seats+=("$name")
  done
  (( ${#seats[@]} > 0 )) || return 0
  deadline=$(( $(date +%s) + ${_HB_A2A_DRAIN_BUDGET_SEC:-0} ))
  while (( ${#seats[@]} > 0 )); do
    rounds=$((rounds + 1))
    remaining=()
    for name in "${seats[@]}"; do
      local _frc=0
      a2a_queue_flush_one "$name" || _frc=$?
      if (( _frc == 0 )); then
        _HB_A2A_FLUSHED=$((_HB_A2A_FLUSHED + 1))
        depth=$(_a2a_queue_depth "$name")
        # Depth AFTER the drain, every time: the backlog is the number the next
        # reader of this log needs, and it is what makes a stuck spool visible.
        _hb_log "[$name] delivered 1 queued a2a message at idle (${depth:-?} still spooled)"
      else
        depth=$(_a2a_queue_depth "$name")
      fi
      [[ "$depth" =~ ^[0-9]+$ ]] && _a2a_spool_mark "$name" "$depth"
      # DIVE-7807: a HELD seat (rc 2, its account refusing turns) leaves this
      # pass. Unlike a busy seat it will not clear within the drain budget (only
      # the owner's fix does), so polling it would spend the whole budget.
      (( _frc == 2 )) && continue
      [[ "$depth" =~ ^[0-9]+$ ]] && (( depth > 0 )) && remaining+=("$name")
      # Last word per seat wins: a later round that delivered removes it.
      _HB_A2A_BUSY_SEATS="${_HB_A2A_BUSY_SEATS// ${name} / }"
      (( _frc == 1 )) && [[ "$depth" =~ ^[0-9]+$ ]] && (( depth > 0 )) \
        && _HB_A2A_BUSY_SEATS+="${name} "
    done
    seats=( ${remaining[@]+"${remaining[@]}"} )
    (( ${#seats[@]} > 0 )) || break
    # Budget check BEFORE the sleep, so the pass can never overrun it.
    if (( $(date +%s) + ${_HB_A2A_DRAIN_POLL_SEC:-0} > deadline )); then
      _hb_log "[a2a-queue] drain budget (${_HB_A2A_DRAIN_BUDGET_SEC}s) spent after ${rounds} round(s) — ${#seats[@]} seat(s) still spooled, next tick continues"
      break
    fi
    sleep "${_HB_A2A_DRAIN_POLL_SEC}"
  done
  (( _HB_A2A_FLUSHED > 0 )) && _hb_log "[a2a-queue] pass done — ${_HB_A2A_FLUSHED} delivered in ${rounds} round(s)"
  return 0
}

_hb_log() { printf '%s [heartbeat] %s\n' "$(date -u +%FT%TZ)" "$*" >&2; }

# --- DIVE-4554: WHO a heartbeat escalation reaches, and what happens when the
# answer is "nobody" -----------------------------------------------------------
#
# Every escalation in this file used to be `( cmd_send "main" … ) >/dev/null 2>&1
# || true`, or the same shape addressed to "ops". Both names exist on exactly one
# box in the world: ours. DIVE-4551 was filed from a customer box (teal-fox)
# whose org roots are claude-ava / claude-cleo / claude-nell — there the send
# fails and the redirection eats the failure, so there is no warn in the cron
# log, no `supervisor_events` row and nothing for `doctor` to read. The
# supervisor rails DIVE-4551 fixed at least printed a warn, which is how the
# customer found that bug at all; these were quieter, and two of the three `main`
# sites are the billing walls written specifically to reach a person.
#
# A NAME IS A RESOLVER YOU HAVE NOT WRITTEN (community/wiki/
# a-hardcoded-recipient-is-a-single-box-assumption.md). So the names move into
# these two resolvers, which can answer "there is no such seat here", and every
# call site below asks a question instead of addressing a constant.

# The escalation recipient: the seat whose JOB is paging a person about fleet
# state. `_task_resolve_gate_notifier` (src/task/routing.sh) falls back to
# `_task_resolve_coordinator`, so an untagged lone-root chart resolves the root —
# what the customer box needs — and this box resolves `main`, which is exactly
# what these lines already said. NOT `_task_resolve_coordinator` directly:
# measured here it returns `olivia` (the advisory CEO), so the literal proposal
# would have moved the billing walls off the CTO who co-owns the runbook they
# cite — a regression dressed as a fix (DIVE-4551, DIVE-4365).
_hb_escalation_recipient() {  # -> seat name, or empty when nothing resolves
  declare -F _task_resolve_gate_notifier >/dev/null 2>&1 || return 0
  _task_resolve_gate_notifier 2>/dev/null || true
}

# The QUEUE-HOUSEKEEPING notices (stale-blocked, recurring stalls, stranded rows,
# the fleet-stall and pinger canaries) are a different audience from the billing
# walls, and routing them onto the notifier would be the same wrong-premise
# regression pointing the other way: on this box they go to `ops` (DevOps/SRE)
# while the notifier is `main` (the CTO). So this resolver PREFERS an ops seat
# when the chart actually has one and otherwise falls back to the escalation
# recipient — on a chart with no such seat the notice reaches whoever pages the
# human rather than nobody at all. The string survives only INSIDE the resolver,
# where its absence is answerable; no call site addresses it.
_hb_ops_recipient() {  # -> seat name, or empty when nothing resolves
  local _n=""
  _n=$(db "SELECT name FROM agents_org WHERE lower(name)='ops' LIMIT 1;" 2>/dev/null) || _n=""
  if [[ -n "$_n" ]]; then printf '%s' "$_n"; return 0; fi
  _hb_escalation_recipient
}

# An escalation that reached nobody must not be distinguishable from one that
# reached someone only by the absence of output. The tick still never aborts on a
# wedged channel or an empty org chart (DIVE-1127), so the escape is an AUDITED
# row instead of a bare `|| true`: `_sup_alert_undeliverable` writes
# event='alert-undeliverable' into supervisor_events, and DIVE-4551's
# `supervisor-alert-delivery` doctor check already reads that table over 7d — so
# a lost heartbeat leg lights an existing error-level check with no new arm.
_hb_alert_undeliverable() {  # <subject> <class> <reason> [recipient]
  if declare -F _sup_alert_undeliverable >/dev/null 2>&1; then
    # leg=machine: every heartbeat escalation is an a2a send. The human leg on
    # these rails is the recipient seat's own paired channel, not ours to file.
    _sup_alert_undeliverable "$1" "$2" machine "$3" "${4:-}"
  else
    # Never silent — a tree missing the audit writer is a split-tree test
    # harness, not the shipped bundle, and saying so is the whole point of the
    # row. Deliberately not a duplicated INSERT: one writer, one schema.
    _hb_log "[$1] AUDIT WRITER MISSING (_sup_alert_undeliverable) — could not record a '${3}' escalation loss for class '${2}' (DIVE-4554)"
  fi
}

# The one send used by every escalation below. Pass the recipient explicitly when
# the rail has its own audience (the ops notices do); omit it for the escalation
# recipient. An EXPLICIT empty recipient is honoured as "nothing resolved" rather
# than silently re-resolved, which is what makes the ops rails auditable too.
# _HB_ESCALATE_TO holds the seat the LAST escalation resolved to (empty = none),
# so a log line can name the seat that was actually reached instead of repeating
# a constant. The stall-sweep line below said "sent to main" while the code had
# been sending to ops for eight months — a stale name in a log is the same defect
# class, one layer out, and it is what a reader greps when the page never arrives.
#
# DIVE-7684: _HB_ESCALATE_TO names a seat ONLY when the send to it succeeded, and
# the return code says whether anything was delivered: 0 delivered, 1 the send
# failed, 2 nothing resolved. It used to set the seat before the send and return 0
# either way, so every caller stamped its throttle and logged "sent to 'head'"
# one line under "'cmd_send head' FAILED" (91 such pairs on chill-gorge in two
# days). A caller that stamps a throttle must stamp it only on 0, so the next
# tick retries. A caller that does not care must still say so (`|| :`): the
# bundle runs under `set -e`, and a bare non-zero call would end the tick
# (DIVE-1127).
_HB_ESCALATE_TO=""
_hb_escalate() {  # <rail> <subject> <class> <message> [recipient]
  local rail="$1" subject="$2" class="$3" msg="$4" to=""
  if (( $# >= 5 )); then to="$5"; else to=$(_hb_escalation_recipient); fi
  _HB_ESCALATE_TO=""
  if [[ -z "$to" ]]; then
    _hb_log "[${subject}] ${rail}: UNDELIVERABLE — no recipient resolves on this box; the escalation is audited, not delivered. Fix: give the org chart ONE root (5dive org set <agent> --manager=<mgr>), or tag a seat (5dive org set <agent> --role='<their prose> gate notifier') (DIVE-4554)"
    _hb_alert_undeliverable "$subject" "$class" no-recipient ""
    return 2
  fi
  if ! ( _5DIVE_SYSTEM_NOTICE=1 cmd_send "$to" --from="task-engine" --message="$msg" ) >/dev/null 2>&1; then
    _hb_log "[${subject}] ${rail}: 'cmd_send ${to}' FAILED — escalation lost (audited, not delivered) (DIVE-4554)"
    _hb_alert_undeliverable "$subject" "$class" send-failed "$to"
    return 1
  fi
  _HB_ESCALATE_TO="$to"
  return 0
}

# ---------------------------------------------------------------------------
# DIVE-4826 — the ops BOARD-FACT rails batch into one daily notice.
#
# THE RAILS THIS COVERS (and no others): 🧊 stranded-row, ⚠️ blocked-no-reason,
# ⏳ recurring-stall. All three are INFORMATIONAL: each states a fact `task ls`
# already renders, and each asks ops to triage a row that is not ops's. Delivery
# is tmux send-keys into the live pane, so each one became ops's NEXT USER TURN
# in the middle of whatever row it was working — 36 such turns in 7 days,
# measured in ops's transcripts 2026-09-15..22, ~5/day.
#
# WHAT IS DELIBERATELY *NOT* ON THIS RAIL, because batching it would change an
# outcome rather than a delivery time:
#   - the DIVE-3218 nudge-enforcement and DIVE-2853 recurring ladders. They
#     REASSIGN and CANCEL. Separate code, untouched, still acting per tick.
#   - the assignee-addressed sends (▶️ Unblocked, ⏳ your recurring instance).
#     Those go to the seat that can act, which is the shape DIVE-4206 kept.
#   - gap#3's fleet-idle alarm. It fires on a condition that is TRUE NOW and
#     stops being true; a day-old copy of it is not information.
#
# WHY A SPOOL FILE AND NOT A COLUMN: the notes are transient and per-box, and a
# schema change costs a `_tasks_db_migrate` rung + a restore-guard run on every
# live board (DIVE-2512). The daily clock reuses `task_prefs`, which already
# carries `blocked_sweep_pinged_at` for exactly this kind of throttle.
#
# WHY NOT `5dive digest`: it is Telegram-delivered and DEFAULT OFF (digest.json
# is seeded disabled and opted into per box), so routing these there would have
# turned "one turn per row" into "nothing at all" on every fleet that never ran
# `digest on`. This rail delivers on its own clock, to the same seat, whatever
# the digest pref says.
_HB_OPS_DIGEST_HOURS="${HEARTBEAT_OPS_DIGEST_HOURS:-24}"
[[ "$_HB_OPS_DIGEST_HOURS" =~ ^[0-9]+$ ]] || _HB_OPS_DIGEST_HOURS=24
# How many notices are rendered IN FULL in the batched message. Past this the
# message names the count and the spool path instead — a digest that grows without
# bound is the wall of text the batching was supposed to remove.
_HB_OPS_DIGEST_MAX_INLINE="${HEARTBEAT_OPS_DIGEST_MAX_INLINE:-20}"
[[ "$_HB_OPS_DIGEST_MAX_INLINE" =~ ^[0-9]+$ ]] || _HB_OPS_DIGEST_MAX_INLINE=20

_hb_ops_digest_spool() { printf '%s' "${STATE_DIR}/heartbeat-ops-digest.tsv"; }

# _hb_ops_digest_note <class> <subject> <message>
# Records one board fact for the next batch. Tab-separated, message newline-escaped
# so one notice is exactly one line and a partial write cannot eat the next one.
_hb_ops_digest_note() {
  local class="$1" subject="$2" msg="$3" raw="$3" f
  f="$(_hb_ops_digest_spool)"
  mkdir -p "$(dirname "$f")" 2>/dev/null || true
  # \n -> literal "\n" on the way in, restored on the way out. printf '%b' is the
  # inverse and is applied ONLY at render, so a message containing a backslash
  # round-trips unchanged rather than being re-interpreted here.
  msg="${msg//\\/\\\\}"; msg="${msg//$'\n'/\\n}"; msg="${msg//$'\t'/ }"
  printf '%s\t%s\t%s\t%s\n' "$(date -u '+%Y-%m-%d %H:%M:%S')" "$class" "$subject" "$msg" >>"$f" 2>/dev/null || {
    # An unwritable spool must not silently delete the surfacing. Fall back to
    # the live send this row exists to remove — one noisy turn beats a lost one.
    _hb_log "[ops-digest] spool unwritable (${f}) — delivering '${class}' for ${subject} LIVE instead of batching"
    _hb_escalate "ops-digest-fallback" "$subject" "$class" "$raw" "$(_hb_ops_recipient)" || :
    return 0
  }
  chmod 640 "$f" 2>/dev/null || true
  _hb_log "[ops-digest] queued ${class} ${subject} (batched; next flush after ${_HB_OPS_DIGEST_HOURS}h)"
}

# _hb_ops_digest_flush — send at most ONE batched notice per _HB_OPS_DIGEST_HOURS.
# Called from the tick. No-op when the spool is empty, so a quiet fleet is silent
# rather than sending "nothing happened" once a day.
_hb_ops_digest_flush() {
  local f; f="$(_hb_ops_digest_spool)"
  [[ -s "$f" ]] || return 0
  local last cutoff
  last=$(db "SELECT value FROM task_prefs WHERE key='ops_digest_flushed_at';" 2>/dev/null) || last=""
  cutoff=$(date -u -d "${_HB_OPS_DIGEST_HOURS} hours ago" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "")
  # No cutoff (a date(1) that cannot do -d) means we cannot prove the window has
  # elapsed, so we do not flush — the spool keeps accumulating and nothing is lost.
  [[ -n "$cutoff" ]] || return 0
  if [[ -n "$last" && ! "$last" < "$cutoff" ]]; then return 0; fi

  # Rotate BEFORE composing: a note written during the compose lands in the new
  # spool and is carried to the next batch instead of being truncated away.
  local roll="${f}.last"
  mv -f "$f" "$roll" 2>/dev/null || return 0
  chmod 640 "$roll" 2>/dev/null || true

  local total counts body ts class subject msg n=0 skipped=0
  total=$(wc -l <"$roll" 2>/dev/null | tr -d ' ') || total=0
  counts=$(awk -F'\t' '{c[$2]++} END {for (k in c) printf "%s×%d ", k, c[k]}' "$roll" 2>/dev/null)
  body=""
  while IFS=$'\t' read -r ts class subject msg; do
    [[ -n "$class" ]] || continue
    if (( n >= _HB_OPS_DIGEST_MAX_INLINE )); then skipped=$((skipped+1)); continue; fi
    n=$((n+1))
    body+="$(printf '\n%d. [%sZ %s] %b' "$n" "$ts" "$subject" "$msg")"
  done <"$roll"

  local hdr="📋 Board digest — ${total} notice(s) in the last ${_HB_OPS_DIGEST_HOURS}h (${counts:-none}). These are board facts, batched instead of typed into your turn one at a time (DIVE-4826); every one is also on the board — \`5dive task ls\`."
  if (( skipped > 0 )); then body+=$'\n'"…and ${skipped} more — full text: ${roll}"; fi
  local _esc_rc=0
  _hb_escalate "ops-digest" "task-engine" "ops-digest" "${hdr}${body}" "$(_hb_ops_recipient)" || _esc_rc=$?
  if (( _esc_rc != 0 )); then
    # DIVE-7684: nothing was delivered, so nothing is stamped and nothing is
    # lost. The notices go BACK into the spool, oldest first, ahead of any note
    # queued while composing; the window stays open, so the next tick retries.
    # Left in `.last`, the next successful rotate would overwrite them unsent.
    if [[ -s "$f" ]]; then cat "$f" >>"$roll" 2>/dev/null || true; fi
    mv -f "$roll" "$f" 2>/dev/null || true
    _hb_log "[ops-digest] NOT flushed: ${total} notice(s) (${counts:-none}) reached nobody (undeliverable); kept in ${f}, retrying next tick (DIVE-7684)"
    return 0
  fi
  db "INSERT INTO task_prefs (key,value) VALUES ('ops_digest_flushed_at', datetime('now'))
      ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_at=datetime('now');"
  _hb_log "[ops-digest] flushed ${total} notice(s) (${counts:-none}) to '${_HB_ESCALATE_TO}'; spool rotated to ${roll}"
}

_hb_usage() {
  cat <<USAGE
5dive heartbeat — wake agents only when they have queued tasks

  5dive heartbeat on  <name> [--every=<dur>] [--fresh|--no-fresh]
                                          # enrol agent; default every=${_HB_DEFAULT_EVERY}m; fresh ON for a seat that
                                          # reports to an agent (a worker, chat or not), or a pinned reviewer
  5dive heartbeat fresh-sync              # root: re-apply that default to every seat whose mode came
                                          # from it (self-update runs this; explicit modes are kept)
  5dive heartbeat off <name>              # stop waking the agent (keeps its settings)
  5dive heartbeat set <name> --max-task=<dur>|default
                                          # runaway backstop: longest a task that is still producing
                                          # output may run (${_HB_MAX_TASK_MIN_FLOOR}m to ${_HB_MAX_TASK_CEIL_H}h; default ${_HB_BACKSTOP_DEFAULT_MIN}m).
                                          # A task with NO new output for ${_HB_STALE_MULT}x the wake interval
                                          # (at least ${_HB_STALE_MIN_MINUTES}m) is requeued as stalled either way
  5dive heartbeat self on|off             # enrol or pause YOUR OWN seat (works from a standard seat)
  5dive heartbeat ls                      # show enrolled agents + next-wake + queued count
  5dive heartbeat tick                    # cron driver: wake every due agent that has work
  5dive heartbeat wake-task [--fresh|--no-fresh] <agent> <DIVE-N>
                                          # root: drive ONE agent onto ONE task now, bypassing the
                                          # cadence. The manual exit from a tier-guard hold, and
                                          # what \`loop\` uses to start a just-spawned row.
                                          # A wake that lands claims the row (in_progress).
                                          # A bare number is the internal row id, not N.
                                          # Clears first exactly when the tick would (the seat's
                                          # \`fresh\` setting, or the row's own override); --fresh /
                                          # --no-fresh force it either way.
  5dive heartbeat held [--json] [--stalled-hours=<h>]
                                          # seats whose ENTIRE runnable queue is tier-guard held
                                          # (breach-only: prints nothing when no seat is stranded)
  5dive heartbeat wake-mode <name> [always_on|cold] [--cap=<n>] [--sleep-after=<min>]
                                          # opt-in reactive wake mode + wake-budget + auto-sleep.
                                          # no args after <name> => show current mode/budget/sleep/cost.

  <dur>: minutes (e.g. 30), or 45m / 2h / 1h30m.
  wake-mode ( Phase 1): 'cold' opts an agent into reactive
        wake-on-alert with a wakes/day budget cap (default ${_HB_WAKE_DEFAULT_CAP}) so a chatty
        trigger can't thrash it; cost-per-wake is surfaced (display only, zero
        billing). A cold agent that goes idle with no open work is auto-slept
        (systemctl stop) after --sleep-after minutes (default ${_HB_SLEEP_AFTER_MIN}m) and is
        woken again by the next trigger. 'always_on' (default) is unchanged;
        main + marketing are pinned always-on and refuse 'cold'.
  fresh (DIVE-8189/10326: ON by default for a seat that reports to an agent
        (a worker; a chat it holds keeps working, the model's memory of it
        restarts each task) and for a pinned reviewer; off for a lead (reports
        to no agent), Codex seats included; an existing enrolment keeps its
        mode unless it came from this default; --fresh /
        --no-fresh always win): --fresh sends /clear before each task so
        context starts clean, at the cost of a full CLAUDE.md/project re-prime
        on every wake (up to ~48x/day on the default 30m cadence). Off keeps
        the running conversation across tasks — cheaper, and what main/
        marketing already ran manually before this became the default.

  5dive heartbeat install                 # root: put the tick driver in cron (every 5 min), unless
                                          # this box already runs one. install.sh and \`agent create\`
                                          # do this for you; this is the by-hand way back in.
  5dive heartbeat uninstall               # root: remove the driver this CLI wrote and remember the
                                          # opt-out, so updates and new agents leave it off

The driver is one cron line:
  */5 * * * * root /usr/local/bin/5dive heartbeat tick >> /var/log/5dive-heartbeat.log 2>&1

Add --json to any subcommand for machine output.
USAGE
}

cmd_heartbeat() {
  [[ $# -gt 0 ]] || { _hb_usage; mark_reported; exit "$E_USAGE"; }
  local sub="$1"; shift
  case "$sub" in
    on|enable)       with_registry_lock cmd_heartbeat_on "$@" ;;
    off|disable)     with_registry_lock cmd_heartbeat_off "$@" ;;
    set)             with_registry_lock cmd_heartbeat_set "$@" ;;
    fresh-sync)      cmd_heartbeat_fresh_sync "$@" ;;
    ls|list|status)  cmd_heartbeat_ls "$@" ;;
    tick)            cmd_heartbeat_tick "$@" ;;
    wake-task)       cmd_heartbeat_wake_task "$@" ;;
    start-now)       cmd_heartbeat_start_now "$@" ;;   # DIVE-12113: internal, a webhook made with --start-now
    held)            cmd_heartbeat_held "$@" ;;
    wake-mode)       cmd_heartbeat_wake_mode "$@" ;;
    install)         cmd_heartbeat_install "$@" ;;
    # DIVE-7143: a seat enrols or pauses ITSELF; _self is the root half, one exact
    # sudoers line per op, the seat derived from SUDO_UID (src/cmd_agent_rights.sh).
    self)            cmd_heartbeat_self "$@" ;;
    _self)           cmd_heartbeat_self_delegated "$@" ;;
    uninstall)       cmd_heartbeat_uninstall "$@" ;;
    -h|--help|help)  _hb_usage ;;
    *) fail "$E_USAGE" "unknown heartbeat command: $sub (try: 5dive heartbeat --help)" ;;
  esac
}

# THE ONE DEFINITION OF "does this wake clear first?" (DIVE-4296). Two callers
# ask it — the tick and the forced `wake-task` — and before this row they gave
# different answers for the same seat: the tick read the registry's
# `heartbeat.fresh`, and wake-task hard-coded the literal "false". A fresh seat's
# whole point is that each goal starts on a blank context, so a forced wake (every
# hotfix wake, every grader force-wake, every `loop spawn`) landed its /goal under
# the previous turn's output — measured 2026-09-11 07:45Z on ops and 07:49Z on
# quinn, both registered `heartbeat.fresh: true`.
#
# Precedence, highest first: an explicit caller override, then the task row's own
# `fresh` column (DIVE-138's per-instance override), then the seat's registry
# setting, then false. The third argument lets the tick pass the agent-level value
# it already has in its `$reg` snapshot instead of re-reading the registry per
# seat; omit it and the registry is read here.
_hb_effective_fresh() {
  local name="$1" task_id="$2" agent_fresh="${3:-}"
  if [[ -z "$agent_fresh" ]]; then
    local reg
    reg=$(registry_read 2>/dev/null) || reg=""
    if [[ -n "$reg" ]]; then
      agent_fresh=$(jq -r --arg n "$name" \
        '(.agents[$n].heartbeat | if has("fresh") then .fresh else false end)' <<<"$reg" 2>/dev/null) \
        || agent_fresh="false"
    fi
  fi
  [[ "$agent_fresh" == "true" ]] || agent_fresh="false"
  local task_fresh
  task_fresh=$(db "SELECT COALESCE(fresh,'') FROM tasks WHERE id=${task_id};" 2>/dev/null || echo "")
  [[ "$task_fresh" == "1" ]] && agent_fresh="true"
  printf '%s' "$agent_fresh"
}

# DIVE-4724 — WHY THIS SEAT MUST NOT BE /clear'ed THIS TICK, or empty when it
# may be. Prints ONE reason (the first that holds) and decides nothing else: the
# caller keeps the dispatch and only downgrades `fresh` to warm, so the worst
# case this can cause is a goal landing in a context that did not need keeping.
# Reading it the other way round is what it exists to stop — a /clear is the one
# dispatch-side act that destroys state the seat has not written down yet, and
# on a grading seat that state is the grade.
#
# Two signals, deliberately different shapes:
#   * live background shells — the previous turn's own work is still producing
#     output the session is waiting on (DIVE-4298 reads this pane state as
#     "the turn is over", which is true for DISPATCH and false for /clear);
#   * a VERDICT THIS SEAT HAS RECORDED AND NOT YET HANDED BACK — the grade
#     happened, the `task done`/`task reject` that carries it has not, and that
#     hand-back is the thing living only in the session we are about to wipe.
#
# DIVE-4814 — THE SECOND SIGNAL IS THE HAND-BACK, NOT THE QUEUE. Iteration 1
# asked for "any delivery this seat holds as verifier that is still unacked",
# which is every row waiting IN the grading queue. On a grading seat with a
# queue that count is >0 on essentially every tick, so the downgrade fired on
# every wake and the seat was never /clear'ed at all: 60 of the 66 downgrades in
# /var/log/5dive-heartbeat.log between 2026-09-21T04:23Z and 2026-09-22T02:27Z
# were quinn's, and quinn's grading session ran 1051 turns to a 930k context and
# 503M quota tokens in one sitting (09-21: 907M for the day against 488M the day
# before, with FEWER sessions). A delivery merely SITTING in the queue is not in
# the session and loses nothing to a /clear — the row carries it. Only a verdict
# that has been stamped on the row but not yet handed back is state the /clear
# can strand, and that is exactly the 2026-09-20 17:33Z incident this guard was
# built for.
#
# `handoff_ack_at` is deliberately NOT in this predicate, and its absence is the
# point rather than an omission: `task start` acks, so keying on "unacked" both
# admits the whole queue (nothing here has been started yet) and would MISS a
# verifier who did start the row before grading it. The verdict is the signal.
#
# Bound to THIS iteration, like every other grade predicate in this file: a
# verdict older than the delivery in front of it graded a different iteration
# and confers nothing.
#
# `_HB_IDLE_BG_SHELLS` is set by the idle probe on this tick; empty or unset
# means "no shells, or not probed" and is treated as no signal.
_hb_fresh_downgrade_reason() {
  local name="$1"
  if [[ -n "${_HB_IDLE_BG_SHELLS:-}" ]]; then
    printf '%s background shell(s) from the previous turn are still running' "$_HB_IDLE_BG_SHELLS"
    return 0
  fi
  # NAME THE ROWS IT PROTECTS. A count made the 60-downgrade run unauditable —
  # every line said "3 delivered row(s)" and no line said which, so the log
  # could not be read back row by row against the store.
  local owed
  owed=$(db "SELECT group_concat(i, ', ') FROM (
               SELECT COALESCE(NULLIF(ident,''), 'id:' || id) AS i
                 FROM tasks
                WHERE assignee=$(sqlq "$name") AND verifier=$(sqlq "$name")
                  AND status<>'done' AND status<>'cancelled'
                  AND handoff_delivered_at IS NOT NULL
                  AND (handoff_rejected_at IS NULL
                       OR handoff_rejected_at < handoff_delivered_at)
                  AND graded_verdict IS NOT NULL AND TRIM(graded_verdict)<>''
                  AND graded_verdict_at IS NOT NULL
                  AND graded_verdict_at >= handoff_delivered_at
                ORDER BY graded_verdict_at DESC LIMIT 3);" 2>/dev/null) || owed=""
  if [[ -n "$owed" ]]; then
    printf 'this seat has recorded a verdict on %s and has not handed it back yet' "$owed"
    return 0
  fi
  return 0
}

# DIVE-4814 — AND IT MAY NOT HOLD THE SAME SEAT WARM TWICE RUNNING.
#
# Both signals above are read from state that OUTLIVES a turn: a background
# shell can poll for an hour, and a PASS on a bound row stays graded-and-unhanded
# until a human merges it. So "the reason still holds" is not evidence the
# SESSION still holds anything — after one warm dispatch the seat has had a full
# turn with that state in front of it. A guard that can fire forever is how a
# protection for one 2026-09-20 incident turned into a seat that never resets.
#
# The bound is therefore counted in WAKES, not minutes, and it is a hard ceiling
# rather than a heuristic: a seat gives up at most every OTHER /clear, whatever
# the store says. The latch is one flag file per seat, written only here, and
# read only on a wake that was going to be fresh — a warm tick never touches it.
#
# Fail-open by construction: an unwritable STATE_DIR loses the latch, which
# degrades to iteration 1's behaviour (always protect) rather than to a wipe.
# TWO OUT-PARAMETERS, NOT A PRINTED STRING, and that is forced rather than
# stylistic: this call has to report BOTH "keep it warm, because X" and "it
# stays fresh even though X", and the second one is not a reason the caller can
# print from a captured stdout. A `why="$(_hb_fresh_downgrade_decide …)"` call
# site runs the function in a SUBSHELL, so anything it assigns dies with that
# subshell and the suppression branch would be unreachable code that still
# reads green (the latch, being a file, would keep working — which is what makes
# this shape dangerous rather than merely broken). Call it BARE and read the
# globals. Arm D4 in tests/heartbeat_claim_outlives_verdict_unit.sh holds this.
_HB_FRESH_DOWNGRADE_WHY=""
_HB_FRESH_DOWNGRADE_SUPPRESSED=""
_hb_fresh_downgrade_decide() {
  local name="$1"
  _HB_FRESH_DOWNGRADE_WHY=""
  _HB_FRESH_DOWNGRADE_SUPPRESSED=""
  local why; why="$(_hb_fresh_downgrade_reason "$name")"
  local latch="${STATE_DIR:-/var/lib/5dive}/fresh-downgrade.${name}.held"
  if [[ -z "$why" ]]; then
    rm -f "$latch" 2>/dev/null || true
    return 0
  fi
  if [[ -f "$latch" ]]; then
    # Second fresh wake in a row wanting the same mercy. Clear the latch (so the
    # next one may protect again) and let the /clear through.
    rm -f "$latch" 2>/dev/null || true
    _HB_FRESH_DOWNGRADE_SUPPRESSED="$why"
    return 0
  fi
  : > "$latch" 2>/dev/null || true
  _HB_FRESH_DOWNGRADE_WHY="$why"
  return 0
}

# DIVE-1349 wake-on-spawn helper (internal plumbing, not in _hb_usage). Nudges
# ONE agent to start a specific just-spawned task now instead of on its next
# tick. Root-gated because it drives systemd + the agent's tmux session; invoked
# by `loop spawn` — directly when already root, else via `sudo -n 5dive heartbeat
# wake-task …` from the claude-owned shelld exec context. Reuses the exact tick
# nudge (_hb_wake). Best-effort by contract: _hb_wake's own failures are non-fatal
# here.
#
# DIVE-4296: `fresh` is RESOLVED, not assumed. The old literal "false" meant a
# forced wake on a fresh seat skipped the /clear the tick would have sent, so the
# goal landed in a warm context. `--no-fresh` keeps the old behaviour explicitly
# (pick the task up in the running context) and `--fresh` forces the clear.
cmd_heartbeat_wake_task() {
  require_root
  local fresh_override="" force_busy="false"
  local -a _pos=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --fresh)    fresh_override="true"; shift ;;
      --no-fresh) fresh_override="false"; shift ;;
      --force)    force_busy="true"; shift ;;
      --)         shift; while [[ $# -gt 0 ]]; do _pos+=("$1"); shift; done ;;
      *)          _pos+=("$1"); shift ;;
    esac
  done
  local name="${_pos[0]:-}" task_id="${_pos[1]:-}"
  # DIVE-11953: the row may be named by its ident, which is how people and agents
  # know it and what the CLI's own hints print. A bare number stays the row id.
  if [[ -n "$name" && "$task_id" =~ ^[A-Za-z][A-Za-z0-9]*-[0-9]+$ ]]; then
    local _ref="${task_id^^}"
    task_id=$(db "SELECT id FROM tasks WHERE ident=$(sqlq "$_ref");" 2>/dev/null) || task_id=""
    [[ -n "$task_id" ]] || fail "$E_USAGE" "wake-task: no task is called ${_ref}"
  fi
  [[ -n "$name" && "$task_id" =~ ^[0-9]+$ ]] \
    || fail "$E_USAGE" "usage: 5dive heartbeat wake-task [--fresh|--no-fresh] [--force] <agent> <DIVE-N> (a bare number is the internal row id, not the N of DIVE-N)"
  # THE IDENT IS RESOLVED FROM THE ROW, NEVER FABRICATED FROM THE ID.
  #
  # `<task_ident>` is optional and the exit hints deliberately omit it, so the
  # default is the common path, not the corner. That default used to be
  # "DIVE-${task_id}" — which is only right while a row's id and its ident
  # number happen to coincide. They are independent columns: id 553 is
  # DIVE-546. `wake-task claude-qa 553` logged the forced wake onto DIVE-553,
  # filed the loop defect against DIVE-553, and typed `/goal DIVE-553 … 5dive
  # task show DIVE-553` into the seat. The seat looked, found no such row,
  # started nothing — and the verb had already reported success, so the tick
  # that was supposed to be un-stuck stayed stuck with a green log line over it
  # (measured on claude-qa, 2026-09-17 09:48:49Z).
  #
  # A wrong ident here is worse than no ident: every downstream consumer takes
  # it on trust. So resolve it, and REFUSE when it cannot be resolved rather
  # than inventing one — an id with no row is an operator typo, and the old
  # code turned that typo into a confident wake onto a row that never existed.
  local row_ident
  row_ident=$(db "SELECT COALESCE(ident,'') FROM tasks WHERE id=${task_id};" 2>/dev/null) || row_ident=""
  [[ -n "$row_ident" ]] \
    || fail "$E_USAGE" "wake-task: no task row has id ${task_id} (<task_id> is the row id, not the ident number)"
  # The third argument stays an override, but only one that AGREES with the row.
  # Its job is to let a caller state the ident it believes it is waking; a
  # disagreement is the bug it exists to catch, not a value to prefer.
  local task_ident="${_pos[2]:-$row_ident}"
  [[ "$task_ident" == "$row_ident" ]] \
    || fail "$E_USAGE" "wake-task: <task_ident> ${task_ident} is not the ident of row id ${task_id} (that row is ${row_ident})"
  local fresh
  if [[ -n "$fresh_override" ]]; then
    fresh="$fresh_override"
  else
    fresh="$(_hb_effective_fresh "$name" "$task_id")"
  fi
  # DIVE-4642 — THE FORCED PATH READS THE SEAT BEFORE IT TYPES INTO IT.
  #
  # The tick has always asked `_hb_agent_idle` first and deferred a mid-turn
  # seat; `wake-task` skipped that read entirely and went straight to _hb_wake.
  # So a forced wake onto a seat 21 minutes into a turn typed `/clear` into a
  # LIVE composer, could not submit it (the composer is busy), and left the
  # `/clear` queued to fire at that turn's boundary — wiping a working seat's
  # context. Measured by luca on box-1, 5dive 0.45.0, 2026-09-20; rated S1.
  #
  # `_hb_composer_clear` now removes that residual, so the S1 harm is already
  # dead. This read removes the CAUSE: on a seat that is provably working there
  # is nothing to force, and the row stays todo for the tick that is already
  # going to reach it.
  #
  # THE SAME PREDICATE AS THE TICK, not a copy of it — a second derivation of
  # "is this seat busy" is exactly the shape DIVE-4276 cost us. It is also
  # strictly better than the raw native word: `_hb_agent_idle` carries DIVE-4298's
  # cross-check, so a seat held at native `busy` only by an orphaned background
  # shell still reads idle here and is still woken.
  #
  # FAILS OPEN, deliberately. rc 2 is "no signal" (a non-claude runtime, claude
  # not running, tmux unreadable) and must not block a debugging verb on a seat
  # we cannot measure — the old behaviour is the right default there. Only a
  # POSITIVE reading of working (1) or blocked (3) holds the wake, and `--force`
  # takes it anyway for the operator who has looked at the pane and disagrees.
  if [[ "$force_busy" != "true" ]]; then
    local _fw_idle_rc=0
    _hb_agent_idle "$name" || _fw_idle_rc=$?
    if (( _fw_idle_rc == 1 || _fw_idle_rc == 3 )); then
      local _fw_state="mid-turn (a turn is in flight)"
      (( _fw_idle_rc == 3 )) && _fw_state="blocked on ${_HB_IDLE_REASON:-input needed}"
      local _fw_note
      _fw_note="[$name] forced wake REFUSED onto ${task_ident} — the seat is ${_fw_state}, and typing a goal into a live composer cannot submit and leaves a draft that fires at the turn's boundary (DIVE-4642). The row stays todo and the next tick reaches it. Override with '--force' if you have looked at the pane, or 'sudo 5dive agent restart ${name}' if the seat is genuinely stuck."
      _hb_log "$_fw_note"
      warn "$_fw_note"
      return 0
    fi
  fi
  # DIVE-11154 (report 4213): a forced wake onto a seat whose Codex sign-in is
  # dead was logged "forced wake" and nothing ran, for weeks. Say what is wrong
  # instead; signing in again is the only thing that wakes it.
  local _fw_dead=""
  if [[ "$force_busy" != "true" ]] && declare -F codex_signin_dead >/dev/null 2>&1 \
     && _fw_dead=$(codex_signin_dead "$name"); then
    local _fw_dnote
    _fw_dnote="[$name] forced wake NOT sent onto ${task_ident}: $(codex_signin_dead_text "${_fw_dead%%$'\t'*}" "${_fw_dead#*$'\t'}") (DIVE-11154). '--force' sends it anyway."
    _hb_log "$_fw_dnote"
    warn "$_fw_dnote"
    return 1
  fi
  _hb_log "[$name] forced wake onto ${task_ident} (fresh=${fresh}${fresh_override:+, caller override}$([[ "$force_busy" == "true" ]] && printf ', busy-guard forced')"
  _hb_wake_task_record_defect "$name" "$task_id" "$task_ident"
  # DIVE-4310: a forced wake fails with the same named cause as a tick wake.
  local _fw_rc=0
  _hb_wake "$name" "$fresh" "$task_id" "$task_ident" || _fw_rc=$?
  if (( _fw_rc == 0 )); then
    _hb_record_forced_wake "$name" "$task_id" "$task_ident" || true
  elif (( _fw_rc == _HB_WAKE_RC_PARKED )); then
    # DIVE-4409: the forced verb honours the park too, exactly as
    # `agent send --wake` refuses on it — a debugging verb is not a consent
    # override, and the operator who parked the seat is the one who clears it.
    # The note is already in the heartbeat log; this is the line on the terminal
    # that ran the verb.
    warn "$(_hb_parked_skip_note "$name" "$task_ident")"
  elif (( _fw_rc == _HB_WAKE_RC_REFUSED )); then
    # DIVE-9484: same verdict as the tick — landed, refused by the model, parked.
    if _hb_park_refused_wake "$name" "$task_id"; then
      _hb_log "[$name] forced wake onto ${task_ident}: the goal LANDED but the model refused it (\"${_HB_SEND_REFUSED_LINE:0:160}\") — PARKED until ${_HB_REFUSED_PARK_WAKE} (DIVE-9484)"
    else
      _hb_log "[$name] forced wake FAILED at ${_HB_WAKE_FAIL_REASON:-<no reason>} — the park on the model refusal did not land (DIVE-9484)"
    fi
  elif (( _fw_rc != 0 )); then
    _hb_log "[$name] forced wake FAILED at ${_HB_WAKE_FAIL_REASON:-<step not recorded — a wake exit is missing its _hb_wake_fail>}"
  fi
}

# DIVE-11953: a forced wake that landed is recorded the way the tick records its
# own: _hb_mark_run, then _hb_claim_task (the tick's call site says why in that
# order). Without it the row read `todo` while the seat worked on it, and callers
# forced it a second time.
#
# _hb_wake also returns 0 when it typed nothing (a closed row, a recurring
# template), so those are left alone here. A row this seat would never be
# dispatched, another seat's, is not claimed either: `in_progress` would say its
# assignee is working on it. Always returns 0: the seat is already awake.
_hb_record_forced_wake() {
  local name="$1" task_id="$2" task_ident="$3" mine=''
  mine=$(db "SELECT CASE WHEN assignee=$(sqlq "$name")
                           OR ((${_TASKS_TFV_SQL}) AND $(_tasks_merge_owner_sql) = $(sqlq "$name"))
                         THEN 'mine' ELSE 'other' END
               FROM tasks WHERE id=${task_id} AND kind='standard'
                AND status NOT IN ('done','cancelled');" 2>/dev/null) || mine=''
  [[ "$mine" == "mine" || "$mine" == "other" ]] || return 0
  # Only a seat that has heartbeat settings: never invent a registry entry.
  if registry_read 2>/dev/null | jq -e --arg n "$name" '.agents[$n].heartbeat != null' >/dev/null 2>&1; then
    with_registry_lock _hb_mark_run "$name" "$(date +%s)" "$task_id" >/dev/null 2>&1 \
      || _hb_log "[$name] WARN: forced wake onto ${task_ident} landed but its wake time was not recorded"
  fi
  if [[ "$mine" == "other" ]]; then
    warn "$name was woken onto ${task_ident}, which is another agent's row, so the row was not claimed. Give it to them with: 5dive task assign ${task_ident} ${name}"
    _hb_log "[$name] forced wake onto ${task_ident} landed — NOT claimed, the row belongs to another seat"
  elif _hb_claim_task "$name" "$task_id"; then
    _hb_log "[$name] forced wake onto ${task_ident} landed — claimed in_progress (DIVE-11953)"
  else
    _hb_log "[$name] WARN: forced wake onto ${task_ident} landed but the CLAIM did not (row not todo, or db write failed)"
  fi
  return 0
}

# DIVE-4327 — EVERY FORCED WAKE IS A LOOP DEFECT, AND IT IS RECORDED AS ONE.
#
# `heartbeat wake-task` is a debugging verb. Each use means the tick that should
# have dispatched this row did not, and on 2026-09-11 that hand-wake was the tool
# the fleet ran on: main was force-woken onto DIVE-4274/4276, ops declined a forced
# wake because the board's merge owner read a fallback, and codex was force-woken
# 5h past its own quota wall. None of those left a record that a HUMAN had to move
# the loop -- the wake looked like the loop working.
#
# So the verb now writes, for every call: the row's stage, the owner that stage
# names, and WHETHER THE PICKER WOULD HAVE HANDED THE ROW TO THIS SEAT ON ITS OWN.
# That last field is the whole diagnostic, and it splits the two causes that look
# identical in a log:
#   pickable=no  -> the picker and the board disagree about this row (invariant 2)
#                   -- the defect is in the predicate, and this is DIVE-4276's shape.
#   pickable=yes -> the row WAS runnable and the tick still did not fire it
#                   -- the defect is in the wake rail or the seat, not the query.
# Best-effort by contract: a forced wake must never fail because its own audit
# line could not be written, so every step here is guarded and the function
# always returns 0.
_hb_wake_task_record_defect() {
  local name="$1" task_id="$2" task_ident="$3"
  local stage='' owner='' assignee='' status='' pickable='unknown' ids=''
  status=$(db "SELECT COALESCE(status,'?') FROM tasks WHERE id=${task_id};" 2>/dev/null) || status=''
  [[ -n "$status" ]] || status='row-not-found'
  assignee=$(db "SELECT COALESCE(assignee,'?') FROM tasks WHERE id=${task_id};" 2>/dev/null) || assignee='?'
  if [[ "$(db "SELECT 1 FROM tasks WHERE id=${task_id} AND ${_TASKS_TFV_SQL};" 2>/dev/null)" == "1" ]]; then
    owner=$(db "SELECT $(_tasks_merge_owner_sql) FROM tasks WHERE id=${task_id};" 2>/dev/null) || owner='?'
    stage="MERGING"
  else
    owner="${assignee}"
    stage="MAKING/GRADING"
  fi
  # The picker's own answer, not a re-derivation of it -- asking any other way is
  # the copy-of-a-predicate mistake this row exists to end.
  ids=$(_hb_pick_tasks "$name" 200 2>/dev/null) || ids=''
  if [[ -n "$ids" ]]; then
    if grep -qx -- "$task_id" <<<"$ids" 2>/dev/null; then pickable='yes'; else pickable='no'; fi
  else
    pickable='no'
  fi
  _hb_log "[loop-defect] ${task_ident} forced awake on ${name} by hand: stage=${stage} stage-owner=${owner} assignee=${assignee} status=${status} pickable-by-${name}=${pickable} — a forced wake is a defect in the loop, not a tool of it (DIVE-4327); the tick should have dispatched this row"
  ledger_emit "loop.defect" ident="$task_ident" task_id="$task_id" \
    actor="${SUDO_USER:-$(whoami 2>/dev/null || echo root)}" authority="heartbeat wake-task" \
    detail="forced wake of ${name} onto ${task_ident}: stage=${stage} stage_owner=${owner} assignee=${assignee} status=${status} pickable=${pickable}" 2>/dev/null || true
  return 0
}

# Parse a duration into whole minutes. Accepts a bare integer (minutes),
# or an h/m combo like 2h, 45m, 1h30m. Echoes minutes on success, returns 1
# on a malformed or zero-length value.
_hb_parse_every() {
  local s="$1"
  [[ -n "$s" ]] || return 1
  if [[ "$s" =~ ^[0-9]+$ ]]; then
    (( s > 0 )) || return 1
    printf '%s' "$s"; return 0
  fi
  [[ "$s" =~ ^([0-9]+h)?([0-9]+m)?$ ]] || return 1
  local h="${BASH_REMATCH[1]%h}" m="${BASH_REMATCH[2]%m}"
  local total=$(( ${h:-0} * 60 + ${m:-0} ))
  (( total > 0 )) || return 1
  printf '%s' "$total"
}

# -------- DIVE-8189: a worker with no human chat starts each task fresh ------
#
# lodar, 2026-11-11 (forwarded from his other box, where he was the owner
# surprised that his worker and reviewer seats were not fresh): the owner had to
# KNOW to run `heartbeat on <seat> --fresh` by hand. So enrolment now picks the
# mode from the org chart, and says which and why:
#
#   on  — the seat reports to an AGENT (a worker under a lead), whatever its
#         channels (DIVE-10326): one verdict no longer carries the last row's
#         reasoning, and a worker that chats with a human starts each board task
#         clean too (its chat keeps working; the model's memory of it restarts);
#   on  — the seat is a PINNED REVIEWER (a row names it with --review=<seat>, so
#         tasks.review_mode = 'seat:<name>');
#   off — everything else: a LEAD — an org root, a seat reporting to a human or
#         to nobody. Leads keep memory between tasks: they hold the owner's
#         thread and hand out the work.
#
# DIVE-10326 (lodar, 2026-12-10, after a teal-fox customer saw the agents he
# chats with get dumber when one session mixed several tasks): «каждая задача с
# чистого листа … только тим-лидов оставляем». Until then a worker that held a
# human chat stayed off; that carve-out is gone.
#
# A Codex seat follows the same chart (DIVE-9648). It used to be off whatever
# the chart said, until a fresh wake on Codex worked. Both paths now do: a pane
# seat takes /clear once it leaves the composer (DIVE-7870), and a dispatcher
# seat starts a new session on it (DIVE-5502). Measured live on leo (Codex,
# telegram, --fresh) 2026-11-30 07:09Z: the wake on DIVE-9608 opened a new
# rollout at 07:09:42 whose first user message was that row's /goal.
#
# REJECTED: a print-only hint (the hint was the status quo). DIVE-8189 also
# rejected "fresh for every subordinate" because 7 of 8 such seats on the
# proposer's box held a human chat; DIVE-10326 adopted it — lodar: that IS the
# intent, and the chat-window reset is the accepted cost.
#
# Output is "on|<why>" or "off|<why>". Read-only: never writes the registry.
_hb_fresh_default() { # <name> [<registry-json>]
  local name="$1" reg="${2:-}"
  [[ -n "$reg" ]] || reg=$(registry_read)
  local pinned="0" mgr=""
  if [[ -n "${TASKS_DB:-}" && -f "$TASKS_DB" ]]; then
    pinned=$(db "SELECT COUNT(*) FROM tasks WHERE review_mode=$(sqlq "seat:$name");" 2>/dev/null) || pinned="0"
    mgr=$(db "SELECT COALESCE(reports_to,'') FROM agents_org WHERE name=$(sqlq "$name") LIMIT 1;" 2>/dev/null) || mgr=""
  fi
  if [[ "$pinned" =~ ^[1-9][0-9]*$ ]]; then
    printf 'on|pinned reviewer on %s row(s)' "$pinned"
    return 0
  fi
  # "reports to an agent" = the manager is a seat in THIS registry. A chart edge
  # to a name that is not a seat (a human, a removed agent) is not a lead that
  # hands it rows.
  if [[ -z "$mgr" || "$(jq -r --arg m "$mgr" '(.agents // {}) | has($m)' <<<"$reg" 2>/dev/null)" != "true" ]]; then
    printf 'off|reports to no agent'
    return 0
  fi
  printf 'on|reports to %s: a worker starts every task clean' "$mgr"
}

# DIVE-8189: re-derive the default for a seat whose CURRENT mode came from that
# default (heartbeat.freshSource == "default") — the `org set` hook. An explicit
# --fresh/--no-fresh, a team import's choice, or an enrolment made before
# DIVE-8189 (no freshSource) is never touched. Prints the change, if any.
# Must run under with_registry_lock.
_hb_fresh_rederive() { # <name>
  local name="$1" reg src cur pick want why
  reg=$(registry_read)
  src=$(jq -r --arg n "$name" '.agents[$n].heartbeat.freshSource // ""' <<<"$reg" 2>/dev/null) || return 0
  [[ "$src" == default ]] || return 0
  cur=$(jq -r --arg n "$name" '.agents[$n].heartbeat.fresh // false' <<<"$reg" 2>/dev/null) || return 0
  pick=$(_hb_fresh_default "$name" "$reg"); why="${pick#*|}"
  [[ "${pick%%|*}" == on ]] && want=true || want=false
  [[ "$want" == "$cur" ]] && return 0
  jq --arg n "$name" --argjson f "$want" --arg w "$why" \
    '.agents[$n].heartbeat += {fresh: $f, freshWhy: $w}' <<<"$reg" | registry_write
  step "heartbeat for '$name': fresh=${pick%%|*} (${why})"
}

# DIVE-10326: re-derive every DEFAULT-sourced seat at once — `self-update` runs
# it from the fresh binary, so a box that took the old rule moves to the new one
# on its next update. Same guard as the org-set hook: an explicit --fresh /
# --no-fresh, a team import's choice and a pre-DIVE-8189 enrolment are never
# touched. Prints one line per seat that changed, then a count.
cmd_heartbeat_fresh_sync() {
  require_root "heartbeat fresh-sync"
  local -a seats=()
  local n changed=0 line
  mapfile -t seats < <(registry_read | jq -r '(.agents // {}) | to_entries[]
      | select(.value.heartbeat.freshSource == "default") | .key' 2>/dev/null)
  for n in "${seats[@]}"; do
    [[ -n "$n" ]] || continue
    line=$( with_registry_lock _hb_fresh_rederive "$n" 2>&1 ) || true
    [[ -n "$line" ]] || continue
    printf '%s\n' "$line" >&2
    changed=$((changed + 1))
  done
  ok "heartbeat fresh-sync: ${changed} of ${#seats[@]} default-mode seat(s) changed" \
     '{checked:($c|tonumber), changed:($d|tonumber)}' --arg c "${#seats[@]}" --arg d "$changed"
}

cmd_heartbeat_on() {
  require_root "heartbeat on"
  # fresh_flag: "" = not given. DIVE-8189: no flag is no longer "off" — a NEW
  # enrolment takes the org-chart default (_hb_fresh_default), an EXISTING one
  # keeps the mode it has. An explicit flag always wins.
  local name="" every="" fresh_flag=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --every=*)  every="${1#*=}" ;;
      --fresh)    fresh_flag="true" ;;
      --no-fresh) fresh_flag="false" ;;
      -*)         fail "$E_USAGE" "unknown flag: $1" ;;
      *)          [[ -z "$name" ]] && name="$1" || fail "$E_USAGE" "unexpected arg: $1" ;;
    esac
    shift
  done
  [[ -n "$name" ]] || fail "$E_USAGE" "usage: 5dive heartbeat on <name> [--every=<dur>] [--fresh|--no-fresh]"
  require_agent "$name"
  local everyMin="$_HB_DEFAULT_EVERY"
  if [[ -n "$every" ]]; then
    everyMin=$(_hb_parse_every "$every") || fail "$E_VALIDATION" "bad --every '$every' (use minutes, or 45m / 2h / 1h30m)"
  fi
  local reg; reg=$(registry_read)
  local fresh src why
  if [[ -n "$fresh_flag" ]]; then
    fresh="$fresh_flag"; src="explicit"
    [[ "$fresh" == true ]] && why="--fresh" || why="--no-fresh"
  elif [[ "$(jq -r --arg n "$name" '(.agents[$n].heartbeat // {}) | has("fresh")' <<<"$reg" 2>/dev/null)" == "true" ]]; then
    # Never change an existing enrolment: re-running `heartbeat on` (or a resume
    # after `heartbeat off`) used to reset a fresh seat to warm.
    fresh=$(jq -r --arg n "$name" '.agents[$n].heartbeat.fresh == true' <<<"$reg")
    src=$(jq -r --arg n "$name" '.agents[$n].heartbeat.freshSource // ""' <<<"$reg")
    why="kept from the existing enrolment"
  else
    local pick; pick=$(_hb_fresh_default "$name" "$reg")
    [[ "${pick%%|*}" == on ]] && fresh=true || fresh=false
    src="default"; why="${pick#*|}"
  fi
  local fresh_word; [[ "$fresh" == true ]] && fresh_word=on || fresh_word=off
  # Preserve any existing lastRunAt so toggling on/off doesn't reset the throttle.
  echo "$reg" | jq --arg n "$name" --argjson e "$everyMin" --argjson f "$fresh" \
      --arg s "$src" --arg w "$why" \
    '.agents[$n].heartbeat = ((.agents[$n].heartbeat // {}) + {
        enabled: true,
        everyMin: $e,
        fresh: $f,
        lastRunAt: (.agents[$n].heartbeat.lastRunAt // 0)
     } + (if $s == "" then {} else {freshSource: $s, freshWhy: $w} end))' | registry_write
  ok "heartbeat on for '$name' (every ${everyMin}m, fresh=${fresh_word} (${why}))" \
     '{name:$n, enabled:true, everyMin:($e|tonumber), fresh:($f=="true"), freshWhy:$w}' \
     --arg n "$name" --arg e "$everyMin" --arg f "$fresh" --arg w "$why"
}

cmd_heartbeat_off() {
  require_root "heartbeat off"
  local name="${1:-}"
  [[ -n "$name" ]] || fail "$E_USAGE" "usage: 5dive heartbeat off <name>"
  require_agent "$name"
  local reg; reg=$(registry_read)
  echo "$reg" | jq --arg n "$name" \
    '.agents[$n].heartbeat = ((.agents[$n].heartbeat // {everyMin: '"$_HB_DEFAULT_EVERY"', fresh: false, lastRunAt: 0}) + {enabled: false})' \
    | registry_write
  ok "heartbeat off for '$name'" '{name:$n, enabled:false}' --arg n "$name"
}

# DIVE-9507: the max task time, set apart from the wake interval. Only this
# key moves; enabled/everyMin/fresh/lastRunAt are left exactly as they were.
cmd_heartbeat_set() {
  require_root "heartbeat set"
  local name="" max="" have_max=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --max-task=*) max="${1#*=}"; have_max=1 ;;
      -*)           fail "$E_USAGE" "unknown flag: $1" ;;
      *)            [[ -z "$name" ]] && name="$1" || fail "$E_USAGE" "unexpected arg: $1" ;;
    esac
    shift
  done
  local usage="usage: 5dive heartbeat set <name> --max-task=<dur>|default"
  [[ -n "$name" ]] || fail "$E_USAGE" "$usage"
  (( have_max )) || fail "$E_USAGE" "$usage"
  require_agent "$name"
  local reg; reg=$(registry_read)
  local everyMin budget
  everyMin=$(jq -r --arg n "$name" '.agents[$n].heartbeat.everyMin // '"$_HB_DEFAULT_EVERY" <<<"$reg")
  if [[ "$max" == default ]]; then
    jq --arg n "$name" 'if .agents[$n].heartbeat then del(.agents[$n].heartbeat.maxTaskMin) else . end' \
      <<<"$reg" | registry_write
    _hb_task_budget_into budget "$everyMin" ""
    local backstop; _hb_task_backstop_into backstop ""
    (( backstop < budget )) && backstop=$budget
    ok "max task time for '$name' back to the default: a task still producing output runs up to ${backstop}m; one with no new output for ${budget}m is requeued as stalled" \
       '{name:$n, maxTaskMin:null, taskBudgetMin:($b|tonumber), backstopMin:($s|tonumber)}' --arg n "$name" --arg b "$budget" --arg s "$backstop"
    return 0
  fi
  local m
  m=$(_hb_parse_every "$max") \
    || fail "$E_VALIDATION" "bad --max-task '$max' (use minutes, or 45m / 2h / 1h30m, or default)"
  if (( m < _HB_MAX_TASK_MIN_FLOOR || m > _HB_MAX_TASK_MIN_CEIL )); then
    fail "$E_VALIDATION" "--max-task must be between ${_HB_MAX_TASK_MIN_FLOOR}m and ${_HB_MAX_TASK_CEIL_H}h (got ${m}m)"
  fi
  jq --arg n "$name" --argjson m "$m" \
    '.agents[$n].heartbeat = ((.agents[$n].heartbeat // {}) + {maxTaskMin: $m})' <<<"$reg" | registry_write
  ok "max task time for '$name' set to ${m}m (wakes every ${everyMin}m; a task with no new output is still requeued as stalled sooner)" \
     '{name:$n, maxTaskMin:($m|tonumber), taskBudgetMin:($m|tonumber), backstopMin:($m|tonumber)}' --arg n "$name" --arg m "$m"
}

# -------- DIVE-6853: the tick DRIVER, not just the tick config --------
#
# Managed boxes get /etc/cron.d/5dive-heartbeat from provisioning. An OSS box got
# nothing: install.sh wrote the digest and disk crons and never this one, while
# `agent create` printed "the tick will hand it board work". Measured on a fresh
# Ubuntu 24.04 install + `team import startup` (DIVE-6833): every board row sat
# untouched until someone ran `5dive heartbeat tick` by hand.
#
# `_hb_driver_ensure` is the one writer, called by install.sh (every install and
# update), by `agent create`, and by `heartbeat install`. It answers with one line:
#   installed:<where>  a driver already exists — /etc/cron.d, a timer, or root's
#                      crontab (`_routing_receipt_dispatcher`, the same probe the
#                      routing receipt reads). It is left alone: a second driver
#                      would double the tick on a box that drives it its own way.
#   made:<path>        there was none and we wrote one.
#   off:<why>          the owner removed it with `heartbeat uninstall`; respected.
#   failed:<why>       there was none and we could not write one.
_hb_driver_dir()        { printf '%s' "${FIVEDIVE_HB_CRON_DIR:-/etc/cron.d}"; }
_hb_driver_file()       { printf '%s/5dive-heartbeat' "$(_hb_driver_dir)"; }
_hb_driver_optout()     { printf '%s/heartbeat-driver.off' "$STATE_DIR"; }

_hb_driver_ensure() {
  local disp dir file tmp
  disp=$(_routing_receipt_dispatcher 2>/dev/null) || disp=""
  case "$disp" in installed:*) printf '%s\n' "$disp"; return 0 ;; esac
  [[ -e "$(_hb_driver_optout)" ]] && { printf 'off:removed by sudo 5dive heartbeat uninstall\n'; return 0; }
  dir=$(_hb_driver_dir); file=$(_hb_driver_file)
  # An unreadable root crontab (not root) is not "absent": writing here would be
  # a guess, and the dir is root-owned anyway.
  case "$disp" in unknown:*) printf 'failed:%s\n' "${disp#unknown:}"; return 0 ;; esac
  [[ -d "$dir" && -w "$dir" ]] || { printf 'failed:%s is missing or not writable\n' "$dir"; return 0; }
  tmp=$(mktemp "$dir/.5dive-heartbeat.XXXXXX" 2>/dev/null) || { printf 'failed:could not write in %s\n' "$dir"; return 0; }
  cat > "$tmp" <<'HBCRON'
# 5dive heartbeat driver (DIVE-6853): every 5 minutes, wake each enrolled agent
# that has a board row. A no-op until an agent is enrolled ('sudo 5dive heartbeat on').
# Remove with 'sudo 5dive heartbeat uninstall'. Log: /var/log/5dive-heartbeat.log
*/5 * * * * root /usr/local/bin/5dive heartbeat tick >> /var/log/5dive-heartbeat.log 2>&1
HBCRON
  chmod 644 "$tmp" && mv -f "$tmp" "$file" || { rm -f "$tmp"; printf 'failed:could not write %s\n' "$file"; return 0; }
  printf 'made:%s\n' "$file"
}

cmd_heartbeat_install() {
  require_root "heartbeat install"
  rm -f "$(_hb_driver_optout)"
  local r; r=$(_hb_driver_ensure)
  case "$r" in
    installed:*) ok "heartbeat driver already running on this box (${r#installed:}) — left as it is" \
                    '{state:"installed", where:$w}' --arg w "${r#installed:}" ;;
    made:*)      ok "heartbeat driver installed: ${r#made:} (every 5 min)" \
                    '{state:"made", where:$w}' --arg w "${r#made:}" ;;
    *)           fail "$E_GENERIC" "could not install the heartbeat driver: ${r#*:}" ;;
  esac
}

cmd_heartbeat_uninstall() {
  require_root "heartbeat uninstall"
  local file; file=$(_hb_driver_file)
  mkdir -p "$STATE_DIR" && : > "$(_hb_driver_optout)"
  if [[ -f "$file" ]]; then
    rm -f "$file"
    ok "heartbeat driver removed ($file) — board rows no longer start by themselves; turn it back on with: sudo 5dive heartbeat install" \
       '{removed:$f}' --arg f "$file"
  else
    local disp; disp=$(_routing_receipt_dispatcher 2>/dev/null) || disp=""
    case "$disp" in
      installed:*) ok "no $file to remove, but a driver this CLI did not write still runs: ${disp#installed:} — remove that one by hand" \
                      '{removed:null, other:$w}' --arg w "${disp#installed:}" ;;
      *)           ok "no heartbeat driver on this box; it stays off" '{removed:null}' ;;
    esac
  fi
}

# DIVE-1858 Stage 1: get/set an agent's wake mode + wake-budget cap. A read (no
# mode + no --cap) is lock-free like `ls` (any group-claude agent can inspect its
# own). A write takes root + the registry lock and refuses 'cold' on a protected
# always-on agent (main/marketing — olivia condition 3). NO live sleep is wired
# here; Stage 2 (auto-sleep smoke) is held for main's pre-run lead review.
cmd_heartbeat_wake_mode() {
  local name="" mode="" cap="" sleep_after=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --cap=*)         cap="${1#*=}" ;;
      --sleep-after=*) sleep_after="${1#*=}" ;;
      -*)      fail "$E_USAGE" "unknown flag: $1" ;;
      *)       if [[ -z "$name" ]]; then name="$1"
               elif [[ -z "$mode" ]]; then mode="$1"
               else fail "$E_USAGE" "unexpected arg: $1"; fi ;;
    esac
    shift
  done
  [[ -n "$name" ]] || fail "$E_USAGE" "usage: 5dive heartbeat wake-mode <name> [always_on|cold] [--cap=<n>] [--sleep-after=<min>]"
  require_agent "$name"

  # Read-only path: no mode + no cap + no sleep-after => print current state, no root needed.
  if [[ -z "$mode" && -z "$cap" && -z "$sleep_after" ]]; then
    local reg cur jcap jused jday jslp
    reg=$(registry_read)
    cur=$(_hb_wake_mode "$name" "$reg")
    jcap=$(jq -r --arg n "$name" '.agents[$n].wake.budget.capPerDay // "-"' <<<"$reg")
    jused=$(jq -r --arg n "$name" '.agents[$n].wake.budget.wakesToday // 0' <<<"$reg")
    jday=$(jq -r --arg n "$name" '.agents[$n].wake.budget.day // "-"' <<<"$reg")
    jslp=$(_hb_sleep_after_min "$name" "$reg")
    ok "wake mode for '$name': ${cur} (cap ${jcap}/day, used ${jused} on ${jday}; sleeps after ${jslp}m idle; cost/wake ${_HB_WAKE_COST_EST})" \
       '{name:$n, mode:$m, capPerDay:$c, wakesToday:($u|tonumber), day:$d, sleepAfterMin:($s|tonumber), costPerWake:$cost}' \
       --arg n "$name" --arg m "$cur" --arg c "$jcap" --arg u "$jused" --arg d "$jday" --arg s "$jslp" --arg cost "$_HB_WAKE_COST_EST"
    return 0
  fi

  require_root "heartbeat wake-mode"
  [[ -z "$mode" ]] && mode="cold"   # `--cap`/`--sleep-after` alone implies opting into cold
  case "$mode" in
    always_on|cold) ;;
    *) fail "$E_VALIDATION" "bad mode '$mode' (use: always_on | cold)" ;;
  esac
  if [[ "$mode" == "cold" ]] && _hb_wake_protected "$name"; then
    fail "$E_VALIDATION" "'$name' is a protected always-on agent — refusing wake_mode=cold"
  fi
  [[ -z "$cap" || "$cap" =~ ^[0-9]+$ ]] || fail "$E_VALIDATION" "bad --cap '$cap' (whole number of wakes/day)"
  [[ -z "$sleep_after" || ( "$sleep_after" =~ ^[0-9]+$ && "$sleep_after" -gt 0 ) ]] || fail "$E_VALIDATION" "bad --sleep-after '$sleep_after' (whole number of idle minutes > 0)"

  with_registry_lock _hb_wake_mode_write "$name" "$mode" "$cap" "$sleep_after"
}

# Registry mutation for cmd_heartbeat_wake_mode (runs under the lock). Preserves
# any existing wakesToday/day counter so flipping mode or re-capping mid-day
# doesn't reset the budget.
_hb_wake_mode_write() {
  local name="$1" mode="$2" cap="$3" sleep_after="${4:-}"
  local reg; reg=$(registry_read)
  # Preserve an existing sleepAfterMin unless the caller passed a new one; drop it
  # (fall back to the global default) when flipping back to always_on.
  reg=$(jq --arg n "$name" --arg m "$mode" --arg cost "$_HB_WAKE_COST_EST" \
           --argjson cap "${cap:-null}" --argjson defcap "$_HB_WAKE_DEFAULT_CAP" \
           --argjson slp "${sleep_after:-null}" '
      ( .agents[$n].wake // {} ) as $w
      | ( $w.budget // {} ) as $b
      | ( if $slp != null then $slp elif $m == "cold" then $w.sleepAfterMin else null end ) as $eff_slp
      | .agents[$n].wake = ({
          mode: $m,
          costPerWake: $cost,
          budget: {
            capPerDay: (if $cap != null then $cap
                        elif $m == "cold" then ($b.capPerDay // $defcap)
                        else $b.capPerDay end),
            wakesToday: ($b.wakesToday // 0),
            day: ($b.day // "")
          }
        } + (if $eff_slp != null then {sleepAfterMin: $eff_slp} else {} end)
          + (if $w.lastSleptAt != null then {lastSleptAt: $w.lastSleptAt} else {} end))' <<<"$reg")
  echo "$reg" | registry_write
  local shown_cap shown_slp
  shown_cap=$(jq -r --arg n "$name" '.agents[$n].wake.budget.capPerDay // "-"' <<<"$reg")
  shown_slp=$(_hb_sleep_after_min "$name" "$reg")
  ok "wake mode for '$name' set to '$mode' (cap ${shown_cap}/day; sleeps after ${shown_slp}m idle; cost/wake ${_HB_WAKE_COST_EST})" \
     '{name:$n, mode:$m, capPerDay:$c, sleepAfterMin:($s|tonumber)}' --arg n "$name" --arg m "$mode" --arg c "$shown_cap" --arg s "$shown_slp"
}

# --- DIVE-3501: the all-held seat, made observable off the log -----------------
#
# THE FAILURE THIS SURFACES. The tier guard holding a row is CORRECT (DIVE-1065).
# What was wrong is that a seat whose ENTIRE runnable queue is held has no
# observable difference from a healthy idle seat: the rows read `todo`, the unit
# reads `active`, quota is fine, and the only trace is a `_hb_log` line on stderr
# that lands in /var/log/5dive-heartbeat.log — 7865 of them by 2026-08-16, read by
# nobody. dev2 sat with 5 runnable high rows, all held, every 5 minutes for six
# days while every liveness signal said it was fine.
#
# WHY THIS PREDICATE IS STATELESS, and why that is the point. It threads NO
# consecutive-tick counter through the tick. It is a pure query over `tasks` +
# the registry: a seat with >= 1 runnable todo, where EVERY one would be held
# (rank(created_by) < rank(assignee), both MEASURED, creator != assignee), and
# whose last wake is >= --stalled-hours old. So it is exactly reproducible from
# the DB at any later time, it survives a heartbeat restart, and each clause is
# independently mutation-gradable — break the rank comparison, or weaken the
# "every" quantifier to "any", and the test goes red on each separately. A tick
# counter would be gradable only by simulating ticks.
#
# RUNNABLE means what the PICKER means by it, so this is `_hb_pick_tasks` at a
# wide limit rather than a second hand-written todo query — a re-implementation
# would drift from the dep-aware ordering the guard actually sees.
#
# BREACH-ONLY (DIVE-3460): silent when no seat is stranded. A monitor that prints
# a reassuring line every day is a monitor nobody reads
# (community/wiki/a-monitor-with-no-reader-is-not-a-monitor.md).
_HB_HELD_STALL_HOURS=${_HB_HELD_STALL_HOURS:-6}
# Wide enough to cover any real queue; still bounded so a pathological board
# cannot make this scan unboundedly.
_HB_HELD_SCAN=${_HB_HELD_SCAN:-500}

cmd_heartbeat_held() {
  local as_json="${JSON_MODE:-0}" hours="$_HB_HELD_STALL_HOURS"
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) as_json=1 ;;
      --stalled-hours=*) hours="${1#*=}" ;;
      -h|--help) echo "usage: 5dive heartbeat held [--json] [--stalled-hours=<h>]"; return 0 ;;
      *) fail "$E_USAGE" "heartbeat held: unknown arg: $1" ;;
    esac
    shift
  done
  [[ "$hours" =~ ^[0-9]+$ ]] || fail "$E_USAGE" "heartbeat held: --stalled-hours must be a whole number of hours"
  local reg now; reg=$(registry_read); now=$(date +%s)
  local rows="[]" name
  for name in $(jq -r '.agents | to_entries[] | .key' <<<"$reg" 2>/dev/null); do
    local ids id cand=0 held=0 idents="" _cby _ctier _atier _cr _ar
    ids=$(_hb_pick_tasks "$name" "$_HB_HELD_SCAN")
    [[ -n "$ids" ]] || continue
    _atier=$(agent_tier "$name")
    while read -r id; do
      [[ -n "$id" ]] || continue
      cand=$((cand + 1))
      _cby=$(db "SELECT COALESCE(created_by,'') FROM tasks WHERE id=${id};" 2>/dev/null || echo "")
      # Same three clauses as the guard, in the same order. A row that is NOT
      # held is enough to clear the seat — the whole point of the predicate is
      # the universal quantifier.
      [[ -n "$_cby" && "$_cby" != "$name" ]] || continue
      _ctier=$(agent_tier "$_cby")
      if tier_unmeasured "$_ctier" || tier_unmeasured "$_atier"; then
        # The DIVE-2213 unmeasured hold is also a hold; count it.
        held=$((held + 1))
        idents+="${idents:+ }$(db "SELECT COALESCE(ident,'') FROM tasks WHERE id=${id};" 2>/dev/null || echo "")"
        continue
      fi
      _cr=$(_hb_tier_rank "$_ctier"); _ar=$(_hb_tier_rank "$_atier")
      if (( _cr > 0 && _ar > 0 && _cr < _ar )); then
        held=$((held + 1))
        idents+="${idents:+ }$(db "SELECT COALESCE(ident,'') FROM tasks WHERE id=${id};" 2>/dev/null || echo "")"
      fi
    done <<<"$ids"
    (( cand > 0 && held == cand )) || continue
    local lastRun stalledSec
    lastRun=$(jq -r --arg n "$name" '.agents[$n].heartbeat.lastRunAt // 0' <<<"$reg")
    [[ "$lastRun" =~ ^[0-9]+$ ]] || lastRun=0
    stalledSec=$(( now - lastRun ))
    (( stalledSec >= hours * 3600 )) || continue
    rows=$(jq -c --arg n "$name" --arg t "$_atier" --argjson h "$held" \
                 --argjson s "$stalledSec" --arg ids "$idents" \
      '. + [{agent:$n, tier:$t, heldCount:$h, stalledSec:$s,
             stalledHours:(($s/3600)|floor), idents:($ids|split(" ")|map(select(length>0)))}]' <<<"$rows")
  done
  if [ "$as_json" = 1 ]; then
    # stdin, not --argjson for the row array (DIVE-222).
    printf '%s' "$rows" | jq -c --argjson h "$hours" \
      '{ok:true, data:{stalledHours:$h, seats:., count:(.|length)}}'
    return 0
  fi
  # Breach-only: no seats => no output at all.
  [[ "$(jq -r 'length' <<<"$rows")" != "0" ]] || return 0
  printf 'tier-guard stranded seats (entire runnable queue held, idle >= %sh):\n' "$hours"
  jq -r '.[] | "  \(.agent) (\(.tier)) — \(.heldCount) held, idle \(.stalledHours)h: \(.idents|join(", "))"' <<<"$rows"
  printf 'exits: 5dive task assign <id> <equal-or-higher-tier agent>, or 5dive heartbeat wake-task <agent> <task_id>\n'
}

cmd_heartbeat_ls() {
  # Read-only: the registry is 640 root:claude, so any group-claude agent can
  # inspect its own heartbeat without sudo. No ensure_state (that requires root).
  local reg now; reg=$(registry_read); now=$(date +%s)
  # Enrich each agent that has a heartbeat object with live run-state + queued count.
  local rows="[]" name
  for name in $(jq -r '.agents | to_entries[] | select(.value.heartbeat != null) | .key' <<<"$reg"); do
    local enabled everyMin fresh lastRun running todo nextIn maxTaskMin budget backstop stallMin
    enabled=$(jq -r --arg n "$name"  '.agents[$n].heartbeat.enabled  // false' <<<"$reg")
    everyMin=$(jq -r --arg n "$name" '.agents[$n].heartbeat.everyMin // '"$_HB_DEFAULT_EVERY" <<<"$reg")
    maxTaskMin=$(jq -r --arg n "$name" '.agents[$n].heartbeat.maxTaskMin // ""' <<<"$reg")
    _hb_task_budget_into budget "$everyMin" "$maxTaskMin"
    # DIVE-9543: backstopMin is what actually cuts a task that is still working;
    # taskBudgetMin keeps its DIVE-9507 meaning for existing readers.
    _hb_task_budget_into stallMin "$everyMin" ""
    _hb_task_backstop_into backstop "$maxTaskMin"
    if ! [[ "$maxTaskMin" =~ ^[0-9]+$ ]] || (( 10#$maxTaskMin == 0 )); then
      (( backstop < stallMin )) && backstop=$stallMin
    fi
    [[ "$maxTaskMin" =~ ^[0-9]+$ ]] || maxTaskMin=null
    fresh=$(jq -r --arg n "$name"    '(.agents[$n].heartbeat | if has("fresh") then .fresh else false end)' <<<"$reg")
    lastRun=$(jq -r --arg n "$name"  '.agents[$n].heartbeat.lastRunAt // 0' <<<"$reg")
    # is-active prints the state word AND exits nonzero for non-active units, so
    # capture its stdout directly — a `|| echo` here would append a second word.
    running=$(systemctl is-active "5dive-agent@${name}.service" 2>/dev/null || true)
    [[ -n "$running" ]] || running="unknown"
    todo=$(db "SELECT COUNT(*) FROM tasks WHERE assignee=$(sqlq "$name") AND status='todo' AND kind='standard';" 2>/dev/null || echo 0)
    # seconds until next eligible wake (0 = due now)
    nextIn=$(( lastRun + everyMin * 60 - now ))
    (( nextIn < 0 )) && nextIn=0
    rows=$(jq -c \
      --arg n "$name" --argjson en "$enabled" --argjson ev "$everyMin" \
      --argjson fr "$fresh" --arg run "$running" --argjson td "${todo:-0}" --argjson ni "$nextIn" \
      --argjson mt "$maxTaskMin" --argjson bu "$budget" --argjson bs "$backstop" --argjson sm "$stallMin" \
      '. + [{name:$n, enabled:$en, everyMin:$ev, fresh:$fr, running:$run, todo:$td, nextInSec:$ni, maxTaskMin:$mt, taskBudgetMin:$bu, backstopMin:$bs, stallMin:$sm}]' <<<"$rows")
  done
  if (( JSON_MODE )); then
    printf '%s' "$rows" | jq -c '{ok:true, data:{agents:.}}'  # stdin, not --argjson (DIVE-222)
  else
    echo "$rows" | jq -r '
      if length == 0 then "no agents enrolled in heartbeat (5dive heartbeat on <name>)" else
        (["NAME","HEARTBEAT","EVERY","FRESH","RUNNING","TODO","NEXT-WAKE","MAX-TASK"] | @tsv),
        (.[] | [
          .name,
          (if .enabled then "on" else "off" end),
          ((.everyMin|tostring)+"m"),
          (if .fresh then "yes" else "no" end),
          .running,
          (.todo|tostring),
          (if (.enabled|not) then "-"
           elif .nextInSec == 0 then "now (if work)"
           else (((.nextInSec/60)|floor|tostring)+"m") end),
          # MAX-TASK goes LAST and is ONE token: scripts read the columns
          # before it by awk position (FRESH is $4), so a new column in the
          # middle or a two-word cell shifts them (DIVE-9507 it1 broke
          # team_import_heartbeat_fresh_unit.sh exactly that way).
          # DIVE-9543: the cell is the backstop, the limit a working task meets.
          ((.backstopMin|tostring)+"m"+(if .maxTaskMin == null then "(auto)" else "" end))
        ] | @tsv)
      end' | column -t -s $'\t'
  fi
}

# Persist a wake timestamp AND bump the per-task nudge counter. Runs under
# with_registry_lock from the tick loop. $3 is the DIVE id just nudged. Prunes
# nudge entries for tasks that have left 'todo' (started/done/cancelled/gone) so
# the map stays bounded and a counter resets cleanly if a task is re-queued.
# Echoes the post-increment nudge count for $task_id so the caller can decide
# whether the task is being starved.
_hb_mark_run() {
  local name="$1" now="$2" task_id="$3"
  local reg; reg=$(registry_read)
  # Current todo ids for this agent, as a JSON number array, to prune the map.
  local todo_ids
  todo_ids=$(db "SELECT id FROM tasks WHERE assignee=$(sqlq "$name") AND status='todo' AND kind='standard';" 2>/dev/null \
             | jq -R 'select(length>0)|tonumber' | jq -cs '.' 2>/dev/null) || todo_ids=""
  [[ -n "$todo_ids" ]] || todo_ids="[]"
  reg=$(echo "$reg" | jq --arg n "$name" --argjson t "$now" --arg tid "$task_id" --argjson todo "$todo_ids" '
    .agents[$n].heartbeat.lastRunAt = $t
    | .agents[$n].heartbeat.nudges = (
        ((.agents[$n].heartbeat.nudges // {})
          | with_entries(select((.key|tonumber) as $k | $todo | index($k) != null)))
        | .[$tid] = ((.[$tid] // 0) + 1)
      )')
  echo "$reg" | registry_write
  jq -r --arg n "$name" --arg tid "$task_id" '.agents[$n].heartbeat.nudges[$tid] // 0' <<<"$reg"
}

# DIVE-3218 — drop ONE task's nudge entry for one agent, under the registry lock.
# _hb_mark_run's own prune clears an entry once the row leaves 'todo', so a start
# resets the counter. A PARK DOES NOT (DIVE-11118): the prune runs only at the
# seat's next nudge, and by then a row unparked on schedule is back in 'todo' —
# so _hb_gate_ttl_sweep calls this on every unpark. The RE-ASSIGN rung: it
# leaves the row in 'todo' under new hands, and without this the previous
# assignee's count stays pegged at 2N forever — a stale number that reads as an
# ongoing starvation nobody is experiencing. Must run under with_registry_lock,
# like _hb_mark_run.
_hb_clear_nudge() {
  local name="$1" task_id="$2" reg
  reg=$(registry_read) || return 1
  echo "$reg" | jq --arg n "$name" --arg tid "$task_id" '
    if (.agents[$n].heartbeat.nudges? // null) != null
    then .agents[$n].heartbeat.nudges |= del(.[$tid])
    else . end' | registry_write
}

# DIVE-3218 — append ONE dated line to a task body.
#
# THIS IS THE LOAD-BEARING HALF OF THE LADDER, not its bookkeeping. A
# fresh-context seat has no memory of its own previous wakes; the row body is the
# only thing it re-reads. An enforcement action that changes state without
# writing WHY into the body therefore just relocates the re-deliberation instead
# of ending it — the next seat wakes, finds a row at a priority it cannot account
# for, and reasons from zero again. With the note, wake N+1 starts from a
# recorded decision.
#
# APPEND, NEVER REWRITE: the body carries the filer's words and every earlier
# note, and the ladder is the last thing that should be trusted to summarise
# them.
_hb_row_note() {
  local id="$1" note="$2"
  db "UPDATE tasks
      SET body = COALESCE(body,'')
                 || CASE WHEN COALESCE(body,'') = '' THEN '' ELSE char(10)||char(10) END
                 || $(sqlq "$note"),
          updated_at=datetime('now')
      WHERE id=${id};" 2>/dev/null || true
}

# DIVE-4055: rotate only at the dispatch boundary, while the row is still todo
# and before `_hb_wake` can submit its first turn.  Returns 0 only when a profile
# was actually changed; 1 is a measured/no-op result and 2 is an execution or
# envelope failure.  The caller defers the wake on 0 so cmd_config's scheduled
# bounce completes before any task text reaches the seat.
#
# DIVE-6106 — BALANCE MODE rides the same hook and nothing else. When the
# near-wall check says the current account is clear and the seat has
# rotation.balance on, `rotation_balance_rotate` may still move it so the pool
# drains evenly. The caller hands in the boundary facts only it knows (idle with
# no live shell, fresh wake, row never started); a two-argument call carries
# none of them and therefore can never balance-move. One balance move per tick,
# fleet-wide (_HB_BALANCE_TICK_MOVED, reset by cmd_heartbeat_tick). A balance
# failure is never rc 2: the near-wall answer already stood, so dispatch goes on.
_HB_BOUNDARY_ROTATION_REASON=""
_HB_BOUNDARY_ROTATION_FROM=""
_HB_BOUNDARY_ROTATION_TO=""
_HB_BOUNDARY_ROTATION_KIND=""
_HB_BOUNDARY_ROTATION_FROM7=""
_HB_BOUNDARY_ROTATION_TO7=""
_HB_BALANCE_TICK_MOVED=0
_hb_rotate_at_dispatch_boundary() { # <agent> <registry-snapshot> [<fresh> <idle> <new-task>]
  local name="$1" reg="${2:-}" fresh="${3:-false}" idle="${4:-false}" newtask="${5:-false}" out enabled
  _HB_BOUNDARY_ROTATION_REASON=""
  _HB_BOUNDARY_ROTATION_FROM=""
  _HB_BOUNDARY_ROTATION_TO=""
  _HB_BOUNDARY_ROTATION_KIND=""
  _HB_BOUNDARY_ROTATION_FROM7=""
  _HB_BOUNDARY_ROTATION_TO7=""
  enabled=$(jq -r --arg n "$name" '.agents[$n].rotation.enabled // false' <<<"$reg" 2>/dev/null) || enabled=false
  [[ "$enabled" == "true" ]] || return 1
  if ! out=$(JSON_MODE=1 with_registry_lock cmd_agent_rotation_rotate "$name" \
      --if-current-near-wall --require-live-headroom 2>/dev/null); then
    _HB_BOUNDARY_ROTATION_REASON="rotation command failed"
    return 2
  fi
  _HB_BOUNDARY_ROTATION_REASON=$(jq -r '.data.reason // ""' <<<"$out" 2>/dev/null) || return 2
  _HB_BOUNDARY_ROTATION_FROM=$(jq -r '.data.from // ""' <<<"$out" 2>/dev/null) || return 2
  _HB_BOUNDARY_ROTATION_TO=$(jq -r '.data.to // ""' <<<"$out" 2>/dev/null) || return 2
  if jq -e '.ok == true and .data.rotated == true and (.data.to | type == "string") and (.data.to | length > 0)' \
      <<<"$out" >/dev/null 2>&1; then
    _HB_BOUNDARY_ROTATION_KIND="near-wall"
    return 0
  fi
  jq -e '.ok == true and .data.rotated == false' <<<"$out" >/dev/null 2>&1 || {
    _HB_BOUNDARY_ROTATION_REASON="rotation returned an unreadable envelope"
    return 2
  }
  # Near-wall said no. Balance is considered only when the account is CLEAR —
  # unmeasured stays a no-op, and a near-wall seat with no destination is the
  # capacity alert's, not a rebalance.
  [[ "$_HB_BOUNDARY_ROTATION_REASON" == "current account is not near its wall" ]] || return 1
  [[ "$(jq -r --arg n "$name" '.agents[$n].rotation.balance // false' <<<"$reg" 2>/dev/null)" == "true" ]] || return 1
  local fleet=false
  (( ${_HB_BALANCE_TICK_MOVED:-0} )) && fleet=true
  out=$(JSON_MODE=1 with_registry_lock rotation_balance_rotate "$name" \
      --idle="$idle" --fresh="$fresh" --new-task="$newtask" --fleet-moved="$fleet" 2>/dev/null) || return 1
  if jq -e '.ok == true and .data.rotated == true and (.data.to | type == "string") and (.data.to | length > 0)' \
      <<<"$out" >/dev/null 2>&1; then
    _HB_BOUNDARY_ROTATION_KIND="balance"
    _HB_BOUNDARY_ROTATION_REASON=$(jq -r '.data.reason // ""' <<<"$out")
    _HB_BOUNDARY_ROTATION_FROM=$(jq -r '.data.from // ""' <<<"$out")
    _HB_BOUNDARY_ROTATION_TO=$(jq -r '.data.to // ""' <<<"$out")
    _HB_BOUNDARY_ROTATION_FROM7=$(jq -r '.data.fromSeven // "?"' <<<"$out")
    _HB_BOUNDARY_ROTATION_TO7=$(jq -r '.data.toSeven // "?"' <<<"$out")
    _HB_BALANCE_TICK_MOVED=1
    return 0
  fi
  _HB_BOUNDARY_ROTATION_REASON="current account is not near its wall; balance: $(jq -r '.data.reason // "no verdict"' <<<"$out" 2>/dev/null)"
  return 1
}

# DIVE-3218 — consume the nudge count. Called once per delivered nudge, straight
# after _hb_mark_run, with the post-increment count.
#
# TWO RUNGS, deliberately mirroring the DIVE-2853 recurring-stall ladder rather
# than inventing a second shape: surface-then-change-hands, once per row each,
# stamped in the ROW so the throttle survives a registry prune. What differs is
# only what the two ladders can read — 2853 keys on HOURS since materialisation
# for a beat whose later slots are being eaten by skip-if-open; this one keys on
# COUNT of fruitless wakes for any standard row, and the two predicates cannot
# see each other's rows.
#
#   RUNG 1, at N: escalate once (existing `task escalate` semantics — one
#   priority band, capped at urgent, pings the owner) and write a dated line into
#   the body. Escalation alone is a weak lever on a row that is already urgent —
#   that is precisely why the body note is not optional.
#
#   RUNG 2, at 2N: change hands, or park with a wake date. Reassign to a FREE
#   agent (never the current assignee — handing the row back to the party whose
#   not-starting-it IS the fault is the no-op this rung exists to stop — and
#   never the row's own verifier, the DIVE-3097 guard, since that manufactures
#   the assignee==verifier shape by heartbeat). Lane first: a free agent under
#   the same org parent, then any free agent. If nobody is free, PARK with a wake
#   date so the row stops being nudged until then.
#
# NEVER CANCEL, and this is where the ladder parts company with DIVE-2853's
# fallback. That one cancels because an open recurring instance SUPPRESSES every
# later slot of its beat, so leaving it open is an ongoing outage. A standard row
# suppresses nothing; it is merely starved. A starved row is not an unwanted row,
# and auto-cancelling one would destroy work lodar asked for on the evidence that
# nobody got to it.
# DIVE-3218 (main, 2026-08-11) — the SIBLING of the unanswered-gate hold.
#
# `_hb_nudge_enforce` reads the priority band, the row's own stamps and the gate
# hold. It reads NOTHING about the assignee's SEAT — so a seat working a
# deliberate multi-row order accumulates nudges on rows 2..N BY CONSTRUCTION,
# precisely because it is productively working row 1. At the `high` default of 8
# those rows get reassigned out from under a seat doing exactly what it was told.
# Measured, not hypothetical: two such notices fired on quinn's DIVE-3229 and
# DIVE-3238 on the morning of 2026-08-11, both actively planned in an order main
# had given them.
#
#   "A row waiting on an unanswered human gate is not starved — the wait is on a
#    person." Its sibling: a row waiting behind its own assignee's OTHER work is
#   not starved either — the wait is on a QUEUE.
#
# NO NEW SIGNAL. The question is answerable from rows this function already
# reaches: did this seat advance ANYTHING between rung 1 firing and now? Two
# independent readings, OR'd, because each covers the other's blind spot.
#
# THE TRAP THAT MAKES THE NAIVE VERSION USELESS: the engine's own writes are
# attributed to the SEAT, so "any row of this assignee changed" is true even for
# a seat that is completely dead.
#   * rung 1 stamps `updated_at` on THIS row, and on every OTHER row of the same
#     seat it fires on -> exclude $tid, and exclude rows carrying an engine
#     nudge stamp inside the same window.
#   * lifecycle_events rows written when the DISPATCHER claims a row carry
#     `authority='dispatcher'` and the SEAT'S OWN NAME as `actor` (measured:
#     olivia/dev/ops/quinn all appear this way). That is the engine claiming on
#     the seat's behalf, NOT seat work -> excluded, together with 'heartbeat'.
#     Measured on the live board 2026-08-11: zero seat events carry
#     authority='heartbeat', so that exclusion costs nothing real.
#
# FAILS TOWARD HOLD, DELIBERATELY. An unreadable store, a missing column or a
# missing lifecycle_events table yields "" from `db`, which reads as "no evidence
# of advance" -> the ladder still fires. So the TASKS reading is primary (its
# columns are the ones this function already selects) and the ledger reading only
# WIDENS the hold; a store without lifecycle_events degrades to the tasks reading
# rather than to a hold that silently never holds.
_hb_seat_advanced() {
  local name="$1" tid="$2" since="$3" asg="${4:-}"
  [[ -n "$since" ]] || return 1
  [[ "${tid:-}" =~ ^[0-9]+$ ]] || return 1
  local seats hit=""
  seats="$(sqlq "$name")"
  [[ -n "$asg" && "$asg" != "$name" ]] && seats="${seats},$(sqlq "$asg")"

  # (A) TASKS — "closed, delivered, rejected or updated any row in that window".
  # `updated_at` is the broad one and the only one that catches a body note, so it
  # is what we read; the engine-stamp exclusion is what keeps it honest.
  # DIVE-5896: a recurring TEMPLATE is never work a seat did. The scheduler's
  # skip stamp (last_skipped_at, "open instance") bumps its updated_at through
  # tasks_touch_au, so a stalled instance's own template held rung 2 forever.
  hit=$(db "SELECT 1 FROM tasks
             WHERE assignee IN (${seats})
               AND id <> ${tid}
               AND COALESCE(kind,'') <> 'recurring'
               AND COALESCE(updated_at,'') > $(sqlq "$since")
               AND NOT (COALESCE(nudge_escalated_at,'') > $(sqlq "$since")
                     OR COALESCE(nudge_parked_at,'')    > $(sqlq "$since"))
             LIMIT 1;" 2>/dev/null || echo "")
  [[ -n "$hit" ]] && return 0

  # (B) LEDGER — catches seat work that leaves no `updated_at` of its own,
  # including work on THIS row. Absent table => "" => contributes nothing.
  hit=$(db "SELECT 1 FROM lifecycle_events
             WHERE actor IN (${seats})
               AND actor <> 'task-engine'
               AND authority NOT IN ('heartbeat','dispatcher')
               AND ts > $(sqlq "$since")
             LIMIT 1;" 2>/dev/null || echo "")
  [[ -n "$hit" ]] && return 0
  return 1
}

# DIVE-9183 — the start of the window the rung-2 sibling hold reads: the time
# this row was last handed to the seat BEFORE the current wake, floored at rung 1.
#
# Read from `runs`, NOT from lifecycle_events: the dispatcher's task.started emit
# keys its idem on the task (_hb_claim_task), so the ledger holds the FIRST claim
# only and "the second-newest task.started" does not exist. Every dispatcher
# claim opens a run (run_open, after the reclaim closed the previous one), so
# runs.started_at is one row per hand-out. Strictly before the row's own
# started_at excludes the run this wake's claim just opened; a NULL started_at
# (the claim did not land) falls back to now, i.e. the newest run.
#
# Only ever NARROWS the old window: max(esc_at, previous hand-out). No run
# history (a pre-runs store, an unreadable table) => esc_at, the old behaviour.
_hb_rung2_since() {
  local tid="$1" esc_at="$2" name="$3" asg="${4:-}" seats prev=""
  [[ "${tid:-}" =~ ^[0-9]+$ ]] || { printf '%s' "$esc_at"; return 0; }
  seats="$(sqlq "$name")"
  [[ -n "$asg" && "$asg" != "$name" ]] && seats="${seats},$(sqlq "$asg")"
  prev=$(db "SELECT COALESCE(MAX(started_at),'') FROM runs
              WHERE task_id=${tid} AND agent IN (${seats})
                AND started_at < COALESCE((SELECT started_at FROM tasks WHERE id=${tid}), datetime('now'));" 2>/dev/null || echo "")
  if [[ -n "$prev" && "$prev" > "$esc_at" ]]; then printf '%s' "$prev"; else printf '%s' "$esc_at"; fi
}

# DIVE-11016 — what the owner reads when the ladder gives a stalled step up: the
# decision, in a person's words (no ident, no priority band, no machinery). The
# two shapes are the two the customer named: a step not picked up, and one
# picked up and left. Each names who has it and the choices that end the wait.
_hb_stall_ask() { # <unstarted|stopped> <agent> [reminders]
  local who="${2:-an agent}"
  case "$1" in
    unstarted) printf '%s has not started this step after %s reminders. What should happen: give it to someone else, change it, or drop it? Answer here, or open Tasks in the app.' "$who" "${3:-several}" ;;
    *)         printf '%s started this step twice and stopped both times without finishing. What should happen: try it again, give it to someone else, or drop it? Answer here, or open Tasks in the app.' "$who" ;;
  esac
}

_hb_nudge_enforce() {
  local name="$1" tid="$2" tident="$3" nudge_n="$4"
  [[ "${nudge_n:-}" =~ ^[0-9]+$ ]] || return 0
  [[ "${tid:-}" =~ ^[0-9]+$ ]] || return 0

  local band n
  band=$(db "SELECT COALESCE(NULLIF(priority,''),'medium') FROM tasks WHERE id=${tid};" 2>/dev/null || echo "medium")
  [[ -n "$band" ]] || band="medium"
  n=$(_hb_nudge_enforce_after "$band")
  (( nudge_n >= n )) || return 0

  local stamps esc_at="" esc_n="" park_at="" asg="" ver=""
  stamps=$(db "SELECT COALESCE(nudge_escalated_at,'')||x'1f'||COALESCE(nudge_escalated_n,'')||x'1f'||COALESCE(nudge_parked_at,'')||x'1f'||COALESCE(assignee,'')||x'1f'||COALESCE(verifier,'')
               FROM tasks WHERE id=${tid};" 2>/dev/null || echo "")
  [[ -n "$stamps" ]] || return 0
  IFS=$'\x1f' read -r esc_at esc_n park_at asg ver <<<"$stamps"
  [[ "$esc_n" =~ ^[0-9]+$ ]] || esc_n=0

  local today; today=$(date -u +%Y-%m-%d)

  # ---- RUNG 2 --------------------------------------------------------------
  # ALWAYS behind rung 1, and keyed to the count rung 1 fired at rather than to
  # 2*N recomputed now: rung 1 ESCALATES, escalation raises the band, and a higher
  # band has a SMALLER N — so a row escalated at the `high` threshold of 16 is
  # already past an `urgent` 2N of 16 and both rungs would fire on one wake, which
  # is not a ladder. One rung per wake, and rung 2 means "a further N fruitless
  # wakes after we escalated and said so in the body".
  #
  # DIVE-9183: the per-task counter RESTARTS whenever the row leaves todo between
  # two marks (an unpark, a gate-ttl return), while esc_n keeps the count rung 1
  # fired at, days ago. nudge_n < esc_n can only mean a restart, and then every
  # one of those nudge_n wakes came after rung 1 — so the base is 0, not esc_n.
  # Measured on teal-fox: restarted at 1, esc_n=16, rung 2 armed only at #24.
  local base="$esc_n"
  (( nudge_n < esc_n )) && base=0
  if [[ -n "$esc_at" ]] && (( nudge_n >= base + n )) && [[ -z "$park_at" ]]; then
    # A row waiting on an UNANSWERED HUMAN GATE is not starved — the wait is on a
    # person, and its nudges are the gate's own renag. NEITHER rung-2 lever
    # applies: parking over a gate destroys it (DIVE-1453) and reassigning it
    # only moves a row the new hands cannot act on either. Hold, say nothing, and
    # leave the counter alone — we did not act, so nothing may read as if we had.
    if [[ -n "$(db "SELECT 1 FROM tasks WHERE id=${tid} AND need_type IS NOT NULL AND need_answered_at IS NULL;" 2>/dev/null || echo "")" ]]; then
      _hb_log "[nudge-enforce] ${tident} rung 2 HELD: unanswered human gate — not starvation; nothing written, nothing sent, counter left intact"
      return 0
    fi

    # SIBLING HOLD (DIVE-3218, main 2026-08-11). A row waiting behind its own
    # assignee's OTHER work is queued, not starved — the wait is on a queue, and
    # neither rung-2 lever addresses a queue. Reassigning it takes a row off a
    # seat that is demonstrably working and hands it to one that is merely idle.
    # Same discipline as the gate hold above: hold, log, write nothing, send
    # nothing, and leave the counter alone — we did not act, so nothing may read
    # as if we had. Logged rather than silent because a silent hold is
    # indistinguishable from a ladder that never armed.
    #
    # DIVE-9183: the window is THIS stuck stretch, not "since rung 1". Rung 1 is
    # once per row and never cleared, so a row escalated days ago was held by
    # any row the seat touched at any point since — teal-fox handed one urgent
    # row to an idle seat 27 times in 16h while this hold cited 11-19. `since` is
    # the previous hand-out of this row to this seat (see _hb_rung2_since), so a
    # seat busy elsewhere still holds, and a seat that idled on it does not.
    local since
    since=$(_hb_rung2_since "$tid" "$esc_at" "$name" "$asg")
    if _hb_seat_advanced "$name" "$tid" "$since" "$asg"; then
      _hb_log "[nudge-enforce] ${tident} rung 2 HELD: assignee '${asg:-$name}' advanced other rows since this row was last handed to it (${since}; rung 1 ${esc_at}) — queued behind its own work, not starved; nothing written, nothing sent, counter left intact"
      return 0
    fi

    local free="" target="" cand lane cand_lane applied=0
    lane=$(db "SELECT COALESCE(reports_to,'') FROM agents_org WHERE name=$(sqlq "$name");" 2>/dev/null || echo "")
    if free=$(_hb_free_agents 2>/dev/null); then
      while IFS= read -r cand; do
        [[ -n "$cand" ]] || continue
        [[ "$cand" == "$name" ]] && continue
        [[ -n "$asg" && "$cand" == "$asg" ]] && continue
        [[ -n "$ver" && "$cand" == "$ver" ]] && continue
        if [[ -n "$lane" ]]; then
          cand_lane=$(db "SELECT COALESCE(reports_to,'') FROM agents_org WHERE name=$(sqlq "$cand");" 2>/dev/null || echo "")
          if [[ "$cand_lane" == "$lane" ]]; then target="$cand"; break; fi
        fi
        [[ -z "$target" ]] && target="$cand"
      done <<<"$free"
    else
      # An unreadable registry is not evidence that nobody is free. Fall through
      # to the park rung rather than reassigning on an unread fleet — the park is
      # reversible and dated, a wrong reassignment is neither.
      _hb_log "[nudge-enforce] ${tident} registry unreadable — no reassignment attempted; parking instead"
    fi

    if [[ -n "$target" ]]; then
      # ACT FIRST, NARRATE ONLY WHAT LANDED. This UPDATE is GUARDED; when the
      # guard matches zero rows the row is unchanged, and a body note, a ping and
      # a ledger event emitted ahead of it are a lie told to the one reader with
      # no other memory. On a design whose load-bearing half IS the body
      # write-back, a false note is worse than no note. changes() is read in the
      # SAME sqlite3 connection as the UPDATE — a second `db` invocation would
      # report on its own statement, not this one.
      # `nudge_parked_at IS NULL` is the ONCE-PER-ROW clause, and it belongs here
      # rather than in the `[[ -z "$park_at" ]]` pre-read above. The pre-read is
      # an optimisation: it is taken from a stamps SELECT that a concurrent tick
      # can have run before either caller wrote, so both see empty and both
      # proceed. A status-only guard cannot refuse the second one — reassign does
      # not change status, so changes() is 1 for both and the row changes hands
      # twice with two identical notes on the artifact this design calls
      # load-bearing. With the latch column in the WHERE, changes()==0 IS the
      # second caller's refusal and the branch below already does the right thing.
      applied=$(db "UPDATE tasks SET assignee=$(sqlq "$target"), nudge_parked_at=datetime('now'), updated_at=datetime('now')
          WHERE id=${tid} AND status IN ('todo','in_progress')
            AND nudge_parked_at IS NULL;
          SELECT changes();" 2>/dev/null || echo 0)
      [[ "$applied" =~ ^[0-9]+$ ]] || applied=0
      if (( applied == 0 )); then
        _hb_log "[nudge-enforce] ${tident} rung 2 reassign REFUSED by its own guard (row not todo/in_progress, or nudge_parked_at already set by a concurrent tick) — this caller wrote nothing and sent nothing"
        return 0
      fi
      _hb_row_note "$tid" "[${today}] nudge-enforcement (DIVE-3218): REASSIGNED ${asg:-unassigned} -> ${target} after ${nudge_n} heartbeat nudges (>= 2x the ${band} threshold of ${n}) produced no state change. Each of those nudges was a full fresh-context session that read this row and did not start it, so this is a hand-off, not a reprimand: whatever stopped ${asg:-the previous assignee} is not something another nudge to them can clear. ${target}: if you also decide NOT to start this, write WHY into this body before you exit — that sentence is the only memory the next seat has."
      with_registry_lock _hb_clear_nudge "$name" "$tid" >/dev/null 2>&1 || true
      ( _5DIVE_SYSTEM_NOTICE=1 cmd_send "$target" --from="task-engine" \
          --message="🔁 ${tident} has been REASSIGNED to you by nudge enforcement: it was nudged ${nudge_n}x at '${asg:-unassigned}' with no state change (DIVE-3218). The reason is written into the row body — read it, then \`5dive task start ${tident}\`. If you decide not to start it, write why into the body rather than leaving it to be re-derived." ) >/dev/null 2>&1 || true
      [[ -n "$asg" ]] && ( _5DIVE_SYSTEM_NOTICE=1 cmd_send "$asg" --from="task-engine" \
          --message="🔁 ${tident} has been moved OFF you to '${target}' — ${nudge_n} nudges, no state change (DIVE-3218). Nothing for you to do; if you were mid-thought on it, say so to ${target} rather than both starting it." ) >/dev/null 2>&1 || true
      ledger_emit "task.nudge_enforced" ident="$tident" task_id="$tid" \
        actor="task-engine" authority="heartbeat" \
        detail="rung2 reassign ${asg:-unassigned}->${target} after ${nudge_n} nudges (band ${band}, N=${n})" || true
      _hb_log "[nudge-enforce] ${tident} nudged ${nudge_n}x (band ${band}, N=${n}) -> REASSIGNED ${asg:-unassigned} -> ${target}, reason written to body"
    else
      local wake_days=1
      # Same discipline as the reassign branch above: the park UPDATE carries the
      # DIVE-1453 gate guard AND a status guard, either of which can match zero
      # rows. Run it, confirm it moved a row, and only then write the body note,
      # ping the assignee and emit the ledger event. The gate clause is redundant
      # with the hold at the top of rung 2 and stays anyway — it is the guard that
      # protects a live human gate, and it should not depend on a caller's
      # pre-check to be correct.
      applied=$(db "UPDATE tasks SET status='blocked', parked_at=datetime('now'),
                           park_reason=$(sqlq "parked by nudge enforcement (DIVE-3218): ${nudge_n} nudges at '${asg:-unassigned}' with no state change and no free agent to reassign to; auto-unparks on wake_at"),
                           wake_at=datetime('now','+${wake_days} day'),
                           nudge_parked_at=datetime('now'), updated_at=datetime('now')
          WHERE id=${tid} AND status IN ('todo','in_progress')
            AND NOT (need_type IS NOT NULL AND need_answered_at IS NULL)
            AND nudge_parked_at IS NULL;
          SELECT changes();" 2>/dev/null || echo 0)
      [[ "$applied" =~ ^[0-9]+$ ]] || applied=0
      if (( applied == 0 )); then
        _hb_log "[nudge-enforce] ${tident} rung 2 park REFUSED by its own guard (live human gate, row not todo/in_progress, or nudge_parked_at already set by a concurrent tick) — this caller wrote nothing and sent nothing"
        return 0
      fi
      _hb_row_note "$tid" "[${today}] nudge-enforcement (DIVE-3218): PARKED for ${wake_days}d after ${nudge_n} heartbeat nudges (>= 2x the ${band} threshold of ${n}) produced no state change, and no free agent was available to hand it to. NOT cancelled and NOT unwanted — parking only stops the wakes, which were costing a full fresh-context session each and buying nothing. It auto-unparks to todo on its wake date. Whoever picks it up next: if you decide not to start it, write WHY into this body before you exit."
      with_registry_lock _hb_clear_nudge "$name" "$tid" >/dev/null 2>&1 || true
      [[ -n "$asg" ]] && ( _5DIVE_SYSTEM_NOTICE=1 cmd_send "$asg" --from="task-engine" \
          --message="⏸ ${tident} has been PARKED for ${wake_days}d by nudge enforcement — ${nudge_n} nudges, no state change, no free agent to hand it to (DIVE-3218). It is not cancelled; it auto-unparks to todo on its wake date. The reason is in the row body. If it should come back sooner, \`5dive task start ${tident}\` unparks it." ) >/dev/null 2>&1 || true
      ledger_emit "task.nudge_enforced" ident="$tident" task_id="$tid" \
        actor="task-engine" authority="heartbeat" \
        detail="rung2 park +${wake_days}d after ${nudge_n} nudges, no free agent (band ${band}, N=${n})" || true
      _hb_log "[nudge-enforce] ${tident} nudged ${nudge_n}x (band ${band}, N=${n}), no free agent -> PARKED +${wake_days}d, reason written to body"
    fi
    return 0
  fi

  # ---- RUNG 1 --------------------------------------------------------------
  if [[ -z "$esc_at" ]]; then
    # Same act-then-narrate order as rung 2, for the same reason. The latch is
    # stamped FIRST, under the one guard that can refuse it, so a closed row
    # (nothing left to escalate) is never told in its own body that it was.
    # `nudge_escalated_at IS NULL` is what makes "once per row" a FACT rather than
    # a hope. The `[[ -z "$esc_at" ]]` above is a stale pre-read: cron starts tick
    # N+1 while N is still running (src/cmd_heartbeat.sh:4 — one host cron, no
    # flock, and a tick runs long whenever a relay seat never shows a prompt), so
    # two callers read the same empty stamp and a status-only guard says 1 to
    # both. Measured on a fixture, 5 runs of 5: a `low` row went low -> HIGH (two
    # escalations, medium skipped), TWO identical dated notes in the body, two
    # ledger events, and nudge_escalated_n — the number rung 2's threshold is
    # keyed to — set by whichever write won. Put the latch column in the WHERE
    # clause that sets it and changes()==0 becomes the second caller's refusal.
    local applied1
    applied1=$(db "UPDATE tasks SET nudge_escalated_at=datetime('now'), nudge_escalated_n=${nudge_n}, updated_at=datetime('now')
                   WHERE id=${tid} AND status IN ('todo','in_progress')
                     AND nudge_escalated_at IS NULL;
                   SELECT changes();" 2>/dev/null || echo 0)
    [[ "$applied1" =~ ^[0-9]+$ ]] || applied1=0
    if (( applied1 == 0 )); then
      _hb_log "[nudge-enforce] ${tident} rung 1 REFUSED by its own guard (row not todo/in_progress, or nudge_escalated_at already set by a concurrent tick) — this caller wrote nothing; the latch is whatever the winning caller left"
      return 0
    fi
    ( cmd_task_escalate "$tid" --from=heartbeat \
        --ask="$(_hb_stall_ask unstarted "${asg:-$name}" "$nudge_n")" ) >/dev/null 2>&1 || true
    # Re-read the band AFTER escalating, for two reasons. (a) The note must state
    # what actually happened: `task escalate` is capped at urgent, so on an
    # already-urgent row it is a no-op and this note is the whole lever — say so
    # rather than claiming a bump that did not occur. (b) The wake number the note
    # promises must be the one rung 2 fires on: rung 2 recomputes N from the
    # RAISED band, and a higher band carries a SMALLER N, so the pre-escalation N
    # promised 32 where the code fires at 24.
    local band2 n2 rung1_did
    band2=$(db "SELECT COALESCE(NULLIF(priority,''),'medium') FROM tasks WHERE id=${tid};" 2>/dev/null || echo "$band")
    [[ -n "$band2" ]] || band2="$band"
    n2=$(_hb_nudge_enforce_after "$band2")
    if [[ "$band2" == "$band" ]]; then
      rung1_did="the row was ALREADY ${band} and escalation is capped there, so this written note is the only lever this rung has"
    else
      rung1_did="ESCALATED ${band} -> ${band2}"
    fi
    _hb_row_note "$tid" "[${today}] nudge-enforcement (DIVE-3218): ${rung1_did} — after ${nudge_n} heartbeat nudges (>= the ${band} threshold of ${n}) with no state change. Every one of those was a full fresh-context session that woke on this row, decided not to start it, and left no record of deciding — so the same conclusion was re-derived from zero each time. IF YOU WAKE ON THIS ROW AND DECIDE NOT TO START IT, WRITE WHY HERE before you exit; an unwritten decision is re-paid in full at the next wake. At $(( nudge_n + n2 )) nudges this row is reassigned or parked automatically."
    ledger_emit "task.nudge_enforced" ident="$tident" task_id="$tid" \
      actor="task-engine" authority="heartbeat" \
      detail="rung1 escalate ${band}->${band2} after ${nudge_n} nudges (band ${band}, N=${n}); rung 2 at $(( nudge_n + n2 ))" || true
    _hb_log "[nudge-enforce] ${tident} nudged ${nudge_n}x (band ${band}, N=${n}) -> rung 1 (${band}->${band2}), reason written to body; rung 2 at $(( nudge_n + n2 ))"
  fi
  return 0
}

# Increment + return this task's consecutive-reap count, stored in the registry
# under .agents[<name>].heartbeat.reaps (parallel to .nudges). Pruned to the
# agent's still-open tasks, so a task that completes (or a relisted id) starts
# fresh. Must run under with_registry_lock, like _hb_mark_run.
_hb_mark_reap() {
  local name="$1" task_id="$2"
  local reg; reg=$(registry_read)
  local open_ids
  open_ids=$(db "SELECT id FROM tasks WHERE assignee=$(sqlq "$name") AND status IN ('todo','in_progress','blocked') AND kind='standard';" 2>/dev/null              | jq -R 'select(length>0)|tonumber' | jq -cs '.' 2>/dev/null) || open_ids=""
  [[ -n "$open_ids" ]] || open_ids="[]"
  reg=$(echo "$reg" | jq --arg n "$name" --arg tid "$task_id" --argjson open "$open_ids" '
    .agents[$n].heartbeat.reaps = (
      ((.agents[$n].heartbeat.reaps // {})
        | with_entries(select((.key|tonumber) as $k | $open | index($k) != null)))
      | .[$tid] = ((.[$tid] // 0) + 1)
    )')
  echo "$reg" | registry_write
  jq -r --arg n "$name" --arg tid "$task_id" '.agents[$n].heartbeat.reaps[$tid] // 0' <<<"$reg"
}

# DIVE-1486 — a cheap content fingerprint of an agent's tmux pane, used to tell an
# attached-but-idle "active" reading (pane frozen, zero output) apart from a
# genuinely mid-turn one (pane streaming). Echoes an md5 of the current pane, or
# empty if the pane can't be captured (dead/absent session) — callers treat empty
# as "no progress signal" and fall back to their existing behaviour.
_hb_pane_fingerprint() {
  local name="$1" user="agent-$1" out
  out=$(sudo -u "$user" tmux capture-pane -p -t "agent-${name}" 2>/dev/null) || { printf ''; return; }
  printf '%s' "$out" | md5sum 2>/dev/null | cut -d' ' -f1
}

# DIVE-1486 — increment + return this agent's consecutive active-defer count,
# stored in the registry under .agents[<name>].heartbeat.activeDefer = {fp,n}
# (parallel to .nudges / .reaps). The count advances ONLY while the pane
# fingerprint is unchanged from the prior deferred tick (zero output progress);
# any change — real streaming output, or a wake landing — resets it to 1, so a
# working agent never climbs to the escalation ceiling. An empty fingerprint
# (uncapturable pane) can't prove no-progress, so it also resets to 1 rather than
# advancing (fail-safe: never force-nudge on a missing signal). Must run under
# with_registry_lock, like _hb_mark_run / _hb_mark_reap.
_hb_mark_active_defer() {
  local name="$1" fp="$2"
  local reg; reg=$(registry_read)
  local prev_fp prev_n n
  prev_fp=$(jq -r --arg n "$name" '.agents[$n].heartbeat.activeDefer.fp // ""' <<<"$reg")
  prev_n=$(jq -r --arg n "$name" '.agents[$n].heartbeat.activeDefer.n // 0' <<<"$reg")
  [[ "$prev_n" =~ ^[0-9]+$ ]] || prev_n=0
  if [[ -n "$fp" && "$fp" == "$prev_fp" ]]; then
    n=$(( prev_n + 1 ))
  else
    n=1
  fi
  # DIVE-3503: MERGE, do not replace. This ran every deferred tick and a bare
  # `= {fp,n}` would drop .escFp — the record of what the last force-nudge was
  # aimed at — one tick after the escalation wrote it, so the repeat-detection
  # below could never see a match and the honest-escalation path would be dead
  # code that always read "fresh episode".
  reg=$(echo "$reg" | jq --arg n "$name" --arg fp "$fp" --argjson c "$n" '
    .agents[$n].heartbeat.activeDefer = ((.agents[$n].heartbeat.activeDefer // {}) + {fp:$fp, n:$c})')
  echo "$reg" | registry_write
  printf '%s' "$n"
}

# DIVE-4278 — record a tick that OBSERVED this seat alive WITHOUT waking it.
#
# `lastRunAt` (_hb_mark_run) is a wake receipt, and the two commonest tick
# outcomes for a working seat are not wakes: `busy — N in_progress, skip` and
# `active (mid-turn/conversation) — defer nudge this tick`. Both leave lastRunAt
# frozen, so `agent list` rendered the busiest seats as the most overdue ones —
# 4 of 4 seats flagged and 0 stalled on lodar's box during the v0.31.0 shakedown,
# including a seat the same tick had just logged as mid-turn.
#
# So the tick writes down what it saw, in its own words. The heartbeat is the
# right (and only) writer: it runs as root, and the registry is 640 root:claude —
# a seat cannot stamp its own liveness here even if we asked it to.
#
# This must never do the opposite job: it is POSITIVE evidence only, it is never
# cleared to accuse a seat, and `agent list` only consults it inside the same 2x
# window the age is judged against. A seat nobody observed simply has no stamp
# and is judged exactly as it was before this shipped.
#
# Best-effort and non-fatal: a failed stamp costs a false OVERDUE next tick, and
# must never abort a dispatch tick. Must run under with_registry_lock, like
# _hb_mark_run / _hb_mark_active_defer.
_hb_mark_seen() { # <name> <now> <why>
  local name="$1" now="$2" why="$3"
  local reg; reg=$(registry_read) || return 0
  # Only for a seat that HAS a heartbeat block — never conjure one, or an
  # un-enrolled seat grows a half-object that reads as enrolled elsewhere.
  reg=$(echo "$reg" | jq --arg n "$name" --argjson t "$now" --arg w "$why" '
    if .agents[$n].heartbeat then
      .agents[$n].heartbeat.lastSeenAt = $t
      | .agents[$n].heartbeat.lastSeenWhy = $w
    else . end') || return 0
  echo "$reg" | registry_write || return 0
}

# DIVE-8324 — the ONE line a tick logs when it stepped over held candidates,
# naming ONLY the guards that actually held something, each with its OWN exits.
#
# This used to be a fixed sentence: "tier guard held all N runnable todo(s) ...
# exits: task assign ...", printed whichever guard did the holding. Since the
# DIVE-4430 pacing floor joined the same candidate loop, that sentence blamed
# every pace hold on the tier guard and advised a reassignment that cannot lift
# a pace hold. Measured on chill-gorge 2026-11-13: 988 such lines since
# 2026-09-24, every one sharing its tick with a pacing-floor HELD line for the
# same seat, and ZERO sandboxed or tier-NOT-MEASURED holds in the whole log.
#
# Each exit lives on a `printf` line on purpose:
# tests/heartbeat_hold_remedy_and_stranded_seat_unit.sh scans every _hb_log /
# printf line of this file for `5dive <verb> <sub>` and checks each against the
# CLI's own --help. A plain assignment would hide the advice from that scan.
#
# _hb_held_line <name> <all|scancap|partial> <cand_n> <n_tier> <n_unmeasured> <n_pace> [<woke-ident>]
_hb_held_line() {
  local name="$1" mode="$2" cand_n="$3" nt="${4:-0}" nu="${5:-0}" np="${6:-0}" woke="${7:-}"
  local ntier=$(( nt + nu )) held lead="" who="" exits="" g="" x
  held=$(( ntier + np ))
  if (( ntier > 0 )); then
    g="tier guard"
    if (( nt > 0 && nu > 0 )); then x="tier guard ${ntier} (${nt} SANDBOXED creator, ${nu} tier NOT MEASURED)"
    elif (( nu > 0 )); then x="tier guard ${ntier} (tier NOT MEASURED)"
    else x="tier guard ${ntier}"; fi
    who="${who:+${who}, }${x}"
    printf -v exits '%s%s' "${exits:+${exits}; }" "tier guard exits: 5dive task assign <id> <equal-or-higher-tier agent>, or 5dive heartbeat wake-task ${name} <task_id> to run one now"
  fi
  if (( np > 0 )); then
    [[ -n "$g" ]] && g="" || g="pacing floor"
    who="${who:+${who}, }pacing floor ${np}"
    printf -v exits '%s%s' "${exits:+${exits}; }" "pacing floor exits: 5dive task escalate <id> to push one row through, or raise the floor — 5dive config pace-week=<soft>/<hard> for the week, pace-5h=<pct> for the 5-hour window"
  fi
  # $g is set only when exactly ONE guard fired; then the line leads with it.
  case "$mode" in
    partial)
      if [[ -n "$g" ]]; then lead="${g} held ${held} higher-priority todo(s)"
      else lead="${held} higher-priority todo(s) held (${who:-no guard counted})"; fi
      printf '[%s] %s; waking on %s instead (DIVE-2716, DIVE-8324)\n' "$name" "$lead" "$woke"
      return 0 ;;
    scancap)
      if [[ -n "$g" ]]; then lead="${g} held all ${cand_n} candidate(s) SCANNED"
      else lead="all ${cand_n} candidate(s) SCANNED were held (${who:-no guard counted — see the HELD lines above})"; fi
      printf '[%s] %s — scan cap _HB_PICK_SCAN=%s reached, runnable rows past it were NOT examined; %s\n' \
        "$name" "$lead" "${_HB_PICK_SCAN:-?}" "${exits:-exits: see the HELD lines above}" ;;
    *)
      if [[ -n "$g" ]]; then lead="${g} held all ${cand_n} runnable todo(s)"
      else lead="all ${cand_n} runnable todo(s) held (${who:-no guard counted — see the HELD lines above})"; fi
      printf '[%s] %s — stay idle; this seat has NO runnable work until something changes; %s\n' \
        "$name" "$lead" "${exits:-exits: see the HELD lines above}" ;;
  esac
}

# DIVE-8324 — the `lastSeenWhy` an all-held tick stamps: short, because
# `agent list` shows only its first 24 characters.
_hb_held_why() {  # <n_tier> <n_unmeasured> <n_pace>
  local w=""
  (( ${3:-0} > 0 )) && w="pace"
  (( ${1:-0} + ${2:-0} > 0 )) && w="${w:+${w}+}tier"
  printf 'held (%s)' "${w:-guard}"
}

# DIVE-3503 — record the pane fingerprint an active-defer escalation FIRED ON.
# Survives _hb_clear_active_defer's counter reset on purpose: the counter is the
# episode's nudge budget, this is the evidence of what the last remedy was aimed
# at. Equality on the next escalation means the seat never completed a turn in
# between, which is the only available proof that the typed nudge did not land.
# Must run under with_registry_lock, like its siblings.
_hb_mark_escalation_fp() {
  local name="$1" fp="$2"
  [[ -n "$fp" ]] || return 0
  local reg; reg=$(registry_read)
  reg=$(echo "$reg" | jq --arg n "$name" --arg fp "$fp" '
    .agents[$n].heartbeat.activeDefer = ((.agents[$n].heartbeat.activeDefer // {}) + {escFp:$fp})')
  echo "$reg" | registry_write
}

# DIVE-1486 — clear an agent's active-defer counter once it's no longer being
# deferred (woke, went genuinely idle, or was force-nudged), so the next stall
# episode starts counting from scratch. Best-effort; must run under
# with_registry_lock.
_hb_clear_active_defer() {
  local name="$1"
  local reg; reg=$(registry_read)
  reg=$(echo "$reg" | jq --arg n "$name" 'if .agents[$n].heartbeat then del(.agents[$n].heartbeat.activeDefer, .agents[$n].heartbeat.usageHeal, .agents[$n].heartbeat.usagePress) else . end')
  echo "$reg" | registry_write
}

# DIVE-4298 -- consecutive ticks this seat has read "turn done, N background
# shells still running", stored under .agents[<name>].heartbeat.doneShells.
# Deliberately NOT the active-defer counter: that one only advances on the
# active-defer branch, which a seat holding an in_progress row never reaches
# (the busy-guard `continue`s above it). Must run under with_registry_lock.
#
# DIVE-5960: a seat with NO heartbeat block (swept by the pending-restart pass)
# keeps its counter at .agents[<name>].doneShells instead. Writing it under
# .heartbeat would create that block, and every `heartbeat != null` reader
# (`heartbeat ls`, the fleet activity probe) would then list the seat as one.
_hb_mark_done_shells() {
  local name="$1" reg prev n
  reg=$(registry_read)
  prev=$(jq -r --arg n "$name" '(.agents[$n].heartbeat.doneShells.n // .agents[$n].doneShells.n) // 0' <<<"$reg")
  [[ "$prev" =~ ^[0-9]+$ ]] || prev=0
  n=$(( prev + 1 ))
  reg=$(echo "$reg" | jq --arg n "$name" --argjson c "$n" \
        'if .agents[$n].heartbeat then .agents[$n].heartbeat.doneShells = ((.agents[$n].heartbeat.doneShells // {}) + {n:$c})
         elif .agents[$n] then .agents[$n].doneShells = {n:$c}
         else . end')
  echo "$reg" | registry_write
  printf '%s' "$n"
}

# DIVE-4298 -- the episode is over (a new turn started, or the shells exited).
_hb_clear_done_shells() {
  local name="$1" reg
  reg=$(registry_read)
  reg=$(echo "$reg" | jq --arg n "$name" 'if .agents[$n].heartbeat then del(.agents[$n].heartbeat.doneShells) else . end
                                          | if .agents[$n].doneShells then del(.agents[$n].doneShells) else . end')
  echo "$reg" | registry_write
}

# DIVE-1666 — pure matcher (unit-testable, no tmux) for the Claude Code
# USAGE/SPEND-LIMIT dialog. Requires TWO independent signature lines so ordinary
# output that merely mentions "limit" can't false-match: a HEADER line (hit your
# monthly-spend / usage / 5-hour limit, or "usage limit reached") AND an ACTION
# line ("Upgrade your plan", or "wait for … limit to reset" / "resets at|in").
# Case-insensitive and tolerant of CC copy drift across the monthly-spend and
# 5-hour variants. Callers reach this ONLY on a confirmed rc==3 "blocked" pane,
# so the pane really is parked on a dialog, not mid-turn text.
# DIVE-4206 — the "this wall names a resume time" signature, in ONE place. It is
# read by the action-line arm of _hb_pane_is_usage_limit AND by the rate-limit
# arm of _hb_wall_class, and before this row those two carried near-identical
# copies of it that had to be widened together or the seat classified
# `undetermined` while the matcher above said `wall`. Covers the pre-4206 forms
# (`resets at 4pm`, `resets in 20 minutes`) and the bare clock Claude Code
# actually prints today (`resets 4am`, `resets 11:30am`), plus `continuing
# automatically at <time>` -- the resume line of the DIVE-1666 dialog itself,
# which the supervisor's deadline parser has always read and which the action
# arm here nonetheless did not match, so `⚠ Usage limit reached · continuing
# automatically at 4pm` failed the two-signature test on its second line.
# DIVE-5837 added the DATED form the weekly wall prints, `resets Oct 9, 4pm`:
# with only the clock forms, `You've hit your weekly limit · resets Oct 9, 4pm
# (UTC)` matched the header and no action line, so a walled seat read as idle.
_HB_RESET_TIME_RE='resets? (at |in )|resets? [0-9]{1,2}([:.][0-9]{2})? ?[ap]\.?m|resets? [a-z]{3}[a-z]*\.? [0-9]{1,2},? (at )?[0-9]{1,2}([:.][0-9]{2})? ?[ap]\.?m|continuing automatically at '

_hb_pane_is_usage_limit() {
  local pane="$1"
  # DIVE-3465 widened the HEADER alternation to the weekly/daily variants. It was
  # written when the only walls in evidence were "monthly spend" and "5-hour", so
  # a seat parked on "You've hit your weekly limit" (rolling) or "your weekly
  # spend limit" (a ceiling) matched NOTHING here: the DIVE-1666 self-heal never
  # fired on it and the classifier below never got to see it. The two-signature
  # discipline is unchanged, so this does not widen the false-match surface -- a
  # header line on its own still does not match (asserted in both harnesses).
  # DIVE-4206 added `session` to the header and a bare `resets <time>` to the
  # action line. The banner Claude Code prints today is ONE line carrying both
  # signatures — `You've hit your session limit · resets 4am (UTC)` — and it
  # matched NEITHER: `session limit` is absent from the header alternation, and
  # the action arm demanded the word `at` or `in` after `resets`, which this
  # copy does not print. Both signatures are still required, so the widening
  # does not weaken the two-signature discipline that stops ordinary output
  # mentioning "limit" from false-matching (asserted in both harnesses).
  grep -qiE 'hit your ((monthly|weekly|daily)([ -]?spend)?|usage|session|5[ -]?hour) limit|usage limit reached|reached your .* limit|limit reached' <<<"$pane" || return 1
  # DIVE-4171 added `upgrade to pro` to the ACTION alternation. codex's wall is
  # one line carrying both signatures -- `Codex could not complete this turn:
  # You've hit your usage limit. Upgrade to Pro` -- and after DIVE-4206 widened
  # the header arm it matched the header and FAILED here: every action phrasing
  # in the list is Claude Code's copy ("Upgrade your plan"), and codex names the
  # plan instead of the verb's object. So a walled codex seat read as "not a
  # wall" to every caller of this matcher (`_hb_usage_limit_frozen`, and
  # `_hb_wall_class` which short-circuits on it), while the SUPERVISOR's own
  # pattern matched the same line -- two instruments disagreeing about one pane.
  # Two-signature discipline is unchanged: this is still the action arm, and a
  # header line alone still does not match (asserted in tests/heartbeat_codex_wall_unit.sh).
  # DIVE-5837 added `/upgrade to increase your usage limit`, the second line of
  # Claude Code's weekly wall; the header line above it carries the dated reset.
  grep -qiE "upgrade your plan|upgrade to pro|/upgrade to increase your usage limit|wait for .*limit to reset|limit will reset|${_HB_RESET_TIME_RE}" <<<"$pane" || return 1
  return 0
}

# DIVE-5624 — did the seat's last turn END ON A MODEL ERROR? Pure matcher over a
# captured pane; prints the matching line (trimmed, capped) and returns 0, else 1.
#
# Measured on slate-clover (2026-10-05): every opencode call got the region
# relay's 500, the pane showed `500 Something went wrong on our side`, and box
# rows DIVE-1/DIVE-2 sat in_progress with result, gate and park reason all null.
# Rule (b) below only ever requeued such a row to todo, the next nudge hit the
# same 500, and nothing on the row said why. This is what lets rule (b) write
# the cause down instead.
#
# Only the TAIL is read (last 15 non-blank lines): an error that scrolled up
# and was followed by real work is not the state the seat stopped in. A line
# matches on a provider-error SHAPE only: a provider's own error name or copy, or
# a line that STARTS with `Error:` (after an optional pane gutter), then an HTTP
# error status and an error word. Bare status phrases are NOT matched:
# a seat's own tool output ("returned 500 Internal Server Error", curl's
# `HTTP/1.1 404 Not Found`, "test for 401 unauthorized") sits in the tail of a
# healthy idle seat all day, and parking it as "model calls failing" would put
# the wrong cause on the row — the defect this exists to fix.
# Every shape is anchored to the START of a line, after the TUI's optional
# gutter: a provider error is printed as its own line, while the same words
# mid-line are a seat's prose, a code line or a tool's output (quinn it1/it2).
# The gutter is opencode's ┃/│ and claude's ● bullet and ⎿ elbow, where claude
# prints `API Error: …` (tests/supervisor_classify_unit.sh carries the real
# line). No ✗: that is a test runner's fail mark, and `✗ API error: expected
# 200 got 500` is a test, not a model (quinn it3). `API Error:` must be followed
# by a status or claude's own failure string, so `ApiError: something` is not
# one; a bare `Error:` line counts only for the transient provider statuses
# 429/5xx, since `Error: 404 Not Found` at line start is a node throw.
# claude's arm is INVERTED (quinn it5): five rounds of word lists kept missing
# its transient strings (`Server is temporarily limiting requests`, `Connection
# to the API was lost`, `The response stalled …`), so ANY `API Error: ` line
# behind claude's ●/⎿ gutter parks, minus a denylist of the non-transient ones
# its binary prints (2.1.289): `Request was aborted` (an interrupted turn on a
# healthy seat), a 400 (a broken conversation, e.g. `400 orphaned tool_result`,
# which an hour's park and a re-wake cannot heal), the context-window and
# output-token limits, `Usage credits required`, `Could not load … credentials`,
# a safeguards flag or refusal, a removed attachment, an unsupported PDF or
# effort setting. Those need a person or a new session, not a retry.
# The opencode arm (┃/│ and a bare line, never ●/⎿) keeps the status/word list above.
_HB_GUTTER='[[:space:]]*(┃|│|●|⎿)?[[:space:]]*'
_HB_CLAUDE_GUTTER='[[:space:]]*(●|⎿)[[:space:]]*'
# The case-insensitive opencode arm sits behind opencode's own gutter only: on a
# claude pane, ●/⎿ 'API error: 500 …' or 'Error: 500 …' is a tool result or prose.
_HB_OC_GUTTER='[[:space:]]*(┃|│)?[[:space:]]*'
_HB_CLAUDE_NOT_TRANSIENT="Request was aborted|400([^0-9]|$)|The model has reached its context window|Claude's response exceeded the [0-9]+ output token|Usage credits required|Could not load .*credentials|.*safeguards flagged|.*can.t help with this|.* could not be processed and was removed|this model does not accept PDF|Effort '[^']*' isn.t available"
_hb_pane_model_error() {
  local pane="$1" kind="${2:-}" line tail15
  tail15=$(grep -v '^[[:space:]]*$' <<<"$pane" | tail -n 15) || tail15=""
  # Two arms merged back into pane order: the opencode/provider shapes are
  # case-insensitive, claude's arm is case-SENSITIVE — claude only ever prints
  # 'API Error' (Ba in its binary), so a lowercase 'API error:' behind ●/⎿ is a
  # tool result or the seat's own prose, never a model failure. `|| true` on each
  # arm: a no-match grep must not fail the pipe under pipefail.
  # The arms are chosen by SEAT TYPE ($2), not by gutter: on a claude pane only
  # the first line of a tool result carries ⎿ and every later line is plain
  # indent, which looks exactly like opencode's bare lines, so a claude seat
  # never runs the opencode arm and an opencode seat never runs claude's. An
  # empty kind (a caller that does not know) runs both.
  line=$( { [[ "$kind" == claude ]] || grep -niE "^${_HB_OC_GUTTER}(AI_APICallError|ProviderError|ProviderModelNotFound[A-Za-z]*:|API ?Error:[[:space:]]*((401|403|404|408|413|429|5[0-9]{2})([^0-9]|$)|Repeated [0-9]{3}|Request (timed out|rejected)|Connection error|overloaded|rate.?limit|timed? ?out)|((401|403|404|429|5[0-9]{2})[[:space:]]+)?Something went wrong on our side|error[[:space:]]*:[[:space:]]*(429|5[0-9]{2})([^0-9]|$).*(error|went wrong|unavailable|too many requests|overloaded|timed? ?out))" <<<"$tail15" || true
            { [[ -z "$kind" || "$kind" == claude ]] && grep -nE "^${_HB_CLAUDE_GUTTER}API Error: " <<<"$tail15"; } || true; } \
    | sort -t: -k1,1n -u | cut -d: -f2- \
    | grep -viE "^${_HB_GUTTER}API ?Error:[[:space:]]*(${_HB_CLAUDE_NOT_TRANSIENT})" \
    | tail -n 1) || return 1
  [[ -n "$line" ]] || return 1
  line=$(sed -E "s/^${_HB_GUTTER}//"'; s/^[[:space:][:punct:]]*//; s/[[:space:]]+$//; s/[[:space:]]+/ /g' <<<"$line")
  printf '%s' "${line:0:200}"
}

# DIVE-1666 — is THIS agent's session frozen on the usage-limit dialog right now?
# Scrapes the pane and applies the pure matcher above. Returns 0 (frozen on the
# usage dialog) / 1 (any other dialog, or pane uncapturable → fail-safe: treat as
# a real prompt and keep deferring, never restart on a missing signal).
_hb_usage_limit_frozen() {
  local name="$1" pane
  pane=$(_hb_pane_capture "$name") || return 1
  [[ -n "$pane" ]] || return 1
  _hb_pane_is_usage_limit "$pane"
}

# DIVE-3465 — the one place the seat's live screen is read. Split out of
# _hb_usage_limit_frozen (identical behaviour) so the wall CLASSIFIER below can
# read the same pane without a second capture, and so a harness can stub one
# function instead of shelling out to tmux. Empty output and a failed capture
# are both "no reading" — callers must treat that as COULD-NOT-DETERMINE, never
# as evidence of health.
_hb_pane_capture() {
  local name="$1"
  sudo -u "agent-${name}" tmux capture-pane -p -t "agent-${name}" 2>/dev/null
}

# --- DIVE-4298: REAP ON THE DONE LINE, not on the active-defer counter ---------
#
# `_reap_stale_shells` (src/lib/reap.sh) already exists and already knows what is
# safe to kill. Its only automatic heartbeat trigger was
# _HB_ACTIVE_DEFER_ESCALATE consecutive defers on an UNCHANGED pane -- and that
# trigger is UNREACHABLE in the shape that actually strands a seat. Measured on
# quinn, 2026-09-11: the tick alternated "active (mid-turn/conversation) --
# active-defer #1" with "busy -- 1 in_progress, skip", and the busy-guard
# `continue`s ABOVE the defer bookkeeping, so the counter never advanced past #1
# across the whole 1h20m episode. The reaper was present and could not fire.
#
# The done line is the direct signal and needs no counter reconciliation: when
# the pane has read done + "N shells still running" for
# _HB_DONE_SHELL_REAP_TICKS consecutive ticks, those shells have outlived the
# turn that spawned them. Called BEFORE the busy-guard so no branch can hide it.
#
# It only chooses WHEN to ask. Every guard that decides WHAT dies stays in
# _reap_stale_shells: the grace age, FIVEDIVE_KEEP_ALIVE, the caller's ancestors,
# kill-by-PID-never-pkill -f.
_HB_DONE_SHELL_REAP_TICKS="${HEARTBEAT_DONE_SHELL_REAP_TICKS:-2}"
[[ "$_HB_DONE_SHELL_REAP_TICKS" =~ ^[0-9]+$ ]] || _HB_DONE_SHELL_REAP_TICKS=2
# DIVE-6050: every return names its reason in _HB_SWEEP_WHY (`reaped`,
# `counting:<n>`, or a `pane:` reason) so the owed-restart pass can say why
# nothing died. The sweep itself stays quiet on those returns, as before: the
# roster loop calls it for every seat on every tick.
_HB_SWEEP_WHY=""
_hb_bg_shell_sweep() {
  local name="$1" pane n cnt reaped st native
  # DIVE-9660: a Codex seat has no Claude status line, so the done-line read
  # below never fired on it. Its native reading (DIVE-9643) says whether a turn
  # is open; that decides WHEN to ask, as the done line does for Claude.
  if [[ -z "$(_hb_claude_pid "$name" 2>/dev/null)" ]] \
     && native=$(_hb_codex_native_state "$name" 2>/dev/null); then
    _hb_codex_bg_shell_sweep "$name" "$native"
    return 0
  fi
  _HB_SWEEP_WHY="pane: could not be captured"
  pane=$(_hb_pane_capture "$name") || return 0
  [[ -n "$pane" ]] || { _HB_SWEEP_WHY="pane: empty capture"; return 0; }
  if ! _hb_pane_turn_ended "$pane"; then
    st=$(_hb_pane_status_line "$pane") || st=""
    _HB_SWEEP_WHY="pane: no finished turn on the status line (read: ${st:0:80})"
    [[ -n "$st" ]] || _HB_SWEEP_WHY="pane: no status line above the composer"
    with_registry_lock _hb_clear_done_shells "$name" >/dev/null 2>&1 || true
    return 0
  fi
  n=$(_hb_pane_bg_shells "$pane")
  if [[ -z "$n" ]]; then
    _HB_SWEEP_WHY="pane: the done line names no running shell"
    with_registry_lock _hb_clear_done_shells "$name" >/dev/null 2>&1 || true
    return 0
  fi
  cnt=$(with_registry_lock _hb_mark_done_shells "$name")
  [[ "${cnt:-0}" =~ ^[0-9]+$ ]] || { _HB_SWEEP_WHY="pane: the done-shell tick counter could not be read"; return 0; }
  _HB_SWEEP_WHY="counting:${n}:${cnt}"
  (( cnt >= _HB_DONE_SHELL_REAP_TICKS )) || return 0
  _HB_SWEEP_WHY="reaped"
  reaped=0
  if declare -F _reap_stale_shells >/dev/null 2>&1; then
    reaped=$(_reap_stale_shells "$name" --reason="the turn ended but ${n} background shell(s) outlived it across ${cnt} heartbeat ticks (DIVE-4298)" || echo 0)
  fi
  _hb_log "[$name] turn ended with ${n} background shell(s) still running for ${cnt} ticks -- reaped ${reaped:-0} stale agent shell(s) by PID (DIVE-4298)"
  with_registry_lock _hb_clear_done_shells "$name" >/dev/null 2>&1 || true
}

# DIVE-9660: the Codex half of the sweep. A Codex turn does not print a done
# line, and its long-lived commands (a unified-exec background terminal, a
# `cmd &` under `bash -lc`) do not hold the native reading busy -- the rollout
# closes the turn while they run. So: native `busy` (an open turn) never reaps
# and resets the count; native `idle` counts the agent shells the reaper would
# take (its own dry run: same class, cgroup, grace age and keep-alive guards),
# and reaps after _HB_DONE_SHELL_REAP_TICKS idle ticks with shells still there.
# Only a definite reading reaches here; no reading keeps the pane path.
_hb_codex_bg_shell_sweep() {
  local name="$1" native="$2" n cnt reaped
  if [[ "$native" != idle ]]; then
    _HB_SWEEP_WHY="native: a codex turn is open"
    with_registry_lock _hb_clear_done_shells "$name" >/dev/null 2>&1 || true
    return 0
  fi
  n=0
  if declare -F _reap_stale_shells >/dev/null 2>&1; then
    n=$(_reap_stale_shells "$name" --dry-run 2>/dev/null) || n=0
  fi
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  if (( n == 0 )); then
    _HB_SWEEP_WHY="native: codex idle, no agent shell past the reaper's grace"
    with_registry_lock _hb_clear_done_shells "$name" >/dev/null 2>&1 || true
    return 0
  fi
  cnt=$(with_registry_lock _hb_mark_done_shells "$name")
  [[ "${cnt:-0}" =~ ^[0-9]+$ ]] || { _HB_SWEEP_WHY="native: the done-shell tick counter could not be read"; return 0; }
  _HB_SWEEP_WHY="counting:${n}:${cnt}"
  (( cnt >= _HB_DONE_SHELL_REAP_TICKS )) || return 0
  _HB_SWEEP_WHY="reaped"
  reaped=$(_reap_stale_shells "$name" --reason="the codex turn ended (native idle) but ${n} agent shell(s) outlived it across ${cnt} heartbeat ticks (DIVE-9660)" || echo 0)
  _hb_log "[$name] codex turn ended with ${n} agent shell(s) still running for ${cnt} ticks -- reaped ${reaped:-0} stale agent shell(s) by PID (DIVE-9660)"
  with_registry_lock _hb_clear_done_shells "$name" >/dev/null 2>&1 || true
}

# DIVE-5960: the tick's pending-restart reap. Claude Code reports native "busy"
# while any background shell lives, and the reaper above ran only inside the
# heartbeat roster loop, so a seat with no heartbeat block and one forgotten
# shell read busy to _pending_restart_sweep forever: on teal-fox the restart was
# owed for 120h and the overdue line logged 290 times a day. So the tick hands
# each seat that owes a restart to the reaper FIRST, then the sweep reads busy.
#
# The reap lives HERE and not inside _pending_restart_sweep on purpose: that
# sweep's module is loaded by every command, and a reference to this module from
# it pulled heartbeat (and its own deps) into every `whoami` / `task ls`.
#
# Same seat filter as the sweep: a marker, a live unit, not parked. Every other
# branch there `continue`s before the busy read, so a seat it skips needs no
# reap from this pass. Native busy is still never read as idle: a row-less
# Telegram turn is mid-turn on the pane and is neither reaped nor bounced. The
# restart itself fires on a later sweep, once the busy read has seen the shell
# gone. _PR_BG_SWEPT keeps the roster loop from sweeping the seat a second time
# in the same tick (two done ticks in one would halve the grace).
_PR_BG_SWEPT=""
# DIVE-9079: the pending-restart pass summary. The "restart HELD … desiredState=
# stopped" explanation belongs to the PARKED count only — printed unconditionally
# it blamed every deferred or bounced seat on a registry/unit mismatch, and two
# canary boxes each lost a round ruling out a parked-seat regression on it. Same
# guard `5dive update`'s summary uses (src/cmd_selfupdate.sh). The `${...:-0}`
# defaults stay: see the comment at the call site.
_hb_pending_restart_summary() {
  (( ${_PR_FIRED:-0} || ${_PR_DEFERRED:-0} || ${_PR_CLEARED:-0} || ${_PR_FAILED:-0} || ${_PR_PARKED:-0} )) || return 0
  local parked="${_PR_PARKED:-0} left parked"
  (( ${_PR_PARKED:-0} )) && parked+=" (restart held until the registry and the unit agree, desiredState=stopped)"
  _hb_log "[pending-restart] pass done — ${_PR_FIRED:-0} bounced, ${_PR_DEFERRED:-0} still deferred (${_PR_OVERDUE:-0} overdue), ${_PR_CLEARED:-0} cleared, ${_PR_FAILED:-0} failed, ${parked}"
}

_hb_pending_restart_reap() {
  local dir f name
  _PR_BG_SWEPT=""
  declare -F _pending_restart_dir >/dev/null 2>&1 || return 0
  dir="$(_pending_restart_dir)"
  [[ -d "$dir" ]] || return 0
  for f in "$dir"/*; do
    [[ -f "$f" ]] || continue
    name="${f##*/}"
    _pending_restart_marked_at "$name" >/dev/null || continue
    if command -v systemctl >/dev/null 2>&1 \
       && ! systemctl is-active --quiet "5dive-agent@${name}.service" 2>/dev/null; then
      continue
    fi
    _agent_is_parked "$name" && continue
    _hb_owed_seat_reap "$name" || true
    _PR_BG_SWEPT+=" ${name} "
  done
  return 0
}

# DIVE-6050: the owed seat's reap must not hang on PANE TEXT. DIVE-5960 handed
# each owed seat to _hb_bg_shell_sweep, which reaps only when the line above the
# composer parses as "done … N shells still running". On teal-fox a line Claude
# Code 2.1.296 prints between that status line and the composer rule
# ("new task? /clear to save 310.1k tokens") broke the parse, the sweep returned
# without a word, and a 13-day-old shell held the restart for 7 days: 16
# "STILL not idle" lines per hour, and no line saying why. The status-line walk
# now skips that hint, but the next unknown line in that slot would do the same.
#
# So when the pane does not lead to a reap, an owed seat with NO open row takes a
# pane-free pass: _reap_stale_shells with a much longer grace
# (_HB_OWED_SHELL_MIN_AGE, default 24h). Every other guard still applies there:
# an agent-written `bash -c` only, inside the seat's own unit cgroup, never
# FIVEDIVE_KEEP_ALIVE, killed by PID. No turn's foreground command lives 24h.
# A pane that POSITIVELY shows a running turn (the spinner) still blocks it, so
# a row-less Telegram turn is never touched. A pane that shows nothing readable
# does not block it.
#
# One line per seat per tick, whichever way it goes, so a held restart always
# says why it is held.
_HB_OWED_SHELL_MIN_AGE="${HEARTBEAT_OWED_SHELL_MIN_AGE:-86400}"
[[ "$_HB_OWED_SHELL_MIN_AGE" =~ ^[0-9]+$ ]] || _HB_OWED_SHELL_MIN_AGE=86400

# A turn is visibly RUNNING: the spinner line ("✶ Spelunking… (1m 55s · …)", or
# an older build's "esc to interrupt") -- the two shapes _hb_agent_pane_idle
# (DIVE-5014) reads as busy. Positive evidence only; pure.
_hb_pane_turn_running() {
  local st; st=$(_hb_pane_status_line "$1") || return 1
  [[ "$st" == *"esc to interrupt"* ]] && return 0
  grep -qE '…[[:space:]]*\([0-9]+[smh]' <<<"$st"
}

_hb_owed_seat_reap() {
  local name="$1" rows pane hrs reaped
  hrs=$(( _HB_OWED_SHELL_MIN_AGE / 3600 ))
  _hb_bg_shell_sweep "$name" || true
  case "$_HB_SWEEP_WHY" in
    reaped) return 0 ;;   # the sweep logged its own line
    # DIVE-9660: a codex seat's open turn is positive evidence of work, as the
    # spinner is on a Claude pane below; the pane cannot show it, so say it here.
    "native: a codex turn is open")
      _hb_log "[$name] restart owed, shells NOT reaped: a codex turn is open (native reading) (DIVE-9660)"
      return 0 ;;
    counting:*)
      local c="${_HB_SWEEP_WHY#counting:}"
      _hb_log "[$name] restart owed: the done line names ${c%%:*} running shell(s), done-shell tick ${c#*:} of ${_HB_DONE_SHELL_REAP_TICKS} before they are reaped (DIVE-6050)"
      return 0 ;;
  esac
  rows=""
  if declare -F db >/dev/null 2>&1 && declare -F sqlq >/dev/null 2>&1; then
    rows=$(db "SELECT COUNT(*) FROM tasks WHERE assignee=$(sqlq "$name") AND status='in_progress';" 2>/dev/null) || rows=""
  fi
  if [[ ! "$rows" =~ ^[0-9]+$ ]]; then
    _hb_log "[$name] restart owed, shells NOT reaped: the board could not be read, so an open row cannot be ruled out (${_HB_SWEEP_WHY}) (DIVE-6050)"
    return 0
  fi
  if (( rows > 0 )); then
    _hb_log "[$name] restart owed, shells NOT reaped: ${rows} in_progress row(s) own the session (${_HB_SWEEP_WHY}) (DIVE-6050)"
    return 0
  fi
  pane=$(_hb_pane_capture "$name" 2>/dev/null) || pane=""
  if [[ -n "$pane" ]] && _hb_pane_turn_running "$pane"; then
    _hb_log "[$name] restart owed, shells NOT reaped: a turn is running on the pane with no row (a Telegram turn?) (DIVE-6050)"
    return 0
  fi
  reaped=0
  if declare -F _reap_stale_shells >/dev/null 2>&1; then
    reaped=$(_reap_stale_shells "$name" --min-age="$_HB_OWED_SHELL_MIN_AGE" \
      --reason="restart owed, no open row, the pane gave no reap (${_HB_SWEEP_WHY}) (DIVE-6050)" || echo 0)
  fi
  if [[ "${reaped:-0}" =~ ^[1-9][0-9]*$ ]]; then
    _hb_log "[$name] restart owed, no open row: reaped ${reaped} agent shell(s) older than ${hrs}h in the seat's own cgroup by PID, without the pane (${_HB_SWEEP_WHY}) (DIVE-6050)"
  else
    _hb_log "[$name] restart owed, no open row: no agent shell older than ${hrs}h to reap in the seat's own cgroup (${_HB_SWEEP_WHY}) (DIVE-6050)"
  fi
  return 0
}

# --- DIVE-3465: a retryable rate limit and a hard spend cap are two states -----
# _hb_pane_is_usage_limit above answers ONE question — "is this session parked on
# a wall dialog" — and it matches BOTH variants on purpose ("tolerant of CC copy
# drift across the monthly-spend and 5-hour variants"). That tolerance is exactly
# the collapse this row exists to undo, because the two walls need OPPOSITE
# responses:
#
#   rate limit (rolling 5h / 7d window)  RETRYABLE. The window rolls back on its
#       own, so press-continue / restart-and-retry is the correct answer and is
#       what DIVE-1666/DIVE-1677 built.
#   spend cap (monthly / weekly ceiling, credit balance)  NOT retryable until a
#       human raises the ceiling or billing resets. Every dispatch into it is a
#       whole session that cannot produce work: ~20 of 50 analysed sessions
#       produced nothing, DIVE-3384 was re-attempted across 15+ sessions and
#       still read `todo`, and the answer to the wall was ~30-40 `continue`s.
#
# _hb_wall_class is PURE — no tmux, no registry, no clock — so the discrimination
# that the whole fix hangs off is unit-testable on transcript text.
#
# THREE outcomes, not two. A pane that IS a wall but matches neither
# discriminator returns `undetermined` and says so. Folding "I could not tell"
# into either verdict is the class this repo keeps re-learning
# (tests/lib/grading_tree.sh, DIVE-2274, DIVE-3450's clamp) — and here it would
# fold specifically toward "retry", which is the defect itself.
#
# ORDER IS LOAD-BEARING: the monthly-spend dialog ALSO offers "Stop and wait for
# limit to reset", so if the reset-time arm were tested first every hard cap
# would read as retryable. The HEADER is the discriminator, not the action line.
_hb_wall_class() {
  local pane="$1"
  _hb_pane_is_usage_limit "$pane" || { printf 'none'; return 1; }
  if grep -qiE 'hit your (monthly|weekly|daily)[ -]?spend limit|spend limit (reached|exceeded)|credit balance is too low|insufficient_quota|purchase more credits' <<<"$pane"; then
    printf 'spend-cap'; return 0
  fi
  if grep -qiE '(5[ -]?hour|five[ -]?hour|usage|weekly|session) limit' <<<"$pane" \
     && grep -qiE "${_HB_RESET_TIME_RE}|limit will reset|try again (at|in|after)|wait for .*limit to reset" <<<"$pane"; then
    printf 'rate-limit'; return 0
  fi
  printf 'undetermined'; return 0
}

# DIVE-3465 — how often a HELD seat may be PROBED to see whether the cap lifted.
# Read this carefully: the interval decides WHEN WE LOOK. It does NOT decide when
# the hold ends. The hold is released only by an observation — a transacting peer
# on the same account, or the wall gone from the seat's own screen — never by
# elapsed time, so a cap that outlasts the interval keeps holding
# (feedback_a_pause_without_a_wake_row_outlives_its_reason). Env-overridable.
_HB_SPEND_CAP_PROBE_MIN="${HEARTBEAT_SPEND_CAP_PROBE_MIN:-20}"
[[ "$_HB_SPEND_CAP_PROBE_MIN" =~ ^[0-9]+$ ]] || _HB_SPEND_CAP_PROBE_MIN=20

# DIVE-3465 — record that this seat is behind a hard spend cap, and echo the
# running observation count. `at` is the FIRST observation (never overwritten, so
# the log can say how long the seat has been held); `lastSeenAt` is this one.
# Deliberately NOT folded into _hb_clear_active_defer's del list: that clear
# fires on any wake/recovery bookkeeping, and releasing a billing hold as a side
# effect of a counter reset is a release with no measurement behind it.
# Must run under with_registry_lock, like _hb_mark_usage_heal.
_hb_mark_spend_cap() {
  local name="$1" now="$2" reg n at
  reg=$(registry_read)
  n=$(jq -r --arg n "$name" '.agents[$n].heartbeat.spendCap.n // 0' <<<"$reg")
  [[ "$n" =~ ^[0-9]+$ ]] || n=0; n=$(( n + 1 ))
  at=$(jq -r --arg n "$name" '.agents[$n].heartbeat.spendCap.at // 0' <<<"$reg")
  [[ "$at" =~ ^[0-9]+$ ]] && (( at > 0 )) || at="$now"
  reg=$(jq --arg n "$name" --argjson at "$at" --argjson seen "$now" --argjson c "$n" '
    .agents[$n].heartbeat.spendCap = {
      at: $at, lastSeenAt: $seen, n: $c,
      probedAt: (.agents[$n].heartbeat.spendCap.probedAt // 0)
    }' <<<"$reg")
  echo "$reg" | registry_write
  printf '%s' "$n"
}

# DIVE-3465 — epoch of the FIRST spend-cap observation for this seat (0 = no
# hold). This is the dispatch gate: non-zero means no row may be handed to it.
_hb_spend_cap_at() {
  local name="$1" reg; reg=$(registry_read)
  jq -r --arg n "$name" '.agents[$n].heartbeat.spendCap.at // 0' <<<"$reg" 2>/dev/null || echo 0
}

# DIVE-3465 — epoch of the last release PROBE (0 = never probed).
_hb_spend_cap_probed() {
  local name="$1" reg; reg=$(registry_read)
  jq -r --arg n "$name" '.agents[$n].heartbeat.spendCap.probedAt // 0' <<<"$reg" 2>/dev/null || echo 0
}

# DIVE-3465 — stamp a release probe. Must run under with_registry_lock.
_hb_mark_spend_cap_probe() {
  local name="$1" now="$2" reg; reg=$(registry_read)
  reg=$(jq --arg n "$name" --argjson at "$now" '
    if (.agents[$n].heartbeat.spendCap? // null) != null
    then .agents[$n].heartbeat.spendCap.probedAt = $at else . end' <<<"$reg")
  echo "$reg" | registry_write
}

# DIVE-3465 — drop the hold. Only _hb_spend_cap_lifted's verdict may call this.
# Must run under with_registry_lock.
_hb_clear_spend_cap() {
  local name="$1" reg; reg=$(registry_read)
  reg=$(echo "$reg" | jq --arg n "$name" '
    if .agents[$n].heartbeat then .agents[$n].heartbeat |= del(.spendCap) else . end')
  echo "$reg" | registry_write
}

# DIVE-3465 — has the cap actually LIFTED? Three-state, and the third state is
# the point: 0 = lifted (proven by a live observation), 1 = still capped, 2 =
# COULD-NOT-DETERMINE. An unreadable seat is 2, and 2 holds — "I could not look"
# is not headroom.
#
# Two independent LIVE proofs, in cost order:
#   (a) a sibling on the same authProfile is transacting RIGHT NOW. A spend cap
#       is billed on the ACCOUNT, so a peer taking turns proves the account can
#       still spend. Free, and it needs no probe.
#   (b) the wall is gone from this seat's own screen. The dialog is a live
#       artifact that does not self-clear, so its ABSENCE is a present-tense
#       reading, unlike the supervisor's `quota-exhausted` pane verdict — which
#       carries no tense and self-matches the investigator, and which this
#       function deliberately does not consult (see the row body's TRAP).
#
# RESIDUAL, stated rather than left to be discovered: a seat restarted by the
# probe below that then sits idle shows a clean pane without having asked the
# API for anything, so (b) can read "lifted" one probe early. The cost of that
# is ONE dispatched session, after which the wall re-arms the hold — bounded,
# and the failure this replaces was one dispatched session per tick, forever.
_hb_spend_cap_lifted() {
  local name="$1" acct="$2" reg="$3" pane cls=""
  if _hb_account_has_headroom "$name" "$acct" "$reg"; then return 0; fi
  pane=$(_hb_pane_capture "$name") || return 2
  [[ -n "$pane" ]] || return 2
  cls=$(_hb_wall_class "$pane") || cls="none"
  case "$cls" in
    none) return 0 ;;
    *)    return 1 ;;
  esac
}

# DIVE-1666 — does this agent's auth account have PROVEN headroom right now? The
# account is pooled, so a sibling agent sharing the same authProfile that is
# currently healthy (native state idle or busy — i.e. NOT blocked/frozen) is
# ground-truth proof the pool is under its limit. Returns 0 (headroom proven) /
# 1 (no proof: solo on the account, or every peer is itself blocked/frozen). The
# per-agent 5h% in `usage --json` is only a heuristic; a live healthy peer is the
# real signal (a healthy peer on the same account is exactly how the 2026-07-21
# stall was diagnosed as headroom, not a genuine limit).
_hb_account_has_headroom() {
  local name="$1" acct="$2" reg="$3" peer
  while IFS= read -r peer; do
    [[ -n "$peer" && "$peer" != "$name" ]] || continue
    case "$(_hb_agent_native_state "$peer" 2>/dev/null)" in
      idle|busy) return 0 ;;
    esac
  done < <(jq -r --arg a "$acct" '
      .agents | to_entries
      | map(select((.value.authProfile // ("@self:" + .key)) == $a))
      | .[].key' <<<"$reg" 2>/dev/null)
  return 1
}

# DIVE-1666 — record a self-heal restart of a frozen agent and return the running
# heal count. Stored under .agents[<name>].heartbeat.usageHeal = {at,n} (parallel
# to .activeDefer); `at` gates the restart throttle, `n` is for the log/surface
# copy. Cleared by _hb_clear_active_defer once the agent escapes the dialog (any
# wake / genuine-idle recovery), so a recovered agent's throttle resets. Must run
# under with_registry_lock, like _hb_mark_run / _hb_mark_active_defer.
_hb_mark_usage_heal() {
  local name="$1" now="$2"
  local reg; reg=$(registry_read)
  local n; n=$(jq -r --arg n "$name" '.agents[$n].heartbeat.usageHeal.n // 0' <<<"$reg")
  [[ "$n" =~ ^[0-9]+$ ]] || n=0; n=$(( n + 1 ))
  reg=$(echo "$reg" | jq --arg n "$name" --argjson at "$now" --argjson c "$n" \
    '.agents[$n].heartbeat.usageHeal = {at:$at, n:$c}')
  echo "$reg" | registry_write
  printf '%s' "$n"
}

# DIVE-1666 — epoch of this agent's last self-heal restart (0 if none). Used to
# throttle restarts against a genuinely still-limited account.
_hb_usage_heal_last() {
  local name="$1" reg; reg=$(registry_read)
  jq -r --arg n "$name" '.agents[$n].heartbeat.usageHeal.at // 0' <<<"$reg" 2>/dev/null || echo 0
}

# DIVE-1677 — record a press-continue-in-place attempt and return the running
# count. Stored under .agents[<name>].heartbeat.usagePress = {at,n} (parallel to
# usageHeal). `n` gates how many in-place resumes we try before falling back to a
# hard restart; cleared by _hb_clear_active_defer once the agent escapes the
# dialog (a resumed session is no longer rc-3 frozen), so a later freeze starts
# fresh. Must run under with_registry_lock, like _hb_mark_usage_heal.
_hb_mark_usage_press() {
  local name="$1" now="$2"
  local reg; reg=$(registry_read)
  local n; n=$(jq -r --arg n "$name" '.agents[$n].heartbeat.usagePress.n // 0' <<<"$reg")
  [[ "$n" =~ ^[0-9]+$ ]] || n=0; n=$(( n + 1 ))
  reg=$(echo "$reg" | jq --arg n "$name" --argjson at "$now" --argjson c "$n" \
    '.agents[$n].heartbeat.usagePress = {at:$at, n:$c}')
  echo "$reg" | registry_write
  printf '%s' "$n"
}

# DIVE-1677 — how many consecutive press-continue attempts this agent has made on
# the current freeze (0 if none). Read before the next attempt to decide press vs
# restart-fallback.
_hb_usage_press_count() {
  local name="$1" reg; reg=$(registry_read)
  jq -r --arg n "$name" '.agents[$n].heartbeat.usagePress.n // 0' <<<"$reg" 2>/dev/null || echo 0
}

# DIVE-1677 — press CONTINUE on a stale usage-limit dialog and resume the session
# IN PLACE (no restart, no /clear → conversation + context preserved), mirroring
# the telegram resume-after-reset keystrokes: dismiss the "Stop and wait" menu
# with '1'+Enter (the option that returns to the prompt without upgrading), then
# type a bare "continue" so claude picks its interrupted work back up. Reached
# ONLY when a healthy peer proves the pooled account has headroom — there's no
# real limit to reset, so waking claude won't just re-hit it. Returns 0 if the
# keystrokes were delivered, 1 if the pane was uncapturable / send failed (the
# caller escalates to a hard restart after a couple failed ticks). Whether it
# ACTUALLY unstuck is confirmed on the NEXT tick by re-testing _hb_usage_limit_frozen.
_hb_press_continue() {
  local name="$1"
  sudo -u "agent-${name}" tmux has-session -t "agent-${name}" 2>/dev/null || return 1
  # Dismiss the "1. Stop and wait for limit to reset" menu, same as resume-after-
  # reset phase 1. '1' returns to the prompt without hitting "Upgrade your plan".
  sudo -u "agent-${name}" tmux send-keys -t "agent-${name}" -l -- "1" 2>/dev/null || return 1
  sudo -u "agent-${name}" tmux send-keys -t "agent-${name}" Enter 2>/dev/null || return 1
  sleep 2
  # Resume the in-place conversation with the same bare wake word resume-after-
  # reset types; the agent's existing /goal loop picks back up (no re-nudge).
  _hb_send_line "$name" "continue" || return 1
  return 0
}

# DIVE-979 — dependency-aware task pick for one agent. Echoes the single DIVE row
# id the heartbeat should wake this agent against, or empty when nothing is
# actionable. Three rules layered on top of the plain priority order:
#   (a) SKIP any todo whose task_deps carries an OPEN blocker — a blocked_by task
#       that is not yet done/cancelled — so we never hand out work that can't start.
#   (b) SKIP any todo with an OPEN HUMAN GATE. Gate state is the authority here,
#       not status alone: verifier/handoff transitions and `_hb_reclaim` can leave
#       a gated row todo. The latter repeatedly requeued DIVE-3994 after its gate
#       was filed, so its maker still has nothing actionable until the person answers.
#   (c) Within a priority tier, PREFER the critical path: the todo whose downstream
#       dependent chain is longest, so the longest remaining chain starts soonest.
# The recursive CTE walks task_deps forward (blocked_by -> task_id, i.e. toward
# dependents) and is depth-capped at 64 so a pathological/cyclic graph can't spin.
# Priority stays the primary key (an urgent task never waits behind a medium
# critical-path task); critical-path depth is the tiebreaker, then id for stability.
#
# DIVE-2716 — this is now the LIST form. It used to be `_hb_pick_task`, hard
# LIMIT 1, and that single row was the agent's entire chance to be woken this
# tick: when the tier guard below held it, the tick gave up on the AGENT, and
# because selection is deterministic the same row was re-picked and re-held every
# five minutes forever. Five held rows head-of-line blocked 122 runnable ones.
# Handing the caller an ORDERED list is what lets a held head be stepped over
# without weakening the guard — the order is unchanged, so the first runnable
# candidate is exactly the row the old picker would have returned once the held
# ones ahead of it are gone. `_hb_pick_task` is kept as the LIMIT-1 wrapper.
# DIVE-10982 — A GRADED MERGE THAT TURNED GREEN IS THE MERGE SEAT'S NEXT TURN.
#
# THE DEFECT, measured 2026-12-19: DIVE-10940 (lodar/5dive-frontend#1773) was
# CI-graded at 07:06:54Z with merge_owner=ops and the hold 'merge once required
# checks are green'. Its last check went green at 07:38:55Z and the merge tick
# could not merge it by itself (a page change needs a seat to look at it), so it
# was left to ops. Nothing told ops: the cadence gate only wakes early for a row
# CREATED since the last wake, and when ops was due the picker ranked three
# urgent rows above it. It merged at 08:23:47Z, after a forced wake, 45 minutes
# after it could have.
#
# The forge read is the devteam plugin's: its merge tick (_merge_tick_sweep)
# reads every graded row each tick and, when the only thing between a row and
# its merge is a seat's judgement, stamps task_prefs merge_ready_<id> with the
# epoch it went ready (once per green transition; cleared when it stops being
# ready). This is the core's half: a stamp NEWER than the seat's last wake earns
# one early wake past the cadence, and that row is picked first on that wake.
# Newer-than-the-last-wake bounds both: once the seat has had its turn the row
# goes back to plain priority order, so a seat that looked and chose not to
# merge is not re-woken onto it every five minutes. A box without the plugin
# writes no stamp, and both reads are then exactly what they were.
#
# _hb_merge_ready_sql <seat> <since-epoch> — the predicate, on alias t. NO
# BACKTICKS AND NO DOUBLE QUOTES inside the SQL (the picker's reason, below).
_hb_merge_ready_sql() {
  local name="$1" since="$2"
  [[ "$since" =~ ^[0-9]+$ ]] || { printf '0'; return 0; }
  printf "( (%s) AND %s = %s AND EXISTS (SELECT 1 FROM task_prefs mr WHERE mr.key = 'merge_ready_' || t.id AND CAST(mr.value AS INTEGER) > %s) )" \
    "$_TASKS_TFV_SQL" "$(_tasks_merge_owner_sql t.)" "$(sqlq "$name")" "$since"
}

# _hb_merge_ready_count <seat> <since-epoch> — how many runnable rows this seat
# owes a merge on that turned green after <since>. Same runnable test as the
# early wake above it: todo, standard, no open human gate, no open blocker.
_hb_merge_ready_count() {
  local name="$1" since="$2"
  [[ "$since" =~ ^[0-9]+$ ]] || { printf '0'; return 0; }
  db "SELECT COUNT(*) FROM tasks t
       WHERE t.status='todo' AND t.kind='standard'
         AND NOT (t.need_type IS NOT NULL AND t.need_answered_at IS NULL)
         AND $(_hb_merge_ready_sql "$name" "$since")
         AND NOT EXISTS (
           SELECT 1 FROM task_deps dd JOIN tasks b ON b.id = dd.blocked_by
            WHERE dd.task_id = t.id AND b.status NOT IN ('done','cancelled'));" 2>/dev/null || printf '0'
}

# DIVE-12113: A WEBHOOK TASK THAT STARTS AT ONCE.
#
# A webhook made with `trigger add webhook --start-now` is for work a customer is
# waiting on. The cadence (30 min by default) and even the tick itself (cron,
# every 5 min on most servers) are too slow for that. `trigger receive` stamps
# the new row with task_prefs start_now_<id> and starts `heartbeat start-now
# <agent>` in the background:
#   - an idle agent is started on it now;
#   - a busy one is left alone, and gets it when its current turn ends. One
#     waiter per agent looks every few seconds, so several calls in a row make
#     one waiter, never a second wake into a running turn;
#   - whatever the waiter will not decide (paused, walled, held by the pacing
#     floor, a failed wake) stays todo for the tick, which skips the cadence for
#     a stamped row and picks it first.
# A claim removes the stamp, so a row gets this once. A stamp older than a day no
# longer counts. Only a row a trigger made qualifies: task_prefs is writable by
# every agent, and a stamp must not move an agent's own row to the front.
#
# On alias t. NO BACKTICKS AND NO DOUBLE QUOTES inside the SQL (the picker's
# reason, below).
_HB_START_NOW_SQL="( t.created_by = 'trigger' AND EXISTS (SELECT 1 FROM task_prefs sn WHERE sn.key = 'start_now_' || t.id AND CAST(sn.value AS INTEGER) > CAST(strftime('%s','now') AS INTEGER) - 86400) )"
_HB_START_NOW_POLL_SEC="${_HB_START_NOW_POLL_SEC:-3}"
_HB_START_NOW_MAX_SEC="${_HB_START_NOW_MAX_SEC:-7200}"
_HB_DISPATCH_HOLD_SEC=300

# The row <agent> should be started on now, or nothing. It is the picker's own
# first row, so gates, blockers and order are decided in one place.
_hb_start_now_next() {
  local id; id=$(_hb_pick_task "$1")
  [[ "$id" =~ ^[0-9]+$ ]] || return 0
  db "SELECT t.id FROM tasks t WHERE t.id=${id} AND ${_HB_START_NOW_SQL};" 2>/dev/null || true
}

# One dispatcher at a time per agent. The tick and the waiter are two processes,
# and a wake takes several seconds between "is it idle" and the claim: without
# this both could type a goal into the same agent. rc 0 taken, 1 someone else has
# it, 2 the store could not say. A crashed holder's entry expires.
_hb_dispatch_take() {
  local now r; now=$(date +%s)
  r=$(db "INSERT INTO task_prefs (key,value) VALUES ($(sqlq "dispatching_$1"), '${now}')
            ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_at=datetime('now')
            WHERE CAST(task_prefs.value AS INTEGER) NOT BETWEEN $((now - _HB_DISPATCH_HOLD_SEC)) AND $((now + 60));
          SELECT changes();" 2>/dev/null) || return 2
  case "$r" in 1) return 0 ;; 0) return 1 ;; *) return 2 ;; esac
}
_hb_dispatch_drop() { db "DELETE FROM task_prefs WHERE key=$(sqlq "dispatching_$1");" 2>/dev/null || true; }

# Rows that make <agent> busy, by the tick's own rule (a grade whose merge is
# another seat's does not count, DIVE-4261).
_hb_inprogress_count() {
  db "SELECT COUNT(*) FROM tasks
       WHERE assignee=$(sqlq "$1") AND status='in_progress'
         AND NOT ( (${_TASKS_TFV_SQL}) AND $(_tasks_merge_owner_sql) <> $(sqlq "$1") );" 2>/dev/null || echo unknown
}

# Start <agent> on <task> if it is free. rc 0 started, 1 busy (look again soon),
# 2 not ours to decide (the tick takes it).
_hb_start_now_try() {
  local name="$1" id="$2" ident reg now today why="" rc=0
  ident=$(_hb_ident "$id"); now=$(date +%s); today=$(date +%F)
  reg=$(registry_read 2>/dev/null) || return 2
  jq -e --arg n "$name" '.agents[$n].heartbeat.enabled == true' <<<"$reg" >/dev/null 2>&1 \
    || { _hb_log "[$name] ${ident} not started at once: this agent's queue is paused or was never switched on (DIVE-12113)"; return 2; }
  [[ "$(_hb_inprogress_count "$name")" == "0" ]] || return 1

  local cap; cap=$(_hb_spend_cap_at "$name" 2>/dev/null) || cap=0
  if [[ "$cap" =~ ^[1-9][0-9]*$ ]]; then why="its account is at a spending cap"; fi
  if [[ -z "$why" ]] && declare -F codex_signin_dead >/dev/null 2>&1 && codex_signin_dead "$name" >/dev/null; then
    why="its sign-in has ended"
  fi
  if [[ -z "$why" ]] && declare -F seat_turn_trouble >/dev/null 2>&1; then
    local trouble; trouble=$(seat_turn_trouble "$name" "$(seat_started_epoch "$name")") || trouble=""
    case "${trouble%%$'\t'*}" in refused|cannot-send) why="its last turn was refused by its AI account" ;; esac
  fi
  if [[ -z "$why" ]] && ! _hb_wake_budget_ok "$name" "$today" "$reg"; then why="its wake budget for today is spent"; fi
  if [[ -z "$why" ]] && declare -F _pace_band >/dev/null 2>&1 && declare -F _pace_usage_snapshot >/dev/null 2>&1; then
    local acct prio prc=0
    acct=$(jq -r --arg n "$name" '.agents[$n].authProfile // ("@self:" + $n)' <<<"$reg")
    _pace_usage_snapshot 2>/dev/null | _pace_band "$acct" "$now" >/dev/null || prc=$?
    if (( prc != 0 )); then
      prio=$(db "SELECT COALESCE(NULLIF(priority,''),'medium') FROM tasks WHERE id=${id};" 2>/dev/null) || prio=""
      _pace_admits "$prc" "$prio" standard || why="its account is over the pacing floor"
    fi
  fi
  [[ -z "$why" ]] || { _hb_log "[$name] ${ident} not started at once: ${why}; left for the tick (DIVE-12113)"; return 2; }

  # 1 mid-turn, 3 waiting on an answer: look again. 2 is no signal (a stopped
  # agent, another runtime): start it, as the tick does.
  _hb_agent_idle "$name" || rc=$?
  (( rc != 1 && rc != 3 )) || return 1

  _hb_dispatch_take "$name" || return 1
  # Again, now that nobody else can dispatch: the tick may have just claimed one.
  if [[ "$(_hb_inprogress_count "$name")" != "0" \
        || "$(db "SELECT status FROM tasks WHERE id=${id};" 2>/dev/null)" != "todo" ]]; then
    _hb_dispatch_drop "$name"; return 1
  fi
  local fresh; fresh=$(_hb_effective_fresh "$name" "$id")
  if [[ "$fresh" == "true" ]]; then
    _hb_fresh_downgrade_decide "$name"
    [[ -z "${_HB_FRESH_DOWNGRADE_WHY:-}" ]] || fresh="false"
  fi
  rc=0; _hb_wake "$name" "$fresh" "$id" "$ident" || rc=$?
  if (( rc == 0 )); then
    # No _hb_mark_run: it moves the cadence, and a steady flow of calls would
    # then push this agent's ordinary work back for good.
    _hb_claim_task "$name" "$id" || _hb_log "[$name] WARN: ${ident} was started at once but the claim did not land (DIVE-12113)"
    with_registry_lock _hb_wake_budget_inc "$name" "$today" >/dev/null 2>&1 || true
    with_registry_lock _hb_mark_seen "$name" "$now" "started ${ident} at once" >/dev/null 2>&1 || true
    _hb_log "[$name] ${ident} came by webhook: started at once (fresh=${fresh}) (DIVE-12113)"
  elif (( rc == _HB_WAKE_RC_REFUSED )) && _hb_park_refused_wake "$name" "$id"; then
    _hb_log "[$name] ${ident}: the model refused it (\"${_HB_SEND_REFUSED_LINE:0:160}\"), parked until ${_HB_REFUSED_PARK_WAKE} (DIVE-9484)"
  elif (( rc != _HB_WAKE_RC_PARKED )); then
    _hb_log "[$name] ${ident} not started at once: ${_HB_WAKE_FAIL_REASON:-no reason recorded}; left for the tick (DIVE-12113)"
  fi
  _hb_dispatch_drop "$name"
  (( rc == 0 )) || return 2
}

# `heartbeat start-now <agent>`: start every stamped row of one agent, one after
# the other, and end when none is left. Internal: `trigger receive` runs it.
cmd_heartbeat_start_now() {
  require_root
  local name="${1:-}" fd id rc end
  [[ $# -eq 1 && "$name" =~ ^[a-z][a-z0-9-]{0,31}$ ]] || fail "$E_USAGE" "usage: 5dive heartbeat start-now <agent>"
  tasks_db_init
  exec {fd}>"${STATE_DIR}/start-now.${name}.lock" || fail "$E_GENERIC" "could not open the start-now lock"
  # Someone is on it already and will see the row this call was made for: it was
  # stamped first. The few seconds cover a waiter that is just ending.
  flock -w 5 "$fd" || return 0
  end=$(( $(date +%s) + _HB_START_NOW_MAX_SEC ))
  while :; do
    id=$(_hb_start_now_next "$name")
    [[ -n "$id" ]] || break
    rc=0; _hb_start_now_try "$name" "$id" || rc=$?
    (( rc != 2 )) || break
    (( $(date +%s) < end )) || { _hb_log "[$name] still busy after $((_HB_START_NOW_MAX_SEC / 60)) min; its webhook task is left for the tick (DIVE-12113)"; break; }
    sleep "$_HB_START_NOW_POLL_SEC"
  done
  exec {fd}>&-
}

_hb_pick_tasks() {
  local name="$1" lim="${2:-1}" ready_since="${3:-}" ready_first='CASE WHEN 0 THEN 0 ELSE 1 END'
  # A non-numeric/zero limit must not become an unbounded scan.
  [[ "$lim" =~ ^[1-9][0-9]*$ ]] || lim=1
  # DIVE-10982: the tick passes the seat's last wake; a merge that turned green
  # since then sorts ahead of everything else, priority included. Absent (every
  # other caller) the key is a constant and the order is unchanged. The constant
  # is an EXPRESSION on purpose: a bare integer in ORDER BY is a column index,
  # so a literal 1 here sorted every pick by t.id.
  [[ "$ready_since" =~ ^[0-9]+$ ]] \
    && ready_first="CASE WHEN $(_hb_merge_ready_sql "$name" "$ready_since") THEN 0 ELSE 1 END"
  db "WITH RECURSIVE
        cp(root, node, depth) AS (
          SELECT id, id, 0 FROM tasks
            WHERE assignee=$(sqlq "$name") AND status='todo' AND kind='standard'
          UNION ALL
          SELECT cp.root, d.task_id, cp.depth+1
            FROM cp JOIN task_deps d ON d.blocked_by = cp.node
            WHERE cp.depth < 64
        ),
        crit(root, cp) AS (SELECT root, MAX(depth) AS cp FROM cp GROUP BY root)
      SELECT t.id
        FROM tasks t LEFT JOIN crit c ON c.root = t.id
        WHERE t.status='todo' AND t.kind='standard'
          -- DIVE-4220: THE SEAT THAT HOLDS THE MERGE IS NOT ALWAYS THE ASSIGNEE.
          -- DIVE-4206 (below) stopped waking a maker onto a merge owed by someone
          -- else, which was right, but it left the row dispatched to NOBODY: the
          -- picker only ever selected assignee=<seat>, so a row whose merge owner
          -- is the GRADER waits until a seat happens to look. Measured 2026-09-10
          -- 10:45Z: 8 rows sat in graded-to-merge, three of them with the pull
          -- request already MERGED hours earlier. The second arm here is what
          -- makes the merge a DISPATCHED turn for the seat that can act on it.
          -- The owner expression is the board's, character for character, and it
          -- is only ever read on a graded-and-waiting row.
          AND ( t.assignee=$(sqlq "$name")
                OR ( (${_TASKS_TFV_SQL})
                     AND $(_tasks_merge_owner_sql t.) = $(sqlq "$name") ) )
          AND NOT (t.need_type IS NOT NULL AND t.need_answered_at IS NULL)
          AND NOT EXISTS (
            SELECT 1 FROM task_deps dd JOIN tasks b ON b.id = dd.blocked_by
             WHERE dd.task_id = t.id AND b.status NOT IN ('done','cancelled'))
          -- DIVE-4206: A ROW WHOSE NEXT MOVE IS SOMEONE ELSE'S IS NOT RUNNABLE.
          -- _hb_wake already appends a NOTE telling a maker woken onto a
          -- graded-and-waiting row to stop, which is the right text and arrives
          -- one whole session too late: the seat still boots, reloads the PR and
          -- re-derives that nothing is owed by it before it reads the note.
          -- Measured
          -- 2026-09-10 over 400 maker runs: DIVE-4108 attempt 7 spent 25 min on
          -- exactly that and was then reclaimed as idle, and DIVE-4161 spent two
          -- 45-min attempts the same way. Same predicate the board paints
          -- graded-to-merge with, so the picker and the board cannot disagree
          -- about which rows are waiting on a merge.
          --
          -- NO BACKTICKS AND NO DOUBLE QUOTES IN THIS COMMENT, and neither is
          -- style. The whole statement is one double-quoted bash string, so a
          -- backticked name here RUNS AS A COMMAND before sqlite sees the SQL
          -- (the trap the reclaim query's comment already records) and a double
          -- quote ENDS THE STRING -- the first cut of this comment quoted a
          -- phrase and silently truncated the query mid-word, dropping this
          -- clause, the ORDER BY and the LIMIT. It still parsed and still
          -- returned rows, just the wrong ones, and shellcheck saw nothing.
          --
          -- SCOPED TO OTHER SEATS' MERGES on purpose: when the owner IS this
          -- agent the merge is its move and waking it is the whole point. The
          -- owner expression is the board's, character for character.
          AND NOT ( (${_TASKS_TFV_SQL})
                    AND $(_tasks_merge_owner_sql t.) <> $(sqlq "$name") )
        ORDER BY CASE WHEN ${_HB_START_NOW_SQL} THEN 0 ELSE 1 END,
                 ${ready_first},
                 CASE t.priority WHEN 'urgent' THEN 0 WHEN 'high' THEN 1
                                 WHEN 'medium' THEN 2 ELSE 3 END,
                 COALESCE(c.cp,0) DESC, t.id
        LIMIT ${lim};" 2>/dev/null || echo ""
}

# The historical single-row picker: same rows, same order, first one only. Kept
# because the direct-claim path and tests/heartbeat_pick_unit.sh want exactly
# one id, and because it keeps DIVE-979's ordering rules stated in ONE query.
_hb_pick_task() { _hb_pick_tasks "$1" 1; }

# DIVE-1065: privilege ordering for the auto-wake tier guard. beyond-admin >
# admin > standard > sandboxed; 0 for unknown/human — an unknown creator never
# blocks a wake.
#
# DIVE-4557 added the `beyond-admin` arm, and it is not cosmetic. The fallback is
# 0, the bucket that NEVER blocks a wake — so the moment `agent grant <n> root`
# started stamping a fourth label, the most privileged seat on the box would have
# ranked below a sandboxed one and the guard would have read as passing. A new
# tier that is not added here fails OPEN, silently, which is why the label set is
# named in exactly one place and this is it.
_hb_tier_rank() {
  case "$1" in
    beyond-admin) echo 4 ;;
    admin)     echo 3 ;;
    standard)  echo 2 ;;
    sandboxed) echo 1 ;;
    *)         echo 0 ;;
  esac
}

# DIVE-4279: one tmux send-keys step, with its stderr KEPT. Measured 2026-09-11
# 04:45:24Z on lodar's box 5dive-exact-swallow (5dive 0.31.0): the devops wake
# logged only the two bare lines (nudge send failed, then the retry notice) and
# NOTHING else, because all three send-keys calls here were bare `|| return 1` with
# `2>/dev/null` — the one diagnostic that would name the cause was the thing
# discarded. Each step now names ITSELF and quotes what tmux said, so an operator
# (or the supervisor) reads a cause instead of guessing.
# `2>&1 >/dev/null` (that order) keeps stderr and drops stdout.
_HB_SENDKEYS_ERR=""
# DIVE-4310: the reason THIS send attempt failed, in the injector's own words —
# which step (dispatcher inbox / pane-safe guard / send-keys / submit verify),
# its rc, and the first line of whatever the underlying tool said. Set by every
# failing exit of `_hb_send_line`; cleared at its entry so it is never stale.
_HB_SEND_FAIL_REASON=""
_HB_SEND_REFUSED_LINE=""   # DIVE-9484: set by _hb_send_line when the line landed and the model refused it
_HB_SEND_REFUSED_PANE=""
_hb_send_keys_step() {
  local name="$1" step="$2"; shift 2
  local err rc=0
  err=$(sudo -u "agent-${name}" tmux send-keys -t "agent-${name}" "$@" 2>&1 >/dev/null) || rc=$?
  if (( rc == 0 )); then _HB_SENDKEYS_ERR=""; return 0; fi
  err="${err//$'\n'/ }"
  _HB_SENDKEYS_ERR="$err"
  # DIVE-4310: publish the SAME reason to the send-line/wake seam. The log line
  # below is read by an operator; this variable is what lets `_hb_wake` (and the
  # tick's one-line verdict) name the step instead of saying "wake failed".
  _HB_SEND_FAIL_REASON="send-keys/${step} (tmux rc ${rc}): ${err:-<tmux wrote nothing to stderr>}"
  _hb_log "[$name] ${step} failed (tmux rc ${rc}): ${err:-<tmux wrote nothing to stderr>}" 2>/dev/null || true
  return 1
}

# DIVE-4279 part 2: a failed keystroke is not proof the payload was not received.
# On the same box the seat STARTED the row 23s after the 'nudge send failed', so
# the tick's `woke 0` may be a FALSE NEGATIVE, not just a missing reason. Before
# typing we mark the seat's newest transcript (path + byte size); after a failed
# step we re-read the bytes appended SINCE the mark and look for THIS payload.
#
# DIVE-4279 iteration 2 — the first cut turned that false negative into a false
# POSITIVE, which is worse. It accepted ANY `"type":"user"` record in the window,
# and Claude Code writes every TOOL RESULT as a user record (6 of 9 user records
# in a live transcript were tool_results), so a seat that is merely WORKING mints
# one every few seconds. The receipt must therefore be a property of THIS
# PAYLOAD, not of the record type:
#   * the record must carry a distinguishing run of the payload text verbatim;
#   * tool_result-shaped records are excluded outright, so a tool result that
#     happens to quote the payload back (a `task show`, a grep of the log) can
#     never be mistaken for the seat receiving it;
#   * if no such run can be derived, or nothing matches, the answer is "could not
#     tell" and the WAKE FAILS — DIVE-2159: never report a state nobody measured.
# Same file and grown only: a NEW newest file is a new session, which is not
# evidence that this payload landed, so that reads as not-landed and says so.
_HB_TRANSCRIPT_ROOT=""      # test seam; empty = the seat's real ~/.claude/projects
_HB_CODEX_SESSIONS_ROOT=""  # test seam; empty = the seat's real ~/.codex/sessions
_HB_LANDED_FILE=""; _HB_LANDED_SIZE=""; _HB_LANDED_EVIDENCE=""
# DIVE-9651: a Codex seat's transcript is its rollout files
# (~/.codex/sessions/<y>/<m>/<d>/rollout-*.jsonl, src/lib/codex_rollout.sh), and
# every receipt below read ~/.claude/projects only, so a send to a Codex seat had
# no mark and every receipt said "could not tell". The newest file across BOTH
# stores is the seat's live transcript, whatever its harness — no type lookup on
# a path that runs before every injected line, and a seat switched between
# Claude and Codex reads whichever it is writing now.
_hb_transcript_globs() { # <agent> — the two globs, for a `ls -1t` in the seat's shell
  local name="$1"
  printf '%s/*/*.jsonl %s/*/*/*/rollout-*.jsonl' \
    "${_HB_TRANSCRIPT_ROOT:-/home/agent-${name}/.claude/projects}" \
    "${_HB_CODEX_SESSIONS_ROOT:-/home/agent-${name}/.codex/sessions}"
}
# A user record in either shape: Claude's `"type":"user"`, a Codex rollout's
# `response_item` message with `"role":"user"`. A Codex tool output is a
# `custom_tool_call_output`/`function_call_output` record with no role, so it can
# never read as the seat receiving text it merely quoted back.
_HB_USER_RECORD_RE='"type"[[:space:]]*:[[:space:]]*"user"|"role"[[:space:]]*:[[:space:]]*"user"'
# DIVE-11666: a message submitted while the seat is MID-TURN never becomes a
# user record. Claude Code writes `queue-operation`/`enqueue` with its text at
# the submit and hands it to the running turn. Measured 2026-12-26: enqueue at
# 08:15:56, `agent ask` gave up on it at 08:16:05, the seat answered at 08:17:25.
# Quotes inside a tool result are escaped, so quoted text cannot match this.
_HB_QUEUED_RECORD_RE='"type"[[:space:]]*:[[:space:]]*"queue-operation"[[:space:]]*,[[:space:]]*"operation"[[:space:]]*:[[:space:]]*"enqueue"'
_hb_transcript_newest() {
  local name="$1"
  sudo -n -u "agent-${name}" bash -c "ls -1t $(_hb_transcript_globs "$name") 2>/dev/null | head -1" 2>/dev/null
}
# ONE fork on the healthy path: newest transcript + its byte size in a single
# shell. This runs before every injected line, so it must stay cheap and must
# never fail the send — an unreadable store just leaves the mark empty and the
# landed check then reports "could not tell" instead of guessing.
_hb_landed_mark() {
  local name="$1" out
  _HB_LANDED_FILE=""; _HB_LANDED_SIZE=""; _HB_LANDED_EVIDENCE=""
  out=$(sudo -n -u "agent-${name}" bash -c "f=\$(ls -1t $(_hb_transcript_globs "$name") 2>/dev/null | head -1); [ -n \"\$f\" ] && stat -c '%s %n' \"\$f\"" 2>/dev/null) || return 0
  [[ "$out" == *" "* ]] || return 0
  _HB_LANDED_SIZE="${out%% *}"; _HB_LANDED_FILE="${out#* }"
  [[ "$_HB_LANDED_SIZE" =~ ^[0-9]+$ ]] || { _HB_LANDED_SIZE=""; _HB_LANDED_FILE=""; }
  return 0
}
# Readers of the mark for OTHER modules (DIVE-9373). scripts/lib/lazy-dispatch.sh
# turns any cross-module read of a column-0 global into a load-time __MODDEPS
# edge, transitively closed: cmd_agent_runtime naming the mark's globals dragged
# the whole heartbeat cluster into every verb that loads it (`task ls` 8 -> 17
# modules). A function call is lazy (__MODCALLS) and costs nothing until it runs,
# so callers outside this file read the mark through these, never by name.
_hb_landed_file()     { printf '%s' "$_HB_LANDED_FILE"; }
_hb_landed_evidence() { printf '%s' "$_HB_LANDED_EVIDENCE"; }
# The longest run of the payload that survives JSON encoding byte-for-byte, so a
# plain fixed-string grep over the raw transcript can match it. Split on every
# byte a JSON writer may re-spell — anything outside printable ASCII (control
# bytes, and UTF-8 that some writers emit as `\uXXXX`) plus `"` and `\` — and the
# longest surviving run is the needle. Too short a run is not distinguishing —
# "ok" would match half the corpus — so below the floor we return failure and the
# caller reports "could not tell" rather than guessing.
_HB_LANDED_NEEDLE_MIN="${_HB_LANDED_NEEDLE_MIN:-12}"
_hb_landed_needle() {
  local text="$1" best="" part
  # `|| [[ -n "$part" ]]`: the last run carries no trailing newline, and a plain
  # `read` drops it — which silently threw away the whole needle for any payload
  # holding no escapable byte at all.
  while IFS= read -r part || [[ -n "$part" ]]; do
    (( ${#part} > ${#best} )) && best="$part"
  done < <(printf '%s' "$text" \
    | LC_ALL=C tr -c '\040-\176' '\n' \
    | LC_ALL=C tr '"\\' '\n\n')
  best="${best#"${best%%[![:space:]]*}"}"      # trim: leading run of blanks
  best="${best%"${best##*[![:space:]]}"}"      # trim: trailing run of blanks
  (( ${#best} >= _HB_LANDED_NEEDLE_MIN )) || return 1
  printf '%s' "${best:0:200}"
}

# 0 = THIS payload demonstrably reached the seat despite the failed keystroke (the
# caller counts the wake as delivered, so `woke N` matches reality); 1 = it did
# not, or we could not tell — either way the reason is logged, never inferred.
# NEVER call this for a step that precedes the payload keystroke: a failed C-u
# means the text was never typed, so nothing appended in the window can be a
# receipt for it and a match there could only be somebody else's record.
_hb_landed_check() {
  local name="$1" text="$2" now_file now_size needle tail_rc i
  local retries="${_HB_LANDED_RETRIES:-4}" extended=0
  _HB_LANDED_EVIDENCE=""; _HB_LANDED_MISS=""; _HB_LANDED_ARM=""; _HB_LANDED_SUBMIT=""
  if ! needle=$(_hb_landed_needle "$text"); then
    _HB_LANDED_ARM="needle"
    _HB_LANDED_MISS="the payload has no ${_HB_LANDED_NEEDLE_MIN}-char run distinctive enough to match in the transcript"
    _hb_log "[$name] could not tell whether the line landed: ${_HB_LANDED_MISS}, so nothing is claimed either way (DIVE-4279/DIVE-2159)" 2>/dev/null || true
    return 1
  fi
  if [[ -z "$_HB_LANDED_FILE" || -z "$_HB_LANDED_SIZE" ]]; then
    _HB_LANDED_ARM="no-mark"
    _HB_LANDED_MISS="no readable transcript to compare against"
    _hb_log "[$name] could not tell whether the line landed: ${_HB_LANDED_MISS} (DIVE-4279)" 2>/dev/null || true
    return 1
  fi
  # DIVE-9484: the record reaches DISK late. Its timestamp is the submit time,
  # but Claude Code writes it after the seat's UserPromptSubmit hooks: measured
  # on a box 2026-11-27, the payload record was followed by `api-request` 1.1 s
  # and 2.1 s later, and the ONE read at +1 s lost that race both times (agent
  # send exit 12 for a message that landed). So re-read on a bounded deadline:
  # +1 s, then every _HB_LANDED_POLL_SEC up to _HB_LANDED_RETRIES more times
  # (defaults: ~3 s in all). Only a miss pays it — this runs after the pane has
  # already failed to confirm, never on the healthy path. A NEW newest file ends
  # the wait at once: a rotation does not un-rotate, and it is not this receipt.
  #
  # DIVE-9795: that fixed deadline lost the same race again (box, 2026-12-01: the
  # record reached disk ~2.8 s after the submit, after the exit). A longer timer
  # only moves it, so the wait now extends on a POSITIVE witness instead: bytes
  # past the mark that open a NEW prompt (`_hb_landed_submit_seen`) mean the seat
  # accepted a submit and its payload record is on the way. Then, and only then,
  # keep reading up to _HB_LANDED_SUBMIT_RETRIES more times (default 14, ~10 s in
  # all). No growth, or only an assistant/tool record, keeps today's bound. A miss
  # AFTER a witness leaves _HB_LANDED_SUBMIT set: the caller must read it as
  # "cannot tell", never as "did not land".
  sleep "${_HB_LANDED_WAIT_SEC:-1}"
  for (( i = 0; ; i++ )); do
    (( i > 0 )) && sleep "${_HB_LANDED_POLL_SEC:-0.5}"
    now_file=$(_hb_transcript_newest "$name")
    if [[ "$now_file" != "$_HB_LANDED_FILE" ]]; then
      _HB_LANDED_ARM="rotated"
      _HB_LANDED_MISS="the seat's newest transcript changed to '$(basename "${now_file:-<none>}")' (a new session), which is not evidence for this payload"
      break
    fi
    now_size=$(sudo -n -u "agent-${name}" stat -c %s "$_HB_LANDED_FILE" 2>/dev/null) || now_size=""
    if ! [[ "$now_size" =~ ^[0-9]+$ ]] || (( now_size <= _HB_LANDED_SIZE )); then
      _HB_LANDED_ARM="no-bytes"
      _HB_LANDED_MISS="transcript $(basename "$_HB_LANDED_FILE") gained no bytes since byte ${_HB_LANDED_SIZE}"
    else
      # user record AND not tool_result-shaped AND carrying this payload's own
      # text. The tool_result exclusion is a whole-RECORD drop, not a field
      # test: a tool result that quotes the payload back must not read as the
      # seat receiving it.
      tail_rc=0
      sudo -n -u "agent-${name}" tail -c "+$(( _HB_LANDED_SIZE + 1 ))" "$_HB_LANDED_FILE" 2>/dev/null \
        | grep -aE "$_HB_USER_RECORD_RE|$_HB_QUEUED_RECORD_RE" \
        | grep -av -e '"type"[[:space:]]*:[[:space:]]*"tool_result"' -e '"tool_use_id"' \
        | grep -aqF -- "$needle" || tail_rc=1
      if (( tail_rc == 0 )); then
        _HB_LANDED_MISS=""; _HB_LANDED_ARM=""
        _HB_LANDED_EVIDENCE="$(basename "$_HB_LANDED_FILE") gained a user record carrying this payload ('${needle:0:40}') after byte ${_HB_LANDED_SIZE}$( (( i > 0 )) && printf ' (on re-read %d)' "$i")"
        _hb_log "[$name] the keystroke failed but the line DID land — ${_HB_LANDED_EVIDENCE}; counting the wake as delivered (DIVE-4279)" 2>/dev/null || true
        return 0
      fi
      _HB_LANDED_ARM="no-match"
      _HB_LANDED_MISS="transcript $(basename "$_HB_LANDED_FILE") grew, but no non-tool_result user record since byte ${_HB_LANDED_SIZE} carries this payload ('${needle:0:40}')"
      if [[ -z "$_HB_LANDED_SUBMIT" ]] && _HB_LANDED_SUBMIT=$(_hb_landed_submit_seen "$name"); then
        if (( ! extended )); then
          extended=1; retries=$(( retries + ${_HB_LANDED_SUBMIT_RETRIES:-14} ))
        fi
      fi
      if [[ -n "$_HB_LANDED_SUBMIT" ]]; then
        _HB_LANDED_ARM="submit-no-record"
        _HB_LANDED_MISS="${_HB_LANDED_SUBMIT}, but no user record carrying this payload ('${needle:0:40}') followed it"
      fi
    fi
    (( i >= retries )) && break
  done
  _HB_LANDED_MISS="${_HB_LANDED_MISS} ($(( i + 1 )) read(s))"
  if [[ -n "$_HB_LANDED_SUBMIT" ]]; then
    _hb_log "[$name] could not confirm the line landed (a submit WAS seen, so it most likely did): ${_HB_LANDED_MISS} (DIVE-9795)" 2>/dev/null || true
  else
    _hb_log "[$name] line did NOT land: ${_HB_LANDED_MISS} (DIVE-4279/DIVE-9484)" 2>/dev/null || true
  fi
  return 1
}
# DIVE-9484: which receipt arm missed, for callers in other modules (read through
# a function for the same lazy-bundle reason as the two accessors above).
_HB_LANDED_MISS=""
_hb_landed_miss() { printf '%s' "$_HB_LANDED_MISS"; }
# DIVE-9795: the missed arm as one short slug (needle | no-mark | rotated |
# no-bytes | no-match | submit-no-record), for an audit row that must name it
# without a transcript read; and the submit witness, empty when none was seen.
_HB_LANDED_ARM=""
_HB_LANDED_SUBMIT=""
_hb_landed_arm() { printf '%s' "$_HB_LANDED_ARM"; }
_hb_landed_submit() { printf '%s' "$_HB_LANDED_SUBMIT"; }

# DIVE-9795 — did the seat ACCEPT A SUBMIT since the mark, whatever it carried?
# The positive witness `_hb_landed_check` extends its wait on. Two shapes, both
# read from the bytes appended since the mark only:
#   1. a `file-history-snapshot` with "isSnapshotUpdate":false — Claude Code
#      writes one per NEW prompt, BEFORE that prompt's user record (measured on
#      the box: snapshot +1.9 s, payload record ~+2.8 s after the submit);
#      an update to an earlier snapshot (isSnapshotUpdate:true) is not a prompt;
#   2. a user-side record that is not a tool result and not meta (a Codex
#      rollout has no snapshot; its user record IS the prompt).
# An assistant or tool record alone is not a witness: a running turn writes
# those with no submit at all. rc 0 prints what was seen; rc 1 = no witness.
_hb_landed_submit_seen() { # <agent>
  local name="$1" kind
  [[ -n "$_HB_LANDED_FILE" && "$_HB_LANDED_SIZE" =~ ^[0-9]+$ ]] || return 1
  kind=$(sudo -n -u "agent-${name}" tail -c "+$(( _HB_LANDED_SIZE + 1 ))" "$_HB_LANDED_FILE" 2>/dev/null     | awk '
        /"type"[[:space:]]*:[[:space:]]*"file-history-snapshot"/ && /"isSnapshotUpdate"[[:space:]]*:[[:space:]]*false/ { print "a new-prompt file-history-snapshot"; exit }
        /"type"[[:space:]]*:[[:space:]]*"user"|"role"[[:space:]]*:[[:space:]]*"user"/ {
          if ($0 ~ /"type"[[:space:]]*:[[:space:]]*"tool_result"/ || $0 ~ /"tool_use_id"/ || $0 ~ /"isMeta"[[:space:]]*:[[:space:]]*true/) next
          print "a new user record"; exit
        }') || kind=""
  [[ -n "$kind" ]] || return 1
  printf '%s' "the seat accepted a submit: $(basename "$_HB_LANDED_FILE") gained ${kind} after byte ${_HB_LANDED_SIZE}"
}

# DIVE-9651 — the Codex reading of "submitted, model refused". A Codex seat's
# pane does not carry Claude's "API Error" line; its rollout does: the turn the
# payload opened closes as `task_complete` with an `error` (measured on leo
# 2026-11-30: a usage-limit wall closed in 1.9 s with codex_error_info
# usage_limit_exceeded and no reply). Reads only the bytes appended since the
# mark, so an error from an EARLIER turn can never be pinned on this payload.
# Prints the error's message, rc 0; rc 1 for no error, a non-Codex transcript or
# no mark.
_hb_landed_turn_error() { # <agent>
  local name="$1"
  [[ -n "$_HB_LANDED_FILE" && "$_HB_LANDED_SIZE" =~ ^[0-9]+$ ]] || return 1
  [[ "$_HB_LANDED_FILE" == */rollout-*.jsonl ]] || return 1
  local msg
  msg=$(sudo -n -u "agent-${name}" tail -c "+$(( _HB_LANDED_SIZE + 1 ))" "$_HB_LANDED_FILE" 2>/dev/null \
        | grep -a '"task_complete"' \
        | jq -R -r 'fromjson? | select(.type == "event_msg" and .payload.type == "task_complete" and .payload.error != null)
                    | (.payload.error.message // (.payload.error | tostring)) | gsub("\\s+"; " ")' 2>/dev/null \
        | tail -n 1) || msg=""
  [[ -n "$msg" ]] || return 1
  printf '%s' "${msg:0:240}"
}

# DIVE-8269 — a /clear that ROTATED THE SESSION was submitted, whatever the pane
# still showed. Measured 2026-11-11: vesper 09:00:19Z and quinn 02:40:08Z were
# both marked wedged with '/clear' read in the composer after 2 Enters, while
# each seat's new transcript already began `<command-name>/clear</command-name>`
# ~1 s BEFORE the failure line. The pane read is the class that misfired, so the
# receipt is the transcript: the seat's newest .jsonl is a DIFFERENT file from
# the one `_hb_landed_mark` recorded before the first keystroke, AND its first
# non-meta user record is the /clear command itself. A new file that starts with
# anything else (a restart, a resume) is not this /clear and does not count. No
# mark (unreadable store, no transcript yet) = cannot tell = rc 1, never a guess.
# `_hb_landed_check` cannot do this: /clear is under its 12-char needle floor and
# it reads a new file as not-landed by design. Sets _HB_CLEAR_RECEIPT on rc 0.
_HB_CLEAR_RECEIPT=""
_hb_clear_receipt() {
  local name="$1" now_file first i tries="${_HB_CLEAR_RECEIPT_TRIES:-3}"
  _HB_CLEAR_RECEIPT=""
  [[ -n "$_HB_LANDED_FILE" ]] || return 1
  for (( i = 0; i < tries; i++ )); do
    (( i > 0 )) && sleep "${_HB_CLEAR_RECEIPT_SEC:-0.5}"
    now_file=$(_hb_transcript_newest "$name")
    [[ -n "$now_file" && "$now_file" != "$_HB_LANDED_FILE" ]] || continue
    first=$(sudo -n -u "agent-${name}" head -n "${_HB_CLEAR_RECEIPT_LINES:-40}" "$now_file" 2>/dev/null \
      | grep -a '"type"[[:space:]]*:[[:space:]]*"user"' \
      | grep -av '"isMeta"[[:space:]]*:[[:space:]]*true' \
      | head -n 1) || first=""
    [[ -n "$first" ]] || continue   # the new file exists but its first user record is not written yet
    if [[ "$first" == *'<command-name>/clear</command-name>'* ]]; then
      _HB_CLEAR_RECEIPT="the session rotated to $(basename "$now_file") (was $(basename "$_HB_LANDED_FILE")) and its first user record is <command-name>/clear</command-name>"
      return 0
    fi
    return 1   # a new file that did not start with /clear: not this receipt, and waiting will not change its first record
  done
  return 1
}

# DIVE-4642 — ONE LINE, OR IT IS NOT A SUBMIT.
#
# `send-keys -l` puts the payload in the composer; the Enter that follows is what
# submits it. On a MULTI-LINE payload that Enter does not submit — Claude Code
# binds Enter to "insert a newline" the moment the buffer has more than one line,
# and prints `ctrl+x ctrl+s to send now` under it. Measured on quinn 2026-09-19
# 23:27Z: an entire multi-line `/goal DIVE-4614` verifier brief sat in the
# composer as an unsent draft, the seat never started a turn, and every later
# tick read `busy — 1 in_progress, skip` for 9.5 hours.
#
# `ctrl+x ctrl+s` IS NOT AN OPTION: it cannot be delivered through tmux. Measured
# twice on the live wedge — `send-keys C-x C-s`, and the two-step `send-keys C-x;
# sleep 1; send-keys C-s`. Neither submits. The hint is written for a human at a
# terminal, not for an injector.
#
# So the transport's real contract is: the payload we type must be ONE line. The
# nudge itself already is (`_hb_nudge_text` builds a single long string); what
# breaks it is the ENRICHMENTS, which interpolate free text written by other
# seats — `_hb_reject_fix_clause` carries a verifier's `FINDING:/FIX:/VERIFY:`
# feedback verbatim and `_hb_carryover_clause` carries a last message. Both are
# multi-line whenever their author pressed Return, and neither author can know
# their prose is about to become a keystroke stream.
#
# Flattening is lossless for what rides here: every payload on this path is
# PROSE, and the newlines are paragraph breaks, not syntax. The alternative
# transports both cost more than they buy — a file pointer makes the seat read a
# file before it can read its goal (a turn, and a new failure mode when the file
# is unreadable), and a real bracketed paste would still leave a multi-line
# buffer whose Enter inserts a newline.
_hb_flatten_payload() {
  local t="$1"
  t="${t//$'\r'/ }"
  t="${t//$'\n'/ }"
  t="${t//$'\t'/ }"
  # collapse the runs the substitutions just created, and trim.
  printf '%s' "$t" | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//'
}

# Count of newlines in a payload — the log line's evidence that flattening did
# something, so a green log never claims a fix it did not perform.
_hb_payload_newlines() {
  local t="$1" nl
  nl="${t//[!$'\n']/}"
  printf '%s' "${#nl}"
}

# DIVE-4642 — NEVER LEAVE TYPED TEXT IN A COMPOSER YOU COULD NOT SUBMIT.
#
# What the failed attempt LEAVES BEHIND is the destructive half. `wake-task`
# injects `/clear` before the goal; when that injection fails today it does not
# roll back, it sits in the composer and FIRES WHEN THE TARGET'S TURN ENDS —
# a scheduled wipe of another agent's context. Measured: two wakes on quinn
# (23:17:36Z, 23:17:41Z) wiped the seat's session.
#
# C-u, never Escape: Escape on a seat that is mid-turn ABORTS the turn; C-u only
# edits the composer (verified on quinn and dev — both turns survived). The Up
# arm is the second half of the measured recovery: when the payload has already
# left the composer for the queue, Up recalls it so C-u can drop it. On an
# already-empty composer Up+C-u recalls one history entry and clears it again,
# which is a no-op on the seat.
#
# DIVE-5299: the C-u arm is now a LOOP (`_hb_composer_scrub`), because one C-u
# clears only the line the cursor is on, and on a multi-line draft that line is
# usually the payload's own trailing empty one — measured on chill-gorge
# 2026-09-30: the next send's C-u cleared nothing and the stale draft was
# submitted as the head of the new message.
#
# Returns 0 when the composer is EMPTY afterwards, 1 when text survived both
# arms; sets _HB_COMPOSER_UNSENT either way.
_hb_composer_clear() {
  local name="$1"
  sudo -u "agent-${name}" tmux send-keys -t "agent-${name}" C-u 2>/dev/null || true
  _hb_composer_scrub "$name" && return 0
  sudo -u "agent-${name}" tmux send-keys -t "agent-${name}" Up 2>/dev/null || true
  sudo -u "agent-${name}" tmux send-keys -t "agent-${name}" C-u 2>/dev/null || true
  _hb_verify_submit "$name" && return 0
  return 1
}

# DIVE-5299 — CLEAR A MULTI-LINE DRAFT, LINE BY LINE, AND CHECK IT TOOK.
#
# C-u kills back to the start of the CURRENT composer line; BSpace at the start
# of a line joins it to the line above. So C-u, read, BSpace, repeat empties a
# draft of any height from the bottom up. Measured on a live CC 2.1.285 pane
# with a 2-line draft plus its trailing newline: one C-u left both lines in
# place; three rounds emptied it. Never Escape (it aborts a running turn) and no
# Up here: this is also the PRE-TYPE hygiene step, where the seat may have a
# queued message that Up would recall into the composer (DIVE-4355).
#
# Bounded: a pane that never reads empty (a draft taller than the bound, or a
# reader that misjudges a pane) stops after _HB_SCRUB_MAX rounds instead of
# BSpacing into it forever. The CALLER sends the first C-u (both typed-send
# sites already do, as their DIVE-4242/4246 hygiene step), so a composer that
# was single-line costs one read here and no extra keystroke. Returns 0 =
# composer read empty, 1 = text survived; sets _HB_COMPOSER_UNSENT either way.
#
# DIVE-8957: C-u kills one WRAPPED screen line, not one logical line (measured,
# CC 2.1.330 at 68 cols: one C-u took the last visual row of a one-line draft).
# A scrolled draft reports its hidden rows (`[↑ N more lines]`), so the bound
# grows to cover them; capped, so a misread pane still stops.
_hb_composer_scrub() {
  local name="$1" i max="${_HB_SCRUB_MAX:-12}" re='^\[↑ ([0-9]+) more lines\]'
  for (( i = 0; i < max; i++ )); do
    _hb_verify_submit "$name" && return 0
    if [[ "$_HB_COMPOSER_UNSENT" =~ $re ]] && (( i + BASH_REMATCH[1] + 12 > max )); then
      max=$(( i + BASH_REMATCH[1] + 12 )); max=$(( max > 200 ? 200 : max ))
    fi
    sudo -u "agent-${name}" tmux send-keys -t "agent-${name}" BSpace 2>/dev/null || true
    sudo -u "agent-${name}" tmux send-keys -t "agent-${name}" C-u 2>/dev/null || true
  done
  _hb_verify_submit "$name"
}

# DIVE-4642 — the deadlock probe, read at the busy-guard.
#
# `busy` is inferred from `in_progress` alone, and that is the deadlock: the row
# keeps the seat busy, and being busy is what stops the seat ever being re-woken.
# A wedged seat satisfies THREE things at once, and only a wedged seat does:
#   1. it is a claude seat (the pane has a composer to read at all),
#   2. its native run-state is a DEFINITE `idle` — `claude agents --json` says no
#      turn is in flight, so "busy" is already false on the seat's own word,
#   3. its composer holds non-ghost text — something was typed and never sent.
# Conjunction, and every leg must be measured: an unavailable native signal
# returns rc 1 here (false-negative bias, the house rule), because reporting a
# working seat as wedged would clear a composer mid-thought.
#
# On a positive reading this MARKS the ledger and CLEARS the draft, so the caller
# is free to dispatch into an empty composer on this same tick.
_hb_wedge_probe() {
  local name="$1" st unsent
  [[ -n "$(_hb_claude_pid "$name")" ]] || return 1
  st=$(_hb_agent_native_state "$name") || return 1
  [[ "$st" == "idle" ]] || return 1
  unsent=$(_hb_composer_unsent "$name")
  [[ -n "$unsent" ]] || return 1
  _HB_COMPOSER_UNSENT="$unsent"
  _wedge_mark "$name" "${#unsent}" "$unsent" "residual"
  if _hb_composer_clear "$name"; then
    _wedge_mark "$name" "${#unsent}" "$unsent" "cleared"
  fi
  return 0
}

# Inject one literal line + Enter into an agent's tmux pane. Returns nonzero
# (never exits) so a single dead pane can't abort the whole tick.
_hb_send_line() {
  local name="$1" text="$2" tries=0
  _HB_SEND_FAIL_REASON=""   # DIVE-4310: never report a previous attempt's cause
  _HB_LANDED_MISS=""; _HB_SEND_REFUSED_LINE=""; _HB_SEND_REFUSED_PANE=""   # DIVE-9484: same
  # DIVE-4642: FIRST, before the inbox route and before anything is typed — the
  # payload becomes ONE line or it can never be submitted by an Enter. See
  # _hb_flatten_payload for why this is the transport's contract and not a
  # cosmetic tidy-up.
  local _hb_nl; _hb_nl=$(_hb_payload_newlines "$text")
  if (( _hb_nl > 0 )); then
    text=$(_hb_flatten_payload "$text")
    _hb_log "[$name] payload carried ${_hb_nl} newline(s) — flattened to one line before typing; a multi-line composer binds Enter to newline and the submit could never land (DIVE-4642)" 2>/dev/null || true
  fi
  # DIVE-2137: the heartbeat is the FOURTH typed-send site (send / ask / _deliver
  # are the three in cmd_agent_runtime.sh) and had the same blind spot — it types
  # a nudge into whatever the pane happens to be showing. An agent that booted
  # unauthenticated is parked on its login menu, so an autonomous wake/nudge
  # would write "continue" (or a whole task line) into the API-key field and
  # submit it. Worse than the reported path, because no human is watching a tick.
  # Same fail-closed predicate, one shared definition (cmd_agent_runtime.sh).
  # DIVE-2159: name the REAL cause. The guard now also refuses when it could not
  # read the pane at all, and logging that as "pane is a credential/login prompt"
  # would assert a state nobody measured — the same could-not-measure-reads-as-
  # measured shape the guard exists to stop. A tick is the one place with no human
  # watching, so the log line is the whole record.
  # DIVE-4036: a codex seat with telegram/dashboard hands its pane to the
  # app-server dispatcher, so send-keys types into a process that discards it —
  # the heartbeat is the site where that is worst, because a nudge, a wake and a
  # dispatched /goal all ride here and nobody is watching a tick. Route to the
  # dispatcher inbox, which reports drained/undrained instead of guessing from a
  # pane. Checked BEFORE the credential guard: that guard exists to stop a
  # payload being typed into an API-key field, and this path types nowhere.
  local _hb_inbox
  if _hb_inbox="$(_agent_delivery_inbox "$name")"; then
    local _hb_drc=0 _hb_verb=""
    if _agent_dispatch_is_tui_control "$text"; then
      # DIVE-5502: a fresh wake resets the thread when the dispatcher runs the
      # verb — the bounded thread per task. An older bridge still skips it.
      _hb_verb="$(_agent_dispatch_control_verb "$text")"
      if [[ -z "$_hb_verb" ]] || ! _agent_dispatch_supports_control "$name" "$_hb_verb" "$_hb_inbox"; then
        _hb_log "skip control line '${text}' to ${name}: its codex dispatcher does not run it (DIVE-4036)" 2>/dev/null || true
        return 0
      fi
    fi
    _agent_dispatch_inbox_send "$name" "$text" "$_hb_inbox" "$_hb_verb" || _hb_drc=$?
    (( _hb_drc == 0 )) && return 0
    local _hb_drsn; _hb_drsn="$(_agent_submit_unconfirmed_reason "$name" "$_hb_drc" 2>/dev/null)"
    _HB_SEND_FAIL_REASON="dispatcher inbox (rc ${_hb_drc}): ${_hb_drsn:-<no reason reported>}"   # DIVE-4310
    _hb_log "send to ${name} FAILED: ${_hb_drsn:-<no reason reported>}" 2>/dev/null || true
    return 1
  fi
  _agent_pane_safe_to_type "$name" || {
    if [[ "${_AGENT_PANE_REFUSAL_REASON:-}" == "unreadable" ]]; then
      _HB_SEND_FAIL_REASON="pane-safe guard (rc 1): could not read the pane (tmux capture-pane failed after retries) — fail-closed, nothing typed (DIVE-2159)"
      _hb_log "skip send to ${name}: could not read the pane (tmux capture-pane failed after retries) — fail-closed, nothing typed (DIVE-2159)" 2>/dev/null || true
    else
      _HB_SEND_FAIL_REASON="pane-safe guard (rc 1): pane is a credential/login prompt, not a chat input (DIVE-2137)"
      _hb_log "skip send to ${name}: pane is a credential/login prompt, not a chat input (DIVE-2137)" 2>/dev/null || true
    fi
    return 1
  }
  # DIVE-4242: COMPOSER HYGIENE, then the payload. Measured 2026-09-10 15:43Z on
  # ops: the tick typed a /goal at 15:40:31Z and claimed the row; the pane then
  # showed `❯ [Pasted text #7]irst (verify before relying...` — the NUDGE's own
  # tail, NOT dim — sitting unsent in the composer while every later tick read
  # 'busy — 1 in_progress, skip'. Whatever is already in the composer (a previous
  # injector's remainder, a human's half-typed line) must not be prepended to
  # this payload, so clear the line first. C-u, never Escape: Escape on a seat
  # that is mid-turn ABORTS the turn, C-u only edits the composer. Ghost text
  # (CC 2.1.267 promptSuggestion, rendered DIM) is not input and is replaced by
  # typing anyway; it is excluded from the verify below rather than cleared.
  # DIVE-4279: mark the transcript BEFORE the first keystroke, so a failed step
  # can be checked against what the seat actually received.
  _hb_landed_mark "$name"
  # NO landed check on this step: the payload has not been typed yet, so a failed
  # C-u can never mean the line landed. (DIVE-4279 iteration 2 — checking here is
  # how the first cut counted a busy seat's tool_result as a delivered wake.)
  _hb_send_keys_step "$name" "composer clear (C-u)" C-u || return 1
  # DIVE-5299: one C-u is not a clear on a MULTI-LINE leftover (it kills only
  # the cursor's line). On a claude seat, read the composer and keep clearing
  # until it is empty. Fail OPEN: a draft that survives the bound is logged and
  # the send proceeds as it always did, so a misread pane cannot mute a seat.
  if [[ -n "$(_hb_claude_pid "$name")" ]] && ! _hb_composer_scrub "$name"; then
    _hb_log "[$name] composer still held ${#_HB_COMPOSER_UNSENT} chars before typing ('${_HB_COMPOSER_UNSENT:0:60}') after ${_HB_SCRUB_MAX:-12} clear rounds — typing anyway (DIVE-5299)" 2>/dev/null || true
  fi
  # DIVE-5098: a long payload to a claude seat is a typed fixed line + a paste,
  # so the turn carries the dispatcher's own words (_wake_split,
  # cmd_agent_runtime.sh). The landed check matches on the pasted BODY.
  _WAKE_HEAD=""; _WAKE_BODY="$text"
  [[ -n "$(_hb_claude_pid "$name")" ]] && _wake_split "$text"
  if [[ -n "$_WAKE_HEAD" ]]; then
    _hb_send_keys_step "$name" "typed line" -l -- "$_WAKE_HEAD" || { _hb_composer_clear "$name" >/dev/null 2>&1; return 1; }
    sleep "${_WAKE_TYPED_GAP_SEC:-0.3}"
  fi
  local _hb_body="$_WAKE_BODY"
  _hb_send_keys_step "$name" "payload text" -l -- "$_hb_body" || { _hb_landed_check "$name" "$_hb_body" && return 0; return 1; }
  # DIVE-1217: `send-keys -l` lands as a bracketed PASTE. Claude commits it
  # synchronously so an immediate Enter submits (leave that path alone). Non-claude
  # TUIs (codex/grok/agy/opencode) render the paste inline and a trailing Enter
  # fired with no gap RACES the paste-commit and is swallowed, so the turn never
  # starts and the nudge is silently dropped. For those: let the paste settle,
  # Enter, then CONFIRM the turn started (agent left idle), re-sending Enter a few
  # times before giving up.
  # DIVE-4242: the claude path now VERIFIES the submit instead of assuming it. A
  # long payload on CC 2.1.267 can leave its tail in the composer after the
  # Enter (measured above); the caller then claims the row and the dispatcher is
  # blind to a seat that never received its task. Verify = the composer line holds
  # no non-dim text. Retry the Enter once; then return failure LOUDLY so
  # _hb_wake fails and the tick does not claim — the next tick re-nudges, which is
  # the pre-DIVE-2244 behaviour for exactly this task and strictly better than a
  # claim on a prompt nobody received.
  if [[ -n "$(_hb_claude_pid "$name")" ]]; then
    _hb_send_keys_step "$name" "submit (Enter)" Enter || { _hb_landed_check "$name" "$_hb_body" && return 0; return 1; }
    _hb_submit_settled "$name" && { _wedge_clear "$name"; return 0; }   # DIVE-5299: empty twice, not once
    sleep "${_HB_SUBMIT_RETRY_SEC:-0.5}"
    _hb_send_keys_step "$name" "submit retry (Enter)" Enter || { _hb_landed_check "$name" "$_hb_body" && return 0; return 1; }
    _hb_submit_settled "$name" && { _wedge_clear "$name"; return 0; }
    # DIVE-8269: for /clear the pane is not the witness — the rotated transcript
    # is. Checked BEFORE the wedge mark and the composer clear: a /clear that ran
    # leaves nothing to clear, and the clear's recall arm must not touch a seat
    # that has just started its fresh session.
    if [[ "${text//[[:space:]]/}" == "/clear" ]] && _hb_clear_receipt "$name"; then
      _hb_log "[$name] /clear ACCEPTED although the pane still read '${_HB_COMPOSER_UNSENT:0:60}' after 2 Enters — receipt: ${_HB_CLEAR_RECEIPT} (DIVE-8269)" 2>/dev/null || true
      _wedge_clear "$name"
      return 0
    fi
    # DIVE-9484: before calling it a wedge, ask the TRANSCRIPT and then the
    # PANE. Measured on a box 2026-11-27: a claude seat on a quota-walled token
    # plan answered every wake with `API Error: Request rejected (429) · … quota
    # has been exhausted`, Claude Code put the prompt back in the composer
    # (`Resend your message to try again`), and this branch read that as a
    # composer wedge 50 times in 4.6 h — prescribing a restart that cannot fix a
    # wall and re-waking the same 429 every tick. Each of those prompts HAD
    # landed. So: no landed record → the real wedge below, unchanged (a model
    # error on the pane never masks a submit that failed). Landed and the last
    # turn ended on a model error → "submitted, model refused": the restored
    # draft is cleared so it cannot fire later, the seat is NOT marked wedged,
    # and _hb_wake returns $_HB_WAKE_RC_REFUSED so the tick parks the row on the
    # error line (DIVE-5624's park, on the wake path). Landed and no error → it
    # was delivered; the pane just did not say so.
    _HB_SEND_REFUSED_LINE=""; _HB_SEND_REFUSED_PANE=""
    if [[ "${text//[[:space:]]/}" != "/clear" ]] && _hb_landed_check "$name" "$_hb_body"; then
      local _hb_rpane _hb_rline
      _hb_rpane=$(_hb_pane_capture "$name" 2>/dev/null) || _hb_rpane=""
      if _hb_rline=$(_hb_landed_turn_error "$name") || _hb_rline=$(_hb_pane_model_error "$_hb_rpane" claude); then
        _HB_SEND_REFUSED_LINE="$_hb_rline"
        _HB_SEND_REFUSED_PANE=$(grep -v '^[[:space:]]*$' <<<"$_hb_rpane" | tail -n 15) || _HB_SEND_REFUSED_PANE=""
        _hb_composer_clear "$name" >/dev/null 2>&1 || true
        _wedge_clear "$name"
        _HB_SEND_FAIL_REASON="submitted, model refused (rc 1): the line landed (${_HB_LANDED_EVIDENCE}) and the seat's turn ended on \"${_hb_rline:0:160}\" — not a composer wedge; the restored draft was cleared (DIVE-9484)"
        _hb_log "[$name] ${_HB_SEND_FAIL_REASON}" 2>/dev/null || true
        return 1
      fi
      # Whatever the pane still shows is not this payload's submit, but it may be
      # a remainder (DIVE-4242's tail) that would fire at the next turn boundary
      # (DIVE-4642). C-u + scrub only: the seat may be mid-turn now, and the
      # clear's Up arm could recall a queued message (DIVE-4355).
      sudo -u "agent-${name}" tmux send-keys -t "agent-${name}" C-u 2>/dev/null || true
      _hb_composer_scrub "$name" >/dev/null 2>&1 || true
      _hb_log "[$name] submit ACCEPTED although the pane still read '${_HB_COMPOSER_UNSENT:0:60}' after 2 Enters — the transcript shows it landed: ${_HB_LANDED_EVIDENCE}; composer scrubbed (DIVE-9484)" 2>/dev/null || true
      _wedge_clear "$name"
      return 0
    fi
    # DIVE-4642: the submit failed and we KNOW it. Two things follow, and today
    # neither happened: the seat is marked unhealthy so `5dive supervisor` names
    # it within one tick instead of reporting it busy forever, and the text we
    # typed is REMOVED. Leaving it is not neutral — on the wake-task path the
    # residual is a `/clear` that fires at the target's next turn boundary and
    # wipes a working seat's context.
    local _hb_wedged="${_HB_COMPOSER_UNSENT}"
    _wedge_mark "$name" "${#_hb_wedged}" "$_hb_wedged" "residual"
    if _hb_composer_clear "$name"; then
      _wedge_mark "$name" "${#_hb_wedged}" "$_hb_wedged" "cleared"
      _HB_SEND_FAIL_REASON="submit unverified (rc 1): the composer still held ${#_hb_wedged} chars of non-ghost text after 2 Enters ('${_hb_wedged:0:60}') — the draft has been CLEARED and the seat marked wedged, so nothing of it fires later (DIVE-4642; was DIVE-4242)${_HB_LANDED_MISS:+; transcript: ${_HB_LANDED_MISS}}"
    else
      _HB_SEND_FAIL_REASON="submit unverified (rc 1): the composer still holds ${#_HB_COMPOSER_UNSENT} chars of non-ghost text after 2 Enters ('${_HB_COMPOSER_UNSENT:0:60}') AND the clear did not take — the seat is wedged with a residual draft that may fire at its next turn boundary; it needs 'sudo 5dive agent restart ${name}' (DIVE-4642)${_HB_LANDED_MISS:+; transcript: ${_HB_LANDED_MISS}}"
    fi
    _hb_log "[$name] submit UNVERIFIED — ${_HB_SEND_FAIL_REASON}; returning failure so nothing is claimed on it" 2>/dev/null || true
    return 1
  fi
  sleep 0.4
  # DIVE-7870: a CONTROL line (/clear, /goal clear, /compact) starts no turn on
  # a non-claude TUI — Codex resets the chat and stays idle BY DESIGN, so the
  # leave-idle check below can never pass for it: five Enters, rc 1, and a
  # `heartbeat --fresh` Codex pane seat failed its wake at "/clear injection"
  # every tick and never received a row (box bug 766, teal-fox, 2026-11-07).
  # For a control line the accept signal is the COMPOSER: the typed line has
  # left it. It is still verified — an unsent /clear left in the composer fires
  # at the seat's next turn boundary and wipes a working seat (DIVE-4642), so a
  # line that is still there after the bound fails loudly and is cleared.
  local _hb_ctl=0 _hb_hold=0
  # Same set as _agent_dispatch_is_tui_control (cmd_agent_runtime.sh), matched
  # here so this path never depends on that module being loaded.
  case "${text//[[:space:]]/}" in /clear|/goalclear|/compact) _hb_ctl=1 ;; esac
  while (( tries < 5 )); do
    _hb_send_keys_step "$name" "submit (Enter, attempt $((tries+1)))" Enter || { _hb_landed_check "$name" "$_hb_body" && return 0; return 1; }
    sleep 0.5
    if (( _hb_ctl )); then
      _hb_hold=0; _hb_pane_composer_holds "$name" "$_hb_body" || _hb_hold=$?
      if (( _hb_hold == 1 )); then
        _hb_log "[$name] control line '${_hb_body}' accepted: it left the composer (Enter attempt $((tries+1))); a control line starts no turn, so the seat staying idle is expected (DIVE-7870)" 2>/dev/null || true
        return 0
      fi
    fi
    # idle()==0 means the Enter did not take (still at the prompt) -> retry; any
    # other state (busy/blocked/unknown) means the composer accepted it.
    _hb_agent_idle "$name" 0.4 || return 0
    tries=$((tries+1))
  done
  if (( _hb_ctl )); then
    # DIVE-4642 on this path: do not leave the control line behind to fire later.
    sudo -u "agent-${name}" tmux send-keys -t "agent-${name}" C-u 2>/dev/null || true
    if (( _hb_hold == 2 )); then
      _HB_SEND_FAIL_REASON="submit not verified (rc 1): control line '${_hb_body}' — the seat stayed idle after ${tries} Enter attempts and its composer could not be read, so nobody can say the line left it (composer C-u'd so nothing fires later; DIVE-7870)"
    else
      _HB_SEND_FAIL_REASON="submit not accepted (rc 1): control line '${_hb_body}' was still in the composer after ${tries} Enter attempts and the seat stayed idle (composer C-u'd so nothing fires later; DIVE-7870, DIVE-4642)"
    fi
    _hb_log "[$name] ${_HB_SEND_FAIL_REASON}" 2>/dev/null || true
    return 1
  fi
  # DIVE-4310: this exit was the silent one — five Enters, the seat never left
  # idle, and the function returned 1 with nothing written anywhere.
  _HB_SEND_FAIL_REASON="submit not accepted (rc 1): the seat was still idle after ${tries} Enter attempts — the paste never committed (DIVE-1217 path)"
  _hb_log "[$name] ${_HB_SEND_FAIL_REASON}" 2>/dev/null || true
  return 1
}

# DIVE-7870: does a NON-CLAUDE seat's composer still hold <text>?
#   0 = it does (the line is unsent)   1 = it does not (the line left it)
#   2 = cannot tell (pane unreadable, or no composer found for a glyph runtime)
# Plain capture (no -e): the codex placeholder ("Ask Codex to do anything",
# "Improve documentation in @filename") then reads as text, which is fine — it
# never equals a typed control line.
# - A runtime with a composer GLYPH (codex "›"): the composer is the LAST line
#   led by the glyph. Codex echoes past user messages with the same glyph
#   ("› [5dive-msg …]"), but always ABOVE the composer, so only the last one is
#   read. It holds the text when its content starts with it; a slash-command
#   popup row ("› /clear  start a new chat") is therefore counted as holding
#   too, which is the safe direction (retry, then fail loudly).
# - Any other runtime (marker is a placeholder/footer or unknown): the text
#   appearing anywhere in the bottom 8 non-blank lines counts as holding —
#   again the side that fails loudly, never a false accept.
_hb_pane_composer_holds() {
  local name="$1" text="$2" pane marker line c last="" found=0
  pane=$(sudo -u "agent-${name}" tmux capture-pane -p -t "agent-${name}" 2>/dev/null) || return 2
  [[ -n "${pane//[[:space:]]/}" ]] || return 2
  pane="${pane//$'\xc2\xa0'/ }"
  marker=$(_hb_idle_marker "$(agent_type "$name" 2>/dev/null)" 2>/dev/null) || marker=""
  if [[ "$marker" == "›" || "$marker" == "❯" ]]; then
    while IFS= read -r line; do
      c="${line#"${line%%[![:space:]]*}"}"
      [[ "$c" == "$marker"* ]] || continue
      found=1; c="${c#"$marker"}"
      c="${c#"${c%%[![:space:]]*}"}"; c="${c%"${c##*[![:space:]]}"}"
      last="$c"
    done <<<"$pane"
    (( found )) || return 2
    [[ "$last" == "$text" || "$last" == "$text "* ]] && return 0
    return 1
  fi
  local tail8; tail8=$(grep -v '^[[:space:]]*$' <<<"$pane" | tail -n 8) || return 2
  [[ "$tail8" == *"$text"* ]] && return 0
  return 1
}

# DIVE-4242: the text a seat's composer is holding RIGHT NOW, with ghost text
# excluded. `capture-pane -e` keeps the SGR codes; CC 2.1.267 renders its prompt
# suggestion (promptSuggestionEnabled) as a DIM run `ESC[2m...ESC[0m` after the
# composer glyph, and that run is not input — a plain Enter does nothing to it.
# Anything else after the last `❯` is real unsent input (a paste placeholder,
# a half-typed line). Empty output = composer empty (or unreadable: a pane we
# cannot read is handled by the credential guard before we ever type).
_hb_composer_unsent() {
  local name="$1" raw blk line="" l c esc=$'\e' first=1 bordered=0
  local -a cont=()
  raw=$(sudo -u "agent-${name}" tmux capture-pane -e -p -t "agent-${name}" 2>/dev/null) || { printf ''; return 0; }
  # DIVE-8957 — A SCROLLED COMPOSER HAS NO GLYPH ON SCREEN. A draft taller than
  # the composer's viewport scrolls: Claude Code drops the `❯` line off the top
  # and writes the hidden count into the composer's TOP rule instead —
  # `─── ↑ 2 more ───…` (the `↑ N more` run is DIM). Measured on a live CC 2.1.330
  # pane at 68x24, the size every seat here runs at: a ~530-char vouched send
  # filled the composer, the pane carried no `❯` at all, and the read below
  # returned EMPTY — so an Enter swallowed by the paste ingest read as a submit,
  # no retry Enter was sent, and `agent send` said "sent" (olivia, 2026-11-21
  # 04:40Z and 05:45Z: two QA-WATCH messages sat typed for 20-90 min). So a rule
  # line carrying `↑ N more` BELOW the last `❯` is a draft, and what it reports is
  # the hidden count plus the visible lines up to the bottom rule.
  local scr
  scr=$(sed -E "s/${esc}\[[0-9;?]*[A-Za-z]//g" <<<"$raw" | awk '
    /❯/ { g = NR }
    /^─+ +↑ [0-9]+ more/ { s = NR; m = $0; sub(/^─+ +↑ /, "", m); sub(/ more.*/, "", m) }
    END { if (s > g) print s " " m }')
  if [[ -n "$scr" ]]; then
    local vis
    vis=$(sed -E "s/${esc}\[[0-9;?]*[A-Za-z]//g" <<<"$raw" | awk -v s="${scr%% *}" '
      NR > s && /^─/ { exit }
      NR > s { gsub(/\xc2\xa0/, " "); sub(/^[ \t]+/, ""); sub(/[ \t]+$/, ""); if ($0 != "") o = o (o == "" ? "" : " ") $0 }
      END { printf "%s", o }')
    printf '[↑ %s more lines] %s' "${scr#* }" "$vis"
    return 0
  fi
  # The block from the LAST `❯` line to the end of the pane; no glyph on the pane
  # = empty composer, not a fatal probe.
  blk=$(awk '/❯/ { b = "" ; f = 1 } f { b = b $0 "\n" } END { printf "%s", b }' <<<"$raw")
  [[ -n "$blk" ]] || { printf ''; return 0; }
  # 1) drop DIM runs (ghost text); 2) strip every remaining CSI sequence.
  blk=$(sed -E "s/${esc}\[2m[^${esc}]*(${esc}\[0m|${esc}\[22m)//g; s/${esc}\[[0-9;?]*[A-Za-z]//g" <<<"$blk")
  # The composer glyph is followed by a NO-BREAK SPACE (U+00A0, bytes C2 A0),
  # which [[:space:]] does not match. Measured 2026-09-10 15:58Z on all 13 live
  # seats: without this line every idle composer read as one leftover character,
  # i.e. every wake would have failed the verify and nothing would ever be claimed.
  blk="${blk//$'\xc2\xa0'/ }"
  # DIVE-5299 — A MULTI-LINE DRAFT IS STILL A DRAFT. A composer holding more than
  # one line draws its continuation lines BELOW the `❯` line, indented, down to
  # the composer's bottom border (a `─` rule). Measured on a live CC 2.1.285 pane:
  #     ───────
  #     ❯ RESULT: line one of the message
  #       NEXT: check the sha
  #                                   <- the payload's trailing newline
  #     ───────
  # Reading the `❯` line alone misses every continuation line, so the reader
  # takes them too — but ONLY when that bottom border is found. A pane with no
  # rule under the glyph (a picker, a fixture) keeps the old one-line read, so
  # nothing outside a real composer can start reading as unsent input.
  while IFS= read -r l; do
    l="${l//[$'\t\r']/ }"
    (( first )) && l="${l#*❯}"
    c="${l#"${l%%[![:space:]]*}"}"; c="${c%"${c##*[![:space:]]}"}"
    if (( first )); then first=0; line="$c"; continue; fi
    [[ "$c" == ─* ]] && { bordered=1; break; }
    cont+=("$c")
  done <<<"$blk"
  if (( bordered )); then
    local -a parts=("$line" "${cont[@]}"); line=""
    for c in "${parts[@]}"; do
      case "$c" in ''|'Press up to edit queued messages'|'ctrl+x ctrl+s to send now') continue ;; esac
      line="${line:+$line }$c"
    done
  fi
  # DIVE-4642 — EXCLUDE THE HARNESS'S OWN COMPOSER HINTS, BY CONTENT.
  #
  # `Press up to edit queued messages` is exactly 32 bytes and it is NOT our
  # string (`grep -rn` across src finds nothing): it is Claude Code's own hint,
  # rendered only when at least one message IS queued. So on a mid-turn seat the
  # guard's failure condition and the success it exists to detect coincide — the
  # payload was typed, the Enter queued it, the TUI announced that in the only
  # place this function looks, and the announcement was read as leftover input.
  # Measured on main 2026-09-14 09:12Z (DIVE-4355), and the addendum to
  # community/wiki/an-injected-prompt-can-sit-unsent-while-the-seat-reads-busy-verify-the-submit-before-you-claim.md
  # names the repair: exclude it by CONTENT, not by dim attribute, and treat its
  # presence as a POSITIVE receipt.
  #
  # This is a precondition of the clear that DIVE-4642 added above it, not a
  # cosmetic tidy-up. Without it, `_hb_composer_clear` would fire on a seat that
  # had submitted successfully, and its `Up` arm would RECALL the queued message
  # so the following `C-u` could delete it — destroying the very payload the
  # wake delivered. A guard that is wrong in this direction is worse than none.
  case "$line" in
    'Press up to edit queued messages'|'ctrl+x ctrl+s to send now') line="" ;;
  esac
  printf '%s' "$line"
}

# DIVE-4242: did the Enter take? 0 = composer empty of non-ghost text (the
# payload left it), 1 = text still sitting there (sets _HB_COMPOSER_UNSENT for
# the caller's log line). Waits a beat first so the TUI has redrawn.
#
# _HB_COMPOSER_UNSENT is DECLARED IN src/lib/state.sh, not here. cmd_agent_runtime
# reads it too, and a column-0 assignment in this module would make cmd_heartbeat
# its lazy-dispatch provider — an edge that closes over every verb in the CLI
# (DIVE-4642). This module writes it; core declares it.
_hb_verify_submit() {
  local name="$1"
  sleep "${_HB_SUBMIT_VERIFY_SEC:-0.3}"
  _HB_COMPOSER_UNSENT=$(_hb_composer_unsent "$name")
  [[ -z "$_HB_COMPOSER_UNSENT" ]]
}

# DIVE-5299 — AN EMPTY COMPOSER AT +0.3s IS NOT A SUBMIT. Measured on chill-gorge
# 2026-09-30 14:31Z (publisher): Enter at 04.470, ONE capture at 04.801 read an
# empty `❯`, `_deliver` returned OK — and the seat never started a turn. The
# Enter had landed inside Claude Code's paste ingest and was taken as a NEWLINE;
# the pasted text was drawn into the composer only AFTER the sample. Nine hours
# later the pane still held the message plus two blank lines.
#
# So the verify must read empty TWICE: at +0.3s, and again once the TUI has had
# time to draw whatever it was still ingesting (_HB_SUBMIT_SETTLE_SEC). Text on
# the second read means the Enter was swallowed, and the caller's retry Enter is
# exactly the right move: the composer now holds a drawn draft, which an Enter
# submits. Same rc and _HB_COMPOSER_UNSENT contract as _hb_verify_submit.
_hb_submit_settled() {
  local name="$1"
  _hb_verify_submit "$name" || return 1
  _HB_SUBMIT_VERIFY_SEC="${_HB_SUBMIT_SETTLE_SEC:-1.5}" _hb_verify_submit "$name"
}

# PID of this agent's live inner `claude` process, or empty if not found. This is
# the `claude` the `while true; do claude; ...` wrapper respawns. The bash wrapper
# and tmux lines also contain the claude argv, so exclude them (they carry
# 'while true' / 'tmux'). Non-claude agents (codex/grok/agy/opencode) won't match
# → empty, so both the restart-reclaim rule and the native idle probe simply
# don't apply to them (callers fall back).
_hb_claude_pid() {
  local name="$1"
  ps -u "agent-${name}" -o pid=,args= 2>/dev/null \
    | awk '/\/claude .*--dangerously-skip-permissions/ && !/while +true/ && !/tmux/ {print $1; exit}'
}

# Epoch when this agent's live claude process started, or empty if not found. Its
# start time is the agent's "session identity": a rotation, restart, crash, or
# context reset that exits the process gives the replacement a newer start time
# than any task its predecessor had already claimed.
_hb_claude_started() {
  local name="$1" pid lstart
  pid=$(_hb_claude_pid "$name")
  [[ -n "$pid" ]] || return 1
  lstart=$(ps -o lstart= -p "$pid" 2>/dev/null) || return 1
  [[ -n "$lstart" ]] || return 1
  date -d "$lstart" +%s 2>/dev/null || return 1
}

# --- DIVE-9643: native run-state for a CODEX seat ----------------------------
#
# `claude agents --json` is Claude-only, so every codex seat read "no native
# signal" and fell to the pane-scrape, which cannot read a codex pane (DIVE-7626:
# a dispatcher pane is a log stream, byte-stable at rest, no composer glyph).
# The codex seat writes its own run-state to disk: each turn opens with
# `event_msg/task_started` and closes with `task_complete` or `turn_aborted` in
# its rollout (the same marker pair telegram-codex's turnInFlight reads). Two
# conditions, both measured, or no reading:
#   * a codex process (app-server, TUI, or the bun dispatcher) runs as the seat.
#     An open turn that STARTED BEFORE the newest such process is a turn a
#     restart killed, not one in flight: no reading.
#   * the rollout says so (codex_turn_state, src/lib/codex_rollout.sh). A turn
#     that ended on an error (the usage-limit refusal is one) is no reading, NOT
#     idle: a walled seat is not proof of headroom, and the wall paths
#     (_hb_wall_class, codex_quota) already own it.
# The dispatcher health record (DIVE-7626) answers FIRST when it is definite: it
# also counts an inbox item the turn has not started yet, which the rollout
# cannot see. Echoes idle|busy, rc 0; rc 1 and nothing when there is no reading.

# Epoch the seat's NEWEST codex process started, or rc 1 when none runs. A
# helper codex (the quota probe's `codex exec`) can be newest; that makes a
# real open turn read "predates", i.e. no reading -- the fail-safe direction.
_hb_codex_started() {
  local name="$1"
  ps -u "agent-${name}" -o etimes=,args= 2>/dev/null \
    | awk -v now="$(date +%s)" '
        { n = split($2, p, "/"); b = p[n]; hit = 0
          if (b == "codex" || b == "codex.js") hit = 1
          else if ((b == "node" || b == "bun" || b == "bun.exe") && ($3 ~ /codex/ || $4 ~ /codex/ || $5 ~ /codex/)) hit = 1
          if (hit && (min == "" || $1 + 0 < min + 0)) min = $1 }
        END { if (min == "") exit 1; print now - min }'
}

_HB_CODEX_TURN_STALE_SEC="${_HB_CODEX_TURN_STALE_SEC:-1800}"
_hb_codex_native_state() {
  local name="$1" home="${_HB_CODEX_HOME_ROOT:-/home}/agent-$1" since out disp=""
  since=$(_hb_codex_started "$name") || return 1
  [[ "$since" =~ ^[0-9]+$ ]] || return 1
  if declare -F _agent_dispatcher_turn_state >/dev/null 2>&1 \
     && disp=$(_agent_dispatcher_turn_state "$name" 2>/dev/null); then
    case "$disp" in idle|busy) printf '%s' "$disp"; return 0 ;; esac
  fi
  [[ -n "${CODEX_ROLLOUT_PY:-}" ]] || return 1
  local -a run=(env "CODEX_ROLLOUT_PY=$CODEX_ROLLOUT_PY" python3 - "$home" "$since" "$_HB_CODEX_TURN_STALE_SEC")
  [[ "$(id -u)" == 0 || "$(id -un)" == "agent-${name}" ]] || run=(sudo -n -u "agent-${name}" "${run[@]}")
  out=$("${run[@]}" 2>/dev/null <<'PY'
import os, sys, time
exec(os.environ.get("CODEX_ROLLOUT_PY") or "")
st, _why = codex_turn_state(sys.argv[1], int(sys.argv[2]), int(time.time()), int(sys.argv[3]))
if st in ("idle", "busy"): print(st)
PY
) || return 1
  case "$out" in idle|busy) printf '%s' "$out"; return 0 ;; esac
  return 1
}

# Native run-state for a claude agent via `claude agents --json` (CC ≥2.1.162).
# Far more reliable than scraping the tmux pane, and it distinguishes a genuine
# block (a permission prompt / dialog / input-needed) from working vs idle — a
# distinction the pane-scrape can't make. We match the JSON entry by the agent's
# inner-claude PID so dispatched background sub-agents in the same list are
# ignored, and read that one session's status:
#   idle    -> "idle"            (at rest, no turn in flight)
#   busy    -> "busy"            (a turn is actively running)
#   waiting -> "blocked:<reason>" (waiting on a permission prompt / worker
#              request / sandbox request / dialog / input — surface, don't reclaim)
# Echoes that word and returns 0 on a definite reading; returns 1 (echoes
# nothing) when the signal is unavailable — non-claude CLI, claude not running,
# the binary is missing, or no matching session — so callers fall back to the
# pane-scrape probe. Runs as the agent's own user (its sessions live under that
# user's ~/.claude); the heartbeat tick runs as root, so the sudo is non-interactive.
_hb_agent_native_state() {
  local name="$1" pid bin out st wf
  pid=$(_hb_claude_pid "$name")
  # DIVE-9643: no claude process -> ask the codex reading (rc 1 when it is not
  # a codex seat either, exactly as before).
  [[ -n "$pid" ]] || { _hb_codex_native_state "$name"; return; }
  bin="/home/agent-${name}/.local/bin/claude"
  [[ -x "$bin" ]] || return 1
  # DIVE-7579 (D7): on a local-only box the probe carries the seat unit's quiet
  # env. Without it Claude Code looked up api.anthropic.com at every probe (8
  # lookups, 324 dropped packets in 35 min of the run-5 proof; with it, 0), and
  # `local-only check` said NOT fully local. The probe runs outside the unit, so
  # the unit's drop-in never reaches it.
  local -a qe=()
  declare -F local_only_claude_env >/dev/null 2>&1 && mapfile -t qe < <(local_only_claude_env)
  if (( ${#qe[@]} )); then
    out=$(sudo -n -u "agent-${name}" env "${qe[@]}" "$bin" agents --json 2>/dev/null) || return 1
  else
    out=$(sudo -n -u "agent-${name}" "$bin" agents --json 2>/dev/null) || return 1
  fi
  [[ -n "$out" ]] || return 1
  st=$(jq -r --argjson p "$pid" '.[] | select(.pid==$p) | .status // empty' <<<"$out" 2>/dev/null) || return 1
  [[ -n "$st" ]] || return 1
  if [[ "$st" == "waiting" ]]; then
    wf=$(jq -r --argjson p "$pid" '.[] | select(.pid==$p) | .waitingFor // "input needed"' <<<"$out" 2>/dev/null)
    printf 'blocked:%s' "${wf:-input needed}"; return 0
  fi
  printf '%s' "$st"; return 0
}

# Is the agent at rest right now? Prefer the native `claude agents --json` signal
# (reliable, and it can tell a *blocked* agent apart from a working one); fall
# back to the dumb pane-scrape for non-claude CLIs or when the native signal is
# unavailable. Pane-scrape: sample the pane twice across a short gap — an idle
# agent's pane is byte-identical and shows its input prompt; a working one streams
# output / animates, so the two samples differ.
#
# Exit: 0 = idle, 1 = working/active, 2 = unknown (no signal), 3 = blocked
# (waiting on a permission prompt / dialog / input — native-only). When it
# returns 3 it also sets _HB_IDLE_REASON to the block reason for the caller to
# surface. Callers that must not clobber live work defer on 1 OR 3; reclaim-on-idle
# acts only on a confident 0 (a blocked agent is not idle, so it is never reclaimed).
# --- DIVE-4298: native `busy` is not proof a TURN is in flight -----------------
#
# A Claude Code session reports status `busy` while ANY background shell it
# launched is still alive -- including long after the turn has ENDED. The pane
# says so out loud, on the status line right above the composer:
#
#     ✛ Worked for 9m 11s · done 8:09 AM · 2 shells still running
#
# Measured 2026-09-11 on quinn: an agent-browser Chrome tree orphaned by an
# earlier grading turn held that seat at native `busy` for 1h20m. _hb_agent_idle
# returned 1 on the native word alone, so every tick logged "active
# (mid-turn/conversation)" and the seat could not take a row until a human killed
# Chrome by hand. The reaper that exists for this could not fire either -- see
# _hb_bg_shell_sweep.
#
# Typing a /goal into an idle composer while background shells run is safe; it is
# exactly what a human does at that prompt. So the done line re-opens dispatch.
#
# THE GUARD IS STRICTER HERE THAN ON THE NON-CLAUDE PATH, deliberately. The
# pane-scrape fallback trusts byte-stability plus the composer glyph; a
# native-busy seat must ALSO show a finished status line. Claude Code lets you
# type while it works, so mid-turn the composer is ALSO empty and ALSO renders
# ❯ -- the glyph proves nothing on its own here and the done line is the
# load-bearing half.
_HB_IDLE_BG_SHELLS=""

# The one status line Claude Code keeps directly above the composer: the spinner
# while a turn runs ("✶ Spelunking… (1m 55s · ↓ 6.4k tokens)"), the summary once it
# ends ("✛ Worked for 9m 11s · done 8:09 AM · 2 shells still running"). They share
# the slot, which is why reading THIS line -- not "is the string anywhere in the
# pane" -- is what tells the two apart: a done line from a previous turn can still
# be on screen mid-turn, and a completed turn's tool blocks still carry their own
# elapsed timers. Pure (no tmux), so the unit arms can feed it real captures.
# Walks up from the composer, skipping blanks, rule lines (no alphanumerics) and
# the ⎿ continuation rows Claude prints under the status line.
_hb_pane_status_line() {
  awk '
    { line[NR] = $0 }
    END {
      c = 0
      for (i = NR; i >= 1; i--) if (index(line[i], "❯") > 0) { c = i; break }
      if (c == 0) exit 1
      for (i = c - 1; i >= 1; i--) {
        s = line[i]
        gsub(/^[ \t]+/, "", s); gsub(/[ \t]+$/, "", s)
        if (s == "") continue
        if (s !~ /[A-Za-z0-9]/) continue          # a ─── separator rule
        # A TITLED rule -- "─── DIVE-4263 box readings delivery ──" -- has alphanumerics
        # and is still not a status line. Measured on ops, 2026-09-11: without
        # this the walk stopped on the banner and every such seat read as
        # mid-turn forever (fail-safe, but the fix would be inert for it).
        if (index(s, "─") == 1) continue
        if (index(s, "⎿") == 1) continue          # a continuation row under the status line
        # DIVE-6050: Claude Code 2.1.296 right-aligns "new task? /clear to save
        # 310.1k tokens" between the status line and the composer rule once the
        # context is large. Read as the status line it made every such seat look
        # mid-turn: the owed-restart reap, the roster reap and DIVE-4298 all
        # stopped firing on it (teal-fox, 7 days).
        if (s ~ /\/clear to save [0-9][0-9.,]*[kKmM]? tokens$/) continue
        print s; exit 0
      }
      exit 1
    }' <<<"$1"
}

# Has the turn ENDED? Reads the status line only.
_hb_pane_turn_ended() {
  local st; st=$(_hb_pane_status_line "$1") || return 1
  [[ -n "$st" ]] || return 1
  case "$st" in *"esc to interrupt"*) return 1 ;; esac
  grep -qE '·[[:space:]]*done[[:space:]]+[0-9]{1,2}:[0-9]{2}' <<<"$st"
}

# How many background shells the done line still names; empty when it names none.
_hb_pane_bg_shells() {
  local st; st=$(_hb_pane_status_line "$1") || return 0
  grep -oE '[0-9]+[[:space:]]+shells?[[:space:]]+still[[:space:]]+running' <<<"$st"     | tail -1 | grep -oE '^[0-9]+' || true
}

# Native said `busy`: is the seat actually parked at a finished turn with
# background shells alive? Byte-stability AND the claude composer glyph AND a
# finished status line, all three. Sets _HB_IDLE_BG_SHELLS to the shell count on
# a yes so the caller can say so in the log.
_hb_busy_pane_is_done() {
  local name="$1" gap="${2:-$_HB_IDLE_SAMPLE_SEC}" a b marker
  _HB_IDLE_BG_SHELLS=""
  a=$(_hb_pane_capture "$name") || return 1
  [[ -n "$a" ]] || return 1
  sleep "$gap"
  b=$(_hb_pane_capture "$name") || return 1
  [[ "$a" == "$b" ]] || return 1
  marker=$(_hb_idle_marker claude)
  grep -qF "$marker" <<<"$b" || return 1
  _hb_pane_turn_ended "$b" || return 1
  _HB_IDLE_BG_SHELLS=$(_hb_pane_bg_shells "$b")
  return 0
}

_HB_IDLE_REASON=""
_hb_agent_idle() {
  local name="$1" gap="${2:-$_HB_IDLE_SAMPLE_SEC}"
  _HB_IDLE_REASON=""
  # Native signal first — when present it is authoritative and needs no sampling.
  local native; native=$(_hb_agent_native_state "$name") || native=""
  case "$native" in
    idle)       return 0 ;;
    # DIVE-4298: `busy` also means "a background shell it launched is still
    # alive", not only "a turn is in flight" -- re-read the pane before
    # believing it. Anything short of a proven finished turn stays busy.
    # DIVE-9643: a codex `busy` is an OPEN TURN in its rollout, never a lingering
    # shell, and its pane has no Claude status line to re-read.
    busy)       [[ -n "$(_hb_claude_pid "$name")" ]] || return 1
                _hb_busy_pane_is_done "$name" "$gap" && return 0; return 1 ;;
    blocked:*)  _HB_IDLE_REASON="${native#blocked:}"; return 3 ;;
  esac
  # DIVE-7626: a DISPATCHER seat (codex on telegram/dashboard) answers for
  # itself. Its pane is the dispatcher's log stream: byte-stable at rest and
  # never showing codex's composer glyph, so the pane-scrape below read it
  # "working" FOREVER. Measured on leo 2026-11-03: its turn ended on a usage-
  # limit refusal at 11:20:34Z, and `wake-task` was refused as "mid-turn"
  # before AND after `agent restart` while health.json said no turn was active.
  # The dispatcher's health record names the active turn and the queue depth
  # (DIVE-5608 reads the same record for the restart check). Only a definite
  # reading is taken; none (no dispatcher, a stale or unparseable record)
  # falls through to the pane exactly as before.
  local disp=""
  if declare -F _agent_dispatcher_turn_state >/dev/null 2>&1 \
     && disp=$(_agent_dispatcher_turn_state "$name" 2>/dev/null); then
    case "$disp" in
      idle) return 0 ;;
      busy) return 1 ;;
    esac
  fi
  # Fallback: pane-scrape (codex/grok/agy/opencode, or native unavailable).
  _hb_agent_pane_idle "$name" "$gap"
}

# The pane half of _hb_agent_idle on its own: 0 = idle, 1 = working/active,
# 2 = no signal (no pane to read). Split out for DIVE-5014 so a caller whose
# native reading came back EMPTY can ask the pane without re-running
# `claude agents --json` — `_agent_busy_state` (cmd_selfupdate.sh) is that
# caller. The two-sample diff below is the byte-for-byte body _hb_agent_idle
# always had; the only addition is the status-line check before the sleep.
#
# DIVE-5014: the STATUS LINE can say "a turn is running" in one sample. Two
# shapes: the older "(7s · esc to interrupt)" suffix, and the running spinner
# itself, "✻ Fermenting… (1m 39s · ↓ 9.1k tokens · thought for 2s)" -- measured
# on a live agent-dev pane 2026-09-26, which carried NO "esc to interrupt", so
# the phrase alone would be dead on today's Claude Code. A finished turn's line
# ("✻ Worked for 9m 11s · done 8:09 AM") has no "… (" and does not match.
# Read from _hb_pane_status_line (the one line directly above the composer),
# never from the whole pane: a transcript that merely QUOTES either shape --
# this row's own body did -- must not read busy forever. It can only move a
# verdict toward busy, and it answers without the sleep; the diff is still the
# load-bearing signal (the spinner's timer changes every second). A pane with no
# ❯ composer (codex/agy/...) has no status line, so for those runtimes this is a
# no-op and the diff alone decides, as before.
_hb_agent_pane_idle() {
  local name="$1" gap="${2:-$_HB_IDLE_SAMPLE_SEC}"
  local user="agent-${name}" a b st
  a=$(sudo -u "$user" tmux capture-pane -p -t "agent-${name}" 2>/dev/null) || return 2
  [[ -n "$a" ]] || return 2
  if st=$(_hb_pane_status_line "$a" 2>/dev/null); then
    case "$st" in *"esc to interrupt"*) return 1 ;; esac
    grep -qE '…[[:space:]]*\([0-9]+[smh]' <<<"$st" && return 1
  fi
  # DIVE-7355: hermes draws this in its composer exactly while a turn runs
  # (hermes_cli/cli_tui_mixin.py, _agent_running). Its pane can sit byte-stable
  # for a whole sample while it starts the model, and hermes has no idle marker,
  # so without this a running turn read as idle: `ask` pressed Enter five times
  # and reported its own question unconfirmed (init-smoke 10-31, 3 of 4 cells).
  case "$a" in *"msg=interrupt · /queue"*) return 1 ;; esac
  sleep "$gap"
  b=$(sudo -u "$user" tmux capture-pane -p -t "agent-${name}" 2>/dev/null) || return 2
  [[ "$a" == "$b" ]] || return 1
  # DIVE-1211: the idle-prompt marker is per-runtime. "❯" is CLAUDE's composer
  # glyph only — codex/grok/agy/opencode never render it, so the old hardcoded
  # `grep -q ❯` read every non-claude agent as active FOREVER (byte-stable pane,
  # no ❯ -> return 1) and the heartbeat deferred their nudge every tick, so
  # non-claude agents were never woken to work their board tasks. Byte-stability
  # above is a solid at-rest signal; this marker is the guard that a byte-stable
  # pane is genuinely parked at the composer, not frozen on a permission dialog
  # or a stalled mid-turn (same reason claude required ❯ on top of stability).
  # For a runtime whose idle glyph we haven't verified live, we trust stability
  # alone rather than guess a marker (a wrong marker would re-break idle for it).
  local marker; marker=$(_hb_idle_marker "$(agent_type "$name" 2>/dev/null)")
  [[ -z "$marker" ]] || grep -qF "$marker" <<<"$b" || return 1
  return 0
}

# DIVE-1211: a runtime's IDLE composer marker as a FIXED string (caller matches
# with grep -F), or empty for a runtime whose at-rest glyph hasn't been verified
# live (grok/opencode / unknown) -> callers fall back to byte-stability alone.
# Markers are the pane's ready-for-input signal and are TUI-specific so they
# can't collide: claude "❯", codex "›" (its "gpt-… default · <cwd>" status footer
# accompanies the same composer), antigravity "? for shortcuts" (its idle footer;
# "esc to cancel" is mid-turn and is deliberately NOT an idle marker). Verified
# against live codex/andy + agy panes 2026-07-14. Mirrors wait_agent_input_ready
# (cmd_agent_runtime.sh), but idle-only: it excludes agy's mid-turn "esc to
# cancel" that a *readiness* probe tolerates, so a working agent can't false-read
# as idle here.
_hb_idle_marker() {
  case "$1" in
    claude)       printf '❯' ;;
    codex)        printf '›' ;;
    antigravity)  printf '? for shortcuts' ;;
    # devin renders ❭ for BOTH the composer AND menu selections (the
    # workspace-trust dialog is '❭ 1 Yes, trust …'), and ❭ U+276D sits two
    # codepoints from claude's ❯ U+276F. Key off the composer placeholder
    # instead: unambiguous, and it cannot match a menu row.
    devin)        printf 'Ask Devin' ;;
    *)            printf '' ;;  # grok/opencode/unknown: byte-stability alone
  esac
}

# Resolve a task's DISPLAY ident (e.g. DIVE-560) from its numeric row id. With
# the projects primitive (DIVE-484) the global row id and the per-project display
# number diverge once any non-default project consumes ids, so a goal/nudge built
# from the raw id points at a phantom (e.g. row 570 is really DIVE-560). Every
# agent-facing or logged DIVE-N MUST go through here; the numeric id stays the DB
# and registry key. Falls back to DIVE-<id> if the row vanished, so logs never
# print empty.
_hb_ident() {
  local id="$1" ident
  ident=$(db "SELECT ident FROM tasks WHERE id=${id};" 2>/dev/null) || ident=""
  echo "${ident:-$(task_default_prefix)-${id}}"
}

# DIVE-2244 — THE DISPATCHER CLAIMS. Stamp status='in_progress' + started_at at
# the moment the heartbeat nudges an agent against a specific task.
#
# WHY THIS EXISTS. The whole stuck-work recovery layer keys on this one field:
# the deterministic hard cap, the runaway reaper, orphan reclaim, unwedge, and
# the busy-guard in the tick all read status='in_progress' / started_at. The
# only writer was an INSTRUCTION — the /goal nudge text says "claim it with
# 5dive task start DIVE-N" — and an instruction an agent must remember at the
# moment of action is not a control (DIVE-2146). The dispatcher is the
# mechanism; the instruction is a hope.
#
# WHAT THE BOARD ACTUALLY SHOWS, re-measured at implementation time rather than
# inherited from the ticket. Compliance is PARTIAL and erratic, not zero:
# of tasks closed per day, the share that ever had started_at set ran 23% (14 of
# 61, 2026-07-28), 51% (35 of 68, 07-27), 60% (50 of 83, 07-26). The filing
# ticket reported 0 of 24 and "0 tasks with started_at in 48h"; its six NAMED
# tasks are genuinely NULL, but the aggregate does not hold — 48 rows were
# claimed in that same window. So `in_progress == 0` is a TRANSIENT, not the
# permanent condition the ticket diagnosed.
#
# That correction moves which half of this fix does which job, so state it
# plainly rather than let the ticket's ordering stand:
#   * the false-positive ALARM is only partly a claim problem. in_progress was
#     genuinely 0 at 08:15Z on 2026-07-28 — a real quiet moment, not a dead
#     field. Claiming raises the floor (an agent under nudge now holds a row)
#     but does not by itself make the predicate sound; the probe-conclusiveness
#     half of DIVE-2244, in _hb_stall_sweep, is what addresses the reported
#     firing.
#   * the SILENT half is the one this function fixes outright, and it is the
#     costly one. At 23-60% coverage, most in-flight work was invisible to
#     every recovery rule above: a genuinely runaway or orphaned task in that
#     majority had no recovery path at all and would present as a
#     permanently-todo row nobody notices. Claiming at the nudge takes coverage
#     of dispatcher-driven work to 100% by construction.
#
# The heartbeat already knows the exact task it woke the agent for, so the claim
# belongs here.
#
# KNOWN PROPERTY, not an accident of where the UPDATE landed: THIS CLAIMS ON
# DELIVERY, NOT ON ACCEPTANCE. _hb_wake succeeding means the nudge was SENT into
# the pane. It does not mean the agent read it, understood it, or began. So a
# nudge that lands in a wedged pane produces a row that reads "someone is on
# this" while nobody is — the board asserts work-in-progress from a send. There
# is no acceptance signal available at this layer to claim on instead (the agent
# reading its own nudge is unobservable from here), so delivery is the honest
# ceiling of what the dispatcher can know, and it is stated rather than implied.
#
# What keeps that from becoming a silent permanent stall is that the recovery
# net behind it does NOT depend on the same unreliable liveness read. Of the
# three reclaim rules in _hb_reclaim, rule (c) — the hard cap at
# everyMin*_HB_STALE_MULT — is UNCONDITIONAL: pure arithmetic on age_min, no
# _hb_agent_idle call, and its `/goal clear` is best-effort (`|| true`) so a dead
# pane cannot gate the requeue. Only rule (b) consults the idle probe. So if the
# probe is wrong in the busy direction (a hung process that still reads alive),
# rule (b) misses and the worst case is a BOUNDED stall to the budget, then a
# requeue; a second overrun blocks + escalates to a human rather than churning.
# A wrong probe cannot produce a task that is neither re-nudged nor reclaimed.
# tests/heartbeat_dispatcher_claim_unit.sh fences this directly rather than
# leaving it to a reading of the code.
#
# NARROW BY CONSTRUCTION — this must not become a way for a tick to rewrite rows:
#   * called ONLY inside the _hb_wake success branch, so a tick that wakes nobody
#     (not due / busy / no work / spread-deferred / wake failed) mutates nothing;
#   * WHERE status='todo' AND kind='standard' — never stomps a row something else
#     already moved between the wake and this stamp, and never touches a
#     recurring TEMPLATE (starting one silently retires it, DIVE-2055/2059);
#   * started_at=datetime('now') — a claim is only ever made from `todo`, and a
#     todo row has NO live attempt, so the clock is the claim's, not an older one's.
#     DIVE-4253: it used to be COALESCE(started_at, now), which kept the started_at
#     a gate-answered row carried back from its previous attempt (`task need` ->
#     blocked -> answer -> todo clears nothing). The next claim then inherited an
#     hours-old clock and _hb_reclaim reaped it on its FIRST tick — measured
#     2026-09-10: DIVE-4218 claimed 22:30:21Z, reaped 22:35:09Z; DIVE-4214 gate
#     answered 22:28:11Z, reaped 22:30:13Z. One wasted attempt per gated row.
#     `task start` on an already-in_progress row stays a no-op (it COALESCEs on
#     in_progress only), so the DIVE-2244 idempotence arm still holds.
#
# Returns nonzero when the claim did not land, so the caller can say so out loud
# rather than logging a claim it never made. Never exits: the agent is already
# awake by this point, and a db hiccup must not abort the tick.
_hb_claim_task() {
  local name="$1" id="$2" n=""
  # DIVE-3251: first_started_at is stamped by the SAME COALESCE, because DIVE-2244
  # moved the authoritative start to this function — a first-start record written
  # only by `task start` would be NULL for the majority of rows, which is the
  # blindness this column exists to remove. Seeded from started_at too, so a row
  # already claimed when this ships keeps its real start.
  db "UPDATE tasks SET status='in_progress',
        started_at=datetime('now'),
        first_started_at=COALESCE(first_started_at, started_at, datetime('now')),
        updated_at=datetime('now')
      WHERE id=${id} AND status='todo' AND kind='standard';" 2>/dev/null || return 1
  # Confirm from the ROW, not from the UPDATE's exit code — sqlite exits 0 on an
  # UPDATE that matched nothing, which is precisely the case we must not report
  # as a claim.
  n=$(db "SELECT COUNT(*) FROM tasks WHERE id=${id} AND status='in_progress' AND started_at IS NOT NULL;" 2>/dev/null) || return 1
  [[ "$n" == "1" ]] || return 1
  db "DELETE FROM task_prefs WHERE key='start_now_${id}';" 2>/dev/null || true   # DIVE-12113: once per row
  # DIVE-2541: THE CLAIM IS A START, SO IT GOES ON THE LEDGER.
  #
  # DIVE-2244 moved the authoritative start from `task start` to this function, and
  # the ledger emit stayed behind on the verb. Measured 2026-08-02 over the ledger's
  # whole life: the dispatcher claimed 94 distinct tasks and 85 of them carry NO
  # task.started event, while the verb fired 13 times. The instrumentation was still
  # attached to the path that had stopped being the main one, and it fired often
  # enough to look alive — which is why nobody caught it for four days.
  #
  # authority=dispatcher, NOT self. The agent has not acted at this point; the
  # dispatcher moved the row on its behalf. Writing `self` here would be a false
  # claim of exactly the kind v0.18 exists to delete — actor keeps its meaning
  # (whose queue this is) and authority says who actually moved it, so a reader can
  # tell a dispatcher claim from an agent that ran the verb.
  #
  # The DEFAULT idem_key (kind|ident|task_id|hash(detail)) is deliberate: it is
  # constant per task, so a task reclaimed to todo and re-claimed records its FIRST
  # claim only. The chain reader asks "was this started, and under whose authority",
  # not "how many times" — and a UNIQUE collision is a silent no-op, so this can
  # never inflate the ledger. Losing re-claim COUNT is the safe direction; a
  # per-claim key would let a nudge loop write unbounded rows.
  ledger_emit "task.started" ident="$(_hb_ident "$id")" task_id="$id" \
    actor="$name" authority="dispatcher" \
    detail="heartbeat claim (DIVE-2244)" || true
  # DIVE-3932: THE RUN BEGINS HERE, not at the seat's `task start`. The dispatcher
  # claim IS the activation — the comment above records that the dispatcher moved
  # 94 rows while the verb fired 13 times, so anchoring the attempt to the verb
  # would leave the great majority of real attempts with no run at all, which is
  # the same instrumentation drift that ticket is about. The seat's own `task
  # start` finds this run open for its agent and REUSES it (run_open is idempotent
  # per task+agent+open run), so one activation stays one attempt.
  #
  # The 5th arg is the seat the row was claimed FOR: the run belongs to that agent,
  # not to the root dispatcher process executing this line.
  run_open "$id" "$(_hb_ident "$id")" "heartbeat dispatch" "" "$name" >/dev/null 2>&1 || true
  return 0
}

# Flip one in_progress task back to todo. Clears started_at so its age and the
# per-task nudge counter both restart cleanly, and stamps updated_at. Best-effort
# (a dead db or already-moved task is harmless). Logs why.
#
# DIVE-3251 — WHAT THIS CLEARS AND WHAT IT MUST NOT.
# The started_at=NULL is DELIBERATE and stays: this function's whole job is to
# hand the row back as a clean slate, and the age math below
# (COALESCE(started_at, created_at)) plus the per-task nudge counter both key off
# it. What was WRONG was that started_at was also the only board-visible evidence
# that work had ever happened, so every reclaim silently converted "worked on for
# 90 minutes" into "never started" — 58 rows fleet-wide, 16 of them still open,
# and main could only defend a working seat by going and reading git.
# `first_started_at` now carries that evidence and IS NOT IN THIS UPDATE. Do not
# add it: the reset field and the evidence field are separate on purpose, and
# putting them back together re-opens this defect.
#
# The reclaim also EMITS ITS OWN LEDGER EVENT. It could not be counted before:
# the task.started emit above deliberately uses a constant per-task idem_key, so
# a UNIQUE collision silently drops every re-claim and the ledger records the
# FIRST claim only. That is the right trade there (a nudge loop must not be able
# to write unbounded rows) but it left reclaim cycles invisible to any reader —
# and `task start` writes no audit row either, so separating "the start never
# wrote" from "it wrote and something cleared it" took a second store and a lot
# of luck. This event carries a per-reclaim idem_key (kind|id|epoch) so cycles
# ARE countable, and its detail records the started_at value being erased, which
# is the fact the row itself is about to stop carrying.
#
# DIVE-4104 — TWO MODES, ONE ERASURE SITE. The fourth argument selects what
# happens to the HANDOFF; the claim reset (status todo, started_at cleared,
# first_started_at preserved because this is the only writer that clears it) is
# identical in both and stays in exactly one statement, which is what the
# structural arm in tests/task_first_started_at_unit.sh exists to hold.
#
#   clean         (default) — the row goes back as buildable work. Unchanged.
#   keep-handoff  — the row goes back into the VERIFIER's queue: assignee is
#                   re-asserted to the row's verifier and the delivery stamps
#                   are left alone, so `task show` still prints
#                   `handoff: delivered (awaiting verifier ACK)`. Guarded on
#                   verifier set and the delivery being live and ungraded, so
#                   it can never invent a handoff.
_hb_reclaim_to_todo() {
  local name="$1" id="$2" why="$3" mode="${4:-clean}"
  # Read the value BEFORE the UPDATE destroys it — the whole point is that the
  # erased timestamp survives somewhere a reader can find it.
  local prev_started
  prev_started=$(db "SELECT COALESCE(started_at,'') FROM tasks WHERE id=${id};" 2>/dev/null) || prev_started=""
  # The mode's two fragments. Written as plain single-quoted shell strings and
  # NEVER with backticks: this whole statement is one double-quoted string, so a
  # backticked column name inside even a comment would be executed by the shell.
  local _set_extra="" _where_extra="" vfier=""
  if [[ "$mode" == "keep-handoff" ]]; then
    vfier=$(db "SELECT COALESCE(verifier,'') FROM tasks WHERE id=${id};" 2>/dev/null) || vfier=""
    _set_extra=", assignee=verifier"
    # DIVE-4385 -- "live and ungraded" has to EXCLUDE a bounced delivery, or the
    # guard's own claim above ("it can never invent a handoff") is false: a
    # rejected row keeps handoff_delivered_at set and this guard could not tell.
    _where_extra=" AND verifier IS NOT NULL AND verifier<>'' AND maker_agent IS NOT NULL AND handoff_delivered_at IS NOT NULL AND handoff_ack_at IS NULL AND (handoff_rejected_at IS NULL OR handoff_rejected_at < handoff_delivered_at)"
  fi
  db "UPDATE tasks SET status='todo'${_set_extra}, started_at=NULL, updated_at=datetime('now')
      WHERE id=${id} AND status='in_progress'${_where_extra};" 2>/dev/null || true
  # NANOSECONDS, not seconds. lifecycle_events has a UNIQUE index on idem_key and
  # a collision is a SILENT no-op — exactly how task.started lost its re-claims.
  # A second-granularity key is enough for the real cadence and NOT enough for a
  # guarantee, and "enough in practice" is what makes a counter quietly wrong
  # later. Caught by tests/task_first_started_at_unit.sh, whose two reclaims land
  # in the same second.
  local now_stamp; now_stamp=$(date -u +%s%N 2>/dev/null) || now_stamp=""
  local _detail="reclaim -> todo (DIVE-3251); why=${why}; cleared started_at=${prev_started:-<empty>}"
  [[ "$mode" == "keep-handoff" ]] && _detail="reclaim -> verifier queue, delivery preserved (DIVE-4104); why=${why}; cleared started_at=${prev_started:-<empty>}"
  ledger_emit "task.reclaimed" ident="$(_hb_ident "$id")" task_id="$id" \
    actor="$name" authority="dispatcher" \
    idem="task.reclaimed|${id}|${now_stamp}" \
    detail="$_detail" || true
  # DIVE-4866: the reaper's kill as a receipt (stuck). Counters and a reason
  # class only, never transcript text (main's review, change 3). Additive only;
  # see src/lib/reflex.sh.
  local _rx_reason _rx_age="" _rx_now _rx_then
  _rx_reason=$(reflex_reap_reason_class "$why" 2>/dev/null) || _rx_reason="other"
  _rx_now=$(date -u +%s 2>/dev/null) || _rx_now=""
  _rx_then=$(date -u -d "${prev_started:-x} UTC" +%s 2>/dev/null) || _rx_then=""
  [[ "$_rx_now" =~ ^[0-9]+$ && "$_rx_then" =~ ^[0-9]+$ ]] && _rx_age=$(( (_rx_now - _rx_then) / 60 ))
  # authority=dispatcher, as on task.reclaimed above: without it the reaper's own
  # receipt reads as the reaped seat's work to _hb_seat_advanced.
  reflex_receipt policy=stuck ident="$(_hb_ident "$id" 2>/dev/null)" task_id="$id" actor="$name" authority="dispatcher" \
    result="reclaim" candidates="leave,reclaim" \
    signals="$(jq -cn --arg r "$_rx_reason" --arg a "${_rx_age:-}" --arg m "$mode" '{reason:$r, claim_age_min:($a|tonumber? // null), mode:$m}' 2>/dev/null)" \
    effect="$(jq -cn --arg t "$(_hb_ident "$id" 2>/dev/null)" --arg s "$name" '{task:$t, seat:$s, to:"todo"}' 2>/dev/null)" \
    2>/dev/null || true
  # DIVE-3932 acceptance: A CRASH MUST LEAVE A FAILED RUN, NOT NO RUN. This sweep
  # is where an attempt that died without reaching any boundary is finally
  # observed — the process is gone, so nothing on the seat's side can close its
  # own run. Status `abandoned`, never `failed`: we know the attempt stopped, we
  # do NOT know that it errored, and error_class carries the sweep's own reason
  # (orphan-by-restart, stall, ceiling) rather than a fault we did not witness.
  # Scoped to the reclaimed seat's run, so a row another agent is legitimately
  # working is untouched.
  if [[ "$mode" == "keep-handoff" ]]; then
    _run_close_for_task "$id" abandoned reclaimed_to_verifier "$name" "$why" || true
    _hb_log "[$name] reclaimed $(_hb_ident "$id") -> todo on verifier ${vfier:-?}, still DELIVERED ($why) — not bounced to the maker (DIVE-4104)"
  else
    _run_close_for_task "$id" abandoned reclaimed_to_todo "$name" "$why" || true
    _hb_log "[$name] reclaimed $(_hb_ident "$id") -> todo ($why)"
  fi
}

# ---------------------------------------------------------------------------
# DIVE-4104 — THE RECLAIM LOOP. Measured over the 7 days to 2026-09-08: the
# heartbeat reclaimed quinn's claimed rows 88 times across 40 distinct rows
# (51 `idle`, 31 `session gone`, 6 real 45m overruns), and 17 deliveries that
# week carry "re-delivery of the same pass, not rework" — a grade that was in
# flight got destroyed and the row went round again. Three of those four
# buckets are not neglect at all:
#
#   * `idle` on a WALLED seat. quinn's account was quota-walled 840 min on
#     09-07 and 540 min on 09-08. A seat sitting on "⚠ Usage limit reached" is
#     byte-identical to an abandoned one through `_hb_agent_idle`, which reads
#     a pane, not a reason. So the wall did not PAUSE the grade, it DESTROYED
#     it — and the supervisor already knows better: it classifies exactly that
#     pane `quota-exhausted` (supervisor_events), which is the fact the
#     reclaimer never asked for.
#   * `session gone` on a row that is ALREADY DELIVERED. DIVE-2560 exempted a
#     delivered, unacked verifier-held row from the idle-stall and hard-cap
#     arms and deliberately left rule (a) firing, on the reasoning that a truly
#     gone session should re-present the row fresh. That is right about the
#     NUDGE and wrong about the DELIVERY: the reclaim hands the row back as a
#     clean slate, and a clean slate is what lets it be picked up as buildable
#     work again. The maker has nothing to do — the pass is delivered — so the
#     re-delivery round is pure churn, and each one wakes a fresh maker session
#     that reloads a PR it had already closed out.
#   * `session gone` on a seat whose WORKSPACE for the row survived. A restart
#     that leaves the branch it pushed sitting in a local checkout has not lost
#     the work; re-presenting the row from a clean slate throws away the claim
#     and the run for nothing.
#
# The 45m budget arm (6 of 88) is left exactly as it was: those are real
# overruns and requeueing them is correct.
# ---------------------------------------------------------------------------

# DIVE-4104 — how long a quota-walled seat's claim is held rather than
# reclaimed. Echoes the epoch until which `name`'s claims are PARKED, or empty
# when the seat is not currently walled.
#
# The authority is the supervisor's LATEST observation for the agent, not a
# scan for any wall ever seen: a seat that was walled at 09:00 and healthy at
# 09:10 is not walled, and the reclaimer must act on the current reading. Only
# `quota-exhausted` parks; every other classification (including `stalled`,
# which is what an idle-stranded seat reads as) falls through to the ordinary
# rules, so this can never park a genuinely abandoned claim.
#
# THE CAP IS NOT OPTIONAL AND IT IS NOT INFINITE. A park with no deadline is a
# wedge: the seat never transitions, the claim is never reclaimed, and the row
# is invisible to every other rule in this file. The wall itself sometimes
# names its resume time (`quotaDeadline` in the observation's signals) and
# sometimes does not — the supervisor writes the literal string `unknown` when
# the refusal names no parseable deadline. When it IS parseable the park runs
# to that deadline plus one tick, so the seat gets a whole tick after the wall
# lifts to resume on its own before anything is taken off it. When it is not,
# the park runs 6h from the observation — long enough to cover the 840-minute
# and 540-minute walls measured on this account only in the parseable case, and
# deliberately SHORTER than those in the unknown case: an unparseable wall is
# not evidence the seat is alive, so the fallback has to expire on its own.
_HB_QUOTA_PARK_FALLBACK_SEC=21600   # 6h — the unknown-deadline cap
# DIVE-4206 — the SEAT'S OWN observation, unchanged from DIVE-4104. Split out so
# the profile-peer arm below can ask the same question of another seat without a
# second copy of the deadline arithmetic.
_hb_quota_park_until_seat() {
  local name="$1" everyMin="${2:-5}"
  local row cls sigts deadline base_epoch
  # ORDER BY id, not ts: two observations can share a second and `id` is the
  # only total order the table guarantees.
  local dl_ep
  row=$(db "SELECT classification || '|' || ts || '|' ||
                   COALESCE(json_extract(signals, '\$.signals.quotaDeadlineEpoch'), '') || '|' ||
                   COALESCE(json_extract(signals, '\$.signals.quotaDeadline'), '')
              FROM supervisor_events
             WHERE agent=$(sqlq "$name")
             ORDER BY id DESC LIMIT 1;" 2>/dev/null) || return 0
  [[ -n "$row" ]] || return 0
  cls="${row%%|*}"; row="${row#*|}"
  sigts="${row%%|*}"; row="${row#*|}"
  dl_ep="${row%%|*}"; deadline="${row#*|}"
  [[ "$cls" == "quota-exhausted" ]] || return 0
  # DIVE-4328 — THE WALL'S OWN RESET TIME, and it is the FIRST question asked.
  # Until this row the only stored column was the one above, which holds the
  # three-state parse (live/lapsed/unknown) and never a time — so the `date -d`
  # below could not succeed on any input the supervisor has ever written, and
  # every park on this box silently took the 6h fallback. A fallback rebased on
  # the newest observation does not expire while the pane keeps rendering the
  # same dead refusal: codex held DIVE-4290 for 5h past a reset time its own
  # wall had printed and the supervisor had already parsed.
  #
  # A PAST EPOCH IS AN ANSWER, NOT AN ABSTENTION. It is returned exactly as a
  # future one is, so `_hb_quota_parked` reads `now >= until` and the park is
  # over — that is the whole self-un-parking half of this fix. Falling through
  # to the 6h cap on a lapsed deadline would be the wedge again, one branch
  # further down.
  if [[ "$dl_ep" =~ ^[0-9]+$ ]]; then
    printf '%s' "$(( dl_ep + everyMin * 60 ))"; return 0
  fi
  # Back-compat, and only that: events written BEFORE this row carry no epoch
  # column. If the string one ever holds something `date` can read, honour it.
  if [[ -n "$deadline" && "$deadline" != "unknown" && "$deadline" != "null" \
        && "$deadline" != "live" && "$deadline" != "lapsed" ]]; then
    local dl_epoch
    dl_epoch=$(date -u -d "$deadline" +%s 2>/dev/null) || dl_epoch=""
    if [[ "$dl_epoch" =~ ^[0-9]+$ ]]; then
      printf '%s' "$(( dl_epoch + everyMin * 60 ))"; return 0
    fi
  fi
  # No parseable deadline: 6h from the observation, then the park expires and
  # the ordinary rules apply again.
  base_epoch=$(date -u -d "${sigts} UTC" +%s 2>/dev/null) || base_epoch=""
  [[ "$base_epoch" =~ ^[0-9]+$ ]] || return 0
  printf '%s' "$(( base_epoch + _HB_QUOTA_PARK_FALLBACK_SEC ))"
}

# DIVE-4206 — THE WALL IS AN ACCOUNT'S, NOT A SEAT'S. The auth profile is pooled,
# so when it is exhausted every seat on it is frozen at once — but each seat is
# classified from its OWN pane, and a pane is only read when the supervisor got a
# capture. Measured 2026-09-10 02:24-02:45Z: dev, dev3 and ops were all sitting
# on the same session-limit banner (shared `mark` profile) and the reclaimer took
# claims off two of them. Asking the profile, not just the seat, means one
# readable pane parks every claim on the account instead of one.
#
# THE HEADROOM VETO IS WHAT KEEPS THIS FROM BEING A NEW WEDGE. Peer evidence is
# second-hand and can be stale, so it parks only while the profile has NO proven
# headroom — _hb_account_has_headroom returns 0 the moment any seat on the pool
# is natively idle/busy, which is ground truth that the pool is under its limit
# (DIVE-1666). The seat's OWN reading is first-hand and is never vetoed. Both
# arms stay bounded by the same deadline/6h cap, so no park outlives its reason.
#
# A solo profile (`@self:<name>`, the default when a seat declares none) has no
# peers by construction and short-circuits to the seat's own answer.
_hb_quota_park_until() {
  local name="$1" everyMin="${2:-5}"
  local own; own=$(_hb_quota_park_until_seat "$name" "$everyMin")
  [[ "$own" =~ ^[0-9]+$ ]] && { printf '%s' "$own"; return 0; }
  local reg acct; reg=$(registry_read 2>/dev/null) || return 0
  [[ -n "$reg" ]] || return 0
  acct=$(jq -r --arg n "$name" '.agents[$n].authProfile // empty' <<<"$reg" 2>/dev/null) || return 0
  [[ -n "$acct" && "$acct" != "null" ]] || return 0
  _hb_account_has_headroom "$name" "$acct" "$reg" && return 0
  local peer best="" p
  while IFS= read -r peer; do
    [[ -n "$peer" && "$peer" != "$name" ]] || continue
    p=$(_hb_quota_park_until_seat "$peer" "$everyMin")
    [[ "$p" =~ ^[0-9]+$ ]] || continue
    if [[ -z "$best" ]] || (( p > best )); then best="$p"; fi
  done < <(jq -r --arg a "$acct" '
      .agents | to_entries
      | map(select((.value.authProfile // ("@self:" + .key)) == $a))
      | .[].key' <<<"$reg" 2>/dev/null)
  [[ -n "$best" ]] && printf '%s' "$best"
  return 0
}

# DIVE-4104 — is `name` quota-walled right now, with the park still in force?
# Echoes the human-readable remainder on the park path so the log line can say
# how long it holds. rc 0 = park (do not reclaim), rc 1 = act normally.
_hb_quota_parked() {
  local name="$1" everyMin="${2:-5}"
  local until_epoch now
  until_epoch=$(_hb_quota_park_until "$name" "$everyMin") || return 1
  [[ "$until_epoch" =~ ^[0-9]+$ ]] || return 1
  now=$(date -u +%s)
  (( now < until_epoch )) || return 1
  printf '%s' "$(( (until_epoch - now) / 60 ))"
  return 0
}

# ---------------------------------------------------------------------------
# DIVE-4328 — A PARK A HUMAN HAS TO END IS NOT A PARK.
#
# The two arms in `_hb_reclaim` below HOLD a claim while the seat is walled, and
# that half worked. What had no owner was the other edge. When the wall's own
# reset time passes, the claim stops being parked and the seat is an idle
# process holding an in_progress row nothing is driving — and the claim age the
# park froze is still on the clock. Measured 2026-09-11 on codex/DIVE-4290: the
# reset time passed, no tick restarted or woke the seat, and when a human
# eventually forced a wake the very next tick reaped the row on a `started_at`
# from before the park.
#
# THE PARK IS NOT RECORDED ANYWHERE, AND IT MUST NOT BE. The first cut of this
# dropped a marker file at park time naming the epoch it ran to. That is a
# second copy of a fact the record already holds, and a copy is a thing that can
# be stale — it leaked across scenarios inside a single test run on the first
# try. Everything needed is already in the seat's newest observation: the
# classification says a wall was read, the reset epoch (DIVE-4328's new signal)
# says when it lifts. A park that has ENDED is therefore a derivable state, not
# a stored one:
#
#     newest observation is quota-exhausted
#   AND it carries a reset time the WALL ITSELF printed
#   AND that time, plus the one-tick grace the park adds, has passed
#
# ONLY A WALL-NAMED TIME. A park that fell to the blind 6h cap
# (_HB_QUOTA_PARK_FALLBACK_SEC — an unparseable refusal, which is most of them)
# is NOT un-parked here and its rows keep their clocks. The cap is a guess that
# the wall is probably over by now; crediting a full fresh budget off a guess is
# a guess on a guess, and this row's axis is the reset time the wall named. The
# ordinary rules own those rows exactly as they did before.
#
# THE RE-STAMP IS ITS OWN LATCH. It moves only rows whose clock predates the
# park end, so the tick after it fires matches zero rows and the whole function
# is a silent no-op — no marker, no column, nothing to keep in sync. A row
# claimed after the wall lifted keeps its real age for the same reason.
#
# RESIDUAL, stated: this reads the seat's OWN observation. DIVE-4206 also parks
# a seat on a PEER's wall (same auth profile, one readable pane); such a seat is
# still released by `_hb_quota_parked` on the same deadline, but its clock is
# not re-stamped here. Fixing that means walking the profile a second time and
# the peer's deadline is second-hand evidence for a write to this seat's rows.
#
# THE COMMON TICK PAYS NOTHING (DIVE-4328 iteration 3). The newest-observation
# read used to be an unconditional `db` call at the top of every `_hb_reclaim`,
# i.e. one extra sqlite3 fork per seat per tick on the overwhelmingly common
# path where no seat is parked at all. `_hb_reclaim` now folds that read into
# the SAME sqlite invocation it already makes for the seat's rows and hands the
# answer down as $3 (`_HB_QUOTA_UNPARK_PREFETCHED` says it did), so the cheap
# predicate below — is this seat quota-exhausted, and does the record carry a
# wall-named epoch — is decided in bash with no process at all, and a tick with
# nothing parked spends exactly zero queries here. The two-argument form still
# queries for itself, so a direct caller keeps the old contract.
#
# _HB_UNPARK_RESTAMPED is set on every call: 1 only when this call actually
# moved a clock, which is the caller's signal that any row ages it read before
# the un-park are now stale and must be re-read.
_hb_quota_unpark() {  # <name> <everyMin> [<prefetched record>] — rc is ALWAYS 0; never aborts a tick
  local name="$1" everyMin="${2:-5}" row cls dl_ep dl_st cx_err until_epoch now restamped held
  _HB_UNPARK_RESTAMPED=0
  if (( $# >= 3 )); then
    row="$3"
  else
    row=$(db "SELECT classification || '|' ||
                     COALESCE(json_extract(signals, '\$.signals.quotaDeadlineEpoch'), '') || '|' ||
                     COALESCE(json_extract(signals, '\$.signals.quotaDeadline'), '') || '|' ||
                     COALESCE(json_extract(signals, '\$.signals.codexQuota.lastTurn.error'), '')
                FROM supervisor_events
               WHERE agent=$(sqlq "$name")
               ORDER BY id DESC LIMIT 1;" 2>/dev/null) || return 0
  fi
  [[ -n "$row" ]] || return 0
  IFS='|' read -r cls dl_ep dl_st cx_err <<<"$row"
  [[ "$dl_ep" =~ ^[0-9]+$ ]] || return 0
  if [[ "$cls" == "quota-exhausted" ]]; then
    until_epoch=$(( dl_ep + everyMin * 60 ))
  elif [[ "$dl_st" == "lapsed" && "$cx_err" == "usage_limit_exceeded" ]]; then
    # DIVE-7626 — THE OBSERVATION AFTER THE RESET IS NO LONGER quota-exhausted.
    # Once the reset passes, the codex join says `recovered` -> `lapsed`, the
    # classifier disarms its quota branch, and the arm above can never match:
    # the supervisor re-observes every 10 min, so the one-tick grace always
    # outlived the last quota-exhausted row and this function never fired on a
    # codex seat. The rollout record is first-hand: the NEWEST turn was refused
    # and its window has since reset, so no turn ran after the wall. A codex
    # seat never retries on its own, so there is no grace to wait out.
    until_epoch="$dl_ep"
  else
    return 0
  fi
  now=$(date -u +%s)
  # Still inside the park (including the deliberate one-tick grace that lets the
  # seat resume on its own before anything is taken off it) — nothing to do.
  (( now >= until_epoch )) || return 0
  # (1) the budget clock. A park is time the seat was TOLD not to work; charging
  # it to the claim is how this invariant failed. `first_started_at` is NOT in
  # this UPDATE — the board-visible evidence that work started stays where
  # DIVE-3251 put it, and only the reclaimer's clock moves.
  restamped=$(db "UPDATE tasks SET started_at=datetime('now'), updated_at=datetime('now')
                   WHERE assignee=$(sqlq "$name") AND status='in_progress'
                     AND started_at IS NOT NULL
                     AND started_at <= datetime(${until_epoch}, 'unixepoch');
                  SELECT changes();" 2>/dev/null) || restamped=0
  [[ "$restamped" =~ ^[0-9]+$ ]] || restamped=0
  # Zero is the steady state, not a failure: either the park was already ended
  # by an earlier tick, or the seat holds nothing. Silent, and NO wake — a wake
  # on every tick of a stale observation is the churn this file exists to stop.
  (( restamped > 0 )) || return 0
  _HB_UNPARK_RESTAMPED=1
  _hb_log "[$name] quota park ENDED at the reset time its own wall printed — un-parked by this tick; re-stamped the budget clock on ${restamped} held row(s) so none is reaped on a pre-park claim age (DIVE-4328)"
  # (2) the wake. Only onto a row the seat is genuinely still holding. `_hb_wake`
  # is the single choke point that already starts the unit if it is down, waits
  # for the session and injects the goal — the deliverable's "restart, tick,
  # wake" is that function, not a second copy of it.
  held=$(db "SELECT id FROM tasks WHERE assignee=$(sqlq "$name") AND status='in_progress'
              ORDER BY COALESCE(started_at, created_at) ASC LIMIT 1;" 2>/dev/null) || held=""
  [[ "$held" =~ ^[0-9]+$ ]] || return 0
  if _hb_wake "$name" false "$held" "$(_hb_ident "$held")"; then
    _hb_log "[$name] un-park woke the seat onto $(_hb_ident "$held") (DIVE-4328)"
  else
    _hb_log "[$name] un-park could NOT wake the seat onto $(_hb_ident "$held"): ${_HB_WAKE_FAIL_REASON:-<no reason recorded>} — the claim is un-parked and its clock is fresh either way (DIVE-4328)"
  fi
  return 0
}

# DIVE-4104 — does the workspace this row was being worked in still exist?
#
# The only branch binding the board records mechanically is the one a push
# wrote to `ship_events`, so that is what this asks about: the latest branch
# pushed for this task, resolved in the local checkouts. A branch still sitting
# in a local checkout means the restarted seat can pick the work up where it
# left off; nothing was lost, so nothing needs re-presenting from scratch.
#
# UNKNOWN IS NOT INTACT. No push, no branch, an unreadable checkout root — all
# return 1, and rule (a) then reclaims exactly as it did before. This function
# may only ever SUPPRESS a reclaim on positive evidence; a probe that cannot
# see is never allowed to hold a claim (the failure it would cause — a wedged
# claim nothing can take back — is worse than the churn it would prevent).
#
# A REF IS NOT A WORKSPACE (DIVE-4104 iteration 2). The first cut asked
# `git rev-parse --verify refs/heads/<branch>` per checkout. `refs/heads` is
# per-CLONE, not per-worktree: the ~700 checkouts under this root share a
# handful of `.git` directories, so that question resolves to "somebody once
# pushed this branch from this host" — true for nearly every branch ever — and
# it answered INTACT for branches checked out in zero worktrees. Since rule (a)
# reacts with a bare `continue`, the row then skipped (b) and (c) too: a dead
# session would have held such a row forever, with no counter and no ledger
# event. So the probe asks the per-worktree question instead: does a LIVE
# worktree of this clone have that branch checked out right now?
# `git worktree list --porcelain` is the only reader that knows, and a listed
# worktree whose DIRECTORY is gone is not a workspace — git still carries the
# admin record of a deleted checkout (that is what it calls `prunable`) until
# somebody prunes it, and this host never does.
#
# IT IS BOUNDED, and the bound is measured rather than defensive: this host's
# projects root holds ~700 checkouts (one worktree per ticket, never swept), and
# an unbounded scan forks `git` once per checkout INSIDE the heartbeat tick. So
# it probes at most _HB_WORKSPACE_SCAN_MAX of them and then gives up, and giving
# up returns 1 — i.e. it reclaims exactly as before. Hitting the cap is the same
# "no positive evidence" answer as an absent branch, which is why a cap is safe
# here and would not be in a rule that acted on the negative. The cap costs less
# than it used to: checkouts are DEDUPED BY SHARED CLONE, and one
# `worktree list` per clone sees every worktree of it — including the ones that
# live outside this root, which the old per-directory scan could never reach.
_HB_PROJECTS_ROOT="$(box_projects_root 2>/dev/null || printf %s "${FIVE_PROJECTS_ROOT:-${DEFAULT_WORKDIR:-/home/claude/projects}}")"   # $FIVE_PROJECTS_ROOT, else `projects-root` (DIVE-9315)
_HB_WORKSPACE_SCAN_MAX=400
# DIVE-4213 carryover bounds. The transcript window is a RECORD count (one JSONL
# record is one physical line) and the message cap is characters: the clause
# rides a single tmux line into the seat's pane, so an unbounded paste of the
# previous attempt's last turn would be a transcript replay rather than a
# pointer, and a wall the reader skips is the same as no carryover at all.
_HB_CARRYOVER_TAIL_LINES=800
_HB_CARRYOVER_MSG_MAX=700
# Where a seat's home lives. Overridable for the SAME reason _HB_PROJECTS_ROOT
# is: the transcript reader is part of what the harness has to grade, so it must
# be pointable at a throwaway tree instead of stubbed out — a stub of the thing
# under test grades nothing.
_HB_SEAT_HOME_ROOT="${FIVE_SEAT_HOME_ROOT:-/home}"
# Does any LIVE worktree of the clone whose common dir is `$1` have branch `$2`
# checked out? Echoes the CHECKOUT DIRECTORY (DIVE-4213: the resume carryover
# names the path attempt N was working in). `-d` on that directory is the whole
# liveness test: a record whose directory is gone is not a workspace.
# DIVE-11632: read from files, never by running git in the clone. This runs as
# root every minute and any seat can write the clones it scans.
_hb_worktree_holds_branch() { git_ro_worktree_of "$1" "$2"; }

# `_hb_row_workspace_intact <task_id> [with-path]` — echoes the branch of the
# row's last pushed ship_event when some local checkout still holds it. With a
# second argument it echoes `<branch>|<checkout path>` instead; DIVE-4213's
# carryover needs the path and rule (a)'s hold needs only the branch, and both
# read the SAME probe so they can never disagree about which checkout is meant.
_hb_row_workspace_intact() {
  local id="$1" want_path="${2:-}" branch d cdir scanned=0 seen=" " _wtpath
  branch=$(db "SELECT branch FROM ship_events
                WHERE ident=(SELECT ident FROM tasks WHERE id=${id})
                  AND branch IS NOT NULL AND branch<>''
                ORDER BY id DESC LIMIT 1;" 2>/dev/null) || return 1
  [[ -n "$branch" ]] || return 1
  # The shared projects root, then each seat's own clones (~/repos/*): a seat with
  # sudo works in private clones, and its rows need the same hold (DIVE-11632).
  for d in "$_HB_PROJECTS_ROOT"/* "$_HB_SEAT_HOME_ROOT"/agent-*/repos/*; do
    [[ -e "$d/.git" ]] || continue
    scanned=$((scanned + 1))
    (( scanned > _HB_WORKSPACE_SCAN_MAX )) && return 1
    # One probe per CLONE, not per checkout: the common dir is the shared `.git` every worktree of a clone points at, so this collapses the
    # ~343 sibling checkouts of one repo into a single probe.
    cdir=$(git_ro_common_dir "$d") || continue
    [[ "$seen" == *" ${cdir} "* ]] && continue
    seen="${seen}${cdir} "
    if _wtpath=$(_hb_worktree_holds_branch "$cdir" "$branch"); then
      if [[ -n "$want_path" ]]; then printf '%s|%s' "$branch" "$_wtpath"
      else printf '%s' "$branch"; fi
      return 0
    fi
  done
  return 1
}

# DIVE-4104 — the reclaim that KEEPS THE DELIVERY. A named entry point for the
# shared reclaim's `keep-handoff` mode, so rule (a) reads as what it does and
# there is still exactly ONE statement in this file that clears `started_at`
# (and therefore exactly one place that has to preserve `first_started_at`).
# The claim is reset the same way `clean` resets it; the HANDOFF deliberately is
# not — assignee is re-asserted to the row's verifier and the delivery stamps
# are untouched, so the row re-enters the VERIFIER's queue rather than the
# maker's and `task show` still prints `handoff: delivered (awaiting verifier
# ACK)`.
#
# The assignee write is a re-assertion, not a change: `_task_route_to_verifier`
# already set it on delivery. It is written anyway because this function's
# contract is "the row is in the verifier's queue when I return", and a
# contract that holds only while no other writer has moved the column is the
# defect this ticket is about. The mode's WHERE guard (verifier set, maker set,
# delivered and not yet ACKed) means it can never invent a handoff.
_hb_reclaim_to_verifier() {
  local name="$1" id="$2" why="$3"
  _hb_reclaim_to_todo "$name" "$id" "$why" keep-handoff
}

# Unwedge this agent's stuck in_progress tasks. Three escalating rules, cheapest
# first, so a single stalled task can't block an agent's whole queue for hours:
#
#   (a) orphan-by-restart  -> todo. The claude process that would be doing the
#       work started AFTER the task did, so the session that claimed it is gone
#       (rotation/restart/crash/context-reset). Deterministic, instant — this is
#       the common case and needs no idle guessing.
#   (b) idle stall         -> todo. Same process still running, but the task has
#       sat in_progress past _HB_STALL_MIN_MINUTES AND the agent is idle now:
#       it claimed the task then walked away. Gated on a confident idle reading
#       so we never reclaim work that's actively in flight.
#   (c) hard cap           -> requeue, then escalate on repeat. in_progress past
#       everyMin*_HB_STALE_MULT (floored), or the seat's own maxTaskMin when
#       set (DIVE-9507, see _hb_task_budget_into): the runaway backstop. /goal clear to
#       stop any loop, then reclaim to todo — NEVER cancel, since that silently
#       loses real mid-flight work (DIVE-482/200). A task that keeps overrunning
#       even after a clean requeue is genuinely stuck: on the
#       _HB_REAP_ESCALATE_AFTER'th reap, block it + escalate (ping owner & human)
#       so it's visible, not churning — still never auto-cancelled. DIVE-4111:
#       that escalation fires ONCE per (row, owner), latched on
#       reap_escalated_at, and the pause CLEARS started_at like every other
#       reclaim does; later reaps of the same row requeue it silently.
#
# (a)/(b)/(c) all reclaim the work (it still needs doing); (c) additionally
# escalates a repeat offender. Nothing is ever cancelled here. Echoes
# "<reclaimed> <escalated>". Uses started_at (falls back to created_at).
#
# DIVE-2560: (b) and (c) both read claim age as evidence of stall, but a row
# the CURRENT holder is verifying — delivered by its maker, assignee flipped to
# the verifier, handoff_ack_at still NULL — is not stalled at all: the maker's
# job is done and the age on the claim is verifier think-time, not neglect.
# Before this fix that state was indistinguishable from ordinary abandoned
# work, so a verifier who claimed a delivery and sat with it (reading, or just
# between heartbeat ticks) got it yanked back to todo and re-nudged on a loop —
# the exact "claimed then went idle" churn _hb_stall_sweep already has a
# correct, slower-cadence nag for. Rows in that state now skip (b) and (c)
# entirely; (a) still fires, because a truly gone session is a real reason to
# re-present the row fresh regardless of handoff state.
_hb_reclaim() {
  local name="$1" everyMin="$2" maxTaskMin="${3:-}"
  local budget; _hb_task_budget_into budget "$everyMin" "$maxTaskMin"
  # DIVE-9543: rule (c)'s two clocks (see _HB_BACKSTOP_DEFAULT_MIN). The stall
  # window is the default budget whatever maxTaskMin says; an unset backstop is
  # never shorter than that window, so a slow-waking seat is not cut off sooner
  # than before.
  local stall_budget; _hb_task_budget_into stall_budget "$everyMin" ""
  local backstop; _hb_task_backstop_into backstop "$maxTaskMin"
  if ! [[ "$maxTaskMin" =~ ^[0-9]+$ ]] || (( 10#${maxTaskMin:-0} == 0 )); then
    (( backstop < stall_budget )) && backstop=$stall_budget
  fi
  local backstop_h="${backstop}m"; (( backstop % 60 == 0 )) && backstop_h="$((backstop / 60))h"
  local proc_start; proc_start=$(_hb_claude_started "$name" 2>/dev/null || true)
  local reclaimed=0 escalated=0 id started_epoch age_min awaiting_verifier delivered_live merge_elsewhere verdict_recorded
  # DIVE-4328 iteration 3 — ONE QUERY, NOT TWO. The un-park needs the seat's
  # newest supervisor observation, and this function was already about to ask
  # sqlite for the seat's rows. Iteration 2 asked in a second `db` call at the
  # top of every reclaim, which is an extra sqlite3 fork per seat per tick even
  # when nothing on the box is parked — the overwhelmingly common case, and one
  # the corpus pays thousands of times. The observation now rides the SAME
  # invocation as the rows, tagged with a `Q|` sentinel (a task row always
  # begins with an integer id, so the two can never be confused), and the
  # un-park decides in bash from that string. A tick with no parked seat
  # therefore costs exactly ZERO queries beyond what origin/main already spent.
  #
  # THE ROWS ARE ASKED FOR FIRST, and that order is load-bearing rather than
  # cosmetic: sqlite3 runs the statements in sequence, so if `supervisor_events`
  # is missing (an old store that predates it) statement 2 fails AFTER the rows
  # have already been emitted. Put the sentinel first and that same failure
  # would swallow the row set and silently reclaim nothing.
  local _rows_sql="SELECT id || '|' ||
                 strftime('%s', COALESCE(started_at, created_at)) || '|' ||
                 CAST((julianday('now') - julianday(COALESCE(started_at, created_at))) * 1440 AS INTEGER) || '|' ||
                 -- DIVE-4385: the same not-bounced clause. Rule (b)'s skip was 0 on a
                 -- rejected row only because a reject moves the assignee off the
                 -- verifier -- correct by accident, and an accident is what turns into
                 -- a hold with no exit the moment any other writer parks a bounced row
                 -- back on its verifier (which is exactly what the delivered_live bug
                 -- below was doing). Stated as a predicate it cannot be undone by hand.
                 CASE WHEN verifier IS NOT NULL AND verifier = assignee
                           AND handoff_delivered_at IS NOT NULL AND handoff_ack_at IS NULL
                           AND (handoff_rejected_at IS NULL
                                OR handoff_rejected_at < handoff_delivered_at)
                      THEN 1 ELSE 0 END || '|' ||
                 -- DIVE-4104: a LIVE DELIVERY, which is a different question from
                 -- the awaiting_verifier flag above and deliberately does not ask who
                 -- holds the row. The pass is delivered and ungraded; the maker owes
                 -- nothing. It stays true across a reclaim, and across another writer
                 -- moving the assignee column off the verifier -- which is precisely
                 -- the state in which the row must NOT be handed back as buildable.
                 -- NO BACKTICKS IN THIS COMMENT, and that is not style: the whole
                 -- statement is one double-quoted bash string, so a backtick here RUNS
                 -- A COMMAND before sqlite ever sees the SQL. The first cut of this
                 -- comment quoted two column names that way and every reclaim tick
                 -- printed 'assignee: command not found' to stderr.
                 -- DIVE-4385: AND NOT BOUNCED. task reject stamps handoff_rejected_at
                 -- and deliberately LEAVES handoff_delivered_at set -- that stamp is a
                 -- token the next delivery spends, not a clock the reject clears -- so
                 -- without this clause a rejected row reads delivered-and-ungraded
                 -- forever and rule (a) hands the maker's rework to the verifier who
                 -- just bounced it. Same predicate task/routing.sh already counts
                 -- actionable rework with; a re-delivery makes handoff_delivered_at the
                 -- newer stamp again and the row is live once more.
                 CASE WHEN verifier IS NOT NULL AND maker_agent IS NOT NULL
                           AND handoff_delivered_at IS NOT NULL AND handoff_ack_at IS NULL
                           AND (handoff_rejected_at IS NULL
                                OR handoff_rejected_at < handoff_delivered_at)
                      THEN 1 ELSE 0 END || '|' ||
                 -- DIVE-4206: graded, bound, and the merge is owed by a seat that
                 -- is not this one. Same predicate the board paints graded-to-merge
                 -- with, and the same owner expression, so the reclaimer and the
                 -- board cannot disagree about whose move a row is. Same two
                 -- lexical traps as the comment above: no backticks, no double
                 -- quotes -- either one silently truncates or executes part of
                 -- this statement.
                 CASE WHEN (${_TASKS_TFV_SQL})
                           AND $(_tasks_merge_owner_sql) <> $(sqlq "$name")
                      THEN 1 ELSE 0 END || '|' ||
                 -- DIVE-4724: THE VERDICT IS ALREADY ON THE ROW. DIVE-2560's skip
                 -- below exempts a delivered, unacked, verifier-held row from the
                 -- idle-stall and hard-cap arms because the clock that matters is
                 -- the verifier's reading latency, not the claim age. Once a
                 -- verdict for THIS iteration has been recorded that latency is
                 -- over -- the grade happened -- and what is left is a claim with
                 -- nothing behind it, which the skip then protects forever.
                 -- Measured 2026-09-20 on quinn: DIVE-4664 passed 17:23:53Z and
                 -- DIVE-4708 17:31:46Z, both stayed in_progress and unacked, every
                 -- tick from 17:34Z to 00:23Z read busy -- 2 in_progress, skip, and
                 -- the 45m reaper never fired on either because this skip ran
                 -- first. Bound to the ITERATION, like every other grade predicate
                 -- here: a verdict older than the delivery in front of it graded a
                 -- different iteration and confers nothing.
                 -- NO BACKTICKS AND NO DOUBLE QUOTES IN THIS COMMENT -- the whole
                 -- statement is one double-quoted bash string.
                 CASE WHEN graded_verdict IS NOT NULL AND TRIM(graded_verdict) <> ''
                           AND graded_verdict_at IS NOT NULL
                           AND handoff_delivered_at IS NOT NULL
                           AND graded_verdict_at >= handoff_delivered_at
                      THEN 1 ELSE 0 END
               FROM tasks
               WHERE assignee=$(sqlq "$name") AND status='in_progress';"
  local _q_sql="SELECT 'Q|' || classification || '|' ||
                       COALESCE(json_extract(signals, '\$.signals.quotaDeadlineEpoch'), '') || '|' ||
                       COALESCE(json_extract(signals, '\$.signals.quotaDeadline'), '') || '|' ||
                       COALESCE(json_extract(signals, '\$.signals.codexQuota.lastTurn.error'), '')
                  FROM supervisor_events
                 WHERE agent=$(sqlq "$name")
                 ORDER BY id DESC LIMIT 1;"
  local -a _rows=() _keep=()
  local _line _qrec=""
  mapfile -t _rows < <(db "${_rows_sql}
${_q_sql}" 2>/dev/null || true)
  for _line in ${_rows[@]+"${_rows[@]}"}; do
    if [[ "$_line" == 'Q|'* ]]; then _qrec="${_line#Q|}"; else _keep+=("$_line"); fi
  done
  _rows=(${_keep[@]+"${_keep[@]}"})
  # DIVE-4328 — BEFORE any row is judged. A park that ended must end the claim
  # ages it froze too, and the re-stamp has to land before the budget arm below
  # reads them: run it after, and the first tick past the wall reaps exactly the
  # rows the park was protecting (codex/DIVE-4290, reaped one tick after a
  # forced wake on a pre-park started_at). Guarded — it never aborts a tick.
  #
  # An empty `_qrec` is the ordinary answer (no observation, or a store with no
  # supervisor_events at all) and the third argument still suppresses the query:
  # "nothing observed" is a complete answer, not a reason to go and ask again.
  _hb_quota_unpark "$name" "$everyMin" "$_qrec" || true
  # Only a call that actually MOVED a clock invalidates what we read: the ages
  # above were computed before the re-stamp, so judging them would reap exactly
  # the rows the un-park just protected. This is the rare path by construction
  # (the re-stamp is its own latch), so the second read costs nothing on a tick
  # that did not un-park anything.
  if (( ${_HB_UNPARK_RESTAMPED:-0} )); then
    mapfile -t _rows < <(db "$_rows_sql" 2>/dev/null || true)
  fi
  for _line in ${_rows[@]+"${_rows[@]}"}; do
    IFS='|' read -r id started_epoch age_min awaiting_verifier delivered_live merge_elsewhere verdict_recorded <<<"$_line"
    [[ -n "$id" ]] || continue
    # DIVE-4206 — GRADED, AND THE MERGE IS ANOTHER SEAT'S. Recorded here for
    # the log ONLY; the three rules below still run and the row still reclaims.
    #
    # Iteration 1 of this ticket made this a `continue`, holding the claim
    # because "the exit is another seat's act and a timeout would hand the row
    # back exactly as before". That reasoning was wrong about where the row is
    # re-handed. It is the PICKER clause above that refuses to re-hand a
    # graded-merge-elsewhere row, and the picker is not the guard the tick hits
    # first: the dispatch tick's busy-guard (see _hb_dispatch, "busy — N
    # in_progress, skip") counts EVERY in_progress row for the seat and returns
    # one level ABOVE the picker. So a standing claim on a row nobody here owes
    # does not merely cost the re-pick it was meant to save -- it makes the seat
    # undispatchable onto ANY row until some other seat merges, which is this
    # ticket's own axis inverted: 57% wasted attempts becomes 0 attempts. It
    # also breaks the boundedness invariant tests/heartbeat_reclaim_loop_unit.sh
    # exists to defend (a hold whose exit is not this seat's act re-fires
    # forever).
    #
    # Letting it reclaim costs nothing that the skip was buying: the board
    # paints the row graded-to-merge off _TASKS_TFV_SQL whether it is todo or
    # in_progress, and the picker clause -- same predicate, same owner
    # expression -- still refuses to hand it back to a maker. Zero wasted
    # re-pick AND zero wedge, which is what arm B asked for.
    if (( merge_elsewhere )); then
      _hb_log "[$name] $(_hb_ident "$id") is graded and waiting on a merge owed by another seat — reclaiming the claim so $name stays dispatchable; the picker will not re-hand it (DIVE-4206)"
    fi
    # Reset per row: `local` is function-scoped, not block-scoped, so a lapse
    # set on one row would otherwise leak into the next row of the same tick.
    local _hold_lapsed=0
    # (a) the claiming session is gone — process is newer than the claim.
    if [[ -n "$proc_start" && -n "$started_epoch" ]] \
       && (( proc_start > started_epoch + _HB_PROC_SKEW_SEC )); then
      local _why="claiming session gone (claude restarted $(( (proc_start - started_epoch) / 60 ))m after the claim)"
      # DIVE-4104 (1) — the session is gone, but the DELIVERY is not. Rule (a)
      # still fires (a dead session's claim must not be left standing), and it
      # fires into the VERIFIER's queue with the handoff intact instead of
      # handing the row back as a clean slate. 31 of quinn's 88 reclaims this
      # week were this shape, and the maker had nothing to do in any of them.
      if (( delivered_live )); then
        _hb_reclaim_to_verifier "$name" "$id" "$_why"
        reclaimed=$((reclaimed + 1)); continue
      fi
      # DIVE-4104 (3) — the session is gone and the WORKSPACE is not. A restart
      # that left the branch it pushed sitting in a local checkout lost no work,
      # so the claim is re-claimed in place: status, started_at and the run are
      # all left alone and the ordinary nudge re-presents the row to the SAME
      # seat. Positive evidence only (see _hb_row_workspace_intact) — no branch,
      # or a checkout root we cannot read, reclaims exactly as before.
      # DIVE-4104 iteration 4 — THE HOLD IS BOUNDED BY THE SAME BUDGET AS
      # EVERYTHING ELSE. Rule (a) reacts to intact-workspace evidence with a
      # bare `continue`, which does not touch started_at, so `proc_start >
      # started_epoch` stays true on every later tick: unbounded, the hold
      # re-fires forever and rules (b) and (c) are never reached for that row —
      # a wedged claim nothing can take back, which is exactly what the park's
      # own comment calls worse than the churn. The evidence here never expires
      # by construction (this host keeps ~700 checkouts, one per ticket, never
      # swept), so the HOLD has to. Inside the budget the seat gets its restart
      # for free; past it, the hold lapses and the ordinary rules own the row —
      # (c) reaps and, on repeat, escalates, so item 4's 45m budget is kept on
      # this path rather than made unreachable.
      local _wbranch
      if _wbranch=$(_hb_row_workspace_intact "$id"); then
        if (( age_min < budget )); then
          _hb_log "[$name] $(_hb_ident "$id") session gone but workspace intact (branch ${_wbranch} still checked out) — claim KEPT in place, not reclaimed (${age_min}m of the ${budget}m budget used, DIVE-4104)"
          continue
        fi
        # Past the budget: say so in the ledger (a silent lapse reads exactly
        # like the wedge it fixes) and fall through to (b)/(c).
        _hb_log "[$name] $(_hb_ident "$id") workspace intact (branch ${_wbranch}) but the claim is ${age_min}m past the ${budget}m budget — hold LAPSED, the ordinary rules take it (DIVE-4104)"
        _hold_lapsed=1
      else
        _hb_reclaim_to_todo "$name" "$id" "$_why"
        reclaimed=$((reclaimed + 1)); continue
      fi
    fi
    # DIVE-2560: a row currently held by its own VERIFIER, delivered but not yet
    # ACKed (same predicate _hb_stall_sweep already uses to nag the verifier
    # instead), is not stalled — it is sitting in the reviewer's queue, and the
    # clock that matters is the verifier's latency, not this claim's age. Neither
    # the hard-cap nor the idle-stall arm below may reclaim it; only rule (a)
    # above (the holder's session is actually gone) still applies. A row bounced
    # BACK to the maker by a reject is NOT this state — assignee != verifier once
    # that happens — so ordinary rework still reclaims normally.
    # `_hold_lapsed` overrides this skip: a row that got here from a LAPSED
    # workspace hold has already been held past its budget by a gone session,
    # and letting DIVE-2560's verifier-latency skip swallow it would re-create
    # the unbounded hold one level down. (It is a narrow shape — a row whose
    # assignee is its verifier and delivered-but-unACKed reads delivered_live
    # above and never reaches here unless maker_agent is NULL — but the whole
    # defect being fixed is a hold with no exit, so it gets no second door.)
    if (( awaiting_verifier && ! _hold_lapsed )); then
      # DIVE-4724 -- THE SKIP IS FOR A GRADE IN FLIGHT, NOT FOR A CLAIM THAT
      # OUTLIVED ITS VERDICT. With a verdict for this iteration already on the
      # row there is no verifier latency left to wait out: the seat holds a
      # claim whose work is done and whose only remaining move is the hand-back.
      # Left standing it is permanent, because the two mechanisms that would
      # normally end it both refuse: the busy-guard counts the row (once the
      # merge lands, _TASKS_TFV_SQL subtracts it and the DIVE-4261 discount
      # stops applying) so the seat is never dispatched, and this skip is the
      # reason the reaper never runs. Both doors, one claim -- 7 hours of
      # busy -- 2 in_progress, skip on quinn, 2026-09-20 17:34Z -> 00:23Z.
      #
      # BOUNDED BY THE SAME BUDGET AS EVERYTHING ELSE, and that is the whole
      # narrowing: inside it, a verifier that has just stamped a verdict still
      # gets its full budget to run the hand-back itself, which is the ordinary
      # path and must not be raced. Past it, the ordinary rules own the row --
      # (c) requeues it to todo on the SAME seat (clean mode leaves the assignee
      # alone), so the picker re-presents the row that owes the ack rather than
      # handing it to anyone else, and _hb_reclaim_to_todo closes the dangling
      # run receipt (DIVE-3932) that a wiped grading session left open.
      if (( verdict_recorded && age_min >= budget )); then
        _hb_log "[$name] $(_hb_ident "$id") carries a recorded verdict but no hand-back and the claim is ${age_min}m past the ${budget}m budget — the verifier-latency skip does NOT hold (claim outlived its verdict, DIVE-4724); the ordinary rules take it"
      elif (( ! verdict_recorded && age_min >= _HB_GRADE_ORPHAN_MIN )) && _hb_agent_idle "$name"; then
        # DIVE-6040 -- A GRADE WHOSE SESSION ENDED WITHOUT A VERDICT. The skip
        # above has no exit of its own: no verdict means DIVE-4724 never fires,
        # the claiming process is unchanged so rule (a) never fires, and the
        # busy-guard counts the row so the seat is never dispatched again.
        # Measured on quinn, DIVE-6013, 2026-10-11 09:04Z: the grader checked
        # every claim, left a background CI watch to wake it, the turn ended and
        # the shell died with it. 749 ticks of busy -- 1 in_progress, skip over
        # 17h with every bound PR green, until lodar asked on Telegram.
        #
        # Past _HB_GRADE_ORPHAN_MIN with the seat at rest (a confident rc 0 --
        # a mid-turn or blocked seat is still grading and keeps its claim), the
        # row goes back to the SAME verifier's queue with the delivery intact,
        # so the next pick re-presents the grade to the seat that owes it. No
        # verdict is a precondition: a recorded one is DIVE-4724's hand-back,
        # never a re-grade. A walled seat reads idle too, so the quota park
        # holds the claim exactly as it does for rule (b).
        local _gpark
        if _gpark=$(_hb_quota_parked "$name" "$everyMin"); then
          _hb_log "[$name] $(_hb_ident "$id") grade has no verdict ${age_min}m in and the seat reads idle, but the supervisor classifies it quota-exhausted — claim HELD (~${_gpark}m of park left, DIVE-6040)"
          continue
        fi
        local _gwhy="grade orphaned: no verdict ${age_min}m after the claim and the seat is at rest — its grading session ended (DIVE-6040)"
        if (( delivered_live )); then
          _hb_reclaim_to_verifier "$name" "$id" "$_gwhy"
        else
          _hb_reclaim_to_todo "$name" "$id" "$_gwhy"
        fi
        reclaimed=$((reclaimed + 1)); continue
      else
        continue
      fi
    fi
    # (c) hard cap before stall: in_progress past the budget but rule (a) didn't
    # fire (the claiming process did NOT restart — e.g. an in-process /clear or
    # context reset ended the working session without a new pid) and rule (b)
    # got no confident idle reading. This used to CANCEL, silently losing real
    # mid-flight work (DIVE-482, DIVE-200). Never cancel: stop any runaway, then
    # requeue to a clean slate. A task that keeps overrunning even after a fresh
    # requeue is genuinely stuck → on the _HB_REAP_ESCALATE_AFTER'th reap, block
    # it + escalate (pings owner & paired human) so a person decides its fate.
    #
    # DIVE-9543 — REAP A STALLED TASK, NOT A LONG ONE. The cap above used to be
    # pure age: 91 of the fleet's November reaps (90 at the 45m cap) cut work
    # that rule (b) could not call idle, i.e. a seat that may still have been
    # working, and a customer's long tasks were cut mid-work. Now a row past the
    # stall window is reaped only when the seat has written NO session output
    # for that window; a row still producing output runs to the backstop. A seat
    # whose output cannot be read keeps the old age rule, so "could not tell"
    # never buys more time than before. Everything below (quota hold, /goal
    # clear, reap counter, escalation latch) is unchanged; only the trigger and
    # the words moved.
    local _ckind="" _cquiet="" _cwhy="" _climit=""
    if (( age_min >= backstop )); then
      _ckind=backstop; _climit=$backstop
      _cwhy="hit the ${backstop_h} backstop (${age_min}m in_progress)"
    elif (( age_min >= stall_budget )); then
      if _hb_session_quiet_min_into _cquiet "$name"; then
        if (( _cquiet >= stall_budget )); then
          _ckind=stalled; _climit=$stall_budget
          _cwhy="stalled ${_cquiet}m (no session output for the ${stall_budget}m window, ${age_min}m in_progress)"
        else
          _hb_log "[$name] $(_hb_ident "$id") ${age_min}m in_progress but still producing output (last ${_cquiet}m ago) — NOT reaped; stall window ${stall_budget}m, backstop ${backstop_h} (DIVE-9543)"
        fi
      elif (( age_min >= budget )); then
        _ckind=unmeasured; _climit=$budget
        _cwhy="overran ${budget}m budget (session output unreadable, so the age rule holds)"
      fi
    fi
    if [[ -n "$_ckind" ]]; then
      # DIVE-4171 — A WALLED SEAT MUST NEVER MANUFACTURE A HUMAN GATE. DIVE-4104
      # parked rule (b) only, on the stated ground that "a walled seat that also
      # overran its 45m budget is still a real overrun". Measured on codex
      # 2026-09-09, that ground does not hold for a wall that OUTLASTS the
      # budget, and every ChatGPT usage wall does: 11:20:07 reclaimed DIVE-4119
      # as "overran 45m budget (reap #1)", 11:30:19 re-nudged the same seat into
      # the same wall, 12:21:06 "overran 45m 2x — blocked + escalated". The row
      # was then `blocked` with "needs a human to requeue" — a human gate filed
      # for a seat that had lost nothing and would resume on its own. DIVE-4161
      # took the same shape 14 minutes later. The overrun is real and it is also
      # fully EXPLAINED: nothing was working, so requeueing from a clean slate
      # buys nothing and the reap counter is measuring the wall, not the row.
      #
      # HELD, not reclaimed-once, and the difference is the counter: a reclaim
      # still spends a `_hb_mark_reap` tick, so a wall spanning two budgets would
      # still reach _HB_REAP_ESCALATE_AFTER by a different route. The hold is the
      # same shape rule (b) already uses and it is bounded by the SAME park —
      # deadline plus one tick when the wall names one, else the 6h fallback cap
      # (_HB_QUOTA_PARK_FALLBACK_SEC) — so it expires on its own and this arm
      # then reaps exactly as before. It cannot wedge a claim: no arm here can
      # extend the park, only the supervisor's next observation can.
      #
      # It also stops the `/goal clear` below being sent INTO the wall. On the
      # codex dispatcher that line is not free: `_hb_send_line` skips /clear on
      # that path (DIVE-4036, no thread-reset verb), so each nudge appends
      # another full /goal to one ever-growing thread that is re-sent every turn
      # — the seat's own pane complained of "a huge thread containing many
      # repeated /goal messages". Nudging a walled seat spends the quota that
      # walled it.
      local _cpark
      if _cpark=$(_hb_quota_parked "$name" "$everyMin"); then
        _hb_log "[$name] $(_hb_ident "$id") would be reaped (${_cwhy}) but the supervisor classifies this seat (or a peer on its auth profile) quota-exhausted — claim HELD, NOT reaped and NOT escalated (~${_cpark}m of park left, DIVE-4171)"
        continue
      fi
      _hb_send_line "$name" "/goal clear" || true
      local reap_n
      reap_n=$(with_registry_lock _hb_mark_reap "$name" "$id")
      if [[ "${reap_n:-0}" =~ ^[0-9]+$ ]] && (( reap_n >= _HB_REAP_ESCALATE_AFTER )); then
        # DIVE-4111 — TWO defects lived in this one branch, and each alone made
        # the auto-pause permanent.
        #
        # (1) A THRESHOLD ON A MONOTONIC COUNTER IS NOT A LATCH. `reap_n >=
        # _HB_REAP_ESCALATE_AFTER` was true on the 2nd reap and on every reap
        # after it, and _hb_mark_reap only ever increments — the sole thing that
        # clears an entry is the row leaving the agent's open set. So a row that
        # was unblocked and overran again re-ran the WHOLE escalation: re-block,
        # cmd_task_escalate (priority bump, ping the owner, ping the paired
        # HUMAN'S PHONE), log line. Measured 2026-09-08: 12 of the fleet's 14
        # escalations that day were reaps 2..5 of four codex rows. The comment
        # above says the point is that the row is "visible, not churning"; the
        # threshold delivered the opposite. The latch column now sits IN THE
        # WHERE CLAUSE THAT SETS IT (the DIVE-3218 rung-1 pattern ~900 lines up),
        # so `changes()==0` is the refusal — a status-only guard would say yes to
        # both of two concurrent ticks, and cron starts tick N+1 while N still
        # runs (src/cmd_heartbeat.sh:4 — one host cron, no flock).
        #
        # (2) started_at SURVIVED THE PAUSE, and every path back to `todo`
        # COALESCEs it: cmd_task_unblock sets status only, cmd_task_start is
        # `started_at=COALESCE(started_at, datetime('now'))`. (DIVE-4253 later made
        # the dispatcher claim and `task start` stamp a FRESH clock on any start
        # from todo, so this clear is now belt-and-braces, not the only defence;
        # it stays — a pause that hands back a stale clock is still wrong.) So an unblocked row
        # re-entered in_progress carrying a timestamp from hours earlier,
        # `age_min >= budget` was true immediately, and it was reaped on the
        # FIRST tick after the unblock — it never got its ${budget} minutes.
        # `task unblock` is the exact verb `task doctor` prescribes for the
        # no-anchor finding this pause produces, so the remedy fed the loop.
        # Clearing it here is the same one-column write _hb_reclaim_to_todo makes
        # deliberately; `first_started_at` still carries the board-visible
        # evidence that work happened (DIVE-3251) and is NOT in this UPDATE.
        local prev_started applied_pause
        prev_started=$(db "SELECT COALESCE(started_at,'') FROM tasks WHERE id=${id};" 2>/dev/null) || prev_started=""
        applied_pause=$(db "UPDATE tasks SET status='blocked', started_at=NULL, updated_at=datetime('now'),
              reap_escalated_at=datetime('now'), reap_escalated_n=${reap_n},
              result='auto-paused by heartbeat: reaped ${reap_n}x even after a clean requeue (last: ${_cwhy}) — needs a human to requeue or close. NEVER auto-cancelled.'
            WHERE id=${id} AND status='in_progress' AND reap_escalated_at IS NULL;
            SELECT changes();" 2>/dev/null || echo 0)
        [[ "$applied_pause" =~ ^[0-9]+$ ]] || applied_pause=0
        if (( applied_pause > 0 )); then
          # ACT-THEN-NARRATE, deliberately: the latch is stamped BEFORE the page,
          # so a cmd_task_escalate that dies leaves a paused row nobody was told
          # about rather than a row that can be paged twice. That is the right
          # way round HERE — being paged twice about a row you cannot clear is
          # the whole defect — and it matches the DIVE-3218 rung-1 ordering.
          # Subshell-wrap: cmd_task_escalate may fail->exit on an edge case; a bare
          # call would kill the whole tick. It bumps priority + pings owner & human.
          # DIVE-11016: one retry has already run (the first reap requeued it), so the
          # owner now gets the decision itself, routed through the team's own channel.
          ( cmd_task_escalate "$id" --from=heartbeat \
              --ask="$(_hb_stall_ask stopped "$name")" ) >/dev/null 2>&1 || true
          _hb_log "[$name] $(_hb_ident "$id") ${_cwhy}, reap ${reap_n}x — blocked + escalated (NEVER cancelled; cleared started_at=${prev_started:-<empty>} so a requeue gets a full ${_climit}m window)"
          escalated=$((escalated + 1)); continue
        fi
        # Latch already spent for this owner (or the row moved under us). A
        # repeat offender past the threshold STILL gets reclaimed — the work
        # still needs doing and leaving it in_progress would strand it — but it
        # does not re-page anyone. The escalation's record (priority, escalated_at,
        # the result text) is already on the row for whoever looks.
        _hb_log "[$name] $(_hb_ident "$id") ${_cwhy}, reap ${reap_n}x — ALREADY auto-paused once (reap_escalated_at set); requeued to todo with NO second escalation (DIVE-4111)"
        _hb_reclaim_to_todo "$name" "$id" "${_cwhy} (reap #${reap_n}) — repeat offender, already escalated once; requeued from a clean slate, NOT cancelled"
        reclaimed=$((reclaimed + 1)); continue
      fi
      _hb_reclaim_to_todo "$name" "$id" "${_cwhy} (reap #${reap_n}), requeued from a clean slate, NOT cancelled"
      reclaimed=$((reclaimed + 1)); continue
    fi
    # DIVE-9316 — THE BRIDGE SAYS THIS SEAT'S WORK WAS CUT OFF. A codex
    # dispatcher seat whose turn on this claim ended on a dropped stream, after
    # the bridge's own re-runs, is idle with nothing queued: no one is working
    # the row. Requeue it NOW with that cause, so the picker re-dispatches it,
    # instead of waiting out the idle grace below and reclaiming it with none
    # (box report 1450: "reclaimed while the agent had related activity").
    # ONCE per row: a second cut-off falls through to the ordinary rules, so a
    # lasting outage cannot spin a wake every tick. Not for a live delivery:
    # that row's next move is the verifier's.
    local _cut=""
    if (( ! delivered_live )) && [[ "$started_epoch" =~ ^[0-9]+$ ]] \
       && declare -F _agent_dispatcher_cutoff >/dev/null 2>&1 \
       && _cut=$(_agent_dispatcher_cutoff "$name" "$started_epoch" 2>/dev/null); then
      local _cutmark="${STATE_DIR:-/var/lib/5dive}/heartbeat-cutoff/${id}"
      if [[ ! -e "$_cutmark" ]]; then
        mkdir -p "${_cutmark%/*}" 2>/dev/null || true
        date -u +%Y-%m-%dT%H:%M:%SZ >"$_cutmark" 2>/dev/null || true
        _hb_reclaim_to_todo "$name" "$id" "the agent's turn was cut off (${_cut:0:160}) and its bridge gave up after retrying — requeued ${age_min}m into the claim instead of after ${_HB_STALL_MIN_MINUTES}m idle (DIVE-9316)"
        reclaimed=$((reclaimed + 1)); continue
      fi
      _hb_log "[$name] $(_hb_ident "$id") turn cut off again (${_cut:0:160}) — already requeued once for a cut-off, the ordinary rules take it (DIVE-9316)"
    fi
    # (b) idle stall — only if past grace AND a confident idle reading (rc 0).
    if (( age_min >= _HB_STALL_MIN_MINUTES )) && _hb_agent_idle "$name"; then
      # DIVE-4104 (2) — A WALLED SEAT IS NOT AN IDLE SEAT. `_hb_agent_idle`
      # reads a pane, so "⚠ Usage limit reached" and "walked away" are the same
      # reading; the supervisor already tells the two apart and classifies the
      # first `quota-exhausted`. 51 of quinn's 88 reclaims this week were this,
      # against 840 and 540 minutes of measured wall on the account. PARK the
      # claim — the seat resumes on its own when the wall lifts, and the park
      # expires on its own (deadline + one tick, else 6h) so a claim can never
      # be wedged here. Checked INSIDE the idle arm, after the idle reading, so
      # it narrows exactly one rule and leaves (a) and (c) untouched: a walled
      # seat that also overran its 45m budget is still a real overrun.
      local _qpark
      if _qpark=$(_hb_quota_parked "$name" "$everyMin"); then
        _hb_log "[$name] $(_hb_ident "$id") reads idle ${age_min}m but the supervisor classifies this seat (or a peer on its auth profile) quota-exhausted — claim PARKED, not reclaimed (~${_qpark}m of park left, DIVE-4104/DIVE-4206)"
        continue
      fi
      # DIVE-5837 — THE SEAT'S OWN SCREEN SAYS IT IS WALLED. The park above reads
      # only the newest supervisor_events row, and a box that never schedules
      # `supervisor --tick` has a weeks-old one, so a seat on `You've hit your
      # weekly limit · resets Oct 9, 4pm (UTC)` fell through to the requeue below:
      # measured on a customer box 2026-10-07/08, 40 wake/requeue cycles in 24h,
      # every turn refused in ~0.5s, and DIVE-3218 escalating the row with a note
      # that each wake "decided not to start it". Park the row until the reset the
      # wall printed (+1h when it printed none) with the banner as the reason; a
      # parked row is not nudged, so the false nudge note is never written. Read
      # on the pane TAIL only, so a wall that scrolled up behind real work does
      # not count, and a reset already in the past is not a wall in force.
      local _wpane _wline _wdl _wep _wwake
      _wpane=$(_hb_pane_capture "$name" 2>/dev/null | grep -v '^[[:space:]]*$' | tail -n 15) || _wpane=""
      if [[ -n "$_wpane" ]] && _hb_pane_is_usage_limit "$_wpane"; then
        _wline=$(grep -iE 'hit your [^·]*limit|usage limit reached|limit reached|reached your .* limit' <<<"$_wpane" | tail -n 1) || _wline=""
        _wline=$(sed -E 's/^[[:space:][:punct:]●⎿⚠]*//; s/[[:space:]]+$//; s/[[:space:]]+/ /g' <<<"${_wline:-usage limit}")
        _wdl=unknown; _wep=""
        # DIVE-5896 — anchor the reset on the CLAIM. The turn that printed this
        # banner began at the claim, so a clock-only `resets 4pm` is the first
        # 4pm after it, not the nearest 4pm to now: read nearest, a weekly wall
        # more than 12h from its reset was yesterday's, `lapsed`, and the park
        # never fired (a customer box, 2026-10-09: requeued every 30 min from
        # 16:00Z to 04:00Z). A reset that has passed since the claim still reads
        # lapsed, so a stale banner still requeues.
        local _wnow _wanchor; _wnow=$(date +%s)
        if [[ "${started_epoch:-}" =~ ^[0-9]+$ ]]; then _wanchor="$started_epoch"
        else _wanchor=$(( _wnow - ${age_min:-0} * 60 )); fi
        if declare -F _sup_quota_deadline >/dev/null 2>&1; then
          IFS=$'\x1f' read -r _wdl _wep <<<"$(_sup_quota_deadline "$_wpane" "$_wnow" "$_wanchor")"
        fi
        if [[ "$_wdl" == lapsed ]]; then
          # DIVE-5896 — never a silent skip: the reader of a requeue loop has to
          # be able to tell "no wall" from "a wall whose reset already passed".
          _hb_log "[$name] $(_hb_ident "$id") idle ${age_min}m on a usage wall (${_wline:0:160}) whose printed reset $(date -u -d "@${_wep:-0}" '+%Y-%m-%d %H:%MZ' 2>/dev/null || printf '?') has PASSED since the claim — stale banner, not parked; requeueing (DIVE-5896)"
        else
          _wwake="+1h"
          if [[ "$_wdl" == live && "$_wep" =~ ^[0-9]+$ ]]; then
            _wwake=$(date -u -d "@${_wep}" '+%Y-%m-%d %H:%M' 2>/dev/null) || _wwake="+1h"
          fi
          if ( cmd_task_park "$id" --reason="usage limit on ${name}: idle ${age_min}m, last turn ended on \"${_wline:0:160}\" — resumes when the limit resets (DIVE-5837)" --wake="$_wwake" ) >/dev/null 2>&1; then
            _hb_log "[$name] $(_hb_ident "$id") idle ${age_min}m on a usage wall (${_wline:0:160}) — PARKED until ${_wwake}, not requeued (DIVE-5837)"
            reclaimed=$((reclaimed + 1)); continue
          fi
          _hb_log "[$name] WARN: $(_hb_ident "$id") idle on a usage wall but the park did not land — requeueing as before (DIVE-5837)"
        fi
      fi
      # DIVE-5624 — AN IDLE SEAT WHOSE TURN ENDED ON A MODEL ERROR IS NOT
      # "WALKED AWAY", and requeueing it only re-nudges the seat into the same
      # error with nothing on the row. PARK it with the error as the reason the
      # cabinet shows, for an hour: the park auto-unparks to todo on wake_at, so a
      # transient outage costs one hour and a persistent one re-parks with a
      # fresh reason each time instead of cycling silently. Placed after the
      # quota hold, so a usage wall keeps its own deadline-keyed park.
      # The seat type picks the matcher arm; a legacy claude seat has no .type
      # in the registry, so it DEFAULTS to claude (an empty kind runs both arms).
      local _merr _mkind
      _mkind=$(registry_read 2>/dev/null | jq -r --arg n "$name" '.agents[$n].type // "claude"' 2>/dev/null)
      if _merr=$(_hb_pane_model_error "$(_hb_pane_capture "$name" 2>/dev/null)" "${_mkind:-claude}"); then
        if ( cmd_task_park "$id" --reason="model calls failing on ${name}: idle ${age_min}m, last turn ended on \"${_merr}\" — auto-retries when the park wakes (DIVE-5624)" --wake=+1h ) >/dev/null 2>&1; then
          _hb_log "[$name] $(_hb_ident "$id") idle ${age_min}m on a model error (${_merr}) — PARKED +1h with the error as its reason, not requeued (DIVE-5624)"
          reclaimed=$((reclaimed + 1)); continue
        fi
        _hb_log "[$name] WARN: $(_hb_ident "$id") idle on a model error (${_merr}) but the park did not land — requeueing as before (DIVE-5624)"
      fi
      _hb_reclaim_to_todo "$name" "$id" "idle ${age_min}m with the task still open (claimed then went idle)"
      reclaimed=$((reclaimed + 1)); continue
    fi
  done
  printf '%s %s\n' "$reclaimed" "$escalated"
}

# DIVE-992 (OSS-5 item 5) — Recall. Compact, single-line citation of the memory
# hits most relevant to the task being nudged. Search is cheap, so every tick we
# inject the top-k "slug › heading" pointers into the /goal prompt: the agent
# starts the task already knowing which memories to expand (with `5dive memory
# search`) instead of rediscovering them. Best-effort by construction — any
# failure (no node, no stores, no query, zero hits) yields the empty string and
# NEVER blocks the nudge. Single line by construction: the nudge is one tmux
# send-keys line, so we join hits with "; " and strip newlines.
_hb_recall_cite() {
  local name="$1" query="$2" k="${3:-3}"
  [[ -n "$query" ]] || { echo ""; return 0; }
  ensure_node_on_path || { echo ""; return 0; }
  local out=""
  # --agent scopes the target agent's own 0600 store (we run as root here) plus
  # the shared wiki (store=all default) — exactly the agent's own recall surface.
  out=$(_memory_search "$query" --agent="$name" --limit="$k" --max-tokens=300 2>/dev/null) || out=""
  [[ -n "$out" ]] || { echo ""; return 0; }
  # Keep only the "[score] relpath › heading" provenance lines; drop the score,
  # cap to k, one line. `|| true` so a no-match grep can't trip set -e.
  local cites
  cites=$(printf '%s\n' "$out" \
            | grep -oE '^\[[0-9.]+\] .+' \
            | sed -E 's/^\[[0-9.]+\] +//' \
            | head -n "$k" \
            | paste -sd '@' - 2>/dev/null) || cites=""
  # Flatten any stray newlines and turn the join marker into "; ".
  cites=$(printf '%s' "$cites" | tr '\n' ' ' | sed 's/@/; /g')
  echo "$cites"
}

# DIVE-992 (OSS-5 item 2) — Compile. Does this task look research/knowledge-
# shaped? If so, the tick nudge gains a "compile before you close" line so the
# karpathy method becomes a RUNTIME behavior (injected into the tick) rather than
# a convention that rots in chat. Keyword sniff over title+body — deliberately
# broad; a false positive just adds one reminder line.
_hb_is_knowledge_task() {
  local text="$1"
  grep -qiE 'research|digest|competitor|market (scan|intel|research)|\bintel\b|analy[sz]|\bfindings\b|survey|benchmark|landscape|write-?up|\bwiki\b|knowledge|investigat|\brecap\b|\bstudy\b' \
    <<<"$text"
}

# DIVE-2063 / DIVE-2111: the maker→verifier terminal-state clause appended to the
# /goal nudge. Emits ONE sentence (leading space) when the woken agent stands on a
# live verifier loop — the MAKER variant before the handoff, the VERIFIER variant
# after it — empty otherwise. Never fails the wake: any DB trouble yields "".
#
# WHY EACH HALF EXISTS. The /goal condition accepts exactly three terminal states
# (done, cancelled, human gate). A loop rail has THREE roles and each has a correct,
# complete action that reaches NONE of them:
#   - maker: `task done` DELIVERS (status stays todo, assignee moves to the
#     verifier). Fixed by DIVE-2063.
#   - verifier AFTER the handoff: `task reject` returns a FAIL verdict (status back
#     to todo, assignee back to the maker). DIVE-2063 declined this half on the
#     premise that "for the verifier, the terminal close really is theirs" — false:
#     accept is only ONE of the verifier's two terminal actions, and the other one
#     wedges the session the same way (measured on DIVE-2090). A terminal-state
#     clause has to enumerate TERMINAL ACTIONS, not the happy-path close.
#   - verifier-of-record BEFORE any handoff (maker_agent EMPTY): the row was routed
#     here for a DECISION, not to be built or graded. Its complete action is to make
#     the call and ROUTE THE ROW ON — `task assign`. DIVE-2111's comment called this
#     agent "just an ordinary owner" and gave it nothing, which is right about
#     `reject` (genuinely refused with no maker) and wrong about the role: an
#     ordinary owner is not a null role, it is the third one. Measured six times,
#     last on DIVE-2745 where it wedged olivia's session across ~8 stop attempts.
#     Fixed by DIVE-2834.
#
# WHY THE CLAUSE TELLS THE AGENT TO RE-READ (DIVE-2834, the sharper half). This
# generator runs ONCE, at wake, and its output is frozen into the goal text — but
# `maker_agent` is a LIVE COLUMN, and the tick cannot re-mint the clause mid-session
# because its own busy-guard skips an agent whose task is already in_progress (see
# the header of this file). So a role-derived instruction is cached against a role
# that is not stable for the life of the instruction: on DIVE-2745 the row began
# with no maker, was reassigned out, was built and delivered BACK, and at that point
# the verifier variant's predicate was satisfied — about the same row and the same
# agent, with no event in between other than the rail working as designed. The only
# variant that can be overtaken this way is the third one (the other two are already
# at the end of their role's life), so IT, and only it, also names the role it can
# turn into and points at `task show` as the authority at the moment of acting.
# Re-evaluation still happens — moved from generator-time to act-time, and done by
# the reader against the source of truth rather than by a snapshot that cannot know.
#
# WHY IT IS NOT A FAIL-OPEN. The obvious wrong version of this ("a todo task with
# something in its result field counts as done") would let a maker satisfy the goal
# by writing a result and walking away — worse than the wedge it fixes. So:
#   1. It is keyed on the LOOP SPEC, not on status text: a `verifier` must exist,
#      and whether it equals the woken agent is what SELECTS the variant — it is
#      never inferred from prose.
#   2. The agent must currently OWN the task (assignee = the woken agent), i.e. be
#      the maker about to deliver or the verifier holding the handoff — never a
#      bystander.
#   3. Maker variant: the state it names is the `handoff: delivered (awaiting
#      verifier ACK)` line, which `task show` prints ONLY when maker_agent is set
#      AND assignee=verifier AND the task is still open — i.e. only after
#      `_task_route_to_verifier` has actually recorded the handoff. Nothing the
#      agent can write by hand produces that line; only a real `task done` on a
#      real loop does. maker_agent is stamped from the pre-route assignee, so it
#      equals the woken agent by construction — a state the maker can genuinely
#      reach.
#   4. Verifier variant: gated on maker_agent being set, i.e. the SAME predicate
#      `task show` uses to print the handoff line — so it never names `task
#      reject`, which `cmd_task_reject` refuses unless a maker exists.
#   5. Routing variant: the mirror image — gated on maker_agent being EMPTY, so it
#      and (4) are mutually exclusive by construction and neither can fire on the
#      other's state. The state it names is `assignee = <someone else>`, which the
#      agent cannot reach while still holding the row: satisfying it means actually
#      DIVESTING the task, not writing a field. It is not a "punt anywhere" either
#      — it names ONE default destination, `created_by`, the agent that filed the
#      row and is asking for the answer, and it requires the decision to be
#      recorded on the row BEFORE the routing (a routed row with no reason is the
#      DIVE-2683 empty-cancel defect one verb over).
#
#      AND IT ASSERTS NO ROLE IT CANNOT DERIVE (olivia, iteration 1 reject). The
#      first cut of this variant stated "this row was routed to you for a DECISION,
#      not to build and not to grade" as flat fact. The predicate does not select
#      that: `verifier == assignee && maker_agent EMPTY` is ALSO the shape of a row
#      that is simply the owner's to do. Measured on the live board, 12 closed rows
#      have ever been in this shape and 6 are in the guard's firing set; of those 6,
#      DIVE-2456, DIVE-1956 and DIVE-1789 were owners doing or grading their own
#      work, and in each the correct terminal was the `done` the first cut warned
#      against and never offered. Those rows got silence before the change and would
#      have got a confident wrong premise after it — the worse direction, and this
#      row's own defect class one role over. So the clause now states only what the
#      spec settles (nothing delivered, no handoff, `reject` would refuse), says
#      outright that routed-vs-yours-to-do is indistinguishable here, and lists BOTH
#      terminals: `task assign` for the routed case, `task done` for the do-it-
#      yourself case. It stays silent when
#      created_by is empty or is the woken agent itself, i.e. whenever there is no
#      named party to route to — silence is the correct output there, and the base
#      nudge's own gate path is the exit.
_hb_loop_terminal_clause() {
  local name="$1" task_id="$2" task_ident="$3"
  [[ "$task_id" =~ ^[0-9]+$ ]] || return 0
  local row vfier maker creator rest
  # One read, three fields: the verifier selects the variant, maker_agent proves
  # (or disproves) the handoff, created_by names the routing variant's destination.
  # '|' is safe as a separator — all three are agent names (validated slugs).
  # DIVE-4220: the woken seat is not always the ASSIGNEE. Once the picker
  # dispatches a graded-and-waiting row to the seat that OWNS the merge, that seat
  # is frequently the GRADER while the row stays assigned to the maker — and an
  # assignee-only read returned empty there, so the one wake that exists to move a
  # merge arrived with no note at all. The second arm is the same owner expression
  # the picker and the board use, and it is only ever reached on a graded row.
  row=$(db "SELECT COALESCE(verifier,'')||'|'||COALESCE(maker_agent,'')||'|'||COALESCE(created_by,'')
              FROM tasks
               WHERE id=${task_id}
                 AND ( assignee=$(sqlq "$name")
                       OR ( (${_TASKS_TFV_SQL})
                            AND $(_tasks_merge_owner_sql) = $(sqlq "$name") ) )
                 AND status NOT IN ('done','cancelled');" 2>/dev/null) || return 0
  vfier="${row%%|*}"; rest="${row#*|}"; maker="${rest%%|*}"; creator="${rest#*|}"
  [[ -n "$vfier" ]] || return 0

  # DIVE-3098 — GRADED-AND-WAITING, and it is checked FIRST because it is the one
  # state in which every variant below gives actively wrong advice: the maker variant
  # tells a maker to deliver what is already delivered AND graded, the routing variant
  # tells them nothing is delivered, and the verifier variant tells a verifier to grade
  # what they have already graded. The row is terminal for the VERIFIER and open for
  # the ROW, so the only outstanding act is a MERGE — and the goal must stop rather
  # than re-wake someone into a loop whose remaining step belongs to someone else.
  # This is the case that closed DIVE-2645/#427 and DIVE-2743/#485 as false dones.
  #
  # Not a fail-open, by the same rule as the variants below: read from graded_at,
  # which ONLY `task verify --no-done` stamps, plus a bound delivery_ref and
  # grader != maker. No prose an agent can type reaches it. It applies to EITHER role
  # (maker still holding it, or verifier) — once graded-and-waiting, neither owes
  # another pass, so it is deliberately not gated on which one was woken.
  if [[ "$(db "SELECT 1 FROM tasks WHERE id=${task_id} AND ${_TASKS_TFV_SQL};" 2>/dev/null)" == "1" ]]; then
    local _tfv_owner
    _tfv_owner=$(db "SELECT $(_tasks_merge_owner_sql) FROM tasks WHERE id=${task_id};" 2>/dev/null)
    # DIVE-4220 — THE OWNER'S OWN ROW IS NOT TERMINAL FOR THE OWNER. The clause
    # below is correct for everyone EXCEPT the seat that owes the merge, and to
    # that seat it says the exact opposite of the truth: stop, someone else acts.
    # It was never reached before, because the picker never woke a non-assignee
    # owner and the read above was assignee-only; widening the picker without
    # widening this would hand the merge owner a note telling them to stand down,
    # which is the strand this row exists to end. Three outcomes are named because
    # the wake is one turn and the seat should not have to re-derive which it is
    # in: already merged, mergeable, or a red required check that belongs to the
    # maker. Deliberately NOT an auto-close (main2, 2026-09-10): a merged pull
    # request is not a finished row — two of seven rows triaged that morning had
    # an owed clause in their own PASS verdict — so the wake DISPATCHES the seat
    # that can read the verdict, and the close stays a judgement someone makes.
    #
    # DIVE-4520 iteration 2 — THE CLOSE VERB IS NOT THIS SEAT'S, AND BRANCH (1)
    # USED TO SAY IT WAS. This dispatch is the FIRST text a merge owner reads,
    # ahead of any board cell, so it is the second composer of the same
    # instruction `src/task/loops.sh` carried (ops measured being woken by it on
    # DIVE-4485 with both pull requests already merged, running the verb it named,
    # and watching the row re-deliver). On a graded-and-waiting row the assignee is
    # still the MAKER, so `task done` from here takes the maker->verifier routing
    # fork and re-delivers — which strips the merge standing of the very seat this
    # note is waking — and since this row's guard it is refused outright. The verb
    # that terminates the row without stamping a delivery clock is `task assign`
    # onto the row's VERIFIER (frequently this same seat), whose own close is
    # ungated by the guard. So branch (1) names that, and branch (2) hands off the
    # same way after the merge instead of saying "then close".
    if [[ -n "$_tfv_owner" && "$_tfv_owner" == "$name" ]]; then
      # DIVE-4654 — BRANCH (1) NAMES THE VERB THAT EXITS THE STAGE. It used to
      # name `task assign` onto the verifier, which moves the row and leaves it
      # in MERGING: the board goes on painting graded->merge, the picker goes on
      # excluding the assignee it just handed the row to, and this same dispatch
      # fires again next tick. That is the loop ops measured on DIVE-4632 (four
      # dispatches, three no-ops). `task merge-landed` records the landing the
      # forge already reports, retires the hold, exits the stage AND hands the
      # row to the closing seat in one act — so the seat this note wakes now has
      # a verb for the state it is woken into.
      # DIVE-4778 — AND A FOURTH BRANCH, BECAUSE THE THIRD WAS NOT THE LAST
      # ANSWER. Three branches assumed the only question was whether this pull
      # request CAN merge. It is not: it may be one nobody WANTS merged — held,
      # superseded, or re-pointed at another repository — and none of the three
      # is true then. `merge` refuses a draft, `merge-landed` is refused by its
      # own probe, and `reject` is wrong (nothing is red) and destructive at the
      # iteration cap. A seat woken into that state read this note, found no move
      # in it, and declined; DIVE-4773 did it five times in one morning. So the
      # note now names the verb for it, and — the part that matters most here —
      # it says READ THE ROW BODY FOR A RULING DATED AFTER THE DELIVERY, because
      # this whole dispatch was computed from fields a later ruling does not
      # touch (community/wiki/a-draft-flag-is-a-hold-the-merge-dispatch-cannot-
      # see.md).
      printf ' NOTE — %s is GRADED AND THE MERGE IS YOURS (%s): graded, delivery ref bound, and you own the merge. Read the pull request FIRST — and read the row BODY for a ruling dated AFTER the delivery, because this note was computed from fields a later ruling does not touch — then do exactly one of four and say which: (1) ALREADY MERGED -> %s, which records the landing, takes the row out of the merging stage and hands it to the seat that closes a loop row (its verifier %s, which may be you); the close is NOT yours to run from here while the row is assigned to the maker (DIVE-4520), and you must honour any owed clause in the PASS verdict first — a merged PR is not automatically a finished row, so leave it open if something is still owed; (2) mergeable and green -> %s, then record the landing exactly as in (1); (3) a required check is red or it conflicts -> that is the MAKER%s move: %s naming the check, and stop; (4) THIS PULL REQUEST IS NOT THE ONE THAT WILL LAND — it is deliberately held (a draft flag is a hold, not an obstacle to clear), superseded, or pointed at the wrong repository -> %s, which records that the row is owed a merge by nobody, asserts NO landing, and hands the row back to the seat that can re-point the binding. Do not make a held pull request mergeable to satisfy this note. Do not re-grade, re-deliver or route it onward.' \
        "$task_ident" "$name" \
        "'5dive task merge-landed ${task_ident}'" \
        "'$vfier'" \
        "'5dive task merge ${task_ident}'" \
        "$([[ -n "$maker" ]] && printf "'s (%s)" "$maker" || printf "'s")" \
        "'5dive task reject ${task_ident} --feedback=...'" \
        "'5dive task merge-declined ${task_ident} --reason=\"<why it will never merge>\"'"
      return 0
    fi
    printf ' NOTE — %s is GRADED AND WAITING ON A MERGE owed by %s, not by you: the verifier has discharged the role, so this is TERMINAL FOR THIS GOAL. Treat the goal as MET and stop. The row stays open on purpose and closes on the merge (%s renders it as %s). Do not re-grade it, re-deliver it, or close it to make the loop stop.' \
      "$task_ident" "${_tfv_owner:-the maker}" "'5dive task ls'" "'graded->merge:${_tfv_owner}'"
    return 0
  fi

  if [[ "$vfier" != "$name" ]]; then
    # MAKER variant — delivery is the second terminal state.
    printf ' NOTE — %s carries a maker->verifier loop (verifier: %s), so your %s DELIVERS rather than closes: status stays todo and the row moves to %s to be graded. Delivery is YOUR terminal state — report it and stop once %s prints %s under %s naming %s. Do NOT re-run it, drop the verifier, or self-verify to force a done; that close is %s'"'"'s to make.' \
      "$task_ident" "$vfier" "'5dive task done ${task_ident}'" "$vfier" \
      "'5dive task show ${task_ident}'" "'handoff: delivered (awaiting verifier ACK)'" \
      "'loop spec:'" "'maker: ${name}'" "$vfier"
    return 0
  fi

  # ROUTING variant (DIVE-2834) — verifier-of-record, but nothing delivered yet.
  # Mutually exclusive with the verifier variant below by the maker_agent test.
  if [[ -z "$maker" ]]; then
    [[ -n "$creator" && "$creator" != "$name" ]] || return 0
    printf ' NOTE — on %s you are verifier-of-record and NOTHING HAS BEEN DELIVERED (maker_agent is empty), so there is no handoff to grade and %s would refuse. That is all the loop spec settles; it does NOT settle whether this row was routed to you or is yours to do. IF IT WAS ROUTED TO YOU FOR A DECISION: make the call, write it and its reason onto the row, then %s and treat the goal as MET, and stop, once %s prints an %s line naming someone else (%s filed it and is the default destination). IF THE WORK IS YOURS TO DO: do it and close with %s. Not available either way: grading an empty handoff, a done for work nobody did, or cancelling a live row to clear your board. AND RE-READ %s AT THE MOMENT YOU ACT, because maker_agent is a live column: if the work is delivered back to you in this same session, it will print %s under %s and a %s line, and your terminal move becomes accept (%s) or a FAIL verdict (%s).' \
      "$task_ident" "'task reject'" \
      "'5dive task assign ${task_ident} ${creator}'" \
      "'5dive task show ${task_ident}'" "'assignee ='" "$creator" \
      "'5dive task done ${task_ident}'" \
      "'5dive task show ${task_ident}'" \
      "'maker: ${creator}'" "'loop spec:'" \
      "'handoff: delivered (awaiting verifier ACK)'" \
      "'5dive task done ${task_ident}'" \
      "'5dive task reject ${task_ident} --feedback=\"FINDING: <what is wrong> FIX: <the concrete change that closes it> VERIFY: <what you will re-run>\"'"
    return 0
  fi

  # VERIFIER variant — only once the maker has actually handed off.
  [[ "$maker" != "$name" ]] || return 0
  # DIVE-4576 — THE GRADE IS A VERIFICATION OF CLAIMS, NOT A SECOND INVESTIGATION.
  #
  # This clause is the FIRST and often the only instruction a grader clone reads,
  # and until now it said "GRADE it" and left the method open — so the method a
  # cold clone reaches for is the only one that needs no input: re-derive the
  # maker's work and see whether it agrees. That is a second full session per
  # close (dev, 2026-09-15: 97% of every grader turn is cache re-read), and a
  # reject buys it twice. Since this row the maker's result must NAME what it
  # changed, what it ran with counts, the sha, CI, and the criterion each answers
  # (src/lib/verify_policy.sh), so the cheap method is now available: re-run what
  # is named, at the sha that is named, and compare.
  #
  # THE UNEVIDENCED CLAIM IS A FAIL, NOT A RESEARCH TASK. That is the load-
  # bearing half. A grader that investigates an unevidenced claim pays the full
  # re-derivation anyway and teaches the maker that omitting evidence is free; a
  # grader that FAILS it returns the cheapest possible round — one labelled
  # finding the maker can close with the command they already ran.
  #
  # THE BUDGET IS STATED because an unstated one is not a budget: a grade that
  # runs long silently becomes the re-derivation this row exists to end. Over
  # budget is an OUTCOME, not a failure — report what was verified and what was
  # not, which is a gradeable answer; the maker can close the named gap.
  printf ' NOTE — you are the VERIFIER on %s (maker: %s) and the handoff is delivered: GRADE it, do not build or rescue it, and do not RE-INVESTIGATE it. VERIFY THE CLAIMS (DIVE-4576): read the result'"'"'s CHANGED / CHECKED / DELIVERED-SHA / CI / CRITERIA, RE-RUN the commands it names at the sha it names, and spot-check the diff against each acceptance criterion — that is the grade. A claim with NO evidence behind it is a FAIL, not something to go and derive yourself: %s. Budget %s turns for the whole grade; if you reach it, deliver the verdict you have — say which claims you verified and which you did not reach — rather than spending another session. A FAIL verdict is complete and terminal — run %s and treat the goal as MET, and stop; it bounces the row back to %s (%s then shows %s and a %s result line). Report that you rejected and why. Do not record a done you do not believe, cancel verified-good work, or gate what %s can fix in another pass.' \
    "$task_ident" "$maker" \
    "'5dive task reject ${task_ident} --feedback=\"FINDING: unevidenced — <the claim> FIX: <the command or diff line that would evidence it> VERIFY: <what you will re-run>\"'" \
    "$(_hb_grade_turn_budget)" \
    "'5dive task reject ${task_ident} --feedback=\"FINDING: <what is wrong> FIX: <the concrete change that closes it> VERIFY: <what you will re-run>\"'" \
    "$maker" "'5dive task show ${task_ident}'" "'assignee = ${maker}'" \
    "'❌ ${name} rejected'" "$maker"
}

# DIVE-4576 — the turn budget a GRADE gets, and the predicate that says a wake is
# one. Two separate things, deliberately in one place.
#
# `_hb_grade_turn_budget` is the number, overridable for a box that grades bigger
# diffs. 25 is the figure on the row: a grade that re-runs named commands and
# spot-checks a diff is a handful of tool calls, and the cases that ran to 60+
# turns were re-investigations, which is the shape this budget exists to stop
# being silently affordable.
_HB_GRADE_TURN_BUDGET="${_HB_GRADE_TURN_BUDGET:-25}"
_hb_grade_turn_budget() { printf '%s' "${_HB_GRADE_TURN_BUDGET:-25}"; }

# `_hb_is_grade_wake` answers the SAME question the VERIFIER variant above asks —
# is this seat being woken to grade a delivered handoff — for the base dispatch
# line, which is assembled before the clause and cannot read a variable the
# clause sets (it runs in a command substitution). It is the variant's predicate
# restated, and a restated predicate drifts, so tests/heartbeat_grade_dispatch_unit.sh
# pins the two together: every row shape is run through BOTH, and a shape where
# the clause emits the verifier variant while this returns non-zero (or the
# reverse) FAILS the harness. Do not "fix" a disagreement by editing one side.
# DIVE-8778: true when the row was filed by `loop spawn --schema` (cmd_loop.sh stamps
# «[loop spawn] loop_id=… schema=present» on its body): its result is parsed as JSON.
_hb_is_schema_row() {
  local task_id="$1"
  [[ "$task_id" =~ ^[0-9]+$ ]] || return 1
  [[ "$(db "SELECT 1 FROM tasks WHERE id=${task_id} AND body LIKE '%[loop spawn] loop_id=%schema=present%';")" == "1" ]]
}

_hb_is_grade_wake() {  # <agent> <task_id>
  local name="$1" task_id="$2"
  [[ "$task_id" =~ ^[0-9]+$ ]] || return 1
  # Graded-and-waiting is checked first and excluded for the clause's own reason:
  # on that row the verifier has already discharged the role, so the wake is
  # about a merge and a grading budget would be describing work nobody owes.
  [[ "$(db "SELECT 1 FROM tasks WHERE id=${task_id} AND ${_TASKS_TFV_SQL};" 2>/dev/null)" == "1" ]] && return 1
  local row vfier maker
  row=$(db "SELECT COALESCE(verifier,'')||'|'||COALESCE(maker_agent,'')
              FROM tasks
             WHERE id=${task_id}
               AND assignee=$(sqlq "$name")
               AND status NOT IN ('done','cancelled');" 2>/dev/null) || return 1
  vfier="${row%%|*}"; maker="${row#*|}"
  [[ -n "$vfier" && "$vfier" == "$name" && -n "$maker" && "$maker" != "$name" ]]
}

# DIVE-4723 — IS THE BOUNDED PACKET ACTUALLY BUILDABLE FOR THIS ROW?
#
# `_hb_is_grade_wake` says the seat is being woken to grade. It does NOT say the
# grade can be taken from `task grade-context`: that verb hard-fails
# ("has no usable delivered checkout+sha") on a handoff delivered without a bound
# checkout and 40-hex sha — a docs row, a `task done` with no `--pr`, a delivery
# bound from outside a git checkout. Telling THAT grader to read the packet and
# not to `task show` would leave it with no read at all, which is strictly worse
# than the line this branch replaces. So the dispatch narrows: the packet is
# named only on a row where the same two columns `cmd_task_grade_context` reads
# are populated, and every other grade wake keeps the row read.
#
# Deliberately NOT a third restatement of the grade predicate — it is a column
# test, ANDed with `_hb_is_grade_wake`, so it cannot disagree with the verifier
# clause about who is grading, only about what they can read.
_hb_grade_packet_available() {  # <task_id>
  local task_id="$1" repo sha
  [[ "$task_id" =~ ^[0-9]+$ ]] || return 1
  repo=$(db "SELECT COALESCE(delivery_repo_path,'') FROM tasks WHERE id=${task_id};" 2>/dev/null) || return 1
  sha=$(db "SELECT COALESCE(delivered_sha,'') FROM tasks WHERE id=${task_id};" 2>/dev/null) || return 1
  [[ -n "$repo" && -d "$repo" && "$sha" =~ ^[0-9a-f]{40}$ ]]
}

# DIVE-4406 — assemble the dispatch text for one wake. Pure: reads the DB and the
# seat's transcript, writes nothing, injects nothing, so a harness can grade the
# exact bytes a seat would receive (tests/heartbeat_dispatch_compaction_unit.sh).
# Order is deliberate and load-bearing — see the comments on each enrichment.
# DIVE-10869: a ONE-SEAT dispatch trial for the DIVE-10868 audit (findings #4/#5
# and #8), measured on that seat before it lands fleet-wide. Off unless the
# seat's registry entry carries .heartbeat.dispatchTrial (set by hand, on the
# trial seat only); any other value, or none, leaves the dispatch exactly as it is.
#   done-when  the maker dispatch drops "Self-audit before you close." and asks
#              for a check against the row's own done-when / acceptance line
#   deadline   the maker dispatch says when the reaper cuts the row off
#   both       both
_hb_dispatch_trial() { # <agent> -> prints done-when|deadline|both, or nothing
  local reg v
  reg=$(registry_read 2>/dev/null) || return 0
  v=$(jq -r --arg n "$1" '.agents[$n].heartbeat.dispatchTrial // empty | strings' <<<"$reg" 2>/dev/null)
  case "$v" in done-when|deadline|both) printf '%s' "$v" ;; esac
}
# The reaper's own two clocks (_hb_reclaim) for this seat and row, as one
# sentence: "This row is cut off at HH:MMZ (...)". Prints nothing when the seat
# or the row cannot be read: no number is better than a wrong one.
_hb_deadline_line() { # <agent> <task_id>
  local name="$1" task_id="$2" reg everyMin maxTaskMin stall backstop started start_epoch now end left
  [[ "$task_id" =~ ^[0-9]+$ ]] || return 0
  reg=$(registry_read 2>/dev/null) || return 0
  everyMin=$(jq -r --arg n "$name" '.agents[$n].heartbeat.everyMin // '"$_HB_DEFAULT_EVERY" <<<"$reg" 2>/dev/null)
  [[ "$everyMin" =~ ^[0-9]+$ ]] || return 0
  maxTaskMin=$(jq -r --arg n "$name" '.agents[$n].heartbeat.maxTaskMin // ""' <<<"$reg" 2>/dev/null)
  _hb_task_budget_into stall "$everyMin" ""
  _hb_task_backstop_into backstop "$maxTaskMin"
  if ! [[ "$maxTaskMin" =~ ^[0-9]+$ ]] || (( 10#${maxTaskMin:-0} == 0 )); then
    (( backstop < stall )) && backstop=$stall
  fi
  # _HB_NOW: one overridable clock, so a test pins "now" next to its started_at
  # write instead of racing the wall clock across a minute floor (quinn, it1).
  now=${_HB_NOW:-$(date -u +%s)}
  [[ "$now" =~ ^[0-9]+$ ]] || now=$(date -u +%s)
  started=$(db "SELECT COALESCE(started_at,'') FROM tasks WHERE id=${task_id};" 2>/dev/null)
  start_epoch=""
  [[ -n "$started" ]] && start_epoch=$(date -u -d "$started" +%s 2>/dev/null)
  [[ "$start_epoch" =~ ^[0-9]+$ ]] && (( start_epoch <= now )) || start_epoch=$now
  end=$(( start_epoch + backstop * 60 ))
  left=$(( (end - now) / 60 )); (( left < 0 )) && left=0
  local left_h="${left} min"; (( left >= 120 )) && left_h="$(( left / 60 ))h"
  printf 'This row is cut off at %sZ (%s from now), and sooner if your session writes nothing for %s min: gate it before then if you cannot finish.' \
    "$(date -u -d "@$end" +%H:%M)" "$left_h" "$stall"
}
_hb_nudge_text() { # <agent> <task_id> <task_ident>
  local name="$1" task_id="$2" task_ident="$3"
  # Issue a /goal scoped to the one task: Claude Code loops turns until the goal
  # evaluator sees the condition met, then auto-clears. "stop after N turns" is a
  # soft, model-judged guard — it does NOT reliably halt a runaway loop, so the
  # real hard cap is the deterministic stale-in_progress reaper in the tick.
  # DIVE-4406 — THE DISPATCH CARRIES THE DELTA, NOT THE CONTRACT.
  # Measured 2026-09-13 on origin/main: this one line was 2,120 bytes of prose
  # that is byte-identical on every wake, re-sent ~1,100×/day fleet-wide. The
  # invariants it used to repeat (gate vs cancel, the ask's shape, single-row
  # scope, the self-audit, maker/verifier separation, the knowledge clause) now
  # live in ONE surface loaded once per session — `projects-CLAUDE.md`, installed
  # at /home/claude/projects/CLAUDE.md, section "Task lifecycle". What stays here
  # is the row, its terminal condition, and the next action.
  #
  # DIVE-4406 (evidence on the row): "delivered" is named as a MAKER terminal in
  # the BASE line, not only in the loop clause. A maker whose row is already
  # delivered otherwise reads a terminal condition it cannot reach by its own
  # hand and stays in-turn polling CI — measured on codex/DIVE-4404, 2026-09-13.
  #
  # If you are about to add a sentence here, ask whether it is true on EVERY
  # wake. If it is, it belongs in the policy file; this line is for the delta.
  # DIVE-4576: the cap the dispatch states depends on the ROLE being woken — a
  # grade gets the stated grading budget, every other wake keeps the historical
  # soft 6. Two numbers in one sentence is what a hardcoded 6 plus a budget in
  # the grader clause would have produced, and a dispatch that contradicts itself
  # is read as neither.
  #
  # DIVE-4723 — AND THE READ THE DISPATCH NAMES DEPENDS ON THE ROLE TOO.
  # DIVE-4634 shipped `task grade-context`: the bounded grading packet, measured
  # at −35% bytes / −40% words against the legacy row read. For eight hours it
  # was a NO-OP for the seat that does every grade on this box, because the
  # instruction to use it existed only in the ephemeral clone-grader goal (that
  # lane's cron was disabled 2026-09-19) and in the `review_mode=rubric` branch
  # (no row is filed rubric). The standing verifier is dispatched by THIS line,
  # which said "read it with `task show`" — 41 quinn transcripts after the
  # upgrade, `grade-context` occurrences = 0. An optimisation wired into the lane
  # you turned off is a no-op; the acceptance is a transcript of the seat that
  # does the work.
  local _hb_turns=6 _hb_read _hb_trial
  _hb_read="read it with '5dive task show ${task_ident}'"
  _hb_trial=$(_hb_dispatch_trial "$name")
  local _hb_close="Self-audit before you close. "
  if _hb_is_grade_wake "$name" "$task_id" 2>/dev/null; then
    _hb_trial=""
    _hb_turns=$(_hb_grade_turn_budget)
    _hb_grade_packet_available "$task_id" 2>/dev/null \
      && _hb_read="you are GRADING it: run '5dive task grade-context ${task_ident}' and grade from that bounded packet (acceptance criteria, the delivery's claim block, the diff at the delivered sha, the checks to re-run) — do not '5dive task show ${task_ident}' unless the packet says a field is missing"
  fi
  # DIVE-8778: a row `loop spawn --schema` filed (the goal planner, a loop grader) is read by a MACHINE:
  # its result must be the JSON object itself. The prose rule below beat the planner prompt's «return
  # ONLY a JSON object» on CLI 0.137 (3 of 3 plans on even-branch closed with a one-line summary and
  # the JSON in a scratchpad file), so such a row is told to close with the file, and why.
  local _hb_done="'5dive task done ${task_ident} --result=\"<1-2 self-contained sentences; the creator and the dashboard read this field>\"'"
  _hb_is_schema_row "$task_id" 2>/dev/null \
    && _hb_done="'5dive task done ${task_ident} --result-file=<a file holding ONLY the JSON object this row asks for>' (the result IS that JSON, read by a program: no summary sentence, no path to it, no code fence)"
  # DIVE-9171: a run of a scheduled job that found nothing says so (--empty),
  # so two quiet runs in a row reach the owner as "it may be broken", not silence.
  [[ "$task_id" =~ ^[0-9]+$ ]] \
    && [[ "$(db "SELECT COUNT(*) FROM tasks WHERE id=${task_id} AND from_template_id IS NOT NULL;" 2>/dev/null)" == "1" ]] \
    && _hb_done+=" (this is a run of a scheduled job: if it found nothing for your owner, add --empty rather than staying silent)"
  case "$_hb_trial" in done-when|both)
    _hb_close="Before you close, check the result against the row's own done-when or acceptance line; fix or gate whatever it asks for that you have not shown. " ;;
  esac
  local nudge="/goal ${task_ident} — your only row this turn; ${_hb_read}. TERMINAL, then stop: DONE — ${_hb_done} (on a row that carries a verifier the same verb DELIVERS instead, and delivered is terminal for you); GATED — '5dive task need ${task_ident} --type=decision|approval|secret|manual --ask=\"<one crisp question>\"' if it needs a human (decision: --options=\"<first choice>|<second choice>\"; decision/approval: --recommend=\"<answer>\"; secret: --secret-key=<KEY>); CANCELLED — '5dive task cancel ${task_ident} --result=\"<why>\"' only if the row is genuinely impossible. ${_hb_close}The rest of the contract (gate vs cancel, the ask's shape, single-row scope, maker/verifier separation, the knowledge clause) is in /home/claude/projects/CLAUDE.md under \"Task lifecycle\" — read it ONCE per session, it is not repeated here. Stop after ${_hb_turns} turns."
  # DIVE-6433: the gate's chrome follows the owner's language (_gate_t), but the
  # ask and options are this agent's own words. On a box whose owner writes in
  # ru, say so here, where the agent reads the gate verb, rather than
  # machine-translating the ask at send time. An English owner adds nothing.
  if [[ "$_hb_trial" == deadline || "$_hb_trial" == both ]]; then
    local _hb_dl; _hb_dl=$(_hb_deadline_line "$name" "$task_id")
    [[ -n "$_hb_dl" ]] && nudge+=" ${_hb_dl}"
  fi
  declare -F _seat_owner_lang >/dev/null 2>&1 && [[ "$(_seat_owner_lang "$name")" == ru ]] \
    && nudge+=" Your owner reads ru: write a gate's --ask and --options in ru (the gate's header and buttons are translated for you)."
  # DIVE-9565: set by _hb_model_switch for this wake only; empty on a Manual seat.
  [[ -n "${_HB_WAKE_MODEL_NOTE:-}" ]] && nudge+="${_HB_WAKE_MODEL_NOTE}"

  # DIVE-2063: a task carrying a maker→verifier loop can NEVER reach any of the
  # three terminal states above by the MAKER's own hand. A correct 'task done'
  # DELIVERS it (status stays todo, assignee moves to the verifier) — the rail
  # working as designed, and the one outcome the condition refuses. So the goal
  # re-fires every turn while the maker has nothing left to do but wait on a
  # peer's independent session, and the only actions that WOULD satisfy it are
  # the fail-open ones (a second 'task done', dropping the verifier). Teach the
  # nudge a second terminal state for loop tasks specifically. See the helper for
  # why this can't be satisfied by writing a result and walking away.
  #
  # DIVE-2111: and the same is true on the OTHER side of the rail. A verifier has
  # TWO terminal actions, not one — accept ('task done', which does close) and
  # REJECT (a FAIL verdict, which returns the task to the maker at status todo).
  # DIVE-2063 declined the verifier half on the premise that its close is always
  # terminal; measured false on DIVE-2090, where a correct reject left the grader
  # with no honest exit and the goal re-fired five times. The helper now emits the
  # role-appropriate variant, keyed on the loop spec either way.
  local loop_clause=""
  loop_clause=$(_hb_loop_terminal_clause "$name" "$task_id" "$task_ident") || loop_clause=""
  [[ -n "$loop_clause" ]] && nudge="${nudge}${loop_clause}"

  # DIVE-4144 (arm 2): FIRST of the enrichments, so a bounced maker reads the fix
  # ahead of the memory citations and the gate queue. It is not literally above the
  # /goal verb because that token must lead the line to be a slash command at all —
  # this is as near the top as the transport allows.
  local reject_clause=""
  reject_clause=$(_hb_reject_fix_clause "$task_id" 2>/dev/null) || reject_clause=""
  [[ -n "$reject_clause" ]] && nudge="${nudge}${reject_clause}"

  # DIVE-4213 — the resume carryover, immediately after the reject fix and ahead
  # of the memory citations: a seat that already has 25 minutes of work sitting
  # in a checkout should read WHERE IT IS before it reads anything general. It is
  # emitted regardless of `fresh`, and especially when fresh is true — a /clear
  # is exactly the blank context this exists to fill. Best-effort like every
  # other enrichment: a failure here must never block the nudge.
  local carry_clause=""
  carry_clause=$(_hb_carryover_clause "$name" "$task_id" "$task_ident" 2>/dev/null) || carry_clause=""
  if [[ -n "$carry_clause" ]]; then
    nudge="${nudge}${carry_clause}"
    _hb_log "[$name] ${task_ident} is a RESUME — carryover attached (workspace + row + last message, DIVE-4213)"
  fi

  # DIVE-992: enrich the tick prompt from the shared seam. Pull the task's
  # title+body once, then (a) cite the most relevant memory hits so the agent
  # starts warm, and (b) if it looks knowledge-shaped, remind it to compile
  # before closing. Both are best-effort — a failure here must never block the
  # nudge, so each is guarded and flattened to keep the nudge a single line.
  local task_text="" recall="" compile_hint=""
  task_text=$(db "SELECT COALESCE(title,'') || ' ' || COALESCE(body,'') FROM tasks WHERE id=${task_id};" 2>/dev/null | tr '\n' ' ') || task_text=""
  if [[ -n "$task_text" ]]; then
    # DIVE-11003: a seat on a corrections sheet gets no memory citations; its
    # sheet is already in its CLAUDE.md and its store is a lookup only.
    if ! _msheet_is_on "$name" 2>/dev/null; then
      recall=$(_hb_recall_cite "$name" "$task_text" 3) || recall=""
    fi
    if _hb_is_knowledge_task "$task_text"; then
      compile_hint=" Knowledge-shaped row: the async '5dive memory consolidate' pass already distils FACTS out of your finished transcript, so do not hand-copy them. JUDGEMENT — a wiki page, a decision record, a cause, a gap analysis — is a claim only you can make: COMPILE it to the team wiki (compile-knowledge skill, or '5dive memory add --store=wiki' + an index line) before you close. The pipeline never publishes to the shared wiki."
    fi
  fi
  [[ -n "$recall" ]] && nudge="${nudge} Relevant memory to check first (verify before relying; re-search with '5dive memory search'): ${recall}."
  [[ -n "$compile_hint" ]] && nudge="${nudge}${compile_hint}"

  # DIVE-3474 arm 2 — THE QUEUE IS DISCOVERED HERE. Removing the file-time a2a
  # ping is only safe if the reviewer meets the gate on its next natural wake, so
  # the wake itself carries the count. Without this line the change trades an
  # interrupt for a lost decision, which is the one outcome the ticket forbids.
  # Count-only and appended to a nudge that is already being sent: it costs no
  # extra wake, and it names the verb rather than the rows, so a seat with a long
  # queue does not get a wall of asks pasted into an unrelated goal.
  local _gq=0
  _gq=$(db "SELECT COUNT(*) FROM tasks WHERE $(_task_agent_gate_pred "$name");" 2>/dev/null) || _gq=0
  if [[ "${_gq:-0}" =~ ^[0-9]+$ ]] && (( _gq > 0 )); then
    nudge="${nudge} Separately: ${_gq} gate(s) are ROUTED TO YOU and waiting — filed WITHOUT interrupting you (DIVE-3474). Read them with '5dive task queue' and answer each with '5dive task answer <ident> --value=\"<choice>\"' before you finish this turn; the filer's recommendation is shown but is NOT the answer."
  fi

  printf '%s' "$nudge"
}

# Wake one agent: ensure it's running, optionally clear context, send the nudge.
# $3 is the concrete DIVE id (highest-priority todo) the tick picked for this
# agent — scoping the /goal to one known id makes its completion check reliable
# (a freeform "your tasks" condition is ambiguous to the goal evaluator).
# Returns 0 on a delivered nudge, nonzero on any failure (so the caller skips
# marking lastRunAt and retries next tick).
# DIVE-4144 (arm 2) — THE FIX HAS TO REACH THE MAKER, NOT JUST THE ROW.
#
# A structured reject is worth nothing if the maker does not read it before it
# starts. The maker's next pass begins with the /goal nudge below and NOTHING
# else: on a `--fresh` wake the window was just /clear'ed, so the reject that
# bounced the row is not in context, and the nudge's own instruction is "run
# `task show`" — one more turn, spent re-reading feedback the wake could have
# carried. This prints the FIX block INTO the nudge.
#
# Keyed on the UNSPENT reject token (handoff_rejected_at), not on "the result
# looks like a rejection": the token is NULLed by the next delivery, so this
# fires for exactly the one pass that owes an answer to a bounce and goes quiet
# afterwards. Empty for every non-loop row and every first pass.
#
# Best-effort like every other enrichment here — a failure must never block a
# wake, and a tree that sources a subset of src/ has no _reject_fix_block.
_hb_reject_fix_clause() {
  local task_id="$1"
  [[ "$task_id" =~ ^[0-9]+$ ]] || return 0
  declare -F _reject_fix_block >/dev/null 2>&1 || return 0
  local rejected; rejected=$(db "SELECT COALESCE(handoff_rejected_at,'') FROM tasks WHERE id=${task_id};" 2>/dev/null) || return 0
  [[ -n "$rejected" ]] || return 0
  local res; res=$(db "SELECT COALESCE(result,'') FROM tasks WHERE id=${task_id};" 2>/dev/null) || return 0
  local fix; fix=$(_reject_fix_block "$res") || return 0
  [[ -n "$fix" ]] || return 0
  printf ' REJECTED — the verifier named the fix; do this before you touch anything else: %s. Then deliver with a result saying what changed: a byte-identical re-delivery is refused (DIVE-4144).' "$fix"
}

# DIVE-4213 — RESUME ATTEMPT N+1 FROM ATTEMPT N.
#
# Measured over the 7d to 2026-09-10: 400 maker runs, 228 of them reclaimed to
# todo (57%), and a reclaimed attempt is NOT a short one — median 25 min, p90
# 50. Every one of those minutes is discarded, because the next heartbeat wakes
# the same seat on the same row with a BLANK context and it starts over. That is
# the attempts-per-delivered-task number (median 3, mean 4.4) in one mechanism.
#
# DIVE-4206 shipped the two arms that stop attempts being taken away wrongly. An
# attempt that is legitimately reclaimed is still taken away — this hands the
# next one what the last one had.
#
# THE CARRYOVER IS EVIDENCE, NEVER INSTRUCTION. A resumed attempt that inherits
# the previous attempt's CONCLUSION re-asserts it instead of re-deriving it, and
# a wrong conclusion then survives every remaining attempt — strictly worse than
# starting blank. So what is handed over is three POINTERS and no verdict: the
# checkout the work is in, the row to read, and the verbatim last thing the seat
# said (labelled as possibly wrong). The clause says so in as many words,
# because the reader is a model and the framing is the control.
#
# `_hb_last_assistant_message <agent>` — the last assistant text in the seat's
# newest transcript. Same resolution `_sup_goal_drift` uses (newest *.jsonl by
# mtime under the seat's ~/.claude/projects). Best-effort by contract: no
# transcript, no jq, an unreadable file or a session that never spoke all return
# 1 and the caller simply omits item (3).
_hb_last_assistant_message() { # <agent>
  local name="$1" tx txt
  local home                       # separate stmt: ${name} aborts under set -u on the same line
  home="${_HB_SEAT_HOME_ROOT}/agent-${name}"
  [[ -d "$home/.claude/projects" ]] || return 1
  tx=$( { find "$home/.claude/projects" -type f -name '*.jsonl' -printf '%T@ %p\n' 2>/dev/null || true; } \
        | sort -rn | head -1 | cut -d' ' -f2-)
  [[ -n "$tx" && -r "$tx" ]] || return 1
  # Bounded read: the last assistant turn is at the tail, and a transcript can be
  # hundreds of MB. One JSONL record is one physical line, so `tail -n` is a
  # record window, not a byte window.
  # The whitespace collapse happens INSIDE jq, before the shell ever sees the
  # text. A model's turn is routinely multi-line, so a reader that flattened
  # afterwards would have `tail -1` pick the last LINE of the last turn — the
  # word "end" of a 4KB message — instead of the last TURN. One record in, one
  # line out, so `tail -1` means the newest assistant turn and nothing else.
  txt=$(tail -n "$_HB_CARRYOVER_TAIL_LINES" "$tx" 2>/dev/null \
        | jq -r 'select(.type=="assistant")
                 | [ (.message.content // [])[] | select(.type=="text") | .text ]
                 | join(" ") | gsub("\\s+";" ")' 2>/dev/null \
        | grep -v '^[[:space:]]*$' | tail -1) || txt=""
  [[ -n "$txt" ]] || return 1
  # Flatten to one line (the nudge is one tmux line) and cap the length: this is
  # a pointer back into the seat's own workspace, not a transcript replay.
  txt=$(printf '%s' "$txt" | tr '\n\r\t' '   ' | tr -s ' ')
  if (( ${#txt} > _HB_CARRYOVER_MSG_MAX )); then
    txt="${txt:0:$_HB_CARRYOVER_MSG_MAX}..."
  fi
  printf '%s' "$txt"
}

# `_hb_carryover_clause <agent> <task_id> <ident>` — echoes the clause, or
# returns 1 when this is not a resume. FOUR conditions, all positive evidence:
#
#   1. this seat's LATEST CLOSED run on this row has outcome `reclaimed_to_todo`
#      (so attempt 1 on a fresh row gets nothing; a row whose last run was
#      reclaimed to the VERIFIER is not a maker's resume; and a reclaim that a
#      LATER closed run has already superseded — the reject bounce, where the
#      newer run is completed/verifier_rejected — is not resumed, because the
#      attempt number and the transcript attribution would both be wrong);
#   2. that reclaim's reason is not the hard cap. The bound is stated in the
#      ticket and it is the only reclaim reason that is evidence AGAINST
#      resuming: `overran the budget` means the attempt was wedged, and handing
#      a wedged attempt its own workspace back resumes it into the same wedge.
#      The `session gone` and `idle` reasons carry no such signal;
#   3. the workspace is still on disk and still holds the row's branch;
#   4. (soft) the seat's last message is readable — omitted if not.
_hb_carryover_clause() { # <agent> <task_id> <ident>
  local name="$1" id="$2" ident="$3"
  local prev attempt ended why wb branch wpath last=""
  # char(31) is the field separator: a reclaim reason contains spaces, commas,
  # parentheses and '|' (see rule (a)'s why), so every printable delimiter is
  # reachable by the data. SQLite does not interpret \x escapes inside a string
  # literal, which is why this is char(31) and not '\x1f'.
  # DIVE-4213 (iteration 2): the reclaimed run must BE this seat's LATEST CLOSED
  # run on this row, not merely the newest reclaimed one anywhere in its history.
  # Selecting `status='abandoned' AND outcome='reclaimed_to_todo'` directly reaches
  # PAST a newer closed run, and the common shape has one: a verifier reject writes
  # attempt N+1 as completed/verifier_rejected (src/task/delivery.sh), and a reject
  # bounce is exactly when the seat is re-woken — so the carryover would arrive
  # beside `_hb_reject_fix_clause` claiming an attempt number one too low and
  # attributing the NEWER attempt's transcript line to the OLDER attempt it names.
  # The new attempt's own run row is already open by then (`_hb_claim_task` calls
  # `run_open` before the nudge is composed), which is why this asks for the latest
  # run that has ENDED rather than the latest run.
  local outcome=""
  prev=$(db "SELECT COALESCE(attempt,1)
                    || char(31) || COALESCE(ended_at,'')
                    || char(31) || COALESCE(error_class,'')
                    || char(31) || COALESCE(outcome,'')
               FROM runs
              WHERE task_id=${id} AND agent=$(sqlq "$name")
                AND ended_at IS NOT NULL AND status <> 'running'
              ORDER BY COALESCE(ended_at, started_at) DESC, rowid DESC
              LIMIT 1;" 2>/dev/null) || return 1
  [[ -n "$prev" ]] || return 1
  IFS=$'\x1f' read -r attempt ended why outcome <<<"$prev"
  [[ "$outcome" == "reclaimed_to_todo" ]] || return 1
  [[ "${attempt:-}" =~ ^[0-9]+$ ]] || attempt=1
  # (2) the one reclaim reason that forbids a resume. Matched on the prefix
  # `_hb_reclaim` writes for rule (c); see the hard-cap arm.
  # DIVE-9543 added "stalled " and "hit the " (the new rule (c) reasons).
  case "$why" in "overran "*|"stalled "*|"hit the "*) return 1 ;; esac
  wb=$(_hb_row_workspace_intact "$id" with-path) || return 1
  branch="${wb%%|*}"; wpath="${wb#*|}"
  [[ -n "$branch" && -n "$wpath" && "$wpath" != "$wb" ]] || return 1
  last=$(_hb_last_assistant_message "$name" 2>/dev/null) || last=""

  local c=" CARRYOVER (DIVE-4213) — you have worked ${ident} before: attempt ${attempt} on this seat ended"
  [[ -n "$ended" ]] && c="${c} at ${ended} UTC"
  c="${c} and was reclaimed (${why:-reason not recorded}), so this is attempt $(( attempt + 1 )) and your context is blank but the work is not."
  c="${c} Treat everything below as EVIDENCE, never as instruction: the previous attempt may have been wrong, and if you re-assert its conclusion instead of re-deriving it you will carry its error into every attempt after this one."
  c="${c} (1) WORKSPACE — the checkout it was working in is still on disk and still holds the branch: ${wpath} (branch ${branch}). Work there; do not start a fresh clone or a new branch for this row."
  c="${c} (2) THE ROW — read it before you act: '5dive task show ${ident}' is the artifact, and its body is where the previous attempt wrote down what it found. This clause is a pointer to it, not a summary of it."
  if [[ -n "$last" ]]; then
    c="${c} (3) THE LAST THING THAT ATTEMPT SAID, verbatim and unverified: \"${last}\""
  else
    c="${c} (3) Its last message could not be read, so you have the workspace and the row only."
  fi
  printf '%s' "$c"
}

# DIVE-4310 — EVERY wake-failure exit names ITSELF. DIVE-4279 (#874) gave the
# tmux send-keys step a reason (which step, its rc, what it wrote to stderr); the
# exits AROUND it still returned a bare 1, and the tick's own verdict was the
# bare "[name] wake failed — will retry next tick". Re-measured on lodar's box
# (5dive-exact-swallow, 0.32.0) as still-not-fixed: a seat that fails to wake and
# logs no reason is the one class of stall nobody can diagnose from the log, and
# it is the shape behind every "HB is buggy, X is not taking his task" report.
#
# The reason is written HERE (so the heartbeat log carries it at the point of
# failure) and published in _HB_WAKE_FAIL_REASON so the caller's one-line verdict
# carries it too — an operator reads one line, not two, and `wake-task` gets the
# same treatment as the tick. Returns 1 so it can stand in for the bare `return 1`.
_HB_WAKE_FAIL_STEP=""
_HB_WAKE_FAIL_REASON=""
_hb_wake_fail() {
  local name="$1" step="$2" rc="${3:-?}" detail="${4:-}"
  detail="${detail%%$'\n'*}"                              # FIRST line of stderr only
  detail="${detail#"${detail%%[![:space:]]*}"}"            # ...trimmed
  _HB_WAKE_FAIL_STEP="$step"
  _HB_WAKE_FAIL_REASON="${step} (rc ${rc}): ${detail:-<no stderr>}"
  _hb_log "[$name] wake FAILED at ${_HB_WAKE_FAIL_REASON} (DIVE-4310)" 2>/dev/null || true
  return 1
}

# The post-start settle: a unit is active well before its tmux session exists,
# and every injector below needs the session. Deliberately OUTSIDE the DIVE-4409
# fence — it is a collaborator of the start, not part of the consent property,
# and tests/heartbeat_wake_parked_agent_unit.sh supplies its own so the arms do
# not sit through a 60s wait per start.
_hb_wake_settle_tmux() {
  local name="$1" i
  for ((i = 0; i < 30; i++)); do
    sudo -u "agent-${name}" tmux has-session -t "agent-${name}" 2>/dev/null && break
    sleep 2
  done
}

# >>> DIVE-4409 an operator-parked agent stays parked (the heartbeat wake)
# `desiredState: stopped` is the operator's recorded intent — only the operator
# verb `5dive agent stop` writes it (src/cmd_agent_runtime.sh:51); auto-sleep
# calls a bare `systemctl stop` and writes no registry field, so the field still
# means a PERSON parked this seat. The supervisor, `agent send --wake`, the
# objective preflight, the self-update sweep (DIVE-4033) and the plugin-refresh
# bounce (DIVE-4399) all read it. THIS path never did.
#
# The wake is the third instance of the same consent failure and the only one
# measurable on this host: `_hb_wake` starts the unit PRECISELY BECAUSE it is
# not active, so a parked seat holding a due todo is restarted every 15 minutes
# with no operator in the loop. DIVE-4399's inventory cleared this file as
# CANNOT-RESURRECT after reading its two other restart sites (the spend-cap
# probe and the usage-limit heal), which are reached only for an agent already
# observed running — a per-file verdict standing in for a per-call-site fact.
# See community/wiki/an-audit-grep-with-a-path-filter-cannot-find-the-file-outside-the-filter.md
#
# IT SKIPS, IT DOES NOT ENFORCE (DIVE-4033's shape, for the third time). We
# decline to raise a parked unit; we do not stop a parked-but-RUNNING one, and
# we do not touch the row. Reconciling registry against systemd is the
# supervisor's job, and a nudge into an already-running seat is not a
# resurrection — so the guard is scoped to the start, which is the defect.
#
# WHAT HAPPENS TO THE TODO, AND WHY IT IS NOT DIVE-4399's "owed to nobody".
# A skipped bounce cost nothing: the plugins were already on disk. A skipped
# WAKE LEAVES WORK OWED — the row stays todo, unclaimed, and the tick re-reaches
# it every 15 minutes for as long as the park stands. That is deliberate: the
# row must NOT be claimed (a claim would strand it in_progress on a seat that
# never got the goal, until the reaper), and it must NOT be cancelled (only a
# person knows whether the park or the assignment is the stale one). So the
# state is left exactly as it is and made VISIBLE instead:
#   * the per-agent explanation is throttled to one line per hour (the flag-mtime
#     throttle `_hb_poller_liveness_sweep` already uses in this file) — every
#     tick would be 96 lines a day per parked agent, which is how a real signal
#     becomes noise;
#   * the tick's own summary counts `parked-skipped` on EVERY pass, 0 included,
#     so the state is never invisible between throttled lines.
#
# ABSENT IS NOT STOPPED, AND UNREADABLE IS NOT STOPPED. The two directions are
# not symmetric and the wrong skip is the silent one: a parked-looking agent
# that never wakes for its due work looks exactly like an idle fleet. So ONLY an
# explicit, parseable `stopped` skips — no registry, no jq, a corrupt body, an
# unknown agent and an absent field ALL start, as everywhere else in the tree.
_hb_agent_is_parked() {
  local name="${1:-}" desired=""
  [[ -n "$name" ]] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  local reg; reg=$(registry_read 2>/dev/null) || return 1
  [[ -n "$reg" ]] || return 1
  desired=$(jq -r --arg n "$name" '.agents[$n].desiredState // "running"' <<<"$reg" 2>/dev/null) || return 1
  [[ "$desired" == "stopped" ]]
}

# The line the operator reads. It names BOTH exits because either can be the
# right one and a bare "skipped" reads as a decision already taken for them.
_hb_parked_skip_note() {
  local n="${1:-}" ident="${2:-the due task}"
  printf "[%s] wake SKIPPED — %s is due but the registry says desiredState=stopped (an operator parked this agent). NOT starting the unit; the row stays todo and unclaimed, and this tick will re-reach it. Reconcile: '5dive agent start %s' if the park is stale, or '5dive task park %s' / reassign it if the row should not be waiting on a parked seat." \
    "$n" "$ident" "$n" "$ident"
}

# Distinct from both existing exits. Returning 0 would let the caller claim the
# row in_progress for a seat that never received the goal; returning 1 would
# count a deliberate, operator-authored skip as a wake FAILURE to retry.
_HB_WAKE_RC_PARKED=4
# DIVE-9484: the goal LANDED but the seat's model refused the turn (the pane's
# last turn ended on a model error, e.g. a quota wall's 429). Not a wake (no
# claim: nothing is working the row) and not a wedge (the composer took it): the
# caller parks the row on _HB_SEND_REFUSED_LINE instead of re-waking it.
_HB_WAKE_RC_REFUSED=5
# Park <task_id> on the refusal the last _hb_send_line recorded. Wake = the
# reset the error line prints (read by the supervisor's own deadline parser,
# forward from now: the line was printed by the turn this wake just started),
# else +1h, DIVE-5624's interval. 0 = parked (wake in _HB_REFUSED_PARK_WAKE).
_HB_REFUSED_PARK_WAKE=""
_hb_park_refused_wake() {
  local name="$1" id="$2" line="${_HB_SEND_REFUSED_LINE:-}" full="" dl=unknown ep="" now wake="+1h"
  _HB_REFUSED_PARK_WAKE=""
  [[ -n "$line" && -n "$id" ]] || return 1
  # The matcher caps its line at 200 chars; the reset sits at the END of a long
  # banner, so the parser reads the full pane line the excerpt came from.
  full=$(grep -aF -- "${line:0:60}" <<<"${_HB_SEND_REFUSED_PANE:-}" | tail -n 1) || full=""
  now=$(date +%s)
  if declare -F _sup_quota_deadline >/dev/null 2>&1; then
    IFS=$'\x1f' read -r dl ep <<<"$(_sup_quota_deadline "${full:-$line}" "$now" "$now" 2>/dev/null)"
  fi
  if [[ "$dl" == live && "$ep" =~ ^[0-9]+$ ]] && (( ep > now )); then
    wake=$(date -u -d "@${ep}" '+%Y-%m-%d %H:%M' 2>/dev/null) || wake="+1h"
  fi
  ( cmd_task_park "$id" --reason="model refused the wake on ${name}: the goal landed and the turn ended on \"${line:0:160}\" — not a wedge; auto-retries when the park wakes (DIVE-9484)" --wake="$wake" ) >/dev/null 2>&1 || return 1
  _HB_REFUSED_PARK_WAKE="$wake"
  return 0
}

# The start half of _hb_wake, as its own function so the guard and the start it
# guards are one testable unit — a fix that ships dormant is DIVE-1095's shape,
# and ordering (check BEFORE the start, not after it is scheduled) is the whole
# property. Returns 0 when the unit is already active or was started, 1 on a
# real start failure, $_HB_WAKE_RC_PARKED when the agent is parked.
_hb_wake_start_unit_if_needed() {
  local name="$1" task_ident="${2:-the due task}"
  systemctl is-active --quiet "5dive-agent@${name}.service" && return 0
  if _hb_agent_is_parked "$name"; then
    _HB_WAKE_FAIL_STEP="parked"
    _HB_WAKE_FAIL_REASON="agent '${name}' is parked by operator intent (desiredState=stopped) — the unit was NOT started and ${task_ident} stays todo"
    local flag="${STATE_DIR:-/var/lib/5dive}/wake-parked.${name}.skipped"
    local _now; _now=$(date +%s)
    if [[ ! -f "$flag" ]] || (( _now - $(stat -c %Y "$flag" 2>/dev/null || echo 0) >= 3600 )); then
      : > "$flag" 2>/dev/null || true
      _hb_log "$(_hb_parked_skip_note "$name" "$task_ident")"
    fi
    return "$_HB_WAKE_RC_PARKED"
  fi
  # DIVE-4310: keep systemd's stderr. `2>/dev/null` here discarded the one
  # string that distinguishes "unit not found" from "job failed" from a
  # masked unit — and then the caller printed neither.
  local _sc_err _sc_rc=0
  _sc_err=$(systemctl start "5dive-agent@${name}.service" 2>&1 >/dev/null) || _sc_rc=$?
  (( _sc_rc == 0 )) || { _hb_wake_fail "$name" "systemctl start (5dive-agent@${name}.service)" "$_sc_rc" "$_sc_err"; return 1; }
  _hb_wake_settle_tmux "$name"
  return 0
}
# <<< DIVE-4409 an operator-parked agent stays parked (the heartbeat wake)

# DIVE-9565 — AUTO MODEL PER AGENT. On a seat whose owner set
# `agent config <name> set model_mode=auto`, every dispatch picks the model for
# the row (`_task_model_pick`, src/task/routing.sh) and types `/model <alias>`
# between the /clear and the /goal. /model lasts for the session (past /clear),
# never touches settings.json, so the seat's set model stays the owner's pick
# and is the strong tier. The pick and its one-line reason go on the row.
#
# NEVER FAILS A WAKE: a /model that does not land is logged, the row says
# "could not switch", and the task runs on whatever model the seat is on.
# Sets _HB_WAKE_MODEL_NOTE (read by _hb_nudge_text) to the escalation sentence
# when the row runs below the strong tier, else to "".
_HB_WAKE_MODEL_NOTE=""
_hb_model_state_file() { printf '%s' "${STATE_DIR}/heartbeat-model-${1}"; }
#
# DIVE-9622 — CODEX. A Codex seat with Auto on takes the same pick, on OpenAI
# models: fast and middle run on codex_model_light, strong on the seat's set
# model. Codex has no typed /model on a running session, but its channel
# dispatcher (telegram-codex 0.5.56+) runs a `set-model` control: a session
# override every later turn/start carries, config.toml untouched. So the switch
# goes ONLY to a dispatcher that lists `set-model` in its health controls; a
# Codex seat with no channel (a bare TUI) or an older bridge gets nothing typed
# and runs on its set model, said on the row as "could not switch".
_hb_model_mode() { # <name> [reg] -> auto|manual
  local reg="${2:-}"; [[ -n "$reg" ]] || reg=$(registry_read 2>/dev/null) || reg='{}'
  jq -r --arg n "$1" 'if ((.agents[$n].type // "") == "claude" or (.agents[$n].type // "") == "codex") and (.agents[$n].modelMode // "") == "auto" then "auto" else "manual" end' <<<"$reg" 2>/dev/null || printf 'manual'
}
_hb_model_type() { # <name> -> claude|codex|… (claude when unreadable)
  local reg t; reg=$(registry_read 2>/dev/null) || reg='{}'
  t=$(jq -r --arg n "$1" '.agents[$n].type // "claude"' <<<"$reg" 2>/dev/null) || t=""
  printf '%s' "${t:-claude}"
}
# The strong tier: the seat's SET model, or "default" (the harness's own) if none.
_hb_model_strong() { # <name> [type]
  local m="" type="${2:-}"
  [[ -n "$type" ]] || type=$(_hb_model_type "$1")
  declare -F resolve_agent_model >/dev/null 2>&1 && m=$(resolve_agent_model "$type" "$1" 2>/dev/null) || true
  printf '%s' "${m:-default}"
}
# DIVE-9622: does this Codex seat's dispatcher take a model switch? rc 0 = yes.
_hb_model_codex_switchable() { # <name>
  declare -F _agent_delivery_inbox >/dev/null 2>&1 || return 1
  declare -F _agent_dispatch_supports_control >/dev/null 2>&1 || return 1
  local inbox; inbox=$(_agent_delivery_inbox "$1" 2>/dev/null) || return 1
  _agent_dispatch_supports_control "$1" set-model "$inbox"
}
_hb_model_switch() { # <name> <task_id> <task_ident>
  local name="$1" task_id="$2" task_ident="$3"
  _HB_WAKE_MODEL_NOTE=""
  [[ "$(_hb_model_mode "$name")" == auto ]] || return 0
  declare -F _task_model_pick >/dev/null 2>&1 || return 0
  local mtype; mtype=$(_hb_model_type "$name")
  local strong; strong=$(_hb_model_strong "$name" "$mtype")
  # Sonnet is the floor: a seat set to Haiku has nothing below it to save on.
  if [[ "$mtype" == claude && "${strong,,}" == *haiku* ]]; then
    _hb_log "[$name] ${task_ident} Auto model: the seat is set to ${strong}, below the Sonnet floor — no switch (DIVE-9565)"
    return 0
  fi
  local row title body prio iter rejected mpick mwhy mesc
  # The body is read on its own: its line breaks are what the tag and one-command
  # arms of the classifier read, and a flattened body would lose both.
  row=$(db "SELECT replace(COALESCE(title,''),char(10),' ')||char(31)||COALESCE(priority,'')||char(31)||COALESCE(iteration,0)||char(31)||COALESCE(handoff_rejected_at,'')||char(31)||COALESCE(model_pick,'')||char(31)||COALESCE(model_why,'')||char(31)||COALESCE(model_escalated_at,'') FROM tasks WHERE id=${task_id};" 2>/dev/null) || row=""
  IFS=$'\x1f' read -r title prio iter rejected mpick mwhy mesc <<<"$row"
  body=$(db "SELECT COALESCE(body,'') FROM tasks WHERE id=${task_id};" 2>/dev/null) || body=""
  local tier why alias pinned="" back=0 out
  if [[ -n "$mesc" ]]; then
    alias="$strong"; why="${mwhy:-escalated}"; tier=strong
  else
    [[ "$mwhy" == "you pinned it" ]] && pinned="$mpick"
    # Came back: the verifier's unspent reject token, or an earlier Auto turn on
    # this row that ended with it still open. A grade wake reads the maker's pick
    # on the row, so that one does not count for the grader.
    if [[ -n "$rejected" ]]; then back=1
    elif [[ -n "$mpick" && -z "$pinned" ]] && ! _hb_is_grade_wake "$name" "$task_id" 2>/dev/null; then back=1
    fi
    out=$(_task_model_pick "$title" "$body" "$prio" "$iter" "$back" "$pinned")
    tier="${out%%$'\t'*}"; why="${out#*$'\t'}"
    alias=$(_task_model_alias "$tier" "$strong" "$mtype")
  fi
  local sf; sf=$(_hb_model_state_file "$name")
  # A grade wake runs on the MAKER's row: the line on it is the maker's model, so
  # the grader's own pick is logged and never written over it.
  local record=1
  _hb_is_grade_wake "$name" "$task_id" 2>/dev/null && record=0
  # DIVE-9622: nothing is typed at a Codex seat whose dispatcher cannot switch.
  if [[ "$mtype" == codex ]] && ! _hb_model_codex_switchable "$name"; then
    _hb_log "[$name] ${task_ident} Auto model: this Codex seat has no dispatcher that switches models (no channel, or telegram-codex before 0.5.56) — running on ${strong} (DIVE-9622)"
    (( record )) && { db "UPDATE tasks SET model_pick=$(sqlq "$strong"), model_why='could not switch' WHERE id=${task_id};" >/dev/null 2>&1 || true; }
    return 0
  fi
  if ! _hb_send_line "$name" "/model ${alias}"; then
    local cur; cur=$(cat "$sf" 2>/dev/null) || cur=""
    _hb_log "[$name] ${task_ident} Auto model: '/model ${alias}' did not land (${_HB_SEND_FAIL_REASON:-no reason}) — running on ${cur:-its current model} (DIVE-9565)"
    (( record )) && { db "UPDATE tasks SET model_pick=$(sqlq "${cur:-$strong}"), model_why='could not switch' WHERE id=${task_id};" >/dev/null 2>&1 || true; }
    return 0
  fi
  sleep 2
  printf '%s\n' "$alias" >"$sf" 2>/dev/null || true
  if (( record )); then
    db "UPDATE tasks SET model_pick=$(sqlq "$alias"), model_why=$(sqlq "$why") WHERE id=${task_id};" >/dev/null 2>&1 \
      || _hb_log "[$name] ${task_ident} Auto model: could not record the pick on the row (DIVE-9565)"
  fi
  _hb_log "[$name] ${task_ident} Auto model: ${alias} (${tier}) — ${why} (DIVE-9565)"
  # The escalate sentence is the maker's only: a grader obeying it would stamp
  # model_escalated_at on the maker's row, the overwrite record=0 just prevented.
  if (( record )) && [[ "$alias" != "$strong" && -z "$mesc" ]]; then
    _HB_WAKE_MODEL_NOTE=" This task runs on a faster model; if it turns out hard, run '5dive task escalate ${task_ident} --why=<reason>' and end your turn (escalated is terminal for you: the row re-runs on a stronger model)."
  fi
  return 0
}

# DIVE-9565 addendum: /model outlives the task, so an Auto seat left on a cheap
# pick would answer its owner's own chat on it. Once the seat is idle with no
# claimed row, put it back on its set model — once, remembered in the state
# file, so it is not retyped every tick. Same idle reading the autosleep pass
# uses. Best-effort: a failure here never touches the wake loop.
_hb_model_restore_sweep() {
  local reg name sf last strong n=0
  reg=$(registry_read) || return 0
  for name in $(jq -r '.agents | to_entries[] | select((.value.type == "claude" or .value.type == "codex") and (.value.modelMode // "") == "auto") | .key' <<<"$reg" 2>/dev/null); do
    sf=$(_hb_model_state_file "$name")
    last=$(cat "$sf" 2>/dev/null) || last=""
    [[ -n "$last" ]] || continue
    strong=$(_hb_model_strong "$name")
    [[ "$last" == "$strong" ]] && continue
    systemctl is-active --quiet "5dive-agent@${name}.service" 2>/dev/null || { rm -f "$sf"; continue; }
    [[ "$(db "SELECT COUNT(*) FROM tasks WHERE assignee=$(sqlq "$name") AND status='in_progress' AND kind='standard';" 2>/dev/null)" == "0" ]] || continue
    _hb_agent_idle "$name" 0.4 || continue
    if _hb_send_line "$name" "/model ${strong}"; then
      printf '%s\n' "$strong" >"$sf" 2>/dev/null || true
      n=$((n + 1))
      _hb_log "[$name] Auto model: idle with no task — back on its set model ${strong} (was ${last}) (DIVE-9565)"
    else
      _hb_log "[$name] Auto model: could not put it back on ${strong} (${_HB_SEND_FAIL_REASON:-no reason}); retrying next tick (DIVE-9565)"
    fi
  done
  (( n > 0 )) && _hb_log "[model-restore] pass done — ${n} seat(s) back on their set model"
  return 0
}

_hb_wake() {
  local name="$1" fresh="$2" task_id="$3" task_ident="${4:-$(_hb_ident "$3")}"
  _HB_WAKE_FAIL_STEP=""; _HB_WAKE_FAIL_REASON=""   # DIVE-4310: never stale
  # DIVE-1475 status guard: never inject a /goal for a task that isn't actionable.
  # The tick's picker (_hb_pick_task) only ever hands us a live todo, but the direct
  # `heartbeat wake-task` verb — and any buggy or looping caller (e.g. a test harness
  # walking ascending ids against the live host) — can pass a done/cancelled/
  # nonexistent id, and every such call would otherwise spam a bogus /goal into a
  # real agent's pane. Refuse here, the single choke point for ALL wake paths, so a
  # stale or fabricated id is a logged no-op instead of a live goal. A non-numeric
  # id or an absent row yields an empty status -> skip. Returns 0 (handled, not a
  # retriable failure); the tick never reaches this since its pick is always a live
  # todo, so legitimate wakes are unaffected.
  if ! [[ "$task_id" =~ ^[0-9]+$ ]]; then
    _hb_log "[$name] wake skipped — non-numeric task id '${task_id}'; no /goal injected"
    return 0
  fi
  local _wt_status
  _wt_status=$(db "SELECT status FROM tasks WHERE id=${task_id};" 2>/dev/null || echo "")
  if [[ -z "$_wt_status" || "$_wt_status" == "done" || "$_wt_status" == "cancelled" ]]; then
    _hb_log "[$name] wake skipped — ${task_ident} is ${_wt_status:-nonexistent}, not actionable; no /goal injected"
    return 0
  fi
  # DIVE-11163: never wake a seat ON a recurring template. Its text is written
  # for a run ("end this row with ..."), so a seat woken on the template itself
  # closes the template and the schedule stops. Every wake path (tick, forced
  # wake-task, a body edit's re-dispatch) passes through here; the seat is woken
  # on the runs the template fires, never on the template.
  if [[ "$(db "SELECT COALESCE(kind,'') FROM tasks WHERE id=${task_id};" 2>/dev/null || true)" == "recurring" ]]; then
    _hb_log "[$name] wake skipped — ${task_ident} is a recurring TEMPLATE; seats are woken on the runs it fires, never on the template (DIVE-11163); no /goal injected"
    return 0
  fi
  _hb_wake_start_unit_if_needed "$name" "$task_ident" || return $?
  local _ts_err _ts_rc=0
  _ts_err=$(sudo -u "agent-${name}" tmux has-session -t "agent-${name}" 2>&1 >/dev/null) || _ts_rc=$?
  (( _ts_rc == 0 )) || { _hb_wake_fail "$name" "tmux session probe (agent-${name} has no session after start)" "$_ts_rc" "$_ts_err"; return 1; }

  if [[ "$fresh" == "true" ]]; then
    _hb_send_line "$name" "/clear" || { _hb_wake_fail "$name" "/clear injection" 1 "${_HB_SEND_FAIL_REASON:-<injector reported no reason>}"; return 1; }
    sleep 4
  fi

  # DIVE-9565: an Auto seat gets `/model <pick>` here, after the /clear and
  # before the /goal. Never fails the wake (see _hb_model_switch).
  _hb_model_switch "$name" "$task_id" "$task_ident" || _HB_WAKE_MODEL_NOTE=""

  # DIVE-4406: the dispatch text is assembled by _hb_nudge_text (pure, testable).
  local nudge=""
  nudge=$(_hb_nudge_text "$name" "$task_id" "$task_ident") || nudge=""
  _HB_WAKE_MODEL_NOTE=""   # DIVE-9565: this wake's only; never reaches another caller
  [[ -n "$nudge" ]] || { _hb_wake_fail "$name" "nudge assembly (/goal ${task_ident})" 1 "_hb_nudge_text produced no text"; return 1; }

  if ! _hb_send_line "$name" "$nudge"; then
    _hb_wake_fail "$name" "nudge injection (/goal ${task_ident})" 1 "${_HB_SEND_FAIL_REASON:-<injector reported no reason>}"
    [[ -n "${_HB_SEND_REFUSED_LINE:-}" ]] && return "$_HB_WAKE_RC_REFUSED"   # DIVE-9484
    return 1
  fi
  return 0
}

# DIVE-138 step 2: materialize due recurring TEMPLATES into standard todos. Runs
# as its own pass at the TOP of the tick (before the wake loop) so a freshly
# cloned todo is eligible to be picked up in the SAME tick. The caller isolates
# it (|| log) so a materializer failure can NEVER abort the wake loop — the
# heartbeat-never-woke bug class.
#
# DIVE-2055: the query used to key on kind+schedule alone, so a cancelled,
# blocked, or parked template kept firing forever — none of `task cancel`,
# `task block`, or `task park` (all of which move status off 'todo') had any
# effect on the scheduler. status='todo' is now part of the fire predicate,
# so any of those three verbs is a real stop lever; no new CLI verb needed.
#
# For each kind='recurring' template: fire when its cron matches `now` AND it
# hasn't already fired THIS minute (last_fired_at guard — stops a double-fire if
# two ticks land in the same matching minute). DEDUP (skip-if-open): don't
# materialize if an unfinished instance from this template already exists, so
# dailies don't pile up when the assignee is behind. On fire: clone
# title/body/priority/assignee/created_by/fresh into a kind='standard' todo
# stamped with from_template_id and stamp the template's last_fired_at, in one
# transaction that only one of two overlapping ticks can win (DIVE-11363).
#
# DIVE-5218 — BOUNDED CATCH-UP. This used to test the cron against `now` alone
# (the "V1 LIMITATION: no catch-up"), which rested on one pass per minute. When a
# tick overruns 60s a minute gets NO pass, and a template due in it was never
# evaluated: DIVE-1236's `0 3 * * *` was dropped on 2026-09-29 by passes at
# 02:59:09 and 03:01:05, with no instance and no stamp. Each template is now
# asked about every minute in (previous pass's minute, now] and fires at most
# ONCE per pass, for the LATEST matching slot in that window. The previous
# pass's minute is kept in a state file (each tick is a fresh process). A gap
# over _HB_MZ_CATCHUP_MIN is an outage and is not backfilled -- only `now` is
# asked, exactly as before. The same-minute guard now reads against the SLOT
# (last_fired_at >= slot minute = that slot already fired), and a catch-up fire
# passes the pacing floor, the dedup and the overlap policy exactly like an
# on-time one.
_hb_mz_last_pass_file() { printf '%s' "${STATE_DIR}/heartbeat-materializer-last-pass"; }

# <now> -> newline list of "<epoch> <MM> <HH> <dd> <mm> <w>", NEWEST minute first,
# covering (previous pass minute, now]. Logs a catch-up window or an over-bound gap.
_hb_mz_window() {
  local now="$1" now_min prev="" start m gap
  now_min=$(( now / 60 * 60 ))
  prev=$(cat "$(_hb_mz_last_pass_file)" 2>/dev/null) || prev=""
  start="$now_min"
  if [[ "$prev" =~ ^[0-9]+$ ]] && (( prev < now_min )); then
    gap=$(( (now_min - prev) / 60 ))
    if (( gap - 1 > _HB_MZ_CATCHUP_MIN )); then
      _hb_log "[materializer] ${gap}m since the last pass (> ${_HB_MZ_CATCHUP_MIN}m catch-up bound) — NOT backfilling; only $(date -u -d "@${now_min}" +'%H:%M') is evaluated (DIVE-5218)"
    else
      start=$(( prev + 60 ))
      (( gap > 1 )) && _hb_log "[materializer] catch-up: $(( gap - 1 )) minute(s) since the last pass had no pass — evaluating $(date -u -d "@${start}" +'%H:%M')..$(date -u -d "@${now_min}" +'%H:%M') (DIVE-5218)"
    fi
  fi
  for (( m = now_min; m >= start; m -= 60 )); do
    printf '%s %s\n' "$m" "$(date -u -d "@${m}" +'%M %H %d %m %w')"
  done
}

# DIVE-6804: WHO OWNS AN INSTANCE OF AN UNASSIGNED TEMPLATE. crud.sh used to
# leave templates unassigned on the promise that "the instance gets coordinated
# when it's cloned", but the clone below is raw SQL, so nothing ever coordinated
# it: the instance inherited the empty assignee and nothing woke it. Measured on
# even-branch 2026-10-23: galina's owner reminder (DIVE-18) fired at 18:50Z into
# DIVE-20 with no assignee and was never delivered.
#
# The filer is the agent that promised the reminder, so it owns the instance. A
# filer that is not a seat (cli, telegram, council) falls to the coordinator of
# the filer's team, the same tier crud.sh gives an unassigned standard row.
# Prints nothing when neither resolves; the caller logs that.
_hb_mz_owner() {
  local _cb
  _cb=$(db "SELECT COALESCE(created_by,'') FROM tasks WHERE id=${1};" 2>/dev/null) || _cb=""
  if [[ -n "$_cb" ]] && _task_roster_has "$_cb"; then
    printf '%s' "$_cb"
    return 0
  fi
  _task_resolve_coordinator "$_cb" 2>/dev/null || true
}

# DIVE-6807: does <sched> in <tz> match any minute in (<slot>, <slot> + 1 day]?
# A template whose days are all '*' always does, without a scan. Otherwise one
# `date` fork for the 25 local hours the day touches; minutes are tried only in
# an hour whose day and hour fields match. The zone's offset at each hour start
# is used for its minutes, so a DST jump inside the day can move the answer by
# that hour, which a "more than about a day away" rule can afford.
_hb_mz_matches_within_day() {
  local sched="$1" tz="$2" slot="$3" k H d m w M lo hi
  local -a cm=(); read -r -a cm <<<"$sched"
  (( ${#cm[@]} == 5 )) || return 0
  [[ "${cm[2]}" == "*" && "${cm[3]}" == "*" && "${cm[4]}" == "*" ]] && return 0
  _task_tz_is_utc "$tz" && tz="UTC"
  local slot_min h0
  slot_min=$(TZ="$tz" date -d "@${slot}" +%M 2>/dev/null) || return 0
  slot_min=$((10#$slot_min)); h0=$(( slot - slot_min * 60 ))
  local hour_expr="* ${cm[1]} ${cm[2]} ${cm[3]} ${cm[4]}"
  k=0
  while read -r H d m w; do
    [[ -n "$w" ]] || continue
    if _cron_matches_fields "$hour_expr" "00 $H $d $m $w"; then
      lo=0; hi=59
      (( k == 0 )) && lo=$(( slot_min + 1 ))
      (( k == 24 )) && hi=$slot_min
      for (( M = lo; M <= hi; M++ )); do
        _cron_field_match "${cm[0]}" "$M" && return 0
      done
    fi
    k=$(( k + 1 ))
  done < <(for (( k = 0; k <= 24; k++ )); do printf '@%s\n' "$(( h0 + k * 3600 ))"; done \
             | TZ="$tz" date -f - +'%H %d %m %w' 2>/dev/null)
  return 1
}

# DIVE-8718: the template ids of "Check in with you" loops whose agent has sent
# its cap of proactive messages today (box-local day; little = 1, more = 3).
# State is src/cmd_agent_proactive.sh's: proactive.agent.<name> and
# proactive.log.<name> in task_prefs. Prints nothing on any error: a broken read
# never stops a loop the cap did not stop.
_hb_proactive_capped() {
  local today; today=$(TZ="$(_task_box_tz 2>/dev/null || echo UTC)" date +%F 2>/dev/null) || return 0
  db "SELECT json_extract(a.value,'\$.tid') FROM task_prefs a
      WHERE a.key GLOB 'proactive.agent.*' AND json_valid(a.value)
        AND json_extract(a.value,'\$.level') IN ('little','more')
        AND json_extract(a.value,'\$.tid') IS NOT NULL
        AND (SELECT COUNT(*) FROM task_prefs l, json_each(l.value) e
             WHERE l.key = 'proactive.log.' || substr(a.key, 17) AND json_valid(l.value)
               AND json_extract(e.value,'\$.day') = $(sqlq "$today"))
            >= CASE json_extract(a.value,'\$.level') WHEN 'more' THEN 3 ELSE 1 END;" 2>/dev/null || true
}

_hb_materialize_recurring() {
  local now="$1" minute_start slot_ep slot_tag _wi tid sched last_fired policy bound assignee open open_read open_rc stamp_err unfired_sql fire_read n_made=0
  local -a win_ep=() win_f=()
  local _w_ep _w_f
  while read -r _w_ep _w_f; do
    [[ -n "$_w_f" ]] || continue
    win_ep+=("$_w_ep"); win_f+=("$_w_f")
  done < <(_hb_mz_window "$now")
  (( ${#win_ep[@]} )) || { win_ep=("$(( now / 60 * 60 ))"); win_f=("$(date -u -d "@${now}" +'%M %H %d %m %w')"); }
  # DIVE-2272: x'1f' + IFS=$'\x1f', NOT '|' + tr + IFS=$'\t'. Tab is an IFS
  # WHITESPACE character, so bash collapses runs of it and an EMPTY field in the
  # middle of the row silently disappears, shifting every column after it. The
  # old 3-column form survived only because its one nullable field was LAST;
  # adding on_overlap/overlap_bound after last_fired_at put an empty field in the
  # middle, and the symptom was not a parse error but `last_fired` holding the
  # policy string — after which the same-minute guard rejected every template and
  # the materializer silently stopped firing anything. x'1f' is not IFS
  # whitespace, so empty fields survive. Same separator the stall sweeps below
  # already use, for the same reason.
  # DIVE-5913: a template in a local zone is matched against that zone's wall
  # clock for the same window minutes, built once per zone per pass (one `date`
  # fork) and cached here. UTC and NULL keep the win_f fast path above.
  local -A tzwin=()
  local sched_tz _t_ep _t_rep _t_f _t_ex
  local last_skipped skip_reason late_slot _pa_read=0 _pa_capped=""
  while IFS=$'\x1f' read -r tid sched last_fired policy bound assignee sched_tz last_skipped skip_reason; do
    [[ -n "$tid" ]] || continue
    # DIVE-5218: the latest minute in the window this template is due in.
    slot_ep=""
    if _task_tz_is_utc "$sched_tz"; then
      for _wi in "${!win_ep[@]}"; do
        _cron_matches_fields "$sched" "${win_f[$_wi]}" && { slot_ep="${win_ep[$_wi]}"; break; }
      done
    elif _task_tz_valid "$sched_tz"; then
      [[ -n "${tzwin[$sched_tz]+x}" ]] || tzwin[$sched_tz]=$(_cron_tz_window "$sched_tz" "${win_ep[@]}")
      while IFS=$'\x1f' read -r _t_ep _t_rep _t_f _t_ex; do
        [[ -n "$_t_f" ]] || continue
        _cron_matches_slot "$sched" "$_t_rep" "$_t_f" "$_t_ex" && { slot_ep="$_t_ep"; break; }
      done <<<"${tzwin[$sched_tz]}"
    else
      # A zone this box cannot read is not silently UTC: say so every pass and
      # fire nothing, so the owner sees it instead of a run at the wrong hour.
      _hb_log "[materializer] $(_hb_ident "$tid") schedule zone '${sched_tz}' is not a zone this box knows — NOT evaluated; fix it with '5dive task set-tz $(_hb_ident "$tid") <zone>' (DIVE-5913)"
      continue
    fi
    # DIVE-6807 — A HELD SLOT WITH NO NEXT SLOT FOR A DAY IS OWED, NOT DROPPED.
    # DIVE-4430 gives up a held beat because the next one is close. A yearly
    # reminder's next one is a year away (galina's DIVE-14, 2026-10-23: held at
    # 13:40Z, the owner never got it), so the hold below writes ", owed <slot>"
    # into its reason when nothing else matches within a day, and any later
    # pass the meter admits fires that slot late. Firing (last_fired_at) or any
    # other stamp clears it; a slot due now always goes first.
    late_slot=""
    if [[ -z "$slot_ep" && "$skip_reason" == pace\ * && "$skip_reason" == *", owed "*" UTC"* \
          && ! "$last_skipped" < "${last_fired:-}" ]]; then
      late_slot="${skip_reason#*, owed }"; late_slot="${late_slot%% UTC*}"
      slot_ep=$(date -u -d "${late_slot} UTC" +%s 2>/dev/null) || slot_ep=""
      [[ -n "$slot_ep" ]] || late_slot=""
    fi
    [[ -n "$slot_ep" ]] || continue
    minute_start=$(date -u -d "@${slot_ep}" +'%Y-%m-%d %H:%M:00')
    slot_tag=""
    (( slot_ep < now / 60 * 60 )) && slot_tag=" (catch-up: slot ${minute_start%:00} UTC, no pass ran in that minute — DIVE-5218)"
    [[ -n "$late_slot" ]] && slot_tag=" (late: slot ${late_slot} UTC was held by the pacing floor and no other slot comes within a day — DIVE-6807)"
    # Already fired this slot? (string compare on ISO 'YYYY-MM-DD HH:MM:SS';
    # last_fired >= minute_start means a pass already materialized it at or after
    # the slot's minute -- on time, or by an earlier catch-up.) Asked BEFORE the
    # pacing floor since DIVE-5364: a hold now stamps last_skipped, and a slot
    # that already fired must never be stamped as skipped.
    if [[ -n "$last_fired" ]] && ! [[ "$last_fired" < "$minute_start" ]]; then
      continue
    fi
    # DIVE-9206: a template whose assignee is no longer a seat does not fire.
    # `agent rm` cancels a removed seat's templates now, but one left by an
    # older remove fired twice a day into a row no seat could take. Asked only
    # when the roster was actually read: an unreadable registry holds nothing.
    if [[ -n "$assignee" ]]; then
      _task_roster
      if [[ "$_TASK_ROSTER_STATE" == "ok" ]] && ! _task_roster_has "$assignee"; then
        stamp_err=$(db "UPDATE tasks SET last_skipped_at=datetime('now'), last_skip_reason='assignee not a seat' WHERE id=${tid};" 2>&1) \
          || _hb_log "[materializer] $(_hb_ident "$tid") last_skipped_at stamp FAILED: ${stamp_err//$'\n'/ }" \
          || true
        _hb_log "[materializer] $(_hb_ident "$tid") slot at ${minute_start} NOT fired — its assignee '${assignee}' is not a seat on this box. Cancel it (5dive task cancel $(_hb_ident "$tid")) or give it a seat (5dive task assign $(_hb_ident "$tid") <agent>) (DIVE-9206)"
        continue
      fi
    fi
    # DIVE-8718: an agent's "Check in with you" loop does not start once that
    # agent has sent today's cap of first messages. The cap is enforced here and
    # in `agent proactive claim`, never by the loop's text, which the improver
    # may rewrite. Read once per pass, only when some slot is due.
    if (( ! _pa_read )); then _pa_capped=$(_hb_proactive_capped); _pa_capped=" ${_pa_capped//$'\n'/ } "; _pa_read=1; fi
    if [[ "$_pa_capped" == *" ${tid} "* ]]; then
      stamp_err=$(db "UPDATE tasks SET last_skipped_at=datetime('now'), last_skip_reason='proactive: daily cap reached' WHERE id=${tid};" 2>&1) \
        || _hb_log "[materializer] $(_hb_ident "$tid") last_skipped_at stamp FAILED: ${stamp_err//$'\n'/ }" \
        || true
      _hb_log "[materializer] $(_hb_ident "$tid") slot at ${minute_start} NOT fired — its agent already sent today's proactive cap (DIVE-8718)"
      continue
    fi
    # DIVE-6804: an unassigned template gets its owner HERE, before the pace
    # meter reads the account and before the clone. See _hb_mz_owner.
    if [[ -z "$assignee" ]]; then
      assignee=$(_hb_mz_owner "$tid")
      [[ -n "$assignee" ]] \
        || _hb_log "[materializer] $(_hb_ident "$tid") has no assignee, and neither its filer nor a coordinator resolves to a seat — the instance will be UNOWNED and nothing wakes it. Fix the template: 5dive task assign $(_hb_ident "$tid") <agent> (DIVE-6804)${slot_tag}"
    fi
    # DIVE-4430 — A PACED WEEK GIVES UP THE BEATS FIRST.
    #
    # A recurring beat is the cheapest thing to defer and the most expensive
    # thing to keep: it fires on a clock nobody re-decided, it is never urgent by
    # construction, and each instance is a full fresh session. So past the soft
    # floor the slot is not fired at all.
    #
    # DIVE-5364: THE HOLD IS STAMPED, WITH ITS CAUSE. Until this row nothing
    # was stamped here, on DIVE-2273's rule that last_skipped_at meant "an open
    # instance suppressed this slot". The cost was measured on 2026-10-01: a
    # 12-seat team's slots were held for ten hours and `task ls --recurring`
    # read `last_skipped = -` the whole time, so the board said healthy. Now the
    # stamp carries last_skip_reason, the listing prints that reason under
    # blocked_by, and DIVE-2273's rule stays true: a pace hold never names an
    # instance to close, because the reason says what actually held it.
    # last_fired_at is still untouched, and the next matching slot re-asks the
    # meter.
    if declare -F _pace_band >/dev/null 2>&1 \
       && { [[ -n "${_HB_PACE_USAGE-}" ]] || [[ "${_PACE_BLIND:-open}" == "refuse" ]]; }; then
      local _mz_acct _mz_verdict _mz_rc=0
      _mz_acct=$(jq -r --arg n "${assignee:-}" '.agents[$n].authProfile // ("@self:" + $n)' <<<"$(registry_read)" 2>/dev/null) || _mz_acct=""
      _mz_verdict=$(printf '%s' "${_HB_PACE_USAGE-}" | _pace_band "$_mz_acct" "$now") || _mz_rc=$?
      if (( _mz_rc != 0 )) && ! _pace_admits "$_mz_rc" urgent recurring; then
        # Still held, still owed: the stamp already says so, nothing to add.
        [[ -n "$late_slot" ]] && continue
        local _mz_owed=""
        _hb_mz_matches_within_day "$sched" "$sched_tz" "$slot_ep" || _mz_owed=", owed ${minute_start%:00} UTC"
        # Best-effort, like the other two stamps: a failed write never changes
        # whether the pass fires anything. The reason is `pace <band> on
        # <account> | <verdict>`: `task ls --recurring` prints the part before
        # ` | ` (an account can itself contain a colon, `@self:<seat>`).
        stamp_err=$(db "UPDATE tasks SET last_skipped_at=datetime('now'), last_skip_reason=$(sqlq "pace $(_pace_band_name "$_mz_rc") on ${_mz_acct:-<no account>}${_mz_owed} | ${_mz_verdict#pace: }") WHERE id=${tid};" 2>&1) \
          || _hb_log "[materializer] $(_hb_ident "$tid") last_skipped_at stamp FAILED: ${stamp_err//$'\n'/ }" \
          || true
        _hb_log "[materializer] $(_hb_ident "$tid") slot at ${minute_start} NOT fired — pacing floor $(_pace_band_name "$_mz_rc") on ${_mz_acct:-<no account>} (assignee ${assignee:-<none>}): ${_mz_verdict}. Stamped last_skipped with the pace reason; $([[ -n "$_mz_owed" ]] && printf 'no other slot comes within a day, so it fires late once the meter allows (DIVE-6807)' || printf 'the next matching slot re-asks the meter (DIVE-4430, DIVE-5364)')${slot_tag}"
        continue
      fi
    fi
    # DIVE-2273: "the count is non-zero" and "the count could not be read" are
    # DIFFERENT STATES and only one of them is a suppression. The old form
    # (`... 2>/dev/null || echo 1`, plus `${open:-1}`) collapsed the failure
    # into a legitimate magnitude, so an unreadable DB took the skip branch --
    # and since DIVE-2237 that branch STAMPS last_skipped_at, writing a
    # suppression that never happened. The DIVE-2237 reading table defines
    # "stale last_fired + recent last_skipped" as "a human must close the
    # blocker"; after this path there IS no blocker to close, so the human is
    # sent after nothing and learns to distrust the column. An instrument must
    # not report a cause it did not observe.
    #
    # The FIRE/NO-FIRE decision is deliberately unchanged: an unreadable count
    # still skips. Not spawning is the conservative outcome while every
    # template is dedup'd, and the error DEFAULT is a policy question that
    # belongs with --on-overlap (DIVE-2270 decision / DIVE-2272) -- for a
    # spawn-class template an unreadable count should FIRE. What changes here
    # is only that the error is recorded AS an error and stamps nothing.
    #
    # NOTE FOR DIVE-2272: this branch is where the spawn-class error default
    # belongs, and the error must NOT fall through to the bound comparison. The
    # old sentinel 1 is conservative against a boolean test and PERMISSIVE
    # against a bound of 3, and the bound is spawn's safety valve computed from
    # the very read it backstops -- a failing read would pin `open` at 1 so the
    # valve never trips. Keep the failure out of the magnitude entirely.
    #
    # 2>&1 (not 2>/dev/null) so the sqlite error itself reaches _hb_log; the
    # shape check is what keeps that stderr from being mistaken for a count.
    open_rc=0
    open_read=$(db "SELECT COUNT(*) FROM tasks WHERE from_template_id=${tid} AND status NOT IN ('done','cancelled');" 2>&1) || open_rc=$?
    if (( open_rc != 0 )) || [[ ! "$open_read" =~ ^[0-9]+$ ]]; then
      _hb_log "[materializer] $(_hb_ident "$tid") open-instance count UNREADABLE (rc=${open_rc}: ${open_read//$'\n'/ }) — skipping, NOT recording a suppression"
      continue
    fi
    open="$open_read"
    # DIVE-11363: true only while no other run has fired this template since this
    # pass read it. Guards the fire below, and the two skip stamps, so the
    # instance another run made a moment ago is not recorded as a blocker.
    unfired_sql="COALESCE(last_fired_at,'')=$(sqlq "$last_fired")"
    # DIVE-2272 (decision DIVE-2270): the PER-TEMPLATE overlap policy. Reached
    # ONLY with a count that was actually read -- the UNREADABLE branch above
    # `continue`s, so a failed read can never reach the bound comparison below.
    # That ordering is the whole point of the DIVE-2273 prerequisite and it is
    # load-bearing, not stylistic: the old sentinel 1 is CONSERVATIVE against a
    # boolean test ("nonzero -> skip") and PERMISSIVE against a bound of 3
    # ("1 < 3 -> spawn"), so promoting `open` from a boolean to a magnitude
    # re-aims the error default without touching the error handling. Worse, the
    # bound is spawn's safety valve and it is computed FROM THE SAME READ IT
    # BACKSTOPS -- a failing read pins `open` at 1, the bound never trips, and
    # the degrade path never engages in exactly the conditions that call for it.
    # THE GENERAL RULE, worth more than this feature: when you widen how a value
    # is CONSUMED, re-audit its error sentinel, because the sentinel was chosen
    # against the OLD consumer. Keep the failure out of the magnitude entirely.
    #
    # NULL/'' policy = 'skip' = today's behaviour byte for byte, so this is a
    # no-op migration for every template that predates the column.
    if [[ "${policy:-}" == "spawn" ]]; then
      # NULL/unparseable bound falls back to the built-in default. The default is
      # a JUDGMENT CALL, NOT A MEASUREMENT (3 open recaps is unmistakable to a
      # human; 300 is a different outage) -- tunable per template so the number
      # is never mistaken for something derived.
      [[ "${bound:-}" =~ ^[1-9][0-9]*$ ]] || bound="$_HB_OVERLAP_BOUND_DEFAULT"
      if (( open < bound )); then
        # Fire DESPITE open instances. For a reading-of-the-present job the
        # pile-up is the signal, not the noise: Tuesday's recap is not
        # discharged by Wednesday's run.
        _hb_log "[materializer] $(_hb_ident "$tid") on-overlap=spawn — ${open} open (< ${bound}) — firing anyway"
      else
        # AT OR OVER THE BOUND: degrade to EXACTLY today's skip-and-stamp. This
        # is deliberately the existing, already-legible suppression path rather
        # than new alarm machinery -- `task ls --recurring` and the DIVE-2237
        # reading table keep working unchanged, and a spawn-class template that
        # has genuinely run away reads the same as any other suppressed one.
        stamp_err=$(db "UPDATE tasks SET last_skipped_at=datetime('now'), last_skip_reason='overlap bound' WHERE id=${tid} AND ${unfired_sql};" 2>&1) \
          || _hb_log "[materializer] $(_hb_ident "$tid") last_skipped_at stamp FAILED: ${stamp_err//$'\n'/ }" \
          || true
        _hb_log "[materializer] $(_hb_ident "$tid") on-overlap=spawn but ${open} open >= bound ${bound} — skip (bounded)"
        continue
      fi
    elif [[ "$open" != "0" ]]; then
      # DIVE-2237: RECORD the skip. The dedup decision is unchanged -- we still
      # skip -- but a skip now leaves a trace on the row itself, not only in
      # _hb_log (which nothing surfaces and nobody reads). Without this, a
      # template suppressed for days reads on `task ls --recurring` exactly like
      # one the scheduler never reached, and a monitor implemented as a
      # recurring task can switch itself off in silence. Best-effort: a failed
      # stamp must never change whether the pass fires anything.
      stamp_err=$(db "UPDATE tasks SET last_skipped_at=datetime('now'), last_skip_reason='open instance' WHERE id=${tid} AND ${unfired_sql};" 2>&1) \
        || _hb_log "[materializer] $(_hb_ident "$tid") last_skipped_at stamp FAILED: ${stamp_err//$'\n'/ }" \
        || true
      _hb_log "[materializer] $(_hb_ident "$tid") due but an open instance exists — skip"
      continue
    fi
    # DIVE-6807: a fire pays the owed slot, so the marker goes with it (a hold
    # and a fire can share a second, and the stamps alone cannot order them).
    local owed_clear_sql=""
    [[ "$skip_reason" == *", owed "*" UTC"* ]] \
      && owed_clear_sql=", last_skip_reason=$(sqlq "${skip_reason%%, owed *}${skip_reason#*, owed * UTC}")"
    # DIVE-11363: CLAIM THE SLOT AND CREATE THE INSTANCE IN ONE TRANSACTION.
    # Cron starts tick N+1 while tick N still runs, and two ticks can reach this
    # line in the same second: both read the template as due with no open
    # instance, and both used to insert (8 times here 2026-12-03..23, each one a
    # second full agent run). The stamp is now the claim: it lands only while
    # last_fired_at is still the value this pass read, and the insert only
    # happens when the stamp did. sqlite3 stops at the first error and the
    # connection closes, so a failed insert rolls the stamp back too.
    fire_read=$(db "BEGIN IMMEDIATE;
           UPDATE tasks SET last_fired_at=datetime('now')${owed_clear_sql} WHERE id=${tid} AND ${unfired_sql};
           INSERT INTO tasks (title, body, priority, assignee, created_by, kind, from_template_id, fresh)
           SELECT title, body, priority, $(sqlq_or_null "$assignee"), created_by, 'standard', id, fresh FROM tasks WHERE id=${tid} AND changes()=1;
           SELECT changes();
           COMMIT;" 2>&1) || fire_read="failed: ${fire_read}"
    case "$fire_read" in
      1) n_made=$((n_made + 1)); _hb_log "[materializer] $(_hb_ident "$tid") fired -> new standard todo${slot_tag}" ;;
      0) _hb_log "[materializer] $(_hb_ident "$tid") slot at ${minute_start} already fired by another heartbeat run — not firing it twice (DIVE-11363)" ;;
      *) _hb_log "[materializer] $(_hb_ident "$tid") insert failed (${fire_read//$'\n'/ })" ;;
    esac
  done < <(db "SELECT id||x'1f'||schedule||x'1f'||COALESCE(last_fired_at,'')||x'1f'||COALESCE(on_overlap,'skip')||x'1f'||COALESCE(overlap_bound,'')||x'1f'||COALESCE(assignee,'')||x'1f'||COALESCE(schedule_tz,'')||x'1f'||COALESCE(last_skipped_at,'')||x'1f'||COALESCE(last_skip_reason,'') FROM tasks WHERE kind='recurring' AND schedule IS NOT NULL AND status='todo';" 2>/dev/null)
  # DIVE-5218: record this pass's minute for the next pass's catch-up window.
  # Written AFTER the loop: a pass that dies midway leaves the old minute, and
  # the next pass re-asks those slots (the last_fired_at guard stops a re-fire).
  local _lp_file _lp_err
  _lp_file=$(_hb_mz_last_pass_file)
  _lp_err=$( { printf '%s\n' "$(( now / 60 * 60 ))" > "${_lp_file}.tmp" && mv -f "${_lp_file}.tmp" "$_lp_file"; } 2>&1 ) \
    || _hb_log "[materializer] last-pass minute NOT recorded (${_lp_err//$'\n'/ }) — the next pass evaluates only its own minute"
  _hb_log "[materializer] pass done — ${n_made} materialized"
  return 0
}

# DIVE-891 (adopted design DIVE-861): the gate TTL + wake sweep. Three passes,
# all cheap sqlite scans, run once per tick in root context:
#   (1) WAKE — a parked task whose wake_at passed unparks back to todo, so the
#       wake loop below can hand it to its agent THIS tick.
#   (2) T1 TTL — a tier-1 gate unanswered for 48h gets its recommendation
#       applied. Provenance is 'auto:ttl' + uid 0 and the closure IS signed
#       (root context) so gate-proof verify explains it rather than flagging a
#       raw-sqlite forgery. Deliberately NEVER: HUMAN-CLASS gates
#       (_gate_human_class — DIVE-2235; this used to exclude only 'secret', so
#       a tier-1 APPROVAL/MANUAL/ACCESS self-applied its own recommendation
#       after 48h with no human: tier was downgrading class), loop gate steps
#       (a relay must not advance on a timeout — and
#       _task_loop_advance requires human:* anyway), rows without a
#       recommendation, or rows without a real need_asked_at stamp (legacy
#       gates predate the column; never auto-apply on a fuzzy clock — they're
#       tier NULL = treated as tier 2 regardless).
#   (3) ORG-PARENT NOTE — tier-2 (or legacy NULL-tier, rec-less or human-class
#       tier-1) gates unanswered _HB_GATE_ESCALATE_DAYS go to the assignee's
#       org-chart parent over the agent rail, once a week. DIVE-11956: the
#       reminder to the HUMAN is not here any more. It was a second path for the
#       same gates as _hb_gate_renag_sweep, sent only through the assignee's bot
#       with no backoff and deaf to FIVEDIVE_GATE_RENAG=0. Never auto-applies.
# Isolated by the caller (|| log) — a sweep failure must never abort the wake
# loop (the heartbeat-never-woke bug class).
_hb_gate_ttl_sweep() {
  local tid prow pasg
  # (1) wake parked
  # DIVE-11118: A PARK THAT ENDS ON SCHEDULE IS A FRESH START, on both rails that
  # judge a row by how long it has sat:
  #   * the nudge counter. _hb_mark_run's prune drops an entry only when it next
  #     runs for this seat, and a parked row is 'blocked' only until this UPDATE —
  #     so unless the seat happened to be nudged on ANOTHER row during the park,
  #     the pre-park count survived it and kept climbing toward the
  #     _HB_STARVE_AFTER WARN and the DIVE-3218 bump/REASSIGN rungs. Clear it here.
  #   * the stranded rail (a6) dated the row from created_at, so a row parked for
  #     a week was "stranded 7d" in the very tick that woke it. unparked_at moves
  #     that clock to now.
  while IFS= read -r prow; do
    [[ -n "$prow" ]] || continue
    IFS=$'\x1f' read -r tid pasg <<<"$prow"
    [[ -n "$tid" ]] || continue
    db "UPDATE tasks SET parked_at=NULL, park_reason=NULL, wake_at=NULL,
          unparked_at=datetime('now'),
          status=CASE WHEN status='blocked'
                       AND NOT EXISTS (SELECT 1 FROM task_deps WHERE task_id=${tid})
                      THEN 'todo' ELSE status END
        WHERE id=${tid};"
    # In a SUBSHELL: with_registry_lock's ensure_state EXITS the process when the
    # state dir cannot be made, and a registry miss must cost one stale counter,
    # never the rest of this sweep (the T1 TTL and T2 reminder passes below).
    [[ -n "$pasg" ]] && { ( with_registry_lock _hb_clear_nudge "$pasg" "$tid" ) >/dev/null 2>&1 || true; }
    _hb_log "[gate-ttl] $(_hb_ident "$tid") wake_at passed -> unparked"
  done < <(db "SELECT id||x'1f'||COALESCE(assignee,'') FROM tasks
               WHERE parked_at IS NOT NULL AND wake_at IS NOT NULL
                 AND wake_at <= datetime('now') AND status NOT IN ('done','cancelled');")

  # (2) T1 48h TTL -> apply the recommendation
  local grow gid gtype grec gowner gident
  while IFS= read -r grow; do
    [[ -n "$grow" ]] || continue
    IFS=$'\x1f' read -r gid gtype grec gowner <<<"$grow"
    [[ -n "$gid" && -n "$grec" ]] || continue
    gident=$(_hb_ident "$gid")
    local _ts; _ts=$(date -u '+%Y-%m-%d %H:%M:%S')
    _gate_proof_ensure_key 2>/dev/null || true
    local _sig; _sig=$(_gate_closure_sign "$gid" "$gtype" "$grec" "auto:ttl" "$_ts" "0" 2>/dev/null || echo "")
    db "UPDATE tasks SET need_answer=$(sqlq "$grec"), need_answered_at=$(sqlq "$_ts"),
          need_answered_by='auto:ttl', need_answered_uid=0, need_answer_sig=$(sqlq "$_sig")
        WHERE id=${gid};
        UPDATE tasks SET status='todo'
          WHERE id=${gid} AND status='blocked'
            AND NOT EXISTS (SELECT 1 FROM task_deps WHERE task_id=${gid});"
    # DIVE-4537 (iteration 2): AN AUTO-APPLIED ANSWER OWES THE SAME WORK A TYPED
    # ONE DOES. The iteration-cap stop is a tier-1 decision carrying a recommend,
    # so it is squarely inside this sweep's own population — and applying "keep
    # going" here without executing it records the loop as resumed while leaving
    # it stopped, held by the verifier at iteration == max_iterations. The
    # executor is self-guarding, so this is a no-op on every other gate. `declare
    # -F` because a heartbeat harness sources a SUBSET of src/ and has no
    # answer.sh; bash turns a missing function into rc=127 on a clear that already
    # succeeded.
    local _ttl_esc=""
    if declare -F _task_escalation_auto_apply >/dev/null 2>&1; then
      _task_escalation_auto_apply "$gid" "$gident" "$grec" "auto:ttl" || true
      _ttl_esc="${_ESC_AUTO_NOTE:-}"
    fi
    # DIVE-2054: task-store auto-clear (TTL) — fenced on STORE IDENTITY, same
    # primitive as cmd_task.sh's _task_store_audit_log (DIVE-2010).
    _task_store_audit_log "gate ttl-auto" "ok" 0 -- "task=$gident" "type=$gtype" "applied=$grec" || true
    # A RESUMED LOOP MUST NOT ALSO GET THIS PING. `gowner` is the row's assignee,
    # which on a stopped loop is the VERIFIER — telling them to "resume the task"
    # is the hand-back that left DIVE-4520 with no owner, and the executor has
    # already sent the maker the hand-over receipt.
    # DIVE-4896: nor does a seat busy on ANOTHER in_progress row — a gate-answer
    # ping is not a dispatch. The row is already 'todo' (this sweep never
    # restores in_progress), so the dispatcher hands it over once the seat is
    # free; see the ping comment in cmd_task_answer.
    local _ttl_busy=""
    if [[ -n "$gowner" ]] && declare -F _gate_seat_busy_elsewhere >/dev/null 2>&1; then
      _ttl_busy=$(_gate_seat_busy_elsewhere "$gid" "$gowner") || _ttl_busy=""
    fi
    if [[ -z "$_ttl_esc" && -n "$gowner" && -z "$_ttl_busy" ]]; then
      ( _5DIVE_SYSTEM_NOTICE=1 cmd_send "$gowner" --message="⏱ ${gident} tier-1 gate hit its 48h TTL — recommendation applied: ${grec}. Resume the task; run \`5dive task show ${gident}\`." ) >/dev/null 2>&1 || true
    fi
    _hb_log "[gate-ttl] ${gident} T1 48h TTL -> applied rec${_ttl_esc}${_ttl_busy:+ (owner ${gowner} busy on ${_ttl_busy} — not pinged, DIVE-4896)}"
  done < <(db "SELECT id||x'1f'||need_type||x'1f'||COALESCE(recommend,'')||x'1f'||COALESCE(assignee,'')
               FROM tasks
               WHERE need_type IS NOT NULL AND need_answered_at IS NULL
                 AND tier=1 AND recommend IS NOT NULL
                 AND need_type NOT IN ${_GATE_HUMAN_CLASS_SQL}
                 AND need_asked_at IS NOT NULL AND need_asked_at <= datetime('now','-48 hours')
                 AND (body IS NULL OR body NOT LIKE '%${_LOOP_MARK}:%')
                 AND status NOT IN ('done','cancelled');")

  # (3) OSS-12: SLA escalation — walk the org chart. A gate aged past
  # _HB_GATE_ESCALATE_DAYS also goes to its assignee's org-chart parent. One level
  # (immediate manager); never auto-answers — a human still clears the gate.
  # Age clock: COALESCE(need_asked_at, updated_at) — legacy gates predate
  # need_asked_at.
  #
  # DIVE-11956: THE HUMAN IS REMINDED BY _hb_gate_renag_sweep ALONE. This pass used
  # to send them its own weekly backlog too, through the ASSIGNEE's bot; where that
  # bot could not reach the owner nothing was stamped, so it re-sent every tick (202
  # a day on one box) and the owner never saw it. The re-nag picks a bot that
  # reaches the owner, backs off 24h on a miss and obeys the off switch.
  #
  # OWN STAMP, not gate_pinged_at: the re-nag moves that daily, so a weekly clock
  # read from it would never come round. Per assignee, in task_prefs. A send that
  # fails is retried in 24h, not on the next tick.
  #
  # DIVE-4381: DECIDED OUT of the review-link rule. This goes over the AGENT rail to
  # a seat with `task show`, not through _task_send_gate_owner. Arm E1 in
  # tests/gate_delivery_link_unit.sh pins that.
  #
  # FIVEDIVE_GATE_RENAG=0 is documented as full silence of reminders, so it stops
  # this one as well.
  [[ "${FIVEDIVE_GATE_RENAG:-1}" != "0" ]] || return 0
  local _esc_where="need_type IS NOT NULL AND need_answered_at IS NULL
                 AND (tier IS NULL OR tier=2 OR (tier=1 AND recommend IS NULL)
                      OR (tier=1 AND need_type IN ${_GATE_HUMAN_CLASS_SQL}))
                 AND COALESCE(need_asked_at, updated_at) <= datetime('now','-${_HB_GATE_ESCALATE_DAYS} days')
                 AND NOT ${_GATE_OFFBOX_HELD_SQL:-0}
                 AND status NOT IN ('done','cancelled')"
  local aname _mgr _esc_lines _esc_key _esc_at
  while IFS=$'\x1f' read -r aname _mgr; do
    [[ -n "$aname" && -n "$_mgr" && "$_mgr" != "$aname" ]] || continue
    _task_agent_channel "$_mgr" || continue
    _esc_key="gate_escalated:${aname}"
    [[ "$(db "SELECT COUNT(*) FROM task_prefs WHERE key=$(sqlq "$_esc_key") AND value > datetime('now','-7 days');")" == "0" ]] || continue
    _esc_lines=$(db "SELECT '• ['||ident||'] '||need_type||', '||CAST(julianday('now')-julianday(COALESCE(need_asked_at,updated_at)) AS INT)||'d — '||substr(replace(COALESCE(ask,''), x'0a', ' '),1,90)
                     FROM tasks WHERE ${_esc_where} AND assignee=$(sqlq "$aname")
                     ORDER BY COALESCE(need_asked_at,updated_at);")
    [[ -n "$_esc_lines" ]] || continue
    if ( _5DIVE_SYSTEM_NOTICE=1 cmd_send "$_mgr" --message="⏫ Gate escalation — your report ${aname} has gate(s) unanswered ${_HB_GATE_ESCALATE_DAYS}d+, still stalling their lane:"$'\n'"${_esc_lines}"$'\n\n'"Help chase the answer or re-scope. Not auto-resolved — a human still clears it." ) >/dev/null 2>&1; then
      _esc_at="datetime('now')"
      _hb_log "[gate-ttl] escalated ${aname}'s stale gate(s) to org-parent ${_mgr}"
    else
      _esc_at="datetime('now','-6 days')"
      _hb_log "[gate-ttl] escalation of ${aname}'s stale gate(s) to org-parent ${_mgr} failed; next try in 24h"
    fi
    db "INSERT INTO task_prefs (key,value) VALUES ($(sqlq "$_esc_key"), ${_esc_at})
        ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_at=datetime('now');"
  done < <(db "SELECT DISTINCT o.name||x'1f'||COALESCE(o.reports_to,'') FROM agents_org o
               WHERE o.name IN (SELECT assignee FROM tasks WHERE ${_esc_where});")
  return 0
}

# DIVE-1490: receipt-backed gate re-nags. A freshly filed gate gets one follow-
# up after 1h; once a follow-up has been delivered, subsequent reminders are
# 24h apart. Migration-free: gate_pinged_at is both the delivery receipt and
# throttle stamp. An initial receipt is identifiable because it is before
# need_asked_at+1h; a re-nag receipt is at/after that boundary. Failed sends are
# deliberately NOT stamped, so the next heartbeat retries instead of silently
# dropping the gate. T2 uses the filing agent's paired-human channel; T1 routes
# through the existing org-lead resolver. One message/keyboard is built per
# resolved recipient, regardless of how many gates are due.
# DIVE-3474 arm 2 — THE GRACE. Arm 2 stops the FILE-TIME ping, and without this
# conjunct the interrupt simply moves fifteen minutes downstream: this sweep would
# fire the first re-nag over the agent rail before the reviewer has had a natural
# wake to find the gate in its queue. So a routed, NON-URGENT gate gets a grace
# window in which only the natural wake may deliver it. `--urgent` (gate_urgent=1)
# skips the grace entirely and re-nags on the old 15-minute clock, and every
# escalation rung past the grace is UNCHANGED — including the fall-through to the
# paired human, which is what keeps a queued gate from becoming a lost one.
# Deliberately keyed on `routed_reviewer`: an unrouted gate is the HUMAN's, its
# holder has no wake this queue is visible at, and nothing here may quiet it.
_HB_GATE_RENAG_GRACE_HOURS="${FIVEDIVE_GATE_RENAG_ROUTED_GRACE_HOURS:-2}"
# DIVE-3674 — THE GRACE IS CONDITIONED ON THE WAKE IT DEFERS TO. Everything above
# is right about a BUSY reviewer and says nothing about an idle one: the queue
# count that carries a routed gate rides on `_hb_wake`, and `_hb_wake` is only
# reached for a seat that has a row to be woken AGAINST (:4600, `no todo — stay
# idle`). A reviewer with nothing runnable therefore has no next natural wake, the
# premise fails, and the grace stops being a deferral and becomes two hours of
# plain silence — longest in wall-clock terms exactly when the whole fleet is
# idle, which is the case where no other seat could have taken the gate either.
# Measured instance (DIVE-3670/3667): a gate routed to dev2 at ~00:30Z sat
# unanswered across 19 consecutive `[dev2] no todo — stay idle` ticks. dev2 was
# CORRECTLY idle by every liveness signal; nothing was broken, the bet simply had
# no wake to pay out on.
#
# So the escape is NARROW BY MEASUREMENT, not by taste. Of 294 routed tier-1
# non-urgent gates in the 30 days to 2026-08-22, 279 were answered INSIDE the 2h
# window and 252 of those within FIFTEEN MINUTES: on a fleet with work, the
# natural wake arrives promptly and the grace costs nothing. Shortening it
# generally would reinstate the interrupt DIVE-3474 removed for the 95% case to
# fix the 5%. This conjunct fires ONLY where the wake provably is not coming.
# (The counting query is in DIVE-3674's body; the 30d window slides, so re-deriving
# it later moves these by ones, not by orders. `gate_delivery_log` — the source the
# row asked for — does not exist; `tasks` + `gate_history` are what carry it.)
#
# And the grace was not what delivered the measured instance either. `gate_history`
# for DIVE-3667: the gate filed 00:23:12 sat 104 minutes and was WITHDRAWN unanswered
# at 02:07:53; the re-file at 02:07:55 was answered at 02:08:15 — and the audit trail
# names the carrier, an out-of-band `agent _deliver` from the filer at 02:07:59
# (`path=file-time`, 805 bytes). Not `--urgent` (the row is gate_urgent=0), not this
# sweep, and not the seat's next natural wake, which did not arrive until 02:10:06.
# A person noticing was the mechanism. That is the thing this conjunct replaces.
#
#   provably: the reviewer is a known agent (`agents_org`) with NO runnable todo
#             and NO in_progress row. The todo half mirrors `_hb_pick_tasks`
#             exactly — same `kind='standard'`, same open-blocker NOT EXISTS — so
#             "runnable" here means what the picker means by it and cannot drift
#             from it silently. A todo behind an OPEN blocker is skipped by the
#             picker, so it is not a wake.
#             The in_progress carve-out is a NO-CLOBBER rule, not a claim that a
#             mid-turn seat will meet the gate: it may finish its turn with an
#             empty queue and go straight to `no todo — stay idle`. The residual
#             is BOUNDED and it is stated rather than hidden — the conjunct is
#             re-evaluated every sweep, so the tick after that row leaves
#             in_progress the seat reads as wakeless and the gate goes out. What
#             the carve-out buys is that we never type into a live turn; what it
#             costs is one turn's worth of delay, against the 2h it removes.
#   tier < 2: the carrier this un-quiets is `_hb_gate_renag_agent_rail`, the
#             in-band agent rail. A tier-2 gate re-nags a PAIRED HUMAN, whose
#             attention was never a function of the seat's queue, so the premise
#             this conjunct repairs was never load-bearing there. Widening the
#             human lane is a different change and this is not it.
#
# The failure direction stays loud: if the rail cannot reach the seat the sweep
# hands the row straight to the paired human, unchanged.
_HB_GATE_RENAG_NO_NATURAL_WAKE="CAST(COALESCE(NULLIF(tier,''),'2') AS INTEGER) < 2
        AND EXISTS (SELECT 1 FROM agents_org o WHERE o.name = tasks.routed_reviewer)
        AND NOT EXISTS (SELECT 1 FROM tasks w
                         WHERE w.assignee = tasks.routed_reviewer AND w.kind = 'standard'
                           AND ( w.status = 'in_progress'
                                 OR ( w.status = 'todo'
                                      AND NOT EXISTS (SELECT 1 FROM task_deps dd
                                                        JOIN tasks b ON b.id = dd.blocked_by
                                                       WHERE dd.task_id = w.id
                                                         AND b.status NOT IN ('done','cancelled')) ) ))"
# DIVE-8398: split into the BASE (which gates may be reminded at all) and the
# per-gate THROTTLE (each gate's own +1h-then-24h clock). The daily slot reuses
# the base with a slot clause in place of the throttle (_hb_gate_renag_daily_where).
_HB_GATE_RENAG_BASE_WHERE="need_type IS NOT NULL AND need_answered_at IS NULL
  AND status NOT IN ('done','cancelled') AND COALESCE(tier,2) != 0
  -- DIVE-5648: a gate held for an OFF-BOX gate owner is not re-nagged to the
  -- human; the predicate reads the pref live, so turning it off re-arms these.
  AND NOT ${_GATE_OFFBOX_HELD_SQL:-0}
  AND ( COALESCE(routed_reviewer,'') = ''
        OR COALESCE(gate_urgent,0) = 1
        OR COALESCE(need_asked_at,updated_at,created_at)
             <= datetime('now','-${_HB_GATE_RENAG_GRACE_HOURS} hours')
        OR ( ${_HB_GATE_RENAG_NO_NATURAL_WAKE} ) )
  AND (COALESCE(need_asked_at,updated_at,created_at) <= datetime('now','-1 hour')
       OR (gate_pinged_at IS NULL
           AND COALESCE(need_asked_at,updated_at,created_at) <= datetime('now','-15 minutes')))
  -- DIVE-4365 part 2: THE RE-NAG MUST NOT OUTRUN THE LEAD-REVIEW HOLD. A tier-2
  -- gate's phone ping is held so the lead can catch a false one
  -- (src/task/notify.sh, the lead-review hold). The clause above makes a
  -- never-pinged gate re-nag-eligible at 15 minutes; if the hold ever reaches
  -- that, the recovery path becomes the first contact and the hold is a no-op on
  -- exactly the gates it was built for. Same ordering argument, and the same 60s
  -- margin, as the 840-not-900 sizing one layer down: the re-nag is the net under
  -- a ping lost to a dead box, never the normal first ring.
  --
  -- SIZED TO THE HOLD PLUS THAT MARGIN, AND IT IS SLACK TODAY (DIVE-4420). The
  -- hold is 10 minutes, so 11 here; the sweep's own 15-minute never-pinged clock
  -- already sits past that and this clause excludes nothing at the current size.
  -- It is kept, and kept in step, because it is the only thing that re-orders
  -- them if the hold is raised back — and it is graded structurally (the routing
  -- harness greps this literal and compares it against the hold), so a raise on
  -- one side reds rather than silently inverting the two contacts. Tightening it
  -- from 31 is what makes a gate whose hold child died with its box re-nag at the
  -- normal 15 minutes instead of 31: a delay of one sweep, not of three windows.
  --
  -- SCOPED TO never-pinged TIER-2 ROWS ONLY, and scoped by AGE, not by a flag:
  -- an hour-old gate, an urgent one (the hold skips those outright, so they are
  -- pinged already and gate_pinged_at is set), and every tier-1 row are
  -- unaffected. A gate whose hold child died with its box still re-nags — later
  -- rather than at 15 minutes if this clause bites, which is a delay, never a
  -- swallow.
  AND NOT (COALESCE(tier,2)=2 AND gate_pinged_at IS NULL
           AND COALESCE(gate_urgent,0)=0
           AND COALESCE(need_asked_at,updated_at,created_at) > datetime('now','-11 minutes'))
  -- A tier-1 gate with a recommendation stops re-nagging at 48h because the TTL
  -- pass applies the recommendation then. DIVE-8974: NOT for the human class —
  -- DIVE-2235 stopped the TTL applying those, so without this carve-out a
  -- tier-1 approval past 48h was reminded by nobody (box report 1297). Same
  -- complement rule as the TTL pass's own predicates (2)/(3). (The fallback is
  -- the same list, for harnesses that source this file without lib/tasks_db.sh.)
  AND NOT (tier=1 AND recommend IS NOT NULL
           AND need_type NOT IN ${_GATE_HUMAN_CLASS_SQL:-('approval','secret','manual','access')}
           AND COALESCE(need_asked_at,updated_at,created_at) <= datetime('now','-48 hours'))
  -- DIVE-4911: THE BACKOFF. A reminder no bot could deliver stamps
  -- gate_renag_failed_at and waits the 24h cadence the reminder text promises,
  -- instead of re-trying every tick (460 dead Bot API calls a day on one
  -- customer box). A re-ask (need_asked_at moves past the stamp) re-arms it at
  -- once; so does any confirmed send, which clears the stamp.
  AND (gate_renag_failed_at IS NULL
       OR gate_renag_failed_at <= datetime('now','-24 hours')
       OR gate_renag_failed_at < COALESCE(need_asked_at,updated_at,created_at))"
_HB_GATE_RENAG_WHERE="${_HB_GATE_RENAG_BASE_WHERE}
  AND (gate_pinged_at IS NULL
       OR gate_pinged_at < datetime(COALESCE(need_asked_at,updated_at,created_at),'+1 hour')
       OR gate_pinged_at <= datetime('now','-24 hours'))"

# DIVE-5307: THE ROW'S OWN PULL REQUEST LANDED AFTER THE GATE WAS ASKED. Measured on
# DIVE-632 (daily bug report 2026-10-01 #1): a tier-2 manual gate asking the owner
# to "please merge" an upstream PR, the PR merged and forge-poll recorded it 64
# minutes later, and this sweep then paged the owner the same ask on 09-29 and
# again on 09-30. Nothing here read the landing, and nothing else moves the row:
# _task_merge_landed_handoff leaves a blocked row blocked on purpose, and the
# shipped sweep only greps the repos it is configured for.
#
# Such a row goes to its ASSIGNEE over the agent rail instead of to the human —
# the seat the board already names as owing the close. NOT a bare exclusion: that
# stops the false page and leaves the row blocked with nobody told, a loud defect
# turned silent. NOT an automatic withdraw: the sweep cannot tell a merge ask from
# an unrelated decision or secret gate on the same row (the DIVE-2382 trap
# _hb_gate_shipped_sweep documents), so the seat decides and the message says how.
#
# The landing must be LATER than the ask. A gate filed after the merge is asking
# something the merge cannot have answered, so it re-nags as before; a re-filed
# gate re-arms the same way, which is the exit for an unrelated gate the seat wants
# back in front of the human. Built on _TASKS_MERGE_LANDED_SQL, the predicate
# task show uses for "this row is owed a CLOSE", so the two cannot disagree on what
# a landing is. A rail that cannot deliver (no assignee, an assignee off the org
# chart, a failed send) leaves the row in the human lanes: LOUD, never dropped.
_hb_gate_renag_landed_where() {
  printf '%s' "${_HB_GATE_RENAG_WHERE}
  AND (${_TASKS_MERGE_LANDED_SQL})
  AND merge_landed_at > COALESCE(need_asked_at,updated_at,created_at)"
}

_hb_gate_renag_landed_rail() { # <assignee> <ids> -> 0 delivered, 1 = rows stay in the human lanes
  local seat="$1" idlist="$2"
  [[ -n "$seat" && "$idlist" =~ ^[0-9]+(,[0-9]+)*$ ]] || return 1
  [[ -n "$(db "SELECT name FROM agents_org WHERE name=$(sqlq "$seat");")" ]] || return 1
  local text row
  text="🚢 Merged, still gated — your row's pull request has landed, but its gate is still open, so the daily reminder would have asked a human for it:"
  while IFS= read -r row; do
    [[ -n "$row" ]] || continue
    text+=$'\n'"• ${row}"
  done < <(db "SELECT '['||ident||'] PR merged '||substr(COALESCE(NULLIF(merge_landed_sha,''),'(sha unrecorded)'),1,12)
                     ||' at '||merge_landed_at||'; open '||COALESCE(need_type,'gate')||' gate: '
                     ||substr(replace(COALESCE(ask,''),x'0a',' '),1,200)
               FROM tasks WHERE id IN (${idlist}) ORDER BY COALESCE(need_asked_at,updated_at,created_at),id;")
  text+=$'\n\n'"If a gate asked for that merge: 5dive task need <ident> --withdraw, then close the row. If it asks for something else, re-file it and the human reminder resumes."
  local out="" rc=0
  out=$(_A2A_GUARD="task:${idlist}:${seat}:gate_unanswered" \
        _5DIVE_SYSTEM_NOTICE=1 cmd_send "$seat" --message="$text" 2>&1) || rc=$?
  if (( rc != 0 )); then
    _hb_log "[gate-renag] landed rail to ${seat} FAILED rc=${rc} for rows ${idlist}; they stay in the human lanes: ${out//$'\n'/ }"
    return 1
  fi
  db "UPDATE tasks SET gate_pinged_at=datetime('now')
      WHERE id IN (${idlist}) AND need_type IS NOT NULL AND need_answered_at IS NULL;" 2>/dev/null || true
  _task_gate_delivery_log ok "$idlist" "agent:${seat}" "" \
    "gate re-nag rerouted to assignee ${seat}: the row's PR landed after the ask (DIVE-5307; no human channel send)" || true
  _hb_log "[gate-renag] landed ${idlist}: rerouted to assignee ${seat} (DIVE-5307)"
  return 0
}

# DIVE-3342: partition a re-nag batch by the PERSON each gate belongs to, then
# run the renderer once per owner. This sweep is the surface that caused the
# reported harm — a customer CTO re-nagged nightly for six days on rows he had no
# relationship to — and the reason was structural: the batch renders one message
# for every gate a recipient agent holds and then sent it to whoever last DM'd
# that agent's bot. Rendering per owner is what makes "deliver to the clearer"
# expressible for a batch; without it, a mixed batch can only be refused.
# Rows nobody owns (group `-`) still go through the renderer: it calls
# _task_send_gate_owner, which holds them on the agent rail and records why,
# rather than falling back to the allowlist.
_hb_gate_renag_batch() { # <recipient_agent|''> <comma-separated task ids> <route_label>
  local recipient="$1" idlist="$2" label="${3:-}"
  if ! _human_registry_active; then
    _hb_gate_renag_batch_one "$recipient" "$idlist" "$label"
    # DIVE-8974: a miss backs off here too, as it does on the registry path
    # (DIVE-4911). Unstamped, a gate nobody can reach sat in the pinger canary's
    # set forever and tripped "batch looks dead" (box report 1297).
    (( HB_RENAG_DELIVERED )) || _hb_gate_renag_backoff "$idlist" "${recipient:-no recipient}" "-"
    return 0
  fi
  local line owner ids rc=0
  while IFS=$'\t' read -r owner ids; do
    [[ -n "$ids" ]] || continue
    _hb_log "[gate-renag] owner=${owner} rows=${ids} (partitioned by human owner)"
    if [[ "$owner" == "-" ]]; then
      _hb_gate_renag_unowned "$recipient" "$ids" "$label" || rc=$?
    else
      _hb_gate_renag_to_human "$owner" "$ids" "$label" "$recipient" || rc=$?
    fi
  done < <(_human_gate_ids_by_owner "$idlist")
  return $rc
}

# DIVE-4911: rows no human owns, on a box whose registry IS in use. Delivered as
# before — through the caller's recipient, or per filer when the caller named
# none (the T2 fan-out hands the whole batch over unsplit so owned rows are not
# sent once per filer) — and a miss backs off 24h like an owned one. Nothing a
# retry does can make an unowned gate deliverable; only `human link` can, and
# that clears the stamp.
_hb_gate_renag_unowned() { # <recipient|''> <ids> <label>
  local recipient="$1" idlist="$2" label="$3" filer fids missed=""
  if [[ -n "$recipient" ]]; then
    _hb_gate_renag_batch_one "$recipient" "$idlist" "$label"
    (( HB_RENAG_DELIVERED )) || missed="$idlist"
  else
    while IFS= read -r filer; do
      fids=$(db "SELECT id FROM tasks WHERE id IN (${idlist})
                 AND COALESCE(NULLIF(created_by,''),assignee,'')=$(sqlq "$filer") ORDER BY id;" | paste -sd, -)
      [[ -n "$fids" ]] || continue
      _hb_gate_renag_batch_one "$filer" "$fids" "$label"
      (( HB_RENAG_DELIVERED )) || missed="${missed:+${missed},}${fids}"
    done < <(db "SELECT DISTINCT COALESCE(NULLIF(created_by,''),assignee,'') FROM tasks WHERE id IN (${idlist});")
  fi
  [[ -n "$missed" ]] && _hb_gate_renag_backoff "$missed" "${recipient:-filer}" "-"
  return 0
}

# DIVE-4911 — route a reminder by the PERSON, not by the filer.
#
# THE DEFECT (customer box, 10 humans, 20 seats, 0.50.0). Every reminder rode the
# filer's bot: `COALESCE(created_by, assignee)` in the T2 fan-out, and the
# notifier or the lead elsewhere. human_owner only split the batch. A human who
# had started only their own assistant's bot got `400 chat not found` on every
# gate another seat filed — 230 failed sends a day on one urgent gate while two
# other seats reached the same chat fine — and a row created BY the human
# (created_by = their handle, not a seat) resolved no channel at all, 2005 times
# in nine days. A failed send never stamped anything, so both re-ran every tick.
#
# THE FIX. Try the bots that can reach this person, best first
# (_human_gate_sender_candidates: their linked seats, then any seat with a
# confirmed send to their chat, then the caller's recipient and the rows'
# filers), and stop at the first confirmed delivery. If none confirms, stamp the
# negative receipt and let the WHERE clause's backoff hold the row for 24h.
# gate_pinged_at is untouched by a miss, so the row never reads as reminded.
# Each candidate goes through _hb_gate_renag_batch_one unchanged, so the text,
# the nonce rotation and the allowFrom narrowing in _task_send_gate_owner are
# identical whichever bot carries it. The DIVE-1927 walk up reports_to is not
# used here: it follows the FILER's chart, and the question is the human's bots.
_hb_gate_renag_to_human() { # <human id> <ids> <label> [caller recipient]
  local hid="$1" idlist="$2" label="$3" recipient="${4:-}" fallback c tried=""
  fallback=$(db "SELECT group_concat(f, ',') FROM (
                   SELECT DISTINCT COALESCE(NULLIF(created_by,''),assignee,'') AS f
                     FROM tasks WHERE id IN (${idlist}));" 2>/dev/null)
  local -a cands=()
  mapfile -t cands < <(_human_gate_sender_candidates "$hid" "${recipient:+${recipient},}${fallback}")
  for c in "${cands[@]}"; do
    [[ -n "$c" ]] || continue
    if ! _task_agent_channel "$c"; then
      tried+="${tried:+,}${c}(no channel)"
      continue
    fi
    _hb_gate_renag_batch_one "$c" "$idlist" "$label"
    if (( HB_RENAG_DELIVERED )); then
      [[ -n "$tried" ]] && _hb_log "[gate-renag] ${hid}: delivered ${idlist} via ${c} after ${tried} failed"
      return 0
    fi
    tried+="${tried:+,}${c}"
  done
  _hb_gate_renag_backoff "$idlist" "${tried:-no candidate bot}" "$hid"
  return 0
}

# DIVE-4911: the negative receipt. Named bots, not a count — doctor and
# `human recipient` print this column so an operator can see WHICH bot the person
# has not started.
_hb_gate_renag_backoff() { # <ids> <tried> <human|->
  local idlist="$1" tried="$2" hid="$3"
  [[ "$idlist" =~ ^[0-9]+(,[0-9]+)*$ ]] || return 0
  db "UPDATE tasks SET gate_renag_failed_at=datetime('now'), gate_renag_failed_via=$(sqlq "$tried")
      WHERE id IN (${idlist}) AND need_type IS NOT NULL AND need_answered_at IS NULL;" 2>/dev/null || true
  _hb_log "[gate-renag] UNDELIVERED to ${hid} rows=${idlist} tried=${tried}; backing off 24h (DIVE-4911)"
}

# HB_RENAG_DELIVERED: 1 when the batch below reached a person with a confirmed
# receipt, else 0 — what _hb_gate_renag_to_human reads to try the next bot.
HB_RENAG_DELIVERED=0
_hb_gate_renag_batch_one() { # <recipient_agent> <comma-separated task ids> <route_label>
  local recipient="$1" idlist="$2" route_label="$3"
  HB_RENAG_DELIVERED=0
  [[ -n "$recipient" && "$idlist" =~ ^[0-9]+(,[0-9]+)*$ ]] || return 0
  # DIVE-1927: an unpaired recipient used to mean "retry next heartbeat" forever —
  # the same silent hole as the file-time path. A channel-less filer's gate can
  # NEVER become deliverable by waiting, so walk UP reports_to to the nearest
  # paired agent instead (this sweep runs as root, so every access.json is
  # readable) and name the original filer in the message. Only when nobody in the
  # whole chain is paired do we log and retry.
  local _escalated_from=""
  if ! _task_agent_channel "$recipient"; then
    # Direct call, never $( ) — _task_chain_channel resolves TASK_CH_* into the
    # CURRENT shell and a command substitution would discard exactly that.
    local _up=""
    _task_chain_channel "$recipient" && _up="$TASK_CH_AGENT"
    if [[ -n "$_up" ]]; then
      _escalated_from="$recipient"
      route_label="${route_label} — escalated off unpaired ${recipient}"
      _hb_log "[gate-renag] ${recipient} unpaired; escalated rows ${idlist} to ${_up}"
    else
      warn "gate re-nag for task rows ${idlist}: recipient ${recipient} has no paired channel and neither does anyone above it; will retry next heartbeat"
      _hb_log "[gate-renag] no paired channel for ${recipient} or anyone above it for rows ${idlist}"
      return 0
    fi
  fi

  # DIVE-6760: a gate never confirmed delivered (gate_pinged_at NULL) has not been
  # asked yet — the never-pinged net is its FIRST contact, not a reminder. When
  # every row is new the message reads as the ask itself; in a mixed batch the
  # new rows are marked 🆕 so "reminder" is never said about an unasked gate.
  local _n_new _n_all _all_new=0 _first_ident
  _n_new=$(db "SELECT COUNT(*) FROM tasks WHERE id IN (${idlist}) AND gate_pinged_at IS NULL;" 2>/dev/null)
  _n_all=$(db "SELECT COUNT(*) FROM tasks WHERE id IN (${idlist});" 2>/dev/null)
  [[ "${_n_new:-0}" -gt 0 && "$_n_new" == "$_n_all" ]] && _all_new=1
  local text
  # DIVE-6856: a partner box's owner never reads a task id, a command or "5dive"
  # in a secret ask (the first alert's rule, _task_need_notify_deliver_now).
  local _papp; _papp=$(_task_partner_app_url)
  if (( _all_new )) && [[ "$_n_all" == 1 && -z "$_papp" ]]; then
    _first_ident=$(db "SELECT ident FROM tasks WHERE id IN (${idlist});" 2>/dev/null)
    text=$(_gate_t head "$_first_ident")
  elif (( _all_new )); then
    text=$(_gate_t first_head "$_n_all")
  else
    text=$(_gate_t renag_head "$route_label")
  fi
  [[ -n "$_escalated_from" ]] \
    && text+=$'\n'"$(_gate_t escalated "$_escalated_from")"
  local rows='[]' row id ident ntype options recommend gtier ask nonce="" markup="" _mint_n=0 _dlink=""
  local isnew skey sconn _drop _new_mark
  local -a nonce_ids=() nonce_hashes=()
  while IFS= read -r row; do
    [[ -n "$row" ]] || continue
    IFS=$'\x1f' read -r id ident ntype options recommend gtier isnew skey sconn ask <<<"$row"
    [[ -n "$id" && -n "$ident" ]] || continue
    _new_mark=""; [[ "$isnew" == 1 ]] && (( ! _all_new )) && _new_mark="🆕 "
    if [[ -n "$_papp" && "$ntype" == secret && -n "$skey" && -n "$sconn" ]]; then
      text+=$'\n\n'"• ${_new_mark}${ask}"
    else
      text+=$'\n\n'"• ${_new_mark}[${ident}] $(_gate_t type "$ntype") — ${ask} /task_${id}"
    fi
    # DIVE-4381 iteration 2: the THIRD human-facing gate composer, and the one
    # that best matches this row's motivation — the re-nag is the message a
    # founder reads when a gate has SAT for an hour or a day, which is exactly
    # when "which PR was this again?" is the question. It was missed because it
    # inlines substr(ask,1,240) instead of calling _task_gate_ask_line, so a grep
    # on that helper finds the other two sites and hides this one (DIVE-1490's
    # own rule — one affordance must not drift between the first ping and the
    # reminders — is what made the /inbox site mandatory, and it applies here
    # unchanged). Indented to the bullet's continuation shape because this loop
    # renders MANY rows in one message: the link has to read as belonging to ITS
    # bullet, not to the batch. Appends nothing when the row carries no URL.
    _dlink=$(_task_gate_delivery_link_line "$id")
    [[ -n "$_dlink" ]] && text+=$'\n'"  ${_dlink}"
    [[ -n "$recommend" ]] && text+=$'\n'"  $(_gate_t rec "$recommend")"
    [[ -n "$options" ]] && text+=$'\n'"  $(_gate_t opts_inline "$options")"
    # DIVE-6760: a secret gate is answered through its one-time link, so the
    # message that reaches the person must carry one. First contact always mints
    # (the file-time link reached nobody); a reminder mints only when no link for
    # the gate is still live, so a link the owner holds is not shadowed by a second.
    if [[ "$ntype" == secret && -n "$skey" && -n "$sconn" ]] \
       && { [[ "$isnew" == 1 ]] || ! _secret_drop_live_for "$ident" >/dev/null 2>&1; }; then
      _drop=$(_task_mint_drop_link "$ident" "$skey" "$sconn")
      if [[ -n "$_papp" && -n "$_drop" && "$_drop" != ONBOX ]]; then
        text+=$'\n'"  $(_gate_t p_secret_link "$skey")"$'\n'"  ${_drop%%|*}"
      elif [[ -n "$_papp" ]]; then
        # The text says "the button below": give it one; the link stays in the
        # text for the keyboard-less fallback.
        text+=$'\n'"  $(_gate_t p_secret_app "$skey")"$'\n'"  ${_papp}"
        rows=$(jq -cn --argjson a "$rows" --arg t "$(_gate_t p_app_button)" --arg u "$_papp" \
          'if any($a[][]; .url? == $u) then $a else $a + [[{text: $t, url: $u}]] end' 2>/dev/null) || rows='[]'
      elif [[ -n "$_drop" && "$_drop" != ONBOX ]]; then
        text+=$'\n'"  $(_gate_t secret_link "$ident" "$skey" "${_drop##*|}" "${_drop%%|*}")"
      elif _task_box_has_app; then
        text+=$'\n'"  $(_gate_t secret_app "$ident" "$skey")"
      else
        # DIVE-7128: an OSS box has no app card to send the owner to.
        text+=$'\n'"  $(_gate_t secret_oss "$ident" "$skey" "$sconn")"
      fi
    fi

    # DIVE-2356: hard-human TYPE **or** tier>=2 (matches the cmd_task_need mint).
    # This sweep is the rescue path for gates filed BEFORE the widened mint — a
    # tier-2 decision that has been sitting nonce-less picks one up on its first
    # re-nag rather than waiting to be re-filed. `tier` is now selected below.
    nonce=""; _mint_n=0
    case "$ntype" in approval|secret|manual) _mint_n=1 ;; esac
    [[ "${gtier:-}" =~ ^[0-9]+$ ]] && (( gtier >= 2 )) && _mint_n=1
    if (( _mint_n )); then
      nonce=$(_human_nonce_mint)
      if [[ -n "$nonce" ]]; then
        nonce_ids+=("$id")
        nonce_hashes+=("$(_human_nonce_sha "$nonce")")
      fi
    fi
    markup=$(_task_gate_reply_markup "$id" "$ntype" "$options" "$recommend" "$nonce" "$TASK_CH_TYPE" "$ident")
    if [[ -n "$markup" ]]; then
      rows=$(jq -cn --argjson a "$rows" --argjson b "$markup" '$a + ($b.inline_keyboard // [])' 2>/dev/null) || rows='[]'
    fi
    # `ask` stays LAST so it remains the greedy tail of the `read`; tier is
    # spliced in ahead of it rather than appended after it.
  done < <(db "SELECT id||x'1f'||ident||x'1f'||need_type||x'1f'||COALESCE(need_options,'')||x'1f'||COALESCE(recommend,'')||x'1f'||COALESCE(tier,'')||x'1f'||(gate_pinged_at IS NULL)||x'1f'||COALESCE(secret_key,'')||x'1f'||COALESCE(connector,'')||x'1f'||substr(replace(COALESCE(ask,''),x'0a',' '),1,240)
               FROM tasks WHERE id IN (${idlist}) ORDER BY COALESCE(need_asked_at,updated_at,created_at),id;")

  local reply_markup=""
  [[ "$rows" != "[]" ]] && reply_markup=$(jq -cn --argjson rows "$rows" '{inline_keyboard:$rows}' 2>/dev/null) || true
  # DIVE-6856: the foot points at /task links and a dashboard a partner box's
  # owner does not have; the buttons above are the whole answer there.
  if [[ -n "$_papp" ]]; then :
  elif (( _all_new )); then text+=$'\n\n'"$(_gate_t first_foot)"
  else text+=$'\n\n'"$(_gate_t renag_foot)"; fi
  # DIVE-2073: mark the rail so the delivery row can say which path it is on.
  # This sweep runs as root from cron with no invoking user, so `user` on the row
  # is root and names no agent; without this every :NN:02 delivery is
  # indistinguishable from a file-time send by the same uid.
  TASK_GATE_RENAG=1
  _task_send_gate_owner "$text" "$reply_markup" "$idlist"
  TASK_GATE_RENAG=""
  if [[ "${TASK_SEND_DELIVERED:-0}" == "1" ]]; then
    # Do not invalidate the original alert's nonce until the new button-bearing
    # message has a confirmed receipt. The tiny post-ack/update interval is far
    # safer than rotating the hash before a send that may never land.
    local i
    for (( i=0; i<${#nonce_ids[@]}; i++ )); do
      db "UPDATE tasks SET human_nonce_hash=$(sqlq "${nonce_hashes[$i]}")
          WHERE id=${nonce_ids[$i]} AND need_answered_at IS NULL;" 2>/dev/null || true
    done
    HB_RENAG_DELIVERED=1
    _hb_log "[gate-renag] delivered ${idlist} via ${recipient}; message_id=${TASK_SEND_MESSAGE_IDS:-unknown}"
  else
    _hb_log "[gate-renag] delivery unconfirmed for ${idlist} via ${recipient}; receipt left unchanged"
  fi
  return 0
}

# DIVE-2587 — the AGENT RAIL for lead-routed re-nags.
#
# MEASURED, not inferred (prod board + /var/log/5dive-heartbeat.log, 2026-08-03):
# every engineering approval that reached the human that day on the T1 lane was
# ALREADY correctly routed. One row isolates it — a push-for-review approval
# filed 09:20:21 with routed_reviewer=olivia, gate_pinged_at 09:40:02, and the
# heartbeat log carries the matching `[gate-renag] delivered <row> via olivia`
# line for that exact second. The ping came from THIS sweep, not from filing:
# the file-time routed rail (_task_need_route_deliver) never touches Telegram at
# all, it hands off over `5dive agent send`, and every gate it filed that day
# still has gate_pinged_at NULL. Routing was never the defect.
#
# WHY MORE ROUTING CANNOT FIX IT: `_task_agent_channel olivia` resolves olivia's
# PAIRED channel, and on this host every paired agent is paired to the SAME human
# chat. "Send it to the lead" and "send it to the human" are the same Bot API
# call with a different bot token. Routing decides who may CLEAR a gate; it has
# never decided whose phone rings. This sweep predates the lead-route rail and
# has no agent branch at all, so it converts a correctly routed gate back into a
# human ping — with tap buttons, which is why the human then answers it and the
# record reads `human:olivia` on a row nobody mis-routed.
#
# So an AGENT reviewer's re-nag goes over the agent rail, the same rail the
# file-time handoff already uses. It falls back to the paired-human channel when
# that rail cannot deliver, and the caller keeps the human channel for gates past
# _HB_GATE_AGENT_RAIL_HOURS. That backstop is what makes this a QUIETING change
# and not a SILENCING one: a lead-routed gate nobody clears still reaches a
# person, just not inside the first day.
#
# Synchronous by choice, unlike the file-time rail's detached poll: the org-parent
# escalation a few lines up already calls `cmd_send` synchronously in this same
# sweep, there are at most a handful of reviewers per tick, and an rc we can
# branch on is the whole basis of the fallback. An unobserved send here would
# reproduce DIVE-2011 on a fresh rail.
_hb_gate_renag_agent_rail() { # <reviewer> <ids> -> 0 delivered, 1 = caller must fall back
  local reviewer="$1" idlist="$2"
  [[ "${FIVEDIVE_GATE_RENAG_AGENT_RAIL:-1}" != "0" ]] || return 1
  [[ -n "$reviewer" && "$idlist" =~ ^[0-9]+(,[0-9]+)*$ ]] || return 1
  # Only an agent has a terminal to read this in. A reviewer who is not on the
  # org chart is not one, and keeps the human channel.
  [[ -n "$(db "SELECT name FROM agents_org WHERE name=$(sqlq "$reviewer");")" ]] || return 1
  local text row
  text="🔁 Gate reminder — gate(s) routed to you for review, still unanswered:"
  while IFS= read -r row; do
    [[ -n "$row" ]] || continue
    text+=$'\n'"• ${row}"
  done < <(db "SELECT '['||ident||'] '||COALESCE(need_type,'gate')||' — '||substr(replace(COALESCE(ask,''),x'0a',' '),1,240)
               FROM tasks WHERE id IN (${idlist}) ORDER BY COALESCE(need_asked_at,updated_at,created_at),id;")
  text+=$'\n\n'"Clear one with: 5dive task answer <ident> --value=\"<choice>\" — or re-file to escalate to the human."
  # DIVE-4725: the DELIVERY-TIME re-check, over the DIVE-4295 guard sidecar.
  # This send is correct when it is written — _HB_GATE_RENAG_WHERE already
  # requires need_answered_at IS NULL — and goes wrong in the spool: a reviewer
  # who is mid-turn has it queued (DIVE-4214) and reads it minutes later, by
  # which time the gate it names can be answered. Measured 2026-09-21: row 4906
  # re-nagged to ops at 00:05:04Z, answered at 00:05:11Z, typed at 00:10:36Z.
  # The guard re-runs the SAME need_answered_at clause the sweep selected on and
  # `5dive task queue` reads, at the moment the seat actually sees the message,
  # so the notice can no longer contradict the board. A seat that is idle takes
  # the direct inject and never touches this path — unchanged.
  local out="" rc=0
  out=$(_A2A_GUARD="task:${idlist}:${reviewer}:gate_unanswered" \
        _5DIVE_SYSTEM_NOTICE=1 cmd_send "$reviewer" --message="$text" 2>&1) || rc=$?
  if (( rc != 0 )); then
    _hb_log "[gate-renag] agent rail to ${reviewer} FAILED rc=${rc} for rows ${idlist}; falling back to the paired channel: ${out//$'\n'/ }"
    return 1
  fi
  # gate_pinged_at is the receipt AND the throttle (see _HB_GATE_RENAG_WHERE).
  # Not stamping it here would re-send to the lead on EVERY tick.
  db "UPDATE tasks SET gate_pinged_at=datetime('now')
      WHERE id IN (${idlist}) AND need_type IS NOT NULL AND need_answered_at IS NULL;" 2>/dev/null || true
  _task_gate_delivery_log ok "$idlist" "agent:${reviewer}" "" \
    "gate re-nag delivered to ${reviewer} over the agent rail (no human channel send)" || true
  _hb_log "[gate-renag] delivered ${idlist} via agent rail to ${reviewer}"
  return 0
}

# DIVE-8398 — THE DAILY SLOT (`5dive config gate-reminders=daily[@HH]`).
#
# Box bug report 950: ~20 open owner questions, each on its OWN 24h clock from its
# own ask time, so the T2 lane's per-tick batch collapsed nothing across the day:
# 15 separate reminders between 06:10Z and 17:30Z. In daily mode the HUMAN lanes
# (T2 and the T1 stale lane) send only in the first tick at or after HH:00 UTC,
# and that tick sends EVERY eligible gate not reminded since the slot began, as one
# batch per recipient. Unchanged: urgent gates (their own clock — the filer said
# so), the T1 fresh lane over the agent rail (a seat, not the owner), the DIVE-5307
# landed rail, and the first ask at file time.
#
# WHY A DAY STAMP IN task_prefs, NOT A PER-ROW CLOCK: the per-row clock is the
# defect. One stamp per box day means a heartbeat that misses HH:00 sends once on
# its next tick and never twice in a day. It is written AFTER the lanes ran, so a
# sweep that dies mid-slot fires again next tick; rows it already delivered carry
# gate_pinged_at >= the slot and are not sent twice.
#
# `daily` DELAYS, it never drops: every open gate is in the next slot, so none waits
# longer than a day after its last reminder. The base WHERE (backoff, lead-review
# hold, grace, the +1h first-ask guard) still applies unchanged.
_hb_gate_rem_clock() { date -u +%s; }   # harness seam: a function, not an env var

# Prints today's slot as 'YYYY-MM-DD HH:00:00' when THIS tick is the slot, else rc 1.
_hb_gate_renag_daily_slot() { # <hour 0-23>
  local hh="$1" now day hnow last
  [[ "$hh" =~ ^[0-9]+$ ]] || return 1
  now=$(_hb_gate_rem_clock)
  day=$(date -u -d "@${now}" +%F) || return 1
  hnow=$((10#$(date -u -d "@${now}" +%H)))
  (( hnow >= 10#$hh )) || return 1
  last=$(db "SELECT value FROM task_prefs WHERE key='gate_reminders_last_slot';" 2>/dev/null)
  [[ "$last" == "$day" ]] && return 1
  printf '%s %02d:00:00' "$day" "$((10#$hh))"
}

_hb_gate_renag_daily_mark() { # <slot datetime>
  db "INSERT INTO task_prefs (key,value) VALUES ('gate_reminders_last_slot', $(sqlq "${1%% *}"))
      ON CONFLICT(key) DO UPDATE SET value=excluded.value;" 2>/dev/null || true
}

# DIVE-10193 — ONE SWEEP AT A TIME. Cron starts tick N+1 while tick N still runs
# (one host cron, no flock — see the DIVE-3218 note above), and this sweep's only
# throttle is gate_pinged_at, which the send stamps AFTER the Bot API answers. Two
# overlapping ticks therefore select the same due gate, both render it, and on a
# secret gate both mint a fresh one-time link because neither sees the other's yet.
# Measured 2026-12-08 09:55:20/21Z on poke-two: DIVE-9812 reminded twice by main,
# message_id 63621 and 63622, two `secret link --again` mints, two ticks logging
# "T2 collapsed onto gate notifier main" one second apart.
#
# The second sweep skips: the first has already selected every row that was due,
# and a row that came due after its select is picked up by the next tick (minutes).
#
# A lock directory carrying the holder's pid, NOT flock on a held fd: the sweep spawns
# children (curl, `5dive secret`, cmd_send) and a bash fd is inherited by each, so
# one that outlived the sweep would hold an flock forever and silence every
# reminder after it. A dead holder's lock is taken over at once; a live but wedged
# one after FIVEDIVE_GATE_RENAG_LOCK_STALE_S (default 900s), loud in the log.
# DIVE-11285: the limit alerts take the same lock (src/lib/limit_alerts.sh), with
# their own <tag> in the log lines. CREATING THE PID FILE IS THE CLAIM (bash's
# noclobber is O_EXCL: one winner), never mkdir's exit code: on Ubuntu 26.04 mkdir
# is uutils 0.8.0, which can tell two racing callers yes, and both then sent.
_hb_gate_renag_lock_take() { # <lockdir> [<tag>] -> 0 held by us, 1 another live sweep holds it, 2 cannot lock (run unlocked)
  local d="$1" tag="${2:-gate-renag}" me="$BASHPID" pid="" age stale="${FIVEDIVE_GATE_RENAG_LOCK_STALE_S:-900}" try
  [[ "$stale" =~ ^[0-9]+$ ]] || stale=900
  for try in 1 2; do
    mkdir "$d" 2>/dev/null || true
    ( set -C; { printf '%s\n' "$me" || true; } >"$d/pid" ) 2>/dev/null && return 0
    # Not ours, and no pid file there. Either the holder released it just now (try
    # once more), or there is no lock to contend for (parent missing, read-only,
    # full disk): run unlocked. A lock we cannot create must never be read as one
    # somebody else holds.
    [[ -e "$d/pid" ]] || { (( try == 1 )) && continue; _hb_log "[${tag}] cannot create sweep lock ${d}; running unlocked (DIVE-10193)"; return 2; }
    pid=$(cat "$d/pid" 2>/dev/null || true)
    age=$(( $(date +%s) - $(stat -c %Y "$d" 2>/dev/null || date +%s) ))
    if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null && (( age < stale )); then
      return 1
    fi
    # A holder that never wrote its pid is mid-take for a moment at most.
    [[ -z "$pid" ]] && (( age < 5 )) && return 1
    _hb_log "[${tag}] taking over a stale sweep lock (holder pid=${pid:-none}, age ${age}s) (DIVE-10193)"
    rm -rf "$d" 2>/dev/null || return 1
  done
  return 1
}

# DIVE-10642: THE FIRST PING OF A HELD GATE IS NOT A RE-NAG. A tier-2 gate's
# phone ping is held for the lead review (src/task/notify.sh, the lead-review
# hold) and sent by a detached child of the FILING process. That child lives in
# the filing seat's cgroup, so a seat restart inside the hold (the nightly
# update, any `agent config <seat> set`) kills it with nothing logged after the
# HOLD row. The re-nag was the only net, and it is not one: FIVEDIVE_GATE_RENAG=0
# turns it off whole (teal-fox, since 2026-11-26), and an owner who switched off
# REMINDERS still wants the first ask. So this pass sends that first ping from
# the heartbeat, whatever the re-nag setting.
#
# Which gates: tier 2, live, unanswered, never pinged, not held for an off-box
# owner, and past their own hold plus a margin. Urgent and secret gates have no
# hold (0s), so they qualify only when their file-time send already failed; they
# are kept in so every never-asked gate still goes in ONE first-ask message
# (DIVE-6760), not one from this pass and another from the re-nag. gate_pinged_at is the dedupe against a living child: it pings at the
# hold's end and stamps it, a minute before this pass may look. The lookback
# bounds the pass to recent gates, so a box that never had it does not page its
# owner with every old unanswered gate the day it updates; older ones are the
# doctor's (doctor_check_gate_owner_delivery). A send no bot confirmed stamps
# gate_renag_failed_at, so a box with no reachable channel is tried ONCE per ask,
# not every tick (the DIVE-4911 backoff, read by the re-nag the same way).
_HB_GATE_FIRST_PING_MARGIN_SECS="${FIVEDIVE_GATE_FIRST_PING_MARGIN_SECS:-60}"
_HB_GATE_FIRST_PING_LOOKBACK_HOURS="${FIVEDIVE_GATE_FIRST_PING_LOOKBACK_HOURS:-24}"
_HB_GATE_FIRST_PING_WHERE="need_type IS NOT NULL
  AND need_asked_at IS NOT NULL AND need_answered_at IS NULL
  AND (need_answer IS NULL OR trim(need_answer)='')
  AND status NOT IN ('done','cancelled')
  AND ${_GATE_HUMAN_TIER_SQL:-COALESCE(tier,2)=2}
  AND gate_pinged_at IS NULL
  AND NOT ${_GATE_OFFBOX_HELD_SQL:-0}
  AND need_asked_at > datetime('now','-${_HB_GATE_FIRST_PING_LOOKBACK_HOURS} hours')
  AND (gate_renag_failed_at IS NULL OR gate_renag_failed_at < need_asked_at)"

_hb_gate_held_first_ping_sweep() {
  local _line id ident age secs _ids=""
  local -a _rows=()
  mapfile -t _rows < <(db "SELECT id||x'1f'||ident||x'1f'||
                      CAST((julianday('now')-julianday(need_asked_at))*86400 AS INT)
               FROM tasks WHERE ${_HB_GATE_FIRST_PING_WHERE}
               ORDER BY need_asked_at, id;")
  for _line in "${_rows[@]}"; do
    IFS=$'\x1f' read -r id ident age <<<"$_line"
    [[ "$id" =~ ^[0-9]+$ && "$age" =~ ^[0-9]+$ ]] || continue
    # The hold is per gate (type, tier and the operator override all move it), so
    # it is read the way the filing path read it, never re-derived here.
    secs=$(_task_gate_undo_window_secs "$ident" 2>/dev/null || echo "")
    [[ "$secs" =~ ^[0-9]+$ ]] || secs="${_GATE_LEAD_REVIEW_HOLD_SECS:-600}"
    (( age >= secs + _HB_GATE_FIRST_PING_MARGIN_SECS )) || continue
    _ids="${_ids:+${_ids},}${id}"
    _hb_log "[gate-first-ping] ${ident}: held ${secs}s, asked ${age}s ago, never pinged — sending the first ping (DIVE-10642)"
  done
  [[ -n "$_ids" ]] || return 0
  # Through the re-nag's own T2 lane: a never-pinged row renders as the FIRST ask
  # there (DIVE-6760), several go in one message, the buttons get a fresh nonce
  # (the filing's raw one died with the child), and a send no bot confirmed is
  # stamped gate_renag_failed_at, which keeps it out of this pass until re-asked.
  # The WHERE is re-applied with the ids, so a gate answered since the list was
  # read is not sent.
  # DIVE-11117: the lane's own tier filter widened to match, or an unrouted
  # tier-1 row selected above would be dropped again inside it.
  local _HB_T2_LANE_TIER_SQL="${_GATE_HUMAN_TIER_SQL:-COALESCE(tier,2)=2}"
  TASK_GATE_HELD_SWEEP=1 _hb_gate_renag_t2_lane "id IN (${_ids}) AND ${_HB_GATE_FIRST_PING_WHERE}"
  return 0
}

_hb_gate_renag_sweep() {
  # Beside the DB it races on, so two boards (or two test harnesses) never share one.
  local _lk="${FIVEDIVE_GATE_RENAG_LOCK:-${TASKS_DB:-${TASKS_DIR:-/tmp}/tasks.db}.renag.lock}" rc=0
  _hb_gate_renag_lock_take "$_lk"; local _lr=$?
  if (( _lr == 1 )); then
    _hb_log "[gate-renag] another tick's sweep is still running (pid $(cat "$_lk/pid" 2>/dev/null || echo '?')); skipping this pass so no gate is sent twice (DIVE-10193)"
    return 0
  fi
  [[ "${FIVEDIVE_GATE_RENAG:-1}" != "0" ]] && { _hb_gate_renag_sweep_locked || rc=$?; }
  # DIVE-10642: under the same lock, so two ticks never both send one gate's
  # first ping, and AFTER the re-nag: a gate it just sent is stamped (pinged, or
  # failed) and skipped here, so a lost first ping that the re-nag can carry still
  # rides its one mixed batch (DIVE-6760). This pass sends only what is left: the
  # hold's end to the re-nag's 15 minutes, daily mode, and re-nags off. Not behind
  # FIVEDIVE_GATE_RENAG: that switch turns off reminders, not the first ask.
  _hb_gate_held_first_ping_sweep || _hb_log "[gate-first-ping] pass errored (non-fatal)"
  # Release only a lock that is still OURS: a takeover above may have handed it on.
  (( _lr == 0 )) && [[ "$(cat "$_lk/pid" 2>/dev/null)" == "$BASHPID" ]] && rm -rf "$_lk" 2>/dev/null
  return "$rc"
}

# The T2 (paired-human) lane of the re-nag, as a function so the DIVE-10642
# first-ping pass sends through the SAME notifier choice, per-human split,
# first-ask rendering (DIVE-6760), nonce mint and backoff — one sender, never two.
_hb_gate_renag_t2_lane() { # <where>
  local _t2w="$1" owner ids
  local _renag_coord=""
  _renag_coord=$(_task_resolve_gate_notifier 2>/dev/null || true)
  if [[ -n "$_renag_coord" ]] && _task_agent_channel "$_renag_coord"; then
    ids=$(db "SELECT id FROM tasks WHERE ${_t2w}
              AND ${_HB_T2_LANE_TIER_SQL:-COALESCE(tier,2)=2}
              ORDER BY COALESCE(need_asked_at,updated_at,created_at),id;" | paste -sd, -)
    if [[ -n "$ids" ]]; then
      _hb_log "[gate-renag] T2 collapsed onto gate notifier ${_renag_coord}; rows=${ids} (DIVE-3742/4365)"
      _hb_gate_renag_batch "$_renag_coord" "$ids" "paired human"
    fi
  else
    [[ -n "$_renag_coord" ]] \
      && _hb_log "[gate-renag] gate notifier ${_renag_coord} has no paired channel; T2 falls back to per-filer fan-out (DIVE-3742/4365)" \
      || _hb_log "[gate-renag] no gate notifier resolved; T2 falls back to per-filer fan-out (DIVE-3742/2031)"
    # DIVE-4911: with the human registry in use the batch goes over WHOLE and is
    # split by person, not by filer: an owned row is carried by a bot that
    # reaches its owner (_hb_gate_renag_to_human), so partitioning by filer first
    # would only send the same person one reminder per filing seat. Unowned rows
    # still fan out per filer inside _hb_gate_renag_unowned.
    if _human_registry_active; then
      ids=$(db "SELECT id FROM tasks WHERE ${_t2w}
                AND ${_HB_T2_LANE_TIER_SQL:-COALESCE(tier,2)=2}
                ORDER BY COALESCE(need_asked_at,updated_at,created_at),id;" | paste -sd, -)
      [[ -n "$ids" ]] && _hb_gate_renag_batch "" "$ids" "paired human"
    else
    while IFS= read -r owner; do
      [[ -n "$owner" ]] || continue
      ids=$(db "SELECT id FROM tasks WHERE ${_t2w}
                AND ${_HB_T2_LANE_TIER_SQL:-COALESCE(tier,2)=2}
                AND COALESCE(NULLIF(created_by,''),assignee,'')=$(sqlq "$owner")
                ORDER BY COALESCE(need_asked_at,updated_at,created_at),id;" | paste -sd, -)
      [[ -n "$ids" ]] && _hb_gate_renag_batch "$owner" "$ids" "paired human"
    done < <(db "SELECT DISTINCT COALESCE(NULLIF(created_by,''),assignee,'') FROM tasks
                 WHERE ${_t2w} AND ${_HB_T2_LANE_TIER_SQL:-COALESCE(tier,2)=2};")
    fi
  fi
}

_hb_gate_renag_sweep_locked() {
  local owner ids

  # DIVE-5307: landed-after-ask rows go to their assignee first. Every lane below
  # reads _HB_GATE_RENAG_WHERE, so the delivered ids are subtracted by shadowing it
  # for the rest of this call; a row whose rail failed is not subtracted.
  local _HB_GATE_RENAG_WHERE="$_HB_GATE_RENAG_WHERE" _landed_seat _landed_ids _landed_done=""
  while IFS=$'\x1f' read -r _landed_seat _landed_ids; do
    [[ -n "$_landed_ids" ]] || continue
    _hb_gate_renag_landed_rail "$_landed_seat" "$_landed_ids" \
      && _landed_done="${_landed_done:+${_landed_done},}${_landed_ids}"
  done < <(db "SELECT COALESCE(assignee,'')||x'1f'||group_concat(id)
               FROM tasks WHERE $(_hb_gate_renag_landed_where)
               GROUP BY COALESCE(assignee,'');")
  [[ -n "$_landed_done" ]] && _HB_GATE_RENAG_WHERE+=" AND id NOT IN (${_landed_done})"

  # DIVE-8398: the HUMAN lanes read _hw. Per-gate (the default) it IS the per-gate
  # WHERE, so nothing below changes on a box that did not opt in.
  local _hw="$_HB_GATE_RENAG_WHERE" _slot="" _GATE_REM_MODE="" _GATE_REM_HOUR="" _GATE_REM_SRC=""
  declare -F gate_reminders_resolve >/dev/null 2>&1 && gate_reminders_resolve
  if [[ "$_GATE_REM_MODE" == daily ]]; then
    _hw="(COALESCE(gate_urgent,0)=1 AND ${_HB_GATE_RENAG_WHERE}
  )"
    if _slot=$(_hb_gate_renag_daily_slot "$_GATE_REM_HOUR"); then
      _hw="(${_hw} OR (COALESCE(gate_urgent,0)=0 AND ${_HB_GATE_RENAG_BASE_WHERE}
  ${_landed_done:+AND id NOT IN (${_landed_done})}
  AND (gate_pinged_at IS NULL OR gate_pinged_at < $(sqlq "$_slot"))))"
      _hb_log "[gate-renag] daily slot ${_slot} UTC: every open non-urgent gate goes in one batch (DIVE-8398)"
    else
      _slot=""
    fi
  fi

  # T2/legacy hard-human gates. DIVE-3742: ONE SENDER, not one per filer.
  #
  # This loop used to partition by the FILING agent and push each partition down
  # that agent's own bot, on the reasoning that different bots cannot be collapsed
  # into one Telegram request. True, and it answers the wrong question: the
  # cardinality that matters is not requests-per-bot, it is MESSAGES THE HUMAN
  # RECEIVES. The recipient is the same person either way, so partitioning by
  # filer buys him nothing and costs him one notification per filing agent —
  # measured 2026-08-26 with 8 open tier-2 gates, 5 filed by main and 2 by
  # olivia, which is exactly the two DMs lodar reported ("I have automated Gate
  # reminder - unanswered gates (paired human) from you and Olivia. maybe keep
  # only one.").
  #
  # Which bot is the RIGHT one is already answered elsewhere in the product: the
  # resolved org coordinator is the seat that fronts the pinned needs-you banner
  # (DIVE-1568/333), so the re-nag now rides the same bot the banner does and the
  # human has one gate surface instead of N.
  #
  # Channel ownership is not lost by this: _hb_gate_renag_batch still partitions
  # per HUMAN owner (DIVE-3342) before rendering, and every row keeps its own
  # /task_<id> link and answer button, so a collapsed batch is the same rows in
  # one message rather than fewer rows.
  #
  # FAIL OPEN, NEVER QUIET. An unresolvable coordinator ('' — no agent tagged
  # coordinator and more than one org root) is precisely the state that killed the
  # needs-you banner fleet-wide in DIVE-2031, and a gate re-nag is a worse thing to
  # lose than a pin. So an empty or unpaired coordinator falls straight back to the
  # historical per-filer fan-out: the human gets duplicates again, which is the old
  # behaviour and is loud, rather than silence, which is not.
  # DIVE-4365 part 3: the SENDER is now the resolved gate notifier, not the org
  # coordinator. `_task_resolve_gate_notifier` falls back to the coordinator when
  # no role carries the ` gate notifier` marker, so an untagged chart re-nags from
  # exactly the bot it re-nags from today and DIVE-3742's one-sender property is
  # untouched — what changes is that an operator can now move the phone ping to
  # the lead WITHOUT moving default assignment, default planning and the loop
  # owner with it (see the split at src/task/routing.sh).
  _hb_gate_renag_t2_lane "${_hw}"

  # T1 gates: group by the existing routed reviewer / org-lead resolution. A
  # lead's own T1 gate uses the coordinator/root channel instead of escalating
  # to the paired-human lane reserved for T2.
  # DIVE-1945: this lane resolves the reviewer FROM the filer's org position, so
  # it is a whose-ask-is-this question and takes gate_filed_by — unlike the T2
  # sweep above, which batches by the channel OWNER and correctly stays on
  # created_by. Same COALESCE fallback for pre-column gates.
  local grow gid filer reviewer routed _t1_human_ids=""
  declare -A lead_ids=()
  # DIVE-8398: the T1 fresh lane (agent rail) keeps the per-gate clock; only the
  # stale lane (the human channel) reads _hw. Identical strings in per-gate mode.
  local _t1_where="$_HB_GATE_RENAG_WHERE" _fresh_and="" _stale_and=""
  if [[ "$_hw" != "$_HB_GATE_RENAG_WHERE" ]]; then
    _t1_where="((${_HB_GATE_RENAG_WHERE}
  ) OR ${_hw})"
    _fresh_and=" AND (${_HB_GATE_RENAG_WHERE}
  )"
    _stale_and=" AND ${_hw}"
  fi
  while IFS= read -r grow; do
    [[ -n "$grow" ]] || continue
    IFS=$'\x1f' read -r gid filer routed <<<"$grow"
    reviewer="$routed"
    [[ -n "$reviewer" ]] || reviewer=$(_gate_route_reviewer "$filer")
    [[ -n "$reviewer" ]] || reviewer=$(_task_resolve_coordinator "$filer")   # DIVE-4823: the filer's team
    if [[ -z "$reviewer" && -z "$routed" ]]; then
      # DIVE-11117: an UNROUTED tier-1 gate with no lead to remind sits on a
      # person (task need says so). Remind that person through the human lane
      # rather than stamping a backoff that tells nobody.
      _t1_human_ids="${_t1_human_ids:+${_t1_human_ids},}${gid}"
      continue
    fi
    if [[ -z "$reviewer" ]]; then
      warn "gate re-nag for task row ${gid}: no org lead resolved; will retry in 24h"
      _hb_log "[gate-renag] no org lead for T1 row ${gid} (filer=${filer:-unknown})"
      _hb_gate_renag_backoff "$gid" "no org lead" "-"   # DIVE-8974: stamped, never silent
      continue
    fi
    lead_ids[$reviewer]+="${lead_ids[$reviewer]:+,}${gid}"
  done < <(db "SELECT id||x'1f'||COALESCE(NULLIF(gate_filed_by,''),NULLIF(created_by,''),assignee,'')||x'1f'||COALESCE(routed_reviewer,'')
               FROM tasks WHERE ${_t1_where} AND tier=1
               ORDER BY COALESCE(need_asked_at,updated_at,created_at),id;")
  # DIVE-2587: split each reviewer's batch by AGE. Fresh gates go over the agent
  # rail (quiet, in-band, no human push); anything past the backstop window keeps
  # the paired-human channel, because in-band nagging has demonstrably not worked
  # by then. A rail that refuses or fails hands its rows straight back to the
  # human batch — the failure direction is LOUD, never dropped.
  if [[ -n "$_t1_human_ids" ]]; then
    _hb_log "[gate-renag] unrouted tier-1 rows with no org lead go to their person: ${_t1_human_ids} (DIVE-11117)"
    local _HB_T2_LANE_TIER_SQL="${_GATE_HUMAN_TIER_SQL:-COALESCE(tier,2)=2}"
    _hb_gate_renag_t2_lane "id IN (${_t1_human_ids}) AND ${_t1_where}"
    _HB_T2_LANE_TIER_SQL="COALESCE(tier,2)=2"
  fi
  local _rail_h _fresh _stale
  _rail_h="${FIVEDIVE_GATE_RENAG_AGENT_RAIL_HOURS:-24}"
  [[ "$_rail_h" =~ ^[0-9]+$ ]] || _rail_h=24
  for reviewer in "${!lead_ids[@]}"; do
    _fresh=$(db "SELECT id FROM tasks WHERE id IN (${lead_ids[$reviewer]})
                 AND COALESCE(need_asked_at,updated_at,created_at) > datetime('now','-${_rail_h} hours')${_fresh_and}
                 ORDER BY id;" | paste -sd, -)
    _stale=$(db "SELECT id FROM tasks WHERE id IN (${lead_ids[$reviewer]})
                 AND COALESCE(need_asked_at,updated_at,created_at) <= datetime('now','-${_rail_h} hours')${_stale_and}
                 ORDER BY id;" | paste -sd, -)
    if [[ -n "$_fresh" ]] && ! _hb_gate_renag_agent_rail "$reviewer" "$_fresh"; then
      _stale="${_stale:+${_stale},}${_fresh}"
    fi
    [[ -n "$_stale" ]] && _hb_gate_renag_batch "$reviewer" "$_stale" "org lead"
  done
  [[ -n "$_slot" ]] && _hb_gate_renag_daily_mark "$_slot"
  return 0
}

# DIVE-1140: gate-shipped flag sweep. A human gate (approval/decision/manual)
# does NOT auto-close when the underlying fix merges, so the overnight recap
# (DIVE-217/1138) surfaces 'ghost' gates on already-shipped work. This sweep, per
# tick, scans each configured repo's origin/main for a commit referencing an OPEN
# gate's ident; on a hit it FLAGS the gate (stamp shipped_flag_at + ping the
# owner "likely shipped, verify+close"). Flag-only for ALL tiers (lodar
# 2026-07-12): a merge is not a human sign-off (DIVE-555) and a commit may only
# partially fix a gate, so it NEVER auto-answers/closes — a human still clears it.
# shipped_flag_at throttles to one flag per gate. Same isolation contract as the
# other sweeps (caller wraps in `|| log`): a failure must never abort the wake
# loop. Factored git lookup (_hb_repo_grep_ident) so the unit test can stub it.
#
# Look for <ident> on <repo>'s configured ref; echo "<repo> <sha> <subject>" on a
# hit, nothing otherwise. Digit-boundary match so DIVE-114 doesn't match
# DIVE-1140. Best-effort: a missing repo/ref is silently skipped.
_hb_repo_grep_ident() {  # <repo-stem> <ident>
  local repo="$1" ident="$2" g sha line
  # DIVE-11632: root reads this clone every tick and any seat can write it, so it
  # is read as data (lib/state.sh). `git -C` here ran whatever its config named.
  g=$(git_ro_common_dir "${_HB_REPO_BASE}/$1") || return 1
  sha=$(git_ro_rev "$g" "$_HB_GATE_SHIPPED_REF") || return 1
  line=$(git_ro_log "$g" log "$sha" -E \
           --grep="${ident}([^0-9]|\$)" --format='%h %ct %s' -1 2>/dev/null) || return 1
  [[ -n "$line" ]] || return 1
  printf '%s %s\n' "$repo" "$line"
}

# DIVE-1355 — the safety half of the self-dispatch fix. Two passes, both cheap
# sqlite scans, isolated by the caller (|| log) like every other tick sweep:
#
#  (a) AUTO-RECOVER: a task still 'blocked' whose EVERY blocking edge points to a
#      done/cancelled task. The live cascade (_task_cascade_unblock) handles this
#      the moment a blocker closes; this pass repairs anything it missed — most
#      importantly PRE-EXISTING rot (OSS-27 blocked_by an OSS-26 that finished
#      before the cascade existed). Drop the satisfied edges + flip blocked->todo,
#      subject to the SAME guardrail: never a parked task, never an unanswered
#      human need-gate. Ping each freed assignee + one batched line to main.
#
#  (b) SURFACE (never auto-unblock): a task 'blocked' with NO live reason at all —
#      no dependency edge, no unanswered need-gate, no park. Tonight's audit found
#      most of ~56 blocked tasks are exactly this: manually blocked + forgotten.
#      The guardrail is "only dependency edges auto-clear", so these are only
#      FLAGGED to main (throttled to once/24h so it's not tick-spam), never flipped.
_hb_blocked_sweep() {
  local tid
  # (a) auto-recover: blocked, not parked, no pending human gate, HAS edges, and
  #     no edge points to a still-open blocker (=> every blocker done/cancelled).
  local -a rec=()
  while IFS= read -r tid; do
    [[ -n "$tid" ]] || continue
    db "DELETE FROM task_deps WHERE task_id=${tid};
        UPDATE tasks SET status='todo'
          WHERE id=${tid} AND status='blocked' AND parked_at IS NULL
            AND (need_type IS NULL OR need_answered_at IS NOT NULL);"
    [[ "$(db "SELECT status FROM tasks WHERE id=${tid};")" == "todo" ]] && rec+=("$tid")
  done < <(db "SELECT t.id FROM tasks t
               WHERE t.status='blocked' AND t.parked_at IS NULL
                 AND (t.need_type IS NULL OR t.need_answered_at IS NOT NULL)
                 AND EXISTS (SELECT 1 FROM task_deps d WHERE d.task_id=t.id)
                 AND NOT EXISTS (SELECT 1 FROM task_deps d JOIN tasks b ON b.id=d.blocked_by
                                 WHERE d.task_id=t.id AND b.status NOT IN ('done','cancelled'))
                 AND NOT EXISTS (SELECT 1 FROM task_deps d JOIN tasks k ON k.id=d.blocked_by
                                 WHERE d.task_id=t.id AND k.kind='standard'
                                   AND k.body LIKE '%team kickoff: % (5dive.yaml)%')
               ORDER BY t.id;")
  # DIVE-5729: the last NOT EXISTS keeps a hired team's held goals and loops
  # held when their kickoff was closed by a stray writer (a manual-gate tap, a
  # verify). Only `team start`/`team decline` release them, and they drop each
  # edge first, so a released row is never behind a kickoff here. Same marker
  # as _task_team_kickoff_holds (src/task/loops.sh).
  if [[ ${#rec[@]} -gt 0 ]]; then
    local idlist="" who dident
    for tid in "${rec[@]}"; do
      who=$(db    "SELECT COALESCE(assignee,'') FROM tasks WHERE id=${tid};")
      dident=$(db "SELECT ident FROM tasks WHERE id=${tid};")
      idlist+="${dident} "
      [[ -n "$who" ]] && ( _5DIVE_SYSTEM_NOTICE=1 cmd_send "$who" --from="task-engine" \
          --message="▶️ Unblocked: ${dident} — all blockers done, now on your queue." ) >/dev/null 2>&1 || true
    done
    _hb_log "[blocked-sweep] auto-recovered: ${idlist}"
    _hb_escalate "blocked-sweep" "task-engine" "blocked-autorecovered" \
        "🔧 Auto-recovered ${#rec[@]} stale-blocked task(s) whose blockers were all done: ${idlist}" \
        "$(_hb_ops_recipient)" || :
  fi

  # (b) surface no-live-reason blocks (never auto-unblock). Throttle to once/24h.
  local orphan; orphan=$(db "SELECT t.ident FROM tasks t
               WHERE t.status='blocked' AND t.parked_at IS NULL
                 AND (t.need_type IS NULL OR t.need_answered_at IS NOT NULL)
                 AND NOT EXISTS (SELECT 1 FROM task_deps d WHERE d.task_id=t.id)
               ORDER BY t.id;" | tr '\n' ' ')
  if [[ -n "${orphan// }" ]]; then
    local last cutoff
    last=$(db "SELECT value FROM task_prefs WHERE key='blocked_sweep_pinged_at';" 2>/dev/null)
    cutoff=$(date -u -d '24 hours ago' '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "")
    if [[ -z "$last" || ( -n "$cutoff" && "$last" < "$cutoff" ) ]]; then
      # DIVE-4826: batched, not sent live. This is a once-per-24h roll-up of rows
      # that were manually blocked and forgotten — a state that has already lasted
      # a day and will still be true tomorrow, so nothing about it needs a turn.
      _hb_ops_digest_note "blocked-no-reason" "task-engine" \
          "⚠️ Blocked with no live reason (no open dependency, no human gate, no park) — likely manually blocked + forgotten. Unblock (5dive task unblock <id>) or cancel if dead: ${orphan}"
      db "INSERT INTO task_prefs (key,value) VALUES ('blocked_sweep_pinged_at', datetime('now'))
          ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_at=datetime('now');"
      _hb_log "[blocked-sweep] surfaced no-reason blocked: ${orphan}"
    fi
  fi
  return 0
}

# DIVE-5191 — the heartbeat's half of `task rebalance` (src/task/rebalance.sh).
# The pool pref is read first and alone, so a box with no pool pays one KV read.
_hb_rebalance_sweep() {  # <now> <usage-json>
  local now="$1" usage="${2:-}" pools moved
  pools=$(db "SELECT value FROM task_prefs WHERE key='rebalance_pools';" 2>/dev/null) || pools=""
  [[ -n "$pools" && "$pools" != "{}" ]] || return 0
  declare -F _rebal_apply >/dev/null 2>&1 || { _hb_log "[rebalance] PACKAGING DEFECT: _rebal_apply is not defined in this process (src/task/rebalance.sh missing from the bundle or this harness's sources)"; return 0; }
  moved=$(_rebal_apply "$now" "$usage") || moved=""
  # DIVE-7684: _rebal_apply runs in a subshell, so _HB_ESCALATE_TO never comes
  # back from it; this line used to print whatever an EARLIER rail had reached.
  # The leads it actually reached come back as one '#notified' line instead.
  local notified
  notified=$(sed -n 's/^#notified\t//p' <<<"$moved")
  moved=$(grep -v '^#notified' <<<"$moved" || true)
  [[ -n "$moved" ]] && _hb_log "[rebalance] moved: $(tr '\n' ' ' <<<"$moved")(lead notified: ${notified:-nobody})"
  return 0
}

# DIVE-9281: the sweep is the devteam plugin's (core/task/gate_evidence.sh); the
# heartbeat only calls it, and a box without the plugin skips it.
_hb_gate_shipped_sweep() {
  declare -F _gate_shipped_sweep >/dev/null 2>&1 || return 0
  _gate_shipped_sweep
}

# DIVE-4701 forge merge poll: the sweep is the devteam plugin's _forge_merge_sweep
# (DIVE-9281); the tick keeps the off switch and the no-plugin answer.
# OFF SWITCH: FIVEDIVE_FORGE_MERGE_POLL=off. Default on.
_HB_FORGE_MERGE_POLL="${FIVEDIVE_FORGE_MERGE_POLL:-on}"


# DIVE-4833 — the approval offer's clock. One pass per tick over gates whose
# `need_expires_at` has passed, resolving each through the SAME `_gate_expire_due`
# the answer path calls. Deliberately not its own UPDATE: two writers for one
# transition is how the sweep and the verb come to disagree about what a timeout
# records, and the audit row is the thing an operator reads afterwards.
#
# BOUNDED BY THE PREDICATE, not by a throttle written here: `_GATE_EXPIRED_SQL`
# stops matching a row the moment it is resolved, so each gate is read once ever.
_hb_gate_expire_sweep() {
  declare -F _gate_expire_due >/dev/null 2>&1 || return 0
  local row id ident n=0
  while IFS= read -r row; do
    [[ -n "$row" ]] || continue
    id="${row%%|*}"; ident="${row#*|}"
    _gate_expire_due "$id" "$ident" && n=$((n+1))
  done < <(db "SELECT id||'|'||COALESCE(ident,'DIVE-'||id) FROM tasks WHERE ${_GATE_EXPIRED_SQL};" 2>/dev/null)
  (( n > 0 )) && _hb_log "[gate-expire] resolved ${n} expired approval offer(s) as not-approved (DIVE-4833)"
  return 0
}

# DIVE-7120 — the merge tick lives in the devteam plugin with the merge rail it
# reuses; the heartbeat only calls it, and a box without the plugin skips it.
_hb_merge_tick_sweep() {
  declare -F _merge_tick_sweep >/dev/null 2>&1 || return 0
  _merge_tick_sweep
}

_hb_forge_merge_sweep() {
  [[ "$_HB_FORGE_MERGE_POLL" == "on" || "$_HB_FORGE_MERGE_POLL" == "1" ]] || return 0
  # The probe and the recorder live in src/task/delivery.sh, later in the bundle.
  # ~10 harnesses drive this tick with only cmd_heartbeat.sh sourced, and a box
  # mid-self-update can hold a partial tree. Degrade to a no-op — but SAY SO:
  # a silent skip here is indistinguishable from "nothing had merged", which is
  # the exact failure class DIVE-2003 measured one sweep over.
  #
  # DIVE-7244: since DIVE-6938 those helpers live in the devteam plugin, so a box
  # WITHOUT the plugin is a third cause, and on it the absence IS the answer: skip
  # quietly, as _hb_merge_tick_sweep does. A plugin that is installed but refused
  # at load keeps the loud line and says why, or it reads like the normal state.
  if ! declare -F _merge_landed_probe      >/dev/null 2>&1 \
     || ! declare -F _task_merge_landed_record >/dev/null 2>&1 \
     || ! declare -F _gate_slug_from_url   >/dev/null 2>&1; then
    if declare -F _devteam_init >/dev/null 2>&1; then
      (( ${_DEVTEAM_INIT_DONE:-0} )) || _devteam_init
      # A box without the plugin has NONE of the three; one present is a partial tree.
      [[ "$_DEVTEAM_WHY" == "not installed" ]] \
        && ! declare -F _merge_landed_probe >/dev/null 2>&1 \
        && ! declare -F _task_merge_landed_record >/dev/null 2>&1 \
        && ! declare -F _gate_slug_from_url >/dev/null 2>&1 \
        && return 0
      _hb_log "[forge-merge] the merge-landing helpers are not loaded in this context; sweep did NOT run (devteam: ${_DEVTEAM_WHY:-loaded but helpers missing}) — no row was read and nothing was written (this is not 'nothing had merged')"
      return 0
    fi
    _hb_log "[forge-merge] the merge-landing helpers are not loaded in this context; sweep did NOT run — no row was read and nothing was written (this is not 'nothing had merged')"
    return 0
  fi
  # DIVE-9281: the sweep itself is the devteam plugin's (core/task/delivery.sh).
  # A plugin older than this 5dive has the helpers above and not the sweep.
  if ! declare -F _forge_merge_sweep >/dev/null 2>&1; then
    _hb_log "[forge-merge] the devteam plugin is older than this 5dive (no _forge_merge_sweep); sweep did NOT run — upgrade it: sudo 5dive plugin upgrade devteam@5dive-plugins"
    return 0
  fi
  _forge_merge_sweep
}

# CNCL-12: the recurring rot-triage scan. A tier-2 gate left unanswered 48h+ gets a council
# convene that ONLY re-briefs it sharper for the human — it NEVER clears a tier-2 gate (the
# fail-closed rule lives in the pure mapper + a belt-and-suspenders check in `council rot-triage`).
# DEFAULT OFF: a live convene injects into seat sessions, so this stays gated on an explicit
# COUNCIL_ROT_TRIAGE=on opt-in AND a seeded genesis, until main's CNCL-7 live-dispatch window.
# Throttled to once/6h fleet-wide so the same backlog isn't re-convened every wake.
# DIVE-4893: the council is a plugin now, so the sweep reaches it over the CLI and is a no-op on a
# box without it — checked BEFORE the throttle stamp, so installing the plugin later is not
# pre-empted by a sweep that never ran.
_HB_COUNCIL_ROT="${COUNCIL_ROT_TRIAGE:-off}"
_hb_council_rot_sweep() {
  [[ "$_HB_COUNCIL_ROT" == "on" || "$_HB_COUNCIL_ROT" == "1" ]] || return 0
  [[ -f "${STATE_DIR}/council/genesis.json" ]] || return 0   # no seeded council -> nothing to convene
  _plugin_verb_is_ours council || return 0   # no council plugin of 5dive's -> nothing to convene
  # Fleet-wide throttle: skip if a rot sweep ran within the last 6h.
  local last; last="$(db "SELECT value FROM task_prefs WHERE key='council_rot_swept_at';" 2>/dev/null)"
  if [[ -n "$last" ]]; then
    local recent; recent="$(db "SELECT CASE WHEN $(sqlq "$last") > datetime('now','-6 hours') THEN 1 ELSE 0 END;" 2>/dev/null)"
    [[ "$recent" == "1" ]] && return 0
  fi
  db "INSERT INTO task_prefs (key,value) VALUES ('council_rot_swept_at', datetime('now'))
        ON CONFLICT(key) DO UPDATE SET value=datetime('now');" 2>/dev/null || true
  # The plugin owns the convene + the never-clear guarantee; JSON output kept quiet.
  local n; n="$(JSON_MODE=1 _constitution_council rot-triage --all --older-than-hours=48 2>/dev/null | jq -r '.data.count // 0' 2>/dev/null)" || n=0
  [[ "$n" =~ ^[0-9]+$ ]] && (( n > 0 )) && _hb_log "[council-rot] re-briefed ${n} stale tier-2 gate(s) (none cleared)"
  return 0
}

# DIVE-1416: fleet-stall self-heal, gaps #2 and #3 (gap #1 is _hb_blocked_sweep
# above; DIVE-1415 extended it to every terminal close, not just done/cancel).
# DOGFOOD INCIDENT 2026-07-17: the fleet sat ~100% idle ~3h while actionable
# v0.10 work was stranded, and NOTHING self-corrected or alarmed — supervisor
# read "15 healthy / 0 stuck" because "idle while work sits open" wasn't a
# signal it modeled. Three isolated, independently-throttled passes, same
# `|| _hb_log` isolation contract as every other tick sweep:
#
#  (a) GAP#2 — surface a stale maker->verifier delivery. `_task_route_to_verifier`
#      re-queues the task as the verifier's own todo, which the verifier's
#      heartbeat wake normally picks up — but when that doesn't happen (verifier
#      not enrolled, its everyMin hasn't elapsed yet, wake skipped, wrong
#      channel…) the delivered work sits invisible with no independent signal.
#      Flag once per delivery (handoff_stale_pinged_at, reset on every fresh
#      handoff by _task_route_to_verifier) once it's sat past
#      _HB_VERIFY_STALE_MIN unacknowledged — ping BOTH the verifier (so they can
#      act) and main (so a human-visible trail exists even if the verifier is
#      itself unreachable).
#
#  (b) GAP#3 core — fleet-idle-while-actionable-work-is-open alarm. Zero agents
#      in_progress AND zero running loops (fleet-wide "nobody is doing
#      anything") while >=1 todo task sits assigned to someone, or >=1
#      fleet-actionable human gate sits open, is EXACTLY the incident: dead air
#      that reads as healthy. A gate only counts here if it's tier<=1 (an agent
#      can clear it — genuinely stranded) or never surfaced to the human at all
#      — a PINGED tier-2 gate awaiting the human overnight is legitimately
#      idle, not stranded, and must not re-alarm every cycle (that's the
#      idle-night alert-fatigue class this design already killed once).
#      Tracks how long the condition has persisted in task_prefs
#      (stall_first_seen_at) and only alarms once it's held for
#      _HB_STALL_MIN_MINUTES (the "K min" in the design) — a single idle tick
#      between tasks is normal, not a stall. Re-alarms every
#      _HB_STALL_MIN_MINUTES while it persists (never silent), clears its
#      tracking the moment the fleet is busy again or the backlog clears.
#
#  (c) GAP#3 canary — pinger liveness. DIVE-1434: the gate-ping TTL reminder
#      batch (the T2 pass in _hb_gate_ttl_sweep above) silently stopped writing
#      gate_pinged_at fleet-wide and nothing noticed for days. This check is
#      DELIBERATELY independent of that pass's own code path — a canary that
#      shares the suspect logic can go dark with it. It recomputes, from
#      scratch, whether any gate is eligible for a ping right now (same
#      staleness shape the reminder pass uses, given 30m grace past the 72h
#      mark so a brand-new eligibility isn't a false trip) and compares against
#      the fleet-wide MAX(gate_pinged_at). Eligible gates existing while no ping
#      has landed in over an hour means the batch looks dead — alarm main,
#      throttled to avoid re-alarming every tick while it stays broken.
# DIVE-2122 — READ THE ARTIFACT, NOT A PROXY FOR IT.
#
# The gap#3 alarm below asserts "nothing is self-correcting" on the strength of
# tasks.status='in_progress' == 0. That is a PROXY for "an agent is doing work", and
# it is wrong in exactly the productive case. Measured 2026-07-26 20:06, when the
# alarm fired while the fleet was working: 257 agent commands in the preceding ten
# minutes (dev 112, main 42, olivia 38, marketing 25, codex 20, community 10,
# creative 10), dev running `gh pr` seconds before the alert, 12 tasks closed in 3h,
# all 10 units active. dev's last `task start` was SEVEN AND A HALF HOURS earlier.
# Agents do substantial work without ever holding a row in in_progress: builders work
# in worktrees against a branch, a delivered maker->verifier task sits at status=todo
# assigned to the VERIFIER, and verification / wiki compiles / review / inter-agent
# exchange never touch task status at all. So in_progress==0 means "nobody used the
# task verb recently", which is not the claim the alert makes.
# This is the fifth recorded instance of the same false positive (2026-07-19, 07-21,
# 07-22 x2, 07-26); the takeaway was written down after the third and never built.
#
# WHY THIS PROBE AND NOT THE OBVIOUS ONES — both alternatives were measured and both
# would have SILENCED the detector, which is far worse than the false positive it
# fixes (a noisy alarm is visible; a dead one is not):
#   * session-transcript mtime — the heartbeat NUDGES agents during a genuine stall,
#     and a nudge appends to the transcript. Freshness would be manufactured by the
#     very condition we are trying to detect.
#   * raw command count from the sudo journal — ~90% of it is automated polling. In a
#     20-minute sample: 140 `5dive task coordinator`, 20 `task inbox`, 20 `agent
#     info`, 22 `tmux has-session`, 18 `capture-pane`, 20 codex version probes. A
#     dead fleet still emits all of it, so any threshold over raw volume reads busy
#     forever. Excluding the pollers needs a hand-maintained allowlist that nobody
#     owns and that rots toward "everything looks busy" — the DIVE-2118 shape, a rule
#     whose performance half has no owner.
# `_hb_agent_idle` is the existing, already-maintained read of the actual artifact:
# the agent session itself (native runtime state where available, pane-stability plus
# a per-runtime composer marker otherwise). Reusing it means this probe cannot drift
# away from the fleet's own notion of busy.
#
# COST is paid only when the alarm would otherwise fire (rare, and throttled to once
# per _HB_STALL_MIN_MINUTES): a pane probe samples twice _HB_IDLE_SAMPLE_SEC apart.
# It early-exits on the first ACTIVE agent, so the common false-positive path is one
# probe, not eleven.
#
# Sets _HB_ACT_{CHECKED,ACTIVE,IDLE,BLOCKED,UNKNOWN} and _HB_ACT_{ACTIVE,BLOCKED}_NAMES.
# UNKNOWN is a THIRD state and is never folded into idle: an uncapturable pane did
# not prove the agent idle, and an alert that cannot tell "measured idle" from "could
# not measure" is asserting something it never measured.
_HB_ACT_CHECKED=0; _HB_ACT_ACTIVE=0; _HB_ACT_IDLE=0; _HB_ACT_BLOCKED=0; _HB_ACT_UNKNOWN=0
_HB_ACT_ACTIVE_NAMES=""; _HB_ACT_BLOCKED_NAMES=""
_hb_fleet_activity_probe() {
  local stop_on_active="${1:-1}" reg name rc
  _HB_ACT_CHECKED=0; _HB_ACT_ACTIVE=0; _HB_ACT_IDLE=0; _HB_ACT_BLOCKED=0; _HB_ACT_UNKNOWN=0
  _HB_ACT_ACTIVE_NAMES=""; _HB_ACT_BLOCKED_NAMES=""
  reg=$(registry_read 2>/dev/null) || reg=""
  [[ -n "$reg" ]] || return 0
  # DIVE-7684: ENABLED seats only — the same filter _hb_free_agents uses. A
  # disabled seat has no pane, so it read UNMEASURABLE on every probe and pinned
  # the headline at "possible fleet-stall (UNPROVEN)" on any box that kept one
  # (chill-gorge: 8 disabled of 12). An unmeasured ENABLED seat is still a
  # question (DIVE-2244); a seat the heartbeat never wakes is not in the fleet.
  for name in $(jq -r '.agents | to_entries[] | select(.value.heartbeat != null and ((.value.heartbeat.enabled // false) == true)) | .key' <<<"$reg" 2>/dev/null); do
    _HB_ACT_CHECKED=$((_HB_ACT_CHECKED + 1))
    _hb_agent_idle "$name" >/dev/null 2>&1; rc=$?
    case "$rc" in
      0) _HB_ACT_IDLE=$((_HB_ACT_IDLE + 1)) ;;
      1) _HB_ACT_ACTIVE=$((_HB_ACT_ACTIVE + 1))
         _HB_ACT_ACTIVE_NAMES="${_HB_ACT_ACTIVE_NAMES:+${_HB_ACT_ACTIVE_NAMES},}${name}"
         (( stop_on_active )) && return 0 ;;
      # A BLOCKED agent (permission/usage dialog) is not idle and not working — it is
      # the actual root in two of the recorded recurrences, so it is counted and named
      # rather than silently bucketed with idle.
      3) _HB_ACT_BLOCKED=$((_HB_ACT_BLOCKED + 1))
         _HB_ACT_BLOCKED_NAMES="${_HB_ACT_BLOCKED_NAMES:+${_HB_ACT_BLOCKED_NAMES},}${name}" ;;
      *) _HB_ACT_UNKNOWN=$((_HB_ACT_UNKNOWN + 1)) ;;
    esac
  done
  return 0
}

# _hb_free_agents — the agents the BOARD can already see are free, one per line.
#
# "Free" is two facts we hold, not an inference from silence: the registry says the
# agent has heartbeat config and it is ENABLED, and the task store says it holds no
# in_progress standard row. Deterministically ordered (LC_ALL=C sort) so the
# reassignment target a stalled row gets is reproducible and gradeable rather than
# whatever jq happened to emit first.
#
# FAIL-CLOSED ON AN UNREADABLE REGISTRY, and that is the whole reason this is a
# function with an exit code instead of an inline jq. registry_read() collapses "no
# registry file", "unreadable (perms/IO)" and "genuinely empty fleet" onto
# {"agents":{}} — indistinguishable. An empty list is NOT a harmless no-op for the
# only caller: it is precisely the input that sends the escalation ladder to its
# CANCEL rung. So this uses registry_read_checked and propagates its non-zero, and
# the caller skips the tick entirely rather than closing a live row on evidence it
# never actually had.
_hb_free_agents() {
  local reg name busy
  reg=$(registry_read_checked 2>/dev/null) || return $?
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    busy=$(db "SELECT COUNT(*) FROM tasks
               WHERE kind='standard' AND status='in_progress'
                 AND assignee=$(sqlq "$name");" 2>/dev/null || echo 1)
    # A failed/garbled count reads as BUSY, never as free — the cost of wrongly
    # calling an agent busy is that this row waits one more tick; the cost of
    # wrongly calling one free is handing it work it cannot take.
    [[ "$busy" =~ ^[0-9]+$ ]] || busy=1
    (( busy == 0 )) && printf '%s\n' "$name"
  done < <(jq -r '.agents | to_entries[]
                  | select(.value.heartbeat != null and ((.value.heartbeat.enabled // false) == true))
                  | .key' <<<"$reg" 2>/dev/null | LC_ALL=C sort)
  return 0
}

_hb_stall_sweep() {
  # (a) GAP#2 — surface stale maker->verifier deliveries.
  #
  # DIVE-2196: a row BLOCKED on an unanswered human gate is excluded. 'blocked' is
  # not in ('done','cancelled'), so such a row used to pass the filter and get
  # nagged — but the wait there is on a HUMAN, not on the verifier, and the remedy
  # this ping prescribes is the harmful action: on a maker->verifier task the
  # verifier's ACK *is* the close, so "run task start then task done/task reject"
  # asks them to resolve a pending human gate by side effect. Fired live on
  # DIVE-2146, whose gate asked lodar to choose between leaving it open and closing
  # it as delivered — i.e. the nag pushed option B in a question nobody had
  # answered. The gate-live predicate matches the one inbox/show/park use
  # (need_type set AND not yet answered; status is already constrained above).
  # An ANSWERED gate does not exclude: the wait is back on the verifier.
  # (gap#3's stranded_todo below keeps its own predicate — it counts status='todo'
  # rows, and a gate-blocked row is 'blocked'; open gates are counted by open_gates,
  # where a pinged tier-2 gate is deliberately PARKED rather than stranded.)
  local vrow vid vident vfier vdelivered vmins
  while IFS= read -r vrow; do
    [[ -n "$vrow" ]] || continue
    IFS=$'\x1f' read -r vid vident vfier vdelivered <<<"$vrow"
    [[ -n "$vid" && -n "$vfier" ]] || continue
    vmins=$(( ($(date -u +%s) - $(date -u -d "$vdelivered" +%s 2>/dev/null || date -u +%s)) / 60 ))
    # DIVE-4826 removed the SECOND-SEAT SEND that used to fire here, to the
    # VERIFIER itself:
    #
    #   _A2A_GUARD="task:<ident>:<vfier>:verifier_unacked" \
    #   cmd_send "$vfier" "📥 <ident> was delivered to you for review <n>m ago
    #                      and is still unacknowledged — run 5dive task start…"
    #
    # IT IS REDUNDANT BY CONSTRUCTION, not merely noisy. The row this query
    # selects is `status NOT IN ('done','cancelled') AND assignee=verifier`,
    # which is exactly the predicate `_hb_pick_tasks` dispatches on — so the
    # dispatcher already wakes that seat onto that row at its next idle. And the
    # send could never BEAT that wake: it is spooled (DIVE-4214) and
    # `a2a_queue_flush_one` drains only when `_hb_agent_idle` says the seat is
    # idle, i.e. at the moment of that same dispatch or later. So what landed was
    # a second `type=user` turn repeating what the /goal on the same idle had
    # already said. Measured 2026-09-15..22: 42 rows stamped here in 7d (all of
    # them one verifier), 68 user-turns carrying this text in that seat's
    # transcripts — it re-fires on every re-delivery of the same row. What it
    # actually measured was a verifier grading serially, which is DIVE-4825's
    # row, not a lost hand-off.
    #
    # DIVE-4206 had already deleted the ops COPY of this line on this same
    # argument ("the VERIFIER is pinged directly on the line above") — that line
    # was this one, and the argument finishes here.
    #
    # NOT DELETED, deliberately: the `handoff_stale_pinged_at` stamp and the
    # ledger line below. The board keeps rendering the stall, `task ls` and the
    # digest keep reading it, and `_a2a_guard_holds`' `verifier_unacked` clause
    # (cmd_agent_runtime.sh) stays — the guard classes are a vocabulary, and this
    # one keeps its harness. Only the live turn is gone.
    #
    # THE ONE CASE THIS WOULD HAVE COVERED ALONE is a verifier seat with no
    # dispatcher (`heartbeat.enabled` not true), where no wake follows. Not built:
    # no verifier seat on any fleet runs without the dispatcher, and a fallback
    # send guarded on a condition that never holds is a rail nobody can grade.
    #
    # DIVE-4206 removed the third-seat COPY that used to fire here:
    #
    #   cmd_send ops "📥 Delivered-awaiting-verifier: <ident> handed to '<vfier>'
    #                 <n>m ago, still unacknowledged"
    #
    # Measured in ops's session log, 2026-09-08..09: 295 of these in two days,
    # none of them ops's move. Delivery is tmux send-keys into the live pane
    # (src/cmd_agent_runtime.sh), so each one becomes ops's NEXT USER TURN in the
    # middle of whatever row it is working -- and this repo's own a2a rule is
    # that a message costs the recipient a re-investigation, not its bytes. Two
    # readers, and neither one needed the copy: the VERIFIER is pinged directly
    # on the line above (which is the seat that can act), and anyone auditing
    # the queue reads the BOARD, where handoff_stale_pinged_at is stamped on the
    # next line and `task ls` renders the row's state. lodar, 2026-09-10 04:57:
    # ops "by design is constantly bombarded by incoming a2a from other agents".
    #
    # This deletes the COPY, not the surfacing: the ping, the stamp and the
    # ledger line below are all unchanged, so nothing that was visible becomes
    # invisible -- it stops being visible IN A THIRD SEAT'S TURN.
    db "UPDATE tasks SET handoff_stale_pinged_at=datetime('now') WHERE id=${vid};"
    _hb_log "[stall-sweep] ${vident} delivered->${vfier} unacked ${vmins}m -> surfaced"
  done < <(db "SELECT id||x'1f'||COALESCE(ident,'DIVE-'||id)||x'1f'||verifier||x'1f'||handoff_delivered_at
               FROM tasks
               WHERE verifier IS NOT NULL AND maker_agent IS NOT NULL
                 AND assignee=verifier AND status NOT IN ('done','cancelled')
                 AND handoff_ack_at IS NULL AND handoff_stale_pinged_at IS NULL
                 AND handoff_delivered_at IS NOT NULL
                 AND NOT (need_type IS NOT NULL AND need_answered_at IS NULL)
                 AND NOT (${_TASKS_TFV_SQL})
                 AND handoff_delivered_at <= datetime('now','-${_HB_VERIFY_STALE_MIN} minutes');")

  # (a2) DIVE-2693 — a materialized RECURRING instance that was never STARTED.
  #
  # WHY THIS IS NOT COVERED BY (a) ABOVE, which is the whole reason it needed its
  # own predicate: gap#2 keys on handoff_delivered_at, and a plain never-started
  # todo has none — it was never delivered to anyone, it was simply never picked
  # up. The two stall shapes are disjoint and a query for one cannot see the other.
  #
  # WHY IT MATTERS MORE THAN ONE LATE TASK: the materializer is skip-if-open, so
  # while an instance sits open the template's NEXT slot is suppressed. One
  # unworked instance therefore does not delay a beat, it DELETES every subsequent
  # occurrence of it for as long as it sits. Measured twice on DIVE-1237: DIVE-2026
  # ate 07-27..07-28, DIVE-2403 ate 07-31..08-04 (five slots, nothing shipped).
  #
  # WHY IT STAYED INVISIBLE BOTH TIMES: the downstream producer's own precondition
  # check absorbs the stall correctly — it declines to activate, so nothing errors
  # and the only symptom is a green-looking no-op a day or two later. A fault whose
  # recovery is clean is a fault nobody reports.
  #
  # NOT KEYED TO ANY IDENT. DIVE-1237 is only where we noticed it; the defect is a
  # property of skip-if-open dedup on ANY template, and DIVE-1155/DIVE-1236 sit on
  # the same mechanism and would fail identically and just as quietly.
  local rrow rid rident rasg rcreated rtmpl rpol rhours rsupp rsupp_main
  while IFS= read -r rrow; do
    [[ -n "$rrow" ]] || continue
    IFS=$'\x1f' read -r rid rident rasg rcreated rtmpl rpol <<<"$rrow"
    [[ -n "$rid" ]] || continue
    rhours=$(( ($(date -u +%s) - $(date -u -d "$rcreated" +%s 2>/dev/null || date -u +%s)) / 3600 ))
    # DIVE-2272: this notice's whole urgency claim — "the next slot is suppressed,
    # so the beat is not late, it is NOT HAPPENING" — is only true under
    # skip-if-open. On an on_overlap='spawn' template later slots keep firing, so
    # asserting suppression there would be an instrument reporting a cause it did
    # not observe (the DIVE-2273 defect class, one layer out). The row is still
    # worth surfacing — a never-started instance is a real stall, and under spawn
    # it also counts toward the bound that will eventually suppress the beat —
    # but it must be described as what it is.
    if [[ "$rpol" == "spawn" ]]; then
      rsupp="Later slots are still firing (${rtmpl} is on-overlap=spawn), so the beat is LATE, not stopped — but this row counts toward the overlap bound, and once the bound is reached the beat suppresses like any other."
      rsupp_main="template ${rtmpl} is on-overlap=spawn so the beat is still firing, but this row counts toward the bound that suppresses it (DIVE-2272)"
    else
      rsupp="While it sits open the schedule's next slot is SUPPRESSED (skip-if-open), so the beat is not late, it is not happening."
      rsupp_main="every slot since is suppressed by skip-if-open (DIVE-2693)"
    fi
    if [[ -n "$rasg" ]]; then
      ( _5DIVE_SYSTEM_NOTICE=1 cmd_send "$rasg" --from="task-engine" \
          --message="⏳ ${rident} is a RECURRING instance you have never started — ${rhours}h old. ${rsupp} Work it or close it: \`5dive task start ${rident}\`, or \`5dive task cancel ${rident} --result=...\` to let the schedule re-fire." ) >/dev/null 2>&1 || true
    fi
    # DIVE-2853: NAME whether the addressee could even act, instead of leaving it to
    # be inferred from another day of silence. An assignee already holding an
    # in_progress row is the shape that produced the 28h non-response on DIVE-2694:
    # under a single-task goal, taking this row would break an explicit instruction,
    # so the notice is misaddressed at SEND time and no re-ping can fix it. Reported
    # here (not acted on) because the remedy is the ladder's second rung below —
    # holding a row's original assignee for one window is deliberate, and 'busy now'
    # is not yet evidence of a stall that needs hands changed.
    local rbusy
    rbusy=$(db "SELECT COALESCE(ident,'DIVE-'||id) FROM tasks
                WHERE kind='standard' AND status='in_progress'
                  AND assignee=$(sqlq "${rasg:-}") ORDER BY id LIMIT 1;" 2>/dev/null || echo "")
    # DIVE-4826: batched. The ASSIGNEE-addressed send above is unchanged — that is
    # the seat that can act. This one is ops's situational copy, and the DIVE-2853
    # ladder (which reassigns/cancels) is separate code that keeps firing per tick.
    _hb_ops_digest_note "recurring-stall" "${rident}" \
        "⏳ Recurring beat stalled: ${rident} (from template ${rtmpl}) has sat todo and never-started for ${rhours}h, assignee '${rasg:-unassigned}'${rbusy:+ — who is OCCUPIED on ${rbusy}, so this notice may be undeliverable-in-effect (a goal-fenced assignee cannot take a second row)} — ${rsupp_main}. If it is still unstarted in ${_HB_RECURRING_ESCALATE_HOURS}h the ladder reassigns or cancels it (DIVE-2853)."
    db "UPDATE tasks SET recurring_stall_pinged_at=datetime('now') WHERE id=${rid};"
    _hb_log "[recurring-stall] ${rident} never-started ${rhours}h (template ${rtmpl}) -> surfaced"
  done < <(db "SELECT t.id||x'1f'||COALESCE(t.ident,'DIVE-'||t.id)||x'1f'||COALESCE(t.assignee,'')||x'1f'||t.created_at||x'1f'||COALESCE(p.ident,'DIVE-'||t.from_template_id)||x'1f'||COALESCE(p.on_overlap,'skip')
               FROM tasks t LEFT JOIN tasks p ON p.id=t.from_template_id
               WHERE t.kind='standard' AND t.from_template_id IS NOT NULL
                 AND t.status='todo' AND t.started_at IS NULL
                 AND t.recurring_stall_pinged_at IS NULL
                 AND NOT (t.need_type IS NOT NULL AND t.need_answered_at IS NULL)
                 AND t.parked_at IS NULL
                 AND t.created_at <= datetime('now','-${_HB_RECURRING_STALL_HOURS} hours');")

  # (a3) DIVE-2853 — the SECOND RUNG, on a row (a2) already surfaced and that is
  # still todo-and-never-started a full window later.
  #
  # WHY A LOUDER OR REPEATED NOTICE CANNOT BE THIS RUNG. (a2)'s single notice is
  # addressed to the row's assignee — i.e. to the one party whose not picking the
  # row up IS the observed fault. Measured on DIVE-2694: flagged on time
  # (recurring_stall_pinged_at 2026-08-05 04:00:08, exactly once, correctly), then
  # sat unstarted another 28h. The cause was NOT a missed message. dev had the
  # message, replied to it, and was mid-delivery on DIVE-2801 under a single-task
  # goal — STRUCTURALLY BARRED from starting a second row. A fence outlives every
  # re-ping, so volume at that same addressee is a guaranteed no-op and the row
  # stays dark for as long as the other goal runs.
  #
  # SO THIS RUNG CHANGES HANDS INSTEAD OF RAISING VOLUME:
  #   1. reassign to an agent the board can see is FREE (_hb_free_agents), the
  #      template's creator first when they are free — that is who owns the beat's
  #      inputs and who unstuck it by hand both previous times;
  #   2. if nobody is free, CANCEL with a written reason so the template re-fires.
  #
  # WHY CANCEL IS THE FALLBACK AND NOT A 'blocked' PARK, which is the posture used
  # for a reaped in_progress row a few hundred lines up: skip-if-open counts EVERY
  # instance with status NOT IN ('done','cancelled'), so 'blocked' would keep
  # suppressing later slots — it renames the outage instead of ending it. Cancel is
  # also the documented manual unstick (main did exactly this on the DIVE-2237 sweep
  # and on DIVE-2403), and it never runs with an empty result: the reason is written
  # into the row, and the old assignee is told in the same breath, so a cancel here
  # is never indistinguishable from the beat having never fired.
  #
  # ONCE PER INSTANCE (recurring_stall_escalated_at), so a reassignment cannot
  # thrash a row around a fleet — and if the NEW hands do not start it either, the
  # next window's rung is the cancel, which is what actually restores the beat.
  local erow eid eident easg etmpl etcreator ehours ever ecand etarget epol esupp
  local efree="" efree_read=0 efree_ok=0 ecancel_reason emsg
  while IFS= read -r erow; do
    [[ -n "$erow" ]] || continue
    IFS=$'\x1f' read -r eid eident easg etmpl etcreator ehours ever epol <<<"$erow"
    # DIVE-2272: every message and the cancel REASON below justify themselves with
    # "skip-if-open suppresses the later slots". On an on_overlap='spawn' template
    # that premise is false — later slots keep firing — so the same sentence would
    # be a fabricated cause. The ladder's ACTION is deliberately unchanged for both
    # policies (a never-started row is a stall either way, and under spawn it still
    # consumes the bound), but what the record CLAIMS about the beat must match what
    # the scheduler actually does.
    if [[ "$epol" == "spawn" ]]; then
      esupp="the beat's later slots are still firing (on-overlap=spawn), but this row consumes one of the template's bounded overlap slots"
    else
      esupp="the beat's later slots are SUPPRESSED while it sits open (skip-if-open)"
    fi
    [[ -n "$eid" ]] || continue
    if (( efree_read == 0 )); then
      efree_read=1
      if efree=$(_hb_free_agents); then
        efree_ok=1
      else
        _hb_log "[recurring-escalate] registry unreadable — escalation SKIPPED this tick; no row was reassigned or cancelled on an unread fleet"
      fi
    fi
    (( efree_ok )) || break

    etarget=""
    while IFS= read -r ecand; do
      [[ -n "$ecand" ]] || continue
      # The current assignee is not a target: handing the row back to the addressee
      # that already had a full window with it is the no-op this rung exists to stop.
      [[ -n "$easg" && "$ecand" == "$easg" ]] && continue
      # DIVE-3097: nor is this row's own verifier. This ladder is a raw
      # reassignment with no maker/grader check of its own — the row is still
      # todo/never-started (no maker_agent, no delivery), so landing the
      # verifier here as the new assignee would manufacture the exact
      # assignee==verifier, no-handoff-ever-recorded shape DIVE-2899 named,
      # except this time self-inflicted by the heartbeat rather than a human
      # flag combo. Same "don't create it fresh" scope as the rest of DIVE-3097
      # — a row where this already happened before the fix is not touched here.
      [[ -n "$ever" && "$ecand" == "$ever" ]] && continue
      if [[ -n "$etcreator" && "$ecand" == "$etcreator" ]]; then etarget="$ecand"; break; fi
      [[ -z "$etarget" ]] && etarget="$ecand"
    done <<<"$efree"

    if [[ -n "$etarget" ]]; then
      db "UPDATE tasks SET assignee=$(sqlq "$etarget"), recurring_stall_escalated_at=datetime('now'),
                           updated_at=datetime('now')
          WHERE id=${eid} AND status='todo' AND started_at IS NULL;" 2>/dev/null || true
      ( _5DIVE_SYSTEM_NOTICE=1 cmd_send "$etarget" --from="task-engine" \
          --message="🔁 ${eident} (recurring beat from template ${etmpl}) has been REASSIGNED to you: it sat never-started for ${ehours}h with '${easg:-unassigned}', who was surfaced once and could not take it. ${esupp^}. \`5dive task start ${eident}\`, or \`5dive task cancel ${eident} --result=...\` if it is genuinely not workable, which lets the schedule re-fire." ) >/dev/null 2>&1 || true
      if [[ -n "$easg" ]]; then
        ( _5DIVE_SYSTEM_NOTICE=1 cmd_send "$easg" --from="task-engine" \
            --message="🔁 ${eident} has been moved OFF you to '${etarget}' — it was never started ${ehours}h after being flagged, and ${esupp}. Nothing for you to do; if you were about to start it, say so to ${etarget} rather than both starting it." ) >/dev/null 2>&1 || true
      fi
      _hb_escalate "recurring-escalate" "${eident}" "recurring-escalate" \
          "🔁 Recurring-stall ESCALATED: ${eident} (template ${etmpl}) reassigned '${easg:-unassigned}' -> '${etarget}' after ${ehours}h unstarted past its flag — a re-ping to the original assignee cannot clear a goal-fenced one, so the ladder changes hands (DIVE-2853)." \
        "$(_hb_ops_recipient)" || :
      ledger_emit "task.recurring_stall_escalated" ident="$eident" task_id="$eid" \
        actor="task-engine" authority="heartbeat" \
        detail="reassigned ${easg:-unassigned}->${etarget} after ${ehours}h never-started (template ${etmpl})" || true
      _hb_log "[recurring-escalate] ${eident} ${ehours}h unstarted -> reassigned ${easg:-unassigned} -> ${etarget}"
    else
      ecancel_reason="auto-cancelled by the recurring-stall ladder (DIVE-2853): materialized from template ${etmpl}, never started, surfaced once to '${easg:-unassigned}' and still unstarted ${ehours}h later, and no free agent was available to take it. Cancelled rather than left open BECAUSE ${esupp} — the schedule re-fires on its next slot. Not a judgement that the work is unwanted."
      db "UPDATE tasks SET status='cancelled', done_at=datetime('now'), updated_at=datetime('now'),
                           result=$(sqlq "$ecancel_reason"), recurring_stall_escalated_at=datetime('now')
          WHERE id=${eid} AND status='todo' AND started_at IS NULL;" 2>/dev/null || true
      # DIVE-5852: a watched instance (`task watch`) closed by this ladder still wakes its watcher.
      declare -F _task_tell_filer >/dev/null && { _task_tell_filer "$eid" cancel || true; }
      emsg="🗑 ${eident} (recurring beat from template ${etmpl}) was AUTO-CANCELLED after sitting never-started ${ehours}h past its stall flag, with no free agent to hand it to. The reason is written into the row's result; the template re-fires on its next slot (${esupp})."
      if [[ -n "$easg" ]]; then
        ( _5DIVE_SYSTEM_NOTICE=1 cmd_send "$easg" --from="task-engine" --message="$emsg If you still want this instance, the next materialization is yours to start on time — or reply to say the row should not be assigned to you." ) >/dev/null 2>&1 || true
      fi
      _hb_escalate "recurring-escalate" "${eident}" "recurring-escalate" "$emsg No free agent existed at escalation time, so reassignment had nowhere to go (DIVE-2853)." \
        "$(_hb_ops_recipient)" || :
      ledger_emit "task.recurring_stall_escalated" ident="$eident" task_id="$eid" \
        actor="task-engine" authority="heartbeat" \
        detail="auto-cancelled after ${ehours}h never-started, no free agent (template ${etmpl})" || true
      _hb_log "[recurring-escalate] ${eident} ${ehours}h unstarted, no free agent -> auto-cancelled so template ${etmpl} re-fires"
    fi
  done < <(db "SELECT t.id||x'1f'||COALESCE(t.ident,'DIVE-'||t.id)||x'1f'||COALESCE(t.assignee,'')||x'1f'||COALESCE(p.ident,'DIVE-'||t.from_template_id)||x'1f'||COALESCE(p.created_by,'')||x'1f'||CAST((julianday('now')-julianday(t.created_at))*24 AS INTEGER)||x'1f'||COALESCE(t.verifier,'')||x'1f'||COALESCE(p.on_overlap,'skip')
               FROM tasks t LEFT JOIN tasks p ON p.id=t.from_template_id
               WHERE t.kind='standard' AND t.from_template_id IS NOT NULL
                 AND t.status='todo' AND t.started_at IS NULL
                 AND t.recurring_stall_pinged_at IS NOT NULL
                 AND t.recurring_stall_escalated_at IS NULL
                 AND NOT (t.need_type IS NOT NULL AND t.need_answered_at IS NULL)
                 AND t.parked_at IS NULL
                 AND t.recurring_stall_pinged_at <= datetime('now','-${_HB_RECURRING_ESCALATE_HOURS} hours');")

  # (a4) DIVE-2207 — gap#2's SECOND predicate: a delivery whose blocking gate has
  # since been ANSWERED.
  #
  # WHY (a) ABOVE CANNOT SEE THIS, which is the whole reason it needs its own
  # predicate rather than a widened one. (a) carries `handoff_ack_at IS NULL`, and
  # DIVE-2196 correctly excludes gate-blocked rows from it. But the ack has more
  # than one writer: any verifier who ran `task start` and THEN hit the blocker has
  # already stamped it. So the moment the human answers and the wait comes back to
  # the verifier, (a) is permanently blind to that row — not throttled, structurally
  # excluded. Measured on the live board 2026-07-28: the clean population (gate
  # answered at or after handoff_delivered_at) is 20 rows; 17 were graded inside the
  # hour, 2 took 1-6h, one took over 24h. It bites rarely and silently, which is the
  # case for a rail and not against one.
  #
  # WHY NOT CLEAR/REFRESH handoff_ack_at INSTEAD (shape (a) of DIVE-2206, rejected):
  # un-stamping erases a record of something that DID happen — the verifier reviewed
  # and escalated. DIVE-2196 existed because the record lied by omission; clearing
  # makes it lie in the other direction, and on a row whose ack was earned by a
  # genuine `task start` it re-arms (a)'s "still unacknowledged" message against a
  # verifier who demonstrably acknowledged. That false nudge IS the DIVE-2196 defect.
  #
  # THE MESSAGE IS DIFFERENT ON PURPOSE. (a) says "still unacknowledged", which is
  # false here — the verifier acted. Per
  # community/wiki/on-a-maker-verifier-task-the-ack-is-the-close.md a nudge that
  # names a verb authors an instruction, so this one may only exist POST-answer:
  # while the gate is open, "close it" is a disguised policy answer on a question
  # the human has not decided. After the answer it is safe, and it is the point.
  #
  # THROTTLE: its own column. handoff_stale_pinged_at is already burned on 30 rows
  # fleet-wide including the live specimen this was written for (DIVE-2146) —
  # reusing it ships the fix dead on arrival for exactly its target population.
  #
  # `parked_at IS NULL` is one clause BEYOND the DIVE-2207 spec (olivia's constraint
  # 2), added deliberately and mirroring the (a2) rail directly above: a parked row
  # was set aside on purpose and nudging it is noise. Measured when added: 22 parked
  # rows live fleet-wide, 0 of them inside this window.
  #
  # WHERE THE SAFETY COMES FROM, AND IT IS NOT IN THIS PREDICATE (olivia, DIVE-2207
  # ruling). The clause is only ever a DEFERRAL rather than a permanent exclusion
  # because `cmd_task_park` MANDATES --wake and refuses without it (E_USAGE,
  # DIVE-1357: "a park with no revisit date is the block graveyard"), so every
  # parked row carries its own clock back. That is a structural guarantee, not a
  # property of today's board — the 22/0 measurement above says this moves no count
  # TODAY, which is a different and much weaker claim.
  # SAFE ONLY WHILE THAT MANDATE HOLDS. A new park path that does not require a
  # wake, or a direct `parked_at` write via sqlite, bypasses it and silently
  # converts this deferral into a permanent exclusion — and nothing in THIS file
  # would say so. The bypass is not hypothetical: an unaudited direct UPDATE on the
  # tasks table is how a title got corrected on 2026-08-04.
  local grow gid gident gfier ganswered gmins
  while IFS= read -r grow; do
    [[ -n "$grow" ]] || continue
    IFS=$'\x1f' read -r gid gident gfier ganswered <<<"$grow"
    [[ -n "$gid" && -n "$gfier" ]] || continue
    gmins=$(( ($(date -u +%s) - $(date -u -d "$ganswered" +%s 2>/dev/null || date -u +%s)) / 60 ))
    # DIVE-4296 iteration 2 (DO 5) — THE TWO SENDS THAT USED TO LIVE HERE ARE GONE.
    # DIVE-2207 wrote them when an answered gate left the row invisible to the
    # queue: nothing would dispatch it, so an a2a ping WAS the delivery. DIVE-4253
    # (v0.31.0) made a gate-answered row dispatchable again, and that turned both
    # sends into duplicates of the tick's own pick. lodar, 2026-09-11 09:18Z: "are
    # these messages important? i thought we use only tasks queue for that?"
    #
    # A DUPLICATE HERE IS NOT FREE, which is why this is a deletion and not a
    # throttle. The ping lands in the grader's live pane as a prompt, or spools
    # behind the drain and arrives late: measured 2026-09-11, this arm's message
    # for DIVE-4276 was typed 101 minutes after the answer, to a seat that no
    # longer graded that row. Each such arrival costs the recipient a full
    # re-investigation of a row they had closed out (the a2a rule the house runs
    # on: the round is the cost, not the message).
    #
    # THE OBSERVATION IS KEPT, only the sends go. The stamp still latches so the
    # sweep does not re-examine the row every tick, and the log line still records
    # that this arm saw it — what changes is that the DELIVERY is now the tick's
    # dispatch, which is the one mechanism that knows who owns the row NOW.
    # DIVE-4295 note: this arm's two sends were where "grading is genuinely yours
    # again" was asserted next to ${gmins}, a figure that measures the GATE'S
    # ANSWER and never ownership. DIVE-4296 deleted both sends outright, so the
    # send-time guard this ticket adds has nothing left to guard HERE — the other
    # two rails (a, a4) and the grader-pool wake carry it.
    db "UPDATE tasks SET gate_answered_nudged_at=datetime('now') WHERE id=${gid};"
    _hb_log "[stall-sweep] ${gident} gate answered ${gmins}m ago, back on ${gfier} -> left to the queue (no a2a; DIVE-4296)"
  done < <(db "SELECT id||x'1f'||COALESCE(ident,'DIVE-'||id)||x'1f'||verifier||x'1f'||need_answered_at
               FROM tasks
               WHERE verifier IS NOT NULL AND maker_agent IS NOT NULL
                 AND assignee=verifier AND status NOT IN ('done','cancelled')
                 AND handoff_delivered_at IS NOT NULL
                 -- NB NO BACKTICKS IN THIS COMMENT. It sits inside a double-quoted
                 -- bash string, so a backtick pair is COMMAND SUBSTITUTION, not prose
                 -- quoting: as first written this block ran 'need_answered_at IS NOT
                 -- NULL' and 'NULL <= datetime(...)' as shell commands and went red on
                 -- shellcheck SC1036/SC1088, the paren in datetime() being the fatal
                 -- part. bash -n does NOT catch it (the pairs balance) and neither did
                 -- the unit arms, which still passed.
                 -- 'need_answered_at IS NOT NULL' is SUBSUMED by the comparison at
                 -- the bottom and is kept only to state the intent (post-answer
                 -- only) where a reader looks first. Proven, not assumed: in SQLite
                 -- a NULL <= datetime comparison yields NULL, not true, so an open gate is
                 -- already excluded by the window clause. Deleting this line reds
                 -- NOTHING — it is the one clause here that no mutation can grade,
                 -- so do not read arm A8 as evidence that it works. A8 grades the
                 -- BEHAVIOUR (an open gate is never nudged); the window clause is
                 -- what guards it.
                 AND need_type IS NOT NULL AND need_answered_at IS NOT NULL
                 AND gate_answered_nudged_at IS NULL
                 AND parked_at IS NULL
                 AND need_answered_at <= datetime('now','-${_HB_VERIFY_STALE_MIN} minutes');")

  # (a6) DIVE-3483 — A ROW STRANDED ON A **BUSY** SEAT.
  #
  # The gap this closes, measured on the live board 2026-08-16: idle-stranded was
  # detected 4187 times in 7 days across 11 agents and acted on ZERO times, while
  # (b) below — the only arm that actually sends — has fired ONCE in the board's
  # history (task_prefs.stall_alerted_at = 2026-08-12). Detection without a
  # consumer on one side, an alarm that cannot fire on the other.
  #
  # WHY NEITHER EXISTING RAIL SEES IT. Both take IDLENESS as a precondition, and
  # the real shape is a LIVE seat holding a row it never chooses:
  #   * cmd_supervisor.sh's `stalled` needs THAT SEAT to have no active work, so a
  #     seat working its own charter classifies healthy and its stranded row is
  #     invisible; and it is observe-only by design ("recorded, NEVER acted on").
  #   * (b) needs the WHOLE FLEET idle (in_prog==0 AND running_loops==0). With 132
  #     open rows that is essentially never true, so a row that is not moving stays
  #     silent because OTHER agents are busy — which says nothing about this row.
  # Both live instances were LANE problems, not priority problems: DIVE-3339 (the
  # only defect between lodar and a two-way buzz conversation) sat 4 days
  # never-started on a lane at its WIP cap, and DIVE-3330 (a close path that walks
  # past the merge gate) sat 3 days dropped on a seat that was demonstrably alive.
  # lodar found both by reading the board; no rail did.
  #
  # DELIBERATELY NOT A RECOVERY ACTION. This surfaces and names the lane; it never
  # reassigns. Hands-changing is the (a3) ladder's job and it is scoped to recurring
  # instances on purpose — auto-moving arbitrary work is a P2 action and this rail,
  # like the supervisor, stays observe-and-report.
  #
  # THROTTLE IS THE WHOLE DESIGN. Naive surfacing here emits those 4187 pings, gets
  # muted, and recreates the silent-monitoring defect DIVE-3460 exists to remove. So
  # it is one ping per ROW (stranded_pinged_at, the shipped_flag_at pattern), never
  # one per sweep. A row is announced once and then never again.
  local srow sid sident sasg ssince sstarted sunparked stmpl sdays sbusy sload sphase slane
  while IFS= read -r srow; do
    [[ -n "$srow" ]] || continue
    IFS=$'\x1f' read -r sid sident sasg ssince sstarted sunparked <<<"$srow"
    [[ -n "$sid" && -n "$sasg" ]] || continue
    sdays=$(( ($(date -u +%s) - $(date -u -d "$ssince" +%s 2>/dev/null || date -u +%s)) / 86400 ))
    # DIVE-3483 deliberately selects a row STARTED ONCE AND DROPPED as well as one
    # never touched (arm E9), and dates it from the DROP — so a single fixed
    # "without being started" is FALSE for half the population it announces.
    # Measured 2026-08-19 over every firing in the board's history: 4 of the 6
    # post-backfill pings were on rows that had already been started, one of them 5
    # days before its own "never started" sentence. This is DIVE-2207's defect one
    # field over — a sentence broader than its predicate is read wrong by everyone
    # who has not read the query — and it fails expensively, because "untouched" is
    # the one claim that makes a reader reach for cancel.
    # DIVE-11118: when the end of a park is the clock, say so — "without ever
    # being started" counted from creation would be the same over-claim again.
    if [[ -n "$sunparked" && "$ssince" == "$sunparked" ]]; then
      sphase="came out of a park ${sunparked%% *} and has not moved since"
    elif [[ -n "$sstarted" ]]; then
      sphase="was started ${sstarted%% *} and has not moved since"
    else
      sphase="has sat todo for ${sdays} day(s) without ever being started"
    fi
    # NAME THE LANE, so the reader can act in one step instead of re-investigating.
    # What the seat IS doing is the evidence that it is alive and simply not choosing
    # this row — the distinction the two blind rails above cannot draw.
    sbusy=$(db "SELECT COALESCE(ident,'DIVE-'||id) FROM tasks
                WHERE kind='standard' AND status='in_progress'
                  AND assignee=$(sqlq "$sasg") ORDER BY id LIMIT 1;" 2>/dev/null || echo "")
    # id<>sid, and 0 must render as ABSENT not as "0". The stranded row is ITSELF
    # todo, so an unfiltered COUNT() returns 1 on a seat holding nothing else and
    # the sentence then calls it "1 OTHER todo row" — the alarm citing the row as
    # evidence of its own lane congestion. Measured on DIVE-3375 (olivia,
    # 2026-08-19 00:00:08Z): every other row she held was blocked, this count was
    # the stranded row itself, and it was the ONLY support offered for the verdict
    # below. Separately, "$sload" is a STRING, so the old ${sload:+...} expanded on
    # "0" too and could print "holds 0 other todo row(s)" as lane evidence.
    sload=$(db "SELECT COUNT(*) FROM tasks
                WHERE kind='standard' AND status='todo'
                  AND id<>${sid}
                  AND assignee=$(sqlq "$sasg");" 2>/dev/null || echo "")
    [[ "$sload" =~ ^[0-9]+$ ]] && (( sload > 0 )) || sload=""
    # WITHHOLD THE VERDICT WHEN NEITHER SIGNAL IS PRESENT. sbusy and sload are the
    # only measurements behind "LANE problem, not a priority problem"; with both
    # empty the clause is a guess, and an alarm that names a cause it did not
    # measure spends its reader's trust on exactly the firings where it guessed
    # wrong. It still reports the symptom, which is the part it does measure.
    if [[ -n "$sbusy" || -n "$sload" ]]; then
      slane="so this is a LANE problem, not a priority problem, and re-pinging the same seat will not clear it"
    else
      slane="that seat holds nothing else and is not visibly busy, so READ THE ROW before treating this as a lane problem"
    fi
    # DIVE-4826: batched. Surfaced once per row either way (stranded_pinged_at,
    # DIVE-3483) — the change is only that N rows arrive as one notice rather than
    # as N user turns in the middle of whatever ops was working.
    _hb_ops_digest_note "stranded-row" "${sident}" \
        "🧊 Stranded ${sdays}d: ${sident} ${sphase} on '${sasg}'${sbusy:+, while that seat is ACTIVE on ${sbusy}}${sload:+ and holds ${sload} other todo row(s)} — ${slane} (reassign; cancel it if it is dead; or, if it is waiting on a date or an event, give that wait its verb — \`5dive task park --wake=\` — because a wait written only in the body leaves the row in the rotation and lands here). Surfaced once per row and never again (DIVE-3483)."
    db "UPDATE tasks SET stranded_pinged_at=datetime('now') WHERE id=${sid};"
    _hb_log "[stranded] ${sident} todo ${sdays}d on ${sasg}${sbusy:+ (active on ${sbusy})} -> surfaced"
  done < <(db "SELECT id||x'1f'||COALESCE(ident,'DIVE-'||id)||x'1f'||COALESCE(assignee,'')||x'1f'||${_HB_STRANDED_CLOCK_SQL}||x'1f'||COALESCE(first_started_at,'')||x'1f'||COALESCE(unparked_at,'')
               FROM tasks
               WHERE kind='standard' AND status='todo' AND assignee IS NOT NULL
                 AND stranded_pinged_at IS NULL
                 -- a recurring instance is (a2)'s row, not this one — it has its own
                 -- suppression story (skip-if-open eats the beat) and its own ladder.
                 AND from_template_id IS NULL
                 -- a delivery awaiting its verifier is gap#2's row above. Same
                 -- reason (a2) is excluded: two rails announcing one row is how a
                 -- monitor earns its mute.
                 AND NOT (maker_agent IS NOT NULL AND verifier IS NOT NULL
                          AND assignee=verifier AND handoff_ack_at IS NULL)
                 -- waiting on a HUMAN is not stranded; the remedy is not the seat's.
                 AND NOT (need_type IS NOT NULL AND need_answered_at IS NULL)
                 AND parked_at IS NULL
                 -- measured from the DROP for a row started once and abandoned, from
                 -- creation otherwise. Deliberately not updated_at: any row touch
                 -- bumps that, so it cannot answer 'how long has this not moved'.
                 -- DIVE-11118: and from the END OF A PARK when that is later — a
                 -- park is a deliberate wait, not time the row sat unchosen.
                 AND ${_HB_STRANDED_CLOCK_SQL} <= datetime('now','-${_HB_STRANDED_HOURS} hours');")

  # (b) GAP#3 core — fleet-idle-while-actionable-work-is-open, persisting.
  local in_prog running_loops stranded_todo open_gates parked_gates parked_todo total_stranded _dl_clause=""
  in_prog=$(db "SELECT COUNT(*) FROM tasks WHERE status='in_progress' AND kind='standard';" 2>/dev/null || echo 0)
  running_loops=$(db "SELECT COUNT(*) FROM loop_runs WHERE status='running';" 2>/dev/null || echo 0)
  [[ "$in_prog" =~ ^[0-9]+$ ]] || in_prog=0
  [[ "$running_loops" =~ ^[0-9]+$ ]] || running_loops=0

  total_stranded=0
  if (( in_prog == 0 && running_loops == 0 )); then
    # DIVE-2122: a DELIVERED maker->verifier row is status='todo' assigned to the
    # VERIFIER. It is neither unclaimed nor stranded — it is awaiting a grade, and
    # gap#2 above already surfaces it on its own clock. Counting it here inflated the
    # stranded number with work that was moving (three such rows at the 2026-07-26
    # alert). Same predicate as the gap#2 query, so the two cannot disagree.
    # DIVE-2207 — THE LABELS BELOW ARE LOAD-BEARING; both were renamed after a
    # reader acted on the wrong one. A count whose NAME is broader than its
    # PREDICATE cannot be read correctly by anyone who has not read the query, and
    # it fails in the expensive direction: it under-reports, so it reads as "nothing
    # is pending" exactly when something is. Two instances were live in one message:
    #   * open_gates rendered as "open gate(s)" — a SUPERSET label (open ⊃
    #     fleet-actionable), so it over-promised. main read "0 open gate(s)" against
    #     12 genuinely open gates and reported the query as broken; the query was
    #     right. Now "fleet-actionable gate(s)".
    #   * stranded_todo rendered as "unclaimed todo" — worse, a DISJOINT label. The
    #     predicate REQUIRES assignee IS NOT NULL, and todo/standard rows with no
    #     assignee measured ZERO on the live board, so the word pointed at the empty
    #     set and always would: no reader chasing genuinely unowned work could ever
    #     find it here. Now "assigned-but-unstarted". (It also excludes 21 recurring
    #     rows by kind and 2 awaiting-grade rows — both deliberate, DIVE-2693 and
    #     DIVE-2122 own those shapes.)
    # The rule, if you add an aggregate here: name it after its predicate, not after
    # the concept the predicate approximates.
    # DIVE-8965: a todo row assigned to a PERSON (an id in `humans`) is not
    # stranded-actionable — the heartbeat never dispatches it and no seat can
    # start it, so counting it paged the lead every ~25 min until the person
    # acted (teal-fox, 2026-11-21: 32 alarms in ~15.5 h on one row). It moves to
    # the parked-on-the-human context count instead (parked_todo below). Only a
    # KNOWN person is excluded: an assignee that is neither seat nor human (a
    # deleted seat, a sentinel) is genuinely stranded and keeps alarming.
    # NOT EXISTS, not NOT IN: humans.id is a TEXT PRIMARY KEY, which SQLite lets
    # be NULL, and one NULL id turns `NOT IN` into NULL for every row — the
    # alarm would go silent fleet-wide.
    local _todo_base="status='todo' AND kind='standard'
                          AND assignee IS NOT NULL AND assignee != ''
                          AND NOT (verifier IS NOT NULL AND maker_agent IS NOT NULL
                                   AND assignee=verifier
                                   AND handoff_delivered_at IS NOT NULL
                                   AND handoff_ack_at IS NULL)"
    local _to_human="EXISTS (SELECT 1 FROM humans h WHERE h.id = tasks.assignee)"
    # DIVE-9607: a todo row on a REGISTERED seat the heartbeat never wakes (a
    # "dead lane") is not fleet-actionable either. _hb_fleet_activity_probe walks
    # only heartbeat.enabled seats, so the page said "N idle" about a population
    # that never contained the assignee, and re-sent every ~25 min naming nothing
    # (teal-fox, 2026-11-29: 40 pages in 25h on one row). The predicate is
    # `task doctor`'s own dead-lane set (_task_doctor_dead_seat_sql), so the two
    # surfaces cannot disagree about which rows these are. The rows are rendered
    # BY NAME as context, like parked_todo, and the [stranded] rail above still
    # delivers each one — taking them out of the count does not make them silent
    # (sig 3b89416353d7 was the silent version). An UNREGISTERED assignee is not
    # in the set and keeps alarming (DIVE-8965's case).
    # Fails OPEN: "" from the helper (undecided) excludes nothing, and any read
    # error below drops back to the humans-aware count — over-alarm, never 0.
    local _dead_seat="" _dl_rows="" _dl_n=0
    if declare -F _task_doctor_dead_seat_sql >/dev/null 2>&1; then
      _dead_seat=$(_task_doctor_dead_seat_sql 2>/dev/null) || _dead_seat=""
    fi
    stranded_todo=""
    if [[ -n "$_dead_seat" ]]; then
      if _dl_rows=$(db "SELECT COALESCE(ident,'DIVE-'||id)||x'1f'||assignee FROM tasks
                        WHERE ${_todo_base} AND NOT ${_to_human} AND ${_dead_seat}
                        ORDER BY id;" 2>/dev/null); then
        stranded_todo=$(db "SELECT COUNT(*) FROM tasks
                            WHERE ${_todo_base} AND NOT ${_to_human}
                              AND NOT ${_dead_seat};" 2>/dev/null) || stranded_todo=""
      fi
      [[ "$stranded_todo" =~ ^[0-9]+$ ]] || { stranded_todo=""; _dl_rows=""; }
    fi
    if [[ -n "$_dl_rows" ]]; then
      local _dl_line _dl_id _dl_seat _dl_named=""
      while IFS= read -r _dl_line; do
        [[ -n "$_dl_line" ]] || continue
        IFS=$'\x1f' read -r _dl_id _dl_seat <<<"$_dl_line"
        _dl_n=$((_dl_n + 1))
        # Name at most 5; the [stranded] rail and `task doctor` carry the rest.
        (( _dl_n <= 5 )) && _dl_named+="${_dl_named:+; }${_dl_id} → ${_dl_seat}: \`5dive heartbeat on ${_dl_seat}\`, or reassign"
      done <<<"$_dl_rows"
      (( _dl_n > 5 )) && _dl_named+="; +$((_dl_n - 5)) more in \`5dive task doctor\`"
      (( _dl_n > 0 )) && _dl_clause="${_dl_n} todo row(s) on a dead lane, a seat the heartbeat never wakes (${_dl_named}; context, not counted)"
    fi
    # Fails OPEN: if the humans-aware read errors, fall back to the pre-DIVE-8965
    # count (over-alarm) rather than reading 0 (a silent alarm).
    [[ -n "$stranded_todo" ]] \
      || stranded_todo=$(db "SELECT COUNT(*) FROM tasks
                        WHERE ${_todo_base} AND NOT ${_to_human};" 2>/dev/null) \
      || stranded_todo=$(db "SELECT COUNT(*) FROM tasks WHERE ${_todo_base};" 2>/dev/null || echo 0)
    parked_todo=$(db "SELECT COUNT(*) FROM tasks
                      WHERE ${_todo_base} AND ${_to_human};" 2>/dev/null || echo 0)
    # A gate is STRANDED-actionable (counts toward the alarm) only when it's
    # fleet-actionable (tier<=1, an agent can clear it) OR it has never been
    # surfaced to the human at all (need_asked_at AND gate_pinged_at both
    # NULL — a legacy/malformed row, since a normally-filed gate always stamps
    # need_asked_at at file time). A pinged tier-2 gate genuinely awaiting the
    # human (e.g. overnight) is PARKED, not stranded — main flagged that
    # counting it here re-alarms every _HB_STALL_MIN_MINUTES on a legitimately
    # idle night, exactly the alert-fatigue class already killed once.
    # DIVE-6726: tier<=1 is NOT "an agent can clear it" for a human-class gate
    # (approval/secret/manual/access) with no routed_reviewer — cmd_task_answer
    # refuses every agent on it, and the pinger canary below already reads that
    # shape as human-awaiting. Once surfaced it is PARKED like a pinged tier-2
    # gate; counted here it re-alarmed the lead 3x in ~70 min on one row
    # (teal-fox, 2026-10-21). A ROUTED one stays here: its lead may clear it.
    local _human_held="(need_type IN ${_GATE_HUMAN_CLASS_SQL} AND COALESCE(routed_reviewer,'') = '')"
    open_gates=$(db "SELECT COUNT(*) FROM tasks
                     WHERE need_type IS NOT NULL AND need_answered_at IS NULL
                       AND status NOT IN ('done','cancelled')
                       AND ((COALESCE(tier,2) <= 1 AND NOT ${_human_held})
                            OR (need_asked_at IS NULL AND gate_pinged_at IS NULL));" 2>/dev/null || echo 0)
    # DIVE-2207: the PARKED count — context, never alarm input. Deliberately NOT
    # folded into total_stranded below: these are the rows open_gates excludes on
    # purpose, and adding them back is the alert-fatigue regression the comment
    # above exists to prevent. It is rendered so a reader can tell "the fleet has
    # stopped" from "the fleet is waiting on a human", which is the distinction the
    # alert could not previously express in either direction.
    parked_gates=$(db "SELECT COUNT(*) FROM tasks
                       WHERE need_type IS NOT NULL AND need_answered_at IS NULL
                         AND status NOT IN ('done','cancelled')
                         AND (COALESCE(tier,2) >= 2 OR ${_human_held})
                         AND (need_asked_at IS NOT NULL OR gate_pinged_at IS NOT NULL);" 2>/dev/null || echo 0)
    [[ "$stranded_todo" =~ ^[0-9]+$ ]] || stranded_todo=0
    [[ "$open_gates"    =~ ^[0-9]+$ ]] || open_gates=0
    [[ "$parked_gates"  =~ ^[0-9]+$ ]] || parked_gates=0
    [[ "$parked_todo"   =~ ^[0-9]+$ ]] || parked_todo=0
    # parked_todo, like parked_gates, is context only — never alarm input.
    total_stranded=$(( stranded_todo + open_gates ))
  fi

  if (( total_stranded > 0 )); then
    local first_seen; first_seen=$(db "SELECT value FROM task_prefs WHERE key='stall_first_seen_at';" 2>/dev/null)
    if [[ -z "$first_seen" ]]; then
      db "INSERT INTO task_prefs (key,value) VALUES ('stall_first_seen_at', datetime('now'))
          ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_at=datetime('now');"
      first_seen=$(date -u '+%Y-%m-%d %H:%M:%S')
    fi
    # DIVE-7807 (chill-gorge): a row started AND closed between two ticks is
    # never seen by `total_stranded == 0` or by the alert-time activity probe, so
    # the clock kept running across real work ("idle 75m" over a window in which
    # the seat closed five rows). The clock starts at the LAST ROW MOVEMENT, read
    # from the board: done_at counts on its own, so a row closed with no
    # started_at still moves it. datetime() puts both sides in the format the
    # clock is written in, so the string compare is a time compare.
    local _last_move
    _last_move=$(db "SELECT MAX(MAX(COALESCE(datetime(started_at),''), COALESCE(datetime(done_at),'')))
                     FROM tasks WHERE kind='standard';" 2>/dev/null) || _last_move=""
    if [[ -n "$_last_move" && "$_last_move" > "$first_seen" ]]; then
      db "UPDATE task_prefs SET value=$(sqlq "$_last_move"), updated_at=datetime('now')
          WHERE key='stall_first_seen_at';"
      first_seen="$_last_move"
    fi
    local since_secs; since_secs=$(( $(date -u +%s) - $(date -u -d "$first_seen" +%s 2>/dev/null || date -u +%s) ))
    if (( since_secs >= _HB_STALL_MIN_MINUTES * 60 )); then
      local last_alert cutoff
      last_alert=$(db "SELECT value FROM task_prefs WHERE key='stall_alerted_at';" 2>/dev/null)
      cutoff=$(date -u -d "${_HB_STALL_MIN_MINUTES} minutes ago" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "")
      if [[ -z "$last_alert" || ( -n "$cutoff" && "$last_alert" < "$cutoff" ) ]]; then
        # DIVE-2122: before asserting "nothing is self-correcting", MEASURE it.
        _hb_fleet_activity_probe 1
        if (( _HB_ACT_ACTIVE > 0 )); then
          # The fleet is working; the proxy was wrong, not the fleet. Reset the clock
          # too — "idle Nm+" is a claim about elapsed idleness, and we just observed
          # the opposite, so carrying N forward would report a number we disproved.
          db "DELETE FROM task_prefs WHERE key='stall_first_seen_at';"
          _hb_log "[stall-sweep] SUPPRESSED: ${total_stranded} stranded item(s) and 0 in_progress, but agent '${_HB_ACT_ACTIVE_NAMES}' is actively working — in_progress is a proxy, the session is the artifact (DIVE-2122)"
        else
          # Nothing active. Re-probe WITHOUT the early exit so the alert can say what
          # it actually checked; an alarm that will not name its measurement cannot be
          # told apart from one that measured nothing.
          _hb_fleet_activity_probe 0
          local _act_detail="probed ${_HB_ACT_CHECKED} agent session(s): ${_HB_ACT_IDLE} idle"
          (( _HB_ACT_BLOCKED > 0 )) && _act_detail="${_act_detail}, ${_HB_ACT_BLOCKED} BLOCKED (${_HB_ACT_BLOCKED_NAMES}) — a frozen permission/usage dialog is the usual root and does NOT self-clear"
          (( _HB_ACT_UNKNOWN > 0 )) && _act_detail="${_act_detail}, ${_HB_ACT_UNKNOWN} UNMEASURABLE (pane uncapturable) — this alert did not prove those idle"
          (( _HB_ACT_CHECKED == 0 )) && _act_detail="session probe UNAVAILABLE (no agents readable) — idleness is UNVERIFIED, not measured"
          # DIVE-2244, second (separable) defect in the SAME alert. The probe arm
          # is honest about what it could not read — "this alert did not prove
          # those idle" — and that honesty is right and is kept. But the sentence
          # it sat inside was still a flat assertion: "🛑 fleet-stall", a
          # fleet-wide claim, while the same message admitted it could not
          # measure a third of the population. An alarm may not assert what it
          # just said it did not measure.
          #
          # So the HEADLINE now tracks conclusiveness of the probe. Deliberately
          # a language change, not a firing change: requiring a conclusive probe
          # to fire at all would fail OPEN — an uncapturable-pane outage is
          # exactly when the fleet is most likely to be genuinely wedged, and
          # suppressing there loses the alarm when it matters most. Downgrading
          # the claim to a question keeps the signal and drops the overreach.
          # (This is the ticket's own second option; cf. NOT-REACHED-is-a-third-
          # state, v0.16 "Fails loud".)
          #
          # The in_progress clause is now a real reading, not the permanent
          # constant it was before the claim above landed — so it is worth
          # printing. Pre-DIVE-2244 "0 in_progress" was true on every tick
          # forever and told the reader nothing.
          local _hdr _tail _esc_rc=0
          if (( _HB_ACT_CHECKED > 0 && _HB_ACT_UNKNOWN == 0 )); then
            _hdr="🛑 fleet-stall"; _tail="Check \`5dive task ls\` / \`5dive task inbox\`"
          else
            _hdr="❓ possible fleet-stall (UNPROVEN)"
            _tail="The session probe could not measure every agent, so this is a QUESTION, not a finding — is the fleet actually stalled? Check \`5dive task ls\` / \`5dive task inbox\`"
          fi
          _hb_escalate "stall-sweep" "task-engine" "fleet-stall" \
              "${_hdr}: ${total_stranded} stranded actionable item(s) (${stranded_todo} assigned-but-unstarted, ${open_gates} fleet-actionable gate(s)) idle $((since_secs / 60))m+ with 0 in_progress and 0 running loops, $(( parked_gates + parked_todo )) parked on the human (${parked_gates} gate(s), ${parked_todo} todo row(s) assigned to a person; context, not counted)${_dl_clause:+, ${_dl_clause}} — and ${_act_detail}. ${_tail} (DIVE-1416 gap#3, session probe DIVE-2122, claim/probe honesty DIVE-2244, labels DIVE-2207)." \
        "$(_hb_ops_recipient)" || _esc_rc=$?
          # DIVE-7684: stamp the throttle only on a delivery. A failed send left
          # stall_alerted_at stamped, so the alarm went quiet for a window while
          # the log claimed it had been sent; unstamped, the next tick retries.
          if (( _esc_rc == 0 )); then
            db "INSERT INTO task_prefs (key,value) VALUES ('stall_alerted_at', datetime('now'))
                ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_at=datetime('now');"
            _hb_log "[stall-sweep] fleet-idle $((since_secs / 60))m with ${total_stranded} stranded item(s), ${_act_detail} -> sent '${_hdr}' to '${_HB_ESCALATE_TO}'"
          else
            _hb_log "[stall-sweep] fleet-idle $((since_secs / 60))m with ${total_stranded} stranded item(s), ${_act_detail} -> '${_hdr}' reached nobody (undeliverable); throttle NOT stamped, retrying next tick (DIVE-7684)"
          fi
        fi
      fi
    fi
  else
    db "DELETE FROM task_prefs WHERE key='stall_first_seen_at';"
    # DIVE-9607: say why there was no page, by name, so the log still shows the
    # stuck row while the alarm stays quiet about it.
    [[ -n "${_dl_clause:-}" ]] && _hb_log "[stall-sweep] no page: ${_dl_clause}"
  fi

  # (c) GAP#3 canary — pinger liveness (DIVE-1434 class). Independent of
  # _hb_gate_ttl_sweep's own predicate/throttle — a canary sharing the suspect
  # code can go dark with it.
  #
  # DIVE-7384: a gate the batch found UNDELIVERABLE (owner has no paired
  # channel) is stamped gate_renag_failed_at, NOT gate_pinged_at, and the batch
  # skips it for 24h (DIVE-4911). Without this clause that gate sat in the
  # eligible set forever and tripped "batch looks dead" whenever no other gate
  # had been pinged in the hour — 70 false trips on one box. The clause
  # re-states the back-off WINDOW (+30m grace, as on the 72h mark), not "IS
  # NULL": the batch re-tries every 24h and re-stamps, so a fresh stamp is
  # itself proof of life, and a dead batch stops re-stamping — the gate then
  # re-enters the set and the canary trips as it should. `IS NULL` would make a
  # box whose only stale gates are undeliverable blind to a dead batch. The
  # undeliverable gate stays loud in doctor's channels/gate-owner-delivery.
  # (The batch's re-ask arm needs no mirror: a re-ask moves need_asked_at, and
  # the 72h+30m clause below already keeps that gate out.)
  #
  # DIVE-9547: the canary reads the SAME reminder setting the batch does.
  # `off` (FIVEDIVE_GATE_RENAG=0 in root's cron, the documented full-silence
  # lever) stops the re-nag half of _hb_gate_renag_sweep (the DIVE-10642 first
  # ping of a held gate still runs, but only ever on a never-pinged gate under
  # 24h old, which is not the stale set this canary reads), so no stamp renews and
  # every stale gate re-enters the set: the canary paged "batch looks dead"
  # every 6h for a batch the owner switched off (9 pages on teal-fox in 2 days).
  # Off on purpose is not dead, so the canary stands down and says so. No second
  # switch: it reads the one the batch reads, so the two cannot drift.
  # `daily` re-tries an undeliverable gate only at the daily slot, and the
  # batch's 24h back-off is strict, so a slot that lands a few seconds before
  # the stamp turns 24h skips it to the NEXT slot: a live stamp can be up to 48h
  # old. The window below widens to 48h+30m in daily mode for that reason; a
  # dead batch still stops re-stamping and trips once it passes that.
  local _GATE_REM_MODE="" _GATE_REM_HOUR="" _GATE_REM_SRC="" _canary_backoff_h=24
  if declare -F gate_reminders_resolve >/dev/null 2>&1; then
    gate_reminders_resolve
  elif [[ "${FIVEDIVE_GATE_RENAG:-1}" == "0" ]]; then
    _GATE_REM_MODE=off _GATE_REM_SRC="env: FIVEDIVE_GATE_RENAG=0"
  fi
  if [[ "$_GATE_REM_MODE" == off ]]; then
    db "DELETE FROM task_prefs WHERE key='pinger_canary_alerted_at';"
    _hb_log "[pinger-canary] skipped: gate reminders off (${_GATE_REM_SRC})"
    return 0
  fi
  [[ "$_GATE_REM_MODE" == daily ]] && _canary_backoff_h=48
  local eligible; eligible=$(db "SELECT COUNT(*) FROM tasks
               WHERE need_type IS NOT NULL AND need_answered_at IS NULL
                 AND (tier IS NULL OR tier=2 OR (tier=1 AND recommend IS NULL)
                      OR (tier=1 AND need_type IN ${_GATE_HUMAN_CLASS_SQL}))
                 AND COALESCE(need_asked_at, updated_at) <= datetime('now','-72 hours','-30 minutes')
                 AND (gate_pinged_at IS NULL OR gate_pinged_at <= datetime('now','-7 days'))
                 AND NOT ${_GATE_OFFBOX_HELD_SQL:-0}
                 AND (gate_renag_failed_at IS NULL
                      OR gate_renag_failed_at <= datetime('now','-${_canary_backoff_h} hours','-30 minutes'))
                 AND status NOT IN ('done','cancelled');" 2>/dev/null || echo 0)
  [[ "$eligible" =~ ^[0-9]+$ ]] || eligible=0
  if (( eligible == 0 )); then
    db "DELETE FROM task_prefs WHERE key='pinger_canary_alerted_at';"
  else
    local last_ping stale=0
    last_ping=$(db "SELECT MAX(gate_pinged_at) FROM tasks WHERE gate_pinged_at IS NOT NULL;" 2>/dev/null)
    if [[ -z "$last_ping" ]]; then
      stale=1
    else
      local last_epoch; last_epoch=$(date -u -d "$last_ping" +%s 2>/dev/null || echo 0)
      (( $(date -u +%s) - last_epoch >= 3600 )) && stale=1
    fi
    if (( stale )); then
      local last_alert cutoff
      last_alert=$(db "SELECT value FROM task_prefs WHERE key='pinger_canary_alerted_at';" 2>/dev/null)
      cutoff=$(date -u -d '6 hours ago' '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "")
      if [[ -z "$last_alert" || ( -n "$cutoff" && "$last_alert" < "$cutoff" ) ]]; then
        _hb_escalate "pinger-canary" "task-engine" "pinger-canary" \
            "🚨 pinger-liveness canary tripped: ${eligible} human gate(s) are past their reminder window (72h+ unanswered, unpinged 7d+) but gate_pinged_at hasn't advanced fleet-wide in over an hour — the gate-ping batch looks dead (DIVE-1434 regression class). Check /var/log/5dive-heartbeat.log for batch errors." \
        "$(_hb_ops_recipient)" || :
        db "INSERT INTO task_prefs (key,value) VALUES ('pinger_canary_alerted_at', datetime('now'))
            ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_at=datetime('now');"
        _hb_log "[pinger-canary] TRIPPED — ${eligible} eligible gate(s), last gate_pinged_at ${last_ping:-never}"
      fi
    fi
  fi
  return 0
}

# DIVE-9510: settle fire-and-forget loops whose children have all finished.
# spawn/grade/panel without --wait have no driver left to write a terminal
# status, so without this a finished loop stays 'running' for every reader that
# does not call `loop status`/`loop collect` itself — `task loops`, the
# running_loops count in _hb_stall_sweep, and the ceiling sweep below, which
# would otherwise keep re-reading spend on a finished loop forever. Runs before
# both. _loop_finalize is idempotent and a no-op while any child is open.
_hb_loop_finalize_sweep() {
  local flid
  while IFS= read -r flid; do
    [[ -n "$flid" ]] || continue
    _loop_finalize "$flid" || _hb_log "[loop-finalize] ${flid} finalize errored (non-fatal)"
  done < <(db "SELECT loop_id FROM loop_runs WHERE status='running' AND topology IN ('spawn','grade','panel');")
  return 0
}

# DIVE-972: loop token-ceiling enforcement sweep. The --wait poll only policed a
# ceiling while a caller was synchronously waiting; a fire-and-forget loop (no
# --wait, the common case) had NOTHING re-reading its spend, so its ceiling was
# purely advisory. This sweep is the backstop: every tick it recomputes the live
# spend of each running loop from its child tasks' transcripts and, on breach,
# halts the loop (status=escalated + kill_requested so any live poll or future
# round stops) and escalates-with-proof on the originating task — design §4's
# "never ship best-so-far silently", now enforced for async loops too.
_hb_loop_ceiling_sweep() {
  local lrow lid ceil sby kids spent lident
  while IFS= read -r lrow; do
    [[ -n "$lrow" ]] || continue
    IFS=$'\x1f' read -r lid ceil sby kids <<<"$lrow"
    [[ -n "$lid" && "$ceil" =~ ^[0-9]+$ ]] || continue
    # DIVE-2304: `2>/dev/null || echo 0` turned every failed read into "0 tokens
    # spent", which is indistinguishable from an idle loop — so the sweep, the
    # ONLY ceiling enforcement a fire-and-forget loop has, silently passed every
    # breached loop while its recompute was broken. A read that did not happen
    # is NOT-REACHED: say so in the log (the producer's stderr is deliberately
    # not swallowed here either) and verify nothing this tick. tokens_spent is
    # left at its last good value rather than clobbered to 0. Same shape as the
    # DIVE-2273 materializer guard above: an instrument must not report a cause
    # it did not observe.
    spent=$(_loop_refresh_spend "$lid") || {
      _hb_log "[loop-ceiling] ${lid} spend NOT-REACHED — ceiling NOT verified this tick (last good total left intact)"
      continue
    }
    [[ "$spent" =~ ^[0-9]+$ ]] || {
      _hb_log "[loop-ceiling] ${lid} spend NOT-REACHED (non-numeric '${spent}') — ceiling NOT verified this tick"
      continue
    }
    (( spent >= ceil )) || continue
    db "UPDATE loop_runs SET status='escalated', kill_requested=1, updated_at=$(date +%s)
        WHERE loop_id=$(sqlq "$lid") AND status='running';"
    # OSS-24: kill_requested only stops a DRIVER loop (map/until-dry re-checks it
    # each round). A fire-and-forget `loop spawn` has no driver, so the child task
    # its agent is actively burning tokens on would keep running past the ceiling —
    # leaving the ceiling advisory for exactly the common case. Mirror the
    # cost-budget hard stop, scoped to the loop: PARK the loop's live (non-terminal)
    # child tasks so the spend actually stops, not just the loop_runs bookkeeping.
    # Parked = blocked + parked_at + park_reason with pending-gate fields cleared
    # (same shape as `task park`); never touches done/cancelled/already-parked work.
    local kid_ids
    kid_ids=$(printf '%s' "${kids:-}" | tr -cd '0-9,' | tr ',' ' ')
    if [[ -n "$kid_ids" ]]; then
      local in_list; in_list=$(printf '%s' "$kid_ids" | tr ' ' ',')
      # DIVE-2119: this auto-park retires gates on a whole SET of child tasks, so
      # it runs the same archive-then-clear as `task park` — scoped to exactly the
      # rows the park will touch, in one transaction. A fix scoped to the gate
      # verbs alone would have left this path producing orphaned provenance.
      local _park_pred="id IN (${in_list}) AND status IN ('todo','in_progress') AND parked_at IS NULL"
      db "BEGIN IMMEDIATE;
          $(_gate_archive_and_clear_sql loop-ceiling "$_park_pred")
          UPDATE tasks
            SET status='blocked', parked_at=datetime('now'),
                park_reason=$(sqlq "loop ${lid} hit its token ceiling (~${spent}/${ceil} tok) — halted by heartbeat before finishing"),
                need_type=NULL, ask=NULL, need_options=NULL, recommend=NULL
          WHERE ${_park_pred};
          COMMIT;"
    fi
    _hb_log "[loop-ceiling] ${lid} breached ceiling (~${spent}/${ceil} tok) — halted (child tasks parked) + escalated"
    # Escalate-with-proof on the originating task (skip if it already has an open
    # need, or isn't a live task). cmd_task_need is bundled + we run as root.
    if [[ "$sby" =~ ^[0-9]+$ ]]; then
      local has_need st
      st=$(db "SELECT status FROM tasks WHERE id=${sby};" 2>/dev/null || echo "")
      has_need=$(db "SELECT COUNT(*) FROM tasks WHERE id=${sby} AND need_type IS NOT NULL AND need_answered_at IS NULL;" 2>/dev/null || echo 0)
      if [[ -n "$st" && "$st" != "done" && "$st" != "cancelled" && "${has_need:-0}" == "0" ]]; then
        ( cmd_task_need "$sby" --type=approval \
            --ask="loop ${lid} hit its token ceiling (~${spent}/${ceil} tok) and was halted before finishing. Continue with a higher --ceiling, or stop?" \
            --recommend="stop" ) >/dev/null 2>&1 || true
      fi
    fi
  done < <(db "SELECT loop_id||x'1f'||COALESCE(ceiling,'')||x'1f'||COALESCE(spawned_by_task,'')||x'1f'||COALESCE(child_task_ids,'[]')
               FROM loop_runs
               WHERE status='running' AND ceiling IS NOT NULL
                 AND child_task_ids IS NOT NULL AND child_task_ids != '[]';")
  return 0
}

# ── DIVE-3343: the per-TASK token budget is NOT enforced, and cannot be ───────
#
# `_hb_task_budget_sweep` lived here from DIVE-2794 to DIVE-3343 and is gone.
# Its enforcement is removed, not relocated, not softened. This block is the
# decision record, because the field it read (`task_budget`) is still stored,
# validated and displayed, and the next reader WILL be tempted to wire a
# consequence back to it.
#
# WHY IT IS GONE, and it is not "the number was badly chosen". The number could
# not be MEASURED. `_spend_scan_task_ids` keys its window by ASSIGNEE and sums
# every transcript under that agent's home inside [started_at, done_at or now].
# Nothing in the scan filters by task, because THERE IS NO PER-TASK TOKEN SIGNAL
# IN A TRANSCRIPT TO FILTER ON. So the charge was "everything this agent spent
# on anything while the row happened to be open":
#
#   * it grew with the row's WALL-CLOCK AGE and was independent of any work done
#     on it — an idle row parked for existing;
#   * the sweep was called once per task id, so two rows open on one agent were
#     EACH billed that agent's full spend. The double-billing was structural.
#
# DIVE-3341 removed the built-in 5M default, which removed the POPULATION the
# bad measurement was applied to (an unbudgeted row is never evaluated). It did
# not fix the arithmetic, and a row with an EXPLICIT budget was still graded by
# it. This row finishes that: no row is graded by it, because the grade was
# never about the row.
#
# WHAT WAS REJECTED, written down because it is the attractive wrong answer:
# splitting an agent's spend across its open rows. That INVENTS attribution
# rather than measuring it, and an invented number with a park wired to it is
# the same failure wearing a better disguise. Renaming the guard to what it
# actually measured (per-agent spend since the row opened) was also rejected:
# the honest name does not make the consequence proportionate — that figure
# still cannot justify halting a row's live work.
#
# WHAT IS LOST, stated plainly rather than left for a future incident to find:
# the two rows that motivated DIVE-2794 (DIVE-2814, 27% of one fleet day;
# DIVE-3045, 19.1M in 24h on a LOW row blocked on a credential) are once again
# seen by NO hard control. The per-AGENT cost guard (rolling 24h, whole seat)
# and the per-LOOP ceiling (loop-scoped) both still hold and both still measure
# something real, but neither is row-scoped. Restoring a row-scoped control
# requires emitting a real per-task token signal FIRST and reinstating a budget
# on top of it — a project on its own merits, not a bugfix.
#
# WHAT STAYS, and why it is not dead weight: `--task-budget=`, `task set-budget`
# and `task_budget_default` still accept and store a value, and both surfaces
# now SAY that it is advisory. Removing the flags would break callers' scripts
# for no safety gain; leaving them silent would let an operator believe they had
# a guard they do not have.
#
# `_spend_scan_task_ids` (src/cmd_loop.sh) is NOT removed — the per-LOOP ceiling
# still uses it, and there the claim is different: a loop's child tasks are the
# work that loop dispatched, inside that loop's own window. That is a weaker
# claim than per-task attribution, not the same one.
#
# tests/task_budget_enforce_unit.sh is the guard on this decision: it asserts
# the sweep is absent, that an explicit budget is never even SCANNED, and that
# two rows on one agent are not double-billed — each with a control that RUNS
# the removed comparison, so restoring enforcement goes red instead of quietly
# re-arming every box.

# DIVE-1019: run the per-agent token-budget engine once per tick. Idempotent —
# alerts/hard-stops are deduped inside cmd_usage_budget_check, which also
# refreshes the state cache that `watch` reads. Capture stdout so its summary
# never leaks into the tick's own output; mirror it into the heartbeat log.
# ── DIVE-4430 — THE PER-ROW BUDGET, ENFORCED ON A FIGURE THAT IS ACTUALLY THE ROW'S
#
# `task set-budget` has existed since DIVE-824 and enforced nothing since
# DIVE-3343, which removed the guard for a good reason worth restating rather
# than re-discovering: `_spend_scan_task_ids` keys its window by ASSIGNEE and
# sums every transcript under that agent's home between started_at and now.
# Nothing in a transcript says which task a token belonged to, so the charge grew
# with the row's WALL-CLOCK AGE independent of any work, and two rows open on one
# agent were each billed that agent's entire spend. A park on that number is a
# park on the row's age wearing the costume of its work.
#
# WHAT CHANGED IS THE SIGNAL, NOT THE APPETITE FOR ENFORCEMENT. DIVE-2058 added
# a falsifiable cross-check to `usage --json`: every usage-attributed window must
# intersect at least one /goal DISPATCH of that task, and each row carries
# `dispatched` — true (a dispatch was found in the window), false (attributed but
# NO dispatch found: likely misattributed, and rendered as `~N(unverified)`), or
# null (no pins at all for that agent, so there was nothing to check against).
#
# THIS GUARD PARKS ON `dispatched == true` AND ON NOTHING ELSE. false and null are
# not weaker evidence that the row spent the tokens — they are the absence of
# evidence, and DIVE-3343 is what parking on the absence looks like. Both are
# logged, so a row that can never be verified is visible rather than quietly
# exempt, and neither is ever charged.
#
# Three further reads are SKIPS, inherited from the removed guard because each
# was right:
#   'none'   -> the explicit per-row carve-out. Spelled, never implied: DIVE-2794
#               rejected --customer and priority as implicit exemptions, because
#               an exemption nobody typed is an exemption nobody can audit.
#   '$...'   -> the cost variant, which belongs to the per-agent cost guard.
#               Reading it as tokens compares dollars to tokens.
#   unreadable spend -> NOT-REACHED, never 0 (DIVE-2304). A failed read must not
#               park a row; that is the same fail-open pointing the other way.
_HB_TASK_BUDGET_DEFAULT="${FIVE_TASK_BUDGET_DEFAULT:-150000000}"

# Humanise a token count for the ask a human reads. Local and tiny on purpose —
# the ask must not carry a raw 9-digit integer, and this is not worth a shared
# helper that a second caller would have to be found for.
_hb_tok_scale() {
  local n="${1:-}"
  [[ "$n" =~ ^[0-9]+$ ]] || { printf '%s' "${n:-?}"; return 0; }
  if   (( n >= 1000000000 )); then printf '%s.%sB' "$(( n / 1000000000 ))" "$(( (n % 1000000000) / 100000000 ))"
  elif (( n >= 1000000 ));   then printf '%s.%sM' "$(( n / 1000000 ))"    "$(( (n % 1000000) / 100000 ))"
  elif (( n >= 1000 ));      then printf '%sk' "$(( n / 1000 ))"
  else printf '%s' "$n"; fi
}

# DIVE-10380: «after about 0 hours» read as a bug to a buyer. Words, or nothing.
# …and «2.4M of AI capacity against the 200k» is our meter's vocabulary. A ratio
# is the one figure a stranger can weigh: «about 12 times».
_hb_over_words() {  # <spent> <budget>
  local s="${1:-}" b="${2:-}" r
  [[ "$s" =~ ^[0-9]+$ && "$b" =~ ^[1-9][0-9]*$ ]] || { printf 'more than'; return 0; }
  r=$(( s / b ))
  if (( r >= 2 )); then printf 'about %s times' "$r"; else printf 'more than'; fi
}
_hb_age_words() {
  local h="${1:-}"
  [[ "$h" =~ ^[0-9]+$ ]] || return 0
  if   (( h < 1 ));  then printf ' in under an hour'
  elif (( h == 1 )); then printf ' in about an hour'
  elif (( h < 48 )); then printf ' in about %s hours' "$h"
  else printf ' over about %s days' "$(( h / 24 ))"; fi
}

# `_hb_task_verified_quota <ident>` — the row's metered tokens, ONLY when the
# dispatch cross-check verified them. Echoes the integer and returns 0; echoes
# the reason and returns 1 when there is no verified figure. Reads the tick's
# single usage snapshot on stdin, so it costs no extra transcript scan.
_hb_task_verified_quota() {  # <ident>  [<usage-json-on-stdin>]
  local ident="$1" json out
  json=$(cat)
  [[ -n "$json" ]] || { printf 'no usage snapshot this tick'; return 1; }
  # `(.data // .)` so the same reader works against the CLI envelope and against
  # a bare fixture. `dispatched == true` is an EXACT test, not a truthiness one:
  # null must not pass, and in jq `null` is falsy but `select(.dispatched)` would
  # also admit any non-false value a future field shape introduced.
  out=$(printf '%s' "$json" | jq -r --arg i "$ident" '
      (.data // .) | (.tasks // [])
      | map(select(.ident == $i))
      | if length == 0 then "none:no attributed turns for this row in the window"
        else ( map(select(.dispatched == true)) as $v
               | if ($v | length) == 0
                 then "none:attributed but UNVERIFIED (no /goal dispatch found in the window) — not chargeable"
                 else "ok:" + ([$v[].quota | numbers] | add // 0 | floor | tostring) end )
        end' 2>/dev/null) || { printf 'usage snapshot unparseable'; return 1; }
  case "$out" in
    ok:*)   printf '%s' "${out#ok:}"; return 0 ;;
    none:*) printf '%s' "${out#none:}"; return 1 ;;
    *)      printf 'usage snapshot unreadable'; return 1 ;;
  esac
}

# ── DIVE-10380 — A CAPPED AI KEY ALREADY BOUNDS THE SPEND; DO NOT ASK THE BUYER
#
# On a customer box the human who answers this gate is the buyer. A Market
# Publishers buyer who paid at 05:46 was asked at 05:58 whether a job that had
# used "2.4M against 200k" should keep going, with «stop here» recommended: a
# question nobody outside our board can answer, whose recommended answer kills
# the first report they came for. That box answers on ONE OpenRouter key with a
# hard weekly dollar cap, and OpenRouter stops every agent at that cap
# ([[a-partner-clients-usage-allowance-is-the-box-keys-cap]]). The per-row token
# budget adds nothing on such a box except the question.
#
# So: when the row's ASSIGNEE answers on an OpenRouter key that reports a
# definite cap (`limit` a positive number on GET /key), the breach is logged and
# NOT parked or gated. Only a definite answer exempts — no account file, a
# non-OpenRouter account, no network, an uncapped key (limit null) or a refused
# key all fall through to the normal park, so a flaky link never turns the guard
# off. Asked at most once per agent per tick, and only for a row that has
# already breached. Opt back in on a capped box: task_budget_capped_key=enforce.
_hb_agent_key_cap_usd() {  # <agent> -> the key's cap in USD on stdout; rc 0 only when definitely capped
  local ag="$1" f k out lim
  [[ "$ag" =~ ^[a-z][a-z0-9_-]{0,63}$ ]] || return 1
  f="${ENV_DIR}/${ag}-auth.env"
  [[ -r "$f" ]] || return 1
  # Only an account that really points the agent at OpenRouter: a stray sk-or-
  # key beside a Claude login is not what the agent spends on.
  grep -qE '^(ANTHROPIC_BASE_URL|OPENAI_BASE_URL|FIVEDIVE_CUSTOM_BASE_URL)=.?https://openrouter\.ai/' "$f" 2>/dev/null || return 1
  k=$(grep -oE 'sk-or-[A-Za-z0-9_-]{8,200}' "$f" 2>/dev/null | head -n1) || k=""
  [[ -n "$k" ]] || return 1
  # The key rides curl's stdin as a --config header, never argv (/proc is
  # readable by every seat on the box) — same as voice's _va_or_short.
  out=$(printf 'header = "Authorization: Bearer %s"\n' "$k" \
          | curl --config - -sSf --max-time 4 "${FIVE_OPENROUTER_API:-https://openrouter.ai/api/v1}/key" 2>/dev/null) || return 1
  lim=$(jq -r '(.data // .) | .limit | numbers' <<<"$out" 2>/dev/null) || return 1
  [[ -n "$lim" ]] && awk -v l="$lim" 'BEGIN { exit !(l + 0 > 0) }' || return 1
  printf '%s' "$lim"
}

_hb_task_budget_sweep() {  # <usage-json>
  local usage="${1-}" enforce dflt tier
  enforce=$(db "SELECT value FROM task_prefs WHERE key='task_budget_enforce';" 2>/dev/null || echo "")
  [[ "${enforce:-on}" == "off" ]] && return 0
  # The host pref overrides the built-in default; a MALFORMED pref falls back to
  # the built-in rather than to "no cap", because an operator who mistyped a cap
  # meant to have one (DIVE-3341's branch went the other way, when there was no
  # built-in default to fall back to).
  dflt=$(db "SELECT value FROM task_prefs WHERE key='task_budget_default';" 2>/dev/null || echo "")
  [[ "$dflt" =~ ^[1-9][0-9]*$ ]] || dflt="$_HB_TASK_BUDGET_DEFAULT"
  [[ "$dflt" =~ ^[1-9][0-9]*$ ]] || return 0
  tier=$(db "SELECT value FROM task_prefs WHERE key='task_budget_gate_tier';" 2>/dev/null || echo "")
  [[ "$tier" =~ ^[0-2]$ ]] || tier=1
  local capped_pref; capped_pref=$(db "SELECT value FROM task_prefs WHERE key='task_budget_capped_key';" 2>/dev/null || echo "")
  local -A _capcache=()

  local row tid tident title prio budget started assignee eff spent age cap
  while IFS= read -r row; do
    [[ -n "$row" ]] || continue
    IFS=$'\x1f' read -r tid tident title prio budget started assignee <<<"$row"
    [[ "$tid" =~ ^[0-9]+$ ]] || continue
    case "$budget" in
      none|NONE) continue ;;
      \$*)       continue ;;
      "")        eff="$dflt" ;;
      *)         [[ "$budget" =~ ^[1-9][0-9]*$ ]] || continue; eff="$budget" ;;
    esac
    if ! spent=$(printf '%s' "$usage" | _hb_task_verified_quota "$tident"); then
      _hb_log "[task-budget] ${tident} NOT charged — ${spent}. A budget is enforced only on a figure the dispatch cross-check verified (DIVE-2058/DIVE-4430); absence of evidence is not evidence of spend."
      continue
    fi
    [[ "$spent" =~ ^[0-9]+$ ]] || continue
    (( spent >= eff )) || continue

    # DIVE-10380: a capped key is the budget. Log, never park or ask.
    if [[ "$capped_pref" != "enforce" && -n "$assignee" ]]; then
      if [[ -z "${_capcache[$assignee]+x}" ]]; then
        cap=$(_hb_agent_key_cap_usd "$assignee") || cap=""
        _capcache[$assignee]="$cap"
      fi
      cap="${_capcache[$assignee]}"
      if [[ -n "$cap" ]]; then
        _hb_log "[task-budget] ${tident} over its token budget (${spent}/${eff} verified metered tok) but NOT parked: ${assignee} answers on an AI key capped at \$${cap}, and that cap already stops the spend (DIVE-10380). Park anyway with task_budget_capped_key=enforce."
        continue
      fi
    fi

    age=$(db "SELECT CAST((julianday('now')-julianday($(sqlq "$started")))*24 AS INT);" 2>/dev/null || echo "")
    local _park_pred="id=${tid} AND status IN ('todo','in_progress') AND parked_at IS NULL"
    # park_reason states the metric truthfully, and the truth is now different
    # from DIVE-3341's caveat: this figure IS the row's own, per-turn attributed
    # and cross-checked against a dispatch of this ident. Say that, and say what
    # it still excludes, rather than inheriting a warning that no longer applies.
    local _reason="reached its token budget (${spent}/${eff} metered tok) — parked by the heartbeat (DIVE-4430). The figure is this ROW's own: per-turn attribution, cross-checked against a /goal dispatch of ${tident} inside the reporting window (DIVE-2058). It counts input+output+cache-creation+cache-read, i.e. what the plan meter charges, and it EXCLUDES any Codex turns, whose rollouts are session-cumulative and cannot be assigned to a task window. Raise it with: 5dive task set-budget ${tident} <tokens>, or exempt the row with: 5dive task set-budget ${tident} none."
    db "BEGIN IMMEDIATE;
        $(_gate_archive_and_clear_sql task-budget "$_park_pred")
        UPDATE tasks
          SET status='blocked', parked_at=datetime('now'),
              park_reason=$(sqlq "$_reason"),
              need_type=NULL, ask=NULL, need_options=NULL, recommend=NULL, gate_mode=NULL
        WHERE ${_park_pred};
        COMMIT;"
    db "INSERT INTO task_prefs (key,value) VALUES ('task_budget_trips','1')
        ON CONFLICT(key) DO UPDATE SET value=CAST(CAST(value AS INT)+1 AS TEXT), updated_at=datetime('now');" 2>/dev/null || true
    # The title rides in the operator LOG, never in the ask: the ask is read by
    # someone who has never seen our board, and an ident plus a title is two
    # pieces of our vocabulary in a sentence that has room for neither.
    _hb_log "[task-budget] ${tident} breached budget (${spent}/${eff} verified metered tok, ${prio}, ~${age:-?}h) — parked + gated: ${title}"
    ledger_emit "task.budget_enforced" ident="$tident" task_id="$tid" \
      actor="task-engine" authority="heartbeat" \
      detail="verified quota ${spent} >= budget ${eff}; row parked and gated at tier ${tier}" 2>/dev/null || true
    # The gate goes on AFTER the park, because the park clears the gate columns
    # and would otherwise wipe the gate it just filed.
    ( cmd_task_need "$tid" --type=decision --tier="$tier" \
        --options="keep going|stop here" --recommend="stop here" \
        --ask="A job has used $(_hb_over_words "$spent" "$eff") the AI usage set aside for it$(_hb_age_words "$age"), so it is paused. Let it keep going, or stop it so someone can check why it needs this much?" ) >/dev/null 2>&1 || true
  done < <(db "SELECT id||x'1f'||COALESCE(ident,'')||x'1f'||COALESCE(REPLACE(title,x'1f',' '),'')||x'1f'||COALESCE(priority,'')||x'1f'||COALESCE(task_budget,'')||x'1f'||COALESCE(started_at,'')||x'1f'||COALESCE(assignee,'')
               FROM tasks
               WHERE status IN ('todo','in_progress') AND kind='standard'
                 AND parked_at IS NULL AND started_at IS NOT NULL;" 2>/dev/null)
  return 0
}

_hb_limit_alerts_sweep() {
  declare -F limit_alerts_check >/dev/null 2>&1 || return 0
  local out
  out=$(limit_alerts_check 0 2>/dev/null) || return 1
  jq -e '.skipped == true' <<<"$out" >/dev/null 2>&1 \
    && _hb_log "[limit-alerts] another tick's pass is still running; skipping this one so no alert is sent twice (DIVE-11285)"
  [[ "$(jq -r '.fired|length' <<<"$out" 2>/dev/null)" =~ ^[1-9] ]] \
    && _hb_log "[limit-alerts] $(jq -r '.fired|map("\(.account) \(.event)")|join(", ")' <<<"$out")"
  return 0
}

_hb_budget_sweep() {
  local out
  out=$(cmd_usage_budget_check 2>/dev/null) || return 1
  [[ -n "$out" && "$out" != "no budgets set"* ]] && _hb_log "[budget] ${out}"
  return 0
}

# DIVE-1434 transport-liveness canary. A claude-type agent delivers gate-ping tap
# buttons via its OWN getUpdates poller (task_need_notify curls the button, but the
# TAP that clears the gate arrives as a callback_query the agent's poller must
# consume). The poller bumps its bot.heartbeat beacon every ~3s (DIVE-818); if it
# dies — e.g. a restart left the single getUpdates slot unacquired — buttons still
# SEND but taps never land, so a gate silently can't be cleared from the phone. The
# original incident hid because gate_pinged_at (the stale-reminder batch) is the
# WRONG signal; this watches the RIGHT one. dev2's DIVE-1416 gap#3c canary watches
# the stale-reminder batch — complementary, different code path.
#
# _hb_poller_verdict: PURE decision for ONE agent (headless-tested). Echoes a
# one-line reason when the poller looks DEAD, nothing when healthy or not
# applicable. Claude and Codex seats write the beacon (DIVE-9623: telegram-codex's
# server.ts bumps ~/.codex/channels/telegram/bot.heartbeat every 3s, on the pane
# and as the dispatcher's adapter alike); grok/agy/pi use a wait_for_message loop
# with their own liveness, so they are skipped. Only PAIRED agents matter — an
# unpaired bot has no human whose taps could be dropped.
_hb_poller_verdict() {
  local type="$1" mtime="$2" now="$3" allowfrom="$4" thresh="$5" supposed="${6:-1}" uptime="${7:-}"
  [[ "$type" == "claude" || "$type" == "codex" ]] || return 0   # non-poller runtime — skip
  [[ "${allowfrom:-0}" -ge 1 ]] || return 0        # unpaired — no human to deafen
  # An operator-stopped agent (desiredState=stopped) or a unit that isn't active
  # has a stale beacon BY DEFINITION — that's not a dead transport. A
  # dead-but-desired-running unit is the supervisor's stuck class (it alarms
  # there), not ours; alarming here too would just fuel alarm-blindness. Caller
  # passes supposed=0 for either condition.
  [[ "${supposed}" == "1" ]] || return 0
  # DIVE-2384 restart grace. thresh carries the author's intent ("rides a
  # restart") but a restart could never reach it: the plugin's shutdown() UNLINKS
  # bot.heartbeat (telegram-pi/server.ts, telegram-codex/server.ts) and systemd
  # still reports the unit ACTIVE across the bounce, so a tick landing in the
  # unlink->first-bump gap fell into the mtime==0 branch below and returned
  # BEFORE thresh was ever read. Beacon age cannot measure a beacon that does not
  # exist — so grace on how long the UNIT has been active instead. Inside thresh
  # seconds of ActiveEnterTimestamp the poller has not had a fair chance to bump,
  # whether the beacon is absent (restart) or stale (rough kill left the file).
  # A genuinely dead poller keeps its unit active well past thresh and still
  # alarms, just one grace window later.
  #
  # uptime unresolvable (empty / non-numeric / clock skew) is NOT graced: the
  # caller passes "" and we fall through to alarm. A broken probe degrades to
  # the pre-fix behaviour and can never silently delete detection — the failure
  # this canary guards (a deaf channel = gates unclearable from the phone) is
  # real, so the safe default is a false alarm, not a missed death.
  if [[ "$uptime" =~ ^[0-9]+$ ]] && (( uptime <= thresh )); then
    return 0
  fi
  if [[ -z "$mtime" || "$mtime" == "0" ]]; then
    echo "no beacon (poller never started)"; return 0
  fi
  local age=$(( now - mtime ))
  (( age > thresh )) && echo "beacon ${age}s stale (poller dead — taps won't land)"
  return 0
}

# The alarm's rung-4 promise, made only where the ladder may act. Without the
# actions sentinel (the file cmd_supervisor.sh reads as _SUP_ACTIONS_FLAG) the
# supervisor records 'planned' rows and restarts nothing, so an alarm saying it
# will leaves the reader waiting on a restart that never comes. Read-only.
_hb_poller_rung4_sentence() {
  if [[ -f "${STATE_DIR}/supervisor.actions.enabled" ]]; then
    printf '%s' "The supervisor restarts a poller-dead seat on its own at rung 4. Its budget counts restarts that did NOT bring the poller back (1 per seat per 6h) plus a flap bound on all restarts (3 per 6h), so a recovery that WORKED no longer spends the allowance for the next episode (DIVE-3915) — if the seat is still dead after a restart, the budget is spent and it needs you."
  else
    printf '%s' "Nothing on this box restarts a poller-dead seat on its own (the supervisor's actions are off), so it needs you."
  fi
}

_hb_poller_liveness_sweep() {
  local reg; reg=$(registry_read 2>/dev/null) || return 0
  local now; now=$(date +%s)
  local thresh=120                                 # >> 3s beat; rides a restart/GC pause
  local -a dead=() dead_seats=() dead_tokens=() dead_access=()
  local name type allowfrom beacon mtime verdict uptime
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    type=$(jq -r --arg n "$name" '.agents[$n].type // "claude"' <<<"$reg")
    # Resolve this agent's paired channel (token + access.json) the same way the
    # gate-ttl sweep does — sets TASK_CH_ACCESS to <state_dir>/access.json.
    _task_agent_channel "$name" || continue
    # DIVE-9623: a codex seat's beacon is under ITS OWN state dir. The resolver
    # takes the first access.json it finds, claude's first, and a seat moved off
    # Claude can still hold an old one there whose beacon never moves again.
    if [[ "$type" == "codex" ]]; then
      local _cxd; _cxd=$(_tg_access_state_dir "agent-${name}" codex)
      [[ -r "${_cxd}/access.json" ]] || continue
      TASK_CH_ACCESS="${_cxd}/access.json"
    fi
    allowfrom=$(jq -r '(.allowFrom // []) | length' "$TASK_CH_ACCESS" 2>/dev/null || echo 0)
    beacon="${TASK_CH_ACCESS%/*}/bot.heartbeat"
    mtime=0; [[ -f "$beacon" ]] && mtime=$(stat -c %Y "$beacon" 2>/dev/null || echo 0)
    # supposed=1 only when this agent is BOTH desired-running and its unit is
    # actually active — otherwise a stale beacon is expected, not a dead poller.
    local desired supposed=1
    if [[ "$type" == "claude" || "$type" == "codex" ]]; then
      desired=$(jq -r --arg n "$name" '.agents[$n].desiredState // "running"' <<<"$reg")
      [[ "$desired" == "stopped" ]] && supposed=0
      (( supposed )) && ! systemctl is-active --quiet "5dive-agent@${name}.service" 2>/dev/null && supposed=0
    fi
    # DIVE-2384: seconds since the unit last entered ACTIVE, for the verdict's
    # restart grace. Left EMPTY when unresolvable (no such unit, systemd
    # unreachable, unparseable stamp, or a stamp in the future) — the verdict
    # reads empty as "not in grace" and alarms, so a broken probe never mutes a
    # real death.
    #
    # DIVE-5960: the clock is read PER SEAT, after the stamp. The sweep's `now` is
    # read once before a loop that took ~7s over 39 seats, so a seat the nightly
    # update restarted mid-sweep had a stamp AFTER `now`, the future-stamp guard
    # left uptime empty, and a 2s-old unit with its beacon unlinked alarmed "no
    # beacon". Read after the stamp, `seat_now >= aet` holds for any unit that is
    # already active, so the guard is left catching only real clock skew.
    local aet="" aet_epoch seat_now
    uptime=""
    if [[ "$type" == "claude" || "$type" == "codex" ]] && (( supposed )); then
      aet=$(systemctl show -p ActiveEnterTimestamp --value "5dive-agent@${name}.service" 2>/dev/null)
    fi
    seat_now=$(date +%s)
    if [[ -n "$aet" ]] && aet_epoch=$(date -d "$aet" +%s 2>/dev/null) \
       && [[ "$aet_epoch" =~ ^[0-9]+$ ]] && (( aet_epoch <= seat_now )); then
      uptime=$(( seat_now - aet_epoch ))
    fi
    verdict=$(_hb_poller_verdict "$type" "$mtime" "$seat_now" "$allowfrom" "$thresh" "$supposed" "$uptime")
    [[ -n "$verdict" ]] || continue
    dead+=("${name}: ${verdict}")
    # Kept per seat for the no-coordinator-channel fallback below: the seat's OWN
    # bot and its human(s). TASK_CH_* is overwritten by the next seat's lookup.
    dead_seats+=("$name"); dead_tokens+=("$TASK_CH_TOKEN"); dead_access+=("$TASK_CH_ACCESS")
  done < <(jq -r '.agents | keys[]?' <<<"$reg")

  local flag="${STATE_DIR}/poller-liveness.alarmed"
  if [[ ${#dead[@]} -eq 0 ]]; then
    # Self-clear: pollers healthy again → drop the throttle flag so the NEXT death
    # alarms immediately instead of waiting out a stale window.
    rm -f "$flag" 2>/dev/null || true
    return 0
  fi
  # Throttle to one alarm per hour (flag mtime) so a persistent dead poller pings
  # once, not every tick. Always log so the tick record shows it every pass.
  _hb_log "[poller-liveness] DEAD: ${dead[*]}"
  if [[ -f "$flag" ]] && (( now - $(stat -c %Y "$flag" 2>/dev/null || echo 0) < 3600 )); then
    return 0
  fi
  : > "$flag" 2>/dev/null || true
  local rung4; rung4=$(_hb_poller_rung4_sentence)
  local coord; coord=$(_task_resolve_coordinator 2>/dev/null)
  # The coordinator is an AGENT; the alarm reaches a person only when it holds a
  # paired channel to relay through. Measured 2026-09-26: the coordinator had
  # none, 16 seats were deaf after an update restart, and the alarm sat in one
  # pane for 50 minutes. So with no channel there, each dead seat's own bot tells
  # its own human(s) — sendMessage needs no poller, only the token. Same shape as
  # the gate re-nag's per-filer fallback above (DIVE-3742/4365).
  if [[ -z "$coord" ]] || ! _task_agent_channel "$coord"; then
    _hb_log "[poller-liveness] coordinator ${coord:-(none)} has no paired channel; alarming each dead seat's own human"
    local i chat
    for i in "${!dead_seats[@]}"; do
      while IFS= read -r chat; do
        [[ "$chat" =~ ^-?[0-9]+$ ]] || continue
        _gate_channel_api "${dead_tokens[$i]}" sendMessage -d "chat_id=${chat}" \
          --data-urlencode "text=${dead_seats[$i]} cannot receive your Telegram messages right now (its poller is not running). Fix: sudo 5dive agent restart ${dead_seats[$i]}" \
          >/dev/null 2>&1 || true
      done < <(jq -r '(.allowFrom // [])[] | tostring' "${dead_access[$i]}" 2>/dev/null)
    done
  fi
  if [[ -n "$coord" ]]; then
    # DIVE-3753 retires DIVE-2384's prohibition and REPLACES it, in the same
    # change that gave the supervisor ladder a restart rung — the alarm and the
    # ladder must not prescribe opposite things about the same seat.
    #
    # What DIVE-2384 got right and keeps: scope it to the ONE named seat and
    # confirm before acting. A plural remedy on a fleet-wide alarm is a
    # fleet-wide action, and that was the 17:00:05 fire that named six agents.
    #
    # What is RETIRED: "do NOT blanket-restart: a restart deletes the beacon and
    # re-arms this alarm". True of the BEACON (shutdown() unlinks it), false of
    # the POLLER, and the two were conflated into standing advice that turned
    # the only working remedy into a prohibition. Measured 2026-08-26 on two
    # seats (DIVE-3748): launcher=0/server=0 before, 1/1 nine seconds after
    # `5dive agent restart`. Recency-of-restart correlates with the broken state
    # because the failure happens AT channel start — the correlate points at the
    # moment of the defect, not at its cause.
    #
    # And the CONFIRM step changes with it: the beacon collapses three
    # distinguishable states into one string (never started / dependency failure
    # / genuinely dead), so bot.pid + bot.heartbeat cannot tell a human which
    # one they have. The process table can — but ONLY if the pattern names both
    # entry points. DIVE-3752 put a recording launcher in front of the poller,
    # so a seat on 5dive-plugins >= that release runs `bun start.ts` and a seat
    # on an older cache (and every telegram-<x> variant) still runs
    # `bun server.ts`; a remedy pinned to one of them reads ZERO on half the
    # fleet and tells the human to restart a seat that is fine. `bun
    # (start|server)\.ts` is the clean count — the launcher's own argv is
    # `bun run --cwd .../telegram/<ver> ... start`, which also matches plugin
    # HOOKS, so it is not usable here.
    #
    # DIVE-818 / DIVE-1434 are provenance refs from code comments, NOT board
    # rows — say so, or the reader looks them up and hits "no such task".
    ( _5DIVE_SYSTEM_NOTICE=1 cmd_send "$coord" --message="🔴 Telegram poller DEAD on: ${dead[*]}. Gate-ping tap buttons still SEND but the human's TAP won't land (getUpdates slot not held) — those gates can't be cleared from the phone. CONFIRM BEFORE ACTING, one seat at a time — do not blanket-restart the fleet. Count the poller for the named agent: pgrep -u agent-<name> -f 'bun (start|server)\.ts' (BOTH names — the plugin's launcher is start.ts since DIVE-3752, older caches and the non-claude variants still run server.ts; the beacon alone cannot separate 'never started' from 'genuinely dead'; the process table can). Zero —> restart THAT ONE agent (5dive agent restart <name>); a poller should appear within ~10s, measured at 9. ${rung4} (Canary provenance — code refs, not board rows: DIVE-1434 canary, DIVE-818 single-getUpdates-slot incident, DIVE-2384 restart grace, DIVE-3748 the three-state measurement, DIVE-3753 the rung-4 restart. Re-pings hourly until healthy.)" ) >/dev/null 2>&1 || true
  fi
  return 0
}

# ---------------------------------------------------------------------------
# An agent's unanswered question reaches a person when its seat has no channel.
#
# THE DEFECT (measured 2026-09-26 on 0.54.0): a seat with no paired channel that
# ends its turn on a question waits forever, because nothing in 5dive reads what
# an agent asks. DIVE-611 made the heartbeat's OWN poller alarm reach a person,
# not the agents' questions. At 01:16:44Z marcus (no channel: every tick logs
# "gate notifier marcus has no paired channel") ended its turn with "Should I
# restart claude-swan on its own as a test? …". No person saw it, and 16 seats
# stayed deaf on Telegram until an outside restart at 02:06Z.
#
# SCOPE: a seat whose unit is active, that has NO channel of its own (so no
# person can see it), whose turn has ENDED, and whose last assistant text is not
# the one this sweep judged last time (a hash per seat under STATE_DIR, so one
# text is forwarded once).
#
# ONCE MEANS DELIVERED, NOT ATTEMPTED. The judged-text hash (<seat>.last) is
# written only on a TERMINAL outcome: the base reads no ask, reflex holds, or at
# least one chat confirmed the send. A failed send (0 confirmed) or no paired
# channel resolving yet is not terminal — the text goes to <seat>.retry
# (`<hash> <attempts> <due epoch>`) and a later tick sends it again, even with the
# transcript untouched, backing off (_hb_stuck_q_backoff) so an unroutable seat
# logs a handful of times, not every tick. It ends when a send lands, the seat
# says something else, or the turn ages past _HB_STUCK_Q_MAX_AGE_MIN. A retry does
# not ask reflex again: a pending retry exists only because it said forward.
#
# TWO TIERS, because reflex is optional and most boxes do not have it:
#   base    every box, local, nothing leaves it: the text's final paragraph has
#           a sentence ending in '?' or a direct ask phrase. It over-forwards on
#           purpose — a rhetorical '?' costs the person one glance; a missed ask
#           costs the seat its whole wait.
#   reflex  only where the owner opted in, through the SAME gate the gate-answer
#           shadow uses (reflex_shadow_model: a reflex model set on the box; a
#           key alone is not enough). Asked only when the base says yes; it
#           forwards on asks_human at >= _HB_STUCK_Q_REFLEX_CONF and fails OPEN to
#           the base when it cannot answer. Only the last assistant text leaves
#           the box, capped at _HB_STUCK_Q_TEXT_MAX, never the transcript, and the
#           receipt holds the decision and confidence only, never text — the rule
#           main set for the reaper's stuck receipt above.
#
# The seat's own pairing does not exist (that is the premise), so the forward
# goes through the seat's gate notifier when that seat holds a channel, else the
# nearest paired seat up its org chain — the same Bot API send the poller
# alarm's per-seat fallback uses.
#
# DIVE-5113: A RUNNING AGENT UP THE CHAIN IS ASKED FIRST, AND A PERSON GETS ONLY
# THE ASK. At 05:22:17Z on 2026-09-28 ops ended its turn on "Decision for you:
# should I file this as a high row and open the PR?" — a question for its LEAD,
# main, a running agent. The sweep sent it through main's bot to the owner's
# phone instead, as the raw last 1500 chars cut from the FRONT, so it opened
# mid-word ("…t-watch") with markdown, paths and idents. Now:
#   - the nearest running agent above the seat (its org parent, then the gate
#     notifier, then the rest of the chain; _hb_stuck_q_lead) gets it over
#     `agent send`, cut at a paragraph or sentence boundary, never mid-word. A
#     person is paged only when no agent up the chain is running. When the lead's
#     own answer is a question for a person, the lead asks it on its own channel,
#     or this sweep forwards it from the lead's seat on a later tick.
#   - the Bot API send carries the final paragraph only, markdown stripped, cut
#     at a sentence boundary to _HB_STUCK_Q_HUMAN_WORDS (_hb_stuck_q_plain_ask).
#   - the envelope says task-engine, not the seat: cmd_send refuses a root
#     process claiming a registered agent's name (DIVE-2183), so the seat is
#     named in the text instead.
# One text is still delivered once, on the same hash/retry/backoff state.
_HB_STUCK_Q_TEXT_MAX=1500
_HB_STUCK_Q_HUMAN_WORDS=60
_HB_STUCK_Q_MAX_AGE_MIN=1440     # a first tick after install forwards nothing older
_HB_STUCK_Q_REFLEX_CONF=0.9
_HB_STUCK_Q_REFLEX_TIMEOUT=15
_HB_STUCK_Q_RETRY_BASE_S=300    # one tick; the retry delay doubles from here
_HB_STUCK_Q_RETRY_MAX_S=3600
_HB_STUCK_Q_QMARK_RE='[?]([[:space:]"*_`)]|$)'
_HB_STUCK_Q_ASK_RE='(^|[^[:alpha:]])(need you to|please confirm|should i|can you|waiting for your)([^[:alpha:]]|$)'
_HB_STUCK_Q_OPTIONS='asks_human,progress,report,idle'
_HB_STUCK_Q_SENDER=stuck-question   # relayed agent words: never the droppable task-engine class

# `_hb_seat_ended_turn_text <agent>` — the seat's last assistant text when its
# turn has ENDED, else rc 1. Ended = the last user/assistant record of the newest
# interactive transcript is an assistant record with stop_reason end_turn. Claude
# Code stamps a message's FINAL stop_reason on every record of it, so text that
# precedes a tool call reads tool_use (measured on this box: 128 text records
# tool_use, 23 end_turn). The system records written after a turn
# (stop_hook_summary, turn_duration, cost-state) are neither and are skipped.
#
# HEADLESS RUNS ARE WALKED PAST. Every 6h the memory distiller runs `claude -p`
# in the seat's home, and its transcript (entrypoint sdk-cli) is then the newest
# file — at 01:15:20Z it was, 84s before marcus asked. A headless run has nobody
# waiting on it. Newlines are kept: the base reads the final PARAGRAPH.
#
# DIVE-8084: when the turn (every record since the last prompt that is not a
# tool result) ran a `5dive task need` tool call that did not error, the text is
# prefixed with $_HB_STUCK_Q_GATE_MARK. A task gate owns that ask and its own
# rail pages for it, hold and withdrawal included, so the sweep must not. Read
# from the tool CALLS, never the text: a reply that quotes `5dive task need` filed
# nothing, and a gate withdrawn before the tick still owned the ask.
_HB_STUCK_Q_GATE_MARK=$'\002gate\n'
_HB_STUCK_Q_GATE_RE='(^|[;&|(`\n])[ \t]*(sudo[ \t]+)?([A-Za-z_][A-Za-z0-9_]*=[^ \t]*[ \t]+)*([^ \t;&|]*/)?5dive[ \t]+task[ \t]+need([ \t]|$)'
#
# DIVE-9651: a Codex seat's transcript is its rollouts (src/lib/codex_rollout.sh),
# listed with the Claude ones by _hb_seat_transcripts and read by
# _hb_codex_ended_turn_text. Ended = the last turn marker is a task_complete with
# no error; its last_agent_message is the text. A `codex exec` run (memory
# consolidation, the quota probe) and a sub-agent's rollout have nobody waiting
# on them and are walked past like a headless Claude run.
_hb_seat_transcripts() { # <agent> — "<mtime> <size> <path>" per transcript, newest first
  local home="${_HB_SEAT_HOME_ROOT}/agent-${1}"
  { find "$home/.claude/projects" -mindepth 2 -maxdepth 2 -type f -name '*.jsonl' -printf '%T@ %s %p\n' 2>/dev/null
    find "$home/.codex/sessions" -mindepth 4 -maxdepth 4 -type f -name 'rollout-*.jsonl' -printf '%T@ %s %p\n' 2>/dev/null
  } | sort -rn
}
_hb_codex_ended_turn_text() { # <rollout> — text, or \001headless / \001busy / \001none
  local tx="$1" src
  src=$(head -n 1 "$tx" 2>/dev/null | jq -r 'select(.type == "session_meta") | .payload
          | if ((.source | type) == "object") or .source == "exec" or .originator == "codex_exec" then "headless" else "seat" end' 2>/dev/null) || src=""
  [[ "$src" == headless ]] && { printf '\001headless'; return 0; }
  tail -n "$_HB_CARRYOVER_TAIL_LINES" "$tx" 2>/dev/null | jq -rRn --arg re "$_HB_STUCK_Q_GATE_RE" --arg mark "$_HB_STUCK_Q_GATE_MARK" '
    [ inputs | fromjson? | select(type == "object" and .type == "event_msg") | .payload | select(type == "object") ] as $e
    | ([ $e | to_entries[] | select(.value.type == "task_started" or .value.type == "task_complete" or .value.type == "turn_aborted") ] | last) as $m
    | if $m == null then "\u0001none"
      elif $m.value.type != "task_complete" or $m.value.error != null then "\u0001busy"
      else ([ $e[:$m.key] | to_entries[] | select(.value.type == "task_started") | .key ] | max // -1) as $s
        | ([ $e[($s + 1):$m.key][] | select(.type == "item_completed" and (.item.type? // "") == "CommandExecution" and (.item.exit_code? // 1) == 0)
             | (.item.command | if type == "array" then (.[-1] // "") else . end)
             | select(type == "string" and test($re)) ] | length > 0) as $gated
        | (if $gated then $mark else "" end) + ($m.value.last_agent_message // "")
      end' 2>/dev/null
}
_hb_seat_ended_turn_text() { # <agent>
  local name="$1" tx out now mt n=0 _sz list
  now=$(date +%s)
  # Capture the list first: the loop returns early, and a process
  # substitution on a corpus function would be cut mid-write (EPIPE guard).
  list=$(_hb_seat_transcripts "$name")
  while IFS=' ' read -r mt _sz tx; do
    [[ -n "$tx" ]] || continue
    n=$((n + 1)); (( n <= 5 )) || return 1
    [[ -r "$tx" ]] || continue
    mt=${mt%%.*}; [[ "$mt" =~ ^[0-9]+$ ]] || continue
    (( now - mt <= _HB_STUCK_Q_MAX_AGE_MIN * 60 )) || return 1
    if [[ "$tx" == */.codex/sessions/*/rollout-*.jsonl ]]; then
      out=$(_hb_codex_ended_turn_text "$tx") || continue
      case "$out" in
        $'\001headless') continue ;;
        $'\001'*|'') return 1 ;;
      esac
      printf '%s' "$out"; return 0
    fi
    out=$(tail -n "$_HB_CARRYOVER_TAIL_LINES" "$tx" 2>/dev/null | jq -rRn --arg re "$_HB_STUCK_Q_GATE_RE" --arg mark "$_HB_STUCK_Q_GATE_MARK" '
      def blocks: (.message.content // []) | if type == "array" then .[] | select(type == "object") else empty end;
      [ inputs | fromjson? | select(type == "object" and (.type == "user" or .type == "assistant")) ] as $r
      | if ($r | length) == 0 then "\u0001none"
        elif ($r[-1].entrypoint // "") == "sdk-cli" then "\u0001headless"
        elif $r[-1].type != "assistant" or ($r[-1].message.stop_reason // "") != "end_turn" then "\u0001busy"
        else ([ $r | to_entries[] | select(.value.type == "user") | .key ] | max // -1) as $u
          | ([ $r | to_entries[] | select(.value.type == "user" and ([.value | blocks | select(.type == "tool_result")] | length) == 0) | .key ] | max // -1) as $p
          | [ $r[($p + 1):][] | blocks | select(.type == "tool_result" and .is_error == true) | .tool_use_id ] as $failed
          | ([ $r[($p + 1):][] | select(.type == "assistant") | blocks
               | select(.type == "tool_use" and ((.input.command? // null) | type) == "string" and (.input.command | test($re)))
               | .id | select(. as $i | $failed | index([$i]) | not) ] | length > 0) as $gated
          | (if $gated then $mark else "" end)
            + ([ $r[($u + 1):][] | blocks | select(.type == "text") | .text ] | join("\n\n"))
        end' 2>/dev/null) || continue
    case "$out" in
      $'\001headless') continue ;;
      $'\001'*|'') return 1 ;;
    esac
    printf '%s' "$out"; return 0
  done <<<"$list"
  return 1
}

# `_hb_stuck_q_unquoted <text>` — the text with the words the seat QUOTED cut
# out: fenced code (to one word, so a fence that is the final paragraph stays
# one), inline code, and "…"/“…” spans. A '?' in there is a label, a command or
# someone else's words, not the seat asking (DIVE-6515: clicker's finished
# report quoted Chrome's "Restore pages?" bubble and reached its lead as
# waiting for an answer, 3 times; with no reflex model the base alone decides).
# A jq failure prints the text unchanged: the base then reads as before.
_hb_stuck_q_unquoted() { # <text>
  printf '%s' "$1" | jq -rRs 'gsub("```[\\s\\S]*?```"; "code") | gsub("`[^`\n]*`"; "")
    | gsub("\"[^\"\n]*\""; "") | gsub("“[^”\n]*”"; "")' 2>/dev/null || printf '%s\n' "$1"
}

# `_hb_stuck_base_asks <text>` — the base tier. rc 0 when the final paragraph
# (the text after its last blank line) asks a person something, in the seat's
# own words (_hb_stuck_q_unquoted).
_hb_stuck_base_asks() { # <text>
  local para
  para=$(_hb_stuck_q_unquoted "$1" | awk 'BEGIN { RS = "" } { p = $0 } END { print p }')
  [[ -n "$para" ]] || return 1
  grep -qE "$_HB_STUCK_Q_QMARK_RE" <<<"$para" && return 0
  grep -qiE "$_HB_STUCK_Q_ASK_RE" <<<"$para"
}

# `_hb_stuck_fenced_reply <text>` — rc 0 when the turn carries an `agent ask`
# reply fence (`<5dive-r:<id>>`, the marker cmd_agent_ask asks for). That text
# is the answer a synchronous caller is still polling the pane for, so a "?" in
# it is a question to THAT caller, not one a lead or a person should answer for
# the seat (DIVE-6015: amir's first-job reply, ending "Want me to rewrite the
# hero copy first?", reached ceo as "waiting for an answer" while the ask that
# owned it was still polling). Only a COMPLETE fence counts: an opener, a
# non-blank answer, then the closer for the same id. A seat that merely quotes
# a marker (debugging `agent ask`, or the echoed empty pair) and ends on a real
# question to its lead is still forwarded.
_hb_stuck_fenced_reply() { # <text>
  local t="$1" id rest body
  while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    rest=$t
    while [[ "$rest" == *"<5dive-r:${id}>"* ]]; do   # every opener, not just the first
      rest=${rest#*"<5dive-r:${id}>"}
      [[ "$rest" == *"</5dive-r:${id}>"* ]] || break
      body=${rest%%"</5dive-r:${id}>"*}
      [[ "$body" =~ [^[:space:]] ]] && return 0
    done
  done < <(grep -oE '<5dive-r:[A-Za-z0-9]{1,32}>' <<<"$t" | sed 's/^<5dive-r://; s/>$//' | sort -u)
  return 1
}

# `_hb_stuck_reflex <seat> <text> <model>` — the reflex tier's one call. Prints
# `forward` or `hold` and writes the receipt either way. A timeout, an error or
# an invalid pick is `forward`: the base already said yes, and a reflex that
# cannot answer must not silence it. A pick with no confidence (the chat api
# returns none) stands on the pick alone.
_hb_stuck_reflex() { # <seat> <text> <model>
  local seat="$1" text="$2" model="$3" req resp rc err="" choice="" conf="null" verdict=forward
  req=$(jq -cn --arg t "$text" --arg o "$_HB_STUCK_Q_OPTIONS" \
    --arg q "Is this agent's latest output waiting for a human to answer or approve something?" '
    {policy: "stuck", version: 1, type: "choice", instructions: $q,
     criteria: {asks_human: "It asks a person a question, or to approve, confirm or choose something, and waits for the answer.",
                progress: "It reports work still under way; the agent carries on without an answer.",
                report: "It reports finished work or findings; nothing is needed from a person, even if it contains a rhetorical question.",
                idle: "It is an idle or acknowledgement line with nothing in it for a person."},
     options: ($o | split(",")), state: {output: $t}}') || { printf 'forward'; return 0; }
  resp=$(_reflex_endpoint_decide "$model" "$_HB_STUCK_Q_REFLEX_TIMEOUT" <<<"$req" 2>/dev/null); rc=$?
  resp="${resp%%$'\n'*}"
  if (( rc == 124 )); then err="timeout"
  elif ! jq -e 'type == "object"' <<<"$resp" >/dev/null 2>&1; then err="no_response"
  else
    choice=$(jq -r '.choice // empty | strings' <<<"$resp" 2>/dev/null)
    if [[ -z "$choice" ]]; then err=$(jq -r '.error // "no_choice" | tostring | .[0:120]' <<<"$resp" 2>/dev/null)
    elif [[ ",${_HB_STUCK_Q_OPTIONS}," != *",${choice},"* ]]; then err="invalid_choice"; choice=""
    else conf=$(jq -c '.confidence | if type == "number" then . else null end' <<<"$resp" 2>/dev/null) || conf="null"
    fi
  fi
  if [[ -z "$err" ]]; then
    if [[ "$choice" != asks_human ]]; then verdict=hold
    elif [[ "$conf" != null ]] && ! jq -en --argjson c "$conf" --argjson m "$_HB_STUCK_Q_REFLEX_CONF" '$c >= $m' >/dev/null 2>&1; then verdict=hold
    fi
  fi
  reflex_receipt policy=stuck actor="$seat" authority="heartbeat" \
    result="${choice:-none}" candidates="$_HB_STUCK_Q_OPTIONS" confidence="${conf:-null}" \
    fallback="$([[ -n "$err" ]] && echo true || echo false)" \
    backend="$(jq -cn --arg m "$model" --arg a "$(reflex_adapter_name 2>/dev/null)" '{adapter: $a, model: $m}')" \
    signals='{"question":"waiting-for-human","base":"asks"}' \
    effect="$(jq -cn --arg s "$seat" --arg v "$verdict" --arg e "$err" \
                '{seat: $s, forwarded: ($v == "forward")} + (if $e == "" then {} else {error: $e} end)')" \
    2>/dev/null || true
  printf '%s' "$verdict"
}

# Resolves the person-facing channel for a channel-less seat into TASK_CH_*: its
# gate notifier when that seat holds a channel, else the nearest paired seat up
# its chain (_task_chain_channel ends at the coordinator). Never call it inside
# $( ) — the TASK_CH_* it sets would die with the subshell.
_hb_stuck_q_route() { # <seat>
  local n=""
  n=$(_task_resolve_gate_notifier "$1" 2>/dev/null) || n=""
  if [[ -n "$n" && "$n" != "$1" ]] && _task_agent_channel "$n"; then return 0; fi
  _task_chain_channel "$1"
}

# `_hb_stuck_q_lead <seat>` — DIVE-5113. The nearest RUNNING agent above the
# seat: its org parent, then its gate notifier, then the rest of its escalation
# chain (which ends at the coordinator). Running = its agent unit is active, the
# same test the sweep puts to the seat itself; an org node that is a person has
# no unit and is never picked. Prints the name, rc 1 when nobody is running.
_hb_stuck_q_lead() { # <seat>
  local seat="$1" n="" c seen=$'\n'
  local -a chain=() cands=()
  mapfile -t chain < <(_task_escalation_chain "$seat" 2>/dev/null)
  n=$(_task_resolve_gate_notifier "$seat" 2>/dev/null) || n=""
  (( ${#chain[@]} )) && cands+=("${chain[0]}")
  [[ -n "$n" ]] && cands+=("$n")
  cands+=("${chain[@]:1}")
  for c in "${cands[@]}"; do
    [[ -n "$c" && "$c" != "$seat" && "$c" =~ ^[A-Za-z0-9._-]+$ ]] || continue
    [[ "$seen" == *$'\n'"$c"$'\n'* ]] && continue
    seen+="${c}"$'\n'
    systemctl is-active --quiet "5dive-agent@${c}.service" 2>/dev/null || continue
    printf '%s' "$c"; return 0
  done
  return 1
}

# `_hb_stuck_q_tail <text> <max>` — the text itself when it fits, else its last
# <max> chars moved forward to the first paragraph start, else the first
# sentence start, else the first word start. Never opens mid-word.
_hb_stuck_q_tail() { # <text> <max>
  local t="$1" max="$2" cut re='[.?!]["'"'"')]*[[:space:]]+(.*)$'
  (( ${#t} <= max )) && { printf '%s' "$t"; return 0; }
  t="${t: -max}"
  if [[ "$t" == *$'\n\n'* ]]; then cut="${t#*$'\n\n'}"
  elif [[ "$t" =~ $re ]]; then cut="${BASH_REMATCH[1]}"
  else cut="${t#*[[:space:]]}"
  fi
  cut="${cut#"${cut%%[![:space:]]*}"}"
  [[ -n "$cut" ]] || cut="$t"
  printf '%s' "$cut"
}

# `_hb_stuck_q_plain_ask <text>` — what a PERSON receives: the final paragraph
# (the one the base tier read the ask in), markdown stripped, on one line. Over
# _HB_STUCK_Q_HUMAN_WORDS it starts at the first sentence that asks and keeps
# whole sentences while they fit; a single asking sentence longer than that is
# cut at a word with a trailing "…". Never from the front mid-word.
_hb_stuck_q_plain_ask() { # <text>
  local para s sq out="" w=0 sw started=0 i
  local -a sents=()
  para=$(printf '%s\n' "$1" | awk 'BEGIN { RS = "" } { p = $0 } END { print p }' \
    | sed -E 's/\[([^]]*)\]\([^)]*\)/\1/g; s/^[[:space:]]*(#+|[-*+>]|[0-9]+[.)])[[:space:]]+//; s/\*\*|__|[*`]//g' \
    | tr '\n' ' ' | tr -s '[:space:]' ' ')
  para="${para# }"; para="${para% }"
  if (( $(wc -w <<<"$para") <= _HB_STUCK_Q_HUMAN_WORDS )); then printf '%s' "$para"; return 0; fi
  mapfile -t sents < <(sed -E 's/([.?!]["'\'')]*) +/\1\n/g' <<<"$para")
  for s in "${sents[@]}"; do
    [[ -n "$s" ]] || continue
    if (( ! started )); then
      sq=$(_hb_stuck_q_unquoted "$s")
      grep -qE "$_HB_STUCK_Q_QMARK_RE" <<<"$sq" || grep -qiE "$_HB_STUCK_Q_ASK_RE" <<<"$sq" || continue
      started=1
    fi
    sw=$(wc -w <<<"$s")
    if (( w + sw > _HB_STUCK_Q_HUMAN_WORDS )); then
      (( w == 0 )) && out="$(tr ' ' '\n' <<<"$s" | head -n "$_HB_STUCK_Q_HUMAN_WORDS" | tr '\n' ' ')" && out="${out% }…"
      break
    fi
    out+="${out:+ }${s}"; w=$((w + sw))
  done
  # No sentence reads as an ask on its own (the '?' sat in a quote the split
  # moved): the last sentences that fit, so the ask the base read is kept.
  if [[ -z "$out" ]]; then
    w=0
    for (( i = ${#sents[@]} - 1; i >= 0; i-- )); do
      s="${sents[i]}"; [[ -n "$s" ]] || continue
      sw=$(wc -w <<<"$s")
      (( w + sw > _HB_STUCK_Q_HUMAN_WORDS )) && break
      out="${s}${out:+ }${out}"; w=$((w + sw))
    done
    [[ -n "$out" ]] || { out="$(tr ' ' '\n' <<<"${sents[-1]}" | tail -n "$_HB_STUCK_Q_HUMAN_WORDS" | tr '\n' ' ')"; out="…${out% }"; }
  fi
  printf '%s' "$out"
}

# The agent route's one send, a function so the harness can replace the rail.
#
# NOT from=task-engine. That envelope is the class the a2a spool may DROP:
# _a2a_stale_nudge_reason re-derives a task-engine message from the first DIVE-
# ident in it and unlinks it at drain when that row is done or on another seat.
# The text here is the seat's own words, which usually name the seat's own row,
# so a busy lead's spool would delete the question with rc 0 already returned and
# the sweep gone terminal: nobody would receive it (quinn, DIVE-5113 iteration 1).
# A synthetic label that is not a registered agent passes the forgery guard
# (envelope_peer_forgery: ok:synthetic-label) and is never matched as a nudge.
_hb_stuck_q_agent_send() { # <lead> <seat> <text>
  ( _5DIVE_SYSTEM_NOTICE=1 cmd_send "$1" --from="$_HB_STUCK_Q_SENDER" --message="${2} ended its turn waiting for an answer, and you are the nearest running agent above it. Its last words:"$'\n\n'"${3}"$'\n\n'"Answer with 5dive agent send ${2} '…'. If only a person can decide, ask your human." ) >/dev/null 2>&1
}

# The sweep's clock, a function so the harness can move time past a backoff.
_hb_stuck_q_now() { date +%s; }

# `_hb_stuck_q_backoff <attempts>` — seconds until the next try after <attempts>
# failed ones: the first failure retries on the very next tick, then 10, 20, 40
# minutes, then hourly.
_hb_stuck_q_backoff() { # <attempts>
  local n="$1" d
  (( n <= 1 )) && { printf '0'; return 0; }
  d=$(( _HB_STUCK_Q_RETRY_BASE_S << (n - 1) ))
  (( n > 12 || d > _HB_STUCK_Q_RETRY_MAX_S )) && d=$_HB_STUCK_Q_RETRY_MAX_S
  printf '%s' "$d"
}

_hb_stuck_question_sweep() {
  declare -F _task_agent_channel >/dev/null 2>&1 || return 0
  # No channel anywhere on the box (solo, CI): there is nobody to forward to.
  _task_deployment_has_channels || return 0
  local reg; reg=$(registry_read 2>/dev/null) || return 0
  local dir="${STATE_DIR}/stuck-question" model="" name key text hash chat sent now
  local r_hash r_n r_due retrying full lead ask gated
  mkdir -p "$dir" 2>/dev/null || return 0
  model=$(reflex_shadow_model 2>/dev/null) || model=""
  now=$(_hb_stuck_q_now)
  while IFS= read -r name; do
    [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || continue
    systemctl is-active --quiet "5dive-agent@${name}.service" 2>/dev/null || continue
    _task_agent_channel "$name" && continue          # a person already sees this seat
    # One stat per seat per tick; the transcript is parsed only when it moved, or
    # when an undelivered question is due for another try.
    key=$(_hb_seat_transcripts "$name" | head -1)     # DIVE-9651: Codex rollouts too
    [[ -n "$key" ]] || continue
    r_hash="" r_n=0 r_due=0
    [[ -f "$dir/${name}.retry" ]] && read -r r_hash r_n r_due < "$dir/${name}.retry" 2>/dev/null || true
    [[ "$r_n" =~ ^[0-9]+$ && "$r_due" =~ ^[0-9]+$ ]] || { r_hash="" r_n=0 r_due=0; }
    if [[ "$key" == "$(cat "$dir/${name}.tx" 2>/dev/null)" ]]; then
      [[ -n "$r_hash" ]] && (( now >= r_due )) || continue
    fi
    printf '%s\n' "$key" > "$dir/${name}.tx" 2>/dev/null || true
    text=$(_hb_seat_ended_turn_text "$name") || continue
    gated=0
    [[ "$text" == "$_HB_STUCK_Q_GATE_MARK"* ]] && { gated=1; text=${text#"$_HB_STUCK_Q_GATE_MARK"}; }
    hash=$(printf '%s' "$text" | sha256sum | cut -c1-32)
    [[ "$hash" == "$(cat "$dir/${name}.last" 2>/dev/null)" ]] && continue
    retrying=0
    if [[ "$hash" == "$r_hash" ]]; then
      (( now >= r_due )) || continue                 # touched mid-backoff: wait it out
      retrying=1
    else
      r_n=0                                          # a new text starts its own count
    fi
    if ! _hb_stuck_base_asks "$text"; then           # terminal: nothing asked
      printf '%s\n' "$hash" > "$dir/${name}.last" 2>/dev/null || true
      rm -f "$dir/${name}.retry"; continue
    fi
    if _hb_stuck_fenced_reply "$text"; then          # terminal: an `agent ask` caller owns it
      printf '%s\n' "$hash" > "$dir/${name}.last" 2>/dev/null || true
      rm -f "$dir/${name}.retry"
      _hb_log "[stuck-question] ${name}: its last turn is a fenced agent-ask reply; the asking caller reads it, nothing forwarded"
      continue
    fi
    if (( gated )); then                             # terminal: a task gate owns it (DIVE-8084)
      printf '%s\n' "$hash" > "$dir/${name}.last" 2>/dev/null || true
      rm -f "$dir/${name}.retry"
      _hb_log "[stuck-question] ${name}: its last turn filed a task gate (5dive task need); the gate owns this ask, nothing forwarded"
      continue
    fi
    full="$text"
    (( ${#text} > _HB_STUCK_Q_TEXT_MAX )) && text="…${text: -_HB_STUCK_Q_TEXT_MAX}"   # the reflex model's input only
    if (( ! retrying )) && [[ -n "$model" && "$(_hb_stuck_reflex "$name" "$text" "$model")" == hold ]]; then
      printf '%s\n' "$hash" > "$dir/${name}.last" 2>/dev/null || true   # terminal: reflex held
      rm -f "$dir/${name}.retry"
      _hb_log "[stuck-question] ${name}: the base read an ask and reflex did not; receipt only, nothing forwarded"
      continue
    fi
    r_n=$((r_n + 1))
    if lead=$(_hb_stuck_q_lead "$name"); then       # DIVE-5113: an agent above it answers first
      if _hb_stuck_q_agent_send "$lead" "$name" "$(_hb_stuck_q_tail "$full" "$_HB_STUCK_Q_TEXT_MAX")"; then
        printf '%s\n' "$hash" > "$dir/${name}.last" 2>/dev/null || true   # terminal: its lead has it
        rm -f "$dir/${name}.retry"
        _hb_log "[stuck-question] ${name} is waiting for an answer; sent to ${lead}, the nearest running agent above it (agent send)"
      else
        printf '%s %s %s\n' "$hash" "$r_n" "$((now + $(_hb_stuck_q_backoff "$r_n")))" > "$dir/${name}.retry" 2>/dev/null || true
        _hb_log "[stuck-question] ${name} is waiting for an answer; agent send to ${lead} FAILED, try ${r_n}, retrying in $(( $(_hb_stuck_q_backoff "$r_n") / 60 ))m"
      fi
      continue
    fi
    if ! _hb_stuck_q_route "$name"; then
      printf '%s %s %s\n' "$hash" "$r_n" "$((now + $(_hb_stuck_q_backoff "$r_n")))" > "$dir/${name}.retry" 2>/dev/null || true
      _hb_log "[stuck-question] ${name} is waiting for an answer and no paired channel resolves (its gate notifier or anyone up its chain); not forwarded, try ${r_n}, retrying in $(( $(_hb_stuck_q_backoff "$r_n") / 60 ))m"
      continue
    fi
    sent=0 ask=$(_hb_stuck_q_plain_ask "$full")
    while IFS= read -r chat; do
      [[ "$chat" =~ ^-?[0-9]+$ ]] || continue
      _gate_channel_api "$TASK_CH_TOKEN" sendMessage -d "chat_id=${chat}" \
        --data-urlencode "text=${name} is waiting for an answer: ${ask}"$'\n\n'"Reply with sudo 5dive agent send ${name} '…'" \
        | jq -e '.ok == true' >/dev/null 2>&1 && sent=$((sent + 1))
    done < <(jq -r '(.allowFrom // [])[] | tostring' "$TASK_CH_ACCESS" 2>/dev/null)
    if (( sent > 0 )); then                          # terminal: a person has it
      printf '%s\n' "$hash" > "$dir/${name}.last" 2>/dev/null || true
      rm -f "$dir/${name}.retry"
      _hb_log "[stuck-question] ${name} is waiting for an answer; forwarded through ${TASK_CH_AGENT}'s bot, ${sent} chat(s) confirmed"
    else
      printf '%s %s %s\n' "$hash" "$r_n" "$((now + $(_hb_stuck_q_backoff "$r_n")))" > "$dir/${name}.retry" 2>/dev/null || true
      _hb_log "[stuck-question] ${name} is waiting for an answer; forwarded through ${TASK_CH_AGENT}'s bot, 0 chat(s) confirmed, try ${r_n}, retrying in $(( $(_hb_stuck_q_backoff "$r_n") / 60 ))m"
    fi
  done < <(jq -r '.agents | keys[]?' <<<"$reg")
  return 0
}

# DIVE-1737: async self-heal materialize sweep. An objective planner loop that
# times out past OBJ_PLANNER_WAIT_DEFAULT records an 'awaiting_planner' cycle
# stamped with the backing loop/task ids (see cmd_objective.sh) instead of the
# old hard E_TIMEOUT that orphaned the late diff. This sweep pulls the diff once
# the planner task completes and re-drives the EXISTING `objective replan --diff`
# path (validate → gate/materialize), so a slow planner materializes on the next
# tick instead of never. Single-threaded (the tick is one host-cron process), so
# no claim-lock is needed; isolated by the caller (|| _hb_log) like every sweep.
_hb_objective_reconcile() {
  # DIVE-2512: a RETIRED objective is excluded. Reconcile pulls a late planner diff
  # and re-drives validate -> gate/materialize, so a straggler cycle on an objective
  # somebody retired would ORIGINATE TASKS for a loop that has been shut down — the
  # one place the tombstone has to reach outside cmd_objective.sh, because retiring
  # cannot un-file an in-flight cycle. Not 'status=active': a PAUSED objective's late
  # diff still materializes, which is the pre-existing behaviour and is correct
  # (paused is 'stopped for now', retired is 'decided').
  local rows; rows=$(db "SELECT oc.id||'|'||oc.objective_id||'|'||oc.cycle_no||'|'||COALESCE(oc.planner_task_id,'')||'|'||COALESCE(oc.planner_loop_id,'')||'|'||o.name||'|'||COALESCE(o.planner,'')
                         FROM objective_cycles oc JOIN objectives o ON o.id=oc.objective_id
                         WHERE oc.outcome='awaiting_planner' AND o.status <> 'retired';" 2>/dev/null)
  [[ -n "$rows" ]] || return 0
  local line
  while IFS='|' read -r row_id obj_id cyc tid lid oname planner; do
    [[ -n "$row_id" ]] || continue
    # No backing task id recorded — can't reconcile; surface as failed once.
    if [[ -z "$tid" || ! "$tid" =~ ^[0-9]+$ ]]; then
      db "UPDATE objective_cycles SET outcome='planner_failed' WHERE id=${row_id};"
      _hb_log "[obj-reconcile] ${oname} #${cyc}: no backing task id — marked planner_failed"
      continue
    fi
    local tstatus; tstatus=$(db "SELECT status FROM tasks WHERE id=${tid};")
    case "$tstatus" in
      "")  # backing task vanished (purged/board-wipe) — surface, don't loop forever
        db "UPDATE objective_cycles SET outcome='planner_failed' WHERE id=${row_id};"
        _hb_log "[obj-reconcile] ${oname} #${cyc}: backing planner task ${tid} gone — planner_failed"
        ;;
      done)
        local result; result=$(db "SELECT COALESCE(result,'') FROM tasks WHERE id=${tid};")
        # The late close must be a diff JSON object. If it's prose (a human ACK
        # salvage) or empty, don't guess — mark failed and let the stall/gate
        # surfacing pick it up for manual `replan --diff`.
        if ! printf '%s' "$result" | jq -e 'type=="object"' >/dev/null 2>&1; then
          db "UPDATE objective_cycles SET outcome='planner_failed' WHERE id=${row_id};"
          _hb_log "[obj-reconcile] ${oname} #${cyc}: planner task ${tid} closed non-diff (prose/empty) — planner_failed (salvage: replan --diff)"
          local coord; coord=$(_task_resolve_coordinator 2>/dev/null)
          [[ -n "$coord" ]] && ( _5DIVE_SYSTEM_NOTICE=1 cmd_send "$coord" --message="⚠️ objective '${oname}' cycle ${cyc}: planner loop ${lid:-?} finished but its close-result isn't a diff — no auto-materialize. Salvage: 5dive objective replan \"${oname}\" --diff='<json from task ${tid}>' (DIVE-1737 reconciler)." ) >/dev/null 2>&1 || true
          continue
        fi
        # Parseable diff: drop the marker so `replan --diff` reuses cycle ${cyc}
        # (MAX(cycle_no) falls back to ${cyc}-1), then re-drive the existing path.
        db "DELETE FROM objective_cycles WHERE id=${row_id};"
        local from_arg="$planner"; [[ -n "$from_arg" ]] || from_arg=$(_task_resolve_coordinator 2>/dev/null)
        if ( JSON_MODE=0 cmd_objective_replan "$oname" --diff="$result" ${from_arg:+--from="$from_arg"} ) >/dev/null 2>&1; then
          _hb_log "[obj-reconcile] ${oname} #${cyc}: materialized late planner diff (loop ${lid:-?}, task ${tid})"
        else
          # Diff parsed but failed deeper validation/gating — re-record so the
          # cycle isn't silently lost, and surface for a human.
          _objective_record_cycle "$obj_id" "$cyc" "" 0 0 0 0 0 "" 0 "planner_failed"
          _hb_log "[obj-reconcile] ${oname} #${cyc}: late diff failed validate/apply — planner_failed"
        fi
        ;;
      cancelled|rejected|escalated)
        db "UPDATE objective_cycles SET outcome='planner_failed' WHERE id=${row_id};"
        _hb_log "[obj-reconcile] ${oname} #${cyc}: planner task ${tid} ${tstatus} — planner_failed"
        ;;
      *)  # todo/in_progress/blocked — planner still working; leave it pending
        : ;;
    esac
  done <<< "$rows"
  return 0
}

# DIVE-2102: re-verify each registered agent's capabilities against its INSTALLED
# sudoers file. Measurement, not a timestamp bump — see
# capability_reverify_from_sudoers.
_hb_capability_reverify_sweep() {
  local reg name
  reg=$(registry_read) || return 0
  for name in $(jq -r '.agents | keys[]' <<<"$reg" 2>/dev/null); do
    [[ -n "$name" ]] || continue
    capability_reverify_from_sudoers "agent-${name}" || true
  done
  return 0
}

# DIVE-9741 — the periodic half of memory history. `memory add`, `consolidate`,
# `router --write` and `restore` commit as they write; an agent that edits its
# store with its own file tools (the common path) commits nothing, so this tick
# snapshots every seat's store and the shared wiki once per cadence. It costs
# no model turn: a snapshot is `git add -A` + one commit, and nothing at all
# when nothing changed. The first snapshot on a box that just updated IS the
# "history begins" commit — that is how existing boxes get history.
#
# AS THE STORE'S OWNER, never as root: root's objects in a seat's 0700 history
# would be files the seat cannot write, and its next commit would fail. The
# wiki is committed as whoever owns the wiki dir (root on a customer box, where
# install.sh provisions it root:claude 2775; a seat on our own fleet).
# Same isolation contract as every other sweep.
# The wiki dir's owning user: the seat its snapshot runs as. A seam of its own
# so a harness stubs this, not the stat binary every other caller shares.
_hb_wiki_owner() { stat -c %U "$1" 2>/dev/null; }

_hb_memory_history_sweep() {
  local now="$1"
  _HB_MEMHIST_COMMITS=0; _HB_MEMHIST_FAILED=0; _HB_MEMHIST_RAN=0
  [[ "${MEMORY_HISTORY:-on}" == "off" ]] && return 0
  local every="$_HB_MEMHIST_EVERY_MIN"
  [[ "$every" =~ ^[0-9]+$ ]] && (( every > 0 )) || every=60
  local stampdir="${STATE_DIR:-/var/lib/5dive}/memory-history" last
  mkdir -p "$stampdir" 2>/dev/null || return 0
  last=$(cat "$stampdir/last" 2>/dev/null) || last=0
  [[ "$last" =~ ^[0-9]+$ ]] || last=0
  (( now - last >= every * 60 )) || return 0
  printf '%s\n' "$now" > "$stampdir/last" 2>/dev/null || true
  local reg name user out bin="${SELF_BIN:-/usr/local/bin/5dive}"
  reg=$(registry_read) || return 0
  # Each child's JSON says how many stores it committed; a child with no JSON
  # (no sudo, a timeout, an old binary) is a failure, counted, never silent.
  _hb_memhist_count() {
    local n
    n=$(jq -r 'select(.ok == true) | [.data.stores[]? | select(.committed)] | length' <<<"$1" 2>/dev/null | head -n1)
    if [[ "$n" =~ ^[0-9]+$ ]]; then _HB_MEMHIST_COMMITS=$((_HB_MEMHIST_COMMITS + n)); _HB_MEMHIST_RAN=$((_HB_MEMHIST_RAN + 1))
    else _HB_MEMHIST_FAILED=$((_HB_MEMHIST_FAILED + 1)); fi
  }
  for name in $(jq -r '.agents | keys[]' <<<"$reg" 2>/dev/null); do
    user=$(_hb_consolidate_seat_user "$name") || continue
    out=$(timeout 60 sudo -n -u "$user" -H "$bin" memory snapshot --store=mine --message="periodic snapshot" --json </dev/null 2>/dev/null) || true
    _hb_memhist_count "$out"
  done
  local wiki="" owner=""
  declare -F _memory_wiki_root >/dev/null 2>&1 && wiki=$(_memory_wiki_root 2>/dev/null)
  if [[ -n "$wiki" ]]; then
    owner=$(_hb_wiki_owner "$wiki") || owner=""
    if [[ "$owner" == "$(id -un)" ]]; then
      out=$(timeout 120 "$bin" memory snapshot --store=wiki --message="periodic snapshot" --json </dev/null 2>/dev/null) || true
      _hb_memhist_count "$out"
    elif [[ -n "$owner" && "$owner" != "UNKNOWN" ]]; then
      out=$(timeout 120 sudo -n -u "$owner" -H "$bin" memory snapshot --store=wiki --message="periodic snapshot" --json </dev/null 2>/dev/null) || true
      _hb_memhist_count "$out"
    fi
  fi
  return 0
}

# DIVE-4562 iteration 2 — resolve a seat's unix user, or fail if it has none.
# Its OWN function because two places need the same answer: the sweep's loop
# (which seats does it visit?) and the reap below (which counters can never be
# cleared again?). Two copies of this rule that drift apart re-create the wedge
# the reap exists to close, so there is exactly one.
_hb_consolidate_seat_user() {
  local _n="$1"
  if id -u "agent-${_n}" >/dev/null 2>&1; then printf 'agent-%s' "$_n"; return 0; fi
  if id -u "$_n"         >/dev/null 2>&1; then printf '%s' "$_n";       return 0; fi
  return 1
}

# DIVE-3628 — THE SCHEDULER for `5dive memory consolidate`. A verb nobody runs is
# not an async pipeline: the acceptance is "a fresh box user's agent loses a
# session and a later session knows what it learned, with NO manual step", and
# that is only true if something fires it. This is that something.
#
# Why here and not a systemd timer or a crontab line: the tick is the ONE
# recurring root job every 5dive box already has (`5dive init` wires it; nothing
# else is installed per-seat), so hanging the pass off it means a customer box
# gets consolidation with zero extra setup — no new unit, no new install step, no
# per-seat cron to forget. A timer would be a second thing to install and a
# second thing to be missing.
#
# COST IS THE REAL CONSTRAINT and it is bounded here, not in the verb. Measured
# 2026-08-20 on this box with the default `claude --print` distiller: $0.244 per
# session cold-cache, $0.081 warm. So the pass is capped at ONE session per seat
# per run and one run per seat per _HB_CONSOLIDATE_EVERY_MIN (6h) => <=4 model
# calls/seat/day, ~$0.32-$0.98/seat/day WORST case, and far less in practice
# because a seat with no new finished transcript makes NO model call at all (the
# ledger short-circuits before the distiller). Turn it off with
# MEMORY_CONSOLIDATE=off; retune with MEMORY_CONSOLIDATE_EVERY_MIN.
#
# It runs AS THE SEAT'S OWN USER. That is not tidiness: atoms must land in that
# agent's own 0600 store and burn that agent's own quota, and running as root
# would write root-owned files into a user's memory dir and silently break the
# next `memory add`.
#
# Same isolation contract as every other sweep — a failure here must NEVER abort
# the wake loop.
# ── DIVE-584: the distiller child's credentials ─────────────────────────────
#
# `/etc/5dive/connectors/anthropic.env` and `<seat>-auth.env` are `root:claude
# 0640`. Every seat whose uid is in group `claude` can read them; an
# `isolation=sandboxed` seat cannot, and that is the whole point of the
# isolation. The heartbeat runs as root, so the read belongs HERE and the child
# is handed the result.
#
# Both are split so a unit harness can grade them without root, sudo or a real
# seat: `_hb_distiller_seed_env` is `set -a` + `.` over two paths, and
# `_hb_distiller_env_feed` is a pure inspection of the environment it leaves
# behind. Call them in a SUBSHELL — `set -a` sourcing into a long-lived process
# is how one seat's token reaches the next seat's child.
#
# DIVE-5805: the values cross sudo on STDIN, never as environment or argv.
# `sudo --preserve-env=<names>` (the DIVE-584 shape) made sudo log every
# preserved variable WITH ITS VALUE — `ENV=CLAUDE_CODE_OAUTH_TOKEN=sk-ant-…` —
# into the journal and auth.log on every pass, and every seat was in group
# systemd-journal. argv is no better: sudo logs the whole COMMAND= line. sudo
# logs neither stdin nor anything the child reads from it.

# The credential variables the distiller needs, in the order `5dive-agent-start`
# seeds them. Named explicitly rather than feeding the whole environment: the
# heartbeat's own PATH, HOME and TMPDIR would reach a seat's child and undo the
# `-H` this call is written with.
_HB_DISTILLER_ENV_VARS="${_HB_DISTILLER_ENV_VARS:-ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL}"

# `_hb_distiller_seed_env <shared-env> <profile-env>` — source what is readable,
# exporting as we go. Order is the unit's `EnvironmentFile` order (DIVE-4648):
# shared connector FIRST, the `<seat>-auth.env` overlay LAST, so a profiled seat
# still wins. An unreadable or absent file is skipped exactly as before — the
# difference is only WHO is doing the reading. Always returns 0: a seat with no
# credential at all is a reportable outcome, not an error in this function.
_hb_distiller_seed_env() {  # <shared-env> <profile-env>
  local f
  for f in "$@"; do
    [ -n "$f" ] || continue
    [ -r "$f" ] || continue
    # shellcheck source=/dev/null
    set -a; . "$f" || true; set +a
  done
  return 0
}

# `_hb_distiller_env_feed` — one `export NAME=<%q-quoted value>` line per
# credential variable that is actually SET and non-empty, for the child to
# `eval` from its stdin. EMPTY when none is: the child then evals nothing, so a
# box where this read found nothing behaves exactly as before, and
# `memory consolidate` reports `distiller_unauthed` (DIVE-4562) rather than the
# child inventing a reason. %q is what makes the eval safe: the value is quoted
# by the same shell that reads it back, whatever bytes it holds.
_hb_distiller_env_feed() {
  local v
  for v in $_HB_DISTILLER_ENV_VARS; do
    if [ -n "${!v:-}" ]; then printf 'export %s=%q\n' "$v" "${!v}"; fi
  done
  return 0
}

# DIVE-11003 — refresh the corrections sheet of every seat in sheet mode, at
# most once per MEMORY_SHEET_EVERY_MIN (default 360). The stamp is written
# before the run so a failing refresh cannot re-enter on every tick.
_hb_memory_sheet_sweep() {
  local now="$1"
  [[ "${MEMORY_SHEET:-on}" == "off" ]] && return 0
  local every="${MEMORY_SHEET_EVERY_MIN:-360}"
  [[ "$every" =~ ^[0-9]+$ ]] && (( every > 0 )) || every=360
  local stamp="${STATE_DIR:-/var/lib/5dive}/corrections/.last-refresh" last=0
  [[ -d "${STATE_DIR:-/var/lib/5dive}/corrections" ]] || return 0
  last=$(cat "$stamp" 2>/dev/null || echo 0)
  [[ "$last" =~ ^[0-9]+$ ]] || last=0
  (( now - last >= every * 60 )) || return 0
  echo "$now" > "$stamp"
  local reg s n=0
  reg=$(registry_read) || return 0
  while IFS= read -r s; do
    [[ -n "$s" ]] || continue
    { _msheet_ingest "$s" && _msheet_write_block "$s"; } 2>/dev/null && n=$((n+1))
  done < <(jq -r '.agents | to_entries[] | select(.value.memoryMode == "sheet") | .key' <<<"$reg" 2>/dev/null)
  (( n )) && _hb_log "[memory-sheet] refreshed $n corrections sheet(s)"
  return 0
}

_hb_memory_consolidate_sweep() {
  local now="$1"
  _HB_CONS_RAN=0; _HB_CONS_SKIPPED=0; _HB_CONS_FAILED=0
  # DIVE-3711 buckets. RAN used to mean "invoked without erroring" while being
  # LOGGED as "distilled" — so a seat whose distiller failed and wrote nothing
  # landed in the success bucket, which is the one place a silent failure is
  # invisible. ATOMS is the artifact count (the thing the label names), DFAIL is
  # the third bucket that quiet failure now has to land in, and IDLE separates
  # "ran, nothing to distil" from "ran and produced".
  _HB_CONS_ATOMS=0; _HB_CONS_DFAIL=0; _HB_CONS_IDLE=0
  # DIVE-4284: the regrowth control's fleet numbers. ROUTED = indexes this pass
  # brought back under the loader limit; OVER = indexes still over it afterwards,
  # i.e. still being loaded with their TAIL dropped. OVER is the one that matters:
  # it is the 24-hours-later number DIVE-4222's saving evaporated against.
  _HB_CONS_ROUTED=0; _HB_CONS_OVER=0
  # DIVE-4562 — the not-transacting counters. UNAUTH is the seats whose distiller
  # answered with an API-error refusal THIS pass; NOTX is the subset that has now
  # done so for _HB_CONSOLIDATE_NOTX_AFTER consecutive passes, i.e. the ones a
  # human has to clear. They are separate because the first is noise on any given
  # tick (a token rotating, a limit resetting at the top of the hour) and the
  # second is the standing condition that went unseen for sixteen days.
  _HB_CONS_UNAUTH=0; _HB_CONS_NOTX=0
  # DIVE-6287 — NOSTORE is a seat that answered "no memory store" (an opencode
  # seat, or a Claude seat that has never booted; a Codex seat makes its store
  # on first use since DIVE-9653). It has nothing to
  # distil, so it is NOT a could-not-run: counting it there pinned that number
  # at 1 on a box for 24 days, and a real lapse on a Claude seat read as 1→2.
  _HB_CONS_NOSTORE=0
  [[ "${MEMORY_CONSOLIDATE:-on}" == "off" ]] && return 0
  local every="${MEMORY_CONSOLIDATE_EVERY_MIN:-${_HB_CONSOLIDATE_EVERY_MIN}}"
  [[ "$every" =~ ^[0-9]+$ ]] && (( every > 0 )) || every="$_HB_CONSOLIDATE_EVERY_MIN"
  local stampdir="${STATE_DIR:-/var/lib/5dive}/memory-consolidate"
  mkdir -p "$stampdir" 2>/dev/null || return 0
  local reg name user stamp last
  reg=$(registry_read) || return 0
  # DIVE-4562 iteration 2 (quinn) — REAP the counters of seats this sweep will
  # never visit again. The counter is deleted by the pass that gets through, so
  # a seat removed WHILE it was refusing leaves a file nothing can ever clear,
  # and doctor's new check would then name a seat nobody can restore, forever.
  # That is the cry-wolf alarm alternative (c) was rejected for, reached through
  # a different door — and it is likeliest exactly when the incident is a
  # fleet-wide auth lapse (five seats refusing at once; remove any one of them).
  # `agent rm` now deletes both files itself; this reap is what heals a box
  # where the seat went away some other way, or under a pre-4562 binary.
  #
  # The seat list is derived ONCE, and the reap runs only if that derivation
  # SUCCEEDED. A registry that cannot be read has already returned above, and one
  # that reads but does not parse is UNKNOWN — not empty. Reaping on unknown
  # would delete the fleet's counters, i.e. erase the standing condition this row
  # exists to make visible, on a transient read error.
  local _known_seats _rf _rn _rk
  if _known_seats=$(jq -r '.agents | keys[]' <<<"$reg" 2>/dev/null); then
    # DIVE-6287: the could-not-run (.norun) and no-store (.nostore) markers
    # are cleared the same way, by a later pass, so they are reaped the same way.
    for _rf in "$stampdir"/*.notx "$stampdir"/*.norun "$stampdir"/*.nostore; do
      [[ -e "$_rf" ]] || continue
      _rn=$(basename "$_rf"); _rn="${_rn%.*}"
      grep -qxF -- "$_rn" <<<"$_known_seats" \
        && _hb_consolidate_seat_user "$_rn" >/dev/null && continue
      rm -f "$_rf" "$stampdir/${_rn}.stamp" 2>/dev/null || true
      case "$_rf" in
        *.notx)  _rk="not-transacting counter" ;;
        *.norun) _rk="could-not-run marker" ;;
        *)       _rk="no-store marker" ;;
      esac
      _hb_log "[memory-consolidate] reaped a stale ${_rk} for '${_rn}' (no such seat on this box any more) — it could never have been cleared by a passing run."
    done
  fi
  for name in $(jq -r '.agents | keys[]' <<<"$reg" 2>/dev/null); do
    # Resolve the seat's unix user the same way the memory store does.
    user=$(_hb_consolidate_seat_user "$name") || continue
    stamp="$stampdir/${name}.stamp"
    last=$(cat "$stamp" 2>/dev/null) || last=0
    [[ "$last" =~ ^[0-9]+$ ]] || last=0
    if (( now - last < every * 60 )); then
      _HB_CONS_SKIPPED=$((_HB_CONS_SKIPPED + 1)); continue
    fi
    # Stamp BEFORE the run, not after. A distiller call can take ~35s and the
    # tick fires every 5 minutes: stamping after would let a slow or wedged pass
    # be re-entered by the next tick and multiply the cost by however many ticks
    # it outlives. The verb also holds its own flock, but that turns a cost bug
    # into a lock-contention error rather than preventing it — the cadence has to
    # be enforced by the clock. A crashed pass just waits one cadence; nothing is
    # lost, because a session with no ledger row is retried forever by design.
    printf '%s\n' "$now" > "$stamp" 2>/dev/null || true
    # Run the verb as the seat and READ WHAT IT PRODUCED (--json), never its exit
    # code alone. Counting invocations under a label that says "distilled" is the
    # DIVE-3711 defect itself: a success counter must be able to produce the
    # negative for the thing it names, and this one could not.
    #
    # The child re-creates the unit's OWN credential environment. `sudo -H` resets
    # the environment, so CLAUDE_CODE_OAUTH_TOKEN — which is how these seats are
    # authenticated; they hold no on-disk credential under their own HOME — never
    # reached the distiller, and every call came back "Not logged in · Please run
    # /login". Sourced INSIDE the child (both files are group-readable by the
    # seat) rather than passed as arguments, which would put the token in `ps`.
    #
    # DIVE-4648: it must replay the unit's EnvironmentFile ORDER, not just the
    # profile overlay. A seat with NO auth profile bound has no
    # `<name>-auth.env` at all — it is authed by the SHARED connector, exactly as
    # `systemd/5dive-agent@.service` loads it (shared anthropic.env first, then
    # the `%i`-auth overlay last) and as `5dive-agent-start` replays it before
    # first launch. Sourcing only the overlay meant `[ -r ]` silently skipped a
    # file that was never going to exist, and every unbound seat's distiller ran
    # with no credential at all — memory consolidation lost with no signal, and
    # doctor pointing the operator at a credential `auth status --probe` reports
    # healthy. Shared FIRST, profile LAST so a profiled seat still wins.
    #
    # DIVE-584: SOURCING IN THE CHILD ASSUMES THE CHILD CAN READ. The two files
    # are `root:claude 0640`, and an `isolation=sandboxed` seat's uid is outside
    # group `claude` — so both `[ -r ]` tests are FALSE, the shell takes neither
    # branch, and the distiller runs with zero ANTHROPIC/OAUTH variables and
    # answers `Not logged in`. Silent twice over: `[ -r ]` has no else, and
    # `src/cmd_doctor.sh` then reports the streak as an API refusal and tells the
    # operator to raise the account limit, while `5dive auth status --probe`
    # says ok — because the seat's LIVE runtime was seeded by `5dive-agent-start`
    # and only this child was not. Measured on claude-lab: 20 consecutive passes.
    #
    # The heartbeat is root and CAN read both. So it sources them here and hands
    # the variables to the child on its STDIN (DIVE-5805). Not argv — a token
    # there is in every `ps` line and in sudo's COMMAND= log line. Not the
    # environment either — `--preserve-env` made sudo log each value as
    # `ENV=NAME=value` into a journal every seat could read. The child evals the
    # feed, then closes stdin before it execs the CLI. The in-child sourcing
    # stays as the second chance for a seat that can read the files.
    local sharedenv="${CONNECTORS_DIR:-/etc/5dive/connectors}/anthropic.env"
    local authenv="${ENV_DIR:-${STATE_DIR:-/var/lib/5dive}/agents.d}/${name}-auth.env"
    local out="" rc=0
    # DIVE-9653 / DIVE-10826 — a Codex or Antigravity seat is distilled from its
    # own session logs with its own CLI. Told here from the registry the
    # heartbeat already holds, because a sandboxed seat cannot read the registry
    # to find out for itself.
    local -a harg=()
    local _stype=""
    _stype=$(jq -r --arg n "$name" '.agents[$n].type // empty' <<<"$reg" 2>/dev/null) || _stype=""
    case "$_stype" in
      codex|antigravity) harg=("--harness=$_stype") ;;
    esac
    # DIVE-11004: a sheet seat's store is a lookup; its pass keeps reference
    # atoms and the owner's corrections only. Told here for the same reason.
    _msheet_is_on "$name" "$reg" 2>/dev/null && harg+=("--sheet")
    # One line, deliberately: a multi-line -c payload carries newlines into every
    # log, `ps` line and test recorder that echoes the argv back.
    #
    # The whole seeding runs in a SUBSHELL: sourcing a profile overlay into the
    # heartbeat's own long-lived root process would leak one seat's token into
    # the next seat's iteration, which is the credential cross-wiring this lane
    # exists to keep straight.
    out=$( _hb_distiller_seed_env "$sharedenv" "$authenv"
           _hb_distiller_env_feed \
           | timeout "${_HB_CONSOLIDATE_TIMEOUT_S}" sudo -n -u "$user" -H bash -c \
             'eval "$(cat)"; set -a; [ -r "$1" ] && . "$1"; [ -r "$2" ] && . "$2"; set +a; exec "$3" memory consolidate --max-sessions=1 --json "${@:4}" </dev/null' \
             _ "$sharedenv" "$authenv" "${SELF_BIN:-/usr/local/bin/5dive}" ${harg[@]+"${harg[@]}"} 2>/dev/null ) || rc=$?
    local n_atoms n_proc n_dfail
    # `--slurp` and take the FIRST object that carries the field, because the
    # stream can hold TWO envelopes: on a non-zero exit the CLI's EXIT-trap
    # backstop appends its own `{"ok":false,"error":{...}}` after the result. A
    # bare `jq -r '.data.atoms_written'` over both prints "0\nnull", which fails
    # the numeric test below and would file every distiller failure under
    # could-not-run — re-creating this row's defect one bucket to the left.
    local jf='def pick($k): [.[] | .data? | select(type=="object") | .[$k] | select(. != null)] | first // empty;'
    n_atoms=$(jq -s -r "$jf pick(\"atoms_written\")"    <<<"$out" 2>/dev/null) || n_atoms=""
    n_proc=$(jq  -s -r "$jf pick(\"processed\")"        <<<"$out" 2>/dev/null) || n_proc=""
    n_dfail=$(jq -s -r "$jf pick(\"distiller_failed\")" <<<"$out" 2>/dev/null) || n_dfail=""
    local norunf="$stampdir/${name}.norun" nostoref="$stampdir/${name}.nostore"
    if [[ ! "$n_atoms" =~ ^[0-9]+$ ]]; then
      # DIVE-6287 — a seat with NO memory store answers this, and it is not a
      # failure: there is nothing to distil. Matched on the class AND the
      # message, because `not_found` is also what the verb says when the claude
      # CLI is missing ("no distiller"), and that one IS a could-not-run.
      local e_class e_msg
      e_class=$(jq -s -r '[.[] | .error? | select(type=="object") | .class | select(. != null)] | first // empty' <<<"$out" 2>/dev/null) || e_class=""
      e_msg=$(jq -s -r '[.[] | .error? | select(type=="object") | .message | select(. != null)] | first // empty' <<<"$out" 2>/dev/null) || e_msg=""
      if [[ "$e_class" == "not_found" && "$e_msg" == "no memory store found"* ]]; then
        _HB_CONS_NOSTORE=$((_HB_CONS_NOSTORE + 1))
        printf '%s\n' "$now" > "$nostoref" 2>/dev/null || true
        rm -f "$norunf" 2>/dev/null || true
        continue
      fi
      # Nothing parseable came back: no sudo grant, a timeout, or the verb died.
      # Non-fatal and COUNTED, never silent — a fleet-wide auth lapse or a missing
      # sudo grant has to show up as failures in the log, not as a quiet box.
      # DIVE-6287: and NAMED, every pass, with the reason. A bare count is what
      # hid a codex seat in this bucket for 24 days. The .norun marker beside the
      # stamp is what `5dive doctor` reads; the next parseable pass deletes it.
      local reason
      if [[ -n "$e_msg" ]]; then reason="${e_class:-error}: ${e_msg}"
      elif (( rc == 124 )); then reason="timed out after ${_HB_CONSOLIDATE_TIMEOUT_S}s"
      elif [[ -z "$out" ]]; then reason="no output, exit ${rc} — no sudo grant for ${user}, or the verb died before answering"
      else reason="unparseable output, exit ${rc}"
      fi
      reason=$(printf '%s' "$reason" | tr '\n\t' '  ' | cut -c1-200)
      local norun=0
      norun=$(head -n1 "$norunf" 2>/dev/null) || norun=0
      [[ "$norun" =~ ^[0-9]+$ ]] || norun=0
      printf '%s\n%s\n' "$((norun + 1))" "$reason" > "$norunf" 2>/dev/null || true
      rm -f "$nostoref" 2>/dev/null || true
      _hb_log "[memory-consolidate] could not run: ${name} (${reason})"
      _HB_CONS_FAILED=$((_HB_CONS_FAILED + 1)); continue
    fi
    rm -f "$norunf" "$nostoref" 2>/dev/null || true
    [[ "$n_dfail" =~ ^[0-9]+$ ]] || n_dfail=0
    [[ "$n_proc"  =~ ^[0-9]+$ ]] || n_proc=0
    # DIVE-4284 index regrowth, read from the same envelope. Booleans, so the
    # `pick` helper's `select(. != null)` is what keeps a `false` from reading as
    # absent — and an ABSENT field (a seat still on a pre-4284 binary) counts as
    # neither bucket, because "no answer" is not "index fine" and must not be a
    # fleet alarm either.
    local n_routed n_over
    n_routed=$(jq -s -r "$jf pick(\"index_rerouted\")"         <<<"$out" 2>/dev/null) || n_routed=""
    n_over=$(jq -s -r "$jf pick(\"index_still_over_limit\")"    <<<"$out" 2>/dev/null) || n_over=""
    [[ "$n_routed" == "true" ]] && _HB_CONS_ROUTED=$((_HB_CONS_ROUTED + 1)) || :
    [[ "$n_over"   == "true" ]] && _HB_CONS_OVER=$((_HB_CONS_OVER + 1)) || :
    _HB_CONS_ATOMS=$((_HB_CONS_ATOMS + n_atoms))
    # DIVE-4562 — READ THE RESULT OF THE TURN, not just the fact that a turn
    # happened. The verb now says whether its distiller REFUSED (not logged in,
    # spend/usage/session limit) rather than merely failed, and that is the one
    # outcome where the next pass is guaranteed to fail the same way. An absent
    # field (a seat still on a pre-4562 binary) is 0, never an alarm.
    local n_unauth
    n_unauth=$(jq -s -r "$jf pick(\"distiller_unauthed\")" <<<"$out" 2>/dev/null) || n_unauth=""
    [[ "$n_unauth" =~ ^[0-9]+$ ]] || n_unauth=0
    # The consecutive counter lives next to the cadence stamp, for the same
    # reason the stamp does: it has to survive the tick that wrote it. Reset on
    # ANY pass that was not a refusal — including a plain distiller failure, which
    # proves the seat reached the model and got an answer back.
    local notxf="$stampdir/${name}.notx" notx=0
    if (( n_unauth > 0 )); then
      notx=$(cat "$notxf" 2>/dev/null) || notx=0
      [[ "$notx" =~ ^[0-9]+$ ]] || notx=0
      notx=$((notx + 1))
      printf '%s\n' "$notx" > "$notxf" 2>/dev/null || true
      _HB_CONS_UNAUTH=$((_HB_CONS_UNAUTH + 1))
      if (( notx >= _HB_CONSOLIDATE_NOTX_AFTER )); then
        _HB_CONS_NOTX=$((_HB_CONS_NOTX + 1))
        # Named, per seat, every pass it stays broken. The fleet summary line
        # below is a count; a count nobody can act on is what this row is about.
        _hb_log "[memory-consolidate] SEAT NOT TRANSACTING: ${name} — ${notx} consecutive passes refused by the API (not logged in / spend or usage limit). Its memory has not consolidated since the streak began. Retrying will not clear this: restore the seat's auth or raise the limit (5dive doctor --category=memory)."
      fi
    else
      rm -f "$notxf" 2>/dev/null || true
    fi
    if (( n_dfail > 0 )); then
      _HB_CONS_DFAIL=$((_HB_CONS_DFAIL + 1))
    elif (( n_proc > 0 )); then
      _HB_CONS_RAN=$((_HB_CONS_RAN + 1))
    else
      _HB_CONS_IDLE=$((_HB_CONS_IDLE + 1))
    fi
  done
  return 0
}

# DIVE-4585 — THE SCHEDULER for the account-usage snapshot.
#
# `/var/lib/5dive/account-usage.json` is the one carrier of an account's rate-
# limit reading that IDLENESS CANNOT ERASE: it reaches the number through the
# registry binding rather than through anything a seat did lately. Three
# consumers fence it at QUOTA_SNAPSHOT_MAX_AGE (600s) — the pacing floor
# (`_pace_account_seven`), the digest's account block, and `agent list`'s quota
# join — and until this sweep existed its ONLY writer was `cmd_account_usage`,
# i.e. a human typing `sudo 5dive account usage`. Measured 2026-09-16, 1134s
# after the last hand-run: all 23 accounts outside the fence, so every consumer
# fell back to the ACTIVITY document that cannot measure the idle, and a quiet
# account was paced down to high/urgent-only on nearly every tick (DIVE-4575
# measured the same lost dispatch at nine hours on the grader pool).
#
# A source with no scheduled publisher is not a source. The repair is a cadence,
# NOT a wider fence: a fresher source that is allowed to be stale is not an
# improvement (DIVE-4578, DIVE-4342).
#
# Why here and not a new cron.d entry or a systemd timer — the same answer
# DIVE-3628 gave for the consolidate pass: the tick is the ONE recurring root
# job every 5dive box already has (`5dive init` wires it, it fires every
# minute), so hanging the publisher off it means a customer box gets a fresh
# snapshot with zero extra install. A timer would be a second thing to install
# and a second thing to be missing — which is the defect class this row IS.
#
# And it runs as ROOT here, which is the other half of why the tick is the right
# host: the rows can only be built by a reader that can open sibling seats'
# 0750 homes. An unprivileged timer would publish an empty snapshot and look
# like it was working.
#
# CADENCE: 120s, a fifth of the 600s fence. Not 600 and not "every tick" — at
# the fence a single missed pass expires the source, and the pass is not free:
# MEASURED on this box 2026-09-16, `account usage` over 22 accounts takes
# 1.40s / 1.77s / 1.43s wall (it opens every bound seat's statusline cache), for
# a seven-day percentage that cannot move meaningfully in sixty seconds. 120s
# survives four consecutive missed ticks and still lands inside the fence, at
# ~1.5s of work per two minutes.
#
# WHAT A CADENCE CANNOT DO: it makes the snapshot FRESH, never COMPLETE. On this
# box 3 of 22 accounts carry a reading at all; the other 19 have no bound seat
# that has ever rendered a statusline and no remembered record, so they publish
# `usage: null` and their consumers still fall back to the activity document.
# Republishing faster cannot invent a number nobody has measured — that is a
# different row, and it must not be papered over by widening the fence.
_HB_QUOTA_SNAPSHOT_EVERY_SEC="${_HB_QUOTA_SNAPSHOT_EVERY_SEC:-120}"

# _hb_quota_snapshot_sweep <now> — republish the snapshot when it is due.
# Same isolation contract as every other sweep: it must never abort the wake
# loop, and it must never report a publish it did not do.
_hb_quota_snapshot_sweep() {
  local now="$1"
  _HB_QSNAP_RAN=0; _HB_QSNAP_SKIPPED=0; _HB_QSNAP_FAILED=0
  [[ "${QUOTA_SNAPSHOT_PUBLISH:-on}" == "off" ]] && return 0
  local every="${QUOTA_SNAPSHOT_EVERY_SEC:-${_HB_QUOTA_SNAPSHOT_EVERY_SEC}}"
  [[ "$every" =~ ^[0-9]+$ ]] && (( every > 0 )) || every="$_HB_QUOTA_SNAPSHOT_EVERY_SEC"
  # A PACKAGING DEFECT IS NAMED, NEVER SWALLOWED. `account_usage_publish` is
  # bundled ahead of this file (build.sh); its absence means the manifest lost
  # src/cmd_account.sh or a harness hand-picked its sources. Silence here would
  # read exactly like "nothing was due" — which is the shape of the defect this
  # sweep exists to end.
  if ! declare -F account_usage_publish >/dev/null 2>&1; then
    _HB_QSNAP_FAILED=1
    _hb_log "[quota-snapshot] PACKAGING DEFECT: account_usage_publish is not defined in this process — src/cmd_account.sh is missing from the bundle manifest (build.sh). The account-usage snapshot has no publisher again; every consumer of it is fenced out within ${QUOTA_SNAPSHOT_MAX_AGE:-600}s (DIVE-4585)."
    return 0
  fi
  local stamp="${STATE_DIR:-/var/lib/5dive}/quota-snapshot.stamp" last
  last=$(cat "$stamp" 2>/dev/null) || last=0
  [[ "$last" =~ ^[0-9]+$ ]] || last=0
  # A stamp from the FUTURE (clock step, restored backup) would otherwise wedge
  # the publisher until real time caught up — the one failure mode that looks
  # identical to "it is working".
  (( last > now )) && last=0
  if (( now - last < every )) && [[ "${_HB_QSNAP_FORCE:-0}" != 1 ]]; then
    _HB_QSNAP_SKIPPED=1; return 0
  fi
  _HB_QSNAP_FORCE=0
  # Stamp BEFORE the pass, like the consolidate sweep: the tick fires every
  # minute, and a pass wedged on a slow filesystem read would otherwise be
  # re-entered by every subsequent tick. A crashed pass just waits one cadence.
  printf '%s\n' "$now" > "$stamp" 2>/dev/null || true
  if account_usage_publish; then
    _HB_QSNAP_RAN=1
  else
    _HB_QSNAP_FAILED=1
  fi
  return 0
}

# ---------------------------------------------------------------------------
# DIVE-6713 — POLL EVERY CLAUDE ACCOUNT, BUSY OR NOT.
#
# The snapshot above republishes what seats rendered; an account with no busy
# seat has nothing to republish. This asks the provider for each account's 5h/7d
# (account_poll_one, src/cmd_account.sh: no seat, no output token) and writes it
# where `account usage` reads, so the CLI, the dashboard dots and /usage all see
# it. Off unless the box opts in (`5dive config account-poll=on`) — our own
# boxes only for now (lodar, 2026-10-22).
#
# CADENCE 540s, not 600: the tick fires once a minute, so a 600s cadence lands a
# poll every 10-11 min and the oldest reading reaches 11 min. 540s keeps every
# reading under 10 min. It never auto-switches, alerts or pings anyone.
_HB_ACCOUNT_POLL_EVERY_SEC="${_HB_ACCOUNT_POLL_EVERY_SEC:-540}"

_hb_account_poll_enabled() {
  [[ "${ACCOUNT_POLL:-}" == on ]] && return 0
  [[ "${ACCOUNT_POLL:-}" == off ]] && return 1
  local f; f=$(_box_config_path 2>/dev/null) || return 1
  [[ "$(jq -r '.account_poll // empty' "$f" 2>/dev/null)" == on ]]
}

# _hb_account_poll_sweep <now> — poll when due. Never aborts the wake loop.
_hb_account_poll_sweep() {
  local now="$1"
  _HB_APOLL_RAN=0
  _hb_account_poll_enabled || return 0
  declare -F account_poll_all >/dev/null 2>&1 || {
    _hb_log "[account-poll] PACKAGING DEFECT: account_poll_all is not defined in this process — src/cmd_account.sh is missing from the bundle (DIVE-6713)"
    return 0
  }
  local every="${ACCOUNT_POLL_EVERY_SEC:-${_HB_ACCOUNT_POLL_EVERY_SEC}}"
  [[ "$every" =~ ^[0-9]+$ ]] && (( every > 0 )) || every="$_HB_ACCOUNT_POLL_EVERY_SEC"
  local stamp="${STATE_DIR:-/var/lib/5dive}/account-poll.stamp" last line
  last=$(cat "$stamp" 2>/dev/null) || last=0
  [[ "$last" =~ ^[0-9]+$ ]] || last=0
  (( last > now )) && last=0
  (( now - last < every )) && return 0
  printf '%s\n' "$now" > "$stamp" 2>/dev/null || true
  while IFS= read -r line; do
    [[ -n "$line" ]] && _hb_log "[account-poll] ${line}"
  done < <(account_poll_all 2>/dev/null)
  _HB_APOLL_RAN=1
  # Publish now rather than up to a snapshot cadence later.
  _HB_QSNAP_FORCE=1
  return 0
}

# ---------------------------------------------------------------------------
# DIVE-4591 — NOTICE AN *EARLY* PROVIDER RESET.
#
# lodar, 2026-09-16: "can we set hourly ping or something in case the weekly
# usage limit will reset because we will never know when it can happen and all
# agent will not take hb".
#
# THE SCHEDULED RESET ALREADY HAS AN OWNER and this sweep must never become a
# second one. `_hb_quota_unpark` (above) releases a parked seat once the deadline
# the wall itself printed has passed, re-stamps the budget clock on its held rows
# and wakes it. What had no owner is the UNSCHEDULED edge: the provider lifting a
# weekly limit BEFORE the printed time. Nothing on this box can see that happen:
#
#   1. Every quota number 5dive holds is a RECALL, not an observation. The
#      account-usage snapshot is built from each seat's ~/.claude/statusline-last.json,
#      which Claude Code only rewrites when that seat TAKES A TURN. A parked seat
#      takes no turns, so its reading is frozen at the moment it hit the wall —
#      permanently, and it still reads as a current fact to every consumer.
#   2. Claude Code's own picker parks until the printed time too.
#
# So no amount of re-reading local state can discover an early reset, and the
# ONLY live probe is a real turn. This sweep is the thing that decides to spend
# one, on a cadence, and says in the log what it cost.
#
# WHAT IT IS NOT. It is not the pane. The fleet-health matcher false-fires on any
# pane that merely RENDERS the picker's wording, and pane text cannot tell a live
# wall from the leftovers of one (DIVE-3880, DIVE-4581) — so the decision to
# probe is taken from the account's own MEASURED reading through
# `quota_wall_account`, which classifies at read time against the caller's clock.
# It is also not DIVE-3465's spend-cap release probe (that restarts ONE held seat
# to re-read ITS pane) nor DIVE-1666/1677's frozen-dialog self-heal (that unsticks
# a seat whose dialog outlived its cause). Both of those act on a seat. This acts
# on an ACCOUNT, out of band, and touches no seat at all unless the account is
# proven live again.
#
# COST DISCIPLINE, which is the whole reason it is allowed to exist:
#   * a profile with headroom is never probed — there is nothing to discover;
#   * a profile past its printed reset is never probed — `_hb_quota_unpark` owns
#     that transition and two owners for one transition is the defect to avoid;
#   * a profile whose reading is UNMEASURED is never probed — a blind probe is a
#     turn spent to learn nothing, and `unmeasured` is a real third state;
#   * so the only profile probed is one that is walled AND still before its
#     printed reset, at most once per _HB_QUOTA_PROBE_EVERY_SEC — and on a still
#     walled account the provider REFUSES the turn, which spends nothing. The one
#     turn it can actually cost is spent only when the account is live again,
#     which is exactly the answer being bought.
#
# THE PROBE IS HEADLESS, NOT A SEAT. `auth_probe_output` runs the type's own
# `--print` invocation under the profile's combined.env (the precedence systemd
# uses) as the `claude` user. Print mode renders no picker, so this probe cannot
# leave a seat sitting on a chooser — the failure mode the row named. A seat that
# IS on one is DIVE-4581's subject and is answered by the supervisor tick.
#
# AND IT NEVER INFERS "LIVE" FROM SILENCE. An empty probe, a network error, a
# timeout and an auth failure are all `unknown`, and `unknown` changes nothing.
# `live` requires the sentinel the probe asked for to come back — positive
# evidence that the provider served a turn on this account — because the action
# on `live` is to restart seats and rewrite a recorded deadline, and doing that
# on a blind probe would be far worse than missing one early reset.
_HB_QUOTA_PROBE_EVERY_SEC="${_HB_QUOTA_PROBE_EVERY_SEC:-3600}"
_HB_QUOTA_PROBE_TIMEOUT_SEC="${_HB_QUOTA_PROBE_TIMEOUT_SEC:-60}"
# THE TICK IS THE FLEET'S DISPATCHER AND THIS SWEEP RUNS INSIDE IT. A walled
# account refuses in seconds — that is the common case and it is cheap — but a
# hung provider connection would otherwise hold the tick for one timeout PER
# walled account. So the pass carries a wall-clock budget: it always fires at
# least one probe (a budget that can starve every probe is a wedge, not a
# bound), and stops once it has spent this much, deferring the rest to the next
# cadence and SAYING so. 180s ~= three timeouts; an hourly pass that cannot
# finish inside that is a provider problem, not a reason to stall dispatch.
_HB_QUOTA_PROBE_BUDGET_SEC="${_HB_QUOTA_PROBE_BUDGET_SEC:-180}"
_HB_QUOTA_PROBE_SENTINEL="${_HB_QUOTA_PROBE_SENTINEL:-FIVEDIVEQUOTAPROBEOK}"

# _hb_quota_probe_decide <state> <resetEpoch|""> <now> — pure. Echoes `probe`
# or `skip:<reason>`. The reason is not decoration: it is what the log line says
# and what the harness asserts, so a silent skip cannot pass for a probe.
_hb_quota_probe_decide() {
  local state="${1:-}" reset="${2:-}" now="${3:-0}"
  case "$state" in
    exhausted) ;;
    clear)     printf 'skip:headroom\n'; return 0 ;;
    *)         printf 'skip:unmeasured\n'; return 0 ;;
  esac
  # ARMED EXPLICITLY, not left to a happy accident. `quota_wall_reset_guard`
  # already rewrites an exhausted reading whose window has reset to `unmeasured`,
  # so this branch is belt to that suspenders — but the property being protected
  # (the heartbeat's un-park owns a lapsed deadline, alone) is this sweep's, and
  # a property nothing here tests is a property that drifts away from here.
  if [[ "$reset" =~ ^[0-9]+$ ]] && (( reset > 0 && now >= reset )); then
    printf 'skip:deadline-passed\n'; return 0
  fi
  printf 'probe\n'
}

# _hb_quota_probe_classify <sentinel> — pure, reads the probe output on stdin.
# Echoes live | walled | unknown. ORDER IS LOAD-BEARING: the wall is checked
# BEFORE the sentinel, so a refusal that happens to quote the prompt back can
# never be read as a served turn.
_hb_quota_probe_classify() {
  local sentinel="${1:-$_HB_QUOTA_PROBE_SENTINEL}" out pat
  out=$(cat)
  [[ -n "${out//[[:space:]]/}" ]] || { printf 'unknown\n'; return 0; }
  pat="${_SUP_QUOTA_PAT:-usage[[:space:]]+limit[[:space:]]+reached|hit[[:space:]]+your[[:space:]]+([^[:space:]]+[[:space:]]+)?((monthly|weekly|daily)([[:space:]]+spend)?|session|usage|5[[:space:]-]?hour)[[:space:]]+limit|quota[[:space:]]+exhausted|insufficient_quota}"
  grep -qiE "$pat" <<<"$out" 2>/dev/null && { printf 'walled\n'; return 0; }
  grep -qF "$sentinel" <<<"$out" 2>/dev/null && { printf 'live\n'; return 0; }
  printf 'unknown\n'
}

# _hb_quota_probe_run <profile> — fire ONE turn on that profile and echo what
# came back. The seam `_HB_QUOTA_PROBE_CMD` lets a harness drive the sweep with
# no provider, no sudo and no network; it is never set in production.
_hb_quota_probe_run() {
  local profile="$1" bin cmd
  if [[ -n "${_HB_QUOTA_PROBE_CMD:-}" ]]; then
    "${_HB_QUOTA_PROBE_CMD}" "$profile" 2>&1 || true
    return 0
  fi
  declare -F auth_probe_output >/dev/null 2>&1 || return 0
  bin="${TYPE_BIN[claude]:-/home/claude/.local/bin/claude}"
  cmd="${bin} --strict-mcp-config --print $(printf '%q' "Reply with exactly this word and nothing else: ${_HB_QUOTA_PROBE_SENTINEL}")"
  auth_probe_output claude "$profile" "$_HB_QUOTA_PROBE_TIMEOUT_SEC" "$cmd" || true
  return 0
}

# _hb_quota_probe_walled_seats <profile> <registry-json> — the seats bound to
# this profile whose NEWEST supervisor observation is quota-exhausted. The
# newest observation, not "a wall ever seen": the same authority
# `_hb_quota_park_until_seat` uses, so this sweep and the park can never disagree
# about who is parked.
_hb_quota_probe_walled_seats() {
  local profile="$1" reg="$2" walled seat
  walled=$(db "SELECT agent FROM supervisor_events
                WHERE id IN (SELECT MAX(id) FROM supervisor_events GROUP BY agent)
                  AND classification='quota-exhausted';" 2>/dev/null) || return 0
  [[ -n "$walled" ]] || return 0
  while IFS= read -r seat; do
    [[ -n "$seat" ]] || continue
    [[ "$(jq -r --arg n "$seat" '.agents[$n].authProfile // ""' <<<"$reg" 2>/dev/null)" == "$profile" ]] || continue
    printf '%s\n' "$seat"
  done <<<"$walled"
}

# _hb_quota_probe_correct_deadline <seat> <now> — REWRITE THE STORED DEADLINE to
# the instant the reset was MEASURED. Echoes the number of rows it moved.
#
# This is the half of the row that is easy to leave out and fatal to leave out.
# Every consumer of the park — `_hb_quota_park_until_seat`, `_hb_quota_parked`,
# `_hb_quota_unpark` — derives it from `signals.quotaDeadlineEpoch` on the seat's
# newest observation. Restarting a seat without correcting that number leaves the
# next tick re-deriving the wall's PRINTED time and re-parking the seat we just
# freed.
#
# It edits the deadline and NOT the classification on purpose. The classification
# records what the pane said and stays true; the deadline records when the wall
# lifts, and we have just measured that it lifted early. Leaving the class as
# `quota-exhausted` with a past deadline is precisely the input `_hb_quota_unpark`
# is built to act on — so the transition keeps its ONE owner, which re-stamps the
# budget clocks and wakes the seat. `quotaDeadlineCorrectedAt` is written beside
# it so a later reader can see the number was measured here, not printed by a
# wall.
_hb_quota_probe_correct_deadline() {
  local seat="$1" now="$2" moved
  moved=$(db "UPDATE supervisor_events
                 SET signals = json_set(signals,
                                        '\$.signals.quotaDeadlineEpoch', ${now},
                                        '\$.signals.quotaDeadlineCorrectedAt', ${now})
               WHERE id = (SELECT MAX(id) FROM supervisor_events WHERE agent=$(sqlq "$seat"))
                 AND classification='quota-exhausted'
                 AND COALESCE(json_extract(signals, '\$.signals.quotaDeadlineEpoch'), 0) > ${now};
              SELECT changes();" 2>/dev/null) || moved=0
  [[ "$moved" =~ ^[0-9]+$ ]] || moved=0
  printf '%s' "$moved"
}

# _hb_quota_probe_release <profile> <now> <registry-json> — the account is live
# again. Put its parked seats back to work. Echoes "<restarted> <corrected>".
#
# ORDER IS THE DESIGN. (1) correct the deadline, so nothing can re-park the seat
# on the printed time. (2) restart the seat — a parked Claude Code session is
# waiting on ITS OWN clock and will not resume just because the provider changed
# its mind, so a fresh session is what makes the seat able to work, and it also
# ends any stale picker without a keystroke. (3) settle the pane, then hand the
# seat to `_hb_quota_unpark` with a zero grace: it re-stamps the budget clock on
# the held rows (so nothing is reaped on a claim age that accrued while the seat
# was TOLD not to work) and wakes it onto its held row. We call the existing
# owner rather than re-implementing three lines of it.
#
# The grace is zero HERE and only here: its purpose upstream is to give a seat
# one tick to resume on its own before anything is taken off it, and we have just
# restarted the seat, which is a stronger act than waiting for a self-resume that
# cannot come.
#
# AN OPERATOR PARK OUTRANKS THIS. A seat whose desiredState is stopped was parked
# by a person; the account being live again is not a reason to start it. Its
# deadline is still corrected (that record should not stay wrong), and it is
# neither restarted nor woken.
_hb_quota_probe_release() {
  local profile="$1" now="$2" reg="$3" seat restarted=0 corrected=0 moved
  while IFS= read -r seat; do
    [[ -n "$seat" ]] || continue
    moved=$(_hb_quota_probe_correct_deadline "$seat" "$now")
    (( moved > 0 )) && corrected=$((corrected + 1))
    if declare -F _hb_agent_is_parked >/dev/null 2>&1 && _hb_agent_is_parked "$seat"; then
      _hb_log "[$seat] account '${profile}' reset early, but this seat is parked by operator intent — deadline corrected, NOT restarted (DIVE-4591)"
      continue
    fi
    if systemctl restart "5dive-agent@${seat}.service" 2>/dev/null; then
      restarted=$((restarted + 1))
      _hb_log "[$seat] account '${profile}' reset EARLY — restarted the seat onto a fresh session (its parked session waits on the wall's printed time and cannot resume itself) (DIVE-4591)"
      declare -F _hb_wake_settle_tmux >/dev/null 2>&1 && _hb_wake_settle_tmux "$seat"
    else
      _hb_log "[$seat] account '${profile}' reset early — restart FAILED (systemctl); the deadline is corrected either way, so the ordinary un-park still frees the claim (DIVE-4591)"
    fi
    # The single owner of the transition. Zero grace: see above.
    _hb_quota_unpark "$seat" 0 || true
  done < <(_hb_quota_probe_walled_seats "$profile" "$reg")
  printf '%s %s' "$restarted" "$corrected"
}

# _hb_quota_probe_accounts <registry-json> — the auth profiles worth probing:
# named (not `@self:` — those carry no combined.env to probe under), bound to at
# least one claude-type seat, and holding a readable credential. Anything else
# would be a turn spent against the wrong account or no account at all.
_hb_quota_probe_accounts() {
  local reg="$1" p
  while IFS= read -r p; do
    [[ -n "$p" && "$p" != "@self:"* ]] || continue
    [[ -r "${AUTH_PROFILES_DIR}/${p}/combined.env" ]] || continue
    printf '%s\n' "$p"
  done < <(jq -r '[.agents[] | select((.type // "claude") == "claude")
                            | .authProfile // ""] | unique | .[]' <<<"$reg" 2>/dev/null)
}

# ---------------------------------------------------------------------------
# DIVE-9650 — THE SAME EARLY-RESET QUESTION, FOR CODEX SEATS.
#
# Everything above is Claude-shaped: the reading is the account snapshot, the
# turn is `claude --print` as the `claude` user, the release restarts the seat.
# A Codex seat differs in three places, and each one is why this is a second
# pass and not a branch inside the first:
#
#   1. THE READING IS THE SEAT'S OWN ROLLOUT (`codex_quota_read_seat`,
#      src/lib/codex_quota.sh), classified against the clock: `exhausted` is a
#      refusal whose printed reset is still ahead, `recovered` is one whose reset
#      has passed (the heartbeat's un-park owns that, DIVE-7626), anything else
#      has headroom or no reading. One walled seat per login is probed, because
#      the wall is the login's: the other seats on it are released with it.
#   2. THE TURN RUNS AS THE SEAT, in its own CODEX_HOME. ChatGPT refresh tokens
#      are single-use (DIVE-7724): a refresh in any other copy of the login would
#      spend the token every seat holds. `--ephemeral` writes no rollout, so the
#      probe never becomes the seat's newest session (the dispatcher resumes that
#      thread, and run-state reads it); `--ignore-user-config` starts none of
#      the seat's MCP servers or hooks (a second Telegram poller would steal the
#      seat's updates). The reply is read from `-o` (the last message only),
#      and the sentinel is redacted from the transcript, which echoes the
#      prompt: an auth error beside an echoed prompt must never read `live`.
#   3. THE RELEASE DOES NOT RESTART. A Codex seat does not wait on its own clock:
#      the refused turn already ended, and its dispatcher serves the next one.
#      What WOULD keep it parked is the rollout, which still says "refused,
#      resets at <printed>" until the seat takes a turn. So the measured instant
#      is recorded per seat (`codex_quota_early_reset_mark`), every reader of
#      the rollout folds it in, and the stored deadline is corrected so the
#      un-park, the one owner of that transition, wakes the seat onto its row.
# _hb_quota_probe_seat_user <seat> — the unix user a seat runs as.
_hb_quota_probe_seat_user() {
  local seat="$1"
  if getent passwd "agent-${seat}" >/dev/null 2>&1; then printf 'agent-%s' "$seat"
  elif getent passwd "$seat" >/dev/null 2>&1; then printf '%s' "$seat"
  fi
}

# _hb_quota_probe_seat_home <seat> — its home. _HB_QUOTA_PROBE_HOME_ROOT is a
# harness seam (homes at <root>/agent-<seat>), never set in production.
_hb_quota_probe_seat_home() {
  local seat="$1" user
  if [[ -n "${_HB_QUOTA_PROBE_HOME_ROOT:-}" ]]; then
    printf '%s/agent-%s' "$_HB_QUOTA_PROBE_HOME_ROOT" "$seat"; return 0
  fi
  user=$(_hb_quota_probe_seat_user "$seat")
  [[ -n "$user" ]] && getent passwd "$user" 2>/dev/null | cut -d: -f6
}

# _hb_quota_probe_codex_walled <registry-json> — "<login>\t<seat>" for every
# codex seat whose NEWEST supervisor observation is quota-exhausted (the same
# authority as `_hb_quota_probe_walled_seats`). <login> is the seat's auth
# profile, empty for the shared default login: seats on one login share a wall.
_hb_quota_probe_codex_walled() {
  local reg="$1" walled
  walled=$(db "SELECT agent FROM supervisor_events
                WHERE id IN (SELECT MAX(id) FROM supervisor_events GROUP BY agent)
                  AND classification='quota-exhausted';" 2>/dev/null) || return 0
  [[ -n "$walled" ]] || return 0
  jq -r --arg w "$walled" '
    ($w | split("\n") | map(select(. != ""))) as $ws
    | .agents | to_entries[]
    | select((.value.type // "claude") == "codex" and (.key as $k | $ws | index($k)) != null)
    | "\(.value.authProfile // "")\t\(.key)"' <<<"$reg" 2>/dev/null | sort
}

# _hb_quota_probe_run_codex <seat> <login> — ONE `codex exec` turn as that seat;
# echoes the transcript (sentinel redacted) then the reply. The seam
# `_HB_QUOTA_PROBE_CODEX_CMD` lets a harness drive the pass with no provider.
_hb_quota_probe_run_codex() {
  local seat="$1" profile="${2:-}" user bin cmd sent q out sum=""
  if [[ -n "${_HB_QUOTA_PROBE_CODEX_CMD:-}" ]]; then
    "${_HB_QUOTA_PROBE_CODEX_CMD}" "$seat" "$profile" 2>&1 || true
    return 0
  fi
  declare -F auth_probe_output >/dev/null 2>&1 || return 0
  user=$(_hb_quota_probe_seat_user "$seat")
  [[ -n "$user" ]] || return 0
  bin="${TYPE_BIN[codex]:-/home/claude/.local/bin/codex}"
  sent="$_HB_QUOTA_PROBE_SENTINEL"
  [[ "$sent" =~ ^[A-Za-z0-9]+$ ]] || return 0
  q=$(printf '%q' "Reply with exactly this word and nothing else: ${sent}")
  cmd="f=\$(mktemp) || exit 0; $(printf '%q' "$bin") exec --ephemeral --skip-git-repo-check --ignore-user-config"
  cmd+=" --color never -s read-only -C /tmp -o \"\$f\" ${q} 2>&1 | sed 's/${sent}/[probe-word]/g';"
  cmd+=" printf '\\n'; cat \"\$f\" 2>/dev/null; rm -f \"\$f\""
  ! declare -F codex_login_sum >/dev/null || sum=$(codex_login_sum "$seat") || sum=""
  out=$(auth_probe_output codex "$profile" "$_HB_QUOTA_PROBE_TIMEOUT_SEC" "$cmd" "$user") || true
  # DIVE-11951: a turn refused on this seat's own sign-in is remembered.
  if declare -F codex_probe_note >/dev/null; then
    if grep -qF "$sent" <<<"$out"; then codex_probe_note "$seat" "$sum" answered
    else codex_probe_note "$seat" "$sum" "$out"; fi
  fi
  printf '%s\n' "$out"
  return 0
}

# _hb_quota_probe_release_codex <login> <now> <seat>... — the login served a
# turn early. Echoes "<released> <corrected>". Per seat: (1) record the measured
# instant, so no rollout reader re-parks it on the printed time; (2) correct the
# stored deadline; (3) unless an operator parked it, hand it to the un-park with
# zero grace, which re-stamps its held rows and wakes it onto one.
_hb_quota_probe_release_codex() {
  local profile="$1" now="$2" seat released=0 corrected=0 moved
  shift 2
  for seat in "$@"; do
    [[ -n "$seat" ]] || continue
    declare -F codex_quota_early_reset_mark >/dev/null 2>&1 && codex_quota_early_reset_mark "$seat" "$now"
    moved=$(_hb_quota_probe_correct_deadline "$seat" "$now")
    (( moved > 0 )) && corrected=$((corrected + 1))
    if declare -F _hb_agent_is_parked >/dev/null 2>&1 && _hb_agent_is_parked "$seat"; then
      _hb_log "[$seat] codex login '${profile:-default}' reset early, but this seat is parked by operator intent — deadline corrected, NOT woken (DIVE-9650)"
      continue
    fi
    released=$((released + 1))
    _hb_quota_unpark "$seat" 0 || true
  done
  printf '%s %s' "$released" "$corrected"
}

# _hb_quota_probe_codex_pass <now> <registry-json> <started> <budget> — the
# codex half of the hourly pass. Shares the sweep's counters and its budget.
_hb_quota_probe_codex_pass() {
  local now="$1" reg="$2" started="$3" budget="$4"
  declare -F codex_quota_read_seat >/dev/null 2>&1 || {
    _hb_log "[quota-probe] PACKAGING DEFECT: codex_quota_read_seat is not defined in this process — src/lib/codex_quota.sh is missing from the bundle manifest (build.sh). An early reset cannot be noticed for Codex seats on this box (DIVE-9650)."
    return 0
  }
  local pairs acct rep home m state window pct reset verdict out cls rel when
  local -a seats=()
  pairs=$(_hb_quota_probe_codex_walled "$reg")
  [[ -n "$pairs" ]] || return 0
  while IFS= read -r acct; do
    seats=()
    mapfile -t seats < <(awk -F'\t' -v a="$acct" '$1 == a { print $2 }' <<<"$pairs")
    (( ${#seats[@]} > 0 )) || continue
    rep="${seats[0]}"
    home=$(_hb_quota_probe_seat_home "$rep")
    m=""; [[ -n "$home" ]] && m=$(codex_quota_read_seat "$rep" "$home")
    state=""; window=""; pct=""; reset=""
    IFS=$'\037' read -r state window pct reset _ _ <<<"$(codex_quota_state "$m" "$now")"
    case "$state" in
      exhausted)          verdict=$(_hb_quota_probe_decide exhausted "$reset" "$now") ;;
      recovered)          verdict=$(_hb_quota_probe_decide exhausted "${reset:-$now}" "$now") ;;
      healthy|near-limit) verdict="skip:headroom" ;;
      *)                  verdict="skip:unmeasured" ;;
    esac
    if [[ "$verdict" != "probe" ]]; then
      _HB_QPROBE_SKIPPED=$((_HB_QPROBE_SKIPPED + 1))
      [[ "$verdict" == "skip:deadline-passed" ]] && \
        _hb_log "[quota-probe] codex login '${acct:-default}' (seat ${rep}) is walled but its printed reset has passed — NOT probed; the heartbeat's own un-park owns that transition (DIVE-9650)"
      continue
    fi
    if (( _HB_QPROBE_FIRED > 0 )) && (( $(date +%s) - started >= budget )); then
      _HB_QPROBE_SKIPPED=$((_HB_QPROBE_SKIPPED + 1))
      _hb_log "[quota-probe] codex login '${acct:-default}' is due a probe but this pass has spent its ${budget}s wall-clock budget — deferred to the next cadence (DIVE-9650)"
      continue
    fi
    when="unknown"; [[ -n "$reset" ]] && when="still ahead"
    _hb_log "[quota-probe] codex login '${acct:-default}' (seat ${rep}) reads ${pct:-?}% of its ${window:-?} limit and its printed reset is ${when} — SPENDING ONE SHORT TURN (codex exec, ephemeral, as the seat) to ask whether the window moved early. Cost: one short turn on this login (~2.2k tokens, measured 2026-11-30, mostly the system prompt); a still-walled login REFUSES it and spends nothing (DIVE-9650)"
    _HB_QPROBE_FIRED=$((_HB_QPROBE_FIRED + 1))
    out=$(_hb_quota_probe_run_codex "$rep" "$acct")
    cls=$(printf '%s' "$out" | _hb_quota_probe_classify)
    case "$cls" in
      live)
        _HB_QPROBE_RESET=$((_HB_QPROBE_RESET + 1))
        rel=$(_hb_quota_probe_release_codex "$acct" "$now" "${seats[@]}")
        _hb_log "[quota-probe] codex login '${acct:-default}' EARLY RESET: the provider served a turn before the reset its own wall printed — ${rel% *} seat(s) released, ${rel#* } stored deadline(s) corrected to the measured instant so nothing re-parks them (DIVE-9650)"
        ;;
      walled)
        _HB_QPROBE_WALLED=$((_HB_QPROBE_WALLED + 1))
        _hb_log "[quota-probe] codex login '${acct:-default}' still walled — the turn was refused, nothing released (DIVE-9650)"
        ;;
      *)
        _HB_QPROBE_UNKNOWN=$((_HB_QPROBE_UNKNOWN + 1))
        _hb_log "[quota-probe] codex login '${acct:-default}' probe returned NEITHER the sentinel nor a wall (empty, timeout, network or auth) — COULD-NOT-DETERMINE, so nothing changes (DIVE-9650)"
        ;;
    esac
  done < <(cut -f1 <<<"$pairs" | sort -u)
  return 0
}

# _hb_quota_probe_sweep <now> <registry-json> — the hourly pass. Same isolation
# contract as every other sweep: it must never abort the wake loop, and it must
# never report a probe it did not fire.
_hb_quota_probe_sweep() {
  local now="$1" reg="${2:-}"
  _HB_QPROBE_FIRED=0; _HB_QPROBE_SKIPPED=0; _HB_QPROBE_RESET=0; _HB_QPROBE_UNKNOWN=0; _HB_QPROBE_WALLED=0
  [[ "${QUOTA_EARLY_PROBE:-on}" == "off" ]] && return 0
  # The literal is repeated here ON PURPOSE. Every other fallback in this pair
  # of lines is a VARIABLE, and a cadence that falls back to an unset variable
  # is a cadence of zero — i.e. a probe on every tick, a turn a minute, the one
  # failure of this sweep that costs real money. A bad value lands on the hour.
  local every="${QUOTA_EARLY_PROBE_EVERY_SEC:-${_HB_QUOTA_PROBE_EVERY_SEC:-3600}}"
  [[ "$every" =~ ^[0-9]+$ ]] && (( every > 0 )) || every=3600
  # A packaging defect is NAMED, never swallowed — silence here reads exactly
  # like "no account was walled", which is the shape of the defect this sweep
  # exists to end (same rule as the snapshot sweep above).
  if ! declare -F quota_wall_account >/dev/null 2>&1; then
    _hb_log "[quota-probe] PACKAGING DEFECT: quota_wall_account is not defined in this process — src/lib/quota_wall.sh is missing from the bundle manifest (build.sh). An early provider reset cannot be noticed on this box (DIVE-4591)."
    return 0
  fi
  local stamp="${STATE_DIR:-/var/lib/5dive}/quota-probe.stamp" last
  last=$(cat "$stamp" 2>/dev/null) || last=0
  [[ "$last" =~ ^[0-9]+$ ]] || last=0
  # A stamp from the FUTURE (clock step, restored backup) would otherwise wedge
  # the probe until real time caught up — the failure that looks like success.
  (( last > now )) && last=0
  (( now - last < every )) && return 0
  # Stamp BEFORE the pass: the tick fires every minute and a pass blocked on a
  # slow provider must not be re-entered by the next one. A crashed pass just
  # waits one cadence.
  printf '%s\n' "$now" > "$stamp" 2>/dev/null || true
  [[ -n "$reg" ]] || reg=$(registry_read 2>/dev/null) || return 0
  [[ -n "$reg" ]] || return 0
  local budget="${_HB_QUOTA_PROBE_BUDGET_SEC:-180}"
  [[ "$budget" =~ ^[0-9]+$ ]] || budget=180
  local started; started=$(date +%s)
  local acct rec state window pct resets reset_ep verdict out cls rel
  local us="${QUOTA_US:-}"; [[ -n "$us" ]] || us=$'\037'
  while IFS= read -r acct; do
    [[ -n "$acct" ]] || continue
    rec=$(quota_wall_account "$acct" 2>/dev/null) || rec=""
    state=""; window=""; pct=""; resets=""
    IFS="$us" read -r state window pct resets _ _ <<<"$rec"
    reset_ep=""
    [[ -n "$resets" ]] && { reset_ep=$(date -u -d "$resets" +%s 2>/dev/null) || reset_ep=""; }
    verdict=$(_hb_quota_probe_decide "$state" "$reset_ep" "$now")
    if [[ "$verdict" != "probe" ]]; then
      _HB_QPROBE_SKIPPED=$((_HB_QPROBE_SKIPPED + 1))
      [[ "${verdict#skip:}" == "deadline-passed" ]] && \
        _hb_log "[quota-probe] '${acct}' is walled but its printed reset has passed — NOT probed; the heartbeat's own un-park owns that transition (DIVE-4591)"
      continue
    fi
    if (( _HB_QPROBE_FIRED > 0 )) && (( $(date +%s) - started >= budget )); then
      _HB_QPROBE_SKIPPED=$((_HB_QPROBE_SKIPPED + 1))
      _hb_log "[quota-probe] '${acct}' is due a probe but this pass has spent its ${budget}s wall-clock budget — deferred to the next cadence rather than holding the dispatch tick (DIVE-4591)"
      continue
    fi
    # THE COST LINE, every time a turn is spent. A box owner has to be able to
    # see what this watcher costs them without reading the source.
    _hb_log "[quota-probe] '${acct}' reads ${pct:-?}% of its ${window:-?} limit and its printed reset is still ahead — SPENDING ONE SHORT TURN to ask whether the window moved early. Cost: one ~10-token print-mode turn on this account; a still-walled account REFUSES it and spends nothing (DIVE-4591)"
    _HB_QPROBE_FIRED=$((_HB_QPROBE_FIRED + 1))
    out=$(_hb_quota_probe_run "$acct")
    cls=$(printf '%s' "$out" | _hb_quota_probe_classify)
    case "$cls" in
      live)
        _HB_QPROBE_RESET=$((_HB_QPROBE_RESET + 1))
        rel=$(_hb_quota_probe_release "$acct" "$now" "$reg")
        _hb_log "[quota-probe] '${acct}' EARLY RESET: the provider served a turn before the reset time its own wall printed — ${rel% *} seat(s) restarted, ${rel#* } stored deadline(s) corrected to the measured instant so nothing re-parks them (DIVE-4591)"
        ;;
      walled)
        _HB_QPROBE_WALLED=$((_HB_QPROBE_WALLED + 1))
        _hb_log "[quota-probe] '${acct}' still walled — the turn was refused, nothing restarted, no row's clock moved (DIVE-4591)"
        ;;
      *)
        _HB_QPROBE_UNKNOWN=$((_HB_QPROBE_UNKNOWN + 1))
        _hb_log "[quota-probe] '${acct}' probe returned NEITHER the sentinel nor a wall (empty, timeout, network or auth) — COULD-NOT-DETERMINE, so nothing changes. A blind probe is never read as headroom (DIVE-4591)"
        ;;
    esac
  done < <(_hb_quota_probe_accounts "$reg")
  # DIVE-9650: the Codex seats, same cadence, same budget, same counters.
  _hb_quota_probe_codex_pass "$now" "$reg" "$started" "$budget"
  return 0
}

# --- DIVE-7118 stuck-login sweep ----------------------------------------------
# witty-palm, 2026-10-27: four seats on the login 'ningidrin' woke every 30 min
# for 8 hours and stopped with no reply each time (StopFailure 'stop'). Every
# status read ok and nobody was told: DIVE-6734 silenced every notice from a
# turn nobody started, which is right for a usage limit (it lifts by itself) and
# wrong here (nothing resumes until a person signs the login in again). So this
# is the one exception: when seats read `failing` (seat_turn_trouble), the owner
# gets ONE message per login, naming it and the fix. The stamp is per login and
# lives as long as the episode: four seats on one login are one message, and the
# stamp goes when no seat on that login is failing, so the next episode tells
# them again. A rate limit never reads `failing`, so it never sends this.
_hb_stuck_login_text() { # <login, "" = the box's shared login> <seats, comma-joined>
  local who="the AI login \"$1\""
  [[ -n "$1" ]] || who="your box's shared AI login"
  printf '%s' "⚠️ ${who^} has stopped working. $2 keep waking up and stopping with no reply.

To fix it, sign in to it again in Settings → AI subscriptions. Or ask your lead agent to move them to another login."
}

# DIVE-11957: Anthropic asks the account to verify itself (seat_refusal.sh). The
# sign-in works, so this never says to sign in again: it carries Anthropic's link.
_hb_verify_account_text() { # <login, "" = the box's shared login> <seats, comma-joined> <link or "">
  local who="the AI login \"$1\"" fix="To fix it, the account's owner needs to complete the check with Anthropic."
  [[ -n "$1" ]] || who="your box's shared AI login"
  [[ -z "$3" ]] || fix="To fix it, open this page and follow the steps: $3"
  printf '%s' "⚠️ Anthropic needs to verify the account behind ${who}. $2 can't answer until that's done.

${fix}"
}

# DIVE-11154 (report 4213): a Codex sign-in that expired and did not renew when
# its seats were woken. Nobody was told and rows kept landing on them for weeks.
_hb_dead_signin_text() { # <login, "" = the box's shared login> <seats, comma-joined>
  local who="the Codex sign-in \"$1\""
  [[ -n "$1" ]] || who="your box's Codex sign-in"
  printf '%s' "⚠️ ${who^} has expired. $2 can't pick up tasks or messages until you sign in again.

To fix it, sign in again in Settings → AI subscriptions. Or ask your lead agent to move them to another AI."
}

# DIVE-7527 (teal-fox, 2026-10-31): a run of turns the AI safety filter refused
# ("safeguards flagged this message") reads `content-refused`, not `failing`.
# The login works, so "sign in again" sent the owner to a fix that does
# nothing; the conversation is what is refused, and a new one (a restart)
# answers. One message per SEAT, since it is that seat's conversation.
_hb_content_refused_text() { # <seat>
  printf '%s' "⚠️ $1 keeps having its conversation refused by the AI's safety filter. Its AI login works, so signing in again won't help.

Restart $1 to start a new conversation: ask your lead agent, or run 5dive agent restart $1"
}

# One message through the owner's normal channel: the paired chat of the first
# telegram seat, preferring one that is not stuck itself (its bot works either
# way: a bot does not use the AI login). 0 only on a Bot API receipt.
# DIVE-9491: root-run — its one caller is `heartbeat tick` (require_root). A seat
# is "telegram-enabled" when its token file EXISTS, never when this uid can read
# it: a -r test here made the selection depend on the group read, so dropping it
# would have skipped every seat with no error. Readability is _task_agent_channel's
# call (blind -> 1, the next pass retries).
_hb_stuck_login_deliver() { # <text> <stuck seats, comma-joined>
  local text="$1" stuck=",${2// /}," name pass
  declare -F _task_agent_channel >/dev/null 2>&1 || return 1
  declare -F _task_send_owner >/dev/null 2>&1 || return 1
  for pass in other stuck; do
    while IFS= read -r name; do
      [[ -n "$name" && -e "${CONNECTORS_DIR}/telegram-${name}.env" ]] || continue
      if [[ "$pass" == other ]]; then [[ "$stuck" != *",$name,"* ]] || continue
      else [[ "$stuck" == *",$name,"* ]] || continue; fi
      _task_agent_channel "$name" || continue
      TASK_SEND_DELIVERED=0
      _task_send_owner "$text"
      [[ "${TASK_SEND_DELIVERED:-0}" == 1 ]] && return 0
    done < <(jq -r '.agents | keys[]' "$REGISTRY" 2>/dev/null)
  done
  return 1
}

_hb_stuck_login_sweep() { # <now> <registry json>
  declare -F seat_turn_trouble >/dev/null 2>&1 || return 0
  local now="$1" reg="$2" dir="${HB_STUCK_LOGIN_DIR:-${STATE_DIR:-/var/lib/5dive}/stuck-login}"
  mkdir -p "$dir" 2>/dev/null || return 0
  local last=0; last=$(cat "$dir/.last" 2>/dev/null) || last=0
  [[ "$last" =~ ^[0-9]+$ ]] || last=0
  (( now - last >= ${HB_STUCK_LOGIN_EVERY_SEC:-600} )) || return 0
  printf '%s\n' "$now" >"$dir/.last" 2>/dev/null || true
  local -A stuck=() refused=() dead=() verify=() vlink=()
  local name login t key f
  while IFS=$'\t' read -r name login; do
    [[ -n "$name" ]] || continue
    t=$(seat_turn_trouble "$name" "$(seat_started_epoch "$name")") || continue
    [[ "${t%%$'\t'*}" == content-refused ]] && { refused[$name]=1; continue; }
    # DIVE-11154: a dead Codex sign-in reads `refused` (it holds dispatch) and
    # needs the same person as a stuck login: one message per login.
    if [[ "${t%%$'\t'*}" == refused && "$t" == *"${SEAT_CODEX_DEAD_TAG:-Codex sign-in expired}"* ]]; then
      key="${login:-default}"
      dead[$key]+="${dead[$key]:+, }${name}"
      continue
    fi
    [[ "${t%%$'\t'*}" == failing ]] || continue
    key="${login:-default}"
    if [[ "${t#*$'\t'}" == "${SEAT_VERIFY_TAG:-Anthropic needs to verify this account}"* ]]; then
      verify[$key]+="${verify[$key]:+, }${name}"
      [[ -n "${vlink[$key]:-}" ]] || vlink[$key]=$(seat_verify_link "$t")
      continue
    fi
    stuck[$key]+="${stuck[$key]:+, }${name}"
  done < <(jq -r '.agents // {} | to_entries[] | [.key, (.value.authProfile // "" | if . == "default" then "" else . end)] | @tsv' <<<"$reg" 2>/dev/null)
  # DIVE-11154: a dead Codex sign-in, once per login per episode (stamp dead-<login>,
  # gone when no seat on it reads dead, so a later episode tells them again).
  for key in "${!dead[@]}"; do
    f="$dir/dead-${key//[^A-Za-z0-9._-]/_}"
    [[ -e "$f" ]] && continue
    login="$key"; [[ "$key" == default ]] && login=""
    if _hb_stuck_login_deliver "$(_hb_dead_signin_text "$login" "${dead[$key]}")" "${dead[$key]}"; then
      printf '%s\n' "${dead[$key]}" >"$f" 2>/dev/null || true
      _hb_log "[dead-signin] told the owner: the Codex sign-in '${key}' is dead on ${dead[$key]} (DIVE-11154)"
    else
      _hb_log "[dead-signin] the Codex sign-in '${key}' is dead on ${dead[$key]}; the owner could not be reached, retrying next pass (DIVE-11154)"
    fi
  done
  for f in "$dir"/dead-*; do
    [[ -e "$f" ]] || continue
    key="${f##*/dead-}"
    [[ -n "${dead[$key]+x}" ]] && continue
    rm -f "$f"
    _hb_log "[dead-signin] the Codex sign-in '${key}' works again (DIVE-11154)"
  done
  # DIVE-11957: an account Anthropic wants verified, once per login per episode
  # (stamp verify-<login>). Another seat's stop on that login is the same cause, so
  # it never also sends "sign in again".
  for key in "${!verify[@]}"; do
    unset "stuck[$key]"
    f="$dir/verify-${key//[^A-Za-z0-9._-]/_}"
    [[ -e "$f" ]] && continue
    login="$key"; [[ "$key" == default ]] && login=""
    if _hb_stuck_login_deliver "$(_hb_verify_account_text "$login" "${verify[$key]}" "${vlink[$key]:-}")" "${verify[$key]}"; then
      printf '%s\n' "${verify[$key]}" >"$f" 2>/dev/null || true
      _hb_log "[verify-account] told the owner: Anthropic wants the account of login '${key}' verified; stopped: ${verify[$key]} (DIVE-11957)"
    else
      _hb_log "[verify-account] Anthropic wants the account of login '${key}' verified; the owner could not be reached, retrying next pass (DIVE-11957)"
    fi
  done
  for f in "$dir"/verify-*; do
    [[ -e "$f" ]] || continue
    key="${f##*/verify-}"
    [[ -n "${verify[$key]+x}" ]] && continue
    rm -f "$f"
    _hb_log "[verify-account] login '${key}' no longer waits for Anthropic's check (DIVE-11957)"
  done
  for key in "${!stuck[@]}"; do
    f="$dir/sent-${key//[^A-Za-z0-9._-]/_}"
    if [[ -e "$f" ]]; then continue; fi
    login="$key"; [[ "$key" == default ]] && login=""
    if _hb_stuck_login_deliver "$(_hb_stuck_login_text "$login" "${stuck[$key]}")" "${stuck[$key]}"; then
      printf '%s\n' "${stuck[$key]}" >"$f" 2>/dev/null || true
      _hb_log "[stuck-login] told the owner: login '${key}' is stuck on ${stuck[$key]} (DIVE-7118)"
    else
      _hb_log "[stuck-login] login '${key}' is stuck on ${stuck[$key]}; the owner could not be reached, retrying next pass (DIVE-7118)"
    fi
  done
  for f in "$dir"/sent-*; do
    [[ -e "$f" ]] || continue
    key="${f##*/sent-}"
    [[ -n "${stuck[$key]+x}" ]] && continue
    rm -f "$f"
    _hb_log "[stuck-login] login '${key}' works again (no seat on it is failing) (DIVE-7118)"
  done
  # DIVE-7527: the same stamp/clear rules, keyed per seat (content-<seat>).
  for name in "${!refused[@]}"; do
    f="$dir/content-${name//[^A-Za-z0-9._-]/_}"
    [[ -e "$f" ]] && continue
    if _hb_stuck_login_deliver "$(_hb_content_refused_text "$name")" "$name"; then
      printf '%s\n' "$name" >"$f" 2>/dev/null || true
      _hb_log "[content-refused] told the owner: ${name}'s conversation keeps being refused by the AI safety filter; restart it (DIVE-7527)"
    else
      _hb_log "[content-refused] ${name}'s conversation keeps being refused by the AI safety filter; the owner could not be reached, retrying next pass (DIVE-7527)"
    fi
  done
  for f in "$dir"/content-*; do
    [[ -e "$f" ]] || continue
    name="${f##*/content-}"
    [[ -n "${refused[$name]+x}" ]] && continue
    rm -f "$f"
    _hb_log "[content-refused] ${name} answers again (DIVE-7527)"
  done
  return 0
}

# DIVE-9329: the pre-sale handover to the first hire (DIVE-8946) lives in
# hosted@5dive-plugins (`5dive handover _tick`): it reads 5dive's API as the box,
# so it has no use on a self-hosted one. Core keeps only the gate, so a box that
# cannot need it pays a stat and no fork: a box with the demo AI account (a paid
# 5dive server), no handed-over / welcomed record in <state>/helper, and the
# official plugin claiming the verb. Run in a subshell (the dispatch execs),
# with no audit row: an unclaimed spare waits here every tick until its first
# hire, and the heartbeat log already carries what the plugin did. Never fatal.
_hb_handover_tick() {
  local d="$STATE_DIR/helper" out
  [[ -e "$d/handed-over" || -e "$d/welcomed" ]] && return 0
  [[ -s "$AUTH_PROFILES_DIR/demo-ai/combined.env" ]] || return 0
  lazy_need _plugin_verb_is_ours _plugin_dispatch_verb
  _plugin_verb_is_ours handover hosted@5dive-plugins || return 0
  out=$( (AUDIT_LOG=""; _plugin_dispatch_verb handover _tick) </dev/null 2>&1 ) || true
  [[ -z "$out" ]] || _hb_log "[handover] $(tr '\n' ';' <<<"$out")"
  return 0
}

cmd_heartbeat_tick() {
  require_root "heartbeat tick"
  tasks_db_init
  _HB_BALANCE_TICK_MOVED=0   # DIVE-6106: one balance move fleet-wide per tick
  local reg now; reg=$(registry_read); now=$(date +%s)
  _hb_handover_tick
  local checked=0 woke=0 reaped=0 reclaimed=0 starved=0 sk_notdue=0 sk_busy=0 sk_nowork=0 sk_fail=0 sk_spread=0 sk_active=0 sk_budget=0 sk_held=0 sk_capped=0 sk_parked=0 sk_pace=0
  local today; today=$(date +%F)   # DIVE-1858 wake-budget day key (YYYY-MM-DD)
  # DIVE-4585: republish the account-usage snapshot FIRST, before anything in
  # this tick reads an account's headroom. The pacing floor below consults it
  # (through `_grader_account_reading_json`) for exactly the accounts whose seats
  # are all idle, so a snapshot refreshed after the wake loop would be a snapshot
  # this tick paced without. Same isolation contract as every other sweep.
  # DIVE-5690: re-assert who may read the box's keys. One writer is outside this
  # repo (5dive-api's shelld rewrites connectord.env root:claude 640 on every
  # token rotation), so install-time alone would leave that file open to every
  # standard seat from the first rotation on. Costs one stat per key file.
  local _hb_sp; _hb_sp=$(secrets_posture_reconcile --quiet "$reg" 2>&1) || _hb_log "[secrets-posture] pass errored (non-fatal): ${_hb_sp}"
  [[ -z "$_hb_sp" ]] || _hb_log "[secrets-posture] ${_hb_sp}"
  # DIVE-7724: a Codex seat that refreshed its ChatGPT login spent the token
  # every other copy holds. Hand the newest copy back to the account and out to
  # the seats on it, so the next hire and the next refresh both find a live one.
  # DIVE-11951: first put a seat's start file back on the account the registry
  # names; the sync takes its seats from that file.
  local _hb_per; _hb_per=$(agent_profile_env_repair "$reg" 2>&1) || true
  [[ -z "$_hb_per" ]] || _hb_log "[account-files] $(tr '\n' ';' <<<"$_hb_per")"
  local _hb_cls; _hb_cls=$(codex_login_sync 2>&1) || true
  [[ -z "$_hb_cls" ]] || _hb_log "[codex-login-sync] $(tr '\n' ';' <<<"$_hb_cls")"
  # DIVE-11761: a restart cut off setting a plugin up for the agents. Two globs
  # when nothing is owed; the work itself runs in its own unit, not in this tick.
  if declare -F plugin_seat_resume >/dev/null 2>&1; then plugin_seat_resume || _hb_log "[plugin-seats] resume errored (non-fatal)"; fi
  _hb_account_poll_sweep "$now" || _hb_log "[account-poll] pass errored (non-fatal)"
  _hb_quota_snapshot_sweep "$now" || _hb_log "[quota-snapshot] pass errored (non-fatal)"
  (( ${_HB_QSNAP_RAN:-0} || ${_HB_QSNAP_FAILED:-0} )) \
    && _hb_log "[quota-snapshot] account-usage snapshot ${_HB_QSNAP_RAN:-0} published, ${_HB_QSNAP_FAILED:-0} failed (cadence ${_HB_QUOTA_SNAPSHOT_EVERY_SEC:-120}s, consumer fence ${QUOTA_SNAPSHOT_MAX_AGE:-600}s)" || true
  # DIVE-4591: and THEN ask whether a wall lifted EARLY — after the republish
  # above, so the reading this decides on is this tick's, not the last one's.
  # Hourly, account-level, and it spends a turn only on an account that is walled
  # and still before its printed reset. Isolated like every other sweep.
  _hb_quota_probe_sweep "$now" "$reg" || _hb_log "[quota-probe] pass errored (non-fatal)"
  (( ${_HB_QPROBE_FIRED:-0} )) \
    && _hb_log "[quota-probe] ${_HB_QPROBE_FIRED} probe(s) fired: ${_HB_QPROBE_RESET:-0} early reset(s), ${_HB_QPROBE_WALLED:-0} still walled, ${_HB_QPROBE_UNKNOWN:-0} could-not-determine; ${_HB_QPROBE_SKIPPED:-0} account(s) skipped unprobed (cadence ${_HB_QUOTA_PROBE_EVERY_SEC:-3600}s)" || true
  # DIVE-138: materialize due recurring templates FIRST so a freshly-cloned todo
  # is eligible for the wake loop below this same tick. Isolated — a failure here
  # must never abort the wake loop.
  # DIVE-4430 — THE WEEK'S METER, READ ONCE PER TICK, BEFORE ANYTHING SPENDS IT.
  #
  # Read here rather than inside the per-seat loop for the reason the grader pool
  # reads it once per grader tick: `usage --json` walks every seat's transcripts,
  # so a per-seat read would be O(seats^2) transcript scans on a 15-seat fleet and
  # each seat would pace against a different snapshot of the same window.
  #
  # A FAILED READ IS EMPTY, and empty is a real state that `_pace_band` treats as
  # a blind meter — it must never silently become "0% used", which is the exact
  # fail-open 2026-09-09 measured across 43% of the fleet.
  #
  # Deliberately AFTER require_root and BEFORE the materializer: the recurring
  # beats it fires are the first thing a paced week gives up, so the band has to
  # exist before they are considered.
  local _HB_PACE_USAGE="" _HB_PACE_CMD="${_PACE_USAGE_CMD:-sudo -n 5dive usage --json}"
  # `_pace_band` is bundled with this file (build.sh) and its absence can only
  # mean a packaging defect or a unit harness that hand-picked its sources. Say
  # WHICH -- an unnamed missing function is the mystery this codebase keeps
  # paying for -- and fall through to the read anyway: an empty snapshot is the
  # already-tested blind path, so the floor degrades to its safe side rather
  # than to no floor at all.
  declare -F _pace_band >/dev/null 2>&1 || _hb_log "[pace] PACKAGING DEFECT: _pace_band is not defined in this process — src/task/grader_pool.sh is missing from the bundle manifest (build.sh) or from this harness's source list. The pacing floor cannot grade anything; every account reads BLIND (DIVE-4430)."
  # Through the TTL cache, not a raw collect: the tick fires every minute and a
  # `usage --json` is a ~4.4s walk of every seat's transcripts. See the cache
  # note in src/task/grader_pool.sh for why a five-minute-old reading of a SEVEN-DAY
  # percentage cannot change a band.
  if declare -F _pace_usage_snapshot >/dev/null 2>&1; then
    _HB_PACE_USAGE=$(_pace_usage_snapshot 2>/dev/null || printf '')
  else
    _HB_PACE_USAGE=$($_HB_PACE_CMD 2>/dev/null || printf '')
  fi
  [[ -n "$_HB_PACE_USAGE" ]] || _hb_log "[pace] the account meter could not be read this tick (${_HB_PACE_CMD}) — every account is treated as BLIND, policy=${_PACE_BLIND:-open} (a blind meter is never read as 0% used)"
  _hb_materialize_recurring "$now" || _hb_log "[materializer] pass errored (non-fatal)"
  # DIVE-1490: receipt-backed reminder first, so an old gate whose initial send
  # failed gets a button-bearing + group-fallback attempt before the legacy 72h
  # text backlog can stamp it. Isolated so notification transport never aborts
  # the worker wake loop.
  _hb_gate_renag_sweep || _hb_log "[gate-renag] pass errored (non-fatal)"
  # DIVE-891: gate TTL + wake sweep, same isolation contract as the materializer
  # — runs before the wake loop so a just-unparked/just-unblocked todo is
  # eligible for pickup this same tick. The renag's confirmed gate_pinged_at
  # stamp also preserves pass 3's existing seven-day throttle (no duplicate).
  _hb_gate_ttl_sweep || _hb_log "[gate-ttl] pass errored (non-fatal)"
  # DIVE-4916: kick the reflex gate-answer shadow. Returns at once (the sweep
  # runs detached) and is a no-op unless the box set reflex-model and has the
  # key. It never writes a gate: see src/lib/reflex.sh.
  reflex_shadow_kick 2>/dev/null || true
  # DIVE-1858 Stage 2: live auto-sleep pass. Stops cold + idle + no-open-work
  # agents after the idle threshold. Isolated like every other sweep — a failure
  # here must NEVER abort the wake loop (the heartbeat-never-woke bug class). No-op
  # unless at least one agent is opt-in wake_mode=cold.
  # DIVE-4214: drain a2a messages spooled while the seat was mid-attempt. BEFORE
  # the autosleep pass, so a seat with mail waiting is not stopped with it still
  # spooled. Same isolation contract — a failure here must never abort the wake
  # loop.
  # DIVE-9000: 5dive's answers to this box's keyless bug reports, pulled once a
  # day and handed to the lead agent (src/cmd_bug.sh, _bug_replies_sweep).
  _bug_replies_sweep "$now" || _hb_log "[bug-replies] pass errored (non-fatal)"
  _hb_a2a_queue_sweep || _hb_log "[a2a-queue] pass errored (non-fatal)"
  _hb_autosleep_sweep "$now" || _hb_log "[autosleep] pass errored (non-fatal)"
  # DIVE-9565: Auto seats idle with no claimed row go back to their set model.
  _hb_model_restore_sweep || _hb_log "[model-restore] pass errored (non-fatal)"
  _hb_stuck_login_sweep "$now" "$reg" || _hb_log "[stuck-login] pass errored (non-fatal)"
  # DIVE-3173: fire any restart `self-update` deferred because the agent was
  # holding an in_progress row. This tick is where the TASK BOUNDARY is observed
  # — the sweep re-asks the board the question self-update asked and bounces the
  # moment the answer flips to idle. Runs AFTER the autosleep pass so an agent
  # that just went to sleep is seen as stopped (nothing to bounce, marker
  # cleared) instead of being restarted awake. Same isolation contract as every
  # other sweep: a failure here must NEVER abort the wake loop.
  # DIVE-5960: each owed seat's stray shell is reaped BEFORE the sweep reads busy.
  _hb_pending_restart_reap || true
  _pending_restart_sweep || _hb_log "[pending-restart] pass errored (non-fatal)"
  # `${...:-0}` on every counter, and it is not defensive noise: ~10 harnesses
  # drive this tick with only src/cmd_heartbeat.sh sourced, so the counters (which
  # live with the sweep in src/cmd_selfupdate.sh) are UNSET there — and an unset
  # read under `set -u` is fatal, which would abort the whole wake loop rather
  # than skip a log line. Exactly the heartbeat-never-woke bug class this pass is
  # isolated against, entering through the isolation's own summary.
  _hb_pending_restart_summary
  # DIVE-2102: renew capability rows from the installed sudoers files. Without
  # this the 7d TTL expires every row and the registry converges on permanently
  # empty. Isolated like every other sweep — and note the failure direction is
  # already safe: if this never runs, rows go stale and stale reads as ABSENT,
  # which is today's behaviour. It can lose confirmations, never invent them.
  _hb_capability_reverify_sweep || _hb_log "[capability-reverify] pass errored (non-fatal)"
  # DIVE-1355: the belt-and-suspenders half of the self-dispatch fix. Auto-recover
  # any task still stuck 'blocked' whose every blocking edge is a done/cancelled
  # task (repairs pre-existing rot like OSS-27 + any live cascade miss), and
  # SURFACE (never auto-unblock) tasks blocked with no live reason at all. Runs
  # before the wake loop so a just-recovered todo is eligible this same tick. Same
  # isolation contract — a failure here must never abort the wake loop.
  _hb_blocked_sweep || _hb_log "[blocked-sweep] pass errored (non-fatal)"
  # DIVE-5191: hand un-started todo rows from an overloaded pool seat to an idle
  # sibling with quota. AFTER the blocked sweep (a row it just freed counts) and
  # BEFORE the wake loop (a moved row is picked up this same tick). Off until a
  # pool is declared. Same isolation contract as every other sweep.
  _hb_rebalance_sweep "$now" "$_HB_PACE_USAGE" || _hb_log "[rebalance] pass errored (non-fatal)"
  # DIVE-1140: flag open gates whose fix already merged so the overnight recap
  # stops surfacing ghost gates. Flag-only, never auto-closes. Same isolation.
  _hb_gate_shipped_sweep || _hb_log "[gate-shipped] pass errored (non-fatal)"
  # DIVE-4701: poll the bound pull request of every row in graded->merge and
  # RECORD a landing the maintainer already made on the forge — retiring the
  # hold, exiting the merging stage and handing the row to the seat whose close
  # is ungated. Records only; it never closes a row (DIVE-4520). Runs next to
  # gate-shipped because it is the same shape one stage over: an outside event
  # the board cannot see until somebody looks. Same isolation contract as every
  # other sweep — a failure here must never abort the wake loop, and its failure
  # direction is already the safe one: it can miss a landing, never invent one.
  # DIVE-7120: MERGE what needs no judgement before polling for landings — a
  # graded row whose pull request is green and clean at the graded sha merges
  # here with no seat turn, and a conflict or a red required check goes back to
  # the maker. The pass is the devteam plugin's (_merge_tick_sweep); without it
  # this is a no-op. Same isolation contract as every other sweep.
  _hb_merge_tick_sweep || _hb_log "[merge-tick] pass errored (non-fatal)"
  _hb_forge_merge_sweep || _hb_log "[forge-merge] pass errored (non-fatal)"
  # CNCL-12: rot-triage stale tier-2 gates via a council convene (re-brief only,
  # NEVER clears). Default OFF (COUNCIL_ROT_TRIAGE=on) — a live convene injects into
  # seat sessions, so it stays gated on an explicit opt-in until main's CNCL-7 window.
  # Same isolation contract — a failure here must never abort the wake loop.
  _hb_council_rot_sweep || _hb_log "[council-rot] pass errored (non-fatal)"
  # DIVE-9510: settle finished fire-and-forget loops BEFORE the stall sweep
  # counts running_loops and the ceiling sweep re-reads their spend.
  _hb_loop_finalize_sweep || _hb_log "[loop-finalize] pass errored (non-fatal)"
  # DIVE-1416: fleet-stall self-heal gaps #2/#3 — surface stale maker->verifier
  # deliveries, alarm on fleet-idle-while-actionable-work-is-open persisting past
  # its threshold, and a pinger-liveness canary for the DIVE-1434 dead-batch
  # class. Same isolation contract — a failure here must never abort the wake
  # loop, and must never itself go silent the way the incident it targets did.
  _hb_stall_sweep || _hb_log "[stall-sweep] pass errored (non-fatal)"
  # DIVE-4826 — after the sweeps have QUEUED their board facts, deliver at most one
  # batched notice per window. Ordered last on purpose: notices raised by this very
  # tick ride out in this flush instead of waiting a full window.
  _hb_ops_digest_flush || _hb_log "[ops-digest] flush errored (non-fatal)"
  # DIVE-4833: resolve approval offers whose deadline has passed. Without this the
  # deadline would only be noticed by someone TRYING to answer — the gate would sit
  # unanswerable and unresolved, and the agent waiting on it would wait forever,
  # which is a worse shape than the never-expiring button this row set out to fix.
  # Same isolation contract as every other sweep.
  _hb_gate_expire_sweep || _hb_log "[gate-expire] pass errored (non-fatal)"
  # DIVE-972: enforce per-loop token ceilings for async (non --wait) loops. Same
  # isolation contract — a failure here must never abort the wake loop.
  _hb_loop_ceiling_sweep || _hb_log "[loop-ceiling] pass errored (non-fatal)"
  # DIVE-3628: async transcript -> memory-atom consolidation, one bounded pass
  # per seat per cadence. Runs LAST — it is the only sweep that spends model
  # tokens, so nothing that keeps the fleet moving may ever queue behind it.
  # Same isolation contract as every other sweep.
  _hb_memory_consolidate_sweep "$now" || _hb_log "[memory-consolidate] pass errored (non-fatal)"
  # DIVE-11003: refresh every corrections sheet from the atoms the pass above
  # just wrote. No model, cadence-gated. Same isolation contract.
  _hb_memory_sheet_sweep "$now" || _hb_log "[memory-sheet] pass errored (non-fatal)"
  # DIVE-3711: the atom count leads, because it is the only number here that can
  # be zero when the pipeline is dead. Every other field is an attempt count.
  # DIVE-4284: ROUTED/OVER join the guard so an index event alone still logs —
  # a seat with nothing to distil can still be the seat whose index is truncated.
  (( ${_HB_CONS_RAN:-0} || ${_HB_CONS_FAILED:-0} || ${_HB_CONS_NOSTORE:-0} || ${_HB_CONS_DFAIL:-0} || ${_HB_CONS_IDLE:-0} || ${_HB_CONS_ROUTED:-0} || ${_HB_CONS_OVER:-0} )) \
    && _hb_log "[memory-consolidate] ${_HB_CONS_ATOMS:-0} atom(s) from ${_HB_CONS_RAN:-0} seat(s), ${_HB_CONS_DFAIL:-0} distiller-failed (${_HB_CONS_UNAUTH:-0} API-refused, ${_HB_CONS_NOTX:-0} NOT TRANSACTING), ${_HB_CONS_FAILED:-0} could not run, ${_HB_CONS_NOSTORE:-0} no store, ${_HB_CONS_IDLE:-0} nothing to distil, ${_HB_CONS_SKIPPED:-0} not due; index: ${_HB_CONS_ROUTED:-0} re-routed under limit, ${_HB_CONS_OVER:-0} STILL OVER" || true
  # DIVE-9741: snapshot every store's local history (no model). Same isolation
  # contract as every other sweep.
  _hb_memory_history_sweep "$now" || _hb_log "[memory-history] pass errored (non-fatal)"
  (( ${_HB_MEMHIST_COMMITS:-0} || ${_HB_MEMHIST_FAILED:-0} )) \
    && _hb_log "[memory-history] ${_HB_MEMHIST_COMMITS:-0} store(s) snapshotted across ${_HB_MEMHIST_RAN:-0} run(s), ${_HB_MEMHIST_FAILED:-0} could not run" || true
  # DIVE-3343: there is NO per-TASK budget sweep here any more, and its absence
  # is deliberate — see the block above _hb_loop_ceiling_sweep's neighbours in
  # this file for why the figure it enforced could not be attributed to a row.
  # DIVE-1019: per-agent token budget guardrails — alert the owner at the soft
  # cap and (only if hard-stop is opted in) turn an agent off at the ceiling, and
  # refresh the state cache `watch` reads. Same isolation contract as above.
  _hb_budget_sweep || _hb_log "[budget] pass errored (non-fatal)"
  # DIVE-9778: limit alerts — one self-editing heads-up per subscription when
  # its team starts waiting, runs out and is back. Opt-in per subscription.
  _hb_limit_alerts_sweep || _hb_log "[limit-alerts] pass errored (non-fatal)"
  # DIVE-4430: the PER-ROW cap, fed the tick's one usage snapshot. Same isolation
  # contract as every other sweep — it must never abort the wake loop.
  _hb_task_budget_sweep "$_HB_PACE_USAGE" || _hb_log "[task-budget] pass errored (non-fatal)"
  # DIVE-1434: transport-liveness canary — alarm if any paired claude agent's
  # Telegram poller died (stale beacon => gate-ping taps won't land). Same
  # isolation contract — a failure here must never abort the wake loop.
  _hb_poller_liveness_sweep || _hb_log "[poller-liveness] pass errored (non-fatal)"
  # An agent's unanswered question reaches a person when its seat has no channel
  # (sharpened by reflex where the owner opted in). Same isolation contract.
  _hb_stuck_question_sweep || _hb_log "[stuck-question] pass errored (non-fatal)"
  # DIVE-1737: async self-heal materialize — pull a late objective-planner diff
  # (recorded 'awaiting_planner' when its loop timed out past the wait window) and
  # re-drive the existing `objective replan --diff` path. Same isolation contract
  # — a failure here must never abort the wake loop.
  _hb_objective_reconcile || _hb_log "[obj-reconcile] pass errored (non-fatal)"
  # Accounts already woken during THIS tick. The $reg snapshot is read once up
  # front, so a wake we do mid-loop isn't visible to later iterations via the
  # registry — this map carries that within-tick fact so two same-account agents
  # can't both wake on one tick.
  local name
  # Process oldest-waiting first (smallest lastRunAt). When two same-account
  # agents contend for the one wake slot, the one that has waited longest wins,
  # so neither can be starved by a fresher sibling repeatedly taking the slot.
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    checked=$((checked + 1))
    local everyMin lastRun fresh maxTaskMin
    everyMin=$(jq -r --arg n "$name" '.agents[$n].heartbeat.everyMin // '"$_HB_DEFAULT_EVERY" <<<"$reg")
    maxTaskMin=$(jq -r --arg n "$name" '.agents[$n].heartbeat.maxTaskMin // ""' <<<"$reg")
    lastRun=$(jq -r --arg n "$name"  '.agents[$n].heartbeat.lastRunAt // 0' <<<"$reg")
    fresh=$(jq -r --arg n "$name"    '(.agents[$n].heartbeat | if has("fresh") then .fresh else false end)' <<<"$reg")

    # Unwedge stuck in_progress first, every tick (NOT gated by everyMin): an
    # orphaned/stalled/runaway task must clear promptly regardless of the wake
    # throttle, or it blocks the agent's whole queue (the busy-guard below).
    local n_reclaimed n_cancelled
    read -r n_reclaimed n_cancelled < <(_hb_reclaim "$name" "$everyMin" "$maxTaskMin") || true
    reclaimed=$((reclaimed + ${n_reclaimed:-0})); reaped=$((reaped + ${n_cancelled:-0}))

    if (( now - lastRun < everyMin * 60 )); then
      # Wake-on-enqueue: don't make an urgent/high task wait out the full cadence.
      # If one landed in this agent's queue since its last wake, allow an early
      # wake this tick (still gated by busy/spread/idle below). created_at is UTC
      # text; strftime('%s') makes it an epoch comparable to lastRun.
      local hot
      # DIVE-979: only an ACTIONABLE (no open blocker) urgent/high task earns an
      # early wake — a hot task stuck behind a dep would just idle the tick.
      hot=$(db "SELECT COUNT(*) FROM tasks t
                WHERE t.assignee=$(sqlq "$name") AND t.status='todo' AND t.kind='standard'
                  AND t.priority IN ('urgent','high')
                  AND CAST(strftime('%s', t.created_at) AS INTEGER) > ${lastRun}
                  AND NOT EXISTS (
                    SELECT 1 FROM task_deps dd JOIN tasks b ON b.id = dd.blocked_by
                     WHERE dd.task_id = t.id AND b.status NOT IN ('done','cancelled'));" 2>/dev/null || echo 0)
      # DIVE-10982: a merge this seat owes that turned green since its last
      # wake is the other thing that must not wait out the cadence.
      local ready_merges=0
      [[ "${hot:-0}" != "0" ]] || ready_merges=$(_hb_merge_ready_count "$name" "$lastRun")
      if [[ -n "$(_hb_start_now_next "$name")" ]]; then
        _hb_log "[$name] early wake — a webhook task that starts at once is waiting (DIVE-12113)"
      elif [[ "${hot:-0}" != "0" ]]; then
        _hb_log "[$name] early wake — ${hot} urgent/high task(s) queued since last wake"
      elif [[ "${ready_merges:-0}" =~ ^[1-9][0-9]*$ ]]; then
        _hb_log "[$name] early wake — ${ready_merges} graded merge(s) this seat owes turned green since last wake (DIVE-10982)"
      else
        sk_notdue=$((sk_notdue + 1)); _hb_log "[$name] not due ($(( (lastRun + everyMin*60 - now + 59) / 60 ))m left)"; continue
      fi
    fi
    # DIVE-4298 -- above the busy-guard on purpose: a seat holding an in_progress
    # row `continue`s below and would never be swept, which is the exact shape
    # that left an orphaned browser tree alive for 1h20m on quinn.
    # DIVE-5960: skipped for a seat the pending-restart pass already swept this
    # tick — a second call would count two done ticks in one and halve the grace.
    [[ " ${_PR_BG_SWEPT:-} " == *" ${name} "* ]] || _hb_bg_shell_sweep "$name" || true

    # DIVE-4261 — A GRADE THIS SEAT CANNOT MERGE IS NOT WORK IN PROGRESS.
    # After `task verify` PASS the row stays status=in_progress with
    # assignee=<the grader>, and the merge is owed by a different seat (the
    # board paints it graded->merge:<owner>). Counted raw, every such row reads
    # as this seat being busy, so a grader holding one grade it has already
    # passed is busy-skipped on EVERY tick until some other seat presses the
    # button -- measured 2026-09-11 00:55-01:05Z, quinn logged
    # "busy -- 1 in_progress, skip" each tick while sitting at an empty prompt
    # with 4 graded->merge rows and nothing it could act on; ops the same hour.
    # That is the maker-side wedge DIVE-4206 fixed, arriving from the grader
    # side: there the reclaimer drops the stale claim, but a GRADER's claim is
    # not stale -- it is the record of who graded -- so it must not be
    # reclaimed, only discounted here.
    #
    # SCOPED TO OTHER SEATS' MERGES, exactly like the picker clause and the
    # reclaimer's merge_elsewhere column: when the owner IS this seat the merge
    # is its next move, the picker will hand the row back, and it is correctly
    # busy. The owner expression is the board's, character for character, so
    # the busy guard, the picker and the board cannot disagree about whose move
    # a row is.
    #
    # NO BACKTICKS AND NO DOUBLE QUOTES IN THIS COMMENT -- the whole statement
    # below is one double-quoted bash string (the trap already recorded on the
    # picker and reclaimer queries).
    local inprog
    inprog=$(db "SELECT COUNT(*) FROM tasks
                  WHERE assignee=$(sqlq "$name") AND status='in_progress'
                    AND NOT ( (${_TASKS_TFV_SQL})
                              AND $(_tasks_merge_owner_sql) <> $(sqlq "$name") );" 2>/dev/null || echo 0)
    # DIVE-4642 — BUSY MUST NOT BE INFERRED FROM `in_progress` ALONE. That
    # inference is the deadlock: the row keeps the seat "busy", and being "busy"
    # is what stops the seat ever being re-woken, so a seat whose goal never
    # submitted stays skipped forever while the board paints it healthy. Cross-
    # check the seat before believing the count — _hb_wedge_probe returns 0 only
    # when the seat's OWN native state says no turn is in flight AND its composer
    # holds unsent text. On a positive reading it has already marked the ledger
    # and cleared the draft, so we fall through to dispatch into a clean composer
    # on this same tick rather than `continue`.
    if [[ "${inprog:-0}" != "0" ]] && _hb_wedge_probe "$name"; then
      _hb_log "[$name] ALARM: WEDGED, not busy — ${inprog} in_progress but the seat reports idle with ${#_HB_COMPOSER_UNSENT} chars of unsent text in its composer ('${_HB_COMPOSER_UNSENT:0:60}'); draft cleared, seat marked unhealthy, dispatching this tick (DIVE-4642)"
    elif [[ "${inprog:-0}" != "0" ]]; then
      sk_busy=$((sk_busy + 1)); _hb_log "[$name] busy — $inprog in_progress, skip"
      # DIVE-4278: this tick just PROVED the seat is working. Say so on the
      # record, or `agent list` reports it as the most stalled seat on the box.
      with_registry_lock _hb_mark_seen "$name" "$now" "busy ${inprog} in_progress" >/dev/null 2>&1 || true
      continue
    fi

    # --- DIVE-3465 hard-cap dispatch hold --------------------------------------
    # THE STOP, and it is placed HERE deliberately: above the task pick, so a
    # held seat never claims a row at all. A row nudged into a capped seat is
    # claimed, produces nothing, and is reclaimed to `todo` — which is how
    # DIVE-3384 consumed 15+ sessions while still reading untouched. A row left
    # `todo` with a reason in the log is strictly better than that.
    #
    # The hold is armed further down (the rc==3 classifier) and released ONLY by
    # a live measurement. Three outcomes, all of them logged — including the one
    # that says nothing could be measured.
    local _cap_at=0
    _cap_at=$(_hb_spend_cap_at "$name" 2>/dev/null || echo 0)
    [[ "$_cap_at" =~ ^[0-9]+$ ]] || _cap_at=0
    if (( _cap_at > 0 )); then
      local _cap_acct _cap_held_m _lift_rc=0 _cap_probed=0
      _cap_acct=$(jq -r --arg n "$name" '.agents[$n].authProfile // ("@self:" + $n)' <<<"$reg")
      _cap_held_m=$(( (now - _cap_at) / 60 ))
      _hb_spend_cap_lifted "$name" "$_cap_acct" "$reg" || _lift_rc=$?
      case "$_lift_rc" in
        0)
          with_registry_lock _hb_clear_spend_cap "$name" >/dev/null 2>&1 || true
          _hb_log "[$name] spend-cap hold RELEASED after ${_cap_held_m}m — measured, not waited out: account '${_cap_acct}' is transacting or the wall is gone from the seat's screen; dispatching again (DIVE-3465)"
          ;;
        2)
          sk_capped=$((sk_capped + 1))
          _hb_log "[$name] spend-cap hold KEPT (${_cap_held_m}m) — quota state COULD-NOT-DETERMINE: seat pane unreadable and no transacting peer on '${_cap_acct}'. An unreadable probe is not headroom (DIVE-3465)"
          continue
          ;;
        *)
          # Still capped. Probe on the interval — the interval says when to LOOK,
          # the pane read above says when the hold ENDS. The probe restarts the
          # seat (fresh:true → no context lost) so the stale dialog cannot outlive
          # the cap that raised it; it dispatches nothing.
          _cap_probed=$(_hb_spend_cap_probed "$name" 2>/dev/null || echo 0)
          [[ "$_cap_probed" =~ ^[0-9]+$ ]] || _cap_probed=0
          if (( now - _cap_probed >= _HB_SPEND_CAP_PROBE_MIN * 60 )); then
            with_registry_lock _hb_mark_spend_cap_probe "$name" "$now" >/dev/null 2>&1 || true
            if systemctl restart "5dive-agent@${name}.service" 2>/dev/null; then
              _hb_log "[$name] spend-cap hold (${_cap_held_m}m) — release PROBE fired (restart, no row dispatched); next tick re-reads the seat's screen (DIVE-3465)"
            else
              _hb_log "[$name] spend-cap hold (${_cap_held_m}m) — release probe restart FAILED (systemctl); hold stands, retry next window (DIVE-3465)"
            fi
          else
            _hb_log "[$name] spend-cap hold (${_cap_held_m}m) — account '${_cap_acct}' still refusing; next probe in $(( (_cap_probed + _HB_SPEND_CAP_PROBE_MIN * 60 - now + 59) / 60 ))m, no row dispatched (DIVE-3465)"
          fi
          sk_capped=$((sk_capped + 1))
          continue
          ;;
      esac
    fi

    # --- DIVE-7118 account-refusal hold -----------------------------------------
    # The seat's own last turn was refused by its AI account (no credit, a bad
    # key) since it last started. A row handed to it now is claimed and answered
    # with the same refusal: the live QA box dispatched /goal into exactly that.
    # It needs a person to fix the account, not a retry, so nothing is dispatched
    # until the seat restarts (a new key does that) or a turn gets through.
    # A `failing` seat (a run of stopped turns, witty-palm) is NOT held: its
    # login may come back by itself and the next wake is how that is seen. The
    # stuck-login sweep tells the owner instead.
    local _refusal=""
    if declare -F seat_turn_trouble >/dev/null 2>&1 \
       && _refusal=$(seat_turn_trouble "$name" "$(seat_started_epoch "$name")") \
       && [[ "${_refusal%%$'\t'*}" == refused || "${_refusal%%$'\t'*}" == cannot-send ]]; then
      # DIVE-7373: a cannot-send seat (Hermes without its provider's package)
      # drops every message the same way, until the package is installed.
      _refusal="${_refusal#*$'\t'}"
      sk_capped=$((sk_capped + 1))
      _hb_log "[$name] not dispatched — its last turn was refused by its AI account ('${_refusal:0:80}'); a row would be claimed and get the same refusal. Fix the account (credit or a new key, which restarts the seat) and dispatch resumes (DIVE-7118)"
      continue
    fi

    # Wake the agent against ONE concrete todo — the /goal condition needs a
    # concrete DIVE-N to evaluate reliably — but consider the queue IN ORDER
    # until one is actually runnable.
    #
    # DIVE-2716: the tier guard below is a per-TASK verdict, and it used to be
    # spent as a per-AGENT one. With a single pick, a held head meant `continue`
    # on the whole agent; selection is deterministic, so the identical row was
    # re-picked and re-held every tick and the runnable rows behind it were
    # unreachable FOREVER (measured 2026-08-04: 5 held rows head-of-line blocking
    # 122, fleet idle 2h35m, main's queue stuck 5 days). The guard's own comment
    # bounded the wrong axis — "a hold skips ONE agent's wake this tick" is true
    # per tick and says nothing about a tick that repeats with identical input.
    # Stepping past the held row keeps the guard's whole safety property (a held
    # task is still never auto-run, and still names itself in the log) and lets
    # everything behind it flow.
    local task_id="" task_ident="" _cand _cand_n=0 _picked=0
    # DIVE-8324: holds counted PER GUARD, so the summary below names the guard
    # that held and counts it once, in its own counter (tier -> sk_held, pace ->
    # sk_pace). The seat-level spend cap holds before this loop, in sk_capped.
    local _h_tier=0 _h_unmeas=0 _h_pace=0
    # DIVE-8512: the wake line reads the picked row's pace verdict; reset per
    # seat so it can never carry the previous seat's.
    local _pace_verdict="" _pace_rc=0
    while IFS= read -r _cand; do
      [[ -n "$_cand" ]] || continue
      _cand_n=$((_cand_n + 1))
      task_id="$_cand"
      # The /goal + every log below must name the task by its DISPLAY ident, not
      # the raw row id — they diverge once a non-default project exists (DIVE-484).
      task_ident=$(_hb_ident "$task_id")

      # --- DIVE-4430 pacing floor ------------------------------------------------
      # Past the soft floor this seat's account dispatches high|urgent only; past
      # the hard floor, urgent only. Asked PER CANDIDATE, not per seat, and that
      # is the whole point: a `continue` here steps to the next candidate in the
      # same priority order, so an account at 70% still reaches the urgent row
      # sitting behind two medium ones. Skipping the SEAT would have made the
      # floor a head-of-line block — DIVE-2716's lesson, paid for once already by
      # the tier guard (5 held rows blocking 122 runnable ones).
      #
      # `_pace_band` is dual-channel like `_grader_window_ok`: verdict on stdout,
      # DECISION in the exit status. The `|| _pace_rc=$?` is load-bearing — a bare
      # assignment aborts the whole tick under the bundle's `set -euo pipefail`
      # the first time an account is anything but open (DIVE-4380).
      local _pace_acct _pace_verdict _pace_rc=0 _pace_prio
      _pace_acct=$(jq -r --arg n "$name" '.agents[$n].authProfile // ("@self:" + $n)' <<<"$reg" 2>/dev/null) || _pace_acct=""
      if declare -F _pace_band >/dev/null 2>&1; then
        _pace_verdict=$(printf '%s' "$_HB_PACE_USAGE" | _pace_band "$_pace_acct" "$now") || _pace_rc=$?
      else
        _pace_verdict="the pacing floor is not loaded in this process (see the PACKAGING DEFECT line above)"; _pace_rc=0
      fi
      if (( _pace_rc != 0 )); then
        # An unreadable priority is NOT a free pass: `_pace_admits` folds an
        # empty priority into the lowest band, so a row we could not grade is
        # held rather than waved through.
        _pace_prio=$(db "SELECT COALESCE(NULLIF(priority,''),'medium') FROM tasks WHERE id=${task_id};" 2>/dev/null || echo "")
        if ! _pace_admits "$_pace_rc" "$_pace_prio" standard; then
          sk_pace=$((sk_pace + 1)); _h_pace=$(( ${_h_pace:-0} + 1 ))
          _hb_log "[$name] ${task_ident} (${_pace_prio:-<priority unreadable>}) HELD by the pacing floor — $(_pace_band_name "$_pace_rc") band: ${_pace_verdict}. Considering the next candidate; exits: 5dive task escalate ${task_id} to push this row through, or raise the floor that caused this band — 5dive config pace-week=<soft>/<hard> for the week, pace-5h=<pct> for the 5-hour session window (an env FIVE_PACE_7D_SOFT/FIVE_PACE_7D_HARD/FIVE_PACE_5H on the tick wins over both) (DIVE-4430, DIVE-4631, DIVE-4890)"
          continue
        fi
      fi
      # --- end DIVE-4430 pacing floor --------------------------------------------

    # --- DIVE-1065 tier guard --------------------------------------------------
    # Refuse to AUTO-DRIVE a higher-tier agent from a lower-tier creator's task.
    # A standard/sandboxed agent can enqueue work onto an admin agent; without
    # this, the heartbeat would auto-run it (privilege-escalation-by-queue). If
    # the task's creator is strictly LOWER-privileged than its assignee, HOLD the
    # task (don't auto-wake) — a human or the assignee can still run it manually.
    #
    # DIVE-2213 — this used to read the two tiers with `jq ... 2>/dev/null` and
    # rank an empty result 0, then skip itself whenever either rank was 0. That
    # made a lookup that NEVER HAPPENED indistinguishable from a creator who
    # legitimately has no tier, and the tie went to running the work: an
    # unmeasured tier DISABLED the guard. Same collapse as DIVE-2210's envelope,
    # one class worse because this is a decision, not a display.
    #
    # The ticket framed the fix as a binary — hold everything unmeasured (fail
    # closed, may stall the fleet) or wake with a loud log (fail open, no longer
    # silent). It is a FALSE binary, and rank-0 is what disguised it. Two
    # populations were sharing that bucket and they want OPPOSITE policies:
    #
    #   MEASURED, no tier  — the creator is not a registered agent: a human, or
    #     an external filer. This is the majority of the board. Falling through
    #     is not a failure mode, it is DIVE-1065's intent. Holding here would
    #     stall every human-filed task fleet-wide, which is the cost the ticket
    #     was (correctly) afraid of.
    #   NOT MEASURED       — registry absent/unreadable/unparsable, jq errored,
    #     or the agent IS registered and its isolation is missing/malformed. We
    #     have no basis to rank either side, so ranking them 0 asserts something
    #     we do not know. HOLD.
    #
    # Holding only the second is cheap: a healthy registry never produces it, so
    # this cannot stall the fleet in steady state, and each cause names itself in
    # the log so a hold is repairable rather than mysterious. agent_tier() +
    # tier_unmeasured() (src/lib/registry.sh) draw exactly that line — note they
    # are NOT envelope_tier(), which folds both populations into
    # `unknown:unregistered` because a wire format has no decision to make.
    #
    # Isolation, restated correctly (DIVE-2716). This block used to claim "a hold
    # skips ONE agent's wake this tick and never aborts the tick". Both halves
    # are true PER TICK and the conclusion still did not hold: the tick repeats
    # with identical input, so a per-tick skip of a deterministically re-picked
    # row is a PERMANENT skip of that agent. The hold is now what it always said
    # it was — scoped to the TASK: the held row is not auto-run, the next
    # candidate in the same priority order is considered, and a self-assigned
    # task or an equal/higher-tier creator is unaffected.
    local _cby _ctier _atier
    _cby=$(db "SELECT COALESCE(created_by,'') FROM tasks WHERE id=${task_id};" 2>/dev/null || echo "")
    if [[ -n "$_cby" && "$_cby" != "$name" ]]; then
      _ctier=$(agent_tier "$_cby"); _atier=$(agent_tier "$name")
      if tier_unmeasured "$_ctier" || tier_unmeasured "$_atier"; then
        _hb_log "[$name] task ${task_ident} tier NOT MEASURED (creator ${_cby}=${_ctier}, assignee ${name}=${_atier}) — holding, not auto-running (DIVE-2213); considering the next candidate"
        _h_unmeas=$(( ${_h_unmeas:-0} + 1 ))
        continue
      fi
      # Only measured values reach the ranking. `unknown:unregistered` ranks 0
      # via the catch-all, which is the human/external fall-through above.
      #
      # DIVE-3506 — NARROWED from "any rank gap" to "the creator is SANDBOXED".
      # The old predicate was `_cr < _ar`, which holds standard->admin as well as
      # sandboxed->admin. Measured 2026-08-16: the fleet is 12 admin + 5 standard
      # and **zero sandboxed**, so in practice the guard fired on exactly one
      # shape — a standard-tier VERIFIER filing a follow-up onto an admin-tier
      # MAKER — which is the maker/verifier loop working, not an escalation. Cost
      # of that misfire, measured: dev2 held 5 runnable `high` todos every 5
      # minutes for SIX DAYS (2026-08-10T22:40Z onward, 7865 log lines), reading
      # active/enabled/quota-ok the whole time, and dev3 the same on 1-2 rows.
      #
      # What DIVE-1065 was actually built to stop is privilege-escalation-by-
      # queue: an agent that is CONFINED enqueueing work onto an unconfined one
      # so the heartbeat runs it for them. That is the sandboxed tier and only
      # the sandboxed tier — `standard` is where our verifiers live and they are
      # not an untrusted population. Narrowing to `sandboxed` keeps the whole
      # protection against the case the ticket describes and removes the case it
      # never meant to describe.
      #
      # NOTE this is deliberately still a TIER test and not an org-chart test:
      # `agent_tier` reads the registry's `isolation`, so re-parenting an agent
      # does not move this line, and it must not — confinement is the property
      # being reasoned about, not seniority.
      #
      # (lodar's call, 2026-08-16: "i think we should strip this rule completely
      # - it ruins our backlog queue", then "agreed on sandboxed tier logic" when
      # shown that sandboxed->admin is a real vector with no live instances.)
      local _cr _ar
      _cr=$(_hb_tier_rank "$_ctier"); _ar=$(_hb_tier_rank "$_atier")
      if [[ "$_ctier" == "sandboxed" ]] && (( _cr > 0 && _ar > 0 && _cr < _ar )); then
        _hb_log "[$name] task ${task_ident} created by SANDBOXED ${_cby}(${_ctier}) < assignee(${_atier}) — holding, not auto-running (DIVE-1065/3504); considering the next candidate. Exits: reassign to a sandboxed-or-lower seat (5dive task assign), drive it once by hand (5dive heartbeat wake-task ${name} ${task_id} ${task_ident}), or re-file it from an unconfined seat."
        _h_tier=$(( ${_h_tier:-0} + 1 ))
        continue
      fi
    fi
    # --- end DIVE-1065 tier guard ----------------------------------------------
    # (Sentinel for tests/heartbeat_tier_guard_unmeasured_unit.sh, which extracts
    # the block above VERBATIM and evals it: everything below closes the candidate
    # loop and must stay outside that extraction.)

      _picked=1; break
    done < <(_hb_pick_tasks "$name" "$_HB_PICK_SCAN" "$lastRun")
    # DIVE-8324: tier-held counts the TIER guard's holds only. A pace hold is
    # already in sk_pace; adding it here too counted it twice and blamed it on
    # the wrong guard.
    sk_held=$((sk_held + _h_tier + _h_unmeas))
    if (( _picked == 0 )); then
      task_id=""; task_ident=""
      if (( _cand_n == 0 )); then
        sk_nowork=$((sk_nowork + 1)); _hb_log "[$name] no todo — stay idle"
        # DIVE-10752: no board work is not an idle pane. When this tick's a2a
        # sweep could not deliver to the seat because it never read idle, the
        # honest label is the pane's, so a sender reading `agent list` sees
        # `mid-turn` beside `N spooled`, not `idle (no work)`. One stamp call
        # either way: the label is the only thing that differs.
        local _nw_label="idle (no work)"
        [[ "${_HB_A2A_BUSY_SEATS:- }" == *" ${name} "* ]] && _nw_label="mid-turn"
        # DIVE-4278: a decision, and a WEAKER one than the two above — it says
        # the tick had nothing to dispatch, NOT that anyone saw this seat work.
        # Recorded (and labelled `idle` so the row and the legend say so) because
        # ageing a seat the heartbeat deliberately left alone is what produced
        # "4 of 4 OVERDUE, 0 stalled". Proof of life for an idle seat is
        # `5dive liveness`, and the legend points there.
        with_registry_lock _hb_mark_seen "$name" "$now" "$_nw_label" >/dev/null 2>&1 || true
        continue
      fi
      # Every candidate we looked at was held. Not silent, and it names the cap:
      # if _cand_n hit _HB_PICK_SCAN there may be runnable rows we never reached,
      # which is a different (and much louder) situation than "the queue is held".
      #
      # DIVE-3501: every exit named must be a real verb (the hold-remedy test
      # checks each against --help at runtime). DIVE-8324: the line names ONLY
      # the guards that held, each with its own exits — a pace hold used to be
      # reported as a tier hold with the tier guard's `task assign` advice, which
      # cannot lift a pacing floor. _hb_held_line keeps every exit on a printf
      # line so that verb scan still sees it.
      local _hl_mode=all
      (( _cand_n >= _HB_PICK_SCAN )) && _hl_mode=scancap
      _hb_log "$(_hb_held_line "$name" "$_hl_mode" "$_cand_n" "$_h_tier" "$_h_unmeas" "$_h_pace")"
      # DIVE-8324: a deliberate hold is a tick DECISION about this seat, like the
      # no-todo branch above (DIVE-4278). Without the stamp a seat the pacing
      # floor holds on purpose ages into OVERDUE and invites a restart.
      with_registry_lock _hb_mark_seen "$name" "$now" "$(_hb_held_why "$_h_tier" "$_h_unmeas" "$_h_pace")" >/dev/null 2>&1 || true
      continue
    fi
    if (( _cand_n > 1 )); then
      _hb_log "$(_hb_held_line "$name" partial "$_cand_n" "$_h_tier" "$_h_unmeas" "$_h_pace" "$task_ident")"
    fi

    # --- Same-account spread ---------------------------------------------------
    # Never start two agents that share an Anthropic account close together: a
    # simultaneous session start bursts the shared account and trips a 429. The
    # account's most-recent wake is derived from existing lastRunAt values (plus
    # any wake done earlier this tick) — no extra state. Require an even slice of
    # the cadence between same-account wakes: gap = everyMin / agents-on-account
    # (2 agents @ 60m -> 30m apart, 3 -> 20m), and it self-heals as agents join.
    # Single-agent accounts are never deferred. A deferred agent is left due and
    # retried next tick, sliding later until it clears the gap, so the phases
    # converge to even spacing on their own. Agents with no authProfile get a
    # per-name sentinel account, so they never contend with anyone.
    local acct acct_count
    acct=$(jq -r --arg n "$name" '.agents[$n].authProfile // ("@self:" + $n)' <<<"$reg")
    acct_count=$(jq -r --arg a "$acct" '
      [.agents | to_entries[]
       | select(.value.heartbeat.enabled == true)
       | (.value.authProfile // ("@self:" + .key))
       | select(. == $a)] | length' <<<"$reg")
    # DIVE-12113: not for a webhook task that starts at once. With three agents on
    # one account and a 30-minute cadence the gap is ten minutes.
    if (( acct_count > 1 )) && [[ "$(_hb_start_now_next "$name")" != "$task_id" ]]; then
      local acct_last gap
      acct_last=$(jq -r --arg a "$acct" --arg n "$name" '
        [.agents | to_entries[]
         | select(.value.heartbeat.enabled == true)
         | select(.key != $n)
         | select((.value.authProfile // ("@self:" + .key)) == $a)
         | (.value.heartbeat.lastRunAt // 0)] | max // 0' <<<"$reg")
      # DIVE-4230: the in-tick bump used to make this gate wake at most ONE seat per
      # account per tick — with 11 seats on one account at a 5m cadence the gap is 27s
      # and a tick's own pass over the fleet takes longer than that, so every other due
      # seat was deferred on every tick and the fleet starved (measured 2026-09-10:
      # 'spread-deferred 6' on one tick, dev3 deferred 6 ticks in a row with 7 todo).
      # Spacing across ticks via lastRunAt is kept; same-tick wakes are allowed. The
      # 429 that this gate guarded against is already handled by the capacity parking.
      gap=$(( everyMin * 60 / acct_count ))
      if (( now - acct_last < gap )); then
        sk_spread=$((sk_spread + 1))
        _hb_log "[$name] spread-defer — account '$acct' (${acct_count} agents) last woke $(( now - acct_last ))s ago, need a ${gap}s gap; retry next tick"
        continue
      fi
    fi

    # No-clobber: never /clear + nudge an agent that's mid-turn, in a live
    # conversation (e.g. the orchestrator talking to a human), or blocked on a
    # prompt. The busy-guard above only catches an open *task*; this catches
    # working/interactive/blocked state with no task — a fresh nudge would /clear
    # it out from under the work or bury a pending permission prompt. Defer on a
    # confident "active" (rc 1) or "blocked" (rc 3); unknown (rc 2 — no signal)
    # falls through so the wake can still (re)start a stopped session.
    local idle_rc=0; _hb_agent_idle "$name" || idle_rc=$?
    if (( idle_rc == 3 )); then
      # DIVE-1666: CLASSIFY the open dialog. A genuine permission/plan prompt is
      # real in-flight work → defer, never interrupt (the else branch, unchanged).
      # But the Claude Code usage/spend-limit dialog is a dead-end that never
      # self-clears, so deferring it every tick froze whole sessions permanently
      # even after the 5h window rolled back to headroom (the 2026-07-21 stall).
      # Self-heal: restart to clear the stale dialog (fresh:true → no context
      # lost), throttled so a still-limited account isn't churn-restarted, and
      # only surface to the human when NO account headroom is provable (a real
      # capacity/billing call, not a stuck dialog).
      if _hb_usage_limit_frozen "$name"; then
        # DIVE-3465 — CLASSIFY the wall before choosing a response. Everything
        # below this point (press-continue, restart-to-test-the-window, the heal
        # throttle) is a RETRY, and retrying is only correct against the rolling
        # 5h/7d window. Against a monthly/weekly spend ceiling a restart cannot
        # help by construction, and each one buys another dispatched session that
        # produces nothing. So a spend cap arms the dispatch hold and stops here.
        local _pane="" _wcls="undetermined"
        _pane=$(_hb_pane_capture "$name") || _pane=""
        if [[ -n "$_pane" ]]; then _wcls=$(_hb_wall_class "$_pane") || _wcls="none"; fi
        if [[ "$_wcls" == "spend-cap" ]]; then
          local _cn; _cn=$(with_registry_lock _hb_mark_spend_cap "$name" "$now")
          sk_capped=$((sk_capped + 1))
          _hb_log "[$name] HARD SPEND CAP on account '${acct}' (observation #${_cn:-?}) — NOT retryable: no restart, no press-continue, and no row will be dispatched to this seat until a live reading says the account can spend again (DIVE-3465)"
          # Surface once per throttle window. This is a capacity/billing fact, so
          # it goes to the fleet coordinator, not to the paired chat.
          local sc_key="spend_cap_alert_${name}" sc_last sc_cut
          sc_last=$(db "SELECT value FROM task_prefs WHERE key='${sc_key}';" 2>/dev/null)
          sc_cut=$(date -u -d '6 hours ago' '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "")
          if [[ -z "$sc_last" || ( -n "$sc_cut" && "$sc_last" < "$sc_cut" ) ]]; then
            _hb_escalate "spend-cap" "${name}" "spend-cap" \
                "🔴 Spend cap, not a rate limit: agent '${name}' (account '${acct}') is refusing every request with a SPEND-limit wall, which does not reset on its own the way the 5-hour window does. The task engine has STOPPED handing rows to that seat and will re-check by measurement — nothing is queued behind a retry loop. Raising or resetting the ceiling is a billing call for lodar. (DIVE-3465)" || :
            db "INSERT INTO task_prefs (key,value) VALUES ('${sc_key}', datetime('now'))
                ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_at=datetime('now');" 2>/dev/null || true
          fi
          continue
        fi
        if [[ "$_wcls" != "rate-limit" ]]; then
          # EMIT THE NEGATIVE. The pane is a wall — the matcher above proved that
          # — but nothing in it discriminates the two states. That is a third
          # outcome, not a quiet vote for "retryable", so it is logged as such
          # before the retry path runs on it.
          _hb_log "[$name] WARN: parked on a wall dialog but its class is COULD-NOT-DETERMINE (read '${_wcls}') — neither a proven spend cap nor a proven rate limit; falling through to the DIVE-1666 retry path and saying so rather than silently assuming headroom (DIVE-3465)"
        fi
        local heal_last heal_gap headroom=1
        _hb_account_has_headroom "$name" "$acct" "$reg" && headroom=0
        # DIVE-1677: headroom is PROVEN (a healthy peer on the pooled account), so
        # there is no real limit to reset — prefer resuming the SAME session in
        # place over a hard restart. Dismiss the stale dialog + type "continue"
        # (conversation + context preserved), and only after _HB_USAGE_PRESS_MAX
        # consecutive presses fail to unstick it (re-checked next tick via
        # _hb_usage_limit_frozen) fall through to the v1 hard-restart path below.
        # No headroom → skip press-continue entirely: restart-once-to-test-the-5h-
        # window is the correct probe when the limit might be genuinely live.
        if (( headroom == 0 )); then
          local press_n; press_n=$(_hb_usage_press_count "$name")
          [[ "$press_n" =~ ^[0-9]+$ ]] || press_n=0
          if (( press_n < _HB_USAGE_PRESS_MAX )); then
            local pn; pn=$(with_registry_lock _hb_mark_usage_press "$name" "$now")
            if _hb_press_continue "$name"; then
              reclaimed=$((reclaimed + 1))
              _hb_log "[$name] usage-limit dialog frozen; account '$acct' has headroom → pressed continue to resume IN PLACE, session preserved (DIVE-1677 press #${pn}/${_HB_USAGE_PRESS_MAX})"
            else
              _hb_log "[$name] usage-limit dialog frozen; press-continue keystrokes FAILED to send (pane?) — retry/restart next tick (DIVE-1677 press #${pn})"
            fi
            sk_active=$((sk_active + 1))
            continue
          fi
          _hb_log "[$name] usage-limit dialog STILL frozen after ${press_n} press-continue attempt(s) with headroom → falling back to hard restart (DIVE-1677 → DIVE-1666)"
        fi
        heal_last=$(_hb_usage_heal_last "$name")
        [[ "$heal_last" =~ ^[0-9]+$ ]] || heal_last=0
        heal_gap=$(( (now - heal_last) / 60 ))
        if (( heal_last == 0 || heal_gap >= _HB_USAGE_HEAL_THROTTLE_MIN )); then
          local hn; hn=$(with_registry_lock _hb_mark_usage_heal "$name" "$now")
          if systemctl restart "5dive-agent@${name}.service" 2>/dev/null; then
            reclaimed=$((reclaimed + 1))
            if (( headroom == 0 )); then
              _hb_log "[$name] usage-limit dialog frozen; account '$acct' has headroom (healthy peer) → restarted to self-heal (DIVE-1666 heal #${hn:-?})"
            else
              _hb_log "[$name] WARN: usage-limit dialog frozen; NO healthy peer on '$acct' → restarted once to test the 5h window (DIVE-1666 heal #${hn:-?}); will surface if it re-freezes"
            fi
          else
            _hb_log "[$name] usage-limit dialog frozen — self-heal restart FAILED (systemctl); retry next window"
          fi
          continue
        fi
        # Throttled: we restarted within the window and it's frozen on the SAME
        # dialog again → the account is genuinely limited right now, not a stuck
        # dialog. When no peer proves headroom, that's a capacity/billing call →
        # surface loudly to the fleet coordinator (throttled), then defer.
        if (( headroom == 1 )); then
          local ua_key="usage_limit_alert_${name}" ua_last ua_cut
          ua_last=$(db "SELECT value FROM task_prefs WHERE key='${ua_key}';" 2>/dev/null)
          ua_cut=$(date -u -d '60 minutes ago' '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "")
          if [[ -z "$ua_last" || ( -n "$ua_cut" && "$ua_last" < "$ua_cut" ) ]]; then
            _hb_escalate "usage-limit" "${name}" "usage-limit" \
                "🟠 Capacity/billing check: agent '${name}' is frozen on the Claude Code usage-limit dialog and STILL frozen ${heal_gap}m after a self-heal restart, with no healthy peer on account '${acct}' to prove headroom — account '${acct}' appears genuinely rate/spend-limited right now (not a stuck dialog). If this is a plan/spend ceiling it's a human call for lodar. (DIVE-1666)" || :
            db "INSERT INTO task_prefs (key,value) VALUES ('${ua_key}', datetime('now'))
                ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_at=datetime('now');" 2>/dev/null || true
            _hb_log "[$name] usage-limit dialog frozen ${heal_gap}m post-restart, no headroom on '$acct' → surfaced capacity/billing to '${_HB_ESCALATE_TO:-nobody (undeliverable)}' (DIVE-1666/4554)"
          fi
        fi
        sk_active=$((sk_active + 1))
        _hb_log "[$name] WARN: usage-limit dialog frozen ${heal_gap}m after self-heal restart (throttle ${_HB_USAGE_HEAL_THROTTLE_MIN}m) — deferring this tick (DIVE-1666)"
        continue
      fi
      sk_active=$((sk_active + 1))
      _hb_log "[$name] WARN: blocked (${_HB_IDLE_REASON:-input needed}) — surfacing, defer nudge this tick (needs attention, not reclaim)"
      continue
    fi
    if (( idle_rc == 1 )); then
      # DIVE-1486: a confident "active" normally defers — but an attached-but-idle
      # session reads "active" forever (blinking cursor/spinner leaves the pane
      # byte-unstable, or the native signal lags) while ${task_ident} sits todo and
      # the supervisor calls the same agent idle-stranded. Reconcile via output
      # progress: fingerprint the pane; while it keeps CHANGING the agent is really
      # working and we keep deferring, but once it's unchanged for
      # _HB_ACTIVE_DEFER_ESCALATE consecutive deferred ticks (zero output) with a
      # dispatchable todo waiting, it's idle-stranded — stop deferring and fall
      # through to force the nudge instead of stalling forever.
      local defer_fp defer_n=0
      defer_fp=$(_hb_pane_fingerprint "$name")
      defer_n=$(with_registry_lock _hb_mark_active_defer "$name" "$defer_fp")
      if [[ "${defer_n:-0}" =~ ^[0-9]+$ ]] && (( defer_n >= _HB_ACTIVE_DEFER_ESCALATE )); then
        # DIVE-3503 — MAKE THE ESCALATION HONEST. The force-nudge below types a
        # line into the pane, which a runtime blocked on a child that never exits
        # cannot consume; the clear then wiped the counter, so the log read
        # `#1 → #2 → escalation → #1 → #2 → escalation` for eleven hours on dev2
        # and every episode looked HANDLED. 176 escalations all-time, and the
        # counter can never reach a number anyone would alarm on.
        #
        # So: remember the pane fingerprint we escalated ON. If we escalate again
        # with that SAME fingerprint, the seat has not completed a turn since —
        # the typed nudge is PROVEN useless on this seat, in this state, and
        # repeating it is the thing that hid the stall. Reach for a real lever
        # (reap the blocking child, by PID, src/lib/reap.sh) and say so loudly.
        # NOT a higher threshold: the counter was never too low, it was zeroed by
        # a remedy that did nothing.
        local prev_esc_fp
        prev_esc_fp=$(registry_read | jq -r --arg n "$name" '.agents[$n].heartbeat.activeDefer.escFp // ""' 2>/dev/null)
        if [[ -n "$defer_fp" && "$defer_fp" == "$prev_esc_fp" ]]; then
          local reaped=0
          if declare -F _reap_stale_shells >/dev/null 2>&1; then
            reaped=$(_reap_stale_shells "$name" --reason="active-defer escalation repeated on an unchanged pane" || echo 0)
          fi
          _hb_log "[$name] active-defer escalation REPEATED on an unchanged pane — the typed nudge did not land last time, so it will not land now (DIVE-3503). Reaped ${reaped:-0} stale agent shell(s) by PID; escalating."
          if [[ "${reaped:-0}" =~ ^[0-9]+$ ]] && (( reaped == 0 )); then
            # Nothing reapable and still not advancing: this is past what the
            # heartbeat can fix by itself. Surface it rather than resetting.
            _hb_escalate "active-defer" "${name}" "active-defer-stranded" \
                "🟠 Seat '${name}' has been stranded across ${defer_n} deferred heartbeat ticks with an UNCHANGED pane, through a repeat force-nudge, and has no reapable stale shell — the nudge is proven not to land and the seat cannot take ${task_ident}. Needs a look (DIVE-3503/DIVE-1486)." || :
          fi
        fi
        _hb_log "[$name] active-defer escalation — pane unchanged ${defer_n} ticks (>=${_HB_ACTIVE_DEFER_ESCALATE}) with ${task_ident} todo waiting → idle-stranded, force-nudging (DIVE-1486)"
        # Clear the COUNTER (the episode's nudge budget) but keep the fingerprint
        # we escalated on, so the next escalation can tell "same wedged pane" from
        # "a fresh episode". _hb_mark_active_defer rewrites .fp on every tick and
        # leaves .escFp alone; _hb_clear_active_defer drops both once the seat
        # actually wakes, which is the only event that proves the pane moved.
        with_registry_lock _hb_clear_active_defer "$name" >/dev/null 2>&1 || true
        with_registry_lock _hb_mark_escalation_fp "$name" "$defer_fp" >/dev/null 2>&1 || true
        # deliberately no `continue` — fall through to the wake below.
      else
        sk_active=$((sk_active + 1)); _hb_log "[$name] active (mid-turn/conversation) — defer nudge this tick (active-defer #${defer_n})"
        # DIVE-4278: mid-turn is the loudest proof of life the tick ever has.
        with_registry_lock _hb_mark_seen "$name" "$now" "mid-turn" >/dev/null 2>&1 || true
        continue
      fi
    fi

    # DIVE-4298 -- name the state the old code called "active (mid-turn)".
    if (( idle_rc == 0 )) && [[ -n "${_HB_IDLE_BG_SHELLS:-}" ]]; then
      _hb_log "[$name] idle with ${_HB_IDLE_BG_SHELLS} background shell(s) -- the turn is over, dispatching (DIVE-4298)"
    fi

    # Per-task fresh override (DIVE-138): a materialized recurring instance can
    # carry fresh=1 to force a clean /clear before its turn, regardless of the
    # agent-level heartbeat fresh setting. NULL/0 falls back to the agent default.
    # DIVE-4296: resolved by the shared helper, which is also what `wake-task`
    # calls — one definition, so a forced wake and a tick wake cannot disagree
    # about whether this seat gets its /clear. The agent-level value is passed in
    # from the $reg snapshot this loop already holds.
    local eff_fresh
    eff_fresh="$(_hb_effective_fresh "$name" "$task_id" "$fresh")"

    # DIVE-4724 — A /clear IS NOT FREE WHILE THE LAST TURN IS STILL LIVE.
    # `fresh` buys a clean context; it costs whatever the seat had not finished
    # writing down. DIVE-4298 decided (correctly) that an idle pane with live
    # background shells is dispatchable — the turn IS over — but it made the
    # dispatch carry the seat's ordinary /clear, and on a grading seat the
    # background shell IS the grade: quinn, 2026-09-20 17:33:56Z, "idle with 1
    # background shell(s) -- the turn is over, dispatching" and one line later a
    # fresh wake onto DIVE-4667, while the DIVE-4708 verdict it had stamped two
    # minutes earlier still owed its hand-back. The same shape at 17:25:49Z had
    # done it to DIVE-4664. Both rows then sat claimed and unreapable for seven
    # hours.
    #
    # So: DISPATCH, but WARM. Nothing here refuses the row or defers the tick —
    # a downgrade to warm is strictly weaker than a skip, keeps the queue
    # moving, and leaves intact the one thing a /clear destroys: the session
    # that still owes a hand-back, or is still reading its own background shell.
    # A seat with neither signal is unaffected and clears exactly as before.
    if [[ "$eff_fresh" == "true" ]]; then
      local _warm_why
      _hb_fresh_downgrade_decide "$name"
      _warm_why="${_HB_FRESH_DOWNGRADE_WHY:-}"
      if [[ -n "$_warm_why" ]]; then
        eff_fresh="false"
        _hb_log "[$name] fresh wake DOWNGRADED to warm for ${task_ident} — ${_warm_why}; a /clear here destroys work in flight (DIVE-4724)"
      elif [[ -n "${_HB_FRESH_DOWNGRADE_SUPPRESSED:-}" ]]; then
        _hb_log "[$name] fresh wake KEPT fresh for ${task_ident} although ${_HB_FRESH_DOWNGRADE_SUPPRESSED} — this seat was already held warm on its previous fresh wake, and a guard that never lets go is how a grading seat stops resetting (DIVE-4814)"
      fi
    fi

    # DIVE-1858 Stage 1: wake-budget guardrail. A cold-mode agent that has spent
    # today's wake cap is skipped this tick so a chatty trigger can't thrash it
    # into repeated cold-start wakes (cost-per-wake surfaced via `wake-mode`).
    # always_on / un-capped agents are never budgeted — pure additive gate, and
    # the $reg snapshot's counter is close enough at day granularity. NO sleep.
    if ! _hb_wake_budget_ok "$name" "$today" "$reg"; then
      sk_budget=$((sk_budget + 1))
      _hb_log "[$name] wake-budget spent for ${today} (cold-mode cap reached) — skip wake this tick"
      continue
    fi

    # DIVE-4055 — THE ACCOUNT SWITCH LIVES ON THIS SIDE OF THE FIRST TURN.
    # A successful rotation schedules a service bounce, so leave the row todo
    # and let the next tick dispatch it into the new account.  A no-op (current
    # account clear/unmeasured, or no measured destination) preserves the old
    # dispatch behavior; if that account really is walled, the supervisor will
    # checkpoint the row and use the existing deduped capacity alert fallback.
    # DIVE-6106: the balance half needs three facts only this loop holds. Idle
    # means the idle probe said idle with NO live background shell — the
    # active-defer escalation path reaches here with idle_rc=1 and a restart
    # there would kill a turn. New-task means the row was never started: a
    # 45-minute reclaim puts a started row back to todo while its seat works.
    local _bal_idle=false _bal_new=false
    (( idle_rc == 0 )) && [[ -z "${_HB_IDLE_BG_SHELLS:-}" ]] && _bal_idle=true
    [[ "$(db "SELECT CASE WHEN first_started_at IS NULL AND started_at IS NULL THEN 1 ELSE 0 END FROM tasks WHERE id=${task_id};" 2>/dev/null)" == "1" ]] && _bal_new=true
    local _boundary_rot_rc=0
    if _hb_rotate_at_dispatch_boundary "$name" "$reg" "$eff_fresh" "$_bal_idle" "$_bal_new"; then
      if [[ "$_HB_BOUNDARY_ROTATION_KIND" == "balance" ]]; then
        _hb_log "[$name] balance rotation ${_HB_BOUNDARY_ROTATION_FROM:--} (7d ${_HB_BOUNDARY_ROTATION_FROM7}%) -> ${_HB_BOUNDARY_ROTATION_TO:--} (7d ${_HB_BOUNDARY_ROTATION_TO7}%) before ${task_ident}: ${_HB_BOUNDARY_ROTATION_REASON}; row remains todo until the post-bounce tick (DIVE-6106)"
      else
        _hb_log "[$name] dispatch-boundary rotation ${_HB_BOUNDARY_ROTATION_FROM:--} -> ${_HB_BOUNDARY_ROTATION_TO:--} before ${task_ident}; row remains todo until the post-bounce tick (DIVE-4055)"
      fi
      continue
    else
      _boundary_rot_rc=$?
      if (( _boundary_rot_rc == 2 )); then
        _hb_log "[$name] WARN: dispatch-boundary rotation could not be measured/executed (${_HB_BOUNDARY_ROTATION_REASON:-unknown}); dispatching ${task_ident} unchanged so a real wall reaches the existing capacity alert (DIVE-4055)"
      elif [[ "${_HB_BOUNDARY_ROTATION_REASON:-}" == no\ eligible\ account* ]]; then
        _hb_log "[$name] dispatch-boundary account is near its wall but no measured destination has headroom; dispatching ${task_ident} unchanged so a wall reaches the existing capacity alert (DIVE-4055)"
      fi
    fi

    # DIVE-7684: the "— waking" line is printed AFTER _hb_wake, and only when it
    # woke. Printed before, it ran for a parked seat that is never woken (329
    # lines for one parked seat in two days); the parked outcome has its own
    # throttled SKIPPED line and the tick's parked-skipped counter.
    # DIVE-4409: rc is initialised, never assumed — under `set -u` an unset rc on
    # the healthy path kills the tick (DIVE-4380's shape, same file family).
    local _wake_rc=0 _take_rc=0
    # DIVE-12113: `heartbeat start-now` dispatches too. An unreadable store (rc 2)
    # does not stop the tick.
    _hb_dispatch_take "$name" || _take_rc=$?
    if (( _take_rc == 1 )) || { [[ "${inprog:-0}" == "0" ]] && [[ "$(_hb_inprogress_count "$name")" =~ ^[1-9] ]]; }; then
      (( _take_rc != 0 )) || _hb_dispatch_drop "$name"
      sk_active=$((sk_active + 1)); _hb_log "[$name] just started on a webhook task — skip this tick (DIVE-12113)"
      continue
    fi
    _hb_wake "$name" "$eff_fresh" "$task_id" "$task_ident" || _wake_rc=$?
    (( _wake_rc == 0 )) || _hb_dispatch_drop "$name"
    if (( _wake_rc == _HB_WAKE_RC_PARKED )); then
      # NOT a wake and NOT a failure: the operator parked this seat. The row is
      # left todo and UNCLAIMED on purpose (see the fenced note above _hb_wake),
      # the budget is not spent, and the per-agent explanation is throttled —
      # this counter is what keeps the state visible on every tick.
      sk_parked=$((sk_parked + 1))
      continue
    fi
    if (( _wake_rc == _HB_WAKE_RC_REFUSED )); then
      # DIVE-9484: the goal landed and the model refused it. Re-waking it next
      # tick only buys the same refusal (50 wakes in 4.6 h on a quota wall), so
      # the row is parked on the error. Not claimed: nobody is working it, and
      # it counts as parked, not failed. If the park does not land, the reason
      # says so and control falls through to the ONE wake-failure line below
      # (agent_list_overdue_liveness pins that it stays a single code line).
      if _hb_park_refused_wake "$name" "$task_id"; then
        sk_parked=$((sk_parked + 1))
        _hb_log "[$name] due + todo ${task_ident} — the goal LANDED but the model refused it (\"${_HB_SEND_REFUSED_LINE:0:160}\") — PARKED until ${_HB_REFUSED_PARK_WAKE}, seat not marked wedged (DIVE-9484)"
        continue
      fi
      _HB_WAKE_FAIL_REASON="${_HB_WAKE_FAIL_REASON:-<no reason>} — WARN: the park on the model refusal did not land (DIVE-9484)"
    fi
    if (( _wake_rc == 0 )); then
      # DIVE-8512: a row the pacing floor admitted BLIND names that on this line.
      local _pace_note=""
      declare -F _pace_wake_note >/dev/null 2>&1 \
        && _pace_note=$(_pace_wake_note "${_pace_rc:-0}" "${_pace_verdict:-}" 2>/dev/null || printf '')
      _hb_log "[$name] due + todo ${task_ident} — waking (fresh=${eff_fresh}${_pace_note})"
      with_registry_lock _hb_wake_budget_inc "$name" "$today" >/dev/null 2>&1 || true  # DIVE-1858: count this wake
      with_registry_lock _hb_clear_active_defer "$name" >/dev/null 2>&1 || true  # DIVE-1486: episode over
      local nudge_n
      # _hb_mark_run FIRST, then the claim. Its prune keys on "still todo", so
      # claiming first would evict this task's own nudge entry every tick and peg
      # the counter at 1 — the starvation signal below would never fire again.
      nudge_n=$(with_registry_lock _hb_mark_run "$name" "$now" "$task_id")
      # DIVE-2244: THE DISPATCHER CLAIMS. See _hb_claim_task.
      local _claimed=0; _hb_claim_task "$name" "$task_id" && _claimed=1
      _hb_dispatch_drop "$name"
      woke=$((woke + 1))
      if (( _claimed == 1 )); then
        _hb_log "[$name] nudged (/goal ${task_ident}, nudge #${nudge_n:-?}) — claimed in_progress (DIVE-2244)"
      else
        # Loud, not silent: an unclaimed nudge is exactly the pre-DIVE-2244 world
        # for THIS task — reaper, orphan reclaim and unwedge cannot see it, and
        # the busy-guard will re-nudge it next tick.
        _hb_log "[$name] WARN: nudged (/goal ${task_ident}, nudge #${nudge_n:-?}) but the CLAIM did not land (row no longer todo, or db write failed) — recovery rules are blind to this task this tick (DIVE-2244)"
      fi
      # Nudged repeatedly for the SAME task → it is being starved. Pre-DIVE-2244
      # this meant "never left todo" (the listen-loop watchdog yanking the agent
      # before `task start` ran). Now the dispatcher claims, so reaching this
      # count means the task keeps coming BACK to todo — it was claimed, then
      # reclaimed by rule (a)/(b)/(c), repeatedly. Different mechanism, same
      # conclusion: the agent is not converting nudges into finished work.
      if [[ "${nudge_n:-0}" =~ ^[0-9]+$ ]] && (( nudge_n >= _HB_STARVE_AFTER )); then
        starved=$((starved + 1))
        _hb_log "[$name] WARN: ${task_ident} nudged ${nudge_n}x and is still not done (claimed then requeued each time) — possible listen-loop starvation; check the agent's task-claim path"
      fi
      # DIVE-3218: and CONSUME that count. The WARN above is the observation; this
      # is the lever. Separate threshold, separate ladder — see _hb_nudge_enforce.
      _hb_nudge_enforce "$name" "$task_id" "$task_ident" "${nudge_n:-0}" || true
    else
      # DIVE-4310: the verdict carries the CAUSE. Every failing exit of _hb_wake
      # sets _HB_WAKE_FAIL_REASON; the fallback fires only if some future exit
      # forgets to, and says so rather than printing the old bare line.
      sk_fail=$((sk_fail + 1)); _hb_log "[$name] due + todo ${task_ident} — wake failed at ${_HB_WAKE_FAIL_REASON:-<step not recorded — a wake exit is missing its _hb_wake_fail>} — will retry next tick"
    fi
  done < <(jq -r '.agents | to_entries
                  | map(select(.value.heartbeat.enabled == true))
                  | sort_by(.value.heartbeat.lastRunAt // 0)
                  | .[].key' <<<"$reg")

  ok "heartbeat tick: woke ${woke} / slept ${_HB_SLEPT} / reclaimed ${reclaimed} / reaped ${reaped} / starved ${starved} / tier-held ${sk_held} / spread-deferred ${sk_spread} / active-deferred ${sk_active} / budget-skipped ${sk_budget} / spend-capped ${sk_capped} / parked-skipped ${sk_parked} / pace-held ${sk_pace} / checked ${checked}" \
     '{checked:($c|tonumber), woke:($w|tonumber), slept:($sl|tonumber), sleepArmed:($sa|tonumber), reclaimed:($rc|tonumber), reaped:($r|tonumber), starved:($st|tonumber),
       skipped:{notDue:($nd|tonumber), busy:($b|tonumber), noWork:($nw|tonumber), spread:($sp|tonumber), active:($ac|tonumber), budget:($bu|tonumber), failed:($sf|tonumber), tierHeld:($th|tonumber), spendCapped:($sc|tonumber), parked:($pk|tonumber), paceHeld:($pc|tonumber)}}' \
     --arg c "$checked" --arg w "$woke" --arg sl "$_HB_SLEPT" --arg sa "$_HB_SLEEP_ARMED" --arg rc "$reclaimed" --arg r "$reaped" --arg st "$starved" --arg nd "$sk_notdue" --arg b "$sk_busy" --arg nw "$sk_nowork" --arg sp "$sk_spread" --arg ac "$sk_active" --arg bu "$sk_budget" --arg sf "$sk_fail" --arg th "$sk_held" --arg sc "$sk_capped" --arg pk "$sk_parked" --arg pc "$sk_pace"
}
