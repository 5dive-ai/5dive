# --- kimi (DIVE-10325): a Kimi Hosted Agents teammate with no chat ----------
#
# WHAT IT IS. `5dive agent create <name> --type=kimi --api-key=-` makes a seat
# that never opens a chat window. Its whole job loop is this file:
#
#   teammate  `5dive agent send <name> "<ask>"`  ─┐
#   board     the heartbeat's wake for a row     ─┼─► ~/.kha/inbox/<id>.json
#                                                  │
#   worker (`5dive kimi worker <name>`, the seat's pane process)
#     drains the inbox ─► runs each job as ONE Kimi Hosted Agents session
#     through Moonshot's `kha` CLI (inference + sandbox run in Kimi's cloud)
#     ─► returns the answer:
#        a message  -> `5dive agent send <sender>` (the envelope's from=)
#        a row      -> answer appended to the row body, `5dive task done`
#
# WHY AN INBOX AND NOT THE PANE. There is no TUI to type into. The delivery
# layer already routes a seat to a file inbox when its boot declaration says so
# (DIVE-4036, `_agent_delivery_inbox` in cmd_agent_runtime.sh): every typed send
# site — `agent send`, `ask`, `_deliver`, the heartbeat — funnels through it.
# This seat declares AGENT_DELIVERY=kha-inbox and drains the same JSON message
# shape the codex dispatcher drains. The file DISAPPEARING is the receipt, so
# the inbox is drained at once even while a job runs (a sender waits ~15s).
#
# HEALTH. ~/.kha/health.json uses the dispatcher's schema-1 record (active,
# queueDepth, updatedAt, heartbeatMs), so the heartbeat's busy/idle reading and
# the nightly restart deferral read this seat with no new code.
#
# WHAT IS NOT A JOB. A message with no `[5dive-msg from=...]` envelope and no
# row in it has nobody to answer and nothing to close, so it is logged and
# dropped rather than spent on a paid cloud run (heartbeat nudges are this shape).
# TUI control lines (/clear, /compact) never arrive: health.json advertises no
# controls, so the delivery layer skips them (DIVE-5502).

KIMI_DEFAULT_MODEL="${KIMI_DEFAULT_MODEL:-kimi-k3.1-pro}"
# The international endpoint. kha's own default is the mainland one
# (api.moonshot.cn); a key made on platform.moonshot.ai is refused there, so a
# 401 on the default is retried once here and the answer remembered.
KIMI_INTL_BASE_URL="https://api.moonshot.ai"

_kimi_kha() { printf '%s' "${KIMI_KHA_BIN:-${TYPE_BIN[kimi]:-/home/claude/.local/bin/kha}}"; }
_kimi_dir() { printf '%s' "${KIMI_HOME:-$HOME/.kha}"; }
_kimi_log() { printf '[%s] %s\n' "$(date -u +%H:%M:%SZ)" "$*" >&2; }
_kimi_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

cmd_kimi() {
  local sub="${1:-}"; shift || true
  case "$sub" in
    worker) cmd_kimi_worker "$@" ;;
    status) cmd_kimi_status "$@" ;;
    ""|-h|--help|help)
      printf '%s\n' "usage: 5dive kimi worker <name> | status <name>" \
        "  A Kimi Hosted Agents teammate has no chat. Give it work with" \
        "  '5dive agent send <name> \"<ask>\"' or a board row assigned to it;" \
        "  it runs each job in Kimi's cloud and sends the answer back." \
        "  worker  the seat's own job loop (started by the agent's service)" \
        "  status  what the worker is doing now, and its last result" ;;
    *) fail "$E_USAGE" "unknown kimi command: $sub (worker | status)" ;;
  esac
}

cmd_kimi_status() {
  local name="${1:-}"
  [[ -n "$name" ]] || fail "$E_USAGE" "usage: 5dive kimi status <name>"
  local f="/home/agent-${name}/.kha/health.json" raw=""
  raw="$(cat "$f" 2>/dev/null || sudo -n -u "agent-${name}" cat "$f" 2>/dev/null)" \
    || fail "$E_NOT_FOUND" "no Kimi worker record for '$name' (is it a --type=kimi agent that has started?)"
  if (( ${JSON_MODE:-0} )); then
    printf '%s\n' "$raw" | jq -c '{ok:true, data:.}'
  else
    printf '%s\n' "$raw" | jq -r '"agent:      \(.agent // "?")",
      "updated:    \(.updatedAt // "?")",
      "working on: \(if .active then (.active.label // .active.id) else "nothing" end)",
      "waiting:    \(.queueDepth // 0)",
      "last:       \(.last // "none yet")"'
  fi
}

# ---- state ------------------------------------------------------------------

# _kimi_health <agent> <active-json|null> <queue-depth> [last]
_kimi_health() {
  local d tmp; d="$(_kimi_dir)"; tmp="$d/.health.json.$$"
  jq -cn --arg agent "$1" --argjson active "${2:-null}" --argjson q "${3:-0}" \
    --arg at "$(_kimi_now)" --arg last "${4:-${_KIMI_LAST:-}}" \
    '{schema:1, worker:"5dive-kimi", agent:$agent, updatedAt:$at, heartbeatMs:15000,
      active:$active, queueDepth:$q, controls:[]}
     + (if $last == "" then {} else {last:$last} end)' >"$tmp" 2>/dev/null \
    && mv -f "$tmp" "$d/health.json" 2>/dev/null
  return 0
}

# The job runs in a subshell, so its one-line outcome reaches the loop as a file.
_kimi_set_last() { printf '%s' "$1" >"$(_kimi_dir)/last" 2>/dev/null || true; }

_kimi_state_get() { jq -r --arg k "$1" '.[$k] // empty' "$(_kimi_dir)/state.json" 2>/dev/null; }
_kimi_state_set() {
  local f tmp; f="$(_kimi_dir)/state.json"; tmp="$f.$$"
  { [[ -s "$f" ]] && cat "$f" || printf '{}'; } \
    | jq -c --arg k "$1" --arg v "$2" '.[$k] = $v' >"$tmp" 2>/dev/null && mv -f "$tmp" "$f"
  return 0
}

# Move every complete inbox message into the queue. Dot-prefixed files are a
# sender's partial write and are left alone. Prints the queue depth.
_kimi_drain() {
  local d f n=0; d="$(_kimi_dir)"
  for f in "$d"/inbox/*.json; do
    [[ -f "$f" ]] || continue
    mv -f "$f" "$d/queue/" 2>/dev/null || true
  done
  for f in "$d"/queue/*.json; do [[ -f "$f" ]] && n=$((n+1)); done
  printf '%s' "$n"
}

# ---- talking to Kimi --------------------------------------------------------

# The connection: KIMI_API_KEY comes from the unit's environment
# (/etc/5dive/connectors/kimi.env, or the seat's auth profile). KHA_BASE_URL is
# the owner's pin; otherwise the one this worker found working, remembered.
_kimi_env() {
  local remembered; remembered="$(_kimi_state_get base_url)"
  if [[ -z "${KHA_BASE_URL:-}" && -n "$remembered" ]]; then export KHA_BASE_URL="$remembered"; fi
  return 0
}

# _kimi_call <out-var> <kha args...> — runs kha with JSON errors, captures
# stdout into <out-var> and the error text into _KIMI_ERR. rc is kha's.
_kimi_call() {
  local __var="$1"; shift
  local __out __err __rc=0 __ef
  __ef="$(mktemp)"
  __out="$("$(_kimi_kha)" --error-output json "$@" 2>"$__ef")" || __rc=$?
  __err="$(jq -r '.error // empty' "$__ef" 2>/dev/null)"
  [[ -n "$__err" ]] || __err="$(tr '\n' ' ' <"$__ef" | cut -c1-300)"
  rm -f "$__ef"
  _KIMI_ERR="$__err"
  printf -v "$__var" '%s' "$__out"
  return "$__rc"
}

_kimi_is_auth_error() { [[ "${_KIMI_ERR:-}" == *401* || "${_KIMI_ERR,,}" == *authentication* || "${_KIMI_ERR,,}" == *unauthorized* ]]; }

# The system prompt: who this teammate is, then the owner's persona if any.
_kimi_system_prompt() {
  local name="$1" persona="${KIMI_PERSONA_FILE:-$HOME/.kha/persona.md}"
  printf '%s\n' "You are ${name}, a teammate on a small 5dive team of AI agents." \
    "Teammates and the team's task board send you jobs. Each job is one message." \
    "Do the job fully, then reply with the finished answer itself: clear, direct," \
    "no questions back (nobody is waiting to answer them). If something is" \
    "missing, make the most reasonable assumption and say which one you made."
  if [[ -s "$persona" ]]; then printf '\n'; cat "$persona"; fi
}

# Make sure this seat has one Kimi Agent and one Environment, created once and
# reused for every job. Re-made when the model or persona changes.
_kimi_ensure_remote() {
  local name="$1" model sys sha agent_id env_id out
  model="$(sed -n 's/^model=//p' "$(_kimi_dir)/config" 2>/dev/null | tail -1)"
  model="${model:-${KIMI_MODEL:-$KIMI_DEFAULT_MODEL}}"
  sys="$(_kimi_system_prompt "$name")"
  sha="$(printf '%s\n%s' "$model" "$sys" | sha256sum | cut -c1-16)"
  env_id="$(_kimi_state_get environment_id)"
  if [[ -z "$env_id" ]]; then
    _kimi_log "creating this agent's Kimi environment (one time)"
    if ! _kimi_call out environments create --name "5dive-${name}" --metadata source=5dive \
         --wait --transform id -r; then
      if _kimi_is_auth_error && [[ -z "${KHA_BASE_URL:-}" ]]; then
        _kimi_log "Kimi refused the key at its default address; trying the international one"
        export KHA_BASE_URL="$KIMI_INTL_BASE_URL"
        _kimi_call out environments create --name "5dive-${name}" --metadata source=5dive \
          --wait --transform id -r || { unset KHA_BASE_URL; return 1; }
        _kimi_state_set base_url "$KIMI_INTL_BASE_URL"
      else
        return 1
      fi
    fi
    env_id="$out"; [[ "$env_id" == env_* ]] || { _KIMI_ERR="unexpected environment id '${env_id:0:40}'"; return 1; }
    _kimi_state_set environment_id "$env_id"
  fi
  agent_id="$(_kimi_state_get agent_id)"
  if [[ -z "$agent_id" || "$(_kimi_state_get agent_sha)" != "$sha" ]]; then
    _kimi_log "creating this agent's Kimi agent on model ${model}"
    _kimi_call out agents create --name "5dive-${name}" --model "$model" \
      --system-file - --metadata source=5dive --transform id -r <<<"$sys" || return 1
    [[ "$out" == agent_* ]] || { _KIMI_ERR="unexpected agent id '${out:0:40}'"; return 1; }
    [[ -n "$agent_id" ]] && _kimi_call _kimi_discard agents archive "$agent_id" >/dev/null 2>&1 || true
    agent_id="$out"
    _kimi_state_set agent_id "$agent_id"
    _kimi_state_set agent_sha "$sha"
  fi
  _KIMI_AGENT_ID="$agent_id"; _KIMI_ENV_ID="$env_id"
}

# _kimi_events_answer: the last agent message's text, from `sessions events -o json`.
# Tolerates a bare array or a page object ({items|data:[...]}), one per line too.
_kimi_events_answer() {
  jq -rs '
    [ .[] | if type == "array" then .[] elif type == "object" and (has("items") or has("data")) and ((.items // .data) | type) == "array" then (.items // .data)[] else . end ]
    | map(select(.type? == "agent.message"))
    | last
    | if . == null then "" else
        ((.data.content // []) | if type == "string" then . else (map(select(.type? == "text") | .text) | join("\n")) end)
      end' 2>/dev/null
}

# _kimi_run <name> <title> <prompt-file> <answer-file> — one job, one session.
# rc 0 with the answer written; rc 1 with _KIMI_ERR set.
_kimi_run() {
  local name="$1" title="$2" prompt="$3" answer="$4" sid stop events
  _kimi_ensure_remote "$name" || return 1
  _kimi_call sid sessions create --agent "$_KIMI_AGENT_ID" --environment "$_KIMI_ENV_ID" \
    --title "${title:0:120}" --metadata source=5dive --transform id -r || return 1
  [[ "$sid" == sesn_* ]] || { _KIMI_ERR="unexpected session id '${sid:0:40}'"; return 1; }
  _kimi_log "job running in Kimi session ${sid}"
  if ! _kimi_call stop sessions send "$sid" --text-file - --wait \
       --timeout "${KIMI_TURN_TIMEOUT:-60m}" <"$prompt"; then
    local why="$_KIMI_ERR"
    _kimi_call _kimi_discard sessions interrupt "$sid" >/dev/null 2>&1 || true
    _KIMI_ERR="the Kimi run did not finish: ${why:-no reason given}"
    return 1
  fi
  _kimi_call events sessions events "$sid" --all -o json || return 1
  printf '%s' "$events" | _kimi_events_answer >"$answer"
  # Files the agent saved as artifacts come home next to the answer.
  local arts adir ids id n=0
  if _kimi_call arts artifacts list --session "$sid" -o json 2>/dev/null; then
    ids="$(printf '%s' "$arts" | jq -r '(if type=="array" then . else (.items // .data // []) end)[] | .id // empty' 2>/dev/null)"
    if [[ -n "$ids" ]]; then
      adir="${answer%.md}.files"; mkdir -p "$adir"
      while IFS= read -r id; do
        [[ "$id" =~ ^art_[A-Za-z0-9_-]+$ ]] || continue
        _kimi_call _kimi_discard artifacts download "$id" --out "$adir/$id" >/dev/null 2>&1 && n=$((n+1))
      done <<<"$ids"
      (( n )) && printf '\n\n(%s file(s) the agent saved are in %s)\n' "$n" "$adir" >>"$answer"
    fi
  fi
  _kimi_call _kimi_discard sessions archive "$sid" >/dev/null 2>&1 || true
  if [[ ! -s "$answer" ]]; then
    _KIMI_ERR="the Kimi run ended (${stop:-no stop reason}) without a written answer"
    return 1
  fi
  return 0
}

# ---- jobs ---------------------------------------------------------------------

# _kimi_classify <text> — prints "task <IDENT>", "msg <sender>", or "none".
_kimi_classify() {
  local t="$1"
  # A teammate's message first: it may well mention a row ("see DIVE-12") and
  # is still a question for this seat to answer, not a row for it to close.
  local re_msg='^(\[5dive\] [^[]*)?\[5dive-msg from=([a-z][a-z0-9-]{0,31})[[:space:]]'
  if [[ "$t" =~ $re_msg ]]; then
    printf 'msg %s\n' "${BASH_REMATCH[2]}"; return 0
  fi
  local re_show='5dive task show ([A-Z][A-Z0-9]*-[0-9]+)' re_goal='(^|[[:space:]])/goal[[:space:]]+([A-Z][A-Z0-9]*-[0-9]+)'
  if [[ "$t" =~ $re_show ]]; then
    printf 'task %s\n' "${BASH_REMATCH[1]}"; return 0
  fi
  if [[ "$t" =~ $re_goal ]]; then
    printf 'task %s\n' "${BASH_REMATCH[2]}"; return 0
  fi
  printf 'none\n'
}

# The message body without the envelope header and the owner-reply hint.
_kimi_msg_body() {
  local t="$1"
  t="${t#*\[5dive-msg from=}"; t="${t#*\] }"
  t="${t%%$'\n\n'(To answer the owner:*}"
  printf '%s' "$t"
}

# One-line result for the row: the answer's first ~280 characters.
_kimi_result_line() {
  local s; s="$(tr '\n\r\t' '   ' <"$1" | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//')"
  (( ${#s} > 280 )) && s="${s:0:277}..."
  printf 'Kimi Hosted Agents answered: %s (full answer in the row body)' "$s"
}

_kimi_task_job() {
  local name="$1" ident="$2" jobid="$3" d row status title body prompt answer note
  d="$(_kimi_dir)"
  row="$(5dive --json task show "$ident" 2>/dev/null)" || { _kimi_log "${ident}: could not read the row; skipped"; return 0; }
  status="$(jq -r '.data.task.status // empty' <<<"$row")"
  case "$status" in
    done|cancelled|delivered) _kimi_log "${ident}: already ${status}; nothing to do"; return 0 ;;
  esac
  title="$(jq -r '.data.task.title // ""' <<<"$row")"
  body="$(jq -r '.data.task.body // ""' <<<"$row")"
  # A failed run is retried on the next wake, but not forever: the third
  # failure on the same row stops and says so on the row.
  local tries; tries="$(_kimi_state_get "fail_${ident}")"; tries="${tries:-0}"
  if (( tries >= 3 )); then
    _kimi_log "${ident}: failed 3 times already; leaving it for a person (see the row body)"
    return 0
  fi
  prompt="$d/work/${jobid}.prompt"; answer="$d/answers/${ident}.md"
  printf 'Task %s: %s\n\n%s\n\nDo this task now and reply with the finished result.\n' \
    "$ident" "$title" "$body" >"$prompt"
  _kimi_log "${ident}: running '${title:0:80}'"
  if _kimi_run "$name" "$ident $title" "$prompt" "$answer"; then
    note="$d/work/${jobid}.note"
    { printf '\n\n## Answer from Kimi Hosted Agents (%s, %s)\n\n' "$name" "$(_kimi_now)"; cat "$answer"; } >"$note"
    5dive task set-body "$ident" --file="$note" --append >/dev/null 2>&1 \
      || _kimi_log "${ident}: could not append the answer to the row (kept at ${answer})"
    _kimi_result_line "$answer" >"$d/work/${jobid}.result"
    if 5dive task "done" "$ident" --result-file="$d/work/${jobid}.result" >&2; then
      _kimi_set_last "${ident} done $(_kimi_now)"
      _kimi_log "${ident}: done"
    else
      _kimi_set_last "${ident} answered, but closing the row was refused"
      _kimi_log "${ident}: answered; closing the row was refused (answer is in the row body)"
    fi
    _kimi_state_set "fail_${ident}" 0
    rm -f "$note"
  else
    tries=$((tries+1)); _kimi_state_set "fail_${ident}" "$tries"
    _kimi_set_last "${ident} failed: ${_KIMI_ERR:-unknown}"
    _kimi_log "${ident}: failed (${tries}/3): ${_KIMI_ERR:-unknown}"
    note="$d/work/${jobid}.note"
    { printf '\n\n## Kimi run failed (%s, try %s of 3)\n\n%s\n' "$(_kimi_now)" "$tries" "${_KIMI_ERR:-no reason given}"
      _kimi_is_auth_error && printf '\nThe Kimi key is missing or was refused. The owner can add one with: sudo 5dive agent auth set kimi --api-key=-\n'
    } >"$note"
    5dive task set-body "$ident" --file="$note" --append >/dev/null 2>&1 || true
    rm -f "$note"
  fi
  rm -f "$prompt"
}

# Messages to a teammate are capped well under the transport's limits; the
# whole answer stays in ~/.kha/answers.
KIMI_REPLY_MAX="${KIMI_REPLY_MAX:-6000}"

_kimi_msg_job() {
  local name="$1" sender="$2" text="$3" jobid="$4" d prompt answer reply
  d="$(_kimi_dir)"
  prompt="$d/work/${jobid}.prompt"; answer="$d/answers/${jobid}.md"
  _kimi_msg_body "$text" >"$prompt"
  _kimi_log "message from ${sender}: running it"
  reply="$d/work/${jobid}.reply"
  if _kimi_run "$name" "from ${sender}" "$prompt" "$answer"; then
    if (( $(wc -c <"$answer") > KIMI_REPLY_MAX )); then
      { head -c "$KIMI_REPLY_MAX" "$answer"; printf '\n\n[answer cut here; the full text is %s bytes]\n' "$(wc -c <"$answer")"; } >"$reply"
    else
      cp "$answer" "$reply"
    fi
    _kimi_set_last "answered ${sender} $(_kimi_now)"
  else
    printf 'I could not finish that in Kimi: %s\n' "${_KIMI_ERR:-no reason given}" >"$reply"
    _kimi_is_auth_error && printf 'The Kimi key is missing or was refused. The owner can add one with: sudo 5dive agent auth set kimi --api-key=-\n' >>"$reply"
    _kimi_set_last "failed for ${sender}: ${_KIMI_ERR:-unknown}"
  fi
  5dive agent send "$sender" --message-file="$reply" >/dev/null 2>&1 \
    || _kimi_log "could not send the answer back to ${sender} (kept at ${answer})"
  rm -f "$prompt" "$reply"
}

# _kimi_job <name> <queued-file> — one queued message, start to finish.
_kimi_job() {
  local name="$1" f="$2" text kind arg jobid
  jobid="$(basename "$f" .json)"
  text="$(jq -r '.text // empty' "$f" 2>/dev/null)"
  read -r kind arg <<<"$(_kimi_classify "$text")"
  case "$kind" in
    task) _kimi_task_job "$name" "$arg" "$jobid" ;;
    msg)  _kimi_msg_job "$name" "$arg" "$text" "$jobid" ;;
    *)    _kimi_log "dropped a message with no sender and no row (nothing to answer): ${text:0:60}" ;;
  esac
}

# ---- the loop -----------------------------------------------------------------

cmd_kimi_worker() {
  local name="${1:-${AGENT_NAME:-}}"
  [[ -n "$name" ]] || fail "$E_USAGE" "usage: 5dive kimi worker <name>"
  # A long-lived loop, not a command: one failed read must cost one job at
  # most, never the worker (the CLI runs under errexit everywhere else).
  set +e
  local d; d="$(_kimi_dir)"
  mkdir -p "$d/inbox" "$d/queue" "$d/work" "$d/answers"
  chmod 700 "$d" 2>/dev/null || true
  _kimi_env
  _kimi_log "Kimi Hosted Agents worker for '${name}' started. It has no chat: send it work with"
  _kimi_log "  5dive agent send ${name} \"<ask>\"   or assign it a board row."
  local waited=0
  while [[ ! -x "$(_kimi_kha)" ]]; do
    (( waited % 60 == 0 )) && _kimi_log "the kha tool is not installed; run: sudo 5dive agent install kimi"
    _kimi_health "$name" null "$(_kimi_drain)" "waiting for kha to be installed"
    sleep 5; waited=$((waited+5))
  done
  [[ -n "${KIMI_API_KEY:-}" ]] \
    || _kimi_log "no Kimi key in this agent's environment yet; add one with: sudo 5dive agent auth set kimi --api-key=-  then restart the agent"
  local f pid active
  while :; do
    _kimi_drain >/dev/null
    f=""
    for f in "$d"/queue/*.json; do [[ -f "$f" ]] && break; f=""; done
    if [[ -z "$f" ]]; then
      _kimi_health "$name" null 0
      sleep "${KIMI_POLL_SEC:-2}"
      [[ "${KIMI_WORKER_ONCE:-0}" == 1 ]] && return 0
      continue
    fi
    mv -f "$f" "$d/work/" 2>/dev/null || { rm -f "$f"; continue; }
    f="$d/work/$(basename "$f")"
    active="$(jq -c --arg at "$(_kimi_now)" '{id:.id, started:$at, label:((.text // "") | .[0:80])}' "$f" 2>/dev/null || printf 'null')"
    # The job runs beside the loop so the inbox keeps draining (the sender's
    # receipt) and health stays fresh while Kimi works.
    _kimi_job "$name" "$f" &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
      _kimi_health "$name" "$active" "$(_kimi_drain)"
      sleep "${KIMI_POLL_SEC:-2}"
    done
    wait "$pid" 2>/dev/null || true
    [[ -f "$d/last" ]] && _KIMI_LAST="$(cat "$d/last")"
    rm -f "$f"
    _kimi_health "$name" null "$(_kimi_drain)"
  done
}
