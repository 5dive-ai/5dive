# -------- 5dive task — answer --------
#
# Split out of src/cmd_task.sh (DIVE-3278): answering a gate: bounce detection, the tap log, delegated answers, `task
# answer`, `task escalate`, `task rm`.
#
# Concatenated into the single-file bundle by build.sh, and sourced by
# src/cmd_task.sh when the split tree is used (tests source src/cmd_task.sh).
# Function definitions only — never execute this file directly.
# DIVE-2572: does a loop-gate answer BOUNCE to the previous step, or ADVANCE?
#
# THE DEFECT THIS REPLACES: five BARE SUBSTRING tests over the whole free-text
# answer — *"better"*, *"reject"*, *"deny"*, *"denied"*, *"declin"*. Any answer
# containing those letters ANYWHERE was classified as a bounce, whatever it
# actually decided.
#
# MEASURED ON THE LIVE BOARD before choosing a fix, because the row asked for
# that rather than a hunch: 268 answered gates, 14 carry a trigger substring. Of
# the answers that are a HUMAN decision on a loop-shaped row, FIVE OF FIVE would
# have been misclassified as bounces, and every one of them APPROVES:
#   DIVE-2552  "approve — ..."      trigger: "uppercase is rejected" (what a regex does)
#   DIVE-2565  "approve — ..."      trigger: "deny-by-default flow"  (a design pattern's NAME)
#   DIVE-2596  "approve — ..."      trigger: "See my reject feedback on this task"
#   CNCL-9     "clear-now ..."      trigger: "the rebase I filed in the reject"
#   DIVE-1572  "a — render inline"  trigger: "B rejected:" (naming the option NOT chosen)
# The only true denials in the whole set are the bare word "denied" (DIVE-1513,
# DIVE-1614) — short, leading, unambiguous.
#
# THE FAILURE IS SYSTEMATIC, NOT RANDOM, and that is what settles the design: an
# approval that RESOLVES a previous bounce naturally cites that bounce ("see my
# reject feedback", "the rebase I filed in the reject"), and a decision between
# options names the option it turned down ("B rejected"). So the reviewer doing
# the most careful job — referring back to what they asked for — is the one most
# likely to be read as bouncing. Option (d) from the row ("prose answers are the
# exception") is refuted by the same data: prose is what substantive answers ARE.
#
# SO: read the decision out of the DECISION SEGMENT (option (b)) — the first
# non-blank line up to the first em-dash, colon, semicolon, comma or stop — and
# warn rather than silently choose when a trigger appears later in the prose.
#
# Option (a), anchoring to the leading TOKEN, was built first and refuted by the
# existing suite: task_answer_cancelled_loop_bounce_unit went 5/7 on the fixture
# "Do better ↩", an ordinary bounce whose decision word is the SECOND token.
# Short imperatives are the register a real bounce is written in, so the leading
# token trades one systematic miss for another. Recorded because it generalises:
# the measurement above sampled only FALSE POSITIVES and said nothing about what
# TRUE bounces look like, and the true-bounce shape is what killed design (a).
#
# THREE THINGS INHERITED FROM THE SAME DEFECT ONE FILE OVER (DIVE-2614,
# community/wiki/a-verdict-regex-scans-every-line-not-the-verdict.md), applied
# here deliberately rather than rediscovered:
#   1. WORD BOUNDARY. Without \b, "deny" prefix-matches nothing useful but
#      "better" matches "betterment" and "decline" matches "declined" only by
#      accident of stemming.
#   2. INFLECTIONS ARE ENUMERATED BY HAND. With \b, `reject` no longer matches
#      "rejected" — that gap has now been confirmed three times in this codebase.
#      Collapsing to (reject|deny|declin)(e|es|ed|ing)?\b is NOT equivalent: it
#      re-admits stems we never intended. Any new stem needs its forms added here.
#   3. FIRST NON-BLANK LINE, NOT LINE 1. A leading blank line would otherwise
#      make the verdict read empty — and empty means ADVANCE here, i.e. a false
#      APPROVE, which is the worse direction and exactly the trap main caught in
#      review on DIVE-2614. `|| true` because grep exits 1 on an all-blank value
#      and pipefail would kill the caller.
#
# "better" is kept, but only inside the decision segment. Unanchored it was the
# worst arm in the set ("approve, this is better than the alternative" bounced);
# in a decision segment it is a real bounce signal ("better: rework it", "Do
# better").
#
# THE SAFETY PROPERTY THIS RELIES ON IS ABOUT SEGMENTS, NOT ABOUT FIRST WORDS, and
# it is measured rather than assumed (olivia's reject, iteration 1 — the earlier
# comment claimed "no answer on the board STARTS with it", which is a different
# and weaker claim than the code needs). Swept all 268 answered gates on the live
# board and extracted each one's decision segment: exactly TWO carry any stem at
# all — DIVE-1513 and DIVE-1614, both the bare word "denied", both true denials —
# and ZERO carry "better". So on the entire recorded population this rule fires
# twice and is right both times.
# Note the scope: that is a statement about answers ALREADY WRITTEN, not a
# guarantee about future phrasing. It is why the advisory below exists.
#
# Returns 0 for BOUNCE, 1 for ADVANCE. Sets _LOOP_BOUNCE_AMBIGUOUS=1 when the
# answer ADVANCES but carries a trigger word later on, so the caller can say so.
_LOOP_BOUNCE_STEMS='reject|rejects|rejected|rejecting|deny|denies|denied|denying|decline|declines|declined|declining|better'
_loop_answer_is_bounce() {
  local _v="${1:-}" _first="" _seg=""
  _LOOP_BOUNCE_AMBIGUOUS=0
  _first=$(printf '%s' "$_v" | grep -m1 -v '^[[:space:]]*$' || true)
  _first="${_first#"${_first%%[![:space:]]*}"}"
  # THE DECISION SEGMENT: the first non-blank line, cut at the first em-dash,
  # colon, semicolon, comma or sentence stop. Everything after that is the
  # REASONING, and the reasoning is where the false positives live.
  _seg="${_first%%[—:;,.]*}"
  if grep -qE "\b(${_LOOP_BOUNCE_STEMS})\b" <<<"$_seg"; then
    return 0
  fi
  # Advancing — but say so when the vocabulary appears anywhere, rather than
  # silently choosing. This is the compatibility window: it surfaces the real
  # population before anything is gated on it
  # (community/wiki/a-control-partitions-a-population-and-populations-drift.md).
  grep -qE "\b(${_LOOP_BOUNCE_STEMS})\b" <<<"$_v" && _LOOP_BOUNCE_AMBIGUOUS=1
  return 1
}

# _secret_gate_provided_msg <ident> <KEY[,KEY...]> <connector> — the one line a
# seat is sent when its secret gate is answered: WHERE the value now is.
# DIVE-10644 (box report 212123121013): a project-<app> connector never writes
# <connectors>/project-<app>.env. Its value goes to the app's own env file
# (_secret_project_file, DIVE-5664), so the notice that named the connectors
# file sent the seat to a root-only path that did not exist while the key sat
# in the app folder. It now names the file the write used. Every other
# connector prints exactly what it printed before.
_secret_gate_provided_msg() {
  local ident="$1" _ping_sk="$2" _ping_conn="$3" pingmsg _ping_pf
  local _ping_dir="${CONNECTORS_DIR:-/etc/5dive/connectors}"
  if [[ ( "$_ping_conn" == tools || "$_ping_conn" == team-* || "$_ping_conn" == agents-* ) && -n "$_ping_sk" ]]; then
    # DIVE-10041: a team's logins reach this team's agents the same way.
    # DIVE-5370: the tools store is every agent's environment (BASH_ENV).
    pingmsg="${ident} secret gate provided — \$${_ping_sk} is set in your environment from your next command. Resume the task and use it from there, NOT from the task."
    # DIVE-7184: a gate that asked for several keys.
    [[ "$_ping_sk" == *,* ]] && pingmsg="${ident} secret gate provided — \$${_ping_sk//,/, \$} are set in your environment from your next command. Resume the task and use them from there, NOT from the task."
  elif [[ "$_ping_conn" == project-* && -n "$_ping_sk" ]]; then
    # A project value is always one line (the write refuses anything else), so
    # there is no .d/ file to name. A folder that is gone falls to the plain line.
    if _ping_pf=$(_secret_project_file "$_ping_conn" 2>/dev/null); then
      pingmsg="${ident} secret gate provided — ${_ping_sk} is in ${_ping_pf} on this box (the app's own env file). Resume the task and load it from there, NOT from the task."
      [[ "$_ping_sk" == *,* ]] && pingmsg="${ident} secret gate provided — ${_ping_sk//,/, } are in ${_ping_pf} on this box (the app's own env file). Resume the task and load them from there, NOT from the task."
    else
      pingmsg="${ident} secret gate marked provided — resume the task and load the key from where it was placed (its .env / your own channel), NOT from the task."
    fi
  elif [[ -n "$_ping_sk" && -n "$_ping_conn" ]] \
     && grep -qxF "${_ping_sk}_FILE=${_ping_dir}/${_ping_conn}.d/${_ping_sk}" "${_ping_dir}/${_ping_conn}.env" 2>/dev/null; then
    # DIVE-5384: a value of several lines is its own file, named from the .env.
    pingmsg="${ident} secret gate provided — ${_ping_sk} spans several lines, so it is the file ${_ping_dir}/${_ping_conn}.d/${_ping_sk} on this box (${_ping_conn}.env names it as ${_ping_sk}_FILE). Resume the task and load it from there, NOT from the task."
  elif [[ -n "$_ping_sk" && -n "$_ping_conn" ]]; then
    pingmsg="${ident} secret gate provided — ${_ping_sk} is in ${_ping_dir}/${_ping_conn}.env on this box. Resume the task and load it from there, NOT from the task."
  else
    pingmsg="${ident} secret gate marked provided — resume the task and load the key from where it was placed (its .env / your own channel), NOT from the task."
  fi
  printf '%s' "$pingmsg"
}

# ── DIVE-4537 — THE ITERATION-CAP ANSWER IS THE LOOP'S RESUME VERB ───────────
#
# The two-strike escalation (`task reject` at max_iterations, src/task/delivery.sh)
# is not an inbox item: it is the ONLY artifact that can restart the loop it
# stopped. Answering it used to clear the question and change nothing else — the
# row kept `iteration == max_iterations`, kept no maker, and the reclaimer handed
# it back to the verifier, the one seat forbidden to build it. Executing the
# disposition by hand is three verbs in a forced order (`task verifier
# --max-iters=<n+1>`, then `need --withdraw`, then `task reject`) and the lead who
# answers holds none of them, so on DIVE-4520 the decision "keep going" sat
# written on the row from 12:25Z to 13:48Z. Measured and written up in
# community/wiki/a-withdrawn-iteration-cap-gate-leaves-the-loop-with-no-owner-and-no-resume-verb.md.
#
# So the answer performs the resume. Which way it resumes is read from the
# DECISION SEGMENT — the first non-blank line up to its first dash/colon/comma/
# stop — for the same reason _loop_answer_is_bounce reads it there: the reasoning
# that follows is where the false positives live ("keep going" appears in the
# prose of a drop as often as in a keep).
#
# DROP WINS A TIE. An answer whose opening segment carries both vocabularies is
# ambiguous, and of the two mistakes, resuming work a lead meant to stop spends a
# maker's whole pass, while stopping work a lead meant to continue is visible on
# the board the same hour and costs one `task reject` to undo.
#
# A NEGATED SEGMENT IS NOT A VERB (DIVE-4537 iteration 2). "do not keep going"
# carries no drop stem, so stem-matching alone read it as a RESUME — the
# expensive direction, and the exact inversion of what was answered. Flipping on
# a negation instead ("it means the other one") only moves the guess: "don't drop
# it" would then resume, which is the expensive direction again, decided off free
# prose. So a negation particle in the decision segment makes the answer
# AMBIGUOUS and the row does not move — the branch that already exists, that
# already names the two words that work, and that costs one more tap instead of a
# maker's whole pass. Neither shipped option can be negated (they are the two
# literal buttons, graded in section D), so this can only fire on free text.
_ESC_RESUME_STEMS='keep|keeps|continue|continues|carry|resume|resumes|another|again|proceed|go'
_ESC_DROP_STEMS='drop|drops|dropped|cancel|cancels|abandon|abandons|stop|stops|kill|scrap|shelve|bin'
_ESC_NEGATION_RX="\b(not|never|cannot|no|nope|dont|doesnt|wont)\b|n't"
_task_escalation_answer_verb() {   # <answer value> -> "resume" | "drop" | ""
  local _v="${1:-}" _first="" _seg=""
  _first=$(printf '%s' "$_v" | grep -m1 -v '^[[:space:]]*$' || true)
  _first="${_first#"${_first%%[![:space:]]*}"}"
  _seg="${_first%%[—:;,.]*}"
  _seg=$(printf '%s' "$_seg" | tr '[:upper:]' '[:lower:]')
  if grep -qE "$_ESC_NEGATION_RX" <<<"$_seg"; then printf ''; return 0; fi
  if grep -qE "\b(${_ESC_DROP_STEMS})\b" <<<"$_seg"; then printf 'drop'; return 0; fi
  if grep -qE "\b(${_ESC_RESUME_STEMS})\b" <<<"$_seg"; then printf 'resume'; return 0; fi
  printf ''
}

# Is THIS row's open gate the one the iteration cap filed? Structural, and both
# conjuncts are needed. The shared stuck-loop predicate alone would make every
# decision gate on a capped row a resume token — a filer legitimately asking
# "which of these two approaches" on a stalled loop must not bounce the row by
# being answered. The options string alone would fire on a row that is not at its
# cap, where there is nothing to resume.
_task_escalation_gate_open() {   # <row id> -> 0 when the open gate is the cap escalation
  local _eg_id="${1:-}" _eg
  [[ "$_eg_id" =~ ^[0-9]+$ ]] || return 1
  declare -F _task_stuck_loop_pred >/dev/null 2>&1 || return 1
  _eg=$(db "SELECT CASE WHEN $(_task_stuck_loop_pred)
                     AND COALESCE(maker_agent,'') <> ''
                     AND COALESCE(need_options,'') = $(sqlq "${_ESCALATION_OPTIONS:-}")
                   THEN 1 ELSE 0 END FROM tasks WHERE id=${_eg_id};" 2>/dev/null) || return 1
  [[ "$_eg" == "1" ]]
}

# ── DIVE-4537 iteration 2 — THE EXECUTOR, BECAUSE A TYPED ANSWER IS NOT THE ────
#    ONLY WAY THIS GATE GETS ANSWERED
#
# Iteration 1 put the resume inside `cmd_task_answer`, and that is one of FIVE
# writers of `need_answer` on this gate. The other four are the auto-clears —
# `auto:t0`, `auto:precedent`, `auto:record` (src/task/need.sh) and `auto:ttl`
# (src/cmd_heartbeat.sh) — and every one of them applies the answer with a DIRECT
# `UPDATE tasks SET need_answer=…` and returns, deliberately (their comments say
# "never cmd_task_answer": going through it would mint a human nonce no human
# produced). So the most likely way this gate is answered at all skipped the verb
# entirely: measured at 388a2610 with the code default `track_record on` and a
# promoted filer, a reject at the cap came back `answered_by=auto:record,
# answer=keep going` on a row still at `iteration == max_iterations`, still held
# by the VERIFIER, with no bounce stamp — DIVE-4520's stall, now with no human
# and no lead anywhere in the path to notice it. All three seats that file these
# (quinn 93%, dev 94%, ops 100%) are promoted on this host today.
#
# THE DISPOSITION IS THEREFORE A FUNCTION, CALLED ONCE PER WRITER, never a second
# copy at each site: a stop that is not also a start is a stall with a receipt,
# and the receipt is what makes it invisible.
#
# It is SELF-GUARDING — it returns 1 on any row whose open gate is not the cap
# escalation — so a caller needs no copy of the predicate either, and adding the
# call to a fifth writer is one line.
#
# IT DOES NOT NOTIFY. The ping policy belongs to the caller and the two callers
# differ: a typed answer redirects the gate-cleared ping it was already sending
# to the maker, while an auto-clear's whole contract is that nobody is pinged —
# it uses `routing_receipt`, the same hand-over receipt the ordinary reject bounce
# sends, which is a routing fact rather than a question. See
# `_task_escalation_auto_apply` below.
#
# Outputs land in _ESC_EXEC_VERB / _ESC_EXEC_MAKER / _ESC_EXEC_MAXI because bash
# returns one integer and the caller needs three strings.
_task_escalation_execute() {   # <row id> <ident> <answer value> <answered by> -> 0 when this gate is the cap escalation
  _ESC_EXEC_VERB=""; _ESC_EXEC_MAKER=""; _ESC_EXEC_MAXI=""
  local _x_id="${1:-}" _x_ident="${2:-}" _x_value="${3:-}" _x_by="${4:-}" _esc_iter=""
  _task_escalation_gate_open "$_x_id" || return 1
  _ESC_EXEC_VERB=$(_task_escalation_answer_verb "$_x_value")
  _ESC_EXEC_MAKER=$(db "SELECT COALESCE(maker_agent,'') FROM tasks WHERE id=${_x_id};")
  _esc_iter=$(db  "SELECT COALESCE(iteration,0)    FROM tasks WHERE id=${_x_id};")
  case "$_ESC_EXEC_VERB" in
    resume)
      # THE CAP IS RAISED FIRST, and that ordering is not cosmetic: with
      # iteration still == max_iterations the maker's next bounce would re-fire
      # this very escalation on the pass meant to close the row — the gate you
      # just retired, re-sent. `+1` and not `+2`: one more pass is what was
      # decided, and the next stop is a decision worth taking again.
      #
      # `handoff_ack_at=NULL, handoff_rejected_at=now` is the reject rail's own
      # bounce stamp (src/task/delivery.sh), copied so a resumed row is
      # indistinguishable from an ordinary bounce to every reader downstream —
      # the reclaimer, `task show`, and the "was there a reject since the last
      # delivery" question DIVE-2624 added that column to answer. `result` is
      # untouched: it holds the verifier's last FINDING/FIX, which is the entire
      # instruction for the pass being authorised here.
      db "UPDATE tasks SET
            max_iterations=CASE WHEN COALESCE(max_iterations,0) <= COALESCE(iteration,0)
                                THEN COALESCE(iteration,0)+1 ELSE max_iterations END,
            status='todo', assignee=$(sqlq "$_ESC_EXEC_MAKER"), started_at=NULL,
            handoff_ack_at=NULL, handoff_rejected_at=datetime('now'), done_at=NULL
          WHERE id=${_x_id} AND status NOT IN ('done','cancelled');"
      _ESC_EXEC_MAXI=$(db "SELECT COALESCE(max_iterations,0) FROM tasks WHERE id=${_x_id};")
      _task_store_audit_log "task answer loop-resume" ok 0 -- \
        "task=$_x_ident" "verb=resume" "maker=${_ESC_EXEC_MAKER}" \
        "iteration=${_esc_iter}" "max_iterations=${_ESC_EXEC_MAXI}" "answered_by=${_x_by}" || true
      ;;
    drop)
      # Through the shared close funnel, never a hand-rolled UPDATE: cancelling
      # is a session close, a run close, a dependent cascade and a worktree
      # reclaim as well as a status write, and a second copy of that list is a
      # copy that stops matching. Subshell + suppressed output because the funnel
      # prints its own receipt and this command owes exactly one. The row's
      # `result` already carries the verifier's findings, so --result only fills
      # a genuinely empty field.
      local _esc_prev_result
      _esc_prev_result=$(db "SELECT COALESCE(result,'') FROM tasks WHERE id=${_x_id};")
      local -a _esc_cancel=(cmd_task_cancel "$_x_id")
      [[ -n "$_esc_prev_result" ]] || _esc_cancel+=("--result=Dropped at the two-strike stop — ${_x_by} chose to stop the work rather than take another pass.")
      if ( "${_esc_cancel[@]}" ) >/dev/null 2>&1; then
        _task_store_audit_log "task answer loop-drop" ok 0 -- \
          "task=$_x_ident" "verb=drop" "iteration=${_esc_iter}" "answered_by=${_x_by}" || true
      else
        # The answer is already durable; say the second half did not land rather
        # than fail a gate that is answered, or lie about the row's state.
        warn "${_x_ident}: the stop was answered 'drop it' but the cancel did not apply — the row is still open. Close it with '5dive task cancel ${_x_ident} --result=\"…\"'."
        _task_store_audit_log "task answer loop-drop" "failed" 0 -- \
          "task=$_x_ident" "verb=drop" "answered_by=${_x_by}" || true
      fi
      ;;
    *)
      # Neither vocabulary in the decision segment. Do NOT guess: the two
      # outcomes are opposite and the answer is on the row for a person to read.
      warn "${_x_ident}: this is the stop a review loop hit at its iteration cap, and the answer does not open with either outcome, so the loop was NOT restarted or dropped. Answer again with 'keep going' or 'drop it' in the first words: '5dive task answer ${_x_ident} --value=\"keep going\"'."
      _task_store_audit_log "task answer loop-ambiguous" ok 0 -- \
        "task=$_x_ident" "answered_by=${_x_by}" || true
      ;;
  esac
  return 0
}

# The auto-clear callers' one line. Fires the SAME hand-over receipt the ordinary
# reject bounce fires (src/task/delivery.sh) — a routing fact, not a question, so
# the auto-clear's "nobody was pinged" contract is intact — and hands back the
# clause each site appends to its own success message, because a receipt saying
# only "applied: keep going" is the receipt that made this invisible the first
# time.
#
# `declare -F` and the trailing `|| true` at every call site are the additive-only
# contract, not belt-and-braces: a tree that sources a SUBSET of src/ (which is
# what most harnesses do, and what src/cmd_heartbeat.sh's own harnesses do) has no
# answer.sh, and bash turns a missing function into rc=127 on a clear that had
# already succeeded.
#
# THE CLAUSE COMES BACK IN A VARIABLE, NOT ON STDOUT, and that is not a style
# choice: `routing_receipt` prints its own line to stdout, so a caller capturing
# this function in `$(…)` would swallow the receipt into its own success message
# instead of emitting it. The receipt has to be printed from the caller's own
# stdout, which means this function cannot be a command substitution.
#
# `_ESC_AUTO_NOTE` is DECLARED IN src/header.sh (core), not here. A cross-module
# read of a top-level variable is what __MODDEPS is for, and cmd_heartbeat reads
# this one — declaring it at column 0 in this module made every `heartbeat ls`
# drag six lazy modules in. See the comment on the declaration for the numbers.
_task_escalation_auto_apply() {   # <row id> <ident> <answer> <provenance> -> sets _ESC_AUTO_NOTE
  _ESC_AUTO_NOTE=""
  declare -F _task_escalation_execute >/dev/null 2>&1 || return 1
  _task_escalation_execute "$@" || return 1
  case "$_ESC_EXEC_VERB" in
    resume)
      _ESC_AUTO_NOTE=$(printf ' The stop it answers is EXECUTED: the row is back with maker %s for one more pass (cap now %s).' \
        "$_ESC_EXEC_MAKER" "$_ESC_EXEC_MAXI")
      routing_receipt "$2" "$_ESC_EXEC_MAKER" "now owns it (the two-strike stop was lifted)" 2>/dev/null || true
      ;;
    drop)
      _ESC_AUTO_NOTE=' The stop it answers is EXECUTED: the row is cancelled and the review findings kept.'
      ;;
    *) return 1 ;;
  esac
  return 0
}


# ── DIVE-3128: a button tap, attributed and recorded ─────────────────────────
#
# WHO the tapping Telegram uid IS. Resolution order, widest evidence first:
#
#   1. ${STATE_DIR}/humans.json  — `{"humans": {"<tg-uid>": "<name>"}}`. An
#      explicit operator-maintained map. It is the only source that can give a
#      person the name the org actually calls them, so it wins.
#   2. the Telegram @username carried on the SAME callback. Telegram owns this
#      field; the relaying bot cannot set it for someone else. Shape-checked to
#      Telegram's own handle grammar so nothing exotic reaches a provenance
#      string.
#   3. `tg:<uid>` — the honest non-answer.
#
# RUNG 3 IS THE POINT OF THE LADDER, not its fallback embarrassment. The defect
# this closes is a row that named the WRONG principal, not a row that named
# nobody: `human:tg:1234567890` says "a person we have not put a name to tapped
# this", which a reader can act on, and it cannot collide with a roster name
# because agent names are bare tokens and this one carries a colon. There is
# deliberately no rung that falls back to the RELAYING AGENT'S name — that rung
# is precisely DIVE-3045.
#
# The map file is read at CALL time, not resolved at source time, so a harness
# that sets STATE_DIR after sourcing (every harness in tests/) points at its own
# fixture rather than the box's.
_gate_tap_human_name() {
  local uid="${1:-}" uname="${2:-}" mapped=""
  [[ "$uid" =~ ^-?[0-9]{1,20}$ ]] || { printf ''; return 1; }
  local map="${HUMANS_MAP:-${STATE_DIR}/humans.json}"
  if [[ -r "$map" ]]; then
    mapped=$(jq -r --arg u "$uid" '(.humans[$u] // empty)' "$map" 2>/dev/null || true)
    # A mapped value still has to be a plain token: this string is about to be
    # concatenated into `human:<name>` and stored as provenance, and a mapping
    # file carrying `lodar human:root` would forge a second field.
    [[ "$mapped" =~ ^[A-Za-z][A-Za-z0-9_.-]{0,31}$ ]] && { printf '%s' "$mapped"; return 0; }
  fi
  uname="${uname#@}"
  # Telegram's own handle rule: 5-32 chars, letters/digits/underscore, letter
  # first. Same grammar cmd_telegram_resolve_handle validates against.
  [[ "$uname" =~ ^[A-Za-z][A-Za-z0-9_]{4,31}$ ]] && { printf '%s' "$uname"; return 0; }
  printf 'tg:%s' "$uid"
}

# DIVE-11956: the refusal's way out when the cited message is this bot's own. For a
# button tap the plugin hands the seat the id of the BOT's message, so --channel-msg
# can never pass, and a seat told only that went on to answer with no proof at all
# and was recorded as the decider. Prints nothing for any other refusal.
#
# WORDS ONLY; no proof rule moves. Below tier 2 the verified chat already clears
# (DIVE-1305) and the tap flags name the person. At tier 2 it does not, and a tap on
# a seat's own button carries no nonce, so the way out is the gate's OWN card: this
# sends it, and the tap on it is the proof.
_gate_tap_citation_hint() { # <ident> <need_type> <tier> <value> <chat_id> <message_id>
  [[ "${TASK_CS_OWN_BOT:-0}" == "1" ]] || return 0
  if [[ "$3" == "2" ]]; then
    printf ". If they tapped a button of yours: a tier-2 question needs their tap on its own card. Send the card to them with: sudo 5dive task inbox --send --channel-proof=%s --only=%s   (their tap there records the answer as theirs; do not answer it yourself)" "$5" "$1"
    return 0
  fi
  # The human-class types refuse an agent uid before the proof counts.
  local pre=""
  case "$2" in approval|manual|access|secret) pre="sudo " ;; esac
  printf ". If they tapped a button under that message, drop --channel-msg and run: %s5dive task answer %s --value=%s --channel-proof=%s --tap-uid=%s --tap-msg=%s   (without the proof flags the answer is recorded as yours, not theirs)" \
    "$pre" "$1" "$(_gate_shell_word "$4")" "$5" "$5" "$6"
}

# THE TAP LEDGER. Before this, an inline-button tap was the LEAST logged path in
# the system for the control that is supposed to be the most rigorously evidenced:
# the callback arrived, a `task answer` ran, and the only trace was whatever the
# answer itself stored. Reconstructing "did a human really press this, and which
# human" meant reading someone else's shell history.
#
# Append-only JSONL next to the other append-only ledgers (the council's
# veto-audit.jsonl), same permissions posture: 0600, root-owned when we are root.
# Best-effort by construction — a box that cannot write this file must not lose a
# human's answer over it — but "best effort" here means the WRITE may fail, never
# that the call is skipped.
#
# THE RAW NONCE IS NEVER WRITTEN. `human_nonce_hash` is hash-only at rest for the
# reason DIVE-916 gives, and a ledger that recorded the presented nonce would undo
# that at a second address. We record only WHETHER one was presented.
# DIVE-7765: THE LEDGER IS ROOT-OWNED, AND MOST TAPS ARRIVE AS AN AGENT. Before
# this, the append was `printf >>"$log" 2>/dev/null || return 0`: the redirection
# fails before `2>/dev/null` applies, so a non-root relay printed a raw
# "Permission denied" after `OK`, wrote nothing, and returned 0. Once root had
# created the file (0600 root:root), the ledger recorded ONLY root-run answers --
# on a box where agents relay taps, none of them (box bug 729). Now:
#   1. a writer that CAN append (root, or the file/dir is its own) appends, with
#      the redirection's own error captured, not leaked;
#   2. anyone else hands the line to root over `_audit_append`, the same
#      no-argument NOPASSWD primitive every seat already holds for the audit log,
#      with the gate-tap sink named on STDIN (sudoers matches argv exactly, so a
#      sink in argv would be refused on every standard seat), and root appends it
#      with ownership intact (_audit_append_stdin -> _gate_tap_append_root);
#   3. if neither lands, it SAYS SO: TASK_TAP_LOGGED=0 + TASK_TAP_LOG_WHY reach the
#      OK line and its JSON, and the miss is written to the audit log.
# NOT 0660 root:claude: every seat is in group claude, so that would let any agent
# rewrite the ledger it exists to make trustworthy.
TASK_TAP_LOGGED="" TASK_TAP_LOG_WHY=""
_gate_tap_direct_append() { # <log> <line> -- 0 when the line landed
  local log="$1" line="$2" dir="${1%/*}"
  [[ -d "$dir" ]] || mkdir -p "$dir" 2>/dev/null || return 1
  if ! _gate_is_root; then
    if [[ -e "$log" ]]; then [[ -w "$log" ]] || return 1
    else [[ -w "$dir" ]] || return 1
    fi
  fi
  { printf '%s\n' "$line" >>"$log"; } 2>/dev/null || return 1
  chmod 0600 "$log" 2>/dev/null || true
  if _gate_is_root; then chown root:root "$log" 2>/dev/null || true; fi
  return 0
}
# The one call that crosses to root. The argv is EXACTLY the standard seat's
# grant (no argument); the sink header and the record travel on stdin.
_gate_tap_priv_append() { # <line>
  printf '%s\n%s\n' "$AUDIT_SINK_GATE_TAP" "$1" | sudo -n /usr/local/bin/5dive _audit_append >/dev/null 2>&1
}
_gate_tap_log() {
  TASK_TAP_LOGGED=0 TASK_TAP_LOG_WHY=""
  local log="${GATE_TAP_LOG:-${STATE_DIR}/gate-taps.jsonl}"
  local line
  line=$(jq -cn \
    --arg ts        "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
    --arg ident     "${1:-}" \
    --arg tier      "${2:-}" \
    --arg type      "${3:-}" \
    --arg tap_uid   "${4:-}" \
    --arg tap_user  "${5:-}" \
    --arg tap_msg   "${6:-}" \
    --arg relay     "${7:-}" \
    --arg resolved  "${8:-}" \
    --arg stamp     "${9:-}" \
    --arg nonce     "${10:-}" \
    --arg verdict   "${11:-}" \
    --arg via       "${12:-}" \
    '{ts:$ts, gate:$ident, tier:$tier, type:$type, tap_uid:$tap_uid,
      tap_username:$tap_user, tap_message_id:$tap_msg, relay_agent:$relay,
      resolved_human:$resolved, resolved_via:$via, stamped_as:$stamp,
      human_proof:$nonce, verdict:$verdict}' 2>/dev/null) \
    || { TASK_TAP_LOG_WHY="the tap record could not be built"; line=""; }
  if [[ -n "$line" ]]; then
    if _gate_tap_direct_append "$log" "$line"; then TASK_TAP_LOGGED=1; return 0; fi
    if ! _gate_is_root && _gate_tap_priv_append "$line"; then TASK_TAP_LOGGED=1; return 0; fi
    if _gate_is_root; then TASK_TAP_LOG_WHY="the tap ledger ${log} could not be appended"
    else TASK_TAP_LOG_WHY="the tap ledger ${log} is not writable by $(id -un 2>/dev/null || echo this seat) and the root relay (sudo 5dive _audit_append) refused it or is not granted"
    fi
  fi
  _task_store_audit_log "task answer tap-ledger" error 0 -- \
    "task=${1:-}" "tap_uid=${4:-}" "relay_agent=${7:-}" "reason=tap not recorded" \
    "detail=${TASK_TAP_LOG_WHY}" 2>/dev/null || true
  return 0
}

# DIVE-7765: the ROOT half of the relay, reached only as `sudo 5dive _audit_append`
# with the gate-tap sink header and one JSON line on stdin (_audit_append_stdin).
# It accepts a line ONLY when it describes an answer that really landed: the
# named gate is answered, within the last 10 minutes, and the row's persisted
# `need_answered_by` is exactly the line's `stamped_as`. So a seat can relay the record of an answer that happened, never
# invent a tap for a gate nobody answered. `appended_by` is stamped from SUDO_USER
# here, overwriting anything the caller sent, so the ledger says which seat
# relayed it.
_gate_tap_append_root() { # <line>
  local line="$1" ident stamp persisted
  _gate_is_root || return 1
  ident=$(jq -r 'if type=="object" then (.gate // "") else "" end' <<<"$line" 2>/dev/null) || return 1
  [[ "$ident" =~ ^[A-Za-z][A-Za-z0-9]*-[0-9]+$ ]] || return 1
  stamp=$(jq -r '.stamped_as // ""' <<<"$line" 2>/dev/null) || return 1
  tasks_db_init >/dev/null 2>&1 || return 1
  persisted=$(db "SELECT COALESCE(need_answered_by,'') FROM tasks WHERE ident=$(sqlq "$ident") AND need_answered_at IS NOT NULL AND need_answered_at >= datetime('now','-10 minutes') LIMIT 1;" 2>/dev/null) || return 1
  [[ -n "$persisted" && "$persisted" == "$stamp" ]] || return 1
  line=$(jq -c --arg u "${SUDO_USER:-unknown}" '.appended_by=$u' <<<"$line" 2>/dev/null) || return 1
  _gate_tap_direct_append "${GATE_TAP_LOG:-${STATE_DIR}/gate-taps.jsonl}" "$line"
}

# ── DIVE-3160: `_task_answer` — the delegated, SIGNED gate clear ─────────────
#
# THE DEFECT. A cli-scoped lead can CLEAR a gate it cannot SIGN. cmd_task_answer
# signs the DIVE-756 closure in-process only at EUID 0; every other caller shells
# out to `sudo -n 5dive gate-proof sign`, and a cli-scoped seat holds no grant for
# it (its own `_sig_why` string says so, a few hundred lines below). Signing is
# best-effort by design, so the answer LANDS UNSIGNED and `require_sig=1` on the
# push/deploy root executors refuses it later — on the MAKER's next round-trip,
# with a message about tampering. Standing to clear and capability to sign were
# decided in two different places and nothing lined them up.
#
# WHY NOT THE OBVIOUS FIX — this is the load-bearing paragraph. "Grant a narrow
# root verb that seals the STORED ROW" reads far safer than `gate-proof sign` over
# stdin, and is not safer at all: /var/lib/5dive/tasks/tasks.db is `rw-rw----
# root:claude` and EVERY agent seat is in group `claude` (measured 2026-08-10 on
# both a cli-scoped seat and a root-all one), so a caller writes
# `need_answered_by='human:lodar'` with plain sqlite3 FIRST and then asks for the
# seal. tasks_db.sh's own note — "a raw-sqlite write that never ran
# cmd_task_answer leaves an unsigned/invalid row that gate-proof verify flags" —
# is the reason this HMAC exists at all. Narrowing the ARGUMENT (stdin -> ident)
# changes the transport and never the trust: the payload is caller-authored
# either way. The question is not what the verb accepts, it is who authored the
# bytes it will attest to.
#
# So this primitive signs at ANSWER time, from facts it establishes ITSELF:
#
#   1. EUID 0 or refuse — reachable only through the exact-path NOPASSWD grant.
#   2. WHO comes from SUDO_UID under sudo's env_reset, never argv, never --from.
#      `_gate_uid_to_agent` fails closed on anything that is not an `agent-*` row.
#   3. STANDING is re-derived AS ROOT FROM THE ROW (routed_reviewer, or the
#      sealed constitution's standing lead) — never from anything the caller
#      passed. Identity alone is not enough: a lead with standing on gate X must
#      not clear gate Y. (_gh_do's posture, and main's condition 1.)
#   4. It cannot stamp `human:*`. An agent-invoked path is by definition not a
#      human tap, so the human-evidence flags are REFUSED here and `human` is
#      additionally forced to 0 inside cmd_task_answer for this path (main's
#      condition 2 — the DIVE-916/1115/2224 forged-human residual is a known open
#      threat and a new root path must not become a fresh entrance to it).
#   5. cmd_task_answer then runs its OWN authorization unchanged, at EUID 0, and
#      signs in-process. Every check above is a SUBSET guard that refuses EARLIER;
#      this primitive grants nothing and cannot widen who may clear what.
#
# SELF-CLEAR (main's open design question, settled here): a maker may not have its
# own gate signed, and the maker is `maker_agent` — the loop spec's maker — NEVER
# `assignee`. On DIVE-2159, the acceptance row for this ticket, `assignee` is the
# VERIFIER (main2) and `maker_agent` is dev: a self-clear check keyed on assignee
# would have refused the one legitimate clear this whole ticket exists to make
# signable. When a row names no maker the check stays SILENT rather than guessing
# from assignee — a guess in that column is exactly the error just described.
# Every argument to `task answer` that can raise `human`, or that names an actor
# the caller was not measured to be. A PREDICATE over ONE argument, so the harness
# can grade the exact list the executor loops over rather than a copy of it — and
# a source tripwire in that harness asserts the loop still calls this, because the
# usual failure of an extracted check is a call site that quietly stops using it.
_task_answer_forbidden_flag() {
  case "${1:-}" in
    --human|--human-proof=*|--channel-proof=*|--channel-msg=*|--tap-uid=*|--tap-username=*|--tap-msg=*|--relay-agent=*|--from=*|--drop-link=*) return 0 ;;
  esac
  return 1
}

cmd_task_answer_delegated() {
  _gate_is_root || fail "$E_PERMISSION" "_task_answer is a privileged internal primitive (reachable only through the exact-path NOPASSWD grant)."

  # Parameters over stdin, NUL-separated, never argv (main's condition 3): nothing
  # gate-bearing lands in the process table, and the grant stays an exact command
  # path with no wildcard, so it holds identically under classic sudo and sudo-rs.
  # Same shape as _push_do and _gh_do.
  local -a args=(); local a
  while IFS= read -r -d '' a; do args+=("$a"); done
  (( ${#args[@]} )) || fail "$E_VALIDATION" "_task_answer got no arguments on stdin."

  # (2) WHO — the kernel's view of the DELEGATING caller. sudo's env_reset means
  # SUDO_UID here was set by sudo itself; a caller-supplied one is stripped before
  # this process starts. A root-all seat could of course forge it, but that seat
  # can already reach `gate-proof sign` directly — this grant hands it nothing new.
  local _ruid="${SUDO_UID:-}"
  [[ "$_ruid" =~ ^[0-9]+$ ]] \
    || fail "$E_AUTH_REQUIRED" "_task_answer: no SUDO_UID — reach this primitive through sudo from an agent seat, never as root directly (a root caller has no delegating agent to attribute the clear to)."
  [[ "$_ruid" != "0" ]] \
    || fail "$E_AUTH_REQUIRED" "_task_answer: SUDO_UID is root, which is not an agent seat."
  local _actor; _actor=$(_gate_uid_to_agent "$_ruid")
  [[ -n "$_actor" ]] \
    || fail "$E_AUTH_REQUIRED" "_task_answer: uid ${_ruid} owns no agent-* passwd row, so this clear has no attributable agent."

  # (4) NEVER human:*. Refused by NAME here so the refusal is greppable and lands
  # before any write; `human=0` is forced again inside cmd_task_answer so a flag
  # added later cannot reopen this.
  for a in "${args[@]}"; do
    _task_answer_forbidden_flag "$a" \
      && fail "$E_VALIDATION" "_task_answer refuses ${a%%=*}: an agent-invoked clear is never a human tap, and provenance here is derived from SUDO_UID rather than passed in. Use '5dive task answer' for a human-sourced answer."
  done

  local _ident=""
  for a in "${args[@]}"; do [[ "$a" == --* ]] && continue; _ident="$a"; break; done
  [[ -n "$_ident" ]] || fail "$E_VALIDATION" "_task_answer got no task ident on stdin."

  tasks_db_init
  # (3) STANDING, re-derived as root from the ROW. All four columns are
  # enum/agent-name/timestamp shaped, so the sqlite3 `|` separator is unambiguous.
  local _row
  _row=$(db "SELECT COALESCE(routed_reviewer,''),COALESCE(maker_agent,''),COALESCE(need_type,''),COALESCE(need_answered_at,'') FROM tasks WHERE ident=$(sqlq "$_ident") LIMIT 1;" 2>/dev/null || printf '')
  [[ -n "$_row" ]] || fail "$E_VALIDATION" "_task_answer: no task ${_ident}."
  local _rr _maker _ntype _answered _rest
  _rr="${_row%%|*}";     _rest="${_row#*|}"
  _maker="${_rest%%|*}"; _rest="${_rest#*|}"
  _ntype="${_rest%%|*}"; _answered="${_rest#*|}"

  [[ -n "$_ntype" ]]   || fail "$E_VALIDATION" "_task_answer: ${_ident} carries no gate."
  [[ -z "$_answered" ]] || fail "$E_CONFLICT" "_task_answer: the gate on ${_ident} was already answered at ${_answered} — answer-once has no re-sign path (re-file a fresh gate)."

  local _sl; _sl=$(_gate_standing_lead 2>/dev/null || printf '')
  if [[ "$_actor" != "$_rr" ]] && [[ -z "$_sl" || "$_actor" != "$_sl" ]]; then
    fail "$E_AUTH_REQUIRED" "_task_answer: ${_actor} holds no lead-clear standing on ${_ident} (routed reviewer: ${_rr:-<none>}). This primitive serves the lead-clear-that-cannot-sign case and nothing else."
  fi

  if [[ -n "$_maker" && "$_actor" == "$_maker" ]]; then
    fail "$E_AUTH_REQUIRED" "_task_answer: ${_actor} is the MAKER of ${_ident} — signing your own gate is a self-clear, refused here even when the row routes the clear back to you."
  fi

  TASK_ANSWER_DELEGATED=1
  cmd_task_answer "${args[@]}"
}

# DIVE-4609: a standard Telegram seat needs to relay the PAIRED HUMAN'S action,
# not exercise task authority as the agent. Bare `sudo 5dive task ...` is
# intentionally absent from the standard sudoers bundle, and `_task_answer`
# intentionally refuses every human-evidence flag. This sibling primitive is
# narrower than either: exact path/no argv, two operations only, caller derived
# from SUDO_UID, and the caller's own paired-human DM re-verified root-side.
cmd_task_channel_delegated() {
  _gate_is_root || fail "$E_PERMISSION" "_task_channel is a privileged internal primitive (reachable only through the exact-path NOPASSWD grant)."

  local -a wire=() args=(); local a op="" channel_proof="" positional=0
  while IFS= read -r -d '' a; do wire+=("$a"); done
  (( ${#wire[@]} >= 2 )) || fail "$E_VALIDATION" "_task_channel requires an operation and arguments on stdin."
  op="${wire[0]}"; args=("${wire[@]:1}")
  case "$op" in answer|clear-recs) ;; *) fail "$E_VALIDATION" "_task_channel allows only answer or clear-recs." ;; esac

  local ruid="${SUDO_UID:-}" actor=""
  [[ "$ruid" =~ ^[0-9]+$ && "$ruid" != 0 ]] \
    || fail "$E_AUTH_REQUIRED" "_task_channel requires sudo from an agent seat."
  actor=$(_gate_uid_to_agent "$ruid")
  [[ -n "$actor" ]] || fail "$E_AUTH_REQUIRED" "_task_channel caller uid ${ruid} is not an agent seat."

  for a in "${args[@]}"; do
    case "$a" in
      --channel-proof=*) _gate_channel_proof_parse "${a#*=}"; channel_proof="$TASK_CP_CHAT" ;;
    esac
    case "$op:$a" in
      answer:--value=*|answer:--human|answer:--human-proof=*|answer:--channel-proof=*|answer:--channel-msg=*|answer:--tap-uid=*|answer:--tap-username=*|answer:--tap-msg=*|answer:--relay-agent=*|answer:--from=telegram) ;;
      answer:--*) fail "$E_VALIDATION" "_task_channel answer refuses ${a%%=*}." ;;
      answer:*) positional=$((positional + 1)); (( positional == 1 )) || fail "$E_VALIDATION" "_task_channel answer accepts one task ident." ;;
      clear-recs:--channel-proof=*|clear-recs:--only=*|clear-recs:--from=telegram) ;;
      clear-recs:*) fail "$E_VALIDATION" "_task_channel clear-recs refuses ${a%%=*}." ;;
    esac
  done
  [[ -n "$channel_proof" ]] || fail "$E_AUTH_REQUIRED" "_task_channel requires paired-human channel proof."
  _gate_channel_proof_ok "$channel_proof" \
    || fail "$E_AUTH_REQUIRED" "_task_channel channel proof did not verify for agent ${actor}: ${TASK_CP_REASON:-unverified}."

  TASK_CHANNEL_DELEGATED=1
  case "$op" in
    answer)     cmd_task_answer "${args[@]}" ;;
    clear-recs) cmd_task_clear_recs "${args[@]}" ;;
  esac
}

# Caller half. _TASK_CHANNEL_ATTEMPTED distinguishes "not this path" from a
# privileged refusal: once the bridge has actually been EXERCISED -- proof
# supplied AND the grant present -- failure MUST NOT fall through to an
# unsigned/group-writable write. A seat that holds no grant never exercises it
# and is left on today's path (see the guard below).
_task_channel_try() {
  local op="$1"; shift
  _TASK_CHANNEL_ATTEMPTED=0
  _gate_is_root && return 1
  [[ -z "${TASK_CHANNEL_DELEGATED:-}" ]] || return 1
  local a has_proof=0
  for a in "$@"; do [[ "$a" == --channel-proof=* ]] && has_proof=1; done
  (( has_proof )) || return 1
  # DIVE-4609 iteration 2: NO GRANT IS "THIS PATH DOES NOT EXIST HERE", NOT A
  # REFUSAL. Every seat whose sudoers predates this change -- i.e. every
  # installed seat until it is re-rendered, plus every admin/root-all seat that
  # never needed the bridge -- has no `_task_channel` entry. Failing here did
  # not ADD a signed path to those seats, it REPLACED their working
  # unprivileged write with a hard E_PERMISSION. So leave _TASK_CHANNEL_ATTEMPTED
  # at 0 and fall through to today's path, byte for byte, exactly as the
  # sibling `_task_answer_try_delegated` does one function below.
  #
  # The hard refusal below stays for the case it was written for: the grant
  # EXISTS, so the caller's channel proof was handed to root and ROOT said no.
  # Falling through there would land the write unsigned behind a human proof
  # the primitive had just rejected.
  #
  # AND the same reason keeps a seat that can ALREADY SIGN off this rail
  # entirely, which is the other half of the same reject: on a root-all seat
  # `sudo -n -l` says yes to everything, so without this probe every admin seat
  # -- including the one carrying the box's own paired human -- would be
  # re-routed from today's in-process write onto a primitive whose flag
  # allowlist is deliberately narrower than `task answer`'s, and whose caller
  # check refuses any uid that is not an `agent-*` seat. The narrow rail exists
  # for the seat that cannot sign; a seat that can keeps today's path byte for
  # byte, exactly as `_task_answer_try_delegated` below decides the same thing
  # with the same probe.
  sudo -n -l /usr/local/bin/5dive gate-proof sign >/dev/null 2>&1 && return 1
  sudo -n -l /usr/local/bin/5dive _task_channel   >/dev/null 2>&1 || return 1
  _TASK_CHANNEL_ATTEMPTED=1
  local out rc=0
  out=$(printf '%s\0' "$op" "$@" | sudo -n /usr/local/bin/5dive _task_channel 2>&1) || rc=$?
  printf '%s\n' "$out"
  return "$rc"
}

# The caller half: reach for the SIGNED path when, and only when, this seat is one
# whose closures land unsigned today. A seat that can sign directly keeps today's
# path byte for byte — routing a root-all seat through the executor would silently
# apply the new refusals to flows that never had them, which is a policy change
# this ticket was not asked to make. Failing closed is free here: on any refusal we
# fall through to the existing path, which lands the answer exactly as it does
# today (unsigned, with the DIVE-2760 notice naming the cause) — so this can make
# a closure signed and can never make an answer fail.
_task_answer_try_delegated() {
  _gate_is_root                            && return 1   # root already signs in-process
  [[ -z "${TASK_ANSWER_DELEGATED:-}" ]]    || return 1   # no recursion from the executor
  sudo -n -l /usr/local/bin/5dive gate-proof sign >/dev/null 2>&1 && return 1
  sudo -n -l /usr/local/bin/5dive _task_answer    >/dev/null 2>&1 || return 1
  local _out _rc=0
  _out=$(printf '%s\0' "$@" | sudo -n /usr/local/bin/5dive _task_answer 2>&1) || _rc=$?
  if (( _rc == 0 )); then printf '%s\n' "$_out"; return 0; fi
  # It refused. Two different situations hide behind one exit code, so ASK THE ROW
  # rather than parse the message: if the gate is answered, the write landed and
  # re-running would trip answer-once or double-write; only an untouched gate may
  # fall through.
  local _ident="" a
  for a in "$@"; do [[ "$a" == --* ]] && continue; _ident="$a"; break; done
  if [[ -n "$_ident" ]]; then
    local _now; _now=$(db "SELECT COALESCE(need_answered_at,'') FROM tasks WHERE ident=$(sqlq "$_ident") LIMIT 1;" 2>/dev/null || printf '')
    if [[ -n "$_now" ]]; then printf '%s\n' "$_out"; return 0; fi
  fi
  warn "the signed clear (_task_answer) refused, so this answer will store UNSIGNED:"
  printf '%s\n' "$_out" | sed 's/^/  /' >&2
  return 1
}

# `_gate_expire_due <id> <ident>` — DIVE-4833. Resolve one gate whose deadline
# has passed. Idempotent: the UPDATE carries the expiry predicate, so a second
# call after the first writes nothing and emits nothing.
#
# IT FAILS CLOSED, AND THAT IS THE WHOLE POINT OF A DEADLINE. An approval nobody
# answered is NOT an approval. The row is resolved as `timeout`, which reads to
# the waiting agent as "not authorised" — the same direction as a deny, and
# deliberately not a separate third state the callers would each have to learn.
#
# STAMPED `auto:timeout`, which is load-bearing beyond legibility: the zero-human
# KPI counts `need_answered_by NOT LIKE 'auto:%'`, so a timeout can never be
# miscounted as a person having decided something. The signature column is left
# NULL for the same reason — nothing was signed, because nobody answered.
_gate_expire_due() {  # <id> <ident>
  local id="$1" ident="${2:-}" exp_at
  exp_at=$(db "SELECT COALESCE(need_expires_at,'') FROM tasks WHERE id=${id};" 2>/dev/null || printf '')
  local moved
  moved=$(db "UPDATE tasks SET
                need_answer='timeout',
                need_answered_at=datetime('now'),
                need_answered_by='auto:timeout',
                need_answer_sig=NULL
              WHERE id=${id} AND (${_GATE_EXPIRED_SQL});
            SELECT changes();" 2>/dev/null || printf '0')
  [[ "${moved:-0}" == "1" ]] || return 1
  _task_store_audit_log "gate.approval-timeout" ok 0 -- \
    "id=${id}" "task=${ident}" "expired_at=${exp_at}" "resolved=not-approved" 2>/dev/null || true
  return 0
}

# The refusal for an answer whose ask has been replaced since it was shown.
_task_answer_ask_moved() {  # <id> <ident> <ask id the caller saw>
  _task_store_audit_log "gate.answer-other-ask" refused 0 -- \
    "id=$1" "task=$2" "seen=$3" "now=$(db "SELECT COALESCE(need_asked_at,'') FROM tasks WHERE id=$1;")" 2>/dev/null || true
  fail "$E_CONFLICT" "$2: this question has changed since you opened it, so your answer was NOT applied. Read the new one and answer that."
}

cmd_task_answer() {
  local _tc_rc=0
  _task_channel_try answer "$@" || _tc_rc=$?
  (( _TASK_CHANNEL_ATTEMPTED )) && return "$_tc_rc"
  tasks_db_init
  # DIVE-3160: prefer the delegated SIGNED clear on a seat that cannot sign. Runs
  # before any parsing so the executor sees the caller's arguments verbatim.
  _task_answer_try_delegated "$@" && return 0
  local value="" value_set=0 from="" human=0 human_proof="" channel_proof="" channel_msg=""
  local tap_uid="" tap_username="" tap_msg="" relay_agent="" drop_link=""
  local ask_id="" ask_id_set=0
  local -a positional=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --value=*) value="${1#*=}"; value_set=1 ;;
      --from=*)  from="${1#*=}" ;;
      # DIVE-394: trusted human paths (the Telegram tap handler, the dashboard/API
      # exec) pass --human to mark the answer as human-sourced. Recorded as
      # provenance in need_answered_by; the enforced boundary for hard-line gates
      # is still root (below), so an agent passing --human gains nothing.
      --human)   human=1 ;;
      # DIVE-950: evidence-form (b), the DIVE-519 --proof token, is DROPPED — it
      # was agent-forgeable (`5dive gate-proof` mint is require_root only, so any
      # agent could `sudo`-mint a valid token: the easy one-sudo forge). The flag
      # is still PARSED but IGNORED — a rollout-safe no-op — so an in-flight caller
      # that still sends --proof=AUTO/<token> (an old dashboard/shelld mid-deploy)
      # does not hit "unknown flag"; it falls through to the surviving evidence
      # forms: (a) --human-proof nonce, or (c) a non-agent SUDO_UID.
      --proof=*) : ;;
      # DIVE-916: per-gate HUMAN nonce (from the Telegram tap callback_data /
      # dashboard payload) — the evidence form for the plugin-tap path, whose
      # SUDO_UID is the spawning agent. Verified against human_nonce_hash below.
      --human-proof=*) human_proof="${1#*=}" ;;
      # DIVE-1305: paired-human channel proof — a chat_id the trusted plugin
      # verified as the paired human's OWN verified DM (∈ access.json allowFrom).
      # Honored as human evidence ONLY for tier<2 gates (see below); a tier-2
      # hard gate (money/destructive/secret) NEVER accepts it and keeps its
      # per-gate button tap. This is the "go with recs from your own channel"
      # clear (lodar's chosen scope, DIVE-1305 decision 2026-07-16).
      --channel-proof=*) _gate_channel_proof_parse "${1#*=}"; channel_proof="$TASK_CP_CHAT" ;;
      # DIVE-2412: the message_id of the human's OWN message in that verified DM.
      # This is the citation the tier-2 form is built on: the chat id above says
      # WHICH conversation, and only this says the human actually spoke in it —
      # and it is checked against Telegram, not against the caller's word.
      --channel-msg=*) channel_msg="${1#*=}" ;;
      # DIVE-3128: WHO TAPPED, and WHOSE BOT CARRIED IT — two flags because they
      # are two facts. The tap handler reads both straight off Telegram's
      # `callback_query`: `.from.id` is the person who pressed the button and
      # `.from.username` is their handle, neither of which the relaying agent
      # chooses. Before this the relay's own identity was all that reached the
      # row and it wore the `human:` prefix (DIVE-3045).
      #
      # These are PROVENANCE, not authority. Nothing below is authorized by them:
      # a tap still clears a tier-2 gate on the DIVE-916 nonce or a non-agent
      # SUDO_UID exactly as before, and passing --tap-uid without that evidence
      # buys nothing. What they change is what the record SAYS about an answer
      # that was already going to land.
      --tap-uid=*)      tap_uid="${1#*=}" ;;
      --tap-username=*) tap_username="${1#*=}" ;;
      --tap-msg=*)      tap_msg="${1#*=}" ;;
      --relay-agent=*)  relay_agent="${1#*=}" ;;
      # DIVE-5319: the hash of the one-time drop link the owner just redeemed.
      # `secret _redeem` passes it; it counts only as _gate_drop_link_ok reads it
      # back from the root-only store (below), never on the caller's word.
      --drop-link=*)    drop_link="${1#*=}" ;;
      # DIVE-12320: which ask the person was looking at (the `ask_id` of `task
      # inbox|ls|show --json`). An answer to another one is refused below.
      --ask-id=*)       ask_id="${1#*=}"; ask_id_set=1 ;;
      --)        shift; positional+=("$@"); break ;;
      -*)        fail "$E_USAGE" "unknown flag: $1" ;;
      *)         positional+=("$1") ;;
    esac
    shift
  done
  [[ ${#positional[@]} -gt 0 ]] || fail "$E_USAGE" "usage: 5dive task answer <id|TASK-N> --value=\"...\" [--human]  (omit --value for a secret gate; the box owner adds --human in a login shell on the box)"
  resolve_task_id "${positional[0]}"; local id="$RESOLVED_TASK_ID" ident="$RESOLVED_TASK_IDENT"
  # Must have a pending (unanswered) gate to answer.
  # ── DIVE-4833 — THE STALE RESPONSE, REFUSED AND RECORDED ────────────────────
  #
  # THIS RUNS BEFORE THE "no pending gate" CHECK BELOW, AND THAT ORDER IS THE
  # WHOLE ARM. The first cut put it after, which was wrong in the common case: the
  # heartbeat sweep resolves an expired offer on its next tick, so by the time a
  # person actually taps the stale button the gate is ALREADY answered — and the
  # check below would refuse it with the generic "no pending human gate", emitting
  # no stale-response row at all. The one moment the record matters most is the
  # one it was missing. Measured on the harness: arm D1's second tap returned
  # `DIVE-8 has no pending human gate` and audited nothing.
  #
  # TWO STATES, ONE ANSWER. `expired` is the deadline passed with the sweep not
  # yet run; `auto:timeout` is the sweep having run. Both mean the same thing to
  # the person tapping — the offer is gone and nothing they do here authorises
  # anything — so both produce the same refusal and the same audit row.
  #
  # IT IS THE ENFORCEMENT POINT FOR BOTH SURFACES, by design: the Telegram
  # listener and the dashboard both answer through this verb, so one check here
  # covers them rather than two that have to be kept in step. Neither surface is
  # trusted to have withheld its button — the DIVE-2228 note below says why in the
  # product's own words: "Telegram inline buttons on already-delivered messages
  # never expire".
  local _gexpired
  _gexpired=$(db "SELECT CASE
                    WHEN (${_GATE_EXPIRED_SQL}) THEN 'expired'
                    WHEN need_type IS NOT NULL AND need_answered_by='auto:timeout' THEN 'timed-out'
                    ELSE '' END
                  FROM tasks WHERE id=${id};")
  if [[ -n "$_gexpired" ]]; then
    local _exp_at _gt
    _exp_at=$(db "SELECT COALESCE(need_expires_at,'') FROM tasks WHERE id=${id};")
    _gt=$(db "SELECT COALESCE(need_type,'') FROM tasks WHERE id=${id};")
    [[ "$_gexpired" == "expired" ]] && { _gate_expire_due "$id" "$ident" || true; }
    _task_store_audit_log "gate.approval-stale-response" refused 0 -- \
      "id=${id}" "task=${ident}" "type=${_gt}" "expired_at=${_exp_at}" "state=${_gexpired}" 2>/dev/null || true
    fail "$E_CONFLICT" "$ident: this approval EXPIRED at ${_exp_at} and has already been resolved as NOT approved, so your answer was NOT applied (DIVE-4833). Nothing was authorised by this tap. The button is still in your chat because Telegram never removes one — which is why the deadline is enforced here and not on the button. If the action is still wanted, file a fresh gate."
  fi

  local nt
  nt=$(db "SELECT CASE WHEN need_type IS NOT NULL AND need_answered_at IS NULL THEN need_type ELSE '' END FROM tasks WHERE id=${id};")
  [[ -n "$nt" ]] || fail "$E_CONFLICT" "$ident has no pending human gate (nothing to answer)"

  # DIVE-12320 — AN ANSWER LANDS ONLY ON THE ASK IT WAS GIVEN TO. An agent may
  # re-file its own open ask, and a screen shows the one it last read, so a yes
  # could land on words the person never saw. Checked here for a plain refusal,
  # and again in the write itself (_ask_guard), so a re-file in between loses too.
  local _ask_guard=""
  if (( ask_id_set )); then
    _ask_guard=" AND need_answered_at IS NULL AND need_asked_at=$(sqlq "$ask_id")"
    [[ "$(db "SELECT COUNT(*) FROM tasks WHERE id=${id}${_ask_guard};")" == "1" ]] \
      || _task_answer_ask_moved "$id" "$ident" "$ask_id"
  fi

  # DIVE-8709 — A NO TO A KEY ASK. The app's Skip answers an ask "won't do it",
  # and a secret gate had no way to say that: it refused any --value, and once it
  # named a store it refused to close until the key was in it, so the only exits
  # were pasting a key or leaving the agent stuck. `--value=declined` (the one
  # word, any case) on a secret gate closes it with NOTHING saved: it skips the
  # "has the key landed" checks below, stores the word, and tells the seat the
  # owner said no. It grants nothing, so every provenance check still applies.
  local _declined=0
  [[ "$nt" == "secret" && "${value,,}" == "declined" ]] && _declined=1

  # DIVE-5465 — WHAT WAS APPROVED IS WHAT POSTS. A gate filed with
  # `--quote-file=<draft>` pinned the draft's sha256 at filing time, and the ping
  # showed that text. If the draft was edited since, an approval now would
  # authorise words the person never saw, so a YES is refused and the gate stays
  # open for a re-ask with the new text. A NO is never refused: declining a text
  # you did not see is always safe. Fails CLOSED on a draft that is gone or
  # unreadable from here — "cannot show it is unchanged" is not "unchanged".
  # Gates with no pinned file (no quote, or an inline --quote whose text IS the
  # record) skip this entirely.
  case "${value,,}" in
    approve|approved|allow|allowed|yes|ok|provided|done)
      local _qfile _qsha _qnow=""
      _qfile=$(db "SELECT COALESCE(need_quote_file,'') FROM tasks WHERE id=${id};" 2>/dev/null || printf '')
      if [[ -n "$_qfile" ]]; then
        _qsha=$(db "SELECT COALESCE(need_quote_sha,'') FROM tasks WHERE id=${id};" 2>/dev/null || printf '')
        # DIVE-5572: a draft that is GONE is not a draft that was EDITED. Both
        # still refuse (cannot show unchanged is not unchanged), but "edited" told
        # lodar something false and pointed nobody at the real fix.
        local _qwhy=""
        if [[ ! -e "$_qfile" ]]; then
          _qwhy=gone
        elif [[ ! -f "$_qfile" || ! -r "$_qfile" ]]; then
          _qwhy=unreadable
        else
          local _qtext=""
          IFS= read -r -d '' _qtext < "$_qfile" || true
          _qnow=$(printf '%s' "$_qtext" | sha256sum | cut -d' ' -f1)
          [[ "$_qnow" == "$_qsha" ]] || _qwhy=edited
        fi
        if [[ -n "$_qwhy" ]]; then
          _task_store_audit_log "gate.approval-stale-quote" refused 0 -- \
            "id=${id}" "task=${ident}" "quote_file=${_qfile}" "filed_sha=${_qsha}" \
            "now_sha=${_qnow:-$_qwhy}" "reason=${_qwhy}" 2>/dev/null || true
          case "$_qwhy" in
            gone) fail "$E_CONFLICT" "$ident: NOT approved — the draft this gate quoted is gone from ${_qfile} (it was deleted, not edited), so there is nothing here that can be shown to match what you saw (DIVE-5572). Nothing was authorised. The agent must re-ask: 5dive task need ${ident} --quote-file=<the draft> ..." ;;
            unreadable) fail "$E_CONFLICT" "$ident: NOT approved — the draft this gate quoted at ${_qfile} cannot be read from here, so it cannot be shown to match what you saw (DIVE-5572). Nothing was authorised. The agent must re-ask: 5dive task need ${ident} --quote-file=<the draft> ..." ;;
            *) fail "$E_CONFLICT" "$ident: NOT approved — the text you were shown has been edited since this was asked, so approving now would sign off words you never saw (DIVE-5465). Nothing was authorised. The agent must re-ask with the new text: 5dive task need ${ident} --quote-file=${_qfile} ..." ;;
          esac
        fi
      fi
      ;;
  esac

  # DIVE-2411: refuse to STAMP a secret gate that names no delivery path, before
  # any write. This is the same defect as the filing refusal in cmd_task_need, one
  # step later and strictly worse: the filing gap leaves a gate visibly stuck,
  # while this one CLOSES the loop with full provenance over nothing.
  #
  # MEASURED on DIVE-2232: need_answered_at set, need_answered_by=human:main,
  # uid 1004, need_answer_sig VALID, human_nonce_hash SET — a real human holding
  # the raw nonce tapped ✅ Provided — and no connector file was written that day,
  # no drop was ever minted, no value reached any channel. The record reads
  # "credential provided, human-attested, signed, nonced" and no credential exists.
  # Provenance and payload are INDEPENDENT and we only ever verified provenance.
  #
  # WHY THE AFFORDANCE FIX IS NOT ENOUGH ON ITS OWN. Withholding the button (see
  # _task_gate_reply_markup) only changes messages sent FROM NOW ON. Telegram inline
  # buttons on already-delivered messages never expire — the same fact DIVE-2228
  # turns on — so every legacy secret gate already in someone's chat history keeps a
  # live ✅ Provided button, and any of those taps still lands here. This is the
  # durable half; the affordance removal is the half that stops NEW ones.
  #
  # The predicate is the ROW's shape only — no caller-supplied input can satisfy it,
  # so there is nothing to forge. A gate that named a drop target still answers
  # normally (that is the legitimate "I ran `5dive secret write` myself" case), and
  # an explicitly out-of-band gate still answers, because its ask NAMED where the
  # value goes. Only "asks for a credential, names nowhere" is refused.
  if [[ "$nt" == "secret" ]] && (( ! _declined )); then
    local _paths; _paths=$(db "SELECT COALESCE(secret_key,'')||COALESCE(connector,'')||COALESCE(secret_oob,'') FROM tasks WHERE id=${id};")
    [[ -n "$_paths" ]] || fail "$E_CONFLICT" "$ident is a secret gate that names NO delivery path, so nothing can have landed — re-file it with one: --secret-key=<ENV> --connector=<stem>, or --out-of-band=\"<where>\""
  fi

  # DIVE-1117: resolve the gate's stored risk tier now — the human-only + evidence
  # blocks below key on need_type (approval/secret/manual), but tier 2 is the true
  # hard-human floor. A `decision` gate can be FLOORED to tier 2 by the T2 category
  # heuristic (cmd_task_need), yet decision is agent-clearable BY TYPE, so those
  # blocks let it through. The tier-2 provenance floor further down uses this.
  local gtier; gtier=$(db "SELECT COALESCE(tier,'') FROM tasks WHERE id=${id};")

  # DIVE-2228: refuse a STATUS-MOVING answer on an already-CLOSED row, before any
  # write. cmd_task_answer's only precondition is the one above — "this row has an
  # unanswered gate" — and nothing in it is about status, while a closed task
  # carrying a dangling gate is an ordinary state (file a gate, then close or
  # cancel without answering it). Two writers below then ran with no status
  # predicate at all: the DIVE-909 close-as-done branch (WHERE id=${id}) and the
  # DIVE-552 loop-gate advance/bounce. MEASURED on an isolated fixture as a third
  # party who is neither maker nor verifier: on a `done` row, rc=0 and done_at
  # RE-STAMPED to now (the verifier's close time destroyed); on a `cancelled` row,
  # rc=0 and cancelled -> done, with _task_cascade_unblock then releasing its
  # dependents — something `task cancel` itself never does.
  #
  # `result` survived both, because DIVE-2067's CASE WHEN result='' guard was
  # already applied. THAT is why this was missed for so long: the field everyone
  # learned to watch was protected, so the row looked defended while status and
  # done_at were not. When auditing a status writer, check every field the close
  # sets, not just the one the verb names.
  #
  # REACHABILITY, stated precisely: every gate LIST query carries
  # status NOT IN ('done','cancelled'), so a freshly rendered inbox never offers
  # the button on a closed task. The exposure is the message ALREADY SENT —
  # callback_data tna:<id>:done -> teambot -> `task answer --value=done`. Telegram
  # inline buttons on delivered messages DO NOT EXPIRE, so a manual gate pinged
  # while the task was open keeps a live ✅ Done button in chat history
  # indefinitely, and a tap months later lands the write. The live surface is
  # filtered; the historical surface is not, and it outlives the state it was
  # rendered against.
  #
  # SCOPE is DIVE-2067's, not symmetry. Only the paths that MOVE the row are
  # refused. Answering a decision/approval/secret gate on a closed row is
  # measured clean (its else-branch is fenced on status='blocked') and stays
  # working — including the DIVE-931 secret-drop write, which may legitimately
  # land after the task closed. The refusal fires here rather than at the write
  # so the command is all-or-nothing: past this point the answer is already
  # recorded, and refusing there would leave a gate answered under a non-zero rc.
  local _lk _loop_bounce=0 _run="" _prev="" _prev_status="" _prev_ident="" _lv=""
  _lk=$(_loop_kind "$id")
  # DIVE-2572: the bounce/advance decision is read from the DECISION SEGMENT (the
  # first non-blank line up to its first dash/colon/comma/stop), not from a bare
  # substring over the whole answer. See _loop_answer_is_bounce.
  if [[ "$_lk" == gate:* ]]; then
    # Resolve the relay direction before any answer write.  A refusal below must
    # leave the gate pending; discovering the cancelled predecessor after the
    # answer was stamped would make a non-zero return lie about what committed.
    _lv=$(printf '%s' "${value:-}" | tr '[:upper:]' '[:lower:]')
    if _loop_answer_is_bounce "$_lv"; then
      _loop_bounce=1
      _run=$(db "SELECT COALESCE(parent_id,'') FROM tasks WHERE id=${id};")
      _prev=$(db "SELECT id FROM tasks WHERE parent_id=${_run:-0} AND id<${id} AND body LIKE '%${_LOOP_MARK}:%' ORDER BY id DESC LIMIT 1;")
      if [[ -n "$_prev" ]]; then
        _prev_status=$(db "SELECT status FROM tasks WHERE id=${_prev};")
        _prev_ident=$(db "SELECT ident FROM tasks WHERE id=${_prev};")
      fi
    elif (( ${_LOOP_BOUNCE_AMBIGUOUS:-0} )); then
      # DIVE-2572: ADVANCING, and the answer carries bounce vocabulary later in
      # its prose. Under the old bare-substring matcher this exact shape was
      # classified as a BOUNCE — five for five on the live board. Naming it is
      # the compatibility window: a reader who genuinely meant to bounce learns
      # the form in the one place they will read it, and nobody's careful prose
      # is silently reinterpreted in the meantime.
      warn "$ident: answered as ADVANCE. The decision is read from the first line up to its first dash/colon/comma/stop, and this answer carries bounce vocabulary only AFTER that — under the previous matcher its presence anywhere would have bounced this to the previous loop step (DIVE-2572). If you meant to BOUNCE, put the word in that opening segment: 'reject — <why>', or 'do better'."
    fi
  fi
  # DIVE-2261: cancellation is an abandonment record, not completed work ready
  # for another iteration.  Refuse conservatively instead of skipping farther
  # back (which silently changes which work the human rejected) or resurrecting
  # the cancelled row.  This is deliberately before every answer write, so both
  # rows and their dependency graph remain untouched and the same gate can be
  # answered after a human repairs the anomalous relay.
  if (( _loop_bounce )) && [[ "$_prev_status" == "cancelled" ]]; then
    policy_refuse "$E_CONFLICT" "task_loop_bounce_cancelled_previous" "DIVE-2261" "$ident" \
      "$ident cannot bounce to previous loop step ${_prev_ident:-$_prev}: it is cancelled, so reopening it would resurrect deliberately abandoned work. The gate is still open; resolve the cancelled step or choose an advancing answer."
  fi
  local _close_done=0
  if [[ "$nt" == "manual" && "$_lk" != gate:* ]]; then
    local _dv; _dv=$(printf '%s' "${value:-}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')
    [[ "$_dv" == "done" ]] && _close_done=1
  fi
  local _row_status; _row_status=$(db "SELECT status FROM tasks WHERE id=${id};")
  local _row_closed=0
  case "$_row_status" in done|cancelled) _row_closed=1 ;; esac
  if (( _row_closed )) && { (( _close_done )) || [[ "$_lk" == gate:* ]]; }; then
    policy_refuse "$E_CONFLICT" "task_answer_closed_row" "DIVE-2228" "$ident" \
      "$ident is already ${_row_status} — answering this gate would move a closed task's status, so it is refused. The close record (status, done_at, result) stands."
  fi

  # DIVE-1305: the paired-human channel proof is a valid human-evidence form, but
  # STRICTLY for tier<2 gates. tier 2 is the hard-human floor (money/destructive/
  # secret are floored there) and lodar's chosen scope keeps those a
  # deliberate per-gate button tap — a plain chat line must NOT clear them. So we
  # honor --channel-proof only when the gate is tier<2 AND the chat_id verifies
  # against the bot's own access.json allowFrom (the paired human's verified DM).
  # When valid it marks the answer human-sourced (human=1 -> need_answered_by
  # human:*), so provenance is honest. For a tier-2 gate _cp_ok stays 0, human is
  # untouched, and the tier-2 provenance floor below rejects it exactly as before.
  local _cp_ok=0
  if [[ -n "$channel_proof" && "$gtier" != "2" ]]; then
    _gate_channel_proof_ok "$channel_proof" && _cp_ok=1
  fi
  (( _cp_ok )) && human=1

  # DIVE-2406: the two PER-GATE human-evidence forms (valid nonce, non-agent
  # SUDO_UID) are computed inside the hard-gate block below, but the provenance
  # stamp near the end of this function needs them too — a `--human` claim with
  # no evidence behind it must not be labelled `human:*`. Declared at function
  # scope so that stamp reads an initialized 0 on the gate types that never enter
  # that block, rather than an unset variable. Values are still set there, once.
  local _hp=0 _su=0
  # DIVE-5319: the redeemed drop link, the box page's evidence form. Measured once
  # here; it is verified against the store, so a bare flag raises nothing.
  local _dl_ok=0
  [[ -n "$drop_link" ]] && _gate_drop_link_ok "$id" "$drop_link" && _dl_ok=1
  # DIVE-7186: the owner's secret pulled from 5dive.app by a self-hosted box's
  # reporter; `secret write` closes the gate with --from=drop and no link.
  local _op_ok=0
  [[ "$from" == drop && "$nt" == secret && -z "$drop_link" ]] && _gate_owner_pull_ok "$id" && _op_ok=1
  # DIVE-10673: the owner's answer from 5dive.app, applied on a self-hosted box by
  # the same reporter with --from=app; any open gate but a secret one.
  local _oa_ok=0
  [[ "$from" == app && "$nt" != secret && -z "$drop_link" ]] && _gate_owner_answer_ok "$id" && _oa_ok=1

  # DIVE-2412 (DIVE-2382 fix #4): the CITED-MESSAGE form, which a tier-2 gate DOES
  # accept. The chat-only proof above stays tier<2 for the reason lodar scoped it
  # that way — an agent's session already knows the chat id, so alone it proves
  # only that this bot has a paired human. A citation is different in kind: the
  # message_id is checked against TELEGRAM (_gate_channel_session_ok), which is the
  # one party in this system the caller cannot speak for. So the tier-2 floor below
  # is satisfied by CHANNEL PROOF of the answer, not only by a button tap.
  #
  # Order matters: this runs BEFORE the evidence block and the tier-2 floor, and it
  # is the only thing here that can raise `human` on a tier-2 gate.
  local _cs_ok=0
  if [[ -n "$channel_msg" ]]; then
    [[ -n "$channel_proof" ]] || fail "$E_USAGE" "--channel-msg=<message_id> also needs --channel-proof=<chat_id> — the verified DM the message was sent in"
    if _gate_channel_session_ok "$channel_proof" "$channel_msg" "${value:-}" "$ident"; then
      _cs_ok=1
    else
      # FAIL CLOSED, AND NAME THE CONDITION. A citation that does not attest must
      # never fall through to the weaker chat-only form, nor to the generic floor
      # message below: the caller asserted a human answer and the assertion did
      # not hold, which is the refusal this ticket is graded on. Nothing above
      # this point writes to the row, so the gate is still unanswered — that is
      # the property the refusal arm checks, not merely a non-zero rc.
      _task_store_audit_log "task answer gate" error 0 -- \
        "task=$ident" "type=$nt" "tier=$gtier" "reason=channel-session citation did not attest" \
        "channel_proof=${channel_proof}" "channel_msg=${channel_msg}" "origin=${TASK_CS_ORIGIN:-none}" \
        "age=${TASK_CS_AGE:-unknown}" "detail=${TASK_CS_REASON:-unknown}" 2>/dev/null || true
      fail "$E_AUTH_REQUIRED" "$ident: the cited channel message is not usable as the human's answer — ${TASK_CS_REASON:-unattested}$(_gate_tap_citation_hint "$ident" "$nt" "$gtier" "${value:-}" "$channel_proof" "$channel_msg")"
    fi
  fi
  (( _cs_ok )) && human=1

  # DIVE-394: approval/secret are HUMAN-ONLY gates. Reject answers that come from
  # an agent acting as itself — that's the DIVE-391 incident, where an Olivia
  # endorsement (running as agent-<name>) silently cleared a human approval gate.
  # The boundary is the CALLER's unix identity, because the legitimate human
  # paths run as privileged, non-agent users while an agent runs as `agent-<name>`:
  #   - Telegram tap  -> plugin shells `sudo -n 5dive task answer` -> root
  #   - dashboard     -> API exec tunnel -> shelld runs as `claude` (non-root)
  #   - human on box  -> their own (non-agent) login
  #   - agent itself  -> `agent-<name>`  <- the only case we block
  # So: block when the caller is an `agent-*` user. This closes the reported
  # incident WITHOUT breaking either live path (root tap OR claude dashboard),
  # and needs no coordinated plugin/API deploy. decision/manual stay open: agents
  # legitimately resolve those. Residual: an agent that runs `sudo 5dive task
  # answer` becomes root and passes — closing that (require a --human secret the
  # trusted paths inject) is the documented fast-follow; the --human flag is
  # already parsed + recorded as provenance to stage it.
  # DIVE-916: `manual` joins approval/secret as a hard human gate here — it's a
  # step only a person can do, so an agent must not self-answer it either.
  # DIVE-1182: a builder ship-gate (approval/manual) that DIVE-1145 routing sent
  # to the org lead carries routed_reviewer. The designated lead — and ONLY that
  # agent, on ONLY this routed gate — may clear it, closing the gap where such a
  # gate was human-only and pinged lodar instead of Marcus. Resolve it up front so
  # both the uid block and the evidence block below honour the exception. `secret`
  # is never routed (routed_reviewer stays NULL), so it can never take this path.
  # DIVE-1243: `access` joins approval/manual as lead-clearable — the designated
  # routed_reviewer (and only that agent, on only this routed gate) may clear it.
  # DIVE-2004: the caller identity here must be the one the KERNEL enforced, not
  # the one the CLI was told. `need_answered_by` is provenance — `task_actor`
  # returns `--from=<anything>` verbatim — so authorizing on it would let any agent
  # mint `lead:<the reviewer>` for itself. `_gate_authenticated_actor` is the
  # unforgeable half, and it FAILS CLOSED (empty -> no lead-clear).
  # DIVE-2330: that claim was FALSE until this fix — the function read a bare
  # `id -un`, resolved through the caller's PATH, so any agent could mint the
  # routed reviewer's name (measured: a shim made it return `lodar`). It now
  # resolves $EUID in pure bash over /etc/passwd, so the claim is true as written.
  local _routed_rev; _routed_rev=$(db "SELECT COALESCE(routed_reviewer,'') FROM tasks WHERE id=${id};")
  local _lead_clear=0 _rc_sealed=0 _rc_deny=""
  if [[ ( "$nt" == "approval" || "$nt" == "manual" || "$nt" == "access" ) && -n "$_routed_rev" ]]; then
    local _auth; _auth=$(_gate_authenticated_actor)
    if [[ -n "$_auth" && "$_auth" == "$_routed_rev" ]]; then
      # DIVE-2233 PHASE 1 — READER ONLY, DECIDES NOTHING. Routing still carries the
      # clearance exactly as it does today; `_lead_clear=1` is unconditional here and
      # this release changes no gate's outcome. What the seal WOULD have decided is
      # resolved and recorded on the audit row below (`sealed=`), and phase 3 flips
      # this one branch to make it binding.
      #
      # Reader-before-enforcer, and the ordering is forced rather than cautious: the
      # constitution normalizer REJECTS unknown top-level authority keys and
      # loadConstitution fails closed to shipped defaults, so a council motion sealing
      # `gate_clear_leads` BEFORE this release ships would not merely fail to help —
      # it would invalidate the whole document on every box still running the current
      # CLI and silently collapse it to defaults. The key has to be READABLE before it
      # can safely be SEALED, and sealed before it can be ENFORCED.
      #
      # Deliberately NOT a feature flag: a flag on an agent-writable surface reopens
      # the exact self-grant this ticket closes. The gate between phases is a release,
      # which agents cannot cut for themselves.
      #
      # Recording it now is not bookkeeping. `sealed=0` rows are the fleet-wide
      # measurement of which lead-clears phase 3 will start refusing — collected for a
      # whole release, from production traffic, before anything breaks. Running the
      # reader on every lead-clear also keeps it from rotting unexercised between the
      # two cuts.
      _lead_clear=1
      if _gate_clear_lead_allowed "$_routed_rev"; then
        _rc_sealed=1
      else
        _rc_deny="$(_gate_clear_lead_denied_reason)"
      fi
    fi
  fi
  # DIVE-2099: the org lead's STANDING authority over ENGINEERING approvals — the
  # same clearance as the routed lead-clear above, but WITHOUT requiring that this
  # gate was routed to them at filing time. Identity is the unforgeable half and
  # is checked FIRST: `_gate_authenticated_actor` reads the kernel-enforced unix
  # caller (never --from, which `task_actor` returns verbatim — DIVE-2004), and
  # `_gate_standing_lead` resolves the holder and itself fails closed to EMPTY.
  # Both empty-checks are load-bearing: without them "" == "" would hand the
  # authority to every caller on a box with no constitution.
  #
  # WHO the lead is comes from the agent NAMED in the SEALED constitution, never
  # from the org chart (iteration 2; lodar answered `anchor-to-named-agent`
  # 2026-07-27). See `_gate_standing_lead` for why the chart is a self-grant path
  # on a NOPASSWD:ALL host and why the seal is what makes the anchor hold.
  #
  # `_ls_filer` is read for the AUDIT ROW ONLY and grants nothing. It stays the
  # stored assignee (the agent that hit the gate — `task need` stamps it) falling
  # back to created_by, the same COALESCE `owner` uses below, so the log still
  # answers "whose gate was this" without the answer feeding the decision.
  # DIVE-3171 — THE ROUTED BRANCH MUST NOT SWALLOW THE STANDING PROVENANCE.
  #
  # This guard was `_lead_clear != 1`, i.e. "standing only gets a say when routing did
  # not already grant clearance". Correct until DIVE-3171, because a gate whose reviewer
  # came from the CHART is genuinely a routed clear. But DIVE-3171 routes the org root's
  # eligible approvals to the SEALED standing lead — so routing now grants clearance to
  # an agent whose authority came from the constitution, the routed branch fires first,
  # and the row stamps `lead:<n>` for a clear the seal is the entire reason for. The
  # authority chain stays intact and the RECORD stops carrying HOW, which is the exact
  # class that cost three incidents on 2026-08-10 (two unattributed human taps read as
  # agent self-clears; a census that reported "quinn cleared ZERO gates" and was wrong
  # by four). `lead:standing:` is the only thing on the row separating "a lead cleared a
  # gate routed to them" from "a lead cleared it under constitutional standing", and
  # those are different authorities even when the same name appears in both.
  #
  # THE COUNTING ARGUMENT IS WHY IT IS FIXED NOW AND NOT LATER: anyone tallying
  # `lead:standing:` for a root-filed gate would find it under `lead:` and conclude the
  # standing path went unused — a silent shift in a number nobody re-derives.
  #
  # IT GRANTS NOTHING. The added disjunct only lets the block RUN; every conjunct inside
  # is unchanged, so `_lead_standing=1` still requires the authenticated actor to BE the
  # sealed lead and the gate to pass `_gate_lead_standing_eligible`. `_lead_clear` is
  # already 1 on this path and cannot be raised by reaching here. The only reachable
  # effect is the label — and it is scoped by `route_provenance` to rows THIS build
  # wrote, so no historical stamp moves and the counts shift for exactly the population
  # that was mislabelled.
  local _lead_standing=0
  local _route_prov_row; _route_prov_row=$(db "SELECT COALESCE(route_provenance,'') FROM tasks WHERE id=${id};")
  if [[ ( "$_lead_clear" != "1" || "$_route_prov_row" == "seal:standing-lead" ) && "$nt" == "approval" ]]; then
    local _ls_auth _ls_lead _ls_filer
    _ls_auth=$(_gate_authenticated_actor)
    _ls_filer=$(db "SELECT COALESCE(NULLIF(assignee,''), NULLIF(created_by,''), '') FROM tasks WHERE id=${id};")
    _ls_lead=$(_gate_standing_lead 2>/dev/null || true)
    if [[ -n "$_ls_auth" && -n "$_ls_lead" && "$_ls_auth" == "$_ls_lead" ]]; then
      # DIVE-2224: read the two fields SEPARATELY rather than ||' '|| in SQL.
      local _ls_ask _ls_title
      _ls_ask=$(db "SELECT COALESCE(ask,'') FROM tasks WHERE id=${id};")
      _ls_title=$(db "SELECT COALESCE(title,'') FROM tasks WHERE id=${id};")
      if _gate_lead_standing_eligible "$nt" "$gtier" "$_ls_ask" "$_ls_title"; then
        _lead_standing=1
        _lead_clear=1
      fi
    fi
  fi
  # DIVE-1243: `access` is NOT open-agent-clearable (unlike decision) — a random
  # agent must not self-grant. It is gated here like the human-only types, so only
  # the routed lead (_lead_clear above) OR a human may clear it. When access fell
  # through to a human (T2 floor / no distinct lead), routed_reviewer is NULL, so
  # _lead_clear=0 and a human is required — exactly the intended fall-through.
  if [[ "$nt" == "approval" || "$nt" == "secret" || "$nt" == "manual" || "$nt" == "access" ]]; then
    # DIVE-2330: was `id -un` (PATH-forgeable). This decides whether an agent is
    # REFUSED, so a caller faking a non-agent name would skip it.
    #
    # ITERATION 2 (dev's finding, and the comment above it used to justify the
    # bug): this read `$EUID` DIRECTLY, bypassing `_gate_caller_uid`. The
    # justification conflated two different things — routing through
    # `_gate_authenticated_actor` WOULD widen the refusal, because that function
    # adds the root+SUDO_UID branch; routing through `_gate_caller_uid` widens
    # NOTHING, because the seam's entire body is `printf '%s' "$EUID"`. The
    # EUID-only semantics live INSIDE the seam, which is the point of the seam.
    #
    # What the bypass cost: a harness could not model a non-agent caller here, so
    # on any `agent-*` runner this guard fired on the RUNNER'S OWN identity and
    # `fail` exited the sourced harness mid-suite (gate_nonce_unit T3's uncaptured
    # call, rc=6, 9/18 arms). The outcome of the test suite became a function of
    # whose uid ran it — the DIVE-2365 host-supplied-precondition shape, which
    # this branch named in its own body and then reintroduced one function over.
    local _caller; _caller=$(_gate_uid_to_agent "$(_gate_caller_uid)")
    if [[ -n "$_caller" && "$_lead_clear" != "1" ]]; then
      # No audit_log here: the blocked caller is an agent user that can't write
      # the root-owned audit log anyway (it would only leak a perms error to
      # stderr). The fail + non-zero exit is the record.
      # DIVE-2801: state the CALLER's standing, not a law about the gate type.
      # "an agent can't self-answer an approval gate" is false — the gate's
      # lead-clear seat reaches here with _lead_clear=1 and clears it with no
      # human at all (see the branch above; DIVE-2599/2665/2654 are live
      # instances). Human-only is the FALL-THROUGH for a caller without that
      # standing, not the rule for the type. The old wording was read as a
      # general rule by the agent it refused, who then rebuilt the gate around
      # it — a refusal that describes the wrong subject sends the reader to fix
      # the wrong thing, and unlike a wrong answer nobody audits a reason.
      # ...and the same discipline applies to the REMEDY, one clause later. An
      # unrouted gate has no lead-clear seat, so "its lead-clear seat can answer
      # this with no human involved" is, on that gate, the identical defect in
      # the opposite direction: a sentence true of the type and false of the row
      # in front of the reader. Only the routed branch may claim a seat exists.
      # ...and the same discipline again on TIER, which is the third way this
      # sentence can be true of the type and false of the row. The tier-2 floor
      # at `gtier == 2 && ! human` sits BELOW this refusal, so the routed
      # reviewer never reaches it from here — but they hit it on their own
      # answer, and it ESCALATES them to a human rather than letting them clear.
      # Telling a tier-2 caller "your routed reviewer can answer this with no
      # human involved" would therefore recommend a remedy this code refuses,
      # which is the very defect this row exists to fix, committed inside its
      # own fix. Only a sub-tier-2 routed gate may claim a seat that can finish.
      local _who_can="a human — this gate has no routed reviewer, so no seat holds lead-clear standing"
      if [[ -n "$_routed_rev" && "$gtier" == "2" ]]; then
        _who_can="a human — it is routed to '${_routed_rev}', but this gate is TIER 2 and the floor escalates even their answer to a human tap"
      elif [[ -n "$_routed_rev" ]]; then
        _who_can="'${_routed_rev}' (its routed reviewer), or a human"
      fi
      fail "$E_AUTH_REQUIRED" "$ident is a '$nt' gate and you ('${_caller}') do not hold lead-clear standing on it — it can be cleared by ${_who_can}. A human: $(_gate_human_reach_hint "$id")."
    fi
    # DIVE-2054: routed_reviewer is task-store state for $ident — fenced.
    # DIVE-2099: `standing=` distinguishes the two clearances that reach here.
    # This row records the DECISION TO ALLOW, which is not the same event as the
    # answer landing in the DB — the authoritative post-write row is emitted
    # after the UPDATE below (DIVE-2090: a pre-check row is not an audit of the
    # write; the two diverge in both directions).
    # DIVE-2233 phase 1: `sealed=` records what the SEAL would have decided about this
    # clear, and `denied=` why not. Nothing here changes the outcome — the row is the
    # instrument. Counting `sealed=0` rows fleet-wide over this release is how we size
    # phase 3's blast radius from real traffic instead of predicting it.
    [[ "$_lead_clear" == "1" ]] && _task_store_audit_log "task answer lead-clear" "ok" 0 -- "task=$ident" "type=$nt" "reviewer=${_routed_rev:-<none>}" "standing=$_lead_standing" "sealed=$_rc_sealed" "would_deny=${_rc_deny:-<none>}" 2>/dev/null || true
  fi

  # DIVE-916/950: hard human gates (approval/secret/manual) need HUMAN evidence
  # beyond the agent-* uid block above — that block sees `sudo`->root as non-agent,
  # so it cannot catch the agent->sudo->root path. The trusted human paths supply
  # ONE of two evidence forms (see below): the per-gate --human-proof nonce (the
  # plugin tap, whose SUDO_UID is the spawning agent) or a non-agent SUDO_UID (the
  # dashboard exec as claude, the DIVE-931 drop write, a human-on-box login). We
  # ALWAYS audit the attempt; we only REJECT when NEITHER form is present, and only
  # once enforcement is flipped on (`gate-proof enforce on`). Ships DORMANT until
  # the nonce-carrying plugin is confirmed live FLEET-WIDE (else a live tap that
  # can't supply the nonce yet would fail closed). DIVE-950 dropped the old DIVE-519
  # --proof form: it was agent-forgeable via the require_root `gate-proof` mint.
  #
  # DIVE-525 (UX): a HUMAN's tap must NEVER be rejected — "you tapped but it's not
  # enough" is the exact confusion lodar hit dogfooding. Under enforcement we reject
  # ONLY when no evidence form is present (the forge: an agent's bare
  # `sudo task answer --human`, SUDO_UID=agent, no nonce). Every trusted path
  # supplies at least one form, so a real human is never blocked. The agent-* uid
  # block above + this rule stop the DIVE-515/516 incident (an agent silently
  # self-clearing). Bar-raise scope: closes the one-liner + the easy sudo-mint
  # forge, NOT a determined root-sudo agent (separate sudo-reduction track).
  if [[ "$nt" == "approval" || "$nt" == "secret" || "$nt" == "manual" || "$nt" == "access" ]]; then
    # DIVE-916/950: TWO EQUIVALENT human-evidence forms — accept EITHER one, never
    # require both (double-gating a real tap violates DIVE-525):
    #   (a) --human-proof=<nonce> matching this gate's stored hash — the plugin
    #       tap / dashboard payload, the one path whose SUDO_UID is the agent,
    #   (c) a non-agent SUDO_UID — a claude/root interactive login, the dashboard
    #       exec (shelld runs as SUDO_UID=claude), AND the DIVE-931 secret-drop
    #       write (SUDO_UID=claude survives the nested non-sudo task-answer exec;
    #       verified empirically).
    # DIVE-950 dropped the former form (b), a DIVE-519 --proof token: it was
    # agent-forgeable (`sudo 5dive gate-proof` mint is require_root only), so it
    # raised the bar no higher than the sudo it already required. This still
    # supersedes the DIVE-519 "proof OR bare --human" rule: a bare --human is NOT
    # sufficient — that was the sudo→--human forge (DIVE-916 threat).
    # (_hp/_su declared at function scope above — DIVE-2406 reads them at the stamp.)
    [[ -n "$human_proof" ]] && _human_nonce_verify "$id" "$human_proof" && _hp=1
    # DIVE-2371: AUTHORIZATION site — structural principal test, fails closed.
    _gate_human_principal && _su=1
    # DIVE-1305: a verified paired-human channel proof is the fourth evidence
    # form — but _cp_ok is already gated to tier<2 above, so it can satisfy the
    # evidence rule only for a tier-1 approval/access gate (never a tier-2 hard
    # gate, whose _cp_ok is 0). A tier-2 approval still requires the nonce/SUDO_UID
    # forms + is caught by the tier-2 floor below.
    # DIVE-1182: a routed builder gate cleared by its designated lead reviewer is a
    # sanctioned agent path — count the lead-clear as evidence so enforcement (the
    # "no human evidence ⇒ reject" rule) does not block the very exception granted
    # by the uid block above. Scoped to approval/manual with a matching
    # routed_reviewer (never secret), so no un-routed human gate is affected.
    # DIVE-2412: _cs_ok is the attested cited-message form. Unlike _cp_ok it is
    # NOT tier-fenced, so it satisfies the evidence rule on a tier-2 approval too.
    local _evid=$(( _hp || _su || _lead_clear || _cp_ok || _cs_ok || _dl_ok || _op_ok || _oa_ok ))
    local _caller2; _caller2=$(_gate_caller_user)
    # DIVE-2054: the human-proof/nonce evidence being scored here is stored
    # against $ident in TASKS_DB (not an independent channel/delivery fact like
    # the 3 named exemptions) — fenced.
    # DIVE-2799: `evidence=` names the form(s) that satisfied the rule; the
    # per-form booleans stay for continuity of the historical sweeps that
    # already key on them.
    _task_store_audit_log "task answer gate" "$([[ $_evid -eq 1 ]] && echo ok || echo error)" 0 -- \
      "task=$ident" "type=$nt" "channel_proof=$([[ -n "$channel_proof" ]] && echo present || echo absent)" "cp_ok=$_cp_ok" \
      "channel_msg=${channel_msg:-none}" "cs_ok=$_cs_ok" "cs_origin=${TASK_CS_ORIGIN:-none}" "cs_age=${TASK_CS_AGE:-none}" \
      "human_proof=$([[ -n "$human_proof" ]] && echo present || echo absent)" "nonce_valid=$_hp" \
      "sudo_nonagent=$_su" "drop_link=$_dl_ok" "owner_pull=$_op_ok" "owner_app=$_oa_ok" "human=$human" \
      "evidence=$(_gate_evidence_form "$_hp" "$_su" "$_cs_ok" "$_cp_ok" "$_lead_clear" "$_dl_ok" "$_op_ok" "$_oa_ok")" \
      "filer_answered=$(_gate_filer_answered "$id" "$_caller2")" \
      "caller=$_caller2" "sudo_uid=${SUDO_UID:-}" \
      "enforce=$(_gate_proof_enforced && echo on || echo off)"
    # DIVE-525: a real human tap is NEVER rejected — every trusted path supplies
    # at least one evidence form (plugin→nonce, dashboard→proof/SUDO_UID=claude,
    # human-on-box→non-agent SUDO_UID, drop→SUDO_UID=claude). Under enforcement,
    # reject only when NONE is present (the forge: an agent's bare
    # `sudo task answer --human`). Ships DORMANT (audit-only) until the plugin
    # --human-proof injection is confirmed live fleet-wide; root then flips
    # `gate-proof enforce on` (Marcus ship-gates the flip).
    if _gate_proof_enforced && (( ! _evid )); then
      fail "$E_AUTH_REQUIRED" "$ident ($nt) needs a human to clear it — $(_gate_human_reach_hint "$id")"
    fi
  fi

  # DIVE-1117 (companion to DIVE-1115, CLI side / defense in depth): tier 2 is the
  # HARD human floor and NEVER auto-applies, so `task answer` must refuse a
  # NON-HUMAN answer on a tier-2 gate regardless of need_type. The blocks above
  # only fire for the approval/secret/manual types; a `decision` gate floored to
  # tier 2 by the T2 category heuristic (OSS-16, keyword-floored by "secrets")
  # slipped past and accepted a bare-agent answer (need_answered_by=main) with
  # `gate-proof enforce` ON. The floor is provenance: an answer is human-sourced
  # only when a trusted path passed --human (recorded human:* below). Every real
  # human path — the Telegram tap, the dashboard/API exec — passes --human, so a
  # genuine human answer is NEVER rejected here (DIVE-525). We gate this on
  # `gate-proof enforce` for the SAME rollout envelope as the evidence block
  # above; enforce is ON fleet-wide (DIVE-950). We deliberately do NOT require the
  # evidence forms here: a tier-2 `decision` gate's tap runs as SUDO_UID=agent and
  # its option buttons carry NO nonce in their callback_data, so demanding evidence
  # would reject a real human decision tap — provenance is the correct, tap-safe
  # floor. Residual (an agent sudo->--human-forging human:* on a tier-2 *decision*)
  # is the forged-human threat DIVE-916/DIVE-1115 own; tracked as follow-up.
  #
  # DIVE-2356 UPDATED THE FIRST HALF OF THAT REASONING, AND READ THIS BEFORE
  # TIGHTENING THIS BLOCK. A tier-2 decision now DOES mint a per-gate nonce at
  # filing — so "it has no nonce" is no longer why evidence is not required here.
  # The reason was then narrowed to the TAP — the decision option buttons carried
  # no nonce, because telegram-pi's TNA_RE was greedy and would swallow it — so a
  # real human tap arrived with no proof to offer and an evidence requirement would
  # have rejected it, the DIVE-525 trap.
  #
  # DIVE-2269: THAT TAP-SIDE REASON IS SPENT, ON BOTH CLAUSES. DIVE-2233 put the
  # nonce suffix on decision buttons exactly like approval/secret/manual, and
  # DIVE-2374 brought telegram-pi and telegram-opencode to the tolerant regex, so
  # no shipped fork swallows it any more (pinned empty by S12e in
  # tests/gate_t2_nonce_proof_unit.sh, and by test/tna-harness.test.ts in
  # 5dive-plugins). A real human decision tap now DOES arrive with proof.
  # This is a comment correction only — the block below is unchanged, because what
  # still blocks tightening is the BACKLOG, not the tap: see the next paragraph.
  #
  # The sanctioned next step is NOT an evidence requirement. It is the far weaker
  # "refuse a tier>=2 answer whose human_nonce_hash IS NULL", and it must not land
  # until tier-2 decision gates filed BEFORE DIVE-2356 have aged out or been
  # rescued by the digest/re-nag mints: at the time of writing that rule would
  # refuse 43 of the last 47 tier-2 decision answers. Check the live NULL count
  # first; do not infer that it has drained. NO downgrade path from the answer side by design: an over-fired T2
  # (the heuristic can over-match) waits for a human — the conservative correct
  # default for a hard floor; re-file at a lower --tier if the floor misfired.
  # DIVE-2588: NO LONGER CONTINGENT ON THE ROLLOUT FLAG. The `_gate_proof_enforced`
  # conjunct was a staging envelope for a rollout that completed on 2026-07-30, and
  # while it stood it made a hard human floor switchable — the same variable that
  # armed it could disarm it, and until DIVE-2588 the party it constrains could set
  # that variable. A control whose OFF position is reachable by its subject is not a
  # control. The flag can now only make the floor STRICTER (see _gate_proof_enforced),
  # and this branch does not consult it at all. Safe to make unconditional: it refuses
  # only a NON-human answer on a tier-2 gate, which is precisely what a hard human
  # floor means on every box, armed or not — every real human path passes --human, so
  # DIVE-525 ("a real tap is never rejected") still holds by construction.
  # DIVE-3228: the `access` exemption, re-derived from the row (see
  # _gate_access_lead_clearable for why it is re-derived and not taken from
  # `_lead_clear` alone). `_lead_clear` is still REQUIRED — it carries the
  # unforgeable half (`_gate_authenticated_actor` == routed_reviewer, DIVE-2004/2330),
  # and this predicate only decides whether THAT seat's answer survives the floor.
  # An access gate that was never routed has _lead_clear=0 and is untouched here,
  # which is the DIVE-1243 fall-through the block below already describes.
  local _access_lead_ok=0
  if [[ "$_lead_clear" == "1" && "$nt" == "access" && "$gtier" == "2" ]]; then
    local _al_floor _al_needs
    _al_floor=$(db "SELECT COALESCE(floor_provenance,'') FROM tasks WHERE id=${id};")
    _al_needs=$(db "SELECT COALESCE(needs_capability,'') FROM tasks WHERE id=${id};")
    if _gate_access_lead_clearable "$nt" "$gtier" "$_al_floor" "$_al_needs"; then
      _access_lead_ok=1
    fi
    # Record BOTH directions. A fix that logs only its successes leaves the next
    # regression with nothing to count — this row's own DIVE-3117 lesson, and the
    # denying branch is the one that will be argued about (it is where a filer whose
    # access gate still reaches lodar has to be told WHY).
    # DIVE-2054: task-store state for $ident, no channel proof — fenced.
    _task_store_audit_log "task answer access-lead-clear" \
      "$( ((_access_lead_ok)) && echo allowed || echo denied )" 0 -- \
      "task=$ident" "type=$nt" "tier=$gtier" "routed_to=$_routed_rev" \
      "floor_provenance=${_al_floor:-<null>}" "needs=${_al_needs:-<none>}" || true
  fi
  if [[ "$gtier" == "2" ]] && (( ! human )) && (( ! _access_lead_ok )); then
    local _caller3; _caller3=$(_gate_caller_user)
    # DIVE-1437: a tier-2 gate that was LEAD-ROUTED (routed_reviewer set) but is an
    # approval/manual builder gate is the DIVE-1429 stall — the DIVE-1145/1182
    # routing sent it to the org lead, but the T2 hard-human floor here refuses the
    # lead's non-human answer, AND cmd_task_need RETURNED before task_need_notify
    # so the human never got a tap button. The lead then hand-asks the human in
    # plain chat with no button to tap. Instead of dead-ending here, ESCALATE to
    # the human via the normal ping path so task_need_notify fires WITH the tap
    # keyboard, and take the lead out of the loop (clear routed_reviewer). We mint
    # a FRESH per-gate human nonce (approval/manual are hard human gates), so
    # anti-forge is preserved: only a real human tap/nonce or non-agent SUDO_UID
    # can clear the escalated gate — the escalation itself grants no clearance.
    # Scoped to approval/manual routed gates (the DIVE-1429 case): `access` is
    # DELIBERATELY lead-clearable by DIVE-1243, `secret` is never routed, and a
    # non-routed tier-2 gate already got its human button at filing — those keep
    # the original refuse. eng_ship/curation are forced tier-1 at filing, so they
    # never reach this block. Ties to DIVE-1330/1243 handoff patterns.
    if [[ -n "$_routed_rev" ]] && [[ "$nt" == "approval" || "$nt" == "manual" ]]; then
      local _esc_ask _esc_opts _esc_rec _esc_sk _esc_conn
      _esc_ask=$(db "SELECT COALESCE(ask,'') FROM tasks WHERE id=${id};")
      _esc_opts=$(db "SELECT COALESCE(need_options,'') FROM tasks WHERE id=${id};")
      _esc_rec=$(db "SELECT COALESCE(recommend,'') FROM tasks WHERE id=${id};")
      _esc_sk=$(db "SELECT COALESCE(secret_key,'') FROM tasks WHERE id=${id};")
      _esc_conn=$(db "SELECT COALESCE(connector,'') FROM tasks WHERE id=${id};")
      # Mint a fresh human nonce so the escalated tap can clear it (mirrors the
      # cmd_task_need mint for approval/manual). Take the lead out (routed_reviewer
      # NULL) and re-arm the ping (gate_pinged_at NULL) so task_need_notify fires
      # fresh with the tap keyboard.
      local _esc_nonce=""; _esc_nonce=$(_human_nonce_mint)
      db "UPDATE tasks SET routed_reviewer=NULL, gate_pinged_at=NULL$([[ -n "$_esc_nonce" ]] && echo ", human_nonce_hash=$(sqlq "$(_human_nonce_sha "$_esc_nonce")")") WHERE id=${id};"
      # DIVE-2054: DELIBERATELY UNFENCED (ticket-named exemption) — records an
      # escalation actually leaving the fleet.
      audit_log "task answer escalate-to-human" ok 0 -- \
        "task=$ident" "type=$nt" "tier=$gtier" "reason=T2-floor refused routed gate — escalated to human with buttons" \
        "was_routed_to=$_routed_rev" "caller=$_caller3" "sudo_uid=${SUDO_UID:-}" 2>/dev/null || true
      task_need_notify "$ident" "$nt" "$_esc_ask" "$_esc_opts" "$_esc_rec" "$_esc_sk" "$_esc_conn" "$_esc_nonce" "" || true
      ok "$ident is a tier-2 human gate ($nt) — the org lead can't clear it, so it was ESCALATED to the human with a tap button. Awaiting their answer." \
         '{id:($i|tonumber), ident:$id, status:"blocked", need_type:$ty, tier:2, escalated_to_human:true, was_routed_to:$rv, ask:$ak}' \
         --arg i "$id" --arg id "$ident" --arg ty "$nt" --arg rv "$_routed_rev" --arg ak "$_esc_ask"
      return 0
    fi
    # DIVE-2054: same reasoning as the "task answer gate" site above — fenced.
    _task_store_audit_log "task answer gate" error 0 -- \
      "task=$ident" "type=$nt" "tier=$gtier" "reason=non-human answer on tier-2 floor" \
      "human=$human" "caller=$_caller3" "sudo_uid=${SUDO_UID:-}"
    fail "$E_AUTH_REQUIRED" "$ident is a tier-2 human gate ($nt) — only a human can clear it; $(_gate_human_reach_hint "$id")"
  fi

  # DIVE-2233 (second item) — THE TIER-2 HUMAN CLAIM MUST BE PROVED, NOT ASSERTED.
  #
  # The floor above only fires when `--human` was NOT passed. That is the entire hole:
  # every guard on a tier-2 gate is downstream of a flag, and `--human` is a plain CLI
  # flag any agent that can `sudo` can pass. The gate that closed DIVE-2131 is the
  # worked example — a tier-2 hard gate whose row recorded need_answered_uid=1004
  # (agent-main, the plugin's own uid) and human_nonce_hash NULL. Nothing in that row is
  # non-forgeable. "Hard human floor" was a label on it, not a property of it.
  #
  # So when a tier-2 gate HAS a minted nonce, a `--human` answer must carry one of the
  # two DIVE-916 evidence forms — the per-gate nonce (the tap; its SUDO_UID is the
  # spawning agent, which is why the nonce exists) or a non-agent SUDO_UID (dashboard
  # exec, human-on-box login). Both are things an agent cannot produce for itself.
  #
  # SCOPED TO "HAS A NONCE" ON PURPOSE, and this is the compatibility hinge rather than
  # timidity: before this change, tier-2 decision/access gates minted nothing, so a gate
  # filed by the old code and answered by the new code has no hash to check. Demanding
  # evidence there would reject real human taps on every gate already in flight — and
  # those taps genuinely cannot comply, because the button they are attached to was
  # rendered without a nonce in its callback_data. `human_nonce_hash` non-empty is the
  # exact, per-row witness that this gate's buttons CAN carry proof.
  #
  # DIVE-2588: the `_gate_proof_enforced` conjunct is GONE here too, and this is the
  # branch the bypass actually rode. A forged `--human` was already refused by this
  # block on any gate carrying a minted nonce — main measured that on v0.18.2 AND
  # v0.17.11 — so the exploit was not the flag; it was that ONE env var switched this
  # block off and the floor above at the same time. Making it unconditional costs
  # nothing on a box where the rollout never happened: the block is already scoped to
  # gates whose `human_nonce_hash` is non-empty, i.e. the per-row witness that this
  # gate's buttons CAN carry proof, so a box that mints nothing reaches no assertion
  # here. That scoping, not the flag, was always what kept real taps safe.
  if [[ "$gtier" == "2" ]] && (( human )); then
    local _t2_hash; _t2_hash=$(db "SELECT COALESCE(human_nonce_hash,'') FROM tasks WHERE id=${id};")
    if [[ -n "$_t2_hash" ]]; then
      local _t2_hp=0 _t2_su=0
      [[ -n "$human_proof" ]] && _human_nonce_verify "$id" "$human_proof" && _t2_hp=1
      # DIVE-2371: AUTHORIZATION site (tier-2 floor) — same structural test.
      _gate_human_principal && _t2_su=1
      # DIVE-2412: THE CITATION IS THE THIRD EVIDENCE FORM, and it has to be named
      # HERE rather than only in the `human` flag it also raises. This site is what
      # decides whether a tier-2 `--human` claim was PROVED, and it is scoped to
      # gates that HAVE a minted nonce — which is every approval and manual gate,
      # i.e. exactly the ones this feature exists for. Omitted from this list, the
      # citation would raise `human`, clear the floor above, and then be refused
      # here as an unproven claim: the feature would be dead on its main case.
      # It is admitted on the same footing as the other two because it is not
      # weaker in kind — the nonce and the non-agent SUDO_UID are both local to
      # this box, while the citation is attested by Telegram, the one party the
      # caller cannot speak for (_gate_channel_session_ok).
      local _t2_cs="${_cs_ok:-0}"
      local _t2_caller; _t2_caller=$(_gate_caller_user)
      # DIVE-2054: the nonce being scored is task-store state for $ident — fenced.
      # DIVE-2799: same canonical `evidence=` field as the site below, so ONE
      # grep spans both audit sites and the `tasks.human_evidence` column.
      # `channel-chat` and `lead` are 0 here BY CONSTRUCTION — neither is admitted
      # at the tier-2 floor (`_cp_ok` is tier-fenced to <2, and a lead-clear is not
      # human evidence) — and they are passed explicitly rather than omitted so the
      # arity and token order are identical at both sites.
      _task_store_audit_log "task answer t2-human-evidence" \
        "$([[ $(( _t2_hp || _t2_su || _t2_cs || _dl_ok || _op_ok || _oa_ok )) -eq 1 ]] && echo ok || echo error)" 0 -- \
        "task=$ident" "type=$nt" "tier=$gtier" "nonce_valid=$_t2_hp" "sudo_nonagent=$_t2_su" \
        "channel_session=$_t2_cs" "owner_app=$_oa_ok" \
        "human_proof=$([[ -n "$human_proof" ]] && echo present || echo absent)" \
        "evidence=$(_gate_evidence_form "$_t2_hp" "$_t2_su" "$_t2_cs" 0 0 "$_dl_ok" "$_op_ok" "$_oa_ok")" \
        "filer_answered=$(_gate_filer_answered "$id" "$_t2_caller")" \
        "caller=$_t2_caller" "sudo_uid=${SUDO_UID:-}" 2>/dev/null || true
      # DIVE-5319: the redeemed drop link is admitted here too, on a secret gate
      # only (_gate_drop_link_ok checks need_type), for the same reason as the
      # citation above: omitted, it would clear the evidence block and then be
      # refused here as an unproven claim. DIVE-7186: the owner pull, likewise.
      # DIVE-10673: and the owner's answer from 5dive.app (any non-secret gate).
      if (( ! _t2_hp && ! _t2_su && ! _t2_cs && ! _dl_ok && ! _op_ok && ! _oa_ok )); then
        fail "$E_AUTH_REQUIRED" "$ident is a tier-2 human gate ($nt) and the --human claim is unproven — $(_gate_human_reach_hint "$id")"
      fi
    fi
  fi

  # Who resumes: the agent that FILED the gate, else the assignee, else the creator.
  # DIVE-2624: this used to read `assignee` first, and that reading is what forced
  # `task need` to overwrite the assignee at file time ("the agent hitting the gate
  # becomes the owner-of-record so task answer knows who to ping"). On a row already
  # delivered to a verifier that overwrite destroyed the derived handoff. gate_filed_by
  # is the column that records the filer — it is written in the same transaction as
  # the gate and reset by _gate_archive_and_clear_sql — so reading it here lets the
  # assignee go back to meaning only "who holds this row". The COALESCE tail keeps
  # pre-DIVE-1958 rows (gate_filed_by NULL) resolving exactly as before; the identical
  # COALESCE is already used by the DIVE-2011 delivery frame a few hundred lines down.
  local owner; owner=$(db "SELECT COALESCE(NULLIF(gate_filed_by,''), NULLIF(assignee,''), NULLIF(created_by,''), '') FROM tasks WHERE id=${id};")
  # DIVE-8875: a sentinel filer (root/cron `cli`, `council`, ...) is nobody to
  # wake, and the filing now leaves the row on its holder, so resume the holder.
  if _task_is_principal_sentinel "$owner"; then
    owner=$(db "SELECT COALESCE(NULLIF(assignee,''), '') FROM tasks WHERE id=${id};")
    if _task_is_principal_sentinel "$owner"; then owner=""; fi
  fi
  # DIVE-394 provenance: record WHO answered. `human:` prefix when a trusted path
  # passed --human; otherwise the resolved actor label.
  local answered_by; answered_by=$(task_actor "$from")
  # DIVE-2406: `--human` is a SELF-ASSERTED flag — it is argv and nothing more. On
  # a lead-clearable gate it is the label, never the authority: the DIVE-1182/1243
  # routed lead-clear (or the DIVE-2099 standing clear) is what authorized the
  # answer, and that is an AGENT clear by construction. Before this, a lead who
  # also passed --human was stamped `human:<lead>` — and the `(( ! human ))`
  # guards just below, written on the assumption that human=1 meant a real human,
  # suppressed the honest `lead:` label that was already sitting right there.
  #
  # DIVE-2400 is the live case, and the cost was not cosmetic: the row read
  # `answered_by=human:marketing` with channel_proof absent, nonce_valid=0 and
  # sudo_nonagent=0 — every evidence form of a human absent — and the task's
  # result text then asserted "lodar approved all 7" when he had never answered.
  # The AUTHORITY was correct by design (the DIVE-1381 curation carve-out routes
  # a persona batch to the lead on purpose); it is the stamp that lied about who
  # exercised it, to `human:%` consumers that count human touches (cmd_trace,
  # cmd_digest, cmd_proof) and to the precedent engine, which auto-applies a
  # PRIOR HUMAN ANSWER to later gates and had a lead-clear to hand it.
  #
  # So an UNCORROBORATED --human on a lead-cleared gate is demoted here. Note
  # what is deliberately NOT in _human_evid: `_lead_clear`. It is a legitimate
  # AUTHORIZATION form for the block above (a lead-clear must not be refused for
  # lacking human evidence) and is precisely NOT evidence of a human here — that
  # conflation is the whole bug. A corroborated --human (valid per-gate nonce,
  # non-agent SUDO_UID, or verified channel proof) is untouched, so no genuine
  # Telegram tap, dashboard answer or human-on-box login is ever relabelled.
  # Conditioned on `_lead_clear` ALONE, and that is not an oversight about the
  # DIVE-2099 standing path: an eligible standing clear sets `_lead_clear=1` too
  # (see that block above), so one condition covers both and a second `||
  # _lead_standing` clause would be dead — untestable by mutation and green
  # forever. `_lead_clear=1` also implies nt is approval|manual|access, the types
  # that always enter the evidence block, so _hp/_su are measured values here and
  # never their declaration defaults.
  # DIVE-3160 (main's condition 2): the delegated executor must be STRUCTURALLY
  # incapable of writing a `human:*` label, not merely conventionally unlikely to.
  # `_task_answer` already refuses the human-evidence flags by name; this is the
  # backstop, placed at the one point every raise-site (--human, _cp_ok, _cs_ok,
  # and whatever the next one turns out to be) has already run and nothing has yet
  # read `human` to decide provenance. An agent-invoked clear is `lead:*`, full
  # stop — a new root path must not widen the DIVE-916/1115/2224 forged-human
  # residual, which is open.
  [[ -z "${TASK_ANSWER_DELEGATED:-}" ]] || human=0
  local _human_evid=$(( _hp || _su || _cp_ok || _dl_ok || _op_ok || _oa_ok ))
  local _human_claim="$human"
  if (( human && ! _human_evid )) && [[ "$_lead_clear" == "1" ]]; then
    human=0
  fi
  # ── DIVE-3128: NAME THE PERSON, NOT THE PIPE ──────────────────────────────
  #
  # `$answered_by` at this point is the ACTOR — the identity of the process that
  # ran `task answer`. On the tap path that process is a BOT, so prefixing it with
  # `human:` produced `human:olivia`: an assertion about a person, built out of a
  # measurement of a relay. That is DIVE-3045, and it is not a forgery — it is the
  # honest output of asking the wrong question.
  #
  # So when the caller carried a tap, the person who pressed the button is what
  # gets stamped, and the relay is recorded in its OWN column further down. When
  # no tap was carried, nothing here changes: `$answered_by` stays the actor and
  # every existing path keeps its current stamp.
  #
  # `(( human ))` fences the whole thing. --tap-uid is provenance, never
  # authority: an answer that did not already qualify as human-sourced does not
  # become one by naming a Telegram id, so a tap presented without the DIVE-916
  # nonce or a non-agent SUDO_UID is still refused upstream and never reaches here.
  local _tap_name="" _tap_src="none"
  if (( human )) && [[ -n "$tap_uid" ]]; then
    _tap_name=$(_gate_tap_human_name "$tap_uid" "$tap_username") || _tap_name=""
    if [[ -n "$_tap_name" ]]; then
      case "$_tap_name" in tg:*) _tap_src="unnamed-uid" ;; *) _tap_src="resolved" ;; esac
      answered_by="$_tap_name"
    else
      # A tap_uid that is not a Telegram id at all. Do NOT fall through to the
      # actor — that silently restores the exact substitution this block removes.
      _tap_src="bad-uid"
      answered_by="tg:invalid"
    fi
  fi

  # ── DIVE-3128: A `human:` STAMP MAY NOT NAME AN AGENT ─────────────────────
  #
  # The cheap invariant, and it is checked on EVERY human stamp rather than only
  # on the tap path — because the tap path is where this was DISCOVERED, not the
  # only place it can happen. Any relay that clears a gate while running as an
  # agent reaches this line with an agent name in `$answered_by`, and the fix
  # above only covers the callers that were taught to send `--tap-uid`.
  #
  # REFUSED, NOT REPAIRED. There is no honest repair available here: the code knows
  # the name is wrong and has nothing better to put in its place, so it declines to
  # make the claim. `unattributed:<name>` keeps every fact that WAS measured (a
  # --human answer arrived, this process ran it) while withholding the one that was
  # not, and it does not start with `human:` — so cmd_trace, cmd_digest, cmd_proof
  # and the precedent engine, all of which key on `need_answered_by LIKE 'human:%'`,
  # stop counting it as a human touch with no change on their side. That is the
  # DIVE-2406 demotion pattern one screen up, applied to a different lie.
  #
  # It is a DEMOTION rather than a `fail`, deliberately. The answer itself is
  # already authorized by evidence this block does not re-litigate, and refusing
  # the WRITE would discard a decision a person may really have made and leave a
  # tier-2 gate open with no way to close it. What is refused is the CLAIM.
  #
  # `human` is deliberately NOT cleared: the two `(( ! human ))` guards below add
  # `lead:` / `lead:standing:` prefixes, and firing them here would relabel a
  # refused human claim as an authorized lead clear — a second wrong answer.
  local _attr_why="" _attr_unverified=0
  if (( human )); then
    if actor_human_name_ok "$answered_by"; then
      [[ "${ACTOR_HUMAN_NAME_WHY:-}" == "roster-unmeasured" ]] && _attr_unverified=1
      answered_by="human:${answered_by}"
    else
      local _attr_name="$answered_by"
      _attr_why="${ACTOR_HUMAN_NAME_WHY:-refused}"
      answered_by="unattributed:${_attr_name}"
      warn "$ident: refusing to record this answer as human:${_attr_name} — '${_attr_name}' is a name on the AGENT roster, so the stamp would assert a human where the record can only show a relay (DIVE-3128). Stored as '${answered_by}'. A button tap should carry --tap-uid=<telegram user id> so the person who pressed it is named."
      # STDERR IS NOT REDIRECTED HERE, and that is a correction rather than a
      # style choice. `_task_store_audit_log`'s off-prod-store withholding is
      # announced ONCE per invocation (DIVE-2010, `_TASK_STORE_AUDIT_FENCED`), so
      # a `2>/dev/null` on the FIRST call through it eats the announcement for
      # every later one — measured against tests/gate_answer_audit_unit.sh, whose
      # "a silent fence is the same fail-open shape as no fence" arm went red the
      # moment this row was added ahead of the write-site row with its stderr
      # discarded. The sibling refusal sites can redirect because each of them
      # `fail`s immediately after; this one returns and the write-site row still
      # has to be able to speak.
      _task_store_audit_log "task answer human-attribution" error 0 -- \
        "task=$ident" "type=$nt" "tier=$gtier" "reason=$_attr_why" \
        "refused_stamp=human:${_attr_name}" "stored=${answered_by}" \
        "tap_uid=${tap_uid:-none}" "relay_agent=${relay_agent:-none}" || true
    fi
  fi
  # DIVE-1182: a routed builder gate cleared by its designated lead is recorded as
  # lead-sourced provenance (NOT human:*) — honest that an agent lead, not a human,
  # cleared it. Never overrides a genuine human:* answer.
  [[ "$_lead_clear" == "1" ]] && (( ! human )) && answered_by="lead:${answered_by}"
  # DIVE-2099 (design note 3): a STANDING-authority clear must stay distinguishable
  # from a human tap AND from a routed lead-clear, forever — not merely in a log
  # line that can rotate or diverge from the row (DIVE-2090). So the distinction
  # is carried by the persisted provenance itself: `lead:standing:<actor>`. The
  # `lead:` prefix is preserved deliberately, so every existing `lead:*` consumer
  # (cmd_push's delegated-push predicate, the digest's human-touch count, the
  # proof ledger) keeps treating it as agent-sourced-not-human with no change;
  # the `standing:` infix is the new, additive fact. `need_answered_by` is inside
  # the DIVE-756 signed closure, so this marker is tamper-evident: a raw DB edit
  # that downgrades `lead:standing:main` to `lead:main` fails `gate-proof verify`.
  # DIVE-2518: name the actor the standing check AUTHENTICATED, not the one the
  # caller claimed. `_lead_standing` is decided above by `_gate_authenticated_actor`
  # == `_gate_standing_lead` — the sealed uid-first derivation — while this label
  # was built from `task_actor "$from"`, which took `--from` verbatim. The two can
  # name DIFFERENT agents, and the row would then read `lead:standing:<claimed>`
  # for a standing that was granted to <derived>: a proof string asserting exactly
  # what the check did not verify. The label now comes from the same resolver as
  # the decision, which is the property `gate-proof verify` is reading it for.
  # `_gate_authenticated_actor` returns EMPTY for a caller it cannot resolve to an
  # agent, and an empty name here would stamp the bare string `lead:standing:` —
  # a proof label naming nobody, which `gate-proof verify` and the human:* demotion
  # both then read as a malformed grant. Fall back to the uid-derived board actor,
  # which is the same derivation and never empty.
  if [[ "$_lead_standing" == "1" ]] && (( ! human )); then
    local _ls_who; _ls_who=$(_gate_authenticated_actor)
    [[ -n "$_ls_who" ]] || _ls_who=$(task_actor "")
    answered_by="lead:standing:${_ls_who}"
  fi

  # DIVE-756: stamp the REAL invoker uid ($SUDO_UID survives `sudo -u agent-X`,
  # unlike need_answered_by) and a tamper-evidence signature over the closure
  # facts. We compute the timestamp in shell (not datetime('now')) so the exact
  # same string is signed AND stored, letting `gate-proof verify` recompute it.
  # Signing needs the root-only key: in a root context we sign in-process; from
  # the non-root trusted path (dashboard exec as claude) we re-exec the root-only
  # `gate-proof sign` over sudo. Best-effort — a box that can't sign just stores
  # an empty sig (verify reports "unsigned"); the answer NEVER fails on this.
  #
  # DIVE-2760: best-effort is still the right posture for the WRITE — losing a
  # human's answer because a box cannot sign would be worse than storing it
  # unsigned — but "never fails" was implemented as "never says anything", and
  # those are different. Record WHY the mint came back empty so the notice below
  # can name it. The three causes have three different remedies and are otherwise
  # indistinguishable from an empty column.
  local _uid; _uid=$(_gate_closure_subject_uid)
  local _ts; _ts=$(date -u '+%Y-%m-%d %H:%M:%S')
  local _vfs=""; [[ "$nt" != "secret" ]] && _vfs="$value"
  local _sig="" _sig_why=""
  if [[ -n "$_uid" ]]; then
    if _gate_is_root; then
      _gate_proof_ensure_key 2>/dev/null || true
      _sig=$(_gate_closure_sign "$id" "$nt" "$_vfs" "$answered_by" "$_ts" "$_uid" 2>/dev/null || echo "")
      [[ -n "$_sig" ]] || _sig_why="running as root, but the gate-proof key could not be created or read on this box"
    else
      _sig=$(_gate_closure_payload "$id" "$nt" "$_vfs" "$answered_by" "$_ts" "$_uid" \
               | sudo -n 5dive gate-proof sign 2>/dev/null || echo "")
      [[ -n "$_sig" ]] || _sig_why="this seat has no passwordless sudo for \`5dive gate-proof sign\` (cli-scoped agents do not; root-all and cli-root seats do)"
    fi
  else
    _sig_why="no invoker uid could be derived, so the closure has no subject to sign for"
  fi
  local _uidsql="NULL"; [[ -n "$_uid" ]] && _uidsql="$_uid"

  # DIVE-6856: the DIVE-2411 false record one step on, on a gate that DID name a
  # store. A partner box's owner tapped ✅ Provided on a key they had never been
  # given; the gate closed and the seat was told "$KEY is set in your environment",
  # found nothing, and blamed the platform. A drop-target gate (KEY + connector)
  # now closes only when KEY is in that store, read by the check the secure link's
  # own close uses. The drop and `secret write --task` write first, so they pass.
  # A store this process cannot read refuses too: unread is not saved. Placed
  # after every provenance check and before the write: who may answer is decided
  # first, and a refused answer never moves the row.
  if [[ "$nt" == "secret" ]] && (( ! _declined )); then
    local _sk _sc _landed=0
    _sk=$(db "SELECT COALESCE(secret_key,'') FROM tasks WHERE id=${id};")
    _sc=$(db "SELECT COALESCE(connector,'') FROM tasks WHERE id=${id};")
    if [[ -n "$_sk" && -n "$_sc" ]]; then
      _secret_key_landed "$_sk" "$_sc" || _landed=$?
      if (( _landed )); then
        local _nl _who; _who=$(db "SELECT COALESCE(assignee,'') FROM tasks WHERE id=${id};")
        _nl=$(_seat_owner_lang "$_who" 2>/dev/null || printf en)
        _task_store_audit_log "gate.secret-not-landed" refused 0 -- \
          "id=${id}" "task=${ident}" "key=${_sk}" "connector=${_sc}" "store=$([[ $_landed == 2 ]] && echo unreadable || echo absent)" 2>/dev/null || true
        if [[ "$_nl" == ru ]]; then
          fail "$E_CONFLICT" "Ключ ещё не сохранён: откройте защищённую ссылку. ($ident: ${_sk} нет в хранилище ${_sc}$([[ $_landed == 2 ]] && echo ', или его не прочитать отсюда'); вопрос остаётся открытым. Агенту: скажите владельцу, что ключ не дошёл, и заново подайте запрос ключа — придёт новая ссылка.)"
        fi
        fail "$E_CONFLICT" "The key isn't saved yet: open the secure link. ($ident: ${_sk} is not in the ${_sc} store$([[ $_landed == 2 ]] && echo ', or it cannot be read from here'), so the gate stays open and its seat is not told it is set. Agent: tell the owner the key has not arrived and re-file the secret gate, which sends a fresh link.)"
      fi
    fi
  fi

  # Record the answer. A `secret` gate NEVER stores its value — writing a raw
  # key into this group-claude-readable db is a plaintext-secret-at-rest leak.
  # We only stamp need_answered_at (the "provided" signal); the agent loads the
  # key out-of-band. decision/approval/manual store the value in need_answer.
  local _landed_n=""
  if [[ "$nt" == "secret" ]] && (( _declined )); then
    # DIVE-8709: the word is not a secret, and it is how the seat (and `task
    # show`) tells a no from a key that landed. The signed payload stays "" for
    # every secret gate, as inbox.sh's verifier expects.
    _landed_n=$(db "UPDATE tasks SET need_answer='declined', need_answered_at=$(sqlq "$_ts"), need_answered_by=$(sqlq "$answered_by"), need_answered_uid=${_uidsql}, need_answer_sig=$(sqlq "$_sig") WHERE id=${id}${_ask_guard}; SELECT changes();")
  elif [[ "$nt" == "secret" ]]; then
    (( value_set )) && fail "$E_USAGE" "$ident is a secret gate — do not pass --value (except --value=declined, to say no); run: 5dive task answer $ident"
    _landed_n=$(db "UPDATE tasks SET need_answered_at=$(sqlq "$_ts"), need_answered_by=$(sqlq "$answered_by"), need_answered_uid=${_uidsql}, need_answer_sig=$(sqlq "$_sig") WHERE id=${id}${_ask_guard}; SELECT changes();")
  else
    (( value_set )) || fail "$E_USAGE" "--value is required (the human's answer)"
    _landed_n=$(db "UPDATE tasks SET need_answer=$(sqlq "$value"), need_answered_at=$(sqlq "$_ts"), need_answered_by=$(sqlq "$answered_by"), need_answered_uid=${_uidsql}, need_answer_sig=$(sqlq "$_sig") WHERE id=${id}${_ask_guard}; SELECT changes();")
  fi

  (( ! ask_id_set )) || [[ "$_landed_n" == "1" ]] || _task_answer_ask_moved "$id" "$ident" "$ask_id"

  # DIVE-4833 — THE AUDIT ROW FOR AN APPROVAL OUTCOME. Allow and deny are
  # recorded as DIFFERENT events rather than one 'answered' event carrying a
  # value, because the question an auditor asks is "what was authorised here",
  # and a grep that has to parse the value to answer it will eventually be
  # written wrong. The other two outcomes of the same four — timeout and
  # stale-response — are emitted by _gate_expire_due and by the expiry guard
  # above, so all four live in one namespace and one `audit_log` grep finds them.
  #
  # Scoped to `approval`: a decision's value is free text and a secret's must
  # never be written anywhere, so neither has an allow/deny shape to record.
  if [[ "$nt" == "approval" ]]; then
    local _outcome="other"
    case "$value" in
      approve|approved|allow|allowed|yes) _outcome="allow" ;;
      deny|denied|reject|rejected|no)     _outcome="deny" ;;
    esac
    _task_store_audit_log "gate.approval-${_outcome}" ok 0 -- \
      "id=${id}" "task=${ident}" "value=${value}" "by=${answered_by}" \
      "expires_at=$(db "SELECT COALESCE(need_expires_at,'') FROM tasks WHERE id=${id};" 2>/dev/null || printf '')" 2>/dev/null || true
  fi

  # DIVE-2760: an unsigned closure is stored, reported OK, and then refused by a
  # broker somewhere else, later, in a different command, to a DIFFERENT agent —
  # with a message about tampering. Say it HERE, at the moment the row is written,
  # because this is the only point where the cause and the remedy are both in view.
  #
  # Three facts the reader cannot derive from an empty column, so all three are
  # stated: (1) the answer LANDED — this is not a failed answer and re-answering
  # is not a retry of a lost write; (2) WHO gets refused is not who is being
  # warned — the signature is minted here by the ANSWERER and nothing re-signs at
  # act time (broker.sh:103 reads the stored `need_answer_sig`, and the acting
  # agent's tier never enters the check), so the refusal surfaces on the maker's
  # next round-trip; (3) the remedy is a different ANSWERER, not a new grant.
  #
  # Deliberately a warn and not a `fail`: `require_sig` is 1 only on the push and
  # deploy root executors, so a gate that no broker will ever check is unharmed by
  # an empty sig and must not lose its answer over one. This fires exactly when
  # something is already broken — the legitimate non-root path (dashboard exec as
  # `claude`) signs fine, so a healthy box prints nothing.
  if [[ -z "$_sig" ]]; then
    warn "gate closure for ${ident} was stored UNSIGNED (need_answer_sig is empty)."
    warn "  The answer IS recorded and the gate is cleared — what is missing is the"
    warn "  DIVE-756 tamper-evidence signature over the closure."
    warn "  why: ${_sig_why:-the signing step produced no signature}"
    warn "  consequence: a DELEGATED PUSH or DEPLOY on ${ident} will be REFUSED later"
    warn "    (\"gate on ${ident} has no valid signed closure\"). The closure is signed by"
    warn "    the ANSWERER, not by the agent acting on it, so that refusal lands on the"
    warn "    maker's next round-trip and reads as tampering rather than as this."
    if [[ "$answered_by" == lead:* && -n "${_routed_rev:-}" ]]; then
      local _retry_cmd
      _retry_cmd=$(_gate_routed_answer_command "$ident" "$value")
      warn "  fix: this answer-once gate cannot be re-signed. Re-file it, reconcile the"
      warn "    managed standard-seat grants by installing/upgrading the current CLI, then"
      warn "    have the routed reviewer run the ordinary command the gate names:"
      warn "      $_retry_cmd"
      warn "    Do NOT use agent-to-root sudo or grant gate-proof sign: neither is the"
      warn "    routed-reviewer evidence path, and the latter can forge human:* closures."
    else
      warn "  fix: have this gate re-answered from a seat that can sign — root"
      warn "    (\`sudo 5dive task answer ${ident} ...\`) or an agent whose sudo covers"
      warn "    \`5dive gate-proof sign\`. Do NOT grant that to a cli-scoped seat: it signs"
      warn "    arbitrary stdin, so the grant forges any closure, including a human:* one."
    fi
  fi

  # DIVE-2410: the gate is settled, so its buttons must stop looking tappable.
  # AFTER the write, never before — the settled state is the DB row, and a
  # Telegram edit is best-effort. Covers the human tap, a lead-clear, and a
  # dashboard/CLI answer, since all three land in this one function.
  # DIVE-3228: a HUMAN answer leaves a receipt (the card is their record of what
  # they approved and must survive); a lead:* / auto:* answer kills it, because
  # they never acted and there is no record of theirs to preserve.
  if [[ "$answered_by" == human:* ]]; then
    _task_gate_card_apply "$ident" settle "answered by ${answered_by}" "$answered_by" || true
  else
    _task_gate_card_apply "$ident" die "answered by ${answered_by}" "$answered_by" || true
  fi

  # INST-4: the gate CLEAR — the row that decides whether this task's timeline
  # reads "zero-human" or "a human authorized it", so it is worth more care than
  # the emits around it.
  #
  # Provenance is read BACK OUT of the row, not taken from $answered_by, for the
  # DIVE-2090 reason spelled out below: the shell variable is the intent to
  # write, and only the persisted column is the state that landed. A ledger that
  # records intent would attest to clears that never happened.
  #
  # The answer VALUE is hashed, never stored — and for a secret gate not even
  # hashed: `_vfs` is empty there by construction, so the one gate type whose
  # payload is a live credential contributes no digest at all. A digest of a
  # short, guessable answer is not the protection it looks like.
  local _lg_prov; _lg_prov=$(db "SELECT COALESCE(need_answered_by,'') FROM tasks WHERE id=${id};" 2>/dev/null)
  ledger_emit gate.answered ident="$ident" task_id="$id" actor="${_lg_prov:-unknown}" \
    policy="tier${gtier}:${nt}" out="$_vfs" \
    detail="${nt} gate cleared by ${_lg_prov:-<unrecorded>}$([[ "$_lg_prov" == human:* ]] && echo ' (human touchpoint)')"
  # DIVE-4866: the gate-answer receipt, including whether the answer matched
  # --recommend. Read off the row, never from $value; a secret's value is not
  # carried at all. Additive only; see src/lib/reflex.sh.
  reflex_gate_receipt "$id" 2>/dev/null || true
  # DIVE-3932: gate.closed on whatever run is open for the row. The answer is
  # not stored (it can be a credential — see the hashing note above); only the
  # fact and the answerer's PROVENANCE CLASS are, which is what a run timeline
  # needs to show "this attempt waited on a person here".
  _run_event_for_task "$id" gate.closed \
    "{\"type\":$(_run_json_str "$nt"),\"by\":$(_run_json_str "${_lg_prov%%:*}")}" || true

  # DIVE-2412 acceptance: WHICH evidence form cleared this gate must be
  # recoverable FROM THE ROW, not only from a log line that can rotate or diverge
  # from it (DIVE-2090). A tap (`nonce`), a dashboard/on-box exec (`sudo-uid`), the
  # tier<2 chat-only proof (`channel-chat`) and the tier-2 citation
  # (`channel-session`) all persist as need_answered_by=human:*, so without this
  # column the four are indistinguishable afterwards — and `channel-session` is the
  # only one that cleared a tier-2 gate with nobody touching a button. That
  # distinction is the audit question this feature creates, so it is stored, not
  # derived. `+`-joined when more than one form was present; `none` when a
  # non-human path (a decision gate, an auto-answer) wrote the row.
  # _hp/_su are function-scope locals initialized to 0 since DIVE-2406, and the
  # other flags are set only on the paths that raise them — hence the :-0
  # defaults, which are belt-and-braces rather than a guess.
  # DIVE-2799: the five append lines that used to sit here are now
  # `_gate_evidence_form`, because the SAME string has to reach the append-only
  # audit log as well and two copies of this vocabulary would drift. The token
  # spelling and order are unchanged, so this column's values are byte-identical
  # to what DIVE-2412 shipped — EXCEPT for the tier-2 decision case below, which
  # they were wrong about.
  #
  # THE `_t2_*` OR IS A BUG FIX, NOT DEFENSIVENESS, and it was found by the
  # harness for this change rather than reasoned out. `_hp`/`_su` are raised ONLY
  # inside the approval/secret/manual/access evidence block, which does not run
  # for a `decision` gate. The tier-2 floor computes its OWN `_t2_hp`/`_t2_su` and
  # never fed them back here. So a tier-2 DECISION gate cleared by a valid nonce
  # stored `human_evidence='none'` — the form was verified, admitted, and then not
  # recorded. Measured on this tree: the t2 audit row read `nonce_valid=1` while
  # the column on the same answer read `none`.
  #
  # That is precisely the population DIVE-2799's body flags as separately
  # unmeasured ("decision-type tier-2 gates ... never reach this audit line"), so
  # a fix that named the form everywhere EXCEPT there would have reproduced the
  # ticket at a different address — the DIVE-2777 shape the body warns about.
  #
  # SCOPED TO THE RECORD ON PURPOSE: `_hp`/`_su` themselves are left alone because
  # DIVE-2406 reads them at the provenance stamp, and this change must not move
  # any authorization or provenance outcome — only what the record SAYS about one.
  # `${_t2_*:-0}` because those locals exist only when the tier-2 branch ran.
  local _evform; _evform=$(_gate_evidence_form \
    "$(( ${_hp:-0} || ${_t2_hp:-0} ))" "$(( ${_su:-0} || ${_t2_su:-0} ))" \
    "${_cs_ok:-0}" "${_cp_ok:-0}" "${_lead_clear:-0}" "${_dl_ok:-0}" "${_op_ok:-0}" "${_oa_ok:-0}")
  db "UPDATE tasks SET human_evidence=$(sqlq "${_evform:-none}") WHERE id=${id};"
  # DIVE-7164: a gate filed with --browser-ask: the owner's yes is that approval.
  # Reads the stored answer and evidence back off the row, as the ledger does.
  [[ "$nt" == approval ]] && declare -F _owner_ask_gate_settle >/dev/null && _owner_ask_gate_settle "$id" "$ident" "$value"

  # DIVE-3128: the RELAY and the TAPPING UID, in their own columns.
  #
  # Written unconditionally (empty when there was no tap) so the columns mean
  # "this is what the answer carried", not "somebody remembered to set them".
  # A reader can now separate the two questions the old single string conflated:
  # `need_answered_by` says who decided, `need_answered_relay` says whose bot
  # carried it.
  #
  # NOT INSIDE THE DIVE-756 SIGNED CLOSURE, and say so rather than let a reader
  # assume otherwise. The closure signs need_answer/at/by/uid — so the HUMAN NAME
  # is tamper-evident, which is the field this ticket is about — while the relay
  # is corroborating context that a raw DB edit could change without failing
  # `gate-proof verify`. Widening the signed payload would invalidate every
  # signature already stored on the board, so it is a separate decision.
  db "UPDATE tasks SET need_answered_relay=$(sqlq "${relay_agent}"), need_answered_tap_uid=$(sqlq "${tap_uid}") WHERE id=${id};"

  # DIVE-3128: THE TAP LEDGER. A button tap was the least-recorded path in the
  # system for the most rigorously evidenced control. Written AFTER the row, and
  # reading the persisted stamp back out rather than the variable, for the
  # DIVE-2090 reason: a ledger built from intent greens identically whether or not
  # the write landed.
  if [[ -n "$tap_uid" || -n "$relay_agent" || -n "$tap_msg" ]]; then
    local _tap_persisted; _tap_persisted=$(db "SELECT COALESCE(need_answered_by,'') FROM tasks WHERE id=${id};")
    # THE VERDICT IS THREE-VALUED for the same reason the roster predicate is:
    # `stored` must mean "checked the name against the roster and it was clean",
    # never "could not look". A run with no readable registry says so in the
    # ledger instead of producing a line indistinguishable from a verified one.
    local _tap_verdict="stored"
    if [[ -n "$_attr_why" ]]; then _tap_verdict="refused:${_attr_why}"
    elif (( _attr_unverified )); then _tap_verdict="stored:roster-unmeasured"
    fi
    local _tap_nonce="absent"; [[ -n "$human_proof" ]] && _tap_nonce="presented"
    _gate_tap_log "$ident" "${gtier:-}" "$nt" "$tap_uid" "$tap_username" "$tap_msg" \
      "$relay_agent" "${_tap_name:-}" "$_tap_persisted" \
      "$_tap_nonce" "$_tap_verdict" "$_tap_src" || true
  fi
  # DIVE-7765: what the ledger write did reaches the caller, never a raw shell
  # error. Empty when no tap was relayed (the JSON then carries null).
  local _tap_logged="" _tap_note=""
  if [[ -n "$tap_uid" || -n "$relay_agent" || -n "$tap_msg" ]]; then
    _tap_logged="${TASK_TAP_LOGGED:-0}"
    [[ "$_tap_logged" == "1" ]] || _tap_note=" — tap NOT recorded in the tap ledger: ${TASK_TAP_LOG_WHY:-unknown reason}"
  fi

  # DIVE-2099: the authoritative record of a STANDING-authority clear. Emitted
  # AFTER the write and reading `need_answered_by` BACK OUT of the row, so it
  # audits the state that actually landed rather than the intent to write it
  # (DIVE-2090: gate-answer state was reaching the DB off the audited path, and a
  # pre-check row greens identically whether or not the write happened). This is
  # a privilege being exercised by the party that asked for it, so it names the
  # authenticated caller, the real invoker uid, the tier and type it was allowed
  # under, and the persisted provenance — enough to re-derive the eligibility
  # decision from the log alone. Never fails the answer.
  #
  # `standing_lead=` is the NAME the sealed constitution carried at clear time and
  # `authority_source=` says where it came from, so a reader can tell an anchored
  # clear from the iteration-1 chart-derived one without diffing the binary.
  # `filer=`/`routed_reviewer=` are recorded as context and are NOT inputs to the
  # decision — the audit must not imply an authority the code does not consult.
  if [[ "$_lead_standing" == "1" ]]; then
    local _ls_persisted; _ls_persisted=$(db "SELECT COALESCE(need_answered_by,'') FROM tasks WHERE id=${id};")
    _task_store_audit_log "task answer lead-standing-clear" \
      "$([[ "$_ls_persisted" == lead:standing:* ]] && echo ok || echo error)" 0 -- \
      "task=$ident" "type=$nt" "tier=$gtier" "authority=DIVE-2099 org-lead standing (engineering approval)" \
      "authority_source=sealed-constitution:authority.eng_approval_lead" \
      "authenticated_caller=${_ls_auth:-}" "standing_lead=${_ls_lead:-}" "filer=${_ls_filer:-}" "routed_reviewer=${_routed_rev:-<none>}" \
      "persisted_provenance=${_ls_persisted:-<none>}" "invoker_uid=${_uid:-}" "human=$human" 2>/dev/null || true
  fi

  # DIVE-2090: audit the answer AT THE WRITE, for EVERY need_type. Until now the
  # only `task answer gate` rows came from the PRE-CHECKS above — the
  # approval/secret/manual/access evidence block and the tier-2 floor refusal —
  # so a `decision` gate, and any gate that is neither one of those four types
  # nor tier-2-refused, stored need_answer/at/by/uid/sig with NO audit event
  # behind it at all. That is the reported defect (three instances on DIVE-2051 /
  # DIVE-2084): a stored, signed, nonce-bearing gate answer that the audit log
  # cannot account for, which is exactly the property DIVE-756 exists to provide.
  # Scale when this landed: AT LEAST 78 answered `decision` gates on the live
  # board, none of them auditable (2026-07-26 17:16 UTC; need_type='decision' AND
  # need_answered_at IS NOT NULL AND need_answered_by NOT LIKE 'auto:%'; 127
  # across all types). A lower bound at a moment, not a fixed fact — it climbs
  # with every gate the fleet answers.
  #
  # The divergence ran BOTH ways, so this is not just a missing row. The
  # pre-check rows are emitted BEFORE the write and report a CHECK outcome: an
  # approval that passes the evidence block and then trips the tier-2 floor, or
  # hits the `--value is required` / secret `--value` usage `fail` just above,
  # leaves an `ok` row behind with no answer stored. This row is emitted AFTER
  # the UPDATE and reports the provenance AS STORED, so `task answer gate` at
  # last means "an answer was written" rather than "a check passed". The two are
  # distinguishable by the `answered_by=` field, which only this site carries.
  #
  # Fenced like its sibling call sites (DIVE-2054): a row built from live
  # TASKS_DB state must not be written into the fleet audit log by a fixture
  # store. `|| true` because the write has ALREADY landed — an audit log that
  # cannot be written must never fail an answer that is already durable (a
  # missing row is the defect we are fixing, but losing the answer would be
  # worse, and the caller has no way to retry a half-applied answer). NEVER logs
  # $value: a secret gate stores nothing, and a decision answer is the human's
  # prose, neither of which belongs in the fleet log.
  #
  # DIVE-2799: `evidence=` BELONGS HERE most of all, and putting it only at the
  # pre-check sites would have missed the population the ticket flags as
  # separately unmeasured. The approval/secret/manual evidence block does not run
  # for a `decision` gate at all, so a tier-2 decision clear reaches NEITHER
  # pre-check row — "decision-type tier-2 gates never reach this audit line" is
  # written into DIVE-2799's own body as an unmeasured class. This site fires for
  # EVERY answered gate regardless of type, and per the paragraph above its
  # presence implies a WRITE rather than a passed check. So this is the row that
  # makes "grep separates the evidence forms across history" true of the whole
  # population instead of only the human-gate subset.
  # `$_evform` is the SAME string written to `tasks.human_evidence` sixty lines
  # up — deliberately the same variable, not a recomputation, so the column and
  # the log cannot disagree about one answer.
  local _caller4; _caller4=$(_gate_caller_user)
  _task_store_audit_log "task answer gate" ok 0 -- \
    "task=$ident" "type=$nt" "tier=${gtier:-}" "answered_by=$answered_by" \
    "uid=${_uid:-}" "sig=$([[ -n "$_sig" ]] && echo present || echo absent)" \
    "human=$human" "lead_clear=$_lead_clear" "cp_ok=$_cp_ok" \
    "human_claim=$_human_claim" \
    "evidence=${_evform:-none}" "filer_answered=$(_gate_filer_answered "$id" "$_caller4")" \
    "caller=$_caller4" "sudo_uid=${SUDO_UID:-}" || true

  # DIVE-909: a standalone MANUAL gate answered "done" is the human saying "this
  # is handled / complete" — close the task as DONE, not back to todo. Without
  # this a park-marker holding COMPLETED work had no honest close: the agent
  # can't `task done` (blocked by its own pending gate, DIVE-555) and the only
  # agent-allowed escape was `task cancel`, which mislabels finished work as
  # cancelled (DIVE-524). The already-shipped ✅ Done tap (tna:<id>:done ->
  # `task answer --value=done`, DIVE-356) now lands here and closes cleanly — no
  # plugin/fork change needed. Loop GATE steps are EXEMPT (_lk=gate:*): a manual
  # answer there drives the relay advance below, which owns that status move.
  # DIVE-2228: _lk and _close_done are resolved ABOVE, before any write, because
  # the closed-row refusal keys on them. Do not recompute them here.
  if (( _close_done )); then
    # Close as done + stamp a result IF empty (never clobber real work notes) so
    # the dashboard/creator sees why it closed rather than a blank card.
    # DIVE-2228: the status predicate is defence in depth — the refusal above is
    # the real fence. It is kept so this UPDATE cannot re-stamp a graded row even
    # if a future caller reaches it by another route.
    db "UPDATE tasks SET status='done', done_at=datetime('now'),
           result=CASE WHEN COALESCE(result,'')='' THEN 'Closed via manual-gate tap — marked done by '||$(sqlq "$answered_by") ELSE result END
        WHERE id=${id} AND status NOT IN ('done','cancelled');"
    # DIVE-1415: a manual-gate answer that closes the task DONE is terminal — its
    # dependents must release just as they would on `task done`.
    _task_cascade_unblock "$id" || true
    _task_tell_filer "$id" done || true   # DIVE-5852: the filer's opt-in wake
  else
    # Clearing the gate ≠ unblocking. `status='blocked'` is overloaded (human
    # gate AND task-task `block` edges), so RECOMPUTE rather than hardcode todo:
    # flip to todo only if no block edges remain — same edge-check `unblock` does
    # — else stay blocked (still waiting on another task). Answered-ness lives in
    # need_answered_at, so the task already left the inbox regardless of status.
    # DIVE-4817: ...and RECOMPUTE means recompute, not assert. The status the
    # row held when the gate was filed is on the row (gate_prev_status), so a
    # human's answer returns an in_progress row to its maker instead of dropping
    # it back into the queue as unclaimed work an hour later.
    # DIVE-4896: ...unless the maker has moved on to another row since. `yield`
    # restores such a row to 'todo' instead, so the seat never holds two
    # in_progress rows; see the helper's header for why only this caller yields.
    db "$(_gate_restore_status_sql "${id}" yield)"
  fi

  # DIVE-4537: the cap escalation was just answered — EXECUTE the disposition.
  # Deliberately after the block above: that one recomputes `blocked` -> `todo`
  # for the generic case, and the executor's branches overwrite the status it
  # leaves. The work lives in `_task_escalation_execute` because a typed answer is
  # only one of five writers of this gate's answer — see that function's header.
  local _esc_pingmsg=""
  if [[ "$nt" == "decision" && "$_lk" != gate:* ]] \
     && _task_escalation_execute "$id" "$ident" "$value" "$answered_by" \
     && [[ "$_ESC_EXEC_VERB" == "resume" ]]; then
    # The ping follows the WORK, not the gate. `owner` was resolved before any
    # write (gate_filed_by first), which on this gate is the verifier who
    # rejected — pinging them to "resume the task" is the hand-back that left
    # DIVE-4520 with no owner.
    owner="$_ESC_EXEC_MAKER"
    _esc_pingmsg="${ident} — the stop was lifted and it is back with you for another pass. The last review feedback is on the row (\`5dive task show ${ident}\`); fix it and \`5dive task deliver ${ident}\`."
  fi

  local newstatus; newstatus=$(db "SELECT status FROM tasks WHERE id=${id};")

  # DIVE-552: a loop GATE step was just answered → advance the relay. Approve
  # (decision "Approve →", or any manual answer) closes the gate step and frees
  # the next step; "Do better ↩" bounces to the previous step to redo (re-blocks
  # the gate by it; when that step re-completes the gate re-fires fresh). Reuses
  # _task_loop_advance + the block edges. Best-effort; never fails the answer.
  # (_lk was resolved above for the DIVE-909 close-as-done check — reuse it.)
  # DIVE-560: a loop APPROVAL gate only advances on a HUMAN-cleared answer
  # (need_answered_by=human:*). The answer path above already blocks an agent
  # self-answering an approval gate; this makes the loop's "the final say is
  # yours" guarantee explicit and regression-proof — if a non-human path ever
  # clears it (e.g. a future regression, or the audited sudo-bypass), the relay
  # simply doesn't advance. manual gates stay agent-answerable (agents
  # legitimately resolve those), so they're exempt. Falling through here without
  # advancing still records the answer + emits the success output below.
  # DIVE-2406 made this branch REACHABLE for a case that used to slip past it: a
  # lead-cleared loop approval gate whose clearer also passed `--human` was
  # stamped `human:<lead>` and advanced the relay. It is now stamped `lead:<lead>`
  # and does NOT advance — which is what the paragraph above always said should
  # happen ("if a non-human path ever clears it ... the relay simply doesn't
  # advance"); the advance was previously bought with a label that was not true.
  # Deliberately NOT widened to `lead:*`: that would hand a lead the loop-advance
  # authority DIVE-560 reserves for the human, which is a grant, not a relabel.
  # Measured before shipping: 2 answers fleet-wide have ever carried
  # lead_clear=1 + human=1 (DIVE-2121, DIVE-2400) and neither was a loop step, so
  # no live loop changes behaviour — but a future routed loop gate will stall here
  # rather than advance, and that is the intended reading of DIVE-560.
  local _gate_may_advance=1
  if [[ "$_lk" == "gate:approval" ]]; then
    local _ab; _ab=$(db "SELECT COALESCE(need_answered_by,'') FROM tasks WHERE id=${id};")
    case "$_ab" in human:*) : ;; *) _gate_may_advance=0 ;; esac
  fi
  case "$_lk" in
    gate:*)
      if (( _gate_may_advance )); then
      # Bounce (redo the previous step) vs advance. Match the reject vocabulary
      # of BOTH gate styles: the old decision options ("Do better ↩") and the
      # approval buttons ("denied" — DIVE-560). NB "denied" does NOT contain the
      # substring "deny", so it must be matched explicitly; missing it would let a
      # human's DENY silently ADVANCE the loop. Anything else (approve/approved)
      # advances.
      if (( _loop_bounce )); then
        if [[ -n "$_prev" ]]; then
          # DIVE-2228: the fence goes IN THE WHERE, matching the idiom the
          # else-branch above has always used, so a future write here either
          # copies its neighbours or looks visibly different from all of them.
          # THE ${_prev} WRITE IS DELIBERATELY NOT FENCED — it targets a
          # DIFFERENT row, and reopening completed work is the whole point of a
          # bounce. DIVE-2261 preflights the exceptional CANCELLED state before
          # any answer write; a WHERE status fence here would create a partial
          # commit (answered gate, no redo) instead of an honest refusal.
          # tests/task_answer_closed_row_unit.sh enumerates these writes and
          # asserts the rule per target, so the exemption is graded, not assumed.
          db "INSERT OR IGNORE INTO task_deps (task_id, blocked_by) VALUES (${id}, ${_prev});
              UPDATE tasks SET status='blocked' WHERE id=${id} AND status NOT IN ('done','cancelled');
              UPDATE tasks SET status='todo', started_at=NULL WHERE id=${_prev};"
          local _pw _pl; _pw=$(db "SELECT COALESCE(assignee,'') FROM tasks WHERE id=${_prev};"); _pl=$(db "SELECT title FROM tasks WHERE id=${_prev};")
          [[ -n "$_pw" ]] && ( _5DIVE_SYSTEM_NOTICE=1 cmd_send "$_pw" --from="loop" --message="↩ Loop bounced back — redo: ${_pl}" ) >/dev/null 2>&1 || true
        fi
      else
        # DIVE-2228: defence in depth, same as the close-as-done branch — a
        # gate STEP that is already closed is refused above, before any write.
        db "UPDATE tasks SET status='done', done_at=datetime('now') WHERE id=${id} AND status NOT IN ('done','cancelled');"
        _task_loop_advance "$id" || true
        # DIVE-1415: _task_loop_advance only frees this gate's loop-STEP siblings;
        # a non-loop task blocked_by this gate step is a cross-DAG dependent it
        # never touches. Cascade so those release on the gate's terminal close.
        _task_cascade_unblock "$id" || true
        _task_tell_filer "$id" done || true   # DIVE-5852: the gate-step close-as-done
      fi
      fi
      ;;
  esac

  # Best-effort resume ping over the existing agent-send path. We deliberately
  # do NOT embed the answer value: cmd_send mirrors the outbound into the group
  # chat, so a `secret` answer would leak. The agent reads need_answer itself
  # via `task show` (its own pane only). A stopped or non-agent owner just
  # yields pinged:false — it never fails the answer.
  local pinged=0
  # DIVE-4896: A GATE-ANSWER PING IS NOT A DISPATCH. When the seat it would go
  # to is working a DIFFERENT in_progress row, the ping either lands mid-turn on
  # that row (one row per turn, broken) or — what the journal actually showed on
  # DIVE-4891 — sits spooled until a restart and is drained as the fresh
  # session's first input, pre-empting the heartbeat's own choice of row while
  # the other row is still marked in_progress. So send nothing: the restore above
  # already put this row back on 'todo', the answer is on the row, and the
  # heartbeat hands it over with a proper goal once the seat is free. The same
  # holds for the cap-escalation "resume" branch, whose executor writes 'todo'
  # itself. A seat idle-waiting on THIS gate still gets the ping, unchanged.
  local _busy_on=""
  if [[ -n "$owner" ]] && (( ! _close_done )); then
    _busy_on=$(_gate_seat_busy_elsewhere "$id" "$owner") || _busy_on=""
  fi
  # DIVE-909: a close-as-done manual gate needs no "resume the task" ping — the
  # task is finished, not waiting to resume. Skip it (the `now done` output is
  # the signal); pinging the owner to resume a closed task is just confusing.
  if [[ -n "$owner" ]] && (( ! _close_done )) && [[ -z "$_busy_on" ]]; then
    local pingmsg
    if [[ -n "${_esc_pingmsg:-}" ]]; then
      pingmsg="$_esc_pingmsg"
    elif [[ "$nt" == "secret" ]] && (( _declined )); then
      local _dk; _dk=$(db "SELECT COALESCE(secret_key,'') FROM tasks WHERE id=${id};")
      pingmsg="${ident} secret gate DECLINED — your owner said no${_dk:+ to ${_dk//,/, }}, so nothing was saved. Do not ask for it again: carry on without it, or close the task and say what it needed."
    elif [[ "$nt" == "secret" ]]; then
      # DIVE-5319: say WHERE when the gate named it. The owner may have pasted it
      # from the dashboard or the Mini App, so "where you expected it" is now a
      # file this seat should be told, not left to remember.
      local _ping_sk _ping_conn
      _ping_sk=$(db "SELECT COALESCE(secret_key,'') FROM tasks WHERE id=${id};")
      _ping_conn=$(db "SELECT COALESCE(connector,'') FROM tasks WHERE id=${id};")
      pingmsg=$(_secret_gate_provided_msg "$ident" "$_ping_sk" "$_ping_conn")
    else
      pingmsg="${ident} gate cleared — your '${nt}' ask was answered. Resume the task; run \`5dive task show ${ident}\` for the value."
    fi
    local actor; actor=$(task_actor "$from")
    local -a _from=(); valid_sender_label "$actor" && _from=(--from="$actor")
    if [[ "$from" == drop ]]; then
      # DIVE-5772: an owner who answered on the secure link's page has left the chat;
      # wake the seat now rather than leave the ping waiting for its next turn.
      # DIVE-6205: but NOT while the page waits. A seat that is mid-turn holds the
      # wake for up to AGENT_WAKE_BUDGET_SECS (105s), the page gives up on this verb
      # at 60s, and the owner was told "Nothing was saved" about a value that was
      # saved and a gate that was closed. The gate is recorded above; the wake
      # runs detached, and the ping counts as sent once it is handed off.
      _task_answer_ping_detached "$owner" --wake "${_from[@]}" --message="$pingmsg" && pinged=1 || true
    else
      # DIVE-5689: a system notice — the owner's pane gets it, its Telegram group does not.
      ( _5DIVE_SYSTEM_NOTICE=1 cmd_send "$owner" "${_from[@]}" --message="$pingmsg" ) >/dev/null 2>&1 && pinged=1 || true
    fi
  fi

  local note=""
  [[ $pinged -eq 1 ]] && note=" + pinged $owner"
  [[ -n "$_busy_on" ]] && note=" — not pinged: $owner is working ${_busy_on}, so this row waits in the queue for the heartbeat to hand over once that one closes"
  # DIVE-2212: do not make the answerer re-read the ambiguous option as the only
  # confirmation. Name both accounts and declare the authored frame. The raw
  # value remains in the structured need_answer field for compatibility, but the
  # human receipt does not merely echo it back and leave both readings intact.
  local _account_frame=0 _frame_filer="" _frame_answerer="" _frame_note=""
  if [[ "$nt" == "decision" ]] && _gate_option_has_second_person "$value"; then
    _account_frame=1
    _frame_filer=$(db "SELECT COALESCE(NULLIF(gate_filed_by,''), NULLIF(assignee,''), NULLIF(created_by,''), 'unknown') FROM tasks WHERE id=${id};")
    case "$answered_by" in
      human:*)         _frame_answerer="${answered_by#human:}" ;;
      lead:standing:*) _frame_answerer="${answered_by#lead:standing:}" ;;
      lead:*)          _frame_answerer="${answered_by#lead:}" ;;
      auto:*)          _frame_answerer="${answered_by#auto:}" ;;
      *)               _frame_answerer="$answered_by" ;;
    esac
    [[ -n "$_frame_answerer" ]] || _frame_answerer="unknown"
    _frame_note=" — account frame: filer=${_frame_filer}, answerer=${_frame_answerer}; second-person terms in the selected filer-authored option refer to ${_frame_answerer}"
  fi
  ok "$ident answered ($nt) — now ${newstatus}${note}${_frame_note}${_tap_note}" \
     '{id:($i|tonumber), status:$st, need_type:$nt, provided:true, declined:($dc=="1"), need_answer:(if $nt=="secret" then null else $v end), owner:(($o|select(length>0)) // null), pinged:($p=="1"), owner_busy_on:(($bo|select(length>0)) // null), option_account_frame:(if $af=="1" then {filer:$gf, answerer:$ga, second_person_refers_to:$ga} else null end), tap_logged:(if $tl=="" then null else ($tl=="1") end), tap_log_reason:(if $tl=="0" then $tw else null end)}' \
     --arg i "$id" --arg st "$newstatus" --arg nt "$nt" --arg v "$value" --arg o "$owner" --arg p "$pinged" --arg bo "$_busy_on" --arg dc "$_declined" \
     --arg af "$_account_frame" --arg gf "$_frame_filer" --arg ga "$_frame_answerer" \
     --arg tl "$_tap_logged" --arg tw "${TASK_TAP_LOG_WHY:-}"
}

# _task_answer_ping_detached <cmd_send args...> — DIVE-6205. The gate-answer ping,
# run so that the caller does not wait for it: the secure link's page waits on
# `task answer --from=drop`, and a wake into a mid-turn seat outlasts the page.
# A transient systemd unit when this box has systemd and we are root (the page's
# own unit stops, and kills what it started, once the page idles out, which can
# come before a 105s wake ends); else a child with every inherited descriptor
# closed (_task_detach_inherited_fds: a kept pipe would hold the caller's
# command substitution open for the whole wake). rc 0 = handed off.
_task_answer_ping_unit_ok() {
  _gate_is_root || return 1
  command -v systemd-run >/dev/null 2>&1 || return 1
  [[ -d /run/systemd/system ]] || return 1
  return 0
}
_task_answer_ping_detached() {
  local self
  if _task_answer_ping_unit_ok && self=$(five_self_bundle 2>/dev/null) && [[ -n "$self" ]]; then
    systemd-run --quiet --collect --setenv=_5DIVE_SYSTEM_NOTICE=1 \
      "$self" agent send "$@" >/dev/null 2>&1 && return 0
  fi
  ( {
      exec 0</dev/null >/dev/null 2>&1
      _task_detach_inherited_fds
      _5DIVE_SYSTEM_NOTICE=1 cmd_send "$@"
    } & ) || return 1
  return 0
}

# cmd_task_escalate — DIVE-449: the /task_<id> Telegram "Escalate" button (and a
# plain CLI verb). Semantics A (Mark's call 2026-06-17): "flag for attention" —
# bump the task's priority up ONE tier (capped at urgent) AND ping both the
# owning agent ("get eyes on it / I'm stuck") and the paired human, so a stuck
# task can't sit unseen at its old priority. Does NOT file a human gate (that's
# `task need`) or reassign (that's `task assign`). The bump + escalated_at/by
# audit stamp persist; the two pings are best-effort and never fail the verb.
# DIVE-9565: `task escalate <id> --why=<text>` is the OTHER escalation — the
# seat telling the dispatcher that an Auto row picked onto the faster model is
# harder than it looked. It never bumps priority or pings anyone (that is the
# plain verb below); `--why=` is what selects it, and the plain verb refused
# `--why=` as an unknown flag before this, so no existing caller changes.
# Once per row, never down. The row goes back to todo, fresh, stamped strong:
# the seat is mid-turn when it runs this, so a direct wake would only be
# deferred; the next tick takes it (fresh = a /clear, then `/model <strong>`).
_task_model_escalate() {
  local id="$1" ident="$2" why="$3"
  [[ -n "${why// /}" ]] || fail "$E_USAGE" "usage: 5dive task escalate <id|TASK-N> --why=<what made it harder than it looked>"
  local status; status=$(db "SELECT status FROM tasks WHERE id=${id};")
  [[ "$status" == "done" || "$status" == "cancelled" ]] && \
    fail "$E_CONFLICT" "$ident is $status — nothing to escalate."
  local prev; prev=$(db "SELECT COALESCE(model_escalated_at,'') FROM tasks WHERE id=${id};")
  [[ -z "$prev" ]] || fail "$E_CONFLICT" "$ident was already moved to the stronger model once (at $prev). It escalates once; finish it, or gate it with 5dive task need."
  local assignee strong="default"
  assignee=$(db "SELECT COALESCE(assignee,'') FROM tasks WHERE id=${id};")
  [[ -n "$assignee" ]] && declare -F _hb_model_strong >/dev/null 2>&1 && strong=$(_hb_model_strong "$assignee")
  local n
  n=$(db "UPDATE tasks SET model_pick=$(sqlq "$strong"), model_why=$(sqlq "escalated: ${why}"),
             model_escalated_at=datetime('now'), fresh=1,
             started_at=CASE WHEN status='in_progress' THEN NULL ELSE started_at END,
             status=CASE WHEN status='in_progress' THEN 'todo' ELSE status END,
             updated_at=datetime('now')
           WHERE id=${id} AND model_escalated_at IS NULL;
          SELECT changes();")
  [[ "$n" == "1" ]] || fail "$E_CONFLICT" "$ident was escalated by someone else a moment ago."
  ledger_emit "task.model_escalated" ident="$ident" task_id="$id" actor="$(task_actor "")" \
    authority="task escalate --why" detail="model -> ${strong}; why=${why}" >/dev/null 2>&1 || true
  ok "$ident moves to $(_task_model_label "$strong") — the heartbeat re-runs it fresh on its next pass. End your turn now; escalated is terminal for you." \
     '{ident:$i, model_pick:$m, model_why:$w, escalated:true}' \
     --arg i "$ident" --arg m "$strong" --arg w "escalated: ${why}"
}

cmd_task_escalate() {
  tasks_db_init
  local from="" model_why="" model_why_set=0 ask=""
  local -a positional=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --from=*) from="${1#*=}" ;;
      --why=*)  model_why="${1#*=}"; model_why_set=1 ;;   # DIVE-9565: the model escalation
      --ask=*)  ask="${1#*=}" ;;                          # DIVE-11016: the decision, for the owner
      --)       shift; positional+=("$@"); break ;;
      -*)       fail "$E_USAGE" "unknown flag: $1" ;;
      *)        positional+=("$1") ;;
    esac
    shift
  done
  [[ ${#positional[@]} -gt 0 ]] || fail "$E_USAGE" "usage: 5dive task escalate <id|TASK-N>"
  resolve_task_id "${positional[0]}"; local id="$RESOLVED_TASK_ID" ident="$RESOLVED_TASK_IDENT"
  if (( model_why_set )); then _task_model_escalate "$id" "$ident" "$model_why"; return $?; fi

  # Don't escalate a finished task — there's nothing to get eyes on.
  local status; status=$(db "SELECT status FROM tasks WHERE id=${id};")
  [[ "$status" == "done" || "$status" == "cancelled" ]] && \
    fail "$E_CONFLICT" "$ident is $status — nothing to escalate."

  local old_pri title assignee created_by
  old_pri=$(db "SELECT COALESCE(priority,'medium') FROM tasks WHERE id=${id};")
  title=$(db "SELECT title FROM tasks WHERE id=${id};")
  # Who to get eyes on it: the assignee, else the creator.
  local owner; owner=$(db "SELECT COALESCE(NULLIF(assignee,''), NULLIF(created_by,''), '') FROM tasks WHERE id=${id};")

  # Bump up one tier, capped at urgent. low/medium -> high keeps the common
  # "this is stuck" tap meaningful; a second tap on a high task reaches urgent.
  local new_pri
  case "$old_pri" in
    low|medium) new_pri="high" ;;
    high)       new_pri="urgent" ;;
    urgent)     new_pri="urgent" ;;
    *)          new_pri="high" ;;
  esac

  local actor; actor=$(task_actor "$from")
  db "UPDATE tasks SET priority=$(sqlq "$new_pri"), escalated_at=datetime('now'), escalated_by=$(sqlq "$actor") WHERE id=${id};"

  local pri_note="$old_pri → $new_pri"
  [[ "$old_pri" == "$new_pri" ]] && pri_note="$new_pri (already top tier)"

  # Ping the owning agent over the existing agent-send path — but never ping the
  # actor about its own task (an agent escalating its own work already knows).
  local pinged=0
  if [[ -n "$owner" && "$owner" != "$actor" ]]; then
    local pingmsg="🔺 ${ident} escalated by ${actor} — flagged as needing attention (priority ${pri_note}). Get eyes on it; run \`5dive task show ${ident}\`."
    if valid_sender_label "$actor"; then
      ( _5DIVE_SYSTEM_NOTICE=1 cmd_send "$owner" --from="$actor" --message="$pingmsg" ) >/dev/null 2>&1 && pinged=1 || true
    else
      ( _5DIVE_SYSTEM_NOTICE=1 cmd_send "$owner" --message="$pingmsg" ) >/dev/null 2>&1 && pinged=1 || true
    fi
  fi

  # Ping the paired human so an escalation surfaces on their phone (best-effort,
  # mirrors task_need_notify's owner-channel resolution + send path).
  local notified_human=0
  if [[ -n "$ask" ]]; then
    # DIVE-11016 (a customer's video team, 12-19): a stalled step reached its owner
    # as nothing at all. The heartbeat that gives up on it runs as root, which has
    # no channel of its own, so _task_owner_channel came back empty and the notice
    # below was never sent. A caller that names the decision (--ask) is routed from
    # the row's own agent: its channel, else the nearest one up its org chart (in a
    # team that is the lead, who holds the team's one bot). The text is the
    # decision, in plain words, not "needs attention" and a priority band.
    if _task_owner_channel || _task_agent_channel "$owner" || _task_chain_channel "$owner"; then
      _task_send_owner "⏳ ${title}"$'\n\n'"${ask}" ""
      [[ "${TASK_SEND_DELIVERED:-0}" == "1" ]] && notified_human=1
    fi
  elif _task_owner_channel; then
    local htext="🔺 [${ident}] escalated by ${actor} — needs attention"$'\n\n'"${title}"$'\n\n'"priority ${pri_note}"
    _task_send_owner "$htext" "" && notified_human=1 || true
  fi

  local note=""
  [[ $pinged -eq 1 ]] && note=" + pinged $owner"
  ok "$ident escalated — priority ${pri_note}${note}" \
     '{id:($i|tonumber), priority:$np, was:$op, owner:(($o|select(length>0)) // null), pinged:($p=="1"), human_notified:($h=="1")}' \
     --arg i "$id" --arg np "$new_pri" --arg op "$old_pri" --arg o "$owner" --arg p "$pinged" --arg h "$notified_human"
}

# DIVE-12235: a follow-up on a FINISHED row opens a new row, and that row used to
# hold only the new text and the old result, so whoever built or checked it never
# saw what the first job had asked for. `_task_followup_in_force <id> <ident>`
# prints the earlier job's brief, done-when and follow-ups (newest first) between
# two marker lines, or nothing when that row held none. Bounded: each part is cut
# at a fixed size, and a cut always says where the rest is. Left out: computed
# grade tables, and the result a follow-up row quotes, since neither is an ask.
# The grading packet reads the block back by its marker lines (devteam plugin,
# _task_grade_followups), so the two lines are a contract. A block can hold an older
# block, and a cut can take the older one's End line with it, so a block ends at the
# End line that names the row its first line named, never at the next one.
_task_followup_in_force() {  # <id> <ident>
  local LC_ALL=C.UTF-8 id="$1" ident="$2" body ac brief="" notes="" i b used=0 left=0
  local more="[... cut. The rest: 5dive task show ${ident}]"
  local -a part=()
  body=$(db "SELECT COALESCE(body,'') FROM tasks WHERE id=${id};")
  ac=$(db "SELECT COALESCE(acceptance_criteria,'') FROM tasks WHERE id=${id};")
  [[ "$ac" == "Deliverable meets the intent of: "* ]] && ac=""   # the default names no requirement
  # part[0] is the brief, every later part one dated follow-up, oldest first.
  mapfile -d $'\x1e' -t part < <(printf '%s\n' "$body" | awk '
    /^## COMPUTED GRADE \(DIVE-4825\)/ { table=1; fence=0; next }
    table { if (/^```/ && ++fence == 2) table=0; next }
    !carried && /^--- Still in force from / { carried=$6; sub(/,$/, "", carried); quoted=0 }
    carried { print; if (/^--- End of what is still in force from / && $10 == carried) carried=""; next }
    /^Follows [A-Za-z0-9_]+-[0-9]+: / { child=1 }
    child && /^Its result: / { quoted=1 }
    /^--- Follow-up from .*, 20[0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]Z:$/ { quoted=0; printf "\036" }
    !quoted { print }')
  _task_followup_trim() { local t="$1"; t="${t#"${t%%[![:space:]]*}"}"; printf '%s' "${t%"${t##*[![:space:]]}"}"; }
  brief=$(_task_followup_trim "${part[0]:-}")
  (( ${#brief} > 4000 )) && brief="${brief:0:4000}"$'\n'"$more"
  (( ${#ac} > 2000 )) && ac="${ac:0:2000}"$'\n'"$more"
  for (( i=${#part[@]}-1; i>0; i-- )); do
    b=$(_task_followup_trim "${part[i]}")
    (( ${#b} > 2100 )) && b="${b:0:2100}"$'\n'"$more"
    if (( used + ${#b} > 6000 )); then left=$i; break; fi
    used=$(( used + ${#b} )); notes+="${notes:+$'\n\n'}$b"
  done
  (( left )) && notes+=$'\n\n'"[${left} older follow-up(s) not shown: 5dive task show ${ident}]"
  [[ -n "$brief$ac$notes" ]] || return 0
  printf '%s\n' "--- Still in force from ${ident}, except where the follow-up above replaces it ---"
  [[ -z "$brief" ]] || printf 'Brief:\n%s\n' "$brief"
  [[ -z "$ac" ]] || printf 'Done when:\n%s\n' "$ac"
  [[ -z "$notes" ]] || printf 'Follow-ups on it, newest first (the newest wins):\n%s\n' "$notes"
  printf '%s' "--- End of what is still in force from ${ident} ---"
}

# DIVE-5507 (lodar 2026-10-04, on the Mini App task view: "send follow up or link
# to chat with the task id"): the owner steers a running task from where he reads
# it. One verb, because the exec tunnel carries `task` free text and refuses
# `agent send`: the follow-up is appended to the body FIRST (so it survives a
# fresh-context wake even when the message cannot land), then sent to the assignee
# naming the row, with --wake, and with the owner's chat as the reply target when
# the seat's pairing names exactly one, so the agent answers in its own chat.
# The send is outside the a2a round cap (_5DIVE_A2A_NOTIFY): the owner talking to
# his seat is not two agents trading rounds, and a short "ok go" must not be
# refused as an acknowledgement. A failed send still exits 0 with delivered:false
# and the reason — the note is on the row, which is the record that counts.
cmd_task_followup() {
  tasks_db_init
  local from="" text="" text_set=0 assistant=0 label=""
  local -a positional=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --text=*) text="${1#--text=}"; text_set=1 ;;
      --from=*) from="${1#*=}" ;;
      --assistant=*) assistant=1; label="${1#*=}" ;;
      --)       shift; positional+=("$@"); break ;;
      -*)       fail "$E_USAGE" "unknown flag: $1" ;;
      *)        positional+=("$1") ;;
    esac
    shift
  done
  [[ ${#positional[@]} -gt 0 ]] || fail "$E_USAGE" "usage: 5dive task followup <id|TASK-N> --text=\"<message>\" [--from=<who>] [--assistant=<name>]"
  # DIVE-11714: the owner's own AI assistant (ChatGPT, …) writes here too, through
  # the connector. A seat took its note for the owner's words and answered him in
  # chat about a thing he never said. `connector` alone is an API older than the flag.
  local who="the owner" answer_line="answer the owner in your Telegram chat."
  [[ "$from" == "connector" ]] && assistant=1
  if (( assistant )); then
    from="connector"; who=$(_task_assistant_who "$label")
    answer_line="answer on the task, not in your owner's chat."
  fi
  (( text_set )) || [[ ${#positional[@]} -lt 2 ]] || text="${positional[*]:1}"
  # Trim; a blank follow-up is a mis-tap, not a message.
  text="${text#"${text%%[![:space:]]*}"}"; text="${text%"${text##*[![:space:]]}"}"
  [[ -n "$text" ]] || fail "$E_USAGE" "follow-up text is empty: 5dive task followup <id> --text=\"<message>\""
  (( ${#text} <= 2000 )) || fail "$E_VALIDATION" "follow-up is ${#text} characters; keep it under 2000 (put a long brief in the body: task set-body --append)"
  resolve_task_id "${positional[0]}"; local id="$RESOLVED_TASK_ID" ident="$RESOLVED_TASK_IDENT"

  local status assignee title
  status=$(db "SELECT status FROM tasks WHERE id=${id};")
  assignee=$(db "SELECT COALESCE(assignee,'') FROM tasks WHERE id=${id};")
  [[ -n "$assignee" ]] \
    || fail "$E_VALIDATION" "$ident has no assignee, so nobody would get the follow-up — assign it first: 5dive task assign $ident <agent>"
  # A human or principal assignee has no session to type into; refuse before the
  # body is touched rather than record a follow-up nobody can receive.
  jq -e --arg n "$assignee" '.agents[$n] != null' <<<"$(registry_read 2>/dev/null || echo '{}')" >/dev/null 2>&1 \
    || fail "$E_VALIDATION" "$ident is assigned to '$assignee', which is not an agent on this box — a follow-up goes to an agent's chat"
  title=$(db "SELECT title FROM tasks WHERE id=${id};")

  local actor; actor=$(task_actor "$from")
  # DIVE-6157: a follow-up on a FINISHED row files a new child row instead of
  # refusing (lodar 2026-10-13: "even finished tasks should have a follow-up
  # option"). It never reopens the row: done is terminal, and a reopen would
  # scramble its verifier, landing and result history. The child is an ordinary
  # `task add` — same assignee, the owner's text as its brief, the finished row
  # and its result cited — so every filing guard still applies to it.
  local child="" child_id="" ctitle=""
  if [[ "$status" == "done" || "$status" == "cancelled" ]]; then
    local oneline="${text//[$'\n\r\t']/ }" cbody presult prio out rc
    ctitle="Follow-up: ${oneline:0:60}"
    (( ${#oneline} > 60 )) && ctitle+="…"
    presult=$(db "SELECT COALESCE(result,'') FROM tasks WHERE id=${id};")
    prio=$(db "SELECT COALESCE(priority,'medium') FROM tasks WHERE id=${id};")
    cbody="${text}"
    local -a by=(${from:+--from="$from"})
    if (( assistant )); then
      cbody="--- Follow-up from ${who}:"$'\n'"${text}"
      by=(--assistant="$label")
    fi
    cbody+=$'\n\n'"Follows ${ident}: ${title}"
    local inforce; inforce=$(_task_followup_in_force "$id" "$ident")
    [[ -n "$inforce" ]] && cbody+=$'\n\n'"${inforce}"$'\n'
    [[ -n "$presult" ]] && cbody+=$'\n'"Its result: ${presult}"
    out=$( ( JSON_MODE=1 cmd_task_add --parent="$ident" --assignee="$assignee" --priority="$prio" \
             "${by[@]}" --body="$cbody" -- "$ctitle" ) 2>/dev/null ); rc=$?
    child=$(jq -r '.data.ident // empty' <<<"$out" 2>/dev/null | tail -n1)
    child_id=$(jq -r '.data.id // empty' <<<"$out" 2>/dev/null | tail -n1)
    if (( rc != 0 )) || [[ -z "$child" ]]; then
      local why; why=$(jq -r '.error.message // empty' <<<"$out" 2>/dev/null | tail -n1)
      fail "$E_VALIDATION" "$ident is $status, and its follow-up could not be filed as a new task: ${why:-task add failed}"
    fi
    _task_store_audit_log "task followup" "ok" 0 -- "task=$ident" "child=$child" "actor=$actor" "to=$assignee" 2>/dev/null || true
  else
    local stamp; stamp=$(date -u '+%Y-%m-%d %H:%MZ')
    local body newbody
    body=$(db "SELECT COALESCE(body,'') FROM tasks WHERE id=${id};")
    local note="--- Follow-up from ${who}, ${stamp}:"$'\n'"${text}"
    if [[ -n "$body" ]]; then newbody="${body}"$'\n\n'"${note}"; else newbody="$note"; fi
    _task_body_size_guard "$newbody" "$ident" "task followup"
    db "UPDATE tasks SET body=$(sqlq "$newbody") WHERE id=${id};"
    _task_store_audit_log "task followup" "ok" 0 -- "task=$ident" "actor=$actor" "to=$assignee" 2>/dev/null || true
  fi

  # The owner's chat on this seat's bot, when the pairing names exactly one.
  local chat=""
  if (( ! assistant )) && declare -F _owner_ask_route >/dev/null 2>&1 && _owner_ask_route "$assignee" >/dev/null 2>&1; then
    [[ -n "$OA_OWNER_TG" && "$OA_OWNER_TG" != *$'\n'* ]] && chat="$OA_OWNER_TG"
  fi
  local msg="📝 Follow-up on ${ident} \"${title}\" from ${who}: ${text}"$'\n\n'"It is recorded on the task (5dive task show ${ident}). Act on it and ${answer_line}"
  local work="Work it there and ${answer_line}"
  (( assistant )) && work="Act on it and ${answer_line}"
  [[ -n "$child" ]] && msg="📝 Follow-up on ${ident} \"${title}\" (${status}) from ${who}: ${text}"$'\n\n'"It is filed as a new task, ${child} (5dive task show ${child}). ${work}"
  local -a send=(--wake --message="$msg")
  valid_sender_label "$actor" && send+=(--from="$actor")
  [[ -n "$chat" ]] && send+=(--reply-to-chat="$chat")
  local delivered=0 why=""
  if why=$( ( _5DIVE_SYSTEM_NOTICE=1 _5DIVE_A2A_NOTIFY=1 cmd_send "$assignee" "${send[@]}" ) 2>&1 >/dev/null ); then
    delivered=1; why=""
  else
    why=$(printf '%s' "$why" | tr '\n' ' ' | sed 's/[[:space:]]*$//' | cut -c1-300)
    [[ -n "$why" ]] || why="the send failed"
  fi

  if [[ -n "$child" ]]; then
    (( delivered )) || warn "$child filed, but $assignee did not get the message: $why"
    ok "$ident is $status — follow-up filed as $child for $assignee" \
       '{ident:$i, child:$k, child_id:($ki|tonumber? // null), child_title:$kt, assignee:$a, recorded:true, delivered:($d=="1"), why:(($w|select(length>0)) // null), reply_to_chat:(($c|select(length>0)) // null)}' \
       --arg i "$ident" --arg k "$child" --arg ki "$child_id" --arg kt "$ctitle" --arg a "$assignee" --arg d "$delivered" --arg w "$why" --arg c "$chat"
  elif (( delivered )); then
    ok "$ident follow-up recorded and sent to $assignee" \
       '{ident:$i, assignee:$a, recorded:true, delivered:true, reply_to_chat:(($c|select(length>0)) // null)}' \
       --arg i "$ident" --arg a "$assignee" --arg c "$chat"
  else
    warn "$ident follow-up recorded, but $assignee did not get the message: $why"
    ok "$ident follow-up recorded; $assignee will read it on the task" \
       '{ident:$i, assignee:$a, recorded:true, delivered:false, why:$w}' \
       --arg i "$ident" --arg a "$assignee" --arg w "$why"
  fi
}

cmd_task_rm() {
  tasks_db_init
  [[ $# -gt 0 ]] || fail "$E_USAGE" "usage: 5dive task rm <id|TASK-N>"
  resolve_task_id "$1"; local id="$RESOLVED_TASK_ID" ident="$RESOLVED_TASK_IDENT"
  db "DELETE FROM tasks WHERE id=${id};"
  ok "$ident deleted" '{id:($i|tonumber), deleted:true}' --arg i "$id"
}
