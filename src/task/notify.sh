# -------- 5dive task — notify --------
#
# Split out of src/cmd_task.sh (DIVE-3278): gate NOTIFICATION: channel resolution, the escalation chain, Telegram delivery
# of a filed gate, the reply markup, and button retirement.
#
# Concatenated into the single-file bundle by build.sh, and sourced by
# src/cmd_task.sh when the split tree is used (tests source src/cmd_task.sh).
# Function definitions only — never execute this file directly.
# _task_owner_channel — resolve the filing agent's bot token + the per-type
# access.json that holds the paired human's DM/group targets. Sets globals
# TASK_CH_TOKEN / TASK_CH_ACCESS / TASK_CH_TYPE and returns 0 on success, 1 if
# anything is missing (so callers `_task_owner_channel || return 0` to stay
# best-effort — a missing channel must never fail a committed DB write). Works
# whether run directly as agent-<name> (common — task verbs need no sudo) or via
# sudo (resolved like task_actor; token from the group-claude-readable connector
# file or an inherited env var). Shared by task_need_notify + _task_close_notify.
TASK_CH_TOKEN="" TASK_CH_ACCESS="" TASK_CH_TYPE=""
# DIVE-1927: set by task_need_notify when the alert was escalated off an unpaired
# filer, so the message can name whose ask the recipient is looking at.
TASK_NOTIFY_ESCALATED_FROM=""
# DIVE-1927: why the alert could not be delivered, so the caller's hard failure
# states what we actually know rather than the worst-sounding of the two causes.
TASK_NOTIFY_FAIL_REASON=""
# DIVE-1968: the privileged re-send's stderr, kept so the parent can name WHY it
# failed instead of only THAT it did. Empty when it succeeded or was never run.
TASK_GATE_ESCALATE_ERR=""
# DIVE-9491: set by _task_agent_channel when <name>'s token file is there but this
# uid may not read it (another seat's, once the group read is gone). "Blind", not
# "unpaired": a caller that cares hands the send to root instead of going quiet.
TASK_CH_BLIND=0
# The present-but-forbidden test (canonical in lib/validation.sh). Defined here
# too, guarded, for the harnesses that source this module without that lib.
declare -F _tg_token_unreadable >/dev/null 2>&1 || _tg_token_unreadable() { [[ -e "$1" && ! -r "$1" ]]; }
# DIVE-891: the by-NAME half of the resolution, split out so the heartbeat's
# gate-TTL sweep (which runs as root from cron — no sudo chain, no agent-* USER)
# can resolve a FILING AGENT's channel per gate row instead of from the caller.
_task_agent_channel() {
  # DIVE-2073: TASK_CH_AGENT is set HERE, not only in _task_chain_channel. This
  # is the one resolver every send path funnels through (own channel, by-name
  # privileged, chain walk), so it is the only place that can name WHOSE bot
  # carried a message on all of them. Without it the delivery row could say a
  # message_id but never which bot's id space it lives in — and since each bot
  # holds its OWN conversation with the same human, ids from different bots are
  # not comparable. That is exactly why DIVE-1927's residual 2 could not be
  # discharged from the log alone.
  TASK_CH_TOKEN="" TASK_CH_ACCESS="" TASK_CH_TYPE="" TASK_CH_AGENT="" TASK_CH_BLIND=0
  local name="$1"
  [[ -n "$name" ]] || return 1
  local token="" token_file="${CONNECTORS_DIR}/telegram-${name}.env"
  # DIVE-9491: present but unreadable is <name>'s bot, not ours — the same rule
  # as _task_gate_bot_token (DIVE-9345). Falling through to the caller's own env
  # token below would pair OUR bot with <name>'s chat. Say "blind" and stop.
  if _tg_token_unreadable "$token_file"; then TASK_CH_BLIND=1; return 1; fi
  [[ -r "$token_file" ]] && token=$(sed -n 's/^TELEGRAM_BOT_TOKEN=//p' "$token_file" | head -1)
  [[ -z "$token" ]] && token="${TELEGRAM_BOT_TOKEN:-}"
  [[ -n "$token" ]] || return 1
  local t d
  for t in claude codex grok antigravity; do
    d=$(_tg_access_state_dir "agent-${name}" "$t") || continue
    if [[ -r "${d}/access.json" ]]; then
      TASK_CH_TOKEN="$token" TASK_CH_ACCESS="${d}/access.json" TASK_CH_TYPE="$t" TASK_CH_AGENT="$name"
      return 0
    fi
  done
  return 1
}

# DIVE-2538 item 8. The return value is passed straight to `_task_agent_channel`, so
# it selects WHICH AGENT'S TELEGRAM BOT receives a task notification: the axis is
# MISROUTE — wrong recipient at the time, not a wrong name in a log after the fact.
#
# Both pre-fix arms were forgeable and BOTH had to go. The primary arm was
# `auto_sender_from_sudo` ($SUDO_USER + an `agent-*` prefix test, validation.sh) and
# the `${USER:-$(id -un)}` fallback was the ELSE branch — reached only when SUDO_USER
# is absent or non-agent, i.e. the UNCOMMON case. Two reviews in a row graded the
# fallback and judged the FUNCTION on it. Recorded because it is the trap here:
# patching only the fallback leaves the deciding branch untouched AND makes a
# completeness grep for `${USER:-$(id -un)}` come back clean, so the check certifies
# the miss. The completeness key for this site is "no forgeable input reaches
# _task_agent_channel", which is read off the branches — not off the token.
#
# `actor_routing_agent` rather than the strict `_gate_authenticated_actor`: this is a
# routing site, empty means "reaches nobody", and the strict resolver goes empty on
# `sudo -u claude` — the relay shape this repo's own smoke tests mandate. See its
# comment in lib/actor.sh for why its SUDO_UID branch is corroborated and why an
# agent can never reach it.
_task_owner_channel() {
  _task_agent_channel "$(actor_routing_agent)"
}

# DIVE-1927: is <name> PAIRED AT ALL — independent of whether THIS uid may read
# its access.json? Every agent's channel dir is 0700 and its access.json 0600, so
# a sibling agent can NEVER read a peer's pairing state; the parent .../channels
# dir is 0755 root:root, so a bare -d probe still answers. Pairing = a resolvable
# bot token AND an existing per-type channel dir. A seat reads only its OWN token
# file (u:agent-<x>:r; the group read is gone, DIVE-9491), so for any other seat
# the token is "blind" below, never "absent". This is the only honest way to tell "nobody is reachable" (the gate
# must then fail LOUDLY) apart from "reachable, but I lack the privilege to read
# the target" (re-run the send as root). Getting that distinction wrong is exactly
# how DIVE-1243's lead fallback degraded into a silent no-op: it probed
# readability, read Permission-denied as "unpaired", and returned OK.
# Three-valued ON PURPOSE: 0 = paired, 1 = PROVABLY not paired, 2 = undetermined
# (we are blind, because something we needed to look at exists but is forbidden,
# or sits behind a directory we may not search). Only a PROVABLE 1 may be treated
# as "this ask can reach nobody" — an undetermined 2 must be handled like paired,
# i.e. escalated to a privileged sender who can actually see.
#
# The three-valued return is the whole point. A boolean here would reintroduce the
# absent-vs-forbidden conflation ONE LAYER OVER: the connector env is currently
# no longer group-readable (DIVE-5690 moved it to claude-keys, DIVE-9491 drops even
# that group), so a plain `-r` on another seat's file is FALSE — and a boolean would
# read that unreadable token as "unpaired". Before this fix that
# would have cost a delayed gate. WITH the fail-closed `task need` it would REFUSE
# a gate on a chain that is perfectly fine. Absence and denial must never share an
# answer in a probe whose false-negative refuses work. (Found by main reviewing
# PR #160 — the second instance of the exact mechanism the fix exists to remove,
# inside the fix. Third instance the same night: DIVE-1929, where
# os.path.exists() answers False under a mode-700 home.)
_task_agent_paired() {
  local name="${1:-}"; [[ -n "$name" ]] || return 1
  local blind=0 token="" token_file="${CONNECTORS_DIR}/telegram-${name}.env"
  if _tg_token_unreadable "$token_file"; then
    blind=1                                   # exists, forbidden -> not evidence
  elif [[ -r "$token_file" ]]; then
    # Readable and genuinely tokenless is the one case that PROVES unpaired.
    token=$(sed -n 's/^TELEGRAM_BOT_TOKEN=//p' "$token_file" | head -1)
    [[ -n "$token" ]] || return 1
  elif [[ ! -d "$CONNECTORS_DIR" || ! -x "$CONNECTORS_DIR" ]]; then
    blind=1                                   # can't even search the dir -> ditto
  else
    return 1                                  # dir searchable, file really absent
  fi

  local t d
  for t in claude codex grok antigravity; do
    d=$(_tg_access_state_dir "agent-${name}" "$t") || continue
    [[ -d "$d" ]] || continue
    (( blind )) && return 2
    return 0
  done
  # No channel dir found. Same question again: absence, or blindness? A home we
  # may not traverse cannot tell us anything about what is inside it.
  local home="/home/agent-${name}"
  [[ -d "$home" && -x "$home" ]] || return 2
  (( blind )) && return 2
  return 1
}

# DIVE-1968: WHY is this filer's chain empty? Three unrelated causes produced one
# indistinguishable message, and that is why 28 real rows sat unreadable underneath
# ~840 fixture ones. Naming the shape in the detail is what makes the acceptance
# criterion ("zero error rows on production-store idents") checkable at all: a row
# that cannot say what happened cannot be triaged, only counted.
#   absent-from-org  the filer has NO agents_org row at all. It can file gates while
#                    being outside the structure the rail walks, and nothing
#                    reconciles the two. Largest real shape measured: 13 of 28.
#   top-of-org       the filer IS in the chart and has no manager. Real, and 1 of 28.
#   no-chain         in the chart, has a manager, chain still came back empty — the
#                    shape neither the ticket nor the diagnosis named. 13 of 28, and
#                    it is the reason this labelling landed BEFORE any rail fix.
_task_filer_chain_shape() {
  local filer="${1:-}" n rt
  [[ -n "$filer" ]] || { printf 'no-filer'; return 0; }
  n=$(db "SELECT COUNT(*) FROM agents_org WHERE name=$(sqlq "$filer");" 2>/dev/null) || n=""
  [[ -n "$n" ]] || { printf 'org-unreadable'; return 0; }   # a failed read is NOT an empty org
  [[ "$n" == "0" ]] && { printf 'absent-from-org'; return 0; }
  rt=$(db "SELECT COALESCE(reports_to,'') FROM agents_org WHERE name=$(sqlq "$filer") LIMIT 1;" 2>/dev/null) || rt=""
  [[ -z "$rt" ]] && { printf 'top-of-org'; return 0; }
  printf 'no-chain'
}

# DIVE-1927: emit the escalation chain for <filer> — every candidate recipient
# ABOVE it, nearest manager first, ending with the coordinator. Cycle-guarded and
# depth-capped so a reports_to loop can never spin. The filer itself is never
# emitted. This is the multi-hop generalisation of _gate_route_reviewer (which
# stops at ONE hop + coordinator): if dev3 -> main -> olivia and main is unpaired,
# the ask still has to reach olivia rather than dying at the first miss.
_task_escalation_chain() {
  local filer="${1:-}" seen=$'\n' hops=0 nxt cur
  cur="$filer"
  [[ -n "$filer" ]] || return 0
  while (( hops < 8 )); do
    nxt=$(db "SELECT COALESCE(reports_to,'') FROM agents_org WHERE name=$(sqlq "$cur") LIMIT 1;" 2>/dev/null) || nxt=""
    [[ -n "$nxt" && "$nxt" != "$filer" ]] || break
    [[ "$seen" == *$'\n'"$nxt"$'\n'* ]] && break
    seen+="${nxt}"$'\n'
    printf '%s\n' "$nxt"
    cur="$nxt"; hops=$((hops+1))
  done
  local coord; coord=$(_task_resolve_coordinator)
  [[ -n "$coord" && "$coord" != "$filer" && "$seen" != *$'\n'"$coord"$'\n'* ]] && printf '%s\n' "$coord"
  return 0
}

# DIVE-1927 (review round 2): does this DEPLOYMENT deliver gates by channel at
# all? A box with no channel anywhere — solo OSS, fresh install, CI, any headless
# environment — answers gates on the dashboard "Needs you" card or with
# `5dive task answer`, and there an unnotified gate is the NORMAL mode rather
# than a failure. This is the discriminator for the hard refusal: only where
# notification IS the delivery mechanism does "reached nobody" mean a human will
# never see the ask.
# Deliberately fails PERMISSIVE: an unreadable/absent connector dir answers
# "no channels", i.e. never refuse. That is the same absent-vs-forbidden
# ambiguity as everywhere else on this page, pointed at the safe side on purpose
# — a probe whose false negative REFUSES work must never guess in that direction.
_task_deployment_has_channels() {
  local f
  for f in "${CONNECTORS_DIR}"/telegram-*.env; do
    [[ -e "$f" ]] && return 0
  done
  return 1
}

# DIVE-1927: resolve the nearest channel up the chain that THIS uid can actually
# read. Sets TASK_CH_* (the send target) and TASK_CH_AGENT (whose it is); returns
# 1 if none is readable from here. It must NEVER be called in a command
# substitution — that runs it in a subshell and the TASK_CH_* it resolved die
# with it, leaving the caller to "successfully" send with an empty token to an
# empty access file. Hence the name comes back in a GLOBAL, not on stdout.
TASK_CH_AGENT=""
_task_chain_channel() {
  local filer="$1" c
  local -a chain=()
  TASK_CH_AGENT=""
  mapfile -t chain < <(_task_escalation_chain "$filer")
  for c in "${chain[@]}"; do
    [[ -n "$c" ]] || continue
    if _task_agent_channel "$c"; then TASK_CH_AGENT="$c"; return 0; fi
  done
  return 1
}

# DIVE-1927: is anyone up the chain PAIRED (i.e. deliverable by a privileged
# run, even though this uid can't read their access.json)? Echoes the first such
# agent. Empty + rc 1 means the ask is genuinely undeliverable to any human.
_task_chain_paired() {
  local filer="$1" c rc
  # DIVE-4811: mapfile FIRST, exactly as _task_chain_channel above already does.
  # The `return 0` on the first paired agent used to close the read end of
  # `< <(_task_escalation_chain …)` while that function was still printing the
  # rest of the chain (src/task/notify.sh:175), so the writer took SIGPIPE and
  # printed `printf: write error: Broken pipe`. It fired four times per CI run,
  # on every shard, on main — harmless to this function's own result and NOT
  # harmless to any harness that grades stderr emptiness.
  local -a chain=()
  mapfile -t chain < <(_task_escalation_chain "$filer")
  for c in "${chain[@]}"; do
    [[ -n "$c" ]] || continue
    _task_agent_paired "$c"; rc=$?
    # 0 paired, 2 undetermined — both mean "a privileged sender may well reach
    # this agent", and only an all-1 chain licenses refusing the gate.
    [[ "$rc" == "0" || "$rc" == "2" ]] && { printf '%s' "$c"; return 0; }
  done
  return 1
}

# DIVE-11117: THE GATE OWNER'S OWN BOTS, when nobody up the filer's chain is
# paired. `task need` already tells the filer which person an unrouted gate sits
# on (_human_gate_recipient: the stamped gate owner first), and `human recipient`
# lists the bots that reach that person (_human_gate_sender_candidates). The
# file-time path walked only the filer's org chain, so a seat outside the chart
# (shape absent-from-org) logged "gate filed unnotified" while both of those
# named a person and four working bots. This asks the same two resolvers.
#
# Sets TASK_CH_* on a READABLE bot whose access.json lists the person's chat
# (the narrowing rule _task_send_gate_owner applies at the send, checked here so
# a bot that would refuse is never chosen) and returns 0. Returns 2 when a
# candidate is paired but unreadable from this uid (TASK_GATE_OWNER_FB_BLIND
# names it; the caller hands the send to root), 1 when nothing resolves.
# Never in a command substitution (it sets globals). Registry boxes only: with
# no `humans` rows there is no person to resolve, and the legacy path is
# unchanged. Not taken when someone up the chain is paired: that is the
# privileged re-send's case, and its order is not changed here.
TASK_GATE_OWNER_FB_HUMAN="" TASK_GATE_OWNER_FB_BLIND=""
_task_gate_owner_route() { # <numid> <filer>
  local numid="${1:-}" filer="${2:-}" hid chat c rc blind=""
  TASK_GATE_OWNER_FB_HUMAN="" TASK_GATE_OWNER_FB_BLIND=""
  [[ "$numid" =~ ^[0-9]+$ ]] || return 1
  declare -F _human_gate_recipient >/dev/null 2>&1 || return 1
  declare -F _human_gate_sender_candidates >/dev/null 2>&1 || return 1
  declare -F _human_registry_active >/dev/null 2>&1 || return 1
  _human_registry_active 2>/dev/null || return 1
  [[ -z "$(_task_chain_paired "$filer" 2>/dev/null)" ]] || return 1
  _human_gate_recipient "$numid" >/dev/null 2>&1 || true
  hid="${HUMAN_RECIPIENT_ID:-}"
  [[ -n "$hid" ]] || return 1
  TASK_GATE_OWNER_FB_HUMAN="$hid"
  chat=$(_human_transport_id "$hid" telegram 2>/dev/null) || chat=""
  [[ -n "$chat" ]] || return 1
  local -a cands=()
  mapfile -t cands < <(_human_gate_sender_candidates "$hid" "")
  for c in "${cands[@]}"; do
    [[ -n "$c" ]] || continue
    if _task_agent_channel "$c"; then
      jq -e --arg c "$chat" '(.allowFrom // []) | index($c) != null' "$TASK_CH_ACCESS" >/dev/null 2>&1 && return 0
      continue
    fi
    rc=0; _task_agent_paired "$c" || rc=$?
    [[ -z "$blind" && "$rc" == "2" ]] && blind="$c"
  done
  TASK_CH_TOKEN="" TASK_CH_ACCESS="" TASK_CH_TYPE="" TASK_CH_AGENT="" TASK_CH_BLIND=0
  [[ -n "$blind" ]] && { TASK_GATE_OWNER_FB_BLIND="$blind"; return 2; }
  return 1
}

# DIVE-11117: would this gate reach anyone? A read-only preview for `task need`,
# whose ping is usually held by the undo window and sent from a detached child
# whose warning the filer never sees. Same resolvers, same order as the
# deliverer: the filer's own channel (or its bot, present but unreadable, which
# root can send through), the chain, the gate owner's bots. Returns 0 when one of
# them may carry it, 1 when none can. Sets TASK_CH_* as a side effect, so call
# it bare, never in $( ).
_task_gate_reach_preview() { # <numid> <filer>
  local numid="${1:-}" filer="${2:-}" rc=0
  _task_gate_preview_channel "$filer" 2>/dev/null && return 0
  if [[ -n "$filer" ]] && _tg_token_unreadable "${CONNECTORS_DIR}/telegram-${filer}.env"; then
    _task_agent_paired "$filer" || rc=$?
    [[ "$rc" == "2" ]] && return 0
  fi
  _task_chain_channel "$filer" 2>/dev/null && return 0
  [[ -n "$(_task_chain_paired "$filer" 2>/dev/null)" ]] && return 0
  rc=0; _task_gate_owner_route "$numid" "$filer" || rc=$?
  [[ "$rc" == "0" || "$rc" == "2" ]] && return 0
  return 1
}

# DIVE-1927: re-run this gate's alert as root, which can read every agent's
# access.json. Agents carry NOPASSWD sudo for the 5dive binary, so this is the
# one privilege step that turns a reachable-but-unreadable manager channel into a
# real delivery. The raw human nonce goes over STDIN (the DIVE-880 `-` sentinel),
# never argv, so it can't leak through ps/audit. Returns the child's status:
# 0 delivered, non-zero not delivered (the caller then fails loudly).
_task_gate_escalate_via_sudo() { # <ident> [nonce] [not-via agent, DIVE-6760]
  local ident="$1" nonce="${2:-}" not_via="${3:-}"
  command -v sudo >/dev/null 2>&1 || return 1
  # MUST be the installed path: agents' sudoers grants NOPASSWD for exactly
  # `/usr/local/bin/5dive` (and `/usr/local/bin/5dive *`). A `command -v` result
  # pointing at a worktree/dev build would be REFUSED by sudo, so the escalation
  # would fail for a reason that has nothing to do with the channel.
  local cli=/usr/local/bin/5dive
  [[ -x "$cli" ]] || cli=$(command -v 5dive 2>/dev/null) || return 1
  [[ -n "$cli" ]] || return 1
  # DIVE-1968: KEEP THE CHILD'S REASON. This used to be `>/dev/null 2>&1`, so the
  # parent could only ever report "privileged re-send FAILED" with no cause, and a
  # whole diagnosis round went into deciding whether sudo had refused the
  # invocation or gate-escalate had returned non-zero for its own reason — a
  # distinction the child prints and we were throwing away. Stdout stays discarded
  # (it is the ok/JSON envelope); stderr is captured into a global the caller names
  # in its warn and its audit row. Truncated because it rides a log line.
  TASK_GATE_ESCALATE_ERR=""
  local _err _rc=0
  _err=$(printf '%s' "$nonce" | sudo -n "$cli" task gate-escalate "$ident" --nonce=- ${not_via:+"--not-via=${not_via}"} 2>&1 >/dev/null) || _rc=$?
  TASK_GATE_ESCALATE_ERR="${_err//$'\n'/ }"
  TASK_GATE_ESCALATE_ERR="${TASK_GATE_ESCALATE_ERR:0:300}"
  return $_rc
}

# DIVE-1927: `5dive task gate-escalate <ident> [--nonce=-]` — internal, root-only.
# Re-send an ALREADY-FILED, still-pending gate's alert from a privileged context
# so the escalation chain can be read. It mints nothing and decides nothing: the
# recipient, text, options and tier all come from the stored row, so the only
# thing this verb can do is deliver an ask that is already on the board to the
# human it was always meant for. Refuses anything that is not a live gate.
# Undocumented in `task --help` (not an operator verb) but usable by hand for
# recovery. Exit 0 = delivered, non-zero = not delivered.
cmd_task_gate_escalate() {
  tasks_db_init
  local ident_arg="" nonce="" not_via=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --nonce=-) IFS= read -r nonce || true ;;
      --nonce=*) fail "$E_USAGE" "--nonce accepts only '-' (read from stdin)" ;;
      # DIVE-6760: the bot that already failed to reach anyone; send from the
      # gate notifier's instead. A name, never a path or a flag.
      --not-via=*) not_via="${1#--not-via=}"
                   [[ "$not_via" =~ ^[a-z0-9][a-z0-9_-]{0,63}$ ]] || fail "$E_USAGE" "--not-via takes an agent name" ;;
      -*)        fail "$E_USAGE" "unknown flag: $1" ;;
      *)         [[ -z "$ident_arg" ]] && ident_arg="$1" || fail "$E_USAGE" "extra arg: $1" ;;
    esac
    shift
  done
  [[ -n "$ident_arg" ]] || fail "$E_USAGE" "usage: 5dive task gate-escalate <ident>"
  # DIVE-1968: through the `_gate_is_root` seam (already the convention in this file,
  # see the DIVE-1401 withdraw path) rather than reading $EUID inline. $EUID is
  # READONLY in bash, so an inline test makes this verb unreachable from a unit
  # harness — and an unreachable verb is how the hardcoded audit code below survived
  # since DIVE-1927. Same lesson as the rest of this ticket: a check nobody can
  # exercise is a check nobody can trust.
  _gate_is_root || fail "$E_PERMISSION" "task gate-escalate must run as root (it reads other agents' channel state)"

  resolve_task_id "$ident_arg"; local id="$RESOLVED_TASK_ID" ident="$RESOLVED_TASK_IDENT"
  # DIVE-1945: the filer is the gate's FILER-OF-RECORD (gate_filed_by, stamped by
  # cmd_task_need from the acting agent), NOT the task's created_by. They differ
  # whenever one agent files a gate on another agent's task — and then this walked
  # the CREATOR's branch of the org chart and the alert read "filed by <creator>
  # (no channel of its own)", wrong attribution about an agent that may well have
  # one. Same bug DIVE-1927 fixed on the `task need` path via TASK_GATE_FILER,
  # surviving here because this process cannot see that env var: it is a separate
  # privileged run driven by the re-nag, so the filer has to come off the ROW.
  # created_by remains the fallback for gates filed before the column existed.
  local grow
  grow=$(db "SELECT COALESCE(need_type,'')||x'1f'||COALESCE(ask,'')||x'1f'||COALESCE(need_options,'')||x'1f'||
                    COALESCE(recommend,'')||x'1f'||COALESCE(secret_key,'')||x'1f'||COALESCE(connector,'')||x'1f'||
                    COALESCE(NULLIF(gate_filed_by,''),NULLIF(created_by,''),assignee,'')
             FROM tasks
             WHERE id=${id} AND need_type IS NOT NULL AND need_answered_at IS NULL
               AND status NOT IN ('done','cancelled');")
  [[ -n "$grow" ]] || fail "$E_CONFLICT" "$ident is not a pending gate — nothing to escalate"
  local nt ask opts rec skey conn filer
  IFS=$'\x1f' read -r nt ask opts rec skey conn filer <<<"$grow"

  # TASK_GATE_ESCALATING stops the recursion: this IS the privileged run, so a
  # miss here must fall through to the loud failure, never re-sudo itself.
  local rc=0
  TASK_SEND_DELIVERED=0
  TASK_GATE_ESCALATING=1 TASK_GATE_FILER="$filer" TASK_GATE_NOT_VIA="$not_via" \
    task_need_notify "$ident" "$nt" "$ask" "$opts" "$rec" "$skey" "$conn" "$nonce" "" || rc=$?
  # A resolved channel is NOT a delivery. task_need_notify is best-effort about
  # the actual Bot API call, so this verb — whose entire contract is "the ask
  # reached a human" — asserts the CONFIRMED receipt, not the attempt. Reporting
  # ok on an unconfirmed send would rebuild the exact bug this fixes one layer up.
  [[ "$rc" == "0" && "${TASK_SEND_DELIVERED:-0}" != "1" ]] && rc=2
  if [[ "$rc" == "0" ]]; then
    # DIVE-2054: task-store re-send outcome — fenced.
    _task_store_audit_log "task gate-escalate" "ok" 0 -- "task=$ident" "type=$nt" "filer=${filer:-unknown}" || true
    ok "$ident gate alert re-sent from a privileged context (filer ${filer:-unknown} is unpaired)" \
       '{ident:$id, escalated:true, filer:$f}' --arg id "$ident" --arg f "$filer"
    return 0
  fi
  # DIVE-1968: the code was a hardcoded `1`, so the ONE durable record of this verb
  # could not distinguish rc=2 (a channel resolved, the Bot API send was simply not
  # confirmed) from a genuine no-recipient failure — and the message below asserts
  # the second reading whichever happened. Record the real rc, and say which of the
  # two it was, because "zero error rows after ship" is only checkable if the rows
  # can say what happened.
  # DIVE-2054: same reasoning as the "ok" branch above — fenced.
  _task_store_audit_log "task gate-escalate" "error" "$rc" -- "task=$ident" "type=$nt" "filer=${filer:-unknown}" "rc=$rc" || true
  if [[ "$rc" == "2" ]]; then
    fail "$E_AUTH_REQUIRED" "$ident: a channel resolved above ${filer:-the filer} but the send was not confirmed — delivery UNVERIFIED, not refused"
  fi
  fail "$E_AUTH_REQUIRED" "$ident could not be delivered — no paired channel for ${filer:-the filer} or anyone above it"
}

# DIVE-1305: verify a chat_id is the paired human's OWN verified DM — i.e. it is
# listed in the bot's access.json `allowFrom` (the users who /started the bot and
# were approved). This is the trust anchor for the "go with recs from your own
# channel" clear: the plugin only ever passes a chat_id it already matched against
# access.json, and we RE-verify here so the CLI never trusts the flag blindly.
# DMs only (allowFrom) — groups (.groups, negative ids) are multi-member and a
# weaker identity, so a group message is NOT accepted as one human's proof. The
# caller's own bot channel is resolved via _task_owner_channel (SUDO_UID -> agent
# -> that agent's access.json), so an agent can only ever assert ITS OWN paired
# human, never another bot's. Returns 0 when the chat verifies. Scope guard: this
# proof clears only tier<2 gates (enforced at the call site, cmd_task_answer).
#
# DIVE-7765: sets TASK_CP_REASON to WHY it refused, so a caller never reports a
# format error or a missing channel as an allowFrom miss (box bug 729: a
# `telegram:<id>` value read "not in access.json allowFrom" and the agent went
# hunting for other flags). The allowFrom sentence is now said for an allowFrom
# miss only.
TASK_CP_REASON=""
_gate_channel_proof_ok() {
  local chat="$1"
  TASK_CP_REASON=""
  [[ -n "$chat" ]] || { TASK_CP_REASON="no chat id was given"; return 1; }
  # Numeric chat id only (a DM id is a positive integer) — rejects junk / any
  # attempt to smuggle a jq filter or a negative group id through the flag.
  [[ "$chat" =~ ^[0-9]+$ ]] || { TASK_CP_REASON="$(_gate_channel_proof_format_reason "$chat")"; return 1; }
  _task_owner_channel || { TASK_CP_REASON="this seat has no paired Telegram channel to check chat ${chat} against"; return 1; }
  [[ -n "$TASK_CH_ACCESS" && -r "$TASK_CH_ACCESS" ]] \
    || { TASK_CP_REASON="this bot's access.json is not readable, so chat ${chat} cannot be checked"; return 1; }
  jq -e --arg c "$chat" '(.allowFrom // []) | index($c) != null' "$TASK_CH_ACCESS" >/dev/null 2>&1 \
    || { TASK_CP_REASON="chat ${chat} is not this bot's paired-human DM (not in access.json allowFrom)"; return 1; }
}

# DIVE-7765: the ONE parser every --channel-proof flag goes through (answer,
# _task_channel, inbox --send, clear-recs). Our own surfaces print a chat as
# `telegram:<id>`, so that prefix is stripped here, once. Nothing else is
# loosened: what is left must still be a bare positive number, so a negative
# group id or junk is refused, now with its OWN reason instead of the allowFrom
# one. Empty stays empty (each caller already says "required"). Sets
# TASK_CP_CHAT; fails the command on a format error. Never call it in $(…):
# the fail would only leave the subshell.
TASK_CP_CHAT=""
_gate_channel_proof_format_reason() {
  printf -- "--channel-proof takes the chat id as a number (e.g. 1234567890), got '%s'" "${1:0:64}"
}
_gate_channel_proof_parse() { # <raw flag value>
  local raw="$1" v="${1#telegram:}"
  if [[ -n "$v" && ! "$v" =~ ^[0-9]+$ ]]; then
    fail "$E_USAGE" "$(_gate_channel_proof_format_reason "$raw")"
  fi
  TASK_CP_CHAT="$v"
}

# DIVE-2412: the Bot API seam for a channel citation, isolated in ONE function so
# a unit harness can drive every branch of the verifier below with no network and
# no bot token. Every attestation call goes through here.
_gate_channel_api() { # <token> <method> [curl -d args...]
  local token="$1" method="$2"; shift 2
  curl -sS --max-time 15 "https://api.telegram.org/bot${token}/${method}" "$@" 2>/dev/null
}

# DIVE-2412 (DIVE-2382 fix #4): CITED-MESSAGE channel proof — the evidence form a
# TIER-2 gate accepts, so a decision the human already made in prose clears
# WITHOUT re-entering it as a button tap (the rubber-stamp lodar refused
# 2026-07-29 01:06).
#
# WHY THE DIVE-1305 FORM IS NOT ENOUGH HERE, said plainly because the ticket's
# premise reads the other way: _gate_channel_proof_ok proves the cited CHAT is the
# paired human's own verified DM. It does NOT prove the human said anything. The
# chat id is a number the calling agent's own session already knows, so on its own
# it is exactly the agent-relayed assertion this must refuse ("he told me").
# At tier<2 that weaker bar is lodar's deliberate scope; at tier 2 it is not
# evidence, so tier 2 requires a CITATION on top: the message_id of the human's
# OWN message, attested by TELEGRAM rather than by us.
#
# THE ATTESTATION IS REMOTE, which is the entire reason the caller cannot forge
# it. The plugin and the agent share a unix user, so NO local artifact separates
# them — same uid, same cgroup, same files (community/wiki/
# the-dashboard-t2-clear-and-the-t2-forge-are-one-path.md). What an agent cannot do
# is make Telegram's servers claim a message exists that does not: forwardMessage
# on the cited id returns the message's forward_origin (who really sent it) and its
# original date. The forwarded echo is deleted immediately — this is a probe, not a
# post.
#
# FOUR CONDITIONS, all required, each with its own refusal reason:
#   1. the chat is the paired human's verified DM (the DIVE-1305 anchor),
#   2. Telegram confirms the cited message EXISTS in that chat,
#   3. its forward origin is a USER whose id is that chat's human — a bot's own
#      message and a third party both refuse (in a DM the human's user id IS the
#      chat id), and a privacy-HIDDEN origin refuses because it attests nobody,
#   4. it is FRESH (<= 3600s, a HARDCODED ceiling — see below) and it NAMES BOTH
#      this task's ident and this answer, so neither a stale "yes" nor a live one
#      about another gate can be replayed onto this one.
# Anything unresolvable — no token, no response, malformed JSON — REFUSES. The
# ticket's rule is explicit and is the whole boundary: if a verified-session
# message cannot be told apart from an agent's report of one, refuse.
#
# THE FRESHNESS BOUND IS NOT THE CALLER'S TO SET, and the shared-value replay is
# closed by BINDING, not by the window. Iteration 1 shipped both the other way
# round and olivia's reject measured the consequence: the window was read from
# GATE_CHANNEL_SESSION_MAX_AGE in the environment of the agent that runs
# `task answer`, and the residual note named that window as what bounded a replay
# of a non-unique value — a mitigation set by the party it defends against. Now
# the ident is REQUIRED (a value is unique to no gate; an ident is unique to one)
# and the env knob can only TIGHTEN a hardcoded 3600s ceiling. What remains is
# genuinely residual: a human message naming this ident and this value, inside the
# hour, cited for this gate, is the human answering this gate.
#
# Sets TASK_CS_REASON (why refused), TASK_CS_ORIGIN, TASK_CS_AGE, and
# TASK_CS_OWN_BOT=1 when Telegram says THIS bot sent the cited message (what a
# button tap points at; the caller's refusal then names the tap form). Returns 0 only
# when all four conditions hold.
_gate_channel_session_ok() { # <chat_id> <message_id> <answer_value> <ident>
  local chat="$1" msg="$2" bind="$3" ident="$4"
  TASK_CS_REASON="" TASK_CS_ORIGIN="" TASK_CS_AGE="" TASK_CS_OWN_BOT=0
  # (1) same trust anchor as DIVE-1305 — and it resolves TASK_CH_TOKEN for us.
  if ! _gate_channel_proof_ok "$chat"; then
    TASK_CS_REASON="${TASK_CP_REASON:-chat $chat did not verify as the paired-human DM}"
    return 1
  fi
  if [[ ! "$msg" =~ ^[0-9]+$ ]]; then
    TASK_CS_REASON="--channel-msg is not a numeric Telegram message id"
    return 1
  fi
  if [[ -z "${TASK_CH_TOKEN:-}" ]]; then
    TASK_CS_REASON="no readable bot token for this channel, so the citation cannot be attested — refused rather than assumed (fail closed)"
    return 1
  fi
  # (2) does Telegram say this message exists in that chat? The forward is the
  # probe; its own copy is deleted right after, whatever the verdict below.
  local resp; resp=$(_gate_channel_api "$TASK_CH_TOKEN" forwardMessage     -d "chat_id=${chat}" -d "from_chat_id=${chat}" -d "message_id=${msg}" -d "disable_notification=true")
  if [[ -z "$resp" ]]; then
    TASK_CS_REASON="the Bot API returned nothing for forwardMessage (unreachable) — the citation is UNVERIFIED, not accepted"
    return 1
  fi
  local _echo_id; _echo_id=$(jq -r '.result.message_id // empty' <<<"$resp" 2>/dev/null)
  if [[ -n "$_echo_id" ]]; then
    _gate_channel_api "$TASK_CH_TOKEN" deleteMessage -d "chat_id=${chat}" -d "message_id=${_echo_id}" >/dev/null 2>&1 || true
  fi
  if ! jq -e '.ok == true' <<<"$resp" >/dev/null 2>&1; then
    local _desc; _desc=$(jq -r '.description // "no description"' <<<"$resp" 2>/dev/null || echo "unparseable response")
    TASK_CS_REASON="Telegram refused the citation (${_desc}) — message ${msg} is not a live message in chat ${chat}"
    return 1
  fi
  # (3) WHO sent it. forward_origin is Telegram's attribution, not the caller's.
  local otype osender odate otext
  otype=$(jq -r '.result.forward_origin.type // empty' <<<"$resp" 2>/dev/null)
  osender=$(jq -r '.result.forward_origin.sender_user.id // empty' <<<"$resp" 2>/dev/null)
  odate=$(jq -r '.result.forward_origin.date // empty' <<<"$resp" 2>/dev/null)
  otext=$(jq -r '.result.text // .result.caption // ""' <<<"$resp" 2>/dev/null)
  TASK_CS_ORIGIN="${otype:-none}:${osender:-none}"
  if [[ "$otype" != "user" ]]; then
    TASK_CS_REASON="the cited message's forward origin is '${otype:-absent}', not a named user — no human sender is attested (a hidden-origin forward attests nobody)"
    return 1
  fi
  if [[ "$osender" != "$chat" ]]; then
    # A bot token is `<bot user id>:<secret>`.
    [[ -n "$osender" && "$TASK_CH_TOKEN" == "${osender}:"* ]] && TASK_CS_OWN_BOT=1
    TASK_CS_REASON="the cited message was sent by user ${osender:-unknown}, not by the paired human of chat ${chat} — the bot's own messages and any third party are refused"
    return 1
  fi
  # (4) FRESH, and about THIS gate.
  if [[ ! "$odate" =~ ^[0-9]+$ ]]; then
    TASK_CS_REASON="the cited message carries no usable timestamp, so its freshness cannot be established"
    return 1
  fi
  # THE BOUND MUST NOT COME FROM THE CALLER (olivia, iteration-1 reject). This
  # window is what stops a stale human line being replayed onto a newer gate, and
  # the caller of `task answer` IS the agent — so reading it straight from the
  # environment made the mitigation settable by the party it defends against, with
  # no forgery needed. Measured on 8312851: a 400-day-old "approved" in the human's
  # own chat refused at the default (rc=6, gate open) and CLEARED under
  # GATE_CHANNEL_SESSION_MAX_AGE=999999999 (rc=0, human_evidence=channel-session) —
  # a row affirmatively attesting a human cleared a tier-2 gate nobody touched.
  # So the ceiling is hardcoded here and the env knob may only TIGHTEN it: a
  # deployment that wants a stricter window still gets one, while wider, zero,
  # negative and non-numeric all fall back to the ceiling itself.
  local _ceil=3600 _max="${GATE_CHANNEL_SESSION_MAX_AGE:-}"
  if [[ ! "$_max" =~ ^[0-9]+$ ]] || (( _max <= 0 || _max > _ceil )); then _max=$_ceil; fi
  local _now _age
  _now=$(date +%s)
  _age=$(( _now - odate )); (( _age < 0 )) && _age=0
  TASK_CS_AGE="$_age"
  if (( _age > _max )); then
    TASK_CS_REASON="the cited message is ${_age}s old (limit ${_max}s) — a stale human message must not be replayed onto a newer gate"
    return 1
  fi
  # WHICH GATE, AND WHICH ANSWER — both, not either (olivia, iteration-1 reject).
  # The first cut cleared on the answer value OR the ident, and each alone leaves a
  # hole: the VALUE is not unique (an ordinary "approved"/"yes" fits any number of
  # open gates, which is the shared-value replay the window was wrongly asked to
  # bound), and the IDENT alone attests only that the human spoke ABOUT this gate —
  # `--value` still comes from the agent, so a human writing "DIVE-x, no" would
  # clear it with value=yes. The ident is unique per gate and the value is the
  # decision, so tier 2 requires the message to carry both. An empty `--value`
  # (a bare approval) requires the ident alone, because there is no answer string
  # to corroborate. tier<2 callers who want the loose form already have the
  # citation-free DIVE-1305 chat-only path, so nothing is lost by making this one
  # strict for everybody.
  local _hay _nv _ni
  _hay=$(printf '%s' "$otext" | tr '[:upper:]' '[:lower:]')
  _nv=$(printf '%s' "$bind" | tr '[:upper:]' '[:lower:]' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  _ni=$(printf '%s' "$ident" | tr '[:upper:]' '[:lower:]')
  if [[ -z "$_ni" || "$_hay" != *"$_ni"* ]]; then
    TASK_CS_REASON="the cited message does not name ${ident}, so it is not attributable to THIS gate — the answer value alone is not unique to one gate"
    return 1
  fi
  if [[ -n "$_nv" && "$_hay" != *"$_nv"* ]]; then
    TASK_CS_REASON="the cited message names ${ident} but not the answer ('${bind}'), so it does not attest WHICH answer the human gave"
    return 1
  fi
  return 0
}

# DIVE-1490: append a queryable delivery event for a gate alert. The purpose-
# built notify log is group-writable for agent-filed gates (DIVE-1345), while
# audit_log provides the tamper-evident event stream. Failures are ALSO loud on
# stderr; an unanswered gate must never look delivered merely because curl ran.
_task_gate_delivery_log() { # <ok|error> <task_ids> <chat> <message_id> <detail> [next_step]
  local result="$1" task_ids="$2" chat="$3" message_id="$4" detail="$5"
  # DIVE-2011: the failure warn's tail used to state "trying a visible group
  # fallback" unconditionally, which is true only of the Bot API path. On the
  # lead-route rail there is no group fallback, so the caller says what actually
  # happens next. A wrong sentence in a shipped warn outlives the analysis that
  # produced it (see the "28 rows on 2 tasks" correction below) — so it is a
  # parameter, not a comment.
  local next_step="${6:-trying a visible group fallback}"
  # DIVE-1968 criterion 3: count the ATTEMPT, not the write. The delivery
  # assertion in task_need_notify needs to know whether this gate reached a
  # terminal verdict at all, and it must reach the same answer on a fenced
  # fixture store as on prod — otherwise every unit harness would trip it.
  TASK_GATE_DELIVERY_ROWS=$(( ${TASK_GATE_DELIVERY_ROWS:-0} + 1 ))
  local idents="$task_ids"
  if [[ "$task_ids" =~ ^[0-9]+(,[0-9]+)*$ ]]; then
    idents=$(db "SELECT group_concat(ident, ',') FROM tasks WHERE id IN (${task_ids});" 2>/dev/null) || idents="$task_ids"
  fi
  [[ -n "$idents" ]] || idents="unknown"
  detail=${detail//$'\n'/ }
  # DIVE-2073: NAME THE ACTOR AND THE CHANNEL ON EVERY PATH. The audit row's
  # `user` answers only "which uid ran the process", and on both privileged
  # paths that is root — which names nobody. A row reading "confirmed Bot API
  # send" while its actor is unnameable proves that SOMETHING sent it, not who,
  # and on the privileged re-send the whole question the path exists to answer
  # is "did the escalation reach a human through a DIFFERENT channel than the
  # filer's". Two facts have to live on the row itself:
  #   via=   whose bot/channel carried it (TASK_CH_AGENT — every resolver sets it)
  #   path=  which rail the send is on
  # Measured cost of not having them (2026-07-26, DIVE-1927 residual 2): a
  # delivery to lodar at 10:25:02 carried message_id 691 while the same day's
  # other rows sat at 26235-26309 — two id spaces, because each bot keeps its
  # own conversation with the same human, so ids from different bots are not
  # comparable. The row was circumstantially olivia's and could not be PROVEN
  # so, and a residual stayed open on evidence we should have been writing.
  # `via=none` is honest and DISTINCT from a resolved owner: an error row that
  # never resolved a channel has no owner. It must never borrow a stale one from
  # an earlier send in the same process, which is why _task_agent_channel clears
  # TASK_CH_AGENT on entry rather than only setting it on success.
  local _via="${TASK_CH_AGENT:-none}" _path="file-time"
  if [[ "${TASK_GATE_ESCALATING:-}" == "1" ]]; then _path="privileged-resend"
  elif [[ "${TASK_GATE_HELD_SWEEP:-}" == "1" ]]; then _path="held-sweep"   # DIVE-10642: a first ping, not a re-nag
  elif [[ "${TASK_GATE_RENAG:-}" == "1" ]]; then _path="renag"
  fi
  # DIVE-3228: the MODEL, not just the log. A confirmed human send IS a card in
  # someone's chat, so record it as one here — file-time, re-nag and
  # privileged-resend all reach this function, which is what makes "one card per
  # gate however it was delivered" true rather than aspirational. Best-effort by
  # construction (every write inside is `|| true`): a gate is settled by its task
  # row, and the card ledger must never be able to fail a delivery.
  if [[ "$result" == "ok" ]]; then
    _task_gate_card_record "$idents" "${chat:-}" "${message_id:-}" "$_via" || true
  fi
  local line
  line=$(printf 'gate-delivery result=%s tasks=%s chat=%s message_id=%s via=%s path=%s detail=%q' \
    "$result" "$idents" "${chat:-none}" "${message_id:-none}" "$_via" "$_path" "${detail:-none}")
  # DIVE-1968: FENCE THE TELEMETRY ON STORE IDENTITY. This log and the audit rows
  # are the ONLY dataset anyone reads to judge whether the gate rail works, and
  # until now every run wrote into them from a HARDCODED prod path regardless of
  # which task store it was driving. A unit harness points TASKS_DB at a throwaway
  # store whose `agents_org` is EMPTY — and an empty org table gives an EMPTY
  # escalation chain for every filer, so each fixture gate emitted a real-looking
  # "no paired channel for filer X or anyone above it" row into production
  # telemetry. Measured on this box: of 36 distinct idents in the error rows, 17
  # existed ONLY in fixture stores; the true post-DIVE-1927 production population
  # is far smaller than the 194 rows on 13 tasks the ticket was filed on.
  #
  # CORRECTION to this comment's first cut (and to PR #170's body), because the
  # number it quoted was derived the wrong way and is now cited knowledge: it said
  # "28 rows on 2 tasks", from an IDENT-EXISTS-IN-PROD-STORE filter. That filter is
  # insufficient — fixtures REUSE real idents. The sound discriminator is the
  # PENDING-GATE WINDOW: a row is a real delivery attempt only if
  # need_asked_at <= ts < need_answered_at, because the notify path will not
  # re-fire an answered gate and cmd_task_gate_escalate refuses anything not
  # pending. The fence is right; only PR #170's numbers and taxonomy were wrong.
  #
  # POSITIVE RESULT (DIVE-1988, re-derived on the full 1330-row union across all
  # seven days, method cited beside every number because this dataset has now
  # misled us four separate ways — see the wiki page linked below): the window
  # filter gives 112 in-window rows on 85 tasks — 11 error, 101 ok. The 11 are one
  # per task at filing time, and 9 of the 11 also carry a later `ok`. absent-from-org
  # is ZERO instances, not "the largest real shape, 13 of 28" as PR #170 had it. The
  # real shape is ORG-UNREADABLE: 10 of the 11 read "filing agent and org lead have
  # no paired channel", 1 reads "no allowlisted DM or deliverable group topic", and
  # every agent's access.json is 0600 — root can read it, a peer cannot.
  #
  # That shape has TWO causes and they take DIFFERENT fixes — do not collapse them:
  #   (a) the filer itself has NO channel of its own at all (quinn, dev2, dev3 — 1
  #       genuinely top-of-org, 2 with no access.json regardless): fix is SEED A
  #       CHANNEL.
  #   (b) the filer's OWN channel exists but its chain holds one nobody in that
  #       context may read — main -> olivia, whose access.json is 600 under a 750
  #       dir a peer can't even traverse, though root reads it fine: fix is PASS
  #       THE FILER NAME into a root-privileged probe so it resolves the chain
  #       with root's reach instead of the caller's.
  # Only 1 of the 11 (quinn) is genuine top-of-org-with-no-channel; main alone is
  # 8 of the 11, so the mass of the population is (b). Full derivation:
  # community/wiki/gate-delivery-telemetry-decontamination-dive1968.md (DIVE-1988).
  #
  # That contamination is worse than noise, and in BOTH directions: it inflated the
  # apparent blast radius AND it hid the real residual inside it. It also
  # manufactured the control that made the diagnosis look decisive — "13 tasks hold
  # 194 errors and not ONE ever recorded an ok, while the ok rows belong to 6
  # disjoint tasks" reads as proof of a broken rail, but a fixture ident can never
  # record an ok because it was never a real gate. Zero overlap was evidence of two
  # POPULATIONS IN ONE FILE, not of a failure.
  #
  # Fenced on STORE IDENTITY (_task_human_send_allowed, the DIVE-1506 positive
  # allowlist) rather than on an opt-out env var every harness must remember: the
  # failure mode of a forgotten override is SILENT contamination of prod telemetry,
  # which is precisely what we are standing in. An explicit FIVEDIVE_GATE_NOTIFY_LOG
  # is still honoured — a harness redirecting to its OWN file is the safe case and
  # the one we want to encourage — but it can never redirect INTO the prod default.
  # Withholding is announced once per process, because a fence that silently drops
  # rows is the same defect class one layer over.
  # PRIMARY is store identity and it needs NO env at all, so a harness that sets
  # nothing is fenced BY CONSTRUCTION — including harnesses nobody has written yet,
  # which no opt-in can manage. SECONDARY honours DIVE-1500's existing
  # FIVEDIVE_NOTIFY_DRYRUN quarantine so we reuse that vocabulary instead of
  # minting a rival one. The order matters: an opt-in fence is a fence you have to
  # REMEMBER, and "four harnesses set it, the rest do not" is the exact defect being
  # removed here. Do not fix an opt-out failure with a different opt-in.
  local logf="${FIVEDIVE_GATE_NOTIFY_LOG:-}" _prod_telemetry=0
  if _task_human_send_allowed \
     && [[ -z "${FIVEDIVE_NOTIFY_DRYRUN:-}" || "${FIVEDIVE_NOTIFY_DRYRUN}" == "0" ]]; then
    _prod_telemetry=1
  fi
  [[ -n "$logf" ]] || { (( _prod_telemetry )) && logf=/var/log/5dive/notify/gate-notify.log; }
  if [[ -n "$logf" ]] && ( umask 0002; : >>"$logf" ) 2>/dev/null; then
    chmod g+w "$logf" 2>/dev/null || true
    printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo '?')" "$line" >>"$logf" 2>/dev/null || true
  fi
  if (( _prod_telemetry )); then
    audit_log "gate delivery" "$result" "$([[ "$result" == "ok" ]] && echo 0 || echo 1)" -- \
      "tasks=$idents" "chat=${chat:-none}" "message_id=${message_id:-none}" \
      "via=$_via" "path=$_path" "detail=${detail:-none}" || true
  elif [[ -z "${_TASK_GATE_TELEMETRY_FENCED:-}" ]]; then
    _TASK_GATE_TELEMETRY_FENCED=1
    warn "gate-delivery telemetry withheld: TASKS_DB is not the production store, so these rows are NOT written to the fleet log or audit (DIVE-1968). Set FIVEDIVE_GATE_NOTIFY_LOG to capture them locally."
  fi
  [[ "$result" == "ok" ]] || warn "$idents: gate alert delivery FAILED for chat ${chat:-none} (${detail:-unknown}); ${next_step}"
}

# ---- DIVE-2410: retire a settled gate's buttons -----------------------------
#
# THE DEFECT. A gate's approve button outlived its gate. Confirmed on DIVE-2400:
# two buttons delivered (03:20:02Z message_id=15491, 04:05:02Z message_id=15492,
# both via=marketing), gate closed 04:28:41Z, and NOTHING edited, disabled or
# expired either keyboard. From the close onward there were two live-LOOKING
# approve buttons in the human's chat for a question already settled.
#
# WHY THAT IS A DEFECT AND NOT COSMETIC. A tap on a closed gate correctly records
# nothing. But the human gets no error, no "already closed", no visual change, so
# the only conclusion available to them is that they approved. The record and the
# human's belief diverge, and the human has no way to see it — the same class of
# harm as DIVE-2406 approached from the other side (there the record claimed an
# approval nobody gave; here the human believes an approval the record lacks).
# Read a human's frustration with a control as data about the control: lodar's
# "I tap the approve again. wtf is the human gate. I hate it" is the symptom.
#
# The plugin's `tna:` handler ALREADY answers a stale tap with a toast and strips
# the keyboard (server.ts, resolveTnaAnswer -> already/nogate). That is the wrong
# layer to rely on alone, for two reasons: it fires only if the human taps (so
# until then the chat keeps showing a live control), and a toast is a 2-second
# mobile banner that is genuinely easy to miss. The button must stop LOOKING
# tappable at CLOSE time, from the process that did the closing.
#
# WHY THIS LIVES IN THE CLI. Gates close from paths with no Telegram session at
# all: `task answer` on the dashboard, a lead-clear, `task need --withdraw`,
# `task park`, the verifier's auto:reject, a done/cancel that moots an open gate.
# Every one of those runs here. A plugin-side fix cannot cover any of them.

# The token for the bot that CARRIED a delivery. Deliberately NOT
# _task_agent_channel: that clobbers TASK_CH_* (token, access, type, agent),
# which live callers are mid-flight on — _task_close_notify sends through those
# globals and retirement can run beside it. We need only the token, from the
# same connector file _task_agent_channel reads, so read it directly and leave
# the globals alone. Those files are NOT group-readable (DIVE-5690, DIVE-9491): a
# seat reads only its own, so another seat's card goes to root below.
# via=<agent> matters and is not decorative: message_id is scoped to a bot-chat
# PAIR, so editing 15491 with the wrong bot's token edits a different message or
# nothing (DIVE-2073 is why the delivery row carries `via` at all).
_task_gate_bot_token() { # <agent-name> -> token on stdout
  local name="${1:-}" token="" f
  if [[ -n "$name" && "$name" != "none" ]]; then
    f="${CONNECTORS_DIR}/telegram-${name}.env"
    # DIVE-9345: present but unreadable is <name>'s bot, not ours. Falling back to
    # the caller's own env token would edit a message id in the WRONG bot's id
    # space, read "not found" and mark a still-live card gone. Return empty so the
    # caller hands the card to root instead.
    _tg_token_unreadable "$f" && return 0
    [[ -r "$f" ]] && token=$(sed -n 's/^TELEGRAM_BOT_TOKEN=//p' "$f" | head -1)
  fi
  [[ -n "$token" ]] || token="${TELEGRAM_BOT_TOKEN:-}"
  printf '%s' "$token"
}

# Every button-bearing message this task's gate put in a human chat, as
# chat<TAB>message_id<TAB>via, deduped. The set is already knowable: the
# gate-delivery log records chat + message_id + via per delivery, which is
# exactly what DIVE-2410 needs and nobody had read back yet.
#
# Four exclusions, each for its own reason — a wrong row here edits a message
# that was never this gate's:
#   result=error rows      no message exists to edit (message_id is empty).
#   message_id 0 / none    a dry-run receipt or an ok-without-id; not a real message.
#   chat=agent:<name>      the maker->verifier handoff leg (see the reviewer-ping
#                          delivery rows). An agent inbox, not a Telegram chat.
#   another task's ident   `tasks=` is a COMMA LIST — the re-nag batches several
#                          gates into one message. Match a whole field, never a
#                          substring, or DIVE-24 retires DIVE-2410's button.
# A batched message covering a still-open gate is retired too, and that is
# correct-but-blunt: its keyboard carries a button per task, and the Bot API
# cannot remove one button without rebuilding the whole markup. Losing a live
# button is recoverable — the re-nag re-delivers pending gates — while leaving a
# settled one tappable is the bug being fixed. Noted, not silently accepted.
_task_gate_deliveries() { # <ident>
  local ident="$1"
  local logf="${FIVEDIVE_GATE_NOTIFY_LOG:-}"
  [[ -n "$logf" ]] || logf=/var/log/5dive/notify/gate-notify.log
  if [[ ! -r "$logf" ]]; then
    # Make the absence observable ONCE per process. This log is the ONLY record of
    # which messages a gate put in a human's chat, so if it cannot be read the
    # retirement is a total silent no-op — every settled button stays tappable and
    # nothing anywhere says so. It is 0664 today, but "unreadable" and "no
    # deliveries" must never share an answer in a function whose failure mode is
    # invisible (the DIVE-1927 absent-vs-forbidden rule, one layer over).
    if [[ -e "$logf" && -z "${_TASK_GATE_RETIRE_BLIND:-}" ]]; then
      _TASK_GATE_RETIRE_BLIND=1
      warn "cannot read the gate-delivery log ($logf) — settled gates' buttons cannot be retired from this process, so a closed gate may keep showing a live approve button (DIVE-2410)."
    fi
    return 0
  fi
  awk -v want="$ident" '
    /gate-delivery result=ok/ {
      tasks=""; chat=""; mid=""; via=""
      for (i = 1; i <= NF; i++) {
        if      (substr($i, 1, 6)  == "tasks=")      tasks = substr($i, 7)
        else if (substr($i, 1, 5)  == "chat=")       chat  = substr($i, 6)
        else if (substr($i, 1, 11) == "message_id=") mid   = substr($i, 12)
        else if (substr($i, 1, 4)  == "via=")        via   = substr($i, 5)
      }
      if (chat == "" || chat == "none" || chat ~ /^agent:/) next
      if (mid == "" || mid == "none" || mid == "0") next
      n = split(tasks, T, ",")
      for (j = 1; j <= n; j++) if (T[j] == want) { print chat "\t" mid "\t" via; next }
    }
  ' "$logf" 2>/dev/null | awk -F'\t' '!seen[$1 FS $2]++'
}

# Strip the inline keyboard off every message that delivered this gate. Call it
# AFTER the settling write has committed, always best-effort: a gate is settled
# by the DB row, and a Telegram edit that fails must never unsettle it or fail
# the caller's command.
#
# FENCE. Same rail as the send whose message it edits — refuse unless the active
# store is the prod store (_task_human_send_allowed, the DIVE-1506 positive
# allowlist), EXCEPT when the dry-run quarantine is on, which is the one case a
# harness can exercise this end to end while being physically unable to reach
# Telegram (_mirror_edit_markup enforces that itself). An opt-in-only fence is
# the mistake DIVE-1968 removed; this is store identity first, as there.
# ---- DIVE-3228: the card as a modelled object -------------------------------
#
# Everything below replaces "parse gate-notify.log back with awk and hope the
# message is still what we think it is". The log stays as the pre-table FALLBACK
# (see _task_gate_card_apply's tail) and for telemetry; it is no longer the model.

# Mint a card, or record that a second message displaced the live one. Called from
# _task_gate_delivery_log on every CONFIRMED human send, so file-time, re-nag and
# privileged-resend all land here — one card per gate however it was delivered.
#
# WHY IT SUPERSEDES RATHER THAN REFUSING. The partial unique index allows exactly
# one live card per (task, chat). If a second send happens anyway, the truth is
# that a second message really is in that chat, and a model that refuses the
# INSERT would be tidier than reality — the failure mode this whole ticket is
# about. So the old row is marked superseded and the new one inserted: the index
# invariant holds, the chat is described accurately, and the digest's buzz count
# (mints in the window) correctly counts the second buzz as the cost it was.
_task_gate_card_record() { # <idents-csv> <chat> <message_id> <via>
  local idents="$1" chat="$2" mid="$3" via="${4:-}"
  # Same four exclusions the log-based reader applied, for the same reasons: an
  # agent inbox is not a Telegram chat, and a receipt with no message id is not a
  # message. A missing `via` is fatal here and not merely untidy — without it no
  # later edit can resolve a token, which is an orphan by construction.
  [[ -n "$chat" && "$chat" != "none" && "$chat" != agent:* ]] || return 0
  [[ -n "$mid" && "$mid" != "none" && "$mid" != "0" ]] || return 0
  [[ -n "$via" && "$via" != "none" ]] || return 0
  # `tasks=` is a COMMA LIST — the re-nag batches several gates into one message,
  # and each of them gets its own card row for the same (chat, message_id).
  # Split ONCE with IFS scoped to the `read`, rather than juggling a global IFS
  # around the loop: `for` expands its list before the first iteration, so any
  # IFS change inside the body is dead code that reads like it matters.
  local -a _idents=()
  IFS=',' read -r -a _idents <<<"$idents"
  local ident tid shape epoch
  for ident in "${_idents[@]}"; do
    [[ -n "$ident" && "$ident" != "unknown" ]] || continue
    tid=$(db "SELECT id FROM tasks WHERE ident=$(sqlq "$ident") LIMIT 1;" 2>/dev/null) || tid=""
    [[ -n "$tid" ]] || continue
    shape=$(db "SELECT COALESCE(ask_shape,'') FROM tasks WHERE id=${tid} LIMIT 1;" 2>/dev/null) || shape=""
    epoch=$(db "SELECT COALESCE(MAX(gate_epoch),0)+1 FROM gate_cards WHERE task_id=${tid};" 2>/dev/null) || epoch=1
    [[ -n "$epoch" ]] || epoch=1
    db "UPDATE gate_cards SET state='superseded', updated_at=datetime('now')
         WHERE task_id=${tid} AND chat_id=$(sqlq "$chat") AND state='live';" >/dev/null 2>&1 || true
    db "INSERT INTO gate_cards (task_id, ident, gate_epoch, ask_shape, chat_id, message_id, via, state)
        VALUES (${tid}, $(sqlq "$ident"), ${epoch}, $(sqlq "$shape"), $(sqlq "$chat"), $(sqlq "$mid"), $(sqlq "$via"), 'live');" \
      >/dev/null 2>&1 || true
  done
  return 0
}

# DIVE-3525: the abandoned cut also carried `_task_gate_card_live_same_ask`, a
# "does a live card already carry this same ask_shape" reader whose own comment
# said "the re-file path asks this before sending anything". Nothing called it,
# there or here. `ask_shape` is still RECORDED on every card (that is the column
# such a reader would need, and recording it costs one column), but the function
# is not re-cut: a helper whose comment names a caller that does not exist reads
# as a shipped suppression rule to the next person and is not one.

# The text a card carries once it stops tracking its row. Two shapes, and the
# difference is whether a HUMAN decided something.
#
# A RECEIPT (main's ruling ii, DIVE-3228): past tense, timestamped, decision
# named. A struck card that keeps present-tense phrasing reads as a live view of
# a row it has stopped following — the same class of lie as the phantom card this
# ticket removes, just quieter. So it must say it is a receipt.
_task_gate_card_text() { # <ident> <kind: receipt|closed> <why> [answered_by]
  local ident="$1" kind="$2" why="${3:-}" by="${4:-}"
  local nt ans at row
  row=$(db "SELECT COALESCE(need_type,'')||x'1f'||COALESCE(need_answer,'')||x'1f'||COALESCE(need_answered_at,'')
             FROM tasks WHERE ident=$(sqlq "$ident") LIMIT 1;" 2>/dev/null) || row=""
  IFS=$'\x1f' read -r nt ans at <<<"$row"
  if [[ "$kind" == "receipt" && "$by" == "human:drop" ]]; then
    # DIVE-5772: the owner answered on the secure link's page, not here. Say that,
    # and that there is nothing left to tap.
    local sk; sk=$(db "SELECT COALESCE(secret_key,'') FROM tasks WHERE ident=$(sqlq "$ident") LIMIT 1;" 2>/dev/null) || sk=""
    printf '\xe2\x9c\x85 [%s] %s saved via the secure link' "$ident" "${sk:-the value}"
    [[ -n "$at" ]] && printf ' at %sZ' "$at"
    printf '. Your agent has it.\n\nNothing to tap here.'
    return 0
  fi
  if [[ "$kind" == "receipt" ]]; then
    # human:y00212 -> y00212. The prefix is provenance for the record, not a name
    # to show the person who tapped the button.
    local who="${by#human:}"
    printf '\xe2\x9c\x85 [%s] %s answered' "$ident" "${nt:-gate}"
    [[ -n "$ans" ]] && printf ' \xe2\x80\x94 %s' "$ans"
    [[ -n "$who" ]] && printf ' by %s' "$who"
    [[ -n "$at" ]] && printf ' at %sZ' "$at"
    printf '\n\nThis is a receipt. It no longer tracks the task.'
    return 0
  fi
  printf '\xe2\x9b\x94 [%s] this gate is closed' "$ident"
  [[ -n "$why" ]] && printf ' (%s)' "$why"
  printf '.\n\nNothing here is live and no action is needed.'
}

# Drive every live card for a task to its end state.
#
#   die      the ask went moot with no human decision — withdrawn, superseded,
#            parked, auto:reject, done/cancel over an open gate. Nobody decided
#            anything, so the card is pure noise: DELETE it.
#   settle   a human answered. The card is THEIR record and must survive: strike
#            it into a receipt, never delete. A lead:* answer is NOT a human
#            answer and takes `die` — they never acted, so there is no record of
#            theirs to keep.
#
# WHAT COUNTS AS RETIRED. The old code called a not-modified edit `ok` because
# the keyboard was already gone — true, and beside the point once the CARD is
# what we are retiring. Classification now tracks the state reachable from the
# human's phone: a row is `ok` only when the card is provably gone or provably
# struck, and ANY outcome that can leave a live-LOOKING card is an error row AND
# a warn. Already-deleted and already-struck stay ok on purpose — they are the end
# state reached, and DIVE-2272 alone ran three retire passes over one message, so
# calling a repeat pass a failure would manufacture alarms for the fixed case.
_task_gate_card_apply() { # <ident> <mode: die|settle> <why> [answered_by]
  local ident="$1" mode="$2" why="${3:-gate closed}" by="${4:-}"
  local _dry=0
  [[ -n "${FIVEDIVE_NOTIFY_DRYRUN:-}" && "${FIVEDIVE_NOTIFY_DRYRUN}" != "0" ]] && _dry=1
  if ! _task_human_send_allowed && (( ! _dry )); then
    return 0
  fi
  local tid; tid=$(db "SELECT id FROM tasks WHERE ident=$(sqlq "$ident") LIMIT 1;" 2>/dev/null) || tid=""
  local rows="" known=0
  if [[ -n "$tid" ]]; then
    known=$(db "SELECT COUNT(*) FROM gate_cards WHERE task_id=${tid};" 2>/dev/null) || known=0
    known="${known:-0}"
    rows=$(db "SELECT id||x'09'||chat_id||x'09'||message_id||x'09'||via
                 FROM gate_cards WHERE task_id=${tid} AND state='live';" 2>/dev/null)
  fi
  if [[ -z "$rows" ]]; then
    # THE FALLBACK IS KEYED ON "MODELLED AT ALL", NOT ON "HAS A LIVE CARD" — and
    # the difference is not academic. Six call sites can retire the same gate, so
    # the second one along finds every card already dead; keying the fallback on
    # liveness sent it to the log-based path, which happily re-edited a message we
    # had just deleted. Measured by the park arm of gate_button_retire_unit
    # (park runs after the answer has already retired the card). A modelled gate
    # with no live card has nothing to retire — that IS the end state.
    if (( known == 0 )); then
      # PRE-TABLE FALLBACK. A gate delivered before gate_cards existed has no row,
      # and its message_id lives only in the log. Keep the old behaviour for
      # exactly that window rather than leaving those cards unretirable; it ages out.
      _task_gate_retire_buttons_legacy "$ident" "$why"
    fi
    return 0
  fi
  local cid chat mid via token resp ok desc result detail newstate text
  local -a _root_cards=()
  while IFS=$'\t' read -r cid chat mid via; do
    [[ -n "$cid" && -n "$chat" && -n "$mid" ]] || continue
    token=$(_task_gate_bot_token "$via")
    if [[ -z "$token" ]] && ! _gate_is_root && _task_gate_via_present "$via"; then
      # DIVE-9345: AN UNREADABLE TOKEN IS NOT A TORN-DOWN AGENT. The connector
      # file is root:claude-keys 0640, readable by the delivering seat and admin
      # seats only, so a standard seat that closes a gate delivered on another
      # seat's bot lands here with the bot alive and well. Marking that 'orphaned'
      # was terminal — nothing ever picks an orphan up again — so the card stayed
      # live in the owner's chat forever. Leave it live and hand it to root, once
      # for the whole task, after this loop.
      _root_cards+=("$cid")
      continue
    fi
    if [[ -z "$token" ]]; then
      # The delivering agent was torn down (or root itself finds no token for its
      # bot), so NOBODY can edit this card. That is an orphan, and it is reported
      # — a live-looking phantom nobody names is the defect this ticket exists to
      # remove.
      db "UPDATE gate_cards SET state='orphaned', updated_at=datetime('now'),
           last_error='no bot token for delivering agent ${via}' WHERE id=${cid};" >/dev/null 2>&1 || true
      _task_store_audit_log "gate card retire" "error" 1 -- \
        "task=$ident" "chat=$chat" "message_id=$mid" "via=${via:-none}" "mode=$mode" \
        "detail=no bot token for the delivering agent; card ORPHANED and still live in that chat" || true
      warn "$ident: the agent that delivered message $mid in chat $chat is gone, so its gate card cannot be edited by anyone — it is still showing there."
      continue
    fi
    result=error; detail=""; newstate=""
    if [[ "$mode" == "die" ]]; then
      resp=$(_mirror_delete_message "$token" "$chat" "$mid") || resp="${resp:-}"
      ok=$(jq -r '.ok // false' <<<"$resp" 2>/dev/null) || ok=false
      desc=$(jq -r '.description // empty' <<<"$resp" 2>/dev/null) || desc=""
      if [[ "$ok" == "true" ]]; then
        result=ok; detail="card deleted"; newstate="deleted"
      elif [[ "$desc" == *"message to delete not found"* ]]; then
        result=ok; detail="card already gone"; newstate="gone"
      else
        # Telegram refuses a delete past 48h and in some chat types. Fall back to a
        # visible strike so the end state stays reachable, and name the reason so
        # the fallback is diagnosable rather than mysterious.
        detail="delete refused (${desc:-unknown})"
      fi
    fi
    if [[ "$result" != "ok" ]]; then
      if [[ "$mode" == "settle" ]]; then
        text=$(_task_gate_card_text "$ident" receipt "$why" "$by")
      else
        text=$(_task_gate_card_text "$ident" closed "$why")
      fi
      resp=$(_mirror_edit_text "$token" "$chat" "$mid" "$text") || resp="${resp:-}"
      ok=$(jq -r '.ok // false' <<<"$resp" 2>/dev/null) || ok=false
      desc=$(jq -r '.description // empty' <<<"$resp" 2>/dev/null) || desc=""
      if [[ "$ok" == "true" ]]; then
        result=ok; detail="${detail:+${detail}; }card struck"; newstate="struck"
      elif [[ "$desc" == *"not modified"* ]]; then
        result=ok; detail="${detail:+${detail}; }card already struck"; newstate="struck"
      elif [[ "$desc" == *"message to edit not found"* ]]; then
        # Deleted out of band — they cleared their chat. The end state, and the
        # next state change on an open gate mints a fresh card.
        result=ok; detail="${detail:+${detail}; }card already gone"; newstate="gone"
      else
        result=error; detail="${detail:+${detail}; }strike FAILED (${desc:-unknown})"; newstate=""
      fi
    fi
    if [[ -n "$newstate" ]]; then
      db "UPDATE gate_cards SET state=$(sqlq "$newstate"), updated_at=datetime('now'), last_error=NULL
           WHERE id=${cid};" >/dev/null 2>&1 || true
    else
      db "UPDATE gate_cards SET updated_at=datetime('now'), last_error=$(sqlq "$detail")
           WHERE id=${cid};" >/dev/null 2>&1 || true
    fi
    _task_store_audit_log "gate card retire" "$result" \
      "$([[ "$result" == "ok" ]] && echo 0 || echo 1)" -- \
      "task=$ident" "chat=$chat" "message_id=$mid" "via=${via:-none}" \
      "mode=$mode" "why=$why" "detail=${detail:-unconfirmed Bot API call}" || true
    [[ "$result" == "ok" ]] || warn "$ident: could not retire the gate card on message $mid in chat $chat (${detail}) — it may still read as a live gate there."
  done <<<"$rows"
  (( ${#_root_cards[@]} )) && _task_gate_card_handoff "$ident" "$mode" "$why" "${_root_cards[@]}"
  return 0
}

# DIVE-9345: does the seat that carried a card still exist? Asked only when its
# token came back empty, to tell "torn down" (orphan, nobody can edit it) from
# "alive, but this uid may not read its token" (root can). Either signal counts:
# the connector file is still there (present-but-unreadable is the forbidden
# case, not the absent one), or the seat's user still exists. `claude` is the
# one seat whose user carries no agent- prefix.
_task_gate_via_present() { # <agent-name>
  local name="${1:-}"
  [[ "$name" =~ ^[a-z0-9][a-z0-9_-]{0,63}$ ]] || return 1
  [[ -e "${CONNECTORS_DIR}/telegram-${name}.env" ]] && return 0
  id -u "agent-${name}" >/dev/null 2>&1 && return 0
  [[ "$name" == "claude" ]] && id -u claude >/dev/null 2>&1 && return 0
  return 1
}

# DIVE-9345: run the retire for <ident> from the root side. Same shape as the
# DIVE-7128 secret-link send: exact installed path, no args, the request on
# stdin, the seat derived from SUDO_UID there. The cards stay 'live' whatever
# happens here, so a failed hand-off is still retirable by a later pass —
# 'orphaned' is reserved for a bot that is really gone.
_task_gate_card_root_retire() { # <ident> <mode> <why>  (seam: harnesses override)
  command -v sudo >/dev/null 2>&1 || { printf 'sudo is not installed'; return 1; }
  local cli=/usr/local/bin/5dive
  [[ -x "$cli" ]] || { printf '%s is not installed' "$cli"; return 1; }
  printf '%s\n%s\n%s\n' "$1" "$2" "$3" | sudo -n "$cli" _gate_card_retire 2>&1 >/dev/null
}

_task_gate_card_handoff() { # <ident> <mode> <why> <card-id>...
  local ident="$1" mode="$2" why="$3"; shift 3
  local err="" rc=0 cid
  err=$(_task_gate_card_root_retire "$ident" "$mode" "$why") || rc=$?
  err="${err//$'\n'/ }"; err="${err:0:300}"
  if (( rc == 0 )); then
    _task_store_audit_log "gate card retire" "ok" 0 -- "task=$ident" "mode=$mode" \
      "path=privileged-retire" "cards=$*" "detail=handed to the root side (delivering bot's token unreadable here)" || true
    return 0
  fi
  for cid in "$@"; do
    db "UPDATE gate_cards SET updated_at=datetime('now'),
         last_error=$(sqlq "token unreadable here; root retire failed: ${err:-rc=$rc}") WHERE id=${cid};" >/dev/null 2>&1 || true
  done
  _task_store_audit_log "gate card retire" "error" 1 -- "task=$ident" "mode=$mode" \
    "path=privileged-retire" "cards=$*" "detail=root retire failed (${err:-rc=$rc}); card left live, not orphaned" || true
  warn "$ident: its gate card went out on another seat's bot and the root-side retire failed (${err:-rc=$rc}) — it is still showing in the owner's chat."
  return 0
}

# DIVE-9345: `5dive _gate_card_retire` — internal, root-only, reached by a
# standard seat through its exact-path NOPASSWD line. stdin: ident, mode
# (die|settle), why. It edits nothing a seat names: the messages come from the
# gate's own gate_cards rows, the receipt text from the task row. A seat may
# retire a gate's cards once the gate is closed, or while it is open only if it
# filed it (the re-file path retires the old card before writing the new gate).
# `settle` needs a human answer on the row and takes the answerer from the row.
cmd_gate_card_retire_delegated() {
  _gate_is_root || fail "$E_PERMISSION" "_gate_card_retire is a privileged internal primitive (reachable only through the exact-path NOPASSWD grant)."
  [[ $# -eq 0 ]] || fail "$E_USAGE" "_gate_card_retire takes no arguments (the request is read from stdin, the seat from the sudo caller)."
  local ruid="${SUDO_UID:-}" seat ident="" mode="" why=""
  [[ "$ruid" =~ ^[0-9]+$ && "$ruid" != 0 ]] \
    || fail "$E_AUTH_REQUIRED" "_gate_card_retire requires sudo from an agent seat."
  seat=$(_gate_uid_to_agent "$ruid")
  [[ -n "$seat" ]] || fail "$E_AUTH_REQUIRED" "_gate_card_retire caller uid ${ruid} is not an agent seat."
  IFS= read -r ident || true
  IFS= read -r mode || true
  IFS= read -r why || true
  [[ "$ident" =~ ^[A-Za-z]+-[0-9]+$ ]] || fail "$E_VALIDATION" "_gate_card_retire: expected a task ident on stdin."
  [[ "$mode" == "die" || "$mode" == "settle" ]] || fail "$E_VALIDATION" "_gate_card_retire: mode must be die or settle."
  # The reason is shown in the owner's chat on a struck card: printable, short.
  why="${why//[^[:print:]]/}"; why="${why:0:160}"
  ident="${ident^^}"
  tasks_db_init
  local row
  row=$(db "SELECT CASE WHEN need_type IS NOT NULL AND need_answered_at IS NULL
                          AND status NOT IN ('done','cancelled') THEN 1 ELSE 0 END||x'1f'||
                   COALESCE(NULLIF(gate_filed_by,''),NULLIF(created_by,''),assignee,'')||x'1f'||
                   COALESCE(need_answered_by,'')
            FROM tasks WHERE ident=$(sqlq "$ident") LIMIT 1;" 2>/dev/null) || row=""
  [[ -n "$row" ]] || fail "$E_NOT_FOUND" "no task $ident."
  local open filer by
  IFS=$'\x1f' read -r open filer by <<<"$row"
  if [[ "$open" == "1" && "$filer" != "$seat" ]]; then
    _task_store_audit_log "gate card retire" refused 1 -- "task=$ident" "seat=$seat" "detail=gate still open and filed by ${filer:-nobody on record}" || true
    fail "$E_PERMISSION" "$ident's gate is still open and was filed by ${filer:-nobody on record}, not ${seat}: its card stays."
  fi
  if [[ "$mode" == "settle" ]]; then
    [[ "$by" == human:* ]] || fail "$E_CONFLICT" "$ident carries no human answer, so its card cannot become a receipt."
  else
    by=""
  fi
  _task_gate_card_apply "$ident" "$mode" "${why:-gate closed}" "$by"
  printf 'retired %s\n' "$ident"
}

_task_gate_retire_buttons_legacy() { # <ident> <why>
  local ident="$1" why="${2:-gate closed}"
  local _dry=0
  [[ -n "${FIVEDIVE_NOTIFY_DRYRUN:-}" && "${FIVEDIVE_NOTIFY_DRYRUN}" != "0" ]] && _dry=1
  if ! _task_human_send_allowed && (( ! _dry )); then
    return 0
  fi
  local rows; rows=$(_task_gate_deliveries "$ident") || return 0
  [[ -n "$rows" ]] || return 0
  local chat mid via token resp ok desc result
  while IFS=$'\t' read -r chat mid via; do
    [[ -n "$chat" && -n "$mid" ]] || continue
    token=$(_task_gate_bot_token "$via")
    if [[ -z "$token" ]]; then
      # Name the miss. A retirement that cannot resolve the delivering bot leaves
      # a tappable button behind, which is the defect — so it is a row, not a
      # shrug. (Reachable when the delivering agent was torn down after filing.)
      _task_store_audit_log "gate button retire" "error" 1 -- \
        "task=$ident" "chat=$chat" "message_id=$mid" "via=${via:-none}" \
        "detail=no bot token for delivering agent; button left live" || true
      continue
    fi
    resp=$(_mirror_edit_markup "$token" "$chat" "$mid") || resp="${resp:-}"
    ok=$(jq -r '.ok // false' <<<"$resp" 2>/dev/null) || ok=false
    desc=$(jq -r '.description // empty' <<<"$resp" 2>/dev/null) || desc=""
    result=error
    if [[ "$ok" == "true" ]]; then
      result=ok; desc="keyboard removed"
    elif [[ "$desc" == *"not modified"* || "$desc" == *"message to edit not found"* ]]; then
      # Already un-tappable — the end state we wanted, reached without us.
      result=ok
    fi
    _task_store_audit_log "gate button retire" "$result" \
      "$([[ "$result" == "ok" ]] && echo 0 || echo 1)" -- \
      "task=$ident" "chat=$chat" "message_id=$mid" "via=${via:-none}" \
      "why=$why" "detail=${desc:-unconfirmed Bot API edit}" || true
    [[ "$result" == "ok" ]] || warn "$ident: could not retire the gate button on message $mid in chat $chat (${desc:-unknown}) — a settled gate may still show a live approve button there."
  done <<<"$rows"
  return 0
}

# DIVE-1506 — fail-closed guard: a gate alert (task_need_notify) or an /inbox digest
# (_task_inbox_send) may reach the PAIRED HUMAN only from the canonical PROD task DB. This is a
# POSITIVE ALLOWLIST, not a fixture blocklist — a rotted blocklist is exactly how DIVE-1500's guard
# missed the gate-notify + /inbox legs and let an isolated e2e's `task need` DM real fixture gates
# (dive1-4) to lodar. Every human-facing send now refuses unless the active TASKS_DB resolves to the
# prod path (operator-overridable via FIVEDIVE_PROD_TASKS_DB); an explicit test/e2e opt-out also
# refuses (belt-and-suspenders for a harness that forgets to repoint TASKS_DB). Returns 0=allow,1=refuse.
_task_prod_tasks_db() { printf '%s' "${FIVEDIVE_PROD_TASKS_DB:-/var/lib/5dive/tasks/tasks.db}"; }
_task_human_send_allowed() {
  # Explicit test/e2e markers force refuse regardless of path (covers COUNCIL_MOCK e2es etc.).
  [[ -n "${FIVEDIVE_NO_HUMAN_SEND:-}" || -n "${COUNCIL_MOCK:-}" || -n "${FIVEDIVE_E2E:-}" || -n "${FIVEDIVE_TEST:-}" ]] && return 1
  local active prod ra rp
  active="${TASKS_DB:-${STATE_DIR:-/var/lib/5dive}/tasks/tasks.db}"
  prod="$(_task_prod_tasks_db)"
  ra="$(readlink -f "$active" 2>/dev/null || printf '%s' "$active")"
  rp="$(readlink -f "$prod" 2>/dev/null || printf '%s' "$prod")"
  [[ -n "$ra" && "$ra" == "$rp" ]]
}

# DIVE-3077 — the same fail-closed store-identity idea, applied to the board WRITE
# path. On 2026-08-09 the prod board read 128 open rows of which 98 were test
# fixtures filed that same day by three agents (`prose A`-`prose E`, `stamp arm
# C/D/E`), burying a 27-row real backlog. The cost was not the count, it was
# occlusion: a backlog you cannot read is one you cannot triage.
#
# WHY THIS IS NOT `! _task_human_send_allowed`, which is the obvious edit and is
# wrong. That predicate refuses on EITHER a marker OR a non-prod store, because a
# human send from a fixture store is never wanted. A board WRITE from a fixture
# store into that fixture's OWN throwaway DB is the normal, correct case — it is
# what nearly every harness in the corpus does. Inverting the send predicate here
# would refuse all of them. The write rail cares about exactly one combination:
# a run that has DECLARED itself a test, writing to the REAL production store.
#
#   refuse  <=>  (a test/harness marker is set)  AND  (the active TASKS_DB is the
#                                                      real prod board)
#
# WHY THE PROD PATH HERE IGNORES FIVEDIVE_PROD_TASKS_DB, which is the one real
# asymmetry with the send predicate and is deliberate. That variable exists so a
# harness can DECLARE its own fixture store to be "prod" and exercise the send
# predicate's allowed arm — 29 harnesses in the corpus do exactly that. A fence
# that lets the caller redefine the thing it is protecting is fail-open by
# construction, and honouring it here would refuse those 29 harnesses' own writes
# to their own throwaway stores. The defect this closes was 98 fixture rows landing
# on ONE file, so this fence names that file.
#
# THE SEAM, and why it is a SECOND variable rather than reusing the one above.
# tests/task_board_write_fence_unit.sh must drive `task add` end to end against
# "the prod board" to grade that the fence is WIRED and not merely correct. With
# no seam its only option is to point TASKS_DB at the real board — and the arm
# that grades "the fence refuses" then WRITES A REAL FIXTURE ROW the moment the
# fence regresses. That is not hypothetical: it happened during this ticket's own
# mutation testing and put DIVE-3082/3083/3084 on the live board. A guard whose
# test reproduces, on its failure path, the exact defect the guard exists to
# prevent is worse than no test. FIVEDIVE_FENCE_PROD_DB is set by that harness and
# by nothing else; unset, this resolves to the real board, which the harness
# asserts before it uses the seam.
# Returns 0=allow, 1=refuse.
_task_real_prod_tasks_db() { printf '%s' "${FIVEDIVE_FENCE_PROD_DB:-/var/lib/5dive/tasks/tasks.db}"; }
_task_board_write_allowed() {
  [[ -n "${FIVEDIVE_HARNESS:-}" || -n "${FIVEDIVE_NO_HUMAN_SEND:-}" \
     || -n "${COUNCIL_MOCK:-}" || -n "${FIVEDIVE_E2E:-}" \
     || -n "${FIVEDIVE_TEST:-}" ]] || return 0
  local active prod ra rp
  active="${TASKS_DB:-${STATE_DIR:-/var/lib/5dive}/tasks/tasks.db}"
  prod="$(_task_real_prod_tasks_db)"
  ra="$(readlink -f "$active" 2>/dev/null || printf '%s' "$active")"
  rp="$(readlink -f "$prod" 2>/dev/null || printf '%s' "$prod")"
  [[ -n "$ra" && "$ra" == "$rp" ]] && return 1
  return 0
}

# DIVE-2010: fence a task-store-driven audit_log call on STORE IDENTITY, reusing
# the exact primitive _task_gate_delivery_log (DIVE-1968) already trusts for the
# same risk shape — a row built from live TASKS_DB state (a task ident, a filer,
# a gate type) written by a fixture store is a real-looking row with a fixture
# ident landing in the real fleet audit log. Measured on this box: a 41-suite
# run wrote 6 such rows via "task need unnotified" alone (fixture idents
# DIVE-1..4, filer=dev); re-sweeping tests/task_*unit.sh + tests/gate_*unit.sh
# after fixing that site found 2 MORE live call sites doing the same thing
# ("task set-body", "task.merge-gate-unverified") before they were routed
# through this wrapper too. Other unconditional task-store call sites remain
# (tracked in DIVE-2045) — untested is not the same claim as leak-free.
# Withholding is announced ONCE per process — a silent fence is the same
# fail-open shape as no fence (DIVE-1968 assertion 2).
# DIVE-2799: the evidence form was ALREADY named — in the wrong place.
#
# DIVE-2412 named it in `tasks.human_evidence`, which is the right fact in a
# column that cannot answer the question this row asks. That column is ONE cell on
# ONE mutable row: a re-answer overwrites it, `_gate_archive_and_clear_sql` clears
# it when the gate retires, and it is not a history at all — so "grep separates the
# evidence forms ACROSS HISTORY" (DIVE-2799 acceptance clause 3) is unanswerable
# from it, for every gate that has since been retired or re-answered. The
# append-only audit log is the only sink with that property, and it carried the
# per-form BOOLEANS but never the form's NAME.
#
# WHY THE BOOLEANS ARE NOT ALREADY THE ANSWER, which is the substance and not a
# style preference. A reader asking "which form cleared this?" had to AND together
# `nonce_valid`/`sudo_nonagent`/`channel_session`/`cs_ok`/`cp_ok` — a DIFFERENT
# subset at each of the two audit sites, and a subset that has grown over time.
# That makes the answer PATH-DEPENDENT: a sweep keyed on a field under-counts by
# exactly the paths that log a different arg set, and a query against a field that
# did not exist yet returns a confident zero. Both failures happened inside this
# very row's own measurement (main's five, then olivia's 37-as-a-floor).
#
# THIS FUNCTION IS EXTRACTED FROM the DIVE-2412 inline block at the write site,
# not written beside it. Two vocabularies for one fact is the DIVE-2777 shape this
# ticket explicitly warns about — a class fixed at the call sites someone happened
# to be looking at. The token spelling is therefore UNCHANGED and load-bearing:
# `nonce`, `sudo-uid`, `channel-session`, `channel-chat`, `lead`, `+`-joined in
# this order, `none` when empty. The column and the log now say the same word for
# the same thing, so a historical sweep can join them.
#
# THE VALUE IS EXACT-MATCHABLE ON PURPOSE. In the JSON audit log each arg is its
# own array element, so `grep '"evidence=nonce"'` — WITH the closing quote —
# selects the sole-nonce class and does NOT prefix-match
# `evidence=nonce+channel-session`. Never reorder the tokens or vary the
# separator: a historical sweep compares string literals across months of rows.
#
# WHAT THIS DOES **NOT** BUY, stated here because the field name invites the
# stronger reading. It does not separate a relayed human tap from a
# filer-presented nonce. It cannot: the deployed Telegram plugin's tap sends
# `--human --human-proof=<nonce>` and nothing else, so the two are byte-identical
# AT THE INPUT and no CLI-side field can tell them apart. What it buys is that the
# nonce-only class stops being a reconstruction and becomes a fact the row states
# about itself — which is what makes the population countable and a floor legible
# AS a floor.
_gate_evidence_form() { # <nonce> <sudo_uid> <channel_session> <channel_chat> <lead> [<drop_link>] [<owner_pull>] [<owner_app>]
  local out=""
  if [[ "${1:-0}" == "1" ]]; then out+="${out:++}nonce"; fi
  if [[ "${2:-0}" == "1" ]]; then out+="${out:++}sudo-uid"; fi
  if [[ "${3:-0}" == "1" ]]; then out+="${out:++}channel-session"; fi
  if [[ "${4:-0}" == "1" ]]; then out+="${out:++}channel-chat"; fi
  if [[ "${5:-0}" == "1" ]]; then out+="${out:++}lead"; fi
  # DIVE-5319: the redeemed one-time drop link (_gate_drop_link_ok).
  if [[ "${6:-0}" == "1" ]]; then out+="${out:++}drop-link"; fi
  # DIVE-7186: the owner's secret pulled from 5dive.app (_gate_owner_pull_ok).
  if [[ "${7:-0}" == "1" ]]; then out+="${out:++}owner-pull"; fi
  # DIVE-10673: the owner's answer from 5dive.app (_gate_owner_answer_ok).
  if [[ "${8:-0}" == "1" ]]; then out+="${out:++}owner-app"; fi
  printf '%s' "${out:-none}"
}

# DIVE-2799: the one discriminator that IS available CLI-side — is the caller
# answering a gate IT filed? `gate_filed_by` is written in the same transaction
# as the gate, so the filer of record is not the caller's to choose at answer
# time. `filer_answered=1` does not mean a forge (a legitimate relayed tap runs
# under the paired agent's own uid and will read 1 too); `filer_answered=0`
# means the answer came from a DIFFERENT principal than the one holding the
# minted proof, which is the strictly narrower and more exonerating case. Recorded
# because it is the only field on this rail that can ever exonerate, and a control
# that cannot exonerate is as broken as one that cannot convict.
# Falls back to `unknown` on a pre-DIVE-1958 row with gate_filed_by NULL — never
# to `0`, which would read as a positive finding it has not measured.
_gate_filer_answered() { # <task id> <caller os user>
  local _f; _f=$(db "SELECT COALESCE(gate_filed_by,'') FROM tasks WHERE id=${1};")
  if [[ -z "$_f" ]]; then printf 'unknown'; return; fi
  if [[ "${2#agent-}" == "$_f" ]]; then printf '1'; else printf '0'; fi
}

_TASK_STORE_AUDIT_FENCED=""
_task_store_audit_log() { # <cmd> <result> <code> -- <args...>
  if _task_human_send_allowed; then
    audit_log "$@"
  elif [[ -z "${_TASK_STORE_AUDIT_FENCED:-}" ]]; then
    _TASK_STORE_AUDIT_FENCED=1
    warn "task audit telemetry withheld: TASKS_DB is not the production store, so this row is NOT written to the fleet audit log (DIVE-2010)."
  fi
  return 0
}

TASK_SEND_DELIVERED=0
TASK_SEND_MESSAGE_IDS=""
TASK_SEND_FAILED=0
# DIVE-4413: WHERE the send actually landed, as "<chat>" or "<chat>:<thread>",
# comma-joined when a fan-out hits several targets. The delivery LOG has carried
# this since DIVE-1490 (_task_gate_delivery_log records MIRROR_POST_CHAT), but a
# log the filer never opens is not an answer to "who did you just page?" — the
# customer report that opened this row is a founder who filed a gate, read
# `OK — DIVE-501 needs a human (decision, tier 2)`, and had no way to learn the
# ping went to a forum's General topic. Same value, surfaced on the terminal.
# A GLOBAL for the same reason TASK_CH_* is one: the send path must never be
# called in a command substitution, and a subshell would drop this with it.
TASK_SEND_TARGETS=""

_task_post_owner_target() { # <token> <chat> <thread> <text> <access> <markup> <task_ids> [text_plain]
  local token="$1" chat="$2" thread="$3" text="$4" access_file="$5" reply_markup="$6" task_ids="$7" text_plain="${8:-}"
  _mirror_post "$token" "$chat" "$thread" "$text" "$access_file" "$reply_markup" "$text_plain"
  if [[ "${MIRROR_POST_DELIVERED:-0}" == "1" ]]; then
    TASK_SEND_DELIVERED=1
    [[ -n "${MIRROR_POST_MESSAGE_ID:-}" ]] \
      && TASK_SEND_MESSAGE_IDS+="${TASK_SEND_MESSAGE_IDS:+,}${MIRROR_POST_MESSAGE_ID}"
    # DIVE-4413: MIRROR_POST_CHAT, not "$chat" — _mirror_post follows a
    # supergroup migration, so the chat the message reached is not always the
    # chat we aimed at, and reporting the aim would be reporting a guess.
    TASK_SEND_TARGETS+="${TASK_SEND_TARGETS:+,}${MIRROR_POST_CHAT:-$chat}${thread:+:${thread}}"
    if [[ -n "$task_ids" ]]; then
      _task_gate_delivery_log ok "$task_ids" "${MIRROR_POST_CHAT:-$chat}" "${MIRROR_POST_MESSAGE_ID:-}" "confirmed Bot API send"
    fi
  else
    TASK_SEND_FAILED=1
    if [[ -n "$task_ids" ]]; then
      _task_gate_delivery_log error "$task_ids" "${MIRROR_POST_CHAT:-$chat}" "" "${MIRROR_POST_ERROR:-unconfirmed Bot API send}"
    fi
  fi
}

_task_send_owner_groups() { # <token> <access> <text> <markup> <task_ids> [exclude_chat] [text_plain]
  local token="$1" access_file="$2" text="$3" reply_markup="$4" task_ids="$5" exclude_chat="${6:-}" text_plain="${7:-}"
  local groups n i g_chat g_thread
  groups=$(jq -c '(.groups // {}) | to_entries' "$access_file" 2>/dev/null) || groups="[]"
  n=$(jq 'length' <<<"$groups" 2>/dev/null) || n=0
  n=${n:-0}
  for (( i=0; i<n; i++ )); do
    g_chat=$(jq -r ".[$i].key" <<<"$groups" 2>/dev/null) || continue
    g_thread=$(jq -r ".[$i].value.message_thread_id // \"\"" <<<"$groups" 2>/dev/null) || g_thread=""
    [[ -n "$g_chat" && "$g_chat" != "$exclude_chat" ]] || continue
    _task_post_owner_target "$token" "$g_chat" "$g_thread" "$text" "$access_file" "$reply_markup" "$task_ids" "$text_plain"
  done
}

_task_stamp_confirmed_delivery() { # <comma-separated numeric task ids>
  local task_ids="$1"
  [[ "${TASK_SEND_DELIVERED:-0}" == "1" && "$task_ids" =~ ^[0-9]+(,[0-9]+)*$ ]] || return 0
  # DIVE-4911: a confirmed send also retires the re-nag's negative receipt, on
  # every path (file-time, re-nag, privileged re-send), so an undelivered gate
  # stops reading as undelivered the moment ANY route reaches the person.
  db "UPDATE tasks SET gate_pinged_at=datetime('now'),
             gate_renag_failed_at=NULL, gate_renag_failed_via=NULL
      WHERE id IN (${task_ids}) AND need_type IS NOT NULL AND need_answered_at IS NULL;" 2>/dev/null || true
}

# DIVE-8803: may a GROUP named by last-human-chat.json take an owner send?
# The telegram plugin moves that pointer on every accepted human message, in a
# DM or an allowlisted group, from ANY member of the group, owner or not. So on a
# box where the owner added their agent to a group with other people, the last
# word from anyone there carried the owner's gate (and its buttons) into a room
# the other members read; seen 2026-11-19, a client's question for her owner
# posted to the group she sat in. Observed traffic is not a destination. A group
# is the owner's room only when access.json SAYS so, by binding it to a topic
# (`agent config telegram.home-channel`, a forum seat), or when there is no
# owner DM to send to at all (a group-only bot, where the group is all there is).
# Otherwise the pointer is ignored and the send takes the DM path below.
_task_owner_pointer_group_ok() { # <access_file> <chat>
  jq -e --arg c "$2" '
    ((.groups // {}) | has($c))
    and ( ((.groups[$c].message_thread_id // "") | tostring | (. != "" and . != "null"))
          or (((.allowFrom // []) | length) == 0) )' "$1" >/dev/null 2>&1
}

# DIVE-4413: describe, in the filer's words, where a LEGACY (registry-empty)
# gate send will fan out to. Read off the same access.json the send path walks,
# in the same order, so the preview and the delivery cannot drift into
# disagreement — the one failure mode a second copy of the routing rules would
# introduce. Pointer first (the branch that actually decides on a live box),
# then the DM allowlist, then the bound groups. Prints nothing when there is
# nothing to describe; never fails (a caller uses it to WARN, and a warning that
# can kill `task need` under set -e is worse than no warning).
_task_legacy_owner_destinations() { # <access_file>
  local access_file="${1:-}" out="" ptr_file p_chat p_thread dms chat groups n i g_chat g_thread
  [[ -r "$access_file" ]] || return 0
  ptr_file="${access_file%/*}/last-human-chat.json"
  if [[ -r "$ptr_file" ]]; then
    p_chat=$(jq -r '.chatId // empty' "$ptr_file" 2>/dev/null) || p_chat=""
    p_thread=$(jq -r '.messageThreadId // empty' "$ptr_file" 2>/dev/null) || p_thread=""
    if [[ -n "$p_chat" ]] && { jq -e --arg c "$p_chat" '(.allowFrom // []) | index($c) != null' "$access_file" >/dev/null 2>&1 \
         || _task_owner_pointer_group_ok "$access_file" "$p_chat"; }; then
      if [[ -z "$p_thread" ]]; then
        p_thread=$(jq -r --arg c "$p_chat" '(.groups[$c].message_thread_id // "") | tostring' "$access_file" 2>/dev/null) || p_thread=""
        [[ "$p_thread" == "null" ]] && p_thread=""
      fi
      printf 'chat %s%s (last chat this bot was talked to in)' "$p_chat" "${p_thread:+, topic ${p_thread}}"
      return 0
    fi
  fi
  dms=$(jq -r '(.allowFrom // [])[]' "$access_file" 2>/dev/null) || dms=""
  while IFS= read -r chat; do
    [[ -n "$chat" ]] || continue
    out+="${out:+, }DM ${chat}"
  done <<<"$dms"
  groups=$(jq -c '(.groups // {}) | to_entries' "$access_file" 2>/dev/null) || groups="[]"
  n=$(jq 'length' <<<"$groups" 2>/dev/null) || n=0
  for (( i=0; i<${n:-0}; i++ )); do
    g_chat=$(jq -r ".[$i].key" <<<"$groups" 2>/dev/null) || continue
    g_thread=$(jq -r ".[$i].value.message_thread_id // \"\"" <<<"$groups" 2>/dev/null) || g_thread=""
    [[ -n "$g_chat" ]] || continue
    # Naming the ABSENCE of a topic is the payload, not a detail: "group X" and
    # "group X, topic 200" are the two outcomes the customer could not tell
    # apart, and the untopiced one is the wrong room.
    out+="${out:+, }group ${g_chat}${g_thread:+, topic ${g_thread}}"
    [[ -n "$g_thread" ]] || out+=" (no topic bound — lands in General)"
  done
  printf '%s' "$out"
  return 0
}

# DIVE-4413: render TASK_SEND_TARGETS (what a send ACTUALLY reached) as prose.
# Kept apart from the preview above because they answer different questions and
# a caller must not be able to confuse a plan with a receipt.
_task_send_targets_note() {
  local t out="" IFS=','
  [[ -n "${TASK_SEND_TARGETS:-}" ]] || return 0
  for t in $TASK_SEND_TARGETS; do
    [[ -n "$t" ]] || continue
    if [[ "$t" == *:* ]]; then out+="${out:+, }chat ${t%%:*}, topic ${t#*:}"
    else out+="${out:+, }chat ${t} (no topic)"; fi
  done
  unset IFS
  printf '%s' "$out"
  return 0
}

# _task_send_owner — send ONE message ($1, optional reply_markup $2, optional
# comma-separated task row ids $3) to the
# paired human, using the channel resolved by _task_owner_channel. Routing
# (DIVE-259, Mark): follow the conversation — if the telegram plugin recorded
# where the human last talked to this agent (last-human-chat.json beside
# access.json), the alert and its tap buttons go THERE, but only when that
# chat is still allowlisted in access.json (a stale or hand-edited pointer
# must never widen the audience), and for a group only when it is the
# owner's room (_task_owner_pointer_group_ok, DIVE-8803). No pointer = legacy flow: human DMs first (allowFrom — exactly the users who /started
# the bot), then the agent's bound forum topic(s) so nothing is silently
# lost. A Bot API {ok:true} is required before task ids are stamped delivered;
# failures are logged loudly and retry against an allowed group topic. Always
# returns 0 (best-effort); TASK_SEND_DELIVERED exposes the receipt to callers.
_task_send_owner() {
  # DIVE-4412: $4 is the keyboard-less variant of $1 (see _mirror_post) — carried
  # through untouched so the Bot-API-rejected-keyboard retry is the one that uses it.
  local text="$1" reply_markup="${2:-}" task_ids="${3:-}" text_plain="${4:-}"
  local token="$TASK_CH_TOKEN" access_file="$TASK_CH_ACCESS"
  TASK_SEND_DELIVERED=0 TASK_SEND_MESSAGE_IDS="" TASK_SEND_FAILED=0 TASK_SEND_TARGETS="" TASK_SEND_NO_TARGET=0
  # DIVE-1506: fail-closed chokepoint. EVERY real human-facing task send (gate-notify + /inbox
  # digest) funnels here. Refuse unless the active task DB is the prod DB — an isolated e2e/fixture
  # DB (council_gate_e2e's `task need`, a replayed fixture digest) must never reach a paired human.
  # Leaves DELIVERED=0/FAILED=1 so callers' existing not-delivered fail-closed handling takes over.
  # Stub-based unit tests override _task_send_owner, so this never fires under a mocked send.
  if ! _task_human_send_allowed; then
    TASK_SEND_FAILED=1
    warn "refused a human task-send — the active task DB is not the prod DB; set FIVEDIVE_PROD_TASKS_DB if this IS prod"
    return 0
  fi
  # DIVE-7558: on a local-only box the owner reads the office chat, not
  # Telegram; a gate notice goes there and never to api.telegram.org. A notice
  # the chat did not take is a failed send (the caller's not-delivered handling
  # runs), never a fallback to Telegram.
  if local_only_on; then
    if local_chat_notice "" "$(local_chat_plain "${text_plain:-$text}")"; then
      TASK_SEND_DELIVERED=1 TASK_SEND_TARGETS="office-chat"
    else
      TASK_SEND_FAILED=1
      warn "local-only: the office chat did not take the notice (sudo 5dive local status)"
    fi
    return 0
  fi

  local ptr_file="${access_file%/*}/last-human-chat.json"
  if [[ -r "$ptr_file" ]]; then
    local p_chat p_thread
    p_chat=$(jq -r '.chatId // empty' "$ptr_file" 2>/dev/null) || p_chat=""
    p_thread=$(jq -r '.messageThreadId // empty' "$ptr_file" 2>/dev/null) || p_thread=""
    if [[ -n "$p_chat" ]]; then
      if jq -e --arg c "$p_chat" '(.allowFrom // []) | index($c) != null' "$access_file" >/dev/null 2>&1; then
        _task_post_owner_target "$token" "$p_chat" "" "$text" "$access_file" "$reply_markup" "$task_ids" "$text_plain"
        [[ "$TASK_SEND_DELIVERED" == "1" ]] || _task_send_owner_groups "$token" "$access_file" "$text" "$reply_markup" "$task_ids" "" "$text_plain"
        _task_stamp_confirmed_delivery "$task_ids"
        return 0
      fi
      if _task_owner_pointer_group_ok "$access_file" "$p_chat"; then
        # DIVE-4413: a NULL messageThreadId in the pointer is not a vote for
        # "General". The pointer is written by the telegram plugin from inbound
        # traffic and predates forum topics, so a three-month-old pointer names
        # the group with no topic while access.json binds that same group to a
        # topic. Measured on teal-fox 2026-09-13: claude-swan's pointer
        # {chatId:-1003797470983, messageThreadId:null} (written 2026-06-22) beat
        # groups["-1003797470983"].message_thread_id=200, so DIVE-501's gate
        # (message 4308) landed in the supergroup's General topic — the "wrong
        # room" in the customer report. access.json is operator-declared state and
        # the pointer is observed state; where they disagree about the TOPIC of a
        # chat both already name, the declaration wins. This narrows the audience
        # (a topic is a subset of the group), so it cannot widen delivery — the
        # invariant the pointer arm above is written around.
        if [[ -z "$p_thread" ]]; then
          p_thread=$(jq -r --arg c "$p_chat" '(.groups[$c].message_thread_id // "") | tostring' "$access_file" 2>/dev/null) || p_thread=""
          [[ "$p_thread" == "null" ]] && p_thread=""
        fi
        _task_post_owner_target "$token" "$p_chat" "$p_thread" "$text" "$access_file" "$reply_markup" "$task_ids" "$text_plain"
        [[ "$TASK_SEND_DELIVERED" == "1" ]] || _task_send_owner_groups "$token" "$access_file" "$text" "$reply_markup" "$task_ids" "$p_chat" "$text_plain"
        _task_stamp_confirmed_delivery "$task_ids"
        return 0
      fi
      # Pointer references a chat that is no longer allowed, or a group that is
      # not the owner's room (DIVE-8803) — ignore it.
    fi
  fi

  local dms attempted=0 chat
  dms=$(jq -r '(.allowFrom // [])[]' "$access_file" 2>/dev/null) || dms=""
  if [[ -n "$dms" ]]; then
    while IFS= read -r chat; do
      [[ -n "$chat" ]] || continue
      _task_post_owner_target "$token" "$chat" "" "$text" "$access_file" "$reply_markup" "$task_ids" "$text_plain"
      attempted=1
    done <<<"$dms"
  fi
  # No DM target, or at least one DM rejected: post once per configured group so
  # the alert lands somewhere visible. A partial DM failure still falls back —
  # every allowlisted owner should have a recovery surface.
  if (( ! attempted )) || [[ "$TASK_SEND_FAILED" == "1" ]]; then
    _task_send_owner_groups "$token" "$access_file" "$text" "$reply_markup" "$task_ids" "" "$text_plain"
  fi
  if (( ! attempted )) && [[ "$TASK_SEND_DELIVERED" != "1" && -n "$task_ids" ]]; then
    TASK_SEND_FAILED=1
    # DIVE-6760: THIS bot reaches nobody, which says nothing about another bot.
    # The file-time gate send reads it to try the gate notifier's bot at once.
    TASK_SEND_NO_TARGET=1
    _task_gate_delivery_log error "$task_ids" "" "" "no allowlisted DM or deliverable group topic"
  fi
  _task_stamp_confirmed_delivery "$task_ids"
  return 0
}

# _task_send_gate_owner — DIVE-3342. The send path for a GATE, as distinct from
# the informational sends (digest, close-notify, escalation ping) that keep using
# _task_send_owner above. A gate has an owner; a digest does not.
#
# The rule this enforces, and it is the whole ticket: **a gate is delivered to the
# person who may CLEAR it, or it is not delivered to a person at all.** No pointer
# from bot traffic may redirect it, and an unresolved recipient does NOT fan out to
# every id in allowFrom — it stays on the agent rail with the reason recorded, and
# the caller's existing not-delivered handling takes over unchanged (the receipt is
# left unstamped, so the row keeps re-nagging and the agent rail keeps escalating).
#
# Three-state by construction:
#   registry empty  -> delegate to _task_send_owner. Every host today has one
#                      paired human, where the pointer and the fan-out both
#                      resolve to that person and nothing misroutes; changing
#                      their delivery would be a regression dressed as a fix.
#   resolved + on this bot -> send to exactly that chat. Nothing else is tried:
#                      not the pointer, not the other allowFrom ids, not the
#                      groups (a forum topic is multi-member, so falling back to
#                      one is the same wrong-audience defect the ticket reports).
#   resolved + NOT on this bot, or unresolved -> refuse, log why, stay on the rail.
#
# The allowFrom check is the invariant that keeps a `humans` row an IDENTITY rather
# than a GRANT: the registry may NARROW a gate's audience, never widen it. Same
# posture the pointer arm above already takes ("a stale or hand-edited pointer must
# never widen the audience") — applied to the registry, which is likewise written
# by a human editing state rather than by the person proving they can be reached.
# Always returns 0; TASK_SEND_DELIVERED / TASK_SEND_FAILED carry the outcome.
_task_send_gate_owner() {
  # DIVE-4412: $5 is the keyboard-less variant of $1 (see _mirror_post).
  local text="$1" reply_markup="${2:-}" task_ids="${3:-}" owner_override="${4:-}" text_plain="${5:-}"
  if ! _human_registry_active; then
    _task_send_owner "$text" "$reply_markup" "$task_ids" "$text_plain"
    return 0
  fi
  TASK_SEND_DELIVERED=0 TASK_SEND_MESSAGE_IDS="" TASK_SEND_FAILED=0 TASK_SEND_TARGETS="" TASK_SEND_NO_TARGET=0
  local token="$TASK_CH_TOKEN" access_file="$TASK_CH_ACCESS"
  # DIVE-1506 fail-closed chokepoint, same as _task_send_owner: a fixture/e2e DB
  # must never reach a paired human. Checked here too because this function is a
  # second door onto the same transport, and a chokepoint with a bypass is not one.
  if ! _task_human_send_allowed; then
    TASK_SEND_FAILED=1
    warn "DIVE-1506: refused a human gate-send — active task DB (${TASKS_DB:-${STATE_DIR:-/var/lib/5dive}/tasks/tasks.db}) is not the prod DB (fail-closed; set FIVEDIVE_PROD_TASKS_DB if this IS prod)"
    return 0
  fi
  # DIVE-7558: on a local-only box the owner reads the office chat, not
  # Telegram; a gate notice goes there and never to api.telegram.org. A notice
  # the chat did not take is a failed send (the caller's not-delivered handling
  # runs), never a fallback to Telegram.
  if local_only_on; then
    if local_chat_notice "" "$(local_chat_plain "${text_plain:-$text}")"; then
      TASK_SEND_DELIVERED=1 TASK_SEND_TARGETS="office-chat"
    else
      TASK_SEND_FAILED=1
      warn "local-only: the office chat did not take the notice (sudo 5dive local status)"
    fi
    return 0
  fi

  # One send, one owner. A batch spanning several owners is refused rather than
  # split here: the text is already rendered and carries every row in the batch,
  # so "deliver it to each owner" would page each person with the others' gates.
  # Batch callers partition with _human_gate_ids_by_owner and render per owner.
  local hid="$owner_override" first=1 id owner
  [[ -n "$owner_override" ]] && task_ids=""      # a courtesy line addressed to an
                                                 # owner we already delivered to
                                                 # carries no rows of its own.
  local IFS=','
  for id in $task_ids; do
    [[ "$id" =~ ^[0-9]+$ ]] || continue
    # No command substitution: HUMAN_RECIPIENT_BASIS is why the refusal below can
    # name a reason, and a $( ) subshell would drop it.
    _human_gate_recipient "$id" >/dev/null
    owner="$HUMAN_RECIPIENT_ID"
    if (( first )); then hid="$owner"; first=0
    elif [[ "$owner" != "$hid" ]]; then
      unset IFS
      TASK_SEND_FAILED=1
      _task_gate_delivery_log error "$task_ids" "" "" \
        "batch spans more than one human owner — not delivered; re-nag per owner (DIVE-3342)" \
        "partition the batch with _human_gate_ids_by_owner and render one message per owner"
      return 0
    fi
  done
  unset IFS

  if [[ -z "$hid" ]]; then
    TASK_SEND_FAILED=1
    _task_gate_delivery_log error "$task_ids" "" "" \
      "no human owns this gate's clearers (${HUMAN_RECIPIENT_BASIS:-unresolved}) — held on the agent rail, NOT broadcast to the allowlist (DIVE-3342)" \
      "name the person: sudo 5dive human link <human> --agent=<the gate's reviewer or filer>"
    return 0
  fi

  local chat; chat=$(_human_transport_id "$hid" telegram)
  if [[ -z "$chat" ]]; then
    TASK_SEND_FAILED=1
    _task_gate_delivery_log error "$task_ids" "" "" \
      "gate owner ${hid} has no telegram id on record — held on the agent rail (DIVE-3342)" \
      "sudo 5dive human add ${hid} --telegram=<chat id>"
    return 0
  fi
  # The narrowing invariant: on record is not the same as reachable on THIS bot.
  if ! jq -e --arg c "$chat" '(.allowFrom // []) | index($c) != null' "$access_file" >/dev/null 2>&1; then
    TASK_SEND_FAILED=1 TASK_SEND_NO_TARGET=1   # DIVE-6760: another bot may reach them
    _task_gate_delivery_log error "$task_ids" "" "" \
      "gate owner ${hid} is not paired to this bot (chat ${chat} absent from access.json allowFrom) — held on the agent rail rather than sent to whoever is (DIVE-3342)" \
      "have ${hid} /start this agent's bot, or route the gate to an agent ${hid} owns"
    return 0
  fi
  _task_post_owner_target "$token" "$chat" "" "$text" "$access_file" "$reply_markup" "$task_ids" "$text_plain"
  # Remembered so a follow-on courtesy line ("…and 3 more gates") goes to the SAME
  # person instead of resolving from nothing and fanning out.
  [[ "$TASK_SEND_DELIVERED" == "1" ]] && TASK_GATE_LAST_OWNER="$hid"
  _task_stamp_confirmed_delivery "$task_ids"
  return 0
}

# _task_stamp_human_owner <ident|numeric id> — DIVE-3342. Resolve and record the
# person this gate belongs to. No-op when the registry is unused (nothing to
# resolve, and a NULL there keeps every existing row exactly as it reads today) or
# when the row already names one.
_task_stamp_human_owner() {
  local key="${1:-}" numid who
  [[ -n "$key" ]] || return 0
  _human_registry_active || return 0
  if [[ "$key" =~ ^[0-9]+$ ]]; then numid="$key"
  else numid=$(db "SELECT id FROM tasks WHERE ident=$(sqlq "$key");" 2>/dev/null); fi
  [[ "$numid" =~ ^[0-9]+$ ]] || return 0
  local cur; cur=$(db "SELECT COALESCE(human_owner,'') FROM tasks WHERE id=${numid};" 2>/dev/null)
  [[ -z "$cur" ]] || return 0
  who=$(_human_gate_recipient "$numid")
  [[ -n "$who" ]] || return 0
  db "UPDATE tasks SET human_owner=$(sqlq "$who") WHERE id=${numid};" 2>/dev/null || true
}

# _task_close_notify — DM the paired human a one-line ✅/⚠️ summary when a task
# is closed with --notify (used by the heartbeat nudge so autonomous queue work
# surfaces a finish line without full progress streaming). Best-effort: every
# miss returns 0 so it can't fail the status write the caller just committed.
_task_close_notify() {
  local ident="$1" verb="$2" result="$3"
  _task_owner_channel || return 0
  local text
  if [[ "$verb" == "cancel" ]]; then
    text="⚠️ [${ident}] cancelled"
  else
    text="✅ [${ident}] done"
  fi
  # Ping shows only the result's FIRST line — done-results lead with a one-line
  # summary; a full paragraph is too noisy on the owner's phone. The complete
  # result stays on the record (`task show` renders all of it).
  [[ -n "$result" ]] && text+=": ${result%%$'\n'*}"
  _task_send_owner "$text" ""
  return 0
}

# _task_tell_filer <id> <done|cancel> — DIVE-5852. Wake, ONCE, the seat that
# asked to be told when this row closed (`task add --tell-me` / `task watch`).
#
# It wakes the FILER, never the owner directly: the filer made the promise, so
# the voice and the "is it actually live yet" check stay with it (a CLI fix is
# done at merge and live only after the release and the box update).
#
# OPT-IN ONLY. A row with tell_me_by NULL returns before any write or send, so
# an unflagged close produces zero wakes and zero owner messages (lodar
# 2026-10-08: "its gonna be noisy as hell if they ping every time").
#
# One-shot by told_at: the claim is a conditional UPDATE, so a reopen and a
# second close, or two closers racing, wake nobody a second time. A send that
# FAILS releases the claim and says so on the closer's stderr, because a
# promise that silently did not arrive is the defect this exists to end.
# Best-effort: every path returns 0; the close it follows already committed.
_task_tell_filer() {
  local id="$1" verb="$2" row who ident status result closer msg errf
  [[ "$id" =~ ^[0-9]+$ ]] || return 0
  row=$(db "UPDATE tasks SET told_at=datetime('now')
              WHERE id=${id} AND tell_me_by IS NOT NULL AND told_at IS NULL
                AND status IN ('done','cancelled');
            SELECT CASE WHEN changes()=1 THEN tell_me_by ELSE '' END FROM tasks WHERE id=${id};" 2>/dev/null) || return 0
  who="${row##*$'\n'}"
  [[ -n "$who" ]] || return 0
  ident=$(db "SELECT ident FROM tasks WHERE id=${id};" 2>/dev/null)
  status=$(db "SELECT status FROM tasks WHERE id=${id};" 2>/dev/null)
  result=$(db "SELECT COALESCE(result,'') FROM tasks WHERE id=${id};" 2>/dev/null)
  result="${result//$'\n'/ }"
  (( ${#result} > 400 )) && result="${result:0:400}…"
  closer=$(task_actor 2>/dev/null)
  # DIVE-10059: the owner's AI assistant answered through the hosted tools. The
  # process runs as the API's box exec, so name the assistant, not that uid.
  local via_connector=0 _asst_label=""
  if [[ "${_TASK_CLOSE_VIA_CONNECTOR:-0}" == "1" ]]; then
    via_connector=1
    _asst_label=$(declare -F _task_assistant_record >/dev/null 2>&1 && jq -r '.label // .name // ""' <<<"$(_task_assistant_record)" 2>/dev/null || true)
    [[ -n "$_asst_label" ]] || _asst_label="The owner's AI assistant"
    closer="$_asst_label"
  fi
  if [[ "$closer" == "$who" ]]; then
    # Closing your own watched row: you are mid-turn already, so a wake into
    # your own pane would only interrupt you. The reminder rides the close.
    printf '%s\n' "note: you asked to be told when ${ident} closed (--tell-me) — you closed it yourself. Check it is live, then send your owner one plain line." >&2
    ledger_emit task.tell_filer ident="$ident" task_id="$id" actor="$closer" detail="self-close; reminder printed to ${who}" 2>/dev/null || true
    return 0
  fi
  if (( via_connector )); then
    msg="🔔 ${closer} answered ${ident}: ${result:-<none>}"
    msg+=$'\n\n'"You gave this question to the owner's AI assistant. Read the whole answer with: 5dive task show ${ident}. Then carry on with the work that needed it."
  else
  msg="🔔 ${ident} is ${status} (closed by ${closer:-?}). Result: ${result:-<none>}"
  msg+=$'\n\n'"You asked to be told (--tell-me), so you promised your owner a ping. Check it is actually LIVE (merged, released, deployed, on the box), then send your owner the result itself now, in one message: the file attached if there is one, never a grade or verification note. Not live yet: arm an 'at' timer to check again, do not file a row."
  fi
  errf=$(mktemp "${TMPDIR:-/tmp}/5dive-tell.XXXXXX" 2>/dev/null) || errf=/dev/null
  if ( _5DIVE_SYSTEM_NOTICE=1 cmd_send "$who" --from="task-engine" --message="$msg" ) >/dev/null 2>"$errf"; then
    ledger_emit task.tell_filer ident="$ident" task_id="$id" actor="$closer" detail="woke ${who} on ${status}" 2>/dev/null || true
  else
    db "UPDATE tasks SET told_at=NULL WHERE id=${id};" 2>/dev/null || true
    printf '%s\n' "warning: ${who} asked to be told when ${ident} closed (--tell-me) and the wake did not deliver: $(head -c 300 "$errf" 2>/dev/null | tr '\n' ' ')— tell them yourself: 5dive agent send ${who} \"${ident} is ${status}\"" >&2
    ledger_emit task.tell_filer ident="$ident" task_id="$id" actor="$closer" detail="FAILED to wake ${who} on ${status}" 2>/dev/null || true
  fi
  [[ "$errf" == /dev/null ]] || rm -f "$errf" 2>/dev/null
  return 0
}

# cmd_task_watch <id|DIVE-N> [--off] — DIVE-5852. The `--tell-me` of a row that
# is already filed: the calling seat is woken once when it closes. Same opt-in
# and same one-shot as the add flag. --off withdraws the caller's own watch.
cmd_task_watch() {
  tasks_db_init
  local off=0 me cur st
  local -a positional=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --off) off=1 ;;
      --)    shift; positional+=("$@"); break ;;
      -*)    fail "$E_USAGE" "unknown flag: $1" ;;
      *)     positional+=("$1") ;;
    esac
    shift
  done
  [[ ${#positional[@]} -eq 1 ]] || fail "$E_USAGE" "usage: 5dive task watch <id|TASK-N> [--off]"
  resolve_task_id "${positional[0]}"; local id="$RESOLVED_TASK_ID" ident="$RESOLVED_TASK_IDENT"
  task_actor_claim ""
  me="$ACTOR_BOARD"
  [[ -n "$me" && "$me" != "cli" ]] || fail "$E_VALIDATION" \
    "task watch needs an agent seat to wake, and this shell is not one (${ACTOR_BOARD_SOURCE:-unknown}) (DIVE-5852)"
  cur=$(db "SELECT COALESCE(tell_me_by,'') FROM tasks WHERE id=${id};")
  if (( off )); then
    [[ "$cur" == "$me" ]] || fail "$E_CONFLICT" "${ident}: no watch of yours to withdraw (watched by: ${cur:-nobody})"
    db "UPDATE tasks SET tell_me_by=NULL, told_at=NULL WHERE id=${id};"
    _task_store_audit_log "task watch" ok 0 -- ident="$ident" off=1 2>/dev/null || true
    ok "${ident}: ${me} will no longer be woken when it closes" '{ident:$id, tellMeBy:null}' --arg id "$ident"
    return 0
  fi
  st=$(db "SELECT status FROM tasks WHERE id=${id};")
  [[ "$st" == "done" || "$st" == "cancelled" ]] && fail "$E_CONFLICT" \
    "${ident} is already ${st} — there is no close left to be told about"
  # One watcher per row. Replacing another seat's watch would silently drop the
  # promise THEY made, so it is refused, not overwritten.
  [[ -z "$cur" || "$cur" == "$me" ]] || fail "$E_CONFLICT" \
    "${ident} is already watched by ${cur}; ask them to pass it on, or rely on theirs"
  db "UPDATE tasks SET tell_me_by=$(sqlq "$me"), told_at=NULL WHERE id=${id};"
  _task_store_audit_log "task watch" ok 0 -- ident="$ident" 2>/dev/null || true
  ok "${ident}: ${me} is woken once when it closes (done or cancelled)" '{ident:$id, tellMeBy:$m}' --arg id "$ident" --arg m "$me"
}

# task_need_notify — DIVE-105: the instant a human gate is filed, DM the paired
# human ONE alert so it doesn't sit unseen until someone opens the dashboard.
# Best-effort + self-gating in the shape of mirror_interagent_outbound, and
# reusing its _mirror_post send path (migration self-heal included). EVERY exit
# path returns 0: a missing token / access.json / dead Telegram call must NEVER
# block or fail the gate write (the DB UPDATE already committed before we run).
# The caller also invokes us as `... || true`, so set -e can't trip on anything
# inside either.
#
# Works whether `task need` is run directly as agent-<name> (the common path —
# task verbs need no sudo) OR via sudo: the agent is resolved the same way
# task_actor does; the token comes from the group-claude-readable connector
# file (or an inherited env var); and access.json is found by probing the
# per-type channel dirs (own file when direct, root-readable when sudo).
# _task_mint_drop_link <ident> — DIVE-5319. A one-time drop link served by THIS
# box (`5dive secret link`): https://secrets.<box>/<token>. Echoes "<url>|<ttl>"
# or nothing. It never asks 5dive's API: the value must not pass through it, and
# the api /drop/mint this used to call was never built.
# Minting is root-only, because a link is the right to write one key into a
# root-owned connector file. So it mints when this runs as root, or on an ADMIN
# seat, whose grant is `5dive *` already (root-equivalent, nothing widened). The
# tier is read from the registry, never probed with sudo: a refused `sudo -n`
# mails root (DIVE-4397: 83,898 mails on one box), and a sandboxed seat has no
# sudoers file at all. Any other seat gets nothing here, and the alert sends the
# owner to the app, whose card mints the link through the box's own root path.
_task_mint_drop_link() {
  local ident="$1" out="" url ttl me tier errf rc=0
  # DIVE-5448: every way this returns without a link is WRITTEN DOWN. On
  # divine-owl an admin seat filed a secret gate, the alert went out with no
  # link, and nothing anywhere said why: each early return below was a silent
  # `return 0`, so "not allowed to mint", "sudo refused" and "secret link
  # failed" all looked exactly like a box with no link support.
  errf=$(mktemp "${TMPDIR:-/tmp}/5dive-mint.XXXXXX" 2>/dev/null) || errf=/dev/null
  if [[ $EUID -eq 0 ]]; then
    # Our own bundle, not whatever `5dive` PATH finds: a root cron sweep runs
    # with PATH=/usr/bin:/bin, where a bare word is "command not found".
    local five; five=$(five_self_bundle 2>/dev/null) || five=5dive
    # --again (DIVE-6205): this IS the delivery, a re-sent alert included, so the
    # live-link refusal meant for an agent's second link does not apply to it.
    out=$("$five" --json secret link "$ident" --again 2>"$errf") || rc=$?
  else
    me=$(id -un 2>/dev/null)
    tier=$(agent_tier "${me#agent-}" 2>/dev/null)
    if [[ "$me" != agent-* || "$tier" != admin ]]; then
      # Not a failure: a standard seat's link is minted and sent by the root side
      # (DIVE-7128, _task_secret_send_via_root); reaching here means that path
      # was not taken, so this alert falls back to the app card or the server line.
      _task_drop_link_log none "$ident" "seat ${me:-?} (tier ${tier:-?}) cannot mint here; the alert falls back to the app card or the server line"
      rm -f "$errf" 2>/dev/null; return 0
    fi
    # A sandboxed agent shell runs with no_new_privs, and sudo cannot run there
    # at all. Say so instead of spending a refused sudo on it.
    if grep -qE '^NoNewPrivs:[[:space:]]*1' /proc/self/status 2>/dev/null; then
      _task_drop_link_log error "$ident" "admin seat ${me} could not mint: its shell runs with no_new_privs (a sandboxed agent shell), so sudo cannot run; $(_task_nolink_fallback_note). Mint by hand: sudo 5dive secret link ${ident}"
      rm -f "$errf" 2>/dev/null; return 0
    fi
    out=$(sudo -n 5dive --json secret link "$ident" --again 2>"$errf") || rc=$?
  fi
  url=$(printf '%s' "$out" | jq -r '.data.url // empty' 2>/dev/null)
  ttl=$(printf '%s' "$out" | jq -r '.data.ttl_minutes // empty' 2>/dev/null)
  if [[ "$url" != https://* ]]; then
    local why
    why=$(printf '%s' "$out" | jq -r '.error.message // .message // empty' 2>/dev/null)
    [[ -n "$why" ]] || why=$(head -c 300 "$errf" 2>/dev/null | tr '\n' ' ')
    [[ -n "$url" ]] && why="not an https link: ${url}"
    _task_drop_link_log error "$ident" "${me:-root} could not mint (rc=${rc}): ${why:-no output}. $(_task_nolink_fallback_note). Mint by hand: sudo 5dive secret link ${ident}"
    rm -f "$errf" 2>/dev/null; return 0
  fi
  rm -f "$errf" 2>/dev/null
  _task_drop_link_log ok "$ident" "minted by ${me:-root}"
  echo "${url}|${ttl:-30}"
}

# _task_drop_link_log <ok|error|none> <ident> <reason> — DIVE-5448. One line in
# gate-notify.log per mint attempt, under its own `gate-drop-link` key so the
# delivery parsers (which match `gate-delivery result=`) never count it as a
# send. Same store-identity fence as _task_gate_delivery_log: a harness store
# writes nowhere unless it names FIVEDIVE_GATE_NOTIFY_LOG. An error also goes to
# the audit log (through the store-fenced _task_store_audit_log, DIVE-2054) and
# to stderr, so `task need` run by hand shows it too.
# DIVE-7151: where the owner goes when the mint failed. Only a box linked to the
# app has a card to send them to; on an OSS box it is the server line.
_task_nolink_fallback_note() {
  if _task_box_has_app; then printf 'the alert sends the owner to the app'
  else printf 'the owner types the value on this box instead (secret write)'; fi
}

_task_drop_link_log() {
  local result="$1" ident="$2" reason="${3//$'\n'/ }" logf="${FIVEDIVE_GATE_NOTIFY_LOG:-}" prod=0
  if _task_human_send_allowed 2>/dev/null \
     && [[ -z "${FIVEDIVE_NOTIFY_DRYRUN:-}" || "${FIVEDIVE_NOTIFY_DRYRUN}" == "0" ]]; then
    prod=1
  fi
  [[ -n "$logf" ]] || { (( prod )) && logf=/var/log/5dive/notify/gate-notify.log; }
  if [[ -n "$logf" ]] && ( umask 0002; : >>"$logf" ) 2>/dev/null; then
    printf '%s gate-drop-link result=%s tasks=%s detail=%q\n' \
      "$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo '?')" "$result" "$ident" "$reason" >>"$logf" 2>/dev/null || true
  fi
  if [[ "$result" == error ]]; then
    (( prod )) && { _task_store_audit_log "gate drop link" error 1 -- "task=$ident" "detail=$reason" || true; }
    warn "$ident: no secure link in this alert — $reason"
  fi
  return 0
}

# DIVE-7128: A STANDARD SEAT'S KEY ASK CARRIES THE LINK, AND THE SEAT NEVER SEES IT.
# A standard seat cannot mint (_task_mint_drop_link above), so its alert used to
# send the owner to the app, and an OSS box has no app: the owner got a `sudo`
# line they cannot run (lodar on poke-two, DIVE-7127). The link is the right to
# write one key into a root-owned connector file, so it must not reach the seat:
# not its stdout, its env, its logs, a file it can read, or a process argv it can
# list. So the whole first alert is rendered, minted and SENT on the root side,
# through one exact-path grant, and only "sent" comes back.
#
# _task_secret_send_via_root <ident> <nonce> — the seat half. rc 0 when root
# delivered the alert (TASK_SEND_* and TASK_GATE_DROP_LINK_TTL are set from its
# one-line answer); rc 1 when this path is not taken or failed, and the caller
# sends its own alert exactly as before (the app card or the server line).
_task_secret_send_via_root() {
  local ident="$1" nonce="${2:-}" me tier out errf rc=0
  _gate_is_root && return 1
  # Root's own retries (gate-escalate, the DIVE-6760 notifier retry) mint there.
  [[ -z "${TASK_GATE_ESCALATING:-}" && -z "${TASK_GATE_NOT_VIA:-}" ]] || return 1
  # Root reads the box's own store. A fixture or dry-run store here would have
  # root send a real gate that happens to share this ident, so never cross.
  _task_human_send_allowed 2>/dev/null || return 1
  [[ -z "${FIVEDIVE_NOTIFY_DRYRUN:-}" || "${FIVEDIVE_NOTIFY_DRYRUN}" == "0" ]] || return 1
  me=$(id -un 2>/dev/null)
  [[ "$me" == agent-* ]] || return 1
  tier=$(agent_tier "${me#agent-}" 2>/dev/null)
  [[ "$tier" != admin ]] || return 1   # an admin seat mints for itself
  grep -qE '^NoNewPrivs:[[:space:]]*1' /proc/self/status 2>/dev/null && return 1
  if ! sudo -n -l /usr/local/bin/5dive _secret_link_notify >/dev/null 2>&1; then
    _task_drop_link_log none "$ident" "seat ${me} (tier ${tier:-?}) holds no grant for the root link send (its sudoers predates DIVE-7128 and is reconciled on the next update); the alert falls back to the app or the server line"
    return 1
  fi
  errf=$(mktemp "${TMPDIR:-/tmp}/5dive-linksend.XXXXXX" 2>/dev/null) || errf=/dev/null
  out=$(printf '%s\n%s\n' "$ident" "$nonce" | sudo -n /usr/local/bin/5dive _secret_link_notify 2>"$errf") || rc=$?
  if (( rc != 0 )) || [[ "$out" != sent* ]]; then
    _task_drop_link_log error "$ident" "the root link send for seat ${me} did not deliver (rc=${rc}): $(head -c 300 "$errf" 2>/dev/null | tr '\n' ' '). The seat sends its own alert instead"
    rm -f "$errf" 2>/dev/null; return 1
  fi
  rm -f "$errf" 2>/dev/null
  local w
  for w in $out; do
    case "$w" in
      ttl=*) [[ "${w#ttl=}" =~ ^[0-9]+$ ]] && TASK_GATE_DROP_LINK_TTL="${w#ttl=}" ;;
      to=*)  TASK_SEND_TARGETS="${w#to=}" ;;
    esac
  done
  TASK_SEND_DELIVERED=1
  # The root side wrote this gate's delivery row; count it here so the delivery
  # assertion does not backfill a second one (the gate-escalate rule).
  TASK_GATE_DELIVERY_ROWS=$(( ${TASK_GATE_DELIVERY_ROWS:-0} + 1 ))
  return 0
}

# `5dive _secret_link_notify` — DIVE-7128, the root half. Hidden, reachable by a
# standard seat only through the exact-path NOPASSWD line render_standard_sudoers
# writes. No arguments: the task ident and the gate's tap nonce travel on stdin,
# the seat is derived from SUDO_UID. Refuses unless the task's gate is an OPEN
# secret gate naming a place on this box AND was filed by that seat, and while a
# link for it is still live (one send per link lifetime, so a seat cannot page
# its owner in a loop). Then renders the gate's first alert from the ROW, as
# root, so _task_mint_drop_link mints, and sends it to the seat's owner. Every
# line the render path prints goes to /dev/null; stdout is one line,
# `sent ttl=<min> to=<chat>`, which carries no link.
cmd_secret_link_notify_delegated() {
  _gate_is_root || fail "$E_PERMISSION" "_secret_link_notify is a privileged internal primitive (reachable only through the exact-path NOPASSWD grant)."
  [[ $# -eq 0 ]] || fail "$E_USAGE" "_secret_link_notify takes no arguments (the task is read from stdin, the seat from the sudo caller)."
  local ruid="${SUDO_UID:-}" seat ident="" nonce=""
  [[ "$ruid" =~ ^[0-9]+$ && "$ruid" != 0 ]] \
    || fail "$E_AUTH_REQUIRED" "_secret_link_notify requires sudo from an agent seat."
  seat=$(_gate_uid_to_agent "$ruid")
  [[ -n "$seat" ]] || fail "$E_AUTH_REQUIRED" "_secret_link_notify caller uid ${ruid} is not an agent seat."
  IFS= read -r ident || true
  IFS= read -r nonce || true
  [[ "$ident" =~ ^[A-Za-z]+-[0-9]+$ ]] || fail "$E_VALIDATION" "_secret_link_notify: expected a task ident on stdin."
  [[ -z "$nonce" || "$nonce" =~ ^[A-Za-z0-9_.:-]{1,256}$ ]] || fail "$E_VALIDATION" "_secret_link_notify: malformed nonce."
  ident="${ident^^}"
  tasks_db_init
  local row
  row=$(db "SELECT COALESCE(need_type,'')||x'1f'||COALESCE(ask,'')||x'1f'||COALESCE(need_options,'')||x'1f'||
                   COALESCE(recommend,'')||x'1f'||COALESCE(secret_key,'')||x'1f'||COALESCE(connector,'')||x'1f'||
                   COALESCE(NULLIF(gate_filed_by,''),NULLIF(created_by,''),assignee,'')
            FROM tasks
            WHERE ident=$(sqlq "$ident") AND need_type='secret' AND need_answered_at IS NULL
              AND status NOT IN ('done','cancelled')
              AND COALESCE(secret_key,'')<>'' AND COALESCE(connector,'')<>'';" 2>/dev/null) || row=""
  [[ -n "$row" ]] || fail "$E_CONFLICT" "$ident has no open secret gate naming a place on this box."
  local nt ask opts rec skey conn filer
  IFS=$'\x1f' read -r nt ask opts rec skey conn filer <<<"$row"
  [[ "$filer" == "$seat" ]] \
    || fail "$E_PERMISSION" "$ident's gate was filed by ${filer:-nobody on record}, not ${seat}: a seat can send the link for its own gate only."
  _secret_drop_live_for "$ident" >/dev/null 2>&1 \
    && fail "$E_CONFLICT" "a one-time link for $ident is already live; not sending another."

  TASK_SEND_DELIVERED=0 TASK_SEND_TARGETS="" TASK_GATE_DROP_LINK_TTL="" TASK_GATE_DELIVERY_ROWS=0
  TASK_GATE_ESCALATING=1 TASK_GATE_FILER="$seat" \
    _task_need_notify_deliver_now "$ident" "$nt" "$ask" "$opts" "$rec" "$skey" "$conn" "$nonce" "" >/dev/null 2>&1 || true
  if [[ "${TASK_SEND_DELIVERED:-0}" == 1 ]]; then
    _task_store_audit_log "secret link-notify" ok 0 -- "task=$ident" "seat=$seat" "link=$([[ -n "$TASK_GATE_DROP_LINK_TTL" ]] && echo yes || echo no)" || true
    printf 'sent ttl=%s to=%s\n' "${TASK_GATE_DROP_LINK_TTL:-}" "${TASK_SEND_TARGETS:-}"
    return 0
  fi
  # A link minted for a message nobody received is burned, so the seat's own
  # fallback alert and the re-nag start clean.
  _secret_drop_burn_task "$ident" 2>/dev/null || true
  _task_store_audit_log "secret link-notify" error 1 -- "task=$ident" "seat=$seat" || true
  fail "$E_GENERIC" "$ident: the alert was not delivered from the root side."
}

# Render the canonical tap keyboard for one gate. Kept separate from the alert
# prose so heartbeat re-nags can combine N gates into one message without
# drifting from the callback contract used by the initial task-need alert.
# _task_secret_gate_cta <ident> <row_id> <secret_key> <connector> <drop> — DIVE-2411.
# The "how do I clear this" instruction for a secret gate, extracted from the
# notify body so the PROSE is testable. Four shapes, in order of how directly the
# value can land: a minted burnable drop link, the on-box `secret write` (link
# unavailable / tokenless box), an explicitly declared out-of-band channel, and —
# for rows filed before this ticket — no delivery path at all, where the only
# honest instruction is that the gate must be re-filed. That last branch used to
# read "put the key where I expect it (my .env / our channel), then tap ✅
# Provided", which on a gate that never named a target asks the human to do
# something undefined and then attest to it; that attestation is what produced
# the DIVE-2232 record — signed, nonced, human-attested, empty.
# DIVE-5319: where an owner with no shell answers a secret gate when this alert
# carries no link. The dashboard's task card and the Telegram Mini App both open
# a one-time page served by THIS box, so the value never passes through 5dive or
# a chat. This chat is the one place it must not go: said in the same line.
# (DIVE-6433: the line now lives in _gate_t's `secret_app`, in both languages.)

# _task_secret_gate_app_button <access_file> — DIVE-5370. A seat that cannot
# mint a drop link (a standard seat) sends its owner to the Mini App, whose Team
# screen carries the gate's "Open secure link" card. Prose alone made the owner
# go and find the app, so the alert also gets a button that opens it. Not a fixed
# t.me link: tapped by a Telegram id that is not the owner's account, that opens
# a NEW empty account (DIVE-5185). `telegram-app link` asks the API, which hands a
# link only when the tapper already signs in to this box owner's account; any
# other answer (web-bought box, partner box, the button turned off, no network)
# means no button and the prose stands. Asks for the first id in the seat's own
# allowlist, the owner it answers. Echoes one inline-keyboard button, or nothing.
_task_secret_gate_app_button() {
  local access="${1:-}" tid out url five
  [[ -r "$access" ]] || return 0
  tid=$(jq -r '(.allowFrom // [])[0] // empty | tostring' "$access" 2>/dev/null)
  [[ "$tid" =~ ^[1-9][0-9]{4,15}$ ]] || return 0
  five=$(five_self_bundle 2>/dev/null) || five=5dive
  out=$("$five" --json telegram-app link --telegram-id="$tid" 2>/dev/null) || return 0
  [[ "$(jq -r '.data.status // empty' <<<"$out" 2>/dev/null)" == ready ]] || return 0
  url=$(jq -r '.data.url // empty' <<<"$out" 2>/dev/null)
  [[ "$url" =~ ^https://t\.me/[A-Za-z0-9_]+\?startapp=link_[A-Za-z0-9_-]+$ ]] || return 0
  jq -nc --arg u "$url" --arg t "$(_gate_t secret_button)" '{text: $t, url: $u}'
}

# The terminal path, for a box no owner's browser can reach: asks, hidden input.
_task_secret_gate_box_line() {
  _gate_t secret_box "$1" "$2" "$3"
}

# DIVE-7128: is this box linked to the 5dive app? It holds the box token then,
# and only then does a dashboard card or My team exist for the owner to open.
# An OSS box has neither, so its alerts must never send the owner there.
_task_box_has_app() { [[ -e "$(_sp_connectord_env)" ]]; }

# DIVE-7151: where an unnotified gate gets its answer. Only a box linked to the
# app has a dashboard; on an OSS box "answer on the dashboard" sent the agent to
# tell its owner about a page that does not exist.
_task_gate_answer_where() { # <ident>
  if _task_box_has_app; then printf 'answer on the dashboard or: 5dive task answer %s' "$1"
  else printf 'answer with: 5dive task answer %s' "$1"; fi
}

# _task_unnotified_secret_link <ident> <key> <connector> — DIVE-7151. A secret
# gate that no alert carried still needs its link, and the filer is then the only
# one who can pass it on: minting lived in the alert path alone, so a box with no
# chat channel printed no link and the agent told its owner to use a dashboard.
# Echoes "<url>|<ttl>" or nothing; every no-link case is warned with its reason
# (`no secure link in this alert — …`). A standard seat never holds a link
# (DIVE-7128) and its root send needs a chat to send to, so it gets the reason
# and the terminal line instead of a mint.
_task_unnotified_secret_link() {
  local ident="$1" skey="$2" conn="$3" me tier
  if ! _gate_is_root; then
    me=$(id -un 2>/dev/null)
    tier=$(agent_tier "${me#agent-}" 2>/dev/null)
    if [[ "$me" != agent-* || "$tier" != admin ]]; then
      _task_drop_link_log error "$ident" "no chat channel to send the link to, and ${me:-this user} (tier ${tier:-?}) may not hold one itself. Ask an admin seat to run: 5dive secret link ${ident}. $(_task_secret_gate_box_line "$skey" "$conn" "$ident")"
      return 0
    fi
  fi
  _task_mint_drop_link "$ident" "$skey" "$conn"
}

# DIVE-7128: the minted-link prose, one line plus the link. On a box linked to
# the app the owner reads Telegram and has no shell, so the `sudo` line is left
# out and the app card is named as the way to a fresh link. On an OSS box there
# is no app to name, and the shell line stays for the self-hoster who has one.
_task_secret_gate_link_text() { # <ident> <key> <ttl> <url> <connector>
  local t; t=$(_gate_t "$([[ "$2" == *,* ]] && echo secret_link_n || echo secret_link)" "$1" "$2" "$3" "$4")
  if _task_box_has_app; then t+=" $(_gate_t secret_again)"
  else t+=$'\n'"$(_task_secret_gate_box_line "$2" "$5" "$1")"; fi
  printf '%s' "$t"
}

# DIVE-7128: no link could be minted. A box linked to the app sends the owner to
# its card, which mints one through the box's own root path. An OSS box has no
# card, so the server line is the only way in, and it says so.
_task_secret_gate_nolink_text() { # <ident> <key> <connector>
  if _task_box_has_app; then
    printf '%s' "$(_gate_t secret_app "$1" "$2")"$'\n'"$(_task_secret_gate_box_line "$2" "$3" "$1")"$'\n'"$(_gate_t secret_either)"
  else
    _gate_t secret_oss "$1" "$2" "$3"
  fi
}

_task_secret_gate_cta() {
  local ident="$1" numid="$2" secret_key="$3" connector="$4" _drop="$5"
  if [[ -n "$_drop" && "$_drop" != "ONBOX" ]]; then
    _task_secret_gate_link_text "$ident" "$secret_key" "${_drop##*|}" "${_drop%%|*}" "$connector"
  elif [[ -n "$secret_key" && -n "$connector" ]]; then
    # Target named, no link minted here (the mint failed, or this box has no
    # reachable name): the app's card mints it, or the box takes it.
    _task_secret_gate_nolink_text "$ident" "$secret_key" "$connector"
  else
    local _oob; _oob=$(db "SELECT COALESCE(secret_oob,'') FROM tasks WHERE id=${numid};" 2>/dev/null || echo "")
    if [[ -n "$_oob" ]]; then
      printf '%s' "🔑 [${ident}] needs a credential, delivered out-of-band: ${_oob}. Put it there, then tap ✅ Provided below — never paste it in this chat. Tap not working? On the box: sudo 5dive task answer ${ident}"
    else
      printf '%s' "⚠️ [${ident}] asks for a credential but names NO delivery path (no drop target, no declared out-of-band channel), so there is nowhere for the value to go and this gate cannot be cleared as it stands. Do NOT paste the credential here. It has to be re-filed with a delivery path: 5dive task need ${ident} --type=secret --secret-key=<ENV_NAME> --connector=<stem> --ask=\"…\" (DIVE-2411)."
    fi
  fi
}

# DIVE-2818: IS THIS GATE HIGH-STAKES? lodar scoped the reply-to-clear prompt on
# the DIVE-2802 gate (answered 2026-08-05) to "spend / secrets / irreversible",
# explicitly NOT to every tier-2 gate, because the citation window is a hardcoded
# 3600s ceiling and a prompt that pushes everyone at a path that expires is a tax
# on the routine case.
#
# THE DISCRIMINATOR IS DECLARED, NEVER INFERRED FROM THE ASK'S WORDING. The other
# way to write this is keyword-sniffing the prose for "spend"/"delete"/"prod", and
# DIVE-2629 already measured what that costs on this exact rail: the word
# `teardown` appearing only inside a git BRANCH NAME moved a gate's tier. A rule
# that decides how a human is asked to authenticate must not be guessable from
# text the filer wrote for a different purpose.
#
# Two declarations qualify, and between them they cover lodar's three words:
#
#   --needs=<capability>   the DIVE-2241 sealed constants. `spend_authority` IS
#                          "spend"; `secret_provision` IS "secrets"; and
#                          `human_tap` is documented at the constant itself as
#                          "a person's call: brand, strategy, AN IRREVERSIBLE
#                          CHOICE", which is the third word.
#   --type=secret          a gate that hands over a credential is "secrets" by its
#                          own declared type, whether or not it ALSO declared the
#                          capability. This is not an inference: the filer typed
#                          the type.
#
# A bare approval / manual / decision gate that declared no capability is the
# routine tier-2 case lodar excluded, and its message is unchanged.
#
# Read from the ROW, not from a parameter (DIVE-2090): both notify sites call this
# and the persisted gate is the state that decides. `needs_capability` is stored
# VERBATIM as the filer typed it, so the normalising `_gate_needs_human` is what
# must read it — comparing against the constant list directly would make
# `--needs=Human-Tap` silently not-high-stakes, which is the DIVE-2241 near-miss
# class landing again one layer up.
_task_gate_high_stakes() { # <row_id>
  local _rid="${1:-}" _cap="" _ty=""
  [[ "$_rid" =~ ^[0-9]+$ ]] || return 1
  _cap=$(db "SELECT COALESCE(needs_capability,'') FROM tasks WHERE id=${_rid};" 2>/dev/null || printf '')
  _ty=$(db "SELECT COALESCE(need_type,'') FROM tasks WHERE id=${_rid};" 2>/dev/null || printf '')
  [[ "$_ty" == "secret" ]] && return 0
  _gate_needs_human "$_cap"
}

# DIVE-2818: the reply-to-clear CTA. TAP IS PRIMARY, REPLY IS RECOVERY — the
# re-scope olivia posted on the parent (2026-08-06) after lodar ruled live:
# "asking user to type is not good ux". That was not a preference stated in the
# abstract, it was observed: he tried the typed path, was refused because he sent
# the answer without the ident, then tapped the button and it worked first press.
# The earlier framing here made the typed string the DEFAULT ("Strongest clear")
# and the button a closing footnote; this is that inversion undone.
#
# NON-FORGEABILITY IS UNCHANGED by the reordering, which is why it is only a copy
# change: `_gate_channel_session_ok` condition 2 still requires the ident in the
# human's OWN words, and no plugin may compose that string for him. Which path
# the copy advertises first is not a security property.
#
# It must still print the EXACT string to send, because condition 5 requires the
# human's own text to contain BOTH the ident AND the answer value — "yes" alone
# refuses, and so does a reply that names the gate but not the decision. A
# recovery path that is described rather than quoted is a recovery path that
# refuses on the day it is finally needed.
#
# PRINTS NOTHING WHERE NO TAP BUTTON IS ATTACHED (<has_tap> empty), because
# recovery is recovery FOR something. The one high-stakes class that reaches here
# button-less is the DIVE-2411 secret gate naming NO delivery path, where the
# button is withheld deliberately: there, "reply <ident> provided" would clear the
# gate over an empty payload — the exact false record DIVE-2411 closed, walking
# back in through the typed door. The caller passes the markup it ACTUALLY
# computed rather than this function re-deriving the predicate, so the button and
# the copy about the button cannot drift.
#
# The value emitted here is the same string `task answer --value` receives on the
# tap path (approved/denied, done, provided, or the option VALUE), so the human's
# message and the agent's `--value` corroborate instead of merely coexisting.
_task_gate_reply_cta() { # <ident> <need_type> <options> <recommend> <has_tap>
  local _id="${1:-}" _ty="${2:-}" _opts="${3:-}" _rec="${4:-}" _tap="${5:-}" _ex="" _alt="" _out=""
  [[ -n "$_id" ]] || return 0
  [[ -n "$_tap" ]] || return 0
  case "$_ty" in
    approval) _ex="approved"; _alt="denied" ;;
    manual)   _ex="done" ;;
    secret)   _ex="provided" ;;
    decision)
      # Same split rule as _task_gate_reply_markup (split '|', trim, drop empties)
      # so the string offered here cannot drift from the option the buttons carry.
      _ex=$(printf '%s' "$_opts" | jq -Rr --arg r "$_rec" '
        ($r | gsub("^\\s+|\\s+$"; "")) as $rr
        | [ split("|")[] | gsub("^\\s+|\\s+$"; "") | select(length > 0) ] as $o
        | (if ($rr|length) > 0 and ($o | index($rr)) != null then $rr else ($o[0] // "") end)' 2>/dev/null) || _ex=""
      _alt=$(printf '%s' "$_opts" | jq -Rr --arg c "$_ex" '
        [ split("|")[] | gsub("^\\s+|\\s+$"; "") | select(length > 0) | select(. != $c) ] | (.[0] // "")' 2>/dev/null) || _alt=""
      ;;
    *) return 0 ;;
  esac
  [[ -n "$_ex" ]] || return 0
  # DIVE-3661 (lodar, 2026-08-21): the five-paragraph tap/recovery/attestation
  # block is gone — founders stopped reading the messages it rode on. The button
  # is the affordance; what survives is the one fallback a human needs when a
  # re-nagged button has gone stale (DIVE-2818's case), on its own line so a
  # copied reply carries exactly `<ident> <value>`. Attestation mechanics belong
  # to the RECORD, not the chat; the 3600s reply ceiling is unchanged and still
  # graded by tests/gate_reply_to_clear_unit.sh R4.
  _out="$(_gate_t hs_reply)"$'\n'"    ${_id} ${_ex}"
  [[ -n "$_alt" ]] && _out+=$'\n'"$(_gate_t hs_or "${_id} ${_alt}")"
  printf '%s' "$_out"
}

# DIVE-3661: the ONE-LINE ask for a gate message. The spec's budget is WORDS
# ("~15 words, 3-second read"), so the budget here is words — iteration 1 spent
# it in characters (180 ≈ 30 words) and quinn's corpus render showed 51% of the
# live board's asks still over spec while every hand-picked fixture passed:
# community/wiki/a-char-budget-is-not-a-word-budget-render-the-real-corpus.md.
# Rules: stop at the first sentence end inside the budget (tokens ending . ? !,
# with e.g./i.e./etc./vs. exempt so an abbreviation is not a sentence end);
# otherwise cut at WORD_MAX words with a real ellipsis. A sentence that runs a
# couple of words past the target is kept whole (SOFT_MAX) — "…gets its one
# as-shipped run?" at 16 words reads better finished than chopped at 15.
_task_gate_ask_line() { # <ask>
  local a="${1:-}" WORD_MAX=15 SOFT_MAX=18 n=0 w end=0 qend=0
  # shellcheck disable=SC2086
  set -- $a
  (( $# <= SOFT_MAX )) && { printf '%s' "$a"; return 0; }
  # Pass 1: the earliest sentence end within SOFT_MAX (so a sentence finishing a
  # couple of words past WORD_MAX is kept whole rather than chopped mid-question).
  #
  # DIVE-4431 — A QUESTION MARK INSIDE THE BUDGET BEATS AN EARLIER FULL STOP.
  # lodar's phone, 2026-09-13: "KAWAMi's casing is fixed and shipped." was the
  # WHOLE ping. The ask opened with a six-word status sentence and asked its
  # question second, so "stop at the earliest sentence end" rendered the status
  # and dropped the decision — a statement with two buttons under it. A
  # status-first ask is the common shape (the filer sets the scene, then asks),
  # so this is not a rare input. The budget is NOT widened for it: DIVE-3661's
  # corpus measurement stands, and both sentences still have to fit inside
  # SOFT_MAX or the ellipsis cut applies exactly as before. What changes is only
  # WHICH end inside the budget wins — the one that carries the question.
  for w in "$@"; do
    n=$((n+1)); (( n > SOFT_MAX )) && break
    case "$w" in
      e.g.|i.e.|etc.|vs.|cf.) : ;;                    # abbreviation, not a sentence end
      *\?) (( qend == 0 )) && qend=$n; (( end == 0 )) && end=$n ;;
      *\!|*.) (( end == 0 )) && end=$n ;;
    esac
  done
  (( qend > 0 )) && end=$qend
  # DIVE-11098 — A QUESTION PAST THE BUDGET STILL BEATS THE STATUS SENTENCE.
  # Report 4171: an owner's whole alert read "Disk is 96% full." The ask set the
  # scene in four words and its question ended at word 22, outside SOFT_MAX, so
  # DIVE-4431's rule never saw the '?' and the status sentence won alone — the
  # same statement-with-buttons. So when a sentence end inside the budget is a
  # statement and the ask DOES carry a question later, never emit the statement
  # alone: the whole ask if it is under HARD_MAX words (the scene often matters
  # to the answer), else the question sentence by itself, cut at WORD_MAX with
  # an ellipsis only if that sentence alone runs past SOFT_MAX. An ask with no
  # question keeps DIVE-3661's budget exactly; so does one whose FIRST sentence
  # overruns the budget (end == 0), which was always the ellipsis cut.
  if (( end > 0 && qend == 0 )); then
    local HARD_MAX=30 i=0 s=0 q=0
    for w in "$@"; do
      i=$((i+1))
      case "$w" in
        e.g.|i.e.|etc.|vs.|cf.) : ;;
        *\?) q=$i; break ;;
        *\!|*.) s=$i ;;
      esac
    done
    if (( q > 0 )); then
      if (( $# <= HARD_MAX )); then
        printf '%s' "$a"
      elif (( q - s <= SOFT_MAX )); then
        printf '%s' "${*:s+1:q-s}"
      else
        printf '%s…' "${*:s+1:WORD_MAX}"
      fi
      return 0
    fi
  fi
  # Pass 2: emit — a found sentence whole, else WORD_MAX words + ellipsis.
  if (( end > 0 )); then
    printf '%s' "${*:1:end}"
  else
    printf '%s…' "${*:1:WORD_MAX}"
  fi
}

# DIVE-4381: THE BOUND PR LINK, ON THE GATE THE HUMAN IS BEING ASKED TO ANSWER.
#
# lodar, Telegram 2026-09-12, on DIVE-4366's "needs you" ping: "shouldnt this link
# be in human gate notification for convenience?" — he had to ask an agent for the
# URL of the PR the gate was about. The row already HELD it (tasks.delivery_ref,
# bound by `task deliver --pr=…`); the ping simply never read the column, so the
# human's next step was a second tap into /task_<id> or a message to a bot.
#
# ONE LINE, and it is prose rather than a button on purpose: a bare https URL is
# auto-linkified by Telegram (the same property DIVE-390 relies on for /task_<n>),
# a plain-text host renders it inert but still copy-pasteable, and no tap handler
# has to learn a new callback. It is a FUNCTION for the DIVE-2411 reason — the
# copy is half the fix, so the copy is what a test can grade.
#
# TYPE-BLIND, DELIVERY-REF-KEYED. Every gate on a row with a bound PR gets the
# line, not just approval/manual: a decision or access gate about a change is
# answered by looking at the same diff, and suppressing it there would make the
# human ask for the URL on exactly the gates where the ask is least mechanical.
# A secret gate mints its own drop link, but that link is a DIFFERENT thing (where
# the credential goes, not what to review), so the two coexist rather than
# compete — and a secret gate on a row with no delivery_ref still shows one link.
#
# ONLY WHEN IT IS A URL, and the direction is chosen: `delivery_ref` is a free
# TEXT column and rows carry bare branch names and PR numbers in it. Rendering
# one as a link would produce a dead tap, so the predicate is a literal
# http(s):// prefix and anything else emits NOTHING — the caller then appends no
# line at all, not an empty one.
_task_gate_delivery_link_line() { # <row_id> -> "🔗 Review: <url>" or nothing
  local numid="${1:-}" _ref=""
  [[ "$numid" =~ ^[0-9]+$ ]] || return 0
  _ref=$(db "SELECT COALESCE(delivery_ref,'') FROM tasks WHERE id=${numid};" 2>/dev/null) || _ref=""
  # Trim: a ref stored with surrounding whitespace is still a URL, and an
  # all-whitespace ref is still nothing.
  _ref="${_ref#"${_ref%%[![:space:]]*}"}"; _ref="${_ref%"${_ref##*[![:space:]]}"}"
  case "$_ref" in
    https://*|http://*) _gate_t review "$_ref" ;;
    *) return 0 ;;
  esac
}

# DIVE-5465: THE TEXT BEING APPROVED, QUOTED UNDER THE ASK.
#
# lodar, TG 2026-10-03, on a ping that read in full "An outside project asked to
# join your public self-hosted agents list and meets every rule. /task_5662":
# "how can i reply to this human gate notification if I dont see any details?"
# The drafted reply he was being asked to approve sat in the row body, which is
# written for agents and one tap away. An attached .md was considered and turned
# down: on a phone a file is one more tap, the same tap as /task_<n>.
#
# So the gate carries the exact text (need_quote, from `task need --quote`) and
# the ping prints it as a quoted block between the ask and /task_<n>. Read from
# the ROW, never from a parameter, so the first delivery and the /inbox re-send
# cannot disagree about it (the DIVE-2090 reason the gate_mode read does too).
#
# ONE PHONE SCREEN, ~600 characters. Over that the block is NOT truncated — a cut
# quote is a different text, and an approval of half a reply is not an approval of
# the reply — the ping says how long it is and that /task_<n> carries it whole.
# No quote on the row = NOTHING printed, so every other gate is byte-identical.
_TASK_GATE_QUOTE_MAX=600
_task_gate_quote_block() { # <row_id> -> the block (no leading newline) or nothing
  local numid="${1:-}" q="" line out=""
  [[ "$numid" =~ ^[0-9]+$ ]] || return 0
  q=$(db "SELECT COALESCE(need_quote,'') FROM tasks WHERE id=${numid};" 2>/dev/null) || q=""
  # Trailing newlines from a --quote-file would print as an empty quoted line.
  while [[ "$q" == *$'\n' ]]; do q="${q%$'\n'}"; done
  [[ -n "${q//[[:space:]]/}" ]] || return 0
  if (( ${#q} > _TASK_GATE_QUOTE_MAX )); then
    _gate_t quote_long "${#q}"
    return 0
  fi
  out="$(_gate_t quote_head)"
  while IFS= read -r line || [[ -n "$line" ]]; do
    out+=$'\n'"│ ${line}"
  done <<<"$q"
  printf '%s' "$out"
}

# DIVE-6433: THE GATE SPEAKS THE OWNER'S LANGUAGE.
#
# lodar, 2026-10-17: a partner's owners mostly write in ru, and every human gate
# reached them in English. The language comes from a source that already exists:
# the `lite-lang` file the telegram plugin writes beside the channel's
# access.json on every inbound message (DIVE-5306), from the sender's Telegram
# language_code. So the precedence is: that channel's lite-lang, else English.
# A box whose owner writes from an English Telegram never has `ru` in that file,
# so every 5dive-owned box renders byte-identically to before.
#
# Only the CHROME is translated: the header, the Recommended line, the buttons,
# the CTAs. callback_data, `--value`s and command lines stay English, so a tap on
# a ru button answers the gate exactly as the English one does. The ask and
# options are the filing agent's words; the dispatch tells it which language to
# write them in (_seat_owner_lang in cmd_heartbeat.sh, `task need`'s warning).
_gate_lang_of_dir() { # <channel state dir> -> ru|en
  local v=""
  [[ -n "${1:-}" && -r "$1/lite-lang" ]] && v=$(head -c 16 "$1/lite-lang" 2>/dev/null)
  case "${v,,}" in ru*) printf ru ;; *) printf en ;; esac
}
# The language of the channel this send resolved (TASK_CH_ACCESS), else en.
_task_gate_lang() {
  [[ -n "${TASK_CH_ACCESS:-}" ]] || { printf en; return 0; }
  _gate_lang_of_dir "$(dirname "$TASK_CH_ACCESS")"
}
# DIVE-6856: THE PARTNER'S APP, or nothing. A partner box's owner has the
# partner's own Mini App, never a 5dive one, no terminal, and the partner's rule is
# that 5dive is never named to a client. The API writes the partner's app link
# into every seat's channel .env as TELEGRAM_ACCOUNT_URL with each token push
# (telegramProfileArgs, DIVE-5133), and sends it for no 5dive-owned box, so the
# line IS the partner marker and the link at once, from the partner's own config.
# Prints the link for the resolved channel (TASK_CH_ACCESS), else nothing.
_task_partner_app_url() {
  local f v
  [[ -n "${TASK_CH_ACCESS:-}" ]] || return 0
  f="$(dirname "$TASK_CH_ACCESS")/.env"
  [[ -r "$f" ]] || return 0
  v=$(sed -n 's/^TELEGRAM_ACCOUNT_URL=//p' "$f" 2>/dev/null | tail -1)
  # The shape the API and `agent config` accept (isTelegramAccountUrl).
  (( ${#v} <= 512 )) && [[ "$v" =~ ^(https|tg)://[^[:space:]\"\'\`]+$ ]] && printf '%s' "$v"
  return 0
}
# The language of <seat>'s paired owner, by name (no TASK_CH_* side effects).
_seat_owner_lang() { # <seat>
  local t d
  [[ -n "${1:-}" ]] || { printf en; return 0; }
  for t in claude codex grok antigravity; do
    d=$(_tg_access_state_dir "agent-${1}" "$t" 2>/dev/null) || continue
    [[ -r "${d}/access.json" ]] && { _gate_lang_of_dir "$d"; return 0; }
  done
  printf en
}
# Does <text> carry any Cyrillic? UTF-8 Cyrillic (U+0400–U+04FF) always leads
# with byte 0xD0 or 0xD1; a byte test needs no installed locale.
_text_has_cyrillic() { # <text>
  local LC_ALL=C
  [[ "${1:-}" == *[$'\xd0\xd1']* ]]
}
# <key> [args…] -> the string in the resolved channel's language. The `en` arm of
# every key is the literal this file printed before DIVE-6433.
_gate_t() {
  local k="$1"; shift
  # DIVE-6856: a partner box's owner has no terminal and must never read "5dive",
  # so the lines that carry a `sudo 5dive` command or send the owner to the 5dive
  # app read from the partner set. Asked only for those keys, so every other
  # string costs no extra read.
  case "$k" in
    manual_cta|access_cta|onbox_decision|onbox_approval|p_*)
      if [[ "$k" == p_* || -n "$(_task_partner_app_url)" ]]; then
        _gate_t_partner "$k" "$@"; return
      fi ;;
    # DIVE-7128: an OSS box has no dashboard, so its reminders do not name one.
    renag_foot|first_foot) _task_box_has_app || k="${k}_oss" ;;
  esac
  if [[ "$(_task_gate_lang)" == ru ]]; then
    case "$k" in
      head)          printf '%s' "🙋 [$1] ждёт вашего ответа" ;;
      ratify_head)   printf '%s' "↩︎ [$1] просит ПОДТВЕРДИТЬ УЖЕ СДЕЛАННОЕ ДЕЙСТВИЕ" ;;
      ratify_body)   printf '%s' "Это подтверждение задним числом, а не разрешение заранее: действие уже выполнено. «Подтвердить» записывает, что вы одобрили его после факта; «Не разрешал» записывает, что нет." ;;
      escalated)     printf '%s' "↑ вопрос от агента $1 (у него нет своего канала) — переслан вам" ;;
      via_other)     printf '%s' "↑ вопрос от агента $1 (его бот не может вам написать)" ;;
      rec)           local r="$1"
                     case "${r,,}" in approve|approved) r="одобрить" ;; deny|denied) r="отклонить" ;; esac
                     printf '%s' "✅ Рекомендую: ${r}" ;;
      expires)       printf '%s' "⏳ Срок до $1Z. После него ответ считается «не одобрено», и кнопки перестают работать." ;;
      opts_head)     printf '%s' "Варианты:" ;;
      opts_inline)   printf '%s' "Варианты: $1" ;;
      manual_cta)    printf '%s' "✋ Когда сделаете, нажмите ✅ Готово ниже, и вопрос закроется. Или на сервере: sudo 5dive task answer $1 --value=done" ;;
      access_cta)    printf '%s' "🔓 Это запрос доступа, который пришёл напрямую вам. Ответьте на сервере: sudo 5dive task answer $1 --value=\"granted\" (или denied)" ;;
      onbox_decision) printf '%s' "Ответ на сервере: sudo 5dive task answer $1 --value=\"<вариант>\"" ;;
      onbox_approval) printf '%s' "Ответ на сервере: sudo 5dive task answer $1 --value=approved (или denied)" ;;
      hs_reply)      printf '%s' "🔐 Важный вопрос. Если кнопка не сработает, ответьте:" ;;
      hs_or)         printf '%s' "(или:  $1)" ;;
      review)        printf '%s' "🔗 Посмотреть: $1" ;;
      quote_long)    printf '%s' "📝 Текст на одобрение длиной $1 символов не помещается в сообщение. Откройте ссылку ниже и прочитайте его целиком, прежде чем отвечать." ;;
      quote_head)    printf '%s' "📝 Вы одобряете этот текст:" ;;
      approve)       printf '%s' "✅ Одобрить" ;;
      deny)          printf '%s' "🚫 Отклонить" ;;
      confirm_after) printf '%s' "✅ Подтвердить (уже сделано)" ;;
      not_auth)      printf '%s' "🚫 Не разрешал" ;;
      provided)      printf '%s' "✅ Передал" ;;
      done)          printf '%s' "✅ Готово" ;;
      type)          case "$1" in decision) printf 'решение' ;; approval) printf 'одобрение' ;; secret) printf 'ключ' ;; manual) printf 'действие' ;; access) printf 'доступ' ;; *) printf '%s' "$1" ;; esac ;;
      renag_head)    printf '%s' "🔁 Напоминание: вопросы без ответа ($1):" ;;
      renag_foot)    printf '%s' "Нажмите кнопку, откройте ссылку /task или ответьте в панели управления. Первое напоминание приходит через час, дальше раз в сутки, пока вы не ответите." ;;
      first_head)    printf '%s' "🙋 Ждут вашего ответа ($1):" ;;
      first_foot)    printf '%s' "Нажмите кнопку, откройте ссылку /task или ответьте в панели управления." ;;
      renag_foot_oss) printf '%s' "Нажмите кнопку или откройте ссылку /task. Первое напоминание приходит через час, дальше раз в сутки, пока вы не ответите." ;;
      first_foot_oss) printf '%s' "Нажмите кнопку или откройте ссылку /task." ;;
      secret_link)   printf '%s' "🔑 [$1] Вставьте ключ $2 здесь (один раз, $3 мин): $4"$'\n'"Никогда не в этот чат." ;;
      secret_link_n) printf '%s' "🔑 [$1] Вставьте ключи ${2//,/, } здесь, каждый в своё поле (один раз, $3 мин): $4"$'\n'"Никогда не в этот чат." ;;
      secret_again)  printf '%s' "Ссылка истекла? Карточка задачи в приложении 5dive создаст новую." ;;
      secret_oss)    printf '%s' "🔑 [$1] нужен ключ $2. Одноразовую ссылку сделать не удалось, поэтому ключ вводится на сервере: sudo 5dive secret write $2 --connector=$3 --task=$1 (значение спросит скрыто). Никогда не в этот чат." ;;
      secret_app)    printf '%s' "🔑 [$1] нужен ключ $2. Откройте эту задачу в приложении 5dive (карточка на 5dive.ai/dashboard/tasks или «Моя команда» в приложении 5dive в Telegram) и нажмите «Открыть защищённую ссылку». Ключ вставляется на странице этого сервера, не через 5dive и не через этот чат. Не вставляйте его сюда." ;;
      secret_box)    printf '%s' "Или на сервере: sudo 5dive secret write $1 --connector=$2 --task=$3 (значение спросит скрыто)." ;;
      secret_either) printf '%s' "Любой из способов запишет ключ и сам закроет вопрос." ;;
      secret_button) printf '%s' "🔑 Открыть защищённую ссылку" ;;
      *)             return 1 ;;
    esac
    return 0
  fi
  case "$k" in
    head)          printf '%s' "🙋 [$1] needs you" ;;
    ratify_head)   printf '%s' "↩︎ [$1] needs you to CONFIRM AN ACTION ALREADY TAKEN" ;;
    ratify_body)   printf '%s' "This is a RATIFICATION, not a prior approval — the action has already happened. Confirming records that you signed it off after the fact; denying records that you did not." ;;
    escalated)     printf '%s' "↑ filed by $1 (no channel of its own) — escalated to you" ;;
    via_other)     printf '%s' "↑ asked by $1 (its bot cannot message you)" ;;
    rec)           printf '%s' "✅ Recommended: $1" ;;
    expires)       printf '%s' "⏳ Expires $1Z — after that this is resolved as NOT approved and tapping does nothing (DIVE-4833)." ;;
    opts_head)     printf '%s' "Options:" ;;
    opts_inline)   printf '%s' "Options: $1" ;;
    manual_cta)    printf '%s' "✋ Tap ✅ Done below once it is handled, which closes this out. Or on the box: sudo 5dive task answer $1 --value=done" ;;
    access_cta)    printf '%s' "🔓 This is a grant request that reached you directly (human-territory, or no lead available). Clear it on the box: sudo 5dive task answer $1 --value=\"granted\" (or denied)" ;;
    onbox_decision) printf '%s' "Answer on the box: sudo 5dive task answer $1 --value=\"<option>\"" ;;
    onbox_approval) printf '%s' "Answer on the box: sudo 5dive task answer $1 --value=approved (or denied)" ;;
    hs_reply)      printf '%s' "🔐 High-stakes — if the button fails, reply:" ;;
    hs_or)         printf '%s' "(or:  $1)" ;;
    review)        printf '%s' "🔗 Review: $1" ;;
    quote_long)    printf '%s' "📝 The text to approve is $1 characters, too long for this message. Open the link below and read it whole before answering." ;;
    quote_head)    printf '%s' "📝 You are approving this text:" ;;
    approve)       printf '%s' "✅ Approve" ;;
    deny)          printf '%s' "🚫 Deny" ;;
    confirm_after) printf '%s' "✅ Confirm (after the fact)" ;;
    not_auth)      printf '%s' "🚫 Not authorised" ;;
    provided)      printf '%s' "✅ Provided" ;;
    done)          printf '%s' "✅ Done" ;;
    type)          printf '%s' "$1" ;;
    renag_head)    printf '%s' "🔁 Gate reminder — unanswered gates ($1):" ;;
    renag_foot)    printf '%s' "Tap a button, open /task links, or answer from the dashboard. First reminder is after 1h; later reminders are batched every 24h until answered." ;;
    first_head)    printf '%s' "🙋 $1 gates need you:" ;;
    first_foot)    printf '%s' "Tap a button, open /task links, or answer from the dashboard." ;;
    renag_foot_oss) printf '%s' "Tap a button or open /task links. First reminder is after 1h; later reminders are batched every 24h until answered." ;;
    first_foot_oss) printf '%s' "Tap a button or open /task links." ;;
    secret_link)   printf '%s' "🔑 [$1] Paste the $2 key here (one use, $3 min): $4"$'\n'"Never in this chat." ;;
    secret_link_n) printf '%s' "🔑 [$1] Paste $(_secret_keys_words "$2") here, one box each (one use, $3 min): $4"$'\n'"Never in this chat." ;;
    secret_again)  printf '%s' "Link expired? The task's card in the 5dive app makes a new one." ;;
    secret_oss)    printf '%s' "🔑 [$1] needs the $2 key. No one-time link could be made, so it goes in on the server: sudo 5dive secret write $2 --connector=$3 --task=$1 (it asks for the value, hidden). Never in this chat." ;;
    secret_app)    printf '%s' "🔑 [$1] needs the $2 credential. Open this task in the 5dive app (its card on 5dive.ai/dashboard/tasks, or My team in the 5dive app on Telegram) and tap Open secure link. You paste it on a page served by this server, never through 5dive or this chat. Never paste it here." ;;
    secret_box)    printf '%s' "On the box instead: sudo 5dive secret write $1 --connector=$2 --task=$3 (it asks for the value, hidden)." ;;
    secret_either) printf '%s' "Either one writes it and clears this gate by itself." ;;
    secret_button) printf '%s' "🔑 Open secure link" ;;
    *)             return 1 ;;
  esac
}

# DIVE-6856: the partner-box strings. No "5dive", no command, no task id: the
# owner answers with a button or in the partner's app.
_gate_t_partner() {
  local k="$1"; shift
  if [[ "$(_task_gate_lang)" == ru ]]; then
    case "$k" in
      manual_cta)     printf '%s' "✋ Когда сделаете, нажмите ✅ Готово ниже, и вопрос закроется." ;;
      access_cta)     printf '%s' "🔓 Это запрос доступа. Ответьте в приложении." ;;
      onbox_decision|onbox_approval) printf '%s' "Ответьте в приложении." ;;
      p_secret_link)  printf '%s' "🔑 Ключ $1 вставьте по этой ссылке, не в этот чат:" ;;
      p_secret_app)   printf '%s' "🔑 Ключ $1 вставьте в приложении: кнопка ниже → «Ждут вашего ответа» → «Открыть защищённую ссылку». Не в этот чат." ;;
      p_app_button)   printf '%s' "🔑 Открыть приложение" ;;
      *)              return 1 ;;
    esac
    return 0
  fi
  case "$k" in
    manual_cta)     printf '%s' "✋ Tap ✅ Done below once it is handled, which closes this out." ;;
    access_cta)     printf '%s' "🔓 This is an access request. Answer it in the app." ;;
    onbox_decision|onbox_approval) printf '%s' "Answer it in the app." ;;
    p_secret_link)  printf '%s' "🔑 Paste the $1 key at this link, not in this chat:" ;;
    p_secret_app)   printf '%s' "🔑 Paste the $1 key in the app: button below → Waiting for your answer → Open secure link. Not in this chat." ;;
    p_app_button)   printf '%s' "🔑 Open the app" ;;
    *)              return 1 ;;
  esac
}

# DIVE-4412: append to BOTH variants of the gate message — the one that rides the
# keyboard and the one _mirror_post falls back to when Telegram rejects it. Reads
# the caller's `text` / `text_plain` by dynamic scope ON PURPOSE: the alternative
# is two `+=` lines per append, and the defect being fixed here is precisely that
# a line added to one variant and not the other is invisible in the diff. Only the
# markup-DEPENDENT appends touch a single variable, and each says why.
_task_gate_text_both() { # <chunk>
  text+="$1"; text_plain+="$1"
}

_task_gate_reply_markup() { # <row_id> <type> <options> <recommend> <nonce> <channel_type> [label]
  local numid="$1" need_type="$2" options="$3" recommend="$4" human_nonce="$5" channel_type="$6" label="${7:-}"
  [[ -n "$label" ]] && label="[${label}] "
  local np=""; [[ -n "$human_nonce" ]] && np=":${human_nonce}"
  local reply_markup=""
  if [[ "$channel_type" =~ ^(claude|codex|grok|antigravity)$ ]]; then
    if [[ "$need_type" == "decision" && -n "$options" ]]; then
      # DIVE-2233: the decision buttons now carry the per-gate nonce suffix too, exactly
      # like approval/secret/manual. This is what makes a tier-2 decision tap PROVABLE
      # rather than merely asserted — the raw nonce goes into callback_data, which the
      # agent LLM never sees, and comes back as --human-proof.
      #
      # NO PLUGIN CHANGE IS NEEDED, and that is a measured fact, not an assumption: the
      # deployed contract is `TNA_RE = /^tna:(\d+):([^:]+)(?::([0-9a-f]{32}))?$/`, whose
      # nonce group is generic over the token — it was never conditioned on the gate type.
      # Verified against the INSTALLED artifacts (telegram 0.5.35 and 0.5.36 under
      # ~/.claude/plugins/cache), not just the plugins repo. The emitter here was the only
      # type-conditional half of the contract. `$np` is empty for gates that mint no nonce,
      # so the callback_data is byte-identical to today's for every one of them.
      reply_markup=$(printf '%s' "$options" | jq -Rc --arg id "$numid" --arg r "$recommend" --arg p "$label" --arg np "$np" '
        ($r | gsub("^\\s+|\\s+$"; "")) as $rr
        | [ split("|")[] | gsub("^\\s+|\\s+$"; "") | select(length > 0) ] as $o
        | ($o | to_entries
           | sort_by(.value == $rr and ($rr|length)>0 | not)
           | reduce .[] as $e ({rows: [], cur: [], w: 0};
               (($e.value | length) + (if $e.value == $rr and ($rr|length)>0 then 2 else 0 end)) as $len
               | {text: ($p + (if $e.value == $rr and ($rr|length)>0 then "⭐ " + $e.value else $e.value end)), callback_data: ("tna:" + $id + ":" + ($e.key | tostring) + $np)} as $btn
               | if (.cur | length) > 0 and ((.cur | length) >= 3 or (.w + $len + 2) > 24)
                 then {rows: (.rows + [.cur]), cur: [$btn], w: $len}
                 else {rows: .rows, cur: (.cur + [$btn]), w: (.w + $len + 2)}
                 end)
           | .rows + (if (.cur | length) > 0 then [.cur] else [] end)) as $kb
        | if ($kb | length) > 0 then {inline_keyboard: $kb} else empty end' 2>/dev/null) || reply_markup=""
    elif [[ "$need_type" == "approval" ]]; then
      local rl; rl=$(printf '%s' "$recommend" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')
      # DIVE-2354: on a confirm-after-send gate the button that says "Approve" is
      # asking for a claim the human cannot truthfully make — the action is already
      # out. Only the LABELS change; callback_data stays byte-identical
      # (tna:<id>:approved|denied), so every shipped plugin handler is untouched.
      local _bm; _bm=$(db "SELECT COALESCE(gate_mode,'') FROM tasks WHERE id=${numid};" 2>/dev/null || echo "")
      local _yes _no
      _yes=$(_gate_t approve); _no=$(_gate_t deny)
      if [[ "$_bm" == "confirm-after-send" ]]; then _yes=$(_gate_t confirm_after); _no=$(_gate_t not_auth); fi
      local appr='{"text":"'"${label}${_yes}"'","callback_data":"tna:'"${numid}"':approved'"${np}"'"}'
      local deny='{"text":"'"${label}${_no}"'","callback_data":"tna:'"${numid}"':denied'"${np}"'"}'
      case "$rl" in
        approve|approved) appr='{"text":"'"${label}"'⭐ '"${_yes}"'","callback_data":"tna:'"${numid}"':approved'"${np}"'"}'
                          reply_markup='{"inline_keyboard":[['"$appr"','"$deny"']]}' ;;
        deny|denied)      deny='{"text":"'"${label}"'⭐ '"${_no}"'","callback_data":"tna:'"${numid}"':denied'"${np}"'"}'
                          reply_markup='{"inline_keyboard":[['"$deny"','"$appr"']]}' ;;
        *)                reply_markup='{"inline_keyboard":[['"$appr"','"$deny"']]}' ;;
      esac
    elif [[ "$need_type" == "secret" ]]; then
      # DIVE-2411: the ✅ Provided affordance is offered ONLY on a secret gate that
      # names a delivery path — a drop target (secret_key+connector) or an explicit
      # --out-of-band declaration. On a gate with neither, the button MEANS
      # something the message never asked for: "I already put it where you said",
      # on a gate that never said where. Measured on DIVE-2232 — a real human
      # holding the raw nonce tapped it, and the row came back answered, signed,
      # nonced and uid-stamped over an EMPTY payload. Nothing had landed anywhere.
      #
      # THE FIX IS HERE, at the mint/affordance layer, and that placement is the
      # point: the tap that produced the false record landed on a BATCHED six-gate
      # message, and the batcher has no idea what any of the six drops targeted. It
      # could not have known to withhold the button, so it cannot be the layer that
      # decides. This function is called by BOTH the single-gate notify and the
      # batch re-send, and it reads the row, so both are covered without either
      # caller changing.
      #
      # Read from the ROW, not from a parameter: the state that decides is the
      # persisted gate, not what a caller happens to be holding (DIVE-2090).
      #
      # DIVE-6856: and NOT on a drop-target gate either (KEY + connector). There the
      # write closes the gate itself — the secure link, the app's card and `secret
      # write --task` all do — so the button could only ever claim a key that is not
      # there. A partner box's owner tapped it on a key they had never been given, and the
      # seat was told the key was set. `task answer` refuses that tap now for the
      # buttons already in chat; this stops new ones. Out-of-band keeps it: the
      # value goes somewhere this box cannot read, so the tap is the only signal.
      local _oob_row
      _oob_row=$(db "SELECT COALESCE(secret_oob,'') FROM tasks WHERE id=${numid};" 2>/dev/null || echo "")
      if [[ -n "$_oob_row" ]]; then
        reply_markup='{"inline_keyboard":[[{"text":"'"${label}$(_gate_t provided)"'","callback_data":"tna:'"${numid}"':provided'"${np}"'"}]]}'
      else
        reply_markup=""
      fi
    elif [[ "$need_type" == "manual" ]]; then
      reply_markup='{"inline_keyboard":[[{"text":"'"${label}$(_gate_t done)"'","callback_data":"tna:'"${numid}"':done'"${np}"'"}]]}'
    fi
  fi
  printf '%s' "$reply_markup"
}

# DIVE-1968 criterion 3 — THE DELIVERY ASSERTION.
#
# Every branch below records a verdict: an `ok` row, an `error` row, or a
# privileged re-send whose child records one. The bug is what happens when NONE of
# them runs. Measured on this box while reading the residual: of 9 real post-fix
# gates, 5 recorded NEITHER an ok nor an error row — they were filed, they returned
# 0, and they left no trace in the only dataset anyone consults to judge whether
# the gate rail works. That is strictly worse than a logged failure. A logged
# failure is a bug report; silence is indistinguishable from success, and it is
# what let this whole class survive a live end-to-end verification of DIVE-1927.
#
# So the delivery verdict is now MANDATORY rather than emergent. If the inner path
# returns without any delivery row, we synthesise the missing verdict (error, with
# a detail that names the hole rather than guessing a cause), warn loudly at the
# filer, and downgrade a bare `return 0` to rc 3 — FILED, NOT NOTIFIED. rc 3 is an
# existing, handled contract: the gate row stands and is answerable on the
# dashboard, gate_pinged_at stays NULL, and the re-nag sweep escalates it. That
# matters more than the log line: an unrecorded delivery used to also claim the
# ping, which suppressed the one mechanism that would have rescued it.
#
# Deliberately a wrapper around the unchanged body: the invariant is "no exit from
# this function without a verdict", and a wrapper enforces it for the four exits
# that exist today AND for whichever ones get added later — which is the actual
# failure mode, since none of today's exits was written intending to be silent.
# The verdict FOLLOWS THE DELIVERY STATE — it is not assumed from the silence. Two
# different holes hide behind "no row", and collapsing them would have traded a
# missing row for a WRONG one:
#   * delivered, unrecorded  -> the send was confirmed (TASK_SEND_DELIVERED=1) and
#     only the bookkeeping is missing. Backfill the `ok` row. This is the larger
#     half of the measured 5, and calling it a failure would have manufactured
#     error rows for gates that reached their human — re-contaminating the dataset
#     with the opposite bias, on the very ticket about a mis-measured one.
#   * neither delivered nor recorded -> nobody can show a human was reached.
#     Synthesise the error row and downgrade rc 0 to 3.
# Found by two pre-existing tests (gate_channelless_escalation, gate_filer_own_channel)
# going red against the first cut, which asserted on the row alone. They were right
# and the assertion was wrong: both drive a stubbed send that reports DELIVERED,
# which is exactly the delivered-but-unrecorded shape. Both pass UNCHANGED here —
# that they were not edited to accommodate this diff is the point.
#
# DIVE-2011: the assertion now fences the LEAD-ROUTE rail too, by dispatch rather
# than by a second copy. A routed gate never reached this wrapper at all — it sent
# its handoff inline and `return`ed before the notify path was called — so
# "no exit without a delivery verdict" was true of the human ping ONLY, on the
# rail that now carries most builder gates. Measured: DIVE-1989's approval gate was
# filed and lead-cleared inside the post-assertion window and gate-notify.log holds
# nothing for it. One wrapper, two deliverers: a parallel assertion would be a
# second thing to go inert, which is the failure mode of the thing being fixed.
task_need_notify() {
  # DIVE-4413: one gate, one delivery attempt, one receipt. TASK_SEND_TARGETS is
  # read by `task need` AFTER this returns, so it has to be scoped to THIS gate.
  # In the one-shot CLI it starts empty and a reset looks redundant; in the
  # heartbeat re-nag and the /inbox batch — both of which drive this function in
  # a loop inside a single process — a held gate that sends nothing would
  # otherwise inherit the previous gate's destination and the filer would be told
  # a confident wrong chat. Reset where the attempt begins, not where it lands.
  TASK_SEND_TARGETS=""
  TASK_GATE_DELIVERY_ROWS=0
  TASK_SEND_DELIVERED=0
  local _rc=0
  # DIVE-3342: STAMP the gate's human owner here, once, before any delivery — the
  # one point both the routed and unrouted filing paths pass through. Recorded
  # rather than re-derived at send time for the DIVE-3171 reason: agents_org and
  # human_agents are both writable state, so a chart edit between filing and the
  # 24h rail expiry would silently move a live gate to a different person, and the
  # row would have no witness to what the routing DECIDED. Never overwrites an
  # existing value (an explicit `--owner=` or an earlier stamp on a re-nagged
  # gate); empty when nobody resolves, which is a real answer and not a broadcast.
  _task_stamp_human_owner "$1" || true
  if [[ -n "${TASK_GATE_ROUTE_TO:-}" ]]; then
    _task_need_route_deliver "$@" || _rc=$?
  else
    _task_need_notify_deliver "$@" || _rc=$?
  fi
  if (( ${TASK_GATE_DELIVERY_ROWS:-0} == 0 )); then
    if [[ "${TASK_SEND_DELIVERED:-0}" == "1" ]]; then
      _task_gate_delivery_log ok "$1" "${TASK_CH_CHAT:-}" "${TASK_SEND_MESSAGE_IDS%%,*}" \
        "confirmed send, backfilled by the delivery assertion (the notify path recorded no row of its own)"
    else
      _task_gate_delivery_log error "$1" "" "" \
        "no delivery verdict recorded by the notify path (rc=${_rc}) and no confirmed send; delivery is UNVERIFIABLE, treating as unnotified"
      warn "$1: gate delivery is UNVERIFIABLE — the notify path exited (rc=${_rc}) with neither a confirmed send nor a recorded verdict, so nobody can show a human was reached. Treated as FILED UNNOTIFIED: the re-nag will escalate it. $(_task_gate_answer_where "$1")"
      (( _rc == 0 )) && _rc=3
    fi
  fi
  return $_rc
}

# DIVE-2011 — the LEAD-ROUTE rail's deliverer, the routed twin of
# _task_need_notify_deliver. Same wrapper, same telemetry, same rc contract.
#
# What it replaces, verbatim from the branch it was lifted out of:
#
#   ( 5dive agent send "$_reviewer" "$_hmsg" --from="$actor" >/dev/null 2>&1 & ) || true
#   ok "$ident routed to $_reviewer ..."
#
# Three defects in two lines, and the third is the one that hides the other two:
# the send is backgrounded, both streams go to /dev/null, and `|| true` sits
# outside the subshell — so its exit status is not merely ignored, it is
# STRUCTURALLY UNOBSERVABLE. "routed to X" printed whether or not X existed, was
# running, or had a live tmux pane to inject into.
#
# The fix has to survive one hard constraint: `5dive agent send` waits up to 45s
# for the receiver's input prompt (wait_agent_input_ready) and a BUSY-but-healthy
# peer burns that whole budget. So neither of the two obvious fixes works —
# a synchronous send stalls the filer for the better part of a minute on the
# COMMON case, and a `timeout`-truncated one kills the child DURING the readiness
# wait, i.e. before the inject, converting a delivered handoff into a lost one.
# Making the send observable must not make it worse.
#
# So: observe the FAST FAILURES synchronously and let the slow tail run detached.
# Every shape we actually care about — unknown agent (require_agent), dead tmux
# session (E_NOT_RUNNING), sudo denied (the DIVE-1337 scoped-a2a gap), CLI absent
# — is decided in well under a second, BEFORE the readiness wait. A short poll on
# the child's own rc therefore catches all of them at the filer, while a peer that
# is merely mid-turn is left to finish in the background.
#
# THE CHILD WRITES THE ROW, not the parent, and writes its rc file only AFTER the
# row lands — so "parent observed an rc" implies "the row is already on disk", and
# there is exactly one writer per gate with no double-count. The parent credits
# TASK_GATE_DELIVERY_ROWS for the same reason the privileged re-send does: the row
# exists, it was just written one process over, and re-logging here would
# re-inflate the very telemetry DIVE-1968 spent a round decontaminating.
#
# The in-flight case is reported as in-flight, NOT as delivered and NOT as failed.
# Calling it a failure would manufacture error rows for healthy busy peers — the
# opposite-direction bias, on the ticket about a mis-measured dataset — and calling
# it delivered is the lie being removed. TASK_GATE_ROUTE_STATE carries the three
# states out to the caller's ok line, so the printed claim never exceeds what was
# observed. rc stays on the existing 0/3 contract (3 = filed, NOT notified) rather
# than minting a new code the human path's callers would not recognise.
TASK_GATE_ROUTE_TO=""
TASK_GATE_ROUTE_ROLE=""
TASK_GATE_ROUTE_STATE=""
_task_need_route_deliver() {
  local ident="$1" need_type="$2" ask="$3" options="${4:-}" recommend="${5:-}"
  local reviewer="${TASK_GATE_ROUTE_TO:-}" filer="${TASK_GATE_FILER:-}"
  local role="${TASK_GATE_ROUTE_ROLE:-review}"
  TASK_GATE_ROUTE_STATE="failed"
  [[ -n "$reviewer" ]] || return 3

  # ── DIVE-3474 arm 2 — THE GATE QUEUES; IT DOES NOT INTERRUPT ────────────────
  #
  # THE COST IS THE WAKE, NOT THE MESSAGE. Measured 2026-08-12: 222 a2a sends,
  # 387 KB fleet-wide in 24h — under 0.5% of fleet burn. Length is not the
  # quantity to attack. What is expensive is that every inbound to a NON-FRESH
  # seat (main, marketing) starts a turn that re-sends that seat's whole
  # accumulated window, and `5dive agent send` below is exactly that event.
  #
  # AND THE GATE ITSELF STAYS. The obvious "fix" — auto-apply when the lead would
  # only have agreed with the filer — is refuted by the board's own number: of
  # 121 answered gates, 54 returned exactly the filer's recommendation, so
  # auto-applying would have been WRONG on the other 67. A gate that disagrees
  # with its filer 55% of the time is doing real work. Same decision, same
  # record, same clearer: only the INTERRUPT is removed.
  #
  # So the default is to leave the gate where the reviewer will find it on its
  # next natural wake (`5dive task queue`, and the wake preamble that names it)
  # rather than to manufacture a wake for it. `--urgent` is the filer's explicit
  # opt-out, and it is a SEPARATE FIELD from --recommend on purpose: "I think this
  # cannot wait" and "I think the answer is X" are different claims, and the
  # measured 54/121 is precisely what happens when the second is read as the first.
  #
  # WHY THIS IS NOT A LOST DECISION, which is the failure mode a queue invites:
  # the row is already blocked + pending, so it is on the board, in the digest, in
  # `task queue --for=<reviewer>`, and the heartbeat gate re-nag still escalates an
  # unanswered routed gate — over the agent rail first and to the paired human
  # after _HB_GATE_AGENT_RAIL_HOURS. Nothing here shortens that ladder; it only
  # declines to fire the FIRST rung at file time.
  if [[ "${TASK_GATE_ROUTE_URGENT:-0}" != "1" ]]; then
    TASK_GATE_ROUTE_STATE="queued"
    _task_gate_delivery_log ok "$ident" "queue:${reviewer}" "" \
      "lead-route gate QUEUED for ${reviewer} (${role}) — no a2a send, no wake (DIVE-3474); answerable from the queue at their next turn"
    TASK_GATE_DELIVERY_ROWS=$(( ${TASK_GATE_DELIVERY_ROWS:-0} + 1 ))
    return 0
  fi
  # The ident, not the row id: _task_gate_delivery_log resolves numeric ids with a
  # DB read, and the detached child must not touch the store the parent is writing.
  local msg="🧭 [${ident}] routed to you for ${role} (${need_type} gate). ${ask}"
  [[ -n "$options" ]]   && msg+=" Options: ${options}."
  [[ -n "$recommend" ]] && msg+=" ${filer} recommends: ${recommend}."
  msg+=" Resolve: 5dive task answer ${ident} --value=\"<choice>\" — or re-file to escalate to the human."
  if ! command -v 5dive >/dev/null 2>&1; then
    TASK_NOTIFY_FAIL_REASON="the 5dive CLI is not on PATH here, so the handoff to ${reviewer} could never be sent"
    _task_gate_delivery_log error "$ident" "agent:${reviewer}" "" \
      "lead-route handoff to ${reviewer} not attempted: no 5dive CLI on PATH" \
      "the gate stands and the re-nag escalates it"
    return 3
  fi
  local _d; _d=$(mktemp -d "${TMPDIR:-/tmp}/5dive-gate-route.XXXXXX" 2>/dev/null) || _d=""
  if [[ -z "$_d" ]]; then
    # No scratch dir means no rc channel, so the send would be unobservable again.
    # Send it anyway (delivery beats measurement) but record the blind spot as what
    # it is rather than claiming a verdict we cannot have.
    # DIVE-3318: a one-way machine notice nobody replies to is not a round — see
    # a2a_round_guard. NOT a sender exemption; never set this by hand.
    ( _5DIVE_SYSTEM_NOTICE=1 _5DIVE_A2A_NOTIFY=1 5dive agent send "$reviewer" "$msg" --from="$filer" >/dev/null 2>&1 & ) || true
    TASK_GATE_ROUTE_STATE="inflight"
    _task_gate_delivery_log error "$ident" "agent:${reviewer}" "" \
      "lead-route handoff to ${reviewer} dispatched UNOBSERVED: no writable scratch dir for the send's exit status" \
      "the gate stands and the re-nag escalates it"
    return 0
  fi
  # Detached so it outlives this command, but no longer mute: the child logs the
  # terminal verdict itself, then publishes its rc, then cleans up its own dir (so
  # cleanup has a single owner and cannot race the parent's poll).
  ( {
      local _crc=0 _cout=""
      # DIVE-3318: a one-way machine notice nobody replies to is not a round — see
      # a2a_round_guard. NOT a sender exemption; never set this by hand.
      _cout=$(_5DIVE_SYSTEM_NOTICE=1 _5DIVE_A2A_NOTIFY=1 5dive agent send "$reviewer" "$msg" --from="$filer" 2>&1) || _crc=$?
      if (( _crc == 0 )); then
        _task_gate_delivery_log ok "$ident" "agent:${reviewer}" "" \
          "lead-route handoff delivered to ${reviewer} (${role}) via 5dive agent send"
      else
        _task_gate_delivery_log error "$ident" "agent:${reviewer}" "" \
          "5dive agent send to ${reviewer} failed rc=${_crc}: ${_cout//$'\n'/ }" \
          "the gate stands and the re-nag escalates it"
      fi >/dev/null 2>&1
      printf '%s' "$_crc" >"${_d}/rc" 2>/dev/null || true
      sleep 5; rm -rf "$_d" 2>/dev/null || true
    } & ) || true
  # Bounded observation window. 3s is comfortably past every fast-failure shape
  # above and far short of the 45s readiness wait, so it separates "cannot deliver"
  # from "not delivered YET" without paying for the latter.
  local _w=0 _rc=""
  while (( _w < 30 )); do
    if [[ -s "${_d}/rc" ]]; then _rc=$(cat "${_d}/rc" 2>/dev/null) || _rc=""; break; fi
    sleep 0.1; _w=$((_w+1))
  done
  # The child owns the row in every branch below; credit it so the wrapper's
  # assertion does not synthesise a duplicate (see the privileged re-send).
  TASK_GATE_DELIVERY_ROWS=$(( ${TASK_GATE_DELIVERY_ROWS:-0} + 1 ))
  if [[ -z "$_rc" ]]; then
    TASK_GATE_ROUTE_STATE="inflight"
    return 0
  fi
  if [[ "$_rc" == "0" ]]; then
    TASK_SEND_DELIVERED=1
    TASK_GATE_ROUTE_STATE="delivered"
    return 0
  fi
  TASK_GATE_ROUTE_STATE="failed"
  TASK_NOTIFY_FAIL_REASON="the handoff send to ${reviewer} failed (rc=${_rc})"
  warn "${ident}: the lead-route handoff to ${reviewer} FAILED (5dive agent send rc=${_rc}) — the gate is filed and routed on the record but ${reviewer} was NOT pinged. The re-nag escalates it (<=15 min); answerable now with: 5dive task answer ${ident}"
  return 3
}

# ── DIVE-4154 arm D — THE UNDO WINDOW, ON THE PHONE PING ONLY ────────────────
#
# Measured on gate_history, the 30-day window to 2026-09-09 (DIVE-4150): of 193
# human-facing gates, 138 were WITHDRAWN BY THE FILING SEAT ITSELF after the
# phone had already rung — median 1.0 min, 76 inside 2 minutes, 104 inside 15.
# The system pages first and thinks later; the seat then retracts. Those pages
# bought the human nothing: by the time he looked, the question was gone.
#
# WHAT IS HELD IS THE PUSH NOTIFICATION, AND NOTHING ELSE. The gate row is
# written, blocked and pending BEFORE this function is reached, so at file time it
# is already on the dashboard "Needs you" card, in `5dive task inbox`, in
# `task queue`, in the digest, and answerable by `5dive task answer`. The only
# thing that waits is the buzz in his pocket. A withdrawal inside the window
# therefore pages NOBODY, and a gate that survives the window pages exactly as it
# does today, with the same text and the same buttons.
#
# WHY NOT LONGER, when 104 of 138 land inside 15 minutes: because the false-page
# saving is not the only axis. A REAL gate delayed 15 minutes is a real cost, and
# the withdrawal distribution is front-loaded hard enough (median 1.0 min) that
# 2 minutes already takes 76 of the 138 — over half the win for an eighth of the
# delay. Widen it later against a measurement, not against this comment.
#
# THE TWO SKIPS ARE THE FILER SAYING "THIS CANNOT WAIT", in the two vocabularies
# that exist: `--urgent` on the gate, and `priority=urgent` on the row. Neither is
# inferred from the ask text — that is the keyword-floor mistake this row's arm C
# is deleting, and re-introducing it here would be the same defect wearing a
# different hat.
#
# THIS IS NOT THE ONLY DELIVERY PATH. If the box dies inside the window the child
# dies with it and the ping is lost — which is why the loss is bounded rather than
# unhandled: gate_pinged_at stays NULL, so the heartbeat's 15-minute gate re-nag
# treats the row exactly as it treats any filed-unnotified gate and escalates it.
# The window can delay a page; it cannot swallow one.
_GATE_UNDO_WINDOW_SECS=120

# DIVE-4174 sizing: a LONGER window for the gate types no routing arm can ever
# take off the phone. `manual` is human-only by definition and `secret` must be
# delivered by a human, so for these two the question is never "route it better",
# only "how long before the phone rings". Measured over the frozen 30-day window,
# on manual+secret human-facing gates (pages removed / gates lodar ANSWERED that
# get delayed): 2m 10/0 · 5m 13/0 · 10m 17/0 · 15m 20/0 · 30m 21/0.
#
# **Zero cost at every size** — he answered 1 of the 38 type-default gates in the
# window and it falls outside all of them — so this is priced on the take alone.
# 14m nearly doubles the 2m take (10 -> 18) and 30m adds one more, which is where
# it flattens; the 15m row is not taken, for the re-nag reason below. A FLEET-WIDE 15m raise was the alternative and is strictly worse: 104
# removed but 12 gates he answered delayed. Targeted beats global here.
#
# Sealed like the base constant, and for the same reason (agents hold
# NOPASSWD:ALL): no write path, and the env override is clamped against whichever
# ceiling applies to THIS gate — see the clamp below, which would otherwise knock
# a long type window straight back to 120 and silently make this a no-op.
#
# 840, NOT 900, AND THE 60s IS THE POINT (quinn, DIVE-4154 iteration 1). The
# heartbeat re-nags a filed-unnotified gate at `gate_pinged_at IS NULL AND
# need_asked_at <= now-15 minutes` (the re-nag WHERE clause in cmd_heartbeat.sh;
# its constant is deliberately NOT named here — see the note on the clamp below).
# At a
# 900s ceiling the buttoned ping and the re-nag become eligible in the same
# second, so a manual/secret gate's FIRST contact could be the recovery path
# rather than the normal ping — and the re-nag is a plainer message. The intent
# is the opposite: the re-nag stays what this page's own loss case calls it, the
# net under a ping lost to a dead box, never the first contact on a healthy one.
# Priced before changing it: exactly ONE manual/secret withdrawal in the 30-day
# window lands in (840s, 900s], so the margin costs one page of take (19 -> 18)
# and buys back the whole ordering guarantee. Graded structurally, not by
# literal, in gate_undo_window_unit arm 11b — a later raise past the re-nag
# reds there.
_GATE_UNDO_WINDOW_SECS_HUMAN_ONLY=840

# ── DIVE-4365 part 2 — EVERY HUMAN-BOUND GATE LANDS ON THE LEAD FIRST ────────
#
# DIVE-4154's window asks "will the FILER take this back?". That catches the 138
# self-withdrawals it was priced on and cannot catch the shape that produced this
# row: a gate the filer still believes in, that a LEAD can see is false. On
# DIVE-4359 (2026-09-12) dev3 filed a tier-2 `secret` gate for a value we INVENT
# and place with credentials the box already holds. The filer never withdrew it —
# it was correct by every check the filer could run — the phone rang, and the lead
# then did the step itself in one command. A window that only the filer can close
# was open the whole time and bought nothing.
#
# So the hold gets a SECOND closer. The ping is held until the lead has acted —
# cleared the gate, withdrawn it, or forwarded it (`task need <id> --escalate`,
# which skips the hold outright) — or 30 minutes elapse, whichever is first. The
# lead is queued at file time exactly like today's lead-routed gates, so this
# costs no wake (DIVE-3474: the cost is the wake, not the message).
#
# WHAT IS HELD IS STILL THE PUSH NOTIFICATION AND NOTHING ELSE — every property
# DIVE-4154's page above asserts holds unchanged here: the row is written,
# blocked and pending BEFORE the hold, so it is already on the dashboard, in
# `task inbox`, in `task queue` and answerable by `task answer`. The gate does not
# wait for the lead; only the buzz does.
#
# 10 MINUTES, AND THE FLOOR IS THE LEAD'S DISPATCH, NOT THE CEILING (lodar,
# 2026-09-13: "30 minutes seems way to long tho" — DIVE-4420). The hold buys the
# lead ONE dispatch to look at the row; the lead is queued at file time and a
# non-fresh seat is re-dispatched every 15 minutes, a fresh one sooner, so a
# second and a third window buy re-reads of a row already read, paid for by the
# person waiting. Ten minutes is what the catch actually costs; the rest was the
# ceiling's slack, and the ceiling is not the thing being priced. The two skips
# are the filer's explicit urgency, unchanged. A spend/human_tap/brand gate still
# reaches the person — after the lead has had the window to catch a false one,
# which is the whole re-ordering: today the human is rung FIRST and the lead
# reads about it afterwards. Nothing here can stop a gate; it can only decide who
# reads it first.
#
# IT IS NOW SHORTER THAN EITHER TYPE WINDOW, WHICH IS THE ASK. At 1800s this
# ceiling was the LONGEST of the three and replaced them; at 600s it is the
# shortest, so a manual/secret tier-2 gate's withdraw-before-ping window is 600s
# and no longer 840s. That is a real narrowing of the DIVE-4154 window on exactly
# the human-bound gates it was widened for, and it is taken deliberately: the ask
# was a shorter wait before the phone rings, and the withdrawal window cannot be
# longer than the wait it sits inside. The filer keeps every other closer — the
# row is blocked and answerable the instant it is written.
#
# ORDERING AGAINST THE RE-NAG. At 600s the hold clears the heartbeat's own
# 15-minute never-pinged re-nag by 300s on its own, so the ordering the
# 840-not-900 sizing protects one layer down holds here without help. The sweep's
# DIVE-4365 exclusion (cmd_heartbeat.sh, that clause) is tightened in step to sit
# 60s past this hold rather than three windows past it — a gate whose hold child
# died with its box is then re-nagged at the sweep's normal 15 minutes instead of
# 31. The exclusion is slack at this size and load-bearing again the moment
# anyone raises the hold back; it is graded structurally, not by literal.
# Cited by FILE and clause, never by identifier — a comment naming another
# module's global creates a real lazy-dispatch load edge (see the note on the
# clamp below).
_GATE_LEAD_REVIEW_HOLD_SECS=600

# ── DIVE-4424 — THE HOLD IS A STATE OF THE ROW, AND EVERY SURFACE MUST SAY SO ──
#
# lodar, Telegram 2026-09-13, running 0.36.0 on exact-swallow: "you hold a human
# gate for 30 minutes for review before pinging a human but it still activates
# human inbox in telegram. is it a bug or feature". Shipped as designed, and the
# design is wrong for the phone. The block above is explicit that ONLY the push is
# held — the row is live in `task inbox`, in the /inbox digest and on the
# dashboard from the instant it is filed. On a phone a "needs you" line is
# indistinguishable from a ping, so the human is invited to answer a gate the lead
# is about to clear: the false-gate cost the hold exists to remove, re-entering
# through the listing instead of the buzz.
#
# FIXED BY MARKING, NOT BY HIDING. The alternative — drop the gate from the
# human's surfaces until the hold ends — was rejected: a human who opens the inbox,
# sees nothing, and is then pinged for a gate filed ten minutes earlier has been
# lied to about the queue. Marking costs one line and is honest.
#
# THE HOLD HAS NO COLUMN. It is DERIVED — tier 2, never pinged, still unanswered,
# younger than the window, and none of the skips. Until this row only the
# deliverer knew how to compute it, so a renderer that wanted to say "with the
# lead" would have had to restate the rule: the two-copies-that-disagree shape
# DIVE-3171 names, and the one the inbox predicates one file over are built to
# avoid. So the three functions below are THE copy, and both the deliverer and
# every renderer call them.
#
# NOTE THE DIRECTION OF EVERY FALLBACK. An unreadable age, a missing lead, an
# unresolvable window: all read as NOT HELD, i.e. the row renders as the human's,
# which is what it becomes anyway when the hold expires. Unreadable state may only
# ever move a gate TOWARD the person — the same invariant the deliverer keeps, for
# the same reason.

# The lead a tier-2 gate's ping is queued for while it is held. Empty when none
# resolves, which the deliverer treats as "the lead declined to act" and the
# renderers as "your lead" — both fail toward the human.
_task_gate_lead_reviewer() {
  local ident="$1" _hf _lead=""
  _hf=$(db "SELECT COALESCE(NULLIF(gate_filed_by,''),NULLIF(created_by,''),assignee,'') FROM tasks WHERE ident=$(sqlq "$ident");" 2>/dev/null || echo "")
  _lead=$(_gate_route_reviewer "$_hf" 2>/dev/null) || _lead=""
  [[ -n "$_lead" ]] || { _lead=$(_task_resolve_gate_notifier "$_hf" 2>/dev/null) || _lead=""; }   # DIVE-4823: the gate filer's team
  printf '%s' "$_lead"
}

# Seconds this gate's phone ping is held for LEAD REVIEW; 0 when it is not a lead
# hold at all. Delegates to the window resolver above rather than re-deriving:
# for a tier-2 row that function IS the lead hold (it swaps the ceiling for
# _GATE_LEAD_REVIEW_HOLD_SECS and then applies the kill switch, the clamped env
# override and both urgency skips), so a change to any of those reaches the
# renderers in the same commit. Tier 0/1 return 0 — their DIVE-4154 window is a
# filer's undo window, not a lead review, and nobody's phone is waiting on it.
_task_gate_lead_hold_secs() {
  local ident="$1" _gtier
  _gtier=$(db "SELECT COALESCE(NULLIF(tier,''),'2') FROM tasks WHERE ident=$(sqlq "$ident");" 2>/dev/null || echo "")
  [[ "$_gtier" == "2" ]] || { printf '0'; return 0; }
  _task_gate_undo_window_secs "$ident"
}

# THE PREDICATE. Prints "<lead>\x1f<hh:mm>\x1f<iso>" — the holder, the local
# wall-clock time the hold ends, and the same instant in UTC for a machine — when
# this gate is inside its lead-review hold. Prints NOTHING otherwise, so a caller
# can branch on emptiness alone.
#
# `gate_pinged_at IS NULL` is the receipt, not a flag: the deliverer stamps it
# when the ping actually goes out, so a hold whose child died with its box reads
# as still-held here and expires on the clock, exactly as the heartbeat's re-nag
# clause assumes one layer up.
_task_gate_in_lead_hold() {
  local ident="$1"
  [[ -n "$ident" ]] || return 0
  local secs; secs=$(_task_gate_lead_hold_secs "$ident")
  [[ "$secs" =~ ^[0-9]+$ ]] && (( secs > 0 )) || return 0
  # One query for the whole row-shaped half of the rule. An age we cannot read
  # comes back empty and falls out below — not held.
  local row
  row=$(db "SELECT CAST((julianday('now')-julianday(need_asked_at))*86400 AS INT)
                 ||x'1f'||strftime('%H:%M', need_asked_at, '+${secs} seconds', 'localtime')
                 ||x'1f'||strftime('%Y-%m-%dT%H:%M:%SZ', need_asked_at, '+${secs} seconds')
              FROM tasks
             WHERE ident=$(sqlq "$ident")
               AND need_type IS NOT NULL
               AND need_answered_at IS NULL
               AND status NOT IN ('done','cancelled')
               AND need_asked_at IS NOT NULL
               AND gate_pinged_at IS NULL;" 2>/dev/null || printf '')
  [[ -n "$row" ]] || return 0
  local age until_hm until_iso rest
  age="${row%%$'\x1f'*}"; rest="${row#*$'\x1f'}"
  until_hm="${rest%%$'\x1f'*}"; until_iso="${rest#*$'\x1f'}"
  [[ "$age" =~ ^[0-9]+$ ]] || return 0
  (( age < secs )) || return 0
  [[ -n "$until_hm" && -n "$until_iso" ]] || return 0
  printf '%s\x1f%s\x1f%s' "$(_task_gate_lead_reviewer "$ident")" "$until_hm" "$until_iso"
}

# The one line every human-facing renderer prints for a held gate, so the box,
# the JSON note and the Telegram digest cannot drift into three wordings.
# $1 = lead (may be empty), $2 = hh:mm.
_task_gate_lead_hold_line() {
  printf '⏳ with %s until %s — yours if unanswered' "${1:-your lead}" "$2"
}

# Seconds to hold this gate's phone ping. 0 = ping now.
# Reads the row's priority, so it must be called AFTER the gate UPDATE commits —
# which is the case: task_need_notify runs after cmd_task_need's write.
_task_gate_undo_window_secs() {
  local ident="$1"
  # The CEILING for this gate, resolved by type BEFORE anything else reads it:
  # both the default and the clamp below are relative to it. Resolving it after
  # the clamp is the bug this ordering exists to prevent.
  local _ntype _ceil="$_GATE_UNDO_WINDOW_SECS"
  _ntype=$(db "SELECT COALESCE(need_type,'') FROM tasks WHERE ident=$(sqlq "$ident");" 2>/dev/null || echo "")
  case "$_ntype" in manual|secret) _ceil="$_GATE_UNDO_WINDOW_SECS_HUMAN_ONLY" ;; esac
  # DIVE-4365 part 2: a HUMAN-BOUND gate (tier 2 — the only tier whose ping is a
  # phone ping) gets the lead-review ceiling instead. It REPLACES the type window
  # above rather than competing with it, in both directions — since DIVE-4420 it
  # is SHORTER than both, so on a manual/secret tier-2 gate this line narrows the
  # withdraw-before-ping window from 840s to 600s. Deliberate; see the constant.
  # Read from the ROW, like `gate_urgent` below and for the same reason: the tier
  # is committed before the deliverer runs on both paths, and a column cannot be
  # lost by a call site forgetting to re-export it. Tier 1 and tier 0 keep the
  # DIVE-4154 windows untouched — a lead-routed gate never rings a phone, so
  # holding it would delay a seat that is polling anyway for no saving at all.
  local _gtier; _gtier=$(db "SELECT COALESCE(tier,2) FROM tasks WHERE ident=$(sqlq "$ident");" 2>/dev/null || echo "")
  # DIVE-5448: A HUMAN-BOUND SECRET GATE IS NOT HELD AT ALL. The lead review is
  # there so a lead can catch a gate the human should never see — and a tier-2
  # secret is the one gate a lead cannot do anything useful with: the value is
  # the owner's (a key a lead could invent was filed --self-minted and is tier 1
  # already), nobody but a human may answer it, and the owner is usually the one
  # who just asked for the box. Measured on divine-owl 2026-10-03: lodar asked
  # olivia for a secret box, she filed it correctly, and the alert sat 2.5 min
  # behind a lead review while he wrote "I don't see it, is it a bug?". Holding
  # it only delays the person it is for, so it pings now, like --urgent.
  [[ "$_gtier" == "2" && "$_ntype" == "secret" ]] && { printf '0'; return 0; }
  [[ "$_gtier" == "2" ]] && _ceil="$_GATE_LEAD_REVIEW_HOLD_SECS"
  local secs="${_5DIVE_GATE_UNDO_WINDOW_SECS:-$_ceil}"
  # An explicit numeric override (harnesses, and the operator escape hatch) wins,
  # but a non-numeric one is a typo, not a policy — fall back rather than defer
  # forever on a garbage value.
  [[ "$secs" =~ ^[0-9]+$ ]] || secs="$_ceil"
  # THE OVERRIDE MAY ONLY EVER SHORTEN THE HOLD, NEVER LENGTHEN IT. This is the
  # sealed human-capability constant's seal (need.sh, DIVE-2241/2131) applied to
  # a duration: agents
  # hold NOPASSWD:ALL, so an unclamped env var IS a write path to the constant,
  # and the write an agent wants is upward — set it to a week and a gate it does
  # not want answered never reaches the phone at all. Clamping down keeps every
  # legitimate use (harnesses pass 0, an operator shortens) and leaves the mute
  # unreachable. It is arm D's form of the row's invariant: a knob may only ever
  # move a gate TOWARD the phone, never away from it.
  #
  # WHY NEITHER OF THOSE TWO CONSTANTS IS SPELLED OUT ABOVE (quinn, iteration 2).
  # The lazy-dispatch dep scanner is a blunt token match over the WHOLE file,
  # comments included (scripts/lib/lazy-dispatch.sh: "matching every word costs
  # us some phantom edges and misses none"). So a comment here that cites another
  # module's global BY NAME creates a real load edge out of task__notify — and
  # task__notify is preloaded by task__dispatch, i.e. by every `task` verb. The
  # first draft of this file named both, which pulled cmd_heartbeat and task__need
  # (and transitively cmd_goal, cmd_objective, cmd_selfupdate, task__loops) into a
  # plain `task ls`: 6 modules to 12, and the load-path ratio arm red. Cite the
  # FILE and the clause, never the identifier. Graded by arm 12 in
  # tests/gate_undo_window_unit.sh.
  (( secs > _ceil )) && secs="$_ceil"
  # Kill switch. `off` restores the pre-DIVE-4154 ping byte for byte and needs no
  # release to take effect, same contract as `task pfr-autoclear`.
  local pref; pref=$(_task_pref_get gate_undo_window 2>/dev/null || echo ""); pref="${pref:-on}"
  [[ "$pref" == "off" ]] && { printf '0'; return 0; }
  # The filer said it cannot wait, in the three vocabularies that exist.
  #
  # READ `gate_urgent` FROM THE ROW, not only the env var. `TASK_GATE_ROUTE_URGENT`
  # is exported at exactly one call site — the ROUTED branch — so a gate bound for
  # the HUMAN never saw it, and `--urgent` on a human-bound gate was silently
  # ignored by this window. That is the half of the skip nobody was told was
  # missing, and it is the half that matters: the routed rail goes to a seat that
  # is polling anyway, while the human path is the one a 2-minute hold delays.
  # Found by ops's condition on DIVE-4174 — "verify, do not assume, that the urgent
  # skip bypasses the window" — which is the precondition for RAISING the window at
  # all. At 120s the exposure is small; at 300s or 900s it would delay every gate
  # whose filer explicitly said it could not wait.
  #
  # The row column is the right source rather than more env plumbing: the schema
  # already calls `gate_urgent` "the filer's explicit" signal, it is written before
  # the deliverer runs on both paths, and a column cannot be lost by a call site
  # forgetting to re-export it — which is exactly how this went missing.
  [[ "${TASK_GATE_ROUTE_URGENT:-0}" == "1" ]] && { printf '0'; return 0; }
  local _gu; _gu=$(db "SELECT COALESCE(gate_urgent,0) FROM tasks WHERE ident=$(sqlq "$ident");" 2>/dev/null || echo 0)
  [[ "$_gu" == "1" ]] && { printf '0'; return 0; }
  local prio; prio=$(db "SELECT COALESCE(priority,'') FROM tasks WHERE ident=$(sqlq "$ident");" 2>/dev/null || echo "")
  [[ "$prio" == "urgent" ]] && { printf '0'; return 0; }
  printf '%s' "$secs"
}

# DIVE-4244: A DETACHED CHILD MUST HOLD NO DESCRIPTOR OF ITS CALLER'S.
#
# `{ ...; } >/dev/null 2>&1 &` redirects the child's OWN 0/1/2 and nothing else.
# It cannot close what bash had ALREADY duplicated before the fork. A restorable
# redirection on a shell-function call — `<the gate filer> >/dev/null`, the shape
# at cmd_objective.sh:1012 — makes bash dup the caller's stdout to a descriptor
# at or above 10 and hold that dup open for the whole length of the call. The
# hold child forks inside that call, inherits the dup, and so keeps the WRITE end
# of the caller's `$(...)` pipe open for the entire window. The caller is reading
# that pipe: it blocks until the ping fires. A 120s hold therefore became 120s of
# added latency on every command substitution that captures a gate-filing
# command, which is how a background hold turned into a foreground wait.
#
# MEASURED (DIVE-4244, 2026-09-10): tests/objective_replan_unit.sh 24.1s -> 732s
# on main, six gate-filing arms x one full window each; both full shards, 1.3s
# apart, i.e. deterministic. It reds main's full sweep, and a red on main's tip
# re-refuses every merged row's close and the release cut.
#
# So redirecting 0/1/2 is necessary and NOT sufficient. The saved dups have no
# names to close by, and their numbers are an internal detail of bash, so they
# are closed by ENUMERATION of the child's own table. /proc/self/fd, not $$ —
# inside a subshell `$$` still reads the PARENT's pid, which would enumerate the
# wrong process and leave the leak exactly as it was.
#
# Two descriptors are deliberately spared: 255 is bash's own handle on the
# running script, and BASH_XTRACEFD is where a tracing harness is writing. Both
# belong to this child, neither is a caller's pipe. Everything else above 2 is,
# by construction, something the child was never given on purpose.
_task_detach_inherited_fds() {
  local _f _n
  for _f in /proc/self/fd/*; do
    _n="${_f##*/}"
    [[ "$_n" =~ ^[0-9]+$ ]] || continue
    (( _n < 3 )) && continue
    [[ "$_n" == "255" || "$_n" == "${BASH_XTRACEFD:-}" ]] && continue
    eval "exec ${_n}>&-" 2>/dev/null || true
  done
}

# True iff the gate this window was opened for is STILL the live, unanswered gate.
# Keyed on need_asked_at, not on a bare "is something pending": a withdraw inside
# the window followed by a re-file is a DIFFERENT gate with its own window and its
# own child, and this one must not deliver the new one's page.
_task_gate_still_live() {
  local ident="$1" asked_at="$2" n
  n=$(db "SELECT COUNT(*) FROM tasks
            WHERE ident=$(sqlq "$ident")
              AND need_asked_at IS NOT NULL
              AND need_asked_at=$(sqlq "$asked_at")
              AND (need_answer IS NULL OR trim(need_answer)='');" 2>/dev/null || echo "")
  [[ "$n" == "1" ]]
}

# The window's wrapper. Delegates to _task_need_notify_deliver_now, which is the
# unchanged pre-DIVE-4154 deliverer, either now or once the window closes.
_task_need_notify_deliver() {
  local ident="$1"
  # DIVE-5648: an off-box gate owner holds this ping (see _GATE_OFFBOX_HELD_SQL).
  # Checked HERE, the one human-path deliverer, so filing, gate-escalate and the
  # /inbox re-send all honour it; the routed path never reaches this function.
  # The hold row keeps the delivery assertion quiet and is the audit witness.
  TASK_GATE_OFFBOX_HELD=""
  local _offbox
  if _offbox=$(_gate_offbox_held "$ident"); then
    TASK_GATE_OFFBOX_HELD="$_offbox"
    _task_gate_delivery_log ok "$ident" "hold:offbox:${_offbox}" "" \
      "phone ping HELD (DIVE-5648): this box's approval/decision gates below tier 2 belong to off-box gate owner '${_offbox}', who reads task ls --gated here and answers through its own command path. NOBODY was paged; turn it off with: 5dive task routing offbox off"
    return 0
  fi
  local _secs; _secs=$(_task_gate_undo_window_secs "$ident")
  if (( _secs <= 0 )); then
    _task_need_notify_deliver_now "$@"
    return $?
  fi
  local _asked; _asked=$(db "SELECT COALESCE(need_asked_at,'') FROM tasks WHERE ident=$(sqlq "$ident");" 2>/dev/null || echo "")
  if [[ -z "$_asked" ]]; then
    # No timestamp to pin the window to means no way to tell a withdrawal from a
    # re-file, so there is nothing safe to hold. Deliver now — the window is an
    # optimisation, never a precondition for a gate reaching its human.
    _task_need_notify_deliver_now "$@"
    return $?
  fi
  # THE WINDOW IS ABSOLUTE, MEASURED FROM need_asked_at — not relative to this
  # call. task_need_notify has callers other than the filing path: the heartbeat
  # gate re-nag and the /inbox batch re-send both drive it for gates that were
  # asked long ago. A window relative to the call would hold THOSE too, which is
  # backwards twice over — the gate has already waited far longer than the window
  # it would be charged, and the re-nag is precisely the recovery path for a ping
  # this window lost to a dead box. Holding the recovery is how a delay becomes a
  # swallow. So a gate already past its window pings NOW, on every path.
  local _age
  _age=$(db "SELECT CAST((julianday('now')-julianday($(sqlq "$_asked")))*86400 AS INT);" 2>/dev/null || echo "")
  #
  # AN AGE WE CANNOT READ IS DELIVERED, NOT HELD — the same call the empty
  # `$_asked` branch above makes, for the same reason: the window is an
  # optimisation, never a precondition for a gate reaching its human. Three ways
  # the age is unreadable, and holding is wrong for all three:
  #   - EMPTY. `julianday()` returns NULL on a malformed need_asked_at and the
  #     CAST yields ''. Treating that as 0 charges a FULL window measured from
  #     now on EVERY call, re-nag included — defect 1 reintroduced for that row.
  #   - NEGATIVE. Clock skew puts need_asked_at in the future. Same as above, and
  #     the row can outrun the window indefinitely while the clock is ahead.
  #   - NON-NUMERIC. If `db` ever puts an error string on stdout, the arithmetic
  #     below dies on `set -u` with "unbound variable" — it parses the word as a
  #     variable name. That does not delay the ping, it DROPS it, mid-function,
  #     with the hold row unwritten. The one outcome this whole mechanism is
  #     built to be incapable of.
  # So the guard is the delivery condition, not a filter in front of it, and the
  # subtraction runs only on a value already proven a non-negative integer.
  # Fail-open is also the invariant's direction: unreadable state may only ever
  # move a gate TOWARD the phone, never away from it.
  if ! [[ "$_age" =~ ^[0-9]+$ ]] || (( _age >= _secs )); then
    _task_need_notify_deliver_now "$@"
    return $?
  fi
  _secs=$(( _secs - _age ))
  # The hold is RECORDED, and that record is what keeps the wrapper's delivery
  # assertion quiet: without a row it would synthesise an `error` verdict for a
  # gate that is deliberately, auditably, not yet delivered. No explicit
  # TASK_GATE_DELIVERY_ROWS bump — _task_gate_delivery_log credits itself.
  # DIVE-4365 part 2: a tier-2 hold is a LEAD REVIEW, and it says so. The chat=
  # value is the distinct one the row's acceptance names, so the two holds can be
  # counted apart in gate_delivery_log — `hold:<n>s` is the DIVE-4154 filer window
  # (tier 0/1, nobody's phone), `hold:lead-review` is a human-bound ping waiting on
  # a lead. Conflating them would make the measurement that prices the next change
  # to either one impossible, which is the defect floor_provenance was written to
  # close one layer up.
  local _hold_tier _hold_chat="hold:${_secs}s" _hold_lead=""
  _hold_tier=$(db "SELECT COALESCE(tier,2) FROM tasks WHERE ident=$(sqlq "$ident");" 2>/dev/null || echo "")
  if [[ "$_hold_tier" == "2" ]]; then
    _hold_chat="hold:lead-review"
    # QUEUED, never woken. The lead picks it up from `5dive task queue` on their
    # next natural turn — the same contract DIVE-3474 gives a lead-routed gate, and
    # for the same measured reason (an inbound to a non-fresh seat re-sends that
    # seat's whole window). Best effort by construction: a gate whose lead cannot
    # be resolved is held and pinged on the clock exactly as if the lead had
    # declined to act, which is the fail-open direction this whole mechanism keeps.
    # DIVE-4424: ONE resolution, called — the renderers name the same lead this
    # queues the review to, and cannot drift from it.
    _hold_lead=$(_task_gate_lead_reviewer "$ident")
  fi
  local _hold_why="DIVE-4154 undo window"
  [[ "$_hold_chat" == "hold:lead-review" ]] && _hold_why="DIVE-4365 lead review"
  _task_gate_delivery_log ok "$ident" "$_hold_chat" "" \
    "phone ping HELD ${_secs}s (${_hold_why}) — the gate is live NOW on the dashboard, in task inbox and in task queue; a withdrawal or a lead clear inside the window pages nobody${_hold_lead:+; queued for ${_hold_lead} to review, who can clear it or forward it with: 5dive task need ${ident} --escalate}. gate_pinged_at stays NULL so the re-nag still escalates if the ping is lost"
  ( {
      # `exec`, not a redirection on the group: a group redirection is RESTORABLE,
      # so bash saves the very descriptors this child must not keep. exec replaces
      # them outright and saves nothing.
      exec 0</dev/null >/dev/null 2>&1
      _task_detach_inherited_fds
      sleep "$_secs"
      if _task_gate_still_live "$ident" "$_asked"; then
        _task_need_notify_deliver_now "$@"
      else
        _task_gate_delivery_log ok "$ident" "hold:withdrawn" "" \
          "undo window closed with the gate no longer live (withdrawn or answered inside ${_secs}s) — NOBODY was paged"
      fi
    } & ) || true
  return 0
}

# DIVE-4413: WHICH BOT SENDS THIS GATE — lifted verbatim out of
# _task_need_notify_deliver_now so a second caller cannot drift from it.
#
# The second caller is `task need` itself, which wants to TELL THE FILER where
# the ping is going. It cannot read that off a receipt: a tier-2 gate — the only
# tier whose ping rings a phone, and therefore the only one this row is about —
# is HELD by the DIVE-4154/4365 window and delivered from a detached child, so
# at the moment `task need` prints its OK line no send has happened yet and
# TASK_SEND_TARGETS is legitimately empty. Re-deriving the channel at the filing
# site was the alternative, and a re-derivation of a routing rule is the defect
# this repo keeps paying for (community/wiki/a-duplication-predicate-must-ask-
# what-the-other-surface-actually-says.md). One function, two readers.
#
# Sets TASK_CH_* on success. MUST NOT be called in a command substitution — the
# globals it resolves would die with the subshell (same contract as
# _task_chain_channel). Preference order, unchanged:
#   1. the explicitly tagged gate notifier — one phone surface, one chat to answer in
#   2. the filer's own channel — the alert belongs to THEIR paired human
#   3. the ambient owner channel
# Returns 1 when none of the three resolves; the caller decides whether that is
# an escalation (the deliverer) or simply nothing to preview (`task need`).
_task_gate_preview_channel() { # <filer>
  local _self="${1:-}" _gnotif=""
  _gnotif=$(_task_gate_notifier_explicit 2>/dev/null) || _gnotif=""
  if [[ -n "$_gnotif" ]] && _task_agent_channel "$_gnotif"; then
    return 0
  elif [[ -n "$_self" ]] && _task_agent_channel "$_self"; then
    return 0
  fi
  _task_owner_channel
}

_task_need_notify_deliver_now() {
  local ident="$1" need_type="$2" ask="$3" options="$4" recommend="${5:-}"
  local secret_key="${6:-}" connector="${7:-}" human_nonce="${8:-}"
  local precedent_cite="${9:-}"  # OSS-11: prior-answer citation, empty if none
  # The delivery helper accepts numeric task row ids so it can stamp exactly the
  # alert(s) confirmed by Telegram. Resolve before channel routing so even a
  # total no-channel failure can be recorded against the gate.
  local numid; numid=$(db "SELECT id FROM tasks WHERE ident=$(sqlq "$ident");")
  # DIVE-7128: a standard seat's key ask is minted and sent on the root side, so
  # the owner gets the link and this seat never holds it. Not taken (an admin
  # seat, root, no grant yet) or failed: this seat sends its own alert below.
  if [[ "$need_type" == secret && -n "$secret_key" && -n "$connector" ]] \
     && _task_secret_send_via_root "$ident" "$human_nonce"; then
    return 0
  fi
  # Resolve bot token + the human's DM/group targets (TASK_CH_* globals). The
  # matched access type (TASK_CH_TYPE) gates the tap-to-answer buttons below.
  # DIVE-1243: never DROP a gate alert silently. The filing agent being unpaired
  # (no access.json — the codex-gate-invisible bug: its gate was filed but no one
  # was ever pinged) used to `return 0` here and the gate sat unseen. Warn, then
  # fall back to the org lead's channel so the alert still surfaces; if even that
  # is missing, warn again — the gate still shows on the dashboard "Needs you"
  # card, but we never fail silently.
  # DIVE-1927: DIVE-1243's lead fallback existed but never fired in practice — it
  # probed the lead's channel by READABILITY (`-r access.json`), and a sibling
  # agent can never read a peer's 0600 access.json, so every escalation collapsed
  # to "no lead channel either" and `return 0` (a plain OK from `task need`). That
  # is the succeeding-in-appearance class aimed at the escalation rail itself:
  # dev3's DIVE-1926 manual gate was filed, reported OK, and reached NOBODY.
  # Three ordered attempts now, and NO silent success:
  #   1. nearest READABLE channel walking UP reports_to (multi-hop, not one).
  #   2. reachable-but-unreadable: re-run the send as root over sudo, which can
  #      read every access.json.
  #   3. nobody up the chain is paired at all -> return 2, and the caller UNDOES
  #      the gate and fails loudly. A gate nobody can answer is worse than a
  #      refused one: the refusal is visible, the silence is not.
  TASK_NOTIFY_ESCALATED_FROM=""; TASK_NOTIFY_FAIL_REASON=""
  # In a root sweep (heartbeat cron: no SUDO_UID, USER=root) the caller is not
  # the filer, so everything below must key off the gate row's own filer.
  local _self; _self="${TASK_GATE_FILER:-}"; [[ -n "$_self" ]] || _self=$(task_actor "")
  # DIVE-1968: try the FILER'S OWN channel BY NAME before anything else.
  # `_task_owner_channel` resolves the CALLER (DIVE-2538: `actor_routing_agent` —
  # the caller's own euid, else a sudo-stamped SUDO_UID), never the gate's filer. So it is
  # a structural no-op in precisely the two contexts that matter — the root re-nag
  # sweep and the privileged re-send, where the name resolves EMPTY and
  # `_task_agent_channel ""` returns 1 immediately — and when a PEER agent drives
  # the send it resolves that peer's channel, i.e. alerts the wrong human. The
  # chain then walks strictly UP from the filer, so a top-of-org filer (olivia,
  # quinn: reports_to='') comes back empty and we report "no paired channel for
  # filer X or anyone above it" while X has a working channel sitting right there.
  # Root CAN read a peer's 0600 access.json, which is the whole reason the
  # privileged path exists — so by-name resolution is exactly what it was missing.
  # This is the answer to "why did _task_owner_channel not fire for olivia": it
  # never could. Prepending the filer is not papering over a second bug; the
  # second bug WAS that the own-channel probe is caller-scoped.
  # DIVE-4365 part 3: THE TAGGED GATE NOTIFIER'S BOT SENDS, ahead of the filer's.
  # The ping and the conversation it starts must land in ONE chat, with the seat
  # that holds the context — on DIVE-4359 they landed in two. TASK_CH_AGENT is
  # recorded by _task_agent_channel exactly as today (DIVE-2073), so the delivery
  # row still names which bot rang.
  #
  # EXPLICIT-ONLY, and that is the whole safety property: `_task_gate_notifier_explicit`
  # prints nothing unless exactly one org role carries the ` gate notifier` marker,
  # so on an untagged chart this branch is not taken and the resolution below is
  # byte-identical to today's. An unpaired or unresolvable notifier falls straight
  # through to the filer-first chain — the notifier is a PREFERENCE about which
  # paired bot sends, never a new way for a gate to reach nobody.
  # DIVE-6760: the retry from _task_gate_first_ask_via_notifier. The filer's bot
  # was tried and reaches nobody, so it is not asked again: the gate notifier's
  # bot sends, or nothing does and the caller's re-nag remains the net.
  if [[ -n "${TASK_GATE_NOT_VIA:-}" ]]; then
    local _nv_to; _nv_to=$(_task_resolve_gate_notifier 2>/dev/null) || _nv_to=""
    if [[ -z "$_nv_to" || "$_nv_to" == "$TASK_GATE_NOT_VIA" ]] || ! _task_agent_channel "$_nv_to"; then
      _task_gate_delivery_log error "$numid" "" "" \
        "${TASK_GATE_NOT_VIA}'s bot reaches no one and the gate notifier (${_nv_to:-none resolved}) has no readable channel; the re-nag will retry"
      return 3
    fi
  elif ! _task_gate_preview_channel "$_self"; then
    warn "$ident: filing agent (${_self:-?}) has no paired channel — escalating up the org chart for the gate alert"
    local _fb=""
    _task_chain_channel "$_self" && _fb="$TASK_CH_AGENT"
    # DIVE-11117: the filer's OWN bot, present but unreadable here (rc 2), is not
    # "no paired channel" (DIVE-9491): root can read it, and it is still the
    # filer's own human, so it goes first. Only without it is the gate owner's
    # bot tried.
    local _ofb_rc=1 _own_rc=1
    TASK_GATE_OWNER_FB_HUMAN="" TASK_GATE_OWNER_FB_BLIND=""   # never a previous gate's
    if [[ -z "$_fb" ]]; then
      if [[ -n "$_self" ]] && _tg_token_unreadable "${CONNECTORS_DIR}/telegram-${_self}.env"; then
        _own_rc=0; _task_agent_paired "$_self" || _own_rc=$?
      fi
      if [[ "$_own_rc" != "2" ]]; then _ofb_rc=0; _task_gate_owner_route "$numid" "$_self" || _ofb_rc=$?; fi
    fi
    if [[ -n "$_fb" ]]; then
      TASK_NOTIFY_ESCALATED_FROM="$_self"
      warn "$ident: gate alert escalated to ${_fb} (nearest paired agent above the unpaired filer ${_self:-?})"
    elif [[ "$_ofb_rc" == "0" ]]; then
      # DIVE-11117: nobody up the chain is paired, and the person this gate sits
      # on has a bot that reaches them. Send through it, as `human recipient` says.
      TASK_NOTIFY_ESCALATED_FROM="$_self"
      warn "$ident: nobody up ${_self:-?}'s org chain is paired — gate alert sent to gate owner ${TASK_GATE_OWNER_FB_HUMAN} through ${TASK_CH_AGENT}'s bot (DIVE-11117)"
    else
      local _paired=""
      # DIVE-11117: hand an unreadable OWN bot to root (see above), then the
      # chain as before, then a gate owner's bot that only root can read.
      if [[ "$_own_rc" == "2" ]]; then _paired="$_self"
      else _paired=$(_task_chain_paired "$_self") || _paired=""
      fi
      if [[ -z "$_paired" && "$_ofb_rc" == "2" && -n "$TASK_GATE_OWNER_FB_BLIND" ]]; then
        _paired="$TASK_GATE_OWNER_FB_BLIND"
      fi
      if [[ -n "$_paired" && $EUID -ne 0 && -z "${TASK_GATE_ESCALATING:-}" ]]; then
        if _task_gate_escalate_via_sudo "$ident" "$human_nonce"; then
          warn "$ident: gate alert delivered to ${_paired} via a privileged re-send (its channel is not readable as this agent)"
          # The row for this delivery was written by the CHILD process (it runs the
          # same notify path as root against the same prod store), so nothing is
          # missing from the log — but the counter lives in THIS shell, so credit it
          # here or the delivery assertion below would read a confirmed delivery as
          # an unrecorded one. Counted, not logged: logging here would double-count
          # one send as two rows and re-inflate exactly the telemetry this ticket
          # spent a whole round decontaminating.
          TASK_GATE_DELIVERY_ROWS=$(( ${TASK_GATE_DELIVERY_ROWS:-0} + 1 ))
          return 0
        fi
        warn "$ident: privileged re-send to ${_paired} FAILED${TASK_GATE_ESCALATE_ERR:+ — ${TASK_GATE_ESCALATE_ERR}}"
      fi
      # DIVE-1927 review round 2 (main, off RED CI on PR #160). The first cut
      # refused the gate here, and that equated "no paired TELEGRAM channel" with
      # "no human can answer" — which is false. The dashboard "Needs you" card and
      # `5dive task answer` are real answering surfaces that need no channel at
      # all. Refusing on this branch made a paired bot a hard dependency of the
      # entire gate rail: CI (nothing is ever paired) went red, and with it any
      # solo OSS user who never wired Telegram, any fresh install, any headless
      # box — including `5dive goal`, which could no longer file its plan gate.
      # So the hard refusal is now scoped to the one case where the gate really
      # can reach nobody, and everything else is filed DELIVERABLE-BUT-UNNOTIFIED
      # (rc 3): the row stands, it is answerable, gate_pinged_at stays NULL, and
      # the 15-minute re-nag escalates it. Losing a gate is worse than delaying it.
      if [[ -n "$_paired" ]]; then
        # Someone up the chain IS reachable; we merely could not reach them from
        # HERE. The root re-nag walks the same chain with strictly more privilege
        # and will deliver. Refusing would turn a delayed gate into a lost one —
        # literally the DIVE-1926 case, which the 07:10 re-nag rescued.
        TASK_NOTIFY_FAIL_REASON="the privileged re-send to ${_paired} failed, so delivery is unconfirmed"
        warn "$ident: could not hand this gate to ${_paired} from here — FILED UNNOTIFIED; the heartbeat re-nag escalates it (<=15 min). Answerable now: $(_task_gate_answer_where "$ident")"
        _task_gate_delivery_log error "$numid" "" "" "privileged re-send to ${_paired} failed${TASK_GATE_ESCALATE_ERR:+ (${TASK_GATE_ESCALATE_ERR})}; gate filed unnotified, re-nag will escalate"
        return 3
      fi
      # Nobody up the chain is paired. This is still NOT grounds to refuse: the
      # dashboard "Needs you" card, `task inbox` and `task answer` are answering
      # surfaces that need no channel, and tests/gate_parity_smoke.sh asserts
      # exactly that contract ("gate filed CLI-only with no Telegram present").
      # An earlier cut refused here and then tried to scope the refusal to
      # deployments that have channels configured — which still broke the parity
      # smoke, because whether some OTHER agent on the box is paired says nothing
      # about whether THIS gate can be answered. Every attempt to define
      # "nowhere to land" kept mis-firing in an environment I did not control,
      # which is the signal that the condition does not exist. So: always file,
      # and make the non-notification loud, recorded and persistent instead.
      # Only the WORDING forks, because an unnotified gate is routine on a box
      # with no channels and an anomaly on one that notifies.
      if _task_deployment_has_channels; then
        local _shape; _shape=$(_task_filer_chain_shape "${_self:-}")
        TASK_NOTIFY_FAIL_REASON="${_self:-the filer} has no paired channel and neither does anyone above it in the org chart (${_shape})"
        local _ofb_note=""
        [[ -n "$TASK_GATE_OWNER_FB_HUMAN" ]] && _ofb_note="; gate owner ${TASK_GATE_OWNER_FB_HUMAN} has no bot this box can reach them through"
        TASK_NOTIFY_FAIL_REASON+="${_ofb_note}"
        warn "$ident: NO paired channel for ${_self:-?} or anyone above it in the org chart [${_shape}]${_ofb_note} — gate FILED UNNOTIFIED on a deployment that notifies. Nobody was pinged; $(_task_gate_answer_where "$ident")"
        _task_gate_delivery_log error "$numid" "" "" "no paired channel for filer ${_self:-?} or anyone above it; shape=${_shape}${_ofb_note}; gate filed unnotified on a channel-having deployment"
      else
        TASK_NOTIFY_FAIL_REASON=""
        warn "$ident: no channels configured on this deployment — gate filed UNNOTIFIED. Nobody was pinged; $(_task_gate_answer_where "$ident")"
        _task_gate_delivery_log error "$numid" "" "" "no channel configured on this deployment; gate filed unnotified (answerable with task answer)"
      fi
      return 3
    fi
  fi

  # The /task_<n> deep link and tna:<n>:… callback both carry a BARE NUMBER that
  # the plugin re-resolves via `5dive task show/answer <n>` — and a bare number
  # resolves by the GLOBAL ROW ID, not the per-project issue number. Derive it
  # from the row id, never from the ident: `${ident#DIVE-}` yields the issue
  # number, which diverges from the row id once a non-default project consumes
  # global ids (DIVE-484/DIVE-561), and for a non-DIVE prefix wouldn't strip at
  # all — either way the tap would resolve the WRONG row (DIVE-561).
  # One message. Blank lines separate the header / ask / options so the message
  # stays scannable on mobile. No footer: tap buttons cover decision/approval,
  # and button-less gates (secret/manual) still surface on the dashboard
  # "Needs you" card — a redirect line is just noise in chat. The numbered
  # Options list survives only on button-less channels (DIVE-3661; see the
  # guarded block below the markup computation).
  # DIVE-148: lead with the agent's recommendation (✅ Recommended: <X>) before
  # the ask, so the human sees the advised choice first instead of hunting for
  # it. Applies to decision + approval gates; NULL/empty recommend = no line.
  # DIVE-2354: a ratification must not arrive looking like a prior approval — the
  # chat message IS the record the human answers from. Read from the ROW, not from a
  # parameter (DIVE-2090, same reason the secret branch below does): the batch
  # re-send calls this with whatever it happens to be holding.
  # DIVE-3661 iteration 3: the buttons are computed FIRST so every prose line
  # below can key on what they actually say (never a re-derivation that drifts —
  # community/wiki/a-duplication-predicate-must-ask-what-the-other-surface-actually-says.md).
  # Contract comments for this builder live above _task_gate_reply_markup and at
  # the DIVE-117/118 block further down.
  local reply_markup
  reply_markup=$(_task_gate_reply_markup "$numid" "$need_type" "$options" "$recommend" "$human_nonce" "$TASK_CH_TYPE")

  # DIVE-6856: A PARTNER BOX'S SECRET ASK IS THE ASK, ONE PLAIN LINE, AND A BUTTON.
  # lodar, 2026-10-24, on what a partner box's owner received: no task id, no /task_N, no
  # command, no 5dive name — header and fallback hint included. The owner has no
  # terminal and no 5dive app, so everything below that sends them to either is
  # left out: a minted link is the line plus the link (and a button that opens it);
  # no link sends them to the partner's own app, whose card mints one.
  local _papp=""
  [[ "$need_type" == secret && -n "$secret_key" && -n "$connector" ]] && _papp=$(_task_partner_app_url)
  if [[ -n "$_papp" ]]; then
    local _pdrop _purl _pbtn _ptext
    _pdrop=$(_task_mint_drop_link "$ident" "$secret_key" "$connector")
    # shellcheck disable=SC2034  # read by cmd_task_need (need.sh) after this returns
    if [[ -n "$_pdrop" && "$_pdrop" != ONBOX ]]; then TASK_GATE_DROP_LINK_TTL="${_pdrop##*|}"; fi
    _ptext="$(_task_gate_ask_line "$ask")"
    [[ -n "$_ptext" ]] && _ptext+=$'\n\n'
    if [[ -n "$_pdrop" && "$_pdrop" != ONBOX ]]; then
      _purl="${_pdrop%%|*}"
      _ptext+="$(_gate_t p_secret_link "${secret_key//,/, }")"$'\n'"${_purl}"
      # DIVE-7128: through the environment, not argv: any seat can list argv.
      _pbtn=$(FIVE_DROP_URL="$_purl" jq -nc --arg t "$(_gate_t secret_button)" '{inline_keyboard: [[{text: $t, url: $ENV.FIVE_DROP_URL}]]}')
      _task_send_gate_owner "$_ptext" "$_pbtn" "$numid" "" "$_ptext"
    else
      _ptext+="$(_gate_t p_secret_app "${secret_key//,/, }")"
      _pbtn=$(jq -nc --arg t "$(_gate_t p_app_button)" --arg u "$_papp" '{inline_keyboard: [[{text: $t, url: $u}]]}')
      # The plain fallback has no button, so it carries the app's link itself.
      _task_send_gate_owner "$_ptext" "$_pbtn" "$numid" "" "$_ptext"$'\n'"$_papp"
    fi
    [[ "${TASK_SEND_DELIVERED:-0}" != 1 && "${TASK_SEND_NO_TARGET:-0}" == 1 ]] \
      && _task_gate_first_ask_via_notifier "$@"
    return 0
  fi

  local _gmode
  _gmode=$(db "SELECT COALESCE(gate_mode,'') FROM tasks WHERE id=${numid};" 2>/dev/null || echo "")
  # DIVE-4412: `text_plain` is composed alongside `text` and is what the human
  # actually receives when the Bot API rejects the keyboard — same prose, plus
  # every line the renderer suppresses BECAUSE a keyboard was computed. The two
  # are byte-identical whenever no keyboard was computed in the first place.
  local text="" text_plain=""
  _task_gate_text_both "$(_gate_t head "$ident")"
  if [[ "$_gmode" == "confirm-after-send" ]]; then
    text="$(_gate_t ratify_head "$ident")"; text_plain="$text"
    _task_gate_text_both $'\n'"$(_gate_t ratify_body)"
  fi
  # DIVE-1927: when the ask was escalated off an unpaired filer, NAME the filer.
  # The recipient's bot is not the asker's bot, so without this the alert reads as
  # the manager's own gate and there is no way to tell whose ask it is.
  if [[ -n "${TASK_GATE_NOT_VIA:-}" ]]; then
    _task_gate_text_both $'\n'"$(_gate_t via_other "$TASK_GATE_NOT_VIA")"
  elif [[ -n "${TASK_NOTIFY_ESCALATED_FROM:-}" ]]; then
    _task_gate_text_both $'\n'"$(_gate_t escalated "$TASK_NOTIFY_ESCALATED_FROM")"
  fi
  # DIVE-3661 iteration 3: print the line ONLY when the recommendation is not
  # already readable off a button. A DECISION gate's ⭐ first button carries the
  # recommended value verbatim (the line was the same words twice, one apart);
  # an APPROVAL/SECRET gate's buttons are generic verbs, so here the line is the
  # recommendation's ONLY copy. Predicate = the markup string itself. A recommend
  # whose text JSON-escapes differently (embedded quotes) misses the substring
  # and prints anyway — that direction fails safe (duplicate, never lost).
  # DIVE-4412: the suppression is keyed on the markup this call COMPUTED, which
  # is not the same fact as the markup the human RECEIVED. The plain variant
  # therefore always carries the line — on that path no button says it.
  if [[ -n "$recommend" ]]; then
    local _rec_block=$'\n\n'"$(_gate_t rec "$recommend")"
    # OSS-11 (DIVE-976): cite the precedent that sourced the recommendation so the
    # human sees WHY this choice is advised and can catch a wrong recall. Rides
    # the Recommended line: a ⭐ button carries the choice, but a citation line
    # floating with no visible recommendation above it reads unanchored; the full
    # precedent stays one tap away in /task detail.
    [[ -n "$precedent_cite" ]] && _rec_block+=$'\n'"↩︎ ${precedent_cite}"
    text_plain+="$_rec_block"
    [[ "$reply_markup" != *"$recommend"* ]] && text+="$_rec_block"
  fi
  # DIVE-390: append a bare, tappable /task_<id> link inline at the end of the
  # description sentence, before the options (Mark 2026-06-15). Telegram
  # auto-linkifies bare /commands, so tapping it fires the plugin's
  # ^/task_(\d+)$ handler -> `5dive task show <id>` (the full detail card). No
  # "details" label, numeric id only. A plain-text host shows an inert link.
  # DIVE-3661: the FIRST delivery is the message a founder actually reads — the
  # /inbox batch is only the re-send — so the one-line ask applies here too
  # (quinn's iteration-1 grade caught this path still emitting the full ask).
  # The full ask stays one tap away behind /task_<id>.
  # DIVE-5465: the quoted text sits UNDER the ask and BEFORE /task_<n>, so the
  # message reads question, then the exact thing being approved, then the link.
  # With no quote on the row the line is exactly what it was before.
  local _gquote; _gquote=$(_task_gate_quote_block "$numid")
  if [[ -n "$_gquote" ]]; then
    _task_gate_text_both $'\n\n'"$(_task_gate_ask_line "$ask")"$'\n\n'"${_gquote}"$'\n'"/task_${numid}"
  else
    _task_gate_text_both $'\n\n'"$(_task_gate_ask_line "$ask") /task_${numid}"
  fi
  # DIVE-4833 — SAY THE DEADLINE IN THE MESSAGE. An expiring action whose message
  # does not mention the expiry is a trap: the reader has no way to know the
  # button has a clock on it, and finds out only by tapping a dead one. The line
  # is only emitted when a deadline exists, so every gate filed without one reads
  # exactly as it did before.
  local _gexp; _gexp=$(db "SELECT COALESCE(need_expires_at,'') FROM tasks WHERE id=${numid};" 2>/dev/null || printf '')
  [[ -n "$_gexp" ]] \
    && _task_gate_text_both $'\n'"$(_gate_t expires "$_gexp")"

  # DIVE-4381: the bound PR, right under the ask and above the type CTA — the
  # human reads "what am I deciding", then "here is the thing to look at", then
  # "here is how to clear it". Emitted only when the row actually carries a URL
  # (the helper returns nothing otherwise), so a row with no delivery_ref and a
  # row holding a bare branch name both render byte-identically to before.
  local _dlink; _dlink=$(_task_gate_delivery_link_line "$numid")
  [[ -n "$_dlink" ]] && _task_gate_text_both $'\n'"$_dlink"

  # DIVE-356: secret/manual gates used to carry NO instruction on how to clear
  # them — the core of Mark's "a needs-you that needs no obvious action is
  # confusing" complaint. Add a type-specific CTA telling the human exactly what
  # to do + tap (the matching ✅ button is emitted below for plugin types).
  # DIVE-894: every CTA also carries the on-box CLI line. Boxes with no
  # dashboard (CLI-only self-hosted — lodar hit this live on DIVE-790) had no
  # recovery path when a tap fails; the answer command works on EVERY box, run
  # as a human login (claude/root — the human path clears approval/secret gates).
  case "$need_type" in
    secret)
      # DIVE-931: when the gate names a drop target (secret_key + connector), mint
      # a burnable single-use link so the human drops the credential straight onto
      # the box — the VALUE never transits chat, only the link does. Falls back to
      # the on-box `secret write` (tokenless boxes) or the legacy out-of-band text
      # (self-hosted / api unreachable). The box-side write auto-clears this gate.
      local _drop=""
      if [[ -n "$secret_key" && -n "$connector" ]]; then
        _drop=$(_task_mint_drop_link "$ident" "$secret_key" "$connector")
      fi
      # DIVE-6205: tell `task need`'s OK line that this alert carries a link, so
      # the filer does not mint a second one. "<ttl minutes>", or unset.
      # shellcheck disable=SC2034  # read by cmd_task_need (need.sh) after this returns
      if [[ -n "$_drop" && "$_drop" != ONBOX ]]; then TASK_GATE_DROP_LINK_TTL="${_drop##*|}"; fi
      # DIVE-2411: the CTA text is a FUNCTION (_task_secret_gate_cta) rather than
      # four inline branches, so the prose can be graded. The remedy half of a fix
      # normally ships with the zero coverage that let the bug in — and here the
      # prose IS half the fix: on a gate with no delivery path the old copy said
      # "put the key where I expect it, then tap ✅ Provided", which is an
      # instruction to do the impossible followed by the button that files the
      # false record. See tests/secret_gate_delivery_path_unit.sh arms T8/T8b.
      _task_gate_text_both $'\n\n'"$(_task_secret_gate_cta "$ident" "$numid" "$secret_key" "$connector" "$_drop")"
      # DIVE-5370: no link minted here, so the prose sends the owner to the app;
      # give them the button that opens it. Appended as its own row under ✅
      # Provided, and only to this first alert: re-nags keep their keyboard.
      if [[ -z "$_drop" && -n "$secret_key" && -n "$connector" ]]; then
        local _appbtn; _appbtn=$(_task_secret_gate_app_button "$TASK_CH_ACCESS")
        if [[ -n "$_appbtn" ]]; then
          local _base='{"inline_keyboard":[]}' _merged
          [[ -n "$reply_markup" ]] && _base="$reply_markup"
          # A merge that fails keeps the keyboard it had (✅ Provided must not go).
          _merged=$(jq -c --argjson b "$_appbtn" '.inline_keyboard += [[$b]]' <<<"$_base" 2>/dev/null) \
            && [[ -n "$_merged" ]] && reply_markup="$_merged"
        fi
      fi
      ;;
    manual) _task_gate_text_both $'\n\n'"$(_gate_t manual_cta "$ident")" ;;
    # DIVE-1243: an `access` gate normally clears via the org lead; it only reaches
    # a human when it's genuinely human-territory (money/secrets/destructive) or no
    # lead was available. No tap button (the plugin `tna:` handler has no access
    # resolution — see the DIVE-118 no-dead-taps allowlist below); give the on-box
    # CLI line instead.
    access) _task_gate_text_both $'\n\n'"$(_gate_t access_cta "$ident")" ;;
  esac

  # DIVE-117/118 tap-to-answer buttons. GATED to the plugin types whose `tna:`
  # callback_query handler exists AND splits options byte-identically to this
  # emit: claude, codex, grok, antigravity (DIVE-118 — parity verified against
  # the actual handlers). opencode has no `tna:` handler yet, so it stays
  # excluded to avoid dead taps; add it here when its handler lands. Explicit
  # allowlist (not != "") so a future new plugin type never auto-emits dead
  # taps. Only finite-option gates get
  # buttons: decision-with-options (index into need_options) and approval
  # (approved/denied). callback_data is `tna:<numericId>:<idx|approved|denied>`
  # — numeric id + index keeps it under Telegram's 64-byte cap; the value is
  # re-resolved from the DB on tap, never trusted from the payload.
  # The option-split rule here MUST be byte-identical to the plugin's `tna:`
  # handler (split '|', trim, drop empties) or a tapped index resolves the wrong
  # option. Filtering empties also avoids an empty-text button (Telegram rejects
  # it, which would 400 the whole message — see the text-fallback in
  # _mirror_post). If nothing survives the filter, emit no keyboard (plain text).
  # DIVE-1490: the initial alert and every re-nag share this exact renderer, so
  # option indexing, recommendation ordering, nonce handling, and the plugin
  # allowlist cannot drift between first delivery and subsequent reminders.
  # (The computation itself moved ABOVE the text composition in DIVE-3661
  # iteration 3, so the Recommended line's suppression predicate can read the
  # markup this call actually produced; this comment stays with the contract.)

  # DIVE-3661: the numbered Options list prints ONLY when no keyboard landed —
  # beside buttons it was a verbatim duplicate of what the human can already tap
  # (same rule as the /inbox batch site). ⭐ marks the recommended option, and
  # numbering stays the original option order so it still maps to need_options
  # on the dashboard. Moved below the markup computation so the predicate is the
  # markup this call actually produced, not a re-derivation that could drift
  # (the DIVE-2824 rule).
  # DIVE-4412: computed for EVERY decision gate with options, not only the
  # keyboard-less ones — `text` keeps the old predicate, `text_plain` always
  # carries the list, because on the fallback there are no buttons to duplicate.
  if [[ "$need_type" == "decision" && -n "$options" ]]; then
    local opts_list
    opts_list=$(printf '%s' "$options" | jq -Rr --arg r "$recommend" '
      ($r | gsub("^\\s+|\\s+$"; "")) as $rr
      | [ split("|")[] | gsub("^\\s+|\\s+$"; "") | select(length > 0) ]
      | to_entries | map("  \(.key + 1). \(.value)\(if .value == $rr and ($rr|length)>0 then " ⭐" else "" end)") | join("\n")' 2>/dev/null) || opts_list=""
    if [[ -n "$opts_list" ]]; then
      local _opts_block=$'\n\n'"$(_gate_t opts_head)"$'\n'"${opts_list}"
      text_plain+="$_opts_block"
      [[ -z "$reply_markup" ]] && text+="$_opts_block"
    fi
  fi

  # DIVE-2818: the reply-to-clear prompt, on HIGH-STAKES gates only.
  #
  # ORDER MATTERS AND IS WHY THIS MOVED BELOW THE MARKUP (DIVE-2824 iteration 3,
  # the tap-primary re-scope): the prompt's copy now speaks about the button and
  # is withheld where there is none, so it takes the markup this call ACTUALLY
  # produced instead of re-deriving the predicate and drifting from it. The two
  # statements are independent — neither reads the other's state — so this is a
  # reorder, not a behaviour change, and the emitted text is assembled after both.
  #
  # NARROWER THAN THE TAP ALLOWLIST, and the narrowing is measured rather than
  # cautious. The DIVE-118 rule is that an affordance must not be offered where no
  # handler answers it, and a dead PROMPT is worse than a dead button because the
  # human has to type before finding out. The tap list is
  # claude|codex|grok|antigravity because all four ship a `tna:` callback handler
  # — but the inbound-message handler this prompt depends on
  # (`plugins/telegram/gatereply.ts`, DIVE-2818) exists on the CLAUDE plugin and,
  # since DIVE-9627, on telegram-codex (the same gatereply.ts, wired through
  # owner-taps.ts tryGateReply). grok/antigravity still have none.
  #
  # The runtimes do NOT share a server: `plugins/telegram` is hand-maintained at
  # ~5.5k lines while `generator/generate.ts` builds agy/qwen from a DIFFERENT base
  # (`telegram-grok`, ~2.8k lines), and codex/pi/opencode are separate again. So
  # "add it to the plugin" is one job per runtime, not one job. Widen this regex in
  # the same change that lands each fork's handler, never before.
  if [[ "$TASK_CH_TYPE" == "claude" || "$TASK_CH_TYPE" == "codex" ]] && _task_gate_high_stakes "$numid"; then
    local _reply_cta; _reply_cta=$(_task_gate_reply_cta "$ident" "$need_type" "$options" "$recommend" "$reply_markup")
    [[ -n "$_reply_cta" ]] && _task_gate_text_both $'\n\n'"$_reply_cta"
  fi

  # DIVE-894: no tap buttons landed (non-tna channel type, or no valid options)
  # — a decision/approval gate would otherwise render with no way to act on a
  # dashboard-less box. Append the copy-pasteable on-box answer line.
  # DIVE-4412: the plain variant is by definition a delivery with no tap, so it
  # always carries the on-box line — that is the whole point of the fallback.
  local _onbox=""
  case "$need_type" in
    decision) _onbox=$'\n\n'"$(_gate_t onbox_decision "$ident")" ;;
    approval) _onbox=$'\n\n'"$(_gate_t onbox_approval "$ident")" ;;
  esac
  if [[ -n "$_onbox" ]]; then
    text_plain+="$_onbox"
    [[ -z "$reply_markup" ]] && text+="$_onbox"
  fi

  _task_send_gate_owner "$text" "$reply_markup" "$numid" "" "$text_plain"
  [[ "${TASK_SEND_DELIVERED:-0}" != 1 && "${TASK_SEND_NO_TARGET:-0}" == 1 ]] \
    && _task_gate_first_ask_via_notifier "$@"
  return 0
}

# DIVE-6760: the filer's bot is paired but has no chat with the person (dev's bot
# had never been /started by its owner). That send was the only one carrying the
# secret gate's link, and the re-nag's never-pinged net found the gate ~15 min
# later as a "reminder" with no link. So try the gate notifier's bot now, in the
# same call. Readable here (root, or the notifier's own shell): re-render on its
# channel, which mints a fresh link. Not readable (another seat's 0600
# access.json): the privileged re-send DIVE-1927 already uses, told which bot to
# skip. A miss leaves gate_pinged_at NULL, so the re-nag is still the net.
_task_gate_first_ask_via_notifier() { # <the _task_need_notify_deliver_now args>
  local ident="$1" nonce="${8:-}" from="${TASK_CH_AGENT:-}" to=""
  [[ -z "${TASK_GATE_NOT_VIA:-}" && -n "$from" ]] || return 0
  to=$(_task_resolve_gate_notifier 2>/dev/null) || to=""
  [[ -n "$to" && "$to" != "$from" ]] || return 0
  if _task_agent_channel "$to"; then
    TASK_GATE_NOT_VIA="$from" _task_need_notify_deliver_now "$@"
    return 0
  fi
  [[ $EUID -ne 0 && -z "${TASK_GATE_ESCALATING:-}" ]] || return 0
  local _p=0; _task_agent_paired "$to" || _p=$?
  (( _p != 1 )) || return 0
  if _task_gate_escalate_via_sudo "$ident" "$nonce" "$from"; then
    # The child wrote the delivery row; count it here, as the DIVE-1927 path does.
    TASK_SEND_DELIVERED=1
    TASK_GATE_DELIVERY_ROWS=$(( ${TASK_GATE_DELIVERY_ROWS:-0} + 1 ))
    warn "$ident: ${from}'s bot reaches no one; the gate alert went out from ${to}'s bot instead"
  else
    warn "$ident: ${from}'s bot reaches no one and the send from ${to}'s bot failed${TASK_GATE_ESCALATE_ERR:+ — ${TASK_GATE_ESCALATE_ERR}}; the re-nag retries"
  fi
  return 0
}

