# -------- 5dive task — crud --------
#
# Split out of src/cmd_task.sh (DIVE-3278): the CRUD verbs: add, ls, show, gate-history, assign, verifier.
#
# Concatenated into the single-file bundle by build.sh, and sourced by
# src/cmd_task.sh when the split tree is used (tests source src/cmd_task.sh).
# Function definitions only — never execute this file directly.
cmd_task_add() {
  # DIVE-3077: a run that has declared itself a test may not write to the PROD
  # board. Refuse BEFORE tasks_db_init so a refused call touches nothing.
  _task_board_write_allowed || fail "$E_PERMISSION" \
    "refusing to write to the production task board from a test run (FIVEDIVE_HARNESS/FIVEDIVE_TEST/FIVEDIVE_E2E/COUNCIL_MOCK/FIVEDIVE_NO_HUMAN_SEND is set and TASKS_DB resolves to $(_task_real_prod_tasks_db)). Point TASKS_DB/STATE_DIR at a throwaway store."
  tasks_db_init
  local body="" priority="medium" assignee="" parent="" from="" recurring="" fresh="" project="dive"
  local on_overlap="" overlap_bound=""   # DIVE-2272: per-template overlap policy
  local via_assistant=0 assistant_label=""   # DIVE-11714: filed by the owner's AI assistant
  local sched_tz=""   # DIVE-5913: the zone a template's cron is read in
  local accept="" verify_cmd="" max_iters="" verifier="" task_budget="" no_verify="" branch=""
  local force_verify=""   # DIVE-4251: bare --verify, the row's demand for a grade
  local held_by="" park_reason="" park_wake=""   # DIVE-5729: born held
  local model_pin=""   # DIVE-9565: --model=<sonnet|opus|fable>, the Auto pin
  # DIVE-4324: the one filing-time review field, and whether a SEAT was pinned
  # by hand (`--verifier=`) rather than derived by the DIVE-969 default.
  local review_flag="" verifier_pinned=0
  # DIVE-4623: the negative control for a command-graded row, and the audited
  # escape from it. Two variables rather than one sentinel so "the filer passed
  # nothing" and "the filer waived it, here is why" are never the same state.
  local mutant_cmd="" mutant_waiver=""
  # DIVE-4324 iteration 3: the NEW spelling's demand, kept deliberately distinct
  # from `force_verify`. It clears the code's own title/priority auto-skips (so
  # `--review=temp` on a chore row is not a silent no-op) but it does NOT reach
  # `_vp_override`, so the BOX POLICY still caps it — which is what this row's
  # ASK and VERIFY both require ("Box policy still caps it (never wins)").
  # `--verify` keeps its DIVE-4251 meaning and still outranks a `never` box; that
  # is an existing, separately-tested control and this row does not touch it.
  local review_demand="" _rm_asked=""
  local customer_facing="" already_blocked="" materialized=""
  local tell_me=""   # DIVE-5852: wake the filing seat once when this row closes
  # DIVE-2627: which flag supplied each prose value (see _read_prose_file).
  local body_src="" accept_src=""
  local -a words=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --body=*)      _prose_flag_dupe --body "$body_src"; body="${1#*=}"; body_src="--body" ;;
      # DIVE-2627: the body read VERBATIM from a file. A task body is the
      # permanent spec a verifier grades against, so a backtick the caller's
      # shell ate is a silently wrong record nobody can detect afterwards.
      --body-file=*) _prose_flag_dupe --body-file "$body_src"
                     _read_prose_file --body-file "${1#*=}"
                     body="$_PROSE_FILE_VALUE"; body_src="--body-file" ;;
      --priority=*)  priority="${1#*=}" ;;
      --assignee=*)  assignee="${1#*=}" ;;
      --parent=*)    parent="${1#*=}" ;;
      --project=*)   project="${1#*=}" ;;
      --from=*)      from="${1#*=}" ;;
      --assistant=*) via_assistant=1; assistant_label="${1#*=}" ;;   # DIVE-11714
      --recurring=*) recurring="${1#*=}" ;;
      --schedule=*)  recurring="${1#*=}" ;;
      --tz=*)        sched_tz="${1#*=}" ;;
      # DIVE-2272 (decision DIVE-2270): the per-template overlap policy.
      --on-overlap=*)    on_overlap="${1#*=}" ;;
      --overlap-bound=*) overlap_bound="${1#*=}" ;;
      --fresh)       fresh="1" ;;
      --no-fresh)    fresh="0" ;;
      # DIVE-476: loop-spec — declarative verify loop persisted on the row so the
      # (c) verify-runner reads its inputs off the task instead of re-passing them.
      --accept=*)    _prose_flag_dupe --accept "$accept_src"; accept="${1#*=}"; accept_src="--accept" ;;
      # DIVE-2627: acceptance criteria read VERBATIM from a file. This is the
      # single highest-value member of the class after --ask: it is literally the
      # text the VERIFIER grades the work against.
      --accept-file=*) _prose_flag_dupe --accept-file "$accept_src"
                       _read_prose_file --accept-file "${1#*=}"
                       accept="$_PROSE_FILE_VALUE"; accept_src="--accept-file" ;;
      --verify=*)    verify_cmd="${1#*=}" ;;
      --max-iters=*) max_iters="${1#*=}" ;;
      --verifier=*)  verifier="${1#*=}"; verifier_pinned=1 ;;
      # DIVE-4324: ONE question, asked at filing: who grades this row?
      #   --review=none | check | temp | <seat>
      # It is an ALIAS over the four flags that already reached those states,
      # never a fifth mechanism — see the resolution block below the parser.
      --review=*)    review_flag="${1#*=}" ;;
      # DIVE-4623: THE COMMAND THAT MUST BREAK THE CHECK. A grade command with no
      # proven failure mode is not evidence — `--verify=true` passes on every
      # tree there will ever be — so a row graded by a command names the mutant
      # that takes it red, and the delivery runs both arms from a clean checkout
      # at the delivered sha.
      --mutant=*)    mutant_cmd="${1#*=}" ;;
      # The audited escape, and it takes a REASON rather than being a bare flag:
      # a check that genuinely cannot be inverted (an environment probe, a
      # reachability test against a live box) is a real category, and an
      # unexplained escape is indistinguishable from a forgotten flag.
      --no-mutant=*) mutant_waiver="${1#*=}" ;;
      # DIVE-969: explicit opt-out of the verifier-by-default posture. A plain
      # `task done` closes the resulting task directly (no maker→grader handoff).
      --no-verify)   no_verify="1" ;;
      # DIVE-4251: the OTHER direction. `--verify=<cmd>` above is the loop's
      # acceptance COMMAND and is unrelated; a BARE `--verify` is the row-level
      # demand for a grader, which is what makes a `verify=never` box a default
      # rather than a ceiling. Bare `--verify` used to hit the unknown-flag arm,
      # so nothing is being re-spelled here.
      --verify)      force_verify="1" ;;
      # DIVE-2681 (the filing cap): the two declared escapes from the internal
      # classifier. --customer says the scan was WRONG (this is a customer
      # surface); --already-blocked=<what> says the scan was RIGHT and this is
      # the stated exception — it already blocked shipped work. The reason is
      # mandatory on the exception and is written into the body, because an
      # exception nobody can audit later is not an exception, it is an opt-out.
      --customer)          customer_facing="1" ;;
      # DIVE-2794 arm two: set by the internal writers that turn one approved
      # decision into N rows. Exempts the WIP cap only — never the DIVE-2681
      # filing cap, which is about what a title IS, not how many there are.
      --materialized)      materialized="1" ;;
      --already-blocked=*) already_blocked="${1#*=}" ;;
      # DIVE-5852: the filer promised its owner a ping. OPT-IN ONLY (lodar
      # 2026-10-08: "only goes when they promised"), never defaulted on.
      --tell-me)     tell_me="1" ;;
      # DIVE-9565: pin the model an Auto seat runs this row on (rule 2a of the
      # Auto classifier). Inert on a Manual seat. Never haiku: sonnet is the floor.
      --model=*)     model_pin="${1#*=}"
                     case "$model_pin" in sonnet|opus|fable) ;; *)
                       fail "$E_VALIDATION" "invalid --model '$model_pin' (sonnet|opus|fable)" ;; esac ;;
      # DIVE-5729: born HELD, in the same transaction as the insert, so no tick
      # can dispatch (or materialize) the row in the gap a follow-up `task block`
      # or `task park` would leave. --held-by is a dependency edge (released when
      # that row closes, or by `task unblock`); --park is a timed park.
      --held-by=*)   held_by="${1#*=}" ;;
      --park=*)      park_reason="${1#*=}" ;;
      --park-wake=*) park_wake="${1#*=}" ;;
      # DIVE-824: per-run spend cap carried on the row (sibling to verify --timeout).
      # Value is either a bare token count or a "$cost" dollar figure.
      --task-budget=*) task_budget="${1#*=}" ;;
      # DIVE-1697: seed a 'Branch: <name>' line in the body so a delegated-push
      # maker task declares its DIVE-1462 branch binding at creation.
      --branch=*)    branch="${1#*=}" ;;
      --)            shift; words+=("$@"); break ;;
      -*)            fail "$E_USAGE" "unknown flag: $1" ;;
      *)             words+=("$1") ;;
    esac
    shift
  done
  local title="${words[*]:-}"
  [[ -n "$title" ]] || fail "$E_USAGE" "usage: 5dive task add <title...> [flags: 5dive task --help]"
  # DIVE-5729: resolve the hold BEFORE anything is written. A hold behind a row
  # that is already closed would release nothing and never be released by the
  # cascade either, so it is refused rather than stored.
  local held_by_id="" held_by_ident="" park_wake_sql=""
  if [[ -n "$held_by" ]]; then
    resolve_task_id "$held_by"; held_by_id="$RESOLVED_TASK_ID"; held_by_ident="$RESOLVED_TASK_IDENT"
    [[ "$(db "SELECT CASE WHEN status IN ('done','cancelled') THEN 1 ELSE 0 END FROM tasks WHERE id=${held_by_id};")" == "0" ]] \
      || fail "$E_VALIDATION" "--held-by=${held_by_ident} is already closed — a hold behind it would never be released"
  fi
  # DIVE-6807: a one-off reminder is ONE parked row that unparks at its minute:
  # --park-wake=+Nm, or a wall-clock 'YYYY-MM-DD HH:MM' read in --tz (default
  # the box's zone, the same rule --recurring follows). It used to take only
  # +Nh|+Nd, so a 10-minute reminder became a once-a-year cron template.
  local park_wake_ts="" park_wake_tz=""
  if [[ -n "$park_reason" || -n "$park_wake" ]]; then
    [[ -n "$park_reason" && -n "$park_wake" ]] \
      || fail "$E_USAGE" "--park=<why> and --park-wake=<when> go together (a park with no revisit is the block graveyard DIVE-1357 forbids)"
    [[ -z "$held_by" ]] || fail "$E_USAGE" "--park and --held-by are two different holds — pick one"
    [[ -z "$recurring" ]] || fail "$E_USAGE" "--park-wake and --recurring are two different clocks — a one-off reminder is --park-wake alone, a repeating one is --recurring alone"
    if [[ "$park_wake" != +* ]]; then
      if [[ -n "$sched_tz" ]]; then
        _task_tz_valid "$sched_tz" \
          || fail "$E_VALIDATION" "bad --tz '$sched_tz' (an IANA zone this box knows, e.g. Asia/Bangkok, Europe/Berlin or UTC — see 'timedatectl list-timezones')"
        park_wake_tz="$sched_tz"
      else
        park_wake_tz=$(_task_box_tz)
      fi
    elif [[ -n "$sched_tz" ]]; then
      fail "$E_USAGE" "--tz reads a wall-clock --park-wake ('YYYY-MM-DD HH:MM'); '$park_wake' counts from now and has no zone"
    fi
    park_wake_ts=$(_task_wake_resolve "$park_wake" "$park_wake_tz") || park_wake_ts=""
    [[ -n "$park_wake_ts" ]] \
      || fail "$E_VALIDATION" "bad --park-wake '$park_wake' (use +Nm, +Nh, +Nd, or 'YYYY-MM-DD HH:MM' read in --tz)"
    [[ "$(db "SELECT CASE WHEN $(sqlq "$park_wake_ts") > datetime('now') THEN 1 ELSE 0 END;")" == "1" ]] \
      || fail "$E_VALIDATION" "--park-wake '$park_wake'${park_wake_tz:+ (${park_wake_tz})} is ${park_wake_ts} UTC, which is not in the future — check the date and the zone"
    park_wake_sql=$(sqlq "$park_wake_ts")
  fi
  # DIVE-3107: a flag written AFTER the `--` end-of-flags separator is not a flag
  # at all — it is positional title text, and the parser above accepts it in
  # silence. DIVE-3100 was filed with a 628-char title whose text began
  # `--body=MEASURED 2026-08-09...` and an EMPTY body; nobody saw it until the
  # grader read the row days later, by which point delivered title/body are
  # frozen and the row could not be repaired in place. Add-time is the only
  # moment the filer can still act on it, so refuse here rather than store it.
  # Two independent tells, either sufficient:
  #   1. a `--<word>=` token in the title — a flag name that leaked across `--`
  #   2. a title over 200 chars — no legitimate title is that long
  # Skipped for --materialized (the internal writers in cmd_goal/cmd_loop/
  # cmd_objective/cmd_proof/cmd_loop_pack): they build the argv programmatically
  # with every flag already on the correct side of `--`, so the swallow this
  # guards cannot occur there, while their titles are user prose ("Goal: <outcome>")
  # that may legitimately run long — and a refusal mid-batch aborts a whole
  # materialization. Unlike the DIVE-2681 filing cap, which is about what a title
  # MEANS, this one is about how the command line was TYPED.
  if [[ -z "$materialized" ]]; then
    local _w _leaked=""
    for _w in "${words[@]}"; do
      if [[ "$_w" =~ ^--[A-Za-z][A-Za-z0-9-]*= ]]; then _leaked="${_w%%=*}"; break; fi
    done
    if [[ -n "$_leaked" ]]; then
      fail "$E_USAGE" "refusing: the title contains the flag token '${_leaked}=' — it was written AFTER the '--' end-of-flags separator, so it parsed as TITLE TEXT and '${_leaked}' was never applied (this is how DIVE-3100 got a 628-char title and an empty body). Move every flag BEFORE the '--': 5dive task add ${_leaked}=\"...\" -- \"<title>\". Title as parsed (${#title} chars): ${title:0:120}$([[ ${#title} -gt 120 ]] && printf '...')"
    fi
    if (( ${#title} > 200 )); then
      fail "$E_USAGE" "refusing: the title is ${#title} chars (limit 200) — a title that long is almost always body text swallowed past the '--' end-of-flags separator, where flags parse as positional title words instead. Put the prose in --body=/--body-file= BEFORE the '--' and keep the title to one line. Title as parsed: ${title:0:120}..."
    fi
  fi
  # ── DIVE-4324: --review= resolves INTO the existing flags, and stops ────────
  #
  # Deliberately an alias and not a parallel rail. Every one of these four states
  # was already reachable and already has its own tested downstream behaviour
  # (verify_optout, verify_command, the DIVE-969 default, a stored verifier); a
  # second mechanism that meant the same things would be a second thing to keep
  # true. What `--review=` adds is that the choice is made ONCE, by a filer who
  # is told what it costs, instead of four flags nobody compares.
  #
  # EVERY CONTRADICTION IS A REFUSAL, never a silent precedence. A filer who
  # wrote both `--review=none` and `--verify` has two intentions and we cannot
  # know which survived; picking one for them is how a flag becomes a no-op that
  # looks like a control.
  if [[ -n "$review_flag" ]]; then
    local _rm_kind; _rm_kind=$(review_mode_kind "$review_flag") || true
    case "$_rm_kind" in
      none)
        [[ -n "$force_verify" ]] && fail "$E_VALIDATION" "--review=none and --verify contradict each other — one says no grader, the other demands one (DIVE-4324)"
        [[ -n "$verifier" ]]     && fail "$E_VALIDATION" "--review=none and --verifier=$verifier contradict each other — pass one (DIVE-4324)"
        [[ -n "$verify_cmd" ]]   && fail "$E_VALIDATION" "--review=none and --verify=<cmd> contradict each other — a row graded by a command is --review=check (DIVE-4324)"
        no_verify="1"; _rm_asked="none" ;;
      check)
        [[ -n "$verify_cmd" ]] || fail "$E_USAGE" "--review=check needs the command that grades the row: pass --verify=\"<cmd>\" as well (DIVE-4324)"
        [[ -n "$no_verify" ]]  && fail "$E_VALIDATION" "--review=check and --no-verify contradict each other — pass one (DIVE-4324)"
        # DIVE-4623: AND IT NEEDS THE COMMAND THAT BREAKS THAT CHECK. This is the
        # one refusal that makes `check` safe to prefer over a grader session:
        # without it the mode is an unfalsifiable green, and the whole argument
        # for spending no session rests on the command being able to go red.
        [[ -n "$mutant_cmd" || -n "$mutant_waiver" ]] || fail "$E_USAGE" \
          "--review=check needs a NEGATIVE CONTROL: the command that breaks the check. Pass --mutant=\"<cmd>\" — it runs in a clean checkout at the delivered sha, and the check must then FAIL. Typical shapes: 'git apply -R <fix>.patch', 'sed -i s/new_guard/xx/ src/foo.sh', 'git checkout <base> -- src/'. A check nothing can take red grades every tree green (--verify=true is the limit case) and is not evidence. If this row's check genuinely cannot be inverted, say why: --no-mutant=\"<reason>\" (audited, recorded on the row) (DIVE-4623)"
        _rm_asked="check" ;;
      rubric)
        [[ -n "$no_verify" ]] && fail "$E_VALIDATION" "--review=rubric and --no-verify contradict each other — pass one (DIVE-4634)"
        [[ -n "$verifier" ]]  && fail "$E_VALIDATION" "--review=rubric and --verifier=$verifier contradict each other — rubric uses the pool's fixed-question lane; pin a seat instead if you need that reviewer (DIVE-4634)"
        review_demand="1"; _rm_asked="rubric" ;;
      temp)
        [[ -n "$no_verify" ]] && fail "$E_VALIDATION" "--review=temp and --no-verify contradict each other — pass one (DIVE-4324)"
        [[ -n "$verifier" ]]  && fail "$E_VALIDATION" "--review=temp and --verifier=$verifier contradict each other — 'temp' is the pool's fresh session, '$verifier' is a pinned seat (--review=$verifier) (DIVE-4324)"
        # A DEMAND AGAINST THE CODE'S OWN DEFAULTS, NOT AGAINST THE BOX. It
        # clears the DIVE-969/2681 title/priority auto-skips — otherwise
        # `--review=temp` on a chore row is a control that silently does
        # nothing — but it deliberately does NOT set `force_verify`, because
        # `temp` BOOKS A POOL SESSION and `verify=never` is the box's statement
        # about exactly that spend. This is the iteration-2 correction: the
        # previous shape let any filer defeat a spend control by typing
        # `--review=temp`, while three places on this row said `never` wins.
        review_demand="1"; _rm_asked="temp" ;;
      seat)
        local _rm_seat="${review_flag#seat:}"
        [[ -n "$no_verify" ]] && fail "$E_VALIDATION" "--review=$review_flag and --no-verify contradict each other — pass one (DIVE-4324)"
        [[ -n "$verifier" && "$verifier" != "$_rm_seat" ]] \
          && fail "$E_VALIDATION" "--review=$review_flag and --verifier=$verifier name two different reviewers — pass one (DIVE-4324)"
        # EXACTLY what `--verifier=<agent>` already does, and nothing more. The
        # extra `force_verify` this branch used to set was the fifth mechanism
        # the design claims not to have: it made `--review=quinn` and
        # `--verifier=quinn` land on two different rows under a `never` box.
        # A standing reviewer costs a session too, so the cap applies to it.
        verifier="$_rm_seat"; verifier_pinned=1; _rm_asked="seat:${_rm_seat}" ;;
      *)
        fail "$E_VALIDATION" "bad --review value '$review_flag' — one of: none | check | rubric | temp | <seat> (DIVE-4324/DIVE-4634)" ;;
    esac
  fi
  # DIVE-4623: the negative control, validated where the review mode was.
  [[ -n "$mutant_cmd" && -n "$mutant_waiver" ]] \
    && fail "$E_VALIDATION" "--mutant=<cmd> and --no-mutant=<reason> contradict each other — one names the command that breaks the check, the other says none can. Pass one (DIVE-4623)"
  # A control with nothing to control is a flag that reads as a rail and is not
  # one: it would sit in the column, show on the board, and never run.
  [[ -n "$mutant_cmd" && -z "$verify_cmd" ]] \
    && fail "$E_USAGE" "--mutant=<cmd> is the negative control for a COMMAND-GRADED row, and this row names no command to grade it with. Pass --verify=\"<the check>\" too, or drop --mutant (DIVE-4623)"
  [[ -n "$mutant_waiver" && -z "$verify_cmd" ]] \
    && fail "$E_USAGE" "--no-mutant=<reason> waives the negative control for a COMMAND-GRADED row, and this row names no command to grade it with. Pass --verify=\"<the check>\" too, or drop --no-mutant (DIVE-4623)"
  [[ -n "$mutant_waiver" && -z "${mutant_waiver//[[:space:]]/}" ]] \
    && fail "$E_VALIDATION" "--no-mutant was given an EMPTY reason. An unexplained escape and a forgotten flag are the same state in the column, which is what the reason exists to keep apart (DIVE-4623)"
  valid_task_priority "$priority" || fail "$E_VALIDATION" "bad priority '$priority' (low|medium|high|urgent)"
  # DIVE-476: --max-iters is the maker→verifier loop cap; must be a positive int.
  [[ -z "$max_iters" || "$max_iters" =~ ^[1-9][0-9]*$ ]] \
    || fail "$E_VALIDATION" "--max-iters must be a positive integer"
  # DIVE-824: --task-budget is EITHER a bare token count ("50000") OR a dollar
  # cost ("$1.50" / "$2"). Reject anything else so a malformed cap can't silently
  # store as a no-op. Stored verbatim; the loop runner interprets the form.
  # DIVE-2794 adds a fourth accepted value: the literal `none`, which is the
  # ONLY exemption from the now-enforced 5M default. It is spelled rather than
  # implied on purpose — see _hb_task_budget_sweep's header for why --customer
  # and priority were both rejected as implicit carve-outs.
  [[ -z "$task_budget" || "$task_budget" =~ ^[1-9][0-9]*$ || "$task_budget" =~ ^\$[0-9]+(\.[0-9]+)?$ || "$task_budget" == "none" ]] \
    || fail "$E_VALIDATION" "--task-budget must be a token count (e.g. 50000), a dollar cost (e.g. \$1.50), or 'none'. A bare token count is ENFORCED again since DIVE-4430 — the heartbeat parks the row past it, on the row's own dispatch-verified figure; 'none' exempts it, and the \$cost form is still advisory (it belongs to the per-agent cost guard)"
  # DIVE-1697: --branch seeds the delegated-push 'Branch: <name>' binding into the
  # body up front (same line set-branch writes/upserts later).
  if [[ -n "$branch" ]]; then
    [[ "$branch" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] \
      || fail "$E_VALIDATION" "invalid --branch '$branch' (letters/digits/._/- only, no whitespace)"
    body=$(_task_upsert_branch_line "$body" "$branch")
  fi
  # --recurring=<cron> makes this a TEMPLATE (kind='recurring'), not a worked
  # task — the step-2 materializer clones it into a standard todo on schedule.
  # A template + an explicit --parent is nonsensical (instances are top-level),
  # so reject the combo rather than store a confusing row.
  local kind="standard" schedule_sql="NULL" sched_tz_sql="NULL"
  if [[ -n "$recurring" ]]; then
    valid_cron_expr "$recurring" || fail "$E_VALIDATION" "bad --recurring '$recurring' (need a 5-field cron expr, e.g. \"0 2 * * *\")"
    [[ -z "$parent" ]] || fail "$E_VALIDATION" "--recurring can't be combined with --parent (a template has no parent)"
    kind="recurring"; schedule_sql=$(sqlq "$recurring")
    # DIVE-5913: the schedule is read in the box's zone (the one `date` prints),
    # stamped on the row now so a later zone change does not move this template.
    if [[ -n "$sched_tz" ]]; then
      _task_tz_valid "$sched_tz" \
        || fail "$E_VALIDATION" "bad --tz '$sched_tz' (an IANA zone this box knows, e.g. Asia/Bangkok, Europe/Berlin or UTC — see 'timedatectl list-timezones')"
    else
      sched_tz=$(_task_box_tz)
    fi
    sched_tz_sql=$(sqlq "$sched_tz")
  elif [[ -n "$sched_tz" && -z "$park_wake_tz" ]]; then
    fail "$E_VALIDATION" "--tz only applies to a recurring TEMPLATE (add --recurring=<cron>) or a wall-clock --park-wake ('YYYY-MM-DD HH:MM'); this task has no time to read in a zone"
  fi
  # ── DIVE-4430: the maker<->verifier loop is BOUNDED BY DEFAULT ──────────────
  #
  # `max_iterations` has existed since DIVE-476 and defaulted to NULL, i.e.
  # unbounded. The escalation it feeds already exists and is already right
  # (src/task/delivery.sh: at the cap, stop bouncing and park the row on a
  # human) -- it was simply unreachable on a row nobody thought to pass the flag
  # to, which is nearly every row. Two rows in the week of 2026-09-13 ran three
  # iterations at ~100-300M metered each.
  #
  # WHY 2, AND WHY THE THIRD ROUND IS THE ONE TO SPEND ON A HUMAN. An iteration
  # is not a cheap retry: every maker<->verifier round is a COLD RELOAD of a PR
  # the maker had closed out, so it is the most expensive shape the loop has.
  # DIVE-4144 measured the failure it produces -- on DIVE-4113 iteration 2
  # changed nothing, and what closed the row in iteration 3 was already sitting
  # in the ITERATION-1 reject. A loop that has bounced twice is not converging;
  # it is re-deriving, and a person reading the two rejects is cheaper than a
  # third cold reload.
  #
  # TEMPLATES ARE UNCHANGED, deliberately. A recurring template is not a row
  # that runs, it is a row that clones; capping the template caps nothing and
  # would only put a number on a record that never enters a verify loop. Its
  # INSTANCES are `kind='standard'` and inherit the default here like anything
  # else. A row filed WITH --max-iters keeps exactly what was typed, including a
  # value larger than the default -- this is a default, not a ceiling.
  if [[ -z "$max_iters" && "$kind" == "standard" ]]; then
    max_iters="${FIVE_TASK_MAX_ITERS_DEFAULT:-2}"
    # An operator can disable the default fleet-wide, but not by MISTYPING it:
    # a malformed override falls back to 2 rather than to unbounded, because the
    # unbounded reading is the state this exists to end.
    [[ "$max_iters" =~ ^[1-9][0-9]*$ ]] || max_iters=2
  fi
  # DIVE-2272: the overlap policy is a property of a TEMPLATE. Refuse it on a
  # standard row rather than storing a column nothing will ever read — a flag
  # that is silently inert is the same defect class as a guard that swallows its
  # own failure, one layer up.
  local on_overlap_sql="NULL" overlap_bound_sql="NULL"
  if [[ -n "$on_overlap" || -n "$overlap_bound" ]]; then
    [[ "$kind" == "recurring" ]] \
      || fail "$E_VALIDATION" "--on-overlap/--overlap-bound only apply to a recurring TEMPLATE (add --recurring=<cron>); on a one-off task there is no next slot to skip or spawn"
  fi
  if [[ -n "$on_overlap" ]]; then
    [[ "$on_overlap" == "skip" || "$on_overlap" == "spawn" ]] \
      || fail "$E_VALIDATION" "bad --on-overlap '$on_overlap' (skip|spawn). skip = an open instance suppresses the next slot (the default, today's behaviour); spawn = fire anyway up to --overlap-bound open instances, then skip and record the suppression"
    on_overlap_sql=$(sqlq "$on_overlap")
  fi
  if [[ -n "$overlap_bound" ]]; then
    [[ "$overlap_bound" =~ ^[1-9][0-9]*$ ]] \
      || fail "$E_VALIDATION" "bad --overlap-bound '$overlap_bound' (positive integer)"
    [[ "$on_overlap" == "spawn" ]] \
      || fail "$E_VALIDATION" "--overlap-bound only means anything with --on-overlap=spawn (under skip the first open instance already suppresses, so there is no bound to reach)"
    overlap_bound_sql="$overlap_bound"
  fi
  # DIVE-484: resolve the target project (default 'dive'). Accept the key
  # case-insensitively; the row must exist (create one with `5dive project add`).
  project="${project,,}"
  local proj_lead
  proj_lead=$(db "SELECT COALESCE(lead_agent,'') FROM projects WHERE key=$(sqlq "$project") AND status='active';")
  if [[ -z "$proj_lead" ]]; then
    grep -q 1 < <(db "SELECT 1 FROM projects WHERE key=$(sqlq "$project") AND status='active';") \
      || fail "$E_NOT_FOUND" "no active project '$project' (see: 5dive project ls; create: 5dive project add)"
  fi
  local parent_sql="NULL"
  if [[ -n "$parent" ]]; then
    # DIVE-3275: the SAME guard `task set-parent` carries, on the surface that
    # actually misfired. `--parent=2895` filed DIVE-3273 under DIVE-2708 with no
    # error at all — a valid global row id naming a row from another month —
    # because the id and ident number spaces have diverged and this line took the
    # number on faith. The remedy shipped at the time was a written rule ("always
    # --parent=DIVE-####"); a rule is not a guard, and the wrong-row edge is
    # invisible by construction, since it renders on a row nobody is looking at.
    # See _task_resolve_ref_strict (src/lib/tasks_db.sh) for the measurement.
    _task_resolve_ref_strict "$parent" "--parent"; parent_sql="$RESOLVED_TASK_ID"
  fi
  # DIVE-2449: an explicit --parent is the graph edge, so it suppresses this
  # advisory regardless of prose. Without one, measure the narrow numbered
  # follow-up title before inserting the row; the warning itself is emitted only
  # after the new ident exists, and JSON carries the same receipt.
  local followup_warn_ident="" followup_warn_kind="" followup_warn_number="" followup_warn_matches=""
  if [[ "$kind" == "standard" && -z "$parent" ]]; then
    _task_unparented_followup_advisory "$title"
    followup_warn_ident="$_TASK_FOLLOWUP_WARN_IDENT"
    followup_warn_kind="$_TASK_FOLLOWUP_WARN_KIND"
    followup_warn_number="$_TASK_FOLLOWUP_WARN_NUMBER"
    followup_warn_matches="$_TASK_FOLLOWUP_WARN_MATCHES"
  fi
  # DIVE-980: an explicit --assignee may be a literal agent name OR an org-chart
  # TOKEN (role:<r> / charter:<kw> / @name). Route tokens through the org chart;
  # a literal name is trusted verbatim (explicit --assignee always wins). A token
  # with no UNIQUE holder is a hard, EXPLAINABLE error — never a silent misroute.
  local role_pick_note=""
  if [[ -n "$assignee" ]]; then
    case "$assignee" in
      role:*|charter:*|@*)
        local _resolved _token="$assignee"; _resolved=$(_org_resolve_assignee "$assignee")
        # DIVE-3366: a role with TWO holders is not an unanswerable question — it
        # is the one the board most needs answered, and answering it with a
        # refusal is what sends every row to the seat the filer remembers. Runs
        # ONLY on the empty (previously fatal) path, so a token that already
        # resolved is untouched. The verifier seat is excluded from the
        # candidates, which is how a loop row gets a build lane that is not its
        # own grader instead of the refusal below.
        if [[ -z "$_resolved" && "$_token" == role:* ]] \
           && _task_role_least_loaded "${_token#role:}" "$verifier"; then
          _resolved="$_TASK_ROLE_PICK"
          # Recorded on the row, not only warned at the prompt: the counts that
          # made this choice have moved by the time anyone audits it.
          role_pick_note="ROUTED BY LOAD (DIVE-3366): --assignee=${_token} -> ${_resolved}${verifier:+ (verifier '${verifier}' excluded from the candidates)}. Open-row counts at filing: ${_TASK_ROLE_PICK_BASIS}."
          warn "$role_pick_note"
        fi
        [[ -n "$_resolved" ]] || fail "$E_NOT_FOUND" "--assignee='$assignee' has no unique holder in the org chart — name an agent, or fix the role: 5dive org set"
        assignee="$_resolved"
        ;;
    esac
  fi
  # DIVE-3344: and now that the token is resolved, the name has to NAME SOMETHING.
  # "a literal name is trusted verbatim" above was the whole defect: the picker
  # dispatches on this column, so a typo'd lane is a row that is never picked and
  # never says why. Checked on the EXPLICIT input only — the DIVE-333 default
  # below is derived from the project lead / org coordinator, and refusing an add
  # because the CHART is stale would punish the filer for someone else's data.
  # `task orphans` is what surfaces that case. See _task_require_lane (routing.sh)
  # for why `cli` is refused here and accepted two lines down.
  # DIVE-10059: `--assignee=assistant` hands the row to the owner's own AI
  # assistant (ChatGPT/Dot). It resolves to the registered name, is refused in
  # plain words when none is connected (_task_require_lane), and gets no grader:
  # the assistant answers by closing the row (`task done --from=connector`).
  local to_assistant=0
  if [[ -n "$assignee" ]]; then
    assignee=$(_task_assistant_resolve "$assignee")
    # Only the REGISTERED name is the assistant. The bare keyword survives
    # resolution in two cases: nothing is registered (refuse in plain words),
    # or a real seat is named `assistant` (an ordinary agent row, untouched).
    if [[ "$assignee" == "assistant" ]] && ! _task_is_assistant "$assignee" && ! _task_roster_has assistant; then
      _task_require_lane "$assignee" "--assignee"
    fi
    if _task_is_assistant "$assignee"; then
      _task_require_lane "$assignee" "--assignee"
      [[ "$kind" == "standard" ]] || fail "$E_VALIDATION" "the owner's AI assistant answers one question at a time; give a recurring job to an agent"
      [[ -z "${verifier}${accept}${verify_cmd}${force_verify}${review_demand}" ]] \
        || fail "$E_VALIDATION" "the owner's AI assistant answers without a grader; drop --verifier/--verify/--review/--accept/--verify-cmd from this task"
      no_verify="1"; to_assistant=1
    fi
  fi
  _task_require_lane "$assignee" "--assignee"
  _task_require_grader_seat "$verifier" "--verifier"
  _task_require_principal "$from" "--from"
  # fresh: per-task clean-session pref (DIVE-138). Recurring templates default to
  # fresh=1 (clean each run — Mark's decision for the community/marketing jobs)
  # and carry it onto every materialized instance; an explicit --fresh/--no-fresh
  # overrides. Standard tasks leave it NULL (fall back to the agent-level
  # heartbeat fresh setting at wake).
  local fresh_sql="NULL"
  if [[ -n "$fresh" ]]; then fresh_sql="$fresh"
  elif [[ "$kind" == "recurring" ]]; then fresh_sql="1"; fi
  # DIVE-333: an unassigned STANDARD task stalls — the heartbeat only wakes an
  # assignee. Default it to the org's coordinator so it always has an owner.
  # Recurring TEMPLATES are owned by their filer instead (DIVE-6804, below the
  # creator line), and the materializer resolves the owner of any that are not.
  # DIVE-333 + DIVE-484: default an unassigned standard task to a coordinator so
  # the heartbeat can wake an owner. Prefer the PROJECT's own lead_agent; fall
  # back to the org-wide coordinator when the project has none.
  local auto_coordinated=0
  if [[ -z "$assignee" && "$kind" == "standard" ]]; then
    assignee="$proj_lead"
    # DIVE-4823: resolved in the FILER's own team (org root + subtree). On a
    # single-root chart subtree() is the whole chart, so this is byte-identical
    # to the board-wide answer; on a multi-root board it is the difference
    # between an owner and the silent no-owner of DIVE-4555.
    [[ -z "$assignee" ]] && assignee=$(_task_resolve_coordinator "$(task_actor "$from")")
    [[ -n "$assignee" ]] && auto_coordinated=1
  fi
  # DIVE-4555: A ROW NOBODY WILL EVER DISPATCH IS ACCEPTED SILENTLY — the two
  # halves of that, both of which live on THIS path and not the explicit one.
  #
  # `_task_require_lane` above runs the asleep check on what the CALLER TYPED.
  # The default resolved two lines up is the parallel path, and it carried no
  # check at all: a board whose project lead or coordinator has its heartbeat off
  # auto-coordinates every unassigned row onto a seat the tick never iterates,
  # and `task doctor` calls each one dead-lane afterwards. Same predicate, same
  # wording, said at the only moment the filer can pick a different seat.
  #
  # And when the default resolves to NOTHING (no project lead, and
  # `_task_resolve_coordinator` finds no tagged role and no LONE org root — nine
  # roots on teal-fox, so all three tiers miss), the row is created unassigned and
  # the filer reads a plain "created DIVE-N". Fourteen rows landed that way there
  # over eight weeks from eight different seats, every one of them `task add` with
  # no --assignee. Nothing wakes an unassigned row, so each was autonomy zero from
  # the moment it was accepted.
  #
  # ROUTE, THEN REFUSE — never accept. The creator's own manager is a real owner
  # and is what the gate router already falls back to, so prefer it and SAY so on
  # the created line. Refuse only when there is nowhere at all to route, and
  # refuse with the same fix line `5dive doctor` prints, because the filer is the
  # person standing in front of the problem.
  #
  # DEGRADE, DO NOT GUESS (the rule `_task_require_lane` and
  # `_task_doctor_lane_wakeable` both keep): an EMPTY org chart is a fresh box or
  # a unit fixture, not a misconfigured fleet, and an unreadable roster is a
  # measurement failure. Neither may become a refusal — only a chart that someone
  # has actually built, and still has no dispatchable owner, is a finding.
  local coord_routed=""
  if [[ "$kind" == "standard" ]]; then
    if (( auto_coordinated )); then
      _task_lane_asleep_note "$assignee" "the row's default owner"
    elif [[ -z "$assignee" ]]; then
      local _filer="${from:-$ACTOR_BOARD}" _mgr="" _org_n=0
      _org_n=$(db "SELECT COUNT(*) FROM agents_org;" 2>/dev/null) || _org_n=0
      [[ "$_org_n" =~ ^[0-9]+$ ]] || _org_n=0
      if [[ -n "$_filer" ]]; then
        _mgr=$(db "SELECT COALESCE(reports_to,'') FROM agents_org WHERE name=$(sqlq "$_filer");" 2>/dev/null) || _mgr=""
      fi
      _task_roster
      # A manager edge pointing at a name that is not a registered agent routes
      # nowhere — that is `task orphans`' whole subject. Only a roster we could
      # actually read can veto it.
      if [[ -n "$_mgr" && "$_TASK_ROSTER_STATE" == "ok" ]] && ! _task_roster_has "$_mgr"; then _mgr=""; fi
      if [[ -n "$_mgr" ]]; then
        assignee="$_mgr"; auto_coordinated=1; coord_routed="manager of ${_filer}"
        warn "no project lead and no org coordinator resolves on this board, so ${_filer}'s manager '${_mgr}' owns this row. Nothing wakes an unassigned row, so leaving it unowned would have made it undispatchable from the moment it was created. Tag a coordinator so the next one routes on its own: 5dive org set <agent> --role='<existing role text> coordinator'   (board-wide view: 5dive task doctor)"
        _task_lane_asleep_note "$assignee" "the row's default owner"
      elif (( _org_n > 0 )) && [[ -z "$materialized" ]]; then
        # `-z "$materialized"` matches the two sibling filing guards in this same
        # function (the filing cap at ~514 and the WIP cap at ~569), and for the
        # reason each of them already writes down: a refusal mid-batch aborts a
        # whole materialization and leaves a HALF-MATERIALIZED plan — some
        # children exist, some do not, and a loop driver is already waiting on a
        # child list that is short. Note `--materialized` does not change $kind
        # (it is `standard` unless --recurring), so the `kind` test above does
        # NOT cover this and every internal writer reached the fail.
        #
        # Three in-tree callers file a --materialized standard row with no
        # resolvable assignee: cmd_objective.sh (re-plan anchor, no --assignee,
        # `|| return $?`), cmd_goal.sh (goal anchor; `${planner:+--assignee=…}`
        # is CONDITIONAL) and cmd_proof.sh (--from=proof, which is not a row in
        # agents_org, so the manager route cannot save it either). On the exact
        # board this row ships for — several org roots, none tagged, filer is
        # itself a root so reports_to is NULL — that is `5dive objective` and
        # `5dive goal` losing their anchor and `proof publish` refusing to
        # publish. This host could not surface it: its chart has ONE root, so the
        # lone-root coordinator tier resolves and the refusal is unreachable here.
        #
        # The ROUTE and the heartbeat-off WARNING above stay on the materialized
        # path deliberately. A warning cannot abort a batch, and routing an anchor
        # to the filer's manager is strictly better than leaving it unowned. It is
        # only the `fail` that must not fire here.
        fail "$E_VALIDATION" "this row would be created with NO OWNER, and nothing wakes an unassigned row — the heartbeat tick only iterates assignees, so it would sit on the board forever reading as backlog. No project lead on '${project}', no agent tagged coordinator, no lone org root, and '${_filer:-the filer}' has no manager to route to. Fix it once, for every future row: 5dive org set <agent> --role='<existing role text> coordinator'   (or name an owner on this one: --assignee=<agent>; roster: 5dive agent list; board-wide view: 5dive task doctor)"
      fi
    fi
  fi
  # DIVE-3097: an explicit --verifier naming this row's own (now-fully-resolved)
  # assignee reaches the IDENTICAL end state `task verifier` already refuses —
  # "'X' is <ident>'s own assignee — a maker can't grade itself" — but `task add`
  # had zero guard on this attach point, so the same state was one flag combo
  # away with no refusal at all (DIVE-2899: assignee=dev3, verifier=dev3,
  # delivered_at NULL — a maker booked as its own grader, never handed off).
  # Checked AFTER both --assignee resolution steps above (the org-chart token
  # lookup and the DIVE-333 auto-coordinate default), so a --verifier that only
  # collides with an IMPLIED assignee (nothing passed on the command line) is
  # caught too, not just a literal --assignee=X --verifier=X pair. Never fires on
  # the verify-BY-DEFAULT picker below — that path only runs when $verifier is
  # still empty here, and _task_default_verifier already excludes the assignee by
  # construction (see the "distinct from the maker" chain above).
  if [[ -n "$verifier" && -n "$assignee" && "$verifier" == "$assignee" ]]; then
    fail "$E_VALIDATION" "'$verifier' is this task's own assignee ('$assignee') — a maker can't grade itself (pick a different --verifier, or drop --assignee and let it default so the two can't collide)"
  fi
  # DIVE-11154: never file a row onto, or name as its grader, a seat whose sign-in is dead.
  _task_refuse_dead_seat "$assignee" assignee
  _task_refuse_dead_seat "$verifier" verifier
  # DIVE-2681 / DIVE-9262: the title-word classifier and its 1-in-4 refusal are
  # the devteam plugin's (core/task/filing_cap.sh), not the core's: they judge a
  # row by 5dive's own vocabulary, which refused customers' own rows. Without the
  # plugin neither function exists, nothing is classified and nothing is refused.
  # Classify FIRST, because the classification feeds two controls (the refusal
  # here, and the grader skip further down). --customer declares the classifier
  # wrong and turns both off; --already-blocked declares the stated exception and
  # turns off only the refusal, recording its reason in the body.
  local internal_reason=""
  if [[ "$kind" == "standard" && -z "$customer_facing" ]] \
     && declare -F _task_internal_subject_reason >/dev/null 2>&1; then
    internal_reason=$(_task_internal_subject_reason "$title")
  fi
  # HIGH AND URGENT ARE NEVER CAPPED (lodar, 2026-08-09: "maybe refuse only low
  # and med priority tasks"): a quota that can block a SERIOUS finding will
  # eventually eat one. Both caps below honour it.
  local _cap_exempt_priority=""
  [[ "$priority" == "high" || "$priority" == "urgent" ]] && _cap_exempt_priority=1
  if [[ -n "$internal_reason" && -z "$_cap_exempt_priority" && -z "$already_blocked" ]] \
     && declare -F _task_filing_ratio_cap >/dev/null 2>&1 && _task_filing_cap_store_is_prod; then
    _task_filing_ratio_cap "$title"
  fi
  # DIVE-3245 / DIVE-9262 — `agent-task-cap`: how many low/medium rows ONE AGENT
  # may file in a rolling 24h, whatever the titles say. Off unless the owner sets
  # it (`5dive config agent-task-cap=<n>`; box_agent_task_cap). A person filing a
  # row is never capped: the filer must be a seat on this box's roster, so the
  # owner, `telegram`, `cli` and any other uid-less principal file freely.
  #
  # THERE IS NO BYPASS FLAG, deliberately (DIVE-3245): "the population this exists
  # to slow down is exactly the population that would reach for one." The escape is
  # --priority=high|urgent, a claim about severity recorded on the row. The cap is
  # the owner's setting, written by root, not an environment variable an agent
  # can export.
  #
  # IT FAILS OPEN: if the count cannot be read the cap declines to enforce rather
  # than taking `task add` down. A quota that can break filing is worse than a
  # quota that occasionally misses.
  local _vcap; _vcap=$(box_agent_task_cap 2>/dev/null) || _vcap="off"
  if [[ "$kind" == "standard" && -z "$materialized" && -z "$_cap_exempt_priority" && "$_vcap" =~ ^[0-9]+$ ]] \
     && _task_filing_cap_store_is_prod; then
    local _vfiler; _vfiler=$(task_actor "$from") || _vfiler=""
    # Agents only: `cli` is the unmeasurable-actor sentinel, and a name that is
    # not a seat on this box is a person (or a uid-less principal acting for one).
    if [[ -n "$_vfiler" && "$_vfiler" != "cli" ]] && _task_roster_has "$_vfiler"; then
      local _v24; _v24=$(_task_filer_low_med_24h "$_vfiler") || _v24=""
      if [[ "$_v24" =~ ^[0-9]+$ ]] && (( _v24 >= _vcap )); then
        # Counted for the same reason the WIP cap counts its trips: whether this
        # binds constantly is a fact about INFLOW, and it decides whether the
        # owner's number is right — measured later, rather than re-argued.
        db "INSERT INTO task_prefs (key,value) VALUES ('filing_volume_cap_trips','1')
            ON CONFLICT(key) DO UPDATE SET value=CAST(CAST(value AS INT)+1 AS TEXT), updated_at=datetime('now');" 2>/dev/null || true
        # DISTINCT SLUG from the ratio cap's, so `task refusals` and the ledger can
        # separate "you file too much" from "the board is too full of machinery" —
        # they have different remedies and one slug would merge the two populations
        # in exactly the data that decides whether either number is right.
        # The message NAMES THE ALTERNATIVE rather than only the limit, and points
        # at the row the finding came from — which is where DIVE-3245 phase 2 will
        # put findings, so the instruction does not change under people later.
        policy_refuse "$E_VALIDATION" filing-cap-daily-volume DIVE-3245 "(unfiled) ${title}" \
          "filing cap: ${_vfiler} has filed ${_v24} low/medium rows in the last 24h (cap ${_vcap}, rolling; the owner sets it with 5dive config agent-task-cap).
REFUSED TITLE (recorded in policy_refusals, not lost): ${title}
This is a budget on NEW ROWS, not on noticing things. Put it where it already has context:
  · a finding on work you are doing  →  append it to the BODY of the row you found it on
  · durable, reusable knowledge      →  your team's notes or wiki, not the board; a plain
    fact from this session needs no row, 5dive memory consolidate already keeps it
  · someone must ACT and it is serious →  --priority=high (high and urgent are never capped)
There is no bypass flag. If it is serious enough to need one, it is serious enough to be high."
      fi
    fi
  fi

  # DIVE-2794 arm two: the WIP cap, checked here so it shares the DIVE-2681
  # store-identity and refusal machinery rather than adding a second, disagreeing
  # refusal to the same verb.
  #
  # EXEMPT: MATERIALIZATION, NOT FILING. Six internal writers reach this function
  # (cmd_goal x2, cmd_loop, cmd_loop_pack, cmd_objective, cmd_proof). They turn
  # ONE already-approved decision into N rows, so a cap firing halfway through
  # leaves a HALF-MATERIALIZED plan — some children exist, some do not, and a
  # loop driver is already waiting on a child list that is short. That is a
  # silent, undesigned state, and strictly worse than an uncapped lane. They pass
  # --materialized and are exempt; the rows they create still COUNT toward the
  # lane, so the next HUMAN filing is the one that gets refused.
  #
  # PRIORITY. lodar ruled 2026-08-09 that only low and med get the hard refusal —
  # "a quota that can block a SERIOUS finding will eventually eat one". That rule
  # stands here verbatim. What it does not say, because nobody asked, is that a
  # high/urgent row must be filed to the lane first named: so on a full lane those
  # are REDIRECTED, never refused. The message names the lanes with headroom and
  # `--assignee=<other>` succeeds immediately, so nothing is ever lost. And if
  # EVERY lane is at cap the row lands anyway, uncapped, and trips the counter
  # loudly — at that point the fleet is genuinely saturated and refusing a serious
  # finding is the worse of the two failures. That branch existing is precisely
  # what lets the rest of the rule be strict.
  # DIVE-5729: a row born held is not actionable, and the cap counts actionable
  # rows only, so it is not counted against the lane either.
  if [[ "$kind" == "standard" && -z "$materialized" && "$task_budget" != "none" \
        && -z "$held_by_id" && -z "$park_reason" \
        && "${FIVE_WIP_CAP:-1}" != "0" && -n "$assignee" ]] && _task_filing_cap_store_is_prod; then
    local _wcap _wact
    _wcap=$(_task_wip_cap "$assignee") || _wcap=""
    _wact=$(_task_lane_actionable "$assignee")
    if [[ "$_wcap" =~ ^[0-9]+$ && "$_wact" =~ ^[0-9]+$ ]] && (( _wact >= _wcap )); then
      # Counted on every trip, including the redirect and the saturated-fleet
      # landing. If lanes hit the cap constantly that is a signal about INFLOW,
      # and it is the number that says whether the frozen cap wants a scheduled
      # decay after all — measured, rather than argued.
      db "INSERT INTO task_prefs (key,value) VALUES ('wip_cap_trips','1')
          ON CONFLICT(key) DO UPDATE SET value=CAST(CAST(value AS INT)+1 AS TEXT), updated_at=datetime('now');" 2>/dev/null || true
      local _oldest; _oldest=$(_task_lane_oldest "$assignee" 3)
      if [[ "$priority" == "high" || "$priority" == "urgent" ]]; then
        local _free; _free=$(_task_lanes_with_headroom "$assignee")
        if [[ -n "$_free" ]]; then
          # DISTINCT SLUG from the hard refusal below, and not a cosmetic choice:
          # the slug is the key `task refusals` and the ledger group by, so one
          # slug over both branches would make a REDIRECT (nothing lost, re-file
          # elsewhere) indistinguishable from a REFUSAL (close something first)
          # in exactly the data main needs to separate them in. Caught by
          # tests/policy_refusals_unit.sh's duplicate-slug arm.
          policy_refuse "$E_VALIDATION" wip-cap-lane-redirect DIVE-2794 "(unfiled) ${title}" \
            "lane '${assignee}' is at its WIP cap (${_wact}/${_wcap} actionable). A ${priority} row is never refused — it is REDIRECTED, so re-file it to a lane with room:
${_oldest}
  lanes with headroom:  ${_free}
  →  5dive task add \"${title}\" --priority=${priority} --assignee=<one of the above>
Nothing is lost: this title is recorded in policy_refusals, and the re-file succeeds immediately."
        else
          # Saturated fleet: land it. Loudly.
          warn "every lane is at its WIP cap — filing '${title}' to '${assignee}' anyway because a ${priority} row is never refused. The fleet is saturated (lane ${_wact}/${_wcap}); this is recorded in wip_cap_trips."
        fi
      else
        policy_refuse "$E_VALIDATION" wip-cap-lane-full DIVE-2794 "(unfiled) ${title}" \
          "lane '${assignee}' is at its WIP cap (${_wact}/${_wcap} actionable). Close something before adding to it — the cap is frozen, so closing a row is what makes room:
${_oldest}
  · file it elsewhere            →  --assignee=<other lane>
  · it is serious                →  --priority=high (high/urgent are redirected, never refused)
  · exempt this row deliberately →  --task-budget=none
  · fleet-wide override          →  FIVE_WIP_CAP=0
REFUSED TITLE (recorded in policy_refusals, not lost): ${title}"
      fi
    fi
  fi
  # The exception is recorded ON THE ROW, not just consumed at the prompt. A cap
  # you can step over leaves no trace is a cap nobody can audit afterwards.
  if [[ -n "$already_blocked" ]]; then
    body="${body:+$body

}FILING-CAP EXCEPTION (already blocked shipped work): ${already_blocked}"
  fi
  # DIVE-3366 acceptance 1: "its choice is recorded so it can be audited". Same
  # reason as the cap exception directly above — a router whose choice leaves no
  # trace cannot be audited, and this one is worse than the cap: the INPUT that
  # decided it (each seat's open-row count) is a moving number, so by the time
  # anyone asks why this lane got the row, the counts that answer no longer exist
  # anywhere. Recorded on the row, not only in the warn line at the prompt, which
  # the filer's terminal is the only witness to.
  if [[ -n "$role_pick_note" ]]; then
    body="${body:+$body

}${role_pick_note}"
  fi
  # DIVE-969: verifier-by-default posture. For a NON-TRIVIAL standard task where
  # the creator neither wired the loop themselves (--accept/--verify/--verifier)
  # nor opted out (--no-verify), engage grading by default: derive acceptance
  # criteria from the title and assign a grader distinct from the maker. Trivial
  # chores, recurring templates, low priority, and explicit opt-outs are left
  # untouched so the common cheap case stays frictionless. If no distinct grader
  # exists (e.g. a solo org, or the only coordinator IS the assignee) the default
  # silently no-ops rather than blocking the add. Env kill-switch for the fleet:
  # FIVE_VERIFY_DEFAULT=0.
  # DIVE-1880: the auto-skip used to be SILENT — `task add --priority=low` printed
  # nothing to say the rail had been declined, so the filer could not tell a
  # railed task from an unrailed one without inspecting the row afterwards. We now
  # capture WHY it was skipped and announce it below. Note an explicit
  # --verifier=<agent> still forces the rail ON at any priority (it short-circuits
  # this whole block and is stored verbatim) — the auto-skip is a DEFAULT, not a
  # ceiling. --no-verify is an explicit, already-visible opt-out, so it stays quiet.
  local verify_defaulted=0 verify_unavailable=0 verify_skipped=""
  # DIVE-4251: the BOX's answer, consulted before any of the code's own defaults.
  # `--verify`/`--no-verify` are the row's override and win in both directions;
  # everything below is the box default speaking. `delivered-only` grants nothing
  # HERE — a row has no delivery at add time, by construction — so the grader is
  # attached later, by `task deliver --pr=`, which is the moment the row becomes
  # "code that ships". See src/lib/verify_policy.sh for the three values.
  local _vp_policy _vp_override="" _vp_deferred=0
  _vp_policy=$(box_verify_policy)
  [[ -n "$no_verify" ]]    && _vp_override="skip"
  [[ -n "$force_verify" ]] && _vp_override="force"
  if [[ -n "$no_verify" && -n "$force_verify" ]]; then
    fail "$E_VALIDATION" "--verify and --no-verify contradict each other — pass one (DIVE-4251)"
  fi
  local _vp_grants=0
  # DIVE-9175: a reviewer NAMED here (`--verifier=` / `--review=<seat>`, the only
  # writers of verifier_pinned at this point) stands in for the delivery a
  # `delivered-only` box waits for, so it binds now instead of deferring. Only
  # the box-default grader defers. `never` ignores <bound>, so it still caps.
  verify_grants_grader "$_vp_policy" "$_vp_override" "$verifier_pinned" && _vp_grants=1
  # `delivered-only` with no override is NOT a refusal, it is a DEFERRAL, and the
  # two must not read the same downstream: the filer is told the grader arrives
  # with the delivery rather than told there is none.
  if (( ! _vp_grants )) && [[ -z "$_vp_override" && "$_vp_policy" == "delivered-only" ]]; then
    _vp_deferred=1
  fi
  if [[ "$kind" == "standard" && -z "$no_verify" && "${FIVE_VERIFY_DEFAULT:-1}" != "0" \
        && -z "$accept" && -z "$verify_cmd" && -z "$verifier" ]]; then
   verify_skipped=$(_task_verify_skip_reason "$title" "$body" "$priority")
   # DIVE-2681, the half that actually moves tokens: an internal-machinery row
   # does not book a grading pass by default. Filing one used to cost a row PLUS
   # a full verifier round-trip against it, which is how a self-auditing fleet
   # multiplies its own spend. Announced through the existing DIVE-1880 path —
   # never silent — and an explicit --verifier=<agent> still forces the rail ON,
   # exactly as it does for the low-priority skip. This is a DEFAULT, not a
   # ceiling; `task verifier <id> <agent>` attaches grading afterwards.
   [[ -z "$verify_skipped" && -n "$internal_reason" ]] && verify_skipped="$internal_reason"
  fi
  # DIVE-4251: a bare `--verify` is a DEMAND, so it clears the DIVE-969/2681
  # auto-skips exactly as an explicit `--verifier=<agent>` already does. Without
  # this, `--verify` on a low-priority or internal row would be silently ignored
  # and the customer's one way to buy a grade back on a `never` box would not work
  # on the rows most likely to need it.
  [[ -n "$force_verify" ]] && verify_skipped=""
  # DIVE-4324: `--review=temp` clears the same auto-skips. Same reason, one rung
  # lower: it overrides the CODE's guess about this row, not the BOX's answer
  # about spend — `_vp_grants` above is untouched by it, so a `never` box still
  # caps the result to `none`.
  [[ -n "$review_demand" ]] && verify_skipped=""
  if [[ "$kind" == "standard" && -z "$no_verify" && "${FIVE_VERIFY_DEFAULT:-1}" != "0" \
        && $_vp_grants == 1 \
        && -z "$accept" && -z "$verify_cmd" && -z "$verifier" && -z "$verify_skipped" ]]; then
    local _grader; _grader=$(_task_default_verifier "$assignee" "$proj_lead")
    if [[ -n "$_grader" ]]; then
      verifier="$_grader"
      # DIVE-4324: a CUSTOMER-FACING row defaults to a PINNED seat, not the pool's
      # throwaway session. The ship rules already say a user-facing surface does
      # not merge unseen — the PR carries a rendered screenshot and the verifier
      # has LOOKED at it — and "has looked at it" is a standing seat's job: an
      # ephemeral grader spawned for one delivery has no browser, no preview and
      # no memory of what the page looked like yesterday. Same grader name either
      # way; what changes is that the row RECORDS which of the two was bought, so
      # a surface graded by a throwaway session is visible as such instead of
      # being indistinguishable from one a seat reviewed.
      [[ -n "$customer_facing" ]] && verifier_pinned=1
      accept="Deliverable meets the intent of: ${title}. Maker records in the done result WHAT was built and HOW it was checked; ${_grader} confirms against this before the task closes (refine these criteria as the work firms up)."
      verify_defaulted=1
    else
      # INST-2: the verifier-by-default posture WOULD engage here but no distinct
      # grader exists (solo org, or the only candidate IS the maker). Rather than
      # let the default silently no-op — leaving the "verifier-graded by default"
      # claim quietly false — record it so `task show` + the dashboard can label
      # the task "Unverified: no independent verifier available".
      verify_unavailable=1
    fi
  fi
  # DIVE-2518: `task_actor_claim`, not `task_actor` — this site WRITES the row, so
  # it needs the claim GRADE and not just the name, and a `$( )` would lose it. The
  # stamped `created_by` is the derived actor; a `--from` that did not corroborate
  # is preserved beside it in `claimed_by` rather than replacing it. Recording both
  # is what keeps the row falsifiable later: `created_by` alone cannot distinguish
  # a measured identity from an asserted one.
  # BARE call, not `$( )` — the grade must survive into this shell. See the
  # contract note on task_actor_claim; a command substitution here silently
  # NULLs claimed_by for every divergent claim.
  # DIVE-4324: the mode the row ACTUALLY got, derived from the fully-resolved
  # state above (see _task_effective_review_mode for why it is read here and not
  # written where the flag was parsed). `delivered-only` counts as granting:
  # the grader is deferred to the delivery, not refused, and recording those two
  # the same way is the collapse this column exists to prevent.
  local review_mode _rv_grants=0
  # DIVE-4623: ONE cell, two meanings, and the prefix is what keeps them apart —
  # see mutant_escape_reason(). Empty stays empty (NULL): a row that is not
  # command-graded has no control to record, and writing 'none' there would make
  # every ungraded row look like an audited escape.
  local mutant_stored=""
  if   [[ -n "$mutant_cmd" ]];    then mutant_stored="$mutant_cmd"
  elif [[ -n "$mutant_waiver" ]]; then mutant_stored="none: ${mutant_waiver}"
  fi
  (( _vp_grants == 1 || _vp_deferred == 1 )) && _rv_grants=1
  review_mode=$(_task_effective_review_mode "$no_verify" "$verify_cmd" "$verifier" \
                                            "$_rv_grants" "$verify_skipped" "$verifier_pinned" "$_vp_deferred")
  # rubric spends a pool session like temp, so the existing resolver and box cap
  # decide whether a session is affordable first. Only an actually granted temp
  # lane is then labelled rubric; a verify=never cap remains `none`.
  [[ "$_rm_asked" == "rubric" && "$review_mode" == "temp" ]] && review_mode="rubric"
  task_actor_claim "$from"
  local creator="${from:-$ACTOR_BOARD}"
  (( via_assistant )) && creator=$(_task_assistant_creator "$assistant_label")
  # DIVE-6804: a recurring template filed with no --assignee belongs to the seat
  # that filed it. That is the agent that promised the reminder, and stamping it
  # here makes `task ls --recurring` show an owner. A filer that is not a seat
  # (cli, telegram, council) stays unassigned, and _hb_mz_owner falls back to
  # the coordinator when the template fires.
  if [[ "$kind" == "recurring" && -z "$assignee" ]] && _task_roster_has "$creator"; then
    assignee="$creator"
  fi
  # RECORD BOTH, with the columns the right way round. `created_by` keeps its
  # meaning — who this row is attributed to, which for a uid-less relay principal
  # (`council`, `telegram`) can only ever be the claim. `derived_actor` carries the
  # uid that actually ran it.
  #
  # ALWAYS POPULATED, never only-on-divergence (olivia, DIVE-2518 review). A
  # conditionally written column makes NULL mean three different things at read
  # time — the claim agreed, the row predates the column, or the row came through a
  # path that does not populate it — which is the exact absent-vs-not-measured
  # collapse lib/actor.sh's own header says this epoch exists to end. It costs one
  # column write, and AGREEMENT IS EVIDENCE TOO: a row where the two match is a
  # positive record that the uid was measured and corroborated the claim, which is
  # not something a NULL can ever say.
  local derived_actor="$ACTOR_BOARD"
  # DIVE-5852: the seat woken on close is the one that RAN this command, never
  # the `--from` claim: a relay principal (telegram, council) has no session to
  # wake. Refuse rather than store a name nothing can deliver to, because a
  # stored-but-undeliverable promise is the defect this flag exists to end.
  local tell_me_by=""
  if [[ -n "$tell_me" ]]; then
    [[ "$kind" == "recurring" ]] && fail "$E_VALIDATION" \
      "--tell-me is for one promised result; a recurring template closes never (DIVE-5852)"
    [[ -n "$derived_actor" && "$derived_actor" != "cli" ]] || fail "$E_VALIDATION" \
      "--tell-me needs an agent seat to wake, and this shell is not one (${ACTOR_BOARD_SOURCE:-unknown}) (DIVE-5852)"
    tell_me_by="$derived_actor"
  fi
  # DIVE-10059: a row for the owner's assistant records who asked, and wakes
  # them when it is answered, by the ordinary --tell-me path. The seat woken is
  # the asker when it is an agent, else the seat that ran this command.
  local asked_by=""
  if (( to_assistant )); then
    asked_by="$creator"
    if [[ -z "$tell_me_by" ]]; then
      if _task_seat_is_known "$creator"; then tell_me_by="$creator"
      elif _task_seat_is_known "$derived_actor"; then tell_me_by="$derived_actor"; fi
    fi
  fi
  # DIVE-4419: a row can be born oversized too — `task add --body-file=` reads a
  # file verbatim — so the cap belongs on the creation path as well as on the
  # append path, or the guard is one `--body-file` away from irrelevant. No
  # ident exists yet (the AFTER INSERT trigger stamps it), so the refusal names
  # the title instead.
  _task_body_size_guard "$body" "the new row (${title:0:60})" "task set-body"
  # DIVE-5729: the hold is written in the SAME transaction as the row, after the
  # id is read back (the task_deps insert moves last_insert_rowid()).
  local hold_sql=""
  if [[ -n "$held_by_id" ]]; then
    hold_sql="UPDATE tasks SET status='blocked' WHERE id=last_insert_rowid();
           INSERT INTO task_deps (task_id, blocked_by) VALUES (last_insert_rowid(), ${held_by_id});"
  elif [[ -n "$park_reason" ]]; then
    hold_sql="UPDATE tasks SET status='blocked', parked_at=datetime('now'), park_reason=$(sqlq "$park_reason"),
             wake_at=${park_wake_sql} WHERE id=last_insert_rowid();"
  fi
  local id
  id=$(db "BEGIN IMMEDIATE;
           INSERT INTO tasks (title, body, priority, assignee, created_by, derived_actor, parent_id, project_key, kind, schedule, schedule_tz, fresh,
                              acceptance_criteria, verify_command, verify_command_by, max_iterations, verifier, task_budget, verify_unavailable,
                              verify_optout, verify_forced, review_mode, mutant_command, on_overlap, overlap_bound, tell_me_by,
                              model_pick, model_why, asked_by)
           VALUES ($(sqlq "$title"), $(sqlq_or_null "$body"), $(sqlq "$priority"),
                   $(sqlq_or_null "$assignee"), $(sqlq "$creator"), $(sqlq_or_null "$derived_actor"), ${parent_sql}, $(sqlq "$project"),
                   $(sqlq "$kind"), ${schedule_sql}, ${sched_tz_sql}, ${fresh_sql},
                   $(sqlq_or_null "$accept"), $(sqlq_or_null "$verify_cmd"), $([[ -n "$verify_cmd" ]] && sqlq "${derived_actor:-?}" || echo NULL), ${max_iters:-NULL}, $(sqlq_or_null "$verifier"), $(sqlq_or_null "$task_budget"), $([[ $verify_unavailable == 1 ]] && echo 1 || echo NULL),
                   $([[ -n "$no_verify" ]] && echo 1 || echo NULL), $([[ -n "$force_verify" ]] && echo 1 || echo NULL), $(sqlq_or_null "$review_mode"), $(sqlq_or_null "$mutant_stored"), ${on_overlap_sql}, ${overlap_bound_sql}, $(sqlq_or_null "$tell_me_by"),
                   $(sqlq_or_null "$model_pin"), $([[ -n "$model_pin" ]] && sqlq "you pinned it" || echo NULL), $(sqlq_or_null "$asked_by"));
           SELECT last_insert_rowid();
           ${hold_sql}
           COMMIT;")
  # Ident is stamped by the AFTER INSERT trigger from the project's counter, so
  # read it back rather than assuming the DIVE- prefix (DIVE-484).
  local ident; ident=$(db "SELECT ident FROM tasks WHERE id=${id};")
  # INST-4: first row of this task's lifecycle. The title is hashed as the input
  # payload rather than stored twice — tasks.title is already the authority on
  # what was asked, and the digest is what lets a reader prove the title was not
  # edited after the fact.
  ledger_emit task.created ident="$ident" task_id="$id" \
    parent="$(db "SELECT COALESCE(p.ident,'') FROM tasks t LEFT JOIN tasks p ON p.id=t.parent_id WHERE t.id=${id};" 2>/dev/null)" \
    actor="$creator" claimed_by="$derived_actor" in="$title" \
    detail="${priority} → ${assignee:-unassigned}${verifier:+ (verifier ${verifier})}"
  # DIVE-6652: --customer is stored, so the devteam plugin's filing cap
  # (_task_internal_recent_ratio) stops counting this row as internal machinery.
  # A ledger event rather than a column: no schema epoch bump for one bit.
  [[ -n "$customer_facing" ]] && ledger_emit task.customer ident="$ident" task_id="$id" actor="$creator"
  # DIVE-4866: the routing decision's receipt (task-route). Additive only; see
  # src/lib/reflex.sh. The `|| true` covers a harness with no reflex.sh sourced.
  reflex_receipt policy=task-route ident="$ident" task_id="$id" actor="$creator" \
    result="${assignee:-unassigned}" candidates="$(reflex_roster_csv 2>/dev/null)" \
    signals="$(jq -cn --arg p "$priority" --arg v "${verifier:-}" '{via:"add", priority:$p, has_verifier:($v!="")}' 2>/dev/null)" \
    effect="$(jq -cn --arg t "$ident" --arg to "${assignee:-}" '{task:$t, from:null, to:(if $to=="" then null else $to end)}' 2>/dev/null)" \
    2>/dev/null || true
  local hold_note=""
  [[ -n "$held_by_id"  ]] && hold_note=" · HELD until ${held_by_ident} closes (or: 5dive task unblock ${ident})"
  if [[ -n "$park_reason" ]]; then
    local _pw_local=""
    [[ -n "$park_wake_tz" ]] && ! _task_tz_is_utc "$park_wake_tz" \
      && _pw_local=$(TZ="$park_wake_tz" date -d "${park_wake_ts} UTC" +'%Y-%m-%d %H:%M' 2>/dev/null) \
      && _pw_local=" = ${_pw_local} ${park_wake_tz}"
    hold_note=" · PARKED until ${park_wake_ts%:*} UTC${_pw_local} — ${park_reason}"
  fi
  if [[ "$kind" == "recurring" ]]; then
    ok "created recurring ${ident} (${recurring} ${sched_tz}, fresh=$([[ "$fresh_sql" == "1" ]] && echo on || echo off)) — $title${hold_note}" \
       '{id:($i|tonumber), ident:$id, project:$pr, title:$t, priority:$p, assignee:$a, created_by:$c, kind:"recurring", schedule:$s, schedule_tz:$z, fresh:($f=="1")}' \
       --arg i "$id" --arg id "$ident" --arg pr "$project" --arg t "$title" --arg p "$priority" --arg a "${assignee:-}" --arg c "$creator" --arg s "$recurring" --arg z "$sched_tz" --arg f "$fresh_sql"
  else
    if [[ -n "$followup_warn_ident" ]]; then
      local _followup_match_note=""
      if [[ -n "$followup_warn_matches" ]]; then
        _followup_match_note=" Open title match(es) for the same token: ${followup_warn_matches}."
      fi
      warn "$ident: title cites existing ${followup_warn_ident} ${followup_warn_kind} #${followup_warn_number} without --parent, so no child link was created.${_followup_match_note} If this is a child, file it with --parent=${followup_warn_ident}."
    fi
    local coord_note=""
    # DIVE-4555: name WHY it landed there when it was not the coordinator, so the
    # filer can tell "the board routed this deliberately" from "the board had to
    # find someone".
    (( auto_coordinated )) && coord_note=" → ${coord_routed:-coordinator}: $assignee"
    local verify_note=""
    (( verify_defaulted )) && verify_note=" · verifier-graded by default → $verifier ('task done' hands off to grade; refine with --accept/--verify, or opt out with --no-verify)"
    # INST-2 (DIVE-1673): a quiet, lowercase tag — honest but not a nag for solo
    # users; the full explanation lives in `task show` detail, not this line.
    (( verify_unavailable )) && verify_note=" · unverified"
    # DIVE-1880: mirror the positive notice when the rail was auto-DECLINED, and
    # name the remedy — otherwise the filer reads a bare "created DIVE-N" and
    # reasonably assumes the by-default grading they were told about applied.
    [[ -n "$verify_skipped" ]] \
      && verify_note=" · NOT verifier-graded ($verify_skipped) — 'task done' will close it outright; attach a grader with: 5dive task verifier $ident <agent>"
    # DIVE-4251 deliverable 3: SAY WHAT IT COSTS, on the line the filer already
    # reads. A grader is now an ephemeral SESSION per delivery (DIVE-4164), so the
    # filer of a graded row is spending one — and the two ways not to (the box
    # setting and the per-row flag) are named here rather than left in a doc. No
    # pricing math: we do not know the customer's rate and a made-up number is
    # worse than none.
    if (( verify_defaulted )) || [[ -n "$force_verify" && -n "$verifier" ]]; then
      verify_note+=" · a grader session will grade this delivery; set '5dive config verify=never' or pass --no-verify to skip"
    fi
    # The three box-policy states, each said plainly. `delivered-only` is the one
    # that is neither "graded" nor "ungraded" yet, so it gets its own sentence
    # instead of being folded into either.
    if [[ "$_vp_policy" == "delivered-only" && -z "$_vp_override" ]] && (( verifier_pinned && _vp_grants )); then
      verify_note+=" · verify=delivered-only (box default), but '${verifier}' was named on this row, so the maker's 'task done' hands it to them, pull request or not (DIVE-9175)"
    elif (( _vp_deferred )); then
      verify_note=" · verify=delivered-only (box default) — no grader yet; one is attached when you bind a delivery ('task deliver --pr=…'), and a grader session grades it then. Demand one now with --verify."
    elif [[ "$_vp_policy" == "never" && -z "$_vp_override" && "$kind" == "standard" ]]; then
      verify_note=" · verify=never (box default) — 'task done' closes it outright, no grader session. Demand a grade for one row with --verify."
    elif [[ -n "$force_verify" ]]; then
      verify_note+=" · verify demanded on this row (--verify), overriding the box default '$_vp_policy'"
    elif [[ -n "$no_verify" && "$_vp_policy" != "never" ]]; then
      verify_note+=" · grading skipped on this row (--no-verify), overriding the box default '$_vp_policy'"
    fi
    # DIVE-4324 deliverable 2: THE MODE IS PRINTED BACK, WITH ITS COST, ON THE
    # LINE THE FILER IS ALREADY READING — and with WHY, when they passed nothing.
    # A default nobody is shown is a default nobody revises, which is how every
    # row on this board came to book a grader session: not because anyone chose
    # one, but because nothing ever said one had been chosen for them.
    local review_note=" · review: ${review_mode} ($(review_mode_cost_note "$review_mode"))"
    if [[ -z "$review_flag" ]]; then
      local _rv_why=""
      if [[ -n "$no_verify" ]];        then _rv_why="--no-verify"
      elif [[ -n "$verify_skipped" ]]; then _rv_why="$verify_skipped"
      elif [[ -n "$verify_cmd" ]];     then _rv_why="--verify=<cmd> given"
      elif (( _vp_deferred ));         then _rv_why="box verify=delivered-only — attached when a delivery is bound"
      elif (( ! _rv_grants ));         then _rv_why="box verify=${_vp_policy}"
      elif [[ -n "$customer_facing" ]] && (( verifier_pinned )); then _rv_why="customer-facing surface"
      elif (( verify_defaulted ));     then _rv_why="default for a standard row"
      elif [[ -n "$verifier" ]];       then _rv_why="reviewer named on the row"
      else                                  _rv_why="no distinct grader available"
      fi
      review_note+=" — ${_rv_why}; choose deliberately with --review=none|check|temp|<seat>"
      # DIVE-4623: THE DEFAULT IS STEERED, not just printed. A row that lands on
      # `temp` books a second full session to re-derive work that was already
      # done — measured at 2318.8M grader tokens against 2307.0M maker tokens
      # over seven days. The one thing that turns that into a command is naming
      # the check AND the mutant that breaks it, so the line that reports the
      # default now says so on exactly the rows that are paying for it.
      [[ "$review_mode" == "temp" ]] \
        && review_note+=". A command can grade this instead, for no session at all: --review=check --verify=\"<the check>\" --mutant=\"<the command that breaks it>\" (DIVE-4623)"
    elif [[ -n "$_rm_asked" && "$review_mode" != "$_rm_asked" ]]; then
      # DIVE-4324 iteration 3: THE FILER ASKED AND SOMETHING OUTRANKED THEM, so
      # say it here. Now that the box policy caps `temp` and `<seat>`, a silent
      # downgrade would be the no-op-that-looks-like-a-control failure this
      # file's own refusal arms exist to prevent — the same one the rules file
      # names on `--tier=1`. Name what overruled the flag and how to buy it back.
      local _rv_by="the box default verify=${_vp_policy}"
      [[ -n "$verify_skipped" ]] && _rv_by="$verify_skipped"
      (( verify_unavailable )) && _rv_by="no distinct grader available in this org"
      review_note+=" — you asked for '${_rm_asked}'; ${_rv_by} overruled it. Buy a grade back for one row with --verify, or change the box with '5dive config verify=…'"
    fi
    local tell_note=""
    [[ -n "$tell_me_by" ]] && tell_note=" · ${tell_me_by} is woken once when it closes (--tell-me)"
    # DIVE-8362: the one moment a lead can opt in to hearing that routed work
    # finished is the filing, and it used to pass silently, so the owner got
    # results only when they asked again. A HINT, not a default: DIVE-5852's
    # opt-in stays. Only a seat with its own channel (it has an owner to report
    # to) filing to a DIFFERENT seat sees it.
    local tell_tip=""
    if [[ -z "$tell_me_by" && "$kind" == "standard" && -n "$assignee" \
          && -n "$derived_actor" && "$derived_actor" != "cli" && "$assignee" != "$derived_actor" \
          && -e "${CONNECTORS_DIR:-/nonexistent}/telegram-${derived_actor}.env" ]]; then
      tell_tip="tip: add --tell-me (or 5dive task watch ${ident}) to be woken when it closes, so you can send your owner the result"
      tell_note+=" · ${tell_tip}"
    fi
    ok "created ${ident} — $title${hold_note}${coord_note}${review_note}${verify_note}${tell_note}" \
       '{id:($i|tonumber), ident:$id, project:$pr, title:$t, priority:$p, assignee:$a, created_by:$c, kind:"standard", tellMeBy:(if $tm=="" then null else $tm end), tellMeTip:(if $tt=="" then null else $tt end), autoCoordinated:($ac=="1"), verifyDefaulted:($vd=="1"), verifyUnavailable:($vu=="1"), verifySkipped:($vs!=""), verifySkipReason:$vs, verifier:$v, verifyPolicy:$vp, verifyOverride:$vo, verifyDeferred:($vdf=="1"), reviewMode:$rm, reviewModeChosen:($rc=="1"), parentLinkWarning:($wi!=""), citedParent:$wi, citedSeries:(if $wi=="" then "" else ($wk+" #"+$wn) end), openTitleMatches:($wm|split(",")|map(select(length>0)))}' \
       --arg i "$id" --arg id "$ident" --arg pr "$project" --arg t "$title" --arg p "$priority" --arg a "${assignee:-}" --arg c "$creator" --arg ac "$auto_coordinated" --arg vd "$verify_defaulted" --arg vu "$verify_unavailable" --arg vs "$verify_skipped" --arg v "${verifier:-}" \
       --arg vp "$_vp_policy" --arg vo "$_vp_override" --arg vdf "$_vp_deferred" \
       --arg rm "$review_mode" --arg rc "$([[ -n "$review_flag" ]] && echo 1 || echo 0)" \
       --arg wi "$followup_warn_ident" --arg wk "$followup_warn_kind" --arg wn "$followup_warn_number" --arg wm "$followup_warn_matches" \
       --arg tm "$tell_me_by" --arg tt "$tell_tip"
  fi
}

cmd_task_ls() {
  tasks_db_init
  local status="" assignee="" mine=0 all=0 from="" recurring=0 project="" no_body=0
  local gated="" limit="" not_assignee=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --status=*)   status="${1#*=}" ;;
      --assignee=*) assignee="${1#*=}" ;;
      --project=*)  project="${1#*=}" ;;
      --mine)       mine=1 ;;
      --all)        all=1 ;;
      --recurring)  recurring=1 ;;
      # DIVE-3785: filter the board to rows that are holding a gate. THE SCOPE
      # QUESTION, decided here rather than left to the reader: `task inbox` lists
      # gates awaiting a HUMAN, and a marker on `ls` is most useful when it also
      # marks rows parked on an agent seat — two surfaces disagreeing about which
      # rows are "gated" would be worse than one. So `--gated` is the SUPERSET
      # (any live gate), `--gated=human` is EXACTLY the inbox predicate, and
      # `--gated=agent` is the complement. All three are built from the same two
      # single-source helpers `inbox` itself calls, so agreement is structural and
      # not a thing anyone has to keep true.
      --gated)      gated="any" ;;
      --gated=*)    gated="${1#*=}" ;;
      --from=*)     from="${1#*=}" ;;
      # DIVE-3388: the JSON contract is read by agents, not humans, and `ls`
      # SELECTs every row's full body+result — a single `task ls --json` on a
      # 179-task board dumps hundreds of KB into the caller's context before any
      # filtering is possible. Bodies are opt-in-cost here: `--no-body` strips
      # body+result from every emitted row. DIVE-12347: they are not SELECTed
      # either; 54 MB of bodies went through bash and jq twice to be dropped.
      --no-body)    no_body=1 ;;
      # DIVE-8209: the app's board read. `--no-body` also strips `result`, which
      # the Mini App's list shows on rows done today, so the app could not use
      # it and read every body instead: on chill-gorge that was 4.25 MB for
      # 1,178 rows (bodies 77%), over the box exec service's 4 MiB output cap,
      # and the Tasks tab could not load. `--brief` drops `body` only. The app's
      # detail sheet re-reads one row with `task show`, so nothing it shows is
      # lost. --no-body wins if both are given.
      --brief)      no_body=$(( no_body == 1 ? 1 : 2 )) ;;
      # DIVE-12347: the newest N rows, newest first, cut in SQL. A caller that
      # shows 200 rows used to read them all: on a 9,046-row board that took over
      # 40 s and, even without bodies, passed the exec service's 4 MiB cap.
      --limit=*)    limit="${1#*=}"
                    [[ "$limit" =~ ^[1-9][0-9]{0,8}$ ]] || fail "$E_VALIDATION" "bad --limit value '$limit' (a whole number, 1 or more)" ;;
      # Leaves these seats out BEFORE the cut, so --limit still returns N rows to
      # a caller that hides them. Comma-separated; an unassigned row stays.
      --not-assignee=*) not_assignee="${1#*=}"
                    [[ "$not_assignee" =~ ^[A-Za-z0-9_-]+(,[A-Za-z0-9_-]+)*$ ]] || fail "$E_VALIDATION" "bad --not-assignee value '$not_assignee' (agent names, comma-separated)" ;;
      -*)           fail "$E_USAGE" "unknown flag: $1" ;;
      *)            fail "$E_USAGE" "unexpected arg: $1" ;;
    esac
    shift
  done
  [[ $mine -eq 1 ]] && assignee=$(task_actor "$from")
  # --recurring lists the TEMPLATES (kind='recurring') with their schedule;
  # otherwise we list real work and always exclude templates (they're never
  # worked directly, so they'd be noise in the board).
  local where="1=1" order
  if (( recurring )); then
    where+=" AND kind='recurring'"
    # DIVE-2055: default to the EXACT predicate the heartbeat materializer
    # fires on (schedule IS NOT NULL AND status='todo') so this listing can't
    # tell a different story than the scheduler — a cancelled/blocked/parked
    # template used to still appear here with a blank schedule and a stale
    # last_fired timestamp, reading as a live driver that fired recently.
    # --all lifts the filter for an audit view of every template regardless
    # of whether the scheduler still sees it.
    # DIVE-9121: a job that paused itself after failing stays listed (status
    # blocked, failure_pause set in --json) so the app can show it with Resume;
    # it is still not something the scheduler fires.
    (( all )) || where+=" AND schedule IS NOT NULL AND (status='todo' OR (parked_at IS NOT NULL AND EXISTS (SELECT 1 FROM task_prefs fp WHERE fp.key='loop.fails.'||tasks.ident AND json_valid(fp.value) AND json_extract(fp.value,'\$.paused_at') IS NOT NULL)))"
    order="ORDER BY id"
  else
    where+=" AND kind='standard'"
    if [[ -n "$status" ]]; then
      valid_task_status "$status" || fail "$E_VALIDATION" "bad status '$status' (todo|in_progress|blocked|done|cancelled)"
      where+=" AND status=$(sqlq "$status")"
    elif [[ $all -ne 1 ]]; then
      where+=" AND status NOT IN ('done','cancelled')"
    fi
    order="ORDER BY CASE priority WHEN 'urgent' THEN 0 WHEN 'high' THEN 1 WHEN 'medium' THEN 2 ELSE 3 END, created_at"
  fi
  # DIVE-12187: one agent's list is what that agent takes its next task from, so a
  # webhook task waiting to start at once comes first, in the dispatcher's order.
  local _start_now; _start_now=$(_tasks_start_now_sql tasks.)
  if [[ -n "$assignee" ]]; then
    where+=" AND assignee=$(sqlq "$assignee")"
    (( recurring )) || order="ORDER BY CASE WHEN ${_start_now} THEN 0 ELSE 1 END, CASE WHEN ${_start_now} THEN id ELSE 0 END, ${order#ORDER BY }"
  fi
  # DIVE-484: scope to one project by key (case-insensitive).
  [[ -n "$project" ]] && where+=" AND project_key=$(sqlq "${project,,}")"
  local _sep="','"
  [[ -n "$not_assignee" ]] && where+=" AND COALESCE(assignee,'') NOT IN ('${not_assignee//,/$_sep}')"
  [[ -n "$limit" ]] && order="ORDER BY id DESC LIMIT ${limit}"
  # DIVE-3267/DIVE-3785: ONE evaluation of the gate rule, at function scope, used
  # by the --gated filter, the human gate column and the --json booleans alike.
  # Declared here rather than inside the JSON branch (where it used to live)
  # because the human branch now needs it too, and a second copy in that branch
  # is precisely the failure the helpers' contract exists to prevent.
  local _gate_open _gate_human
  _gate_open=$(_task_gate_open_pred); _gate_human=$(_task_human_gate_pred)
  if [[ -n "$gated" ]]; then
    (( recurring )) && fail "$E_USAGE" "--gated does not apply to --recurring (a template holds no gate; its INSTANCES do)"
    case "$gated" in
      any)   where+=" AND ( ${_gate_open} )" ;;
      human) where+=" AND ( ${_gate_open} ) AND ( ${_gate_human} )" ;;
      agent) where+=" AND ( ${_gate_open} ) AND NOT ( ${_gate_human} )" ;;
      *)     fail "$E_VALIDATION" "bad --gated value '$gated' (any|human|agent; bare --gated means any)" ;;
    esac
    # A gate on a done/cancelled row is not live by the predicate above, so the
    # default open-queue filter is not what makes this correct — but --status=done
    # plus --gated would otherwise read as a supported combination that always
    # returns nothing. Say so instead of returning a silent empty board.
    [[ "$status" == "done" || "$status" == "cancelled" ]] && \
      fail "$E_USAGE" "--gated and --status=$status are mutually exclusive: closing a row retires its gate, so no closed row has a live one (try '5dive task gate-history <id>')"
  fi
  # DIVE-4558: the per-row DISPATCH REASON, carried in the JSON projection.
  #
  # THE DEFECT THIS CLOSES. lodar read a board of 53 rows, saw "hold" and
  # "(unassigned)" on 41 of them, and could not tell a row nobody will ever pick
  # up from a row waiting its turn. `task doctor` knew the difference and this
  # projection did not, so every consumer of it - the dashboard board included,
  # whose /tasks/snapshot route is a pass-through of this very command - rendered
  # the two identically. The fix is to carry doctor's OWN classification here,
  # not to re-derive a second rule in the consumer.
  #
  # ALWAYS PRESENT, NEVER CONDITIONAL. `dispatch_reason`/`dispatch_fix` are
  # normalised to an explicit null on a healthy row rather than left absent: a
  # projection whose SHAPE changes with its data cannot tell a reader "no
  # undispatchable rows" from "this view does not report dispatch", which is the
  # DIVE-3785 rule for the human board and the DIVE-2777 trap for this one
  # (dbfmt -json drops null-valued keys, and a reader cannot distinguish that
  # from a field that was never added).
  #
  # COST, MEASURED BEFORE IT WAS MADE UNCONDITIONAL (2026-09-15, this host, 180
  # rows / 16 seats): the lane scan is SET-BASED - one `jq` per DISTINCT seat on
  # the board, 223ms - against an 8.7s `task ls --all --json` baseline, i.e.
  # 2.6%. A per-ROW `_task_doctor_lane_wakeable` would have been ~180 jq calls
  # and is the shape this deliberately does not use. That measurement is why
  # there is no opt-in flag here: a flag the dashboard route forgets to pass
  # reproduces the filed defect silently.
  #
  # DEGRADES: with doctor.sh unloaded or the roster unreadable the lane arms are
  # omitted and the four roster-free classes still classify. Never refuses.
  local _dispatch_case="NULL"
  if (( ! recurring )); then
    if declare -F _task_doctor_lane_sets >/dev/null 2>&1; then
      _task_doctor_lane_sets
      _dispatch_case=$(_task_doctor_reason_case_sql "$_TASK_DOCTOR_BAD_LANES" "$_TASK_DOCTOR_BAD_GRADERS" 1)
    elif declare -F _task_doctor_reason_case_sql >/dev/null 2>&1; then
      _dispatch_case=$(_task_doctor_reason_case_sql "" "" 1)
    fi
    [[ "$_dispatch_case" == "NULL" ]] || _dispatch_case="CASE WHEN kind='standard' AND status IN ('todo','in_progress','blocked') THEN (${_dispatch_case}) END"
  fi

  if (( JSON_MODE )); then
    local rows
    # DIVE-3267: `needs_human` is the CLI's own verdict — "this gate is waiting on a
    # HUMAN" — exported as a computed boolean so a consumer partitions on the answer
    # instead of rebuilding the rule. Both predicates come from the single-source
    # helpers above `cmd_task_inbox`; see the contract there before touching either.
    # NOT a second call to `task inbox --json`: two calls are two snapshots with a
    # window between them, and a gate answered in that window lands a row in neither
    # section or in both. One query, one evaluation, one truth.
    # DIVE-583: emit project_key natively so the dashboard keys off a real field
    # (join name/prefix/lead from `project ls`) instead of deriving project from
    # the ident prefix client-side (fragile; couples to naming + the id≠ident bug).
    # DIVE-1347: emit gate_live — the canonical "still-answerable human gate"
    # flag, IDENTICAL to the `task inbox` predicate (need_type set, not yet
    # answered, task still open). Consumers/dashboards MUST count/filter on this,
    # never raw `need_type != null` (which retains a STALE type after a gate is
    # consumed or the task is re-blocked on a dependency, over-reporting the inbox).
    # INST-2: emit verify_unavailable — the canonical "no independent verifier
    # available" flag (verifier-by-default no-opped in a solo org). True only while
    # the mark stands AND no verifier has since been assigned; the dashboard renders
    # it as an "Unverified" badge.
    # DIVE-2777: emit handoff_delivered_at and handoff_rejected_at. They were
    # ABSENT from this projection, not nulled — a distinction with no difference to
    # a consumer (`r.get('handoff_delivered_at')` is None either way) and all the
    # difference to the fix: include the fields, do not repair a write. `task show
    # --json` already returned them correctly and matched sqlite the whole time, so
    # the two surfaces disagreed and the list one was the one people reached for
    # first. It cost a real wrong answer: DIVE-2207 was read off this list as never
    # re-delivered when the DB had it delivered at 2026-08-04 17:40:13.
    #
    # TWO fields, not three. `handoff_ack_at` is already here and works; it merely
    # reads absent on rows whose value is NULL, because this projection drops
    # null-valued keys generally. That is also why the trap took three hands: you
    # cannot tell "omitted by the serializer" from "null in the DB" by looking at a
    # row whose value is null, and every row anyone reached for first was null
    # here. Only a row with a NON-NULL clock discriminates — which is what the
    # regression test asserts against (tests/task_reject_trace_unit.sh, arm C).
    # gate_pinged_at: the gate's last CONFIRMED delivery receipt (and the re-nag
    # throttle), ABSENT from this projection and from `task inbox --json` while
    # `task show --json` carried it — the DIVE-2777 shape again, on the column
    # that answers "was this human ever pinged". A reader filtering `ls`/`inbox`
    # got null on every gated row, and null is indistinguishable from "never
    # pinged"; one such read produced a board-wide false "no gate was ever
    # delivered" that two seats acted on. Same column, same query, so the three
    # surfaces cannot disagree. Still absent on a NULL row, like every column here.
    # NB: no inline SQL `--` comments in this string —
    # dbfmt flattens newlines, so a `--` would comment out the rest of the query.
    # DIVE-8692: a loop's self-improving switch and its current score (the
    # score of the last run on its kept text), for the app's Tasks screens.
    # DIVE-9121: failure_pause {failed, why, paused_at} on a job that paused
    # itself after failing runs (only while its template is still parked).
    # DIVE-9171: found_nothing {runs, told, since} once a loop closed empty twice
    # in a row (cleared by its next run with something in it); healing = the
    # per-loop self-healing switch (on unless turned off).
    # DIVE-9554: ab {on, scored, testing:{runs, of}|null, last:{kept, a_avg, b_avg}|null}:
    # the "test changes before keeping them" switch, whether the loop has a number
    # to score by, the running test, and the last result (no instruction texts).
    local _ri_cols="" _ri_jq="."
    if (( recurring )); then
      _ri_cols=", CASE WHEN (SELECT value FROM task_prefs WHERE key='loop.improve.'||tasks.ident)='on' THEN 1 ELSE 0 END AS self_improving, (SELECT json_extract(value,'\$.kept_score') FROM task_prefs WHERE key='loop.improve.state.'||tasks.ident AND json_valid(value)) AS score, CASE WHEN tasks.parked_at IS NOT NULL THEN (SELECT value FROM task_prefs WHERE key='loop.fails.'||tasks.ident AND json_valid(value) AND json_extract(value,'\$.paused_at') IS NOT NULL) END AS failure_pause, (SELECT value FROM task_prefs WHERE key='loop.empty.'||tasks.ident AND json_valid(value) AND json_extract(value,'\$.n') >= 2) AS found_nothing, CASE WHEN (SELECT value FROM task_prefs WHERE key='loop.heal.'||tasks.ident)='off' THEN 0 ELSE 1 END AS healing, (SELECT json_object('on', json_extract(value,'\$.on'), 'runs', json_array_length(value,'\$.trial.runs'), 'n', json_extract(value,'\$.trial.n'), 'kept', json_extract(value,'\$.history[#-1].kept'), 'a_avg', json_extract(value,'\$.history[#-1].a_avg'), 'b_avg', json_extract(value,'\$.history[#-1].b_avg')) FROM task_prefs WHERE key='loop.ab.'||tasks.ident AND json_valid(value)) AS ab_state, CASE WHEN EXISTS (SELECT 1 FROM task_prefs WHERE key='loop.outcome.'||tasks.ident) THEN 1 ELSE 0 END AS ab_scored"
      _ri_jq='map(.self_improving = (.self_improving == 1) | .score = (.score // null) | .failure_pause = (if .failure_pause then (.failure_pause | fromjson | {failed: .n, why, paused_at}) else null end) | .found_nothing = (if .found_nothing then (.found_nothing | fromjson | {runs: .n, told: (.told // false), since: .last_at}) else null end) | .healing = (.healing == 1) | .ab = ((if .ab_state then (.ab_state | fromjson) else {} end) as $a | {on: ($a.on == 1 or $a.on == true), scored: (.ab_scored == 1), testing: (if $a.n then {runs: ($a.runs // 0), of: ($a.n * 2)} else null end), last: (if $a.kept then {kept: $a.kept, a_avg: $a.a_avg, b_avg: $a.b_avg} else null end)}) | del(.ab_state, .ab_scored))'
    fi
    local _text_cols="body, result, "
    case "$no_body" in 1) _text_cols="" ;; 2) _text_cols="result, " ;; esac
    rows=$(dbfmt -json "SELECT id, ident, title, status, priority, assignee, asked_by, created_by, parent_id, created_at, done_at, ${_text_cols}delivery_ref, merge_owner, merge_hold_reason, need_type, ask, need_options, recommend, precedent_ref, precedent_kind, need_answer, need_answered_at, need_answered_by, need_answered_relay, need_answered_tap_uid, need_expires_at, need_quote, need_quote_file, gate_pinged_at, $(_task_ask_id_sql) AS ask_id, tier, gate_mode, kind, schedule, schedule_tz, last_fired_at, last_skipped_at, last_skip_reason, on_overlap, overlap_bound, parked_at, park_reason, wake_at, project_key, maker_agent, verifier, review_mode, model_pick, model_why, model_escalated_at, file_path, file_at,
             CASE WHEN maker_agent IS NOT NULL AND assignee=verifier AND status NOT IN ('done','cancelled')
                  THEN CASE WHEN handoff_ack_at IS NOT NULL THEN 'reviewing' ELSE 'delivered' END
                  ELSE NULL END AS handoff_state,
             handoff_ack_at, handoff_delivered_at, handoff_rejected_at,
             ${_dispatch_case} AS dispatch_reason,
             CASE WHEN ${_start_now} THEN 1 ELSE 0 END AS start_now,
             CASE WHEN ${_gate_open} THEN 1 ELSE 0 END AS gate_live,
             CASE WHEN ${_gate_open} AND ( ${_gate_human} ) THEN 1 ELSE 0 END AS needs_human,
             CASE WHEN verify_unavailable = 1 AND verifier IS NULL AND status NOT IN ('done','cancelled') THEN 1 ELSE 0 END AS verify_unavailable,
             CASE WHEN kind='recurring' THEN CASE WHEN COALESCE(on_overlap,'skip')='spawn' THEN (SELECT CASE WHEN COUNT(*) >= COALESCE(tasks.overlap_bound, ${TASKS_OVERLAP_BOUND_DEFAULT:-3}) THEN 'bound '||COUNT(*)||'/'||COALESCE(tasks.overlap_bound, ${TASKS_OVERLAP_BOUND_DEFAULT:-3}) ELSE NULL END FROM tasks i WHERE i.from_template_id=tasks.id AND i.status NOT IN ('done','cancelled')) ELSE (SELECT i.ident FROM tasks i WHERE i.from_template_id=tasks.id AND i.status NOT IN ('done','cancelled') ORDER BY i.id LIMIT 1) END ELSE NULL END AS blocked_by${_ri_cols}
           FROM tasks WHERE ${where} ${order};")
    [[ -n "$rows" ]] || rows="[]"
    # Feed rows via stdin, not --argjson: a big board (179+ tasks w/ bodies)
    # blows past MAX_ARG_STRLEN (128K per argv string) -> execve E2BIG
    # ("Argument list too long"). stdin has no such cap. (DIVE-222)
    # The remedy text comes from `_task_doctor_explain` - the SAME table the
    # report prints - built once into a jq lookup, never restated in SQL. A
    # second copy of this prose is how a surface comes to promise a verb the
    # report does not (DIVE-3784's filed symptom, one layer up).
    local _fixmap='{}'
    if declare -F _task_doctor_explain >/dev/null 2>&1; then
      _fixmap=$(jq -cn \
        --arg na "$(_task_doctor_explain no-anchor)" \
        --arg se "$(_task_doctor_explain stale-edge)" \
        --arg wp "$(_task_doctor_explain wake-passed)" \
        --arg pn "$(_task_doctor_explain park-no-wake)" \
        --arg dl "$(_task_doctor_explain dead-lane)" \
        --arg dv "$(_task_doctor_explain dead-verifier)" \
        --arg un "$(_task_doctor_explain unassigned-no-coordinator)" \
        --arg gh "$(_task_doctor_explain graded-merge-held)" \
        --arg cv "$(_task_doctor_explain claim-outlived-verdict)" \
        '{"no-anchor":$na,"stale-edge":$se,"wake-passed":$wp,"park-no-wake":$pn,
          "dead-lane":$dl,"dead-verifier":$dv,"unassigned-no-coordinator":$un,
          "graded-merge-held":$gh,"claim-outlived-verdict":$cv}')
    fi
    # DIVE-9565: the Auto model line is ALWAYS three keys (null = a Manual seat
    # ran it, or an old CLI), so the app can tell "no pick" from "not emitted".
    local _dispatch_jq='map(.dispatch_reason = (.dispatch_reason // null) | .start_now = (.start_now == 1)
                            | .model_pick = (.model_pick // null) | .model_why = (.model_why // null)
                            | .model_escalated_at = (.model_escalated_at // null)
                            | .asked_by = (.asked_by // null)
                            | .file_path = (.file_path // null) | .file_at = (.file_at // null)
                            | .dispatch_fix = (if .dispatch_reason == null then null
                                               else ($fix[.dispatch_reason] // "undispatchable") end))'
    printf '%s' "$rows" | jq -c --argjson fix "$_fixmap" "{ok:true, data:{tasks:(. | ${_dispatch_jq} | ${_ri_jq})}}"
  elif (( recurring )); then
    # DIVE-2237: last_fired alone cannot distinguish SUPPRESSED from BROKEN.
    # last_skipped names the last tick the materializer found this template due
    # and declined (skip-if-open); blocked_by names the open instance doing the
    # blocking, so the fix is one `task done` away and the reader does not have
    # to go find it. blocked_by is derived live from the same predicate the
    # materializer dedups on, so this listing cannot tell a different story than
    # the scheduler (the DIVE-2055 rule for this table).
    #
    # DIVE-2272: that rule is why blocked_by is now POLICY-AWARE rather than "is
    # there any open instance". On an on_overlap='spawn' template an open instance
    # does NOT block — the next slot fires anyway — so printing its ident under a
    # column named blocked_by would send a reader to close a row that is
    # suppressing nothing, the same wasted trip DIVE-2273's forged last_skipped_at
    # sends them on. A spawn template reads '-' until it is AT its bound, and then
    # reads 'bound N/B', because that is the point at which the scheduler really
    # does start skipping. The expression reproduces the materializer's own branch,
    # including the same default bound (TASKS_OVERLAP_BOUND_DEFAULT), so the two
    # cannot drift.
    #
    # DIVE-5364: a slot the PACING FLOOR held has no instance to name, so when
    # no instance blocks and the latest skip (newer than the latest fire) was a
    # pace hold, blocked_by prints that hold — `pace soft on mark` — instead of
    # '-'. Before this a team held for a whole day read as healthy here.
    dbfmt -box "SELECT ident, status, CASE WHEN schedule IS NULL THEN '-' ELSE schedule||' ('||COALESCE(NULLIF(schedule_tz,''),'UTC')||')' END AS schedule, COALESCE(assignee,'-') AS assignee, COALESCE(last_fired_at,'never') AS last_fired, COALESCE(last_skipped_at,'-') AS last_skipped, COALESCE(CASE WHEN kind='recurring' THEN CASE WHEN COALESCE(on_overlap,'skip')='spawn' THEN (SELECT CASE WHEN COUNT(*) >= COALESCE(tasks.overlap_bound, ${TASKS_OVERLAP_BOUND_DEFAULT:-3}) THEN 'bound '||COUNT(*)||'/'||COALESCE(tasks.overlap_bound, ${TASKS_OVERLAP_BOUND_DEFAULT:-3}) ELSE NULL END FROM tasks i WHERE i.from_template_id=tasks.id AND i.status NOT IN ('done','cancelled')) ELSE (SELECT i.ident FROM tasks i WHERE i.from_template_id=tasks.id AND i.status NOT IN ('done','cancelled') ORDER BY i.id LIMIT 1) END ELSE NULL END,CASE WHEN kind='recurring' AND last_skip_reason LIKE 'pace %' AND last_skipped_at >= COALESCE(last_fired_at,'') THEN CASE WHEN instr(last_skip_reason,' | ') > 0 THEN substr(last_skip_reason,1,instr(last_skip_reason,' | ')-1) ELSE last_skip_reason END END,'-') AS blocked_by, COALESCE(on_overlap,'skip') AS on_overlap, title FROM tasks WHERE ${where} ${order};"
  else
    # DIVE-2316: the binding audit is a list question — "which closed rows have
    # no pointer?"  Show the column whenever closed rows were requested, and
    # render the missing value explicitly instead of turning it into another
    # invisible blank.  The default open queue stays compact.
    # DIVE-3785: the gate column, ALWAYS present on the human board (`-` is a
    # real value). Conditional columns were considered and rejected — a listing
    # whose shape changes with its data is the same class of defect as the
    # gate-history key set fixed in this row: the reader cannot tell "no gated
    # rows" from "this view does not report gates".
    local _gate_cell; _gate_cell=$(_task_gate_cell_sql)
    if [[ "$status" == "done" || $all -eq 1 ]]; then
      # DIVE-3098: the audit view renders graded-and-waiting the same way as the
      # compact one. Two branches, one predicate — if only the default view knew,
      # `--all` would still paint the row `todo` and the reader who went looking for
      # detail would get the LESS accurate answer.
      dbfmt -box "SELECT ident,
             CASE WHEN ${_TASKS_TFV_SQL}
                  THEN 'graded->merge:'||$(_tasks_merge_owner_sql)
                  -- DIVE-4654: and once the merge has LANDED the row is owed a
                  -- CLOSE, not a merge. Without this cell a row whose pull
                  -- request is on the target branch paints plain 'todo' again the
                  -- moment the landing is recorded, which is the same silence
                  -- DIVE-3098 removed one stage earlier: the reader cannot tell
                  -- it from work nobody has started. Names the ASSIGNEE, because
                  -- the close is the assignee's act and the merge owner has
                  -- nothing left to do on it.
                  WHEN (${_TASKS_MERGE_LANDED_SQL}) AND status NOT IN ('done','cancelled')
                  THEN 'merged->close:'||COALESCE(NULLIF(assignee,''),'?')
                  WHEN ${_start_now} THEN 'todo (start now)'
                  ELSE status END AS status,
             ${_gate_cell} AS gate,
             priority, COALESCE(assignee,'-') AS assignee, COALESCE(NULLIF(delivery_ref,''),'absent') AS delivery_ref,
             COALESCE(NULLIF(review_mode,''),'-') AS review, title FROM tasks WHERE ${where} ${order};"
    else
      # DIVE-3098: a graded-and-waiting row must not read as todo/blocked/in_progress
      # to the eye, and the render must name who owes the MERGE - the maker or ship
      # approver, never the verifier, who has already finished. Folded into the status
      # cell rather than a new column so the compact board stays compact.
      dbfmt -box "SELECT ident,
             CASE WHEN ${_TASKS_TFV_SQL}
                  THEN 'graded->merge:'||$(_tasks_merge_owner_sql)
                  -- DIVE-4654: and once the merge has LANDED the row is owed a
                  -- CLOSE, not a merge. Without this cell a row whose pull
                  -- request is on the target branch paints plain 'todo' again the
                  -- moment the landing is recorded, which is the same silence
                  -- DIVE-3098 removed one stage earlier: the reader cannot tell
                  -- it from work nobody has started. Names the ASSIGNEE, because
                  -- the close is the assignee's act and the merge owner has
                  -- nothing left to do on it.
                  WHEN (${_TASKS_MERGE_LANDED_SQL}) AND status NOT IN ('done','cancelled')
                  THEN 'merged->close:'||COALESCE(NULLIF(assignee,''),'?')
                  WHEN ${_start_now} THEN 'todo (start now)'
                  ELSE status END AS status,
             ${_gate_cell} AS gate,
             priority, COALESCE(assignee,'-') AS assignee,
             COALESCE(NULLIF(review_mode,''),'-') AS review, title FROM tasks WHERE ${where} ${order};"
    fi
    # DIVE-3366 acceptance 3: the skew belongs ON THE BOARD, under the queue,
    # because that is where the routing decision is actually made — a number in a
    # digest nobody reads at filing time is why lodar had to raise this by hand
    # three times in one day. Suppressed under --assignee/--mine: a single-lane
    # view is not a routing view, and a note about two other seats there is noise.
    # Human path only; the --json branch returns above and its consumers must not
    # find a new advisory in their payload.
    [[ -n "$assignee" ]] || _task_role_skew_note
  fi
}

cmd_task_show() {
  tasks_db_init
  # DIVE-3388: --no-body strips the (often multi-KB) body+result from both the
  # JSON and text renderings, for callers that want the row's state/gates without
  # pulling the full text into context. Same opt-in-cost rule as `task ls`.
  local no_body=0
  local -a pos=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --no-body) no_body=1 ;;
      -*)        fail "$E_USAGE" "unknown flag: $1" ;;
      *)         pos+=("$1") ;;
    esac
    shift
  done
  [[ ${#pos[@]} -gt 0 ]] || fail "$E_USAGE" "usage: 5dive task show <id|TASK-N> [--no-body]"
  resolve_task_id "${pos[0]}"; local id="$RESOLVED_TASK_ID"
  if (( JSON_MODE )); then
    local task subs deps previous_gates
    # DIVE-3340 iter2 (main2): export the VERDICTS here too. `SELECT *` returns
    # only stored columns, so `gate_live`/`needs_human` — which `task ls --json`
    # has computed since DIVE-1347/DIVE-3267 — read NULL on this surface. A
    # consumer that reaches for `show` (the telegram plugin's task-detail view
    # does) therefore has no verdict available and rebuilds the rule from the
    # raw inputs, which is precisely the DIVE-3224/DIVE-3267 conflation those
    # fields exist to end. Same two single-source predicates, evaluated in the
    # same query as the row, so the two surfaces cannot disagree.
    # DIVE-4949: `human_owner_name` is the display name of the human `human_owner`
    # names (DIVE-3342). `human_owner` is only an id, and a reader that wants a
    # name would otherwise have to fetch `human ls` and join it itself. NULL, and
    # so absent from the JSON, when there is no owner or the human has no name.
    local _gate_open _gate_human
    _gate_open=$(_task_gate_open_pred); _gate_human=$(_task_human_gate_pred)
    # DIVE-3785: `gate` carries the states the two booleans cannot — an answered
    # gate, and an answered gate whose CARD was retired by park (which clears the
    # live need_* columns, so a machine reader sees a row that looks ungated and
    # gate_live=0 is a true but useless answer). One string, same helper the human
    # header uses, so the two renders cannot diverge.
    task=$(dbfmt -json "SELECT *,
             CASE WHEN ${_gate_open} THEN 1 ELSE 0 END AS gate_live,
             CASE WHEN ${_gate_open} AND ( ${_gate_human} ) THEN 1 ELSE 0 END AS needs_human,
             $(_task_gate_header_sql) AS gate,
             $(_task_ask_id_sql) AS ask_id,
             (SELECT NULLIF(h.display_name,'') FROM humans h WHERE h.id=tasks.human_owner) AS human_owner_name
           FROM tasks WHERE id=${id};")
    subs=$(dbfmt -json "SELECT id,ident,title,status FROM tasks WHERE parent_id=${id} ORDER BY id;")
    deps=$(dbfmt -json "SELECT t.id,t.ident,t.title,t.status FROM task_deps d JOIN tasks t ON t.id=d.blocked_by WHERE d.task_id=${id} ORDER BY t.id;")
    previous_gates=$(_gate_history_summary_json "$id")
    [[ -n "$subs" ]] || subs="[]"
    [[ -n "$deps" ]] || deps="[]"
    [[ -n "$task" ]] || task="[]"
    [[ -n "$previous_gates" ]] || previous_gates="[]"
    # DIVE-4419: the four JSON values go to jq on STDIN, never through argv.
    # `--argjson t "$task"` handed the whole row — body + result + ask — to
    # execve as ONE argument, and Linux caps a single argv entry at
    # MAX_ARG_STRLEN (131072 bytes; not tunable, and not the ARG_MAX total).
    # Past that, exec fails E2BIG, bash reports rc=126, jq prints "Argument list
    # too long" on stderr and NO JSON envelope is emitted — so every machine
    # consumer of this surface (the Telegram gate tap, /inbox, the dashboard row
    # fetch, the `task answer` re-render) died on a row whose only sin was that
    # agents had written a lot on it. Measured on row 4542: body 116,368 +
    # result 24,432 -> rc=126 for every reader, including lodar's tap on a live
    # tier-2 gate, until the body was archived to a file by hand.
    # A pipe has no such cap. `jq -s` slurps the stream into one array; the
    # printf order IS the contract — row, subtasks, blocked_by, previous_gates.
    # DIVE-8362: tell_me_by/told_at are ALWAYS keys. dbfmt drops null-valued
    # keys (DIVE-1610), so an unarmed --tell-me read as a missing field and a
    # support read of a box could not tell "nobody is woken" from "not emitted".
    # DIVE-9565: the Auto model pick is always keys too (null = Manual / old CLI).
    local _show_tmq='(.[0][0] | .tell_me_by = (.tell_me_by // null) | .told_at = (.told_at // null)
                       | .model_pick = (.model_pick // null) | .model_why = (.model_why // null)
                       | .model_escalated_at = (.model_escalated_at // null)
                       | .asked_by = (.asked_by // null)
                       | .file_path = (.file_path // null) | .file_at = (.file_at // null))'
    local _show_filter="{ok:true, data:{task:${_show_tmq}, subtasks:.[1], blocked_by:.[2], previous_gates:.[3]}}"
    (( no_body )) && _show_filter="{ok:true, data:{task:(${_show_tmq} | del(.body, .result)), subtasks:.[1], blocked_by:.[2], previous_gates:.[3]}}"
    printf '%s\n%s\n%s\n%s\n' "$task" "$subs" "$deps" "$previous_gates" \
      | jq -cs "$_show_filter"
  else
    # DIVE-3785: gate state sits IMMEDIATELY AFTER `status`, because `status`
    # alone cannot answer the question the board is most often asked — "what is
    # waiting on a person". `blocked` is printed identically whether a human owes
    # an answer, an agent seat owes one, or nothing is owed at all, and the only
    # place that distinction lived was the `human gate:` block at the TAIL of this
    # record, below the body. Two costly misreads came out of that in one week,
    # one in each direction (see _task_gate_header_sql). The tail block still
    # carries the full ask; this line is what makes it unmissable, and it is the
    # ONLY place an answered-then-parked gate is visible at all, since park clears
    # the live columns and the tail block then renders nothing.
    local _gate_hdr; _gate_hdr=$(_task_gate_header_sql)
    # DIVE-2316: delivery_ref is an enforcement input, so omission here made a
    # missing binding indistinguishable from a presenter that never read it.
    # Keep the field present in both states; "absent" is the observable value.
    # DIVE-3251: first_started_at sits next to started_at because the whole point
    # of the split is that a reader can tell "reclaimed after real work" from
    # "never started" FROM THE BOARD ALONE. A fix that records the first start but
    # does not surface it here does not satisfy that.
    # DIVE-10646: a parked row's wait, in one line right under `gate` (where a
    # reader looks to ask "what is this row waiting on"). Without it a timed wait
    # reads exactly like a stuck `blocked` row (one box: 29 of 57 blocked rows
    # were parked). Only a parked row's record goes through the insert, so every
    # other row's output is the untouched dbfmt stream, byte for byte.
    local _show_park; _show_park=$(db "SELECT CASE WHEN parked_at IS NOT NULL AND status NOT IN ('done','cancelled') THEN CASE WHEN wake_at IS NOT NULL THEN 'until '||wake_at||' UTC' ELSE 'until unparked (no wake time)' END||' — '||COALESCE(NULLIF(park_reason,''),'no reason recorded') ELSE '' END FROM tasks WHERE id=${id};" 2>/dev/null || printf '')
    _show_park_ins() {
      if [[ -n "$_show_park" ]]; then
        PARK_LINE=$(printf '%16s = %s' parked "$_show_park") awk '{print} !d && /^ *gate = / {print ENVIRON["PARK_LINE"]; d=1}'
      else
        cat
      fi
    }
    if (( no_body )); then
      dbfmt -line "SELECT ident, title, status, ${_gate_hdr} AS gate, priority, assignee, created_by, parent_id, created_at, first_started_at, started_at, done_at, COALESCE(NULLIF(delivery_ref,''),'absent') AS delivery_ref, CASE WHEN (${_TASKS_MERGE_LANDED_SQL}) THEN 'none — MERGED ON THE FORGE as '||substr(COALESCE(NULLIF(merge_landed_sha,''),'an unrecorded sha'),1,12)||', recorded '||merge_landed_at||' by '||COALESCE(NULLIF(merge_landed_by,''),'?')||'; this row is owed a CLOSE' WHEN (${_TASKS_MERGE_DECLINED_SQL}) THEN 'none — MERGE DECLINED '||merge_declined_at||' by '||COALESCE(NULLIF(merge_declined_by,''),'?')||': '||COALESCE(NULLIF(merge_declined_reason,''),'no reason recorded')||'; NO LANDING WAS ASSERTED — this pull request is not the one that will land, and re-pointing the binding puts the row back in the merging stage' WHEN COALESCE(merge_owner,'')='' THEN '-' ELSE merge_owner||' ('||COALESCE(NULLIF(merge_hold_reason,''),'no reason recorded')||')' END AS merge_owner FROM tasks WHERE id=${id};" | _show_park_ins
    else
      dbfmt -line "SELECT ident, title, status, ${_gate_hdr} AS gate, priority, assignee, created_by, parent_id, created_at, first_started_at, started_at, done_at, COALESCE(NULLIF(delivery_ref,''),'absent') AS delivery_ref, CASE WHEN (${_TASKS_MERGE_LANDED_SQL}) THEN 'none — MERGED ON THE FORGE as '||substr(COALESCE(NULLIF(merge_landed_sha,''),'an unrecorded sha'),1,12)||', recorded '||merge_landed_at||' by '||COALESCE(NULLIF(merge_landed_by,''),'?')||'; this row is owed a CLOSE' WHEN (${_TASKS_MERGE_DECLINED_SQL}) THEN 'none — MERGE DECLINED '||merge_declined_at||' by '||COALESCE(NULLIF(merge_declined_by,''),'?')||': '||COALESCE(NULLIF(merge_declined_reason,''),'no reason recorded')||'; NO LANDING WAS ASSERTED — this pull request is not the one that will land, and re-pointing the binding puts the row back in the merging stage' WHEN COALESCE(merge_owner,'')='' THEN '-' ELSE merge_owner||' ('||COALESCE(NULLIF(merge_hold_reason,''),'no reason recorded')||')' END AS merge_owner, body, result FROM tasks WHERE id=${id};" | _show_park_ins
    fi
    # DIVE-5913: a recurring template's schedule and the zone it fires in. A
    # template with no zone (filed before the column) prints UTC, which is what
    # it fires in. Standard rows print nothing, so their output is unchanged.
    local _show_sched; _show_sched=$(db "SELECT CASE WHEN kind='recurring' AND schedule IS NOT NULL THEN schedule||' ('||COALESCE(NULLIF(schedule_tz,''),'UTC')||')' ELSE '' END FROM tasks WHERE id=${id};" 2>/dev/null || printf '')
    [[ -n "$_show_sched" ]] && printf '%16s = %s\n' schedule "$_show_sched"
    # DIVE-10646: a template's last fire, and its last skip when that skip is
    # the newer of the two, with the skip's first clause — the same predicate and
    # the same clause `task ls --recurring` prints, so the two cannot disagree. A
    # lead read a daily template here, saw a healthy schedule, and found three
    # paced-out runs two days late; only --json carried them. Templates only.
    if [[ -n "$_show_sched" ]]; then
      local _show_lf _show_ls
      _show_lf=$(db "SELECT COALESCE(last_fired_at||' UTC','never') FROM tasks WHERE id=${id};" 2>/dev/null || printf '')
      [[ -n "$_show_lf" ]] && printf '%16s = %s\n' last_fired "$_show_lf"
      _show_ls=$(db "SELECT CASE WHEN last_skipped_at IS NOT NULL AND last_skipped_at >= COALESCE(last_fired_at,'') THEN last_skipped_at||' UTC — '||COALESCE(CASE WHEN instr(last_skip_reason,' | ') > 0 THEN substr(last_skip_reason,1,instr(last_skip_reason,' | ')-1) ELSE NULLIF(last_skip_reason,'') END,'no reason recorded') ELSE '' END FROM tasks WHERE id=${id};" 2>/dev/null || printf '')
      [[ -n "$_show_ls" ]] && printf '%16s = %s\n' last_skipped "$_show_ls"
    fi
    # DIVE-8362: whether closing this row wakes anyone. A lead that routed its
    # owner's ask and armed nothing is the "results only when asked" defect, so
    # the unarmed state is printed too, with the one command that arms it.
    local _show_tm _show_told _show_ident
    _show_tm=$(db "SELECT COALESCE(tell_me_by,'') FROM tasks WHERE id=${id};" 2>/dev/null || printf '')
    _show_told=$(db "SELECT COALESCE(told_at,'') FROM tasks WHERE id=${id};" 2>/dev/null || printf '')
    _show_ident=$(db "SELECT ident FROM tasks WHERE id=${id};" 2>/dev/null || printf '%s' "${pos[0]}")
    if [[ -n "$_show_tm" ]]; then
      printf '%16s = %s is woken once when it closes%s\n' tell_me_by "$_show_tm" "${_show_told:+ (told ${_show_told})}"
    else
      printf '%16s = nobody is woken when it closes (arm: 5dive task watch %s)\n' tell_me_by "${_show_ident:-${pos[0]}}"
    fi
    # DIVE-9565: on an Auto seat, which model ran this row and why, in one line.
    # Printed only when set, so a Manual seat's show output is unchanged.
    local _show_mp _show_mw
    IFS=$'\t' read -r _show_mp _show_mw < <(db "SELECT COALESCE(model_pick,'')||char(9)||COALESCE(model_why,'') FROM tasks WHERE id=${id};" 2>/dev/null || printf '\t') || true
    [[ -n "$_show_mp" ]] && printf '%16s = %s · %s\n' model "$(_task_model_label "$_show_mp")" "${_show_mw:-no reason recorded}"
    # DIVE-11021: the step's latest output file (`task file`), printed only when set.
    local _show_fp _show_fa
    IFS=$'\t' read -r _show_fp _show_fa < <(db "SELECT COALESCE(file_path,'')||char(9)||COALESCE(file_at,'') FROM tasks WHERE id=${id};" 2>/dev/null || printf '\t') || true
    [[ -n "$_show_fp" ]] && printf '%16s = %s · attached %s UTC (%s)\n' file "${_show_fp##*/}" "${_show_fa:-?}" "$_show_fp"
    # DIVE-4899: the companions bound beside delivery_ref, printed only when a
    # row has some — a single-PR row's show output is unchanged byte for byte.
    # DIVE-5348: the DERIVED set (companions + pull URLs in the result and the
    # body's "Delivered as"), and every pull request a seat dropped, with why.
    local _show_comp=""
    declare -F _task_bound_pr_refs >/dev/null 2>&1 && _show_comp=$(_task_bound_pr_refs "$id" | paste -sd' ' -)
    [[ -n "$_show_comp" ]] && printf '     also bound = %s   (every bound pull request must merge before this row closes — DIVE-4899)\n' "$_show_comp"
    local _show_unb _show_l _su_url _su_why _su_who _su_at; _show_unb=$(db "SELECT COALESCE(delivery_unbound,'') FROM tasks WHERE id=${id};" 2>/dev/null || printf '')
    while IFS= read -r _show_l; do
      [[ -n "$_show_l" ]] || continue
      IFS=$'\t' read -r _su_url _su_why _su_who _su_at <<<"$_show_l"
      printf '        unbound = %s — %s (by %s, %s; DIVE-5348)\n' "$_su_url" "${_su_why:-no reason recorded}" "${_su_who:-?}" "${_su_at:-?}"
    done <<<"$_show_unb"
    # DIVE-1064: surface the creator's isolation tier (read-time from the
    # registry, no schema change) so a reader/agent can down-trust a task filed
    # by a lower-privilege peer.
    #
    # DIVE-2213: this used to print the line ONLY when the lookup came back
    # non-empty, over a lookup whose stderr went to /dev/null — so an unreadable
    # registry, a jq failure and a creator who genuinely has no tier all rendered
    # as the line simply not being there, and a reader could not tell "no tier"
    # from "not measured". Third instance of the DIVE-2210 shape (display-only;
    # the decision-site instance is cmd_heartbeat.sh's DIVE-1065 guard).
    #
    # The line is now ALWAYS printed, in three distinguishable states. That
    # changes `task show`'s human output shape for every task; checked first —
    # origin/main across 5dive-cli / api / app / plugins / mcp has no consumer of
    # this line other than the site emitting it, and the machine path is the
    # --json branch above, which never carried it.
    local _cb _ctier=""
    _cb=$(db "SELECT COALESCE(created_by,'') FROM tasks WHERE id=${id};")
    _ctier="$(agent_tier "$_cb")"
    case "$_ctier" in
      unknown:no-caller)    printf 'created_by_tier = none (no creator recorded)
' ;;
      unknown:unregistered) printf 'created_by_tier = none (creator is not a registered agent)
' ;;
      unknown:*)            printf 'created_by_tier = %s (NOT measured)
' "$_ctier" ;;
      *)                    printf 'created_by_tier = %s
' "$_ctier" ;;
    esac
    # DIVE-4337: THE BOARD'S THIRD STATE, WHICH THE BOARD CANNOT SEE.
    #
    # `merge_owner` above renders `graded->merge:<seat>` for a row whose PR is
    # QUEUED, for one the merge queue EJECTED unmerged, and for one nobody has
    # pressed — three world states, one label, and the pull request's own fields
    # are byte-identical across all three after an eviction (see _gate_mq_classify).
    # The stored columns cannot tell them apart because the transition happens at
    # GitHub and writes nothing back, so this is a LIVE read and has to be.
    #
    # FENCED, because `task show` is the most-called verb on the board and a
    # network read per call is not free: only a row that is actually painting
    # `graded->merge` (merge_owner set), still open, and carrying a delivery_ref.
    # `FIVE_TASK_SHOW_QUEUE=0` turns it off entirely. It prints in every state
    # including NOT MEASURED — an omitted line is how "we did not look" becomes
    # indistinguishable from "there is nothing there", which is the defect this
    # whole row is against.
    #
    # STATE-BLIND ON PURPOSE, and that is a decision (DIVE-4337 iteration 1).
    # This fence reads merge_owner + open row + a pull URL and nothing about the
    # pull request's own state, so it fires during the merged-but-not-yet-closed
    # window — 24 minutes on DIVE-4299. That window is the one where the owner
    # most needs an answer, so the fix is not to hide the line there: it is that
    # `_gate_mq_classify` reads `reason` and says MERGED, which renders as "it
    # landed, close the row". A reason-blind classifier would have said EJECTED
    # here, and fencing on PR state would only have hidden that bug instead of
    # removing it.
    if [[ "${FIVE_TASK_SHOW_QUEUE:-1}" != "0" ]] && declare -F _gate_pr_queue_state >/dev/null 2>&1; then
      local _mq_dref _mq_own _mq_st
      _mq_dref=$(db "SELECT COALESCE(delivery_ref,'') FROM tasks WHERE id=${id} AND COALESCE(merge_owner,'')<>'' AND status NOT IN ('done','cancelled');" 2>/dev/null || printf '')
      if [[ "$_mq_dref" == http*/pull/* ]]; then
        _mq_st=$(_gate_pr_queue_state "$_mq_dref" "$(_gate_gh_token 2>/dev/null || printf '')" "$(_gate_slug_from_url "$_mq_dref")")
        printf 'merge_queue = %s\n' "$(_gate_mq_note "$_mq_st")"
      fi
    fi
    _gate_history_show_summary "$id"
    # Human gate (only when set) — mirrors the conditional subtasks/blockers
    # blocks below so an ordinary task's `show` stays clean.
    local gate
    gate=$(db "SELECT 'type: '||need_type||
                      -- DIVE-2354: the ORDER, on the type line, because it changes
                      -- what the type MEANS. A gate whose mode is absent says so —
                      -- NULL is 'filed before the column existed', not 'before the
                      -- action', and printing a default here would invent the claim.
                      CASE WHEN gate_mode='confirm-after-send'
                           THEN '  mode: confirm-after-send (the action ALREADY HAPPENED — this asks for RATIFICATION, not prior approval)'
                           WHEN gate_mode IS NOT NULL THEN '  mode: '||gate_mode
                           ELSE '' END||
                      CASE WHEN tier IS NOT NULL THEN '  (tier '||tier||')' ELSE '' END||
                      CASE WHEN need_options IS NOT NULL THEN '  options: '||need_options ELSE '' END||
                      CASE WHEN recommend IS NOT NULL THEN x'0a'||'recommend: '||recommend ELSE '' END||
                      -- DIVE-2848: the audited exception to the keystroke cap, shown
                      -- next to the recommendation it overrode, because the pair is
                      -- the whole claim (I advised X and still needed a person).
                      CASE WHEN gate_rubber_stamp IS NOT NULL THEN x'0a'||'rubber-stamp-ok: '||gate_rubber_stamp ELSE '' END||
                      CASE WHEN precedent_ref IS NOT NULL
                           THEN x'0a'||'precedent: '||COALESCE((SELECT ident FROM tasks p WHERE p.id=tasks.precedent_ref),'#'||precedent_ref) ELSE '' END||
                      -- DIVE-2615: why this gate has this tier. Absent on rows filed
                      -- before this shipped, which is a real distinction and not a
                      -- rendering gap — see the NULL-vs-axis=none note in cmd_task_need.
                      CASE WHEN floor_provenance IS NOT NULL AND floor_provenance <> ''
                           THEN x'0a'||'tier set by: '||floor_provenance ELSE '' END||x'0a'||
                      'ask:  '||COALESCE(ask,'')||
                      -- DIVE-5465: the exact text being approved, whole. The ping
                      -- quotes it up to one phone screen and points HERE beyond that.
                      CASE WHEN need_quote IS NOT NULL AND need_quote <> ''
                           THEN x'0a'||'quote (the exact text being approved):'||x'0a'||need_quote||
                                CASE WHEN need_quote_file IS NOT NULL
                                     THEN x'0a'||'quote pinned to: '||need_quote_file||' (post from this copy; edited after filing = stale, re-ask)' ELSE '' END
                           ELSE '' END||
                      CASE WHEN need_answered_at IS NOT NULL
                           -- DIVE-2354: an answer on a confirm-after-send gate is a
                           -- RATIFICATION and must not read as a prior approval. The
                           -- stored value is unchanged (approved/denied); what the
                           -- record gains is the order the tap came in.
                           THEN x'0a'||'answer: '||CASE WHEN need_type='secret' THEN '(provided — loaded out-of-band)' ELSE COALESCE(need_answer,'') END||'  ('||need_answered_at||')'||
                                CASE WHEN gate_mode='confirm-after-send'
                                     THEN x'0a'||'        ↩︎ RATIFIED AFTER THE FACT — the action had already been taken when this was answered'
                                     ELSE '' END
                           ELSE x'0a'||'answer: — pending'||
                                CASE WHEN gate_mode='confirm-after-send'
                                     THEN ' (awaiting RATIFICATION of an action already taken)' ELSE '' END END
               FROM tasks WHERE id=${id} AND need_type IS NOT NULL;")
    [[ -n "$gate" ]] && { echo; echo "human gate:"; printf '%s\n' "$gate" | indent2; }
    # DIVE-4251: the verification policy in force for THIS row, and where it came
    # from. Printed unconditionally on standard rows because its absence is the
    # thing readers get wrong: a row with no `verifier:` line under `loop spec`
    # could mean the box declined, the filer declined, or no grader existed, and
    # those three were indistinguishable in this output.
    local _sh_kind; _sh_kind=$(db "SELECT COALESCE(kind,'standard') FROM tasks WHERE id=${id};")
    if [[ "$_sh_kind" == "standard" ]]; then
      local _sh_pol _sh_src _sh_eff
      _sh_pol=$(box_verify_policy); _sh_src=$(_task_verify_row_source "$id")
      # DIVE-9175: on delivered-only, a reviewer named on an unbound row grades
      # it with no delivery at all; "this delivery" would describe a PR that
      # a report row never has.
      local _sh_named=0
      [[ "$_sh_pol" == "delivered-only" && "$_sh_src" == "box default" \
         && "$(_task_review_seat_named "$id")" == 1 \
         && -z "$(db "SELECT COALESCE(delivery_ref,'') FROM tasks WHERE id=${id};" 2>/dev/null)" ]] && _sh_named=1
      if _task_verify_grants "$id"; then
        if (( _sh_named )); then _sh_eff="the reviewer named on this row grades it when the maker runs task done, pull request or not"
        else _sh_eff="a grader grades this delivery"; fi
      elif [[ "$_sh_pol" == "delivered-only" && "$_sh_src" == "box default" ]]; then
        _sh_eff="no grader yet — one is attached when a delivery is bound (task deliver --pr=…)"
      else _sh_eff="no grader; 'task done' closes it outright"; fi
      # DIVE-8700: on a CLOSED row the lines below say what HAPPENED, not what
      # filing promised. "no grader yet — one is attached when…" on a done row
      # reads as a pending grade that will never come.
      local _sh_cst _sh_dlv _sh_grd
      IFS=$'\x1f' read -r _sh_cst _sh_dlv _sh_grd < <(db "SELECT COALESCE(status,'')||x'1f'||
             CASE WHEN COALESCE(delivery_ref,'')<>'' OR COALESCE(handoff_delivered_at,'')<>'' THEN 1 ELSE 0 END||x'1f'||
             CASE WHEN COALESCE(TRIM(graded_verdict),'')<>'' OR COALESCE(graded_at,'')<>'' THEN 1 ELSE 0 END
           FROM tasks WHERE id=${id};" 2>/dev/null || printf '')
      if [[ ( "$_sh_cst" == "done" || "$_sh_cst" == "cancelled" ) && "$_sh_grd" != "1" \
            && "$_sh_eff" == "no grader yet"* ]]; then
        _sh_eff="closed without a grader (no delivery was bound, so none was attached)"
      elif [[ ( "$_sh_cst" == "done" || "$_sh_cst" == "cancelled" ) && "$_sh_grd" != "1" ]] && (( _sh_named )); then
        _sh_eff="closed without a grader (it closed before the named reviewer graded it)"
      fi
      echo; echo "verify: ${_sh_pol} (${_sh_src}) — ${_sh_eff}"
      # DIVE-4559: the size rule is part of the answer to "will this be graded",
      # so it is printed with it — but only when the box has turned it on, and
      # WITHOUT measuring this row's delivery. The measurement needs a gh round
      # trip against the bound PR, and `task show` is read far more often than
      # `task done` runs; a reader who wants the verdict runs the close. The
      # line states the rule in force, which is the fact `task show` can know.
      local _sh_small; _sh_small=$(box_verify_small)
      [[ "$_sh_small" != "off" ]] \
        && echo "verify-small: ${_sh_small} lines (box) — a delivery under that, outside the blast radius, closes without a grader"
      # DIVE-4324 deliverable 3: the mode the row was FILED with, beside the
      # policy that caps it. NULL is printed as `unrecorded`, never as `none`:
      # every row filed before this column existed has one, and reading those as
      # "the filer chose no reviewer" would invent a decision nobody made.
      local _sh_rm; _sh_rm=$(db "SELECT COALESCE(review_mode,'') FROM tasks WHERE id=${id};" 2>/dev/null || printf '')
      if [[ -n "$_sh_rm" ]]; then
        local _sh_rn
        if _sh_rn=$(review_mode_closed_note "$_sh_rm" "$_sh_cst" "${_sh_dlv:-0}" "${_sh_grd:-0}"); then
          echo "review: ${_sh_rm} — ${_sh_rn}"
        else
          echo "review: ${_sh_rm} — $(review_mode_cost_note "$_sh_rm")"
        fi
      else
        echo "review: unrecorded (row predates the filing-time review mode, DIVE-4324)"
      fi
      # DIVE-4576: the maker FILLS the result template, it does not guess it.
      # Printed while the row is IN PROGRESS — i.e. at the one moment the maker
      # is running the very commands the fields ask for — because a template a
      # maker first meets inside a refusal costs a round to satisfy, and the
      # measurement it asks for (pass/fail counts, the sha they ran at) is
      # already gone by then. Only on an in-progress standard row, and worded
      # conditionally: the rail itself fires only on a delivery that binds a pull
      # request, so a knowledge row that reads this is told it does not apply.
      local _sh_st; _sh_st=$(db "SELECT COALESCE(status,'') FROM tasks WHERE id=${id};")
      if [[ "$_sh_st" == "in_progress" ]] && declare -F _delivery_evidence_template >/dev/null 2>&1; then
        echo
        echo "result template (DIVE-4576 — required when this row delivers a pull request; the grader re-runs what you name here instead of re-deriving it):"
        _delivery_evidence_template | indent2
      fi
    fi
    # DIVE-476: loop spec (only when any field is set) — the declarative verify
    # loop the (c) runner executes. Mirrors the conditional human-gate block.
    local loopspec
    loopspec=$(db "SELECT
        CASE WHEN acceptance_criteria IS NOT NULL THEN 'acceptance_criteria: '||acceptance_criteria||x'0a' ELSE '' END||
        CASE WHEN verify_command      IS NOT NULL THEN 'verify_command: '||verify_command||x'0a' ELSE '' END||
        -- DIVE-4623: the negative control, rendered NEXT TO the command it
        -- controls. A check shown without it reads as proven when it is not.
        CASE WHEN verify_command IS NOT NULL AND mutant_command IS NULL
             THEN 'mutant_command: (none — nothing proves this check can fail; --mutant=<cmd>)'||x'0a' ELSE '' END||
        CASE WHEN mutant_command      IS NOT NULL THEN 'mutant_command: '||mutant_command||x'0a' ELSE '' END||
        CASE WHEN max_iterations      IS NOT NULL THEN 'max_iterations: '||max_iterations||x'0a' ELSE '' END||
        CASE WHEN task_budget         IS NOT NULL THEN 'task_budget: '||task_budget||x'0a' ELSE '' END||
        CASE WHEN verifier            IS NOT NULL THEN 'verifier: '||verifier||x'0a' ELSE '' END||
        CASE WHEN maker_agent         IS NOT NULL THEN 'maker: '||maker_agent||x'0a' ELSE '' END||
        CASE WHEN maker_agent IS NOT NULL AND assignee=verifier AND status NOT IN ('done','cancelled')
             THEN 'handoff: '||CASE WHEN handoff_ack_at IS NOT NULL
                                    THEN 'reviewing (ACK '||handoff_ack_at||')'
                                    ELSE 'delivered (awaiting verifier ACK)' END||x'0a'
             ELSE '' END||
        CASE WHEN iteration           IS NOT NULL THEN 'iteration: '||iteration||x'0a' ELSE '' END||
        CASE WHEN verify_unavailable = 1 AND verifier IS NULL AND status NOT IN ('done','cancelled')
             THEN 'unverified: no independent verifier available (solo org, no distinct grader)' ELSE '' END
      FROM tasks WHERE id=${id}
        AND (acceptance_criteria IS NOT NULL OR verify_command IS NOT NULL OR mutant_command IS NOT NULL
             OR max_iterations IS NOT NULL OR verifier IS NOT NULL OR task_budget IS NOT NULL
             OR maker_agent IS NOT NULL OR iteration IS NOT NULL OR handoff_ack_at IS NOT NULL
             OR (verify_unavailable = 1 AND verifier IS NULL AND status NOT IN ('done','cancelled')));")
    [[ -n "$loopspec" ]] && { echo; echo "loop spec:"; printf '%s\n' "$loopspec" | sed -e 's/[[:space:]]*$//' | indent2; }
    local subs
    subs=$(db "SELECT ident||'  ['||status||']  '||title FROM tasks WHERE parent_id=${id} ORDER BY id;")
    [[ -n "$subs" ]] && { echo; echo "subtasks:"; printf '%s\n' "$subs" | indent2; }
    local deps
    deps=$(db "SELECT t.ident||'  ['||t.status||']  '||t.title FROM task_deps d JOIN tasks t ON t.id=d.blocked_by WHERE d.task_id=${id} ORDER BY t.id;")
    [[ -n "$deps" ]] && { echo; echo "blocked by:"; printf '%s\n' "$deps" | indent2; }
  fi
  # DIVE-2751: the `blocked by` block above is a CONDITIONAL RENDER whose test is
  # the last command in this function, so on a row with no dependency edge the
  # false test became `task show`'s exit status and `set -euo pipefail` killed the
  # script — after the row had already printed in full. That is the majority of the
  # board, and `5dive task show <id>` is the canonical verification command a /goal
  # stop-hook is pointed at, so a correctly-rendered row read as a failed command
  # whose effect the trap then declared UNKNOWN. Terminate the function on its own
  # status: a render that reached the end SUCCEEDED, whatever the last block chose
  # not to print. Covers the --json branch too (jq's status is not a render verdict).
  return 0
}

# DIVE-2133 — gate_history was an append-only WRITE path with no reader. Keep
# the summary logic shared by `task show` and the detailed verb so the compact
# count can never claim stronger archive coverage than the listing beneath it.
#
# gate_history_coverage is a conservative evidence boundary, not a release/
# version guess. Its single value is prefixed fresh: or inferred: so the boundary
# and its proof basis commit atomically. Fresh stores stamp before their first
# task. Existing stores stamp the earliest row they can prove was archived, or
# migration time when the archive is empty. A task older than that boundary may
# have displaced gates from the blind era, so zero means "zero recorded", never
# "none existed". Equality is complete only for a fresh store: SQLite timestamps
# are second-granular, so an upgraded task stamped in the boundary second may
# still predate the migration.
_gate_history_facts() {
  local id="$1" count raw coverage="" basis="unknown" created state="unknown"
  count=$(db "SELECT COUNT(*) FROM gate_history WHERE task_id=${id};")
  raw=$(_task_pref_get gate_history_coverage)
  case "$raw" in
    fresh:*)    basis="fresh"; coverage="${raw#*:}" ;;
    inferred:*) basis="inferred"; coverage="${raw#*:}" ;;
  esac
  created=$(db "SELECT created_at FROM tasks WHERE id=${id};")
  if [[ -n "$coverage" ]]; then
    state="partial"
    if [[ "$created" > "$coverage" || ( "$basis" == "fresh" && "$created" == "$coverage" ) ]]; then
      state="complete"
    fi
  fi
  printf '%s|%s|%s|%s\n' "$count" "$coverage" "$state" "$basis"
}

_gate_history_summary_json() {
  local id="$1" count coverage state basis complete="null"
  IFS='|' read -r count coverage state basis < <(_gate_history_facts "$id")
  case "$state" in
    complete) complete="true" ;;
    partial)  complete="false" ;;
  esac
  jq -cn --argjson n "${count:-0}" --arg started "$coverage" --arg state "$state" --arg basis "$basis" \
    --argjson complete "$complete" \
    '{recorded:$n, coverage_state:$state, coverage_basis:$basis, coverage_complete_for_task:$complete,
      coverage_started_at:(if $started=="" then null else $started end),
      history_before_coverage:(if $state=="complete" then "none" else "unknown" end)}'
}

_gate_history_show_summary() {
  local id="$1" count coverage state basis
  IFS='|' read -r count coverage state basis < <(_gate_history_facts "$id")
  case "$state" in
    complete) printf 'previous gates = %s\n' "$count" ;;
    partial)  printf 'previous gates = %s recorded (earlier history unknown; coverage begins %s)\n' "$count" "$coverage" ;;
    *)        printf 'previous gates = %s recorded (archive coverage NOT measured)\n' "$count" ;;
  esac
}

cmd_task_gate_history() {
  tasks_db_init
  [[ $# -eq 1 ]] || fail "$E_USAGE" "usage: 5dive task gate-history <id|TASK-N>"
  resolve_task_id "$1"
  local id="$RESOLVED_TASK_ID" ident="$RESOLVED_TASK_IDENT"
  local summary rows count coverage state basis
  summary=$(_gate_history_summary_json "$id")
  if (( JSON_MODE )); then
    # Deliberately omit need_answer_sig and human_nonce_hash: they prove the
    # archive internally but are not reader payload. Secret answers are always
    # redacted on both output paths, matching the live gate in `task show`.
    rows=$(dbfmt -json "SELECT id, ident, need_type, ask, need_options, recommend, tier,
          need_asked_at, gate_mode,
          CASE WHEN need_type='secret' AND need_answer IS NOT NULL
               THEN '(provided - redacted)' ELSE need_answer END AS need_answer,
          need_answered_at, need_answered_by, need_answered_uid,
          CASE WHEN need_answer_sig IS NOT NULL THEN 1 ELSE 0 END AS answer_attested,
          retired_by, retired_at
        FROM gate_history WHERE task_id=${id} ORDER BY id;")
    [[ -n "$rows" ]] || rows="[]"
    # DIVE-3785: A STABLE KEY SET, and it is a correctness fix, not tidiness.
    # dbfmt's -json path drops null-valued keys fleet-wide (DIVE-1610) on the
    # premise that "a missing key reads back as null, so keys stay stable". That
    # holds for `.need_answer`; it does NOT hold for the key SET, which is how a
    # reader tells a field that is absent from a field that is empty. Here the
    # shape varies with the DATA: an unanswered gate omits need_answer /
    # need_answered_at / need_answered_by entirely, so a parser asking for the
    # wrong key and a parser asking the right key about a never-answered gate get
    # the identical `None`. That cost a real accusation on 2026-08-28 — nine gates
    # were read as never-answered and a verifier was told its authorisation was
    # fabricated. It was signed; the reader's key was wrong.
    #
    # Two changes. (1) Every answer field is present-and-null. (2) `answered` is
    # an explicit boolean, so the question "was this gate ever answered" has an
    # answer that does not depend on the caller guessing a column name. The
    # defaults are merged UNDER the row, so a real value always wins. Scoped to
    # this projection deliberately: reversing DIVE-1610 globally would re-inflate
    # every heartbeat and objective tick, which is a different trade.
    rows=$(printf '%s' "$rows" | jq -c 'map({
        id:null, ident:null, need_type:null, ask:null, need_options:null,
        recommend:null, tier:null, need_asked_at:null, gate_mode:null,
        need_answer:null, need_answered_at:null, need_answered_by:null,
        need_answered_uid:null, answer_attested:null, retired_by:null, retired_at:null
      } + . | . + {answered: (.need_answered_at != null)})')
    jq -cn --arg id "$ident" --argjson s "$summary" --argjson rows "$rows" \
      '{ok:true, data:{ident:$id, summary:$s, gates:$rows}}'
    return
  fi

  IFS='|' read -r count coverage state basis < <(_gate_history_facts "$id")
  case "$state" in
    complete) printf '%s previous gates: %s\n' "$ident" "$count" ;;
    partial)  printf '%s previous gates: %s recorded — history before %s is unknown\n' "$ident" "$count" "$coverage" ;;
    *)        printf '%s previous gates: %s recorded — archive coverage is NOT measured\n' "$ident" "$count" ;;
  esac
  (( count > 0 )) || return 0
  dbfmt -box "SELECT id AS seq, need_type AS type, COALESCE(gate_mode,'-') AS mode, COALESCE(tier,'-') AS tier,
      COALESCE(need_asked_at,'-') AS asked_at, COALESCE(ask,'-') AS ask,
      COALESCE(need_options,'-') AS options, COALESCE(recommend,'-') AS recommend,
      CASE WHEN need_type='secret' AND need_answer IS NOT NULL
           THEN '(provided - redacted)' ELSE COALESCE(need_answer,'-') END AS answer,
      COALESCE(need_answered_at,'-') AS answered_at,
      COALESCE(need_answered_by,'-') AS answered_by,
      retired_by, retired_at
    FROM gate_history WHERE task_id=${id} ORDER BY id;"
}

cmd_task_assign() {
  tasks_db_init
  [[ $# -ge 2 ]] || fail "$E_USAGE" "usage: 5dive task assign <id|TASK-N> <agent>"
  resolve_task_id "$1"; local id="$RESOLVED_TASK_ID" ident="$RESOLVED_TASK_IDENT"
  local who="$2"
  # DIVE-10059: `task assign <id> assistant` hands the row to the owner's AI
  # assistant. Refused in plain words when none is connected, and refused on a
  # row that carries a grader (see _task_require_assistant_ungraded).
  local to_assistant=0
  who=$(_task_assistant_resolve "$who")
  # As in cmd_task_add: only the registered name is the assistant; a real seat
  # named `assistant` is an ordinary reassignment.
  if [[ "$who" == "assistant" ]] && ! _task_is_assistant "$who" && ! _task_roster_has assistant; then
    _task_require_lane "$who" "<agent>"
  fi
  if _task_is_assistant "$who"; then
    _task_require_lane "$who" "<agent>"
    _task_require_assistant_ungraded "$id" "$ident"
    to_assistant=1
  fi
  # DIVE-3344: the raw reassignment verb, and the one that can move a live row
  # onto a lane that does not exist. Refused BEFORE the write — an orphaned row is
  # not recoverable by the machine, because nothing ever looks at it again.
  _task_require_lane "$who" "<agent>"
  # DIVE-3097: refuse landing the ASSIGNEE onto this row's own VERIFIER — the
  # identical end state `task verifier` already refuses from the other
  # direction (DIVE-474: "'X' is <ident>'s own assignee — a maker can't grade
  # itself"), reachable here because that guard only checks at ATTACH time and
  # the assignee can move afterward. `task assign` is a raw reassignment with no
  # such check, and the automatic maker→verifier handoff never calls this verb
  # (it writes assignee=verifier itself, via _task_route_to_verifier, as PART of
  # delivering) — so the only way `who` legitimately equals the current verifier
  # here is a row ALREADY in that delivered shape (assignee is already the
  # verifier), which this leaves alone as a no-op rather than refuse. What it
  # refuses is manufacturing the shape FRESH: a not-yet-delivered row
  # (assignee != verifier today) reassigned straight onto its own verifier,
  # which would make that agent both the worker and the grader with no handoff
  # ever recorded (DIVE-2899: assignee=verifier, delivered_at NULL).
  #
  # DIVE-4520 NARROWS IT TO WHAT THAT PARAGRAPH DESCRIBES. The condition above
  # was written as `assignee != verifier`, which is a PROXY for "no handoff ever
  # recorded" and only holds while the row has never been delivered. A row that
  # WAS delivered and then bounced, re-assigned, or graded sits at
  # `assignee != verifier` with a handoff clock stamped — DIVE-2899's shape is
  # not that row, but the proxy cannot tell them apart, so the guard fired on it.
  # It fires on exactly the population `_task_done_merge_pending_guard` prints
  # its hand-over advice to (both its call sites are inside a
  # `verifier != assignee` branch), which made that advice unrunnable on every
  # row that ever saw it. Read the column the comment means:
  # `handoff_delivered_at IS NULL` is "no handoff ever recorded", and a row that
  # HAS one cannot be the fresh shape DIVE-2899 named.
  local _asg_cur_vfier _asg_cur_assignee _asg_undelivered
  _asg_cur_vfier=$(db "SELECT COALESCE(verifier,'') FROM tasks WHERE id=${id};")
  _asg_cur_assignee=$(db "SELECT COALESCE(assignee,'') FROM tasks WHERE id=${id};")
  _asg_undelivered=$(db "SELECT COUNT(*) FROM tasks WHERE id=${id} AND handoff_delivered_at IS NULL;")
  if [[ -n "$_asg_cur_vfier" && "$who" == "$_asg_cur_vfier" && "$_asg_cur_assignee" != "$_asg_cur_vfier" && "$_asg_undelivered" == "1" ]]; then
    fail "$E_VALIDATION" "'$who' is $ident's own verifier — a maker can't grade itself (pick a different assignee, or re-point the verifier first with '5dive task verifier $ident <agent>')"
  fi
  _task_refuse_dead_seat "$who" assignee   # DIVE-11154
  # Handing a task to a NEW owner resets its in_progress clock: SQLite evaluates
  # SET column refs against the pre-update row, so `assignee IS NOT <who>` is the
  # OLD assignee. Without this, an inherited in_progress task keeps the prior
  # owner's started_at, and the heartbeat stale-reaper (_hb_reap_stale) can
  # cancel it on the new owner's very first tick before they touch it.
  # DIVE-2853, and the SAME hazard the paragraph above fixes for the stale-reaper,
  # one layer over: the recurring-stall ladder escalates on how long ago the row was
  # FLAGGED, so a row flagged two days ago that someone deliberately reassigns by
  # hand is eligible for rung 2 on the new owner's very first tick — the machine
  # would yank a routing decision seconds after a person or agent made it, having
  # measured nothing about the new hands. Clearing both stamps when the assignee
  # actually CHANGES restarts the ladder at detection: the new owner gets a full
  # rung-1 window, and is re-flagged on their own clock if they also sit on it.
  # Only an explicit `task assign` resets it — the ladder writes assignee directly
  # and keeps its own latch, so the machine's own move still cannot repeat.
  # DIVE-4111 adds reap_escalated_at/_n on the same fence, for a reason specific
  # to it: the count that latch throttles is stored PER AGENT in the registry
  # (.agents[<name>].heartbeat.reaps), so a new owner starts counting at zero. A
  # latch that outlived the owner would let the new seat's count climb to the
  # threshold with the auto-pause permanently disarmed — the row would churn past
  # the budget forever and never once become visible. The counter is per-owner,
  # so the latch has to be too.
  db "UPDATE tasks SET
        handoff_ack_at=CASE WHEN assignee IS NOT $(sqlq "$who") THEN NULL ELSE handoff_ack_at END,
        recurring_stall_pinged_at=CASE WHEN assignee IS NOT $(sqlq "$who")
                                       THEN NULL ELSE recurring_stall_pinged_at END,
        recurring_stall_escalated_at=CASE WHEN assignee IS NOT $(sqlq "$who")
                                          THEN NULL ELSE recurring_stall_escalated_at END,
        reap_escalated_at=CASE WHEN assignee IS NOT $(sqlq "$who")
                               THEN NULL ELSE reap_escalated_at END,
        reap_escalated_n=CASE WHEN assignee IS NOT $(sqlq "$who")
                              THEN NULL ELSE reap_escalated_n END,
        assignee=$(sqlq "$who"),
        started_at=CASE WHEN status='in_progress' AND assignee IS NOT $(sqlq "$who")
                        THEN datetime('now') ELSE started_at END
      WHERE id=${id};"
  # DIVE-10059: stamp who asked, and wake them when the assistant answers (the
  # ordinary tell-me path; an earlier --tell-me/watch is kept). review_mode
  # 'none': the assistant answers by closing, so no grader is ever booked.
  if (( to_assistant )); then
    local _ab; _ab=$(task_actor)
    local _tm=""; _task_seat_is_known "$_ab" && _tm="$_ab"
    db "UPDATE tasks SET asked_by=$(sqlq_or_null "$_ab"),
          tell_me_by=COALESCE(tell_me_by, $(sqlq_or_null "$_tm")), told_at=NULL,
          review_mode='none'
        WHERE id=${id};"
  fi
  ok "$ident assigned to $who" '{id:($i|tonumber), ident:$id, assignee:$a}' --arg i "$id" --arg id "$ident" --arg a "$who"
  # DIVE-4866: a reassignment is a routing decision too (task-route, via=assign).
  # Additive only; see src/lib/reflex.sh.
  reflex_receipt policy=task-route ident="$ident" task_id="$id" \
    result="$who" candidates="$(reflex_roster_csv 2>/dev/null)" \
    signals="$(jq -cn --arg p "$(db "SELECT COALESCE(priority,'') FROM tasks WHERE id=${id};" 2>/dev/null)" '{via:"assign", priority:$p}' 2>/dev/null)" \
    effect="$(jq -cn --arg t "$ident" --arg f "$_asg_cur_assignee" --arg to "$who" '{task:$t, from:(if $f=="" then null else $f end), to:$to}' 2>/dev/null)" \
    2>/dev/null || true
  # DIVE-3499: sender-visible receipt — owner, queue position, next wake. Cannot
  # fail; see src/lib/routing_receipt.sh.
  # The `|| true` and the stderr drop are the additive-only contract AT THE CALL
  # SITE, not belt-and-braces: a tree that sources a SUBSET of src/ — which is
  # what most harnesses do — has no routing_receipt, and bash turns that into
  # rc=127 on a verb that had already succeeded. Measured on
  # tests/task_reject_trace_unit.sh before this line existed. The wrapper's own
  # containment cannot cover the case where the wrapper is what is missing.
  routing_receipt "$ident" "$who" "now owns it" 2>/dev/null || true
}

# DIVE-1880: attach the maker→verifier rail to an ALREADY-FILED task. `--verifier`
# only ever existed on `task add`, so a task filed WITHOUT the rail — explicitly
# (--no-verify) or silently (the DIVE-969 auto-skip for low priority / chore
# titles) — could never be graded afterwards: `task done` closed it outright and
# the only remedy was cancel-and-re-file, which loses the thread. This makes the
# auto-skip a reversible DEFAULT rather than a one-way ceiling.
#
# Deliberately ONE-WAY: there is no --none/--clear to DETACH a grader. Adding a
# control after the fact is safe; quietly removing one is exactly the failure this
# task is about. Opting out stays an add-time decision (--no-verify).
cmd_task_verifier() {
  tasks_db_init
  local task="" who="" accept="" max_iters=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --accept=*)    accept="${1#*=}" ;;
      --max-iters=*) max_iters="${1#*=}" ;;
      --from=*)      : ;;   # accepted for symmetry with the other verbs; unused
      -*)            fail "$E_USAGE" "unknown flag: $1" ;;
      *)             if [[ -z "$task" ]]; then task="$1"
                     elif [[ -z "$who" ]]; then who="$1"
                     else fail "$E_USAGE" "unexpected arg: $1"; fi ;;
    esac
    shift
  done
  [[ -n "$task" && -n "$who" ]] \
    || fail "$E_USAGE" "usage: 5dive task verifier <id|TASK-N> <agent> [--accept=<criteria>] [--max-iters=<n>]"
  [[ -z "$max_iters" || "$max_iters" =~ ^[1-9][0-9]*$ ]] \
    || fail "$E_VALIDATION" "--max-iters must be a positive integer"
  # DIVE-3344: a verifier is a DISPATCH TARGET too — delivering writes
  # assignee=<verifier> — so a typo'd grader orphans the row at handoff, one step
  # further from anyone noticing than a typo'd assignee does.
  _task_require_grader_seat "$who" "<agent>"
  resolve_task_id "$task"; local id="$RESOLVED_TASK_ID" ident="$RESOLVED_TASK_IDENT"
  local st kind title asignee cur_accept cur_vfier maker delivered
  st=$(db "SELECT status FROM tasks WHERE id=${id};")
  kind=$(db "SELECT COALESCE(kind,'standard') FROM tasks WHERE id=${id};")
  title=$(db "SELECT title FROM tasks WHERE id=${id};")
  asignee=$(db "SELECT COALESCE(assignee,'') FROM tasks WHERE id=${id};")
  cur_accept=$(db "SELECT COALESCE(acceptance_criteria,'') FROM tasks WHERE id=${id};")
  cur_vfier=$(db "SELECT COALESCE(verifier,'') FROM tasks WHERE id=${id};")
  maker=$(db "SELECT COALESCE(maker_agent,'') FROM tasks WHERE id=${id};")
  delivered=$(db "SELECT COALESCE(handoff_delivered_at,'') FROM tasks WHERE id=${id};")
  # DIVE-10059: the owner's AI assistant answers by closing the row; nothing
  # grades it.
  _task_is_assistant "$asignee" \
    && fail "$E_VALIDATION" "$ident is with the owner's AI assistant, which answers without a grader. Give the task to an agent first if it needs one."
  # A CLOSED task can't be retro-graded — `done` already happened, so a verifier
  # here would be a grade that never ran. `task reject` is the real remedy: it
  # bounces a closed task back to its maker.
  [[ "$st" != "done" && "$st" != "cancelled" ]] \
    || fail "$E_VALIDATION" "$ident is already $st — a verifier can't grade a closed task; bounce it back: 5dive task reject $ident --feedback=\"FINDING/FIX/VERIFY\""
  [[ "$kind" == "standard" ]] \
    || fail "$E_VALIDATION" "$ident is a $kind template, not a worked task — set the rail on its instances (task add … --verifier=)"
  # The DELIVERED / awaiting-verifier middle state (DIVE-477 + DIVE-1416): a
  # maker's `task done` re-queues the row as status='todo' with assignee=<the
  # verifier>, maker_agent=<the maker> and handoff_delivered_at stamped. So mid
  # review the ASSIGNEE is the outgoing GRADER, not the maker — re-pointing the
  # grader here must move the queue too, or the row would claim a grader who
  # doesn't hold the task while the old one still has it on their board.
  local mid_handoff=0
  [[ -n "$cur_vfier" && -n "$delivered" && "$asignee" == "$cur_vfier" ]] && mid_handoff=1
  # writer != grader (DIVE-474): a maker grading itself is not a review. Compare
  # against whoever the MAKER actually is in this state.
  local _maker="$asignee"
  (( mid_handoff )) && _maker="${maker:-$asignee}"
  [[ "$who" != "$_maker" ]] \
    || fail "$E_VALIDATION" "'$who' is $ident's own $( (( mid_handoff )) && echo maker || echo assignee) — a maker can't grade itself; reassign first"
  _task_refuse_dead_seat "$who" verifier   # DIVE-11154
  local new_accept="$cur_accept"
  [[ -n "$accept" ]] && new_accept="$accept"
  [[ -z "$new_accept" ]] \
    && new_accept="Deliverable meets the intent of: ${title}. Maker records in the done result WHAT was built and HOW it was checked; ${who} confirms against this before the task closes (refine these criteria as the work firms up)."
  # Re-pointing the grader MID-REVIEW hands the open review to the new one: move
  # the queue with it and re-stamp the delivery clock (the new grader has not
  # ACKed and the stall sweep should time THEIR review, not the old one's). The
  # maker_agent and iteration count are untouched — the maker and the loop's
  # history do not change just because the grader did. Pointing at the grader who
  # already holds it is an idempotent no-op on the handoff (criteria still
  # refine), NOT an error.
  # DIVE-5098: status goes back to 'todo' too. The outgoing grader's /goal wake
  # may already have claimed the row (in_progress), and the heartbeat dispatches
  # only todo rows — so a re-point that kept in_progress handed the new grader a
  # review no tick would ever wake them for (DIVE-618 sat 9h). 'todo' is the
  # state `task done` leaves a delivered row in.
  local move_sql="" new_owner="$asignee" repoint=0
  if (( mid_handoff )) && [[ "$who" != "$cur_vfier" ]]; then
    repoint=1; new_owner="$who"
    move_sql=", status='todo', assignee=$(sqlq "$who"), started_at=NULL, handoff_ack_at=NULL,
               handoff_delivered_at=datetime('now'), handoff_stale_pinged_at=NULL"
  fi
  db "UPDATE tasks SET verifier=$(sqlq "$who"),
        acceptance_criteria=$(sqlq "$new_accept"),
        max_iterations=$([[ -n "$max_iters" ]] && echo "$max_iters" || echo "max_iterations"),
        verify_unavailable=NULL,
        verify_optout=NULL,
        -- DIVE-4251: naming a grader by hand IS the row's demand for a grade, so
        -- it sets the same flag 'task add --verify' does. Without this, the
        -- retrofit stored a verifier that a 'verify=never' box then declined to
        -- route to — an attach that appears to work and grades nothing, which is
        -- the worst of the three possible outcomes.
        verify_forced=1,
        -- DIVE-5664: a row pinned to a standing reviewer (review_mode=seat:<x>)
        -- follows the re-point. Left alone, the grader pool kept skipping the row
        -- for the OLD seat, and no verb could move it.
        review_mode=CASE WHEN review_mode LIKE 'seat:%' THEN $(sqlq "seat:${who}") ELSE review_mode END${move_sql}
      WHERE id=${id};"
  # DIVE-2812 — RECORD THE EDIT TO THE BAR THE ROW IS GRADED AGAINST.
  #
  # `--accept=` on this verb is the ONLY writer of `acceptance_criteria` on an
  # existing row, and it REPLACED the prior text with no trace: measured zero
  # `"cmd":"task verifier"` rows fleet-wide, against 1672 for its audited sibling
  # `task set-body` (DIVE-1920, which audits actor/mode/prior_len for exactly this
  # reason). So a maker could rewrite the criterion they are graded against and
  # nobody downstream could see that it moved, or what it used to say.
  #
  # This is why the field READ as immutable for months (DIVE-2812's original
  # premise, retracted): a mutable value whose mutation leaves no trace is
  # indistinguishable from an immutable one to every observer except the person
  # who typed the command. The control is a RECORD of the edit, not a lock on the
  # field — a legitimate re-scope must stay possible, it just must not be silent.
  #
  # Fires only when the text actually MOVES. Re-pointing a grader with no
  # --accept, or passing back the identical criterion, is not an edit to the bar,
  # and a row for it would be the noise that hides the real ones. `prior` carries
  # the FULL previous text (truncated with a marker past 2000 chars, with a
  # sha256 of the untruncated original alongside) so the criterion a row was
  # originally filed under stays recoverable from the log, which is the auditable
  # half this ticket was filed to get.
  if [[ "$new_accept" != "$cur_accept" ]]; then
    local _acc_prior="$cur_accept" _acc_sha=""
    _acc_sha=$(printf '%s' "$cur_accept" | sha256sum 2>/dev/null | cut -c1-16) || _acc_sha=""
    (( ${#_acc_prior} > 2000 )) && _acc_prior="${_acc_prior:0:2000}…[truncated, ${#cur_accept} chars total]"
    _task_store_audit_log "task verifier set-accept" "ok" 0 -- \
      "task=$ident" "actor=$(task_actor)" "verifier=$who" \
      "prior_len=${#cur_accept}" "new_len=${#new_accept}" \
      "prior_sha256=${_acc_sha:-unavailable}" "prior=${_acc_prior:-<none>}" || true
  fi
  local msg="$ident is now verifier-graded → $who ('task done' hands off to grade instead of closing)"
  (( repoint )) && msg="$ident review re-pointed → $who (was with '$cur_vfier'; delivery re-stamped, maker '${maker:-?}' and iteration unchanged)"
  (( mid_handoff )) && (( ! repoint )) && msg="$ident is already with verifier $who for review — criteria updated, handoff untouched"
  # DIVE-2812: say ON THE COMMAND that the bar moved, and echo what it used to
  # say. The audit row is for the reader of the log later; this is for the one
  # person who can still notice a wrong overwrite while it is undoable.
  if [[ "$new_accept" != "$cur_accept" ]]; then
    msg+=" — acceptance criteria CHANGED (${#cur_accept} chars -> ${#new_accept}; prior text recorded in the audit log)"
  fi
  ok "$msg" \
     '{id:($i|tonumber), ident:$id, verifier:$v, assignee:$a, acceptanceCriteria:$ac, priorAcceptanceCriteria:$pac, acceptanceChanged:($ch=="1"), midReview:($m=="1"), repointed:($r=="1")}' \
     --arg i "$id" --arg id "$ident" --arg v "$who" --arg a "$new_owner" --arg ac "$new_accept" \
     --arg pac "$cur_accept" --arg ch "$([[ "$new_accept" != "$cur_accept" ]] && echo 1 || echo 0)" \
     --arg m "$mid_handoff" --arg r "$repoint"
}

# DIVE-9328: `5dive task record-done` — internal, root-only. Files a task that is
# BORN DONE: assigned, its result already in, never open. The one caller is the
# first-job verb (hosted@5dive-plugins, moved out of core here): the owner's
# first job, once the agent has answered it, shows on the Tasks screen like any
# other task's result (DIVE-5946). It is born done, never added and then closed,
# because an open row assigned to an agent is one the heartbeat would dispatch,
# and the agent would do the job a second time.
#
# The fields come as ONE JSON object on stdin, never on argv: the result is the
# agent's whole answer, and argv is readable by every process on the box.
#   {"title":…, "body":…, "assignee":<agent>, "from":<who>, "result":…,
#    "startedAt":<ISO-8601, optional: when the work began; default now>}
# Prints the new row's ident (JSON mode: {ident}). A plugin reaches the board
# only through this verb: it never writes core's schema itself.
cmd_task_record_done() {
  local usage="usage: 5dive task record-done < {\"title\",\"body\",\"assignee\",\"from\",\"result\",\"startedAt\"}  (root only, JSON on stdin)"
  [[ $# -eq 0 ]] || fail "$E_USAGE" "$usage"
  _task_board_write_allowed || fail "$E_PERMISSION" \
    "refusing to write to the production task board from a test run (TASKS_DB resolves to $(_task_real_prod_tasks_db)). Point TASKS_DB/STATE_DIR at a throwaway store."
  require_root "task record-done"
  local in title body assignee from result started ident
  in=$(head -c 262144) || in=""
  jq -e 'type == "object"' <<<"$in" >/dev/null 2>&1 || fail "$E_USAGE" "$usage"
  title=$(jq -r '.title // "" | tostring' <<<"$in")
  body=$(jq -r '.body // "" | tostring' <<<"$in")
  assignee=$(jq -r '.assignee // "" | tostring' <<<"$in")
  from=$(jq -r '.from // "" | tostring' <<<"$in")
  result=$(jq -r '.result // "" | tostring' <<<"$in")
  started=$(jq -r '.startedAt // "" | tostring' <<<"$in")
  [[ -n "${title//[[:space:]]/}" ]] || fail "$E_VALIDATION" "record-done: the title is empty"
  [[ -n "${result//[[:space:]]/}" ]] || fail "$E_VALIDATION" "record-done: the result is empty (a born-done task carries its result)"
  valid_name "$assignee" || fail "$E_VALIDATION" "record-done: invalid assignee '$assignee'"
  [[ "$from" =~ ^[a-z][a-z0-9_-]{0,31}$ ]] || fail "$E_VALIDATION" "record-done: invalid from '$from'"
  [[ -z "$started" || "$started" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z$ ]] \
    || fail "$E_VALIDATION" "record-done: startedAt is not an ISO-8601 UTC time"
  tasks_db_init
  ident=$(db "INSERT INTO tasks (title, body, priority, assignee, created_by, status, result, started_at, first_started_at, done_at)
              VALUES ($(sqlq "$title"), $(sqlq "$body"), 'medium', $(sqlq "$assignee"), $(sqlq "$from"), 'done', $(sqlq "$result"),
                      COALESCE(datetime($(sqlq "$started")), datetime('now')), COALESCE(datetime($(sqlq "$started")), datetime('now')), datetime('now'));
            SELECT ident FROM tasks WHERE id = last_insert_rowid();") \
    || fail "$E_GENERIC" "record-done: the task store refused the row"
  [[ -n "$ident" ]] || fail "$E_GENERIC" "record-done: the task store returned no ident"
  ok "$ident" '{ident:$i}' --arg i "$ident"
}
