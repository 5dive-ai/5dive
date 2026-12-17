# ---------------------------------------------------------------------------
# Provider model catalogs: the newest model, read from the provider (DIVE-10882).
#
# Why: every non-Claude default was a literal in this CLI (codex in models.sh,
# moonshot/google/openai/minimax in header.sh), and each one rotted silently
# until a customer's seat 404ed: kimi-k2.5 stayed pinned until Moonshot retired
# it (DIVE-10645), and the codex default sat on gpt-6.2-sol after GPT-6.3 Astra
# shipped. lodar 2026-12-17: «why we still hardcode models».
#
# So a new seat's default is read from a LIVE list, and the literal is only the
# offline fallback. The lists, in the order they are asked:
#   codex     the box's own Codex model list: every codex seat's Codex CLI
#             writes ~/.codex/models_cache.json from OpenAI's catalog for that
#             login, ranked by OpenAI's `priority` (measured on codex 0.178,
#             2026-12-17: gpt-6.3-astra priority 1). The freshest copy wins.
#   moonshot  Moonshot's GET /v1/models, with the seat's own key when the
#             create has one (that list is exactly what the key can run).
#   any       OpenRouter's public catalog (keyless, same vendor ids, with a
#             `created` date): the fallback list for every provider, and the
#             only one for google, minimax and anthropic (their own lists need
#             a key the box may not hold and carry no date).
# A list is cached ~24 h in MODEL_CATALOG_DIR, so a create costs at most one
# fetch a day per list. A failed fetch falls back to the stale cache, then to
# the literal. `MODEL_CATALOG_FIXTURE_DIR=<dir>` replaces every list with
# <dir>/<name>.json (the test seam); FIVEDIVE_MODEL_CATALOG_OFFLINE=1 reads the
# cache only.
#
# Which id is "newest" is a per-provider rule (model_catalog_rule): the
# flagship family's highest version, previews, -mini/-luna/-pro variants,
# `:batch` routes and retired ids (an `upgrade` on a codex entry) skipped; a
# tie on version goes to the later `created`. The rule keeps the family the
# literal had: google stays on Flash, kimi on the k-series.
#
# Deliberately NOT resolved here:
#   deepseek    deepseek-chat IS DeepSeek's own floating alias: their API maps
#               it to the current model, so it already moves with the provider.
#   openrouter  a cost choice for the included AI (DIVE-5127), not "the newest".
#   qwen, zai   their Claude Code endpoints serve Token-Plan ids that no public
#               catalog lists (qwen4-max-preview); nothing to read them from.
#   claude      a seat floats to the bare family alias after first boot
#               (`agent _float_models`, DIVE-6788), and Claude Code resolves the
#               alias against Anthropic's own list: it already follows releases.
#               The BYO `anthropic` pins of hermes/openclaw are resolved here.
# ---------------------------------------------------------------------------

MODEL_CATALOG_DIR="${MODEL_CATALOG_DIR:-/var/lib/5dive/model-catalog}"
MODEL_CATALOG_TTL="${MODEL_CATALOG_TTL:-86400}"
OPENROUTER_MODELS_URL="${OPENROUTER_MODELS_URL:-https://openrouter.ai/api/v1/models}"
MOONSHOT_MODELS_URL="${MOONSHOT_MODELS_URL:-https://api.moonshot.ai/v1/models}"

# _model_catalog_slim -> {data:[{id, created, rank}]} from a catalog on stdin;
# rc 1 when it is not a non-empty list. A codex models_cache.json ({models:[..]})
# keeps only listed, not-retired entries, ranked by OpenAI's priority.
_model_catalog_slim() {
  jq -ce '
    if (.models | type) == "array" then
      {data: [.models[] | select((.visibility // "list") == "list" and (.upgrade == null))
              | {id: .slug, created: 0, rank: (.priority // 999)}]}
    elif (.data | type) == "array" then
      {data: [.data[] | select((.id | type) == "string")
              | {id, created: ((.created // 0) | if type == "number" then . else 0 end), rank: 999}]}
    else error("not a catalog") end
    | select((.data | length) > 0)' 2>/dev/null
}

# _model_catalog_store <file> <json> — best effort: a box (or a non-root
# caller) that cannot write the cache still gets the answer.
_model_catalog_store() {
  local file="$1" body="$2" tmp
  mkdir -p "${file%/*}" 2>/dev/null || return 0
  tmp=$(mktemp -p "${file%/*}" .catalog.XXXXXX 2>/dev/null) || return 0
  if ! { printf '%s\n' "$body" >"$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$file"; }; then
    rm -f "$tmp"
  fi
}

# _model_catalog_get <name> <url> [key] -> a slim catalog on stdout, rc 1 when
# no list could be read. The key rides curl's config on stdin, never argv
# (sudo and ps log argv, DIVE-5805).
_model_catalog_get() {
  local name="$1" url="$2" key="${3:-}" file body="" mtime
  if [[ -n "${MODEL_CATALOG_FIXTURE_DIR:-}" ]]; then
    [[ -r "$MODEL_CATALOG_FIXTURE_DIR/$name.json" ]] || return 1
    _model_catalog_slim <"$MODEL_CATALOG_FIXTURE_DIR/$name.json"; return
  fi
  file="$MODEL_CATALOG_DIR/$name.json"
  if [[ -s "$file" ]]; then
    mtime=$(stat -c %Y "$file" 2>/dev/null) || mtime=0
    if (( $(date +%s) - mtime < MODEL_CATALOG_TTL )) && _model_catalog_slim <"$file"; then return 0; fi
  fi
  if [[ "${FIVEDIVE_MODEL_CATALOG_OFFLINE:-0}" != 1 ]] && command -v curl >/dev/null 2>&1; then
    if [[ -n "$key" ]]; then
      body=$(printf 'header = "Authorization: Bearer %s"\n' "$key" \
        | curl -fsS --max-time 8 -K - "$url" 2>/dev/null | _model_catalog_slim) || body=""
    else
      body=$(curl -fsS --max-time 8 "$url" 2>/dev/null | _model_catalog_slim) || body=""
    fi
    if [[ -n "$body" ]]; then
      _model_catalog_store "$file" "$body"
      printf '%s\n' "$body"; return 0
    fi
  fi
  [[ -s "$file" ]] && _model_catalog_slim <"$file"   # stale beats nothing
}

# _codex_models_cache_file -> the freshest Codex CLI model list on this box
# (any seat's, the claude user's, or an account profile's), by its own
# fetched_at. rc 1 when there is none. Root reads every home; another caller
# reads what it can.
_codex_models_cache_file() {
  local f at best="" best_at=""
  for f in "${AGENT_HOME_ROOT:-/home}"/agent-*/.codex/models_cache.json \
           "${AGENT_HOME_ROOT:-/home}"/claude/.codex/models_cache.json \
           "${AUTH_PROFILES_DIR:-/var/lib/5dive/auth-profiles}"/*/codex/.codex/models_cache.json; do
    [[ -r "$f" ]] || continue
    at=$(jq -r '.fetched_at // ""' "$f" 2>/dev/null) || continue
    [[ -n "$at" ]] || continue
    if [[ -z "$best" || "$at" > "$best_at" ]]; then best="$f"; best_at="$at"; fi
  done
  [[ -n "$best" ]] && printf '%s' "$best"
}

# model_catalog_rule <provider> -> "<include-regex>|<exclude-regex>" over the
# provider's own spelling of an id (no vendor prefix). rc 1 for a provider this
# file does not resolve (see the header for why each one is left out).
model_catalog_rule() {
  case "${1:-}" in
    codex|openai) printf '%s' '^gpt-[0-9]+(\.[0-9]+)?-[a-z]+$|-(luna|mini|nano|pro|preview)$' ;;
    moonshot)     printf '%s' '^kimi-k[0-9]+(\.[0-9]+)?(-pro)?$|preview|turbo|thinking' ;;
    google)       printf '%s' '^gemini-[0-9]+(\.[0-9]+)?-flash$|preview|lite' ;;
    minimax)      printf '%s' '^minimax-m[0-9]+(\.[0-9]+)?$|preview' ;;
    anthropic)    printf '%s' '^claude-sonnet-[0-9]+([.-][0-9]+)?$|preview' ;;
    *) return 1 ;;
  esac
}

# _model_catalog_rank <catalog> <prefix> <rule> -> matching ids, newest first.
# Codex's own list is ordered by OpenAI's rank; a dated list by version, then
# created. A version is compared numerically (6.10 > 6.9).
_model_catalog_rank() {
  local cat="$1" prefix="$2" rule="$3"
  jq -r --arg p "$prefix" --arg inc "${rule%%|*}" --arg exc "${rule#*|}" '
    [.data[] | select(.id | startswith($p))
     | .id |= (.[($p | length):]) | select(.id | test("[:/]") | not)
     | select((.id | ascii_downcase | test($inc)) and ((.id | ascii_downcase | test($exc)) | not))
     | . + {v: (([.id | scan("[0-9]+(?:[.-][0-9]+)?")][0] // "0" | [splits("[.-]") | tonumber]) + [0, 0])[0:2]}]
    | sort_by(.rank, (.v | map(-.)), -.created) | .[].id' <<<"$cat" 2>/dev/null
}

# provider_model_candidates <provider> [key] -> the provider's flagship ids,
# newest first, from the first list that has any; rc 1 when no list did.
provider_model_candidates() {
  local provider="${1:-}" key="${2:-}" rule cat out="" f
  rule=$(model_catalog_rule "$provider") || return 1
  case "$provider" in
    codex|openai)
      if [[ -n "${MODEL_CATALOG_FIXTURE_DIR:-}" ]]; then
        cat=$(_model_catalog_get codex-cache "") || cat=""
      elif f=$(_codex_models_cache_file); then
        cat=$(_model_catalog_slim <"$f") || cat=""
      fi
      [[ -n "${cat:-}" ]] && out=$(_model_catalog_rank "$cat" "" "$rule")
      if [[ -z "$out" ]] && cat=$(_model_catalog_get openrouter "$OPENROUTER_MODELS_URL"); then
        out=$(_model_catalog_rank "$cat" "openai/" "$rule")
      fi ;;
    moonshot)
      if [[ -n "$key" ]] && cat=$(_model_catalog_get "moonshot-$(printf '%s' "$key" | sha256sum | cut -c1-12)" "$MOONSHOT_MODELS_URL" "$key"); then
        out=$(_model_catalog_rank "$cat" "" "$rule")
      fi
      if [[ -z "$out" ]] && cat=$(_model_catalog_get openrouter "$OPENROUTER_MODELS_URL"); then
        out=$(_model_catalog_rank "$cat" "moonshotai/" "$rule")
      fi ;;
    google|minimax|anthropic)
      local vendor="$provider/"
      if cat=$(_model_catalog_get openrouter "$OPENROUTER_MODELS_URL"); then
        out=$(_model_catalog_rank "$cat" "$vendor" "$rule")
        # OpenRouter dots Anthropic's version (claude-sonnet-5.5); Anthropic
        # and both vendor tools spell it with a dash (claude-sonnet-5-5).
        [[ "$provider" == anthropic ]] && out=$(sed -E 's/^(claude-[a-z]+-[0-9]+)\.([0-9]+)$/\1-\2/' <<<"$out")
      fi ;;
  esac
  [[ -n "$out" ]] || return 1
  printf '%s\n' "$out"
}

# provider_model_latest <provider> [key] -> the newest flagship id; rc 1 when
# no list could be read (the caller then keeps its literal fallback).
provider_model_latest() {
  local out
  out=$(provider_model_candidates "$@") || return 1
  printf '%s' "${out%%$'\n'*}"
}

# codex_model_newest -> the model a new codex seat starts on: the newest GPT
# on Codex's own list, else codex_model_default (models.sh, the offline
# fallback and the id `5dive usage` prices).
codex_model_newest() {
  provider_model_latest codex || codex_model_default
}

# byo_runtime_default_model <hermes|openclaw> <canonical> [key] -> the default
# model a BYO hermes/openclaw seat on <canonical> starts on: the provider's
# newest flagship that the runtime can route, else the literal in header.sh.
# openclaw resolves a pin only against its OWN catalog (DIVE-2631: "only the list
# that resolves the pin has authority over it"), so there the newest id the
# provider lists AND openclaw carries wins, matched case-blind and written in
# openclaw's spelling; no openclaw catalog to read keeps the literal. hermes
# sends the id to the provider as-is.
byo_runtime_default_model() {
  local rt="${1:-}" canonical="${2:-}" key="${3:-}" lit="" cands id native ids hit
  case "$rt" in
    hermes)   lit="${HERMES_PROVIDER_MODEL[$canonical]:-}" ;;
    openclaw) lit="${OPENCLAW_PROVIDER_MODEL[$canonical]:-}" ;;
  esac
  # No literal = no default for this provider at all (the operator must pass
  # --model, DIVE-3130); a live list does not invent one.
  [[ -n "$lit" ]] || return 0
  if ! model_catalog_rule "$canonical" >/dev/null || ! cands=$(provider_model_candidates "$canonical" "$key"); then
    printf '%s' "$lit"; return 0
  fi
  if [[ "$rt" == hermes ]]; then
    printf '%s' "${cands%%$'\n'*}"; return 0
  fi
  native="${OPENCLAW_PROVIDER_ID[$canonical]:-$canonical}"
  if declare -F openclaw_catalog_ids >/dev/null && ids=$(openclaw_catalog_ids "$native") && [[ -n "$ids" ]]; then
    while IFS= read -r id; do
      [[ -n "$id" ]] || continue
      hit=$(grep -ixF -- "$native/$id" <<<"$ids" | head -1) || hit=""
      [[ -n "$hit" ]] && { printf '%s' "$hit"; return 0; }
    done <<<"$cands"
  fi
  printf '%s' "$lit"
}

# claude_provider_tier_default <opus|sonnet|haiku> <canonical> [key] -> the
# Claude Code tier map entry a BYO claude seat on <canonical> is written with.
# Moonshot's opus and sonnet tiers take its newest flagship (the Kimi Claude
# Code endpoint serves the same ids as /v1/models); haiku and every other
# provider keep the header.sh literal (see the header above for why).
claude_provider_tier_default() {
  local tier="${1:-}" canonical="${2:-}" key="${3:-}" lit="" id
  case "$tier" in
    opus)   lit="${CLAUDE_PROVIDER_OPUS_MODEL[$canonical]:-}" ;;
    sonnet) lit="${CLAUDE_PROVIDER_SONNET_MODEL[$canonical]:-}" ;;
    haiku)  lit="${CLAUDE_PROVIDER_HAIKU_MODEL[$canonical]:-}" ;;
  esac
  if [[ -n "$lit" && "$canonical" == moonshot && "$tier" != haiku ]] \
     && id=$(provider_model_latest moonshot "$key"); then
    printf '%s' "$id"; return 0
  fi
  printf '%s' "$lit"
}

# codex_model_is_flagship <model> -> rc 0 when <model> is in the codex flagship
# family (gpt-<ver>-<name>, not a -luna/-mini/-pro variant). A legacy seat with
# no recorded model source is treated as DEFAULTED only when it is on one of
# these: a light or premium variant was somebody's choice of price.
codex_model_is_flagship() {
  local m="${1:-}" rule
  rule=$(model_catalog_rule codex)
  m="${m,,}"
  [[ "$m" =~ ${rule%%|*} && ! "$m" =~ ${rule#*|} ]]
}
