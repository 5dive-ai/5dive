# DIVE-1900: re-normalize the seed-credential perms of whatever auth profile
# <agent> is bound to, so the next boot's seed step can actually read them
# without sudo. No-op when the agent is on the default profile (shared
# /home/claude/.<type> paths, already group-readable), when the registry is
# unreadable, or when we are not root. Never fails the caller.
normalize_restart_profile_perms() {
  local name="$1" reg profile
  [[ $EUID -eq 0 ]] || return 0
  declare -F normalize_profile_seed_perms >/dev/null 2>&1 || return 0
  reg=$(registry_read 2>/dev/null) || return 0
  profile=$(jq -r --arg n "$name" '.agents[$n].authProfile // empty' <<<"$reg" 2>/dev/null) || return 0
  # DIVE-5701: an unbound codex seat seeds from the canonical codex account,
  # whose readers are kept per seat now.
  # DIVE-7335: and when that account is empty (a fresh box), from the default
  # login `codex login` left in /home/claude/.codex, so heal that one too.
  if [[ -z "$profile" && "$(jq -r --arg n "$name" '.agents[$n].type // empty' <<<"$reg" 2>/dev/null)" == codex ]]; then
    profile=codex
    ! declare -F default_creds_secure >/dev/null || default_creds_secure
  fi
  # DIVE-5714: a seat on no account seeds from the default logins.
  if [[ -z "$profile" ]]; then
    ! declare -F default_creds_secure >/dev/null || default_creds_secure
    return 0
  fi
  normalize_profile_seed_perms "$profile" || true
  return 0
}

# DIVE-8195: the unit's root pre-start step (`ExecStartPre=-+` in
# systemd/5dive-agent@.service). normalize_restart_profile_perms had one caller,
# `agent restart`, but most starts never pass through it: the nightly update's
# plain `systemctl restart`, a reboot, a crash re-start. Those booted an admin
# antigravity seat on a 0600 token with no seat ACL — DEGRADED until someone ran
# `agent restart` by hand. Every start now gets the same normalize as root.
# Takes NO registry lock: `agent restart` holds it across its synchronous
# `systemctl restart`, which runs this step. Never fails (the unit ignores rc too).
cmd_agent_seed_perms() {
  local name="${1:-}" reg
  [[ -n "$name" ]] || return 0   # root is checked in the normalize itself
  reg=$(registry_read 2>/dev/null) || return 0
  jq -e --arg n "$name" '.agents[$n] != null' <<<"$reg" >/dev/null 2>&1 || return 0
  normalize_restart_profile_perms "$name"
  # DIVE-8294: an OpenClaw seat made before per-seat ports gets one here, on its
  # next start (the nightly update's restart included), before 5dive-agent-start
  # reads the env file. The first seat to ask keeps 18789.
  if [[ $EUID -eq 0 && "$(jq -r --arg n "$name" '.agents[$n].type // empty' <<<"$reg" 2>/dev/null)" == openclaw ]]; then
    openclaw_port_ensure "$name" >/dev/null 2>&1 || true
  fi
  return 0
}

# DIVE-7101: restart is the documented heal, and on openclaw 2026.10.x the key
# lives in the account's state db, which a standard seat cannot read. The boot
# seed then leaves the seat with no key, so push it in as root before the unit
# comes back (seed_openclaw_state_into_seat, cmd_agent_create.sh). Always 0.
restart_push_openclaw_state() {
  local name="$1" reg
  [[ $EUID -eq 0 ]] || return 0
  declare -F seed_openclaw_state_into_seat >/dev/null 2>&1 || return 0
  reg=$(registry_read 2>/dev/null) || return 0
  [[ "$(jq -r --arg n "$name" '.agents[$n].type // empty' <<<"$reg" 2>/dev/null)" == openclaw ]] || return 0
  seed_openclaw_state_into_seat "$name" \
    "$(jq -r --arg n "$name" '.agents[$n].authProfile // empty' <<<"$reg" 2>/dev/null)" || true
  return 0
}

# DIVE-7916: the OPERATOR verb. `agent restart X` brings X's unit up, so it
# records the operator's intent the way `agent start` does (DIVE-857): after
# `agent stop X; agent restart X` the registry used to keep desiredState=stopped
# under a RUNNING unit, and every nightly update's restart for X was then held
# forever (DIVE-4033's park guard, `_agent_is_parked`) while `agent list` said
# ready. One seat ran an old release through eight nights that way.
#
# Only this entry point records intent. cmd_restart itself stays intent-neutral
# because two INTERNAL callers reuse it and neither may un-park a seat:
#   - supervisor rung 4 (cmd_supervisor.sh): a watchdog bounce of a hung seat.
#     A watchdog that flips stopped -> running is exactly the "parked seat comes
#     back on its own" consent problem DIVE-4033/4399/4409 closed.
#   - `agent recover` (cmd_account.sh): the LEAD's narrow, sudo-less verb for a
#     stuck seat. Un-parking a seat the owner stopped is `agent start`, a root
#     verb, and the lead's grant must not widen into it.
# main.sh routes `agent restart` here; nothing else calls it.
cmd_restart_verb() {
  local _restart_record_intent=1
  cmd_restart "$@"
}

# The intent write. Same shape as cmd_start's; the caller already holds the
# registry lock (main.sh wraps the verb in with_registry_lock).
restart_record_running_intent() {
  local name="$1" reg
  reg=$(registry_read) || return 0
  reg=$(jq --arg n "$name" '.agents[$n].desiredState = "running"' <<<"$reg") \
    && echo "$reg" | registry_write
}

cmd_restart() {
  local name="" defer=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --defer) defer=1 ;;
      -*)      fail "$E_USAGE" "unknown flag: $1" ;;
      *)       [[ -z "$name" ]] && name="$1" || fail "$E_USAGE" "extra arg: $1" ;;
    esac
    shift
  done
  [[ -n "$name" ]] || fail "$E_USAGE" "usage: 5dive agent restart <name> [--defer]"
  require_agent "$name"
  # DIVE-1900: restart is THE documented "make a fresh login take effect" step,
  # but the boot-time seed in 5dive-agent-start runs as agent-<name> and cannot
  # chmod anything in the profile. So a successful login left a 0600 credential
  # under 0700 vendor dot-dirs and every restart re-seeded nothing — silently,
  # while the profile, `agent list` and the seat row all reported healthy.
  # `agent restart` runs as root, so normalize the bound profile's seed perms
  # here, right before the unit comes back up. Guarded + always-0 so a restart
  # never fails on a perms hiccup.
  normalize_restart_profile_perms "$name"
  restart_push_openclaw_state "$name"
  # DIVE-9304: a restart throws away the composer the wedge mark describes, so
  # the mark goes with it. Before this the supervisor kept naming a restarted
  # seat composer-wedged (the remedy its own verdict prints is this verb) until
  # some later wake verified a submit. Still wedged afterwards = re-marked by
  # the next injector that measures it.
  _wedge_clear "$name" 2>/dev/null || true
  if (( defer )); then
    # DIVE-1002: CLI-mediated deferred restart. `sudo 5dive` already runs as
    # root, so the CLI fires systemd-run internally — an (scoped-)admin agent
    # can restart itself via `sudo 5dive agent restart <self> --defer` and never
    # needs a raw `sudo systemd-run` grant (which is arbitrary root). The ~1s
    # transient unit survives the caller's own session teardown, so an agent
    # restarting itself (e.g. after editing model/effort) doesn't SIGTERM the
    # restart mid-flight. AccuracySec keeps "~1s" from being up to a minute
    # (systemd's default timer slack, DIVE-7353).
    # The deferred form records intent once the restart is SCHEDULED: the
    # ~1s unit is what brings it up, and by the time it fires the caller may be
    # gone (that is the reason --defer exists).
    systemd-run --on-active=1 --timer-property=AccuracySec=100ms --collect \
      /bin/systemctl restart "5dive-agent@${name}.service" >&2 \
      || fail "$E_GENERIC" "could not schedule the restart of agent '$name'."
    (( ${_restart_record_intent:-0} )) && restart_record_running_intent "$name"
    ok "agent '$name' restart scheduled (deferred ~1s)." \
       '{name:$n, action:"restart", deferred:true}' --arg n "$name"
  else
    systemctl restart "5dive-agent@${name}.service" >&2 \
      || fail "$E_GENERIC" "systemctl could not restart agent '$name'."
    (( ${_restart_record_intent:-0} )) && restart_record_running_intent "$name"
    ok "agent '$name' restarted." \
       '{name:$n, action:"restart"}' --arg n "$name"
  fi
}

# DIVE-1813: hidden, privileged SELF-restart primitive for a standard-isolation
# agent. A standard agent has NO broad sudo, so it cannot run the deferred
# `systemd-run … systemctl restart` that the telegram plugin's /restart + /model
# use — sudo prompts for a password and the headless plugin fails with
# "Failed to restart: sudo: a password is required" (broken on every customer
# box). This is reachable ONLY via the scoped NOPASSWD grant a standard agent
# gets (render_standard_sudoers: NOPASSWD on EXACTLY `/usr/local/bin/5dive agent
# _self_restart`, no args, no wildcard).
#
# Why this is safe (same invariant as _deliver/_capture/_audit_append): it NEVER
# execs caller-controlled input and takes NO caller-controlled target. The unit
# to restart is derived ENTIRELY from the REAL sudo caller (SUDO_USER), so the
# agent can restart ONLY its OWN service and nothing else — it cannot reach a
# peer's unit even by passing arguments (there are none to pass; extra argv is
# refused). The restart command handed to systemd-run is a FIXED, name-only
# systemctl invocation (no eval / sh -c / printf-format), so the `*`-free exact
# grant cannot become an agent->root vector (upholds the write_admin_sudoers
# standing invariant, DIVE-756/916/950/1413). Deferred (~1s transient unit) so
# the restart survives the caller's own session teardown — a bare non-deferred
# restart would SIGTERM the caller mid-flight (why we don't route through
# `_svc`, whose restart is non-deferred). Not advertised.
cmd_self_restart() {
  require_root "agent _self_restart"
  [[ $# -eq 0 ]] || fail "$E_USAGE" "agent _self_restart takes no arguments (target is derived from the sudo caller)"
  # Derive the caller's OWN unit from the real sudo user. Never trust argv.
  local caller="${SUDO_USER:-}"
  [[ -n "$caller" && "$caller" != "root" ]] \
    || fail "$E_PERMISSION" "agent _self_restart must be invoked via sudo by an agent-* user"
  [[ "$caller" =~ ^agent-([A-Za-z0-9_.-]+)$ ]] \
    || fail "$E_PERMISSION" "refusing: caller '$caller' is not an agent-* user"
  local name="${BASH_REMATCH[1]}"
  require_agent "$name"
  _wedge_clear "$name" 2>/dev/null || true   # DIVE-9304: see cmd_restart
  # Fixed, name-only command (no caller injection); the ~1s transient unit
  # survives this caller's teardown so its own SIGTERM can't abort the restart.
  systemd-run --on-active=1 --timer-property=AccuracySec=100ms --collect \
    /bin/systemctl restart "5dive-agent@${name}.service" >&2
  ok "agent '$name' self-restart scheduled (deferred ~1s)." \
     '{name:$n, action:"restart", self:true, deferred:true}' --arg n "$name"
}

cmd_rm() {
  local name="" purge_home=0 keep_apps=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      # DIVE-9679: the owner keeps the agent's own app(s) (a pack app): they move
      # to the claude seat and keep running, private, with the same link.
      --keep-apps)  keep_apps=1 ;;
      # DIVE-2138: opt IN to deleting the home. The default quarantines it,
      # because deleting an agent's home is irreversible and teardown is not
      # where that call belongs; --purge-home is for the operator who has
      # already decided (reclaiming disk on a full box, throwaway test agents).
      --purge-home) purge_home=1 ;;
      --yes|-y)     ;;   # accepted + ignored: scripts and docs already pass it
      -*)           fail "$E_USAGE" "unknown flag '$1' — usage: 5dive agent rm <name> [--purge-home] [--keep-apps]" ;;
      *)            [[ -z "$name" ]] && name="$1" || fail "$E_USAGE" "usage: 5dive agent rm <name> [--purge-home] [--keep-apps]" ;;
    esac
    shift
  done
  [[ -n "$name" ]] || fail "$E_USAGE" "usage: 5dive agent rm <name> [--purge-home] [--keep-apps]"
  ensure_state
  local reg
  reg=$(registry_read)
  jq -e --arg n "$name" '.agents[$n] != null' <<<"$reg" >/dev/null \
    || fail "$E_NOT_FOUND" "no agent named '$name'"
  local rm_profile
  rm_profile=$(jq -r --arg n "$name" '.agents[$n].authProfile // empty' <<<"$reg")
  # DIVE-4589: removal ENDS the binding, and "unbound from here on" is a fact
  # with its own timestamp. Without it, a seat removed from an account leaves its
  # last binding open forever, and any later reader attributes turns that cannot
  # exist. The account column is NULL — explicitly unbound, which is a different
  # answer from "we have no event".
  if declare -F account_binding_record >/dev/null 2>&1; then
    account_binding_record "$name" "" "agent-remove" || true
  fi
  step "Stopping 5dive-agent@${name}.service"
  systemctl disable --now "5dive-agent@${name}.service" 2>/dev/null || true
  # DIVE-1609: a crashed/oneshot unit lingers in `failed` even after disable,
  # so `systemctl status` keeps showing it. Clear the templated unit's residual
  # state so the removed agent leaves no ghost unit behind (idempotent).
  systemctl reset-failed "5dive-agent@${name}.service" 2>/dev/null || true
  step "Removing systemd env + channel secrets"
  local _rm_acct=""
  [[ -L "${ENV_DIR}/${name}-auth.env" ]] && _rm_acct=$(basename "$(dirname "$(readlink "${ENV_DIR}/${name}-auth.env")")")
  rm -f "${ENV_DIR}/${name}.env" "${ENV_DIR}/${name}-auth.env"
  # DIVE-9747: the seat's read on its account's logins, and a sandboxed seat's
  # traverse to them, go now, while agent-<name> still resolves: after deluser
  # they would linger as a bare uid until the next root tick.
  if declare -F profile_creds_secure >/dev/null; then
    [[ -z "$_rm_acct" || "$_rm_acct" == codex ]] || profile_creds_secure "$_rm_acct"
    profile_creds_secure codex
  fi
  # DIVE-4562: and the memory-consolidation scheduler's per-seat files. The
  # not-transacting counter is only ever deleted by a pass that GETS THROUGH, so
  # a seat removed while its distiller was being refused left behind a counter
  # that nothing could ever clear — `5dive doctor --category=memory` would name
  # a seat nobody can restore, forever. The cadence stamp goes with it so a
  # re-created seat of the same name starts on a clean cadence rather than
  # inheriting a stranger's clock.
  rm -f "${STATE_DIR}/memory-consolidate/${name}.notx" \
        "${STATE_DIR}/memory-consolidate/${name}.norun" \
        "${STATE_DIR}/memory-consolidate/${name}.nostore" \
        "${STATE_DIR}/memory-consolidate/${name}.stamp"
  # DIVE-9304: and its wedge mark, so a re-created seat of the same name is not
  # born composer-wedged.
  _wedge_clear "$name" 2>/dev/null || true
  remove_channel_secret telegram "$name"
  remove_channel_secret discord  "$name"
  step "Deleting user agent-${name}"
  # DIVE-2138: also disposes of /home/agent-<name> (quarantine by default,
  # delete under --purge-home) and reports which via _RM_HOME_DISPOSITION.
  _RM_HOME_DISPOSITION="absent"
  _RM_USER_DISPOSITION="absent"
  _RM_GROUP_DISPOSITION="absent"
  _RM_FILES_DISPOSITION="none"
  _RM_PROCS_DISPOSITION="none"
  _RM_ROUTES_DISPOSITION="none"
  # DIVE-9679: before the seat's units and routes go, hand its kept apps to claude.
  local _kept_apps='[]'
  if (( keep_apps )) && declare -F _pack_apps_keep >/dev/null 2>&1; then
    _kept_apps=$(_pack_apps_keep "$name") || _kept_apps='[]'
    jq -e 'type == "array"' <<<"$_kept_apps" >/dev/null 2>&1 || _kept_apps='[]'
  fi
  delete_agent_user "$name" "$purge_home"
  step "Updating registry"
  if [[ "${_RM_USER_DISPOSITION:-absent}" == "present" || "${_RM_GROUP_DISPOSITION:-absent}" == "present" ]]; then
    # The row goes anyway — the unit, the env files and the channel secrets are
    # already gone, so keeping the entry would claim a working seat that no
    # longer exists. But it is now an ORPHAN account, which doctor's new
    # registry/orphan-seats check is what finds and reaps (DIVE-4340).
    warn "removing the registry entry for '$name' while the OS account agent-${name} is still on the box — it is now an orphan: sudo 5dive doctor --category=registry --fix"
  fi
  jq --arg n "$name" 'del(.agents[$n])' <<<"$reg" | registry_write
  # DIVE-1609: cascade the org-chart placement. The agents_org DELETE used to
  # live ONLY in `5dive org rm`, so `agent rm` orphaned the row and the agent
  # kept showing up in the org chart. Idempotent (safe if absent).
  # DIVE-5609: its direct reports move up to ITS manager first, so firing a
  # team's middle manager keeps the people under it on the team. ON DELETE SET
  # NULL alone made each of them a root of its own. A removed root has no
  # manager, so its reports become roots, as before.
  step "Removing org-chart placement"
  tasks_db_init
  db "UPDATE agents_org
        SET reports_to=(SELECT reports_to FROM agents_org WHERE name=$(sqlq "$name")),
            updated_at=datetime('now')
      WHERE reports_to=$(sqlq "$name");
      DELETE FROM agents_org WHERE name=$(sqlq "$name");"
  # DIVE-5769: firing is from EVERY team. Inside each team his reports move up to
  # his manager there, as in the org chart above.
  db "UPDATE team_members
        SET reports_to=(SELECT x.reports_to FROM team_members x
                         WHERE x.team=team_members.team AND x.agent=$(sqlq "$name"))
      WHERE reports_to=$(sqlq "$name");
      DELETE FROM team_members WHERE agent=$(sqlq "$name");" 2>/dev/null || true
  # DIVE-12039: and its keys: a later agent of this name must not inherit them.
  key_readers_forget_agent "$name" || warn "could not take '$name' off the lists of who can use each key (5dive tool ls shows them)"
  # DIVE-9206: and its work. Its schedules (a Proactive check-in among them)
  # kept firing for a seat that was gone, into open rows no seat could take, and
  # the client's Tasks showed them under a name no longer on the team. Cancel
  # every unfinished row it owns, templates included; the result says why.
  # Best-effort: a board write never fails the remove.
  step "Cancelling its schedules and open tasks"
  local _tasks_cancelled
  _tasks_cancelled=$(db "UPDATE tasks
        SET status='cancelled', result='agent removed',
            done_at=COALESCE(done_at, datetime('now')), updated_at=datetime('now')
      WHERE assignee=$(sqlq "$name") AND status NOT IN ('done','cancelled');
      SELECT changes();" 2>/dev/null) || _tasks_cancelled=""
  [[ "$_tasks_cancelled" =~ ^[0-9]+$ ]] || _tasks_cancelled=0
  # Its Proactive level and log go with it, so a new seat of the same name
  # starts at the box default instead of a stranger's.
  db "DELETE FROM task_prefs WHERE key IN ($(sqlq "proactive.agent.${name}"), $(sqlq "proactive.log.${name}"));" 2>/dev/null || true
  # DIVE-11276: and what the owner allowed it, for the same reason.
  [[ -n "$name" && "$name" != */* && "$name" != .* ]] && rm -rf "${STATE_DIR:-/var/lib/5dive}/owner/${name}" 2>/dev/null
  # DIVE-10262: on an office, its chat is archived too: a new agent of the same
  # name showed the old one's messages in the office app.
  if declare -F _lc_chat_archive >/dev/null 2>&1; then
    step "Archiving its office chat"
    _lc_chat_archive "$name" >/dev/null
  fi
  # Drop any paperclip-shared symlinks pointing into this agent's profile
  # and re-seed from another agent of the same type if one remains. Best-
  # effort — never fails the remove.
  [[ -n "$rm_profile" ]] && paperclip_unseed_for_profile "$rm_profile" 2>/dev/null || true
  # DIVE-2138: the home disposition is part of the receipt. A remove that could
  # not move the home aside left a credential-bearing directory on disk for the
  # next uid to inherit; that has to be visible to a JSON consumer, not only in
  # the warn() a scripted caller never reads.
  local _home_state="${_RM_HOME_DISPOSITION:-absent}" _home_path=""
  if [[ "$_home_state" == quarantined:* ]]; then
    _home_path="${_home_state#quarantined:}"
    _home_state="quarantined"
  fi
  # DIVE-4340: the USER disposition is the other half of that receipt, and it is
  # the half that was missing. `removed:true` was printed even when the OS
  # account outlived the removal — and once this function drops the registry row
  # a second `agent rm` cannot reach the survivor at all. Say it in the receipt,
  # say it on stderr, and name the path that can still reap it.
  local _user_state="${_RM_USER_DISPOSITION:-absent}"
  # Iteration 2: and the group is a THIRD half, because it can survive the
  # account. `absent` here means never a member; `present` means the membership
  # outlived the removal and the credentials it scopes are still reachable.
  local _group_state="${_RM_GROUP_DISPOSITION:-absent}"
  # DIVE-5481: and the seat's files outside the home (DIVE-5308's sweep), so a
  # --purge-home receipt says whether they were deleted or quarantined.
  local _files_state="${_RM_FILES_DISPOSITION:-none}"
  # DIVE-5807: what the seat still ran when it was removed, and its routes.
  local _procs_state="${_RM_PROCS_DISPOSITION:-none}" _routes_state="${_RM_ROUTES_DISPOSITION:-none}"
  ok "agent '$name' removed." \
     '{name:$n, removed:true, user:{disposition:$us}, group:{name:$gn, disposition:$gs}, home:({disposition:$hs} + (if $hp == "" then {} else {path:$hp} end)), files:{disposition:$fs}, processes:{disposition:$ps}, routes:{disposition:$rs}, keptApps:$ka, tasks:{cancelled:($tc|tonumber)}}' \
     --arg n "$name" --arg us "$_user_state" --arg gs "$_group_state" \
     --arg gn "${AGENT_SHARED_GROUP:-claude}" --arg hs "$_home_state" --arg hp "$_home_path" \
     --arg fs "$_files_state" --arg ps "$_procs_state" --arg rs "$_routes_state" \
     --arg tc "$_tasks_cancelled" --argjson ka "$_kept_apps"
}

# DIVE-345: move a path aside as <path>.disabled-<ts> (reversible) if present.
_td_move_aside() {
  local p="$1" ts="$2"
  [[ -e "$p" ]] || return 0
  if mv "$p" "${p}.disabled-${ts}" 2>/dev/null; then
    step "disabled stale telegram wiring: $(basename "$p") -> $(basename "$p").disabled-${ts}"
  else
    warn "teardown: couldn't move $p aside (best-effort)"
  fi
}

# DIVE-345: strip the per-type telegram wiring left on disk when an agent's
# channel is removed (`config set channels=none`). 5dive-agent-start only ever
# ADDED telegram wiring (gated on CHANNELS=telegram) and never removed it, so a
# stale MCP tool cache / channel-state dir survived and the agent re-entered the
# telegram wait_for_message loop on the next boot despite channels=none (agy,
# 2026-06-13). We kill any running relay and move the wiring aside (reversible),
# but KEEP the connector secret (telegram-<name>.env) so re-enabling is a
# one-flag `config set channels=telegram`. `agent rm` still removes the secret
# for full teardown. Removing the per-type channel STATE dir (token/access) is
# what actually breaks the loop — a leftover codex/grok config.toml
# [mcp_servers.telegram] block is then inert (its server can't auth without the
# state), so we avoid fragile in-place TOML edits here.
teardown_telegram_wiring() {
  local name="$1" type="$2"
  local home="/home/agent-${name}"   # separate line: same-`local` ${name} would be empty
  [[ -d "$home" ]] || return 0
  local ts pidf p
  ts=$(date +%Y%m%d%H%M%S)
  # Kill any running telegram relay/bot process (bot.pid in the per-type dir).
  for pidf in \
    "$home/.gemini/channels/telegram/bot.pid" \
    "$home/.codex/channels/telegram/bot.pid" \
    "$home/.grok/channels/telegram/bot.pid" \
    "$home/.claude/channels/telegram/bot.pid" \
    "$home/.opencode/channels/telegram/bot.pid"; do
    [[ -r "$pidf" ]] || continue
    p=$(tr -dc '0-9' < "$pidf" 2>/dev/null)
    [[ -n "$p" ]] && kill "$p" 2>/dev/null || true
  done
  case "$type" in
    antigravity)
      # antigravity re-exposes telegram tools from its MCP tool cache dir even
      # with no live server, so the agent keeps calling wait_for_message.
      _td_move_aside "$home/.gemini/antigravity-cli/mcp/telegram" "$ts"
      _td_move_aside "$home/.gemini/channels/telegram" "$ts" ;;
    codex)    _td_move_aside "$home/.codex/channels/telegram" "$ts" ;;
    grok)     _td_move_aside "$home/.grok/channels/telegram" "$ts" ;;
    claude)   _td_move_aside "$home/.claude/channels/telegram" "$ts" ;;
    opencode) _td_move_aside "$home/.opencode/channels/telegram" "$ts" ;;
  esac
  return 0
}

