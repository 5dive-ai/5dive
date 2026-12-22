#!/usr/bin/env bash
# model-latest.sh — is every model pin still the newest of ITS OWN family? (DIVE-10882)
#
# Replaces codex-model-latest.sh (DIVE-5503) and claude-model-latest.sh
# (DIVE-6788), which each watched one table and could only open an issue. The
# pins in src/lib/models.sh and src/header.sh stay the box's truth: no box reads
# a catalog at create time. This script is the daily loop's deterministic half
# (.github/workflows/model-latest.yml): no model call, no agent, only curl + jq
# over OpenRouter's public catalog (keyless), and a family rule per pin.
#
# THE RULE. Each pin names a family template with one {v} for the version:
# gpt-{v}-sol, claude-opus-{v}, kimi-k{v}-pro, gemini-{v}-flash. A catalog id is
# in the family only when it is <or-prefix><template> EXACTLY, so gpt-6.3-astra
# is not a newer sol, gpt-6.4-sol-pro and gpt-6.4-sol:batch are not sol, and
# gemini-3.9-flash-lite is not flash. The newest is the highest version (sort -V),
# never the price, never a different family. A version the pin is already past
# is never a bump (no downgrade).
#
# THE PRICE GUARD. A bump is auto only when the catalog prices the new id the
# same as the pin (prompt and completion): `5dive usage` prices tokens at the
# pin's rates, and a seat on a default must not change bill without a person.
# A same-family id at a different price is printed as `held` (a person bumps it).
#
# MODES. `bump` pins are edited by --apply. `report` pins are never edited:
# their id is resolved by a list this catalog is not (openclaw's own static
# catalog, DIVE-2631; DeepSeek's API names, which differ from OpenRouter's;
# the Token-Plan ids of qwen and zai), or they are a cost decision (the
# OpenRouter pins, DIVE-5127; the included Codex model, a billing gate). They
# print `report` when the catalog shows a newer id, for a person to weigh.
#
#   scripts/model-latest.sh [--catalog=<file>] [--apply] [--root=<dir>]
#
# Prints one line per pin: `current <label> <id>`, `bump <label> <old> -> <new>`,
# `held <label> <old> -> <new> (price <a> -> <b>)`, `report <label> <old> -> <new>`,
# or `absent <label> <id>` (the family is not in the catalog). rc 0 = nothing to
# bump; rc 1 = at least one `bump` (applied with --apply: the pin line edited,
# a claude id's predecessor added to model_previous, and the exact old id
# rewritten in tests/*.sh); rc 2 = could not read a pin or the catalog, and
# nothing was edited. --catalog reads a saved catalog JSON (the test seam).
set -uo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
catalog_file="" apply=0
for a in "$@"; do
  case "$a" in
    --catalog=*) catalog_file="${a#--catalog=}" ;;
    --apply) apply=1 ;;
    --root=*) root="${a#--root=}" ;;
    *) echo "usage: $0 [--catalog=<file>] [--apply] [--root=<dir>]" >&2; exit 2 ;;
  esac
done

# label | file | locator | template | catalog prefix | version style | mode
# locator: func:<name> (a one-line `<name>() { printf '%s' "<id>"; }`),
#          case:<func>:<arm> (`<arm>) printf '%s' "<id>" ;;` inside <func>()),
#          assoc:<ARRAY>:<key> (`[<key>]="<id>"` inside `declare -A <ARRAY>=(`).
# version style: dot (6.2) or dash (claude ids: 5-5 in the pin, 5.5 in the catalog).
PINS='
codex-default|src/lib/models.sh|func:codex_model_default|gpt-{v}-sol|openai/|dot|bump
codex-light|src/lib/models.sh|func:codex_model_light|gpt-{v}-luna|openai/|dot|bump
claude-opus|src/lib/models.sh|case:model_latest:opus|claude-opus-{v}|anthropic/|dash|bump
claude-sonnet|src/lib/models.sh|case:model_latest:sonnet|claude-sonnet-{v}|anthropic/|dash|bump
claude-fable|src/lib/models.sh|case:model_latest:fable|claude-fable-{v}|anthropic/|dash|bump
claude-haiku|src/lib/models.sh|case:model_latest:haiku|claude-haiku-{v}|anthropic/|dash|bump
hermes-google|src/header.sh|assoc:HERMES_PROVIDER_MODEL:google|gemini-{v}-flash|google/|dot|bump
hermes-moonshot|src/header.sh|assoc:HERMES_PROVIDER_MODEL:moonshot|kimi-k{v}|moonshotai/|dot|bump
claude-on-moonshot-opus|src/header.sh|assoc:CLAUDE_PROVIDER_OPUS_MODEL:moonshot|kimi-k{v}-pro|moonshotai/|dot|bump
claude-on-moonshot-sonnet|src/header.sh|assoc:CLAUDE_PROVIDER_SONNET_MODEL:moonshot|kimi-k{v}-pro|moonshotai/|dot|bump
claude-on-moonshot-haiku|src/header.sh|assoc:CLAUDE_PROVIDER_HAIKU_MODEL:moonshot|kimi-k{v}|moonshotai/|dot|bump
codex-included|src/lib/models.sh|func:codex_included_model|openai/gpt-{v}-luna||dot|report
openclaw-openai|src/header.sh|assoc:OPENCLAW_PROVIDER_MODEL:openai|openai/gpt-{v}||dot|report
openclaw-google|src/header.sh|assoc:OPENCLAW_PROVIDER_MODEL:google|google/gemini-{v}-flash||dot|report
openclaw-moonshot|src/header.sh|assoc:OPENCLAW_PROVIDER_MODEL:moonshot|moonshot/kimi-k{v}|moonshotai/|strip1|report
openclaw-minimax|src/header.sh|assoc:OPENCLAW_PROVIDER_MODEL:minimax|minimax/MiniMax-M{v}||dot|report
claude-on-deepseek-opus|src/header.sh|assoc:CLAUDE_PROVIDER_OPUS_MODEL:deepseek|deepseek-v{v}-pro|deepseek/|dot|report
claude-on-zai-opus|src/header.sh|assoc:CLAUDE_PROVIDER_OPUS_MODEL:zai|glm-{v}|z-ai/|dot|report
'

# pin_read <file> <locator> -> the pinned id, or rc 1.
pin_read() {
  local f="$1" loc="$2" kind a b
  IFS=: read -r kind a b <<<"$loc"
  case "$kind" in
    func) sed -n "s/^${a}() { printf '%s' \"\\([^\"]*\\)\"; }\$/\\1/p" "$f" | head -1 ;;
    case) awk -v fn="$a" -v arm="$b" '
            $0 ~ "^" fn "\\(\\) \\{" { inf = 1; next }
            inf && /^}/ { exit }
            inf && $0 ~ "^[[:space:]]*" arm "\\)[[:space:]]+printf" {
              if (match($0, /"[^"]*" ;;/)) { print substr($0, RSTART + 1, RLENGTH - 5); exit } }' "$f" ;;
    assoc) awk -v arr="$a" -v key="$b" '
            $0 ~ "^declare -A " arr "=\\(" { ina = 1; next }
            ina && /^\)/ { exit }
            ina && index($0, "  [" key "]=\"") == 1 {
              s = substr($0, length(key) + 7); sub(/".*/, "", s); print s; exit }' "$f" ;;
    *) return 1 ;;
  esac
}

# pin_write <file> <locator> <old> <new> — replace the id on the pin's own line only.
pin_write() {
  local f="$1" loc="$2" old="$3" new="$4" kind a b tmp
  IFS=: read -r kind a b <<<"$loc"
  tmp="$(mktemp)"
  awk -v kind="$kind" -v a="$a" -v b="$b" -v old="\"$old\"" -v new="\"$new\"" '
    function swap() { i = index($0, old); if (i) { $0 = substr($0, 1, i - 1) new substr($0, i + length(old)); done = 1 } }
    !done && kind == "func" && index($0, a "() { printf") == 1 { swap() }
    !done && kind == "case" && $0 ~ "^" a "\\(\\) \\{" { inf = 1 }
    !done && kind == "case" && inf && $0 ~ "^[[:space:]]*" b "\\)[[:space:]]+printf" { swap() }
    !done && kind == "assoc" && $0 ~ "^declare -A " a "=\\(" { ina = 1 }
    !done && kind == "assoc" && ina && index($0, "  [" b "]=\"") == 1 { swap() }
    { print }
    END { exit done ? 0 : 1 }' "$f" >"$tmp" && cat "$tmp" >"$f"
  local rc=$?; rm -f "$tmp"; return "$rc"
}

# previous_add <file> <family> <old-id> — a bumped Claude id goes first in
# model_previous, so `agent _float_models` still knows it was ours.
previous_add() {
  local f="$1" fam="$2" old="$3" tmp
  tmp="$(mktemp)"
  awk -v fam="$fam" -v old="$old" '
    /^model_previous\(\) \{/ { inp = 1 }
    inp && /^}/ { inp = 0 }
    inp && $0 ~ "^[[:space:]]*" fam "\\)[[:space:]]+printf '\''%s\\\\n'\'' " && index($0, " " old " ") == 0 && index($0, " " old " ;;") == 0 {
      sub("printf '\''%s\\\\n'\'' ", "printf '\''%s\\n'\'' " old " ") }
    { print }' "$f" >"$tmp" && cat "$tmp" >"$f"
  rm -f "$tmp"
}

if [[ -n "$catalog_file" ]]; then
  json="$(cat "$catalog_file" 2>/dev/null)" || { echo "cannot read $catalog_file" >&2; exit 2; }
else
  json="$(curl -fsS --max-time 30 https://openrouter.ai/api/v1/models)" \
    || { echo "could not fetch the OpenRouter catalog" >&2; exit 2; }
fi
# "<id> <prompt price> <completion price>" per catalog model.
cat_rows="$(jq -r '.data[]? | "\(.id) \(.pricing.prompt // "?") \(.pricing.completion // "?")"' <<<"$json" 2>/dev/null)"
[[ -n "$cat_rows" ]] || { echo "the catalog lists no models" >&2; exit 2; }

rc=0 found=0
declare -a edits=()
while IFS='|' read -r label file loc tmpl prefix style mode; do
  [[ -n "$label" ]] || continue
  f="$root/$file"
  cur="$(pin_read "$f" "$loc")"
  [[ -n "$cur" ]] || { echo "cannot read pin $label ($loc in $file)" >&2; exit 2; }
  pre="${tmpl%%\{v\}*}" suf="${tmpl#*\{v\}}"
  # The pin's own version, in catalog (dotted) form.
  [[ "$cur" == "$pre"* && "$cur" == *"$suf" ]] \
    || { echo "pin $label '$cur' is not $tmpl" >&2; exit 2; }
  cur_v="${cur#"$pre"}"; cur_v="${cur_v%"$suf"}"
  [[ "$style" == dash ]] && cur_v="${cur_v//-/.}"
  [[ "$cur_v" =~ ^[0-9]+(\.[0-9]+)*$ ]] || { echo "pin $label '$cur' has no version" >&2; exit 2; }
  # Catalog ids are <prefix><template>; strip1 drops the pin's own namespace
  # (openclaw's moonshot/kimi-k2.6 is moonshotai/kimi-k2.6 in the catalog).
  cpre="$pre" csuf="$suf"
  [[ "$style" == strip1 ]] && cpre="${pre#*/}"
  cpre="$prefix$cpre"
  best="$(awk -v p="$cpre" -v s="$csuf" '
      index($1, p) == 1 && length($1) > length(p) + length(s) && substr($1, length($1) - length(s) + 1) == s {
        v = substr($1, length(p) + 1, length($1) - length(p) - length(s))
        if (v ~ /^[0-9]+(\.[0-9]+)*$/) print v }' <<<"$cat_rows" \
    | sort -V | tail -1)"
  if [[ -z "$best" ]]; then echo "absent $label $cur"; continue; fi
  [[ "$mode" == bump ]] && found=$((found + 1))
  top="$(printf '%s\n%s\n' "$cur_v" "$best" | sort -V | tail -1)"
  if [[ "$top" == "$cur_v" ]]; then echo "current $label $cur"; continue; fi
  new_v="$best"; [[ "$style" == dash ]] && new_v="${best//./-}"
  new="$pre$new_v$suf"
  if [[ "$mode" != bump ]]; then echo "report $label $cur -> $new"; continue; fi
  old_price="$(awk -v id="$cpre$cur_v$csuf" '$1 == id { print $2 "/" $3 }' <<<"$cat_rows")"
  new_price="$(awk -v id="$cpre$best$csuf" '$1 == id { print $2 "/" $3 }' <<<"$cat_rows")"
  if [[ -z "$old_price" || "$old_price" != "$new_price" ]]; then
    echo "held $label $cur -> $new (price ${old_price:-unlisted} -> $new_price)"
    continue
  fi
  echo "bump $label $cur -> $new"
  rc=1
  edits+=("$file|$loc|$cur|$new|$label")
done <<<"$PINS"

# A Claude family we do not map at all (claude-mythos is fable's gated twin,
# sold only to verified organisations, DIVE-9984): a person adds a family.
while read -r fam; do
  [[ -n "$fam" ]] || continue
  case "$fam" in opus|sonnet|fable|haiku|mythos) continue ;; esac
  echo "report new-claude-family anthropic/claude-$fam"
done < <(awk '{ print $1 }' <<<"$cat_rows" | sed -n 's#^anthropic/claude-\([a-z][a-z]*\)-[0-9][0-9.]*$#\1#p' | sort -u)
# A catalog in which not one bump family is found is a broken catalog, not
# "everything current".
(( found > 0 )) || { echo "no pinned family is in the catalog" >&2; exit 2; }

(( apply == 1 && rc == 1 )) || exit "$rc"
for e in "${edits[@]}"; do
  IFS='|' read -r file loc old new label <<<"$e"
  pin_write "$root/$file" "$loc" "$old" "$new" || { echo "could not edit $label in $file" >&2; exit 2; }
  case "$label" in claude-*) [[ "$loc" == case:model_latest:* ]] && previous_add "$root/$file" "${loc##*:}" "$old" ;; esac
  # The tests that pin the default by name follow it: only the exact old id,
  # never a longer one (gpt-6.2-sol-pro, claude-opus-5-5-fast), and never a file
  # marked `model-latest: frozen` (this loop's own fixtures, DIVE-11301).
  while IFS= read -r t; do
    [[ -n "$t" ]] || continue
    grep -qF 'model-latest: frozen' "$t" && continue
    OLD="$old" NEW="$new" perl -pi -e 's{(?<![-./\w])\Q$ENV{OLD}\E(?![-.\w])}{$ENV{NEW}}g' "$t"
  done < <(grep -rlF -- "$old" "$root/tests" 2>/dev/null)
done
exit 1
