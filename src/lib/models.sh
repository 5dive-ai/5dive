# ---------------------------------------------------------------------------
# Model catalogue — the ONE place a Claude model release is recorded (DIVE-1883).
#
# Why this file exists: the latest id per family was hardcoded at three call
# sites in this CLI and again in the telegram plugin's MODEL_ALIASES map. Every
# copy drifted (the plugin sat a whole version behind), so `/model opus` over
# Telegram handed you a different model than `5dive compose` pinned at birth.
# A model release should now touch ONE line in model_latest() below.
#
# Why the create path resolves aliases to FULL ids instead of writing the bare
# alias: Claude Code >= 2.1.181 shipped a startup migration (migrationVersion 13)
# that STRIPPED a bare `model: "opus"` from a FRESH config dir, so a newly
# created agent lost its pin on first boot and fell back to the default
# (DIVE-506/536). Re-measured 2026-10-23 on 2.1.309 (DIVE-6788): no migration
# strips a bare alias any more, and Claude Code's own migrations now rewrite old
# full ids TO the alias (claude-fable-5 -> fable, sonnet-4-5 -> sonnet). The
# create path keeps the full id anyway: the box floor is 2.1.163, below the
# version that stripped, and a lost pin falls back to the most expensive model.
#
# The full id does not stay. After a seat's first boot its config dir is no
# longer fresh, and `agent _float_models` (run by every self-update) rewrites a
# model that equals a known default, current or previous (model_previous below),
# to the bare family alias. From then on the seat follows each Claude release
# with no catalogue bump and no heal (DIVE-6788). A full id that is not a known
# default was chosen by someone and is left alone, and so is a seat on an
# alias-mapping account (DIVE-5163, below), whose map already decides.
#
# So the catalogue below matters for exactly three things: the first boot of a
# new seat, the per-model effort keys, and recognising old defaults. A daily
# loop (.github/workflows/model-latest.yml, DIVE-10882) opens a PR that bumps a
# family's line here and adds the old id to model_previous when OpenRouter's
# catalogue lists a newer Claude of that family, and merges it once green.
# ---------------------------------------------------------------------------

# The families we map. Order is display order (`5dive models`).
model_families() { printf 'opus\nsonnet\nfable\nhaiku\n'; }

# model_latest <family> -> current full model id on stdout; non-zero if the
# argument is not a known family. THIS IS THE SOURCE OF TRUTH — a new Claude
# release edits the right-hand side here and nowhere else.
model_latest() {
  case "${1:-}" in
    opus)   printf '%s' "claude-opus-5-6" ;;
    sonnet) printf '%s' "claude-sonnet-5-6" ;;
    fable)  printf '%s' "claude-fable-5-2" ;;
    haiku)  printf '%s' "claude-haiku-5-5" ;;
    *)      return 1 ;;
  esac
}

# model_previous <family> -> every id model_latest (or the create path before
# it existed) has pinned for <family>, newest first, one per line. A seat
# still on one of these was pinned by us, not chosen by its owner, so
# `agent _float_models` may move it to the family alias. A release that bumps
# model_latest appends the old id here.
model_previous() {
  case "${1:-}" in
    opus)   printf '%s\n' claude-opus-5-5 claude-opus-5 claude-opus-4-8 claude-opus-4-7 ;;
    sonnet) printf '%s\n' claude-sonnet-5-5 claude-sonnet-5 claude-sonnet-4-6 ;;
    fable)  printf '%s\n' claude-fable-5-1 claude-fable-5 ;;
    haiku)  printf '%s\n' claude-haiku-4-5-20251001 ;;
    *)      return 1 ;;
  esac
}

# model_default_family <model> -> the family whose current or previous default
# id is exactly <model>; empty otherwise (a bare alias, a vendor slug, an id
# nobody here ever pinned).
model_default_family() {
  local m="${1:-}" fam fams ids
  [[ "$m" == claude-* ]] || return 0
  fams=$(model_families)
  while read -r fam; do
    ids=$(model_latest "$fam")$'\n'$(model_previous "$fam")
    if grep -qxF -- "$m" <<<"$ids"; then
      printf '%s' "$fam"; return 0
    fi
  done <<<"$fams"
}

# The BYO `anthropic` default pins (src/header.sh, DIVE-1103) follow the
# catalogue instead of naming a release (DIVE-6788). Both vendor tools take the
# Anthropic id: hermes reads Anthropic's live model list, and openclaw's own
# catalogue spells it anthropic/<id> with dashes (claude-sonnet-5-5 measured
# in openclaw 2026.10.6). header.sh declares the arrays; it is bundled before
# this file, so the entries are filled here.
if declare -p HERMES_PROVIDER_MODEL >/dev/null 2>&1; then
  HERMES_PROVIDER_MODEL["anthropic"]="$(model_latest sonnet)"
fi
if declare -p OPENCLAW_PROVIDER_MODEL >/dev/null 2>&1; then
  OPENCLAW_PROVIDER_MODEL["anthropic"]="anthropic/$(model_latest sonnet)"
fi

# codex_model_default -> the model a new codex agent starts on when its create
# names none (DIVE-5503). THE ONE PLACE: `agent create`, `agent import` (pack and
# team rosters), the Mini App / dashboard hire and the Stars hire all reach
# cmd_create, which seeds this; the app and the api never pick a codex model.
# Codex has no floating "latest Sol" alias (its model/list returns concrete ids
# only, measured on codex 0.153.3), so this is a pinned id, and the pin is box
# truth: no box reads a catalog at create time. It does not rot because
# .github/workflows/model-latest.yml (DIVE-10882) reads OpenRouter's public
# catalog daily and, when a newer id of THIS FAMILY ships (sol -> newest sol),
# opens a PR that bumps this line and merges itself once CI and the
# create-an-agent smoke are green. When that bump reaches a box, `agent
# _float_provider_models` moves defaulted seats on an older sol to it after a
# live probe. `5dive usage` prices Codex tokens at this id's rates (CODEX_RATES
# in cmd_usage.sh): tests/usage_codex_cache_estimate_unit.sh goes red on a bump
# until they are re-checked, which holds the bump PR for a person.
codex_model_default() { printf '%s' "gpt-6.2-sol"; }

# codex_model_successor <id> -> the model OpenAI's own Codex catalog names as the
# switch for a model it is retiring from Codex; rc 1 for any other id (DIVE-10899).
# Read off the catalog's `upgrade` entries (codex 0.172's server list, fetched
# 2026-11-30): "GPT-5.6 Terra retires on December 23, 2026. Switch to GPT-6.1
# Terra" and the same for Sol, both at 2026-12-23T20:00Z. A literal, never a
# catalog read on a box (tests/provider_model_float_unit.sh holds that line):
# a new retirement is one reviewed line here. Same family each time, so a seat
# keeps the model its owner picked, one version on. `agent _retire_codex_models`
# moves every seat on a key here at each update.
codex_model_successor() {
  case "${1:-}" in
    gpt-5.6-terra) printf '%s' "gpt-6.1-terra" ;;
    gpt-5.6-sol)   printf '%s' "gpt-6.2-sol" ;;
    *) return 1 ;;
  esac
}

# openclaw_model_successor <id> -> the openclaw id a seat moves to when its
# vendor is switching the old one off; rc 1 for any other id (DIVE-11709).
# Moonshot retires kimi-k2.6 at the end of December 2026
# (platform.kimi.ai/docs/models). Moonshot's own provider only: the same model
# through OpenRouter (openrouter/moonshotai/kimi-k2.6) is OpenRouter's to retire.
# `agent _retire_openclaw_models` moves seats on a key here at each update.
openclaw_model_successor() {
  case "${1:-}" in
    moonshot/kimi-k2.6) printf '%s' "moonshot/kimi-k3" ;;
    *) return 1 ;;
  esac
}

# openclaw_kimi_provider <openclaw.json> -> the models.providers.moonshot object that
# lets openclaw run Kimi without the Moonshot plugin (OPENCLAW_MOONSHOT_MODELS,
# header.sh). What the file already says wins: its endpoint (a .cn key), its other
# settings and its own row for a model. A missing or empty file counts as {}.
openclaw_kimi_provider() {
  { cat "$1" 2>/dev/null || true; } | jq -cs --arg u "$OPENCLAW_MOONSHOT_URL" --argjson m "$OPENCLAW_MOONSHOT_MODELS" '
    ((.[0].models.providers.moonshot? // {}) | if type == "object" then . else {} end) as $p
    | ($p.models // []) as $own
    | {baseUrl: $u, api: "openai-completions"} + $p
      + {models: ($own + [$m[] | select(.id as $i | $own | any(.id == $i) | not)])}'
}

# The node the openclaw shim is executed under. A VARIABLE and not a literal,
# and that is a fix, not a refactor: with the path hardcoded, the runtime guard
# below is a THIRD live seam the offline harness could not stub, so on any box
# without openclaw installed the check emitted one warn and returned at its
# first line. Every arm of tests/openclaw_pin_regrade_unit.sh then observed an
# empty tree — including the two arms that assert a verdict is ABSENT, which
# passed on that emptiness and reported the suppression working. An
# absence-assertion arm passes on empty output; the seam it depends on has to
# be injectable or the positive control cannot be written.
OPENCLAW_PIN_NODE_BIN="${OPENCLAW_PIN_NODE_BIN:-/home/claude/.local/bin/node}"

# openclaw_catalog_ids <native> [home] — the provider's `--plain` id list on stdout,
# read with that home's openclaw.json (default: the box's own).
# rc 1 when the runtime is missing (caller must not read that as an empty
# catalog). "No models found." is filtered out here rather than at the call
# sites: it is prose on stdout at exit 0, and leaving it in makes an empty
# catalog look like a one-id catalog.
openclaw_catalog_ids() {
  local native="$1"
  local node="$OPENCLAW_PIN_NODE_BIN" bin="${TYPE_BIN[openclaw]:-}"
  [[ -n "$bin" && -x "$node" && -x "$bin" ]] || return 1
  sudo -u claude -H env HOME="${2:-/home/claude}" PATH=/home/claude/.local/bin:/usr/bin:/bin \
    timeout 90 "$node" "$bin" models list --provider "$native" --plain 2>/dev/null \
    | grep -vxF 'No models found.' | grep . || true
}

# codex_model_family_version <id> -> "<family> <version>" for a plain
# gpt-<version>-<family> id (gpt-6.2-sol -> "sol 6.2"); rc 1 otherwise (a -pro,
# a dated snapshot, a vendor slug, empty). The family is the price tier, so a
# model move never crosses it (DIVE-10882).
codex_model_family_version() {
  [[ "${1:-}" =~ ^gpt-([0-9]+(\.[0-9]+)*)-([a-z]+)$ ]] || return 1
  printf '%s %s\n' "${BASH_REMATCH[3]}" "${BASH_REMATCH[1]}"
}

# codex_model_light -> the fast and middle tiers of Auto model on a Codex seat
# (DIVE-9622; Claude's are Sonnet). The lightest model Codex offers a ChatGPT
# sign-in, read off Codex's own catalog, never from memory: the app's Model
# sheet already offers it as «Luna» (5dive-api partner-agents.ts MODEL_STOPS,
# codex 0.164 catalog) and the dispatcher's plan-fallback list carries it. It
# runs as a session override (telegram-codex `set-model`), so a plan that
# refuses it drops back to the seat's own model on the same message.
codex_model_light() { printf '%s' "gpt-6-luna"; }

# codex_included_model -> the model a Codex seat runs on the box's included AI
# (DIVE-9656): the seeded OpenRouter account, written as a codex account with
# `account set --type=codex --provider=openrouter`. OpenAI's cheapest Codex
# model by its OpenRouter id. The billing tripwire (lodar, approved 2026-11-30):
# it costs about twice the included default per input token, under the same
# per-box cap, and every other Codex model costs 20x or more. Raise it only
# through that gate: a literal, so a bump of the light tier above never moves
# the bill.
codex_included_model() { printf '%s' "openai/gpt-6-luna"; }

# codex_seat_on_chatgpt_login <name> -> rc 0 when the Codex seat signs in with a
# ChatGPT login (auth.json holds a refresh token and an account id) and talks to
# OpenAI (no other model_provider in config.toml). An API-key login or another
# provider is rc 1: the light model id means nothing there (DIVE-9622).
codex_seat_on_chatgpt_login() {
  local home="${AGENT_HOME_ROOT:-/home}/agent-${1:-}" a c p
  a="$home/.codex/auth.json"; c="$home/.codex/config.toml"
  priv_read "$a" jq -e '((.tokens.refresh_token // "") != "") and ((.tokens.account_id // "") != "")' "$a" >/dev/null 2>&1 \
    || return 1
  p=$({ priv_read "$c" sed -nE 's/^[[:space:]]*model_provider[[:space:]]*=[[:space:]]*"?([^"#]*[^"# ])"?.*/\1/p' "$c" | head -1; } 2>/dev/null) || p=""
  [[ -z "$p" || "$p" == openai ]]
}

# resolve_model_alias <alias-or-id> -> full resolved id on stdout.
# A known family alias resolves to its current id; anything else (a full id, a
# BYO/OpenRouter `vendor/model` string, or empty) passes through untouched.
resolve_model_alias() {
  local want="${1:-}" resolved
  resolved=$(model_latest "$want") && { printf '%s' "$resolved"; return 0; }
  printf '%s' "$want"
}

# ---------------------------------------------------------------------------
# Alias-mapping accounts (DIVE-5163).
#
# A non-Anthropic claude account (the seeded OpenRouter one on a partner box, a
# client's own DeepSeek, any `--provider`/`--base-url` profile) carries an
# ANTHROPIC_BASE_URL plus ANTHROPIC_DEFAULT_{OPUS,SONNET,HAIKU}_MODEL: its own
# answer to "sonnet". Claude Code applies that map to ALIASES only — a full
# claude-* id goes out as-is, and OpenRouter serves claude-sonnet-5 as real
# Claude Sonnet at API price. So resolve_model_alias above is wrong for these
# accounts: a partner pack's "sonnet" became a Claude Sonnet bill on a box whose
# account says sonnet = deepseek/deepseek-v4.1-flash.
#
# On such an account the family resolves to the account's MAPPED id instead. A
# full vendor id, never the bare alias: the create/import config dir is fresh,
# and migration 13 (header of this file) strips a bare alias there. An Anthropic
# account (no base url) keeps resolve_model_alias, i.e. today's DIVE-506 id.
#
# The family is also recorded as the registry's `.agents[<n>].modelFamily`, so
# `agent set-account` can re-derive the model for the new account: the mapped
# id alone cannot say which family it came from (all three OpenRouter tiers map
# to the same slug).
# ---------------------------------------------------------------------------

# profile_alias_model <profile> <family> -> the id the profile maps <family> to,
# or "" when the profile is an Anthropic account, has no map for that family
# (fable has no ANTHROPIC_DEFAULT_* variable), or maps it to a bare alias.
profile_alias_model() {
  local profile="${1:-}" fam="${2:-}" var mapped
  case "$fam" in
    opus|sonnet|haiku) var="ANTHROPIC_DEFAULT_${fam^^}_MODEL" ;;
    *) return 0 ;;
  esac
  [[ -n "$profile" && -n "$(profile_env_value "$profile" ANTHROPIC_BASE_URL)" ]] || return 0
  mapped=$(profile_env_value "$profile" "$var")
  # A map entry that is itself a family alias would be written bare into a fresh
  # config dir and stripped: not an answer, so fall back to the resolver.
  model_latest "$mapped" >/dev/null && return 0
  printf '%s' "$mapped"
}

# opencode_profile_model <profile> <alias-or-id> -> the OpenRouter slug an
# opencode seat bound to <profile> runs, or "" (DIVE-5514). On a partner box in a
# region Anthropic blocks, the seats run opencode on the SAME seeded OpenRouter
# account; its claude tier map is the account's model (the included-model switch
# moves it), so the seat takes the slug the map gives the pack's family — sonnet
# when the pack names none. "" unless the profile holds an OpenRouter key for
# opencode AND a claude map pointed at OpenRouter: any other account keeps
# OpenCode's own choice, as an import always has.
opencode_profile_model() {
  local profile="${1:-}" want="${2:-}" fam
  [[ -n "$profile" && -n "$(profile_env_value "$profile" OPENROUTER_API_KEY)" ]] || return 0
  [[ "$(profile_env_value "$profile" ANTHROPIC_BASE_URL)" == https://openrouter.ai/* ]] || return 0
  fam=$(model_family_of "$want")
  profile_alias_model "$profile" "${fam:-sonnet}"
}

# resolve_model_for_profile <alias-or-id> <profile> -> the id to write for an
# agent bound to <profile>: the account's mapped id for a family alias on an
# alias-mapping account, else exactly resolve_model_alias.
resolve_model_for_profile() {
  local want="${1:-}" profile="${2:-}" mapped
  if model_latest "$want" >/dev/null; then
    mapped=$(profile_alias_model "$profile" "$want")
    [[ -n "$mapped" ]] && { printf '%s' "$mapped"; return 0; }
  fi
  resolve_model_alias "$want"
}

# model_family_of <model> -> the family a model value stands for when that can
# be read off the value itself: a bare alias, or a family's CURRENT claude-* id.
# Empty for anything else (a vendor slug, an older pinned id).
model_family_of() {
  local m="${1:-}" fam fams
  [[ -n "$m" ]] || return 0
  fams=$(model_families)
  while read -r fam; do
    if [[ "$m" == "$fam" || "$m" == "$(model_latest "$fam")" ]]; then
      printf '%s' "$fam"; return 0
    fi
  done <<<"$fams"
}

# ---------------------------------------------------------------------------
# A seat moved onto an Anthropic login (DIVE-7786).
#
# A seat imported from a custom pack carries the seeded OpenRouter account's id
# (deepseek/deepseek-v4.1-flash-1017) and no modelFamily, and model_family_of
# cannot read a family off a vendor slug. `agent set-account` therefore kept the
# slug when the owner connected their own Claude, and Anthropic refused every
# message ("There's an issue with the selected model"). Two answers: read the
# family back through the OLD account's tier map, and never leave a non-Claude
# id on an Anthropic login.
# ---------------------------------------------------------------------------

# model_family_by_map <model> <profile> -> the family whose tier map entry on
# <profile> is <model>, or "". All three OpenRouter tiers map to one slug, so
# sonnet wins a tie (the family every partner pack asks for), then opus, haiku.
model_family_by_map() {
  local m="${1:-}" profile="${2:-}" fam
  [[ -n "$m" && -n "$profile" ]] || return 0
  for fam in sonnet opus haiku; do
    if [[ "$(profile_alias_model "$profile" "$fam")" == "$m" ]]; then
      printf '%s' "$fam"; return 0
    fi
  done
}

# profile_is_anthropic_login <profile> -> rc 0 when a claude seat on <profile>
# talks to Anthropic itself: the account exists, has no base url, and is not a
# Bedrock/Vertex/Foundry account (those take their own model ids). An unnamed or
# missing account is not known to be one, so nothing is changed for it.
profile_is_anthropic_login() {
  local p="${1:-}" v val
  [[ -n "$p" && -d "${AUTH_PROFILES_DIR}/${p}" ]] || return 1
  [[ -z "$(profile_env_value "$p" ANTHROPIC_BASE_URL)" ]] || return 1
  for v in CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_FOUNDRY; do
    val=$(profile_env_value "$p" "$v")
    [[ -z "$val" || "$val" == 0 || "$val" == false ]] || return 1
  done
  return 0
}

# claude_model_ok_on_anthropic <model> -> rc 0 when Anthropic can serve the
# value: a claude-* id, or a bare alias Claude Code resolves itself (sonnet,
# opus[1m], opusplan, default). A vendor slug (deepseek/…, z-ai/…) is not.
claude_model_ok_on_anthropic() {
  local m="${1:-}"
  [[ "$m" =~ ^claude-[a-z0-9.-]+(\[[a-z0-9]+\])?$ || "$m" =~ ^[a-z]+(\[[a-z0-9]+\])?$ ]]
}

# ---------------------------------------------------------------------------
# `agent config set model=` on a claude seat (DIVE-7895).
#
# The set wrote any charset-valid string into settings.json, and a wrong id is
# persisted: every turn then fails model_not_found, every restart boots back
# into it, and only root hand-editing the file recovers the seat. The rule is
# open by default (lodar 11-07: "freedom ... not overprotective"): refuse only
# what provably cannot run on the seat's account, warn on anything 5dive does
# not know, and remember the previous model so the undo is one command.
# ---------------------------------------------------------------------------

# claude_model_alias_known <model> -> rc 0 for a family alias or a Claude Code
# built-in alias (default, best, opusplan), with or without a [1m]-style suffix.
claude_model_alias_known() {
  local m="${1:-}"
  m="${m%%\[*}"
  [[ -n "$m" ]] || return 1
  case "$m" in default|best|opusplan) return 0 ;; esac
  grep -qxF -- "$m" <<<"$(model_families)"
}

# claude_model_id_known <model> -> rc 0 when <model> (suffix stripped) is an id
# this CLI has pinned for some family: model_latest or model_previous.
claude_model_id_known() {
  local m="${1:-}" fam fams
  m="${m%%\[*}"
  [[ "$m" == claude-* ]] || return 1
  fams=$(model_families)
  while read -r fam; do
    [[ "$m" == "$(model_latest "$fam")" ]] && return 0
    grep -qxF -- "$m" <<<"$(model_previous "$fam")" && return 0
  done <<<"$fams"
  return 1
}

# claude_model_servable_on_anthropic <model> -> rc 0 when Anthropic can be sent
# <model> at all: a known alias, or a claude-* id (a newer release than this CLI
# knows is still a claude-* id, so it is not refused). Stricter than
# claude_model_ok_on_anthropic, which lets any bare word through for set-account.
claude_model_servable_on_anthropic() {
  local m="${1:-}"
  claude_model_alias_known "$m" && return 0
  [[ "$m" =~ ^claude-[a-z0-9.-]+(\[[a-z0-9]+\])?$ ]]
}

# claude_seat_on_anthropic_login <profile> <settings.json> -> rc 0 when a claude
# seat talks to Anthropic itself. A bound seat asks its account. An unbound seat
# runs on the box's own Claude login unless the connector file or the seat's own
# settings.json routes it elsewhere (a base url, Bedrock, Vertex, Foundry).
claude_seat_on_anthropic_login() {
  local p="${1:-}" settings="${2:-}" f url v val env
  if [[ -n "$p" ]]; then
    profile_is_anthropic_login "$p"; return
  fi
  f="${CONNECTORS_DIR:-/etc/5dive/connectors}/anthropic.env"
  if [[ -r "$f" ]]; then
    for v in ANTHROPIC_BASE_URL CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_FOUNDRY; do
      val=$(grep -E "^${v}=" "$f" 2>/dev/null | tail -1 | cut -d= -f2-) || val=""
      val="${val%\"}"; val="${val#\"}"
      if [[ "$v" == ANTHROPIC_BASE_URL ]]; then
        [[ -z "$val" || "$val" =~ ^https://api\.anthropic\.com(/|$) ]] || return 1
      else
        [[ -z "$val" || "$val" == 0 || "$val" == false ]] || return 1
      fi
    done
  fi
  if [[ -n "$settings" ]]; then
    env=$(priv_read "$settings" jq -c '.env // {}' "$settings" 2>/dev/null) || env=""
    [[ -n "$env" ]] || env='{}'
    jq -e '(.ANTHROPIC_BASE_URL // "") as $u
           | ($u == "" or ($u | test("^https://api\\.anthropic\\.com(/|$)")))
             and ([.CLAUDE_CODE_USE_BEDROCK, .CLAUDE_CODE_USE_VERTEX, .CLAUDE_CODE_USE_FOUNDRY]
                  | all(. == null or . == "" or . == "0" or . == "false" or . == 0 or . == false))' \
      <<<"$env" >/dev/null 2>&1 || return 1
  fi
  return 0
}

# claude_model_mapped_by_profile <model> <profile> -> rc 0 when <model> is one of
# the account's own tier ids (ANTHROPIC_DEFAULT_*_MODEL): the account vouches.
claude_model_mapped_by_profile() {
  local m="${1:-}" p="${2:-}" fam
  [[ -n "$m" && -n "$p" ]] || return 1
  for fam in opus sonnet haiku; do
    [[ "$(profile_alias_model "$p" "$fam")" == "$m" ]] && return 0
  done
  return 1
}

# models_json -> {"opus":"claude-opus-5-5",...}. This is what the telegram plugin
# reads at boot so its /model picker can't drift from the CLI again.
models_json() {
  local fam id first=1 out='{'
  while read -r fam; do
    id=$(model_latest "$fam") || continue
    [[ $first == 1 ]] || out+=','
    first=0
    out+="\"$fam\":\"$id\""
  done < <(model_families)
  printf '%s}\n' "$out"
}

cmd_models() {
  local as_json=0 a
  for a in "$@"; do
    case "$a" in
      --json) as_json=1 ;;
      -h|--help)
        cat <<'EOF'
Usage: 5dive models [--json]

Print the current Claude model id for each short alias. This is the single
source of truth the CLI's agent-create path and the telegram plugin's /model
picker both resolve against — a model release is a one-line change in
src/lib/models.sh.
EOF
        return 0 ;;
      *) fail "$E_USAGE" "unknown argument '$a' (try: 5dive models --json)" ;;
    esac
  done

  # Standard {ok,data} envelope, same shape every other `--json` surface emits,
  # so the telegram plugin's read5diveJson() helper can consume it unchanged.
  if (( as_json )) || (( ${JSON_MODE:-0} )); then
    jq -cn --argjson m "$(models_json)" '{ok:true, data:$m}'
    return 0
  fi

  local fam
  while read -r fam; do
    printf '%-8s %s\n' "$fam" "$(model_latest "$fam")"
  done < <(model_families)
}

# ---------------------------------------------------------------------------
# Per-model reasoning effort (DIVE-4863).
#
# Claude Code >= 2.1.280 applies a user-settings top-level `effortLevel` ONLY to
# a fixed set of models it calls legacy (claude-opus-5, claude-sonnet-5, ...).
# Any newer model (claude-opus-5-5 is the first) ignores it and runs at the
# model's default, medium. The key it honours is
# `modelSettings.<canonical model id>.effortLevel` — what `/effort` writes. So
# every writer sets BOTH keys, and every reader prefers the per-model one.
#
# The per-model schema accepts low|medium|high|xhigh only: "max" is
# session-only in Claude Code, and an unknown value is dropped silently (the
# model then reads its default). So `max` is written per-model as `xhigh`, the
# highest level that persists; the top-level key keeps "max" for the legacy
# models that still read it.
# ---------------------------------------------------------------------------

# model_canonical <model> -> the id Claude Code keys modelSettings by: a
# trailing "[1m]"-style suffix dropped and a family alias resolved. Anything
# else (a full id, a BYO `vendor/model` string, empty) passes through.
model_canonical() {
  local m="${1:-}"
  m="${m%%\[*}"
  resolve_model_alias "$m"
}

# model_effort_ids_json [model] -> JSON array of the ids that get a per-model
# effortLevel: every family's current id — so a later `/model` switch keeps the
# level — plus the seat's own canonical model when it is a claude-* id the
# table does not list (a seat pinned to an older model), plus the seat's bare
# family alias when that is its model. Claude Code resolves a modelSettings key
# through its own alias table (an exact id key wins), so the alias key is what
# carries the level onto the next release before this table knows its id
# (DIVE-6788, read in the 2.1.309 binary).
#
# DIVE-5395: always returns 0 for a list it produced. Every caller reads this as
# `ids=$(model_effort_ids_json …)` under `set -euo pipefail`, so the status of
# the brace group IS the status of the assignment. The group used to end in
# `[[ $own == claude-* ]] && printf`, which is 1 for an empty model or a vendor
# id (`deepseek/…`, `anthropic/claude-…` — what an alias resolves to on an
# OpenRouter account since DIVE-5163), and pipefail carried that 1 out: every
# Mini App hire onto the demo-ai account died right after "persona installed".
model_effort_ids_json() {
  local fam id own raw="${1:-}"
  own=$(model_canonical "$raw")
  {
    while read -r fam; do
      if id=$(model_latest "$fam"); then printf '%s\n' "$id"; fi
    done < <(model_families)
    if [[ "$own" == claude-* ]]; then printf '%s\n' "$own"; fi
    if model_latest "${raw%%\[*}" >/dev/null; then printf '%s\n' "${raw%%\[*}"; fi
  } | jq -R . | jq -sc 'unique'
}

# jq definitions shared by every settings.json effort writer and reader.
#   apply_effort($e; $ids)  set the top-level key and the per-model key of every
#                           id in $ids (overwrites: an explicit set is the truth).
#   heal_effort($ids)       carry the level the seat really ran at (DIVE-11177).
#                           `/effort` writes only the exact id key, so the alias
#                           and top-level keys go stale, and a new release has no
#                           exact key. The alias key in $ids takes the level of
#                           the newest exact id of its family that has one. A
#                           MISSING exact key takes the newest same-or-older id's
#                           level, else the alias key's, else the top-level one.
#                           An existing exact key is never overwritten: that is
#                           what `/effort` chose last. Newest is by version, not
#                           by our table, so a key for a release the table does
#                           not know yet still wins.
#   float_model($fam; $ids; $a)  set .model to the bare family alias and set
#                           the per-model keys in $ids to the level the seat
#                           ran at before the move (DIVE-6788). Overwrites: a
#                           key for the new id was filled by heal_effort from
#                           the top-level value, not chosen on that model.
#   effective_effort($a)    what Claude Code runs: the per-model key for the
#                           seat's model ($a = models_json), else the key under
#                           its bare alias, else top-level.
# shellcheck disable=SC2016
MODEL_EFFORT_JQ='
def _pm_effort: if . == "max" then "xhigh" else . end;
def _ms: if (.modelSettings | type) == "object" then .modelSettings else {} end;
def apply_effort($e; $ids):
  .effortLevel = $e
  | .modelSettings = (reduce $ids[] as $id (_ms;
      .[$id] = ((if (.[$id] | type) == "object" then .[$id] else {} end) + {effortLevel: ($e | _pm_effort)})));
def _set_effort($id; $l):
  .[$id] = ((if (.[$id] | type) == "object" then .[$id] else {} end) + {effortLevel: $l});
def _level: if IN("low", "medium", "high", "xhigh", "max") then _pm_effort else null end;
def _key_level($id): .[$id] | if type == "object" then (.effortLevel | _level) else null end;
def _id_family: ((capture("^claude-(?<f>[a-z]+)-[0-9]") | .f) // null);
def _id_version: [scan("[0-9]+") | select(length < 8) | tonumber];
def _carried($fam; $upto):
  . as $ms
  | [keys[] | select(_id_family == $fam and ($upto == null or _id_version <= $upto))
     | . as $id | {v: _id_version, l: ($ms | _key_level($id))} | select(.l != null)]
  | if length == 0 then null else (max_by(.v) | .l) end;
def heal_effort($ids):
  if (.modelSettings != null) and ((.modelSettings | type) != "object") then .
  else (.effortLevel | _level) as $top
    | _ms as $old
    | (reduce ($ids[] | select(startswith("claude-") | not)) as $fam ($old;
        (_carried($fam; null) // (if .[$fam].effortLevel? != null then null else $top end)) as $l
        | if $l == null or _key_level($fam) == $l then . else _set_effort($fam; $l) end)) as $ms
    | (reduce ($ids[] | select(startswith("claude-"))) as $id ($ms;
        if (.[$id] | type) == "object" and .[$id].effortLevel != null then .
        else ($id | _id_family) as $fam
          | ((if $fam == null then null
              else _carried($fam; $id | _id_version) // _key_level($fam) end) // $top) as $l
          | if $l == null then . else _set_effort($id; $l) end
        end)) as $new
    | if $new == $old then . else .modelSettings = $new end
  end;
def _canon_model($a):
  ((if (.model | type) == "string" then .model else "" end) | sub("\\[[^\\]]*\\]$"; "")) as $s
  | ($a[$s] // $s);
def effective_effort($a):
  _canon_model($a) as $k
  | ((if (.model | type) == "string" then .model else "" end) | sub("\\[[^\\]]*\\]$"; "")) as $s
  | ((_ms[$k] | if type == "object" then .effortLevel else null end)
     // (_ms[$s] | if type == "object" then .effortLevel else null end)
     // .effortLevel // empty);
def float_model($fam; $ids; $a):
  ([effective_effort($a)] | first) as $e
  | .model = $fam
  | if $e == null then .
    else .modelSettings = (reduce $ids[] as $id (_ms;
        .[$id] = ((if (.[$id] | type) == "object" then .[$id] else {} end) + {effortLevel: ($e | _pm_effort)})))
    end;
'
