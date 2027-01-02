# -------- 5dive task — inbox --------
#
# Split out of src/cmd_task.sh (DIVE-3278): the human inbox + gate-proof history: coordinator, inbox, inbox send, gate
# proof, clear-recs.
#
# Concatenated into the single-file bundle by build.sh, and sourced by
# src/cmd_task.sh when the split tree is used (tests source src/cmd_task.sh).
# Function definitions only — never execute this file directly.
# DIVE-1568: expose the resolved org coordinator as a thin read-only verb so
# surfaces that must act on exactly ONE agent (the DIVE-1503 pinned needs-you
# banner) can gate themselves instead of every paired agent pinning the same
# reminder into the founder's DM. Pure wrapper over _task_resolve_coordinator
# (DIVE-333): the sole role='coordinator', else the lone org root, else empty
# (ambiguous multi-root / no org) — callers MUST treat empty as "nobody pins".
cmd_task_coordinator() {
  tasks_db_init
  [[ $# -eq 0 ]] || fail "$E_USAGE" "coordinator takes no positional args"
  local who; who=$(_task_resolve_coordinator)
  if (( JSON_MODE )); then
    ok "" '{coordinator: $c}' --arg c "$who"
  else
    [[ -n "$who" ]] && echo "$who" || echo "(no coordinator resolved)"
  fi
}

# --- DIVE-3267: the human-gate predicate, in ONE place, for TWO call sites ------
#
# `cmd_task_inbox` owns the answer to "is this gate waiting on a HUMAN?". It is the
# only place that predicate is evaluated, and these two functions exist so that
# staying true stays cheap: `task ls --json` needs the SAME answer (to partition its
# "Needs you" section) and must not restate the rule to get it.
#
# THIS IS THE FIX FOR THE BUG THAT KEEPS RECURRING, SO READ THE SHAPE BEFORE
# EDITING. DIVE-3224: the telegram plugin's /inbox filtered on `need_type` alone —
# "has an unanswered gate", not "needs a human" — and showed the founder 12 gates of
# which 3 were his, each with a tap-to-apply button on a question routed to an agent
# seat. DIVE-3267: the SAME wrong predicate was live one command over, in /task's
# "Needs you" section, in all SIX plugin forks, with a comment above it asserting the
# premise as justification. Both copies existed because this predicate was reachable
# only by re-deriving it.
#
# So the contract is: **export the VERDICT, never the INPUTS.** `needs_human` on
# `task ls --json` is the RESULT of the one evaluation below. Exporting
# `routed_reviewer` / `needs_capability` so a consumer can rebuild the rule is the
# forbidden move — that is the second copy, and it drifts: the access clause
# (DIVE-3228) landed the morning after DIVE-3224 was written, so a plugin-side copy
# authored the day before was already wrong by the time it shipped.
#
# And the way to get THIS wrong is to paste the string into the `ls` query instead of
# calling this. Then there are two copies inside the fix for two copies. Both call
# sites go through here; `tests/task_needs_human_parity_unit.sh` asserts the two views
# return the identical ident set, and asserts at source level that the disjunction
# appears exactly once in this file.
_task_gate_open_pred() {
  printf '%s' "need_type IS NOT NULL AND need_answered_at IS NULL AND status NOT IN ('done','cancelled')"
}
_task_human_gate_pred() {
  printf '%s' "( COALESCE(routed_reviewer,'') = ''
          OR CAST(COALESCE(NULLIF(tier,''),'2') AS INTEGER) >= 2
          OR COALESCE(needs_capability,'') != '' )
    AND NOT ( COALESCE(need_type,'') = 'access'
              AND COALESCE(routed_reviewer,'') != ''
              AND COALESCE(floor_provenance,'') = 'axis=type-default'
              AND COALESCE(needs_capability,'') = '' )"
}

# DIVE-12320: the name of the ask a row holds right now, for a screen to send back
# with its answer (`task answer --ask-id=`): a re-filed ask has another one. Its
# presence also tells that screen this CLI takes the flag. NULL with no open gate.
_task_ask_id_sql() {
  printf '%s' "CASE WHEN $(_task_gate_open_pred) THEN need_asked_at END"
}

# ── DIVE-3785 — the SAME verdict, rendered where people actually look ────────
#
# The two predicates above answer "is a gate live, and is a human the one holding
# it". Until this row they were reachable only from `task inbox` and the two
# --json projections — i.e. from everywhere EXCEPT the two surfaces a person
# reads. That cost a wrong answer to the founder: `task show` prints the gate
# block at the TAIL, several lines below its `human gate:` header, so a grep
# window that was one line too short read every pending gate as ABSENT and main
# reported "zero pending human gates" when there were ten (2026-08-28 04:30Z).
# A too-short window and a genuine absence produce byte-identical output.
#
# It also fails in the OPPOSITE direction, and that one is not a grep bug at all:
# **park archives the gate and CLEARS the live columns**, so a gate ANSWERED and
# then parked leaves `task show` printing no gate block whatsoever — the signed
# human tap survives only in `gate_history`, and the row renders exactly like one
# that was never gated. Measured on this host 2026-08-28: 8 open rows are in that
# state, DIVE-3447 among them (a human approved it 2026-08-16 and the row has
# read gateless ever since). main re-parked DIVE-3594 for 7 days off that render,
# 5 minutes after its approval landed.
#
# So these renderers carry BOTH directions — pending AND answered — because a
# header that only proves a gate EXISTS reproduces the second miss. They are
# built from the two predicates above by CALL, never by paste (the contract that
# block states), so `ls`, `show` and `inbox` cannot disagree about which rows are
# gated. The archive fallback below is deliberately the LAST retired gate rather
# than the last ANSWERED one: claiming an answer that a later withdrawal
# superseded would be the same false-confidence failure pointing the other way.
# But "not the current answer" is not "no answer ever" either — so when the last
# retirement is unanswered and an EARLIER one was signed, the header says so and
# names `gate-history`. Silently dropping the earlier tap is the very loss this
# renderer exists to stop, and it does not stop being a loss because a newer,
# withdrawn gate happens to sit on top of it.

# The id of this row's most recently retired gate (NULL if it never had one).
# Correlated on `tasks.id`, so every call site must select FROM tasks.
_task_gate_archive_last_sql() {
  printf '%s' "(SELECT h.id FROM gate_history h WHERE h.task_id=tasks.id ORDER BY h.id DESC LIMIT 1)"
}

# A stored answer, safe to print: secrets never render, and a paragraph-length
# answer (DIVE-2571's is 600+ chars) is clipped so it cannot swallow the line it
# is a field of. $1 = need_type expr, $2 = need_answer expr.
_task_gate_answer_disp_sql() {
  printf '%s' "CASE WHEN ($1)='secret' THEN '(provided — loaded out-of-band)'
                    WHEN COALESCE($2,'')='' THEN '(answered, no text recorded)'
                    WHEN length($2) > 60 THEN substr($2,1,60)||'…'
                    ELSE $2 END"
}

# COMPACT cell for `task ls` — one column, always present. A row waiting on a
# person must not look like a row that is merely blocked, which is the only
# reason this column exists; `-` is a real value, not a blank.
_task_gate_cell_sql() {
  local open human last
  open=$(_task_gate_open_pred); human=$(_task_human_gate_pred)
  last=$(_task_gate_archive_last_sql)
  printf '%s' "CASE
      WHEN ${open} AND ( ${human} ) THEN 'HUMAN:'||need_type
      WHEN ${open} THEN COALESCE(NULLIF(routed_reviewer,''),'unrouted')||':'||need_type
      WHEN need_type IS NOT NULL AND need_answered_at IS NOT NULL THEN 'answered'
      WHEN (SELECT h.need_answered_at FROM gate_history h WHERE h.id=${last}) IS NOT NULL
           THEN 'answered:'||COALESCE((SELECT h.retired_by FROM gate_history h WHERE h.id=${last}),'retired')
      ELSE '-' END"
}

# VERBOSE cell for the `task show` HEADER, printed next to `status`. Same five
# states as the compact cell, spelled out, and it names the command that recovers
# an archived answer instead of leaving the reader to know `gate-history` exists.
_task_gate_header_sql() {
  local open human last live_ans arch_ans
  open=$(_task_gate_open_pred); human=$(_task_human_gate_pred)
  last=$(_task_gate_archive_last_sql)
  live_ans=$(_task_gate_answer_disp_sql "need_type" "need_answer")
  arch_ans=$(_task_gate_answer_disp_sql \
    "(SELECT h.need_type FROM gate_history h WHERE h.id=${last})" \
    "(SELECT h.need_answer FROM gate_history h WHERE h.id=${last})")
  printf '%s' "CASE
      WHEN ${open} AND ( ${human} ) THEN
        'PENDING — awaiting a HUMAN ('||need_type||
        CASE WHEN tier IS NOT NULL THEN ', tier '||tier ELSE '' END||
        CASE WHEN need_asked_at IS NOT NULL THEN ', asked '||need_asked_at ELSE '' END||
        ') — the ask is in the ''human gate:'' block below'
      WHEN ${open} THEN
        'PENDING — routed to '||COALESCE(NULLIF(routed_reviewer,''),'(unrouted)')||' ('||need_type||
        CASE WHEN need_asked_at IS NOT NULL THEN ', asked '||need_asked_at ELSE '' END||
        ') — the ask is in the ''human gate:'' block below'
      WHEN need_type IS NOT NULL AND need_answered_at IS NOT NULL THEN
        'ANSWERED '||${live_ans}||' ('||COALESCE(need_answered_by,'unattributed')||', '||need_answered_at||')'
      WHEN (SELECT h.need_answered_at FROM gate_history h WHERE h.id=${last}) IS NOT NULL THEN
        'ANSWERED '||${arch_ans}||' ('||
        COALESCE((SELECT h.need_answered_by FROM gate_history h WHERE h.id=${last}),'unattributed')||', '||
        (SELECT h.need_answered_at FROM gate_history h WHERE h.id=${last})||
        ') — CARD RETIRED by '||COALESCE((SELECT h.retired_by FROM gate_history h WHERE h.id=${last}),'?')||' at '||
        COALESCE((SELECT h.retired_at FROM gate_history h WHERE h.id=${last}),'?')||
        '; the live row carries no gate. Full record: 5dive task gate-history '||ident
      WHEN ${last} IS NOT NULL THEN
        'none live — last gate retired UNANSWERED by '||
        COALESCE((SELECT h.retired_by FROM gate_history h WHERE h.id=${last}),'?')||' at '||
        COALESCE((SELECT h.retired_at FROM gate_history h WHERE h.id=${last}),'?')||
        CASE WHEN (SELECT COUNT(*) FROM gate_history h WHERE h.task_id=tasks.id AND h.need_answered_at IS NOT NULL) > 0
             THEN ' — but '||(SELECT COUNT(*) FROM gate_history h WHERE h.task_id=tasks.id AND h.need_answered_at IS NOT NULL)||
                  ' EARLIER gate(s) on this row WERE answered: 5dive task gate-history '||ident
             ELSE '' END
      ELSE 'none' END"
}

# ── DIVE-3474 arm 2 — the ROUTED-GATE QUEUE ──────────────────────────────────
#
# The counterpart of the human `inbox`, and it exists because arm 2 stops the
# file-time a2a ping: a gate the reviewer is never pinged about has to be
# FINDABLE, or the change trades an interrupt for a lost decision. This is the
# surface a routed reviewer reads on its next natural wake.
#
# ONE PREDICATE, called — never pasted (the rule the human predicate above states
# and `tests/task_needs_human_parity_unit.sh` enforces). And it is the VERDICT
# surface: a consumer asks "what may I clear" and gets rows, rather than being
# handed `routed_reviewer` and left to rebuild the rule — the second copy that
# drifted the morning DIVE-3228 landed.
#
# The rows carry every field the decision needs — ask, options, recommend, filer,
# age, urgency and the exact answer command — for the same reason: a view that
# withholds one field makes its consumer go and re-derive the whole thing, and
# whatever it re-derives is the copy that goes stale.
_task_agent_gate_pred() { # <agent>
  printf '%s' "$(_task_gate_open_pred)
    AND COALESCE(routed_reviewer,'') = $(sqlq "${1:-}")
    AND CAST(COALESCE(NULLIF(tier,''),'2') AS INTEGER) < 2"
}

# ── DIVE-4424 — THE HOLD, RENDERED WHERE THE PERSON IS LOOKING ───────────────
#
# `task inbox`, the /inbox digest and the dashboard all answer "what needs YOU".
# A tier-2 gate inside its lead-review hold is not that yet: the lead has it, and
# the ping the human would normally get is deliberately not sent. Until this row
# all three listed it identically to a live one, so the phone showed a "needs
# you" for a gate nobody had rung about — see the block in src/task/notify.sh
# that owns the hold for the full argument and the rejected alternative (hiding).
#
# THE RULE IS NOT RESTATED HERE. It is bash — it reads a sealed constant, a kill
# switch, a clamped override and two urgency skips — and restating it in SQL is
# the two-copies problem the predicates at the top of this file exist to refuse.
# So SQL does the only thing it can do honestly: FILTER ON A SET OF IDENTS that
# bash has already decided. The SQL prefilter below is a deliberate SUPERSET
# (open, human-held, never pinged) whose only job is to bound how many idents the
# bash predicate is asked about; every row it lets through is still decided by
# the predicate, so widening or narrowing it cannot change a verdict.
#
# NOT MEMOISED ACROSS CALLS ON PURPOSE. The hold is a function of `now`; a cached
# verdict is a gate that reads as the lead's after it became the human's.

# Open human gates currently inside their lead-review hold, one per line:
#   <ident><US><lead><US><hh:mm><US><iso>
# $1 = the WHERE that already restricts to the human-held open gates.
_task_gate_lead_hold_rows() {
  local where="$1" cand line ident held
  cand=$(db "SELECT ident FROM tasks
              WHERE ${where}
                AND gate_pinged_at IS NULL
                AND CAST(COALESCE(NULLIF(tier,''),'2') AS INTEGER) >= 2;" 2>/dev/null || printf '')
  while IFS= read -r ident; do
    [[ -n "$ident" ]] || continue
    held=$(_task_gate_in_lead_hold "$ident") || held=""
    [[ -n "$held" ]] || continue
    printf '%s\x1f%s\n' "$ident" "$held"
  done <<<"$cand"
}

# The idents of $1's rows as a SQL IN-list ("'A','B'"), empty when there are none.
# Quoted through sqlq like every other literal that reaches a query here.
_task_gate_hold_inlist() {
  local rows="$1" line ident out=""
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    ident="${line%%$'\x1f'*}"
    out="${out}${out:+,}$(sqlq "$ident")"
  done <<<"$rows"
  printf '%s' "$out"
}

# The hold fields for one ident out of a `_task_gate_lead_hold_rows` block.
# $1 = rows, $2 = ident, $3 = which field (lead|hhmm|iso). Empty when not held.
_task_gate_hold_field() {
  local rows="$1" want="$2" field="$3" line id lead hm iso rest
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    id="${line%%$'\x1f'*}";   rest="${line#*$'\x1f'}"
    lead="${rest%%$'\x1f'*}"; rest="${rest#*$'\x1f'}"
    hm="${rest%%$'\x1f'*}";   iso="${rest#*$'\x1f'}"
    [[ "$id" == "$want" ]] || continue
    case "$field" in lead) printf '%s' "$lead" ;; hhmm) printf '%s' "$hm" ;; iso) printf '%s' "$iso" ;; esac
    return 0
  done <<<"$rows"
  return 0
}

cmd_task_queue() {
  tasks_db_init
  local who="" json=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --for=*) who="${1#*=}" ;;
      --json)  json=1; JSON_MODE=1 ;;
      -h|--help)
        printf 'usage: 5dive task queue [--for=<agent>] [--json]\n\n  Gates ROUTED TO YOU and still unanswered — filed without waking your\n  window (DIVE-3474). Answer one with: 5dive task answer <ident> --value="<choice>"\n'
        return 0 ;;
      -*) fail "$E_USAGE" "unknown flag: $1" ;;
      *)  fail "$E_USAGE" "unexpected arg: $1 (task queue takes no positional args)" ;;
    esac
    shift
  done
  if [[ -z "$who" ]]; then task_actor_claim ""; who="$ACTOR_BOARD"; fi
  local pred; pred=$(_task_agent_gate_pred "$who")
  # DIVE-4424: a tier-2 gate inside its lead-review hold IS queued to a lead —
  # that is the whole mechanism — but `_task_agent_gate_pred` stops at tier < 2,
  # so the seat the hold was handed to could not see it. It was told about the
  # review in no listing at all: the human's inbox showed it (wrongly, as theirs)
  # and the lead's showed nothing. Added as a DISJUNCT on an ident set rather
  # than by relaxing the tier clause — the tier bound is what keeps a hard gate
  # out of an agent queue once its ping has fired, and only the hold suspends it.
  local _hold_rows _hold_mine=""
  _hold_rows=$(_task_gate_lead_hold_rows "$(_task_gate_open_pred) AND ( $(_task_human_gate_pred) )")
  local _hl _hi
  while IFS= read -r _hl; do
    [[ -n "$_hl" ]] || continue
    _hi="${_hl%%$'\x1f'*}"
    [[ "$(_task_gate_hold_field "$_hl" "$_hi" lead)" == "$who" ]] || continue
    _hold_mine="${_hold_mine}${_hold_mine:+,}$(sqlq "$_hi")"
  done <<<"$_hold_rows"
  [[ -z "$_hold_mine" ]] || pred="( ${pred} ) OR ( $(_task_gate_open_pred) AND ident IN (${_hold_mine}) )"

  if (( json )); then
    local rows
    rows=$(db "SELECT ident||x'1f'||COALESCE(need_type,'')||x'1f'||COALESCE(tier,'')||x'1f'||COALESCE(gate_filed_by,created_by,'')||x'1f'||COALESCE(gate_urgent,0)||x'1f'||CAST((julianday('now')-julianday(COALESCE(need_asked_at,updated_at,created_at)))*24 AS INT)||x'1f'||COALESCE(need_options,'')||x'1f'||COALESCE(recommend,'')||x'1f'||replace(COALESCE(ask,''),x'0a',' ')
               FROM tasks WHERE ${pred} ORDER BY COALESCE(gate_urgent,0) DESC, COALESCE(need_asked_at,updated_at,created_at);" 2>/dev/null || printf '')
    local out="[]" line
    while IFS= read -r line; do
      [[ -n "$line" ]] || continue
      local id ty ti fb ur ag op rc ak rest
      id="${line%%$'\x1f'*}"; rest="${line#*$'\x1f'}"
      ty="${rest%%$'\x1f'*}"; rest="${rest#*$'\x1f'}"
      ti="${rest%%$'\x1f'*}"; rest="${rest#*$'\x1f'}"
      fb="${rest%%$'\x1f'*}"; rest="${rest#*$'\x1f'}"
      ur="${rest%%$'\x1f'*}"; rest="${rest#*$'\x1f'}"
      ag="${rest%%$'\x1f'*}"; rest="${rest#*$'\x1f'}"
      op="${rest%%$'\x1f'*}"; rest="${rest#*$'\x1f'}"
      rc="${rest%%$'\x1f'*}"; ak="${rest#*$'\x1f'}"
      out=$(jq -cn --argjson a "$out" --arg id "$id" --arg ty "$ty" --arg ti "$ti" --arg fb "$fb" \
        --arg ur "$ur" --arg ag "$ag" --arg op "$op" --arg rc "$rc" --arg ak "$ak" \
        '$a + [{ident:$id, need_type:$ty, tier:(($ti|select(length>0)|tonumber?) // null), filed_by:$fb,
                urgent:($ur=="1"), age_hours:(($ag|tonumber?) // 0),
                options:(($op|select(length>0)) // null), recommend:(($rc|select(length>0)) // null),
                ask:$ak, answer_cmd:("5dive task answer "+$id+" --value=<choice>")}]' 2>/dev/null) || out="$out"
    done <<<"$rows"
    printf '%s\n' "$(jq -cn --argjson q "$out" --arg w "$who" '{ok:true, data:{reviewer:$w, count:($q|length), gates:$q}}' 2>/dev/null)"
    return 0
  fi

  local n; n=$(db "SELECT COUNT(*) FROM tasks WHERE ${pred};" 2>/dev/null || printf '0')
  if [[ "${n:-0}" == "0" ]]; then
    printf '%s: no gates routed to you are waiting.\n' "$who"
    return 0
  fi
  printf '%s gate(s) routed to %s and unanswered — filed WITHOUT waking your window (DIVE-3474):\n\n' "$n" "$who"
  db "SELECT '  ['||ident||'] '||need_type||CASE WHEN COALESCE(gate_urgent,0)=1 THEN ' URGENT' ELSE '' END
             ||'  (from '||COALESCE(gate_filed_by,created_by,'?')||', '
             ||CAST((julianday('now')-julianday(COALESCE(need_asked_at,updated_at,created_at)))*24 AS INT)||'h ago)'||x'0a'
             ||'    ask:       '||replace(COALESCE(ask,''),x'0a',' ')||x'0a'
             ||CASE WHEN COALESCE(need_options,'')!='' THEN '    options:   '||need_options||x'0a' ELSE '' END
             ||CASE WHEN COALESCE(recommend,'')!='' THEN '    recommends: '||recommend||x'0a' ELSE '' END
             ||'    answer:    5dive task answer '||ident||' --value=\"<choice>\"'||x'0a'
        FROM tasks WHERE ${pred} ORDER BY COALESCE(gate_urgent,0) DESC, COALESCE(need_asked_at,updated_at,created_at);" 2>/dev/null || true
  return 0
}

# ── DIVE-7077 — ON A BOX WITH NO CHANNEL, THE OWNER'S SHELL IS THE CHANNEL ───
#
# A self-hosted box with no Telegram and no app link (the Dropshipping trial,
# DIVE-6902) had no way to tell its owner an agent was waiting: a tier-2 gate sat
# four hours and nothing said so, and when the owner did find it the refusal told
# them to tap a Telegram button they did not have. The path that works there was
# always the owner's own login shell — `_gate_human_principal` admits a non-agent
# uid in a logind session scope — but no message named it.
#
# These helpers are the one place that names it. The tier-2 floor does not move:
# they only change the WORDS a refusal uses and add a notice; who may clear a gate
# is still decided by the evidence checks in task answer.

# Does the owner have a surface other than this box's shell? A Telegram channel
# anywhere on the box, or the box linked to the app (it holds the box token, so
# the dashboard's "Needs you" card shows its gates). Absent or unreadable reads as
# "no surface", which only adds a shell hint, never removes a refusal.
_task_owner_has_surface() {
  _task_deployment_has_channels && return 0
  [[ -e "$(_sp_connectord_env)" ]]
}

# Agent-written text printed to the owner's terminal, with the control bytes (C0
# and DEL) dropped: an ask or option carrying ESC/BEL could retitle or clear it.
_gate_plain() { printf '%s' "$1" | LC_ALL=C tr -d '\000-\037\177'; }

# One shell word the owner can paste as root: as is when it holds only safe
# characters, else single-quoted, so no $(...), backtick or quote in it runs.
_gate_shell_word() { # <text>
  local v q="'\\''"; v=$(_gate_plain "$1")
  if [[ "$v" =~ ^[A-Za-z0-9_./:=@%+,-]+$ ]]; then printf '%s' "$v"
  else printf "'%s'" "${v//"'"/"$q"}"; fi
}

# The one command that answers <task id> from a login shell on this box. Every
# value comes from the row, which an agent wrote, so each one is a quoted word.
_gate_shell_answer_cmd() { # <task id>
  local row ident nt opts key conn rec
  row=$(db "SELECT ident||x'1f'||COALESCE(need_type,'')||x'1f'||COALESCE(need_options,'')||x'1f'||COALESCE(secret_key,'')||x'1f'||COALESCE(connector,'')||x'1f'||replace(COALESCE(recommend,''),x'0a',' ') FROM tasks WHERE id=$1;" 2>/dev/null) || row=""
  IFS=$'\x1f' read -r ident nt opts key conn rec <<<"$row"
  [[ -n "$ident" ]] || ident="$1"
  ident=$(_gate_shell_word "$ident")
  case "$nt" in
    # Asks for the value at a hidden prompt, saves it, and clears the gate.
    secret)  printf 'sudo 5dive secret write %s --connector=%s --task=%s' \
               "$(_gate_shell_word "${key:-<KEY>}")" "$(_gate_shell_word "${conn:-tools}")" "$ident" ;;
    approval|access) printf 'sudo 5dive task answer %s --value=approve --human  (or --value=deny)' "$ident" ;;
    # Not "done": on a manual gate that closes the whole row (DIVE-909), and the
    # agent waiting on it wants its row back, not closed.
    manual)  printf 'sudo 5dive task answer %s --value=handled --human' "$ident" ;;
    # The recommended choice, else the first option (split on '|', trimmed, as the
    # Telegram buttons split it), else a placeholder for a free-text answer.
    *)       local v="${rec:-${opts%%|*}}"
             v="${v#"${v%%[![:space:]]*}"}"; v="${v%"${v##*[![:space:]]}"}"
             v=$(_gate_plain "$v")
             printf 'sudo 5dive task answer %s --value=%s --human' "$ident" "$(_gate_shell_word "${v:-<your answer>}")" ;;
  esac
}

# The tail of every "a human must clear this" refusal: Telegram where the box has
# it, otherwise the command that works here.
#
# DIVE-9535: with Telegram, NAME THE CHAT. A box runs one bot per seat and the card
# lands in ONE of them (the delivering seat, gate_cards.via), so a bare "tap the
# button in Telegram" sent the owner to the chat they were already in, which had no
# button (box report 1652: the card was in ceo's chat, the owner was talking to
# felix). No live card yet (inside the lead-review hold, or the send failed) means
# no button anywhere, so it says the dashboard only.
_gate_human_reach_hint() { # <task id>
  if _task_deployment_has_channels; then
    local _rh_card _rh_via _rh_at _rh_when=""
    _rh_card=$(db "SELECT via||x'1f'||minted_at FROM gate_cards WHERE task_id=$1 AND state='live' ORDER BY id DESC LIMIT 1;" 2>/dev/null) || _rh_card=""
    IFS=$'\x1f' read -r _rh_via _rh_at <<<"$_rh_card"
    _rh_via=$(_gate_plain "$_rh_via")
    if [[ -z "$_rh_via" ]]; then
      printf 'no card has reached a chat yet, so answer it on the dashboard'
      return 0
    fi
    # minted_at is datetime('now'): UTC, "YYYY-MM-DD HH:MM:SS". The date is named
    # only when it is not today, so a stale card reads as stale.
    if [[ "$_rh_at" =~ ^([0-9]{4}-([0-9]{2}-[0-9]{2}))\ ([0-9]{2}:[0-9]{2}) ]]; then
      if [[ "${BASH_REMATCH[1]}" == "$(date -u +%F)" ]]; then _rh_when=" (sent ${BASH_REMATCH[3]} UTC)"
      else _rh_when=" (sent ${BASH_REMATCH[2]} ${BASH_REMATCH[3]} UTC)"; fi
    fi
    printf "tap the button on the card in %s's Telegram chat%s, or use the dashboard" "$_rh_via" "$_rh_when"
  elif [[ -e "$(_sp_connectord_env)" ]]; then
    printf 'answer it on the dashboard, or in a login shell on this box: %s' "$(_gate_shell_answer_cmd "$1")"
  else
    printf 'the box owner answers it in a login shell on this box: %s' "$(_gate_shell_answer_cmd "$1")"
  fi
}

# DIVE-7164: the owner's inbox on a box with no chat for them. `agent send owner`
# appends to it (_owner_note_send, src/cmd_owner_ask.sh); the owner reads it here.
_owner_inbox_file() { printf '%s/owner-inbox.jsonl' "${STATE_DIR:-/var/lib/5dive}"; }
_owner_inbox_seen() { printf '%s/owner-inbox.seen' "${STATE_DIR:-/var/lib/5dive}"; }

# _owner_inbox_print <new|all> — the owner's messages, newest last; `new` prints
# only what no earlier view showed and then marks it seen. Every byte is an
# agent's, so control bytes go before it reaches the owner's terminal.
_owner_inbox_print() {
  local mode="$1" f seen n=0 total from at text
  f=$(_owner_inbox_file)
  [[ -r "$f" && -s "$f" ]] || { [[ "$mode" == all ]] && echo "No messages from your agents."; return 0; }
  total=$(wc -l < "$f")
  # DIVE-7236: no .seen file before the first view; under set -e a bare
  # failing $(cat) killed --messages and --login on the first message.
  seen=$(cat "$(_owner_inbox_seen)" 2>/dev/null) || seen=0
  [[ "$seen" =~ ^[0-9]+$ ]] || seen=0
  (( seen > total )) && seen=0
  local start=1
  if [[ "$mode" == new ]]; then
    (( total > seen )) || return 0
    start=$((seen + 1))
    (( total - seen == 1 )) && echo "5dive: 1 new message from your agents." \
      || echo "5dive: $((total - seen)) new messages from your agents."
  else
    (( total > 20 )) && start=$((total - 19))
  fi
  while IFS=$'\x1f' read -r at from text; do
    [[ -n "$from" ]] || continue
    n=$((n + 1))
    (( n > 10 )) && [[ "$mode" == new ]] && continue
    text=$(_gate_plain "$text"); from=$(_gate_plain "$from")
    [[ "$mode" == new ]] && (( ${#text} > 300 )) && text="${text:0:297}..."
    printf '\n  %s (%s):\n  %s\n' "$from" "$(_gate_plain "$at")" "$text"
  done < <(tail -n +"$start" -- "$f" | jq -r '[.at // "", .from // "", ((.text // "") | gsub("[\\n\\r\\t]"; " "))] | join("\u001f")' 2>/dev/null)
  if [[ "$mode" == new ]]; then
    (( n > 10 )) && printf '\n  +%s more: 5dive task inbox --messages\n' "$((n - 10))"
    printf '\n  Answer one: sudo 5dive agent send <name> --from=owner "<text>"\n'
    [[ -w "${f%/*}" ]] && printf '%s\n' "$total" > "$(_owner_inbox_seen)" 2>/dev/null
  fi
  echo
}

# `task inbox --login`: what root's next login shell prints. Silent when the owner
# has another surface or nothing waits, so it costs a glance only when it matters.
_task_inbox_login() { # <where> <order>
  # DIVE-7164: what an agent sent the owner with `agent send owner` on a box with
  # no chat for them, shown once.
  _owner_inbox_print new
  _task_owner_has_surface && return 0
  local n; n=$(db "SELECT COUNT(*) FROM tasks WHERE $1;" 2>/dev/null) || return 0
  [[ "$n" =~ ^[0-9]+$ ]] && (( n > 0 )) || return 0
  if (( n == 1 )); then echo "5dive: 1 ask is waiting for you."
  else echo "5dive: ${n} asks are waiting for you."; fi
  local id ident ask
  while IFS=$'\x1f' read -r id ident ask; do
    [[ -n "$id" ]] || continue
    ask=$(_gate_plain "$ask"); ident=$(_gate_plain "$ident")
    (( ${#ask} > 100 )) && ask="${ask:0:97}..."
    printf '\n  %s  %s\n  answer: %s\n' "$ident" "$ask" "$(_gate_shell_answer_cmd "$id")"
  done < <(db "SELECT id||x'1f'||ident||x'1f'||replace(replace(COALESCE(ask,''),x'0a',' '),x'1f',' ') FROM tasks WHERE $1 $2 LIMIT 5;" 2>/dev/null)
  (( n > 5 )) && printf '\n  +%s more: 5dive task inbox\n' "$((n - 5))"
  echo
}

cmd_task_inbox() {
  tasks_db_init
  local send=0 channel_proof="" only="" login=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --send)            send=1 ;;
      # DIVE-4949: re-send ONE gate's alert. The telegram /task_<id> card calls
      # this for a tier-2 gate so its CLI-minted, nonce-buttoned message lands
      # right under the card. It only NARROWS the human predicate below — a row
      # that is not a live human gate sends nothing — so it cannot widen what
      # --send reaches, and the buttons keep their one provenance (this verb).
      --only=*)          only="${1#*=}" ;;
      # DIVE-3785 (absorbing cancelled OSS-36): `inbox` has been fleet-wide by
      # DEFAULT since DIVE-3224 — run from any seat it returns every unanswered
      # gate in the fleet, with an `owner` column, not the caller's own. So the
      # flag OSS-36 specified was never built, and anyone reaching for it from
      # that row, from older docs or from habit got `unknown flag: --fleet` — a
      # hard error where the view they asked for was already the one in front of
      # them. Accepted as an explicit no-op rather than silently: the listing it
      # produces IS the fleet listing.
      --fleet)           : ;;
      # DIVE-7077: the login-shell notice (/etc/profile.d/5dive-asks.sh).
      --login)           login=1 ;;
      # DIVE-7164: the owner's messages from their agents (the last 20).
      --messages)        _owner_inbox_print all; return 0 ;;
      --channel-proof=*) _gate_channel_proof_parse "${1#*=}"; channel_proof="$TASK_CP_CHAT" ;;
      -*) fail "$E_USAGE" "unknown flag: $1" ;;
      *)  fail "$E_USAGE" "unexpected arg: $1 (inbox takes no positional args)" ;;
    esac
    shift
  done
  # A pending gate, decoupled from the overloaded `status` (a task can be both
  # human-gated and blocked-by another task): need set, not yet answered. We
  # still exclude TERMINAL statuses (done/cancelled) — a closed task waits on
  # no one, so a lingering unanswered gate must not leak into the human inbox.
  local open_where; open_where=$(_task_gate_open_pred)
  # DIVE-3117 part 2: this view is "what is waiting on a HUMAN", and until now it
  # listed every open gate. A gate with `routed_reviewer` set is waiting on an
  # AGENT seat — the org lead, or a designated reviewer — and `task answer`'s
  # designated-reviewer exception is what clears it. Listing it here put a question
  # already addressed to someone else on lodar's plate, and it is exactly why the
  # ROUTING fix (part 1) took not one gate off that plate: routing decides which
  # agent is NAMED on a gate, this clause decides who is SHOWN it. Two independent
  # defects, one symptom.
  #
  # THREE ESCAPES, each a class a human genuinely still owns:
  #   * routed_reviewer empty — nothing was routed. The human's gate by default,
  #     and also where an UNROUTABLE gate lands (no lead resolves, `--needs` a
  #     human capability, a tier-2 filing that never routes at all).
  #   * tier >= 2 — a hard gate: money, irreversible, a secret, a human tap. Note
  #     DIVE-1437 clears routed_reviewer when a lead cannot answer one, so a
  #     stalled hard gate comes BACK to this list rather than vanishing from it;
  #     that escalation is the return path this filter relies on existing.
  #   * needs_capability set — a declared human capability (DIVE-2241). Today that
  #     already implies BOTH tier 2 and _routable=0, so this disjunct is redundant
  #     by consequence. It is stated anyway because the floor making it true lives
  #     ~2400 lines away in cmd_task_need, and if that floor ever moved the failure
  #     mode would be a human losing sight of a human-capability gate, silently.
  # An UNKNOWN tier reads as 2 and stays VISIBLE — the fail-safe direction here,
  # since showing a human one gate too many is recoverable and hiding one is the
  # defect being fixed. `NULLIF(tier,'')` and not `clear-recs`'s bare COALESCE:
  # `tier` is INTEGER-affinity but nullable, and SQLite stores an empty string as
  # TEXT '' rather than converting it, so COALESCE alone passes '' straight to
  # CAST, which yields 0. Measured — the arm for this went red before the NULLIF.
  # (clear-recs has the same gap with the opposite sign: there '' reads as tier 0
  # and becomes ELIGIBLE for a blanket clear. Out of scope here, noted on the row.)
  # DIVE-3228: the `tier >= 2` escape used to capture a ROUTED `access` gate that a
  # lead can now actually clear — so lodar was shown a question already addressed to
  # somebody else, which is the complaint this row exists for. Same defect as
  # DIVE-3117 part 2 above, one type further along.
  #
  # STRICTER THAN THE ANSWER-SIDE PREDICATE, ON PURPOSE, AND THAT IS THE WHOLE
  # DESIGN NOTE. `_gate_access_lead_clearable` is bash and cannot run inside this
  # SELECT, and restating it in SQL would be the two-copies-that-can-disagree
  # problem DIVE-3171 names. So this clause is deliberately a SUBSET of it: it
  # additionally requires `needs_capability` to be EMPTY, where the bash predicate
  # tolerates an UNRECOGNISED capability. The two can therefore disagree in exactly
  # one direction — a gate the lead may clear can still be SHOWN here — and never
  # in the other. Showing a human one gate too many is recoverable; hiding one that
  # no agent will clear is the defect this whole view exists to prevent, and it is
  # the same fail-safe direction the UNKNOWN-tier note below relies on.
  # DIVE-3228: ONE predicate, used by both the view and the withheld-count below.
  # It used to be written out twice — once here and once, negated by hand, in
  # `routed_n` — and adding the access clause to only the first would have made the
  # count under-report exactly the gates this change withholds. A fix that records
  # only its successes leaves the next regression with nothing to count, and a
  # hand-maintained inverse is the form that rots silently, since both halves still
  # run and neither errors.
  local human_pred; human_pred=$(_task_human_gate_pred)
  local human_where="${open_where} AND ${human_pred}"
  local where="$human_where"
  if [[ -n "$only" ]]; then
    (( send )) || fail "$E_USAGE" "--only only applies with --send (it narrows the re-send to one gate)"
    resolve_task_id "$only"; where="${where} AND id=${RESOLVED_TASK_ID}"
  fi
  local order="ORDER BY CASE priority WHEN 'urgent' THEN 0 WHEN 'high' THEN 1 WHEN 'medium' THEN 2 ELSE 3 END, created_at"
  # DIVE-4424: the same rows, split by who is holding them RIGHT NOW. `where`
  # stays the unchanged human predicate so nothing is dropped from this view;
  # what changes is that the held ones are counted, ordered and labelled apart.
  local hold_rows hold_in live_where="$where" held_where=""
  hold_rows=$(_task_gate_lead_hold_rows "$where")
  hold_in=$(_task_gate_hold_inlist "$hold_rows")
  if [[ -n "$hold_in" ]]; then
    live_where="${where} AND ident NOT IN (${hold_in})"
    held_where="${where} AND ident IN (${hold_in})"
  fi
  if (( send )); then
    _task_inbox_send "$channel_proof" "$where" "$order" "$hold_in" "$hold_rows"
    return
  fi
  # Every human gate, held ones included: on a box with no other surface this
  # login is the owner's one look, and a lead's review window is no reason to
  # hide an ask from the person who will end up answering it.
  if (( login )); then
    _task_inbox_login "$where" "$order"
    return 0
  fi
  [[ -z "$channel_proof" ]] || fail "$E_USAGE" "--channel-proof only applies with --send"
  # What the filter WITHHELD, counted rather than merely not-shown. Without this a
  # newly-quiet inbox is indistinguishable from a fleet with no open gates — the
  # same "an unnotified gate reads exactly like a notified one" shape this rail has
  # been burned by before. It is a count and a pointer, never the asks themselves.
  local routed_n; routed_n=$(db "SELECT COUNT(*) FROM tasks WHERE ${open_where} AND NOT ( ${human_pred} );")
  routed_n="${routed_n:-0}"
  local held_n=0
  [[ -z "$held_where" ]] || held_n=$(db "SELECT COUNT(*) FROM tasks WHERE ${held_where};")
  held_n="${held_n:-0}"
  if (( JSON_MODE )); then
    local rows
    # DIVE-3224: `tier` is exported so a CONSUMER never has to re-derive the
    # human/agent split to decide which gate gets a tap button. The telegram
    # plugin's /inbox sourced `task ls --json` purely because this view withheld
    # `tier` (its own comment says so), and rebuilding the "needs a human" filter
    # plugin-side re-derived it wrong: it filtered on `need_type` alone, so the
    # founder was shown all 12 open gates — 9 of them routed to agent seats, each
    # with a ✅ apply-the-rec button on a question addressed to somebody else.
    # Exporting the one missing field is what lets the predicate above stay the
    # SINGLE copy. Do NOT answer the next such request by exporting
    # `routed_reviewer`/`needs_capability` here — that invites a second copy of
    # the rule, which is the DIVE-3171 two-copies-that-disagree shape and is the
    # exact defect this line closes.
    # gate_pinged_at is the one stored column added since: the gate's confirmed
    # delivery receipt, which `task show --json` carried and this surface did not
    # (see the matching note in cmd_task_ls). A stored column, not a verdict —
    # it adds no second copy of any rule.
    rows=$(dbfmt -json "SELECT id, ident, title, status, priority, assignee, created_by, parent_id, created_at, need_type, ask, need_options, recommend, tier, precedent_ref, need_answer, need_answered_at, need_expires_at, $(_task_ask_id_sql) AS ask_id, gate_pinged_at FROM tasks WHERE ${where} ${order};")
    [[ -n "$rows" ]] || rows="[]"
    # DIVE-4424 — MARKED IN PLACE, AND `data.inbox` STILL MEANS WHAT IT MEANT.
    #
    # The tempting shape is to lift the held rows OUT of `inbox` into their own
    # array: every badge that counts `data.inbox|length` would then be fixed with
    # no consumer touched. It was built that way first and it is wrong, for the
    # reason this row rejects hiding one layer up — `inbox` is the answer to "what
    # human gates are open", three harnesses in this repo assert that a tier-2
    # gate appears there the moment it is filed, and silently re-scoping an
    # exported array is how a consumer starts under-reporting without ever seeing
    # an error. A gate that vanished for 30 minutes and came back is the phone
    # complaint again, aimed at a dashboard.
    #
    # So the row keeps its place and GAINS the verdict: `lead_hold:{lead,until}`,
    # absent on a live gate. `needs_you` is the count a badge should read — the
    # live subset, computed here rather than by a consumer re-deriving the rule
    # (the forbidden second copy the predicates at the top of this file exist to
    # prevent). `lead_hold` at the top level is the held subset for a renderer
    # that wants only those.
    local _hl _hi _hlead _hiso _hjson="[]"
    while IFS= read -r _hl; do
      [[ -n "$_hl" ]] || continue
      _hi="${_hl%%$'\x1f'*}"
      _hlead=$(_task_gate_hold_field "$_hl" "$_hi" lead)
      _hiso=$(_task_gate_hold_field "$_hl" "$_hi" iso)
      _hjson=$(jq -cn --argjson a "$_hjson" --arg i "$_hi" --arg l "$_hlead" --arg u "$_hiso" \
        '$a + [{ident:$i, lead:(($l|select(length>0)) // null), until:$u}]' 2>/dev/null) || _hjson="$_hjson"
    done <<<"$hold_rows"
    # Left-join the verdict onto each row by ident. `INDEX` keys the hold side
    # once rather than rescanning it per row, and a row with no match keeps its
    # fields untouched — an unmatched row is a live gate, never a dropped one.
    rows=$(printf '%s' "$rows" | jq -c --argjson h "$_hjson" \
      '(INDEX($h[]; .ident)) as $m
       | map(. as $r | if $m[$r.ident] then $r + {lead_hold: ($m[$r.ident] | del(.ident))} else $r end)' 2>/dev/null) \
      || rows=$(printf '%s' "$rows")
    [[ -n "$rows" ]] || rows="[]"
    # stdin, not --argjson — same ARG_MAX guard as `task ls`. (DIVE-222)
    # `routed_elsewhere` is additive under data{}; every existing consumer reads
    # data.inbox and is unaffected.
    printf '%s' "$rows" | jq -c --argjson r "$routed_n" \
      '{ok:true, data:{inbox:., routed_elsewhere:$r,
                       needs_you:(map(select(has("lead_hold")|not))|length),
                       lead_hold:(map(select(has("lead_hold"))))}}'
  else
    local cnt; cnt=$(db "SELECT COUNT(*) FROM tasks WHERE ${live_where};")
    if [[ "$cnt" == "0" ]]; then
      if (( held_n > 0 )); then
        echo "nothing needs you right now."
      else
        echo "inbox empty — nothing waiting on a human."
      fi
    else
      dbfmt -box "SELECT ident, priority, need_type, COALESCE(assignee,'-') AS owner, COALESCE(recommend,'-') AS recommend, COALESCE((SELECT ident FROM tasks p WHERE p.id=tasks.precedent_ref),'-') AS precedent, ask FROM tasks WHERE ${live_where} ${order};"
    fi
    # AFTER the live ones, and never inside that box — the ordering IS half the
    # message. `task answer` on one of these still works and is unchanged: the
    # hold decides who reads it first, never who may clear it.
    if (( held_n > 0 )); then
      printf '\n%s gate(s) with a lead for review — not yours yet:\n' "$held_n"
      local _hl _hi _hlead _hhm
      while IFS= read -r _hl; do
        [[ -n "$_hl" ]] || continue
        _hi="${_hl%%$'\x1f'*}"
        _hlead=$(_task_gate_hold_field "$_hl" "$_hi" lead)
        _hhm=$(_task_gate_hold_field "$_hl" "$_hi" hhmm)
        # The same columns the box above carries for a live gate — owner included.
        # A held gate rendered with less than a live one is a second, thinner view
        # of the same row, and the thin one is where a reader stops trusting it.
        printf '  [%s] %s (%s) — %s — %s\n' "$_hi" \
          "$(db "SELECT COALESCE(need_type,'') FROM tasks WHERE ident=$(sqlq "$_hi");" 2>/dev/null)" \
          "$(db "SELECT COALESCE(assignee,'-') FROM tasks WHERE ident=$(sqlq "$_hi");" 2>/dev/null)" \
          "$(db "SELECT replace(COALESCE(ask,''),x'0a',' ') FROM tasks WHERE ident=$(sqlq "$_hi");" 2>/dev/null)" \
          "$(_task_gate_lead_hold_line "$_hlead" "$_hhm")"
      done <<<"$hold_rows"
    fi
    if (( routed_n > 0 )); then
      echo "(${routed_n} more open gate(s) routed to an agent seat — not yours to answer: 5dive task ls --gated=agent)"
    fi
  fi
}

# DIVE-1499: on-demand owner digest of the pending-gate inbox as ONE message
# with WORKING tap buttons for every gate type — including approval/secret/
# manual. The per-gate DIVE-916 human nonce is deliberately NOT exposed in
# `inbox --json`: that output is agent-readable, and a readable nonce is an
# agent-forgeable human-proof — the exact hole DIVE-950 closed. Instead this
# root-side path mints a FRESH nonce per hard gate, embeds it ONLY in Telegram
# callback_data, and rotates the stored hash after a confirmed send — the same
# contract as `task need` and the heartbeat re-nag batch. Stdout carries counts
# and message ids, never a nonce. The telegram plugin's /inbox flow shells this
# verb (passing the requesting chat as --channel-proof) instead of composing
# tier-2 buttons itself.
_task_inbox_send() {
  local channel_proof="$1" where="$2" order="$3" hold_in="${4:-}" hold_rows="${5:-}"
  # DIVE-4424: the digest is the surface lodar actually reported — /inbox on the
  # phone listed a held gate exactly like a live one. It keeps listing it (the
  # human asked for the list, and marking beats hiding), but it says whose it is,
  # and it goes to the BOTTOM so the stack still opens with what needs him. The
  # buttons stay live on a held gate: `task answer` by the human was never what
  # the hold suspends.
  if [[ -n "$hold_in" ]]; then
    order="ORDER BY CASE WHEN ident IN (${hold_in}) THEN 1 ELSE 0 END, ${order#ORDER BY }"
  fi
  require_root "task inbox --send"
  # DIVE-1506: fail closed — an /inbox digest may reach the paired human ONLY from the prod DB.
  # A fixture/e2e DB (isolated TASKS_DB) must never DM real gates; refuse loudly, don't send.
  # (The send itself is also guarded in _task_send_owner; this gives the command a clear message.)
  _task_human_send_allowed \
    || fail "$E_VALIDATION" "refused: inbox --send — the active task DB is not the prod DB; set FIVEDIVE_PROD_TASKS_DB if this IS prod"
  # When the plugin relays a human /inbox request it passes the requester's
  # chat_id; verify it against access.json allowFrom before sending. Absent
  # proof = an operator/root invocation on the box.
  if [[ -n "$channel_proof" ]]; then
    _gate_channel_proof_ok "$channel_proof" \
      || fail "$E_AUTH_REQUIRED" "channel-proof did not verify — ${TASK_CP_REASON:-unverified}"
  fi
  _task_owner_channel || fail "$E_AUTH_REQUIRED" "no paired owner channel (connector token / access.json missing)"

  local cap=10 total
  total=$(db "SELECT COUNT(*) FROM tasks WHERE ${where};")
  if [[ "${total:-0}" == "0" ]]; then
    ok "inbox empty — nothing to send" '{sent:false, gates:0}'
    return
  fi

  # DIVE-2712 (lodar, 2026-08-04): ONE MESSAGE PER GATE, not one digest.
  #
  # It used to accumulate every gate into one message with one merged keyboard.
  # Two complaints, one root: answering ANY gate called _task_gate_retire_buttons,
  # which edits the message that delivered it — and with every gate sharing one
  # message, Telegram's keyboard-removal took ALL of them, so picking a second gate
  # meant running /inbox again. The digest was also unreadable once several gates
  # were open.
  #
  # Sending one message per gate fixes both AND DELETES THE HARD PART. The
  # alternative — keep the digest and subtract only the answered gate's rows —
  # needs the ORIGINAL button nonces to survive the edit, and only their SHA is
  # persisted (human_nonce_hash), so the surviving rows would have to be re-minted
  # and their hashes rotated, which silently kills those same gates' buttons on
  # every OTHER message that delivered them. One gate per message makes the
  # existing retire path correct BY CONSTRUCTION: the message carries exactly one
  # gate, so removing its keyboard can affect nothing else.
  #
  # THE COST IS THE PUSH COUNT, and it is paid rather than ignored: N gates would
  # be N buzzes. The first message pings, every one after it is SILENT
  # (FIVEDIVE_NOTIFY_SILENT -> disable_notification), so the human gets one ping
  # and a readable stack.
  local id ident prio ntype options recommend gtier ask nonce="" markup="" _hs=""
  local gate_text gate_text_plain sent=0 failed=0 first_sent=0 all_ids="" all_mids="" _mint_n=0
  local _prev_silent="${FIVEDIVE_NOTIFY_SILENT:-}"
  while IFS= read -r row; do
    [[ -n "$row" ]] || continue
    IFS=$'\x1f' read -r id ident prio ntype options recommend gtier ask <<<"$row"
    [[ -n "$id" && -n "$ident" ]] || continue
    # DIVE-2356: hard-human TYPE **or** tier>=2. Unchanged by the split.
    nonce=""; _mint_n=0
    case "$ntype" in approval|secret|manual) _mint_n=1 ;; esac
    [[ "${gtier:-}" =~ ^[0-9]+$ ]] && (( gtier >= 2 )) && _mint_n=1
    (( _mint_n )) && nonce=$(_human_nonce_mint)
    markup=$(_task_gate_reply_markup "$id" "$ntype" "$options" "$recommend" "$nonce" "$TASK_CH_TYPE" "$ident")
    # DIVE-3661 (lodar, 2026-08-21): a gate message must be readable in ~3
    # seconds — one line of ask, buttons as the affordance, nothing else. The
    # tap/recovery/attestation prose is gone (the compact fallback rides only
    # high-stakes gates via _task_gate_reply_cta below); priority is dropped
    # (nearly every human gate is `high`, so the word carried no signal); the
    # Options line prints only when NO keyboard landed, because with buttons it
    # was a verbatim duplicate of what the human can already see and tap.
    _hs=""; _task_gate_high_stakes "$id" && _hs=1
    gate_text="$([[ -n "$_hs" ]] && printf '🔐' || printf '🗂') [${ident}] $(_gate_t type "$ntype") — $(_task_gate_ask_line "$ask") /task_${id}"
    # DIVE-5465: the re-send carries the same quoted text as the first delivery,
    # in the same place (under the ask, before /task_<n>). A gate that has SAT is
    # the one most likely to be answered from this message, not the first.
    local _gq; _gq=$(_task_gate_quote_block "$id")
    [[ -n "$_gq" ]] && gate_text="$([[ -n "$_hs" ]] && printf '🔐' || printf '🗂') [${ident}] $(_gate_t type "$ntype") — $(_task_gate_ask_line "$ask")"$'\n\n'"${_gq}"$'\n'"/task_${id}"
    # DIVE-4412: the keyboard-less variant, composed alongside. _mirror_post
    # falls back to a text-only re-send when the Bot API rejects the keyboard,
    # and the two suppressions below are keyed on the markup this loop COMPUTED
    # rather than on what was DELIVERED — so without this the digest re-send of a
    # decision gate reaches the human with neither its options nor its ⭐.
    gate_text_plain="$gate_text"
    # The SAME line the box and the JSON carry, appended rather than re-worded —
    # three wordings for one state is how a reader learns to distrust all three.
    # It goes on BOTH variants, and that is the whole point of resolving DIVE-4412
    # and this row together: the keyboard-rejection fallback must not be the one
    # delivery path where a held gate still reaches the human reading "needs you".
    if [[ -n "$hold_rows" ]]; then
      local _hlead _hhm _hline
      _hlead=$(_task_gate_hold_field "$hold_rows" "$ident" lead)
      _hhm=$(_task_gate_hold_field "$hold_rows" "$ident" hhmm)
      if [[ -n "$_hhm" ]]; then
        _hline=$(_task_gate_lead_hold_line "$_hlead" "$_hhm")
        gate_text+=$'\n'"$_hline"
        gate_text_plain+=$'\n'"$_hline"
      fi
    fi
    # DIVE-3661 iteration 3: only when the recommendation is not already readable
    # off a button (decision's ⭐ first button carries it verbatim; approval/secret
    # buttons are generic verbs, so there this line is the only copy). Predicate =
    # the markup actually produced, same rule as the single-gate site.
    # DIVE-4381: the same bound-PR line the first delivery carries. The batch
    # re-send is the message a founder reads when a gate has SAT, which is when
    # "which PR was this again?" is most likely — a link on the first ping only
    # would drift exactly the way DIVE-1490 forbids.
    local _dl; _dl=$(_task_gate_delivery_link_line "$id")
    [[ -n "$_dl" ]] && { gate_text+=$'\n'"$_dl"; gate_text_plain+=$'\n'"$_dl"; }
    if [[ -n "$recommend" ]]; then
      local _rl; _rl=$(_gate_t rec "$recommend")
      gate_text_plain+=$'\n'"$_rl"
      [[ "$markup" != *"$recommend"* ]] && gate_text+=$'\n'"$_rl"
    fi
    if [[ -n "$options" ]]; then
      gate_text_plain+=$'\n'"$(_gate_t opts_inline "$options")"
      [[ -z "$markup" ]] && gate_text+=$'\n'"$(_gate_t opts_inline "$options")"
    fi
    # DIVE-2818: the high-stakes reply-to-clear prompt reaches the BATCH re-send
    # too. DIVE-1490's rule applies unchanged — the initial alert and every re-nag
    # share one renderer so the affordance cannot drift between first delivery and
    # the reminders — and a re-nag is exactly when a gate has sat long enough for
    # the button to have gone stale, which is the case the recovery path is for.
    #
    # Reads `markup`, hence the mint/markup lines now sitting above it (DIVE-2824
    # iteration 3): since the tap-primary re-scope the copy speaks about the
    # button and is withheld where there is none. Same reorder as the single-gate
    # site, and for the same reason — independent statements, one renderer.
    # DIVE-9627: codex answers a typed reply too (telegram-codex 0.5.59+).
    if [[ ( "$TASK_CH_TYPE" == "claude" || "$TASK_CH_TYPE" == "codex" ) && -n "$_hs" ]]; then
      local _batch_cta; _batch_cta=$(_task_gate_reply_cta "$ident" "$ntype" "$options" "$recommend" "$markup")
      [[ -n "$_batch_cta" ]] && { gate_text+=$'\n\n'"$_batch_cta"; gate_text_plain+=$'\n\n'"$_batch_cta"; }
    fi
    # First message pings; the rest arrive silently.
    if (( first_sent )); then export FIVEDIVE_NOTIFY_SILENT=1; fi
    # DIVE-3342: per-gate, so each gate reaches ITS owner (or nobody) — the
    # per-gate loop this site already had is what makes that free.
    _task_send_gate_owner "$gate_text" "$markup" "$id" "" "$gate_text_plain"
    if [[ "${TASK_SEND_DELIVERED:-0}" == "1" ]]; then
      sent=$(( sent + 1 )); first_sent=1
      all_ids+="${all_ids:+,}${id}"
      [[ -n "${TASK_SEND_MESSAGE_IDS:-}" ]] && all_mids+="${all_mids:+,}${TASK_SEND_MESSAGE_IDS}"
      # Rotate this gate's hash ONLY after ITS OWN confirmed receipt. Per-gate now,
      # which is strictly better than the old batch rotation: a partial delivery no
      # longer rotates hashes for gates whose message never landed.
      if [[ -n "$nonce" ]]; then
        db "UPDATE tasks SET human_nonce_hash=$(sqlq "$(_human_nonce_sha "$nonce")")
            WHERE id=${id} AND need_answered_at IS NULL;" 2>/dev/null || true
      fi
    else
      failed=$(( failed + 1 ))
    fi
  done < <(db "SELECT id||x'1f'||ident||x'1f'||priority||x'1f'||need_type||x'1f'||COALESCE(need_options,'')||x'1f'||COALESCE(recommend,'')||x'1f'||COALESCE(tier,'')||x'1f'||substr(replace(COALESCE(ask,''),x'0a',' '),1,240)
               FROM tasks WHERE ${where} ${order} LIMIT ${cap};")
  if (( total > cap )) && (( sent > 0 )); then
    export FIVEDIVE_NOTIFY_SILENT=1
    # DIVE-3342: the tail carries no rows, so it has nobody to resolve from —
    # address it to whoever just received the batch rather than to the allowlist.
    _task_send_gate_owner "…and $(( total - cap )) more gate(s) — 5dive task inbox on the box, or the dashboard." "" "" "${TASK_GATE_LAST_OWNER:-}"
  fi
  if [[ -n "$_prev_silent" ]]; then export FIVEDIVE_NOTIFY_SILENT="$_prev_silent"; else unset FIVEDIVE_NOTIFY_SILENT; fi
  TASK_SEND_MESSAGE_IDS="$all_mids"
  if (( sent > 0 )); then
    # DIVE-2054: DELIBERATELY UNFENCED, same shape as "task clear-recs".
    audit_log "task inbox send" "ok" 0 -- \
      "gates=${sent}/${total}" "delivery=per-gate" "failed=${failed}" \
      "chat_proof=${channel_proof:-none}" "message_id=${all_mids:-none}"
    ok "inbox sent (${sent}/${total} gates, one message each)" \
      '{sent:true, gates:($g|tonumber), total:($t|tonumber), failed:($f|tonumber), message_ids:$m}' \
      --arg g "$sent" --arg t "$total" --arg f "$failed" --arg m "${all_mids:-}"
  else
    # DIVE-2054: DELIBERATELY UNFENCED, same exemption as the "ok" branch above —
    # chat_proof is the proof a real channel was (or was not) hit for this send, and
    # a fixture store must not be able to suppress that record.
    audit_log "task inbox send" "error" 1 -- \
      "gates=0/${total}" "delivery=per-gate" "failed=${failed}" "chat_proof=${channel_proof:-none}"
    fail "$E_GENERIC" "inbox delivery unconfirmed — no gate message landed, so nonce hashes are left unrotated and earlier alert buttons remain valid (DIVE-2712: per-gate send)"
  fi
}

# DIVE-3191: THE CURRENT GATE IS NOT THE WHOLE RECORD.
#
# `gate-proof verify` read `tasks` only, and `tasks` holds exactly ONE gate per row.
# The standard unblock for an unsigned lead clear is to RE-FILE the gate and have a
# signer clear it — which retires the unsigned closure into `gate_history`. So the
# workaround that unblocks the push also ERASES it from the tool you would audit
# with: the row reads an unqualified green forever, with nothing saying a prior
# clear existed. Measured on DIVE-3170/3136/3113/2808 (DIVE-3176), which is how a
# proposed sweep would have reported the store healthy.
#
# No new store is needed. `gate_history` (lib/tasks_db.sh) already carries
# need_answered_at / need_answered_by / need_answered_uid / need_answer_sig, and
# `_gate_closure_verify` is keyed on the task id plus the closure FACTS — so an
# archived signature re-verifies against the archived facts. A displaced closure
# that WAS signed therefore reports `valid`, not merely `present`.
#
# Two boundaries this must respect, or it reintroduces the defect one level down:
#   1. A zero count is only CLEAN where the archive covers the row's whole life.
#      `gate_history_coverage` (DIVE-2133) is an evidence boundary, not a count —
#      out of coverage, zero means UNKNOWN and the green stays qualified.
#   2. A gate retired with NO answer (withdrawn / parked / loop-ceiling) is not a
#      closure. Counting those would over-accuse, which is the mirror of the
#      under-count this fixes:
#      community/wiki/a-current-gate-only-read-undercounts-the-census-and-over-accuses-the-ships.md
#
# Sets for the caller: _GPH_VERDICT _GPH_ARCHIVED _GPH_CLOSED _GPH_UNSIGNED
# _GPH_INVALID _GPH_VALID _GPH_STATE _GPH_BASIS _GPH_COVERAGE _GPH_TEXT _GPH_TRAILER
_gate_proof_history_scan() {
  local vid="$1"
  IFS='|' read -r _GPH_ARCHIVED _GPH_COVERAGE _GPH_STATE _GPH_BASIS < <(_gate_history_facts "$vid")
  _GPH_CLOSED=0; _GPH_UNSIGNED=0; _GPH_INVALID=0; _GPH_VALID=0; _GPH_TEXT=""; _GPH_TRAILER=""
  local _row _seq _t _a _by _at _uid _sig _ret _retat _vfs _stat _lines=""
  while IFS= read -r _row; do
    [[ -n "$_row" ]] || continue
    IFS=$'\x1f' read -r _seq _t _a _by _at _uid _sig _ret _retat <<<"$_row"
    # Boundary 2: no answer => it was displaced, never closed. Not a closure.
    [[ -n "$_at" ]] || continue
    _GPH_CLOSED=$(( _GPH_CLOSED + 1 ))
    # Mirror the live path exactly: a secret's answer is NOT in the signed payload.
    _vfs=""; [[ "$_t" != "secret" ]] && _vfs="$_a"
    if [[ -z "$_sig" ]]; then
      _GPH_UNSIGNED=$(( _GPH_UNSIGNED + 1 )); _stat=UNSIGNED
    elif _gate_closure_verify "$vid" "$_t" "$_vfs" "$_by" "$_at" "$_uid" "$_sig"; then
      _GPH_VALID=$(( _GPH_VALID + 1 )); _stat=valid
    else
      _GPH_INVALID=$(( _GPH_INVALID + 1 )); _stat=INVALID
    fi
    _lines+="  #${_seq} ${_t} ${_stat} — answered ${_at} by ${_by:-—}, retired ${_retat} (${_ret})"$'\n'
  done < <(db "SELECT id||x'1f'||COALESCE(need_type,'')||x'1f'||COALESCE(need_answer,'')||x'1f'||
      COALESCE(need_answered_by,'')||x'1f'||COALESCE(need_answered_at,'')||x'1f'||
      COALESCE(CAST(need_answered_uid AS TEXT),'')||x'1f'||COALESCE(need_answer_sig,'')||x'1f'||
      COALESCE(retired_by,'')||x'1f'||COALESCE(retired_at,'')
    FROM gate_history WHERE task_id=${vid} ORDER BY id;")
  if   (( _GPH_UNSIGNED > 0 )); then _GPH_VERDICT="SUPERSEDED-UNSIGNED"
  elif (( _GPH_INVALID  > 0 )); then _GPH_VERDICT="SUPERSEDED-INVALID"
  elif [[ "$_GPH_STATE" == complete ]]; then _GPH_VERDICT="clean"
  else _GPH_VERDICT="UNKNOWN"
  fi
  local _cov
  case "$_GPH_STATE" in
    complete) _cov="archive covers this row's whole life" ;;
    partial)  _cov="archive coverage begins ${_GPH_COVERAGE} (${_GPH_BASIS}), so a zero here cannot mean clean" ;;
    *)        _cov="archive coverage is NOT measured, so a zero here cannot mean clean" ;;
  esac
  case "$_GPH_VERDICT" in
    clean)
      _GPH_TEXT="history: clean — 0 superseded closures of ${_GPH_ARCHIVED} archived gate(s); ${_cov}"$'\n' ;;
    UNKNOWN)
      _GPH_TEXT="history: UNKNOWN — ${_GPH_CLOSED} superseded closure(s) of ${_GPH_ARCHIVED} archived gate(s), all signed and valid; ${_cov}"$'\n'"$_lines" ;;
    *)
      _GPH_TEXT="history: ${_GPH_VERDICT} — ${_GPH_CLOSED} superseded closure(s) of ${_GPH_ARCHIVED} archived gate(s): ${_GPH_UNSIGNED} UNSIGNED, ${_GPH_INVALID} INVALID, ${_GPH_VALID} valid; ${_cov}"$'\n'"$_lines" ;;
  esac
  if (( _GPH_UNSIGNED > 0 || _GPH_INVALID > 0 )); then
    _GPH_TRAILER=" — but its ARCHIVE holds ${_GPH_CLOSED} superseded closure(s), ${_GPH_UNSIGNED} unsigned and ${_GPH_INVALID} invalid; read them with '5dive task gate-history'"
  fi
}

# DIVE-519: `5dive gate-proof <id|DIVE-N> <approval|secret>` — root-only. Mints a
# human-origin proof token (RAW on stdout, never a --json envelope) that the
# trusted answer paths attach as --proof to clear an approval/secret gate: the
# Telegram plugin tap (mintGateProof shells here), the dashboard/shelld injector,
# and a human on the box (`task answer DIVE-N --proof=$(sudo 5dive gate-proof N approval)`).
# Subcommand `enforce on|off|status` toggles whether a missing/invalid proof is
# REJECTED (default off = audit-only) — see _gate_proof_enforced.
cmd_gate_proof() {
  # DIVE-756: root-only signer for the non-root answer path. Reads the canonical
  # closure payload on STDIN (so the human answer never enters argv) and prints
  # the HMAC raw. cmd_task_answer re-execs this over `sudo -n` when it isn't root.
  if [[ "${1:-}" == "sign" ]]; then
    require_root "gate-proof sign"
    tasks_db_init
    _gate_proof_ensure_key || fail "$E_GENERIC" "cannot provision gate-proof key (need root)"
    local _payload; _payload=$(cat)
    local _mac; _mac=$(_gate_proof_hmac "$_payload") || fail "$E_GENERIC" "failed to sign"
    printf '%s\n' "$_mac"
    return
  fi

  # DIVE-756: verify a stored closure signature. Root-only (needs the key). Recom-
  # putes the HMAC over the row's durable facts and reports signed/valid — a raw-
  # sqlite write that bypassed cmd_task_answer shows signed=absent or valid=false.
  # The detective half of the fix (enforcement of valid-or-reject is a later flip).
  if [[ "${1:-}" == "verify" ]]; then
    require_root "gate-proof verify"
    tasks_db_init
    local vref="${2:-}"
    [[ -n "$vref" ]] || fail "$E_USAGE" "usage: 5dive gate-proof verify <id|TASK-N>"
    resolve_task_id "$vref"; local vid="$RESOLVED_TASK_ID" vident="$RESOLVED_TASK_IDENT"
    local _row; _row=$(db "SELECT
        COALESCE(need_type,'')||x'1f'||
        COALESCE(need_answer,'')||x'1f'||
        COALESCE(need_answered_by,'')||x'1f'||
        COALESCE(need_answered_at,'')||x'1f'||
        COALESCE(CAST(need_answered_uid AS TEXT),'')||x'1f'||
        COALESCE(need_answer_sig,'')
      FROM tasks WHERE id=${vid};")
    local _nt _na _nb _nat _nuid _nsig
    IFS=$'\x1f' read -r _nt _na _nb _nat _nuid _nsig <<<"$_row"
    # DIVE-3191: read the ARCHIVE before the early exit, because the row with no
    # current answered gate is the same defect one level down — "nothing to verify"
    # is not "nothing ever happened here".
    _gate_proof_history_scan "$vid"
    [[ -n "$_nt" && -n "$_nat" ]] || fail "$E_CONFLICT" "$vident has no answered gate to verify${_GPH_TRAILER}"
    local _vfs=""; [[ "$_nt" != "secret" ]] && _vfs="$_na"
    local _signed=absent _valid=false
    if [[ -n "$_nsig" ]]; then
      _signed=present
      _gate_closure_verify "$vid" "$_nt" "$_vfs" "$_nb" "$_nat" "$_nuid" "$_nsig" && _valid=true
    fi
    # DIVE-2054: the nonce/signature being verified is itself TASKS_DB state for
    # $vident (not an independent real-world channel/identity fact) — fenced.
    # DIVE-3191: the audit row carries the history verdict too, or the audit trail
    # inherits exactly the blind spot this change exists to close.
    _task_store_audit_log "gate-proof verify" "$([[ "$_valid" == true && "$_GPH_VERDICT" == clean ]] && echo ok || echo error)" 0 -- \
      "task=$vident" "type=$_nt" "signed=$_signed" "valid=$_valid" "uid=${_nuid:-}" "by=${_nb:-}" \
      "history=$_GPH_VERDICT" "superseded=$_GPH_CLOSED" "superseded_unsigned=$_GPH_UNSIGNED" \
      "superseded_invalid=$_GPH_INVALID" "coverage=$_GPH_STATE"
    if (( JSON_MODE )); then
      ok "gate-proof verify $vident: signed=$_signed valid=$_valid history=$_GPH_VERDICT" \
        '{ident:$i, signed:$s, valid:($v=="true"), uid:$u, by:$b,
          history:{verdict:$hv, superseded_closures:($hc|tonumber), unsigned:($hu|tonumber),
                   invalid:($hi|tonumber), valid:($hg|tonumber), coverage_state:$hst,
                   coverage_basis:$hbs,
                   coverage_started_at:(if $hcv=="" then null else $hcv end)}}' \
        --arg i "$vident" --arg s "$_signed" --arg v "$_valid" --arg u "${_nuid:-}" --arg b "${_nb:-}" \
        --arg hv "$_GPH_VERDICT" --arg hc "$_GPH_CLOSED" --arg hu "$_GPH_UNSIGNED" \
        --arg hi "$_GPH_INVALID" --arg hg "$_GPH_VALID" --arg hst "$_GPH_STATE" \
        --arg hbs "$_GPH_BASIS" --arg hcv "$_GPH_COVERAGE"
    else
      echo "ident:  $vident"; echo "signed: $_signed"; echo "valid:  $_valid"
      echo "uid:    ${_nuid:-—}"; echo "by:     ${_nb:-—}"
      printf '%s' "$_GPH_TEXT"
    fi
    return
  fi

  if [[ "${1:-}" == "enforce" ]]; then
    require_root "gate-proof enforce"
    local _ef; _ef=$(_gate_proof_enforce_file)
    case "${2:-status}" in
      on)  : > "$_ef"; chmod 0644 "$_ef" 2>/dev/null || true
           ok "gate-proof enforcement ON: approval/secret/manual answers now require human evidence (a valid --human-proof nonce or a non-agent SUDO_UID)" ;;
      off) # DIVE-2588: enforcement is now armed by EITHER sentinel, so removing only
           # the override path would print OFF while the default kept it ON — a status
           # line that disagrees with the predicate is how the flag got trusted in the
           # first place. Root asked for off; take both. (Still root-only: this widens
           # nothing an unprivileged caller can reach.)
           rm -f "$_ef" "${STATE_DIR}/gate-proof.enforce"
           ok "gate-proof enforcement OFF: audit-only; approval/secret/manual answers allowed without human evidence. NOTE the tier-2 human floor is NOT affected — since DIVE-2588 it is unconditional and no flag can lower it." ;;
      status)
           local _e _k _src
           _gate_proof_enforced && _e=on || _e=off
           [[ -s "$(_gate_proof_key_file)" ]] && _k=present || _k=absent
           # DIVE-2588: name WHICH sentinel armed it. "on" alone cannot tell an
           # operator that an env override is in play on this invocation.
           _src=none
           [[ -f "${STATE_DIR}/gate-proof.enforce" ]] && _src=default
           if [[ -n "${GATE_PROOF_ENFORCE:-}" && -f "$GATE_PROOF_ENFORCE" ]]; then
             [[ "$_src" == default ]] && _src=both || _src=env-override
           fi
           if (( JSON_MODE )); then
             ok "gate-proof: enforce=$_e key=$_k armed_by=$_src" \
               '{enforce:$e, key:$k, armedBy:$s, t2FloorUnconditional:true}' \
               --arg e "$_e" --arg k "$_k" --arg s "$_src"
           else
             echo "enforce: $_e"; echo "key: $_k"; echo "armed by: $_src"
             echo "tier-2 human floor: unconditional (DIVE-2588 — not switchable by this flag)"
           fi ;;
      *) fail "$E_USAGE" "usage: 5dive gate-proof enforce on|off|status" ;;
    esac
    return
  fi
  # DIVE-950: the `gate-proof <id> <type>` MINT path is REMOVED. The --proof token
  # it produced (evidence-form b) was agent-forgeable — `gate-proof` is require_root
  # only, so any agent could `sudo`-mint a valid token and self-clear a gate, no
  # higher a bar than the sudo it already had. Human evidence is now (a) the
  # per-gate --human-proof nonce (plugin tap / dashboard payload) or (c) a non-agent
  # SUDO_UID. `sign`/`verify`/`enforce` above remain (closure tamper-evidence +
  # the enforcement toggle). A stray mint caller gets a loud, AUDITED failure here
  # rather than a silent forge.
  require_root "gate-proof"
  # DIVE-2054: DELIBERATELY UNFENCED — store-identity fencing doesn't apply here at
  # all. This row carries no TASKS_DB-derived data (a constant + raw CLI args); it
  # is a bare record that a removed, forgeable command path was invoked at all.
  audit_log "gate-proof mint" "error" 1 -- "removed=DIVE-950" "args=${1:-} ${2:-}"
  fail "$E_USAGE" "gate-proof mint is removed — valid: gate-proof enforce on|off|status | verify <id> | sign"
}

# DIVE-1305: paired-human bulk-clear. When the paired human sends "go with recs"
# (or "approve DIVE-X") in their OWN verified DM, the telegram plugin — which has
# already matched the sender chat_id against access.json — shells this with the
# verified chat_id. We apply each eligible pending gate's --recommend as a HUMAN
# clear (reusing cmd_task_answer's provenance + closure-signature + loop-advance
# path via --channel-proof), so it is byte-identical to a per-gate human tap
# except one command clears many.
#
# Scope (lodar's DIVE-1305 decision, 2026-07-16): ONLY tier<2, agent-clearable
# gates. tier-2 hard gates (money/destructive/secret are floored there) are
# SKIPPED — they keep a deliberate per-gate button tap. We also skip lead-routed
# gates (routed_reviewer set): those clear via their designated lead, not the
# human's blanket channel. A gate with no --recommend is skipped (nothing to
# apply). The tier<2 + channel-proof enforcement lives in cmd_task_answer, so
# even a hand-crafted --only=<hard gate> can never be cleared here.
cmd_task_clear_recs() {
  local _tc_rc=0
  _task_channel_try clear-recs "$@" || _tc_rc=$?
  (( _TASK_CHANNEL_ATTEMPTED )) && return "$_tc_rc"
  tasks_db_init
  local channel_proof="" only="" from=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --channel-proof=*) _gate_channel_proof_parse "${1#*=}"; channel_proof="$TASK_CP_CHAT" ;;
      --only=*)          only="${1#*=}" ;;
      --from=*)          from="${1#*=}" ;;
      -*) fail "$E_USAGE" "unknown flag: $1" ;;
      *)  fail "$E_USAGE" "usage: 5dive task clear-recs --channel-proof=<chat_id> [--only=<id|TASK-N>]" ;;
    esac
    shift
  done
  [[ -n "$channel_proof" ]] || fail "$E_USAGE" "--channel-proof=<chat_id> is required (the paired human's verified DM chat id)"
  # Verify the channel up front so a bad/forged chat id fails once, loudly, before
  # we touch any gate. Same allowFrom check cmd_task_answer re-runs per gate.
  _gate_channel_proof_ok "$channel_proof" \
    || fail "$E_AUTH_REQUIRED" "channel-proof did not verify — ${TASK_CP_REASON:-unverified}"

  # Eligible pending gates: unanswered, blocked, tier<2, has a recommend, not
  # lead-routed. --only narrows to one row (still subject to every filter, so a
  # hard/ineligible target simply clears nothing and is reported).
  local only_sql=""
  if [[ -n "$only" ]]; then
    resolve_task_id "$only"; only_sql=" AND id=${RESOLVED_TASK_ID}"
  fi
  local rows
  rows=$(db "SELECT id FROM tasks
             WHERE need_type IS NOT NULL AND need_answered_at IS NULL
               AND status='blocked'
               AND CAST(COALESCE(tier,'2') AS INTEGER) < 2
               AND COALESCE(recommend,'') != ''
               AND COALESCE(routed_reviewer,'') = ''${only_sql}
             ORDER BY id;")

  local -a cleared=() cleared_recs=()
  local gid gident grec
  while IFS= read -r gid; do
    [[ -n "$gid" ]] || continue
    grec=$(db "SELECT COALESCE(recommend,'') FROM tasks WHERE id=${gid};")
    gident=$(db "SELECT ident FROM tasks WHERE id=${gid};")
    # Reuse the single-gate answer path (provenance/signature/advance identical to
    # a human tap). Suppress its per-gate ok line; a subshell isolates its fail/exit
    # so one bad gate can't abort the batch.
    if ( cmd_task_answer "$gid" --value="$grec" --channel-proof="$channel_proof" --from="${from:-telegram}" ) >/dev/null 2>&1; then
      cleared+=("$gident"); cleared_recs+=("$grec")
    fi
  done <<<"$rows"

  local n=${#cleared[@]}
  # DIVE-2054: DELIBERATELY UNFENCED (ticket-named exemption) — carries
  # chat=$channel_proof, the proof a real channel was hit.
  audit_log "task clear-recs" "ok" 0 -- "cleared=$n" "only=${only:-all}" "chat=$channel_proof" "list=${cleared[*]:-none}"
  if (( n == 0 )); then
    ok "no eligible gates to clear (agent-clearable, tier<2, with a recommendation)$([[ -n "$only" ]] && echo " for $only")" \
       '{cleared:0, gates:[]}'
    return 0
  fi
  # Build a JSON array of cleared idents for the plugin/dashboard.
  local gates_json; gates_json=$(printf '%s\n' "${cleared[@]}" | jq -R . | jq -sc .)
  ok "applied recommendations to $n gate(s): ${cleared[*]}" \
     '{cleared:($n|tonumber), gates:$g}' --arg n "$n" --argjson g "$gates_json"
}
