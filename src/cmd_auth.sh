
# -------- auth status (per type, default profile) --------

# auth_creds_present <type> [profile] — non-empty stdout if the credential
# file for this type has a usable token/key. Handles both env-file format
# (anthropic.env with CLAUDE_CODE_OAUTH_TOKEN or ANTHROPIC_API_KEY) and the
# JSON sentinels codex/opencode write on login. With <profile> set, checks the
# PROFILE's credential dir instead of the default home (DIVE-296: the wizard
# creates profile-scoped agents, so a default-home check wrongly reported
# "needs_login" and re-ran the whole OAuth flow even when the profile already
# had a credential).
auth_creds_present() {
  local type="$1" profile="${2:-}" sentinel="${TYPE_AUTH[$1]:-}"
  [[ -n "$sentinel" ]] || return 1
  # A sentinel is either "<path>:<jsonkey>" (claude — value lives under a key in
  # a file) or a bare "<path>" (every OAuth type — usable == the credential file
  # is present + non-empty). Detect the plain-file case by the ABSENCE of a colon
  # in the ORIGINAL sentinel, NOT by comparing path==key: when a profile is set
  # `path` is swapped to the profile-scoped path while a path-shaped `key` would
  # keep the DEFAULT path, so path==key silently broke for profile-scoped bare
  # sentinels and mis-routed antigravity's bare-blob token into the jq branch —
  # returning needs_login for a perfectly valid profile token (DIVE-1803).
  local path="${sentinel%%:*}" key=""
  [[ "$sentinel" == *:* ]] && key="${sentinel##*:}"
  # Profile-scoped: swap the default credential path for the profile's. The
  # jq key (for OAuth json sentinels) is unchanged.
  # DIVE-3834: openclaw resolves through the layout ladder even with no profile
  # (the default-home seat is on the same upstream release as the scoped ones).
  if [[ -n "$profile" || "$type" == openclaw || "$type" == antigravity ]]; then
    local ppath
    ppath=$(profile_type_auth_path "$profile" "$type") || ppath=""
    [[ -n "$ppath" ]] && path="$ppath"
  fi
  local sentinel_ok=0
  if [[ -z "$key" ]]; then
    # Plain-file sentinel: present + non-empty on the resolved (default OR
    # profile) path is the whole test.
    [[ -s "$path" ]] && sentinel_ok=1
  elif [[ -f "$path" ]]; then
    local val=""
    case "$path" in
      *.env)
        # DIVE-4032: a non-empty env file is not a credential. In particular,
        # ANTHROPIC_BASE_URL by itself made `agent list` report AUTH=ok while
        # Claude printed "Not logged in" on every run. Match the same three
        # credential variables the launcher accepts; configuration-only keys
        # must not turn an unauthenticated seat green.
        if [[ "$type" == "claude" ]]; then
          val=$(grep -Ev '^\s*#' "$path" 2>/dev/null \
            | grep -E '^(CLAUDE_CODE_OAUTH_TOKEN|ANTHROPIC_API_KEY|ANTHROPIC_AUTH_TOKEN)=.+' \
            | head -n1 || true)
        else
          val=$(grep -Ev '^\s*#' "$path" 2>/dev/null | grep -E '^[A-Z_]+=.+' | head -n1 || true)
        fi
        ;;
      *)
        val=$(jq -r --arg k "$key" '.env[$k] // empty' "$path" 2>/dev/null || true)
        ;;
    esac
    [[ -n "$val" ]] && sentinel_ok=1
  fi
  (( sentinel_ok )) && return 0

  # Fallback: types whose TYPE_AUTH sentinel is the OAuth state file
  # (codex) won't see an api-key written by `agent auth set`, which
  # lands in /etc/5dive/connectors/<TYPE_API_FILE>. Recognise that file as
  # equally-valid auth — matches the policy that API-key is the preferred
  # path for 3P-harness-blocked vendors (project_google_third_party_harness_policy,
  # project_anthropic_third_party_harness_policy).
  # Profile-scoped api keys live in the profile's combined.env, not the shared
  # connectors dir; check there when a profile is set.
  local api_path
  if [[ -n "$profile" ]]; then
    api_path="${AUTH_PROFILES_DIR}/${profile}/combined.env"
  else
    local api_file="${TYPE_API_FILE[$type]:-}"
    [[ -n "$api_file" ]] || return 1
    api_path="${CONNECTORS_DIR}/${api_file}"
  fi
  [[ -f "$api_path" ]] || return 1
  local api_val
  if [[ "$type" == "claude" ]]; then
    api_val=$(grep -Ev '^\s*#' "$api_path" 2>/dev/null \
      | grep -E '^(CLAUDE_CODE_OAUTH_TOKEN|ANTHROPIC_API_KEY|ANTHROPIC_AUTH_TOKEN)=.+' \
      | head -n1 || true)
  else
    api_val=$(grep -Ev '^\s*#' "$api_path" 2>/dev/null | grep -E '^[A-Z_]+=.+' | head -n1 || true)
  fi
  [[ -n "$api_val" ]]
}

# auth_probe_output <type> [profile] [timeout-secs] [cmd-override] — run the
# probe and echo WHAT IT PRINTED (stdout+stderr merged), rc 0. Returns 2, with
# no output, when the type has no probe configured.
#
# DIVE-4591 split this out of `auth_probe_one`, which threw the text away and
# kept only a stale-or-not verdict. The early-quota probe asks a DIFFERENT
# question of the same invocation — did the provider serve this turn, or refuse
# it with a usage wall — and the one thing that must not be duplicated is the
# ENV PRECEDENCE below: shared connector env first, the profile's combined.env
# LAST so it overrides (the precedence systemd uses). Two copies of that is two
# things that can drift into probing the wrong account, which for this caller
# would mean un-parking a fleet on another account's headroom.
#
# DIVE-9650: [run-as] (default `claude`) runs it as another user. A Codex probe
# runs as the SEAT, so a token refresh lands in the seat's own login copy, which
# the login sync then hands to every other seat on the account; a refresh in a
# throwaway copy would spend the single-use refresh token for all of them.
auth_probe_output() {
  local type="$1" profile="${2:-}" secs="${3:-5}" probe="${4:-${TYPE_PROBE[$1]:-}}" run_as="${5:-claude}"
  [[ -n "$probe" ]] || return 2
  [[ "$run_as" =~ ^[a-z_][a-z0-9_-]*$ ]] || return 2
  [[ "$secs" =~ ^[0-9]+$ ]] && (( secs > 0 )) || secs=5
  # DIVE-11378: claude's login umask is 0002, so what a probe writes would be group-writable.
  local env_src='umask 022; ' f
  for f in /etc/5dive/connectors/anthropic.env /etc/5dive/connectors/openai.env; do
    env_src+="[ -r $f ] && set -a && . $f && set +a; "
  done
  if [[ -n "$profile" ]]; then
    local pf="${AUTH_PROFILES_DIR}/${profile}/combined.env"
    env_src+="[ -r $pf ] && set -a && . $pf && set +a; "
  fi
  # DIVE-7579 (D7): the local-only quiet env, last, so no file above unsets it.
  local qv
  if declare -F local_only_claude_env >/dev/null 2>&1; then
    while IFS= read -r qv; do [[ -n "$qv" ]] && env_src+="export $(printf '%q' "$qv"); "; done < <(local_only_claude_env)
  fi
  # </dev/null (DIVE-5098): with a stdin attached, `claude --print` spent ~3 of
  # the 5s waiting on it, and a probe that times out prints nothing — which the
  # matcher below reads as ok.
  # DIVE-11951: -H, never -i. `sudo -i` hands the command to a second login shell
  # and leaves `$` unescaped, so that outer shell emptied every `$f` a probe set
  # for itself: each Codex probe wrote its reply to "" and read as no answer.
  # The inner `bash -lc` is already a login shell; `cd` keeps -i's start in home.
  sudo -u "$run_as" -H timeout "${secs}s" bash -lc "cd 2>/dev/null; ${env_src}${probe}" </dev/null 2>&1 || true
  return 0
}

# auth_probe_one <type> [profile] — run a short CLI invocation to verify the
# stored creds still work against the provider API. Returns 0 (ok) / 1 (stale)
# / 2 (no probe configured, caller should fall back to file-presence).
#
# The probe runs as user `claude` with a 5s cap. We source the same env files
# systemd loads for 5dive-agent@.service so the CLI sees CLAUDE_CODE_OAUTH_TOKEN
# / ANTHROPIC_API_KEY / OPENAI_API_KEY — otherwise `claude --print ping` exits
# non-zero with "Not logged in" even when the stored token is perfectly valid.
# When <profile> is set, the profile's combined.env is loaded LAST so it
# overrides the shared defaults (same precedence systemd uses).
#
# claude's `--print` exit code flips when stdout isn't a TTY, so we can't rely
# on `$?` alone — instead we capture stdout+stderr and grep for known "not
# authed" patterns. A rate-limit response is a valid-but-throttled token and
# counts as ok (we want to distinguish stale creds, not provider health).
auth_probe_one() {
  local type="$1" profile="${2:-}" probe="${TYPE_PROBE[$1]:-}"
  [[ -n "$probe" ]] || return 2
  local out
  out=$(auth_probe_output "$type" "$profile" 5) || return 2
  # Known "stale creds" signals from claude's --print output. We match on
  # substrings rather than exit codes because --print flips its exit code
  # based on whether stdout is a TTY. Rate-limit / usage-limit responses
  # are NOT in here — those mean the token works, the account is throttled.
  # DIVE-5098: a 403 org refusal ("Your organization has disabled Claude
  # subscription access for Claude Code", permission_error,
  # oauth_org_not_allowed) is a credential the provider refuses on every turn —
  # stale, not ok. 13 seats on 4 logins read `claude: ok` through it on 09-28.
  if grep -qiE 'not logged in|please run /login|invalid api key|invalid bearer token|failed to authenticate|authentication.{0,10}failed|unauthorized|\b401\b|disabled claude subscription access|not allowed for (this|your) organi[sz]ation|oauth_org_not_allowed|oauth_not_allowed_for_organi[sz]ation|permission_error|\b403\b' <<<"$out"; then
    return 1
  fi
  return 0
}

# auth_status_one <type> [--no-probe]
# States:
#   unknown       — unrecognized type
#   not_installed — CLI binary missing on disk
#   needs_login   — no credential file / empty credential file
#   stale         — creds exist but the live probe rejected them
#   ok            — creds exist AND (probe passed OR no probe configured)
#
# Pass --no-probe for callers that only want a cheap file check (e.g. the
# bulk cmd_auth_status loop, which runs before the dashboard renders and
# shouldn't block for N*5s). Set FIVEDIVE_AUTH_PROBE=1 to force a probe.
# auth_status_one <type> [--no-probe] [profile]
auth_status_one() {
  local type="$1" probe_flag="${2:-}" profile="${3:-}"
  is_known_type "$type" || { echo "unknown"; return; }
  [[ -x "${TYPE_BIN[$type]}" ]] || { echo "not_installed"; return; }
  # No sentinel configured = type doesn't require external auth (opencode ships
  # with free models). Report "ok" so the connect flow skips straight to create.
  [[ -n "${TYPE_AUTH[$type]:-}" ]] || { echo "ok"; return; }
  if ! auth_creds_present "$type" "$profile"; then
    echo "needs_login"; return
  fi
  if [[ "$probe_flag" == "--no-probe" ]]; then
    echo "ok"; return
  fi
  auth_probe_one "$type" "$profile"
  case "$?" in
    0) echo "ok" ;;
    1) echo "stale" ;;
    *) echo "ok" ;;
  esac
}

# -------- shadow-credential heal (DIVE-329) --------
#
# Bug: an agent user's ~/.claude/.credentials.json (written by an interactive
# `claude` login) takes PRECEDENCE over the CLAUDE_CODE_OAUTH_TOKEN that
# 5dive-agent@.service injects via EnvironmentFile. When that creds file's
# OAuth token expires AND its refresh token can't renew (revoked, or the
# subscription behind it was torn down), Claude Code keeps trying the dead
# creds file and 401s — even though the env-token is perfectly valid. This is
# the teal-fox failure class. The fix: for agents that DO carry an env-token,
# rename a stale/expired shadow creds file to .stale-<ts> so CC falls back to
# the env-token. Reversible (rename, not delete).
#
# Safety: we only ever touch an agent that has a VERIFIED non-empty env-token
# to fall back to, so the rename can never strand an agent on no auth. Scope is
# claude-type agents only — they're the only type that both reads
# ~/.claude/.credentials.json and authenticates via CLAUDE_CODE_OAUTH_TOKEN.
# The host `claude` Linux user is deliberately NOT in scope: it carries no
# env-token and authenticates via its own (auto-refreshing) interactive login,
# so its credentials file is load-bearing, not shadow cruft.
#
# Only a STALE file is renamed (expired / missing-expiry / unparseable). A
# still-valid creds file is left in place — it'll be healed once it expires,
# and renaming a live one would be a needless surprise. (A valid env-token
# makes renaming any shadow file safe, so widening the trigger later is a
# one-line change if we want to close the expiry window entirely.)
#
# Emits one line per affected agent on stdout (machine-readable for doctor):
#   stale  <name> <path>            (repair=0: would heal)
#   healed <name> <path> <bak>      (repair=1: renamed)
#   error  <name> <path> mv-failed  (repair=1: rename failed)
# Always returns 0; callers branch on the emitted lines.
heal_claude_shadow_creds() {
  local repair="${1:-0}"
  [[ -f "$REGISTRY" ]] || return 0
  local reg now_ms
  reg=$(registry_read 2>/dev/null) || return 0
  now_ms=$(( $(date +%s) * 1000 ))
  local name
  for name in $(jq -r '.agents | keys[]' <<<"$reg" 2>/dev/null); do
    local type profile user home creds
    type=$(jq -r --arg n "$name" '.agents[$n].type // empty' <<<"$reg")
    [[ "$type" == "claude" ]] || continue
    user="agent-${name}"
    home="/home/${user}"
    id -u "$user" &>/dev/null || continue
    creds="${home}/.claude/.credentials.json"
    [[ -f "$creds" ]] || continue

    # Verify this agent actually has an env-token to fall back to before we
    # touch its creds file. Token lives in the profile's combined.env (when an
    # authProfile is set) else the shared connectors/anthropic.env; also accept
    # one written straight into the per-agent / per-agent-auth env file.
    profile=$(jq -r --arg n "$name" '.agents[$n].authProfile // empty' <<<"$reg")
    local -a envfiles=()
    if [[ -n "$profile" ]]; then
      envfiles+=("${AUTH_PROFILES_DIR}/${profile}/combined.env")
    else
      envfiles+=("${CONNECTORS_DIR}/anthropic.env")
    fi
    envfiles+=("${ENV_DIR}/${name}.env" "${ENV_DIR}/${name}-auth.env")
    local has_token=0 f
    for f in "${envfiles[@]}"; do
      [[ -r "$f" ]] || continue
      if grep -qE '^(CLAUDE_CODE_OAUTH_TOKEN|ANTHROPIC_API_KEY)=.+' "$f" 2>/dev/null; then
        has_token=1; break
      fi
    done
    (( has_token )) || continue   # no fallback → leave the creds file alone
    # DIVE-6345: a Claude in Chrome agent (chrome=on) RUNS on this file — the
    # launcher unsets its env token — and its access token refreshes itself, so
    # an expiresAt in the past is a stopped agent, not a dead login. Never rename.
    grep -qx 'AGENT_CHROME=1' "${ENV_DIR}/${name}.env" 2>/dev/null && continue

    # Stale? expiresAt is epoch milliseconds. Treat expired / missing field /
    # unparseable as stale.
    local exp stale=0
    exp=$(jq -r '(.claudeAiOauth.expiresAt // .expiresAt // empty)' "$creds" 2>/dev/null || true)
    if [[ -z "$exp" || ! "$exp" =~ ^[0-9]+$ ]]; then
      stale=1
    elif (( exp < now_ms )); then
      stale=1
    fi
    (( stale )) || continue

    if (( repair )); then
      local bak="${creds}.stale-$(date +%Y%m%d%H%M%S)"
      if mv "$creds" "$bak" 2>/dev/null; then
        echo "healed ${name} ${creds} ${bak}"
      else
        echo "error ${name} ${creds} mv-failed"
      fi
    else
      echo "stale ${name} ${creds}"
    fi
  done
  return 0
}

# -------- post-reauth agent restart (DIVE-383) --------
#
# The OAuth token a re-auth writes into combined.env (profile) /
# connectors/anthropic.env (default), and the per-type credential files the
# device-flow CLIs write under the profile dir, are only read by
# 5dive-agent@.service at BOOT — combined.env via EnvironmentFile, the
# credential files via 5dive-agent-start.sh's seed step. A RUNNING agent keeps
# its stale (usually expired) token until it restarts, so re-login "doesn't
# help" and the 401 persists — it looks like re-auth handed back the same dead
# cred. This is the recurring boot-cred trap (DIVE-383), the same lesson as
# DIVE-380's restart-after-auth. So after any successful token write we:
#   1. heal a stale shadow ~/.claude/.credentials.json that would otherwise
#      take precedence over the fresh env token (DIVE-329), then
#   2. restart every agent bound to the affected profile so the fresh
#      credential is actually picked up.
#
# <profile> empty => agents on the DEFAULT profile (registry .authProfile
# unset/empty), which read the shared connectors/anthropic.env. When no agent
# is bound yet (e.g. re-auth during `agent create`), this is a quiet no-op.
#
# Requires root (systemctl). Callers in the auth-finalize paths already run as
# root (require_root / the API invokes the CLI as root). Always returns 0 so a
# restart hiccup never fails an otherwise-successful login.
# DIVE-1188: make a profile's file-based seed credentials (codex/grok auth.json)
# group-readable so `5dive-agent-start` can seed them into an agent home WITHOUT
# sudo. Standard-isolation agents get NO passwordless-sudo rule, so the old
# `sudo -n cat` seed silently bailed and the agent booted unauthenticated. The
# codex/grok CLIs write these 0600 owned by claude; agents all run in the claude
# group over a group-traversable profile path (dirs are 2750 g=claude), so a
# 0640 g=claude file is directly readable. Mirrors the 0640 root:claude posture
# already used for opencode connector env files. Root-only (chmod on a
# claude-owned file); no-op when the file is absent. Does NOT widen sudo.
#
# DIVE-1900: this covered codex+grok ONLY, so a SUCCESSFUL antigravity (or
# openclaw/hermes) login wrote a perfectly good token into the profile that no
# standard-isolation agent could ever read — the seed no-op'd and the agent
# fell back to its own token exchange, failing with `invalid_grant "Malformed
# auth code"`. That reads as an EXPIRED credential, so the profile (valid),
# `agent list` (ACTIVE) and the seat row (enabled) all reported healthy while
# the agent had no token at all. Two failure modes had to be fixed together:
#   1. the FILE (now every file-seeded type, not just codex/grok), and
#   2. the DIRS above it. The HOME-redirect types (grok/openclaw/antigravity)
#      let the vendor CLI create its own dot-dirs under the profile, and those
#      land 0700 owner=claude. A group-readable file under an untraversable dir
#      is still unreadable, so fixing only the mode was never enough.
# Dir walk is bounded to inside the profile root, so it can never widen
# anything outside /var/lib/5dive/auth-profiles/<profile>.
#
# DEPENDENCY, called out because nothing here enforces it (main, PR #151):
# the walk stops BELOW the profile root — it never chmods
# ${AUTH_PROFILES_DIR}/<profile> or ${AUTH_PROFILES_DIR} themselves. Group
# traverse on those two comes from their creation modes: the store is 2750
# root:claude and each profile root is created 2750 by profile_type_dir, and
# every agent is in group claude. If either is ever created or tightened to
# 0700, every seed below it goes unreadable again and this function will not
# notice. Deliberate: widening a directory this function did not create is a
# bigger decision than fixing a credential's mode, and the two roots are ours
# to keep correct at creation time. tests/profile_seed_perms_unit.sh asserts
# both the bound (roots are never widened) and the dependency (a group-
# traversable root is what makes the normalized file reachable).
#
# DIVE-5701: group claude is every seat on the box, so 0640 group claude let a
# seat on no account (or another one) read this account's login. The file is
# still made 0640, then moved to group claude-keys, with a per-seat read for
# the seats that seed from it (profile_creds_secure, src/lib/validation.sh).
normalize_profile_seed_perms() {
  local profile="${1:-}"
  # DIVE-7335: no account means the default logins (codex/grok write theirs
  # 0600), so a sign-in on the dashboard or a restart_profile_agents "" heals
  # them too, not just an account's.
  # DIVE-7724: before any seat boots on this account, the newest copy of its
  # ChatGPT login wins back into it (a seat's refresh spent the one it held).
  ! declare -F codex_login_sync >/dev/null || codex_login_sync "${profile:-codex}" >/dev/null 2>&1 || true
  if [[ -z "$profile" ]]; then
    ! declare -F default_creds_secure >/dev/null || default_creds_secure
    return 0
  fi
  local root="${AUTH_PROFILES_DIR}/${profile}"
  local type path dir
  for type in codex grok hermes openclaw antigravity; do
    path=$(profile_type_auth_path "$profile" "$type" 2>/dev/null) || continue
    [[ -n "$path" && -f "$path" ]] || continue
    chmod 0640 "$path" 2>/dev/null || true
    dir=$(dirname "$path")
    while [[ "$dir" == "$root"/* ]]; do
      chmod g+rx "$dir" 2>/dev/null || true
      dir=$(dirname "$dir")
    done
  done
  # DIVE-5701: 0640 at group claude was every seat on the box. The login's
  # readers are the seats that seed from it (profile_creds_secure, validation.sh).
  ! declare -F profile_creds_secure >/dev/null || profile_creds_secure "$profile"
  return 0
}

# DIVE-7848: every sign-in that lands goes through here, so a seat waiting for
# the box's first AI (an import on a box with none) is moved onto it here too.
restart_profile_agents() {
  _restart_profile_agents_bound "$@"
  adopt_ai_waiting_agents "${1:-}"
  return 0
}

# DIVE-7848: the login a seat waiting for its first AI moves to. Prints an
# account name, or "default" for the box's shared login (`5dive init`'s).
# rc 1: none yet. In order: <prefer> (the login that just landed), the shared
# login, the login of this type added last (account default), the one account
# of this type. An account is taken only for Claude, Codex and Grok, the types
# whose account sign-in is read per harness (_create_has_login); any other
# type's seat waits for the shared login, which is read per type.
_ai_login_for() { # <type> [prefer]
  local type="$1" prefer="${2:-}" acct=""
  lazy_need _create_has_login _create_sole_account account_default_v
  local per_harness=0
  [[ "$type" == claude || "$type" == codex || "$type" == grok ]] && per_harness=1
  if (( per_harness )) && [[ -n "$prefer" && "$prefer" != default ]] \
     && [[ -f "${AUTH_PROFILES_DIR}/${prefer}/combined.env" ]] && _create_has_login "$type" "$prefer"; then
    printf '%s\n' "$prefer"; return 0
  fi
  if _create_has_login "$type"; then printf 'default\n'; return 0; fi
  (( per_harness )) || return 1
  if declare -F account_default_v >/dev/null && account_default_v "$type" 2>/dev/null \
     && [[ "$ACCOUNT_DEFAULT_TYPE" == "$type" && -n "$ACCOUNT_DEFAULT_ACCOUNT" ]] \
     && _create_has_login "$type" "$ACCOUNT_DEFAULT_ACCOUNT"; then
    printf '%s\n' "$ACCOUNT_DEFAULT_ACCOUNT"; return 0
  fi
  acct=$(_create_sole_account "$type" 2>/dev/null) && [[ -n "$acct" ]] && { printf '%s\n' "$acct"; return 0; }
  return 1
}

# DIVE-7848: the account a sign-in verb names: --auth-profile=<n> (`agent auth
# set <type>`), or with --positional its first word (`account set <name>`).
# Empty: the shared login.
_ai_arg_account() { # [--positional] <verb args...>
  local a first="" positional=0
  [[ "${1:-}" == --positional ]] && { positional=1; shift; }
  for a in "$@"; do
    case "$a" in
      --auth-profile=*) printf '%s' "${a#--auth-profile=}"; return 0 ;;
      -*) ;;
      *) [[ -n "$first" ]] || first="$a" ;;
    esac
  done
  (( positional )) && printf '%s' "$first"
  return 0
}

_ai_wait_clear_locked() { # <agent>
  local reg
  reg=$(registry_read) || return 1
  jq --arg n "$1" 'if .agents[$n] then .agents[$n] |= del(.awaitsAi) else . end' <<<"$reg" | registry_write
}

# DIVE-7848: move every seat marked awaitsAi onto the first login that signs
# its type in, through `agent set-account`'s own plumbing (registry, env file,
# auth link, deferred restart), and clear the mark. A seat that got its own
# login meanwhile (the per-agent line the import printed) just loses the mark.
# Best-effort: it never fails the sign-in that called it.
adopt_ai_waiting_agents() { # [login that just landed]
  local prefer="${1:-}" reg rows name type own to where
  [[ -f "${REGISTRY:-}" ]] || return 0
  reg=$(registry_read 2>/dev/null) || return 0
  rows=$(jq -r '.agents // {} | to_entries[] | select(.value.awaitsAi == true)
                | [.key, (.value.type // "claude"), (.value.authProfile // "")] | @tsv' <<<"$reg" 2>/dev/null) || return 0
  [[ -n "$rows" ]] || return 0
  lazy_need _create_has_login cmd_config
  while IFS=$'\t' read -r name type own; do
    [[ -n "$name" ]] || continue
    if [[ -n "$own" ]] && _create_has_login "$type" "$own"; then
      with_registry_lock _ai_wait_clear_locked "$name" || true
      continue
    fi
    to=$(_ai_login_for "$type" "$prefer") || continue
    if [[ "$to" == default ]]; then where="this server's AI login"; else where="account '$to'"; fi
    step "'$name' was waiting for an AI: moving it to $where and starting it"
    if ( with_registry_lock cmd_config "$name" set "auth-profile=$to" ) >/dev/null; then
      with_registry_lock _ai_wait_clear_locked "$name" || true
    else
      warn "could not move '$name' onto $where — run: sudo 5dive agent set-account $name $to"
    fi
  done <<<"$rows"
  return 0
}

_restart_profile_agents_bound() {
  local profile="${1:-}"
  # DIVE-11951: a seat whose start file still names another account would miss
  # this sign-in: both the login sync and its own start read that file.
  ! declare -F agent_profile_env_repair >/dev/null || agent_profile_env_repair >/dev/null 2>&1 || true
  # DIVE-1188: normalize seed-cred perms before the agents boot so the very
  # next start reads the fresh token without sudo.
  normalize_profile_seed_perms "$profile"
  [[ -f "$REGISTRY" ]] || return 0
  local reg
  reg=$(registry_read 2>/dev/null) || return 0

  # Heal stale shadow creds first so the just-written env token is honored the
  # instant the agent comes back up. Gated + reversible (rename, not delete).
  local heal line
  heal=$(heal_claude_shadow_creds 1 2>/dev/null || true)
  if [[ -n "$heal" ]]; then
    while IFS= read -r line; do
      case "$line" in
        healed*) step "Healed stale shadow creds: ${line#healed }" ;;
        error*)  warn "shadow-creds heal failed: ${line#error }" ;;
      esac
    done <<<"$heal"
  fi

  local sel
  if [[ -n "$profile" ]]; then
    sel='[.agents | to_entries[] | select(.value.authProfile == $p) | .key]'
  else
    sel='[.agents | to_entries[] | select((.value.authProfile // "") == "") | .key]'
  fi
  local agents n
  agents=$(jq -c --arg p "$profile" "$sel" <<<"$reg")

  # DIVE-620 self-heal: an imported agent broken before FIX A has NO authProfile
  # binding and NO agents.d/<name>-auth.env symlink, so the select above (keyed on
  # authProfile == $profile) misses it and a re-auth never restarts it. When the
  # re-auth profile equals an agent's own NAME and that agent's registry
  # authProfile is unset/empty, it's almost certainly such an orphaned import:
  # create its missing symlink to the now-populated combined.env and fold it into
  # the restart set. Scoped to name == profile so agents on other profiles are
  # untouched.
  if [[ -n "$profile" ]]; then
    local orphan
    orphan=$(jq -r --arg p "$profile" \
      'if (.agents | has($p)) and ((.agents[$p].authProfile // "") == "") then "yes" else "no" end' \
      <<<"$reg" 2>/dev/null)
    if [[ "$orphan" == "yes" ]] && id "agent-${profile}" >/dev/null 2>&1; then
      step "Self-healing imported agent '$profile' (no auth-profile binding) — linking + restarting"
      link_agent_profile "$profile" "$profile"
      agents=$(jq -c --arg p "$profile" '. + [$p] | unique' <<<"$agents")
    fi
  fi

  n=$(jq -r 'length' <<<"$agents" 2>/dev/null || echo 0)
  if (( n == 0 )); then
    step "No running agent bound${profile:+ to account '$profile'} — skipping restart"
    return 0
  fi

  step "Restarting $n agent(s) to load the fresh token"
  local agent
  while IFS= read -r agent; do
    [[ -n "$agent" ]] || continue
    systemctl restart "5dive-agent@${agent}.service" >&2 2>&1 \
      || warn "restart of agent '$agent' failed — check journalctl -u 5dive-agent@${agent}"
  done < <(jq -r '.[]' <<<"$agents")
  return 0
}

cmd_auth_status() {
  # Default: skip the live probe so the bulk status call stays fast (<100ms).
  # --probe runs a real `<cli> --print ping` for each installed type and
  # surfaces "stale" when the stored creds no longer work. FIVEDIVE_AUTH_PROBE
  # lets the API layer opt in once without parsing cli args.
  local probe_flag="--no-probe"
  local t=""
  local profile=""
  local agent=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --probe)         probe_flag="" ;;
      --no-probe)      probe_flag="--no-probe" ;;
      --type=*)        t="${1#--type=}" ;;
      --auth-profile=*) profile="${1#--auth-profile=}" ;;
      --agent=*)       agent="${1#--agent=}" ;;
      -*)              fail "$E_USAGE" "unknown flag: $1" ;;
      *)               [[ -z "$t" ]] && t="$1" || fail "$E_USAGE" "extra arg: $1" ;;
    esac
    shift
  done

  # DIVE-3104: --agent resolves the credential scope from the REGISTRY instead
  # of asking the operator to know it. A bare --type query resolves the type's
  # DEFAULT sentinel path (auth_creds_present with no profile), so it can only
  # ever answer "is this type authed for the default profile" — it cannot see a
  # per-AGENT credential gap by construction, and it returned `ok` for hermes /
  # openclaw seats whose own profile-scoped credential was empty and which
  # could not think (DIVE-3100). The per-agent path was reachable before this
  # only via --auth-profile=<p>, which requires already knowing the profile
  # name, i.e. exactly the fact an operator asking "is agent X authed" lacks.
  if [[ -n "$agent" ]]; then
    [[ -z "$profile" ]] || fail "$E_USAGE" "--agent and --auth-profile are mutually exclusive"
    # registry_read() collapses absent / unreadable / truncated / genuinely-empty
    # onto {"agents":{}} (see its doc comment in src/lib/registry.sh), so a
    # caller that cannot read the registry would be told the agent DOES NOT
    # EXIST — a wrong answer dressed as a definite one. _checked distinguishes
    # them, which is the whole point of asking about a specific agent.
    local _reg _atype _rrc=0
    _reg=$(registry_read_checked 2>/dev/null) || _rrc=$?
    case "$_rrc" in
      0) : ;;
      3) fail "$E_NOT_FOUND" "no agent registry on this host — cannot resolve agent '$agent'" ;;
      4) fail "$E_NOT_FOUND" "agent registry unreadable as $(id -un) — re-run as root" ;;
      5) fail "$E_NOT_FOUND" "agent registry is not parseable as JSON — cannot resolve agent '$agent'" ;;
      *) fail "$E_NOT_FOUND" "agent registry read failed (rc=$_rrc) — cannot resolve agent '$agent'" ;;
    esac
    jq -e --arg n "$agent" '.agents | has($n)' <<<"$_reg" >/dev/null 2>&1 \
      || fail "$E_NOT_FOUND" "unknown agent: $agent"
    _atype=$(jq -r --arg n "$agent" '.agents[$n].type // empty' <<<"$_reg")
    profile=$(jq -r --arg n "$agent" '.agents[$n].authProfile // empty' <<<"$_reg")
    if [[ -n "$t" && -n "$_atype" && "$t" != "$_atype" ]]; then
      fail "$E_USAGE" "agent '$agent' is type '$_atype', not '$t' — drop --type"
    fi
    [[ -n "$_atype" ]] && t="$_atype"
    [[ -n "$t" ]] || fail "$E_NOT_FOUND" "agent '$agent' has no type recorded in the registry"
  fi

  # DIVE-296: --auth-profile scopes the check to one profile, so it only makes
  # sense for a single type. Guard rather than silently checking the default.
  [[ -n "$profile" && -z "$t" ]] \
    && fail "$E_USAGE" "--auth-profile requires --type=<type>"
  [[ -z "$probe_flag" && "${FIVEDIVE_AUTH_PROBE:-}" == "0" ]] && probe_flag="--no-probe"
  [[ "$probe_flag" == "--no-probe" && "${FIVEDIVE_AUTH_PROBE:-}" == "1" ]] && probe_flag=""

  local types=()
  if [[ -n "$t" ]]; then
    is_known_type "$t" || fail "$E_NOT_FOUND" "unknown type: $t"
    types=("$t")
  else
    types=("${!TYPE_BIN[@]}")
  fi

  local out="{"
  local first=1
  for type in "${types[@]}"; do
    local s
    s=$(auth_status_one "$type" "$probe_flag" "$profile")
    if (( first )); then first=0; else out+=","; fi
    out+="\"$type\":\"$s\""
  done
  out+="}"

  # DIVE-11951: Codex has no headless probe (TYPE_PROBE), so `--probe` answered
  # `ok` off the account's file. For a named agent, take one short turn as that
  # seat on its own login; a refusal is recorded and read just below.
  if [[ -n "$agent" && "$t" == codex && -z "$probe_flag" && "$out" == *'"ok"'* && $EUID -eq 0 ]]; then
    lazy_need _codex_seat_login_probe
    _codex_seat_login_probe "$agent" "$profile" \
      || echo "probe: a test turn as '$agent' did not answer${_CODEX_PROBE_WHY:+ ($_CODEX_PROBE_WHY)}" >&2
  fi

  # DIVE-7101: an agent's answer is the SEAT's, not only its account's. The
  # account can hold a good key that never reached the seat (openclaw 2026.10.x
  # moved it into a db the seed did not carry), and this said `ok` while every
  # message failed. The boot seed's breadcrumb is the seat's own verdict, so a
  # degraded one turns an `ok` into `stale` and says why.
  local seat_reason="" seat_say="" seat_kind="degraded"
  if [[ -n "$agent" ]] && declare -F _agent_startup_credential_health >/dev/null 2>&1; then
    local _hs
    _hs=$(_agent_startup_credential_health "$agent" 2>/dev/null || true)
    if [[ "${_hs%%|*}" == degraded ]]; then
      seat_reason="${_hs#*|}"; seat_say="the agent's own start says: ${seat_reason}"
      out=$(jq -c --arg t "$t" 'if .[$t] == "ok" then .[$t] = "stale" else . end' <<<"$out")
    fi
  fi

  # DIVE-7118: --probe asks the CLI headless, and an account can answer that and
  # refuse the seat's interactive client. The seat's own last turn is the
  # reading of the path it actually uses, so a refusal there turns `ok` into
  # `stale` too.
  if [[ -n "$agent" && -z "$seat_reason" ]] && declare -F seat_turn_trouble >/dev/null 2>&1; then
    local _rf
    if _rf=$(seat_turn_trouble "$agent" "$(seat_started_epoch "$agent")"); then
      seat_reason="${_rf#*$'\t'}"
      if [[ "${_rf%%$'\t'*}" == refused ]]; then
        seat_say="its own last turn was refused by its AI account: ${seat_reason}"
      elif [[ "${_rf%%$'\t'*}" == cannot-send ]]; then
        seat_say="${seat_reason}"
      elif [[ "${_rf%%$'\t'*}" == content-refused ]]; then
        # DIVE-7527: the login answered; the AI safety filter refused the
        # conversation. The credential stays ok, and the fix is a restart.
        seat_kind="content-refused"
        seat_say="its conversation keeps being refused by the AI safety filter (the login works): ${seat_reason}. Restart it to start a new conversation: 5dive agent restart ${agent}"
      else
        seat_say="its own turns keep failing on its AI login: ${seat_reason}"
      fi
      [[ "$seat_kind" == content-refused ]] \
        || out=$(jq -c --arg t "$t" 'if .[$t] == "ok" then .[$t] = "stale" else . end' <<<"$out")
    fi
  fi

  # DIVE-3104: say WHICH credential scope produced the answer, and — for a
  # query that resolved the DEFAULT scope — name the registered agents this
  # result provably does not cover. A green with no scope attached is the whole
  # defect: it reads as "these agents are authed" when it means "the default
  # profile is authed". Per the org rule that a figure without its scope is not
  # a figure, the scope travels with the result rather than in the docs.
  local scope_kind="default" scope_label="default profile"
  if [[ -n "$agent" ]]; then
    scope_kind="agent"
    scope_label="agent ${agent} (profile: ${profile:-default})"
  elif [[ -n "$profile" ]]; then
    scope_kind="profile"
    scope_label="profile ${profile}"
  fi
  # Agents of a queried type that are bound to a NON-default profile: their
  # credential lives on a path this default-scope answer never opened.
  #
  # And it is measured with registry_read_CHECKED, not registry_read: the plain
  # helper returns {"agents":{}} for an unreadable or truncated registry, which
  # renders as "0 agents uncovered" — a clean green — and puts the DIVE-3100
  # false green back inside the one line written to kill it. Zero-uncovered and
  # coverage-unmeasured must not print the same thing, so an unmeasured read
  # yields uncoveredStatus=unknown:<reason> with uncoveredAgents null, never [].
  local uncovered="[]" uncovered_status="measured"
  if [[ "$scope_kind" == "default" ]]; then
    local _reg2 _rrc2=0
    _reg2=$(registry_read_checked 2>/dev/null) || _rrc2=$?
    case "$_rrc2" in
      0) uncovered=$(jq -c --argjson types "$(printf '%s\n' "${types[@]}" | jq -R . | jq -sc .)" \
           '[.agents // {} | to_entries[]
             | select((.value.authProfile // "") != "")
             | select(.value.type as $t | $types | index($t))
             | {name: .key, type: .value.type, authProfile: .value.authProfile}]' \
           <<<"$_reg2" 2>/dev/null) || { uncovered="[]"; uncovered_status="unknown:coverage-query-failed"; }
         ;;
      3) uncovered_status="unknown:no-registry" ;;
      4) uncovered_status="unknown:registry-unreadable" ;;
      5) uncovered_status="unknown:registry-unparsable" ;;
      *) uncovered_status="unknown:registry-read-failed" ;;
    esac
    [[ "$uncovered_status" == "measured" ]] || uncovered="null"
  fi

  if (( JSON_MODE )); then
    echo "$out" | jq -c --arg k "$scope_kind" --arg l "$scope_label" \
      --arg a "$agent" --arg p "$profile" --argjson u "$uncovered" \
      --arg us "$uncovered_status" --arg sr "$seat_reason" --arg sk "$seat_kind" \
      '{ok:true, data: ., scope:{kind:$k, label:$l,
                                 agent:(if $a == "" then null else $a end),
                                 authProfile:(if $p == "" then null else $p end),
                                 uncoveredAgents:$u,
                                 uncoveredStatus:$us}}
       + (if $sr == "" then {} else {seat:{state:$sk, reason:$sr}} end)'
    [[ "$uncovered_status" == "measured" ]] \
      || echo "COVERAGE UNKNOWN (${uncovered_status#unknown:}): this answer's blind spot could not be measured — it is NOT zero agents, it is unmeasured." >&2
  else
    echo "$out" | jq -r 'to_entries[] | "\(.key): \(.value)"' | sort
    echo "scope: ${scope_label}" >&2
    [[ -z "$seat_say" ]] || echo "seat: ${seat_say}" >&2
    if [[ "$uncovered_status" != "measured" ]]; then
      echo "COVERAGE UNKNOWN (${uncovered_status#unknown:}): this answer's blind spot could not be measured — it is NOT zero agents, it is unmeasured." >&2
      echo "  re-run as a caller that can read the agent registry, or check one agent at a time: 5dive agent auth status --agent=<name>" >&2
      return 0
    fi
    local _nu
    _nu=$(jq -r 'length' <<<"$uncovered" 2>/dev/null || echo 0)
    if (( _nu > 0 )); then
      echo "NOT COVERED: ${_nu} agent(s) of this type read a profile-scoped credential this answer never opened —" >&2
      jq -r '.[] | "  \(.name) (\(.type), profile: \(.authProfile)) — 5dive agent auth status --agent=\(.name)"' \
        <<<"$uncovered" >&2
    fi
  fi
}

# ---- detached install jobs (DIVE-4973) ----
#
# The dashboard wizard ran `agent install <type>` as ONE blocking exec, and both
# the api and the box's shelld kill an exec at 300s. A cold hermes install went
# to 272-321s after upstream's 2026-09-24 installer rework, and a killed install
# re-runs and dies the same way (DIVE-3182) — so past 300s the customer's first
# create failed every time. `--detach` starts the same install in its own
# transient unit and returns at once; `--status` is what the wizard polls.
#
# Why a transient unit and not `setsid nohup ... &`: shelld.service runs with
# the default KillMode=control-group, and setsid does not leave the cgroup, so
# any shelld restart (Restart=on-failure, the nightly update) would kill the
# install halfway with no record (DIVE-4886 hit this on the soft-update route).
# systemd-run hands the job to PID 1, out of shelld's reach. RuntimeMaxSec is
# the job's hard bound — a hung upstream installer ends as `failed`, never as a
# wizard that polls forever. The wizard's own deadline sits just above it. The
# bound holds only while the installer stays in the unit's cgroup, which is why
# the job sets FIVE_INSTALL_IN_UNIT and cmd_install then drops sudo's -i.
#
# State lives in two files per type under INSTALL_JOB_DIR: <type>.log (the
# install's output) and <type>.status (JSON, written by the job at start and
# exit). A status still saying "running" with no live unit means the job died
# without reaching its own exit line (reboot, OOM kill), and reads as failed.
INSTALL_JOB_DIR="${INSTALL_JOB_DIR:-$STATE_DIR/install-jobs}"
INSTALL_JOB_MAX_SEC="${INSTALL_JOB_MAX_SEC:-900}"

_install_job_unit() { printf '5dive-install-%s' "$1"; }
_install_job_self() { printf '%s' "${FIVE_INSTALL_SELF:-$(realpath "${BASH_SOURCE[0]}")}"; }

# _install_detach <type> <upgrade 0|1>
_install_detach() {
  local type="$1" upgrade="$2"
  local unit; unit=$(_install_job_unit "$type")
  local log="$INSTALL_JOB_DIR/$type.log" st="$INSTALL_JOB_DIR/$type.status"
  if systemctl is-active --quiet "$unit" 2>/dev/null; then
    # A retry while the first attempt is still running (a reloaded wizard, a
    # second tab) joins that job instead of racing a second installer into the
    # same ~/.hermes.
    ok "$type install already running in $unit (poll: 5dive agent install $type --status)" \
       '{type:$t, detached:true, started:false, state:"running", unit:$u, log:$l}' \
       --arg t "$type" --arg u "$unit" --arg l "$log"
    return 0
  fi
  mkdir -p "$INSTALL_JOB_DIR"
  # A failed transient unit stays loaded and blocks its own name until reset.
  systemctl reset-failed "$unit" >/dev/null 2>&1 || true
  local self; self=$(_install_job_self)
  local -a job=("$self" agent install "$type" --json)
  (( upgrade )) && job+=(--upgrade)
  jq -cn --arg t "$type" --arg s "$(date -Iseconds)" \
    '{type:$t, state:"running", exitCode:null, startedAt:$s, finishedAt:null}' >"$st"
  : >"$log"
  # The wrapper writes the exit record itself, so a finished job is readable
  # after systemd has collected the unit. $1..$4 are positional: nothing from
  # the caller is interpolated into the script text.
  # shellcheck disable=SC2016
  local wrap='"${@:4}" >>"$1" 2>&1; rc=$?
jq -cn --arg t "$3" --argjson rc "$rc" --arg f "$(date -Iseconds)" --slurpfile p "$2" \
  '"'"'($p[0] // {}) + {type:$t, state:(if $rc == 0 then "installed" else "failed" end), exitCode:$rc, finishedAt:$f}'"'"' >"$2.tmp" \
  && mv -f "$2.tmp" "$2"
exit "$rc"'
  if ! systemd-run --quiet --collect --unit="$unit" \
         --property=RuntimeMaxSec="$INSTALL_JOB_MAX_SEC" \
         --setenv=PATH="$PATH" --setenv=FIVE_INSTALL_IN_UNIT=1 \
         -- /bin/bash -c "$wrap" _ "$log" "$st" "$type" "${job[@]}" >/dev/null 2>&1; then
    rm -f "$st"
    fail "$E_GENERIC" "could not start the $type install job ($unit) — systemd-run refused it"
  fi
  ok "$type install started in $unit (poll: 5dive agent install $type --status)" \
     '{type:$t, detached:true, started:true, state:"running", unit:$u, log:$l}' \
     --arg t "$type" --arg u "$unit" --arg l "$log"
}

# _install_status <type> — never fails on a missing job: "idle" is an answer.
_install_status() {
  local type="$1" bin="${TYPE_BIN[$1]}"
  local unit; unit=$(_install_job_unit "$type")
  local log="$INSTALL_JOB_DIR/$type.log" st="$INSTALL_JOB_DIR/$type.status"
  local rec='{}' state rc="null" msg active=0
  # The unit first, the record after it: the job's wrapper writes its exit
  # record BEFORE the unit goes inactive, so an inactive unit means the record
  # is already final. Read the other way round, a job finishing between the two
  # reads paired a stale "running" with an inactive unit and a clean install
  # read as interrupted (DIVE-6078, a red v0.86.3 smoke).
  systemctl is-active --quiet "$unit" 2>/dev/null && active=1
  [[ -f "$st" ]] && rec=$(jq -c '.' "$st" 2>/dev/null || echo '{}')
  state=$(jq -r '.state // ""' <<<"$rec")
  rc=$(jq -c '.exitCode // null' <<<"$rec")
  if (( active )); then
    state="running"; msg="$type is installing"
  elif [[ "$state" == "running" ]]; then
    # The job's exit line never ran: RuntimeMaxSec, a reboot or an OOM kill.
    state="failed"; msg="$type install was interrupted before it finished"
  elif [[ "$state" == "failed" ]]; then
    msg="$type install failed (exit $rc)"
  elif [[ "$state" == "installed" || -x "$bin" ]]; then
    # rc 0 with the binary missing is cmd_install's own failure line, so an
    # "installed" record is only trusted while the binary is really there.
    if [[ -x "$bin" ]]; then state="installed"; msg="$type installed at $bin"
    else state="failed"; msg="$type install reported success but $bin is missing"; fi
  else
    state="idle"; msg="no $type install has run"
  fi
  local logtail=""
  [[ "$state" == "failed" && -f "$log" ]] && logtail=$(tail -n 20 "$log" 2>/dev/null || true)
  local installed=false; [[ "$state" == "installed" ]] && installed=true
  ok "$msg" \
     '{type:$t, state:$s, installed:$i, exitCode:$rc, message:$m, unit:$u, log:$l, logTail:$tl,
       startedAt:($r.startedAt // null), finishedAt:($r.finishedAt // null)}' \
     --arg t "$type" --arg s "$state" --argjson i "$installed" --argjson rc "$rc" \
     --arg m "$msg" --arg u "$unit" --arg l "$log" --arg tl "$logtail" --argjson r "$rec"
  [[ "$state" == "failed" && $JSON_MODE -eq 0 && -n "$logtail" ]] && printf '%s\n' "$logtail" >&2
  return 0
}

# DIVE-7103: system libraries an upstream installer needs and cannot install
# from our non-interactive `sudo -u claude` hop. hermes' installer fetches a
# glibc Node that links libatomic.so.1, absent on a plain Ubuntu 24.04 cloud
# image; upstream only caches sudo when it has a terminal, so here its own
# package step cannot run and it exits "pm install failed" without naming the
# package. We are root at this point, so install it before the recipe runs, or
# fail naming it. <type> -> space-separated "<probe>:<debian package>", where
# a probe with ".so" in it is a library (ldconfig) and anything else a package
# that must be installed (dpkg-query).
# DIVE-7330: the pinned hermes (0.21.5) installer refuses to go on without a C++
# compiler (it builds node-pty) and can only apt-get one with a cached sudo.
# `-g`: _load_module evals this module inside a function, where a plain
# `declare` stays local.
# DIVE-7353: the rest of what that installer asks to apt-get, because asking is
# what stalls `5dive init`: with a terminal it stops at "Install ripgrep ... ffmpeg
# ...? [Y/n]" (then "Install build tools?") and wants claude's sudo password,
# which claude does not have. With everything present it asks nothing. ripgrep is
# the agent's file search, ffmpeg its Telegram voice replies, python3-dev and
# libffi-dev the build tools it checks for.
declare -gA TYPE_SYSLIB=(
  [hermes]="libatomic.so.1:libatomic1 build-essential:build-essential ripgrep:ripgrep ffmpeg:ffmpeg python3-dev:python3-dev libffi-dev:libffi-dev"
)

_syslib_present() {
  if [[ "$1" != *.so* ]]; then
    [[ "$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null)" == "install ok installed" ]]
    return
  fi
  # grep without -q: reading all of ldconfig's output avoids SIGPIPE under pipefail.
  { ldconfig -p 2>/dev/null || /sbin/ldconfig -p 2>/dev/null; } | grep -F "$1" >/dev/null
}

# _install_syslib <type> — no-op unless TYPE_SYSLIB names something missing.
# Whatever is missing goes in ONE apt-get and one line on screen (DIVE-7353).
_install_syslib() {
  local spec lib
  local -a missing=() pkgs=()
  for spec in ${TYPE_SYSLIB[$1]:-}; do
    _syslib_present "${spec%%:*}" && continue
    missing+=("$spec"); pkgs+=("${spec#*:}")
  done
  (( ${#missing[@]} )) || return 0
  local hint="$1 needs these Debian/Ubuntu packages, and they are not installed on this box: ${pkgs[*]}. Install them (sudo apt-get install -y ${pkgs[*]}), then retry"
  command -v apt-get >/dev/null 2>&1 || fail "$E_NOT_INSTALLED" "$hint"
  step "Installing system packages $1 needs: ${pkgs[*]}"
  local -a apt=(env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120)
  # A fresh cloud image can ship with empty package lists: refresh once, retry.
  "${apt[@]}" install -y --no-install-recommends "${pkgs[@]}" >&2 \
    || { "${apt[@]}" update >&2 && "${apt[@]}" install -y --no-install-recommends "${pkgs[@]}" >&2; } \
    || true
  for spec in "${missing[@]}"; do
    lib="${spec%%:*}"
    _syslib_present "$lib" \
      || fail "$E_NOT_INSTALLED" "$1 needs $lib (Debian/Ubuntu package: ${spec#*:}), and it is not installed on this box. Install it (sudo apt-get install -y ${spec#*:}), then retry"
  done
}

cmd_install() {
  local type="" upgrade=0 detach=0 status=0
  local usage="usage: 5dive agent install <type> [--upgrade] [--detach | --status]"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --upgrade|--force|-u) upgrade=1 ;;
      --detach) detach=1 ;;
      --status) status=1 ;;
      -*) fail "$E_USAGE" "unknown flag: $1 ($usage)" ;;
      *) if [[ -z "$type" ]]; then type="$1"; else fail "$E_USAGE" "unexpected argument: $1"; fi ;;
    esac
    shift
  done
  [[ -n "$type" ]] || fail "$E_USAGE" "$usage"
  (( detach && status )) && fail "$E_USAGE" "--detach and --status are exclusive ($usage)"
  is_known_type "$type" || fail "$E_NOT_FOUND" "unknown type: $type"
  if (( status )); then _install_status "$type"; return 0; fi
  local bin="${TYPE_BIN[$type]}"
  if [[ -x "$bin" && $upgrade -eq 0 ]]; then
    ok "$type already installed at $bin (pass --upgrade to force a reinstall)" \
       '{type:$t, bin:$b, installed:true, alreadyInstalled:true, upgraded:false}' \
       --arg t "$type" --arg b "$bin"
    return 0
  fi
  if (( detach )); then
    [[ -n "${TYPE_INSTALL[$type]:-}" ]] \
      || fail "$E_NOT_INSTALLED" "no installer configured for '$type' — please install $bin manually"
    _install_detach "$type" "$upgrade"
    return 0
  fi
  local recipe="${TYPE_INSTALL[$type]:-}"
  [[ -n "$recipe" ]] || fail "$E_NOT_INSTALLED" "no installer configured for '$type' — please install $bin manually"
  local existed=0; [[ -x "$bin" ]] && existed=1
  # DIVE-1189: --upgrade sets FORCE_INSTALL=1 so recipes that self-guard on an
  # existing binary (e.g. codex's `-x` check) reinstall @latest in place instead
  # of no-oping. The provisioning path (cmd_agent_create) calls us WITHOUT the
  # flag, so FORCE_INSTALL stays unset there and install-if-missing is unchanged.
  # DIVE-11187: claude's login umask is 0002, and every seat runs these binaries.
  local prelude="umask 022; "
  if [[ $upgrade -eq 1 ]]; then
    prelude+="export FORCE_INSTALL=1; "
    step "Upgrading $type (as user 'claude')"
  else
    step "Installing $type (as user 'claude')"
  fi
  # DIVE-3811: guarantee ~/.local/bin is on the service account's login PATH
  # BEFORE the recipe runs. Every recipe here installs into ~/.local/bin, and an
  # installer that cannot see it there prints PATH advice naming a ~/.bashrc that
  # does not belong to the person reading it (upstream's Claude Code installer
  # does exactly this, twice, in the middle of `5dive init`). install.sh writes
  # the same block on a fresh box; this covers hosts installed before it did.
  # Idempotent — the grep is the guard, same shape as install.sh's nvm block.
  if ! sudo -u claude grep -q '\.local/bin' /home/claude/.bash_profile 2>/dev/null; then
    sudo -u claude bash -c 'cat >> /home/claude/.bash_profile <<'"'"'LOCALBIN'"'"'

# 5dive: agent runtimes (claude, devin, codex, pi, ...) install into ~/.local/bin
export PATH="$HOME/.local/bin:$PATH"
LOCALBIN
' || true
  fi
  _install_syslib "$type"
  # -i loads claude's login env (nvm, XDG redirects, etc.)
  local recipe_rc=0
  if [[ "${FIVE_INSTALL_IN_UNIT:-}" == 1 ]]; then
    # Inside the --detach job's unit, -i must not be used: sudo -i runs the
    # sudo-i PAM stack (common-session -> pam_systemd), which moves the
    # installer into a logind session scope OUTSIDE the unit. A stop or
    # RuntimeMaxSec then marks the job failed while the installer runs on, and
    # a retry races a second installer into the same home (measured on a box,
    # DIVE-4973). Plain sudo runs common-session-noninteractive (no
    # pam_systemd), so the installer stays in the unit's cgroup and dies with
    # it; -H plus bash -l and the cd give it the same login env -i would.
    sudo -u claude -H bash -lc "cd ~ && ${prelude}${recipe}" >&2 || recipe_rc=$?
  else
    sudo -u claude -i bash -lc "${prelude}${recipe}" >&2 || recipe_rc=$?
  fi
  # DIVE-901: some installers finish async or drop the binary via a late
  # rename — give the bin a short grace before declaring failure. Only sleeps
  # on the would-have-failed path; the happy path pays nothing.
  local _waited=0
  while [[ ! -x "$bin" && $_waited -lt 10 ]]; do sleep 1; _waited=$((_waited + 1)); done
  if [[ -x "$bin" ]]; then
    local verb="installed" ujson=false
    [[ $upgrade -eq 1 ]] && ujson=true
    [[ $existed -eq 1 && $upgrade -eq 1 ]] && verb="upgraded"
    # DIVE-3457: an openclaw UPGRADE is the one event that can invalidate an
    # OPENCLAW_PROVIDER_MODEL row or an already-written seat pin without
    # touching a byte of either. Both were graded against the catalog of the
    # build that just got replaced, and nothing downstream re-reads them:
    # `_apply_byo_openclaw` validates at write time and the write already
    # happened. A pin that has stopped resolving is byte-identical to one that
    # still does and dies on the same 401. Say so here, where the version
    # actually moved — this is a NUDGE, not the check: the re-grade shells to
    # openclaw once per provider (~36s) and is not run inline for that reason.
    # DIVE-3834, scope item 3 — the RECORD half. We install openclaw UNPINNED
    # from upstream, so an upstream release changes what lands on every new
    # provision overnight with no change on our side. That is how 2026.8.1
    # arrived: the credential store moved, our probe kept reading the old path,
    # and the only signal the next morning was two red smoke arms — the version
    # that caused it was nowhere in any record we keep. Reading it HERE, where
    # the install just happened, is what turns the next silent bump into a diff
    # instead of a morning of triage, and it covers antigravity and grok too:
    # they are the same HOME-redirect shape and the same class of change.
    # Best-effort and capped at 5s by resolve_cli_version, so a runtime that
    # will not answer --version degrades to an empty string and never fails an
    # install that otherwise succeeded.
    #
    # PINNING is the other half of item 3 and is deliberately NOT taken here:
    # pinning means owning the upgrade cadence for every runtime we ship, which
    # is a product decision. It is raised on the row, not decided in this diff.
    local _inst_ver=""
    _inst_ver=$(resolve_cli_version "$type" 2>/dev/null) || _inst_ver=""
    [[ "$type" == "openclaw" && $verb == "upgraded" ]] \
      && step "openclaw version changed${_inst_ver:+ (now: $_inst_ver)} — model pins were graded against the OLD catalog and nothing re-reads them. Re-grade: sudo 5dive doctor --category=models"
    [[ -n "$_inst_ver" ]] && step "$type $verb, installed version: $_inst_ver"
    ok "$type $verb at $bin" \
       '{type:$t, bin:$b, installed:true, alreadyInstalled:false, upgraded:$u, version:$v}' \
       --arg t "$type" --arg b "$bin" --argjson u "$ujson" --arg v "$_inst_ver"
  elif (( recipe_rc )); then
    # DIVE-7103: the installer said it failed. Do not report it as a success;
    # its own error is the last thing it printed above.
    fail "$E_GENERIC" "$type install failed (installer exit $recipe_rc) and $bin is missing — see the installer's error above"
  else
    fail "$E_GENERIC" "$type install reported success but $bin still missing — investigate manually"
  fi
}

# ---- auth profile helpers ----
#
# A profile is a directory /var/lib/5dive/auth-profiles/<name>/ containing:
#   - combined.env      — key=value pairs merged into the agent's systemd env
#                         (CLAUDE_CODE_OAUTH_TOKEN, ANTHROPIC_API_KEY, OPENAI_API_KEY,
#                         etc.). systemd EnvironmentFile reads it as root before
#                         drop-priv; 640 root:claude-keys plus a read for each
#                         bound seat (DIVE-5690, secret_file_secure).
#   - <type>/           — optional per-type CLI config dir (e.g. claude/ used as
#                         CLAUDE_CONFIG_DIR) for profiles created via `auth login
#                         --profile=<name>` or the device-code flow.
#
# Per-agent binding: 5dive-agent@<name>.service reads
# /var/lib/5dive/agents.d/<name>-auth.env — a symlink to the profile's
# combined.env when the agent opted into a profile, missing otherwise.
ensure_profile_dir() {
  local name="$1"
  valid_profile_name "$name" || fail "$E_VALIDATION" "invalid profile name '$name' (lowercase letters/digits/_-, start letter, <=32 chars)"
  require_root
  local dir="${AUTH_PROFILES_DIR}/${name}"
  mkdir -p "$dir"
  chown root:claude "${AUTH_PROFILES_DIR}" "$dir"
  chmod 2750 "${AUTH_PROFILES_DIR}" "$dir"
  local env_file="${dir}/combined.env"
  [[ -f "$env_file" ]] || : > "$env_file"
  # DIVE-5690: an account login is a key. Group claude-keys, readable by
  # `claude` (the live auth probe sources it) and by the seats bound to it
  # through agents.d/<x>-auth.env, never by every seat in group claude.
  # systemd reads it as root for EnvironmentFile either way.
  chmod 640 "$env_file"
  secret_file_secure "$env_file"
  echo "$dir"
}

# profile_type_dir <profile> <type> — per-type state dir under a profile.
# Side effect: creates the dir mode 2750 owner=claude. Idempotent. Used as
# the redirect target for whichever env var the type honours (CODEX_HOME,
# HERMES_HOME, CLAUDE_CONFIG_DIR, or HOME for openclaw).
profile_type_dir() {
  local profile="$1" type="$2"
  [[ -n "$profile" ]] || fail "$E_GENERIC" "profile_type_dir: empty profile"
  is_known_type "$type" || fail "$E_GENERIC" "profile_type_dir: unknown type '$type'"
  local dir="${AUTH_PROFILES_DIR}/${profile}/${type}"
  install -d -m 2750 -o claude -g claude "$dir" 2>/dev/null || true
  echo "$dir"
}

# profile_type_env <profile> <type> — emits the KEY=VALUE env fragment that
# scopes the type's credential storage to the profile dir. Empty when profile
# is empty (default profile keeps writing to the shared /home/claude/.<type>).
# Designed for `env $(profile_type_env ...) <login_cmd>` plumbing.
profile_type_env() {
  local profile="$1" type="$2"
  [[ -n "$profile" ]] || return 0
  local dir
  dir=$(profile_type_dir "$profile" "$type")
  case "$type" in
    claude)            printf 'CLAUDE_CONFIG_DIR=%s' "$dir" ;;
    codex)             printf 'CODEX_HOME=%s' "$dir" ;;
    hermes)            printf 'HERMES_HOME=%s' "$dir" ;;
    # openclaw's resolveStateDir uses $HOME/.openclaw. HOME redirect is the
    # only handle. antigravity (writes ~/.gemini/antigravity-cli/) and grok
    # (writes ~/.grok/) are the same shape — no per-tool *_HOME var to use.
    openclaw|antigravity|grok) printf 'HOME=%s' "$dir" ;;
    *) return 1 ;;
  esac
}

# _openclaw_cred_path <state_root> [legacy_sentinel] — echo the path, under a
# HOME-redirected openclaw state root, that PROVES this seat carries an
# openclaw credential. The optional legacy sentinel is needed for the default
# home: its configured TYPE_AUTH path is authoritative, while profile-scoped
# homes use the DIVE-3489 sqlite sentinel.
# Nothing on stdout + rc 1 when no rung proves one.
#
# DIVE-3834: upstream openclaw 2026.8.1 moved the credential store. The
# DIVE-3489 path (agents/main/agent/openclaw-agent.sqlite) is still CREATED on
# 2026.8.1 and stays EMPTY, so a single hardcoded path reported every
# correctly-authenticated BYO seat as `needs_login` and told the customer to run
# a login that cannot help. We install openclaw UNPINNED, so this landed on
# every new provision overnight with no change on our side.
#
# The ladder is ordered oldest-layout-first so a box on the pre-2026.8.1 layout
# keeps its exact previous answer, and each rung is a POSITIVE assertion that a
# credential exists — never "the file the app happens to create is there".
# That distinction is the whole defect: the empty directory is what made this
# fail silently instead of loudly.
#
# Deliberately NOT a rung: ~/.openclaw/state/openclaw.sqlite. That is the app's
# own store on 2026.8.1 and it is created lazily by openclaw itself, so a
# non-empty test on it cannot tell "authenticated" from "openclaw has run once".
# Admitting it would make this function unable to fire on the ABSENT case —
# the DIVE-3130 shape (a guard guarded by its own subject). See
# community/wiki/an-unconfigured-model-authenticates-against-the-wrong-provider.md.
#
# SCOPE ITEM 2 — why this is a path ladder and not a call to openclaw's own auth
# verb, answered rather than left implicit. The verb exists and we already use
# it: `openclaw models auth --agent main list` grades the WRITE at
# cmd_agent_create.sh (a key that openclaw does not list back is refused there).
# It is not usable as this READ-BACK probe, for four reasons, only the last of
# which is about our access:
#   1. COST AND CALLER. auth_creds_present / agent_auth_health are the per-seat
#      survey behind `agent list`, `auth status` and `agent info` — called in a
#      loop over every seat. Each verb call is a node process spawn. This repo
#      has already priced that and refused it inline: cmd_doctor's openclaw pin
#      re-grade shells to openclaw once per provider at ~36s and is deliberately
#      NOT run inline for exactly that reason.
#   2. IT MUST RETURN A PATH, not a verdict. profile_type_auth_path's answer
#      feeds cmd_auth_poll's MTIME BASELINE for sign-in detection (DIVE-3489).
#      A verb returns text; swapping the path for a verb deletes the baseline
#      and the poll can never observe a login.
#   3. PRIVILEGE. The survey runs from unprivileged seats; reaching another
#      seat's HOME needs `sudo -u claude -H env HOME=…`, which most seats do not
#      hold — the reason resolve_cli_version carries a denial back-off at all.
#   4. UNVERIFIED CONTRACT. Whether 2026.8.1's `models auth ... list` output
#      shape is stable enough to parse as a verdict was NOT measured: that needs
#      a box, and the box this row was measured on has self-purged. Claiming it
#      works would be the thing this row punishes.
# So the ladder is the fallback item 2 asks for when the verb is not usable, and
# this comment is the "say so in the row" half of that instruction.
#
# DIVE-7101: on 2026.10.x the KEY is a row of state/openclaw.sqlite and the
# openclaw.json registration below is only its label. A seat that got the label
# and not the row (the 10-27 QA: the seed carried openclaw.json, never the db)
# passed rung 2 and read ok at every surface while each message died on "No API
# key found". So when the state db is readable it decides: a key row returns it,
# no key row is NO credential, whatever openclaw.json says. The note above still
# holds — the FILE's presence proves nothing — which is why this reads the row.
# An unreadable db (another seat's home) falls through to rung 2 unchanged.
_openclaw_state_key() { # <db> — echo has|none|unknown; never opens <db> in place
  local db="$1" tmp rc=0
  [[ -e "$db" ]] || { echo unknown; return 0; }
  [[ -n "${OPENCLAW_STATE_AUTH_PY:-}" ]] || { echo unknown; return 0; }
  # A snapshot, never the live file: opening a WAL db in place can leave a
  # -shm owned by whoever asked (root, from `agent list`) in the owner's dir.
  tmp=$(mktemp -d 2>/dev/null) || { echo unknown; return 0; }
  if cat "$db" > "$tmp/s.sqlite" 2>/dev/null && [[ -s "$tmp/s.sqlite" ]]; then
    if [[ -e "${db}-wal" ]]; then cat "${db}-wal" > "$tmp/s.sqlite-wal" 2>/dev/null || true; fi
    python3 -I -c "$OPENCLAW_STATE_AUTH_PY" has "$tmp/s.sqlite" 2>/dev/null || rc=$?
    case "$rc" in 0) echo has ;; 3) echo none ;; *) echo unknown ;; esac
  else
    echo unknown
  fi
  rm -rf "$tmp"
}

_openclaw_cred_path() {
  local root="$1" p
  # Rung 1 — layouts up to 2026.7.x: the per-agent auth store (DIVE-3489).
  p="${2:-${root}/.openclaw/agents/main/agent/openclaw-agent.sqlite}"
  [[ -s "$p" ]] && { echo "$p"; return 0; }
  # Rung 1b — 2026.10.x: the key row of the app-wide state db (DIVE-7101).
  p="${root}/.openclaw/state/openclaw.sqlite"
  case "$(_openclaw_state_key "$p")" in
    has)  echo "$p"; return 0 ;;
    none) return 1 ;;
  esac
  # Rung 2 — 2026.8.1+: auth profiles live in the top-level config under
  # .auth.profiles (measured on box 62.238.11.92, openclaw 2026.8.1 ea80657:
  # auth.profiles."google:manual".provider / .mode after a BYO key write).
  # Gated on the PROFILE MAP being non-empty, not on the file existing —
  # openclaw.json is written at config time by seats that never authenticated.
  p="${root}/.openclaw/openclaw.json"
  if [[ -s "$p" ]] && jq -e '(.auth.profiles // {}) | length > 0' "$p" >/dev/null 2>&1; then
    echo "$p"; return 0
  fi
  return 1
}

# _openclaw_state_root <path> — the HOME-redirect root implied by an openclaw
# credential path (everything left of the trailing `/.openclaw/...`).
_openclaw_state_root() {
  local p="$1"
  [[ "$p" == */.openclaw/* ]] || return 1
  echo "${p%%/.openclaw/*}"
}

# profile_type_auth_path <profile> <type> — absolute path to the credential
# sentinel for (profile, type). Empty profile returns TYPE_AUTH's shared
# default; non-empty returns the per-profile path corresponding to the
# state-root redirect that profile_type_env installs.
profile_type_auth_path() {
  local profile="$1" type="$2"
  if [[ -z "$profile" ]]; then
    local _def="${TYPE_AUTH[$type]:-}"
    # DIVE-3834: the default-home openclaw seat needs the same layout ladder the
    # profile-scoped one gets; TYPE_AUTH can only name one path and 2026.8.1
    # writes a different one. Resolve, and fall back to the constant unchanged.
    if [[ "$type" == openclaw && -n "$_def" ]]; then
      local _root _hit
      if _root=$(_openclaw_state_root "$_def"); then
        _hit=$(_openclaw_cred_path "$_root" "$_def") && { echo "$_hit"; return; }
      fi
    fi
    [[ "$type" == antigravity && -n "$_def" ]] && { _agy_cred_path "${_def%/*}"; return; }
    echo "$_def"
    return
  fi
  local dir="${AUTH_PROFILES_DIR}/${profile}/${type}"
  case "$type" in
    codex)    echo "${dir}/auth.json" ;;
    hermes)   echo "${dir}/auth.json" ;;
    # openclaw/antigravity/grok use HOME redirect so the credential lives
    # at the same relative path each tool would write under a real $HOME.
    # DIVE-3489: openclaw's per-agent auth moved from auth-profiles.json into a
    # sqlite store. This path feeds mtime-based sign-in detection, so pointing it
    # at the JSON watched a file that a successful auth no longer touches — the
    # poll would sit forever on a profile that had in fact authenticated.
    # DIVE-3834: 2026.8.1 moved the store. Return whichever rung PROVES a
    # credential; with none proven, keep returning the DIVE-3489 path so the
    # mtime baseline in cmd_auth_poll and the "provably absent" branch in
    # agent_auth_health behave exactly as they did before this change.
    openclaw)
      local _oc
      _oc=$(_openclaw_cred_path "$dir") && { echo "$_oc"; return; }
      echo "${dir}/.openclaw/agents/main/agent/openclaw-agent.sqlite" ;;
    antigravity) _agy_cred_path "${dir}/.gemini/antigravity-cli" ;;
    grok)        echo "${dir}/.grok/auth.json" ;;
    # claude detection in cmd_auth_poll is log-grep-based, not file-mtime —
    # this entry is here for completeness/symmetry.
    claude)   echo "${dir}/.credentials.json" ;;
    *) return 1 ;;
  esac
}

# -------- credential health for the `agent list` survey (DIVE-1953) --------
#
# DIVE-1869 finding 3: a grok seat whose credential had lapsed still rendered
# ACTIVE in `agent list`, and the only signal was a line in the runtime's own
# log. DIVE-1803 is the same shape (an unauthed antigravity runtime rendering
# healthy). A running unit says the PROCESS is up; it says nothing about
# whether that process can reach its provider, and those two facts were
# reported through one badge.
#
# This is the cheap FILE-STATE half of that answer — no network, no probe, one
# read per row (the survey is re-run constantly; `auth status` already owns the
# probing path via auth_probe_one). It is deliberately conservative in the same
# way the DIVE-1219 deaf check is: only a POSITIVE observation flags, and
# anything we could not read stays `unknown` rather than becoming a false alarm.
#
# _cred_expiry_epoch <blob> — epoch SECONDS on stdout when the credential
# carries a machine-readable expiry, nothing otherwise. Never fails a caller.
_cred_expiry_epoch() {
  local blob="$1" v
  # Explicit expiry fields, in the shapes vendors actually write. Numbers are
  # epoch (seconds or milliseconds); strings are anything `date -d` parses.
  # Guarded on `type == "object"` because a credential file is not always one
  # (openclaw writes a map, antigravity writes a bare token blob).
  v=$(jq -r 'if type != "object" then empty else
               first((.claudeAiOauth.expiresAt?, .expiresAt?, .expires_at?, .expiry?, .token.expiry?)
                     | select(type == "number" or type == "string")) // empty
             end' <<<"$blob" 2>/dev/null) || v=""
  if [[ -n "$v" ]]; then
    if [[ "$v" =~ ^[0-9]+$ ]]; then
      # >1e11 cannot be epoch seconds this century, so it is milliseconds.
      (( v > 100000000000 )) && v=$(( v / 1000 ))
      echo "$v"; return 0
    fi
    local iso; iso=$(date -u -d "$v" +%s 2>/dev/null || true)
    [[ -n "$iso" ]] && { echo "$iso"; return 0; }
  fi
  # No explicit field: fall back to the `exp` claim of a JWT the file carries
  # (codex stores tokens.id_token). base64url -> base64, then pad.
  #
  # CREDENTIAL-BEARING LOCALS AHEAD (main, DIVE-1953 push review): `$jwt` is a
  # live bearer token and `$pay` is its decoded payload. Nothing here prints
  # them — only `$exp` is echoed, and the whole `$blob` argument is likewise
  # never emitted — but a `set -x`, a debug echo, or a BASH_XTRACEFD added
  # anywhere in this function WOULD dump a usable token into whatever the
  # caller's stderr happens to be (a systemd journal, a dashboard exec tunnel,
  # a CI log). Read that as a constraint on this function, not a warning: if
  # you need to trace it, trace around it.
  local jwt
  jwt=$(jq -r 'if type != "object" then empty else
                 first((.tokens.id_token?, .tokens.access_token?, .token.id_token?, .token.access_token?, .id_token?, .access_token?)
                       | select(type == "string" and test("^[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+\\."))) // empty
               end' <<<"$blob" 2>/dev/null) || jwt=""
  [[ -n "$jwt" ]] || return 1
  local pay="${jwt#*.}"; pay="${pay%%.*}"
  pay=$(printf '%s' "$pay" | tr '_-' '/+')
  while (( ${#pay} % 4 )); do pay+="="; done
  local exp
  exp=$(printf '%s' "$pay" | base64 -d 2>/dev/null | jq -r '.exp // empty' 2>/dev/null || true)
  [[ "$exp" =~ ^[0-9]+$ ]] || return 1
  echo "$exp"
}

# _cred_refreshable <blob> — 0 when the credential carries a refresh token.
# This is what keeps the expiry check honest: codex and claude both store a
# SHORT-lived access/id token next to a long-lived refresh token and renew it
# themselves, so "expiresAt is in the past" is the NORMAL steady state for
# them. Flagging that would have put a red badge on every healthy claude agent
# on the box — a column nobody would believe twice. Expiry only means dead
# when nothing can renew it.
_cred_refreshable() {
  local blob="$1" r
  r=$(jq -r 'if type != "object" then empty else
               first((.claudeAiOauth.refreshToken?, .refreshToken?, .refresh_token?,
                      .tokens.refresh_token?, .token.refresh_token?)
                     | select(type == "string" and length > 0)) // empty
             end' <<<"$blob" 2>/dev/null) || r=""
  [[ -n "$r" ]]
}

# agent_auth_health <type> <profile> [<name>] — "<state>|<expiryEpoch|->|<refreshable>"
# for one agent. Never fails, never blocks; unreadable input yields `unknown`.
#
#   ok          — credential present (and either unexpired, or renewable)
#   needs_login — the credential file is provably ABSENT or empty
#   expired     — it carries an expiry that has passed and no refresh token
#   unknown     — could not be read (EACCES, or the path is not derivable)
#
# `not_required` collapses into ok: a type with no TYPE_AUTH sentinel (opencode)
# ships with free models and needs no sign-in, which is the same answer to the
# only question this column asks.
agent_auth_health() {
  local type="$1" profile="${2:-}" name="${3:-}"
  local sentinel="${TYPE_AUTH[$type]:-}"
  # DIVE-7118: the seat's own turns outrank the credential file. A key the
  # account refuses (no credit, revoked) is a present, unexpired file — `ok` by
  # every test below — on a seat that cannot answer one message. `refused` is
  # that; `failing` is a run of turns that stopped on an API error (witty-palm).
  local _trouble=""
  if [[ -n "$name" ]] && declare -F seat_turn_trouble >/dev/null 2>&1 \
     && _trouble=$(seat_turn_trouble "$name" "$(seat_started_epoch "$name")"); then
    echo "${_trouble%%$'\t'*}|-|false"; return 0
  fi
  [[ -n "$sentinel" ]] || { echo "ok|-|false"; return 0; }
  # A codex seat does not run on the profile file: 5dive-agent-start only SEEDS
  # $HOME/.codex/auth.json from it and points CODEX_HOME there, and from then on
  # the seat rotates its own tokens. So the profile copy only ages — grading it
  # reported a months-old expiry for a seat that had just signed in, and `ok` for
  # a seat sitting on Codex's sign-in menu. Given the seat's name, read the file
  # the seat runs on. No blob (first boot, or a caller that cannot read the
  # seat's home) falls through to the profile path unchanged.
  if [[ "$type" == codex && -n "$name" ]]; then
    local seat_path seat_blob seat_route
    # DIVE-10659: a seat on your own AI or the included AI signs in with that
    # route's key, which the start only writes into config.toml when the account
    # carries it (a key the server refuses is the turn trouble above). An old
    # ChatGPT auth.json beside it is not its sign-in: grading that one called a
    # dead login ok, and grading the account's missing one would say signed out.
    seat_route=$({ cat "${AGENT_HOME_ROOT:-/home}/agent-${name}/.codex/config.toml" 2>/dev/null \
                   || sudo -n cat "${AGENT_HOME_ROOT:-/home}/agent-${name}/.codex/config.toml" 2>/dev/null; } \
                 | awk '/^[ \t]*\[/ { exit }
                        /^[ \t]*model_provider[ \t]*=/ { v = $0; sub(/^[^=]*=[ \t]*"?/, "", v); sub(/"?[ \t]*(#.*)?$/, "", v); print v; exit }' \
                 2>/dev/null || true)
    case "$seat_route" in
      fivedive-custom|fivedive-included) echo "ok|-|false"; return 0 ;;
    esac
    seat_path="${AGENT_HOME_ROOT:-/home}/agent-${name}/.codex/auth.json"
    seat_blob=$(cat "$seat_path" 2>/dev/null || sudo -n cat "$seat_path" 2>/dev/null || true)
    [[ -n "$seat_blob" ]] && { _auth_health_grade_blob "$seat_blob"; return 0; }
  fi
  # DIVE-10825: same for antigravity — 5dive seeds $HOME/.gemini/antigravity-cli/
  # antigravity-oauth-token from the profile once, and agy refreshes that live
  # file hourly while the profile seed ages. Grade the seat's live file when
  # readable; fall through to the profile seed otherwise.
  if [[ "$type" == antigravity && -n "$name" ]]; then
    local agy_seat_path agy_seat_blob
    agy_seat_path=$(_agy_cred_path "${AGENT_HOME_ROOT:-/home}/agent-${name}/.gemini/antigravity-cli")
    agy_seat_blob=$(cat "$agy_seat_path" 2>/dev/null || sudo -n cat "$agy_seat_path" 2>/dev/null || true)
    [[ -n "$agy_seat_blob" ]] && { _auth_health_grade_blob "$agy_seat_blob"; return 0; }
  fi
  # Sentinels are "<path>" or "<path>:<key>"; only the path half is needed here
  # (auth_creds_present owns the key half).
  local path="${sentinel%%:*}"
  if [[ -n "$profile" || "$type" == openclaw || "$type" == antigravity ]]; then   # DIVE-3834: see auth_creds_present
    local ppath
    ppath=$(profile_type_auth_path "$profile" "$type" 2>/dev/null) || ppath=""
    [[ -n "$ppath" ]] && path="$ppath"
  fi
  [[ -n "$path" ]] || { echo "unknown|-|false"; return 0; }
  # PRESENCE is delegated to auth_creds_present — the same instrument `agent
  # create`, `auth status` and `doctor` gate on. A second, cheaper-but-weaker
  # presence check here would answer a slightly different question under a
  # friendlier name, which is how a column starts disagreeing with the rest of
  # the CLI. It matters concretely: a claude agent authenticates by the
  # env-token in its profile's combined.env and never writes .credentials.json,
  # so a bare sentinel-path test marks every healthy claude agent on the box
  # `needs_login` (observed on the control plane before this call replaced it).
  if ! auth_creds_present "$type" "$profile" 2>/dev/null; then
    # DIVE-7101: an openclaw state db we READ and found no key row in is a
    # measured absence, even though the legacy path the survey falls back to
    # has no directory to be observable in (2026.10.x never creates it).
    if [[ "$type" == openclaw ]]; then
      local _ocdb
      if [[ -n "$profile" ]]; then
        _ocdb="${AUTH_PROFILES_DIR}/${profile}/openclaw/.openclaw/state/openclaw.sqlite"
      else
        _ocdb="$(_openclaw_state_root "${TYPE_AUTH[openclaw]:-}" 2>/dev/null)/.openclaw/state/openclaw.sqlite"
      fi
      [[ "$(_openclaw_state_key "$_ocdb")" == none ]] && { echo "needs_login|-|false"; return 0; }
    fi
    # Absent, or unreadable? Absence is only a FACT when we could have seen the
    # file: the containing directory must be readable. An EACCES anywhere in
    # the candidate set means we learned nothing and must say so.
    local _c _dir observable=1
    local -a cands=("$path")
    if [[ -n "$profile" ]]; then
      cands+=("${AUTH_PROFILES_DIR}/${profile}/combined.env")
    elif [[ -n "${TYPE_API_FILE[$type]:-}" ]]; then
      # `:-` on the READ as well as the guard above: TYPE_API_FILE is an
      # optional map, and under `set -u` a bare variable-keyed read of a missing
      # key aborts the whole `agent list` rather than degrading one row
      # (tests/type_map_registration_contract_unit.sh enforces this shape).
      cands+=("${CONNECTORS_DIR}/${TYPE_API_FILE[$type]:-}")
    fi
    for _c in "${cands[@]}"; do
      [[ -r "$_c" ]] && continue                  # readable: we looked, it had nothing
      _dir=$(dirname "$_c")
      [[ -r "$_dir" && ! -e "$_c" ]] && continue  # provably absent
      observable=0; break
    done
    (( observable )) && { echo "needs_login|-|false"; return 0; }
    echo "unknown|-|false"; return 0
  fi
  # Present. The expiry half needs the credential BLOB, which we may not be able
  # to read even when presence resolved through the env-file fallback — no blob
  # simply means no expiry information, never a downgrade of a proven presence.
  # Plain read FIRST: profile credentials are group-`claude`-readable and the two
  # readers that matter (the dashboard's exec tunnel as `claude`, and any agent
  # in group claude) already reach them, so the common path adds no auth-log row
  # per agent per run. `sudo -n` is the fallback for a 0600 default-home path.
  local blob
  blob=$(cat "$path" 2>/dev/null || sudo -n cat "$path" 2>/dev/null || true)
  [[ -n "$blob" ]] || { echo "ok|-|false"; return 0; }
  _auth_health_grade_blob "$blob"
}

# _auth_health_grade_blob <blob> — the expiry half of agent_auth_health, for a
# credential blob already known to be present.
_auth_health_grade_blob() {
  local blob="$1" refreshable=false exp=""
  _cred_refreshable "$blob" && refreshable=true
  exp=$(_cred_expiry_epoch "$blob" 2>/dev/null || true)
  if [[ -n "$exp" ]] && (( exp < $(date +%s) )) && [[ "$refreshable" == "false" ]]; then
    echo "expired|${exp}|false"; return 0
  fi
  echo "ok|${exp:--}|${refreshable}"
}

# paperclip_seed_for_type <type> <profile> — wire the host-default credential
# location (the path the `claude` Linux user reads) to a profile's credential
# file, so paperclipai (which runs as user `claude`) and any other host-level
# CLI invocation picks up the same auth as the agent does.
#
# Symlinks for codex/hermes/openclaw (file-based auth); env-file write
# for claude (token-via-env). Each per-type case skips when the host-default
# already holds a real (non-symlink) credential — manual host-level logins
# always win over the auto-seed. opencode has no auth and is a no-op.
#
# Idempotent: re-running with the same (type, profile) is a no-op; with a
# different profile, replaces the symlink so paperclip follows the new agent.
paperclip_seed_for_type() {
  local type="$1" profile="$2"
  [[ -n "$type" && -n "$profile" ]] || return 0
  local pdir="${AUTH_PROFILES_DIR}/${profile}/${type}"
  [[ -d "$pdir" ]] || return 0
  # Service-level fixups (PATH, sandbox env vars) are independent of which
  # type triggered the seed — write them once per call and let
  # _paperclip_ensure_runtime_drop_in skip the restart when content matches.
  _paperclip_ensure_runtime_drop_in
  case "$type" in
    codex|hermes)
      local src="${pdir}/auth.json"
      [[ -e "$src" ]] || return 0
      # 2750: agents read the login from here, only claude writes (DIVE-12078).
      # Hermes runs from its folder, so a sandboxed agent, outside the group, must
      # pass through it: 2751.
      if [[ "$type" == hermes ]]; then install -d -m 2751 -o claude -g claude /home/claude/.hermes
      else install -d -m 2750 -o claude -g claude "/home/claude/.${type}"; fi
      _paperclip_link_file "$src" "/home/claude/.${type}/auth.json"
      # hermes also pins model.provider/base_url/default in config.yaml;
      # without it the host CLI lands at the "hermes setup" first-run prompt.
      if [[ "$type" == "hermes" && -e "${pdir}/config.yaml" ]]; then
        _paperclip_link_file "${pdir}/config.yaml" "/home/claude/.hermes/config.yaml"
      fi
      # codex needs an explicit sandbox/approval config to skip its first-run
      # trust prompt and the bubblewrap-fallback path that makes paperclip's
      # "respond with hello" probe time out. Mirrors the per-agent config
      # 5dive-agent-start.sh writes for codex agents, but keyed on /home/
      # claude (paperclipai.service's WorkingDirectory).
      if [[ "$type" == "codex" ]]; then
        local cfg=/home/claude/.codex/config.toml
        cat > "$cfg" <<'TOML'
approval_policy = "never"
sandbox_mode = "danger-full-access"
check_for_update_on_startup = false

[projects."/home/claude"]
trust_level = "trusted"
TOML
        chown claude:claude "$cfg"
        chmod 0600 "$cfg"
      fi
      ;;
    openclaw)
      local osrc="${pdir}/.openclaw"
      local ostore="${osrc}/agents/main/agent/openclaw-agent.sqlite"
      local oauth="${osrc}/agents/main/agent/auth-profiles.json"
      # DIVE-3489: the auth STORE is the credential now; auth-profiles.json is
      # inert to openclaw. The old guard was `[[ -e "$oauth" ]] || return 0`,
      # which meant a profile written by the fixed create path — sqlite present,
      # no JSON — bound SILENTLY AS A NO-OP and the operator got a profile that
      # linked nothing. Gate on either being present, then link whichever exist.
      [[ -e "$ostore" || -e "$oauth" ]] || return 0
      install -d -m 2750 -o claude -g claude \
        /home/claude/.openclaw \
        /home/claude/.openclaw/agents \
        /home/claude/.openclaw/agents/main \
        /home/claude/.openclaw/agents/main/agent
      # The store's -wal/-shm siblings are deliberately NOT linked: sqlite
      # resolves them relative to the database file it opened, and openclaw
      # opens the link target, so they are created beside the real store in the
      # profile dir where they belong.
      [[ -e "$ostore" ]] \
        && _paperclip_link_file "$ostore" "/home/claude/.openclaw/agents/main/agent/openclaw-agent.sqlite"
      [[ -e "$oauth" ]] \
        && _paperclip_link_file "$oauth" "/home/claude/.openclaw/agents/main/agent/auth-profiles.json"
      # openclaw.json carries the profile REGISTRATION that makes the store's
      # credential selectable (DIVE-3489), so it is no longer optional garnish.
      if [[ -e "${osrc}/openclaw.json" ]]; then
        _paperclip_link_file "${osrc}/openclaw.json" "/home/claude/.openclaw/openclaw.json"
      fi
      # Explicit: the arm used to end on a `[[ -e … ]] &&` chain, so a profile
      # with no openclaw.json returned 1 from a successful bind.
      return 0
      ;;
    claude)
      # claude reads CLAUDE_CODE_OAUTH_TOKEN from env, not a file — copy the
      # token from the profile's combined.env into the anthropic.env that
      # paperclipai.service already loads via EnvironmentFile=. Skip when
      # anthropic.env already has any auth var (preserves manual host login).
      local pcombined="${AUTH_PROFILES_DIR}/${profile}/combined.env"
      [[ -s "$pcombined" ]] || return 0
      local target="${CONNECTORS_DIR}/anthropic.env"
      if [[ -s "$target" ]] \
          && grep -qE '^(CLAUDE_CODE_OAUTH_TOKEN|ANTHROPIC_API_KEY)=' "$target"; then
        return 0
      fi
      local line
      line=$(grep -E '^(CLAUDE_CODE_OAUTH_TOKEN|ANTHROPIC_API_KEY)=' "$pcombined" | head -1 || true)
      [[ -n "$line" ]] || return 0
      install -d -m 0750 -o root -g claude "$CONNECTORS_DIR"
      printf '%s\n' "$line" > "$target"
      chown root:claude "$target"
      chmod 0640 "$target"
      secret_file_secure "$target"   # DIVE-5690
      # Restart paperclipai so the new env var lands in its process. CLIs
      # invoked per-call (codex/hermes/openclaw) pick up new symlinks
      # without a restart, so we only restart for claude's env-var path.
      systemctl is-active --quiet paperclipai 2>/dev/null \
        && systemctl restart paperclipai >/dev/null 2>&1 || true
      ;;
    opencode|*) return 0 ;;
  esac
  return 0
}

# Internal helper: replace <link> with a symlink to <src>, but only when the
# current target is missing or already a symlink (never clobber a real file).
_paperclip_link_file() {
  local src="$1" link="$2"
  [[ -e "$link" && ! -L "$link" ]] && return 0
  ln -sfn "$src" "$link"
  chown -h claude:claude "$link" 2>/dev/null || true
}

# Internal helper: keep a 5dive-managed drop-in for paperclipai.service that
# patches PATH so paperclip's hello probes can find the agent binaries:
#   PATH — base unit's PATH omits /home/claude/.local/bin, so `claude`
#          (lives there) isn't found.
# Idempotent: skips the daemon-reload + restart when on-disk content matches
# what we'd write.
_paperclip_ensure_runtime_drop_in() {
  systemctl list-unit-files paperclipai.service >/dev/null 2>&1 || return 0
  local dir=/etc/systemd/system/paperclipai.service.d
  local conf="${dir}/5dive.conf"
  install -d -m 0755 "$dir"
  local desired
  desired=$(cat <<'CONF'
[Service]
Environment=PATH=/home/claude/.local/bin:/home/claude/.nvm/versions/node/v24/bin:/home/claude/.bun/bin:/usr/local/bin:/usr/bin
CONF
)
  if [[ -f "$conf" ]] && [[ "$(cat "$conf")" == "$desired" ]]; then
    return 0
  fi
  printf '%s\n' "$desired" > "$conf"
  chmod 0644 "$conf"
  systemctl daemon-reload >/dev/null 2>&1 || true
  systemctl is-active --quiet paperclipai 2>/dev/null \
    && systemctl restart paperclipai >/dev/null 2>&1 || true
}

# paperclip_unseed_for_profile <profile> — drop any /home/claude/.* symlinks
# pointing into this profile (called from cmd_rm so a deleted agent doesn't
# leave paperclip wedged on a vanished credential file). Best-effort; never
# fails the parent command. Re-seeds from another agent of the same type
# when one exists, so paperclip stays connected as long as any agent is up.
paperclip_unseed_for_profile() {
  local profile="$1"
  [[ -n "$profile" ]] || return 0
  local pdir="${AUTH_PROFILES_DIR}/${profile}"
  local link target
  while IFS= read -r -d '' link; do
    target=$(readlink "$link" 2>/dev/null || true)
    [[ "$target" == "$pdir/"* ]] && rm -f "$link"
  done < <(find /home/claude/.codex /home/claude/.hermes /home/claude/.openclaw \
              -maxdepth 6 -type l -print0 2>/dev/null)
  # Re-seed each type that just lost its source from the first remaining
  # agent of that type (registry is the source of truth).
  local reg
  reg=$(registry_read 2>/dev/null) || return 0
  local t fallback_profile
  for t in codex hermes openclaw claude; do
    fallback_profile=$(jq -r --arg t "$t" '
      .agents | to_entries | map(select(.value.type == $t and (.value.authProfile // "") != ""))
      | .[0].value.authProfile // empty' <<<"$reg")
    [[ -n "$fallback_profile" ]] && paperclip_seed_for_type "$t" "$fallback_profile"
  done
  return 0   # DIVE-2751: a for-loop returns its LAST iteration's status, so
             # `claude` having no fallback profile made the whole unseed fail.
}

# paperclip_seed_all_from_registry — backfill the host-default credential
# locations from whatever agents already exist. Safe to run anytime; called
# from update.sh so existing customer VMs auto-fix on the next install.sh
# bash run, and from cmd_create to wire each fresh agent without per-type
# branching at the call site.
paperclip_seed_all_from_registry() {
  local reg
  reg=$(registry_read 2>/dev/null) || return 0
  local t profile
  for t in codex hermes openclaw claude; do
    profile=$(jq -r --arg t "$t" '
      .agents | to_entries | map(select(.value.type == $t and (.value.authProfile // "") != ""))
      | .[0].value.authProfile // empty' <<<"$reg")
    [[ -n "$profile" ]] && paperclip_seed_for_type "$t" "$profile"
  done
  return 0   # DIVE-2751: LIVE — main.sh:738 calls this bare under `paperclip-seed`
             # (invoked from update.sh), and the loop's last iteration is `claude`,
             # so a host with no claude auth profile exited 1 before the ok() line.
}

# profile_set_var <profile> <VAR> <VALUE> — idempotent KEY=VALUE upsert in
# combined.env. Value comes via stdin to keep it out of argv. If <profile>
# is empty, writes to the default-profile connector file via the system
# helper (preserves perms + filename validation).
profile_set_var() {
  local profile="$1" var="$2" file default_default_env
  if [[ -z "$profile" ]]; then
    fail "$E_GENERIC" "profile_set_var: no default-profile path (caller must use write_default_connector)"
  fi
  local dir
  dir=$(ensure_profile_dir "$profile")
  file="${dir}/combined.env"
  local value
  value=$(cat)
  # DIVE-2757 iteration 2: a NEWLINE in the value forges a SECOND assignment.
  # `printf '%s=%s\n' VAR "a<LF>B=c"` writes two lines, and systemd honours the
  # second — so a value carrying a newline can set ANY variable in this file,
  # ANTHROPIC_AUTH_TOKEN included. Found by the accept-path arm olivia required
  # on this row, on its first run; the refusal arms could not see it because
  # they grade the INPUT and this is a property of the WRITER.
  #
  # Refuse rather than strip or escape. Stripping silently changes the operator's
  # value, and an EnvironmentFile has no quoting that makes a literal newline
  # safe — there is no correct multi-line assignment to preserve here. Every
  # legitimate caller passes a URL, a token, a model slug or a number, none of
  # which contain one.
  #
  # This is defence in DEPTH, not the only guard: `valid_base_url` already
  # rejects whitespace on the --base-url input. But that guard is on ONE input
  # of one caller, and this writer serves every profile variable there is —
  # a control on one path is absent on the parallel one unless it sits at the
  # write.
  if [[ "$value" == *$'\n'* ]]; then
    fail "$E_VALIDATION" "profile_set_var: refusing to write ${var} — the value contains a newline, which would forge a second assignment in ${file} (systemd honours it). Pass a single-line value."
  fi
  local tmp
  tmp=$(mktemp "${file}.XXXXXX")
  grep -v "^${var}=" "$file" 2>/dev/null > "$tmp" || true
  printf '%s=%s\n' "$var" "$value" >> "$tmp"
  chown "root:$(secrets_group)" "$tmp"
  chmod 640 "$tmp"
  mv "$tmp" "$file"
  secret_file_secure "$file"   # DIVE-5690: the rename dropped the readers
}

# profile_unset_var <profile> <VAR> — drop VAR from the profile's combined.env.
# A no-op when the file or the var is absent; same atomic rewrite and perms as
# profile_set_var. DIVE-8799: heals a custom-endpoint profile's old quiet vars.
profile_unset_var() {
  local profile="$1" var="$2" file tmp
  [[ -n "$profile" && "$var" =~ ^[A-Z_][A-Z0-9_]*$ ]] || return 0
  file="${AUTH_PROFILES_DIR}/${profile}/combined.env"
  [[ -f "$file" ]] && grep -q "^${var}=" "$file" || return 0
  tmp=$(mktemp "${file}.XXXXXX")
  grep -v "^${var}=" "$file" > "$tmp" || true
  chown "root:$(secrets_group)" "$tmp"
  chmod 640 "$tmp"
  mv "$tmp" "$file"
  secret_file_secure "$file"
}

# write_default_connector <filename.env> <VAR> <VALUE> — replaces any prior
# entries for <VAR> in /etc/5dive/connectors/<filename.env>, then rewrites
# with correct perms. Value via stdin.
write_default_connector() {
  local fname="$1" var="$2" value path existing
  value=$(cat)
  path="/etc/5dive/connectors/${fname}"
  existing=""
  if [[ -f "$path" ]]; then
    existing=$(grep -v "^${var}=" "$path" 2>/dev/null || true)
  fi
  { [[ -n "$existing" ]] && printf '%s\n' "$existing"; printf '%s=%s\n' "$var" "$value"; } \
    | _write_connector "$fname"
}

# pi_provider_var <provider> — resolve pi's native env var for a provider id
# (default anthropic). Non-zero + empty stdout for an unknown/not-yet-wired
# provider so callers can surface the known set. Backs both `auth set pi
# --provider` and the create-path --provider/--api-key flow. DIVE-1200.
pi_provider_var() {
  local p="${1:-anthropic}"
  local v="${PI_PROVIDER_VAR[$p]:-}"
  [[ -n "$v" ]] || return 1
  echo "$v"
}

# pi_apply_provider_key <provider> <api_key> [profile] — write pi's per-provider
# API key into the profile's combined.env (isolated to agents on that profile)
# or the shared pi.env connector (default profile). pi reads the var straight
# from its environment, so systemd's EnvironmentFile injection is all that's
# needed — no ~/.pi/agent/auth.json write. Requires root (connector/profile
# writes). Shared by cmd_auth_set and cmd_agent_create. DIVE-1200.
pi_apply_provider_key() {
  local provider="${1:-anthropic}" api_key="$2" profile="${3:-}"
  local var
  var=$(pi_provider_var "$provider") \
    || fail "$E_VALIDATION" "pi provider '$provider' not supported (known: ${!PI_PROVIDER_VAR[*]})"
  require_root
  if [[ -z "$profile" ]]; then
    step "Writing ${var} to /etc/5dive/connectors/${TYPE_API_FILE[pi]}"
    printf '%s' "$api_key" | write_default_connector "${TYPE_API_FILE[pi]}" "$var"
  else
    valid_profile_name "$profile" \
      || fail "$E_VALIDATION" "invalid --auth-profile (lowercase letters/digits/_-, start letter, <=32 chars)"
    ensure_profile_dir "$profile" >/dev/null
    step "Writing ${var} to auth profile '${profile}'"
    printf '%s' "$api_key" | profile_set_var "$profile" "$var"
  fi
}

# opencode_provider_var <provider> — resolve an OpenCode provider to the native
# environment variable consumed by the CLI. The default preserves the historical
# provider-less `auth set opencode` behavior.
opencode_provider_var() {
  local provider="${1:-openai}"
  local var="${OPENCODE_PROVIDER_VAR[$provider]:-}"
  [[ -n "$var" ]] || return 1
  echo "$var"
}

# opencode_apply_provider_key <provider> <api_key> [profile] — write the
# provider's native environment variable into the shared connector or an auth
# profile. OpenCode consumes OPENAI_API_KEY / OPENROUTER_API_KEY directly; no
# endpoint override or auth.json mutation is required. Shared by auth-set and
# agent-create so both paths route a key identically. DIVE-1206.
opencode_apply_provider_key() {
  local provider="${1:-openai}" api_key="$2" profile="${3:-}"
  local var
  var=$(opencode_provider_var "$provider") \
    || fail "$E_VALIDATION" "opencode provider '$provider' not supported (known: ${!OPENCODE_PROVIDER_VAR[*]})"
  require_root
  if [[ -z "$profile" ]]; then
    step "Writing ${var} to /etc/5dive/connectors/${TYPE_API_FILE[opencode]}"
    printf '%s' "$api_key" | write_default_connector "${TYPE_API_FILE[opencode]}" "$var"
  else
    valid_profile_name "$profile" \
      || fail "$E_VALIDATION" "invalid --auth-profile (lowercase letters/digits/_-, start letter, <=32 chars)"
    ensure_profile_dir "$profile" >/dev/null
    step "Writing ${var} to auth profile '${profile}'"
    printf '%s' "$api_key" | profile_set_var "$profile" "$var"
  fi
}

# codex_provider_var <provider> — the env var Codex reads a third-party
# provider's key from (CODEX_PROVIDER_VAR). Non-zero + empty for a provider
# Codex has no route for. DIVE-7417.
codex_provider_var() {
  local var="${CODEX_PROVIDER_VAR[${1:-}]:-}"
  [[ -n "$var" ]] || return 1
  echo "$var"
}

# codex_apply_provider_key <provider> <api_key> [profile] — write the key into
# the codex connector (openai.env, which every seat's unit loads) or the auth
# profile's combined.env. Only seats whose config.toml names the provider read
# the variable; an OpenAI-key or ChatGPT seat ignores it. DIVE-7417.
codex_apply_provider_key() {
  local provider="$1" api_key="$2" profile="${3:-}"
  local var
  var=$(codex_provider_var "$provider") \
    || fail "$E_VALIDATION" "codex provider '$provider' not supported (known: ${!CODEX_PROVIDER_VAR[*]})"
  require_root
  if [[ -z "$profile" ]]; then
    step "Writing ${var} to /etc/5dive/connectors/${TYPE_API_FILE[codex]}"
    printf '%s' "$api_key" | write_default_connector "${TYPE_API_FILE[codex]}" "$var"
  else
    valid_profile_name "$profile" \
      || fail "$E_VALIDATION" "invalid --auth-profile (lowercase letters/digits/_-, start letter, <=32 chars)"
    ensure_profile_dir "$profile" >/dev/null
    step "Writing ${var} to auth profile '${profile}'"
    printf '%s' "$api_key" | profile_set_var "$profile" "$var"
  fi
}

# DIVE-9656: codex_apply_account_provider <provider> <api_key> <profile> [model]
# — Codex on a third-party key, for every Codex seat on an account. The key goes
# to FIVEDIVE_CODEX_API_KEY in combined.env, which systemd loads into each seat
# on the account; beside it, the route as four plain values 5dive-agent-start
# writes into the seat's config.toml at every start (included_ai_codex_apply):
# FIVEDIVE_CODEX_PROVIDER, _BASE_URL, _KEY_VAR and _MODEL. The model is --model,
# else the one the account already has, else codex_included_model. The key is
# never in config.toml or on argv. NOT the provider's own variable
# (CODEX_PROVIDER_VAR, OPENROUTER_API_KEY): that one is how account_types_authed
# recognises a pi login, so the box's included AI would turn up as a pi account
# in every hire picker.
codex_apply_account_provider() {
  local provider="$1" api_key="$2" profile="$3" model="${4:-}" var=FIVEDIVE_CODEX_API_KEY url
  codex_provider_var "$provider" >/dev/null \
    || fail "$E_VALIDATION" "codex provider '$provider' not supported (known: ${!CODEX_PROVIDER_VAR[*]})"
  url="${CODEX_PROVIDER_BASEURL[$provider]:-}"
  require_root
  valid_profile_name "$profile" \
    || fail "$E_VALIDATION" "invalid --auth-profile (lowercase letters/digits/_-, start letter, <=32 chars)"
  [[ -n "$model" ]] || model=$(profile_env_value "$profile" FIVEDIVE_CODEX_MODEL)
  [[ -n "$model" ]] || model=$(codex_included_model)
  valid_model "$model" \
    || fail "$E_VALIDATION" "invalid model '$model' (allowed chars: letters/digits/._:/-)"
  [[ "$model" == */* ]] \
    || fail "$E_VALIDATION" "'$model' is not a $provider model id — pass the provider's id (e.g. $(codex_included_model))"
  ensure_profile_dir "$profile" >/dev/null
  step "Writing ${var} and the Codex route ($provider, $model) to auth profile '${profile}'"
  printf '%s' "$api_key"  | profile_set_var "$profile" "$var"
  printf '%s' "$provider" | profile_set_var "$profile" FIVEDIVE_CODEX_PROVIDER
  printf '%s' "$url"      | profile_set_var "$profile" FIVEDIVE_CODEX_BASE_URL
  printf '%s' "$var"      | profile_set_var "$profile" FIVEDIVE_CODEX_KEY_VAR
  printf '%s' "$model"    | profile_set_var "$profile" FIVEDIVE_CODEX_MODEL
}

# codex_drop_account_provider <profile> — the account's Codex route and its
# key off (an OpenAI key now carries its Codex seats).
codex_drop_account_provider() {
  local v
  for v in FIVEDIVE_CODEX_PROVIDER FIVEDIVE_CODEX_BASE_URL FIVEDIVE_CODEX_KEY_VAR FIVEDIVE_CODEX_MODEL FIVEDIVE_CODEX_API_KEY; do
    profile_unset_var "$1" "$v"
  done
}

# DIVE-9633: codex_apply_openai_key <api_key> <profile> — the owner's OpenAI API
# key as the account's Codex login. Codex reads a key from $CODEX_HOME/auth.json
# (auth_mode "apikey", what `codex login --with-api-key` writes), not from
# OPENAI_API_KEY in its environment: a seat with only the variable sat on Codex's
# sign-in menu. Every seat on the account seeds its ~/.codex/auth.json from this
# file at start. Codex's own writer first, as the claude user like every login,
# the key on stdin; when Codex is missing or wrote something else, the same
# two-field JSON directly. Never on argv.
_codex_auth_is_key() { # <auth.json> <key> — rc 0 when the file is exactly that key login
  local got
  got=$(jq -r 'select(.auth_mode == "apikey" and ((.tokens.refresh_token // "") == "")) | .OPENAI_API_KEY // empty' "$1" 2>/dev/null) || return 1
  [[ -n "$got" && "$got" == "$2" ]]
}
codex_apply_openai_key() {
  local api_key="$1" profile="$2" dir f tmp bin="${TYPE_BIN[codex]:-}"
  require_root
  valid_profile_name "$profile" \
    || fail "$E_VALIDATION" "invalid --auth-profile (lowercase letters/digits/_-, start letter, <=32 chars)"
  ensure_profile_dir "$profile" >/dev/null
  dir=$(profile_type_dir "$profile" codex)
  # profile_type_dir's chowned install is best-effort (no claude user, it does
  # nothing); the key still needs its directory before Codex or mktemp write.
  [[ -d "$dir" ]] || mkdir -p -m 2750 "$dir" || fail "$E_GENERIC" "could not create ${dir}"
  f="${dir}/auth.json"
  step "Saving the OpenAI key as the Codex login of account '${profile}'"
  if [[ -n "$bin" && -x "$bin" ]]; then
    printf '%s' "$api_key" | sudo -u claude -i env CODEX_HOME="$dir" "$bin" login --with-api-key >/dev/null 2>&1 || true
  fi
  if ! _codex_auth_is_key "$f" "$api_key"; then
    tmp=$(mktemp "${dir}/.auth.XXXXXX") || fail "$E_GENERIC" "could not write ${f}"
    if ! printf '%s' "$api_key" | jq -Rs '{auth_mode: "apikey", OPENAI_API_KEY: .}' > "$tmp"; then
      rm -f "$tmp"; fail "$E_GENERIC" "could not write ${f}"
    fi
    chown claude:claude "$tmp" 2>/dev/null || true
    chmod 600 "$tmp"
    mv -f "$tmp" "$f"
  fi
  _codex_auth_is_key "$f" "$api_key" || fail "$E_GENERIC" "the OpenAI key did not land in ${f}"
}

# OpenCode persists its default as provider_id/model_id. Keep the small merge
# primitive separate so the preservation contract can be unit-tested without a
# real agent user or /home write.
_opencode_merge_model_config() {
  local model_id="$1"
  jq --arg m "$model_id" '.model=$m'
}

# opencode_catalog <provider-var> <api-key> — list the models OpenCode can
# actually resolve for the authenticated provider (openrouter/openai), one
# `provider/model_id` per line. OpenCode only enumerates providers whose
# credential is present in the environment, so the key must be injected; the
# catalog itself comes from models.dev (no completion is charged — this is a
# metadata read). HOME is thrown away so a root create can't pollute a real
# home. OPENCODE_BIN overrides the binary for unit tests. Returns non-zero (and
# emits nothing) when the binary is missing or enumeration fails offline.
opencode_catalog() {
  local var="$1" key="$2"
  # DIVE-2075: TYPE_BIN first, PATH only as a fallback. `command -v opencode`
  # resolves on the CALLER's PATH (root, usually) — a stray copy there would have
  # us validate --model against a different binary's catalog than the one the
  # agent unit actually runs (which uses TYPE_BIN's path directly).
  local ocbin="${OPENCODE_BIN:-${TYPE_BIN[opencode]:-}}"
  [[ -x "$ocbin" ]] || ocbin="$(command -v opencode 2>/dev/null || true)"
  [[ -n "$ocbin" && -x "$ocbin" ]] || return 1
  local h; h=$(mktemp -d) || return 1
  HOME="$h" env "${var}=${key}" "$ocbin" models 2>/dev/null; local rc=$?
  rm -rf "$h"
  return "$rc"
}

# opencode_validate_model_or_fail <provider> <model_id> <api-key> — reject a
# --model that OpenCode's catalog does not carry. DIVE-1395: OpenCode silently
# ignores an unresolvable pinned model and falls back to an unrelated default
# (e.g. an image model that returns "No endpoints found that support tool use"),
# so a create-time typo/stale-slug produced an agent that could not run tools.
# Best-effort and fail-OPEN: validation only bites when we can actually
# enumerate (key present + catalog reachable + non-empty). A models.dev outage,
# a missing key, or catalog lag skips the check so create is never blocked on a
# transient — we only hard-fail on a slug we positively know is absent.
opencode_validate_model_or_fail() {
  local provider="$1" model_id="$2" api_key="${3:-}"
  [[ -n "$api_key" ]] || return 0
  local var; var=$(opencode_provider_var "$provider") || return 0
  local catalog; catalog=$(opencode_catalog "$var" "$api_key") || return 0
  [[ -n "$catalog" ]] || return 0
  grep -qxF "$model_id" <<<"$catalog" && return 0
  local sugg; sugg=$(grep -F "${model_id%/*}/" <<<"$catalog" | head -5 \
    | awk 'NR>1{printf ", "}{printf "%s", $0}') || sugg=""
  fail "$E_VALIDATION" "opencode has no model '$model_id' for provider '$provider'.${sugg:+ Close matches: $sugg.} Run 'opencode models'"
}

# opencode_apply_model_default <agent-name> <provider> <model> [api-key] — pin
# the new agent's default in ~/.config/opencode/opencode.json. The create CLI
# accepts provider and model separately, while OpenCode requires
# provider_id/model_id; tolerate an already-prefixed model as well. When the
# provider api-key is supplied (DIVE-1395) the slug is validated against
# OpenCode's live catalog first, so an unresolvable model fails create loudly
# instead of degrading the agent to a non-tool default. Idempotent and
# merge-safe: only the model key is overwritten. DIVE-1206.
opencode_apply_model_default() {
  local name="$1" provider="$2" model="$3" api_key="${4:-}"
  local home="/home/agent-${name}" dir sf model_id cur='{}' tmp
  dir="${home}/.config/opencode"; sf="${dir}/opencode.json"
  if [[ "$model" == "$provider/"* ]]; then
    model_id="$model"
  else
    model_id="${provider}/${model}"
  fi
  opencode_validate_model_or_fail "$provider" "$model_id" "$api_key"
  install -d -m 700 -o "agent-${name}" -g "agent-${name}" \
    "${home}/.config" "$dir" 2>/dev/null \
    || { warn "opencode model-pin: could not create $dir (skipping --model default)"; return 0; }
  [[ -s "$sf" ]] && cur=$(cat "$sf" 2>/dev/null) && jq -e . >/dev/null 2>&1 <<<"$cur" || cur='{}'
  tmp=$(mktemp --tmpdir="$dir" opencode.XXXXXX) \
    || { warn "opencode model-pin: mktemp failed"; return 0; }
  if _opencode_merge_model_config "$model_id" <<<"$cur" >"$tmp"; then
    chmod 600 "$tmp"; chown "agent-${name}:agent-${name}" "$tmp" 2>/dev/null || true
    mv -f "$tmp" "$sf"
    step "Pinned opencode default model for agent-${name}: ${model_id}"
  else
    rm -f "$tmp"; warn "opencode model-pin: jq merge failed (skipping --model default)"
  fi
}

# pi_catalog <provider> <env-var> <api-key> — emit pi's model ids for <provider>,
# one per line, exact-matchable. pi has no `models` subcommand; `--list-models`
# prints a whitespace table (provider / model / context / …) of the AUTHED
# providers only, so the key must be injected. We keep the rows whose provider
# column equals <provider> and print the model column with pi's leading "~"
# alias marker stripped (e.g. "~google/gemini-flash-latest" -> the printed slug),
# which naturally drops the header and the "No models available" line. The model
# ids carry no spaces, so awk's default field split is safe. HOME is thrown away
# so a root create can't pollute a real home. PI_BIN overrides the binary for
# unit tests. Non-zero (and empty) when the binary is missing or enumeration
# fails offline — the caller fails OPEN on that. DIVE-1402.
pi_catalog() {
  local provider="$1" var="$2" key="$3"
  # DIVE-2075: TYPE_BIN first, PATH only as a fallback — see opencode_catalog.
  local pibin="${PI_BIN:-${TYPE_BIN[pi]:-}}"
  [[ -x "$pibin" ]] || pibin="$(command -v pi 2>/dev/null || true)"
  [[ -n "$pibin" && -x "$pibin" ]] || return 1
  local h; h=$(mktemp -d) || return 1
  HOME="$h" env "${var}=${key}" "$pibin" --list-models 2>/dev/null \
    | awk -v p="$provider" '$1==p { sub(/^~/, "", $2); print $2 }'
  local rc=${PIPESTATUS[0]}
  rm -rf "$h"
  return "$rc"
}

# pi_validate_model_or_fail <provider> <model> <api-key> — reject a --model that
# pi's registry does not carry for <provider>. DIVE-1402 (pi twin of DIVE-1395):
# pi_apply_model_default pinned any slug into settings.json blindly, so a stale
# or misspelled model (e.g. the reported `google/gemini-2.0-flash-lite-001`,
# which pi lacks — it carries `google/gemini-2.5-flash-lite`) left the agent
# booting without the intended model. Best-effort and fail-OPEN: it only bites
# when we can actually enumerate (key present + catalog reachable + non-empty),
# so a missing key or an offline `pi --list-models` never blocks create. pi
# accepts a "<slug>:<thinking>" suffix, so we compare on the slug alone.
pi_validate_model_or_fail() {
  local provider="$1" model="$2" api_key="${3:-}"
  [[ -n "$api_key" ]] || return 0
  local var; var=$(pi_provider_var "$provider") || return 0
  local slug="${model%%:*}"
  local catalog; catalog=$(pi_catalog "$provider" "$var" "$api_key") || return 0
  [[ -n "$catalog" ]] || return 0
  grep -qxF "$slug" <<<"$catalog" && return 0
  local sugg; sugg=$(grep -F "${slug%%/*}/" <<<"$catalog" | head -5 \
    | awk 'NR>1{printf ", "}{printf "%s", $0}') || sugg=""
  fail "$E_VALIDATION" "pi has no model '$slug' for provider '$provider'.${sugg:+ Close matches: $sugg.} Run 'pi --list-models $provider'"
}

# pi_apply_model_default <agent-name> <provider> <model> [api-key] — pin a pi
# agent's default provider+model by merging {defaultProvider,defaultModel} into
# its ~/.pi/agent/settings.json. pi reads these at startup, so the agent boots
# onto the chosen model with no interactive /model step (pi has no PI_MODEL env
# var, so this is the only launch-time model-pin surface). When the provider
# api-key is supplied (DIVE-1402) the slug is validated against pi's live
# registry first, so an unresolvable model fails create loudly instead of
# pinning a dead default. Idempotent: preserves any other settings keys,
# overwrites only the two model fields. Runs as root at create time (owns the
# write to the agent user's home); file ends up owned by agent-<name> at 0600
# like pi's own settings writes. DIVE-1205.
pi_apply_model_default() {
  local name="$1" provider="$2" model="$3" api_key="${4:-}"
  pi_validate_model_or_fail "$provider" "$model" "$api_key"
  local home="/home/agent-${name}" dir sf
  dir="${home}/.pi/agent"; sf="${dir}/settings.json"
  install -d -m 700 -o "agent-${name}" -g "agent-${name}" \
    "${home}/.pi" "$dir" 2>/dev/null \
    || { warn "pi model-pin: could not create $dir (skipping --model default)"; return 0; }
  local cur='{}'
  [[ -s "$sf" ]] && cur=$(cat "$sf" 2>/dev/null) && jq -e . >/dev/null 2>&1 <<<"$cur" || cur='{}'
  local tmp
  tmp=$(mktemp --tmpdir="$dir" settings.XXXXXX) || { warn "pi model-pin: mktemp failed"; return 0; }
  if jq --arg p "$provider" --arg m "$model" \
       '.defaultProvider=$p | .defaultModel=$m' <<<"$cur" >"$tmp"; then
    chmod 600 "$tmp"; chown "agent-${name}:agent-${name}" "$tmp" 2>/dev/null || true
    mv -f "$tmp" "$sf"
    step "Pinned pi default model for agent-${name}: ${provider}/${model}"
  else
    rm -f "$tmp"; warn "pi model-pin: jq merge failed (skipping --model default)"
  fi
}

# cmd_auth_set — API-key path that bypasses the browser/OAuth flow. Some
# users prefer pasting a key; also the only option for ANTHROPIC_API_KEY /
# Vertex / Bedrock style auth where there's no device-code flow.
#
# Usage:
#   5dive agent auth set <type> --api-key=<key> [--auth-profile=<name>]
#   echo -n "<key>" | 5dive agent auth set <type> --api-key=- [--auth-profile=<name>]
#
# The "-" sentinel reads the key from stdin — use that from the API layer
# so the key never touches process argv (and thus never shows up in `ps`).
cmd_auth_set() {
  local type="" api_key="" profile="" byo_provider="" base_url="" byo_model=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --api-key=*)       api_key="${1#--api-key=}" ;;
      --auth-profile=*)  profile="${1#--auth-profile=}" ;;
      --provider=*)      byo_provider="${1#--provider=}" ;;
      # DIVE-2809: the create path's --base-url/--model reach auth set too, so a
      # key rotation on a custom-endpoint profile has a way to RESTATE the
      # endpoint instead of losing it to the catalog. Without these two flags the
      # guard in _apply_byo_claude would be a wall with no door.
      --base-url=*)      base_url="${1#--base-url=}" ;;
      --model=*)         byo_model="${1#--model=}" ;;
      -*)                fail "$E_USAGE" "unknown flag: $1" ;;
      *)                 [[ -z "$type" ]] && type="$1" || fail "$E_USAGE" "extra arg: $1" ;;
    esac
    shift
  done
  [[ -n "$type" ]] || fail "$E_USAGE" "usage: 5dive agent auth set <type> --api-key=<key> [--auth-profile=<name>] [--provider=<id>] [--base-url=<url>] [--model=<slug>]"
  is_known_type "$type" || fail "$E_NOT_FOUND" "unknown type: $type"
  # DIVE-2809: both new flags only mean anything on the BYO branch below, which
  # is entered by --provider. Refuse rather than accept-and-ignore: an operator
  # who passes --base-url without --provider is asking for exactly the endpoint
  # pin this row exists to protect, and silently dropping it is the same class
  # of bug. `pi` and `opencode` also take --provider but return from their own
  # branches ABOVE the BYO block, so a flag they do not read would be accepted
  # and dropped there — hence the type check as well as the --provider one.
  if [[ -n "$base_url" ]]; then
    [[ -n "$byo_provider" ]] \
      || fail "$E_USAGE" "--base-url requires --provider=<id> (it configures a claude BYO endpoint; see 'agent create --base-url')"
    [[ "$type" == "claude" ]] \
      || fail "$E_VALIDATION" "--base-url is only supported for claude (got: $type — hermes/openclaw carry their own provider URL tables)"
  fi
  if [[ -n "$byo_model" ]]; then
    [[ -n "$byo_provider" ]] \
      || fail "$E_USAGE" "--model requires --provider=<id> (per-tier model ids are BYO-provider state)"
    # DIVE-9656: and codex, on an account's OpenRouter route (the model its
    # Codex seats run).
    [[ "$type" == "claude" || "$type" == "hermes" || "$type" == "openclaw" || "$type" == "codex" ]] \
      || fail "$E_VALIDATION" "--model is only supported for claude/hermes/openclaw/codex (got: $type)"
  fi
  [[ -n "$api_key" ]] || fail "$E_USAGE" "--api-key=<key> required (use --api-key=- to read from stdin)"

  if [[ "$api_key" == "-" ]]; then
    [[ -t 0 ]] && fail "$E_USAGE" "--api-key=- expects the key on stdin, stdin is a TTY"
    api_key=$(cat)
  fi
  valid_api_key "$api_key" \
    || fail "$E_VALIDATION" "api key looks wrong (expected >=10 printable non-space chars)"

  # pi path: multi-provider, API-key only (no OAuth). --provider selects which
  # vendor's key this is (default anthropic); the key is injected as pi's native
  # per-provider env var. Distinct from the hermes/openclaw/claude BYO block
  # below (which writes native auth.json/endpoint overrides) — pi just needs the
  # env var. DIVE-1200.
  if [[ "$type" == "pi" ]]; then
    local pi_provider="${byo_provider:-anthropic}"
    pi_apply_provider_key "$pi_provider" "$api_key" "$profile"
    # Reload the key into any running agents that consume it (mirrors the BYO
    # block's restart, and restart_profile_agents' DIVE-383 boot-cred lesson).
    local _affected _agent
    if [[ -n "$profile" ]]; then
      _affected=$(registry_read | jq -r --arg p "$profile" \
        '.agents | to_entries[] | select(.value.authProfile == $p and .value.type == "pi") | .key')
    else
      _affected=$(registry_read | jq -r \
        '.agents | to_entries[] | select((.value.authProfile // "") == "" and .value.type == "pi") | .key')
    fi
    while IFS= read -r _agent; do
      [[ -n "$_agent" ]] || continue
      step "Restarting 5dive-agent@${_agent}.service"
      systemctl restart "5dive-agent@${_agent}.service" >&2 2>&1 \
        || warn "restart of agent '$_agent' failed — check journalctl -u 5dive-agent@${_agent}"
    done <<<"$_affected"
    ok "api key stored for pi/${pi_provider}${profile:+ (profile=$profile)}" \
       '{type:$t, provider:$pr, profile:$p}' \
       --arg t "pi" --arg pr "$pi_provider" --arg p "${profile:-}"
    return
  fi

  # DIVE-9633: an OpenAI key for Codex on an account is the account's Codex
  # login (auth.json), not OPENAI_API_KEY in combined.env, which Codex never
  # reads for sign-in. `--provider=openai` names the same thing. The shared
  # login (no account) keeps its connector write.
  [[ "$type" == codex && "$byo_provider" == openai ]] && byo_provider=""
  # DIVE-9656: Codex on an account's third-party key (the box's seeded
  # OpenRouter account: its included AI). The account carries the route, so
  # every Codex seat bound to it runs there from its first turn and follows a
  # move of the account; see codex_apply_account_provider.
  if [[ "$type" == codex && -n "$byo_provider" ]] && codex_provider_var "$byo_provider" >/dev/null; then
    [[ -n "$profile" ]] \
      || fail "$E_USAGE" "codex on --provider=$byo_provider needs an account (--auth-profile=<name>); a single agent takes it at create: agent create --type=codex --provider=$byo_provider"
    codex_apply_account_provider "$byo_provider" "$api_key" "$profile" "$byo_model"
    local _cx _parked
    while IFS=$'\t' read -r _cx _parked; do
      [[ -n "$_cx" ]] || continue
      [[ "$_parked" == stopped ]] && continue
      step "Restarting 5dive-agent@${_cx}.service"
      systemctl restart "5dive-agent@${_cx}.service" >&2 2>&1 \
        || warn "restart of agent '$_cx' failed — check journalctl -u 5dive-agent@${_cx}"
    done < <(registry_read | jq -r --arg p "$profile" \
      '.agents // {} | to_entries[] | select(.value.authProfile == $p and .value.type == "codex")
       | [.key, ((.value.desiredState // "") | tostring)] | @tsv')
    ok "api key stored for codex/$byo_provider (profile=$profile, model $(profile_env_value "$profile" FIVEDIVE_CODEX_MODEL))" \
       '{type:$t, provider:$pr, profile:$p, model:$m}' \
       --arg t "codex" --arg pr "$byo_provider" --arg p "$profile" \
       --arg m "$(profile_env_value "$profile" FIVEDIVE_CODEX_MODEL)"
    return
  fi
  if [[ "$type" == codex && -n "$profile" && -z "$byo_provider" ]]; then
    codex_apply_openai_key "$api_key" "$profile"
    # DIVE-9656: the key replaces an OpenRouter route the account had.
    codex_drop_account_provider "$profile"
    normalize_profile_seed_perms "$profile"
    # Reload it into the codex seats on the account (a parked one keeps its
    # park: `systemctl restart` would start it, DIVE-4399).
    local _cx _parked
    while IFS=$'\t' read -r _cx _parked; do
      [[ -n "$_cx" ]] || continue
      [[ "$_parked" == stopped ]] && continue
      step "Restarting 5dive-agent@${_cx}.service"
      systemctl restart "5dive-agent@${_cx}.service" >&2 2>&1 \
        || warn "restart of agent '$_cx' failed — check journalctl -u 5dive-agent@${_cx}"
    done < <(registry_read | jq -r --arg p "$profile" \
      '.agents // {} | to_entries[] | select(.value.authProfile == $p and .value.type == "codex")
       | [.key, ((.value.desiredState // "") | tostring)] | @tsv')
    ok "OpenAI key stored for codex (profile=$profile)" \
       '{type:$t, provider:$pr, profile:$p}' \
       --arg t "codex" --arg pr "openai" --arg p "$profile"
    return
  fi

  # OpenCode is multi-provider. Its supported providers use native environment
  # variables, so select the target from --provider instead of forcing every key
  # into OPENAI_API_KEY. With no flag, retain the legacy OpenAI default.
  if [[ "$type" == "opencode" ]]; then
    local opencode_provider="${byo_provider:-openai}"
    opencode_apply_provider_key "$opencode_provider" "$api_key" "$profile"
    ok "api key stored for opencode/${opencode_provider}${profile:+ (profile=$profile)}" \
       '{type:$t, provider:$pr, profile:$p}' \
       --arg t "opencode" --arg pr "$opencode_provider" --arg p "${profile:-}"
    return
  fi

  # BYO path for hermes/openclaw: --provider=<canonical> picks which vendor's
  # api-key this is. Routes through apply_byo_provider, which writes into the
  # agent CLI's native state dir (hermes auth.json / openclaw auth-profiles.json)
  # rather than the env-var-style anthropic.env path the claude family uses.
  if [[ -n "$byo_provider" ]]; then
    [[ "$type" == "hermes" || "$type" == "openclaw" || "$type" == "claude" ]] \
      || fail "$E_VALIDATION" "--provider only supported for hermes/openclaw/claude (got: $type — drop --provider for env-var-style types)"
    # claude BYO writes the endpoint+model overrides into the profile's
    # combined.env, so it needs a profile (see _apply_byo_claude).
    [[ "$type" == "claude" && -z "$profile" ]] \
      && fail "$E_USAGE" "claude BYO (--provider) requires --auth-profile=<name> (custom-provider creds are profile-scoped)"
    require_root
    if [[ -n "$profile" ]]; then
      valid_profile_name "$profile" \
        || fail "$E_VALIDATION" "invalid --auth-profile (lowercase letters/digits/_-, start letter, <=32 chars)"
      ensure_profile_dir "$profile" >/dev/null
      # hermes/openclaw seed a per-type credential dir; claude stores its
      # override env vars directly in combined.env, so skip that step for it.
      [[ "$type" == "claude" ]] || profile_type_dir "$profile" "$type" >/dev/null
    fi
    apply_byo_provider "$type" "$byo_provider" "$api_key" "$profile" "$byo_model" "$base_url"

    # Restart any running agents that consume this credential so the new
    # provider takes effect immediately. Without this, hermes/openclaw
    # gateways stay on the stale model.provider cached in memory at
    # startup (see 5dive-agent-start.sh's gateway-restart leg) and the
    # operator has to know to manually `agent restart` after every BYO
    # key swap. Match cmd_account_rename's restart loop semantics.
    local _affected
    if [[ -n "$profile" ]]; then
      _affected=$(registry_read | jq -r --arg p "$profile" \
        '.agents | to_entries[] | select(.value.authProfile == $p) | .key')
    else
      _affected=$(registry_read | jq -r \
        '.agents | to_entries[] | select((.value.authProfile // "") == "") | .key')
    fi
    local _agent
    while IFS= read -r _agent; do
      [[ -n "$_agent" ]] || continue
      # DIVE-3442: a rotated openclaw key reaches the seat only if something
      # copies it in. The boot seed cannot — /home/claude/.openclaw is 0700 and a
      # standard-isolation seat has no sudo — so the restart below would bounce
      # the gateway onto the SAME stale credential and report success. We are
      # root here (require_root above); push it in before the bounce.
      # The affected list is selected by auth-profile, not by type, so a
      # no-profile rotation sweeps in every unprofiled seat on the box — check
      # the seat's OWN registered type before writing openclaw paths into it.
      if [[ "$type" == "openclaw" ]] && declare -F seed_openclaw_state_into_seat >/dev/null 2>&1 \
         && [[ "$(registry_read | jq -r --arg n "$_agent" '.agents[$n].type // ""')" == "openclaw" ]]; then
        seed_openclaw_state_into_seat "$_agent" "$profile"
        # DIVE-7102: openclaw 2026.8.1+ keeps the key where the seed above never
        # looks; write it into the seat's own store (see the helper).
        ! declare -F paste_openclaw_key_into_seat >/dev/null 2>&1 \
          || paste_openclaw_key_into_seat "$_agent" "$(resolve_native_provider openclaw "$byo_provider")" "$api_key"
      fi
      step "Restarting 5dive-agent@${_agent}.service"
      systemctl restart "5dive-agent@${_agent}.service" >&2 2>&1 \
        || warn "restart of agent '$_agent' failed — check journalctl -u 5dive-agent@${_agent}"
    done <<<"$_affected"

    ok "api key stored for $type/$byo_provider${profile:+ (profile=$profile)}" \
       '{type:$t, provider:$pr, profile:$p}' \
       --arg t "$type" --arg pr "$byo_provider" --arg p "${profile:-}"
    return
  fi

  # Env-var-style path (claude/codex/opencode). hermes/openclaw fall
  # off the bottom because they're not in TYPE_API_FILE — by design: their
  # credentials live in native state dirs, not env files. Pass --provider
  # to route those through apply_byo_provider above.
  # Both defaults are load-bearing, not defensive padding: TYPE_API_VAR/TYPE_API_FILE
  # are SPARSE BY DESIGN (see their comments), so under `set -u` a bare read here
  # crashed with an unbound-variable error naming the ARRAY — one line before the
  # graceful `fail` below that names the TYPE and even names hermes/openclaw.
  # Absence is the signal this path is built to handle; let it reach its own guard.
  # DIVE-2076.
  local var="${TYPE_API_VAR[$type]:-}" fname="${TYPE_API_FILE[$type]:-}"
  case "$type" in
    claude)
      # Any OAuth version digit: Claude Code 2.1.332 added sk-ant-oat02- beside
      # oat01-, and the token is minted server-side, so the new prefix reaches
      # boxes whatever Claude Code they run (DIVE-9220).
      if [[ "$api_key" =~ ^sk-ant-oat[0-9][0-9]- ]]; then
        var="CLAUDE_CODE_OAUTH_TOKEN"
      fi ;;
  esac
  [[ -n "$var" && -n "$fname" ]] \
    || fail "$E_GENERIC" "no api-key target configured for type '$type' (hermes/openclaw require --provider=<id>)"

  require_root
  if [[ -z "$profile" ]]; then
    step "Writing ${var} to /etc/5dive/connectors/${fname}"
    printf '%s' "$api_key" | write_default_connector "$fname" "$var"
  else
    step "Writing ${var} to auth profile '${profile}'"
    printf '%s' "$api_key" | profile_set_var "$profile" "$var"
  fi

  ok "api key stored for $type${profile:+ (profile=$profile)}" \
     '{type:$t, var:$v, profile:$p}' \
     --arg t "$type" --arg v "$var" --arg p "${profile:-}"
}

# _auth_install_if_missing <type> — DIVE-7851. A self-hosted box ships Claude
# Code only, so the app's one line for ChatGPT (`account add chatgpt && agent
# auth login codex ...`) died with "codex not installed" on every fresh box.
# Sign-in now installs a missing runtime first, the way `agent import`/`create`
# (cmd_agent_create) and `agent switch` already do. Installing needs root, so a
# non-root caller is handed to require_root (re-exec under sudo when allowed).
# cmd_install runs in a subshell with prose output on stderr: its own `fail`
# then ends only the subshell, and this command still reports in its own mode.
_auth_install_if_missing() {
  local type="$1" bin="${TYPE_BIN[$1]}"
  [[ -x "$bin" ]] && return 0
  [[ -n "${TYPE_INSTALL[$type]:-}" ]] \
    || fail "$E_NOT_INSTALLED" "$type not installed at $bin, and no installer is configured for it"
  require_root
  step "$type is not installed on this box yet: installing it first (one time)"
  ( JSON_MODE=0; cmd_install "$type" ) >&2 \
    || fail "$E_NOT_INSTALLED" "$type not installed at $bin: installing it failed (see above). Retry with: sudo 5dive agent install $type"
  [[ -x "$bin" ]] || fail "$E_NOT_INSTALLED" "$type not installed at $bin"
}

cmd_auth_login() {
  local type="" profile=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --auth-profile=*) profile="${1#--auth-profile=}" ;;
      -*)               fail "$E_USAGE" "unknown flag: $1" ;;
      *)                [[ -z "$type" ]] && type="$1" || fail "$E_USAGE" "extra arg: $1" ;;
    esac
    shift
  done
  [[ -n "$type" ]] || fail "$E_USAGE" "usage: 5dive agent auth login <type> [--auth-profile=<name>]"
  is_known_type "$type" || fail "$E_NOT_FOUND" "unknown type: $type"
  local bin="${TYPE_BIN[$type]}"
  _auth_install_if_missing "$type"
  if [[ -n "$profile" ]]; then
    valid_profile_name "$profile" \
      || fail "$E_VALIDATION" "invalid --auth-profile (lowercase letters/digits/_-, start letter, <=32 chars)"
    require_root
    ensure_profile_dir "$profile" >/dev/null
    profile_type_dir "$profile" "$type" >/dev/null
  fi
  # `auth login` is a TTY handoff (exec replaces this process), so JSON output
  # is not meaningful here. We proceed regardless of JSON_MODE — the caller
  # gets whatever the underlying login tool emits, plus the process exit code.
  # For non-TTY / dashboard flows, use `auth start|poll|submit|cancel` instead.
  echo "Launching '$type' interactive login as user 'claude'${profile:+ (profile=$profile)}..." >&2

  # When profile is set, redirect the type's state-root env var so the
  # interactive login lands in the per-profile dir — same plumbing the
  # device-code flow uses (profile_type_env). Empty when no profile, in
  # which case the legacy shared /home/claude/.<type> remains the target.
  local extra_env=""
  if [[ -n "$profile" ]]; then
    extra_env=$(profile_type_env "$profile" "$type") \
      || fail "$E_GENERIC" "profile_type_env: no plumbing for type '$type'"
  fi

  case "$type" in
    claude)
      # claude setup-token only displays the token on stdout — it doesn't
      # write anywhere on disk. Without capture, the wrapper has no way to
      # promote the token into combined.env (profile case) or anthropic.env
      # (default case), so `5dive account show` reports types=- even after
      # a successful login. Use `script(1)` to tee stdout to a log file
      # while keeping the interactive TTY working, then post-process with
      # extract_claude_token (shared with the device-code flow).
      #
      # CLAUDE_CONFIG_DIR (passed via $extra_env when profile is set)
      # overrides claude's default ~/.claude location for config; the
      # token itself isn't persisted by claude anywhere — only printed.
      require_root
      local log rc=0
      log=$(sudo -u claude mktemp /tmp/5dive-claude-login.XXXXXX.log)
      # DIVE-3811: the pty output is piped through _redact_oauth_stream so the
      # printed token never reaches the operator's terminal (or anything
      # recording it). Two consequences of the pipe, both handled here:
      #   * `script` takes the child pty's window size from its own stdout, and
      #     a pipe has none — the child would get 0x0 and render its prompt into
      #     a zero-column terminal. `stty` inside the -c payload sets the pty to
      #     the real terminal's dimensions before setup-token starts.
      #   * `set -euo pipefail` is on. `|| rc=$?` is what keeps a cancelled
      #     login from killing the shell (as before the pipe), and under
      #     pipefail the status it catches is `script`'s whenever the filter
      #     itself succeeded — which is the only case where rc is read.
      local cols rows
      cols=$(tput cols 2>/dev/null || echo 100); rows=$(tput lines 2>/dev/null || echo 30)
      [[ "$cols" =~ ^[1-9][0-9]*$ ]] || cols=100
      [[ "$rows" =~ ^[1-9][0-9]*$ ]] || rows=30
      sudo -u claude -i env $extra_env "$CLAUDE_FULL_SIGN_IN_LINK_ENV" \
        script -fq -c "stty cols $cols rows $rows >/dev/null 2>&1; $bin setup-token" "$log" \
        | _redact_oauth_stream || rc=$?
      local tok=""
      tok=$(extract_claude_token "$log" 2>/dev/null || true)
      # Token transited through this file — shred so it doesn't linger.
      sudo -u claude shred -u "$log" 2>/dev/null || sudo -u claude rm -f "$log"
      if [[ -z "$tok" ]]; then
        (( rc != 0 )) \
          && fail "$E_GENERIC" "claude setup-token exited with code $rc"
        fail "$E_GENERIC" "no OAuth token found in setup-token output — login may have been cancelled"
      fi
      if [[ -n "$profile" ]]; then
        step "Writing CLAUDE_CODE_OAUTH_TOKEN to auth profile '${profile}'"
        printf '%s' "$tok" | profile_set_var "$profile" "CLAUDE_CODE_OAUTH_TOKEN"
      else
        step "Writing CLAUDE_CODE_OAUTH_TOKEN to /etc/5dive/connectors/anthropic.env"
        printf '%s' "$tok" | write_default_connector "anthropic.env" "CLAUDE_CODE_OAUTH_TOKEN"
      fi
      # DIVE-383: a fresh token only reaches a running agent on restart.
      restart_profile_agents "$profile"
      ok "claude OAuth token stored${profile:+ (profile=$profile)}" \
         '{type:$t, var:$v, profile:$p}' \
         --arg t "claude" --arg v "CLAUDE_CODE_OAUTH_TOKEN" --arg p "${profile:-}"
      return ;;
    devin)
      # devin signs in via its own browser/device flow and persists
      # ~/.local/share/devin/credentials.toml (the TYPE_AUTH sentinel).
      exec sudo -u claude -i env $extra_env "$bin" auth login ;;
    hermes)
      # hermes signs in to OpenAI via its own device-code flow. Run it
      # interactively so the user can see the URL/code and Ctrl+C cleanly.
      exec sudo -u claude -i env $extra_env "$bin" auth add openai-codex ;;
    openclaw)
      # openclaw runs the same OpenAI /codex/device flow as hermes, but it
      # routes through `models auth login`. openclaw 2026.6.6 renamed the
      # flags (DIVE-297): provider id is now `openai` (was `openai-codex`)
      # and the device method is the boolean `--device-code` (was `--method
      # device-code`); the old form fails "No provider plugins found" before
      # any prompt. --provider + --device-code skip the @clack/prompts pickers,
      # and --set-default applies the provider's default model so no follow-on
      # `models set` is needed. DISPLAY=:0 forces isRemote=false in
      # infra/remote-env.ts so the user-code prints inline (else openclaw
      # redacts it as "[shown on the local device only]").
      # Profile-scoped: extra_env is HOME=<profile_dir>/openclaw, so
      # resolveStateDir lands at $HOME/.openclaw inside the profile dir.
      if [[ -n "$extra_env" ]]; then
        local oc_home
        oc_home=$(profile_type_dir "$profile" "$type")
        install -d -m 2750 -o claude -g claude \
          "${oc_home}/.openclaw" \
          "${oc_home}/.openclaw/agents" \
          "${oc_home}/.openclaw/agents/main" \
          "${oc_home}/.openclaw/agents/main/agent" 2>/dev/null || true
      fi
      exec sudo -u claude -i env DISPLAY=:0 $extra_env "$bin" \
        models auth login --provider openai --device-code --set-default ;;
    codex)
      # codex's plain `login` starts an interactive browser OAuth with a
      # localhost:1455 callback server — broken on a remote/headless box (codex
      # itself prints "On a remote or headless machine? Use codex login
      # --device-auth instead."). --device-auth prints a URL + one-time code and
      # the CLI polls OpenAI itself, so the same flow works over SSH with no
      # local browser — same shape grok/hermes use and the dashboard
      # device-code flow already drives (cmd_auth_start). DIVE-1178.
      # CODEX_HOME (when profiled) overrides /etc/profile.d's default.
      exec sudo -u claude -i env $extra_env bash -lc 'codex login --device-auth' ;;
    antigravity)
      # agy has no `auth login` subcommand — OAuth fires automatically the
      # first time the binary needs a token. Use the interactive TUI
      # (`--prompt-interactive ping`) rather than `--print ping`: print mode
      # caps the OAuth wait at 30s, but the interactive TUI waits indefinitely
      # for the pasted code. Run directly at the terminal here, the user picks
      # "Google OAuth", opens the printed URL, and pastes the authorization
      # code — no 30s race.
      exec sudo -u claude -i env $extra_env bash -lc 'agy --prompt-interactive ping' ;;
    grok)
      # grok has both an interactive UI OAuth (localhost callback, no good
      # for headless VMs) and a dedicated --device-auth flag (URL + 4-dash-4
      # user code, CLI polls). Use --device-auth so the same flow works
      # whether we're invoked from a real TTY or via the tmux+script(1)
      # bridge that powers the dashboard's device-code flow.
      exec sudo -u claude -i env $extra_env bash -lc 'grok login --device-auth' ;;
    opencode) exec sudo -u claude -i bash -lc 'opencode auth login' ;;
  esac
}

# -------- non-TTY device-code flow (dashboard-driven) --------
#
# Lifecycle:
#   start   -> spawn the CLI's device-code login (claude setup-token / codex
#              login --device-auth / ...) in a detached tmux session owned by
#              `claude`, teed through script(1) into login.log so we can grep
#              OAuth URL / one-time code / success markers. Returns a session id.
#   poll    -> report state (pending_url|awaiting_code|ok|expired|error). The
#              dashboard calls this on a timer and displays whatever fields
#              are populated (url + optional code while awaiting_code, error on
#              error).
#   submit  -> claude only: feed the user-pasted callback code into the
#              tmux session. codex/hermes/openclaw don't have a submit
#              step — the CLI polls OpenAI itself and writes its credential
#              file on success, which poll detects via file mtime.
#   cancel  -> kill the tmux session.
#
# Wired for: claude (Anthropic setup-token, url + pasted callback code) and
# codex/hermes/openclaw (OpenAI /codex/device device-auth, url + displayed
# one-time code, no callback paste, mtime-based success detection on each
# CLI's credential file). opencode still falls back to TTY `auth login` or
# `auth set --api-key`.

require_auth_session_root() {
  require_root
  mkdir -p "$AUTH_SESSIONS_DIR"
  chown root:claude "$AUTH_SESSIONS_DIR"
  chmod 2750 "$AUTH_SESSIONS_DIR"
}

# Path to a session's dir, or die if unknown. Session ids are lowercase hex,
# so the regex rejects path traversal attempts cleanly.
auth_session_dir() {
  local sid="$1"
  [[ "$sid" =~ ^[0-9a-f]{16}$ ]] \
    || fail "$E_VALIDATION" "invalid session id"
  local dir="${AUTH_SESSIONS_DIR}/${sid}"
  [[ -d "$dir" ]] \
    || fail "$E_NOT_FOUND" "no such auth session: $sid"
  echo "$dir"
}

# ── session teardown + reaping (DIVE-1884) ──────────────────────────────────
# Every auth session spawns its own tmux SERVER on a private socket
# (<session-dir>/tmux.sock) hosting `script -q -f -c "<cli> login"`. Nothing
# used to clean these up: an abandoned attempt left the login CLI resident
# forever (main found an agy from the previous day still burning ~11min CPU /
# ~178MB RSS on the DIVE-1868 demo box) and the session dir behind with it.
# `kill-session` alone isn't enough — the server outlives its last session, so
# kill the server too and then confirm the PTY child is actually gone.
#
# How long a session may sit in a NON-terminal state before the reaper expires
# it, and how long a TERMINAL session's dir is kept for the dashboard to read
# back. Both overridable for tests / operators.
AUTH_SESSION_MAX_AGE_SECS="${FIVE_AUTH_SESSION_MAX_AGE:-1800}"
AUTH_SESSION_TTL_SECS="${FIVE_AUTH_SESSION_TTL:-86400}"
# How long `poll` waits for a device URL before failing loud with the pane tail.
#
# MEASURED, not guessed (agy 1.1.7, pristine HOME, same spawn shape as below):
# first paint + login-method menu at T+2s, OAuth URL at T+4s. 300s is ~75x the
# healthy path. The asymmetry is deliberate — too SHORT converts a slow-but-
# working auth into a hard provisioning failure, i.e. a regression created by
# this fix, while too LONG merely delays a report that used to never come at
# all. Don't tighten this per type without measuring that type first.
AUTH_URL_TIMEOUT_SECS="${FIVE_AUTH_URL_TIMEOUT:-300}"

# A pid and its descendants, parents first. EXACT pids only — we never
# `kill -<pgid>`; a stray group-kill on this host once took prod down for 19
# minutes, and the tmux server shares its group with things we don't own.
auth_pid_tree() {
  local pid="$1" kid
  [[ "$pid" =~ ^[0-9]+$ ]] && (( pid > 1 )) || return 0
  kill -0 "$pid" 2>/dev/null || return 0
  echo "$pid"
  for kid in $(ps -o pid= --ppid "$pid" 2>/dev/null); do
    auth_pid_tree "$kid"
  done
}

# TERM the tree leaves-first (so children aren't reparented mid-teardown),
# give it a moment, then KILL whatever ignored it.
auth_kill_pid_tree() {
  local root="$1" pids=() i
  mapfile -t pids < <(auth_pid_tree "$root")
  (( ${#pids[@]} )) || return 0
  for (( i=${#pids[@]}-1; i>=0; i-- )); do kill -TERM "${pids[i]}" 2>/dev/null || true; done
  local waited=0
  while (( waited < 3 )); do
    kill -0 "$root" 2>/dev/null || return 0
    sleep 1; waited=$(( waited + 1 ))
  done
  for (( i=${#pids[@]}-1; i>=0; i-- )); do kill -KILL "${pids[i]}" 2>/dev/null || true; done
}

# Tear a session's tmux server down and make sure nothing survives it.
# Idempotent — safe to call on an already-dead session.
auth_teardown_session() {
  local dir="$1"
  local sid session sock pids=() p
  sid=$(basename "$dir")
  session="auth-${sid}"
  sock="${dir}/tmux.sock"
  # Pane pids while the server still answers; fall back to the pid recorded at
  # spawn time when the socket is gone but the child was reparented to init.
  if [[ -S "$sock" ]]; then
    mapfile -t pids < <(sudo -u claude tmux -S "$sock" list-panes -a -F '#{pane_pid}' 2>/dev/null)
  fi
  if (( ${#pids[@]} == 0 )) && [[ -s "${dir}/meta.json" ]]; then
    mapfile -t pids < <(jq -r '.panePid // empty' "${dir}/meta.json" 2>/dev/null)
  fi
  sudo -u claude tmux -S "$sock" kill-session -t "$session" 2>/dev/null || true
  sudo -u claude tmux -S "$sock" kill-server 2>/dev/null || true
  for p in "${pids[@]}"; do auth_kill_pid_tree "$p"; done
}

# Drop a session dir, but never abort the sweep over one we can't remove (an
# unprivileged caller, a busy mount). Warn and keep going — a sweep that dies
# silently mid-loop under `set -e` is the failure shape we're here to fix.
auth_rm_session_dir() {
  local dir="$1"
  rm -rf -- "$dir" 2>/dev/null \
    || warn "auth reap: could not remove $dir (need root?)"
}

# Age in seconds of an ISO-8601 timestamp; huge number if unparseable, so a
# corrupt meta.json reaps rather than pins a session open forever.
auth_ts_age() {
  local ts="$1" epoch now
  now=$(date +%s)
  epoch=$(date -d "$ts" +%s 2>/dev/null) || { echo 999999999; return 0; }
  [[ -n "$epoch" ]] || { echo 999999999; return 0; }
  echo $(( now - epoch ))
}

# cmd_auth_reap — sweep $AUTH_SESSIONS_DIR. Two stages, because the dashboard
# still wants to read WHY a session ended:
#   1. non-terminal + older than --max-age  -> tear down + mark expired
#      (this is what kills the abandoned login CLI),
#   2. terminal   + older than --ttl        -> tear down (belt+braces) + rm dir.
# Called opportunistically from `auth start` so the fleet self-heals without a
# cron entry, and exposed as a verb for operators / a periodic sweep.
cmd_auth_reap() {
  local ttl="$AUTH_SESSION_TTL_SECS" max_age="$AUTH_SESSION_MAX_AGE_SECS" dry=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --ttl=*)      ttl="${1#--ttl=}" ;;
      --max-age=*)  max_age="${1#--max-age=}" ;;
      --dry-run)    dry=1 ;;
      -*)           fail "$E_USAGE" "unknown flag: $1" ;;
      *)            fail "$E_USAGE" "usage: 5dive agent auth reap [--ttl=<secs>] [--max-age=<secs>] [--dry-run]" ;;
    esac
    shift
  done
  [[ "$ttl" =~ ^[0-9]+$ && "$max_age" =~ ^[0-9]+$ ]] \
    || fail "$E_VALIDATION" "--ttl/--max-age take whole seconds"

  local expired=0 removed=0 kept=0 dir sid state age
  local nullglob_was=0
  shopt -q nullglob && nullglob_was=1
  shopt -s nullglob
  for dir in "$AUTH_SESSIONS_DIR"/*/; do
    dir="${dir%/}"
    sid=$(basename "$dir")
    [[ "$sid" =~ ^[0-9a-f]{16}$ ]] || continue
    state=""
    [[ -s "${dir}/meta.json" ]] && state=$(jq -r '.state // ""' "${dir}/meta.json" 2>/dev/null)
    case "$state" in
      ok|expired|error)
        age=$(auth_ts_age "$(jq -r '.updatedAt // .createdAt // ""' "${dir}/meta.json" 2>/dev/null)")
        if (( age > ttl )); then
          if (( dry )); then step "would remove $sid (state=$state, ${age}s old)"
          else auth_teardown_session "$dir"; auth_rm_session_dir "$dir"; fi
          removed=$(( removed + 1 ))
        else
          kept=$(( kept + 1 ))
        fi
        ;;
      "")
        # No/unreadable meta.json — age off the dir itself, then drop it.
        age=$(( $(date +%s) - $(stat -c %Y "$dir" 2>/dev/null || echo 0) ))
        if (( age > ttl )); then
          if (( dry )); then step "would remove $sid (no meta.json, ${age}s old)"
          else auth_teardown_session "$dir"; auth_rm_session_dir "$dir"; fi
          removed=$(( removed + 1 ))
        else
          kept=$(( kept + 1 ))
        fi
        ;;
      *)
        age=$(auth_ts_age "$(jq -r '.createdAt // ""' "${dir}/meta.json" 2>/dev/null)")
        if (( age > max_age )); then
          if (( dry )); then
            step "would expire $sid (state=$state, ${age}s old)"
          else
            auth_teardown_session "$dir"
            jq --arg s "expired" --arg ts "$(date -Iseconds)" --argjson a "$age" \
               '.state = $s | .updatedAt = $ts
                | .error = (.error // "auth session abandoned — reaped after \($a)s with no completed login")' \
               "${dir}/meta.json" > "${dir}/meta.json.tmp" \
              && mv "${dir}/meta.json.tmp" "${dir}/meta.json"
          fi
          expired=$(( expired + 1 ))
        else
          kept=$(( kept + 1 ))
        fi
        ;;
    esac
  done
  (( nullglob_was )) || shopt -u nullglob

  ok "auth sessions reaped" \
     '{expired:$e, removed:$r, kept:$k, dryRun:($d == "1")}' \
     --argjson e "$expired" --argjson r "$removed" --argjson k "$kept" --arg d "$dry"
}

# Spawn <login_cmd> for session <dir> as user `claude`: a tmux server on the
# session's private socket hosting `script -q -f -c "<login_cmd>" login.log`, then
# record the PTY child's pid in meta.json so teardown can still reach it if the
# tmux server dies first and the login CLI gets reparented to init (DIVE-1884).
# Shared by `agent auth start` and `tool google start` (DIVE-5934). <extra_env> is
# VAR=value words for env(1); <preseed> runs in the login shell before tmux.
# Returns non-zero when tmux could not be started.
auth_spawn_pty() {
  local dir="$1" login_cmd="$2" pane_width="${3:-200}" extra_env="${4:-}" preseed="${5:-}"
  local sid session sock log pane_pid
  sid=$(basename "$dir")
  session="auth-${sid}"
  sock="${dir}/tmux.sock"
  log="${dir}/login.log"
  sudo -u claude -H bash -lc "
    ${preseed}
    tmux -S '$sock' new-session -d -s '$session' -x $pane_width -y 50 \
      'env $extra_env script -q -f -c \"$login_cmd\" $log'
  " >&2 || return 1

  pane_pid=$(sudo -u claude tmux -S "$sock" list-panes -a -F '#{pane_pid}' 2>/dev/null | head -1)
  if [[ "$pane_pid" =~ ^[0-9]+$ ]]; then
    jq --argjson pp "$pane_pid" '.panePid = $pp' "${dir}/meta.json" \
      > "${dir}/meta.json.tmp" && mv "${dir}/meta.json.tmp" "${dir}/meta.json"
  fi
  return 0
}

# Best-effort reap from the `auth start` path — never let a sweep failure block
# someone from logging in.
auth_reap_quiet() {
  ( JSON_MODE=0 QUIET=1 cmd_auth_reap ) >/dev/null 2>&1 || true
}

# DIVE-8913: Claude Code v2.1.330 setup-token prints a short sign-in link
# unless this is set; the vendor documents it for "a script reads values from
# it". Older versions ignore it. Both setup-token spawns pass it.
CLAUDE_FULL_SIGN_IN_LINK_ENV="CLAUDE_CODE_FULL_SIGN_IN_LINK=1"

# Extract the OAuth URL from a claude setup-token PTY log. claude v2.1.119
# emits the URL in two places:
#   1. as the target of an OSC 8 hyperlink escape: `ESC]8;id=<id>;<URL>BEL<text>ESC]8;;BEL`
#      — this is the clean, unwrapped form.
#   2. as the visible `<text>`, hard-wrapped across ~6 lines with CSI
#      cursor-forward escapes between fragments.
#
# We prefer (1) because it's contiguous. Python does the scan — awk and
# grep both had edge cases on the OSC delimiter (BEL isn't easy to express
# portably, and earlier grep attempts stopped mid-URL at embedded CSI
# escapes inserted by the animation frame).
#
# DIVE-8913: from v2.1.330 setup-token prints a SHORT link,
# `https://claude.ai/oauth/authorize?<opaque>`, instead of the full
# claude.com/cai one. We spawn it with CLAUDE_CODE_FULL_SIGN_IN_LINK=1
# (CLAUDE_FULL_SIGN_IN_LINK_ENV) so the full link comes back, and this
# extractor ALSO accepts the short form: it is an official working link, so if
# the switch is ever dropped the owner still gets a sign-in URL instead of a
# session that never reaches awaiting_code.
extract_claude_url() {
  local log="$1"
  [[ -s "$log" ]] || return 1
  python3 -I - "$log" <<'PY' 2>/dev/null || true
import re, sys
data = open(sys.argv[1], 'rb').read()
# The full claude.com link, or (v2.1.330+) the short claude.ai one.
URL = rb'https://(?:claude\.com/|claude\.ai/oauth/authorize\?)'
# OSC 8 hyperlink: ESC ] 8 ; <params> ; <URL> BEL <text> ESC ] 8 ; ; BEL
# <URL> ends at the BEL (\x07) that precedes the visible text.
m = re.search(rb'\x1b\]8;[^;]*;(' + URL + rb'[^\x07]+)\x07', data)
if m:
    print(m.group(1).decode('utf-8', 'replace'))
    sys.exit(0)
# Fallback: strip CSI + BEL + CR, then scan for a plain URL. Covers
# future claude versions that drop the OSC 8 wrapper.
clean = re.sub(rb'\x1b\[[0-9;]*[A-Za-z]', b'', data)
clean = re.sub(rb'[\x07\r]', b'', clean)
m = re.search(URL + rb'[A-Za-z0-9._~:/?#=&%+_-]{20,600}', clean)
if m:
    print(m.group(0).decode('utf-8', 'replace'))
PY
}

# DIVE-3811 — MASK THE 1-YEAR OAUTH TOKEN IN THE STREAM WE CONTROL.
#
# `claude setup-token` prints the long-lived credential in the clear
# ("Your OAuth token (valid for 1 year): sk-ant-oat01-…", or oat02-). Upstream's rationale
# for showing it is "you won't be able to see it again" — that rationale is not
# ours: we capture it below and persist it to anthropic.env / the auth profile,
# so the echo buys the operator nothing they do not already have. What it does
# buy is a working 1-year credential in terminal scrollback, in any asciinema /
# `script` wrapper around the wizard, and in any agent capture of the session.
#
# So the pty stream is piped through this filter before it reaches the operator's
# terminal. `script`'s own log file (shredded a few lines below) still holds the
# raw bytes, because extract_claude_token has to read them.
#
# Why a byte-stream filter and not `sed -u`: this is an INTERACTIVE session. The
# user has to read a URL and paste a callback code back, and setup-token writes
# its prompt with NO trailing newline. A line-oriented filter would hold that
# prompt in its buffer forever and the login would appear to hang. This one
# writes every byte through immediately and holds back only the shortest tail
# that could still grow into a token.
_redact_oauth_stream() {
  python3 -I -u -c '
import re, sys

# The marker is sk-ant-oat + two version digits + "-": oat01- and, since Claude
# Code 2.1.332, oat02- (DIVE-9220). MARKER is one byte-class per position, so
# the hold-back below recognises a tail that could still grow into ANY version.
DIGITS = frozenset(b"0123456789")
MARKER = [frozenset([c]) for c in b"sk-ant-oat"] + [DIGITS, DIGITS, frozenset(b"-")]
TOKEN  = re.compile(rb"(sk-ant-oat[0-9][0-9]-)[A-Za-z0-9_-]+")
HIDDEN = b"<hidden by 5dive \xe2\x80\x94 already stored for you>"

def mask(m):
    return m.group(1) + HIDDEN

def could_grow(tail):
    return all(tail[i] in MARKER[i] for i in range(len(tail)))

inp, out = sys.stdin.buffer, sys.stdout.buffer
buf = b""
while True:
    chunk = inp.read1(4096)
    if not chunk:
        break
    buf += chunk
    # Hold back a tail that is still ambiguous: either a token match that runs
    # to the end of the buffer (more token chars may follow in the next read),
    # or a prefix of the token marker itself. The prefix loop must start at
    # len(MARKER), NOT len(MARKER) - 1: a read boundary landing exactly on the
    # complete 13-byte marker leaves no token match (the regex needs >=1 body
    # char), so a loop capped at 12 finds nothing, flushes the bare marker, and
    # then flushes the body unredacted on the next read — the whole token in the
    # clear. Covered by the n=13 arms and the full n=1..len(token) sweeps (oat01
    # and oat02) in tests/auth_token_redaction_unit.sh.
    hold = len(buf)
    last = None
    for last in TOKEN.finditer(buf):
        pass
    if last is not None and last.end() == len(buf):
        hold = last.start()
    else:
        for k in range(min(len(MARKER), len(buf)), 0, -1):
            if could_grow(buf[len(buf) - k:]):
                hold = len(buf) - k
                break
    if hold:
        out.write(TOKEN.sub(mask, buf[:hold]))
        out.flush()
        buf = buf[hold:]
if buf:
    out.write(TOKEN.sub(mask, buf))
out.flush()
' 2>/dev/null
}

# Pull the long-lived OAuth token out of the login log after the user has
# pasted their callback code. claude setup-token prints the literal token
# on success; grep returns the last match (tolerant of noisy output).
extract_claude_token() {
  local log="$1"
  [[ -s "$log" ]] || return 1
  sed 's/\x1b\[[0-9;]*[A-Za-z]//g; s/\r//g' "$log" \
    | grep -oE 'sk-ant-oat[0-9][0-9]-[A-Za-z0-9_-]+' \
    | tail -1 | sed 's/Store$//'
}

# grok login --device-auth prints `https://accounts.x.ai/oauth2/device?user_code=
# <4-dash-4>` as the device URL plus a separately-displayed user code in the
# same `<4-dash-4>` format (e.g. `XJ9P-ZW8T`). Strip CSI escapes first since
# grok renders the code in a colored block. The URL is the canonical anchor;
# code is a friendly fallback for users who want to type instead of click.
extract_grok_url() {
  local log="$1"
  [[ -s "$log" ]] || return 1
  sed 's/\x1b\[[0-9;]*[A-Za-z]//g; s/\r//g' "$log" \
    | grep -oE 'https://accounts\.x\.ai/oauth2/device\?[A-Za-z0-9._~:/?#=&%+_-]+' \
    | head -1
}

extract_grok_code() {
  local log="$1"
  [[ -s "$log" ]] || return 1
  # 4-dash-4 uppercase-alphanumeric. Codex uses 4-dash-5, so we can't share
  # extract_codex_code — different anchor lengths reject the wrong shape.
  sed 's/\x1b\[[0-9;]*[A-Za-z]//g; s/\r//g' "$log" \
    | grep -oE '\b[0-9A-Z]{4}-[0-9A-Z]{4}\b' \
    | head -1
}

# antigravity prints `Authentication required. Please visit the URL to log in:`
# followed by a Google OAuth URL with redirect_uri=antigravity.google/oauth-
# callback on a single (possibly wrapped) line, then a "Or, paste the
# authorization code here and press Enter" prompt. The URL anchor is the
# accounts.google.com prefix; we accept both /o/oauth2/auth and /o/oauth2/v2/auth.
extract_antigravity_url() {
  local log="$1"
  [[ -s "$log" ]] || return 1
  sed 's/\x1b\[[0-9;]*[A-Za-z]//g; s/\r//g' "$log" \
    | grep -oE 'https://accounts\.google\.com/o/oauth2/(v2/)?auth\?[A-Za-z0-9._~:/?#=&%+_-]{40,2000}' \
    | head -1
}

# DIVE-11420: after the code, Google can hold an agy sign-in on a screen only the
# person can answer. _agy_pane_gate <pane> prints "verify" (Google wants the
# account verified in a browser), "plan" (agy asks which plan to bill), or
# nothing. Neither ever gets an Enter from us: the default there is a choice
# about someone's account or money. Wording read out of the agy 1.6.3 binary.
_agy_pane_gate() {
  if grep -qiE 'verify your (account|identity|age)|verify account:|verification (is )?required|verification links? expire' "$1" 2>/dev/null; then
    echo verify
  elif grep -qiE '(select|choose) (a |an |your )?(billing )?plan|plan options|billing plan' "$1" 2>/dev/null; then
    echo plan
  fi
  return 0
}

# The link on the verification screen: the first https URL from the verify line
# on that is not the sign-in URL itself.
extract_antigravity_verify_url() {
  [[ -s "$1" ]] || return 1
  sed 's/\x1b\[[0-9;]*[A-Za-z]//g; s/\r//g' "$1" \
    | sed -nE '/[Vv]erify (your )?(account|identity|age)|[Vv]erification/,$p' \
    | grep -oE 'https://[A-Za-z0-9._~:/?#=&%+@!,;-]+' \
    | grep -vE '^https://accounts\.google\.com/o/oauth2/' \
    | head -1
}

# agy's own verdict on the login just saved: `usage --json` exits 0 only when it
# is signed in and the account is eligible. A saved -unified file is not proof
# on its own: with no plan picked agy treats it as signed out.
_agy_login_works() { # <profile>
  local env_kv=""
  [[ -z "$1" ]] || env_kv=$(profile_type_env "$1" antigravity) || return 1
  sudo -u claude -H env ${env_kv:+"$env_kv"} timeout 10 \
    "${TYPE_BIN[antigravity]}" --log-file /dev/null usage --json </dev/null >/dev/null 2>&1
}

# codex login --device-auth prints a static device URL plus a one-time code
# like `06LC-O1CRK`. Both are wrapped in CSI color escapes, so strip those
# first. The URL is currently hard-coded but we still parse it so a future
# codex release that personalises it keeps working without a CLI change.
extract_codex_url() {
  local log="$1"
  [[ -s "$log" ]] || return 1
  sed 's/\x1b\[[0-9;]*[A-Za-z]//g; s/\r//g' "$log" \
    | grep -oE 'https://auth\.openai\.com/codex/device[A-Za-z0-9._~:/?#=&%+-]*' \
    | head -1
}

extract_codex_code() {
  local log="$1"
  [[ -s "$log" ]] || return 1
  # Match the 4-dash-5 uppercase-alphanumeric pattern that codex prints as
  # the one-time code. Anchors to word boundaries to avoid hex snippets.
  sed 's/\x1b\[[0-9;]*[A-Za-z]//g; s/\r//g' "$log" \
    | grep -oE '\b[0-9A-Z]{4}-[0-9A-Z]{5}\b' \
    | head -1
}

cmd_auth_start() {
  local type="" profile=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --auth-profile=*) profile="${1#--auth-profile=}" ;;
      -*)               fail "$E_USAGE" "unknown flag: $1" ;;
      *)                [[ -z "$type" ]] && type="$1" || fail "$E_USAGE" "extra arg: $1" ;;
    esac
    shift
  done
  [[ -n "$type" ]] || fail "$E_USAGE" "usage: 5dive agent auth start <type> [--auth-profile=<name>]"
  is_known_type "$type" || fail "$E_NOT_FOUND" "unknown type: $type"
  case "$type" in
    # DIVE-1807: hermes/openclaw are API-ONLY now — their OpenAI /codex/device
    # consumer-OAuth was dropped (ToS-gray + inference-block prone; DIVE-1391).
    # This non-TTY/dashboard start path no longer offers it for them; they auth
    # via `auth set --api-key --provider`. (Grandfathered agents can still
    # re-auth over the TTY `auth login` handoff, which is left intact.)
    claude|codex|antigravity|grok) ;;
    *) fail "$E_VALIDATION" "device-code flow supports claude/codex/antigravity/grok — for $type use: auth set --api-key --provider=<id>" ;;
  esac
  local bin="${TYPE_BIN[$type]}"
  _auth_install_if_missing "$type"
  if [[ -n "$profile" ]]; then
    valid_profile_name "$profile" \
      || fail "$E_VALIDATION" "invalid --auth-profile (lowercase letters/digits/_-, start letter, <=32 chars)"
    ensure_profile_dir "$profile" >/dev/null
    # Pre-create the per-type state dir so the device-flow CLI has somewhere
    # to land its credential file. profile_type_env below points the right
    # env var at this dir per type.
    profile_type_dir "$profile" "$type" >/dev/null
  fi

  require_auth_session_root
  # DIVE-1884: sweep abandoned sessions before adding another. Keeps the
  # self-heal on the path that actually runs, so no cron entry is required.
  auth_reap_quiet
  local sid dir
  sid=$(gen_session_id)
  dir="${AUTH_SESSIONS_DIR}/${sid}"
  mkdir -p "$dir"
  chown claude:claude "$dir"
  chmod 2750 "$dir"

  local log="${dir}/login.log"
  : > "$log"
  chown claude:claude "$log"
  chmod 640 "$log"

  # For codex, the success signal is a fresh credential file
  # (~/.codex/auth.json) — record the file's current mtime so poll can tell
  # a pre-existing login apart from the one this session produced. Missing
  # file ⇒ baseline 0, which any write beats. When profile is set, the
  # sentinel lives under the per-profile state dir (profile_type_auth_path),
  # not the shared /home/claude/.<type>.
  local auth_baseline=0
  case "$type" in
    codex|hermes|openclaw|antigravity|grok)
      local sentinel
      sentinel=$(profile_type_auth_path "$profile" "$type")
      if [[ -n "$sentinel" && -f "$sentinel" ]]; then
        auth_baseline=$(stat -c %Y "$sentinel" 2>/dev/null || echo 0)
      fi
      ;;
  esac

  # DIVE-1884: bound the wait for a device URL. A harness that never reaches
  # device-auth (agy sitting on its first-run onboarding wizard) is otherwise
  # indistinguishable from "still waiting on the IdP" and the operator waits
  # forever. poll fails loud with the pane tail once this passes.
  local url_deadline=$(( $(date +%s) + AUTH_URL_TIMEOUT_SECS ))
  jq -n --arg t "$type" --arg p "$profile" --arg s "pending_url" \
        --arg ts "$(date -Iseconds)" --arg sid "$sid" \
        --argjson ab "$auth_baseline" --argjson ud "$url_deadline" '{
    sessionId: $sid, type: $t, profile: $p, state: $s,
    url: null, code: null, error: null,
    authBaselineMtime: $ab, urlDeadline: $ud, panePid: null, paneTail: null,
    createdAt: $ts, updatedAt: $ts
  }' > "${dir}/meta.json"
  chmod 640 "${dir}/meta.json"
  chown claude:claude "${dir}/meta.json"

  # tmux session owned by `claude` so it shares the existing nvm/PATH setup
  # and any captured tokens end up in a path we can read back. Name includes
  # the sid so parallel sessions don't collide.
  local session="auth-${sid}"
  # Each session gets its own tmux socket under the session dir. Lets us
  # send-keys later without guessing which tmux server hosts it.
  local sock="${dir}/tmux.sock"

  # If profile set, redirect the type's state-root env var (CLAUDE_CONFIG_DIR /
  # CODEX_HOME / HERMES_HOME / HOME for openclaw) so the device-flow CLI
  # writes its credential file into the profile dir instead of the shared
  # /home/claude/.<type>. Two agents on different profiles can then re-auth
  # independently without overwriting each other. For claude, the extracted
  # token is also promoted into combined.env for systemd; for the others, the
  # credential file under the profile dir is the durable artifact and
  # 5dive-agent-start.sh seeds the agent's $HOME/.<type> from there.
  local extra_env=""
  if [[ -n "$profile" ]]; then
    extra_env=$(profile_type_env "$profile" "$type") \
      || fail "$E_GENERIC" "profile_type_env: no plumbing for type '$type'"
  fi
  # The CLI invocation differs per family: claude-setup-token prints a URL
  # and waits for a pasted callback code; codex prints a URL + one-time code
  # and polls the OAuth endpoint itself, so there's no submit step.
  local login_cmd preseed=""
  case "$type" in
    codex)  login_cmd="$bin login --device-auth" ;;
    antigravity)
      # agy's print mode (`--print ping`) hard-caps the interactive OAuth wait
      # at 30s ("Print mode: auth timed out") — far too short for a human to
      # finish Google sign-in and paste the code back through the dashboard.
      # The session dies, no antigravity-oauth-token is written, and
      # `agent create` then correctly rejects the empty profile. So drive auth
      # through the INTERACTIVE TUI instead (`--prompt-interactive ping`),
      # which waits indefinitely for the pasted authorization code. The TUI
      # first shows a login-method menu (Google OAuth pre-selected) and renders
      # the OAuth URL inside the TUI rather than the script log — cmd_auth_poll
      # presses Enter to pick the method and scrapes the URL from the pane (see
      # the antigravity branch there + the wide pane in the spawn below).
      login_cmd="$bin --prompt-interactive ping" ;;
    grok)
      # `grok login --device-auth` prints accounts.x.ai/oauth2/device + a
      # 4-dash-4 user code, polls the device-auth endpoint itself, and
      # writes ~/.grok/auth.json on success. Same UX shape as codex's
      # --device-auth (URL + displayed code, no callback paste).
      login_cmd="$bin login --device-auth" ;;
    hermes)
      # hermes auth add openai-codex prints a URL + one-time code (codex-style
      # device-auth via OpenAI), polls itself, then writes ~/.hermes/auth.json
      # on success. Same UX shape as codex from the wizard's POV.
      login_cmd="$bin auth add openai-codex" ;;
    openclaw)
      # openclaw routes the same OpenAI /codex/device flow through
      # `models auth login`. 2026.6.6 flag rename (DIVE-297): --provider openai
      # (was openai-codex) + --device-code (was --method device-code), else it
      # fails "No provider plugins found" before any prompt. --provider +
      # --device-code short-circuit the @clack/prompts pickers so no
      # interactive prompts appear before the URL+code print. --set-default
      # applies the provider's default model. DISPLAY=:0 forces
      # isRemoteEnvironment() to return false so the user-code is logged
      # inline (otherwise infra/remote-env.ts treats headless Linux as
      # remote and openclaw redacts the code as "[shown on the local
      # device only]"). The opener falls through to "Open manually:" since
      # there's no real X server, which is exactly what we want.
      preseed='export DISPLAY=:0; '
      # When profile-scoped, openclaw's HOME is empty — pre-create the
      # nested state dirs so resolveAgentDir + upsertAuthProfile can write
      # auth-profiles.json without first-run mkdir races.
      if [[ -n "$profile" ]]; then
        local oc_home
        oc_home=$(profile_type_dir "$profile" "$type")
        install -d -m 2750 -o claude -g claude \
          "${oc_home}/.openclaw" \
          "${oc_home}/.openclaw/agents" \
          "${oc_home}/.openclaw/agents/main" \
          "${oc_home}/.openclaw/agents/main/agent" 2>/dev/null || true
      fi
      login_cmd="$bin models auth login --provider openai --device-code --set-default" ;;
    *)      login_cmd="$bin setup-token"
            extra_env="${extra_env:+$extra_env }$CLAUDE_FULL_SIGN_IN_LINK_ENV" ;;
  esac

  step "Starting device-code session $sid for $type${profile:+ (profile=$profile)}"
  # script(1) gives us a PTY so the CLI renders normally; -f flushes after
  # every write so the poll loop sees the URL/code seconds after they print.
  # bash -lc (login shell) sources /etc/profile.d/5dive-shared-configs.sh, so
  # CODEX_HOME points at /home/claude/.codex and the auth.json lands in the
  # shared location every agent-<name> login shell already reads.
  #
  # antigravity renders its OAuth URL inside the interactive TUI (alt-screen),
  # so cmd_auth_poll scrapes it via `tmux capture-pane` rather than $log. The
  # URL is ~650 chars; a normal-width pane hard-wraps it and the scrape would
  # truncate. Give agy a very wide pane so the whole URL stays on one logical
  # line. Other types print the URL to $log, where pane width is irrelevant.
  local pane_width=200
  [[ "$type" == "antigravity" ]] && pane_width=700
  auth_spawn_pty "$dir" "$login_cmd" "$pane_width" "$extra_env" "$preseed" \
    || fail "$E_GENERIC" "failed to spawn tmux session"

  ok "device-code session started" \
     '{sessionId:$s, type:$t, profile:$p, state:"pending_url"}' \
     --arg s "$sid" --arg t "$type" --arg p "${profile:-}"
}

cmd_auth_poll() {
  local sid="${1:-}"
  [[ -n "$sid" ]] || fail "$E_USAGE" "usage: 5dive agent auth poll <session_id>"
  local dir
  dir=$(auth_session_dir "$sid")
  local meta="${dir}/meta.json"
  local log="${dir}/login.log"
  local sock="${dir}/tmux.sock"
  local session="auth-${sid}"

  local state type profile
  state=$(jq -r '.state' "$meta")
  type=$(jq -r '.type' "$meta")
  profile=$(jq -r '.profile' "$meta")

  # Terminal states are returned as-is; don't reprobe.
  case "$state" in
    ok|expired|error) : ;;
    *)
      # DIVE-10411: a live session can only advance if this caller can rewrite
      # its meta.json (via meta.json.tmp in the same dir). Run as an agent seat
      # against a root-owned session, every write failed silently and poll
      # still printed {ok:true, state:pending_url} forever, so any
      # unprivileged-first caller (the Telegram /login bridge) never escalated
      # to sudo and timed out. Say no instead of lying.
      [[ -w "$dir" ]] \
        || fail "$E_PERMISSION" "auth poll needs root: this session (state $state) is not writable by $(id -un 2>/dev/null || echo this user) — run: sudo 5dive agent auth poll $sid"
      # Still running? If the tmux session is gone and we never reached ok,
      # mark expired so the dashboard stops polling.
      local alive=1
      sudo -u claude tmux -S "$sock" has-session -t "$session" 2>/dev/null \
        || alive=0

      if [[ "$state" == "pending_url" ]]; then
        case "$type" in
          codex|hermes|openclaw)
            # codex, hermes, and openclaw all go through OpenAI's
            # /codex/device endpoint and print a URL + a one-time code.
            # Wait until both are visible before advancing so the dashboard
            # never renders one without the other. The extractors are
            # URL/code-shape based, not vendor-specific, so they work for
            # all three (openclaw renders the URL/code via @clack/prompts
            # note, but stripping CSI escapes leaves the URL + 4-5 alnum
            # code intact).
            local url code_display
            url=$(extract_codex_url "$log" || true)
            code_display=$(extract_codex_code "$log" || true)
            if [[ -n "$url" && -n "$code_display" ]]; then
              state="awaiting_code"
              jq --arg u "$url" --arg c "$code_display" --arg s "$state" \
                 --arg ts "$(date -Iseconds)" \
                 '.url = $u | .code = $c | .state = $s | .updatedAt = $ts' "$meta" \
                 > "${meta}.tmp" && mv "${meta}.tmp" "$meta"
            fi
            ;;
          antigravity)
            # agy runs as an interactive TUI (no 30s print-mode cap). It first
            # shows a login-method menu with "Google OAuth" pre-selected, then
            # — once that's chosen — renders the OAuth URL + a "paste the
            # authorization code" prompt INSIDE the TUI (not $log). So scrape
            # the live pane: press Enter once to dismiss the menu, then pull the
            # URL out. The pane is spawned wide (cmd_auth_start) so the
            # ~650-char URL isn't wrapped/truncated. capture-pane -J rejoins
            # soft-wrapped lines; -S -400 includes scrollback in case the menu
            # has scrolled the URL up.
            local pane="${dir}/pane.txt"
            sudo -u claude tmux -S "$sock" capture-pane -p -J -S -400 \
              -t "$session" > "$pane" 2>/dev/null || true
            # Select "Google OAuth" exactly once, only while the menu is shown.
            if [[ ! -e "${dir}/.oauth_selected" ]] \
               && grep -qiE 'select login method|google oauth' "$pane"; then
              sudo -u claude tmux -S "$sock" send-keys -t "$session" Enter 2>/dev/null || true
              : > "${dir}/.oauth_selected"
            fi
            local url
            url=$(extract_antigravity_url "$pane" || true)
            if [[ -n "$url" ]]; then
              state="awaiting_code"
              jq --arg u "$url" --arg s "$state" --arg ts "$(date -Iseconds)" \
                '.url = $u | .state = $s | .updatedAt = $ts' "$meta" > "${meta}.tmp" \
                && mv "${meta}.tmp" "$meta"
            fi
            ;;
          grok)
            # codex-style: URL + displayed code, CLI polls. Advance once
            # both have appeared so the dashboard never renders one without
            # the other.
            local url code_display
            url=$(extract_grok_url "$log" || true)
            code_display=$(extract_grok_code "$log" || true)
            if [[ -n "$url" && -n "$code_display" ]]; then
              state="awaiting_code"
              jq --arg u "$url" --arg c "$code_display" --arg s "$state" \
                 --arg ts "$(date -Iseconds)" \
                 '.url = $u | .code = $c | .state = $s | .updatedAt = $ts' "$meta" \
                 > "${meta}.tmp" && mv "${meta}.tmp" "$meta"
            fi
            ;;
          *)
            local url
            url=$(extract_claude_url "$log" || true)
            if [[ -n "$url" ]]; then
              state="awaiting_code"
              jq --arg u "$url" --arg s "$state" --arg ts "$(date -Iseconds)" \
                '.url = $u | .state = $s | .updatedAt = $ts' "$meta" > "${meta}.tmp" \
                && mv "${meta}.tmp" "$meta"
            fi
            ;;
        esac

        # DIVE-1884: FAIL LOUD instead of sitting on pending_url forever.
        # A harness can wedge BEFORE device-auth is ever reached — agy on a
        # profile with no prior login opens its first-run onboarding wizard
        # (colour-scheme picker, then a Terms-of-Service + data-use consent
        # screen with [Previous]/[Done]) and waits for keystrokes nobody
        # sends. That looked identical to "still waiting on the IdP", so the
        # operator waited forever with no signal. Past the deadline we tear
        # the session down and surface the PANE TAIL in the error, so whoever
        # is watching sees the wizard instead of guessing.
        #
        # We deliberately do NOT drive that wizard: its second screen is a
        # legal consent with a pre-ticked data-collection checkbox. Auto-
        # advancing it would be a machine accepting terms on a human's behalf.
        # Any future auto-onboarding MUST stop at the consent screen and hand
        # over to a person. Escalated to lodar; unresolved at time of writing.
        if [[ "$state" == "pending_url" && "$alive" == "1" ]]; then
          local url_deadline
          url_deadline=$(jq -r '.urlDeadline // 0' "$meta")
          if [[ "$url_deadline" != "0" ]] && (( $(date +%s) > url_deadline )); then
            local tail_txt="" hint=""
            sudo -u claude tmux -S "$sock" capture-pane -p -J -S -200 \
              -t "$session" 2>/dev/null | grep -v '^[[:space:]]*$' | tail -20 \
              > "${dir}/pane.txt" 2>/dev/null || true
            [[ -s "${dir}/pane.txt" ]] && tail_txt=$(cat "${dir}/pane.txt")
            if grep -qiE 'terms of service|privacy|data (use|collection)|colou?r scheme|\[ *done *\]|\[ *previous *\]|get started|welcome' <<<"$tail_txt"; then
              hint=" — it is sitting on an interactive FIRST-RUN ONBOARDING wizard (not device auth); that screen needs a human"
            fi
            auth_teardown_session "$dir"
            state="error"
            jq --arg s "$state" --arg ts "$(date -Iseconds)" --arg pt "$tail_txt" \
               --arg e "$type printed no device URL within ${AUTH_URL_TIMEOUT_SECS}s${hint}. Pane tail is in .paneTail (and ${dir}/pane.txt)." \
               '.state = $s | .error = $e | .paneTail = (if $pt == "" then null else $pt end) | .updatedAt = $ts' \
               "$meta" > "${meta}.tmp" && mv "${meta}.tmp" "$meta"
          fi
        fi
      fi

      if [[ "$state" == "awaiting_code" || "$state" == "submitted" ]]; then
        case "$type" in
          antigravity)
            # DIVE-1803: the OAuth callback writes the antigravity-oauth-token,
            # but agy then BLOCKS in its post-login first-run onboarding (colour
            # theme + model + [Next]) INSIDE the same TUI. The old shared branch
            # below declared ok on the sentinel's mtime bump ALONE and killed the
            # session mid-onboarding, stranding the profile with an empty/absent
            # token (auth status -> needs_login). Fix:
            #   (1) never call it ok until the token file is NON-EMPTY and its
            #       mtime has SETTLED (same value across two polls) — a usable
            #       profile IS a non-empty antigravity-oauth-token blob (~498B);
            #   (2) after the code is submitted, drive onboarding forward by
            #       sending Enter (accepts the highlighted default) while the pane
            #       shows an onboarding screen — marker-gated so we never press
            #       Enter on the login-method menu or the code-entry prompt (a
            #       rejected-code retry must not be disturbed);
            #   (3) bound the wait: if onboarding never finalizes a usable token
            #       before the deadline (or the session dies), fail honestly
            #       instead of reporting a false ok.
            #   (4) DIVE-11420: on a plan or account-verification screen press
            #       nothing, put the link in .verifyUrl, and give the person
            #       AGY_GATE_SECS instead of 240s. There, and for any -unified
            #       login, ok needs agy's own yes (_agy_login_works), because
            #       agy saves that file before the sign-in is complete.
            local sentinel current baseline stable deadline now gate="" verify_url=""
            sentinel=$(profile_type_auth_path "$profile" "$type")
            baseline=$(jq -r '.authBaselineMtime // 0' "$meta")
            current=0
            [[ -f "$sentinel" ]] && current=$(stat -c %Y "$sentinel" 2>/dev/null || echo 0)
            deadline=0; now=$(date +%s)

            if [[ "$state" == "submitted" ]]; then
              local pane="${dir}/pane.txt"
              sudo -u claude tmux -S "$sock" capture-pane -p -J -S -200 \
                -t "$session" > "$pane" 2>/dev/null || true
              gate=$(_agy_pane_gate "$pane")
              # Advance ONLY on an onboarding screen; never on the login-method
              # menu, the "authorization code" entry prompt, or a gate screen.
              if [[ -z "$gate" ]] \
                 && ! grep -qiE 'authorization code|select login method' "$pane" \
                 && grep -qiE 'colou?r|theme|select .*model|choose .*model|\[ *next *\]|press enter|get started' "$pane"; then
                sudo -u claude tmux -S "$sock" send-keys -t "$session" Enter 2>/dev/null || true
              fi
              [[ "$gate" != verify ]] || verify_url=$(extract_antigravity_verify_url "$pane" || true)
              # The finalize deadline starts once, on first poll after submit,
              # and is extended once, when a gate screen first shows.
              deadline=$(jq -r '.agyFinalizeDeadline // 0' "$meta")
              [[ "$deadline" != "0" ]] || deadline=$(( now + 240 ))
              if [[ -n "$gate" && "$(jq -r '.agyGateSeen // false' "$meta")" != true ]]; then
                deadline=$(( now + ${AGY_GATE_SECS:-900} ))
              fi
              jq --argjson d "$deadline" --arg g "$gate" --arg v "$verify_url" \
                '.agyFinalizeDeadline = $d | .agyGateSeen = ((.agyGateSeen // false) or $g != "")
                 | .waitingOn = (if $g == "" then null else $g end)
                 | .verifyUrl = (if $v == "" then null else $v end)' "$meta" \
                > "${meta}.tmp" && mv "${meta}.tmp" "$meta"
            fi

            stable=$(jq -r '.agyTokenMtime // 0' "$meta")
            local fresh=0 usable=0
            [[ -s "$sentinel" ]] && (( current > baseline )) && fresh=1
            if (( fresh )) && (( current == stable )); then
              # Two consecutive polls saw the SAME non-empty token.
              if [[ -z "$gate" && "$sentinel" != *-unified ]]; then
                usable=1
              elif _agy_login_works "$profile"; then
                usable=1
              elif [[ -z "$gate" && "$deadline" != "0" ]] && (( now > deadline )); then
                # Nothing on screen asks for anything and agy only failed to
                # answer (offline, no usage verb): keep the saved login.
                usable=1
              fi
            fi
            if (( usable )); then
              auth_teardown_session "$dir"
              state="ok"
              jq --arg s "$state" --arg ts "$(date -Iseconds)" \
                '.state = $s | .waitingOn = null | .verifyUrl = null | .updatedAt = $ts' "$meta" > "${meta}.tmp" \
                && mv "${meta}.tmp" "$meta"
              # DIVE-383: fresh creds only reach a running agent on restart.
              restart_profile_agents "$profile"
            elif (( fresh )) && (( current != stable )); then
              # First sighting of a non-empty token — record its mtime and wait
              # one more poll to confirm onboarding isn't still rewriting it.
              jq --argjson m "$current" --arg ts "$(date -Iseconds)" \
                '.agyTokenMtime = $m | .updatedAt = $ts' "$meta" > "${meta}.tmp" \
                && mv "${meta}.tmp" "$meta"
            elif (( ! alive )); then
              state="error"
              jq --arg s "$state" --arg e "antigravity exited before finalizing a usable token (cancelled, expired, bad code, or onboarding not completed)" \
                 --arg ts "$(date -Iseconds)" \
                 '.state = $s | .error = $e | .updatedAt = $ts' "$meta" > "${meta}.tmp" \
                && mv "${meta}.tmp" "$meta"
            elif [[ "$deadline" != "0" ]] && (( now > deadline )); then
              local why="antigravity onboarding did not finalize a usable token within 240s of code submit"
              case "$gate" in
                verify) why="Google still wants this account verified. Open the verification link, finish there, then sign in again" ;;
                plan)   why="Antigravity is asking which plan to use for this Google account, and 5dive never picks one. Choose a plan in Antigravity with this account, then sign in again" ;;
              esac
              auth_teardown_session "$dir"
              state="error"
              jq --arg s "$state" --arg e "$why" \
                 --arg ts "$(date -Iseconds)" \
                 '.state = $s | .error = $e | .updatedAt = $ts' "$meta" > "${meta}.tmp" \
                && mv "${meta}.tmp" "$meta"
            fi
            ;;
          codex|hermes|openclaw|grok)
            # These four signal success by writing a credential file, and — unlike
            # antigravity (handled above, which blocks in a post-login onboarding
            # TUI) — are usable the moment that file appears, so a bare mtime bump
            # past the session baseline is a sound ok signal:
            #   codex       — ~/.codex/auth.json     (CLI polls OpenAI itself)
            #   hermes      — ~/.hermes/auth.json    (CLI polls OpenAI itself)
            #   openclaw    — ~/.openclaw/agents/main/agent/openclaw-agent.sqlite
            #                 (CLI polls OpenAI itself, then upsertAuthProfile
            #                 writes the store synchronously before exit).
            #                 DIVE-3489: this was auth-profiles.json. Measured for
            #                 the paste-api-key path; the device leg writes the
            #                 same per-agent auth store openclaw names in its own
            #                 ProviderAuthError text, but was not re-measured.
            #   grok        — ~/.grok/auth.json
            #                 (CLI polls xAI's device-auth endpoint, writes
            #                 auth.json on token receipt)
            # When this session is profile-scoped, the credential lands under
            # the per-profile state dir (profile_type_auth_path) instead of
            # the shared ~/.<type>. We mtime the sentinel against the
            # baseline captured at session start so a pre-existing login
            # can't masquerade as success.
            local sentinel baseline current
            sentinel=$(profile_type_auth_path "$profile" "$type")
            baseline=$(jq -r '.authBaselineMtime // 0' "$meta")
            current=0
            if [[ -f "$sentinel" ]]; then
              current=$(stat -c %Y "$sentinel" 2>/dev/null || echo 0)
            fi
            if (( current > baseline )); then
              auth_teardown_session "$dir"
              state="ok"
              jq --arg s "$state" --arg ts "$(date -Iseconds)" \
                '.state = $s | .updatedAt = $ts' "$meta" > "${meta}.tmp" \
                && mv "${meta}.tmp" "$meta"
              # DIVE-383: the fresh credential file is seeded into the agent's
              # $HOME at boot, so a running agent needs a restart to load it.
              restart_profile_agents "$profile"
            elif (( ! alive )); then
              # CLI quit without producing a fresh credential file — the user
              # cancelled, the OAuth window expired, or the CLI errored out
              # before writing creds.
              state="error"
              jq --arg s "$state" --arg e "$type exited without writing $sentinel (cancelled, expired, bad code, or failed)" \
                 --arg ts "$(date -Iseconds)" \
                 '.state = $s | .error = $e | .updatedAt = $ts' "$meta" > "${meta}.tmp" \
                && mv "${meta}.tmp" "$meta"
            fi
            ;;
          *)
            local tok
            tok=$(extract_claude_token "$log" || true)
            if [[ -n "$tok" ]]; then
              # Promote the captured token into its destination + tear down the
              # tmux session. Safe to re-run if the user hits poll again.
              if [[ -n "$profile" ]]; then
                printf '%s' "$tok" | profile_set_var "$profile" "CLAUDE_CODE_OAUTH_TOKEN"
              else
                printf '%s' "$tok" | write_default_connector "anthropic.env" "CLAUDE_CODE_OAUTH_TOKEN"
              fi
              auth_teardown_session "$dir"
              state="ok"
              jq --arg s "$state" --arg ts "$(date -Iseconds)" \
                '.state = $s | .updatedAt = $ts' "$meta" > "${meta}.tmp" \
                && mv "${meta}.tmp" "$meta"
              # DIVE-383: a fresh token only reaches a running agent on restart.
              restart_profile_agents "$profile"
            elif (( ! alive )); then
              # tmux session died before we saw a token — usually means the user
              # pasted a bad code and claude exited non-zero.
              state="error"
              jq --arg s "$state" --arg e "login process exited without writing a token (bad callback code?)" \
                 --arg ts "$(date -Iseconds)" \
                 '.state = $s | .error = $e | .updatedAt = $ts' "$meta" > "${meta}.tmp" \
                && mv "${meta}.tmp" "$meta"
            fi
            ;;
        esac
      fi

      if [[ "$state" == "pending_url" && "$alive" == "0" ]]; then
        state="error"
        jq --arg s "$state" --arg e "login process exited before printing an OAuth URL" \
           --arg ts "$(date -Iseconds)" \
           '.state = $s | .error = $e | .updatedAt = $ts' "$meta" > "${meta}.tmp" \
          && mv "${meta}.tmp" "$meta"
      fi
      ;;
  esac

  if (( JSON_MODE )); then
    jq -c '{ok:true, data: .}' "$meta"
  else
    # DIVE-1884: when the session died without ever reaching device auth, the
    # pane tail is the whole diagnosis — print it rather than making the
    # operator go find the private tmux socket.
    jq -r '"sessionId: \(.sessionId)\ntype:      \(.type)\nprofile:   \(.profile // "-")\nstate:     \(.state)\nurl:       \(.url // "-")\ncode:      \(.code // "-")\nerror:     \(.error // "-")\nupdatedAt: \(.updatedAt)"
           + (if .verifyUrl then "\nverify:    \(.verifyUrl)" else "" end)
           + (if .paneTail then "\n--- last screen ---\n" + .paneTail else "" end)' "$meta"
  fi
}

cmd_auth_submit() {
  local sid="" code=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --code=*) code="${1#--code=}" ;;
      -*)       fail "$E_USAGE" "unknown flag: $1" ;;
      *)        [[ -z "$sid" ]] && sid="$1" || fail "$E_USAGE" "extra arg: $1" ;;
    esac
    shift
  done
  # DIVE-8292: `--code=-` reads the code from stdin, so it is never in a
  # command line (ps, the audit log). 5dive.app's chat-only sign-in hands it
  # to this server's reporter, which pipes it here. Read before anything else:
  # an empty stdin fails the same way whatever the session, which is also how
  # that reporter tells this form is supported.
  if [[ "$code" == "-" ]]; then
    code=""
    IFS= read -r code || true
    code="${code%$'\r'}"
    [[ -n "$code" ]] || fail "$E_USAGE" "no callback code on stdin"
  fi
  [[ -n "$sid" && -n "$code" ]] \
    || fail "$E_USAGE" "usage: 5dive agent auth submit <session_id> --code=<callback-code|->"

  # Callback code is URL-safe base64 (`[A-Za-z0-9_-]+`), optional `#fragment`.
  # Allow `/` and `.` so future provider shapes pass; we still refuse spaces,
  # quotes, backticks etc. so tmux send-keys -l never sees something wild.
  [[ "$code" =~ ^[A-Za-z0-9._/-]+#?[A-Za-z0-9._/-]*$ ]] \
    || fail "$E_VALIDATION" "callback code contains unexpected characters"

  local dir
  dir=$(auth_session_dir "$sid")
  local meta="${dir}/meta.json"
  local sock="${dir}/tmux.sock"
  local session="auth-${sid}"

  local state type
  state=$(jq -r '.state' "$meta")
  type=$(jq -r '.type' "$meta")
  # codex/hermes/grok never ask for a pasted callback — the CLI polls the
  # OAuth endpoint on its own and writes auth.json. Submitting here would
  # wedge keystrokes into a prompt that doesn't exist. antigravity DOES
  # accept a pasted code at its "Or, paste the authorization code here"
  # prompt, so the submit step IS valid for it.
  case "$type" in
    codex|hermes|grok) fail "$E_VALIDATION" "$type device-auth has no submit step — keep polling until state=ok or state=error" ;;
  esac
  case "$state" in
    awaiting_code|submitted) ;;   # submitted -> retry after a rejected code
    pending_url)                  fail "$E_VALIDATION" "session not yet awaiting a code — poll until url is populated" ;;
    ok|expired|error)             fail "$E_VALIDATION" "session already in terminal state: $state" ;;
    *)                            fail "$E_VALIDATION" "session in unexpected state: $state" ;;
  esac

  sudo -u claude tmux -S "$sock" has-session -t "$session" 2>/dev/null \
    || fail "$E_NOT_RUNNING" "login tmux session is gone — start a new auth session"

  step "Submitting code to session $sid"
  # If claude left a half-typed retry prompt on screen from a prior rejected
  # code, send C-u first to clear the line so we don't paste onto tail of
  # the previous attempt.
  sudo -u claude tmux -S "$sock" send-keys -t "$session" C-u 2>/dev/null || true
  sudo -u claude tmux -S "$sock" send-keys -t "$session" -l -- "$code"
  sudo -u claude tmux -S "$sock" send-keys -t "$session" Enter

  jq --arg s "submitted" --arg ts "$(date -Iseconds)" \
     '.state = $s | .updatedAt = $ts' "$meta" > "${meta}.tmp" \
    && mv "${meta}.tmp" "$meta"

  ok "code submitted — poll for final state" \
     '{sessionId:$s, state:"submitted"}' --arg s "$sid"
}

cmd_auth_cancel() {
  local sid="${1:-}"
  [[ -n "$sid" ]] || fail "$E_USAGE" "usage: 5dive agent auth cancel <session_id>"
  local dir
  dir=$(auth_session_dir "$sid")
  local meta="${dir}/meta.json"
  local sock="${dir}/tmux.sock"
  local session="auth-${sid}"

  auth_teardown_session "$dir"
  jq --arg s "expired" --arg ts "$(date -Iseconds)" \
     '.state = (if (.state == "ok") then "ok" else $s end) | .updatedAt = $ts' "$meta" \
     > "${meta}.tmp" && mv "${meta}.tmp" "$meta"

  ok "session cancelled" \
     '{sessionId:$s, state:"expired"}' --arg s "$sid"
}
