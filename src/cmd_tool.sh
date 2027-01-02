# cmd_tool — the box's tool keys (DIVE-5366): GitHub, Vercel, Stripe, Cloudflare,
# Meta, ElevenLabs, fal and Higgsfield, saved by pasting a key in the Telegram
# Mini App (Settings -> Tools), never at a terminal.
#
# The dashboard's Connect tools are CLI logins run in a terminal (`gh auth
# login`, `vercel login`, ...), and a login writes a credentials file for the
# ONE user who ran it, so no agent seat sees it. Here every tool is the env var
# its own CLI or SDK already reads (GH_TOKEN, VERCEL_TOKEN, STRIPE_API_KEY, ...),
# kept in one file every agent's shell loads:
#
#   /etc/5dive/connectors/tools.sh   640 root:claude, lines `export KEY='value'`
#
# 5dive-agent@.service points BASH_ENV at /usr/local/lib/5dive/tool-env.sh, a
# 644 shim install.sh writes that sources this file when the seat can read it,
# so each command an agent runs (every Bash tool call is a fresh non-interactive
# bash) reads the CURRENT keys: a save or a remove reaches a running agent on
# its next command, no restart. Missing file = no keys. A sandboxed seat (not in
# group claude) reads neither the keys nor an error (DIVE-5373).
#
# The Mini App reaches the box over the exec tunnel (`sudo -n 5dive tool ...`,
# the box key stays in the app, DIVE-462), the same way it saves an AI key.
# Values cross on STDIN only, one line per field, never argv: argv is audited.

TOOLS_ENV_FILE="${CONNECTORS_DIR}/tools.sh"
TOOLS_WRITE_LOCK="/run/5dive-tool-write.lock"
# DIVE-12039: --agents / --only, set by cmd_tool; a direct _tool_set has neither.
_TOOL_AGENTS_ARG="" _TOOL_AGENTS_GIVEN=0 _TOOL_ONLY=0

# id -> the env vars it fills, in the order the values arrive on stdin. Higgsfield
# is its REST key + secret (HF_API_KEY/HF_API_SECRET, what its SDK reads): its
# CLI logs in only by OAuth to the box's own localhost (DIVE-4489), so an agent
# calls the API with these instead. Meta's ads CLI reads ACCESS_TOKEN and
# AD_ACCOUNT_ID by those exact names.
declare -gA TOOL_ENV=(
  [github]="GH_TOKEN"
  [vercel]="VERCEL_TOKEN"
  [stripe]="STRIPE_API_KEY"
  [cloudflare]="CLOUDFLARE_API_TOKEN"
  [meta]="ACCESS_TOKEN AD_ACCOUNT_ID"
  [elevenlabs]="ELEVENLABS_API_KEY"
  [fal]="FAL_KEY"
  [higgsfield]="HF_API_KEY HF_API_SECRET"
  # AWS (DIVE-5934): an IAM access key pair, the two names the aws CLI and every
  # AWS SDK read before any config file.
  [aws]="AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY"
  # Business apps (DIVE-5513): CRMs, calendars and accounting a partner cabinet
  # saves for its clients. Bitrix24 is its whole inbound-webhook URL (portal, user
  # and code in one), amoCRM is the account's domain then its token, and Pipedrive
  # is its token alone (api.pipedrive.com needs no company domain). An app outside
  # this list goes through --env below, not into this table.
  [bitrix24]="BITRIX24_WEBHOOK_URL"
  [amocrm]="AMOCRM_DOMAIN AMOCRM_TOKEN"
  [hubspot]="HUBSPOT_TOKEN"
  [pipedrive]="PIPEDRIVE_TOKEN"
  [notion]="NOTION_TOKEN"
  [asana]="ASANA_TOKEN"
  [calendly]="CALENDLY_TOKEN"
  [lexoffice]="LEXOFFICE_API_KEY"
  [sevdesk]="SEVDESK_API_TOKEN"
  [holded]="HOLDED_API_KEY"
  # Phone calls (DIVE-9570): the owner's own voice-platform account. The agent
  # calls the platform's API with this key to set up its phone assistant, and
  # calls and numbers bill on that account, never through 5dive. ElevenLabs
  # (above) doubles as one. Each is the variable the platform's docs name.
  [vapi]="VAPI_API_KEY"
  [retell]="RETELL_API_KEY"
  # DIVE-9883: Twilio, the owner's own account. Local numbers in other countries
  # (bought there, then imported into the owner's Retell or Vapi) and the text
  # codes sites send at sign-up. The two names Twilio's CLI and SDKs read.
  [twilio]="TWILIO_ACCOUNT_SID TWILIO_AUTH_TOKEN"
  # DIVE-9959: Telnyx, the owner's own account: numbers and its own voice AI
  # from one vendor, so an employee answers and places calls with no second
  # platform. The variable Telnyx's docs and SDKs read.
  [telnyx]="TELNYX_API_KEY"
  # DIVE-10569: Mailbox.bot, the owner's own account: a US postal address whose
  # letters arrive scanned, and paper letters sent by post. Letters bill on that
  # account from its prepaid credits, never through 5dive. The variable
  # Mailbox.bot's own docs and skill read.
  [mailbox]="MAILBOX_BOT_API_KEY"
  # DIVE-10823: iCloud Calendar, the owner's own Apple ID: its login (the Apple
  # ID's email or phone) then an app-specific password made at account.apple.com,
  # never the Apple ID's own password. Agents read and, on the owner's yes, add
  # or change events over CalDAV (caldav.icloud.com); they show on the iPhone.
  # DIVE-11133: the same password opens Contacts (CardDAV) and Mail (IMAP/SMTP),
  # so the owner sees "iCloud"; the id stays icloud-calendar so a saved key keeps working.
  [icloud-calendar]="ICLOUD_LOGIN ICLOUD_APP_PASSWORD"
  # DIVE-11410: Cloudbeds, the hotel's own account: its API key, read scopes only.
  # The cloudbeds plugin (TOOL_PLUGIN) reads bookings with it and never writes one.
  [cloudbeds]="CLOUDBEDS_API_KEY"
)
# DIVE-11410: a tool whose agents need a host plugin to use it. `tool set` checks
# the key first (_tool_check), then installs the plugin if the box has not got it.
declare -gA TOOL_PLUGIN=(
  [cloudbeds]="cloudbeds@5dive-plugins"
)
# DIVE-10569: a tool whose key has a known shape is checked on the box, where
# its key is pasted now (the box's own page, `secret link --tool=`), with the
# words the page shows on a refusal. Mailbox.bot: the agent key, never the
# member key (sk_live_), which runs the whole account.
declare -gA TOOL_KEY_RE=(
  [mailbox]='^sk_agent_[A-Za-z0-9_-]{8,}$'
  # The characters the cloudbeds plugin takes; none can end a quoted curl header.
  [cloudbeds]='^[A-Za-z0-9._~+/=-]{8,}$'
)
declare -gA TOOL_KEY_HINT=(
  [mailbox]="Use an agent key from your Mailbox.bot dashboard: it starts with sk_agent_."
  [cloudbeds]="Copy the whole API key exactly as Cloudbeds shows it, and nothing else."
  [icloud-calendar]="Use an app-specific password from account.apple.com (Sign-In and Security): four groups of four letters, like abcd-efgh-ijkl-mnop. Never your Apple ID password."
)
# DIVE-10823: a tool with two values checks each by its variable, not by its id:
# the Apple ID is free-form, the app-specific password has Apple's one shape.
declare -gA TOOL_VAR_RE=(
  [ICLOUD_APP_PASSWORD]='^[a-z]{4}-[a-z]{4}-[a-z]{4}-[a-z]{4}$'
)
# DIVE-10823: what the box's own key page calls each box and the tool, where a
# variable name would mean nothing to the owner. Absent: the variable / the id.
declare -gA TOOL_VAR_LABEL=(
  [ICLOUD_LOGIN]="Apple ID (email or phone)"
  [ICLOUD_APP_PASSWORD]="App-specific password"
)
declare -gA TOOL_NAME=(
  [icloud-calendar]="iCloud"
  [cloudbeds]="Cloudbeds"
)
TOOL_IDS=(github vercel stripe cloudflare meta elevenlabs fal higgsfield aws
  bitrix24 amocrm hubspot pipedrive notion asana calendly lexoffice sevdesk
  holded vapi retell twilio telnyx mailbox icloud-calendar cloudbeds)

# Any other app (DIVE-5627): the CALLER names its variables, so a partner keeps
# its own app list in its own code and this catalog stays the shared one.
#   tool set <id> --env="A_TOKEN B_LOGIN"   tool rm <id> --env=A_TOKEN,B_LOGIN
#   tool ls --tool=<id>:A_TOKEN,B_LOGIN     (repeatable; listed after the catalog)
# Nothing but the keys themselves is stored. A variable must be a credential name
# or end in _LOGIN, _USER or _DOMAIN, under the same reserved prefixes as a
# secret-gate key (_tools_var_reserved), and may not be a catalog tool's own
# variable: a custom id must never overwrite GH_TOKEN. --env on a catalog id must
# name exactly its catalog variables.
TOOL_CUSTOM_ID_RE='^[a-z][a-z0-9-]{0,31}$'
TOOL_CUSTOM_MAX_VARS=4

# Printable ASCII with no space and no single quote: every real key and token
# fits, and the value can then sit inside '...' in a file bash sources with no
# way to end the quote. 4,096, not 1,024: an amoCRM long-lived token is an RS256
# JWT that runs past 1,024 (DIVE-8380, report 946).
_tool_value_ok() {
  local LC_ALL=C
  [[ "$1" =~ ^[!-~]{1,4096}$ && "$1" != *"'"* ]]
}

_tool_usage() {
  cat >&2 <<'EOF'
5dive tool — keys for the tools your agents use (GitHub, Vercel, Stripe, ...)

  5dive tool ls [--json]       which tools have a key and who can use it (never the key)
  5dive tool set <tool> [--agents=a,b]
                               save its key; values on STDIN, one line per field.
                               With --agents only those agents can use it. A key
                               already limited stays limited when it is replaced;
                               --agents=all opens it to everyone.
  5dive tool rm <tool>         forget its key
  5dive tool grant <tool|KEY> --agents=a,b [--only]
                               let these agents use it too; --only makes them the
                               only ones; --agents=all is every agent
  5dive tool revoke <tool|KEY> --agents=a,b
                               these agents stop getting it. It names each one that
                               still holds it: a running agent keeps the value it
                               started with until it is restarted.

  Limiting a key keeps it out of the other agents' environments. It does not stop
  an agent with full root (5dive agent list: admin): that one can read any key here.

  Tools and the variables each fills, in stdin order:
    github GH_TOKEN · vercel VERCEL_TOKEN · stripe STRIPE_API_KEY
    cloudflare CLOUDFLARE_API_TOKEN · meta ACCESS_TOKEN AD_ACCOUNT_ID
    elevenlabs ELEVENLABS_API_KEY · fal FAL_KEY
    higgsfield HF_API_KEY HF_API_SECRET
    aws AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY

  Business apps:
    bitrix24 BITRIX24_WEBHOOK_URL · amocrm AMOCRM_DOMAIN AMOCRM_TOKEN
    hubspot HUBSPOT_TOKEN · pipedrive PIPEDRIVE_TOKEN
    notion NOTION_TOKEN · asana ASANA_TOKEN · calendly CALENDLY_TOKEN
    lexoffice LEXOFFICE_API_KEY · sevdesk SEVDESK_API_TOKEN · holded HOLDED_API_KEY

  Phone calls (your own account; calls bill there):
    vapi VAPI_API_KEY · retell RETELL_API_KEY · elevenlabs ELEVENLABS_API_KEY
    twilio TWILIO_ACCOUNT_SID TWILIO_AUTH_TOKEN   (numbers abroad, text codes)
    telnyx TELNYX_API_KEY   (numbers and voice AI from one vendor)

  Post (your own account; letters bill there):
    mailbox MAILBOX_BOT_API_KEY   (a postal address, scanned letters, letters sent)

  iCloud (your own Apple ID; Calendar, Contacts and Mail, as on your iPhone):
    icloud-calendar ICLOUD_LOGIN ICLOUD_APP_PASSWORD   (an app-specific password)

  Hotel (your own account; bookings are read, never changed):
    cloudbeds CLOUDBEDS_API_KEY   (checked with Cloudbeds before it is saved)

  Any other app: name its variables (credential names, or *_LOGIN/_USER/_DOMAIN)
    5dive tool set <id> --env="APP_LOGIN APP_TOKEN"
    5dive tool rm <id> --env="APP_LOGIN APP_TOKEN"
    5dive tool ls --tool=<id>:APP_LOGIN,APP_TOKEN    (repeatable)

  Agents' commands see them as environment variables, from their next command
  on. set, rm, grant and revoke are root-only.

  Google signs in instead of taking a key, through Google's own Workspace CLI
  (one sign-in serves every agent). First make your own free sign-in file at
  console.cloud.google.com/auth/overview/personal (a Desktop app, AI agent ticked):
    5dive tool google client           that .json file, on STDIN
    5dive tool google start            -> {session, state}
    5dive tool google poll <session>   -> state, url to open, account when done
    5dive tool google submit <session> the whole address your browser ended on
                                       after you allowed access, on STDIN
    5dive tool google cancel <session>
    5dive tool rm google               sign every agent out (the file stays)
  Every google verb, and rm google, is root-only.

  QuickBooks and Xero sign in too, through 5dive's own apps: open one link, allow.
  Agents then see QUICKBOOKS_ACCESS_TOKEN QUICKBOOKS_REALM_ID QUICKBOOKS_API_BASE,
  or XERO_ACCESS_TOKEN XERO_CLIENT_BEARER_TOKEN XERO_TENANT_ID, kept fresh.
    5dive tool quickbooks|xero start            -> {session, url to open}
    5dive tool quickbooks|xero poll <session>   -> pending_url, ok + account, error
    5dive tool quickbooks|xero cancel <session>
    5dive tool rm quickbooks|xero               sign every agent out
    5dive tool ledger-refresh [--force]         renew the tokens (cron runs it every 10 min)
  All root-only.

  An agent's own phone number (the app's Phone row on the agent's sheet):
    5dive tool phone status <agent> [--json]  its number, the account it is on,
                                     and which phone tools have a key
    5dive tool phone set <agent> --number=+14155550134 --platform=retell|vapi|elevenlabs|twilio|telnyx [--texts]
                                     the agent records the number it was given
    5dive tool phone off <agent>     the agent stops using it (the number stays
                                     on your account: release it there)
  set and off are root-only.

  Tailscale puts this server on your own private network:
    5dive tool set tailscale     an auth key (tskey-auth-...) on STDIN; joins with
                                 shields up, so nothing on the network can reach in
    5dive tool rm tailscale      leave the network (tailscale logout)
EOF
}

cmd_tool() {
  local sub="${1:-}"; shift || true
  local a rest=()
  _TOOL_ENV_ARG="" _TOOL_ENV_GIVEN=0 _TOOL_LS_EXTRA=() _TOOL_AGENTS_ARG="" _TOOL_AGENTS_GIVEN=0 _TOOL_ONLY=0
  for a in "$@"; do
    case "$a" in
      --json) JSON_MODE=1 ;;
      # Commas or spaces: a remote caller sends one argv word with no space in it.
      --env=*) _TOOL_ENV_ARG="${a#--env=}"; _TOOL_ENV_ARG="${_TOOL_ENV_ARG//,/ }"; _TOOL_ENV_GIVEN=1 ;;
      --tool=*) _TOOL_LS_EXTRA+=("${a#--tool=}") ;;
      --agents=*) _TOOL_AGENTS_ARG="${a#--agents=}"; _TOOL_AGENTS_GIVEN=1 ;;
      --only) _TOOL_ONLY=1 ;;
      *) rest+=("$a") ;;
    esac
  done
  # Only these three take --agents: anywhere else it would be dropped unsaid.
  (( ! _TOOL_AGENTS_GIVEN && ! _TOOL_ONLY )) || [[ "$sub" == set || "$sub" == grant || "$sub" == revoke ]] \
    || fail "$E_USAGE" "--agents and --only go with tool set, grant or revoke"
  case "$sub" in
    ls|list|"") _tool_ls ;;
    # DIVE-12039: who can use a saved key.
    grant|revoke) _tool_readers "$sub" "${rest[@]}" ;;
    set) _tool_set "${rest[@]}" ;;
    rm|remove) _tool_rm "${rest[@]}" ;;
    google) _tool_google "${rest[@]}" ;;
    # DIVE-10695: QuickBooks and Xero sign in through 5dive's own apps (cmd_tool_ledger.sh).
    quickbooks|xero) _tool_ledger "$sub" "${rest[@]}" ;;
    # Hidden, root: /etc/cron.d/5dive-ledger keeps their access tokens fresh.
    ledger-refresh) _tool_ledger_refresh "${rest[@]}" ;;
    # DIVE-9982: the number an agent answers and calls from (its record, never a key).
    phone) _tool_phone "${rest[@]}" ;;
    # DIVE-10121: hidden, root. The owner's live-call Google key, for 5dive's API.
    live-key) _tool_live_key "${rest[@]}" ;;
    # DIVE-9740: hidden, root. Installs the skills a just-saved tool drives
    # (TOOL_AGENT_SKILLS) on every existing employee; `tool set` starts it detached.
    _install_skills) _tool_install_skills "${rest[@]}" ;;
    # DIVE-11410: hidden, root. The plugin a just-saved tool needs (TOOL_PLUGIN).
    _install_plugin) _tool_install_plugin "${rest[@]}" ;;
    -h|--help|help) _tool_usage ;;
    *) fail "$E_USAGE" "unknown tool command: $sub (ls|set|rm|grant|revoke|google|quickbooks|xero|ledger-refresh|phone|live-key)" ;;
  esac
}

_tool_known() { [[ -n "${1:-}" && -n "${TOOL_ENV[$1]+x}" ]]; }

# DIVE-10121: the owner's own Google AI key for the app's live calls. The Mini
# App saves it as a custom tool (`tool set gemini-live --env=LIVE_CALL_GEMINI_KEY`,
# 5dive-api MINIAPP_TOOL_ENV); not GEMINI_API_KEY, which a Gemini agent's own
# sign-in reads (_tools_var_reserved refuses GEMINI_*). 5dive's API reads it back
# over the box's exec rail for one call's token mint (5dive-api live-call.ts) and
# never stores it. Root only, since it prints a secret; the Mini App's exec
# passthrough never forwards this verb. Answers {ok, data:{key, openai}}, each null
# when none is saved; the keys go to jq on stdin, never in argv.
# DIVE-10973: `openai` is the owner's own OpenAI API key for a live call on OpenAI's
# voice (`tool set openai-live --env=LIVE_CALL_OPENAI_KEY`), read in the same call.
# Not OPENAI_API_KEY: _tools_var_reserved refuses OPENAI_* (a Codex seat reads it).
TOOL_LIVE_KEY_VAR="LIVE_CALL_GEMINI_KEY"
TOOL_LIVE_OPENAI_KEY_VAR="LIVE_CALL_OPENAI_KEY"
_tool_live_key() {
  require_root tool live-key
  (( $# == 0 )) || fail "$E_USAGE" "usage: 5dive tool live-key --json"
  local key="" openai=""
  _key_index
  _key_value "$TOOL_LIVE_KEY_VAR" && key="$_KEY_VALUE"
  _key_value "$TOOL_LIVE_OPENAI_KEY_VAR" && openai="$_KEY_VALUE"
  _KEY_VALUE=""
  if (( JSON_MODE )); then
    # One line each on stdin (a key never holds a newline: the set path refuses one).
    printf '%s\n%s\n' "$key" "$openai" | jq -Rsc 'split("\n") as $l
      | {ok: true, data: {key: (if $l[0] == "" then null else $l[0] end), openai: (if $l[1] == "" then null else $l[1] end)}}'
  elif [[ -n "$key" ]]; then
    printf '%s\n' "$key"
  else
    fail "$E_NOT_FOUND" "no live-call Google key saved (the app: Settings, Connect tools, Google AI for calls)"
  fi
}

# A custom tool's variable (see TOOL_CUSTOM_ID_RE above). Returns 0 when usable.
_tool_custom_var_ok() {
  local n="$1" v
  [[ "$n" =~ ^[A-Z][A-Z0-9_]{0,63}$ ]] || return 1
  for v in "${TOOL_ENV[@]}"; do [[ " $v " == *" $n "* ]] && return 1; done
  # DIVE-10695: the sign-ins' variables belong to `tool quickbooks|xero`.
  declare -F _tool_ledger_var >/dev/null && _tool_ledger_var "$n" && return 1
  case "$n" in
    # The suffix stands in for a credential one; the prefix rules still apply.
    ?*_LOGIN|?*_USER|?*_DOMAIN) ! _tools_var_reserved "${n}_KEY" ;;
    *) ! _tools_var_reserved "$n" ;;
  esac
}

# The variables of <id>, space-separated, into _TOOL_VARS: the catalog's for a
# catalog id, else the caller's own list (validated). Fails with a usage error.
_tool_resolve() {
  local id="${1:-}" given="${3:-0}" v seen=" " n=0 list
  [[ "$id" == "$TOOL_TAILSCALE_ID" ]] \
    && fail "$E_USAGE" "tailscale joins the server to your network rather than saving a key: 5dive tool set tailscale (and tool rm tailscale to leave)"
  local -a words=()
  read -ra words <<<"${2:-}"
  list="${words[*]}"
  [[ "$id" == "$TOOL_GOOGLE_ID" ]] \
    && fail "$E_USAGE" "google signs in rather than taking a key: 5dive tool google start (and tool rm google to sign out)"
  declare -F _tool_ledger_is >/dev/null && _tool_ledger_is "$id" \
    && fail "$E_USAGE" "$id signs in rather than taking a key: 5dive tool $id start (and tool rm $id to sign out)"
  if _tool_known "$id"; then
    if (( given )) && [[ "$list" != "${TOOL_ENV[$id]}" ]]; then
      fail "$E_USAGE" "$id is a catalog tool; its variables are ${TOOL_ENV[$id]}"
    fi
    _TOOL_VARS="${TOOL_ENV[$id]}"
    return 0
  fi
  (( given )) || fail "$E_USAGE" "unknown tool '${id}' (one of: ${TOOL_IDS[*]}; any other app takes --env=\"VAR ...\")"
  [[ "$id" =~ $TOOL_CUSTOM_ID_RE ]] || fail "$E_USAGE" "tool id must be lower-case letters, digits and dashes: '${id:0:40}'"
  for v in "${words[@]}"; do
    _tool_custom_var_ok "$v" \
      || fail "$E_VALIDATION" "$v cannot be a tool variable: use a credential name (*_KEY, *_TOKEN, *_SECRET, *_PASSWORD) or *_LOGIN/_USER/_DOMAIN, not one another tool or the box already uses"
    [[ "$seen" == *" $v "* ]] && fail "$E_USAGE" "$v is named twice in --env"
    seen+="$v "; n=$((n+1))
  done
  (( n >= 1 && n <= TOOL_CUSTOM_MAX_VARS )) || fail "$E_USAGE" "--env names 1 to $TOOL_CUSTOM_MAX_VARS variables, space-separated"
  _TOOL_VARS="$list"
}

# The vars that have a non-empty line in the file. Names only: the value is
# never read into a variable. A file with no key left in it (rm of the last
# one keeps the header) is a grep no-match, exit 1, which pipefail would turn
# into a reasonless `tool ls` failure — the Mini App's Tools screen then could
# not list at all (divine-owl, 2026-10-03). No match means no keys, not an error.
# DIVE-10050: the path component that keeps THIS caller from reading the tool
# keys (a dir it cannot enter, or tools.sh itself); empty when it can read them
# or there are none. Root reads everything, so it is only ever set for a seat.
_tool_keys_blocker() {
  (( EUID == 0 )) && return 0
  connectors_reach_blocker "$TOOLS_ENV_FILE"
}

# Every box key saved in the owner's store: for everyone, or for named agents.
_tool_set_vars() {
  local f
  _tool_shared_vars
  for f in "$(_key_dir)"/*.sh; do [[ -f "$f" ]] && { f="${f##*/}"; printf '%s\n' "${f%.sh}"; }; done
  return 0
}
# The ones every agent loads (tools.sh).
_tool_shared_vars() {
  [[ -r "$TOOLS_ENV_FILE" ]] || return 0
  { grep -oE "^export [A-Z_][A-Z0-9_]*='[^']" "$TOOLS_ENV_FILE" 2>/dev/null || true; } \
    | sed -E "s/^export ([A-Z0-9_]+)=.*/\1/"
}

# ── DIVE-12039: who can use a key ───────────────────────────────────────────
# A key is for everyone (tools.sh), for one team (teams/<team>.sh, DIVE-10041),
# or for the agents the owner named (keys/<KEY>.sh, lib/validation.sh). Same
# file shape and the same writer for the last two (_scoped_key_put/_grant in
# cmd_secret.sh); the BASH_ENV shim sources whichever this seat can read.
#
# It keeps a key away from an agent that has no business with it, and out of
# the environment that agent might print. It is not a wall against an agent
# with full root, which reads every file on the box; the help says so.

# _key_agents_resolve <a,b | all> — sets _KEY_AGENTS to "all" or the names,
# space-separated. A name that is no agent here, or a sandboxed one (it cannot
# reach /etc/5dive at all), is refused before anything is written.
_key_agents_resolve() {
  local n reg; local -a ns=()
  _KEY_AGENTS=""
  read -ra ns <<<"${1//,/ }"
  (( ${#ns[@]} )) || fail "$E_USAGE" "--agents names who can use the key: --agents=<agent>[,<agent>...], or --agents=all"
  if [[ "${ns[*]}" == all ]]; then _KEY_AGENTS=all; return 0; fi
  reg=$(registry_read 2>/dev/null) || fail "$E_GENERIC" "cannot read the list of agents, so --agents cannot be checked. Nothing was changed"
  for n in "${ns[@]}"; do
    [[ "$n" != all ]] || fail "$E_USAGE" "--agents takes agent names or 'all', not both"
    valid_name "$n" && jq -e --arg n "$n" '.agents[$n] != null' <<<"$reg" >/dev/null 2>&1 \
      || fail "$E_NOT_FOUND" "no agent named '${n:0:40}' on this server (5dive agent list). Nothing was changed"
    [[ "$(jq -r --arg n "$n" '.agents[$n].isolation // "standard"' <<<"$reg")" != sandboxed ]] \
      || fail "$E_VALIDATION" "$n is sandboxed: it can read no saved key at all. Nothing was changed"
    [[ " $_KEY_AGENTS " == *" $n "* ]] || _KEY_AGENTS+="${_KEY_AGENTS:+ }$n"
  done
}
# _key_agents_filter <a,b> — the ones that are here and can read a key at all.
_key_agents_filter() {
  registry_read 2>/dev/null | jq -r --arg a "$1" '.agents as $r | [$a | split(",")[]
    | select($r[.] != null and ($r[.].isolation // "standard") != "sandboxed")] | join(",")' 2>/dev/null
}
# Every agent a box-wide key reaches, space-separated.
_key_everyone() {
  registry_read 2>/dev/null | jq -r '[.agents // {} | to_entries[] | select((.value.isolation // "standard") != "sandboxed") | .key] | join(" ")' 2>/dev/null
}
# _key_scope_for <KEY> <all | names | ""> — who a save of KEY is for: what was
# asked, else what it is now, so replacing a key never widens it. rc 1 with a
# reason when the current list cannot be read.
_key_scope_for() {
  local names
  if [[ -n "$2" ]]; then printf '%s' "$2"; return 0; fi
  _key_named "$1" || { printf all; return 0; }
  names=$(_key_readers "$1") || { printf 'cannot read who can use %s now (%s)' "$1" "$(_key_readers_file)"; return 1; }
  printf '%s' "${names//$'\n'/ }"
}
_key_words() { [[ -n "$1" ]] && printf '%s' "${1// /, }" || printf 'no agent'; }

# _key_index — reads every store once, names only, into:
#   _KX_SCOPE[KEY]   all | named | team      _KX_TEAMS[KEY]  the teams that have it
#   _KX_READERS[KEY] who, unless all          _KX_MINE[KEY]   set when THIS seat reads it
declare -gA _KX_SCOPE=()
declare -gA _KX_READERS=()
declare -gA _KX_TEAMS=()
declare -gA _KX_MINE=()
_key_index() {
  local v names f t m d vars
  _KX_SCOPE=(); _KX_READERS=(); _KX_TEAMS=(); _KX_MINE=()
  vars=$(_tool_shared_vars) || true
  for v in $vars; do _KX_SCOPE[$v]=all; _KX_MINE[$v]=1; done
  for f in "$(_key_dir)"/*.sh; do
    [[ -f "$f" ]] || continue
    v="${f##*/}"; v="${v%.sh}"
    [[ -z "${_KX_SCOPE[$v]:-}" ]] || continue
    _KX_SCOPE[$v]=named; [[ -r "$f" ]] && _KX_MINE[$v]=1
    names=$(_key_readers "$v") || names="?"
    _KX_READERS[$v]="${names//$'\n'/ }"
  done
  d="${CONNECTORS_DIR}/teams"
  for f in "$d"/*.sh; do
    [[ -f "$f" && -r "$f" ]] || continue
    t="${f##*/}"; t="${t%.sh}"; names=""
    declare -F _team_secret_members >/dev/null && names=$(_team_secret_members "$t" 2>/dev/null)
    while IFS= read -r v; do
      [[ -n "$v" ]] || continue
      _KX_TEAMS[$v]+="${_KX_TEAMS[$v]:+ }$t"
      [[ -z "${_KX_SCOPE[$v]:-}" || "${_KX_SCOPE[$v]}" == team ]] || continue
      _KX_SCOPE[$v]=team; _KX_MINE[$v]=1
      for m in $names; do
        [[ " ${_KX_READERS[$v]:-} " == *" $m "* ]] || _KX_READERS[$v]+="${_KX_READERS[$v]:+ }$m"
      done
    done < <(sed -nE "s#^export ([A-Z_][A-Z0-9_]*)_FILE='${f%.sh}\.d/\1'\$#\1#p; t; s/^export ([A-Z_][A-Z0-9_]*)='[^'].*/\1/p" "$f" 2>/dev/null)
  done
}

# _key_value <KEY> — its value into _KEY_VALUE (never printed), from the store
# _key_index found it in. rc 1 when there is none.
_key_value() {
  local v="$1" f line t="${_KX_TEAMS[$1]:-}"
  _KEY_VALUE=""
  case "${_KX_SCOPE[$v]:-}" in
    all) f="$TOOLS_ENV_FILE" ;;
    named) f=$(_key_file "$v") ;;
    team) f="${CONNECTORS_DIR}/teams/${t%% *}.sh" ;;
    *) return 1 ;;
  esac
  if [[ -f "${f%.sh}.d/$v" ]] && grep -qxF "export ${v}_FILE='${f%.sh}.d/$v'" "$f"; then
    _KEY_VALUE=$(<"${f%.sh}.d/$v")
  else
    while IFS= read -r line; do
      [[ "$line" == "export ${v}='"*"'" ]] && { _KEY_VALUE="${line#*\'}"; _KEY_VALUE="${_KEY_VALUE%\'}"; }
    done <"$f"
  fi
  [[ -n "$_KEY_VALUE" ]]
}

# _key_put_named <KEY> <value> <names> — save it for exactly these agents. The
# list goes first: a crash in between leaves a file nobody but root can read.
_key_put_named() {
  local v="$1" value="$2" names="$3"
  command -v setfacl >/dev/null 2>&1 \
    || fail "$E_NOT_INSTALLED" "this server has no setfacl (package acl), so a key cannot be limited to some agents. Nothing was changed"
  _team_value_is_file "$value" || _tool_value_ok "$value" \
    || fail "$E_VALIDATION" "$v must be one line of printable characters, no spaces or quotes. Nothing was saved"
  _key_dir_ensure
  _key_set_readers "$v" "$names" || fail "$E_GENERIC" "could not record who can use $v. Nothing was saved"
  _scoped_key_put "$(_key_file "$v")" "$v" "# 5dive key (DIVE-12039). Read by the agents its owner named only (5dive tool ls), through BASH_ENV." "$v" "$value"
  _key_apply "$v"
}
_key_dir_ensure() {
  local d; d=$(_key_dir)
  [[ ! -L "$d" ]] || fail "$E_GENERIC" "$d is a link; nothing was saved"
  [[ -d "$d" ]] || install -d -m 750 -g claude "$d" 2>/dev/null || mkdir -p "$d"
  connectors_reach_reconcile >/dev/null 2>&1 || true
}
_key_set_readers() { _key_readers_store '.[$k] = ($n | split(" ") | map(select(. != "")))' --arg k "$1" --arg n "$2"; }
# The file's readers become the recorded ones.
_key_apply() { _scoped_key_grant "$(_key_file "$1")" root "$1" < <(_key_readers "$1"); }
# Forget the named copy of <KEY>, its key file and its list.
_key_forget() {
  local v="$1" f; f=$(_key_file "$v")
  if [[ -f "$f" ]]; then
    [[ ! -f "${f%.sh}.d/$v" ]] || { unlink "${f%.sh}.d/$v"; rmdir "${f%.sh}.d" 2>/dev/null || true; }
    unlink "$f" || fail "$E_GENERIC" "could not remove $f"
  fi
  [[ ! -f "$(_key_readers_file)" ]] || _key_readers_store 'del(.[$k])' --arg k "$v"
}

# _key_holders <KEY> <agent>... — which of these agents still have KEY in a
# running process. A saved file is read by each new command, so a removal
# reaches the next command only for a key the agent did not START with: the
# launcher sourced the file once and every child inherits it (DIVE-7974).
# Names only: the environment is matched, never printed. Root.
_key_holders() {
  local v="$1" a uid path; shift
  local -A by=() hit=()
  for a in "$@"; do uid=$(id -u "agent-$a" 2>/dev/null) && by[$uid]="$a"; done
  (( ${#by[@]} )) || return 0
  while read -r uid path; do
    a="${by[$uid]:-}"
    [[ -n "$a" && -z "${hit[$a]:-}" ]] || continue
    grep -qzE "^${v}(_FILE)?=." "$path/environ" 2>/dev/null && { hit[$a]=1; printf '%s\n' "$a"; }
  done < <(stat -c '%u %n' "${KEY_PROC_DIR:-/proc}"/[0-9]* 2>/dev/null)
  return 0
}

# _tool_readers grant|revoke <tool | KEY> — change who can use a saved key. The
# value is never asked for again and never printed.
_tool_readers() {
  local verb="$1" id="${2:-}" v scope want new cur lost="" held="" n
  require_root tool "$verb"
  [[ -n "$id" && $# -eq 2 ]] && (( _TOOL_AGENTS_GIVEN )) \
    || fail "$E_USAGE" "usage: 5dive tool $verb <tool | KEY> --agents=<agent>[,<agent>...]$([[ "$verb" == grant ]] && printf ' [--only] (or --agents=all)')"
  [[ "$verb" == grant || "$_TOOL_ONLY" == 0 ]] || fail "$E_USAGE" "--only goes with tool grant: it makes the named agents the only ones"
  local -a vars=() todo=()
  if _valid_tool_key "$id"; then
    declare -F _tool_ledger_var >/dev/null && _tool_ledger_var "$id" \
      && fail "$E_USAGE" "$id belongs to a sign-in every agent shares; it cannot be limited"
    vars=("$id")
  else
    _tool_resolve "$id" "$_TOOL_ENV_ARG" "$_TOOL_ENV_GIVEN"
    read -ra vars <<<"$_TOOL_VARS"
  fi
  _key_index
  for v in "${vars[@]}"; do [[ -n "${_KX_SCOPE[$v]:-}" ]] && todo+=("$v"); done
  (( ${#todo[@]} )) || fail "$E_NOT_FOUND" "no key is saved for $id on this server (5dive tool ls)"
  if [[ "$verb" == revoke ]]; then
    # A name that has left the box may still be on a list: check the shape only.
    want=$(tr ',' ' ' <<<"$_TOOL_AGENTS_ARG")
    for n in $want; do
      [[ "$n" != all ]] || fail "$E_USAGE" "to take a key from every agent, remove it: 5dive tool rm $id"
      valid_name "$n" || fail "$E_USAGE" "'${n:0:40}' is not an agent's name"
    done
    [[ -n "${want// /}" ]] || fail "$E_USAGE" "--agents names who stops using the key"
  else
    _key_agents_resolve "$_TOOL_AGENTS_ARG"; want="$_KEY_AGENTS"
  fi
  # Everything that can refuse, refuses before the first change.
  for v in "${todo[@]}"; do
    [[ "${_KX_SCOPE[$v]}" != team || "${_KX_TEAMS[$v]}" != *" "* ]] \
      || fail "$E_CONFLICT" "$v is saved separately for several teams (${_KX_TEAMS[$v]// /, }), so there is no one key to share. Save it for the agents you want: 5dive secret write $v --agents=<agent>,..."
    [[ "${_KX_READERS[$v]:-}" != "?" ]] || fail "$E_GENERIC" "cannot read who can use $v now ($(_key_readers_file)). Nothing was changed"
    _key_value "$v" || fail "$E_GENERIC" "could not read the saved $v. Nothing was changed"
    if [[ "$want" == all && "${_KX_SCOPE[$v]}" != all ]]; then
      _tool_value_ok "$_KEY_VALUE" || fail "$E_VALIDATION" "$v is a key file, and only a one-line key can go to every agent. Name the agents instead"
      ! _tools_var_reserved "$v" || _tool_custom_var_ok "$v" \
        || fail "$E_VALIDATION" "$v is not a name every agent may load (it is a login's). Name the agents instead"
    fi
    _KEY_VALUE=""
  done
  for v in "${todo[@]}"; do
    scope="${_KX_SCOPE[$v]}"
    cur="${_KX_READERS[$v]:-}"; [[ "$scope" != all ]] || cur=$(_key_everyone)
    if [[ "$verb" == revoke ]]; then
      new=""; for n in $cur; do [[ " $want " == *" $n "* ]] || new+="${new:+ }$n"; done
      [[ "$new" != "$cur" || "$scope" != all ]] || new=all
    elif [[ "$want" == all ]]; then new=all
    elif (( _TOOL_ONLY )); then new="$want"
    elif [[ "$scope" == all ]]; then new=all
    else new="$cur"; for n in $want; do [[ " $new " == *" $n "* ]] || new+="${new:+ }$n"; done
    fi
    if [[ "$new" == all ]]; then
      if [[ "$scope" != all ]]; then
        _key_value "$v"; _tool_rewrite "$v" "export ${v}='${_KEY_VALUE}'"$'\n'; _KEY_VALUE=""
      fi
    elif [[ "$scope" == named ]]; then
      _key_set_readers "$v" "$new" || fail "$E_GENERIC" "could not record who can use $v"
      _key_apply "$v"
    elif [[ "$scope" != team || "$new" != "$cur" ]]; then
      _key_value "$v"; _key_put_named "$v" "$_KEY_VALUE" "$new"; _KEY_VALUE=""
      [[ "$scope" != all ]] || _tool_rewrite "$v" ""
    fi
    # It lives in one place: the copy it came from goes.
    if [[ "$scope" == team && ( "$new" == all || "$new" != "$cur" ) ]]; then
      _scoped_key_drop "${CONNECTORS_DIR}/teams/${_KX_TEAMS[$v]}.sh" "$v"
    fi
    [[ "$new" != all || "$scope" != named ]] || _key_forget "$v"
    if [[ "$new" != all ]]; then
      # On a revoke, an agent named again still counts: it may never have restarted.
      for n in $cur $([[ "$verb" != revoke ]] || printf '%s' "$want"); do
        [[ " $new " == *" $n "* || " $lost " == *" $n "* ]] || lost+="${lost:+ }$n"
      done
      [[ -z "$lost" ]] || held+="${held:+ }$(_key_holders "$v" $lost | tr '\n' ' ')"
    fi
  done
  held=$(tr ' ' '\n' <<<"$held" | sed '/^$/d' | sort -u | paste -sd' ' -)
  local msg names="${todo[*]}"; names="${names// /, }"
  [[ "$new" == all ]] && msg="every agent can use $names" || msg="who can use $names now: $(_key_words "$new")"
  [[ -z "$held" ]] || msg+=$'\n'"$(_key_words "$held") still holds it until restarted: $(for n in $held; do printf 'sudo 5dive agent restart %s; ' "$n"; done | sed 's/; $//')"
  ok "$msg" '{target: $t, env: ($e | split(" ")), agents: (if $a == "all" then null else ($a | split(" ") | map(select(. != ""))) end), still_held_by: ($h | split(" ") | map(select(. != "")))}' \
    --arg t "$id" --arg e "${todo[*]}" --arg a "$new" --arg h "$held"
}
_valid_tool_key() { [[ "$1" =~ ^[A-Z][A-Z0-9_]{0,63}$ ]]; }

# DIVE-11410: whose account a checked key opens (the hotel's name), kept beside
# the keys so `tool ls` can show it. A name only, never a key: {"<id>": "<name>"}.
_tool_accounts_file() { printf '%s/tool-accounts.json' "$CONNECTORS_DIR"; }
_tool_account_of() {
  local f; f=$(_tool_accounts_file)
  [[ -r "$f" ]] || return 0
  jq -r --arg id "$1" '.[$id] // empty | strings' "$f" 2>/dev/null || true
}
_tool_account_put() {  # <id> <name>; an empty name forgets it
  local f tmp cur='{}'; f=$(_tool_accounts_file)
  [[ -n "$2" || -f "$f" ]] || return 0
  if [[ -s "$f" ]]; then cur=$(jq -c 'objects' "$f" 2>/dev/null) || cur='{}'; fi
  [[ -n "$cur" ]] || cur='{}'
  tmp=$(umask 077; mktemp "$f.XXXXXX") || return 0
  if jq -c --arg id "$1" --arg n "$2" 'if $n == "" then del(.[$id]) else .[$id] = $n end' <<<"$cur" >"$tmp"; then
    chown root:claude "$tmp" 2>/dev/null || true
    chmod 640 "$tmp"; mv -f "$tmp" "$f"
  else rm -f "$tmp"; fi
  return 0
}

# DIVE-11410: ask the vendor whether a key works BEFORE it is saved, so a tile
# never says connected on a key that opens nothing. Account name on stdout, rc 0;
# or one plain sentence for the owner and rc 1. A tool with no check passes with
# no name. The key reaches curl on stdin, never argv, and is in no message.
_tool_check() {  # <id> <value>
  case "$1" in
    cloudbeds) _tool_check_cloudbeds "$2" ;;
    *) _tool_try_key "$1" "$2" ;;
  esac
}
# DIVE-12303: «this-is-not-a-key» was saved for Apify, Resend and Neon, and the owner
# learnt it only when an employee failed later. One read-only call per service, and
# what the service says of a key it does not know (each measured 2027-01-02 with a
# made-up key). ONLY that answer refuses. Anything else saves as before: a service
# that is down, a key with fewer rights (Resend answers a sending-only key 401 too,
# in other words), a changed API. Not here: HubSpot and Cloudflare, whose answer to
# a good key of another kind is the same as to a bad one.
declare -gA TOOL_TRY_URL=(
  [github]="https://api.github.com/rate_limit"
  [vercel]="https://api.vercel.com/v2/user"
  [stripe]="https://api.stripe.com/v1/balance"
  [elevenlabs]="https://api.elevenlabs.io/v1/user"
  [notion]="https://api.notion.com/v1/users/me"
  [asana]="https://app.asana.com/api/1.0/users/me"
  [calendly]="https://api.calendly.com/users/me"
  [slack]="https://slack.com/api/auth.test"
  [supabase]="https://api.supabase.com/v1/projects"
  [resend]="https://api.resend.com/domains"
  [apify]="https://api.apify.com/v2/users/me"
  [neon]="https://console.neon.tech/api/v2/projects"
  [doppler]="https://api.doppler.com/v3/me"
)
declare -gA TOOL_TRY_NO=(
  [github]='.message == "Bad credentials"'
  [vercel]='.error.invalidToken == true'
  [stripe]='.error.message | startswith("Invalid API Key")'
  [elevenlabs]='.detail.status == "invalid_api_key"'
  [notion]='.code == "unauthorized"'
  [asana]='.errors[0].message == "Not Authorized"'
  [calendly]='.title == "Unauthenticated"'
  [slack]='.error == "invalid_auth"'
  [supabase]='.message == "Invalid access token"'
  [resend]='.message == "API key is invalid"'
  [apify]='.error.type == "user-or-token-not-found"'
  [neon]='.message | startswith("supplied credentials do not pass")'
  [doppler]='.messages[0] == "Invalid Auth token"'
)
declare -gA TOOL_TRY_NAME=(
  [github]=GitHub [vercel]=Vercel [stripe]=Stripe [elevenlabs]=ElevenLabs [notion]=Notion [asana]=Asana
  [calendly]=Calendly [slack]=Slack [supabase]=Supabase [resend]=Resend [apify]=Apify [neon]=Neon [doppler]=Doppler
)
_tool_try_key() {  # <id> <value>
  local id="$1" url="${TOOL_TRY_URL[$1]:-}" head="authorization: Bearer" body
  [[ -n "$url" ]] || return 0
  [[ "$id" == elevenlabs ]] && head="xi-api-key:"
  # The key sits in a quoted line of curl's config, so one that could end the quote is not tried.
  [[ "$2" != *[\"\\]* ]] || return 0
  url="${FIVE_TOOL_TRY_BASE:+$FIVE_TOOL_TRY_BASE/$id}"; url="${url:-${TOOL_TRY_URL[$id]}}"   # harness seam
  body=$(printf 'header = "%s %s"\n' "$head" "$2" \
    | curl -sS --max-time 10 -A 5dive -H 'accept: application/json' -H 'notion-version: 2022-06-28' -K - "$url" 2>/dev/null) || return 0
  jq -e "${TOOL_TRY_NO[$id]}" >/dev/null 2>&1 <<<"$body" || return 0
  printf '%s' "${TOOL_TRY_NAME[$id]} did not accept this key. Copy it again, or make a new one."
  return 1
}
_tool_check_cloudbeds() {
  local base="${CLOUDBEDS_API_BASE:-https://api.cloudbeds.com/api/v1.3}" out code body names
  if ! out=$(printf 'header = "x-api-key: %s"\n' "$1" \
      | curl -sS --max-time 20 -K - -w '\n%{http_code}' "$base/getHotels" 2>/dev/null); then
    printf '%s' "Your server could not reach Cloudbeds. Try again in a few minutes."; return 1
  fi
  code="${out##*$'\n'}"; body="${out%$'\n'*}"
  case "$code" in
    200) ;;
    401) printf '%s' "Cloudbeds did not accept this key. Copy it again, or make a new one in Cloudbeds."; return 1 ;;
    403) printf '%s' "This key may not read your hotel. In Cloudbeds, tick read for hotel, reservations and rooms. Some Cloudbeds plans do not include API access."; return 1 ;;
    *)   printf '%s' "Cloudbeds had a problem and could not check the key. Try again in a few minutes."; return 1 ;;
  esac
  # Cloudbeds also refuses with HTTP 200 and success:false.
  if ! jq -e '.success == true' >/dev/null 2>&1 <<<"$body"; then
    printf '%s' "Cloudbeds did not accept this key. Copy it again, or make a new one in Cloudbeds."; return 1
  fi
  names=$(jq -r '[(.data // [])[] | .propertyName // empty | strings | gsub("[[:cntrl:]]"; " ")] | map(select(. != "")) | join(", ") | .[0:120]' <<<"$body" 2>/dev/null) || names=""
  if [[ -z "$names" ]]; then
    printf '%s' "Cloudbeds took the key, but it opens no hotel. Make the key while signed in to your hotel."; return 1
  fi
  printf '%s' "$names"
}

# DIVE-11410: install the plugin a tool needs, detached like the skills below: it
# also registers with every agent, which can outlast the page that saved the key.
_tool_plugin_detach() {  # <id>
  [[ -n "${TOOL_PLUGIN[$1]:-}" ]] || return 0
  local self log="${STATE_DIR}/tool-plugins.log"
  self="${FIVE_TOOL_SKILLS_SELF:-${__FIVE_BUNDLE:-$(realpath "${BASH_SOURCE[0]}")}}"
  if [[ -n "${FIVE_TOOL_SKILLS_INLINE:-}" ]]; then   # harness seam
    "$self" tool _install_plugin "$1" >>"$log" 2>&1 || true
    return 0
  fi
  if command -v systemd-run >/dev/null 2>&1; then
    systemd-run --quiet --collect --unit="5dive-tool-plugin-$(date +%s)-$$" \
      -p RuntimeMaxSec=900 /bin/bash -c '"$0" tool _install_plugin "$2" >>"$1" 2>&1' \
      "$self" "$log" "$1" >/dev/null 2>&1 && return 0
  fi
  setsid "$self" tool _install_plugin "$1" >>"$log" 2>&1 </dev/null &
  return 0
}
# `plugin add` on a box that has it only re-registers it with the agents. A box
# whose plugin list predates the plugin refreshes the list, then tries again.
_tool_install_plugin() {  # <id>
  require_root tool _install_plugin
  local ref="${TOOL_PLUGIN[${1:-}]:-}" self try
  [[ -n "$ref" ]] || fail "$E_USAGE" "no plugin goes with the tool '${1:-}'"
  self="${FIVE_TOOL_SKILLS_SELF:-${__FIVE_BUNDLE:-$(realpath "${BASH_SOURCE[0]}")}}"
  for try in 1 2 3; do
    if "$self" plugin add "$ref" --yes --official-only; then
      echo "$(date -Iseconds) $1: $ref installed"; return 0
    fi
    (( try < 3 )) || break
    "$self" plugin marketplace upgrade "${ref#*@}" || true
    sleep "${FIVE_TOOL_PLUGIN_RETRY_S:-20}"
  done
  echo "$(date -Iseconds) $1: $ref NOT installed after 3 tries"
  return 1
}

_tool_ls() {
  local id v connected out="[]" spec ids=() envs=() i
  for id in "${TOOL_IDS[@]}"; do ids+=("$id"); envs+=("${TOOL_ENV[$id]}"); done
  for spec in "${_TOOL_LS_EXTRA[@]}"; do
    id="${spec%%:*}"
    [[ "$spec" == *:* ]] || fail "$E_USAGE" "--tool takes <id>:VAR[,VAR...], got '${spec:0:60}'"
    _tool_known "$id" && continue
    v="${spec#*:}"
    _tool_resolve "$id" "${v//,/ }" 1
    ids+=("$id"); envs+=("$_TOOL_VARS")
  done
  # DIVE-12039: connected = this caller's commands get it (root: some agent's do),
  # whichever store it is in. "restricted" = saved, but not for this agent.
  _key_index
  local readers r m found
  # DIVE-10050: a seat that cannot read the key file does not know whether a
  # key is saved. Saying "not connected" there sent agents to ask the owner for
  # a key the box already had; say "unreadable" (connected: null) instead.
  local blocker acct; blocker=$(_tool_keys_blocker)
  for i in "${!ids[@]}"; do
    connected=true; found=1; readers=all
    for v in ${envs[$i]}; do
      [[ -n "${_KX_MINE[$v]:-}" ]] || connected=false
      [[ -n "${_KX_SCOPE[$v]:-}" ]] || { found=0; continue; }
      [[ "${_KX_SCOPE[$v]}" != all ]] || continue
      # Two fields limited differently: an agent needs both to use the tool.
      if [[ "$readers" == all ]]; then readers="${_KX_READERS[$v]:-}"
      else r=""; for m in $readers; do [[ " ${_KX_READERS[$v]:-} " == *" $m "* ]] && r+="${r:+ }$m"; done; readers="$r"; fi
    done
    [[ -z "$blocker" ]] || connected=null
    acct=""; [[ "$connected" == true ]] && acct=$(_tool_account_of "${ids[$i]}")
    out=$(jq -c --arg id "${ids[$i]}" --arg env "${envs[$i]}" --argjson c "$connected" --arg a "$acct" --argjson f "$found" --arg r "$readers" \
      '. + [{id: $id, kind: "key", env: ($env | split(" ")), connected: $c}
        + (if $f == 1 and $c != null then {agents: (if $r == "all" then null else ($r | split(" ") | map(select(. != ""))) end)} else {} end)
        + (if $f == 1 and $c == false then {restricted: true} else {} end) + (if $c == null then {unreadable: true} else {} end) + (if $a == "" then {} else {account: $a} end)]' <<<"$out")
  done
  [[ -z "$blocker" ]] || warn "this agent cannot read the saved tool keys ($blocker is closed to $(id -un 2>/dev/null || echo it)), so it cannot tell which tools are connected. That is a server permission problem, not a missing key: 'sudo 5dive tool ls' shows the real state, and 'sudo 5dive _secrets_posture' reopens it (DIVE-10050)"
  # Tailscale (DIVE-7996): the box itself on the owner's private network, not a
  # key in the file. Always listed, so the Mini App knows this CLI can join it.
  out=$(jq -c --argjson c "$(_tool_tailscale_running && echo true || echo false)" \
    '. + [{id: "tailscale", kind: "network", env: [], connected: $c}]' <<<"$out")
  # The sign-ins after every key tool (DIVE-5934, DIVE-10474). Read from files,
  # never by running gwscli or gcloud: ls must answer on a box with neither.
  # connected = the share holds a token; client = the owner's own sign-in file is
  # registered (connect is then one step); legacy = the old gcloud Drive route is
  # still signed in while the new one is not (the app asks to connect again).
  # DIVE-10695: QuickBooks and Xero, sign-ins through 5dive's apps (files only).
  # (A harness that sources cmd_tool.sh alone has no ledger module.)
  declare -F _tool_ledger_ls_rows >/dev/null && out=$(_tool_ledger_ls_rows "$out")
  local account="" client=false legacy=false
  connected=false
  [[ -s "$TOOL_GWS_SHARE_DIR/token.json" ]] && connected=true
  if [[ "$connected" == true && -r "$TOOL_GWS_SHARE_DIR/account" ]]; then
    IFS= read -r account <"$TOOL_GWS_SHARE_DIR/account" || true
  fi
  [[ -s "$TOOL_GWS_LOGIN_XDG/gwscli/client_credentials.json" || -s "$TOOL_GWS_SHARE_DIR/client_credentials.json" ]] && client=true
  [[ "$connected" == false && -n "$(_tool_google_account)" && -s "$TOOL_GCLOUD_CONFIG/credentials.db" ]] && legacy=true
  out=$(jq -c --arg id "$TOOL_GOOGLE_ID" --arg a "$account" --argjson c "$connected" \
    --argjson cl "$client" --argjson lg "$legacy" \
    '. + [{id: $id, kind: "signin", env: [], connected: $c, account: $a, client: $cl, legacy: $lg}]' <<<"$out")
  # Every saved key by its own name, the ones no tool above claims included.
  local keys="[]"
  if (( ${#_KX_SCOPE[@]} )); then
    keys=$(for v in "${!_KX_SCOPE[@]}"; do printf '%s\t%s\t%s\t%s\n' "$v" "${_KX_SCOPE[$v]}" "${_KX_READERS[$v]:-}" "${_KX_TEAMS[$v]:-}"; done | sort \
      | jq -Rsc 'split("\n") | map(select(. != "") | split("\t") | {key: .[0], scope: .[1],
          agents: (if .[1] == "all" then null else (.[2] | split(" ") | map(select(. != ""))) end)}
          + (if .[1] == "team" then {teams: (.[3] | split(" "))} else {} end))')
  fi
  if (( JSON_MODE )); then
    jq -cn --argjson t "$out" --argjson k "$keys" --arg b "$blocker" '{ok:true, data:({tools:$t, keys:$k} + (if $b == "" then {} else {keys_unreadable: $b} end))}'
  else
    jq -r '.[] | "\(.id)\t\(if .connected == null then "unreadable" elif .connected then "connected" elif .restricted then "not for you" else "-" end)\t\(if .kind == "signin" then (.account // "") else (.env | join(" ")) end)"' <<<"$out"
    jq -r 'if length == 0 then empty else "\nWho can use each saved key:", (.[] | "\(.key)\t\(if .agents == null then "everyone" elif .agents == [] then "no agent" else (.agents | join(", ")) end)\(if .teams then " (team \(.teams | join(", ")))" else "" end)") end' <<<"$keys"
  fi
}

# Rewrite the file without `drop` vars, then append `add` lines. Atomic (temp in
# the same dir + rename) and serialized, as `secret write` does.
_tool_rewrite() {
  local drop="$1" add="$2" tmp v pat=""
  [[ -n "$add" || -f "$TOOLS_ENV_FILE" ]] || return 0
  for v in $drop; do pat+="${pat:+|}$v"; done
  [[ -d "$CONNECTORS_DIR" ]] || install -d -m 750 -g claude "$CONNECTORS_DIR" 2>/dev/null || mkdir -p "$CONNECTORS_DIR"
  exec 9>"$TOOLS_WRITE_LOCK" || fail "$E_GENERIC" "cannot open the tool-key lock"
  flock 9 || fail "$E_GENERIC" "cannot take the tool-key lock"
  tmp=$(umask 077; mktemp "${TOOLS_ENV_FILE}.XXXXXX") || fail "$E_GENERIC" "could not stage the tool keys"
  {
    if [[ -f "$TOOLS_ENV_FILE" ]]; then
      grep -vE "^export (${pat})=" "$TOOLS_ENV_FILE" || true
    else
      printf '# 5dive tool keys (DIVE-5366). Written by `5dive tool`; loaded by every agent through BASH_ENV.\n'
    fi
    [[ -n "$add" ]] && printf '%s' "$add"
  } > "$tmp"
  chown root:claude "$tmp" 2>/dev/null || true
  chmod 640 "$tmp"
  mv -f "$tmp" "$TOOLS_ENV_FILE" || { rm -f "$tmp"; fail "$E_GENERIC" "could not save the tool keys"; }
  exec 9>&-
  # DIVE-10050: a key saved into a dir the agents cannot enter reaches none of
  # them. The write is the moment the owner expects it to work, so heal here.
  connectors_reach_reconcile >/dev/null 2>&1 || true
}

# One var into the shared file, for `secret write --connector=tools` (DIVE-5370):
# a key the owner pastes through a secret gate's one-time link lands where every
# agent reads it, under the same quote rule. The caller is root and holds the value.
# DIVE-12039: [agents] = "all" or names; none given keeps a limited key limited.
# Sets _KEY_AGENTS to who can use it now.
_tool_put_var() {
  local key="$1" value="$2" agents="${3:-}"
  agents=$(_key_scope_for "$key" "$agents") || fail "$E_GENERIC" "$agents. Nothing was saved"
  if [[ "$agents" == all ]]; then
    _tool_value_ok "$value" \
      || fail "$E_VALIDATION" "$key must be one line of printable characters, no spaces or quotes. Nothing was saved"
    _tool_rewrite "$key" "export ${key}='${value}'"$'\n'
    ! _key_named "$key" || _key_forget "$key"
  else
    _key_put_named "$key" "$value" "$agents"
    _tool_rewrite "$key" ""
  fi
  _KEY_AGENTS="$agents"
  # DIVE-11410: this path checks nothing with the vendor, so a name an earlier
  # key was checked under may no longer be this one's.
  local id
  for id in "${!TOOL_PLUGIN[@]}"; do
    [[ " ${TOOL_ENV[$id]} " == *" $key "* ]] && { _tool_account_put "$id" ""; _tool_plugin_detach "$id"; }
  done
  return 0
}

_tool_set() {
  local id="${1:-}"
  require_root tool set
  if [[ "$id" == "$TOOL_TAILSCALE_ID" ]]; then
    (( ! _TOOL_ENV_GIVEN )) || fail "$E_USAGE" "tailscale joins the server to your network; it takes no --env"
    _tool_tailscale_up
    return 0
  fi
  _tool_resolve "$id" "$_TOOL_ENV_ARG" "$_TOOL_ENV_GIVEN"
  local env="$_TOOL_VARS" agents=""
  if (( _TOOL_AGENTS_GIVEN )); then _key_agents_resolve "$_TOOL_AGENTS_ARG"; agents="$_KEY_AGENTS"; fi
  [[ -t 0 ]] && fail "$E_USAGE" "the key goes on stdin, one line per field: $env"
  local vars=($env) vals=() line i add=""
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    vals+=("$line")
  done
  # One field per var, no more: an extra line is a paste gone wrong, not a key.
  (( ${#vals[@]} == ${#vars[@]} )) \
    || fail "$E_VALIDATION" "$id takes ${#vars[@]} value(s) ($env), got ${#vals[@]}. Nothing was saved"
  for i in "${!vars[@]}"; do
    _tool_value_ok "${vals[$i]}" \
      || fail "$E_VALIDATION" "${vars[$i]} must be one line of printable characters, no spaces or quotes. Nothing was saved"
    [[ -z "${TOOL_KEY_RE[$id]:-}" || "${vals[$i]}" =~ ${TOOL_KEY_RE[$id]} ]] \
      || fail "$E_VALIDATION" "${TOOL_KEY_HINT[$id]} Nothing was saved"
    [[ -z "${TOOL_VAR_RE[${vars[$i]}]:-}" || "${vals[$i]}" =~ ${TOOL_VAR_RE[${vars[$i]}]} ]] \
      || fail "$E_VALIDATION" "${TOOL_KEY_HINT[$id]:-${vars[$i]} is not in its expected shape.} Nothing was saved"
  done
  local -a scopes=(); local who=all
  for i in "${!vars[@]}"; do
    scopes[i]=$(_key_scope_for "${vars[$i]}" "$agents") || fail "$E_GENERIC" "${scopes[i]}. Nothing was saved"
    [[ "${scopes[i]}" == all ]] && add+="export ${vars[$i]}='${vals[$i]}'"$'\n' || who="${scopes[i]}"
  done
  # DIVE-11410: E_AUTH_REQUIRED is this check's alone here, so the one-time page
  # can show the owner its sentence instead of the paste rule.
  local account=""
  account=$(_tool_check "$id" "${vals[0]}") || fail "$E_AUTH_REQUIRED" "$account Nothing was saved"
  # The limited copies first, then the shared file in one write, then the limited
  # copies of a key that is for everyone again.
  for i in "${!vars[@]}"; do [[ "${scopes[i]}" == all ]] || _key_put_named "${vars[$i]}" "${vals[$i]}" "${scopes[i]}"; done
  _tool_rewrite "$env" "$add"
  for i in "${!vars[@]}"; do [[ "${scopes[i]}" != all ]] || ! _key_named "${vars[$i]}" || _key_forget "${vars[$i]}"; done
  _tool_account_put "$id" "$account"
  _tool_skills_detach $env
  _tool_plugin_detach "$id"
  ok "$id key saved${account:+ ($account)}; $([[ "$who" == all ]] && echo agents || _key_words "$who") see $env from their next command" \
     '{tool: $t, env: ($e | split(" ")), connected: true, agents: (if $w == "all" then null else ($w | split(" ") | map(select(. != ""))) end)} + (if $a == "" then {} else {account: $a} end)' \
     --arg t "$id" --arg e "$env" --arg a "$account" --arg w "$who"
}

# DIVE-9740: a tool some skill drives (TOOL_AGENT_SKILLS in lib/agent_setup.sh,
# today vapi/retell/twilio/telnyx -> phone-assistant) is useless to an employee without that
# skill. The provisioner and the nightly refresh read the same list, so a new
# hire and the next night are covered; this installs it on today's employees
# now. Detached in a transient unit, like `agent install --detach`: the Mini
# App's exec returns at once and a shelld restart cannot kill it halfway. Never
# fails the save: the nightly refresh is the backstop.
_tool_skills_detach() {
  declare -F tool_agent_skill_specs >/dev/null || return 0  # a harness without lib/agent_setup.sh
  [[ -n "$(tool_agent_skill_specs "$@")" ]] || return 0
  local self log="${STATE_DIR}/tool-skills.log"
  self="${FIVE_TOOL_SKILLS_SELF:-${__FIVE_BUNDLE:-$(realpath "${BASH_SOURCE[0]}")}}"
  if [[ -n "${FIVE_TOOL_SKILLS_INLINE:-}" ]]; then   # harness seam
    "$self" tool _install_skills "$@" >>"$log" 2>&1 || true
    return 0
  fi
  if command -v systemd-run >/dev/null 2>&1; then
    systemd-run --quiet --collect --unit="5dive-tool-skills-$(date +%s)-$$" \
      -p RuntimeMaxSec=900 /bin/bash -c '"$0" tool _install_skills "$@" >>"$1" 2>&1' \
      "$self" "$log" "$@" >/dev/null 2>&1 && return 0
  fi
  setsid "$self" tool _install_skills "$@" >>"$log" 2>&1 </dev/null &
  return 0
}

# _tool_install_skills <VAR>... — every registered employee not created with
# --no-skills gets each skill those VARs drive, through the same `agent skill
# add --force` the nightly refresh runs. A seat that cannot take it now (never
# booted, offline) is the nightly's to retry.
_tool_install_skills() {
  require_root tool _install_skills
  local self spec ag ok_n=0 fail_n=0
  self="${FIVE_TOOL_SKILLS_SELF:-${__FIVE_BUNDLE:-$(realpath "${BASH_SOURCE[0]}")}}"
  local specs=() agents=()
  mapfile -t specs < <(tool_agent_skill_specs "$@")
  (( ${#specs[@]} )) || return 0
  [[ -r "$REGISTRY" ]] && mapfile -t agents < <(jq -r '.agents // {} | to_entries[] | select(.value.noSkills != true) | .key' "$REGISTRY" 2>/dev/null)
  for ag in "${agents[@]}"; do
    [[ -n "$ag" ]] || continue
    for spec in "${specs[@]}"; do
      if "$self" agent skill "$ag" add --source="${spec%%:*}" --skill="${spec#*:}" --force >/dev/null 2>&1; then
        echo "$(date -Iseconds) $ag: ${spec#*:} installed"; ok_n=$((ok_n+1))
      else
        echo "$(date -Iseconds) $ag: ${spec#*:} not installed now (nightly refresh retries)"; fail_n=$((fail_n+1))
      fi
    done
  done
  echo "$(date -Iseconds) tool skills: $ok_n installed, $fail_n left for the nightly refresh"
}

_tool_rm() {
  local id="${1:-}"
  require_root tool rm
  if [[ "$id" == "$TOOL_GOOGLE_ID" ]] && (( ! _TOOL_ENV_GIVEN )); then
    _tool_google_rm
    return 0
  fi
  if [[ "$id" == "$TOOL_TAILSCALE_ID" ]] && (( ! _TOOL_ENV_GIVEN )); then
    _tool_tailscale_down
    return 0
  fi
  if declare -F _tool_ledger_is >/dev/null && _tool_ledger_is "$id" && (( ! _TOOL_ENV_GIVEN )); then
    _tool_ledger_rm "$id"
    return 0
  fi
  _tool_resolve "$id" "$_TOOL_ENV_ARG" "$_TOOL_ENV_GIVEN"
  # DIVE-12039: the owner's own copy goes first (for everyone, or for named
  # agents). A copy an agent asked for on behalf of its team is another key: it
  # goes only when it is all that is left, so one tap never removes two keys.
  local v t own=0 left=""
  _key_index
  for v in $_TOOL_VARS; do [[ "${_KX_SCOPE[$v]:-team}" == team ]] || own=1; done
  _tool_rewrite "$_TOOL_VARS" ""
  for v in $_TOOL_VARS; do
    ! _key_named "$v" || _key_forget "$v"
    for t in ${_KX_TEAMS[$v]:-}; do
      if (( own )); then [[ " $left " == *" $t "* ]] || left+="${left:+ }$t"
      else _scoped_key_drop "${CONNECTORS_DIR}/teams/$t.sh" "$v"; fi
    done
  done
  _tool_account_put "$id" ""
  ok "$id key removed${left:+; team ${left// /, } still has its own (run it again to remove that too)}" \
    '{tool: $t, connected: ($l != "")} + (if $l == "" then {} else {teams_left: ($l | split(" "))} end)' --arg t "$id" --arg l "$left"
}

# ── Google: a sign-in through Google's own Workspace CLI (DIVE-5934, DIVE-10474) ─
# Google's tools have no one key to paste: they sign in with OAuth. From
# 2027-02-01 Google lets an AI agent reach Drive, Gmail and Calendar only through
# its own Workspace CLI (gwscli) or MCP, with an OAuth client marked as one for an
# AI agent. So each owner makes their OWN free client in Google's console
# ("personal mode", no Google review: TOOL_GWS_SETUP_URL), uploads the file it
# downloads in the Mini App, and then signs in once for every agent:
#
#   client -> the client file on STDIN; gwscli registers it (and signs out)
#   start  -> {session, state: installing|pending_url}
#   poll   -> {session, state, url, account, error}
#             installing -> pending_url -> awaiting_code -> submitted -> ok
#             (error and expired are terminal too)
#   submit -> the WHOLE address the owner's browser ended on after allowing
#             access (http://127.0.0.1:<port>/?state=...&code=...), on STDIN
#   cancel -> tear the login down
#   `tool rm google` signs out everywhere; the client stays registered, so
#   connecting again is one step.
#
# Why the address: `gwscli auth login` waits for Google to send the browser to
# its listener on the box's own 127.0.0.1:<port>. The owner's browser is not on
# the box, so that page fails to load, and the address it shows carries the
# code. submit checks the address and hands only its query to that listener,
# from the box itself; it never reaches any host the owner typed.
#
# Where the sign-in lives:
#   LOGIN  $TOOL_GWS_LOGIN_XDG/gwscli  claude, 0700: gwscli's own files
#          (client_credentials.json, token.json). Every gwscli run here is as
#          claude with XDG_CONFIG_HOME pointed at it, never at ~claude/.config.
#   SHARE  $TOOL_GWS_SHARE_DIR  claude:claude 2750: token.json and
#          client_credentials.json (640), account (644), and generation, a fresh
#          random id written LAST on every publish and every sign-out.
# Every 5dive agent user is in group claude, so every agent reads the share: the
# same trust model as the shared gcloud config the old Drive route used (a
# sandboxed seat, not in the group, reads neither). The /usr/local/bin/gwscli
# shim (bin/gwscli) copies the share into the calling agent's own gwscli dir
# whenever generation changes, drops its copy on a sign-out, then runs the real
# binary, so each agent refreshes its own access token from the one shared
# refresh token.
#
# The Mini App drives it over the exec tunnel, which must answer in seconds, so
# the login is the same non-TTY machine `agent auth start|poll|submit|cancel`
# uses (cmd_auth.sh): a session dir under $AUTH_SESSIONS_DIR with meta.json (type
# "google"), the login in a tmux server on the session's private socket under
# script(1), the same teardown and the same reaper (an abandoned session expires
# after AUTH_SESSION_MAX_AGE_SECS, its dir goes after AUTH_SESSION_TTL_SECS).
#
# gwscli is not preinstalled: /usr/local/bin/5dive-ensure-cli gwscli
# (bin/5dive-ensure-cli, a host-scripts.manifest entry) downloads Google's binary
# to $TOOL_GWS_BIN. `client` runs it inline (it is ~12 MB); `start` runs it
# DETACHED and returns `installing` if the binary has gone missing since.
TOOL_GOOGLE_ID="google"
TOOL_ENSURE_CLI="${FIVEDIVE_ENSURE_CLI:-/usr/local/bin/5dive-ensure-cli}"
TOOL_GWS_BIN="${FIVEDIVE_GWSCLI_BIN:-/usr/local/lib/5dive/gwscli}"
TOOL_GWS_LOGIN_XDG="${FIVEDIVE_GWS_LOGIN_XDG:-/home/claude/.config/5dive-gws-login}"
TOOL_GWS_SHARE_DIR="${FIVEDIVE_GWS_SHARE_DIR:-/home/claude/.config/5dive-google}"
TOOL_GWS_INSTALL_LOCK="${FIVEDIVE_GWS_INSTALL_LOCK:-/run/5dive-gwscli-install.lock}"
# The box's own seat (the `claude` unit) gets Google's skill too; the registry
# does not list it.
TOOL_GWS_CLAUDE_HOME="${FIVEDIVE_GWS_CLAUDE_HOME:-/home/claude}"
# Where the owner makes their own sign-in file: a Desktop app client with the
# AI-agent box ticked, in Google's free personal mode.
TOOL_GWS_SETUP_URL="https://console.cloud.google.com/auth/overview/personal?apis=ws,wsmcp,tasksmcp&clientType=desktop&isAgent=true"
TOOL_GWS_CLIENT_MAX=16384
TOOL_GWS_CLIENT_ID_RE='^[0-9]+-[a-z0-9]+\.apps\.googleusercontent\.com$'
# What the one sign-in asks for, on one consent screen (Google's granular
# consent lets the owner untick any): Drive (the files it makes, read the rest),
# Gmail read and drafts (compose, never send), Calendar read, the profile name.
TOOL_GWS_LOGIN_TARGETS=(drive "gmail search_threads" "gmail get_thread" "gmail create_draft"
  "calendar list_calendars" "calendar list_events" "people get_user_profile")
TOOL_GWS_LOGGED_IN="Logged in as the following user:"

# The OLD Drive route, kept only so `tool rm google` can sign it out and `tool
# ls` can say it is still there (legacy): one `gcloud auth login` as claude
# against /home/claude/.config/gcloud, which /etc/profile.d/5dive-shared-
# configs.sh hands every agent as CLOUDSDK_CONFIG. Nothing starts it any more.
TOOL_GCLOUD_CONFIG="${FIVEDIVE_GCLOUD_CONFIG:-/home/claude/.config/gcloud}"

# The gcloud binary, or non-zero when it is not installed. apt puts it in
# /usr/bin; the others are the SDK's own tree, the snap and a tarball install.
_tool_gcloud_bin() {
  local b
  if [[ -n "${FIVEDIVE_GCLOUD_BIN:-}" ]]; then
    [[ -x "$FIVEDIVE_GCLOUD_BIN" ]] || return 1
    printf '%s\n' "$FIVEDIVE_GCLOUD_BIN"
    return 0
  fi
  for b in /usr/bin/gcloud /usr/lib/google-cloud-sdk/bin/gcloud /snap/bin/gcloud /usr/local/bin/gcloud; do
    [[ -x "$b" ]] && { printf '%s\n' "$b"; return 0; }
  done
  return 1
}

# The active gcloud configuration's file: its name is in active_config (missing
# means "default"), its properties in configurations/config_<name>.
_tool_google_config_file() {
  local cfg="$TOOL_GCLOUD_CONFIG" active=""
  [[ -r "$cfg/active_config" ]] && { IFS= read -r active <"$cfg/active_config" || true; }
  active="${active//[[:space:]]/}"
  [[ "$active" =~ ^[A-Za-z0-9._-]{1,64}$ ]] || active="default"
  printf '%s\n' "$cfg/configurations/config_${active}"
  return 0
}

# The account the old gcloud route signed in (`account = ` under [core]), empty
# when none. Reads the file gcloud writes, never runs gcloud.
_tool_google_account() {
  local f
  f=$(_tool_google_config_file)
  [[ -r "$f" ]] || return 0
  awk '/^[[:space:]]*\[/ { sec = $0; gsub(/[[:space:]]/, "", sec); next }
       sec == "[core]" && /^[[:space:]]*account[[:space:]]*=/ {
         sub(/^[^=]*=[[:space:]]*/, ""); sub(/[[:space:]]+$/, ""); print; exit
       }' "$f" 2>/dev/null || true
  return 0
}

_tool_gws_installed() { [[ -x "$TOOL_GWS_BIN" ]]; }
_tool_gws_client_registered() { [[ -s "$TOOL_GWS_LOGIN_XDG/gwscli/client_credentials.json" ]]; }

# _tool_gws_run <timeout-secs> <gwscli args...>: the real gwscli, as claude,
# against the LOGIN dir. stdin is the caller's.
_tool_gws_run() {
  local t="$1"; shift
  sudo -u claude -H env XDG_CONFIG_HOME="$TOOL_GWS_LOGIN_XDG" timeout "$t" "$TOOL_GWS_BIN" "$@"
}

# The LOGIN dir, claude-owned 0700 (gwscli makes and locks its own gwscli/ in it).
_tool_gws_login_dir() {
  [[ -d "$TOOL_GWS_LOGIN_XDG" ]] || sudo -u claude mkdir -p "$TOOL_GWS_LOGIN_XDG" 2>/dev/null \
    || mkdir -p "$TOOL_GWS_LOGIN_XDG" || return 1
  chown claude:claude "$TOOL_GWS_LOGIN_XDG" 2>/dev/null || true
  chmod 700 "$TOOL_GWS_LOGIN_XDG"
}

# The SHARE dir, claude:claude 2750 (see the section comment for who reads it).
_tool_gws_share_dir() {
  [[ -d "$TOOL_GWS_SHARE_DIR" ]] || sudo -u claude mkdir -p "$TOOL_GWS_SHARE_DIR" 2>/dev/null \
    || mkdir -p "$TOOL_GWS_SHARE_DIR" || return 1
  chown claude:claude "$TOOL_GWS_SHARE_DIR" 2>/dev/null || true
  chmod 2750 "$TOOL_GWS_SHARE_DIR"
}

# _tool_gws_share_put <file|-> <name> <mode>: one file into the share, atomically
# (a temp file in the same dir, then a rename), claude:claude.
_tool_gws_share_put() {
  local src="$1" name="$2" mode="$3" tmp
  tmp=$(umask 077; mktemp "$TOOL_GWS_SHARE_DIR/.${name}.XXXXXX") || return 1
  if [[ "$src" == - ]]; then cat >"$tmp"; else cat -- "$src" >"$tmp"; fi || { rm -f "$tmp"; return 1; }
  chown claude:claude "$tmp" 2>/dev/null || true
  chmod "$mode" "$tmp" && mv -f "$tmp" "$TOOL_GWS_SHARE_DIR/$name" && return 0
  rm -f "$tmp"
  return 1
}

# A fresh generation, LAST: it is what tells every agent's shim to re-copy.
_tool_gws_new_generation() {
  local g
  g=$(od -An -N16 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n') || g=""
  [[ -n "$g" ]] || g="$(date +%s%N)-$$-${RANDOM}"
  printf '%s\n' "$g" | _tool_gws_share_put - generation 644
}

# Publish the LOGIN dir's sign-in to every agent: client, token, account, then
# the new generation. Non-zero when there is no token to publish or a write fails.
_tool_gws_publish() {
  local account="$1" login="$TOOL_GWS_LOGIN_XDG/gwscli"
  [[ -s "$login/token.json" ]] || return 1
  _tool_gws_share_dir || return 1
  if [[ -s "$login/client_credentials.json" ]]; then
    _tool_gws_share_put "$login/client_credentials.json" client_credentials.json 640 || return 1
  fi
  _tool_gws_share_put "$login/token.json" token.json 640 || return 1
  printf '%s\n' "$account" | _tool_gws_share_put - account 644 || return 1
  _tool_gws_new_generation
}

# Sign every agent out: the share loses its token and account, and a new
# generation makes each shim drop its own copy on the agent's next call.
_tool_gws_unpublish() {
  _tool_gws_share_dir || return 1
  rm -f "$TOOL_GWS_SHARE_DIR/token.json" "$TOOL_GWS_SHARE_DIR/account" || return 1
  _tool_gws_new_generation
}

# gwscli, installed now (for `client`, which the owner waits on anyway). Fails
# with the installer's last line.
_tool_gws_ensure() {
  _tool_gws_installed && return 0
  [[ -x "$TOOL_ENSURE_CLI" ]] \
    || fail "$E_NOT_INSTALLED" "Google sign-in needs Google's Workspace CLI, and this server has no installer for it ($TOOL_ENSURE_CLI is missing). Update the server, then try again"
  local out="" rc=0
  out=$(flock -w 300 "$TOOL_GWS_INSTALL_LOCK" timeout 240 "$TOOL_ENSURE_CLI" gwscli </dev/null 2>&1) || rc=$?
  _tool_gws_installed && return 0
  out=$(grep -v '^[[:space:]]*$' <<<"$out" | tail -n 1 | cut -c1-300) || out=""
  fail "$E_GENERIC" "could not install Google's Workspace CLI (exit $rc)${out:+: $out}. Try again in a minute"
}

_tool_google() {
  local verb="${1:-}"; shift || true
  case "$verb" in
    client) _tool_google_client "$@" ;;
    start)  _tool_google_start "$@" ;;
    poll)   _tool_google_poll "$@" ;;
    submit) _tool_google_submit "$@" ;;
    cancel) _tool_google_cancel "$@" ;;
    *) fail "$E_USAGE" "usage: 5dive tool google client (file on stdin)|start|poll <session>|submit <session> (address on stdin)|cancel <session>" ;;
  esac
  return 0
}

# `tool google client`: the owner's own OAuth client file (what Google's console
# downloads for a Desktop app client) on STDIN, registered with gwscli. The
# secret in it never leaves the 0600 temp file gwscli reads: never argv, a log,
# an error or meta.
_tool_google_client() {
  require_root tool google client
  local how="the sign-in file goes on stdin, never in the command line (the command line is logged): 5dive tool google client < client_secret.json"
  (( $# == 0 )) || fail "$E_USAGE" "$how"
  [[ -t 0 ]] && fail "$E_USAGE" "$how"
  local raw="" verdict kind cid="" project="" secret="" tmp out="" rc=0
  # One byte over the cap tells a too-big file from one exactly at it. bash drops
  # NUL bytes (and says so): a file with one is not JSON either way.
  { raw=$(head -c $(( TOOL_GWS_CLIENT_MAX + 1 ))); } 2>/dev/null || raw=""
  (( $(printf '%s' "$raw" | wc -c) <= TOOL_GWS_CLIENT_MAX )) \
    || fail "$E_VALIDATION" "that file is too big to be a Google sign-in file (over $(( TOOL_GWS_CLIENT_MAX / 1024 )) KB). Nothing was saved"
  [[ -n "${raw//[[:space:]]/}" ]] || fail "$E_VALIDATION" "no file arrived: send the .json file Google gave you on stdin. Nothing was saved"
  # jq checks the shape and prints the verdict, the id and the project; never the secret.
  verdict=$(printf '%s' "$raw" | jq -r --arg re "$TOOL_GWS_CLIENT_ID_RE" '
    if type != "object" then "bad"
    elif (.installed | type) == "object" then
      .installed as $i
      | if ($i.client_id | type) != "string" or ($i.client_id | test($re) | not)
           or ($i.client_id | test("[\\s]")) then "badid"
        elif ($i.client_secret | type) != "string" or $i.client_secret == "" then "nosecret"
        else "ok\t\($i.client_id)\t\(($i.project_id // "") | tostring | gsub("[^A-Za-z0-9._:-]"; "") | .[0:100])"
        end
    elif has("web") then "web"
    else "bad" end' 2>/dev/null) || verdict="bad"
  IFS=$'\t' read -r kind cid project <<<"$verdict" || true
  case "$kind" in
    ok) [[ "$cid" =~ $TOOL_GWS_CLIENT_ID_RE ]] || kind="badid" ;;
  esac
  case "$kind" in
    ok) ;;
    web) fail "$E_VALIDATION" "that file is for a Web application; create a Desktop app client with the AI-agent box ticked: $TOOL_GWS_SETUP_URL. Nothing was saved" ;;
    badid) fail "$E_VALIDATION" "that file's client ID does not look like Google's (it ends in .apps.googleusercontent.com). Download the file again from Google's console. Nothing was saved" ;;
    nosecret) fail "$E_VALIDATION" "that file has no client secret in it. Download the file again from Google's console. Nothing was saved" ;;
    *) fail "$E_VALIDATION" "that is not a Google sign-in file (the .json file Google's console gives you for a Desktop app client: $TOOL_GWS_SETUP_URL). Nothing was saved" ;;
  esac
  # Held only to scrub it out of anything gwscli prints back.
  secret=$(printf '%s' "$raw" | jq -r '.installed.client_secret' 2>/dev/null) || secret=""

  _tool_gws_ensure
  _tool_gws_login_dir || fail "$E_GENERIC" "could not make the Google sign-in folder. Nothing was saved"
  # A login still waiting runs on the old client; registering signs out anyway.
  _tool_google_cancel_live
  tmp=$(umask 077; mktemp "$TOOL_GWS_LOGIN_XDG/.client.XXXXXX") || fail "$E_GENERIC" "could not stage the sign-in file. Nothing was saved"
  printf '%s' "$raw" >"$tmp"
  raw=""
  chown claude:claude "$tmp" 2>/dev/null || true
  chmod 600 "$tmp"
  # `auth setup` asks before it replaces a client (and signs out first): yes.
  out=$(printf 'Y\n' | _tool_gws_run 60 auth setup --oauth_client_file="$tmp" 2>&1) || rc=$?
  rm -f "$tmp"
  [[ -n "$secret" ]] && out="${out//"$secret"/<secret>}"
  secret=""
  # Registering a client signs the box out of Google: so are the agents.
  rm -f "$TOOL_GWS_LOGIN_XDG/gwscli/token.json"
  _tool_gws_unpublish || warn "could not clear the agents' Google sign-in in $TOOL_GWS_SHARE_DIR"
  if (( rc != 0 )) || ! _tool_gws_client_registered; then
    out=$(grep -v '^[[:space:]]*$' <<<"$out" | tail -n 1 | cut -c1-300) || out=""
    fail "$E_GENERIC" "Google's Workspace CLI did not take the sign-in file (exit $rc)${out:+: $out}"
  fi
  ok "Google sign-in file saved; now sign in: 5dive tool google start" \
     '{tool: $t, client: true, clientId: $c, project: $p}' \
     --arg t "$TOOL_GOOGLE_ID" --arg c "$cid" --arg p "$project"
}

# Session <sid> into _TG_DIR, refusing a malformed id and any session that is not
# a Google sign-in (an `agent auth` session shares the directory). Sets a global
# instead of printing: a `fail` inside $(...) would swallow its JSON error.
_tool_google_dir() {
  local sid="${1:-}"
  [[ "$sid" =~ ^[0-9a-f]{16}$ ]] || fail "$E_VALIDATION" "invalid session id"
  _TG_DIR="${AUTH_SESSIONS_DIR}/${sid}"
  [[ -s "$_TG_DIR/meta.json" && "$(jq -r '.type // ""' "$_TG_DIR/meta.json" 2>/dev/null)" == "$TOOL_GOOGLE_ID" ]] \
    || fail "$E_NOT_FOUND" "no such Google sign-in session: $sid"
  return 0
}

# Apply a jq filter to <dir>'s meta.json and stamp updatedAt. Extra args go to jq.
_tg_meta() {
  local dir="$1" filter="$2"; shift 2
  local meta="${dir}/meta.json"
  jq "$@" --arg ts "$(date -Iseconds)" "${filter} | .updatedAt = \$ts" "$meta" > "${meta}.tmp" \
    && mv -f "${meta}.tmp" "$meta" || return 1
  return 0
}

# A fingerprint of the LOGIN token, "" when there is none: ok needs a token this
# session wrote, not the one a previous sign-in left.
_tool_gws_token_sum() {
  local f="$TOOL_GWS_LOGIN_XDG/gwscli/token.json"
  [[ -s "$f" ]] || return 0
  sha256sum -- "$f" 2>/dev/null | cut -d' ' -f1 || true
  return 0
}

# Start gwscli's sign-in in <dir>'s tmux, as claude, against the LOGIN dir. The
# targets have spaces in them, and auth_spawn_pty nests the command in two
# layers of quotes, so it runs a launcher the session dir holds.
_tool_google_spawn_login() {
  local dir="$1" launcher="$1/login.sh" t
  {
    printf '#!/bin/bash\n# 5dive tool google start (DIVE-10474): the sign-in this session runs.\nexec %q auth login' "$TOOL_GWS_BIN"
    for t in "${TOOL_GWS_LOGIN_TARGETS[@]}"; do printf ' %q' "$t"; done
    printf '\n'
  } >"$launcher" || return 1
  chown claude:claude "$launcher" 2>/dev/null || true
  chmod 750 "$launcher"
  auth_spawn_pty "$dir" "bash $launcher" 200 "XDG_CONFIG_HOME=$TOOL_GWS_LOGIN_XDG" "" || return 1
  _tg_meta "$dir" '.state = "pending_url" | .urlDeadline = $ud' \
    --argjson ud "$(( $(date +%s) + AUTH_URL_TIMEOUT_SECS ))"
  return 0
}

# Expire every Google session still in flight: two logins writing one token
# race, and the newest start is the one the owner is looking at.
_tool_google_cancel_live() {
  local meta dir state
  [[ -d "$AUTH_SESSIONS_DIR" ]] || return 0
  for meta in "$AUTH_SESSIONS_DIR"/*/meta.json; do
    [[ -s "$meta" ]] || continue
    dir="${meta%/meta.json}"
    [[ "$(basename "$dir")" =~ ^[0-9a-f]{16}$ ]] || continue
    [[ "$(jq -r '.type // ""' "$meta" 2>/dev/null)" == "$TOOL_GOOGLE_ID" ]] || continue
    state=$(jq -r '.state // ""' "$meta" 2>/dev/null)
    case "$state" in ok|error|expired) continue ;; esac
    auth_teardown_session "$dir"
    _tg_meta "$dir" '.state = "expired" | .error = "replaced by a newer Google sign-in"' || true
  done
  return 0
}

_tool_google_start() {
  require_root tool google start
  (( $# == 0 )) || fail "$E_USAGE" "usage: 5dive tool google start"
  _tool_gws_client_registered \
    || fail "$E_VALIDATION" "to connect Google, make your own Google sign-in file first: $TOOL_GWS_SETUP_URL (free, a few minutes, no review), then send it with 5dive tool google client"
  local have=1
  if ! _tool_gws_installed; then
    have=0
    [[ -x "$TOOL_ENSURE_CLI" ]] \
      || fail "$E_NOT_INSTALLED" "Google sign-in needs Google's Workspace CLI, and this server has no installer for it ($TOOL_ENSURE_CLI is missing). Update the server, then try again"
  fi

  require_auth_session_root
  auth_reap_quiet
  _tool_google_cancel_live

  local sid dir state
  sid=$(gen_session_id)
  dir="${AUTH_SESSIONS_DIR}/${sid}"
  mkdir -p "$dir"
  chown claude:claude "$dir"
  chmod 2750 "$dir"
  : > "${dir}/login.log"
  chown claude:claude "${dir}/login.log"
  chmod 640 "${dir}/login.log"
  state="pending_url"
  (( have )) || state="installing"
  jq -n --arg sid "$sid" --arg t "$TOOL_GOOGLE_ID" --arg s "$state" --arg ts "$(date -Iseconds)" \
        --arg tb "$(_tool_gws_token_sum)" '{
    sessionId: $sid, type: $t, profile: "", state: $s,
    url: null, port: null, error: null, account: null,
    tokenBaseline: $tb, urlDeadline: 0, panePid: null, installPid: null,
    createdAt: $ts, updatedAt: $ts
  }' > "${dir}/meta.json"
  chmod 640 "${dir}/meta.json"
  chown claude:claude "${dir}/meta.json"

  if (( ! have )); then
    # Detached, so the exec tunnel returns now; the lock serialises two starts.
    # install.rc appears (atomically) only once the installer has exited.
    setsid bash -c '
      flock -w 1200 "$1" "$2" gwscli >"$3/install.log" 2>&1
      echo $? >"$3/install.rc.tmp" && mv -f "$3/install.rc.tmp" "$3/install.rc"
    ' _ "$TOOL_GWS_INSTALL_LOCK" "$TOOL_ENSURE_CLI" "$dir" </dev/null >/dev/null 2>&1 &
    _tg_meta "$dir" '.installPid = $p' --argjson p "$!"
    step "Installing Google's Workspace CLI for Google sign-in (session $sid)"
  else
    _tool_google_spawn_login "$dir" || fail "$E_GENERIC" "failed to start the Google sign-in"
    step "Started Google sign-in session $sid"
  fi

  ok "Google sign-in started: 5dive tool google poll $sid" \
     '{session: $s, state: $st}' --arg s "$sid" --arg st "$state"
}

# installing -> pending_url once 5dive-ensure-cli has exited 0 and gwscli is there.
_tool_google_poll_install() {
  local dir="$1" rc pid last=""
  if [[ ! -s "${dir}/install.rc" ]]; then
    pid=$(jq -r '.installPid // 0' "${dir}/meta.json" 2>/dev/null)
    [[ "$pid" =~ ^[0-9]+$ ]] && (( pid > 1 )) && kill -0 "$pid" 2>/dev/null && return 0
    # Gone without writing its exit code: killed, or the box rebooted.
    _tg_meta "$dir" '.state = "error" | .error = "the Google Workspace CLI install stopped before it finished; start again"'
    return 0
  fi
  rc=$(tr -dc '0-9' <"${dir}/install.rc")
  if [[ "$rc" == 0 ]] && _tool_gws_installed; then
    _tool_google_spawn_login "$dir" && return 0
    _tg_meta "$dir" '.state = "error" | .error = "failed to start the Google sign-in"'
    return 0
  fi
  [[ -s "${dir}/install.log" ]] && last=$(grep -v '^[[:space:]]*$' "${dir}/install.log" | tail -1 | cut -c1-300) || last=""
  _tg_meta "$dir" '.state = "error" | .error = $e' \
    --arg e "Google's Workspace CLI did not install (exit ${rc:-?})${last:+: $last}"
  return 0
}

# The account gwscli names in <text> after "Logged in as the following user:"
# (the login and `auth status` both print it): a JSON profile gives its name or
# email, anything else its first line. Empty when the line is absent.
_tool_gws_account_from() {
  local text="$1" block first name=""
  [[ "$text" == *"$TOOL_GWS_LOGGED_IN"* ]] || return 0
  block="${text#*"$TOOL_GWS_LOGGED_IN"}"
  block=$(grep -v -e '^[[:space:]]*$' -e '^Script done' <<<"$block" | head -n 40) || block=""
  first=$(head -n 1 <<<"$block")
  if [[ "$first" =~ ^[[:space:]]*\{ ]]; then
    name=$(sed -n '1,/^[[:space:]]*}/p' <<<"$block" | jq -r '
      [.name, .displayName, .email, .emailAddress,
       (.names? // [] | .[0]?.displayName?), (.emailAddresses? // [] | .[0]?.value?)]
      | map(select(type == "string" and . != "")) | first // empty' 2>/dev/null) || name=""
  fi
  [[ -n "$name" ]] || name="$first"
  name=$(LC_ALL=C tr -d '\000-\037\177' <<<"$name" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
  printf '%s' "${name:0:200}"
  return 0
}

_tool_google_poll() {
  require_root tool google poll
  local sid="${1:-}"
  [[ -n "$sid" && $# -eq 1 ]] || fail "$E_USAGE" "usage: 5dive tool google poll <session>"
  _tool_google_dir "$sid"
  local dir="$_TG_DIR"
  local meta="${dir}/meta.json" sock="${dir}/tmux.sock" session="auth-${sid}"
  local state alive=1 text="" url="" port="" account="" err="" deadline exit_code="" logged=0 fresh=0 sum base
  local re_url='(https://accounts\.google\.com/o/oauth2/[^[:space:]]+)'
  local re_port='redirect_uri=http%3A%2F%2F(127\.0\.0\.1|localhost)%3A([0-9]{1,5})'
  local re_wait='Waiting for authorization code on localhost:([0-9]{1,5})'
  local re_exit='COMMAND_EXIT_CODE="([0-9]+)"'
  local re_err="(Error: [^"$'\n'"]*)"

  state=$(jq -r '.state' "$meta")
  if [[ "$state" == installing ]]; then
    _tool_google_poll_install "$dir"
    state=$(jq -r '.state' "$meta")
  fi
  case "$state" in
    pending_url|awaiting_code|submitted)
      sudo -u claude tmux -S "$sock" has-session -t "$session" 2>/dev/null || alive=0
      # The PTY log without colour escapes or carriage returns.
      [[ -s "${dir}/login.log" ]] \
        && text=$(LC_ALL=C sed -E 's/\x1b\[[0-9;?]*[A-Za-z]//g; s/\r//g' "${dir}/login.log" 2>/dev/null || true)
      [[ "$text" =~ $re_exit ]] && exit_code="${BASH_REMATCH[1]}"
      [[ "$text" =~ $re_err ]] && err="${BASH_REMATCH[1]:0:300}"
      [[ "$text" == *"$TOOL_GWS_LOGGED_IN"* ]] && logged=1
      sum=$(_tool_gws_token_sum)
      base=$(jq -r '.tokenBaseline // ""' "$meta")
      [[ -n "$sum" && "$sum" != "$base" ]] && fresh=1
      if (( fresh )) && { [[ "$exit_code" == 0 ]] || (( logged )); }; then
        # Signed in: this session's login wrote a new token and said so.
        account=$(_tool_gws_account_from "$text")
        [[ -n "$account" ]] || account=$(_tool_gws_account_from "$(_tool_gws_run 20 auth status </dev/null 2>&1 || true)")
        [[ -n "$account" ]] || account="Google account"
        (( alive )) && auth_teardown_session "$dir"
        if _tool_gws_publish "$account"; then
          # Google's own skill for every agent; never what decides the sign-in.
          _tool_gws_skill_detach
          _tg_meta "$dir" '.state = "ok" | .account = $a | .error = null' --arg a "$account"
        else
          _tg_meta "$dir" '.state = "error" | .error = $e' \
            --arg e "signed in, but the sign-in could not be shared with the agents ($TOOL_GWS_SHARE_DIR); start again"
        fi
      elif [[ "$state" == pending_url ]]; then
        [[ "$text" =~ $re_url ]] && url="${BASH_REMATCH[1]}"
        if [[ "$url" =~ $re_port ]]; then port="${BASH_REMATCH[2]}"
        elif [[ "$text" =~ $re_wait ]]; then port="${BASH_REMATCH[1]}"
        fi
        deadline=$(jq -r '.urlDeadline // 0' "$meta")
        if [[ -n "$url" && -n "$port" ]]; then
          _tg_meta "$dir" '.state = "awaiting_code" | .url = $u | .port = $p' --arg u "$url" --argjson p "$((10#$port))"
        elif (( ! alive )); then
          _tg_meta "$dir" '.state = "error" | .error = $e' \
            --arg e "the Google sign-in stopped before it printed a sign-in link${err:+: $err}"
        elif [[ "$deadline" =~ ^[0-9]+$ ]] && (( deadline > 0 && $(date +%s) > deadline )); then
          auth_teardown_session "$dir"
          _tg_meta "$dir" '.state = "error" | .error = $e' \
            --arg e "the Google sign-in printed no sign-in link within ${AUTH_URL_TIMEOUT_SECS}s"
        fi
      elif (( ! alive )) || [[ -n "$exit_code" ]]; then
        # The login ended without a new token: Google refused the code, or it
        # timed out, or it was killed.
        (( alive )) && auth_teardown_session "$dir"
        _tg_meta "$dir" '.state = "error" | .error = $e' \
          --arg e "${err:-the sign-in ended without signing in}; start again"
      fi
      ;;
  esac

  if (( JSON_MODE )); then
    jq -c '{ok: true, data: {session: .sessionId, state, url, account, error}}' "$meta"
  else
    jq -r '"session: \(.sessionId)\nstate:   \(.state)\nurl:     \(.url // "-")\naccount: \(.account // "-")\nerror:   \(.error // "-")"' "$meta"
  fi
}

# The address the owner pastes, checked strictly, into _TG_PORT and _TG_QUERY:
# http, host 127.0.0.1 or localhost, a port, a query with a non-empty code and
# state. Nothing else of it is used: the delivery is rebuilt from these two.
_tool_gws_address() {
  local a="$1" LC_ALL=C re host port query p have_code=0 have_state=0
  local -a parts=()
  local paste="paste the whole address from your browser's address bar, starting with http://127.0.0.1; nothing was sent"
  (( ${#a} <= 4096 )) || fail "$E_VALIDATION" "that address is too long (over 4096 characters); nothing was sent"
  [[ -n "$a" ]] || fail "$E_VALIDATION" "$paste"
  [[ "$a" =~ ^[!-~]+$ && "$a" != *[\'\"\`\\]* ]] \
    || fail "$E_VALIDATION" "the address is one line with no spaces or quotes; nothing was sent"
  [[ "$a" == *://* ]] || fail "$E_VALIDATION" "$paste"
  re='^http://([^/?#:@]+)(:([0-9]{1,5}))?(/[^?#]*)?\?([^#]*)(#.*)?$'
  [[ "$a" =~ $re ]] \
    || fail "$E_VALIDATION" "that is not the address your browser ended on after allowing access (it starts with http://127.0.0.1 and has ?state=...&code=... in it); nothing was sent"
  host="${BASH_REMATCH[1]}" port="${BASH_REMATCH[3]}" query="${BASH_REMATCH[5]}"
  [[ "$host" == 127.0.0.1 || "$host" == localhost ]] \
    || fail "$E_VALIDATION" "that address is not this server's sign-in page (it starts with http://127.0.0.1); nothing was sent"
  [[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$port <= 65535 )) \
    || fail "$E_VALIDATION" "that address has no port (http://127.0.0.1:<number>/...): copy the whole address; nothing was sent"
  IFS='&' read -ra parts <<<"$query"
  for p in "${parts[@]}"; do
    case "$p" in
      code=?*) have_code=1 ;;
      state=?*) have_state=1 ;;
    esac
  done
  (( have_code && have_state )) \
    || fail "$E_VALIDATION" "that address has no sign-in code in it (it needs ?state=...&code=...): allow access in Google first, then copy the address; nothing was sent"
  _TG_PORT=$((10#$port)) _TG_QUERY="$query"
  return 0
}

_tool_google_submit() {
  require_root tool google submit
  local sid="" a argv_code="the address goes on stdin, never in the command line (the command line is logged)"
  for a in "$@"; do
    case "$a" in
      --code|--code=*|--url|--url=*) fail "$E_USAGE" "$argv_code" ;;
      -*) fail "$E_USAGE" "unknown flag: $a" ;;
      *) [[ -z "$sid" ]] && sid="$a" || fail "$E_USAGE" "$argv_code" ;;
    esac
  done
  [[ -n "$sid" ]] || fail "$E_USAGE" "usage: printf '%s\\n' '<address>' | 5dive tool google submit <session>"
  _tool_google_dir "$sid"
  local dir="$_TG_DIR"
  local meta="${dir}/meta.json" sock="${dir}/tmux.sock" session="auth-${sid}" state line="" extra="" want body rc=0
  [[ -t 0 ]] && fail "$E_USAGE" "$argv_code: printf '%s\\n' '<address>' | 5dive tool google submit $sid"
  IFS= read -r line || true
  line="${line%$'\r'}"
  extra=$(head -c 4096 || true)
  [[ -z "${extra//[[:space:]]/}" ]] || fail "$E_VALIDATION" "paste one address, on one line; nothing was sent"
  _tool_gws_address "$line"
  line=""

  state=$(jq -r '.state' "$meta")
  case "$state" in
    awaiting_code|submitted) ;;
    installing|pending_url) fail "$E_VALIDATION" "the sign-in is not waiting yet; poll until it shows a url" ;;
    *) fail "$E_VALIDATION" "the sign-in already ended ($state); start again" ;;
  esac
  want=$(jq -r '.port // ""' "$meta")
  [[ "$want" == "$_TG_PORT" ]] || fail "$E_VALIDATION" "that address is from an older sign-in; start again"
  sudo -u claude tmux -S "$sock" has-session -t "$session" 2>/dev/null \
    || fail "$E_NOT_RUNNING" "the sign-in is no longer running; start again"
  # To the login's own listener on this box, rebuilt from the checked port and
  # query only. The URL travels in curl's config on stdin, not its argv (ps).
  body=$(printf 'url = "http://127.0.0.1:%s/?%s"\n' "$_TG_PORT" "$_TG_QUERY" \
    | curl -sS -g -m 20 --max-redirs 0 --noproxy '*' --proto =http -K - 2>&1) || rc=$?
  _TG_QUERY=""
  [[ "$body" == *"Invalid state"* ]] && fail "$E_VALIDATION" "that address is from an older sign-in; start again"
  (( rc == 0 )) || fail "$E_NOT_RUNNING" "the sign-in is no longer waiting for that address; start again"
  _tg_meta "$dir" '.state = "submitted"'
  ok "address sent; poll for the result" '{session: $s, state: "submitted"}' --arg s "$sid"
}

_tool_google_cancel() {
  require_root tool google cancel
  local sid="${1:-}"
  [[ -n "$sid" && $# -eq 1 ]] || fail "$E_USAGE" "usage: 5dive tool google cancel <session>"
  _tool_google_dir "$sid"
  local dir="$_TG_DIR" state
  auth_teardown_session "$dir"
  _tg_meta "$dir" 'if .state == "ok" then . else .state = "expired" end'
  state=$(jq -r '.state' "${dir}/meta.json")
  ok "Google sign-in cancelled" '{session: $s, state: $st}' --arg s "$sid" --arg st "$state"
}

# Google's own agent skill (`gwscli skills install`, a skill named gwscli) for
# every agent that can read the share, once a sign-in is published. There is no
# skills dir every agent type reads, so it lands in each seat's own one
# (skills_install_dir), as the seat; the box's own claude seat too. Detached like
# _tool_skills_detach: the poll that reports ok must answer now, and a failure
# here is logged, never the sign-in's.
_tool_gws_skill_detach() {
  local self log="${STATE_DIR}/tool-skills.log"
  if [[ -n "${FIVE_GWS_SKILL_INLINE:-}" ]]; then   # harness seam
    ( _tool_install_gws_skill ) >>"$log" 2>&1 || true
    return 0
  fi
  self="${FIVE_TOOL_SKILLS_SELF:-${__FIVE_BUNDLE:-$(realpath "${BASH_SOURCE[0]}")}}"
  if command -v systemd-run >/dev/null 2>&1; then
    systemd-run --quiet --collect --unit="5dive-gws-skill-$(date +%s)-$$" \
      -p RuntimeMaxSec=600 /bin/bash -c '"$0" tool _install_gws_skill >>"$1" 2>&1' \
      "$self" "$log" >/dev/null 2>&1 && return 0
  fi
  setsid "$self" tool _install_gws_skill >>"$log" 2>&1 </dev/null &
  return 0
}

# 0 when <user> is in group claude, i.e. can read the shared sign-in.
_tool_gws_seat_reads_share() {
  local g
  g=$(id -nG "$1" 2>/dev/null) || return 1
  [[ " $g " == *" claude "* ]]
}

_tool_install_gws_skill() {
  require_root tool _install_gws_skill
  local ag type user home ok_n=0 fail_n=0 line
  local -a seats=()
  if ! _tool_gws_installed; then
    echo "$(date -Iseconds) gwscli skill: Google's Workspace CLI is not installed; skipped"
    return 0
  fi
  [[ -d "$TOOL_GWS_CLAUDE_HOME/.claude" ]] && seats+=("claude"$'\t'"claude"$'\t'"$TOOL_GWS_CLAUDE_HOME")
  if [[ -r "$REGISTRY" ]]; then
    while IFS=$'\t' read -r ag type; do
      [[ -n "$ag" ]] || continue
      seats+=("agent-${ag}"$'\t'"${type}"$'\t'"${AGENT_HOME_ROOT:-/home}/agent-${ag}")
    done < <(jq -r '.agents // {} | to_entries[] | select(.value.noSkills != true) | "\(.key)\t\(.value.type // "")"' "$REGISTRY" 2>/dev/null)
  fi
  for line in "${seats[@]}"; do
    IFS=$'\t' read -r user type home <<<"$line"
    [[ -d "$home" ]] || continue
    if ! _tool_gws_seat_reads_share "$user"; then
      echo "$(date -Iseconds) $user: gwscli skill skipped (not in group claude, cannot read the Google sign-in)"
      continue
    fi
    if sudo -u "$user" -H timeout 30 "$TOOL_GWS_BIN" skills install --dir="$home/$(skills_install_dir "$type")" --overwrite \
         </dev/null >/dev/null 2>&1; then
      echo "$(date -Iseconds) $user: gwscli skill installed"; ok_n=$((ok_n+1))
    else
      echo "$(date -Iseconds) $user: gwscli skill not installed"; fail_n=$((fail_n+1))
    fi
  done
  echo "$(date -Iseconds) gwscli skill: $ok_n installed, $fail_n failed"
}

# `tool rm google`: sign every agent out. gwscli revokes and drops the LOGIN
# token (best effort: offline, the local copy still goes), the share empties
# and bumps its generation so each shim drops its copy, and an old Drive-scoped
# gcloud login is revoked and unset too. The client stays registered.
_tool_google_rm() {
  local gc f
  _tool_google_cancel_live
  if _tool_gws_installed && [[ -d "$TOOL_GWS_LOGIN_XDG" ]]; then
    _tool_gws_run 60 auth logout </dev/null >/dev/null 2>&1 || true
  fi
  rm -f "$TOOL_GWS_LOGIN_XDG/gwscli/token.json"
  _tool_gws_unpublish || fail "$E_GENERIC" "could not sign the agents out of Google: $TOOL_GWS_SHARE_DIR could not be emptied"
  gc=$(_tool_gcloud_bin) || gc=""
  if [[ -n "$gc" ]]; then
    sudo -u claude -H env CLOUDSDK_CONFIG="$TOOL_GCLOUD_CONFIG" timeout 60 "$gc" auth revoke --all --quiet \
      >/dev/null 2>&1 || true
  fi
  if [[ -n "$(_tool_google_account)" ]]; then
    f=$(_tool_google_config_file)
    # As claude, so the file keeps the owner every agent's gcloud writes as.
    sudo -u claude sed -i -E '/^[[:space:]]*account[[:space:]]*=/d' "$f" 2>/dev/null \
      || { sed -i -E '/^[[:space:]]*account[[:space:]]*=/d' "$f" && chown claude:claude "$f" 2>/dev/null; } || true
  fi
  [[ -z "$(_tool_google_account)" ]] || fail "$E_GENERIC" "could not sign Google out: the old account is still set in $(_tool_google_config_file)"
  [[ ! -e "$TOOL_GWS_SHARE_DIR/token.json" ]] || fail "$E_GENERIC" "could not sign Google out: $TOOL_GWS_SHARE_DIR/token.json is still there"
  ok "Google signed out" '{tool: $t, connected: false}' --arg t "$TOOL_GOOGLE_ID"
}

# ── Tailscale: the server on the owner's network (DIVE-7996) ─────────────────
# Not a key agents read: `tool set tailscale` joins THIS server to the owner's
# tailnet with an auth key they made at login.tailscale.com/admin/settings/keys,
# pasted in the Mini App's Tools. The key is used once and kept nowhere: it goes
# stdin -> a 0600 file in a root-only dir -> `tailscale up --auth-key=file:...`,
# never argv (argv is audited and visible in ps), never a log, and the file is
# gone when the verb returns. Joined with:
#   --shields-up            nothing on the tailnet can open a connection in
#   --accept-dns=false      the box keeps its own DNS
#   --accept-routes=false   and its own routes
#   --reset                 a re-join with a new key never trips over old flags
# The exit-node route stays a guide step (it needs the admin console).
TOOL_TAILSCALE_ID="tailscale"
TOOL_TAILSCALE_BIN="${FIVEDIVE_TAILSCALE_BIN:-tailscale}"
TOOL_TAILSCALE_KEY_RE='^tskey-auth-[A-Za-z0-9_-]{8,}$'
TOOL_TAILSCALE_KEY_DIR="${FIVEDIVE_TAILSCALE_KEY_DIR:-/run/5dive-tailscale}"

# 0 when tailscaled says Running. Never fails, never waits long: ls must answer
# on a box with no tailscale at all.
_tool_tailscale_running() {
  command -v "$TOOL_TAILSCALE_BIN" >/dev/null 2>&1 || return 1
  [[ "$(timeout 5 "$TOOL_TAILSCALE_BIN" status --json 2>/dev/null | jq -r '.BackendState // empty' 2>/dev/null)" == Running ]]
}

# The name the box takes on the tailnet: its short hostname as a DNS label.
_tool_tailscale_hostname() {
  local h
  h=$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo 5dive)
  h=$(tr 'A-Z' 'a-z' <<<"$h" | tr -c 'a-z0-9-\n' '-' | sed -E 's/^-+//; s/-+$//')
  h="${h:0:63}"
  printf '%s' "${h:-5dive}"
}

_tool_tailscale_up() {
  [[ -t 0 ]] && fail "$E_USAGE" "the auth key goes on stdin, one line: tskey-auth-..."
  local line vals=() key
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    vals+=("$line")
  done
  (( ${#vals[@]} == 1 )) || fail "$E_VALIDATION" "tailscale takes 1 value (an auth key), got ${#vals[@]}. Nothing was changed"
  key="${vals[0]}"
  [[ "$key" =~ $TOOL_TAILSCALE_KEY_RE ]] \
    || fail "$E_VALIDATION" "that is not a Tailscale auth key (it starts with tskey-auth-). Nothing was changed"
  if ! command -v "$TOOL_TAILSCALE_BIN" >/dev/null 2>&1; then
    [[ -x "$TOOL_ENSURE_CLI" ]] \
      || fail "$E_NOT_INSTALLED" "Tailscale is not installed and this server has no installer for it ($TOOL_ENSURE_CLI is missing). Update the server, then try again"
    "$TOOL_ENSURE_CLI" tailscale </dev/null >/dev/null 2>&1 \
      || fail "$E_GENERIC" "could not install Tailscale on this server. Try again in a minute"
    command -v "$TOOL_TAILSCALE_BIN" >/dev/null 2>&1 \
      || fail "$E_GENERIC" "Tailscale installed but its command is missing. Try again in a minute"
  fi
  local kf rc err
  install -d -m 700 "$TOOL_TAILSCALE_KEY_DIR" 2>/dev/null || mkdir -p -m 700 "$TOOL_TAILSCALE_KEY_DIR"
  kf=$(umask 077; mktemp "$TOOL_TAILSCALE_KEY_DIR/key.XXXXXX") || fail "$E_GENERIC" "could not stage the auth key"
  printf '%s' "$key" > "$kf"
  key=""; vals=()
  # `|| rc=$?`, never a bare `rc=$?` after: under the CLI's `set -e` a failed
  # command substitution in an assignment ends the run on that line, so a wrong
  # key read as "bug in the CLI" and left its key file behind (DIVE-9528).
  rc=0
  err=$(timeout 120 "$TOOL_TAILSCALE_BIN" up --reset --auth-key="file:$kf" \
    --shields-up --accept-dns=false --accept-routes=false \
    --hostname="$(_tool_tailscale_hostname)" --timeout=90s </dev/null 2>&1 >/dev/null) || rc=$?
  rm -f "$kf"
  if (( rc != 0 )); then
    # Tailscale's own words, minus anything key-shaped, so a bad key reads as one.
    err=$(sed -E 's/tskey-[A-Za-z0-9_-]+/tskey-…/g' <<<"$err" | tail -n 3 | tr '\n' ' ')
    fail "$E_GENERIC" "Tailscale did not connect: ${err:-it stopped with code $rc}"
  fi
  _tool_tailscale_running || fail "$E_GENERIC" "Tailscale took the key but is not connected yet. Try again in a minute"
  ok "this server is on your Tailscale network, with shields up" \
     '{tool: $t, connected: true}' --arg t "$TOOL_TAILSCALE_ID"
}

_tool_tailscale_down() {
  if command -v "$TOOL_TAILSCALE_BIN" >/dev/null 2>&1; then
    timeout 30 "$TOOL_TAILSCALE_BIN" logout </dev/null >/dev/null 2>&1 || true
    _tool_tailscale_running && fail "$E_GENERIC" "could not take this server off Tailscale: it still reads connected"
  fi
  ok "this server left your Tailscale network" '{tool: $t, connected: false}' --arg t "$TOOL_TAILSCALE_ID"
}

# --- DIVE-9982: the agent's own phone number ---------------------------------
# lodar 12-05 («do we add a phone option in [the] agent menu?»): the app's agent
# sheet shows the number an agent answers and calls from, next to its Telegram,
# Teams and Email. Numbers live on the OWNER's own platform account (Retell,
# Vapi, ElevenLabs, Twilio: the phone-assistant skill); the box keeps only which
# number each agent was given, one small JSON file per agent, so the app reads it
# without calling any platform. Never a key: those stay in tools.sh above.
#
#   ${STATE_DIR}/phone/<agent>.json   644 root, {number, platform, texts, since}
#
# `off` forgets the record and the skill stops using the number. It never
# releases the number on the platform: that is the owner's money and their call.
TOOL_PHONE_DIR="${TOOL_PHONE_DIR:-${STATE_DIR}/phone}"
TOOL_PHONE_PLATFORMS=(retell vapi elevenlabs twilio telnyx)
TOOL_PHONE_AGENT_RE='^[a-z][a-z0-9-]{0,31}$'
# E.164: a plus, then 8 to 15 digits, never a leading zero.
TOOL_PHONE_NUMBER_RE='^\+[1-9][0-9]{7,14}$'

_tool_phone_agent() {
  local name="${1:-}"
  [[ "$name" =~ $TOOL_PHONE_AGENT_RE ]] || fail "$E_USAGE" "usage: 5dive tool phone status|set|off <agent>"
  registry_read | jq -e --arg n "$name" '.agents[$n] != null' >/dev/null 2>&1 \
    || fail "$E_NOT_FOUND" "no agent named '$name'"
}

# The phone tools with a key on this box, as a JSON array (Twilio once it is a tool).
_tool_phone_tools() {
  local have id v on out=()
  _key_index; have=" ${!_KX_MINE[*]} "
  for id in "${TOOL_PHONE_PLATFORMS[@]}"; do
    _tool_known "$id" || continue
    on=1
    for v in ${TOOL_ENV[$id]}; do [[ "$have" == *" $v "* ]] || on=0; done
    (( on )) && out+=("$id")
  done
  (( ${#out[@]} )) || { echo '[]'; return 0; }
  printf '%s\n' "${out[@]}" | jq -Rsc 'split("\n") | map(select(. != ""))'
}

_tool_phone() {
  local verb="${1:-}" name="${2:-}"; shift 2 2>/dev/null || shift $#
  case "$verb" in
    status) _tool_phone_agent "$name"; (( $# == 0 )) || fail "$E_USAGE" "usage: 5dive tool phone status <agent> [--json]"; _tool_phone_status "$name" ;;
    set) require_root; _tool_phone_agent "$name"; _tool_phone_set "$name" "$@" ;;
    off) require_root; _tool_phone_agent "$name"; (( $# == 0 )) || fail "$E_USAGE" "usage: 5dive tool phone off <agent>"; _tool_phone_off "$name" ;;
    *) fail "$E_USAGE" "usage: 5dive tool phone status|set|off <agent>" ;;
  esac
}

_tool_phone_status() {
  local name="$1" f="$TOOL_PHONE_DIR/$1.json" rec='null' tools
  # A record that does not read as one (hand-edited, half-written) is no number.
  [[ -r "$f" ]] && rec=$(jq -c 'select(type == "object" and (.number | type) == "string") // null' "$f" 2>/dev/null) && [[ -n "$rec" ]] || rec='null'
  tools=$(_tool_phone_tools)
  if (( JSON_MODE )); then
    jq -cn --arg a "$name" --argjson r "$rec" --argjson t "$tools" \
      '{ok:true, data:{agent:$a, number:($r.number // null), platform:($r.platform // null), texts:($r.texts // false), since:($r.since // null), tools:$t}}'
  elif [[ "$rec" == null ]]; then
    echo "$name has no phone number. Phone tools with a key: $(jq -r 'if length == 0 then "none" else join(", ") end' <<<"$tools")"
  else
    jq -r --arg a "$name" '"\($a): \(.number) on \(.platform)\(if .texts then ", calls and texts" else ", calls" end)"' <<<"$rec"
  fi
}

_tool_phone_set() {
  local name="$1" a number="" platform="" texts=false p ok_p=0 tmp; shift
  for a in "$@"; do
    case "$a" in
      --number=*) number="${a#--number=}" ;;
      --platform=*) platform="${a#--platform=}" ;;
      --texts) texts=true ;;
      *) fail "$E_USAGE" "unknown flag for tool phone set: ${a:0:40}" ;;
    esac
  done
  # Spaces, dashes and brackets as people write a number are dropped; then it must be E.164.
  number="${number//[ ().-]/}"
  [[ "$number" =~ $TOOL_PHONE_NUMBER_RE ]] || fail "$E_USAGE" "--number must be the full international number, e.g. +14155550134"
  for p in "${TOOL_PHONE_PLATFORMS[@]}"; do [[ "$platform" == "$p" ]] && ok_p=1; done
  (( ok_p )) || fail "$E_USAGE" "--platform must be one of: ${TOOL_PHONE_PLATFORMS[*]}"
  install -d -m 755 "$TOOL_PHONE_DIR"
  tmp=$(mktemp "$TOOL_PHONE_DIR/.${name}.XXXXXX")
  jq -cn --arg n "$number" --arg p "$platform" --argjson t "$texts" --arg s "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{number:$n, platform:$p, texts:$t, since:$s}' >"$tmp"
  chmod 644 "$tmp"
  mv -f "$tmp" "$TOOL_PHONE_DIR/$name.json"
  ok "$name answers and calls from $number ($platform)" '{agent:$a, number:$n, platform:$p, texts:$t}' \
    --arg a "$name" --arg n "$number" --arg p "$platform" --argjson t "$texts"
}

_tool_phone_off() {
  local name="$1"
  rm -f "$TOOL_PHONE_DIR/$name.json"
  ok "$name no longer uses a phone number (it stays on your account)" '{agent:$a, number:null}' --arg a "$name"
}
