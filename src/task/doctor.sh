# -------- 5dive task — doctor (DIVE-3784) --------
#
# Split file, loaded by src/cmd_task.sh and cat into the bundle by build.sh.
# Function definitions only — never execute this file directly.
#
# THE DEFECT THIS ANSWERS. On 2026-08-28 05:00Z the board read 31 open rows and
# `5dive-ai/5dive` main had not moved in ~42h. Of the 31: 30 `blocked`, exactly 1
# `todo`. A reader of `task ls` sees a BUSY fleet; the dispatcher sees an IDLE
# one, and neither view says which of the two is true. `task orphans` (DIVE-3344)
# already answers ONE of the four ways a row becomes undispatchable — the name in
# `assignee` is not a registered agent. This is the same idea widened to the rest.
#
# WHY A NEW VERB AND NOT A WIDER `orphans`. `orphans` answers "is this NAME real",
# and it REFUSES outright when the roster is unestablished, correctly: with no
# roster every row looks orphaned. Three of the four classes here are pure board
# SQL and need no roster at all, so folding them into a verb that refuses without
# one would make an unreadable registry hide the stale edges too. `doctor` runs
# the roster-free classes ALWAYS and degrades only the lane class. `orphans` is
# kept and is still the verb with the did-you-mean hints.
#
# REPORT BY DEFAULT; FIX ONE NAMED ROW ON REQUEST (DIVE-3826). Mass-clearing a
# board is its own failure mode: the DIVE-1355 heartbeat sweep auto-recovers
# exactly one class (every blocker closed) because the edges themselves prove it
# safe, and deliberately only SURFACES the rest. A bare `task doctor` inherits
# that split exactly — it names the verb per finding and runs none of them.
# `--fix <id>` runs that one verb for that ONE row, re-deriving the finding
# first. What is NOT inherited is the retyping: the rail worth keeping is "one
# row is one decision", not "the operator must be the clipboard". There is no
# --all and there must never be one. See the --fix block below.
#
# WHY A PULL COMMAND WHEN THE HEARTBEAT ALREADY SWEEPS. `_hb_blocked_sweep` pings
# `ops` at most once per 24h over a2a. That is a push to one seat's inbox, it is
# throttled, it covers two of these four classes, and it is unavailable to the
# person actually looking at a stalled board right now. "See the jam in one
# command instead of opening 31 rows" is a different job from "tell ops once a
# day", and the row was filed on the second one having failed to prevent the 42h.

# _task_doctor_lane_wakeable <name> — 0 when the heartbeat tick would ever WAKE
# this seat.
#
# THIS IS THE "REGISTERED AND DEAD" HALF, and it is a stricter test than
# `_task_roster_has`. The roster is the UNION of agents.json and the `agents_org`
# chart (see _task_roster), so a seat that exists only on the org chart passes
# `orphans` and is still never woken. And the wake loop's own population is
# narrower still: `jq '.agents | map(select(.value.heartbeat.enabled == true))'`
# (cmd_heartbeat.sh, the tick's final `done < <(…)`). A seat whose heartbeat key
# is absent or false is never iterated, so nothing ever hands it a row — it is
# registered, it is not dispatchable, and `task orphans` calls it healthy.
#
# Measured 2026-08-28 on this host: 4 of 17 registered agents carry no heartbeat
# key at all, and one of them held an open row.
#
# `heartbeat.enabled == true` IS THE WHOLE GATE this predicate applies, and until
# DIVE-4409 it was the whole gate the tick applied too: `_hb_wake` read no
# `desiredState` and STARTED a unit that was down.
#
# DIVE-4409 CHANGED THAT, and this comment is corrected rather than left standing:
# `_hb_wake` now declines to start a unit whose agent carries
# `desiredState=stopped`. So the tick's population is no longer exactly this
# predicate's — a seat that is enrolled, parked by its operator, AND whose unit is
# down holds its row forever, and `orphans` still calls that lane healthy.
#
# WHY THE FIELD IS STILL NOT FOLDED IN HERE. The discriminator is not the field,
# it is the field TOGETHER WITH the unit state: DIVE-4409's guard is scoped to the
# START, so a parked-but-RUNNING seat (any seat raised outside `5dive agent start`
# — a manual `systemctl start`, a crash-loop recovery — carries
# `desiredState=stopped` with a live unit) is still woken normally, and reporting
# it dead-lane would re-manufacture exactly the false finding described below.
# Telling the two apart needs a systemd probe, and this predicate is read-only,
# registry-only, and also feeds ROUTING (src/task/routing.sh:799, :1622) — adding
# an `is-active` call to it is a behaviour change with its own blast radius, not a
# comment fix. Filed as its own row; see DIVE-4409's body.
#
# THE HISTORY, kept because the false finding it produced is the trap (it used to
# be folded in, and it was wrong THEN). The old comment claimed an operator-stopped
# seat "IS iterated by the wake loop and the wake then FAILS". It did not fail: the
# tick iterated it (`cmd_stop` sets `desiredState=stopped` but leaves
# `heartbeat.enabled` untouched) and `_hb_wake` STARTED the stopped unit — so the
# row dispatched. Reporting that as
# `dead-lane` was a FALSE finding whose printed remedy (`task assign`) re-points a
# row off a seat that is actively working it. Any seat started outside
# `5dive agent start` — a manual `systemctl start`, a crash-loop recovery — carries
# `desiredState=stopped` with a live unit and manufactured that false finding.
# (The tick overriding an operator's stop is a real anomaly, but a DIFFERENT one:
# it is not "nothing wakes this lane", so it does not belong in this predicate.)
#
# Returns 2 (NOT 1) when the registry could not be read, so the caller can tell
# "this seat is dead" from "I could not find out" and degrade instead of
# reporting every lane as dead — the failure direction `orphans` refuses over.
_task_doctor_lane_wakeable() {
  local name="${1:-}" reg="" v
  [[ -n "$name" ]] || return 2
  # DIVE-10059: the owner's assistant is woken by the API, never by the tick.
  declare -F _task_is_assistant >/dev/null 2>&1 && _task_is_assistant "$name" && return 0
  reg="${STATE_DIR:-/var/lib/5dive}/agents.json"
  [[ -r "$reg" ]] || return 2
  # The tick's exact population: an agent absent from the file yields "false",
  # which is correctly not wakeable and needs no separate existence probe.
  v=$(jq -r --arg n "$name" '(.agents[$n].heartbeat.enabled // false)|tostring' "$reg" 2>/dev/null) || return 2
  [[ -n "$v" ]] || return 2
  [[ "$v" == "true" ]] || return 1
  # DIVE-11154: enrolled, but its Codex sign-in is dead: the wake lands and no
  # turn runs, so nothing this lane holds ever moves. Only a codex seat pays the read.
  if [[ "$(jq -r --arg n "$name" '.agents[$n].type // ""' "$reg" 2>/dev/null)" == codex ]] \
     && declare -F codex_signin_dead >/dev/null 2>&1 && REGISTRY="$reg" codex_signin_dead "$name" >/dev/null; then
    return 1
  fi
  return 0
}

# _task_doctor_fleet_note — the FLEET-level reading behind a pile of dead lanes
# (DIVE-4269). Prints nothing when the fleet is healthy.
#
# WHY THIS IS NOT JUST MORE PER-ROW FINDINGS. The customer box that filed this
# row had 65 rows on dead lanes at once. Sixty-five per-row remedies is not the
# answer to that; "only 7 of your 37 seats are enrolled, and the supervisor tick
# is not armed" is. The per-row remedy re-points ONE row at a live seat; this
# line names the reason the board keeps producing them.
#
# READ-ONLY, like every other thing `doctor` prints. It arms nothing.
_task_doctor_fleet_note() {
  local reg="${STATE_DIR:-/var/lib/5dive}/agents.json" total=0 enrolled=0 sup=""
  [[ -r "$reg" ]] || return 0
  total=$(jq -r '(.agents // {}) | length' "$reg" 2>/dev/null) || return 0
  [[ -n "$total" && "$total" != "0" ]] || return 0
  enrolled=$(jq -r '[(.agents // {}) | to_entries[] | select((.value.heartbeat.enabled // false) == true)] | length' "$reg" 2>/dev/null) || return 0
  [[ -f "${STATE_DIR:-/var/lib/5dive}/supervisor.enabled" ]] || sup=1
  # A fully enrolled fleet with an armed supervisor has nothing to say here.
  [[ "$enrolled" == "$total" && -z "$sup" ]] && return 0
  local out="fleet: ${enrolled}/${total} seats carry a heartbeat — the tick iterates ONLY those, so a row assigned anywhere else is never picked up and never says so."
  (( enrolled < total )) && out+="
  Enrol the lanes that are meant to run themselves: sudo 5dive heartbeat on <agent>   (roster: 5dive agent list)"
  [[ -n "$sup" ]] && out+="
  The supervisor tick is NOT armed (${STATE_DIR:-/var/lib/5dive}/supervisor.enabled is absent), so a stuck or dead seat is not observed or recovered either: sudo touch ${STATE_DIR:-/var/lib/5dive}/supervisor.enabled"
  printf '%s' "$out"
}

# The four classes, as SQL predicates over open standard rows. Kept as one
# function so the report and the --json payload cannot drift apart.
#
#   no-anchor    blocked, no dependency edge, no park, no unanswered gate. This is
#                _task_has_block_anchor's negation (src/task/loops.sh, DIVE-1357)
#                — the state that verb makes unreachable going FORWARD. Rows
#                predating it, or rows a park/gate was cleared out from under,
#                still sit here and nothing revisits them.
#   stale-edge   blocked, HAS edges, and every blocker is done/cancelled. The
#                DIVE-1355 tick sweep auto-recovers this; seeing one here means
#                the tick has not run since the blocker closed (or is not running
#                at all), which is itself the finding.
#   wake-passed  parked with a wake_at already in the past. The gate-TTL pass
#                unparks these; same reading as above.
#   park-no-wake parked with NO wake_at. `task park` has required --wake since
#                DIVE-1357, so this is only reachable on older rows or a direct
#                write — and it is the purest form of the defect: a hold with no
#                revisit at all. It is ALSO why the anchor predicate demands
#                `parked_at IS NOT NULL AND wake_at IS NOT NULL`.
#
# The lane class (assignee undispatchable) is scanned separately: it needs the
# roster, which the three above do not.
# _task_doctor_lane_sets - the DEAD-LANE and DEAD-GRADER seat sets, as SQL
# IN-lists of already-quoted names. Writes three globals and echoes nothing (a
# command substitution is a subshell, so a second return value assigned inside
# one never reaches the caller - the same trap _task_doctor_row_reason documents):
#
#   _TASK_DOCTOR_BAD_LANES     seats holding open rows that nothing wakes, "" if none
#   _TASK_DOCTOR_BAD_GRADERS   ditto for the verifier column
#   _TASK_DOCTOR_LANE_NOTE     set when the check could not be DECIDED
#
# COST IS PER SEAT, NOT PER ROW, and that is the whole reason this is a function
# rather than a per-row predicate call (DIVE-4558). `_task_doctor_lane_wakeable`
# spawns one `jq` per name; over the DISTINCT names on the board that is 16 jq
# calls on this host (223ms measured 2026-09-15), and over the ROWS it would be
# ~180. `task ls --json` now calls this on every invocation, so the set-based
# shape is what makes carrying the classification affordable there: 223ms against
# an 8.7s `task ls --all --json` baseline on the same board, 2.6%.
#
# DEGRADE, NEVER REFUSE: with no roster every lane would read as dead, so the
# sets stay EMPTY and the note says why. An empty set OMITS the lane arms of
# _task_doctor_reason_case_sql entirely rather than classifying anything.
_TASK_DOCTOR_BAD_LANES=""
_TASK_DOCTOR_BAD_GRADERS=""
_TASK_DOCTOR_LANE_NOTE=""
_task_doctor_lane_sets() {
  _TASK_DOCTOR_BAD_LANES=""; _TASK_DOCTOR_BAD_GRADERS=""; _TASK_DOCTOR_LANE_NOTE=""
  local lanes; lanes=$(_task_roster_sql_notin)
  if [[ -z "$lanes" ]]; then
    _TASK_DOCTOR_LANE_NOTE="lane check SKIPPED - the agent roster is ${_TASK_ROSTER_STATE:-unknown}; with no roster every lane would read as dead. Fix the registry first: 5dive doctor"
    return 0
  fi
  # DIVE-3939: the scan runs over BOTH columns of the dispatch rail. It used to
  # read `assignee` only, and said so in its own clean line - while the same
  # predicate was never applied to `verifier`, which delivery WRITES INTO
  # assignee at `task done`. So a row with a dead grader passed this check for
  # its whole life and stranded at handoff, with the maker's work already spent.
  # Same predicate, same sub-cases, one loop, two columns: a second copy of the
  # rule is how the picker and the report came to disagree in the first place.
  _task_doctor_scan_column "SELECT DISTINCT assignee FROM tasks
                  WHERE kind='standard' AND status IN ('todo','in_progress','blocked')
                    AND assignee IS NOT NULL AND assignee!='';" _TASK_DOCTOR_BAD_LANES
  _task_doctor_scan_column "SELECT DISTINCT verifier FROM tasks
                  WHERE kind='standard' AND status IN ('todo','in_progress','blocked')
                    AND verifier IS NOT NULL AND verifier!='';" _TASK_DOCTOR_BAD_GRADERS
}

_task_doctor_scan_column() {  # <sql for DISTINCT names> <out-var name>
  local _sql="$1" _out="$2" name seen="" bad="" rc
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    case " $seen " in *" $name "*) continue ;; esac
    seen+=" $name"
    # `&& rc=0 || rc=$?`, never `; rc=$?`: under the bundle's `set -euo
    # pipefail` an assignment taking a non-zero substitution kills the verb
    # before the next line, which is how `orphans` once died mid-listing.
    _task_doctor_lane_wakeable "$name" && rc=0 || rc=$?
    if [[ "$rc" == "2" ]]; then
      [[ -n "$_TASK_DOCTOR_LANE_NOTE" ]] || _TASK_DOCTOR_LANE_NOTE="heartbeat check SKIPPED for some lanes - ${STATE_DIR:-/var/lib/5dive}/agents.json could not be read"
      continue
    fi
    [[ "$rc" == "0" ]] && continue
    bad+="${bad:+,}$(sqlq "$name")"
  done < <(db "$_sql" 2>/dev/null || true)
  printf -v "$_out" '%s' "$bad"
}

# _task_doctor_dead_seat_sql — DIVE-9607. A SQL predicate over `tasks.assignee`
# that holds for a row this report labels `dead-lane` AND whose assignee is a
# REGISTERED seat (named in agents.json, heartbeat not enabled). Prints "" when
# nothing qualifies OR when it could not be decided (no roster, unreadable
# registry) — callers must read "" as "exclude nothing", never as "all clear".
#
# WHY A HELPER HERE AND NOT A SECOND PREDICATE IN THE STALL SWEEP. The stall
# alarm (`_hb_stall_sweep`) counted a todo row on a never-woken seat as
# fleet-actionable while its own session probe skipped that seat — 40 pages in
# 25h on teal-fox for one row `task doctor` already called dead-lane. The sweep
# takes those rows out of its count; it must take out EXACTLY the rows this
# report names, so it reads the same seat set (`_task_doctor_lane_sets`) rather
# than re-deriving "heartbeat off". tests/heartbeat_stall_sweep_unit.sh B22-B27
# fail if the two disagree on a fixture.
#
# WHY THE REGISTERED-SEAT NARROWING. Doctor's dead-lane class has two sub-cases
# with one remedy (unregistered name, or registered-but-not-enrolled). Only the
# second is "a real seat the heartbeat never wakes"; an unregistered name (a
# deleted seat, a sentinel) stays alarming in the stall sweep, as DIVE-8965 left
# it. The registry half of the roster (`_TASK_ROSTER_REG`) is used, not the org
# chart: a chart-only name is not a seat that `5dive heartbeat on` can enrol.
_task_doctor_dead_seat_sql() {
  _task_doctor_lane_sets
  [[ -n "$_TASK_DOCTOR_BAD_LANES" ]] || return 0
  # Load the roster in THIS shell: _task_doctor_lane_sets reads it inside a
  # command substitution, so its _TASK_ROSTER_REG never reaches us.
  _task_roster
  [[ "${_TASK_ROSTER_STATE:-}" == "ok" ]] || return 0
  local reg="" n
  while IFS= read -r n; do
    [[ -n "$n" ]] || continue
    reg+="${reg:+,}$(sqlq "$n")"
  done <<<"${_TASK_ROSTER_REG:-}"
  [[ -n "$reg" ]] || return 0
  printf '(tasks.assignee IN (%s) AND tasks.assignee IN (%s))' "$_TASK_DOCTOR_BAD_LANES" "$reg"
}

# The classification ladder, as ONE SQL CASE over `tasks`, shared by this
# report and by `task ls --json`'s dispatch_reason projection (DIVE-4558).
#
# WHY A SHARED EXPRESSION AND NOT A SECOND COPY. Two copies of a dispatch rule
# is exactly how the picker and the report came to disagree in DIVE-3939 --
# doctor printed "wakeable assignee" OK over a row the board digest called
# undispatchable. The board and the report now read the same ladder, so an
# ident cannot be labelled two ways on two surfaces.
#
# THE TWO SET ARGUMENTS ARE SQL IN-LISTS of already-quoted seat names, produced
# by _task_doctor_lane_sets. EMPTY MEANS THE ARM IS OMITTED -- not written as
# `assignee IN ()` (a syntax error) and not written as a false arm. A row whose
# lane could not be CHECKED reads as unclassified, never as healthy and never as
# dead; that is the same failure direction _task_doctor_lane_wakeable's rc=2
# exists for.
#
# PRECEDENCE IS LOAD-BEARING and matches _merge_rows, which keeps a row's FIRST
# classification: the four roster-free board classes, then unassigned, then
# dead-lane, then dead-verifier. dead-lane before dead-verifier because a row
# that is both is stranded NOW and the grader problem is one step later.
#
# THE THIRD ARGUMENT, and why unassigned-no-coordinator is not on by default.
# The heartbeat tick iterates SEATS and hands each one its own rows; a row with
# no assignee is on no seat, so no tick ever reaches it -- undispatchable by the
# same mechanism as a dead lane, one step earlier. `task ls` carries that class
# (DIVE-4558: it is what lodar's board was full of). `task doctor` does NOT: its
# finding set and its census are DIVE-3784/4269's contract, and widening a report
# is a decision, not a side effect of sharing an expression. Hence an explicit
# opt-in rather than a difference the two callers could drift into.
_task_doctor_reason_case_sql() {  # <bad-lanes-inlist> <bad-graders-inlist> [with-unassigned]
  local lanes="${1:-}" graders="${2:-}" unassigned="${3:-0}" out
  out="CASE
         WHEN status='blocked'
              AND parked_at IS NULL
              AND (need_type IS NULL OR need_answered_at IS NOT NULL)
              AND NOT EXISTS (SELECT 1 FROM task_deps d WHERE d.task_id=tasks.id)
           THEN 'no-anchor'
         WHEN status='blocked'
              AND parked_at IS NULL
              AND (need_type IS NULL OR need_answered_at IS NOT NULL)
              AND EXISTS (SELECT 1 FROM task_deps d WHERE d.task_id=tasks.id)
              AND NOT EXISTS (SELECT 1 FROM task_deps d JOIN tasks b ON b.id=d.blocked_by
                              WHERE d.task_id=tasks.id AND b.status NOT IN ('done','cancelled'))
           THEN 'stale-edge'
         WHEN parked_at IS NOT NULL AND wake_at IS NULL           THEN 'park-no-wake'
         WHEN parked_at IS NOT NULL AND wake_at <= datetime('now') THEN 'wake-passed'
         WHEN status='in_progress'
              AND kind='standard'
              AND merge_hold_reason IS NOT NULL AND merge_hold_reason<>''
              AND (${_TASKS_TFV_SQL})
           THEN 'graded-merge-held'
         -- DIVE-4724: A CLAIM THAT OUTLIVED ITS VERDICT. The grade happened --
         -- a verdict for THIS iteration is on the row -- and the hand-back did
         -- not, so the row sits in_progress on the grading seat with nothing
         -- behind the claim. It is undispatchable for the same reason
         -- graded-merge-held is (both pickers are scoped to status='todo') and
         -- worse than it: the busy-guard counts the row, so the SEAT is
         -- undispatchable too, and DIVE-2560's verifier-latency skip is why the
         -- reaper did not reach it. Measured on quinn 2026-09-20: two such rows
         -- held the verifier lane for 7 hours. The heartbeat now reclaims one
         -- past its budget; this names the class in the meantime and names it
         -- for a store whose heartbeat is not running at all.
         WHEN status='in_progress'
              AND kind='standard'
              AND verifier IS NOT NULL AND verifier=assignee
              AND handoff_delivered_at IS NOT NULL AND handoff_ack_at IS NULL
              AND (handoff_rejected_at IS NULL OR handoff_rejected_at < handoff_delivered_at)
              AND graded_verdict IS NOT NULL AND TRIM(graded_verdict)<>''
              AND graded_verdict_at IS NOT NULL
              AND graded_verdict_at >= handoff_delivered_at
           THEN 'claim-outlived-verdict'"
  [[ "$unassigned" == "1" ]] && out+="
         WHEN assignee IS NULL OR assignee='' THEN 'unassigned-no-coordinator'"
  [[ -z "$lanes"   ]] || out+="
         WHEN assignee IN (${lanes}) THEN 'dead-lane'"
  [[ -z "$graders" ]] || out+="
         WHEN verifier IN (${graders}) THEN 'dead-verifier'"
  out+="
       END"
  printf '%s' "$out"
}

_task_doctor_board_sql() {
  printf 'SELECT ident, status, COALESCE(assignee,%s) AS assignee,\n' "''"
  printf '       %s AS reason,\n' "$(_task_doctor_reason_case_sql '' '' 0)"
  # upstream #1009 acceptance 3: the report must NAME THE SEAT THAT OWES THE
  # MERGE, not only the shape. The board's own owner expression, so this line and
  # the picker's merge-owner arm cannot disagree about who is owed.
  printf '       %s AS owes_merge,\n' "$(_tasks_merge_owner_sql '')"
  cat <<'SQL'
       COALESCE(wake_at,'') AS wake_at,
       (SELECT GROUP_CONCAT(b.ident || '/' || b.status, ' ') FROM task_deps d JOIN tasks b ON b.id=d.blocked_by
        WHERE d.task_id=tasks.id) AS blockers,
       substr(title,1,58) AS title
  FROM tasks
 WHERE kind='standard' AND status IN ('todo','in_progress','blocked')
SQL
}

# What each finding means and which verb clears it. The remedy is the payload:
# the row was filed because an operator read `status = blocked`, reached for the
# verb that names that status, and got "OK — DIVE-3614 unblocked" over a row that
# did not move. `unblock` drops EDGES; a parked row has none, so it is a no-op
# that reports success. Naming the verb per CLASS is the fix for that, and it is
# why this table is not a generic "look into it".
_task_doctor_explain() {
  case "${1:-}" in
    no-anchor)    printf '%s' "blocked with no revisit anchor — no dependency edge, no open gate, no park. Nothing will ever clear it. -> 5dive task unblock <id>  (or cancel it if it is dead)" ;;
    stale-edge)   printf '%s' "blocked by rows that are ALL closed — a stale edge the cascade missed. -> 5dive task unblock <id>" ;;
    wake-passed)  printf '%s' "parked, and its wake time has already passed — the heartbeat TTL pass should have unparked it. -> 5dive task unpark <id>  (NOT unblock: unblock only drops edges, and a park has none, so it reports success and changes nothing)" ;;
    park-no-wake) printf '%s' "parked with NO wake time — it will never revisit itself. -> 5dive task unpark <id>, or re-park with a --wake" ;;
    unassigned-no-coordinator) printf '%s' "no assignee, so no tick ever reaches it - the heartbeat iterates SEATS and hands each one its own rows, and this row is on no seat. -> 5dive task assign <id> <agent>   (roster: 5dive agent list). If the board keeps producing these, the chart resolves no coordinator for filing to default to: 5dive org set <agent> --role='<their prose> coordinator'" ;;
    dead-lane)    printf '%s' "assigned to a seat the heartbeat tick never wakes (heartbeat disabled or absent) — nothing will pick it up. -> 5dive task assign <id> <agent>   (roster: 5dive agent list)" ;;
    graded-merge-held) printf '%s' "graded ACCEPT and HELD for a merge, at status=in_progress - so NO tick reaches it. Both pickers are scoped to status='todo' (cmd_heartbeat.sh:2076/:2085), so the merge-owner arm at :2097 that exists for exactly this row never runs, and the assignee is the grading seat, often an ephemeral clone that is already gone. The work shipped; only the bookkeeping stalled. -> the seat named below runs 5dive task merge <id>. A row that predates this fix is still at in_progress and nothing will dispatch it: re-record the grade (5dive task verify <id> --no-done --cmd=<the acceptance test>), which now hands the row to that seat and puts the status back." ;;
    claim-outlived-verdict) printf '%s' "GRADED, but never handed back: a verdict for this delivery is recorded and the handoff was never ACKed, so the row is still in_progress on the grading seat. Nothing dispatches it (both pickers are scoped to status='todo') AND the claim makes that seat read busy, so the whole verifier lane stops behind it. -> the grading seat runs 5dive task done <id> (accept) or 5dive task reject <id> --feedback=... to finish the hand-back; if that session is gone, 5dive task start <id> is not the verb - reclaim it with 5dive heartbeat wake-task <seat> <id> on an idle pane, or clear the claim with 5dive task assign <id> <the grading seat>." ;;
    dead-verifier) printf '%s' "GRADER nothing wakes: this row dispatches fine and STRANDS AT HANDOFF, not now — \`task done\` writes assignee=<verifier>, so the maker spends the whole task first and the delivery goes to a seat no tick will ever iterate. -> 5dive task verifier <id> <agent>   (roster: 5dive agent list)" ;;
    *)            printf '%s' "undispatchable" ;;
  esac
}

# ============================ --fix (DIVE-3826) ==============================
#
# THE HOLE THIS CLOSES. `doctor` computes, per row, the exact verb that clears
# it — and then makes the operator retype it. That is fine for one row and is
# the whole job for twenty, which is the shape the board was actually in when
# DIVE-3784 was filed. So the remediation becomes executable, and the rail that
# made "report only" the right first cut is kept by NARROWING it, not by
# dropping it:
#
#   REPORT IS STILL THE DEFAULT. A bare `task doctor` mutates nothing, exactly
#   as before. `--fix` is opt-in and it takes ONE NAMED ROW. There is no --all,
#   and there must never be one: "mass-clearing a board is its own failure mode"
#   is not a limitation of the first cut, it is the finding. Twenty rows is
#   twenty decisions; this makes each one one command instead of two.
#
#   THE FINDING IS RE-DERIVED AT FIX TIME, never read from the report the
#   operator is looking at. A printed report is a claim about a board that has
#   kept moving — the heartbeat tick unparks and the cascade unblocks while you
#   read it. Fixing off the render would apply a remedy to a row that already
#   healed, and `unpark` on a healthy row silently drops park state. So `--fix`
#   classifies the row again itself and REFUSES if it is not a finding now,
#   naming what the row actually is.
#
#   IT APPLIES THE VERB THE TABLE PRINTS, by CALLING that verb. Each class maps
#   to the command in its own `-> ` slot in _task_doctor_explain and runs it
#   through the real `cmd_task_*` function, so the semantics cannot drift from
#   the ones the report promised — the filed symptom was precisely a remedy that
#   did not match the state (`unblock` over a park, "OK" over a row that did not
#   move). The parenthetical ALTERNATIVES in that table ("or cancel it if it is
#   dead", "or re-park with a --wake") are operator judgement and are NOT
#   automated: one is destructive and the other needs a date only a person has.
#
# WHY DEAD-LANE IS THE ONE THAT NEEDED A FLAG. Four of the five remedies are
# total functions of the row — `unblock`/`unpark` need no argument. `assign`
# needs a destination, and there is no honest way to derive one: created_by is
# frequently the seat that is dead, and picking "any live agent" would route
# real work by coin flip. So `--to=` is required for that class, and the target
# is checked with the SAME wakeability test that produced the finding — moving a
# row from one seat nothing wakes to another is the defect, performed by the
# tool that reports it.

# _task_doctor_row_reason <task-id> — classify ONE row.
#
# IT WRITES GLOBALS AND ECHOES NOTHING, deliberately. The obvious shape here is
# to echo the class and let the caller take it with `$(...)` — and that shape
# silently loses the second output. A command substitution is a SUBSHELL, so the
# lane note assigned inside it never reaches the caller, which then reads it
# under `set -u` and dies. Two return values means two globals.
#
#   _TASK_DOCTOR_ROW_REASON     the class, or "" when the row is not a finding
#   _TASK_DOCTOR_FIX_LANE_NOTE  set when the lane half could not be DECIDED, so
#                               the caller says "I could not find out" rather
#                               than "healthy" — the same failure direction
#                               _task_doctor_lane_wakeable's rc=2 exists for.
#
# PRECEDENCE MATCHES THE REPORT: the board classes win over dead-lane, because
# the report keeps a row's first classification and a row can be both. If the
# two disagreed, `--fix <ident>` would apply a remedy for a class the operator
# never saw printed next to that ident.
_TASK_DOCTOR_ROW_REASON=""
_TASK_DOCTOR_FIX_LANE_NOTE=""
_task_doctor_row_reason() {
  local id="${1:-}" r asg rc
  _TASK_DOCTOR_ROW_REASON=""
  _TASK_DOCTOR_FIX_LANE_NOTE=""
  [[ -n "$id" ]] || return 0
  r=$(db "SELECT COALESCE(reason,'') FROM ($(_task_doctor_board_sql)) WHERE ident=(SELECT ident FROM tasks WHERE id=${id});" 2>/dev/null || true)
  if [[ -n "$r" ]]; then _TASK_DOCTOR_ROW_REASON="$r"; return 0; fi
  asg=$(db "SELECT COALESCE(assignee,'') FROM tasks
              WHERE id=${id} AND kind='standard' AND status IN ('todo','in_progress','blocked');" 2>/dev/null || true)
  [[ -n "$asg" ]] || return 0
  _task_doctor_lane_wakeable "$asg" && rc=0 || rc=$?
  case "$rc" in
    1) _TASK_DOCTOR_ROW_REASON="dead-lane"; return 0 ;;
    2) _TASK_DOCTOR_FIX_LANE_NOTE="the agent registry (${STATE_DIR:-/var/lib/5dive}/agents.json) could not be read, so whether '${asg}' is a lane anything wakes is UNKNOWN, not healthy"
       return 0 ;;
  esac
  # DIVE-3939: the grader column, checked SECOND so precedence matches the
  # report (a row that is both is printed dead-lane, and `--fix <ident>` must
  # apply the remedy the operator saw next to that ident).
  local vf; vf=$(db "SELECT COALESCE(verifier,'') FROM tasks WHERE id=${id};" 2>/dev/null || true)
  [[ -n "$vf" ]] || return 0
  _task_doctor_lane_wakeable "$vf" && rc=0 || rc=$?
  case "$rc" in
    1) _TASK_DOCTOR_ROW_REASON="dead-verifier" ;;
    2) _TASK_DOCTOR_FIX_LANE_NOTE="the agent registry (${STATE_DIR:-/var/lib/5dive}/agents.json) could not be read, so whether '${vf}' is a grader anything wakes is UNKNOWN, not healthy" ;;
  esac
  return 0
}

# _task_doctor_fix <ident-or-id> <--to value> <dry-run 0|1>
_task_doctor_fix() {
  local target="${1:-}" to="${2:-}" dry="${3:-0}"
  resolve_task_id "$target"
  local id="$RESOLVED_TASK_ID" ident="$RESOLVED_TASK_IDENT"
  local st asg kind park_reason
  st=$(db "SELECT status FROM tasks WHERE id=${id};")
  kind=$(db "SELECT COALESCE(kind,'') FROM tasks WHERE id=${id};")
  asg=$(db "SELECT COALESCE(assignee,'') FROM tasks WHERE id=${id};")

  _task_doctor_row_reason "$id"
  local reason="$_TASK_DOCTOR_ROW_REASON"
  if [[ -z "$reason" ]]; then
    local why="it is not one of the classes doctor reports"
    [[ "$kind" == "standard" ]] || why="it is a '${kind}' row, and doctor only classifies standard rows"
    case "$st" in done|cancelled) why="it is already ${st}" ;; esac
    [[ -z "$_TASK_DOCTOR_FIX_LANE_NOTE" ]] || why="$_TASK_DOCTOR_FIX_LANE_NOTE"
    fail "$E_VALIDATION" "${ident} is not an undispatchable row right now — ${why} (status=${st}${asg:+, assignee=${asg}}). --fix applies only the remedy doctor computes for a CURRENT finding, and it re-derives that finding rather than trusting a printed report: run '5dive task doctor' for the live list."
  fi

  # The command for this class, as the report's own `-> ` slot names it.
  local -a apply=(); local shown=""
  case "$reason" in
    no-anchor|stale-edge)
      [[ -z "$to" ]] || fail "$E_USAGE" "--to is only meaningful for a dead-lane or dead-verifier row; ${ident} is '${reason}', whose remedy is '5dive task unblock ${ident}' and takes no destination (re-point the lane separately with '5dive task assign')."
      apply=(cmd_task_unblock "$ident"); shown="5dive task unblock ${ident}" ;;
    wake-passed|park-no-wake)
      [[ -z "$to" ]] || fail "$E_USAGE" "--to is only meaningful for a dead-lane or dead-verifier row; ${ident} is '${reason}', whose remedy is '5dive task unpark ${ident}' and takes no destination (re-point the lane separately with '5dive task assign')."
      park_reason=$(db "SELECT COALESCE(park_reason,'') FROM tasks WHERE id=${id};" 2>/dev/null || true)
      apply=(cmd_task_unpark "$ident"); shown="5dive task unpark ${ident}" ;;
    dead-lane)
      [[ -n "$to" ]] || fail "$E_USAGE" "${ident} is assigned to a lane nothing wakes ('${asg}'), and re-routing needs a destination this command cannot invent — the row's creator is often the dead seat itself. Name one: 5dive task doctor --fix ${ident} --to=<agent>   (roster: 5dive agent list)"
      # The destination gets the SAME test that produced the finding. Without
      # this, the verb that reports dead lanes is also the fastest way to make
      # one, and the row reads as repaired.
      local trc; _task_doctor_lane_wakeable "$to" && trc=0 || trc=$?
      if [[ "$trc" == "2" ]]; then
        fail "$E_GENERIC" "cannot verify --to='${to}': ${STATE_DIR:-/var/lib/5dive}/agents.json could not be read, so this command cannot tell a live seat from another dead one — and moving the row blind is the failure it is meant to repair. Fix the registry first: 5dive doctor"
      elif [[ "$trc" != "0" ]]; then
        fail "$E_VALIDATION" "--to='${to}' is itself a lane nothing wakes (its heartbeat is not enabled, so the tick never iterates it) — ${ident} would be exactly as undispatchable at the new address. Pick a live seat: 5dive agent list"
      fi
      apply=(cmd_task_assign "$ident" "$to"); shown="5dive task assign ${ident} ${to}" ;;
    dead-verifier)
      local vf; vf=$(db "SELECT COALESCE(verifier,'') FROM tasks WHERE id=${id};")
      [[ -n "$to" ]] || fail "$E_USAGE" "${ident} is graded by a seat nothing wakes ('${vf}'), so it will strand AT HANDOFF — and re-routing the grader needs a destination this command cannot invent (picking 'any live agent' would hand a review out by coin flip, and falling back to the assignee makes the maker its own grader). Name one: 5dive task doctor --fix ${ident} --to=<agent>   (roster: 5dive agent list)"
      # SAME test that produced the finding, for the same reason as dead-lane:
      # otherwise the verb that reports dead graders is the fastest way to make
      # one, and the row reads as repaired.
      local vrc; _task_doctor_lane_wakeable "$to" && vrc=0 || vrc=$?
      if [[ "$vrc" == "2" ]]; then
        fail "$E_GENERIC" "cannot verify --to='${to}': ${STATE_DIR:-/var/lib/5dive}/agents.json could not be read, so this command cannot tell a live seat from another dead one — and re-pointing the grader blind is the failure it is meant to repair. Fix the registry first: 5dive doctor"
      elif [[ "$vrc" != "0" ]]; then
        fail "$E_VALIDATION" "--to='${to}' is itself a seat nothing wakes (its heartbeat is not enabled, so the tick never iterates it) — ${ident} would strand at handoff exactly as it does now. Pick a live seat: 5dive agent list"
      fi
      apply=(cmd_task_verifier "$ident" "$to"); shown="5dive task verifier ${ident} ${to}" ;;
    *)
      fail "$E_GENERIC" "no automatic remedy for class '${reason}' on ${ident} — $(_task_doctor_explain "$reason")" ;;
  esac

  local detail; detail=$(_task_doctor_explain "$reason")
  if [[ "$dry" == "1" ]]; then
    warn "DRY RUN — nothing was changed.
  ${ident}  [${st}${asg:+ · }${asg}]  ${reason}
        ${detail}
  would run: ${shown}${park_reason:+
  and would DROP the park reason: ${park_reason}}"
    ok "" '{fix:{ident:$i, reason:$r, command:$c, applied:false, dryRun:true}}' \
       --arg i "$ident" --arg r "$reason" --arg c "$shown"
    return 0
  fi

  # Run the real verb, in a subshell, with its own stdout captured: in JSON mode
  # each cmd_task_* prints its own envelope and two envelopes on one stdout is
  # not parseable output. On failure the sibling's envelope and message are the
  # honest answer, so they are re-emitted rather than swallowed — `fail` exits
  # the process, and inside the subshell that exit is the rc we read here.
  local errf; errf=$(mktemp "${TMPDIR:-/tmp}/task-doctor-fix.XXXXXX")
  local subout rc
  subout=$( ( "${apply[@]}" ) 2>"$errf" ) && rc=0 || rc=$?
  if [[ "$rc" != "0" ]]; then
    cat "$errf" >&2; rm -f "$errf"
    [[ -z "$subout" ]] || printf '%s\n' "$subout"
    mark_reported
    exit "$rc"
  fi
  rm -f "$errf"

  warn "${ident} was '${reason}' — applied: ${shown}${park_reason:+
  park reason dropped: ${park_reason}}
Re-read the board with '5dive task doctor'; one row was changed and nothing else."
  ok "${ident}: ${reason} — ran ${shown}" \
     '{fix:{ident:$i, reason:$r, command:$c, applied:true, dryRun:false}}' \
     --arg i "$ident" --arg r "$reason" --arg c "$shown"
}

cmd_task_doctor() {
  tasks_db_init
  # NO FLAG HIDES THE REPORT, deliberately. The first cut carried a --quiet that
  # suppressed the census, and the census is the answer to the question the row
  # was filed on ("31 open, 1 dispatchable") — a flag that hides it is a flag
  # that reproduces the 42h. It was also accepted and then ignored, which is
  # worse than absent, and that is still the bar every flag here is held to:
  # --to and --dry-run are REFUSED without --fix rather than parsed into
  # nothing (DIVE-3826).
  local fix_target="" fix_to="" fix_dry=0 have_fix=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --fix=*)   have_fix=1; fix_target="${1#*=}" ;;
      --fix)     have_fix=1
                 [[ $# -ge 2 && "$2" != -* ]] \
                   || fail "$E_USAGE" "--fix needs the row to repair: 5dive task doctor --fix <id|TASK-N> [--to=<agent>] [--dry-run]  (there is no --fix-all: one row is one decision)"
                 fix_target="$2"; shift ;;
      --to=*)    fix_to="${1#*=}" ;;
      --dry-run) fix_dry=1 ;;
      -*) fail "$E_USAGE" "unknown flag: $1 (usage: 5dive task doctor [--fix <id|TASK-N> [--to=<agent>] [--dry-run]])" ;;
      *)  fail "$E_USAGE" "unexpected argument '$1' (usage: 5dive task doctor [--fix <id|TASK-N> [--to=<agent>] [--dry-run]])" ;;
    esac
    shift
  done
  if [[ "$have_fix" == "0" ]]; then
    [[ -z "$fix_to" ]] || fail "$E_USAGE" "--to only applies with --fix: 5dive task doctor --fix <id|TASK-N> --to=<agent>"
    [[ "$fix_dry" == "0" ]] || fail "$E_USAGE" "--dry-run only applies with --fix — a bare 'doctor' already changes nothing"
  else
    [[ -n "$fix_target" ]] || fail "$E_USAGE" "--fix needs the row to repair: 5dive task doctor --fix <id|TASK-N> [--to=<agent>] [--dry-run]"
    _task_doctor_fix "$fix_target" "$fix_to" "$fix_dry"
    return $?
  fi

  # ---- pass 1: the three roster-free classes -------------------------------
  # dbfmt -json prints NOTHING for an empty result set (DIVE-1610), not "[]".
  # Normalise before jq so a clean board is a clean board and not a parse error
  # reported as zero findings.
  local rows; rows=$(dbfmt -json "$(_task_doctor_board_sql);")
  [[ -n "$rows" ]] || rows='[]'
  local findings; findings=$(printf '%s' "$rows" | jq -c '[.[] | select(.reason != null)]')

  # ---- pass 2: the lane class ---------------------------------------------
  # DEGRADE, never refuse: the classes above are already computed and are true
  # whatever the registry says. A verb that threw them away because agents.json
  # was unreadable would hide the stale edges behind a registry problem.
  local lane_note="" lanes=""
  # DIVE-4269: hoisted to function scope. The census below has to subtract the
  # rows sitting on these lanes, and a `local` inside the branch would leave the
  # census reading the honest number only by accident of shell scoping.
  local bad_lanes="" bad_graders=""
  lanes=$(_task_roster_sql_notin)
  if [[ -z "$lanes" ]]; then
    lane_note="lane check SKIPPED — the agent roster is ${_TASK_ROSTER_STATE:-unknown}; with no roster every lane would read as dead. Fix the registry first: 5dive doctor"
  else
    # Two sub-cases, ONE finding class, because the operator's remedy is the same
    # verb either way: the name is not on the roster at all (what `orphans`
    # reports, repeated here so one command is one answer), or it is on the
    # roster and the heartbeat tick will never iterate it.
    # DIVE-3939: the scan runs over BOTH columns of the dispatch rail. It used to
    # read `assignee` only, and said so in its own clean line — while the same
    # predicate was never applied to `verifier`, which delivery WRITES INTO
    # assignee at `task done`. So a row with a dead grader passed this check for
    # its whole life and stranded at handoff, with the maker's work already
    # spent. Same predicate, same sub-cases, one loop, two columns: a second copy
    # of the rule is how the picker and the report came to disagree in the first
    # place.
    # DIVE-4558: ONE implementation of this scan, hoisted to file scope so
    # `task ls --json` classifies rows off the same seat sets this report does.
    _task_doctor_lane_sets
    bad_lanes="$_TASK_DOCTOR_BAD_LANES"; bad_graders="$_TASK_DOCTOR_BAD_GRADERS"
    [[ -z "$_TASK_DOCTOR_LANE_NOTE" || -n "$lane_note" ]] || lane_note="$_TASK_DOCTOR_LANE_NOTE"
    _merge_rows() {  # <sql> — append rows not already classified
      local _rows; _rows=$(dbfmt -json "$1")
      [[ -n "$_rows" ]] || _rows='[]'
      # A row can be BOTH (parked AND on a dead lane, or a dead lane AND a dead
      # grader). Keep the first classification so a finding is counted once; the
      # column at fault is still named in its own line below.
      findings=$(jq -c -n --argjson a "$findings" --argjson b "$_rows" \
        '$a + [ $b[] | select( . as $r | ($a | map(.ident) | index($r.ident)) == null ) ]')
    }
    [[ -z "$bad_lanes" ]] || _merge_rows "SELECT ident, status, COALESCE(assignee,'') AS assignee,
              'dead-lane' AS reason, '' AS wake_at, NULL AS blockers, substr(title,1,58) AS title,
              COALESCE(verifier,'') AS grader
         FROM tasks
        WHERE kind='standard' AND status IN ('todo','in_progress','blocked')
          AND assignee IN (${bad_lanes}) ORDER BY id;"
    # ORDER MATTERS: dead-lane wins over dead-verifier on a row that is both,
    # because that row is stranded NOW and the grader problem is one step later.
    [[ -z "$bad_graders" ]] || _merge_rows "SELECT ident, status, COALESCE(assignee,'') AS assignee,
              'dead-verifier' AS reason, '' AS wake_at, NULL AS blockers, substr(title,1,58) AS title,
              COALESCE(verifier,'') AS grader
         FROM tasks
        WHERE kind='standard' AND status IN ('todo','in_progress','blocked')
          AND verifier IN (${bad_graders}) ORDER BY id;"
  fi

  local n; n=$(printf '%s' "$findings" | jq 'length')

  # ---- census: what the REST of the open board is waiting on ---------------
  # The row was filed on "31 open, 1 dispatchable" — so the count of rows that
  # are legitimately waiting, and what each is waiting FOR, is the answer to the
  # question that was actually asked. Without it a clean run prints "no findings"
  # over a board that is still 30-deep in holds, which is how the 42h happened.
  local census; census=$(db "SELECT
      (SELECT COUNT(*) FROM tasks WHERE kind='standard' AND status IN ('todo','in_progress','blocked')) || '|' ||
      (SELECT COUNT(*) FROM tasks WHERE kind='standard' AND status='todo' AND parked_at IS NULL) || '|' ||
      (SELECT COUNT(*) FROM tasks WHERE kind='standard' AND status='in_progress') || '|' ||
      (SELECT COUNT(*) FROM tasks WHERE kind='standard' AND status NOT IN ('done','cancelled')
          AND parked_at IS NOT NULL AND wake_at IS NOT NULL AND wake_at > datetime('now')) || '|' ||
      (SELECT COUNT(*) FROM tasks WHERE kind='standard' AND status NOT IN ('done','cancelled')
          AND need_type IS NOT NULL AND need_answered_at IS NULL) || '|' ||
      (SELECT COUNT(*) FROM tasks t WHERE t.kind='standard' AND t.status='blocked'
          AND EXISTS (SELECT 1 FROM task_deps d JOIN tasks b ON b.id=d.blocked_by
                      WHERE d.task_id=t.id AND b.status NOT IN ('done','cancelled'))) || '|' ||
      (SELECT COALESCE(MIN(wake_at),'') FROM tasks WHERE kind='standard' AND status NOT IN ('done','cancelled')
          AND parked_at IS NOT NULL AND wake_at IS NOT NULL AND wake_at > datetime('now'));" 2>/dev/null || echo "")
  local c_open c_todo c_prog c_park c_gate c_dep c_nextwake
  IFS='|' read -r c_open c_todo c_prog c_park c_gate c_dep c_nextwake <<<"${census:-0|0|0|0|0|0|}"

  # ---- DIVE-4269: "dispatchable now" must mean DISPATCHABLE ------------------
  # The count above is `status='todo' AND parked_at IS NULL` — board state only.
  # It never asked whether anything WAKES the seat the row is parked on, so this
  # verb printed "64 dispatchable now" in the same breath as it listed 65
  # dead-lane findings: one command, two contradictory answers, and the reassuring
  # one is the footer. Reported 2026-09-11 from a customer box (87 open, 78 that
  # nothing would ever pick up, footer still reading "64 dispatchable now").
  #
  # The subtraction uses `bad_lanes` — the SAME set the dead-lane findings are
  # built from, not a second evaluation of the rule — so the footer and the
  # findings cannot disagree by construction. `dead-verifier` is deliberately NOT
  # subtracted: that row IS dispatchable now and strands one step later, at
  # handoff, which is exactly what its own explain line says.
  #
  # BOTH numbers are printed, never just the honest one. A footer that silently
  # shrank from 64 to 13 would leave the reader with no way to see that 51 rows
  # are addressed to seats nothing wakes — which is the finding, not a detail.
  # When the lane check could not run (no roster) the stall count is unknown and
  # the line SAYS SO rather than implying zero.
  local c_stalled="" c_live="${c_todo:-0}" stall_note=""
  if [[ -n "$bad_lanes" ]]; then
    c_stalled=$(db "SELECT COUNT(*) FROM tasks WHERE kind='standard' AND status='todo'
                      AND parked_at IS NULL AND assignee IN (${bad_lanes});" 2>/dev/null || echo "")
  elif [[ -n "$lanes" ]]; then
    c_stalled=0
  fi
  if [[ -n "$c_stalled" ]]; then
    c_live=$(( ${c_todo:-0} - c_stalled ))
    (( c_stalled > 0 )) && stall_note=" (${c_todo:-0} todo, ${c_stalled} of them on a lane nothing wakes — see the dead-lane rows above: 5dive heartbeat on <agent>)"
  else
    c_live="${c_todo:-0}"
    stall_note=" (todo; the lane check could not run, so how many of these a tick would actually reach is UNKNOWN)"
  fi
  local census_line="open ${c_open:-0}: ${c_live} dispatchable now${stall_note}, ${c_prog:-0} in progress, ${c_park:-0} parked${c_nextwake:+ (next wakes ${c_nextwake}Z)}, ${c_gate:-0} awaiting a human gate, ${c_dep:-0} behind a live blocker"

  # ---- DIVE-4269: fleet enrolment, the reason the number was wrong -----------
  # A per-row remedy does not answer "why are 65 rows on dead lanes at once".
  # The answer on a fresh box is that `agent create` never enrolled the seats and
  # the supervisor tick was never armed, so "assign it to a seat" silently meant
  # "never". One line, read-only, printed whenever the enrolled share is short.
  local fleet_note=""
  fleet_note=$(_task_doctor_fleet_note)

  # `dispatchable` keeps its name and CHANGES its meaning to the honest one:
  # a consumer reading it wants the number it always thought it was reading.
  # `todo` carries the raw board count it used to hold, and `todoOnDeadLane` is
  # null (not 0) when the lane check could not run — "unknown" and "none" are
  # different answers and a machine reader must be able to tell them apart.
  local payload='{findings:($f|length), rows:$f, census:{open:($o|tonumber), dispatchable:($t|tonumber), todo:($tt|tonumber), todoOnDeadLane:(($st|select(length>0)|tonumber) // null), inProgress:($p|tonumber), parked:($pk|tonumber), gated:($g|tonumber), blockedLive:($d|tonumber), nextWake:(($w|select(length>0)) // null)}, laneCheck:(($ln|select(length>0)) // null), fleet:(($fn|select(length>0)) // null)}'
  local -a jargs=( --argjson f "$findings" --arg o "${c_open:-0}" --arg t "${c_live}" --arg tt "${c_todo:-0}"
                   --arg st "${c_stalled}" --arg fn "$fleet_note" --arg p "${c_prog:-0}"
                   --arg pk "${c_park:-0}" --arg g "${c_gate:-0}" --arg d "${c_dep:-0}"
                   --arg w "${c_nextwake:-}" --arg ln "$lane_note" )

  [[ -z "$lane_note" ]] || warn "$lane_note"
  [[ -z "$fleet_note" ]] || warn "$fleet_note"

  if [[ "${n:-0}" == "0" ]]; then
    ok "no undispatchable rows — every open row has a live revisit anchor, a wakeable assignee and a wakeable verifier
  ${census_line}" "$payload" "${jargs[@]}"
    return 0
  fi

  # Read the JSON back rather than raw `db` output: the default `|` separator
  # would split any title containing one.
  local out="" line ident st asg reason wake blockers title grader owes
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    ident=$(printf '%s' "$line"   | jq -r '.ident')
    st=$(printf '%s' "$line"      | jq -r '.status')
    asg=$(printf '%s' "$line"     | jq -r '.assignee // ""')
    reason=$(printf '%s' "$line"  | jq -r '.reason')
    wake=$(printf '%s' "$line"    | jq -r '.wake_at // ""')
    blockers=$(printf '%s' "$line"| jq -r '.blockers // ""')
    title=$(printf '%s' "$line"   | jq -r '.title // ""')
    grader=$(printf '%s' "$line"  | jq -r '.grader // ""')
    owes=$(printf '%s' "$line"    | jq -r '.owes_merge // ""')
    out+="  ${ident}  [${st}${asg:+ · }${asg}]  ${reason}"$'\n'
    out+="        ${title}"$'\n'
    out+="        $(_task_doctor_explain "$reason")"$'\n'
    [[ "$reason" == "dead-verifier" && -n "$grader" ]] && out+="        verifier: ${grader}  (nothing wakes it; the row itself is dispatchable)"$'\n'
    [[ "$reason" == "graded-merge-held" && -n "$owes" ]] && out+="        owes the merge: ${owes}  (the seat this row should have been dispatched to)"$'\n'
    [[ -n "$wake"     ]] && out+="        wake_at: ${wake}Z"$'\n'
    [[ -n "$blockers" ]] && out+="        blockers: ${blockers}"$'\n'
  done < <(printf '%s' "$findings" | jq -c '.[]')

  warn "${n} open row(s) nothing will dispatch — each is counted as work in flight and none of them is:
${out}${census_line}
Nothing above was changed: mass-clearing a board is its own failure mode. Run the named verb per row,
or have this command run it for ONE row: 5dive task doctor --fix <ident> [--to=<agent> for a dead lane or dead grader] [--dry-run]"
  ok "" "$payload" "${jargs[@]}"
}
