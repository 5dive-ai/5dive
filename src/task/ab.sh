# -------- 5dive task — loops test a change before keeping it (DIVE-9554) --------
#
# lodar 2026-11-29: "integrate optional a/b into loop ! loop starts experiment
# and rate winner stays?". Until now the one change a stalled outcome loop got
# (DIVE-5777) simply replaced its instructions, untested.
#
# With the switch on (`task loop ab <loop> on`, off by default, only on a loop
# scored by a number), a change to the loop's instructions is TRIED first:
#   - start: the loop stalls (DIVE-5777's 3 days without a rise) and its lead is
#     asked for ONE change; `task loop suggest` then starts a test instead of
#     waiting for Apply. By hand: `task loop ab <loop> try --b="<new text>"`.
#   - run: B (the new text) and A (the current text) take turns, N runs each
#     (default 3). The template's body is swapped after each counted run, so the
#     materializer copies the right arm into the next run, and a run counts for
#     the arm whose text it carries.
#   - score: the change in the number ACROSS each run (the reading after it
#     minus the reading before it, which is the reading the previous run left).
#     A number that grows by itself then gives both arms the same lift instead
#     of crowning whoever ran last.
#   - decide: B stays only when its average gain is higher than A's. A tie, or
#     any missing reading, keeps A. Both texts and both scores stay on the
#     loop's record (`history`, last ${_LOOP_AB_HISTORY}).
#   - tell: one plain line to the owner from the loop's seat (a row to the seat
#     when its bot cannot reach them).
# No opinion scoring: a judge's opinion is not a rating (wiki:
# a-loop-scored-by-opinion-grades-activity).
#
# A LAZY module like heal.sh: loops.sh calls into it by name through
# _loop_improve_call, and only for a loop that has the switch or a test.
#
# State (task_prefs):
#   loop.ab.<tpl ident>  {"on","set_by","set_at",
#                         "trial": {"a","b","reason","by","from","n","started_at",
#                                   "last_reading","runs":[{"run","arm","before","after","gain"}]} | null,
#                         "history": [{"a","b","reason","n","a_gains","b_gains",
#                                      "a_avg","b_avg","kept","why","at"}]}

_LOOP_AB_RUNS=3
_LOOP_AB_HISTORY=5

_loop_ab_state() {  # <tpl ident> -> the state object ('{}' when unset or unreadable)
  local st; st=$(_loop_pref_get "loop.ab.$1")
  jq -e 'type=="object"' <<<"$st" >/dev/null 2>&1 || st='{}'
  printf '%s' "$st"
}

# Carry a loop pack's or 5dive.yaml's marker line over if the new text drops it
# (`loop uninstall` and `team import` find their loops by it), as suggest does.
_loop_ab_keep_markers() {  # <current body> <new body> -> new body
  local markers
  markers=$(grep -E 'installed loop: |declared loop: ' <<<"$1" || true)
  if [[ -n "$markers" ]] && ! grep -qE 'installed loop: |declared loop: ' <<<"$2"; then
    printf '%s\n\n%s' "$2" "$markers"
  else
    printf '%s' "$2"
  fi
}

# Start a test of <b body> against the loop's current instructions.
_loop_ab_start() {  # <tpl id> <tpl ident> <b body> <reason> <by> <from> [n]
  local tid="$1" tident="$2" b="$3" reason="$4" by="$5" from="$6" n="${7:-$_LOOP_AB_RUNS}"
  local st oc a seat reading base
  st=$(_loop_ab_state "$tident")
  [[ "$(jq -r '.trial // "" | type' <<<"$st")" != "object" ]] \
    || fail "$E_VALIDATION" "${tident} is already testing a change ($(_loop_ab_progress "$st"))"
  oc=$(_loop_pref_get "loop.outcome.${tident}")
  [[ -n "$(jq -r '.cmd // ""' <<<"$oc" 2>/dev/null)" ]] \
    || fail "$E_VALIDATION" "${tident} needs a number to score by first: 5dive task loop outcome ${tident} --cmd=\"<prints one number>\""
  a=$(db "SELECT body FROM tasks WHERE id=${tid};")
  b=$(_loop_ab_keep_markers "$a" "$b")
  [[ -n "${b//[[:space:]]/}" ]] || fail "$E_VALIDATION" "the new instructions are empty"
  [[ "$b" != "$a" ]] || fail "$E_VALIDATION" "the new instructions are the same as the current ones"
  # The first run's "before": read the number now; whoever cannot run it as the
  # seat falls back to the last reading the loop recorded.
  seat=$(db "SELECT COALESCE(assignee,'') FROM tasks WHERE id=${tid};")
  reading=$(_loop_outcome_read "$seat" "$(jq -r .cmd <<<"$oc")")
  base="${reading%|*}"
  [[ -n "$base" ]] || base=$(jq -r '.last // empty' <<<"$oc")
  [[ -n "$base" ]] || base=null
  st=$(jq -c --arg a "$a" --arg b "$b" --arg r "$reason" --arg by "$by" --arg f "$from" \
         --argjson n "$n" --argjson base "$base" \
       '.trial = {a:$a, b:$b, reason:$r, by:$by, from:$f, n:$n, started_at:(now|todate),
                  last_reading:$base, runs:[]}' <<<"$st")
  _loop_pref_set "loop.ab.${tident}" "$st"
  # B runs first; a loop its outcome paused runs again (with a fresh window).
  db "UPDATE tasks SET body=$(sqlq "$b") WHERE id=${tid};"
  _loop_outcome_resume "$tid" "$tident" >/dev/null 2>&1 || true
  return 0
}

# "2 of 6 runs"
_loop_ab_progress() {  # <state json>
  jq -r '"\(.trial.runs | length) of \(.trial.n * 2) runs"' <<<"$1"
}

# Which arm a finished run belongs to: the text it carries, else the text the
# template holds now (the next swap happens only after this run is counted).
_loop_ab_arm() {  # <state json> <run body> <template body> -> a|b|""
  local st="$1" rb="$2" tb="$3" a b
  a=$(jq -r .trial.a <<<"$st"); b=$(jq -r .trial.b <<<"$st")
  if [[ "$rb" == "$b" ]]; then echo b; elif [[ "$rb" == "$a" ]]; then echo a
  elif [[ "$tb" == "$b" ]]; then echo b; elif [[ "$tb" == "$a" ]]; then echo a
  fi
}

# Called by _loop_outcome_tick for a finished run of a loop with a test running.
# <val> is the reading after the run ("" when it failed).
_loop_ab_tick() {  # <tpl id> <tpl ident> <run ident> <val>
  local tid="$1" tident="$2" rident="$3" val="$4" st arm rb tb after next na nb
  st=$(_loop_ab_state "$tident")
  [[ "$(jq -r '.trial // "" | type' <<<"$st")" == "object" ]] || return 0
  [[ "$(jq --arg r "$rident" '[.trial.runs[] | select(.run == $r)] | length' <<<"$st")" == "0" ]] || return 0
  rb=$(db "SELECT body FROM tasks WHERE ident=$(sqlq "$rident");")
  tb=$(db "SELECT body FROM tasks WHERE id=${tid};")
  arm=$(_loop_ab_arm "$st" "$rb" "$tb")
  [[ -n "$arm" ]] || return 0   # its text was changed by hand: it counts for neither
  after="${val:-null}"
  st=$(jq -c --arg r "$rident" --arg arm "$arm" --argjson after "$after" \
       '.trial.runs += [{run:$r, arm:$arm, before:.trial.last_reading, after:$after,
                         gain:(if $after == null or .trial.last_reading == null then null
                               else ($after - .trial.last_reading) end)}]
        | .trial.last_reading = $after' <<<"$st")
  na=$(jq '[.trial.runs[] | select(.arm == "a")] | length' <<<"$st")
  nb=$(jq '[.trial.runs[] | select(.arm == "b")] | length' <<<"$st")
  if (( na >= $(jq .trial.n <<<"$st") && nb >= $(jq .trial.n <<<"$st") )); then
    _loop_pref_set "loop.ab.${tident}" "$st"
    _loop_ab_decide "$tid" "$tident" "" || true
    return 0
  fi
  # Take turns: the arm with fewer runs goes next; level, the other one.
  if (( na < nb )); then next=a; elif (( nb < na )); then next=b
  elif [[ "$arm" == "a" ]]; then next=b; else next=a; fi
  _loop_pref_set "loop.ab.${tident}" "$st"
  db "UPDATE tasks SET body=$(sqlq "$(jq -r ".trial.${next}" <<<"$st")") WHERE id=${tid};"
}

# End the test: keep the winner, record both, tell the owner. <stopped> = a
# reason the test ended early (A stays, nobody is told).
_loop_ab_decide() {  # <tpl id> <tpl ident> [<stopped reason>]
  local tid="$1" tident="$2" stopped="${3:-}" st res kept why oc
  st=$(_loop_ab_state "$tident")
  [[ "$(jq -r '.trial // "" | type' <<<"$st")" == "object" ]] || return 0
  res=$(jq -c --arg stop "$stopped" '.trial as $t
      | ([$t.runs[] | select(.arm == "a") | .gain]) as $ag
      | ([$t.runs[] | select(.arm == "b") | .gain]) as $bg
      | def avg(xs): if (xs | length) == 0 or (xs | any(. == null)) then null
                     else ((xs | add) / (xs | length) * 10 | round / 10) end;
      {a_gains:$ag, b_gains:$bg, a_avg:avg($ag), b_avg:avg($bg)}
      | .kept = (if $stop != "" or .a_avg == null or .b_avg == null then "a"
                 elif .b_avg > .a_avg then "b" else "a" end)
      | .why = (if $stop != "" then $stop
                elif .a_avg == null or .b_avg == null then "a reading was missing"
                elif .b_avg > .a_avg then "the new instructions gained more"
                elif .b_avg == .a_avg then "a tie keeps the current instructions"
                else "the current instructions gained more" end)' <<<"$st")
  kept=$(jq -r .kept <<<"$res"); why=$(jq -r .why <<<"$res")
  db "UPDATE tasks SET body=$(sqlq "$(jq -r ".trial.${kept}" <<<"$st")") WHERE id=${tid};"
  st=$(jq -c --argjson res "$res" --argjson keep "$_LOOP_AB_HISTORY" \
       '.history = (((.history // []) + [{a:.trial.a, b:.trial.b, reason:.trial.reason, n:.trial.n,
                                          started_at:.trial.started_at, at:(now|todate)} + $res])
                    | .[-$keep:])
        | .trial = null' <<<"$st")
  _loop_pref_set "loop.ab.${tident}" "$st"
  # The kept text gets a fresh window to raise the number before a stall.
  oc=$(_loop_pref_get "loop.outcome.${tident}")
  if [[ -n "$oc" ]]; then
    _loop_pref_set "loop.outcome.${tident}" "$(jq -c --arg n "$(db "SELECT datetime('now');")" 'del(.paused_at) | .since=$n' <<<"$oc")"
  fi
  [[ -z "$stopped" ]] || return 0
  _loop_ab_tell "$tid" "$tident" "$(_loop_ab_line "$tid" "$res")"
}

# The owner's one line, plain words.
_loop_ab_line() {  # <tpl id> <result json>
  local ttitle; ttitle=$(db "SELECT COALESCE(title,'') FROM tasks WHERE id=$1;")
  jq -r --arg t "$ttitle" 'def num: if . > 0 then "+\(.)" else "\(.)" end;
    if .a_avg == null or .b_avg == null then
      "Your \"\($t)\" loop tried a new plan, but a reading of its number was missing, so the old plan stays."
    elif .kept == "b" then
      "Your \"\($t)\" loop tried a new plan: \(.b_avg | num) a run vs \(.a_avg | num) before, so the new plan stays."
    else
      "Your \"\($t)\" loop tried a new plan: \(.b_avg | num) a run vs \(.a_avg | num) before, so the old plan stays."
    end' <<<"$2"
}

_loop_ab_tell() {  # <tpl id> <tpl ident> <line>
  local tid="$1" tident="$2" text="$3" seat told=0 title
  seat=$(db "SELECT COALESCE(assignee,'') FROM tasks WHERE id=${tid};")
  if [[ -n "$seat" ]] && _task_agent_channel "$seat" 2>/dev/null; then
    _task_send_owner "$text" "" "" || true
    [[ "${TASK_SEND_DELIVERED:-0}" == "1" ]] && told=1
  fi
  (( told )) && return 0
  [[ -n "$seat" ]] || return 0
  title="Tell your owner loop ${tident} tested a change"
  [[ "$(db "SELECT COUNT(*) FROM tasks WHERE title=$(sqlq "$title") AND status NOT IN ('done','cancelled');")" == "0" ]] || return 0
  ( JSON_MODE=1 cmd_task_add "$title" --materialized --review=none --fresh --from=loop \
      --assignee="$seat" --priority=medium \
      --body="Your loop ${tident} tested new instructions against its old ones, and the runtime could not reach your owner.

1. Send your owner this ONE line, where you normally talk to them, as it is:

${text}

2. Close this row with task done once it is sent." ) >/dev/null 2>&1 || true
  return 0
}

# Called by _loop_outcome_pause on a loop with the switch on: instead of asking
# the owner what to do, ask the lead for ONE change, which is then tested.
_loop_ab_ask() {  # <tpl id> <tpl ident> <outcome state json>
  local tid="$1" tident="$2" oc="$3" ttitle seat lead title
  ttitle=$(db "SELECT COALESCE(title,'') FROM tasks WHERE id=${tid};")
  seat=$(db "SELECT COALESCE(assignee,'') FROM tasks WHERE id=${tid};")
  lead=$(_task_org_root_of "$seat" 2>/dev/null); lead="${lead:-$seat}"
  [[ -n "$lead" ]] || return 0
  title="Suggest a change to loop ${tident}"
  [[ "$(db "SELECT COUNT(*) FROM tasks WHERE title=$(sqlq "$title") AND status NOT IN ('done','cancelled');")" == "0" ]] || return 0
  ( JSON_MODE=1 cmd_task_add "$title" --materialized --review=none --fresh --from=loop \
      --assignee="$lead" --priority=high \
      --body="Loop ${tident} (\"${ttitle}\") paused itself: the number it is measured by ($(jq -r .cmd <<<"$oc")) has stayed at $(jq -r '.last // "no reading"' <<<"$oc") since $(jq -r '.since // .set_at' <<<"$oc") UTC. Its owner turned on \"test changes before keeping them\", so your change is TRIED against the current instructions, ${_LOOP_AB_RUNS} runs each, and the one that raises the number more stays. The owner is told the result in one line.

1. Read the current instructions (the body): 5dive task show ${tident}
2. Write the full new instructions to a file: ONE change that would make that number rise (a different lane, not more of the same work). Then record them, which starts the test and restarts the loop:
   5dive task loop suggest ${tident} --body-file=<path> --reason=\"<one line: what changes and why>\"
3. Close this row with task done. Do not message the owner now." ) >/dev/null 2>&1 || true
  return 0
}

# `task loop ab <loop> [status] | on | off | try --b=… [--runs=N] [--reason=]`
cmd_task_loop_ab() {
  local usage='usage: 5dive task loop ab <loop> on|off|status | try --b="<new instructions>"|--b-file=<path> [--runs=N] [--reason="…"]'
  case "${1:-}" in
    -h|--help|help|"") cat <<HELP
${usage}
DIVE-9554: test a change to a loop's instructions before keeping it (off by default).
  loop ab <loop> on|off      the switch. Only a loop scored by a number can turn it on
                             (task loop outcome <loop> --cmd=…). When it stalls, its lead
                             writes ONE change and it is tested instead of replacing the old.
                             Off stops a running test and keeps the current instructions.
  loop ab <loop> try --b="<new instructions>" [--runs=N]
                             test now, by hand: new (B) and current (A) take turns,
                             N runs each (default ${_LOOP_AB_RUNS}). Score = the change in the
                             number across each run. B stays only if it gains more on
                             average; a tie or a missing reading keeps A. The owner gets one line.
  loop ab <loop> [status]    the switch, the running test, and past tests
HELP
      return 0 ;;
  esac
  tasks_db_init
  local ref="$1"; shift
  local verb="${1:-status}"; [[ $# -gt 0 ]] && shift
  local tid tident st oc
  _loop_tpl_resolve "$ref"; tid="$_LOOP_TID"; tident="$_LOOP_TIDENT"
  st=$(_loop_ab_state "$tident")
  oc=$(_loop_pref_get "loop.outcome.${tident}")
  case "$verb" in
    on)
      [[ $# -eq 0 ]] || fail "$E_USAGE" "$usage"
      [[ -n "$(jq -r '.cmd // ""' <<<"$oc" 2>/dev/null)" ]] \
        || fail "$E_VALIDATION" "${tident} needs a number to score by before it can test changes: 5dive task loop outcome ${tident} --cmd=\"<prints one number>\""
      st=$(jq -c --arg by "$(task_actor "")" '.on=true | .set_by=$by | .set_at=(now|todate)' <<<"$st")
      _loop_pref_set "loop.ab.${tident}" "$st"
      ok "${tident} now tests a change before keeping it (${_LOOP_AB_RUNS} runs each, the better number stays)" \
         '{loop:$t, ab:true}' --arg t "$tident" ;;
    off)
      [[ $# -eq 0 ]] || fail "$E_USAGE" "$usage"
      local stopped=false
      if [[ "$(jq -r '.trial // "" | type' <<<"$st")" == "object" ]]; then
        _loop_ab_decide "$tid" "$tident" "stopped: the test was turned off"; stopped=true
        st=$(_loop_ab_state "$tident")
      fi
      _loop_pref_set "loop.ab.${tident}" "$(jq -c '.on=false' <<<"$st")"
      ok "${tident} no longer tests changes$([[ "$stopped" == true ]] && printf '; the running test stopped and the current instructions stay')" \
         '{loop:$t, ab:false, stopped:($s=="true")}' --arg t "$tident" --arg s "$stopped" ;;
    try)
      local b="" have_b=0 b_file="" runs="$_LOOP_AB_RUNS" reason=""
      while [[ $# -gt 0 ]]; do
        case "$1" in
          --b=*)      b="${1#*=}"; have_b=1 ;;
          --b-file=*) b_file="${1#*=}" ;;
          --runs=*)   runs="${1#*=}" ;;
          --reason=*) reason="${1#*=}" ;;
          *)          fail "$E_USAGE" "$usage" ;;
        esac
        shift
      done
      if [[ -n "$b_file" ]]; then
        b=$(_own_rights_cat "$b_file" 2>/dev/null) || fail "$E_VALIDATION" "cannot read --b-file: $b_file"
        have_b=1
      fi
      (( have_b )) || fail "$E_USAGE" "$usage"
      [[ "$runs" =~ ^[1-9]$|^10$ ]] || fail "$E_VALIDATION" "--runs must be 1 to 10"
      _loop_ab_start "$tid" "$tident" "$b" "$reason" "$(task_actor "")" "hand" "$runs"
      ok "${tident} is testing a change: new and current instructions take turns, ${runs} runs each" \
         '{loop:$t, testing:true, runs:($n|tonumber)}' --arg t "$tident" --arg n "$runs" ;;
    status)
      [[ $# -eq 0 ]] || fail "$E_USAGE" "$usage"
      if (( JSON_MODE )); then
        jq -c --arg t "$tident" '{ok:true, data:({loop:$t, on:(.on // false), trial:(.trial // null), history:(.history // [])})}' <<<"$st"
      else
        printf '%s  test changes before keeping them: %s\n' "$tident" "$(jq -r 'if .on then "on" else "off" end' <<<"$st")"
        [[ "$(jq -r '.trial // "" | type' <<<"$st")" != "object" ]] || printf '  testing a change · %s\n' "$(_loop_ab_progress "$st")"
        jq -r '(.history // [])[] | "  \(.at): kept \(if .kept == "b" then "the new" else "the old" end) instructions (new \(.b_avg // "?") a run vs old \(.a_avg // "?")) — \(.why)"' <<<"$st"
      fi ;;
    *) fail "$E_USAGE" "$usage" ;;
  esac
}
