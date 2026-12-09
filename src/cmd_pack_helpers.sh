# -------- DIVE-9897: a pack seat hires its own helper ----------------------------
#
#   5dive helpers hire <pack> [--as=<name>] [--model=<id|alias>]
#   5dive helpers model <name> <model>
#   5dive helpers list
#   5dive helpers folder        (DIVE-10041: the team folder a helper shares)
#
# A listed pack (Felix) names the helpers it may bring in (Ada, a researcher on
# the cheaper AI). Before this verb a standard seat could not hire at all:
# `agent import` and `hire --from-market` are root, `partner hire` is partner
# boxes only, and `hire-link` needs an owner tap. The owner's yes stays in the
# pack's own words in chat; this verb opens no card.
#
# One sudoers line, `5dive helpers _do *`, reaches the root half. Like the
# DIVE-7143 verbs (cmd_agent_rights.sh):
#   * the caller is derived from SUDO_UID, never from argv;
#   * the packs it may hire come from what ROOT recorded or fetched, never from
#     argv and never from a file in the caller's home: the registry's pack record
#     (written at import) and the caller's pack manifest on the marketplace;
#   * the helper is created at the caller's tier or narrower, never wider;
#   * the helper reports to the caller (agents_org), so the teammate rule passes
#     for `agent _skill_give` and `agent _peek`, and never the other way up;
#   * a helper cannot hire helpers, a seat holds at most HELPER_MAX_PER_SEAT,
#     and the account's plan size is asked of 5dive first;
#   * every outcome, refusals included, is audited root-side.
#
# A pack declares its helpers in manifest.json:
#   "helpers": ["ada"]                          or
#   "helpers": [{"pack": "ada", "model": "sonnet"}]
# The model there is the helper's default on this hire only; the helper pack's
# own default is left alone for everyone else (lodar, 2026-12-03).

HELPER_MAX_PER_SEAT=3
HELPER_MAX_DECLARED=8

_helper_slug_ok() { [[ "$1" =~ ^[a-z0-9][a-z0-9_-]{0,63}$ ]]; }

# _helper_normalize — stdin: a manifest's .helpers value (any JSON); stdout: a
# clean array [{pack, model}] (model "" when unset). Third-party bytes, so an
# entry that is not a plain slug, or a model that is not a plain id, is dropped.
_helper_normalize() {
  jq -c --argjson max "$HELPER_MAX_DECLARED" '
    (if type == "array" then . else [] end)
    | map(if type == "string" then {pack: ., model: ""}
          elif type == "object" then {pack: (.pack // "" | tostring), model: (.model // "" | tostring)}
          else empty end)
    | map(select(.pack | test("^[a-z0-9][a-z0-9_-]{0,63}$")))
    | map(.model |= (if test("^[A-Za-z0-9._:/-]{1,64}$") then . else "" end))
    | unique_by(.pack) | .[:$max]' 2>/dev/null || printf '[]'
}

# _helper_manifest_helpers <manifest.json> — the normalized list a pack file declares.
_helper_manifest_helpers() {
  jq -c '.helpers // []' "$1" 2>/dev/null | _helper_normalize
}

# SEAM: the live manifest of marketplace pack <slug>, or rc 1.
_helper_market_manifest() {
  local slug="$1" idx path tmp
  idx=$(_marketplace_index) || return 1
  path=$(jq -r --arg s "$slug" '.packs[]? | select(.slug == $s) | .path // empty' <<<"$idx" 2>/dev/null | head -1)
  [[ -n "$path" && "$path" != *..* ]] || return 1
  tmp=$(mktemp) || return 1
  if _marketplace_get_required "$(_marketplace_base)/$path/manifest.json" "$tmp"; then
    cat "$tmp"; rm -f "$tmp"
  else
    rm -f "$tmp"; return 1
  fi
}

# _helper_declared <caller> — the helpers <caller>'s pack declares, as the clean
# array. The marketplace's current manifest wins when the caller came from the
# marketplace and it can be read (a pack update that adds a helper reaches seats
# hired before it); otherwise the list recorded when the caller was imported.
_helper_declared() {
  local caller="$1" rec src slug live
  rec=$(registry_read 2>/dev/null | jq -c --arg n "$caller" '.agents[$n].pack // {}' 2>/dev/null) || rec='{}'
  src=$(jq -r '.source // empty' <<<"$rec"); slug=$(jq -r '.slug // empty | strings' <<<"$rec")
  if [[ "$src" == marketplace ]] && _helper_slug_ok "$slug" && live=$(_helper_market_manifest "$slug"); then
    jq -c '.helpers // []' <<<"$live" 2>/dev/null | _helper_normalize
    return 0
  fi
  jq -c '.helpers // []' <<<"$rec" | _helper_normalize
}

# _helper_team_size — the agents the plan counts: every registered agent but
# the box's system seats (5dive-api plan-agent-cap.ts teamCount).
_helper_team_size() {
  registry_read 2>/dev/null | jq -r '[.agents // {} | to_entries[]
    | select(.key != "sysadmin" and ((.value.system // false) | not))] | length' 2>/dev/null || printf '0'
}

# SEAM: ask 5dive whether one more agent fits the account's plan. Sets
# HELPER_CAP_CODE (empty = no answer) and HELPER_CAP_BODY. Box-authed with the
# box identity, which only root reads (DIVE-5690).
_helper_cap_call() {
  local agents="$1" env_file tok out
  HELPER_CAP_CODE=""; HELPER_CAP_BODY=""
  lazy_need _tg_app_env_file _tg_app_api
  env_file=$(_tg_app_env_file)
  [[ -r "$env_file" ]] || return 0
  tok=$(sed -n 's/^CONNECTORD_TOKEN=//p' "$env_file" | head -1)
  [[ -n "$tok" ]] || return 0
  out=$(printf 'header = "authorization: Bearer %s"\n' "$tok" \
    | curl -sS --max-time 20 -K - -w '\n%{http_code}' "$(_tg_app_api)/server/plan-cap?agents=${agents}" 2>/dev/null) || out=""
  HELPER_CAP_CODE="${out##*$'\n'}"; HELPER_CAP_BODY="${out%$'\n'*}"
  [[ "$HELPER_CAP_CODE" =~ ^[0-9]{3}$ ]] || { HELPER_CAP_CODE=""; HELPER_CAP_BODY=""; }
}

# _helper_plan_check <by> <pack> — refuse past the plan's size. Fails OPEN on no
# identity (a self-hosted box has no 5dive plan) and on no answer, exactly as
# 5dive-api's own check does: a paying customer is never blocked on our outage.
_helper_plan_check() {
  local by="$1" pack="$2" n max have
  n=$(_helper_team_size)
  _helper_cap_call "$n"
  case "$HELPER_CAP_CODE" in
    409)
      max=$(jq -r '.maxAgents // empty' <<<"$HELPER_CAP_BODY" 2>/dev/null)
      have=$(jq -r '.agents // empty' <<<"$HELPER_CAP_BODY" 2>/dev/null)
      _rights_refuse "helpers hire" "$E_CONFLICT" "$by" \
        "Not hired: the plan includes ${max:-its} agents and the team has ${have:-$n}. A bigger plan is an upgrade in the app." "pack=$pack" ;;
    403)
      [[ "$(jq -r '.error // empty' <<<"$HELPER_CAP_BODY" 2>/dev/null)" == partner_box ]] \
        && _rights_refuse "helpers hire" "$E_PERMISSION" "$by" \
          "Not hired: on this server new agents come from your provider. Use: 5dive partner hire $pack" "pack=$pack" ;;
  esac
  return 0
}

# _helper_isolation <caller> — the --isolation the helper is created with, or
# empty for import's own choice (which never goes past admin). Never wider than
# the caller; rc 1 for a caller whose tier is not measured.
_helper_isolation() {
  case "$(_rights_tier_rank "$1" 0)" in
    1) printf 'sandboxed' ;;
    2) printf 'standard' ;;
    3|4) printf '' ;;
    *) return 1 ;;
  esac
}

# _helper_model_resolve <type> <model> — a claude family alias as its full id,
# as the create path pins it; anything else as given.
_helper_model_resolve() {
  local type="$1" m="$2" full
  if [[ "$type" == claude ]] && declare -F model_latest >/dev/null && full=$(model_latest "$m"); then
    printf '%s' "$full"
  else
    printf '%s' "$m"
  fi
}

_helper_mine() { # <caller> — names of the helpers <caller> hired
  registry_read 2>/dev/null | jq -r --arg b "$1" '.agents // {} | to_entries[] | select(.value.helperOf == $b) | .key' 2>/dev/null
}

# The import and the record, under the registry lock.
_helper_hire_locked() {
  local by="$1" pack="$2" name="$3" iso="$4" model="$5"
  local -a args=("$pack" "--as=$name")
  [[ -n "$iso" ]] && args+=("--isolation=$iso")
  [[ -n "$model" ]] && args+=("--model=$model")
  ( cmd_import "${args[@]}" ) >&2 \
    || _rights_refuse "helpers hire" "$E_GENERIC" "$by" "Not hired: setting up '$name' from pack '$pack' failed (see the lines above)" "pack=$pack" "as=$name"
  local reg
  reg=$(registry_read)
  jq --arg n "$name" --arg b "$by" --arg p "$pack" --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '.agents[$n].helperOf = $b | .agents[$n].helperPack = $p | .agents[$n].helperSince = $t' <<<"$reg" | registry_write \
    || warn "could not record '$name' as a helper of '$by'"
  cmd_org_set "$name" --manager="$by" >&2 \
    || warn "could not set '$name' to report to '$by' in the org chart"
}

# ---- DIVE-10041: a helper shares the folder of the seat that hired it ----------
# Felix's researcher could not open a file his chronicler wrote: a team import
# gives its members one folder (DIVE-6991), but a helper a seat hires itself
# never went through the import. Now the hire does it, and never wider than the
# seat (the same rule as the tier): the helper joins every team the hiring seat
# is in, reporting to that seat inside it. A seat in no team (a pack imported on
# its own) gets a team of its own family instead: itself and its helpers, key
# pack-<seat>. Never a box-wide folder: a box can host more than one business.
HELPER_FAMILY_PREFIX="pack-"

# The team keys <lead>'s helpers share, one per line: the lead's own teams, else
# its family key.
_helper_team_keys() {
  local lead="$1" teams=""
  declare -F _team_member_teams >/dev/null 2>&1 && teams=$(_team_member_teams "$lead" 2>/dev/null)
  if [[ -n "$teams" ]]; then printf '%s\n' "$teams"; else printf '%s%s\n' "$HELPER_FAMILY_PREFIX" "$lead"; fi
}

# Who is in team <key>, one name per line: a family key is its lead plus the
# lead's helpers; any other key is its recorded members.
_helper_team_members() {
  local key="$1" lead
  if [[ "$key" == "$HELPER_FAMILY_PREFIX"* ]]; then
    lead="${key#"$HELPER_FAMILY_PREFIX"}"
    if [[ "$(registry_read 2>/dev/null | jq -r --arg n "$lead" '.agents[$n] != null' 2>/dev/null)" == true ]]; then
      printf '%s\n' "$lead"; _helper_mine "$lead"
      return 0
    fi
  fi
  db "SELECT agent FROM team_members WHERE team=$(sqlq "$key") ORDER BY rowid;" 2>/dev/null
}

# _helper_share <lead> — give <lead>, every helper it hired and the rest of its
# team(s) the team folder, and name it in each one's instructions. Idempotent:
# a re-run re-grants, so `helpers folder` repairs a helper hired before this.
# Best-effort: a hire never fails on it; prints the folder path(s).
_helper_share() {
  local lead="$1" key h dir m rc=0
  declare -F _team_handoff_ensure >/dev/null 2>&1 || return 1
  local -a keys=() hs=() members=()
  mapfile -t keys < <(_helper_team_keys "$lead")
  mapfile -t hs < <(_helper_mine "$lead")
  for key in "${keys[@]}"; do
    [[ -n "$key" ]] || continue
    if [[ "$key" != "$HELPER_FAMILY_PREFIX"* ]]; then
      for h in "${hs[@]+"${hs[@]}"}"; do
        [[ -n "$h" ]] || continue
        db "INSERT OR IGNORE INTO team_members (team, agent, reports_to) VALUES ($(sqlq "$key"), $(sqlq "$h"), $(sqlq "$lead"));" >/dev/null 2>&1 \
          || warn "could not record '$h' as a member of team '$key'"
      done
    fi
    mapfile -t members < <(_helper_team_members "$key")
    if dir=$(_team_handoff_ensure "$key" "${members[@]+"${members[@]}"}"); then
      for m in "${members[@]+"${members[@]}"}"; do
        [[ -n "$m" ]] && _sp_user_exists "agent-${m}" && { _team_handoff_tell "$key" "$m" "$dir" >&2 || rc=1; }
      done
      printf '%s\n' "$dir"
    else
      warn "could not create team '$key''s shared folder $(_team_handoff_path "$key") — run: 5dive helpers folder"
      rc=1
    fi
  done
  return "$rc"
}

# `helpers folder` — the caller's team folder(s), made and granted now. A helper
# asks for its lead's.
_helper_do_folder() {
  local by="$1" lead dirs
  lead=$(registry_read 2>/dev/null | jq -r --arg n "$by" '.agents[$n].helperOf // $n' 2>/dev/null)
  [[ -n "$lead" ]] || lead="$by"
  dirs=$(_helper_share "$lead") || true
  [[ -n "$dirs" ]] || fail "$E_GENERIC" "no team folder could be made for '$lead' (see the lines above)"
  audit_log "helpers folder" ok 0 -- "by=$by" "lead=$lead"
  ok "Team folder: $(paste -sd' ' <<<"$dirs") (you and your teammates read and write it)" \
     '{lead:$l, folders:($d | split("\n") | map(select(length > 0)))}' --arg l "$lead" --arg d "$dirs"
}

_helper_do_hire() {
  local by="$1"; shift
  local verb="helpers hire" pack="" as="" model="" a
  local usage="usage: 5dive helpers hire <pack> [--as=<name>] [--model=<id|alias>]"
  for a in "$@"; do
    case "$a" in
      --as=*)    as="${a#--as=}" ;;
      --model=*) model="${a#--model=}" ;;
      -*)        fail "$E_USAGE" "$usage (unknown flag '${a:0:40}')" ;;
      *)         [[ -z "$pack" ]] && pack="$a" || fail "$E_USAGE" "$usage (one pack only)" ;;
    esac
  done
  [[ -n "$pack" ]] || fail "$E_USAGE" "$usage"
  _helper_slug_ok "$pack" || fail "$E_VALIDATION" "invalid pack name '${pack:0:40}'"
  local name="${as:-$pack}"
  _rights_name_ok "$name" || fail "$E_VALIDATION" "invalid agent name '${name:0:40}' (lowercase letter start, [a-z0-9-], <=32 chars)"
  [[ -z "$model" ]] || valid_model "$model" || fail "$E_VALIDATION" "invalid --model '${model:0:40}'"

  local reg
  reg=$(registry_read 2>/dev/null) || reg='{}'
  [[ "$(jq -r --arg n "$by" '.agents[$n] != null' <<<"$reg")" == true ]] \
    || _rights_refuse "$verb" "$E_NOT_FOUND" "$by" "Not hired: '$by' is not an agent on this box" "pack=$pack"
  [[ -z "$(jq -r --arg n "$by" '.agents[$n].helperOf // empty' <<<"$reg")" ]] \
    || _rights_refuse "$verb" "$E_PERMISSION" "$by" "Not hired: you are a helper yourself, and a helper does not hire helpers. Ask $(jq -r --arg n "$by" '.agents[$n].helperOf' <<<"$reg")." "pack=$pack"
  local iso
  iso=$(_helper_isolation "$by") \
    || _rights_refuse "$verb" "$E_PERMISSION" "$by" "Not hired: your seat's access level is not measured, so a helper's cannot be set at or below it" "pack=$pack"
  local declared entry dmodel
  declared=$(_helper_declared "$by")
  entry=$(jq -c --arg p "$pack" '.[] | select(.pack == $p)' <<<"$declared" 2>/dev/null | head -1)
  if [[ -z "$entry" ]]; then
    local list lists="it lists none"
    list=$(jq -r 'map(.pack) | join(", ")' <<<"$declared" 2>/dev/null) || list=""
    if [[ -n "$list" ]]; then lists="it lists: $list"; fi
    _rights_refuse "$verb" "$E_PERMISSION" "$by" \
      "Not hired: your pack does not list '$pack' as a helper ($lists). For anyone else, send the owner: 5dive hire-link $pack" "pack=$pack"
  fi
  dmodel=$(jq -r '.model // empty' <<<"$entry")
  [[ -n "$model" ]] || model="$dmodel"
  [[ "$(jq -r --arg n "$name" '.agents[$n] != null' <<<"$reg")" != true ]] \
    || _rights_refuse "$verb" "$E_CONFLICT" "$by" "Not hired: there is already an agent named '$name' (pick another with --as=<name>)" "pack=$pack" "as=$name"
  local mine
  mine=$(_helper_mine "$by" | grep -c .) || mine=0
  (( mine < HELPER_MAX_PER_SEAT )) \
    || _rights_refuse "$verb" "$E_CONFLICT" "$by" "Not hired: you already have $mine helpers, the most one agent may have. Ask the owner to remove one first." "pack=$pack"
  _helper_plan_check "$by" "$pack"

  step "Hiring '$name' from pack '$pack' for $by${model:+ on $model}${iso:+ ($iso)}"
  local rc=0
  with_registry_lock _helper_hire_locked "$by" "$pack" "$name" "$iso" "$model" || rc=$?
  (( rc == 0 )) || exit "$rc"
  # DIVE-10041: the helper gets the team folder now, not on the next team import.
  local folders="" fmsg=""
  folders=$(_helper_share "$by") || true
  [[ -n "$folders" ]] && fmsg=" You share $(paste -sd' ' <<<"$folders") with it: put a file for it there."
  audit_log "$verb" ok 0 -- "by=$by" "pack=$pack" "as=$name" "isolation=${iso:-import}" "model=${model:-pack}"
  ok "'$name' joined your team and reports to you.${fmsg} Give a skill with: 5dive agent skill $name give <skill>" \
     '{name:$n, pack:$p, hiredBy:$b, model:$m, isolation:$i, folders:($f | split("\n") | map(select(length > 0)))}' \
     --arg n "$name" --arg p "$pack" --arg b "$by" --arg m "$model" --arg i "${iso:-import}" --arg f "$folders"
}

_helper_do_model() {
  local by="$1"; shift
  local verb="helpers model"
  [[ $# -eq 2 ]] || fail "$E_USAGE" "usage: 5dive helpers model <name> <model>"
  local name="$1" model="$2"
  _rights_name_ok "$name" || fail "$E_VALIDATION" "invalid agent name '${name:0:40}'"
  valid_model "$model" || fail "$E_VALIDATION" "invalid model '${model:0:40}'"
  local reg of type
  reg=$(registry_read 2>/dev/null) || reg='{}'
  of=$(jq -r --arg n "$name" '.agents[$n].helperOf // empty' <<<"$reg")
  [[ -n "$of" && "$of" == "$by" ]] \
    || _rights_refuse "$verb" "$E_PERMISSION" "$by" "refused: '$name' is not a helper you hired, so its AI is the owner's choice" "target=$name"
  type=$(jq -r --arg n "$name" '.agents[$n].type // empty' <<<"$reg")
  model=$(_helper_model_resolve "$type" "$model")
  ( cmd_config "$name" set "model=$model" ) >&2 \
    || _rights_refuse "$verb" "$E_GENERIC" "$by" "could not switch '$name' to $model" "target=$name"
  audit_log "$verb" ok 0 -- "by=$by" "target=$name" "model=$model"
  ok "'$name' now runs on $model" '{name:$n, model:$m}' --arg n "$name" --arg m "$model"
}

_helper_do_list() {
  local by="$1" declared mine
  declared=$(_helper_declared "$by")
  mine=$(_helper_mine "$by" | jq -R . | jq -sc .)
  if (( ${JSON_MODE:-0} )); then
    ok "" '{declared:$d, hired:$h}' --argjson d "$declared" --argjson h "$mine"
    return 0
  fi
  printf 'Your pack lists: %s\n' "$(jq -r 'if length == 0 then "no helpers" else map(.pack + (if .model != "" then " (" + .model + ")" else "" end)) | join(", ") end' <<<"$declared")"
  printf 'You hired: %s\n' "$(jq -r 'if length == 0 then "none yet" else join(", ") end' <<<"$mine")"
}

# Root half. Reached only as root: through the one sudoers line from a seat
# (the caller from SUDO_UID), or by root itself naming the seat with --by=.
cmd_pack_helpers_do() {
  _gate_is_root || fail "$E_PERMISSION" "helpers _do is a privileged internal primitive (reachable only through its exact NOPASSWD grant). Use: 5dive helpers hire|model|list"
  local sub="${1:-}"; shift || true
  local by="" a
  local -a rest=()
  if [[ -n "${SUDO_UID:-}" && "${SUDO_UID}" != 0 ]]; then
    by=$(_rights_caller) || fail "$E_AUTH_REQUIRED" "helpers: caller uid ${SUDO_UID} is not an agent seat (an admin hires for a seat from a root shell: sudo -i, then 5dive helpers hire <pack> --by=<agent>)"
    for a in "$@"; do [[ "$a" == --by=* ]] && fail "$E_USAGE" "--by is for root only: a seat hires for itself"; rest+=("$a"); done
  else
    for a in "$@"; do
      if [[ "$a" == --by=* ]]; then by="${a#--by=}"; else rest+=("$a"); fi
    done
    [[ -n "$by" ]] || fail "$E_USAGE" "as root, name the hiring agent: 5dive helpers $sub ... --by=<agent>"
    _rights_name_ok "$by" || fail "$E_VALIDATION" "invalid --by '${by:0:40}'"
  fi
  case "$sub" in
    hire)  _helper_do_hire  "$by" "${rest[@]+"${rest[@]}"}" ;;
    model) _helper_do_model "$by" "${rest[@]+"${rest[@]}"}" ;;
    list|ls) _helper_do_list "$by" ;;
    folder) _helper_do_folder "$by" ;;
    *) fail "$E_USAGE" "usage: 5dive helpers hire <pack> [--as=<name>] [--model=<id|alias>] | helpers model <name> <model> | helpers list | helpers folder" ;;
  esac
}

# Public form. Root runs the root half in-process; any other caller crosses the
# one sudoers line.
cmd_pack_helpers() {
  case "${1:-}" in
    hire|model|list|ls|folder) ;;
    ""|-h|--help|help)
      cat <<'EOF'
usage: 5dive helpers hire <pack> [--as=<name>] [--model=<id|alias>]
         hire a helper your own pack lists; it reports to you, at your access level or below
       5dive helpers model <name> <model>
         switch the AI of a helper you hired (e.g. sonnet)
       5dive helpers list
         the helpers your pack lists, and the ones you hired
       5dive helpers folder
         the folder you, your helpers and your team share (made now if missing)
Ask the owner in chat first: the hire adds an agent to their team.
An admin hires for a seat from a root shell (sudo -i) with --by=<agent>;
'sudo 5dive helpers ... --by=' from a login is refused: sudo names you, not a seat.
EOF
      return 0 ;;
    *) fail "$E_USAGE" "unknown helpers command '${1:0:40}' (see: 5dive helpers --help)" ;;
  esac
  if _gate_is_root; then cmd_pack_helpers_do "$@"; return; fi
  local -a j=(); (( ${JSON_MODE:-0} )) && j=(--json)
  exec sudo -n /usr/local/bin/5dive helpers _do "$@" "${j[@]}"
}
