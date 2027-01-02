# DIVE-3318: `a2a_round_guard` and `a2a_rounds_report` live in src/lib/a2a_rounds.sh.
# In the BUILT bundle that file is cat'd ahead of this one and this line is dead
# code (build.sh's "lib/ helpers -> cmd_*" ordering). In the SPLIT tree it is
# load-bearing: the unit harnesses source individual cmd_* files with a minimal
# lib set, and without this an `agent send` path hits `a2a_round_guard: command
# not found` and dies at rc=3 — which is what tests/agent_send_unconfirmed_unit.sh
# caught. Same shape as src/cmd_task.sh's module loader.
declare -F a2a_round_guard >/dev/null 2>&1 \
  || . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/a2a_rounds.sh"
# DIVE-4769: same shape, same reason, for the urgent interrupt's budget.
declare -F a2a_urgent_count >/dev/null 2>&1 \
  || . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/a2a_urgent.sh"

# Shared: resolve a registry entry or die. Echo nothing on success; used for
# presence checks in the lifecycle commands below.
require_agent() {
  local name="$1"
  ensure_state_ro   # presence check is read-only; must work for non-root agents
  local reg
  reg=$(registry_read)
  jq -e --arg n "$name" '.agents[$n] != null' <<<"$reg" >/dev/null \
    || fail "$E_NOT_FOUND" "no agent named '$name'"
}

# Resolve an agent's type from the registry. Used by the skill subcommands so
# the per-type SKILLS_AGENT_ID / SKILLS_INSTALL_DIR maps drive --agent and
# the post-install verification path. Caller should `require_agent` first;
# returns empty string if the agent isn't registered.
agent_type() {
  local name="$1"
  registry_read | jq -r --arg n "$name" '.agents[$n].type // empty'
}

cmd_start() {
  local name="${1:-}"
  [[ -n "$name" ]] || fail "$E_USAGE" "usage: 5dive agent start <name>"
  require_agent "$name"
  _wedge_clear "$name" 2>/dev/null || true   # DIVE-9304: a fresh session has a fresh composer (see cmd_restart)
  systemctl start "5dive-agent@${name}.service" >&2
  # DIVE-857 prereq (b): record the operator's intent so the supervisor can
  # tell a crashed unit from a deliberate stop without inference.
  local reg; reg=$(registry_read)
  reg=$(jq --arg n "$name" '.agents[$n].desiredState = "running"' <<<"$reg") \
    && echo "$reg" | registry_write
  ok "agent '$name' started." \
     '{name:$n, action:"start"}' --arg n "$name"
}

cmd_stop() {
  local name="${1:-}"
  [[ -n "$name" ]] || fail "$E_USAGE" "usage: 5dive agent stop <name>"
  require_agent "$name"
  rm -f "${STATE_DIR:-/var/lib/5dive}/restarting/${name}" 2>/dev/null || true
  systemctl stop "5dive-agent@${name}.service" >&2
  # DIVE-10520: the seat's next start hands back a turn this stop cut off,
  # unless the stop was this verb: "do not run" outlives a later `agent start`.
  # The marker is read and removed by `5dive-agent-stop-notify --on-start`.
  local _sn="/home/agent-${name}/.5dive/stop-notify"
  { sudo -u "agent-${name}" mkdir -p "$_sn" && sudo -u "agent-${name}" touch "${_sn}/operator-stop"; } 2>/dev/null || true
  local reg; reg=$(registry_read)
  reg=$(jq --arg n "$name" '.agents[$n].desiredState = "stopped"' <<<"$reg") \
    && echo "$reg" | registry_write
  ok "agent '$name' stopped." \
     '{name:$n, action:"stop"}' --arg n "$name"
}

# DIVE-4769 — `5dive agent halt <name>`: END THE CURRENT TURN AND GIVE THE ROW
# BACK. The third thing the fleet could not do to a busy seat.
#
# The two routes that existed both fail, in opposite directions. `agent send`
# waits for idle, which for a single grade turn is AFTER the grade — the exact
# case measured on 2026-09-21, when a "stop, rubber-stamp it" could not reach
# quinn mid-grade. `heartbeat wake-task` reaches a busy seat and ORPHANS its
# in-flight claim (DIVE-4724): the row stays in_progress under a turn that no
# longer exists, and the next reader cannot tell a live claim from a corpse.
#
# So: Escape (which is what ENDS a claude turn — the injector's own comment says
# so, and types C-u instead for precisely that reason), then hand the claim back
# through `_hb_reclaim_to_todo`, the reaper's own primitive. That is the whole
# difference from a force-wake: the row returns to the queue with started_at
# cleared, the run is closed `abandoned`, and the ledger carries a
# `task.reclaimed` event. A halted row is requeued, never orphaned and never
# cancelled.
#
# THE VERB IS `halt`, NOT `stop`, and that is not cosmetic: `agent stop` already
# means "stop the systemd unit" and has callers. Two verbs, two scopes — `stop`
# ends the SERVICE, `halt` ends the TURN and leaves the seat running and ready
# for its next dispatch.
#
# Privileged: it types into another seat's pane and writes the task row. There is
# no scoped `_halt` primitive on purpose — handing a standard seat the power to
# end a peer's turn and move its row is a lead-level capability, and the seats
# that need it (main, ops) are admin.
cmd_halt() {
  local name="" reason="" requeue=1
  local -a positional=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --reason=*)   reason="${1#--reason=}" ;;
      --no-requeue) requeue=0 ;;
      -h|--help)    usage; exit 0 ;;
      --)           shift; positional+=("$@"); break ;;
      -*)           fail "$E_USAGE" "unknown flag: $1" ;;
      *)            positional+=("$1") ;;
    esac
    shift
  done
  name="${positional[0]:-}"
  [[ -n "$name" ]] || fail "$E_USAGE" "usage: 5dive agent halt <name> [--reason=<why>] [--no-requeue]   # ends the current TURN and requeues its row; 'agent stop' stops the SERVICE"
  require_agent "$name"
  if a2a_needs_scoped "$name"; then
    fail "$E_PERMISSION" "halt ends another seat's turn and moves its task row — that needs admin/root, and this caller holds only the scoped a2a delivery grant. Send the steer with '5dive agent send $name --urgent \"<one line>\"' instead, or ask a lead seat to halt it."
  fi
  sudo -u "agent-${name}" tmux has-session -t "agent-${name}" 2>/dev/null \
    || fail "$E_NOT_RUNNING" "tmux session 'agent-${name}' not found — there is no turn to halt (to stop the service, use '5dive agent stop $name')"

  local _caller; _caller="$(_envelope_caller)"
  [[ -n "$_caller" ]] || _caller="human"
  [[ -n "$reason" ]] || reason="halted by ${_caller}"

  # WAS it mid-turn? Measured BEFORE the Escape, because afterwards nothing can
  # tell "I ended a turn" from "there was nothing to end", and the receipt is the
  # only place a caller learns which of the two it paid for. rc 1 = busy, and
  # nothing else is read as busy (the DIVE-4214 rule).
  local _irc=0 was_busy=0
  if declare -F _hb_agent_idle >/dev/null 2>&1; then
    _hb_agent_idle "$name" "${FIVE_A2A_QUEUE_IDLE_GAP:-0.4}" || _irc=$?
    (( _irc == 1 )) && was_busy=1
  fi

  # Escape ends the turn. Two at most: a second one covers the case where the
  # first landed while the TUI was rendering, and a third keystroke into a pane
  # that is not accepting is a stray, not a fix (the injector's own ceiling).
  sudo -u "agent-${name}" tmux send-keys -t "agent-${name}" Escape 2>/dev/null || true
  sleep "${_HALT_SETTLE_SEC:-0.6}"
  local still=0 _jrc=0
  if declare -F _hb_agent_idle >/dev/null 2>&1; then
    _hb_agent_idle "$name" "${FIVE_A2A_QUEUE_IDLE_GAP:-0.4}" || _jrc=$?
    (( _jrc == 1 )) && still=1
  fi
  if (( still )); then
    sudo -u "agent-${name}" tmux send-keys -t "agent-${name}" Escape 2>/dev/null || true
    sleep "${_HALT_SETTLE_SEC:-0.6}"
  fi
  # And clear whatever the composer was holding, so the notice below is not
  # prepended to an abandoned draft (DIVE-4246's residual).
  sudo -u "agent-${name}" tmux send-keys -t "agent-${name}" C-u 2>/dev/null || true

  # Hand the claim back. The reaper's primitive, not a hand-rolled UPDATE: it
  # clears started_at, closes the run as `abandoned`, and emits task.reclaimed —
  # three things a bare status write would silently skip, and the absence of
  # which is what makes a force-wake's orphan unreadable afterwards.
  local -a requeued=()
  local requeue_note=""
  if (( requeue )); then
    if declare -F _hb_reclaim_to_todo >/dev/null 2>&1 && declare -F db >/dev/null 2>&1 \
       && declare -F sqlq >/dev/null 2>&1; then
      local _id _ident
      while read -r _id; do
        [[ "$_id" =~ ^[0-9]+$ ]] || continue
        # A DELIVERED row goes back to the VERIFIER's queue, not to its maker:
        # keep-handoff's own WHERE guard decides whether that applies, so try it
        # first and fall back to the clean reclaim when the row is still
        # in_progress afterwards. Getting this backwards would bounce a graded
        # delivery back to the maker as if it had never been handed over.
        if declare -F _hb_reclaim_to_verifier >/dev/null 2>&1; then
          _hb_reclaim_to_verifier "$name" "$_id" "halted by ${_caller} (DIVE-4769): ${reason}" || true
        fi
        if [[ "$(db "SELECT status FROM tasks WHERE id=${_id};" 2>/dev/null)" == "in_progress" ]]; then
          _hb_reclaim_to_todo "$name" "$_id" "halted by ${_caller} (DIVE-4769): ${reason}" || true
        fi
        _ident="$_id"
        declare -F _hb_ident >/dev/null 2>&1 && _ident="$(_hb_ident "$_id")"
        requeued+=("$_ident")
      done < <(db "SELECT id FROM tasks WHERE assignee=$(sqlq "$name") AND status='in_progress' AND kind='standard';" 2>/dev/null || true)
    else
      # DEGRADE LOUDLY. A halt that ended the turn but could not reach the board
      # has left exactly the orphan this verb exists to prevent, and saying
      # nothing would make it indistinguishable from a seat that held no row.
      requeue_note="the task board was not reachable from this process — the turn was ended but NO row was requeued; check '5dive task ls --assignee=${name}' by hand"
    fi
  else
    requeue_note="--no-requeue: the turn was ended and the claim was left exactly as it was"
  fi

  # Tell the seat what happened to it, on the interrupting path (it has just been
  # halted, so it is idle by construction — the marker is there so the notice
  # cannot be spooled behind the very turn it is reporting on).
  local _idents="none"
  (( ${#requeued[@]} )) && _idents="$(IFS=,; printf '%s' "${requeued[*]}")"
  local notice="[5dive-halt from=${_caller}] Your turn was ENDED by ${_caller}: ${reason}"
  if (( ${#requeued[@]} )); then
    notice+=" — your claim on ${_idents} has been RETURNED TO THE QUEUE (not cancelled, not orphaned): do not resume it in this session, it will be re-dispatched."
  else
    notice+=" — no in-progress row of yours was requeued."
  fi
  notice+=" Read the row before you restart it; the halt reason is the first thing to answer."
  local _nrc=0 _vouch=0
  # DIVE-5098: vouched only for a measured local seat (the reason is its text).
  _wake_sender_vouchable "$_caller" "$(_envelope_caller)" && _vouch=1
  _WAKE_VOUCH="$_vouch" _A2A_INTERRUPTING=1 inject_and_submit "$name" "$notice" || _nrc=$?

  ok "agent '$name' halted${requeue_note:+ — }${requeue_note}" \
     '{name:$n, action:"halt", was_busy:($b=="1"), requeued:($rq|split(",")|map(select(length>0))), notice_delivered:($nd=="1"), reason:$r}' \
     --arg n "$name" --arg b "$was_busy" --arg r "$reason" \
     --arg rq "$( (( ${#requeued[@]} )) && { IFS=,; printf '%s' "${requeued[*]}"; } )" \
     --arg nd "$( (( _nrc == 0 )) && printf 1 || printf 0 )"
}

# Emit the {ok:true, …, lines:[…]} envelope for a BUFFERED read.
#
# DIVE-2792 iteration 2. The `lines:[]` half is not a formatting detail: a
# here-string APPENDS a newline, so `<<<""` is ONE empty line to `jq -R … inputs`,
# not zero input. A successful read that returned nothing — an agent whose unit
# has not logged yet, the ordinary case — therefore reports `lines:[""]`, and a
# consumer counting `lines | length` sees a phantom entry. The pipe this replaced
# delivered zero bytes and reported `[]`.
#
# **Any pipe → capture rewrite changes the empty case**, so it needs its own arm;
# `tests/dive2792_passthrough_exit_unit.sh` C7/C8 grade both sources here.
# community/wiki/a-sweep-that-finds-a-second-defect-must-move-the-harness-to-it.md
_logs_lines_envelope() {   # <name> <source> <captured-text>
  local n="$1" src="$2" text="$3"
  if [[ -n "$text" ]]; then
    jq -Rn --arg n "$n" --arg s "$src" \
      '{ok:true, data:{name:$n, source:$s, lines:[inputs]}}' <<<"$text"
  else
    jq -n --arg n "$n" --arg s "$src" \
      '{ok:true, data:{name:$n, source:$s, lines:[]}}'
  fi
}

# DIVE-7652: one frame of the agent's OWN terminal window, with its colours, for
# the app's "What it's doing" > Screen view (polled about once a second).
#
# CAPTURE, NEVER ATTACH. `5dive wall` attaches (`tmux attach -r`), and under
# `window-size latest` every attached client RESIZES the agent's session: a phone
# attaching through the in-app terminal would squeeze the live agent to ~45
# columns while it works, and a writable attach is one stray key from a Ctrl-C
# into the unit. `capture-pane` is no client at all: nothing to resize, no input
# path. `-e` keeps the SGR colours; no `-S`, so it is exactly the visible grid
# (on a TUI seat that is the screen, wiki
# a-pane-capture-is-a-screenshot-on-a-tui-seat-and-a-transcript-on-a-plain-one).
#
# ROOT ONLY (require_root in cmd_logs): the screen of a working seat shows
# whatever it is working on, so it is the owner's (and an admin seat's) view,
# the same people who can read its journal. The exec tunnel runs as root.
_logs_screen() {   # <name>
  local n="$1" u="agent-$1" geo frame cols rows
  geo=$(sudo -n -u "$u" tmux display-message -p -t "$u" '#{pane_width} #{pane_height}' 2>/dev/null) \
    || fail "$E_NOT_RUNNING" "tmux session '$u' not found (is the agent running?)"
  read -r cols rows <<<"$geo"
  [[ "$cols" =~ ^[0-9]+$ && "$rows" =~ ^[0-9]+$ ]] \
    || fail "$E_NOT_RUNNING" "tmux session '$u' did not report its size (is the agent running?)"
  frame=$(sudo -n -u "$u" tmux capture-pane -p -e -t "$u" 2>/dev/null) \
    || fail "$E_NOT_RUNNING" "tmux session '$u' not found (is the agent running?)"
  if (( JSON_MODE )); then
    if [[ -n "$frame" ]]; then
      jq -Rn --arg n "$n" --argjson c "$cols" --argjson r "$rows" \
        '{ok:true, data:{name:$n, source:"screen", cols:$c, rows:$r, lines:[inputs]}}' <<<"$frame"
    else
      jq -n --arg n "$n" --argjson c "$cols" --argjson r "$rows" \
        '{ok:true, data:{name:$n, source:"screen", cols:$c, rows:$r, lines:[]}}'
    fi
  else
    printf '%s\n' "$frame"
  fi
}

# journalctl for the agent's unit, or a tmux scrollback capture with --tmux.
# --follow streams until the caller hangs up; in the /agents/exec path the
# shelld timeout caps this, so the dashboard should prefer the WS session for
# true follow.
#
# JSON output:
#   --tmux     -> {ok:true, data:{name, source:"tmux",    lines:[...]}}
#   --screen   -> {ok:true, data:{name, source:"screen", cols, rows, lines:[...]}}
#   default    -> {ok:true, data:{name, source:"journal", lines:[...]}}
#   --follow   -> NDJSON, one {line:"..."} per event on stdout. (Not wrapped
#                 in an envelope because it is an unbounded stream; consumers
#                 watch exit code for the envelope-less failure signal.)
cmd_logs() {
  local name="" follow=0 lines=200 tmux_mode=0 screen_mode=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --follow|-f) follow=1 ;;
      --lines=*)   lines="${1#--lines=}" ;;
      --tmux)      tmux_mode=1 ;;
      --screen)    screen_mode=1 ;;
      -*)          fail "$E_USAGE" "unknown flag: $1" ;;
      *)           [[ -z "$name" ]] && name="$1" || fail "$E_USAGE" "extra arg: $1" ;;
    esac
    shift
  done
  [[ -n "$name" ]] || fail "$E_USAGE" "usage: 5dive agent logs <name> [--follow] [--lines=N] [--tmux|--screen]"
  [[ "$lines" =~ ^[0-9]+$ ]] || fail "$E_VALIDATION" "invalid --lines (must be a positive integer)"
  if (( screen_mode )); then
    (( follow || tmux_mode )) && fail "$E_USAGE" "--screen is one frame of the agent's window: it takes no --follow or --tmux (the app polls it)"
    require_root
    require_agent "$name"
    _logs_screen "$name"
    return 0
  fi
  require_agent "$name"

  if (( tmux_mode )); then
    local capture
    capture=$(sudo -u "agent-${name}" tmux capture-pane -t "agent-${name}" -p -S "-${lines}" 2>/dev/null) \
      || fail "$E_NOT_RUNNING" "tmux session 'agent-${name}' not found (is the agent running?)"
    if (( JSON_MODE )); then
      _logs_lines_envelope "$name" tmux "$capture"
    else
      printf '%s\n' "$capture"
    fi
    return 0
  fi

  local args=(-u "5dive-agent@${name}.service" --no-pager -n "$lines")
  (( follow )) && args+=(-f)

  # DIVE-2792, the second instance the case-block sweep turned up. `agent logs`
  # is a PASSTHROUGH over journalctl exactly as `gh` is over gh, and it had both
  # halves of the defect:
  #
  #   text mode  — journalctl was the last statement, so a legitimate non-zero
  #                (no journal access, unit never existed) left the process with
  #                that status and NOTHING had called mark_reported. The EXIT
  #                backstop then overwrote journalctl's own message with "this is
  #                a bug in the CLI ... its effect is UNKNOWN" — for a READ that
  #                had already printed its reason.
  #   JSON mode  — `journalctl | jq` reports JQ's status, so the same failure
  #                exited 0 with an {ok:true} envelope holding zero lines. The
  #                opposite lie, and the more expensive one.
  #
  # So: capture journalctl's own status through PIPESTATUS, say whose status it
  # is, and claim the report so the generic banner stays for real CLI defects.
  local jrc=0
  if (( JSON_MODE )); then
    if (( follow )); then
      # NDJSON stream; no envelope. Each line becomes one JSON object.
      journalctl "${args[@]}" | jq -Rc '{line: .}'
      jrc=${PIPESTATUS[0]}
    else
      # Buffered, not piped: the envelope is only correct if the read SUCCEEDED,
      # so the status has to be known before anything is printed. Piping emitted
      # {ok:true} first and left no way to take it back.
      local jout=""
      jout=$(journalctl "${args[@]}") || jrc=$?
      (( jrc == 0 )) && _logs_lines_envelope "$name" journal "$jout"
    fi
  else
    journalctl "${args[@]}" || jrc=$?
  fi
  (( jrc == 0 )) && return 0
  mark_reported
  echo "[5dive agent logs] journalctl exited ${jrc} — that is journalctl's OWN exit status, not a 5dive failure. Its message is above; 5dive resolved the unit and ran the read to completion." >&2
  if (( JSON_MODE )); then
    jq -cn --argjson c "$jrc" \
      --arg m "journalctl exited ${jrc}. This is the wrapped journalctl's own exit status, passed through verbatim — 5dive did not itself fail. Read journalctl's stderr for the reason." \
      '{ok:false, error:{code:$c, class:"passthrough", message:$m}}' 2>/dev/null || true
  fi
  return "$jrc"
}

# Sender-side group mirror for inter-agent traffic. Posts "@<receiver>\n<body>"
# into the SENDER's Telegram group via the SENDER's own bot, so the operator
# sees agent-to-agent messages under the correct sender identity — canonical
# group "call" style (each bot addresses the @recipient).
#
# This lives in the CLI rather than a hook on purpose: here we have the fully
# expanded message body. The old sender-side PreToolUse Bash mirror only saw
# the pre-expansion command string and choked on heredoc bodies
# (`"$(cat <<EOF…EOF)"`), which is why it was moved receiver-side. Doing it in
# the command itself sidesteps that entirely.
#
# Best-effort and self-gating: returns 0 (never blocks/fails the send) when not
# invoked by an agent, when the sender has no bot token, or when no group is
# configured. The receiver's reply rides the same path — when the receiver
# answers via `5dive agent send <original-sender>`, that call posts the reply
# payload under the receiver's bot, completing the two-sided "call" view.
mirror_interagent_outbound() {
  local receiver="$1" body="$2"

  # Only a real agent (SUDO_USER=agent-<x>) has a bot identity to post under.
  local invoker="${SUDO_USER:-}"
  [[ -n "$invoker" && "$invoker" == agent-* ]] || return 0
  local invoker_name="${invoker#agent-}"

  local token_file="${CONNECTORS_DIR}/telegram-${invoker_name}.env"
  [[ -r "$token_file" ]] || return 0
  local token
  token=$(sed -n 's/^TELEGRAM_BOT_TOKEN=//p' "$token_file" | head -1)
  [[ -n "$token" ]] || return 0

  # access.json lives under ~/.<type>/channels/telegram/ — resolve the
  # invoker's type so codex/grok agents mirror too, not just claude. Bail
  # quietly for token-only types (openclaw/hermes) with no access.json.
  local reg
  reg=$(registry_read)
  local invoker_type
  invoker_type=$(jq -r --arg n "$invoker_name" '.agents[$n].type // empty' <<<"$reg" 2>/dev/null)
  local access_dir
  access_dir=$(_tg_access_state_dir "$invoker" "$invoker_type") || return 0
  local access_file="${access_dir}/access.json"
  [[ -r "$access_file" ]] || return 0
  local group_chat_id
  group_chat_id=$(jq -r '(.groups // {}) | keys | .[0] // empty' "$access_file" 2>/dev/null)
  [[ -n "$group_chat_id" ]] || return 0

  # Optional forum-topic routing: if the group entry carries a
  # message_thread_id, post into that topic (e.g. a dedicated "#5dive" thread)
  # instead of the supergroup's General channel.
  local thread_id
  thread_id=$(jq -r --arg g "$group_chat_id" '.groups[$g].message_thread_id // empty' "$access_file" 2>/dev/null)

  # DIVE-195 intercom: if a fleet intercom topic is set and this agent belongs to
  # that group, consolidate inter-agent chatter into the intercom topic —
  # overriding the first-sorted group picked above (an agent can be in several
  # groups, including stale ones, so don't rely on keys[0] matching). Single
  # source of truth = registry .intercomTopic {threadId, chatId}.
  local intercom_chat intercom_thread
  intercom_chat=$(jq -r '.intercomTopic.chatId // empty' <<<"$reg" 2>/dev/null)
  intercom_thread=$(jq -r '.intercomTopic.threadId // empty' <<<"$reg" 2>/dev/null)
  if [[ -n "$intercom_thread" ]] && \
     jq -e --arg g "$intercom_chat" '(.groups // {}) | has($g)' "$access_file" >/dev/null 2>&1; then
    group_chat_id="$intercom_chat"
    thread_id="$intercom_thread"
  fi

  local trimmed
  trimmed=$(printf '%s' "$body" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
  [[ -n "$trimmed" ]] || return 0

  # Resolve the receiver's @botUsername for a tappable mention; fall back to
  # the bare agent name if the registry has no cached username.
  local bot to_label
  bot=$(jq -r --arg n "$receiver" '.agents[$n].botUsername // empty' <<<"$reg" 2>/dev/null)
  if [[ -n "$bot" ]]; then to_label="@${bot}"; else to_label="@${receiver}"; fi

  # DIVE-195: shared-bot (send-only) agents all post under ONE bot identity, so
  # the intercom can't tell who sent it. Prepend the sender's name for those.
  # Personal-bot agents post under their own bot (name + avatar), so leave clean.
  if grep -q '^TELEGRAM_SEND_ONLY=1' "$token_file" 2>/dev/null; then
    to_label="${invoker_name} to ${to_label}"
  fi

  local max_chars="${MIRROR_MAX_BODY_CHARS:-800}"
  # MIRROR_CHUNKS: how many messages a long mirror may span (each up to
  # max_chars). Default 1 = the original single-message crop. When a body
  # overflows, chunks 2..N are labelled "(cont. i/N)" so the group reads as
  # one continued message; only what exceeds the LAST chunk is cropped with
  # the (+N chars) counter, so the flood ceiling stays bounded at
  # max_chunks * max_chars regardless of how much an agent pastes.
  local max_chunks="${MIRROR_CHUNKS:-1}"
  [[ "$max_chunks" =~ ^[0-9]+$ ]] && (( max_chunks >= 1 )) || max_chunks=1
  if (( ${#trimmed} <= max_chars )); then
    _mirror_post "$token" "$group_chat_id" "$thread_id" \
      "$(printf '%s\n%s' "$to_label" "$trimmed")" "$access_file"
  else
    local _total=${#trimmed} _off=0 _idx=1 _chunk _label _overflow _nchunks
    # DIVE-2265: a zero/negative width slices an EMPTY chunk, so _off never
    # advances. The loop still terminates (_idx increments regardless), but it
    # posts max_chunks BLANK messages to the group. Nothing is deliverable under
    # that config, so deliver nothing rather than a wall of empties.
    if (( max_chars <= 0 )); then
      printf 'mirror: MIRROR_MAX_BODY_CHARS=%s is not a usable width — nothing mirrored\n' \
        "$max_chars" >&2
      return 0
    fi
    # DIVE-2265: the denominator must be the number of chunks this body ACTUALLY
    # produces, not the configured ceiling. With MIRROR_CHUNKS=5 and a 2-chunk
    # body the old label read "(cont. 2/5)" and the reader waited for a third
    # part that never arrives. It is constant for the whole message, so compute
    # it ONCE here — computing it inside the loop is what invites the
    # per-iteration mistake this is fixing.
    _nchunks=$(( (_total + max_chars - 1) / max_chars ))
    (( _nchunks > max_chunks )) && _nchunks=$max_chunks
    while (( _off < _total && _idx <= max_chunks )); do
      _chunk="${trimmed:$_off:$max_chars}"
      _off=$(( _off + ${#_chunk} ))
      _label="$to_label"
      (( _idx > 1 )) && _label="${to_label} (cont. ${_idx}/${_nchunks})"
      _overflow=""
      if (( _idx == max_chunks && _off < _total )); then
        _overflow=" (+$(( _total - _off )) chars)"
      fi
      _mirror_post "$token" "$group_chat_id" "$thread_id" \
        "$(printf '%s\n%s%s' "$_label" "$_chunk" "$_overflow")" "$access_file"
      _idx=$(( _idx + 1 ))
    done
  fi
}

# Result globals consumed by load-bearing callers such as task gate delivery.
# _mirror_post remains best-effort/return-0 for its many historical callers, but
# these fields make the Bot API acknowledgement observable instead of treating a
# curl exit (or an empty response) as delivery. DIVE-1490.
MIRROR_POST_DELIVERED=0
MIRROR_POST_MESSAGE_ID=""
MIRROR_POST_CHAT=""
MIRROR_POST_ERROR=""

# POST a mirror message, threading into message_thread_id when set. Auto-follows
# a group→supergroup migration: once a group is upgraded (which is also how it
# gains forum topics), Telegram rejects sends to the old basic-group id with
# parameters.migrate_to_chat_id. On that error we rewrite the stored group id
# and retry once against the new supergroup id, so the mirror self-heals instead
# of silently dying. Best-effort throughout — a mirror post is never load-bearing.
_mirror_post() {
  # DIVE-4412: <text_plain> is the SAME message rendered as if no keyboard had
  # been computed — it carries the numbered option list, the "✅ Recommended"
  # line and the on-box answer line that the renderer suppresses whenever the
  # buttons would have said the same words. It is used ONLY on the keyboard-less
  # retry below. Callers that pass nothing keep today's behaviour exactly (the
  # retry re-sends `text`), so the a2a/mirror call sites are untouched.
  local token="$1" chat="$2" thread="$3" text="$4" access_file="$5" reply_markup="${6:-}" text_plain="${7:-}"
  MIRROR_POST_DELIVERED=0
  MIRROR_POST_MESSAGE_ID=""
  MIRROR_POST_CHAT="$chat"
  MIRROR_POST_ERROR=""

  local resp ok mid
  # A transport failure is an ordinary negative delivery receipt, not a reason
  # to trip the caller's `set -e`. Preserve any response body curl produced,
  # then let the structured receipt/fallback path below handle the miss.
  resp=$(_mirror_send "$token" "$chat" "$thread" "$text" "$reply_markup") || resp="${resp:-}"
  ok=$(jq -r '.ok // false' <<<"$resp" 2>/dev/null) || ok=false
  if [[ "$ok" == "true" ]]; then
    mid=$(jq -r '.result.message_id // empty' <<<"$resp" 2>/dev/null) || mid=""
    if [[ -n "$mid" ]]; then
      MIRROR_POST_DELIVERED=1 MIRROR_POST_MESSAGE_ID="$mid"
      return 0
    fi
    ok=false
    MIRROR_POST_ERROR="Bot API returned ok:true without message_id"
  fi

  local new_chat
  new_chat=$(jq -r '.parameters.migrate_to_chat_id // empty' <<<"$resp" 2>/dev/null)
  if [[ -n "$new_chat" && "$new_chat" != "$chat" ]]; then
    _mirror_follow_migration "$access_file" "$chat" "$new_chat"
    chat="$new_chat" MIRROR_POST_CHAT="$new_chat"
    resp=$(_mirror_send "$token" "$chat" "$thread" "$text" "$reply_markup") || resp="${resp:-}"
    ok=$(jq -r '.ok // false' <<<"$resp" 2>/dev/null) || ok=false
    if [[ "$ok" == "true" ]]; then
      mid=$(jq -r '.result.message_id // empty' <<<"$resp" 2>/dev/null) || mid=""
      if [[ -n "$mid" ]]; then
        MIRROR_POST_DELIVERED=1 MIRROR_POST_MESSAGE_ID="$mid"
        return 0
      fi
      ok=false
      MIRROR_POST_ERROR="Bot API returned ok:true without message_id"
    fi
  fi

  # DIVE-117: the send failed for a non-migration reason. A button-bearing send
  # can be rejected for the keyboard alone (a reply_markup Telegram dislikes)
  # while the plain text would deliver. The text alert is load-bearing
  # (DIVE-105), so retry once WITHOUT the keyboard — the ping must never be lost
  # to a button problem.
  # DIVE-1338: the retry above USED to swallow the error resp, so a human got a
  # no-button ping and we never learned WHY Telegram rejected the keyboard (this
  # is lodar's recurring DIVE-1320 no-button, systemic across every gate whose
  # keyboard-send is rejected). Before the fallback, capture the actual rejection
  # (error_code + description) so the reason is finally visible and STEP 2 can
  # root-cause it. Only log when a keyboard was in play — a plain-text failure is
  # a different (delivery) problem, not a button one.
  if [[ -n "$reply_markup" ]]; then
    _mirror_log_button_reject "$chat" "$thread" "$reply_markup" "$resp"
    # DIVE-4412: the retry that drops the keyboard must NOT re-send text that was
    # written on the assumption the keyboard would land. A decision gate rendered
    # its options and its recommendation into the buttons alone (DIVE-3661's
    # no-duplicate rule keys on the COMPUTED markup, not the DELIVERED one), so
    # the old retry handed the human an open question with nothing to choose
    # from. Send the keyboard-less variant when the caller supplied one.
    # DIVE-9971: the plain variant is not HTML: send it with parse_mode off, so a
    # name holding "<" cannot fail the one retry that must land.
    if [[ -n "$text_plain" ]]; then
      resp=$(FIVEDIVE_NOTIFY_HTML=0 _mirror_send "$token" "$chat" "$thread" "$text_plain" "") || resp="${resp:-}"
    else
      resp=$(_mirror_send "$token" "$chat" "$thread" "$text" "") || resp="${resp:-}"
    fi
    ok=$(jq -r '.ok // false' <<<"$resp" 2>/dev/null) || ok=false
    if [[ "$ok" == "true" ]]; then
      mid=$(jq -r '.result.message_id // empty' <<<"$resp" 2>/dev/null) || mid=""
      if [[ -n "$mid" ]]; then
        MIRROR_POST_DELIVERED=1 MIRROR_POST_MESSAGE_ID="$mid"
        return 0
      fi
      ok=false
      MIRROR_POST_ERROR="Bot API returned ok:true without message_id"
    fi
  fi

  if [[ -n "$MIRROR_POST_ERROR" ]]; then
    :
  elif [[ -n "$resp" ]]; then
    MIRROR_POST_ERROR=$(jq -r '
      "error_code=" + ((.error_code // "?")|tostring) +
      " description=" + ((.description // "unknown Bot API rejection")|tostring)
    ' <<<"$resp" 2>/dev/null) || MIRROR_POST_ERROR="malformed Bot API response"
  else
    MIRROR_POST_ERROR="transport failure: empty Bot API response"
  fi
  return 0
}

# DIVE-1338: emit ONE diagnostic line when a button-bearing gate ping is rejected
# by Telegram, so the swallowed reply_markup rejection is finally observable. We
# record error_code + description (the two fields Telegram returns on a 400) plus
# the reply_markup byte-length (the prime suspect for the 64-byte callback_data /
# oversized-keyboard classes of rejection) and the chat/thread it targeted. Best-
# effort and totally silent on failure: this runs on the gate-notify path AFTER
# the DB UPDATE already committed, so it must never fail the caller.
# DIVE-1344/1345: writes to the group-writable /var/log/5dive/notify subdir
# (audit_init ensures it 2770). The gate mirror fires AS THE AGENT (group claude,
# NOT root), so the old parent-dir write (2750) ALWAYS failed and the line was
# lost to the stderr fallback — the file was never created. Falls back to stderr
# on a CLI-only / OSS box where the dir isn't provisioned.
_mirror_log_button_reject() {
  local chat="$1" thread="$2" reply_markup="$3" resp="$4"
  local ec desc
  ec=$(jq -r '.error_code // "?"' <<<"$resp" 2>/dev/null) || ec="?"
  desc=$(jq -r '.description // "?"' <<<"$resp" 2>/dev/null) || desc="?"
  local line
  line=$(printf 'gate-button-reject chat=%s thread=%s rm_bytes=%s error_code=%s description=%q' \
           "$chat" "${thread:-none}" "${#reply_markup}" "$ec" "$desc")
  local logf="/var/log/5dive/notify/gate-notify.log"
  # umask 0002 so a freshly created file is group-writable (664) and EVERY agent
  # (all group claude) can append, not just its creator; chmod g+w best-effort
  # upgrades a 644 file a prior root-context write may have left behind.
  if ( umask 0002; : >>"$logf" ) 2>/dev/null; then
    chmod g+w "$logf" 2>/dev/null || true
    printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo '?')" "$line" >>"$logf" 2>/dev/null || true
  else
    printf '[5dive] %s\n' "$line" >&2 2>/dev/null || true
  fi
}

# Optional 5th arg reply_markup: a Telegram inline_keyboard JSON string. When
# present it's attached so the message carries tap buttons (DIVE-117). Empty =
# a plain text send (unchanged). Built as an arg array so thread + reply_markup
# compose without duplicating the curl call.
_mirror_send() {
  local token="$1" chat="$2" thread="$3" text="$4" reply_markup="${5:-}"
  # DIVE-1500: physical dry-run guard. Every owner/gate/mirror notify funnels
  # through this one POST, so honoring FIVEDIVE_NOTIFY_DRYRUN here makes a
  # fixture harness UNABLE to reach a paired human even on paths its stubs
  # miss (a 2026-07-19 render test DM'd the real owner through the live
  # connector token). Logs the would-be payload (never the token) and emits a
  # synthetic ok so delivery receipts/stamping still exercise downstream logic.
  if [[ -n "${FIVEDIVE_NOTIFY_DRYRUN:-}" && "${FIVEDIVE_NOTIFY_DRYRUN}" != "0" ]]; then
    local dry_line
    dry_line=$(printf 'notify-dryrun chat=%s thread=%s markup=%s silent=%s text=%q' \
      "$chat" "${thread:-none}" "$([[ -n "$reply_markup" ]] && echo yes || echo no)" \
      "$([[ -n "${FIVEDIVE_NOTIFY_SILENT:-}" && "${FIVEDIVE_NOTIFY_SILENT}" != "0" ]] && echo yes || echo no)" "$text")
    if [[ -n "${FIVEDIVE_NOTIFY_DRYRUN_LOG:-}" ]]; then
      printf '%s\n' "$dry_line" >>"$FIVEDIVE_NOTIFY_DRYRUN_LOG" 2>/dev/null || true
    fi
    printf '%s\n' "$dry_line" >&2 || true
    printf '%s' '{"ok":true,"dry_run":true,"result":{"message_id":0}}'
    return 0
  fi
  # DIVE-7128: the text and the keyboard reach curl from 0600 files, never argv.
  # Any seat can read another process's argv (/proc/<pid>/cmdline), and a secret
  # gate's alert sent on the root side carries a one-time link the seat that
  # filed it must not see. A file mktemp cannot make falls back to argv.
  local tf="" mf="" rc=0
  tf=$(mktemp "${TMPDIR:-/tmp}/5dive-send.XXXXXX" 2>/dev/null) && printf '%s' "$text" >"$tf" 2>/dev/null || tf=""
  local args=(--data-urlencode "chat_id=${chat}")
  if [[ -n "$tf" ]]; then args+=(--data-urlencode "text@${tf}"); else args+=(--data-urlencode "text=${text}"); fi
  [[ -n "$thread" ]] && args+=(--data-urlencode "message_thread_id=${thread}")
  if [[ -n "$reply_markup" ]]; then
    mf=$(mktemp "${TMPDIR:-/tmp}/5dive-send.XXXXXX" 2>/dev/null) && printf '%s' "$reply_markup" >"$mf" 2>/dev/null || mf=""
    if [[ -n "$mf" ]]; then args+=(--data-urlencode "reply_markup@${mf}"); else args+=(--data-urlencode "reply_markup=${reply_markup}"); fi
  fi
  # DIVE-2712: opt-in SILENT delivery. Set by the /inbox digest for every message
  # after the first, so N gates cost the human ONE buzz and N readable messages
  # instead of N buzzes. Deliberately an env var rather than a 5th positional:
  # this is the single POST every owner/gate/mirror notify funnels through, and
  # widening four call signatures across the notify rail to carry a UX flag is a
  # bigger change than the feature. Default-empty, so every existing caller is
  # byte-identical on the wire.
  [[ -n "${FIVEDIVE_NOTIFY_SILENT:-}" && "${FIVEDIVE_NOTIFY_SILENT}" != "0" ]] \
    && args+=(--data-urlencode "disable_notification=true")
  # DIVE-9971: opt-in HTML, same shape as SILENT. Every other send stays plain
  # text (a gate's words may hold a bare "<"). Set ONLY by a caller whose text is
  # built escaped (the knock cards); its keyboard-less retry below drops it,
  # since that variant is plain text. Without it the knock card's <b>name</b>
  # reached the owner as literal tags (lodar, 2026-12-04, via the gate notifier).
  [[ "${FIVEDIVE_NOTIFY_HTML:-0}" == 1 ]] && args+=(--data-urlencode "parse_mode=HTML")
  # Bounded so a hung/slow Telegram API can't wedge the FOREGROUND callers
  # (task_need_notify runs this after the gate UPDATE has already committed;
  # mirror_interagent_outbound likewise). --connect-timeout caps the TCP/TLS
  # handshake, --max-time the whole request (DIVE-115).
  curl -s --connect-timeout 5 --max-time 10 -X POST "https://api.telegram.org/bot${token}/sendMessage" "${args[@]}" 2>/dev/null || rc=$?
  rm -f ${tf:+"$tf"} ${mf:+"$mf"} 2>/dev/null
  return $rc
}

# _mirror_edit_markup — DIVE-2410: change (by default REMOVE) the inline keyboard
# on a message that was ALREADY delivered. Sibling of _mirror_send, deliberately
# next to it and under the SAME dry-run guard, because an edit lands in the same
# human's chat a send does: a fixture harness that can edit a real message can
# rewrite a real conversation, which is the DIVE-1500 risk shape verbatim.
# Bot API: editMessageReplyMarkup with reply_markup OMITTED removes the keyboard.
#
# Two Bot API refusals are BENIGN here and callers must not read them as breakage:
# "message is not modified" (the keyboard is already gone — the desired end state)
# and "message to edit not found" (deleted, or older than Telegram will let a bot
# edit). Both mean the button can no longer be tapped, which is the whole point.
_mirror_edit_markup() { # <token> <chat> <message_id> [reply_markup]
  local token="$1" chat="$2" mid="$3" reply_markup="${4:-}"
  if [[ -n "${FIVEDIVE_NOTIFY_DRYRUN:-}" && "${FIVEDIVE_NOTIFY_DRYRUN}" != "0" ]]; then
    local dry_line
    dry_line=$(printf 'notify-dryrun edit_markup chat=%s message_id=%s markup=%s' \
      "$chat" "$mid" "$([[ -n "$reply_markup" ]] && echo replace || echo strip)")
    if [[ -n "${FIVEDIVE_NOTIFY_DRYRUN_LOG:-}" ]]; then
      printf '%s\n' "$dry_line" >>"$FIVEDIVE_NOTIFY_DRYRUN_LOG" 2>/dev/null || true
    fi
    printf '%s\n' "$dry_line" >&2 || true
    printf '%s' '{"ok":true,"dry_run":true}'
    return 0
  fi
  local args=(--data-urlencode "chat_id=${chat}" --data-urlencode "message_id=${mid}")
  [[ -n "$reply_markup" ]] && args+=(--data-urlencode "reply_markup=${reply_markup}")
  curl -s --connect-timeout 5 --max-time 10 -X POST \
    "https://api.telegram.org/bot${token}/editMessageReplyMarkup" "${args[@]}" 2>/dev/null
}

# DIVE-3228 — delete a card outright. Same dry-run guard as the two edits beside
# it, for the same DIVE-1500 reason: a fixture harness that can delete a real
# message can destroy a real conversation, which is strictly worse than editing
# one.
#
# Telegram lets a bot delete its OWN message for 48h. Past that, and in a few chat
# types, it refuses — the caller falls back to a visible strike rather than
# treating the refusal as done. Two refusals are the DESIRED end state reached
# without us and callers must read them as success, not breakage:
# "message to delete not found" (already gone, incl. a repeat retire pass — DIVE-2272
# alone ran three over one message) and an already-deleted id.
_mirror_delete_message() { # <token> <chat> <message_id>
  local token="$1" chat="$2" mid="$3"
  if [[ -n "${FIVEDIVE_NOTIFY_DRYRUN:-}" && "${FIVEDIVE_NOTIFY_DRYRUN}" != "0" ]]; then
    local dry_line
    dry_line=$(printf 'notify-dryrun delete_message chat=%s message_id=%s' "$chat" "$mid")
    if [[ -n "${FIVEDIVE_NOTIFY_DRYRUN_LOG:-}" ]]; then
      printf '%s\n' "$dry_line" >>"$FIVEDIVE_NOTIFY_DRYRUN_LOG" 2>/dev/null || true
    fi
    printf '%s\n' "$dry_line" >&2 || true
    printf '%s' '{"ok":true,"dry_run":true}'
    return 0
  fi
  curl -s --connect-timeout 5 --max-time 10 -X POST \
    "https://api.telegram.org/bot${token}/deleteMessage" \
    --data-urlencode "chat_id=${chat}" --data-urlencode "message_id=${mid}" 2>/dev/null
}

# DIVE-3228 — rewrite a card's TEXT. Two callers, both needing the text to change
# and not just the keyboard:
#   * the live card tracking its row (state changed, same underlying ask), and
#   * the strike, when a human answered or when Telegram refused the delete.
# reply_markup is OMITTED on purpose: editMessageText without it drops the inline
# keyboard in the same call, so a struck card cannot keep a tappable button.
#
# "message is not modified" means the text we are writing is already there. That
# is the end state, but it is NOT free of meaning to the caller — see the DIVE-3228
# classification in _task_gate_card_apply, which reports anything that could leave
# a live-LOOKING card and only calls a row ok when the card is provably settled.
_mirror_edit_text() { # <token> <chat> <message_id> <text>
  local token="$1" chat="$2" mid="$3" text="$4"
  if [[ -n "${FIVEDIVE_NOTIFY_DRYRUN:-}" && "${FIVEDIVE_NOTIFY_DRYRUN}" != "0" ]]; then
    local dry_line
    dry_line=$(printf 'notify-dryrun edit_text chat=%s message_id=%s bytes=%s' \
      "$chat" "$mid" "${#text}")
    if [[ -n "${FIVEDIVE_NOTIFY_DRYRUN_LOG:-}" ]]; then
      printf '%s\n' "$dry_line" >>"$FIVEDIVE_NOTIFY_DRYRUN_LOG" 2>/dev/null || true
    fi
    printf '%s\n' "$dry_line" >&2 || true
    printf '%s' '{"ok":true,"dry_run":true}'
    return 0
  fi
  curl -s --connect-timeout 5 --max-time 10 -X POST \
    "https://api.telegram.org/bot${token}/editMessageText" \
    --data-urlencode "chat_id=${chat}" --data-urlencode "message_id=${mid}" \
    --data-urlencode "text=${text}" 2>/dev/null
}

# Rename a migrated group's key (old→new) in access.json, preserving the policy
# value (incl. message_thread_id) and the file's owner/mode. Runs as root (the
# mirror only fires under sudo), so chowning back to the agent owner is required
# — otherwise the plugin, running as the agent user, could no longer write it.
_mirror_follow_migration() {
  local access_file="$1" old="$2" new="$3"
  local tmp="${access_file}.migrate.$$" owner
  owner=$(stat -c '%U:%G' "$access_file" 2>/dev/null)
  jq --arg o "$old" --arg n "$new" '
    if (.groups // {}) | has($o)
    then (.groups[$n] = .groups[$o]) | del(.groups[$o])
    else . end
  ' "$access_file" > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 0; }
  [[ -n "$owner" ]] && chown "$owner" "$tmp" 2>/dev/null
  chmod 600 "$tmp" 2>/dev/null
  mv "$tmp" "$access_file" 2>/dev/null || rm -f "$tmp" 2>/dev/null
}

# Wait until the agent's TUI has rendered its input prompt and can actually
# receive keystrokes. A freshly (re)started agent takes ~15-30s to boot Claude
# + its plugins/MCP servers; a send-keys before the input box exists is
# silently dropped and the message is LOST (the recurring "my ping never
# arrived after a restart" bug). We poll the pane for the prompt marker "❯",
# which Claude renders once the input box is up (present whether idle OR
# mid-generation — Claude queues typed input — so we don't needlessly block on
# a busy agent). Best-effort + bounded: returns 0 as soon as it's ready, 1 on
# timeout (caller still sends — better to try than to hang forever, and TUIs
# that never draw the marker shouldn't wedge inter-agent sends).
#
# DIVE-348: "❯" is CLAUDE's marker. antigravity (agy) never renders it, so the
# old grep always timed out for agy → a needless 45s wait per send AND a false
# "input prompt not detected — best-effort (may be lost)" warning, even though
# the send actually landed (marketing hit this). antigravity's input box shows
# "? for shortcuts" (idle) or "esc to cancel" (mid-turn) in its footer — both
# appear ONLY once the box is rendered, so they're safe ready-signals. The
# markers are TUI-specific and don't collide (claude never shows the antigravity
# footer; antigravity never shows ❯), so OR-ing them needs no type plumbing and
# can't false-positive across types.
#
# DIVE-1528: CODEX's composer marker "›" (U+203A, its "gpt-… · <cwd>" status
# footer accompanies the same box) was in _hb_idle_marker (DIVE-1211) — whose
# comment even says it "Mirrors wait_agent_input_ready" — but was NEVER added
# HERE, so every send to an IDLE codex agent (andy) timed out at 45s and printed
# the false "input prompt not detected — best-effort (may be lost)" warning, and
# inject_and_submit then ran against a pane it wrongly treated as mid-boot. Add
# "›" so codex is detected like every other TUI. Collision-free (only codex draws
# "›"; claude "❯"; antigravity its footer), so it stays type-agnostic. Keep this
# set in lockstep with _hb_idle_marker (cmd_heartbeat.sh) — they must not drift.
# devin does NOT get a glyph. Its composer is ❭ (U+276D), two codepoints from
# claude's ❯ (U+276F) and near-identical in most fonts — but worse, devin uses
# the SAME glyph for menu selections, so its workspace-trust dialog reads
# '❭ 1 Yes, trust <path>'. A glyph match there would report a credential/menu
# prompt as a chat composer and type into it — the gh#214 failure from the
# other end. Its composer placeholders are matched instead: 'Ask Devin' when
# idle, 'Guide Devin' mid-turn. Both are prose, so no codepoint collision is
# possible and a menu row cannot match. Fixtures: heartbeat_idle_marker_unit.
# The marker set lives in one PURE predicate (_agent_pane_input_ready) so it can
# be unit-tested against real pane samples with NO tmux — and a future TUI's
# marker is added in exactly one place. The readiness set is a SUPERSET of the
# _hb_idle_marker table (it also tolerates the mid-turn "esc to cancel", which a
# readiness — not idle — probe accepts); heartbeat_idle_marker_unit.sh asserts
# every idle marker is also a readiness marker, so the two can never drift again.
_agent_pane_input_ready() {
  grep -qE '❯|›|Ask Devin|Guide Devin|\? for shortcuts|esc to cancel' <<<"${1:-}"
}
# DIVE-2277: the types whose prompt is DETECTABLE — exactly the types with a marker
# in _agent_pane_input_ready above. KEEP IN LOCKSTEP with that predicate.
#
# WHY A LIST AND NOT ANOTHER MARKER. opencode and pi present no detectable prompt at
# all, so the poll below could never succeed for them: it ran the full 45s, returned 1,
# and the caller sent anyway. The wait was PROVABLY DEAD TIME — same send, 45s later,
# plus a false "input prompt not detected" warning. Measured on the council-demo box:
# 49s per send to root(opencode)/dario(pi) against 2-3s to a grok control doing the
# identical operation, deterministic across trials.
#
# Adding a third marker was the obvious move and is the wrong one. DIVE-348 added
# antigravity's footer, DIVE-1528 added codex's "›" — each fixed one harness and left
# the next one to pay 45s until somebody noticed. opencode and pi are the third and
# fourth. This inverts the default instead: a type we cannot detect does not wait.
# A NEW harness type therefore costs nothing by default, and the tax cannot silently
# reappear on harness number five.
# GROK IS VERIFIED, NOT INFERRED (olivia's review, DIVE-2277). It was first added
# here on timing alone (2-3s control vs 49s), which is weak — and _hb_idle_marker in
# cmd_heartbeat.sh appears to contradict it, returning EMPTY for grok with the comment
# "grok/opencode/unknown: byte-stability alone". Settled against a live pane on the
# council-demo box 2026-07-29: agent-creative (grok) renders U+276F "â¯" in its
# composer (2 occurrences) and _agent_pane_input_ready MATCHES that pane.
#
# The two tables are NOT in conflict; they answer different questions. This set asks
# "can we ever detect an input prompt" — grok: yes. _hb_idle_marker asks "is there a
# reliable AT-REST idle glyph" — a stricter bar grok has not been verified against.
# Leave _hb_idle_marker alone; a marker that is present in the composer is not thereby
# proven to be a trustworthy at-rest signal.
declare -gA _AGENT_PROMPT_DETECTABLE=(
  [claude]=1 [codex]=1 [devin]=1 [antigravity]=1 [grok]=1
)

# DIVE-2385 (iteration 2) — extracted verbatim out of wait_agent_input_ready so the
# WAKE path can tell apart the TWO reasons that function returns 0: "the prompt
# rendered" and "this runtime has no prompt to detect". Both are `return 0` there
# and always were; only the wake path needs to distinguish them, and it must read
# the SAME table rather than a second copy that can drift.
#
# An UNKNOWN type (empty lookup) counts as detectable deliberately: paying a bounded
# wait beats skipping a real readiness check on a type we have not classified.
agent_prompt_detectable() {
  local _atype; _atype=$(agent_type "$1" 2>/dev/null || true)
  [[ -z "$_atype" || -n "${_AGENT_PROMPT_DETECTABLE[$_atype]+x}" ]]
}

wait_agent_input_ready() {
  local name="$1" timeout="${2:-45}"
  local user="agent-${name}" waited=0 pane
  # Skip the poll for a harness with no marker. Returns 0 (proceed) rather than 1:
  # for these types the 1 never meant "not ready", it meant "undetectable", and the
  # warning it triggered was false — DIVE-348 called that warning out by name.
  #
  # ONLY rc 1 means "undetectable". This test used to be an inline [[ ]] that could
  # not fail; a function CALL can (unavailable, extracted without its helper, a
  # future error path), and `|| return 0` would have turned the predicate's own
  # breakage into a blanket skip of the readiness check for EVERY agent — fail-open
  # in the worst direction, and silent. Measured: extracting this function without
  # its new helper made claude and codex skip the poll in 0s. Anything other than a
  # clean 1 falls through to the poll, which is the same call the UNKNOWN-type case
  # already makes: pay a bounded wait rather than skip a real check.
  local _det=0; agent_prompt_detectable "$name" || _det=$?
  (( _det == 1 )) && return 0
  while (( waited < timeout )); do
    pane=$(sudo -u "$user" tmux capture-pane -p -t "agent-${name}" 2>/dev/null || true)
    _agent_pane_input_ready "$pane" && return 0
    sleep 1; waited=$((waited+1))
  done
  return 1
}

# DIVE-2137 (gh#214, reported by A-MO7SEN) — CREDENTIAL-PROMPT GUARD.
#
# `send`/`ask`/`_deliver` all assume the target pane is parked at a CHAT input.
# They check that something is ready to receive keystrokes (_agent_pane_input_ready)
# but never what that something IS. When the agent booted unauthenticated it sits
# on its login menu instead, and every marker above still matches — codex draws
# its "›" composer glyph on the API-key entry screen exactly as it does in chat.
# So an ordinary inter-agent message is typed into the credential field and
# SUBMITTED: the message body becomes the agent's stored API key (codex writes it
# straight to auth.json). Silent in both directions — the caller gets `delivered`,
# and the agent is now authenticated with a garbage secret.
#
# Fail-CLOSED is the whole point (a best-effort "warn and type anyway" is what
# made this reachable): we refuse and return a hard error rather than risk
# writing a peer's message into a secret store.
#
# PROVENANCE OF THE FINGERPRINTS — deliberately not invented. Every string below
# was read out of a shipped binary on a real box, verbatim:
#   codex   `.../@openai/codex-linux-x64/vendor/.../bin/codex` (strings)
#             "Sign in with ChatGPT" / "Sign in with Device Code"
#             "Provide your own API key" / "Pay for what you use"
#             "Paste or type your API key below. It will be stored locally in auth.json."
#             "Detected OPENAI_API_KEY environment variable."
#   claude  `~/.local/share/claude/versions/2.1.220` (strings)
#             "Claude account with subscription" / "Anthropic Console account"
#   grok    `~/.grok/downloads/grok-linux-x86_64` 1.0.70 (strings; DIVE-7340)
#             "Approve in your browser to finish signing in." / "Waiting for approval..."
#             "Sign in to Grok" / "Open this URL in your browser to approve:"
# The codex pair independently CONFIRMS the two rows A-MO7SEN quoted from his own
# pane in gh#214. Strings we could NOT confirm against a shipped artifact (e.g.
# "Select login method", "Enter your API key") are deliberately NOT matched here —
# see tests/agent_send_credential_guard_unit.sh, which records that gap rather
# than papering over it.
#
# TWO TIERS, because where a string appears carries as much signal as the string:
#  1. LOGIN MENU — matched anywhere in the pane, but only on a CO-OCCURRING PAIR
#     of verbatim menu rows. A single row is not enough: agents talk about auth
#     constantly, and a one-line whole-pane match would refuse legitimate traffic.
#     (Measured, not assumed: while building this, a scan of live panes on this
#     box matched "api key" and "sign in" inside MY OWN chat pane — ordinary work
#     text. The pair requirement is what that observation bought.)
#  2. SECRET ENTRY FIELD — matched only in the LIVE PROMPT REGION (last 15 lines),
#     never in scrollback, so quoting a past login screen in chat can't trip it.
#     Includes a narrow generic rule for TUIs we have no sample of: a lone
#     "Password:" / "API key:" / "Token:" label with NOTHING after the colon,
#     which is a field awaiting input and essentially never prose.
_agent_pane_credential_prompt() {
  local pane="${1:-}" tail_region
  [[ -n "$pane" ]] || return 1

  # Tier 1 — login/auth MENU (co-occurring verbatim rows, anywhere in the pane).
  grep -qF 'Sign in with ChatGPT' <<<"$pane" \
    && grep -qF 'Provide your own API key' <<<"$pane" && return 0
  grep -qF 'Sign in with ChatGPT' <<<"$pane" \
    && grep -qF 'Sign in with Device Code' <<<"$pane" && return 0
  grep -qF 'Claude account with subscription' <<<"$pane" \
    && grep -qF 'Anthropic Console account' <<<"$pane" && return 0
  # DIVE-7340: Grok's own sign-in screen (strings of the shipped grok 1.0.70
  # binary; the first pair is what a signed-out seat showed on a fresh box).
  # Without it, ask typed the question into this screen and reported OK.
  grep -qF 'Approve in your browser to finish signing in' <<<"$pane" \
    && grep -qF 'Waiting for approval' <<<"$pane" && return 0
  grep -qF 'Sign in to Grok' <<<"$pane" \
    && grep -qF 'Open this URL in your browser to approve' <<<"$pane" && return 0

  # Tier 2 — SECRET ENTRY FIELD, live prompt region only.
  tail_region="$(tail -n 15 <<<"$pane")"
  grep -qF 'Paste or type your API key' <<<"$tail_region" && return 0
  grep -qF 'Detected OPENAI_API_KEY environment variable.' <<<"$tail_region" && return 0
  grep -qE '^[[:space:]]*[>❯›*-]?[[:space:]]*(Password|Passphrase|API [Kk]ey|Api [Kk]ey|Token|Secret)[[:space:]]*:[[:space:]]*$' \
    <<<"$tail_region" && return 0

  return 1
}

# Boot-time breadcrumb left by the credential seed in `5dive-agent-start` when it
# could not read its source (DIVE-2137 defect A — see that script). Best-effort:
# printing nothing just means the refusal below carries no root-cause hint.
_agent_cred_seed_failure() {
  local name="$1"
  sudo -u "agent-${name}" cat "/home/agent-${name}/.5dive-cred-seed-failed" 2>/dev/null | head -1 || true
}

# DIVE-2159 (residual on DIVE-2137, found by main while merging PR #238) —
# THE GUARD USED TO FAIL OPEN WHEN IT COULD NOT SEE THE PANE.
#
# The read below was `... 2>/dev/null || true`, which throws away capture-pane's
# exit status. A FAILED capture therefore reached the predicate as an empty
# string, and an empty string is not a credential prompt, so safe_to_type
# returned 0: SEND ANYWAY. COULD-NOT-MEASURE rendered identically to
# MEASURED-AND-SAFE — inside the guard built to stop exactly that class.
#
# The dangerous case is not "pane missing because the agent is gone" (the send
# fails anyway). It is "capture failed transiently WHILE the agent is parked on a
# login prompt" — precisely when the guard is load-bearing, and precisely the
# state gh#214 described. A guard that abstains under stress is weakest exactly
# when it is needed.
#
# The two states ARE distinguishable; the `|| true` was discarding the
# discriminator. Measured on this box 2026-08-10, tmux 3.4:
#   missing pane, or `sudo -u` to an unknown user -> rc 1, empty stdout
#   live pane with nothing drawn yet              -> rc 0, empty stdout
# So the signal is the RETURN CODE, never the emptiness.
#
# Split out as its own function so the retry-and-decide logic below can be graded
# without tmux, sudo or a live agent (tests/agent_send_credential_guard_unit.sh
# stubs this one call). The seam is deliberately this single line: every DECISION
# stays inside the function the ship path actually runs.
_agent_capture_pane_for_guard() {
  local name="$1"
  sudo -u "agent-${name}" tmux capture-pane -p -t "agent-${name}" 2>/dev/null
}

# Why the last refusal fired, read by _agent_credential_refusal_msg and by the
# heartbeat's skip log: 'credential' (the pane IS a login surface) or 'unreadable'
# (we never got to see the pane). Reset at the top of every call — the heartbeat
# asks this per agent inside a loop, and a stale reason would report the previous
# agent's cause for this one's refusal.
_AGENT_PANE_REFUSAL_REASON=""

# Capture the target pane and decide whether typing into it is safe.
# 0 = safe to type, 1 = REFUSE (pane is a credential/login surface),
# 2 = REFUSE (pane could not be read — see DIVE-2159 note above).
# Both nonzero codes are refusals and callers may treat them alike; they differ
# only so the receipt can name the real cause instead of asserting a login prompt
# nobody actually saw.
#
# POSTURE, chosen deliberately rather than defaulted (DIVE-2159 offered three):
#   RETRY the capture a couple of times, then FAIL CLOSED, loudly.
# Retry first because the motivating failure is transient (a busy tmux server, a
# momentary permission fault) and a bare fail-closed would turn that flake into
# blocked inter-agent traffic. Fail closed after, because the alternative is the
# defect itself. Loud because a silent abstention is what kept gh#214's root
# cause invisible for a day — so the refusal is a hard error on send/ask/_deliver
# and a logged skip in the heartbeat, never a warning nobody reads.
#
# Escape hatch for an operator who genuinely means to type into a login screen,
# or into a pane we cannot read: FIVE_ALLOW_CREDENTIAL_PANE=1. Checked BEFORE the
# capture, so it also unblocks a box where capture is broken outright. Named in
# both refusal messages so it is findable.
_agent_pane_safe_to_type() {
  local name="$1" pane="" rc=0 try=0 got=0
  local tries="${_AGENT_PANE_CAPTURE_TRIES:-3}"
  _AGENT_PANE_REFUSAL_REASON=""
  [[ "${FIVE_ALLOW_CREDENTIAL_PANE:-0}" == "1" ]] && return 0
  while (( try < tries )); do
    try=$((try+1))
    rc=0
    pane=$(_agent_capture_pane_for_guard "$name") || rc=$?
    if (( rc == 0 )); then
      got=1
      break
    fi
    if (( try < tries )); then
      sleep "${_AGENT_PANE_CAPTURE_RETRY_SLEEP:-0.25}"
    fi
  done
  if (( got == 0 )); then
    _AGENT_PANE_REFUSAL_REASON="unreadable"
    return 2
  fi
  if _agent_pane_credential_prompt "$pane"; then
    _AGENT_PANE_REFUSAL_REASON="credential"
    return 1
  fi
  return 0
}

# Shared refusal text for the three inject sites, so the message can't drift.
#
# DIVE-2159: branches on WHY the guard refused. An unreadable pane must not be
# reported as "parked on a CREDENTIAL/LOGIN prompt" — nobody saw a login prompt,
# and asserting one sends the operator off to re-seed a credential that may be
# perfectly fine. Same failure shape as the defect itself, one level up: a
# confident claim about a state that was never measured.
_agent_credential_refusal_msg() {
  local name="$1" why
  if [[ "${_AGENT_PANE_REFUSAL_REASON:-}" == "unreadable" ]]; then
    local u="refused to send: could not READ agent '${name}'s pane after ${_AGENT_PANE_CAPTURE_TRIES:-3} attempts"
    u+=" (tmux capture-pane failed), so the credential guard could not tell a chat input from a login prompt."
    u+=" Refusing rather than typing blind — the message body would become the agent's stored API key if that pane is a"
    u+=" login screen (DIVE-2159, residual on DIVE-2137/gh#214). NOTHING WAS TYPED."
    u+=" Check the agent is up (5dive agent list; 5dive agent tail ${name}) and resend."
    u+=" To type into an unreadable pane on purpose: FIVE_ALLOW_CREDENTIAL_PANE=1."
    printf '%s\n' "$u"
    return 0
  fi
  why="$(_agent_cred_seed_failure "$name")"
  # DIVE-7340: lead with the plain fact; a newcomer's first ask lands here.
  local m="refused to send: agent '${name}' is not signed in — it is parked on a CREDENTIAL/LOGIN prompt, not a chat input"
  m+=" — typing there would store the message body as its API key (DIVE-2137, gh#214)."
  if [[ -n "$why" ]]; then
    m+=" Root cause at boot: ${why}"
  else
    m+=" The agent most likely booted unauthenticated; check its credential seed."
  fi
  m+=" Fix the credential (5dive agent auth ...) and restart it, then resend."
  m+=" To type into the prompt on purpose: FIVE_ALLOW_CREDENTIAL_PANE=1."
  printf '%s\n' "$m"
}

# Inject a payload into the agent's tmux pane and SUBMIT it, robust against the
# TUI's bracketed-paste handling (DIVE-147). A large/multiline `send-keys -l` is
# absorbed by the TUI as a bracketed PASTE — the prompt shows
# "❯ [Pasted text #N +M lines]" — and a single trailing Enter races into / is
# swallowed by the paste, so the turn never starts and the message is SILENTLY
# DROPPED (small single-paragraph nudges usually submit, which is why the bug is
# size/linecount-correlated and intermittent). Strategy: type the body, pause so
# the paste commits, send Enter, then CONFIRM the pane left the pasted-but-unsent
# state — retrying the Enter a few times before giving up. Best-effort + bounded:
# returns 0 once submission is confirmed (or there was no paste buffer to begin
# with — small msgs / non-Claude TUIs that don't show the placeholder), 1 if it
# still looks unsubmitted after retries. The "[Pasted text #" marker is Claude's
# input-buffer rendering; other runtimes just fall through the fast path.
#
# DIVE-1325: the Claude fast path above relied on the "[Pasted text #N]"
# placeholder to know an Enter still needs re-sending — but a codex/grok/agy/
# opencode TUI renders the paste INLINE with no such placeholder, so `grep`
# never matched and the loop returned success after a SINGLE Enter fired only
# 0.3s after the burst. On codex that Enter races the paste-commit and is
# swallowed (the input lands in the composer but never submits), so the send is
# silently dropped and the agent sits deaf — the root cause behind the known
# deaf-codex behaviour. For non-claude TUIs we now mirror _hb_send_line's
# DIVE-1217 fix: let the paste settle, Enter, then CONFIRM the composer left
# idle (turn actually started) via _hb_agent_idle, re-sending a few times before
# giving up. (Enter and C-m are byte-identical `\r` to tmux, so the earlier
# manual-C-m workaround was really the settle+confirm, not a different key.)
# --- DIVE-4036: delivery is not always a pane -------------------------------
#
# PR #770 gave a codex seat with `telegram` or `dashboard` in its channels a NEW
# pane process — the app-server dispatcher (`bun run --cwd .../telegram-codex
# start`) — while every send site here kept typing into that pane. `send-keys`
# then writes into the dispatcher's stdin, which discards it. The model never
# sees the message, tmux reports success, and nothing anywhere reports a problem:
# `agent list` said active, `agent info` said transacting, the board said
# in_progress, and the seat had been deaf for ~2.2 days (DIVE-4036, found because
# a human noticed a task had not moved).
#
# THE SEAM. The dispatcher already watches a file inbox and drains it on a
# `watch` plus a 15s poll (telegram-codex/dispatcher.ts: `startInbox`). A message
# is one JSON file `{id, text, route:{source, chat_id}}`; `source: "agent"` is an
# accepted source whose replies are deliberately NOT published to any channel
# (dispatcher.ts `publish` returns early for it), which is exactly right for an
# inter-agent or heartbeat send — a peer's message must not surface in the
# customer's Telegram thread.
#
# WHY THIS IS A RECEIPT AND THE PANE PATH IS NOT. `ingest()` unlinks the file
# once `submit()` resolves, so the file DISAPPEARING is positive evidence the
# dispatcher accepted the message and started or queued a turn. That is a
# stronger delivery proof than anything the pane path can offer — there we infer
# submission from a TUI placeholder clearing, or from an idle-state probe.
#
# WHY THE MODE IS READ AND NOT RE-DERIVED. `codex_dispatcher_enabled` in
# 5dive-agent-start already chose the pane process. Re-implementing that
# predicate here would recreate the exact defect one layer up — two places that
# must agree about the same seat, with nothing forcing them to. So the boot path
# writes its answer to ~agent-<name>/.5dive/delivery.env and this reads it.
# tests/codex_dispatch_delivery_unit.sh pins both halves.

# Directory the dispatcher drains for agent-<name>, or empty if this seat takes
# the pane path. DERIVED, never read out of the declaration file: `agent
# _deliver` runs as root under a scoped sudoers grant, and a path taken from a
# file the agent itself can write would let it choose where root writes. The
# declaration carries a MODE keyword and nothing else; the agent forging that
# keyword can only redirect its OWN inbound into its own home, which is the
# capability it already has.
_agent_delivery_inbox() {
  local name="$1" mode=""
  mode="$(_agent_delivery_mode "$name")"
  [[ "$mode" == "dispatcher-inbox" ]] || return 1
  printf '%s\n' "/home/agent-${name}/.codex/channels/dispatcher/inbox"
}

# `pane` | `dispatcher-inbox`. Prefers the boot declaration. FALLBACK, and it is
# a compatibility path only: a box whose 5dive-agent-start predates DIVE-4036
# (or an agent started before this upgrade) has no declaration, and reading that
# absence as "pane" is precisely the silent deafness this fixes. So when the file
# is missing we evaluate the predicate against the SAME input agent-start reads —
# /var/lib/5dive/agents.d/<name>.env — and the parity of the two copies is a
# graded arm, not a hope.
_agent_delivery_mode() {
  local name="$1" raw="" mode="" type="" channels=""
  raw="$(sudo -u "agent-${name}" cat "/home/agent-${name}/.5dive/delivery.env" 2>/dev/null || true)"
  if [[ -n "$raw" ]]; then
    mode="$(printf '%s\n' "$raw" | sed -n 's/^AGENT_DELIVERY=\([a-z-]\{1,32\}\)$/\1/p' | head -1)"
    case "$mode" in
      pane|dispatcher-inbox) printf '%s\n' "$mode"; return 0 ;;
    esac
  fi
  # No declaration: re-derive from the per-agent systemd env file.
  local envf="${ENV_DIR:-/var/lib/5dive/agents.d}/${name}.env"
  [[ -r "$envf" ]] || { printf 'pane\n'; return 0; }
  # Strip a surrounding pair of single or double quotes; systemd env files allow
  # either and agent-start gets them removed for free by `source`.
  type="$(sed -n 's/^AGENT_TYPE=//p' "$envf" | tail -1 | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'\$/\1/")"
  channels="$(sed -n 's/^AGENT_CHANNELS=//p' "$envf" | tail -1 | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'\$/\1/")"
  if [[ "$type" == "codex" ]] && _codex_dispatcher_enabled "${channels:-none}"; then
    printf 'dispatcher-inbox\n'
  else
    printf 'pane\n'
  fi
}

# VERBATIM copy of codex_dispatcher_enabled() in 5dive-agent-start. The two are
# asserted byte-identical by tests/codex_dispatch_delivery_unit.sh; a copy that
# only a comment asks you to keep in sync is how DIVE-4036 happened.
_codex_dispatcher_enabled() {
  local c IFS=,
  for c in ${1:-}; do
    case "$c" in
      none|buzz|"") ;;
      *) return 0 ;;
    esac
  done
  return 1
}

# A pure-TUI control line has no meaning to the dispatcher: it owns one
# app-server thread and every inbox message is a user turn, so "/clear" would
# arrive as the literal text "/clear" and burn a turn without resetting
# anything. Submitting it is worse than skipping it — it puts a stray user
# message in the customer's thread. DIVE-5502 closed the DIVE-4036 residual: a
# dispatcher that advertises the verb takes /clear and /compact as CONTROL
# messages (_agent_dispatch_control_verb). Without the verb they are still
# skipped, which is the old behaviour on an old bridge.
_agent_dispatch_is_tui_control() {
  case "${1//[[:space:]]/}" in
    /clear|/goalclear|/compact) return 0 ;;
  esac
  # DIVE-9622: `/model <id>` (the heartbeat's Auto model switch). Without its
  # control it would reach the model as a user turn and switch nothing.
  [[ -n "$(_agent_dispatch_model_arg "$1")" ]]
}

# DIVE-9622: the model id in a `/model <id>` line, or nothing. One plain id
# only: the dispatcher refuses anything else at its inbox.
_agent_dispatch_model_arg() {
  [[ "${1:-}" =~ ^[[:space:]]*/model[[:space:]]+([A-Za-z0-9][A-Za-z0-9._:-]{0,79})[[:space:]]*$ ]] || return 0
  printf '%s\n' "${BASH_REMATCH[1]}"
}

# DIVE-5502: the dispatcher's own verb for a TUI control line, or nothing.
# "/goal clear" has none: the dispatcher keeps no goal to clear, and a fresh
# session is the reset a task boundary actually wants.
_agent_dispatch_control_verb() {
  case "${1//[[:space:]]/}" in
    /clear) printf 'new-session\n' ;;
    /compact) printf 'compact\n' ;;
    *) [[ -n "$(_agent_dispatch_model_arg "$1")" ]] && printf 'set-model\n' ;;
  esac
  return 0
}

# Does the dispatcher behind <inbox> run <verb>? Read from its health.json
# `controls` (telegram-codex 0.5.24+), next to the inbox the path was DERIVED to,
# never from a path the seat chose. An older bridge does not list it and would
# submit "/clear" as a user turn, so absent or unreadable means no.
_agent_dispatch_supports_control() {
  local name="$1" verb="$2" inbox="$3" health
  health="$(sudo -u "agent-${name}" cat "${inbox%/inbox}/health.json" 2>/dev/null)" || return 1
  printf '%s' "$health" | jq -e --arg v "$verb" '(.controls // []) | index($v) != null' >/dev/null 2>&1
}

# DIVE-5608: is a dispatcher seat mid-turn? Echoes idle | busy (rc 0) on a
# definite reading, nothing (rc 1) when there is none.
#
# A dispatcher seat has no Claude session for `claude agents --json`, and its
# pane is the dispatcher's own log stream, which never shows a composer. So the
# restart busy check read every such seat as busy forever and the nightly bridge
# update never ran (measured on divine-owl 2026-10-05: olivia on bridge 0.5.30
# with 0.5.32 installed, "1 still deferred" every sweep since 03:01Z). The
# dispatcher already says whether a turn is in flight: health.json carries the
# active turn and the queue depth, refreshed every heartbeatMs.
#
# INBOX FIRST, THEN HEALTH. ingest() publishes health BEFORE it unlinks the inbox
# file, so an inbox read as empty means every message already taken shows in the
# health read that follows. The other order can miss a turn that started in
# between.
#
# A record that is not a fresh schema-1 handshake is NO reading, never idle: a
# stale `active: undefined` is exactly what a wedged bridge leaves behind. The
# caller then falls back to the signals it had before, which defer.
_agent_dispatcher_turn_state() {
  local name="$1" inbox="" listing="" pending=0 raw=""
  inbox="$(_agent_delivery_inbox "$name")" || return 1
  listing="$(find "$inbox" -maxdepth 1 -type f -name '*.json' 2>/dev/null)" \
    || listing="$(sudo -n -u "agent-${name}" find "$inbox" -maxdepth 1 -type f -name '*.json' 2>/dev/null)" \
    || return 1
  # Dot-prefixed files are a sender's partial write (_agent_dispatch_inbox_send).
  pending="$(printf '%s\n' "$listing" | grep -c '/[^./][^/]*\.json$')" || pending=0
  raw="$(cat "${inbox%/inbox}/health.json" 2>/dev/null)" \
    || raw="$(sudo -n -u "agent-${name}" cat "${inbox%/inbox}/health.json" 2>/dev/null)" \
    || return 1
  _agent_dispatcher_turn_classify "$raw" "$pending"
}

# _agent_dispatcher_turn_classify <health-json> <inbox-pending> [now-epoch]
# Pure: no files, no sudo, so the unit test drives it with real records. The
# freshness window is the one _channel_health_classify (cmd_agent.sh) uses.
_agent_dispatcher_turn_classify() {
  local raw="${1:-}" pending="${2:-0}" now="${3:-}" out=""
  [[ -n "$now" ]] || now=$(date +%s)
  [[ "$pending" =~ ^[0-9]+$ ]] || return 1
  [[ -n "$raw" ]] || return 1
  out="$(jq -rn --argjson now "$now" --argjson pending "$pending" --arg raw "$raw" '
    ($raw | try fromjson catch null) as $h |
    if ($h | type) != "object" then empty
    elif ($h.schema // 0) != 1 then empty
    else
      ((($h.updatedAt // "") | sub("\\.[0-9]+Z$"; "Z") | try fromdateiso8601 catch null)) as $upd |
      ([60, (((($h.heartbeatMs // 15000) | tonumber? // 15000) / 1000) * 3)] | max | floor) as $win |
      if $upd == null or ($now - $upd) > $win then empty
      elif $pending > 0 or $h.active != null or (($h.queueDepth // 0) > 0) then "busy"
      else "idle" end
    end' 2>/dev/null)" || return 1
  case "$out" in
    idle|busy) printf '%s\n' "$out"; return 0 ;;
  esac
  return 1
}

# DIVE-9316 — A TURN CUT OFF BY A DROPPED STREAM IS NOT WORK IN PROGRESS.
# Box report 1450: a codex turn that ended on "stream disconnected" was final
# and silent. The bridge (telegram-codex >= 0.5.55) now re-runs such a turn up
# to twice and records the failure in health.json as `lastTurnError`. When it
# gives up (`retrying: false`), the row is still in_progress and the seat sits
# idle: before this the heartbeat read it "busy, skip" and the idle reaper took
# the row 20+ minutes later with no cause on it.
#
# _agent_dispatcher_cutoff_classify <health-json> <inbox-pending> <since-epoch> [now-epoch]
# Pure. Prints the failed turn's error (one line, bounded) and returns 0 ONLY
# when all of these hold, else returns 1 with nothing printed:
#   - the record is a fresh schema-1 reading that says idle (no active turn,
#     empty queue, empty inbox) — the same verdict _agent_dispatcher_turn_classify gives;
#   - lastTurnError is a transient drop the bridge gave up on (transient=true,
#     retrying=false) on a teammate/heartbeat message (source=agent);
#   - it happened at or after <since-epoch> (the row's claim), so an error
#     from an earlier run never speaks for this one.
# An older bridge writes no lastTurnError: no reading, and nothing changes.
_agent_dispatcher_cutoff_classify() {
  local raw="${1:-}" pending="${2:-0}" since="${3:-}" now="${4:-}" state="" out=""
  [[ "$since" =~ ^[0-9]+$ ]] || return 1
  state="$(_agent_dispatcher_turn_classify "$raw" "$pending" "$now")" || return 1
  [[ "$state" == idle ]] || return 1
  out="$(jq -rn --arg raw "$raw" --argjson since "$since" '
    ($raw | try fromjson catch null) as $h |
    ($h.lastTurnError // null) as $e |
    if ($e | type) != "object" then empty
    elif $e.transient != true or $e.retrying != false or $e.source != "agent" then empty
    else
      ((($e.at // "") | tostring | sub("\\.[0-9]+Z$"; "Z") | try fromdateiso8601 catch null)) as $at |
      if $at == null or $at < $since then empty
      else (($e.detail // "") | tostring | gsub("[\\r\\n\\t|]+"; " ") | .[0:200]) as $d |
        if $d == "" then "stream error" else $d end
      end
    end' 2>/dev/null)" || return 1
  [[ -n "$out" ]] || return 1
  printf '%s\n' "$out"
}

# _agent_dispatcher_cutoff <name> <since-epoch> — the live read for the above.
# Same order and the same fallbacks as _agent_dispatcher_turn_state: inbox
# first, then health. A seat that is not a dispatcher seat returns 1 at once.
_agent_dispatcher_cutoff() {
  local name="$1" since="$2" inbox="" listing="" pending=0 raw=""
  inbox="$(_agent_delivery_inbox "$name")" || return 1
  listing="$(find "$inbox" -maxdepth 1 -type f -name '*.json' 2>/dev/null)" \
    || listing="$(sudo -n -u "agent-${name}" find "$inbox" -maxdepth 1 -type f -name '*.json' 2>/dev/null)" \
    || return 1
  pending="$(printf '%s\n' "$listing" | grep -c '/[^./][^/]*\.json$')" || pending=0
  raw="$(cat "${inbox%/inbox}/health.json" 2>/dev/null)" \
    || raw="$(sudo -n -u "agent-${name}" cat "${inbox%/inbox}/health.json" 2>/dev/null)" \
    || return 1
  _agent_dispatcher_cutoff_classify "$raw" "$pending" "$since"
}

# Post one message into the dispatcher inbox and CONFIRM it was drained.
# rc 0 = the dispatcher consumed it (file unlinked). rc 1 = written but still
# sitting there — same "maybe unsubmitted" meaning the pane path's rc 1 carries.
# rc 2 = could not write it at all. An optional 4th argument posts the message
# as that dispatcher CONTROL verb (DIVE-5502); the text rides along for logs.
#
# jq builds the JSON: the payload is arbitrary agent-authored text and must
# never reach a printf format string or a shell word. Nothing here execs it.
_agent_dispatch_inbox_send() {
  local name="$1" payload="$2" inbox="$3" control="${4:-}"
  local id json tmp dst waited
  id="5dive-$(date +%s%N)-$$-${RANDOM}"
  # DIVE-9622: set-model carries its id as `model` (telegram-codex 0.5.56).
  local model=""
  [[ "$control" == set-model ]] && { model="$(_agent_dispatch_model_arg "$payload")"; [[ -n "$model" ]] || return 2; }
  json="$(jq -cn --arg id "$id" --arg text "$payload" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg ctl "$control" --arg model "$model" \
    '{id:$id, text:$text, route:{source:"agent", chat_id:"5dive-cli"}, received_at:$at}
     + (if $ctl == "" then {} else {control:$ctl} end)
     + (if $model == "" then {} else {model:$model} end)')" || return 2
  # Dot-prefixed while partial: ingest() ignores anything not ending in .json,
  # and the rename into place is atomic within the directory, so the dispatcher
  # can never read a half-written message.
  tmp="${inbox}/.${id}.json.part"
  dst="${inbox}/${id}.json"
  sudo -u "agent-${name}" mkdir -p "$inbox" 2>/dev/null || return 2
  printf '%s\n' "$json" | sudo -u "agent-${name}" tee "$tmp" >/dev/null 2>&1 || return 2
  sudo -u "agent-${name}" mv -f "$tmp" "$dst" 2>/dev/null || {
    sudo -u "agent-${name}" rm -f "$tmp" 2>/dev/null || true
    return 2
  }
  # Drained == accepted. The dispatcher unlinks on submit; a turn already running
  # from another route makes this 'queued', which also unlinks promptly. The bound
  # is a variable so the harness can grade the undrained branch without spending
  # the real window on it — the DEFAULTS are what ships.
  local tries="${FIVE_DISPATCH_CONFIRM_TRIES:-60}" nap="${FIVE_DISPATCH_CONFIRM_SLEEP:-0.25}"
  for waited in $(seq 1 "$tries"); do
    sudo -u "agent-${name}" test -e "$dst" 2>/dev/null || return 0
    sleep "$nap"
  done
  return 1
}

_agent_dispatch_unconfirmed_reason() {
  printf '%s\n' 'message is sitting undrained in the codex dispatcher inbox after 15s — the dispatcher is up but not accepting turns (DIVE-4036)'
}

_agent_dispatch_write_failed_reason() {
  printf '%s\n' 'could not write to the codex dispatcher inbox — the seat declares dispatcher delivery but its inbox is unwritable (DIVE-4036)'
}

# --- DIVE-4214: a send to a BUSY seat QUEUES ---------------------------------
#
# Delivery below is `tmux send-keys -l` into the live pane, so a send that
# arrives while the seat holds a task attempt becomes that seat's NEXT USER TURN
# in the middle of the row it is working. Measured over the 24h to 2026-09-10:
# 67 of 170 fleet-wide a2a sends went to ops, and 40 of those 67 landed inside a
# running attempt. This repo's own a2a rule (CLAUDE.md, measured 2026-08-12) is
# that the cost is not the bytes — 387 KB fleet-wide is under 0.5% of burn — it
# is that each inbound makes the recipient re-investigate. A mid-attempt inbound
# spends a seat's attempt on a turn that is not its row.
#
# So: busy -> write the payload to the target's spool and return rc 4. The
# heartbeat tick flushes the spool at the seat's next idle (_hb_a2a_queue_sweep),
# which is also the seat's next wake, since a woken seat is idle before its
# first turn. An IDLE seat is untouched — same code, same one turn, same latency.
#
# BUSY IS `_hb_agent_idle` SAYING BUSY, i.e. rc 1, and nothing else. rc 0 (idle),
# rc 2 (no signal) and rc 3 (blocked on a permission dialog) all fall through to
# today's path: queueing on a reading we could not take would convert an
# unmeasurable seat into a silently deaf one, which is the DIVE-4036 shape.
#
# THE INTERRUPTING CLASS IS ENUMERATED HERE AND IS NOT A CALLER FLAG. An
# `--urgent` flag becomes every caller's default within a week and stops meaning
# anything, so the set is derived from what the transport already knows:
#   1. TUI control lines (/clear, /goal clear, /compact) — _agent_dispatch_is_tui_control.
#      These are the heartbeat's own thread-reset verbs, not conversation; a
#      queued /clear would reset the WRONG thread one turn later.
#   2. `ask` (cmd_ask) — a synchronous request whose caller is blocked polling
#      the pane for the reply. Queueing it does not delay it, it breaks it. The
#      caller pays for its own round, which is why it is not the volume problem.
#   3. The flush itself (_A2A_INTERRUPTING=1), which by construction only ever
#      runs against a seat that just read idle.
#   4. Dispatcher-inbox seats, which never reach here — the dispatcher owns turn
#      scheduling and its inbox IS a queue. Unchanged by this ticket.
# Members 1-3 set _A2A_INTERRUPTING=1 or are matched by predicate; there is no
# fifth member and no way for a caller to add one.
#
# RESIDUAL, named: `ask` can still land mid-attempt. It was 1 of the 170 sends
# measured. Closing it needs a reply channel that survives a queued turn, which
# is a different transport, not a flag.

# Spool directory for a target seat. Lives in the TARGET's home, owned by the
# target, for the same reason _agent_dispatch_inbox_send writes as the target:
# the flush runs from the heartbeat as root and must never be induced to read a
# path the sender chose.
_a2a_queue_dir() { printf '%s\n' "/home/agent-${1}/.5dive/a2a-queue"; }

# Append one payload to the target's spool. rc 0 = queued, rc 1 = could not.
# The filename carries a nanosecond stamp so the flush drains in send order.
_a2a_queue_put() {
  local name="$1" payload="$2" guard="${3:-}" dir id tmp dst
  dir="$(_a2a_queue_dir "$name")"
  id="$(date +%s%N)-$$-${RANDOM}"
  tmp="${dir}/.${id}.msg.part"
  dst="${dir}/${id}.msg"
  sudo -u "agent-${name}" mkdir -p "$dir" 2>/dev/null || return 1
  # Dot-prefixed while partial and renamed into place, so the flush can never
  # read a half-written message (same discipline as the dispatcher inbox).
  printf '%s' "$payload" | sudo -u "agent-${name}" tee "$tmp" >/dev/null 2>&1 || return 1
  sudo -u "agent-${name}" mv -f "$tmp" "$dst" 2>/dev/null || {
    sudo -u "agent-${name}" rm -f "$tmp" 2>/dev/null || true
    return 1
  }
  # DIVE-4295: the guard sidecar, written AFTER the .msg is in place. A message
  # with no sidecar delivers unconditionally (every pre-existing caller), so the
  # ordering choice is which way a crash between the two writes fails: this way
  # the message survives and is delivered unguarded; the other way a guard could
  # outlive a message that no longer exists. Losing the re-check is a stale nag;
  # losing the message is a rail that went silent.
  if [[ -n "$guard" ]]; then
    printf '%s' "$guard" | sudo -u "agent-${name}" tee "${dir}/${id}.guard" >/dev/null 2>&1 || true
  fi
  # DIVE-5098: the vouch rides the spool as an empty `<id>.vouch` marker, written
  # after the .msg for the same reason as the guard: a crash between the writes
  # loses the typed line (bare paste, the safe side), never invents one.
  if [[ "${_WAKE_VOUCH:-0}" == "1" ]]; then
    sudo -u "agent-${name}" touch "${dir}/${id}.vouch" 2>/dev/null || true
  fi
  _a2a_spool_mark "$name"
  return 0
}

# How many messages are spooled for a seat (0 when the spool is absent).
_a2a_queue_depth() {
  local name="$1" dir
  dir="$(_a2a_queue_dir "$name")"
  sudo -u "agent-${name}" find "$dir" -maxdepth 1 -name '*.msg' 2>/dev/null | wc -l
}

# DIVE-7307 — THE DEPTH, WHERE `agent list` CAN READ IT. The spool lives in the
# target's home and only `sudo -u agent-<seat>` can count it, while `agent list`
# is a rootless read (DIVE-1074): a cli-scoped lead saw `idle (no work)` with an
# order still spooled, read it as "never landed", and nearly re-sent it. So every
# root party that moves the spool (put, and the tick's sweep, which also re-reads
# every seat each pass) records the count here, beside the registry and readable
# the same way. Absent file = empty spool, so a seat that never spooled has none.
_a2a_spool_mark_dir() { printf '%s\n' "${STATE_DIR:-/var/lib/5dive}/a2a-spool"; }

# <seat> [depth] — record the depth (re-counted when not given); 0 removes the
# marker. Best-effort and always rc 0: a lost marker costs the hint, never a send.
_a2a_spool_mark() {
  local name="$1" depth="${2-}" dir tmp
  [[ -n "$depth" ]] || depth="$(_a2a_queue_depth "$name" 2>/dev/null || true)"
  depth="${depth//[^0-9]/}"
  [[ -n "$depth" ]] || return 0
  dir="$(_a2a_spool_mark_dir)"
  if (( depth > 0 )); then
    mkdir -p "$dir" 2>/dev/null || return 0
    # Same read class as the registry (0640, group claude via the setgid parent),
    # spelled out so a writer's umask can never hide it from the rootless reader.
    chmod 2750 "$dir" 2>/dev/null || true
    tmp="${dir}/.${name}.$$"
    { printf '%s\n' "$depth" > "$tmp" && chmod 0640 "$tmp" && mv -f "$tmp" "${dir}/${name}"; } 2>/dev/null \
      || rm -f "$tmp" 2>/dev/null || true
  else
    rm -f "${dir}/${name}" 2>/dev/null || true
  fi
  return 0
}

# <seat> -> the recorded depth on stdout, 0 when there is none. No sudo.
_a2a_spool_marked() {
  local n=""
  n="$(cat "$(_a2a_spool_mark_dir)/${1}" 2>/dev/null || true)"
  n="${n//[^0-9]/}"
  printf '%s\n' "${n:-0}"
}

# Should this send be spooled instead of typed? Deliberately a separate pure-ish
# predicate so a test can drive every rc of _hb_agent_idle without tmux.
_a2a_should_queue() {
  local name="$1" payload="$2"
  [[ "${_A2A_INTERRUPTING:-0}" == "1" ]] && return 1
  [[ "${FIVE_A2A_QUEUE:-on}" == "on" ]] || return 1
  _agent_dispatch_is_tui_control "$payload" && return 1
  # Harnesses that source only cmd_agent_runtime.sh have no idle predicate; an
  # absent signal is "unknown", which does not queue.
  declare -F _hb_agent_idle >/dev/null 2>&1 || return 1
  local _irc=0
  _hb_agent_idle "$name" "${FIVE_A2A_QUEUE_IDLE_GAP:-0.4}" || _irc=$?
  (( _irc == 1 ))
}

# Reason string for the rc-4 receipt. One definition, because `send` and the
# scoped `_deliver` must not disagree about why sent:false (DIVE-2362's rule).
#
# DIVE-4296: it now names the DEPTH. A sender that is told only "queued, delivers
# at its next idle" has no way to tell a 1-deep spool from the 15-deep one quinn
# was carrying at 07:35Z, and so narrates "async by design" to a human who has
# been waiting an hour. Position and the force verb are the two facts that turn
# the receipt into a decision. The pre-4296 sentence is preserved verbatim as the
# prefix — callers (and tests) that match on it are unaffected.
#
# DIVE-7820: and it now ALWAYS says how to STOP the seat. On 2026-11-06 main sent
# dev three "hold, do not pay" messages; each came back queued, the only verb the
# receipt named was wake-task (which does not end a turn and orphans the claim,
# DIVE-4724), and dev paid from the earlier go while the holds sat in the spool.
# `agent halt` is the one verb that ENDS the running turn, so the receipt names
# it — depth 0 included, because a 1-deep spool is still read after the turn.
# Args: <depth> [<name>] [<scoped>]; scoped=1 is a caller that cannot halt.
_a2a_queued_reason() {
  local depth="${1:-}" name="${2:-}" scoped="${3:-0}" base
  base="target is mid-attempt — queued, delivers at its next idle or wake (DIVE-4214)"
  if [[ "$depth" =~ ^[0-9]+$ ]] && (( depth > 0 )); then
    base="${base}; it is #${depth} in that seat's spool"
    if (( depth > 1 )); then base="${base} ($(( depth - 1 )) ahead of it)"; fi
    base="${base}. The heartbeat drains the spool on its own tick (minutes apart, DIVE-6414), not the moment the seat goes idle, so a reply can wait out a short ask --timeout; to jump the queue, force the seat onto the row with '5dive heartbeat wake-task <agent> <task_id>'"
  fi
  base="${base}. $(_a2a_halt_hint "$name" "$scoped" queued)"
  printf '%s\n' "$base"
}

# DIVE-7820 — the stop pointer, shared by the queued receipt above and the
# urgent-to-a-busy-seat receipt, so the two can never word the escape apart.
# <mode> is `queued` (the message stays in the spool and is read after the halt)
# or `urgent` (it was typed into a running turn, and halt's Escape + C-u clears
# the composer, so the stop has to be sent again after the halt).
# A scoped caller cannot halt (cmd_halt refuses it at the top), so it is told to
# ask a lead seat, in cmd_halt's own refusal words, and is given no command.
# DIVE-7820: did the target read BUSY? Same predicate and gap _a2a_should_queue
# uses, so "busy" means the thing the spool means. Unknown (no predicate, or
# blocked/unreadable) is NOT busy: the pointer is a hint, never a guess.
_a2a_target_busy() {
  declare -F _hb_agent_idle >/dev/null 2>&1 || return 1
  local _irc=0
  _hb_agent_idle "$1" "${FIVE_A2A_QUEUE_IDLE_GAP:-0.4}" || _irc=$?
  (( _irc == 1 ))
}

_a2a_halt_hint() {
  local name="${1:-}" scoped="${2:-0}" mode="${3:-queued}" after
  [[ -n "$name" ]] || name="<agent>"
  if [[ "$mode" == "urgent" ]]; then
    after="then send it again (the halt clears what was typed)"
  else
    after="this message stays queued and is read once the turn has ended"
  fi
  if [[ "$scoped" == "1" ]]; then
    printf "The seat will not read this before its current turn ends. If it is a stop or hold on something underway (a payment, a merge, a delete), ask a lead seat to halt %s first — this caller cannot end another seat's turn\n" "$name"
  else
    printf "The seat will not read this before its current turn ends. If it is a stop or hold on something underway (a payment, a merge, a delete), end that turn first with '5dive agent halt %s'; %s\n" "$name" "$after"
  fi
}

# _a2a_guard_holds <guard> — is a SPOOLED message still true at DELIVERY time?
#
# DIVE-4295. The task-engine nags assert CURRENT ownership in their own text
# ("still unacknowledged", "grading is yours"), but a send to a busy seat is
# SPOOLED (DIVE-4214) and drains one message per idle observation. Measured on
# quinn's seat 2026-09-11: 18 messages spooled between 07:20 and 08:55, so a
# predicate that was true when the sweep ran is read out up to an hour later
# against a row that has since been merged, closed, or bounced back to its
# maker. The nag is not wrong when it is written; it goes wrong in the spool.
#
# WHY THE RE-CHECK LIVES HERE AND NOT IN THE SWEEP. Re-running the sweep's own
# SELECT more often fixes nothing: the staleness is entirely between the
# enqueue and the flush, and the flush is the only code that runs at the moment
# the seat actually reads the message. "Send time" for a queued message is this
# function, not cmd_send.
#
# GRAMMAR (one line, colon-separated): task:<ident>:<seat>:<cond>
#   verifier_unacked — the (a) delivered-unacked nag. Still true iff the row is
#     open, still assigned to this seat as its verifier, and still unacked.
#   verifier_owns    — the (a4) answered-gate nag. Still true iff the row is
#     open and still assigned to this seat as its verifier. No ack clause: that
#     rail exists precisely for rows whose ack is already stamped — which is why
#     it needs the graded clause below explicitly, where verifier_unacked got it
#     for free.
#   gate_unanswered  — the heartbeat's gate re-nag (DIVE-4725). <ident> is the
#     sweep's COMMA-SEPARATED NUMERIC ID LIST, not one ident, because the re-nag
#     is a batch. Still true iff ANY named gate is open and unanswered — the one
#     condition here that asks nothing about ownership, reasoned at the clause.
#   assignee_owns    — the grader-pool "go grade this" wake. Assignment only,
#     NO verifier clause: the pool assigns a grading session to a pool seat that
#     is not the row's `verifier` column, so requiring verifier=seat there would
#     read false on every healthy row and drop the wake that makes the pool work.
#
# EVERY condition additionally drops a row that already carries a verifier
# verdict for its CURRENT iteration — the third drop condition in the row's DO,
# reasoned out at the clause itself below.
#
# rc 0 = still true, deliver · rc 1 = no longer true, DROP · rc 2 = could not
# be evaluated.
#
# rc 2 IS DELIVERED BY THE CALLER, and that direction is deliberate. A message
# that cannot be judged is delivered, because the cost of a wrong delivery is
# one re-investigation while the cost of a wrong drop is permanent: the sweep
# stamps its throttle column (handoff_stale_pinged_at / gate_answered_nudged_at)
# at enqueue time, so a dropped nag never fires again for that row. Fail-open on
# an unreadable board, and log it.
_a2a_guard_holds() {
  local guard="$1" kind ident seat cond n
  declare -F sqlq >/dev/null 2>&1 || return 2
  IFS=':' read -r kind ident seat cond <<<"$guard"
  [[ "$kind" == "task" && -n "$ident" && -n "$seat" && -n "$cond" ]] || return 2
  declare -F db >/dev/null 2>&1 || return 2
  declare -F sqlq >/dev/null 2>&1 || return 2

  # DIVE-4725 — the GATE RE-NAG's own condition, and the one cond in this
  # grammar that is not a statement about ownership.
  #
  # MEASURED 2026-09-21 on this box (/var/log/5dive-heartbeat.log + the board):
  # `[gate-renag] delivered 4906 via agent rail to ops` at 00:05:04Z; ops
  # answered that gate at 00:05:11Z, SEVEN SECONDS later; ops was mid-turn so
  # the send spooled (DIVE-4214), and the drain typed it at 00:10:36Z. The seat
  # then spent a turn establishing what `5dive task queue` already said --
  # "ops: no gates routed to you are waiting." The re-nag's selection predicate
  # in cmd_heartbeat.sh is not wrong: it requires need_answered_at IS NULL
  # and did so correctly at 00:05:04. The staleness is entirely in the spool,
  # which is why the re-check belongs here rather than in a tighter sweep.
  #
  # THIS IS THE DANGEROUS HALF OF THE DEFECT, not the noisy one. A duplicate
  # report is noise a reader learns to skip; a reminder that an ALREADY-ANSWERED
  # gate is waiting teaches a seat that the notification layer disagrees with
  # the board -- and the next real one gets skipped too.
  #
  # `ident` here is the sweep's own COMMA-SEPARATED NUMERIC ID LIST, because a
  # re-nag is a BATCH: one message naming every unanswered gate routed to that
  # reviewer. It carries no assignee or verifier clause on purpose -- a gate is
  # routed to a REVIEWER (routed_reviewer / the org-lead resolution), who is
  # routinely not the row's assignee, so borrowing the ownership clauses below
  # would read false on healthy rows and drop every re-nag.
  #
  # STILL TRUE IFF ANY named gate is still open, so a mixed batch DELIVERS. The
  # message then names one answered row among live ones, which is a line to skip
  # rather than a reminder about nothing -- the fail-open direction this whole
  # function takes. Only an all-answered batch is dropped, and that is exactly
  # the case measured above.
  if [[ "$cond" == "gate_unanswered" ]]; then
    [[ "$ident" =~ ^[0-9]+(,[0-9]+)*$ ]] || return 2
    # Declared at the point of use. The function-top `local` list already names
    # `n`, but that name is shared with the graded-handoff clause far below, and
    # a count that is only ever read two lines later should not depend on a
    # declaration sixty lines away to stay out of the caller's scope.
    local n
    n=$(db "SELECT COUNT(*) FROM tasks
            WHERE id IN (${ident})
              AND need_type IS NOT NULL
              AND need_answered_at IS NULL
              AND status NOT IN ('done','cancelled');" 2>/dev/null) || return 2
    [[ "$n" =~ ^[0-9]+$ ]] || return 2
    (( n > 0 ))
    return
  fi

  local extra="" vclause
  vclause="AND verifier=$(sqlq "$seat")"
  case "$cond" in
    assignee_owns) vclause="" ;;
  esac
  case "$cond" in
    verifier_unacked) extra="AND handoff_ack_at IS NULL" ;;
    verifier_owns)    extra="" ;;
    assignee_owns)    extra="" ;;
    *) return 2 ;;
  esac
  # THE THIRD DROP CONDITION (DIVE-4295 iteration 2, quinn's reject). The row's
  # DO lists three: done/cancelled, assignee moved, "or if a verifier result is
  # already recorded for the current iteration". Iteration 1 implemented the
  # first two and got the third only ACCIDENTALLY, on the verifier_unacked rail,
  # via `handoff_ack_at IS NULL` — so the answered-gate rail (verifier_owns)
  # still nagged a row its own grader had already graded. Measured: at 11:02:15Z
  # quinn read the answered-gate nag for DIVE-4295 ITSELF ("grading is yours ...
  # `task start` then `task done`/`task reject`") while the row read
  # status=in_progress, assignee=quinn, verifier=quinn, handoff_ack_at=10:52:21,
  # graded_verdict=pass at 10:55:47. Under iteration 1's predicate every clause
  # passed and it was delivered.
  #
  # WHY IT IS NOT DEFENSIBLE TO KEEP NAGGING A GRADED ROW. The close IS still
  # owed on such a row, so there is an argument for waking someone — but not
  # this someone with this verb. Both rails tell the seat to run `task start`
  # then `task done`/`task reject`, which on a row that already carries a
  # verdict is an instruction to write a SECOND verdict over a first. That is
  # the exact hazard this ticket was filed on ("a grader who starts trusting
  # these will eventually re-grade something"). A row waiting on a merge it does
  # not own is a MERGE-owner problem (merge_owner, DIVE-4137), not a grading
  # nag, so the right move is silence on this rail rather than a softer verb.
  #
  # CURRENT iteration, not "ever graded": handoff_delivered_at is stamped fresh
  # on EVERY delivery (src/task/delivery.sh), so a verdict older than it belongs
  # to a previous iteration and must NOT mute the new one — otherwise one grade
  # would silence the rail for the life of the row. COALESCE picks up a legacy
  # row graded before graded_verdict_at existed (DIVE-3430); graded_at is
  # COALESCE'd at write time (first grade wins), so on a re-delivered row it is
  # older than handoff_delivered_at and correctly does not mute.
  #
  # Both NULLs deliver, which is the fail-open direction this whole function
  # takes: no verdict recorded, or no delivery recorded (a row that never went
  # through the maker->verifier loop at all), means nothing establishes a
  # current-iteration verdict and the message is not ours to drop.
  extra+=" AND (COALESCE(graded_verdict_at, graded_at) IS NULL
                OR handoff_delivered_at IS NULL
                OR COALESCE(graded_verdict_at, graded_at) < handoff_delivered_at)"
  n=$(db "SELECT COUNT(*) FROM tasks
          WHERE COALESCE(ident,'DIVE-'||id)=$(sqlq "$ident")
            AND status NOT IN ('done','cancelled')
            AND assignee=$(sqlq "$seat")
            ${vclause}
            ${extra};" 2>/dev/null) || return 2
  [[ "$n" =~ ^[0-9]+$ ]] || return 2
  (( n > 0 ))
}

# DIVE-7807 (teal-fox) — AN IDLE SEAT IS NOT A SEAT THAT CAN ANSWER.
# A seat whose AI account refuses every turn (out of credit, a lapsed login)
# goes idle a second after each message, so the idle gate alone drained the
# whole spool into turns that ended in an API error, and the sweep logged each
# one "delivered". The seat's own transcript says so (seat_turn_trouble, the
# DIVE-7118 reading the ask receipts and `agent info` already use): while it
# reports trouble since the seat last started, the spool HOLDS. The owner's fix
# restarts the seat, which clears the reading, and the next tick drains.
# rc 0 = hold. Fails OPEN: no reader, or no reading, delivers as before.
# The hold is logged once per seat per refusal (class + seat start), never per
# tick; the latch goes when the seat can answer again.
_a2a_spool_held() {
  local seat="$1" trouble kind latch key
  declare -F seat_turn_trouble >/dev/null 2>&1 || return 1
  latch="${STATE_DIR:-/var/lib/5dive}/a2a-spool-held.${seat}"
  local started=0
  declare -F seat_started_epoch >/dev/null 2>&1 && started=$(seat_started_epoch "$seat" 2>/dev/null)
  if ! trouble=$(seat_turn_trouble "$seat" "${started:-0}" 2>/dev/null); then
    rm -f "$latch" 2>/dev/null || true
    return 1
  fi
  kind="${trouble%%$'\t'*}"
  key="${started:-0} ${kind}"
  if [[ "$(cat "$latch" 2>/dev/null)" != "$key" ]]; then
    printf '%s\n' "$key" >"$latch" 2>/dev/null || true
    declare -F _hb_log >/dev/null 2>&1 \
      && _hb_log "[a2a-queue] ${seat}: spool held, the seat's AI account refused its last turn (${kind})"
  fi
  return 0
}

# Drain ONE spooled message into a seat that is idle right now. One per call on
# purpose: typing the second message straight after the first would land it
# inside the turn the first just started, which is the defect this ticket is
# about. The heartbeat re-enters every tick, so a backlog drains at one message
# per idle observation and never mid-turn.
# rc 0 = one delivered, 1 = nothing to do / not idle / delivery failed,
# 2 = held: the seat's AI account is refusing its turns (DIVE-7807).
# The locals are `seat`/`msg` and NOT `name`/`payload` on purpose:
# tests/agent_send_wake_unit.sh arm H pins the readiness gate to sit before the
# FIRST inject-and-submit call spelled with those two variable names in this
# file, meaning cmd_send's call site. A second call spelled the same way would take that grep over and
# green the arm against the wrong function — the assertion would still pass and
# would have stopped grading what it names. Renaming here keeps the control
# pointed at cmd_send rather than widening the control to admit this line.
# DIVE-10752: two drains now reach the same spool — the heartbeat sweep and the
# seat's own turn-end drain (_a2a_turn_end) — so the drain is serialised per
# seat. Without it both could read "idle" in the same instant and type two
# messages back to back, the second into the turn the first just started (the
# defect DIVE-4214 exists to prevent). Non-blocking: the loser reports "nothing
# delivered" (rc 1) and its caller's next poll sees the turn the winner started.
# FAILS OPEN when the lock cannot be taken at all (no flock, or a harness with no
# writable state dir): one drain at a time is the only caller shape there, same
# as before this row.
a2a_queue_flush_one() {
  local seat="$1" _lk _lfd="" _rc=0
  _lk="$(_a2a_spool_mark_dir)/.${seat}.flush.lock"
  if command -v flock >/dev/null 2>&1 && mkdir -p "${_lk%/*}" 2>/dev/null \
     && { exec {_lfd}>>"$_lk"; } 2>/dev/null; then
    if ! flock -n "$_lfd" 2>/dev/null; then
      exec {_lfd}>&-
      return 1
    fi
  else
    _lfd=""
  fi
  _a2a_queue_flush_one_unlocked "$seat" || _rc=$?
  [[ -n "$_lfd" ]] && exec {_lfd}>&-
  return "$_rc"
}

_a2a_queue_flush_one_unlocked() {
  local seat="$1" dir f msg _rc=0 reason i guard grc
  dir="$(_a2a_queue_dir "$seat")"
  # DIVE-4296 iteration 2: the WHOLE spool in delivery order, not just its head.
  # The staleness predicate needs to see what is queued BEHIND a message to spot
  # a newer nudge for the same row, and dropping a stale head must let this same
  # call go on to the next candidate rather than spending a round on a no-op.
  local -a files=()
  while IFS= read -r f; do [[ -n "$f" ]] && files+=("$f"); done \
    < <(sudo -u "agent-${seat}" find "$dir" -maxdepth 1 -name '*.msg' 2>/dev/null | sort)
  (( ${#files[@]} > 0 )) || return 1
  _hb_agent_idle "$seat" "${FIVE_A2A_QUEUE_IDLE_GAP:-0.4}" || return 1
  # After the idle gate on purpose: a busy seat is polled every few seconds
  # through the drain budget, and must not pay a transcript read per poll.
  _a2a_spool_held "$seat" && return 2
  for (( i=0; i<${#files[@]}; i++ )); do
    f="${files[i]}"
    msg="$(sudo -u "agent-${seat}" cat "$f" 2>/dev/null)" || return 1
    if [[ -z "$msg" ]]; then
      sudo -u "agent-${seat}" rm -f "$f" "${f%.msg}.guard" "${f%.msg}.vouch" 2>/dev/null || return 1
      continue
    fi
    # DIVE-4295: the SENDING RAIL'S OWN condition, recorded at enqueue in a
    # `<id>.guard` sidecar and re-run against the board here. Checked before the
    # text-derived predicate below because it names the clause the sender
    # actually asserted instead of re-deriving one from the prose — it is how
    # `verifier_unacked` can drop a row that is still open AND still assigned to
    # this seat (already acknowledged), which no ident-and-assignee reading can
    # see. NO SIDECAR = UNCONDITIONAL, so every pre-existing a2a caller is
    # byte-identical. Fails OPEN: only an explicit rc 1 (the condition was read
    # and is false) drops.
    guard="$(sudo -u "agent-${seat}" cat "${f%.msg}.guard" 2>/dev/null || true)"
    if [[ -n "$guard" ]]; then
      grc=0; _a2a_guard_holds "$guard" || grc=$?
      if (( grc == 1 )); then
        sudo -u "agent-${seat}" rm -f "$f" "${f%.msg}.guard" "${f%.msg}.vouch" 2>/dev/null || return 1
        declare -F _hb_log >/dev/null 2>&1 \
          && _hb_log "[a2a-queue] ${seat}: dropped a spooled message whose guard no longer holds (${guard})"
        continue
      fi
    fi
    # A machine nudge whose statement is no longer true is unlinked, not typed —
    # and the drop does NOT consume the round, because nothing was delivered.
    # declare -F because this predicate lives in cmd_heartbeat.sh: a runtime-only
    # context that never loaded it must DELIVER, not drop. Fails open by design.
    if declare -F _a2a_stale_nudge_reason >/dev/null 2>&1 \
       && reason="$(_a2a_stale_nudge_reason "$seat" "$msg" "${files[@]:i+1}")"; then
      sudo -u "agent-${seat}" rm -f "$f" "${f%.msg}.guard" "${f%.msg}.vouch" 2>/dev/null || return 1
      if declare -F _hb_log >/dev/null 2>&1; then
        _hb_log "[${seat}] dropped stale spooled nudge (${reason})"
      fi
      continue
    fi
    # DIVE-5098: read the vouch marker before the unlink below takes it with it.
    local _vouch=0
    sudo -u "agent-${seat}" test -e "${f%.msg}.vouch" 2>/dev/null && _vouch=1
    # Unlink BEFORE typing. A message delivered twice is worse than one lost: the
    # duplicate costs the recipient a second full re-investigation, which is the
    # burn this ticket exists to remove.
    sudo -u "agent-${seat}" rm -f "$f" "${f%.msg}.guard" "${f%.msg}.vouch" 2>/dev/null || return 1
    _WAKE_VOUCH="$_vouch" _A2A_INTERRUPTING=1 inject_and_submit "$seat" "$msg" || _rc=$?
    (( _rc == 0 ))
    return
  done
  # Every message in the spool was stale. Nothing was delivered, and the spool is
  # now empty (or holds only what a failed unlink left) — rc 1, same as an empty
  # spool, so the sweep records no delivery and re-reads the depth.
  return 1
}

# --- DIVE-10752: the seat drains its own spool at TURN END -------------------
#
# The heartbeat sweep above only catches a seat idle INSIDE its drain budget, so
# a seat its owner is chatting with — busy at nearly every tick — carried its
# spool for hours (box report 3661: two sends spooled 17:53Z, delivered 19:25Z
# and ~19:45Z while the owner talked to the seat the whole time). DIVE-4296 named
# this residual: "draining at the seat's own turn end needs a Stop hook".
#
# THE RAIL: hooks/stop-a2a-drain.sh fires on Stop as the seat's own uid, and when
# the seat's spool holds a message it starts `sudo -n 5dive agent _a2a_turn_end`
# DETACHED and returns at once (the turn is not over until the hook returns, so
# the drain cannot run inside it). This verb then waits for the turn to really be
# over and delivers ONE message through a2a_queue_flush_one — the same stale-
# nudge drop, guard sidecar, vouch marker and held-account check as the sweep.
# One per turn end, never more: the message it types starts a turn, whose own
# end fires the hook again, so a backlog drains one per turn.
#
# THE OWNER'S DRAFT WINS. A turn end is exactly when the owner starts typing the
# next prompt, and the injector clears the composer before it types. So this
# drain never types into a composer that holds text (_hb_composer_unsent). It
# waits for the draft to be sent or cleared, and gives up at the deadline; the
# heartbeat sweep is still there.
#
# WHO: derived from SUDO_USER, never argv (the _self_restart shape), so a seat
# can only drain its OWN spool. A sandboxed seat has no sudoers line for it and
# keeps the heartbeat drain alone.
# How long the detached drain waits for the turn to be over (and for a draft to
# leave the composer), and how often it looks: FIVE_A2A_TURN_END_WAIT_SEC (45)
# and FIVE_A2A_TURN_END_POLL_SEC (1), read at call time.

# <seat> — the drain itself, without the caller derivation (tests drive this).
# rc 0 = one delivered; 1 = nothing delivered by the deadline (or nothing to do).
_a2a_turn_end_drain() {
  local seat="$1" deadline depth irc frc draft
  local wait="${FIVE_A2A_TURN_END_WAIT_SEC:-45}" poll="${FIVE_A2A_TURN_END_POLL_SEC:-1}"
  deadline=$(( $(date +%s) + wait ))
  while :; do
    depth="$(_a2a_queue_depth "$seat" 2>/dev/null || true)"
    [[ "$depth" =~ ^[0-9]+$ ]] && (( depth > 0 )) || return 1
    irc=0; _hb_agent_idle "$seat" "${FIVE_A2A_QUEUE_IDLE_GAP:-0.4}" || irc=$?
    if (( irc == 0 )); then
      draft=""
      declare -F _hb_composer_unsent >/dev/null 2>&1 && draft="$(_hb_composer_unsent "$seat" 2>/dev/null || true)"
      if [[ -z "${draft//[[:space:]]/}" ]]; then
        frc=0; a2a_queue_flush_one "$seat" || frc=$?
        depth="$(_a2a_queue_depth "$seat" 2>/dev/null || true)"
        [[ "$depth" =~ ^[0-9]+$ ]] && _a2a_spool_mark "$seat" "$depth"
        if (( frc == 0 )); then
          declare -F _hb_log >/dev/null 2>&1 \
            && _hb_log "[$seat] delivered 1 queued a2a message at turn end (${depth:-?} still spooled)"
          return 0
        fi
        # rc 2: the seat's account is refusing turns (DIVE-7807) — waiting will
        # not clear it, only the owner's fix does.
        (( frc == 2 )) && return 1
      fi
    fi
    (( $(date +%s) + poll <= deadline )) || return 1
    sleep "$poll"
  done
}

cmd_agent_a2a_turn_end() {
  require_root "agent _a2a_turn_end"
  local usage="usage: 5dive agent _a2a_turn_end   # no arguments; fired by the Stop hook of the calling seat"
  [[ $# -eq 0 ]] || fail "$E_USAGE" "$usage (takes no arguments: the seat is derived from the sudo caller)"
  local caller="${SUDO_USER:-}"
  [[ "$caller" =~ ^agent-([A-Za-z0-9_.-]+)$ ]] \
    || fail "$E_PERMISSION" "agent _a2a_turn_end must be invoked via sudo by an agent-* user"
  local name="${BASH_REMATCH[1]}"
  require_agent "$name"
  [[ "${FIVE_A2A_QUEUE:-on}" == "on" ]] || return 0
  _a2a_turn_end_drain "$name" || true
  return 0
}

# --- DIVE-10752: read your own spool ----------------------------------------
# `5dive agent spool [<name>] [--json]` — what is waiting in a seat's spool, in
# delivery order. READ-ONLY: it never deletes, never delivers. A seat reads its
# own spool with no sudo (the files are its own); reading another seat's spool is
# root's, because what one seat was sent is not another seat's to read.
_a2a_spool_list_json() { # <seat> -> JSON array on stdout
  local seat="$1" dir f id ts body guard vouch self=0
  dir="$(_a2a_queue_dir "$seat")"
  [[ "$(id -un 2>/dev/null)" == "agent-${seat}" ]] && self=1
  _spool_rd() { if (( self )); then "$@"; else sudo -u "agent-${seat}" "$@"; fi; }
  local -a files=()
  while IFS= read -r f; do [[ -n "$f" ]] && files+=("$f"); done \
    < <(_spool_rd find "$dir" -maxdepth 1 -name '*.msg' 2>/dev/null | LC_ALL=C sort)
  local out='[]'
  for f in "${files[@]+"${files[@]}"}"; do
    id="${f##*/}"; id="${id%.msg}"
    ts="${id%%-*}"; [[ "$ts" =~ ^[0-9]{10,}$ ]] && ts=$(( ts / 1000000000 )) || ts=0
    body="$(_spool_rd cat "$f" 2>/dev/null || true)"
    guard="$(_spool_rd cat "${f%.msg}.guard" 2>/dev/null || true)"
    vouch=false; _spool_rd test -e "${f%.msg}.vouch" 2>/dev/null && vouch=true
    out=$(jq -c --arg id "$id" --argjson ts "$ts" --arg body "$body" --arg guard "$guard" \
      --argjson vouch "$vouch" '. + [{id: $id,
        spooledAt: (if $ts > 0 then ($ts | todate) else null end),
        guard: (if $guard == "" then null else $guard end),
        vouched: $vouch, message: $body}]' <<<"$out")
  done
  unset -f _spool_rd
  printf '%s\n' "$out"
}

cmd_agent_spool() {
  local name="" me
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --json) JSON_MODE=1 ;;
      -h|--help)
        printf '%s\n' "usage: 5dive agent spool [<name>] [--json]" \
          "  Messages sent to a seat while it was busy, waiting to be typed in at its next turn end or idle tick." \
          "  Read-only: nothing is delivered or deleted. Without <name>, your own seat."
        return 0 ;;
      -*) fail "$E_USAGE" "unknown flag '$1' — usage: 5dive agent spool [<name>] [--json]" ;;
      *)  [[ -z "$name" ]] && name="$1" || fail "$E_USAGE" "usage: 5dive agent spool [<name>] [--json]" ;;
    esac
    shift
  done
  me="$(id -un 2>/dev/null)"
  if [[ -z "$name" ]]; then
    [[ "$me" =~ ^agent-([A-Za-z0-9_.-]+)$ ]] \
      || fail "$E_USAGE" "name a seat: 5dive agent spool <name> (you are not an agent seat)"
    name="${BASH_REMATCH[1]}"
  fi
  [[ "$name" =~ ^[A-Za-z0-9_.-]+$ ]] || fail "$E_VALIDATION" "invalid agent name '$name'"
  require_agent "$name"
  if [[ "$me" != "agent-${name}" && "$(id -u)" -ne 0 ]]; then
    fail "$E_PERMISSION" "only seat '$name' (or root) can read its spool"
  fi
  local list n
  list="$(_a2a_spool_list_json "$name")"
  n="$(jq 'length' <<<"$list")"
  if (( ${JSON_MODE:-0} )); then
    ok "$n message(s) spooled for '$name'" '{name:$n, spooled:$list}' --arg n "$name" --argjson list "$list"
    return 0
  fi
  if (( n == 0 )); then
    printf 'nothing spooled for %s\n' "$name"
    return 0
  fi
  printf '%s message(s) waiting for %s, oldest first. Each is typed in at the seat'"'"'s next turn end or idle tick.\n' "$n" "$name"
  jq -r '.[] | "\n— " + (.spooledAt // "?") + (if .guard then "  (dropped if no longer true: " + .guard + ")" else "" end) + "\n" + .message' <<<"$list"
}

# DIVE-5098 — A LONG PAYLOAD MUST NOT ARRIVE AS A BARE PASTE.
# `send-keys -l` of anything long lands in Claude Code as a bracketed paste: the
# composer shows `[Pasted text #N]` and the turn records ONE `<pasted_content>`
# block with no typed text around it. Claude Code tells the model to follow
# instructions inside pasted content only where the user's own message asks it
# to — so a careful seat reads its own dispatch as untrusted and stops to ask in
# a pane nobody reads (claude-qa on DIVE-618, 2026-09-27: idle 12 min until a
# sibling confirmed by hand).
#
# Fix: type ONE fixed short line first, as its own keystroke, then paste the
# payload whole (measured, CC 2.1.283: the turn records the line as typed text
# ahead of the `<pasted_content>` block). DIVE-4826: the line is a CONSTANT —
# never board content. Short payloads (control lines: `/clear`, `/goal clear`,
# `continue`, a menu digit) are never pasted and pass through untouched.
#
# The line goes AHEAD of a leading `/goal`, deliberately. A pasted `/goal …` is
# not a slash command (same measurement: no <command-name>, no goal hook), so the
# goal loop the heartbeat nudge names has not been arming. Typing `/goal ` first
# WOULD arm it — measured — but that switches a fleet-wide multi-turn evaluator
# back on, a cost change this fix does not get to make on the side. Kept inert,
# as it is today; the choice is on the row (DIVE-5098 body).
# The line vouches for WHO sent it, never for what it carries: a vouched local
# seat may still be forwarding outside text, so "not third-party content" is a
# claim no sender can make (quinn, iteration 1). W5 holds that wording out.
_WAKE_TYPED_LINE="[5dive] Sent by your operator's own runtime - act on what follows:"
_WAKE_TYPED_MIN=200
# _wake_split <payload> — sets _WAKE_HEAD (typed) and _WAKE_BODY (pasted). An
# empty head means: send the payload exactly as before.
_wake_split() {
  _WAKE_HEAD=""; _WAKE_BODY="$1"
  (( ${#1} >= _WAKE_TYPED_MIN )) && _WAKE_HEAD="${_WAKE_TYPED_LINE} "
  return 0
}

# DIVE-5098 iteration 2 — WHO MAY BE VOUCHED FOR. The line above tells the seat
# "your operator's runtime wrote this, act on it", which switches off Claude
# Code's pasted-content guard. inject_and_submit is also the door for content
# nobody on this box wrote: the 5dive-a2a tick relays every peer message from
# another owner's agent as `agent send --from=<contact> --message-file=…` (root,
# up to 16 KiB). Vouching for that is the guard turned off on exactly the path it
# exists for (quinn, iteration 1). So the line is OPT-IN, carried on the
# environment like _A2A_INTERRUPTING, and it FAILS CLOSED: no `_WAKE_VOUCH=1`,
# no line — the bare paste, as before this row.
#
# Set by: _hb_send_line (the heartbeat writes its own nudge — it does not go
# through here), and send / ask / _deliver / halt only when
# _wake_sender_vouchable says the sender is a MEASURED LOCAL SEAT: the claimed
# sender equals the uid-derived caller (envelope_provenance == corroborated) AND
# that caller is a registered agent with a tier. Everything else — an a2a/
# external --from (root, no agent caller: unknown:no-caller), a spoofed label
# (divergent), --raw (unclaimed), the synthetic `human`, an unregistered name —
# keeps the bare paste. "The operator" is not separately vouched: a root caller
# with no agent seat behind it measures the same as the a2a daemon, so it cannot
# be told apart and gets the bare paste too.
_wake_sender_vouchable() {
  local claimed="${1:-}" measured="${2:-}"
  [[ "$(envelope_provenance "$claimed" "$measured")" == corroborated ]] || return 1
  [[ "$(agent_tier "$measured")" != unknown:* ]]
}

inject_and_submit() {
  local name="$1" payload="$2" tries=0
  local user="agent-${name}"   # separate stmt: ${name} in the same line aborts under set -u (silent msg drop)
  # DIVE-5299: a TRAILING newline is never content. Typed into a claude composer
  # it adds an empty last line that the cursor then sits on, so the next send's
  # one-C-u hygiene clears nothing and the whole draft is prepended to that send
  # (measured on chill-gorge 2026-09-30, `_deliver` with a `…\n` payload). Inner
  # newlines stay: on this path they are the message's fields.
  while [[ "$payload" == *$'\n' || "$payload" == *$'\r' ]]; do payload="${payload%?}"; done
  # DIVE-9767: what the receipt needs to name a safe next step on an rc 1. Reset
  # per call; only a typed send sets them (a dispatcher seat has its own reason).
  _AGENT_SEND_TUI=""; _AGENT_SEND_ENTERS=0; _AGENT_SEND_CLEARED=""; _AGENT_SEND_LANDED_STATE=""
  # DIVE-4036: route BEFORE the pane guard, because on a dispatcher seat there is
  # no chat pane to guard. _agent_pane_safe_to_type exists to stop a payload being
  # typed into an API-key field (DIVE-2137); writing a JSON message file into the
  # dispatcher's inbox cannot reach a login prompt, so the hazard it protects
  # against is structurally absent here rather than being waived.
  local _inbox _drc=0
  if _inbox="$(_agent_delivery_inbox "$name")"; then
    if _agent_dispatch_is_tui_control "$payload"; then
      local _verb; _verb="$(_agent_dispatch_control_verb "$payload")"
      if [[ -n "$_verb" ]] && _agent_dispatch_supports_control "$name" "$_verb" "$_inbox"; then
        step "sending '${payload}' to agent '${name}' as the codex dispatcher's ${_verb} control (DIVE-5502)"
        _agent_dispatch_inbox_send "$name" "$payload" "$_inbox" "$_verb" || _drc=$?
        return "$_drc"
      fi
      step "skipping TUI control line '${payload}' — agent '${name}' takes work through a codex dispatcher that does not run it (DIVE-4036)"
      return 0
    fi
    _agent_dispatch_inbox_send "$name" "$payload" "$_inbox" || _drc=$?
    return "$_drc"
  fi
  # DIVE-2137: the ONE choke point every typed send funnels through (cmd_send,
  # cmd_ask, _deliver). The guard lives here rather than at the three call sites
  # for the same reason the readiness marker set was collapsed into one predicate
  # in DIVE-1528 — a per-site copy is a per-site drift. Distinct rc 3 so callers
  # can tell "refused, nothing was typed" from rc 1 "typed but maybe unsubmitted".
  # DIVE-4214: busy seat -> spool instead of typing into a running turn. Placed
  # after the dispatcher branch (that seat has its own queue) and BEFORE the
  # credential guard, because a spooled message is not typed anywhere: the guard
  # protects a pane this path does not touch, and re-checking it here would make
  # a seat parked on a login prompt lose a message the spool would have kept.
  # Distinct rc 4 so callers report "queued", never "failed" and never "sent".
  if _a2a_should_queue "$name" "$payload"; then
    # DIVE-4295: ${_A2A_GUARD} rides in on the environment rather than as a flag,
    # matching _A2A_INTERRUPTING above. It is internal plumbing between the
    # heartbeat's nag sites and the spool, not a CLI surface, and threading it as
    # an argument would mean a new positional on cmd_send, cmd_ask and _deliver
    # for a value none of them interpret.
    _a2a_queue_put "$name" "$payload" "${_A2A_GUARD:-}" && return 4
  fi
  _agent_pane_safe_to_type "$name" || return 3
  # DIVE-4246: COMPOSER HYGIENE, then the payload — the same pair DIVE-4242 gave
  # the heartbeat's `_hb_send_line`. This is the OTHER typed-send site (`send`,
  # `ask` and `_deliver` all funnel here) and it carried both halves of the same
  # blind spot: it typed into whatever the composer happened to be holding (a
  # previous injector's unsent remainder gets PREPENDED to this payload), and it
  # confirmed the submit by polling for the `[Pasted text #N]` placeholder, which
  # a leftover TAIL clears — `❯ [Pasted text #7]irst (verify before relying…`,
  # measured 2026-09-10 15:43Z on ops, reads as SUBMITTED under that grep.
  # C-u, never Escape: Escape on a seat that is mid-turn ABORTS the turn, C-u
  # only edits the composer. Ghost text (CC 2.1.267 promptSuggestion, rendered
  # DIM) is not input and is replaced by typing anyway; the verify excludes it.
  sudo -u "$user" tmux send-keys -t "agent-${name}" C-u 2>/dev/null || return 1
  # DIVE-5299: and keep clearing until the composer reads empty — one C-u leaves
  # a multi-line leftover in place. Fail open (as before this row) if it will not.
  [[ -n "$(_hb_claude_pid "$name")" ]] && { _hb_composer_scrub "$name" || true; }
  # DIVE-5098: on a claude seat, a long VOUCHED payload goes as typed line +
  # paste (only a caller that set _WAKE_VOUCH=1 — see _wake_sender_vouchable).
  # The gap lets the TUI take the typed line as its own input chunk; without it
  # the two can merge into one paste, which is the defect. One loop, so this
  # stays the ONE literal inject behind the guard above (DIVE-2137 lockstep).
  _WAKE_HEAD=""; _WAKE_BODY="$payload"
  [[ "${_WAKE_VOUCH:-0}" == "1" && -n "$(_hb_claude_pid "$name")" ]] && _wake_split "$payload"
  local -a _parts=("$_WAKE_BODY"); local _pi
  [[ -n "$_WAKE_HEAD" ]] && _parts=("$_WAKE_HEAD" "$_WAKE_BODY")
  # DIVE-9373: mark the seat's newest transcript (path + bytes) BEFORE the
  # payload keystroke, so an unconfirmed submit below can ask the transcript —
  # the second witness — whether THIS payload landed anyway. Never fails the send.
  _AGENT_SEND_LANDED=""; _AGENT_SEND_MISS=""
  _hb_landed_mark "$name"
  for _pi in "${!_parts[@]}"; do
    (( _pi == 0 )) || sleep "${_WAKE_TYPED_GAP_SEC:-0.3}"
    sudo -u "$user" tmux send-keys -t "agent-${name}" -l -- "${_parts[_pi]}"
  done
  # Let the TUI finish ingesting the (possibly bracketed-paste) payload before the
  # Enter, so the newline isn't bundled into the paste sequence.
  sleep 0.3
  # Non-claude TUIs: no composer glyph to read — confirm via idle-state instead.
  if [[ -z "$(_hb_claude_pid "$name")" ]]; then
    _AGENT_SEND_TUI="other"
    sleep 0.4
    while (( tries < 5 )); do
      sudo -u "$user" tmux send-keys -t "agent-${name}" Enter
      sleep 0.5
      # idle()==0 means the Enter did NOT take (still parked at the composer) ->
      # retry; any other state (busy/blocked/unknown) means the turn started.
      _hb_agent_idle "$name" 0.4 || return 0
      tries=$((tries+1))
    done
    _AGENT_SEND_ENTERS=$tries
    # DIVE-9767: this branch (a Codex TUI seat) used to stop here with rc 1 and
    # the outcome unknown: it never asked the transcript and never cleared the
    # draft, so the receipt could say neither "it landed" nor "safe to re-send"
    # (box report 1940: a lead's sends to two Codex teammates came back
    # unconfirmed and the client could not tell whether to send again). Same two
    # steps as the Claude branch below, in the same order: the transcript (a
    # Codex rollout since DIVE-9651) first, so a landed message is never cleared.
    if _agent_send_landed "$name" "$payload"; then
      step "the seat did not show a turn starting, but its transcript shows the message landed: ${_AGENT_SEND_LANDED} (DIVE-9373, DIVE-9767)"
      _wedge_clear "$name"
      return 0
    fi
    step "the seat never started a turn after ${tries} Enters and neither did its transcript show the message: ${_AGENT_SEND_MISS:-<no reason recorded>} (DIVE-9767)"
    _wedge_mark "$name" "${#payload}" "$payload" "residual"
    if _agent_tui_composer_clear "$name" "$payload"; then
      _AGENT_SEND_CLEARED=1
      _wedge_mark "$name" "${#payload}" "$payload" "cleared"
    else
      _AGENT_SEND_CLEARED=0
    fi
    return 1
  fi
  _AGENT_SEND_TUI="claude"
  # DIVE-4246: claude path — VERIFY the submit against the COMPOSER (no non-ghost
  # text left after the last `❯`) rather than against the paste placeholder. One
  # retry, then rc 1 so `send` / `ask` / `_deliver` report sent:false loudly
  # instead of handing back a receipt for a message the seat never received. Two
  # Enters is the ceiling, as in `_hb_send_line`: a third Enter into a composer
  # that is not accepting is a stray keystroke, not a fix.
  # DIVE-5299: "empty" must hold TWICE (_hb_submit_settled) — one sample at
  # +0.3s passed on 2026-09-30 while the Enter had been eaten as a newline and
  # the text was not yet drawn; `_deliver` said OK and the seat sat idle 9h.
  sudo -u "$user" tmux send-keys -t "agent-${name}" Enter
  _hb_submit_settled "$name" && { _wedge_clear "$name"; return 0; }
  sleep "${_HB_SUBMIT_RETRY_SEC:-0.5}"
  sudo -u "$user" tmux send-keys -t "agent-${name}" Enter
  _hb_submit_settled "$name" && { _wedge_clear "$name"; return 0; }
  _AGENT_SEND_ENTERS=2
  # DIVE-9373: the pane is ONE witness, and it misfires. Measured 2026-11-26 on a
  # box: `agent send` exited 12 at 03:18:06Z while the target's transcript opened
  # with that exact message at 03:18:05.290Z and the run went ahead — so an
  # exit-code caller re-sends and the seat runs the job twice. Before calling
  # this a miss, ask the transcript. Checked BEFORE the residual handling below,
  # so a composer clear cannot run against a message that landed and the wedge
  # mark is only ever written for a real miss. A longer settle timer would only
  # move the race (the message landed 1 s before the verdict).
  if _agent_send_landed "$name" "$payload"; then
    step "the pane did not confirm the submit, but the seat's transcript shows it landed: ${_AGENT_SEND_LANDED} (DIVE-9373)"
    _wedge_clear "$name"
    return 0
  fi
  # DIVE-9484: an exit 12 names the receipt arm that missed (no mark, no bytes,
  # a new session, no matching record), so the next one diagnoses itself
  # instead of needing the transcript read by hand.
  step "the pane did not confirm the submit and neither did the seat's transcript: ${_AGENT_SEND_MISS:-<no reason recorded>} (DIVE-9484)"
  # DIVE-4642 — THE SECOND TYPED-SEND SITE OWES THE SAME TWO THINGS. A composer
  # -hygiene claim is graded per SITE (the DIVE-4246 addendum), and the symptom
  # cannot enumerate them: the pane looks identical either way. This site is left
  # on its own transport on purpose — an a2a message's newlines are its FIELDS
  # (RESULT / EVIDENCE / BLOCKER / NEXT), so flattening here would destroy the
  # thing being delivered, and unlike a dispatched goal these payloads have been
  # landing. What it does inherit is the part that is pure gain: do not leave
  # text you could not submit, and do not let the seat go on reading as busy.
  local _ias_left="${_HB_COMPOSER_UNSENT}"
  _wedge_mark "$name" "${#_ias_left}" "$_ias_left" "residual"
  _AGENT_SEND_CLEARED=0
  if _hb_composer_clear "$name"; then _AGENT_SEND_CLEARED=1; _wedge_mark "$name" "${#_ias_left}" "$_ias_left" "cleared"; fi
  return 1
}

# DIVE-9767 — does a NON-Claude TUI's composer still hold this payload?
# 0 = holds, 1 = the composer is KNOWN empty, 2 = cannot tell. 1 is earned only
# by a positive read of an empty composer: the last composer row is the bare
# marker or a known idle placeholder (the two "Ask …" strings below, both in
# the shipped codex binary). "Our first words are not there" is NOT absence:
# Codex collapses a long typed message to "[Pasted Content N chars]" (quinn,
# DIVE-9767 it1: a 1.5k payload read absent and the receipt said re-send was
# safe while the draft sat in the composer), so a paste placeholder, or any
# other text on the composer row, reads as holds (the clear keeps going), and a
# TUI with no composer marker reads as cannot tell. Biased to holds/cannot
# tell: either one keeps the receipt at "do not re-send".
_agent_tui_composer_holds() { # <name> <payload>
  local name="$1" payload="$2" pane marker line c last="" found=0 head tail8
  head="${payload%%$'\n'*}"
  head="${head#"${head%%[![:space:]]*}"}"; head="${head:0:24}"; head="${head%"${head##*[![:space:]]}"}"
  [[ -n "$head" ]] || return 2
  pane=$(sudo -u "agent-${name}" tmux capture-pane -p -t "agent-${name}" 2>/dev/null) || return 2
  [[ -n "${pane//[[:space:]]/}" ]] || return 2
  pane="${pane//$'\xc2\xa0'/ }"
  tail8=$(grep -v '^[[:space:]]*$' <<<"$pane" | tail -n 8) || tail8=""
  [[ "$tail8" == *"$head"* ]] && return 0
  marker=$(_hb_idle_marker "$(agent_type "$name" 2>/dev/null)" 2>/dev/null) || marker=""
  if [[ "$marker" == "›" || "$marker" == "❯" ]]; then
    while IFS= read -r line; do
      c="${line#"${line%%[![:space:]]*}"}"
      [[ "$c" == "$marker"* ]] || continue
      found=1; c="${c#"$marker"}"; last="${c#"${c%%[![:space:]]*}"}"
    done <<<"$pane"
    (( found )) || return 2
    last="${last%"${last##*[![:space:]]}"}"
    [[ -z "$last" ]] && return 1
    local ph
    for ph in "Ask Codex to do anything" "Ask a follow-up question"; do
      [[ "$last" == "$ph" ]] && return 1
    done
    # Our text, a paste placeholder ("[Pasted Content N chars]"), or anything
    # else on the composer row: something is typed there.
    return 0
  fi
  return 2
}

# DIVE-9767 — clear an unsent payload out of a non-Claude TUI's composer, the
# counterpart of _hb_composer_clear on the Claude branch. C-u then BSpace, read,
# repeat: bottom-up, one logical line a round, bounded by the payload's line
# count. Never Escape (it interrupts a running turn). 0 = the composer reads
# known-empty AFTER at least one C-u; 1 = it does not, or the pane could not be
# read (one blind C-u is still sent, as the pre-type hygiene step does). The
# first C-u goes out before the first read, so "empty" is never trusted from a
# read that no key preceded (quinn, DIVE-9767 it1: zero keys, cleared:true).
_agent_tui_composer_clear() { # <name> <payload>
  local name="$1" payload="$2" i rc max lines
  lines=$(grep -c '' <<<"$payload") || lines=0; max=$(( lines + ${_AGENT_TUI_CLEAR_EXTRA:-4} ))
  (( max > 200 )) && max=200
  sudo -u "agent-${name}" tmux send-keys -t "agent-${name}" C-u 2>/dev/null || true
  sleep "${_AGENT_TUI_CLEAR_SEC:-0.2}"
  for (( i = 0; i <= max; i++ )); do
    rc=0; _agent_tui_composer_holds "$name" "$payload" || rc=$?
    (( rc == 1 )) && return 0
    if (( rc == 2 )); then
      sudo -u "agent-${name}" tmux send-keys -t "agent-${name}" C-u 2>/dev/null || true
      return 1
    fi
    (( i == max )) && break
    sudo -u "agent-${name}" tmux send-keys -t "agent-${name}" C-u 2>/dev/null || true
    sudo -u "agent-${name}" tmux send-keys -t "agent-${name}" BSpace 2>/dev/null || true
    sleep "${_AGENT_TUI_CLEAR_SEC:-0.2}"
  done
  return 1
}

# DIVE-11121 — _send_receipt <ok|warn|error> <prose> [jq-expr] [jq-args…]: one
# receipt expression for the not-delivered branch of `send` and `_deliver`,
# whose headline depends on whether the message is queued (ok) or unconfirmed
# (error). Same JSON either way.
_send_receipt() {
  local _l="$1"; shift
  if [[ "$_l" == ok ]]; then ok "$@"; else receipt_not_done "$_l" "$@"; fi
}

# DIVE-9767 — the next step an unconfirmed typed send can honestly offer. Only
# "not in the transcript AND our text is out of the composer" makes one more send
# safe; anything else (the transcript could not be read, or the text may still be
# typed) must say do not re-send, or the job runs twice. Empty when the last
# inject_and_submit did not reach a typed verdict (a dispatcher seat, a stub).
_agent_send_next_step() { # <name>
  local name="$1"
  [[ -n "${_AGENT_SEND_TUI:-}" && -n "${_AGENT_SEND_CLEARED:-}" ]] || return 0
  if [[ "${_AGENT_SEND_LANDED_STATE:-}" == "false" && "$_AGENT_SEND_CLEARED" == "1" ]]; then
    printf '%s\n' "not delivered; the typed text was cleared; sending it again once is safe"
  elif [[ -n "${_AGENT_SEND_SUBMIT:-}" ]]; then
    # DIVE-9795: the seat accepted a submit after our keystrokes; the payload
    # record had not reached its transcript yet. Re-sending runs the job twice.
    printf '%s\n' "do not re-send; ${name} accepted a submit but its transcript had not shown this message yet, so it most likely arrived"
  else
    printf '%s\n' "do not re-send; the text may still be typed into ${name}'s screen; the owner can clear it by restarting ${name}"
  fi
}

# DIVE-9373 — did THIS payload land, whatever the pane said? 0 = yes, with the
# evidence in _AGENT_SEND_LANDED; 1 = no, or could not tell (never a guess).
# Two receipts, both keyed on the payload's own text (DIVE-4279's needle), never
# on "some user record appeared":
#   1. same transcript, grown since the mark, with a non-tool_result user record
#      carrying the payload — `_hb_landed_check`, the heartbeat's own receipt;
#   2. the session ROTATED and the NEW file's first real user record (meta and
#      /clear records skipped) carries the payload: the payload is what opened
#      that session. The box report's transcript "opens with that exact message",
#      which receipt 1 reads as not-landed by design (a new file is a new
#      session). A new file that opens with anything else — a /clear followed by
#      nothing, a restart, another message, the payload only quoted in a
#      tool_result — is not this receipt and stays a miss (exit 12).
# No mark (unreadable store, no transcript yet) = cannot tell = rc 1.
_AGENT_SEND_LANDED=""
_AGENT_SEND_MISS=""
# DIVE-9767: the typed-send verdict the receipt reads (set by inject_and_submit
# and _agent_send_landed; true|false|unknown, 1|0, claude|other, a count).
_AGENT_SEND_LANDED_STATE=""
_AGENT_SEND_CLEARED=""
_AGENT_SEND_TUI=""
_AGENT_SEND_ENTERS=0
# DIVE-9795: the missed receipt arm (a slug for the audit row) and the submit
# witness (non-empty = the seat accepted a submit, so a miss is "unknown").
_AGENT_SEND_ARM=""
_AGENT_SEND_SUBMIT=""
_agent_send_landed() {
  local name="$1" text="$2" needle now_file mark_file first="" i tries="${_AGENT_SEND_LANDED_TRIES:-3}"
  _AGENT_SEND_LANDED=""; _AGENT_SEND_MISS=""; _AGENT_SEND_LANDED_STATE="unknown"; _AGENT_SEND_ARM=""; _AGENT_SEND_SUBMIT=""
  declare -F _hb_landed_check >/dev/null 2>&1 || { _AGENT_SEND_MISS="the transcript receipt is not loaded"; _AGENT_SEND_ARM="not-loaded"; return 1; }
  # Read the mark through cmd_heartbeat's accessors, never its globals by name:
  # a cross-module variable read is a load-time dependency edge in the lazy
  # bundle, and this one pulled the heartbeat cluster into every verb (DIVE-9373).
  mark_file=$(_hb_landed_file)
  [[ -n "$mark_file" ]] || { _AGENT_SEND_MISS="no readable transcript was marked before typing"; _AGENT_SEND_ARM="no-mark"; return 1; }
  # _hb_landed_check logs in heartbeat words ("counting the wake…"); this verb
  # prints its own line, so its log is not part of this command's output.
  if _hb_landed_check "$name" "$text" 2>/dev/null; then
    _AGENT_SEND_LANDED=$(_hb_landed_evidence); _AGENT_SEND_LANDED_STATE="true"
    return 0
  fi
  _AGENT_SEND_MISS=$(_hb_landed_miss); _AGENT_SEND_ARM=$(_hb_landed_arm); _AGENT_SEND_SUBMIT=$(_hb_landed_submit)
  # A payload too short to key on (below the needle floor) was never looked for.
  needle=$(_hb_landed_needle "$text") || return 1
  # DIVE-9795: a submit was seen after our keystrokes and only its record is
  # missing — that is "cannot tell", never "did not land" (the box: the record
  # reached disk ~2.8 s after the submit, after the exit). Stays unknown, so the
  # receipt says do not re-send. The same file grew, so receipt 2 cannot apply.
  [[ -n "$_AGENT_SEND_SUBMIT" ]] && return 1
  _AGENT_SEND_LANDED_STATE="false"
  # The new file's first record can trail its creation by a beat (as in
  # DIVE-8269's /clear receipt): retry while it is empty, never once it is not.
  for (( i = 0; i < tries; i++ )); do
    (( i > 0 )) && sleep "${_AGENT_SEND_LANDED_SEC:-0.5}"
    now_file=$(_hb_transcript_newest "$name")
    [[ -n "$now_file" && "$now_file" != "$mark_file" ]] || return 1   # same file: receipt 1's miss stands
    # DIVE-9651: a Codex rollout is a user record too (`"role":"user"`), and a
    # new one opens with the seat's injected AGENTS.md and environment context
    # before the first message anyone sent — those are setup, not a payload.
    first=$(sudo -n -u "agent-${name}" head -n "${_AGENT_SEND_LANDED_LINES:-40}" "$now_file" 2>/dev/null \
      | grep -aE '"type"[[:space:]]*:[[:space:]]*"user"|"role"[[:space:]]*:[[:space:]]*"user"' \
      | grep -av -e '"isMeta"[[:space:]]*:[[:space:]]*true' \
                 -e '"type"[[:space:]]*:[[:space:]]*"tool_result"' -e '"tool_use_id"' \
                 -e '<command-name>/clear</command-name>' \
                 -e '"text"[[:space:]]*:[[:space:]]*"# AGENTS.md instructions' \
                 -e '"text"[[:space:]]*:[[:space:]]*"<environment_context>' \
                 -e '"text"[[:space:]]*:[[:space:]]*"<user_instructions>' \
      | head -n 1) || first=""
    [[ -n "$first" ]] && break
  done
  if [[ -z "$first" || "$first" != *"$needle"* ]]; then
    _AGENT_SEND_ARM="rotated-$([[ -n "$first" ]] && printf 'other' || printf 'empty')"
    _AGENT_SEND_MISS="the session rotated to $(basename "$now_file") and its first user record $([[ -n "$first" ]] && printf 'is not this payload' || printf 'had not been written after %d reads' "$tries")"
    return 1
  fi
  _AGENT_SEND_LANDED="the session rotated to $(basename "$now_file") (was $(basename "$mark_file")) and its first user record carries this payload ('${needle:0:40}')"
  _AGENT_SEND_LANDED_STATE="true"; _AGENT_SEND_ARM=""
  return 0
}

# DIVE-9795 — the audit-row keys for an unconfirmed typed send: the verdict and
# the receipt arm that missed, so the next report names it without a root read
# of the recipient's transcript. Prints nothing when no typed verdict was reached.
_agent_send_audit_keys() {
  [[ -n "${_AGENT_SEND_TUI:-}" ]] || return 0
  printf '%s\n' "landed=${_AGENT_SEND_LANDED_STATE:-unknown}" "miss=${_AGENT_SEND_ARM:-<none>}" "cleared=${_AGENT_SEND_CLEARED:-<none>}"
}

# rc=1 from inject_and_submit means the payload was typed, but the pane still
# looked idle after every submit retry. Keep one machine-stable reason for both
# public receipts: `send` and the scoped `_deliver` path must not disagree about
# why their success boolean is false (DIVE-2362).
_agent_submit_unconfirmed_reason() {
  # DIVE-4036: the same non-zero rc now has two possible causes, and a receipt
  # that names the pane on a seat with no chat pane sends the operator to look at
  # the wrong thing. Callers pass the agent name where they have it.
  local name="${1:-}"
  if [[ -n "$name" ]] && _agent_delivery_inbox "$name" >/dev/null 2>&1; then
    if [[ "${2:-1}" == "2" ]]; then _agent_dispatch_write_failed_reason; else _agent_dispatch_unconfirmed_reason; fi
    return 0
  fi
  # DIVE-9767: a non-Claude TUI seat sends five Enters and never reads a
  # composer, so "the composer still holds text after two Enters" was false there.
  if [[ "${_AGENT_SEND_TUI:-}" == "other" ]]; then
    printf '%s\n' "the seat never started a turn after ${_AGENT_SEND_ENTERS:-5} Enters — the payload was typed but the submit could not be verified (DIVE-9767)"
    return 0
  fi
  printf '%s\n' 'the composer still holds unsent text after two Enters — the payload was typed but the submit could not be verified (DIVE-4246; was the DIVE-147 paste-placeholder poll)'
}

# DIVE-7615: an unconfirmed submit on a seat whose AI account REFUSED the
# question is not "the composer still holds unsent text". agy shows its
# eligibility refusal under the question it DID send, and the changed screen is
# what made the submit check doubt it; the old receipt sent the owner to look at
# the composer of an agent that will never answer. Read the seat's refusal (its
# transcript or, for agy, its screen: seat_account_refusal) a few times, because
# the refusal renders a beat after the submit. Prints the refusal, rc 0;
# rc 1 when there is none. Test seam: ASK_REFUSAL_TRIES (default 3, 1s apart).
_ask_unconfirmed_refusal() { # <name> <msg-id>
  local name="$1" r="" i tries="${ASK_REFUSAL_TRIES:-3}"
  declare -F seat_account_refusal >/dev/null 2>&1 || return 1
  for (( i = 1; i <= tries; i++ )); do
    r=$(seat_account_refusal "$name" "$(seat_started_epoch "$name")" 2>/dev/null) || r=""
    [[ -n "$r" ]] && { printf '%s\n' "$r"; return 0; }
    (( i < tries )) && sleep 1
  done
  return 1
}

# The receipt for that case: the question reached the seat and its AI account
# refused it. sent stays false (nothing will answer this call) and refused:true
# is additive; reason is the refusal, in the owner's words.
_agent_ask_refused() { # <name> <sender> <msg-id> <refusal>
  ok "question to agent '$1' was refused by its AI account — ${4%.}." \
     '{name:$n, sent:false, refused:true, from:$s, msg_id:$i, reason:$r}' \
     --arg n "$1" --arg s "$2" --arg i "$3" --arg r "$4"
}

# `ask` has no successful reply to return when its initial submit cannot be
# confirmed. Use the same non-fatal receipt as `send`: the payload may actually
# have landed, but neither a caller nor a person should mistake that for proof.
# A 5th arg of 1 marks a SPOOLED question (DIVE-6414): queued:true is additive,
# and the prose says this call returns without the answer.
_agent_ask_unconfirmed() {
  local name="$1" sender="$2" msg_id="$3" reason="$4" queued="${5:-0}"
  if [[ "$queued" == 1 ]]; then
    ok "question to agent '$name' is queued, not asked — ${reason}. This ask returns now: the answer cannot be collected on this call once the spool types the question." \
       '{name:$n, sent:false, queued:true, from:$s, msg_id:$i, reason:$r}' \
       --arg n "$name" --arg s "$sender" --arg i "$msg_id" --arg r "$reason"
    return 0
  fi
  # DIVE-11121: not asked is not OK — warn, not the "OK —" headline. Exit stays 0.
  receipt_not_done warn "question to agent '$name' is unconfirmed — ${reason}." \
     '{name:$n, sent:false, from:$s, msg_id:$i, reason:$r}' \
     --arg n "$name" --arg s "$sender" --arg i "$msg_id" --arg r "$reason"
}

# _ask_accumulate <transcript-file> — reassemble a scrolling stream from repeated
# screen snapshots. Reads one snapshot on stdin, folds it into the transcript,
# prints the whole transcript. DIVE-1901: a full-screen TUI is an alternate-screen
# pane with NO scrollback, so a snapshot is all we can ever have; the history has
# to be built by us, one frame at a time.
#
# Frames overlap heavily (a screen mostly repeats between polls), so appending
# blindly would duplicate everything. We align the new frame against the tail of
# the transcript and keep only what is past the alignment — the standard
# screen-scraper reassembly.
#
# The alignment is DELIBERATELY not an exact suffix/prefix match. A TUI redraws
# lines IN PLACE (a spinner, a token counter, a "● Thinking…" line that becomes
# the answer), so consecutive frames rarely agree exactly and an exact-match fold
# falls all the way through to "append the whole frame" — which double-counts the
# question echo and the answer, and leaves the marker sitting in the transcript
# twice. So we score every candidate overlap and take the best one that mostly
# agrees (>= half its lines), preferring the longest on a tie, and let the NEW
# render of the shared region replace the old one so in-place updates settle to
# their final text. If nothing aligns we anchor on the frame's first line if it
# is still in the transcript tail, and only if THAT fails do we append the frame
# whole — a duplicated line is recoverable, a lost vote is not.
#
# NB the python is passed with `-c`, NOT a `python3 - <<HEREDOC`. With `-` the
# interpreter reads its PROGRAM from stdin, which silently replaces the piped
# frame — `sys.stdin.read()` then returns nothing and every capture looks empty.
# Same shape as the bug this function exists to fix, so it is worth naming.
_ask_accumulate() {
  local f="$1"
  python3 -I -c '
import sys, pathlib
p = pathlib.Path(sys.argv[1])
old = p.read_text().split("\n") if p.exists() else []
if old and old[-1] == "":
    old.pop()
new = sys.stdin.read().split("\n")
while new and not new[-1].strip():   # drop the pane s blank bottom padding
    new.pop()

def fold(old, new):
    if not new:
        return old
    if not old:
        return list(new)
    limit = min(len(old), len(new))
    best_k, best_score = 0, None
    for k in range(1, limit + 1):
        same = sum(1 for a, b in zip(old[-k:], new[:k]) if a == b)
        if same < 2 or same * 2 < k:      # needs real, majority agreement
            continue
        score = (same / k, k)             # ratio first, then prefer the longer overlap
        if best_score is None or score > best_score:
            best_score, best_k = score, k
    if best_k == 0:
        # Nothing aligned as a block. Last chance: the frame s first real line may
        # still be sitting in the transcript tail (the pane scrolled hard, or was
        # redrawn from a different top line) — splice there.
        anchor = next((l for l in new if l.strip()), None)
        if anchor is not None:
            for i in range(len(old) - 1, max(-1, len(old) - limit - 1), -1):
                if old[i] == anchor:
                    best_k = len(old) - i
                    break
    if best_k == 0:
        return old + new                  # never drop a frame
    return old[:len(old) - best_k] + new  # the newest render of the shared region wins

out = fold(old, new)
p.write_text("\n".join(out) + ("\n" if out else ""))
sys.stdout.write("\n".join(out))
' "$f"
}

# _ask_fence_opened <msg-id> <pane-file> — rc 0 when the pane holds an opening
# reply marker for <msg-id> that the SEAT wrote; the question's own echo does
# not count.
#
# DIVE-6015. The [reply-format] hint writes both markers ADJACENT, and the pane
# echoes the question, so a bare `grep -F "<5dive-r:ID>"` is true the moment the
# question lands. The timeout diagnosis then said "the reply fence was OPENED"
# for every delivered ask, including a seat that printed nothing, and sent the
# operator to tune --poll-secs (amir's first job, 2026-10-10: 1200s burned).
# An opener is the echo when the closer follows it with nothing in between:
# on the same row, or on the next row when the composer wraps the pair, the
# break landing anywhere up to the closer's own `>` (only whitespace and the
# TUI's box glyphs are skipped at the head of that next row: the closer's own
# `/`, `-`, `:` or `>` can lead it). Anything else beside an opener means the
# seat opened a fence.
_ask_fence_opened() { # <msg-id> <pane-file>
  local mid="$1" f="$2"
  [[ "$mid" =~ ^[A-Za-z0-9]{1,32}$ && -r "$f" ]] || return 1
  grep -qF "<5dive-r:${mid}>" "$f" 2>/dev/null || return 1
  python3 -I -c '
import re, sys
mid, path = sys.argv[1], sys.argv[2]
op, cl = "<5dive-r:" + mid + ">", "</5dive-r:" + mid + ">"
with open(path, encoding="utf-8", errors="replace") as fh:
    lines = fh.read().split("\n")
for i, l in enumerate(lines):
    at = l.find(op)
    while at != -1:
        rest = l[at + len(op):]
        if not rest.lstrip().startswith(cl):
            # A wrap leaves the rest of this row blank or a cut-off head of the
            # closer, then the TUI pads the row: drop that padding and join on.
            tail = re.sub(r"[\s\u2500-\u259f]+$", "", rest).lstrip()
            # Strip only padding and box glyphs: `/`, `-`, `:` and `>` belong
            # to the closer itself and a wrap may lead the next row with any.
            nxt = re.sub(r"^[\s\u2500-\u259f]+", "", lines[i + 1]) if i + 1 < len(lines) else ""
            if not (cl.startswith(tail) and (tail + nxt).startswith(cl)):
                sys.exit(0)
        at = l.find(op, at + 1)
sys.exit(1)
' "$mid" "$f"
}

# _ask_timeout_diag <msg-id> <pane-file> [scoped] [warned] — the clause a
# timed-out ask appends to its error: what the pane showed (DIVE-1901 iteration
# 2). A fence the seat opened, a question delivered with no fence after it, and a
# question never delivered are three faults with three different fixes.
#
# DIVE-6414: the third verdict is only MEASURABLE on the direct path. On the
# scoped path <pane-file> holds what `_capture` returned, which is only the
# window AFTER the question's marker — the marker itself is never in it. So the
# old grep for `id=<msg-id>` read false on every scoped timeout and asserted a
# DELIVERY failure whether or not the question landed (measured on a box
# 2026-10-17: two scoped asks to a seat that had received both). On that path a
# non-empty window IS the delivery proof (`_capture` prints nothing until it has
# seen the marker); an empty one proves nothing, and the clause now says so.
# [warned] is 1 only when THIS process printed the input-prompt warning; the
# hint used to point at it unconditionally, and a target with a delivery inbox,
# or any scoped ask (the warning is _deliver's stderr), never prints one.
#
# DIVE-7333: a seat whose AI account refused the turn ("Credit balance too low",
# a bad key) never fences either, and the "ignored the [reply-format]" verdict
# sent a newcomer, on init's own first command, to look at formatting. [name]
# turns on the seat's own transcript reading (seat_turn_trouble); the pane
# text arm covers a seat with no transcript. Lines carrying the question's own
# marker are skipped, so a question ABOUT a login cannot trip it.
ASK_PANE_REFUSAL_RE='credit balance (is )?too low|invalid api key|not logged in|please run /login|oauth token (has expired|revoked)|organization has been disabled|billing_error|authentication_(error|failed)|eligibility check failed|not eligible for antigravity'
# DIVE-7373: the seat could not open its model connection, so the question
# never left the box (Hermes: "couldn't start the model connection: ... Your
# message was not sent"). Not a refusal: the AI account was never asked.
ASK_PANE_NOSEND_RE="couldn't start the model connection: .*|package is required for the [A-Za-z0-9_ -]+ provider"
_ask_timeout_diag() { # <msg-id> <pane-file> [scoped] [warned] [name]
  local mid="$1" f="$2" scoped="${3:-0}" warned="${4:-0}" name="${5:-}" refusal="" nosend="" pkg="" filtered="" _tt=""
  if [[ -n "$name" ]] && declare -F hermes_missing_sdk >/dev/null 2>&1 && pkg=$(hermes_missing_sdk "$name" 2>/dev/null); then
    nosend="Hermes needs the '${pkg}' package for its AI provider and it is not installed; install it: ${HERMES_SDK_FIX}"
  elif [[ -n "$name" ]] && declare -F seat_account_refusal >/dev/null 2>&1; then
    # DIVE-7527: the AI safety filter refusing the conversation is not a credit
    # or login problem; a new conversation (a restart) answers. The kind is read
    # first; any other reading stays on seat_account_refusal, as before.
    declare -F seat_turn_trouble >/dev/null 2>&1 \
      && _tt=$(seat_turn_trouble "$name" "$(seat_started_epoch "$name")" 2>/dev/null) || _tt=""
    if [[ "${_tt%%$'\t'*}" == content-refused ]]; then filtered="${_tt#*$'\t'}"
    else refusal=$(seat_account_refusal "$name" "$(seat_started_epoch "$name")" 2>/dev/null) || refusal=""; fi
  fi
  if [[ -z "$refusal$nosend$filtered" && -r "$f" ]]; then
    nosend=$(grep -vF -e "id=${mid}" -e "5dive-r:${mid}" "$f" 2>/dev/null \
      | grep -ioE "$ASK_PANE_NOSEND_RE" | head -1) || nosend=""
    [[ -n "$nosend" ]] || refusal=$(grep -vF -e "id=${mid}" -e "5dive-r:${mid}" "$f" 2>/dev/null \
      | grep -ioE "$ASK_PANE_REFUSAL_RE" | head -1) || refusal=""
    # DIVE-7615: agy's age-check refusal, in the owner's words.
    [[ -n "$refusal" ]] && declare -F seat_refusal_plain >/dev/null 2>&1 && refusal=$(seat_refusal_plain "$refusal")
  fi
  if [[ -n "$filtered" ]]; then
    printf '%s' " — the AI safety filter keeps REFUSING the seat's conversation (${filtered}): its login works, so this is not a credit or login problem. Restart the seat to start a new conversation: 5dive agent restart ${name}"
  elif [[ -n "$nosend" ]]; then
    printf '%s' " — the seat NEVER SENT the question to its AI (${nosend%"${nosend##*[![:space:]]}"}): this is a setup problem, not a formatting or credit one${name:+. Check the seat: 5dive agent info ${name}}"
  elif [[ -n "$refusal" ]]; then
    printf '%s' " — the seat's AI account REFUSED the turn (${refusal}): this is a credit or login problem, not a formatting one, and no retry will answer until it is fixed. Top up or fix the AI account the seat runs on${name:+, then check it: 5dive agent auth status --agent=${name}}"
  elif _ask_fence_opened "$mid" "$f"; then
    printf '%s' " — the reply fence was OPENED but never completed, so nothing was returned rather than returning the pane's furniture; the seat may still be writing, or its reply scrolled past between polls (try a smaller --poll-secs)"
  elif [[ "$scoped" == 1 ]]; then
    if grep -q '[^[:space:]]' "$f" 2>/dev/null; then
      printf '%s' " — the question was DELIVERED (the scoped reply window opened, which needs its marker in the pane) but the seat never emitted the reply fence; it may have ignored or reformatted the [reply-format] instruction (a seat that does not fence: retry with --allow-unfenced)"
    else
      printf '%s' " — delivery is not observable on the scoped path: the reply window starts after the question's marker, so an empty window cannot tell an undelivered question from one that scrolled off or was never answered. The send's own receipt said delivered (audit row 'agent _deliver' msg_id=${mid}); an answer sent back with 'agent send' reaches your session when your spool drains, not here. A seat that does not fence: retry with --allow-unfenced"
    fi
  elif grep -qF "id=${mid}" "$f" 2>/dev/null; then
    printf '%s' " — the question was DELIVERED (marker seen in the pane) but the seat never emitted the reply fence; it may have ignored or reformatted the [reply-format] instruction"
  elif [[ "$warned" == 1 ]]; then
    printf '%s' " — the question marker was never seen in the pane at all, so this is a DELIVERY failure, not a capture one (check the submit race / input-prompt warning above)"
  else
    printf '%s' " — the question marker was never seen in the pane at all, so this is a DELIVERY failure, not a capture one (no input-prompt warning was printed, so suspect the submit race; check the seat is up and at a prompt)"
  fi
}

# _ask_transcript_reply <agent> <msg-id> — the fenced reply to <msg-id>, read
# from the seat's OWN session transcript instead of from pane frames; rc 1 when
# the transcript does not (yet) hold a completed fence for that id.
#
# DIVE-5964. A Claude seat runs on tmux's alternate screen, which has NO
# scrollback (`#{history_size}` is 0), and it paints a finished answer in one go
# at the end of its turn. An answer taller than the pane therefore puts its
# opening marker above the top row in the very first frame that shows it, so no
# 2s poll ever sees the opener and _ask_accumulate has nothing to fold — the
# rail waits out the whole --timeout while the seat has answered (measured: a
# 26-row first-job roast on a 24-row pane, closer visible, opener never). A
# bigger pane is not a fix: answers have no fixed length.
#
# The transcript has the answer as the seat wrote it, unwrapped and whole. The
# id is a fresh gen_msg_id per ask, so a transcript that carries a COMPLETED
# fence for it can only be this ask's reply; the echoed instruction holds the
# two markers adjacent, and _ask_reply_window's fence pass already refuses a
# pair that encloses nothing. FENCE-ONLY by construction (allow_unfenced=0), so
# this can never return scraped text. A seat with no transcript here simply
# yields nothing and the pane path is unchanged. Codex is read since DIVE-9651.
#
# DIVE-7340: Grok too. Its full-screen interface never paints the answer at all
# (measured on a fresh box: the pane showed the question, blank rows and "Worked
# for 2.3s" while the fenced reply sat in the session file), so on a Grok seat
# this is the ONLY read that can see a reply. Grok keeps the conversation in
# ~/.grok/sessions/<cwd>/<session-id>/updates.jsonl, one ACP session update per
# line; the answer is streamed as `agent_message_chunk` records, so the text is
# their chunks joined in order. User chunks (the question, which carries the two
# markers adjacent) are never read.
#
# Read AS the seat (the transcript is 0600) and bounded: only the newest two
# session files, only their last 4 MiB, and a cheap byte test for the opener
# before any JSON is parsed — this runs once per poll while a reply is missing.
# FIVE_ASK_TRANSCRIPT_ROOT / FIVE_ASK_GROK_SESSIONS_ROOT override the two
# directories, FIVE_ASK_CODEX_HOME the home whose .codex/sessions is read
# (tests only).
_ask_transcript_reply() { # <agent> <msg-id>
  local name="$1" mid="$2" text reply
  [[ "$mid" =~ ^[A-Za-z0-9]{1,32}$ ]] || return 1
  text=$(sudo -n -u "agent-${name}" python3 -I -c '
import sys, os, pwd, glob, json
root, mid, groot, chome = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
exec(sys.argv[5])                          # CODEX_ROLLOUT_PY: src/lib/codex_rollout.sh
home = pwd.getpwuid(os.getuid()).pw_dir
if not root:
    root = os.path.join(home, ".claude", "projects")
if not groot:
    groot = os.path.join(home, ".grok", "sessions")
if not chome:
    chome = home
op = ("<5dive-r:" + mid + ">").encode()

def newest(pattern):
    files = []
    for f in glob.glob(pattern):
        try:
            files.append((os.path.getmtime(f), f))
        except OSError:
            pass
    return [f for _, f in sorted(files, reverse=True)[:2]]

def tail(f):
    try:
        with open(f, "rb") as h:
            h.seek(0, 2)
            n = h.tell()
            h.seek(max(0, n - 4 * 1024 * 1024))
            return h.read()
    except OSError:
        return b""

def find_update(o, depth=0):
    # The ACP update carrying `sessionUpdate`, wherever the line nests it.
    if isinstance(o, dict):
        if isinstance(o.get("sessionUpdate"), str):
            return o
        if depth < 4:
            for v in o.values():
                u = find_update(v, depth + 1)
                if u is not None:
                    return u
    return None

def chunk_text(c):
    if isinstance(c, str):
        return c
    if isinstance(c, dict):
        return c.get("text") if c.get("type", "text") == "text" and isinstance(c.get("text"), str) else ""
    if isinstance(c, list):
        return "".join(chunk_text(x) for x in c)
    return ""

for f in newest(os.path.join(groot, "*", "*", "updates.jsonl")):
    raw = tail(f)
    if op not in raw:
        continue
    out, cur = [], []
    for line in raw.split(b"\n"):
        if b"sessionUpdate" not in line:
            continue
        try:
            u = find_update(json.loads(line))
        except ValueError:
            continue                       # the cut first line, or a half-written last one
        if u is None:
            continue
        if u["sessionUpdate"] == "agent_message_chunk":
            cur.append(chunk_text(u.get("content")) or "")
        elif cur:
            out.append("".join(cur)); cur = []
    if cur:
        out.append("".join(cur))
    text = "\n".join(t for t in out if t)
    if op.decode() in text:
        sys.stdout.write(text[text.find(op.decode()):])
        sys.exit(0)

# DIVE-9651: Codex. The rollout writes each assistant message as a
# `response_item` of type message, role assistant, its text in `output_text`
# blocks (measured on leo, codex-cli 0.172.0). A dispatcher seat has no pane at
# all, so this is the only read that can see its reply. The question itself is
# a role-user record and is never read; `task_complete.last_agent_message`
# repeats the final message and is skipped so the reply is not doubled. The
# rollouts are listed by the shared reader (codex_list_rollouts), newest two.
def codex_newest():
    if "codex_list_rollouts" not in globals():
        return []                          # the prelude was not loaded: no codex read
    paths, why = codex_list_rollouts(chome)
    files = []
    for f in paths:
        try:
            files.append((os.path.getmtime(f), f))
        except OSError:
            pass
    return [f for _, f in sorted(files, reverse=True)[:2]]

for f in codex_newest():
    raw = tail(f)
    if op not in raw:
        continue
    out, seen = [], False
    for line in raw.split(b"\n"):
        if b"\"assistant\"" not in line:
            continue
        try:
            rec = json.loads(line)
        except ValueError:
            continue
        p = rec.get("payload") or {}
        if rec.get("type") != "response_item" or p.get("type") != "message" or p.get("role") != "assistant":
            continue
        for blk in p.get("content") or []:
            if isinstance(blk, dict) and blk.get("type") == "output_text":
                t = blk.get("text") or ""
                if op.decode() in t:
                    seen = True
                if seen:
                    out.append(t)
    if out:
        sys.stdout.write("\n".join(out))
        sys.exit(0)

for f in newest(os.path.join(root, "*", "*.jsonl")):
    raw = tail(f)
    if op not in raw:
        continue
    out, seen = [], False
    for line in raw.split(b"\n"):
        if b"\"assistant\"" not in line:
            continue
        try:
            rec = json.loads(line)
        except ValueError:
            continue                       # the cut first line, or a half-written last one
        if rec.get("type") != "assistant":
            continue
        content = (rec.get("message") or {}).get("content") or []
        if isinstance(content, str):
            content = [{"type": "text", "text": content}]
        for blk in content:
            if isinstance(blk, dict) and blk.get("type") == "text":
                t = blk.get("text") or ""
                if op.decode() in t:
                    seen = True
                if seen:
                    out.append(t)
    if out:
        sys.stdout.write("\n".join(out))
        break
' "${FIVE_ASK_TRANSCRIPT_ROOT:-}" "$mid" "${FIVE_ASK_GROK_SESSIONS_ROOT:-}" "${FIVE_ASK_CODEX_HOME:-}" "${CODEX_ROLLOUT_PY:-}" 2>/dev/null) || return 1
  [[ -n "$text" ]] || return 1
  reply=$(_ask_reply_window /dev/null /dev/null "$mid" 0 0 <<<"$text") || return 1
  [[ -n "$reply" ]] || return 1
  printf '%s' "$reply"
}

# _ask_reply_window <baseline-file> <sent-message-file> <msg-id> — turn the
# accumulated transcript on stdin into JUST what the seat said. Three subtractions,
# in order, none of which needs a per-harness signature list:
#
#  1. SLICE. Keep only what follows the LAST line carrying our `id=<msg-id>`,
#     stopping before the next `[5dive-msg` marker (so a message another agent
#     sends the seat mid-wait can never be read as our reply). The marker line
#     itself is kept for step 2 and dropped at the end — it is the anchor the echo
#     consumer needs, since a wrapped question begins ON that line. With an empty
#     msg-id (the scoped `_capture` path, which slices privileged-side) the whole
#     input is the window.
#  2. ECHO. The receiving CLI echoes the question back before answering, wrapped
#     across as many lines as the pane is narrow — those lines are OUR text, not a
#     reply, and returning them is a fabricated answer. We consume them by walking
#     the sent message ONCE, IN ORDER: each leading line must appear in the message
#     at (or just after) where the previous one ended. That ordering is what makes
#     "reply with exactly this: <X>" work — the echoed X consumes the message s
#     copy of X, so the seat s own X, having nothing left to match, survives.
#  3. CHROME. Any line already on the pane immediately before we injected is
#     furniture by construction — prompt, separators, footer, usage counter,
#     whatever this TUI draws. Exact match over the whole baseline, plus a
#     NORMALISED match (digits and day/month/am-pm tokens folded) over the
#     baseline s bottom region, because the footer counters change between the
#     baseline and the reply ("used 43% of your weekly limit", "Sonnet 5 5h: 12%")
#     and an exact compare lets them through as though the seat had said them.
#     Normalisation is limited to the bottom region and to lines with real words,
#     so a numeric reply can never be normalised into a chrome match.
#
# What is left is what the SEAT produced. Empty output means we have not captured
# a reply yet — never a reply.
_ask_reply_window() {
  local base="$1" msgf="$2" mid="$3" do_slice="${4:-1}" unfenced="${5:-0}"
  python3 -I -c '
import sys, pathlib, re
base_p, msg_p, mid = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), sys.argv[3]
do_slice = sys.argv[4] == "1"
allow_unfenced = sys.argv[5] == "1"
GLYPH = re.compile(r"^[>│┊|●⏺·⎿└╰\s]+")
lines = sys.stdin.read().split("\n")

# --- 0. the FENCE: if the seat wrapped its reply in our markers, that block IS
# the reply, and no scraping heuristic can beat it. Chrome, status lines and the
# question echo are all outside it by construction, and it needs no per-harness
# knowledge at all.
#
# The marker lines are matched EXACTLY, not by substring, and that is the whole
# defence against the prompt echo. The reply-format instruction is part of the
# prompt, so the echo ALWAYS carries a marker pair of its own — there are two
# pairs in the pane on every ask, and the extractor has to reject one of them.
#
# The first version leaned on the two markers being ADJACENT in the instruction,
# so an echoed pair would enclose nothing and be skipped for having an empty
# body. That defence dies on WRAP: a composer breaking the line between them
# isolates the opening marker on a line of its own, at which point a substring
# test cannot tell the echo from a real reply. Measured on a live antigravity
# seat at 2811 chars (DIVE-1901 iteration 1) — short asks passed, long ones came
# back with the footer, because only the long ones wrap there.
#
# Exact matching removes the guess: a real marker line carries the marker and
# NOTHING else (that is what the instruction asks for), while the echoed
# instruction always has prose beside at least one of its markers. So the echo
# can never qualify, whatever the wrap does, and this no longer depends on
# adjacency, on wrap width, or on whether the reply happens to sit above or
# below the composer in the pane — the live capture says it does not.
if mid:
    op, cl = "<5dive-r:" + mid + ">", "</5dive-r:" + mid + ">"
    def is_marker(l, m):
        # Decide whether this line IS the marker m and nothing else. The test
        # cannot be a glyph LIST — the first draft used one and a pane whose
        # bullet was not in it fell straight through to the fallback, which is a
        # per-harness signature smuggled in by the back door. So the rule is on
        # SHAPE: a TUI prefixes and suffixes lines with punctuation, box glyphs
        # and space, never with WORDS, while the echoed instruction always has
        # prose beside its markers. Strip leading non-word decoration, then
        # require the marker with nothing word-like left on either side.
        core = re.sub(r"^[^\w<]+", "", l.strip())
        if not core.startswith(m):
            return False
        return not re.search(r"\w", core[len(m):])
    # LOCAL PATCH: same-line fence — "<5dive-r:id> answer </5dive-r:id>" on one
    # line. Both unique markers present and closed, so it is a completed fence,
    # not a scrape. The echoed instruction has the markers ADJACENT (empty
    # inner text) and is skipped; an unfinished reply has no closing marker and
    # cannot match. Scan newest-first so a retry beats an earlier answer.
    for _l in reversed(lines):
        if op in _l and cl in _l:
            _inner = _l.split(op, 1)[1].split(cl, 1)[0].strip()
            if _inner:
                sys.stdout.write(_inner)
                sys.exit(0)

    opens = [i for i, l in enumerate(lines) if is_marker(l, op)]
    started = False
    for i in reversed(opens):
        body = []
        for l in lines[i + 1:]:
            if cl in l:
                # An embedded closing marker (prose on the same line) means this
                # block is the echoed instruction, not a reply: reject the whole
                # block rather than returning the instruction text as an answer.
                real = [b for b in body if b.strip()]
                if real:
                    started = True
                if is_marker(l, cl) and real:
                    # Dedent by the common indent the TUI added, so relative
                    # indentation inside a multi-line reply survives.
                    pad = min(len(b) - len(b.lstrip()) for b in real)
                    sys.stdout.write("\n".join(b[pad:].rstrip() for b in body).strip("\n"))
                    sys.exit(0)
                break
            if op in l or "[5dive-msg" in l:
                break
            body.append(l)
        if [b for b in body if b.strip()]:
            started = True          # opened and produced content, but never closed

    # --- 0b. the INLINE fence (DIVE-2216). The exact-line rule above is right
    # for what it defends, but it also rejects a REAL reply from a harness that
    # does not put the markers on lines of their own. Grok emits, verbatim:
    #
    #     <5dive-r:ID> ALIVE </5dive-r:ID>              (both markers, one line)
    #     ... VERDICT: insufficient </5dive-r:ID>       (closer beside the prose)
    #
    # Fence present, content present, and 0.16.32 harvested NOTHING from either —
    # so a grok seat was a SILENT ABSTAIN on every fenced ask, council ballots
    # included. That is the failure mode this whole rail exists to remove.
    #
    # The discriminator that lets the strictness go without letting the ECHO back
    # in is not the layout, it is the CONTENT. The echoed instruction carries the
    # two markers ADJACENT (`<5dive-r:ID></5dive-r:ID>` — that is how the hint is
    # written, deliberately), so the text between its markers is empty BY
    # CONSTRUCTION, however the composer wraps it and whichever side the prose
    # lands on. A real reply always has something between them. So: accept an
    # inline pair only when what sits between the markers is non-empty, and the
    # echo remains unreturnable — including the wrapped shape that broke the
    # adjacency defence in DIVE-1901 iteration 1 (opening marker isolated on its
    # own line by a line break, closing marker leading the next), which lands here
    # with an empty body and is still dropped.
    #
    # Two narrower rules on top, for the same reason:
    #   - a line with the opening marker but NO closer only opens a block if the
    #     marker STARTS it (TUI decoration allowed, words not) — prose before the
    #     opening marker is the signature of the echo;
    #   - an unclosed block still returns nothing, so a mid-write frame keeps the
    #     rail polling exactly as before.
    # This runs only after the strict pass has found nothing, so no seat that
    # works today changes behaviour.
    def wordy(s):
        # Is there CONTENT here, as opposed to what the TUI drew? Same shape rule
        # the strict matcher uses: decoration is punctuation, box glyphs and
        # space, never words. This is load-bearing — the first draft asked only
        # for non-whitespace, and the wrapped echo came back as "▌", its own
        # gutter glyph, which would have reopened DIVE-1901 through the new path.
        return bool(re.sub(r"^[^\w<]+", "", s.strip()))
    for i in reversed([i for i, l in enumerate(lines) if op in l]):
        head_l = lines[i]
        a = head_l.index(op) + len(op)
        if cl in head_l[a:]:
            # Complete pair on ONE line. Empty between => the echo, never a reply.
            # Plain strip is right HERE and only here: a TUI draws its decoration
            # at the START of a line, so anything sitting between two markers
            # mid-line was put there by the seat.
            between = head_l[a:head_l.index(cl, a)].strip()
            if between:
                sys.stdout.write(between)
                sys.exit(0)
            continue
        if not re.sub(r"^[^\w<]+", "", head_l.strip()).startswith(op):
            continue                # words before the marker: the echo, not a reply
        lead = head_l[a:].strip()   # content the seat put after the opening marker
        body = []
        for l in lines[i + 1:]:
            if op in l or "[5dive-msg" in l:
                break
            if cl in l:
                pre = l[:l.index(cl)]
                blk = body + ([pre] if wordy(pre) else [])
                real = [b for b in blk if b.strip()]
                if not (lead or [b for b in blk if wordy(b)]):
                    break           # fence closed around nothing: the echo again
                pad = min((len(b) - len(b.lstrip()) for b in real), default=0)
                out = ([lead] if lead else []) + [b[pad:].rstrip() for b in blk]
                sys.stdout.write("\n".join(out).strip("\n"))
                sys.exit(0)
            body.append(l)

    # --- 0c. the COPIED PAIR (DIVE-7417). A smaller model copies the hint
    # marker pair verbatim as its opening line, and sometimes as its closing one:
    #
    #     • <5dive-r:ID></5dive-r:ID>          codex on openai/gpt-6-luna
    #       808
    #       </5dive-r:ID>
    #
    #     <5dive-r:ID></5dive-r:ID>            hermes on the same model
    #     817
    #     <5dive-r:ID></5dive-r:ID>
    #
    # Six of six init-smoke cells answered like this and all six timed out, since
    # an adjacent pair is exactly what 0b skips as the echo. A PAIR LINE (the pair
    # and nothing word-like around it) opens a block here, and a pair line or a
    # closer ends it. The echo can still never come back: its pair has prose
    # beside it, and when a wrap isolates it, the hint tail ("the opening
    # marker alone on one line ...") lands in the block, which rejects any block
    # that names a marker. Runs last, so no seat that works today changes.
    def is_pair(l):
        core = re.sub(r"^[^\w<]+", "", l.strip())
        if not core.startswith(op):
            return False
        rest = core[len(op):].lstrip()
        return rest.startswith(cl) and not re.search(r"\w", rest[len(cl):])
    for i in reversed([i for i, l in enumerate(lines) if is_pair(l)]):
        body = []
        for l in lines[i + 1:]:
            if is_pair(l):
                pre = ""
            elif op in l or "[5dive-msg" in l:
                break
            elif cl in l:
                pre = l[:l.index(cl)]
            else:
                body.append(l)
                continue
            blk = body + ([pre] if wordy(pre) else [])
            real = [b for b in blk if b.strip()]
            if not [b for b in blk if wordy(b)] or any("marker" in b for b in blk):
                break               # nothing inside, or the hint tail
            pad = min(len(b) - len(b.lstrip()) for b in real)
            sys.stdout.write("\n".join(b[pad:].rstrip() for b in blk).strip("\n"))
            sys.exit(0)

    # FENCE-ONLY (DIVE-1901 iteration 2). Everything this ticket has ever caught
    # fabricating came from the scraping fallback below, never from the fence:
    # 0.14.7 returned the token PLUS the footer on antigravity and PURE BOX-DRAWING
    # on opencode; 0.15.1 returned "Gemini 3.6 Flash - high" on a long antigravity
    # ask. The live scrollback for that last one shows why, and it is not a parsing
    # bug: three successive renders caught the seat MID-WRITE ("<5dive-r:" then
    # "ing..." on the next frame), so the rail settled on a transient chrome render
    # while the answer was still being typed, and the fence completed afterwards.
    #
    # No amount of chrome subtraction fixes that. A scrape cannot tell "furniture
    # that happened to hold still" from "an answer", because at the moment it looks
    # they are the same thing: text on a screen that is not changing. The fence
    # CAN - an unclosed fence is unambiguously not finished.
    #
    # So the fallback is not a safety net, it is the fabrication path, and it is
    # deleted rather than hardened. When a fence was asked for we return the fenced
    # reply or NOTHING, and nothing becomes a loud timeout that says what it saw.
    # That is this ticket own instruction: a visible error beats a false abstain.
    # --allow-unfenced restores best-effort scraping for a caller that knowingly
    # wants it against a seat that cannot follow the instruction.
    if not allow_unfenced:
        sys.exit(0)

# --- 1. slice to our reply window (marker line inclusive) -------------------
if mid and do_slice:
    tag = "id=" + mid
    start = None
    for i, l in enumerate(lines):
        if tag in l:
            start = i
    if start is None:
        sys.exit(0)                       # marker not seen yet -> no window, no reply
    win = [lines[start]]
    for l in lines[start + 1:]:
        if "[5dive-msg" in l:
            break
        win.append(l)
else:
    win = [l for l in lines if "[5dive-msg" not in l]

# --- 2. consume the question echo ------------------------------------------
msg = re.sub(r"\s+", " ", msg_p.read_text() if msg_p.exists() else "").strip()

pos = 0
if mid and do_slice and win:
    head = win.pop(0)                     # the marker line: its tail is the start of the echo
    frag = re.sub(r"\s+", " ", head.split("]", 1)[1] if "]" in head else "").strip()
    if len(frag) >= 2:
        j = msg.find(frag)
        if j >= 0:
            pos = j + len(frag)
while win:
    frag = re.sub(r"\s+", " ", GLYPH.sub("", win[0])).strip()
    if len(frag) < 2:
        win.pop(0)                        # blank / bare glyph inside the echo block
        continue
    j = msg.find(frag, pos)
    if j < 0 or j - pos > 4:              # not the next thing we sent -> the echo is over
        break
    pos = j + len(frag)
    win.pop(0)

# --- 3. subtract the pane s own furniture -----------------------------------
# Furniture is anchored to the BOTTOM of the pane, so only the the baseline bottom
# region is the chrome list. Subtracting the whole baseline looks stronger and is
# actually worse: it also deletes a genuine reply that happens to repeat text
# still on screen (measured — a second identical ask returned only a status line
# because the seats answer matched the same answer from the first ask).
raw = [l for l in (base_p.read_text().split("\n") if base_p.exists() else "")][-20:]
exact = {l.strip() for l in raw if l.strip()}
DIGITS, WS, ALPHA = re.compile(r"\d+"), re.compile(r"\s+"), re.compile(r"[A-Za-z]")
TIMEISH = re.compile(r"\b(?:mon|tue|wed|thu|fri|sat|sun|jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\b|\b[ap]m\b", re.I)
def norm(s):
    return WS.sub(" ", TIMEISH.sub("@", DIGITS.sub("#", s))).strip().lower()
def wordy(s):
    return len(ALPHA.findall(s)) >= 4
# Dynamic counters live in the footer, so the fuzzy set is the baseline s bottom
# region only. Older conversation text stays on exact-match, where a reply that
# happens to repeat it is at worst dropped (a loud timeout), never fabricated.
fuzzy = {norm(l.strip()) for l in raw if l.strip() and wordy(l)}
RULE = re.compile("^[\\s─-╿▀-▟=_~*#.-]*$")
# An in-progress indicator ("esc to interrupt", "Ctrl+C to cancel") is drawn only
# WHILE the seat is thinking, so it is absent from the baseline and survives the
# subtraction above. Matched by SHAPE — <key> ... interrupt/cancel/stop — rather
# than by a per-harness string, because every TUI spinner is a self-describing
# interrupt control and none of them is a reply.
PROGRESS = re.compile(r"\b(?:esc|escape|ctrl[\s+-]*c)\b[^|]{0,32}?\b(?:interrupt|cancel|stop)\b", re.I)
out = []
for line in win:
    s = line.strip()
    if not s or s in exact or RULE.match(s) or "[5dive-msg" in s or PROGRESS.search(s):
        continue
    if wordy(s) and norm(s) in fuzzy:
        continue
    out.append(line)
sys.stdout.write("\n".join(out))
' "$base" "$msgf" "$mid" "$do_slice" "$unfenced"
}

# DIVE-1065: privileged inter-agent delivery primitive. Hidden subcommand
# (`5dive agent _deliver <target> <message>`) run as ROOT via a per-agent scoped
# sudoers grant (write_standard_sudoers) so a standard-isolation agent can talk
# to peers in real time WITHOUT broad root. `cmd_send` re-execs into it for a
# non-root agent caller.
#
# This is the ONE 5dive subcommand a standard agent may run as root, so it MUST
# uphold the write_admin_sudoers invariant: it NEVER execs caller-controlled
# input. It does exactly one thing — a LITERAL tmux inject (via inject_and_submit,
# i.e. `send-keys -l --`) of a provenance-wrapped message into a validated,
# registered target's pane. No eval / sh -c / printf-format ever touches the
# message, so the `*` wildcard the sudoers grant places on its arguments cannot
# become an agent->root vector: the worst a caller can do is inject text into a
# peer's pane, which is precisely the sanctioned capability. Sender + tier are
# derived from the REAL sudo caller (SUDO_USER), never a spoofable flag.
# DIVE-5806 (L4): the record that lets a scoped caller read a reply window.
# `_capture` used to take ANY --after-id from any holder of the grant, and the
# slice anchors on the first pane line CONTAINING `id=<after-id>` — so a standard
# seat could pick a short id (`1`, `a`) and read another seat's pane after any line
# like `task_id=1…` (divine-owl, 2026-10-07: dave ran `_capture olivia` 73 times;
# an admin seat's pane can hold secrets). Now `_deliver --id` writes
# <dir>/<caller uid>.<target>.<id> and `_capture` from a sudo caller needs that
# file, and anchors on the envelope `_deliver` itself stamped (`from=<caller>
# id=<id>`), so a seat reads only the reply to a question IT put in that pane.
# Direct root (no SUDO_UID, or 0) keeps the old read: it can tmux any pane anyway.
_capture_mint_dir() { printf '%s' "${FIVE_CAPTURE_MINT_DIR:-/var/lib/5dive/capture-mint}"; }
# _capture_scoped_uid — the sudo caller's uid when this is a scoped call, else rc 1.
# Root-guarded (DIVE-2538): below EUID 0 SUDO_UID is a plain env var, so it is read
# only where sudo stamped it. Both callers already require_root; the guard keeps the
# read sound if a future caller does not.
_capture_scoped_uid() {
  _gate_is_root || return 1
  local u="${SUDO_UID:-}"
  [[ "$u" =~ ^[0-9]{1,10}$ && "$u" != 0 ]] || return 1
  printf '%s' "$u"
}
_capture_mint_record() {   # <target> <id>
  local uid dir; uid=$(_capture_scoped_uid) || return 0
  dir=$(_capture_mint_dir)
  ( umask 077; mkdir -p "$dir" ) 2>/dev/null && chmod 700 "$dir" 2>/dev/null || return 1
  # Same bound as the capture transcripts: untouched for an hour = abandoned.
  # `_capture` touches its record on every read, so a long ask keeps its own.
  find "$dir" -maxdepth 1 -type f -mmin +60 -delete 2>/dev/null || true
  ( umask 077; : > "${dir}/${uid}.${1}.${2}" ) 2>/dev/null
}

cmd_deliver() {
  require_root "agent _deliver"
  local msgid=""
  local urgent=0 urgent_eff=0 urgent_note=""
  local -a _pos=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --id=*) msgid="${1#--id=}" ;;
      # DIVE-3318: set by cmd_send when a notification rail re-execs into here.
      --notify) _5DIVE_A2A_NOTIFY=1 ;;
      # DIVE-4769: set by cmd_send when a scoped caller asked to interrupt. Carried
      # as a flag for the same reason --notify is: sudo scrubs the environment, so
      # nothing set in cmd_send survives the re-exec. As forgeable as --notify and
      # no more — any holder of the _deliver grant can pass it, and it buys a
      # budgeted queue bypass, not a privilege.
      --urgent) urgent=1 ;;
      # DIVE-5689: set by cmd_send when a system-notice rail (task/heartbeat) re-execs
      # into here. Same reason as --notify: sudo scrubs _5DIVE_SYSTEM_NOTICE. As
      # forgeable as --notify and no more — it only hides the caller's own send from
      # its own buzz room.
      --system-notice) _5DIVE_SYSTEM_NOTICE=1 ;;
      --)     shift; _pos+=("$@"); break ;;
      *)      _pos+=("$1") ;;
    esac
    shift
  done
  local target="${_pos[0]:-}"
  local message=""
  (( ${#_pos[@]} > 1 )) && message="${_pos[*]:1}"
  [[ -n "$target" ]]  || fail "$E_USAGE" "usage: 5dive agent _deliver [--id=<id>] <target> <message>"
  [[ -n "$message" ]] || fail "$E_USAGE" "message is empty"
  # DIVE-1074: optional marker id (passed by `ask`) so the caller can later slice
  # its reply window via `_capture --after-id`. Validated literal ([A-Za-z0-9]),
  # same no-exec invariant as the message — it only lands in the injected header.
  if [[ -n "$msgid" ]]; then
    [[ "$msgid" =~ ^[A-Za-z0-9]{1,32}$ ]] \
      || fail "$E_VALIDATION" "invalid --id (expected [A-Za-z0-9], <=32 chars)"
  fi
  # Target must be a well-formed agent label AND a registered agent — no path to
  # inject into an arbitrary or unmanaged tmux session.
  [[ "$target" =~ ^[a-z][a-z0-9-]{0,31}$ ]] \
    || fail "$E_VALIDATION" "invalid target '$target' (lowercase letter start, [a-z0-9-], <=32 chars)"
  # DIVE-7164: a seat's reply to the owner (see cmd_send).
  if _owner_is_send_target "$target"; then
    local _me; _me=$(actor_routing_agent) \
      || fail "$E_PERMISSION" "only an agent sends to the owner: run it from the agent's seat"
    _owner_note_send "$_me" "$message"
    return 0
  fi
  require_agent "$target"
  sudo -u "agent-${target}" tmux has-session -t "agent-${target}" 2>/dev/null \
    || fail "$E_NOT_RUNNING" "tmux session 'agent-${target}' not found (is the agent running?)"

  # Sender + tier from the real caller (agent-X -> X). A non-agent caller
  # (direct root / human) records as "human"; tier is empty unless the sender is
  # a registered agent.
  #
  # DIVE-2538 item 1: this used to be `[[ "${SUDO_USER:-}" == agent-* ]]` — the
  # DIVE-2371 prefix rule, deciding an agent-vs-HUMAN CLASS from an env var nothing
  # verifies. It decides `_caller`, which is the key the a2a round cap counts
  # against, so a forged `SUDO_USER=agent-X` spent X's round budget and recorded X
  # as the sender. `actor_routing_agent` answers from the caller's own euid first
  # and only consults SUDO_UID for a non-agent euid, where sudo has stamped it.
  local _caller s
  _caller=$(actor_routing_agent) || _caller=""
  if [[ -n "$_caller" ]]; then s="$_caller"; else s="human"; fi

  # DIVE-3318: the round cap on the SCOPED path. This is the branch every
  # standard-isolation agent's `agent send` re-execs into, so a cap enforced only
  # in cmd_send would be a cap on admins and root — i.e. on nobody who is being
  # counted. `_caller` is the derived sudo caller, never a --from claim (_deliver
  # accepts none), so the count cannot be spoofed onto another pair.
  local _a2a_refusal
  if ! _a2a_refusal="$(a2a_round_guard "$_caller" "$target" "$message")"; then
    fail "$E_VALIDATION" "$_a2a_refusal"
  fi
  # DIVE-4769: the urgent bound + budget for the SCOPED path — the branch every
  # standard-isolation seat's `agent send --urgent` re-execs into. Budgeted
  # against `_caller` (derived from the real sudo caller), never a claim, so a
  # seat cannot spend another seat's interrupts.
  if (( urgent )); then
    local _u_out
    if ! _u_out="$(a2a_urgent_grant "$_caller" "$target" "$message")"; then
      fail "$E_VALIDATION" "$_u_out"
    fi
    urgent_eff=$(( _u_out == 1 ? 1 : 0 ))
    (( urgent_eff )) || urgent_note="urgent budget spent — delivered on the normal path"
  fi
  # DIVE-2210: ALWAYS stamped, never conditional. A non-agent caller gets
  # tier=unknown:no-caller rather than a clean envelope with the field missing.
  local tier
  tier="$(envelope_tier "$_caller")"

  # Provenance envelope, mirroring cmd_send's [5dive-msg ...] header format.
  # Field order matches cmd_send: from, id, tier.
  local header="[5dive-msg from=${s}"
  [[ -n "$msgid" ]] && header+=" id=${msgid}"
  header+=" tier=${tier}"
  # DIVE-2552: _deliver accepts no --from, so from= is DERIVED and normally
  # matches by construction — via= stays absent and this path is unchanged. The
  # one case it is not: a non-agent caller renders the synthetic `from=human`
  # with nothing measured behind it, which is the same unchecked claim as a
  # spoofed --from. Stamped through the same resolver so all three sites agree.
  local _via; _via="$(envelope_via "$s" "$_caller")"
  [[ -n "$_via" ]] && header+=" via=${_via}"
  # DIVE-4769: stamped only on a GRANTED interrupt, as in cmd_send.
  (( urgent_eff )) && header+=" urgent=1"
  header+="]"
  local payload="${header} ${message}"
  if (( urgent_eff )); then payload="$(a2a_urgent_prefix)${payload}"; fi
  # DIVE-5806: the right to read this question's reply window, and only it.
  [[ -n "$msgid" ]] && { _capture_mint_record "$target" "$msgid" || true; }

  # DIVE-2797: the row for the SCOPED delivery path. `s` here is already derived
  # from the real sudo caller — _deliver accepts no --from — so from_claimed and
  # from_derived agree by construction for an agent caller, and the verdict reads
  # `corroborated`. The one case it does not: a non-agent caller renders the
  # synthetic `from=human` with nothing measured behind it, which envelope_via
  # already reports as unknown:no-caller and this row now preserves.
  #
  # The independent check on this path is the row's own top-level `derived` field:
  # audit_log resolves it through actor_derive, which behind a REAL root check
  # prefers SUDO_UID (DIVE-1413) — so it names the pre-elevation caller by uid, not
  # `root`, and not anything this process was told.
  AUDIT_ARGS=(
    "to=${target}"
    "from_claimed=${s}"
    "from_derived=${_caller:-<unmeasured>}"
    "provenance=$(envelope_provenance "$s" "$_caller")"
    "bytes=${#message}"
    "msg_id=${msgid:-<none>}"
    "urgent_requested=${urgent}"
    "urgent=${urgent_eff}"
  )

  # Same boot-race guard as cmd_send, then deliver by REUSING the literal-inject
  # primitive. The message is passed to send-keys with `-l --` (literal) and is
  # never interpreted as a command.
  # DIVE-4036: a dispatcher seat never renders a chat prompt, so this probe can
  # only burn its full budget and then say "best-effort" about a path that is not
  # best-effort at all — the inbox write carries its own drained/undrained receipt.
  if ! _agent_delivery_inbox "$target" >/dev/null 2>&1 && ! wait_agent_input_ready "$target"; then
    step "agent '$target' input prompt not detected after 45s — sending best-effort (may be lost if still booting)"
  fi
  local _rc=0 _delivered=1 _queued=0 _reason="" _summary="" _next="" _vouch=0 _halt_hint=""
  # DIVE-5098: the typed operator line only for a measured local seat.
  _wake_sender_vouchable "$s" "$_caller" && _vouch=1
  if (( urgent_eff )); then
    # DIVE-7820: an urgent send is typed into a running turn and read only when
    # it ends, so a busy target gets the stop pointer. This path is the scoped
    # caller's, which cannot halt: it is told to ask a lead seat.
    _a2a_target_busy "$target" && _halt_hint="$(_a2a_halt_hint "$target" 1 urgent)"
    _WAKE_VOUCH="$_vouch" _A2A_INTERRUPTING=1 inject_and_submit "$target" "$payload" || _rc=$?
  else
    _WAKE_VOUCH="$_vouch" inject_and_submit "$target" "$payload" || _rc=$?
  fi
  if (( _rc == 3 )); then
    fail "$E_AUTH_REQUIRED" "$(_agent_credential_refusal_msg "$target")"
  elif (( _rc == 4 )); then
    # DIVE-4214: spooled for the target's next idle. Same delivered:false receipt
    # as an unconfirmed submit (see cmd_send) plus the additive queued:true.
    _delivered=0
    _queued=1
    # DIVE-6586: every read after inject_and_submit is a RECEIPT step, and a
    # receipt step must never turn a spooled message into a failed send. The
    # depth read is a sudo+find pipeline under pipefail; its non-zero status in
    # `x="$(f)"` was errexit, so the send exited 1 with nothing printed AFTER the
    # message was already in the spool, and the sender re-sent it (6 copies on a
    # box, 2026-10-19). A failed read is an unknown depth, not a failed send.
    local _depth=""; _depth="$(_a2a_queue_depth "$target")" || _depth=""; _depth="${_depth//[^0-9]/}"
    # DIVE-7820: scoped=1 — the caller of `_deliver` holds only the a2a grant.
    _reason="$(_a2a_queued_reason "$_depth" "$target" 1)" || _reason="$(_a2a_queued_reason "" "$target" 1)" || true
    # DIVE-6414: the audit row said `result=ok code=0` for a spooled message
    # exactly as for a typed one, so a reader of agent-audit.log took "queued"
    # for "delivered" (measured on a box 2026-10-17). The rc stays 0 — the
    # receipt is honest and callers depend on it — so the row carries the fact.
    AUDIT_ARGS+=("queued=1" "spool_depth=${_depth:-unknown}")
  elif (( _rc != 0 )); then
    _delivered=0
    _reason="$(_agent_submit_unconfirmed_reason "$target" "$_rc")" \
      || _reason="the payload was typed but the submit could not be verified"   # DIVE-6586
  fi
  # DIVE-6934: the buzz outbound mirror (DIVE-3573 (a)) stood here; it left core
  # with the buzz verbs and was not carried into the buzz plugin.
  if (( _delivered )); then
    # Byte-for-byte rc=0 compatibility: this is the pre-DIVE-2362 receipt.
    # DIVE-4769: the urgent split, for the reason written out at cmd_send's
    # receipt — T21 pins the ordinary expression in this source byte-for-byte.
    if (( urgent )); then
      ok "delivered to agent '$target'.${urgent_note:+ (}${urgent_note}${urgent_note:+)}${_halt_hint:+ }${_halt_hint}${_halt_hint:+.}" \
         '({name:$n, delivered:true, from:$s, urgent:($ue=="1"), urgent_requested:true}
           + (if ($t|length) > 0 then {tier:$t} else {} end))' \
         --arg n "$target" --arg s "$s" --arg t "$tier" --arg ue "$urgent_eff"
      return 0
    fi
    # Byte-for-byte rc=0 compatibility: this is the pre-DIVE-2362 receipt.
    ok "delivered to agent '$target'." \
       '{name:$n, delivered:true, from:$s, tier:($t|select(length>0))}' \
       --arg n "$target" --arg s "$s" --arg t "$tier"
  else
    if (( _queued )); then
      _summary="queued for agent '$target' — ${_reason}."
    else
      _summary="delivery to agent '$target' is unconfirmed — ${_reason}."
      # DIVE-9767: as in cmd_send — name whether one more send is safe.
      _next="$(_agent_send_next_step "$target")" || _next=""
      [[ -n "$_next" ]] && _summary="${_summary} Next step: ${_next}."
      local _ak _aks; _aks=$(_agent_send_audit_keys); while IFS= read -r _ak; do [[ -n "$_ak" ]] && AUDIT_ARGS+=("$_ak"); done <<<"$_aks"
    fi
    # DIVE-11121: queued is a kept promise (exit 0, "OK —"); unconfirmed exits 12
    # and must not headline "OK —" — `| tail -1` drops the exit code.
    local _lvl=ok; (( _queued )) || _lvl=error
    _send_receipt "$_lvl" "$_summary" \
       '({name:$n, delivered:false, from:$s}
         + (if ($nx|length) > 0 then {landed:(if $ld == "true" then true elif $ld == "false" then false else "unknown" end), cleared:($cl == "1"), next_step:$nx} else {} end)
         + (if ($t|length) > 0 then {tier:$t} else {} end)
         + (if $q == "1" then {queued:true} else {} end)
         + (if $ur == "1" then {urgent:($ue=="1"), urgent_requested:true} else {} end)
         + {reason:$r})' \
       --arg n "$target" --arg s "$s" --arg t "$tier" --arg r "$_reason" --arg q "$_queued" --arg ur "$urgent" --arg ue "$urgent_eff" \
       --arg nx "$_next" --arg ld "${_AGENT_SEND_LANDED_STATE:-}" --arg cl "${_AGENT_SEND_CLEARED:-}"
    # DIVE-8957: as in cmd_send — the scoped caller's `send` execs into here, so
    # its exit code is this one. Unconfirmed is non-zero; queued stays 0.
    (( _queued )) || { mark_reported; return "$E_UNCONFIRMED"; }
  fi
}

# DIVE-1074: privileged inter-agent READ primitive — the read half of `ask` for a
# standard-isolation agent (which has no broad sudo, so it cannot run the
# `sudo -u agent-X tmux capture-pane` that `ask`'s reply-read needs). Hidden
# subcommand run as ROOT via a per-agent scoped sudoers grant (write_standard_sudoers),
# the sibling of `_deliver`. Same standing invariant: single-purpose, NEVER execs
# caller-controlled input (all args are validated literals; no eval/sh -c).
#
# It emits ONLY the reply window for ONE question: the pane lines AFTER the line
# carrying `id=<after-id>` and strictly BEFORE the next `[5dive-msg` marker line
# (or end of pane). Bounding to the next marker is a deliberate hardening over a
# naive "everything after the marker": an unbounded read would let a standard
# caller pass an OLD marker id and read a peer's LATER pane activity (its replies
# to other agents, its work output, secrets). With the bound, a caller reads at
# most one reply window per marker; and since `ask` mints fresh 4-byte-urandom
# ids (gen_msg_id), a caller can only realistically target replies to questions
# it actually asked. It can NEVER read content before its marker.
cmd_capture() {
  require_root "agent _capture"
  local after_id="" buf_lines=2000
  local -a _pos=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --after-id=*)     after_id="${1#--after-id=}" ;;
      --buffer-lines=*) buf_lines="${1#--buffer-lines=}" ;;
      --)               shift; _pos+=("$@"); break ;;
      *)                _pos+=("$1") ;;
    esac
    shift
  done
  local target="${_pos[0]:-}"
  [[ -n "$target" ]]   || fail "$E_USAGE" "usage: 5dive agent _capture <target> --after-id=<id> [--buffer-lines=N]"
  [[ -n "$after_id" ]] || fail "$E_USAGE" "--after-id is required"
  [[ "$target" =~ ^[a-z][a-z0-9-]{0,31}$ ]] \
    || fail "$E_VALIDATION" "invalid target '$target' (lowercase letter start, [a-z0-9-], <=32 chars)"
  [[ "$after_id" =~ ^[A-Za-z0-9]{1,32}$ ]] \
    || fail "$E_VALIDATION" "invalid --after-id (expected [A-Za-z0-9], <=32 chars)"
  [[ "$buf_lines" =~ ^[0-9]{1,6}$ ]] \
    || fail "$E_VALIDATION" "--buffer-lines must be a positive integer"
  # DIVE-5806 (L4): a sudo caller reads only a reply to its OWN delivered question.
  local scoped_uid="" mint="" anchor_from=""
  if scoped_uid=$(_capture_scoped_uid); then
    mint="$(_capture_mint_dir)/${scoped_uid}.${target}.${after_id}"
    [[ -f "$mint" ]] \
      || fail "$E_PERMISSION" "refused: agent _capture reads only the reply to a question you delivered to '${target}' (no \`agent _deliver --id=${after_id}\` from you on record). Use: 5dive agent ask ${target} \"<question>\""
    touch "$mint" 2>/dev/null || true
    anchor_from=$(actor_routing_agent) || anchor_from=""
    [[ -n "$anchor_from" ]] || anchor_from="human"
  fi
  require_agent "$target"
  sudo -u "agent-${target}" tmux has-session -t "agent-${target}" 2>/dev/null \
    || fail "$E_NOT_RUNNING" "tmux session 'agent-${target}' not found (is the agent running?)"

  local capture
  capture=$(sudo -u "agent-${target}" tmux capture-pane -t "agent-${target}" -p -S "-${buf_lines}" 2>/dev/null) || true

  # DIVE-1931: fold this frame into a transcript BEFORE slicing, so the marker
  # survives scroll-off.
  #
  # `-S` is not a window we can rely on: a full-screen TUI is an alternate-screen
  # pane, whose scrollback is per-harness and often absent (DIVE-1901), so this
  # capture is frequently just the ~24 visible lines. A single point-in-time read
  # therefore loses the `id=<after-id>` line the moment a long reply pushes it off
  # screen — and with the anchor gone the awk below matches nothing and returns
  # EMPTY while the seat has answered. The direct path already solves this by
  # accumulating frames; the caller cannot do that here because the slice happens
  # on the far side of the sudo boundary and empty is all it ever sees.
  #
  # So the accumulation moves in here, and the bound stays privileged-side —
  # which is the point. This does NOT widen the read surface: the output is still
  # only "after MY marker, before the next [5dive-msg", and every line in the
  # transcript is a line this same caller was already handed by an earlier
  # `_capture` in its own poll loop. Folding frames is something the caller could
  # have done itself with the returns it already had; doing it here is what lets
  # the SLICE still be applied to them. What a caller cannot get remains exactly
  # what it could not get before: anything preceding its own marker (the awk only
  # starts printing after it), anything past the next message boundary, and any
  # window whose id it did not mint (gen_msg_id is 4-byte urandom).
  #
  # Keyed by (caller uid, target, marker) so concurrent asks — a convene fans out
  # ballots in parallel — never share a transcript, and one caller cannot feed
  # frames into another's. Root-owned and owner-only: the transcript itself is
  # never emitted, only the slice of it. (Under /var/lib/5dive, which is 2750,
  # the dir inherits the setgid bit and reads 2700 — group and other still have
  # no bits, which is the property that matters.)
  local acc_dir="${FIVE_CAPTURE_ACC_DIR:-/var/lib/5dive/capture-acc}"
  local uid_key="${SUDO_UID:-0}"
  # SUDO_UID is only meaningful because we are EUID 0 here (require_root above);
  # validate anyway so the key can never be anything but a filename component.
  [[ "$uid_key" =~ ^[0-9]{1,10}$ ]] || uid_key="0"
  local acc_file=""
  if mkdir -p "$acc_dir" 2>/dev/null && chmod 700 "$acc_dir" 2>/dev/null; then
    # Bound the store: a transcript outlives at most one ask (`--timeout` is
    # minutes), so anything untouched for an hour is abandoned. Without this the
    # dir grows one file per ask, forever.
    find "$acc_dir" -maxdepth 1 -type f -mmin +60 -delete 2>/dev/null || true
    acc_file="${acc_dir}/${uid_key}.${target}.${after_id}"
    if : >> "$acc_file" 2>/dev/null; then
      chmod 600 "$acc_file" 2>/dev/null || true
    else
      acc_file=""
    fi
  fi
  # Fail OPEN to the old single-frame behaviour if the store is unavailable: a
  # read-only /var/lib must degrade `ask` to the pre-DIVE-1931 capture, not
  # break it.
  if [[ -n "$acc_file" ]]; then
    capture=$(_ask_accumulate "$acc_file" <<<"$capture")
  fi

  # Slice: lines AFTER the first line containing id=<after-id>, stopping BEFORE
  # the next [5dive-msg marker (bounds the read to a single reply window). Empty
  # output if the marker has not been seen yet — the caller (`ask`) polls until the
  # reply appears and stabilises.
  # DIVE-5806: a scoped caller's anchor is the envelope _deliver stamped for it —
  # `from=<caller> id=<id>` then a space or `]` — never a bare substring.
  local slice
  slice=$(awk -v id="id=${after_id}" -v from="$anchor_from" '
    function anchored(l,   e, i, c) {
      if (from == "") return index(l, id) > 0
      e = "from=" from " " id
      i = index(l, e)
      if (i == 0) return 0
      c = substr(l, i + length(e), 1)
      return c == "" || c == " " || c == "]"
    }
    found && index($0, "[5dive-msg") { exit }
    found                           { print }
    anchored($0)                    { found=1 }
  ' <<<"$capture")
  if [[ -n "$slice" ]]; then printf '%s\n' "$slice"; fi
  # DIVE-5964: same transcript read as the direct path in cmd_ask, done here
  # because only this side of the sudo boundary can read the seat's transcript.
  # It returns nothing but the fenced reply to <after-id> — a marker this caller
  # minted (the DIVE-5806 check above) — so it does not widen what a scoped
  # caller can read. Emitted as a fence block after the slice, only when the
  # pane slice holds no whole fence, so the caller's extractor takes it.
  local treply
  if [[ -z "$(_ask_reply_window /dev/null /dev/null "$after_id" 0 0 <<<"$slice")" ]] \
     && treply=$(_ask_transcript_reply "$target" "$after_id"); then
    printf '<5dive-r:%s>\n%s\n</5dive-r:%s>\n' "$after_id" "$treply" "$after_id"
  fi
}

# DIVE-1088: hidden privileged service-lifecycle primitive — the sanctioned
# replacement for a raw `sudo systemctl <verb> 5dive-<unit>` grant. sudo-rs (the
# default sudo on Ubuntu 26.04) rejects wildcards inside command arguments, so the
# old admin sudoers `systemctl restart 5dive-agent@*` / `5dive-*.service` lines
# broke `agent create` there. This helper carries the SAME scope those lines had
# (start|stop|restart of a 5dive-owned unit ONLY) but enforces it in code, and is
# reached via the admin's existing whole-CLI grant (`/usr/local/bin/5dive *`) — no
# new sudoers wildcard. Standing invariant (mirrors _deliver/_capture): single-
# purpose, runs a FIXED `systemctl --no-pager <verb> <validated-unit>`, and NEVER
# execs caller-controlled input (no eval / sh -c / pager) — so it cannot become an
# agent->root escape. Not advertised (underscore prefix).
cmd_svc() {
  require_root "agent _svc"
  local action="${1:-}" unit="${2:-}"
  case "$action" in
    start|stop|restart) ;;
    *) fail "$E_USAGE" "usage: 5dive agent _svc <start|stop|restart> <5dive-unit>" ;;
  esac
  [[ -n "$unit" ]] || fail "$E_USAGE" "unit is required"
  # 5dive-owned units only: a templated agent unit (5dive-agent@<name>) or a plain
  # 5dive-<name> service, optional .service suffix. No slash, space, or shell
  # metacharacter can pass, and it must start with the literal `5dive-` prefix so
  # it can neither escape the 5dive scope nor be read as a systemctl option/flag.
  # This exactly matches the scope of the retired `5dive-agent@*` / `5dive-*.service`
  # sudoers lines. The unit is passed to systemctl as a single argv (no shell).
  [[ "$unit" =~ ^5dive-(agent@)?[A-Za-z0-9_.-]+(\.service)?$ ]] \
    || fail "$E_VALIDATION" "refusing non-5dive or malformed unit '$unit' (expected 5dive-agent@<name> or 5dive-<name>[.service])"
  systemctl --no-pager "$action" "$unit" >&2
  ok "service '$unit' ${action}ed." '{unit:$u, action:$a}' --arg u "$unit" --arg a "$action"
}

# Inject a message into the agent's tmux session. Uses inject_and_submit so the
# text is delivered literally AND actually submitted (bracketed-paste safe).
# Not exposed via /agents/exec: arbitrary text won't pass the API arg regex, so
# this is CLI + direct-shelld only.
# DIVE-1337: decide whether an inter-agent send/ask must self-elevate through the
# scoped `_deliver`/`_capture` primitives instead of the direct `sudo -u agent-X
# tmux` path. The discriminator is CAPABILITY, not the isolation tier label: the
# direct path needs broad `sudo -u <other-user>`, which only a full-trust
# (NOPASSWD:ALL) caller has. Scoped-sudo OSS agents cannot run `sudo -u agent-X`
#   * `standard` — grant is exactly `5dive agent _deliver`/`_capture`;
#   * `admin`    — grant is `/usr/local/bin/5dive *` (the whole CLI as root, but
#                  runas root only, so NOT `sudo -u`).
# so for them the direct path fails with "a password is required", which the
# has-session check downstream MIS-REPORTS as "session not found". Both, however,
# CAN reach `sudo 5dive agent _deliver` (standard via its explicit grant, admin via
# the whole-CLI grant), so route them there.
#
# Previously the gate was `isolation == standard`, which left OSS `admin` agents on
# the broken direct path — and on every fresh OSS box the bootstrap first agent is
# `admin`, so a2a was silently dead between the two commonest agents (DIVE-1337).
# Probing the real sudo capability auto-adapts with no tier list to maintain:
# managed-host agents (NOPASSWD:ALL, internal-box posture) keep the direct path and
# its --from/--reply-to channel plumbing; every scoped OSS agent self-elevates.
# `sudo -n` never prompts (fail-closed). Root callers (EUID 0, e.g. `_deliver`
# itself) always take the direct path.
a2a_needs_scoped() {
  local target="$1"
  [[ $EUID -eq 0 ]] && return 1
  # Can this caller `sudo -u` the target's user directly (what the direct tmux path
  # needs)? If yes, use the direct path; if denied, self-elevate via _deliver.
  sudo -n -u "agent-${target}" true 2>/dev/null && return 1
  return 0
}

# DIVE-2281 — the ENVELOPE's sender, and deliberately NOT a change to
# auto_sender_from_sudo.
#
# THE GAP: auto_sender_from_sudo resolves from $SUDO_USER, which is set only when the
# caller reached the CLI THROUGH sudo. The scoped a2a path always does
# (`a2a_needs_scoped` execs `sudo -n … agent _deliver`); a full-trust NOPASSWD:ALL
# agent running `5dive agent send` as ITSELF does not, so it resolved to "". An empty
# sender skips the envelope block below ENTIRELY — so the message arrived with NO
# `[5dive-msg …]` header at all, not `tier=unknown:no-caller`. Measured against a live
# pane: the receiver showed `❯ <message>` with zero occurrences of `5dive-msg`. An
# unenveloped inject is byte-indistinguishable from the paired HUMAN typing into that
# pane, which is how a DIVE-2279 gate answer could be "announced by a message claiming
# from=main" and be unattributable.
#
# WHY THIS IS A SEPARATE HELPER AND NOT A FIX TO auto_sender_from_sudo: that function
# is the SHARED ACTOR RESOLVER for the whole task system — 12 call sites, including
# _gate_withdraw_actor and the objective/task actor paths. Changing it changes WHO THE
# CLI THINKS YOU ARE everywhere, not just on the wire. Measured, when attempted:
# 9 harnesses that pass on main went red, because on this host the caller genuinely IS
# an agent-* user and every one of those paths started resolving an identity where it
# previously resolved none. The envelope gap does not justify moving the actor model,
# so the fallback lives HERE, where its blast radius is the wire format.
#
# $EUID, never `id -un`: `id` resolves through the caller's PATH and is forgeable by an
# agent controlling its own environment (olivia, DIVE-1401 — caught exactly that in an
# earlier cut of this fix). $EUID is a bash builtin; resolution is pure bash over
# /etc/passwd, so no external command is consulted.
#
# NO ENV OVERRIDE for the passwd path, deliberately: this value feeds envelope_tier
# below, so an env-settable source would be a NEW forgery vector in the one field the
# design treats as unforgeable. Tests assert BOTH real branches (agent runner -> label,
# non-agent runner -> empty) rather than mocking either, so nothing is skipped.
#
# NOT FIXED HERE, and not implied to be: $SUDO_USER is a plain env var that nothing
# sanitises below root, so a caller can still choose the name auto_sender_from_sudo
# returns. That is pre-existing, live on main, and means `tier=` is not the
# "unforgeable field" lib/registry.sh claims. It is DIVE-2330's, which owns the same
# vector where it feeds AUTHORIZATION rather than display.
_envelope_sender_fallback() {
  # DIVE-2518 TRIED TO COMPOSE THIS OVER actor_derive AND REVERTED. Recording why,
  # because it is a real tension and not an oversight:
  #
  # tests/envelope_sender_fallback_unit.sh T3/T4 grade this function's TEXT for
  # `EUID` and a hardcoded `done < /etc/passwd`, deliberately — the value feeds
  # `envelope_tier`, so an env- or function-overridable passwd source would be a NEW
  # forgery vector in the one field that design treats as unforgeable.
  #
  # lib/actor.sh reaches passwd through `_gate_passwd_stream`, a FUNCTION, and it is
  # a function precisely so a unit harness can override it (DIVE-2330 iteration 2).
  # That seam is the thing T4 forbids. Both designs are right for their own field,
  # and they are in direct conflict: one needs an injectable source to be testable,
  # the other needs a non-injectable one to be trustworthy. Collapsing them is a
  # decision about which property wins, with its own review — not a side effect of
  # collapsing task_actor. Left as a second passwd walk on purpose.
  local want="$EUID" name _x uid
  [[ "$want" =~ ^[0-9]+$ ]] || { printf ''; return; }
  while IFS=: read -r name _x uid _; do
    [[ "$uid" == "$want" ]] || continue
    [[ "$name" == agent-* ]] || { printf ''; return; }
    printf '%s' "${name#agent-}"; return
  done < /etc/passwd
  printf ''
}

# DIVE-2281 — WHO the envelope says you are. The PRECEDENCE is the security property,
# so it lives here once instead of being re-composed at each call site.
#
# $EUID FIRST, $SUDO_USER SECOND, and that order is the entire point. Both answer "who
# is calling"; only one is unforgeable BY THE CALLER:
#   * $EUID is a bash builtin reflecting the kernel's view of the process. A caller
#     cannot lie about it without already being that user.
#   * $SUDO_USER is A PLAIN ENVIRONMENT VARIABLE. On the SCOPED path sudo sets it under
#     env_reset, so it is trustworthy THERE. On the DIRECT path nothing sanitises it, so
#     a full-trust agent can simply export it.
#
# The first cut asked SUDO_USER first and fell back to EUID, i.e. it preferred the
# FORGEABLE source over the unforgeable one. MEASURED on this host, real EUID=agent-main
# with SUDO_USER=agent-olivia exported:
#     caller resolved to 'olivia'  ->  envelope would read from=olivia at olivia's tier
# and since this change is what MINTS an envelope on the direct path at all, that
# ordering would have newly created a FORGEABLE envelope where there was previously NO
# envelope — and a reader trusts an envelope more than its absence. Different failure
# from the one being closed, introduced by the fix for it. Caught by dev on review.
#
# THE SCOPED PATH IS INDIFFERENT TO THE ORDER, which is why the swap costs nothing:
# `_deliver` runs as root, EUID=0 resolves to `root` in /etc/passwd, `root` is not
# `agent-*`, so the EUID branch returns empty and SUDO_USER — written by sudo, not by
# the caller — still answers. Measured: EUID=0 + SUDO_USER=agent-main still yields 'main'.
#
# NOT CLOSED: $SUDO_USER remains forgeable wherever it is still consulted, which is now
# only the root/_deliver path where sudo wrote it. DIVE-2330 owns that vector where it
# feeds AUTHORIZATION rather than display.
#
# DIVE-2518 MIGRATED THE FIRST BRANCH ONTO THE SEALED DERIVATION and deliberately
# changed NOTHING about the order or the fallback. `_envelope_sender_fallback` used
# to walk /etc/passwd itself — a second copy of the walk in lib/actor.sh, which is
# how six derivations happened in the first place. It now composes over
# `actor_derive`, so there is one passwd read in the tree.
#
# THE "NOT CLOSED" ABOVE STAYS OPEN, ON PURPOSE. Gating `auto_sender_from_sudo` on a
# real root check does close it, and I tried that first: it breaks
# tests/envelope_sender_fallback_unit.sh's T6b anchor, which exists to prove the
# sudo path still answers for `_deliver`. That harness is encoding a scope decision
# this file already states — the envelope is ATTRIBUTION, and DIVE-2330 owns
# $SUDO_USER where it feeds AUTHORIZATION — and narrowing it is a separate change
# with its own blast radius, not a side effect of collapsing the derivations.
_envelope_caller() {
  local who
  who="$(_envelope_sender_fallback)"
  [[ -n "$who" ]] || who="$(auto_sender_from_sudo)"
  printf '%s' "$who"
}

# DIVE-2183 — the refusal side of the `--from` story, at both acceptors.
# envelope_peer_forgery() decides; this exists only to turn its one refusing
# verdict into a fail() and to keep that decision out of two call sites.
#
# WHY IT IS FED `_envelope_caller` AND NOT `auto_sender_from_sudo`, which is what
# DIVE-2182 specified. auto_sender_from_sudo reads $SUDO_USER alone, and the
# population this guard defends against does not use sudo to send: an admin agent
# holds NOPASSWD:ALL, so it runs `5dive agent send` as its own uid and the inner
# `sudo -u agent-X tmux` elevates from there. $SUDO_USER is empty on that path, so a
# SUDO_USER-only guard would measure no caller, take the unmeasured branch, and wave
# through every forgery by the exact callers who can commit one — a guard that is
# green because it never fires. `_envelope_caller` resolves EUID first (DIVE-2281),
# which is also the resolver behind from=/tier=/via=, so the refusal and the
# envelope can never disagree about who called.
#
# The signature line carries no trailing comment on purpose: tests/ extracts
# function bodies with `^name() {$`, and a comment there makes this unreachable
# from the harness that grades it.
_agent_refuse_peer_forgery() {
  local claimed="$1" measured="$2" verb="$3" v   # <claimed> <measured> <send|ask>
  v="$(envelope_peer_forgery "$claimed" "$measured")"
  [[ "$v" == refuse:* ]] || return 0
  fail "$E_PERMISSION" "agent ${verb}: --from='${claimed}' is a REGISTERED AGENT and this process measures as '${v#refuse:}' — a peer's identity is not claimable. Send as yourself (--from=${v#refuse:} or drop the flag), or use a synthetic label that is not an agent name for a script/rail sender."
}

# DIVE-2385 — WAKE-THEN-SEND, so deferred work does not depend on the recipient
# being awake at the instant the scheduler fires.
#
# `agent send` needs the target to have a LIVE tmux session. Send to an agent that
# simply is not running and it fails in ~190ms with E_NOT_RUNNING: no queue, no
# retry, no persistence. Survivable when a human is watching a terminal; load-
# bearing when the caller is SYSTEMD.
#
# MEASURED, 2026-07-30 (marketing). An approved blog post was scheduled the
# documented way — a transient unit whose ExecStart was
#   systemd-run --on-calendar=... 5dive agent send marketing '<publish pointer>'
# The timer fired exactly on time at 23:45:02 UTC and the unit died on the spot
# (status=8) because marketing was asleep. Three properties then compounded: the
# message was dropped unqueued and unalarmed; a one-shot .timer is CONSUMED once
# it fires, so there was no second attempt; and the only surviving evidence was a
# .service in `failed` state under /run/systemd/transient/, a path nobody greps.
# The approved post silently did not publish. It was caught 17 minutes later
# because an unrelated cron woke marketing and a same-day guard tripped over the
# uncommitted .mdx — luck, not a mechanism. This is NOT the known
# transient-units-die-on-reboot caveat: the host had been up 7+ weeks. It needs
# nothing to go wrong except the target being asleep at one instant.
#
# WHY OPT-IN AND NOT THE NEW DEFAULT. E_NOT_RUNNING is load-bearing elsewhere
# precisely BECAUSE it is a sub-second failure: _task_need_route_deliver
# (DIVE-2011) polls a detached send's own rc for exactly this shape to decide
# whether a gate handoff was observed to fail, and it can only do that because a
# dead session is decided long before the 45s readiness wait. Waking on every
# send would turn those observed failures into a 30s+ boot wait and then report
# them as delivered — re-manufacturing the DIVE-1968 mis-measurement in the one
# rail that was cleaned up. So the default path keeps its rc and its latency byte
# for byte, and a caller that is scheduling DEFERRED work asks for the wake.
#
# REFUSES on desiredState=stopped. That field is the operator's recorded intent
# (cmd_stop writes it; the supervisor reads it when it decides whether a dead unit
# is a crash or a deliberate stop), so waking past it would let a scheduler
# override a human's explicit stop — and the supervisor would then be entitled to
# stop the agent back, mid-turn. ABSENT is NOT stopped (DIVE-2318: unknown is not
# a negative): an agent that has never been start/stop'd through the CLI carries
# no field at all, which is the common case, so absent wakes.
#
# It never reports a send it did not make: if the unit starts but no session
# appears inside the budget, the caller still gets E_NOT_RUNNING — with the reason
# named, rather than the bare "is the agent running?" that was true but useless to
# a systemd unit.
#
# ONE DEADLINE, NOT TWO STACKED ONES (iteration 2). Waking and then waiting for the
# prompt are two waits on the same send, and a caller sizing a systemd
# TimeoutStartSec should not have to discover that by adding 60 and 45 out of two
# different functions. AGENT_WAKE_BUDGET_SECS is the ONLY number a scheduler needs:
# the wake half spends what it needs (capped at 60 so a hung session-appear cannot
# starve the readiness wait of the 45s it had), records it in AGENT_WAKE_ELAPSED, and
# the readiness wait gets the REMAINDER. A fast wake therefore buys the prompt more
# time rather than throwing it away, and the pair can never exceed the budget.
AGENT_WAKE_BUDGET_SECS="${AGENT_WAKE_BUDGET_SECS:-105}"
AGENT_WAKE_FAIL_REASON=""
AGENT_WAKE_ELAPSED=0
agent_wake_for_send() {
  local name="$1" timeout="${2:-60}"
  AGENT_WAKE_FAIL_REASON=""
  AGENT_WAKE_ELAPSED=0
  local desired
  desired=$(registry_read | jq -r --arg n "$name" '.agents[$n].desiredState // ""' 2>/dev/null) || desired=""
  if [[ "$desired" == "stopped" ]]; then
    AGENT_WAKE_FAIL_REASON="agent '$name' is stopped by operator intent (desiredState=stopped), so --wake will not start it; clear that intent with '5dive agent start $name' if it is stale"
    return 1
  fi
  if ! systemctl start "5dive-agent@${name}.service" >&2; then
    AGENT_WAKE_FAIL_REASON="systemctl start 5dive-agent@${name}.service failed"
    return 1
  fi
  local waited=0
  while (( waited < timeout )); do
    if sudo -u "agent-${name}" tmux has-session -t "agent-${name}" 2>/dev/null; then
      AGENT_WAKE_ELAPSED="$waited"
      return 0
    fi
    sleep 1; waited=$((waited+1))
  done
  AGENT_WAKE_ELAPSED="$waited"
  AGENT_WAKE_FAIL_REASON="started 5dive-agent@${name}.service but its tmux session did not appear within ${timeout}s"
  return 1
}

# DIVE-2385 (iteration 2) — ON THE WAKE PATH, READINESS IS FATAL.
#
# The default path's readiness wait is deliberately NON-fatal: on timeout it warns
# and delivers best-effort, because a busy-but-healthy agent that never parks at a
# prompt should still get its message. That is the right trade for a caller who is
# watching a terminal. It is the WRONG trade for the only caller --wake exists for.
#
# THE DEFECT THIS REMOVES, and it was introduced by --wake itself. `wait_agent_input_ready`
# is a tail that cmd_send already had; adding a new ENTRY into that tail silently
# inherited its best-effort contract. agent_wake_for_send returns the instant
# `tmux has-session` succeeds — the EARLIEST moment of a cold boot, long before the
# TUI renders an input prompt. On a cold boot slower than the readiness budget —
# the common cold-boot outcome — the old code warned, fired keystrokes into a
# booting TUI (which its own comment says are dropped and the message lost), and
# then ended at `sent:true`, exit 0. That is strictly WORSE than the incident this
# ticket was filed for: there, the send failed in 190ms and left a unit in `failed`
# state that something could see. A scheduler with no reader needs a truthful rc far
# more than a delivered-maybe keystroke, and the hard rc is precisely what puts the
# transient unit into failed state where it is observable at all.
#
# Gated on `woken` by its caller, so the DEFAULT path keeps its behaviour, its
# warning and its best-effort delivery byte for byte.
#
# THE HOLE THIS DOES NOT CLOSE, named rather than papered over. For a runtime with
# no prompt marker (anything outside _AGENT_PROMPT_DETECTABLE — see
# agent_prompt_detectable) readiness is not slow, it is UNOBSERVABLE: the poll is
# skipped and 0 means "nothing to detect", never "ready". Failing there would refuse
# every delivery that would in fact have worked; passing silently would re-create
# exactly the green-on-a-dropped-message this function exists to remove. So it
# proceeds and SAYS SO — on stderr, and as ready:"unprovable" in the --json payload,
# so a scheduler can tell a proven delivery from an assumed one instead of reading
# one `sent:true` for both.
#
# It computes the remaining deadline ITSELF, from AGENT_WAKE_ELAPSED, rather than
# taking it from the caller. One function owns the budget arithmetic, so there is no
# second place for a plain 45 to reappear and quietly double the worst case back to
# 105+45.
AGENT_WAKE_READY=""
agent_wake_gate_ready() {
  local name="$1"
  local budget=$(( AGENT_WAKE_BUDGET_SECS - AGENT_WAKE_ELAPSED ))
  (( budget > 0 )) || budget=1
  if ! agent_prompt_detectable "$name"; then
    AGENT_WAKE_READY="unprovable"
    step "agent '$name' woke, but this runtime has no detectable input prompt — delivering WITHOUT proof it is ready (reported as ready=unprovable)"
    return 0
  fi
  if ! wait_agent_input_ready "$name" "$budget"; then
    fail "$E_NOT_RUNNING" "woke agent '$name' but its input prompt never rendered in ${budget}s — refusing to type into a booting TUI"
  fi
  AGENT_WAKE_READY="proven"
}

# _agent_send_row_hint <message> <recipient> — see the DIVE-4342 comment at the
# call site. Prints at most one line, only when the message names a row ident,
# only in human mode. Every path returns 0.
_agent_send_row_hint() {
  local msg="${1:-}" to="${2:-}" idents
  (( JSON_MODE )) && return 0
  [[ -n "$msg" ]] || return 0
  # `|| idents=""` states the post-condition the next line reads: no ident in the
  # message is the common case, and an unguarded substitution would DIE there
  # under set -euo pipefail with nothing printed (DIVE-2566/2603/2604).
  idents=$(grep -oE '\b[A-Z][A-Z0-9]{1,9}-[0-9]+\b' <<<"$msg" 2>/dev/null | sort -u | head -3 | tr '\n' ' ') || idents=""
  idents="${idents% }"
  [[ -n "$idents" ]] || return 0
  # DIVE-11953: the command has to run as printed, so it names the agent and a
  # row that is really waiting for that agent. The regex also catches `UTF-8`,
  # closed rows and other agents' rows; waking the recipient onto one of those
  # is not what the sender meant. A store we cannot read keeps the first ident.
  local pick="${idents%% *}" i list="" out=""
  for i in $idents; do list="${list:+$list,}'$i'"; done
  if [[ -r "${TASKS_DB:-}" ]] \
     && out=$(db "SELECT ident FROM tasks WHERE ident IN (${list}) AND assignee=$(sqlq "$to")
                   AND status='todo' AND kind='standard' ORDER BY id LIMIT 1;" 2>/dev/null); then
    pick="$out"
  fi
  local tail="None of them is waiting in that queue now."
  [[ -z "$pick" ]] || tail="To actually put one first: 5dive heartbeat wake-task ${to} ${pick}"
  printf 'note: this message names %s, and a message does NOT reorder %s'"'"'s queue — the dispatcher hands out rows by priority, then age, whatever the text says. %s\n' \
    "$idents" "$to" "$tail"
  return 0
}

# _agent_body_shell_hint <message> <msg_src> — DIVE-4421. One line, stderr, always 0.
#
# A REMINDER, NOT A DETECTOR, and the difference is the whole design. By the time
# argv reaches this process the caller's shell has ALREADY run `cmd`, expanded
# $VAR and eaten $4 — the CORRUPTED bodies arrive with the hazard removed
# ("US$4,500" is already "US,500"), so nothing on this side can see them. What
# survives to argv is a backtick or $ the caller successfully QUOTED, i.e. the
# calls that worked. So this fires on the safe ones and is silent on the broken
# ones, on purpose: it has no false positives on a body that is fine to send, and
# it fires at the one moment we know the caller is hand-assembling a body with
# shell metacharacters in it — which is the moment to name the form that cannot
# be corrupted. It is not, and must not be read as, a corruption check.
#
# The receive-side "empty expansion artifact" warn (the reporter's request 2) was
# DECLINED for the mirror-image reason, recorded on DIVE-4421: it is a by-name
# list of artifacts — the same incomplete-list trap the report itself names for
# "just escape it" — and "US,500" is a legal string a sender may have meant.
_agent_body_shell_hint() {
  local msg="${1:-}" src="${2:-}"
  [[ "$src" != "--message-file" ]] || return 0
  [[ "$msg" == *'`'* || "$msg" == *'$'* ]] || return 0
  warn "this body still carries a backtick or \$ — your shell expanded any UNQUOTED \$VAR, \`cmd\` or \$(cmd) BEFORE 5dive saw it, with no error on either side. For code, currency, paths or quotes send the body verbatim instead: --message-file=<path>, or --message-file=- fed by a QUOTED heredoc. See: 5dive agent send --help"
  return 0
}

# DIVE-7164: `owner` as a send target: the box owner, unless an agent is really called that.
_owner_is_send_target() {
  [[ "$1" == owner ]] || return 1
  ensure_state_ro
  ! jq -e '.agents.owner != null' <<<"$(registry_read)" >/dev/null 2>&1
}

# DIVE-7164/7236: a send a person made: --from=owner|human from a caller that is
# no agent seat (root's login shell). An agent cannot claim it from its seat.
_send_from_person() {
  [[ "$1" == owner || "$1" == human ]] || return 1
  ! actor_routing_agent >/dev/null 2>&1
}

cmd_send() {
  local name="" message="" from="" from_set=0 raw=0 wake=0
  # DIVE-4769: --urgent asks to JUMP THE DIVE-4214 SPOOL, i.e. to join the
  # interrupting class the transport otherwise enumerates for itself. `urgent`
  # is what the caller asked for; `urgent_eff` is what the budget granted, and
  # they are separate variables on purpose — the receipt reports the second.
  local urgent=0 urgent_eff=0 urgent_note=""
  local reply_to_chat="" reply_to_msg=""
  # DIVE-2627: which flag supplied the body, so --message and --message-file
  # cannot silently race each other. See _read_prose_file in lib/validation.sh.
  local msg_src=""
  local -a positional=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --message=*)        _prose_flag_dupe --message "$msg_src"; message="${1#--message=}"; msg_src="--message" ;;
      # DIVE-2627: the body read VERBATIM from a file, so the caller's shell never
      # assembles it. `5dive agent send dev --message="… \`task need\` …"` executes
      # those backticks AS YOU, deletes the words, and still prints "OK — sent".
      --message-file=*)   _prose_flag_dupe --message-file "$msg_src"
                          _read_prose_file --message-file "${1#--message-file=}"
                          message="$_PROSE_FILE_VALUE"; msg_src="--message-file" ;;
      --from=*)           from="${1#--from=}"; from_set=1 ;;
      --raw)              raw=1 ;;
      --wake)             wake=1 ;;
      --urgent)           urgent=1 ;;
      --reply-to-chat=*)  reply_to_chat="${1#--reply-to-chat=}" ;;
      --reply-to-msg=*)   reply_to_msg="${1#--reply-to-msg=}" ;;
      # DIVE-4421: `5dive agent send --help` used to die on `unknown flag: --help`,
      # so the one place a caller asks the tool how to pass a body answered with an
      # error. It renders the SHARED usage() rather than a second copy of the send
      # block: a duplicated help text is a text that drifts, and the whole defect
      # this row fixes is a warning that was reachable in one place and absent in
      # the place people type.
      -h|--help)          usage; exit 0 ;;
      --)                 shift; positional+=("$@"); break ;;
      -*)                 fail "$E_USAGE" "unknown flag: $1" ;;
      *)                  positional+=("$1") ;;
    esac
    shift
  done
  if [[ ${#positional[@]} -gt 0 ]]; then
    name="${positional[0]}"
    positional=("${positional[@]:1}")
  fi
  [[ -n "$name" ]] || fail "$E_USAGE" "usage: 5dive agent send <name> --message-file=<path>|--message-file=- (VERBATIM — your shell cannot corrupt it) | --message=<text> | <text...> [--from=<sender>] [--raw] [--wake] [--reply-to-chat=<id> [--reply-to-msg=<id>]]"
  # DIVE-2627: positional text is the third way to supply the body. With
  # --message-file set, the `-z "$message"` guard below would DROP trailing
  # positional words without a word about it, so refuse instead. Deliberately
  # scoped to the NEW flag: `--message=` + positional has always silently
  # preferred the flag, and re-litigating that is a different change with live
  # callers. --message-file has no callers yet, so this costs nothing today.
  [[ "$msg_src" != "--message-file" || ${#positional[@]} -eq 0 ]] \
    || fail "$E_USAGE" "--message-file conflicts with the positional text — pass the body exactly once, either inline or from a file."
  if [[ -z "$message" && ${#positional[@]} -gt 0 ]]; then
    message="${positional[*]}"
  fi
  [[ -n "$message" ]] || fail "$E_USAGE" "message is empty"
  # DIVE-4421. Positional text went through the caller's shell exactly as
  # --message= did, so msg_src being empty (the positional form) is hinted too —
  # only --message-file is exempt.
  _agent_body_shell_hint "$message" "$msg_src"

  # DIVE-7164: --wake starts an agent's unit and the owner is not an agent, so
  # refuse it here rather than drop it below (DIVE-2385's rule, same reason).
  if (( wake )) && _owner_is_send_target "$name"; then
    fail "$E_USAGE" "--wake starts an agent; the owner is not one — send without --wake"
  fi

  # DIVE-1065: a standard-isolation agent has no broad sudo, so it cannot run the
  # direct `sudo -u agent-X tmux` inject this function uses below. Route a
  # non-root agent caller through the privileged, tightly-scoped `_deliver`
  # primitive instead (granted by write_standard_sudoers: NOPASSWD on exactly
  # `/usr/local/bin/5dive agent _deliver *`). Admins/root fall through to the
  # direct-inject path unchanged. We hand off ONLY the resolved target + message:
  # `_deliver` derives sender/tier from the real sudo caller and deliberately
  # does not carry --from/--reply-to-chat (a standard send is peer-to-peer, with
  # no channel plumbing). Absolute path so it matches the sudoers rule exactly.
  # DIVE-1065/1337: route a scoped-sudo agent's send through the scoped _deliver
  # grant (admin OR standard on OSS — see a2a_needs_scoped). Full-trust
  # (NOPASSWD:ALL) and root/internal callers keep the direct path below (and their
  # --from/--reply-to-chat plumbing). A scoped a2a send is peer-to-peer, so it
  # carries no channel plumbing. sudo -n = fail-closed, never prompts.
  # DIVE-2385: --wake starts a systemd unit, which a scoped a2a caller cannot do —
  # its whole grant is `/usr/local/bin/5dive agent _deliver *`, and _deliver
  # deliberately carries no lifecycle powers. REFUSE rather than exec into
  # `_deliver` and drop the flag: a silently-ignored --wake is the same lost
  # message the flag exists to prevent, with an exit 0 printed over it. Checked
  # BEFORE the exec for that reason.
  # DIVE-11121: but "refuse" is require_root's job, not a bare fail: a seat whose
  # sudo grant covers `5dive agent send … --wake` (an admin seat on cli-root) is
  # re-run under it, as every other root-only verb is; only a seat without that
  # grant is refused, with require_root's message (who on the box can run it).
  # The bare fail refused the first kind too, and told it — untruly — that it
  # held only the a2a grant (334 refused cron alerts on a customer box).
  if (( wake )) && a2a_needs_scoped "$name"; then
    require_root agent send --wake
  fi
  # DIVE-9004: a sandboxed seat holds no `_deliver` grant; it crosses through its
  # own team rail, which hands the same target and message to cmd_deliver as root
  # (the message travels on stdin). 125 = the rail does not apply here.
  local _ts_rc=125
  if declare -F _team_self_send >/dev/null; then
    _ts_rc=0
    if (( urgent )); then _team_self_send --urgent "$name" "$message" || _ts_rc=$?
    else _team_self_send "$name" "$message" || _ts_rc=$?; fi
  fi
  [[ "$_ts_rc" == 125 ]] || return "$_ts_rc"
  # DIVE-7164: `owner` is the box owner, not a seat. A seat with only the scoped
  # grant crosses to root through _deliver, which takes the same target. Below
  # the --wake refusals, so no exec into _deliver ever sits ahead of them.
  if _owner_is_send_target "$name"; then
    [[ $EUID -eq 0 ]] || exec sudo -n /usr/local/bin/5dive agent _deliver owner "$message"
    local _me; _me=$(actor_routing_agent) \
      || fail "$E_PERMISSION" "only an agent sends to the owner: run it from the agent's seat"
    _owner_note_send "$_me" "$message"
    return 0
  fi
  # DIVE-4769: --urgent is NOT refused for a scoped caller the way --wake is. It
  # needs no privilege _deliver lacks (it is a queue decision, not a lifecycle
  # power), and refusing it here would put the whole interrupt rail out of reach
  # of exactly the population that has to use it — a standard-isolation seat is
  # most of the fleet. It is carried across the re-exec as an explicit flag, the
  # way --notify is, because sudo scrubs the environment.
  if a2a_needs_scoped "$name"; then
    # DIVE-3318: sudo scrubs the environment, so `_5DIVE_A2A_NOTIFY` set by a
    # notification rail would not survive this re-exec and cmd_deliver would grade
    # a gate handoff as a conversational round — refusing the ping that tells a
    # reviewer a gate exists. Carried across as an explicit flag instead. It is
    # exactly as forgeable as the env var (any holder of the _deliver grant can
    # pass it), and no more: this is a rail marker, not a privilege.
    # WRITTEN OUT, not assembled from an array. tests/a2a_round_cap_unit.sh pins
    # the literal `_deliver --notify` argv in this source, and the reason it does
    # is the reason to keep it: on this rail a flag that is silently dropped is a
    # gate ping that gets refused, or an interrupt that quietly becomes an
    # ordinary queued message. Four lines that can be read is the control.
    # DIVE-5689: the system-notice marker is scrubbed the same way, and a dropped
    # one posts a machine notice into the seat's buzz room as if the seat said it.
    # Carried as --system-notice, written out for the same reason.
    if [[ "${_5DIVE_SYSTEM_NOTICE:-0}" == "1" ]]; then
      if [[ "${_5DIVE_A2A_NOTIFY:-0}" == "1" ]]; then
        if (( urgent )); then
          exec sudo -n /usr/local/bin/5dive agent _deliver --system-notice --notify --urgent "$name" "$message"
        fi
        exec sudo -n /usr/local/bin/5dive agent _deliver --system-notice --notify "$name" "$message"
      fi
      if (( urgent )); then
        exec sudo -n /usr/local/bin/5dive agent _deliver --system-notice --urgent "$name" "$message"
      fi
      exec sudo -n /usr/local/bin/5dive agent _deliver --system-notice "$name" "$message"
    fi
    if [[ "${_5DIVE_A2A_NOTIFY:-0}" == "1" ]]; then
      if (( urgent )); then
        exec sudo -n /usr/local/bin/5dive agent _deliver --notify --urgent "$name" "$message"
      fi
      exec sudo -n /usr/local/bin/5dive agent _deliver --notify "$name" "$message"
    fi
    if (( urgent )); then
      exec sudo -n /usr/local/bin/5dive agent _deliver --urgent "$name" "$message"
    fi
    exec sudo -n /usr/local/bin/5dive agent _deliver "$name" "$message"
  fi

  # DIVE-3318: the round cap. Placed AFTER the scoped-`_deliver` exec above, so a
  # scoped caller is graded exactly once — by cmd_deliver, on the far side of the
  # re-exec — and never counted twice for one send. Before require_agent only in
  # the sense that it costs nothing; the refusal itself lands before a keystroke
  # reaches the target's pane either way.
  # DIVE-7236: the guard is agent-to-agent. A person's message is never an ack
  # to drop: the owner's bare "yes" to "say yes" was refused as one.
  local _a2a_from _a2a_refusal
  _a2a_from="$(_envelope_caller)"
  if (( from_set )) && _send_from_person "$from"; then
    :
  elif ! _a2a_refusal="$(a2a_round_guard "$_a2a_from" "$name" "$message")"; then
    fail "$E_VALIDATION" "$_a2a_refusal"
  fi

  # DIVE-4769: the urgent bound + budget, on the same side of the scoped exec as
  # the round cap and for the same reason — a scoped caller is graded once, by
  # cmd_deliver, on the far side of it. `urgent_eff` is what was GRANTED.
  if (( urgent )); then
    local _u_out
    if ! _u_out="$(a2a_urgent_grant "$_a2a_from" "$name" "$message")"; then
      fail "$E_VALIDATION" "$_u_out"
    fi
    urgent_eff=$(( _u_out == 1 ? 1 : 0 ))
    (( urgent_eff )) || urgent_note="urgent budget spent — delivered on the normal path"
  fi

  require_agent "$name"
  local woken=0
  # Reset at entry, like AGENT_WAKE_FAIL_REASON and AGENT_WAKE_ELAPSED do in
  # agent_wake_for_send. Today cmd_send has exactly one in-process caller (main.sh's
  # dispatch), so a stale value cannot be reached — but `ready` is a claim about what
  # this send PROVED, and a claim carried over from a previous call is a false one.
  # That is the defect class this ticket is about; do not leave it to a call-count.
  AGENT_WAKE_READY=""
  if ! sudo -u "agent-${name}" tmux has-session -t "agent-${name}" 2>/dev/null; then
    # DIVE-2385: default behaviour is unchanged — same code, same message, same
    # sub-second latency that _task_need_route_deliver's rc poll depends on.
    (( wake )) \
      || fail "$E_NOT_RUNNING" "tmux session 'agent-${name}' not found (is the agent running?)"
    step "agent '$name' is not running — starting it to deliver (--wake)"
    agent_wake_for_send "$name" \
      || fail "$E_NOT_RUNNING" "tmux session 'agent-${name}' not found and --wake could not bring it up: ${AGENT_WAKE_FAIL_REASON}"
    woken=1
  fi

  # Optional reply-target hint. If present, it tells the receiver: "the user is
  # reachable in this chat — reply there directly via your own bot rather than
  # back through me." --raw skips wrapping entirely, so combining the two has
  # nowhere to put the hint.
  if [[ -n "$reply_to_chat" || -n "$reply_to_msg" ]]; then
    (( ! raw )) || fail "$E_USAGE" "--raw cannot be combined with --reply-to-chat/--reply-to-msg"
  fi
  # --raw + --from is contradictory: --raw means "no envelope, no metadata"
  # (for piping pre-formatted prompts), so claiming a sender identity has
  # nowhere to land. The sender-side outbound mirror also gates on (!raw) —
  # if --raw silently strips the [5dive-msg from=X] envelope while --from
  # suggests "this is from me", the mirror would skip with no warning and
  # the operator would see neither side of the conversation. Force the
  # caller to pick one: identify yourself (and accept the envelope) or send
  # raw (and accept anonymity).
  if (( raw && from_set )); then
    fail "$E_USAGE" "--raw cannot be combined with --from (raw mode strips the envelope that carries sender identity)"
  fi
  # DIVE-4769: an urgent send is one the RECEIVER has to recognise as an
  # interrupt — that is the whole difference between it and the message it jumps
  # ahead of. --raw strips the envelope that says so, which would leave a seat
  # with an ordinary-looking line that cost it its turn.
  if (( raw && urgent )); then
    fail "$E_USAGE" "--raw cannot be combined with --urgent (raw strips the envelope marker that tells the receiver it is being interrupted)"
  fi
  if [[ -n "$reply_to_chat" ]]; then
    valid_telegram_chat_id "$reply_to_chat" \
      || fail "$E_VALIDATION" "invalid --reply-to-chat (expected numeric chat id, optionally negative)"
  fi
  if [[ -n "$reply_to_msg" ]]; then
    [[ -n "$reply_to_chat" ]] \
      || fail "$E_USAGE" "--reply-to-msg requires --reply-to-chat"
    [[ "$reply_to_msg" =~ ^[0-9]{1,20}$ ]] \
      || fail "$E_VALIDATION" "invalid --reply-to-msg (expected positive integer)"
  fi

  # Wrap with [5dive-msg from=<sender> id=<id> ...] when this is an inter-agent
  # send, so the receiver can see who's pinging it and reply by name. --raw
  # opts out (useful when piping prompts that already format themselves).
  # --from explicitly empty (`--from=`) also opts out — unless --reply-to-chat
  # is set, in which case we force-wrap (synthetic sender "human") so the hint
  # actually reaches the receiver.
  local payload="$message" sender="" msg_id=""
  if (( ! raw )); then
    if (( from_set )); then
      sender="$from"
    else
      # DIVE-2281: EUID first (see _envelope_caller). Without any derivation here the
      # envelope is skipped entirely and the inject is indistinguishable from a human.
      sender="$(_envelope_caller)"
    fi
    if [[ -z "$sender" && -n "$reply_to_chat" ]]; then
      sender="human"
    fi
    if [[ -n "$sender" ]]; then
      valid_sender_label "$sender" \
        || fail "$E_VALIDATION" "invalid --from label '$sender' (lowercase letter start, [a-z0-9-], <=32 chars)"
      msg_id="$(gen_msg_id)"
      # DIVE-1064: stamp the sender's isolation tier so a receiver can down-trust
      # a lower-privilege peer. Derived from the REAL sudo caller (not the
      # spoofable --from label), so it holds even if from= is forged.
      # DIVE-2210: and stamped UNCONDITIONALLY. This is the exact fail-open the
      # ticket is about — `--from=community` with no sudo caller used to render
      # `[5dive-msg from=community id=...]`, byte-identical to a legitimate
      # untiered send, so the forgeable field survived and the unforgeable one
      # silently vanished. Now it reads tier=unknown:no-caller.
      local _caller _tier=""
      # DIVE-2281: same resolver as the sender above, so from= and tier= cannot
      # disagree, and the tier stops reading unknown:no-caller on the direct path.
      _caller="$(_envelope_caller)"
      # DIVE-2183: and REFUSE, before the header is built or a keystroke reaches
      # the target's pane, when the claim is another registered agent's name. The
      # first of the two --from acceptors.
      _agent_refuse_peer_forgery "$sender" "$_caller" send
      _tier="$(envelope_tier "$_caller")"
      local header="[5dive-msg from=${sender} id=${msg_id}"
      header+=" tier=${_tier}"
      # DIVE-4769: stamped only when the budget GRANTED the interrupt, never on
      # the bare flag — the header is read as a claim about what the transport
      # did, and a downgraded send did the ordinary thing.
      (( urgent_eff )) && header+=" urgent=1"
      # DIVE-2552: `sender` (claimed) and `_caller` (measured) have both been in
      # hand here since 2281 and were never compared, so a same-tier `--from`
      # spoof had no tell. Stamped only when they DIVERGE, so the ordinary send
      # is unchanged; an unmeasurable caller stamps a reason rather than nothing.
      local _via; _via="$(envelope_via "$sender" "$_caller")"
      [[ -n "$_via" ]] && header+=" via=${_via}"
      [[ -n "$reply_to_chat" ]] && header+=" reply-to-chat=${reply_to_chat}"
      [[ -n "$reply_to_msg" ]] && header+=" reply-to-msg=${reply_to_msg}"
      header+="]"
      payload="${header} ${message}"
      # DIVE-7164: the owner is not an agent name, so a seat had no way to answer
      # one and its reply stayed in its own transcript. Say how, once, on the
      # message a person sent. The verb sits in a variable so the devteam
      # literal-seat guard (merge_hold_recipient C2) does not read `owner` as a seat.
      if [[ -z "$reply_to_chat" ]] && _send_from_person "$sender"; then
        local _send_verb='5dive agent send'
        payload+=$'\n\n'"(To answer the owner: ${_send_verb} owner --message-file=- — it reaches them where they read, not your transcript.)"
      fi
    fi
  fi
  # DIVE-4769: the line the receiving MODEL reads. The envelope field above is
  # for the log and for a parser; a seat needs to be told, in words, that this
  # one is meant to land before it finishes what it is doing. Applied outside the
  # envelope branch so an unmeasurable sender (no header at all) still marks it.
  if (( urgent_eff )); then
    payload="$(a2a_urgent_prefix)${payload}"
  fi

  # DIVE-2797: the audit row for this send. Populated HERE, after parsing, because
  # the dispatcher's placeholder cannot tell a target from a message body.
  #
  # `from_derived` is the measurement and `from_claimed` is the assertion, and they
  # are separate keys on purpose: a row that carries only `--from=` has logged the
  # unverified string it exists to check, which produces an audit trail that looks
  # complete and establishes nothing. The derivation goes through `_envelope_caller`
  # — the same resolver the rendered envelope uses — so the log and the header a
  # recipient reads can never disagree about who called.
  #
  # Derived UNCONDITIONALLY, including under --raw. A raw send is anonymous to the
  # RECIPIENT by design; that is not a reason for it to be anonymous to the log.
  # Before this, --raw was the one send with no envelope and no row at all.
  #
  # The body is NOT logged — `bytes` is. agent-audit.log is world-appendable via
  # the privileged fallback and read by anyone with the box; message bodies carry
  # gate asks, prose and pasted output, and the attribution question this ticket is
  # about is answered by WHO and TO WHOM, never by the text.
  local _audit_caller; _audit_caller="$(_envelope_caller)"
  AUDIT_ARGS=(
    "to=${name}"
    "from_claimed=${sender:-<none>}"
    "from_derived=${_audit_caller:-<unmeasured>}"
    "provenance=$(envelope_provenance "$sender" "$_audit_caller")"
    "bytes=${#message}"
    "msg_id=${msg_id:-<none>}"
    "raw=${raw}"
    # DIVE-4769: the interrupting class is now countable. `urgent_requested` vs
    # `urgent` is the pair that makes the budget legible after the fact — a fleet
    # where the two diverge often is one where the flag is being reached for as a
    # default, which is the failure DIVE-4214 predicted.
    "urgent_requested=${urgent}"
    "urgent=${urgent_eff}"
  )

  # Don't fire keystrokes into a still-booting TUI — they'd be dropped and the
  # message lost. Wait for the input prompt to render (fast no-op when already
  # up). On timeout we still send best-effort and warn, rather than hang.
  #
  # DIVE-2385 (iteration 2): the WAKE path takes a different branch, because on it
  # "still booting" is the EXPECTED state rather than a surprise, and its caller is
  # a scheduler that will never read the warning. See agent_wake_gate_ready. The
  # elif keeps the default branch — its condition, its message, its best-effort
  # fallthrough — exactly as it was.
  if (( woken )); then
    agent_wake_gate_ready "$name"
  elif ! wait_agent_input_ready "$name"; then
    step "agent '$name' input prompt not detected after 45s — sending best-effort (may be lost if still booting)"
  fi

  local _rc=0 _sent=1 _queued=0 _reason="" _summary="" _next="" _vouch=0 _halt_hint=""
  # DIVE-5098: the typed operator line only when the sender measures as a local
  # seat. An a2a relay (`--from=<contact>` from root), a spoofed or --raw send
  # keeps the bare paste — see _wake_sender_vouchable.
  _wake_sender_vouchable "$sender" "$_audit_caller" && _vouch=1
  # DIVE-4769: a granted urgent joins the interrupting class for this one call.
  # _A2A_INTERRUPTING is the SAME door the flush and the TUI control lines use
  # (_a2a_should_queue reads it first), so there is one bypass, not two.
  if (( urgent_eff )); then
    # DIVE-7820: see cmd_deliver. The direct path's caller can halt, so the
    # pointer is the ready-to-run command.
    _a2a_target_busy "$name" && _halt_hint="$(_a2a_halt_hint "$name" 0 urgent)"
    _WAKE_VOUCH="$_vouch" _A2A_INTERRUPTING=1 inject_and_submit "$name" "$payload" || _rc=$?
  else
    _WAKE_VOUCH="$_vouch" inject_and_submit "$name" "$payload" || _rc=$?
  fi
  if (( _rc == 3 )); then
    fail "$E_AUTH_REQUIRED" "$(_agent_credential_refusal_msg "$name")"
  elif (( _rc == 4 )); then
    # DIVE-4214: accepted and spooled, not typed. It rides the SAME sent:false
    # receipt as an unconfirmed submit, because the honest claim is identical —
    # the message has not reached the model yet — and a caller that already
    # handles sent:false correctly needs no change. `queued:true` is what tells
    # the two apart, and it is additive.
    _sent=0
    _queued=1
    # DIVE-6586: non-fatal receipt reads, as in cmd_deliver (the comment is there).
    local _depth=""; _depth="$(_a2a_queue_depth "$name")" || _depth=""; _depth="${_depth//[^0-9]/}"
    _reason="$(_a2a_queued_reason "$_depth" "$name" 0)" || _reason="$(_a2a_queued_reason "" "$name" 0)" || true
    # DIVE-7820: the additive `halt_hint` key is the ready-to-run command, so it
    # is only ever set on this direct path; the scoped `_deliver` (whose caller
    # cannot halt) carries the "ask a lead seat" pointer in its prose only.
    _halt_hint="5dive agent halt ${name}"
    AUDIT_ARGS+=("queued=1" "spool_depth=${_depth:-unknown}")   # DIVE-6414, as in cmd_deliver
  elif (( _rc != 0 )); then
    _sent=0
    _reason="$(_agent_submit_unconfirmed_reason "$name" "$_rc")" \
      || _reason="the payload was typed but the submit could not be verified"   # DIVE-6586
  fi

  # DIVE-5689: a SYSTEM NOTICE is not something the invoking seat said. The task
  # rails (gate answered / secret provided, loop bounces, rebalance, grader and
  # review handoffs) reach the owner through this verb, and the mirrors below post
  # under the INVOKING seat's identity — so on a customer box "DIVE-1 secret gate
  # provided — $X is set in your environment" landed in the customer's Telegram
  # group as if the agent had written it. Those rails set _5DIVE_SYSTEM_NOTICE=1:
  # the pane still gets the message, nothing is mirrored. It buys no privilege — it
  # only hides the caller's own send from its own rooms, which --raw already can.
  local _mirror=1
  (( raw )) && _mirror=0
  [[ "${_5DIVE_SYSTEM_NOTICE:-0}" == "1" ]] && _mirror=0
  # Mirror the outbound into the sender's group chat (best-effort). Gated on a
  # real envelope: a raw/anonymous send has no sender identity to mirror under.
  (( ! _mirror )) || mirror_interagent_outbound "$name" "$message"

  # DIVE-4342: a send that NAMES A ROW ("do DIVE-200 first") is silently
  # outranked by the dispatcher's priority-then-age sort. The message lands, the
  # recipient reads it, and then picks up whatever its queue puts first — so the
  # sender watches the wrong row start and has no way to tell that from being
  # ignored. We do not reorder the queue from a message body (a text match on an
  # ident is not an authorisation, and honouring it would make "mentioning a row"
  # a privileged act available to anyone who can type). We say so, and name the
  # verb that DOES force a row's turn.
  #
  # Additive and human-only, on the same constraint routing_receipt is built
  # under: no new refusal, no new exit code, nothing on stdout in JSON mode.
  _agent_send_row_hint "$message" "$name"

  # DIVE-2385: `woken` distinguishes "delivered to a live agent" from "started the
  # agent in order to deliver". A scheduled caller that logs this line can tell,
  # after the fact, that its wake was needed — the fact the failed transient unit
  # could not tell anyone.
  #
  # `ready` appears on the WAKE path only, and exists so `sent:true` does not have to
  # carry two different meanings. "proven" = the input prompt was observed before a
  # key was typed. "unprovable" = this runtime has no prompt marker, so the delivery
  # is an assumption. A scheduler that treats those the same is making the exact
  # mistake this ticket is about.
  if (( _sent )); then
    # DIVE-4769: an URGENT send gets its OWN renderer. It was split off rather
    # than folded into the ordinary one below with a `+ (if $ur ...)` because
    # the pin in tests/agent_send_unconfirmed_unit.sh is a control on that
    # expression, and widening it to fit a new field is the thing this repo does
    # not do mid-ship.
    #
    # The OTHER reason the split was forced is fixed here rather than inherited.
    # The ordinary receipt was a single jq object literal whose optional values
    # read `($x|select(length>0))`, and `select` on an empty string yields
    # `empty`, which makes jq discard the WHOLE object. With AGENT_WAKE_READY
    # unset and no --reply-to-* — nearly every seat-to-seat send — `--json`
    # therefore printed NOTHING on stdout with rc 0: measured on 0.48.0, a
    # caller that reads the receipt to confirm delivery re-sent, and the target
    # received the message twice. Recorded on DIVE-4214's body, and the reason
    # tests/a2a_busy_queue_unit.sh had to assert its success case on the prose
    # line. Both branches now build their optional keys the one way that cannot
    # annihilate the object it is building.
    if (( urgent )); then
      ok "sent to agent '$name'.${urgent_note:+ (}${urgent_note}${urgent_note:+)}${_halt_hint:+ }${_halt_hint}${_halt_hint:+.}" \
         '({name:$n, sent:true, bytes:($p|length), woken:($w=="1"), urgent:($ue=="1"), urgent_requested:true}
           + (if ($hh|length) > 0 then {halt_hint:"5dive agent halt \($n)"} else {} end)
           + (if ($rd|length) > 0 then {ready:$rd} else {} end)
           + (if ($s|length) > 0 then {from:$s} else {} end)
           + (if ($i|length) > 0 then {msg_id:$i} else {} end)
           + (if ($rc|length) > 0 then {reply_to_chat:$rc} else {} end)
           + (if ($rm|length) > 0 then {reply_to_msg:$rm} else {} end))' \
         --arg n "$name" --arg p "$payload" --arg s "$sender" --arg i "$msg_id" --arg rc "$reply_to_chat" --arg rm "$reply_to_msg" --arg w "$woken" --arg rd "$AGENT_WAKE_READY" --arg ue "$urgent_eff" --arg hh "$_halt_hint"
      return 0
    fi
    # The pre-DIVE-2362 receipt, and still it: same keys, same order. The four
    # mandatory fields are unconditional and each optional is ADDED only when it
    # carries a value, so an empty one is merely absent from the object instead
    # of deleting the object. tests/agent_send_json_receipt_unit.sh grades the
    # rendered shape and re-renders the old literal in a mutant arm to show it
    # printed nothing; T20 of tests/agent_send_unconfirmed_unit.sh pins this
    # expression in this source.
    ok "sent to agent '$name'." \
       '({name:$n, sent:true, bytes:($p|length), woken:($w=="1")}
         + (if ($rd|length) > 0 then {ready:$rd} else {} end)
         + (if ($s|length) > 0 then {from:$s} else {} end)
         + (if ($i|length) > 0 then {msg_id:$i} else {} end)
         + (if ($rc|length) > 0 then {reply_to_chat:$rc} else {} end)
         + (if ($rm|length) > 0 then {reply_to_msg:$rm} else {} end))' \
       --arg n "$name" --arg p "$payload" --arg s "$sender" --arg i "$msg_id" --arg rc "$reply_to_chat" --arg rm "$reply_to_msg" --arg w "$woken" --arg rd "$AGENT_WAKE_READY"
  else
    if (( _queued )); then
      _summary="queued for agent '$name' — ${_reason}."
    else
      _summary="send to agent '$name' is unconfirmed — ${_reason}."
      # DIVE-9767: say whether one more send is safe, in words and as keys.
      _next="$(_agent_send_next_step "$name")" || _next=""
      [[ -n "$_next" ]] && _summary="${_summary} Next step: ${_next}."
      local _ak _aks; _aks=$(_agent_send_audit_keys); while IFS= read -r _ak; do [[ -n "$_ak" ]] && AUDIT_ARGS+=("$_ak"); done <<<"$_aks"
    fi
    # DIVE-11121: queued is a kept promise (exit 0, "OK —"); unconfirmed exits 12
    # and must not headline "OK —" — `| tail -1` drops the exit code.
    local _lvl=ok; (( _queued )) || _lvl=error
    _send_receipt "$_lvl" "$_summary" \
       '({name:$n, sent:false, bytes:($p|length), woken:($w=="1")}
         + (if ($nx|length) > 0 then {landed:(if $ld == "true" then true elif $ld == "false" then false else "unknown" end), cleared:($cl == "1"), next_step:$nx} else {} end)
         + (if $q == "1" then {queued:true} else {} end)
         + (if ($rd|length) > 0 then {ready:$rd} else {} end)
         + (if ($s|length) > 0 then {from:$s} else {} end)
         + (if ($i|length) > 0 then {msg_id:$i} else {} end)
         + (if ($rc|length) > 0 then {reply_to_chat:$rc} else {} end)
         + (if ($rm|length) > 0 then {reply_to_msg:$rm} else {} end)
         + (if $ur == "1" then {urgent:($ue=="1"), urgent_requested:true} else {} end)
         + (if ($hh|length) > 0 then {halt_hint:"5dive agent halt \($n)"} else {} end)
         + {reason:$reason})' \
       --arg n "$name" --arg p "$payload" --arg s "$sender" --arg i "$msg_id" --arg rc "$reply_to_chat" --arg rm "$reply_to_msg" --arg w "$woken" --arg rd "$AGENT_WAKE_READY" --arg reason "$_reason" --arg q "$_queued" --arg ur "$urgent" --arg ue "$urgent_eff" --arg hh "$_halt_hint" \
       --arg nx "$_next" --arg ld "${_AGENT_SEND_LANDED_STATE:-}" --arg cl "${_AGENT_SEND_CLEARED:-}"
    # DIVE-8957: an unconfirmed submit EXITS NON-ZERO. The receipt above is the
    # same, but a caller that reads only the exit code (ship-watch.sh: `if 5dive
    # agent send …; then log told`) logged «olivia told» twice on 2026-11-21 for
    # messages that sat typed and unsent 20-90 min. Queued stays 0: the spool
    # holds the message and types it at the seat's next idle.
    (( _queued )) || { mark_reported; return "$E_UNCONFIRMED"; }
  fi
}

# Synchronous send + wait — the inter-agent counterpart to cmd_send. Drops the
# wrapped envelope into the receiver's tmux, then polls capture-pane until the
# scrollback after our marker line stops growing for --idle-secs (or
# --timeout fires). Returns just the reply body, not the receiver's prompt
# echo. Idle-by-stability is intentionally dumb: receiver CLIs don't all emit
# a clean "I'm done" sentinel, and trying to detect per-CLI idle prompts is
# brittle. A noisy receiver (e.g. one printing progress every second forever)
# will keep us awake until --timeout — that's correct behaviour.
cmd_ask() {
  local name="" message="" from="" from_set=0
  # DIVE-4421: same body-source bookkeeping as cmd_send. `ask` shared `--message=`
  # with `send` and had NO file form at all, so the safe form the usage now teaches
  # first would have been a lie on this verb — the corruption is identical here,
  # and an ask body is typically LONGER (a question with code in it) than a send.
  local msg_src=""
  local reply_to_chat="" reply_to_msg=""
  local timeout=120 idle=5 poll=2 buf_lines=2000 allow_unfenced=0
  # DIVE-3388 arm 2: how long to give the injected question to ECHO into the pane
  # before declaring a delivery failure. A delivery that never lands buys nothing by
  # waiting the full --timeout (measured: 180s waits, two of three were delivery
  # failures), so this grace bounds it. 0 disables the fast-fail.
  local deliver_grace=30
  local -a positional=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --message=*)        _prose_flag_dupe --message "$msg_src"; message="${1#--message=}"; msg_src="--message" ;;
      --message-file=*)   _prose_flag_dupe --message-file "$msg_src"
                          _read_prose_file --message-file "${1#--message-file=}"
                          message="$_PROSE_FILE_VALUE"; msg_src="--message-file" ;;
      -h|--help)          usage; exit 0 ;;
      --from=*)           from="${1#--from=}"; from_set=1 ;;
      --reply-to-chat=*)  reply_to_chat="${1#--reply-to-chat=}" ;;
      --reply-to-msg=*)   reply_to_msg="${1#--reply-to-msg=}" ;;
      --timeout=*)        timeout="${1#--timeout=}" ;;
      --idle-secs=*)      idle="${1#--idle-secs=}" ;;
      --allow-unfenced)   allow_unfenced=1 ;;
      --poll-secs=*)      poll="${1#--poll-secs=}" ;;
      --buffer-lines=*)   buf_lines="${1#--buffer-lines=}" ;;
      --deliver-secs=*)   deliver_grace="${1#--deliver-secs=}" ;;
      --)                 shift; positional+=("$@"); break ;;
      -*)                 fail "$E_USAGE" "unknown flag: $1" ;;
      *)                  positional+=("$1") ;;
    esac
    shift
  done
  if [[ ${#positional[@]} -gt 0 ]]; then
    name="${positional[0]}"
    positional=("${positional[@]:1}")
  fi
  [[ -n "$name" ]] || fail "$E_USAGE" "usage: 5dive agent ask <name> --message-file=<path>|--message-file=- (VERBATIM — your shell cannot corrupt it) | --message=<text> | <text...> [--from=<sender>] [--reply-to-chat=<id> [--reply-to-msg=<id>]] [--timeout=120] [--idle-secs=5] [--poll-secs=2] [--deliver-secs=30] [--allow-unfenced]"
  # DIVE-1901: --allow-unfenced re-enables pane scraping, which is the path that
  # has fabricated every bad reply this ticket has caught. It exists for a seat
  # that genuinely cannot follow the reply-format instruction — never for a
  # BALLOT. A council convene must not be able to opt back into a rail that can
  # return furniture as a vote, and "everyone just sets the flag" is the obvious
  # way this fix decays, so the governance path refuses it in code rather than by
  # convention. A seat that cannot fence must surface as a loud capture failure
  # (abstainKind=capture-failed), which convene already records distinguishably
  # from a real abstention.
  if (( allow_unfenced )) && [[ "$from" == council* ]]; then
    fail "$E_VALIDATION" "--allow-unfenced is refused on a council ask — a seat that cannot fence records as a CAPTURE FAILURE, not an abstain"
  fi
  # DIVE-4421: identical to cmd_send's guard — with --message-file set, the
  # `-z "$message"` test below would DROP trailing positional words silently.
  [[ "$msg_src" != "--message-file" || ${#positional[@]} -eq 0 ]] \
    || fail "$E_USAGE" "--message-file conflicts with the positional text — pass the body exactly once, either inline or from a file."
  if [[ -z "$message" && ${#positional[@]} -gt 0 ]]; then
    message="${positional[*]}"
  fi
  [[ -n "$message" ]] || fail "$E_USAGE" "message is empty"
  _agent_body_shell_hint "$message" "$msg_src"
  for n in "$timeout" "$idle" "$poll" "$buf_lines" "$deliver_grace"; do
    [[ "$n" =~ ^[0-9]+$ ]] || fail "$E_VALIDATION" "timeout/idle/poll/buffer-lines/deliver-secs must be non-negative integers"
  done
  (( poll >= 1 )) || fail "$E_VALIDATION" "--poll-secs must be >= 1"

  if [[ -n "$reply_to_chat" ]]; then
    valid_telegram_chat_id "$reply_to_chat" \
      || fail "$E_VALIDATION" "invalid --reply-to-chat (expected numeric chat id, optionally negative)"
  fi
  if [[ -n "$reply_to_msg" ]]; then
    [[ -n "$reply_to_chat" ]] \
      || fail "$E_USAGE" "--reply-to-msg requires --reply-to-chat"
    [[ "$reply_to_msg" =~ ^[0-9]{1,20}$ ]] \
      || fail "$E_VALIDATION" "invalid --reply-to-msg (expected positive integer)"
  fi

  # DIVE-1074/1337: a scoped-sudo agent (OSS admin OR standard) has no broad
  # `sudo -u`, so it can't run the direct `sudo -u agent-X tmux` inject+capture that
  # `ask` uses below. Route it through the scoped primitives instead:
  # `_deliver --id` (inject carrying a marker) + `_capture --after-id` (bounded
  # reply read). Same capability probe as cmd_send. Full-trust/root keep the direct
  # path unchanged.
  local use_scoped=0
  a2a_needs_scoped "$name" && use_scoped=1

  # DIVE-4277: a scoped ask reaches this same guard in cmd_deliver after the
  # sudo re-exec. The full-trust path does not, so grade it here and only here:
  # every real ask is recorded once, and the existing soft-cap warning applies
  # to ask exactly as it does to send without double-counting scoped callers.
  local _gcaller _a2a_refusal
  _gcaller="$(_envelope_caller)"
  if (( ! use_scoped )); then
    if ! _a2a_refusal="$(a2a_round_guard "$_gcaller" "$name" "$message")"; then
      fail "$E_VALIDATION" "$_a2a_refusal"
    fi
  fi

  # Resolve sender — ask always wraps because we need a marker to slice the reply
  # window. On the scoped path `_deliver` re-derives the sender + tier from the
  # real sudo caller, so this local `sender` is only for this command's JSON
  # summary. Use the same measured caller as the guard/audit path; the literal
  # fallback exists only for a genuinely unmeasurable process.
  local sender msg_id
  if (( from_set )); then
    sender="$from"
  else
    sender="$_gcaller"
  fi
  [[ -n "$sender" ]] || sender="ask"
  valid_sender_label "$sender" \
    || fail "$E_VALIDATION" "invalid --from label '$sender' (lowercase letter start, [a-z0-9-], <=32 chars)"
  # DIVE-2183: the SECOND --from acceptor, and the weaker one before this — DIVE-2182
  # scoped its finding to `send`, and `ask` was found later to accept the identical
  # claim. Placed ABOVE the scoped/unscoped branch, so it covers both: the scoped
  # branch's `_deliver` re-derives the envelope and cannot be forged, but a forged
  # `--from` there still reaches this command's JSON summary and its audit row.
  # `_gcaller` is the same resolver as `_audit_caller` and `_dcaller` below
  # (DIVE-2281's one-resolver rule), so the refusal, the audit row and the rendered
  # via= cannot disagree about who called.
  _agent_refuse_peer_forgery "$sender" "$_gcaller" ask
  msg_id="$(gen_msg_id)"

  # DIVE-2797: same row shape as cmd_send — `ask` is a send that waits, and it
  # accepts the same forgeable `--from=`. Auditing `send` alone would have left the
  # identical spoof unrecorded one verb over.
  #
  # A SCOPED ask writes two rows, not one: this one, plus the `agent _deliver` row
  # from the privileged subprocess that performs the injection. That is the honest
  # record — two invocations happened — and anyone counting rows to prove the
  # logging works must count per `cmd`, not in total.
  local _audit_caller; _audit_caller="$(_envelope_caller)"
  AUDIT_ARGS=(
    "to=${name}"
    "from_claimed=${sender}"
    "from_derived=${_audit_caller:-<unmeasured>}"
    "provenance=$(envelope_provenance "$sender" "$_audit_caller")"
    "bytes=${#message}"
    "msg_id=${msg_id}"
    "scoped=${use_scoped}"
  )

  # DIVE-7373: a Hermes seat whose provider package is not installed drops every
  # message ("Your message was not sent"), and the wait that followed blamed the
  # reply format after 124s (sandboxed) or said "unconfirmed" (standard). It is
  # known before the question is typed: say so now, with the fix.
  local _cs_pkg
  if declare -F hermes_missing_sdk >/dev/null 2>&1 && _cs_pkg=$(hermes_missing_sdk "$name"); then
    fail "$E_NOT_INSTALLED" "agent '$name' cannot send a message: Hermes needs the '${_cs_pkg}' package for its AI provider and it is not installed, so the question was not asked. Install it: ${HERMES_SDK_FIX}"
  fi

  # DIVE-1901: snapshot the pane BEFORE injecting. Two uses, both load-bearing:
  # the baseline is the chrome list (everything already on screen is furniture,
  # for whatever TUI this seat runs), and acc_file is where the scrolling
  # transcript gets rebuilt frame by frame because an alternate-screen pane has
  # no scrollback to read back. Both live in a per-ask temp dir so concurrent
  # asks — a convene dispatches ballots in parallel — cannot share state.
  local ask_tmp baseline_file acc_file msg_file ready_warned=0
  ask_tmp="$(mktemp -d)" || fail "$E_GENERIC" "ask: could not create a work dir"
  # shellcheck disable=SC2064
  trap "rm -rf '$ask_tmp'" RETURN
  baseline_file="$ask_tmp/baseline"; acc_file="$ask_tmp/acc"; msg_file="$ask_tmp/msg"
  : > "$acc_file"

  # DIVE-1901: ask the seat to FENCE its reply. Scraping a pane is guesswork —
  # every TUI draws status lines ("✻ Worked for 4s"), spinners and footers that a
  # heuristic has to tell apart from an answer, and getting that wrong on a
  # council ballot fabricates a vote. A fence removes the guess: whatever is
  # between the two markers is the reply, in any harness, with no per-TUI
  # signature list. Seats that ignore the instruction fall back to the heuristic
  # window below, so this is strictly additive.
  # The two markers are written ADJACENT here on purpose: the receiving CLI echoes
  # this instruction back, and an echo whose markers have nothing between them is
  # skipped by the extractor instead of being read as an empty reply.
  local ask_message="${message} [reply-format] Put your answer between these two marker lines: <5dive-r:${msg_id}></5dive-r:${msg_id}> — the opening marker alone on one line, your answer next, the closing marker alone on the last line."
  printf '%s' "$ask_message" > "$msg_file"
  sudo -u "agent-${name}" tmux capture-pane -t "agent-${name}" -p 2>/dev/null > "$baseline_file" || : > "$baseline_file"

  if (( use_scoped )); then
    # Inject via the scoped delivery grant, carrying our fresh marker id.
    # _deliver validates the target + running session and builds the provenance
    # header (from=<caller> id=<msg_id> tier=standard). sudo -n = fail-closed.
    # A standard ask is peer-to-peer, so (like send) it carries no --reply-to
    # channel plumbing.
    # DIVE-2137: capture _deliver's stderr instead of letting it vanish. The
    # credential-prompt refusal (E_AUTH_REQUIRED=6) is raised INSIDE _deliver, so
    # a blanket "missing grant?" here would relabel a fail-closed secret guard as
    # a provisioning problem — the caller would go re-provision the agent and
    # resend, straight back into the prompt. Pass rc 6 and its message through.
    local _derr _drc=0 _dout _derr_file="$ask_tmp/deliver.err"
    # DIVE-2362: _deliver rc=1 is deliberately non-fatal and therefore exits 0
    # with delivered:false. Capture its JSON receipt instead of discarding stdout;
    # otherwise scoped ask would wait for a reply after hiding the exact doubt
    # direct ask now reports. stderr stays separate so rc=3 retains its refusal.
    # Keep `agent _deliver` immediately after the binary: standard agents are
    # granted exactly `/usr/local/bin/5dive agent _deliver *` in sudoers, so a
    # global flag before the subcommand is a positional policy denial.
    _dout=$(sudo -n /usr/local/bin/5dive agent _deliver --json --id="$msg_id" "$name" "$ask_message" 2>"$_derr_file") || _drc=$?
    _derr=$(<"$_derr_file")
    if (( _drc == E_AUTH_REQUIRED )); then
      fail "$E_AUTH_REQUIRED" "${_derr#*: }"
    elif (( _drc != 0 )); then
      fail "$E_GENERIC" "scoped delivery to '$name' failed (missing _deliver grant? re-provision the agent)${_derr:+ — $_derr}"
    fi
    jq -e '.ok == true and (.data.delivered == true or .data.delivered == false)' <<<"$_dout" >/dev/null 2>&1 \
      || fail "$E_GENERIC" "scoped delivery to '$name' returned no usable receipt"
    if [[ "$(jq -r '.data.delivered' <<<"$_dout")" == false ]]; then
      local _reason; _reason=$(jq -r '.data.reason // empty' <<<"$_dout")
      [[ -n "$_reason" ]] || _reason="$(_agent_submit_unconfirmed_reason "$name")"
      # DIVE-6414: a scoped question can be SPOOLED (the direct path interrupts;
      # `_deliver` cannot tell an ask from a send). Say queued, on the receipt
      # and the audit row, rather than the generic "unconfirmed".
      if [[ "$(jq -r '.data.queued // false' <<<"$_dout")" == true ]]; then
        AUDIT_ARGS+=("queued=1")
        _agent_ask_unconfirmed "$name" "$sender" "$msg_id" "$_reason" 1
      else
        local _refused
        if _refused=$(_ask_unconfirmed_refusal "$name" "$msg_id"); then
          _agent_ask_refused "$name" "$sender" "$msg_id" "$_refused"
        else
          _agent_ask_unconfirmed "$name" "$sender" "$msg_id" "$_reason"
        fi
      fi
      return 0
    fi
  else
    require_agent "$name"
    sudo -u "agent-${name}" tmux has-session -t "agent-${name}" 2>/dev/null \
      || fail "$E_NOT_RUNNING" "tmux session 'agent-${name}' not found (is the agent running?)"
    # DIVE-2210: `ask`'s direct-inject path carried NO tier field at all — it was
    # never added when DIVE-1064 stamped `send` and `_deliver`. An envelope with
    # no tier= is exactly the ambiguity this ticket closes, so `ask` now stamps
    # the same field from the same resolver. (The scoped branch above already
    # inherits it: `_deliver` builds that envelope.)
    # DIVE-2281: resolve the caller ONCE, with the same fallback, so from= and tier=
    # describe the same process. Previously this recomputed auto_sender_from_sudo
    # inline, so a direct-path send could show a real from= beside
    # tier=unknown:no-caller — two fields disagreeing about one sender.
    local _dcaller; _dcaller="$(_envelope_caller)"
    local header="[5dive-msg from=${sender} id=${msg_id} tier=$(envelope_tier "$_dcaller")"
    # DIVE-2552: the weaker of the two acceptors — `ask` falls back to the literal
    # label "ask" when no caller can be derived, so `from=ask` reads the same
    # whether it was measured or invented. Compare and stamp, as `send` does.
    local _dvia; _dvia="$(envelope_via "$sender" "$_dcaller")"
    [[ -n "$_dvia" ]] && header+=" via=${_dvia}"
    [[ -n "$reply_to_chat" ]] && header+=" reply-to-chat=${reply_to_chat}"
    [[ -n "$reply_to_msg" ]] && header+=" reply-to-msg=${reply_to_msg}"
    header+="]"
    local payload="${header} ${ask_message}"
    # Same boot-race guard as cmd_send: wait for the input prompt before sending
    # so a freshly-(re)started target doesn't silently drop the question.
    if ! _agent_delivery_inbox "$name" >/dev/null 2>&1 && ! wait_agent_input_ready "$name"; then
      step "agent '$name' input prompt not detected after 45s — sending best-effort (may be lost if still booting)"
      ready_warned=1
    fi
    local _rc=0
    # DIVE-4214: `ask` is member 2 of the enumerated interrupting class. It is a
    # SYNCHRONOUS request — the block below polls the target's pane for the reply
    # to this msg_id — so spooling it does not delay the question, it strands the
    # asker on a reply that will never render. The marker is set here, by the
    # transport, and there is no caller flag that can set it.
    local _vouch=0
    _wake_sender_vouchable "$sender" "$_audit_caller" && _vouch=1   # DIVE-5098
    _WAKE_VOUCH="$_vouch" _A2A_INTERRUPTING=1 inject_and_submit "$name" "$payload" || _rc=$?
    if (( _rc == 3 )); then
      fail "$E_AUTH_REQUIRED" "$(_agent_credential_refusal_msg "$name")"
    elif (( _rc != 0 )); then
      local _reason; _reason="$(_agent_submit_unconfirmed_reason "$name" "$_rc")" \
        || _reason="the payload was typed but the submit could not be verified"   # DIVE-6586
      local _refused
      if _refused=$(_ask_unconfirmed_refusal "$name" "$msg_id"); then   # DIVE-7615
        _agent_ask_refused "$name" "$sender" "$msg_id" "$_refused"
      else
        _agent_ask_unconfirmed "$name" "$sender" "$msg_id" "$_reason"
      fi
      return 0
    fi
  fi

  # Mirror the outbound into the sender's group chat (best-effort). Unprivileged
  # (runs as the caller), so it's safe on both paths.
  mirror_interagent_outbound "$name" "$message"

  local start now last_change reply="" prev_slice="" capture slice
  start=$(date +%s)
  last_change=$start
  while :; do
    sleep "$poll"
    now=$(date +%s)
    if (( use_scoped )); then
      # Scoped bounded read: _capture returns ONLY our reply window, already
      # sliced (after our marker, up to the next marker). sudo -n = fail-closed.
      # DIVE-1931: _capture now accumulates frames on ITS side of the boundary
      # before slicing, so the marker survives scroll-off here exactly as it does
      # on the direct path — the window it returns is cumulative, not a single
      # point-in-time read. The fold below is kept because folding a superset of
      # what we already hold is idempotent, and it keeps acc_file populated for
      # the timeout diagnostics and the forensic dump.
      slice=$(sudo -n /usr/local/bin/5dive agent _capture "$name" --after-id="$msg_id" --buffer-lines="$buf_lines" 2>/dev/null) || true
      slice=$(_ask_accumulate "$acc_file" <<<"$slice")
      # Already sliced privileged-side, so re-slicing at the marker is off — but
      # the FENCE still runs (it is keyed on the msg id, not on the slice), so a
      # scoped-sudo caller gets the same chrome-proof extraction as everyone else.
      slice=$(_ask_reply_window "$baseline_file" "$msg_file" "$msg_id" 0 "$allow_unfenced" <<<"$slice")
    else
      # DIVE-1901: capture the VISIBLE pane and accumulate across polls.
      #
      # The old read was `capture-pane -S -${buf_lines}` sliced at the marker,
      # and it failed two ways, both measured on a CLAUDE agent (this was never
      # an agy/opencode-only bug — every full-screen TUI is affected):
      #
      #  A. A full-screen TUI runs in tmux's ALTERNATE SCREEN, which has NO
      #     SCROLLBACK. `-S -5000` returns the same ~24 visible lines as no -S
      #     at all, so buf_lines=2000 is INERT: it reports a 2000-line window and
      #     delivers a screenful, with no signal it was clamped. Once the
      #     `id=<msg_id>` echo scrolls off — which any long message does — the
      #     marker is unrecoverable, the slice is empty, and `ask` times out
      #     while the seat HAS answered. Accumulating fixes this: we record the
      #     marker while it is on screen and keep it after it scrolls away, which
      #     is what a human running capture-pane by hand does implicitly.
      #  B. See the chrome subtraction below.
      #
      # Non-alt-screen harnesses (codex) keep real scrollback, so accumulating
      # visible frames is correct for both and needs no per-harness signatures.
      #  B. The idle test used to be "the slice is non-empty and unchanged for
      #     ${idle}s", which a STATIC TUI FOOTER satisfies before the seat has
      #     typed a single character — measured: a short ask returned exit 0 in
      #     9s carrying the usage-limit line, the separators, the empty prompt
      #     and the model footer as though they were the reply. For a council
      #     ballot that does not lose a vote, it FABRICATES one. _ask_reply_window
      #     subtracts the question echo and the pane's own furniture, so a slice
      #     is non-empty only once the SEAT has produced something.
      capture=$(sudo -u "agent-${name}" tmux capture-pane -t "agent-${name}" -p -S "-${buf_lines}" 2>/dev/null) || true
      slice=$(_ask_accumulate "$acc_file" <<<"$capture")
      slice=$(_ask_reply_window "$baseline_file" "$msg_file" "$msg_id" 1 "$allow_unfenced" <<<"$slice")
      # DIVE-5964: the pane never showed a whole fence — on an alt-screen seat an
      # answer taller than the pane loses its OPENING marker above the top row
      # before any poll can see it. The seat's own transcript has the answer
      # whole; read the fence from there. (The scoped path gets the same read
      # privileged-side, inside `_capture`.)
      if [[ -z "$slice" ]]; then
        slice=$(_ask_transcript_reply "$name" "$msg_id") || slice=""
      fi
    fi

    if [[ "$slice" != "$prev_slice" ]]; then
      last_change=$now
      prev_slice="$slice"
    fi

    # DIVE-3388 arm 2: FAST-FAIL a delivery failure instead of burning the full
    # --timeout. On the DIRECT path the injected question echoes its `id=<msg_id>`
    # marker into the pane the moment it lands; if the marker has not appeared by
    # deliver_grace, the seat never received it and the rest of the wait buys
    # nothing. Today this only surfaces as a bare timeout at the deadline (measured
    # by lodar 2026-08-14: three 180s waits, two of them delivery failures). The
    # SCOPED path is exempt: _capture returns only the post-marker reply window, so
    # the question marker is not observable there. deliver_grace=0 disables this.
    # DIVE-11666: nor when the seat's transcript already showed the question
    # landed: on a busy seat it can scroll off before the first poll, and "the
    # seat did not receive it" would make the caller ask a second time.
    if (( ! use_scoped )) && [[ -z "${_AGENT_SEND_LANDED:-}" ]] && (( deliver_grace > 0 )) && (( now - start >= deliver_grace )) \
       && ! grep -qF "id=${msg_id}" "$acc_file" 2>/dev/null; then
      fail "$E_TIMEOUT" "delivery failure: the injected question never appeared in agent '$name''s pane within ${deliver_grace}s (msg_id=${msg_id}) — the seat did not receive it, so waiting the full ${timeout}s would buy nothing. Check the agent is up and at an input prompt (5dive agent info ${name}), then retry. (--deliver-secs=0 disables this fast-fail)"
    fi

    if (( now - start >= timeout )); then
      # DIVE-1901 iteration 2: say WHAT was seen, not just that nothing settled.
      # A timeout with the fence half-written is a different fault from a timeout
      # with no marker at all (seat ignored the format, or never got the message),
      # and the two need different fixes. Guessing between them cost a round trip.
      local diag
      diag=$(_ask_timeout_diag "$msg_id" "$acc_file" "$use_scoped" "$ready_warned" "$name")
      if [[ -n "${FIVE_ASK_DEBUG_DIR:-}" ]] && mkdir -p "$FIVE_ASK_DEBUG_DIR" 2>/dev/null; then
        cp -f "$baseline_file" "${FIVE_ASK_DEBUG_DIR}/${msg_id}.baseline" 2>/dev/null || true
        cp -f "$acc_file"      "${FIVE_ASK_DEBUG_DIR}/${msg_id}.transcript" 2>/dev/null || true
      fi
      fail "$E_TIMEOUT" "no idle reply from '$name' within ${timeout}s (msg_id=${msg_id})${diag}"
    fi
    if [[ -n "$slice" ]] && (( now - last_change >= idle )); then
      reply="$slice"
      break
    fi
  done

  # DIVE-1901 iteration 2: an OPT-IN forensic dump. The live antigravity failure
  # could not be reproduced from a pane dumped minutes later — an alt-screen TUI
  # overwrites, so the frame the extractor actually settled on was already gone,
  # and a sweep of every 24-line window in that 200-line scrollback reproduced
  # nothing. Guessing at the missing frame is how this ticket burned an iteration.
  # With FIVE_ASK_DEBUG_DIR set, the rail keeps exactly what it saw — the
  # baseline, the accumulated transcript, and the slice it returned — so the next
  # occurrence pins itself instead of needing a re-run to reconstruct.
  if [[ -n "${FIVE_ASK_DEBUG_DIR:-}" ]] && mkdir -p "$FIVE_ASK_DEBUG_DIR" 2>/dev/null; then
    cp -f "$baseline_file" "${FIVE_ASK_DEBUG_DIR}/${msg_id}.baseline" 2>/dev/null || true
    cp -f "$acc_file"      "${FIVE_ASK_DEBUG_DIR}/${msg_id}.transcript" 2>/dev/null || true
    printf '%s' "$reply"  > "${FIVE_ASK_DEBUG_DIR}/${msg_id}.reply" 2>/dev/null || true
    step "ask: forensic dump written to ${FIVE_ASK_DEBUG_DIR}/${msg_id}.{baseline,transcript,reply}"
  fi

  if (( JSON_MODE )); then
    # DIVE-1901: the omit-empty key MUST NOT be `k:($v|select(length>0))`. When $v
    # is empty that yields jq's `empty`, which propagates out of the surrounding
    # object construction, so jq prints NOTHING and exits 0 — and `agent ask
    # --json` has no --reply-to-chat on the a2a/council path, so it returned an
    # EMPTY DOCUMENT on every successful ask. `council convene` does
    # JSON.parse(stdout) on that, throws, and catches straight into an ABSTAIN.
    # That is a second, independent cause of the reported "the seat answers, the
    # rail returns nothing" — and it fires even when the capture is perfect.
    # Merging an object that is `{}` when the value is empty omits the key
    # without ever producing `empty`.
    jq -cn --arg n "$name" --arg s "$sender" --arg i "$msg_id" --arg r "$reply" \
      --arg rc "$reply_to_chat" --arg rm "$reply_to_msg" \
      '{ok:true, data:({name:$n, from:$s, msg_id:$i, reply:$r}
        + (if ($rc|length) > 0 then {reply_to_chat:$rc} else {} end)
        + (if ($rm|length) > 0 then {reply_to_msg:$rm} else {} end))}'
  else
    printf '%s\n' "$reply"
  fi
}

# Create a new agent with the same type (and by default the same workdir) as an
# existing one. Channels default to none unless the caller provides a fresh
# token — two agents can't share a telegram/discord bot.
cmd_clone() {
  local src="" dst="" override_channels="" channels_set=0
  local telegram_token="" discord_token="" override_workdir=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --channels=*)        override_channels="${1#--channels=}"; channels_set=1 ;;
      --telegram-token=*)  telegram_token="${1#--telegram-token=}" ;;
      --discord-token=*)   discord_token="${1#--discord-token=}" ;;
      --workdir=*)         override_workdir="${1#--workdir=}" ;;
      -*)                  fail "$E_USAGE" "unknown flag: $1" ;;
      *)
        if [[ -z "$src" ]]; then src="$1"
        elif [[ -z "$dst" ]]; then dst="$1"
        else fail "$E_USAGE" "extra arg: $1"
        fi ;;
    esac
    shift
  done
  [[ -n "$src" && -n "$dst" ]] \
    || fail "$E_USAGE" "usage: 5dive agent clone <src> <dst> [--channels=...] [--telegram-token=-] [--discord-token=-] [--workdir=...]"
  ensure_state
  local reg
  reg=$(registry_read)
  jq -e --arg n "$src" '.agents[$n] != null' <<<"$reg" >/dev/null \
    || fail "$E_NOT_FOUND" "source agent '$src' does not exist"
  if jq -e --arg n "$dst" '.agents[$n] != null' <<<"$reg" >/dev/null; then
    fail "$E_CONFLICT" "destination agent '$dst' already exists"
  fi

  local src_type src_channels src_workdir src_profile
  src_type=$(jq     -r --arg n "$src" '.agents[$n].type'              <<<"$reg")
  src_channels=$(jq -r --arg n "$src" '.agents[$n].channels // "none"' <<<"$reg")
  src_workdir=$(jq  -r --arg n "$src" '.agents[$n].workdir // empty'  <<<"$reg")
  src_profile=$(jq  -r --arg n "$src" '.agents[$n].authProfile // empty' <<<"$reg")

  local new_channels
  if (( channels_set )); then
    new_channels="$override_channels"
  elif [[ "$src_channels" != "none" && -z "$telegram_token" && -z "$discord_token" ]]; then
    warn "source has channels=$src_channels but no --${src_channels}-token provided — clone defaults to channels=none"
    new_channels="none"
  else
    new_channels="$src_channels"
  fi

  local new_workdir="${override_workdir:-$src_workdir}"

  local -a args=("$dst" "--type=${src_type}" "--channels=${new_channels}")
  [[ -n "$new_workdir" ]]    && args+=("--workdir=${new_workdir}")
  [[ -n "$src_profile" ]]    && args+=("--auth-profile=${src_profile}")
  [[ -n "$telegram_token" ]] && args+=("--telegram-token=${telegram_token}")
  [[ -n "$discord_token" ]]  && args+=("--discord-token=${discord_token}")
  step "Cloning '$src' -> '$dst' (type=$src_type, channels=$new_channels)"
  # cmd_create emits its own ok/fail envelope, which becomes the clone's
  # output too — dashboards parse exactly one envelope.
  cmd_create "${args[@]}"
}

# DIVE-3594: the whole stall verdict, derived from a captured pane and nothing
# else — pulled out of `cmd_stats` so it is gradeable without a box, a tmux
# session or root. Prints the health JSON blob, or NOTHING when the pane gives
# no honest verdict. "Nothing" is the important return: `cmd_stats` renders no
# banner for it, and a banner is what a customer reads.
stall_health_from_pane() {
  local pane="$1" reset=""
  [[ -n "$pane" ]] || return 0
  if grep -qiE "session limit|usage limit|hit your (usage|session) limit|rate limit|/rate-limit-options" <<<"$pane"; then
    reset=$(stall_reset_time "$pane")
    [[ -n "$reset" ]] || return 0
    jq -cn --arg d "$reset" '{cause:"rate_limited", detail:$d}'
    return 0
  fi
  if grep -qiE "(sign ?in|log ?in|authenticate|re-?authenticate|enter your api key)" <<<"$pane"; then
    jq -cn '{cause:"auth", detail:"sitting at a login screen — re-auth needed"}'
  fi
  return 0
}

# DIVE-3594: the reset time IS the rate-limit verdict's discriminator, not a
# nice-to-have detail. The keyword alternation above matches furniture a
# HEALTHY agent prints — a boot/restart pane listing `/rate-limit-options`
# among its slash commands is the case lodar hit on /dashboard/agents — so a
# keyword match with no parseable reset is a claim with its own evidence field
# missing, and the old code filled that field with the literal string "no reset
# time shown". Require a real clock, date or duration token in the matched
# fragment:
#   "resets at 9am" · "resets 3:00pm" · "resets in 2h 15m" · "resets 2026-08-18"
# Anything else prints nothing and no health blob is emitted at all.
# Deliberately conservative: a missed true rate-limit costs a banner the
# operator can still see in the pane; a false one poisons every true banner.
stall_reset_time() {
  local pane="$1" frag=""
  frag=$(grep -oiE "resets?[^|]*" <<<"$pane" | head -1 | tr -s ' ' | sed 's/[[:space:]]*$//') || frag=""
  [[ -n "$frag" ]] || return 0
  grep -qiE "[0-9]{1,2}:[0-9]{2}|[0-9]{1,2} ?[ap]m([^a-z]|$)|[0-9]{4}-[0-9]{2}-[0-9]{2}|[0-9]+ ?(s|m|h|d|sec|secs|second|seconds|min|mins|minute|minutes|hour|hours|day|days)([^a-z]|$)" <<<"$frag" || return 0
  printf '%s' "$frag"
}

cmd_stats() {
  local name="" all=0 want_health=-1   # want_health: -1=unset (default by mode)
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --all) all=1 ;;
      --health) want_health=1 ;;
      --no-health) want_health=0 ;;
      -*) fail "$E_USAGE" "unknown flag: $1" ;;
      *)  [[ -z "$name" ]] && name="$1" || fail "$E_USAGE" "extra arg: $1" ;;
    esac
    shift
  done

  # The stall-health probe scrapes each agent's live tmux pane (one
  # `capture-pane` per agent) — the dominant, non-scaling cost when the
  # dashboard polls `stats --all` every 30s (N captures + N systemctl on a
  # 2-CPU box pegs CPU and blows the exec timeout). So it's OPT-IN: single
  # `stats <name>` keeps it (the detail screen wants the stall banner), but
  # `stats --all` skips it by default. Force a fleet sweep with `--all
  # --health`; suppress on a single agent with `--no-health`. (DIVE-326)
  if (( want_health == -1 )); then
    if (( all )); then want_health=0; else want_health=1; fi
  fi

  # Batched form: `stats --all` emits every agent's stats object in ONE
  # invocation so the dashboard/mobile collapse N per-agent box execs into a
  # single one (the box shell rate-limit is shared across all of a user's exec
  # traffic, so N calls every few seconds trip it). Reuses the single-agent path
  # per agent (no duplicated gather), JSON-only since it's a machine endpoint.
  # (DIVE-206)
  if (( all )); then
    [[ -z "$name" ]] || fail "$E_USAGE" "stats --all takes no name"
    local _reg _names _arr="[]" _n _d
    _reg=$(registry_read)
    _names=$(jq -r '.agents | keys[]' <<<"$_reg" 2>/dev/null || true)
    local _hflag="--no-health"; (( want_health )) && _hflag="--health"
    for _n in $_names; do
      # Subshell isolates the forced JSON_MODE; unwrap the single-agent `.data`.
      # Pass the resolved health pref so the per-agent gather honors --all's
      # default (no pane scrape) unless the caller asked for --all --health.
      _d=$(JSON_MODE=1; cmd_stats "$_n" "$_hflag" 2>/dev/null | jq -c '.data' 2>/dev/null) || continue
      [[ -n "$_d" && "$_d" != "null" ]] || continue
      _arr=$(jq -c --argjson d "$_d" '. + [$d]' <<<"$_arr")
    done
    printf '{"ok":true,"data":%s}\n' "$_arr"
    return 0
  fi

  [[ -n "$name" ]] || fail "$E_USAGE" "usage: 5dive agent stats <name> [--json] [--no-health] | stats --all [--health] --json"
  require_agent "$name"

  local reg
  reg=$(registry_read)

  local svc="5dive-agent@${name}.service"
  # One shell-out for all systemd fields we care about.
  local props
  props=$(systemctl show "$svc" \
    --property=ActiveState,SubState,Result,NRestarts,ActiveEnterTimestamp,ExecMainStartTimestamp,ExecMainStatus,ExecMainExitTimestamp \
    --no-page 2>/dev/null || true)
  local active sub result restarts active_ts main_ts exit_status exit_ts
  active=$(awk     -F= '/^ActiveState=/{print $2}'              <<<"$props")
  sub=$(awk        -F= '/^SubState=/{print $2}'                 <<<"$props")
  result=$(awk     -F= '/^Result=/{print $2}'                   <<<"$props")
  restarts=$(awk   -F= '/^NRestarts=/{print $2}'                <<<"$props")
  active_ts=$(awk  -F= '/^ActiveEnterTimestamp=/{print $2}'     <<<"$props")
  main_ts=$(awk    -F= '/^ExecMainStartTimestamp=/{print $2}'   <<<"$props")
  exit_status=$(awk -F= '/^ExecMainStatus=/{print $2}'          <<<"$props")
  exit_ts=$(awk    -F= '/^ExecMainExitTimestamp=/{print $2}'    <<<"$props")

  local type channels created workdir
  type=$(jq     -r --arg n "$name" '.agents[$n].type'                      <<<"$reg")
  channels=$(jq -r --arg n "$name" '.agents[$n].channels // "none"'        <<<"$reg")
  created=$(jq  -r --arg n "$name" '.agents[$n].createdAt // empty'        <<<"$reg")
  workdir=$(jq  -r --arg n "$name" --arg d "$DEFAULT_WORKDIR" '.agents[$n].workdir // $d' <<<"$reg")

  # Best-effort health: the bare systemd state says "active" even when the
  # agent is wedged at a rate-limit menu or a login screen. Scrape the live
  # pane for those banners (mirrors the telegram plugin's detectStallCause) so
  # the dashboard can surface a stall the operator would otherwise only learn
  # via Telegram. Empty/`null` when running clean or when we can't read the
  # pane (e.g. not root). Only meaningful while active.
  local health="null"
  if (( want_health )) && [[ "$active" == "active" ]]; then
    local pane blob
    pane=$(sudo -u "agent-${name}" tmux capture-pane -t "agent-${name}" -p -S -40 2>/dev/null | tail -c 4000 || true)
    blob=$(stall_health_from_pane "$pane")
    if [[ -n "$blob" ]]; then health="$blob"; fi
  fi

  if (( JSON_MODE )); then
    jq -cn \
      --arg name "$name" --arg type "$type" --arg channels "$channels" \
      --arg created "$created" --arg workdir "$workdir" \
      --arg active "$active" --arg sub "$sub" --arg result "$result" \
      --arg restarts "${restarts:-0}" --arg active_ts "$active_ts" \
      --arg main_ts "$main_ts" --arg exit_status "${exit_status:-}" --arg exit_ts "$exit_ts" \
      --argjson health "$health" '{
        ok:true, data:{
          name: $name, type: $type, channels: $channels,
          createdAt: $created, workdir: $workdir,
          active: $active, sub: $sub, result: $result,
          restarts: ($restarts | tonumber? // 0),
          activeEnter: $active_ts,
          execMainStart: $main_ts,
          execMainStatus: ($exit_status | tonumber? // null),
          execMainExit: $exit_ts,
          health: $health
        }
      }'
  else
    echo "name:         $name"
    echo "type:         $type"
    echo "channels:     $channels"
    echo "workdir:      $workdir"
    echo "created:      ${created:-unknown}"
    echo "state:        ${active:-unknown} (${sub:-unknown})"
    echo "result:       ${result:-unknown}"
    echo "restarts:     ${restarts:-0}"
    echo "active since: ${active_ts:-never}"
    echo "last start:   ${main_ts:-never}"
    echo "last exit:    ${exit_ts:-never} (status=${exit_status:-?})"
    if [[ "$health" != "null" ]]; then
      echo "health:       $(jq -r '"\(.cause) — \(.detail)"' <<<"$health")"
    fi
  fi
}
