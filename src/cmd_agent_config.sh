cmd_config() {
  # Usage: 5dive agent config <name> set <key>=<value> [<key>=<value>...]
  #   keys:
  #     channels                  (none|telegram|discord|dashboard|buzz|teams or a plugin channel, comma-
  #                                separable — "telegram,dashboard" runs both;
  #                                dashboard is token-free for claude/codex;
  #                                buzz is claude-only and token-free)
  #     model                     (model id for the agent's CLI — claude/codex/
  #                                grok/antigravity; written into the type's
  #                                runtime config, applied on the deferred restart.
  #                                openclaw/hermes: kept as the seat's AGENT_MODEL,
  #                                which 5dive-agent-start applies after the
  #                                account's config is synced in. DIVE-7333)
  #     effort                    (low|medium|high|xhigh|max; claude/codex)
  #     model_mode                (claude/codex — auto|manual, default manual.
  #                                auto = each task the heartbeat hands the seat
  #                                runs on Sonnet (Codex: codex_model_light) when
  #                                it is simple and on the seat's set model when
  #                                it is hard (DIVE-9565, DIVE-9622).
  #                                Registry only: no restart.)
  #     approval-policy           (on-request|never; codex only)
  #     sandbox                   (read-only|workspace-write|danger-full-access;
  #                                codex only)
  #     workdir                   (absolute path; tmux cwd on next launch;
  #                                value "default" or "" clears the override)
  #     telegram.token            (bot token for this agent's telegram plugin)
  #     telegram.home-channel     (chat the agent's unsolicited messages and gate
  #                                pings go to. hermes/openclaw: the gateway's home
  #                                chat. claude/codex/grok/pi/antigravity: binds
  #                                access.json groups.<chat> + last-human-chat.json.
  #                                Accepts <chat> or <chat>:<topic> for a forum topic)
  #     telegram.allowed-users    (csv of numeric ids allowed to DM the bot;
  #                                seeds access.json/openclaw.allowFrom/hermes env)
  #     telegram.profile          (claude and codex — lite|default. lite = the partner-
  #                                client bot: its own commands, no org machinery.
  #                                Codex since DIVE-9659 (telegram-codex 0.5.61).
  #                                Written as TELEGRAM_PROFILE into the channel's
  #                                .env; default removes the line. DIVE-5133.
  #                                On a seat with no bot yet it is staged there
  #                                and applies when one is connected. DIVE-5227)
  #     telegram.account-url      (claude and codex — https:// or tg:// URL behind the
  #                                lite bot's /account button; empty removes it)
  #     discord.token             (bot/app token for this agent's discord plugin)
  #     autonomy                  (claude and codex — standard|yolo|full; full = YOLO team
  #                                freedom, no hard gates (DIVE-8853); yolo appends the
  #                                approved "act on your recs, still honor hard
  #                                gates" directive to the system prompt so it
  #                                survives /clear. 'son-of-anton' == yolo. DIVE-499)
  #     chrome                    (claude only — on|off. on = Claude in Chrome for
  #                                this agent: the box's Chrome gets the extension
  #                                (5dive browser claude enable), and once the agent
  #                                has its own claude.ai login (5dive browser claude
  #                                connect) it starts on that login with --chrome
  #                                instead of the shared token. DIVE-6345)
  #
  # When channels=<plugin> is being set (or a <plugin>.token is being rotated),
  # the matching install_channel_for_agent dispatch is also re-run so each
  # agent type's native state (claude access.json + plugin install, openclaw
  # channels add + allowFrom, hermes ~/.hermes/.env) lands in step with the
  # registry — same plumbing cmd_create uses, kept on a single code path.
  local name="${1:-}" verb="${2:-}"
  [[ -n "$name" && -n "$verb" ]] \
    || fail "$E_USAGE" "usage: 5dive agent config <name> set <key>=<value> [...]"
  shift 2
  [[ "$verb" == "set" ]] || fail "$E_USAGE" "only 'set' is supported"
  ensure_state
  local reg
  reg=$(registry_read)
  jq -e --arg n "$name" '.agents[$n] != null' <<<"$reg" >/dev/null \
    || fail "$E_NOT_FOUND" "no agent named '$name'"
  local type
  type=$(jq -r --arg n "$name" '.agents[$n].type' <<<"$reg")
  # DIVE-3333: the channels value as it stands BEFORE this call mutates $reg.
  # The registry write (below) commits ahead of the channel dispatch and the
  # fail-closed staging gate, so a gate refusal would otherwise leave the seat
  # declaring a channel it has no plugin for — and the next start (supervisor
  # wake, reboot, `agent start`, selfupdate) passes `--channels plugin:<ch>@…`
  # into a session with no such plugin. That is the deaf session the gate
  # exists to prevent. Keep the pre-call value so the gate can roll back.
  local prev_channels
  prev_channels=$(jq -r --arg n "$name" '.agents[$n].channels // "none"' <<<"$reg")
  # DIVE-5163: the account before this call, so an auth-profile change can tell
  # whether the seat's model is still the one that account resolved it to.
  local prev_profile
  prev_profile=$(jq -r --arg n "$name" '.agents[$n].authProfile // ""' <<<"$reg")
  # env_dirty marks that we need to rewrite agents.d/<name>.env from the
  # post-update registry at the end — channels/workdir/auth-profile all live there.
  local env_dirty=0
  # profile_dirty marks that the auth symlink needs to be re-pointed.
  local profile_dirty=0
  # Channel-attach state collected from this set call. We defer the actual
  # install_channel_for_agent dispatch until after the loop so all related
  # keys (channels= and <plugin>.{token,home-channel,allowed-users}) can be
  # applied together — order in argv shouldn't matter.
  local channels_changed_to=""    # value of channels= in this call (if any)
  local new_telegram_token=""
  local new_discord_token=""
  local new_home_channel=""
  local new_home_thread=""
  local new_allowed_users=""
  # DIVE-5133: the lite-profile pair. `*_set=1` separates "set to empty" (remove
  # the line) from "not in this call" (leave the file alone).
  local new_tg_profile="" tg_profile_set=0
  local new_tg_account_url="" tg_account_url_set=0
  local new_model=""
  local new_effort=""
  local new_approval_policy=""
  local new_sandbox_mode=""
  # DIVE-499: when set, write_agent_env stamps this as AGENT_AUTONOMY; left empty
  # it preserves the file's current value (so a non-autonomy set won't drop it).
  local _AUTONOMY_OVERRIDE=""
  local autonomy_changed=0
  # DIVE-6345: same preserve-unless-overridden discipline, stamped as AGENT_CHROME.
  local _CHROME_OVERRIDE=""
  # DIVE-7333: the openclaw/hermes model pin, stamped as AGENT_MODEL.
  local _MODEL_OVERRIDE=""
  # applied_keys: names of keys that were actually changed, for the JSON payload.
  local -a applied_keys=()
  for kv in "$@"; do
    local k="${kv%%=*}" v="${kv#*=}"
    case "$k" in
      channels)
        valid_channel "$v" || fail "$E_VALIDATION" "invalid channels: $v"
        if [[ "$v" != "none" ]] && [[ "${TYPE_CHANNELS[$type]:-0}" != "1" ]]; then
          fail "$E_VALIDATION" "type '$type' does not support channels"
        fi
        if ! type_has_web_chat "$type" && channel_in_list dashboard "$v"; then
          fail "$E_VALIDATION" "channels=dashboard requires type=$(web_chat_types_text) (agent '$name' is type $type)"
        fi
        # DIVE-3333: same claude-only rule for buzz (agent_setup.sh refuses it
        # in install_channel_for_agent, and 5dive-agent-start refuses it again).
        # Catch it HERE, ahead of the registry write, so a codex/grok/pi seat
        # can't be left declaring buzz by a call that was always going to fail.
        if [[ "$type" != "claude" ]] && channel_in_list buzz "$v"; then
          fail "$E_VALIDATION" "channels=buzz is claude-only (agent '$name' is type $type)"
        fi
        # DIVE-8464: Codex runs Teams through its dispatcher (a channel adapter).
        if [[ "$type" != "claude" && "$type" != "codex" ]] && channel_in_list teams "$v"; then
          fail "$E_VALIDATION" "channels=teams runs on claude and codex agents only (agent '$name' is type $type)"
        fi
        # DIVE-8315: a plugin's channel names the agent types it runs on.
        local _pch _pch_list
        _pch_list=$(plugin_channels_in "$v")
        while IFS= read -r _pch; do
          [[ -n "$_pch" ]] && plugin_channel_harness_check "$_pch" "$type" "$name"
        done <<<"$_pch_list"
        reg=$(jq --arg n "$name" --arg v "$v" '.agents[$n].channels = $v' <<<"$reg")
        channels_changed_to="$v"
        env_dirty=1
        applied_keys+=("channels")
        ;;
      workdir)
        if [[ -z "$v" || "$v" == "default" ]]; then
          reg=$(jq --arg n "$name" 'del(.agents[$n].workdir)' <<<"$reg")
        else
          valid_workdir "$v" \
            || fail "$E_VALIDATION" "invalid workdir (absolute path, allowed chars: letters/digits/._-/)"
          reg=$(jq --arg n "$name" --arg v "$v" '.agents[$n].workdir = $v' <<<"$reg")
        fi
        env_dirty=1
        applied_keys+=("workdir")
        ;;
      telegram.token)
        [[ "${TYPE_CHANNELS[$type]:-0}" == "1" ]] \
          || fail "$E_VALIDATION" "type '$type' does not support telegram channels"
        # `telegram.token=-` reads the token from stdin so the secret never
        # enters argv (/proc/<pid>/cmdline, shelld's audit log, server access
        # logs). Same sentinel as `cos set --token=-`; the dashboard's exec
        # tunnel sends the token via its stdin field. DIVE-880.
        if [[ "$v" == "-" ]]; then
          [[ -t 0 ]] && fail "$E_USAGE" "telegram.token=- expects the bot token on stdin"
          v=$(cat)
          v="${v//[$'\r\n\t ']/}"
        fi
        valid_telegram_token "$v" \
          || fail "$E_VALIDATION" "telegram token format looks wrong (expected <digits>:<20+ chars>)"
        new_telegram_token="$v"
        applied_keys+=("telegram.token")
        ;;
      discord.token)
        [[ "${TYPE_CHANNELS[$type]:-0}" == "1" ]] \
          || fail "$E_VALIDATION" "type '$type' does not support discord channels"
        # discord.token=- — same stdin sentinel as telegram.token above.
        if [[ "$v" == "-" ]]; then
          [[ -t 0 ]] && fail "$E_USAGE" "discord.token=- expects the bot token on stdin"
          v=$(cat)
          v="${v//[$'\r\n\t ']/}"
        fi
        [[ -n "$v" ]] || fail "$E_VALIDATION" "discord.token cannot be empty"
        new_discord_token="$v"
        applied_keys+=("discord.token")
        ;;
      telegram.home-channel)
        [[ "${TYPE_CHANNELS[$type]:-0}" == "1" ]] \
          || fail "$E_VALIDATION" "type '$type' does not support telegram channels"
        # DIVE-4413: `<chat>:<topic>` names a forum topic inside the chat. A
        # supergroup chat id is negative and never contains a colon, so the split
        # is unambiguous. The thread is only meaningful on the access.json types
        # — hermes/openclaw's gateways take a bare chat — so it is REFUSED rather
        # than dropped for the others, which is the defect this row is about.
        local _hc_chat="$v" _hc_thread=""
        if [[ "$v" == *:* ]]; then
          _hc_chat="${v%%:*}"; _hc_thread="${v#*:}"
          [[ "$_hc_thread" =~ ^[0-9]+$ ]] \
            || fail "$E_VALIDATION" "telegram.home-channel topic must be a positive integer (got '${_hc_thread}' in '$v')"
          _tg_access_state_dir "agent-${name}" "$type" >/dev/null 2>&1 \
            || fail "$E_VALIDATION" "telegram.home-channel=<chat>:<topic> is not supported for type '$type' — its gateway takes a bare chat id"
        fi
        valid_telegram_chat_id "$_hc_chat" \
          || fail "$E_VALIDATION" "telegram.home-channel must be a numeric chat id (optionally <chat>:<topic>)"
        new_home_channel="$_hc_chat"
        new_home_thread="$_hc_thread"
        applied_keys+=("telegram.home-channel")
        ;;
      telegram.allowed-users)
        [[ "${TYPE_CHANNELS[$type]:-0}" == "1" ]] \
          || fail "$E_VALIDATION" "type '$type' does not support telegram channels"
        valid_telegram_chat_id_list "$v" \
          || fail "$E_VALIDATION" "telegram.allowed-users must be a comma-separated list of numeric ids"
        new_allowed_users="$v"
        applied_keys+=("telegram.allowed-users")
        ;;
      telegram.profile|telegram.account-url)
        # DIVE-5133: only the claude telegram plugin had a lite profile; the
        # grok/pi/opencode bridges would take the line and ignore it, so refuse
        # rather than accept-and-drop (the DIVE-4413 rule). DIVE-9659: the codex
        # bridge has one too (telegram-codex 0.5.61).
        telegram_profile_type "$type" \
          || fail "$E_VALIDATION" "$k is for claude and codex agents only (agent '$name' is type $type) — no other type's telegram bridge has a lite profile"
        if [[ "$k" == "telegram.profile" ]]; then
          case "$v" in lite|default) ;; *)
            fail "$E_VALIDATION" "invalid telegram.profile '$v' (allowed: lite, default)" ;;
          esac
          new_tg_profile="$v"; tg_profile_set=1
        else
          [[ -z "$v" ]] || valid_telegram_account_url "$v" \
            || fail "$E_VALIDATION" "telegram.account-url must be an https:// or tg:// URL with no spaces or quotes (or empty to remove it)"
          new_tg_account_url="$v"; tg_account_url_set=1
        fi
        applied_keys+=("$k")
        ;;
      model)
        # Uniform model switch — writes the selected model into the type's
        # runtime config (see write_runtime_model). Applied below, picked up by
        # the deferred restart at the end of this function. Not stored in the
        # registry: `agent info` reads the live file so a model changed via the
        # native CLI directly stays the source of truth.
        [[ -n "$v" ]] || fail "$E_VALIDATION" "model cannot be empty"
        valid_model "$v" \
          || fail "$E_VALIDATION" "invalid model '$v' (allowed chars: letters/digits/._:/-)"
        # DIVE-10882: a model set here is the owner's CHOICE, and the update
        # never moves a chosen model. `model=default` on a codex seat hands it
        # back: it goes on the box's pinned default now and follows each
        # reviewed bump of that pin within its family.
        if [[ "$type" == codex && "$v" == default ]]; then
          v=$(codex_model_default)
          reg=$(jq --arg n "$name" '.agents[$n].modelSource = "default"' <<<"$reg")
        else
          reg=$(jq --arg n "$name" '.agents[$n].modelSource = "chosen"' <<<"$reg")
        fi
        case "$type" in
          claude|codex|grok|antigravity) ;;
          openclaw|hermes)
            # DIVE-7333: these two re-copy their account's config into the seat
            # on every boot, so a model written into the seat's own file would
            # be gone after the restart below. The pin lives in the seat's env
            # file instead and the boot applies it last.
            if [[ "$type" == "openclaw" && "$v" != */* ]]; then
              # openclaw ids carry the provider (anthropic/claude-haiku-5-5);
              # a bare id keeps the provider the seat is on now.
              local _oc_cur
              _oc_cur=$(resolve_agent_model openclaw "$name" || true)
              [[ "$_oc_cur" == */* ]] \
                || fail "$E_VALIDATION" "openclaw needs the provider in the model id, e.g. anthropic/$v"
              v="${_oc_cur%%/*}/$v"
            fi
            _MODEL_OVERRIDE="$v"
            env_dirty=1
            applied_keys+=("model")
            continue
            ;;
          *) fail "$E_VALIDATION" "type '$type' does not support 'model' config" ;;
        esac
        new_model="$v"
        applied_keys+=("model")
        # DIVE-10854: if this is an antigravity seat and `agy models` reports the
        # account's available models, refuse a model/tier the Google plan lacks
        # before writing settings.json or restarting. Fail-open when `agy models`
        # cannot be queried (offline, missing binary, timeout).
        if [[ "$type" == "antigravity" ]]; then
          _antigravity_check_model_offered "$name" "$v"
        fi
        # DIVE-5163: an explicit model is the seat's new intent. A family alias
        # is remembered for set-account; anything else is a pin and forgets it.
        if [[ "$type" == "claude" ]]; then
          if model_latest "$v" >/dev/null; then
            reg=$(jq --arg n "$name" --arg f "$v" '.agents[$n].modelFamily = $f' <<<"$reg")
          else
            reg=$(jq --arg n "$name" 'del(.agents[$n].modelFamily)' <<<"$reg")
          fi
        fi
        ;;
      effort|effortLevel)
        # Reasoning-effort switch. Claude persists effortLevel in settings.json;
        # Codex persists model_reasoning_effort in config.toml.
        # Levels match the plugin's EFFORT_LEVELS; xhigh/max are Opus-only at the
        # model level but we don't gate by model here (same as the plugin picker).
        [[ "$type" == "claude" || "$type" == "codex" ]] \
          || fail "$E_VALIDATION" "type '$type' does not support 'effort' config (claude/codex only)"
        case "$v" in
          low|medium|high|xhigh|max) ;;
          *) fail "$E_VALIDATION" "invalid effort '$v' (allowed: low, medium, high, xhigh, max)" ;;
        esac
        new_effort="$v"
        applied_keys+=("effort")
        ;;
      approval-policy|approval_policy)
        [[ "$type" == "codex" ]] \
          || fail "$E_VALIDATION" "type '$type' does not support 'approval-policy' config (codex only)"
        case "$v" in on-request|never) ;; *)
          fail "$E_VALIDATION" "invalid approval policy '$v' (allowed: on-request, never)" ;;
        esac
        new_approval_policy="$v"
        applied_keys+=("approval-policy")
        ;;
      sandbox|sandbox-mode|sandbox_mode)
        [[ "$type" == "codex" ]] \
          || fail "$E_VALIDATION" "type '$type' does not support 'sandbox' config (codex only)"
        case "$v" in read-only|workspace-write|danger-full-access) ;; *)
          fail "$E_VALIDATION" "invalid sandbox '$v' (allowed: read-only, workspace-write, danger-full-access)" ;;
        esac
        new_sandbox_mode="$v"
        applied_keys+=("sandbox")
        ;;
      auth-profile|auth.profile)
        if [[ -z "$v" || "$v" == "default" ]]; then
          reg=$(jq --arg n "$name" 'del(.agents[$n].authProfile)' <<<"$reg")
        else
          valid_profile_name "$v" \
            || fail "$E_VALIDATION" "invalid auth-profile (lowercase letters/digits/_-, start letter, <=32 chars)"
          [[ -f "${AUTH_PROFILES_DIR}/${v}/combined.env" ]] \
            || fail "$E_NOT_FOUND" "auth profile '$v' not configured — run: sudo 5dive agent auth set $type --api-key=... --auth-profile=$v"
          reg=$(jq --arg n "$name" --arg v "$v" '.agents[$n].authProfile = $v' <<<"$reg")
        fi
        # DIVE-5501: an account signed in to the OTHER harness (Claude <-> ChatGPT)
        # is a harness switch, not a rebind — refused here, before anything is
        # written, with the sentence every surface shows. The confirmed form is
        # --switch-harness (or `agent switch`), routed in main.sh.
        local _sw_to=""
        [[ -z "$v" || "$v" == default ]] || _sw_to=$(switch_target_for_account "$type" "$v")
        if [[ -n "$_sw_to" ]]; then
          fail "$E_VALIDATION" "$(switch_harness_warning "$name" "$type" "$_sw_to") Not changed — to do it, add --switch-harness (or run: 5dive agent switch $name --to=$_sw_to --account=${v:-default})."
        fi
        env_dirty=1
        profile_dirty=1
        applied_keys+=("auth-profile")
        ;;
      model_mode|modelMode)
        # DIVE-9565: Auto model per agent. The heartbeat reads this at dispatch
        # and sends /model per task; the strong tier is the seat's set model,
        # so nothing else is stored. Claude seats on a Claude login only: the
        # tier aliases mean nothing to an OpenRouter-mapped seat.
        # DIVE-9622: Codex seats on a ChatGPT login too (the light tier is an
        # OpenAI id, meaningless to an API key on another provider). The
        # frozen sentences below are what the API's partner route matches.
        case "$v" in
          auto|manual) ;;
          *) fail "$E_VALIDATION" "invalid model_mode '$v' (auto|manual)" ;;
        esac
        if [[ "$v" == auto ]]; then
          [[ "$type" == "claude" || "$type" == "codex" ]] \
            || fail "$E_VALIDATION" "Auto model works on Claude and Codex agents only (agent '$name' is type $type). It stays on its set model."
          if [[ "$type" == codex ]]; then
            codex_seat_on_chatgpt_login "$name" \
              || fail "$E_VALIDATION" "Auto model needs a ChatGPT login on a Codex agent, and agent '$name' runs on another AI account. It stays on its set model."
          else
            claude_seat_on_anthropic_login "$(jq -r --arg n "$name" '.agents[$n].authProfile // ""' <<<"$reg")" \
                "${AGENT_HOME_ROOT:-/home}/agent-${name}/.claude/settings.json" \
              || fail "$E_VALIDATION" "Auto model needs a Claude login, and agent '$name' runs on another AI account. It stays on its set model."
          fi
          reg=$(jq --arg n "$name" '.agents[$n].modelMode = "auto"' <<<"$reg")
        else
          reg=$(jq --arg n "$name" 'del(.agents[$n].modelMode)' <<<"$reg")
        fi
        applied_keys+=("model_mode")
        ;;
      autonomy|--autonomy)
        # DIVE-499: per-agent autonomy mode. claude takes the directive as
        # --append-system-prompt, codex as a managed block of ~/.codex/AGENTS.md
        # (DIVE-9634); other types have no equivalent yet.
        [[ "$type" == "claude" || "$type" == "codex" ]] \
          || fail "$E_VALIDATION" "type '$type' does not support 'autonomy' (claude and codex only)"
        valid_autonomy "$v" \
          || fail "$E_VALIDATION" "invalid autonomy '$v' (standard|yolo|son-of-anton|full)"
        _AUTONOMY_OVERRIDE="$v"
        autonomy_changed=1
        env_dirty=1
        applied_keys+=("autonomy")
        ;;
      chrome|--chrome)
        [[ "$type" == "claude" ]] \
          || fail "$E_VALIDATION" "type '$type' does not support 'chrome' (Claude in Chrome is a Claude Code feature)"
        case "$v" in
          on|1|true)   _CHROME_OVERRIDE=1 ;;
          off|0|false) _CHROME_OVERRIDE=0 ;;
          *) fail "$E_VALIDATION" "invalid chrome '$v' (on|off)" ;;
        esac
        # The extension is a box-wide Chrome policy (root, which this verb is).
        # Fail soft: no browser plugin, or a plugin before 1.44.0, says so and
        # the per-agent setting still lands.
        if [[ "$_CHROME_OVERRIDE" == 1 ]]; then
          "$0" browser claude enable >&2 \
            || warn "chrome=on for '$name', but the box's Chrome could not get the extension (5dive browser claude enable failed above; it needs the browser plugin 1.44.0 or later)."
        fi
        env_dirty=1
        applied_keys+=("chrome")
        ;;
      *) fail "$E_USAGE" "unknown config key: $k" ;;
    esac
  done
  # Pre-flight: setting channels=<plugin> without a token in the same call
  # only works if the connector secret is already on disk (e.g. rotating
  # the allowlist without touching the token). Otherwise the gateway boots
  # without credentials and silently goes deaf — better to fail loudly here.
  if [[ -n "$channels_changed_to" && "$channels_changed_to" != "none" ]]; then
    # Per-entry checks — channels= is a comma-separable list (DIVE-856), so
    # "telegram,dashboard" must run the telegram token check too. dashboard
    # needs no token (the plugin reads the box connectord bearer itself).
    if channel_in_list telegram "$channels_changed_to" \
        && [[ -z "$new_telegram_token" && ! -s "${CONNECTORS_DIR}/telegram-${name}.env" ]]; then
      fail "$E_VALIDATION" \
        "channels=telegram needs telegram.token=<token> in the same set call"
    fi
    if channel_in_list discord "$channels_changed_to" \
        && [[ -z "$new_discord_token" && ! -s "${CONNECTORS_DIR}/discord-${name}.env" ]]; then
      fail "$E_VALIDATION" \
        "channels=discord needs discord.token=<token> in the same set call"
    fi
  fi
  # DIVE-5133: checked BEFORE the registry write, so an account URL set on a seat
  # with no telegram channel refuses and changes nothing.
  # DIVE-5227: telegram.profile ALONE is staged on a seat with no bot yet. A
  # Mini App hire picks the bot's profile from the agent's role at hire time,
  # and the bot is connected later (from the dashboard); the line waits in the
  # channel .env, which the token writer (agent_setup.sh) rewrites keeping every
  # other key, so the bot's first boot comes up in the profile the hire chose.
  if (( tg_profile_set || tg_account_url_set )); then
    local _tg_pre_channels
    _tg_pre_channels=$(jq -r --arg n "$name" '.agents[$n].channels // "none"' <<<"$reg")
    if ! channel_in_list telegram "$_tg_pre_channels" && (( tg_account_url_set )); then
      fail "$E_VALIDATION" "telegram.account-url requires channels=telegram (current: $_tg_pre_channels)"
    fi
  fi
  # DIVE-7895: an explicit model= on a claude seat is checked against the
  # account the seat will run on (after any auth-profile= in this same call),
  # BEFORE anything is written. A Claude login refuses what Anthropic can never
  # serve; every other account takes the id with a warning naming the undo, and
  # the model it replaces is kept in the registry (.modelPrev) for that undo.
  if [[ "$type" == "claude" && -n "$new_model" ]]; then
    local _mv_prof _mv_cur _mv_settings
    _mv_prof=$(jq -r --arg n "$name" '.agents[$n].authProfile // ""' <<<"$reg")
    _mv_settings="${AGENT_HOME_ROOT:-/home}/agent-${name}/.claude/settings.json"
    _mv_cur=$(resolve_agent_model claude "$name") || _mv_cur=""
    if claude_seat_on_anthropic_login "$_mv_prof" "$_mv_settings"; then
      claude_model_servable_on_anthropic "$new_model" \
        || fail "$E_VALIDATION" "'$new_model' is not a Claude model, and agent '$name' runs on a Claude login (account '${_mv_prof:-this box}'), which cannot serve it. Use a family: $(model_families | paste -sd, - | sed 's/,/, /g') (or a claude-* id). To run another vendor's model, move the seat to an account for it first (auth-profile=<account>)."
      claude_model_alias_known "$new_model" || claude_model_id_known "$new_model" \
        || warn "'$new_model' is a claude-* id 5dive does not know yet. If Anthropic does not serve it, agent '$name' stops answering after the restart. Undo: 5dive agent config $name set model=${_mv_cur:-sonnet}"
    elif ! claude_model_alias_known "$new_model" && ! claude_model_id_known "$new_model" \
        && ! claude_model_mapped_by_profile "$new_model" "$_mv_prof"; then
      warn "'$new_model' is not a model 5dive knows. It is accepted because account '${_mv_prof:-this box}' may serve it, but if the id is wrong agent '$name' stops answering after the restart. Undo: 5dive agent config $name set model=${_mv_cur:-sonnet}"
    fi
    if [[ -n "$_mv_cur" && "$_mv_cur" != "$new_model" ]]; then
      reg=$(jq --arg n "$name" --arg p "$_mv_cur" '.agents[$n].modelPrev = $p' <<<"$reg")
    fi
  fi
  # DIVE-5163: moving a claude seat to another account re-derives its model the
  # way create/import did, so a seat that asked for "sonnet" gets real Claude
  # Sonnet on a client's own Claude account and the account's mapped id (e.g.
  # deepseek/deepseek-v4.1-flash) back on the seeded OpenRouter one. Only a seat
  # still on what its OLD account resolved the family to (or on the family's
  # current claude-* id, which every pre-5163 import wrote) is moved: anything
  # else is a deliberate pin. A bare alias needs nothing — Claude Code applies
  # the new account's map to it on its own. An explicit model= in this call wins.
  # Re-setting the SAME account is therefore the one-off heal for a seat that
  # was imported before this fix.
  # DIVE-7786: a seat with no recorded family whose model is a vendor slug (a
  # custom pack imported on the seeded OpenRouter account) reads its family back
  # through the OLD account's tier map. And a model Anthropic cannot serve is
  # never left on an Anthropic login: it becomes Sonnet, with the step printed.
  if (( profile_dirty )) && [[ "$type" == "claude" && -z "$new_model" ]]; then
    local _mf _mf_rec _mcur _mwant _new_prof
    _mcur=$(resolve_agent_model claude "$name") || _mcur=""
    _mf_rec=$(jq -r --arg n "$name" '.agents[$n].modelFamily // ""' <<<"$reg")
    _mf="$_mf_rec"
    [[ -n "$_mf" ]] || _mf=$(model_family_of "$_mcur")
    [[ -n "$_mf" || -z "$_mcur" ]] || _mf=$(model_family_by_map "$_mcur" "$prev_profile")
    _new_prof=$(jq -r --arg n "$name" '.agents[$n].authProfile // ""' <<<"$reg")
    if [[ -n "$_mf" && -n "$_mcur" && "$_mcur" != "$_mf" ]] \
        && { [[ "$_mcur" == "$(resolve_model_for_profile "$_mf" "$prev_profile")" ]] \
             || [[ "$_mcur" == "$(model_latest "$_mf")" ]]; }; then
      _mwant=$(resolve_model_for_profile "$_mf" "$_new_prof")
      if [[ -n "$_mwant" && "$_mwant" != "$_mcur" ]]; then
        step "Re-deriving model for account '${_new_prof:-default}': $_mf -> $_mwant (was $_mcur)"
        new_model="$_mwant"
        applied_keys+=("model")
        [[ -n "$_mf_rec" ]] \
          || reg=$(jq --arg n "$name" --arg f "$_mf" '.agents[$n].modelFamily = $f' <<<"$reg")
      fi
    fi
    if [[ -z "$new_model" && -n "$_mcur" ]] && ! claude_model_ok_on_anthropic "$_mcur" \
        && profile_is_anthropic_login "$_new_prof"; then
      _mwant=$(resolve_model_for_profile sonnet "$_new_prof")
      step "'$_mcur' is not a Claude model and account '$_new_prof' is a Claude login, which cannot run it: model -> $_mwant (Sonnet)"
      new_model="$_mwant"
      applied_keys+=("model")
      reg=$(jq --arg n "$name" '.agents[$n].modelFamily = "sonnet"' <<<"$reg")
    fi
  fi
  # DIVE-7786: a registry `model` field (stamped by a writer outside this verb)
  # follows the model written below, so nothing re-rendering from the registry
  # can bring back the id this call replaced.
  if [[ -n "$new_model" ]] && jq -e --arg n "$name" '.agents[$n] | has("model")' <<<"$reg" >/dev/null 2>&1; then
    reg=$(jq --arg n "$name" --arg m "$new_model" '.agents[$n].model = $m' <<<"$reg")
  fi
  # DIVE-7747: AN ACCOUNT MOVE IS ALL OR NOTHING. From the registry write below
  # to the queued restart, the seat's account lives in four places (registry,
  # binding event, agents.d env, -auth.env link) and the restart is what makes
  # the live process read the last two. On teal-fox 2026-11-04 three rotation
  # seats had a registry that moved while the env/link/restart did not, and sat
  # walled until the weekly reset. The rotate is fired by the seat's own
  # StopFailure hook under an 8s timeout: the timeout kills the non-root caller,
  # the root half keeps going with a stderr nobody reads, and the first `step`
  # line after the registry write took a SIGPIPE. So inside this window a closed
  # pipe and a terminate/hangup/interrupt cannot stop the move halfway, the
  # env/link writers run where a `fail` cannot exit past the rollback, and the
  # move is checked on disk before the restart is queued. A step that does not
  # land puts the registry and binding back and refuses, naming that step.
  local _mv_step="" _mv_traps=""
  if (( profile_dirty )); then
    _mv_traps=$(trap -p PIPE HUP TERM INT)
    trap '' PIPE HUP TERM INT
  fi
  echo "$reg" | registry_write
  # DIVE-9565: model_mode is read by the heartbeat at dispatch, never by the
  # running session, so a call that set only it is done here — no restart.
  if [[ "${applied_keys[*]-}" == "model_mode" ]]; then
    ok "config applied." '{name:$n, applied:["model_mode"]}' --arg n "$name"
    return 0
  fi
  # DIVE-8284: a sandboxed seat holds no sudoers, except the two self-only web
  # chat rails while it has the dashboard channel. Without them the chat adapter
  # cannot reach the app and the seat is silently deaf.
  if [[ -n "$channels_changed_to" ]] \
     && [[ "$(jq -r --arg n "$name" '.agents[$n].isolation // ""' <<<"$reg")" == "sandboxed" ]]; then
    sync_sandboxed_chat_sudoers "agent-${name}" "$channels_changed_to" >/dev/null
  fi
  # DIVE-4589: the binding event is written after the registry write has SUCCEEDED
  # (a failed write must not leave a rebind recorded that never happened) and
  # before the env rewrite + auth-symlink re-point below — which is what actually
  # makes the new credential reachable. So the event's ts is a lower bound on the
  # first turn that could have used the new account: acceptance criterion 4.
  # Every rebind path in the CLI (set-account, rotation, failover, a create that
  # passes --auth-profile) funnels through this one function, so there is one
  # emitter rather than one per caller.
  if (( profile_dirty )) && declare -F account_binding_record >/dev/null 2>&1; then
    local _bind_to
    _bind_to=$(jq -r --arg n "$name" '.agents[$n].authProfile // ""' <<<"$reg")
    account_binding_record "$name" "$_bind_to" "${_5D_BINDING_REASON:-config-set}" || true
  fi
  if (( env_dirty )); then
    step "Rewriting ${ENV_DIR}/${name}.env"
    local new_channels new_workdir new_profile
    new_channels=$(jq -r --arg n "$name" '.agents[$n].channels // "none"' <<<"$reg")
    new_workdir=$(jq -r --arg n "$name" '.agents[$n].workdir // empty' <<<"$reg")
    new_profile=$(jq -r --arg n "$name" '.agents[$n].authProfile // empty' <<<"$reg")
    if (( profile_dirty )); then
      ( write_agent_env "$name" "$type" "$new_channels" "$new_workdir" "$new_profile" ) \
        || _mv_step="env file"
    else
      write_agent_env "$name" "$type" "$new_channels" "$new_workdir" "$new_profile"
    fi
    if (( profile_dirty )) && [[ -z "$_mv_step" ]]; then
      step "Re-pointing ${ENV_DIR}/${name}-auth.env"
      ( link_agent_profile "$name" "$new_profile" ) || _mv_step="auth link"
      # DIVE-7101: the restart below boots the seat as itself, and it cannot
      # read the new account's openclaw key store; push the key in as root.
      if [[ -z "$_mv_step" && "$type" == openclaw ]] && declare -F seed_openclaw_state_into_seat >/dev/null 2>&1; then
        seed_openclaw_state_into_seat "$name" "$new_profile" || true
      fi
    fi
    # DIVE-7747: read back what the next start will boot on, not what we meant.
    if (( profile_dirty )) && [[ -z "$_mv_step" ]]; then
      local _on_env _on_link
      IFS=$'\t' read -r _on_env _on_link < <(agent_profile_on_disk "$name")
      if [[ "$_on_env" != "$new_profile" ]]; then _mv_step="env file"
      elif [[ "$_on_link" != "$new_profile" ]]; then _mv_step="auth link"
      fi
    fi
    if [[ -n "$_mv_step" ]]; then
      _config_move_abort "$name" "$type" "$prev_profile" "$new_profile" "$_mv_step" "$_mv_traps"
    fi
  fi
  # DIVE-345: removing the channel must strip the stale telegram wiring left on
  # disk, else the agent re-enters the telegram wait_for_message loop on next
  # boot despite channels=none (agy, 2026-06-13). Reversible (moves to
  # .disabled-<ts>); the connector token is kept for one-flag re-enable.
  # List-aware (DIVE-856): any channels= value that drops telegram (none,
  # or a list without it, e.g. "dashboard") strips the stale wiring.
  if [[ -n "$channels_changed_to" ]] && ! channel_in_list telegram "$channels_changed_to"; then
    local _td_type
    _td_type=$(jq -r --arg n "$name" '.agents[$n].type // empty' <<<"$reg")
    teardown_telegram_wiring "$name" "$_td_type"
  fi
  # Channel attach / rotate: when this call touched telegram.* or discord.*
  # we need to push the new values into each type's native state dir, the
  # same way cmd_create does. install_channel_for_agent routes to the right
  # helper (install_channel_plugin_for_agent for claude — installs the
  # plugin if missing + seeds access.json with allowed_users; openclaw
  # channels add for openclaw; ~/.hermes/.env write for hermes).
  #
  # A bare channels=telegram (token already on disk from a prior call) must
  # ALSO dispatch: the deferred restart below boots the session with
  # `--channels plugin:telegram@…`, and if the plugin was never staged for
  # this user the session comes up with no telegram tool and the agent
  # improvises (raw Bot-API curl — seen live on the demo box, DIVE-250).
  # The install helpers are idempotent, so re-running on an already-staged
  # agent is a cheap no-op.
  local effective_channels
  effective_channels=$(jq -r --arg n "$name" '.agents[$n].channels // "none"' <<<"$reg")
  # `-n "$new_allowed_users"`: a bare `telegram.allowed-users=` set (no token
  # rotation, no channels= change) must still re-run the dispatch — that's the
  # ONLY path that seeds access.json (via install_channel_for_agent ->
  # seed_telegram_access_allowlist). Without this the key validated, reported
  # success in applied_keys, and silently no-op'd the allowlist write. The
  # token falls back to the stored connector secret below, so no token is
  # required in the call. (Seeding is additive — it appends new ids; removing
  # an id still goes through `telegram-access set`.)
  # DIVE-4413: `-n "$new_home_channel"` for the same reason `-n "$new_allowed_users"`
  # is here — a bare `telegram.home-channel=` set touched neither of the other two
  # conditions, so it skipped the dispatch entirely, validated, landed in
  # applied_keys and wrote nothing anywhere. That was half of the accept-and-drop.
  if [[ -n "$new_telegram_token" || -n "$new_allowed_users" || -n "$new_home_channel" ]] \
      || { [[ -n "$channels_changed_to" ]] && channel_in_list telegram "$channels_changed_to"; }; then
    channel_in_list telegram "$effective_channels" \
      || fail "$E_VALIDATION" "telegram.* keys require channels=telegram (current: $effective_channels)"
    local token_for_install="$new_telegram_token"
    if [[ -z "$token_for_install" ]]; then
      # Token wasn't part of this call — pull the one already on disk so
      # the install helper still has something to register/seed. Falls
      # through to the connector-secret file written on the prior call.
      token_for_install=$(grep -E '^TELEGRAM_BOT_TOKEN=' "${CONNECTORS_DIR}/telegram-${name}.env" 2>/dev/null \
        | head -1 | cut -d= -f2-) || token_for_install=""
      [[ -n "$token_for_install" ]] \
        || fail "$E_NOT_FOUND" "no stored telegram token for agent '$name' — include telegram.token=<token>"
    fi
    if [[ -n "$new_telegram_token" ]]; then
      step "Writing ${CONNECTORS_DIR}/telegram-${name}.env"
      write_channel_secret telegram "$name" TELEGRAM_BOT_TOKEN "$new_telegram_token"
    fi
    # DIVE-7101: a bot attached AFTER the hire inherits the box's known
    # operator id(s), as `agent create` already does, so the owner's first DM
    # is answered instead of met with a pairing code. First attach only: on an
    # openclaw seat this write replaces the allowlist, and a rotation must not
    # drop ids someone added since.
    local allowed_for_install="$new_allowed_users"
    if [[ -z "$allowed_for_install" && -n "$new_telegram_token" ]] \
       && ! channel_in_list telegram "$prev_channels" && declare -F _operator_ids >/dev/null 2>&1; then
      allowed_for_install=$(_operator_ids)
      [[ -z "$allowed_for_install" ]] || step "Auto-pairing '$name' to known operator(s): $allowed_for_install"
    fi
    step "Installing telegram channel for agent '$name' (type=$type)"
    _config_install_channel "$prev_channels" "$type" telegram "$name" \
      "$token_for_install" "$new_home_channel" "$allowed_for_install"
    # DIVE-6701: a bot attached after the hire answers to the card name too.
    _tg_call_names_seed "$name" "$type" >/dev/null 2>&1 || true
    # DIVE-7478: a bot attached now greets its owner at once and shows "typing"
    # until the restarted session polls. First attach only: a token rotation on a
    # seat in use must not say hello again.
    if [[ -n "$new_telegram_token" ]] && ! channel_in_list telegram "$prev_channels"; then
      _tg_connect_greet_launch "$name" "$type"
    fi
    # DIVE-4413: install_channel_for_agent hands home_channel to the hermes and
    # openclaw installers ONLY (agent_setup.sh) — every other type took the value
    # and discarded it. The access.json types have a real lever for the same
    # intent, so write it here rather than threading a second meaning through a
    # dispatch whose other arms would keep ignoring it. Never accept-and-drop:
    # a type with no lever at all cannot reach this branch, because
    # _tg_access_state_dir refuses it and the else-arm names the reason.
    if [[ -n "$new_home_channel" ]] && [[ "$type" != "hermes" && "$type" != "openclaw" ]]; then
      if _tg_access_state_dir "agent-${name}" "$type" >/dev/null 2>&1; then
        seed_telegram_home_channel "$name" "$type" "$new_home_channel" "$new_home_thread"
      else
        fail "$E_VALIDATION" "type '$type' has no telegram home-channel binding — set the destination in the agent's own channel state instead of here"
      fi
    fi
    # Hermes' messaging gateway is a separate user systemd unit from the
    # tmux loop. cmd_create wires it up only when channels=telegram|discord
    # at create time; attaching a channel post-create (channels was "none")
    # leaves the unit uninstalled, so the agent-start.sh `gateway restart`
    # at the end of this function would warn-and-skip. Install + start it
    # here (idempotent — safe if cmd_create already did it for a token
    # rotation). openclaw handles its own gateway state inside
    # install_channel_for_openclaw_agent, so no parallel hook there.
    if [[ "$type" == "hermes" ]]; then
      ensure_hermes_gateway "$name"
    fi
    # Cache the bot @handle in the registry so the dashboard's agents list
    # can render the t.me/<bot> deep link without an extra getMe roundtrip
    # (mirrors cmd_create's post-install backfill — best-effort, a network
    # blip shouldn't fail config). cmd_config already runs under the
    # registry lock so a direct in-place update is safe.
    local bu
    if bu=$(fetch_bot_username "$token_for_install" 2>/dev/null) && [[ -n "$bu" ]]; then
      reg=$(registry_read)
      jq --arg n "$name" --arg u "$bu" \
        '.agents[$n].botUsername = $u' <<<"$reg" | registry_write
    fi
  fi
  # DIVE-5133: the lite profile lives in the SAME .env the plugin reads its
  # token from, so it is written after the telegram dispatch above has created
  # the state dir and written the token. The deferred restart below restarts
  # the channel, which is what pushes the new command menu to the bot.
  if (( tg_profile_set || tg_account_url_set )); then
    local _tg_prof_val=""
    [[ "$new_tg_profile" == "lite" ]] && _tg_prof_val="lite"
    if (( tg_profile_set )); then
      step "Writing TELEGRAM_PROFILE=${_tg_prof_val:-<unset>} for agent '$name'"
      set_claude_telegram_env_key "$name" TELEGRAM_PROFILE "$_tg_prof_val" "$type"
    fi
    if (( tg_account_url_set )); then
      step "Writing TELEGRAM_ACCOUNT_URL=${new_tg_account_url:-<unset>} for agent '$name'"
      set_claude_telegram_env_key "$name" TELEGRAM_ACCOUNT_URL "$new_tg_account_url" "$type"
    fi
  fi
  if [[ -n "$new_discord_token" ]] \
      || { [[ -n "$channels_changed_to" ]] && channel_in_list discord "$channels_changed_to"; }; then
    channel_in_list discord "$effective_channels" \
      || fail "$E_VALIDATION" "discord.token requires channels=discord (current: $effective_channels)"
    # Same bare-attach rule as telegram above (DIVE-250): channels=discord
    # without a token in this call falls back to the stored connector secret
    # (the pre-flight above guarantees one exists).
    local discord_token_for_install="$new_discord_token"
    if [[ -z "$discord_token_for_install" ]]; then
      discord_token_for_install=$(grep -E '^DISCORD_BOT_TOKEN=' "${CONNECTORS_DIR}/discord-${name}.env" 2>/dev/null \
        | head -1 | cut -d= -f2-) || discord_token_for_install=""
      [[ -n "$discord_token_for_install" ]] \
        || fail "$E_NOT_FOUND" "no stored discord token for agent '$name' — include discord.token=<token>"
    fi
    if [[ -n "$new_discord_token" ]]; then
      step "Writing ${CONNECTORS_DIR}/discord-${name}.env"
      write_channel_secret discord "$name" DISCORD_BOT_TOKEN "$new_discord_token"
    fi
    step "Installing discord channel for agent '$name' (type=$type)"
    _config_install_channel "$prev_channels" "$type" discord "$name" \
      "$discord_token_for_install" "$new_home_channel" "$new_allowed_users"
    if [[ "$type" == "hermes" ]]; then
      ensure_hermes_gateway "$name"
    fi
  fi
  # DIVE-856 dashboard chat attach — the one-tap "Enable chat" path
  # (`config set channels=<current>,dashboard` via the exec tunnel). No token
  # or extra keys: the plugin reads the box connectord bearer itself, so the
  # dispatch is gated purely on channels= in this call. Idempotent like the
  # telegram/discord dispatches above.
  if [[ -n "$channels_changed_to" ]] && channel_in_list dashboard "$channels_changed_to"; then
    step "Installing dashboard channel for agent '$name' (type=$type)"
    _config_install_channel "$prev_channels" "$type" dashboard "$name" ""
    # DIVE-7349: on hermes the web chat is answered inside the messaging
    # gateway (its 5dive channel plugin), so a web-chat-only seat needs it too.
    [[ "$type" == "hermes" ]] && ensure_hermes_gateway "$name"
  fi
  # DIVE-3333 buzz attach. Same token-free shape as dashboard above: the buzz
  # plugin carries no per-agent secret, so the dispatch is gated purely on
  # channels= in this call. Without this block `config set channels=<cur>,buzz`
  # never staged the plugin, and the fail-closed gate below — which DOES check
  # buzz — was unsatisfiable on every seat not CREATED with buzz (cmd_create
  # stages it, cmd_config did not). The advice it printed ("Re-run: … set
  # channels=<same>") re-entered the identical path and failed identically.
  if [[ -n "$channels_changed_to" ]] && channel_in_list buzz "$channels_changed_to"; then
    step "Installing buzz channel for agent '$name' (type=$type)"
    _config_install_channel "$prev_channels" "$type" buzz "$name" ""
  fi
  # DIVE-7658 teams attach: the same token-free shape. Its per-agent settings
  # (bot id, tenant, secret) are written by `5dive agent teams connect`, which
  # is what calls this.
  if [[ -n "$channels_changed_to" ]] && channel_in_list teams "$channels_changed_to"; then
    step "Installing teams channel for agent '$name' (type=$type)"
    _config_install_channel "$prev_channels" "$type" teams "$name" ""
  fi
  # DIVE-8315: every channel a plugin declares, the same token-free shape. The
  # plugin's own verb (e.g. its connect) writes the per-agent settings.
  if [[ -n "$channels_changed_to" ]]; then
    local _pch_i _pch_i_list
    _pch_i_list=$(plugin_channels_in "$channels_changed_to")
    while IFS= read -r _pch_i; do
      [[ -n "$_pch_i" ]] || continue
      step "Installing $_pch_i channel for agent '$name' (type=$type)"
      _config_install_channel "$prev_channels" "$type" "$_pch_i" "$name" ""
    done <<<"$_pch_i_list"
  fi
  if [[ -n "$new_model" ]]; then
    step "Writing model=$new_model into $type runtime config"
    write_runtime_model "$type" "$name" "$new_model"
  fi
  if [[ -n "$new_effort" ]]; then
    step "Writing effort=$new_effort into $type runtime config"
    write_runtime_effort "$type" "$name" "$new_effort"
    [[ "$type:$new_effort" != claude:max ]] || warn "Claude Code does not save max per model, so '$name' will run at xhigh (DIVE-11177)"
  fi
  if [[ -n "$new_approval_policy" ]]; then
    step "Writing approval_policy=$new_approval_policy into codex runtime config"
    write_runtime_codex_setting "$name" approval_policy "$new_approval_policy"
  fi
  if [[ -n "$new_sandbox_mode" ]]; then
    step "Writing sandbox_mode=$new_sandbox_mode into codex runtime config"
    write_runtime_codex_setting "$name" sandbox_mode "$new_sandbox_mode"
  fi
  # Fail-closed gate (DIVE-250): when this call attached a channel to a
  # claude agent, the restarted session boots with `--channels
  # plugin:<ch>@<marketplace>` (see 5dive-agent-start) and comes up with NO
  # channel tool if the plugin cache isn't staged yet. The dispatch above is
  # synchronous so the cache dir should already exist; poll briefly to absorb
  # any in-flight stager, then refuse to restart into a known-deaf session
  # rather than let the agent improvise. Scoped to channels_changed_to (not
  # every config call) so e.g. `model=` on a legacy claude-plugins-official
  # telegram agent can't trip a spurious marketplace mismatch.
  if [[ "$type" == "claude" && -n "$channels_changed_to" && "$channels_changed_to" != "none" ]]; then
    # Per-entry gate (DIVE-856): every channel in the new list boots as its
    # own `--channels plugin:<ch>@<marketplace>`, so each plugin cache must
    # be staged before the restart — one missing plugin means a deaf session.
    local gate_ch gate_marketplace gate_dir gate_waited
    for gate_ch in ${channels_changed_to//,/ }; do
      local gate_plugin="$gate_ch"
      case "$gate_ch" in
        telegram|dashboard|buzz|teams) gate_marketplace="5dive-plugins" ;;
        discord)            gate_marketplace="claude-plugins-official" ;;
        *)
          # DIVE-8315: a plugin channel is cached under its own plugin@marketplace.
          local _gpe; _gpe=$(plugin_channel "$gate_ch") || continue
          gate_marketplace=$(jq -r .marketplace <<<"$_gpe"); gate_plugin=$(jq -r .plugin <<<"$_gpe") ;;
      esac
      gate_dir="/home/agent-${name}/.claude/plugins/cache/${gate_marketplace}/${gate_plugin}"
      gate_waited=0
      while [[ ! -d "$gate_dir" ]] && (( gate_waited < 15 )); do
        sleep 1; gate_waited=$((gate_waited + 1))
      done
      if [[ ! -d "$gate_dir" ]]; then
        # DIVE-3333: roll the declared channel list back to its pre-call value
        # before failing. The registry + agents.d env write committed above,
        # long before this gate; leaving them means we refuse the restart here
        # but the seat still boots `--channels plugin:<ch>@<marketplace>` on
        # its NEXT start (supervisor wake, reboot, `agent start`, selfupdate)
        # with no plugin staged — exactly the deaf session this gate exists to
        # prevent, just deferred. Rolling back keeps the refusal honest: the
        # call fails and changes nothing.
        _config_rollback_channels "$name" "$type" "$prev_channels"
        fail "$E_GENERIC" \
          "$gate_ch plugin not staged for agent '$name' ($gate_dir missing) — refusing to restart into a session with no $gate_ch tool. No restart fired and channels was rolled back to '$prev_channels'. NOTE: only channels is rolled back — any model=/effort=/workdir=/autonomy= in the same call stayed applied and take effect on the next restart. Re-running the same command will fail the same way — check that the $gate_marketplace marketplace is reachable for user agent-$name (\`sudo -u agent-$name ls ~/.claude/plugins/cache/$gate_marketplace\`) and see the install output above for why staging did not complete."
      fi
    done
  fi
  # Defer the restart so the calling process (often `sudo -n 5dive agent
  # set-account` invoked from inside the agent's own bot) gets to return
  # before its service is torn down. An immediate `systemctl restart` here
  # SIGTERMs our own sudo subprocess → caller sees a spurious failure even
  # though the config write committed. systemd-run --on-active=1 --collect
  # fires the restart ~1s later as a transient unit that survives our exit.
  # DIVE-7353: AccuracySec, or "~1s" is anywhere up to a minute (systemd's
  # default timer slack): a pin then a message, as init-smoke and a person do,
  # had the restart land mid-reply 15s later and kill the session answering it.
  #
  # DIVE-9999: try-restart, never restart. `systemctl restart` STARTS a stopped
  # unit, so a bulk config rollout (teal-fox 2026-12-03, channels=…,email on
  # every seat) brought 4 operator-parked seats back up. try-restart restarts a
  # running seat and leaves a stopped one stopped: the config is saved and the
  # seat reads it at its next start. Starting a seat is `agent start`'s job.
  local _cfg_restart=queued
  if systemctl is-active --quiet "5dive-agent@${name}.service" 2>/dev/null; then
    step "Restarting agent to apply (deferred ~1s)"
    # DIVE-10854: mark a short restart window so `agent list` polling right as
    # the ~1s deferred `try-restart` tears the unit down reports "activating"
    # instead of a transient "deactivating"/"inactive" that apps render as Stopped.
    _agent_mark_restarting "$name" 15
  else
    _cfg_restart=not-running
    step "Agent '$name' is not running: saved; applies at next start (not started)"
  fi
  if (( profile_dirty )); then
    # DIVE-7747: an account move is done when the restart is QUEUED; a seat whose
    # files moved and whose process was never told to re-read them is the drift.
    # A stopped seat holds no stale process: the moved files are what its next
    # start reads, so a queued try-restart (a no-op on it) still closes the move.
    systemd-run --on-active=1 --timer-property=AccuracySec=100ms --collect \
      /bin/systemctl try-restart "5dive-agent@${name}.service" >&2 \
      || _config_move_abort "$name" "$type" "$prev_profile" \
           "$(jq -r --arg n "$name" '.agents[$n].authProfile // empty' <<<"$reg")" "restart" "$_mv_traps"
    trap - PIPE HUP TERM INT
    eval "$_mv_traps"
  else
    systemd-run --on-active=1 --timer-property=AccuracySec=100ms --collect \
      /bin/systemctl try-restart "5dive-agent@${name}.service" >&2
  fi
  local applied_json
  applied_json=$(printf '%s\n' "${applied_keys[@]+"${applied_keys[@]}"}" | jq -R . | jq -cs '. | map(select(length > 0))')
  if [[ "$_cfg_restart" == queued ]]; then
    ok "config applied." \
       '{name:$n, applied:$a, restart:$r}' \
       --arg n "$name" --argjson a "$applied_json" --arg r "$_cfg_restart"
  else
    ok "config saved; applies at next start (agent '$name' is not running and was not started)." \
       '{name:$n, applied:$a, restart:$r}' \
       --arg n "$name" --argjson a "$applied_json" --arg r "$_cfg_restart"
  fi
}

# DIVE-7747: an account move that did not land. Put the registry, the binding
# history and both files back on <prev>, restore the caller's signal traps and
# refuse, naming the step. Nothing is restarted: the seat is still on <prev>.
# A caller that wants the step as data (the rotate's rotated:false envelope)
# names a file in _5D_MOVE_STEP_FILE.
_config_move_abort() { # <name> <type> <prev> <target> <step> <saved-traps>
  local name="$1" type="$2" prev="$3" target="$4" mstep="$5" traps="$6" rb_reg rb_ch rb_wd
  rb_reg=$(registry_read)
  if [[ -n "$prev" ]]; then
    rb_reg=$(jq --arg n "$name" --arg v "$prev" '.agents[$n].authProfile = $v' <<<"$rb_reg")
  else
    rb_reg=$(jq --arg n "$name" 'del(.agents[$n].authProfile)' <<<"$rb_reg")
  fi
  printf '%s\n' "$rb_reg" | registry_write
  if declare -F account_binding_record >/dev/null 2>&1; then
    account_binding_record "$name" "$prev" "${_5D_BINDING_REASON:-config-set}-rollback" || true
  fi
  rb_ch=$(jq -r --arg n "$name" '.agents[$n].channels // "none"' <<<"$rb_reg")
  rb_wd=$(jq -r --arg n "$name" '.agents[$n].workdir // empty' <<<"$rb_reg")
  ( write_agent_env "$name" "$type" "$rb_ch" "$rb_wd" "$prev" ) || true
  ( link_agent_profile "$name" "$prev" ) || true
  [[ -z "${_5D_MOVE_STEP_FILE:-}" ]] || printf '%s\n' "$mstep" >"$_5D_MOVE_STEP_FILE" 2>/dev/null || true
  trap - PIPE HUP TERM INT
  eval "$traps"
  fail "$E_GENERIC" "moving '$name' to account '${target:-default}' did not finish: the ${mstep} step did not land. Put back on '${prev:-default}' (registry, env file and auth link); no restart was queued, the seat keeps running '${prev:-default}'."
}

# DIVE-10854: record a short restart window (`<epoch>`) so `agent list` does
# not misreport a deferred `try-restart` as Stopped. Best-effort; `agent stop`
# removes this stamp immediately.
_agent_mark_restarting() {
  local name="$1" ttl="${2:-15}" dir="${STATE_DIR:-/var/lib/5dive}/restarting" until
  [[ -n "$name" && "$name" != */* && "$name" != .* ]] || return 0
  until=$(( $(date +%s) + ttl ))
  mkdir -p "$dir" 2>/dev/null || return 0
  chmod 755 "$dir" 2>/dev/null || true
  printf '%s\n' "$until" > "${dir}/${name}.tmp.$$" 2>/dev/null || return 0
  chmod 644 "${dir}/${name}.tmp.$$" 2>/dev/null || true
  mv -f "${dir}/${name}.tmp.$$" "${dir}/${name}" 2>/dev/null || rm -f "${dir}/${name}.tmp.$$" 2>/dev/null || true
}

# DIVE-10854: verify an antigravity model/tier against the seat's `agy models`
# list. Refuses with E_VALIDATION when the list is readable and omits the
# requested model; fails open when `agy models` cannot be queried.
_antigravity_check_model_offered() {
  local name="$1" want="$2" raw="" bin="${AGY_BIN:-/home/claude/.local/bin/agy}"
  if [[ -n "${ANTIGRAVITY_MODELS_CMD:-}" ]]; then
    raw=$("$ANTIGRAVITY_MODELS_CMD" "$name" 2>/dev/null) || raw=""
  elif [[ -x "$bin" ]]; then
    raw=$(timeout 10 sudo -n -u "agent-${name}" -H "$bin" models 2>/dev/null) || raw=""
  else
    return 0
  fi
  local rc=0
  _ANTIGRAVITY_WANT="$want" python3 -I -c '
import os, re, sys
want = os.environ["_ANTIGRAVITY_WANT"].strip()
rows = []
for line in sys.stdin:
    if "\t" not in line:
        continue
    mid, lbl = line.split("\t", 1)
    mid, lbl = mid.strip(), lbl.strip()
    if mid:
        rows.append((mid, lbl))
if not rows:
    sys.exit(0)  # unreadable/empty list: fail open
suffix_re = re.compile(r"^" + re.escape(want) + r"-(?:low|medium|high|xhigh)$")
for mid, lbl in rows:
    if mid == want or lbl == want or suffix_re.match(mid):
        sys.exit(0)
sys.exit(42)
' <<<"$raw" || rc=$?
  if (( rc == 42 )); then
    local label=""
    case "$want" in
      gemini-4-carbon|gemini-4-carbon-*)     label="Carbon" ;;
      gemini-4-neon|gemini-4-neon-*)         label="Neon" ;;
      gemini-4-hydrogen|gemini-4-hydrogen-*) label="Hydrogen" ;;
    esac
    if [[ -n "$label" ]]; then
      fail "$E_VALIDATION" "$label isn't available on this Google plan (needs a higher Google plan)"
    fi
    fail "$E_VALIDATION" "model '$want' isn't available on this Google plan"
  fi
}

# DIVE-6005: put the declared channel list back to its pre-call value, registry
# AND agents.d env (5dive-agent-start reads the env). A no-op when nothing moved.
_config_rollback_channels() { # <name> <type> <prev_channels>
  local name="$1" type="$2" prev="$3" rb_reg rb_workdir rb_profile
  rb_reg=$(registry_read)
  [[ "$(jq -r --arg n "$name" '.agents[$n].channels // "none"' <<<"$rb_reg")" == "$prev" ]] && return 0
  rb_reg=$(jq --arg n "$name" --arg v "$prev" '.agents[$n].channels = $v' <<<"$rb_reg")
  printf '%s\n' "$rb_reg" | registry_write
  rb_workdir=$(jq -r --arg n "$name" '.agents[$n].workdir // empty' <<<"$rb_reg")
  rb_profile=$(jq -r --arg n "$name" '.agents[$n].authProfile // empty' <<<"$rb_reg")
  write_agent_env "$name" "$type" "$prev" "$rb_workdir" "$rb_profile"
}

# DIVE-6005: install_channel_for_agent, but a failure rolls the channel list back
# before the call fails. The registry write commits long before this dispatch, and
# the installer's own `fail` exits on the spot, so without this a failed install
# (the marketplace clone racing a just-hired seat's first boot, DIVE-6000's live
# arm) left channels=dashboard declared with no plugin: the dashboard reads that
# value alone, showed chat as ready and stopped offering Enable chat. The install
# runs in a subshell with JSON_MODE=0 so its error is one stderr line and the
# envelope below stays the call's only one. The subshell is NOT run as a
# condition (`( … ) || rc=$?`): that exempts every command inside it from
# set -e, so an installer step that fails without calling `fail` would carry on
# and report success. errexit is set inside and the caller's restored after.
_config_install_channel() { # <prev_channels> <type> <plugin> <name> [<token> <home> <allowed>]
  local prev="$1" type="$2" plugin="$3" name="$4" rc=0 had_errexit=0
  shift
  [[ $- == *e* ]] && had_errexit=1
  set +e
  ( set -e; JSON_MODE=0; install_channel_for_agent "$@" ) >&2
  rc=$?
  (( had_errexit )) && set -e
  (( rc == 0 )) && return 0
  _config_rollback_channels "$name" "$type" "$prev"
  fail "$rc" \
    "$plugin channel install failed for agent '$name' (rc=$rc; the install output above names the cause). No restart fired and channels was rolled back to '$prev', so the seat is not recorded as having $plugin. NOTE: only channels is rolled back — any model=/effort=/workdir=/autonomy= in the same call stayed applied. Re-running the same command retries the install."
}

# Attach the invoker's terminal to the agent's tmux session. The systemd unit
# runs tmux as user `agent-<name>`, so we sudo into that user to reach the
# right server socket. exec hands the TTY off for the whole attach — --json is
# a no-op here.
cmd_tui() {
  local name="${1:-}"
  [[ -n "$name" ]] || fail "$E_USAGE" "usage: 5dive agent <name> tui"
  ensure_state
  local reg
  reg=$(registry_read)
  jq -e --arg n "$name" '.agents[$n] != null' <<<"$reg" >/dev/null \
    || fail "$E_NOT_FOUND" "no agent named '$name'"
  local type channels
  type=$(jq -r --arg n "$name" '.agents[$n].type // ""' <<<"$reg")
  channels=$(jq -r --arg n "$name" '.agents[$n].channels // "none"' <<<"$reg")
  # A channel-enabled Codex seat's tmux process is the dispatcher, not a TUI.
  # Use the audited takeover path from #794: stop the dispatcher, run Codex in
  # the same home/workdir, then unconditionally restore the service. The inbox
  # is file-backed, so messages arriving during the terminal session survive.
  if [[ "$type" == "codex" ]]; then
    case ",${channels}," in
      *,telegram,*|*,dashboard,*)
        local workdir service
        workdir=$(jq -r --arg n "$name" --arg d "$DEFAULT_WORKDIR" '.agents[$n].workdir // $d' <<<"$reg")
        service="5dive-agent@${name}.service"
        local stopped=0 restored=0 restore_rc=0
        restore_dispatcher() {
          (( stopped == 1 && restored == 0 )) || return 0
          restored=1
          systemctl start "$service" || restore_rc=$?
          logger -t 5dive-agent-tui "agent=$name action=takeover-restored service=$service rc=$restore_rc" 2>/dev/null || true
        }
        push_exit_handler restore_dispatcher
        trap 'exit 130' INT
        trap 'exit 143' TERM HUP
        logger -t 5dive-agent-tui "agent=$name action=takeover-start channels=$channels" 2>/dev/null || true
        systemctl stop "$service" \
          || fail "$E_GENERIC" "could not stop $service for interactive takeover"
        stopped=1
        cd "$workdir" || fail "$E_NOT_FOUND" "agent workdir is not reachable: $workdir"
        local tui_rc=0
        sudo -u "agent-${name}" env CODEX_HOME="/home/agent-${name}/.codex" \
          /home/claude/.local/bin/codex || tui_rc=$?
        restore_dispatcher
        trap - INT TERM HUP
        (( restore_rc == 0 )) \
          || fail "$E_GENERIC" "Codex TUI exited, but $service could not be restored"
        exit "$tui_rc"
        ;;
    esac
  fi
  # DIVE-5820: with no session tmux prints a bare "no sessions", which reads as a
  # broken socket. The socket is the agent user's default one (no PrivateTmp),
  # so a miss means the session really is not there yet: a claude seat with no
  # AI login waits up to 45s before it opens one, and a stopped seat has none.
  if ! sudo -u "agent-${name}" tmux has-session -t "agent-${name}" >/dev/null 2>&1; then
    local state health why
    state=$(systemctl is-active "5dive-agent@${name}.service" 2>/dev/null || true)
    health=$(_agent_startup_credential_health "$name" 2>/dev/null || true)
    case "$state" in
      active|activating|reloading)
        why="it is still starting (a claude agent waits up to 45s for its AI login before it opens one). Try again in a minute" ;;
      *)
        why="the agent is not running (service: ${state:-unknown}). Start it: sudo 5dive agent start ${name}" ;;
    esac
    [[ "$health" == degraded\|* ]] \
      && why+=". Its last start found no AI login: bind it to an account that has one (sudo 5dive agent set-account ${name} <account>)"
    fail "$E_NOT_FOUND" "agent '${name}' has no terminal session yet: ${why}"
  fi
  exec sudo -u "agent-${name}" tmux attach -t "agent-${name}"
}

cmd_types() {
  local arr="[]"
  for type in "${!TYPE_BIN[@]}"; do
    local bin="${TYPE_BIN[$type]}"
    local installed=false
    [[ -x "$bin" ]] && installed=true
    local channels=false discord=false
    [[ "${TYPE_CHANNELS[$type]:-0}" == "1" ]] && channels=true
    type_has_discord "$type" && discord=true
    arr=$(jq -c \
      --arg n "$type" --arg b "$bin" \
      --argjson i "$installed" --argjson c "$channels" --argjson d "$discord" \
      '. + [{name:$n, bin:$b, installed:$i, channels:$c, discord:$d}]' <<<"$arr")
  done
  if (( JSON_MODE )); then
    jq -c '{ok:true, data: .}' <<<"$arr"
  else
    jq -r '.[] | "\(.name) bin=\(.bin) installed=\(if .installed then "ok" else "missing" end) channels=\(if .channels then "yes" else "no" end) discord=\(if .discord then "yes" else "no" end)"' <<<"$arr" | sort
  fi
}
