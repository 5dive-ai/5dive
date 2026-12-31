# -------- 5dive task — status --------
#
# Split out of src/cmd_task.sh (DIVE-3278): the status machine: the result-over-closed guard and _task_status_cmd, which
# start / done / cancel all funnel through.
#
# Concatenated into the single-file bundle by build.sh, and sourced by
# src/cmd_task.sh when the split tree is used (tests source src/cmd_task.sh).
# Function definitions only — never execute this file directly.
# DIVE-2464 / DIVE-2476: the one guard standing between a `--result=` write and an
# ALREADY-CLOSED row's recorded result. Extracted from `_task_status_cmd` so the
# refusal text, the --append-result ordering and the --force-result audit row are
# LITERALLY the same across every verb that writes the column, rather than a second
# variant that drifts apart from it. DIVE-2476 is why it is a function: the rule
# belongs to the COLUMN — whose ledger copy is a sha256, so a silent replace is
# unrecoverable — and not to the verb, and `task deliver --result=` was destroying
# the same value through the door next to the guarded one. Measured on origin/main
# e935d82 AND on #357's tip, so pre-existing rather than a #357 regression.
#
# Callers decide WHEN to consult it (which verbs, and only when a result was
# actually passed); it decides what happens. It is NOT safe to call inside a command
# substitution: the refusal path ends in `fail`, which exits, and a subshell would
# turn the refusal into a shrug the caller then writes straight past. So the
# (possibly appended) text it wants written comes back in a global, not on stdout.
#
# args: <id> <ident> <verb> <result> [append_result] [force_result] [policy-slug]
# out:  _TASK_GUARDED_RESULT — the text the caller must write from here on.
_task_guard_result_over_closed() {
  local id="$1" ident="$2" verb="$3" result="$4"
  local append_result="${5:-0}" force_result="${6:-0}" policy="${7:-done-over-closed-result}"
  _TASK_GUARDED_RESULT="$result"
  # Entry clears any note a previous call in this process deferred: the count it
  # carries belongs to that call's read of the column, not to this one's.
  _FIVE_WRITE_NOTES=()
  local _cl_st _cl_prev
  _cl_st=$(db "SELECT COALESCE(status,'') FROM tasks WHERE id=${id};")
  _cl_prev=$(db "SELECT COALESCE(result,'') FROM tasks WHERE id=${id};")
  # DIVE-2483: THE KEY IS THE COLUMN, NOT THE ROW STATE. Both reads now happen
  # unconditionally, and the gate below is "bytes are about to be lost" — the
  # thing this guard is actually for. Keyed on closed-ness it missed the cell the
  # maker→verifier rail MANUFACTURES on every loop: a delivered row is OPEN and
  # already carries the maker's record, so the guard protected the rare cell and
  # skipped the routine one. Three verbs hit that cell (done, deliver, verify) and
  # each was found separately, which is what a status key buys you.
  #
  # Nothing recorded, or nothing changing -> no bytes at risk, and in particular a
  # bare repeat close (no --result at all) never reaches here because the callers
  # only consult the guard when a result was actually passed.
  if [[ -z "$_cl_prev" || "$_cl_prev" == "$result" ]]; then
    _TASK_GUARDED_RESULT="$result"; return 0
  fi

  # DIVE-2483, and this one is unconditional on purpose: an EMPTY --result= over a
  # non-empty column is refused at EVERY status and under EVERY flag, --force-result
  # included. There is no legitimate reason to blank a result, and the value arrives
  # from ordinary shell accidents rather than from a decision — an unset variable, a
  # killed heredoc, a truncated arg. It is also the least visible loss available: a
  # zero-length result renders as a blank field, indistinguishable from "nobody ever
  # wrote one", so unlike a replacement with real text it leaves nothing for a reader
  # to notice. That is why it does not get the escape hatch the lossy path gets.
  if [[ -z "$result" ]]; then
    policy_refuse "$E_CONFLICT" result-blanked DIVE-2483 "$ident" \
      "$ident carries a result and '5dive task ${verb} --result=' was given an EMPTY value — that would blank the record, and the ledger keeps only a sha256 of it, so it could not be restored (DIVE-2483). This is refused at every status and under every flag (including --force-result): a zero-length result is indistinguishable from one that was never written, so nobody would ever notice the loss. Almost always this is a shell accident rather than an intent — an unset variable, a killed heredoc, a truncated argument. Check the value you passed. If you genuinely mean to REPLACE the text, pass the replacement; if you mean to ADD to it, that is the default on an open row and '--append-result' on a closed one."
  fi

  if [[ "$_cl_st" == "done" || "$_cl_st" == "cancelled" ]]; then
      if (( append_result )); then
        # Prior text FIRST and untouched: the existing record is the one that
        # must survive verbatim, and the addition is what is new.
        result="${_cl_prev}"$'\n\n'"--- appended by a later close (DIVE-2464) ---"$'\n'"${result}"
      elif (( force_result )); then
        # The only lossy path, so it is the only one that leaves a row behind.
        # The overwritten text goes in the audit args, not just its hash — the
        # whole point of this ticket is that a hash is not a backup.
        _task_store_audit_log "task.force-result-over-closed" ok 0 -- \
          "$ident" "closed_status=$_cl_st" "overwritten_result=$_cl_prev"
        warn "$ident: --force-result REPLACED the result recorded at close. The overwritten text is in the audit log (task.force-result-over-closed); the board copy is gone (DIVE-2464)."
      else
        local _cl_at _cl_asg _cl_vf _cl_mk
        _cl_at=$(db  "SELECT COALESCE(done_at,'unknown')     FROM tasks WHERE id=${id};")
        _cl_asg=$(db "SELECT COALESCE(assignee,'unassigned') FROM tasks WHERE id=${id};")
        _cl_vf=$(db  "SELECT COALESCE(verifier,'')           FROM tasks WHERE id=${id};")
        _cl_mk=$(db  "SELECT COALESCE(maker_agent,'')        FROM tasks WHERE id=${id};")
        policy_refuse "$E_CONFLICT" "$policy" DIVE-2464 "$ident" \
          "$ident is ALREADY ${_cl_st} (closed ${_cl_at}; assignee '${_cl_asg}'${_cl_vf:+, verifier '${_cl_vf}'}${_cl_mk:+, maker '${_cl_mk}'}) and carries a result — a bare '5dive task ${verb} --result=' here would REPLACE that record with no warning, and the ledger keeps only a sha256 of it, so it could not be restored (DIVE-2464). Run '5dive trace $ident' to see who wrote it. If you are ADDING your half of the work, say so: '5dive task ${verb} $ident --append-result --result=<your text>' (keeps theirs verbatim, adds yours under it). Only if the recorded text is genuinely WRONG: '--force-result' (replaces it, audited with the overwritten text)."
      fi
  else
    # DIVE-2483: OPEN row already carrying someone's result. AUTO-APPEND — the
    # decision on the row (olivia, 2026-08-04), and it is not the same answer as
    # the closed cell above on purpose.
    #
    # Refusing here instead would have been the "uniform" choice and it WEDGES the
    # rail: `task reject` writes the VERIFIER'S feedback into `result` (see the
    # UPDATE in _task_reject_cmd), so after any rejection the row is open and
    # carries someone else's non-empty text — and the maker's next
    # `task done --result=` at iteration 2 is exactly this cell. Uniform refusal
    # would turn the second iteration of every graded task into a refusal, which
    # trains people to reach for --force-result. Appending cannot wedge anything.
    #
    # It also removes the DIVE-2717 class rather than patching it: --append-result
    # was PARSED, accepted and silently INERT here, because the remedy lived inside
    # the closed-row branch. A flag that no-ops in the situation its help text
    # describes is worse than an absent one — an operator reaches for it precisely
    # when they perceive the risk, and a clean OK is affirmative evidence that the
    # protection ran. Making preservation the DEFAULT means the protection no
    # longer depends on remembering a flag whose habit only forms where it works.
    # (--append-result is therefore a no-op here, not an error: it asks for what
    # already happens.)
    if (( force_result )); then
      # Same lossy escape as the closed cell, same audit obligation: the
      # overwritten TEXT, not just its hash.
      _task_store_audit_log "task.force-result-over-open" ok 0 -- \
        "$ident" "open_status=$_cl_st" "overwritten_result=$_cl_prev"
      warn "$ident: --force-result REPLACED a result this OPEN row already carried. The overwritten text is in the audit log (task.force-result-over-open); the board copy is gone (DIVE-2483)."
    else
      # DIVE-2483 iteration 2 (olivia's reject). The gate answer named FOUR
      # conditions; the two expressible as DB-column state shipped, and the two
      # about what the OPERATOR SEES were dropped. Both are here now.
      #
      # CONDITION 2 — DATE THE SEAM. There is no result_by column (that was this
      # row's first blocker), so the seam marker IS the provenance: it is the only
      # thing on the board that says a second writer arrived and when. An undated
      # marker tells a reader that two texts were joined and nothing about the
      # order of events, which is most of what provenance is for.
      local _seam_at; _seam_at=$(date -u '+%Y-%m-%d %H:%M:%SZ')
      result="${_cl_prev}"$'\n\n'"--- appended ${_seam_at} by a later write (DIVE-2483); the text above was already on the row ---"$'\n'"${result}"
      # CONDITION 1 — SAY IT HAPPENED. This is the one the gate answer flagged as
      # "most likely to be dropped as cosmetic", and it was dropped. Without it a
      # bare open-row close prints exactly `ok - <ident> done` — BYTE-IDENTICAL to
      # the output that accompanied the DIVE-2712 wipe. The bytes were rescued and
      # the silence that made their loss undetectable was shipped intact, so an
      # operator cannot tell the fixed behaviour from the defect at the terminal.
      # The byte count is not decoration: it is the cheapest thing that makes the
      # claim falsifiable at a glance — a reader who expected 2.6KB and sees 40
      # knows to look, and one who sees nothing at all never does.
      # DEFERRED, not printed: this sentence asserts a write, and every close
      # guard that can still refuse runs after this point (DIVE-4520 at :234,
      # DIVE-1830's done-before-pr-merged). `ok` prints it if the write happens;
      # a refusal exits through `fail` and it is never said. The claim is the
      # same, and it is now true when it is made.
      defer_write_note "$ident: this row already carried a result and it was PRESERVED, not replaced — ${#_cl_prev} bytes kept above your text, under a dated seam (DIVE-2483). Run '5dive task show $ident' to read both, or '5dive trace $ident' for who wrote the earlier one."
    fi
  fi
  _TASK_GUARDED_RESULT="$result"
}

# _merge_at_close_do <ident> <pr-ref> <grader> <graded-sha> <gh-token> <row-id>
# THE CLOSE-TIME HALF of the DIVE-4137 rail: run the merge primitive, record and
# say WHAT IT ACHIEVED, and hand the caller the re-read pull request state (on
# stdout, `STATE|merged|...`, empty when GitHub could not be re-read) so the gate
# below decides on a measurement rather than on this call's claim.
#
# It is a function, and not the inline block it was until DIVE-4428 iteration 2,
# for one measured reason: the block's correctness is a BRANCH, and a branch
# graded by grepping the source is not graded at all. A mutant that replaced the
# disposition test with `false` — collapsing the enqueue arm into the merge arm,
# which is exactly the defect iteration 1 shipped — passed every source-level arm
# with the strings still intact. The arms over this function execute it.
#
# WHY THE BRANCH EXISTS AT ALL: `_merge_do` achieves one of two different things.
# On a queue-governed base branch it ENQUEUES, and an enqueue is a request the
# queue can still eject; only a merge is on the target branch. Iteration 1 taught
# `task merge` to tell them apart and left THIS caller asserting a landing over a
# queued request — a false operator line and a false audit record. Both callers
# now read the same marker through `_merge_disp_read`.
_merge_at_close_do() {
  local ident="$1" _dref="$2" _am_actor="$3" _am_graded="$4" _ghtok="$5" id="$6"
  local _am_did=""
  if ! _am_did=$(_merge_disp_do "$ident"); then
    warn "$ident: $_dref reads auto-mergeable at the graded sha, but the merge rail refused (DIVE-4137) — see its message above. Nothing changed; this close is refused below exactly as it would have been."
    return 1
  fi
  if [[ "$_am_did" == "already-merged" ]]; then
    # The rail found the pull request ALREADY on the target branch and
    # performed nothing. Audited and said under its own name, because the two
    # arms below both assert that THIS SEAT acted — and crediting a seat with a
    # landing the maintainer made is the same false record DIVE-4428 fixed for
    # the enqueue, one outcome further out. The hold is still retired below: a
    # merged pull request is owed a merge by nobody.
    _task_store_audit_log "task.merge-already-landed" ok 0 -- "$ident" "ref=$_dref grader=$_am_actor graded_sha=${_am_graded:-none}"
    warn "$ident: $_dref was ALREADY MERGED before this close asked — recorded, NO MERGE PERFORMED and no machine account used. Re-reading the merge state now; every gate below still runs on it."
  elif [[ "$_am_did" == "enqueued" ]]; then
    _task_store_audit_log "task.enqueued-at-close" ok 0 -- "$ident" "ref=$_dref grader=$_am_actor graded_sha=${_am_graded:-none}"
    warn "$ident: $_dref was CLEAN at the graded sha ${_am_graded:0:12} with every required check green, so the seat that graded it handed it to the target branch's MERGE QUEUE as the machine account rather than routing the button back to the maker (DIVE-4137). This is NOT a landed merge — the queue lands it or ejects it — so the close still asks the gate's own probe and will refuse until it reads MERGED."
  else
    _task_store_audit_log "task.merged-at-close" ok 0 -- "$ident" "ref=$_dref grader=$_am_actor graded_sha=${_am_graded:-none}"
    warn "$ident: $_dref was CLEAN at the graded sha ${_am_graded:0:12} with every required check green, so the seat that graded it merged it (squash) as the machine account rather than routing the button back to the maker (DIVE-4137). Re-reading the merge state now — every gate below still runs on it."
  fi
  # RE-READ, do not assume. The rail returning 0 is GitHub's answer that it acted;
  # the gate's answer must still come from the gate's own probe, or this would be
  # the one place in the close that accepts on a claim instead of a measurement.
  local _am_re; _am_re=$(_gate_pr_state "$_dref" "$_ghtok" "$(_gate_slug_from_url "$_dref")")
  [[ -n "$_am_re" ]] && printf '%s\n' "$_am_re"
  # The merge owner is retired by a LANDING, never by an enqueue: a row whose
  # pull request is still in the queue is still owed one.
  [[ "$_am_did" == "enqueued" ]] \
    || db "UPDATE tasks SET merge_owner=NULL, merge_hold_reason=NULL WHERE id=${id};" || true
  return 0
}
# DIVE-4520 — THE HINT'S VERB REVOKED THE STANDING OF THE ONLY SEAT THAT COULD
# HAVE MERGED THE ROW, and this is the half that makes the verb safe whatever
# points at it.
#
# On a loop row `task done` is not a close: it takes the maker->verifier routing
# fork below and RE-DELIVERS. On a row that is graded PASS and merely awaiting a
# merge that re-delivery carries no new work — and it still stamps
# handoff_delivered_at=now, which moves the delivery clock past every recorded
# verdict clock. `_TASKS_TFV_SQL`'s DIVE-4357 conjunct then reads the row as a
# delivery the grade did not grade, and `_task_merge_preflight` refuses the seat
# `graded_by` names: the ONE seat the rail would have accepted. Exit 0, no
# warning, and a state strictly worse than before the tap. Measured on
# DIVE-4491 / 5dive-ai/5dive#963, 2026-09-14, by a seat doing exactly what the
# board told it to do.
#
# THE PREDICATE IS THE SHARED ONE. `_TASKS_TFV_SQL` is graded-and-waiting-on-a-
# merge — it already means "graded PASS, bound to a pull request, no live
# reject", and it is what the board renders as `graded->merge:<seat>`. Re-typing
# those conjuncts here would be a second answer to a question the store already
# answers, and the two would drift the first time either moved (DIVE-4357 moved
# one of them once already). So this refusal fires on exactly the rows the board
# paints as merge-pending, by construction.
#
# WHY A REFUSAL AND NOT A SILENT SKIP. A refusal is recoverable: nothing is
# written, the row keeps its standing, and the reader is told the verb that
# works. The exit-0 re-delivery is not recoverable by the seat that ran it — the
# repair needs `graded_by` to re-record its verdict, which is a different seat on
# every row that was graded twice. One trusting tap per seat is the cost.
#
# NOT PLACED INSIDE `_task_route_to_verifier`: that helper is also `task
# deliver`'s funnel, and a maker re-pointing a binding at a NEW pull request is
# delivering something the grade never saw. That is a real delivery and must
# still go through. This guard is about the CLOSE verb re-asserting an unchanged
# pass, so it sits on the close path's forks.
#
# THE ESCAPE IS THE EXISTING ONE. `--force-redeliver=<why>` (DIVE-4144) already
# means "this unchanged re-delivery is correct and here is why"; a second flag
# for the same sentence would only make the audit unable to say which was meant.
#
# ITERATION 2 (main2's reject, DIVE-4520): THE PREDICATE HAS NO NOTION OF MERGE
# STATE, AND THAT IS DELIBERATE — SO THE TEXT HAS TO CARRY IT. `_TASKS_TFV_SQL`
# reads clocks and columns; a row whose pull request merged ten minutes ago still
# satisfies every conjunct, so this fires there too. Probing GitHub from the close
# path to tell the two apart is the one thing DIVE-4137 asks us not to add here,
# and a probe that fails open would make the refusal non-deterministic. So the
# refusal ADDRESSES the already-merged case in words instead: on a landed pull
# request the hand-off to the verifier IS the unchanged re-delivery the escape
# exists for, and there is a second route that stamps no delivery clock at all —
# `task assign <ident> <verifier>`, after which that seat's own close finishes the
# row (the close path is unguarded when verifier == assignee, measured). Naming
# neither is what made the refusal un-followable on the branch the fleet's own
# wake dispatch sends people to.
# DIVE-7120: THE ALREADY-MERGED VERB LEADS. main closed DIVE-7082 and DIVE-7111
# with `task done` right after merging them by hand (2026-10-27 11:18Z) and reported
# re-deliveries; merge-landed was the verb, and it sat at the END of this text,
# after the escape that re-delivers. A hand merge is the case the reader is most
# likely in, so it is named first, and a landed row is told NOT to re-deliver.
_task_done_merge_pending_guard() {
  local id="$1" ident="$2"
  local _mp_pending
  _mp_pending=$(db "SELECT COUNT(*) FROM tasks WHERE id=${id} AND ${_TASKS_TFV_SQL};" 2>/dev/null || printf 0)
  [[ "$_mp_pending" == "1" ]] || return 0
  local _mp_owner _mp_dref _mp_vfier
  _mp_owner=$(db "SELECT COALESCE(NULLIF(graded_by,''),'') FROM tasks WHERE id=${id};" 2>/dev/null || printf '')
  _mp_dref=$(db "SELECT COALESCE(delivery_ref,'') FROM tasks WHERE id=${id};" 2>/dev/null || printf '')
  # The hand-over target, read from the row's own verifier column — never from the
  # caller, and never `graded_by`: on the DIVE-4491 shape a TEMP grader holds the
  # merge while the loop's verifier is a different seat, and it is the loop's
  # verifier that can close the row.
  _mp_vfier=$(db "SELECT COALESCE(NULLIF(verifier,''),'') FROM tasks WHERE id=${id};" 2>/dev/null || printf '')
  if [[ -n "${_TASK_REDELIVER_FORCE_REASON:-}" ]]; then
    # DIVE-4520 iteration 2: the cost is stated CONDITIONALLY, because it is
    # conditional. On a pull request that has already landed there is no merge
    # left to hold standing for, and a warn that asserts a loss anyway argues
    # against the escape exactly where the escape is the right answer.
    warn "$ident: re-delivering a row that is graded and awaiting a merge (--force-redeliver, DIVE-4520) — '${_TASK_REDELIVER_FORCE_REASON}'. This stamps a new delivery clock. If ${_mp_dref:-the bound pull request} has NOT merged yet, that costs ${_mp_owner:-the grading seat} its merge standing on it until it re-records its verdict; if it has already merged, the standing is already spent and the new clock is the only effect."
    return 0
  fi
  policy_refuse "$E_CONFLICT" done-redelivers-a-graded-merge DIVE-4520 "$ident" \
    "$ident is graded PASS and waiting on a MERGE, not on another delivery — REFUSED, and nothing was written (DIVE-4520). If ${_mp_dref:-the bound pull request} has ALREADY MERGED, the verb is \`5dive task merge-landed $ident\` (DIVE-4654): it records the landing the forge reports, takes the row out of the merging stage and hands it to '${_mp_vfier:-the seat in the verifier column}', whose own close finishes the row. It merges nothing, needs no credential, and refuses if the pull request has not landed. Do not re-deliver a landed row: its merge standing is already spent, so a re-delivery buys nothing and only stamps a new delivery clock (\`5dive task assign $ident ${_mp_vfier:-the seat in the verifier column}\` is the other route, and it writes no clock either). If it has NOT merged yet, nobody needs to act: the merge tick merges it within minutes once it is green and clean at the graded sha (DIVE-7120), or '${_mp_owner:-the seat named in graded_by}' runs \`5dive task merge $ident\`. A \`task done\` here would re-deliver and strip '${_mp_owner:-the grading seat}' of the merge standing the rail needs. If the work CHANGED since that grade, re-point the binding — \`task deliver $ident --pr=<url>\` — which is a delivery the grade has not seen and is allowed. To re-assert an unchanged pass on purpose, say why (audited): '--force-redeliver=\"<why>\"'."
}
_task_status_cmd() {
  local newstatus="$1" extra="$2" verb="$3"; shift 3
  tasks_db_init
  local _TASK_CLOSE_EMPTY=0   # DIVE-9171 --empty
  local _TASK_CHECK_CMD_GIVEN=""   # DIVE-11187 --check-cmd
  local _TASK_STOP_SCHEDULE_REASON=""   # DIVE-11163 --stop-schedule
  local result="" want_result=0 notify=0 no_preflight=0 force_merge_gate=0 keep_wt=0 no_graded_sha=0
  local no_pr=0                          # DIVE-2096: "this close REPORTS ON a PR, it delivers none"
  local from_connector=0 _TASK_CLOSE_VIA_CONNECTOR=0   # DIVE-10059
  local append_result=0 force_result=0   # DIVE-2464
  # DIVE-1955 (review, Marcus): every reason the merge-gate could NOT reach an answer,
  # accumulated so the close can be stamped UNVERIFIED in the DURABLE RECORD. A stderr
  # warn and an audit row are necessary and not sufficient: the task row is what a
  # reader sees months later, and a clean-looking row is a verdict the gate never made.
  # Same rule we shipped in DIVE-1869 — a check that could not reach its answer must
  # not render as one. Blocking nothing is fine; blessing by silence is not.
  local _mg_unverified=""
  # DIVE-3458: the foreign-delivery record. Separate from _mg_unverified on
  # purpose — UNVERIFIED means "we could not check"; this means "we checked, and
  # the merge is not ours to make". Collapsing them would put a scare-mark on a
  # close that is exactly as complete as it will ever be.
  local _mg_foreign=""
  # ...and whether the gate had ANY subject to verify in the first place. See
  # _gate_text_names_a_ref: an unverified reason only earns a mark on the record when
  # something was actually pending verification.
  local _mg_had_subject=0
  # DIVE-2627: which flag supplied the result (see _read_prose_file).
  local result_src=""
  local -a positional=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      # DIVE-4144: _TASK_RAW_RESULT is the text AS SUPPLIED, captured before the
      # DIVE-2483 result guard merges it with whatever the row already carried.
      # The identical-redeliver guard cannot use the merged value; see
      # _task_route_to_verifier for the measurement that forced this.
      --result=*)     _prose_flag_dupe --result "$result_src"; result="${1#*=}"; want_result=1; result_src="--result"; _TASK_RAW_RESULT="$result" ;;
      # DIVE-2627: the result read VERBATIM from a file. `--result` is the widest
      # site in the class (32 call sites on origin/main @ 2e0e876) and it is the
      # permanent close record the dashboard and the task's creator read.
      --result-file=*) _prose_flag_dupe --result-file "$result_src"
                       _read_prose_file --result-file "${1#*=}"
                       result="$_PROSE_FILE_VALUE"; want_result=1; result_src="--result-file"
                       _TASK_RAW_RESULT="$result" ;;   # DIVE-4144
      --notify)       notify=1 ;;
      --no-preflight) no_preflight=1 ;;
      --force-merge-gate) force_merge_gate=1 ;;  # DIVE-1835: audited escape from the mandatory auto-detect gate
      # DIVE-2096: the NAMED opt-out for DIVE-1965's reports-on category. Distinct
      # from --force-merge-gate on purpose: that one overrides a gate that RAN and
      # disagreed; this one ASSERTS a fact about the close ("no PR is mine to bind"),
      # which is a claim the operator can be held to and the audit row records.
      --no-pr)        no_pr=1 ;;
      # DIVE-2940: the declared escape from the graded-sha PRE-CLOSE refusal below.
      # Deliberately NOT folded into --force-merge-gate: that flag escapes a gate
      # that RAN and disagreed (a sha mismatch, a red merge), and this one escapes
      # a gate that could not run at all for want of an operand. Same distinction
      # DIVE-2318 draws between "answered no" and "never asked", and a shared flag
      # would make the audit row unable to say which of the two a closer overrode.
      --no-graded-sha) no_graded_sha=1 ;;
      # DIVE-1967: opt OUT of the node_modules reclaim a close performs (you are
      # about to reuse the worktree and do not want to pay for another npm ci).
      --keep-worktree) keep_wt=1 ;;
      # DIVE-2464: the two sanctioned answers to the already-closed-row refusal
      # below. --append-result is the COMMON legitimate case (a second closer
      # adds their half); --force-result is the rare "the prior text was wrong"
      # replace, and it is audited because it is the only lossy one.
      --append-result) append_result=1 ;;
      # DIVE-9171: a run of a scheduled job that ran and had nothing for the
      # owner. Two in a row on a loop that messages its owner tell the owner,
      # in one line, that it may be broken (src/task/heal.sh).
      --empty)         _TASK_CLOSE_EMPTY=1 ;;
      --force-result)  force_result=1 ;;
      # DIVE-11187: the row's stored check, given back word for word by a closer
      # who read it. Read by _task_stored_check_at_close.
      --check-cmd=*)   _TASK_CHECK_CMD_GIVEN="${1#*=}" ;;
      # DIVE-4144: see _task_route_to_verifier. Accepted on the close verbs
      # because `task done` is the verb a maker actually re-delivers with.
      --force-redeliver=*) _TASK_REDELIVER_FORCE_REASON="${1#*=}" ;;
      --force-redeliver)   fail "$E_USAGE" "--force-redeliver needs a reason: --force-redeliver=\"<why the unchanged re-delivery is correct>\" (DIVE-4144)" ;;
      # DIVE-4576: `task done` on a bound row IS a delivery, so it meets the same
      # evidence rail and carries the same audited exit. Parsed here rather than
      # rejected as an unknown flag, which is what a maker who just read the
      # refusal would otherwise hit.
      --force-unevidenced=*) _TASK_EVIDENCE_WAIVER="${1#*=}" ;;
      --force-unevidenced)   fail "$E_USAGE" "--force-unevidenced needs a reason: --force-unevidenced=\"<why this delivery has no such evidence to give>\" (DIVE-4576)" ;;
      # DIVE-10059: the owner's AI assistant answering through the hosted tools
      # (the API runs this). Only `connector` is a valid value.
      --from=connector) from_connector=1 ;;
      # DIVE-11163: the template's own assignee stopping its schedule on purpose.
      --stop-schedule=*) _TASK_STOP_SCHEDULE_REASON="${1#*=}" ;;
      --stop-schedule)   fail "$E_USAGE" "--stop-schedule needs a reason: --stop-schedule=\"<why this schedule should stop>\" (DIVE-11163)" ;;
      --)         shift; positional+=("$@"); break ;;
      -*)         fail "$E_USAGE" "unknown flag: $1" ;;
      *)          positional+=("$1") ;;
    esac
    shift
  done
  [[ ${#positional[@]} -gt 0 ]] || fail "$E_USAGE" "usage: 5dive task $verb <id|TASK-N> [--result=<text>] [--notify]"
  resolve_task_id "${positional[0]}"; local id="$RESOLVED_TASK_ID" ident="$RESOLVED_TASK_IDENT"
  # DIVE-10059: `--from=connector` closes ONLY a row assigned to the owner's AI
  # assistant. The API checks this too; this is the second wall. Without it a
  # connector could close an agent's own work as done past its grader
  # (community/wiki/a-remote-agent-may-see-and-steer-the-team-but-never-clear-its-gates.md).
  if (( from_connector )); then
    [[ "$verb" == "done" ]] || fail "$E_USAGE" "--from=connector goes with task done"
    local _fc_asg; _fc_asg=$(db "SELECT COALESCE(assignee,'') FROM tasks WHERE id=${id};" 2>/dev/null || true)
    if ! declare -F _task_is_assistant >/dev/null 2>&1 || ! _task_is_assistant "$_fc_asg"; then
      policy_refuse "$E_CONFLICT" done-from-connector-not-assistant DIVE-10059 "$ident" \
        "$ident is not assigned to the owner's AI assistant (assignee: ${_fc_asg:-nobody}), so the assistant cannot close it. It can add a note instead."
    fi
    (( want_result )) || fail "$E_USAGE" "--from=connector needs the answer: --result=<text>"
    # The answer reports on the question; it delivers no pull request, so the
    # PR/branch merge gates have nothing to measure (DIVE-2096's --no-pr).
    no_pr=1
    _TASK_CLOSE_VIA_CONNECTOR=1
  fi
  if [[ "${_TASK_CLOSE_EMPTY:-0}" == "1" ]]; then
    [[ "$verb" == "done" ]] || fail "$E_USAGE" "--empty goes with task done: a run that ran and found nothing for your owner"
    [[ "$(db "SELECT COUNT(*) FROM tasks WHERE id=${id} AND from_template_id IS NOT NULL;")" == "1" ]] \
      || fail "$E_VALIDATION" "--empty is for a run of a scheduled job; ${ident} is not one"
    if (( ! want_result )); then
      result="Ran; found nothing new for the owner."; want_result=1; result_src="--result"; _TASK_RAW_RESULT="$result"
    fi
    _loop_pref_set "loop.empty.run.${ident}" 1
  fi
  # DIVE-2179: `task done` on a live, unacknowledged handoff must stamp the SAME
  # ack the DIVE-1378 `start` block stamps below — even when this `done` is about
  # to be REFUSED further down (DIVE-2464/DIVE-477/DIVE-2007/DIVE-555, or the
  # DIVE-1830/DIVE-1835 merge gate). The ack means "the verifier attempted to
  # grade this", not "the close succeeded". `start`'s ack can defer its write into
  # `extra` because nothing after it in the `start` path refuses; `done` has no
  # such guarantee — every refusal below goes through policy_refuse -> fail,
  # which exits immediately, so anything only staged in `extra` never reaches the
  # final UPDATE. A verifier who runs `done` straight (skipping `start`) against
  # an unmerged PR/branch binding gets structurally refused by the merge gate,
  # and without this, handoff_ack_at stays NULL forever — the heartbeat stall
  # sweep (_hb_stall_sweep, src/cmd_heartbeat.sh) then nags them forever with two
  # dead-end remedies: `done` is the very thing just refused, and `reject` would
  # write a false FAIL over work the verifier meant to grade PASS. So this write
  # is immediate and separately committed, not deferred, and placed as early in
  # the `done` path as the resolved id allows. Same predicate as the `start` ack
  # below, plus excluding an already-closed row (a `done`/`cancel` can land here
  # on a closed task where there is nothing live left to ack). COALESCE keeps
  # repeat attempts idempotent.
  if [[ "$verb" == "done" ]]; then
    local _done_ack_actor; _done_ack_actor=$(task_actor)
    db "UPDATE tasks SET handoff_ack_at=COALESCE(handoff_ack_at, datetime('now'))
        WHERE id=${id}
          AND maker_agent IS NOT NULL
          AND assignee=verifier
          AND assignee=$(sqlq "$_done_ack_actor")
          AND handoff_ack_at IS NULL
          AND status NOT IN ('done','cancelled');"
  fi
  # DIVE-11163: a recurring TEMPLATE closed by `done`, or by its own assignee,
  # stops its schedule with no signal. Measured on chill-gorge: a body edit woke
  # the assignee on the template, the body said "end this row", the seat ran
  # `task done <template>`, and the next day's run never fired; only an outside
  # alarm noticed. A template is never "done" (it does no work, its instances
  # do), so `done` is refused for everyone. `cancel` stays the stop lever
  # (DIVE-2055), but the assignee is the seat the template's own text talks to,
  # so its cancel needs the stated intent --stop-schedule=<why>. The filer, or
  # any other seat, cancels as before. Open templates only: a re-close of a
  # closed one keeps its existing behaviour.
  if [[ "$verb" == "done" || "$verb" == "cancel" ]]; then
    local _rt_row _rt_kind _rt_st _rt_asg _rt_by
    _rt_row=$(db "SELECT COALESCE(kind,'')||x'1f'||COALESCE(status,'')||x'1f'||COALESCE(assignee,'')||x'1f'||COALESCE(created_by,'') FROM tasks WHERE id=${id};" 2>/dev/null || true)
    IFS=$'\x1f' read -r _rt_kind _rt_st _rt_asg _rt_by <<<"$_rt_row"
    if [[ "$_rt_kind" == "recurring" && "$_rt_st" != "done" && "$_rt_st" != "cancelled" ]]; then
      local _rt_inst
      _rt_inst=$(db "SELECT ident FROM tasks WHERE from_template_id=${id} AND status NOT IN ('done','cancelled') ORDER BY id DESC LIMIT 1;" 2>/dev/null || true)
      local _rt_close="close the run it fired instead${_rt_inst:+ (${_rt_inst})}"
      if [[ "$verb" == "done" ]]; then
        policy_refuse "$E_CONFLICT" done-on-recurring-template DIVE-11163 "$ident" \
          "$ident is a recurring TEMPLATE, not a run: closing it would stop its schedule and no later run would fire. To finish today's work, ${_rt_close}. To stop the schedule on purpose: 5dive task cancel $ident --result=\"<why>\""
      fi
      local _rt_actor; _rt_actor=$(task_actor "")
      if [[ -n "$_rt_asg" && "$_rt_actor" == "$_rt_asg" && "$_rt_actor" != "$_rt_by" \
            && -z "${_TASK_STOP_SCHEDULE_REASON:-}" ]]; then
        policy_refuse "$E_CONFLICT" cancel-recurring-template-by-assignee DIVE-11163 "$ident" \
          "$ident is a recurring TEMPLATE you run, filed by ${_rt_by:-someone else}: cancelling it stops its schedule for good. To end today's work, ${_rt_close}. To stop the schedule on purpose: 5dive task cancel $ident --result=\"<why>\" --stop-schedule=\"<why>\""
      fi
      if [[ -n "${_TASK_STOP_SCHEDULE_REASON:-}" ]]; then
        _task_store_audit_log "task cancel" "ok" 0 -- \
          "task=$ident" "actor=$_rt_actor" "stop_schedule=$_TASK_STOP_SCHEDULE_REASON" 2>/dev/null || true
      fi
    fi
  fi
  # DIVE-2059: 'task start' on a recurring TEMPLATE was never meaningful — it
  # sets status='in_progress', and post-DIVE-2055 the materializer's fire
  # predicate requires status='todo', so this silently retired the template's
  # schedule (no error, no output) and dropped it from the default
  # `task ls --recurring` listing too (same live predicate). cancel/block/park
  # on a template ARE the real, intentional stop levers (that's the DIVE-2055
  # fix) and must keep working — this refuses ONLY the meaningless 'start' verb.
  if [[ "$verb" == "start" ]]; then
    local _tpl_kind; _tpl_kind=$(db "SELECT kind FROM tasks WHERE id=${id};")
    if [[ "$_tpl_kind" == "recurring" ]]; then
      policy_refuse "$E_CONFLICT" start-on-recurring-template DIVE-2059 "$ident" "$ident is a recurring TEMPLATE, not a worked task — start the instance it fired, or 'task cancel $ident' to stop it"
    fi
    # DIVE-2113: `task start` silently REOPENED a closed, graded task for ANY
    # actor — neither maker nor verifier. Measured on an isolated fixture:
    # status done -> in_progress, rc=0, and the ONLY output was an advisory warn
    # about the assignee. The result survived (milder than the DIVE-2112 reject
    # bug, which destroyed it), but the grade then described a task the board
    # showed as OPEN.
    #
    # Worse than first recorded, and measured here rather than assumed: done_at
    # is NOT cleared, so the row lands in_progress WHILE STILL CARRYING a
    # done_at — internally contradictory, and any reader or query keying off
    # done_at disagrees with the one keying off status.
    #
    # Same family as DIVE-2112: a writer landing on a closed task with no status
    # check. Measured CLEAN in the same sweep, recorded so nobody re-audits:
    # block (rc=2), unblock (rc=0), unpark (rc=0), deliver (rc=2) — none mutated
    # status or result on a closed task.
    #
    # NO ALTERNATIVE VERB IS NAMED IN THE REFUSAL, DELIBERATELY. A refusal that
    # enumerates exits publishes a route around itself, and each named verb
    # inherits an obligation it was never audited for — that is exactly how
    # DIVE-2067 happened, where `task done`'s refusal pointed at an unguarded
    # `task verify --cmd` and a landed verifier ACK was replaced 39 seconds
    # later. See community/wiki/a-guard-advertises-its-own-bypass.md. A reopen
    # path exists in the code, but it is not audited as an entry point to a
    # CLOSED row, so this refusal will not advertise it.
    local _cs _cd
    _cs=$(db "SELECT status FROM tasks WHERE id=${id};")
    if [[ "$_cs" == "done" || "$_cs" == "cancelled" ]]; then
      _cd=$(db "SELECT COALESCE(done_at,'unknown') FROM tasks WHERE id=${id};")
      policy_refuse "$E_CONFLICT" start-on-closed-task DIVE-2113 "$ident" "$ident is CLOSED (${_cs}, closed ${_cd}) — reopening it here would leave done_at set and contradict the board"
    fi
    # DIVE-2317: status='blocked' is only a reason to refuse while the edge is
    # still live. The cascade normally flips a dependent back to todo when its
    # last blocker closes, but stale blocked statuses can exist; refusing those
    # would strand otherwise-actionable work. Conversely, starting a row with an
    # OPEN blocker leaves the edge in place while changing only the status, so
    # the board and dependency graph immediately disagree. Name one deterministic
    # live blocker so the refusal is evidence, not a generic state assertion.
    if [[ "$_cs" == "blocked" ]]; then
      local _start_ob _start_obi _start_obs
      _start_ob=$(_task_live_blocker "$id")
      if [[ -n "$_start_ob" ]]; then
        _start_obi="${_start_ob%%|*}"; _start_obs="${_start_ob#*|}"
        policy_refuse "$E_CONFLICT" start-on-open-blocker DIVE-2317 "$ident" "$ident is BLOCKED by open task ${_start_obi} (status='${_start_obs}') — 'task start' would silently set this row to in_progress while its live blocked_by edge remains, so the status and dependency graph would contradict each other. It becomes startable when every blocker is done or cancelled; a stale status='blocked' with no open blocker is deliberately allowed (DIVE-2317)."
      fi
    fi
    # DIVE-2510: `task start` was the LAST status writer with no delivered-loop
    # guard. `task done` refuses a non-verifier over a live delivery (DIVE-2007),
    # `task reject` refuses the maker (DIVE-2112), `task start` refuses a closed
    # row (DIVE-2113) — but a delivered row could still be re-claimed by its own
    # maker, and the /goal prompt instructs exactly that ("claim it with
    # `task start`"). So the documented workflow walks a maker into it: any
    # delivered row a goal is re-issued over gets silently taken back out of the
    # delivered shape by an agent following instructions correctly.
    #
    # THE HARM IS A MISREPRESENTED STATE. Measured on an isolated fixture, not
    # inferred, and scoped narrowly on purpose because the exact scope is what
    # the reader needs:
    #   * status flips todo -> in_progress, and started_at (which the handoff set
    #     to NULL) is re-stamped with the re-claim time. That is the whole write.
    #   * `task show` keeps printing `handoff: delivered (awaiting verifier ACK)`
    #     throughout — the render keys on `assignee=verifier AND status NOT IN
    #     ('done','cancelled')`, and in_progress passes that. `task reject` is
    #     what moves assignee back to the maker and (correctly) drops the line.
    # So the board shows in_progress on a row nobody is working — it is sitting
    # in the verifier's queue — and `status='todo' AND assignee=verifier`, the
    # predicate the delivered state is documented as, stops matching. A false
    # record either way, which is reason enough to refuse.
    #
    # DO NOT go looking for cleared delivery columns; there are none, and a
    # reading of this rail that expects them is wrong at the schema level.
    # A maker→verifier handoff returns before the merge-gate, so on a loop
    # delivered by `task done` these columns are NULL and always were. The two
    # writers — explicit `task deliver --pr=` and DIVE-2316's later merge-gate
    # discovery write — are both unreachable on this early-return path.
    # `handoff_ack_at` is set to NULL by
    # _task_route_to_verifier as PART of delivering. All three are therefore NULL
    # *while the row is legitimately delivered*, which is why observing them NULL
    # after a stray `task start` says nothing about that start. T6 of the harness
    # measures the columns a loop delivery actually populates
    # (handoff_delivered_at, maker_agent, iteration, result) and pins that they
    # are untouched, rather than restating survival of columns that were never
    # set — a "survives" claim over a NULL column is vacuously true and misleads.
    #
    # Keyed on the ACTOR, exactly like DIVE-2007, not on who the row is assigned
    # to: delivery flips assignee TO the verifier, so an assignee test would read
    # the maker's re-claim as a stranger's. The verifier's own start is the
    # DIVE-1378 ACK further down and is excluded HERE by the actor comparison —
    # the SQL only yields a verifier name when that verifier is not the caller.
    # `cli` is task_actor's "could not attribute this invocation" sentinel
    # (non-agent user, root cron, CI) and is EXEMPT for the same reason DIVE-2007
    # exempts it — the threat model is a resolvable agent re-claiming its own
    # delivery, and CI is where an over-broad version of that guard breaks
    # unrelated harnesses.
    #
    # NOT an iteration fix, and it was proposed as one — measured instead of
    # assumed, see T7. A maker's re-claim cannot inflate `iteration`: the only
    # writer is _task_route_to_verifier, reached only by a `task done` that was
    # NOT refused, and DIVE-2007 refuses the maker's done whatever status a stray
    # start left behind. A climbing iteration on a delivered row means real
    # reject/re-deliver cycles (or the exempt `cli`/verifier actor), not this bug.
    #
    # Placed BEFORE _task_start_preflight, alongside the DIVE-2059 and DIVE-2113
    # refusals, so a start that is going to be refused does not first print three
    # advisory heads-up warnings about work it will not be allowed to do.
    local _sd_actor; _sd_actor=$(task_actor)
    local _sd_vfier _sd_maker _sd_iter
    IFS='|' read -r _sd_vfier _sd_maker _sd_iter <<<"$(db "SELECT
            CASE WHEN maker_agent IS NOT NULL AND verifier IS NOT NULL
                      AND assignee=verifier AND verifier IS NOT $(sqlq "$_sd_actor")
                      AND handoff_ack_at IS NULL
                      AND status NOT IN ('done','cancelled')
                 THEN verifier ELSE '' END
            ||'|'||COALESCE(maker_agent,'')||'|'||COALESCE(iteration,0)
          FROM tasks WHERE id=${id};")"
    if [[ -n "$_sd_vfier" && "$_sd_actor" != "cli" ]]; then
        policy_refuse "$E_CONFLICT" start-over-delivered-loop DIVE-2510 "$ident" \
          "$ident is DELIVERED to verifier '${_sd_vfier}' (iteration ${_sd_iter}, maker '${_sd_maker}') and has NOT been graded — a 'task start' from '${_sd_actor}' would flip it to in_progress, so the board would show someone working a row that is actually sitting in '${_sd_vfier}''s review queue, and the delivered predicate (status='todo' AND assignee=verifier) would stop matching it. Nothing is yours to claim here until it comes back: '${_sd_vfier}' either closes it or bounces it with '5dive task reject $ident --feedback="FINDING/FIX/VERIFY"' — that bounce reassigns it to you and 'task start' works again. If you have a CORRECTION to the delivery, send it to '${_sd_vfier}' (5dive agent send ${_sd_vfier} \"...\") rather than taking the row back."
    fi
  fi
  # DIVE-1375: fail-loud preflight — surface identity/auth/repo gaps at `start`
  # BEFORE the agent burns a turn discovering them mid-task. Advisory only
  # (never blocks the start); runs from the caller's cwd.
  if [[ "$verb" == "start" && $no_preflight -eq 0 ]]; then
    _task_start_preflight "$id" "$ident" "$(task_actor)" || true
  fi
  # DIVE-1378: `task start` is the receiver-emitted ACK for a verifier handoff.
  # Record it only when the ACTOR is the currently assigned verifier. Delivery
  # alone, or a third party forcing status=in_progress, must never claim that
  # review is running. COALESCE makes repeat starts idempotent.
  local handoff_ack="" handoff_ack_at=""
  if [[ "$verb" == "start" ]]; then
    local _start_actor; _start_actor=$(task_actor)
    if [[ "$(db "SELECT CASE WHEN maker_agent IS NOT NULL
                                  AND assignee=verifier
                                  AND assignee=$(sqlq "$_start_actor")
                                  AND handoff_ack_at IS NULL
                               THEN 1 ELSE 0 END
                         FROM tasks WHERE id=${id};")" == "1" ]]; then
      handoff_ack="reviewing"
      extra+=", handoff_ack_at=COALESCE(handoff_ack_at, datetime('now'))"
    fi
  fi
  # DIVE-2464: a close landing on an ALREADY-CLOSED row silently REPLACED its
  # result. Hit live 2026-07-30 21:11 on DIVE-2451 — main2 closed at 21:08:59,
  # main ran `task done --result=...` at 21:11:43, and the verb accepted it,
  # overwrote the result column, printed nothing, exited 0. The prior record was
  # gone from the board.
  #
  # WHY THE LEDGER DOES NOT COVER THIS: `5dive trace` shows both task.done events
  # with an authority envelope and an `out:` field — but that field is a sha256 OF
  # the result, not the text. It proves the record changed and cannot restore it.
  # An integrity hash is not a backup. What actually recovered DIVE-2451 was a
  # /var/lib/5dive/tasks-backups/ snapshot that happened to fall between the two
  # writes (5-minute cadence, 3-minute window) — luck about a cron, not a path.
  #
  # WHY THE CHECK HAS TO LIVE IN THE VERB: "read the status first" does not work.
  # The overwriting invocation PRINTED the row's status in the same call as the
  # write, so the read could not gate anything. A check that cannot stop the
  # action is decoration.
  #
  # This is DIVE-2067 rec 1, ported to the verb that was left unguarded. DIVE-2067
  # fixed the same clobber in `task verify` (verify-over-closed refusal + the
  # preserve-by-appending fallback further down that function); `task done` kept
  # the destructive behaviour, and the DIVE-2007 guard above explicitly falls
  # THROUGH for closed rows ("a repeat done stays idempotent") — true of the
  # status write, false of the result write.
  #
  # SCOPE, deliberately narrow so nothing idempotent regresses:
  #   * only a close verb (done/cancel) landing on status done|cancelled;
  #   * only when --result= was actually PASSED (a bare re-close writes no result);
  #   * only when the stored result is NON-EMPTY (nothing to destroy otherwise);
  #   * only when the new text DIFFERS (a replay with identical text is a no-op).
  # Everything else keeps working exactly as before.
  #
  # PLACEMENT IS PART OF THE FIX, and the first version of this change got it
  # wrong in a way worth recording. This block originally sat BELOW the DIVE-477
  # verifier-routing branch, which `return`s early — so on any row where
  # `verifier` is set and differs from `assignee` the guard was never reached,
  # `_task_route_to_verifier` performed its own unconditional
  # `(( want_result )) && set_result=`, and the clobber survived untouched on that
  # shape. The scope list above then read as sufficient while an unstated fourth
  # condition ("...and the row does not route to a distinct verifier") was doing
  # real work. Caught in review by main, measured on a clean detached worktree
  # rather than argued.
  #
  # TWO CHANGES ANSWER IT, and their division of labour was MEASURED by mutating
  # each independently rather than inferred — the result is not what either of us
  # expected:
  #   * this block moved ABOVE the routing branch;
  #   * a closed row additionally stopped from routing at all (note there).
  # Mutation A (exclusion removed, placement kept): the routed-shape arms stay
  # GREEN, the resurrection arms RED. Mutation B (placement reverted, exclusion
  # kept): EVERYTHING stays green. So the exclusion SUBSUMES the ordering for the
  # result clobber and the ordering is redundant given it — no test arm pins this
  # block's position, and a future refactor could move it back down with no red.
  # Kept anyway as defence-in-depth: it is the only thing left standing if the
  # exclusion is relaxed, and a closed row not routing is right on its own merits.
  # Written down rather than sold as belt-and-braces coverage, because the first
  # version of this change asserted coverage it had not measured and that is the
  # entire reason it came back.
  #
  # The resurrection is a genuinely SEPARATE harm, not a second symptom of this
  # one: it fires on a BARE re-close where there is no result to protect and this
  # block correctly stays silent. Ordering alone does not reach it.
  #
  # NOT FIXED HERE, named so none of it is mistaken for covered:
  #   * (CLOSED by DIVE-2476: `task deliver --result=` clobbered a closed row the
  #     same way — main's probe P4. It now consults the SAME guard, extracted above,
  #     and consults it BEFORE it stamps delivery_ref. Still open on that verb, and
  #     measured: a BARE `task deliver` with no --result= re-stamps delivery_ref and
  #     delivered_at on a closed row, and on a closed row carrying a distinct
  #     verifier it still ROUTES — resurrecting it to 'todo' — the shape DIVE-2464
  #     iter 2 excluded on the `task done` rail only. Both live in the no-result
  #     population this guard is blind to by construction, so neither is covered.)
  #   * `_task_route_to_verifier` still writes unconditionally over an OPEN row's
  #     existing result — a different population than this ticket measured;
  #   * a BARE re-close still REFRESHES done_at (both close verbs pass
  #     `done_at=datetime('now')` unconditionally), measured: 2026-07-30 21:08:59
  #     -> now. Pre-existing on the non-routed shape and unchanged by this ticket;
  #     NEW on the routed shape only because the exclusion above now lets it fall
  #     through here instead of resurrecting the row, which is strictly the better
  #     of the two. It matters slightly more than it looks, because the refusal
  #     message quotes done_at as evidence of who closed when — so the honest fix
  #     is `COALESCE(done_at, datetime('now'))` at the two call sites, which is a
  #     change to EVERY close and therefore its own row (DIVE-2477), not a rider
  #     on this one.
  #
  # The general lesson, since it is this ticket's own defect wearing a different
  # hat: a guard's scope is bounded by every early `return` above it, and "the
  # other rail handles that shape" is a claim about a GUARD when the thing above
  # you may be a different WRITE PATH. Enumerate the writers, do not reason from
  # the neighbouring comment.
  #
  # The refusal names the row's recorded holders and the close timestamp, not the
  # invoking actor of the earlier write — the tasks row does not store that. The
  # actor lives in the audit trail, so the message sends the reader to `5dive
  # trace` for it rather than implying the row knows.
  # DIVE-5729: a hired team's kickoff is answered with the owner's yes or no, not
  # closed. Closing it here would release every held goal and loop through the
  # cascade (a `cancel` meant as "no" would START the team), so it is refused
  # while it still holds rows. `team start`/`team decline` empty it first.
  if [[ "$verb" == "done" || "$verb" == "cancel" ]]; then
    local _ko_held; _ko_held=$(_task_team_kickoff_holds "$id")
    if [[ "$_ko_held" != "0" ]]; then
      local _ko_lead; _ko_lead=$(db "SELECT COALESCE(assignee,'') FROM tasks WHERE id=${id};")
      fail "$E_VALIDATION" "$ident is a team kickoff still holding ${_ko_held} goal(s)/job(s) for the owner's answer — 'task ${verb}' would start them all. Answer it instead: 5dive team start ${_ko_lead} [--skip=<TASK-N>,...] (owner said yes), 5dive team decline ${_ko_lead} (owner said no), or wait: 5dive task park $ident --wake=+3d"
    fi
  fi
  if [[ "$verb" == "done" || "$verb" == "cancel" ]] && (( want_result )); then
    _task_guard_result_over_closed "$id" "$ident" "$verb" "$result" "$append_result" "$force_result"
    result="$_TASK_GUARDED_RESULT"
  fi
  # DIVE-2835: a result that NAMES a version is making a claim about a DEPLOYED
  # artifact — compare it to the one this host runs. Placed BEFORE the DIVE-477
  # routing below on purpose: a maker's `task done` that delivers rather than
  # closes carries exactly the same claim, and the moment to check it is the
  # moment it is written, not the moment someone later re-reads it.
  [[ "$verb" == "done" ]] && devteam_loaded && _gate_version_vs_installed "$ident" done "$result"
  # DIVE-6938: grading, PR delivery and the merge gate below are the devteam
  # plugin's. On a box without it a row with no bound pull request closes as an
  # ordinary close (no verifier round, no merge gate), and a row WITH one refuses:
  # closing it means answering whether that PR merged, which nothing here can.
  if [[ "$verb" == "done" ]] && ! devteam_loaded; then
    local _nd_st _nd_dref
    _nd_st=$(db "SELECT COALESCE(status,'') FROM tasks WHERE id=${id};")
    _nd_dref=$(db "SELECT COALESCE(delivery_ref,'') FROM tasks WHERE id=${id};")
    if [[ -n "$_nd_dref" && "$_nd_st" != "done" && "$_nd_st" != "cancelled" ]]; then
      devteam_refuse "closing $ident, which has a bound pull request ($_nd_dref),"
    fi
  fi
  # DIVE-477: maker→verifier routing. A `task done` on a task that carries a
  # `verifier` distinct from its current assignee is NOT a close — it's a handoff.
  # The maker is claiming the work is ready; the verifier must grade it before the
  # task can close (writer != grader). Route it to the verifier and let the
  # heartbeat wake them on the next tick; the verifier closes it for real (its own
  # `task done`, where verifier==assignee, falls through to a normal close) or
  # rejects it (`task reject` → bounce back to the maker). Opt-in: ordinary tasks
  # (verifier NULL) and the verifier's own close are untouched.
  if [[ "$verb" == "done" ]]; then
    local _vfier _asignee _route_st
    _vfier=$(db "SELECT COALESCE(verifier,'')  FROM tasks WHERE id=${id};")
    _asignee=$(db "SELECT COALESCE(assignee,'') FROM tasks WHERE id=${id};")
    # DIVE-2464 (review, main): a row that is ALREADY CLOSED must not route. The
    # routing predicate is purely positional (`verifier != assignee`) and never
    # read status, so a second `task done` on a closed handoff row was routed
    # again — and `_task_route_to_verifier` sets status='todo', so the close was
    # RESURRECTED and re-delivered. Measured on a closed row with verifier='main',
    # assignee='olivia': status done -> todo, rc=0, and (before the guard above
    # moved ahead of this branch) the result destroyed on the way through.
    #
    # This is the SECOND harm on the path and it is not the result clobber: it
    # fires on a BARE re-close too, where there is no result to protect and the
    # DIVE-2464 guard above correctly stays silent. So ordering alone does not
    # cover it and this condition is doing separate work — stated because the
    # first version of this change asserted coverage it did not have, which is
    # what the review caught.
    #
    # Falling through (rather than refusing) is deliberate: the normal close path
    # below is idempotent on an already-closed row, so a bare repeat `task done`
    # keeps its long-standing rc=0 no-op behaviour instead of newly erroring.
    _route_st=$(db "SELECT COALESCE(status,'') FROM tasks WHERE id=${id};")
    # DIVE-2719: the depth `task add` GUESSED from the title, re-measured here
    # from the paths this delivery actually touched (see _task_delivery_depth).
    # Empty = unknown = every branch below behaves exactly as it did before.
    local _depth=""
    # DIVE-4899: both downgrades below (DIVE-2719 shallow, DIVE-4559 small)
    # measure the PRIMARY pull request's diff only. A row that binds companions
    # has diff the measurement never saw, so neither may skip its grader: the
    # depth stays unknown and the size rule is not consulted.
    local _has_comp=""
    declare -F _task_companion_refs >/dev/null 2>&1 && _has_comp=$(_task_companion_refs "$id")
    if [[ "$_route_st" != "done" && "$_route_st" != "cancelled" && -z "$_has_comp" ]]; then
      _depth=$(_task_delivery_paths "$id" | _task_delivery_depth)
    fi
    # DIVE-4251: the box's verification policy is consulted BEFORE the routing
    # fork, not inside it. On a box that grants this row no grader the handoff
    # DEGRADES TO A PLAIN CLOSE — the row falls through to the ordinary close
    # below, which still has to satisfy the DIVE-1830 merge gate, so "no grader"
    # never becomes "no gate". Same shape as the DIVE-2719 shallow downgrade
    # directly below it, and deliberately so: both are "the rail was earned by the
    # title, something measured later says skip it".
    local _vp_grants_row=1
    if [[ "$_route_st" != "done" && "$_route_st" != "cancelled" ]]; then
      _task_verify_grants "$id" || _vp_grants_row=0
    fi
    if [[ -n "$_vfier" && "$_vfier" != "$_asignee" \
          && "$_route_st" != "done" && "$_route_st" != "cancelled" \
          && $_vp_grants_row == 0 ]]; then
      warn "$ident: verifier round skipped (verify=$(box_verify_policy), DIVE-4251) — this box's verification policy grants this row no grader session, so '$_vfier' is not handed the row and no grader is spawned. Closing outright (the merge gate still applies). Set '5dive config verify=always', or file with --verify, to get the round back."
    elif [[ -n "$_vfier" && "$_vfier" != "$_asignee" \
          && "$_route_st" != "done" && "$_route_st" != "cancelled" ]]; then
      if [[ "$_depth" == "shallow" ]]; then
        # DOWNGRADE. The rail was earned by the title; the diff says tests/docs
        # only. Fall through to the ordinary close — which still has to satisfy
        # the DIVE-1830 merge gate below, so "no verifier round" never becomes
        # "no gate at all". The verifier column is left in place: it records who
        # WOULD have graded, and `5dive trace` can still answer why nobody did.
        warn "$ident: verifier round skipped (DIVE-2719) — the delivered diff touches only tests/docs/changelog, where CI is the gate and a grading round-trip adds latency and no signal. Grader on the row was '$_vfier'; force the review with '5dive task verifier $ident $_vfier' after re-opening if you disagree."
      else
        # DIVE-4559: the SIZE downgrade, and it is the mirror image of the
        # DIVE-2730 upgrade below — that one measures the diff at delivery and
        # BUYS a grader the filing never asked for; this one measures the same
        # diff and DECLINES one the filing did ask for. Both are the same
        # ruling: the delivery-time measurement beats the file-time guess, in
        # whichever direction the measurement points. (lodar, 2026-09-15: "can
        # we set verification off for small tasks? we can be flexible", said in
        # the same breath as "maybe we shouldn't turn off grader?" — so the
        # answer had to be a size rule, not an off switch.)
        #
        # ORDER MATTERS AND IT IS NOT DECORATIVE. A `deep` depth never reaches
        # this branch's condition, and the small classifier re-checks the blast
        # radius itself (_task_path_small_denied), so a scheduler or credentials
        # path cannot be downgraded by either rail alone or by the two of them
        # disagreeing. Off by default — `box_verify_small` reads `off` until a
        # box sets it, so every existing box keeps today's behaviour and pays
        # not even the extra gh call.
        local _small=""
        [[ "$_depth" != "deep" && -z "$_has_comp" ]] && _small=$(_task_delivery_small_reason "$id")
        if [[ -n "$_small" ]]; then
          warn "$ident: verifier round skipped (DIVE-4559) — ${_small}. A cold grader session costs more than this diff is worth; CI and the DIVE-1830 merge gate still apply. Grader on the row was '$_vfier'; file with '--verify' to buy the round back, or lower the threshold with '5dive config verify-small=<lines>|off'."
        else
          _task_done_merge_pending_guard "$id" "$ident"
          _task_route_to_verifier "$id" "$_vfier" "$_asignee" "$result" "$want_result"
          return
        fi
      fi
    elif [[ -z "$_vfier" && "$_depth" == "deep" && -n "$_asignee" \
            && "$_route_st" != "done" && "$_route_st" != "cancelled" \
            && "${FIVE_VERIFY_DEFAULT:-1}" != "0" ]] \
            && _task_verify_grants "$id" 1; then
      # DIVE-4251: `ignore-skip=1`. The BOX policy gates this upgrade — a customer
      # on verify=never is not handed a grader session by a blast-radius rule they
      # never bought. The ROW's `--no-verify` still does NOT suppress it, which is
      # DIVE-2730's finding preserved exactly: a file-time sentence must not
      # pre-authorise closing a credentials diff nobody had written yet. Those are
      # two different claims and the argument is what keeps them apart.
      # UPGRADE. `task add` read this row as trivial (bodyless chore title, or
      # low priority) and gave it no grader — but the diff reached the scheduler,
      # the task store, credentials or deploy. This is a ROUND TRIP, not a block:
      # the grader's own `task done` (verifier==assignee) closes it normally.
      #
      # DIVE-2730: AN EXPLICIT `--no-verify` DOES NOT SUPPRESS THIS UPGRADE, and
      # the temptation to make it do so is the whole reason to write this down.
      # `--no-verify` is declared at FILE time; the blast radius is MEASURED at
      # DELIVERY time. Letting the declaration win inverts which evidence decides
      # — it lets a sentence typed before the diff existed pre-authorise closing a
      # credentials or scheduler change ungraded, which is the exact control
      # DIVE-2719 exists to impose and a waiver in DIVE-969's banned direction.
      # What the filer opted out of was ROUTINE grading, not grading of a diff
      # they had not written yet. (main, reviewing this change on DIVE-2730.)
      #
      # So the column is not a predicate here — it is what makes the override
      # SAYABLE. The defect this row was filed for is that an explicit human
      # instruction was overridden SILENTLY: before the column, `task done` could
      # not tell a refusal from a default absence, so it could not name what it
      # was overriding even if it wanted to. Now it can, and does.
      local _optout; _optout=$(db "SELECT COALESCE(verify_optout,0) FROM tasks WHERE id=${id};")
      local _up; _up=$(_task_default_verifier "$_asignee" "")
      if [[ -n "$_up" ]]; then
        db "UPDATE tasks SET verifier=$(sqlq "$_up") WHERE id=${id};"
        if [[ "$_optout" == "1" ]]; then
          warn "$ident: graded despite '--no-verify' (DIVE-2730) — the opt-out was declared at filing, before this diff existed, and the delivered diff touches the blast radius (scheduler/task store/credentials/deploy), where the delivery-time measurement wins over the file-time declaration. Routes to '$_up'."
        else
          warn "$ident: graded after all (DIVE-2719) — filed without a verifier, but the delivered diff touches the blast radius (scheduler/task store/credentials/deploy), so it routes to '$_up' instead of closing outright."
        fi
        # Both forks, not just the measured one: this one upgrades a row that was
        # filed WITHOUT a verifier, and a row can acquire a grade and a binding
        # before it acquires one (a hand-run `task verify`, a re-filed row). The
        # guard is a read and a COUNT(*) — cheap enough that covering the fork
        # nobody has hit yet is better than arguing it is unreachable.
        _task_done_merge_pending_guard "$id" "$ident"
        _task_route_to_verifier "$id" "$_up" "$_asignee" "$result" "$want_result"
        return
      fi
    fi
    # DIVE-2007: the DELIVERED state must be durable against its own MAKER. The
    # routing test above is positional (`verifier != assignee`), and delivery
    # flips assignee TO the verifier — so a SECOND `task done` by the same maker
    # read as "the verifier's own close" and fell straight through to a real
    # close. DIVE-1988 closed that way: status=done, iteration 1 still open, the
    # verifier never graded. Hit from the other side on DIVE-2002. Key the guard
    # on the ACTOR, not on who the row is assigned to: while a loop is delivered
    # (maker recorded, verifier holding it), only the verifier may close it.
    # Refuse rather than re-deliver at iteration+1 — a silent re-delivery burns
    # the max_iterations budget and would let a wrong `done` escalate the loop.
    # Same shape as DIVE-1330's handoff guard (block + name the real verbs).
    if [[ -n "$_vfier" && "$_vfier" == "$_asignee" ]]; then
      local _maker _actor _st _iter
      _maker=$(db "SELECT COALESCE(maker_agent,'') FROM tasks WHERE id=${id};")
      _st=$(db  "SELECT COALESCE(status,'')        FROM tasks WHERE id=${id};")
      _iter=$(db "SELECT COALESCE(iteration,0)     FROM tasks WHERE id=${id};")
      _actor=$(task_actor)
      # Already-closed tasks pass through (a repeat `done` stays idempotent);
      # only a LIVE delivered loop is protected.
      #
      # `cli` is `task_actor`'s "could not attribute this invocation" sentinel —
      # a non-agent user, root cron, CI. It is deliberately EXEMPT, and CI is what
      # found this: with $USER unresolvable this guard fired ahead of the DIVE-1830
      # merge-gate on tests/task_deliver_merge_gate_unit.sh Tb/Tc, so a close whose
      # real problem was an unmerged delivery PR got refused citing DIVE-2007 (Tb
      # asserts the message names DIVE-1830) and a MERGED one was refused outright
      # (Tc). Two costs, both bad: the reader is sent after the wrong rule, and a
      # legitimate non-agent close is blocked by a rail aimed at something else.
      # The threat model here is a MAKER — a resolvable agent — closing its own
      # work; DIVE-1988's maker resolved to `dev` and is still caught. An
      # unattributable caller is a DIFFERENT question and not this ticket's to
      # answer. It stayed green on every dev box because $USER there resolves to
      # an agent, which is exactly why local green is not CI green.
      # DIVE-4251: on a box whose policy grants this row no grader, there is no
      # grade for the maker to be pre-empting — refusing here would leave the row
      # permanently unclosable, since the "only '$_vfier' can grade it" exit
      # requires a grader the customer has declined to pay for. The guard is
      # unchanged wherever a grader IS granted, which is every row on our fleet.
      # DIVE-4261: A GRADED ROW IS NOT AN UNGRADED ONE. This guard reads only
      # the DELIVERY tokens, so it fired identically on a row that had already
      # been graded PASS and was sitting at graded->merge waiting for its merge
      # owner to press the button -- and told that owner the row "has NOT been
      # graded" and that only the verifier may close it, which is false twice
      # over: the grade exists, and `task merge` refuses anyone but the grader
      # ("graded by X, not by you"). DIVE-4253 landed in exactly that corner on
      # 2026-09-10 -- PR #864 merged 23:12Z, the grade recorded, and neither the
      # maker, the merge owner nor main could close the row, which then kept the
      # GRADER busy-skipped for the next hour (the other half of this ticket).
      # The grader's press is moot once the delivery is merged, so the merge
      # OWNER may close it.
      #
      # This removes no evidence requirement. The exemption is narrow -- the
      # same graded-and-bound predicate the board, the picker and the busy guard
      # read, plus actor == that row's merge owner -- and the DIVE-1830 merge
      # gate below is untouched, so the close still has to prove the pull
      # request actually reached main. An unmerged row refuses there, citing the
      # rule that is actually stopping it.
      local _gm_owner=''
      _gm_owner=$(db "SELECT $(_tasks_merge_owner_sql)
                        FROM tasks WHERE id=${id} AND (${_TASKS_TFV_SQL});" 2>/dev/null || true)
      if [[ -n "$_maker" && "$_actor" != "$_vfier" && "$_actor" != "cli" \
            && "$_st" != "done" && "$_st" != "cancelled" \
            && ! ( -n "$_gm_owner" && "$_gm_owner" == "$_actor" ) ]] \
         && _task_verify_grants "$id"; then
        policy_refuse "$E_CONFLICT" done-over-delivered-loop DIVE-2007 "$ident" \
          "$ident is DELIVERED to verifier '${_vfier}' (iteration ${_iter}, maker '${_maker}') and has NOT been graded — a 'task done' from '${_actor}' would close it ungraded, which is the maker grading its own work (writer != grader, DIVE-477). Only '${_vfier}' can grade it. To CORRECT the result text do NOT re-run done: send the correction to '${_vfier}' (5dive agent send ${_vfier} \"...\") and let them fold it in. Real exits: '5dive task reject $ident --feedback="FINDING/FIX/VERIFY"' (verifier bounces it back), '5dive task verify $ident --no-done --cmd=\"<acceptance test>\"' (record machine evidence and hold at graded->merge), or '5dive task cancel $ident --result=...' (abandon)."
      fi
      # DIVE-9175: THE VERIFIER'S CLOSE RUNS THE STORED CHECK. A row filed with
      # `--verify=<cmd>` carried that command into the handoff and nothing on this
      # path ever read it, so a pack's QA gate ("the check must pass before the
      # reviewer closes") held only if the reviewer remembered `task verify`.
      if [[ -n "$_maker" && "$_actor" == "$_vfier" \
            && "$_st" != "done" && "$_st" != "cancelled" ]]; then
        _task_stored_check_at_close "$id" "$ident" "$_actor"
      fi
    fi
  fi
  # DIVE-555 gate enforcement (DIVE-393/394 class): a `task done` must NOT close
  # a task that still has an UNANSWERED human gate — that's how DIVE-535's
  # public-publish approval got bypassed (the task was marked done while its
  # approval gate sat 'pending', so the public ship happened with no recorded
  # sign-off). Block the close: the gate must be answered (`task answer`) or
  # WITHDRAWN (`task need --withdraw`).
  # Verifier routing already returned above; only a real `done` reaches here.
  #
  # DIVE-2773: this refusal used to name `task cancel` as the legitimate way out,
  # and that is now false — cancel is refused over a live gate too, immediately
  # below. It was never as safe as it read: a cancel does not ANSWER the gate, it
  # deletes the question, and it silently retires the human's buttons on the way
  # (_task_gate_retire_buttons, further down this same function). Naming it here
  # published the route that DIVE-2758 took.
  if [[ "$verb" == "done" || "$verb" == "cancel" ]]; then
    local _gt _ga
    _gt=$(db "SELECT COALESCE(need_type,'')        FROM tasks WHERE id=${id};")
    _ga=$(db "SELECT COALESCE(need_answered_at,'') FROM tasks WHERE id=${id};")
    if [[ -n "$_gt" && -z "$_ga" ]]; then
      if [[ "$verb" == "done" ]]; then
        policy_refuse "$E_CONFLICT" done-over-open-gate DIVE-555 "$ident" "$ident has a pending '${_gt}' gate awaiting a human — answer it (5dive task answer $ident ...), or withdraw it if it is moot (5dive task need $ident --withdraw)."
      fi
      # DIVE-2773: THE CANCEL HALF, and it is a STRONGER condition than the
      # reason requirement below rather than a case of it — it fires with a
      # perfectly good reason attached.
      #
      # MEASURED (main, 2026-08-05): the 06:18:33 empty cancel of DIVE-2758 also
      # destroyed a LIVE tier-2 human gate — `agent-olivia gate button retire
      # [ok]` twice at that timestamp, ~8 minutes after the gate reached
      # marketing, on lodar's own surface decision, and the row still reads
      # `answer: — pending`. So the loss was not merely the record of a decision:
      # it was the AFFORDANCE BY WHICH A HUMAN COULD STILL MAKE ONE. A reason
      # field cannot repair that, which is why this is not folded into the check
      # below.
      #
      # WHY IT REFUSES RATHER THAN WARNS: the retire is already silent-by-design
      # (best-effort, `|| true`, no stderr), and the operator population here is
      # exactly callers clearing a board at speed. A warning is read after the
      # write; the buttons are gone by then.
      #
      # THE EXITS ARE NAMED ON PURPOSE, against the DIVE-2067 rule that a refusal
      # should not publish a route around itself — because here the alternative is
      # WORSE than a published route. Refusing `done` (DIVE-555) and `cancel`
      # (this) with no exit leaves a gated row with NO close verb at all, so the
      # next agent invents one: a raw UPDATE, a --force flag request, or an
      # `answer` typed on the human's behalf, which is the forgery DIVE-1117's
      # tier floor exists to prevent. `--withdraw` is the honest exit and it is
      # recorded as a withdrawal in gate_history, never as an answer. See
      # community/wiki/a-default-action-that-terminates-on-a-human-held-surface-is-a-queue.md.
      #
      # DIVE-3340: NAME BOTH EXITS, AND THE HUMAN ONE FIRST. The paragraph above
      # argues that naming an exit beats naming none — and then named only the one
      # exit the reader of this message most often CANNOT TAKE. `--withdraw`
      # authorizes on `human | filer | filer's lead | coordinator`, and a person
      # typing into the Telegram bot is none of those (the command executes on an
      # agent seat; see _gate_answer_route's header for why that must not change).
      # Measured on a customer box 2026-08-12: cancel → "withdraw it first" →
      # withdraw → "not authorized", a closed loop out of two correct refusals.
      # Answering is the exit that needs no authorization, so it goes first, and the
      # withdraw route now carries its authorized set inline rather than reading as
      # unconditionally available. Same class as DIVE-2382: grade a refusal by the
      # conclusion its reader reaches, not by whether it is technically true.
      local _cg_filer; _cg_filer=$(db "SELECT COALESCE(NULLIF(gate_filed_by,''), assignee, '') FROM tasks WHERE id=${id};")
      local _cg_lead _cg_coord
      # DIVE-3340 iter2 (main2): `|| x=""` is LOAD-BEARING, not defensive noise.
      # `_gate_route_reviewer` opens `[[ -n "$_filer" ]] || return`, and a bare
      # `return` inherits the FAILED test's rc — so an EMPTY filer returns 1 while
      # an unresolvable NON-empty filer returns 0 (the trailing `if` inside the
      # `for` sets the rc, and a false `if` with no `else` is 0). The bundle is
      # `set -euo pipefail` and an assignment's rc is its command substitution's,
      # so without this the refusal below never printed at all: rc=1, "exited
      # without reporting a reason", on the one path this ticket is about. The
      # `${_cg_filer:-unknown}` two lines down proves the empty-filer state was
      # anticipated by the text and not by the control flow. Same shape as the
      # DIVE-2751 note at need.sh's push-for-review route. Arm: EMPTY-FILER below.
      _cg_lead=$(_gate_route_reviewer "$_cg_filer") || _cg_lead=""
      _cg_coord=$(_task_resolve_coordinator) || _cg_coord=""
      policy_refuse "$E_CONFLICT" cancel-over-open-gate DIVE-2773 "$ident" \
        "$ident has a PENDING '${_gt}' gate (filed by '${_cg_filer:-unknown}') and a cancel deletes the question, silently retiring the human's buttons. TWO EXITS: (1) $(_gate_answer_route "$ident" "$_gt") — no authorization needed, and it is what the buttons in the human's chat are for; or (2) withdraw it as moot: 5dive task need $ident --withdraw — but ONLY '${_cg_filer:-unknown}', their lead (${_cg_lead:-none}), the org coordinator (${_cg_coord:-none}) or a genuine human unix caller may do that, so a chat-bot seat cannot."
    fi
  fi
  # DIVE-2773: A FIRST CLOSE REQUIRES A NON-EMPTY REASON, ON BOTH VERBS.
  #
  # This is NOT the DIVE-2483/DIVE-2464 guard ported to `cancel`, and the
  # difference is the whole ticket. That guard is DESTROY-protection: its own
  # first lines return early when the row carries no result yet
  # (`if [[ -z "$_cl_prev" ... ]]`), because with nothing recorded there are no
  # bytes at risk. Correct for what it does — and it means a FIRST close with a
  # blank reason was accepted by BOTH verbs all along (demonstrated by olivia on
  # scratch row DIVE-2774: open row, `task done --result=""`, rc=0, empty result
  # stored). Shipping "give cancel the check done already has" would have
  # delivered destroy-protection that misses every blank first close and leaves
  # `done`, the commoner verb, exactly as open. So this is a new predicate keyed
  # on the other thing entirely: THIS ROW IS BEING CLOSED AND NOTHING HAS EVER
  # BEEN WRITTEN ABOUT WHY.
  #
  # MEASURED POPULATION (main, from lifecycle_events, actor column read not
  # inferred): seven empty-result cancels in three days, five by main and two by
  # olivia, EVERY ONE of them a daily recurring row, arriving in bursts — three
  # inside 186 seconds on 08-05, two inside 23 seconds on 08-04. The record they
  # left is unreadable: DIVE-2472 was the same act by the same actor on the same
  # template WITH a reason ("a stale dated instance, not work declined") and is
  # still explicable six days on; DIVE-2683 and DIVE-2737 are not. Identical
  # verb, identical author, opposite legibility, and the only difference is
  # whether the field was filled.
  #
  # NO FLAG BYPASSES THIS, deliberately. The population is precisely callers
  # clearing a board at speed, and a flag is what they reach for; an escape hatch
  # would be taken by exactly the people this exists to slow down. The cost of
  # being wrong is one sentence.
  #
  # SCOPE, kept narrow so no false refusal is possible:
  #   * only a REAL close — a maker→verifier delivery routes and returns above,
  #     so a bare `task done` handoff is untouched;
  #   * only a FIRST close — an already done/cancelled row keeps its long-standing
  #     idempotent bare re-close (rc=0 no-op). "First" is meant literally;
  #   * only when the column is empty AND nothing is being written. A row that
  #     already carries text is the other guard's population, and a close that
  #     supplies text is what this asks for.
  if [[ "$verb" == "done" || "$verb" == "cancel" ]]; then
    local _fc_st _fc_prev
    _fc_st=$(db   "SELECT COALESCE(status,'') FROM tasks WHERE id=${id};")
    _fc_prev=$(db "SELECT COALESCE(result,'') FROM tasks WHERE id=${id};")
    if [[ "$_fc_st" != "done" && "$_fc_st" != "cancelled" && -z "$_fc_prev" && -z "$result" ]]; then
      # NAME THE SHAPE OF A GOOD REASON, not just the flag. The useful cancel
      # reasons say what was NOT concluded — main's own DIVE-2472 text is the
      # model — and a caller under load writes "n/a" unless told otherwise, which
      # satisfies a non-empty check while recording nothing. A refusal that only
      # says "pass --result" buys the string and not the sentence.
      local _fc_shape _fc_past="closed"
      [[ "$verb" == "cancel" ]] && _fc_past="cancelled"
      if [[ "$verb" == "cancel" ]]; then
        _fc_shape="Say what was NOT concluded, not just that you stopped — 'n/a' records nothing."
      else
        _fc_shape="Say what shipped or was concluded and where to look — the dashboard and this row's creator read this field and nothing else."
      fi
      policy_refuse "$E_VALIDATION" close-without-reason DIVE-2773 "$ident" \
        "$ident would be ${_fc_past} with a permanently blank result — pass --result=<why> (or --result-file=<path>). ${_fc_shape} No flag bypasses this."
    fi
  fi
  # DIVE-1830 merge-gate (opt-in): a task that declared DELIVERED WORK cannot
  # close until that work is MERGED to main — done means merged-to-main, not "PR
  # opened". Only a REAL close reaches here (verifier routing + the DIVE-555
  # pending-gate check both returned/failed above). Two bindings count as a
  # declaration; the gate fires when EITHER is present, else it's untouched (a
  # plain close with no binding is unchanged — zero regression, opt-in):
  #   1. delivery_ref — the PR URL recorded by `task deliver --pr=`.
  #   2. a `Branch: <name>` line in the task body — the EXISTING delegated-push
  #      binding (DIVE-1462; resolved the same way cmd_push does). delivery_ref
  #      wins when both are present.
  if [[ "$verb" == "done" ]] && devteam_loaded; then
    local _dref _branch="" _body _task_slug
    _dref=$(db "SELECT COALESCE(delivery_ref,'') FROM tasks WHERE id=${id};")
    _body=$(db "SELECT COALESCE(body,'') FROM tasks WHERE id=${id};")
    # DIVE-1955: the task's OWN repo, resolved once, from the bindings it actually
    # carries (delivery_ref url > `Repo:` body line > a github url in the body).
    # Empty = unknown, and unknown is a real answer here: it is what stops a bare
    # `#N` from being resolved against a default slug further down.
    _task_slug=$(_gate_task_repo_slug "$_dref" "$_body")
    # DIVE-7779: A PRIMARY THAT WAS CLOSED UNMERGED ON PURPOSE HAS AN EXIT.
    #
    # Measured on DIVE-7754 (2026-11-05): its PR was closed unmerged because the
    # work missed its bar, ops recorded `task merge-declined`, the close was
    # approved — and no seat could close the row. `unbind-pr` refuses a primary,
    # this gate never read the decline, re-pointing only moved the refusal to
    # done-before-pr-merged (state=CLOSED), `--force-merge-gate` does not reach
    # that branch, and clearing delivery_ref fell back to the body's `Branch:`
    # line. So the row sat open, re-dispatched every 15 minutes.
    #
    # THE EXIT NEEDS THREE THINGS, and each one is a separate fact:
    #   1. a decline RECORDED against the CURRENT binding (_TASKS_MERGE_DECLINED_SQL:
    #      a decline of a ref the row no longer carries is about another PR);
    #   2. `--no-pr` — the closer's own claim that this close delivers no code;
    #   3. the PR MEASURED CLOSED. An OPEN one can still merge, so it keeps the
    #      normal gate; a MERGED one passes the normal gate anyway; an unanswered
    #      read is not CLOSED and falls through to the normal refusal.
    # Then the binding, its iteration and the body's `Branch:` line are not
    # checked, and the declined PR's head branch is not held against the close by
    # the result-text branch scan below. Everything else the no-binding path
    # checks still runs: bound companions, an OPEN PR naming this row, an OPEN PR
    # the result cites.
    local _md_ref="" _md_head="" _md_skip=""
    if [[ -n "$_dref" && $no_pr -eq 1 ]]; then
      local _md_rec=""
      _md_rec=$(db "SELECT CASE WHEN (${_TASKS_MERGE_DECLINED_SQL}) THEN COALESCE(merge_declined_by,'?')||' at '||COALESCE(merge_declined_at,'?') ELSE '' END FROM tasks WHERE id=${id};" 2>/dev/null) || _md_rec=""
      if [[ -n "$_md_rec" ]]; then
        local _md_tok="" _md_state=""
        _md_tok=$(_gate_gh_token 2>/dev/null) || _md_tok=""
        _md_state=$(_gate_gh "$_md_tok" 0 pr view "$_dref" --json state,mergedAt -q '.state' 2>/dev/null) || _md_state=""
        if [[ "$_md_state" == "CLOSED" ]]; then
          _md_head=$(_gate_gh "$_md_tok" 0 pr view "$_dref" --json headRefName -q '.headRefName' 2>/dev/null) || _md_head=""
          [[ "$_md_head" == "null" ]] && _md_head=""
          _md_ref="$_dref"
          # The body's `Branch:` line declared the same delivery: not checked either.
          local _md_bb=""; _md_bb=$(_push_branch_from_body "$_body" 2>/dev/null) || _md_bb=""
          _md_skip=$(printf '%s\n%s\n' "$_md_head" "$_md_bb" | grep -v '^$') || _md_skip=""
          warn "$ident: closing with --no-pr — $_dref is CLOSED unmerged and its merge was DECLINED (recorded by $_md_rec), so this close delivers no code and the binding is not checked (DIVE-7779, audited)."
          _task_store_audit_log "task.done-merge-declined" ok 0 -- "$ident" "ref=$_dref" "declined=$_md_rec" "state=CLOSED" "head=${_md_head:-unread}"
          _dref=""
        fi
      fi
    fi
    if [[ -z "$_dref" && -z "$_md_ref" ]]; then
      _branch=$(_push_branch_from_body "$_body")
    fi
    # -----------------------------------------------------------------------
    # DIVE-2096 — THE ORDERING PRE-CHECK: cited-not-delivered, BEFORE the close.
    #
    # Two agents hit the identical wall from opposite sides inside ~2h on
    # 2026-07-26 (olivia on DIVE-2064, main on DIVE-2080). That is a tool defect,
    # not two operator slips. The DIVE-2414 disclosure below already MEASURES a
    # cited PR's state and says so — but it says so in the same breath as the
    # close, and `done` freezes the body. The diagnosis and the point of no
    # return arrive together, so the only remedy the warning can name (bounce it
    # back to the maker to fix the verifier's own metadata) is wildly
    # disproportionate to the error. Nothing anywhere hints at the correct
    # sequence — merge -> `task deliver --pr` -> `done` — until it is too late to
    # act on it. This is that hint, moved to the moment it is still actionable.
    #
    # THE SHAPE IS ORDERING, NOT INFERENCE, and that boundary is load-bearing:
    #   * DIVE-1965 (done) deliberately separates a PR the task DELIVERED from one
    #     it merely REPORTS ON. Kept intact — this refuses, it does not reclassify.
    #   * DIVE-1962 (CANCELLED) proposed INFERRING the binding from a PR number in
    #     prose. It was cancelled because that OVERCLAIMS: an incidental number
    #     stamps an unrelated close UNVERIFIED. So prose is the TRIGGER for the
    #     prompt and NEVER the SOURCE of the binding. Nothing below reads the
    #     number into `delivery_ref`; the operator does that, with `task deliver`,
    #     and only they can say which of the named refs is theirs.
    #
    # FIRES ONLY WITH NO DECLARED BINDING AT ALL — neither `delivery_ref` nor a
    # `Branch:` line. Both are structured, intentional declarations, and either
    # one sends this close down the DIVE-1830 declared path where the delivery IS
    # verified (PR state, or ancestry+attribution for a branch). Refusing there
    # would add friction to the fleet's dominant delegated-push flow and buy no
    # safety, so "the field is bound" leaves behaviour byte-identical.
    #
    # The trigger is `_gate_text_names_a_ref`, deliberately the BROAD predicate
    # (bash-only, no grep, no subprocess): it answers "was a PR mentioned", not
    # "which one". An over-match here costs one refusal that `--no-pr` answers in
    # a keystroke; an under-match costs the whole ticket. The sharp extractor is
    # used only to NAME numbers in the message, and it is allowed to come back
    # empty — a refusal must never depend on a parser that may be unusable.
    if [[ -z "$_dref" && -z "$_branch" ]] && _gate_text_names_a_ref "$result
$_body"; then
      local _cnd_refs=""
      if _gate_pr_refs_engine_ok; then
        _cnd_refs=$(_gate_pr_refs_qualified_from_text "$result
$_body" 2>/dev/null | sed 's/^.*|/#/' | head -3 | paste -sd, - || true)
      fi
      local _cnd_named="${_cnd_refs:+ (${_cnd_refs//,/, })}"
      if [[ $no_pr -eq 1 ]]; then
        # The assertion is recorded, not just honoured. `--no-pr` is a CLAIM about
        # this close ("no pull request here is mine"), and an unrecorded claim is
        # indistinguishable from a bypass when someone reads the row back.
        warn "$ident: closing with --no-pr — the PR reference(s)${_cnd_named:- named in the result/body} are asserted to be REPORTED ON, not delivered by this task (DIVE-2096, audited)."
        _task_store_audit_log "task.done-no-pr" ok 0 -- "$ident" "refs=${_cnd_refs:-unparsed}"
      elif [[ $force_merge_gate -eq 0 ]]; then
        policy_refuse "$E_CONFLICT" done-cited-not-delivered DIVE-2096 "$ident" "$ident cannot close YET: its result/body names a pull request${_cnd_named} but NOTHING BINDS one to this task — \`delivery_ref\` is empty and the body declares no \`Branch:\` line. A citation in prose is not a binding: only the field is (DIVE-1962 was CANCELLED for trying to infer one from prose). Closing now would leave the named PR's merge state UNCHECKED, and \`done\` freezes the body, so you would learn that only after it was unfixable (DIVE-2096). CORRECT ORDER: merge it, then \`5dive task deliver $ident --pr=<url>\`, then \`5dive task done $ident\`. If this close only REPORTS ON that PR and delivers no code of its own — a review, triage, audit or coordination close, DIVE-1965's category — say so and it proceeds: \`5dive task done $ident --no-pr\` (audited). \`--force-merge-gate\` also overrides."
      fi
    fi
    # DIVE-2682 (implements the DIVE-2671 design call): a binding can OUTLIVE the
    # iteration it was made for. The gate below asks "did the bound PR land"; it
    # never asks "did the sha the verifier graded land", and a maker→verifier loop
    # separates those two by design. DIVE-2057 is the clean instance: bound to #45
    # at first delivery, #45 was REJECTED, the fix landed in a new PR #51, and the
    # row still pointed at #45 — a credential-holding close would have greened off
    # a PR that does not contain the passed work.
    #
    # Keyed on ITERATION, not on the graded sha and not on timestamps. The sha
    # variant is refuted: we squash-merge, so a graded head is NEVER an ancestor
    # of main and every squash-merged PR would false-RED. The timestamp variant is
    # refuted too — DIVE-2057's binding legitimately predates its latest ACK.
    #
    # This check is PURELY LOCAL. No token, no API, no rail — so unlike every
    # GitHub-query arm below it, it cannot vary by caller, which is the exact
    # failure mode that made a missing credential do the work of a control.
    #
    # NULL is not stale: rows bound before this column existed cannot be judged,
    # and a gate that refuses on "I do not know" is a false red.
    if [[ -n "$_dref" ]]; then
      local _bind_iter _cur_iter
      _bind_iter=$(db "SELECT COALESCE(CAST(delivery_ref_iteration AS TEXT),'') FROM tasks WHERE id=${id};")
      _cur_iter=$(db "SELECT COALESCE(iteration,0) FROM tasks WHERE id=${id};")
      # DIVE-8904: an old iteration on the binding is a reason to ASK, not proof
      # the PR is wrong. Most loops push the fix to the SAME bound PR and the maker
      # re-delivers with `task done`, which never re-stamps the iteration — ten
      # rows refused here on 11-19..11-20 with the graded work merged in the bound
      # PR. So before refusing, measure: when the closer's `graded-sha:` IS the
      # bound PR's head (or merge commit), the bound PR carries the graded work and
      # the binding is current. DIVE-2057 still refuses: there the verifier graded
      # the NEW PR's head, which the old bound PR does not carry. Fails closed — a
      # read that does not answer keeps the refusal.
      if [[ -n "$_bind_iter" ]] && (( _bind_iter < _cur_iter )) \
         && _task_binding_carries_graded_sha "$_dref" "$result"; then
        step "$ident: delivery binding ${_dref} was recorded at loop iteration ${_bind_iter} (now ${_cur_iter}), but its head carries the graded sha — the fix went into the same PR, so the binding is current (DIVE-8904)."
        _task_store_audit_log "task.binding-current-by-graded-sha" ok 0 -- "$ident" "ref=$_dref bind_iter=$_bind_iter iter=$_cur_iter"
      elif [[ -n "$_bind_iter" ]] && (( _bind_iter < _cur_iter )); then
        policy_refuse "$E_CONFLICT" done-with-stale-delivery-binding DIVE-2682 "$ident" \
          "$ident cannot close: its delivery binding ${_dref} was recorded at loop iteration ${_bind_iter}, and the loop is now at ${_cur_iter}. The work bounced back to the maker and was re-delivered after that PR was bound, so closing here would grade a PR that does not contain the re-delivered work (DIVE-2057 is the clean instance of that). Re-point the binding to the PR carrying the CURRENT iteration — \`task deliver $ident --pr=https://github.com/<owner>/<repo>/pull/N\` — then \`task done\`. If the fix went into this SAME PR, state the sha you graded (\`graded-sha: <sha>\` in the result): when it is ${_dref}'s head the binding is accepted as current (DIVE-8904)."
      fi
    fi
    # DIVE-4899: EVERY BOUND PULL REQUEST, NOT JUST THE PRIMARY. The gate below
    # interrogates `delivery_ref` alone; a companion bound beside it by a
    # multi-PR `task deliver` is checked here, with the same credential-free read
    # the forge poller uses, and anything short of a confirmed landing refuses.
    # BEFORE the primary's gate on purpose: that gate can MERGE the primary at
    # close (DIVE-4137), and landing the primary while a companion is open is the
    # half-shipped state this exists to prevent.
    # DIVE-7779: a declined primary still owes its companions (`unbind-pr` drops one).
    if [[ -n "$_dref" || -n "$_md_ref" ]] && declare -F _task_companions_unlanded >/dev/null 2>&1; then
      local _comp_open; _comp_open=$(_task_companions_unlanded "$id")
      if [[ -n "$_comp_open" ]]; then
        local _comp_list; _comp_list=$(paste -sd';' - <<<"$_comp_open"); _comp_list="${_comp_list//;/; }"
        if [[ $force_merge_gate -eq 1 ]]; then
          warn "$ident: closing with --force-merge-gate while bound pull request(s) are NOT merged — ${_comp_list} (DIVE-4899, audited)."
          _task_store_audit_log "task.done-unmerged-companion" ok 0 -- "$ident" "open=${_comp_list}" "escape=force-merge-gate"
        else
          policy_refuse "$E_CONFLICT" done-with-unmerged-companion DIVE-4899 "$ident" \
            "$ident cannot close: it binds more than one pull request and not all of them have merged — ${_comp_list}. A row is done only when EVERY bound pull request is on its target branch; DIVE-4895 closed done with its frontend half open for 80 minutes (DIVE-4899). Merge it (\`5dive task merge $ident\` merges each bound one), then \`task done\`. If that pull request is no longer part of this delivery, drop it with the reason: \`5dive task unbind-pr $ident <url> --reason=\"<why>\"\` (DIVE-5348) — a re-delivery without it no longer drops it. \`--force-merge-gate\` overrides (audited)."
        fi
      fi
    fi
    # DIVE-4899: a result naming a pull URL that is bound to NOTHING on this row
    # is refused the way DIVE-2096 refuses an unbound citation — here for the case
    # where SOMETHING is bound (DIVE-2096 covers the case where nothing is).
    if [[ -n "$_dref" ]] && declare -F _task_guard_unbound_pr_urls >/dev/null 2>&1; then
      local -a _bound_all=("$_dref")
      local _bc _bset; _bset=$(_task_bound_pr_refs "$id"; _task_unbound_refs "$id")
      while IFS= read -r _bc; do [[ -n "$_bc" ]] && _bound_all+=("$_bc"); done <<<"$_bset"
      _task_guard_unbound_pr_urls "$ident" done "$result" "$no_pr" "$force_merge_gate" "${_bound_all[@]}"
    fi
    # DIVE-3823: THE RECORDED-EVIDENCE RAIL, read BEFORE the gate interrogates
    # GitHub — because on the seat this rescues there is no GitHub to interrogate.
    #
    # DIVE-477 lets only the verifier close a live delivered loop; this gate wants
    # the closer to READ the delivery PR. On a verifier seat over a PRIVATE repo
    # neither is negotiable and neither is wrong, so the row was closable by NO
    # seat (DIVE-3808: fix merged at 2033057e, stuck). See _gate_merge_proof_ok for
    # the full argument and the limits of what a proof claims.
    #
    # SCOPED TO THE CALLER THAT CANNOT GET AN ANSWER — not to the caller that holds
    # no credential. A recorded proof must never substitute for an answer the gate
    # could have gotten, or every close silently starts trusting an attestation
    # instead of a measurement. Iteration 1 spelled that as `! _gate_gh_credentialed`
    # and quinn measured the gap: the ANONYMOUS rail holds no credential either, so
    # on a PUBLIC repo an uncredentialed caller can still be answered, and the proof
    # pre-empted a query that would have refused an OPEN PR (curl called zero times).
    # The predicate is now `_gate_pr_state_answerable` — it ASKS, and the proof is
    # read only when nothing could answer about this ref. See that function for why
    # `_gate_gh_reachable` is wrong in the other direction (true wherever curl merely
    # exists, i.e. everywhere, which would make this rail dead code).
    #
    # ORDER IS DELIBERATE AND CHEAP-FIRST: the db read, then the free credential test,
    # then the one request. A credentialed caller and an unproved row both stop before
    # any query, so no close that passes today spends anything extra.
    local _mg_proof_at="" _mg_proof_ref="" _mg_proof_by="" _mg_proof_cmd="" _mg_proof_ok=0
    if [[ -n "$_dref" ]]; then
      IFS=$'\x1f' read -r _mg_proof_at _mg_proof_ref _mg_proof_by _mg_proof_cmd <<<"$(
        db "SELECT COALESCE(merge_proof_at,'')||x'1f'||COALESCE(merge_proof_ref,'')||x'1f'||
                   COALESCE(merge_proof_by,'')||x'1f'||COALESCE(merge_proof_cmd,'')
            FROM tasks WHERE ident=$(sqlq "$ident") LIMIT 1;" 2>/dev/null || printf '')"
      # DIVE-3888: THE `! _gate_gh_credentialed` CLAUSE IS GONE, and it was the bug.
      #
      # It asked what the caller HOLDS. A verifier seat here holds a GitHub App
      # INSTALLATION token (`ghs_`) minted against the single pinned installation
      # (the 5dive-ai org), so for a PERSONAL-account repo — lodar/5dive-api — the
      # token is live and blind: measured 2026-09-02 from agent-quinn's own uid,
      # `gh api rate_limit` answers 5100 while `gh api repos/lodar/5dive-api` is a
      # 404. `_gate_gh_credentialed` is therefore TRUE, this rail was skipped, and
      # the close fell through to the DIVE-2318 `done-pr-state-unresolved` refusal
      # whose printed remedy ("check by hand and re-run") can never succeed on that
      # seat because the blindness is permanent, not transient.
      #
      # The consequence is the inversion DIVE-3888 was filed on: a seat holding a
      # WRONG-SCOPE token was strictly worse off than a seat holding NO token, which
      # reaches this rail and closes on recorded evidence. Holding a credential
      # disabled the fallback for not holding one.
      #
      # DIVE-3496's escalation does not rescue it either. That fix is real and it is
      # installed (0.25.3) — `_gate_gh` retries the bot rail and then the anonymous
      # rail when the caller's own stderr says it cannot see the repository — but on
      # quinn BOTH escalation rails are gone: `5dive task merge-gate-selftest` run as
      # agent-quinn prints "machine-account rail: not permitted on this seat" (its
      # sudoers is a five-command allowlist with no `_gh_do`, which is correct —
      # `_gh_do` refuses only admin-class ops, so it permits `pr merge` and is a
      # can-push grant a grader must not hold), and the anonymous rail cannot read a
      # private repo. So no rail can answer, which is exactly the state this rail
      # exists for.
      #
      # `_gate_pr_state_answerable` is now the WHOLE credential predicate, and it is
      # the honest one: it ASKS, with the caller's own token, so the proof is read
      # only when nothing could answer. A caller whose token works still queries,
      # gets a state, and never reaches the proof — no close that passes today
      # changes path, and none of them can be turned into a merge by a stamp.
      #
      # COST, since the cheap-first ordering is what the clause also bought: the db
      # read and `_gate_merge_proof_ok` still run FIRST, so this asks only on rows
      # that ALREADY carry a proof stamped against the current binding. On those
      # rows the same query runs a few lines below anyway; on every other row —
      # which is nearly all of them — nothing extra is spent.
      if _gate_merge_proof_ok "$_mg_proof_at" "$_mg_proof_ref" "$_dref" \
         && ! _gate_pr_state_answerable "$_dref" "$(_gate_gh_token)"; then
        _mg_proof_ok=1
      fi
    fi
    if [[ -n "$_dref" ]] && (( _mg_proof_ok )); then
      # A declared delivery is still something that was verified — just not by a
      # query. Setting this keeps the DIVE-1830 accounting honest either way.
      _mg_had_subject=1
      _task_store_audit_log "task.merge-proof-close" ok 0 -- \
        "$ident" "ref=$_mg_proof_ref" "proved_by=$_mg_proof_by" "at=$_mg_proof_at" "cmd=$_mg_proof_cmd"
      # Say WHY no rail could answer, MEASURED rather than assumed: the predicate
      # above ASKED, and `_gate_anon_why` names what came back (404/private, a rate
      # limit, a network failure, or no transport at all). Iteration 1 asserted "the
      # anonymous rail cannot see a private repo" without asking, and quinn measured
      # it saying that about a PUBLIC repo it had never queried — a false sentence in
      # the one message whose whole job is to say what is known and how.
      local _mg_why; _mg_why="$(_gate_anon_why)"
      [[ -n "$_mg_why" ]] || _mg_why="No credential-free rail was available to ask with on this host either."
      # DIVE-3888: the sentence used to assert "this seat holds no gh credential of
      # its own". That is now false on the seat this rail most often rescues — a
      # blind-but-live installation token — and a message whose whole job is to say
      # what is known must not assert something it did not measure. So it names what
      # WAS measured: every rail this caller can reach was asked and none answered.
      warn "$ident: the merge gate could not GET AN ANSWER about $_dref — every rail this seat can reach (its own gh credential if it holds one, the machine-account rail, and the credential-free rail) WAS asked about this pull request and none of them answered. ${_mg_why} So it is closing on RECORDED MACHINE EVIDENCE instead (DIVE-3823, audited): '$_mg_proof_by' ran \`$_mg_proof_cmd\` against $_mg_proof_ref at $_mg_proof_at and it exited 0. That is an attestation by a named seat, not an API answer — if the two ever disagree, the API is right."
    elif [[ -n "$_dref" || -n "$_branch" ]]; then
      _mg_had_subject=1     # a declared delivery IS something to verify
      if ! command -v gh >/dev/null 2>&1; then
        fail "$E_GENERIC" "$ident declared delivered work (${_dref:-branch $_branch}) but gh is unavailable to confirm the merge — install gh"
      fi
      # DIVE-1834: run the read-only PR-state queries with an explicitly resolved
      # token and repo so a plain `sudo task done` works without a manual
      # GH_TOKEN. Without this, sudo/root (no gh login) and non-authed agents
      # both got state=unknown and false-blocked. Repo is passed explicitly so
      # the branch-path query is CWD-independent (was `gh pr list` with no --repo,
      # which errors outside a repo checkout).
      local _ghtok; _ghtok=$(_gate_gh_token)
      # DIVE-2318: NO CREDENTIAL IS NOT A NEGATIVE VERDICT, and until now this gate
      # rendered it as one. Every probe below this line — `gh pr view`, `gh pr list`,
      # the attribution scan, the ancestry probe — is a GitHub API call. With an empty
      # token every one of them returns empty, and the refusals downstream read those
      # empties as "not merged" and blamed the PR or the branch. Measured on DIVE-2286:
      # the gate printed "its delivery PR is not merged to main yet (pull/295,
      # state=unknown)" about a PR that had merged 90 minutes earlier. That sentence is
      # FALSE about the world, and two agents burned a night misdiagnosing from it —
      # dev2 went hunting a deleted branch, then main filed a confident wrong mechanism
      # (squash/ancestry) on top of dev2's reading.
      #
      # `task merge-audit` already gets this right on the SAME missing credential: it
      # names the credential, refuses, and tells you to authenticate. Two verbs, one
      # fault, opposite diagnostics. This copies the one that is correct.
      #
      # THIS CHANGES NO ACCEPTANCE, only attribution. With an empty token both paths
      # already refused 100% of the time (all probes empty => _state empty on the
      # declared path, _bmerged/_attr empty on the branch path). No close that passes
      # today starts failing; a refusal that named the wrong cause now names the right
      # one. That is the whole change on this line.
      #
      # WHY A CALLER HAS NO TOKEN, since the refusal has to say something actionable:
      # _gate_gh_token's last resort is `sudo -n -u claude gh auth token`, and whether
      # that resolves is a property of the CALLER'S OWN SUDOERS, not of being a builder.
      # Measured 2026-07-29: agent-dev (`ALL=(ALL) NOPASSWD: ALL`) resolves a token;
      # agent-dev2/dev3 (`ALL=(root) NOPASSWD: /usr/local/bin/5dive *`) cannot run
      # anything as `claude`, so they resolve EMPTY. "Builders hold no gh token" is the
      # right conclusion for the wrong reason — it is scoped sudo, and it is per-agent.
      # DIVE-2605: ask whether GitHub is REACHABLE, not whether a token was resolved.
      # Those were the same question until the bot rail existed; the refusal below now
      # fires only when BOTH rails are gone, which for a builder means the `_gh_do`
      # grant is missing — a provisioning fault with a name, not a standing condition.
      if ! _gate_gh_reachable "$_ghtok"; then
        _gate_refuse_no_rail "$ident" "${_dref:-branch '$_branch'}"
      fi
      # DIVE-3458: THE DELIVERY IS A SUBMISSION INTO A REPO WE DO NOT OWN.
      #
      # The gate below asks "did it merge to main", and for a repo whose merge
      # button belongs to a stranger that question can never be answered by any
      # work we do. `--force-merge-gate` discharges it per row and is the wrong
      # instrument at this frequency: reaching for an override six times in a
      # fortnight for a legitimate, intended, REPEATING shape says the gate is
      # missing a case, and it records as "someone bypassed a safety check",
      # which is the wrong audit trail for the normal path of an approved
      # campaign.
      #
      # WHAT IS NOT DROPPED — and this is the half that matters. The gate's value
      # here was never the refusal, it is the RECORD. Losing the sentence is how
      # "we submitted it" quietly becomes "we're listed there" in a later report.
      # So this arm still MEASURES the PR's state and writes it into the result:
      # what was submitted, where, whether it is merged, and whose decision that
      # is. A close on this arm asserts the SUBMISSION, never the acceptance.
      #
      # Deliberately NOT exempted from the gh-reachability guard above: recording
      # "not merged" without reading it would be the assertion this arm exists to
      # avoid making.
      if [[ -n "$_dref" ]] && _gate_foreign_delivery "$_dref"; then
        local _fslug _fowner _fstate _fwhat
        _fslug=$(_gate_slug_from_url "$_dref")
        _fowner="${_fslug%%/*}"
        _fstate=$(_gate_gh "$_ghtok" 0 pr view "$_dref" --json state -q '.state' 2>/dev/null || echo "")
        # Same DIVE-2720 normalisation as the owned path: gh renders a missing
        # .state as the four-character string 'null', and a successful query that
        # answered nothing is the same epistemic state as one that never ran.
        [[ "$_fstate" == "null" ]] && _fstate=""
        case "$_fstate" in
          MERGED) _fwhat="MERGED — ${_fowner} accepted it" ;;
          OPEN)   _fwhat="OPEN (not merged) — awaiting ${_fowner}, who alone can merge it" ;;
          CLOSED) _fwhat="CLOSED WITHOUT MERGE by ${_fowner} — the submission was declined or superseded" ;;
          *)      _fwhat="state NOT READ (the query did not answer) — this is 'not checked', not 'not merged'" ;;
        esac
        _task_store_audit_log "task.foreign-delivery" ok 0 -- "$ident" "foreign_repo=$_fslug ref=$_dref state=${_fstate:-unread}"
        warn "$ident: delivery $_dref is a submission into $_fslug, a repository we do not own — the merged-to-main gate does not apply (DIVE-3458). MEASURED: $_fwhat. This close asserts the SUBMISSION was made; it does NOT assert that $_fowner accepted it."
        _mg_foreign="[delivery: $_dref submitted to $_fslug, a repository outside our control. MEASURED at close: ${_fwhat}. Merging is ${_fowner}'s decision, not ours — this close records the SUBMISSION and asserts nothing about its acceptance. (DIVE-3458)]"
      elif [[ -n "$_dref" ]]; then
        # DIVE-1955: a delivery_ref that is a full pull URL carries its own repo and
        # `gh pr view <url>` needs no --repo. A BARE delivery_ref (`#6`, `6`) does
        # not identify a pull request at all, and this is the fail-CLOSED declared
        # path — so rather than resolve it against the CLI constant and hand back a
        # confident verdict about some other repo's #6, refuse and ask for the URL.
        # No live task carries a bare delivery_ref (all 7 are URLs, checked
        # 2026-07-25); this exists so the shape can never be introduced silently.
        if ! [[ "$_dref" =~ ^https?:// ]]; then
          local _qd; _qd=$(_gate_resolve_qualified "|${_dref#\#}" "$_ghtok" "$ident" "$_task_slug")
          if [[ -z "$_qd" || "$_qd" == AMBIGUOUS\|* ]]; then
            policy_refuse "$E_CONFLICT" done-with-ambiguous-delivery-ref DIVE-1955 "$ident" "$ident cannot close: delivery_ref \"$_dref\" is a bare PR number and repos collide — re-bind with the full PR url"
          fi
          _dref="https://github.com/${_qd%%|*}/pull/${_dref#\#}"
          warn "$ident: bare delivery_ref resolved to $_dref by ident evidence (DIVE-1955) — bind the full URL next time."
        fi
        local _state _merged
        # DIVE-2770 considered joining these two reads into one (they ask for the
        # SAME PR, and the credential-free rail draws on a 60-request hourly budget
        # shared by the whole host). It is REVERTED on purpose: five sibling
        # harnesses stub `gh` by dispatching on the exact `-q` filter string, so
        # changing the filter silently returns nothing and reads as a merge-gate
        # failure in files that have nothing to do with this rail. Saving two
        # requests is not worth editing five fixtures, each edit being a chance to
        # weaken a guard. The cost is instead made VISIBLE and asserted —
        # tests/task_merge_gate_anon_rail_unit.sh T9 pins how many requests one
        # graded close spends, so a future change that multiplies it is caught.
        # DIVE-9192: a COMMIT URL (a direct-to-main repo has no pull request) is
        # read by the ONE landing reader, `_merge_landed_probe`, never by `gh pr
        # view` — the second, pull-only reader DIVE-5758 says must not exist.
        # Measured on DIVE-9106: merge-landed recorded the sha on the default
        # branch, then this gate refused the close as "merge is UNKNOWN".
        # MERGED carries the landed sha (read again by the DIVE-2656 check below),
        # OPEN carries the probe's reason as the state, UNKNOWN leaves it empty.
        local _cu_landed="" _cu_commit=0
        if declare -F _task_is_commit_url >/dev/null 2>&1 && _task_is_commit_url "$_dref" \
           && declare -F _merge_landed_probe >/dev/null 2>&1; then
          _cu_commit=1
          local _clp _clrest
          _clp=$(_merge_landed_probe "$_dref" "$(_gate_slug_from_url "$_dref")" 2>/dev/null) || _clp=""
          _clrest="${_clp#*$'\x1f'}"; _state=""; _merged=""
          case "${_clp%%$'\x1f'*}" in
            MERGED) _state=MERGED; _cu_landed="${_clrest%%$'\x1f'*}"; _merged="${_clrest#*$'\x1f'}" ;;
            OPEN)   _state="${_clrest:-not on the default branch}" ;;
          esac
        else
          _state=$(_gate_gh "$_ghtok" 0 pr view "$_dref" --json state,mergedAt -q '.state' 2>/dev/null || echo "")
          _merged=$(_gate_gh "$_ghtok" 0 pr view "$_dref" --json state,mergedAt -q '.mergedAt' 2>/dev/null || echo "")
        fi
        # DIVE-2720: NORMALISE the literal 'null' to empty, at CAPTURE, so every
        # reader below inherits it. `gh -q .state` renders a MISSING .state as the
        # four-character string 'null' — not empty — so a SUCCESSFUL query with an
        # unusable payload slipped the `-z "$_state"` guard below and landed on the
        # DIVE-1830 refusal, which printed "not merged to main yet (..., state=null
        # — MEASURED, not assumed)". Same defect class as DIVE-2318/2705 by a third
        # route: the earlier two reached it through a FAILED call, this one through a
        # call that succeeded and answered nothing. jq's null and a query that never
        # returned are the same epistemic state — unresolved — so they get the same
        # representation here rather than a second parallel branch that can drift
        # from the first. Line ~3265 already special-cased 'null' for _merged and
        # nothing did for _state; that asymmetry was the hole.
        if [[ "$_state" == "null" ]]; then _state=""; fi
        # DIVE-2318: an EMPTY state is "the question was not answered", not "the answer
        # was no". A token is present by here (guarded above), so an empty state means
        # the query itself failed — network, timeout, a PR/repo this token cannot see,
        # a deleted PR, an unparseable payload. The old single branch collapsed that
        # into "not merged to main yet ... state=unknown", which asserts a merge verdict
        # nobody measured. Own slug, because a refusal record that cannot answer WHICH
        # of the two happened is the same defect one level down.
        if [[ -z "$_state" ]]; then
          # DIVE-2770: WHICH unresolved is this? A caller that holds a rail got an
          # empty answer from it; a caller that holds nothing never had one to get an
          # empty answer from — the anonymous rail simply cannot see a private repo.
          # Printing "a gh credential resolved" at a seat that has never held one is
          # DIVE-2318's own defect one refusal further down, so route by what the
          # caller actually holds rather than by what it could reach.
          if ! _gate_gh_credentialed "$_ghtok"; then
            _gate_refuse_no_rail "$ident" "$_dref"
          fi
          local _ur_hint="gh pr view $_dref --json state,mergedAt"
          (( _cu_commit )) && _ur_hint="5dive task merge-landed $ident"
          policy_refuse "$E_CONFLICT" done-pr-state-unresolved DIVE-2318 "$ident" "$ident cannot close: gh could not read $_dref, so the merge is UNKNOWN, not absent — check by hand ($_ur_hint) and re-run, or task cancel to abandon."
        fi
        # DIVE-4137: THE MERGE IS THE STEP WHERE GRADED WORK SITS.
        #
        # lodar, Telegram 2026-09-09 04:22Z: "10 PRs and 21 branches on the
        # 5dive-ai/5dive — i think something is wrong with our merging to main or
        # we forgetting to merge". Nine were open, none forgotten, all inside the
        # maker->verifier->merge pipeline; four were graded PASS and waiting for
        # someone to press a button on a pull request that was already clean and
        # green. The verifier that proved the head is the seat with the freshest
        # evidence, and it did nothing with it.
        #
        # So: BEFORE refusing this close for "not merged", ask whether this caller
        # may simply finish it, and if so, do. On success the state is re-read and
        # the block below sees MERGED — every downstream check still runs on the
        # merge that just happened, including DIVE-2656's comparison of the sha
        # that LANDED against the sha the verifier says it GRADED. That is why the
        # merge goes here and not in `task verify`: this is the only place where
        # the row's own acceptance evidence is re-derived afterwards.
        #
        # THREE THINGS BOUND IT, and none of them is new authority:
        #  1. STANDING is `_merge_do`'s, re-derived AS ROOT from the row over
        #     `_TASKS_TFV_SQL AND graded_by = <this seat>` — this caller must have
        #     graded this row PASS itself. We do not widen that predicate; the
        #     preflight here only makes the refusal readable.
        #  2. THE DISPOSITION must say `merge` — clean and mergeable AT THE GRADED
        #     SHA, required checks green, and not a path a person has to look at
        #     (CODEOWNERS, schema, a user-facing surface). Every unknown is a hold.
        #  3. IT ONLY EVER CONVERTS A REFUSAL INTO A MERGE-THEN-RECHECK. If any of
        #     it declines or fails, `_state` is untouched and the refusal below
        #     fires exactly as it does today. There is no path on which this makes
        #     a close accept something the gate would otherwise have rejected.
        if [[ "$_state" == "OPEN" ]] && declare -F _merge_disp_probe >/dev/null 2>&1; then
          local _am_actor _am_stand _am_disp="" _am_graded
          _am_actor=$(task_actor)   # bare, as every other actor read in this file; `cli` is the "unattributable" sentinel and simply fails the standing test
          _am_stand=$(db "SELECT COUNT(*) FROM tasks WHERE id=${id} AND $(_task_merge_standing_sql "$_am_actor");" 2>/dev/null || printf 0)
          if [[ "$_am_stand" == "1" ]]; then
            # The graded sha comes from the row's RESULT — the verifier's own
            # labelled statement (DIVE-2656's fence) — never from this close's
            # freshly-typed text, which the closer could tune to match the head.
            _am_graded=$(_gate_graded_sha "$(db "SELECT COALESCE(result,'') FROM tasks WHERE id=${id};")")
            _am_disp=$(_merge_disp_probe "$_dref" "$_am_graded" 2>/dev/null) || _am_disp=""
            if [[ "$_am_disp" == "merge" ]]; then
              # In its own function since DIVE-4428 iteration 2 so the harness can
              # EXECUTE it: graded at source only, a branch that no longer fires is
              # indistinguishable from one that does (measured — a mutant replacing
              # the disposition test with `false` passed every source-level arm).
              # `|| _am_re=""` IS LOAD-BEARING (DIVE-4428 iteration 3). The product
              # runs under `set -euo pipefail` (src/header.sh); an assignment's rc
              # IS its command substitution's rc, so an unguarded `_am_re=$(...)`
              # kills the whole close the moment the rail REFUSES — the operator
              # gets "exited 1 without reporting a reason" instead of the refusal
              # that line 1264 below is written to print. Before the iteration-2
              # extraction the same body sat inside an `if`, where set -e is
              # suppressed. This is the same `|| x=""` remedy as the DIVE-2603 note
              # at :1983 and the DIVE-3340 note at :793, and it restores the exact
              # post-condition the `[[ -n "$_am_re" ]]` test below already reads.
              local _am_re; _am_re=$(_merge_at_close_do "$ident" "$_dref" "$_am_actor" "$_am_graded" "$_ghtok" "$id") || _am_re=""
              if [[ -n "$_am_re" ]]; then
                _state="${_am_re%%|*}"
                local _am_rest="${_am_re#*|}"; _merged="${_am_rest%%|*}"
              fi
            fi
          fi
        fi
        if [[ "$_state" != "MERGED" || -z "$_merged" || "$_merged" == "null" ]]; then
          # DIVE-3458 ARM 2: THE PR IS NOT MERGED AND THE WORK IS ON MAIN ANYWAY.
          #
          # Measured on DIVE-3292: delivery_ref pull/629 CLOSED, merged=null, while
          # fd945c2 ("docs(changelog): … (DIVE-3292)") is an ancestor of origin/main.
          # The change LANDED — as a direct commit, with the PR closed rather than
          # merged. This gate read only the PR's merge flag, so it could not tell
          # "delivered by another route" from "never delivered", and the remedy it
          # printed was IMPOSSIBLE TO PERFORM: you cannot merge a closed PR whose
          # content is already in main. `--force-merge-gate` does not reach here
          # either (main2's source read: the flag escapes gates that RAN AND
          # DISAGREED, never this binding check), so the row was unclosable from any
          # seat by any means.
          #
          # The predicate is the one this gate already trusts everywhere else — is
          # the work on main — asked with the machinery DIVE-2101/2120 built:
          # ATTRIBUTION, a commit ON MAIN whose SUBJECT names the ident.
          #
          # DIVE-3534: THIS ARM USED TO REQUIRE THE PR HEAD'S ANCESTRY TOO, AND THAT
          # REFUSED ITS OWN CANONICAL ROW. Measured by olivia on the bundle that
          # carries this arm (0.19.39): DIVE-3292's PR 629 head is e2bad22, which is
          # NOT an ancestor of main; what landed is fd945c2, a DIFFERENT commit. That
          # is not an accident of one row — "landed by another route" MEANS the work
          # came in as a different commit, so the abandoned PR tip is precisely the
          # sha that is not on main. Requiring ancestry-of-the-PR-head AND attribution
          # made the two operands mutually exclusive on the exact shape this arm was
          # written for, and it left DIVE-3292 unclosable from any seat by any means —
          # the precise condition DIVE-3458 was filed to remove.
          #
          # So attribution is the ONLY acceptor here, exactly as DIVE-2120/2184 already
          # made it on the `Branch:` path below (see the long note at the _attr_slug
          # search — "if you are changing acceptance, change attribution"). This arm had
          # replicated the pre-DIVE-2120 shape that ticket exists to correct.
          #
          # THE DIVE-2101 VACUITY CONCERN IS ANSWERED BY THE SAME MOVE, not dropped:
          # vacuity was a hazard of ANCESTRY (an EMPTY branch's tip IS main's tip, so
          # ancestry is trivially true of it). Attribution is measured against main's
          # commit SUBJECTS, and an empty branch contributes no commit naming the ident
          # to main — so there is nothing to mistake for delivery. Vacuity is
          # structurally impossible here rather than separately guarded.
          #
          # Ancestry survives as DIAGNOSTIC context in the messages only. It cannot
          # accept anything on its own, and it can no longer BLOCK an acceptance —
          # which also makes a deleted branch (routine on a closed PR, DIVE-2120) stop
          # being fatal here: an unreadable head costs a diagnostic, not the close.
          #
          # Fail-safe direction is unchanged: attribution returning EMPTY (no token,
          # API down) or `bound:<n>` (the scan hit its walk bound without exhausting
          # main) DECLINES the acceptance and falls through to the refusal below
          # exactly as if this arm did not exist. It can only ever ADD an acceptance on
          # measured evidence, never manufacture a refusal.
          local _cu_slug _cu_shas _cu_head="" _cu_anc="" _cu_attr="" _cu_diag="" _cu_q=""
          _cu_slug=$(_gate_slug_from_url "$_dref")
          if [[ -n "$_cu_slug" ]]; then
            _cu_attr=$(_gate_branch_ident_on_main "$_cu_slug" "" "$_ghtok" "$ident")
            # Diagnostic only, and read AFTER the acceptor: a closed PR's branch is
            # routinely deleted, so this is the probe most likely to answer nothing.
            _cu_shas=$(_gate_pr_shas "$_dref" "$_ghtok" "$_cu_slug")
            _cu_head="${_cu_shas%%|*}"
            [[ -n "$_cu_head" ]] && _cu_anc=$(_gate_branch_ancestry "$_cu_slug" "$_cu_head" "$_ghtok")
          fi
          # Rendered once, into a variable: a nested ${x:+ … ${y} … } inside the
          # sentences below is a parse error, not a formatting preference.
          [[ -n "$_cu_head" ]] \
            && _cu_diag=" PR head ${_cu_head:0:12} ancestry=${_cu_anc:-unread} — DIAGNOSTIC ONLY, it neither accepts nor blocks (DIVE-3534)."
          # DIVE-4337: WHICH OF THE THREE OPEN STATES THIS IS. An OPEN pull request
          # on a queue-protected branch is queued, ejected-unmerged, or never
          # pressed, and until this read the refusal below said the same sentence
          # for all three — so the merge owner could not tell "wait" from "press
          # it" from "it was rejected and nothing said so". Diagnostic only: it
          # never accepts and never manufactures a refusal, exactly like ancestry
          # above. Read only on OPEN, so a CLOSED row and every accepting path
          # pay nothing for it.
          if [[ "$_state" == "OPEN" && -n "$_cu_slug" ]] && declare -F _gate_pr_queue_state >/dev/null 2>&1; then
            _cu_q=" $(_gate_mq_note "$(_gate_pr_queue_state "$_dref" "$_ghtok" "$_cu_slug")")"
          fi
          if [[ "$_cu_attr" == "1" ]]; then
            _task_store_audit_log "task.landed-without-merge" ok 0 -- "$ident" "ref=$_dref state=$_state head=${_cu_head:-unread} ancestry=${_cu_anc:-unread} slug=$_cu_slug"
            # Say what was MEASURED and claim no more. A subject scan cannot tell a
            # direct commit from a squash that landed in some other PR, and — the
            # DIVE-3534 case — the PR's own head is typically NOT on main here.
            # Claiming ancestry in this sentence described a shape that cannot occur.
            warn "$ident: $_dref is NOT merged (state=$_state, measured) but a commit on ${FIVE_GATE_MAIN_BRANCH:-main} in $_cu_slug names $ident in its SUBJECT — the work LANDED BY ANOTHER ROUTE (DIVE-3458/3534). done=merged-to-main satisfied on ATTRIBUTION, not on the PR's merge flag.$_cu_diag$(_gate_merged_not_deployed "$_cu_slug")"
            _mg_foreign="[delivery: $_dref is CLOSED/UNMERGED (state=$_state), and the work is nonetheless ON ${FIVE_GATE_MAIN_BRANCH:-main} in $_cu_slug — a commit subject on main names $ident. Closed on ATTRIBUTION, NOT on the pull request's merge flag and NOT on the PR head's ancestry.$_cu_diag (DIVE-3458/3534)]"
          elif [[ "$_state" == "CLOSED" && -z "$_cu_attr" ]] \
               && _gate_merge_proof_ok "$_mg_proof_at" "$_mg_proof_ref" "$_dref"; then
            # DIVE-6562: THE STATE WAS READABLE AND MAIN WAS NOT. Measured on
            # DIVE-6554: #715 landed as 76edbd7da (direct commit, PR CLOSED,
            # mergedAt null) — the shape a merge now produces (DIVE-6543, "a merge
            # lands only the graded commit"). From quinn's seat `pr view` answers
            # CLOSED, so the DIVE-3823 rail above is skipped as ANSWERABLE, while
            # the subject scan of main 404s, so attribution is EMPTY and nothing
            # accepted. `--force-merge-gate` does not reach this branch, so no seat
            # could close a row whose work is on main.
            #
            # The recorded proof fills ONLY the operand that could not be read. A
            # measured 0 or bound:* is an answer and still refuses; an OPEN PR is
            # an answer that contradicts the proof, and the API wins. Same binding
            # rule as DIVE-3823: a proof stamped on a re-pointed ref is inert.
            _task_store_audit_log "task.merge-proof-close" ok 0 -- \
              "$ident" "ref=$_mg_proof_ref" "proved_by=$_mg_proof_by" "at=$_mg_proof_at" "cmd=$_mg_proof_cmd" "state=$_state" "attribution=unread"
            warn "$ident: $_dref is NOT merged (state=$_state, measured), and whether any commit subject on ${FIVE_GATE_MAIN_BRANCH:-main} in ${_cu_slug:-its repo} names $ident COULD NOT BE READ from this seat. So it is closing on RECORDED MACHINE EVIDENCE instead (DIVE-6562/3823, audited): '$_mg_proof_by' ran \`$_mg_proof_cmd\` against $_mg_proof_ref at $_mg_proof_at and it exited 0. That is an attestation by a named seat, not an API answer — if the two ever disagree, the API is right.$_cu_diag"
            _mg_foreign="[delivery: $_dref is CLOSED/UNMERGED (state=$_state); the main-branch subject scan could not be read, so this closed on a MERGE PROOF recorded by '$_mg_proof_by' at $_mg_proof_at against this binding — NOT on the pull request's merge flag and NOT on attribution. (DIVE-6562)]"
          else
            # Name what was MEASURED and why, so the refusal cannot print advice the
            # reader is unable to follow. A CLOSED PR gets the remedy that exists.
            # Keyed on ATTRIBUTION, because that is the operand that accepts; ancestry
            # is appended as context and is never the stated reason.
            local _cu_why="" _cu_fix="merge it, then task done"
            (( _cu_commit )) && _cu_fix="that commit is not on the default branch — land it there (or re-point the binding with \`task deliver $ident --pr=<url>\`), then task done"
            case "$_cu_attr" in
              0) _cu_why=" NO commit subject on main names $ident, so the work has not landed by another route either." ;;
              bound:*) _cu_why=" No commit subject on main names $ident within the scan bound (${_cu_attr#bound:} COMMITS WALKED in $_cu_slug) — main's history was NOT exhausted, so this is unresolved, not ruled out; re-run, or raise FIVE_GATE_ANCESTRY_SCAN." ;;
              *) _cu_why=" Whether any commit subject on main names $ident COULD NOT BE READ, so 'landed by another route' is unresolved here, not ruled out." ;;
            esac
            [[ "$_cu_anc" == "1" ]] \
              && _cu_why="$_cu_why Its head ${_cu_head:0:12} IS on main, which on its own is what an EMPTY branch looks like — ancestry alone would accept a row that delivered nothing (DIVE-2101), so it cannot close this."
            [[ "$_state" == "CLOSED" ]] \
              && _cu_fix="it is CLOSED, so it cannot be merged — if the work landed another way, land or cite a commit on main whose SUBJECT names $ident and re-run; if it landed in a different PR, re-point the binding (\`task deliver $ident --pr=<url>\`); if it was closed ON PURPOSE and nothing of it will land, record that (\`5dive task merge-declined $ident --reason=<why>\`) and close with \`5dive task done $ident --no-pr\` (DIVE-7779, audited); otherwise this row is not done"
            policy_refuse "$E_CONFLICT" done-before-pr-merged DIVE-1830 "$ident" "$ident cannot close: $_dref is not merged to main (state=$_state, measured).$_cu_why$_cu_q — $_cu_fix"
          fi
        fi
        # DIVE-2656: MERGED is not the same as MERGED-WHAT-THE-VERIFIER-GRADED.
        #
        # ORIGIN, measured: PR #425 (DIVE-2654) carried the commit main2 had
        # REJECTED while GitHub read CLEAN / MERGEABLE / 14 checks green. The
        # graded fix existed only on dev2's local branch and was never pushed.
        # Every predicate above this line was satisfied and every one of them was
        # answering a question about the PR, not about the VERDICT. A merge was
        # one command from landing rejected code and it was caught by hand.
        #
        # The check is an EQUALITY between two shas: the one the verifier NAMED
        # in its result (`graded-sha: <hex>`) and the one the PR actually carried
        # (head, or the merge commit — see _gate_pr_shas for why both). It is
        # explicitly NOT ancestry: a squash rewrites the sha, so ancestry against
        # a stated sha false-REDs every squash-merged PR
        # (community/wiki/a-stored-graded-sha-cannot-survive-a-squash-merge.md).
        #
        # WHY IT IS WORTH MORE THAN THE ROWS IT CATCHES, and this is main's
        # argument rather than mine: A CHECK THAT FORCES A PATH TO RUN FINDS MORE
        # THAN A CHECK THAT INSPECTS IT. On the night this was filed two fail-opens
        # sat on one path and suppressed each other — agent-main2 could not sign a
        # gate proof (three gates answered with an EMPTY signature, never failing),
        # and the graded fix was never pushed. Each defect's SYMPTOM was the other
        # defect's ABSENCE, so inspecting either in isolation surfaced nothing.
        # Comparing the stated sha to the merged one EXERCISES the delivery step on
        # every close, which is what makes a pair like that observable at all.
        #
        # OPT-IN BY CONSTRUCTION, and that is deliberate: it fires only when the
        # result MAKES the claim. A verifier that says nothing gets a nudge, never
        # a refusal — the enabling half costs nothing, so it must not be able to
        # block a close on a row whose verifier has not adopted the form yet.
        local _graded; _graded=$(_gate_graded_sha "$result")
        if [[ -n "$_graded" ]]; then
          local _prshas _headsha _mcsha
          # DIVE-9192: a landed commit's head IS the sha the probe read on the
          # default branch; `pr view` has nothing to say about it.
          if [[ -n "$_cu_landed" ]]; then _prshas="$_cu_landed|$_cu_landed"
          else _prshas=$(_gate_pr_shas "$_dref" "$_ghtok" "$(_gate_slug_from_url "$_dref")"); fi
          _headsha="${_prshas%%|*}"; _mcsha="${_prshas##*|}"
          _headsha="${_headsha,,}"; _mcsha="${_mcsha,,}"
          if [[ -z "$_headsha" && -z "$_mcsha" ]]; then
            # DIVE-2318's rule, one level down: a query that did not run is not a
            # mismatch. Say NOT CHECKED out loud rather than accepting silently —
            # the close proceeds, but nobody may later read it as "the shas matched".
            warn "$ident: the result states graded-sha $_graded, but $_dref's head/merge sha COULD NOT BE READ — the comparison did NOT run (DIVE-2656). This is 'not checked', not 'matched'; verify by hand with \`gh pr view $_dref --json headRefOid,mergeCommit\`."
          elif [[ ( -n "$_headsha" && "$_headsha" == "$_graded"* ) || ( -n "$_mcsha" && "$_mcsha" == "$_graded"* ) ]]; then
            step "$ident: graded-sha $_graded matches $_dref (head ${_headsha:0:12}${_mcsha:+, merge ${_mcsha:0:12}}) — the merged work IS the graded work (DIVE-2656)."
          elif [[ $force_merge_gate -eq 1 ]]; then
            _task_store_audit_log "task.force-merge-gate" ok 0 -- "$ident" "override_graded_sha_mismatch=$_dref graded=$_graded head=$_headsha merge=$_mcsha"
            warn "$ident: graded-sha $_graded matches NEITHER $_dref's head ($_headsha) nor its merge commit ($_mcsha) — closing anyway (--force-merge-gate, audited)."
          else
            policy_refuse "$E_CONFLICT" done-graded-sha-not-the-merged-sha DIVE-2656 "$ident" "$ident cannot close: its result states it graded $_graded, but $_dref merged ${_headsha:+head $_headsha}${_headsha:+${_mcsha:+ / }}${_mcsha:+merge commit $_mcsha} — the sha that was GRADED is not the sha that LANDED (DIVE-2656; MEASURED, both operands read from GitHub). A merged PR is not evidence the verdict was cleared: on a maker->verifier loop the maker can push after the verdict, or fix in a NEW PR and leave this row bound to the old one, and every other check on this gate would still pass. Resolve it, do not route around it: if the graded work is in a different PR, re-point the binding (\`task deliver $ident --pr=<url>\`) and close against that; if this PR is right and the sha statement is stale, re-grade the head that actually merged and state THAT sha. \`task done $ident --force-merge-gate\` overrides (audited) — use it only when you have confirmed by hand that the merged content is the graded content."
          fi
        elif [[ "$(db "SELECT CASE WHEN maker_agent IS NOT NULL AND verifier IS NOT NULL AND verifier<>'' THEN 1 ELSE 0 END FROM tasks WHERE id=${id};")" == "1" ]]; then
          # PART 2, the enabling half — a NUDGE until DIVE-2940, a REFUSAL after it.
          #
          # WHY IT CHANGED, measured by olivia over three closes by one seat:
          # DIVE-2862 (08-07), DIVE-2891 (08-08), DIVE-2867 (08-09). The warn below
          # is correct about the world and useless to the person reading it, because
          # of WHEN it prints: the result row is already written by the time it
          # appears. Its printed remedy ("state the sha you graded") is advice for
          # the NEXT row, not an action available on this one — the
          # community/wiki/a-gates-printed-remedy-must-be-reachable-from-the-state-
          # it-fires-in shape. Prose remedy issued three times, missed three times,
          # because the omission happens while DRAFTING and nothing checked at the
          # keystroke.
          #
          # A pre-close refusal costs a retry and returns the one thing the warn
          # cannot: the draft, still editable, before anything is committed.
          #
          # WHAT THE ORIGINAL OPT-IN-BY-CONSTRUCTION NOTE ABOVE GOT RIGHT, and why
          # this does not contradict it: that note argues the ENABLING half must not
          # block "a row whose verifier has not adopted the form yet". True while the
          # form was new. The scope here is far narrower than "has a verifier" — it
          # is the intersection of (maker AND verifier set) AND (a delivery PR bound)
          # AND (that PR MEASURED as merged). Every predicate above this line has
          # already passed. On that population the sha is not a convention, it is the
          # missing operand of a guard the row is otherwise fully wired for.
          #
          # NOT a repair-vs-loss argument, and this is worth stating because the
          # filing said the field was frozen and it is NOT: `task done <id>
          # --append-result --result=...` writes a closed row and re-runs this gate
          # (DIVE-2464/2476; measured by olivia on DIVE-2760, where an appended sha
          # produced the confirmation the first close could not). So the warn was
          # never unrepairable data loss. It was an ERRAND — undiscoverable from the
          # warn's own text, which names no such path — and the refusal exists to
          # convert an errand nobody runs into a retry nobody can skip.
          if [[ $no_graded_sha -eq 1 ]]; then
            _task_store_audit_log "task.no-graded-sha" ok 0 -- "$ident" "closed_without_graded_sha=$_dref"
            warn "$ident: closed on a maker->verifier loop with no \`graded-sha: <sha>\` in the result (--no-graded-sha, audited), so the DIVE-2656 head-vs-graded comparison did NOT run — $_dref merged unverified against any stated verdict."
          else
            policy_refuse "$E_CONFLICT" done-without-graded-sha DIVE-2940 "$ident" "$ident cannot close: it is a maker->verifier loop row whose delivery PR $_dref is MEASURED as merged, but the result states no \`graded-sha: <7-40 hex>\`, so the DIVE-2656 head-vs-graded comparison has no second operand and CANNOT RUN (DIVE-2940). This is 'not checked', not 'matched' — nothing here has established that what merged is what was graded. NOTHING IS WRITTEN YET and your draft is still editable, which is the whole reason this fires before the close rather than after it: re-run with the sha you actually graded on the first line of the result (\`graded-sha: <sha>\`), and the gate will compare it to $_dref's head and merge commit and tell you which. Read the sha you graded from the PR itself, do NOT copy it from this message or from a handoff — \`gh pr view $_dref --json headRefOid,mergeCommit\`, or credential-free \`git ls-remote <repo-url> refs/pull/<N>/head\`. If you genuinely graded nothing sha-shaped (a docs row, a decision, work you did not grade yourself), that is a real case and it has a declared, audited escape: \`task done $ident --no-graded-sha\`. Use the escape rather than inventing a sha — a wrong sha here does not fail loudly, it MATCHES nothing and converts this refusal into the DIVE-2656 mismatch refusal one branch up."
          fi
        fi
        # DIVE-1935: MERGED is not the same as GREEN.
        # Slug pairing: this DECLARED-binding site is `done-after-red-merge`; the
        # prose/result site below is `done-after-named-red-merge`, mirroring the
        # existing done-before-pr-merged / done-before-named-pr-merged pair. They
        # must NOT share a slug: policy_refusals is the series DIVE-1922 was about,
        # and one name for two causes cannot answer WHICH binding caught a red merge
        # — a record that preserves that something happened but not what is a smaller
        # version of the defect this whole ticket is against. tests/policy_refusals_unit.sh
        # asserts slug uniqueness structurally and is what caught the collision. #156 was red on its own new
        # unit test, and a red PR can still be merged (admin/bypass merge), which
        # lands work whose own test says it doesn't do what the result claims.
        # Refuse only on a POSITIVE failure signal — pending/absent checks are a
        # loud note, not a block, so a slow or check-less repo never stalls.
        # `--force-merge-gate` is the audited escape (a flaky post-merge run must
        # not make a landed task permanently unclosable).
        # DIVE-1955: the ref is a URL by here, so it carries its own repo — pass that
        # slug, not the CLI constant, so nothing on this path depends on the default.
        local _rollup; _rollup=$(_gate_pr_state "$_dref" "$_ghtok" "$(_gate_slug_from_url "$_dref")")
        case "${_rollup##*|}" in
          FAILURE)
            if [[ $force_merge_gate -eq 1 ]]; then
              # DIVE-2054 (judgment call, not a mechanical sweep): a pure task-store
              # override record (ident + which PR was forced) — no delivery/identity
              # component like the 5389/5638/3264 exemptions carry, and its sibling
              # "task.merge-gate-unverified" a few lines below was already fenced by
              # DIVE-2010. Fenced for consistency within the same merge-gate family.
              _task_store_audit_log "task.force-merge-gate" ok 0 -- "$ident" "override_red_merge=$_dref"
              warn "$ident: delivery PR $_dref merged with FAILING checks — closing anyway (--force-merge-gate, audited)."
            else
              policy_refuse "$E_CONFLICT" done-after-red-merge DIVE-1935 "$ident" "$ident cannot close: $_dref is merged but its checks are RED — fix main, then task done"
            fi
            ;;
          '') warn "$ident: could not verify the check status of $_dref (no gh token / network / gh) — merged-state confirmed, checks UNVERIFIED."
              _mg_unverified="${_mg_unverified:+$_mg_unverified; }checks of $_dref unresolved (merged-state confirmed)" ;;
        esac
        # DIVE-2641: THE FOURTH ACCEPTING PATH, and until now the SILENT one. The row
        # bound a delivery_ref, the PR is MERGED (every refusal above returned), and
        # this path printed nothing at all — so the most common close route in the
        # product was the one arm that could not carry the deployed-vs-merged note, and
        # patching only the three arms that already spoke would have re-created the
        # defect for exactly the rows that bind a PR. Same reasoning DIVE-2217 applied
        # to the merged-PR arm below: an accept that says nothing is indistinguishable
        # from every other accept in the durable operator record.
        warn "$ident: delivery PR $_dref is MERGED (at $_merged) — GitHub's merged-PR record on the DECLARED delivery is the accepting evidence. done=merged-to-main satisfied.$(_gate_merged_not_deployed "$(_gate_slug_from_url "$_dref")")"
      else
        # DIVE-1955: a `Branch:` line names no repo, so this used to look for the
        # merged PR in the CLI repo ONLY — an api/frontend branch could never satisfy
        # its own fail-CLOSED gate. Search the task's declared repo when it has one,
        # else every known repo, and pass if the branch landed in ANY of them.
        #
        # DIVE-2101: TWO independent ways to satisfy done=merged-to-main here, tried
        # per repo in this order:
        #   1. ANCESTRY — the branch tip is an ancestor of that repo's main.
        #   2. a MERGED PR for the branch (the DIVE-1955 search, unchanged).
        # Ancestry is not a relaxation, it is the SAME requirement measured directly:
        # "a PR was merged" is a proxy artifact for "the code is in main", and the
        # DELEGATED-PUSH path (DIVE-1496 — how an agent without gh auth lands a branch
        # at all) produces the fact without ever producing the artifact. Measured on
        # DIVE-2051: work provably 0 commits ahead of main, no PR possible (its diff
        # would be EMPTY), and the gate refused forever. That is unsatisfiable, not
        # strict, and it is the standing shape of every delegated push.
        #   DIVE-2184 — THIS PARAGRAPH USED TO DESCRIBE PRE-DIVE-2120 SEMANTICS AND WAS
        # FALSE. It said "Ancestry PASSING is sufficient" and "Acceptance needs BOTH
        # halves ... Neither half alone closes anything". Both are wrong now, and the
        # wrong version is what the close message was written against, which is how it
        # came to claim ancestry for a squash-merged PR. Corrected against MEASUREMENT,
        # not reading (olivia, DIVE-2184 iteration 1):
        #   * stub _gate_branch_ident_on_main to 0, leave ancestry passing -> the
        #     ancestor case REFUSES. Attribution is NECESSARY.
        #   * stub _gate_branch_ancestry to 0, leave attribution passing -> the same
        #     case still CLOSES. Ancestry is neither necessary nor sufficient.
        #   SO: SINCE DIVE-2120, ATTRIBUTION IS THE ONLY THING THAT ACCEPTS on this
        # path — some commit reachable from main names this ident in its subject
        # (_gate_branch_ident_on_main). _gate_branch_ancestry survives as diagnostic
        # context in the refusal text; it cannot close anything on its own. If you are
        # changing acceptance, change attribution — ancestry is not a lever any more.
        #   The empty-branch hazard the old text worried about is still covered, by
        # attribution alone rather than by a second half: a branch with ZERO commits
        # has a tip that IS on main, so ancestry is trivially true of it, but no commit
        # names the ident, so it is refused. That is why vacuity is structurally
        # impossible here instead of separately guarded.
        #   Squash-merges still close, and this is the case that produced the ticket:
        # a squash rewrites the sha, so the branch tip is NOT an ancestor of main even
        # though the content is in. Attribution finds it anyway, because the squash
        # commit subject carries the ident.
        local _slug _bmerged="" _merged_slug="" _searched="" _attr_slug="" _anc="" _attr="" _anc_novac="" _attr_bound="" _attr_unreach="" _attr_scope="" _attr_unreach_note=""
        while IFS= read -r _slug; do
          [[ -n "$_slug" ]] || continue
          _searched="${_searched:+$_searched, }$_slug"
          # DIVE-2120: attribution is measured against MAIN now, so it no longer depends on
          # the branch ref existing — a merged-and-DELETED branch was byte-identical to one
          # that never existed. Acceptance is the attribution alone: a commit ON MAIN whose
          # SUBJECT names the ident IS work on main, which is the property ancestry existed
          # to establish. Vacuity becomes structurally impossible rather than separately
          # guarded — an empty branch contributes no such commit.
          _attr=$(_gate_branch_ident_on_main "$_slug" "$_branch" "$_ghtok" "$ident")
          if [[ "$_attr" == "1" ]]; then _attr_slug="$_slug"; break; fi
          # bound:<walked> — carry every bound-hit repo and ITS OWN measured count into
          # the refusal. DIVE-2266: overwriting this on each pass named only the last
          # member of a set search, and a detached count cannot describe multiple repos.
          [[ "$_attr" == bound:* ]] \
            && _attr_bound="${_attr_bound:+$_attr_bound, }$_slug:${_attr#bound:} COMMITS WALKED"
          # Ancestry is kept ONLY to name the vacuous shape in the refusal; it can no longer
          # accept anything by itself (that was the DIVE-2101 bug).
          _anc=$(_gate_branch_ancestry "$_slug" "$_branch" "$_ghtok")
          [[ "$_anc" == "1" && "$_attr" == "0" ]] && _anc_novac="$_slug"
          # DIVE-2318: attribution returning EMPTY is "unreachable", documented as such
          # on _gate_branch_ident_on_main and then discarded here — every non-"1" answer
          # fell through to the same generic "branch is NOT on main" refusal, so an API
          # failure and an exhaustive miss printed the identical sentence. Only one of
          # them is a finding. Carry it so the refusal below can tell them apart.
          # DIVE-2324: accumulate, don't overwrite — a plain assignment named only the
          # LAST unreachable repo of a set search, under-reporting the coverage gap the
          # variable exists to describe. Same fix as DIVE-2266 made for _attr_bound above.
          [[ -z "$_attr" ]] && _attr_unreach="${_attr_unreach:+$_attr_unreach, }$_slug"
          _bmerged=$(_gate_gh "$_ghtok" 0 pr list --repo "$_slug" --head "$_branch" --state merged --json number,mergedAt -q '.[0].mergedAt' 2>/dev/null || echo "")
          if [[ -n "$_bmerged" && "$_bmerged" != "null" ]]; then
            _merged_slug="$_slug"
            break
          fi
          _bmerged=""
        done < <(if [[ -n "$_task_slug" ]]; then printf '%s\n' "$_task_slug"; else _gate_repo_slugs; fi)
        if [[ -n "$_attr_slug" ]]; then
          # Say WHICH evidence closed it. A close that passed on ancestry and one that
          # passed on a merged PR are different records, and the reader of the record
          # months later cannot tell them apart from a clean exit (DIVE-1869 rule).
          # DIVE-2184: this branch accepts on ATTRIBUTION, not ancestry. The variable
          # feeding it is set by _gate_branch_ident_on_main; _gate_branch_ancestry was
          # demoted by DIVE-2120 and can no longer accept anything. The message claimed
          # ancestry anyway, and asserted "no PR needed; delegated push" — both false for
          # DIVE-2102, which closed via SQUASH-MERGED PR #248 whose tip is not an ancestor
          # of main at all. The comment directly above already demanded this say WHICH
          # evidence closed it; it named the wrong one.
          #
          # Attribution CANNOT distinguish a delegated push from a squash-merged PR — a
          # squash rewrites the sha, so both look identical to a subject scan. So this
          # states what was measured and claims neither route.
          # DIVE-2431: name the SCOPE on the accept, not only on the refusals. The
          # refusals already said which repos they searched; this line did not, and it
          # is the half that fails silently — an accept sourced from a repo that is not
          # where the delivery went reads as a clean close and nothing invites a second
          # look. Measured on DIVE-2303: accepted on a commit in 5dive-ai/5dive while
          # the delivery sat in the marketplace registry, which was not in the searched set at
          # all. Only stated when the task DECLARED no repo, because a declared repo
          # narrows the scan to itself and there is no unsearched remainder to warn about.
          _attr_scope=""
          if [[ -z "$_task_slug" ]]; then
            _attr_scope=" SCOPE: this task declares no repo, so the gate searched $_searched and stopped at the first hit — repos outside that set were NOT looked at. If the delivery landed somewhere else, this accept is about a DIFFERENT repo's commit; declare it with a \`Repo: <owner>/<repo>\` line or bind the delivery_ref, and re-check."
          fi
          warn "$ident: a commit on ${FIVE_GATE_MAIN_BRANCH:-main} in $_attr_slug names $ident in its SUBJECT — the work is on main (attribution, DIVE-2120). This does NOT establish HOW it landed: a delegated push and a squash-merged PR are indistinguishable to a subject scan, because a squash rewrites the sha. done=merged-to-main satisfied.$_attr_scope$(_gate_merged_not_deployed "$_attr_slug")"
        elif [[ -n "$_attr_bound" && -z "$_bmerged" ]]; then
          # DIVE-2120: the scan stopped AT THE BOUND without finding the ident. That is NOT
          # a miss and must not read as one — a bounded search whose negative looks like an
          # exhaustive one asserts something it never measured. Own slug, so the durable
          # record names the whole set that hit a bound, with each repo's own count.
          # DIVE-2266: a repo outside the searched set is a third live explanation; a
          # larger bound cannot find it, so give the binding remedies that can terminate.
          # DIVE-2324: this arm is MEASURED and wins ahead of the unreachable-sibling
          # arm below, deliberately (see that arm's ordering comment) — but winning
          # silently dropped the fact that the scan was ALSO incomplete elsewhere. Name
          # it here too, so the record does not read as "only the bound was inconclusive".
          _attr_unreach_note=""
          [[ -n "$_attr_unreach" ]] && _attr_unreach_note=" Additionally, $_attr_unreach never answered at all (unreachable, not merely bounded) — the scan is incomplete there too."
          policy_refuse "$E_CONFLICT" done-ident-not-found-within-scan-bound DIVE-2120 "$ident" "$ident cannot close: the commit scan hit its bound in $_attr_bound (repo:commits-walked) — INCONCLUSIVE, not absence.$_attr_unreach_note Three explanations survive: (a) the delivery predates the scanned window — raise FIVE_GATE_ANCESTRY_SCAN=<n> and retry; (b) no commit SUBJECT on main ever named $ident, which is what an EMPTY branch looks like — land one (\`5dive push $ident\`); (c) the branch lives in a repo that was NEVER SCANNED — add a 'Repo: <owner/repo>' line to the body, or bind it (\`task deliver $ident --pr=https://github.com/<owner>/<repo>/pull/N\`)."
        elif [[ -n "$_anc_novac" && -z "$_bmerged" ]]; then
          # The vacuous shape, named as itself: an ancestor tip carrying nothing
          # attributable is exactly what an EMPTY branch looks like, and a generic
          # "not merged" here would send the reader off to merge something that is
          # already in.
          policy_refuse "$E_CONFLICT" done-on-vacuous-branch-ancestry DIVE-2101 "$ident" "$ident cannot close: branch '$_branch' points at a commit on main but NO commit reachable from it names $ident — that is what an EMPTY branch looks like. Land work naming it (\`5dive push $ident\`), or bind the branch that carries it (\`task set-branch $ident <branch>\`)."
        elif [[ -n "$_attr_unreach" && -z "$_bmerged" ]]; then
          # DIVE-2318: at least one repo in the search set never ANSWERED, so the
          # negative below it is not exhaustive over the set it claims to cover. A
          # refusal here must describe the SCAN, not the branch — nothing about the
          # branch was measured in $_attr_unreach.
          #
          # ORDERED LAST AMONG THE INCONCLUSIVE ARMS, deliberately. `bound:` and the
          # vacuous-ancestry shape above are both MEASURED, concrete and actionable in
          # a NAMED repo; an unreachable sibling repo must not shout over either of
          # them. It sits directly ahead of the pure negative because that is the one
          # arm that would otherwise launder partial coverage into a clean absence.
          policy_refuse "$E_CONFLICT" done-attribution-unresolved DIVE-2318 "$ident" "$ident cannot close: main in $_attr_unreach could not be scanned — PARTIAL COVERAGE, not absence; re-run when reachable"
        elif [[ -z "$_bmerged" ]]; then
          # DIVE-2318: this message used to say the branch "is neither an ancestor of
          # [main] nor the head of a MERGED PR". Both halves were wrong to state as
          # acceptance criteria:
          #   * ANCESTRY has not accepted anything since DIVE-2120/2184 — attribution is
          #     the sole acceptance on this path, measured by olivia's stub arms. Naming
          #     ancestry told the reader to satisfy a condition that closes nothing.
          #   * Worse, it is UNSATISFIABLE by construction under our default merge
          #     strategy. Measured on PR #300 (DIVE-2301): `merge-base --is-ancestor
          #     8068061 origin/main` FALSE while `git diff 8068061 origin/main` over the
          #     changed paths was EMPTY. A squash rewrites the sha, so the branch tip is
          #     never an ancestor of main, for any squash-merged PR, ever.
          # An error naming a condition that cannot be satisfied sends people looking for
          # a missing branch. It did exactly that to dev2 on DIVE-2286 and to dev3 on
          # DIVE-2301. So: state what was actually measured (no commit subject on main
          # names the ident, no merged PR for the branch) and give the remedy that works.
          # DIVE-2296: "not landed" is TRUE here and it is not ENOUGH. It is the same
          # sentence whether no PR exists for this branch or one is open and mid-CI,
          # and those want opposite responses (open one / wait). Look the open PR up
          # and say which state this is — the lookup is here, on the refusing path,
          # so nothing that closes pays for it.
          local _open_slug="" _open_pr="" _open_probe="" _open_unread=""
          while IFS= read -r _slug; do
            [[ -n "$_slug" ]] || continue
            _open_probe=$(_gate_branch_open_pr "$_slug" "$_branch" "$_ghtok")
            # An UNREADABLE repo is carried, not discarded: a negative that skipped
            # over a repo it could not ask is not a negative about that repo.
            if [[ "$_open_probe" == "UNREADABLE" ]]; then
              _open_unread="${_open_unread:+$_open_unread, }$_slug"; continue
            fi
            if [[ -n "$_open_probe" ]]; then _open_slug="$_slug"; _open_pr="$_open_probe"; break; fi
          done < <(if [[ -n "$_task_slug" ]]; then printf '%s\n' "$_task_slug"; else _gate_repo_slugs; fi)
          local _open_note=" No OPEN PR was found for '$_branch' in $_searched either, so the next step is to land it: \`5dive push $ident\`."
          # Say UNKNOWN out loud. A blank where a PR would be reads as "checked, none"
          # and sends the maker to open a duplicate of a PR that may well exist.
          [[ -n "$_open_unread" ]] \
            && _open_note=" Whether an OPEN PR exists for '$_branch' is UNKNOWN — the lookup could not be answered in $_open_unread (no rail, an invalid credential, or a timeout). That is NOT 'there is no PR': before opening one, check by hand (\`5dive gh pr list --head $_branch --repo <owner>/<repo>\`), and if there is genuinely none, land it with \`5dive push $ident\`."
          if [[ -n "$_open_pr" ]]; then
            local _open_num="${_open_pr%%|*}" _open_checks="${_open_pr##*|}" _checks_note=""
            case "$_open_checks" in
              OK)      _checks_note="its checks are GREEN, so it is waiting on a MERGE, not on you" ;;
              FAILURE) _checks_note="its checks are RED — fix the PR; merging it is not the next step" ;;
              NONE)    _checks_note="it reports NO checks yet — they may not have started" ;;
              *)       _checks_note="its check status could not be read" ;;
            esac
            _open_note=" AN OPEN PR ALREADY EXISTS for this branch: ${_open_slug}#${_open_num}, and ${_checks_note}. DO NOT open a second one, and do not ask anyone to — this refusal means 'not merged yet', which is exactly what an open PR looks like. Watch it with \`5dive gh pr view ${_open_num} --repo ${_open_slug}\` (that read routes to the bot when you hold no credential of your own, DIVE-2296)."
          fi
          policy_refuse "$E_CONFLICT" done-before-branch-merged DIVE-1830 "$ident" "$ident cannot close: nothing on ${FIVE_GATE_MAIN_BRANCH:-main} in $_searched shows branch '$_branch' landed — no commit SUBJECT there names $ident (attribution) and no MERGED PR has that head. Ancestry is NOT one of the ways in: a squash rewrites the sha, so a branch tip is never an ancestor of a squash-merged main.$_open_note"
        else
          # DIVE-2217: this is the OTHER accepting arm. Keep its repo in a variable
          # named for the evidence that assigned it, just as _attr_slug is owned by
          # _gate_branch_ident_on_main above. A silent success here made a merged-PR
          # close indistinguishable from attribution in the durable operator record.
          warn "$ident: branch '$_branch' is the head of a MERGED PR in $_merged_slug (merged at $_bmerged) — GitHub's merged-PR record is the accepting evidence. done=merged-to-main satisfied.$(_gate_merged_not_deployed "$_merged_slug")"
        fi
      fi
    fi
  fi
  # DIVE-1835 MANDATORY auto-detect merge-gate. The DIVE-1830 gate above fires
  # only when the maker DECLARED a binding (delivery_ref / Branch: line); 8
  # code-tasks closed with NEITHER and slipped straight through. This second
  # gate closes that hole: it runs ONLY when no binding was declared, and
  # detects code bound to the ident WITHOUT the maker self-declaring — an OPEN,
  # unmerged PR whose TITLE or HEAD-BRANCH names the ident (never the PR body: a
  # "follow-up to DIVE-N" mention would false-block; OPEN only: an abandoned /
  # closed-unmerged PR must never make the task unclosable).
  #   Auto-detect is FAIL-OPEN by design — the opposite of the declared path's
  # fail-closed. It runs on EVERY no-binding close (incl. research/docs/heartbeat,
  # which simply won't match), so a gh outage/timeout/absence must NEVER block
  # the whole fleet from closing anything (the fleet-stall design-flaw class,
  # DIVE-1830). Fail-open slips are the acceptable trade: the weekly
  # branch-hygiene digest (#139, DIVE-1833) catches any unmerged PR/branch left
  # behind. `--force-merge-gate` is the audited manual escape (a mandatory gate
  # with no escape is a footgun) — logged, and its leftover PR is digest-flagged.
  if [[ "$verb" == "done" ]] && devteam_loaded && [[ -z "$_dref" && -z "$_branch" ]]; then
    local _auto_hit="" _scan_ran=0
    # DIVE-1955: declared out here, not inside the token branch — they are read by
    # the refusal messages below, and `set -u` turns an unset one into a crash on
    # the very path (no gh token) this gate is supposed to survive.
    local _ghtok2="" _slug2="" _sc_hit_slug="" _sc_total=0 _sc_ok=0
    # DIVE-4282: what the SCAN itself failed on, first failing repo wins. The count
    # alone ("0 of 11") cannot tell a credential problem from a listing/rate-limit/
    # visibility one, and the warning below was written as if it could.
    local _sc_err="" _sc_err_slug="" _sc_errf=""
    # DIVE-4619: did the first failing repo say ANYTHING? `_sc_err` is filled with
    # an explanatory placeholder when it did not, so the placeholder cannot be the
    # signal — a classifier reading it would call "nothing was said" a reason.
    local _sc_err_silent=0
    # DIVE-4619: WHICH repos declined, not just how many. "6 of 11" tells an
    # operator a credential is short and nothing about what to grant it; the
    # standing finding on `doctor` has to name them.
    local _sc_bad=""
    command -v gh >/dev/null 2>&1 && _ghtok2=$(_gate_gh_token)
    # DIVE-1935: NO TOKEN means the answer is unverified whatever gh prints — do
    # not run the query and then read its empty result as "repo is clean". That
    # inference is precisely how this gate reported a clean close for every unauthed
    # agent on the box. An empty token short-circuits to the unverified branch below.
    # DIVE-2605: "no token" is no longer the same as "cannot ask" — a builder with no
    # token reaches the same API through the bot rail. Unreachable still short-circuits
    # to unverified exactly as before; this only stops calling a reachable host unauthed.
    if _gate_gh_reachable "$_ghtok2"; then
      # One bounded, read-only listing PER KNOWN REPO; filter title/headRefName
      # client-side so a body-only mention can't match. `timeout 5s` + `|| echo ""`
      # => any slow/failed/absent gh yields no hit and the close proceeds (fail-open).
      # The ident is matched at WORD BOUNDARIES (non-alnum on both sides), not as
      # a bare substring — else DIVE-202 would be false-blocked by an open PR
      # naming DIVE-2021/DIVE-2029. Case-insensitive so a lowercase branch
      # (`dive-202-fix`) matches the uppercase ident too.
      # DIVE-1955: this scan was single-repo, so an open api/frontend PR naming the
      # ident never blocked anything — the mandatory gate simply did not exist for
      # two of three repos. First hit wins and the refusal names WHICH repo. A repo
      # whose listing fails does not count as scanned: partial coverage reported as
      # full is the same succeeding-in-appearance shape DIVE-1935 was about.
      # DIVE-4282: _gate_gh runs in the command substitution below — a SUBSHELL — so
      # its `_GATE_GH_LAST_ERR` cannot travel back and every reason this scan had was
      # being thrown away one line after it was produced. Name a file sink and read it.
      _sc_errf="${TMPDIR:-/tmp}/.5dive-gate-scan-err.$$"
      : >"$_sc_errf" 2>/dev/null || true
      _GATE_GH_ERRF="$_sc_errf"
      while IFS= read -r _slug2; do
        [[ -n "$_slug2" ]] || continue
        _sc_total=$((_sc_total+1))
        local _hit
        _hit=$(_gate_gh "$_ghtok2" 5 pr list --repo "$_slug2" \
                    --state open --limit 200 --json number,headRefName,title \
                    -q "[.[] | select((.title // \"\" | test(\"(^|[^A-Za-z0-9])${ident}([^A-Za-z0-9]|\$)\";\"i\")) or (.headRefName // \"\" | test(\"(^|[^A-Za-z0-9])${ident}([^A-Za-z0-9]|\$)\";\"i\"))) | .number] | .[0] // empty" \
                    2>/dev/null) && _sc_ok=$((_sc_ok+1)) || _hit=""
        # Keep the FIRST failure's reason: it is the one an operator should read, and
        # a `timeout`-killed call leaves an empty sink, which is itself the answer
        # (the call never got far enough to be told anything).
        if [[ -z "$_hit" && $_sc_ok -lt $_sc_total ]]; then
          # DIVE-4619: every declining repo, in order. The FIRST failure's reason is
          # still the one reported (DIVE-4282); this is the roster behind the count.
          _sc_bad="${_sc_bad:+$_sc_bad,}$_slug2"
          if [[ -z "$_sc_err" ]]; then
            _sc_err_slug="$_slug2"
            _sc_err="$(head -c 400 "$_sc_errf" 2>/dev/null | tr '\n' ' ' || printf '')"
            [[ -n "$_sc_err" ]] || { _sc_err_silent=1; _sc_err="the call produced no error text (killed by the gate's 5s timeout, or gh exited silently)"; }
          fi
        fi
        if [[ -n "$_hit" ]]; then _auto_hit="$_hit"; _sc_hit_slug="$_slug2"; break; fi
      done < <(if [[ -n "$_task_slug" ]]; then printf '%s\n' "$_task_slug"; else _gate_repo_slugs; fi)
      _GATE_GH_ERRF=""
      rm -f "$_sc_errf" 2>/dev/null || true
      [[ $_sc_ok -eq $_sc_total && $_sc_total -gt 0 ]] && _scan_ran=1
      [[ -n "$_auto_hit" ]] && _scan_ran=1
      # DIVE-4619: a CLEAN full sweep is a reading too, and the one that clears the
      # standing finding. Only a sweep of the whole configured set is a census of
      # the box: a `_task_slug`-narrowed scan asked about one repo, and a scan that
      # BROKE on a hit stopped early, so neither says anything about the rest.
      if [[ -z "$_task_slug" && -z "$_auto_hit" && $_sc_total -gt 0 && $_sc_ok -eq $_sc_total ]]; then
        _gate_vis_record "$_sc_ok" "$_sc_total" "" ok "" "$(_gate_tok_why)"
      fi
    fi
    # DIVE-2316: the mandatory gate already resolved a concrete PR in a concrete
    # repo. Persist that identity before refusing the premature close, so the
    # next invocation takes the declared, fail-closed path instead of throwing
    # the discovery away and starting from an unbound row again. This is also
    # provenance: the compliant "PR open -> refused -> merge -> close" sequence
    # must not leave a weaker record than a post-hoc `task deliver --pr=` repair.
    #
    # Never overwrite a concurrently supplied binding. The initial read above
    # was empty, but a `task deliver` can race this network scan; the WHERE keeps
    # its explicit pointer authoritative. Stamp the current loop iteration for
    # the DIVE-2682 stale-binding guard, even though ordinary non-loop rows use 0.
    if [[ -n "$_auto_hit" && -n "$_sc_hit_slug" ]]; then
      local _auto_ref _stored_ref
      _auto_ref="https://github.com/${_sc_hit_slug}/pull/${_auto_hit}"
      db "UPDATE tasks
            SET delivery_ref=$(sqlq "$_auto_ref"),
                delivered_at=datetime('now'),
                delivery_ref_iteration=COALESCE(iteration,0)
          WHERE id=${id} AND COALESCE(delivery_ref,'')='';"
      _stored_ref=$(db "SELECT COALESCE(delivery_ref,'') FROM tasks WHERE id=${id};")
      if [[ "$_stored_ref" == "$_auto_ref" ]]; then
        warn "$ident: auto-detected delivery PR $_auto_ref from its title/head branch and persisted the binding (DIVE-2316)."
      else
        warn "$ident: auto-detected delivery PR $_auto_ref, but preserved the concurrently recorded binding $_stored_ref (DIVE-2316)."
      fi
    fi
    # DIVE-1935: SAY SO when the scan could not run. A fail-open gate that returns
    # "no hit" for a gh outage and "no hit" for a clean repo is indistinguishable
    # from a working one — the same succeeding-in-appearance shape DIVE-1922 was
    # itself about. Fail-open stays (a gh outage must never stall the fleet), but
    # it is no longer silent, and the audit row makes the unverified close findable.
    if [[ $_scan_ran -eq 0 ]]; then
      local _scan_why="query-failed"
      command -v gh >/dev/null 2>&1 || _scan_why="gh-absent"
      # DIVE-2705: "no token" is a statement about ONE rail, and it is only the
      # right label when NO rail answered — i.e. the loop was never entered, so
      # _sc_total is still 0. Gating it on the token alone predates the bot rail
      # and mislabels a bot-rail scan that ran and partly failed.
      [[ $_sc_total -eq 0 && -z "$_ghtok2" ]] && _scan_why="no-gh-token"
      # DIVE-1955: "3 repos, 2 listed" is partial coverage, and partial coverage
      # announced as a clean scan is the defect this ticket is about, one level up.
      # DIVE-2705: partial coverage is a fact about how many repos ANSWERED, never
      # about WHICH RAIL asked — the `-n "$_ghtok2"` that used to guard this was
      # the same token-as-proxy-for-reachability that DIVE-2605 replaced with
      # _gate_gh_reachable one level up, left behind here. With the bot rail now
      # reporting real failures, that proxy made a partial bot-rail scan announce
      # itself as "no-gh-token": wrong, and the more reassuring of the two.
      [[ $_sc_total -gt 0 && $_sc_ok -lt $_sc_total ]] && _scan_why="partial-repo-scan-${_sc_ok}-of-${_sc_total}"
      # DIVE-2770: the anonymous rail makes _gate_gh_reachable true for a caller
      # who holds nothing, so this loop is now ENTERED where it used to be skipped
      # — and every repo declines, because the anon rail deliberately does not
      # serve the open-PR listing (see _gate_anon_gh). "partial-repo-scan-0-of-3"
      # would then name a coverage problem where there is a credential one: zero
      # answers with no token and no bot is not partial coverage, it is no rail for
      # THIS query.
      #
      # NOTE THE `_sc_total -gt 0`, which is the whole care in this line. Without it
      # this also relabels the case where the loop was never ENTERED at all — the
      # pre-2770 no-rail state, which three sibling harnesses assert as
      # `no-gh-token` and which this ticket did not change. A new label belongs only
      # on the new situation; widening it to an old one is churn wearing a fix's
      # clothes.
      #
      # DIVE-6051: PRESENT, not merely permitted — the same correction DIVE-585 made
      # to the rail SELECTION in `_gate_gh_nocred`, left behind at this one site. A
      # seat holding a blanket `NOPASSWD: /usr/local/bin/5dive *` passes
      # `_gate_gh_bot_ok` with no connector file behind it, so the bot rail was never
      # taken, the anonymous rail declined the listing, and this line still refused
      # the relabel: the scan fell through to `partial-repo-scan-0-of-N`, whose
      # `no gh rail:` reason matches no visibility marker, and the close told the
      # operator "often transient; the credential is not implicated" about a
      # credential that was missing. 13 closes on one seat said so before a report
      # caught it.
      if [[ $_sc_total -gt 0 && $_sc_ok -eq 0 && -z "$_ghtok2" ]] && ! _gate_gh_bot_present; then
        _scan_why="no-gh-rail-for-listing"
      fi
      # DIVE-1935 iteration 2: the audited-unverified close is the ONLY surface on
      # which an inert gate announces itself, so it has to say where the instrument
      # stopped. Without the seat, every reader generalises from their own.
      local _uv_why; _uv_why="$(_gate_tok_why)"
      # DIVE-4282: WHEN THE SCAN ITSELF FAILED, SAY WHAT IT FAILED ON. "could not
      # query GitHub" is a statement about the credential, and on a seat that
      # resolved one it sends the reader to audit an account that is fine — measured
      # on a customer box where arm 4 RESOLVED, `gh` read the org's issues by hand,
      # and the gate still printed 0-of-11 with no other sentence available. The
      # credential wording is kept for the case it is actually true of: no rail
      # answered because there was no rail.
      local _uv_head="merge-gate could not query GitHub ($_scan_why)"
      [[ -n "$_sc_err" ]] && _uv_head="merge-gate HELD a rail but the repo scan FAILED ($_scan_why) — first failure, ${_sc_err_slug}: ${_sc_err}"
      # DIVE-4619: classify before reporting. `partial-repo-scan-K-of-N` is three
      # different situations wearing one label, and two of them are the operator's
      # while the third is ours — see _gate_scan_class.
      local _scan_class _class_says _sc_err_real=""
      (( _sc_err_silent )) || _sc_err_real="$_sc_err"
      _scan_class="$(_gate_scan_class "$_scan_why" "$_sc_err_real")"
      _class_says="$(_gate_scan_class_says "$_scan_class")"
      # Persist the reading so `doctor` can carry this ONCE as a standing finding.
      # Same census guard as the clean path above.
      [[ -z "$_task_slug" ]] \
        && _gate_vis_record "$_sc_ok" "$_sc_total" "$_sc_bad" "$_scan_class" "$_scan_why" "$_uv_why"
      # THE COLLAPSE, AND EXACTLY WHAT IT DOES NOT TOUCH.
      #
      # The audit row below and the UNVERIFIED stamp on the result are written on
      # EVERY close, unthrottled: they are the durable record, and thinning them
      # would trade noise for silence — the worse failure, and the one the stamp
      # exists to prevent.
      #
      # NOR DOES THE CLOSE GO QUIET. DIVE-1935's rule is that an unverified close is
      # audited, "never a silent one", and suppressing the terminal line outright on
      # closes 2..45 would restore exactly the silence that ticket deleted. So a
      # repeat still says UNVERIFIED and still names the reason — in ONE line that
      # points at the standing finding, instead of the four-sentence wall that made
      # 45 of 57 closes unreadable. What repeats is a pointer; what is said once is
      # the explanation.
      #
      # The key is the CLASS, the reason and the first failing repo — everything the
      # full sentence is derived from — so a coverage change (6-of-11 -> 5-of-11), a
      # different failing repo, or a different KIND of failure all re-announce in
      # full immediately.
      # A timeout on repo A and a rate limit on repo A both read
      # `partial-repo-scan-0-of-11` and are not the same report, which is why the
      # class and the failing repo are in the key and not just the reason.
      # DIVE-6808: NOTHING TO VERIFY, NOTHING TO SAY. A seat with no GitHub rail
      # closing a row that names no repo, no PR and no branch of its own — the
      # whole of a partner or customer box, whose agents never open a PR — had
      # this line on every close, and the agents relayed it to the owner as a
      # fault. The audit row and the standing reading `doctor` prints are
      # untouched below and above; only the terminal line goes. A row that names
      # something to verify still prints it, and so does every other class.
      local _uv_quiet=0 _uv_brs=""
      if [[ "$_scan_class" == "no-rail" && -z "$_task_slug" ]] && ! _gate_text_names_a_ref "$result
$_body"; then
        _uv_brs=$(_gate_branch_refs_from_text "$result
$_body" "$ident") || _uv_brs=""
        [[ -n "$_uv_brs" ]] || _uv_quiet=1
      fi
      if (( _uv_quiet )); then
        :
      elif _gate_notice_due "unverified-scan|$_scan_class|$_scan_why|$_sc_err_slug"; then
        warn "$ident: ${_uv_head} — this close is UNVERIFIED, not verified-clean (DIVE-1935). Instrument: ${_uv_why}. ${_class_says} Grade it with \`5dive task merge-gate-selftest\`; this is a standing condition of the box, so \`5dive doctor --category=creds\` carries it as one finding and further closes with this same reason collapse to one line (DIVE-4619)."
      else
        warn "$ident: close UNVERIFIED (${_scan_why}) — standing condition on this box, unchanged since the notice above; \`5dive doctor --category=creds\` names it (DIVE-4619)."
      fi
      # The scan's own reason belongs on the AUDIT ROW too — the row is what a later
      # sweep reads, and a reason that lives only in a warning on someone's terminal
      # is gone by the time anyone triages the close. Built as an array: the text is
      # gh's stderr and contains spaces, so an unquoted conditional expansion here
      # would word-split it into a fistful of bogus audit fields.
      local -a _uv_fields=("$ident" "reason=$_scan_why" "class=$_scan_class" "seat=$(id -un 2>/dev/null || printf '?')")
      [[ -n "$_sc_bad" ]] && _uv_fields+=("invisible=$_sc_bad")
      [[ -n "$_sc_err" ]] && _uv_fields+=("scan_err=${_sc_err_slug}: ${_sc_err}")
      (( _uv_quiet )) && _uv_fields+=("shown=no-subject")
      _task_store_audit_log "task.merge-gate-unverified" ok 0 -- "${_uv_fields[@]}"
      _mg_unverified="${_mg_unverified:+$_mg_unverified; }repo scan did not complete ($_scan_why)"
    fi
    # DIVE-1935: the PR reference the maker TYPED is a declaration too. DIVE-1922
    # closed with no delivery_ref and no Branch: line, so both bindings were empty
    # and the repo-wide scan was inert (unresolvable token, above) — yet its own
    # result said "PR #156" in prose. Parse the result AND the body, and refuse the
    # close while a PR they named is still OPEN. Deliberately narrow so prose stays
    # safe: OPEN only (a "superseded by #150" mention of an abandoned PR must never
    # make a task unclosable, per DIVE-1835), and an unresolvable ref is a loud note
    # rather than a block, so a non-PR "#12" and an offline box both stay closable.
    local _txt_open="" _txt_open_slug="" _txt_red="" _txt_unres="" _txt_amb="" _txt_cited=""
    # DIVE-2414: the cited set kept QUALIFIED as well as by number. `_txt_cited`
    # is the number-only list the warning and the audit row have always printed;
    # the subject-state reader needs the slug that travelled with the ref, or a
    # bare "#6" gets read against whichever repo answers first (DIVE-1955).
    local _txt_cited_q=""
    # DIVE-1955 (review, Marcus): decide "was a PR mentioned at all" UNCONDITIONALLY,
    # before the token/parser checks below, because those are exactly the paths that
    # cannot answer it later. Without this, a no-token close cannot distinguish a
    # research task (nothing to verify) from a task whose result names a PR nobody
    # could confirm — and it is the second one the record has to disclose.
    local _mg_txt="$result
$_body"
    _gate_text_names_a_ref "$_mg_txt" && _mg_had_subject=1
    # An empty ref list is only trustworthy if the parser can actually run. Without
    # this, a grep that cannot execute makes the text-binding gate a no-op that
    # looks exactly like a clean close (the ticket's own defect, one layer down).
    if [[ $force_merge_gate -eq 0 ]] && ! _gate_pr_refs_engine_ok; then
      warn "$ident: PR-reference parsing is BROKEN on this host (grep -oE unusable) — the result/body merge-gate did NOT run; this close is UNVERIFIED (DIVE-1935)."
      _task_store_audit_log "task.merge-gate-unverified" ok 0 -- "$ident" "reason=ref-parser-broken"
      _mg_unverified="${_mg_unverified:+$_mg_unverified; }PR-reference parser unusable on this host"
    elif [[ -z "$_auto_hit" && $force_merge_gate -eq 0 && -n "$_ghtok2" ]]; then
      local _txt _qref _n=0 _st _rslug
      _txt="$_mg_txt"
      # DIVE-1965: which of these refs does the close claim to have DELIVERED? Only
      # those are this task's to answer for. A bare `|N` entry means the delivery was
      # asserted on a bare "PR #N", which the extractor may have upgraded to a
      # qualified `slug|N` via a URL elsewhere in the same text — so membership is
      # "exact match OR same number asserted bare", never a number-only match on the
      # cited side. Computed ONCE, outside the loop: it is a pure text pass.
      local _deliv; _deliv=$(_gate_delivery_refs_from_text "$_txt")
      # DIVE-1955: refs are resolved QUALIFIED. A pull URL is checked in its own
      # repo; a bare `#N` is checked in the task's declared repo, or — when that is
      # unknown — bound only by ident evidence across the known repos and otherwise
      # reported AMBIGUOUS. It is never resolved against a default slug: that path
      # produced confident verdicts about the wrong pull request (an api "#6" judged
      # against the CLI repo's unrelated #6), which can refuse a legitimate close or
      # bless a bad one. Ambiguous blocks nothing and blesses nothing.
      while IFS= read -r _qref; do
        [[ -n "$_qref" ]] || continue
        # DIVE-1965: a ref this close only REPORTS ON is not judged at all — not
        # resolved (no API call), not refused, and not stamped. There is no question
        # about it for the gate to answer or decline: it is another task's delivery.
        # Skipped BEFORE the cap so five cited PRs cannot crowd out the real one.
        if ! grep -qxF -e "$_qref" -e "|${_qref#*|}" <<<"$_deliv"; then
          _txt_cited="${_txt_cited:+$_txt_cited,}${_qref#*|}"
          _txt_cited_q="${_txt_cited_q:+$_txt_cited_q$'\n'}${_qref}"
          continue
        fi
        # Bounded: 5 refs max per close, and the drop is announced — a silent cap
        # would read as "all references checked" when it wasn't.
        if (( _n >= 5 )); then warn "$ident: merge-gate checked the first 5 PR references named in the result/body; later ones were NOT checked."; break; fi
        _n=$((_n+1))
        _st=$(_gate_resolve_qualified "$_qref" "$_ghtok2" "$ident" "$_task_slug")
        _rslug="${_st%%|*}"; _st="${_st#*|}"
        case "$_rslug|$_st" in
          AMBIGUOUS\|*)          _txt_amb="${_txt_amb:+$_txt_amb; }#${_qref#*|} in ${_st//,/, }" ;;
          *\|OPEN\|*)            _txt_open="${_qref#*|}"; _txt_open_slug="$_rslug"; break ;;
          *\|MERGED\|*\|FAILURE) _txt_red="${_txt_red:+$_txt_red,}${_rslug}#${_qref#*|}" ;;
          \|)                    _txt_unres="${_txt_unres:+$_txt_unres; }#${_qref#*|} in $(_gate_search_scope "$_qref" "$_task_slug")" ;;
        esac
      done < <(_gate_pr_refs_qualified_from_text "$_txt")
      if [[ -n "$_txt_unres" ]]; then
        # DIVE-1963: name the repo(s) ACTUALLY searched, per ref. A ref carrying its own
        # pull URL is looked up there and nowhere else; a bare #N in a task that declares
        # a repo is looked up there and nowhere else; only a bare #N with no declaration
        # gets the full sweep. One sentence covered all three and was false for two.
        warn "$ident: could not resolve PR reference(s) named in the result/body — $_txt_unres — merge state UNVERIFIED for those. Cite the full pull URL, or add a \`Repo: <owner>/<repo>\` line, to have them checked."
        _mg_unverified="${_mg_unverified:+$_mg_unverified; }PR reference(s) resolve to no PR in the repo(s) searched — $_txt_unres"
      fi
      if [[ -n "$_txt_amb" ]]; then
        warn "$ident: AMBIGUOUS PR reference(s) — $_txt_amb. A bare number does not identify a pull request across our repos and this task declares none, so the merge state is UNVERIFIED rather than guessed (DIVE-1955). Cite the full pull URL or add a \`Repo: <owner>/<repo>\` line to the body."
        # DIVE-2054 (judgment call): pure task-store text-match record, same
        # family as the already-fenced "task.merge-gate-unverified" — fenced.
        _task_store_audit_log "task.merge-gate-ambiguous" ok 0 -- "$ident" "refs=$_txt_amb"
        _mg_unverified="${_mg_unverified:+$_mg_unverified; }AMBIGUOUS PR reference(s) — $_txt_amb"
      fi
      # DIVE-1965: say which refs were set aside and WHY, with both escapes named.
      # Deliberately a warn + audit row and NOT an UNVERIFIED stamp: the record only
      # discloses non-verdicts about THIS task's delivery, and a cited PR was never
      # that. Stamping here would put the marker back on every audit/triage/review
      # close — the wallpaper failure DIVE-1955 spent a review pass deleting. It is
      # also the guard on this ticket's one coverage cost: if the maker's own
      # delivery landed in here, this line is where they see it.
      if [[ -n "$_txt_cited" ]]; then
        # DIVE-2414: SET ASIDE IS NOT THE SAME ACT AS NOT LOOKED AT. These refs
        # still do not gate this close — restoring that would re-create the
        # fleet-wide blocker DIVE-1965 deleted — but their state is now READ and
        # DISCLOSED through the same subject-state reader the gate sweep uses.
        # DIVE-2382 closed while citing its own PR #337 as OPEN and nothing said
        # so; that open PR then outlived the only row pointing at it.
        local _cited_note; _cited_note=$(_gate_cited_state_note "$_txt_cited_q" "$_ghtok2" "$ident" "$_task_slug")
        warn "$ident: merge-gate treated PR reference(s) #${_txt_cited//,/, #} as CITED, not delivered — nothing binds them to this task, so they do NOT gate this close (DIVE-1965). Their state, MEASURED anyway and reported only (DIVE-2414): ${_cited_note}. If one of them IS this task's delivery, bind it (\`task deliver $ident --pr=<url>\`) or say so (\"merged as PR #N\", or a \`Delivered: <url>\` line)."
        # DIVE-2054 (judgment call): same merge-gate family as -ambiguous above — fenced.
        _task_store_audit_log "task.merge-gate-reported-on" ok 0 -- "$ident" "refs=$_txt_cited" "states=$_cited_note"
      fi
    fi
    if [[ -n "$_txt_open" && $force_merge_gate -eq 0 ]]; then
      policy_refuse "$E_CONFLICT" done-with-open-pr-in-result DIVE-1935 "$ident" "$ident cannot close: PR #$_txt_open in $_txt_open_slug is OPEN, not merged — merge it, then task done"
    fi
    if [[ -n "$_txt_red" && $force_merge_gate -eq 0 ]]; then
      policy_refuse "$E_CONFLICT" done-after-named-red-merge DIVE-1935 "$ident" "$ident cannot close: PR ${_txt_red//,/, } is merged but its checks are RED — fix main, then task done"
    fi
    # DIVE-2577: the DIVE-2556 shape — a result/body that names a BRANCH, never a
    # PR. Run only when nothing above already found (or is about to refuse on) a
    # PR, and only when a token resolved (fail-open on missing credential, same
    # design as the rest of this mandatory gate — a gh outage must never stall the
    # fleet). `_gate_branch_refs_from_text` is the anchor: it can only return a hit
    # when the text carries this task's OWN ident as a branch-slug prefix, so a
    # close that names no branch at all (the overwhelming majority) never enters
    # this block.
    if [[ -z "$_auto_hit" && $force_merge_gate -eq 0 && -n "$_ghtok2" ]]; then
      # DIVE-2603: the extractor is a PROBE that legitimately finds nothing — most
      # results name no branch at all. Its pipeline ends in `grep`, which exits 1 on
      # no-match; `pipefail` promotes that through `sed | tr | sort`, and a bare
      # `var=$(...)` under `set -euo pipefail` (src/header.sh) kills the whole close.
      # Shipped in v0.18.3 and it broke `task done` for every caller holding a gh
      # token whose result text named no `<ident>-slug` branch — exit 1, empty stdout
      # AND empty stderr, because the die happens before anything is printed.
      # `|| _br_cands=""` rather than `|| true`: it states the post-condition the
      # `[[ -z ]]` test below actually reads. Same defect and same fix as DIVE-2566
      # one file over — an unguarded substitution around a probe allowed to fail.
      local _br_cands; _br_cands=$(_gate_branch_refs_from_text "$_mg_txt" "$ident") || _br_cands=""
      # DIVE-7779: the head of a primary closed unmerged with a recorded decline
      # (the exit above), and the body's `Branch:` line, are the branch this close
      # says did NOT land. Drop only those; any other branch named is still checked.
      if [[ -n "${_md_skip:-}" && -n "$_br_cands" ]]; then
        _br_cands=$(grep -ivxF -f <(printf '%s\n' "$_md_skip") <<<"$_br_cands") || _br_cands=""
      fi
      if [[ -n "$_br_cands" ]]; then
        _mg_had_subject=1
        local _cand _slug3 _attr3 _bm3 _bl_hit="" _bl_hit_slug="" _bl_hit_how="" _bl_searched2="" _bl_any_unreach=0
        while IFS= read -r _cand; do
          [[ -n "$_cand" ]] || continue
          while IFS= read -r _slug3; do
            [[ -n "$_slug3" ]] || continue
            [[ ",$_bl_searched2," == *",$_slug3,"* ]] || _bl_searched2="${_bl_searched2:+$_bl_searched2,}$_slug3"
            _attr3=$(_gate_branch_ident_on_main "$_slug3" "$_cand" "$_ghtok2" "$ident")
            if [[ "$_attr3" == "1" ]]; then _bl_hit="$_cand"; _bl_hit_slug="$_slug3"; _bl_hit_how="attribution"; break 2; fi
            [[ -z "$_attr3" ]] && _bl_any_unreach=1
            _bm3=$(_gate_gh "$_ghtok2" 0 pr list --repo "$_slug3" --head "$_cand" --state merged --json mergedAt -q '.[0].mergedAt' 2>/dev/null || echo "")
            if [[ -n "$_bm3" && "$_bm3" != "null" ]]; then _bl_hit="$_cand"; _bl_hit_slug="$_slug3"; _bl_hit_how="a merged PR"; break 2; fi
          done < <(if [[ -n "$_task_slug" ]]; then printf '%s\n' "$_task_slug"; else _gate_repo_slugs; fi)
        done < <(printf '%s\n' "$_br_cands")
        if [[ -n "$_bl_hit" ]]; then
          warn "$ident: branch '$_bl_hit', named in the result/body, is on ${FIVE_GATE_MAIN_BRANCH:-main} in $_bl_hit_slug via $_bl_hit_how. done=merged-to-main satisfied (DIVE-2577).$(_gate_merged_not_deployed "$_bl_hit_slug")"
        elif [[ $_bl_any_unreach -eq 1 ]]; then
          warn "$ident: result/body names branch(es) ${_br_cands//$'\n'/, } but the merge-gate could not fully scan ${_bl_searched2//,/, } for them (API/timeout on at least one repo) — this close is UNVERIFIED for the branch, not verified-clean (DIVE-2318 pattern)."
          _mg_unverified="${_mg_unverified:+$_mg_unverified; }branch named in result/body (${_br_cands//$'\n'/, }) could not be fully scanned"
        else
          policy_refuse "$E_CONFLICT" done-with-unlanded-branch-in-result DIVE-2577 "$ident" "$ident cannot close: nothing on main shows branch(es) ${_br_cands//$'\n'/, } landed — land them, then task done"
        fi
      fi
    fi
    if [[ $force_merge_gate -eq 1 ]]; then
      # Never a silent bypass: record the forced close (with the overridden PR #
      # if any) to the tamper-evident audit log. The unmerged PR/branch it leaves
      # behind is independently flagged by the weekly hygiene digest (#139).
      # DIVE-2054 (judgment call): same reasoning as the other force-merge-gate
      # site above — task-store override record, fenced for consistency.
      _task_store_audit_log "task.force-merge-gate" ok 0 -- "$ident" "override_pr=${_auto_hit:-none}"
    elif [[ -n "$_auto_hit" ]]; then
      policy_refuse "$E_CONFLICT" done-before-named-pr-merged DIVE-1835 "$ident" "$ident cannot close: open PR ${_sc_hit_slug}#$_auto_hit names it but is not merged — merge it, then task done"
    fi
  fi
  # DIVE-1955 (review, Marcus): STAMP THE RECORD. Every path above that could not
  # reach an answer — an ambiguous bare `#N`, a repo whose listing failed, a dead ref
  # parser, an unresolvable reference, unreadable checks on a confirmed merge — is a
  # non-verdict, and until now it existed only as stderr (gone the moment the terminal
  # scrolls) and an audit row (a different artifact than the one anyone reads). The
  # task row said `done` with no finding, which is exactly the clean verdict the gate
  # declined to make. The marker rides the result so the record itself carries it.
  # Deliberately NOT a block and NOT a refusal: `ambiguous` means we do not know, and
  # a close is still the right outcome. It just may not LOOK verified.
  # And it is gated on `_mg_had_subject`: a close that named no PR, no branch and no
  # delivery had NOTHING pending verification, so `unverified` is the wrong word for
  # it — see _gate_text_names_a_ref for why that distinction is load-bearing. Those
  # closes still get the warn and the audit row; what they do not get is a permanent
  # scare-mark on a record that was never in doubt. The no-PR-at-all escape (the
  # DIVE-1690 shape: work on a branch, result cites a commit, no PR ever opened) is
  # real, but it belongs in the `merge-audit` sweep where someone is deliberately
  # looking — not solved by making this marker louder.
  # Appended, never substituted, so the maker's own text is untouched; and only on a
  # real `done` (a cancel was never gated, so it has nothing to disclaim).
  # DIVE-3458: ride the foreign-delivery record on the result, for the same reason
  # the UNVERIFIED marker rides it — stderr scrolls away and the audit row is a
  # different artifact than the one anyone reads. Appended, never substituted, and
  # only on a real `done`. It goes FIRST so the two markers cannot interleave into
  # one sentence if a close somehow earns both.
  if [[ -n "$_mg_foreign" && "$verb" == "done" ]]; then
    local _fg_base="$result"
    (( want_result )) || _fg_base=$(db "SELECT COALESCE(result,'') FROM tasks WHERE id=${id};")
    result="${_fg_base}${_fg_base:+

}${_mg_foreign}"
    want_result=1
  fi
  if [[ -n "$_mg_unverified" && $_mg_had_subject -eq 1 && "$verb" == "done" ]]; then
    local _mg_base="$result"
    (( want_result )) || _mg_base=$(db "SELECT COALESCE(result,'') FROM tasks WHERE id=${id};")
    result="${_mg_base}${_mg_base:+

}[merge-gate: UNVERIFIED — ${_mg_unverified}. This close was NOT confirmed merged-and-green against GitHub; absence of a finding here is not evidence of one. (DIVE-1955)]"
    want_result=1
  fi
  local set_result=""
  if (( want_result )); then
    set_result=", result=$(sqlq_or_null "$result")"
  fi
  # Read before the write: it asks what was waiting when this row was picked.
  local _sn_first=""
  [[ "$verb" != "start" ]] || _sn_first=$(_task_start_now_ahead "$id")
  db "UPDATE tasks SET status=$(sqlq "$newstatus")${extra}${set_result} WHERE id=${id};"
  [[ -z "$_sn_first" ]] || warn "${_sn_first} should go first: it came by webhook and someone is waiting on it (5dive task start ${_sn_first}). ${ident} is started all the same."
  _five_flush_write_notes   # the close is written: any deferred PRESERVED note is now true
  # DIVE-3349: the SESSION SEGMENT, written from the one funnel every status verb
  # crosses and immediately after the status write it describes — the same reason
  # the audit row and the ledger row below sit here rather than in each verb: a
  # fourth status verb added later cannot ship without its segment. Design, and
  # why an absent session id is NULL rather than a fallback: src/lib/tasks_db.sh.
  # Best-effort by construction; a bookkeeping insert must not fail a close that
  # has already committed on the line above.
  case "$newstatus" in
    in_progress)             _task_session_open  "$id" ;;
    done|cancelled|blocked)  _task_session_close "$id" ;;
  esac
  # DIVE-3932: the RUN boundary, written from the same funnel and for the same
  # reason as the segment above — a fourth status verb added later cannot ship
  # without opening/closing its attempt. Every writer is best-effort and returns
  # 0 (src/lib/runs.sh), so the status write that already committed on the line
  # above can never be undone by a bookkeeping fault.
  #
  # `blocked` closes the run PARKED, not failed: a row that blocked on a human
  # gate has not failed, and scoring it as a failure would make the reliability
  # metrics read worse exactly when the fleet did the correct thing. `cancelled`
  # closes ABANDONED for the mirror-image reason — the attempt genuinely did not
  # reach its boundary, and calling that "completed" would inflate success rate.
  case "$newstatus" in
    in_progress) run_open "$id" "$ident" "${FIVEDIVE_WAKE_REASON:-task claimed}" >/dev/null 2>&1 || true ;;
    done)        _run_close_for_task "$id" completed "$([[ -n "$handoff_ack" ]] && printf verifier_review || printf task_done)" || true ;;
    cancelled)   _run_close_for_task "$id" abandoned task_cancelled || true ;;
    blocked)     _run_close_for_task "$id" parked    task_blocked   || true ;;
  esac
  [[ -n "$handoff_ack" ]] && handoff_ack_at=$(db "SELECT handoff_ack_at FROM tasks WHERE id=${id};")
  # DIVE-552: if this close finished a LOOP STEP, advance the relay — free the
  # next step (a freed agent step the heartbeat wakes; a freed gate fires its
  # human tap) and close the run when the last step lands. Only on a real `done`
  # of a work step; gate steps advance via their answer, not here. Best-effort:
  # an advance hiccup never fails the close that already committed above.
  if [[ "$verb" == "done" ]]; then
    case "$(_loop_kind "$id")" in
      work) _task_loop_advance "$id" || true ;;
    esac
  fi
  # DIVE-1966/1967: a close reclaims the closed task's worktree node_modules —
  # gitignored, `npm ci`-regenerable, so structurally data-loss-free. The
  # worktree DIRECTORY is never touched (it may hold unpushed commits). Best
  # effort: a reclaim hiccup never fails the status write that already committed.
  if [[ "$verb" == "done" || "$verb" == "cancel" ]]; then
    _task_reclaim_on_close "$ident" "$keep_wt" || true
  fi
  # DIVE-1355: on any close (done/cancel), cascade-unblock dependents whose last
  # blocking edge this close satisfies. Additive to and idempotent with the loop
  # advance above (that path already dropped a loop step's edges, so this finds
  # none left for those). Best-effort — never fails the committed close.
  if [[ "$verb" == "done" || "$verb" == "cancel" ]]; then
    _task_cascade_unblock "$id" || true
  fi
  # --notify (done/cancel only): DM the paired human a one-line ✅/⚠️ summary so
  # autonomous queue work surfaces a finish line. Best-effort; never fails the
  # status write above.
  #
  # Suppress the DM for auto-materialized recurring tasks (from_template_id set):
  # those are agent housekeeping the user never asked for per-occurrence — the
  # daily recap, nightly sweeps, weekly cleanups — and pinging on every fire is
  # the noise Mark flagged. Their result still lands on the record + the daily
  # recap; only the redundant live ping is dropped. Manual/delegated closes
  # (no template parent) still notify. Cheap single-column read, fail-open to
  # "notify" so a DB hiccup never silently swallows a real finish line.
  # DIVE-2410: closing a task MOOTS any gate still open on it — the question can
  # never be answered now, so its button must stop looking answerable. Conditional
  # on the gate being UNANSWERED on purpose: an answered gate had its buttons
  # retired at answer time, and re-editing would only add a "not modified" row.
  # Independent of --notify (that flag governs the human's ✅/⚠️ ping, a different
  # question from whether a dead control is still on their screen).
  #
  # DIVE-2773: THIS IS NOW UNREACHABLE BY CONSTRUCTION and is kept anyway, which is
  # a claim that needs its reasons stated rather than left for the next reader to
  # rediscover. Both close verbs are refused above while a gate is unanswered, so
  # no `done`/`cancel` can arrive here with `need_answered_at IS NULL`; the retire
  # WIRING is still exercised by `task answer`, `task need --withdraw`, a re-filed
  # gate and `task park`, which are the paths that legitimately moot a question.
  # It stays because it is idempotent and free on the reachable path (the SELECT
  # returns nothing), and because it is the backstop if either refusal above is
  # ever scoped narrower — a close that lands on a live gate must not leave a
  # button that looks answerable. Its old test arm was inverted rather than
  # deleted (tests/gate_button_retire_unit.sh): over a live gate the cancel is
  # refused and the button must SURVIVE, because the question is still open.
  if [[ "$verb" == "done" || "$verb" == "cancel" ]]; then
    local _open_gate
    _open_gate=$(db "SELECT 1 FROM tasks WHERE id=${id} AND need_type IS NOT NULL AND need_answered_at IS NULL;" 2>/dev/null || echo "")
    [[ -n "$_open_gate" ]] && { _task_gate_card_apply "$ident" die "task ${verb} with the gate still open" || true; }
  fi
  # DIVE-5852: the FILER's opt-in wake (`task add --tell-me` / `task watch`),
  # independent of --notify: that flag is the CLOSER's choice to ping a human,
  # this one is the filer's promise. A no-op on every row that never asked.
  if [[ "$verb" == "done" || "$verb" == "cancel" ]]; then
    _task_tell_filer "$id" "$verb" || true
  fi
  if (( notify )) && [[ "$verb" == "done" || "$verb" == "cancel" ]]; then
    local from_tmpl
    from_tmpl=$(db "SELECT COALESCE(from_template_id,'') FROM tasks WHERE id=${id};" 2>/dev/null || echo "")
    if [[ -z "$from_tmpl" ]]; then
      _task_close_notify "$ident" "$verb" "$result" || true
    fi
  fi
  # INST-4: the state transition, on the unified timeline.
  #
  # Emitted from the ONE place all three verbs funnel through, not from the three
  # cmd_task_{start,done,cancel} wrappers, so a fourth verb added later cannot
  # ship without its ledger row. The `result` is hashed, not stored: it can carry
  # anything a maker typed, and the ledger must stay safe to read at a lower
  # privilege than the board it describes.
  #
  # A `done` that DELIVERS never gets here — it forks earlier into the handoff
  # write, which emits task.delivered itself. What CAN arrive here carrying a
  # handoff_ack is the verifier picking the review up, and that is `task.review`,
  # a third state distinct from both delivered and done. Conflating it with
  # either would put a claim in the ledger that the rail was built to refuse.
  # DIVE-3251 (FINDING 2) — A STATUS VERB THAT LEAVES NO TRAIL CANNOT BE DEBUGGED
  # AFTER THE FACT. `task start` wrote ZERO audit rows fleet-wide while demonstrably
  # working, so when 58 rows turned up with an empty started_at there was no way from
  # agent-audit.log to tell "the start never wrote, and the OK was a lie" from "it
  # wrote and something cleared it later" — two hypotheses with very different
  # severity. Settling it needed a second, independent store (lifecycle_events) and
  # the luck that it happened to carry a task.started kind.
  #
  # Emitted from the ONE place all three verbs funnel through, for the same reason
  # the ledger row below is: a fourth status verb added later cannot ship without
  # its trail. New cmd names (`task start` / `task done` / `task cancel`), so no
  # existing audit reader loses a row it was matching on.
  #
  # NO `seat=` ARG, AND THE REASON IS BOTH CORRECTNESS AND COST. audit_log already
  # derives the actor itself into three fields — `user` (_actor_identity), `derived`
  # (the uid measurement) and `claimed` (populated ONLY when those two disagree,
  # DIVE-2518). A `seat=$(id -un)` payload arg would be a FOURTH, WEAKER copy of the
  # same fact: it records what this process says, cannot record a disagreement, and
  # sits in the args array where nothing grades it. Provenance the row derives beats
  # provenance the caller supplies. It was also the only forking expression on a path
  # every status verb crosses, and a command substitution in an argument is expanded
  # BEFORE the callee runs — so every test-store call paid a fork for a row the
  # DIVE-2010 fence then withheld. MEASURED, and scoped to what was measured:
  # removing it took tests/task_deliver_merge_gate_unit.sh from +918ms against
  # pristine main to parity (13.2s both, two rounds). It did NOT account for the
  # whole-corpus delta this branch carries (~+45s on 289 harnesses, unchanged by
  # this edit) — that is still unattributed, and is written up in the PR body rather
  # than guessed at here. Copying the idiom from the merge-gate site above is what
  # put it here; that site is a rare path and this one is not.
  _task_store_audit_log "task ${verb}" ok 0 -- "$ident" "status=$newstatus"
  local _lk="task.${newstatus}"
  [[ "$newstatus" == "in_progress" ]] && _lk="task.started"
  [[ -n "$handoff_ack" ]] && _lk="task.review"
  #
  # actor= is the BOARD identity (task_actor), not the OS user the default
  # resolver would supply. The smoke run that caught this had task.created say
  # `dev` and task.started say `agent-dev` for the same person on the same task —
  # two rows in one timeline disagreeing about who acted, which is precisely the
  # failure the shared _actor_identity resolver was meant to prevent. A default
  # is only shared if every site actually takes it.
  ledger_emit "$_lk" ident="$ident" task_id="$id" actor="$(task_actor)" out="$result" \
    detail="$verb${handoff_ack:+ → verifier ${handoff_ack}}"

  # DIVE-3503 — the task boundary is the natural lifetime bound for anything the
  # agent launched for this task, and until now NOTHING happened here: four seats
  # were wedged in one day by shells that outlived the row, and a human unstuck
  # them by hand three separate times. Reaps only agent-written `bash -c` shells
  # older than the grace age, never the caller's own ancestors and never the
  # seat's machinery — see src/lib/reap.sh for the measured predicate. Runs AFTER
  # every write above, so a reaper fault can never cost the status transition.
  case "$verb" in
    done|cancel) declare -F _reap_at_task_boundary >/dev/null 2>&1 && _reap_at_task_boundary "$verb" "$ident" || true ;;
  esac

  local ok_msg="$ident $verb"
  [[ -n "$handoff_ack" ]] && ok_msg+=" — verifier ACK: reviewing"
  ok "$ok_msg" \
     '{id:($i|tonumber), ident:$id, status:$s,
       handoff:(if $h=="" then null else $h end),
       handoffAckAt:(if $ha=="" then null else $ha end)}' \
     --arg i "$id" --arg id "$ident" --arg s "$newstatus" \
     --arg h "$handoff_ack" --arg ha "$handoff_ack_at"
}

# DIVE-8904: _task_binding_carries_graded_sha <pr-ref> <result>
# rc 0 only when the result states a `graded-sha:` AND that sha is the bound
# PR's head or merge commit, read from the forge (the DIVE-2656 equality, not
# ancestry, so a squash merge does not false-red it). Every other outcome —
# no claim, no devteam plugin, a read that did not answer, a different sha —
# is rc 1, so the DIVE-2682 refusal stands unless the match is MEASURED.
_task_binding_carries_graded_sha() {
  local ref="$1" result="$2" graded prshas head mc
  declare -F _gate_graded_sha >/dev/null 2>&1 || return 1
  declare -F _gate_pr_shas >/dev/null 2>&1 || return 1
  graded=$(_gate_graded_sha "$result")
  [[ -n "$graded" ]] || return 1
  prshas=$(_gate_pr_shas "$ref" "$(_gate_gh_token 2>/dev/null)" \
             "$(_gate_slug_from_url "$ref" 2>/dev/null)")
  [[ "$prshas" == *"|"* ]] || return 1
  head="${prshas%%|*}"; mc="${prshas##*|}"
  head="${head,,}"; mc="${mc,,}"
  [[ ( -n "$head" && "$head" == "$graded"* ) || ( -n "$mc" && "$mc" == "$graded"* ) ]]
}

# DIVE-6938: this stayed in the core when delivery.sh moved to the devteam plugin.
# It is the plain maker->verifier hand-off every verifier row takes on `task done`
# (verify_policy is core), so a box without the plugin still grades writer !=
# grader. Only its two pull-request checks are the plugin's, and they run when it
# is loaded; without it a row with a bound PR never gets here (status.sh refuses).
# DIVE-477: hand a maker-completed task to its verifier instead of closing it.
# Stash the original maker (first writer wins, so it survives re-routes) so a
# verify FAIL can bounce straight back, bump the iteration counter, keep the
# maker's result, and re-queue the task to the verifier as a fresh todo — the
# heartbeat picks it up on the verifier's next tick exactly like any other todo
# in their queue (no heartbeat change needed). No status='done' is written: the
# work is not closed until the verifier signs off.
_task_route_to_verifier() {
  local id="$1" vfier="$2" maker="$3" result="$4" want_result="$5" stamp_binding="${6:-0}"
  local set_result=""
  (( want_result )) && set_result=", result=$(sqlq_or_null "$result")"
  # DIVE-2682: stamp the binding's iteration in the SAME UPDATE that bumps the
  # counter, never in a second statement. Both right-hand sides evaluate against
  # the PRE-update row, so delivery_ref_iteration and iteration land on the same
  # number — which is the whole point. Reading the counter at two different
  # moments is what would false-REFUSE the well-behaved maker who re-points the
  # binding and delivers in one breath.
  #
  # Only cmd_task_deliver passes 1: it is the only caller of THIS helper that
  # just (re)pointed the binding. DIVE-2316's merge-gate discovery write is a
  # separate writer on the non-loop close path and never calls this helper.
  # A plain `task done`
  # re-delivery passes 0 and deliberately leaves the stamp behind at its old
  # iteration — that gap IS the signal the gate reads.
  local set_binding_iter=""
  # DIVE-2682 + DIVE-2624 interaction, found by rebasing onto 8051cb1: the counter's
  # bump became CONDITIONAL ("re-delivery of the same pass, not rework" — it only
  # increments on a first delivery or after a reject). An unconditional +1 here then
  # stamped the binding at iteration+1 while `iteration` itself stayed put, leaving
  # bind > iter on every same-pass re-delivery — a state the guard's own predicate
  # (bind < iter) can never flag, so it fails SILENTLY rather than loudly. The stamp
  # must mirror the counter's CASE exactly, or the two answers are read from
  # different moments again, which is the hazard this row's body opens with.
  (( stamp_binding )) && set_binding_iter=", delivery_ref_iteration=CASE
              WHEN handoff_delivered_at IS NULL OR handoff_rejected_at IS NOT NULL
              THEN COALESCE(iteration,0)+1
              ELSE COALESCE(iteration,0) END"
  # DIVE-1416 (gap#2): stamp handoff_delivered_at fresh on EVERY delivery (incl.
  # a re-delivery after a reject/bounce-back) — the dedicated clock the stall
  # sweep uses to detect a delivery sitting unacknowledged too long. Clear any
  # prior stale-ping flag so a redelivered task gets a clean shot at surfacing
  # again if it goes stale a second time.
  # DIVE-2624 (b): THE COUNTER MEANS "how many times has the verifier sent this
  # back", because that is what every reader assumes it means — a high iteration
  # is read as a maker who keeps missing the bar, and `task loops` flags a loop as
  # STUCK off it. It used to bump on EVERY `task done`, so a delivery that merely
  # RESTORED a handoff the gate path had just destroyed (DIVE-2624 (a)) inflated it:
  # DIVE-2594 read iteration 3 for two real passes plus one accounting ghost, and
  # the maker had to write "that bump was a restore" into the result by hand.
  #
  # A pass counts when the verifier REJECTED it, and that is the only signal that
  # can distinguish the two — handoff_delivered_at IS NOT NULL alone cannot, because
  # it is equally true of a genuine second pass after a bounce-back. cmd_task_reject
  # stamps handoff_rejected_at on the bounce, and THIS delivery spends it.
  #
  # A TOKEN, NOT A CLOCK COMPARISON, and the first cut got that wrong. Comparing
  # handoff_rejected_at against handoff_delivered_at looks equivalent and is not:
  # both are datetime('now') at ONE-SECOND resolution, so a reject and the delivery
  # that answers it routinely land in the SAME second. Any comparison then has to
  # pick a side of the tie and is wrong on the other — `>=` leaves the reject looking
  # permanently outstanding, so every later re-delivery re-bumps; `>` drops a reject
  # answered inside a second. My local box was slow enough to separate them and
  # passed; CI was not, and T9 came back iteration=3. Consuming the token has no tie
  # to break: the reject is spent exactly once, whatever the clock says.
  # DIVE-4144 (arm 3): THE BARE RE-DELIVER. DIVE-4113 iteration 2 re-delivered
  # byte-identical text after a reject and the rail recorded it as a fresh pass;
  # the verifier discovered it by reading the diff. It is graded HERE because this
  # helper is the ONE funnel every delivery passes through (`task done`'s two
  # routing forks and `task deliver`), and it must run BEFORE the UPDATE below —
  # that UPDATE SPENDS the reject token (handoff_rejected_at=NULL), after which
  # "was there an unanswered reject" is no longer answerable from the row.
  #
  # THE OPERAND IS THE MAKER'S RAW SUPPLIED TEXT, and the first cut got this
  # wrong in a way worth recording. It compared `$result` — which by the time it
  # reaches here is the MERGED column, because DIVE-2483's guard preserves the
  # prior text and appends the new one under a seam. Two consequences, both fatal
  # to the check: the merged blob GROWS on every delivery, so two identical
  # deliveries never hash alike; and the reject's own output_hash is the hash of a
  # blob from a different generation. Measured on arm E, which passed the bare
  # re-deliver straight through.
  #
  # So: hash what the maker TYPED (`_TASK_RAW_RESULT`, captured at flag-parse
  # time before any guard rewrites it) and compare it to what the maker typed on
  # the previous delivery, which this helper records as `raw_result_hash=` in the
  # task.delivered ledger detail below. lifecycle_events is append-only and
  # nothing on the re-delivery path touches it (DIVE-2777's reason for choosing
  # it), so a new durable column would be a second answer to a question the store
  # already holds. FORWARD-ONLY: a delivery made before this change carries no
  # raw hash, so the first pass after the upgrade cannot be compared and is
  # silent — the same posture DIVE-2777 took, and preferable to guessing.
  #
  # BOUNDED, and say so rather than overclaim: this catches an identical RESULT
  # TEXT, which is the shape measured on DIVE-4113 and the only artifact the store
  # holds. A maker who edits the prose and pushes no code is NOT caught here — the
  # graded-sha gate (DIVE-2656) and delivery_ref_iteration (DIVE-2682) are the arms
  # that see the code. It is a warning-with-teeth on one shape, not a proof of
  # rework. Skipped when no result is being written at all: a `task done` with no
  # --result is a re-assertion, and DIVE-2624 already labels it "re-delivery of the
  # same pass, not rework" in the receipt below.
  local _rd_ident; _rd_ident=$(ident_of "$id")
  # DIVE-4576: the evidence rail on the OTHER delivery verb. This helper is the
  # one funnel every delivery passes through, so `task done`'s two routing forks
  # meet the same refusal `task deliver` met above; a row with no binding is not
  # in scope and returns immediately. Ordered with the byte-identical guard and
  # BEFORE the UPDATE for the same reason: both refusals promise an untouched row.
  devteam_loaded && _task_guard_delivery_evidence "$id" "$_rd_ident" "hand-off" "${_TASK_RAW_RESULT-${result:-}}" "$want_result"
  # DIVE-4899: and the unbound-pull-URL refusal, for the same reason — a maker who
  # hands off with `task done --result=` never reaches `task deliver`'s copy of it,
  # and the routing fork returns before the close gate that has the other copy.
  # `task deliver` already ran it before its own write, so it is not run twice.
  if (( want_result )) && [[ -z "${_TASK_UNBOUND_CHECKED:-}" ]] && devteam_loaded; then
    local _rd_dref; _rd_dref=$(db "SELECT COALESCE(delivery_ref,'') FROM tasks WHERE id=${id};" 2>/dev/null || printf '')
    if [[ -n "$_rd_dref" ]]; then
      local -a _rd_bound=("$_rd_dref"); local _rd_c _rd_set
      _rd_set=$(_task_bound_pr_refs "$id"; _task_unbound_refs "$id")
      while IFS= read -r _rd_c; do [[ -n "$_rd_c" ]] && _rd_bound+=("$_rd_c"); done <<<"$_rd_set"
      _task_guard_unbound_pr_urls "$_rd_ident" hand-off "${_TASK_RAW_RESULT-${result:-}}" "${no_pr:-0}" "${force_merge_gate:-0}" "${_rd_bound[@]}"
    fi
  fi
  local _rd_rejected _rd_prev_hash _rd_new_hash
  _rd_rejected=$(db "SELECT COALESCE(handoff_rejected_at,'') FROM tasks WHERE id=${id};")
  if (( want_result )) && [[ -n "$_rd_rejected" ]] && declare -F ledger_hash >/dev/null 2>&1; then
    _rd_prev_hash=$(db "SELECT COALESCE(detail,'') FROM lifecycle_events
                          WHERE ident=$(sqlq "$_rd_ident") AND kind='task.delivered'
                            AND detail LIKE '%raw_result_hash=%'
                          ORDER BY id DESC LIMIT 1;" 2>/dev/null || printf '')
    _rd_prev_hash="${_rd_prev_hash##*raw_result_hash=}"; _rd_prev_hash="${_rd_prev_hash%% *}"
    _rd_new_hash=$(ledger_hash "${_TASK_RAW_RESULT-${result:-}}")
    if [[ -n "$_rd_prev_hash" && "$_rd_new_hash" == "$_rd_prev_hash" ]]; then
      if [[ -n "${_TASK_REDELIVER_FORCE_REASON:-}" ]]; then
        warn "$_rd_ident: re-delivered BYTE-IDENTICAL text after a reject (--force-redeliver, DIVE-4144) — '${_TASK_REDELIVER_FORCE_REASON}'. The verifier will read an unchanged result; the iteration counter still bumps, so the row will look like rework it is not."
      else
        policy_refuse "$E_CONFLICT" deliver-identical-after-reject DIVE-4144 "$_rd_ident" \
          "$_rd_ident: this delivery's result is BYTE-IDENTICAL to the one the verifier just rejected (same sha256 prefix ${_rd_new_hash}, compared against the task.rejected ledger row). Measured on DIVE-4113 iteration 2: a bare re-deliver reads as a fresh pass and costs the verifier a full cold reload of the PR to discover that nothing changed. NOTHING WAS WRITTEN — the row is still assigned to you and the iteration counter has not moved. The reject's FIX block is in the row's result ('5dive task show $_rd_ident'); address it, then deliver with a result that says what you changed. If the work DID change and only the summary is identical, restate it — that is the cheaper fix. If you are re-delivering unchanged work on purpose (the verifier misread it, or a lost handoff is being restored), say so and it proceeds (audited): '--force-redeliver=\"<why>\"'."
      fi
    fi
  fi
  local prev_iter; prev_iter=$(db "SELECT COALESCE(iteration,0) FROM tasks WHERE id=${id};")
  db "UPDATE tasks
        SET status='todo', assignee=$(sqlq "$vfier"),
            maker_agent=COALESCE(maker_agent, $(sqlq_or_null "$maker")),
            iteration=CASE
              WHEN handoff_delivered_at IS NULL OR handoff_rejected_at IS NOT NULL
              THEN COALESCE(iteration,0)+1
              ELSE COALESCE(iteration,0) END,
            handoff_rejected_at=NULL,
            started_at=NULL, handoff_ack_at=NULL,
            handoff_delivered_at=datetime('now'), handoff_stale_pinged_at=NULL${set_result}${set_binding_iter}
      WHERE id=${id};"
  # DIVE-3349: close the session segment. This is the ONE status transition that
  # returns BEFORE `_task_status_cmd`'s funnel, so the hook there cannot see it —
  # and a delivered row is not being worked (it is sitting in the verifier's
  # queue), so a segment left open here would keep charging this row for every
  # later turn of a session that has moved on. `task deliver` with NO distinct
  # verifier deliberately does NOT reach this line: it leaves the row in_progress
  # and the maker is still working, so its segment stays open.
  _task_session_close "$id"
  # DIVE-3932: and the RUN, for the identical reason — this fork returns before
  # the status funnel's run hook. `handed_to_verifier` is the maker's end
  # boundary and it is a COMPLETED run, not an open one: the attempt reached a
  # durable boundary and the next thing that happens to this row is a different
  # agent's attempt. Ordered next to the segment close so the two receipts for
  # one boundary cannot drift apart.
  _run_event_for_task "$id" task.handoff "{\"verifier\":$(_run_json_str "$vfier")}" || true
  _run_close_for_task "$id" completed handed_to_verifier || true
  local iter; iter=$(db "SELECT iteration FROM tasks WHERE id=${id};")
  local iter_note=""
  [[ "$iter" == "$prev_iter" ]] && iter_note=" — re-delivery of the same pass, not rework"
  local ident; ident=$(ident_of "$id")
  # INST-4: the maker→verifier DELIVERY.
  #
  # Emitted here and not from _task_status_cmd, because a `task done` that
  # delivers never reaches _task_status_cmd — it forks earlier, into this
  # handoff write. The first cut of this change assumed one funnel and shipped a
  # ledger with no delivered event at all; the e2e caught it because the row was
  # simply absent, which is the one shape a ledger cannot self-report.
  #
  # The distinction is load-bearing, not cosmetic: a delivery is NOT a close. A
  # ledger that recorded it as `task.done` would attest that work was finished
  # while it is still waiting to be graded — the precise overstatement the
  # verifier rail exists to prevent, asserted by our own evidence base.
  # DIVE-4144: `raw_result_hash` is the digest of the text the MAKER SUPPLIED, which
  # is not what `out` carries (that is the merged column, prior text included). It is
  # the operand the identical-redeliver guard above reads on the NEXT delivery. In
  # `detail` and not a new column, for DIVE-2518's reason: lifecycle_events is
  # append-only history and an ALTER leaves every pre-existing row with a NULL that
  # reads as "the maker typed nothing" rather than "not recorded yet".
  local _rd_emit_hash=""
  declare -F ledger_hash >/dev/null 2>&1 && (( want_result )) \
    && _rd_emit_hash=$(ledger_hash "${_TASK_RAW_RESULT-${result:-}}")
  ledger_emit task.delivered ident="$ident" task_id="$id" actor="$(task_actor "")" \
    out="${result:-}" detail="delivered to verifier ${vfier} (iteration ${iter}${iter_note}; awaiting ACK)${_rd_emit_hash:+ raw_result_hash=${_rd_emit_hash}}"
  # DIVE-4164: the delivery event asks for an ephemeral grader. Emitted HERE, in
  # the one funnel every delivery passes through, so "never maker-spawned" is
  # structural — see _grader_spawn_request. `|| true`: the row is already durably
  # updated and a bookkeeping write must never fail a recorded delivery.
  declare -F _grader_spawn_request >/dev/null 2>&1 \
    && _grader_spawn_request "$ident" "$id" "$vfier" "$iter" || true

  # DIVE-3503 — `task deliver` is a terminal boundary for the MAKER even though
  # the row stays open, so it reaps like done/cancel. Same predicate, same
  # protections; see src/lib/reap.sh.
  declare -F _reap_at_task_boundary >/dev/null 2>&1 && _reap_at_task_boundary "deliver" "$ident" || true

  ok "$ident ready for review — delivered to verifier '$vfier' (iteration ${iter}${iter_note}; awaiting ACK)" \
     '{id:($i|tonumber), ident:$id, status:"todo", routedTo:$v, role:"verifier", handoff:"delivered", acknowledged:false, iteration:($n|tonumber)}' \
     --arg i "$id" --arg id "$ident" --arg v "$vfier" --arg n "$iter"
}

# DIVE-6938: `task reject` and everything below it to the end of cmd_task_reject
# stayed in the core when task/delivery.sh moved to the devteam plugin. A verifier
# row's bounce is the other half of the hand-off above it (verify_policy is core),
# the heartbeat's wake nudge reads its FIX block, and task/answer.sh resumes the
# iteration-cap gate it files. Pull-request delivery, grading and merging are the
# plugin's.
# DIVE-477: the verifier's FAIL verdict. The maker's work missed the bar, so
# bounce the task back to the maker with feedback for another pass — UNLESS we've
# reached max_iterations, where the loop is stuck and we park it on a human
# (`task need`) rather than ping-pong forever. Only meaningful mid-loop
# (maker_agent set); a plain task has no maker to bounce to.
# DIVE-2777: the ONE emitter for a bounce, shared by both of `reject`'s write
# sites — the ordinary bounce-back and the max_iterations escalation. It is a
# function rather than two call-sites-worth of inline `ledger_emit` for the exact
# reason this ticket exists: DIVE-2483 fixed a class in three places and left a
# fourth hand-rolled copy, which then survived the fix meant to kill it. The next
# path added to `reject` should inherit this rather than re-derive it.
#
# `out` is the SUPERSEDED text, deliberately, not the rejection line. output_hash
# is then sha256 of what was on the row when the bounce landed, so it EQUALS the
# `task.delivered` output_hash for the same ident and a reader can say WHICH
# delivery this bounce displaced. The rejection text itself is on the row and
# needs no hash.
# ── DIVE-4144 — A REJECT THAT NAMES NO FIX BUYS AN EXTRA ITERATION ───────────
#
# AXIS: the autonomy number. Every maker<->verifier round is a COLD RELOAD of a
# PR the maker had closed out, so an iteration is not a cheap retry — it is the
# most expensive shape the loop has. Measured on DIVE-4113 (2026-09-09): three
# iterations, of which iteration 2 was a bare re-deliver that changed NOTHING
# (olivia: "ITERATION 2 CHANGED NOTHING vs iteration 1"). What closed it in
# iteration 3 was already sitting in olivia's ITERATION-1 reject, in this shape:
#
#     FIX (either closes it): (a) ... (b) ...
#
# i.e. the information that ended the loop was present two rounds early and was
# not structured where the maker would act on it. So the three arms here are one
# change: make the fix SAYABLE (the template), make it REACH the maker (the wake
# nudge), and make a re-deliver that ignored it VISIBLE (the identical-redeliver
# refusal). Any one alone leaves the round in place.
#
# WHAT COUNTS AS NAMING A FIX, and it is deliberately ONE marker rather than a
# prose classifier: a `FIX` label followed by a separator and at least one
# alphanumeric character. Not a judgement about whether the fix is GOOD — that
# is the maker's read and no regex can hold it — only that the reject carries a
# labelled, greppable one, which is the property the wake nudge below needs in
# order to extract anything at all. The leading non-alphanumeric boundary is
# load-bearing: without it "prefix: ..." satisfies the check.
_REJECT_FIX_MARKER_RE='(^|[^[:alnum:]])[Ff][Ii][Xx][[:space:]]*([(:=-]|—)[^[:alnum:]]*[[:alnum:]]'

# The text every refusal prints. One string, so the refusal, the `--help` line
# and the tests cannot drift into describing three different templates.
_REJECT_TEMPLATE_HINT='FINDING: <what is wrong, and the evidence you read> / FIX: <the concrete testable change that closes it — "(a) ... (b) ..." alternatives are fine> / VERIFY: <what you will re-run to grade the next pass>'

# rc=0 when the feedback names a fix.
_reject_feedback_names_a_fix() {
  [[ "${1:-}" =~ $_REJECT_FIX_MARKER_RE ]]
}

# Print the FIX block of a reject's recorded text — from the LAST `FIX` marker to
# the end — flattened to one line and capped. The LAST occurrence, not the first,
# because `_task_guard_result_over_closed` appends: on a re-reject the row carries
# the superseded text FIRST and the live rejection last, so the first match would
# hand the maker the fix it has already addressed. Capped at 700 chars because the
# consumer is a single-line /goal nudge, not a document.
_reject_fix_block() {
  printf '%s' "${1:-}" | tr '\n\t' '  ' | awk '
    { line=$0; low=tolower(line); p=0; i=1
      while (match(substr(low,i), /fix[ ]*[(:=-]/)) { p = i + RSTART - 1; i = p + 1 }
      if (p>0) { b=substr(line,p); if (length(b)>700) b=substr(b,1,700) "…"; print b } }'
}

_task_reject_emit_event() {
  local ident="$1" id="$2" actor="$3" prev="$4" iter="$5" maxi="$6" disposition="$7"
  local prior
  if (( ${#prev} )); then
    prior="superseded (${#prev} bytes, preserved on the row)"
  else
    prior="none"
  fi
  ledger_emit task.rejected ident="$ident" task_id="$id" actor="$actor" \
    out="$prev" \
    detail="rejected by ${actor} at iteration ${iter}${maxi:+/$maxi}, ${disposition}; prior_result=${prior}"
  # DIVE-4866: what happens after a failed attempt (retry-action). Both reject
  # sites come through here, so the escalation is receipted as well as the
  # bounce. Additive only; see src/lib/reflex.sh.
  local _rx_res="retry_with_feedback"
  [[ "$disposition" == escalated* ]] && _rx_res="human"
  reflex_receipt policy=retry-action ident="$ident" task_id="$id" actor="$actor" \
    result="$_rx_res" candidates="retry_with_feedback,human" \
    signals="$(jq -cn --arg i "$iter" --arg m "$maxi" '{iteration:($i|tonumber? // null), max_iterations:($m|tonumber? // null)}' 2>/dev/null)" \
    effect="$(jq -cn --arg t "$ident" --arg d "$disposition" '{task:$t, disposition:(if ($d|startswith("escalated")) then "escalated" else "bounced" end)}' 2>/dev/null)" \
    2>/dev/null || true
  # DIVE-3932: the verdict lands on the VERIFIER's own open run, and closes it —
  # producing a verdict is the verifier's end boundary. The maker's run for this
  # iteration was already closed `handed_to_verifier`; it is deliberately NOT
  # reopened or rewritten, because the rejection is a fact about a later attempt
  # by a different agent, and rewriting the maker's terminal record is exactly the
  # silent-overwrite the retry lineage exists to avoid. The maker's next pass gets
  # its own run, linked by parent_run_id.
  _run_event_for_task "$id" verifier.rejected \
    "{\"iteration\":$(_run_json_str "$iter"),\"disposition\":$(_run_json_str "$disposition")}" || true
  _run_close_for_task "$id" completed verifier_rejected || true
}

# ============================================================================
# DIVE-4476 — THE ESCALATION ASK IS WRITTEN BY THE PRODUCT, SO THE PRODUCT
# COMPOSES IT FROM THE ROW.
#
# lodar, 2026-09-14 02:36Z, reading the DIVE-4471 escalation on his phone:
# "confusing phrasing.. do i [open the PR] and submit approve?" and 02:37Z "our
# human gate is still unfriendly and not fixed then?". What he was sent was
# "A piece of work has failed review 2 times and stopped. Decide whether to keep
# going or drop it." — DIVE-4176's rewrite, which fixed the READABILITY (no ident,
# no pasted feedback) and left three things broken that readability does not grade:
#
#   1. it names NO WORK. "A piece of work" is every row on the board. He cannot
#      tell what he is deciding about without opening a link.
#   2. its BUTTON was not either outcome. `--type=manual` renders one "✋ Tap ✅
#      Done" (src/task/notify.sh) while the sentence offers "keep going or drop
#      it" — so the only tap available answers neither half of the question.
#   3. it went to HIM FIRST. `manual` is tier-2 by type, and a two-strike stop is
#      a lead's call (DIVE-4346/4365: the orchestrator clears first).
#
# The fix for all three is the same one: file the DECISION that is actually being
# taken — `--type=decision`, which defaults to tier 1 and therefore ROUTES to the
# filing verifier's lead, with two spelled-out options and the lead's default as
# `--recommend`. The human sees it only when the chart resolves nobody above the
# verifier, and by then it is a readable sentence with two real buttons.
#
# WHY THE COMPOSITION IS DEFENSIVE, AND THIS IS THE LOAD-BEARING PART. Naming the
# row means interpolating the TITLE, and titles on this board are written by
# agents for agents: "DIVE-4462 --options seam", "cli-3754 launcher entry point".
# Every one of those shapes is refused by the readability rule in `task need`,
# `cmd_task_need` exits rather than returns, and the refusal would make `task
# reject` ITSELF FAIL at the iteration cap — the exact failure DIVE-4176 hit and
# recorded (community/wiki/the-readability-rule-is-about-the-reader-not-the-tier.md,
# section 6: "the one bounce that ends a loop stops producing the gate that ends
# it"). A product-written ask must therefore be UNCONDITIONALLY fileable.
#
# So the subject is built by the SAME classifier that would refuse it
# (`_gate_ask_jargon_term`), taking words until the first token a person outside
# our codebase cannot read, and the composed ask is measured against the SAME word
# cap (`_GATE_ASK_MAX_WORDS`) before it is returned. If either the subject or the
# finding clause cannot be made readable, it is DROPPED and the sentence degrades
# to the subject-free form, which is lint-clean by construction. Degrading loses a
# hint; refusing loses the gate.
#
# DIVE-4537 — THE OPTIONS NAME WHAT THE ANSWER DOES, BECAUSE NOW IT DOES IT.
# "the lead takes it over" described who was left holding the row, not an
# outcome, and it was not even true: answering this gate cleared the question and
# left the loop exactly as stopped as it was (iteration == max_iterations, no
# maker, no resume verb — measured on DIVE-4520, where the disposition "keep
# going" sat written on the row for 83 minutes because the three verbs that
# execute it are `task verifier --max-iters`, `need --withdraw` and `task reject`,
# in that order, and the answering lead holds none of them:
# community/wiki/a-withdrawn-iteration-cap-gate-leaves-the-loop-with-no-owner-and-no-resume-verb.md).
# `cmd_task_answer` now performs the resume itself, so each option can say what
# its tap produces. Keep both readable: these two strings ARE the two buttons.
_ESCALATION_OPTIONS='keep going — send it back for another pass|drop it — stop the work, keep the findings'
_ESCALATION_RECOMMEND='keep going — send it back for another pass'

# Print a leading run of <max-words> readable words of <text>, stopping at the
# first token the gate-ask classifier calls an internal name. Stopping rather
# than DELETING is deliberate: a title reads as a phrase, and a hole punched in
# the middle of one ("the seam is unswept") is harder to read than a short one.
_task_escalation_phrase() { # <text> <max-words> -> phrase (possibly empty)
  local _ep_raw="${1:-}" _ep_max="${2:-10}" _ep_out="" _ep_w _ep_n=0
  # A title's tail clause is where the filer puts the mechanism and the
  # attribution — "… — name the work + two outcomes (lodar 2026-09-14)". Cut it
  # before word-counting so the budget is spent on the subject, not the aside.
  _ep_raw="${_ep_raw%%(*}"
  _ep_raw="${_ep_raw%%—*}"
  _ep_raw="${_ep_raw%%$'\n'*}"
  for _ep_w in $_ep_raw; do
    if declare -F _gate_ask_jargon_term >/dev/null 2>&1; then
      _gate_ask_jargon_term "$_ep_w" >/dev/null 2>&1 && break
    fi
    _ep_out="${_ep_out:+${_ep_out} }${_ep_w}"
    _ep_n=$(( _ep_n + 1 ))
    (( _ep_n >= _ep_max )) && break
  done
  # Trailing punctuation left behind by the cut reads as a typo on a phone, and
  # a phrase cut mid-clause ends on a dangling function word ("… writes a machine
  # ask a"). Strip both, repeatedly, because one exposes the other.
  local _ep_last
  while [[ -n "$_ep_out" ]]; do
    if [[ "$_ep_out" == *[,\;:.-] ]]; then _ep_out="${_ep_out%?}"; continue; fi
    _ep_last="${_ep_out##* }"
    case "${_ep_last,,}" in
      a|an|the|and|but|or|of|to|in|on|for|with|that|is|was|its|it|by|as|at|from|not|no)
        [[ "$_ep_out" == *" "* ]] || { _ep_out=""; break; }
        _ep_out="${_ep_out% *}" ;;
      *) break ;;
    esac
  done
  printf '%s' "$_ep_out"
}

# The one clause of the verifier's last finding that a person can read. Taken
# from the FINDING half of the reject template (`_REJECT_TEMPLATE_HINT`) when it
# is present, because the FIX half is addressed to the maker and is machine
# prose by design. Empty whenever it cannot be made readable, which is the
# common case and is fine — the full text is on the row's `result`.
_task_escalation_finding() { # <feedback text> -> clause (possibly empty)
  local _ef_txt="${1:-}" _ef_cl
  _ef_txt=$(printf '%s' "$_ef_txt" | tr '\n\t' '  ')
  # the last FINDING, for the same reason _reject_fix_block takes the last FIX:
  # a re-reject carries the superseded text first.
  case "$_ef_txt" in
    *FINDING:*) _ef_cl="${_ef_txt##*FINDING:}" ;;
    # DIVE-4476 iteration 3: NO fallback. The call site hands this function
    # `fb_txt` AFTER `_task_guard_result_over_closed` merged the MAKER's prior
    # result into it (src/task/status.sh:122), so a "first colon wins" fallback
    # lands inside the maker's own delivered text and shows the maker's
    # self-report to the human AS the verifier's finding — on a gate whose two
    # buttons are keep-going / drop-it, which is to say it argues for the wrong
    # button in the maker's words. Unlabelled feedback is the COMMON case (the
    # refusal upstream requires a FIX label only, and `--no-fix=` is a second
    # legal exit with neither label): 196 of 285 recorded rejects on this board,
    # 69%. No FINDING label therefore means no clause, which is what the
    # docstring above already promises and what the composer degrades cleanly for.
    *) _ef_cl="" ;;
  esac
  # one clause only — the first sentence or separator wins. `FIX:` is a separator
  # too: the template writes "FINDING: … / FIX: …", but that " / " is a convention
  # and is not enforced, so a finding written "FINDING: the relay never lands FIX:
  # do X" would otherwise leak the very label the docstring means to exclude.
  _ef_cl="${_ef_cl%%FIX:*}"
  _ef_cl="${_ef_cl%%.*}"; _ef_cl="${_ef_cl%%;*}"; _ef_cl="${_ef_cl%% / *}"
  _ef_cl="${_ef_cl#"${_ef_cl%%[![:space:]]*}"}"
  _ef_cl=$(_task_escalation_phrase "$_ef_cl" 5)
  # A one- or two-word fragment is noise, not a hint.
  local -a _ef_w=(); read -r -a _ef_w <<<"$_ef_cl"
  (( ${#_ef_w[@]} >= 3 )) || _ef_cl=""
  printf '%s' "$_ef_cl"
}

# The ask itself. Contract: the return value ALWAYS passes the `task need`
# readability rule, whatever is on the row.
_task_escalation_ask() { # <row id> <iterations> [feedback text]
  local _ea_id="${1:-}" _ea_iter="${2:-2}" _ea_fb="${3:-}"
  local _ea_title="" _ea_subj="" _ea_find="" _ea_count _ea_ask _ea_max="${_GATE_ASK_MAX_WORDS:-25}"
  case "$_ea_iter" in
    # `max_iterations=1` is legal (tests/task_reject_trace_unit.sh's own fixture
    # uses it) and rendered "sent back 1 times" to the person deciding.
    1) _ea_count="once" ;;
    2) _ea_count="twice" ;;
    *) _ea_count="${_ea_iter} times" ;;
  esac
  # The subject-free sentence is the FLOOR: 14 words, no internal names, and it
  # is what every degradation below falls back to.
  local _ea_base="The work was sent back ${_ea_count} and has stopped. Keep going, or drop it?"
  [[ "$_ea_id" =~ ^[0-9]+$ ]] || { printf '%s' "$_ea_base"; return 0; }
  _ea_title=$(db "SELECT COALESCE(title,'') FROM tasks WHERE id=${_ea_id};" 2>/dev/null) || _ea_title=""
  _ea_subj=$(_task_escalation_phrase "$_ea_title" 9)
  # Under three words the subject names nothing ("Loop two-strike" is not a
  # subject), so it buys a cut title at no readability gain.
  local -a _ea_sw=(); read -r -a _ea_sw <<<"$_ea_subj"
  (( ${#_ea_sw[@]} >= 3 )) || _ea_subj=""
  [[ -z "$_ea_subj" ]] && { printf '%s' "$_ea_base"; return 0; }
  _ea_find=$(_task_escalation_finding "$_ea_fb")
  _ea_ask="${_ea_subj}: sent back ${_ea_count} (${_ea_find}) and stopped. Keep going, or drop it?"
  [[ -n "$_ea_find" ]] || _ea_ask="${_ea_subj}: sent back ${_ea_count} and stopped. Keep going, or drop it?"
  # MEASURE THE COMPOSED STRING, do not trust the arithmetic of the budget. Drop
  # the finding first (it is the hint), then the subject (it is the name), then
  # the floor — each step strictly shorter and strictly more readable.
  if declare -F _gate_ask_word_count >/dev/null 2>&1; then
    if (( $(_gate_ask_word_count "$_ea_ask") > _ea_max )); then
      _ea_ask="${_ea_subj}: sent back ${_ea_count} and stopped. Keep going, or drop it?"
      (( $(_gate_ask_word_count "$_ea_ask") > _ea_max )) && _ea_ask="$_ea_base"
    fi
  fi
  if declare -F _gate_ask_jargon_term >/dev/null 2>&1; then
    _gate_ask_jargon_term "$_ea_ask" >/dev/null 2>&1 && _ea_ask="$_ea_base"
  fi
  printf '%s' "$_ea_ask"
}

cmd_task_reject() {
  tasks_db_init
  local task="" feedback="" no_fix="" merge_conflict=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --feedback=*) feedback="${1#*=}" ;;
      --reason=*)   feedback="${1#*=}" ;;
      # DIVE-4144: the DECLARED exit from the names-a-fix refusal below. A
      # verifier who has genuinely found a defect it cannot prescribe a fix for
      # must still be able to bounce — a refusal with no exit converts a
      # wrong-but-moving row into a stuck one and the next agent routes around
      # it. It takes a reason rather than being a bare switch for the same
      # reason --no-pr does: the reason is a claim the verifier can be held to,
      # and it is what the maker reads instead of a fix.
      --no-fix=*)   no_fix="${1#*=}" ;;
      --no-fix)     fail "$E_USAGE" "--no-fix needs a reason: --no-fix=\"<why you cannot name the fix>\" (DIVE-4144)" ;;
      # DIVE-6753: the merger's bounce for a PASSED delivery that only stopped
      # being mergeable. Checked against the row below, never taken on trust.
      --merge-conflict) merge_conflict=1 ;;
      -*)           fail "$E_USAGE" "unknown flag: $1" ;;
      *)            [[ -z "$task" ]] && task="$1" || fail "$E_USAGE" "unexpected arg: $1" ;;
    esac
    shift
  done
  [[ -n "$task" ]] || fail "$E_USAGE" "usage: 5dive task reject <id|TASK-N> [--feedback=\"FINDING: … FIX: … VERIFY: …\"] [--merge-conflict]"
  resolve_task_id "$task"; local id="$RESOLVED_TASK_ID" ident="$RESOLVED_TASK_IDENT"
  local maker iter maxi vfier
  maker=$(db "SELECT COALESCE(maker_agent,'')    FROM tasks WHERE id=${id};")
  iter=$(db  "SELECT COALESCE(iteration,0)       FROM tasks WHERE id=${id};")
  maxi=$(db  "SELECT COALESCE(max_iterations,0)  FROM tasks WHERE id=${id};")
  vfier=$(db "SELECT COALESCE(verifier,'')       FROM tasks WHERE id=${id};")
  [[ -n "$maker" ]] || fail "$E_VALIDATION" \
    "$ident is not in a maker→verifier loop (no maker to bounce to) — use 'task need'/'task block' for a plain rejection"
  # DIVE-2112: found by olivia verifying DIVE-2067 — whose refusal text pointed makers HERE.
  # Measured on a fixture: a MAKER reject of an already-done task returned rc=0, reopened it,
  # replaced the verifier ACK, and — because the string hard-coded the RECORDED verifier —
  # recorded the write under a verifier who never made it. dev2 pressed the button, the board
  # said olivia did. Destroying a record is bad; MANUFACTURING a false one is worse.
  #
  # Scoped like DIVE-2067 rather than symmetrically: a lead bouncing an OPEN task is
  # legitimate and stays working. Only the two cases with nothing to escape from are refused.
  _rj_actor=$(task_actor "")
  # DIVE-7120: the merge tick bounces a blocked merge from the heartbeat, with no
  # seat behind it, so it names itself. Honoured only as a plain shell variable,
  # which only code in this process can set: one that arrives in the ENVIRONMENT
  # (`VAR=… 5dive task reject`) is anyone's claim, and is ignored.
  local _rj_tick=0
  if [[ -n "${_TASK_MERGE_TICK_ACTOR:-}" ]] \
     && ! printenv _TASK_MERGE_TICK_ACTOR >/dev/null 2>&1; then
    _rj_actor="$_TASK_MERGE_TICK_ACTOR"; _rj_tick=1
  fi
  _rj_st=$(db "SELECT COALESCE(status,'') FROM tasks WHERE id=${id};")
  # (1) the writer may not grade its own work (DIVE-477) — and a maker reject would otherwise
  # be filed under the verifier's name, which is the false-record half.
  if [[ -n "$maker" && "$_rj_actor" == "$maker" ]]; then
    policy_refuse "$E_CONFLICT" reject-by-maker DIVE-2112 "$ident" \
      "$ident lists you ('${_rj_actor}') as its MAKER. A reject is the verifier's grade, so this would be the writer grading its own delivery (DIVE-477) and would be recorded under '${vfier:-the verifier}''s name. Ask '${vfier:-the verifier}' to bounce it back, or send them what you found and let them decide."
  fi
  # (2) a CLOSED, graded task is not reopened by someone other than its grader. Deliberately
  # names no alternative verb: this fix exists because DIVE-2067's refusal enumerated one.
  if [[ "$_rj_st" == 'done' && -n "$vfier" && "$_rj_actor" != "$vfier" ]]; then
    policy_refuse "$E_CONFLICT" reject-over-closed DIVE-2112 "$ident" \
      "$ident is already done and was graded by '${vfier}', not by you ('${_rj_actor}'). Reopening it here would discard that grade and file the reopen under '${vfier}''s name. '${vfier}' can reopen their own grade; anyone else should raise a NEW task citing $ident."
  fi
  # DIVE-4144 (arm 1): REFUSE A REJECT THAT NAMES NO FIX. Placed AFTER the
  # DIVE-2112 identity refusals and BEFORE any write, so an unstructured bounce
  # is a pure no-op — the row keeps the maker's delivered result, the loop counter
  # does not move, and the verifier re-runs one command. Placed after the identity
  # checks specifically because "you may not grade your own work" is the stronger
  # thing to say to a maker who reached this verb: telling them to add a FIX block
  # first would send them to write one for a reject they are not allowed to file.
  if ! _reject_feedback_names_a_fix "$feedback"; then
    if [[ -n "$no_fix" ]]; then
      warn "$ident: rejected WITHOUT a fix (--no-fix, DIVE-4144) — '${no_fix}'. The maker reads that instead of a FIX block, so expect it to come back asking; if you can name the change, say it and save the round."
      feedback="${feedback:-no feedback given} [no FIX named — ${no_fix}]"
    else
      policy_refuse "$E_VALIDATION" reject-names-no-fix DIVE-4144 "$ident" \
        "$ident: this reject names no FIX, so it costs the maker a full round to find out what you want. Measured on DIVE-4113: the fix that closed it was already in the iteration-1 reject, and iteration 2 changed nothing because the feedback was not actionable. NOTHING WAS WRITTEN — the row still carries the maker's delivered result and the iteration counter has not moved; re-run this verb with the fix named. TEMPLATE: --feedback=\"${_REJECT_TEMPLATE_HINT}\". A fix is 'named' when the feedback carries a FIX label with something after it; the wording is yours. If you genuinely cannot prescribe one, say why and it proceeds (audited): '5dive task reject $ident --feedback=\"...\" --no-fix=\"<why>\"'."
    fi
  fi
  # DIVE-6753: A MERGE-CONFLICT BOUNCE AFTER A PASS IS NOT AN ITERATION. On
  # 2026-10-22 three rows (DIVE-6716, -6729, -6717) each graded PASS at the
  # delivered head, then went CONFLICTING because a sibling merged first; the
  # merger's reject spent the last of max_iterations=2 and filed a keep-going /
  # drop-it gate for work nobody had found a defect in. The cap counts quality
  # rounds, and a rebase is not one. So --merge-conflict bounces WITHOUT spending
  # one: the bounce below raises max_iterations by one, which is exactly what the
  # re-delivery's iteration bump then takes back, and the cap branch is skipped.
  #
  # The flag is a CLAIM about the row, so it is checked against the row, before
  # any write: a quality reject must not be able to wear it. Three facts, all
  # structural columns (never result text, which the maker writes):
  #   - the latest verdict is a PASS, recorded at or after the current delivery
  #     and not followed by a reject — a PASS on an older head grades nothing here;
  #   - the caller is the seat that owes the merge, or the seat that graded it.
  if (( merge_conflict )); then
    local _mc_row _mc_verdict _mc_fresh _mc_owner _mc_grader
    _mc_row=$(db "SELECT COALESCE(graded_verdict,'')||x'1f'||
        CASE WHEN graded_verdict_at IS NOT NULL AND handoff_delivered_at IS NOT NULL
              AND graded_verdict_at >= handoff_delivered_at
              AND (handoff_rejected_at IS NULL OR handoff_rejected_at < graded_verdict_at)
             THEN 1 ELSE 0 END||x'1f'||
        COALESCE(merge_owner,'')||x'1f'||COALESCE(graded_by,'')
      FROM tasks WHERE id=${id};")
    IFS=$'\x1f' read -r _mc_verdict _mc_fresh _mc_owner _mc_grader <<<"$_mc_row"
    if [[ "$_mc_verdict" != 'pass' || "$_mc_fresh" != '1' ]]; then
      policy_refuse "$E_CONFLICT" reject-merge-conflict-without-pass DIVE-6753 "$ident" \
        "$ident: --merge-conflict says the work PASSED and only the merge is blocked, but this row's current delivery carries no PASS (verdict '${_mc_verdict:-none}'$([[ "$_mc_verdict" == pass ]] && printf ', recorded before the current delivery or since rejected')). NOTHING WAS WRITTEN. If the work has a defect, reject it without --merge-conflict; that bounce counts toward the iteration cap."
    fi
    if (( ! _rj_tick )) && [[ "$_rj_actor" != "$_mc_owner" && "$_rj_actor" != "$_mc_grader" && "$_rj_actor" != "$vfier" ]]; then
      policy_refuse "$E_CONFLICT" reject-merge-conflict-not-merger DIVE-6753 "$ident" \
        "$ident: --merge-conflict is the merger's bounce, and you ('${_rj_actor}') neither owe this merge ('${_mc_owner:-nobody}') nor graded it ('${_mc_grader:-nobody}'). NOTHING WAS WRITTEN. Tell the merge owner the branch conflicts and let them bounce it."
    fi
  fi
  # (3) attribute to the REAL actor, never to the recorded verifier by assumption.
  local fb_txt="❌ ${_rj_actor} rejected (iteration ${iter}): ${feedback:-no feedback given}"
  (( merge_conflict )) && fb_txt="❌ ${_rj_actor} rejected for a MERGE CONFLICT after a PASS (iteration ${iter}, not counted toward the cap): ${feedback:-no feedback given}"
  # (4) never silently discard a landed record — VIA THE SHARED GUARD, not a
  # private copy of it.
  #
  # DIVE-2773. `reject` cannot write a BLANK (a missing --feedback substitutes
  # "no feedback given" above), so it is not in the first-close-needs-a-reason
  # population at all. Its defect was the other one, and it is DIVE-2762 EXACTLY,
  # one verb over: the hand-rolled preservation this replaces read
  #
  #     if [[ "$_rj_st" == 'done' && -n "$_rj_prev" ]]; then ... fi
  #
  # so the preservation FIRED ONLY ON A `done` ROW. A row delivered to a verifier
  # is `todo` BY DESIGN — that is the rail's own contract, a correct `task done`
  # delivers it, status stays todo, assignee moves to the verifier. So on the
  # ORDINARY reject path, the one the loop manufactures on every bounce, `_rj_st`
  # is 'todo', the branch did not fire, and the bare UPDATE below replaced the
  # MAKER'S RESULT with the rejection text. No warning, no marker, no audit of
  # the overwritten value.
  #
  # That is DIVE-2762's finding verbatim: the guard keyed on CLOSED-NESS while
  # the population is CARRIES-A-RESULT. DIVE-2483 repaired exactly that for
  # done/deliver/verify by routing all three through
  # `_task_guard_result_over_closed`. `cmd_task_reject` was never one of its call
  # sites; it kept a private copy of the OLD, WRONG predicate and so survived the
  # fix meant to kill the class — while wearing a DIVE-2067 marker that made it
  # look handled. Fixing a class in three places and leaving a fourth hand-rolled
  # copy is how this got here, which is why the remedy is one predicate and not a
  # fourth condition: the next verb added inherits the guard instead of a habit.
  #
  # append_result=1 rather than 0, and that is load-bearing: on a CLOSED row the
  # guard's default is to REFUSE, which would break the one legitimate reopen
  # DIVE-2112 allows (the recorded verifier withdrawing their own grade) — the
  # very case the old private branch existed to serve. Asking for the append is
  # what makes this a strict widening. Note the seam puts the PRIOR text first
  # now, where the old marker put it last; that is the shared convention's order
  # and a single grep still finds every superseded record.
  #
  # DIVE-2777. Read the prior text BEFORE the guard runs, for the lifecycle event
  # below — after it, `$fb_txt` is the merged string and the question "was there a
  # record here to supersede" is no longer answerable from the row.
  local _rj_prev; _rj_prev=$(db "SELECT COALESCE(result,'') FROM tasks WHERE id=${id};")
  _task_guard_result_over_closed "$id" "$ident" reject "$fb_txt" 1 0 reject-result-over-open
  fb_txt="$_TASK_GUARDED_RESULT"
  # DIVE-1495: a reject supersedes any still-open need-gate on this task. Leaving
  # it 'pending' (need_answered_at NULL) let the DIVE-1490 re-nag ladder keep
  # firing a question the reject already mooted (CNCL-9: lodar was re-nagged AFTER
  # the task was rejected). Resolve it as auto:reject so the open-gate predicate
  # (need_type set AND need_answered_at NULL) stops matching, while preserving the
  # gate row for audit. The max_iterations branch below then files its OWN fresh
  # manual gate to a human on purpose.
  local _open_gate; _open_gate=$(db "SELECT CASE WHEN need_type IS NOT NULL
        AND need_answered_at IS NULL THEN 1 ELSE 0 END FROM tasks WHERE id=${id};")
  # DIVE-2196: ...but NOT a tier-2 one. The supersede below writes
  # need_answered_by='auto:reject' with raw SQL, which is a NON-HUMAN provenance on
  # a gate the tier-2 floor exists to keep human-only — cmd_task_answer refuses
  # exactly that write, and this path reaches around it. `task done` over a live
  # gate is already refused (DIVE-555); reject was the remaining verb by which an
  # agent could clear a human's pending question as a side effect of its own move.
  # Scoped to an AGENT actor: a genuine human caller is the very party the gate is
  # waiting on, and an unattributable one ('none': CI, root cron) is the different
  # question DIVE-2007 got wrong by answering it here. Tier<=1 keeps DIVE-1495's
  # supersede untouched — a fleet-actionable gate is one an agent could have
  # cleared anyway, and leaving it pending is the CNCL-9 re-nag defect.
  if [[ "$_open_gate" == "1" ]]; then
    # EXPLICIT tier only. Every gate filed through `task need` writes a tier, so a
    # NULL one is a legacy or hand-inserted row that predates tiers — inferring a
    # human-only floor from a missing value would retro-fit this refusal onto rows
    # nobody ever tiered and silently break DIVE-1495's supersede where it has
    # always applied (caught by tests/gate_verifier_route_unit.sh, whose DIVE-505
    # fixture is exactly that shape). Fail-closed on an absent tier belongs where a
    # gate is being ANSWERED — a grant; here the question is whether a rail that has
    # worked since DIVE-1495 keeps working.
    local _og_tier _og_type _og_actor _og_kind
    _og_tier=$(db "SELECT COALESCE(tier,'')            FROM tasks WHERE id=${id};")
    _og_type=$(db "SELECT COALESCE(need_type,'gate')   FROM tasks WHERE id=${id};")
    _og_actor=$(_gate_withdraw_actor)          # "agent <name>" | "human" | "none"
    _og_kind="${_og_actor%% *}"
    if [[ -n "$_og_tier" && "$_og_tier" -ge 2 && "$_og_kind" == "agent" ]]; then
      # MIRROR QUESTION (main, pre-merge): what does this guard make unreachable?
      # A verifier who grades the work a FAIL while a tier-2 gate stands. If the
      # only answer were "wait for the human", the rail would convert a
      # wrong-but-moving state into a correct-but-stuck one and the next agent
      # would route around it. So the refusal PRINTS the exit, and which exit
      # depends on who the caller is:
      #   - you filed the gate  -> you can retire it yourself: `need --withdraw`
      #     then reject. Two explicit steps, one of them recorded in gate_history
      #     as a withdrawal, which is the whole difference from a forged answer.
      #   - someone else filed it -> you cannot retire their ask and must not
      #     answer it for them, but your GRADE does not have to wait on it:
      #     `task set-body --append` records the verdict now, the reject lands
      #     when the gate clears. Nothing is lost, only the loop transition waits.
      local _og_filer _og_me _og_exit
      _og_filer=$(db "SELECT COALESCE(NULLIF(gate_filed_by,''), assignee, '') FROM tasks WHERE id=${id};")
      _og_me="${_og_actor#agent }"
      if [[ -n "$_og_filer" && "$_og_filer" == "$_og_me" ]]; then
        _og_exit="You filed this gate, so you can retire it yourself: '5dive task need $ident --withdraw' (a withdrawal, archived to gate_history — not an answer put in a human's mouth), then reject. Do that only if your grade makes the question genuinely moot."
      else
        _og_exit="'${_og_filer:-its filer}' or their lead can withdraw it ('5dive task need $ident --withdraw') if your grade makes the question moot — ask them, do not answer it for them. Your grade does not have to wait on that: record it now with '5dive task set-body $ident \"VERDICT: ...\" --append' and send it to the maker, then reject once the gate clears."
      fi
      policy_refuse "$E_CONFLICT" reject-over-tier2-gate DIVE-2196 "$ident" \
        "$ident has an OPEN tier-2 ${_og_type} gate awaiting a human — rejecting it would mark that gate '(superseded)' with provenance 'auto:reject', i.e. an agent clearing a human-only gate as a side effect of its own move (DIVE-1117 floor, DIVE-2196). The wait is on the human, not on you. ${_og_exit} A human answering it ('5dive task answer $ident --value=...') also clears the way."
    fi
    local _sup_ts; _sup_ts=$(date -u '+%Y-%m-%d %H:%M:%S')
    db "UPDATE tasks SET need_answer='(superseded — task rejected, bounced to maker)',
          need_answered_at=$(sqlq "$_sup_ts"), need_answered_by='auto:reject', gate_pinged_at=NULL
        WHERE id=${id} AND need_answered_at IS NULL;"
    # DIVE-2054: task-store state — fenced.
    _task_store_audit_log "task reject gate-supersede" "ok" 0 -- "task=$ident" || true
    # DIVE-2410: superseded is settled. This one is the worst stale button of the
    # set — the gate now reads '(superseded ...)' with provenance auto:reject, so
    # a human tapping it would believe they authorized something an agent already
    # closed on their behalf.
    _task_gate_card_apply "$ident" die "superseded by auto:reject" || true
  fi
  # max_iterations reached -> stop bouncing, park it on a human to decide.
  # DIVE-2477 considered clearing done_at here too, by symmetry with the
  # bounce-back below, and MEASURED that it would be wrong: this branch does not
  # reopen the row, it files a gate — and on a row that was CLOSED, `task need`
  # refuses (rc=5, "is done — a closed row takes no new gate; file a follow-up"), so the status
  # stays 'done'. Clearing done_at would leave a done row with no close clock: a
  # NEW contradiction, not a fix. That refusal also means a reject at
  # max_iterations over a closed row cannot escalate at all (it writes the
  # feedback, then fails) — a separate pre-existing defect, deliberately not
  # ridden along here; graded as a documented control in
  # tests/task_close_preserves_done_at_unit.sh (arm G).
  if (( maxi > 0 && iter >= maxi && ! merge_conflict )); then
    db "UPDATE tasks SET result=$(sqlq "$fb_txt") WHERE id=${id};"
    _five_flush_write_notes
    # DIVE-2777: THE SECOND WRITE SITE GETS THE EVENT TOO, and this branch is the
    # one that most needs it — it is the terminal reject, the bounce that ends the
    # loop and parks it on a human, and it `return`s before the emit below.
    #
    # Emitting only from the ordinary path would have rebuilt this row's own
    # defect in the fix for it: DIVE-2483 routed three verbs through the shared
    # guard and left `reject`'s fourth site hand-rolled, which is the entire reason
    # this ticket exists. A trace that covers the routine bounce and goes silent on
    # the escalation is the same shape — the population is EVERY reject, not every
    # reject that happens to fall through.
    _task_reject_emit_event "$ident" "$id" "$_rj_actor" "$_rj_prev" "$iter" "$maxi" \
      "escalated to human review at the iteration cap (loop stuck, not bounced back)"
    warn "$ident hit max_iterations ($maxi) — escalating to human review"
    # DIVE-4176: this ask is written for a person — no ident, no branch, no
    # interpolated verifier feedback (that text is already on the row's `result`,
    # written six lines up, and the row is what the gate points at). The
    # readability refusal in `task need` grades this string like any other, so a
    # regression here would make `reject` itself fail at the iteration cap; the
    # composer above is written to be unconditionally fileable for that reason and
    # tests/escalation_ask_unit.sh grades the string it actually produces.
    #
    # DIVE-4476: `decision`, not `manual`. The type is not cosmetic — it is the
    # ROUTE and it is the BUTTONS. `manual` is tier-2 by type, so it went straight
    # to the paired human and rendered one "Tap ✅ Done" that answered neither half
    # of its own question. `decision` defaults to tier 1, which routes to the
    # filing verifier's lead (a two-strike stop is the orchestrator's call —
    # DIVE-4346/4365) and renders the two options below as the two taps. The human
    # is reached only when the chart resolves nobody above the verifier, which is
    # the fallback, not the destination.
    #
    # DIVE-11674: the ask is held in a variable so `task need` can recognise it as
    # the board's own question (see _gate_is_loop_stop_ask in src/task/need.sh).
    # The words in it are the row's title, so they say nothing about the request.
    local _TASK_LOOP_STOP_ASK=""
    _TASK_LOOP_STOP_ASK=$(_task_escalation_ask "$id" "$iter" "$fb_txt")
    cmd_task_need "$id" --type=decision --from="${vfier:-verifier}" \
      --options="$_ESCALATION_OPTIONS" --recommend="$_ESCALATION_RECOMMEND" \
      --ask="$_TASK_LOOP_STOP_ASK"
    return
  fi
  # Otherwise bounce back to the maker for another pass.
  # DIVE-2477: clear done_at. `task reject` is the one verb that REOPENS a closed
  # row (DIVE-2112 allows it for the recorded verifier withdrawing their own
  # grade, and refuses everyone else), and it left the close timestamp in place —
  # status='todo' on a row carrying a done_at, the same self-contradiction
  # DIVE-2113 refuses `task start` for. Latent before; load-bearing now that the
  # close verbs COALESCE, because a stale done_at would be PRESERVED as the real
  # close time on the next pass instead of stamped fresh.
  # DIVE-2624 (b): stamp the bounce. This is the ONLY event that makes the next
  # delivery a genuine second pass rather than a re-delivery of this one, and until
  # now it left no trace a later `task done` could read — which is why the iteration
  # counter had to bump on every delivery and so counted restores as rework. It is a
  # dedicated clock for the same reason handoff_delivered_at is one: updated_at moves
  # on any row touch and cannot answer "was there a reject since the last delivery".
  # DIVE-6753: a merge-conflict bounce raises the cap by the one iteration the
  # re-delivery will add, so the counter moves and the headroom does not.
  local _rj_cap_sql="" _rj_disp="bounced back to maker ${maker}"
  if (( merge_conflict )); then
    (( maxi > 0 )) && { _rj_cap_sql=", max_iterations=COALESCE(max_iterations,0)+1"; maxi=$((maxi + 1)); }
    _rj_disp="bounced back to maker ${maker} for a merge conflict after a PASS (not counted toward the cap)"
  fi
  db "UPDATE tasks SET status='todo', assignee=$(sqlq "$maker"), started_at=NULL, handoff_ack_at=NULL,
        handoff_rejected_at=datetime('now'),
        done_at=NULL, result=$(sqlq "$fb_txt")${_rj_cap_sql} WHERE id=${id};"
  # DIVE-2777: THE BOUNCE IS A LIFECYCLE EVENT. Until now `reject` emitted nothing
  # — the distinct kinds in the table were gate.answered, gate.filed,
  # policy.refused, ship, task.cancelled, task.created, task.delivered, task.done,
  # task.review, task.started, and no `task.rejected` among them. So a reject's
  # only trace was `handoff_rejected_at`, and :4426 NULLs that on the very next
  # delivery because it is an iteration-increment signal, not a log. A row that
  # goes rejected -> re-delivered -> closed therefore left NO machine-readable
  # trace that a bounce ever happened, which is why the historical count of
  # DIVE-2762-class destruction is a floor (3 known) rather than a number.
  #
  # It goes to lifecycle_events specifically because that table is APPEND-ONLY and
  # nothing on the re-delivery path touches it — the same property that makes
  # task.delivered's output_hash survive. A marker in `result` would not do: the
  # next delivery overwrites the column and takes the marker with it, which is the
  # design constraint olivia raised and then withdrew once main2 reproduced that
  # the surviving store already ships. So: emit the event, do NOT invent a new
  # durable column, and do NOT touch how handoff_rejected_at is spent.
  #
  # `out` carries the SUPERSEDED text, not the rejection line. output_hash is then
  # sha256 of what was on the row when the bounce landed, which is exactly the
  # value a later reader wants to compare against the task.delivered hash for the
  # same ident: same hash -> this bounce is the one that displaced that delivery.
  # The rejection text itself is on the row and needs no hash.
  #
  # This buys FORWARD countability only. It cannot backfill: an ordinary verifier
  # close also replaces `result`, so a destructive reject and a legitimate close
  # are indistinguishable by hash across the 278 existing task.delivered events
  # (270 mismatch — essentially the whole population). The census starts here.
  _task_reject_emit_event "$ident" "$id" "$_rj_actor" "$_rj_prev" "$iter" "$maxi" \
    "$_rj_disp"
  ok "$ident rejected — bounced back to maker '$maker' (iteration $iter${maxi:+/$maxi})" \
     '{id:($i|tonumber), ident:$id, status:"todo", bouncedTo:$m, role:"maker", iteration:($n|tonumber)}' \
     --arg i "$id" --arg id "$ident" --arg m "$maker" --arg n "$iter"
  # DIVE-3499: the sender-visible receipt. A verifier who has just bounced a row
  # cannot otherwise tell "the maker will pick this up" from "this vanished", and
  # closes the gap by pinging them — which costs the maker a full reload of a PR
  # they had closed out. Cannot fail; see src/lib/routing_receipt.sh.
  # The `|| true` and the stderr drop are the additive-only contract AT THE CALL
  # SITE, not belt-and-braces: a tree that sources a SUBSET of src/ — which is
  # what most harnesses do — has no routing_receipt, and bash turns that into
  # rc=127 on a verb that had already succeeded. Measured on
  # tests/task_reject_trace_unit.sh before this line existed. The wrapper's own
  # containment cannot cover the case where the wrapper is what is missing.
  routing_receipt "$ident" "$maker" "now owns it (bounced back)" 2>/dev/null || true
}

# DIVE-1375: fail-loud preflight at `task start` (Bobby gripe #3). Surface the
# identity/auth/repo gaps that otherwise get discovered mid-task — Marcus hit
# the git dubious-ownership wall on DIVE-1356. Every check is best-effort and
# ADVISORY: it prints heads-up warnings to stderr and NEVER blocks the start
# (fail-open). Repo checks run against the caller's cwd, so run `task start`
# from inside the repo you'll work in to get them. Suppress with --no-preflight.
_task_start_preflight() {
  local id="$1" ident="$2" actor="$3"
  local n=0
  _pf() { warn "preflight: $*"; n=$((n+1)); }

  # --- task-level: is the DONE path even reachable by THIS actor? ---
  # Assignee mismatch: the heartbeat only wakes the assignee, so a start by
  # someone else is legit but easy to do by accident — flag the mis-claim now.
  local asignee; asignee=$(db "SELECT COALESCE(assignee,'') FROM tasks WHERE id=${id};" 2>/dev/null || echo "")
  if [[ -n "$asignee" && -n "$actor" && "$actor" != "cli" && "$asignee" != "$actor" ]]; then
    _pf "assigned to '${asignee}', but you are '${actor}' — confirm you mean to take this over (the heartbeat wakes '${asignee}', not you)."
  fi
  # Pending human gate: this task cannot close via `task done` until the gate is
  # answered (DIVE-555). Cheaper to learn that before doing the work than after.
  local gt ga
  gt=$(db "SELECT COALESCE(need_type,'')        FROM tasks WHERE id=${id};" 2>/dev/null || echo "")
  ga=$(db "SELECT COALESCE(need_answered_at,'') FROM tasks WHERE id=${id};" 2>/dev/null || echo "")
  if [[ -n "$gt" && -z "$ga" ]]; then
    _pf "an unanswered '${gt}' gate is open on this task — 'task done' will be REFUSED until a human answers it (5dive task answer ${ident} ...)."
  fi

  # --- repo-level: only meaningful when cwd is (or should be) a git repo ---
  local gerr
  gerr=$(git -C . rev-parse --is-inside-work-tree 2>&1 >/dev/null)
  if [[ -n "$gerr" ]]; then
    # git refused to even look. The classic case is dubious ownership — EXACTLY
    # the wall Marcus hit on DIVE-1356 — so hand over the one-line fix.
    if grep -qi 'dubious ownership' <<<"$gerr"; then
      _pf "git refuses this repo (dubious ownership). Fix: git config --global --add safe.directory \"\$(pwd)\" — then retry your git commands."
    fi
    # Otherwise cwd just isn't a git repo → no repo checks apply; stay quiet.
  else
    # Real work tree — run the hygiene/auth checks.
    # Dirty worktree: pre-existing uncommitted changes get swept into your
    # commit on a shared checkout — a repeat gotcha across this fleet.
    local dirty; dirty=$(git -C . status --porcelain 2>/dev/null | wc -l | tr -d ' ')
    if [[ "${dirty:-0}" -gt 0 ]]; then
      _pf "worktree is DIRTY (${dirty} uncommitted path(s)) — a commit here may sweep sibling WIP; branch from origin/main or use a fresh worktree."
    fi
    # Git identity: an unset committer silently uses a default author that trips
    # remote author checks (e.g. the Vercel team gate on this project).
    local gemail; gemail=$(git -C . config user.email 2>/dev/null || echo "")
    [[ -z "$gemail" ]] && _pf "git user.email is unset here — commits will use a default identity that may be rejected by the remote's author check."
    # Push reachability: if there's an origin, sanity-check that SOME push
    # credential is on hand. Offline heuristic — no network probe.
    local remote; remote=$(git -C . remote get-url origin 2>/dev/null || echo "")
    if [[ -n "$remote" ]]; then
      case "$remote" in
        git@*|ssh://*)
          if ! ls "$HOME"/.ssh/id_* >/dev/null 2>&1 && [[ ! -e /home/claude/.ssh/id_ed25519 ]]; then
            _pf "origin is an SSH remote but no SSH key found under ~/.ssh — a push will fail; stage the key before you plan to push."
          fi ;;
        https://*)
          # DIVE-4341: this asked `gh auth status` and nothing else, so it fired on
          # EVERY agent seat of every provisioned box — twice wrong. (a) the shared
          # GH_CONFIG_DIR that profile.d exports is claude's 0600 one, so gh exits on
          # a config read and "no login" is what an unreadable config looks like from
          # here; (b) an agent seat is not SUPPOSED to hold its own login — it pushes
          # through the delegated rail, which the check never asked about. Name the
          # rail that WILL carry the push, and warn only when there is genuinely none.
          # Which push rail is a devteam question (lib/gh_config.sh); without the
          # plugin there is no delegated rail to name, so nothing is said.
          local _rail=""
          if declare -F gh_credential_rail >/dev/null 2>&1; then _rail=$(gh_credential_rail); fi
          case "$_rail" in
            none)
              _pf "origin is an HTTPS remote and NO push credential is reachable from this seat — not your own gh login, not the delegated claude rail, not the machine account. A push will prompt/fail; authenticate (gh auth login) or land it with '5dive push' from a seat that can." ;;
            claude|bot)
              : ;;  # the delegated rail carries it; warning here is the cry-wolf
          esac ;;
      esac
    fi
  fi

  unset -f _pf
  _TASK_PREFLIGHT_WARNINGS="$n"
  (( n > 0 )) && step "task ${ident}: ${n} preflight heads-up above — resolve before the work needs them (advisory; start proceeded)."
  return 0
}

# DIVE-12187: the webhook task the dispatcher would start before <id>, or nothing.
# Asked for the agent that is starting it (an unattributed caller: the row's
# assignee). A row already in progress is left alone: the dispatcher claimed it,
# and running work is not interrupted.
_task_start_now_ahead() {
  local id="$1" who; who=$(task_actor)
  [[ -n "$who" && "$who" != "cli" ]] || who=$(db "SELECT COALESCE(assignee,'') FROM tasks WHERE id=${id};" 2>/dev/null)
  [[ -n "$who" ]] || return 0
  db "SELECT t.ident FROM tasks t JOIN tasks me ON me.id=${id}
       WHERE me.status <> 'in_progress' AND t.id <> me.id AND t.assignee=$(sqlq "$who")
         AND $(_tasks_start_now_sql t.)
         AND (t.id < me.id OR NOT $(_tasks_start_now_sql me.))
       ORDER BY t.id LIMIT 1;" 2>/dev/null || true
}

# DIVE-3251: two clocks, written by the same COALESCE and cleared by different
# things. `started_at` is the CURRENT claim's clock, which the heartbeat reclaim
# ladder is allowed to NULL so the age and the per-task nudge counter restart.
# `first_started_at` is the durable record that work ever started, and NOTHING in
# the nudge path may touch it. Seeded from started_at as well as now(), so a row
# already in flight when this ships records its real start rather than the moment
# of its next re-claim. See src/lib/tasks_db.sh for the full rationale.
# DIVE-4253: from `todo` a start is a NEW attempt, so it gets a fresh clock; only an
# already-in_progress row keeps its started_at (the DIVE-2244 idempotence: an agent
# that runs `task start` after the dispatcher claimed for it must not re-clock).
# The CASE reads the row's PRE-update status, which is what SQLite's SET does.
# Pre-fix this COALESCEd unconditionally, so a row coming back from a gate kept
# an hours-old started_at and the reaper took it on its next tick.
cmd_task_start()  { _task_status_cmd in_progress ", started_at=CASE WHEN status='in_progress' THEN COALESCE(started_at, datetime('now')) ELSE datetime('now') END, first_started_at=COALESCE(first_started_at, started_at, datetime('now'))" start "$@"; }
# DIVE-2477: COALESCE, not a bare stamp — FIRST close wins. These wrote
# done_at=datetime('now') unconditionally, so any second close silently moved the
# original close timestamp forward: measured on a fixture, a row closed at T then
# a BARE `task done` (no --result, the one shape DIVE-2464's result guard
# correctly stays silent on) had done_at rewritten to 'now'. That matters because
# DIVE-2464's own refusal quotes done_at as the evidence of who closed when
# ("is ALREADY done (closed <done_at>; ...)") — a bare re-close in between made
# the refusal cite a time that was not the close it was protecting.
# `task start` next to them has always COALESCEd started_at; this is that rule
# applied to the close clock. Correct only because the one verb that REOPENS a
# closed row (`task reject`) now clears done_at — otherwise this would preserve a
# stale value as the real close time. tests/task_close_preserves_done_at_unit.sh
# grades both directions.
cmd_task_done()   { _task_status_cmd done ", done_at=COALESCE(done_at, datetime('now'))" done "$@"; }
cmd_task_cancel() { _task_status_cmd cancelled ", done_at=COALESCE(done_at, datetime('now'))" cancel "$@"; }

# Print one deterministic nonterminal blocker as IDENT|STATUS, or nothing.
# Shared by status-changing entry points that must preserve the blocked-edge
# invariant. Terminal blockers deliberately do not count: a stale blocked row
# whose dependencies are all done/cancelled must remain actionable (DIVE-2317).
_task_live_blocker() {
  local id="$1"
  db "SELECT b.ident || '|' || b.status
      FROM task_deps d
      JOIN tasks b ON b.id=d.blocked_by
      WHERE d.task_id=${id}
        AND b.status NOT IN ('done','cancelled')
      ORDER BY b.id
      LIMIT 1;"
}

# DIVE-1830: `task deliver` — the maker records the PR that delivers this task,
# then hands off to the verifier for review. This is the OPT-IN half of the
# merge-gate: once a task carries a delivery_ref, its `task done` will not close
# until that PR is MERGED to main (see the gate in _task_status_cmd). Delivery
# reuses the DIVE-477 in-review handoff — it does NOT invent a new status. When
# there is no distinct verifier, the delivery is still recorded but the task
# stays in_progress: a verifier must close it after the merge (done ≠ delivered).
# _task_terminal_for_verifier <id> — DIVE-3098. TRUE (exit 0) when the row is
# TERMINAL FOR THE VERIFIER and still NON-TERMINAL FOR THE ROW:
#
#   a verifier grade recorded by `task verify --no-done` (graded_at stamped,
#   graded_by != maker_agent)  AND  delivery_ref bound.
#
# Such a row SATISFIES the goal Stop hook and is EXEMPT from the rot-nudger — the
# verifier has discharged their role and the remaining work is a MERGE, owed by the
# maker or the ship approver. `status` stays open; the row closes only on merge, so
# `done` keeps meaning merged-to-main (DIVE-1835) and nobody gains a terminal-looking
# verb short of it. That anti-goal is why this is a PREDICATE and not a status value.
#
# Both halves are load-bearing and the negative arms prove it: a grade with no
# delivery_ref is a verdict nobody can check, and a delivery_ref with no grade is the
# ungraded case the nudger exists for. Neither alone qualifies.
_task_terminal_for_verifier() {
  local id="$1"
  [[ "$id" =~ ^[0-9]+$ ]] || return 1
  local hit
  hit=$(db "SELECT 1 FROM tasks WHERE id=${id} AND ${_TASKS_TFV_SQL};" 2>/dev/null) || return 1
  [[ "$hit" == "1" ]]
}

# _task_merge_owner <id> — who owes the merge on a graded-and-waiting row. The maker
# built it and the verifier has finished; naming the verifier here would point at the
# one person with nothing left to do. Falls back to the assignee.
_task_merge_owner() {
  local id="$1" who
  who=$(db "SELECT COALESCE(NULLIF(maker_agent,''), COALESCE(assignee,'?')) FROM tasks WHERE id=${id};" 2>/dev/null)
  printf '%s' "${who:-?}"
}

# DIVE-9175: _task_stored_check_at_close <id> <ident> <actor>
#
# The verifier's `task done` on a delivered row that stores a verify_command must
# see that command green before the row closes. Two ways to be green:
#   1. the row's LATEST verify record is a PASS of this exact command that carries
#      a `graded-sha:` stamp. Only on a row bound to a pull request: the stamp is
#      issued only when the tree matched the PR head (_verify_grade_line), and the
#      DIVE-1830 merge gate further down refuses a graded sha that is not the
#      merged one, so a stale PASS cannot close a re-delivered head.
#   2. otherwise, run it now, in the caller's working tree (the same contract as
#      `task verify`). Red is refused with the output; nothing is written.
# A row with no stored command is untouched.
_task_stored_check_at_close() {  # <id> <ident> <actor>
  local id="$1" ident="$2" actor="${3:-}" cmd dref res
  cmd=$(db "SELECT COALESCE(verify_command,'') FROM tasks WHERE id=${id};" 2>/dev/null || printf '')
  [[ -n "${cmd//[[:space:]]/}" ]] || return 0
  dref=$(db "SELECT COALESCE(delivery_ref,'') FROM tasks WHERE id=${id};" 2>/dev/null || printf '')
  if [[ -n "$dref" ]]; then
    res=$(db "SELECT COALESCE(result,'') FROM tasks WHERE id=${id};" 2>/dev/null || printf '')
    if _task_result_stamped_pass "$res" "$cmd"; then
      declare -F _task_store_audit_log >/dev/null 2>&1 \
        && _task_store_audit_log "task.stored-check-at-close" ok 0 -- "$ident" "actor=${actor} recorded-pass ref=${dref}"
      return 0
    fi
  fi
  # DIVE-11748: a check this host must not run is answered by CI at the delivered
  # commit. Red or unfinished holds the close; unread is said out loud and left to
  # the grader closing the row. None of them is recorded as a pass of the check.
  if _heavy_local_refusal "$cmd"; then
    local ci; ci=$(_heavy_ci_state "$id")
    case "$ci" in
      red:*|pending:*)
        policy_refuse "$E_CONFLICT" done-heavy-check-ci-not-green DIVE-11748 "$ident" \
          "$ident stores a check that does not run on this host, CI runs it (${_HEAVY_WHY}), and CI at the delivered commit is ${ci}. Close again when it is green, or send the row back: 5dive task reject $ident --feedback=\"FINDING/FIX/VERIFY\". Command: ${cmd}" ;;
      green) warn "$ident: the stored check was NOT run on this host, CI runs it (${_HEAVY_WHY}); CI is green at the delivered commit (DIVE-11748)." ;;
      *) warn "$ident: the stored check was NOT run on this host, CI runs it (${_HEAVY_WHY}), and CI could not be read here (${ci}). It counts as no evidence: this close rests on '${actor}' having read CI (DIVE-11748)." ;;
    esac
    declare -F _task_store_audit_log >/dev/null 2>&1 \
      && _task_store_audit_log "task.stored-check-at-close" skipped 0 -- "$ident" "actor=${actor}" "not-run=heavy-on-host" "ci=${ci}"
    return 0
  fi
  local out rc t="${FIVE_DONE_CHECK_TIMEOUT:-900}"
  [[ "$t" =~ ^[1-9][0-9]*$ ]] || t=900
  # DIVE-11187: whose rights it runs with. The closer's own words of the exact
  # command (--check-cmd=) make it the closer's command.
  local -a runner=(_own_rights_run)
  if [[ "${_TASK_CHECK_CMD_GIVEN:-}" == "$cmd" ]]; then
    _own_rights_need "--check-cmd"
  else
    _task_stored_check_or_refuse runner "$id" "$ident" "$cmd" \
      "The row stays open until it passes. Read it, and if it is safe to run as you, close again with it: 5dive task done $ident --check-cmd=\"<that command>\". If it is not, send the row back: 5dive task reject $ident --feedback=\"FINDING/FIX/VERIFY\"."
  fi
  if out=$("${runner[@]}" timeout "$t" bash -c "$cmd" 2>&1); then rc=0; else rc=$?; fi
  if (( rc == 0 )); then
    printf '%s: stored check passed at close (exit 0): %s (DIVE-9175)\n' "$ident" "$cmd" >&2
    declare -F _task_store_audit_log >/dev/null 2>&1 \
      && _task_store_audit_log "task.stored-check-at-close" ok 0 -- "$ident" "actor=${actor} ran rc=0"
    return 0
  fi
  (( rc == 124 )) && out+=$'\n'"[timed out after ${t}s]"
  local tail_out; tail_out=$(printf '%s\n' "$out" | tail -n 25)
  policy_refuse "$E_CONFLICT" done-over-red-stored-check DIVE-9175 "$ident" \
    "$ident stores a check, and it FAILED (exit ${rc}) in $(pwd), so the close is refused: this row's reviewer closes it only on a green check (DIVE-9175). Command: ${cmd}"$'\n'"--- output tail ---"$'\n'"${tail_out}"$'\n'"Exits: run it from the tree it grades (the PR checkout) and close again; send it back with '5dive task reject $ident --feedback=\"FINDING/FIX/VERIFY\"'; or record the run with '5dive task verify $ident --no-done'."
}

# DIVE-11187: _task_stored_check_runner <id> — whose rights a STORED check runs
# with. The check is its author's code, so it never gets rights its author does
# not have. Sets _TASK_CHECK_RUNNER (an argv prefix) or _TASK_CHECK_REFUSE (why
# it may not run by itself; the caller names the way on).
#   the author is the caller, an admin seat, or not a seat at all (root, the
#     owner's own login)       -> run as the caller: the author could already
#   anyone else, caller is root -> run as the author's own user
#   anyone else                 -> refused: the caller reads it and passes it
# DIVE-12083: "the caller" of a root 5dive is the account that called sudo. Root
# with nobody behind it (a timer, the dashboard) runs an admin seat's check as
# that seat and the owner's as the box's admin account, never as root.
# The author is the MEASURED seat, never the --from claim.
_TASK_CHECK_RUNNER=(); _TASK_CHECK_REFUSE=""
_task_stored_check_runner() {  # <id>
  local author me user own=0
  _TASK_CHECK_RUNNER=(_own_rights_run); _TASK_CHECK_REFUSE=""
  author=$(db "SELECT COALESCE(verify_command_by, derived_actor, '?') FROM tasks WHERE id=${1};" 2>/dev/null) || author="?"
  [[ -n "$author" ]] || author="?"
  me=$(task_actor "")
  [[ "$author" == "$me" ]] && ! _gate_is_root && return 0
  if [[ "$author" == cli ]]; then own=1
  else case "$(agent_tier "$author")" in admin|beyond-admin) own=1 ;; esac; fi
  if (( own )); then
    if ! _gate_is_root || _sudo_caller >/dev/null; then return 0; fi
    [[ "$author" != cli ]] || author=claude
  fi
  if _gate_is_root && user=$(_loop_seat_user "$author") && [[ "$user" != root ]]; then
    _TASK_CHECK_RUNNER=(_task_run_as_seat "$user"); return 0
  fi
  if (( own )); then _TASK_CHECK_REFUSE="this box has no '${author}' account to run it as"
  elif [[ "$author" == "?" ]]; then _TASK_CHECK_REFUSE="who wrote it is not on record"
  else _TASK_CHECK_REFUSE="'${author}' wrote it, not you"; fi
}

# _task_stored_check_or_refuse <array name> <id> <ident> <cmd> <way on>: put the
# runner for the row's stored check in the caller's array, or refuse. The one
# place that refuses. Callers in other modules use this and never read the two
# globals above: a global read across modules makes build.sh load this whole
# file for every verb that loads the reader (`heartbeat ls`).
_task_stored_check_or_refuse() {
  local -n _scr_out="$1"
  _task_stored_check_runner "$2"
  [[ -z "$_TASK_CHECK_REFUSE" ]] \
    || policy_refuse "$E_CONFLICT" stored-check-author DIVE-11187 "$3" \
         "$3 stores a check, and ${_TASK_CHECK_REFUSE}, so it was NOT run. $5 The command: $4"
  # shellcheck disable=SC2034  # a nameref: this fills the caller's array
  _scr_out=("${_TASK_CHECK_RUNNER[@]}")
}

# _task_run_as_seat <unix user> <argv...>: as root, run argv as that user in the
# current directory, with none of root's environment.
_task_run_as_seat() {
  _own_rights_as "$@"
}

# _task_result_stamped_pass <result> <cmd> — 0 when the LAST verify record in the
# row's result is a PASS of exactly <cmd> AND that record carries a graded-sha.
# Any later FAIL, a PASS of a different command, or no stamp reads as "not green".
_task_result_stamped_pass() {  # <result> <cmd>
  local res="$1" cmd="$2" pass='✅ verify PASS (exit 0): ' failm='❌ verify FAIL (exit ' after
  declare -F _gate_graded_sha >/dev/null 2>&1 || return 1
  after="${res##*"$pass"}"
  [[ "$after" != "$res" ]] || return 1
  [[ "${after#*"$failm"}" == "$after" ]] || return 1
  [[ "$after" == "$cmd" || "$after" == "$cmd"$'\n'* ]] || return 1
  [[ -n "$(_gate_graded_sha "${after#"$cmd"}" 2>/dev/null)" ]]
}
