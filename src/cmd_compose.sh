# -------- compose (declarative agents via 5dive.yaml) --------
#
# Docker-Compose-style declarative manager. Define your AI team in a
# 5dive.yaml file and bring it up/down with one command. Re-running `5dive
# up` is idempotent — existing agents are left alone, missing ones are
# created. Drift between spec and live state is logged but not auto-applied;
# tear down + bring up to recreate.
#
# Schema (v1):
#   version: "1"
#   agents:
#     <name>:
#       type:           claude|codex|hermes|openclaw|opencode  (required)
#       channels:       none|telegram|discord                          (default none)
#       telegram_token: "<bot-token>"      # required if channels=telegram
#       discord_token:  "<bot-token>"      # required if channels=discord
#       workdir:        ./relative/or/absolute/path
#       skills:         [skill1, skill2]   # bare ids or owner/repo:id
#       no_skills:      true               # opt out of inherited skills
#       defer_auth:     true               # create without auth gate
#       isolation:      admin|standard|sandboxed
#       can_push:       true|false         # DIVE-6543: who may push. Once ANY seat
#                                          # declares it, every seat that does not
#                                          # is false: no push grant, and a standard
#                                          # seat (an admin seat's sudo reaches push)
#       auth_profile:   <named-account>
#       provider:       <byo-id>           # hermes/openclaw (any), claude (anthropic-skin: deepseek moonshot openrouter qwen zai)
#       api_key:        "<key>"            # paired with provider; claude also needs auth_profile
#       pack:           <slug>             # import a character pack instead of a
#                                          # bare create — supplies persona+skills
#                                          # +model/effort (5dive agent import)
#       email_inbound:  open               # DIVE-11539: strangers' mail reaches this seat
#                                          # without the owner's Allow (a hotel's guests)
#       email_notices:  [booking.com]      # DIVE-11539: sites whose notices by email reach
#                                          # this seat at once
#       prefer_type:    codex|claude       # DIVE-7080: the harness this seat runs on
#                                          # WHEN the box has a sign-in for it (Pixel
#                                          # makes pictures only on Codex). No sign-in:
#                                          # the seat keeps its type, the summary names
#                                          # the step. A roster --type= wins over it
#       prefer_why:     "real pictures"    # DIVE-7080: what that harness gets the owner,
#                                          # said in the summary's step line
#       pack_url:       https://…          # DIVE-6088: where THIS seat's pack is
#                                          # fetched from (a signed link 5dive-api
#                                          # mints for a partner's private pack);
#                                          # needs pack:, which stays the persona
#       pack_file:      packs/<name>.tar.gz # DIVE-9107: this seat's pack as a file
#                                          # next to the yaml (a `team export`
#                                          # bundle); relative, never leaves the
#                                          # yaml's folder
#       loops:                             # DIVE-4022 — recurring work this role owns
#         - id: weekly-brief               #   stable key (a-z0-9-), the reconcile key
#           title: "Ship the weekly brief" #   the recurring task's title
#           cron: "0 9 * * 1"              #   5-field cron cadence
#           prompt: |                      #   optional brief, folded into the body
#             ...
#           ceiling: 200000                #   optional advisory tokens/run
#         - pack: ci-analyst               #   OR a marketplace loop pack, installed
#           cron: "0 */4 * * *"            #   via `5dive loop install` (cron optional)
#
# Env vars: any "${VAR}" in a string value is expanded from the process env.
# Missing/empty vars fail loudly so a misconfigured shell can't silently
# create agents with literal "${...}" strings as bot tokens — EXCEPT in the
# optional credential fields telegram_token/discord_token, where an unset var
# drops the field and lands the agent channel-less (DIVE-3994). See the
# expansion block in _compose_parse for why.

# Default file: 5dive.yaml then 5dive.yml in cwd. Returns non-zero if neither.
_compose_default_file() {
  if   [[ -f 5dive.yaml ]]; then printf '%s' 5dive.yaml
  elif [[ -f 5dive.yml  ]]; then printf '%s' 5dive.yml
  else return 1
  fi
}

# YAML → JSON via python3 + PyYAML, with strict ${VAR} env expansion.
#
# v1 just normalised the agents map. v2 additionally:
#   - merges a top-level defaults{} into every agent (agent-level keys win),
#   - validates reports_to (targets must resolve to agent names, no self-edge,
#     no cycles) and the instructions / instructions_file XOR,
#   - warns (does not fail) on unknown per-agent keys for forward-compat.
# Output JSON keeps the same {..., agents:{<name>:{merged spec}}} shape so the
# v1 create path is untouched; team{}/defaults{}/version pass through for export.
_compose_parse() {
  local file=""
  # DIVE-12087: read with the access of the account that named it, as is every file
  # the spec names in turn.
  _own_rights_take file "$1" || { printf 'error: cannot open %s\n' "$1" >&2; return 4; }
  python3 -I - "$file" <<'PY'
import yaml, json, sys, os, re
try:
    with open(sys.argv[1]) as f:
        data = yaml.safe_load(f)
except yaml.YAMLError as e:
    print(f"error: yaml parse failed: {e}", file=sys.stderr); sys.exit(3)
except OSError as e:
    print(f"error: cannot open {sys.argv[1]}: {e}", file=sys.stderr); sys.exit(4)
if not isinstance(data, dict) or "agents" not in data or not isinstance(data["agents"], dict):
    print("error: spec must have a top-level 'agents:' map", file=sys.stderr); sys.exit(3)

defaults = data.get("defaults") or {}
if not isinstance(defaults, dict):
    print("error: 'defaults:' must be a map", file=sys.stderr); sys.exit(3)

# Marketplace teams may declare the one capability whose absence changes their
# operating mode. This is data, not an arbitrary preflight command supplied by
# the template: the CLI owns the exact probe (`5dive browser --help`).
team = data.get("team") or {}
if not isinstance(team, dict):
    print("error: 'team:' must be a map", file=sys.stderr); sys.exit(3)
caps = team.get("capabilities") or {}
if not isinstance(caps, dict):
    print("error: 'team.capabilities:' must be a map", file=sys.stderr); sys.exit(3)
browser_cap = caps.get("browser")
if browser_cap not in (None, "optional"):
    print("error: 'team.capabilities.browser' must be 'optional'", file=sys.stderr); sys.exit(3)

# Known per-agent keys (v1 + v2). Unknown → warn, not fail (forward-compat).
KNOWN = {
    "type","channels","telegram_token","discord_token","workdir","skills",
    "no_skills","defer_auth","isolation","auth_profile","provider","api_key","base_url",
    "role","instructions","instructions_file","model","effort","reports_to","goals",
    "loops", # DIVE-4022: recurring work this role owns. Same object `5dive loop
             # install` creates (a kind='recurring' task template), declared from
             # the spec instead of fetched from the marketplace registry.
    "pack",  # DIVE-536: import a character pack (5dive agent import <slug>) instead
             # of a bare create — the pack supplies persona+skills+model/effort.
    "pack_url", # DIVE-6088: the seat's pack by link (agent import --from-url), for
             # a partner's private pack. `pack:` still names the persona.
    "pack_file", # DIVE-9107: the seat's pack as a file beside the yaml (a team
             # export bundle). `pack:` is optional: a custom agent has none.
    "can_push", # DIVE-6543: the push grant is the seat's, not the box's.
    "email_inbound", "email_notices", # DIVE-11539: whose mail reaches the seat unasked.
    "prefer_type", # DIVE-7080: the harness a seat takes when the box can sign it in.
    "prefer_why",  # DIVE-7080: what that harness gets the owner, in their words.
}
if "pack_url" in defaults:
    print("error: 'pack_url' is one seat's pack link — it cannot be a default", file=sys.stderr); sys.exit(3)
if "email_inbound" in defaults or "email_notices" in defaults:
    print("error: 'email_inbound' and 'email_notices' are one seat's: they cannot be a default", file=sys.stderr); sys.exit(3)
if "pack_file" in defaults:
    print("error: 'pack_file' is one seat's pack — it cannot be a default", file=sys.stderr); sys.exit(3)

agents = data["agents"]
# Merge defaults under each agent (agent keys win). None spec → empty map.
merged = {}
for name, spec in agents.items():
    spec = spec or {}
    if not isinstance(spec, dict):
        print(f"error: agent '{name}' must be a map", file=sys.stderr); sys.exit(3)
    m = dict(defaults); m.update(spec)
    # DIVE-7236: a tier the seat got only from `defaults:` is the template's
    # team-wide tier, not this seat's — the lead-is-admin rule may override it.
    if "isolation" in defaults and "isolation" not in spec:
        m["isolation_default"] = True
    merged[name] = m
    if m.get("instructions") and m.get("instructions_file"):
        print(f"error: agent '{name}': instructions and instructions_file are mutually exclusive", file=sys.stderr); sys.exit(3)
    for k in spec:
        if k not in KNOWN:
            print(f"warning: agent '{name}': unknown key '{k}' (ignored)", file=sys.stderr)
    # DIVE-11539: one seat's job, never a team-wide default: it lets strangers write to it.
    if m.get("email_inbound") not in (None, "open"):
        print(f"error: agent '{name}': email_inbound must be 'open'", file=sys.stderr); sys.exit(3)
    en = m.get("email_notices")
    if en is not None and not (isinstance(en, list) and en and all(isinstance(d, str) and re.fullmatch(r"([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}", d) for d in en)):
        print(f"error: agent '{name}': email_notices must be a list of sites, like [booking.com]", file=sys.stderr); sys.exit(3)
    pt = m.get("prefer_type")
    if pt is not None and pt not in ("claude", "codex"):
        print(f"error: agent '{name}': prefer_type must be claude or codex", file=sys.stderr); sys.exit(3)
    if m.get("prefer_why") is not None and (pt is None or not isinstance(m["prefer_why"], str)):
        print(f"error: agent '{name}': prefer_why is a line of text and needs prefer_type", file=sys.stderr); sys.exit(3)
    pu = m.get("pack_url")
    if pu is not None:
        if not m.get("pack"):
            print(f"error: agent '{name}': pack_url needs pack: (the persona it imports)", file=sys.stderr); sys.exit(3)
        if not isinstance(pu, str) or not re.fullmatch(r"https://\S+", pu):
            print(f"error: agent '{name}': pack_url must be an https link", file=sys.stderr); sys.exit(3)
    pf = m.get("pack_file")
    if pf is not None:
        # DIVE-9107: a bundle is untrusted input. The file sits inside the
        # unpacked bundle, so the path may not climb out of it or be absolute.
        if (not isinstance(pf, str) or pf.startswith("/") or "\\" in pf
                or any(part in ("", "..") for part in pf.split("/"))
                or not re.search(r"\.(tar\.gz|tgz)$", pf)):
            print(f"error: agent '{name}': pack_file must be a relative path to a .tar.gz inside the team's folder", file=sys.stderr); sys.exit(3)
        if pu is not None:
            print(f"error: agent '{name}': pack_file and pack_url both name the pack — keep one", file=sys.stderr); sys.exit(3)
data["agents"] = merged

# DIVE-6543: push is per seat. A team that names its pushers means everyone
# else is not one — a grader that can push is not separated from the maker by
# its role text. An admin seat reaches push through its sudo, so a non-pusher
# is pinned standard, and an explicit admin non-pusher is a contradiction.
if any("can_push" in m for m in merged.values()):
    for name, m in merged.items():
        cp = m.get("can_push", False)
        if not isinstance(cp, bool):
            print(f"error: agent '{name}': can_push must be true or false", file=sys.stderr); sys.exit(3)
        m["can_push"] = cp
        if not cp and m.get("isolation") == "admin":
            print(f"error: agent '{name}': can_push: false needs a standard or sandboxed seat — an admin seat can push through its sudo", file=sys.stderr); sys.exit(3)

# reports_to: normalise to a list, validate targets resolve + no self-edge.
names = set(merged)
edges = {}
def rt_list(v):
    if v is None or v == "": return []
    return v if isinstance(v, list) else [v]
for name, m in merged.items():
    mgrs = rt_list(m.get("reports_to"))
    for mgr in mgrs:
        if mgr not in names:
            print(f"error: agent '{name}': reports_to '{mgr}' is not a declared agent", file=sys.stderr); sys.exit(3)
        if mgr == name:
            print(f"error: agent '{name}': cannot report to itself", file=sys.stderr); sys.exit(3)
    edges[name] = mgrs
# Reject cycles in the reporting graph (DFS, colour-marking).
WHITE, GREY, BLACK = 0, 1, 2
colour = {n: WHITE for n in names}
def visit(n, stack):
    colour[n] = GREY
    for mgr in edges.get(n, []):
        if colour[mgr] == GREY:
            cyc = " -> ".join(stack + [n, mgr])
            print(f"error: reporting cycle detected: {cyc}", file=sys.stderr); sys.exit(3)
        if colour[mgr] == WHITE:
            visit(mgr, stack + [n])
    colour[n] = BLACK
for n in names:
    if colour[n] == WHITE:
        visit(n, [])

# ---- loops: validation (DIVE-4022) ---------------------------------------
# A `loops:` entry declares recurring work the role OWNS. Ownership is per-agent
# because that is how `5dive loop install --onto=<agent>` already models it — no
# second ownership model is introduced here.
#
# Two forms, and exactly one of them per entry:
#   pack:  <slug>        -> installed via `5dive loop install <slug> --onto=<name>`,
#                           which owns the registry fetch, the skill attach and the
#                           recurring job. cron/ceiling optional overrides.
#   id+title+cron        -> a recurring task template created directly, i.e. the
#                           SAME object the pack path ends up creating.
# Validated here (fail loudly at parse) rather than at provision time, because a
# typo'd cadence discovered halfway through a roster leaves a half-provisioned
# company — the same reason --type is validated before ensure_state.
loop_id_re = re.compile(r"^[a-z0-9][a-z0-9-]{0,63}$")
def cron_ok(expr):
    f = str(expr).split()
    return len(f) == 5 and all(re.fullmatch(r"[0-9*,/-]+", x) for x in f)

for name, m in merged.items():
    loops = m.get("loops")
    if loops is None or loops == "":
        m.pop("loops", None)
        continue
    if not isinstance(loops, list):
        print(f"error: agent '{name}': 'loops:' must be a list", file=sys.stderr); sys.exit(3)
    seen = set()
    for i, L in enumerate(loops):
        where = f"agent '{name}' loop #{i+1}"
        if not isinstance(L, dict):
            print(f"error: {where}: each loop must be a map", file=sys.stderr); sys.exit(3)
        for k in L:
            if k not in ("id", "title", "cron", "prompt", "ceiling", "pack"):
                print(f"warning: {where}: unknown loop key '{k}' (ignored)", file=sys.stderr)
        pack, lid = L.get("pack"), L.get("id")
        if pack and (L.get("title") or L.get("prompt")):
            print(f"error: {where}: 'pack:' supplies its own job title and prompt — remove title/prompt", file=sys.stderr); sys.exit(3)
        key = pack or lid
        if not key:
            print(f"error: {where}: needs either 'pack: <slug>' or 'id: <key>' + 'title:' + 'cron:'", file=sys.stderr); sys.exit(3)
        if not loop_id_re.match(str(key)):
            print(f"error: {where}: bad {'pack' if pack else 'id'} '{key}' (a-z 0-9 - only)", file=sys.stderr); sys.exit(3)
        if key in seen:
            print(f"error: {where}: duplicate loop key '{key}' on this agent", file=sys.stderr); sys.exit(3)
        seen.add(key)
        if not pack:
            if not L.get("title"):
                print(f"error: {where}: an inline loop needs 'title:'", file=sys.stderr); sys.exit(3)
            if not L.get("cron"):
                print(f"error: {where}: an inline loop needs 'cron:' (5-field, e.g. \"0 9 * * 1\")", file=sys.stderr); sys.exit(3)
        # A pack carries its own cadence, so cron is optional there; when either
        # form DOES name one it must be a real 5-field expression.
        if L.get("cron") is not None and not cron_ok(L["cron"]):
            print(f"error: {where}: bad cron '{L['cron']}' (need 5 fields of [0-9*,/-], e.g. \"0 9 * * 1\")", file=sys.stderr); sys.exit(3)
        if L.get("ceiling") is not None and not re.fullmatch(r"[1-9][0-9]*", str(L["ceiling"])):
            print(f"error: {where}: ceiling must be a positive integer (tokens)", file=sys.stderr); sys.exit(3)

# ---- env expansion (DIVE-3994) -------------------------------------------
# Any "${VAR}" in a string value is expanded from the process env, and an unset
# one is a HARD error — a misconfigured shell must not create an agent whose bot
# token is the literal string "${...}".
#
# ONE class of field is exempt: the OPTIONAL credential fields below. A bot
# token is the one value a browser-driven `team import` cannot supply (there is
# no shell to export it in), and dying on the first unset one is what made the
# whole roster unreachable from the dashboard. There, an unset var drops the
# FIELD, and drops that agent's `channels` to `none` when the dropped token was
# the one wiring that channel — so the agent is created CHANNEL-LESS rather than
# half-wired with a channel it has no credential for. The rule is keyed on the
# FIELD, never on a var name, so it holds for any spec, not just our templates.
env_re = re.compile(r"\$\{([A-Z_][A-Z0-9_]*)\}")
OPTIONAL_CRED_FIELDS = {"telegram_token": "telegram", "discord_token": "discord"}

class _UnsetVar(Exception):
    def __init__(self, var): self.var = var

def expand(v, optional=False):
    if isinstance(v, str):
        def sub(m):
            k = m.group(1)
            if k not in os.environ or os.environ[k] == "":
                if optional:
                    raise _UnsetVar(k)
                print(f"error: env var '{k}' referenced in spec is unset", file=sys.stderr)
                sys.exit(3)
            return os.environ[k]
        return env_re.sub(sub, v)
    if isinstance(v, dict): return {k: expand(x, optional) for k, x in v.items()}
    if isinstance(v, list): return [expand(x, optional) for x in v]
    return v

def drop_channel(spec, chan):
    """Remove ONE channel from `channels`, which is a comma LIST.

    `channels` is passed straight through to `agent create --channels=`, which
    accepts `<none|telegram|discord|dashboard|buzz[,ch...]>`. Matching it as a
    single value left `telegram,dashboard` untouched when the telegram token was
    dropped — the agent was created with a channel it has no credential for,
    which is the exact half-wired state this change exists to prevent, and it
    was silent because nothing was appended to the report either. Returns True
    when this agent actually had that channel, so only a real drop is reported.
    """
    parts = [c.strip() for c in str(spec.get("channels") or "").split(",")]
    parts = [c for c in parts if c]
    kept = [c for c in parts if c.lower() != chan]
    if len(kept) == len(parts): return False
    spec["channels"] = ",".join(kept) if kept else "none"
    return True

def drop_unset_creds(spec, name, dropped):
    """Expand only the optional credential fields; drop what is unset."""
    if not isinstance(spec, dict): return
    for field, chan in OPTIONAL_CRED_FIELDS.items():
        if field not in spec: continue
        try:
            spec[field] = expand(spec[field], optional=True)
        except _UnsetVar as u:
            del spec[field]
            if drop_channel(spec, chan) and name is not None:
                dropped.append({"agent": name, "channel": chan, "var": u.var})

dropped = []
for _name, _m in data["agents"].items():
    drop_unset_creds(_m, _name, dropped)
# `defaults:` was merged into every agent above, but it is ALSO carried through
# verbatim for `5dive export`, so its own raw "${...}" would still hard-fail the
# whole-document walk below. Same rule; there is no agent to name.
drop_unset_creds(data.get("defaults"), None, dropped)

out = expand(data)
# Consumed by cmd_compose_up to print ONE summary line. Emitted as data rather
# than printed here because _compose_parse is also called by `ps` and `export`,
# where a warning about a channel nobody is creating is noise.
out["channels_dropped"] = dropped
print(json.dumps(out))
PY
}

# Resolve a workdir field. Relative paths are resolved against the directory
# containing the spec file (Docker-Compose convention). realpath -m so the
# target need not exist yet.
_compose_resolve_path() {
  local p="$1" spec_dir="$2"
  [[ "$p" = /* ]] && { printf '%s' "$p"; return; }
  realpath -m "${spec_dir}/${p}"
}

# Build argv for `5dive agent create <name> ...` from a parsed agent spec.
# Echoed one arg per line so the caller can mapfile-slurp into an array
# (handles spaces/quotes in values cleanly).
_compose_create_args() {
  local spec="$1" name="$2" spec_dir="$3"
  printf '%s\n' "$name"
  local type channels tg_token dc_token workdir profile isolation provider api_key base_url
  type=$(jq      -r '.type             // empty' <<<"$spec")
  channels=$(jq  -r '.channels         // empty' <<<"$spec")
  tg_token=$(jq  -r '.telegram_token   // empty' <<<"$spec")
  dc_token=$(jq  -r '.discord_token    // empty' <<<"$spec")
  workdir=$(jq   -r '.workdir          // empty' <<<"$spec")
  profile=$(jq   -r '.auth_profile     // empty' <<<"$spec")
  isolation=$(_compose_seat_isolation "$spec")
  provider=$(jq  -r '.provider         // empty' <<<"$spec")
  api_key=$(jq   -r '.api_key          // empty' <<<"$spec")
  base_url=$(jq  -r '.base_url         // empty' <<<"$spec")
  local no_skills defer_auth
  no_skills=$(jq  -r '.no_skills  // false' <<<"$spec")
  defer_auth=$(jq -r '.defer_auth // false' <<<"$spec")

  printf '%s\n' "--type=${type}"
  [[ -n "$channels"  ]] && printf '%s\n' "--channels=${channels}"
  [[ -n "$tg_token"  ]] && printf '%s\n' "--telegram-token=${tg_token}"
  [[ -n "$dc_token"  ]] && printf '%s\n' "--discord-token=${dc_token}"
  if [[ -n "$workdir" ]]; then
    local wd_abs
    wd_abs=$(_compose_resolve_path "$workdir" "$spec_dir")
    printf '%s\n' "--workdir=${wd_abs}"
  fi
  [[ -n "$profile"   ]] && printf '%s\n' "--auth-profile=${profile}"
  [[ -n "$isolation" ]] && printf '%s\n' "--isolation=${isolation}"
  _compose_push_args "$spec" "$isolation"
  # DIVE-11539: whose mail reaches the seat unasked (the same two lines in both builders).
  jq -r '(if .email_inbound == "open" then "--email-inbound=open" else empty end),
         (if ((.email_notices // []) | length) > 0 then "--email-notices=" + (.email_notices | join(",")) else empty end)' <<<"$spec"
  _compose_role_tier "$spec" "$isolation"
  [[ -n "$provider"  ]] && printf '%s\n' "--provider=${provider}"
  [[ -n "$api_key"   ]] && printf '%s\n' "--api-key=${api_key}"
  # DIVE-9623: a codex seat's effort rides create's seed, written on its first
  # start. The post-create `config set effort=` in _compose_wire_role needs a
  # config.toml the seat may not have written yet, so it is skipped there.
  if [[ "$type" == codex ]]; then
    local _ceff; _ceff=$(jq -r '.effort // empty' <<<"$spec")
    [[ -n "$_ceff" ]] && printf '%s\n' "--effort=${_ceff}"
  fi
  # DIVE-2757: a self-hosted endpoint has no catalog row, so `agent create`
  # requires --model in the SAME call — it cannot be left to the post-create
  # `agent config set model=` that _compose_wire_role does for every other
  # agent, because create refuses before that ever runs. Emitted only on the
  # base_url path so no existing spec changes behaviour.
  if [[ -n "$base_url" ]]; then
    printf '%s\n' "--base-url=${base_url}"
    local _cmodel
    _cmodel=$(jq -r '.model // empty' <<<"$spec")
    [[ -n "$_cmodel" ]] && printf '%s\n' "--model=${_cmodel}"
  fi

  # Skills: comma-join the array. --no-skills wins (cmd_create's parser
  # treats them as mutually exclusive at the call site).
  local skills_csv
  skills_csv=$(jq -r 'if (.skills // []) | length == 0 then "" else (.skills | join(",")) end' <<<"$spec")
  if [[ "$no_skills" == "true" ]]; then
    printf '%s\n' "--no-skills"
  elif [[ -n "$skills_csv" ]]; then
    printf '%s\n' "--with-skills=${skills_csv}"
  fi
  [[ "$defer_auth" == "true" ]] && printf '%s\n' "--defer-auth"
}

# DIVE-6543: the push half of a seat's argv, shared by create and import.
# `can_push: true` is the delegated-push grant; `false` (set by the parser on
# every seat of a team that names its pushers) pins the seat's tier — standard
# unless the spec chose one (the parser refuses admin) — so neither a box's
# admin default nor a pack's manifest hands a non-pusher the sudo that reaches
# push. Absent: nothing, as before.
# <emitted>: the --isolation the caller already printed; <pin>: the tier to pin.
_compose_push_args() {
  local spec="$1" emitted="${2:-}" pin="${3:-}" cp
  cp=$(jq -r 'if has("can_push") then (.can_push|tostring) else "" end' <<<"$spec")
  case "$cp" in
    true)  printf '%s\n' "--can-push" ;;
    false) [[ -n "$emitted" ]] || printf '%s\n' "--isolation=${pin:-standard}" ;;
  esac
}

# DIVE-6900: a pack seat's `skills:` go ON TOP of the pack's own. The import
# above forwards none of them (the pack path pins `--with-skills=` so the pack's
# set stays exact), so before this an extra a template named on a pack seat was
# never even attempted: content-studio's dude/deep-research landed DEGRADED on
# every hire. Same resolution as `agent create --with-skills`: a bare id is
# <org>/skills, `owner/repo:id` names its repo. Best-effort like that path too —
# a failed install leaves the agent up, and the degraded block names it.
_compose_pack_extra_skills() {
  local spec="$1" name="$2" self="$3" entry pair src sk have
  [[ "$(jq -r '.no_skills // false' <<<"$spec")" == "true" ]] && return 0
  gh_org >/dev/null 2>&1 || true   # resolve once here, not once per $(parse_skill_spec)
  have=$(_skill_list_json "$name" 2>/dev/null | jq -r '.[].name' 2>/dev/null || true)
  while IFS= read -r entry; do
    [[ -n "$entry" ]] || continue
    pair=$(parse_skill_spec "$entry"); src="${pair% *}"; sk="${pair#* }"
    grep -qxF -- "$sk" <<<"$have" && continue
    if ! valid_skill_source "$src" || ! valid_skill_id "$sk"; then
      warn "[$name] skill '$entry' is not a valid id or owner/repo:id — skipped"
      continue
    fi
    bash "$self" agent skill "$name" add --source="$src" --skill="$sk" >/dev/null \
      || warn "[$name] skill '$sk' from '$src' did not install — the agent is up; the summary below names the retry"
  done < <(jq -r '(.skills // [])[]' <<<"$spec" 2>/dev/null)
}

# DIVE-6900: the retry the degraded block prints. `agent skill add` refuses
# without --source, so the hint carries the source the spec entry resolved to.
_compose_skill_hint() {
  printf 'sudo 5dive agent skill %s add --source=%s --skill=%s\n' "$1" "$3" "$2"
}

# DIVE-536: build argv for `5dive agent import <pack> --as=<name> ...` when an
# agent spec carries `pack:`. The pack manifest supplies type/persona/skills/
# model/effort; here we only thread the runtime wiring (channels/auth/workdir).
# Echoed one arg per line for mapfile-slurp, same contract as _compose_create_args.
_compose_import_args() {
  local spec="$1" name="$2" pack="$3" spec_dir="$4" type_override="${5:-}"
  # DIVE-6088: a seat with a pack link imports from it, as a single partner hire
  # does; `pack:` (the persona) is what adoption and pack-sync key on, and the
  # import records that same slug off the link's <slug>.tar.gz.
  local pack_url pack_file
  pack_url=$(jq -r '.pack_url // empty' <<<"$spec")
  pack_file=$(jq -r '.pack_file // empty' <<<"$spec")
  if [[ -n "$pack_url" ]]; then
    printf '%s\n' "--from-url=${pack_url}"
  elif [[ -n "$pack_file" ]]; then
    # DIVE-9107: a team bundle's pack, a file beside the yaml.
    printf '%s\n' "$(_compose_resolve_path "$pack_file" "$spec_dir")"
  else
    printf '%s\n' "$pack"
  fi
  printf '%s\n' "--as=${name}"
  # DIVE-3998: a pack normally supplies its own harness, so `type:` is NOT
  # forwarded here — that is today's behaviour and it stays. `--type=` on
  # `up`/`team import` is the one exception: an explicit roster-wide override
  # must reach the pack path too, or `--type=codex` would create the plain
  # agents as codex and the pack agents as whatever the pack was packed as.
  if [[ -n "$type_override" ]]; then
    printf '%s\n' "--type=${type_override}"
  # DIVE-7080: ...and a seat _compose_apply_prefer_type moved to the harness it
  # prefers. Only that seat: an inherited `type:` still never reaches a pack.
  elif [[ "$(jq -r '.prefer_applied // false' <<<"$spec")" == "true" ]]; then
    printf '%s\n' "--type=$(jq -r '.type' <<<"$spec")"
  fi
  local channels tg_token dc_token profile workdir
  channels=$(jq -r '.channels       // empty' <<<"$spec")
  tg_token=$(jq -r '.telegram_token // empty' <<<"$spec")
  dc_token=$(jq -r '.discord_token  // empty' <<<"$spec")
  profile=$(jq  -r '.auth_profile   // empty' <<<"$spec")
  workdir=$(jq  -r '.workdir        // empty' <<<"$spec")
  [[ -n "$channels" ]] && printf '%s\n' "--channels=${channels}"
  [[ -n "$tg_token" ]] && printf '%s\n' "--telegram-token=${tg_token}"
  [[ -n "$dc_token" ]] && printf '%s\n' "--discord-token=${dc_token}"
  [[ -n "$profile"  ]] && printf '%s\n' "--auth-profile=${profile}"
  if [[ -n "$workdir" ]]; then
    local wd_abs; wd_abs=$(_compose_resolve_path "$workdir" "$spec_dir")
    printf '%s\n' "--workdir=${wd_abs}"
  fi
  # DIVE-7143: the seat's own tier when the spec names one (a template's, or the
  # one 5dive-api renders per seat), so a pack's manifest never decides a seat in
  # a team; else the box's by-role rule by where the seat sits. A non-pusher's
  # is pinned standard when neither names one (DIVE-6543).
  local iso; iso=$(_compose_seat_isolation "$spec")
  [[ -n "$iso" ]] && printf '%s\n' "--isolation=${iso}"
  _compose_push_args "$spec" "$iso"
  # DIVE-11539: whose mail reaches the seat unasked (the same two lines in both builders).
  jq -r '(if .email_inbound == "open" then "--email-inbound=open" else empty end),
         (if ((.email_notices // []) | length) > 0 then "--email-notices=" + (.email_notices | join(",")) else empty end)' <<<"$spec"
  _compose_role_tier "$spec" "$iso"
}

# DIVE-7236: the tier a seat's spec names, as the arg builders forward it. A
# tier that came only from the template's `defaults:` does not stop the lead
# (no reports_to) being admin under by-role: the dropshipping template's
# `defaults: isolation: standard` left its lead without root. A member keeps
# the default, and a tier the seat names itself always stands.
_compose_seat_isolation() {
  local spec="$1" iso
  iso=$(jq -r '.isolation // empty' <<<"$spec")
  if [[ -n "$iso" && "$(jq -r '.isolation_default // false' <<<"$spec")" == true ]] \
     && _compose_by_role && ! _compose_is_member "$spec"; then
    iso=""
  fi
  printf '%s' "$iso"
}

_compose_by_role() {
  declare -F box_seat_rule >/dev/null 2>&1 || return 1
  [[ "$(box_seat_rule)" == by-role ]]
}

# A member reports to someone; the lead reports to no one.
_compose_is_member() {
  jq -e '(.reports_to // null) | if type=="array" then length > 0 else (. != null and . != "") end' <<<"$1" >/dev/null 2>&1
}

# DIVE-7143: under the box's by-role rule (box_seat_rule), a seat whose spec
# names no tier gets one from where it sits: the lead (no reports_to) admin, a
# member standard. Printed explicitly, so neither create's lone-seat default nor
# a pack's manifest reads a member as solo. Nothing when the spec named a tier,
# when DIVE-6543 pinned a non-pusher, or under another rule (the box decides).
_compose_role_tier() {
  local spec="$1" emitted="${2:-}"
  [[ -z "$emitted" ]] || return 0
  [[ "$(jq -r 'if has("can_push") then (.can_push|tostring) else "" end' <<<"$spec")" != "false" ]] || return 0
  _compose_by_role || return 0
  if _compose_is_member "$spec"; then
    printf '%s\n' "--isolation=standard"
  else
    printf '%s\n' "--isolation=admin"
  fi
}

# DIVE-6088: every seat's pack link is fetched BEFORE any seat is created. A
# partner team whose member link is refused (a signature that does not verify,
# or an expired link: 5dive-api answers 403) or is not a pack comes up as
# nothing, not as whichever members happened to come first. The link is a live
# capability, so a message names the seat and the host, never the link. The
# import fetches it again through `agent import --from-url`, so each agent
# records exactly the provenance a single partner hire records.
# Prints the refusal and returns 1; prints nothing on success.
_compose_preflight_pack_urls() {
  local spec="$1" seat url host tmp listing pairs
  # Captured first, not `done < <(jq …)`: the procsub census in
  # tests/epipe_corpus_guard_unit.sh holds the tree at its baseline.
  pairs=$(jq -r '.agents | to_entries[] | select((.value.pack_url // "") != "") | "\(.key)\t\(.value.pack_url)"' <<<"$spec" 2>/dev/null) || pairs=""
  while IFS=$'\t' read -r seat url; do
    [[ -n "$seat" && -n "$url" ]] || continue
    host="${url#*://}"; host="${host%%[/?#]*}"
    tmp=$(mktemp --suffix=.tar.gz) || { printf 'could not stage a pack download'; return 1; }
    if ! curl -fsSL --proto '=https' --proto-redir '=https' --max-time 120 \
         --max-filesize $((64 * 1024 * 1024)) -o "$tmp" "$url" 2>/dev/null || [[ ! -s "$tmp" ]]; then
      rm -f "$tmp"
      printf "the '%s' seat's pack was refused by %s (a signature that does not verify, an expired link, or the host is down)" "$seat" "$host"
      return 1
    fi
    listing=$(tar -tzf "$tmp" 2>/dev/null) || listing=""
    rm -f "$tmp"
    if [[ $'\n'"$listing"$'\n' != *$'\n'manifest.json$'\n'* && $'\n'"$listing"$'\n' != *$'\n'./manifest.json$'\n'* ]]; then
      printf "the '%s' seat's link from %s is not a character pack (no manifest.json)" "$seat" "$host"
      return 1
    fi
  done <<<"$pairs"
  return 0
}

# DIVE-9107: every seat's pack_file is a regular file inside the yaml's folder
# with a manifest.json, before the first seat is created. The parser already
# refused an absolute or climbing path; this refuses one that resolves outside
# anyway (a symlinked folder) and a missing or non-pack file, naming the seat.
_compose_preflight_pack_files() {
  local spec="$1" spec_dir="$2" pairs seat rel abs base listing src
  pairs=$(jq -r '.agents | to_entries[] | select((.value.pack_file // "") != "") | "\(.key)\t\(.value.pack_file)"' <<<"$spec" 2>/dev/null) || pairs=""
  [[ -n "$pairs" ]] || return 0
  base=$(realpath -e "$spec_dir" 2>/dev/null) || { printf 'the team folder %s cannot be read' "$spec_dir"; return 1; }
  while IFS=$'\t' read -r seat rel; do
    [[ -n "$seat" && -n "$rel" ]] || continue
    abs=$(realpath -e "$base/$rel" 2>/dev/null) || abs=""
    if [[ -z "$abs" || "$abs" != "$base"/* || ! -f "$abs" || -L "$base/$rel" ]]; then
      printf "the '%s' seat's pack %s is not in the team's folder" "$seat" "$rel"; return 1
    fi
    _own_rights_take src "$abs" && listing=$(tar -tzf "$src" 2>/dev/null) || listing=""
    if [[ $'\n'"$listing"$'\n' != *$'\n'manifest.json$'\n'* && $'\n'"$listing"$'\n' != *$'\n'./manifest.json$'\n'* ]]; then
      printf "the '%s' seat's pack %s is not a character pack (no manifest.json)" "$seat" "$rel"; return 1
    fi
  done <<<"$pairs"
  return 0
}

# Build the "## Role" + "## Reporting" markdown for one agent and append it to
# the persona file the agent's harness actually reads (TYPE_PERSONA_FILE,
# DIVE-2223 — ~/.claude/CLAUDE.md for claude/grok, elsewhere for the rest) — BELOW the shared telegram fragment that
# cmd_create already dropped (telegram agents) or as a fresh file (others). This
# is the v1 gap: every telegram agent used to get only the shared mandate; now a
# CEO vs DevOps carry distinct role instructions + a real delegation map.
#
# Reporting lines are generated from reports_to so delegation is executable, not
# decorative: each manager / direct report comes with the exact `5dive agent
# send` invocation. Runs on CREATE only (see cmd_compose_up), so re-running `up`
# never double-appends.
_compose_write_role_md() {
  local spec="$1" name="$2" spec_dir="$3" share_team="${4:-}"
  local agent role instructions ifile
  agent=$(jq -c --arg n "$name" '.agents[$n]' <<<"$spec")
  role=$(jq         -r '.role              // empty' <<<"$agent")
  instructions=$(jq -r '.instructions      // empty' <<<"$agent")
  ifile=$(jq        -r '.instructions_file // empty' <<<"$agent")

  # Resolve instructions_file against the spec dir (parser already enforced XOR).
  if [[ -z "$instructions" && -n "$ifile" ]]; then
    local ipath
    ipath=$(_compose_resolve_path "$ifile" "$spec_dir")
    if [[ -f "$ipath" ]]; then
      instructions=$(_own_rights_cat "$ipath") || { instructions=""; warn "[$name] instructions_file: your account cannot read $ipath"; }
    else
      warn "[$name] instructions_file not found: $ipath"
    fi
  fi
  # DIVE-5498: under a namespace, prose that names a teammate must name the
  # namespaced one, or "hand it to theo" reaches a different agent than the
  # org chart's `p-theo`. Set by cmd_compose_up through dynamic scope.
  if [[ -n "$instructions" && -n "${COMPOSE_NAME_MAP:-}" ]]; then
    instructions=$(printf '%s' "$instructions" | _compose_rename_text "$COMPOSE_NAME_MAP") || true
  fi

  # Managers (reports_to) and direct reports (who lists $name as a manager).
  local -a mgrs=() reports=()
  mapfile -t mgrs    < <(jq -r --arg n "$name" '.agents[$n].reports_to // empty | if type=="array" then .[] else . end' <<<"$spec")
  mapfile -t reports < <(jq -r --arg n "$name" '.agents | to_entries[] | select((.value.reports_to // empty) | if type=="array" then any(. == $n) else . == $n end) | .key' <<<"$spec")

  # DIVE-5038: set by `team import` (dynamic scope), empty for a bare `up`.
  local manifest="${COMPOSE_TEAM_MANIFEST:-}"

  # Nothing role-specific → leave the agent's CLAUDE.md exactly as cmd_create
  # left it (keeps plain v1 specs byte-identical to before).
  [[ -n "$role" || -n "$instructions" || -n "$manifest" || ${#mgrs[@]} -gt 0 || ${#reports[@]} -gt 0 ]] || return 0

  local block=$'\n\n'
  # DIVE-5769: an agent already in another team keeps his own role and reporting
  # block, and this one is ADDED under the team's name, so each team's work is
  # read against its own role, manager and task list.
  if [[ -n "$share_team" ]]; then
    block+="$(_team_share_marker "$share_team")"$'\n'
    block+="## Also on team ${share_team}${role:+ — role: ${role}}"$'\n\n'
    block+="You are one agent in more than one team: one memory, one chat. This team's work is its own task list (\`5dive task ls --project=${share_team}\`). Work it in this team's role, and keep each team's work in its own place."$'\n\n'
  elif [[ -n "$role" ]]; then block+="## Role: ${role}"$'\n\n'; else block+="## Role"$'\n\n'; fi
  [[ -n "$instructions" ]] && block+="${instructions}"$'\n\n'
  block+="## Reporting${share_team:+ in team ${share_team}}"$'\n'
  if [[ ${#mgrs[@]} -gt 0 ]]; then
    local m
    for m in "${mgrs[@]}"; do
      block+="- You report to **${m}**. Escalate or sync: \`5dive agent send ${m} '<message>'\`."$'\n'
    done
    # DIVE-7143: a member's seat is standard; root work goes up to its lead.
    block+="- Work that needs root (sudo): ask **${mgrs[0]}** with what and why, \`5dive agent send ${mgrs[0]} '<what + why>'\`."$'\n'
  elif [[ -n "$share_team" ]]; then
    block+="- You lead this team; you answer to the human owner for its work."$'\n'
  else
    block+="- You sit at the top of this org; you answer to the human owner."$'\n'
  fi
  if [[ ${#reports[@]} -gt 0 ]]; then
    local r
    for r in "${reports[@]}"; do
      block+="- Direct report **${r}**. Delegate: \`5dive agent send ${r} '<task>'\`."$'\n'
    done
  fi

  # DIVE-5038: a template's role text says "read X from <block>" (the
  # Distribution roles read distribution.channels), and the only place that
  # block exists on the box is the team's persisted manifest. Without this line
  # no seat can find it: a slug import resolved the template into a mktemp dir.
  if [[ -n "$manifest" ]]; then
    block+=$'\n'"## Team manifest"$'\n'
    block+="- Your team's manifest is \`${manifest}\`. Anything your instructions tell you to read from the template (a policy block such as \`distribution.channels\`) is read from THIS file, at the time you act — the owner edits it after import, so never work from a remembered copy. If it is missing or unreadable, stop and escalate; do not guess a policy."$'\n'
  fi

  [[ -n "$share_team" ]] && block+="$(_team_share_marker "$share_team" end)"$'\n'

  # DIVE-9116: a premium team update swaps this block in place instead.
  if [[ "${COMPOSE_ROLE_BLOCK_ONLY:-0}" == 1 ]]; then _COMPOSE_ROLE_BLOCK="$block"; return 0; fi

  # DIVE-2223: land the block in the file THIS harness reads. It used to go to
  # ~/.claude/CLAUDE.md for every type, which on a codex/opencode/pi/antigravity
  # seat is a write that succeeds into a path with no consumer. An unmapped type
  # warns loudly and installs nothing rather than defaulting to the claude path.
  local type
  type=$(jq -r '.type // "claude"' <<<"$agent")
  persona_append_block "$name" "$type" "$block" || true
}

# -------- DIVE-9116: a premium team moves to a newer signed file, in place ----
#
# `team import <newer premium file>` over the installed team does not create a
# second copy and does not leave the seats alone (the plain re-import does): each
# member's persona and pack skills move to the new pack (`agent update
# --from-pack=<file>`, the deliberate overwrite), its role block is swapped for the
# new role text, and its title and manager follow the new chart. Memory, channels,
# bot, logins, model and effort are not touched: nothing here writes them. Loops
# follow in _compose_apply_loops. Set by `team import` (dynamic scope) to the
# version the team is moving FROM.

# <persona-file> <new-block-file> -> the file with its LAST role block replaced
# by the new one, on stdout. The block runs from the last "## Role" heading
# before the last "## Reporting" heading to the next heading that is not
# "## Team manifest" (or a 5dive marker, or the end). Rc 3 = no role block (the
# caller appends instead). The same boundary `team export` reads role text by.
_team_role_block_swap() {
  python3 -I - "$1" "$2" <<'PY2'
import re, sys
text = open(sys.argv[1], encoding="utf-8", errors="surrogateescape").read()
block = open(sys.argv[2], encoding="utf-8", errors="surrogateescape").read()
lines = text.split("\n")
rep = max((i for i, l in enumerate(lines) if l.rstrip() == "## Reporting"), default=-1)
role = max((i for i, l in enumerate(lines[:max(rep, 0)]) if re.fullmatch(r"## Role(: .*)?", l.rstrip())), default=-1)
if rep < 0 or role < 0:
    sys.exit(3)
end = len(lines)
for i in range(rep + 1, len(lines)):
    l = lines[i]
    if l.startswith("<!-- ") or (re.match(r"#{1,2} ", l) and l.rstrip() != "## Team manifest"):
        end = i
        break
head = "\n".join(lines[:role]).rstrip("\n")
tail = "\n".join(lines[end:])
out = (head + block) if head else block.lstrip("\n")
if tail.strip():
    out = out.rstrip("\n") + "\n\n" + tail
sys.stdout.write(out)
PY2
}

# <spec> <name> <spec_dir> -> swap the seat's role block for the spec's. Read and
# written AS the agent (_pack_as / _pack_write_as), like the pack sync. 0 = the
# file changed, 1 = unchanged or could not be written (warned).
_compose_replace_role_md() {
  local spec="$1" name="$2" spec_dir="$3" type md stage rc=0
  local _COMPOSE_ROLE_BLOCK=""
  COMPOSE_ROLE_BLOCK_ONLY=1 _compose_write_role_md "$spec" "$name" "$spec_dir"
  [[ -n "$_COMPOSE_ROLE_BLOCK" ]] || return 1
  type=$(jq -r --arg n "$name" '.agents[$n].type // "claude"' <<<"$spec")
  md=$(persona_target "$name" "$type" 2>/dev/null) || { warn "[$name] no instructions file for type $type — role text not updated"; return 1; }
  stage=$(mktemp -d) || return 1
  printf '%s' "$_COMPOSE_ROLE_BLOCK" >"$stage/block"
  _pack_as "$name" cat -- "$md" >"$stage/old" 2>/dev/null || : >"$stage/old"
  _team_role_block_swap "$stage/old" "$stage/block" >"$stage/new" || rc=$?
  if (( rc == 3 )); then
    { cat "$stage/old"; cat "$stage/block"; } >"$stage/new"   # no role block yet: append, as create does
  elif (( rc != 0 )); then
    rm -rf "$stage"; warn "[$name] could not read its role text — not updated"; return 1
  fi
  if cmp -s "$stage/old" "$stage/new"; then rm -rf "$stage"; return 1; fi
  if _pack_write_as "$name" "$stage/new" "$md" 644; then
    rm -rf "$stage"; step "[$name] role text moved to the new version"; return 0
  fi
  rm -rf "$stage"; warn "[$name] could not write the new role text to $md"; return 1
}

# <spec> <name> <spec_dir> <self> -> move ONE installed seat to the new version.
# 0 = moved (or nothing differed), 1 = some part failed (warned).
_compose_premium_refresh_seat() {
  local spec="$1" name="$2" spec_dir="$3" self="$4" agent_spec pack_file role mgr bad=0
  agent_spec=$(jq -c --arg n "$name" '.agents[$n]' <<<"$spec")
  pack_file=$(jq -r '.pack_file // empty' <<<"$agent_spec")
  role=$(jq -r '.role // empty' <<<"$agent_spec")
  mgr=$(jq -r '.reports_to // empty | if type=="array" then (.[0] // "") else . end' <<<"$agent_spec")
  if [[ -n "$pack_file" ]]; then
    # The path is inside the unpacked team (_compose_preflight_pack_files).
    local _uerr=""
    if _uerr=$(bash "$self" agent update "$name" "--from-pack=$spec_dir/$pack_file" </dev/null 2>&1 >/dev/null); then
      step "[$name] persona and skills moved to the new version"
    else
      warn "[$name] its persona and skills could not be moved to the new version${_uerr:+ ($(tail -n 1 <<<"$_uerr"))} — re-run the same import to retry"
      bad=1
    fi
    _compose_pack_extra_skills "$agent_spec" "$name" "$self"
    [[ -n "${COMPOSE_NAME_MAP:-}" ]] && { _compose_rename_persona_file "$name" "$(jq -r '.type // "claude"' <<<"$agent_spec")" "$COMPOSE_NAME_MAP" || true; }
  fi
  if [[ -n "$role" || -n "$mgr" ]]; then
    local -a oargs=(org set "$name") title
    title=$(_compose_title_for "$name" "$role" "$mgr")
    [[ -n "$role" ]] && oargs+=("--role=$role")
    [[ -n "$mgr"  ]] && oargs+=("--manager=$mgr")
    [[ -n "$title" ]] && oargs+=("--title=$title")
    bash "$self" "${oargs[@]}" </dev/null >/dev/null 2>&1 || { warn "[$name] org set failed"; bad=1; }
  fi
  if _compose_replace_role_md "$spec" "$name" "$spec_dir"; then
    _pending_restart_mark "$name" "premium team updated (DIVE-9116)" >/dev/null 2>&1 || true
  fi
  return "$bad"
}

# <role> <manager> -> the job title a team file's role reads as. A lead's role may end
# in the routing tag _team_tag_root_coordinator adds (an exported file carries it):
# that word is not part of the job. Prints nothing for text too long to be a title.
_compose_role_title() {
  local t="$1"
  if [[ -z "$2" && "${t,,}" == ?*" coordinator" ]]; then t="${t:0:${#t}-12}"; fi
  (( ${#t} > 60 )) || printf '%s' "$t"
}

# <name> <role> <manager> -> the title to save with that role, or nothing to leave it.
# DIVE-11404: the apps show the title, else the character's own job from the shop, so a
# team's Research read "Community Manager". A title someone typed is never overwritten:
# only an empty one, or the one the seat's last role gave it.
_compose_title_for() {
  local want row
  want=$(_compose_role_title "$2" "$3")
  [[ -n "$want" ]] || return 0
  row=$(db "SELECT COALESCE(title,'')||char(31)||COALESCE(role,'')||char(31)||COALESCE(reports_to,'') FROM agents_org WHERE name=$(sqlq "$1");" 2>/dev/null | head -1) || row=""
  local title role mgr
  IFS=$'\x1f' read -r title role mgr <<<"$row" || true
  [[ -z "$title" || "$title" == "$(_compose_role_title "$role" "$mgr")" ]] || return 0
  printf '%s' "$want"
}

# Apply the v2 role wiring for one freshly-created agent: model, effort, org
# edge (reports_to), role instructions + reporting block, and seed goals into
# the task queue. Every step is best-effort and process-isolated (shelled out
# or subshell-guarded) so one failure can't abort the whole bring-up.
_compose_wire_role() {
  local spec="$1" name="$2" spec_dir="$3" self="$4"
  local agent type model effort role primary_mgr
  agent=$(jq -c --arg n "$name" '.agents[$n]' <<<"$spec")
  type=$(jq   -r '.type   // "claude"' <<<"$agent")
  model=$(jq  -r '.model  // empty'    <<<"$agent")
  effort=$(jq -r '.effort // empty'    <<<"$agent")
  role=$(jq   -r '.role   // empty'    <<<"$agent")
  primary_mgr=$(jq -r '.reports_to // empty | if type=="array" then (.[0] // "") else . end' <<<"$agent")

  # DIVE-536/506: CC 2.1.181+ STRIPS a bare model alias ("opus") from a fresh
  # config dir, so a template that says `model: opus` silently loses it. Normalise
  # the alias to the full resolved id the runtime keeps; full ids pass untouched.
  # DIVE-1883: the id itself lives in src/lib/models.sh — do NOT re-inline it here.
  # DIVE-5264: resolve against the account the seat was just BOUND to, as pack
  # import does since DIVE-5163. Every curated template says opus/sonnet, and on
  # an alias-mapping account (the seeded OpenRouter one, a my.5dive demo key) a
  # full claude-* id goes past the account's tier map and is billed as real
  # Claude. An Anthropic account, or no account yet (defer_auth), resolves
  # exactly as before; `agent set-account` re-derives those later from the
  # family recorded below.
  local family="" profile=""
  if [[ "$type" == "claude" ]] && model_latest "$model" >/dev/null; then
    family="$model"
    profile=$(registry_read 2>/dev/null | jq -r --arg n "$name" '.agents[$n].authProfile // ""' 2>/dev/null) || profile=""
  fi
  model=$(resolve_model_for_profile "$model" "$profile")

  # model / effort via the public config path (process-isolated; warns if the
  # runtime config isn't written yet — model just stays at its default).
  if [[ -n "$model" ]]; then
    if bash "$self" agent config "$name" set "model=$model" >/dev/null 2>&1; then
      # `config set model=<full id>` forgets the family (a full id reads as a
      # pin), and a mapped vendor slug cannot say which family it came from.
      # Record it after the set, or a later account switch cannot move the seat.
      if [[ -n "$family" ]]; then
        local _mf_reg
        _mf_reg=$(registry_read) \
          && jq --arg n "$name" --arg f "$family" '.agents[$n].modelFamily = $f' <<<"$_mf_reg" | registry_write \
          || warn "[$name] could not record model family '$family' (a later account switch will not re-derive its model)"
      fi
    else
      warn "[$name] set model=$model failed (apply later: 5dive agent config $name set model=$model)"
    fi
  fi
  # DIVE-9623: a plain codex seat got its effort at create (_compose_create_args).
  if [[ "$type" == codex && -z "$(jq -r '(.pack // .pack_file // empty) | strings' <<<"$agent")" ]]; then
    effort=""
  fi
  if [[ -n "$effort" ]]; then
    bash "$self" agent config "$name" set "effort=$effort" >/dev/null 2>&1 \
      || warn "[$name] set effort=$effort failed (apply later: 5dive agent config $name set effort=$effort)"
  fi

  # Org edge + title. org set carries one manager; the Reporting block lists all.
  if [[ -n "$role" || -n "$primary_mgr" ]]; then
    local -a oargs=(org set "$name") title
    title=$(_compose_title_for "$name" "$role" "$primary_mgr")
    [[ -n "$role"        ]] && oargs+=("--role=$role")
    [[ -n "$primary_mgr" ]] && oargs+=("--manager=$primary_mgr")
    [[ -n "$title" ]] && oargs+=("--title=$title")
    bash "$self" "${oargs[@]}" >/dev/null 2>&1 || warn "[$name] org set failed"
  fi

  # Role instructions + reporting block → agent CLAUDE.md. DIVE-11402: an agent a
  # cut import may have written it for already gets it swapped in, never twice.
  if [[ "${_COMPOSE_ROLE_SWAP:-0}" == 1 ]]; then
    if _compose_replace_role_md "$spec" "$name" "$spec_dir"; then _COMPOSE_ROLE_CHANGED=1; fi
  else
    _compose_write_role_md "$spec" "$name" "$spec_dir"
  fi

  # Seed goals into the shared task queue, assigned to the role, from its manager.
  # DIVE-5729: inside `up` they are NOT filed here but queued, and filed once the
  # whole roster exists. Two reasons. Under a first-start hold they must be born
  # behind the lead's kickoff, which cannot exist before the lead does. And even
  # live, a role created before its manager (names come up in sorted order) had
  # its goals refused, because `--from=<manager>` named an agent not yet on the
  # box — every goal of such a role was lost with one warn line.
  local -a goals=()
  mapfile -t goals < <(jq -r '(.goals // [])[]' <<<"$agent")
  local g
  for g in "${goals[@]}"; do
    [[ -n "$g" ]] || continue
    if [[ "${_COMPOSE_QUEUE_GOALS:-0}" == "1" ]]; then
      _COMPOSE_GOAL_LINES+=("${name}"$'\x1f'"${primary_mgr}"$'\x1f'"${g}")   # \x1f, not a tab: IFS collapses an empty field between tabs
      continue
    fi
    _compose_seed_goal "$name" "$primary_mgr" "$g" "$self" ""
  done
}

# File one seeded goal. <held_by> empty = live (the pre-DIVE-5729 behaviour, kept
# for `--start-now` and for a team that is already running).
_compose_seed_goal() {
  local name="$1" mgr="$2" g="$3" self="$4" held_by="${5:-}"
  local -a targs=(task add "$g" "--assignee=$name")
  [[ -n "$mgr"     ]] && targs+=("--from=$mgr")
  [[ -n "$held_by" ]] && targs+=("--held-by=$held_by")
  bash "$self" "${targs[@]}" </dev/null >/dev/null 2>&1 || { warn "[$name] seed goal failed: $g"; return 1; }
}

# -------- DIVE-5729: the lead asks first --------------------------------------
#
# lodar, 2026-10-06: "some marketplace hired teams autostart with loops without
# asking a human if the lead's assumption is correct … maybe lead first says
# what's his plan?" Before this, `goals:` were filed live and `loops:` installed
# live, so a hire started spending the owner's AI on work nobody confirmed.
#
# THE SHAPE. On a team's FIRST start, every seeded goal and every declared loop
# is born BLOCKED behind one row, the kickoff, assigned to the lead. The kickoff
# tells the lead to send its owner one short plan and wait. `team start`
# releases what the owner approved and cancels what they dropped; `team decline`
# cancels all of it. Nothing here is a recurring gate: once released, loops run
# on their cadence and are never asked about again (lodar, 23:58Z: "only
# initial work").
#
# WHY A DEPENDENCY EDGE AND NOT A NEW STATE. A row blocked behind an open row is
# skipped by the dispatcher (it starts todo rows) and by the recurring
# materializer (it fires todo templates only), and the DIVE-1355 sweeps leave a
# blocked row with a live blocker alone. So the hold needs no new column, no
# scheduler change, and reads on every existing surface as "blocked by DIVE-K".
# The edge is written in the same transaction as the row (`task add --held-by`),
# so no tick can start a goal in the gap a follow-up `task block` would leave.
#
# WHY THE KICKOFF IS BORN PARKED. It is filed after the lead exists (an
# assignee must be a registered agent) but before the goals and loops are, and a
# lead dispatched in that window would plan from half a list. It is parked for
# the length of the import and unparked at the end; the wake is the safety net
# if the import dies in between.

_COMPOSE_KICKOFF_IMPORT_REASON="team import is still bringing the team up"

_compose_kickoff_marker() { printf 'team kickoff: %s (5dive.yaml)' "$1"; }

# DIVE-6484: the kickoff is the first thing a new team shows its OWNER (the app's
# Tasks tab), so its title is in the owner's language and written to them. The
# body stays the lead's English instructions, plus which language to write in.
# Every lookup keys on the marker above, never the title, so a kickoff filed in
# one language is still found by a re-run in another.
#
# A partner's owner who writes in ru saw this first row in English.
# Order: --lang, the template's lang
# (top-level or team.lang), the lead's paired channel, then English.
_compose_kickoff_lang_norm() { # <value> -> ru|en|zh, or nothing
  case "${1,,}" in
    ru|ru[-_]*) printf ru ;;
    en|en[-_]*) printf en ;;
    zh|zh[-_]*) printf zh ;;
  esac
}
_compose_kickoff_lang() { # <spec-json> <lead>
  local l
  l=$(_compose_kickoff_lang_norm "${_COMPOSE_LANG:-}")
  [[ -n "$l" ]] || l=$(_compose_kickoff_lang_norm "$(jq -r '.lang // .team.lang // empty' <<<"$1" 2>/dev/null)")
  if [[ -z "$l" ]] && declare -F _seat_owner_lang >/dev/null 2>&1; then
    l=$(_compose_kickoff_lang_norm "$(_seat_owner_lang "$2" 2>/dev/null)")
  fi
  printf '%s' "${l:-en}"
}
_compose_kickoff_title() { # <lang>
  case "$1" in
    ru) printf '%s' "Согласовать с вами план команды до начала работы" ;;
    zh) printf '%s' "开始工作前与你确认团队计划" ;;
    *)  printf '%s' "Agree the team's plan with you before work starts" ;;
  esac
}
_compose_kickoff_lang_name() { # <lang>
  case "$1" in ru) printf ru ;; zh) printf Chinese ;; *) printf English ;; esac
}

# Does this spec seed any work at all? No goals and no loops = nothing to hold.
_compose_spec_seeds_work() {
  [[ "$(jq -r '[.agents[] | ((.goals // []) | length) + ((.loops // []) | length)] | add // 0' <<<"$1" 2>/dev/null || echo 0)" != "0" ]]
}

# The lead's open kickoff, as "<id> <ident>", or nothing. Matched on the marker
# AND the assignee, so a kickoff can only ever be found by the lead it was for.
_compose_kickoff_open() {
  local lead="$1"
  db "SELECT id || ' ' || ident FROM tasks
      WHERE kind='standard' AND assignee=$(sqlq "$lead")
        AND status NOT IN ('done','cancelled')
        AND body LIKE '%'||$(sqlq "$(_compose_kickoff_marker "$lead")")||'%'
      ORDER BY id DESC LIMIT 1;" 2>/dev/null | head -1
}

# The kickoff's body: what the lead reads when it is dispatched.
_compose_kickoff_body() {
  local lead="$1" lname
  lname=$(_compose_kickoff_lang_name "${2:-en}")
  _compose_kickoff_marker "$lead"
  cat <<EOF

Your team was just hired and none of its work has started. Every goal and recurring job it came with is HELD behind this row until your owner says yes. Your first job is to ask.

1. Run \`5dive team plan\`. It lists what is held (each goal and recurring job, who owns it, how often a job runs) and the exact commands for the steps below.
2. Send your owner ONE message now. You write first: do not wait for them to say hello. If you have talked before, send it there; if not, \`5dive agent send owner "<your message>"\` reaches them in the app. At most 60 words, plain words, no task numbers. Say what you understand they want from this team, which goals you mean to work and which recurring jobs you mean to switch on, then ask: yes, or what should I skip or change? If your instructions give you a day-one checklist or a question for your owner, that belongs in this same message, one short line each, on top of the 60 words. Ask your owner's question as a question; do not just name it. Start checklist lines with "-", never a number: a numbered list turns into answer buttons. Close the message with the only numbered lines in it, the two answers your owner can tap, in their language: "1. Yes, start" and "2. Change something". Write to your owner in ${lname}, the language they use.
3. Park this row while you wait (the park command \`team plan\` prints). Start nothing in the meantime.
4. When they answer: a yes is \`5dive team start\`. To leave some out, \`5dive team start --skip=<the held rows they dropped>\`: a skipped goal is cancelled and a skipped job never switches on. If they want something else instead, skip what it replaces and file what they asked for as a task for the right teammate. A no to all of it is \`5dive team decline\`. Then tell them in one line what started.
5. If this row wakes and they have not answered, send the plan once more at most, then park again for a week.

Only if that command says this server has no chat for your owner: park this row for a day and send the plan the first time they write to you.

This covers the team's FIRST start only. Once released, recurring jobs run on their schedule without asking again.
EOF
}

# Open (or find) the lead's kickoff. Sets _COMPOSE_KICKOFF (ident) and
# _COMPOSE_KICKOFF_NEW (1 if this run filed it). Returns 1 if the lead is not on
# the box, in which case NOTHING may be seeded live in its place.
_compose_hold_open() {
  local lead="$1" self="$2" lang="${3:-en}" row out
  _COMPOSE_KICKOFF="" _COMPOSE_KICKOFF_NEW=0
  tasks_db_init 2>/dev/null || true
  row=$(_compose_kickoff_open "$lead")
  if [[ -n "$row" ]]; then
    _COMPOSE_KICKOFF="${row#* }"
    return 0
  fi
  [[ "$(registry_read 2>/dev/null | jq --arg n "$lead" '.agents[$n] != null' 2>/dev/null)" == "true" ]] || return 1
  out=$(bash "$self" --json task add --materialized --no-verify --priority=high           "--assignee=$lead" "--body=$(_compose_kickoff_body "$lead" "$lang")"           "--park=$_COMPOSE_KICKOFF_IMPORT_REASON" --park-wake=+6h           -- "$(_compose_kickoff_title "$lang")" </dev/null 2>/dev/null) || true
  _COMPOSE_KICKOFF=$(jq -r '.data.ident // empty' <<<"$out" 2>/dev/null)
  [[ -n "$_COMPOSE_KICKOFF" ]] || return 1
  _COMPOSE_KICKOFF_NEW=1
  # A fresh session must still know what an owner's "yes" is answering, so the
  # lead's standing instructions say it too, not only this one row.
  local _ltype; _ltype=$(registry_read 2>/dev/null | jq -r --arg n "$lead" '.agents[$n].type // "claude"' 2>/dev/null)
  persona_append_block "$lead" "${_ltype:-claude}" $'

## First start (added by team import)

Your team\'s seeded goals and recurring jobs wait for your owner\'s yes. While `5dive team plan` lists held work, start none of it. When your owner answers your plan, release what they approved with `5dive team start` (`--skip=<TASK-N>,...` for what they dropped) or `5dive team decline` for a no. Write to your owner in '"$(_compose_kickoff_lang_name "$lang")"$', the language they use.
' >/dev/null 2>&1 || true
  return 0
}

# End of the import: the kickoff becomes dispatchable, or is withdrawn if
# nothing ended up behind it. Only OUR park is lifted — a kickoff the lead parked
# while waiting for the owner's answer stays parked on a re-run.
_compose_hold_close() {
  local k="$1"
  [[ -n "$k" ]] || return 0
  local kid held
  kid=$(db "SELECT id FROM tasks WHERE ident=$(sqlq "$k");" 2>/dev/null | head -1)
  [[ "$kid" =~ ^[0-9]+$ ]] || return 0
  held=$(db "SELECT COUNT(*) FROM task_deps WHERE blocked_by=${kid};" 2>/dev/null | head -1)
  if [[ "${held:-0}" == "0" ]]; then
    ( cmd_task_cancel "$k" --result="Nothing was held behind it: the import seeded no goals and no recurring jobs." ) >/dev/null 2>&1 || true
    _COMPOSE_KICKOFF=""
    return 0
  fi
  if [[ "$(db "SELECT COALESCE(park_reason,'') FROM tasks WHERE id=${kid};" 2>/dev/null)" == "$_COMPOSE_KICKOFF_IMPORT_REASON" ]]; then
    ( cmd_task_unpark "$k" ) >/dev/null 2>&1 || warn "could not hand $k to the lead — run: 5dive task unpark $k"
  fi
}

# -------- DIVE-4103: `team.requires:` — capability preflight --------------
#
# A team can declare the capabilities it needs to do its job at all. The Deploy
# Team needs a GitHub credential that can push and merge; without one it is
# still a useful team — it reads, grades and files — but nothing it approves
# ever lands, and NOTHING IN THE OUTPUT SAID SO. That is the defect this
# closes: an import that silently ships a Publisher that never publishes.
#
# POSTURE, and it is the same one `loops:` takes: a missing capability does NOT
# fail the import and does NOT count toward `errors`. The roster is up and
# useful in a reduced mode, which is named. A hard failure here would make a
# box with no credential unable to stand up a review team, which is worse than
# what it prevents.
#
# The probes live HERE, in code, and the template only names a key. A template
# that could name its own shell probe would be arbitrary code executed by an
# import, and the whole point of the marketplace is that a template is data.
_team_capability_label() {
  case "$1" in
    github_push) printf 'a GitHub credential that can push and merge' ;;
    browser)     printf 'the 5dive browser executor (authenticated-session channels)' ;;
    *)           printf '%s' "$1" ;;
  esac
}

# What the team still IS without it, and how to get it. Read by a person who
# just ran one command, so it names the reduced mode first and the fix second.
_team_capability_degraded() {
  case "$1" in
    github_push) printf 'the team comes up REVIEW-ONLY — it can read, grade, file and reject, but nothing it approves can be pushed or merged. Give the box a credential (`gh auth login`, or export GH_TOKEN) and re-run the import: it is idempotent and will not double anything.' ;;
    browser)     printf 'the team comes up API-ONLY — any step that needs an authenticated browser session will not run. Install the executor and re-run the import.' ;;
    *)           printf 'the work that needs it will not run.' ;;
  esac
}

# rc 0 = present · 1 = absent · 2 = no probe for this key.
# `gh auth token` resolves GH_TOKEN/GITHUB_TOKEN and the hosts config and makes
# NO network call (same probe as _gh_caller_credential), so the preflight cannot
# hang an import on a box with no route out. It answers "does this box hold a
# credential", not "does that credential carry push on your repo" — a scope read
# needs a repo we have not been given and a network call we just refused to make.
# DIVE-7074: `--auth-profile=<p>` on `up` / `team import` is the owner's
# account for the roster. A seat whose spec names no account goes on <p>; a seat
# that names its own keeps it, and a BYO-key seat (provider/api_key/base_url)
# keeps its own key. Before this, the flag only filled `${TEAM_AUTH_PROFILE}`,
# which no marketplace template references, so on a box with two Claude logins
# every seat came up signed out on its own empty profile (the Dropshipping trial,
# DIVE-6902: `agent config <seat> set auth-profile=mp`, 12 times by hand).
# `agent create` then uses the account at once when it is signed in, even under
# the template's defer_auth (DIVE-7028).
_compose_apply_auth_profile() {
  local spec="$1" p="$2"
  jq --arg p "$p" '
    .agents |= map_values(
      if ((.auth_profile // "") != "") or ((.provider // "") != "")
         or ((.api_key // "") != "") or ((.base_url // "") != "")
      then . else .auth_profile = $p end
    )
  ' <<<"$spec"
}

# rc contract: 0 = present · 1 = absent · 2 = THIS CLI HAS NO PROBE for the key.
#
# 2 is a SENTINEL, so every known arm must collapse its probe's own exit status
# to 0/1 before returning it. Returning a probe's status verbatim is how the
# sentinel got claimed by accident: `5dive browser --help` on a box without the
# plugin prints "unknown command: browser" and exits 2, which reported "not
# checked" on exactly the box where the answer is a measured ABSENT — the one
# lie the unknown-key arm exists to prevent. (quinn, DIVE-4103 iteration 1.)
_team_capability_present() {
  case "$1" in
    # DIVE-6938: a push is the devteam plugin's, and so is the gh config it reads.
    github_push) devteam_loaded && command -v gh >/dev/null 2>&1 && GH_CONFIG_DIR="$(gh_config_dir)" gh auth token >/dev/null 2>&1 || return 1 ;;
    browser)     "$(_compose_self)" browser --help >/dev/null 2>&1 || return 1 ;;
    *)           return 2 ;;
  esac
}

# Report every capability the spec declares, before anything is provisioned —
# the user reads it at the top of the import, not buried after 4 agent creates.
_compose_requires_preflight() {
  local spec="$1" k
  local -a keys=()
  mapfile -t keys < <(jq -r '
      if   (.team.requires? | type) == "array"  then .team.requires[]
      elif (.team.requires? | type) == "string" then .team.requires
      else empty end' <<<"$spec" 2>/dev/null || true)
  (( ${#keys[@]} )) || return 0
  for k in "${keys[@]}"; do
    [[ -n "$k" ]] || continue
    if _team_capability_present "$k"; then
      step "precondition ok — this box has $(_team_capability_label "$k")"
    else
      case $? in
        2) warn "this team declares a precondition this CLI has no probe for ('$k'). It is NOT checked — verify it by hand before you rely on the team." ;;
        *) warn "PRECONDITION ABSENT — $(_team_capability_label "$k") is not on this box, so $(_team_capability_degraded "$k")" ;;
      esac
    fi
  done
}

# -------- DIVE-4022: declared loops --------
#
# `team import` provisioned a ROSTER, not a working company: agents, roles and
# reporting lines came up with nothing recurring on the board, so an imported
# team sat idle until someone hand-created the work. `loops:` closes that.
#
# It is NOT a second loop format. A loop here ends as the same object
# `5dive loop install` produces — a kind='recurring' task template owned by one
# agent, which the step-2 materializer clones on schedule. The `pack:` form does
# not even reimplement that: it shells out to `loop install`, which owns the
# registry fetch and the skill attach.
#
# The marker below is the RECONCILE KEY. `up` is declarative and re-runnable, so
# a second import must find its own loops rather than add a second copy of each.

# Body marker for one declared loop. Mirrors cmd_loop_pack's
# "installed loop: <slug> (5dive marketplace)" so both are greppable the same way.
_compose_loop_marker() { printf 'declared loop: %s (5dive.yaml)' "$1"; }

# Does <agent> already own this loop? Matched on the marker OR the exact title.
#
# Title is the second key on purpose. The marker alone would be enough for loops
# THIS code created, but `5dive export` also dumps recurring work that was created
# by hand or by `loop install` — those carry no declared-loop marker, and matching
# the marker alone would re-create every one of them on the next `up`. That is the
# accumulation this reconcile exists to prevent, arriving through the export path
# instead of the re-import one. Scoped to kind='recurring' + this assignee, so it
# can only ever see the template rows this agent owns.
_compose_loop_present() {
  local agent="$1" key="$2" title="$3"
  local marker pack_marker title_clause="" n
  marker=$(_compose_loop_marker "$key")
  pack_marker="installed loop: ${key} (5dive marketplace)"
  # Built as its own variable rather than an inline $( … ) inside the SQL string:
  # an empty title makes that substitution exit non-zero, and a conditional whose
  # failure is invisible inside a query argument is exactly the shape that hides
  # a broken guard.
  [[ -n "$title" ]] && title_clause=" OR title=$(sqlq "$title")"
  n=$(db "SELECT COUNT(*) FROM tasks
          WHERE kind='recurring' AND assignee=$(sqlq "$agent")
            AND NOT (status='cancelled' AND COALESCE(result,'')='agent removed')
            AND ( body LIKE '%'||$(sqlq "$marker")||'%'
               OR body LIKE '%'||$(sqlq "$pack_marker")||'%'${title_clause} );" 2>/dev/null | head -1)
  # DIVE-11423: a loop `agent rm` cancelled belongs to an agent that is gone. It
  # never fires again, so a second hire under the same name must get its own.
  #
  # A STORE ERROR ANSWERS 'ABSENT', DELIBERATELY. Both directions are wrong when
  # the db is unreadable; this one is wrong LOUDLY. Answering 'present' would skip
  # the create and print "already present" — a company that comes up idle while the
  # summary says every loop is there, which is the exact silent failure this row
  # exists to end. Answering 'absent' sends the caller to `task add`, which reaches
  # the SAME broken store, fails, and is counted as an error with a runnable retry
  # line. The cost of being wrong this way is a duplicate row on a store that is
  # readable-but-lying; the cost of the other is an idle roster reported as healthy.
  # Written out rather than inherited from ${n:-0} defaulting to 0: a guard whose
  # direction is a side effect of a default expansion is not a decision.
  if [[ -z "$n" || ! "$n" =~ ^[0-9]+$ ]]; then
    warn "[$agent] could not read the task store while checking loop '$key' — assuming ABSENT"
    return 1
  fi
  (( n > 0 ))
}

# Create the loops declared on ONE agent that are not already there.
#
# Emits, on stdout: zero or more "RETRY <command>" lines, then one
# "COUNTS <created> <existing> <errors>" line. Retries travel through stdout
# rather than a shared array because the caller consumes this function through a
# process substitution, i.e. a SUBSHELL — an array appended to in here would be
# discarded on return, and the end-of-run block would print an empty list beside a
# non-zero error count. That is the DIVE-2341 defect exactly (a real failure with
# nothing said about it last), reintroduced by a scoping mistake.
#
# Every write is shelled out through the public verb so a failure is contained the
# same way _compose_wire_role's are: a loop that will not install must not undo a
# roster that came up.
_compose_apply_loops() {
  local spec="$1" name="$2" self="$3" held_by="${4:-}"
  local -a hargs=()
  [[ -n "$held_by" ]] && hargs=("--held-by=$held_by")
  local created=0 existing=0 errors=0 loops
  loops=$(jq -c --arg n "$name" '(.agents[$n].loops // [])[]' <<<"$spec" 2>/dev/null || true)
  [[ -n "$loops" ]] || { printf 'COUNTS 0 0 0\n'; return 0; }

  local L pack lid title cron prompt ceiling key
  while IFS= read -r L; do
    [[ -n "$L" ]] || continue
    pack=$(jq    -r '.pack    // empty' <<<"$L")
    lid=$(jq     -r '.id      // empty' <<<"$L")
    title=$(jq   -r '.title   // empty' <<<"$L")
    cron=$(jq    -r '.cron    // empty' <<<"$L")
    prompt=$(jq  -r '.prompt  // empty' <<<"$L")
    ceiling=$(jq -r '.ceiling // empty' <<<"$L")
    key="${pack:-$lid}"

    if [[ -n "${COMPOSE_PREMIUM_UPDATE:-}" && -z "$pack" && -n "$lid" ]] && valid_cron_expr "$cron" 2>/dev/null; then
      # DIVE-9116: a premium update moves its own declared loops (matched by
      # marker, never a hand-made row) to the new title, prompt and schedule.
      local ubody="${prompt}" uchg
      [[ -n "$ubody" ]] && ubody+=$'\n\n'
      ubody+="— $(_compose_loop_marker "$lid") runs on '${cron}'."
      [[ -n "$ceiling" ]] && ubody+=" advisory budget: ${ceiling} tokens/run (bound hard with: 5dive usage budget $name)."
      uchg=$(db "UPDATE tasks SET title=$(sqlq "$title"), body=$(sqlq "$ubody"), schedule=$(sqlq "$cron")
                 WHERE kind='recurring' AND assignee=$(sqlq "$name")
                   AND body LIKE '%'||$(sqlq "$(_compose_loop_marker "$lid")")||'%'
                   AND (title IS NOT $(sqlq "$title") OR body IS NOT $(sqlq "$ubody") OR schedule IS NOT $(sqlq "$cron"));
                 SELECT changes();" 2>/dev/null | tail -1)
      [[ "${uchg:-0}" =~ ^[1-9] ]] && step "[$name] loop '$lid' moved to the new version"
    fi
    if _compose_loop_present "$name" "$key" "$title"; then
      step "[$name] loop '$key' already present — leaving it alone"
      ((existing++)) || true
      continue
    fi

    if [[ -n "$pack" ]]; then
      # Marketplace pack: `loop install` owns the registry fetch, the skill
      # attach and the recurring job. Nothing about a pack is re-derived here.
      local -a largs=(loop install "$pack" "--onto=$name")
      [[ -n "$cron"    ]] && largs+=("--cron=$cron")
      [[ -n "$ceiling" ]] && largs+=("--ceiling=$ceiling")
      largs+=("${hargs[@]}")
      step "[$name] installing loop pack '$pack'${held_by:+ (paused until the owner approves the plan)}"
      # </dev/null: the loop list is fed to this while via a here-string, and a
      # child that reads stdin would swallow the remaining loops — they would
      # vanish with no error, which is the silent half-provisioning this pass
      # exists to prevent.
      if bash "$self" "${largs[@]}" </dev/null >/dev/null 2>&1; then
        ((created++)) || true
      else
        warn "[$name] loop pack '$pack' failed to install"
        printf 'RETRY sudo 5dive loop install %s --onto=%s\n' "$pack" "$name"
        ((errors++)) || true
      fi
      continue
    fi

    # Inline loop -> the same recurring template `loop install` ends up writing.
    local body="${prompt}"
    [[ -n "$body" ]] && body+=$'\n\n'
    body+="— $(_compose_loop_marker "$lid") runs on '${cron}'."
    [[ -n "$ceiling" ]] && body+=" advisory budget: ${ceiling} tokens/run (bound hard with: 5dive usage budget $name)."
    step "[$name] creating loop '$lid' on '$cron'${held_by:+ (paused until the owner approves the plan)}"
    if bash "$self" task add --materialized "--body=$body" "--recurring=$cron" \
         "--assignee=$name" --project=dive "${hargs[@]}" -- "$title" </dev/null >/dev/null 2>&1; then
      ((created++)) || true
    else
      warn "[$name] loop '$lid' failed to register — no recurring row was created for '$title' on '$cron'"
      printf "RETRY sudo 5dive up -f %s   # re-run; only the missing loop '%s' for %s is created\n" "${_COMPOSE_SPEC_FILE:-<spec>}" "$lid" "$name"
      ((errors++)) || true
    fi
  done <<<"$loops"
  printf 'COUNTS %s %s %s\n' "$created" "$existing" "$errors"
}

# DIVE-3998: apply a roster-wide harness override to an already-parsed spec.
#
# Every bundled team template hard-sets `defaults.type: claude`, which made a
# company import Claude-Code-only even though `agent create` has long accepted
# every harness in TYPE_BIN (codex, opencode, openclaw, hermes, grok, pi, devin,
# antigravity — read the map, do not re-inline the list). This rewrites the PARSED
# spec rather than each call site, so every downstream reader (create argv,
# _compose_wire_role's persona target, the ps view) sees one consistent type.
#
# It also drops Claude-only pins when the target is not claude. The templates
# carry `model: opus|sonnet`, Claude aliases: `model=` is accepted for
# codex/grok/antigravity and only charset-validated — so a resolved
# `claude-opus-5` would be written into a codex seat's runtime config and the
# agent would be quietly broken. Dropping the pin lets the target harness use
# its own default. A non-Claude model string (a full id, a `vendor/model` BYO
# string) is NOT a Claude alias and passes through.
#
# DIVE-9623: `effort:` is NOT Claude-only any more. `agent config set effort=`
# takes codex too (model_reasoning_effort), so a codex seat keeps the pin; Codex
# has no `max`, which becomes its highest, `xhigh`. Every other harness has no
# effort knob, so the pin is dropped there as before.
_COMPOSE_NONCLAUDE_PINS_JQ='
  def nonclaude_pins($t):
    (if ((.value.model // "") | test("^(opus|sonnet|fable|haiku)$|^claude-"))
     then .value |= del(.model) else . end)
    | if $t == "codex" and (((.value.effort // "") | tostring) | test("^(low|medium|high|xhigh|max)$"))
      then .value.effort = (if .value.effort == "max" then "xhigh" else .value.effort end)
      else .value |= del(.effort) end;'
_compose_apply_type_override() {
  local spec="$1" t="$2"
  jq --arg t "$t" "$_COMPOSE_NONCLAUDE_PINS_JQ"'
    .defaults = ((.defaults // {}) + {type: $t})
    | .agents |= with_entries(
        .value.type = $t
        | if $t == "claude" then . else nonclaude_pins($t) end
      )
  ' <<<"$spec"
}

# Names of the agents _compose_apply_type_override would strip a Claude-only
# model/effort pin from, comma-joined. Reported to the user: a silently dropped
# pin is the same class of defect as a silently kept one.
# -------- DIVE-4822: the roster's NAMESPACE ---------------------------------
#
# `compose up` checks the registry per declared agent and, when the name already
# exists, takes the "already exists -- ensuring started" branch and `continue`s --
# which skips the WHOLE provisioning block, including the `org set` edge. Two of
# the three shipped templates root at `ceo`, so `team import eng-studio` followed
# by `team import startup` produced ONE org tree: the second template's root IS
# the first's, never re-parented, with the second roster hanging off it. It failed
# silently, and "two teams on one box" -- the model DIVE-4700 is built on -- was
# not reachable at all.
#
# The fix is a namespace: rename the whole declared roster to `<prefix>-<name>`
# before anything is provisioned, so the second import lands its own root. The
# refusal below is what happens when a namespace cannot resolve the clash.

# The template's root: the declared agent with no `reports_to`. DERIVED, not
# declared -- templates carry per-agent reports_to and nothing names a lead, so
# this needs no YAML change and no schema change. Prints nothing when the spec
# has zero roots or more than one (both are "this template does not have a single
# root", and guessing which of two is the lead is exactly the kind of confident
# wrong answer that put this row on the board).
_compose_spec_root() {
  local roots; roots=$(jq -r '
    .agents | to_entries[]
    | select((.value.reports_to // null)
             | if type=="array" then length == 0 else (. == null or . == "") end)
    | .key' <<<"$1" 2>/dev/null)
  [[ "$(printf '%s\n' "$roots" | grep -c .)" == "1" ]] || return 1
  printf '%s' "$roots"
}

# -------- DIVE-7780: the lead keeps its context, every other seat starts fresh --
#
# lodar, 2026-11-05: "hr must be non fresh for team leads from marketplace" /
# "why all 6 on non fresh hb?". `agent create` enrols every seat with the box
# default (fresh off: no /clear between tasks), and nothing on the import path
# changed it, so a six-seat marketplace team came up with six accumulating
# windows. The lead needs its context (it carries the owner's thread and the
# team's plan); a worker or reviewer wants a clean window per task — the
# trading desk's reviewer is independent only BECAUSE it starts fresh.
#
# The lead is the template's org root, derived exactly as the rest of import
# derives it (_compose_spec_root). No manifest key: templates declare no per-seat
# fresh and none is invented here. Applied ONLY to seats this import created
# (the caller passes them): an agent adopted or shared from elsewhere on the box
# keeps the setting its owner gave it. A seat with no heartbeat (--no-heartbeat,
# or a failed enrolment) is left unenrolled — this sets a mode, it never enrols.
# Run under with_registry_lock; never fails the import (the roster is up).
_compose_team_heartbeat_fresh() {
  local spec="$1"; shift
  (( $# > 0 )) || return 0
  local lead reg n
  lead=$(_compose_spec_root "$spec" 2>/dev/null) || lead=""
  if [[ -z "$lead" ]]; then
    warn "this team has no single lead (no one seat that reports to nobody), so every seat keeps the heartbeat default (keeps its context between tasks). Set it per seat: sudo 5dive heartbeat on <name> --fresh"
    return 0
  fi
  reg=$(registry_read_checked) || { warn "could not read the agent registry — every seat keeps the heartbeat default; set it per seat: sudo 5dive heartbeat on <name> --fresh"; return 0; }
  local -a fresh_names=() kept_names=()
  for n in "$@"; do
    [[ "$(jq -r --arg n "$n" '.agents[$n].heartbeat != null' <<<"$reg" 2>/dev/null)" == "true" ]] || continue
    if [[ "$n" == "$lead" ]]; then
      reg=$(jq --arg n "$n" '.agents[$n].heartbeat += {fresh: false, freshSource: "team-import", freshWhy: "team lead"}' <<<"$reg") || return 0
      kept_names+=("$n")
    else
      reg=$(jq --arg n "$n" '.agents[$n].heartbeat += {fresh: true, freshSource: "team-import", freshWhy: "team import: not the lead"}' <<<"$reg") || return 0
      fresh_names+=("$n")
    fi
  done
  (( ${#kept_names[@]} + ${#fresh_names[@]} > 0 )) || return 0
  printf '%s\n' "$reg" | registry_write
  (( ${#kept_names[@]} )) && step "heartbeat: ${kept_names[*]} (the lead) keeps its context between tasks"
  (( ${#fresh_names[@]} )) && step "heartbeat: $(printf '%s\n' "${fresh_names[@]}" | paste -sd' ' -) start(s) each task fresh"
  return 0
}

# Rename every declared agent to `<prefix>-<name>` and rewrite the reports_to
# edges that point INSIDE the roster. An edge naming an agent this spec does not
# declare is left alone -- `_compose_parse` already refuses those (it validates
# every reports_to target resolves to a declared agent), so the guard is belt and
# braces for a caller that hands us an unvalidated spec.
#
# `.agents` keys and `reports_to` are the ONLY places a spec names an agent
# (checked at origin/main 2026-09-22: `goals`/`loops`/`pack`/`skills` carry no
# agent names, and _compose_wire_role derives --from from reports_to). If a
# future key names one, it must be added here or the rename splits the roster.
_compose_apply_name_prefix() {
  local spec="$1" p="$2"
  [[ -n "$p" ]] || { printf '%s' "$spec"; return 0; }
  jq -c --arg p "$p" '
    (.agents | keys) as $decl
    | def rn: if (. as $m | $decl | index($m)) then ($p + "-" + .) else . end;
      .agents |= with_entries(
        .value.reports_to = (
          .value.reports_to
          | if . == null then null
            elif type == "array" then map(rn)
            else rn end))
    | .agents |= with_entries(.key |= ($p + "-" + .))
  ' <<<"$spec"
}

# The longest prefix that keeps every declared name a legal agent name.
#
# THIS IS THE CONSTRAINT THE ROW'S SKETCH DID NOT ACCOUNT FOR. `valid_name` caps
# an agent at 16 characters, so "default the prefix to the template slug" is not
# implementable for most rosters: `content-studio-editor` is 21 characters and
# `compose up` would warn-and-skip the whole team. Measured over the six shipped
# and fixture templates, the full slug overflows for 26 of 35 declared agents.
#
# So the budget is computed from the roster: 16 - 1 (the dash) - the longest name
# that is legal TODAY. Names that are already illegal (eng-studio ships
# `eng_manager`, `release_manager`, `doc_engineer` -- underscores, which
# valid_name has never accepted) are excluded from the budget on purpose: they are
# skipped by `up` with or without a prefix, so letting them shrink the namespace
# would punish every other agent for a defect in one template. Prints 0 when no
# prefix can fit, which is the caller's signal to refuse rather than to truncate.
_compose_prefix_budget() {
  local longest
  longest=$(jq -r '[ .agents | keys[] | select(test("^[a-z][a-z0-9-]{0,15}$")) | length ]
                   | max // 0' <<<"$1" 2>/dev/null) || longest=0
  [[ "$longest" =~ ^[0-9]+$ ]] || longest=0
  local budget=$(( 16 - 1 - longest ))
  (( budget < 0 )) && budget=0
  printf '%s' "$budget"
}

# The default namespace for a slug: its letters and digits, truncated to whatever
# the roster's budget allows. Deterministic in (slug, roster), which is what makes
# a re-import idempotent -- the same template resolves to the same prefix, so the
# second run adopts the roster it created rather than provisioning a third copy.
# Empty when nothing fits.
_compose_default_prefix() {
  local slug="$1" spec="$2" budget base
  budget=$(_compose_prefix_budget "$spec")
  (( budget > 0 )) || { printf ''; return 0; }
  # A unix user name must START WITH A LETTER, so the leading digits of a slug
  # like `5dive-team` are dropped rather than carried into `5diveteam-vesper`,
  # which valid_name refuses for a reason that has nothing to do with length.
  base=$(printf '%s' "$slug" | tr -cd 'a-z0-9')
  while [[ -n "$base" && "${base:0:1}" =~ [0-9] ]]; do base="${base:1}"; done
  printf '%s' "${base:0:budget}"
}

# The declared names a prefix would push past valid_name's 16-character cap,
# comma-joined. Empty means the prefix fits.
#
# A separate function, and not three lines inline at the call site, because
# `cmd_compose_up` gates on root before it reaches them — so inlined, the one
# refusal that stops a TRUNCATED name (which is a different agent) being
# provisioned could only be graded by a harness running as root, and would not
# have been. Names that are already illegal are excluded for the same reason
# _compose_prefix_budget excludes them: a prefix does not make them worse.
_compose_prefix_overflow() {
  jq -r --arg p "$2" '
    [ .agents | keys[]
      | select(test("^[a-z][a-z0-9-]{0,15}$"))
      | select((($p + "-" + .) | test("^[a-z][a-z0-9-]{0,15}$")) | not) ] | join(", ")
    ' <<<"$1" 2>/dev/null
}

# Declared names that are already on the box, newline-separated. The caller reads
# this against the PRE-run registry: an agent this run is about to create is not a
# collision with itself.
_compose_name_collisions() {
  local spec="$1" reg="$2"
  jq -r --argjson reg "$reg" '.agents | keys[] | select($reg.agents[.] != null)' <<<"$spec" 2>/dev/null
}

# DIVE-5498 — ONE PERSONA IS ONE AGENT PER BOX.
#
# Names on the box that already sit in an org: they have a manager, a direct
# report, or an org role. Newline-separated. Everything else is SOLO — a hire
# from the Mini App or `agent import` writes no agents_org row at all.
#
# Fails CLOSED: an org read that errors reports every agent on the box as bound,
# so nothing is adopted out of a chart this run could not see.
_compose_org_bound() {
  db "SELECT name FROM agents_org
        WHERE COALESCE(reports_to,'')<>'' OR COALESCE(role,'')<>''
      UNION SELECT reports_to FROM agents_org WHERE COALESCE(reports_to,'')<>'';" 2>/dev/null \
    || registry_read 2>/dev/null | jq -r '.agents | keys[]' 2>/dev/null
}

# Declared names that are already on the box AS THE SAME PERSONA and SOLO, so the
# team ADOPTS them instead of namespacing around them. "Same persona" is the
# marketplace pack the agent was imported from (registry .pack.slug) matching
# the spec's `pack:` — a bare name match is not enough, two different packs can
# share a name. "Solo" is not in <org_bound>: an agent already in another team
# is that team's, and taking it would steal a seat out of its chart (the reason
# the DIVE-4822 adopt branch never re-wires).
#
# Before this, solo `theo` + a team that declares theo made `diveteam-theo` next
# to him: two Theos, and every prose reference to "theo" pointed at the wrong one.
_compose_adoptable_solo() {
  local spec="$1" reg="$2" bound="${3:-}"
  jq -r --argjson reg "$reg" --arg bound "$bound" '
    ($bound | split("\n") | map(select(length > 0))) as $b
    | .agents | to_entries[]
    | select(.value.pack // "" | length > 0)
    | select(($reg.agents[.key].pack.slug // "") == .value.pack)
    | select(.key as $k | $b | index($k) | not)
    | .key' <<<"$spec" 2>/dev/null
}

# DIVE-5606 — ADOPT BY PERSONA, NOT BY NAME.
#
# _compose_adoptable_solo above only sees a solo agent whose NAME is the seat's
# name. Curated templates name their seats by ROLE (startup's lead is `ceo:` with
# `pack: olivia`, DIVE-5263), so solo `olivia` + `team import startup` made a
# second Olivia called `ceo`, and the whole team reported to the clone.
#
# For each declared seat whose name is NOT on the box and that declares `pack: X`,
# the candidates are the agents on the box whose registry pack slug is X and whose
# name is not itself a declared seat. DIVE-5769: solo OR already in another team —
# a persona in a team is SHARED into this one, never cloned beside it. <bound> is
# no longer a filter here; it is kept in the signature for callers. Exactly one
# candidate fills the seat under ITS OWN name; several fill nothing and are
# reported, because picking one would be a guess. A pack declared by two seats is
# skipped (one agent cannot fill both). Prints
#   {"adopt": {"<seat>": "<agent>"}, "ambiguous": [{"seat","pack","agents"}]}
_compose_seat_adoptions() {
  local spec="$1" reg="$2" bound="${3:-}"
  jq -c --argjson reg "$reg" --arg bound "$bound" '
    ($bound | split("\n") | map(select(length > 0))) as $b
    | (.agents | keys) as $decl
    | [.agents | to_entries[] | .value.pack // empty | select(length > 0)] as $packs
    | [ .agents | to_entries[]
        | select((.value.pack // "") | length > 0)
        | select($reg.agents[.key] == null)
        | .value.pack as $p
        | select([$packs[] | select(. == $p)] | length == 1)
        | { seat: .key, pack: $p,
            agents: [ ($reg.agents // {}) | to_entries[]
                      | select((.value.pack.slug // "") == $p)
                      | .key
                      | select(. as $n | $decl | index($n) | not) ] }
        | select(.agents | length > 0) ] as $c
    | { adopt: ([$c[] | select(.agents | length == 1) | {key: .seat, value: .agents[0]}] | from_entries),
        ambiguous: [$c[] | select(.agents | length > 1)] }' <<<"$spec" 2>/dev/null \
    || printf '{"adopt":{},"ambiguous":[]}'
}

# Rename the seats a {seat:agent} map names, and every reports_to edge pointing
# at them. Same two places _compose_apply_name_prefix rewrites, for the same
# reason: `.agents` keys and `reports_to` are the only places a spec names an agent.
_compose_apply_seat_map() {
  local spec="$1" map="$2"
  [[ -n "$map" && "$map" != "{}" ]] || { printf '%s' "$spec"; return 0; }
  jq -c --argjson m "$map" '
    def rn: ($m[.] // .);
    .agents |= with_entries(
        .value.reports_to = (
          .value.reports_to
          | if . == null then null elif type == "array" then map(rn) else rn end))
    | .agents |= with_entries(.key |= rn)
  ' <<<"$spec"
}

# An adopted agent keeps its OWN harness, model and effort: the seat's
# `type:`/`model:`/`effort:` were written for a seat created from scratch, and
# pinning `model: opus` onto a codex Olivia breaks her. Role, manager,
# instructions and goals still apply.
_compose_adopted_spec() {
  jq -c --arg n "$2" '.agents[$n] |= del(.model, .effort)' <<<"$1"
}

# Where `team import` records which seats it filled with an agent of another
# name, so a re-import, `team ps` and the lead lookup keep reading `ceo` as olivia.
_team_seat_map_path() { printf '%s/teams/%s.seats.json' "${STATE_DIR:-/var/lib/5dive}" "$1"; }

# Record the map after a successful `up`. Merged over what is there (an earlier
# import's seat stays recorded); an empty map writes nothing. Best-effort, like
# the project row: it may not turn an import that worked into a failure.
_team_seat_map_write() {
  local key="$1" map="$2" f cur
  [[ -n "$key" && -n "$map" && "$map" != "{}" ]] || return 0
  f=$(_team_seat_map_path "$key")
  mkdir -p "${f%/*}" 2>/dev/null || return 0
  cur=$(jq -c 'if type == "object" then . else {} end' "$f" 2>/dev/null) || cur='{}'
  [[ -n "$cur" ]] || cur='{}'
  jq -cn --argjson a "$cur" --argjson b "$map" '$a + $b' > "$f.tmp" 2>/dev/null \
    && chmod 644 "$f.tmp" 2>/dev/null && mv -f "$f.tmp" "$f" \
    || { rm -f "$f.tmp"; warn "could not record which seats were filled by agents already on the box ($f) — a re-import may not find them"; }
}

# The recorded {seat:agent} map, narrowed to entries still true: the agent is on
# the box and nothing has since taken the seat's own name. `{}` when none.
_team_seat_map_read() {
  local key="$1" reg="$2" f
  f=$(_team_seat_map_path "$key")
  [[ -n "$key" && -r "$f" ]] || { printf '{}'; return 0; }
  jq -c --argjson reg "$reg" '
    if type == "object" then with_entries(select(
        (.value | type) == "string" and $reg.agents[.value] != null and $reg.agents[.key] == null))
    else {} end' "$f" 2>/dev/null || printf '{}'
}

# ---- DIVE-5769: ONE CHARACTER, ONCE PER BOX, IN EVERY TEAM THAT NEEDS HIM ---
#
# lodar, 2026-10-07: Theo in the 5dive team, then a content team that also has
# Theo, made `content-theo` — same persona, same face, a second memory, and two
# agents answering to one name. DIVE-5498/5606 adopted only a SOLO agent, because
# an agent in a team was that team's. That was the clone.
#
# THE MODEL. Team membership is many-to-many and explicit (`team_members`, see
# _tasks_schema). The org chart stays one tree: a shared agent keeps the manager
# he already had and is NOT re-wired by the second team. In the second team he
# works that team's tasks (its project, its folder) and answers to his manager
# INSIDE that team (`team_members.reports_to`). If he LEADS the second team, its
# members report to him in the org tree as well, and he still reports to his
# first team's manager — the chart stays a tree, reporting flows up through him.

# Declared names on the box AS THE SAME PERSONA (registry pack slug == the seat's
# `pack:`), solo or in a team. The superset of _compose_adoptable_solo.
_compose_same_persona() {
  local spec="$1" reg="$2"
  jq -r --argjson reg "$reg" '
    .agents | to_entries[]
    | select(.value.pack // "" | length > 0)
    | select(($reg.agents[.key].pack.slug // "") == .value.pack)
    | .key' <<<"$spec" 2>/dev/null
}

# The teams <agent> is a member of, one key per line.
_team_member_teams() {
  db "SELECT team FROM team_members WHERE agent=$(sqlq "$1") ORDER BY rowid;" 2>/dev/null
}

# Is <agent> already a member of <team>?
_team_is_member() {
  [[ "$(db "SELECT 1 FROM team_members WHERE team=$(sqlq "$1") AND agent=$(sqlq "$2");" 2>/dev/null)" == "1" ]]
}

# Freeze every team that has no membership rows yet into explicit rows, from the
# rule every surface used until now: the org subtree under the team's lead, an
# agent claimed by one team not claimed again, oldest team first. Run BEFORE an
# import wires anybody, because sharing an agent changes what a subtree means: a
# Theo in team A who comes to lead team B pulls B's members under A's lead, and a
# team still derived from its subtree would swallow them. Only teams: a project
# whose team manifest is on the box (every import since DIVE-5038 writes one), or
# <current>, the team being imported now. Best-effort.
_team_members_backfill() {
  local current="${1:-}" reg key lead
  declare -F db >/dev/null 2>&1 || return 0
  tasks_db_init 2>/dev/null || return 0
  reg=$(registry_read 2>/dev/null) || return 0
  local claimed=$'\n'
  # Agents already in an explicit team are claimed by it.
  while IFS= read -r key; do [[ -n "$key" ]] && claimed+="$key"$'\n'; done \
    < <(db "SELECT DISTINCT agent FROM team_members;" 2>/dev/null)
  while IFS=$'\t' read -r key lead; do
    [[ -n "$key" && -n "$lead" ]] || continue
    [[ "$key" == "$current" || -e "$(_team_manifest_path "$key")" ]] || continue
    [[ "$(jq --arg n "$lead" '.agents[$n] != null' <<<"$reg" 2>/dev/null)" == "true" ]] || continue
    [[ -z "$(db "SELECT 1 FROM team_members WHERE team=$(sqlq "$key") LIMIT 1;" 2>/dev/null)" ]] || continue
    local m mgr sql=""
    while IFS=$'\t' read -r m mgr; do
      [[ -n "$m" ]] || continue
      [[ "$claimed" == *$'\n'"$m"$'\n'* ]] && continue
      [[ "$(jq --arg n "$m" '.agents[$n] != null' <<<"$reg" 2>/dev/null)" == "true" ]] || continue
      [[ "$m" == "$lead" ]] && mgr=""
      sql+="INSERT OR IGNORE INTO team_members (team, agent, reports_to) VALUES ($(sqlq "$key"), $(sqlq "$m"), $(sqlq_or_null "$mgr"));"
      claimed+="$m"$'\n'
    done < <(db "WITH RECURSIVE sub(n, d) AS (
                   SELECT $(sqlq "$lead"), 0
                   UNION SELECT o.name, sub.d + 1 FROM agents_org o JOIN sub ON o.reports_to = sub.n
                    WHERE sub.d < 64)
                 SELECT s.n || char(9) || COALESCE(o.reports_to, '') FROM sub s
                   LEFT JOIN agents_org o ON o.name = s.n
                 GROUP BY s.n ORDER BY MIN(s.d), s.n;" 2>/dev/null)
    [[ -n "$sql" ]] && { db "BEGIN; ${sql} COMMIT;" >/dev/null 2>&1 || true; }
  done < <(db "SELECT key || char(9) || COALESCE(lead_agent,'') FROM projects
               WHERE COALESCE(lead_agent,'') <> '' ORDER BY created_at, rowid;" 2>/dev/null)
  return 0
}

# Record every member of <team> from the roster that is now up (final names), the
# lead with no manager. Upsert: a re-import re-states the team-local manager.
_team_members_write() {
  local key="$1" spec="$2" reg n mgr sql=""
  [[ -n "$key" && -n "$spec" ]] || return 0
  declare -F db >/dev/null 2>&1 || return 0
  tasks_db_init 2>/dev/null || return 0
  reg=$(registry_read 2>/dev/null) || return 0
  while IFS=$'\t' read -r n mgr; do
    [[ -n "$n" ]] || continue
    [[ "$(jq --arg n "$n" '.agents[$n] != null' <<<"$reg" 2>/dev/null)" == "true" ]] || continue
    sql+="INSERT INTO team_members (team, agent, reports_to) VALUES ($(sqlq "$key"), $(sqlq "$n"), $(sqlq_or_null "$mgr"))
          ON CONFLICT(team, agent) DO UPDATE SET reports_to=excluded.reports_to;"
  done < <(jq -r '.agents | to_entries[]
                  | "\(.key)\t\(.value.reports_to // "" | if type == "array" then (.[0] // "") else . end)"' <<<"$spec" 2>/dev/null)
  [[ -n "$sql" ]] || return 0
  db "BEGIN; ${sql} COMMIT;" >/dev/null 2>&1 \
    || warn "team '$key' is up, but who is in it could not be recorded — surfaces fall back to its org chart"
}

# The lines that fence a shared agent's added team block, so `team leave` and
# `team rm` take exactly that block back out of his instructions.
_team_share_marker() {
  if [[ "${2:-}" == end ]]; then printf '<!-- /5dive team: %s -->' "$1"; else printf '<!-- 5dive team: %s -->' "$1"; fi
}

# Remove <team>'s added block from <agent>'s instructions. Read and written AS the
# agent, like _compose_rename_persona_file. Silent when there is none.
_team_strip_share_block() {
  local team="$1" name="$2" type md old new beg end
  type=$(registry_read 2>/dev/null | jq -r --arg n "$name" '.agents[$n].type // "claude"' 2>/dev/null) || type=claude
  md=$(persona_target "$name" "$type" 2>/dev/null) || return 0
  old=$(sudo -u "agent-${name}" cat "$md" 2>/dev/null) || return 0
  beg=$(_team_share_marker "$team"); end=$(_team_share_marker "$team" end)
  [[ "$old" == *"$beg"* ]] || return 0
  new=$(awk -v b="$beg" -v e="$end" '$0 == b {skip=1; next} skip && $0 == e {skip=0; next} !skip' <<<"$old")
  printf '%s\n' "$new" | sudo -u "agent-${name}" tee "$md" >/dev/null 2>&1 \
    && step "[$name] team '$team' taken out of his instructions" \
    || warn "[$name] could not take team '$team' out of $md — his instructions still mention it"
}

# 5dive team leave <team> <agent> — "Remove from this team". He stays in every
# other team, with his memory and chat. A team's lead leaves only with the team
# (`team rm`): the team is read from its lead, and the lead holds its channel.
_team_leave() {
  local team="" agent="" a
  for a in "$@"; do
    case "$a" in
      --json) ;;
      -h|--help) printf 'usage: 5dive team leave <team> <agent>\n  Take <agent> out of one team; he stays in his other teams. Firing him everywhere is: 5dive agent rm <agent>\n' >&2; return 0 ;;
      -*) fail "$E_USAGE" "unknown flag: $a (usage: 5dive team leave <team> <agent>)" ;;
      *) if [[ -z "$team" ]]; then team="$a"; elif [[ -z "$agent" ]]; then agent="$a"; else fail "$E_USAGE" "usage: 5dive team leave <team> <agent>"; fi ;;
    esac
  done
  [[ -n "$team" && -n "$agent" ]] || fail "$E_USAGE" "usage: 5dive team leave <team> <agent>"
  tasks_db_init
  local lead tmgr omgr others
  [[ -n "$(db "SELECT 1 FROM projects WHERE key=$(sqlq "$team");")" ]] || fail "$E_NOT_FOUND" "no team '$team' on this box"
  _team_members_backfill "$team" || true
  lead=$(db "SELECT COALESCE(lead_agent,'') FROM projects WHERE key=$(sqlq "$team");" | head -1)
  _team_is_member "$team" "$agent" || fail "$E_NOT_FOUND" "$agent is not in team '$team'"
  [[ "$agent" != "$lead" ]] || fail "$E_CONFLICT" "$agent leads team '$team' — a lead leaves only with the team. Remove the team (5dive team rm $team); $agent stays in any other team he is in."
  tmgr=$(db "SELECT COALESCE(reports_to,'') FROM team_members WHERE team=$(sqlq "$team") AND agent=$(sqlq "$agent");" | head -1)
  omgr=$(db "SELECT COALESCE(reports_to,'') FROM agents_org WHERE name=$(sqlq "$agent");" | head -1)
  others=$(db "SELECT team FROM team_members WHERE agent=$(sqlq "$agent") AND team<>$(sqlq "$team") ORDER BY rowid;" | paste -sd', ' -)
  local sql=""
  # His reports inside this team move up to his manager in it (DIVE-5609's rule).
  sql+="UPDATE team_members SET reports_to=$(sqlq_or_null "$tmgr") WHERE team=$(sqlq "$team") AND reports_to=$(sqlq "$agent");"
  if [[ -n "$tmgr" ]]; then
    sql+="UPDATE agents_org SET reports_to=$(sqlq "$tmgr"), updated_at=datetime('now')
           WHERE reports_to=$(sqlq "$agent")
             AND name IN (SELECT agent FROM team_members WHERE team=$(sqlq "$team"))
             AND name NOT IN (SELECT agent FROM team_members WHERE team<>$(sqlq "$team")
                               AND reports_to=$(sqlq "$agent"));"
  fi
  # His own reporting line, if it ran through this team: to his manager in a team
  # he is still in, else none (he is then on his own).
  if [[ -n "$omgr" ]] && _team_is_member "$team" "$omgr"      && [[ -z "$(db "SELECT 1 FROM team_members WHERE agent=$(sqlq "$omgr") AND team IN
                      (SELECT team FROM team_members WHERE agent=$(sqlq "$agent") AND team<>$(sqlq "$team")) LIMIT 1;")" ]]; then
    local next
    next=$(db "SELECT COALESCE(reports_to,'') FROM team_members WHERE agent=$(sqlq "$agent") AND team<>$(sqlq "$team") ORDER BY rowid LIMIT 1;" | head -1)
    sql+="UPDATE agents_org SET reports_to=$(sqlq_or_null "$next"), updated_at=datetime('now') WHERE name=$(sqlq "$agent");"
  fi
  sql+="DELETE FROM team_members WHERE team=$(sqlq "$team") AND agent=$(sqlq "$agent");"
  db "BEGIN; ${sql} COMMIT;" || fail "$E_GENERIC" "could not take $agent out of team '$team'"
  _team_strip_share_block "$team" "$agent" || true
  _team_handoff_revoke "$team" "$agent" || true
  local _where=" — still in ${others}"
  [[ -n "$others" ]] || _where=" — he is now on his own (fire him with: 5dive agent rm $agent)"
  ok "$agent left team '$team'${_where}" \
     '{team:$t, agent:$a, still_in:($o | split(", ") | map(select(length > 0)))}' \
     --arg t "$team" --arg a "$agent" --arg o "$others"
}

# 5dive team rm <team> — "Remove team", the RECORD only: nobody is fired. Who is
# in it is forgotten and the team's lead is cleared, so no surface shows the team
# any more; its task list stays. The caller fires the members who are in no other
# team first (`agent rm`); a member, or a lead, who is in another team stays.
_team_rm() {
  local team="" a
  for a in "$@"; do
    case "$a" in
      --json) ;;
      -h|--help) printf 'usage: 5dive team rm <team>\n  Forget a team (its members and lead). Fires nobody: fire members with 5dive agent rm <name>.\n' >&2; return 0 ;;
      -*) fail "$E_USAGE" "unknown flag: $a (usage: 5dive team rm <team>)" ;;
      *) [[ -z "$team" ]] && team="$a" || fail "$E_USAGE" "usage: 5dive team rm <team>" ;;
    esac
  done
  [[ -n "$team" ]] || fail "$E_USAGE" "usage: 5dive team rm <team>"
  tasks_db_init
  [[ -n "$(db "SELECT 1 FROM projects WHERE key=$(sqlq "$team");")" ]] || fail "$E_NOT_FOUND" "no team '$team' on this box"
  _team_members_backfill "$team" || true
  local members m kept=""
  members=$(db "SELECT agent FROM team_members WHERE team=$(sqlq "$team") ORDER BY rowid;")
  db "BEGIN;
      DELETE FROM team_members WHERE team=$(sqlq "$team");
      UPDATE projects SET lead_agent=NULL WHERE key=$(sqlq "$team");
      COMMIT;" || fail "$E_GENERIC" "could not remove team '$team'"
  local reg; reg=$(registry_read 2>/dev/null || echo '{}')
  while IFS= read -r m; do
    [[ -n "$m" ]] || continue
    [[ "$(jq --arg n "$m" '.agents[$n] != null' <<<"$reg")" == "true" ]] || continue
    _team_strip_share_block "$team" "$m" || true
    kept+="${kept:+, }$m"
  done <<<"$members"
  ok "team '$team' removed${kept:+ — still on this box: ${kept}}" \
     '{team:$t, kept:($k | split(", ") | map(select(length > 0)))}' --arg t "$team" --arg k "$kept"
}

# An agent who is already in another team takes this team's ROLE as an added
# block of his instructions, and this team's seeded goals. Nothing else: no
# model/effort (his own harness stays), no org edge (his reporting line stays).
_compose_share_role() {
  local spec="$1" name="$2" spec_dir="$3" team="$4"
  local mgr g
  _compose_write_role_md "$spec" "$name" "$spec_dir" "$team"
  mgr=$(jq -r --arg n "$name" '.agents[$n].reports_to // empty | if type=="array" then (.[0] // "") else . end' <<<"$spec")
  while IFS= read -r g; do
    [[ -n "$g" ]] || continue
    if [[ "${_COMPOSE_QUEUE_GOALS:-0}" == "1" ]]; then
      _COMPOSE_GOAL_LINES+=("${name}"$'\x1f'"${mgr}"$'\x1f'"${g}")
    else
      _compose_seed_goal "$name" "$mgr" "$g" "$(_compose_self)" ""
    fi
  done < <(jq -r --arg n "$name" '(.agents[$n].goals // [])[]' <<<"$spec")
}

# Rewrite every place prose ADDRESSES a renamed agent (stdin -> stdout) through
# a {old:new} map. Members are often named with plain words (outreach, creative,
# scout, editor), so a bare word is never renamed: "partner outreach" and "ad
# creative" are prose, not the agents. Only an address moves:
#   `theo`   @theo   agent send theo   --to=theo / --manager theo (and --reports-to,
#   --assignee, --agent)   task assign <id> theo / assign DIVE-1 theo
# The name must end there (not inside `theo-bot`, `theo.md` or a@theo.com), so a namespaced
# `p-theo` is not touched again and a re-run is a no-op.
_compose_rename_text() {
  local map="$1"
  jq -Rjs --argjson m "$map" '
    "(?<pre>(?<![A-Za-z0-9_.])@|\\bagent\\s+send\\s+|--(?:to|manager|reports-to|assignee|agent)(?:=|\\s+)|\\btask\\s+assign\\s+(?:\\S+\\s+)?|\\bassign\\s+(?:[A-Z]+-[0-9]+|<[^>\\s]+>)\\s+)" as $addr
    | reduce ($m | to_entries[]) as $e (.;
        gsub("`" + $e.key + "`"; "`" + $e.value + "`")
        | gsub($addr + $e.key + "(?![A-Za-z0-9_-]|\\.[A-Za-z0-9])"; "\(.pre)" + $e.value))'
}

# The {old:new} map a prefix applies to a roster (DIVE-5498: so the text
# instructions and pack CLAUDE.md say the names the org chart says).
_compose_prefix_map() {
  jq -c --arg p "$2" '[.agents | keys[] | {key: ., value: ($p + "-" + .)}] | from_entries' <<<"$1" 2>/dev/null
}

# Apply the rename map to an imported agent's instructions file in place. Read
# and written AS the agent — the same posture persona_append_block takes.
_compose_rename_persona_file() {
  local name="$1" type="$2" map="$3" md old new
  local user="agent-${name}"
  md=$(persona_target "$name" "$type" 2>/dev/null) || return 0
  old=$(sudo -u "$user" cat "$md" 2>/dev/null) || return 0
  new=$(printf '%s' "$old" | _compose_rename_text "$map") || return 1
  [[ "$new" == "$old" ]] && return 0
  printf '%s\n' "$new" | sudo -u "$user" tee "$md" >/dev/null 2>&1 \
    && step "[$name] teammate names in $md rewritten to this team's namespace" \
    || warn "[$name] could not rewrite teammate names in $md — it may still name the un-namespaced agents"
}

# DIVE-7080: `prefer_type:` — the harness a seat should run on when this box can
# sign it in there. Pixel (Dropshipping Team) makes real product pictures only on
# Codex; on a box with no ChatGPT sign-in she came up on Claude and drew icons in
# code. The template stays harness-agnostic (lodar, 2026-10-21): nothing is
# forced, the seat moves only onto an account that already serves the harness.
#
# _compose_prefer_account <type> <seat account> — the account the seat would run
# <type> on, printed, rc 0; rc 1 when there is none. A seat that names its account
# (the template, or `--auth-profile=` on the import) keeps it: the owner chose it.
# Otherwise the first account signed in to <type>. The box's shared login is not
# looked at: an import always binds a named account, so it could not be used.
_compose_prefer_account() {
  local t="$1" acct="${2:-}" h d p
  lazy_need switch_account_harness
  if [[ -n "$acct" ]]; then
    h=$(switch_account_harness "$acct" 2>/dev/null) || h=""
    [[ "$h" == "$t" || "$h" == both ]] || return 1
    printf '%s\n' "$acct"; return 0
  fi
  [[ -n "${AUTH_PROFILES_DIR:-}" && -d "${AUTH_PROFILES_DIR:-}" ]] || return 1
  for d in "${AUTH_PROFILES_DIR}"/*/; do
    [[ -d "$d" ]] || continue
    p=$(basename "$d")
    valid_profile_name "$p" || continue
    h=$(switch_account_harness "$p" 2>/dev/null) || h=""
    [[ "$h" == "$t" || "$h" == both ]] || continue
    printf '%s\n' "$p"; return 0
  done
  return 1
}

# Rewrite every seat with a `prefer_type:` it is not already on. Moved: `.type`,
# `.auth_profile`, `.prefer_applied` (the import forwards --type for it) and the
# Claude-only pins dropped, as `--type=` does for the roster. Not moved:
# `.prefer_missed`, for the summary's one step. A roster `--type=` wins and this
# is not called. Prints the spec.
_compose_apply_prefer_type() {
  local spec="$1" name t cur acct moved=() missed=()
  while IFS=$'\t' read -r name t cur acct; do
    [[ -n "$name" && "$t" != "$cur" ]] || continue
    if acct=$(_compose_prefer_account "$t" "$acct"); then
      moved+=("$name"$'\t'"$acct")
    else
      missed+=("$name")
    fi
  done < <(jq -r '.agents | to_entries[] | select((.value.prefer_type // "") != "")
                  | [.key, .value.prefer_type, (.value.type // "claude"), (.value.auth_profile // "")] | @tsv' <<<"$spec")
  jq --argjson mv "$(printf '%s\n' "${moved[@]+"${moved[@]}"}" | jq -R 'select(length>0) | split("\t") | {(.[0]): .[1]}' | jq -sc 'add // {}')" \
     --argjson ms "$(printf '%s\n' "${missed[@]+"${missed[@]}"}" | jq -R 'select(length>0)' | jq -sc .)" "$_COMPOSE_NONCLAUDE_PINS_JQ"'
    .agents |= with_entries(.key as $k |
      if $mv[$k] != null then
        .value.type = .value.prefer_type | .value.auth_profile = $mv[$k] | .value.prefer_applied = true
        | if .value.type == "claude" then . else nonclaude_pins(.value.type) end
      elif ($ms | index($k)) != null then .value.prefer_missed = true
      else . end)
  ' <<<"$spec"
}

# DIVE-7152: a plain seat (no pack) that names no account, no key and no
# preferred harness goes to the login the owner added last, and its harness
# follows that login, as a pack seat does in cmd_import. Only claude <-> codex,
# the pair a roster's seats move between (prefer_type above); the Claude-only
# pins are dropped as there. A pack seat is left to cmd_import, which knows the
# harnesses its pack lands on. Prints the spec, unchanged with no login added.
# DIVE-8481: a Gemini default is skipped (a plain seat never moves onto
# antigravity), so the answer is the one it was before Gemini was counted.
_compose_apply_newest_login() {
  local spec="$1"
  lazy_need account_default_v
  account_default_v "claude codex grok" || { printf '%s\n' "$spec"; return 0; }
  [[ "$ACCOUNT_DEFAULT_TYPE" == claude || "$ACCOUNT_DEFAULT_TYPE" == codex ]] \
    || { printf '%s\n' "$spec"; return 0; }
  jq --arg a "$ACCOUNT_DEFAULT_ACCOUNT" --arg t "$ACCOUNT_DEFAULT_TYPE" "$_COMPOSE_NONCLAUDE_PINS_JQ"'
    .agents |= with_entries(
      if ((.value.pack // "") == "") and ((.value.pack_file // "") == "")
         and ((.value.auth_profile // "") == "")
         and ((.value.provider // "") == "") and ((.value.api_key // "") == "")
         and ((.value.prefer_type // "") == "")
         and (((.value.type // "claude") == "claude") or (.value.type == "codex"))
      then
        .value.auth_profile = $a
        | if (.value.type // "claude") == $t then .
          else
            .value.type = $t
            | if $t == "claude" then
                (if ((.value.model // "") != "") and ((.value.model | test("^(opus|sonnet|fable|haiku)$|^claude-")) | not)
                 then .value |= del(.model) else . end)
              else nonclaude_pins($t)
              end
          end
      else . end)
  ' <<<"$spec"
}

_compose_prefer_label() {
  case "$1" in codex) printf 'ChatGPT (Codex)' ;; claude) printf 'Claude' ;; *) printf '%s' "$1" ;; esac
}

# The step that moves <name> onto <type> later, for a box with no sign-in for it:
# sign in once, then move the seat onto that account.
_compose_prefer_hint() {
  local name="$1" t="$2" acct="chatgpt"
  [[ "$t" == codex ]] || acct="claude"
  printf 'sudo 5dive account login %s --type=%s && sudo 5dive agent switch %s --to=%s --account=%s\n' \
    "$acct" "$t" "$name" "$t" "$acct"
}

_compose_type_override_pins() {
  local spec="$1" t="$2"
  [[ "$t" == "claude" ]] && { printf ''; return 0; }
  # DIVE-9623: an effort a codex seat keeps (see nonclaude_pins) is not dropped.
  jq -r --arg t "$t" '[ .agents | to_entries[]
           | select(((.value.model // "") | test("^(opus|sonnet|fable|haiku)$|^claude-"))
                    or (((.value.effort // "") | tostring) as $e
                        | ($e | length > 0)
                          and (($t != "codex") or ($e | test("^(low|medium|high|xhigh|max)$") | not))))
           | .key ] | join(", ")' <<<"$spec"
}

# Re-exec self via bash so we work whether the script was installed (+x) or
# invoked from a source checkout (no +x).
_compose_self() { realpath "${BASH_SOURCE[0]}"; }

# DIVE-4093 — a Distribution import must say whether authenticated-browser
# adapters are usable. The manifest declares only `browser: optional`; the CLI
# owns the fixed probe, so a marketplace YAML can never make us execute an
# arbitrary command. Empty means the team did not declare this capability.
_compose_browser_mode() {
  local spec="$1" self="$2" declared
  declared=$(jq -r '.team.capabilities.browser // empty' <<<"$spec" 2>/dev/null)
  [[ -n "$declared" ]] || { printf ''; return 0; }
  if bash "$self" browser --help </dev/null >/dev/null 2>&1; then
    printf 'browser+api'
  else
    printf 'api-only'
  fi
}

# DIVE-7075 — a team that declares the browser comes up ABLE to browse.
#
# `browser: optional` used to buy one log line ("publishing=api-only"), and the
# Dropshipping Team's Clicker, whose whole job is the browser, came up without
# one. Now the import adds the plugin BEFORE any seat is created, so each seat
# gets its store at create (DIVE-5478), and the end of the run names the one line
# a person runs for the box stack (only a person installs it, DIVE-6112).
#
# The template names the capability, never a source: the plugin is our own
# (--official-only). A failed add is not fatal, the same posture as
# _compose_requires_preflight: the team still comes up, and the warning names the
# two commands that finish the job.
#
# Prints one word: present | added | failed; nothing when the team declares no browser.
_compose_ensure_browser() {  # <spec> <self>
  local spec="$1" self="$2" out rc=0
  [[ -n "$(jq -r '.team.capabilities.browser // empty' <<<"$spec" 2>/dev/null)" ]] || return 0
  if bash "$self" browser --help </dev/null >/dev/null 2>&1; then
    step "browser: the plugin is on, so each agent of this team gets its browser at create"
    echo present; return 0
  fi
  step "browser: this team uses one, so the browser plugin goes on first and each agent gets its browser at create"
  out=$(bash "$self" plugin add browser --yes --official-only </dev/null 2>&1) || rc=$?
  if (( rc == 0 )) && bash "$self" browser --help </dev/null >/dev/null 2>&1; then
    echo added
  else
    warn "could not add the browser plugin (exit $rc: $(tail -n 1 <<<"$out")). The team comes up without a browser; give it one with: sudo 5dive plugin add browser && sudo 5dive browser setup"
    echo failed
  fi
  return 0
}

cmd_compose_up() {
  local file="" type_override="" name_prefix="" start_now=0 _COMPOSE_LANG="" auth_profile=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -f|--file)    file="$2"; shift ;;
      --file=*)     file="${1#--file=}" ;;
      --type=*)     type_override="${1#--type=}" ;;
      --type)       type_override="$2"; shift ;;
      # DIVE-7074: the account for every seat that names none.
      --auth-profile=*) auth_profile="${1#--auth-profile=}" ;;
      --auth-profile)   auth_profile="$2"; shift ;;
      # DIVE-4822: the roster's namespace. `up` owns APPLYING it; `team import`
      # owns CHOOSING it (that is where the template slug lives, and the slug is
      # the default). Omit it and nothing changes -- the same posture --type takes.
      --prefix=*)   name_prefix="${1#--prefix=}" ;;
      --prefix)     name_prefix="$2"; shift ;;
      # DIVE-5729: skip the lead's plan-first hold and start seeded work at once.
      --start-now)  start_now=1 ;;
      # DIVE-6484: the owner's language, for the kickoff the owner sees.
      --lang=*)     _COMPOSE_LANG="${1#--lang=}" ;;
      --lang)       _COMPOSE_LANG="$2"; shift ;;
      -h|--help)
        cat >&2 <<HELP
usage: 5dive up [-f file] [--type=<harness>] [--auth-profile=<account>]
                [--prefix=<p>] [--start-now] [--lang=ru|en|zh]
  Bring up agents declared in 5dive.yaml. Idempotent — existing agents are
  left alone, missing ones are created and started.
  Default file: 5dive.yaml or 5dive.yml in the current directory.

  --prefix=<p>      Name the whole roster <p>-<name>, so a second team can come
                    up on a box that already uses the declared names. Rewrites
                    the reports_to edges with it, so the roster keeps its shape
                    and gets its own org root. Agent names are capped at 16
                    characters, so a prefix that would overflow one is refused
                    rather than truncated.

  --start-now       On a team's first start, seeded goals and loops normally
                    wait behind the lead's plan until the owner says yes
                    (5dive team plan / start / decline). This starts them at
                    once instead, as before.

  --lang=ru|en|zh   The owner's language: the kickoff they see is titled in
                    it, and the lead is told to write to them in it. Without
                    it: the spec's lang:, else the lead's paired chat, else en.

  --type=<harness>  Create the WHOLE roster on this harness, overriding the
                    spec's type:/defaults.type:. Known: ${!TYPE_BIN[*]}.
                    Claude-only model pins are dropped when the target is not
                    claude, effort pins unless it is codex. Omit the flag and
                    nothing changes.

  --auth-profile=<account>
                    Sign every seat that names no account of its own in on this
                    account (see: 5dive account list). A seat with its own
                    auth_profile: or its own API key keeps it.
HELP
        return 0 ;;
      *) fail "$E_USAGE" "unknown flag: $1" ;;
    esac
    shift
  done
  if [[ -n "$_COMPOSE_LANG" && -z "$(_compose_kickoff_lang_norm "$_COMPOSE_LANG")" ]]; then
    fail "$E_USAGE" "unknown --lang: $_COMPOSE_LANG (known: ru, en, zh)"
  fi
  # DIVE-3998: reject an unknown harness HERE — before the spec is read and
  # before ensure_state touches anything. Left to `agent create`, a typo'd
  # --type fails once per agent, midway through a partly-provisioned roster.
  if [[ -n "$type_override" ]]; then
    is_known_type "$type_override" \
      || fail "$E_NOT_FOUND" "unknown --type: $type_override (known: ${!TYPE_BIN[*]})"
  fi
  if [[ -n "$auth_profile" ]]; then
    valid_profile_name "$auth_profile" \
      || fail "$E_VALIDATION" "invalid --auth-profile '$auth_profile' (lowercase letters/digits/_-, start letter, <=32 chars)"
  fi
  # DIVE-4822: the prefix's own shape, checked before the spec is read. The
  # per-name LENGTH check needs the roster and happens after the parse.
  if [[ -n "$name_prefix" ]]; then
    [[ "$name_prefix" =~ ^[a-z][a-z0-9]*$ ]] \
      || fail "$E_VALIDATION" "bad --prefix '$name_prefix' — a namespace is lowercase letters and digits, starting with a letter (it becomes the first part of every agent's unix user name)"
  fi
  if [[ -z "$file" ]]; then
    file=$(_compose_default_file) \
      || fail "$E_NOT_FOUND" "no 5dive.yaml or 5dive.yml in $(pwd) — pass -f <file>"
  fi
  [[ -f "$file" ]] || fail "$E_NOT_FOUND" "spec file not found: $file"
  ensure_state

  local spec spec_dir self
  spec=$(_compose_parse "$file") || fail "$E_VALIDATION" "spec parse failed"
  if [[ -n "$type_override" ]]; then
    local _pins
    _pins=$(_compose_type_override_pins "$spec" "$type_override")
    spec=$(_compose_apply_type_override "$spec" "$type_override") \
      || fail "$E_VALIDATION" "could not apply --type=$type_override to the spec"
    step "harness override: creating the whole roster as '$type_override'"
    if [[ -n "$_pins" ]]; then
      warn "dropped model/effort pins not valid on '$type_override': $_pins — the harness default applies; set one later with: 5dive agent config <name> set model=<id>"
    fi
  fi
  if [[ -n "$auth_profile" ]]; then
    spec=$(_compose_apply_auth_profile "$spec" "$auth_profile") \
      || fail "$E_VALIDATION" "could not apply --auth-profile=$auth_profile to the spec"
    step "account: every seat that names none signs in on '$auth_profile'"
  fi
  # DIVE-6088: all pack links answer, or nothing is created. `team import` has
  # already checked them before its own first write, and says so.
  if [[ "${_COMPOSE_PACK_URLS_CHECKED:-0}" != 1 ]]; then
    local _pf
    _pf=$(_compose_preflight_pack_urls "$spec") || fail "$E_VALIDATION" "${_pf} — no agent was created"
  fi
  local _pff
  _pff=$(_compose_preflight_pack_files "$spec" "$(realpath "$(dirname "$file")")") \
    || fail "$E_VALIDATION" "${_pff} — no agent was created"
  # DIVE-4822: namespace the roster BEFORE anything reads it — the preflight, the
  # create loop and the loops pass must all see ONE set of names, or half the run
  # provisions `ceo` and the other half looks for `start-ceo`. Refuse on overflow
  # rather than truncate: a truncated name is a DIFFERENT agent, and silently
  # provisioning one is the same class of defect as the silent adoption this row
  # exists to stop.
  local COMPOSE_NAME_MAP="" _seat_applied='{}'
  # DIVE-5606: seats `team import` filled with an agent of ANOTHER name (startup's
  # `ceo` seat -> solo olivia). Renamed here, before anything reads the spec, and
  # the same map rewrites every teammate's ADDRESSES (instructions, pack
  # CLAUDE.md), so nobody is told to `agent send ceo`. Never combined with a
  # prefix: under a namespace nothing is adopted, and `team import` passes one or
  # the other.
  if [[ -z "$name_prefix" && -n "${COMPOSE_SEAT_MAP:-}" && "${COMPOSE_SEAT_MAP}" != "{}" ]]; then
    spec=$(_compose_apply_seat_map "$spec" "$COMPOSE_SEAT_MAP") \
      || fail "$E_VALIDATION" "could not apply the adopted seats to the spec"
    COMPOSE_NAME_MAP="$COMPOSE_SEAT_MAP"; _seat_applied="$COMPOSE_SEAT_MAP"
  fi
  if [[ -n "$name_prefix" ]]; then
    local _pfx_bad
    _pfx_bad=$(_compose_prefix_overflow "$spec" "$name_prefix")
    [[ -z "$_pfx_bad" ]] || fail "$E_VALIDATION" \
      "--prefix=$name_prefix does not fit this roster — an agent name is capped at 16 characters and these would overflow: ${_pfx_bad}. The longest prefix that fits this roster is $(_compose_prefix_budget "$spec") character(s)."
    COMPOSE_NAME_MAP=$(_compose_prefix_map "$spec" "$name_prefix") || COMPOSE_NAME_MAP=""
    spec=$(_compose_apply_name_prefix "$spec" "$name_prefix") \
      || fail "$E_VALIDATION" "could not apply --prefix=$name_prefix to the spec"
    step "namespace: the whole roster comes up as ${name_prefix}-<name>, with its own org root"
  fi
  # DIVE-7080: after the namespace, so the names it records are the final ones.
  if [[ -z "$type_override" ]]; then
    spec=$(_compose_apply_prefer_type "$spec") \
      || fail "$E_VALIDATION" "could not apply the seats' prefer_type to the spec"
    spec=$(_compose_apply_newest_login "$spec") \
      || fail "$E_VALIDATION" "could not apply the login added last to the spec"
  fi
  # DIVE-4103: what this team needs from the BOX, answered before anything is
  # provisioned. Never fatal — a missing capability names the reduced mode.
  self=$(_compose_self)
  # DIVE-7075: before the preflight reads it and before any seat is created, so
  # every seat gets its browser store at create.
  local _COMPOSE_BROWSER
  _COMPOSE_BROWSER=$(_compose_ensure_browser "$spec" "$self")
  _compose_requires_preflight "$spec"
  spec_dir=$(realpath "$(dirname "$file")")
  # DIVE-4022: named here so a loop that fails to register can print the exact
  # re-run, not a `<spec>` placeholder the user has to translate.
  local _COMPOSE_SPEC_FILE="$file"

  local reg
  reg=$(registry_read)

  # DIVE-5729: does this run hold the team's seeded work for the lead's plan?
  # Only on a FIRST start: the lead is new to the box, or joins it now (DIVE-5498
  # adoption), or its kickoff is still open from an earlier, unanswered run. A
  # re-import of a team that is already running reconciles live, as before.
  local _COMPOSE_HOLD=0 _hold_lead="" _COMPOSE_KICKOFF="" _COMPOSE_KICKOFF_NEW=0
  local _COMPOSE_QUEUE_GOALS=1
  local -a _COMPOSE_GOAL_LINES=()
  if (( ! start_now )) && _compose_spec_seeds_work "$spec"; then
    _hold_lead=$(_compose_spec_root "$spec" 2>/dev/null) || _hold_lead=""
    if [[ -z "$_hold_lead" ]]; then
      warn "this spec has no single lead (one agent that reports to nobody), so nobody can ask the owner first — its goals and loops start at once"
    else
      tasks_db_init 2>/dev/null || true
      if [[ "$(jq --arg n "$_hold_lead" '.agents[$n] != null' <<<"$reg")" != "true" ]] \
         || { [[ -n "${COMPOSE_ADOPT_REWIRE:-}" ]] && grep -qxF -- "$_hold_lead" <<<"$COMPOSE_ADOPT_REWIRE"; } \
         || { [[ -n "${COMPOSE_ADOPT_SHARE:-}" ]] && grep -qxF -- "$_hold_lead" <<<"$COMPOSE_ADOPT_SHARE"; } \
         || { grep -qxF -- "$_hold_lead" <<<"${COMPOSE_REPAIR:-}" && ! _compose_kickoff_ever "$_hold_lead"; } \
         || [[ -n "$(_compose_kickoff_open "$_hold_lead")" ]]; then
        _COMPOSE_HOLD=1
      fi
    fi
  fi

  local names created=0 started=0 skipped=0 errors=0
  # DIVE-2341: names of agents this run brought up, so the end-of-run block can
  # re-derive their self-check state. Collected here rather than parsed out of the
  # child `agent create` output — that output is a clack render and parsing it would
  # break the moment the renderer changes.
  local -a _brought_up_names=()
  local _hire_lead=""   # DIVE-8181
  [[ -n "${COMPOSE_TEAM_KEY:-}" ]] && { _hire_lead=$(_compose_spec_root "$spec" 2>/dev/null) || _hire_lead=""; }
  local -a _adopted_names=() _shared_names=()
  mapfile -t names < <(jq -r '.agents | keys[]' <<<"$spec")
  if (( ${#names[@]} == 0 )); then
    warn "spec has no agents declared"
    ok "no agents to apply" '{file:$f, created:0, started:0, skipped:0, errors:0}' --arg f "$file"
    return 0
  fi

  local name
  for name in "${names[@]}"; do
    if ! valid_name "$name"; then
      warn "[$name] invalid agent name — skipping"
      ((errors++)) || true
      continue
    fi
    local exists
    exists=$(jq --arg n "$name" '.agents[$n] != null' <<<"$reg")
    if [[ "$exists" == "true" ]] && [[ -n "${COMPOSE_PREMIUM_UPDATE:-}" && -n "${COMPOSE_TEAM_KEY:-}" ]] \
       && _team_is_member "$COMPOSE_TEAM_KEY" "$name"; then
      # DIVE-9116: the installed premium team moves to the new file's version.
      step "[$name] moving from ${COMPOSE_PREMIUM_UPDATE} to the new version — memory, channels and bot stay"
      _compose_premium_refresh_seat "$spec" "$name" "$spec_dir" "$self" || ((errors++)) || true
      if bash "$self" agent start "$name" >/dev/null 2>&1; then ((started++)) || true; else ((skipped++)) || true; fi
      continue
    fi
    if [[ "$exists" == "true" ]]; then
      # DIVE-11402: an earlier import of this team was cut; finish what it began.
      if grep -qxF -- "$name" <<<"${COMPOSE_REPAIR:-}"; then
        step "[$name] was left half set up by an import that did not finish — finishing it"
        _compose_finish_seat "$spec" "$name" "$spec_dir" "$self" || ((errors++)) || true
        grep -qxF -- "$name" <<<"${COMPOSE_REPAIR_JOINED:-}" && _adopted_names+=("$name") || _brought_up_names+=("$name")
        if bash "$self" agent start "$name" >/dev/null 2>&1; then ((started++)) || true; else ((skipped++)) || true; fi
        continue
      fi
      step "[$name] already exists — ensuring started"
      # DIVE-5498: the SAME persona, solo on this box, JOINS this team — role,
      # manager edge, reporting block and goals are applied as on create, and
      # the agent keeps its home and memory. Chosen by `team import` (it holds
      # the registry/org read); a bare `up` leaves this list empty and every
      # existing agent takes the untouched-adopt path below, as before.
      if [[ -n "${COMPOSE_ADOPT_REWIRE:-}" ]] && grep -qxF -- "$name" <<<"$COMPOSE_ADOPT_REWIRE"; then
        step "[$name] is already on this box on its own — it joins this team (no second copy)"
        _compose_wire_role "$(_compose_adopted_spec "$spec" "$name")" "$name" "$spec_dir" "$self" || true
        _adopted_names+=("$name")
        if bash "$self" agent start "$name" >/dev/null 2>&1; then
          started=$((started+1))
        else
          ((skipped++)) || true
        fi
        continue
      fi
      # DIVE-5769: the SAME persona, already in another team, is SHARED into this
      # one: no second copy, no re-wire. Chosen by `team import`, which leaves out
      # an agent already recorded in THIS team (a re-import changes nothing).
      if [[ -n "${COMPOSE_ADOPT_SHARE:-}" ]] && grep -qxF -- "$name" <<<"$COMPOSE_ADOPT_SHARE"; then
        local _also; _also=$(_team_member_teams "$name" | paste -sd', ' -)
        step "[$name] is already on this box${_also:+ in ${_also}} — the same $name joins this team too (one agent, one memory, in every team); his reporting line stays, and this team's role is added to his instructions"
        # DIVE-11402: a cut import may have added this block already.
        [[ "${COMPOSE_RESUME:-0}" == 1 ]] && _team_strip_share_block "${COMPOSE_TEAM_KEY:-this team}" "$name"
        _compose_share_role "$spec" "$name" "$spec_dir" "${COMPOSE_TEAM_KEY:-this team}" || true
        _adopted_names+=("$name"); _shared_names+=("$name")
        if bash "$self" agent start "$name" >/dev/null 2>&1; then
          ((started++)) || true
        else
          ((skipped++)) || true
        fi
        continue
      fi
      # DIVE-4822: THIS `continue` IS THE SILENT MERGE. It skips the whole
      # provisioning block below, INCLUDING _compose_wire_role and therefore the
      # `org set` edge, so an adopted name keeps whatever manager it already had
      # and this spec's reports_to is never written. That is correct for a re-run
      # of the same spec (the edge is already there) and wrong for a name that
      # belongs to somebody else's roster — and nothing in the output told the
      # difference.
      #
      # It STAYS a `continue`: re-wiring an adopted agent would let one `up` steal
      # a seat out of another team's chart, which is a worse failure than the one
      # being fixed. What changes is that it now says what it did NOT do and names
      # the manager the agent actually reports to, so a merge is legible in the
      # output instead of discovered later in `org tree`. Turning the clash into a
      # namespace, or into a refusal, is `team import`'s job.
      local _adopt_mgr _adopt_want
      _adopt_mgr=$(db "SELECT COALESCE(reports_to,'') FROM agents_org WHERE name=$(sqlq "$name");" 2>/dev/null | head -1)
      _adopt_want=$(jq -r --arg n "$name" '.agents[$n].reports_to // empty
                      | if type=="array" then (.[0] // "") else . end' <<<"$spec" 2>/dev/null)
      if [[ "${_adopt_mgr:-}" != "${_adopt_want:-}" ]]; then
        warn "[$name] adopted an agent that was ALREADY on this box — its org edge was not changed (it reports to '${_adopt_mgr:-nobody}'; this spec says '${_adopt_want:-nobody}'), and its role text and goals were not re-applied. If this is a different team that happens to use the same name, bring it up in its own namespace: 5dive team import <slug> --prefix=<p>"
      fi
      if bash "$self" agent start "$name" >/dev/null 2>&1; then
        ((started++)) || true
      else
        ((skipped++)) || true
      fi
      continue
    fi
    local agent_spec pack_slug
    agent_spec=$(jq -c --arg n "$name" '.agents[$n]' <<<"$spec")
    pack_slug=$(jq -r '.pack // empty' <<<"$agent_spec")
    # DIVE-9107: a seat whose pack is a file in a team bundle imports it too.
    local pack_file; pack_file=$(jq -r '.pack_file // empty' <<<"$agent_spec")
    # DIVE-8181: a team import's lead starts with the app's chat on (people talk
    # to the team through the lead); members stay as they were. A pack seat's
    # type is the pack's, so the import decides it there (FIVEDIVE_HIRE_CHAT).
    local hire_chat=0
    if [[ -n "${COMPOSE_TEAM_KEY:-}" && -n "$_hire_lead" && "$name" == "$_hire_lead" ]]; then
      hire_chat=lead
      if [[ -z "$pack_slug" && -z "$pack_file" ]]; then
        # The channels create would get: the spec's, else the one its token implies.
        local _lead_ch
        _lead_ch=$(jq -r 'if (.channels // "") != "" then .channels
          elif (.telegram_token // "") != "" then "telegram"
          elif (.discord_token // "") != "" then "discord" else "" end' <<<"$agent_spec")
        _lead_ch=$(hire_app_chat "$(jq -r '.type // "claude"' <<<"$agent_spec")" "$_lead_ch")
        [[ -z "$_lead_ch" ]] || agent_spec=$(jq -c --arg c "$_lead_ch" '.channels = $c' <<<"$agent_spec")
      fi
    fi
    local -a args=(); local brought_up=1 verb=create
    if [[ "$(jq -r '.prefer_applied // false' <<<"$agent_spec")" == "true" ]]; then
      step "[$name] on $(jq -r '.type' <<<"$agent_spec") with account '$(jq -r '.auth_profile' <<<"$agent_spec")': the team asks for it there, and this box is signed in to it"
    fi
    if [[ -n "$pack_slug" || -n "$pack_file" ]]; then
      # DIVE-536: spec references a character pack → import it (pack supplies
      # persona+skills+model/effort); wiring below still applies org/goals/overrides.
      verb=import
      step "[$name] importing character pack '${pack_slug:-$pack_file}'"
      mapfile -t args < <(_compose_import_args "$agent_spec" "$name" "$pack_slug" "$spec_dir" "$type_override")
      FIVEDIVE_HIRE_CHAT="$hire_chat" bash "$self" agent import "${args[@]}" || brought_up=0
      (( brought_up )) && _compose_pack_extra_skills "$agent_spec" "$name" "$self"
      # DIVE-5498: the pack's own CLAUDE.md names teammates by their bare names.
      if (( brought_up )) && [[ -n "$COMPOSE_NAME_MAP" ]]; then
        _compose_rename_persona_file "$name" "$(jq -r '.type // "claude"' <<<"$agent_spec")" "$COMPOSE_NAME_MAP" || true
      fi
    else
      step "[$name] creating"
      mapfile -t args < <(_compose_create_args "$agent_spec" "$name" "$spec_dir")
      bash "$self" agent create "${args[@]}" || brought_up=0
    fi
    if (( brought_up )); then
      ((created++)) || true
      _brought_up_names+=("$name")
      # v2 role wiring (model/effort/org/instructions/goals). Best-effort: a
      # wiring hiccup must not fail the create/import that already succeeded.
      _compose_wire_role "$spec" "$name" "$spec_dir" "$self" || true
    else
      warn "[$name] $verb failed"
      ((errors++)) || true
    fi
  done

  # DIVE-7780: a team IMPORT (COMPOSE_TEAM_KEY is set by `team import` only)
  # leaves its lead keeping context and starts every other new seat fresh. A
  # bare `up` keeps the heartbeat default for every seat, as before. Subshell:
  # with_registry_lock and warn/step must not end `up` (same reason as create).
  if [[ -n "${COMPOSE_TEAM_KEY:-}" ]] && (( ${#_brought_up_names[@]} > 0 )); then
    ( with_registry_lock _compose_team_heartbeat_fresh "$spec" "${_brought_up_names[@]}" ) || true
  fi

  # DIVE-4022 — declared loops, in a SECOND pass over the whole roster.
  #
  # Deliberately NOT folded into the create branch above, where _compose_wire_role
  # sits. Wiring runs on create only, which is right for a persona file that must
  # not double-append; it is wrong for loops. A user who adds a `loops:` block to a
  # company they already imported and re-runs `up` would get nothing — the roster
  # exists, so every agent takes the "already exists" branch and the new loops are
  # never seen. Reconciling over EVERY declared agent instead is what makes the key
  # declarative, and it is safe because _compose_loop_present makes the create
  # idempotent rather than the code path doing it.
  #
  # Ordering matters twice: after the create loop, because a loop needs its owner
  # to exist; before the summary, because the counts belong on the summary line.
  # DIVE-5729: the roster is up, so file the goals the create loop queued. Under a
  # hold, open the kickoff first and file each goal born blocked behind it. A
  # lead that is not on the box cannot ask anyone, so its team's work is NOT
  # started in its place.
  local _hold_failed=0 _held_goals=0 _hg _hg_name _hg_mgr _hg_goal
  if (( _COMPOSE_HOLD )) && ! _compose_hold_open "$_hold_lead" "$self" "$(_compose_kickoff_lang "$spec" "$_hold_lead")"; then
    _hold_failed=1
    warn "the lead '$_hold_lead' is not on this box, so it cannot ask the owner first — ${#_COMPOSE_GOAL_LINES[@]} seeded goal(s) and every declared loop were NOT filed, and nothing started. Re-run the import once '$_hold_lead' is up."
  fi
  if (( ! _hold_failed )); then
    for _hg in "${_COMPOSE_GOAL_LINES[@]+"${_COMPOSE_GOAL_LINES[@]}"}"; do
      IFS=$'\x1f' read -r _hg_name _hg_mgr _hg_goal <<<"$_hg"
      [[ "${COMPOSE_RESUME:-0}" == 1 ]] && _compose_goal_filed "$_hg_name" "$_hg_goal" && continue
      if _compose_seed_goal "$_hg_name" "$_hg_mgr" "$_hg_goal" "$self" "$_COMPOSE_KICKOFF" \
        && [[ -n "$_COMPOSE_KICKOFF" ]]; then
        _held_goals=$((_held_goals+1))
      fi
    done
  fi

  local loops_created=0 loops_existing=0 loops_errors=0
  local _lc _le _lerr _line _
  local -a _COMPOSE_LOOP_RETRY=()
  if (( ! _hold_failed )) && [[ "$(jq -r '[.agents[] | (.loops // []) | length] | add // 0' <<<"$spec" 2>/dev/null || echo 0)" != "0" ]]; then
    tasks_db_init 2>/dev/null || true
    # Re-read: `reg` above is the PRE-run registry, so every agent this run just
    # created would read as absent and its loops would be skipped.
    local _reg_after; _reg_after=$(registry_read 2>/dev/null || echo '{}')
    for name in "${names[@]}"; do
      valid_name "$name" || continue
      # An agent that is not on the box owns nothing — a loop assigned to a name
      # that failed to create is a recurring row nobody will ever run.
      [[ "$(jq --arg n "$name" '.agents[$n] != null' <<<"$_reg_after")" == "true" ]] || continue
      while IFS= read -r _line; do
        case "$_line" in
          "COUNTS "*)
            read -r _ _lc _le _lerr <<<"$_line"
            loops_created=$((loops_created + _lc))
            loops_existing=$((loops_existing + _le))
            loops_errors=$((loops_errors + _lerr)) ;;
          "RETRY "*) _COMPOSE_LOOP_RETRY+=("${_line#RETRY }") ;;
        esac
      done < <(_compose_apply_loops "$spec" "$name" "$self" "$_COMPOSE_KICKOFF")
    done
  fi
  (( _COMPOSE_HOLD && ! _hold_failed )) && _compose_hold_close "$_COMPOSE_KICKOFF"
  # A loop that would not install must NOT fail the import — same rule, and the
  # same reason, as DIVE-3994's unset bot token and DIVE-2347's failed skill: the
  # roster is up and useful, and a marketplace fetch needs the network, which the
  # one-tap dashboard import cannot assume. It is reported last instead, with the
  # exact command, and it stays out of `errors`.

  # DIVE-2341 — SAY IT LAST, OR IT WAS NOT SAID.
  #
  # `agent create` already emits a correct self-check warning per agent ("no heartbeat
  # (agent is ASLEEP — won't self-act on board work)"). This row is not about its wording.
  # It is about WHERE it lands: each create prints a full skill-install render, so the
  # warning is buried mid-scroll and then followed by a cheerful summary. On a five-role
  # `team import` the user gets five buried warnings and one green `errors=0`, and the
  # last thing they read says nothing is wrong. Measured on the content-studio template:
  # five agents created, five asleep, summary `created=5 started=0 skipped=0 errors=0`.
  #
  # So re-derive the state from the REGISTRY (the thing that defines it) and restate it
  # after the summary. Nothing new is computed and nothing can fail a create — this is
  # display only, deliberately, so it cannot regress the path it describes.
  local -a _asleep=()
  local _n _hb _reg_now=""
  if (( ${#_brought_up_names[@]} > 0 )); then
    _reg_now="$(registry_read 2>/dev/null || echo '{}')"
    for _n in "${_brought_up_names[@]}"; do
      _hb=$(jq -r --arg n "$_n" '.agents[$n].heartbeat.enabled // false' <<<"$_reg_now" 2>/dev/null || echo false)
      [[ "$_hb" == "true" ]] || _asleep+=("$_n")
    done
  fi

  # DIVE-2347 — A FAILED SKILL INSTALL IS INVISIBLE TO THE `errors` COUNTER.
  #
  # `agent create` deliberately does NOT fail when a preseeded skill won't install
  # (the agent itself is up), so the failure never reaches `errors` and the summary
  # says `errors=0` over a red line the user just watched scroll past. Measured on
  # the content-studio template, whose writer and seo roles both request a skill
  # that is not in the repo the template names: two `error:` lines, then `errors=0`.
  #
  # Same shape and same remedy as the asleep row above: re-derive from the INSTALLED
  # SET (`_skill_list_json`, the same reader `skill list` uses) rather than trusting
  # the create's exit code, and restate it after the summary. A spec entry may be
  # `owner/repo:id`, but only the bare id is ever the installed directory name.
  # Display only — it cannot regress the create path it describes.
  # >>> DIVE-2347 degraded-skill derivation (extracted verbatim by tests/compose_skill_degraded_unit.sh)
  local -a _degraded=()
  local _want _have _miss _pair _a _s _src
  gh_org >/dev/null 2>&1 || true
  for _n in "${_brought_up_names[@]+"${_brought_up_names[@]}"}"; do
    _want=$(jq -r --arg n "$_n" '(.agents[$n].skills // [])[]' <<<"$spec" 2>/dev/null || true)
    [[ -n "$_want" ]] || continue
    _have=$(_skill_list_json "$_n" 2>/dev/null | jq -r '.[].name' 2>/dev/null || true)
    while IFS= read -r _miss; do
      [[ -n "$_miss" ]] || continue
      # DIVE-6900: keep the source the entry resolves to — the retry needs it.
      _pair=$(parse_skill_spec "$_miss")
      grep -qxF -- "${_pair#* }" <<<"$_have" || _degraded+=("$_n ${_pair#* } ${_pair% *}")
    done <<<"$_want"
  done
  # <<< DIVE-2347 degraded-skill derivation

  local -a _no_ai=()
  mapfile -t _no_ai < <(_compose_no_ai "${_brought_up_names[@]+"${_brought_up_names[@]}"}")

  # DIVE-3994: the roles whose optional bot token was unset, as reported by the
  # parser. Restricted to agents this run actually brought up — a re-run over an
  # already-imported company must not re-announce a channel it did not touch.
  local _no_channel_names="" _cand
  for _cand in $(jq -r '(.channels_dropped // [])[].agent' <<<"$spec" 2>/dev/null); do
    for _n in "${_brought_up_names[@]+"${_brought_up_names[@]}"}"; do
      [[ "$_n" == "$_cand" ]] && { _no_channel_names+="${_no_channel_names:+ }$_cand"; break; }
    done
  done

  # DIVE-7080: the seats that took, or could not take, the harness their
  # template prefers. Only what this run brought up, like the channel line above.
  local -a _prefer_moved=() _prefer_missed=()
  for _n in "${_brought_up_names[@]+"${_brought_up_names[@]}"}"; do
    case "$(jq -r --arg n "$_n" '.agents[$n] | if .prefer_applied then "moved" elif .prefer_missed then "missed" else "" end' <<<"$spec" 2>/dev/null)" in
      moved)  _prefer_moved+=("$_n") ;;
      missed) _prefer_missed+=("$_n") ;;
    esac
  done

  if (( JSON_MODE )); then
    # DIVE-5606: `adopted` is what lets a hire screen say "Olivia is already on
    # your box, she leads this team" instead of counting a new CEO. `seat` is the
    # template's name for the role; `agent` is who fills it. `adopt_ambiguous`:
    # seats whose persona is on the box more than once, so none was taken.
    ok "" '{file:$f, created:($c|tonumber), started:($s|tonumber), skipped:($k|tonumber), errors:($e|tonumber), asleep:$a, skills_failed:($sf|tonumber), degraded:$d, no_ai:$na, no_channel:$nc, loops:{created:($lc|tonumber), existing:($le|tonumber), errors:($lerr|tonumber), retry:$lr}, adopted:$ad, adopt_ambiguous:$aa, prefer_type:$pt, held:(if $hk == "" then null else {lead:$hl, kickoff:$hk, goals:($hg|tonumber)} end)} + (if $br == "" then {} else {browser:$br} end)' \
      --arg br "$_COMPOSE_BROWSER" \
      --arg hk "$_COMPOSE_KICKOFF" --arg hl "$_hold_lead" --arg hg "$_held_goals" \
      --argjson ad "$(printf '%s\n' "${_adopted_names[@]+"${_adopted_names[@]}"}" | jq -R 'select(length>0)' | jq -sc \
          --argjson m "$_seat_applied" --argjson spec "$spec" \
          --argjson sh "$(printf '%s\n' "${_shared_names[@]+"${_shared_names[@]}"}" | jq -R 'select(length>0)' | jq -sc .)" \
          'map(. as $n | {agent: $n, seat: (($m | to_entries | map(select(.value == $n)) | .[0].key) // $n), role: ($spec.agents[$n].role // null), pack: ($spec.agents[$n].pack // null), shared: ($sh | index($n) != null)})')" \
      --argjson aa "${COMPOSE_SEAT_AMBIGUOUS:-[]}" \
      --argjson pt "$( { printf '%s\n' "${_prefer_moved[@]+"${_prefer_moved[@]}"}" | jq -R 'select(length>0)'
                        printf '%s\n' "${_prefer_missed[@]+"${_prefer_missed[@]}"}" | jq -R 'select(length>0)'; } \
          | jq -sc --argjson spec "$spec" 'map(. as $n | $spec.agents[$n] as $a | {agent: $n, type: $a.prefer_type, on: ($a.type // "claude"),
                account: (if $a.prefer_applied then $a.auth_profile else null end)})')" \
      --arg f "$file" --arg c "$created" --arg s "$started" --arg k "$skipped" --arg e "$errors" \
      --argjson a "$(printf '%s\n' "${_asleep[@]+"${_asleep[@]}"}" | jq -R . | jq -sc 'map(select(length>0))')" \
      --arg sf "${#_degraded[@]}" \
      --argjson d "$(printf '%s\n' "${_degraded[@]+"${_degraded[@]}"}" | jq -R 'select(length>0) | split(" ") | {agent:.[0], skill:.[1], source:.[2]}' | jq -sc .)" \
      --argjson na "$(printf '%s\n' "${_no_ai[@]+"${_no_ai[@]}"}" | jq -R . | jq -sc 'map(select(length>0))')" \
      --argjson nc "$(printf '%s\n' $_no_channel_names | jq -R . | jq -sc 'map(select(length>0))')" \
      --arg lc "$loops_created" --arg le "$loops_existing" --arg lerr "$loops_errors" \
      --argjson lr "$(printf '%s\n' "${_COMPOSE_LOOP_RETRY[@]+"${_COMPOSE_LOOP_RETRY[@]}"}" | jq -R . | jq -sc 'map(select(length>0))')"
  else
    echo "OK — applied $file: created=$created started=$started skipped=$skipped errors=$errors asleep=${#_asleep[@]} skills_failed=${#_degraded[@]} no_ai=${#_no_ai[@]} loops=${loops_created}(+${loops_existing} already there)"
    # DIVE-5729: said FIRST, because it is the thing a person who just hired a
    # team most needs to know — the team is up and is not working yet, on purpose.
    if [[ -n "$_COMPOSE_KICKOFF" ]]; then
      echo ""
      echo "── nothing has started yet: $_hold_lead sends you its plan first, and the team's goals and loops wait for your yes."
      echo "     see what is waiting:   sudo 5dive team plan $_hold_lead"
      echo "     start it all now:      sudo 5dive team start $_hold_lead"
    fi
    # DIVE-7075: the one step only a person can take, named where they look.
    if [[ "$_COMPOSE_BROWSER" == added ]]; then
      echo ""
      echo "── one step left for the browser: run once, as root:"
      echo "     sudo 5dive browser setup"
      echo "   (it installs Chrome and what it needs; each agent's browser is already set up)"
    fi
    if (( ${#_no_ai[@]} > 0 )); then
      echo ""
      echo "── ${#_no_ai[@]} agent(s) have NO AI sign-in — created, but they cannot answer yet: ${_no_ai[*]}"
      echo "     what each one needs:   sudo 5dive agent auth status --agent=<name>"
    fi
    if (( ${#_asleep[@]} > 0 )); then
      echo ""
      echo "── ${#_asleep[@]} agent(s) are ASLEEP — created, but they will not self-act on board work:"
      for _n in "${_asleep[@]}"; do
        echo "     sudo 5dive heartbeat on $_n"
      done
      echo "   (each line above is the exact command; nothing else is needed)"
    fi
    if (( ${#_degraded[@]} > 0 )); then
      echo ""
      echo "── ${#_degraded[@]} skill(s) FAILED to install — those agents are up but DEGRADED:"
      for _n in "${_degraded[@]}"; do
        read -r _a _s _src <<<"$_n"
        echo "     $(_compose_skill_hint "$_a" "$_s" "$_src")"
      done
      echo "   (if a skill is missing from its source repo, the spec is wrong — not your box)"
    fi
    # DIVE-3994: ONE line for the agents that came up without a channel because
    # their optional bot token was not set, and the exact command to add one.
    # Same "say it last" reason as the two blocks above.
    if [[ -n "$_no_channel_names" ]]; then
      echo ""
      echo "── agent(s) created WITHOUT a channel (no bot token was set): $_no_channel_names"
      for _n in $_no_channel_names; do
        echo "     sudo 5dive agent config $_n set telegram.token=<bot-token> && sudo 5dive agent config $_n set channels=telegram"
      done
    fi
    # DIVE-7080: a seat that could not take the harness its job needs says what
    # it cannot do and the one line that fixes it, in words an owner reads.
    if (( ${#_prefer_moved[@]} > 0 )); then
      echo ""
      for _n in "${_prefer_moved[@]}"; do
        echo "── $_n runs on $(_compose_prefer_label "$(jq -r --arg n "$_n" '.agents[$n].prefer_type' <<<"$spec")") (account '$(jq -r --arg n "$_n" '.agents[$n].auth_profile' <<<"$spec")'), as this team asks."
      done
    fi
    if (( ${#_prefer_missed[@]} > 0 )); then
      local _pt _why
      for _n in "${_prefer_missed[@]}"; do
        _pt=$(jq -r --arg n "$_n" '.agents[$n].prefer_type' <<<"$spec")
        echo ""
        _why=$(jq -r --arg n "$_n" '.agents[$n].prefer_why // empty' <<<"$spec")
        echo "── $_n needs $(_compose_prefer_label "$_pt")${_why:+ for ${_why}}, and this box is not signed in to it. One line turns it on:"
        echo "     $(_compose_prefer_hint "$_n" "$_pt")"
      done
    fi
    # DIVE-4022 — same "say it last" rule for a loop that did not install. It is
    # kept OUT of `errors` (the roster is up and working), so this block is the
    # only place a user learns the company came up with less recurring work than
    # the spec declared.
    if (( ${#_COMPOSE_LOOP_RETRY[@]} > 0 )); then
      echo ""
      echo "── ${#_COMPOSE_LOOP_RETRY[@]} declared loop(s) did NOT install — those roles have less recurring work than the spec says:"
      local _r
      for _r in "${_COMPOSE_LOOP_RETRY[@]}"; do
        echo "     $_r"
      done
    fi
  fi
  (( errors == 0 )) || return "$E_GENERIC"
}

# DIVE-11457: _compose_no_ai <agent>... — the ones with no AI sign-in, one per line. A
# hired team whose members cannot answer ended `errors=0`, and the app read a success.
# The launcher's own verdict, or, before it has given up waiting, an account that holds
# no claude credential. Display only: not an error, an owner may sign them in later.
_compose_no_ai() {
  local n reg acct
  reg=$(registry_read 2>/dev/null) || reg='{}'
  lazy_need _agent_startup_credential_health auth_creds_present
  for n in "$@"; do
    if [[ "$(_agent_startup_credential_health "$n" 2>/dev/null)" == "degraded|"* ]]; then
      printf '%s\n' "$n"; continue
    fi
    acct=$(jq -r --arg n "$n" '.agents[$n] | select(.type == "claude") | .authProfile // empty' <<<"$reg" 2>/dev/null) || acct=""
    [[ -z "$acct" ]] || auth_creds_present claude "$acct" >/dev/null 2>&1 || printf '%s\n' "$n"
  done
  return 0
}

cmd_compose_down() {
  local file=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -f|--file)    file="$2"; shift ;;
      --file=*)     file="${1#--file=}" ;;
      -h|--help)
        cat >&2 <<HELP
usage: 5dive down [-f file]
  Tear down agents declared in 5dive.yaml — stops and removes each one.
HELP
        return 0 ;;
      *) fail "$E_USAGE" "unknown flag: $1" ;;
    esac
    shift
  done
  if [[ -z "$file" ]]; then
    file=$(_compose_default_file) \
      || fail "$E_NOT_FOUND" "no 5dive.yaml or 5dive.yml in $(pwd) — pass -f <file>"
  fi
  [[ -f "$file" ]] || fail "$E_NOT_FOUND" "spec file not found: $file"
  ensure_state

  local spec self
  spec=$(_compose_parse "$file") || fail "$E_VALIDATION" "spec parse failed"
  self=$(_compose_self)
  tasks_db_init 2>/dev/null || true   # DIVE-4022: declared loops live in the task store

  local reg
  reg=$(registry_read)

  local names removed=0 missing=0 errors=0
  mapfile -t names < <(jq -r '.agents | keys[]' <<<"$spec")
  local name
  for name in "${names[@]}"; do
    local exists
    exists=$(jq --arg n "$name" '.agents[$n] != null' <<<"$reg")
    if [[ "$exists" != "true" ]]; then
      step "[$name] not present — skipping"
      ((missing++)) || true
      continue
    fi
    step "[$name] removing"
    # DIVE-4022: drop this agent's DECLARED loops before the seat goes. `agent rm`
    # deletes the registry entry and the org row but NOT recurring templates, so a
    # torn-down company would leave its templates behind, still materializing a new
    # instance every slot for an assignee that no longer exists. Scoped hard: only
    # kind='recurring' rows for THIS assignee that carry a declared-loop marker for
    # an id this spec names — a hand-created recurring row, or one this spec never
    # declared, is not ours to delete.
    _compose_down_loops "$spec" "$name"
    if bash "$self" agent rm "$name" >/dev/null 2>&1; then
      ((removed++)) || true
    else
      warn "[$name] remove failed"
      ((errors++)) || true
    fi
  done

  if (( JSON_MODE )); then
    ok "" '{file:$f, removed:($r|tonumber), missing:($m|tonumber), errors:($e|tonumber)}' \
      --arg f "$file" --arg r "$removed" --arg m "$missing" --arg e "$errors"
  else
    echo "OK — torn down $file: removed=$removed missing=$missing errors=$errors"
  fi
  (( errors == 0 )) || return "$E_GENERIC"
}

# 5dive export — round-trip the live fleet back to a v2 5dive.yaml, so a running
# org can be saved, versioned, and forked into a template. Dumps the structural
# spec (type/channels/workdir/auth_profile + model/effort + role/reports_to from
# the org graph). Role INSTRUCTIONS are not round-tripped: an agent's CLAUDE.md
# interleaves the shared telegram fragment with the role block, so re-deriving
# clean source is unsafe — a `# instructions: ...` reminder is emitted instead.
cmd_compose_export() {
  local out=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -o|--output) out="$2"; shift ;;
      --output=*)  out="${1#--output=}" ;;
      -h|--help)
        cat >&2 <<HELP
usage: 5dive export [-o team.yaml]
  Dump the running fleet to a v2 5dive.yaml (stdout if no -o). Captures
  type/channels/workdir/auth_profile, model/effort, and role/reports_to.
HELP
        return 0 ;;
      *) fail "$E_USAGE" "unknown flag: $1" ;;
    esac
    shift
  done
  ensure_state_ro   # read-only: fleet export must work for non-root agents
  tasks_db_init 2>/dev/null || true   # DIVE-4022: loops are read from the task store
  local reg
  reg=$(registry_read)

  local names agents="{}"
  # DIVE-8819: a system seat (the 5dive helper) belongs to the box, not the
  # team: a copy of the team onto another box must not carry it as a hire.
  mapfile -t names < <(jq -r '.agents | to_entries[] | select((.value.system // "") == "") | .key' <<<"$reg")
  local name
  for name in "${names[@]}"; do
    local type channels workdir profile model effort role mgr
    type=$(jq    -r --arg n "$name" '.agents[$n].type        // "claude"' <<<"$reg")
    channels=$(jq -r --arg n "$name" '.agents[$n].channels    // empty'    <<<"$reg")
    workdir=$(jq -r --arg n "$name" '.agents[$n].workdir      // empty'    <<<"$reg")
    profile=$(jq -r --arg n "$name" '.agents[$n].authProfile  // empty'    <<<"$reg")
    model=$(resolve_agent_model  "$type" "$name")
    effort=$(resolve_agent_effort "$type" "$name")
    role=$(db "SELECT COALESCE(role,'')       FROM agents_org WHERE name=$(sqlq "$name");" 2>/dev/null | head -1)
    mgr=$(db  "SELECT COALESCE(reports_to,'') FROM agents_org WHERE name=$(sqlq "$name");" 2>/dev/null | head -1)
    local loops; loops=$(_compose_export_loops "$name")
    # Assemble one agent object, dropping empty fields.
    local obj
    obj=$(jq -n \
      --arg type "$type" --arg channels "$channels" --arg workdir "$workdir" \
      --arg profile "$profile" --arg model "$model" --arg effort "$effort" \
      --arg role "$role" --arg mgr "$mgr" --argjson loops "${loops:-[]}" '
      {type:$type}
      | (if $channels != "" then .channels = $channels else . end)
      | (if $workdir  != "" then .workdir  = $workdir  else . end)
      | (if $profile  != "" then .auth_profile = $profile else . end)
      | (if $model    != "" then .model    = $model    else . end)
      | (if $effort   != "" then .effort   = $effort   else . end)
      | (if $role     != "" then .role     = $role     else . end)
      | (if $mgr      != "" then .reports_to = $mgr    else . end)
      | (if ($loops | length) > 0 then .loops = $loops else . end)')
    agents=$(jq -c --arg n "$name" --argjson o "$obj" '. + {($n): $o}' <<<"$agents")
  done

  local doc
  doc=$(jq -n --argjson agents "$agents" '{version:"2", agents:$agents}')
  local yaml
  yaml=$(printf '%s' "$doc" | python3 -I -c 'import sys,yaml,json; print("# 5dive.yaml v2 — exported fleet\n# note: role instructions are not round-tripped; re-add per role as needed.\n" + yaml.safe_dump(json.load(sys.stdin), sort_keys=False, default_flow_style=False))') \
    || fail "$E_GENERIC" "yaml serialisation failed"
  if [[ -n "$out" ]]; then
    printf '%s' "$yaml" | _own_rights_write "$out" || fail "$E_GENERIC" "cannot write $out (it is written with your own access)"
    ok "exported ${#names[@]} agents to $out" '{file:$f, agents:($n|tonumber)}' --arg f "$out" --arg n "${#names[@]}"
  else
    printf '%s' "$yaml"
  fi
}

# DIVE-4022 — remove the recurring templates `up` created for ONE agent.
#
# Deletes the TEMPLATE rows only, exactly as `loop uninstall` does; already
# materialized instances are separate rows and are left for their owner. A pack
# loop is removed through `loop uninstall`, so the pack path has one implementation
# on the way out as well as on the way in.
_compose_down_loops() {
  local spec="$1" name="$2" self
  self=$(_compose_self)
  local L pack lid marker ids
  while IFS= read -r L; do
    [[ -n "$L" ]] || continue
    pack=$(jq -r '.pack // empty' <<<"$L")
    lid=$(jq  -r '.id   // empty' <<<"$L")
    if [[ -n "$pack" ]]; then
      bash "$self" loop uninstall "$pack" "--from=$name" </dev/null >/dev/null 2>&1 \
        || warn "[$name] could not uninstall loop pack '$pack' (remove by hand: sudo 5dive loop uninstall $pack --from=$name)"
      continue
    fi
    [[ -n "$lid" ]] || continue
    marker=$(_compose_loop_marker "$lid")
    ids=$(db "SELECT id FROM tasks
              WHERE kind='recurring' AND assignee=$(sqlq "$name")
                AND body LIKE '%'||$(sqlq "$marker")||'%';" 2>/dev/null || true)
    [[ -n "$ids" ]] || continue
    local idlist; idlist=$(printf '%s,' $ids); idlist="${idlist%,}"
    db "DELETE FROM tasks WHERE id IN (${idlist}) AND kind='recurring';" >/dev/null 2>&1 \
      || warn "[$name] could not delete recurring template(s) for loop '$lid'"
    step "[$name] removed declared loop '$lid'"
  done < <(jq -c --arg n "$name" '(.agents[$n].loops // [])[]' <<<"$spec" 2>/dev/null || true)
}

# DIVE-4022 — the export half of the round-trip.
#
# `5dive export` dumps the fleet so a running org can be forked into a template.
# With loops declared but not exported, the dump would claim a company that has
# recurring work as one that has none — export would silently lie about the fleet
# it dumped, and a re-import would rebuild the idle roster this row exists to end.
#
# Read from the tasks table (the thing that DEFINES a loop) rather than from any
# spec file, so hand-made and `loop install`-made recurring work round-trips too.
# Shaped in SQL as JSON: the default sqlite3 list output is pipe-separated, and a
# task title or body may legitimately contain a pipe or a newline.
#
#   body carries "installed loop: <slug> (5dive marketplace)"  -> pack: <slug>
#   body carries "declared loop: <id> (5dive.yaml)"            -> id: <id>
#   neither                                                    -> id derived from
#     the title, so a hand-created recurring row still exports as a real loop.
#     The derivation is stable, and _compose_loop_present also matches on TITLE,
#     so re-importing this dump onto the same fleet finds the row and does not
#     duplicate it.
_compose_export_loops() {
  local agent="$1" rows
  rows=$(db "SELECT COALESCE(json_group_array(json_object(
                'title', title, 'body', COALESCE(body,''), 'cron', COALESCE(schedule,''))), '[]')
             FROM tasks
             WHERE kind='recurring' AND assignee=$(sqlq "$agent");" 2>/dev/null | head -1)
  [[ -n "$rows" ]] || { printf '[]'; return 0; }
  # DIVE-4022 iteration 2 — the shaper and the PARSER are two halves of one
  # contract, and every measurement in iteration 1 read only this half's output.
  # Fed back through `5dive ps`, the live board refused the whole document three
  # ways. Each is fixed HERE, in the shaper, because a re-import must not be the
  # place a user discovers that their export was unusable:
  #
  #  (1) A `kind='recurring'` row with an EMPTY schedule is not a loop. The
  #      materializer's `_cron_matches` needs 5 fields and returns 1 on zero, so
  #      such a row can never fire — it is a template that does nothing. Exporting
  #      it as an inline loop emitted a cron-less loop the parser rejects, and the
  #      parse is WHOLE-DOCUMENT, so one dead row refused the entire company. It
  #      is SKIPPED and REPORTED rather than exported. The alternative — teaching
  #      the parser to accept a cadence-less inline loop — was rejected: it would
  #      let `5dive up` create dead templates BY DESIGN, which is the opposite of
  #      the "roster that sits idle" this row exists to end. (The pack form keeps
  #      cron optional: a pack carries its own cadence and `loop install` sets it.)
  #  (2) A title carrying no [a-z0-9] at all — any non-Latin script, or symbols
  #      only — slugifies to the empty string, and `id: ""` fails the parser's
  #      "needs either pack: or id:". Such a title falls back to a stable digest.
  #  (3) Two titles agreeing on their first 64 slug characters derive the SAME id
  #      and the parser answers "duplicate loop key". The live fleet already has
  #      many ids sitting exactly at that cap. A collision takes a digest suffix,
  #      applied in list order so the output is deterministic.
  #
  # The digest is a djb2 over the FULL title, so it distinguishes titles that the
  # cap made identical and is stable across exports of an unchanged board.
  local env
  env=$(jq -c '
    def h: explode | reduce .[] as $c (5381; (. * 33 + $c) % 4294967296) | tostring;
    def slugify: ascii_downcase | gsub("[^a-z0-9]+"; "-") | gsub("^-+|-+$"; "") | .[0:64] | sub("-+$"; "");
    # Shape each row, tagging the ones that cannot be represented at all.
    [ .[] |
      ([.body | scan("installed loop: ([a-z0-9-]+) \\(5dive marketplace\\)")] | first | first) as $pack
      | ([.body | scan("declared loop: ([a-z0-9-]+) \\(5dive\\.yaml\\)")] | first | first) as $decl
      | if $pack != null
        then {kind:"pack", out: ({pack: $pack} + (if .cron != "" then {cron: .cron} else {} end))}
        elif .cron == ""
        then {kind:"skip", title: .title}
        else ((.title | slugify) as $slug
              | (if $decl != null then $decl
                 elif $slug == "" then "loop-" + (.title | h)
                 else $slug end) as $id
              | {kind:"inline", declared: ($decl != null), id: $id, title: .title,
                 out: {id: $id, title: .title, cron: .cron}})
        end ]
    # Second pass: de-duplicate derived ids in list order. A key already claimed
    # by an earlier entry takes a digest suffix, trimmed so the id stays inside
    # the parsers 64-character limit.
    | reduce .[] as $e ({seen: {}, loops: [], skipped: [], dupes: []};
        if $e.kind == "skip" then .skipped += [$e.title]
        elif $e.kind == "pack" then
          (if .seen[$e.out.pack] then .dupes += [$e.out.pack]
           else .seen[$e.out.pack] = true | .loops += [$e.out] end)
        else
          (if .seen[$e.id] | not then .seen[$e.id] = true | .loops += [$e.out]
           else (($e.title | h) as $d
                 | (($e.id[0:(63 - ($d | length))]) + "-" + $d) as $alt
                 | if .seen[$alt] then .dupes += [$e.title]
                   else .seen[$alt] = true | .loops += [$e.out + {id: $alt}] end)
           end)
        end)
    | {loops: .loops, skipped: .skipped, dupes: .dupes}' <<<"$rows" 2>/dev/null) || env=""
  [[ -n "$env" ]] || { printf '[]'; return 0; }
  local skipped
  skipped=$(jq -r '.skipped[]' <<<"$env" 2>/dev/null || true)
  if [[ -n "$skipped" ]]; then
    local t
    while IFS= read -r t; do
      [[ -n "$t" ]] || continue
      warn "[$agent] recurring row '$t' has no cadence — it can never fire, so it is not exported as a loop"
    done <<<"$skipped"
  fi
  local dupes
  dupes=$(jq -r '.dupes[]' <<<"$env" 2>/dev/null || true)
  if [[ -n "$dupes" ]]; then
    local d
    while IFS= read -r d; do
      [[ -n "$d" ]] || continue
      warn "[$agent] a second recurring row indistinguishable from '$d' is not exported (same key and same title)"
    done <<<"$dupes"
  fi
  jq -c '.loops' <<<"$env"
}

# -------- team templates come from the MARKETPLACE REGISTRY (DIVE-4196) -----
#
# Curated team templates live in the same curated GitHub repo the character packs
# come from — <org>/5dive-marketplace, under teams/ — and the CLI reads them there,
# live. They are no longer bundled with this binary.
#
# WHY. They used to ship inside this repo and be staged by install.sh AT INSTALL
# TIME ONLY. So publishing a template needed a PR here, an edit to the
# installer's hand-maintained staging list, a release cut and a self-update on
# every box — and even then an ALREADY-installed box never received it. Measured
# 2026-09-10: this host ran 0.29.0 with 4 staged templates while the tag shipped
# 6 (DIVE-4141). Two of the three template defects in the record are that shape:
# a slug in index.json that install.sh never staged, advertised by `team ls` and
# refused on import (#807 deploy-team, #808 distribution). Reading the registry
# deletes the whole class: one declaration, no staging list to drift from it, and
# a published template reaches every box on the next `team ls` with no cut.
#
# WHAT IT COSTS, stated rather than hidden: there is no bundled copy to fall back
# to, so a slug import needs the network. A PATH still resolves as a path
# (`5dive team import ./my-team.5dive.yaml`) — that is the offline and BYO route,
# and it is the only fallback.
TEAM_SCHEMA_MAX=2

# Registry ROOT (not the teams/ dir): index entries carry a repo-relative
# `path`, so root + path is the one place the layout is written down.
# Same one definition the packs path reads (src/lib/marketplace.sh: FIVE_MARKETPLACE_REPO).
_teams_registry_base() { _marketplace_raw_base; }

# Fetch one registry object, preserving the failure class so a transient fetch
# failure is never reported as the much stronger claim that the slug does not
# exist. Returns 0=2xx, 1=404, 2=other HTTP, 3=timeout, 4=transport.
# Deliberately self-contained rather than reusing cmd_pack.sh's twin: harnesses
# source this file alone, and a cross-file dependency would make them red on a
# seam that has nothing to do with what they grade.
_teams_get() {
  local url="$1" out="$2" http rc
  # DIVE-11704: one 503 from GitHub is asked again. A 404 is not, and no new try
  # starts after 30s, so an unreachable registry still answers in under a minute.
  if http=$(curl -sSL --retry 3 --retry-max-time 30 --max-time 20 -o "$out" -w '%{http_code}' "$url" 2>/dev/null); then
    case "$http" in 2??) return 0 ;; 404) return 1 ;; *) return 2 ;; esac
  else
    rc=$?; (( rc == 28 )) && return 3; return 4
  fi
}

# Fetch the index. It is NOT memoised in a variable, and the reason is the same
# subshell rule that _team_resolve_template documents below: every caller reads
# this through `idx=$(_teams_registry_index)`, a command substitution, so an
# assignment made in here happens in the subshell and is discarded. A cache
# written that way is inert — worse than none, because a green "fetched once"
# arm can only be written by calling this function in a shape no caller uses.
#
# So the index is CARRIED instead of cached: a caller fetches it once and passes
# it to _team_resolve_template, which is what keeps `team ps` at one index round
# trip instead of one per slug. Nothing is written to disk either: a cache on
# disk is a second thing that can be stale, which is the defect this row exists
# to remove.
_teams_registry_index() {
  local tmp rc; tmp=$(mktemp)
  # CAPTURE BEFORE BRANCHING. `$?` read inside `if ! cmd; then` is the status
  # the `!` produced, not the one the command exited with — it is 0 exactly when
  # the command failed. Written that way this returned 0-with-empty-output on
  # every network failure, and the caller then reported a transport error as
  # "no such template", which is the one conflation this path exists to avoid.
  _teams_get "$(_teams_registry_base)/teams/index.json" "$tmp"; rc=$?
  if (( rc != 0 )); then rm -f "$tmp"; return "$rc"; fi
  if ! jq -e '.companies | type == "array"' >/dev/null 2>&1 <"$tmp"; then
    rm -f "$tmp"; return 5
  fi
  cat "$tmp"; rm -f "$tmp"
}

# One sentence per failure class, so "cannot reach the registry" never reads as
# "that template does not exist".
_teams_index_diag() {
  case "$1" in
    1) echo "the registry index is missing (404 at $(_teams_registry_base)/teams/index.json)" ;;
    2) echo "the registry returned an HTTP error" ;;
    3) echo "the registry fetch timed out" ;;
    5) echo "the registry index is malformed (no companies[])" ;;
    *) echo "the registry could not be reached (network/transport)" ;;
  esac
}

# THE SCHEMA GATE. This is the one thing bundling gave away for free: a template
# and the CLI that read it shipped in the same artifact, so a template could not
# declare a schema this binary does not understand. Publishing to a registry
# decouples them, so the CLI has to say it itself — and it has to NAME the
# version, because "unsupported template" with no number tells the customer
# nothing they can act on and half-parsing it is worse than refusing.
#
# Applied to a --path import too, not just a slug: the hazard is the FILE, and a
# newer template handed over on disk is the same file.
_team_schema_version() {
  sed -n 's/^version:[[:space:]]*"\{0,1\}\([0-9][0-9]*\)"\{0,1\}[[:space:]]*$/\1/p' <<<"$(_own_rights_cat "$1" 2>/dev/null)" | head -1
}
_team_assert_schema() {
  local file="$1" label="$2" v
  v=$(_team_schema_version "$file")
  # No `version:` at all is a v1 template; the parser has always owned that case
  # and this gate must not change its answer.
  [[ -n "$v" ]] || return 0
  if (( v > TEAM_SCHEMA_MAX )); then
    fail "$E_USAGE" "template '$label' declares team schema v$v; 5dive $FIVE_VERSION reads up to v$TEAM_SCHEMA_MAX. Upgrade first: sudo 5dive self-update"
  fi
}

# 5dive team import <slug|path> — resolve a curated/bundled template (or a path)
# and bring the whole org up via the existing compose engine. A thin, honest
# wrapper over `up`: the heavy lifting (idempotent create + v2 wiring) is shared.
#
# DIVE-3994 — this verb is now reachable from the DASHBOARD (the API exec
# allowlist gates `team` to exactly `import`), so it must work with no shell
# behind it:
#   * no env var is required — an unset optional bot token lands the role
#     channel-less instead of killing the import (see _compose_parse),
#   * --telegram-token= supplies the ONE optional company channel (the lead's)
#     without the caller exporting anything. `-` reads it from stdin, which is
#     the form the browser path is forced to use so a bot token never enters
#     argv (and thus never reaches shelld's audit log or /proc/<pid>/cmdline) —
#     same rule as `agent cos set --token=-` and `--api-key=-`.
#
# DIVE-3998: the usage text was inline in the subcommand switch, so it was
# reachable as `5dive team --help` but NOT as `5dive team import --help` —
# there the flag loop hit `-*)` and answered "unknown flag: --help". Naming the
# text lets the import loop print the same thing, which matters now that the
# flags it documents (--type, --telegram-token) live on `team import`.
_team_usage() {
  cat >&2 <<HELP
usage: 5dive team import <slug|path|file.tar.gz> [--auth-profile=<name>] [--type=<harness>]
                                   [--telegram-token=<bot-token>|-] [--prefix=<p>]
                                   [--start-now] [--template=<path>|-]
                                   [--lang=ru|en|zh]
       5dive team export <team> [-o <file.tar.gz>] [--with-memory]   the whole team as one file
       5dive team update <team> [--allow-downgrade]   a premium team to its newest version
       5dive team ps [<slug|path>] [--type=<harness>]
       5dive team ls
       5dive team plan    [<lead>]                    what is waiting for your yes
       5dive team start   [<lead>] [--skip=<TASK-N>,...]   release it (minus what you skip)
       5dive team decline [<lead>]                    start none of it
       5dive team leave <team> <agent>                take him out of one team (he stays in the others)
       5dive team rm <team>                           forget a team; fires nobody (agent rm fires)
  Provision a whole company-structure template in one call (wraps 5dive up).
  <slug> resolves in the marketplace registry (<org>/5dive-marketplace, teams/),
  read live — a template published there works on this box with no update.
  A path is used as-is, and is the offline / bring-your-own route. A .tar.gz
  from 'team export' brings the whole team, every member's pack included. A
  premium team file (bought from 5dive) is checked first: it must be signed by
  5dive, and the import says whose copy it is. A NEWER premium file for a team
  already here updates it in place (personas, skills, roles, loops; every
  agent's memory, channels and bot stay); an older or the same version is
  refused unless --allow-downgrade. 'team update <team>' fetches the newest.
  An import runs to its end even if the terminal or app that started it goes
  away; run it again to join it, or to finish one that was cut.
  Either way the template is saved as the team's manifest at
  ${STATE_DIR:-/var/lib/5dive}/teams/<slug>.5dive.yaml, every role is told that path, and
  'team ps' prints it. Edit it there to change policy (e.g. channel tiers).

  --auth-profile=<account>  Sign every seat in on this account (5dive account
                    list), on a box with one Claude login or several. A seat
                    the template gives its own account or API key keeps it.
  --type=<harness>  Create the whole roster on this harness instead of the
                    template's own (every bundled template says claude).
                    Known: ${!TYPE_BIN[*]}.
  --telegram-token=<tok>    optional bot token for the company LEAD, the single
                            point of contact with you. '-' reads it from stdin.
                            Omit it and the whole company comes up channel-less
                            — that is a supported path, not an error.
  --prefix=<p>      Name this team's agents <p>-<name>. Two templates can then
                    live on one box even though both call their lead 'ceo'.
                    Left out, a prefix is chosen from the slug ONLY when a
                    declared name is already taken by another team; on a box
                    where the names are free, nothing is renamed. Use
                    --prefix='' to force the declared names and adopt whatever
                    is already there.
                    (Not the same thing as 'project add --prefix', which is a
                    task-ident prefix like DIVE-.)
  One character is one agent per box: a seat whose persona (its pack) is
  already here is filled by that agent — on his own, or already in another
  team, in which case he is in both: one memory, one chat, this team's role
  added to his instructions, his reporting line unchanged.
  --start-now       Start the team's seeded goals and loops at once. Without it
                    a team's FIRST start waits for you: its lead sends you its
                    plan, and nothing runs until you answer (team start, or
                    team decline). Later re-imports never ask again.
  --template=<path>|-  Take the template from this file ('-' = stdin) instead of
                    the registry; <slug> then only NAMES the team. This is how
                    5dive-api brings up a partner's team from its own private
                    registry: a seat may carry pack_url: (a signed link to its
                    pack), and every link is fetched before any agent is
                    created, so a refused one leaves nothing half-made. The
                    links are not kept in the saved manifest.
  --lang=ru|en|zh   Your language. The first task you see (the lead asking for
                    your yes) is titled in it, and the lead writes to you in it.
                    Without it: the template's lang:, else the lead's chat with
                    you once paired, else English.
HELP
}

# <slug|path> [<index-json>] -> a readable local file. A path is used as-is; a
# slug is resolved through the registry index and fetched. Return codes are
# distinct on purpose, so the caller can tell "no such slug" from "could not
# ask".
#
# The optional second argument is an ALREADY-FETCHED index, and it is how a
# caller that resolves more than one slug (`team ps` with no slug) stays at one
# index round trip: the index cannot be memoised here, because every caller
# reads this function through a command substitution and an assignment made in
# a subshell is discarded. Omit it and this fetches the index itself, which is
# right for the one-slug callers (`team import <slug>`, `team ps <slug>`) and
# keeps a PATH resolving with no network at all.
#    1     = the fetched, valid index has no such slug — the ONLY code that
#            licenses telling a customer their template does not exist
#    3     = the index entry carries no path (a broken registry, not a bad call)
#    4     = the template body itself could not be fetched
#   21..25 = the INDEX could not be read; the low digit is _teams_get's class
#
# The class rides in the RETURN CODE and not in a variable on purpose: every
# caller reads this function through a command substitution, which is a
# subshell, so a variable set in here is gone by the time the caller looks at
# it. A diagnostic that silently empties is worse than none — it prints
# "unknown" and reads like a bug in the customer's command.
_team_resolve_template() {
  local ref="$1" idx="${2-}"
  if [[ -f "$ref" ]]; then
    printf '%s' "$ref"
    return 0
  fi
  local rc entry path dest
  if [[ -z "$idx" ]]; then
    idx=$(_teams_registry_index); rc=$?   # never inside `if !` — see _teams_registry_index
    if (( rc != 0 )); then return $(( 20 + rc )); fi
  fi
  entry=$(_team_registry_entry "$ref" "$idx") || return 1
  path=$(jq -r '.path // empty' <<<"$entry"); [[ -n "$path" ]] || return 3
  dest="$(mktemp -d)/$(jq -r '.slug' <<<"$entry").5dive.yaml"
  _teams_get "$(_teams_registry_base)/$path" "$dest"; rc=$?
  if (( rc != 0 )); then rm -rf "$(dirname "$dest")"; return 4; fi
  printf '%s' "$dest"
}

# DIVE-7289: a renamed team keeps its old name. An index entry's `aliases` are
# slugs it used to have (dropshipping -> ecommerce), so a saved command or link
# still imports it, and `team ls` lists it once, under the new slug.
# <ref> <index-json> -> that entry, or rc 1.
_team_registry_entry() {
  jq -ce --arg s "$1" '
    [.companies[] | select(.slug == $s or ((.aliases // []) | any(. == $s)))][0]
    // error("none")' <<<"$2" 2>/dev/null
}

# <ref> <index-json> -> the project key the team lives under ON THIS BOX. A box
# that imported it under an old name keeps that key: a new one would record a
# second team holding the same agents. A box with neither gets the new slug.
_team_registry_key() {
  local ref="$1" entry k
  entry=$(_team_registry_entry "$ref" "$2") || { _team_slug_key "$ref"; return 0; }
  while IFS= read -r k; do
    [[ -n "$k" && -n "$(_team_project_row "$k")" ]] && { printf '%s' "$k"; return 0; }
  done < <(jq -r '.slug, ((.aliases // [])[] | strings)' <<<"$entry")
  jq -r '.slug' <<<"$entry"
}

# "1" when this box has a project row for <key>, else nothing.
_team_project_row() {
  declare -F db >/dev/null 2>&1 || return 0
  tasks_db_init 2>/dev/null || return 0
  db "SELECT 1 FROM projects WHERE key=$(sqlq "$1");" 2>/dev/null | head -1
}

# -------- DIVE-4822: a team import writes the TEAM ---------------------------
#
# A team is an org-chart root plus its subtree (design record:
# community/wiki/a-team-is-an-org-root-and-the-resolver-needs-a-subject.md).
# Nothing about a team is stored -- it is derived -- with one exception: which
# template produced which root. That is what these three helpers persist, and
# they persist it in the `projects` row rather than in a new table, because
# `projects.lead_agent` is already "the project's coordinator" and a team's lead
# IS its root.

# The project key for an import ref. A slug is already a key; a path contributes
# its file stem (`./my-team.5dive.yaml` -> `my-team`). Lowercased and stripped to
# the key charset, because `project add` refuses anything else and a refusal here
# would fail an import that otherwise worked.
_team_slug_key() {
  local ref="$1" base
  base="${ref##*/}"
  base="${base%.5dive.yaml}"; base="${base%.5dive.yml}"
  base="${base%.yaml}"; base="${base%.yml}"
  base="${base,,}"
  base=$(printf '%s' "$base" | tr -cd 'a-z0-9-')
  base="${base##-}"
  printf '%s' "$base"
}

# The lead_agent recorded for this slug, or nothing. This is the ONE piece of
# import state on the box, and it is what makes a re-import idempotent instead of
# a second copy: the prefix is recovered from it by stripping the template's root
# name off the end. `team ps` deliberately refuses to keep a "last import"
# pointer; this is not one -- it is per-team and it is the project's own lead.
_team_installed_lead() {
  local key="$1"
  [[ -n "$key" ]] || return 0
  declare -F db >/dev/null 2>&1 || return 0
  tasks_db_init 2>/dev/null || return 0
  db "SELECT COALESCE(lead_agent,'') FROM projects WHERE key=$(sqlq "$key");" 2>/dev/null | head -1
}

# An ident prefix (DIVE-, FROG-) for a project key. `projects.prefix` is UNIQUE
# and uppercase LETTERS only, so `eng-studio` cannot simply be upper-cased -- the
# dash is rejected by valid_project_prefix and the import would fail on a
# cosmetic column. Letters only, capped at 8, then disambiguated by a digit.
# Prints nothing when every candidate is taken, which the caller treats as "do
# not write the row" rather than as an error.
_team_project_prefix() {
  local key="$1" base cand n
  base=$(printf '%s' "$key" | tr -cd 'a-zA-Z')
  base="${base^^}"; base="${base:0:8}"
  [[ -n "$base" ]] || return 0
  # valid_project_prefix is LETTERS ONLY, so a taken prefix cannot be
  # disambiguated with a digit the way a slug would be. The ladder shortens
  # instead: ENGSTUDI, ENGSTUD, ENGSTU, ... E. Prints nothing when every one of
  # them is taken, which the caller treats as "do not write the row" and says so
  # with the hand-written command, rather than failing an import that worked.
  for (( n=${#base}; n>=1; n-- )); do
    cand="${base:0:n}"
    [[ "$(db "SELECT 1 FROM projects WHERE prefix=$(sqlq "$cand");" 2>/dev/null)" == "1" ]] && continue
    printf '%s' "$cand"; return 0
  done
  return 0
}

# Write (or complete) the project row that IS this team.
#
# Three shapes, and the third is why this is not a bare INSERT: the row may not
# exist (create it), may exist with no lead (fill it in -- this is the upgrade
# path for a team imported before this change), or may exist with a lead already
# (leave it; re-pointing a project's lead silently MOVES the project between
# teams, because a project's team is derived from root_of(lead_agent)).
_team_record_team() {
  local key="$1" lead="$2" ref="$3"
  [[ -n "$key" ]] || { warn "could not derive a project key from '$ref' — the roster is up, but this team was not recorded. Record it yourself: 5dive project add <project> --lead-agent=<lead>"; return 0; }
  [[ -n "$lead" ]] || { warn "this template has no single root (no agent without reports_to, or more than one) — the roster is up, but its team lead could not be derived, so no project row was written."; return 0; }
  declare -F db >/dev/null 2>&1 || return 0
  tasks_db_init 2>/dev/null || return 0

  local existing
  existing=$(db "SELECT COALESCE(lead_agent,'@none') FROM projects WHERE key=$(sqlq "$key");" 2>/dev/null | head -1)
  if [[ -z "$existing" ]]; then
    local pfx; pfx=$(_team_project_prefix "$key")
    if [[ -z "$pfx" ]]; then
      warn "team '$key' was imported but no project row was written — every task-ident prefix derived from '$key' is already in use by another project. Add it by hand with a free prefix: 5dive project add $key --prefix=<ABC> --lead-agent=$lead"
      return 0
    fi
    db "INSERT INTO projects (key, prefix, name, lead_agent)
        VALUES ($(sqlq "$key"), $(sqlq "$pfx"), $(sqlq "$key"), $(sqlq "$lead"));" 2>/dev/null \
      || { warn "team '$key' was imported but its project row could not be written (try: 5dive project add $key --lead-agent=$lead)"; return 0; }
    step "team recorded: project '$key' (${pfx}-N), led by '$lead'"
  elif [[ "$existing" == "@none" ]]; then
    db "UPDATE projects SET lead_agent=$(sqlq "$lead") WHERE key=$(sqlq "$key");" 2>/dev/null || true
    step "team recorded: project '$key' had no lead — set to '$lead'"
  elif [[ "$existing" != "$lead" ]]; then
    warn "project '$key' already exists and is led by '$existing', not '$lead' — left alone. A project's team is derived from its lead, so re-pointing it would move the project between teams; do that deliberately if you meant to: 5dive project add/show $key"
  fi
}

# Tag the team's root as its subtree's coordinator.
#
# The marker is the DIVE-2041 PROSE marker (' coordinator' inside the role text),
# never role='coordinator' exactly -- that column carries the agent's displayed
# job title, and overwriting it would destroy the role to record a routing fact.
# Space-anchored, so it appends to whatever title the template gave.
#
# HONEST LIMIT, and it is the reason DIVE-4823 exists: today's
# `_task_resolve_coordinator` is BOARD-WIDE and needs exactly one marker holder,
# so a second team on a box leaves the board-level ladder resolving nobody. That
# is not caused by this tag -- it is caused by the board having two roots, which
# is the feature this row delivers -- but the user finds out through an
# unassigned row that will not file, so it is said out loud here instead.
_team_tag_root_coordinator() {
  local lead="$1"
  [[ -n "$lead" ]] || return 0
  declare -F db >/dev/null 2>&1 || return 0
  tasks_db_init 2>/dev/null || return 0
  local cur; cur=$(db "SELECT COALESCE(role,'') FROM agents_org WHERE name=$(sqlq "$lead");" 2>/dev/null | head -1)
  [[ -n "$(db "SELECT 1 FROM agents_org WHERE name=$(sqlq "$lead");" 2>/dev/null)" ]] || return 0
  if [[ " ${cur,,} " == *" coordinator"* ]]; then
    :
  else
    db "UPDATE agents_org SET role=TRIM($(sqlq "$cur")||' coordinator') WHERE name=$(sqlq "$lead");" 2>/dev/null || true
  fi
  local roots
  roots=$(db "SELECT COUNT(*) FROM agents_org WHERE reports_to IS NULL OR reports_to='';" 2>/dev/null | head -1)
  if [[ "${roots:-1}" =~ ^[0-9]+$ ]] && (( roots > 1 )); then
    warn "this box now has ${roots} teams (${roots} org roots). Routing is still board-wide, so an unassigned task has no default owner until per-team routing lands — assign rows explicitly, or give one root the board-wide tag: 5dive org set <agent> --role='<role> coordinator'"
  fi
}

# DIVE-4822 — WHICH NAMESPACE DOES THIS TEAM COME UP IN?
#
# Pure: everything it needs is an argument, so the ladder is gradeable without
# provisioning a single agent. That matters more here than anywhere else in this
# change — renaming a roster is the most destructive thing a provisioning path
# can do by accident, and the arm that must never fire (a namespace applied when
# nobody asked for one, provisioning a DUPLICATE team) cannot be observed from
# outside.
#
# Prints "<why>|<prefix>" and returns 0, or a refusal message and returns 1. The
# `<why>` is what the caller turns into the line the user reads; keeping it out
# of this function is what lets the ladder be graded on its DECISION rather than
# on its prose.
#
#   installed   this template is already on the box -> the prefix it was
#               installed under, recovered from the project row's lead_agent, so
#               a re-import lands in the same namespace instead of making a
#               second copy
#   free        no declared name is taken -> none. A VIRGIN BOX IS UNCHANGED,
#               which is the load-bearing control of the whole row
#   adopt-solo  every taken name is the SAME persona, solo on this box
#               (DIVE-5498) -> none; those agents join this team, only the
#               missing members are created. A namespace here would clone them
#   adopt-shared  every taken name is the SAME persona, and at least one is
#               already in another team (DIVE-5769) -> none; he is SHARED into
#               this team (membership, no re-wire), never cloned
#   adopt-all   every declared name is taken -> none. This is a re-run of this
#               same roster from before DIVE-4822 (no project row yet), and
#               renaming it would provision a second copy of a team that is
#               already here
#   namespaced  SOME declared names are taken -> the slug, truncated to fit.
#               A partial overlap is somebody else's roster, and adopting into it
#               is the silent merge this row exists to stop
#
# The order is not arbitrary: `installed` must beat `adopt-all`, or a re-import
# of a team that came up prefixed would see its own agents as "all taken", read
# that as an unprefixed re-run, and come up a second time under the bare names.
_team_choose_prefix() {
  local slug="$1" spec="$2" reg="$3" installed_lead="$4" root="$5" bound="${6:-}"
  local declared_n collide_n adopt_n

  if [[ -n "$installed_lead" && -n "$root" ]]; then
    if [[ "$installed_lead" == "$root" ]]; then
      printf 'installed|'; return 0
    elif [[ "$installed_lead" == *"-$root" ]]; then
      printf 'installed|%s' "${installed_lead%-$root}"; return 0
    fi
    # The recorded lead does not end in this template's root: the project key was
    # taken by something that is not this team. Fall through and treat the box as
    # if this template were not installed — the collision arms below still
    # protect the roster, and _team_record_team refuses to re-point the lead.
  fi

  declared_n=$(jq -r '.agents | keys | length' <<<"$spec" 2>/dev/null || echo 0)
  collide_n=$(_compose_name_collisions "$spec" "$reg" | grep -c . || true)
  [[ "$declared_n" =~ ^[0-9]+$ ]] || declared_n=0
  [[ "$collide_n"  =~ ^[0-9]+$ ]] || collide_n=0

  if (( collide_n == 0 )); then printf 'free|'; return 0; fi
  # DIVE-5769: every taken name is the SAME persona — solo (DIVE-5498) or already
  # in another team, who is then shared into this one rather than cloned.
  adopt_n=$(_compose_same_persona "$spec" "$reg" | grep -c . || true)
  [[ "$adopt_n" =~ ^[0-9]+$ ]] || adopt_n=0
  if (( adopt_n == collide_n )); then
    local solo_n; solo_n=$(_compose_adoptable_solo "$spec" "$reg" "$bound" | grep -c . || true)
    if [[ "$solo_n" == "$adopt_n" ]]; then printf 'adopt-solo|'; else printf 'adopt-shared|'; fi
    return 0
  fi
  if (( declared_n > 0 && collide_n == declared_n )); then printf 'adopt-all|'; return 0; fi

  local p; p=$(_compose_default_prefix "$slug" "$spec")
  if [[ -z "$p" ]]; then
    local clashes; clashes=$(_compose_name_collisions "$spec" "$reg" | paste -sd', ' -)
    printf "'%s' cannot be imported onto this box: %s already exist(s) here and belong(s) to another team, and this roster has no room for a namespace (an agent name is capped at 16 characters, and this template's longest name leaves %s). Rename the clashing agent, or import a template with shorter role names." \
      "$slug" "$clashes" "$(_compose_prefix_budget "$spec") character(s)"
    return 1
  fi
  printf 'namespaced|%s' "$p"
  return 0
}

# -------- DIVE-5038: a team's manifest lives at ONE stable path --------------
#
# Role text tells seats to read policy out of the template ("read every
# channel's tier from distribution.channels"), and SCHEMA-v2 says the roles read
# whatever the file says at the time they run. That only works if the file is
# somewhere a seat can find: a slug import resolved it into a mktemp dir that
# nothing recorded, and a path import left it wherever the caller happened to
# keep it. So the import copies it to a path derived from the project key alone
# (no new column: `teams/<key>.5dive.yaml` is recomputable from the key that the
# projects row already carries), names that path in every role's instructions,
# and `team ps` prints it. It is also the file an "edit tiers later" route edits.
_team_manifest_path() { printf '%s/teams/%s.5dive.yaml' "${STATE_DIR:-/var/lib/5dive}" "$1"; }

# Persist <src> as team <key>'s manifest and print its path. Three shapes:
#   absent     copy it in
#   identical  nothing to do
#   differs    KEEP the box's copy. After import the manifest is the owner's
#              (DIVE-4119 made the tiers theirs to edit), and a re-import that
#              silently put an edited HUMAN channel back to AUTO would be a post
#              nobody approved. The template just imported is left beside it as
#              <path>.incoming, and the warning says so.
# World-readable (0644 in a 2755 dir): every seat on the team reads it, and a
# sandboxed seat already holds traverse on $STATE_DIR (DIVE-4730).
_team_persist_manifest() {
  local key="$1" src="$2" dest dir
  [[ -n "$key" && -f "$src" ]] && _own_rights_take src "$src" || return 1
  # DIVE-6088: a seat's pack_url is a signed, live link. The manifest is
  # world-readable and kept, so it is saved without them (comments kept when
  # the links sit one per line, as 5dive-api writes them). No clean copy, no save.
  local clean=""
  if grep -qE 'pack_(url|file)' "$src" 2>/dev/null; then
    clean=$(mktemp) || return 1
    _team_strip_pack_urls "$src" "$clean" || { rm -f "$clean"; return 1; }
    src="$clean"
  fi
  dest=$(_team_manifest_path "$key"); dir="${dest%/*}"
  mkdir -p "$dir" 2>/dev/null || { [[ -n "$clean" ]] && rm -f "$clean"; return 1; }
  chmod a+rx "$dir" 2>/dev/null || true
  if [[ ! -e "$dest" ]]; then
    install -m 644 "$src" "$dest" 2>/dev/null || { [[ -n "$clean" ]] && rm -f "$clean"; return 1; }
    step "team manifest saved: $dest"
  elif cmp -s "$src" "$dest"; then
    :
  else
    install -m 644 "$src" "${dest}.incoming" 2>/dev/null || true
    warn "team '$key' already has a manifest at $dest and it differs from the template you just imported — kept yours (it may carry your edits, e.g. channel tiers). The imported template is at ${dest}.incoming; copy across what you want."
  fi
  [[ -n "$clean" ]] && rm -f "$clean"
  printf '%s' "$dest"
}

# <src> <dest>: <src> with every agent's pack_url removed. Line-wise when that
# gives the same document as removing the keys (comments survive), else a dump.
_team_strip_pack_urls() {
  python3 -I - "$1" "$2" <<'PY'
import re, sys, yaml
src, dest = sys.argv[1], sys.argv[2]
text = open(src).read()
data = yaml.safe_load(text)
for spec in ((data or {}).get("agents") or {}).values():
    if isinstance(spec, dict):
        spec.pop("pack_url", None)
        spec.pop("pack_file", None)   # DIVE-9107: a bundle's file, gone after import
lined = re.sub(r"(?m)^[ \t]*pack_(url|file):[^\n]*\n?", "", text)
try:
    same = yaml.safe_load(lined) == data
except yaml.YAMLError:
    same = False
out = lined if same else yaml.safe_dump(data, sort_keys=False, allow_unicode=True)
open(dest, "w").write(out)
PY
}

# ---- DIVE-6991: ONE HANDOFF FOLDER PER TEAM -----------------------------------
#
# Every seat's home is its own (0750, a private group), so a file bo makes in his
# home is a file theo cannot open. Measured in the four-team QA (DIVE-6989 B4):
# marketing fell back to /tmp, at ~6 extra rounds and two owner messages. Copy
# and numbers go in the message; an image or a video cannot, so it needs a place
# the whole team reads and writes.
#
# The folder is root:team-<key> 2770, setgid, so what a member makes stays the
# team's. The group alone is not enough: a seat that is ALREADY running does not
# pick up a new group until it restarts (DIVE-5690's same finding for keys), and a
# file is created under its maker's umask. So each member also gets a named ACL
# entry, plus a default one, which the kernel checks per access whatever the
# process's groups or umask.
_team_handoff_path() { printf '%s/teams/%s/handoff' "${STATE_DIR:-/var/lib/5dive}" "$1"; }

# team-<key>, cut to the 32-character group-name cap with a hash tail, so two
# long keys never land in one group.
_team_handoff_group() {
  local g="team-$1"
  (( ${#g} <= 32 )) || g="${g:0:23}-$(printf '%s' "$1" | sha256sum | cut -c1-8)"
  printf '%s' "$g"
}

# _team_handoff_ensure <key> <agent>... — create the folder, open it to each agent
# on the box, print its path. Idempotent: a re-import re-grants, and a member who
# joined since gets the files already there too. Returns 1 with nothing printed
# when the folder itself could not be made.
_team_handoff_ensure() {
  local key="$1"; shift
  local dir grp a u sgrp rc=0
  [[ -n "$key" ]] || return 1
  dir=$(_team_handoff_path "$key"); grp=$(_team_handoff_group "$key")
  _sp_group_exists "$grp" || _sp_groupadd "$grp" || _sp_group_exists "$grp" || return 1
  mkdir -p "$dir" 2>/dev/null || return 1
  chmod a+rx "${dir%/*/*}" "${dir%/*}" 2>/dev/null || true
  { _sp_chgrp "$grp" "$dir" && _sp_chmod 2770 "$dir"; } 2>/dev/null || return 1
  command -v setfacl >/dev/null 2>&1 || {
    warn "setfacl is not installed (package acl): team '$key' shares $dir by group only, so a teammate already running cannot open it until it restarts, and a file made 0644 is read-only to the rest"
    rc=1; }
  (( rc )) || setfacl -m "d:g:${grp}:rwx,d:m::rwx" "$dir" 2>/dev/null || rc=1
  sgrp=$(_sp_file_group "${STATE_DIR:-/var/lib/5dive}")
  for a in "$@"; do
    u="agent-$a"
    _sp_user_exists "$u" || continue
    _sp_is_member "$u" "$grp" || _sp_member_add "$u" "$grp" || rc=1
    command -v setfacl >/dev/null 2>&1 || continue
    { setfacl -R -m "u:${u}:rwX" "$dir" && setfacl -R -d -m "u:${u}:rwx" "$dir"; } 2>/dev/null || rc=1
    # A sandboxed seat is outside $STATE_DIR's group on purpose (DIVE-1033) and
    # needs traverse to reach the folder: the same grant DIVE-4730 gives it for
    # the plugin record, on the same one directory.
    if [[ -n "$sgrp" ]] && ! _sp_is_member "$u" "$sgrp"; then
      plugin_root_traverse_grant "$u" "$dir" >/dev/null 2>&1 || rc=1
    fi
  done
  (( rc == 0 )) || warn "team '$key''s folder $dir was made, but not every teammate could be given access to it — re-run the import to retry"
  # DIVE-10041: the team's logins have the same readers as its folder.
  declare -F _team_secret_grant >/dev/null 2>&1 && { _team_secret_grant "$key" >&2 || true; }
  printf '%s' "$dir"
}

# The lines that fence the handoff note in a member's instructions, so a re-import
# does not add it twice and `team leave` takes it back out.
_team_handoff_marker() {
  if [[ "${2:-}" == end ]]; then printf '<!-- /5dive team handoff: %s -->' "$1"; else printf '<!-- 5dive team handoff: %s -->' "$1"; fi
}

# _team_handoff_tell <key> <agent> <dir> — add the folder to <agent>'s
# instructions, once. Every member, not only the ones this import created: a
# team imported before the folder existed learns it on its next import.
_team_handoff_tell() {
  local key="$1" name="$2" dir="$3" type md cur block
  type=$(registry_read 2>/dev/null | jq -r --arg n "$name" '.agents[$n].type // "claude"' 2>/dev/null) || type=claude
  md=$(persona_target "$name" "$type" 2>/dev/null) || return 0
  cur=$(sudo -u "agent-${name}" cat "$md" 2>/dev/null) || cur=""
  [[ "$cur" == *"$(_team_handoff_marker "$key")"* ]] && return 0
  block=$'\n\n'"$(_team_handoff_marker "$key")"$'\n'
  block+="## Team folder${key:+ (team ${key})}"$'\n'
  block+="- Your team shares \`${dir}\`: every teammate can open and write it. Put any file you hand to a teammate there (an image, a video, a draft too big to paste) and name its full path in the row result or your message. Never hand over a path in your own home folder: no teammate can open it."$'\n'
  # DIVE-10041: and where a login for the whole team goes.
  block+="- A login the whole team needs (a site's user and password): ask the owner once with \`5dive task need <row> --type=secret --secret-key=SITE_LOGIN,SITE_PASSWORD --connector=team\`. Every teammate then has \$SITE_LOGIN and \$SITE_PASSWORD; no agent of another team on this server does."$'\n'
  block+="$(_team_handoff_marker "$key" end)"$'\n'
  persona_append_block "$name" "$type" "$block"
}

# _team_handoff_revoke <key> <agent> — `team leave`: he loses the folder and the
# note. The files he made stay the team's.
_team_handoff_revoke() {
  local key="$1" name="$2" dir u="agent-$2" type md old new beg end
  dir=$(_team_handoff_path "$key")
  [[ -d "$dir" ]] || return 0
  _sp_member_del "$u" "$(_team_handoff_group "$key")" || true
  command -v setfacl >/dev/null 2>&1 && setfacl -R -x "u:${u},d:u:${u}" "$dir" 2>/dev/null
  # DIVE-10041: and he no longer reads the team's logins (rebuilt from who is left).
  declare -F _team_secret_grant >/dev/null 2>&1 && { _team_secret_grant "$key" >&2 || true; }
  type=$(registry_read 2>/dev/null | jq -r --arg n "$name" '.agents[$n].type // "claude"' 2>/dev/null) || type=claude
  md=$(persona_target "$name" "$type" 2>/dev/null) || return 0
  old=$(sudo -u "$u" cat "$md" 2>/dev/null) || return 0
  beg=$(_team_handoff_marker "$key"); end=$(_team_handoff_marker "$key" end)
  [[ "$old" == *"$beg"* ]] || return 0
  new=$(awk -v b="$beg" -v e="$end" '$0 == b {skip=1; next} skip && $0 == e {skip=0; next} !skip' <<<"$old")
  printf '%s\n' "$new" | sudo -u "$u" tee "$md" >/dev/null 2>&1 \
    || warn "[$name] could not take team '$key''s folder out of $md"
}

# The message a caller shows when _team_resolve_template did not produce a file.
_team_resolve_fail() {
  local ref="$1" rc="$2" why
  case "$rc" in
    1) fail "$E_NOT_FOUND" "no template '$ref' in $(_marketplace_slug) (try: 5dive team ls)" ;;
    3) fail "$E_NOT_FOUND" "the registry lists '$ref' but the entry carries no path — the registry index is broken, not your command" ;;
    4) why="the template body could not be fetched from the registry" ;;
    2?) why=$(_teams_index_diag "$(( rc - 20 ))") ;;
    *) why="unknown" ;;
  esac
  fail "$E_NOT_FOUND" "could not resolve template '$ref' — ${why}. This is NOT a claim that '$ref' does not exist; retry, or import a local file: 5dive team import ./<file>.5dive.yaml"
}

# -------- DIVE-11402: an import ends on the server, whoever is watching -------
#
# A hire from the app ran `team import` as one blocking call, and the box's shell
# service kills a call at 300 s. A three-agent team takes longer than that on a new
# server, so the import was cut before its last part: no kickoff, no team record,
# and a "couldn't add the team" over three agents that all said Ready. The import
# now runs in its own systemd unit (out of the caller's reach: the same reason and
# shape as `agent install --detach`, src/cmd_auth.sh). The caller still waits and
# still gets the import's own output and exit code; if the caller is killed, only
# the waiting ends. A second import of a team already being set up joins that run.
#
# Two things are kept. teams/<key>.import.json says how the team's last import
# stands (`project ls --json` hands it to the app): `running` with no such process
# left reads as failed. team-import/<ref>.log (root only) has every line with its
# time, which is what says where a slow import spent it.
TEAM_IMPORT_MAX_SEC="${TEAM_IMPORT_MAX_SEC:-1500}"

_team_import_rec_path() { printf '%s/teams/%s.import.json' "${STATE_DIR:-/var/lib/5dive}" "$1"; }

# <pid> -> "<boot id>:<start time>": tells this process from a later one that got
# its number. Nothing (rc 1) when there is no such process.
_team_import_proc_stamp() {
  local st boot; local -a f
  [[ "$1" =~ ^[0-9]+$ ]] || return 1
  { st=$(<"/proc/$1/stat"); } 2>/dev/null || return 1
  read -ra f <<<"${st##*) }"
  { boot=$(</proc/sys/kernel/random/boot_id); } 2>/dev/null || boot=""
  printf '%s:%s' "$boot" "${f[19]:-}"
}

# <record file> -> running | done | failed, or nothing without a record.
_team_import_rec_state() {
  local state pid stamp
  [[ -r "$1" ]] || return 0
  IFS=$'\t' read -r state pid stamp < <(jq -r '[.state // "", (.pid // 0 | tostring), .stamp // ""] | @tsv' "$1" 2>/dev/null) || return 0
  if [[ "$state" == running && "$(_team_import_proc_stamp "$pid")" != "$stamp" ]]; then state=failed; fi
  printf '%s' "$state"
}

# <key> <jq filter> [jq args...] -> rewrite the record. Best-effort: a record that
# cannot be written must not turn an import that works into a failure.
_team_import_rec_set() {
  local key="$1" filter="$2" f cur; shift 2
  [[ -n "$key" ]] || return 0
  f=$(_team_import_rec_path "$key")
  mkdir -p "${f%/*}" 2>/dev/null || return 0
  cur=$(jq -c 'objects' "$f" 2>/dev/null) || cur=""
  jq -c "$@" "$filter" <<<"${cur:-"{}"}" >"$f.tmp" 2>/dev/null \
    && chmod 644 "$f.tmp" 2>/dev/null && mv -f "$f.tmp" "$f" 2>/dev/null \
    || { rm -f "$f.tmp" 2>/dev/null; warn "could not record how this import stands ($f)"; }
  return 0
}

# Every team's last import, for `project ls --json`.
_team_imports_json() {
  local f state out='[]' one
  for f in "${STATE_DIR:-/var/lib/5dive}"/teams/*.import.json; do
    [[ -r "$f" ]] || continue
    state=$(_team_import_rec_state "$f")
    one=$(jq -c --arg s "$state" '{team, ref, state:$s, started_at, ended_at}' "$f" 2>/dev/null) || continue
    out=$(jq -c --argjson o "$one" '. + [$o]' <<<"$out" 2>/dev/null) || out='[]'
  done
  printf '%s' "$out"
}

# What an earlier import of <key> left unfinished:
#   {"prefix":"","made":[<agents it created>],"rewire":[<solo agents it took in>]}
# or {} when there is nothing to finish. <prev> is the record's state BEFORE this
# run. An import cut by a CLI older than the record left the manifest (written
# first) and no project row (written last): what it made is every declared agent
# created after that manifest and in no team.
_team_import_unfinished() {
  local key="$1" prev="$2" had_manifest="$3" spec="$4" f n
  if [[ -n "$prev" ]]; then
    [[ "$prev" == failed ]] || { printf '{}'; return 0; }
    jq -c 'if ((.made // []) + (.rewire // []) | length) > 0
           then {prefix: (.prefix // ""), made: (.made // []), rewire: (.rewire // [])} else {} end' \
      "$(_team_import_rec_path "$key")" 2>/dev/null || printf '{}'
    return 0
  fi
  [[ "$had_manifest" == 1 ]] || { printf '{}'; return 0; }
  [[ "$(db "SELECT COUNT(*) FROM projects WHERE key=$(sqlq "$key");" 2>/dev/null)" == 0 ]] || { printf '{}'; return 0; }
  local since at reg made='[]'
  f=$(_team_manifest_path "$key")
  since=$(stat -c %Y "$f" 2>/dev/null) || { printf '{}'; return 0; }
  reg=$(registry_read 2>/dev/null) || { printf '{}'; return 0; }
  while IFS=$'\t' read -r n at; do
    [[ -n "$n" && -n "$at" ]] || continue
    at=$(date -d "$at" +%s 2>/dev/null) || continue
    (( at >= since )) || continue
    [[ -z "$(_team_member_teams "$n")" ]] || continue
    made=$(jq -c --arg n "$n" '. + [$n]' <<<"$made")
  done < <(jq -r --argjson reg "$reg" '.agents | keys[] | . as $n | $reg.agents[$n] // empty | "\($n)\t\(.createdAt // "")"' <<<"$spec" 2>/dev/null)
  [[ "$made" != '[]' ]] || { printf '{}'; return 0; }
  jq -cn --argjson m "$made" '{prefix: "", made: $m, rewire: []}'
}

# Is this call one to hand to a unit? Root on a systemd box, and not already the job.
_team_import_wants_job() {
  local a
  [[ -z "${FIVEDIVE_TEAM_IMPORT_JOB:-}" ]] || return 1
  for a in "$@"; do [[ "$a" == -h || "$a" == --help ]] && return 1; done
  case "${FIVEDIVE_TEAM_IMPORT_DETACH:-}" in 1) return 0 ;; 0) return 1 ;; esac
  [[ $EUID -eq 0 && -d /run/systemd/system ]] || return 1
  command -v systemd-run >/dev/null 2>&1
}

# `team import <args>` through a unit. Prints what the import prints and returns
# its exit code. Nothing from the caller goes on the unit's command line or in its
# environment (any user can read both): the environment and arguments sit in a
# root-only script on /run that deletes itself as it starts.
#
# DIVE-11457: who asked is decided HERE, from the caller's own cgroup, because inside
# the unit every caller looks the same. The answer is the unit's name: only an import
# an agent did not start gets 5dive-owner-team-import-*, which _create_caller_is_agent
# reads back from the cgroup. A flag, an environment variable or a team's name (the
# <tag>, after the prefix) cannot produce it. Not known reads as an agent.
_team_import_unit() {
  lazy_need _create_caller_is_agent
  if declare -F _create_caller_is_agent >/dev/null && ! _create_caller_is_agent; then
    printf '5dive-owner-team-import-%s' "$1"
  else
    printf '5dive-team-import-%s' "$1"
  fi
}

_team_import_job() {
  local ref="" a skip=0 stdin=0
  for a in "$@"; do
    [[ "$a" == - || "$a" == *=- ]] && stdin=1
    if (( skip )); then skip=0; continue; fi
    case "$a" in
      --auth-profile|--telegram-token|--prefix|--type|--lang) skip=1 ;;
      -*) : ;;
      *) [[ -n "$ref" ]] || ref="$a" ;;
    esac
  done
  local tag; tag=$(basename -- "${ref:-none}" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9\n' '-' | cut -c1-48)
  local base="${FIVEDIVE_TEAM_IMPORT_DIR:-/run/5dive-team-import}" unit="" running="" u
  unit=$(_team_import_unit "$tag")
  local logdir="${STATE_DIR:-/var/lib/5dive}/team-import" dir="" log
  log="$logdir/$tag.log"
  { mkdir -p "$base" "$logdir" && chmod 700 "$base" "$logdir"; } 2>/dev/null \
    || { FIVEDIVE_TEAM_IMPORT_JOB=1 cmd_team import "$@"; return $?; }
  local lockfd; exec {lockfd}>"$base/$tag.lock"
  flock "$lockfd"
  for u in "5dive-owner-team-import-$tag" "5dive-team-import-$tag"; do
    systemctl is-active --quiet "$u" 2>/dev/null && { running="$u"; break; }
  done
  if [[ -n "$running" ]] && dir=$(cat "$base/$tag.current" 2>/dev/null) && [[ -d "$dir" ]]; then
    unit="$running"
    step "this team is already being set up on this server — waiting for that run"
  else
    find "$base" -mindepth 1 -maxdepth 1 -type d -name "$tag.*" -mmin +60 -exec rm -rf {} + 2>/dev/null || true
    dir=$(mktemp -d "$base/$tag.XXXXXX") || fail "$E_GENERIC" "could not stage the import"
    : >"$dir/err"; : >"$dir/out"; : >"$dir/stdin"
    (( stdin )) && cat >"$dir/stdin"
    local -a cmd=(bash "$(_compose_self)")
    (( JSON_MODE )) && cmd+=(--json)
    cmd+=(team import "$@")
    ( umask 077
      { export -p
        printf 'export FIVEDIVE_TEAM_IMPORT_JOB=1\ncd %q 2>/dev/null || cd /\nd=%q log=%q max=%q\ncmd=(' "$PWD" "$dir" "$log" "$TEAM_IMPORT_MAX_SEC"
        printf '%q ' "${cmd[@]}"
        cat <<'JOB'
)
exec 3<"$d/stdin"; rm -f "$d/stdin" "$d/job.sh"
umask 022
printf '%(%FT%T%z)T import started\n' -1 >>"$log"; chmod 600 "$log"
timeout --kill-after=20 "$max" "${cmd[@]}" <&3 3<&- >"$d/out" 2> >(
  while IFS= read -r l || [[ -n "$l" ]]; do
    printf '%s\n' "$l" >>"$d/err"; printf '%(%FT%T%z)T %s\n' -1 "$l" >>"$log"
  done; : >"$d/err.end")
rc=$?
# The last lines, but never a wait on something the import left running.
for _ in 1 2 3 4 5 6 7 8 9 10; do [[ -e "$d/err.end" ]] && break; sleep 0.1; done
printf '%(%FT%T%z)T import ended, exit %s\n' -1 "$rc" >>"$log"
printf '%s\n' "$rc" >"$d/rc.tmp" && mv -f "$d/rc.tmp" "$d/rc"
exit "$rc"
JOB
      } >"$dir/job.sh" )
    systemctl reset-failed "$unit" >/dev/null 2>&1 || true
    # KillMode=process: what a new agent's setup leaves running outlives the import,
    # as it did when the import ran under the caller.
    # Without the lock: a job that held it would keep a second caller from joining.
    if ! ( exec {lockfd}>&-
           exec systemd-run --quiet --collect --unit="$unit" --property=KillMode=process \
             -- /bin/bash "$dir/job.sh" ) </dev/null >/dev/null 2>&1; then
      # No unit to be had: run it here, as before.
      local here="$dir/stdin" rc=0
      exec {lockfd}>&-
      FIVEDIVE_TEAM_IMPORT_JOB=1 cmd_team import "$@" <"$here" || rc=$?
      rm -rf "$dir"
      return "$rc"
    fi
    printf '%s\n' "$dir" >"$base/$tag.current"
  fi
  exec {lockfd}>&-

  local seen=0 size gone=0 rc=""
  while :; do
    [[ -e "$dir/rc" ]] && rc=$(cat "$dir/rc")
    size=$(stat -c %s "$dir/err" 2>/dev/null) || size=$seen
    if (( size > seen )); then
      { tail -c "+$((seen + 1))" "$dir/err" | head -c "$((size - seen))" >&2; } || true
      seen=$size
    fi
    [[ -n "$rc" ]] && break
    # The exit code is written before the unit ends, so look for it once more.
    if (( gone )); then fail "$E_GENERIC" "the import stopped before it finished. Run it again: it carries on from where it stopped."; fi
    systemctl is-active --quiet "$unit" 2>/dev/null || gone=1
    sleep 0.3
  done
  cat "$dir/out"
  # The import said what went wrong itself; do not add "no reason given".
  (( rc == 0 )) || : >"$FIVE_REPORTED_FLAG" 2>/dev/null || true
  return "$rc"
}

# Bring an agent an earlier, cut import left half made to where a finished one is.
# Every step is one that can be run twice. 1 = some part failed (warned).
_compose_finish_seat() {
  local spec="$1" name="$2" spec_dir="$3" self="$4" agent_spec from bad=0 changed=0 err
  agent_spec=$(jq -c --arg n "$name" '.agents[$n]' <<<"$spec")
  if grep -qxF -- "$name" <<<"${COMPOSE_REPAIR_JOINED:-}"; then
    # It was here before the team: only its place in the team is ours to write.
    spec=$(_compose_adopted_spec "$spec" "$name")
  else
    # `agent import` records the pack as its last step: no record means the cut
    # came before that, and the persona or skills may be missing.
    from=$(jq -r '.pack_url // .pack_file // .pack // empty' <<<"$agent_spec")
    [[ -n "$(jq -r '.pack_url // empty' <<<"$agent_spec")" || -z "$(jq -r '.pack_file // empty' <<<"$agent_spec")" ]] \
      || from=$(_compose_resolve_path "$from" "$spec_dir")
    if [[ -n "$from" && -z "$(registry_read | jq -r --arg n "$name" 'if .agents[$n].pack then "yes" else empty end')" ]]; then
      if err=$(FIVEDIVE_PACK_ADD_SECTION=1 bash "$self" agent update "$name" "--from-pack=$from" --no-restart </dev/null 2>&1 >/dev/null); then
        changed=1
        if [[ -n "${COMPOSE_NAME_MAP:-}" ]]; then
          _compose_rename_persona_file "$name" "$(jq -r '.type // "claude"' <<<"$agent_spec")" "$COMPOSE_NAME_MAP" || true
        fi
      else
        warn "[$name] its persona and skills could not be finished${err:+ ($(tail -n 1 <<<"$err"))} — re-run the same import to retry"
        bad=1
      fi
    fi
    [[ -z "$from" ]] || _compose_pack_extra_skills "$agent_spec" "$name" "$self"
  fi
  local _COMPOSE_ROLE_SWAP=1 _COMPOSE_ROLE_CHANGED=0
  _compose_wire_role "$spec" "$name" "$spec_dir" "$self" || true
  (( _COMPOSE_ROLE_CHANGED )) && changed=1
  # Its session started without these instructions: load them now.
  if (( changed )); then
    bash "$self" agent restart "$name" </dev/null >/dev/null 2>&1 || warn "[$name] could not restart it to load its instructions: sudo 5dive agent restart $name"
  fi
  return "$bad"
}

# Has <agent> ever been given this goal? (A run cut after filing it did.)
_compose_goal_filed() {
  [[ -n "$(db "SELECT 1 FROM tasks WHERE assignee=$(sqlq "$1") AND title=$(sqlq "$2") LIMIT 1;" 2>/dev/null)" ]]
}

# Was <lead> ever given a kickoff, open or closed?
_compose_kickoff_ever() {
  [[ -n "$(db "SELECT 1 FROM tasks WHERE assignee=$(sqlq "$1") AND body LIKE '%'||$(sqlq "$(_compose_kickoff_marker "$1")")||'%' LIMIT 1;" 2>/dev/null)" ]]
}

cmd_team() {
  local sub="${1:-}"; shift || true
  case "$sub" in
    import) : ;;
    export)  cmd_team_export "$@"; return $? ;;   # DIVE-9107
    update)  _team_update_forward "$@" ;;   # DIVE-9116; the code is hosted@5dive-plugins' (DIVE-9330)
    plan)    _team_plan "$@"; return $? ;;
    freedom) cmd_team_freedom "$@"; return $? ;;   # DIVE-8853
    start)   _team_release start "$@"; return $? ;;
    decline) _team_release decline "$@"; return $? ;;
    leave)   _team_leave "$@"; return $? ;;
    rm|remove) _team_rm "$@"; return $? ;;
    ps)
      if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
        cat >&2 <<'HELP'
usage: 5dive team ps [<slug|path>] [--type=<harness>]
  Show a marketplace team's roster, state, scheduled loops and capability mode.
  With no slug, show every registry team whose complete roster is installed.
HELP
        return 0
      fi
      local ps_ref="${1:-}"
      if [[ -n "$ps_ref" && "$ps_ref" != --* ]]; then
        shift || true
        local ps_file ps_rc ps_one_idx="" ps_key
        if [[ ! -f "$ps_ref" ]]; then
          ps_one_idx=$(_teams_registry_index) || { ps_rc=$(( 20 + $? )); _team_resolve_fail "$ps_ref" "$ps_rc"; }
        fi
        ps_file=$(_team_resolve_template "$ps_ref" "$ps_one_idx") || { ps_rc=$?; _team_resolve_fail "$ps_ref" "$ps_rc"; }
        [[ "$ps_file" == "$ps_ref" ]] || _own_stage_trust "$ps_file"
        _team_assert_schema "$ps_file" "$ps_ref"
        ps_key=$(_team_slug_key "$ps_ref")
        [[ -n "$ps_one_idx" ]] && ps_key=$(_team_registry_key "$ps_ref" "$ps_one_idx")
        local COMPOSE_TEAM_MANIFEST
        COMPOSE_TEAM_MANIFEST=$(_team_manifest_path "$ps_key")
        cmd_compose_ps -f "$ps_file" "$@"
        return 0
      fi

      # A slug-free status command is the receipt shown after a one-command
      # marketplace import. Detect complete installed rosters from registry
      # state; do not persist a mutable "last import" pointer that can lie after
      # a second team is installed or removed.
      local ps_idx ps_rc ps_reg ps_slug ps_candidate ps_spec ps_res_rc ps_why
      local -a ps_matches=() ps_names=()
      local ps_unreadable=0
      ps_idx=$(_teams_registry_index); ps_rc=$?
      if (( ps_rc != 0 )); then
        fail "$E_NOT_FOUND" "cannot list installed teams — $(_teams_index_diag "$ps_rc"). Name a template instead: 5dive team ps <slug|path>"
      fi
      ps_reg=$(registry_read)
      while IFS= read -r ps_slug; do
        [[ -n "$ps_slug" ]] || continue
        # THE INDEX IS CARRIED IN, not refetched per slug: this loop is the one
        # caller that resolves N slugs, so `$ps_idx` here is what keeps the
        # whole command at a single index round trip.
        #
        # And the RETURN CODE is read rather than `|| continue`d. `|| continue`
        # swallowed rc 4 (the template BODY could not be fetched) and rc 21..25
        # (the index could not be read) identically to rc 1 (no such slug) — so
        # a dropped connection came out the bottom of this loop as the much
        # stronger claim that no roster is installed, which is the exact
        # conflation the rest of this path exists to remove, one level up.
        ps_candidate=$(_team_resolve_template "$ps_slug" "$ps_idx"); ps_res_rc=$?
        if (( ps_res_rc != 0 )); then
          case "$ps_res_rc" in
            1) : ;;   # the index named it and it is gone: genuinely absent, skip
            3) warn "registry entry '$ps_slug' carries no path — skipping it (the registry index is broken, not your command)" ;;
            4) ps_unreadable=$((ps_unreadable+1))
               ps_why="the template body could not be fetched from the registry"
               warn "could not read template '$ps_slug' — ${ps_why}; its roster is not counted here" ;;
            2?) ps_unreadable=$((ps_unreadable+1))
                ps_why=$(_teams_index_diag "$(( ps_res_rc - 20 ))")
                warn "could not read template '$ps_slug' — ${ps_why}; its roster is not counted here" ;;
            *) ps_unreadable=$((ps_unreadable+1))
               ps_why="the template could not be read (rc=$ps_res_rc)"
               warn "could not read template '$ps_slug' — ${ps_why}; its roster is not counted here" ;;
          esac
          continue
        fi
        _own_stage_trust "$ps_candidate"
        # A registry template this binary cannot read is skipped, not fatal: the
        # question here is "which rosters are installed", and one unreadable
        # template must not hide the ones that are.
        [[ "$(_team_schema_version "$ps_candidate")" -le "$TEAM_SCHEMA_MAX" ]] 2>/dev/null || continue
        ps_spec=$(TEAM_AUTH_PROFILE="${TEAM_AUTH_PROFILE:-__team_ps__}" _compose_parse "$ps_candidate" 2>/dev/null) || continue
        # DIVE-5606: a seat filled by an agent of another name is present.
        ps_spec=$(_compose_apply_seat_map "$ps_spec" \
                    "$(_team_seat_map_read "$(_team_registry_key "$ps_slug" "$ps_idx")" "$ps_reg")") || continue
        if jq -e --argjson reg "$ps_reg" \
          '(.agents | length) > 0 and ([.agents | keys[] as $n | $reg.agents[$n] != null] | all)' \
          <<<"$ps_spec" >/dev/null; then
          ps_matches+=("$ps_candidate"); ps_names+=("$ps_slug")
        fi
      done < <(jq -r '.companies[].slug' <<<"$ps_idx")
      # NOTHING MATCHED — and the two reasons are not the same answer. If any
      # template could not be READ, "no roster is installed" is a claim this
      # command did not earn: it never got to look. Say which it was.
      if (( ${#ps_matches[@]} == 0 )); then
        if (( ps_unreadable > 0 )); then
          fail "$E_NOT_FOUND" "could not determine which teams are installed — ${ps_why} ($ps_unreadable of the registry's templates could not be read). This is NOT a claim that no roster is installed; retry, or name one: 5dive team ps <slug|path>"
        fi
        fail "$E_NOT_FOUND" "no complete team roster from $(_marketplace_slug) is installed (try: 5dive team import <slug>)"
      fi
      local ps_i=0
      for ps_file in "${ps_matches[@]}"; do
        if (( ${#ps_matches[@]} > 1 )); then
          echo "TEAM  ${ps_names[$ps_i]}"
        fi
        COMPOSE_TEAM_MANIFEST=$(_team_manifest_path "$(_team_registry_key "${ps_names[$ps_i]}" "$ps_idx")") \
          cmd_compose_ps -f "$ps_file" "$@"
        ps_i=$((ps_i+1))
      done
      return 0 ;;
    ls|list)
      # Read live from the registry. A template published there is listed here
      # on the next call, on a box that has not been updated — which is the whole
      # point of the move (DIVE-4196).
      local ls_idx ls_rc
      ls_idx=$(_teams_registry_index); ls_rc=$?
      if (( ls_rc != 0 )); then
        fail "$E_NOT_FOUND" "cannot read the team registry — $(_teams_index_diag "$ls_rc"). A local file still imports: 5dive team import ./<file>.5dive.yaml"
      fi
      echo "Available templates ($(_marketplace_slug) → teams/):"
      # A template the registry advertises but this binary cannot read is LISTED
      # and marked, not hidden: a customer who sees nothing concludes the
      # registry is empty, and the actionable fact is that their CLI is old.
      jq -r --argjson max "$TEAM_SCHEMA_MAX" '
        .companies[]
        | "  \(.slug)\t\(.size // "?") roles\t\(.description // .name // "")\(if (.schemaVersion // 1) > $max then "   [needs a newer 5dive: schema v\(.schemaVersion)]" else "" end)"
      ' <<<"$ls_idx" | column -t -s$'\t' 2>/dev/null || jq -r '.companies[].slug' <<<"$ls_idx"
      return 0 ;;
    -h|--help|"" )
      _team_usage
      return 0 ;;
    *) fail "$E_USAGE" "unknown team subcommand: $sub (try: import, export, update, ps, ls, plan, start, decline, leave, rm)" ;;
  esac

  local ref="" profile="" type_override="" tg_token="" tg_token_set=0
  local name_prefix="" prefix_set=0 start_now=0 template_src="" lang="" allow_downgrade=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --start-now)      start_now=1 ;;   # DIVE-5729: skip the lead's plan-first hold
      --allow-downgrade) allow_downgrade=1 ;;   # DIVE-9116: a premium team may go back
      --lang=*)         lang="${1#--lang=}" ;;   # DIVE-6484: the owner's language
      --lang)           lang="$2"; shift ;;
      --template=*)     template_src="${1#--template=}" ;;   # DIVE-6088
      --auth-profile=*) profile="${1#--auth-profile=}" ;;
      --auth-profile)   profile="$2"; shift ;;
      --telegram-token=*) tg_token="${1#--telegram-token=}"; tg_token_set=1 ;;
      --telegram-token)   tg_token="$2"; tg_token_set=1; shift ;;
      # DIVE-4822. `prefix_set` is what distinguishes "the caller said nothing"
      # (choose one if the names are taken) from `--prefix=''` ("use the declared
      # names and adopt what is there"), which is the escape hatch for anyone who
      # WANTS today's merge. An empty string cannot carry that on its own.
      --prefix=*)       name_prefix="${1#--prefix=}"; prefix_set=1 ;;
      --prefix)         name_prefix="$2"; prefix_set=1; shift ;;
      # DIVE-3998: forwarded verbatim to `up`, which owns the validation and
      # the override itself. This wrapper stays thin on purpose.
      --type=*)         type_override="${1#--type=}" ;;
      --type)           type_override="$2"; shift ;;
      -h|--help)        _team_usage; return 0 ;;
      -*) fail "$E_USAGE" "unknown flag: $1" ;;
      *)  [[ -z "$ref" ]] && ref="$1" || fail "$E_USAGE" "extra arg: $1" ;;
    esac
    shift
  done
  [[ -n "$ref" ]] || fail "$E_USAGE" "usage: 5dive team import <slug|path>"
  [[ -z "$lang" || -n "$(_compose_kickoff_lang_norm "$lang")" ]] \
    || fail "$E_USAGE" "unknown --lang: $lang (known: ru, en, zh)"

  local file="" resolve_rc=0 template_dir="" reg_idx="" premium_json="" COMPOSE_PREMIUM_UPDATE=""
  # DIVE-12087: a team file or template the caller named is read with its access. What
  # is unpacked or fetched from here on is 5dive's own.
  local ref_file="$ref"
  if [[ -z "$template_src" && -f "$ref" ]]; then
    _own_rights_take ref_file "$ref" || fail "$E_NOT_FOUND" "cannot read $ref with your account"
  fi
  if [[ -n "$template_src" ]]; then
    # DIVE-6088: the template is handed in (5dive-api reads it from a partner's
    # private registry, which this box has no credential for). The registry is
    # never consulted, so a slug that is only in the public one cannot stand in
    # for it. <slug> names the team: its manifest, its project row, its key.
    [[ "$ref" =~ ^[a-z0-9][a-z0-9-]{0,63}$ ]] \
      || fail "$E_USAGE" "with --template, '$ref' must be the team's slug (lowercase letters, digits, dashes)"
    [[ "$template_src" == "-" && "$tg_token" == "-" ]] \
      && fail "$E_USAGE" "--template=- and --telegram-token=- both read stdin; pass only one of them that way"
    template_dir=$(mktemp -d) || fail "$E_GENERIC" "could not stage the template"
    file="$template_dir/${ref}.5dive.yaml"
    if [[ "$template_src" == "-" ]]; then
      cat >"$file"
    elif [[ -f "$template_src" ]]; then
      _own_rights_cat "$template_src" >"$file" \
        || { rm -rf "$template_dir"; fail "$E_NOT_FOUND" "template file not found: $template_src"; }
    else
      rm -rf "$template_dir"; fail "$E_NOT_FOUND" "template file not found: $template_src"
    fi
    [[ -s "$file" ]] || { rm -rf "$template_dir"; fail "$E_USAGE" "the template is empty"; }
  elif _team_is_bundle "$ref_file"; then
    # DIVE-9107: a team bundle (`team export`). It skipped registry signing, so
    # _team_bundle_unpack refuses traversal and link members before extracting.
    # Its manifest names the team; every seat's pack is a file inside it.
    local bundle_slug bundle_rc=0
    template_dir=$(mktemp -d) || fail "$E_GENERIC" "could not stage the team file"
    bundle_slug=$(_team_bundle_unpack "$ref_file" "$template_dir") || bundle_rc=$?
    case "$bundle_rc" in
      0) : ;;
      2) rm -rf "$template_dir"; fail "$E_VALIDATION" "refusing $ref: it holds a path outside the file or a link — a team file never does. Nothing was imported." ;;
      3) rm -rf "$template_dir"; fail "$E_VALIDATION" "$ref is not a team file (made by: 5dive team export <team>). One agent's pack imports with: 5dive agent import $ref --as=<name>" ;;
      4) local _pwhy; _pwhy=$(cat "$template_dir/.premium-why" 2>/dev/null); rm -rf "$template_dir"
         fail "$E_VALIDATION" "refusing $ref: ${_pwhy:-this premium team file did not verify}. Nothing was imported." ;;
      *) rm -rf "$template_dir"; fail "$E_VALIDATION" "cannot read $ref (not a readable .tar.gz)" ;;
    esac
    ref="$bundle_slug"
    file="$template_dir/team.5dive.yaml"
    # DIVE-9109: a premium file verified — say who signed it and whose copy it is.
    if [[ -f "$template_dir/.premium.json" ]]; then
      premium_json=$(cat "$template_dir/.premium.json")
      step "$(jq -r '"signed by 5dive: premium team \(.team) \(.version), licensed to \(.buyer.name // "") (account \(.buyer.account))"' <<<"$premium_json")"
      # DIVE-9116: over the installed team this is an UPDATE in place.
      local _pwhy=""
      COMPOSE_PREMIUM_UPDATE=$(_team_premium_update_from "$premium_json" "$allow_downgrade") || {
        _pwhy="$COMPOSE_PREMIUM_UPDATE"; rm -rf "$template_dir"; fail "$E_VALIDATION" "refusing $ref: ${_pwhy}. Nothing was changed."; }
      [[ -n "$COMPOSE_PREMIUM_UPDATE" ]] \
        && step "premium team $(jq -r .team <<<"$premium_json") is installed at ${COMPOSE_PREMIUM_UPDATE} — updating it in place to $(jq -r .version <<<"$premium_json"); each agent keeps its memory, channels and bot"
    fi
  else
    # Fetched here rather than inside the resolver, so the same index also
    # names the project key below (DIVE-7289: an old name keeps its key).
    if [[ ! -f "$ref" ]]; then
      reg_idx=$(_teams_registry_index) || { resolve_rc=$(( 20 + $? )); _team_resolve_fail "$ref" "$resolve_rc"; }
    fi
    file=$(_team_resolve_template "$ref" "$reg_idx") || { resolve_rc=$?; _team_resolve_fail "$ref" "$resolve_rc"; }
  fi
  if [[ -n "$template_dir" ]]; then _own_stage_trust "$template_dir"
  elif [[ "$file" != "$ref" ]]; then _own_stage_trust "${file%/*}"; fi
  # Refuse a template this binary cannot read BEFORE the parser sees it. A
  # half-parsed newer schema comes up as a roster missing whatever the new keys
  # wired, which is worse than not importing at all.
  _team_assert_schema "$file" "$ref"

  # --auth-profile fills the template's ${TEAM_AUTH_PROFILE}, and `up` puts every
  # seat that names no account on it (DIVE-7074). It used to do only the first,
  # and warned that it had no effect on a template that references no var.
  [[ -n "$profile" ]] && export TEAM_AUTH_PROFILE="$profile"

  # The lead's optional channel. Curated templates read it as ${TEAM_TG_TOKEN}
  # — ONE token for the whole company (a customer talks to the lead; the rest of
  # the roster is reachable in the dashboard and via `5dive agent send`).
  # `-` = read from stdin so the secret never enters argv.
  if (( tg_token_set )); then
    if [[ "$tg_token" == "-" ]]; then
      IFS= read -r tg_token || true
    fi
    [[ -n "$tg_token" ]] && export TEAM_TG_TOKEN="$tg_token"
  fi

  # DIVE-6088: every seat's pack link answers with a pack, before the first write
  # below (the manifest) and long before the first agent. `up` reads the flag and
  # does not fetch them a second time. A template that does not parse is left to
  # `up`, which refuses it before creating anything.
  local _COMPOSE_PACK_URLS_CHECKED=0 _pf_spec _pf
  if _pf_spec=$(_compose_parse "$file" 2>/dev/null); then
    _pf=$(_compose_preflight_pack_urls "$_pf_spec") || {
      [[ -n "$template_dir" ]] && rm -rf "$template_dir"
      fail "$E_VALIDATION" "${_pf} — team '$ref' was not imported and no agent was created"
    }
    _COMPOSE_PACK_URLS_CHECKED=1
  fi

  # ---- DIVE-4822: which NAMESPACE does this team come up in? -----------------
  #
  # The template slug is only in scope here, so `team import` CHOOSES the prefix
  # and `up` APPLIES it. The ladder, in order:
  #
  #   1. the caller said --prefix=<p>       -> that, validated by `up`
  #   2. the caller said --prefix=''        -> none; adopt whatever is on the box
  #   3. this template is already installed -> the prefix it was installed under,
  #                                            so a re-import is idempotent
  #   4. no declared name is taken          -> none; a virgin box is unchanged
  #   4b. every taken name is the SAME      -> none; those agents JOIN this team
  #       persona, solo (DIVE-5498)            (one persona = one agent per box)
  #   5. EVERY declared name is taken       -> none; this is a re-run of this same
  #                                            roster from before DIVE-4822, and
  #                                            renaming it would provision a
  #                                            second copy of a team that is
  #                                            already here
  #   6. SOME declared names are taken      -> the slug, because a partial overlap
  #                                            is another team's roster and
  #                                            adopting into it is the silent
  #                                            merge this row exists to stop
  #
  # Step 3 reads the project row written at the bottom of this function: its
  # lead_agent is `<prefix>-<root>`, so the prefix is recoverable with no new
  # column. That is also why the write happens even when the prefix is empty.
  local slug_key spec_for_prefix root_name
  slug_key=$(_team_slug_key "$ref")
  [[ -n "$reg_idx" ]] && slug_key=$(_team_registry_key "$ref" "$reg_idx")

  # DIVE-11402: how the last import of this team stands, read before this run
  # writes anything of its own.
  local _ti_prev="" _ti_had_manifest=0
  if [[ -n "$slug_key" ]]; then
    tasks_db_init 2>/dev/null || true
    local _ti_f; _ti_f=$(_team_import_rec_path "$slug_key")
    _ti_prev=$(_team_import_rec_state "$_ti_f")
    if [[ "$_ti_prev" == running ]]; then
      [[ "$(jq -r '.pid // 0' "$_ti_f" 2>/dev/null)" == "$BASHPID" ]] && _ti_prev=failed \
        || fail "$E_CONFLICT" "team '$slug_key' is already being set up on this server — wait for that to finish"
    fi
    [[ -e "$(_team_manifest_path "$slug_key")" ]] && _ti_had_manifest=1
  fi

  # DIVE-5038: persisted BEFORE `up`, because the role text naming it is written
  # on create only. Read by _compose_write_role_md through dynamic scope.
  local COMPOSE_TEAM_MANIFEST=""
  if [[ -n "$slug_key" ]]; then
    COMPOSE_TEAM_MANIFEST=$(_team_persist_manifest "$slug_key" "$file") || COMPOSE_TEAM_MANIFEST=""
  fi
  [[ -n "$COMPOSE_TEAM_MANIFEST" ]] || warn "could not save this team's manifest to $(_team_manifest_path "${slug_key:-<key>}") — the roster still comes up, but no role is told where its policy (e.g. channel tiers) lives. Copy the template there by hand and tell each role its path."
  spec_for_prefix=$(_compose_parse "$file" 2>/dev/null) || spec_for_prefix=""
  local spec_declared="$spec_for_prefix"

  # ---- DIVE-5606: a seat named by ROLE is filled by the PERSONA on the box ----
  # Before the ladder, so every rung reads the roster under the names it will
  # actually have: solo olivia fills startup's `ceo` seat, the root IS olivia,
  # and her name colliding with herself is the adopt-solo rung. The recorded map
  # of an earlier import is read first, so a re-import finds the team where it
  # left it instead of creating the `ceo` it once did not. Not under an explicit
  # --prefix=<p>: a namespace adopts nobody.
  local COMPOSE_SEAT_MAP="{}" COMPOSE_SEAT_AMBIGUOUS="[]"
  if [[ -n "$spec_for_prefix" ]] && { (( ! prefix_set )) || [[ -z "$name_prefix" ]]; }; then
    local _reg0 _fresh
    _reg0=$(registry_read 2>/dev/null || echo '{}')
    _fresh=$(_compose_seat_adoptions "$spec_for_prefix" "$_reg0" "$(_compose_org_bound)")
    COMPOSE_SEAT_MAP=$(jq -cn --argjson f "$_fresh" --argjson r "$(_team_seat_map_read "$slug_key" "$_reg0")" \
                         --argjson d "$spec_for_prefix" \
                         '($f.adopt // {}) + $r | with_entries(select($d.agents[.key] != null))' 2>/dev/null) \
      || COMPOSE_SEAT_MAP="{}"
    COMPOSE_SEAT_AMBIGUOUS=$(jq -c '.ambiguous // []' <<<"$_fresh" 2>/dev/null) || COMPOSE_SEAT_AMBIGUOUS="[]"
    if [[ "$COMPOSE_SEAT_MAP" != "{}" ]]; then
      spec_for_prefix=$(_compose_apply_seat_map "$spec_for_prefix" "$COMPOSE_SEAT_MAP") || {
        spec_for_prefix="$spec_declared"; COMPOSE_SEAT_MAP="{}"; }
    fi
    local _amb
    while IFS= read -r _amb; do
      [[ -n "$_amb" ]] && warn "$_amb"
    done < <(jq -r '.[] | "the \(.seat) seat is \(.pack)'"'"'s, and \(.pack) is on this box more than once (\(.agents | join(", "))) — none of them was picked to fill it, so a new \(.seat) is created. Fold the extra copies into one, then re-import to have it lead this seat."' <<<"$COMPOSE_SEAT_AMBIGUOUS" 2>/dev/null)
  fi
  root_name=""
  [[ -n "$spec_for_prefix" ]] && root_name=$(_compose_spec_root "$spec_for_prefix" 2>/dev/null) || root_name=""

  # DIVE-11402: an import that was cut is finished, under the names it used. The
  # ladder below would read its half-made agents as somebody else's.
  local _ti_resume='{}' COMPOSE_RESUME=0
  if [[ -n "$slug_key" && -n "$spec_for_prefix" && -z "$COMPOSE_PREMIUM_UPDATE" ]]; then
    _ti_resume=$(_team_import_unfinished "$slug_key" "$_ti_prev" "$_ti_had_manifest" "$spec_for_prefix") || _ti_resume='{}'
    if [[ "$_ti_resume" != '{}' ]] && (( prefix_set )) && [[ "$name_prefix" != "$(jq -r .prefix <<<"$_ti_resume")" ]]; then
      _ti_resume='{}'   # asked for under another name: a different roster
    fi
    if [[ "$_ti_resume" != '{}' ]]; then
      COMPOSE_RESUME=1; name_prefix=$(jq -r .prefix <<<"$_ti_resume")
      step "the last import of team '$slug_key' did not finish — carrying on from where it stopped"
    fi
  fi

  if (( ! prefix_set && ! COMPOSE_RESUME )) && [[ -n "$spec_for_prefix" ]]; then
    local _choice _rc
    _choice=$(_team_choose_prefix "$slug_key" "$spec_for_prefix" \
                "$(registry_read 2>/dev/null || echo '{}')" \
                "$(_team_installed_lead "$slug_key")" "$root_name" \
                "$(_compose_org_bound)"); _rc=$?
    # A namespace means somebody else's roster is in the way: nothing is adopted,
    # so the ladder is re-read under the template's own names.
    if [[ "$COMPOSE_SEAT_MAP" != "{}" ]] && { (( _rc != 0 )) || [[ -n "${_choice#*|}" ]]; }; then
      COMPOSE_SEAT_MAP="{}"; spec_for_prefix="$spec_declared"
      root_name=$(_compose_spec_root "$spec_for_prefix" 2>/dev/null) || root_name=""
      _choice=$(_team_choose_prefix "$slug_key" "$spec_for_prefix" \
                  "$(registry_read 2>/dev/null || echo '{}')" \
                  "$(_team_installed_lead "$slug_key")" "$root_name" \
                  "$(_compose_org_bound)"); _rc=$?
    fi
    case "$_rc" in
      0) name_prefix="${_choice#*|}" ;;
      *) fail "$E_VALIDATION" "$_choice" ;;
    esac
    case "${_choice%%|*}" in
      installed) step "team '$slug_key' is already installed as '$(_team_installed_lead "$slug_key")' — re-importing into the same namespace" ;;
      adopt-solo) step "$(_compose_name_collisions "$spec_for_prefix" "$(registry_read 2>/dev/null || echo '{}')" | paste -sd', ' -) already on this box on their own — they join this team instead of a second copy being made" ;;
      adopt-shared) step "$(_compose_name_collisions "$spec_for_prefix" "$(registry_read 2>/dev/null || echo '{}')" | paste -sd', ' -) already on this box — the same agents join this team too (one character is one agent per box, in every team that needs it)" ;;
      adopt-all) step "every agent this template declares is already on this box — adopting the existing roster rather than provisioning a second copy" ;;
      namespaced)
        local _clashes
        _clashes=$(_compose_name_collisions "$spec_for_prefix" "$(registry_read 2>/dev/null || echo '{}')" | paste -sd', ' -)
        warn "${_clashes} already exist(s) on this box and belong(s) to another team — importing '$slug_key' as '${name_prefix}-<name>' instead of merging into it. Pass --prefix=<p> to choose the namespace yourself, or --prefix='' to adopt the existing agents (which is what this used to do, silently)." ;;
    esac
  fi

  # DIVE-5498: with no namespace, a solo agent of the same persona JOINS the
  # team (role, manager, goals re-applied by `up`). Under a namespace nothing is
  # adopted — the roster comes up under new names and touches nobody.
  #
  # DIVE-5769: the same persona already in ANOTHER team is shared, not re-wired:
  # COMPOSE_ADOPT_SHARE. Every team on the box is frozen into explicit membership
  # first (_team_members_backfill), so an agent already recorded in THIS team —
  # a re-import — is neither re-wired nor shared again.
  local COMPOSE_ADOPT_REWIRE="" COMPOSE_ADOPT_SHARE="" COMPOSE_TEAM_KEY="$slug_key"
  _team_members_backfill "$slug_key" || true
  if [[ -z "$name_prefix" && -n "$spec_for_prefix" ]]; then
    local _reg1 _bound1 _sp
    _reg1=$(registry_read 2>/dev/null || echo '{}'); _bound1=$(_compose_org_bound)
    COMPOSE_ADOPT_REWIRE=$(_compose_adoptable_solo "$spec_for_prefix" "$_reg1" "$_bound1")
    while IFS= read -r _sp; do
      [[ -n "$_sp" ]] || continue
      grep -qxF -- "$_sp" <<<"$COMPOSE_ADOPT_REWIRE" && continue
      [[ -n "$slug_key" ]] && _team_is_member "$slug_key" "$_sp" && continue
      COMPOSE_ADOPT_SHARE+="${COMPOSE_ADOPT_SHARE:+$'\n'}$_sp"
    done < <(_compose_same_persona "$spec_for_prefix" "$_reg1")
  fi

  # DIVE-11402: which agents this import makes (now, or in the run it finishes) and
  # which solo ones it takes in, on record before the first of them is touched.
  local COMPOSE_REPAIR="" COMPOSE_REPAIR_JOINED=""
  if [[ -n "$slug_key" && -n "$spec_for_prefix" ]]; then
    local _ti_reg _ti_lists _ti_names="$spec_for_prefix" _ti_pid=$BASHPID
    if [[ -n "$name_prefix" ]]; then _ti_names=$(_compose_apply_name_prefix "$spec_for_prefix" "$name_prefix" 2>/dev/null) || _ti_names=""; fi
    _ti_reg=$(registry_read 2>/dev/null) || _ti_reg='{}'
    _ti_lists=$(jq -cn --argjson was "$_ti_resume" --argjson reg "$_ti_reg" --argjson spec "${_ti_names:-"{}"}" --arg solo "$COMPOSE_ADOPT_REWIRE" '
      ($spec.agents // {} | keys) as $decl
      | (($was.rewire // []) | map(select(. as $n | $decl | index($n)))) as $wasin
      | (($was.made // []) | map(select(. as $n | $decl | index($n)))) as $wasmade
      | ($wasmade + [$decl[] | select($reg.agents[.] == null)] | unique) as $made
      | {made: $made,
         rewire: ($wasin + ($solo | split("\n") | map(select(length > 0))) - $made | unique),
         repair: ($wasmade + $wasin | map(select($reg.agents[.] != null)) | unique),
         joined: ($wasin - $wasmade)}' 2>/dev/null) || _ti_lists='{"made":[],"rewire":[],"repair":[],"joined":[]}'
    COMPOSE_REPAIR=$(jq -r '.repair[]' <<<"$_ti_lists"); COMPOSE_REPAIR_JOINED=$(jq -r '.joined[]' <<<"$_ti_lists")
    if [[ -n "$COMPOSE_REPAIR" ]]; then   # finished below, so neither taken in nor shared again
      COMPOSE_ADOPT_REWIRE=$(grep -vxF -- "$COMPOSE_REPAIR" <<<"$COMPOSE_ADOPT_REWIRE") || COMPOSE_ADOPT_REWIRE=""
      COMPOSE_ADOPT_SHARE=$(grep -vxF -- "$COMPOSE_REPAIR" <<<"$COMPOSE_ADOPT_SHARE") || COMPOSE_ADOPT_SHARE=""
    fi
    _team_import_rec_set "$slug_key" '{team:$k, ref:$r, state:"running", pid:$p, stamp:$s, started_at:$t, ended_at:null, prefix:$x, made:$l.made, rewire:$l.rewire}' \
      --arg k "$slug_key" --arg r "$ref" --argjson p "$_ti_pid" --arg s "$(_team_import_proc_stamp "$_ti_pid")" \
      --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg x "$name_prefix" --argjson l "$_ti_lists"
  fi

  local _seat _agent
  while IFS=$'\t' read -r _seat _agent; do
    [[ -n "$_seat" ]] && step "$_agent is already on this box with the persona the '$_seat' seat asks for — $_agent fills that seat under its own name (memory, channels and bot kept), and every teammate addresses $_agent"
  done < <(jq -r 'to_entries[] | "\(.key)\t\(.value)"' <<<"$COMPOSE_SEAT_MAP" 2>/dev/null)

  step "importing team from $file"
  local -a _up_args=(-f "$file")
  [[ -n "$type_override" ]] && _up_args+=("--type=$type_override")
  [[ -n "$profile"       ]] && _up_args+=("--auth-profile=$profile")
  [[ -n "$name_prefix"   ]] && _up_args+=("--prefix=$name_prefix")
  (( start_now )) && _up_args+=(--start-now)
  [[ -n "$lang"          ]] && _up_args+=("--lang=$lang")
  local _up_rc=0
  cmd_compose_up "${_up_args[@]}" || _up_rc=$?
  # The staged template may hold pack links; they are live for minutes, not kept.
  [[ -n "$template_dir" ]] && rm -rf "$template_dir"
  if (( _up_rc != 0 )); then
    _team_import_rec_set "$slug_key" '.state = "failed" | .ended_at = $t' --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    return "$_up_rc"
  fi
  _team_seat_map_write "$slug_key" "$COMPOSE_SEAT_MAP" || true
  # DIVE-9109: keep the signed label of a premium team (version, buyer) on the box.
  [[ -n "$premium_json" ]] && _team_premium_record "$premium_json"
  # DIVE-5769: who is in this team, under the names the roster came up with.
  if [[ -n "$slug_key" && -n "$spec_for_prefix" ]]; then
    local _final="$spec_for_prefix"
    [[ -n "$name_prefix" ]] && _final=$(_compose_apply_name_prefix "$spec_for_prefix" "$name_prefix")
    _team_members_write "$slug_key" "$_final" || true
    # DIVE-6991: the team's shared folder, after `up` (its members' unix users
    # must exist). Best-effort, like the rows below: no folder is a warning.
    local _hdir _hm
    local -a _hmembers=()
    mapfile -t _hmembers < <(jq -r '.agents | keys[]' <<<"$_final" 2>/dev/null)
    if _hdir=$(_team_handoff_ensure "$slug_key" "${_hmembers[@]+"${_hmembers[@]}"}"); then
      step "team folder: $_hdir (every teammate reads and writes it)"
      for _hm in "${_hmembers[@]+"${_hmembers[@]}"}"; do
        _sp_user_exists "agent-${_hm}" && _team_handoff_tell "$slug_key" "$_hm" "$_hdir"
      done
    else
      warn "could not create team '$slug_key''s shared folder $(_team_handoff_path "$slug_key") — teammates can hand over text, but not a file. Re-run the import to retry."
    fi
  fi

  # ---- DIVE-4822: an import now writes the TEAM, not just the roster ---------
  # Best-effort, and deliberately AFTER the roster is up: a team row over a
  # roster that failed to provision is worse than no row, and neither of these
  # writes may turn a successful import into a failure (the same posture
  # `loops:` and `team.requires:` already take).
  local _lead=""
  [[ -n "$root_name" ]] && _lead="${name_prefix:+${name_prefix}-}${root_name}"
  _team_record_team "$slug_key" "$_lead" "$ref" || true
  _team_tag_root_coordinator "$_lead" || true
  _team_import_rec_set "$slug_key" '.state = "done" | .ended_at = $t' --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}

# -------- DIVE-5729: team plan / start / decline -------------------------------
#
# The release half of the lead's plan-first hold (see _compose_hold_open). Each
# verb names a lead, or none when the box has exactly one team waiting.

# A closed kickoff of <lead> that still holds open rows, as "<id> <ident>".
_team_kickoff_closed_holding() {
  db "SELECT k.id || ' ' || k.ident FROM tasks k
      WHERE k.kind='standard' AND k.assignee=$(sqlq "$1")
        AND k.status IN ('done','cancelled')
        AND k.body LIKE '%'||$(sqlq "$(_compose_kickoff_marker "$1")")||'%'
        AND EXISTS (SELECT 1 FROM task_deps d JOIN tasks t ON t.id=d.task_id
                    WHERE d.blocked_by=k.id AND t.status NOT IN ('done','cancelled'))
      ORDER BY k.id DESC LIMIT 1;" 2>/dev/null | head -1
}

# Resolve <lead> to its open kickoff. Sets TP_LEAD, TP_KID, TP_KIDENT, or fails.
_team_kickoff_resolve() {
  local lead="${1:-}" rows n
  tasks_db_init
  if [[ -n "$lead" ]]; then
    rows=$(_compose_kickoff_open "$lead")
    # A kickoff some other path closed (a gate tap, say) still holds its rows —
    # the cascade refuses to release them — so it is still answerable here.
    [[ -n "$rows" ]] || rows=$(_team_kickoff_closed_holding "$lead")
    [[ -n "$rows" ]] || fail "$E_NOT_FOUND" "nothing of $lead's team is waiting for a yes (no open kickoff for $lead) — its work has already been started or declined, or it was imported with --start-now"
    TP_LEAD="$lead"
  else
    rows=$(db "SELECT assignee || ' ' || id || ' ' || ident FROM tasks
               WHERE kind='standard' AND status NOT IN ('done','cancelled')
                 AND body LIKE 'team kickoff: %(5dive.yaml)%'
               ORDER BY id;" 2>/dev/null)
    n=$(grep -c . <<<"$rows" || true)
    (( n > 0 )) || fail "$E_NOT_FOUND" "no team on this box is waiting for a yes"
    (( n == 1 )) || fail "$E_USAGE" "$n teams are waiting for a yes — name the lead: $(awk '{print $1}' <<<"$rows" | paste -sd' ' -)"
    TP_LEAD="${rows%% *}"; rows="${rows#* }"
  fi
  TP_KID="${rows%% *}"; TP_KIDENT="${rows#* }"
}

# The held rows behind a kickoff, one per line: ident kind assignee schedule title,
# split on \x1f (a goal has no schedule, and IFS collapses an empty field between tabs).
_team_held_rows() {
  db "SELECT t.ident || x'1f' || CASE WHEN t.kind='recurring' THEN 'loop' ELSE 'goal' END
          || x'1f' || COALESCE(t.assignee,'') || x'1f' || COALESCE(t.schedule,'')
          || x'1f' || replace(replace(t.title, x'1f', ' '), x'0a', ' ')
      FROM task_deps d JOIN tasks t ON t.id=d.task_id
      WHERE d.blocked_by=${1} AND t.status NOT IN ('done','cancelled')
      ORDER BY t.kind, t.assignee, t.id;" 2>/dev/null
}

_team_plan() {
  local lead=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -h|--help) _team_usage; return 0 ;;
      -*) fail "$E_USAGE" "unknown flag: $1" ;;
      *)  [[ -z "$lead" ]] && lead="$1" || fail "$E_USAGE" "unexpected arg: $1" ;;
    esac
    shift
  done
  local TP_LEAD TP_KID TP_KIDENT
  _team_kickoff_resolve "$lead"
  local rows; rows=$(_team_held_rows "$TP_KID")
  if (( JSON_MODE )); then
    ok "" '{lead:$l, kickoff:$k, held:$h}' --arg l "$TP_LEAD" --arg k "$TP_KIDENT" \
      --argjson h "$(jq -Rc 'select(length>0) | split("\u001f") | {ident:.[0], kind:.[1], assignee:.[2], schedule:(if .[3]=="" then null else .[3] end), title:.[4]}' <<<"$rows" | jq -sc .)"
    return 0
  fi
  echo "${TP_LEAD}'s team is waiting for the owner's yes (kickoff ${TP_KIDENT}). Nothing below has started:"
  local ident kind who sched title
  while IFS=$'\x1f' read -r ident kind who sched title; do
    [[ -n "$ident" ]] || continue
    printf '  %-10s %-4s  %-14s %s%s\n' "$ident" "$kind" "$who" "$title" "${sched:+   (runs on '$sched')}"
  done <<<"$rows"
  [[ -n "$rows" ]] || echo "  (nothing is held)"
  echo ""
  echo "  start all of it:        5dive team start $TP_LEAD"
  echo "  start all but some:     5dive team start $TP_LEAD --skip=<TASK-N>,<TASK-N>"
  echo "  start none of it:       5dive team decline $TP_LEAD"
  echo "  wait for the answer:    5dive task park $TP_KIDENT --reason=\"waiting for my owner's answer to the plan\" --wake=+3d"
}

# _team_release start|decline [<lead>] [--skip=<DIVE-N>,...]
#
# ORDER: every --skip is checked against the held set BEFORE anything changes. A
# typo'd ident must not start the job the owner just said no to, and a partial
# release on a refusal would be exactly that. Skipped rows are CANCELLED, which
# for a loop means its template never fires (the materializer fires todo
# templates only) and a re-import does not re-create it (the reconcile counts a
# cancelled template as present), so the owner's no stays a no.
_team_release() {
  local mode="$1"; shift
  local lead="" skip_csv=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --skip=*)  skip_csv+="${skip_csv:+,}${1#*=}" ;;
      -h|--help) _team_usage; return 0 ;;
      -*) fail "$E_USAGE" "unknown flag: $1" ;;
      *)  [[ -z "$lead" ]] && lead="$1" || fail "$E_USAGE" "unexpected arg: $1" ;;
    esac
    shift
  done
  [[ "$mode" == "start" || -z "$skip_csv" ]] || fail "$E_USAGE" "--skip is for 'team start'; 'team decline' already starts none of it"
  local TP_LEAD TP_KID TP_KIDENT
  _team_kickoff_resolve "$lead"
  local rows; rows=$(_team_held_rows "$TP_KID")
  local -a held=() skip=() bad=()
  local ident _rest s
  while IFS=$'\x1f' read -r ident _rest; do [[ -n "$ident" ]] && held+=("$ident"); done <<<"$rows"
  local held_list; held_list=$(printf '%s\n' "${held[@]+"${held[@]}"}")
  local IFS_save="$IFS"; IFS=','
  for s in $skip_csv; do
    s="${s// /}"; [[ -n "$s" ]] || continue
    s="${s^^}"
    [[ "$s" =~ ^[0-9]+$ ]] && s=$(db "SELECT ident FROM tasks WHERE id=${s};" 2>/dev/null)
    if grep -qxF -- "$s" <<<"$held_list"; then skip+=("$s"); else bad+=("$s"); fi
  done
  IFS="$IFS_save"
  (( ${#bad[@]} == 0 )) || fail "$E_VALIDATION" "not held behind $TP_KIDENT: ${bad[*]} — nothing was started. See what is held: 5dive team plan $TP_LEAD"

  local started=0 left=0 h
  local -a left_off=() failed=()
  local skip_list; skip_list=$(printf '%s\n' "${skip[@]+"${skip[@]}"}")
  local drop
  for h in "${held[@]+"${held[@]}"}"; do
    drop=0
    if [[ "$mode" == "decline" ]]; then drop=1
    elif grep -qxF -- "$h" <<<"$skip_list"; then drop=1; fi
    if (( drop )); then
      if ( cmd_task_cancel "$h" --result="Left off: the owner did not approve it when $TP_LEAD sent the team's plan (DIVE-5729)." ) >/dev/null 2>&1; then
        left_off+=("$h"); left=$((left+1))
      else
        failed+=("$h")
      fi
    else
      if ( cmd_task_unblock "$h" --by="$TP_KIDENT" ) >/dev/null 2>&1; then
        ((started++)) || true
      else
        failed+=("$h")
      fi
    fi
  done
  # The kickoff closes LAST, so a release cut short leaves it open and re-runnable
  # (the rows already released are no longer behind it, so a second run only
  # touches what is left).
  local result
  if [[ "$mode" == "decline" ]]; then
    result="The owner declined the team's plan; none of its ${left} held goal(s) and job(s) were started."
  else
    result="The owner approved the team's plan: ${started} goal(s) and job(s) started${left_off[*]:+, left off: ${left_off[*]}}."
  fi
  if (( ${#failed[@]} == 0 )) && [[ "$(db "SELECT status FROM tasks WHERE id=${TP_KID};")" =~ ^(done|cancelled)$ ]]; then
    :   # closed earlier by another path; its rows are now answered
  elif (( ${#failed[@]} == 0 )); then
    ( cmd_task_done "$TP_KIDENT" --result="$result" ) >/dev/null 2>&1 \
      || ( cmd_task_cancel "$TP_KIDENT" --result="$result" ) >/dev/null 2>&1 \
      || warn "could not close $TP_KIDENT — close it by hand: 5dive task done $TP_KIDENT --result=\"$result\""
  else
    warn "could not release ${failed[*]} — $TP_KIDENT stays open; re-run: 5dive team $mode $TP_LEAD${skip_csv:+ --skip=$skip_csv}"
  fi
  ok "$result" '{lead:$l, kickoff:$k, mode:$m, started:($s|tonumber), left_off:$lo, failed:$f}' \
    --arg l "$TP_LEAD" --arg k "$TP_KIDENT" --arg m "$mode" --arg s "$started" \
    --argjson lo "$(printf '%s\n' "${left_off[@]+"${left_off[@]}"}" | jq -R 'select(length>0)' | jq -sc .)" \
    --argjson f "$(printf '%s\n' "${failed[@]+"${failed[@]}"}" | jq -R 'select(length>0)' | jq -sc .)"
  (( ${#failed[@]} == 0 )) || return "$E_GENERIC"
}

cmd_compose_ps() {
  local file="" type_override=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -f|--file)    file="$2"; shift ;;
      --file=*)     file="${1#--file=}" ;;
      --type=*)     type_override="${1#--type=}" ;;
      --type)       type_override="$2"; shift ;;
      -h|--help)
        # NO BACKTICKS AND NO $(...) IN THIS HEREDOC. The delimiter is unquoted
        # on purpose (the sibling helps interpolate ${!TYPE_BIN[*]}), so a
        # backtick is a command substitution: `up --type=<harness>` got RUN, and
        # `<harness>` inside it is a redirection — bash printed a syntax error
        # above the usage text and swallowed the phrase. shellcheck SC1073
        # caught it; it is a runtime defect, not a lint.
        cat >&2 <<HELP
usage: 5dive ps [-f file] [--type=<harness>]
  Show status of agents declared in 5dive.yaml.

  --type=<harness>  Read the spec the way 'up --type=<harness>' would. Pass the
                    same flag you brought the roster up with, or the 'type'
                    column reports the spec's own harness for agents created on
                    another one.
HELP
        return 0 ;;
      *) fail "$E_USAGE" "unknown flag: $1" ;;
    esac
    shift
  done
  # DIVE-3998: `ps` reports the DECLARED type straight out of the spec. Without
  # this the column contradicts a roster brought up with `up --type=` — it would
  # say claude for agents that are codex, which is drift reported where there is
  # none. Same guard as `up`: an unknown harness is a usage error, not a column.
  if [[ -n "$type_override" ]]; then
    is_known_type "$type_override" \
      || fail "$E_NOT_FOUND" "unknown --type: $type_override (known: ${!TYPE_BIN[*]})"
  fi
  if [[ -z "$file" ]]; then
    file=$(_compose_default_file) \
      || fail "$E_NOT_FOUND" "no 5dive.yaml or 5dive.yml in $(pwd) — pass -f <file>"
  fi
  [[ -f "$file" ]] || fail "$E_NOT_FOUND" "spec file not found: $file"
  ensure_state_ro   # read-only: compose ps must work for non-root agents

  local spec self browser_mode
  spec=$(_compose_parse "$file") || fail "$E_VALIDATION" "spec parse failed"
  # DIVE-5606: under `team ps`, a seat `team import` filled with an agent of
  # another name reports that agent, not a missing `ceo`.
  if [[ -n "${COMPOSE_TEAM_MANIFEST:-}" ]]; then
    local _ps_key="${COMPOSE_TEAM_MANIFEST##*/}"; _ps_key="${_ps_key%.5dive.yaml}"
    spec=$(_compose_apply_seat_map "$spec" "$(_team_seat_map_read "$_ps_key" "$(registry_read 2>/dev/null || echo '{}')")") \
      || fail "$E_VALIDATION" "could not apply this team's adopted seats to the spec"
  fi
  if [[ -n "$type_override" ]]; then
    spec=$(_compose_apply_type_override "$spec" "$type_override") \
      || fail "$E_VALIDATION" "could not apply --type=$type_override to the spec"
  fi
  self=$(_compose_self)
  browser_mode=$(_compose_browser_mode "$spec" "$self")
  tasks_db_init 2>/dev/null || true
  local reg
  reg=$(registry_read)

  local names rows="[]"
  mapfile -t names < <(jq -r '.agents | keys[]' <<<"$spec")
  local name
  for name in "${names[@]}"; do
    local declared_type exists active loops
    declared_type=$(jq -r --arg n "$name" '.agents[$n].type // "?"' <<<"$spec")
    exists=$(jq           --arg n "$name" '.agents[$n] != null'     <<<"$reg")
    if [[ "$exists" == "true" ]]; then
      active=$(systemctl is-active "5dive-agent@${name}.service" 2>/dev/null || echo unknown)
    else
      active="missing"
    fi
    loops=$(db "SELECT COALESCE(json_group_array(json_object(
                  'title', title, 'schedule', COALESCE(schedule,''))), '[]')
                FROM tasks WHERE kind='recurring' AND assignee=$(sqlq "$name");" 2>/dev/null | head -1)
    [[ -n "$loops" ]] || loops='[]'
    rows=$(jq -c --arg n "$name" --arg t "$declared_type" --arg a "$active" --argjson l "$loops" \
      '. + [{name:$n, type:$t, state:$a, loops:$l}]' <<<"$rows")
  done

  # DIVE-5038: `team ps` names the team's manifest — the file its roles read
  # policy from and the one to edit. Shown only when it exists on this box.
  local manifest="${COMPOSE_TEAM_MANIFEST:-}"
  [[ -n "$manifest" && -f "$manifest" ]] || manifest=""
  # DIVE-6991: and the folder its members hand files over in.
  local handoff=""
  [[ -n "${_ps_key:-}" ]] && handoff=$(_team_handoff_path "$_ps_key")
  [[ -n "$handoff" && -d "$handoff" ]] || handoff=""

  if (( JSON_MODE )); then
    ok "" '{file:$f, agents:$rows} + (if $bm == "" then {} else {capabilities:{browser:$bm}} end) + (if $mf == "" then {} else {manifest:$mf} end) + (if $hd == "" then {} else {folder:$hd} end)' \
      --arg f "$file" --argjson rows "$rows" --arg bm "$browser_mode" --arg mf "$manifest" --arg hd "$handoff"
  else
    [[ -n "$manifest" ]] && echo "MANIFEST    $manifest"
    [[ -n "$handoff" ]] && echo "FOLDER      $handoff"
    [[ -n "$browser_mode" ]] && echo "PUBLISHING  $browser_mode"
    echo "$rows" | jq -r '
      (["NAME","TYPE","STATE","LOOP SCHEDULES"] | @tsv),
      (.[] | [.name, .type, .state,
              ([.loops[] | "\(.schedule) \(.title)"] | join("; ") | if . == "" then "-" else . end)] | @tsv)
    ' | column -t -s $'\t'
  fi
}
