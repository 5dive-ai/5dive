# ---------------------------------------------------------------------------
# DIVE-4522: a box-level plugin install is not a seat-level one
# ---------------------------------------------------------------------------
# `5dive plugin add browser@5dive-plugins` enables a plugin for the BOX:
# $STATE_DIR/plugins/enabled/<key> points at the version-keyed cache dir and
# installed.json records what was declared. Nothing in that sequence touches an
# agent seat, and a `skill` plugin is only real when the seat's harness LOADS it.
#
# Measured 2026-09-14 on lodar's canary (exact-swallow, 4 seats): browser had
# been enabled at the box level since the Sep 11 provision, shipped
# skills/connect-site, and every seat's ~/.claude/plugins/installed_plugins.json
# listed telegram + dashboard ONLY. Four agents, one browser they could not see.
# Per-seat registration ran exactly once, at agent create, and only for the
# seat's CHANNEL plugins — so a plugin added after a seat exists reached nobody,
# and `plugin add` printed "registers: channel,verb,skill" while registering the
# skill half with no one.
#
# This file is the walker that closes that: at `plugin add`, at `plugin
# upgrade`, at agent create, and in reverse at `plugin remove`.
#
# THE TRAP, and it is why every call here is a NON-LOGIN shell with
# CLAUDE_CONFIG_DIR unset. /etc/profile.d/5dive-shared-configs.sh exports
# CLAUDE_CONFIG_DIR=/home/claude/.claude for every login shell on the box, so
# `sudo -u agent-x bash -lc 'claude plugin install browser@5dive-plugins'` reads
# CLAUDE's config, finds no 5dive-plugins marketplace there, and fails with
# "Plugin 'browser' not found in marketplace '5dive-plugins'" — a message that
# names the wrong cause and cost 10 minutes on the canary. install_channel_
# plugin_for_agent already avoids it the same way; this is the second caller,
# not a new discovery.

# The capabilities that make a plugin SEAT-FACING. A plugin declaring neither
# registers with nobody — that is the line-339 warning in cmd_plugin.sh staying
# true, and it is what the mutant arm in the unit suite grades. `channel` is
# deliberately NOT here: channel plugins are installed per seat by
# install_channel_for_agent, which also npm-installs deps and patches the start
# script, and running this walker over them would half-install a service.
PLUGIN_SEAT_CAPS="${PLUGIN_SEAT_CAPS:-skill mcp}"

# plugin_seat_is_seat_facing <space-separated-caps> -> 0 when a seat must learn
# about this plugin.
plugin_seat_is_seat_facing() {
  local caps=" ${1:-} " c
  for c in $PLUGIN_SEAT_CAPS; do
    [[ "$caps" == *" $c "* ]] && return 0
  done
  return 1
}

# The seat's HOME. PERSONA_HOME_ROOT is the seam persona_target() already uses,
# so the unit suite exercises the real writers against a temp tree rather than
# asserting on greps — same seam, same reason.
_plugin_seat_home() { printf '%s/agent-%s\n' "${PERSONA_HOME_ROOT:-/home}" "${1:-}"; }
_plugin_seat_installed_json() { printf '%s/.claude/plugins/installed_plugins.json\n' "$(_plugin_seat_home "${1:-}")"; }

# A registry row whose home directory is gone is NOT a seat anything can be
# installed into. One predicate, used by the walker and by the report, because
# when they disagreed the report named a seat the walk had skipped and the fix it
# printed — re-run the walk — skipped it again. A warning whose stated remedy is
# a no-op is a hold nobody can lift, so the two must read the same seat set.
plugin_seat_home_exists() { [[ -d "$(_plugin_seat_home "${1:-}")" ]]; }

# plugin_seat_rows -> "<name>\t<type>" for every registered agent.
# Reads the registry and nothing else; stubbed in tests by stubbing registry_read.
plugin_seat_rows() {
  local reg; reg=$(registry_read 2>/dev/null || echo '{}')
  jq -r '(.agents // {}) | to_entries[] | [.key, (.value.type // "claude")] | @tsv' <<<"$reg" 2>/dev/null || true
}

# plugin_seat_version <name> <plugin> <marketplace> -> the version that seat's
# claude has PINNED in its installed_plugins.json, empty when it has none. This
# is the version the seat's next session LOADS — not the box's record, and not
# whatever sits in the seat's plugin cache (DIVE-6304: 1.41.0 was in the cache
# while the pin, and so the skill text the agent ran, stayed 1.39.0).
plugin_seat_version() {
  local f; f=$(_plugin_seat_installed_json "${1:-}")
  [[ -f "$f" ]] || return 0
  jq -r --arg k "${2:-}@${3:-}" '((.plugins // {})[$k] // [])[0].version // empty' "$f" 2>/dev/null || true
}

# _plugin_seat_version_ge <a> <b> -> 0 when version a >= b (sort -V order).
_plugin_seat_version_ge() {
  [[ "${1:-}" == "${2:-}" ]] && return 0
  [[ "$(printf '%s\n%s\n' "${1:-}" "${2:-}" | sort -V | head -1)" == "${2:-}" ]]
}

# plugin_seat_session_pid <name> -> the pid of the seat's running claude
# session, empty when none can be located. doctor's own locator (DIVE-3958:
# unit cgroup + executable, never a per-UID grep) when it is in the bundle; a
# function so the unit suite can stand in for systemd.
plugin_seat_session_pid() {
  declare -F doctor_seat_claude_pid >/dev/null 2>&1 || return 0
  doctor_seat_claude_pid "${1:-}" "agent-${1:-}" 2>/dev/null || true
}

# plugin_seat_registered <name> <plugin> <marketplace> -> 0 when that seat's
# claude already carries the plugin. This is the state that was invisible: it
# reads the SEAT's file, never the box's installed.json.
plugin_seat_registered() {
  local f; f=$(_plugin_seat_installed_json "${1:-}")
  [[ -f "$f" ]] || return 1
  jq -e --arg k "${2:-}@${3:-}" '((.plugins // {})[$k] // []) | length > 0' "$f" >/dev/null 2>&1
}

# The clone URL a SEAT can use for a marketplace this box has registered.
# A `local` marketplace deliberately returns non-zero: the seat cannot clone a
# path that only root can read, and pretending otherwise would produce a seat
# whose marketplace entry points at a directory it gets EACCES on.
_plugin_seat_mkt_repo() {
  local mkt="${1:-}" src kind mj; mj="$(_plugin_mkt_json)"
  [[ -f "$mj" ]] || return 1
  src=$(jq -r --arg n "$mkt" '.[$n].source // ""' "$mj" 2>/dev/null)
  kind=$(jq -r --arg n "$mkt" '.[$n].kind // ""' "$mj" 2>/dev/null)
  [[ "$kind" == "git" && -n "$src" ]] || return 1
  case "$src" in
    *://*|*@*:*) printf '%s\n' "$src" ;;
    */*)         printf 'https://github.com/%s.git\n' "${src%@*}" ;;
    *)           return 1 ;;
  esac
}

# The box's own copy of a `local` marketplace, for a seat to read in place: the
# plugin store is 0755, so a folder source needs no URL (DIVE-11242). Only one
# with an index: Claude Code refuses a marketplace folder without it.
_plugin_seat_mkt_local() {
  local mkt="${1:-}" d; d="$(_plugin_mkt_dir)/${1:-}"
  [[ "$(jq -r --arg n "$mkt" '.[$n].kind // ""' "$(_plugin_mkt_json)" 2>/dev/null)" == local ]] || return 1
  [[ -f "$d/.claude-plugin/marketplace.json" ]] || return 1
  printf '%s\n' "$d"
}

# The one place that drops privilege to a seat. A function rather than an inline
# `sudo` so the unit suite can replace it: everything above it is then graded for
# real, and only the privilege drop is stubbed.
plugin_seat_run_as() { # plugin_seat_run_as <user> [VAR=VAL ...]  (script on stdin)
  local user="$1"; shift
  # DIVE-7573 (D2): every Claude Code run on a local-only box gets the quiet env.
  local -a quiet_env=()
  declare -F local_only_claude_env >/dev/null && mapfile -t quiet_env < <(local_only_claude_env)
  # The limit is per seat, so one stuck seat reads "failed" instead of holding
  # up every seat behind it (DIVE-11761).
  sudo -u "$user" -H env "${quiet_env[@]}" "$@" timeout -k 10 "$PLUGIN_SEAT_TIMEOUT" bash -s
}
PLUGIN_SEAT_TIMEOUT="${FIVEDIVE_PLUGIN_SEAT_TIMEOUT:-300}"

# Register one plugin with one CLAUDE seat, AT the box's version. Idempotent.
#   0 = registered, pinned at >= <want> (or no <want> given)
#   3 = registered, but still pinned BELOW <want> — the seat did not move
#   1 = not registered;  2 = no marketplace URL a seat can clone, nor a folder it can read
# PLUGIN_SEAT_FROM / PLUGIN_SEAT_AT carry the pin before and after, read back
# from the seat's own installed_plugins.json, so the caller reports what the
# seat ACTUALLY has rather than what it asked for.
#
# DIVE-6304: `claude plugin install` is a NO-OP when any version is already
# installed. This function used to run only that, so on `plugin upgrade` every
# seat that had the plugin kept its old pin and the walk still printed
# "registered" (cic-arm-a, 2026-10-15: box 1.41.0, agent-clicker pinned 1.39.0,
# running the old SKILL.md). A seat that is behind gets `claude plugin update`.
PLUGIN_SEAT_FROM=""; PLUGIN_SEAT_AT=""
plugin_seat_register_claude() { # <name> <plugin> <marketplace> [want-version]
  local name="${1:-}" plugin="${2:-}" mkt="${3:-}" want="${4:-}" user="agent-${1:-}" repo="" from_dir=""
  local update=0
  PLUGIN_SEAT_FROM=$(plugin_seat_version "$name" "$plugin" "$mkt"); PLUGIN_SEAT_AT=""
  if ! repo=$(_plugin_seat_mkt_repo "$mkt") && ! from_dir=$(_plugin_seat_mkt_local "$mkt"); then
    warn "[$name] marketplace '$mkt' has no URL a seat can clone, and no local folder with a .claude-plugin/marketplace.json — $plugin NOT registered for this seat"
    return 2
  fi
  if [[ -n "$PLUGIN_SEAT_FROM" && -n "$want" ]] && ! _plugin_seat_version_ge "$PLUGIN_SEAT_FROM" "$want"; then
    update=1
  fi
  plugin_seat_run_as "$user" PLUGIN="$plugin" MARKETPLACE="$mkt" MKT_REPO="$repo" MKT_LOCAL="$from_dir" UPDATE="$update" \
    >&2 <<'SEAT_PLUGIN_REGISTER' || true
set -uo pipefail
# DIVE-12024: `plugin install` runs `bun install`, which writes packages at mode 666
# whatever the umask, and this seat may not restart (where the launcher closes them)
# for hours. On EXIT, so a failed or cut-off install is closed too. From /: find
# runs no -exec when the seat cannot enter the caller's folder (DIVE-12069).
trap 'cd /; find "$HOME/.claude/plugins" -xdev -uid "$EUID" ! -type l -perm /022 -exec chmod go-w {} + 2>/dev/null || true' EXIT
# NOT a login shell, and this unset is the whole reason (see the header).
unset CLAUDE_CONFIG_DIR
export NVM_DIR="/home/claude/.nvm"
# shellcheck disable=SC1091
[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"
export PATH="/home/claude/.local/bin:$PATH"
CLAUDE="${CLAUDE_BIN:-/home/claude/.local/bin/claude}"
[ -x "$CLAUDE" ] || CLAUDE="$(command -v claude 2>/dev/null || echo "$CLAUDE")"

if [ -n "${MKT_LOCAL:-}" ]; then
  # A folder source: nothing to clone, and `marketplace add` reads it in place.
  [ -r "$MKT_LOCAL/.claude-plugin/marketplace.json" ] || echo "  $(id -un) cannot read $MKT_LOCAL: open it to agents (chmod -R a+rX), then add the plugin again" >&2
  "$CLAUDE" plugin marketplace update "$MARKETPLACE" >/dev/null 2>&1 \
    || "$CLAUDE" plugin marketplace add "$MKT_LOCAL" >/dev/null 2>&1 || true
else
# Same pre-registration as install_channel_plugin_for_agent, same cause:
# `claude plugin marketplace add` crashes headless for a user that has never run
# a session (DIVE-248), while `marketplace update` works headless once the
# marketplace is on disk. So clone + record, then let `update` take it.
MKT_DIR="$HOME/.claude/plugins/marketplaces/$MARKETPLACE"
if [ ! -d "$MKT_DIR/.git" ]; then
  mkdir -p "$HOME/.claude/plugins/marketplaces"
  # Cloned beside it and moved in whole: a clone cut off half-way (a restart)
  # leaves a .git the check above would take for a finished one (DIVE-11761).
  rm -rf "$MKT_DIR" "$MKT_DIR".5dive-new
  git clone -q --depth 1 "$MKT_REPO" "$MKT_DIR".5dive-new && mv -T "$MKT_DIR".5dive-new "$MKT_DIR" || true
fi
MKT_SLUG=$(printf '%s' "$MKT_REPO" | sed -e 's#^https://github.com/##' -e 's#\.git$##')
KM_FILE="$HOME/.claude/plugins/known_marketplaces.json" \
  MKT_NAME="$MARKETPLACE" MKT_SLUG="$MKT_SLUG" MKT_DIR="$MKT_DIR" python3 -I <<'PREREG' || true
import json, os, datetime
km = os.environ["KM_FILE"]
d = {}
if os.path.exists(km):
    try:
        d = json.load(open(km))
    except Exception:
        d = {}
d.setdefault(os.environ["MKT_NAME"], {
    "source": {"source": "github", "repo": os.environ["MKT_SLUG"]},
    "installLocation": os.environ["MKT_DIR"],
    "lastUpdated": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z"),
})
with open(km + ".5dive-new", "w") as f:
    json.dump(d, f, indent=2)
os.replace(km + ".5dive-new", km)
PREREG

"$CLAUDE" plugin marketplace update "$MARKETPLACE" >/dev/null 2>&1 \
  || "$CLAUDE" plugin marketplace add "$MKT_REPO" >/dev/null 2>&1 || true
fi
# DIVE-6304: install is a no-op over ANY installed version, so a seat that is
# behind the box is moved with `update` (after the marketplace refresh above,
# which is what gives update a newer version to find).
if [ "${UPDATE:-0}" = 1 ]; then
  yes | "$CLAUDE" plugin update "${PLUGIN}@${MARKETPLACE}" >/dev/null 2>&1 || true
else
  yes | "$CLAUDE" plugin install "${PLUGIN}@${MARKETPLACE}" >/dev/null 2>&1 || true
fi
# DIVE-4852: `plugin install` STARTS the plugin's MCP server, and this shell has no
# channel secret (the unit launcher injects it; `sudo -u` does not). Claude Code
# caches that failure in mcp-needs-auth-cache.json and SKIPS the server for 15
# minutes on every session the seat starts — so a seat restarted behind this call
# comes up deaf on its channel. Same one-line drop the nightly refresh takes; see
# 5dive-refresh-plugins.sh's DIVE-4852 fence for the measurement and why removal,
# not an edit, is the safe verb here.
rm -f "$HOME/.claude/mcp-needs-auth-cache.json" 2>/dev/null || true
SEAT_PLUGIN_REGISTER
  plugin_seat_registered "$name" "$plugin" "$mkt" || return 1
  PLUGIN_SEAT_AT=$(plugin_seat_version "$name" "$plugin" "$mkt")
  if [[ -n "$want" && -n "$PLUGIN_SEAT_AT" ]] && ! _plugin_seat_version_ge "$PLUGIN_SEAT_AT" "$want"; then
    return 3
  fi
  return 0
}

# _plugin_seat_box_version <key> -> the version the BOX has recorded for key.
_plugin_seat_box_version() {
  jq -r --arg k "${1:-}" '.[$k].version // empty' "$(_plugin_installed_json)" 2>/dev/null || true
}

# One claude seat's register, and its one report line. The line names the
# version the seat is PINNED at after the call, read back — never the version it
# was asked for. A seat whose pin moved while its session runs is still on the
# old code until it restarts (Claude Code loads plugins once, at launch); it is
# appended to PLUGIN_SEAT_RESTART so the walk can say so in one line.
# Returns 0 ok, 1 failed.
PLUGIN_SEAT_RESTART=""
_plugin_seat_register_claude_report() { # <name> <plugin> <marketplace> <want> <label>
  local name="${1:-}" plugin="${2:-}" mkt="${3:-}" want="${4:-}" label="${5:-}" key="${2:-}@${3:-}" rc=0
  plugin_seat_register_claude "$name" "$plugin" "$mkt" "$want" || rc=$?
  local from="$PLUGIN_SEAT_FROM" at="$PLUGIN_SEAT_AT"
  case "$rc" in
    0)
      if [[ -n "$from" && -n "$at" && "$from" != "$at" ]]; then
        if [[ -n "$(plugin_seat_session_pid "$name")" ]]; then
          echo "  $label: $key re-pinned $from -> $at — its running session still has $from loaded until it restarts" >&2
          PLUGIN_SEAT_RESTART="${PLUGIN_SEAT_RESTART:+$PLUGIN_SEAT_RESTART }$name"
        else
          echo "  $label: $key re-pinned $from -> $at (loads at its next start)" >&2
        fi
      else
        echo "  $label: $key registered${at:+ at $at}" >&2
      fi
      return 0 ;;
    3)
      echo "  $label: $key is still pinned at $at — the box has $want; the seat did NOT move. Fix: sudo -u agent-$name claude plugin update $key" >&2
      return 1 ;;
    *)
      echo "  $label: $key NOT registered — run 'sudo 5dive doctor' " >&2
      return 1 ;;
  esac
}

# Reverse. `claude plugin uninstall` is the verb; the seat's own cache dir goes
# with it, which is the point — `plugin remove` promises the code is gone.
plugin_seat_unregister_claude() { # <name> <plugin> <marketplace>
  local name="${1:-}" plugin="${2:-}" mkt="${3:-}" user="agent-${1:-}"
  plugin_seat_registered "$name" "$plugin" "$mkt" || return 0
  plugin_seat_run_as "$user" PLUGIN="$plugin" MARKETPLACE="$mkt" \
    >&2 <<'SEAT_PLUGIN_UNREGISTER' || true
set -uo pipefail
unset CLAUDE_CONFIG_DIR
export NVM_DIR="/home/claude/.nvm"
# shellcheck disable=SC1091
[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"
export PATH="/home/claude/.local/bin:$PATH"
CLAUDE="${CLAUDE_BIN:-/home/claude/.local/bin/claude}"
[ -x "$CLAUDE" ] || CLAUDE="$(command -v claude 2>/dev/null || echo "$CLAUDE")"
yes | "$CLAUDE" plugin uninstall "${PLUGIN}@${MARKETPLACE}" >/dev/null 2>&1 || true
SEAT_PLUGIN_UNREGISTER
  ! plugin_seat_registered "$name" "$plugin" "$mkt"
}

# ---------------------------------------------------------------------------
# Non-claude harnesses
# ---------------------------------------------------------------------------
# A codex/pi/opencode/grok seat has no plugin system to register with, and that
# is not the same as having nothing to give it. A plugin that ships an AGENTS.md
# section is shipping the SAME workflow its Claude skill carries, written for any
# harness (browser's own file says so in its first paragraph). So the section is
# installed into the seat's instructions file.
#
# THROUGH persona_target(), never a hardcoded `.claude/…`: TYPE_PERSONA_FILE is
# the map that knows a codex seat reads ~/.codex/AGENTS.md and a pi seat reads
# ~/.pi/agent/AGENTS.md, and cmd_selfupdate.sh's header records what happens when
# a payload path is re-literaled instead of derived — five of thirteen seats,
# 27 skill dirs, invisible and silently skipped every night.
plugin_seat_doc_begin() { printf '<!-- 5dive:%s:begin -->' "${1:-}"; }
plugin_seat_doc_end()   { printf '<!-- 5dive:%s:end -->' "${1:-}"; }

# The section to install, read from the plugin's own directory. A plugin that
# already delimits its AGENTS.md (browser does) has the DELIMITED REGION taken
# verbatim, so what lands on the seat is byte-identical to what the publisher
# wrote between its own markers; one that does not is wrapped, because the
# markers are what makes removal exact.
#
# ONLY the region, never the whole file, and the reason is plugin_seat_doc_install
# below: it replaces the begin..end region of the seat's file with whatever this
# returns. Return the whole file and every byte OUTSIDE the markers — a heading, a
# licence footer, a maintainer note — is re-inserted INSIDE them on every run, so
# `plugin add`, `plugin upgrade` and the agent-create backfill each append another
# copy to the file the agent reads every turn. Measured 1/2/3 copies over three
# installs before this returned the region. browser's AGENTS.md puts its markers
# on the first and last line, which is exactly why the whole-file form looked
# correct: for that one file the two are the same string.
#
# The extraction is the same first-match, non-greedy span doc_install's regex
# takes: shortest prefix up to the first begin marker, shortest suffix from the
# first end marker after it.
_plugin_seat_doc_region() { # <body> <begin-marker> <end-marker>
  local body="${1:-}" b="${2:-}" e="${3:-}" rest
  rest="${body#*"$b"}"
  printf '%s%s%s\n' "$b" "${rest%%"$e"*}" "$e"
}

plugin_seat_doc_block() { # <plugin> <plugin-dir>
  local plugin="${1:-}" dir="${2:-}" f="${2:-}/AGENTS.md" body b e
  [[ -f "$f" ]] || return 1
  body=$(cat "$f") || return 1
  [[ -n "$body" ]] || return 1
  b=$(plugin_seat_doc_begin "$plugin"); e=$(plugin_seat_doc_end "$plugin")
  if [[ "$body" == *"$b"*"$e"* ]]; then
    _plugin_seat_doc_region "$body" "$b" "$e"
  else
    printf '%s\n%s\n%s\n' "$b" "$body" "$e"
  fi
}

# Install (or refresh) the marker-delimited section in one seat's instructions
# file. Replaces an existing block rather than appending a second copy, so the
# nightly and a re-run of `plugin add` converge instead of accreting.
plugin_seat_doc_install() { # <name> <type> <plugin> <plugin-dir>
  local name="${1:-}" type="${2:-}" plugin="${3:-}" dir="${4:-}" md block user="agent-${1:-}"
  block=$(plugin_seat_doc_block "$plugin" "$dir") || return 1
  md=$(persona_target "$name" "$type") || return 1
  _persona_ensure_dir "$user" "$md"
  MD="$md" BLOCK="$block" BEGIN="$(plugin_seat_doc_begin "$plugin")" \
    END="$(plugin_seat_doc_end "$plugin")" python3 -I <<'DOCPY' || return 1
import os, re
md, block = os.environ["MD"], os.environ["BLOCK"].rstrip("\n")
b, e = os.environ["BEGIN"], os.environ["END"]
cur = ""
if os.path.exists(md):
    with open(md) as f:
        cur = f.read()
pat = re.compile(re.escape(b) + r".*?" + re.escape(e), re.S)
if pat.search(cur):
    new = pat.sub(lambda _m: block, cur, count=1)
else:
    new = (cur.rstrip("\n") + "\n\n" if cur.strip() else "") + block + "\n"
if new != cur:
    os.makedirs(os.path.dirname(md), exist_ok=True)
    with open(md, "w") as f:
        f.write(new)
DOCPY
  chown "$user":"$user" "$md" 2>/dev/null || true
  grep -qF "$(plugin_seat_doc_begin "$plugin")" "$md" 2>/dev/null
}

plugin_seat_doc_remove() { # <name> <type> <plugin>
  local name="${1:-}" type="${2:-}" plugin="${3:-}" md
  md=$(persona_target "$name" "$type") || return 1
  [[ -f "$md" ]] || return 0
  MD="$md" BEGIN="$(plugin_seat_doc_begin "$plugin")" END="$(plugin_seat_doc_end "$plugin")" \
    python3 -I <<'DOCPY' || return 1
import os, re
md = os.environ["MD"]
b, e = os.environ["BEGIN"], os.environ["END"]
with open(md) as f:
    cur = f.read()
new = re.sub(re.escape(b) + r".*?" + re.escape(e) + r"\n?", "", cur, count=1, flags=re.S)
if new != cur:
    with open(md, "w") as f:
        f.write(new.rstrip("\n") + ("\n" if new.strip() else ""))
DOCPY
  ! grep -qF "$(plugin_seat_doc_begin "$plugin")" "$md" 2>/dev/null
}

# plugin_seat_doc_installed <name> <type> <plugin> -> 0 when that seat's
# instructions file already carries the plugin's section. The non-claude
# counterpart of plugin_seat_registered, and what lets the report grade a codex
# seat at all instead of counting it and looking away.
plugin_seat_doc_installed() { # <name> <type> <plugin>
  local md; md=$(persona_target "${1:-}" "${2:-}") || return 1
  [[ -f "$md" ]] || return 1
  grep -qF "$(plugin_seat_doc_begin "${3:-}")" "$md" 2>/dev/null
}

# ---------------------------------------------------------------------------
# DIVE-9631 — a non-claude seat gets the plugin's SKILLS too, not only its prose
# ---------------------------------------------------------------------------
# Codex, opencode, pi and antigravity all load skills from ~/.agents/skills/<n>/
# SKILL.md (SKILLS_INSTALL_DIR, measured per harness in header.sh). Until this
# row the walker handed those seats the AGENTS.md section and nothing else, so a
# plugin that ships a skill and no AGENTS.md section — phone's use-phone — gave a
# Codex seat NOTHING, and browser's connect-site/use-browser reached it only as
# prose that is always in context instead of skills it can pick up by name.
#
# The skill dir is copied whole (scripts and references ride with SKILL.md) and
# carries a one-line marker naming the plugin that put it there. The marker is
# what makes removal exact and what keeps an owner's own skill of the same name
# untouched: a dir without OUR marker is never overwritten and never deleted.
PLUGIN_SEAT_SKILL_MARK=".5dive-plugin"

# _plugin_seat_skills_root <name> <type> -> the seat's skills dir; non-zero for a
# claude seat (the plugin system owns its skills) or a type the map does not name.
# The path comes from skills_install_dir (DIVE-2609: the one reader of the map's
# values). Only membership is tested here, because the resolver is total: an
# unmapped type would get its .claude/skills fallback, and copying a plugin's
# skills into a dir no harness of that type reads would be a write for nothing.
_plugin_seat_skills_root() {
  local type="${2:-}" rel
  [[ -n "$type" && "$type" != claude ]] || return 1
  declare -p SKILLS_INSTALL_DIR >/dev/null 2>&1 || return 1
  [[ -v "SKILLS_INSTALL_DIR[$type]" ]] || return 1
  rel=$(skills_install_dir "$type")
  [[ -n "$rel" ]] || return 1
  printf '%s/%s\n' "$(_plugin_seat_home "${1:-}")" "$rel"
}

# plugin_seat_skill_names <plugin-dir> -> one skill name per line: every
# skills/<n>/ that holds a SKILL.md, the same rule the Claude plugin loader uses.
plugin_seat_skill_names() {
  local d
  for d in "${1:-}"/skills/*/; do
    [[ -f "${d}SKILL.md" ]] || continue
    d="${d%/}"; printf '%s\n' "${d##*/}"
  done
}

# _plugin_seat_skills_prune <root> <plugin> <names> — an upgrade that drops or
# renames a skill must not leave the old copy loadable on the seat. Removes only
# dirs whose marker names THIS plugin and whose name the new version no longer
# ships; an owner's unmarked skill is never touched.
_plugin_seat_skills_prune() {
  local m n
  for m in "${1:-}"/*/"$PLUGIN_SEAT_SKILL_MARK"; do
    [[ -f "$m" && "$(cat "$m" 2>/dev/null)" == "${2:-}" ]] || continue
    n="${m%/*}"; n="${n##*/}"
    grep -qxF -- "$n" <<<"${3:-}" && continue
    rm -rf "${m%/*}"
  done
}

# plugin_seat_skills_install <name> <type> <plugin> <plugin-dir>
#   0 = every skill the plugin ships is on the seat
#   1 = nothing to give (no skills shipped, or the harness has no skills dir)
#   2 = at least one skill could not be written
# An owner's own skill of the same name is kept and reported, never replaced.
plugin_seat_skills_install() {
  local name="${1:-}" type="${2:-}" plugin="${3:-}" dir="${4:-}" root s dst tmp
  local user="agent-${1:-}" home rel p bad=0
  root=$(_plugin_seat_skills_root "$name" "$type") || return 1
  local names
  names=$(plugin_seat_skill_names "$dir")
  _plugin_seat_skills_prune "$root" "$plugin" "$names"
  [[ -n "$names" ]] || return 1
  local -a skills=()
  mapfile -t skills <<<"$names"
  # Each missing component is created owned by the seat: a root-owned
  # ~/.agents would lock the agent out of installing its own skills later.
  home=$(_plugin_seat_home "$name"); rel="${root#"$home"/}"; p="$home"
  local -a parts=()
  IFS=/ read -r -a parts <<<"$rel"
  for s in "${parts[@]}"; do
    p="$p/$s"
    [[ -d "$p" ]] && continue
    mkdir -p "$p" || return 2
    chown "$user":"$user" "$p" 2>/dev/null || true
  done
  for s in "${skills[@]}"; do
    dst="$root/$s"
    if [[ -e "$dst" && "$(cat "$dst/$PLUGIN_SEAT_SKILL_MARK" 2>/dev/null)" != "$plugin" ]]; then
      echo "  $name ($type): kept the seat's own '$s' skill ($plugin ships one by that name)" >&2
      continue
    fi
    tmp="$root/.$s.5dive-new"; rm -rf "$tmp"
    if cp -RL "$dir/skills/$s" "$tmp" 2>/dev/null \
       && printf '%s\n' "$plugin" > "$tmp/$PLUGIN_SEAT_SKILL_MARK" \
       && rm -rf "$dst" && mv "$tmp" "$dst"; then
      chown -R "$user":"$user" "$dst" 2>/dev/null || true
    else
      rm -rf "$tmp"; bad=1
    fi
  done
  (( bad == 0 )) || return 2
}

# plugin_seat_skills_remove <name> <type> <plugin> — removes exactly the skill
# dirs whose marker names this plugin. Walks the SEAT, not the plugin dir: at
# `plugin remove` the plugin's own files may already be gone. 0 when it removed
# at least one, 1 when there was nothing of this plugin's to remove.
plugin_seat_skills_remove() {
  local root m n=0
  root=$(_plugin_seat_skills_root "${1:-}" "${2:-}") || return 1
  for m in "$root"/*/"$PLUGIN_SEAT_SKILL_MARK"; do
    [[ -f "$m" && "$(cat "$m" 2>/dev/null)" == "${3:-}" ]] || continue
    rm -rf "${m%/*}" && n=$((n+1))
  done
  (( n > 0 ))
}

# plugin_seat_skills_installed <name> <type> <plugin> <plugin-dir> -> 0 when every
# skill the plugin ships is present on the seat (ours, or the owner's own of the
# same name — either way the harness has a skill by that name to load).
plugin_seat_skills_installed() {
  local root s names
  root=$(_plugin_seat_skills_root "${1:-}" "${2:-}") || return 1
  names=$(plugin_seat_skill_names "${4:-}")
  while IFS= read -r s; do
    [[ -n "$s" ]] || continue
    [[ -f "$root/$s/SKILL.md" ]] || return 1
  done <<<"$names"
}

# _plugin_seat_has_skills <type> <plugin-dir> -> 0 when this harness can be given
# skills and the plugin ships at least one.
_plugin_seat_has_skills() {
  _plugin_seat_skills_root x "${1:-}" >/dev/null || return 1
  [[ -n "$(plugin_seat_skill_names "${2:-}")" ]]
}

# _plugin_seat_give_other <name> <type> <plugin> <plugin-dir>
# Everything a non-claude seat can be given, with one report line per part.
#   0 = given;  1 = the plugin has nothing for this harness;  2 = a part failed
_plugin_seat_give_other() {
  local name="${1:-}" type="${2:-}" plugin="${3:-}" dir="${4:-}" gave=0 bad=0 rc
  if plugin_seat_doc_block "$plugin" "$dir" >/dev/null 2>&1; then
    if plugin_seat_doc_install "$name" "$type" "$plugin" "$dir"; then
      echo "  $name ($type): $plugin instructions installed" >&2; gave=1
    else
      echo "  $name ($type): $plugin instructions NOT installed" >&2; bad=1
    fi
  fi
  plugin_seat_skills_install "$name" "$type" "$plugin" "$dir"; rc=$?
  case "$rc" in
    0) echo "  $name ($type): $plugin skills installed: $(plugin_seat_skill_names "$dir" | paste -sd' ')" >&2; gave=1 ;;
    2) echo "  $name ($type): $plugin skills NOT all installed" >&2; bad=1 ;;
  esac
  (( bad )) && return 2
  (( gave )) && return 0
  return 1
}

# _plugin_seat_take_other <name> <type> <plugin> -> 0 when something was removed.
_plugin_seat_take_other() {
  local took=1
  plugin_seat_doc_remove "$@" >/dev/null 2>&1 \
    && { echo "  ${1:-} (${2:-}): ${3:-} instructions removed" >&2; took=0; }
  plugin_seat_skills_remove "$@" \
    && { echo "  ${1:-} (${2:-}): ${3:-} skills removed" >&2; took=0; }
  return "$took"
}

# ---------------------------------------------------------------------------
# The walkers
# ---------------------------------------------------------------------------
# plugin_seat_apply <plugin> <marketplace> <caps> <register|unregister> [dir]
#
# One line of report per seat, on stderr, because a silent walk is the state this
# row was filed to remove: `plugin add` used to print "registers: skill" and the
# operator had no way to learn that it registered with nobody.
plugin_seat_apply() {
  local plugin="${1:-}" mkt="${2:-}" caps="${3:-}" action="${4:-register}" dir="${5:-}"
  plugin_seat_is_seat_facing "$caps" || return 0
  local key="${plugin}@${mkt}" name type want out busy=0
  [[ -n "$dir" ]] || dir="$(_plugin_enabled_dir)/$key"
  want=$(_plugin_seat_box_version "$key")
  out=$(mktemp -d) || return 1

  while IFS=$'\t' read -r name type; do
    [[ -n "$name" ]] || continue
    plugin_seat_home_exists "$name" || { echo skip > "$out/$name.rc"; continue; }
    # A resumed walk (DIVE-11761) does not redo a seat it already finished.
    [[ -n "${PLUGIN_SEAT_STATUS_DIR:-}" ]] \
      && [[ "$(cut -f1 "$PLUGIN_SEAT_STATUS_DIR/$name" 2>/dev/null)" == ok ]] && { echo ok > "$out/$name.rc"; continue; }
    while (( busy > 0 )) && { (( busy >= PLUGIN_SEAT_JOBS )) || ! _plugin_seat_mem_ok; }; do
      wait -n 2>/dev/null || true; busy=$((busy-1))
    done
    _plugin_seat_apply_one "$name" "$type" </dev/null &
    busy=$((busy+1))
  done < <(plugin_seat_rows)
  while (( busy > 0 )); do wait -n 2>/dev/null || true; busy=$((busy-1)); done

  local n_ok n_skip n_fail
  n_ok=$(cat "$out"/*.rc 2>/dev/null | grep -c '^ok$') || true
  n_skip=$(cat "$out"/*.rc 2>/dev/null | grep -c '^skip$') || true
  n_fail=$(cat "$out"/*.rc 2>/dev/null | grep -c '^fail$') || true
  if (( n_ok || n_fail )); then
    echo "  seats: $n_ok ok, $n_fail failed, $n_skip skipped" >&2
  fi
  # Not restarted from here: a restart drops the seat's in-flight turn
  # (DIVE-3172). Named instead, with the one command that loads the new pin.
  local r
  for r in "$out"/*.restart; do
    [[ -e "$r" ]] || continue
    r="${r##*/}"; r="${r%.restart}"
    echo "  $r still runs the old $key until it restarts: sudo 5dive agent restart $r" >&2
  done
  rm -rf "$out"
  (( n_fail == 0 ))
}

# DIVE-11761: how many seats are set up at once. Each one is a `claude plugin`
# process; the figures behind the 3 are in docs/plugin-seats.md. It drops to one
# at a time while the box has under PLUGIN_SEAT_MIN_FREE_MB available.
PLUGIN_SEAT_JOBS="${FIVEDIVE_PLUGIN_SEAT_JOBS:-3}"
[[ "$PLUGIN_SEAT_JOBS" =~ ^[1-9][0-9]?$ ]] || PLUGIN_SEAT_JOBS=3
PLUGIN_SEAT_MIN_FREE_MB=1024
_plugin_seat_mem_ok() {
  local kb; kb=$(awk '/^MemAvailable:/{print $2; exit}' "${PLUGIN_SEAT_MEMINFO:-/proc/meminfo}" 2>/dev/null) || kb=""
  [[ -z "$kb" ]] || (( kb >= PLUGIN_SEAT_MIN_FREE_MB * 1024 ))
}

# One seat of the walk, run as a background job of plugin_seat_apply and reading
# its locals. Its lines are held and printed together, so two seats finishing at
# once do not mix. Result: $out/<name>.rc, plus <name>.restart when its running
# session still has the old version.
_plugin_seat_apply_one() { # <name> <type>
  local name="$1" type="$2" rc=0 log="$out/$1.log"
  set +e
  trap - EXIT
  _plugin_seat_status "$name" running
  _plugin_seat_locked "$name" _plugin_seat_do_one "$name" "$type" 2>"$log"; rc=$?
  case "$rc" in
    0) echo ok > "$out/$name.rc" ;;
    1) echo skip > "$out/$name.rc" ;;
    *) echo fail > "$out/$name.rc"; rc=2 ;;
  esac
  local -a word=(ok skipped failed)
  _plugin_seat_status "$name" "${word[$rc]}" "$(sed 's/^ *//' "$log" | tr '\n\t' '  ' | tail -c 400)"
  [[ ! -s "$log" ]] || printf '%s\n' "$(cat "$log")" >&2
}

# 0 = done;  1 = nothing to do for this seat;  2 = failed
_plugin_seat_do_one() { # <name> <type>
  local name="$1" type="$2"
  # Asked again under the seat's lock: a `remove` or `disable` may have landed
  # while this seat was waiting its turn, and it must not be put back.
  if [[ -n "${PLUGIN_SEAT_STATUS_DIR:-}" ]] && ! _plugin_seat_key_enabled "$key"; then return 1; fi
  if [[ "$type" == claude ]]; then
    if [[ "$action" == register ]]; then
      PLUGIN_SEAT_RESTART=""
      _plugin_seat_register_claude_report "$name" "$plugin" "$mkt" "$want" "$name (claude)" || return 2
      [[ -z "$PLUGIN_SEAT_RESTART" ]] || : > "$out/$name.restart"
      return 0
    fi
    if plugin_seat_unregister_claude "$name" "$plugin" "$mkt"; then
      echo "  $name (claude): $key unregistered" >&2; return 0
    fi
    echo "  $name (claude): $key could NOT be unregistered" >&2; return 2
  fi
  # No Claude plugin system on this harness: it gets the AGENTS.md section and
  # the plugin's skills (DIVE-9631), and a plugin that ships neither gets
  # skipped rather than warned about.
  if [[ "$action" == register ]]; then
    _plugin_seat_give_other "$name" "$type" "$plugin" "$dir"
  else
    _plugin_seat_take_other "$name" "$type" "$plugin"
  fi
}

# ---------------------------------------------------------------------------
# DIVE-11761 — the seats are set up BEHIND the answer
# ---------------------------------------------------------------------------
# `add`, `upgrade` and `enable` finish the box half, leave a request here and
# answer. One worker at a time works the requests off:
#   seats/<key>/request   asked for, not started (a repeat ask just rewrites it)
#   seats/<key>/running   taken by the worker; holds how often it was started.
#                         With no live worker it is a walk a restart cut off,
#                         and the next worker finishes it.
#   seats/<key>/status/<seat>   "<running|ok|skipped|failed>\t<last words>"
# The heartbeat's tick starts a worker when work is owed and none is running, so
# a server restart costs about a minute, not the seats.
_plugin_seat_q_dir() { echo "$(_plugin_root)/seats"; }

_plugin_seat_key_enabled() {
  jq -e --arg k "${1:-}" '.[$k].enabled == true' "$(_plugin_installed_json)" >/dev/null 2>&1
}

_plugin_seat_status() { # <seat> <state> [last words]; a no-op outside a queued walk
  local d="${PLUGIN_SEAT_STATUS_DIR:-}"
  [[ -n "$d" && -d "$d" ]] || return 0
  { printf '%s\t%s\n' "$2" "${3:-}" > "$d/.$1.new" && mv -f "$d/.$1.new" "$d/$1"; } 2>/dev/null || true
}

# _plugin_seat_locked <seat> <cmd…> — one writer per seat. A seat's Claude files
# are read-changed-written whole, so a create's backfill, a remove and the worker
# on the same seat would each drop what the other wrote.
_plugin_seat_locked() {
  local seat="$1" fd rc=0 l; shift
  l="$(_plugin_seat_q_dir)/.locks"
  if ! command -v flock >/dev/null 2>&1 || ! mkdir -p "$l" 2>/dev/null \
     || ! { exec {fd}>"$l/$seat"; } 2>/dev/null; then "$@"; return; fi
  if ! flock -w $(( PLUGIN_SEAT_TIMEOUT + 60 )) "$fd"; then
    echo "  $seat: another plugin change on this agent did not finish in time" >&2
    exec {fd}>&-; return 2
  fi
  "$@" || rc=$?
  exec {fd}>&-
  return "$rc"
}

_plugin_seat_owed() { # 0 when a request is waiting or was cut off
  local f
  for f in "$(_plugin_seat_q_dir)"/*/request "$(_plugin_seat_q_dir)"/*/running; do
    [[ -e "$f" ]] && return 0
  done
  return 1
}

_plugin_seat_worker_live() { # 0 when a worker holds the queue
  local fd rc=0 l; l="$(_plugin_seat_q_dir)/.worker"
  [[ -e "$l" ]] && command -v flock >/dev/null 2>&1 || return 1
  { exec {fd}<"$l"; } 2>/dev/null || return 1
  flock -n "$fd" || rc=$?
  exec {fd}<&-
  (( rc != 0 ))
}

# plugin_seat_request <key> <caps> — ask for every existing seat to be given
# this plugin, and start it. It waits for the end when told to (--wait, or
# FIVEDIVE_PLUGIN_SEATS_WAIT=1 from the nightly) or when nothing can be started
# behind the answer.
plugin_seat_request() {
  local key="${1:-}" caps="${2:-}" d n
  plugin_seat_is_seat_facing "$caps" || return 0
  n=$(plugin_seat_graded_rows | grep -c .) || true
  (( n > 0 )) || return 0
  d="$(_plugin_seat_q_dir)/$key"
  mkdir -p "$d/status" && : > "$d/request" \
    || { warn "could not queue $key for the agents on this server — run 'sudo 5dive doctor'"; return 0; }
  chmod 755 "$(_plugin_seat_q_dir)" "$d" "$d/status" 2>/dev/null || true
  if [[ "${FIVEDIVE_PLUGIN_SEATS_WAIT:-0}" != 1 ]] && _plugin_seat_spawn; then
    echo "  Setting up $key for $n AI employee(s) in the background. Progress: sudo 5dive plugin seats $key" >&2
    return 0
  fi
  echo "  Registering $key with existing agents:" >&2
  plugin_seat_drain
}

# Start a worker outside this command's own process tree, so it outlives the
# call (and the app's request) that asked for it.
_plugin_seat_spawn() {
  local cli="${FIVEDIVE_PLUGIN_SEATS_CLI:-}" log
  # This file IS the CLI when it runs from the built bundle. Sourced on its own
  # there is no command to start, and the caller does the work itself.
  [[ -n "$cli" || "${BASH_SOURCE[0]}" != "$0" ]] || cli=$(realpath "$0" 2>/dev/null) || cli=""
  [[ -n "$cli" && -x "$cli" ]] || return 1
  if command -v systemd-run >/dev/null 2>&1 && [[ -d /run/systemd/system ]] \
     && systemd-run --quiet --collect --unit="5dive-plugin-seats-$(date +%s)-$$" \
          --setenv=HOME=/root --setenv=STATE_DIR="$STATE_DIR" \
          -p RuntimeMaxSec=7200 -p OOMScoreAdjust=500 \
          "$cli" plugin seats --run >/dev/null 2>&1; then
    return 0
  fi
  command -v setsid >/dev/null 2>&1 || return 1
  log="$(_plugin_seat_q_dir)/worker.log"
  setsid nohup "$cli" plugin seats --run >"$log" 2>&1 </dev/null &
  return 0
}

# From the heartbeat's tick: a restart (or a killed worker) left work behind.
plugin_seat_resume() {
  _plugin_seat_owed || return 0
  _plugin_seat_worker_live && return 0
  _plugin_seat_spawn || true
}

# Work off every request, one plugin at a time, then return. A second caller
# waits here for the first and then finds its own request done or does it.
PLUGIN_SEAT_MAX_STARTS=3
plugin_seat_drain() {
  local q fd d key starts caps
  q="$(_plugin_seat_q_dir)"; mkdir -p "$q" || return 1
  exec {fd}>"$q/.worker" || return 1
  if command -v flock >/dev/null 2>&1; then flock "$fd" || { exec {fd}>&-; return 1; }; fi
  while d=$(_plugin_seat_next); [[ -n "$d" ]]; do
    key="${d##*/}"; starts=0
    if [[ -e "$d/request" ]]; then
      # A fresh ask: every seat is owed again.
      mv -f "$d/request" "$d/running" 2>/dev/null || continue
      rm -rf "$d/status"
    else
      starts=$(cat "$d/running" 2>/dev/null); [[ "$starts" =~ ^[0-9]+$ ]] || starts=0
    fi
    if ! _plugin_seat_key_enabled "$key"; then rm -rf "$d"; continue; fi
    if (( starts >= PLUGIN_SEAT_MAX_STARTS )); then
      _plugin_seat_give_up "$d"; rm -f "$d/running"; continue
    fi
    echo $((starts+1)) > "$d/running"; mkdir -p "$d/status"
    caps=$(jq -r --arg k "$key" '(.[$k].capabilities // []) | join(" ")' "$(_plugin_installed_json)" 2>/dev/null) || caps=""
    # The queue's lock stays with this shell: a seat's process must not hold it.
    ( exec {fd}>&-
      PLUGIN_SEAT_STATUS_DIR="$d/status" plugin_seat_apply "${key%@*}" "${key##*@}" "$caps" register ) || true
    if declare -F _plugin_prune_versions >/dev/null 2>&1; then
      _plugin_prune_versions "$key" "${key%@*}" "${key##*@}" || true
    fi
    rm -f "$d/running"
  done
  exec {fd}>&-
  return 0
}
_plugin_seat_next() { # the oldest cut-off walk, then the oldest request
  local f
  # A repeat ask replaces a cut-off walk of the same plugin, so it goes first.
  f=$(ls -1tr "$(_plugin_seat_q_dir)"/*/request "$(_plugin_seat_q_dir)"/*/running 2>/dev/null | head -n1) || true
  [[ -z "$f" ]] || printf '%s\n' "${f%/*}"
}
_plugin_seat_give_up() { # <key dir> — stopped too often: say so, do not loop
  local name type PLUGIN_SEAT_STATUS_DIR="$1/status"
  mkdir -p "$PLUGIN_SEAT_STATUS_DIR"
  while IFS=$'\t' read -r name type; do
    case "$(cut -f1 "$PLUGIN_SEAT_STATUS_DIR/$name" 2>/dev/null)" in ok|skipped|failed) continue ;; esac
    _plugin_seat_status "$name" failed "the setup was stopped $PLUGIN_SEAT_MAX_STARTS times before it finished"
  done < <(plugin_seat_graded_rows)
}

# plugin_seat_progress <key> -> {state, total, ok, failed, pending, failures}.
#   state: none    = no walk recorded (nothing to give an agent, or set up before this existed)
#          working = being set up now, or waiting its turn
#          done    = every agent was tried; `failures` names the ones that did not take
# Only agents that still exist count, and a failed Claude seat that has caught
# up since (the nightly, a create) is no longer a failure.
plugin_seat_progress() {
  local key="${1:-}" d name type st msg state=done ok=0 pend=0 fails='[]' want
  d="$(_plugin_seat_q_dir)/$key"
  if [[ -z "$key" || ! -d "$d" ]] || ! _plugin_seat_key_enabled "$key"; then
    echo '{"state":"none","total":0,"ok":0,"failed":0,"pending":0,"failures":[]}'; return 0
  fi
  [[ -e "$d/request" || -e "$d/running" ]] && state=working
  want=$(_plugin_seat_box_version "$key")
  while IFS=$'\t' read -r name type; do
    st=""; msg=""
    [[ -e "$d/request" ]] || IFS=$'\t' read -r st msg < <(cat "$d/status/$name" 2>/dev/null) || true
    case "$st" in
      ok) ok=$((ok+1)) ;;
      failed)
        if [[ "$type" == claude ]] && plugin_seat_registered "$name" "${key%@*}" "${key##*@}" \
           && _plugin_seat_version_ge "$(plugin_seat_version "$name" "${key%@*}" "${key##*@}")" "$want"; then
          ok=$((ok+1))
        else
          fails=$(jq -c --arg n "$name" --arg m "$msg" '. + [{agent:$n, reason:$m}]' <<<"$fails")
        fi ;;
      skipped) ;;
      *) if [[ "$state" == working ]]; then pend=$((pend+1)); fi ;;
    esac
  done < <(plugin_seat_graded_rows)
  jq -cn --arg s "$state" --argjson o "$ok" --argjson p "$pend" --argjson f "$fails" \
    '{state:$s, total:($o + $p + ($f|length)), ok:$o, failed:($f|length), pending:$p, failures:$f}'
}

# One progress object as the words `add`, `list` and `seats` all print.
plugin_seat_progress_words() { # <progress json>
  jq -r 'if .state == "none" then "-"
         else "\(.ok)/\(.total)"
           + (if .state != "working" then "" elif .pending > 0 then ", \(.pending) being set up" else ", finishing" end)
           + (if .failed > 0 then ", \(.failed) failed" else "" end) end' <<<"$1"
}

# The other direction, for agent create: give a BRAND-NEW seat every seat-facing
# plugin the box already has enabled. Without this, a seat created after
# `plugin add` is as blind as the four on the canary were — the same defect from
# the other end, and the reason this is a separate verb rather than a flag.
plugin_seat_backfill() { # <name> <type>
  local name="${1:-}" type="${2:-}" key plugin mkt caps ij
  ij="$(_plugin_installed_json)"
  [[ -f "$ij" ]] || return 0
  while IFS=$'\t' read -r key plugin mkt caps; do
    [[ -n "$key" ]] || continue
    plugin_seat_is_seat_facing "$caps" || continue
    if [[ "$type" == claude ]]; then
      _plugin_seat_locked "$name" _plugin_seat_register_claude_report "$name" "$plugin" "$mkt" \
        "$(_plugin_seat_box_version "$key")" "$name" || true
    else
      _plugin_seat_locked "$name" _plugin_seat_give_other "$name" "$type" "$plugin" "$(_plugin_enabled_dir)/$key" || true
    fi
  done < <(jq -r 'to_entries[] | select(.value.enabled)
                  | [.key, .value.plugin, .value.marketplace,
                     ((.value.capabilities // []) | join(" "))] | @tsv' "$ij" 2>/dev/null || true)
}

# plugin_seat_graded_rows -> "<name>\t<type>" for the seats this report and the
# walker BOTH act on: every registry row whose home still exists. Exported as its
# own verb so `doctor` counts exactly the seats it graded — a green line reading
# "registered with all 3 seat(s)" while two were measured is this row's own defect
# one layer out, and this row exists because a surface said "registers: skill"
# about a box while it was false about every agent on it.
plugin_seat_graded_rows() {
  local name type
  while IFS=$'\t' read -r name type; do
    [[ -n "$name" ]] || continue
    plugin_seat_home_exists "$name" || continue
    printf '%s\t%s\n' "$name" "$type"
  done < <(plugin_seat_rows)
}

# plugin_seat_unregistered_rows -> "<seat>\t<type>\t<key>" for every ENABLED
# seat-facing plugin a seat does not carry. This is the report `doctor` prints,
# and it is the exact state that was invisible on 2026-09-14: four seats, one
# enabled skill plugin, nothing anywhere that would have said so.
#
# EVERY harness is graded, each by what "carried" means for it: a claude seat by
# its own installed_plugins.json, any other by the plugin's section in the file
# that harness reads. Grading claude only would have left the half of the fix that
# serves codex/pi/opencode seats with no surface at all — a section hand-deleted
# from a codex seat's AGENTS.md would have read green, by name-count, as covered.
plugin_seat_unregistered_rows() {
  local ij; ij="$(_plugin_installed_json)"
  [[ -f "$ij" ]] || return 0
  local -a keys=() plugins=() mkts=() dirs=()
  local key plugin mkt caps name type i owed
  while IFS=$'\t' read -r key plugin mkt caps; do
    [[ -n "$key" ]] || continue
    plugin_seat_is_seat_facing "$caps" || continue
    keys+=("$key"); plugins+=("$plugin"); mkts+=("$mkt")
    dirs+=("$(_plugin_enabled_dir)/$key")
  done < <(jq -r 'to_entries[] | select(.value.enabled)
                  | [.key, .value.plugin, .value.marketplace,
                     ((.value.capabilities // []) | join(" "))] | @tsv' "$ij" 2>/dev/null || true)
  (( ${#keys[@]} )) || return 0
  while IFS=$'\t' read -r name type; do
    [[ -n "$name" ]] || continue
    for i in "${!keys[@]}"; do
      if [[ "$type" == claude ]]; then
        plugin_seat_registered "$name" "${plugins[$i]}" "${mkts[$i]}" \
          || printf '%s\t%s\t%s\n' "$name" "$type" "${keys[$i]}"
      else
        # A plugin shipping no AGENTS.md has nothing to give this harness, and
        # the walker skips it rather than failing — so it is not a finding here
        # either. Same predicate, same seat set, in both directions.
        # DIVE-9631: the plugin's skills are owed too, graded the same way.
        owed=0
        if plugin_seat_doc_block "${plugins[$i]}" "${dirs[$i]}" >/dev/null 2>&1; then
          plugin_seat_doc_installed "$name" "$type" "${plugins[$i]}" || owed=1
        fi
        if _plugin_seat_has_skills "$type" "${dirs[$i]}"; then
          plugin_seat_skills_installed "$name" "$type" "${plugins[$i]}" "${dirs[$i]}" || owed=1
        fi
        if (( owed )); then printf '%s\t%s\t%s\n' "$name" "$type" "${keys[$i]}"; fi
      fi
    done
  done < <(plugin_seat_graded_rows)
}

# ---------------------------------------------------------------------------
# DIVE-4730 — traverse-only access to the box plugin record, for a seat that is
# outside the shared group ON PURPOSE.
#
# DIVE-4709 established that a seat which cannot READ $STATE_DIR/plugins/
# installed.json loses every enabled plugin verb, and prescribed
# `gpasswd -a agent-<seat> claude`. Reading two customer boxes (DIVE-4727)
# showed the prescription is wrong for the only population it ever fires on.
# On both boxes the record itself was already 0644 and every directory below
# $STATE_DIR was already 2755: the single refusing component was $STATE_DIR
# (2750 root:claude), and the single seat outside the group was the blind one.
# Box 11's was the box's ONLY `isolation: sandboxed` seat, and DIVE-1033 takes
# sandboxed seats out of that group deliberately — the group is what the box's
# shared credentials are scoped to. Adding the seat back does not repair the
# sandbox, it dissolves it.
#
# The create path already solved this exact shape one directory over: a
# traverse-only ACL on /home/claude. Its own comment carries the argument, and
# it applies unchanged here — `--x` on a NAMED principal is smaller in
# permission bits AND smaller in principals than `chmod o+x`, which would hand
# traversal to every uid on the box, and smaller than group membership, which
# hands over the credentials group itself.
#
# THE GRANT IS SIZED BY WHAT REFUSES, not by the whole path. Only a component
# with no o+x bit is touched: on both measured boxes that is exactly one
# directory. Opening a directory makes every mode inside it load-bearing, so
# the narrower the set, the smaller the residual (on box 11: the o+r files
# directly under $STATE_DIR become reachable BY KNOWN PATH — pace-usage.json,
# account-usage.json, cli-target.json, digest.json, usage-budgets.json,
# browser-stack.status, the stamps. No secret is among them; `voice/config`'s
# one credential-shaped line is a comment pointing at /etc. Re-run that read
# before widening this to a path it was not sized against).

# plugin_root_traverse_components <path> — the ancestors of <path>, INCLUSIVE,
# that a uid in none of their groups cannot traverse today, top-down.
#
# Top-down and `-e`-guarded for the same reason _plugin_record_blocker_path is:
# a stat below an untraversable parent fails for the parent's reason, so a
# bottom-up walk cannot tell "absent" from "hidden". Stops at the first absent
# component and emits nothing further — there is nothing to grant on a path
# that does not exist yet.
#
# The test is the o+x bit and only that bit. A 2755 directory is already
# traversable by every uid, so granting there would be a no-op ACL that makes
# the next reader think the mode matters. `stat -c %a` prints 4 digits on a
# setgid directory (2750), which is why this reads the LAST character rather
# than masking a whole number.
plugin_root_traverse_components() {
  local target="${1:-}" p="" rest comp mode
  [[ "$target" == /* ]] || return 0
  rest="${target#/}"
  while [[ -n "$rest" ]]; do
    comp="${rest%%/*}"
    if [[ "$rest" == */* ]]; then rest="${rest#*/}"; else rest=""; fi
    [[ -n "$comp" ]] || continue
    p="$p/$comp"
    [[ -e "$p" ]] || return 0
    mode=$(stat -c '%a' "$p" 2>/dev/null) || return 0
    (( ${mode: -1} & 1 )) || printf '%s\n' "$p"
  done
}

# plugin_root_traverse_grant <user> <path> — setfacl -m u:<user>:--x on each of
# those components. Prints every path it granted; returns 1 (and prints the
# failures to stderr) if any setfacl refused, so a caller can warn precisely
# instead of guessing which half landed.
#
# IDEMPOTENT by construction: `setfacl -m` on an entry that already exists is a
# no-op, which is what lets the same helper serve the create path and the retro
# pass for seats minted before it.
plugin_root_traverse_grant() {
  local user="${1:-}" target="${2:-}" p rc=0
  [[ -n "$user" && -n "$target" ]] || return 0
  command -v setfacl >/dev/null 2>&1 || { printf 'setfacl not installed\n' >&2; return 1; }
  while read -r p; do
    [[ -n "$p" ]] || continue
    if setfacl -m "u:${user}:--x" "$p" 2>/dev/null; then
      printf '%s\n' "$p"
    else
      printf '%s\n' "$p" >&2
      rc=1
    fi
  done < <(plugin_root_traverse_components "$target")
  return "$rc"
}
