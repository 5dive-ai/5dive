
# -------- accounts (top-level noun over auth profiles) --------
#
# An "account" is the user-facing name for an auth profile. Storage and
# helpers live above (AUTH_PROFILES_DIR, ensure_profile_dir,
# profile_type_auth_path, link_agent_profile). These commands give it a
# first-class CLI surface so users don't have to think in terms of the
# split `agent auth set/start/login --auth-profile=<name>` verbs. The
# legacy `agent auth ...` commands keep working unchanged for back-compat
# and for the dashboard's device-code flow.

# account_agents_bound <name> — emit a JSON array of agent names whose
# registry .authProfile equals <name>. Empty array if none. Used by list,
# show, rename (to recover affected agents) and remove (refusal payload).
account_agents_bound() {
  local name="$1"
  ensure_state_ro
  registry_read | jq -c --arg p "$name" \
    '[.agents | to_entries[] | select(.value.authProfile == $p) | .key]'
}

# account_types_authed <name> — JSON array of types whose credential
# sentinel exists under the profile dir. Mirrors auth_creds_present but
# scoped to a specific profile (no shared-config fallback).
#
# Accumulates into a bash array and serializes ONCE at the end. It used to
# re-serialize the JSON accumulator through a fresh jq on every hit and run a
# `jq -e` membership probe per dedup check — a per-account constant that
# cmd_account_list pays once per profile, which is how `account list` reached
# ~3.1s (past the telegram plugin's budget) on slow boxes. DIVE-3088.
#
# The array-producing half is split out as account_types_authed_arr so
# cmd_account_list can consume the type list directly (it used to serialize to
# JSON here and immediately re-parse it with another `jq -r '.[]'`).
account_types_authed() {
  account_types_authed_arr "$1"
  jq -cn '$ARGS.positional' --args ${ACCOUNT_TYPES_AUTHED[@]+"${ACCOUNT_TYPES_AUTHED[@]}"}
}

# account_types_authed_arr <name> — same detection, result left in the global
# array ACCOUNT_TYPES_AUTHED (reset on every call). Spawns nothing.
#
# DIVE-6985: it did spawn — a `$( )` fork per type (nine) and a grep per env var
# (up to fourteen), ~23 per account, which made it most of `account list`'s
# 1.5s on poke-two. A profile keeps every per-type credential under
# <profile>/<type>/, so a type with no such dir is skipped before the fork, and
# combined.env is read once into the key sets below.
ACCOUNT_TYPES_AUTHED=()
account_types_authed_arr() {
  local name="$1" type path
  local -a out=()
  local seen=" "   # " a b " — membership test without a subprocess
  # profile_type_auth_path lives in cmd_auth and is first called inside `$( )`
  # below, so without this the bundle re-reads cmd_auth once per (account, type):
  # ~150ms each, ~7.5s for `account list` on five accounts — /account in Telegram.
  lazy_need profile_type_auth_path
  for type in "${!TYPE_BIN[@]}"; do
    [[ -d "${AUTH_PROFILES_DIR}/${name}/${type}" ]] || continue
    path=$(profile_type_auth_path "$name" "$type" 2>/dev/null) || continue
    [[ -n "$path" && -s "$path" ]] || continue
    out+=("$type"); seen+="$type "
  done
  # Also surface env-var-only credentials (api keys written by `auth set`)
  # — combined.env carries them without a per-type credential file.
  local env_file="${AUTH_PROFILES_DIR}/${name}/combined.env"
  if [[ -s "$env_file" ]]; then
    # " KEY " sets, matching the greps they replace: `^KEY=` for env_keys,
    # `^KEY=.+` (a value) for env_vals.
    local env_keys=" " env_vals=" " line custom_h=""
    if [[ -r "$env_file" ]]; then
      while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "${line%%=*}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ && "$line" == *=* ]] || continue
        env_keys+="${line%%=*} "
        if [[ -n "${line#*=}" ]]; then env_vals+="${line%%=*} "; fi
        [[ "${line%%=*}" == FIVEDIVE_CUSTOM_HARNESS ]] && custom_h="${line#*=}"
      done <"$env_file"
    fi
    for type in "${!TYPE_API_VAR[@]}"; do
      # Present by construction (iterating this map's own keys), but the
      # absent-vs-zero contract in header.sh is deliberately exemption-free:
      # a rule with no carve-outs is one a contributor can follow. DIVE-2076.
      local var="${TYPE_API_VAR[$type]:-}"
      if [[ -n "$var" && "$env_keys" == *" ${var} "* ]] \
         || { [[ "$type" == "claude" ]] && [[ "$env_keys" == *" CLAUDE_CODE_OAUTH_TOKEN "* ]]; }; then
        # Dedup: skip if already added via per-type sentinel above.
        if [[ "$seen" != *" $type "* ]]; then
          out+=("$type"); seen+="$type "
        fi
      fi
    done
    # pi is deliberately absent from TYPE_API_VAR (multi-provider, no single
    # native var), so the loop above never surfaces it. Detect it separately:
    # a profile is pi-usable when combined.env carries ANY PI_PROVIDER_VAR key
    # with a value. Without this, cmd_account_list never emits a pi signins
    # entry, so account_signin_detail's pi provider (the dashboard corner badge)
    # can never light up. DIVE-1821.
    # DIVE-7568: an account on your own AI server is signed in for the one
    # harness it was saved for.
    if [[ "$env_vals" == *" FIVEDIVE_CUSTOM_BASE_URL "* && -n "$custom_h" && "$seen" != *" $custom_h "* ]]; then
      out+=("$custom_h"); seen+="$custom_h "
    fi
    local pv
    for pv in "${PI_PROVIDER_VAR[@]}"; do
      if [[ "$env_vals" == *" ${pv} "* ]]; then
        if [[ "$seen" != *" pi "* ]]; then
          out+=("pi"); seen+="pi "
        fi
        break
      fi
    done
  fi
  ACCOUNT_TYPES_AUTHED=(${out[@]+"${out[@]}"})
}

# account_codex_route <name> — rc 0 when the account carries a Codex route on a
# third-party key (DIVE-9656: `account set --type=codex --provider=openrouter`,
# the box's included AI). Deliberately NOT a type in account_types_authed: the
# owner added no Codex login, so it must not become the default every new hire
# takes (account_logins_sync), nor a Codex tile the app would name ChatGPT. A
# hire binds a Codex seat to it by name.
account_codex_route() {
  [[ -n "$(profile_env_value "$1" FIVEDIVE_CODEX_PROVIDER)" ]]
}

# account_signin_detail <name> <type> — per-(profile, type) sign-in detail
# for the new-agent wizard's "Which sign-in?" tile. Emits {provider, model,
# signedInAt} JSON; any field that can't be cheaply extracted comes back
# null. Returns "{}" (not failure) when the type isn't signed into the
# profile, so callers can ignore missing detail without conditional plumbing.
#
# hermes: active provider is config.yaml model.provider (the value the
# gateway loads at startup). credential_pool keys is only a fallback for
# pre-config-write profiles — its insertion order is not a source of
# truth, so reading `keys | first` makes the dashboard badge lie when
# a user adds a second credential (codex stays first, badge stays
# codex, even after model.provider flips to openrouter). openclaw:
# first profile's provider from openclaw.json's auth.profiles (DIVE-3489 — the
# key itself lives in openclaw-agent.sqlite; the registration is the readable
# half, and auth-profiles.json is inert). pi: no marker of its
# own, so reverse-map the present *_API_KEY var in the resolved env back to
# a provider id via PI_PROVIDER_VAR (DIVE-1821). Everything else just gets a
# signedInAt mtime so the tile can at least show *when* the user signed in.
account_signin_detail() {
  account_signin_detail_v "$@"
  printf '%s\n' "$ACCOUNT_SIGNIN_DETAIL"
}

# _acct_json_str <s> — the JSON string literal `jq -cn --arg s "$s" '$s'` prints,
# left in ACCT_JSON_STR. Printable ASCII is escaped here; anything else goes to
# jq, so the output matches it byte for byte.
ACCT_JSON_STR=""
_acct_json_str() {
  local LC_ALL=C s="$1"
  if [[ "$s" == *[!\ -~]* ]]; then
    ACCT_JSON_STR=$(jq -cn --arg s "$s" '$s')
    return 0
  fi
  s=${s//\\/\\\\}; s=${s//\"/\\\"}
  ACCT_JSON_STR="\"$s\""
}

# _acct_env_load <file> — every KEY=value line of an env file into ACCT_ENV, the
# last one winning: what `grep -E '^KEY=' | tail -1 | cut -d= -f2-` returned per
# key, read with one pass and no spawn. An unreadable file loads nothing, as the
# grep found nothing.
declare -gA ACCT_ENV=()
_acct_env_load() {
  local line key
  ACCT_ENV=()
  [[ -r "$1" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    key="${line%%=*}"
    [[ "$line" == *=* && "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    ACCT_ENV[$key]="${line#*=}"
  done <"$1"
}

# account_url_host <url> — the host of an address, nothing else: no scheme, no
# user:password@, no port, no path, query or fragment. Lowercased.
account_url_host() {
  local h="${1#*://}"
  h="${h%%/*}"; h="${h%%\?*}"; h="${h%%#*}"
  h="${h##*@}"
  if [[ "$h" == \[*\]* ]]; then h="${h%%\]*}]"; else h="${h%:*}"; fi
  printf '%s' "${h,,}"
}

# account_custom_v <name> — «Your own AI» on this account (DIVE-7568), left in
# ACCOUNT_CUSTOM as {harness, model, host}, or "" when the account is not one.
# DIVE-8170: the partner API lists a client's own model as «<model> · <host>».
# Only the HOST of the address: a path or a user:password@ in it can carry a
# secret, and the key itself is never read here. Shell builtins only (one read
# of combined.env, no spawn): `account list` is on a 3s budget (DIVE-3088).
ACCOUNT_CUSTOM=""
account_custom_v() {
  ACCOUNT_CUSTOM=""
  local env_file="${AUTH_PROFILES_DIR}/${1}/combined.env" v h m
  [[ -s "$env_file" ]] || return 0
  _acct_env_load "$env_file"
  v="${ACCT_ENV[FIVEDIVE_CUSTOM_BASE_URL]:-}"; v="${v%\"}"; v="${v#\"}"
  h="${ACCT_ENV[FIVEDIVE_CUSTOM_HARNESS]:-}"; h="${h%\"}"; h="${h#\"}"
  m="${ACCT_ENV[FIVEDIVE_CUSTOM_MODEL]:-}"; m="${m%\"}"; m="${m#\"}"
  [[ -n "$v" && -n "$h" ]] || return 0
  local jh jm jo
  _acct_json_str "$h"; jh=$ACCT_JSON_STR
  if [[ -n "$m" ]]; then _acct_json_str "$m"; jm=$ACCT_JSON_STR; else jm=null; fi
  _acct_json_str "$(account_url_host "$v")"; jo=$ACCT_JSON_STR
  printf -v ACCOUNT_CUSTOM '{"harness":%s,"model":%s,"host":%s}' "$jh" "$jm" "$jo"
}

# account_codex_route_v <name> — DIVE-10453: the account's Codex route
# (account_codex_route, DIVE-9656) as {provider, model}, left in
# ACCOUNT_CODEX_ROUTE, or "" when it has none or the key it names is empty (the
# seat's start skips such a route, so a hire on it would not answer). The app's
# hire picker offers «Codex · included AI» on it; the route stays out of `types`.
# Reads ACCT_ENV as account_custom_v loaded it (no second read, no spawn).
ACCOUNT_CODEX_ROUTE=""
account_codex_route_v() {
  ACCOUNT_CODEX_ROUTE=""
  [[ -s "${AUTH_PROFILES_DIR}/${1}/combined.env" ]] || return 0
  local p m kv k jp jm
  p="${ACCT_ENV[FIVEDIVE_CODEX_PROVIDER]:-}"; p="${p%\"}"; p="${p#\"}"
  m="${ACCT_ENV[FIVEDIVE_CODEX_MODEL]:-}"; m="${m%\"}"; m="${m#\"}"
  kv="${ACCT_ENV[FIVEDIVE_CODEX_KEY_VAR]:-}"; kv="${kv%\"}"; kv="${kv#\"}"
  [[ -n "$p" && "$kv" =~ ^[A-Z][A-Z0-9_]*$ ]] || return 0
  k="${ACCT_ENV[$kv]:-}"; k="${k%\"}"; k="${k#\"}"
  [[ -n "$k" ]] || return 0
  _acct_json_str "$p"; jp=$ACCT_JSON_STR
  if [[ -n "$m" ]]; then _acct_json_str "$m"; jm=$ACCT_JSON_STR; else jm=null; fi
  printf -v ACCOUNT_CODEX_ROUTE '{"provider":%s,"model":%s}' "$jp" "$jm"
}

# account_signin_detail_v <name> <type> — account_signin_detail's object, left in
# ACCOUNT_SIGNIN_DETAIL, so `account list` gets it without a `$( )` fork per
# (account, type) (DIVE-6985).
ACCOUNT_SIGNIN_DETAIL=""
account_signin_detail_v() {
  local name="$1" type="$2"
  ACCOUNT_SIGNIN_DETAIL='{}'
  local profile_dir="${AUTH_PROFILES_DIR}/${name}"
  local auth_path provider=null model=null signed_at=null credentials='[]'
  case "$type" in
    hermes)
      auth_path="${profile_dir}/hermes/auth.json"
      [[ -s "$auth_path" ]] || return 0
      signed_at=$(jq -c '.updated_at // null' "$auth_path" 2>/dev/null) || signed_at=null
      # Every key in credential_pool is a separately-usable sign-in within
      # this profile. The dashboard renders one row per credential in the
      # Switch account modal so users can flip between providers that
      # share an auth-profile without re-running the sign-in wizard.
      credentials=$(jq -c '(.credential_pool // {}) | keys' "$auth_path" 2>/dev/null) \
        || credentials='[]'
      local cfg="${profile_dir}/hermes/config.yaml"
      if [[ -s "$cfg" ]]; then
        # Parse the `provider:` line scoped to the `model:` block — a top-
        # level grep would also match `model.providers:` / nested provider
        # entries elsewhere in the file.
        local provider_line
        provider_line=$(awk '
          /^model:/ { in_model=1; next }
          in_model && /^[^[:space:]]/ { in_model=0 }
          in_model && /^[[:space:]]+provider:/ {
            sub(/^[[:space:]]+provider:[[:space:]]*/, "")
            sub(/^["'\'']/, ""); sub(/["'\'']$/, "")
            print; exit
          }
        ' "$cfg" 2>/dev/null) || provider_line=""
        [[ -n "$provider_line" ]] && { _acct_json_str "$provider_line"; provider=$ACCT_JSON_STR; }
        local default_line
        default_line=$(grep -E '^[[:space:]]*default:' "$cfg" 2>/dev/null | head -1 \
          | sed -E 's/^[[:space:]]*default:[[:space:]]*//; s/^["'\'']//; s/["'\'']$//') || default_line=""
        [[ -n "$default_line" ]] && { _acct_json_str "$default_line"; model=$ACCT_JSON_STR; }
      fi
      # Fall back to the first credential-pool key only if config.yaml
      # didn't yield a provider (cold profile or pre-config-write state).
      if [[ "$provider" == "null" ]]; then
        provider=$(jq -c '(.credential_pool // {}) | keys | first // null' \
          "$auth_path" 2>/dev/null) || provider=null
      fi
      ;;
    openclaw)
      # DIVE-3489: openclaw's per-agent auth moved into openclaw-agent.sqlite,
      # so auth-profiles.json is inert and reading providers out of it made this
      # tile report on a file the runtime never consults — on a seat created by
      # the fixed path the JSON does not exist at all and the tile went empty.
      # The provider list is read from openclaw.json's `auth.profiles` instead:
      # `models auth paste-api-key` registers `{provider, mode}` there (no key),
      # which is exactly the metadata this readout wants and the one half that is
      # plain JSON. The sqlite is used only as the sign-in TIMESTAMP — it is the
      # file a real auth touches — with the config as the fallback.
      local oc_root="${profile_dir}/openclaw/.openclaw"
      local oc_cfg="${oc_root}/openclaw.json"
      auth_path="${oc_root}/agents/main/agent/openclaw-agent.sqlite"
      [[ -s "$auth_path" || -s "$oc_cfg" ]] || return 0
      if [[ -s "$oc_cfg" ]]; then
        provider=$(jq -c '
          (.auth.profiles // {}) | [.[]?.provider?] | map(select(.!=null)) | first // null
        ' "$oc_cfg" 2>/dev/null) || provider=null
        credentials=$(jq -c '
          (.auth.profiles // {}) | [.[]?.provider?] | map(select(.!=null)) | unique
        ' "$oc_cfg" 2>/dev/null) || credentials='[]'
      fi
      local mtime mtime_src="$auth_path"
      [[ -s "$mtime_src" ]] || mtime_src="$oc_cfg"
      mtime=$(date -u -r "$mtime_src" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) || mtime=""
      [[ -n "$mtime" ]] && { _acct_json_str "$mtime"; signed_at=$ACCT_JSON_STR; }
      ;;
    claude)
      # BYO-claude points the runtime at a custom Anthropic-compatible
      # endpoint by writing ANTHROPIC_BASE_URL into the profile's
      # combined.env (see _apply_byo_claude); a plain Anthropic subscription
      # leaves it unset. Reverse-map that base url to the canonical provider
      # id so /dashboard/agents can draw the provider sub-badge. No base url
      # = plain subscription = provider stays null = no badge (correct).
      # The '*)' path can't serve claude: BYO never writes the
      # .credentials.json sentinel it keys on, so it would bail with "{}".
      local env_file="${profile_dir}/combined.env"
      [[ -s "$env_file" ]] || return 0
      _acct_env_load "$env_file"
      local base_url="${ACCT_ENV[ANTHROPIC_BASE_URL]:-}"
      base_url="${base_url%\"}"; base_url="${base_url#\"}"
      if [[ -n "$base_url" ]]; then
        local cand
        for cand in "${!CLAUDE_PROVIDER_BASEURL[@]}"; do
          if [[ "${CLAUDE_PROVIDER_BASEURL[$cand]}" == "$base_url" ]]; then
            { _acct_json_str "$cand"; provider=$ACCT_JSON_STR; }; break
          fi
        done
        # DIVE-5174: the model the account maps its sonnet tier to (a --model
        # override, else the catalog default) — what an agent on it runs. The
        # partner API shows it next to a client's OpenRouter key. A slug, never
        # a secret. A plain subscription has no map, so model stays null.
        local mapped="${ACCT_ENV[ANTHROPIC_DEFAULT_SONNET_MODEL]:-}"
        mapped="${mapped%\"}"; mapped="${mapped#\"}"
        [[ -z "$mapped" ]] || { _acct_json_str "$mapped"; model=$ACCT_JSON_STR; }
      fi
      # signedInAt: prefer the credential sentinel mtime when present, else
      # fall back to combined.env's (BYO has no .credentials.json).
      # Every per-profile credential lives under <profile>/<type>/: no dir, no
      # sentinel, so the fork that would only confirm that is skipped.
      auth_path=""
      [[ -d "${profile_dir}/${type}" ]] && { auth_path=$(profile_type_auth_path "$name" "$type" 2>/dev/null) || true; }
      [[ -n "$auth_path" && -s "$auth_path" ]] || auth_path="$env_file"
      local mtime
      mtime=$(date -u -r "$auth_path" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) || mtime=""
      [[ -n "$mtime" ]] && { _acct_json_str "$mtime"; signed_at=$ACCT_JSON_STR; }
      ;;
    pi)
      # pi is API-key multi-provider with NO active-provider marker of its own
      # (no auth.json, no config file): the "signed-in provider" is inferred from
      # which PI_PROVIDER_VAR *_API_KEY var is present in the resolved env — the
      # profile's combined.env (per-profile agents) or, failing that, the shared
      # pi.env connector (default-profile agents, DIVE-1200). Reverse-map that
      # var back to its provider id so /dashboard/agents can draw the Z.ai/etc
      # sub-badge, mirroring the claude BYO base-url reverse-map above. DIVE-1821.
      local env_file="${profile_dir}/combined.env" connector_file="${CONNECTORS_DIR}/${TYPE_API_FILE[pi]}"
      local search_files=() sf
      [[ -s "$env_file" ]] && search_files+=("$env_file")
      [[ -s "$connector_file" ]] && search_files+=("$connector_file")
      (( ${#search_files[@]} )) || return 0
      # Ties (a single file carrying more than one pi *_API_KEY): prefer the
      # provider the agent actually pinned in ~/.pi/agent/settings.json when this
      # name resolves to a live agent (the welcome-DM path calls us with an agent
      # name); the account-list path calls us with a profile name and has no such
      # file, so it falls back to first-match. Iterate PI_PROVIDER_VAR in sorted
      # order so that fallback is deterministic run-to-run (bash assoc-array order
      # is otherwise unspecified).
      local settings="/home/agent-${name}/.pi/agent/settings.json" pinned=""
      [[ -s "$settings" ]] && pinned=$(jq -r '.defaultProvider // empty' "$settings" 2>/dev/null || true)
      # Resolve WITHIN a single file: the profile's combined.env takes full
      # precedence and we only consult the shared pi.env connector when the
      # profile carries no pi var at all (default-profile agents). Never scan
      # per-provider across both files, or the shared connector's keys would leak
      # a badge onto every unrelated profile.
      local found="" chosen_file=""
      for sf in "${search_files[@]}"; do
        local pv var val
        _acct_env_load "$sf"
        while IFS= read -r pv; do
          var="${PI_PROVIDER_VAR[$pv]}"
          val="${ACCT_ENV[$var]:-}"
          val="${val%\"}"; val="${val#\"}"
          [[ -n "$val" ]] || continue
          if [[ -n "$pinned" && "$pv" == "$pinned" ]]; then found="$pv"; break; fi
          [[ -z "$found" ]] && found="$pv"
        done < <(printf '%s\n' "${!PI_PROVIDER_VAR[@]}" | sort)
        [[ -n "$found" ]] && { chosen_file="$sf"; break; }
      done
      [[ -n "$found" ]] || return 0
      { _acct_json_str "$found"; provider=$ACCT_JSON_STR; }
      # model: the pinned defaultModel, but only when this name is a live agent
      # (settings.json is agent-scoped, not profile-scoped).
      if [[ -s "$settings" ]]; then
        local pinned_model
        pinned_model=$(jq -r '.defaultModel // empty' "$settings" 2>/dev/null || true)
        [[ -n "$pinned_model" ]] && { _acct_json_str "$pinned_model"; model=$ACCT_JSON_STR; }
      fi
      local mtime
      mtime=$(date -u -r "$chosen_file" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) || mtime=""
      [[ -n "$mtime" ]] && { _acct_json_str "$mtime"; signed_at=$ACCT_JSON_STR; }
      ;;
    *)
      [[ -d "${profile_dir}/${type}" ]] || return 0
      auth_path=$(profile_type_auth_path "$name" "$type" 2>/dev/null) || true
      [[ -n "$auth_path" && -s "$auth_path" ]] || return 0
      local mtime
      mtime=$(date -u -r "$auth_path" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) || mtime=""
      [[ -n "$mtime" ]] && { _acct_json_str "$mtime"; signed_at=$ACCT_JSON_STR; }
      # DIVE-9633: a Codex login that is an OpenAI API key (auth_mode "apikey",
      # `account set --type=codex`) says so; a ChatGPT login stays provider-less.
      # A read builtin, no spawn (`account list` is on a budget, DIVE-6985).
      if [[ "$type" == codex && -r "$auth_path" ]]; then
        local _cx=""
        IFS= read -r -d '' _cx <"$auth_path" || true
        [[ "$_cx" =~ \"auth_mode\"[[:space:]]*:[[:space:]]*\"apikey\" ]] && provider='"openai"'
      fi
      ;;
  esac
  # hermes and openclaw carry values jq read out of the vendor's own files, so jq
  # assembles those. Every other branch built its values with _acct_json_str
  # above and is assembled here as the same compact object.
  case "$type" in
    hermes|openclaw)
      ACCOUNT_SIGNIN_DETAIL=$(jq -cn --argjson p "$provider" --argjson m "$model" --argjson s "$signed_at" \
            --argjson c "$credentials" \
        '{provider:$p, model:$m, signedInAt:$s, credentials:$c}') || ACCOUNT_SIGNIN_DETAIL='{}' ;;
    *)
      printf -v ACCOUNT_SIGNIN_DETAIL '{"provider":%s,"model":%s,"signedInAt":%s,"credentials":%s}' \
        "$provider" "$model" "$signed_at" "$credentials" ;;
  esac
}

# Iterate every profile dir on disk. Skips entries that don't have a
# combined.env (incomplete state from an interrupted setup).
account_each() {
  [[ -d "$AUTH_PROFILES_DIR" ]] || return 0
  local d
  for d in "${AUTH_PROFILES_DIR}"/*/; do
    [[ -d "$d" && -f "${d}combined.env" ]] || continue
    basename "$d"
  done
}

# DIVE-7152: the login the owner added LAST is the default for every new hire
# (lodar 2026-10-28: "all new hires go to the most recent auth"). Add ChatGPT
# next to Claude and the next agent hired runs on ChatGPT; agents already hired
# never move.
#
# "Added" cannot be read off the credential files: signedInAt is their mtime,
# and a token refresh moves it, so a refreshed Codex login would keep taking the
# default back. So the box keeps a small ledger, <AUTH_PROFILES_DIR>/.logins,
# one line per (account, type) that holds a login:
#   <epoch> \t <account> \t <type> \t seen|added|undone
# The first read on a box writes every login it already holds as `seen`, so an
# upgrade changes no hire. A login that turns up after that is `added`, stamped
# when it was first seen. Undo marks it `undone`. Only a login that is signed in
# right now can be the default, so when the newest one is removed or signed out
# the next newest one that works is, never an empty one (the DIVE-4204 defect).
# With no `added` login the hire paths keep their
# own rules, unchanged. Only a writable ledger (root) is written; a read-only
# caller sees the same answer, it just does not record it.
#
# DIVE-7415 (lodar 2026-10-31: "an option to set default account"): the owner
# can pin one login, <AUTH_PROFILES_DIR>/.default (`<epoch> \t <account> \t
# <type>`), and it beats every newer login. `account default <account>` pins,
# `--clear` unpins. A pin whose account is gone is dropped, and back to the
# newest login. A pinned login that is signed out right now is skipped, not
# dropped: a file mid-refresh must not lose the owner's choice.
#
# DIVE-8481: Gemini (antigravity) counts too: a partner's client signed in to
# Gemini and "use for new employees" failed, since `account default
# <acct>:antigravity` was refused and `account default <acct>` found no login.
# No-type order is claude, codex, grok, then antigravity. A ledger written
# before a type was counted never recorded that type's logins, so the first
# read that counts it writes the ones already on the box as `seen` (an upgrade
# changes no hire), and records `<epoch> \t * \t <type> \t tracked` so a
# login added after that is `added`. Ledgers older than these lines tracked
# ACCOUNT_LEDGER_BASE_TYPES.
ACCOUNT_DEFAULT_TYPES=(claude codex grok antigravity)
ACCOUNT_LEDGER_BASE_TYPES=(claude codex grok)
ACCOUNT_DEFAULT_ACCOUNT="" ACCOUNT_DEFAULT_TYPE="" ACCOUNT_DEFAULT_SINCE="" ACCOUNT_DEFAULT_PINNED=0

account_logins_ledger() { printf '%s/.logins' "${AUTH_PROFILES_DIR}"; }

# _account_logins_now — every (account, type) holding a login, as
# "<account>\t<type>" lines in ACCOUNT_LOGINS_NOW. The demo AI is the owner's
# trial (DIVE-6843) and `default` is the box's shared login: neither is a login
# the owner added, so neither can become the default.
# `account list` has already read every account's types, so it fills the list
# itself and sets ACCOUNT_LOGINS_PRESCANNED=1 (DIVE-3088: list is on a 3s budget).
ACCOUNT_LOGINS_NOW=() ACCOUNT_LOGINS_PRESCANNED=0
_account_logins_now() {
  local name t
  if (( ACCOUNT_LOGINS_PRESCANNED )); then ACCOUNT_LOGINS_PRESCANNED=0; return 0; fi
  ACCOUNT_LOGINS_NOW=()
  while IFS= read -r name; do
    [[ -n "$name" && "$name" != demo-ai && "$name" != default ]] || continue
    account_types_authed_arr "$name"
    for t in ${ACCOUNT_TYPES_AUTHED[@]+"${ACCOUNT_TYPES_AUTHED[@]}"}; do
      [[ " ${ACCOUNT_DEFAULT_TYPES[*]} " == *" $t "* ]] || continue
      ACCOUNT_LOGINS_NOW+=("$name"$'\t'"$t")
    done
  done < <(account_each)
}

# account_logins_sync — bring the ledger up to date with the logins on disk,
# left in ACCOUNT_LOGINS (assoc "<account>\t<type>" -> "<epoch>\t<state>") and,
# for the ones signed in right now, ACCOUNT_LOGINS_LIVE ("<account>\t<type>" -> 1).
# A line is dropped only when its account is gone. A login that is signed out,
# or whose file is being rewritten by a token refresh, keeps its line: if it
# lost it, the next read would stamp it `added` and hand it the default.
declare -gA ACCOUNT_LOGINS=() ACCOUNT_LOGINS_LIVE=() ACCOUNT_LOGINS_TRACKED=()
account_logins_sync() {
  local ledger ts acct t state key now changed=0 fresh=0
  local -A seeding=()
  ledger=$(account_logins_ledger)
  printf -v now '%(%s)T' -1
  ACCOUNT_LOGINS=() ACCOUNT_LOGINS_LIVE=() ACCOUNT_LOGINS_TRACKED=()
  if [[ -r "$ledger" ]]; then
    while IFS=$'\t' read -r ts acct t state; do
      [[ "$ts" =~ ^[0-9]+$ && -n "$acct" && -n "$t" ]] || continue
      if [[ "$acct" == '*' && "$state" == tracked ]]; then
        ACCOUNT_LOGINS_TRACKED["$t"]="$ts"; continue
      fi
      case "$state" in seen|added|undone) ;; *) continue ;; esac
      if [[ -d "${AUTH_PROFILES_DIR}/${acct}" ]]; then
        ACCOUNT_LOGINS["$acct"$'\t'"$t"]="$ts"$'\t'"$state"
      else
        changed=1
      fi
    done <"$ledger"
  elif [[ ! -e "$ledger" ]]; then
    fresh=1 changed=1
  fi
  # DIVE-8481: a type this ledger has not counted yet is seeded like a fresh box.
  for t in "${ACCOUNT_DEFAULT_TYPES[@]}"; do
    [[ " ${ACCOUNT_LEDGER_BASE_TYPES[*]} " == *" $t "* || -n "${ACCOUNT_LOGINS_TRACKED[$t]:-}" ]] && continue
    seeding["$t"]=1 ACCOUNT_LOGINS_TRACKED["$t"]="$now" changed=1
  done
  _account_logins_now
  for key in ${ACCOUNT_LOGINS_NOW[@]+"${ACCOUNT_LOGINS_NOW[@]}"}; do
    ACCOUNT_LOGINS_LIVE["$key"]=1
    [[ -z "${ACCOUNT_LOGINS[$key]:-}" ]] || continue
    if (( fresh )) || [[ -n "${seeding[${key#*$'\t'}]:-}" ]]; then
      ACCOUNT_LOGINS["$key"]="$now"$'\t'seen
    else
      ACCOUNT_LOGINS["$key"]="$now"$'\t'added
    fi
    changed=1
  done
  (( changed )) || return 0
  _account_logins_write
}

# _account_logins_write — ACCOUNT_LOGINS to the ledger, atomically. Best effort:
# a caller that cannot write it (a seat, a read-only box) still gets its answer.
_account_logins_write() {
  local ledger tmp key
  ledger=$(account_logins_ledger)
  [[ -d "${AUTH_PROFILES_DIR:-}" && -w "${AUTH_PROFILES_DIR}" ]] || return 0
  tmp="${ledger}.tmp.$$"
  {
    for key in "${!ACCOUNT_LOGINS[@]}"; do
      printf '%s\t%s\n' "${ACCOUNT_LOGINS[$key]%%$'\t'*}" "${key}"$'\t'"${ACCOUNT_LOGINS[$key]#*$'\t'}"
    done
    for key in "${!ACCOUNT_LOGINS_TRACKED[@]}"; do
      printf '%s\t*\t%s\ttracked\n' "${ACCOUNT_LOGINS_TRACKED[$key]}" "$key"
    done
  } | sort -n >"$tmp" 2>/dev/null && chmod 600 "$tmp" 2>/dev/null && mv -f "$tmp" "$ledger" 2>/dev/null \
    || rm -f "$tmp" 2>/dev/null
  return 0
}

# account_default_v [type...] — the default login for a new hire (of one of
# the space-separated <type>s, when given): the newest `added` one that is still
# signed in. Left in ACCOUNT_DEFAULT_{ACCOUNT,TYPE,SINCE}; rc 1 when there is
# none, and the caller keeps its own rule. DIVE-8481: a hire path that cannot
# make a seat of every type names the ones it can, so a Gemini default it
# cannot land on is skipped, as before Gemini was counted.
account_default_v() {
  local want="${1:-}" key ts state best_ts=-1 best=""
  ACCOUNT_DEFAULT_ACCOUNT="" ACCOUNT_DEFAULT_TYPE="" ACCOUNT_DEFAULT_SINCE="" ACCOUNT_DEFAULT_PINNED=0
  [[ -n "${AUTH_PROFILES_DIR:-}" && -d "${AUTH_PROFILES_DIR}" ]] || return 1
  account_logins_sync
  # DIVE-7415: the owner's pin first, while it is signed in for that harness.
  if account_default_pin_v; then
    key="$ACCOUNT_PIN_ACCOUNT"$'\t'"$ACCOUNT_PIN_TYPE"
    if [[ -n "${ACCOUNT_LOGINS_LIVE[$key]:-}" ]] && [[ -z "$want" || " $want " == *" $ACCOUNT_PIN_TYPE "* ]]; then
      ACCOUNT_DEFAULT_ACCOUNT="$ACCOUNT_PIN_ACCOUNT" ACCOUNT_DEFAULT_TYPE="$ACCOUNT_PIN_TYPE" ACCOUNT_DEFAULT_PINNED=1
      TZ=UTC printf -v ACCOUNT_DEFAULT_SINCE '%(%Y-%m-%dT%H:%M:%SZ)T' "$ACCOUNT_PIN_SINCE"
      return 0
    fi
  fi
  for key in "${!ACCOUNT_LOGINS[@]}"; do
    ts="${ACCOUNT_LOGINS[$key]%%$'\t'*}" state="${ACCOUNT_LOGINS[$key]#*$'\t'}"
    [[ "$state" == added && -n "${ACCOUNT_LOGINS_LIVE[$key]:-}" ]] || continue
    [[ -z "$want" || " $want " == *" ${key#*$'\t'} "* ]] || continue
    # Two logins first seen in the same second: the one that sorts first wins,
    # so the answer never depends on the hash order.
    if (( ts > best_ts )) || { (( ts == best_ts )) && [[ "$key" < "$best" ]]; }; then
      best_ts=$ts best="$key"
    fi
  done
  [[ -n "$best" ]] || return 1
  ACCOUNT_DEFAULT_ACCOUNT="${best%%$'\t'*}" ACCOUNT_DEFAULT_TYPE="${best#*$'\t'}"
  TZ=UTC printf -v ACCOUNT_DEFAULT_SINCE '%(%Y-%m-%dT%H:%M:%SZ)T' "$best_ts"
  return 0
}

account_default_pin_file() { printf '%s/.default' "${AUTH_PROFILES_DIR}"; }

# account_default_pin_v — the owner's pin, in ACCOUNT_PIN_{ACCOUNT,TYPE,SINCE};
# rc 1 when there is none. A pin whose account directory is gone is removed
# here (best effort, as the ledger), so a new account of the same name never
# inherits it.
ACCOUNT_PIN_ACCOUNT="" ACCOUNT_PIN_TYPE="" ACCOUNT_PIN_SINCE=""
account_default_pin_v() {
  _account_default_pin_read || return 1
  if [[ ! -d "${AUTH_PROFILES_DIR}/${ACCOUNT_PIN_ACCOUNT}" ]]; then
    ACCOUNT_PIN_ACCOUNT="" ACCOUNT_PIN_TYPE="" ACCOUNT_PIN_SINCE=""
    account_default_pin_drop
    return 1
  fi
  return 0
}

_account_default_pin_read() {
  local f ts="" acct="" t=""
  ACCOUNT_PIN_ACCOUNT="" ACCOUNT_PIN_TYPE="" ACCOUNT_PIN_SINCE=""
  f=$(account_default_pin_file)
  [[ -r "$f" ]] || return 1
  IFS=$'\t' read -r ts acct t <"$f" || true
  [[ "$ts" =~ ^[0-9]+$ ]] && valid_profile_name "$acct" && [[ " ${ACCOUNT_DEFAULT_TYPES[*]} " == *" $t "* ]] \
    || return 1
  ACCOUNT_PIN_ACCOUNT="$acct" ACCOUNT_PIN_TYPE="$t" ACCOUNT_PIN_SINCE="$ts"
}

account_default_pin_drop() {
  [[ -w "${AUTH_PROFILES_DIR:-}" ]] && rm -f "$(account_default_pin_file)" 2>/dev/null
  return 0
}

# account_logins_rename <old> <new> — `account rename` keeps the account's
# login history (DIVE-10978). Call account_logins_sync BEFORE the directory
# moves, this after: each "<old>\t<type>" line becomes "<new>\t<type>" with
# its stamp and state. Without it the next sync drops the old name (its
# directory is gone) and stamps the new one `added` now, the newest login,
# so a rename alone made the account the default.
account_logins_rename() {
  local old="$1" new="$2" key moved=0
  for key in "${!ACCOUNT_LOGINS[@]}"; do
    [[ "${key%%$'\t'*}" == "$old" ]] || continue
    ACCOUNT_LOGINS["$new"$'\t'"${key#*$'\t'}"]="${ACCOUNT_LOGINS[$key]}"
    unset 'ACCOUNT_LOGINS[$key]'
    moved=1
  done
  (( moved )) || return 0
  _account_logins_write
}

# account_default_pin_rename <old> <new> — `account rename` keeps the pin on the account.
account_default_pin_rename() {
  _account_default_pin_read || return 0
  [[ "$ACCOUNT_PIN_ACCOUNT" == "$1" ]] || return 0
  _account_default_pin_write "$2" "$ACCOUNT_PIN_TYPE" "$ACCOUNT_PIN_SINCE"
}

_account_default_pin_write() {
  local f tmp
  f=$(account_default_pin_file) tmp="$(account_default_pin_file).tmp.$$"
  printf '%s\t%s\t%s\n' "$3" "$1" "$2" >"$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$f" \
    || { rm -f "$tmp" 2>/dev/null; return 1; }
}

_account_default_json() {
  if account_default_v; then
    jq -cn --arg a "$ACCOUNT_DEFAULT_ACCOUNT" --arg t "$ACCOUNT_DEFAULT_TYPE" --arg s "$ACCOUNT_DEFAULT_SINCE" \
      --argjson p "$( (( ACCOUNT_DEFAULT_PINNED )) && echo true || echo false)" \
      '{account:$a, type:$t, since:$s, pinned:$p}'
  else
    printf 'null\n'
  fi
}

# cmd_account_default — `5dive account default [--json]` names the login new
# hires go to; `5dive account default --undo=<account>:<type>` is the Undo
# beside "New agents will now use ChatGPT": that login stops being the default
# (it stays signed in, and agents on it stay on it), and the one before it is
# the default again. Naming the login, not "the last one", makes a second tap on
# Undo a no-op instead of undoing the login before it too.
#
# DIVE-7415: `5dive account default <account>[:<type>]` pins that login, and it
# stays the default when a newer one is added; with no type, the account's own
# login in claude, codex, grok, antigravity order (DIVE-8481: Gemini last). `--clear` unpins (back to the newest login).
cmd_account_default() {
  local undo="" pin="" clear=0 a
  local usage="usage: 5dive account default [<account>[:<type>] | --clear | --undo=<account>:<type>]"
  for a in "$@"; do
    case "$a" in
      --undo=*) undo="${a#--undo=}" ;;
      --clear) clear=1 ;;
      -*) fail "$E_USAGE" "$usage" ;;
      *) [[ -z "$pin" ]] || fail "$E_USAGE" "$usage"; pin="$a" ;;
    esac
  done
  if [[ -n "$undo" && ( -n "$pin" || $clear -eq 1 ) ]] || [[ -n "$pin" && $clear -eq 1 ]]; then
    fail "$E_USAGE" "$usage"
  fi
  if [[ -n "$pin" ]]; then
    local acct="${pin%%:*}" t="" key
    [[ "$pin" == *:* ]] && t="${pin#*:}"
    valid_profile_name "$acct" && [[ -z "$t" || " ${ACCOUNT_DEFAULT_TYPES[*]} " == *" $t "* ]] \
      || fail "$E_VALIDATION" "usage: 5dive account default <account>[:<type>] (type: ${ACCOUNT_DEFAULT_TYPES[*]})"
    require_root
    [[ -d "${AUTH_PROFILES_DIR}/${acct}" ]] || fail "$E_NOT_FOUND" "no account named '$acct'"
    account_logins_sync
    if [[ -z "$t" ]]; then
      for key in "${ACCOUNT_DEFAULT_TYPES[@]}"; do
        [[ -n "${ACCOUNT_LOGINS_LIVE[$acct$'\t'$key]:-}" ]] && { t="$key"; break; }
      done
      [[ -n "$t" ]] || fail "$E_NOT_FOUND" "account '$acct' holds no ${ACCOUNT_DEFAULT_TYPES[*]} login on this box"
    fi
    [[ -n "${ACCOUNT_LOGINS_LIVE[$acct$'\t'$t]:-}" ]] \
      || fail "$E_NOT_FOUND" "account '$acct' holds no $t login on this box"
    local now; printf -v now '%(%s)T' -1
    _account_default_pin_write "$acct" "$t" "$now" \
      || fail "$E_GENERIC" "could not write $(account_default_pin_file)"
  elif (( clear )); then
    require_root
    account_default_pin_drop
  fi
  if [[ -n "$undo" ]]; then
    local acct="${undo%%:*}" t="${undo#*:}" key
    [[ "$undo" == *:* ]] && valid_profile_name "$acct" && [[ " ${ACCOUNT_DEFAULT_TYPES[*]} " == *" $t "* ]] \
      || fail "$E_VALIDATION" "usage: 5dive account default --undo=<account>:<type> (type: ${ACCOUNT_DEFAULT_TYPES[*]})"
    require_root
    account_logins_sync
    key="$acct"$'\t'"$t"
    [[ -n "${ACCOUNT_LOGINS_LIVE[$key]:-}" ]] \
      || fail "$E_NOT_FOUND" "account '$acct' holds no $t login on this box"
    if [[ "${ACCOUNT_LOGINS[$key]#*$'\t'}" == added ]]; then
      ACCOUNT_LOGINS["$key"]="${ACCOUNT_LOGINS[$key]%%$'\t'*}"$'\t'undone
      _account_logins_write
    fi
  fi
  local cur; cur=$(_account_default_json)
  if (( JSON_MODE )); then
    jq -cn --argjson d "$cur" '{ok:true, data:$d}'
  elif [[ "$cur" == null ]]; then
    echo "No login added since this box started counting: each hire path keeps its own rule."
  else
    jq -r 'if .pinned then "New agents use \(.account) (\(.type)), set as the default \(.since)."
           else "New agents use \(.account) (\(.type)), added \(.since)." end' <<<"$cur"
  fi
}

# cmd_account_list is on the hot path for /account in the telegram plugin (a
# 3s-budgeted `5dive account list --json`) and for the new-agent wizard's
# profile tiles. It used to fork jq once per account for the row accumulator,
# once per authed type for the signins accumulator, and re-read the whole
# registry per account via account_agents_bound — a spawn count that GROWS with
# the fleet, which is what pushed it past the plugin's budget on slow boxes.
#
# Now: each account contributes one tab-separated record
#   <name> \t <types,csv> \t <custom> \t <codex-route> \t <type> \t <signin-json>…
# built with shell builtins only, and ONE jq pass assembles every row, joins
# the bound-agent index from a SINGLE registry read, and emits the array.
# Per-account spawns left: account_signin_detail's, and only for authed types.
# DIVE-3088. DIVE-6985: that is one `date` per authed type now (hermes and
# openclaw add their jq reads), with no `$( )` around the call.
cmd_account_list() {
  [[ $# -eq 0 ]] || fail "$E_USAGE" "usage: 5dive account list"
  # DIVE-6430: a standard seat cannot read the other profiles' credential files,
  # so its own run lists every account but its current one with types:[] and the
  # telegram /account picker drops them all. It reads the list over its grant.
  _self_account_eligible && _self_account_cross list
  ensure_state_ro
  local rows name t detail rec csv
  local -a recs=() fields=() atypes=()
  ACCOUNT_LOGINS_NOW=()
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    # Copy out of the global before iterating it: nothing in the loop body calls
    # account_types_authed* today, but a callee that did would rewrite the list
    # being walked.
    account_types_authed_arr "$name"
    atypes=(${ACCOUNT_TYPES_AUTHED[@]+"${ACCOUNT_TYPES_AUTHED[@]}"})
    printf -v csv '%s,' ${atypes[@]+"${atypes[@]}"}
    # DIVE-8170: field 3 is the account's «Your own AI» record, or empty.
    account_custom_v "$name"
    # DIVE-10453: field 4 is its Codex route (included AI), or empty.
    account_codex_route_v "$name"
    fields=("$name" "${csv%,}" "$ACCOUNT_CUSTOM" "$ACCOUNT_CODEX_ROUTE")
    if [[ "$name" != demo-ai && "$name" != default ]]; then
      for t in ${atypes[@]+"${atypes[@]}"}; do
        [[ " ${ACCOUNT_DEFAULT_TYPES[*]} " == *" $t "* ]] && ACCOUNT_LOGINS_NOW+=("$name"$'\t'"$t")
      done
    fi
    # Build per-type signin details so the new-agent wizard's profile tiles
    # can show "Anthropic · claude-sonnet-4-5 · signed in May 12" instead of
    # all three orphan profiles reading identically as "Not used yet".
    for t in ${atypes[@]+"${atypes[@]}"}; do
      account_signin_detail_v "$name" "$t"
      detail="$ACCOUNT_SIGNIN_DETAIL"
      [[ "$detail" != "{}" ]] || continue
      fields+=("$t" "$detail")
    done
    printf -v rec '%s\t' "${fields[@]}"
    recs+=("${rec%$'\t'}")
  done < <(account_each)
  # DIVE-7152: the row new hires go to carries `default: <type>`; DIVE-7415:
  # and `pinned: true` when the owner set it.
  ACCOUNT_LOGINS_PRESCANNED=1
  account_default_v || true
  ACCOUNT_LOGINS_PRESCANNED=0
  # DIVE-8207: and `undone: [<type>]` on a row whose login the owner took the
  # default off with Undo. A caller with its own fallback (the partner API picks
  # the client's newest Claude when no login is marked) must skip it, or Undo
  # hands the default straight back to the login it was undoing.
  local undone="" key
  for key in "${!ACCOUNT_LOGINS[@]}"; do
    [[ "${ACCOUNT_LOGINS[$key]#*$'\t'}" == undone ]] && undone+="$key"$'\n'
  done
  rows=$(printf '%s\n' ${recs[@]+"${recs[@]}"} | jq -Rsc --argjson reg "$(registry_read)" \
    --arg da "$ACCOUNT_DEFAULT_ACCOUNT" --arg dt "$ACCOUNT_DEFAULT_TYPE" --arg dp "$ACCOUNT_DEFAULT_PINNED" \
    --arg ud "$undone" '
    ( $ud | split("\n") | map(select(length > 0) | split("\t"))
      | reduce .[] as $p ({}; .[$p[0]] = ((.[$p[0]] // []) + [$p[1]] | sort)) ) as $undone
    |
    # bound-agent index: profile -> [agent], from ONE registry read. Mirrors
    # account_agents_bound s select(.value.authProfile == $p), per profile.
    ( ($reg.agents // {}) | to_entries
      | reduce .[] as $e ({};
          ($e.value.authProfile // null) as $p
          | if ($p | type) != "string" then . else .[$p] = ((.[$p] // []) + [$e.key]) end)
    ) as $bound
    | split("\n") | map(select(length > 0))
    | map(split("\t")
          | .[0] as $n
          | .[2] as $custom
          | .[3] as $croute
          | .[4:] as $sig
          | { name:  $n,
              types: (if .[1] == "" then [] else (.[1] | split(",")) end),
              agents: ($bound[$n] // []),
              signins: (reduce range(0; ($sig | length); 2) as $i
                          ({}; .[$sig[$i]] = ($sig[$i + 1] | fromjson))) }
            + (if ($custom // "") != "" then {custom: ($custom | fromjson)} else {} end)
            + (if ($croute // "") != "" then {codexRoute: ($croute | fromjson)} else {} end)
            + (if $da != "" and $n == $da then {default: $dt} else {} end)
            + (if $da != "" and $n == $da and $dp == "1" then {pinned: true} else {} end)
            + (if $undone[$n] then {undone: $undone[$n]} else {} end))')
  if (( JSON_MODE )); then
    echo "$rows" | jq -c '{ok:true, data: .}'
  else
    echo "$rows" | jq -r '
      def fmt(a): if (a | length) == 0 then "-" else (a | join(",")) end;
      if length == 0 then "no accounts" else
        (["NAME","TYPES","AGENTS"] | @tsv),
        (.[] | [.name, fmt(.types), (.agents | length | tostring)] | @tsv)
      end' | column -t -s $'\t'
  fi
}

# usage_agent_home <agent> — resolve the agent user's home dir (where its
# statusline cache lives) from passwd, falling back to /home/agent-<name>.
usage_agent_home() {
  local agent="$1" home
  home=$(getent passwd "agent-${agent}" 2>/dev/null | cut -d: -f6)
  [[ -n "$home" ]] && { printf '%s\n' "$home"; return; }
  printf '/home/agent-%s\n' "$agent"
}

# usage_agent_type <agent> — the registered runtime type (default claude).
usage_agent_type() {
  local reg
  reg=$(registry_read 2>/dev/null) || reg=""
  [[ -n "$reg" ]] || { printf 'claude'; return 0; }
  jq -r --arg a "$1" '.agents[$a].type // "claude"' <<<"$reg" 2>/dev/null || printf 'claude'
}

# usage_read_ratelimits <agent> — emit a compact JSON object
#   {asOf, fiveHourPct, fiveResetsAt, sevenDayPct, sevenResetsAt}
# from the agent's statusline cache (the JSON Claude Code hands its
# statusline, mirrored to ~/.claude/statusline-last.json by statusline.sh).
# asOf is the cache file's mtime (epoch) — the cache carries no own timestamp,
# and mtime is when the live limits were last observed. Emits nothing when
# there's no readable cache or no rate_limits block: an agent that hasn't
# rendered its statusline since boot, or a non-claude type whose CLI doesn't
# surface Anthropic 5h/7d limits.
#
# DIVE-3968: a CODEX seat never writes that cache — its limits live in its
# session rollout — so for a codex-typed seat the same shape is read from there
# (src/lib/codex_quota.sh). The type comes from the registry, never from which
# directories happen to exist (DIVE-4034).
#
# DIVE-10825: an ANTIGRAVITY seat likewise never writes a Claude statusline —
# its Google plan limits (5h / weekly) come from `agy usage --json` via
# src/lib/antigravity_quota.sh (cached per seat, run as the seat user).
usage_read_ratelimits() {
  local agent="$1" type="${2:-}" cache mtime
  # DIVE-6985: a caller that already read the registry passes the type, so this
  # does not re-read it per seat.
  [[ -n "$type" ]] || type=$(usage_agent_type "$agent")
  if [[ "$type" == "antigravity" ]] && declare -f antigravity_quota_read_seat >/dev/null 2>&1; then
    antigravity_quota_read_seat "$agent" "$(usage_agent_home "$agent")"
    return 0
  fi
  if [[ "$type" == "codex" ]] && declare -f codex_quota_read >/dev/null 2>&1; then
    # DIVE-10584: a Codex seat on its own provider has no OpenAI window, so no
    # reading at all (unmeasured, like a non-claude type), never an old one.
    if declare -f codex_seat_has_openai_window >/dev/null 2>&1 \
       && ! codex_seat_has_openai_window "$(usage_agent_home "$agent")"; then
      return 0
    fi
    # DIVE-9650: the seat's measured early reset counts here too.
    if declare -f codex_quota_read_seat >/dev/null 2>&1; then
      codex_quota_ratelimits "$(codex_quota_read_seat "$agent" "$(usage_agent_home "$agent")")"
    else
      codex_quota_ratelimits "$(codex_quota_read "$(usage_agent_home "$agent")")"
    fi
    return 0
  fi
  cache="$(usage_agent_home "$agent")/.claude/statusline-last.json"
  [[ -s "$cache" ]] || return 0
  mtime=$(stat -c %Y "$cache" 2>/dev/null) || return 0
  jq -c --argjson at "$mtime" '
    (.rate_limits // {}) as $r
    | ($r.five_hour // {}) as $f
    | ($r.seven_day // {}) as $s
    | if ($f.used_percentage == null and $s.used_percentage == null)
      then empty
      else {
        asOf: $at,
        fiveHourPct:   ($f.used_percentage // null),
        fiveResetsAt:  ($f.resets_at // null),
        sevenDayPct:   ($s.used_percentage // null),
        sevenResetsAt: ($s.resets_at // null)
      } end' "$cache" 2>/dev/null
}

# account_best_ratelimits <account> — freshest statusline rate-limit JSON across
# the account's bound agents (same selection cmd_account_usage uses), or empty
# when no bound agent has a readable cache. Emits the usage_read_ratelimits shape
# ({asOf, fiveHourPct, ...}). Caller must be root to read sibling agent homes.
account_best_ratelimits() {
  local account="$1" agents agent rl at best best_at=-1
  agents=$(account_agents_bound "$account")
  while IFS= read -r agent; do
    [[ -n "$agent" ]] || continue
    rl=$(usage_read_ratelimits "$agent") || continue
    [[ -n "$rl" ]] || continue
    at=$(jq -r '.asOf // -1' <<<"$rl")
    if [[ "$at" =~ ^[0-9]+$ ]] && (( at > best_at )); then
      best_at=$at; best="$rl"
    fi
  done < <(jq -r '.[]' <<<"$agents")
  printf '%s' "${best:-}"
}

# account_has_live_headroom <account> — exit 0 when the account's FRESHEST cache
# was rendered recently (within HEADROOM_FRESH_SECS) AND both observed windows
# are below HEADROOM_MAX_PCT. Used by rotation to override a STALE cooldown: if
# an agent on that account rendered a low-usage statusline minutes ago, the
# account genuinely has capacity regardless of a leftover cooldown epoch. A
# missing/old/high cache → non-zero (don't override — fail safe to the cooldown).
HEADROOM_FRESH_SECS="${HEADROOM_FRESH_SECS:-600}"   # 10 min
HEADROOM_MAX_PCT="${HEADROOM_MAX_PCT:-90}"
# DIVE-6121: a seat that moved for a usage wall does not move for another one
# inside this window — the second wall means the destination was not what it
# measured, and chaining only bounces the seat across the pool.
ROTATION_WALL_CHAIN_SECS="${ROTATION_WALL_CHAIN_SECS:-1800}"
[[ "$ROTATION_WALL_CHAIN_SECS" =~ ^[0-9]+$ ]] || ROTATION_WALL_CHAIN_SECS=1800
#
# DIVE-6149: both readers below take the TRUSTED reading. A seat that just moved
# for a wall still holds the 100% cache it rendered on the account it left, and
# read through account_best_ratelimits that cache — fresh by mtime — made its NEW
# account look walled to every seat after it in the same tick.
account_has_live_headroom() {
  local account="$1" rl now
  rl=$(account_trusted_ratelimits "$account")
  [[ -n "$rl" ]] || return 1
  now=$(date +%s)
  jq -e --argjson now "$now" --argjson fresh "$HEADROOM_FRESH_SECS" \
        --argjson max "$HEADROOM_MAX_PCT" '
    # Fresh: cache mtime within the window. 5h must be present and under max;
    # 7d may be null (not always surfaced) but if present must also be under max.
    (.asOf != null and ($now - .asOf) <= $fresh)
    and (.fiveHourPct != null and .fiveHourPct < $max)
    and (.sevenDayPct == null or .sevenDayPct < $max)
  ' <<<"$rl" >/dev/null 2>&1
}

# account_near_wall_state <account> — print near | clear | unmeasured.
#
# Dispatch-boundary rotation needs the inverse question from destination
# selection, but `! account_has_live_headroom` is not that inverse: it folds a
# missing/stale cache together with a measured full account.  Rotating on that
# collapse would make every unmeasured account look exhausted.  Require the same
# fresh 5h observation as the destination fence, then call the current profile
# near its wall when either observed window is at/above HEADROOM_MAX_PCT.
account_near_wall_state() {
  local account="$1" rl now
  rl=$(account_trusted_ratelimits "$account")
  [[ -n "$rl" ]] || { printf 'unmeasured'; return 0; }
  now=$(date +%s)
  jq -r --argjson now "$now" --argjson fresh "$HEADROOM_FRESH_SECS" \
        --argjson max "$HEADROOM_MAX_PCT" '
    if ((.asOf | type) != "number")
       or (($now - .asOf) > $fresh)
       or ((.fiveHourPct | type) != "number")
    then "unmeasured"
    elif (.fiveHourPct >= $max)
         or (((.sevenDayPct | type) == "number") and (.sevenDayPct >= $max))
    then "near"
    else "clear"
    end
  ' <<<"$rl" 2>/dev/null || printf 'unmeasured'
}

# DIVE-6149: an account NOBODY is on has no fresh statusline, so the live fence
# above never passes it, and evacuating an account made it dark until something
# unmeasured landed a seat there. Measured 2026-10-13: mp's 5h window reset at
# 03:00Z and sat empty for 3h20m while nine walled seats piled onto mark.
#
# account_remembered_reading <account> — the newest reading ever taken of the
# account, at any age: the trusted bound-seat caches (a seat's cache from its
# PREVIOUS account is skipped) and the reading remembered on the account itself
# (usage.json, written by the usage publisher and the balance probe).
account_remembered_reading() {
  local account="$1" best rec rl at best_at=-1
  best=$(account_trusted_ratelimits "$account" 2>/dev/null) || best=""
  [[ -n "$best" ]] && { best_at=$(jq -r '.asOf // -1' <<<"$best" 2>/dev/null) || best_at=-1; }
  [[ "$best_at" =~ ^[0-9]+$ ]] || best_at=-1
  rec=$(account_usage_record_path "$account")
  if [[ -r "$rec" ]]; then
    rl=$(jq -c '{asOf, fiveHourPct: (.fiveHour.pct // null), fiveResetsAt: (.fiveHour.resetsAt // null),
                 sevenDayPct: (.sevenDay.pct // null), sevenResetsAt: (.sevenDay.resetsAt // null)}' \
           "$rec" 2>/dev/null) || rl=""
    if [[ -n "$rl" ]]; then
      at=$(jq -r '.asOf // -1' <<<"$rl" 2>/dev/null) || at=-1
      [[ "$at" =~ ^[0-9]+$ ]] && (( at > best_at )) && best="$rl"
    fi
  fi
  printf '%s' "${best:-}"
}

# account_remembered_room <account> — exit 0 when that remembered reading PROVES
# room now, whatever its age: its 5h window has reset since it was taken (so 5h
# is known to be ~0), and its 7d window has either reset too or read under
# HEADROOM_MAX_PCT with its reset still ahead (7d only grows inside a window, so
# an old reading under the bar is a floor, and the reset ahead pins the window).
# A reading with either reset unknown proves nothing.
#
# account_remembered_room_reading <account> prints what that proof implies NOW,
# in the usage_read_ratelimits shape (5h 0, 7d 0 if its window reset too, else
# the remembered floor; asOf now, remembered:true), or nothing when there is no
# proof. Balance mode ranks a dark account on it when the live probe is down.
account_remembered_room_reading() {
  local account="$1" rl now
  rl=$(account_remembered_reading "$account")
  [[ -n "$rl" ]] || return 0
  now=$(date +%s)
  jq -c --argjson now "$now" --argjson max "$HEADROOM_MAX_PCT" '
    select(((.fiveResetsAt | type) == "number") and (.fiveResetsAt <= $now)
           and ((.sevenResetsAt | type) == "number")
           and ((.sevenResetsAt <= $now)
                or (((.sevenDayPct | type) == "number") and (.sevenDayPct < $max))))
    | {asOf: $now, fiveHourPct: 0, fiveResetsAt: null,
       sevenDayPct: (if .sevenResetsAt <= $now then 0 else .sevenDayPct end),
       sevenResetsAt: (if .sevenResetsAt <= $now then null else .sevenResetsAt end),
       remembered: true, rememberedAt: .asOf}
  ' <<<"$rl" 2>/dev/null
}
account_remembered_room() {
  [[ -n "$(account_remembered_room_reading "$1")" ]]
}

# DIVE-6210: a statusline can carry seven_day and NO five_hour block, and every
# reader above needs a 5h number, so a seat-bound account rendering that shape
# is unmeasured forever. Measured 2026-10-14 04:42Z: mp-team's freshest cache
# (ads) read 7d 69% and no 5h; four walled seats on mark were told "no measured
# destination has headroom" from 04:39Z until lodar moved them by hand at 04:55Z,
# and they ran on mp-team. The live probe was wired to balance mode only.
#
# account_probed_headroom <account> — ask the provider (account_live_ratelimits),
# remember the reading on the account (source=probe, so the next boundary within
# HEADROOM_FRESH_SECS reads it instead of paying again), and exit 0 when both
# windows read under HEADROOM_MAX_PCT. No answer is no verdict, never 0%.
account_probed_reading() {
  local account="$1" live
  live=$(account_live_ratelimits "$account")
  [[ -n "$live" ]] || return 0
  account_usage_remember "$account" "$(jq -c '{
    fiveHour: {pct: .fiveHourPct, resetsAt: .fiveResetsAt},
    sevenDay: {pct: .sevenDayPct, resetsAt: .sevenResetsAt},
    asOf, source: "probe", remembered: false}' <<<"$live")"
  printf '%s' "$live"
}
account_probed_headroom() {
  local rl
  rl=$(account_probed_reading "$1")
  [[ -n "$rl" ]] || return 1
  jq -e --argjson max "$HEADROOM_MAX_PCT" '
    ((.fiveHourPct | type) == "number") and (.fiveHourPct < $max)
    and ((.sevenDayPct | type) == "number") and (.sevenDayPct < $max)
  ' <<<"$rl" >/dev/null 2>&1
}

# rotation_live_headroom_candidates <json-array> — preserve candidate order but
# keep only profiles with a capacity verdict: a fresh measurement under the bar,
# or (DIVE-6149) no fresh measurement at all and a remembered reading that
# proves room, or (DIVE-6210) no fresh measurement and a live probe under the
# bar. A FRESH reading always decides — an account measured at its wall is
# never a destination, whatever it remembers.
rotation_live_headroom_candidates() {
  local candidates="$1" measured="[]" cand
  while IFS= read -r cand; do
    [[ -n "$cand" ]] || continue
    if account_has_live_headroom "$cand" \
       || { [[ "$(account_near_wall_state "$cand")" == "unmeasured" ]] \
            && { account_remembered_room "$cand" || account_probed_headroom "$cand"; }; }; then
      measured=$(jq -cn --argjson acc "$measured" --arg a "$cand" '$acc + [$a]')
    fi
  done < <(jq -r '.[]' <<<"$candidates")
  printf '%s' "$measured"
}

# rotation_spread_candidates <reg> <candidates-json> — DIVE-6149 stampede
# damping. Every seat leaving a wall in the same window reads the same numbers
# and picked the same first destination: nine seats burned mark's 5h in ~20
# minutes. Each move re-points the binding in the registry under the registry
# lock, so the NEXT seat's read already counts the ones moved before it this
# tick. Stable sort by seats bound to each destination, fewest first; the
# incoming order (pool preference, or the balance order) breaks ties.
rotation_spread_candidates() {
  local reg="$1" candidates="$2"
  jq -c --argjson c "$candidates" '
    (reduce (.agents // {} | to_entries[] | .value.authProfile // empty) as $p ({}; .[$p] += 1)) as $bound
    | [ $c | to_entries[] | {name: .value, i: .key, n: ($bound[.value] // 0)} ]
    | sort_by([.n, .i]) | map(.name)' <<<"$reg" 2>/dev/null || printf '%s' "$candidates"
}

# ---------------------------------------------------------------------------
# DIVE-6106 — BALANCE MODE. The near-wall path above moves a seat only once its
# account reads >= HEADROOM_MAX_PCT, so accounts drain one after another: one is
# walled while another sits at 20% weekly, and every seat leaving the walled one
# lands on the same first-measured destination and bursts its 5h window.
#
# Balance mode moves a seat at a task boundary when its account's 7d% is more
# than ROTATION_BALANCE_GAP_PCT above the least-used account that still has 5h
# room. Weekly is the budget that runs out; 5h is the burst guard. It runs from
# the heartbeat's dispatch boundary and nowhere else, and only when the boundary
# facts the heartbeat hands in say the restart costs nothing: the seat is idle
# with no live shell, the wake is fresh (a /clear anyway), and the row has never
# been started (a 45-minute reclaim puts a row back to todo while its seat keeps
# working — that is not a boundary). A non-fresh seat (main, marketing) is
# therefore never balance-moved; it keeps the near-wall path only.
#
# The numbers, written down (the row asked for N to be picked and stated):
#   GAP 15     — 7d points above the least-used account before a move. Below
#                ~10 a seat's own week of work flips the order and it thrashes.
#   FIVE_FLOOR 60 — never move onto an account whose 5h reads >= this. Leaves
#                room for the arriving seat's burst (2026-08-30: two seats onto
#                one destination read 102% 5h within 90 minutes).
#   TIE 5      — destinations within 5 points of the lowest 7d count as tied and
#                the one with the fewest ACTIVE seats (an in_progress row) wins.
#                An exact-equality tie almost never happens on real readings, so
#                an exact tie-break would never spread a stampede.
#   SEAT_MIN 3h — at most one balance move per seat per 3h.
#   One balance move fleet-wide per heartbeat tick (the caller enforces it).
ROTATION_BALANCE_GAP_PCT="${ROTATION_BALANCE_GAP_PCT:-15}"
ROTATION_BALANCE_FIVE_FLOOR_PCT="${ROTATION_BALANCE_FIVE_FLOOR_PCT:-60}"
ROTATION_BALANCE_TIE_PCT="${ROTATION_BALANCE_TIE_PCT:-5}"
ROTATION_BALANCE_SEAT_MIN_SECS="${ROTATION_BALANCE_SEAT_MIN_SECS:-10800}"
# The probe's model: the current haiku from src/lib/models.sh unless overridden
# (DIVE-6788). Read when the probe runs, so this file still sources on its own.
ROTATION_PROBE_MODEL="${ROTATION_PROBE_MODEL:-}"

# The decision, as jq defs, so the production call and the week-long simulation
# harness (tests/rotation_balance_unit.sh) run the SAME text — a simulator with
# its own copy of the rule would grade the copy.
#
# rank: input an array of {name, sevenPct, activeSeats}; output it ordered by
#   preference — tied band (within tie of the lowest 7d) first, fewest active
#   seats inside the band, then lowest 7d, then name for determinism.
# decide: input {current, now, seatLastMoveAt, fleetMoved, boundary:{idle,fresh,
#   newTask}, accounts:[{name, fivePct, sevenPct, asOf, activeSeats}], knobs:{gap,
#   fiveFloor, tie, seatMinSecs, freshSecs, maxPct}}; output {move, from, to,
#   fromSeven, toSeven, reason}.
ROTATION_BALANCE_JQ='
def balance_rank($tie):
  map(. + {_s: (if (.sevenPct | type) == "number" then .sevenPct else 1000 end)})
  | (map(._s) | min) as $lo
  | sort_by([ (if ._s <= ($lo + $tie) then 0 else 1 end),
              (if ._s <= ($lo + $tie) then (.activeSeats // 0) else 0 end),
              ._s, .name ])
  | map(del(._s));
def balance_gate:
  . as $in | $in.knobs as $k
  | if ($in.boundary.idle != true) then
      {move:false, reason:"not at a boundary: the seat is mid-turn or still has a live shell"}
    elif ($in.boundary.fresh != true) then
      {move:false, reason:"non-fresh wake: the restart would drop the seat'"'"'s accumulated context"}
    elif ($in.boundary.newTask != true) then
      {move:false, reason:"the row was already started: a reclaim is not a task boundary"}
    elif ($in.fleetMoved == true) then
      {move:false, reason:"fleet damping: this tick already made its one balance move"}
    elif ((($in.seatLastMoveAt | type) == "number") and (($in.now - $in.seatLastMoveAt) < $k.seatMinSecs)) then
      {move:false, reason:"seat damping: last balance move \($in.now - $in.seatLastMoveAt)s ago (< \($k.seatMinSecs)s)"}
    else null end;
def balance_pick:
  . as $in | $in.knobs as $k
  | ($in.accounts | map(. + {fresh: (((.asOf | type) == "number") and (($in.now - .asOf) <= $k.freshSecs)
                                     and ((.sevenPct | type) == "number") and ((.fivePct | type) == "number"))})) as $acc
  | ([ $acc[] | select(.name == $in.current) ] | first) as $cur
  | if ($cur == null) or ($cur.fresh | not) then
      {move:false, reason:"current account reading is unmeasured or stale"}
    else
      ([ $acc[] | select(.name != $in.current and .fresh
                         and .fivePct < $k.fiveFloor and .sevenPct < $k.maxPct) ]) as $dest
      | if ($dest | length) == 0 then
          {move:false, fromSeven:$cur.sevenPct,
           reason:"no other account has a fresh reading under the \($k.fiveFloor)% 5h burst floor"}
        else
          ($dest | balance_rank($k.tie) | first) as $best
          | ([ $dest[] | .sevenPct ] | min) as $lo
          | if ($cur.sevenPct - $lo) > $k.gap then
              {move:true, to:$best.name, fromSeven:$cur.sevenPct, toSeven:$best.sevenPct,
               reason:"7d gap \($cur.sevenPct - $lo) > \($k.gap) (least-used under the 5h floor reads \($lo)%); destination has \($best.activeSeats // 0) active seat(s)"}
            else
              {move:false, fromSeven:$cur.sevenPct, toSeven:$best.sevenPct,
               reason:"within gap: 7d \($cur.sevenPct)% vs least-used \($lo)% (<= \($k.gap))"}
            end
        end
    end;
def balance_decide:
  . as $in
  | (balance_gate // balance_pick)
  | . + {from: $in.current} | .to = (.to // null);
'

# rotation_balance_decide <input-json> — run the pure decision. Prints the
# {move, from, to, fromSeven, toSeven, reason} object.
rotation_balance_decide() {
  jq -c "${ROTATION_BALANCE_JQ} balance_decide" <<<"$1"
}

# rotation_balance_rank_names <accounts-json> — names in balance preference order.
rotation_balance_rank_names() {
  jq -c --argjson tie "$ROTATION_BALANCE_TIE_PCT" \
    "${ROTATION_BALANCE_JQ} if length == 0 then [] else balance_rank(\$tie) | map(.name) end" <<<"$1"
}

# account_trusted_ratelimits <account> — the account's freshest reading that
# was actually rendered UNDER this account. account_best_ratelimits takes any
# bound seat's statusline cache, and a seat that just moved still holds the
# cache it rendered on its previous account until its next turn — 2026-10-03,
# mark's 98%/7d with identical resetsAt landed on a 0% orbit and held the
# pacer. So a cache older than the seat's newest binding event is skipped. A
# reading from the live-header probe (account_live_ratelimits, source=probe in
# the account's usage.json) competes on asOf like any seat's.
account_trusted_ratelimits() {
  local account="$1" agents agent rl at since best="" best_at=-1 rec
  agents=$(account_agents_bound "$account" 2>/dev/null) || agents="[]"
  while IFS= read -r agent; do
    [[ -n "$agent" ]] || continue
    rl=$(usage_read_ratelimits "$agent" 2>/dev/null) || continue
    [[ -n "$rl" ]] || continue
    at=$(jq -r '.asOf // -1' <<<"$rl")
    [[ "$at" =~ ^[0-9]+$ ]] || continue
    since=""
    declare -F account_binding_since >/dev/null 2>&1 && since=$(account_binding_since "$agent")
    if [[ "$since" =~ ^[0-9]+$ ]] && (( at < since )); then
      continue   # rendered on the seat's PREVIOUS account
    fi
    if (( at > best_at )); then best_at=$at; best="$rl"; fi
  done < <(jq -r '.[]' <<<"$agents")
  rec=$(account_usage_record_path "$account")
  if [[ -r "$rec" ]]; then
    rl=$(jq -c 'select(.source == "probe" or (.source == "poll" and .pollError == null)) | {
          asOf, fiveHourPct: (.fiveHour.pct // null), fiveResetsAt: (.fiveHour.resetsAt // null),
          sevenDayPct: (.sevenDay.pct // null), sevenResetsAt: (.sevenDay.resetsAt // null)}' "$rec" 2>/dev/null) || rl=""
    if [[ -n "$rl" ]]; then
      at=$(jq -r '.asOf // -1' <<<"$rl")
      [[ "$at" =~ ^[0-9]+$ ]] && (( at > best_at )) && { best_at=$at; best="$rl"; }
    fi
  fi
  printf '%s' "$best"
}

# account_live_ratelimits <account> — ask the provider directly: one 1-token
# Haiku call on the account's own token, reading the
# anthropic-ratelimit-unified-5h/7d-utilization (+ -reset) headers. Prints the
# usage_read_ratelimits shape, or nothing on any failure (no token, no headers):
# an absent reading is unmeasured, never 0%. The status code is NOT the test: a
# walled account answers 429 WITH both utilization headers (5h 1.0, measured on
# mp-team 2026-10-12) and that is a real 100% reading; the bare-call 429 carries
# no headers at all and stays unmeasured.
#
# The call MUST carry the Claude Code system prompt and the oauth beta header —
# a bare call with an OAuth token returns 429 "Error" with no headers on every
# account, healthy ones included (main, 2026-10-12). The token goes to curl on
# stdin (-K -), never argv. The seam _ROTATION_PROBE_CMD prints raw response
# headers for a harness; it is never set in production.
#
# DIVE-6713: max_tokens is 0. The provider answers 200 with an empty content
# and the same utilization headers (measured on 4 accounts 2026-10-22), so the
# probe produces no output token at all; ~22 input tokens remain.
account_live_ratelimits() {
  local account="$1" hdrs now
  now=$(date +%s)
  hdrs=$(account_probe_headers "$account")
  account_ratelimits_from_headers "$now" <<<"$hdrs"
}

# account_probe_headers <account> — the raw response headers of that probe, the
# status line included, or nothing when the account has no Claude login token
# or the call got no answer. The token never leaves this function.
account_probe_headers() {
  local account="$1" hdrs env tok body
  if [[ -n "${_ROTATION_PROBE_CMD:-}" ]]; then
    "${_ROTATION_PROBE_CMD}" "$account" 2>/dev/null || true
    return 0
  fi
  env="${AUTH_PROFILES_DIR}/${account}/combined.env"
  [[ -r "$env" ]] || return 0
  tok=$(sed -n 's/^CLAUDE_CODE_OAUTH_TOKEN=//p' "$env" 2>/dev/null | head -1)
  tok="${tok%\"}"; tok="${tok#\"}"; tok="${tok%\'}"; tok="${tok#\'}"
  [[ -n "$tok" ]] || return 0
  body=$(mktemp 2>/dev/null) || return 0
  jq -cn --arg m "${ROTATION_PROBE_MODEL:-$(model_latest haiku)}" \
    '{model:$m, max_tokens:0,
      system:"You are Claude Code, Anthropic'"'"'s official CLI for Claude.",
      messages:[{role:"user", content:"hi"}]}' >"$body"
  hdrs=$(printf 'header = "authorization: Bearer %s"\n' "$tok" \
    | curl -sS -m 20 -o /dev/null -D - -K - \
        -H "anthropic-version: 2023-06-01" \
        -H "anthropic-beta: oauth-2025-04-20" \
        -H "content-type: application/json" \
        --data-binary @"$body" https://api.anthropic.com/v1/messages 2>/dev/null) || hdrs=""
  rm -f "$body"
  tok=""
  printf '%s' "$hdrs"
}

# account_ratelimits_from_headers <now> — stdin: probe headers. Prints the
# usage_read_ratelimits shape, or nothing when either utilization is missing.
account_ratelimits_from_headers() {
  local now="$1" hdrs
  hdrs=$(cat)
  [[ -n "$hdrs" ]] || return 0
  awk -v now="$now" '
    { sub(/\r$/, "") }
    tolower($1) == "anthropic-ratelimit-unified-5h-utilization:" { f = $2 }
    tolower($1) == "anthropic-ratelimit-unified-7d-utilization:" { s = $2 }
    tolower($1) == "anthropic-ratelimit-unified-5h-reset:"       { fr = $2 }
    tolower($1) == "anthropic-ratelimit-unified-7d-reset:"       { sr = $2 }
    END {
      if (f == "" || s == "") exit 0
      printf "{\"asOf\":%d,\"fiveHourPct\":%d,\"fiveResetsAt\":%s,\"sevenDayPct\":%d,\"sevenResetsAt\":%s}\n",
        now, f * 100 + 0.5, (fr == "" ? "null" : fr), s * 100 + 0.5, (sr == "" ? "null" : sr)
    }' <<<"$hdrs"
}

# ---------------------------------------------------------------------------
# DIVE-6713 — POLL EVERY CLAUDE ACCOUNT, NOT ONLY THE BUSY ONES.
#
# `account usage` takes the freshest statusline a bound seat rendered, and a
# seat renders only when it takes a turn, so an account with no busy seat had
# no current number (2026-10-22 02:10Z: rio and mp read `- (remembered)`).
#
# The usage panel's own endpoint (GET /api/oauth/usage) reads zero tokens, but
# it needs the `user:profile` scope and every account here is signed in with a
# long-lived `CLAUDE_CODE_OAUTH_TOKEN`, which carries `user:inference` only:
# 403 oauth_scope_insufficient, measured on rio. So the poll is the header
# probe above: no seat, no session file, no output token, ~22 input tokens.
# On an account nobody has used for 5h that call opens the 5h window, the same
# thing a seat's first turn would do; it moves the percentage by nothing the
# provider prints (two decimals).
#
# Those tokens cannot be refreshed, so constraint 1 of the row (never refresh
# outside Claude Code) holds by construction: there is nothing to refresh. A
# rejected token is shown STALE with its age and the reason, never 0%.
#
# account_poll_targets — the accounts with a Claude login token.
account_poll_targets() {
  local name
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    grep -q '^CLAUDE_CODE_OAUTH_TOKEN=.' "${AUTH_PROFILES_DIR}/${name}/combined.env" 2>/dev/null \
      && printf '%s\n' "$name"
  done < <(account_each)
}

# account_poll_one <account> — one poll. Writes the reading onto the account
# (usage.json, source=poll) and appends it to the history; on a failure keeps
# the last numbers and records why. Prints one log line, never a token.
account_poll_one() {
  local account="$1" hdrs code rl now rec why
  now=$(date +%s)
  hdrs=$(account_probe_headers "$account")
  rl=$(account_ratelimits_from_headers "$now" <<<"$hdrs")
  if [[ -n "$rl" ]]; then
    account_usage_remember "$account" "$(jq -c '{
      fiveHour: {pct: .fiveHourPct, resetsAt: .fiveResetsAt},
      sevenDay: {pct: .sevenDayPct, resetsAt: .sevenResetsAt},
      asOf, source: "poll", remembered: false}' <<<"$rl")"
    if declare -F account_usage_sample_record >/dev/null 2>&1; then
      account_usage_sample_record "$account" "$now" \
        "$(jq -r '.fiveHourPct // empty' <<<"$rl")" "$(jq -r '.fiveResetsAt // empty' <<<"$rl")" \
        "$(jq -r '.sevenDayPct // empty' <<<"$rl")" "$(jq -r '.sevenResetsAt // empty' <<<"$rl")" \
        poll || true
    fi
    jq -r --arg a "$account" '"\($a) 5h \(.fiveHourPct)% 7d \(.sevenDayPct)%"' <<<"$rl"
    return 0
  fi
  code=$(awk '{ sub(/\r$/, "") } /^HTTP\// { c = $2 } END { print c }' <<<"$hdrs")
  case "$code" in
    "")  why="no answer" ;;
    401) why="login rejected" ;;
    403) why="provider refuses this login" ;;
    *)   why="HTTP ${code}, no usage headers" ;;
  esac
  rec=$(account_usage_record_path "$account")
  if [[ -d "$(dirname "$rec")" ]]; then
    account_usage_remember "$account" "$(jq -c --arg w "$why" --argjson now "$now" \
      '. + {pollError: $w, pollFailedAt: $now}' "$rec" 2>/dev/null \
      || jq -cn --arg w "$why" --argjson now "$now" '{pollError: $w, pollFailedAt: $now}')"
  fi
  printf '%s STALE: %s\n' "$account" "$why"
}

# account_poll_all — poll every target. Prints one line per account.
account_poll_all() {
  local name
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    account_poll_one "$name"
  done < <(account_poll_targets)
}

# account_usage_burn_json <now> — {account: 5h points per hour over the last
# hour}, from the appended samples. Measured inside ONE window: the anchor
# restarts whenever the percentage falls or the reset stamp moves. Under ten
# minutes between the anchor and the newest sample is too short to call a rate
# and reads null.
account_usage_burn_json() {
  local now="$1"
  account_usage_samples_json "$(( now - 3600 ))" 2>/dev/null | jq -c '
    [ .[] | select(.fivePct != null) ] | group_by(.account)
    | map( sort_by(.asOf)
         | reduce .[] as $s ({a: null, l: null};
             if .l == null
                or $s.fivePct < .l.fivePct
                or ((($s.fiveResetsAt // "0") | tonumber? // 0)
                    - ((.l.fiveResetsAt // "0") | tonumber? // 0) | fabs) > 900
             then {a: $s, l: $s} else .l = $s end)
         | {key: .a.account,
            value: (if (.l.asOf - .a.asOf) < 600 then null
                    else ((.l.fivePct - .a.fivePct) * 3600 / (.l.asOf - .a.asOf) * 10 | round) / 10 end)} )
    | from_entries' 2>/dev/null || printf '{}'
}

# account_balance_reading <account> — the trusted reading, refreshed from the
# live headers when it is missing or older than HEADROOM_FRESH_SECS. A probed
# reading is remembered on the account (usage.json, source=probe) so the next
# boundary inside the freshness window does not pay for another call.
account_balance_reading() {
  local account="$1" rl at now live
  now=$(date +%s)
  rl=$(account_trusted_ratelimits "$account")
  at=-1
  [[ -n "$rl" ]] && { at=$(jq -r '.asOf // -1' <<<"$rl" 2>/dev/null) || at=-1; }
  if [[ ! "$at" =~ ^[0-9]+$ ]] || (( now - at > HEADROOM_FRESH_SECS )); then
    live=$(account_probed_reading "$account")
    if [[ -n "$live" ]]; then
      rl="$live"
    else
      # DIVE-6149: no fresh reading and no probe — an account whose remembered
      # reading proves room still ranks, on what that proof implies now.
      live=$(account_remembered_room_reading "$account")
      [[ -n "$live" ]] && rl="$live"
    fi
  fi
  printf '%s' "$rl"
}

# rotation_active_seats_json — {account: <seats bound to it with an in_progress
# row>}. "Active" is a seat that is spending now, not merely bound.
rotation_active_seats_json() {
  local reg="$1" busy
  busy=$(db "SELECT DISTINCT assignee FROM tasks WHERE status='in_progress' AND assignee IS NOT NULL;" 2>/dev/null) || busy=""
  jq -c --arg busy "$busy" '
    ($busy | split("\n") | map(select(length > 0))) as $b
    | reduce (.agents | to_entries[] | select(.value.authProfile != null)
              | select(.key as $k | $b | index($k))) as $e
        ({}; .[$e.value.authProfile] += 1)' <<<"$reg"
}

# rotation_balance_accounts_json <reg> <current> <pool-json> — the decision's
# accounts array: the current account plus the pool, each with its balance
# reading and active-seat count.
rotation_balance_accounts_json() {
  local reg="$1" current="$2" pool="$3" active out="[]" acct rl
  active=$(rotation_active_seats_json "$reg") || active="{}"
  [[ -n "$active" ]] || active="{}"
  while IFS= read -r acct; do
    [[ -n "$acct" ]] || continue
    rl=$(account_balance_reading "$acct")
    out=$(jq -c --arg n "$acct" --argjson rl "${rl:-null}" --argjson act "$active" '
      . + [{name: $n,
            fivePct: ($rl.fiveHourPct // null), sevenPct: ($rl.sevenDayPct // null),
            asOf: ($rl.asOf // null), activeSeats: ($act[$n] // 0)}]' <<<"$out")
  done < <(jq -r --arg cur "$current" '([$cur] + .) | unique[] | select(length > 0)' <<<"$pool")
  printf '%s' "$out"
}

rotation_balance_knobs_json() {
  jq -cn --argjson gap "$ROTATION_BALANCE_GAP_PCT" --argjson ff "$ROTATION_BALANCE_FIVE_FLOOR_PCT" \
    --argjson tie "$ROTATION_BALANCE_TIE_PCT" --argjson sm "$ROTATION_BALANCE_SEAT_MIN_SECS" \
    --argjson fr "$HEADROOM_FRESH_SECS" --argjson mx "$HEADROOM_MAX_PCT" \
    '{gap:$gap, fiveFloor:$ff, tie:$tie, seatMinSecs:$sm, freshSecs:$fr, maxPct:$mx}'
}

# rotation_pool_json <reg> <agent> — the seat's pool minus accounts still cooling.
rotation_pool_json() {
  local reg="$1" name="$2" pool now
  if [[ "$(jq -r --arg n "$name" '.agents[$n].rotation.allAccounts // false' <<<"$reg")" == "true" ]]; then
    pool=$(rotation_eligible_accounts "$(jq -r --arg n "$name" '.agents[$n].type' <<<"$reg")")
  else
    pool=$(jq -c --arg n "$name" '.agents[$n].rotation.accounts // []' <<<"$reg")
  fi
  now=$(date +%s)
  jq -c --arg n "$name" --argjson now "$now" --argjson p "$pool" \
    '(.agents[$n].rotation.cooldowns // {}) as $cd | [ $p[] | select(($cd[.] // 0) <= $now) ]' <<<"$reg"
}

# rotation_balance_order_candidates <reg> <candidates-json> — the near-wall
# path's destination order when the seat has balance on: accounts under the 5h
# burst floor first, each half in balance_rank order (lowest 7d, ties broken by
# fewest active seats). Fixes the stampede onto the first measured account.
#
# DIVE-6149: inside each half the balance order is then spread by seats bound
# (rotation_spread_candidates), so a stampede fans out across the accounts with
# 5h room instead of all reading the same lowest 7d.
rotation_balance_order_candidates() {
  local reg="$1" candidates="$2" accts under over
  accts=$(rotation_balance_accounts_json "$reg" "" "$candidates") || { printf '%s' "$candidates"; return 0; }
  under=$(jq -c --argjson tie "$ROTATION_BALANCE_TIE_PCT" --argjson ff "$ROTATION_BALANCE_FIVE_FLOOR_PCT" \
    "${ROTATION_BALANCE_JQ}"'
    [ .[] | select((.fivePct | type) == "number" and .fivePct < $ff) ]
    | if length == 0 then [] else balance_rank($tie) | map(.name) end' <<<"$accts")
  over=$(jq -c --argjson tie "$ROTATION_BALANCE_TIE_PCT" --argjson ff "$ROTATION_BALANCE_FIVE_FLOOR_PCT" \
    "${ROTATION_BALANCE_JQ}"'
    [ .[] | select(((.fivePct | type) == "number" and .fivePct < $ff) | not) ]
    | if length == 0 then [] else balance_rank($tie) | map(.name) end' <<<"$accts")
  jq -cn --argjson u "$(rotation_spread_candidates "$reg" "$under")" \
         --argjson o "$(rotation_spread_candidates "$reg" "$over")" '$u + $o'
}

# rotation_balance_rotate <agent> --idle=<bool> --fresh=<bool> --new-task=<bool>
#   [--fleet-moved=<bool>]
#
# Internal (no CLI verb): called by the heartbeat's dispatch-boundary hook, which
# owns the boundary facts and holds the registry lock. The boundary/damping gate
# runs BEFORE any reading is taken, so a seat that is not at a boundary never
# costs a probe. On a move it stamps rotation.lastBalanceAt and re-points the
# profile through cmd_config (one binding emitter, reason rotation-balance), which
# schedules the deferred bounce exactly as the near-wall path does.
rotation_balance_rotate() {
  local name="${1:-}"; shift || true
  local idle=false fresh=false newtask=false fleet=false a
  for a in "$@"; do
    case "$a" in
      --idle=*) idle="${a#--idle=}" ;;
      --fresh=*) fresh="${a#--fresh=}" ;;
      --new-task=*) newtask="${a#--new-task=}" ;;
      --fleet-moved=*) fleet="${a#--fleet-moved=}" ;;
      *) fail "$E_USAGE" "unknown flag: $a" ;;
    esac
  done
  local b; for b in "$idle" "$fresh" "$newtask" "$fleet"; do
    [[ "$b" == true || "$b" == false ]] || fail "$E_VALIDATION" "boundary flags take true|false"
  done
  local reg current last now input verdict pool accts
  reg=$(rotation_require_agent "$name")
  [[ "$(jq -r --arg n "$name" '.agents[$n].rotation.enabled // false' <<<"$reg")" == "true" \
     && "$(jq -r --arg n "$name" '.agents[$n].rotation.balance // false' <<<"$reg")" == "true" ]] || {
    ok "" '{rotated:false, kind:"balance", from:null, to:null, reason:"balance mode is off for this seat"}'
    return 0
  }
  current=$(jq -r --arg n "$name" '.agents[$n].authProfile // ""' <<<"$reg")
  last=$(jq -c --arg n "$name" '.agents[$n].rotation.lastBalanceAt // null' <<<"$reg")
  now=$(date +%s)
  input=$(jq -cn --arg cur "$current" --argjson now "$now" --argjson last "$last" \
    --argjson idle "$idle" --argjson fresh "$fresh" --argjson nt "$newtask" --argjson fm "$fleet" \
    --argjson k "$(rotation_balance_knobs_json)" \
    '{current:$cur, now:$now, seatLastMoveAt:$last, fleetMoved:$fm,
      boundary:{idle:$idle, fresh:$fresh, newTask:$nt}, accounts:[], knobs:$k}')
  verdict=$(jq -c "${ROTATION_BALANCE_JQ} balance_gate // empty" <<<"$input")
  if [[ -z "$verdict" ]]; then
    pool=$(rotation_pool_json "$reg" "$name")
    accts=$(rotation_balance_accounts_json "$reg" "$current" "$pool")
    verdict=$(rotation_balance_decide "$(jq -c --argjson a "$accts" '.accounts = $a' <<<"$input")")
  else
    verdict=$(jq -c --arg cur "$current" '. + {from:$cur, to:null}' <<<"$verdict")
  fi
  [[ -n "$verdict" ]] || fail "$E_GENERIC" "balance decision produced no verdict"
  if [[ "$(jq -r '.move' <<<"$verdict")" != "true" ]]; then
    ok "" '$v + {rotated:false, kind:"balance"} | del(.move)' --argjson v "$verdict"
    return 0
  fi
  local target
  target=$(jq -r '.to' <<<"$verdict")
  reg=$(jq --arg n "$name" --argjson now "$now" '.agents[$n].rotation.lastBalanceAt = $now' <<<"$reg")
  echo "$reg" | registry_write
  _5D_BINDING_REASON=rotation-balance cmd_config "$name" set "auth-profile=${target}" >/dev/null
  ok "balance-rotated '$name': ${current:--} -> ${target}" \
     '$v + {rotated:true, kind:"balance"} | del(.move)' --argjson v "$verdict"
}

# `account usage` — per-account snapshot of Anthropic 5h / 7d limit usage,
# backing the dashboard Switch-account modal dots and Telegram /account +
# /usage. For each account we read the FRESHEST statusline cache across its
# bound agents (an account is shared by several agents; whichever rendered
# most recently carries the truest live numbers). usage is null when no
# bound agent has a readable cache. Needs root to read sibling agents' 0750
# home dirs — dashboard and telegram both call via `sudo -n 5dive account usage`.
# DIVE-4342 (1b): where an account's LAST OBSERVED usage is kept, on the account
# itself rather than on the set of seats bound to it. Measured on a customer box:
# `cm 0% 101% alex-dev`, then four minutes after the walled seat was moved off
# that profile, `cm - - -`. The evidence needed to diagnose the outage was
# destroyed by the fix for it, because the row was assembled from live mappings.
# The account record outlives the mapping, so the row does too.
account_usage_record_path() { printf '%s/%s/usage.json\n' "$AUTH_PROFILES_DIR" "$1"; }

# account_usage_remember <name> <usage-json> — persist a live reading onto the
# account. Best-effort: a profile dir we cannot write is not a reason to fail the
# table the caller asked for.
account_usage_remember() {
  local name="$1" usage="$2" path tmp
  [[ -n "$usage" && "$usage" != "null" ]] || return 0
  path=$(account_usage_record_path "$name")
  [[ -d "${path%/*}" ]] || return 0
  # DIVE-6985: the same reading is re-read on every pass until a seat renders
  # again; rewriting identical bytes cost a chmod and a mv per account per run.
  local cur=""
  if [[ -r "$path" ]]; then IFS= read -r -d '' cur <"$path" || true; fi
  [[ "$cur" != "${usage}"$'\n' ]] || return 0
  tmp="${path}.tmp.$$"
  printf '%s\n' "$usage" >"$tmp" 2>/dev/null || { rm -f "$tmp"; return 0; }
  chmod 0640 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$path" 2>/dev/null || rm -f "$tmp"
  return 0
}

# account_usage_recall <name> — the last persisted reading, re-stamped as
# remembered. `source` becomes null (no live seat produced it now) and
# `rememberedAt` carries the asOf it was measured at, so a consumer can age it.
# We deliberately do NOT store a verdict here — only the numbers we read.
account_usage_recall() {
  local name="$1" path
  path=$(account_usage_record_path "$name")
  [[ -s "$path" && -r "$path" ]] || { printf 'null'; return 0; }
  jq -c '. + {source: null, remembered: true}' "$path" 2>/dev/null || printf 'null'
}

# account_usage_rows — the per-account table as rows JSON, and NOTHING else.
#
# DIVE-4585. This loop used to live inside `cmd_account_usage`, which is why the
# only way to refresh the published snapshot was for a human to type
# `sudo 5dive account usage` and read a table nobody asked for. A source whose
# refresh is welded to a print statement has no scheduler and therefore no
# cadence — see community/wiki/a-source-with-no-scheduled-publisher-is-not-a-source.md.
# Split out so the scheduled publisher (`_hb_quota_snapshot_sweep`) drives the
# SAME rows the table prints; a second row-builder would be a second thing to
# drift.
#
# Root in practice: it reads sibling seats' 0750 homes for their statusline
# caches. Callers enforce that; this function does not, so a harness can drive
# it with fixture accounts.
account_usage_rows() {
  local name agent rl at best best_at src usage polled burn reg rec acct atype
  local -a recs=() sql=()
  # DIVE-6985: the bound seats and their types come from ONE registry read (the
  # loop read it twice per account and once more per seat), the rows are joined
  # by ONE jq at the end, and the history samples go to sqlite in ONE call. On
  # poke-two these per-account spawns were most of a 1.8s `account usage`.
  local -A bound=() seat_type=()
  reg=$(registry_read 2>/dev/null) || reg=""
  [[ -n "$reg" ]] || reg='{"agents":{}}'
  while IFS=$'\037' read -r acct agent atype; do
    [[ -n "$agent" ]] || continue
    seat_type[$agent]="$atype"
    [[ -n "$acct" ]] && bound[$acct]+="${agent}"$'\037'
  done < <(jq -r '(.agents // {}) | to_entries[]
             | [(.value.authProfile | if type == "string" then . else "" end),
                .key, (.value.type // "claude" | tostring)] | join("\u001f")' <<<"$reg" 2>/dev/null)
  burn=$(account_usage_burn_json "$(date +%s)")
  [[ -n "$burn" ]] || burn='{}'
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    best=""; best_at=-1; src=""
    local -a seats=()
    IFS=$'\037' read -r -a seats <<<"${bound[$name]:-}" || true
    # DIVE-10584: 1 while every bound seat is Codex on a non-OpenAI provider.
    local own_provider=0
    for agent in ${seats[@]+"${seats[@]}"}; do
      [[ -n "$agent" ]] || continue
      if [[ "${seat_type[$agent]:-claude}" == codex ]] && declare -f codex_seat_has_openai_window >/dev/null 2>&1 \
         && ! codex_seat_has_openai_window "$(usage_agent_home "$agent")"; then
        own_provider=1
      else
        own_provider=0; break
      fi
    done
    for agent in ${seats[@]+"${seats[@]}"}; do
      [[ -n "$agent" ]] || continue
      rl=$(usage_read_ratelimits "$agent" "${seat_type[$agent]:-claude}") || continue
      [[ -n "$rl" ]] || continue
      if [[ "$rl" =~ ^\{\"asOf\":([0-9]+)[,}] ]]; then
        at="${BASH_REMATCH[1]}"
      else
        at=$(jq -r '.asOf // -1' <<<"$rl")
      fi
      if [[ "$at" =~ ^[0-9]+$ ]] && (( at > best_at )); then
        best_at=$at; best="$rl"; src="$agent"
      fi
    done
    # DIVE-6713: a reading the poll took competes on asOf like any seat's. A
    # poll that failed since is not a reading; it falls to the recall below,
    # which carries the reason.
    polled=$(jq -c --argjson at "$best_at" \
      'select(.source == "poll" and .pollError == null and (.asOf // -1) > $at)' \
      "$(account_usage_record_path "$name")" 2>/dev/null) || polled=""
    if [[ -n "$polled" ]]; then
      usage="$polled"
    elif [[ -n "$best" ]]; then
      # One jq: the usage object, then the sample fields on a second line.
      local _s_line=""
      { IFS= read -r usage; IFS= read -r _s_line; } < <(jq -c -r --arg src "$src" '{
        fiveHour: (if .fiveHourPct == null then null
                   else {pct: .fiveHourPct, resetsAt: .fiveResetsAt} end),
        sevenDay: (if .sevenDayPct == null then null
                   else {pct: .sevenDayPct, resetsAt: .sevenResetsAt} end),
        asOf: .asOf, source: $src, remembered: false}
        | (tojson,
           ([.asOf, .fiveHour.pct, .fiveHour.resetsAt, .sevenDay.pct, .sevenDay.resetsAt]
            | map(if . == null or . == false then "" else tostring end) | join("\u001f")))' <<<"$best")
      [[ -n "$usage" ]] || usage=null
      account_usage_remember "$name" "$usage"
      # DIVE-4589: the JSON record above is the LATEST-state cache and is
      # overwritten every pass; this appends the same reading to history so the
      # previous one survives. Only this branch inserts — it is the one that has
      # a live seat ($src) behind the number. The recall branch below has no
      # source agent by construction, which is what stops a remembered reading
      # from entering the record as a fresh observation.
      if declare -F account_usage_sample_stmt >/dev/null 2>&1; then
        local _s_asof _s_fp _s_fr _s_sp _s_sr
        IFS=$'\037' read -r _s_asof _s_fp _s_fr _s_sp _s_sr <<<"$_s_line" || true
        if account_usage_sample_stmt "$name" "$_s_asof" "$_s_fp" "$_s_fr" \
                                     "$_s_sp" "$_s_sr" "$src"; then
          sql+=("$ACCOUNT_USAGE_SAMPLE_SQL")
        fi
      fi
    elif (( own_provider )); then
      # DIVE-10584: the account's seats all run on their own provider, so the
      # reading it last persisted was OpenAI's, from before the switch. Forget
      # it: recalled, it held the seats until that old week reset.
      usage=null
      rm -f "$(account_usage_record_path "$name")" 2>/dev/null || true
    else
      # No live mapping carries a cache — fall back to what this ACCOUNT last
      # reported. A profile with zero bound seats still prints its 5H/7D.
      usage=$(account_usage_recall "$name")
    fi
    printf -v rec '%s\037%s\037%s' "$name" "${bound[$name]:-}" "$usage"
    recs+=("$rec")
  done < <(account_each)
  (( ${#sql[@]} == 0 )) || account_usage_samples_write "${sql[@]}"
  (( ${#recs[@]} )) || { printf '[]'; return 0; }
  # A record is name, the bound seats (each \037-terminated), then the usage
  # JSON, which jq -c printed on one line and which holds no raw \037.
  printf '%s\n' "${recs[@]}" | jq -Rsjc --argjson b "$burn" '
    split("\n") | map(select(length > 0) | split("\u001f")
      | {name: .[0], agents: (.[1:-1] | map(select(length > 0))),
         usage: (.[-1] | fromjson), burn5hPerHour: ($b[.[0]] // null)})'
}

# account_usage_publish — build the rows and publish the snapshot. NO table, no
# JSON envelope, no exit code that can kill a caller.
#
# DIVE-4585: this is the entry point a SCHEDULER calls. The snapshot is the one
# carrier of an account's reading that idleness cannot erase (it reaches the
# number through the registry binding), and every consumer fences it at
# QUOTA_SNAPSHOT_MAX_AGE — so a snapshot refreshed only by a human typing a
# command is, for all of those consumers, permanently expired. Measured
# 2026-09-16: every one of 23 accounts outside the 600s fence, 1134s after the
# last hand-run (DIVE-4585 body).
#
# Always returns 0. It is called from the heartbeat tick, where the standing
# contract is that no sweep may ever abort the wake loop.
account_usage_publish() {
  local rows
  rows=$(account_usage_rows 2>/dev/null) || return 0
  [[ -n "$rows" && "$rows" != "[]" ]] || return 0
  quota_snapshot_publish "$rows" || true
  return 0
}

# cmd_account_usage_history <args> — `5dive account usage --history [--7d|--24h]
# [--account=<name>]`. Section 3 of the spec: the provider'"'"'s numbers OVER TIME,
# which before DIVE-4589 existed nowhere because every reading overwrote the last.
cmd_account_usage_history() {
  local win="24h" acct="" a
  for a in "$@"; do
    case "$a" in
      --history)                  ;;
      --7d|7d|--week)   win="7d"  ;;
      --24h|24h|--day)  win="24h" ;;
      --account=*)      acct="${a#--account=}" ;;
      *) fail "$E_USAGE" "usage: 5dive account usage --history [--7d] [--account=<name>]" ;;
    esac
  done
  ensure_state_ro
  local since rows
  since=$(( $(date +%s) - $( [[ "$win" == "7d" ]] && echo 604800 || echo 86400 ) ))
  rows=$(account_usage_history_rows "$since" "$acct")
  if (( JSON_MODE )); then
    jq -cn --argjson r "$rows" --argjson s "$since" \
      '{ok:true, data:{since:$s, accounts:$r}}'
    return
  fi
  if [[ "$(jq -r 'length' <<<"$rows")" == "0" ]]; then
    # Absence with its cause named. A store that has only just started sampling
    # is the ordinary case for a while after this ships, and it must not read as
    # "these accounts moved nothing".
    echo "no provider quota samples in this window — the history starts when the first"
    echo "live reading is appended (every 5dive account usage / heartbeat snapshot pass)."
    return
  fi
  jq -r '
    def pct(x): if x == null then "-" else ((x*10|round)/10|tostring) + "%" end;
    def ppd:    if . == null then "?" else ((if . > 0 then "+" else "" end) + ((.*10|round)/10|tostring)) end;
    (["ACCOUNT","SAMPLES","5H","7D","5H Δ","7D Δ","RESET","SOURCES"] | @tsv),
    (.[] | [ .account, (.samples|tostring),
             pct(.latest.fivePct), pct(.latest.sevenPct),
             (.fiveHourPpDelta|ppd), (.sevenDayPpDelta|ppd),
             (if .resetCrossed then "crossed" else "-" end),
             (.sourceAgents|join(",")) ] | @tsv)' <<<"$rows" \
    | column -t -s $'\t' | sed 's/^/  /'
  printf '  Δ is between the FIRST and LAST sample in the window, in provider percentage\n'
  printf '  points. "crossed" means the window reset between them, so the delta is not a\n'
  printf '  measurement of anything and is withheld rather than shown wrong.\n'
}

cmd_account_usage() {
  # DIVE-4589: the history view reads the appended samples out of the task store
  # and nothing else, so it is handled BEFORE require_root — an unprivileged seat
  # can ask what an account has been doing without being able to read anyone'"'"'s
  # home. The bare `account usage` path below is untouched.
  if [[ "${1:-}" == "--history" ]] || [[ " $* " == *" --history "* ]]; then
    cmd_account_usage_history "$@"
    return
  fi
  [[ $# -eq 0 ]] || fail "$E_USAGE" "usage: 5dive account usage [--history [--7d] [--account=<name>]]"
  # DIVE-5367: a standard seat reads the board over its own exact-path grant.
  # Before ensure_state, which requires root (DIVE-6430: behind it the cross
  # was unreachable and the seat got "must run as root").
  _self_account_eligible && _self_account_cross usage
  ensure_state
  require_root
  local rows; rows=$(account_usage_rows)
  # Publish for the unprivileged health surfaces (liveness, supervisor,
  # agent list). See src/lib/quota_wall.sh — measurements, not verdicts.
  # This hand-run is no longer the ONLY publisher (DIVE-4585) — it stays
  # because the freshest possible snapshot at the moment a human looks is
  # strictly better than one up to a cadence old.
  quota_snapshot_publish "$rows"
  if (( JSON_MODE )); then
    echo "$rows" | jq -c '{ok:true, data: .}'
  else
    # DIVE-6713: SOURCE carries the reading's age, BURN/H is 5h points per hour
    # over the last hour, SEATS the seats bound to the account.
    echo "$rows" | jq -r --argjson now "$(date +%s)" '
      def p(x): if x == null then "-" else ((x.pct | floor | tostring) + "%") end;
      def age(t): if t == null then "?" else ($now - t) as $d
        | if $d < 3600 then "\(($d / 60) | floor)m"
          elif $d < 172800 then "\(($d / 3600) | floor)h"
          else "\(($d / 86400) | floor)d" end end;
      def b(x): if x == null then "-" elif x > 0 then "+\(x)" else "\(x)" end;
      if length == 0 then "no accounts" else
        (["ACCOUNT","5H","7D","BURN/H","SEATS","SOURCE"] | @tsv),
        (.[] | [.name, p(.usage.fiveHour), p(.usage.sevenDay), b(.burn5hPerHour),
                (if (.agents | length) == 0 then "-" else (.agents | join(",")) end),
                (if .usage == null then "-"
                 elif .usage.pollError != null then "stale\(if .usage.asOf == null then "" else " \(age(.usage.asOf))" end) (\(.usage.pollError))"
                 elif .usage.remembered then "- (remembered \(age(.usage.asOf)))"
                 else "\(.usage.source // "-") \(age(.usage.asOf))" end)] | @tsv)
      end' | column -t -s $'\t'
  fi
}

# `account poll` — DIVE-6713. Poll every Claude account now (account_poll_one)
# and republish the snapshot, so the dashboard dots and /usage see it at once.
cmd_account_poll() {
  [[ $# -eq 0 ]] || fail "$E_USAGE" "usage: 5dive account poll"
  ensure_state
  require_root
  local out; out=$(account_poll_all)
  account_usage_publish
  if (( JSON_MODE )); then
    jq -Rsc 'split("\n") | map(select(length > 0)) | {ok:true, data:{polled: .}}' <<<"$out"
  else
    [[ -n "$out" ]] && printf '%s\n' "$out" || echo "no Claude accounts to poll"
  fi
}

cmd_account_show() {
  local name="${1:-}"
  [[ -n "$name" ]] || fail "$E_USAGE" "usage: 5dive account show <name>"
  valid_profile_name "$name" \
    || fail "$E_VALIDATION" "invalid account name (lowercase letters/digits/_-, start letter, <=32 chars)"
  [[ -d "${AUTH_PROFILES_DIR}/${name}" ]] \
    || fail "$E_NOT_FOUND" "no account named '$name'"
  local types agents env_keys env_file="${AUTH_PROFILES_DIR}/${name}/combined.env"
  types=$(account_types_authed "$name")
  agents=$(account_agents_bound "$name")
  if [[ -s "$env_file" ]]; then
    env_keys=$(grep -oE '^[A-Z_][A-Z0-9_]*' "$env_file" 2>/dev/null | sort -u | jq -R . | jq -cs '.') || env_keys="[]"
  else
    env_keys="[]"
  fi
  if (( JSON_MODE )); then
    jq -cn --arg n "$name" --argjson t "$types" --argjson a "$agents" --argjson e "$env_keys" \
      '{ok:true, data:{name:$n, types:$t, agents:$a, envKeys:$e}}'
  else
    local fmt='if length == 0 then "-" else join(", ") end'
    echo "name:    $name"
    echo "types:   $(jq -r "$fmt" <<<"$types")"
    echo "agents:  $(jq -r "$fmt" <<<"$agents")"
    echo "envKeys: $(jq -r "$fmt" <<<"$env_keys")"
  fi
}

cmd_account_add() {
  # DIVE-7568: `--provider=custom` saves your own AI server on the account.
  local _a
  for _a in "$@"; do
    [[ "$_a" == --provider=custom ]] && { cmd_account_add_custom "$@"; return; }
  done
  local name="${1:-}"
  [[ -n "$name" ]] || fail "$E_USAGE" "usage: 5dive account add <name>"
  valid_profile_name "$name" \
    || fail "$E_VALIDATION" "invalid account name (lowercase letters/digits/_-, start letter, <=32 chars)"
  # "default" is the magic value `agent config set auth-profile=default`
  # uses to clear an agent's binding — reject it as an account name so the
  # two meanings can't collide.
  [[ "$name" != "default" ]] \
    || fail "$E_VALIDATION" "'default' is reserved (clears an agent's account binding)"
  require_root
  if [[ -d "${AUTH_PROFILES_DIR}/${name}" ]]; then
    ok "account '$name' already exists" \
       '{name:$n, created:false, alreadyExisted:true}' --arg n "$name"
    return 0
  fi
  ensure_profile_dir "$name" >/dev/null
  ok "account '$name' created. Sign in with: sudo 5dive account login $name --type=<type>" \
     '{name:$n, created:true, alreadyExisted:false}' --arg n "$name"
}

cmd_account_rename() {
  local old="${1:-}" new="${2:-}"
  [[ -n "$old" && -n "$new" ]] || fail "$E_USAGE" "usage: 5dive account rename <old> <new>"
  valid_profile_name "$old" \
    || fail "$E_VALIDATION" "invalid old account name"
  valid_profile_name "$new" \
    || fail "$E_VALIDATION" "invalid new account name (lowercase letters/digits/_-, start letter, <=32 chars)"
  [[ "$new" != "default" ]] \
    || fail "$E_VALIDATION" "'default' is reserved (clears an agent's account binding)"
  [[ "$old" != "$new" ]] || fail "$E_VALIDATION" "old and new names are the same"
  require_root
  ensure_state
  [[ -d "${AUTH_PROFILES_DIR}/${old}" ]] \
    || fail "$E_NOT_FOUND" "no account named '$old'"
  [[ ! -e "${AUTH_PROFILES_DIR}/${new}" ]] \
    || fail "$E_CONFLICT" "account '$new' already exists"

  local affected
  affected=$(account_agents_bound "$old")

  # DIVE-10978: the ledger is read while the old name still has its directory,
  # then re-keyed, so the renamed login keeps its stamp and never reads as new.
  account_logins_sync
  step "Renaming account dir '$old' -> '$new'"
  mv "${AUTH_PROFILES_DIR}/${old}" "${AUTH_PROFILES_DIR}/${new}"
  account_logins_rename "$old" "$new"
  account_default_pin_rename "$old" "$new"

  # Update registry .authProfile fields and re-point each agent's symlink.
  if [[ "$(jq -r 'length' <<<"$affected")" -gt 0 ]]; then
    step "Updating registry bindings ($(jq -r 'length' <<<"$affected") agent(s))"
    local reg
    reg=$(registry_read)
    reg=$(jq --arg old "$old" --arg new "$new" \
      '.agents = (.agents | with_entries(if .value.authProfile == $old then .value.authProfile = $new else . end))' \
      <<<"$reg")
    echo "$reg" | registry_write

    local agent
    while IFS= read -r agent; do
      [[ -n "$agent" ]] || continue
      # DIVE-4589: a rename moves the BINDING NAME, so it is a binding event like
      # any other — recorded before the symlink re-point, for the same reason.
      # What it deliberately does NOT do is rewrite the events and samples
      # already stored under the old name: those rows are what was true then,
      # and rewriting them is exactly the mutation acceptance criterion 5
      # forbids. The consequence is real and is the documented cost of that
      # choice — history spanning a rename reads as two accounts, the old name
      # up to the rename and the new one after it.
      if declare -F account_binding_record >/dev/null 2>&1; then
        account_binding_record "$agent" "$new" "account-rename" || true
      fi
      # DIVE-11951: the start file names the account too. Left on the old name,
      # the seat booted without the account's login and missed every new sign-in.
      agent_env_set_profile "$agent" "$new" \
        || warn "could not write the new account name into ${ENV_DIR}/${agent}.env"
      step "Re-pointing ${ENV_DIR}/${agent}-auth.env"
      link_agent_profile "$agent" "$new"
      step "Restarting 5dive-agent@${agent}.service"
      systemctl restart "5dive-agent@${agent}.service" >&2 2>&1 || \
        warn "restart of agent '$agent' failed — check journalctl -u 5dive-agent@${agent}"
    done < <(jq -r '.[]' <<<"$affected")
  fi

  ok "account renamed '$old' -> '$new'" \
     '{old:$o, new:$n, agents:$a}' \
     --arg o "$old" --arg n "$new" --argjson a "$affected"
}

cmd_account_remove() {
  local name="${1:-}"
  [[ -n "$name" ]] || fail "$E_USAGE" "usage: 5dive account remove <name>"
  valid_profile_name "$name" \
    || fail "$E_VALIDATION" "invalid account name"
  require_root
  ensure_state
  [[ -d "${AUTH_PROFILES_DIR}/${name}" ]] \
    || fail "$E_NOT_FOUND" "no account named '$name'"

  local agents
  agents=$(account_agents_bound "$name")
  if [[ "$(jq -r 'length' <<<"$agents")" -gt 0 ]]; then
    local list
    list=$(jq -r 'join(", ")' <<<"$agents")
    if (( JSON_MODE )); then
      jq -cn --arg n "$name" --argjson a "$agents" --argjson c "$E_CONFLICT" \
        '{ok:false, error:{code:$c, class:"conflict",
          message:("account \($n) is in use by: " + ($a | join(", "))),
          details:{agents:$a}}}'
      echo "error: account '$name' is in use by: $list" >&2
      mark_reported  # DIVE-2598: reason already printed above; not a silent exit
      exit "$E_CONFLICT"
    fi
    fail "$E_CONFLICT" "account '$name' is in use by: $list — rebind or remove those agents first"
  fi

  step "Deleting account dir ${AUTH_PROFILES_DIR}/${name}"
  rm -rf "${AUTH_PROFILES_DIR:?}/${name}"
  # DIVE-7415: a removed default is no default; the newest login is again.
  account_default_pin_v || true
  ok "account '$name' removed" \
     '{name:$n, removed:true}' --arg n "$name"
}

# `account login <name> --type=<type>` — TTY shortcut. Reorders args and
# hands off to cmd_auth_login, which exec's the underlying CLI's interactive
# device-code/OAuth flow. For non-TTY/dashboard use, the device-code lifecycle
# stays under `agent auth start|poll|submit|cancel --auth-profile=<name>`.
cmd_account_login() {
  local name="" type=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --type=*) type="${1#--type=}" ;;
      -*)       fail "$E_USAGE" "unknown flag: $1" ;;
      *)        [[ -z "$name" ]] && name="$1" || fail "$E_USAGE" "extra arg: $1" ;;
    esac
    shift
  done
  [[ -n "$name" && -n "$type" ]] \
    || fail "$E_USAGE" "usage: 5dive account login <name> --type=<type>"
  valid_profile_name "$name" \
    || fail "$E_VALIDATION" "invalid account name"
  is_known_type "$type" || fail "$E_NOT_FOUND" "unknown type: $type"
  cmd_auth_login --auth-profile="$name" "$type"
}

# `5dive account set <name> --type=<type> --provider=<id> --api-key=- [--model=<slug>]
#                          [--base-url=<url>] [--replace]`
#
# WHY A NEW VERB RATHER THAN A WIDER `account login` (issue #999). `account` is
# the abstraction for REUSABLE auth profiles, but only the OAuth half went
# through it: writing a BYO provider key meant `agent auth set`, an AGENT-scoped
# verb doing account-scoped work — which is also why configuring a credential
# could look like it needed an agent. The two verbs are kept apart because the
# words mean different things: `login` implies an interactive sign-in, a device
# code, a browser, a thing that can be CANCELLED, and `account login --api-key=-`
# in a runbook makes a reader stop and check what it does. `set` means "write
# this value". One verb each, both self-describing, and login's flag surface is
# left exactly as it was.
#
# IT IS A WRAPPER, deliberately and completely. The profile this writes is the
# one `cmd_auth_set` writes, byte for byte — same validation, same stdin
# handling, same restart of the agents bound to it — because two writers of one
# credential store drift, and the drift is discovered during an incident. What
# this adds is the account-scoped name, the replace guard, and the audit row.
#
# THE KEY DOES NOT BELONG IN ARGV. `--api-key=-` reads it from stdin and is the
# documented form; a literal value is accepted and marked discouraged, because an
# argument is visible in `ps` for the life of the call and lands in shell
# history. (`audit_log` redacts `--api-key=` either way, which is a backstop, not
# a reason to pass one.)
_account_set_usage() {
  cat <<'ACCTSET'
usage: 5dive account set <name> --type=<type> --provider=<id> --api-key=- [--model=<slug>] [--base-url=<url>] [--replace]
       5dive account set <name> --type=codex --api-key=- [--replace]

  Configure a BYO provider credential on a reusable account profile, without
  creating an agent. `account login` remains the interactive OAuth flow.

  --type=codex with no --provider (or --provider=openai) stores an OpenAI API
  key: every Codex agent on the account runs on it, instead of a ChatGPT login.

  --api-key=-   READ THE KEY FROM STDIN. This is the documented form:
                  printf '%s' "$KEY" | sudo 5dive account set <name> ...
                A literal --api-key=<value> still works but is DISCOURAGED — an
                argument is visible in `ps` while the call runs and is written to
                shell history.
  --replace     REQUIRED to overwrite credentials the profile already carries for
                this type. Without it the write is refused, so `account set`
                cannot quietly re-point a live profile at another provider. A
                replace is audited: the row names the profile and the provider,
                never the key.
ACCTSET
}

cmd_account_set() {
  local name="" type="" provider="" api_key="" model="" base_url="" replace=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --type=*)     type="${1#--type=}" ;;
      --provider=*) provider="${1#--provider=}" ;;
      --api-key=*)  api_key="${1#--api-key=}" ;;
      --model=*)    model="${1#--model=}" ;;
      --base-url=*) base_url="${1#--base-url=}" ;;
      --replace)    replace=1 ;;
      -*)           fail "$E_USAGE" "unknown flag: $1"$'\n'"$(_account_set_usage)" ;;
      *)            [[ -z "$name" ]] && name="$1" || fail "$E_USAGE" "extra arg: $1" ;;
    esac
    shift
  done
  # DIVE-7568: a custom server is the same record `account add --provider=custom`
  # writes (key optional, any harness); `set` is its replace.
  if [[ "$provider" == custom ]]; then
    local -a _c=("$name" --provider=custom --harness="$type" --replace)
    [[ -z "$base_url" ]] || _c+=("--base-url=$base_url")
    [[ -z "$model" ]]    || _c+=("--model=$model")
    [[ -z "$api_key" ]]  || _c+=("--api-key=$api_key")
    cmd_account_add_custom "${_c[@]}"
    return
  fi
  [[ -n "$name" && -n "$type" && -n "$api_key" ]] || fail "$E_USAGE" "$(_account_set_usage)"
  valid_profile_name "$name" \
    || fail "$E_VALIDATION" "invalid account name (lowercase letters/digits/_-, start letter, <=32 chars)"
  # Same reservation `account add` makes: 'default' is the value
  # `agent config set auth-profile=default` uses to CLEAR a binding.
  [[ "$name" != "default" ]] \
    || fail "$E_VALIDATION" "'default' is reserved (clears an agent's account binding)"
  is_known_type "$type" || fail "$E_NOT_FOUND" "unknown type: $type"

  # THE REPLACE GUARD, and it is keyed PER TYPE. A profile signed in to codex is
  # not what a `--type=claude` write is about to overwrite, so refusing on any
  # credential at all would make rotation — a stated reason this verb exists —
  # need the flag every time and train people to pass it by reflex. What must not
  # happen silently is re-pointing a credential that IS there: every agent bound
  # to the profile changes behaviour on its next restart, and nothing in the
  # audit trail would say why.
  local had=0 t
  if declare -F account_types_authed_arr >/dev/null 2>&1; then
    account_types_authed_arr "$name"
    for t in ${ACCOUNT_TYPES_AUTHED[@]+"${ACCOUNT_TYPES_AUTHED[@]}"}; do
      [[ "$t" == "$type" ]] && { had=1; break; }
    done
  fi
  # DIVE-9656: a Codex route on the account is a Codex credential too.
  if [[ "$type" == codex ]] && (( ! had )) && account_codex_route "$name"; then had=1; fi
  if (( had )) && (( ! replace )); then
    fail "$E_CONFLICT" "account '$name' already carries $type credentials — refusing to replace them silently. Every agent bound to '$name' would change behaviour on its next restart. Re-run with --replace if that is what you mean (the replace is audited: profile and provider, never the key)."
  fi
  # Audited BEFORE the write, so an overwrite that dies half way still leaves the
  # record that it was attempted — the row exists to explain a profile that
  # changed, and a row written only on success cannot explain a partial one.
  # DIVE-9633: a codex key with no --provider is an OpenAI key.
  local audit_provider="${provider:-none}"
  [[ "$type" == codex && "$audit_provider" == none ]] && audit_provider=openai
  if (( had )); then
    audit_log "account set" "replace" 0 -- \
      "profile=$name" "type=$type" "provider=$audit_provider"
  fi

  local -a args=("$type" "--auth-profile=$name" "--api-key=$api_key")
  [[ -z "$provider" ]] || args+=("--provider=$provider")
  [[ -z "$model" ]]    || args+=("--model=$model")
  [[ -z "$base_url" ]] || args+=("--base-url=$base_url")
  cmd_auth_set "${args[@]}" || return
  # DIVE-5187: a partner spare's sysadmin seat is built before its box has a
  # key, and waits on this account; bind it now. Silent, never fatal.
  # DIVE-5247: the seat's code is the partner plugin's now, so ask it through
  # the verb, and only on a box that has the seat (a regular box spawns nothing).
  # DIVE-5526: this verb holds the registry lock (main.sh), and the plugin's
  # `agent config` takes it again in a NEW process, which cannot see the
  # unexported IN_REGISTRY_LOCK and so waited on its own parent forever: the
  # claim's key write on a partner spare hung, and the orphan kept the lock.
  # Hand it down to this one child, which runs inside our critical section. Its
  # stdin is closed: the key was read from it, and the child reads nothing.
  if jq -e '.agents.sysadmin != null' "$REGISTRY" >/dev/null 2>&1; then
    IN_REGISTRY_LOCK="${IN_REGISTRY_LOCK:-0}" "${FIVEDIVE_SELF_BIN:-/usr/local/bin/5dive}" sysadmin _bind-pending "$name" </dev/null >/dev/null 2>&1 || true
  fi
}

# `5dive account set-model <name> --model=<slug>` (DIVE-5259)
#
# Moves an alias-mapping account (the seeded OpenRouter one on a partner or
# my.5dive box, any --provider profile) to another model WITHOUT its key: the
# key was minted for the box and 5dive-api keeps only its hash, so `account set
# --replace` cannot be the path. 5dive-api's included-model switch runs this on
# every box of an org.
#
# THREE THINGS MOVE, and a switch that does fewer is one that looks done:
#   1. The account's opus and sonnet tiers (ANTHROPIC_DEFAULT_{OPUS,SONNET}_MODEL).
#      HAIKU STAYS: it is the background slot, and `--model` has left it on the
#      catalog default since DIVE-1103, so a promo model that is pulled does not
#      take background turns down with it.
#   2. Each claude agent bound to the account that FOLLOWS it. Create and import
#      write the account's mapped id into settings.json (DIVE-5163), so moving
#      the map alone moves no agent. An agent follows when it is on what its
#      recorded family resolved to on this account, on that family's claude-*
#      id, or (no family recorded) on the old opus/sonnet mapping. Any other id
#      is a deliberate pin and is left. A bare alias follows the map by itself.
#   4. DIVE-9656: the account's Codex route (FIVEDIVE_CODEX_MODEL), when it
#      carries one, and each codex agent bound to it that FOLLOWS it (on the
#      route's old model, or on no OpenRouter id at all). The route moves to
#      --codex-model, else to --model when that is an OpenAI model; any other
#      model leaves Codex where it is, because Codex is proven on OpenRouter only
#      with OpenAI's models (header.sh CODEX_PROVIDER_VAR).
#   3. A restart, because the map is an EnvironmentFile. Only an IDLE agent is
#      restarted now; a busy one is marked and the heartbeat's pending-restart
#      sweep bounces it at its next task boundary (_restart_decide, DIVE-5007).
#      A client mid-conversation keeps its turn.
_account_set_model_usage() {
  cat <<'ACCTSETMODEL'
usage: 5dive account set-model <name> --model=<slug> [--codex-model=<slug>]

  Move an alias-mapping account (one with its own base URL, e.g. the seeded
  OpenRouter account) to another model, keeping its key. Rewrites the opus and
  sonnet tiers, re-pins every claude agent bound to the account that follows
  it, and restarts those agents when idle (busy ones at their next task
  boundary). The haiku (background) tier is left as it is.

  An account that also runs Codex (account set --type=codex --provider=...)
  moves its Codex model to --codex-model, else to --model when that is an
  OpenAI model (openai/...), and re-pins the codex agents that follow it.
ACCTSETMODEL
}

cmd_account_set_model() {
  local name="" model="" codex_model=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --model=*) model="${1#--model=}" ;;
      --codex-model=*) codex_model="${1#--codex-model=}" ;;
      -*)        fail "$E_USAGE" "unknown flag: $1"$'\n'"$(_account_set_model_usage)" ;;
      *)         [[ -z "$name" ]] && name="$1" || fail "$E_USAGE" "extra arg: $1" ;;
    esac
    shift
  done
  [[ -n "$name" && -n "$model" ]] || fail "$E_USAGE" "$(_account_set_model_usage)"
  valid_profile_name "$name" || fail "$E_VALIDATION" "invalid account name"
  valid_model "$model" \
    || fail "$E_VALIDATION" "invalid model '$model' (allowed chars: letters/digits/._:/-)"
  # A family alias as a map entry is ignored by the resolver (profile_alias_model)
  # and would be stripped bare from a fresh config dir: not a model to move to.
  ! model_latest "$model" >/dev/null \
    || fail "$E_VALIDATION" "'$model' is a family alias, not a model id — pass the provider's id (e.g. deepseek/deepseek-v4.1-flash)"
  if [[ -n "$codex_model" ]]; then
    valid_model "$codex_model" && [[ "$codex_model" == */* ]] \
      || fail "$E_VALIDATION" "invalid --codex-model '$codex_model' — pass the provider's id (e.g. $(codex_included_model))"
  fi
  require_root "account set-model"
  local file="${AUTH_PROFILES_DIR}/${name}/combined.env"
  [[ -f "$file" ]] || fail "$E_NOT_FOUND" "no account named '$name'"
  [[ -n "$(profile_env_value "$name" ANTHROPIC_BASE_URL)" ]] \
    || fail "$E_VALIDATION" "account '$name' has no base URL of its own: it is an Anthropic account, whose models are Anthropic's"

  local old_opus old_sonnet changed=0
  old_opus=$(profile_env_value "$name" ANTHROPIC_DEFAULT_OPUS_MODEL)
  old_sonnet=$(profile_env_value "$name" ANTHROPIC_DEFAULT_SONNET_MODEL)
  if [[ "$old_opus" != "$model" || "$old_sonnet" != "$model" ]]; then
    printf '%s' "$model" | profile_set_var "$name" ANTHROPIC_DEFAULT_OPUS_MODEL
    printf '%s' "$model" | profile_set_var "$name" ANTHROPIC_DEFAULT_SONNET_MODEL
    changed=1
  fi
  # DIVE-9656: the Codex route, when the account carries one (see 4. above).
  local codex_old="" codex_new="" codex_changed=0
  if account_codex_route "$name"; then
    codex_old=$(profile_env_value "$name" FIVEDIVE_CODEX_MODEL)
    if [[ -n "$codex_model" ]]; then codex_new="$codex_model"
    elif [[ "$model" == openai/* ]]; then codex_new="$model"
    else codex_new="$codex_old"
    fi
    if [[ -n "$codex_new" && "$codex_new" != "$codex_old" ]]; then
      printf '%s' "$codex_new" | profile_set_var "$name" FIVEDIVE_CODEX_MODEL
      codex_changed=1
    fi
  fi

  local reg bound agent type fam cur old_fam want repin restart rows=() moved
  reg=$(registry_read)
  bound=$(jq -r --arg p "$name" '.agents | to_entries[] | select(.value.authProfile == $p) | .key' <<<"$reg")
  while IFS= read -r agent; do
    [[ -n "$agent" ]] || continue
    type=$(jq -r --arg n "$agent" '.agents[$n].type // ""' <<<"$reg")
    if [[ "$type" == codex && -n "$codex_new" ]]; then
      # Follows: on the route's old model, or on none / a ChatGPT id (no
      # slash), which 5dive-agent-start swaps for the route's at every start.
      cur=$(resolve_agent_model codex "$agent") || cur=""
      want="" repin=0
      # Only a moved route touches a seat: on an unmoved one a ChatGPT id is
      # swapped at the seat's next start anyway, and a restart buys nothing.
      if (( codex_changed )) && [[ -z "$cur" || "$cur" != */* || "$cur" == "$codex_old" ]]; then want="$codex_new"; fi
      if [[ -n "$want" && "$want" != "$cur" ]]; then
        step "Re-pinning codex agent '$agent': ${cur:-none} -> $want"
        write_runtime_model codex "$agent" "$want"
        repin=1
      fi
      # A pinned seat does not move with the route, so only a re-pin restarts.
      moved=0
    elif [[ "$type" == claude ]]; then
      cur=$(resolve_agent_model claude "$agent") || cur=""
      fam=$(jq -r --arg n "$agent" '.agents[$n].modelFamily // ""' <<<"$reg")
      [[ -n "$fam" ]] || fam=$(model_family_of "$cur")
      case "$fam" in
        opus)   old_fam="$old_opus" ;;
        sonnet) old_fam="$old_sonnet" ;;
        *)      old_fam="" ;;
      esac
      want="" repin=0
      if [[ -z "$cur" ]] || model_latest "$cur" >/dev/null; then
        :  # no pin, or a bare alias: the map carries it
      elif [[ "$fam" == opus || "$fam" == sonnet ]]; then
        [[ "$cur" == "$old_fam" || "$cur" == "$(model_latest "$fam")" ]] && want="$model"
      elif [[ -z "$fam" ]] && [[ "$cur" == "$old_opus" || "$cur" == "$old_sonnet" ]]; then
        want="$model"
      fi
      if [[ -n "$want" && "$want" != "$cur" ]]; then
        step "Re-pinning agent '$agent': $cur -> $want"
        write_runtime_model claude "$agent" "$want"
        repin=1
      fi
      moved=$changed
    else
      continue
    fi
    restart=none
    if (( moved || repin )); then
      case "$(_restart_decide "$agent" "account $name moved to $model")" in
        "restart idle"|"restart mark-failed")
          if systemctl restart "5dive-agent@${agent}.service" >&2 2>&1; then restart=now; else
            restart=failed
            warn "restart of agent '$agent' failed — check journalctl -u 5dive-agent@${agent}"
          fi ;;
        deferred*) restart=deferred ;;
        held*)     restart=held ;;
        *)         restart=failed ;;
      esac
    fi
    rows+=("$(jq -cn --arg n "$agent" --arg ty "$type" --arg f "$cur" --arg t "${want:-$cur}" --argjson r "$repin" --arg s "$restart" \
      '{name:$n, type:$ty, from:$f, to:$t, repinned:($r == 1), restart:$s}')")
  done <<<"$bound"

  local agents_json
  agents_json=$(printf '%s\n' ${rows[@]+"${rows[@]}"} | jq -cs '.')
  local codex_json=null
  [[ -z "$codex_new" ]] || codex_json=$(jq -cn --arg m "$codex_new" --arg p "$codex_old" --argjson c "$codex_changed" \
    '{model:$m, previous:$p, changed:($c == 1)}')
  ok "account '$name' on $model ($(jq -r '[.[] | select(.type == "claude")] | length' <<<"$agents_json") claude agent(s) bound${codex_new:+; Codex on $codex_new, $(jq -r '[.[] | select(.type == "codex")] | length' <<<"$agents_json") codex agent(s) bound})" \
     '{account:$a, model:$m, changed:($c == 1), previous:{opus:$po, sonnet:$ps}, codex:$cx, agents:$ag}' \
     --arg a "$name" --arg m "$model" --argjson c "$changed" \
     --arg po "$old_opus" --arg ps "$old_sonnet" --argjson cx "$codex_json" --argjson ag "$agents_json"
}

# `5dive account _codex_backfill` (DIVE-10595) — DIVE-9656's owed backfill.
# A box built before the Codex route (2026-12-01) holds its included AI as a
# claude login only, so no Codex seat can answer on it and the app's hire
# picker never offers «Codex · included AI» (DIVE-10453). The API keeps only
# the key's hash, so the box copies the included account's OWN key into the
# route, exactly as the build writes it (`account set <acct> --type=codex
# --provider=openrouter --api-key=-`, the key on stdin, never argv).
#
# Only the included AI (`openrouter` on a partner box, `demo-ai` on a my.5dive
# box), and only when it is the shape the build left: its base URL is
# OpenRouter's and its key is an OpenRouter key. A relay box (DIVE-5577) holds a
# relay token that speaks only chat completions, so it is skipped by the key's
# shape. An account that already carries a Codex route or a Codex login, or is
# «Your own AI», is never touched. The model is the account's own when it is an
# OpenAI one (what the build passes), else the CLI's Codex default. Idempotent:
# the second run finds the route and does nothing. Never fatal: self-update
# runs it on every box.
CODEX_BACKFILL_ACCOUNTS=(openrouter demo-ai)
cmd_account_codex_backfill() {
  [[ $# -eq 0 ]] || fail "$E_USAGE" "account _codex_backfill takes no arguments"
  require_root "account _codex_backfill"
  local name key base model outcome rc rows=() t
  for name in "${CODEX_BACKFILL_ACCOUNTS[@]}"; do
    outcome=""
    if [[ ! -f "${AUTH_PROFILES_DIR}/${name}/combined.env" ]]; then
      outcome=no_account
    elif account_codex_route "$name"; then
      outcome=has_route
    elif [[ -n "$(profile_env_value "$name" FIVEDIVE_CUSTOM_HARNESS)" ]]; then
      outcome=not_included
    else
      account_types_authed_arr "$name"
      for t in ${ACCOUNT_TYPES_AUTHED[@]+"${ACCOUNT_TYPES_AUTHED[@]}"}; do
        [[ "$t" == codex ]] && { outcome=has_codex_login; break; }
      done
    fi
    if [[ -z "$outcome" ]]; then
      base=$(profile_env_value "$name" ANTHROPIC_BASE_URL)
      key=$(profile_env_value "$name" ANTHROPIC_AUTH_TOKEN)
      if [[ "$(account_url_host "$base")" != openrouter.ai ]]; then
        outcome=not_included
      elif [[ ! "$key" =~ ^sk-or-[A-Za-z0-9_.:-]{10,250}$ ]]; then
        outcome=not_openrouter_key   # a relay box's token, or no key at all
      else
        model=$(profile_env_value "$name" ANTHROPIC_DEFAULT_OPUS_MODEL)
        local -a args=("$name" --type=codex --provider=openrouter --api-key=-)
        [[ "$model" == openai/* ]] && args+=("--model=$model")
        ( JSON_MODE=1; printf '%s' "$key" | cmd_account_set "${args[@]}" ) >/dev/null 2>&1 && rc=0 || rc=$?
        if (( rc == 0 )) && account_codex_route "$name"; then outcome=added; else outcome=failed; fi
      fi
      key=""
    fi
    rows+=("$(jq -cn --arg a "$name" --arg o "$outcome" '{account:$a, outcome:$o}')")
  done
  local out added
  out=$(printf '%s\n' "${rows[@]}" | jq -cs '.')
  added=$(jq -r '[.[] | select(.outcome == "added") | .account] | join(", ")' <<<"$out")
  ok "Codex route backfill: ${added:-nothing to add}" '{accounts:$r}' --argjson r "$out"
  jq -e 'all(.[]; .outcome != "failed")' <<<"$out" >/dev/null
}

cmd_agent_set_account() {
  local agent="${1:-}" account="${2:-}"
  [[ -n "$agent" && -n "$account" ]] \
    || fail "$E_USAGE" "usage: 5dive agent set-account <agent> <account|default>"
  cmd_config "$agent" set "auth-profile=${account}"
}

# ---------------------------------------------------------------------------
# `agent rotation` — opt-in multi-account auto-rotation.
#
# Lets an agent be bound to an ORDERED list of accounts and auto-swap to the
# next eligible one when it hits a usage limit (driven by the rate-limit
# recovery path — see Phase 2). Default OFF; never rotates into a cooling
# account; if none are eligible the caller falls back to wait-for-reset.
#
# State lives in the registry under .agents[<name>].rotation:
#   { enabled: bool, accounts: [ordered profile names], cooldowns: {profile: epoch} }
# The agent's ACTIVE account stays .agents[<name>].authProfile (single source
# of truth). `rotate` just selects the next eligible profile and re-points it
# through cmd_config, reusing the exact set-account plumbing (env rewrite,
# auth-symlink re-point, deferred restart).
#
# Mutating subcommands run under the registry lock; `get` is read-only. The
# get/set/rotate/cooldown/clear-cooldown routing lives in main.sh's `agent`
# dispatcher (mirrors how `auth` and `telegram-access` are routed inline).

# rotation_require_agent <name> — emit the registry JSON, failing if the agent
# is unknown. Caller captures stdout.
rotation_require_agent() {
  local name="$1" reg
  reg=$(registry_read)
  jq -e --arg n "$name" '.agents[$n] != null' <<<"$reg" >/dev/null \
    || fail "$E_NOT_FOUND" "no agent named '$name'"
  printf '%s' "$reg"
}

cmd_agent_rotation_get() {
  local name="${1:-}"
  [[ -n "$name" ]] || fail "$E_USAGE" "usage: 5dive agent rotation get <agent>"
  ensure_state_ro   # read-only: rotation status must work for non-root agents
  local reg active rot
  reg=$(rotation_require_agent "$name")
  active=$(jq -r --arg n "$name" '.agents[$n].authProfile // ""' <<<"$reg")
  rot=$(jq -c --arg n "$name" \
    '.agents[$n].rotation // {enabled:false, accounts:[], cooldowns:{}}' <<<"$reg")
  if (( JSON_MODE )); then
    jq -cn --arg a "$active" --argjson r "$rot" '{ok:true, data:{
      active:$a,
      enabled:($r.enabled // false),
      balance:($r.balance // false),
      lastBalanceAt:($r.lastBalanceAt // null),
      allAccounts:($r.allAccounts // false),
      accounts:($r.accounts // []),
      cooldowns:($r.cooldowns // {}),
      lastSet:($r.lastSet // null)
    }}'
  else
    local now; now=$(date +%s)
    echo "agent:    $name"
    echo "active:   ${active:--}"
    echo "rotation: $(jq -r '.enabled // false' <<<"$rot")"
    echo "balance:  $(jq -r '.balance // false' <<<"$rot")$(jq -r '(.lastBalanceAt // empty) | " (last move \(todate))"' <<<"$rot" 2>/dev/null)"
    # allAccounts is the "use every eligible profile" sentinel — show it as the
    # pool rather than the (empty) explicit list.
    if [[ "$(jq -r '.allAccounts // false' <<<"$rot")" == "true" ]]; then
      echo "accounts: all (every eligible profile)"
    else
      echo "accounts: $(jq -r '(.accounts // []) | if length==0 then "-" else join(", ") end' <<<"$rot")"
    fi
    # only surface still-active cooldowns; expired ones are noise.
    jq -r --argjson now "$now" '(.cooldowns // {}) | to_entries[]
      | select(.value > $now) | "  cooling: \(.key) until \(.value)"' <<<"$rot" 2>/dev/null || true
    # Last toggle provenance (DIVE-126) — helps diagnose a concurrent-toggle war.
    jq -r '(.lastSet // empty)
      | "last set: \(.toEnabled) (was \(.fromEnabled)) by \(.by) at \(.at)"' <<<"$rot" 2>/dev/null || true
  fi
}

cmd_agent_rotation_set() {
  local name="${1:-}"; shift || true
  [[ -n "$name" ]] \
    || fail "$E_USAGE" "usage: 5dive agent rotation set <agent> [--enabled=true|false] [--balance=true|false] [--accounts=a,b,c]"
  require_root
  ensure_state
  local set_enabled="" set_accounts="" set_balance="" accounts_provided=0 a
  for a in "$@"; do
    case "$a" in
      --enabled=*)  set_enabled="${a#--enabled=}" ;;
      --accounts=*) set_accounts="${a#--accounts=}"; accounts_provided=1 ;;
      --balance=*)  set_balance="${a#--balance=}" ;;
      *) fail "$E_USAGE" "unknown flag: $a" ;;
    esac
  done
  [[ -n "$set_enabled" || -n "$set_balance" || $accounts_provided -eq 1 ]] \
    || fail "$E_USAGE" "nothing to set — pass --enabled=, --balance= and/or --accounts="
  if [[ -n "$set_balance" ]]; then
    case "$set_balance" in true|false) ;; *) fail "$E_VALIDATION" "--balance must be true or false" ;; esac
  fi
  local reg type
  reg=$(rotation_require_agent "$name")
  type=$(jq -r --arg n "$name" '.agents[$n].type' <<<"$reg")
  # DIVE-126: capture the prior enabled-state + the writer BEFORE applying, so a
  # concurrent-toggle war (two agents/dashboards flipping enabled, last-write-
  # wins under the registry lock) is self-diagnosing — `rotation get` then shows
  # who last set it and the transition. Writer precedence mirrors audit_log.
  local rot_prior_enabled rot_writer rot_set_ts
  rot_prior_enabled=$(jq -c --arg n "$name" '.agents[$n].rotation.enabled // false' <<<"$reg")
  rot_writer="${FIVEDIVE_AUDIT_USER:-${SUDO_USER:-${USER:-unknown}}}"
  rot_set_ts=$(date -Iseconds)
  if [[ -n "$set_enabled" ]]; then
    case "$set_enabled" in true|false) ;; *) fail "$E_VALIDATION" "--enabled must be true or false" ;; esac
  fi
  # Parse the account spec. `--accounts=all` is the sentinel for "use every
  # eligible (same-type) profile, auto-including ones added later" — we store an
  # allAccounts flag and an EMPTY explicit list, then resolve the live pool at
  # rotate-time (see cmd_agent_rotation_rotate). Otherwise it's an ordered list
  # (dedup, preserve order); each entry must be a configured profile that
  # carries a credential for THIS agent's type — rotating to an account the
  # agent can't authenticate as is a footgun.
  local accounts_json="[]" all_accounts="false"
  if (( accounts_provided )) && [[ "${set_accounts,,}" == "all" ]]; then
    all_accounts="true"
  elif (( accounts_provided )) && [[ -n "$set_accounts" ]]; then
    local -a arr=(); IFS=',' read -ra arr <<<"$set_accounts"
    local acct seen=""
    for acct in "${arr[@]}"; do
      acct="${acct//[[:space:]]/}"
      [[ -n "$acct" ]] || continue
      valid_profile_name "$acct" \
        || fail "$E_VALIDATION" "invalid account name in --accounts: '$acct'"
      [[ -f "${AUTH_PROFILES_DIR}/${acct}/combined.env" ]] \
        || fail "$E_NOT_FOUND" "account '$acct' not configured"
      jq -e --arg t "$type" 'index($t) != null' \
        <<<"$(account_types_authed "$acct")" >/dev/null \
        || fail "$E_VALIDATION" "account '$acct' has no $type credential — rotation needs same-type accounts"
      case ",$seen," in *",$acct,"*) continue ;; esac
      seen="${seen:+$seen,}$acct"
      accounts_json=$(jq -c --arg a "$acct" '. + [$a]' <<<"$accounts_json")
    done
  fi
  # Ensure the rotation object exists, then apply the requested fields.
  reg=$(jq --arg n "$name" \
    '.agents[$n].rotation = (.agents[$n].rotation // {enabled:false, accounts:[], cooldowns:{}})' <<<"$reg")
  if [[ -n "$set_enabled" ]]; then
    reg=$(jq --arg n "$name" --argjson e "$set_enabled" '.agents[$n].rotation.enabled = $e' <<<"$reg")
  fi
  if [[ -n "$set_balance" ]]; then
    reg=$(jq --arg n "$name" --argjson b "$set_balance" '.agents[$n].rotation.balance = $b' <<<"$reg")
  fi
  if (( accounts_provided )); then
    reg=$(jq --arg n "$name" --argjson a "$accounts_json" --argjson all "$all_accounts" \
      '.agents[$n].rotation.accounts = $a | .agents[$n].rotation.allAccounts = $all' <<<"$reg")
    # Cooldown pruning only applies to an explicit list — drop cooldowns for
    # accounts no longer in it. Under allAccounts the pool is dynamic (resolved
    # at rotate-time), so we keep every cooldown; expired ones are ignored then.
    if [[ "$all_accounts" != "true" ]]; then
      reg=$(jq --arg n "$name" '
        (.agents[$n].rotation.cooldowns // {}) as $c
        | (.agents[$n].rotation.accounts // []) as $acc
        | .agents[$n].rotation.cooldowns =
            reduce $acc[] as $k ({}; if $c[$k] != null then .[$k] = $c[$k] else . end)' <<<"$reg")
    fi
  fi
  # Stamp the last-writer + enabled transition onto the rotation object so the
  # next reader can see who toggled it and from what (DIVE-126). toEnabled is
  # read from the just-applied state above.
  reg=$(jq --arg n "$name" --arg by "$rot_writer" --arg at "$rot_set_ts" \
    --argjson from "$rot_prior_enabled" \
    '.agents[$n].rotation.lastSet = {
       by: $by, at: $at,
       fromEnabled: $from,
       toEnabled: (.agents[$n].rotation.enabled // false)
     }' <<<"$reg")
  echo "$reg" | registry_write
  local out_enabled out_accounts out_all out_balance
  out_enabled=$(jq -c --arg n "$name" '.agents[$n].rotation.enabled' <<<"$reg")
  out_accounts=$(jq -c --arg n "$name" '.agents[$n].rotation.accounts' <<<"$reg")
  out_all=$(jq -c --arg n "$name" '.agents[$n].rotation.allAccounts // false' <<<"$reg")
  out_balance=$(jq -c --arg n "$name" '.agents[$n].rotation.balance // false' <<<"$reg")
  ok "rotation config updated for '$name'" \
     '{name:$n, enabled:$e, balance:$b, allAccounts:$all, accounts:$a}' \
     --arg n "$name" --argjson e "$out_enabled" --argjson b "$out_balance" \
     --argjson all "$out_all" --argjson a "$out_accounts"
}

# rotation_eligible_accounts <type> — JSON array of every configured profile
# that carries a credential for <type>, in account_each (alphabetical) order.
# Resolves the live pool for an allAccounts rotation, so profiles added after
# the agent was configured automatically join the rotation.
rotation_eligible_accounts() {
  local type="$1" out="[]" acct
  while IFS= read -r acct; do
    [[ -n "$acct" ]] || continue
    jq -e --arg t "$type" 'index($t) != null' \
      <<<"$(account_types_authed "$acct")" >/dev/null 2>&1 \
      && out=$(jq -c --arg a "$acct" '. + [$a]' <<<"$out")
  done < <(account_each)
  printf '%s' "$out"
}

# DIVE-7747: the account a seat's NEXT start boots on, read from the two files
# 5dive-agent-start reads: the agents.d env's AGENT_AUTH_PROFILE and the profile
# dir the -auth.env link points into. Prints "<env>\t<link>", "" for none. The
# registry is what we MEANT; this is what will run.
agent_profile_on_disk() { # <name>
  # A caller that cannot read the directory gets "?" for both, never "" (which
  # would read as "no account" and flag drift that is not there).
  local name="$1" env_file="${ENV_DIR}/${1}.env" link="${ENV_DIR}/${1}-auth.env" e="" l=""
  if [[ ! -r "$ENV_DIR" || ! -x "$ENV_DIR" ]] || [[ -e "$env_file" && ! -r "$env_file" ]]; then
    printf '?\t?\n'; return 0
  fi
  [[ -r "$env_file" ]] && e=$(sed -n 's/^AGENT_AUTH_PROFILE=//p' "$env_file" | head -n1)
  if [[ -L "$link" ]]; then
    l=$(readlink "$link")
    l=$(basename "$(dirname "$l")")
  fi
  printf '%s\t%s\n' "$e" "$l"
}

# DIVE-7747: rc 0 and nothing when registry, env and link agree; rc 1 and one
# line naming all three when they do not; rc 2 when the files are unreadable.
agent_profile_drift() { # <name> <registry-profile>
  local e l
  IFS=$'\t' read -r e l < <(agent_profile_on_disk "$1")
  [[ "$e" == "?" ]] && return 2
  [[ "$e" == "${2:-}" && "$l" == "${2:-}" ]] && return 0
  printf 'registry=%s env=%s link=%s\n' "${2:--}" "${e:--}" "${l:--}"
  return 1
}

cmd_agent_rotation_rotate() {
  local name="${1:-}"; shift || true
  [[ -n "$name" ]] \
    || fail "$E_USAGE" "usage: 5dive agent rotation rotate <agent> [--cooldown-current=<epoch>] [--require-live-headroom] [--if-current-near-wall] [--wall=<reset-epoch>]"
  require_root
  ensure_state
  local cooldown_current="" require_live_headroom=0 if_current_near_wall=0 wall=0 a
  for a in "$@"; do
    case "$a" in
      --cooldown-current=*) cooldown_current="${a#--cooldown-current=}" ;;
      --require-live-headroom) require_live_headroom=1 ;;
      --if-current-near-wall) if_current_near_wall=1 ;;
      # DIVE-6121: the seat itself SAW the wall (its StopFailure hook fired on a
      # usage limit), so there is nothing to measure about the account it is
      # leaving. Park that account until its reset, move only to a destination
      # with measured live headroom, and never chain: see the guard below.
      --wall=*) wall=1; require_live_headroom=1; cooldown_current="${a#--wall=}" ;;
      *) fail "$E_USAGE" "unknown flag: $a" ;;
    esac
  done
  if (( wall )); then
    [[ "$cooldown_current" =~ ^[0-9]+$ ]] \
      || fail "$E_VALIDATION" "--wall must be the walled account's reset epoch (seconds)"
    (( if_current_near_wall == 0 )) \
      || fail "$E_USAGE" "--wall and --if-current-near-wall are different triggers; pass one"
  fi
  local reg enabled current
  reg=$(rotation_require_agent "$name")
  enabled=$(jq -r --arg n "$name" '.agents[$n].rotation.enabled // false' <<<"$reg")
  current=$(jq -r --arg n "$name" '.agents[$n].authProfile // ""' <<<"$reg")
  [[ "$enabled" == "true" ]] \
    || fail "$E_VALIDATION" "rotation not enabled for '$name' (enable: 5dive agent rotation set $name --enabled=true)"
  # DIVE-4055: the heartbeat calls this at a task boundary, before the first
  # turn.  Do not rotate merely because a destination has headroom: the current
  # profile must itself have a fresh, measured near-wall verdict.  Unmeasured is
  # a no-op, not exhaustion.
  local current_near_wall=null near_state=""
  if (( if_current_near_wall )); then
    near_state=$(account_near_wall_state "$current")
    case "$near_state" in
      near) current_near_wall=true ;;
      clear)
        if (( JSON_MODE )); then
          ok "" '{rotated:false, from:$f, to:null, reason:"current account is not near its wall", currentNearWall:false}' \
             --arg f "$current"
        else
          echo "OK — current account '$current' is not near its wall; no rotation"
        fi
        return 0
        ;;
      *)
        if (( JSON_MODE )); then
          ok "" '{rotated:false, from:$f, to:null, reason:"current account usage is unmeasured", currentNearWall:null}' \
             --arg f "$current"
        else
          echo "OK — current account '$current' usage is unmeasured; no rotation"
        fi
        return 0
        ;;
    esac
  fi
  # Cool down the account we're leaving (the one that just hit its limit), so
  # we don't bounce straight back to it. Persist immediately — even if no
  # eligible target exists, the cooldown should stick for the next attempt.
  if [[ -n "$cooldown_current" && -n "$current" ]]; then
    [[ "$cooldown_current" =~ ^[0-9]+$ ]] \
      || fail "$E_VALIDATION" "--cooldown-current must be an epoch (seconds)"
    reg=$(jq --arg n "$name" --arg c "$current" --argjson u "$cooldown_current" '
      .agents[$n].rotation = (.agents[$n].rotation // {enabled:false, accounts:[], cooldowns:{}})
      | .agents[$n].rotation.cooldowns[$c] = $u' <<<"$reg")
    echo "$reg" | registry_write
  fi
  # DIVE-6121: NO WALL CHAIN. A wall move is trusted to land on headroom because
  # another seat measured it there. If the seat walls AGAIN inside this window,
  # that measurement was wrong (or the destination drained in minutes), and a
  # second hop would only bounce the seat — and restart it — across the pool.
  # The walled account is parked above either way; the seat waits for a reset.
  if (( wall )); then
    local last_wall now_w
    last_wall=$(jq -r --arg n "$name" '.agents[$n].rotation.lastWallRotateAt // 0' <<<"$reg")
    [[ "$last_wall" =~ ^[0-9]+$ ]] || last_wall=0
    now_w=$(date +%s)
    if (( last_wall > 0 && now_w - last_wall < ROTATION_WALL_CHAIN_SECS )); then
      if (( JSON_MODE )); then
        ok "" '{rotated:false, from:$f, to:null, wall:true, chainGuard:true,
                reason:"this seat already moved for a usage wall within the chain window; waiting for the reset"}' \
           --arg f "$current"
      else
        echo "OK — '$name' already moved for a usage wall $(( (now_w - last_wall) / 60 ))m ago; not chaining a second move — waiting for the reset"
      fi
      return 0
    fi
  fi
  # Resolve the pool: under allAccounts it's every eligible same-type profile
  # (computed live so newly-added accounts join automatically), otherwise the
  # stored ordered list. Then pick the first entry that isn't the current
  # account and isn't still cooling. Order == preference.
  local allflag type pool now cd candidates target tier cooling_target=0
  allflag=$(jq -r --arg n "$name" '.agents[$n].rotation.allAccounts // false' <<<"$reg")
  if [[ "$allflag" == "true" ]]; then
    type=$(jq -r --arg n "$name" '.agents[$n].type' <<<"$reg")
    pool=$(rotation_eligible_accounts "$type")
  else
    pool=$(jq -c --arg n "$name" '.agents[$n].rotation.accounts // []' <<<"$reg")
  fi
  now=$(date +%s)
  cd=$(jq -c --arg n "$name" '.agents[$n].rotation.cooldowns // {}' <<<"$reg")
  # Candidate accounts = the pool minus the one we're leaving, in preference order.
  # -n (null input) is REQUIRED: this filter reads only from --argjson, never stdin.
  # Without it jq blocks on / consumes stdin — and when the rotate runs from the
  # StopFailure hook (empty stdin) it processes zero inputs and emits an empty
  # string, which then crashes Tier-1's `--argjson c ""` with "invalid JSON text".
  # That abort left the agent parked on the just-cooled account = no rotation.
  candidates=$(jq -cn --arg cur "$current" --argjson acc "$pool" '[ $acc[] | select(. != $cur) ]')

  # DIVE-3822: supervisor-triggered quota recovery must not infer that a
  # destination is healthy merely because its cooldown expired. Retain only
  # profiles for which another live seat currently renders low usage. The flag
  # is opt-in so manual/StopFailure rotations keep their existing tiers.
  if (( require_live_headroom )); then
    candidates=$(rotation_live_headroom_candidates "$candidates")
    # DIVE-6106: with balance on, the walled seat's destination is the
    # least-drained account with 5h room and the fewest active seats, not the
    # first one alphabetically — every seat leaving a wall used to land on one
    # destination and burst its 5h window. Balance off: order unchanged.
    if [[ "$(jq -r --arg n "$name" '.agents[$n].rotation.balance // false' <<<"$reg")" == "true" \
          && "$candidates" != "[]" ]]; then
      candidates=$(rotation_balance_order_candidates "$reg" "$candidates")
    else
      # DIVE-6149: balance off still spreads — fewest seats bound first.
      candidates=$(rotation_spread_candidates "$reg" "$candidates")
    fi
  fi

  # Tier 1 — a candidate that isn't cooling. The common case; preference order wins.
  target=$(jq -rn --argjson now "$now" --argjson c "$candidates" --argjson cd "$cd" \
    '([ $c[] | select(($cd[.] // 0) <= $now) ] | first) // ""')
  tier=1

  # Tier 2 — STALE-COOLDOWN RECOVERY (DIVE-55). Every candidate looks like it's
  # cooling, but a cooldown is just a scraped reset epoch and can be wrong (set
  # too late, or the account's window already reset). If an agent on a candidate
  # rendered a low-usage statusline in the last few minutes, that account really
  # has capacity — so override the stale cooldown and rotate there. We clear its
  # cooldown so the resume doesn't then sit waiting on the bogus epoch.
  if [[ -z "$target" ]]; then
    local cand
    while IFS= read -r cand; do
      [[ -n "$cand" ]] || continue
      if account_has_live_headroom "$cand"; then
        target="$cand"; tier=2
        reg=$(jq --arg n "$name" --arg a "$cand" 'del(.agents[$n].rotation.cooldowns[$a])' <<<"$reg")
        echo "$reg" | registry_write
        break
      fi
    done < <(jq -r '.[]' <<<"$candidates")
  fi

  # Tier 3 — SOONEST-FREEING (DIVE-55). All candidates are genuinely cooling.
  # Rather than park on the account we just left (which we cooled to the LATEST
  # reset), jump to whichever candidate frees first — but ONLY if it frees sooner
  # than staying put would. current_cd is what we just cooled the leaving account
  # to (or its stored cooldown); rotating to something that frees later would be
  # strictly worse and could thrash, so we decline and let the resume wait here.
  if [[ -z "$target" ]]; then
    local current_cd soonest soonest_cd
    if [[ "$cooldown_current" =~ ^[0-9]+$ ]]; then
      current_cd="$cooldown_current"
    else
      current_cd=$(jq -rn --arg cur "$current" --argjson cd "$cd" '($cd[$cur] // 0)')
    fi
    soonest=$(jq -rn --argjson c "$candidates" --argjson cd "$cd" \
      '([ $c[] | {a:., u:($cd[.] // 0)} ] | sort_by(.u) | first | .a) // ""')
    soonest_cd=$(jq -rn --arg a "$soonest" --argjson cd "$cd" '($cd[$a] // 0)')
    if [[ -n "$soonest" ]] && (( soonest_cd < current_cd )); then
      target="$soonest"; tier=3; cooling_target=1
    fi
  fi

  if [[ -z "$target" ]]; then
    if (( JSON_MODE )); then
      ok "" '{rotated:false, from:$f, to:null, reason:"no eligible account (all cooling later than current, or none configured)", currentNearWall:$nw}' \
         --arg f "$current" --argjson nw "$current_near_wall"
    else
      echo "OK — no eligible account to rotate to (all cooling later than current / none configured)"
    fi
    return 0
  fi
  # Re-point via the existing set-account plumbing. We already hold the
  # registry lock and cmd_config reads/writes the registry directly (safe
  # under the lock); it also fires the deferred restart. Silence its own
  # stdout so we emit a single clean envelope. `tier`/`coolingTarget` are
  # surfaced for observability (3 + coolingTarget=true means we rotated to a
  # still-cooling-but-sooner account; the resume waits on its reset).
  # DIVE-4589: name the PATH that moved the binding. The event itself is emitted
  # inside cmd_config (one emitter); only the reason is per-caller.
  #
  # DIVE-7747: the move runs in a subshell so a step that does not land comes
  # back here as rotated:false naming it (cmd_config has already put the
  # registry back) instead of exiting past this envelope; and from here to the
  # stamp a closed pipe or a terminate cannot cut it in half — the hook that
  # fires this gives up after 8s and stops reading our stderr.
  local _rot_traps _rot_stepf _rot_rc=0 _rot_failed="" _rot_e _rot_l
  _rot_traps=$(trap -p PIPE HUP TERM INT)
  trap '' PIPE HUP TERM INT
  _rot_stepf=$(mktemp "${TMPDIR:-/tmp}/5dive-rotate-step.XXXXXX" 2>/dev/null) || _rot_stepf=""
  ( _5D_BINDING_REASON=rotation _5D_MOVE_STEP_FILE="$_rot_stepf" \
      cmd_config "$name" set "auth-profile=${target}" ) >/dev/null || _rot_rc=$?
  if (( _rot_rc )); then
    [[ -n "$_rot_stepf" ]] && _rot_failed=$(head -n1 "$_rot_stepf" 2>/dev/null)
    [[ -n "$_rot_failed" ]] || _rot_failed="account set"
  else
    # Criterion: rotated:true only once the files the restart reads say <target>.
    IFS=$'\t' read -r _rot_e _rot_l < <(agent_profile_on_disk "$name")
    if [[ "$_rot_e" != "$target" ]]; then _rot_failed="env file"
    elif [[ "$_rot_l" != "$target" ]]; then _rot_failed="auth link"
    fi
    if [[ -n "$_rot_failed" ]]; then
      # cmd_config said done and the disk disagrees: the registry must not stay
      # moved alone. Put it on what the files say, which is what will run.
      registry_read | jq --arg n "$name" --arg v "$_rot_e" \
        'if $v == "" then del(.agents[$n].authProfile) else .agents[$n].authProfile = $v end' \
        | registry_write
      declare -F account_binding_record >/dev/null 2>&1 \
        && { account_binding_record "$name" "$_rot_e" rotation-rollback || true; }
    fi
  fi
  [[ -z "$_rot_stepf" ]] || rm -f "$_rot_stepf"
  if [[ -n "$_rot_failed" ]]; then
    trap - PIPE HUP TERM INT; eval "$_rot_traps"
    local _rot_now
    _rot_now=$(registry_read | jq -r --arg n "$name" '.agents[$n].authProfile // ""')
    if (( JSON_MODE )); then
      ok "" '{rotated:false, from:$f, to:null, attempted:$t, failedStep:$s, wall:$w, currentNearWall:$nw,
              reason:("the move to " + $t + " did not finish (" + $s + " step); the seat stays on " + (if $now == "" then "default" else $now end))}' \
         --arg f "$current" --arg t "$target" --arg s "$_rot_failed" --arg now "$_rot_now" \
         --argjson w "$( ((wall)) && echo true || echo false )" --argjson nw "$current_near_wall"
    else
      echo "NOT ROTATED — the move of '$name' to '$target' did not finish (${_rot_failed} step); it stays on '${_rot_now:-default}'"
    fi
    return 0
  fi
  # DIVE-6121: stamp the wall move AFTER cmd_config wrote the new binding (it
  # rewrote the registry), so the chain guard above sees it on the next wall.
  if (( wall )); then
    registry_read | jq --arg n "$name" --argjson t "$(date +%s)" \
      '.agents[$n].rotation.lastWallRotateAt = $t' | registry_write
  fi
  trap - PIPE HUP TERM INT; eval "$_rot_traps"

  # DIVE-3856: STOP OVER-CLAIMING. What this verb knows is that it re-pointed
  # the profile and that `cmd_config` SCHEDULED a bounce — `systemd-run
  # --on-active=1`, a transient unit that fires ~1s after this process exits,
  # deliberately, because a synchronous restart would SIGTERM our own sudo
  # subprocess (and rotation is frequently invoked from inside the rotating
  # seat's own bot, i.e. from the process the restart kills). What it CANNOT
  # know is whether the chat channel came back: the poller that would answer is
  # spawned by a restart that has not happened yet. On 2026-08-31 the seat that
  # gates prod ships went deaf on telegram for twenty minutes while this verb
  # returned a bare `ok` (DIVE-3855). The verb cannot be fixed into observing
  # that — the supervisor's rung 4 is what runs on the far side of the bounce
  # and it now verifies its own remedy (src/cmd_supervisor.sh, same row). What
  # the verb owes is an honest envelope.
  #
  # channelVerified is null (not false) for a seat with no chat channel: there
  # is nothing to verify, and a hard false would read as a defect on every
  # rotation of every headless seat.
  local chans has_chat=0 channel_verified=null channel_bounce=false
  chans=$(jq -r --arg n "$name" '.agents[$n].channels // "none"' <<<"$reg" 2>/dev/null) || chans="none"
  case ",${chans}," in
    *,telegram,*|*,discord,*) has_chat=1; channel_verified=false; channel_bounce=true ;;
  esac
  local human="rotated '$name': ${current:--} -> ${target}"
  if (( has_chat )); then
    human+=" — channel bounce SCHEDULED (deferred ~1s), poller check OWED (channels=${chans}); NOT verified by this command"
  fi
  ok "$human" \
     '{rotated:true, from:$f, to:$t, tier:$tier, coolingTarget:$ct, wall:$w,
       channelBounceScheduled:$cbs, channelVerified:$cv, currentNearWall:$nw}' \
     --argjson w "$( ((wall)) && echo true || echo false )" \
     --arg f "$current" --arg t "$target" --argjson tier "$tier" \
     --argjson ct "$( ((cooling_target)) && echo true || echo false )" \
     --argjson cbs "$channel_bounce" --argjson cv "$channel_verified" \
     --argjson nw "$current_near_wall"
}

cmd_agent_rotation_cooldown() {
  local name="${1:-}" account="${2:-}"
  [[ -n "$name" && -n "$account" ]] \
    || fail "$E_USAGE" "usage: 5dive agent rotation cooldown <agent> <account> --until=<epoch>"
  shift 2
  require_root
  ensure_state
  local until="" a
  for a in "$@"; do
    case "$a" in
      --until=*) until="${a#--until=}" ;;
      *) fail "$E_USAGE" "unknown flag: $a" ;;
    esac
  done
  [[ "$until" =~ ^[0-9]+$ ]] || fail "$E_VALIDATION" "--until=<epoch seconds> required"
  valid_profile_name "$account" || fail "$E_VALIDATION" "invalid account name"
  local reg
  reg=$(rotation_require_agent "$name")
  reg=$(jq --arg n "$name" --arg a "$account" --argjson u "$until" '
    .agents[$n].rotation = (.agents[$n].rotation // {enabled:false, accounts:[], cooldowns:{}})
    | .agents[$n].rotation.cooldowns[$a] = $u' <<<"$reg")
  echo "$reg" | registry_write
  ok "cooldown set: '$account' until $until" \
     '{name:$n, account:$a, until:$u}' --arg n "$name" --arg a "$account" --argjson u "$until"
}

cmd_agent_rotation_clear_cooldown() {
  local name="${1:-}" account="${2:-}"
  [[ -n "$name" ]] \
    || fail "$E_USAGE" "usage: 5dive agent rotation clear-cooldown <agent> [<account>]"
  require_root
  ensure_state
  local reg
  reg=$(rotation_require_agent "$name")
  if [[ -n "$account" ]]; then
    valid_profile_name "$account" || fail "$E_VALIDATION" "invalid account name"
    reg=$(jq --arg n "$name" --arg a "$account" '
      if .agents[$n].rotation.cooldowns then
        .agents[$n].rotation.cooldowns |= del(.[$a])
      else . end' <<<"$reg")
  else
    reg=$(jq --arg n "$name" '
      if .agents[$n].rotation then .agents[$n].rotation.cooldowns = {} else . end' <<<"$reg")
  fi
  echo "$reg" | registry_write
  ok "cooldown cleared for '$name'${account:+ ($account)}" \
     '{name:$n, account:$a}' --arg n "$name" --arg a "${account:-}"
}

# `account set-active-provider <profile> <type> <provider>` — flip which
# credential in a profile's credential_pool the gateway uses, without
# rerunning the sign-in flow. Driven by the Switch account modal when
# the user picks a dormant provider that already lives in the same
# profile's pool (e.g. switching from openrouter back to openai-codex
# after both have been signed in). hermes-only for now — openclaw's
# active provider lives in openclaw.json under agents.defaults.model
# and needs a separate flip path.
cmd_account_set_active_provider() {
  local profile="${1:-}" type="${2:-}" provider="${3:-}"
  [[ -n "$profile" && -n "$type" && -n "$provider" ]] \
    || fail "$E_USAGE" "usage: 5dive account set-active-provider <profile> <type> <provider>"
  valid_profile_name "$profile" \
    || fail "$E_VALIDATION" "invalid profile name"
  is_known_type "$type" || fail "$E_NOT_FOUND" "unknown type: $type"
  [[ "$type" == "hermes" ]] \
    || fail "$E_VALIDATION" "set-active-provider currently supports type=hermes only"
  require_root
  local prof_hermes="${AUTH_PROFILES_DIR}/${profile}/hermes"
  local auth_path="${prof_hermes}/auth.json"
  [[ -s "$auth_path" ]] \
    || fail "$E_NOT_FOUND" "no hermes auth for profile '$profile'"
  # Confirm the credential exists in the pool before touching anything —
  # the gateway will silently re-fall-back to its existing model.provider
  # if config.yaml names a missing credential, which would surface as a
  # ghost "switched but nothing changed" experience.
  jq -e --arg p "$provider" '(.credential_pool // {}) | has($p)' "$auth_path" >/dev/null 2>&1 \
    || fail "$E_NOT_FOUND" "provider '$provider' not in profile '$profile' credential_pool — sign in with it first"

  local bin="${TYPE_BIN[hermes]}"
  [[ -x "$bin" ]] || fail "$E_NOT_INSTALLED" "hermes not installed at $bin"
  step "Pinning hermes model.provider=${provider} on profile '${profile}'"
  sudo -u claude -H env HERMES_HOME="$prof_hermes" \
    "$bin" config set model.provider "$provider" >&2 \
    || fail "$E_GENERIC" "hermes config set model.provider=$provider failed"
  # base_url left for hermes to auto-resolve from its provider catalog;
  # explicitly unset so a stale value from a previous provider doesn't
  # pin the gateway at the wrong endpoint.
  sudo -u claude -H env HERMES_HOME="$prof_hermes" \
    "$bin" config set model.base_url "" >&2 2>/dev/null || true
  # HERMES_PROVIDER_MODEL is keyed CANONICAL but $provider here is the NATIVE
  # hermes id (validated above against auth.json's credential_pool, which is
  # native-keyed). Canonicalize before the lookup — indexing with $provider
  # directly missed silently for every provider HERMES_PROVIDER_ID renames
  # (google->gemini, moonshot->kimi, qwen->alibaba) and left model.default on
  # whatever the PREVIOUS provider had (DIVE-2666).
  local canonical_provider
  canonical_provider="$(resolve_canonical_provider_hermes "$provider")"
  if [[ -z "$canonical_provider" ]]; then
    warn "no canonical id maps to hermes native provider '$provider' — check HERMES_PROVIDER_ID; leaving model.default unchanged"
    canonical_provider="$provider"
  fi
  local model="${HERMES_PROVIDER_MODEL[$canonical_provider]:-}"
  if [[ -n "$model" ]]; then
    sudo -u claude -H env HERMES_HOME="$prof_hermes" \
      "$bin" config set model.default "$model" >&2 \
      || warn "hermes config set model.default=$model failed"
  fi

  # Restart every agent bound to this profile so the start-hook seeds the
  # new config.yaml and bounces the gateway. Same loop shape as cmd_auth_set.
  local affected
  affected=$(registry_read | jq -r --arg p "$profile" \
    '.agents | to_entries[] | select(.value.authProfile == $p) | .key')
  local agent
  while IFS= read -r agent; do
    [[ -n "$agent" ]] || continue
    step "Restarting 5dive-agent@${agent}.service"
    systemctl restart "5dive-agent@${agent}.service" >&2 2>&1 \
      || warn "restart of agent '$agent' failed — check journalctl -u 5dive-agent@${agent}"
  done <<<"$affected"

  ok "active provider set to '$provider' on profile '$profile'" \
     '{profile:$p, type:$t, provider:$pr}' \
     --arg p "$profile" --arg t "$type" --arg pr "$provider"
}

# ---------------------------------------------------------------------------
# DIVE-5367: a standard seat's OWN account verbs, without the root CLI.
#
# lodar, 2026-10-02: on a standard-isolation seat (every seat after a box's
# first) the Telegram /account picker was read-only and /usage said "not
# available", because `agent set-account` and `account usage` are root and the
# seat's grant holds neither. This is the one narrow rail that gives the owner
# both back, on the _task_channel template (DIVE-4609):
#
#   * ONE sudoers line, exact path, NO args, NO wildcard
#     (render_standard_sudoers). The operation travels NUL-separated on stdin,
#     so no global flag in front of the verb can fall outside the grant.
#   * The seat is derived from SUDO_UID, never from the caller. There is no
#     target argument to pass, so this cannot switch or read ANOTHER seat.
#   * Two reads, `usage` (the every-account 5h/1w board) and `list` (the
#     accounts with their signed-in types, DIVE-6430), and
#     `set <account|default>` (bind THIS seat to an account the box already
#     holds). Nothing that adds, signs in, renames or removes an account, and
#     nothing box-wide.
#
# Caller half: the ordinary verbs (`account usage`, `agent set-account <self>`)
# cross this rail on their own when the caller is a non-root seat that holds the
# grant, so the plugin and a human at the seat's shell use the same commands.
# A seat without the grant is left on today's path byte for byte: a probe miss
# is "this path does not exist here", not a refusal (the DIVE-4609 lesson).
_self_account_eligible() {
  _gate_is_root && return 1
  [[ -z "${SELF_ACCOUNT_DELEGATED:-}" ]] || return 1
  sudo -n -l /usr/local/bin/5dive _self_account >/dev/null 2>&1
}

# _self_account_cross <op> [arg] — run the operation on the root side and exit
# with its status. Its stdout/stderr ARE the answer (the executor reports, in the
# caller's own output mode), so this only marks the exit reported.
_self_account_cross() {
  local mode=text rc=0
  (( ${JSON_MODE:-0} )) && mode=json
  printf '%s\0' "$mode" "$@" | sudo -n /usr/local/bin/5dive _self_account || rc=$?
  (( rc == 0 )) || mark_reported
  exit "$rc"
}

# `agent set-account <agent> <account>`. A non-root seat naming ITSELF crosses
# its own grant (the seat is re-derived root-side from SUDO_UID, so the name
# here only picks the path). Any other target, and every root or admin caller,
# stays on the root path, where a standard seat is refused.
agent_set_account_dispatch() {
  # DIVE-5501: the confirmed cross-harness form (root only; it runs `agent switch`).
  # DIVE-10805: --switch-harness=<harness> too (the form that names the target).
  if [[ " $* " == *" --switch-harness "* || " $* " == *" --switch-harness="* ]]; then
    agent_account_move_switch set-account "$@"
    return
  fi
  if [[ $# -eq 2 && -n "$1" ]] && [[ "$1" == "$(_gate_uid_to_agent "$(_gate_caller_uid)")" ]] \
     && _self_account_eligible; then
    _self_account_cross set "$2"
  fi
  with_registry_lock cmd_agent_set_account "$@"
}

# `agent rotation rotate <agent> ...`. DIVE-6121: the one form a seat may run
# on ITSELF is the wall move — `rotate <self> --wall=<reset-epoch>`, which its
# telegram plugin's StopFailure hook fires the moment the seat hits a usage
# limit. A standard seat's grant never held `agent rotation rotate`, so on
# 2026-10-13 that hook's sudo was refused and a chat seat with rotation ON and a
# 4% account in its pool waited 1h47m for the reset. It crosses the same rail as
# set-account: the seat is re-derived root-side, and a wall move is strictly
# narrower than the `set` the rail already allows (the CLI picks the account,
# and only one with measured headroom). Every other form stays on the root path.
agent_rotation_rotate_dispatch() {
  if [[ $# -eq 2 && -n "$1" && "$2" == --wall=* ]] \
     && [[ "$1" == "$(_gate_uid_to_agent "$(_gate_caller_uid)")" ]] \
     && _self_account_eligible; then
    _self_account_cross rotate "${2#--wall=}"
  fi
  with_registry_lock cmd_agent_rotation_rotate "$@"
}

# Root half. Reached ONLY through the exact-path NOPASSWD grant (or by root).
cmd_self_account_delegated() {
  _gate_is_root || fail "$E_PERMISSION" "_self_account is a privileged internal primitive (reachable only through the exact-path NOPASSWD grant)."
  [[ $# -eq 0 ]] || fail "$E_USAGE" "_self_account takes no arguments (the operation is read from stdin, the seat from the sudo caller)."

  local -a wire=(); local a
  while IFS= read -r -d '' a; do wire+=("$a"); done
  (( ${#wire[@]} >= 2 )) || fail "$E_VALIDATION" "_self_account requires an output mode and an operation on stdin."
  case "${wire[0]}" in
    json) JSON_MODE=1 ;;
    text) JSON_MODE=0 ;;
    *)    fail "$E_VALIDATION" "_self_account output mode must be json or text." ;;
  esac

  local ruid="${SUDO_UID:-}" seat=""
  [[ "$ruid" =~ ^[0-9]+$ && "$ruid" != 0 ]] \
    || fail "$E_AUTH_REQUIRED" "_self_account requires sudo from an agent seat."
  seat=$(_gate_uid_to_agent "$ruid")
  [[ -n "$seat" ]] || fail "$E_AUTH_REQUIRED" "_self_account caller uid ${ruid} is not an agent seat."

  SELF_ACCOUNT_DELEGATED=1
  case "${wire[1]}" in
    usage)
      (( ${#wire[@]} == 2 )) || fail "$E_VALIDATION" "_self_account usage takes no arguments."
      cmd_account_usage ;;
    list)
      # DIVE-6430: the accounts with their signed-in types, read as root. Names,
      # types, bound seats and sign-in metadata (provider, model, when), never a
      # credential's contents.
      (( ${#wire[@]} == 2 )) || fail "$E_VALIDATION" "_self_account list takes no arguments."
      cmd_account_list ;;
    set)
      (( ${#wire[@]} == 3 )) || fail "$E_VALIDATION" "_self_account set takes exactly one account name."
      local account="${wire[2]}"
      # The account name is the only caller-chosen value. cmd_config checks it
      # again and refuses one the box does not hold; this is the cheap shape check.
      [[ "$account" == "default" ]] || valid_profile_name "$account" \
        || fail "$E_VALIDATION" "_self_account set: invalid account name."
      with_registry_lock cmd_agent_set_account "$seat" "$account" ;;
    rotate)
      # DIVE-6121: the seat hit a usage wall. The reset epoch is the only
      # caller-chosen value; cmd_agent_rotation_rotate re-checks it, refuses a
      # seat whose rotation is off, and picks the destination itself.
      (( ${#wire[@]} == 3 )) || fail "$E_VALIDATION" "_self_account rotate takes exactly one reset epoch."
      [[ "${wire[2]}" =~ ^[0-9]{1,12}$ ]] || fail "$E_VALIDATION" "_self_account rotate: the reset must be an epoch."
      with_registry_lock cmd_agent_rotation_rotate "$seat" "--wall=${wire[2]}" ;;
    *)
      fail "$E_VALIDATION" "_self_account allows only usage, list, set or rotate." ;;
  esac
}

# ---------------------------------------------------------------------------
# DIVE-7118: `agent recover <seat> [--to=<account|default>]` — the lead moves a
# stuck seat to another login and restarts it, without root.
#
# witty-palm, 2026-10-27: four seats on one login stopped answering, and the
# box's lead could see it and could not act: `agent restart`, `agent set-account`
# and `agent config set auth-profile` are root verbs. This is the narrow form of
# the two it needed, on the _self_account template (DIVE-5367): the caller half
# crosses `sudo -n /usr/local/bin/5dive _lead_account` with the operation on
# stdin, and the root half re-derives the CALLER from SUDO_UID and lets only a
# seat the registry records as `admin` through. No sudoers line is added for
# anyone: an admin seat's grant already reaches the exact path, and a standard
# seat's does not, so it is refused before the root half runs.
#
# What it can do: restart one named seat, or bind it to an account the box
# already holds (cmd_config refuses one it does not) and restart it — the
# set-account plumbing, deferred restart included. Nothing that adds, signs in
# or removes an account.
cmd_agent_recover() {
  local seat="" to="" a
  for a in "$@"; do
    case "$a" in
      --to=*) to="${a#--to=}"; [[ -n "$to" ]] || fail "$E_USAGE" "--to needs an account name (or default)" ;;
      -*)     fail "$E_USAGE" "unknown flag: $a (usage: 5dive agent recover <agent> [--to=<account|default>])" ;;
      *)      [[ -z "$seat" ]] && seat="$a" || fail "$E_USAGE" "extra arg: $a" ;;
    esac
  done
  [[ -n "$seat" ]] || fail "$E_USAGE" "usage: 5dive agent recover <agent> [--to=<account|default>]"
  valid_name "$seat" || fail "$E_VALIDATION" "invalid agent name: $seat"
  [[ -z "$to" || "$to" == default ]] || valid_profile_name "$to" || fail "$E_VALIDATION" "invalid account name: $to"
  if ! _gate_is_root; then
    local mode=text rc=0
    (( ${JSON_MODE:-0} )) && mode=json
    sudo -n -l /usr/local/bin/5dive _lead_account >/dev/null 2>&1 \
      || fail "$E_PERMISSION" "only the box's admin (lead) seat can recover another seat. Ask the owner, or the lead, to run: 5dive agent recover ${seat}${to:+ --to=$to}"
    if [[ -n "$to" ]]; then printf '%s\0' "$mode" set "$seat" "$to"
    else printf '%s\0' "$mode" restart "$seat"; fi | sudo -n /usr/local/bin/5dive _lead_account || rc=$?
    (( rc == 0 )) || mark_reported
    return "$rc"
  fi
  _agent_recover_do "$seat" "$to"
}

# Root side of both paths. The registry lock is taken here, once.
_agent_recover_do() { # <seat> [account]
  if [[ -n "${2:-}" ]]; then
    with_registry_lock cmd_agent_set_account "$1" "$2"
  else
    with_registry_lock cmd_restart "$1"
  fi
}

# Root half. Reached ONLY through sudo (an admin seat's grant) or by root.
cmd_lead_account_delegated() {
  _gate_is_root || fail "$E_PERMISSION" "_lead_account is a privileged internal primitive (reachable only through sudo)."
  [[ $# -eq 0 ]] || fail "$E_USAGE" "_lead_account takes no arguments (the operation is read from stdin, the caller from the sudo caller)."
  local -a wire=(); local a
  while IFS= read -r -d '' a; do wire+=("$a"); done
  (( ${#wire[@]} >= 3 )) || fail "$E_VALIDATION" "_lead_account requires an output mode, an operation and a seat on stdin."
  case "${wire[0]}" in
    json) JSON_MODE=1 ;;
    text) JSON_MODE=0 ;;
    *)    fail "$E_VALIDATION" "_lead_account output mode must be json or text." ;;
  esac
  local ruid="${SUDO_UID:-}" caller="" iso=""
  [[ "$ruid" =~ ^[0-9]+$ && "$ruid" != 0 ]] \
    || fail "$E_AUTH_REQUIRED" "_lead_account requires sudo from an agent seat."
  caller=$(_gate_uid_to_agent "$ruid")
  [[ -n "$caller" ]] || fail "$E_AUTH_REQUIRED" "_lead_account caller uid ${ruid} is not an agent seat."
  # The registry is root-written; the seat cannot raise its own isolation.
  iso=$(registry_read | jq -r --arg n "$caller" '.agents[$n].isolation // ""')
  [[ "$iso" == admin ]] \
    || fail "$E_PERMISSION" "only the box's admin (lead) seat can recover another seat; '${caller}' is '${iso:-unknown}'."
  local seat="${wire[2]}"
  valid_name "$seat" || fail "$E_VALIDATION" "_lead_account: invalid agent name."
  case "${wire[1]}" in
    restart)
      (( ${#wire[@]} == 3 )) || fail "$E_VALIDATION" "_lead_account restart takes exactly one seat."
      _agent_recover_do "$seat" ;;
    set)
      (( ${#wire[@]} == 4 )) || fail "$E_VALIDATION" "_lead_account set takes a seat and one account name."
      [[ "${wire[3]}" == default ]] || valid_profile_name "${wire[3]}" \
        || fail "$E_VALIDATION" "_lead_account set: invalid account name."
      _agent_recover_do "$seat" "${wire[3]}" ;;
    *)
      fail "$E_VALIDATION" "_lead_account allows only restart or set." ;;
  esac
}
