# -------- plugins (DIVE-4020) — the lifecycle verb the contract needs --------
#
# Contract: community/wiki/the-5dive-plugin-contract-v1.md. This file is its
# ENFORCER. The contract was written first and graded on its own; quinn's
# iteration-1 reject was that a contract with nothing enforcing it is prose:
# "an undeclared surface is inert" (§2) is a rule, and a rule with no code is a
# wish. Everything below exists to make one of the contract's clauses true on a
# real box, and each function names the clause it serves.
#
# WHAT WAS MEASURED BEFORE WRITING THIS (DIVE-4020 body): there is no `5dive
# plugin` command. 47 top-level subcommands, none of them `plugin`. Plugins
# install today only as SIDE EFFECTS of other verbs — `agent create` calls
# install_channel_for_agent, `agent buzz enable` installs the buzz plugin — so a
# CLI-only self-hoster has no path to discovering or installing one at all.
# That gap is what `plugin` closes.
#
# SCOPE. DIVE-4020 shipped official-only (lodar, 2026-09-07: *"Ship voice only
# now, defer third-party."*). DIVE-4955 opened it from the command line (lodar,
# 2026-09-25: *"open for all via command line they can install from any repo
# that follows our plugin standard"*): a plugin that carries the `fivedive`
# block installs, and one not from 5dive installs as `community` after a
# consent screen that names its source and says there is no sandbox. The
# trust-root / CRL / launch-recheck machinery of contract §5.1 is still unbuilt,
# so nothing here can switch a bad community plugin off remotely — `plugin
# disable`/`remove` on the box is the off switch, and the consent screen says so.
# See _plugin_trust_gate.
#
# ---- WHERE THE STORE LIVES, AND WHY IT IS NOT WHERE THE CONTRACT SAYS -------
#
# Contract §3 writes the cache at `~/.5dive/plugins/cache/...`. This uses
# `$STATE_DIR/plugins/` instead (i.e. /var/lib/5dive/plugins). The deviation is
# deliberate and it is the same finding DIVE-4021 raises about browser profiles:
# a per-HOME store is right for a single-user install and wrong for a box with
# ~18 agent seats. Concretely, under `~/.5dive` the same plugin is copied once
# per seat (N times the disk, N versions to revoke), and every other piece of
# 5dive state — the registry, auth profiles, connectors — is already host-level
# under STATE_DIR. A plugin is host software; WHICH AGENT may use it is a
# separate question that the per-agent channel path already answers.
#
# STATE_DIR is honoured from the environment exactly as header.sh:70 defines it,
# which is also what makes every arm of the test suite able to run against a
# throwaway tree instead of the live box.
#
#   $STATE_DIR/plugins/marketplaces.json     registered sources
#   $STATE_DIR/plugins/marketplaces/<name>/  the materialised source
#   $STATE_DIR/plugins/cache/<mkt>/<plugin>/<version>/   §4 version-keyed install
#   $STATE_DIR/plugins/enabled/<plugin>@<mkt>            §3 pointer (enable/disable)
#   $STATE_DIR/plugins/installed.json        what is installed, and what it DECLARED

_plugin_root()      { echo "${STATE_DIR}/plugins"; }
_plugin_mkt_dir()   { echo "$(_plugin_root)/marketplaces"; }
_plugin_mkt_json()  { echo "$(_plugin_root)/marketplaces.json"; }
_plugin_cache_dir() { echo "$(_plugin_root)/cache"; }
_plugin_enabled_dir() { echo "$(_plugin_root)/enabled"; }
_plugin_installed_json() { echo "$(_plugin_root)/installed.json"; }

# _plugin_publish_json <tmp> <dest> — the ONLY way these two files are replaced.
#
# DIVE-4035, and it is a real box defect rather than tidiness. Every writer here
# builds the new document in a `mktemp` and moves it into place, and mktemp
# creates 0600 — so `installed.json` ended up ROOT-ONLY on a real install. That
# was invisible for the whole of DIVE-4020 because every `5dive plugin` subverb
# is root-gated, so the only readers were root. Verb dispatch is the first
# UNPRIVILEGED reader of this registry: a normal user typing `5dive voice` could
# not read it, `_plugin_verb_claims` came back empty, and the verb fell through
# to "unknown command" — install said the verb was live and the box disagreed,
# which is precisely the failure this row exists to remove, one layer down.
#
# The registry holds names, versions, publishers and declared grants. No secret
# has ever been written here and none may be; 0644 is the mode that matches what
# it is, and the directories above it are 0755 for the same reason.
_plugin_publish_json() {
  local tmp="$1" dest="$2"
  mv "$tmp" "$dest" || return 1
  chmod 644 "$dest"
}

# The one lock on what is installed: the files in cache/ and the list that names
# them change together under it. The file is root's alone (0600), so no other
# account can hold it. Refused when it cannot be had; released by _plugin_unlock
# or by the process ending. Not for anything slow: others wait 60s, then give up.
_PL_LOCK_FD=""
_plugin_lock() {
  [[ -z "$_PL_LOCK_FD" ]] || return 0
  command -v flock >/dev/null 2>&1 || return 0
  local f fd=""; f="$(_plugin_root)/.store.lock"
  { ( umask 077; : >>"$f" ) && exec {fd}>>"$f"; } 2>/dev/null \
    || fail "$E_GENERIC" "could not lock the list of installed plugins ($f)"
  flock -w "${FIVEDIVE_PLUGIN_LOCK_WAIT:-60}" "$fd" \
    || { exec {fd}>&-; fail "$E_GENERIC" "another plugin change is still writing — try again in a minute"; }
  _PL_LOCK_FD="$fd"
}
_plugin_unlock() {
  [[ -n "$_PL_LOCK_FD" ]] || return 0
  exec {_PL_LOCK_FD}>&-; _PL_LOCK_FD=""
}

# _plugin_cache_clear <marketplace> [<plugin>] — every version on disk goes, or
# this refuses. Looked at after the rm: a copy can belong to another account.
_plugin_cache_clear() {
  local d; d="$(_plugin_cache_dir)/${1:?}${2:+/$2}"
  rm -rf -- "$d" 2>/dev/null || true
  [[ ! -e "$d" && ! -L "$d" ]] \
    || fail "$E_GENERIC" "could not clear the old files in $d, so this stopped there. Try again."
}

# _plugin_installed_update <jq args…> <filter> — the only way installed.json
# changes. Read, changed and replaced under one lock, so two adds at the same
# moment both land: each used to write back a copy it had read before the other
# finished, and the later one dropped the earlier plugin (DIVE-11761).
_plugin_installed_update() {
  local f tmp mine="" rc=0; f="$(_plugin_installed_json)"
  [[ -n "${_PL_LOCK_FD:-}" ]] || { _plugin_lock; mine=1; }
  # Beside the file, so the replace is one rename: a cut-off write leaves the old list.
  tmp=$(mktemp "$(_plugin_root)/.installed.XXXXXX") || rc=1
  if (( rc == 0 )) && jq "$@" "$f" > "$tmp"; then _plugin_publish_json "$tmp" "$f" || rc=1; else rc=1; fi
  (( rc == 0 )) || rm -f "$tmp"
  [[ -z "$mine" ]] || _plugin_unlock
  (( rc == 0 )) || fail "$E_GENERIC" "could not update the list of installed plugins ($f)"
}

# _plugin_copy_version <srcdir> <dest> — the copy appears whole or not at all.
# The version dir existing is what `add` reads as "already installed", so a
# half-made one would be kept forever.
_plugin_copy_version() {
  local dest="$2" tmp
  mkdir -p "$(dirname "$dest")"
  tmp=$(mktemp -d "$(dirname "$dest")/.new.XXXXXX") || return 1
  # Links are looked at again here: one that stayed inside the source can lead out of
  # the plugin's own folder.
  if cp -a -- "$1/." "$tmp/v" && _plugin_links_close "$tmp/v" && { mv -T "$tmp/v" "$dest" 2>/dev/null || [[ -d "$dest" ]]; }; then
    rm -rf "$tmp"; return 0
  fi
  rm -rf "$tmp"; return 1
}

# The capability and grant enums are contract §1. They are declared here as the
# single source of truth because THREE places need them to agree: validation
# (refuse an unknown value), the consent screen (render a grant in English), and
# registration (an undeclared surface is inert). A fourth copy in a test is fine;
# a fourth copy in the code is how they drift.
readonly PLUGIN_CAPABILITIES="channel mcp skill verb hook core"
readonly PLUGIN_GRANTS="telegram-token audio-io agent-credentials fs-home network browser-profiles"
readonly PLUGIN_REVIEW_TIERS="official community unreviewed"

# DIVE-4955 — who may publish an `official` plugin. GitHub owners, compared
# case-insensitively (GitHub logins are). 5dive-com is the pre-rename org name;
# we still hold it (empty, never deleted) so a plugin recorded under it before the
# rename keeps its tier. gh_org() no longer falls back to it (DIVE-7973). A CONSTANT on
# purpose: gh_org() honours $GH_ORG, and a trust root that an environment
# variable can rename is not a root. See _plugin_effective_review.
readonly PLUGIN_OFFICIAL_OWNERS="5dive-ai 5dive-com"

# Plain English for the consent screen (§5.2). The point of this map is that the
# screen must describe what the user is HANDING OVER, not echo our enum back at
# them: "grants: agent-credentials" tells a customer nothing, and a consent
# screen nobody understands is not consent.
_plugin_grant_english() {
  case "$1" in
    telegram-token)     echo "your Telegram bot token" ;;
    audio-io)           echo "your microphone and speakers" ;;
    agent-credentials)  echo "your agent's own login credentials" ;;
    fs-home)            echo "read and write access to your agent's home directory" ;;
    network)            echo "outbound network access" ;;
    browser-profiles)   echo "the browser profile store — the logged-in sessions you authenticated by hand" ;;
    *)                  echo "$1" ;;
  esac
}

# ---- contract §1: a grant names a resource, and naming it is not the job -----
#
# DIVE-4126. `browser-profiles` was missing from the enum above, so the browser
# plugin we SHIPPED in v0.28.0 could not be installed on any box: `plugin add
# browser` died at "unknown grant". Adding the string is the one-line half.
#
# The half that matters is that a grant with nothing enforcing it is the wish §2
# was written against — it renders on the consent screen as a promise no code
# keeps. So the enum entry comes with (a) a plain-English rendering above, and
# (b) this function, which is what the grant MEANS on a real box.
#
# What `browser-profiles` authorises, exactly, and nothing else:
#
#   $STATE_DIR/browser-profiles/          root, 0711   traverse, do not list
#                              /<seat>/   that seat,   0700
#                                     /<site>/         0700
#
# It is deliberately NARROWER than `fs-home` rather than a special case of it. A
# profile directory IS a credential — anything that can read it replays the
# session — so the grant names one root that sits outside every home, instead of
# handing the plugin a home it could rummage. A plugin that wants both is asking
# for two things and must declare two things.
#
# CREATION STAYS A ROOT ACT AND `plugin add` DOES NOT DO IT. That was the open
# question on this row; the answer is the browser plugin's own threat model. On a
# parent any seat can write to, a hostile seat pre-creates another seat's
# directory NAME, owns it, and every session that seat later authenticates lands
# somewhere it can read — that is the whole credential, not a theoretical squat.
# Provisioning it from `plugin add` would also make a credential store appear as
# a side effect of an install the user ran for another reason, which is the exact
# "5dive does not create it behind your back" the plugin itself prints. So the
# installer PRINTS `fivedive.setup` and the human runs `sudo 5dive browser
# setup`, the same shape voice already uses for `5dive-setup-voice`.
#
# What the installer DOES enforce is fail-closed. If the store is ABSENT that is
# a fresh box and setup is the next thing the user is told to run — not an error.
# If it EXISTS and is not a root-owned 0711 directory, the install is REFUSED:
# installing on top of a store that hands sessions to the wrong uid is worse than
# not installing, and the plugin would only discover it later, one `auth` in.
_plugin_browser_profile_root() { echo "${STATE_DIR}/browser-profiles"; }

# _plugin_browser_store_fault <root> <owner-uid> <mode>
# Echoes the fault in a sentence, or nothing when the store is safe. It is a
# separate function because the two faults are not equally reachable from a
# test: a harness running as an ordinary seat can never CREATE a root-owned
# directory, so an end-to-end arm always trips the owner check first and the
# mode check is graded by nobody. Splitting the predicate out lets it be driven
# with the pairs the filesystem will not hand us, on any seat, as root or not.
_plugin_browser_store_fault() {
  local root="$1" owner="$2" mode="$3"
  [[ "$owner" == "0" ]] \
    || { echo "$root is owned by uid $owner rather than root. Anything that owns that directory can hand a seat's logged-in sessions to someone else, so this install is refused."; return 0; }
  [[ "$mode" == "711" ]] \
    || { echo "$root is mode $mode rather than 711. 0711 is traverse-but-not-list: on anything wider one seat can enumerate — or pre-create — another seat's profile directory and read its sessions."; return 0; }
  return 0
}

# _plugin_grant_enforce <plugin> <grants>
# Runs BEFORE the consent screen and before anything is copied, for the same
# reason _plugin_verb_install_check does: a grant we cannot honour must not reach
# the point where the user has agreed to it.
_plugin_grant_enforce() {
  local plugin="$1" grants="$2" g
  for g in $grants; do
    case "$g" in
      browser-profiles)
        local root; root="$(_plugin_browser_profile_root)"
        [[ -e "$root" ]] || continue
        [[ -d "$root" ]] \
          || fail "$E_VALIDATION" "$plugin asks for the browser profile store, but $root exists and is not a directory. A profile is a credential and 5dive will not install on top of that. Move it aside, then: sudo 5dive browser setup"
        local owner mode fault
        owner=$(stat -c '%u' "$root" 2>/dev/null) || owner=""
        mode=$(stat -c '%a' "$root" 2>/dev/null) || mode=""
        fault=$(_plugin_browser_store_fault "$root" "$owner" "$mode")
        [[ -z "$fault" ]] || fail "$E_PERMISSION" "$plugin asks for the browser profile store, and $fault Fix the store first: sudo 5dive browser setup"
        ;;
    esac
  done
  return 0
}

_plugin_usage() {
  cat <<'USAGE'
5dive plugin — install and manage 5dive plugins

  5dive plugin list [--json]                      # what is installed, with version and tier
  5dive plugin add <plugin>[@<marketplace>] [--yes] [--official-only]
  5dive plugin add <owner>/<repo>[/<plugin>] [--as=<marketplace>] [--yes] [--official-only]
  5dive plugin remove <plugin>[@<marketplace>]
  5dive plugin upgrade <plugin>[@<marketplace>]
  5dive plugin enable|disable <plugin>[@<marketplace>]    # a flag flip; the code stays on disk
  5dive plugin rollback <plugin>[@<marketplace>] [<version>]
  5dive plugin seats [<plugin>] [--wait] [--json]         # is every AI employee set up with it yet, and who failed
  5dive plugin setup <plugin>[@<marketplace>] [--yes]     # run the publisher's one-time host setup
  5dive plugin auto-upgrade                       # what self-update runs: official plugins to the newest
                                                  # version, community ones reported, never moved
  5dive plugin auto-voice [--status|--on|--wait [--timeout=<secs>]|--off]
                                                  # speech-to-text on a self-hosted box, on first use:
                                                  # never installed unasked; --off is remembered

  5dive plugin marketplace add <source> [--as=<name>]
  5dive plugin marketplace list [--json]
  5dive plugin marketplace upgrade [<name>]
  5dive plugin marketplace remove <name>

  <source> is a local path, an <owner>/<repo>[@<ref>], or a git URL.

  Discovery lives in `5dive market --kind=plugin`, not here — one front door for
  "what can I add?" whether the answer is a plugin, a persona or a skill.

  A plugin that declares the `verb` capability adds a top-level command. It is
  reached only AFTER every builtin one, so a plugin can never take `5dive task`
  from you — a manifest naming a builtin, or a verb a second plugin already
  claims, is refused at install rather than installed dead. 5dive runs
  <plugin>/bin/<verb> and nothing else: the manifest names the verb, it never
  supplies a command line. A verb entry's `aliases` are verbs too (same
  refusals, own bin/<alias>); a CLI older than the field sees only the name.

  A plugin that declares `skill` or `mcp` is registered with EVERY existing
  agent on the box at `add` time, and with every agent created afterwards —
  claude seats through their own `claude plugin install`, other harnesses
  through the plugin's AGENTS.md section in the file that harness actually
  reads. `add`, `upgrade` and `enable` answer as soon as the server has the
  plugin; the agents are set up behind the answer, a few at a time (`plugin
  seats` shows how far it is). --wait answers when they are done instead.
  `remove` reverses both. `5dive doctor` lists any seat that is missing
  one. If you register a seat by hand, do it in a NON-LOGIN shell:
  /etc/profile.d/5dive-shared-configs.sh exports CLAUDE_CONFIG_DIR for every
  login shell, so `sudo -u agent-x bash -lc 'claude plugin install ...'` reads
  a different user's config and fails with "not found in marketplace".

  Installing a plugin is installing CODE that runs with your agent's access.
  `add` prints where it comes from and exactly what it will be handed, and
  waits for you to agree. Pass --yes only when you have already read that.

  Any repository whose plugin follows the 5dive plugin standard installs — its
  plugin.json carries a "fivedive" block naming contract "1":
  https://github.com/5dive-ai/5dive/blob/main/docs/plugin-contract.md
  A plugin with no such block is refused.

  The tier comes from WHERE the plugin comes from, never from what its manifest
  says: `official` only from github.com/5dive-ai, `community` from anyone else.
  A community plugin runs with your agents' access and there is no sandbox;
  5dive cannot switch one off remotely, so `plugin disable` / `remove` on this
  server is the off switch. --official-only refuses anything not official (the
  dashboard's one-click install passes it).
USAGE
}

# ---- reading a plugin manifest (contract §1) -------------------------------
#
# Three accepted locations. `.claude-plugin/` is the format we adopt rather than
# invent (the whole point of the contract's "adopt, do not invent": our telegram
# bridges already ARE plugins in this format). `.5dive-plugin/` is the alias the
# contract promises so a 5dive-only plugin need not brand itself Claude.
# `.codex-plugin/` is here because it is not hypothetical — plugins/telegram-codex
# in our own 5dive-plugins repo ships exactly that and nothing else, so a reader
# that refused it would refuse a plugin we publish.
_plugin_manifest_path() {
  local dir="$1" c
  for c in .claude-plugin .5dive-plugin .codex-plugin; do
    [[ -f "$dir/$c/plugin.json" ]] && { echo "$dir/$c/plugin.json"; return 0; }
  done
  # A few plugins in the wild put plugin.json at the top of the dir. Accept it
  # last so a directory carrying both is read from the canonical place.
  [[ -f "$dir/plugin.json" ]] && { echo "$dir/plugin.json"; return 0; }
  return 1
}

# _plugin_validate_manifest <dir> <manifest-path>
# Sets _PL_MANIFEST to the validated manifest JSON. Fails loudly on anything the
# contract forbids — every refusal here is a refusal to install, which is the
# only place validation is worth anything.
#
# IT SETS A GLOBAL RATHER THAN ECHOING, and that is not a style choice. Written
# as `j=$(_plugin_validate_manifest ...)` the whole body runs in a command
# substitution, so `fail` exits only THAT subshell: the message printed, the
# caller carried on with an empty manifest, every field read back empty, and the
# install was then refused several steps later by the trust gate with the wrong
# exit code and a message about provenance for what was actually a malformed
# name. It still refused — by luck, because an empty manifest reads as
# `unreviewed` — which is exactly what makes the shape dangerous: it looks like
# working validation. Caught by T1a-T1g, which asserted the CODE and not just
# "it did not install".
_plugin_validate_manifest() {
  local dir="$1" mf="$2" j
  j=$(jq -c . "$mf" 2>/dev/null) \
    || fail "$E_VALIDATION" "$mf is not valid JSON"

  local name ver
  name=$(jq -r '.name // ""' <<<"$j")
  ver=$(jq -r '.version // ""' <<<"$j")

  [[ -n "$name" ]] || fail "$E_VALIDATION" "$mf declares no 'name'"
  # §1: name MUST equal the folder name. We inherit this from Codex rather than
  # choosing it, and it is load-bearing rather than tidy: the install path, the
  # enabled pointer and the config stanza are all keyed on the name, so a plugin
  # whose folder and manifest disagree installs under one identity and is looked
  # up under another.
  [[ "$name" == "$(basename "$dir")" ]] \
    || fail "$E_VALIDATION" "manifest name '$name' does not match the folder name '$(basename "$dir")' — they must be identical (contract §1)"
  [[ "$name" =~ ^[a-z0-9][a-z0-9-]{0,63}$ ]] \
    || fail "$E_VALIDATION" "plugin name '$name' must be lowercase kebab-case"

  # §4 hangs entirely on version being real and comparable. A plugin with no
  # version has no version-keyed path, so `upgrade` could never resolve one.
  [[ -n "$ver" ]] || fail "$E_VALIDATION" "$mf declares no 'version' — the install path is keyed on it (contract §4)"
  [[ "$ver" =~ ^[0-9]+(\.[0-9]+)*([-+][0-9A-Za-z.-]+)?$ ]] \
    || fail "$E_VALIDATION" "version '$ver' is not a version number"

  # The `fivedive` block is OPTIONAL, and its absence is meaningful rather than
  # an error: a plain Codex/Claude plugin (every one we ship today) declares no
  # 5dive surfaces, so under §2 it registers none. That is "an undeclared surface
  # is inert" applied to the plugins that predate the contract — they install and
  # sit inert rather than being retro-granted anything.
  local fd; fd=$(jq -c '.fivedive // {}' <<<"$j")
  if [[ "$fd" != "{}" ]]; then
    local contract; contract=$(jq -r '.contract // ""' <<<"$fd")
    [[ -z "$contract" || "$contract" == "1" ]] \
      || fail "$E_VALIDATION" "plugin targets contract '$contract'; this CLI implements contract 1"

    local c
    while IFS= read -r c; do
      [[ -z "$c" ]] && continue
      [[ " $PLUGIN_CAPABILITIES " == *" $c "* ]] \
        || fail "$E_VALIDATION" "unknown capability '$c' (contract §1: $PLUGIN_CAPABILITIES)"
    done < <(jq -r '(.capabilities // [])[]' <<<"$fd")

    local g
    while IFS= read -r g; do
      [[ -z "$g" ]] && continue
      [[ " $PLUGIN_GRANTS " == *" $g "* ]] \
        || fail "$E_VALIDATION" "unknown grant '$g' (contract §1: $PLUGIN_GRANTS)"
    done < <(jq -r '(.grants // [])[]' <<<"$fd")

    local review; review=$(jq -r '.trust.review // ""' <<<"$fd")
    [[ -z "$review" || " $PLUGIN_REVIEW_TIERS " == *" $review "* ]] \
      || fail "$E_VALIDATION" "unknown review tier '$review' (contract §5: $PLUGIN_REVIEW_TIERS)"

    # §2, and this is the clause with teeth. A plugin that ships a surface it did
    # not declare does not get it registered — but silently dropping it is how a
    # publisher discovers the rule in a bug report, so name it at install time.
    local caps; caps=$(jq -r '(.capabilities // []) | join(" ")' <<<"$fd")

    # DIVE-4035 — the `verb` capability, both directions.
    #
    # DECLARED-BUT-NOT-DISPATCHED is the shape this whole row exists to kill, so
    # it is said out loud here rather than left for the publisher to discover as
    # a bug report. It is a warning and not a refusal on purpose: `verbs` without
    # the capability is a manifest that is honestly inert under §2, and refusing
    # it would make §2's own rule uninstallable.
    #
    # The converse IS a refusal, because it is not inert — it is incoherent. A
    # manifest claiming the `verb` capability while naming no verbs asks for a
    # surface and then declines to say what goes on it, and every later step
    # (collision check, entry-point check, dispatch) has nothing to read.
    local vnames; vnames=$(jq -r '(.verbs // []) | map((.name? // empty), ((.aliases? // [])[]? | strings)) | join(" ")' <<<"$fd")
    if [[ " $caps " == *" verb "* ]]; then
      [[ -n "$vnames" ]] \
        || fail "$E_VALIDATION" "$name declares the 'verb' capability but names no verbs — add fivedive.verbs: [{\"name\": \"...\"}] (contract §2)"
      local vn
      for vn in $vnames; do
        _plugin_verb_name_ok "$vn" \
          || fail "$E_VALIDATION" "verb name '$vn' must be lowercase kebab-case — it becomes a top-level '5dive' command (contract §2)"
      done
    elif [[ -n "$vnames" ]]; then
      warn "$name names verbs ($vnames) but does not declare the 'verb' capability — they will NOT be dispatched, and '5dive $(cut -d' ' -f1 <<<"$vnames")' stays an unknown command (contract §2: an undeclared surface is inert)"
    fi
    [[ -f "$dir/.mcp.json" && " $caps " != *" mcp "* ]] \
      && warn "$name ships .mcp.json but does not declare the 'mcp' capability — it will NOT be registered (contract §2: an undeclared surface is inert)"
    [[ -d "$dir/skills" && " $caps " != *" skill "* ]] \
      && warn "$name ships skills/ but does not declare the 'skill' capability — they will NOT be registered (contract §2)"
    [[ -f "$dir/hooks.json" || -f "$dir/hooks/hooks.json" ]] && [[ " $caps " != *" hook "* ]] \
      && warn "$name ships hooks but does not declare the 'hook' capability — they will NOT be registered (contract §2)"
  fi

  _PL_MANIFEST="$j"
}

# ---- the trust gate (contract §5) ------------------------------------------
#
# DIVE-4955. Two questions, asked of two different things, and the difference
# is the whole design:
#
#   1. DOES IT FOLLOW THE STANDARD? — asked of the MANIFEST. It must carry the
#      `fivedive` block and name contract "1" (_plugin_follows_standard). A plain
#      Claude Code plugin with no block is refused, naming the contract doc: it
#      has declared no surfaces and no grants, so there is nothing for §2 to
#      register and nothing for the consent screen to show.
#   2. WHO IS IT FROM? — asked of the SOURCE, never the manifest
#      (_plugin_effective_review). `official` only from a GitHub owner in
#      PLUGIN_OFFICIAL_OWNERS; everything else is `community` whatever it says
#      about itself. The manifest can lower its own tier and never raise it.
#
# `community` INSTALLS on the command line, behind a consent screen that shows
# the one thing we can verify (the source and commit), labels the publisher as
# claimed, and says there is no sandbox. It is refused only on a path that asked
# for official-only (`--official-only`, what the dashboard's one-click passes,
# because that page shows no warning yet).
#
# Contract §5.1's trust root, key enrollment and revocation list are still
# unbuilt, so a community plugin cannot be switched off remotely. That residual
# was accepted by lodar's call and is printed at consent, not hidden.
#
# ONE special case, and it is not a carve-out in the gate — it is a better
# error. Our own telegram / dashboard / buzz plugins predate the contract, carry
# no `fivedive` block, and so read as `unreviewed` here. They are not installed
# by this verb at all: they are wired PER AGENT by `agent create --channels=`
# and `agent buzz enable`, which is a different install path with a different
# unit (an agent, not the box). Refusing them with the generic third-party
# message would be true and useless, so name the path that actually works.
_plugin_is_builtin_channel() {
  jq -e --arg p "$1" 'any(.[]; .plugin==$p)' <<<"$FIVEDIVE_CHANNEL_PLUGINS_JSON" >/dev/null 2>&1
}

# DIVE-4466 — the same question, asked of a QUALIFIED ref.
#
# The bare-name check above was the whole guard, and the one caller that matters
# never asks it a bare name: /dashboard/plugins' Add tab installs by the
# qualified key on purpose (a bare name goes ambiguous the day a box knows two
# marketplaces offering it, DIVE-4347), so `telegram@5dive-plugins` walked past
# the guard, passed the trust gate as `official`, and produced a box-wide install
# of a plugin that is wired per AGENT — dead code the page then showed as
# "installed" (lodar, 2026-09-13).
#
# The marketplace half of the match is not decoration. FIVEDIVE_CHANNEL_PLUGINS_JSON
# pins each channel to `5dive-plugins`; a third-party marketplace that happens to
# publish a plugin called `telegram` is not our channel and must not inherit this
# refusal. An EMPTY marketplace means the ref was bare, which is the old question.
_plugin_is_builtin_channel_ref() {
  local p="$1" m="${2:-}"
  [[ -n "$m" ]] || { _plugin_is_builtin_channel "$p"; return; }
  jq -e --arg p "$p" --arg m "$m" 'any(.[]; .plugin==$p and .marketplace==$m)' \
    <<<"$FIVEDIVE_CHANNEL_PLUGINS_JSON" >/dev/null 2>&1
}

# One wording, two callers (the pre-resolution guard in `plugin add` and the
# trust gate), so the two cannot drift apart the way they were about to.
_plugin_builtin_channel_refusal() {
  local p="$1"
  fail "$E_USAGE" "'$p' is one of 5dive's built-in channel plugins — it is installed per AGENT, not per box, so 'plugin add' is not the path. Use: 5dive agent create <name> --channels=$p  (or, for an existing agent, 5dive agent config <name> --channels=$p). It predates the plugin contract and carries no 5dive manifest block, which is why it would otherwise read as unreviewed."
}

# DIVE-6934 — a channel plugin that ALSO ships a box verb is installed box-wide.
#
# The refusal above exists because a box-wide copy of a per-agent channel is dead
# code (DIVE-4466). That stops being true the day the channel's manifest declares
# a `verb`: buzz@5dive-plugins carries `5dive buzz …` since the verbs left core,
# and the box-wide install is the only thing that makes them exist. The answer
# comes from the manifest in OUR registry checkout (the same copy `add` would
# install), never from the name. Unresolvable -> rc 1 -> the refusal stands.
_plugin_channel_ships_verb() {  # <plugin> [<marketplace>]
  local p="$1" m="${2:-}" dir mf
  [[ -n "$m" ]] || m="$(_plugin_registry_name)"
  dir=$(_plugin_source_dir "$m" "$p" 2>/dev/null) || return 1
  mf=$(_plugin_manifest_path "$dir" 2>/dev/null) || return 1
  jq -e '(.fivedive.capabilities // []) | index("verb")' "$mf" >/dev/null 2>&1
}

# ---- who decides `official` (DIVE-4955) -------------------------------------
#
# The tier used to be read straight out of the plugin's own plugin.json, so any
# GitHub repo that wrote "fivedive":{"trust":{"review":"official"}} passed the
# gate above and installed box-wide — the deferral was a field in a stranger's
# manifest, and the refusal message named the missing word. The same shape as
# community/wiki/a-guard-that-rests-on-a-field-in-someone-elses-manifest-is-not-a-guard.md,
# one level up: there it was the channel guard, here it was the gate itself.
#
# `official` is now decided from WHERE the plugin came from, read out of our
# own marketplaces.json (root-owned, written only by `marketplace add` and the
# registry bootstrap from what the operator typed) — never from anything the
# plugin publishes. The manifest keeps exactly one power: it may DOWNGRADE. A
# 5dive-ai plugin that says `unreviewed` stays refused; nothing says `official`
# for itself.
#
# Why the recorded REF and not the resolved clone URL: the ref is the question
# we asked GitHub, and GitHub answers "5dive-ai/<repo>" only with a repository
# that 5dive-ai controls. A fork is a different owner in the ref, so it is not
# official. A rename inside 5dive-ai keeps the owner. The one residue is a repo
# TRANSFERRED out of 5dive-ai, whose old name GitHub redirects until we reuse
# it — that is an admin action on our own org, not something a stranger can do.
#
# This is not the circular check the gate's header rules out. That one asked the
# marketplace to vouch for its own plugins ("a publisher agrees with
# themselves"); this asks GitHub who owns the repository, which no publisher
# outside 5dive-ai can answer for us.

# <recorded-source> -> the GitHub owner, lowercased, or rc 1. Strict on purpose:
# only the three spellings `_plugin_mkt_add` itself clones from GitHub, then an
# exact owner/repo. Anything else — another host, http://, userinfo, a local
# path — is not a GitHub source and gets no owner at all.
_plugin_github_owner() {
  local s="${1:-}"
  case "$s" in
    https://github.com/*)   s="${s#https://github.com/}" ;;
    ssh://git@github.com/*) s="${s#ssh://git@github.com/}" ;;
    git@github.com:*)       s="${s#git@github.com:}" ;;
    *://*|*@*|/*|.*|"")     return 1 ;;
    *) : ;;   # owner/repo shorthand: _plugin_mkt_add clones https://github.com/<it>.git
  esac
  s="${s%/}"; s="${s%.git}"
  [[ "$s" =~ ^([A-Za-z0-9-]+)/[A-Za-z0-9._-]+$ ]] || return 1
  printf '%s' "${BASH_REMATCH[1],,}"
}

# <marketplace> -> rc 0 iff it was registered from a source 5dive owns.
#
# Two ways in, both about the SOURCE:
#   1. a git marketplace recorded from a GitHub owner in PLUGIN_OFFICIAL_OWNERS.
#      `kind` must be git — `marketplace add ./5dive-ai/x` from a directory
#      that happens to be spelled like a repo is recorded as local, and a local
#      directory is whatever was copied into it.
#   2. the registry marketplace when the operator has pinned it to a local
#      checkout with FIVEDIVE_PLUGIN_REGISTRY — the pre-existing seam CI and the
#      harnesses use to say "this path IS 5dive-ai/5dive-plugins". It is root's
#      own environment (the dashboard's exec path cannot set it), it must still
#      be set now, it must match the recorded source exactly, and it binds only
#      the registry's own name: the same path added under any other name is local.
_plugin_mkt_is_official() {
  local mkt="${1:-}" rec kind src owner
  rec=$(jq -c --arg n "$mkt" '.[$n] // empty' "$(_plugin_mkt_json)" 2>/dev/null)
  [[ -n "$rec" ]] || return 1
  kind=$(jq -r '.kind // ""' <<<"$rec"); src=$(jq -r '.source // ""' <<<"$rec")
  if [[ "$kind" == "git" ]] && owner=$(_plugin_github_owner "$src"); then
    [[ " $PLUGIN_OFFICIAL_OWNERS " == *" $owner "* ]] && return 0
  fi
  [[ "$mkt" == "$(_plugin_registry_name)" && -n "${FIVEDIVE_PLUGIN_REGISTRY:-}" \
     && "$src" == "$FIVEDIVE_PLUGIN_REGISTRY" ]]
}

# ---- whose rights a plugin's command runs with (DIVE-12077) -----------------
#
# A plugin's command runs with the access of the account that called it. Only a
# plugin 5dive publishes keeps the rights 5dive itself was started with. Asked
# at run time, of the SOURCE on record, the same answer as the review tier.

# <source> -> rc 0 iff it is a folder directly under $STATE_DIR/private-plugins
# (where a 5dive-run server keeps the plugins 5dive lists nowhere) that only
# root can write: the folder and everything above it real directories, root's,
# with no group or world write bit. Any doubt is a no.
_plugin_private_source_ok() {
  local src="${1:-}" root="${STATE_DIR:-/var/lib/5dive}/private-plugins"
  [[ "$root" == /* && "$src" == "$root"/* ]] || return 1
  _plugin_valid_mkt_name "${src#"$root"/}" || return 1
  _plugin_root_only_path "$src"
}

# <absolute path> -> rc 0 iff it and every folder above it are real directories,
# root's, that nobody else can write.
_plugin_root_only_path() {
  local p="${1:-}" meta uid mode kind
  [[ "$p" == /* ]] || return 1
  while :; do
    meta=$(stat -c '%u %a %F' -- "$p" 2>/dev/null) || return 1
    read -r uid mode kind <<<"$meta" || return 1
    [[ "$uid" == 0 && "$mode" =~ ^[0-7]+$ && "$kind" == directory ]] || return 1
    (( (8#$mode & 8#022) == 0 )) || return 1
    [[ "$p" == / ]] && return 0
    p="${p%/*}"; [[ -n "$p" ]] || p=/
  done
}

# <installed-key> -> rc 0 iff 5dive publishes it: its marketplace was registered
# from a GitHub owner in PLUGIN_OFFICIAL_OWNERS, or from a private folder above.
_plugin_key_is_ours() {
  local key="${1:-}" mkt rec
  [[ -n "$key" ]] || return 1
  mkt=$(jq -r --arg k "$key" '.[$k].marketplace // empty' "$(_plugin_installed_json)" 2>/dev/null) || return 1
  [[ -n "$mkt" ]] || return 1
  _plugin_mkt_is_official "$mkt" && return 0
  rec=$(jq -r --arg n "$mkt" '.[$n] | select(.kind == "local") | .source // empty' "$(_plugin_mkt_json)" 2>/dev/null) || return 1
  _plugin_private_source_ok "$rec"
}

# <verb> [<key>] -> rc 0 iff exactly one enabled plugin claims <verb>, it is
# <key> (when given) and 5dive publishes it. What every caller asks before core
# runs a plugin's command on its own account, or with rights the user did not bring.
_plugin_verb_is_ours() {
  local claim; claim=$(_plugin_verb_claims "${1:-}")
  [[ -n "$claim" && "$claim" != *$'\n'* ]] || return 1
  [[ -z "${2:-}" || "$claim" == "$2" ]] || return 1
  _plugin_key_is_ours "$claim"
}

# The account that called a root 5dive, or rc 1 when there is none: started by
# root itself (a timer, the installer, a root login). SUDO_UID is written by
# sudo, over anything the caller had there; below root it is a plain variable
# anyone can set, so it is not read there. The name must agree with it.
_plugin_caller() {
  _sudo_caller
}

# <marketplace> <tier-the-manifest-claims> -> the tier this box acts on:
# the LOWER of what the source earns (official from a 5dive owner, community
# from anyone else) and what the manifest claims. Down only: the claim can lower
# the answer, never raise it.
_plugin_effective_review() {
  local mkt="$1" claimed="${2:-unreviewed}" earned=community
  _plugin_mkt_is_official "$mkt" && earned=official
  case "$claimed" in
    official)  printf '%s' "$earned" ;;
    community) printf 'community' ;;
    *)         printf 'unreviewed' ;;
  esac
}

# <manifest-json> -> rc 0 iff it follows the 5dive plugin standard: a
# non-empty `fivedive` block. Everything INSIDE the block — a contract other
# than "1", an unknown capability, grant or tier — is already refused by
# _plugin_validate_manifest before this is asked, so the only question left is
# whether the plugin declared anything at all. An empty block declares nothing,
# which is the same as no block.
_plugin_follows_standard() {
  jq -e '(.fivedive | type) == "object" and (.fivedive | length) > 0' <<<"${1:-}" >/dev/null 2>&1
}

# Where the contract is published, for every message that tells a publisher to
# read it. The public copy; the wiki page this file cites in its header is ours.
readonly PLUGIN_CONTRACT_URL="https://github.com/5dive-ai/5dive/blob/main/docs/plugin-contract.md"

# <marketplace> -> what the consent screen shows as the SOURCE: the recorded
# ref, and for a git marketplace the commit it is at. This is the part of the
# screen we can vouch for; the manifest's publisher line is not.
_plugin_source_label() {
  local mkt="$1" rec kind src sha=""
  rec=$(jq -c --arg n "$mkt" '.[$n] // {}' "$(_plugin_mkt_json)" 2>/dev/null)
  kind=$(jq -r '.kind // ""' <<<"$rec"); src=$(jq -r '.source // ""' <<<"$rec")
  src="${src#https://github.com/}"; src="${src%.git}"
  [[ "$kind" == git ]] && sha=$(git -C "$(_plugin_mkt_dir)/$mkt" rev-parse --short=12 HEAD 2>/dev/null)
  printf '%s%s' "${src:-$mkt}" "${sha:+@$sha}"
}

# DIVE-6935 — `core` is code 5dive reads into ITSELF, with 5dive's own rights
# (root, under a sudo grant). src/lib/devteam.sh loads it from one key only, so
# anywhere else the capability would be inert; refuse it here instead, so the
# consent screen never offers something that would silently do nothing, and a
# lookalike cannot sit installed waiting for the loader's pin to slip.
_plugin_core_cap_gate() {  # <key> <review> <capabilities, space separated>
  [[ " ${3:-} " == *" core "* ]] || return 0
  # Defaulted, not bare: a harness that sources this file without
  # src/lib/devteam.sh must still refuse, not die on set -u.
  local only="${DEVTEAM_PLUGIN_KEY:-devteam@5dive-plugins}"
  [[ "$1" == "$only" && "$2" == official ]] && return 0
  fail "$E_VALIDATION" "$1 declares the 'core' capability, which only 5dive's own $only may use (it runs inside 5dive itself). Remove it from plugin.json."
}

_plugin_trust_gate() {  # <name> <review> <claimed> <follows-standard 0|1> <official-only 0|1> <ref>
  local name="$1" review="$2" claimed="${3:-$2}" standard="${4:-1}" official_only="${5:-0}" ref="${6:-$1}"
  # Unchanged from DIVE-4020/4466 and still first: anything not official that is
  # NAMED like one of our per-agent channels gets the per-agent path, not a
  # generic refusal and not a box-wide install.
  if [[ "$review" != official ]] && _plugin_is_builtin_channel "$name"; then
    _plugin_builtin_channel_refusal "$name"
  fi
  if [[ "$standard" != 1 ]]; then
    fail "$E_PERMISSION" "$(cat <<MSG
'$name' does not follow the 5dive plugin standard: its plugin.json has no
"fivedive" block. 5dive installs only plugins that declare what they add and
what they need, so it can show you both before anything runs.

If you publish it, add the block — the standard is at
$PLUGIN_CONTRACT_URL
MSG
)"
  fi
  [[ "$review" == official ]] && return 0
  (( official_only )) || return 0
  local _why=""
  [[ "$claimed" == official ]] \
    && _why=" Its manifest calls it 'official', but a plugin cannot vouch for itself: only plugins published by 5dive (github.com/5dive-ai) are official."
  fail "$E_PERMISSION" "$(cat <<MSG
'$name' is a $review plugin, not one published by 5dive, and this install path takes only official plugins.$_why

A plugin not from 5dive runs with your agents' access, and there is no sandbox.
To install it anyway, run this on the server, where you will see where its code
comes from before you agree:
  sudo 5dive plugin add $ref
MSG
)"
}

# ---- consent (contract §5.2) ----------------------------------------------
#
# Printed BEFORE any code is copied, from the manifest only. Fail-closed on a
# non-interactive stdin: a pipeline that cannot be asked has not consented, and
# defaulting to yes there would make the screen decorative on exactly the path
# (scripts, the dashboard exec tunnel) where nobody is watching.
_plugin_consent() {
  local name="$1" version="$2" publisher="$3" review="$4" grants="$5" assume_yes="$6" mkt="${7:-}"

  echo
  echo "  Installing a plugin installs CODE that runs with your agent's access."
  echo
  echo "    plugin:     $name $version"
  if [[ "$review" == official ]]; then
    echo "    published:  ${publisher:-unknown}"
  else
    # DIVE-4955: the source is what we can check; the publisher line is the
    # plugin's own claim, so it is labelled as one.
    [[ -n "$mkt" ]] && echo "    source:     $(_plugin_source_label "$mkt")"
    echo "    published:  ${publisher:-unknown} (claimed by the plugin — not checked)"
  fi
  echo "    review:     $review"
  if [[ -n "$grants" ]]; then
    echo "    handed to it:"
    local g
    for g in $grants; do echo "      · $(_plugin_grant_english "$g")"; done
  else
    echo "    handed to it: nothing beyond its own directory"
  fi
  echo
  if [[ "$review" != official ]]; then
    if [[ -n "$mkt" ]] && _plugin_mkt_is_official "$mkt"; then
      echo "  From 5dive's GitHub, but its publisher has not marked it official."
    else
      echo "  Not from 5dive. It runs with your agents' access; there is no sandbox."
    fi
    echo "  5dive cannot switch it off for you later: 'sudo 5dive plugin disable $name@${mkt:-<marketplace>}'"
    echo "  (or remove) on this server is the off switch."
    echo
  fi

  (( assume_yes )) && { echo "  (--yes given)"; echo; return 0; }
  [[ -t 0 ]] || fail "$E_PERMISSION" "plugin add needs your confirmation and stdin is not a terminal — re-run with --yes if you have read the above"

  local reply
  read -r -p "  Install $name? [y/N] " reply
  [[ "$reply" == [yY] || "$reply" == [yY][eE][sS] ]] \
    || fail "$E_GENERIC" "cancelled — nothing was installed"
}

# ---- marketplaces ----------------------------------------------------------

# The ONE registry. Every 5dive plugin — telegram, dashboard, buzz, voice,
# browser — is published to 5dive-ai/5dive-plugins, and that repo is the only
# marketplace this CLI registers for you.
#
# DIVE-4202 removed the second home. `voice` and `browser` used to be BUNDLED in
# this repo's plugins/ and registered as a local marketplace named "5dive", so
# they were the only two plugins whose fix reached a customer on a CLI release
# rather than on a publish — which is how the browser plugin shipped
# uninstallable on 0.28.0 (DIVE-4126) with every check green. One home, one
# grading path: the install-contract enumerates the registry's manifest, so a
# plugin published there is graded on a fresh box the day it lands.
#
# FIVEDIVE_PLUGIN_REGISTRY overrides the source and, when set, is the ONLY thing
# consulted — a test or the docker-install contract points it at a local clone
# and must not silently fall through to the network and grade the real registry
# instead of its own fixture. Same env-honouring convention as STATE_DIR
# (header.sh:70). It takes anything `marketplace add` takes: a local path, an
# owner/repo, or a git URL.
_plugin_registry_name() { echo "5dive-plugins"; }
_plugin_registry_source() {
  if [[ -n "${FIVEDIVE_PLUGIN_REGISTRY:-}" ]]; then
    printf '%s' "$FIVEDIVE_PLUGIN_REGISTRY"; return 0
  fi
  printf 'https://github.com/%s/5dive-plugins.git' "$(gh_org)"
}

# _plugin_mkt_close <dir> — take the group/world write bits off a materialised
# source, and pin its git to keep them off. Root runs git in these folders at
# the nightly refresh, so a hook, config line or object planted by a seat in the
# group would run, or be installed, as root (DIVE-12028). A repo's own
# core.sharedRepository beats /etc/gitconfig, so the pin goes in the clone; 0644
# and not "umask", which leaves files writable under umask 002. An unprivileged
# caller cannot chmod root's files and leaves the clone as it is.
_plugin_mkt_close() {
  local dir="$1"
  [[ -d "$dir" ]] || return 0
  chmod -R go-w "$dir" 2>/dev/null || return 0
  _plugin_links_close "$dir"
  [[ -d "$dir/.git" ]] || return 0
  git config --file "$dir/.git/config" core.sharedRepository 0644 2>/dev/null || true
}

# _plugin_links_close <dir> — a link that leads out of <dir> is taken out of it.
# Root reads these folders later (the manifest, the skills it copies to a seat), and
# a link in them must not decide what else it reads (DIVE-12087). Links that stay
# inside are kept.
_plugin_links_close() {
  local real l t gone=()
  [[ ! -L "$1" ]] || return 0   # what it leads to is somebody's own folder
  real=$(realpath -e -- "$1" 2>/dev/null) || return 0
  while IFS= read -r -d '' l; do
    t=$(realpath -m -- "$l" 2>/dev/null) || t=""
    [[ "$t" == "$real" || "$t" == "$real"/* ]] && continue
    rm -f -- "$l" 2>/dev/null && gone+=("${l#"$real"/}")
  done < <(find "$real" -type l -print0 2>/dev/null)
  (( ${#gone[@]} == 0 )) || warn "left out ${#gone[@]} link(s) that lead out of the plugin's own folder: ${gone[*]:0:3}"
  return 0
}

# ---- who reads a source that is on this server (DIVE-12087) -----------------
#
# A folder is read with the access of the account that named it: at the add, and at
# every refresh after it, whoever or whatever starts that one. The account is on
# record as `added_by`; "root" is root itself, with no account behind it.
#
# Read by root as before: the registry's own copy, a private folder
# (_plugin_private_source_ok), and what root itself added from a path only root can
# change. Anything else root does not read again on its own.

# _plugin_mkt_reader <record-json> [<named>] — sets _PL_READER to the account that
# reads this source, empty for this process itself. rc 1: nobody may read it now.
# <named> is 1 when the person typed this source's name.
_plugin_mkt_reader() {
  local rec="$1" named="${2:-}" src by who
  _PL_READER=""
  _own_rights_at_root || return 0
  src=$(jq -r '.source // ""' <<<"$rec"); by=$(jq -r '.added_by // ""' <<<"$rec")
  [[ "$(jq -r '.registry // false' <<<"$rec")" == true ]] && return 0
  _plugin_private_source_ok "$src" && return 0
  if [[ "$by" == root ]]; then
    _plugin_root_only_path "${src#file://}" && return 0
  elif [[ -n "$by" ]] && getent passwd "$by" >/dev/null 2>&1; then
    _PL_READER="$by"; return 0
  fi
  if who=$(_sudo_caller); then _PL_READER="$who"; return 0; fi
  [[ "$named" == 1 ]]
}

# _plugin_git_is_remote <source> — an address on another machine: owner/repo, a web or
# ssh address, or user@host:path. Not a path, and not another way git has to name one.
_plugin_git_is_remote() {
  [[ "$1" =~ ^(https?|ssh|git)://[^/] \
     || "$1" =~ ^[A-Za-z0-9._-]+@[A-Za-z0-9.-]+:[^:] \
     || "$1" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+(@[^:]+)?$ ]]
}

# _plugin_folder_read <folder> <dest> [<account>] — <folder> copied to <dest>, whole or
# not at all; an older <dest> is replaced only then. With an <account> that account
# reads it, and the copy is root's: nobody changes it after it was checked. rc 1: not
# all of it could be read. rc 2: it holds something that is not a file, folder or link.
_plugin_folder_read() {
  local src="$1" dest="$2" who="${3:-}" tmp rc=0
  tmp=$(mktemp -d "$(_plugin_mkt_dir)/.new.XXXXXX") || return 1
  if [[ -z "$who" ]]; then
    # "/." so that a source which is itself a link is copied, not linked to.
    cp -a -- "$src/." "$tmp/v" || rc=1
  else
    # shellcheck disable=SC2016  # expanded by the shell that reads
    if mkdir -m 755 "$tmp/v" && _own_rights_as "$who" bash -c \
         'cd -- "$1" && exec tar --hard-dereference -cf - .' _ "$src" >"$tmp/t" 2>/dev/null; then
      _plugin_tar_open "$tmp/t" "$tmp/v" || rc=$?
    else rc=1; fi
  fi
  if (( rc == 0 )); then
    _plugin_mkt_close "$tmp/v"
    rm -rf -- "$dest" && mv -T -- "$tmp/v" "$dest" || rc=1
  fi
  rm -rf -- "$tmp"
  return "$rc"
}

# _plugin_tar_open <tar> <dir> — unpacks a tar another account made. Names stay in
# <dir>, only files, folders and links, all of it root's and without setuid bits.
_plugin_tar_open() {
  local line list
  list=$(LC_ALL=C tar -tf "$1" 2>/dev/null) || return 1
  while IFS= read -r line; do
    case "$line" in /*|..|../*|*/../*|*/..) return 2 ;; esac
  done <<<"$list"
  list=$(LC_ALL=C tar -tvf "$1" 2>/dev/null) || return 1
  while IFS= read -r line; do
    case "$line" in ""|[dl-]*) ;; *) return 2 ;; esac
  done <<<"$list"
  ( umask 022; tar --no-same-owner --no-same-permissions -xf "$1" -C "$2" ) 2>/dev/null || return 1
  chmod -R u-s,g-s "$2"
}

# _plugin_mkt_fetch <dir> [<timeout-secs>] — the one fetch of a source: closed
# first, then no hooks, no fsmonitor, and nothing new written group-writable.
_plugin_mkt_fetch() {
  local dir="$1" secs="${2:-}"
  _plugin_mkt_close "$dir"
  ( umask 022
    ${secs:+timeout "$secs"} env -u SUDO_UID git -c core.hooksPath=/dev/null -c core.fsmonitor=false \
      -C "$dir" fetch --quiet --depth 1 origin )
}

# The registry registers ITSELF, once, on first use.
#
# This is what keeps contract §6 true after the move: `5dive plugin add voice`
# resolves with no prior setup, because the very first thing a new user would
# otherwise have to do to install our own reference plugin is add a marketplace
# by hand — the gap this verb exists to close, reintroduced one level up.
#
# Unlike the bundled dir it replaces, this needs the network ONCE (the clone).
# It is best-effort by design: every failure path returns 0 and leaves the
# marketplace unregistered, so an offline box gets `plugin ls` with no
# marketplace rather than a plugin verb that dies. `plugin add`'s not-found
# message names the registry, so the recovery is one documented command.
_plugin_register_registry() {
  local name; name=$(_plugin_registry_name)
  jq -e --arg n "$name" 'has($n)' "$(_plugin_mkt_json)" >/dev/null 2>&1 && return 0
  local src; src=$(_plugin_registry_source)
  local dest; dest="$(_plugin_mkt_dir)/$name"
  rm -rf "$dest"
  if [[ -d "$src" ]]; then
    cp -a "$src" "$dest" 2>/dev/null || { rm -rf "$dest"; return 0; }
  else
    command -v git >/dev/null 2>&1 || return 0
    local url="$src" ref=""
    case "$src" in
      *://*|*@*:*) : ;;
      */*) ref="${src##*@}"; [[ "$ref" == "$src" ]] && ref="" || src="${src%@*}"
           url="https://github.com/${src}.git" ;;
      *)   return 0 ;;
    esac
    if [[ -n "$ref" ]]; then
      timeout 30 env -u SUDO_UID git clone --quiet --depth 1 --branch "$ref" "$url" "$dest" 2>/dev/null \
        || { rm -rf "$dest"; return 0; }
    else
      timeout 30 env -u SUDO_UID git clone --quiet --depth 1 "$url" "$dest" 2>/dev/null \
        || { rm -rf "$dest"; return 0; }
    fi
  fi
  _plugin_mkt_close "$dest"
  # A registry clone with no manifest is not a registry — leave it unregistered
  # rather than record a marketplace whose every resolve then fails.
  [[ -f "$dest/.claude-plugin/marketplace.json" ]] || { rm -rf "$dest"; return 0; }
  local tmp; tmp=$(mktemp)
  jq --arg n "$name" --arg s "$(_plugin_registry_source)" --arg t "$(date -u +%FT%TZ)" \
     '.[$n] = {source:$s, kind:"git", ref:"", added_at:$t, registry:true}' \
     "$(_plugin_mkt_json)" > "$tmp" && _plugin_publish_json "$tmp" "$(_plugin_mkt_json)"
  # Explicit, because this function's last command is a CONDITIONAL and would
  # otherwise supply its exit status: every caller is `_plugin_ensure_store`,
  # which runs under errexit, so a failed jq here would take the whole verb down
  # with no message rather than leaving the registry unregistered. Registering
  # is best-effort by design — every early `return 0` above says so — and the
  # last line must agree with them.
  return 0
}

# A box that updated ACROSS DIVE-4202 keeps the marketplace that release stopped
# writing, and nothing has ever taken it away.
#
# DIVE-4202 deleted `_plugin_register_bundled`, so a NEW box has exactly one
# source for `voice` and `browser`. A box that already carried the `5dive` entry
# (`kind:local`, `bundled:true`, rooted at `/usr/local/lib/5dive/plugins`) keeps
# it forever: removing a function stops it WRITING, it does not unwrite what it
# already wrote. The resolver below then does the right thing with the wrong
# world — `_plugin_split_ref` finds the name in TWO marketplaces and refuses,
# exit 5 — so the documented `sudo 5dive plugin add voice` and the install
# contract's own T1b line are red on every updated box while a fresh docker
# install stays green, which is why no test saw it (DIVE-4347, then DIVE-4454
# measured it again on poke-two and exact-swallow at 0.36.0).
#
# RETIRING the entry is the honest fix rather than tie-breaking the registry
# over it. The second source is the residue of code that no longer exists, and
# its copies are the STALE ones — `browser@5dive` is 1.0.0 with no `serve` —
# so a tie-break would leave the trap armed for anyone who follows the error's
# own `name one: browser@5dive` hint, which is the worse bug DIVE-4347 measured.
#
# THREE GUARDS, and each is a case this must not fire on:
#   1. Only an entry the DELETED code wrote: `bundled:true` AND `kind:"local"`.
#      Nothing else in this tree writes that flag — `marketplace add` does not —
#      so a local marketplace a user added by hand, even at the same path, is
#      theirs and stays.
#   2. Only once the REGISTRY is registered. The clone is best-effort and never
#      lands on an offline box; pruning there would take away the only source a
#      name has instead of an ambiguity. One marketplace is not this bug.
#   3. Never while a plugin is still INSTALLED from it — the refusal
#      `_plugin_mkt_remove` already makes for a user asking, made here for us
#      asking. It warns rather than staying silent, because the box then still
#      has the ambiguity and the operator is the one who can end it.
#
# Only our own copy under the store is deleted. The orphan payload at
# /usr/local/lib/5dive/plugins is inert the moment it is unregistered (nothing
# resolves it — `_plugin_bundled_dir` went with DIVE-4202), and a root `rm -rf`
# of a path OUTSIDE `STATE_DIR`, read out of a JSON file, on a code path every
# plugin verb runs, is not a trade this fix needs to make. It is install.sh's
# to sweep.
_plugin_retire_stale_bundled() {
  local mkts inst; mkts="$(_plugin_mkt_json)"; inst="$(_plugin_installed_json)"
  jq -e --arg n "$(_plugin_registry_name)" 'has($n)' "$mkts" >/dev/null 2>&1 || return 0
  local stale; stale=$(jq -r 'to_entries[]
      | select((.value.bundled == true) and (.value.kind == "local")) | .key' \
    "$mkts" 2>/dev/null) || return 0
  [[ -n "$stale" ]] || return 0

  local name still tmp
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    # The name keys a directory we are about to rm -rf. It was validated when it
    # was written; validate it again where it becomes a path, because the file
    # it came from is on the box rather than in this repo.
    _plugin_valid_mkt_name "$name" || continue
    still=$(jq -r --arg m "$name" '[to_entries[]
        | select(.value.marketplace == $m) | .key] | join(", ")' "$inst" 2>/dev/null) || still=""
    if [[ -n "$still" ]]; then
      warn "marketplace '$name' is the retired bundled one and something still comes from it: $still — leaving it registered, so a bare plugin name stays ambiguous here. Reinstall those from $(_plugin_registry_name) (5dive plugin remove <name>, then 5dive plugin add <name>) and it retires itself."
      continue
    fi
    rm -rf "$(_plugin_mkt_dir)/${name:?}"
    tmp=$(mktemp)
    if jq --arg n "$name" 'del(.[$n])' "$mkts" > "$tmp"; then
      _plugin_publish_json "$tmp" "$mkts" || rm -f "$tmp"
    else
      rm -f "$tmp"
    fi
  done <<<"$stale"
  # Explicit for the same reason `_plugin_register_registry`'s is: the last
  # command above is a conditional inside a loop, every caller is
  # `_plugin_ensure_store`, and that runs under errexit. Retiring is
  # best-effort — a box that keeps the stale entry has the bug it had before,
  # which is strictly better than a plugin verb that dies with no message.
  return 0
}

_plugin_ensure_store() {
  require_root
  mkdir -p "$(_plugin_mkt_dir)" "$(_plugin_cache_dir)" "$(_plugin_enabled_dir)"
  # DIVE-4035: the store is written by root and READ by whoever types a plugin
  # verb, so its traversal has to survive a tight umask on the installing shell.
  chmod 755 "$(_plugin_root)" "$(_plugin_mkt_dir)" "$(_plugin_cache_dir)" "$(_plugin_enabled_dir)" 2>/dev/null || true
  [[ -f "$(_plugin_mkt_json)" ]]       || echo '{}' > "$(_plugin_mkt_json)"
  [[ -f "$(_plugin_installed_json)" ]] || echo '{}' > "$(_plugin_installed_json)"
  chmod 644 "$(_plugin_mkt_json)" "$(_plugin_installed_json)" 2>/dev/null || true
  _plugin_register_registry
  # AFTER the registry, never before: the retirement below is guarded on the
  # registry being present, and on a box seeing this release first it is this
  # call that makes it present.
  _plugin_retire_stale_bundled
}

# A marketplace name keys a directory and a config stanza, so it is constrained
# for the same reason a plugin name is: it becomes a path.
_plugin_valid_mkt_name() { [[ "$1" =~ ^[a-z0-9][a-z0-9._-]{0,63}$ ]]; }

# Derive a default name from the source, so `marketplace add ./plugins` does not
# demand a --as= for the common case.
_plugin_mkt_default_name() {
  local src="$1" n
  case "$src" in
    *://*|*@*:*) n="${src##*/}"; n="${n%.git}" ;;
    */*)         [[ -d "$src" ]] && n=$(basename "$(cd "$src" && pwd)") || { n="${src##*/}"; n="${n%.git}"; } ;;
    *)           n=$(basename "$src") ;;
  esac
  printf '%s' "$n" | tr '[:upper:]' '[:lower:]'
}

cmd_plugin_marketplace() {
  local sub="${1:-list}"; [[ $# -gt 0 ]] && shift
  case "$sub" in
    add)     _plugin_mkt_add "$@" ;;
    ls|list) _plugin_mkt_list "$@" ;;
    upgrade|update) _plugin_mkt_upgrade "$@" ;;
    rm|remove|delete) _plugin_mkt_remove "$@" ;;
    -h|--help) _plugin_usage ;;
    *) fail "$E_USAGE" "unknown: plugin marketplace $sub (add|list|upgrade|remove)" ;;
  esac
}

# <folder> -> its full path, links kept as the caller wrote them.
_plugin_folder_path() { realpath -s -- "$1" 2>/dev/null || printf '%s' "$1"; }

# The copy keeps the folder's own modes, so a file only its owner can open is closed
# to the agents in the copy too. Said, because the plugin then fails for them.
_plugin_folder_closed_note() {  # <folder> <copy>
  [[ -z "$(find "$2" ! -type l ! -perm -o=r -print -quit 2>/dev/null)" ]] \
    || warn "some files in $1 are open to their owner only, and the agents cannot read them in the copy either. If the plugin needs them: chmod -R a+rX $1, then 5dive plugin marketplace upgrade"
}

_plugin_mkt_add() {
  local src="" name="" require_index=0 a
  for a in "$@"; do
    case "$a" in
      --as=*) name="${a#--as=}" ;;
      --require-index) require_index=1 ;; # internal: one-step foreign install
      --*)    fail "$E_USAGE" "unknown flag: $a" ;;
      *)      [[ -z "$src" ]] && src="$a" || fail "$E_USAGE" "one source at a time" ;;
    esac
  done
  [[ -n "$src" ]] || fail "$E_USAGE" "usage: 5dive plugin marketplace add <local-path|owner/repo[@ref]|git-url> [--as=<name>]"
  # Every way to a new source ends here, `plugin add <owner>/<repo>` too (DIVE-11640).
  _host_source_rule_check "Adding a plugin source"
  _plugin_ensure_store

  [[ -n "$name" ]] || name=$(_plugin_mkt_default_name "$src")
  _plugin_valid_mkt_name "$name" || fail "$E_VALIDATION" "marketplace name '$name' must be lowercase kebab/dot/underscore"

  local dest; dest="$(_plugin_mkt_dir)/$name"
  [[ -e "$dest" ]] && fail "$E_CONFLICT" "marketplace '$name' already exists — 'plugin marketplace upgrade $name' to refresh it, or --as=<other-name>"

  local kind ref="" by rc=0
  by=$(_sudo_caller) || by=root
  if [[ -d "$src" ]]; then
    kind="local"
    # On record as a full path: a refresh starts from another folder.
    src=$(_plugin_folder_path "$src")
    # A local source is COPIED, not symlinked, for the same reason §3 says an
    # install is a copy: a symlinked source mutates under an installed plugin,
    # so what was consented to at install time is not what runs afterwards.
    _PL_READER=""; [[ "$by" == root ]] || _plugin_private_source_ok "$src" || _PL_READER="$by"
    _plugin_folder_read "$src" "$dest" "$_PL_READER" || rc=$?
    (( rc != 2 )) || fail "$E_VALIDATION" "$src holds something that is not a file, a folder or a link. Nothing was added."
    if (( rc != 0 )); then
      [[ -z "$_PL_READER" ]] || fail "$E_PERMISSION" "could not read all of $src as $_PL_READER. 5dive reads a folder you name with your own access. Nothing was added."
      fail "$E_GENERIC" "could not copy $src"
    fi
    _plugin_folder_closed_note "$src" "$dest"
  else
    kind="git"
    local url="$src"
    case "$src" in
      *://*|*@*:*) : ;;
      */*) ref="${src##*@}"; [[ "$ref" == "$src" ]] && ref="" || src="${src%@*}"
           url="https://github.com/${src}.git" ;;
      *)   fail "$E_VALIDATION" "'$src' is not a local path, an owner/repo, or a git URL" ;;
    esac
    command -v git >/dev/null 2>&1 || fail "$E_NOT_INSTALLED" "git is required to add a remote marketplace"
    # git runs as root, so for an account it is only for another machine. A repository
    # on this server is given as a folder, which that account reads itself.
    local from=.
    if [[ "$by" != root ]]; then
      _plugin_git_is_remote "$url" \
        || fail "$E_VALIDATION" "'$url' is not an address on another machine. For a repository on this server give its folder: 5dive plugin marketplace add /path/to/folder"
      from=/
    fi
    if [[ -n "$ref" ]]; then
      ( cd "$from" && git clone --quiet --depth 1 --branch "$ref" "$url" "$dest" ) 2>/dev/null \
        || fail "$E_GENERIC" "could not clone $url at ref '$ref'"
    else
      ( cd "$from" && git clone --quiet --depth 1 "$url" "$dest" ) 2>/dev/null \
        || fail "$E_GENERIC" "could not clone $url"
    fi
  fi

  _plugin_mkt_close "$dest"

  # The ordinary marketplace verb intentionally accepts an unindexed local
  # directory and discovers plugin manifests below it.  The one-step FOREIGN
  # form cannot: its selection rules come from the repository's declared index,
  # and silently walking directories would install code the publisher did not
  # list. Validate before recording the marketplace so a refusal leaves no
  # half-registered source behind.
  if (( require_index )) && [[ ! -f "$dest/.claude-plugin/marketplace.json" ]]; then
    rm -rf "$dest"
    fail "$E_VALIDATION" "$src has no .claude-plugin/marketplace.json — a one-step repository install requires that file"
  fi

  local tmp; tmp=$(mktemp)
  jq --arg n "$name" --arg s "$src" --arg k "$kind" --arg r "$ref" --arg t "$(date -u +%FT%TZ)" --arg by "$by" \
     '.[$n] = {source:$s, kind:$k, ref:$r, added_at:$t, added_by:$by}' "$(_plugin_mkt_json)" > "$tmp" \
     && _plugin_publish_json "$tmp" "$(_plugin_mkt_json)"

  local n; n=$(_plugin_mkt_plugins "$name" | jq 'length' 2>/dev/null || echo 0)
  ok "marketplace '$name' added ($kind) — $n plugin(s) available" \
     '{marketplace:$n, kind:$k, plugins:$c}' --arg n "$name" --arg k "$kind" --argjson c "${n:-0}"
}

# The plugin list a marketplace offers. Reads `.claude-plugin/marketplace.json`
# when present (the format 5dive-plugins already publishes), and otherwise falls
# back to walking plugins/*/ — a plain directory of plugins is a legitimate
# local marketplace and demanding an index file for `marketplace add ./plugins`
# would make the local path the awkward case rather than the easy one.
_plugin_mkt_plugins() {
  local mkt="$1" dir; dir="$(_plugin_mkt_dir)/$mkt"
  [[ -d "$dir" ]] || return 1
  local idx
  for idx in "$dir/.claude-plugin/marketplace.json" "$dir/.5dive-plugin/marketplace.json" "$dir/marketplace.json"; do
    [[ -f "$idx" ]] || continue
    jq -c '[.plugins[]? | {name, description, source}]' "$idx" 2>/dev/null && return 0
  done
  local out="[]" d n
  for d in "$dir"/plugins/*/ "$dir"/*/; do
    [[ -d "$d" ]] || continue
    _plugin_manifest_path "${d%/}" >/dev/null 2>&1 || continue
    n=$(basename "${d%/}")
    out=$(jq -c --arg n "$n" --arg s "./$(realpath --relative-to="$dir" "${d%/}")" \
          '. + [{name:$n, description:"", source:$s}]' <<<"$out")
  done
  printf '%s\n' "$out"
}

# <dir> <path> -> rc 0 iff <path>, with every link and `..` followed, is in <dir>.
_plugin_inside() {
  local d p
  d=$(realpath -e -- "$1" 2>/dev/null) && p=$(realpath -e -- "$2" 2>/dev/null) || return 1
  [[ "$p" == "$d" || "$p" == "$d"/* ]]
}

# Resolve a plugin name to its directory inside a marketplace, never outside it: the
# name and the path both come from the source.
_plugin_source_dir() {
  local mkt="$1" plugin="$2" dir; dir="$(_plugin_mkt_dir)/$mkt"
  local src; src=$(_plugin_mkt_plugins "$mkt" 2>/dev/null \
    | jq -r --arg p "$plugin" '.[] | select(.name==$p) | .source // ""' | head -1)
  if [[ -n "$src" && "$src" != "null" ]]; then
    local p="$dir/${src#./}"
    [[ -d "$p" ]] && _plugin_inside "$dir" "$p" && { echo "$p"; return 0; }
  fi
  [[ -d "$dir/plugins/$plugin" ]] && _plugin_inside "$dir" "$dir/plugins/$plugin" && { echo "$dir/plugins/$plugin"; return 0; }
  [[ -d "$dir/$plugin" ]] && _plugin_inside "$dir" "$dir/$plugin" && { echo "$dir/$plugin"; return 0; }
  return 1
}

_plugin_mkt_list() {
  _plugin_ensure_store
  local j; j=$(cat "$(_plugin_mkt_json)")
  if (( JSON_MODE )); then ok "" '$m' --argjson m "$j"; return; fi
  if [[ "$j" == "{}" ]]; then
    echo "No plugin marketplaces registered."
    echo "Add one:  5dive plugin marketplace add <local-path|owner/repo|git-url>"
    return
  fi
  { printf 'NAME\tKIND\tPLUGINS\tSOURCE\n'
    local n
    while IFS= read -r n; do
      printf '%s\t%s\t%s\t%s\n' "$n" \
        "$(jq -r --arg n "$n" '.[$n].kind' <<<"$j")" \
        "$(_plugin_mkt_plugins "$n" 2>/dev/null | jq 'length' 2>/dev/null || echo '?')" \
        "$(jq -r --arg n "$n" '.[$n].source' <<<"$j")"
    done < <(jq -r 'keys[]' <<<"$j")
  } | column -t -s $'\t' | sed 's/^/  /'
}

# _plugin_mkt_refresh_one <name> [<marketplaces-json>] [<named>] — re-read ONE source
# into its materialised dir. rc 0 when it was refreshed. Shared by
# `marketplace upgrade` and the self-update pass (DIVE-6618), so both read a
# source the same way.
# <named> is 1 when a person asked for this one by its name.
_plugin_mkt_refresh_one() {
  local n="$1" j="${2:-}" named="${3:-}" kind src dir rec rc=0
  [[ -n "$j" ]] || j=$(cat "$(_plugin_mkt_json)")
  kind=$(jq -r --arg n "$n" '.[$n].kind // ""' <<<"$j")
  src=$(jq -r --arg n "$n" '.[$n].source // ""' <<<"$j")
  dir="$(_plugin_mkt_dir)/$n"
  rec=$(jq -c --arg n "$n" '.[$n] // {}' <<<"$j")
  if [[ "$kind" == "git" ]]; then
    _plugin_mkt_fetch_ok "$rec" "$named" \
      || { warn "'$n' was not read again: $src is on this server. Add it as a folder instead: 5dive plugin marketplace add /path/to/folder"; return 1; }
    if _plugin_mkt_fetch "$dir" 2>/dev/null \
       && ( umask 022
            git -c core.hooksPath=/dev/null -c core.fsmonitor=false \
              -C "$dir" reset --quiet --hard FETCH_HEAD ) 2>/dev/null; then
      _plugin_links_close "$dir"
      step "refreshed $n"; return 0
    fi
    warn "could not refresh '$n' from $src"; return 1
  fi
  if [[ -d "$src" ]]; then
    _plugin_mkt_reader "$rec" "$named" \
      || { warn "'$n' was not read again: nobody is on record as the one who added $src. From the account it belongs to: sudo 5dive plugin marketplace upgrade $n"; return 1; }
    _plugin_folder_read "$src" "$dir" "$_PL_READER" || rc=$?
    (( rc == 0 )) || { warn "could not read all of $src${_PL_READER:+ as $_PL_READER}; '$n' stays as it was"; return 1; }
    _plugin_mkt_adopt "$n" "$rec"
    step "refreshed $n"; return 0
  fi
  warn "local source $src for '$n' no longer exists"; return 1
}

# <record> [<named>] -> rc 0 iff root may fetch this git source: it is on another
# machine, or it is one root reads on this one.
_plugin_mkt_fetch_ok() {
  _plugin_git_is_remote "$(jq -r '.source // ""' <<<"$1")" && return 0
  _plugin_mkt_reader "$1" "${2:-}" && [[ -z "$_PL_READER" ]]
}

# <name> <record> — a source added before `added_by` was kept gets the account that has
# just read it, so the next refresh needs nobody there.
_plugin_mkt_adopt() {
  [[ -n "$_PL_READER" && "$(jq -r '.added_by // ""' <<<"$2")" != "$_PL_READER" ]] || return 0
  local tmp; tmp=$(mktemp)
  jq --arg n "$1" --arg by "$_PL_READER" '.[$n].added_by = $by' "$(_plugin_mkt_json)" >"$tmp" \
    && _plugin_publish_json "$tmp" "$(_plugin_mkt_json)" || rm -f "$tmp"
}

_plugin_mkt_upgrade() {
  _plugin_ensure_store
  local want="${1:-}" j; j=$(cat "$(_plugin_mkt_json)")
  local names
  if [[ -n "$want" ]]; then
    jq -e --arg n "$want" 'has($n)' <<<"$j" >/dev/null || fail "$E_NOT_FOUND" "no marketplace '$want'"
    names="$want"
  else
    names=$(jq -r 'keys[]' <<<"$j")
  fi
  local n done_n=0
  for n in $names; do
    _plugin_mkt_refresh_one "$n" "$j" "${want:+1}" && done_n=$((done_n+1))
  done
  # Refreshing a SOURCE installs nothing. Saying so is the difference between a
  # user who runs `plugin upgrade` next and one who wonders why nothing changed.
  ok "$done_n marketplace(s) refreshed — installed plugins are unchanged until 'plugin upgrade'" \
     '{refreshed:$n}' --argjson n "$done_n"
}

_plugin_mkt_remove() {
  local name="${1:-}"
  [[ -n "$name" ]] || fail "$E_USAGE" "usage: 5dive plugin marketplace remove <name>"
  _plugin_ensure_store
  jq -e --arg n "$name" 'has($n)' "$(_plugin_mkt_json)" >/dev/null \
    || fail "$E_NOT_FOUND" "no marketplace '$name'"

  _plugin_lock
  # Refuse while something installed still came from here. Removing the source
  # of an installed plugin would leave an entry whose origin cannot be resolved,
  # which breaks `upgrade` later with an error that points at the wrong thing.
  local still; still=$(jq -r --arg m "$name" '[to_entries[] | select(.value.marketplace==$m) | .key] | join(", ")' "$(_plugin_installed_json)")
  [[ -z "$still" ]] || fail "$E_CONFLICT" "still installed from '$name': $still — remove those first"

  # A copy an unfinished add left behind goes with its source: the name can be
  # used again for another one.
  _plugin_valid_mkt_name "$name" || fail "$E_VALIDATION" "'$name' is not a marketplace name"
  _plugin_cache_clear "$name"
  rm -rf "$(_plugin_mkt_dir)/$name"
  local tmp; tmp=$(mktemp)
  jq --arg n "$name" 'del(.[$n])' "$(_plugin_mkt_json)" > "$tmp" && _plugin_publish_json "$tmp" "$(_plugin_mkt_json)"
  _plugin_unlock
  ok "marketplace '$name' removed" '{marketplace:$n}' --arg n "$name"
}

# ---- install / list / remove / upgrade -------------------------------------

# Resolve "<plugin>[@<marketplace>]" into _PL_PLUGIN / _PL_MKT.
#
# It sets GLOBALS and is called in the CURRENT shell rather than echoing a pair
# into `read` from a process substitution. That is not style: `fail` inside
# `$( )` or `< <( )` kills only the SUBSHELL, so a refusal there prints its
# message, exits nothing, and leaves the caller running on with empty variables —
# a validation that reads as passing. (Same class as the errexit-in-a-subshell
# trap in my notes: the dangerous half is the one that under-reds.)
#
# With no @, the marketplace is resolved by searching the registered ones.
# Ambiguity is an ERROR, never a first-match: two marketplaces can both offer
# `telegram`, and silently picking one is how a user installs the other one.
_plugin_split_ref() {
  local ref="$1" plugin mkt
  if [[ "$ref" == *@* ]]; then
    plugin="${ref%@*}"; mkt="${ref##*@}"
  else
    plugin="$ref"; mkt=""
  fi
  [[ -n "$plugin" ]] || fail "$E_USAGE" "empty plugin name"
  if [[ -z "$mkt" ]]; then
    local found=() m
    while IFS= read -r m; do
      [[ -z "$m" ]] && continue
      _plugin_source_dir "$m" "$plugin" >/dev/null 2>&1 && found+=("$m")
    done < <(jq -r 'keys[]' "$(_plugin_mkt_json)" 2>/dev/null)
    if (( ${#found[@]} == 0 )); then
      fail "$E_NOT_FOUND" "no plugin '$plugin' in any registered marketplace. Registered: $(jq -r 'if (keys | length) == 0 then "(none)" else (keys | join(", ")) end' "$(_plugin_mkt_json)" 2>/dev/null). Every 5dive plugin is published to the registry — add it first: 5dive plugin marketplace add $(gh_org)/5dive-plugins"
    elif (( ${#found[@]} > 1 )); then
      fail "$E_CONFLICT" "'$plugin' exists in ${#found[@]} marketplaces (${found[*]}) — name one: ${plugin}@${found[0]}"
    fi
    mkt="${found[0]}"
  fi
  _PL_PLUGIN="$plugin"; _PL_MKT="$mkt"
}

# The installed key for a bare name, same anti-first-match rule. Sets _PL_KEY.
_plugin_resolve_installed_key() {
  local ref="$1" j="$2"
  if [[ "$ref" == *@* ]]; then
    jq -e --arg k "$ref" 'has($k)' <<<"$j" >/dev/null \
      || fail "$E_NOT_FOUND" "'$ref' is not installed (see: 5dive plugin list)"
    _PL_KEY="$ref"; return 0
  fi
  local -a m=(); local line
  while IFS= read -r line; do [[ -n "$line" ]] && m+=("$line"); done \
    < <(jq -r --arg p "$ref" 'to_entries[] | select(.value.plugin==$p) | .key' <<<"$j")
  if (( ${#m[@]} == 0 )); then
    fail "$E_NOT_FOUND" "'$ref' is not installed (see: 5dive plugin list)"
  elif (( ${#m[@]} > 1 )); then
    fail "$E_CONFLICT" "'$ref' is installed from ${#m[@]} marketplaces (${m[*]}) — name one"
  fi
  _PL_KEY="${m[0]}"
}

# Parse the one-step source forms into globals.  Existing plugin@marketplace
# refs never reach this helper, so their meaning is unchanged.
_plugin_foreign_parse() {  # <source-ref>
  local ref="$1" stem="$1" suffix=""
  local -a part=()
  _PL_FOREIGN_SOURCE=""; _PL_FOREIGN_PLUGIN=""; _PL_FOREIGN_MKT=""

  if [[ -d "$ref" || "$ref" == *://* || "$ref" == git@*:* ]]; then
    _PL_FOREIGN_SOURCE="$ref"
    [[ ! -d "$ref" ]] || _PL_FOREIGN_SOURCE=$(_plugin_folder_path "$ref")
    _PL_FOREIGN_MKT=$(_plugin_mkt_default_name "$ref")
    return 0
  fi

  # owner/repo@ref remains a marketplace source. The @ syntax is ambiguous
  # only for a slash-free plugin@marketplace ref, which the caller excludes.
  if [[ "$stem" == *@* ]]; then suffix="@${stem##*@}"; stem="${stem%@*}"; fi
  IFS=/ read -r -a part <<<"$stem"
  (( ${#part[@]} == 2 || ${#part[@]} == 3 )) \
    || fail "$E_VALIDATION" "'$ref' must be <owner>/<repo>, <owner>/<repo>/<plugin>, or a git URL"
  [[ "${part[0]}" =~ ^[A-Za-z0-9._-]+$ && "${part[1]}" =~ ^[A-Za-z0-9._-]+$ ]] \
    || fail "$E_VALIDATION" "'$ref' has an invalid GitHub owner or repository name"
  _PL_FOREIGN_SOURCE="${part[0]}/${part[1]}${suffix}"
  _PL_FOREIGN_PLUGIN="${part[2]:-}"
  _PL_FOREIGN_MKT=$(printf '%s' "${part[1]}" | tr '[:upper:]' '[:lower:]')
}

_plugin_sources_equivalent() {  # <registered> <requested>
  local a="$1" b="$2" _pl_side v
  for _pl_side in a b; do
    v="${!_pl_side}"
    v="${v#https://github.com/}"; v="${v#http://github.com/}"
    v="${v#git@github.com:}"; v="${v%/}"; v="${v%.git}"
    printf -v "$_pl_side" '%s' "$v"
  done
  [[ "$a" == "$b" ]]
}

_plugin_add_foreign() {  # <source-ref> <as-name> <assume-yes> [<official-only>]
  local ref="$1" as_name="$2" assume_yes="$3" official_only="${4:-0}"
  _plugin_foreign_parse "$ref"
  local source="$_PL_FOREIGN_SOURCE" wanted="$_PL_FOREIGN_PLUGIN"
  local mkt="${as_name:-$_PL_FOREIGN_MKT}"
  _plugin_valid_mkt_name "$mkt" \
    || fail "$E_VALIDATION" "marketplace name '$mkt' must be lowercase kebab/dot/underscore"

  _plugin_ensure_store
  if jq -e --arg n "$mkt" 'has($n)' "$(_plugin_mkt_json)" >/dev/null 2>&1; then
    local registered
    registered=$(jq -r --arg n "$mkt" '.[$n].source // ""' "$(_plugin_mkt_json)")
    _plugin_sources_equivalent "$registered" "$source" \
      || fail "$E_CONFLICT" "marketplace '$mkt' is already registered from $registered, not $source — choose another name with --as="
  else
    # Suppress the intermediate success envelope: one CLI invocation has one
    # result, especially under --json. Errors remain on stderr.
    _plugin_mkt_add "$source" --as="$mkt" --require-index >/dev/null
    # DIVE-5308: this call registered the marketplace, so a refusal from here
    # on must take it back. Every refusal below — and the verb-claim, trust and
    # consent refusals inside cmd_plugin_add — is a `fail`, i.e. an `exit`, so
    # the rest runs in a subshell and the parent undoes the registration on any
    # non-zero. Checking first is not an option: the plugin list and its verbs
    # are in the index, which exists only after the clone. A marketplace that
    # was already registered is the operator's and is never removed here.
    local rc=0
    ( _plugin_add_foreign_install "$source" "$mkt" "$wanted" "$assume_yes" "$official_only" ) || rc=$?
    if (( rc != 0 )); then
      _plugin_mkt_remove "$mkt" >/dev/null 2>&1 \
        || warn "the refused add registered marketplace '$mkt' and could not remove it — remove it by hand: 5dive plugin marketplace remove $mkt"
      exit "$rc"
    fi
    return 0
  fi
  _plugin_add_foreign_install "$source" "$mkt" "$wanted" "$assume_yes" "$official_only"
}

_plugin_add_foreign_install() {  # <source> <marketplace> <wanted-plugin> <assume-yes> <official-only>
  local source="$1" mkt="$2" wanted="$3" assume_yes="$4" official_only="$5"
  local idx
  idx="$(_plugin_mkt_dir)/$mkt/.claude-plugin/marketplace.json"
  [[ -f "$idx" ]] \
    || fail "$E_VALIDATION" "$source has no .claude-plugin/marketplace.json — a one-step repository install requires that file"
  jq -e '.plugins | type=="array"' "$idx" >/dev/null 2>&1 \
    || fail "$E_VALIDATION" "$idx does not contain a plugins array"

  local -a names=()
  mapfile -t names < <(jq -r '.plugins[]?.name // empty' "$idx")
  (( ${#names[@]} > 0 )) || fail "$E_NOT_FOUND" "$idx lists no plugins"

  if [[ -n "$wanted" ]]; then
    jq -e --arg p "$wanted" 'any(.plugins[]?; .name==$p)' "$idx" >/dev/null 2>&1 \
      || fail "$E_NOT_FOUND" "no plugin '$wanted' in $source; available: ${names[*]}"
  elif (( ${#names[@]} == 1 )); then
    wanted="${names[0]}"
  elif jq -e --arg p "$_PL_FOREIGN_MKT" 'any(.plugins[]?; .name==$p)' "$idx" >/dev/null 2>&1; then
    wanted="$_PL_FOREIGN_MKT"
  else
    fail "$E_USAGE" "$source offers multiple plugins: ${names[*]}. Choose one: 5dive plugin add <owner>/<repo>/<plugin>"
  fi

  local -a install_args=("${wanted}@${mkt}")
  (( assume_yes )) && install_args+=(--yes)
  (( official_only )) && install_args+=(--official-only)
  # Re-enter the canonical installer. This is load-bearing: the foreign path
  # gets the exact same trust gate and DIVE-995 consent disclosure as the
  # long-standing plugin@marketplace form, with no second copy to drift.
  cmd_plugin_add "${install_args[@]}"
}

# DIVE-4751 — what `add` copies is the plugin's FILES; its node packages are not
# among them, and on this fleet nothing installs them at add time.
#
# The browser plugin's executor resolves a pinned `playwright-core` from the
# plugin's OWN node_modules and nowhere else. `plugin add` materialises the tree
# and enables it; the packages arrive only when 5dive-api's nightly browser-stack
# converge runs. So a customer who followed the published migrate text
# (`plugin remove browser@5dive-plugins`, then `plugin add 5dive-ai/5dive-browser`)
# had `5dive browser run` REFUSE on that box for up to ~24h, and `add` said
# nothing — measured 2026-09-21 05:57Z on exact-swallow, 30 min after the swap,
# where `5dive-browser-stack-install --check` read DEGRADED and a hand-run
# converge fixed it in one command.
#
# It PRINTS. That is the same door as `fivedive.setup` above and it is shut for
# the same reason, only wider: `npm install` fetches publisher-chosen packages
# from a registry as root, and it would run BEFORE the user had seen what they
# installed. The manifest `command` door was deferred on 2026-09-07; this one is
# not the place to re-open it. So `add` names the exact line and a human runs it.
#
# The line names the ENABLED path, not the version-keyed cache dir, because that
# is the path the converge and browser-stack.sh's own DEGRADED report already
# name — two messages about one box must not disagree about where it goes.
_plugin_node_deps_missing() {  # <dir> -> the declared dependencies that are absent
  local d="${1:-}" deps n
  [[ -f "$d/package.json" ]] || return 0
  deps=$(jq -r '(.dependencies // {}) | keys[]' "$d/package.json" 2>/dev/null) || return 0
  [[ -n "$deps" ]] || return 0
  while IFS= read -r n; do
    [[ -z "$n" ]] && continue
    [[ -f "$d/node_modules/$n/package.json" ]] || printf '%s\n' "$n"
  done <<<"$deps"
  return 0
}

# DIVE-6112: a plugin whose manifest declares a host setup step installs its
# packages THERE (browser: `sudo 5dive browser setup` puts Node 22 and the pinned
# playwright-core on the box; on a fresh box the npm line would fail anyway, there
# is no npm yet). So that step is the one next step. On `add` it was printed just
# above and this stays quiet; on a re-add or an upgrade (which wiped the packages)
# this names that step instead of npm.
_plugin_node_deps_notice() {  # <key> <dir> [<setup-command> [shown]]
  local key="${1:-}" d="${2:-}" setup_cmd="${3:-}" shown="${4:-}" missing list
  missing=$(_plugin_node_deps_missing "$d")
  [[ -n "$missing" ]] || return 0
  list=$(tr '\n' ' ' <<<"$missing"); list="${list% }"
  if [[ -n "$setup_cmd" ]]; then
    [[ -n "$shown" ]] && return 0
    echo >&2
    echo "  $key's packages are not on this box yet ($list). Its setup step installs them: $setup_cmd" >&2
    return 0
  fi
  echo >&2
  echo "  $key declares node packages that are NOT installed on this box: $list" >&2
  echo "  Installing a plugin copies its files; it does not fetch its packages, so" >&2
  echo "  anything in $key that needs them refuses until they are there." >&2
  echo "  Run this now (5dive does not run it for you — it fetches code from a registry):" >&2
  echo "    sudo npm install --prefix $(_plugin_enabled_dir)/$key --omit=dev --ignore-scripts" >&2
  return 0
}

# <plugin> -> the repo a bare `plugin add <plugin>` installs from, or nothing.
_plugin_bare_add_repo() {
  local p
  for p in ${FIVEDIVE_BARE_ADD_REPO:-}; do
    [[ "${p%%:*}" == "$1" ]] && { printf '%s\n' "${p#*:}"; return 0; }
  done
  return 0
}

cmd_plugin_add() {
  local ref="" as_name="" assume_yes=0 official_only=0 a
  for a in "$@"; do
    case "$a" in
      --yes|-y) assume_yes=1 ;;
      # DIVE-4955: what the dashboard's one-click passes. That page shows no
      # consent screen, so it must not be able to install anything the consent
      # screen exists to warn about.
      --official-only) official_only=1 ;;
      --wait)   local -x FIVEDIVE_PLUGIN_SEATS_WAIT=1 ;;
      --as=*)   as_name="${a#--as=}" ;;
      -h|--help) _plugin_usage; return 0 ;;
      --*)      fail "$E_USAGE" "unknown flag: $a" ;;
      *)        [[ -z "$ref" ]] && ref="$a" || fail "$E_USAGE" "one plugin at a time" ;;
    esac
  done
  [[ -n "$ref" ]] || fail "$E_USAGE" "usage: 5dive plugin add <plugin>[@<marketplace>]|<owner>/<repo>[/<plugin>] [--as=<marketplace>] [--yes] [--official-only]"

  if [[ "$ref" != *@* && "$ref" == */* ]] \
     || [[ "$ref" == */*@* ]] \
     || [[ "$ref" == *://* || "$ref" == git@*:* ]]; then
    _plugin_add_foreign "$ref" "$as_name" "$assume_yes" "$official_only"
    return
  fi
  [[ -z "$as_name" ]] || fail "$E_USAGE" "--as applies only to a repository source (<owner>/<repo> or URL)"
  _plugin_ensure_store

  # A BARE NAME FOR A PLUGIN THAT LEFT THE REGISTRY (DIVE-6241): its own repo,
  # the current release, not the registry's hand-synced mirror. Only when no
  # copy of it is installed: a box on the mirror upgrades the mirror, and the
  # move is the two commands the registry entry names.
  if [[ "$ref" != *@* ]]; then
    local _repo; _repo=$(_plugin_bare_add_repo "$ref")
    if [[ -n "$_repo" ]] && ! jq -e --arg p "$ref" 'any(.[]; .plugin == $p)' "$(_plugin_installed_json)" >/dev/null 2>&1; then
      echo "  '$ref' is published from its own repository: installing $(gh_org)/$_repo. (The copy in $(_plugin_registry_name) is kept for boxes that already run it: $ref@$(_plugin_registry_name).)" >&2
      _plugin_add_foreign "$(gh_org)/$_repo" "" "$assume_yes" "$official_only"
      return
    fi
  fi

  # BEFORE resolution, deliberately. quinn measured that on a fresh box this hint
  # never fired: `plugin add telegram` died at "no plugin telegram in any
  # registered marketplace" because the builtin branch sat behind the trust gate,
  # which sits behind manifest resolution, which needs the marketplace the user
  # has not added. The whole value of the hint is for the person who has NOT set
  # anything up, so it has to run before anything that needs setup.
  #
  # DIVE-4466: and it asks the QUALIFIED ref too. The dashboard only ever sends
  # the qualified form, so the bare-only version of this guard never fired for
  # the one caller that could reach it from a browser.
  local _bare="${ref%@*}" _refmkt=""
  [[ "$ref" == *@* ]] && _refmkt="${ref#*@}"
  if _plugin_is_builtin_channel_ref "$_bare" "$_refmkt" \
     && ! _plugin_channel_ships_verb "$_bare" "$_refmkt"; then
    _plugin_builtin_channel_refusal "$_bare"
  fi

  local plugin mkt
  _plugin_split_ref "$ref"; plugin="$_PL_PLUGIN"; mkt="$_PL_MKT"
  local srcdir; srcdir=$(_plugin_source_dir "$mkt" "$plugin") \
    || fail "$E_NOT_FOUND" "no plugin '$plugin' in marketplace '$mkt'"

  local mf; mf=$(_plugin_manifest_path "$srcdir") \
    || fail "$E_VALIDATION" "$srcdir has no plugin.json (looked in .claude-plugin/, .5dive-plugin/, .codex-plugin/)"
  local j; _plugin_validate_manifest "$srcdir" "$mf"; j="$_PL_MANIFEST"

  local version publisher review grants caps
  version=$(jq -r '.version' <<<"$j")
  publisher=$(jq -r '.fivedive.trust.publisher // .author.name // ""' <<<"$j")
  local claimed
  claimed=$(jq -r '.fivedive.trust.review // "unreviewed"' <<<"$j")
  # DIVE-4955: decided from the marketplace's recorded source, never taken from
  # the manifest. What is stored below, printed on the consent screen and read
  # back by `setup` is THIS value, not the claim.
  review=$(_plugin_effective_review "$mkt" "$claimed")
  grants=$(jq -r '(.fivedive.grants // []) | join(" ")' <<<"$j")
  caps=$(jq -r '(.fivedive.capabilities // []) | join(" ")' <<<"$j")

  local standard=0; _plugin_follows_standard "$j" && standard=1
  _plugin_trust_gate "$plugin" "$review" "$claimed" "$standard" "$official_only" "${plugin}@${mkt}"
  _plugin_core_cap_gate "${plugin}@${mkt}" "$review" "$caps"

  local key="${plugin}@${mkt}"

  # DIVE-4035, and it runs BEFORE the consent screen and before anything is
  # copied. A verb that cannot be dispatched — because it collides with a
  # builtin, because another plugin holds it, or because the plugin ships no
  # executable for it — must not reach the point where the user has agreed to
  # install it. Refusing here costs the publisher one message; refusing later
  # would leave a half-installed plugin whose verb silently does not exist,
  # which is the state this row was filed to remove.
  _plugin_verb_install_check "$srcdir" "$plugin" "$key" "$caps" "$j"

  # §1's other half (DIVE-4126). Same placement and same reason as the line
  # above: before the consent screen, before the copy.
  _plugin_grant_enforce "$plugin" "$grants"

  local dest; dest="$(_plugin_cache_dir)/$mkt/$plugin/$version"

  # §4, and this is the trap the atom
  # [[a-plugin-install-path-is-version-keyed-so-an-unbumped-merge-fetches-nothing]]
  # is about. The keyed dir already existing means the installer has nothing to
  # do — which is correct, and which is also EXACTLY how a publisher ships a fix,
  # sees "OK", and never wonders why the fix is not running. So this path is
  # loud. It is not an error (re-running add is not a mistake), it is a sentence
  # that names the cause.
  # On disk but not in the list is an add a restart cut off: copied again below.
  if [[ -d "$dest" ]] && jq -e --arg k "$key" 'has($k)' "$(_plugin_installed_json)" >/dev/null 2>&1; then
    echo "  $key is already installed at version $version — nothing was fetched." >&2
    echo "  The install path is keyed on the version, so a change that did not bump" >&2
    echo "  'version' in plugin.json cannot arrive. Bump it and run 'plugin upgrade $key'." >&2
    # DIVE-4530: ...and the per-seat half runs anyway. Nothing was fetched, but a
    # seat that missed the original walk is still missing it, and this is the
    # only verb that can put it back without deleting the enabled directory.
    _plugin_seat_reregister "$key" "$plugin" "$mkt" "$caps" "$dest"
    # DIVE-4751: nothing was fetched, but the packages can still be missing —
    # this is the branch a second `add` lands on after the first one told you.
    _plugin_node_deps_notice "$key" "$dest" "$(jq -r '.fivedive.setup.command // ""' <<<"$j")"
    ok "$key already at $version$(_plugin_seat_answer "$key")" \
       '{plugin:$p, marketplace:$m, version:$v, changed:false, agents:$s}' \
       --arg p "$plugin" --arg m "$mkt" --arg v "$version" --argjson s "$(plugin_seat_progress "$key")"
    return 0
  fi

  _plugin_consent "$plugin" "$version" "$publisher" "$review" "$grants" "$assume_yes" "$mkt"

  # §3: install is a COPY of the whole directory, node_modules and all. Not a
  # symlink into the marketplace — see _plugin_mkt_add for why.
  #
  # Not in the list: whatever is on disk under this name was never recorded, so
  # nothing says where it came from. All of it goes, every version, and the
  # source is copied again. Files and list change under one lock.
  _plugin_lock
  if ! jq -e --arg k "$key" --arg m "$mkt" '.[$k].marketplace == $m' "$(_plugin_installed_json)" >/dev/null 2>&1; then
    _plugin_cache_clear "$mkt" "$plugin"
  fi
  [[ -d "$dest" ]] || _plugin_copy_version "$srcdir" "$dest" \
    || fail "$E_GENERIC" "could not copy $srcdir to $dest"

  # §3: enable/disable is a POINTER, not a re-copy. That is what makes rollback
  # after an upgrade a flip rather than a reinstall, and it is why the old
  # version's directory is deliberately left on disk by `upgrade`.
  ln -sfn "$dest" "$(_plugin_enabled_dir)/$key"

  # §2: what gets recorded is what was DECLARED. Registration reads this record,
  # never the directory, so a surface the manifest did not name cannot be
  # activated later by something walking the files.
  _plugin_installed_update --arg k "$key" --arg p "$plugin" --arg m "$mkt" --arg v "$version" \
     --arg r "$review" --arg pub "$publisher" --arg t "$(date -u +%FT%TZ)" \
     --argjson caps "$(jq -c '(.fivedive.capabilities // [])' <<<"$j")" \
     --argjson grants "$(jq -c '(.fivedive.grants // [])' <<<"$j")" \
     --argjson verbs "$(jq -c '(.fivedive.verbs // [])' <<<"$j")" \
     --argjson setup "$(jq -c '(.fivedive.setup // null)' <<<"$j")" \
     '.[$k] = {plugin:$p, marketplace:$m, version:$v, enabled:true, review:$r,
               publisher:$pub, capabilities:$caps, grants:$grants, verbs:$verbs,
               installed_at:$t}
      | (if $setup == null then . else .[$k].setup = $setup end)'
  _plugin_unlock

  if [[ -z "$caps" ]]; then
    echo "  Note: $plugin declares no 5dive capabilities, so it registers no surfaces." >&2
    echo "  It is installed and inert (contract §2)." >&2
  fi

  # §2's live half, stated. The publisher's next question after "installed" is
  # "so what do I type", and the answer is now a fact about this box rather than
  # documentation.
  if [[ " $caps " == *" verb "* ]]; then
    local _v
    while IFS= read -r _v; do
      [[ -z "$_v" ]] && continue
      echo "  '5dive $_v' now runs this plugin ($PLUGIN_VERB_BINDIR/$_v)." >&2
    done < <(_plugin_verbs_of_manifest "$j")
  fi

  # `fivedive.setup` — a PROPOSED addendum to contract §6, and the whole of its
  # design is in one word: PRINTED. Some plugins need a host-level step the
  # installer must not take for them (voice pulls ffmpeg, a python venv and a
  # systemd unit). Without this the user is left at "installed — now what?", which
  # is the same dead end `plugin` exists to remove, one step later.
  #
  # It is NOT a post-install hook and must never become one. Executing a string
  # from a manifest at install time is arbitrary code execution chosen by the
  # publisher, which is precisely the door contract §5 keeps shut and lodar
  # deferred on 2026-09-07 — and it would be worse than the door, because it
  # would run BEFORE the user had seen what they installed. So we print it and
  # the human runs it. T9c asserts that we do not run it.
  local setup_hint setup_cmd
  setup_hint=$(jq -r '.fivedive.setup.hint // ""' <<<"$j")
  setup_cmd=$(jq -r '.fivedive.setup.command // ""' <<<"$j")
  if [[ -n "$setup_hint" || -n "$setup_cmd" ]]; then
    echo >&2
    [[ -n "$setup_hint" ]] && echo "  $setup_hint" >&2
    [[ -n "$setup_cmd"  ]] && echo "  Run it yourself when you are ready:  $setup_cmd" >&2
    # DIVE-4467: the same step, initiated by the user, without a terminal. The
    # command still comes from the manifest and is still shown first — what
    # changes is that a dashboard user can now reach it at all.
    [[ -n "$setup_cmd"  ]] && echo "  Or have 5dive run exactly that line for you:  sudo 5dive plugin setup $key" >&2
    echo "  (5dive does not run this on its own — read it first; it is the publisher's text.)" >&2
  fi

  # DIVE-4751, and deliberately AFTER the setup hint: the hint is the publisher's
  # sentence about the host, this is 5dive's own sentence about the box.
  _plugin_node_deps_notice "$key" "$dest" "$setup_cmd" shown
  # DIVE-4522. Enabling the plugin for the BOX is half of "installed": a `skill`
  # or `mcp` plugin is only real once the seat's harness loads it, and until this
  # line existed nothing here ever touched a seat. Measured on lodar's canary:
  # browser enabled box-wide since Sep 11, four agents, zero of them able to see
  # skills/connect-site. The walk is per seat and reports per seat, because the
  # failure it replaces was a silent one — the old `plugin add` printed
  # "registers: skill" while registering the skill with nobody.
  # DIVE-11761: the walk runs behind the answer, several seats at a time.
  plugin_seat_request "$key" "$caps" || true

  ok "$key $version installed${caps:+ — registers: $caps}$(_plugin_seat_answer "$key")" \
     '{plugin:$p, marketplace:$m, version:$v, review:$r, capabilities:$c, changed:true, agents:$s}' \
     --argjson s "$(plugin_seat_progress "$key")" \
     --arg p "$plugin" --arg m "$mkt" --arg v "$version" --arg r "$review" \
     --argjson c "$(jq -c '(.fivedive.capabilities // [])' <<<"$j")"
}

# DIVE-4530 — the repair verb, and why it is `add`.
#
# DIVE-4522 shipped the seat walk on the paths that CHANGE the box: a fresh
# `plugin add`, an `upgrade` that moves the version. Every box that already
# carried the plugin at the marketplace version — which on 2026-09-14 was every
# box with browser — reached neither: both verbs return at their "nothing to
# fetch" branch BEFORE the walk, so `doctor`'s finding named a remedy that was a
# no-op, and the only sequence that actually re-registered a seat was
# `plugin remove` + `plugin add`. That sequence deletes
# $STATE_DIR/plugins/enabled/<key>/ with the operator's hand-written adapters in
# it (measured twice on the canary, restored from a backup both times). A
# warning whose stated fix either does nothing or destroys data is not a fix.
#
# So this is the same walk, on the two paths that change NOTHING on the box: no
# fetch, no copy, no pointer flip, no installed.json write. Registration is
# idempotent (plugin_seat_register_claude ends in a read, plugin_seat_doc_install
# replaces its own marker region), which is what makes running it on an
# unchanged box safe rather than merely harmless.
#
# ENABLED is the guard, and it is doctor's predicate rather than a new one:
# plugin_seat_unregistered_rows grades `select(.value.enabled)` only, so a
# disabled plugin is never a finding and must not be a repair either — pushing it
# onto seats here would undo a `plugin disable` at the layer `disable` does not
# reach. It says so instead of passing silently, because "add printed nothing
# about seats" is the shape of the defect this row is closing.
_plugin_seat_reregister() { # <key> <plugin> <marketplace> <caps> <dir>
  local key="${1:-}" plugin="${2:-}" mkt="${3:-}" caps="${4:-}" dir="${5:-}"
  plugin_seat_is_seat_facing "$caps" || return 0
  local enabled; enabled=$(jq -r --arg k "$key" '.[$k].enabled // false' \
    "$(_plugin_installed_json)" 2>/dev/null) || enabled=false
  if [[ "$enabled" != true ]]; then
    echo "  $key is disabled on this box, so no seat registration was run." >&2
    echo "  Enable it first:  sudo 5dive plugin enable $key" >&2
    return 0
  fi
  echo >&2
  echo "  Re-registering $key with existing agents (nothing was fetched, and the" >&2
  echo "  box's enabled/$key directory is untouched):" >&2
  plugin_seat_request "$key" "$caps" || true
  return 0
}

# What the answer's last words say about the agents; empty when nothing is owed.
_plugin_seat_answer() { # <key>
  local p; p=$(plugin_seat_progress "$1")
  jq -r 'if .state == "working" then " — still setting it up for \(.pending) AI employee(s)"
         elif .failed > 0 then " — NOT set up for: \(.failures | map(.agent) | join(", "))"
         else "" end' <<<"$p"
}

# `5dive plugin seats [<plugin>] [--wait] [--timeout=<secs>]` — is every agent set
# up yet, and which one failed. `--run` is the background worker itself.
cmd_plugin_seats() {
  local ref="" wait=0 timeout=1800 a
  for a in "$@"; do
    case "$a" in
      --run)       require_root; plugin_seat_drain; return ;;
      --wait)      wait=1 ;;
      --timeout=*) timeout="${a#--timeout=}"; [[ "$timeout" =~ ^[0-9]+$ ]] || fail "$E_USAGE" "--timeout takes seconds" ;;
      -*)          fail "$E_USAGE" "unknown flag: $a" ;;
      *)           [[ -z "$ref" ]] && ref="$a" || fail "$E_USAGE" "one plugin at a time" ;;
    esac
  done
  _plugin_ensure_store
  local j keys k p all='{}' end=$((SECONDS+timeout)); j=$(cat "$(_plugin_installed_json)")
  if [[ -n "$ref" ]]; then _plugin_resolve_installed_key "$ref" "$j"; keys="$_PL_KEY"
  else keys=$(jq -r 'to_entries[] | select(.value.enabled) | .key' <<<"$j"); fi
  # Work a restart cut off is picked up here too, not only by the next tick.
  plugin_seat_resume
  while :; do
    all='{}'
    while IFS= read -r k; do
      [[ -n "$k" ]] || continue
      p=$(plugin_seat_progress "$k")
      all=$(jq -c --arg k "$k" --argjson p "$p" '.[$k] = $p' <<<"$all")
    done <<<"$keys"
    (( wait )) && jq -e 'any(.[]; .state == "working")' <<<"$all" >/dev/null || break
    (( SECONDS < end )) || break
    sleep 1
  done
  if (( JSON_MODE )); then ok "" '$p' --argjson p "$all"; else
    while IFS= read -r k; do
      [[ -n "$k" ]] || continue
      p=$(jq -c --arg k "$k" '.[$k]' <<<"$all")
      [[ -z "$ref" && "$(jq -r .state <<<"$p")" == none ]] && continue
      echo "  $k: $(plugin_seat_progress_words "$p")"
      jq -r '.failures[] | "    \(.agent) FAILED: \(.reason)"' <<<"$p"
      if [[ "$(jq -r '.state == "done" and .failed > 0' <<<"$p")" == true ]]; then
        echo "    Try those again: sudo 5dive plugin add $k --yes"
      fi
    done <<<"$keys"
  fi
  if (( wait )); then jq -e 'all(.[]; .state != "working" and .failed == 0)' <<<"$all" >/dev/null || return "$E_GENERIC"; fi
  return 0
}

# DIVE-4955: a record written before the tier was decided from the source says
# whatever its manifest claimed. Show the tier we would decide now (down only),
# so `list` and the dashboard stop repeating a stranger's `official`.
_plugin_installed_redecided() {  # <installed-json> -> the same json, tiers re-decided
  local j="$1" m ours="[]"
  while IFS= read -r m; do
    [[ -z "$m" ]] && continue
    _plugin_mkt_is_official "$m" && ours=$(jq -c --arg m "$m" '. + [$m]' <<<"$ours")
  done < <(jq -r '[.[] | .marketplace // empty] | unique[]' <<<"$j")
  jq -c --argjson ours "$ours" \
    'with_entries(if .value.review == "official" and ((.value.marketplace // "") as $m | $ours | index($m) | not)
                  then .value.review = "community" else . end)' <<<"$j"
}

cmd_plugin_list() {
  _plugin_ensure_store
  local j; j=$(_plugin_installed_redecided "$(cat "$(_plugin_installed_json)")")
  # Who has it, beside what is installed: `agents` is plugin_seat_progress.
  local k
  while IFS= read -r k; do
    [[ -n "$k" ]] || continue
    j=$(jq -c --arg k "$k" --argjson p "$(plugin_seat_progress "$k")" '.[$k].agents = $p' <<<"$j")
  done < <(jq -r 'keys[]' <<<"$j")
  if (( JSON_MODE )); then ok "" '$p' --argjson p "$j"; return; fi
  if [[ "$j" == "{}" ]]; then
    echo "No plugins installed."
    echo "Browse:  5dive market --kind=plugin"
    echo "Install: 5dive plugin add <plugin>"
    return
  fi
  { printf 'PLUGIN\tVERSION\tTIER\tENABLED\tREGISTERS\tEMPLOYEES\n'
    jq -r 'to_entries[] | [ .key, .value.version, .value.review,
             (if .value.enabled then "yes" else "no" end),
             ((.value.capabilities // []) | if length==0 then "(nothing)" else join(",") end),
             (.value.agents | if .state == "none" then "-"
                else "\(.ok)/\(.total)" + (if .state == "working" then " (setting up)" else "" end)
                     + (if .failed > 0 then ", failed: \(.failures | map(.agent) | join(","))" else "" end) end) ] | @tsv' <<<"$j"
  } | column -t -s $'\t' | sed 's/^/  /'
}

cmd_plugin_remove() {
  local ref="${1:-}"
  [[ -n "$ref" ]] || fail "$E_USAGE" "usage: 5dive plugin remove <plugin>[@<marketplace>]"
  _plugin_ensure_store
  local j; j=$(cat "$(_plugin_installed_json)")

  local key; _plugin_resolve_installed_key "$ref" "$j"; key="$_PL_KEY"

  local plugin mkt; plugin=$(jq -r --arg k "$key" '.[$k].plugin' <<<"$j"); mkt=$(jq -r --arg k "$key" '.[$k].marketplace' <<<"$j")
  local _rm_caps; _rm_caps=$(jq -r --arg k "$key" '((.[$k].capabilities // []) | join(" "))' <<<"$j")

  # §3: "uninstall is TOTAL". Not just the enabled version — every version dir
  # this plugin ever installed, the pointer, and the config stanza. A plugin that
  # leaves a version behind leaves code on the box that the user believes they
  # removed, which is the whole point of the clause.
  # Both come from a key that was just verified to exist in installed.json, so
  # neither can be empty — asserted anyway, because the next line is an `rm -rf`
  # and "cannot be empty" is exactly the reasoning that precedes deleting a cache
  # root. Cheap here, unrecoverable if wrong.
  [[ -n "$plugin" && -n "$mkt" && "$plugin" != "null" && "$mkt" != "null" ]] \
    || fail "$E_GENERIC" "refusing to remove: '$key' has no plugin/marketplace recorded"
  _plugin_lock
  _plugin_cache_clear "$mkt" "$plugin"
  rm -f  "$(_plugin_enabled_dir)/$key"
  _plugin_installed_update --arg k "$key" 'del(.[$k])'
  _plugin_unlock
  # A set-up still running reads the list again before each seat, so it stops here.
  rm -rf "${STATE_DIR:?}/plugins/seats/$key"
  # DIVE-4522, the reverse of the walk in `add`. §3 says uninstall is TOTAL, and
  # a seat still carrying the plugin in its own ~/.claude (or still carrying its
  # instructions section) is code the user believes they removed — the exact
  # clause the rm -rf above exists to honour, one layer out. The capabilities it
  # reads are captured into $_rm_caps from the in-memory record ABOVE, before the
  # `jq del`, which is why this walk can stand after the record is gone.
  if plugin_seat_is_seat_facing "$_rm_caps"; then
    echo "  Unregistering $key from existing agents:" >&2
    plugin_seat_apply "$plugin" "$mkt" "$_rm_caps" unregister || true
  fi

  # DIVE-7451: an owner who removed voice stays removed — the agent reads this
  # and never offers it again unasked.
  [[ "$plugin" == voice ]] && { _va_record off owner || true; }
  ok "$key removed — every version, its pointer and its grants are gone" '{plugin:$k}' --arg k "$key"
}

# DIVE-6650: how many version dirs one plugin keeps after an upgrade. Three is
# the current version plus two rollback targets: `rollback` with no version takes
# the newest OTHER one, and two steps back covers a bad release that was itself
# rolled over by a second bad one inside the nightly cadence (DIVE-6618). Every
# kept dir is a full copy (~17 MB for browser), so this bounds the store at three
# copies per plugin instead of one per release forever.
PLUGIN_KEEP_VERSIONS="${FIVEDIVE_PLUGIN_KEEP_VERSIONS:-3}"

# _plugin_seat_pinned_versions <plugin> <marketplace> -> every version any seat's
# installed_plugins.json pins for the key, one per line. Globs every home rather
# than walking the registry: a pin in a home the registry has forgotten is still
# a pin, and this list only ever SPARES a dir. Returns 1 when a pin file exists
# but cannot be read — the caller then deletes nothing, because "I could not
# tell what is pinned" must not read as "nothing is pinned".
_plugin_seat_pinned_versions() {
  local key="${1:-}@${2:-}" f
  local _ng; _ng=$(shopt -p nullglob) || true
  shopt -s nullglob
  local files=("${PERSONA_HOME_ROOT:-/home}"/*/.claude/plugins/installed_plugins.json)
  eval "$_ng"
  for f in "${files[@]}"; do
    jq -r --arg k "$key" '((.plugins // {})[$k] // [])[] | .version // empty' "$f" 2>/dev/null || return 1
  done
}

# _plugin_prune_versions <key> <plugin> <marketplace> -> delete version dirs of
# one plugin older than the newest $PLUGIN_KEEP_VERSIONS. Never deleted: the
# enabled pointer's target, the version installed.json records (a DISABLED
# plugin has no pointer, so this is what keeps its 'enable' a flip), and any
# version a seat pins (the DIVE-4522 re-pin path). Not a `disk sweep` class on
# purpose: an old version may no longer be fetchable, so these are not a cache —
# only the upgrade, which knows what it just installed, decides what goes.
_plugin_prune_versions() {
  local key="$1" plugin="$2" mkt="$3"
  [[ -n "$plugin" && -n "$mkt" && "$plugin" != "null" && "$mkt" != "null" ]] || return 0
  local keep_n="$PLUGIN_KEEP_VERSIONS"
  [[ "$keep_n" =~ ^[0-9]+$ ]] && (( keep_n >= 1 )) || keep_n=3
  local base; base="$(_plugin_cache_dir)/$mkt/$plugin"
  [[ -d "$base" ]] || return 0

  # Each read states its empty post-condition: under header.sh's errexit a bare
  # failing `$( )` in an assignment kills the upgrade AFTER the pointer flip.
  local newest pointed recorded pins v
  newest=$(ls "$base" 2>/dev/null | sort -V | tail -n "$keep_n") || newest=""
  pointed=$(readlink "$(_plugin_enabled_dir)/$key" 2>/dev/null) || pointed=""
  recorded=$(jq -r --arg k "$key" '.[$k].version // empty' "$(_plugin_installed_json)" 2>/dev/null) || recorded=""
  if ! pins=$(_plugin_seat_pinned_versions "$plugin" "$mkt"); then
    echo "  old versions of $key kept: a seat's installed_plugins.json could not be read" >&2
    return 0
  fi
  local spare; spare=$(printf '%s\n' "$newest" "${pointed##*/}" "$recorded" "$pins")

  local gone=()
  while IFS= read -r v; do
    [[ -n "$v" && -d "$base/$v" ]] || continue
    grep -qFx -- "$v" <<<"$spare" && continue
    rm -rf "${base:?}/$v" && gone+=("$v")
  done < <(ls "$base" 2>/dev/null)
  (( ${#gone[@]} )) && echo "  removed ${#gone[@]} old version(s) of $key: ${gone[*]}" >&2
  return 0
}

# --wait, for the verbs that take one ref: the rest lands in _PL_ARGS.
_plugin_take_wait() {
  local a; _PL_ARGS=()
  for a in "$@"; do
    if [[ "$a" == --wait ]]; then export FIVEDIVE_PLUGIN_SEATS_WAIT=1; else _PL_ARGS+=("$a"); fi
  done
}

cmd_plugin_upgrade() {
  _plugin_take_wait "$@"; set -- "${_PL_ARGS[@]}"
  local ref="${1:-}"
  [[ -n "$ref" ]] || fail "$E_USAGE" "usage: 5dive plugin upgrade <plugin>[@<marketplace>]"
  _plugin_ensure_store
  local j; j=$(cat "$(_plugin_installed_json)")

  local key; _plugin_resolve_installed_key "$ref" "$j"; key="$_PL_KEY"

  local plugin mkt cur
  plugin=$(jq -r --arg k "$key" '.[$k].plugin' <<<"$j")
  mkt=$(jq -r --arg k "$key" '.[$k].marketplace' <<<"$j")
  cur=$(jq -r --arg k "$key" '.[$k].version' <<<"$j")

  local srcdir; srcdir=$(_plugin_source_dir "$mkt" "$plugin") \
    || fail "$E_NOT_FOUND" "'$plugin' is no longer in marketplace '$mkt' — refresh it: 5dive plugin marketplace upgrade $mkt"
  local mf; mf=$(_plugin_manifest_path "$srcdir") || fail "$E_VALIDATION" "$srcdir has no plugin.json"
  local nj; _plugin_validate_manifest "$srcdir" "$mf"; nj="$_PL_MANIFEST"
  local new; new=$(jq -r '.version' <<<"$nj")

  # The same §4 trap from the other end, and the more common one: the publisher
  # merged a fix without bumping the version, so the marketplace source really
  # has changed and the installer really can do nothing about it. Answering "up
  # to date" here would be true and useless.
  if [[ "$new" == "$cur" ]]; then
    echo "  $key is at $cur and the marketplace still offers $cur." >&2
    echo "  If a fix was published without bumping 'version' in plugin.json, it cannot" >&2
    echo "  arrive: the install path is keyed on the version (contract §4)." >&2
    # DIVE-4530: the same-version return used to sit in front of the seat walk
    # below, which made the "registration is idempotent, so this is also the
    # repair path" claim in that walk's comment true only for a box that was
    # BEHIND. The repair path now runs from here too, against the version this
    # box actually has on disk.
    local _same_caps; _same_caps=$(jq -r '((.fivedive.capabilities // []) | join(" "))' <<<"$nj")
    _plugin_seat_reregister "$key" "$plugin" "$mkt" "$_same_caps" \
      "$(_plugin_cache_dir)/$mkt/$plugin/$cur"
    # DIVE-6650: also here, so a box that already holds a pile of versions
    # reclaims on its next nightly run even when no new release arrived.
    _plugin_prune_versions "$key" "$plugin" "$mkt"
    ok "$key already at $cur$(_plugin_seat_answer "$key")" '{plugin:$k, version:$v, changed:false, agents:$s}' \
       --arg k "$key" --arg v "$cur" --argjson s "$(plugin_seat_progress "$key")"
    return 0
  fi

  # DIVE-4955: the same decision as `add`, against the marketplace this key was
  # installed from — an upgrade is a new version of someone's code, and the
  # claim in its manifest is no more trustworthy the second time.
  local claimed review standard=0
  claimed=$(jq -r '.fivedive.trust.review // "unreviewed"' <<<"$nj")
  review=$(_plugin_effective_review "$mkt" "$claimed")
  _plugin_follows_standard "$nj" && standard=1
  _plugin_trust_gate "$plugin" "$review" "$claimed" "$standard" 0 "$key"
  _plugin_core_cap_gate "$key" "$review" "$(jq -r '((.fivedive.capabilities // []) | join(" "))' <<<"$nj")"
  # Consent was given at `add`, to this source. An upgrade is new code from the
  # same place, so it is not re-asked — but it is not silent either, and a record
  # written before DIVE-4955 that said `official` on the manifest's word is told
  # what it really is.
  if [[ "$review" != official ]]; then
    local _was; _was=$(jq -r --arg k "$key" '.[$k].review // ""' <<<"$j")
    echo "  $key is $review — source $(_plugin_source_label "$mkt"), not published by 5dive; there is no sandbox." >&2
    [[ "$_was" == official ]] \
      && echo "  It was recorded as official on its own manifest's word; it is now recorded as $review." >&2
  fi

  # DIVE-5070: the new version's verbs get the same refusals `add` gives them,
  # before anything is copied. Upgrade used to leave `.verbs` at whatever the
  # FIRST install declared, so a verb (or alias) a later version added was never
  # recorded and never dispatched — the a2a plugin's `a2a` alias would not have
  # reached a single box that already had it.
  _plugin_verb_install_check "$srcdir" "$plugin" "$key" \
    "$(jq -r '((.fivedive.capabilities // []) | join(" "))' <<<"$nj")" "$nj"
  local _old_verbs; _old_verbs=$(jq -r --arg k "$key" \
    '(.[$k].verbs // []) | map((.name? // empty), ((.aliases? // [])[]? | strings))[]' <<<"$j" 2>/dev/null) || _old_verbs=""

  local dest; dest="$(_plugin_cache_dir)/$mkt/$plugin/$new"
  _plugin_lock
  jq -e --arg k "$key" 'has($k)' "$(_plugin_installed_json)" >/dev/null 2>&1 \
    || fail "$E_NOT_FOUND" "$key was removed while this upgrade was starting"
  if [[ ! -d "$dest" ]]; then
    _plugin_copy_version "$srcdir" "$dest" || fail "$E_GENERIC" "could not copy $srcdir to $dest"
  fi
  # §4: install ALONGSIDE, then flip the pointer. The old version dir stays, so
  # rollback is a flip and not a re-fetch from a marketplace that may since have
  # moved on. Only the newest $PLUGIN_KEEP_VERSIONS stay (DIVE-6650, below).
  ln -sfn "$dest" "$(_plugin_enabled_dir)/$key"
  _plugin_installed_update --arg k "$key" --arg v "$new" --arg t "$(date -u +%FT%TZ)" \
     --argjson caps "$(jq -c '(.fivedive.capabilities // [])' <<<"$nj")" \
     --argjson grants "$(jq -c '(.fivedive.grants // [])' <<<"$nj")" --arg r "$review" \
     --argjson verbs "$(jq -c '(.fivedive.verbs // [])' <<<"$nj")" \
     '.[$k].version = $v | .[$k].capabilities = $caps | .[$k].grants = $grants | .[$k].verbs = $verbs | .[$k].review = $r | .[$k].upgraded_at = $t'
  _plugin_unlock
  if [[ " $(jq -r '((.fivedive.capabilities // []) | join(" "))' <<<"$nj") " == *" verb "* ]]; then
    local _v
    while IFS= read -r _v; do
      [[ -z "$_v" ]] && continue
      grep -qFx -- "$_v" <<<"$_old_verbs" && continue
      echo "  '5dive $_v' now runs this plugin ($PLUGIN_VERB_BINDIR/$_v)." >&2
    done < <(_plugin_verbs_of_manifest "$nj")
  fi

  # DIVE-4522: re-pin the seats at the new version. `5dive-refresh-plugins.sh`
  # re-pins nightly, but only plugins ALREADY in a seat's installed_plugins.json —
  # it adds nothing — so a seat that missed the original `add` would stay missing
  # forever without this. Registration is idempotent, so this is also the repair
  # path for a box upgraded past the version that first shipped the walk.
  local _up_caps; _up_caps=$(jq -r '((.fivedive.capabilities // []) | join(" "))' <<<"$nj")
  plugin_seat_request "$key" "$_up_caps" || true

  # DIVE-4751, and upgrade needs it MORE than add: the new version is a fresh
  # copy of the tree, so an upgrade DELETES a node_modules the converge had
  # already installed under the old version and puts the box straight back into
  # the state this notice exists to name.
  _plugin_node_deps_notice "$key" "$dest" "$(jq -r '.fivedive.setup.command // ""' <<<"$nj")"

  # DIVE-6650: after the seat walk, so a seat that could not be re-pinned still
  # pins its old version and that version is spared.
  _plugin_prune_versions "$key" "$plugin" "$mkt"

  ok "$key upgraded $cur -> $new (roll back: 5dive plugin rollback $key)$(_plugin_seat_answer "$key")" \
     '{plugin:$k, from:$f, to:$t, changed:true, agents:$s}' --argjson s "$(plugin_seat_progress "$key")" --arg k "$key" --arg f "$cur" --arg t "$new"
}

# §3: "Enable/disable is a config FLAG, not a re-copy."
#
# This exists because `plugin list` renders an ENABLED column, and a column that
# can only ever say "yes" is a claim the product cannot honour — a reader takes it
# to mean the state is controllable and it is not. Either the verb exists or the
# column should not.
#
# Disable removes the POINTER and clears the flag; the version-keyed dir stays
# untouched, so re-enabling is a flip and not a re-fetch from a marketplace that
# may since have moved on — the same property that makes `rollback` cheap. This is
# also the honest answer to "I want this off NOW": it needs no network, no
# marketplace and no consent screen, because nothing new is being installed.
_plugin_set_enabled() {
  local ref="$1" want="$2"     # want = true|false
  _plugin_ensure_store
  local j; j=$(cat "$(_plugin_installed_json)")
  local key; _plugin_resolve_installed_key "$ref" "$j"; key="$_PL_KEY"

  local cur; cur=$(jq -r --arg k "$key" '.[$k].enabled' <<<"$j")
  if [[ "$cur" == "$want" ]]; then
    ok "$key is already $([[ "$want" == true ]] && echo enabled || echo disabled)" \
       '{plugin:$k, enabled:($e=="true"), changed:false}' --arg k "$key" --arg e "$want"
    return 0
  fi

  local plugin mkt version
  plugin=$(jq -r --arg k "$key" '.[$k].plugin' <<<"$j")
  mkt=$(jq -r --arg k "$key" '.[$k].marketplace' <<<"$j")
  version=$(jq -r --arg k "$key" '.[$k].version' <<<"$j")

  if [[ "$want" == true ]]; then
    local dest="$(_plugin_cache_dir)/$mkt/$plugin/$version"
    # The recorded version must still be ON DISK. If it is not, re-enabling would
    # write a dangling pointer and `list` would then claim enabled for a plugin
    # with no code behind it — a worse state than disabled.
    [[ -d "$dest" ]] \
      || fail "$E_NOT_FOUND" "$key records version $version but that version is not on disk — reinstall it: 5dive plugin add $key"
    ln -sfn "$dest" "$(_plugin_enabled_dir)/$key"
  else
    rm -f "$(_plugin_enabled_dir)/$key"
  fi

  _plugin_installed_update --arg k "$key" --argjson e "$want" '.[$k].enabled = $e'
  if [[ "$want" == true ]]; then
    # An agent created while it was off was never given it.
    plugin_seat_request "$key" "$(jq -r --arg k "$key" '(.[$k].capabilities // []) | join(" ")' <<<"$j")" || true
    ok "$key enabled ($version)$(_plugin_seat_answer "$key")" '{plugin:$k, enabled:true, changed:true, agents:$s}' \
       --arg k "$key" --argjson s "$(plugin_seat_progress "$key")"
  else
    ok "$key disabled — its code is still on disk at version $version, so 'plugin enable $key' is a flip, not a reinstall" \
       '{plugin:$k, enabled:false, changed:true}' --arg k "$key"
  fi
}

cmd_plugin_enable()  { _plugin_take_wait "$@"; set -- "${_PL_ARGS[@]}"; [[ -n "${1:-}" ]] || fail "$E_USAGE" "usage: 5dive plugin enable <plugin>[@<marketplace>]";  _plugin_set_enabled "$1" true; }
cmd_plugin_disable() { [[ -n "${1:-}" ]] || fail "$E_USAGE" "usage: 5dive plugin disable <plugin>[@<marketplace>]"; _plugin_set_enabled "$1" false; }

# Rollback is the other half of §4's "install alongside, then flip". Without it
# the old version dir left on disk is dead weight rather than a safety net, and
# the reason the cache is version-keyed at all disappears.
cmd_plugin_rollback() {
  local ref="${1:-}" want="${2:-}"
  [[ -n "$ref" ]] || fail "$E_USAGE" "usage: 5dive plugin rollback <plugin>[@<marketplace>] [<version>]"
  _host_source_rule_check "Rolling a plugin back"
  _plugin_ensure_store
  local j; j=$(cat "$(_plugin_installed_json)")
  local key; _plugin_resolve_installed_key "$ref" "$j"; key="$_PL_KEY"

  local plugin mkt cur
  plugin=$(jq -r --arg k "$key" '.[$k].plugin' <<<"$j")
  mkt=$(jq -r --arg k "$key" '.[$k].marketplace' <<<"$j")
  cur=$(jq -r --arg k "$key" '.[$k].version' <<<"$j")

  local base="$(_plugin_cache_dir)/$mkt/$plugin"
  # A version is a folder of this plugin, never a path.
  [[ -z "$want" || "$want" =~ ^[0-9][0-9A-Za-z.+-]*$ ]] || fail "$E_VALIDATION" "'$want' is not a version number"
  if [[ -z "$want" ]]; then
    # `|| want=""` is load-bearing, not defensive noise. With exactly ONE version
    # on disk `grep -vFx "$cur"` matches nothing and exits 1; under header.sh's
    # `set -euo pipefail` the ASSIGNMENT then kills the process on this line and
    # the friendly refusal below is unreachable code — `plugin rollback` exited 1
    # with nothing on stdout or stderr. One version on disk is not an edge case:
    # it is the state of every install that has never been upgraded, so this is
    # the FIRST thing a user does after their first upgrade goes wrong.
    # `|| want=""` and not `|| true`: the empty value states the post-condition
    # the line below actually reads (DIVE-2566/2603/2604,
    # scripts/unguarded-probe-scan.sh).
    want=$(ls "$base" 2>/dev/null | grep -vFx "$cur" | sort -V | tail -1) || want=""
    [[ -n "$want" ]] || fail "$E_NOT_FOUND" "no other version of $key is on disk (only $cur)"
  fi
  [[ -d "$base/$want" ]] || fail "$E_NOT_FOUND" "version '$want' of $key is not on disk (have: $(ls "$base" 2>/dev/null | tr '\n' ' '))"

  # A DISABLED plugin stays disabled through a rollback. Writing the pointer
  # unconditionally would turn "roll back to the version that worked" into
  # "...and switch it back on", which is a second decision the user did not make.
  if [[ "$(jq -r --arg k "$key" '.[$k].enabled' <<<"$j")" == "true" ]]; then
    ln -sfn "$base/$want" "$(_plugin_enabled_dir)/$key"
  fi
  # DIVE-5070: the verbs go back with the code. Upgrade now records the new
  # version's verbs, so a rollback that kept them would claim a verb whose
  # bin/<verb> the older version never shipped. Read from the version's own
  # manifest on disk; if that cannot be read, the record is left as it was.
  local _rb_mf _rb_verbs=""
  if _rb_mf=$(_plugin_manifest_path "$base/$want"); then
    _rb_verbs=$(jq -c '(.fivedive.verbs // [])' "$_rb_mf" 2>/dev/null) || _rb_verbs=""
  fi
  _plugin_installed_update --arg k "$key" --arg v "$want" --arg verbs "$_rb_verbs" \
     '.[$k].version = $v | (if $verbs == "" then . else .[$k].verbs = ($verbs | fromjson) end)'
  ok "$key rolled back $cur -> $want" '{plugin:$k, from:$f, to:$t}' --arg k "$key" --arg f "$cur" --arg t "$want"
}

# ---- contract §2, the other half: a DECLARED verb is LIVE (DIVE-4035) -------
#
# DIVE-4020 shipped one half of §2 and quinn signed the other half as a residual.
# The enforcer got "an undeclared surface is inert" right; the unstated converse,
# "a DECLARED surface is live", was false. A manifest could name a verb, install
# cleanly, print no warning — and `5dive <verb>` was still "unknown command".
# One clause checked and not honoured, in the more surprising direction: the
# publisher gets no signal at all.
#
# ---- THE DESIGN CALL: WHAT A VERB IS INVOKED AS ----------------------------
#
# A verb resolves to an EXECUTABLE FILE AT A PATH 5DIVE COMPUTES, exec'd with the
# caller's argv as an argument VECTOR. The manifest supplies one thing: the NAME.
# It never supplies a command line, an interpreter, an entry-point path or any
# other string that reaches a shell.
#
# That is the whole of it, and the alternative is the reason it is written down.
# The obvious shape — `"verbs": [{"name": "voice", "command": "..."}]` and a
# `$command "$@"` in the dispatcher — is arbitrary code execution chosen by the
# publisher, which is the door contract §5 keeps shut and which DIVE-4020 already
# refused once for `fivedive.setup` (printed, never executed). Verb dispatch must
# not reopen it from the other side. With the path fixed by us, a plugin can only
# ship a file where we look; `exec "$entry" "$@"` passes a vector, so no argument
# is ever word-split or glob-expanded, and nothing from plugin.json is evaluated.
#
# WHY RUNNING THE FILE AT ALL IS NOT THE SAME DOOR. `plugin add` already copies
# the publisher's whole directory onto the box after a consent screen that names
# the publisher and the grants. What §5 keeps shut is code that runs because the
# publisher said so — at install, before the user has seen what they installed. A
# verb runs because the USER TYPED IT. That is the distinction, and it is the
# only one doing work here: user-initiated, after consent, at a path we chose.
#
# ---- COLLISIONS: STRUCTURALLY IMPOSSIBLE, THEN REFUSED ANYWAY --------------
#
# Dispatch hangs off main()'s `*)` branch — the last thing before "unknown
# command". A plugin therefore CANNOT shadow a builtin: by the time we are
# consulted the 47 builtin verbs have already matched. That is the strong form of
# the guarantee (a bug in the list below cannot cost a user their `5dive task`),
# and it is why the list is a refusal aid rather than a security boundary.
#
# But "cannot shadow" would leave a publisher with a verb that installs and never
# runs — the exact silent-inertness this row exists to remove. So a colliding
# verb is REFUSED AT INSTALL, naming the builtin. Same for a second plugin
# claiming a verb the first already holds: refused, naming the incumbent, because
# picking a winner is a decision the box should not make on the user's behalf.
#
# ---- COST -----------------------------------------------------------------
#
# ~73% of every 5dive invocation is already bash parsing one 91k-line bundle, and
# that is paid by every heartbeat tick fleet-wide. So the registry read happens
# ONLY on the unknown-command path — a command that was about to die anyway. A
# successful `5dive task ls` never reaches _plugin_dispatch_verb, never opens
# installed.json and never shells jq.

# Where a plugin's verb entry points live inside its own directory. A constant
# rather than an inline literal because three places must agree: the install-time
# check (source dir), the dispatcher (installed dir) and the error text that
# tells a publisher where to put the file.
readonly PLUGIN_VERB_BINDIR="bin"

# Every label main()'s dispatch table already answers to. Kept as data because it
# is read at install time, when the dispatcher itself is not a thing we can ask.
# It is NOT hand-maintained on trust: tests/plugin_verb_dispatch_unit.sh
# re-extracts the case labels from src/main.sh and asserts set equality, so a new
# builtin verb that forgets this line reds the suite rather than silently
# becoming claimable by a plugin.
readonly FIVEDIVE_BUILTIN_VERBS="account acp activity agent _app_hint _audit_append _audit_scrub board bug chat _chat_e2e company config constitution cost _dashboard_relay digest disk doctor down export fire fleet gate-proof goal grok -h heartbeat --help help helpers hire hire-link host human humans init liveness local loop machine market memory models objective objectives org owner-ask paperclip-seed people pkg _pkg_do plugin plugins project projects ps reflex route _route_do run runs secret _seat_secret _secret_link_notify _gate_card_retire _owner_ask _guard guard _secrets_posture _self_account _lead_account _self_update_hint selfcheck self-update self_update site supervisor task _task_answer _task_channel _team_self team telegram-app tool tools trace trigger triggers uninstall up update _usb_install usage -v --version version wall wallet watch whoami"

_plugin_verb_name_ok()   { [[ "$1" =~ ^[a-z0-9][a-z0-9-]{0,63}$ ]]; }
# DIVE-6938: the devteam verbs left the case table, but stay reserved — main()
# hands them to the pinned devteam plugin before any plugin verb is looked up,
# so a plugin declaring one could never run it (and four are root grants).
_plugin_verb_is_builtin(){
  [[ " $FIVEDIVE_BUILTIN_VERBS " == *" $1 "* ]] && return 0
  [[ " ${DEVTEAM_VERBS:-proof gh push deploy _gh_do _push_do _deploy_do _merge_do} " == *" $1 "* ]]
}

# _plugin_verb_claims <verb> [<key-to-ignore>]
# Prints the installed.json key of every ENABLED plugin that declared the `verb`
# capability AND names <verb>. Empty output means unclaimed.
#
# Both halves of the select are §2: the capability is the declaration, the verbs
# array is the content, and a plugin that ships one without the other registers
# nothing. Reading the RECORD and never the directory is DIVE-4020's rule — a
# file dropped into bin/ after install cannot mint a verb the manifest never
# named.
_plugin_verb_claims() {
  local verb="$1" skip="${2:-}" f
  f=$(_plugin_installed_json)
  [[ -r "$f" ]] || return 0
  jq -r --arg v "$verb" --arg skip "$skip" '
    to_entries[]
    | select(.key != $skip)
    | select(.value.enabled == true)
    | select((.value.capabilities // []) | index("verb"))
    | select((.value.verbs // []) | map((.name? // empty), ((.aliases? // [])[]? | strings)) | index($v))
    | .key' "$f" 2>/dev/null || true
}

# _plugin_verb_entry_in <dir> <verb> — echoes the entry path, rc 1 if unusable.
# One function for both callers so the convention cannot drift between the check
# that gates the install and the lookup that runs the verb.
_plugin_verb_entry_in() {
  local dir="$1" verb="$2" entry="$1/$PLUGIN_VERB_BINDIR/$2"
  [[ -d "$dir" ]] || return 1
  [[ -f "$entry" && -x "$entry" ]] || return 1
  printf '%s\n' "$entry"
}

# _plugin_verbs_of_manifest <manifest-json> — one verb name per line, aliases
# included.
#
# DIVE-5070 — `aliases`. A verb entry may carry `"aliases": ["other", ...]`, and
# each alias is a verb in every respect that matters here: it is refused if it
# names a builtin or another plugin's verb, it needs its own bin/<alias>, and it
# dispatches exactly like the name. It exists for a RENAME. A CLI that predates
# this field reads `.name` only, so the manifest keeps the old name there and
# puts the new one in `aliases` — the plugin still installs on that CLI (under
# the old name) and gains the new one the day the box's CLI learns the field.
# The a2a plugin is the first user: `peer` is the name every existing box runs,
# `a2a` was a builtin until this CLI freed it.
_plugin_verbs_of_manifest() {
  jq -r '(.fivedive.verbs // []) | map((.name? // empty), ((.aliases? // [])[]? | strings))[]' <<<"$1" 2>/dev/null || true
}

# _plugin_verb_install_check <srcdir> <plugin> <key> <caps> <manifest-json>
# Every refusal a declared verb can earn, run BEFORE anything is copied. Called
# from cmd_plugin_add; separate so the suite can drive it without an install.
_plugin_verb_install_check() {
  local srcdir="$1" plugin="$2" key="$3" caps="$4" j="$5" v other
  [[ " $caps " == *" verb "* ]] || return 0
  while IFS= read -r v; do
    [[ -z "$v" ]] && continue
    _plugin_verb_is_builtin "$v" \
      && fail "$E_VALIDATION" "$plugin declares the verb '$v', which is already a 5dive command — a plugin verb is only ever reached AFTER the builtin table, so this one could never run. Rename it in plugin.json (contract §2)."
    other=$(_plugin_verb_claims "$v" "$key")
    [[ -n "$other" ]] \
      && fail "$E_VALIDATION" "$plugin declares the verb '$v', which is already claimed by $(tr '\n' ' ' <<<"$other" | sed 's/ $//') — 5dive will not pick between them. Remove or disable that plugin first, or rename this verb (contract §2)."
    _plugin_verb_entry_in "$srcdir" "$v" >/dev/null \
      || fail "$E_VALIDATION" "$plugin declares the verb '$v' but ships no executable at $PLUGIN_VERB_BINDIR/$v — that is the only place 5dive looks, and a verb it cannot run must not install as if it could. Add the file and chmod +x it (contract §2)."
  done < <(_plugin_verbs_of_manifest "$j")
  return 0
}

# DIVE-4709 — the box's plugin record is a BOX-wide file, and whether a SEAT can
# read it is a per-seat question nothing was asking.
#
# Measured on two customer boxes (exact-swallow seat `mp`, teal-fox-cx43 seat
# `claude-lab`): `browser@5dive-plugins` was enabled box-wide, every other seat
# on the same box probed fine, and those two seats' probe units failed EVERY
# fire with `error: unknown command: browser`, exit 2/INVALIDARGUMENT. The verb
# was not missing. `_plugin_verb_claims` opens with `[[ -r "$f" ]] || return 0`,
# so a record the caller cannot READ is indistinguishable from a record that
# declares nothing — and the dispatcher turns that emptiness into "unknown
# command", which names the wrong cause and sends the reader looking for a
# missing install that is not missing.
#
# This is the same defect DIVE-4035 fixed one layer down (mktemp's 0600 left
# `installed.json` root-only, and `_plugin_publish_json` now chmods 644) — but
# that fix only fires on a WRITE. A box whose record was published before it, or
# whose seat is not in the shared group that makes $STATE_DIR traversable, still
# has an unreadable record and still reads as "unknown command" forever.
#
# So: separate "nothing is installed" from "something is installed and this
# caller cannot see it". The second is a refusal we owe a sentence.
#
# _plugin_record_blocker_path — prints the FIRST path component that exists and
# refuses this caller, or nothing at all when the record is readable or is
# genuinely absent. Nothing printed is the quiet path, and the quiet path must
# stay quiet: a typo on a healthy box has to read exactly as it did before.
_plugin_record_blocker_path() {
  local f p rest comp
  f="$(_plugin_installed_json)"
  [[ -r "$f" ]] && return 0

  # Top-down, and that direction is the whole correctness argument: `-e` on a
  # component below an untraversable parent is false for the SAME reason the
  # read failed, so a bottom-up test cannot tell "absent" from "hidden". The
  # first component that exists and will not let us through is the one an
  # operator has to fix; everything under it is unknowable, not missing.
  p=""; rest="${f#/}"
  while [[ "$rest" == */* ]]; do
    comp="${rest%%/*}"; rest="${rest#*/}"
    p="$p/$comp"
    [[ -e "$p" ]] || return 0          # genuinely absent above us: nothing installed
    # `-x` only. A directory may legitimately be 0711 (the browser profile store
    # is, on purpose) — traversal is all a named lookup needs, and demanding -r
    # here would report a blocker where there is none.
    [[ -x "$p" ]] || { printf '%s' "$p"; return 0; }
  done
  [[ -e "$f" ]] || return 0            # every directory traversable, no record
  printf '%s' "$f"
}

# _plugin_record_blocked_message <blocker> — the sentence the two dead seats
# should have been printing for a week.
#
# DIVE-4730. The first version prescribed `gpasswd -a <seat> <group>` flat, and
# that is the repair for exactly one of the three shapes this fires on — a seat
# that belongs in the shared group and drifted out. On both boxes where it was
# measured (DIVE-4727) the blind seat was outside the group ON PURPOSE: box 11's
# is the box's only `isolation: sandboxed` seat, which DIVE-1033 removes from
# that group deliberately because the group is what the box's shared credentials
# are scoped to. Telling its operator to add it back prescribes dissolving the
# sandbox to fix a plugin verb.
#
# THIS RUNS AS THE BLIND SEAT, so it cannot answer "am I sandboxed?" the way
# doctor does — the registry is 0640 root:<group> and a seat outside the group
# cannot read it either. It branches on what the seat CAN observe about itself,
# and the two observations happen to partition the cases that matter:
#
#   in the group, still blocked   membership is not the missing thing; the
#                                 blocker's own mode is. Say so, and do not
#                                 send the operator to gpasswd for an account
#                                 that is already there.
#   outside it, but /home/claude  that is the create path's sandbox signature —
#   is traversable                a traverse-only ACL on a named principal, the
#                                 one thing that grants this and nothing else.
#                                 Prescribe the same grant here, and say in as
#                                 many words not to reach for the group.
#   outside it, no grant either   drift or an orphan, and the seat cannot tell
#                                 which. Name both and hand the question to
#                                 doctor, which reads the registry as root.
#
# The ACL is the safe prescription in ALL THREE: it is additive, reversible by
# one `setfacl -x`, and it grants traverse on one directory to one named uid,
# where the group grants that box's shared credential scope to an account.
# The two observations, each its own function so the unit suite can grade the
# branch without two real accounts and a real sandbox (same seam discipline as
# doctor_record_probe_as).
_plugin_seat_in_shared_group() {
  id -nG 2>/dev/null | tr ' ' '\n' | grep -qxF "${AGENT_SHARED_GROUP:-claude}"
}
# The create path's sandbox signature: DIVE-1033 leaves a sandboxed seat out of
# the shared group, and DIVE-1034's workaround grants it `u:<seat>:--x` on
# /home/claude so it can exec the shared runtime. Nothing else on a 5dive box
# produces "outside the group AND able to traverse claude's home".
_plugin_seat_has_sandbox_grant() { [[ -x /home/claude ]]; }

_plugin_record_blocked_message() {
  local blocker="$1" rec who grp head fix
  rec="$(_plugin_installed_json)"
  who="$(id -un 2>/dev/null || printf 'uid %s' "${EUID:-?}")"
  grp="${AGENT_SHARED_GROUP:-claude}"
  head="this seat cannot read the box's plugin record ($rec): $blocker refuses $who. \
Every enabled plugin verb therefore reads as \"unknown command\" here even though the box has them \
enabled, and any unit that runs one fails on every fire. This is per-seat visibility, NOT a missing \
install — do not reinstall the plugin."
  if _plugin_seat_in_shared_group; then
    fix="$who is ALREADY in group $grp and is still refused, so group membership is not what is \
missing — the mode on $blocker is. Fix on the box, as root: chmod g+x $blocker (and chmod 644 $rec \
if the record itself is the blocker)."
  elif _plugin_seat_has_sandbox_grant; then
    fix="$who is outside group $grp and can still traverse /home/claude, which is the signature of a \
SANDBOXED seat: 5dive keeps those out of the shared group on purpose, because that group is what this \
box's shared credentials are scoped to. Do NOT add this account to $grp — that would dissolve the \
sandbox to fix a plugin verb. Grant the same traverse-only access it already has on /home/claude, as \
root: setfacl -m u:$who:--x $blocker (reverse: setfacl -x u:$who $blocker)."
  else
    fix="$who is outside group $grp. If this seat is a registered, non-sandboxed one that drifted out, \
the repair is the group: gpasswd -a $who $grp. If it is SANDBOXED it is outside on purpose and the \
group would dissolve the sandbox; if it has no registry entry at all it is an orphan account and \
should be reaped, not granted. Either way the narrow grant is safe and reversible, as root: \
setfacl -m u:$who:--x $blocker."
  fi
  printf '%s %s %s' "$head" "$fix" \
    "'sudo 5dive doctor --category=plugins' reads the registry as root and says which of those this \
seat is, and --fix applies the sandboxed repair in place."
}

# DIVE-10905 — hearing survives "voice replies off".
#
# `5dive plugin disable voice` is the owner's voice-replies switch (DIVE-5520:
# 5dive-speak then refuses with exit 3), and every screen that offers it says the
# same thing: text only, voice notes are still heard. But the web chat, the app's
# hands-free turns and the partner API all hear through `5dive voice hear`, and
# a disabled plugin's verb is not dispatched, so turning replies off also took
# hearing down (measured on a partner box: hear answered {text:null} in 0.8 s,
# against the words in 8.7 s with voice on).
#
# So exactly one subcommand of exactly one first-party verb still runs while its
# plugin is disabled: `voice hear`, from the voice plugin's own marketplace (or
# the monorepo it came from). It runs the RECORDED version's code from the cache,
# the same files `plugin enable` would point back at, and nothing else of a
# disabled plugin becomes reachable: `voice backend`, `voice config set` and
# every other plugin's verbs stay off. A list in code, not a manifest field, on
# purpose: letting a publisher declare what runs after the owner switched the
# plugin off is the door this function exists to keep shut.
_plugin_verb_runs_while_disabled() { [[ "$1" == voice && "${2:-}" == hear ]]; }

# _plugin_verb_claims_disabled <verb> — like _plugin_verb_claims, for the one
# case above: the key of every DISABLED first-party voice plugin that names
# <verb>.
_plugin_verb_claims_disabled() {
  local verb="$1" f
  f=$(_plugin_installed_json)
  [[ -r "$f" ]] || return 0
  jq -r --arg v "$verb" '
    to_entries[]
    | select(.value.enabled != true)
    | select(.value.plugin == "voice")
    | select(.value.marketplace == "5dive-voice" or .value.marketplace == "5dive-plugins")
    | select((.value.capabilities // []) | index("verb"))
    | select((.value.verbs // []) | map((.name? // empty), ((.aliases? // [])[]? | strings)) | index($v))
    | .key' "$f" 2>/dev/null || true
}

# _plugin_dispatch_verb <verb> [args...]
# EXECS on success and therefore does not return. Returns 1 — quietly, with
# nothing printed — only when no installed, enabled plugin claims <verb>, which
# is the caller's signal to carry on to "unknown command".
#
# Quiet is the contract with main(): every other outcome here is a plugin problem
# worth a sentence, but "no plugin claims it" is the overwhelmingly common case
# (a typo) and must read exactly as it did before this row existed.
_plugin_dispatch_verb() {
  local verb="${1:-}"; [[ $# -gt 0 ]] && shift
  _plugin_verb_name_ok "$verb" || return 1
  # Belt to the structural brace: main() has already matched every builtin before
  # we are called, so this can only fire on a hand-edited installed.json. It
  # still refuses, because "a plugin cannot shadow a builtin" should not depend
  # on the reader knowing where the call site sits.
  _plugin_verb_is_builtin "$verb" && return 1
  command -v jq >/dev/null 2>&1 || return 1

  local claims; claims=$(_plugin_verb_claims "$verb")
  # DIVE-10905: a disabled voice plugin still hears (see above).
  local off=""
  if [[ -z "$claims" ]] && _plugin_verb_runs_while_disabled "$verb" "${1:-}"; then
    claims=$(_plugin_verb_claims_disabled "$verb")
    [[ -n "$claims" ]] && off=1
  fi
  if [[ -z "$claims" ]]; then
    # DIVE-4709. Empty has two causes and only one of them is "no such verb".
    # A record we cannot READ claims nothing either, and that is a refusal, not
    # an answer — say so instead of letting it wear the typo's message. The
    # blocker path is empty on every healthy box, so the quiet contract above
    # survives intact for the case it was written for.
    local blocker; blocker=$(_plugin_record_blocker_path)
    [[ -n "$blocker" ]] || return 1
    fail "$E_PERMISSION" "$(_plugin_record_blocked_message "$blocker")"
  fi

  if [[ "$(wc -l <<<"$claims")" -gt 1 ]]; then
    fail "$E_VALIDATION" "verb '$verb' is claimed by more than one enabled plugin ($(tr '\n' ' ' <<<"$claims" | sed 's/ $//')) — 5dive will not pick between them. Disable all but one: 5dive plugin disable <plugin>"
  fi

  local key="$claims" dir entry
  dir="$(_plugin_enabled_dir)/$key"
  if [[ -n "$off" ]]; then
    # Disabled means no pointer in enabled/: the recorded version in the cache.
    dir=$(jq -r --arg k "$key" '.[$k] | "\(.marketplace)/\(.plugin)/\(.version)"' "$(_plugin_installed_json)" 2>/dev/null) || dir=""
    [[ -n "$dir" ]] || return 1
    dir="$(_plugin_cache_dir)/$dir"
  fi
  entry=$(_plugin_verb_entry_in "$dir" "$verb") \
    || fail "$E_NOT_FOUND" "$key declares the verb '$verb' but $dir/$PLUGIN_VERB_BINDIR/$verb is missing or not executable. Reinstall it: 5dive plugin upgrade $key"

  # DIVE-12077: a plugin 5dive does not publish runs as the account that called.
  # Decided before the audit row and before anything of the plugin's is read.
  local caller=""
  if _gate_is_root && ! _plugin_key_is_ours "$key"; then
    caller=$(_plugin_caller) \
      || fail "$E_PERMISSION" "'$verb' comes from $key, which 5dive does not publish. It runs with the access of the account that calls it, and this was started by root itself. Run it from an agent's or your own account."
  fi

  # The child gets its own location and identity and nothing else invented for
  # it. STATE_DIR and the rest of the environment pass through untouched, which
  # is what lets the suite run a real dispatch against a throwaway tree.
  export FIVEDIVE_PLUGIN_DIR="$dir"
  export FIVEDIVE_PLUGIN_KEY="$key"
  export FIVEDIVE_VERB="$verb"
  # DIVE-4893: main() strips a global `--json` out of argv BEFORE dispatch, so without this every
  # plugin verb lost --json wherever the caller put it. Forward the mode itself; a plugin reads
  # FIVEDIVE_JSON_MODE (the council plugin already does).
  export FIVEDIVE_JSON_MODE="${JSON_MODE:-0}"

  # DIVE-2797: `exec` replaces the process, so the dispatcher's EXIT trap never
  # fires and AUDIT_CMD would be lost. Same fix cmd_acp uses — write the row
  # here, before the exec, rather than pretending the trap will.
  if declare -F audit_log >/dev/null 2>&1 && [[ -n "${AUDIT_LOG:-}" ]]; then
    # DIVE-11952: name the subcommand, so a timer's `browser probe-all` is not read
    # as the seat's own work. Only a plain word: an argument can be private.
    local -a sub=()
    [[ "${1:-}" =~ ^[a-z][a-z-]{0,23}$ ]] && sub=("sub=$1")
    [[ -z "$caller" ]] || sub+=("as=$caller")
    audit_log "plugin-verb" "start" 0 -- "verb=$verb" "plugin=$key" ${sub[@]+"${sub[@]}"} || true
  fi

  [[ -z "$caller" ]] || _plugin_exec_as_caller "$caller" "$entry" "$@"
  exec "$entry" "$@"
}

# <account> <entry> [args...] — replace this root process with the plugin's
# command as <account>. The same drop `plugin setup` uses (_plugin_setup_runner).
# Never returns: a drop that cannot be made is a refusal, not a root run. The
# environment is built from nothing and no open file is handed on, because both
# were root's.
_plugin_exec_as_caller() {
  local who="$1" entry="$2" home shell v fd; shift 2
  local -a runner=() pass=()
  mapfile -t runner < <(_plugin_setup_runner "$who" 0)
  home=$(getent passwd "$who" | cut -d: -f6); shell=$(getent passwd "$who" | cut -d: -f7)
  (( ${#runner[@]} )) && [[ -n "$home" ]] \
    || fail "$E_PERMISSION" "could not run this as $who, so it was not run"
  for v in TERM LANG LC_ALL TZ STATE_DIR FIVEDIVE_PLUGIN_DIR FIVEDIVE_PLUGIN_KEY FIVEDIVE_VERB FIVEDIVE_JSON_MODE; do
    [[ -z "${!v:-}" ]] || pass+=("$v=${!v}")
  done
  printf "5dive: %s is not published by 5dive, so it runs with your own access (%s), not root's.\n" \
    "${FIVEDIVE_PLUGIN_KEY:-this plugin}" "$who" >&2
  # 255 is bash's own script file, closed by exec itself.
  for fd in /proc/self/fd/*; do
    fd="${fd##*/}"
    [[ "$fd" =~ ^[0-9]+$ ]] && (( fd > 2 && fd != 255 )) && eval "exec ${fd}>&-" 2>/dev/null
  done
  exec "${runner[@]}" env -i "HOME=$home" "USER=$who" "LOGNAME=$who" "SHELL=${shell:-/bin/bash}" \
    "PATH=$PATH" ${pass[@]+"${pass[@]}"} "$entry" "$@"
  exit "$E_PERMISSION"
}


# DIVE-4475: WHO the publisher's setup command runs as, and why it cannot be an
# env var.
#
# `setup.command` is, by the comment below, "the same string a human was told to
# paste". A human pastes it in their OWN shell, and both shipped commands begin
# with `sudo` (browser: `sudo 5dive browser setup`; voice: `sudo 5dive-setup-voice`)
# — they self-elevate, so they are written for a NON-root caller. We ran them as
# root, and that broke the one thing they use to identify their owner:
#
#   sudo bash -c 'echo $SUDO_USER; sudo bash -c "echo \$SUDO_USER"'
#     agent-dev        <- the real seat, in our process
#     root             <- one process later, in the publisher's
#
# `sudo` sets SUDO_USER to ITS OWN invoking user, so from a root caller every
# inner sudo rewrites the seat to `root`; and with `Defaults env_reset` no
# hand-exported variable (of any name) survives either. Exporting the seat is
# therefore not a smaller version of this fix — it is a fix that cannot work.
# Only the real uid crosses an arbitrary inner `sudo`, so we drop to the caller
# and let their sudo re-derive the seat honestly.
#
# `runuser`, not `sudo -u`, and the difference bites on exactly the boxes we
# care about: `sudo -u` asks the sudoers POLICY for permission to become the
# caller, and this fleet narrows runas on purpose (DIVE-3263) — so a drop that a
# policy can deny is a drop that stops working first on the hardened boxes.
# `runuser` is root-only by construction and consults no policy, so where we are
# already root it cannot be refused. Both set the real uid, which is the whole
# requirement. `sudo -u` stays as the fallback for a box with no util-linux.
#
# Pure on purpose apart from that one probe: it decides from (caller, euid) and
# prints argv, so the arms can grade the decision at any uid instead of needing
# root to observe it. Empty output means "run it exactly as before" — a root
# caller (no seat to restore) and an unprivileged caller (already the right seat,
# and dropping would only re-ask them for their own password) both take that
# path.
_plugin_setup_runner() {
  local caller="$1" euid="$2"
  [[ "$euid" == "0" && -n "$caller" && "$caller" != "root" ]] || return 0
  if command -v runuser >/dev/null 2>&1; then
    printf '%s\n' runuser -u "$caller" --
  else
    printf '%s\n' sudo -u "$caller" --
  fi
}


# DIVE-4491: a setup step whose program is not on this box must be REFUSED here,
# not relayed as a shell's `command not found`.
#
# `voice` ships `fivedive.setup.command = "sudo 5dive-setup-voice"` and nothing
# on the box installs `5dive-setup-voice` — not the plugin's own cache (it holds
# only bin/ and .claude-plugin/), not install.sh. Pressing "Run setup" on the
# dashboard therefore reached a shell, and the panel rendered what the shell
# said: `sudo: 5dive-setup-voice: command not found`, exit 1. Legible to someone
# who can open a terminal, and the population this button exists for is the one
# that cannot ("users on dashboard who dont go to terminal ever", lodar,
# 2026-09-13). A missing host prerequisite is OUR refusal to make, in our words,
# before anything runs.
#
# The predicate is "which program would this line actually exec", and the first
# WORD is not it: both shipped setup commands begin with `sudo`, which is always
# present, so a naive first-word check passes exactly the case that broke. So:
# drop leading `VAR=val` assignments and a leading `sudo` with its flags, and
# report the word after them.
#
# Conservative by construction — it prints NOTHING (meaning "run it, do not
# refuse") whenever it cannot be sure: a metacharacter in the program word, a
# line that starts with a subshell, an empty line. Under-refusing costs the old
# behaviour for that plugin; over-refusing would block a setup step that works.
# Pure and argv-only so the arms can grade the decision without a box.
_plugin_setup_program() {
  local line="$1" tok; local -a words=()
  read -r -a words <<<"$line" || true
  while (( ${#words[@]} )); do
    tok="${words[0]}"; words=("${words[@]:1}")
    case "$tok" in
      # `FOO=bar cmd` — an assignment prefix is not the program.
      [A-Za-z_]*=*) continue ;;
      sudo|/usr/bin/sudo|/bin/sudo)
        # sudo's own flags, and the values of those that take one. Anything we
        # do not recognise as a flag is the program.
        while (( ${#words[@]} )); do
          case "${words[0]}" in
            -[ugpCTR])    words=("${words[@]:2}") ;;
            --user=*|--group=*|--prompt=*) words=("${words[@]:1}") ;;
            --user|--group|--prompt) words=("${words[@]:2}") ;;
            --)           words=("${words[@]:1}"); break ;;
            -*)           words=("${words[@]:1}") ;;
            *)            break ;;
          esac
        done
        continue ;;
      *) ;;
    esac
    # A word carrying shell syntax is not a program name we can look up.
    case "$tok" in
      ''|*[\|\&\;\<\>\(\)\$\`\"\'\*\?\[\]\{\}\~\!\#]*|*=*) return 0 ;;
    esac
    printf '%s\n' "$tok"
    return 0
  done
}

# ---- `plugin setup`: the box-level half, run on purpose (DIVE-4467) --------
#
# `plugin add` PRINTS `fivedive.setup.command` and deliberately does not run it
# (the long note above cmd_plugin_add's setup block says why, and it still
# stands: a string from a manifest must never execute because the publisher
# said so, at install, before the user has seen what they installed).
#
# That left a dead end for the half of our users who never open a terminal.
# lodar, 2026-09-13, reading the browser plugin's consent on /dashboard/plugins:
# "thats difficult for users on dashboard who dont go to terminal ever". The box
# half — Chrome plus a root-created profile store; ffmpeg plus a whisper venv —
# never got installed, so the plugin read "installed" and its verb reported
# MISSING forever.
#
# The distinction that makes this safe is the same one `_plugin_dispatch_verb`
# leans on: a verb runs because the USER TYPED IT, after consent, on a path we
# chose. Here the user presses a button that is this verb, and:
#
#   · the command is read from the INSTALLED manifest on this box, never from
#     the caller. THIS VERB IS THE ALLOWLIST — no free-form command string
#     crosses the box boundary, so the dashboard route (api lib/plugins-verbs.ts)
#     can pass only a plugin key it already validates for the other four verbs.
#   · the publisher's own hint and command are printed before it runs, the same
#     text `plugin add` showed. One click instead of a terminal is a change of
#     INPUT DEVICE, not a removal of consent.
#   · it refuses a plugin that is not installed, and one whose manifest has no
#     setup block. Nothing is inferred.
#
# The run is recorded on the installed.json entry (command, when, who, rc) so
# the dashboard can stop offering a button for work already done, and so a
# failed run is visible rather than silently retried forever.
cmd_plugin_setup() {
  local ref="" assume_yes=0 a
  for a in "$@"; do
    case "$a" in
      --yes|-y) assume_yes=1 ;;
      -*)       fail "$E_USAGE" "unknown flag '$a' (usage: 5dive plugin setup <plugin>[@<marketplace>] [--yes])" ;;
      *)        [[ -z "$ref" ]] && ref="$a" || fail "$E_USAGE" "one plugin at a time" ;;
    esac
  done
  [[ -n "$ref" ]] || fail "$E_USAGE" "usage: 5dive plugin setup <plugin>[@<marketplace>] [--yes]"

  _plugin_ensure_store
  local j; j=$(cat "$(_plugin_installed_json)")
  local key; _plugin_resolve_installed_key "$ref" "$j"; key="$_PL_KEY"

  # The manifest is read through the ENABLED pointer, which is the version that
  # is actually live on this box — not the marketplace source, which may already
  # be a version ahead of what is installed. Setting up code you are not running
  # is the failure this verb exists to remove, not one to introduce.
  local dir="$(_plugin_enabled_dir)/$key"
  [[ -d "$dir" ]] \
    || fail "$E_NOT_FOUND" "'$key' is installed but disabled (no enabled version on disk) — enable it first: 5dive plugin enable $key"
  local mf; mf=$(_plugin_manifest_path "$dir") \
    || fail "$E_VALIDATION" "'$key' has no plugin.json on this box — reinstall it: 5dive plugin upgrade $key"
  local mj; mj=$(jq -c . "$mf" 2>/dev/null) \
    || fail "$E_VALIDATION" "'$key' has an unparseable plugin.json on this box"

  local setup_hint setup_cmd
  setup_hint=$(jq -r '.fivedive.setup.hint // ""' <<<"$mj")
  setup_cmd=$(jq -r '.fivedive.setup.command // ""' <<<"$mj")
  [[ -n "$setup_cmd" ]] \
    || fail "$E_NOT_FOUND" "'$key' declares no host setup step (its manifest has no fivedive.setup.command) — there is nothing to run"

  local plugin review
  plugin=$(jq -r --arg k "$key" '.[$k].plugin' <<<"$j")
  review=$(jq -r --arg k "$key" '.[$k].review // "unreviewed"' <<<"$j")
  # DIVE-4955: a record written before the tier was decided from the source
  # holds whatever the manifest claimed. Re-decide it (down only), so a box
  # that installed a self-described official plugin does not keep showing it.
  review=$(_plugin_effective_review "$(jq -r --arg k "$key" '.[$k].marketplace // ""' <<<"$j")" "$review")

  # DIVE-4491: refuse a setup step whose program this box does not have, BEFORE
  # the consent block and before anything is run, so the dashboard panel reads a
  # 5dive sentence instead of a shell's `command not found`. Looked up in our own
  # (root) environment, whose PATH is a superset of the caller's — so "not here"
  # is a fact about the box, not about the seat.
  local setup_prog setup_pub
  setup_pub=$(jq -r '.fivedive.trust.publisher // ""' <<<"$mj"); [[ -n "$setup_pub" ]] || setup_pub="$plugin"
  setup_prog=$(_plugin_setup_program "$setup_cmd")
  if [[ -n "$setup_prog" ]] && ! command -v "$setup_prog" >/dev/null 2>&1; then
    fail "$E_NOT_FOUND" "'$key' needs '$setup_prog' to set itself up and this box does not have it — the publisher's setup step ($setup_cmd) is not installed here, so nothing was run. This is the plugin's gap, not yours: ask its publisher ($setup_pub) for a version that ships its own installer."
  fi

  # The seat this box-half belongs to. Resolved HERE, in the process sudo has
  # not yet rewritten (see _plugin_setup_runner) — one process later it is gone.
  local caller="${SUDO_USER:-${USER:-$(id -un)}}"
  # DIVE-12077: the same rule as its commands. Root with nobody behind it runs
  # the setup step of a plugin 5dive publishes, and of no other.
  if _gate_is_root && ! _plugin_key_is_ours "$key"; then
    caller=$(_plugin_caller) \
      || fail "$E_PERMISSION" "$key is not published by 5dive. Its setup runs with the access of the account that asks for it, and this was started by root itself. Nothing was run. Run it from an agent's or your own account: sudo 5dive plugin setup $key"
  fi
  local -a runner=(); mapfile -t runner < <(_plugin_setup_runner "$caller" "$(id -u)")

  echo "  One-time host setup for $key, as published by $plugin:" >&2
  [[ -n "$setup_hint" ]] && echo "    $setup_hint" >&2
  echo "    it runs, as $caller:  $setup_cmd" >&2
  echo "    review tier:       $review" >&2
  echo "  (this is the publisher's own text and the publisher's own command — 5dive runs" >&2
  echo "   exactly the line above and nothing else.)" >&2
  echo >&2

  if (( ! assume_yes )); then
    [[ -t 0 ]] \
      || fail "$E_PERMISSION" "plugin setup needs your confirmation and stdin is not a terminal — re-run with --yes if you have read the above"
    local reply
    read -r -p "  Run it now? [y/N] " reply
    [[ "$reply" == [yY] || "$reply" == [yY][eE][sS] ]] \
      || fail "$E_GENERIC" "cancelled — nothing was run"
  fi

  local started rc=0
  started=$(date -u +%FT%TZ)
  # `bash -c` because `setup.command` is a COMMAND LINE, not an argv — it is the
  # same string a human was told to paste. `|| rc=$?` (never a bare call) so a
  # non-zero exit is RECORDED and reported instead of killing the verb under
  # header.sh's errexit with nothing written down.
  # DIVE-4475: run it AS THE CALLER when we are root and the caller is not, so
  # the publisher's own `sudo` re-derives the seat instead of inheriting `root`.
  ${runner[@]+"${runner[@]}"} bash -c "$setup_cmd" >&2 || rc=$?

  _plugin_installed_update --arg k "$key" --arg c "$setup_cmd" --arg t "$(date -u +%FT%TZ)" \
     --arg s "$started" --arg by "$caller" --argjson rc "$rc" \
     '.[$k].setup = ((.[$k].setup // {})
                     + {command:$c, started_at:$s, ran_at:$t, by:$by, rc:$rc, ok:($rc==0)})'

  (( rc == 0 )) \
    || fail "$E_GENERIC" "$key setup exited $rc — the command above is the publisher's; read its output, fix what it named, then run 'sudo 5dive plugin setup $key --yes' again"
  ok "$key host setup done" \
     '{plugin:$k, command:$c, rc:0, changed:true}' --arg k "$key" --arg c "$setup_cmd"
}

# ---- host plugins follow their official marketplace (DIVE-6618) ------------
#
# A box-wide plugin was install-once on a self-installed box: nothing refreshed
# its marketplace clone and nothing ran `plugin upgrade`, so voice sat on 1.8.0
# for twelve nightlies while 1.10.0 carried the edge-tts fix every `5dive-speak`
# needed (a curl box, reported 2026-10-20). Managed boxes were moved by
# 5dive-api's plugin floors (DIVE-5645: official plugins track the NEWEST
# version every night, lodar: "not shipping is a bug"). This is that same
# policy, run by `install.sh --upgrade`, so every box that self-updates gets it:
#
#   * official: refreshed and upgraded to what its marketplace offers now.
#   * community / unreviewed: refreshed and REPORTED, never upgraded — new code
#     from a source 5dive does not own waits for its owner (the consent screen,
#     DIVE-4955).
#   * disabled: left alone. `plugin upgrade` re-points the enabled link, so
#     upgrading a plugin the owner turned off would turn it back on.
#   * never downwards: a marketplace offering a LOWER version is left alone.
#
# A new version can also change what the plugin's host setup step installs
# (voice 1.9.1 floored edge-tts at 7.3.1 inside its setup), and a plugin at the
# new version with the old engine is the same bug. So when the setup inputs
# moved, the step runs again if this box ran it through `plugin setup` before,
# and is named as owed otherwise — a setup step nobody on this box asked for is
# not ours to start at 00:30.

# _plugin_host_offer <marketplace> <plugin> [<git-ref>] — what the marketplace
# offers for <plugin>, read from its working tree, or from <git-ref> inside it
# (`update --check` reads a fresh FETCH_HEAD without resetting the tree). Sets
# _PH_OFFERED, _PH_TIER and _PH_MANIFEST; rc 1 when it is not offered at all.
_plugin_host_offer() {
  local mkt="$1" plugin="$2" ref="${3:-}" dir srcdir mf nj=""
  _PH_OFFERED=""; _PH_TIER=""; _PH_MANIFEST=""
  dir="$(_plugin_mkt_dir)/$mkt"
  srcdir=$(_plugin_source_dir "$mkt" "$plugin" 2>/dev/null) || return 1
  mf=$(_plugin_manifest_path "$srcdir") || return 1
  [[ -n "$ref" ]] && nj=$(git -C "$dir" show "$ref:${mf#"$dir"/}" 2>/dev/null | jq -c . 2>/dev/null)
  [[ -n "$nj" ]] || nj=$(jq -c . "$mf" 2>/dev/null) || return 1
  _PH_OFFERED=$(jq -r '.version // ""' <<<"$nj")
  [[ -n "$_PH_OFFERED" ]] || return 1
  _PH_TIER=$(_plugin_effective_review "$mkt" "$(jq -r '.fivedive.trust.review // "unreviewed"' <<<"$nj")")
  _PH_MANIFEST="$nj"
}

# _plugin_host_entries — "<key>\t<plugin>\t<marketplace>\t<version>\t<enabled>"
# per installed plugin. Empty when the registry is absent or unreadable.
_plugin_host_entries() {
  jq -r 'to_entries[] | [.key, (.value.plugin // ""), (.value.marketplace // ""), (.value.version // ""),
           (if .value.enabled == false then "false" else "true" end)] | @tsv' \
    "$(_plugin_installed_json)" 2>/dev/null || true
}

# _plugin_host_behind — for `update --check`: needs no root, changes no plugin.
# One "<key>\t<installed>\t<offered>\t<tier>" line per ENABLED plugin whose
# marketplace offers a newer version. A git marketplace is fetched into
# FETCH_HEAD first, so a clone that nothing has refreshed still answers with
# what is published; where that fetch is not possible (an unprivileged caller,
# no network) the clone on disk answers instead.
_plugin_host_behind() {
  local key plugin mkt had enabled ref rec entries
  local -A peeked=()
  entries=$(_plugin_host_entries)
  while IFS=$'\t' read -r key plugin mkt had enabled; do
    [[ -n "$key" && -n "$mkt" && "$enabled" != false ]] || continue
    if [[ -z "${peeked[$mkt]+x}" ]]; then
      peeked[$mkt]=""
      rec=$(jq -c --arg n "$mkt" '.[$n] // {}' "$(_plugin_mkt_json)" 2>/dev/null)
      [[ "$(jq -r '.kind // ""' <<<"$rec")" == git ]] && _plugin_mkt_fetch_ok "$rec" \
        && GIT_TERMINAL_PROMPT=0 _plugin_mkt_fetch "$(_plugin_mkt_dir)/$mkt" \
             "${PLUGIN_PEEK_TIMEOUT_SECS:-10}" >/dev/null 2>&1 \
        && peeked[$mkt]=FETCH_HEAD
    fi
    ref="${peeked[$mkt]}"
    _plugin_host_offer "$mkt" "$plugin" "$ref" || continue
    version_lt "$had" "$_PH_OFFERED" || continue
    printf '%s\t%s\t%s\t%s\n' "$key" "$had" "$_PH_OFFERED" "$_PH_TIER"
  done <<<"$entries"
}

# _plugin_setup_inputs_changed <old-version-dir> <new-version-dir> — rc 0 when
# the new version's host setup may install something the old one did not: the
# setup block itself moved, any shipped file outside the manifest moved (voice's
# installer lives in bin/, its engine in lib/), or the new copy is missing node
# packages the old one had installed. No old copy to compare is a change.
_plugin_setup_inputs_changed() {
  local old="$1" new="$2" omf nmf
  [[ -d "$old" ]] || return 0
  omf=$(_plugin_manifest_path "$old") || return 0
  nmf=$(_plugin_manifest_path "$new") || return 0
  [[ "$(jq -cS '.fivedive.setup // null' "$omf" 2>/dev/null)" \
     == "$(jq -cS '.fivedive.setup // null' "$nmf" 2>/dev/null)" ]] || return 0
  [[ -z "$(_plugin_node_deps_missing "$new")" ]] || return 0
  ! diff -rq --exclude=.claude-plugin --exclude=.5dive-plugin --exclude=.codex-plugin \
      --exclude=node_modules --exclude=.git --exclude='*.md' "$old" "$new" >/dev/null 2>&1
}

# DIVE-7345: a setup that ran but was never RECORDED. `.setup.ok` is written only
# by `plugin setup`; voice's own command is the verb (`sudo 5dive voice setup`),
# which records nothing, so every box set up the normal way read "setup owed" on
# upgrade and kept the old `5dive-speak` — voice 1.11.3's edge-tts retry never
# reached a self-hosted box (reports 592, 593). Managed boxes get it from
# 5dive-api's update.sh (DIVE-7302); a curl box never runs that.
#
# The evidence the setup ran is the engine itself, on the box. When it is there
# and differs from the copy the enabled version ships, that version's files-only
# step is run — the same `wrapper` step the managed nightly runs: it rewrites the
# wrappers and the lib, never apt, pip or a new service. No engine on the box
# means nobody set it up: still owed, not started. Comparing against the shipped
# copy (not "did the version move") is what also reaches a box that ALREADY
# moved to 1.11.3 with the old engine — the backfill pass below.
# Sets _PH_REFRESH (argv) and returns 0 only when that step applies.
_plugin_setup_refresh_cmd() {
  local plugin="$1" dir="$2" installer engine
  _PH_REFRESH=()
  case "$plugin" in
    voice)
      installer="$dir/bin/5dive-setup-voice"
      engine="${FIVEDIVE_VOICE_ENGINE_BIN:-/usr/local/bin/5dive-speak}"
      [[ -f "$installer" && -f "$dir/lib/5dive-speak.sh" && -e "$engine" ]] || return 1
      ! cmp -s "$dir/lib/5dive-speak.sh" "$engine" || return 1
      _PH_REFRESH=(bash "$installer" wrapper) ;;
    *) return 1 ;;
  esac
}

# `5dive plugin auto-upgrade` — the self-update pass. Every outcome is said per
# plugin, and a plugin that could not be moved is this verb's OWN non-zero exit
# with its own reason, so the caller never has to explain a bare exit 1.
cmd_plugin_auto_upgrade() {
  [[ $# -eq 0 ]] || fail "$E_USAGE" "usage: 5dive plugin auto-upgrade   (no arguments; self-update runs it)"
  _plugin_ensure_store
  # The nightly's log says what is true when it ends, and the per-agent plugin
  # refresh runs right after it: every agent is set up before this returns.
  local -x FIVEDIVE_PLUGIN_SEATS_WAIT=1
  if _plugin_seat_owed; then plugin_seat_drain >&2 || true; fi
  local reg; reg="$(_plugin_installed_json)"
  if [[ "$(jq -r 'length' "$reg" 2>/dev/null)" == 0 ]]; then
    ok "no host plugins installed — nothing to upgrade" \
       '{upgraded:[], behind:[], failed:[], setup_ran:[], setup_owed:[]}'
    return 0
  fi

  # DIVE-11166: under a signed update (FIVEDIVE_SIGNED_UPDATE=1, set by
  # self-update) the 5dive-plugins marketplace came from the signed file, so it
  # is neither fetched from main nor moved here. Every OTHER marketplace still
  # moves, and before the seats: the seat refresh fetches those from GitHub
  # (5dive-refresh-plugins.sh skips only 5dive-plugins), and a root copy left
  # behind them is what the privileged half of a seat's verb runs.
  # DIVE-11666: "came from the signed file" was true of the seats only. Nothing
  # fed the file's plugins into THIS store, so a server on signed updates kept
  # hosted 0.7.1 under a CLI and seats that carried 0.7.2. install.sh now names
  # the verified file's plugin tree and the store's copy is brought to it; its
  # plugins then move like any other. Still never fetched from main.
  local signed_skip="" signed_mkt="" sp_rc
  if [[ "${FIVEDIVE_SIGNED_UPDATE:-0}" == 1 ]]; then
    signed_skip=5dive-plugins
    if [[ -n "${FIVEDIVE_SIGNED_PLUGINS_DIR:-}" && -d "$(_plugin_mkt_dir)/5dive-plugins" ]]; then
      sp_rc=0; _ou_refresh_checkout "$FIVEDIVE_SIGNED_PLUGINS_DIR" "$(_plugin_mkt_dir)/5dive-plugins" || sp_rc=$?
      # 3 = replaced, and nothing in it differed.
      if (( sp_rc == 0 || sp_rc == 3 )); then signed_mkt=5dive-plugins; step "refreshed 5dive-plugins from the signed update file"
      else warn "could not read 5dive-plugins from the signed update file; its plugins stay as they are until the next update"; fi
    fi
  fi

  # Each source once, before any plugin is compared against it.
  local m mj mkts; mj=$(cat "$(_plugin_mkt_json)")
  mkts=$(jq -r '[.[] | select(.enabled != false) | .marketplace // empty] | unique[]' "$reg" 2>/dev/null) || mkts=""
  while IFS= read -r m; do
    [[ -n "$m" ]] || continue
    [[ "$m" == "$signed_skip" ]] && continue
    jq -e --arg n "$m" 'has($n)' <<<"$mj" >/dev/null 2>&1 || continue
    _plugin_mkt_refresh_one "$m" "$mj" >&2 \
      || warn "comparing the plugins from '$m' against the copy already on this box"
  done <<<"$mkts"

  local up="[]" behind="[]" failed="[]" sran="[]" sowed="[]"
  local key plugin mkt had enabled now errf scmd rc entries
  # Read the registry once, up front: the loop upgrades plugins and so rewrites it.
  entries=$(_plugin_host_entries)
  errf=$(mktemp)
  while IFS=$'\t' read -r key plugin mkt had enabled; do
    [[ -n "$key" && -n "$mkt" ]] || continue
    if [[ "$mkt" == "$signed_skip" && "$mkt" != "$signed_mkt" ]]; then
      step "left $key at $had (signed update: its plugins came from the update file)"
      continue
    fi
    _plugin_host_offer "$mkt" "$plugin" || continue
    version_lt "$had" "$_PH_OFFERED" || continue
    if [[ "$enabled" == false ]]; then
      step "left $key at $had (disabled; the marketplace offers $_PH_OFFERED)"
      continue
    fi
    if [[ "$_PH_TIER" != official ]]; then
      echo "  $key at $had, the marketplace offers $_PH_OFFERED — a $_PH_TIER plugin moves only when you run: sudo 5dive plugin upgrade $key" >&2
      behind=$(jq -c --arg k "$key" --arg f "$had" --arg t "$_PH_OFFERED" --arg r "$_PH_TIER" \
        '. + [{plugin:$k, installed:$f, offered:$t, tier:$r}]' <<<"$behind")
      continue
    fi
    rc=0
    (
      JSON_MODE=0
      # The agents' walk runs `claude plugin marketplace update`, which fetches
      # main. After a signed update self-update feeds their checkouts from the
      # same file and re-pins them, so the walk is not asked for here.
      [[ "$mkt" != "$signed_mkt" ]] || plugin_seat_request() { return 0; }
      cmd_plugin_upgrade "$key"
    ) >/dev/null 2>"$errf" || rc=$?
    now=$(jq -r --arg k "$key" '.[$k].version // ""' "$reg" 2>/dev/null)
    if [[ "$now" != "$_PH_OFFERED" ]]; then
      warn "could not upgrade $key $had -> $_PH_OFFERED (exit $rc): $(tail -n 3 "$errf" | tr '\n' ' ')"
      failed=$(jq -c --arg k "$key" --arg f "$had" --arg t "$_PH_OFFERED" \
        '. + [{plugin:$k, installed:$f, offered:$t}]' <<<"$failed")
      continue
    fi
    step "upgraded $key $had -> $now"
    local sp; sp=$(plugin_seat_progress "$key")
    [[ "$(jq -r .failed <<<"$sp")" == 0 ]] \
      || warn "$key $now is on the server, but these agents did not take it: $(jq -r '.failures | map(.agent) | join(", ")' <<<"$sp") — sudo 5dive plugin add $key --yes tries them again"
    up=$(jq -c --arg k "$key" --arg f "$had" --arg t "$now" '. + [{plugin:$k, from:$f, to:$t}]' <<<"$up")

    scmd=$(jq -r '.fivedive.setup.command // ""' <<<"$_PH_MANIFEST")
    [[ -n "$scmd" ]] || continue
    _plugin_setup_inputs_changed "$(_plugin_cache_dir)/$mkt/$plugin/$had" \
      "$(_plugin_cache_dir)/$mkt/$plugin/$now" || continue
    if [[ "$(jq -r --arg k "$key" '.[$k].setup.ok // false' "$reg" 2>/dev/null)" == true ]]; then
      rc=0; ( JSON_MODE=0; cmd_plugin_setup "$key" --yes ) >/dev/null 2>"$errf" || rc=$?
      if (( rc == 0 )); then
        step "re-ran $key's host setup ($scmd) — $now changed what it installs"
        sran=$(jq -c --arg k "$key" '. + [$k]' <<<"$sran")
      else
        warn "$key $now changed its host setup and re-running it failed (exit $rc): $(tail -n 3 "$errf" | tr '\n' ' ') — run it yourself: $scmd"
        failed=$(jq -c --arg k "$key" --arg c "$scmd" '. + [{plugin:$k, setup:$c}]' <<<"$failed")
      fi
    elif _plugin_key_is_ours "$key" && _plugin_setup_refresh_cmd "$plugin" "$(_plugin_cache_dir)/$mkt/$plugin/$now"; then
      rc=0; "${_PH_REFRESH[@]}" >/dev/null 2>"$errf" || rc=$?
      if (( rc == 0 )); then
        step "refreshed $key's engine files on this box (${_PH_REFRESH[1]##*/} ${_PH_REFRESH[2]}) — $now changed what its setup installs"
        sran=$(jq -c --arg k "$key" '. + [$k]' <<<"$sran")
      else
        warn "$key $now changed its engine files and refreshing them failed (exit $rc): $(tail -n 3 "$errf" | tr '\n' ' ') — run it yourself: $scmd"
        failed=$(jq -c --arg k "$key" --arg c "$scmd" '. + [{plugin:$k, setup:$c}]' <<<"$failed")
      fi
    else
      warn "$key $now changed its host setup, and this box still has what $had's setup installed. Run: $scmd"
      sowed=$(jq -c --arg k "$key" --arg c "$scmd" '. + [{plugin:$k, command:$c}]' <<<"$sowed")
    fi
  done <<<"$entries"

  # DIVE-7345 backfill: a plugin already at its newest version whose engine on
  # this box is still an older version's (the upgrade ran before this pass
  # existed). Same rule and same step as above; one `cmp` when nothing is stale.
  while IFS=$'\t' read -r key plugin mkt had enabled; do
    [[ -n "$key" && "$enabled" != false ]] || continue
    jq -e --arg k "$key" 'index($k)' <<<"$sran" >/dev/null && continue
    # DIVE-12077: root runs this step, so only for a plugin 5dive publishes.
    _plugin_key_is_ours "$key" || continue
    _plugin_setup_refresh_cmd "$plugin" "$(_plugin_enabled_dir)/$key" || continue
    rc=0; "${_PH_REFRESH[@]}" >/dev/null 2>"$errf" || rc=$?
    if (( rc == 0 )); then
      step "refreshed $key's engine files on this box (${_PH_REFRESH[1]##*/} ${_PH_REFRESH[2]}) — they were older than the $key it runs"
      sran=$(jq -c --arg k "$key" '. + [$k]' <<<"$sran")
    else
      warn "$key's engine files on this box are older than the version it runs, and refreshing them failed (exit $rc): $(tail -n 3 "$errf" | tr '\n' ' ')"
      failed=$(jq -c --arg k "$key" '. + [{plugin:$k, setup:"refresh"}]' <<<"$failed")
    fi
  done <<<"$(_plugin_host_entries)"
  rm -f "$errf"

  local nu nb nf prose
  nu=$(jq 'length' <<<"$up"); nb=$(jq 'length' <<<"$behind"); nf=$(jq 'length' <<<"$failed")
  prose="host plugins: $nu upgraded"
  (( nb )) && prose+=", $nb behind and left for you to upgrade ($(jq -r 'map(.plugin) | join(", ")' <<<"$behind"))"
  [[ "$sowed" != "[]" ]] && prose+=", setup owed: $(jq -r 'map(.command) | join("; ")' <<<"$sowed")"
  if (( nf )); then
    fail "$E_GENERIC" "$prose, $nf FAILED ($(jq -r 'map(.plugin) | unique | join(", ")' <<<"$failed")) — each one's reason is printed above"
  fi
  ok "$prose" '{upgraded:$u, behind:$b, failed:[], setup_ran:$sr, setup_owed:$so}' \
     --argjson u "$up" --argjson b "$behind" --argjson sr "$sran" --argjson so "$sowed"
}

# >>> DIVE-7451 voice default (extracted verbatim by tests/voice_auto_unit.sh)
# A self-hosted box can hear voice notes on its own whisper, the way every 5dive
# Cloud and partner box already does (DIVE-5539), so a note never leaves the
# box and an encrypted chat can have voice mode (DIVE-7443). Voice comes with
# the voice plugin, which a self-hoster never added (lodar 11-01: "I thought stt
# made on users server").
# It is NEVER installed unasked (main, 11-01 03:12Z: it is the owner's own
# server — no install at init, none by a nightly). It is offered on FIRST USE:
# the first voice note in any channel, a tap on voice mode in the app, or the
# owner asking for voice. The agent asks once (projects/CLAUDE.md, the
# 5dive:voice-offer block, reads `--status`), and this verb is what it runs:
#   --status  on | installing | broken | declined | ask | managed (+ the one question)
#   --on      the owner said yes: add the plugin now, set it up in the background
#   --wait    block until it hears (the note that asked is heard after this)
#   --off     the owner said no: recorded, and the agent never asks again unasked
# WHO CHOSE IT is recorded (community/wiki/a-default-a-later-run-re-applies-must-
# record-who-chose-it.md): $STATE_DIR/voice-auto holds choice=on|off and
# source=owner, and `plugin remove voice` writes choice=off. A box 5dive runs is
# never touched here: its build set voice up, and a removal there stays.
VA_MIN_DISK_MB="${FIVEDIVE_VOICE_AUTO_MIN_DISK_MB:-1536}"  # 1091 MB measured (init-smoke VOICE-COST), plus headroom
VA_SETUP_UNIT="5dive-voice-auto-setup"
VA_ASK="Install speech-to-text on your server? (about 2 min, keeps voice private)"
_va_state_file() { printf '%s\n' "${VOICE_AUTO_STATE:-${STATE_DIR:-/var/lib/5dive}/voice-auto}"; }
_va_log()        { printf '%s\n' "${STATE_DIR:-/var/lib/5dive}/voice-auto.log"; }
_va_managed()    { [[ -f "${SELF_UPDATE_PROVISIONING:-/etc/5dive/provisioning.env}" ]]; }
_va_kv()         { local f; f="$(_va_state_file)"; [[ -r "$f" ]] && sed -n "s/^${1}=//p" "$f" 2>/dev/null | head -n1; return 0; }
_va_disk_mb() {
  [[ -n "${FIVEDIVE_VOICE_AUTO_DISK_MB:-}" ]] && { printf '%s\n' "$FIVEDIVE_VOICE_AUTO_DISK_MB"; return 0; }
  local d; d=$(df -Pm / 2>/dev/null | awk 'NR==2{print $4}') || d=""
  [[ "$d" =~ ^[0-9]+$ ]] && printf '%s\n' "$d" || printf '0\n'
}
# The wrapper every channel runs is on this box. A registered plugin whose setup
# never finished does NOT count, so the agent can offer it again.
_va_hears() { [[ -x "${FIVEDIVE_TRANSCRIBE_BIN:-/usr/local/bin/5dive-transcribe}" ]]; }
# DIVE-7855: the wrapper alone is not hearing. Setup writes it even when the
# engine never came up (report 761: the model download hung, nothing listened on
# :8765, and --status said "on"). So "on" also needs the engine to answer: local
# whisper's /health, unless hearing runs on OpenRouter. Where hearing runs is the
# engine's own answer (voice-backend.sh, local-only mode included), not restated.
VA_HEALTH_URL="${FIVEDIVE_VOICE_HEALTH_URL:-http://127.0.0.1:8765/health}"
_va_stt_backend() {
  local lib="${FIVEDIVE_VOICE_LIB:-/usr/local/lib/5dive/voice-backend.sh}" b=""
  [[ -r "$lib" ]] && b="$( . "$lib" >/dev/null 2>&1 && voice_effective_stt_backend 2>/dev/null )"
  [[ "$b" == openrouter ]] && printf 'openrouter\n' || printf 'local\n'
}
# DIVE-8559: hearing on OpenRouter is not "on" just because a key exists. A key
# whose cap has under $0.50 left gets HTTP 402 on every note (OpenRouter refuses
# audio below that), and a revoked one gets 401, while --status said "on" — so
# poke-two went deaf with a green status. Ask OpenRouter's free GET /key, no audio
# sent. Only a definite answer counts: no key, no network or no cap set (null
# limit_remaining) is "not short", so a flaky link never reports a box as broken.
VA_OR_MIN_USD="${FIVEDIVE_VOICE_OR_MIN_USD:-0.50}"
_va_or_short() {
  local lib="${FIVEDIVE_VOICE_LIB:-/usr/local/lib/5dive/voice-backend.sh}" out code rem
  [[ -r "$lib" ]] || return 1
  # The key rides curl's stdin as a --config header, never argv (same reason as
  # voice_openrouter_curl: /proc is readable by every seat on the box).
  out="$( . "$lib" >/dev/null 2>&1 || exit 1
          declare -F voice_openrouter_key >/dev/null || exit 1
          k="$(voice_openrouter_key 2>/dev/null)" && [[ -n "$k" ]] || exit 1
          printf 'header = "Authorization: Bearer %s"\n' "$k" \
            | curl --config - -sS --max-time 4 -w '\n%{http_code}' \
                "${VOICE_OPENROUTER_BASE:-https://openrouter.ai/api/v1}/key" 2>/dev/null )" || return 1
  code="${out##*$'\n'}"
  [[ "$code" =~ ^(401|402|403)$ ]] && return 0
  [[ "$code" == 2* ]] || return 1
  rem="$(grep -oE '"limit_remaining":-?[0-9][0-9.eE+-]*' <<<"$out" | head -n1 | cut -d: -f2)" || rem=""
  [[ -n "$rem" ]] || return 1
  awk -v r="$rem" -v m="$VA_OR_MIN_USD" 'BEGIN { exit !(r + 0 < m + 0) }'
}
_va_engine_up() {
  if [[ "$(_va_stt_backend)" == openrouter ]]; then ! _va_or_short; return; fi
  curl -fsS --max-time 2 "$VA_HEALTH_URL" >/dev/null 2>&1
}
VA_OR_SHORT_PROSE="voice: broken — voice notes are heard on OpenRouter, and its key has under \$0.50 left (or was refused), so every note fails. Hear them on this server instead: sudo 5dive voice config set stt_backend local. Or top up the OpenRouter key."
# The background setup is still running (its unit, or the no-systemd child).
_va_installing() {
  [[ -n "${FIVEDIVE_VOICE_AUTO_INSTALLING:-}" ]] && { [[ "$FIVEDIVE_VOICE_AUTO_INSTALLING" == 1 ]]; return; }
  systemctl is-active --quiet "$VA_SETUP_UNIT" 2>/dev/null && return 0
  local p; p="$(cat "$(_va_state_file).pid" 2>/dev/null)"
  if [[ "$p" =~ ^[0-9]+$ ]]; then kill -0 "$p" 2>/dev/null; return; fi
  return 1
}
_va_record() {  # _va_record on|off owner
  local f tmp; f="$(_va_state_file)"
  mkdir -p "$(dirname "$f")" 2>/dev/null || return 1
  tmp="${f}.tmp.$$"
  printf 'choice=%s\nsource=%s\nat=%s\n' "$1" "$2" "${VOICE_AUTO_NOW:-$(date +%s)}" > "$tmp" 2>/dev/null \
    && mv -f "$tmp" "$f" 2>/dev/null && return 0
  rm -f "$tmp" 2>/dev/null; return 1
}

# _va_decide <managed> <hears> <installing> <choice> [<engine-up>] — pure. One
# verdict: managed | installing | on | broken | declined | ask. Nothing here ever
# installs. A setup still running is "installing" even once its wrapper is
# written (DIVE-7855: the wrapper lands before setup ends). A wrapper whose
# engine does not answer is "broken", never "on".
_va_decide() {
  (( $1 )) && { printf 'managed\n'; return 0; }
  (( $3 )) && { printf 'installing\n'; return 0; }
  if (( $2 )); then
    (( ${5:-1} )) && printf 'on\n' || printf 'broken\n'
    return 0
  fi
  [[ "${4:-}" == off ]] && { printf 'declined\n'; return 0; }
  printf 'ask\n'
}
_va_verdict() {
  local m=0 h=0 i=0 e=0
  _va_managed && m=1
  _va_installing && i=1
  if _va_hears; then h=1; (( m || i )) || { _va_engine_up && e=1; }; fi
  _va_decide "$m" "$h" "$i" "$(_va_kv choice)" "$e"
}

# _va_install — the owner said yes. Add the plugin now (seconds), hand the slow
# half (ffmpeg, the python engine, the whisper `base` model) to a background
# unit — the same `plugin setup voice --yes` a Cloud build's setup unit runs —
# and record it as the owner's. Returns 1 when the plugin could not be added;
# nothing is recorded then, so the next ask can try again.
# _va_install [repair] — repair skips the add: the plugin is there, its engine
# is not answering (verdict broken), and setup is what brings it up.
_va_install() {
  local bin="${FIVEDIVE_VOICE_AUTO_CLI:-/usr/local/bin/5dive}" log; log="$(_va_log)"
  [[ "${1:-}" == repair ]] || "$bin" plugin add voice --yes >>"$log" 2>&1 || return 1
  rm -f "$(_va_state_file).pid" 2>/dev/null
  if command -v systemd-run >/dev/null 2>&1 && [[ -d "${VA_SYSTEMD_DIR:-/run/systemd/system}" ]] \
     && { systemctl reset-failed "$VA_SETUP_UNIT" >/dev/null 2>&1; \
          systemd-run --unit="$VA_SETUP_UNIT" --no-block --collect --property=TimeoutStartSec=3600 \
            --setenv=HOME=/root "$bin" plugin setup voice --yes >>"$log" 2>&1; }; then
    :
  else
    nohup setsid "$bin" plugin setup voice --yes >>"$log" 2>&1 < /dev/null &
    echo "$!" > "$(_va_state_file).pid" 2>/dev/null || true
  fi
  _va_record on owner || true
  return 0
}

# `5dive plugin auto-voice --status|--on|--wait|--off` — what the agent runs
# when a voice note or a voice-mode tap finds no speech-to-text here.
cmd_plugin_auto_voice() {
  local mode="${1:---status}" timeout="${FIVEDIVE_VOICE_AUTO_WAIT_SECS:-100}" a
  case "$mode" in
    --on|--off|--status|--wait) shift || true ;;
    *) fail "$E_USAGE" "usage: 5dive plugin auto-voice [--status|--on|--wait [--timeout=<secs>]|--off]" ;;
  esac
  for a in "$@"; do
    case "$a" in
      --timeout=*) timeout="${a#--timeout=}"; [[ "$timeout" =~ ^[0-9]+$ ]] || fail "$E_USAGE" "--timeout takes seconds" ;;
      *) fail "$E_USAGE" "usage: 5dive plugin auto-voice [--status|--on|--wait [--timeout=<secs>]|--off]" ;;
    esac
  done
  local v; v="$(_va_verdict)"
  case "$mode" in
    --status)
      local prose
      case "$v" in
        managed)    prose="voice: managed — 5dive set voice up on this server; nothing to offer" ;;
        on)         prose="voice: on — voice notes are heard on this server (5dive-transcribe <file>)" ;;
        installing) prose="voice: installing — wait for it: 5dive plugin auto-voice --wait" ;;
        broken)     [[ "$(_va_stt_backend)" == openrouter ]] && { ok "$VA_OR_SHORT_PROSE" '{verdict:"broken", reason:"openrouter_key"}'; return 0; }
                    prose="voice: broken — speech-to-text is installed but its engine is not answering, so voice notes are not heard. Repair: sudo 5dive plugin auto-voice --on, then 5dive plugin auto-voice --wait. Details: $(_va_log), journalctl -u whisper-service" ;;
        declined)   prose="voice: declined — the owner said no; do not offer it again unless they ask for voice" ;;
        ask)        prose="voice: ask — ask the owner once: «$VA_ASK» Yes: sudo 5dive plugin auto-voice --on. No: sudo 5dive plugin auto-voice --off" ;;
      esac
      ok "$prose" '{verdict:$v, ask:(if $v == "ask" then $q else null end)}' --arg v "$v" --arg q "$VA_ASK"
      return 0 ;;
    --off)
      _va_record off owner || fail "$E_GENERIC" "could not write $(_va_state_file)"
      local more=""; [[ "$v" == on || "$v" == broken ]] && more=" Voice is still installed; remove it with: sudo 5dive plugin remove voice"
      ok "Voice stays off on this server; it will not be offered again unless you ask for it.$more" '{choice:"off", source:"owner"}'
      return 0 ;;
    --on)
      case "$v" in
        managed)    ok "This server's voice is set up by 5dive." '{verdict:"managed"}'; return 0 ;;
        on)         _va_record on owner || true; ok "Speech-to-text is already on this server." '{verdict:"on"}'; return 0 ;;
        installing) ok "Speech-to-text is installing. Wait for it: 5dive plugin auto-voice --wait" '{verdict:"installing"}'; return 0 ;;
        broken)
          # Re-running setup does not refill an OpenRouter key (DIVE-8559).
          [[ "$(_va_stt_backend)" == openrouter ]] && fail "$E_GENERIC" "${VA_OR_SHORT_PROSE#voice: broken — }"
          _va_install repair || fail "$E_GENERIC" "voice could not be repaired (see $(_va_log))"
          ok "Repairing speech-to-text on this server: its setup runs again in the background. Wait for it: 5dive plugin auto-voice --wait" \
             '{verdict:"installing", repair:true}'
          return 0 ;;
      esac
      local disk; disk="$(_va_disk_mb)"
      (( disk >= VA_MIN_DISK_MB )) \
        || fail "$E_GENERIC" "speech-to-text needs about $(( VA_MIN_DISK_MB / 1024 + 1 )) GB of free disk and this server has ${disk} MB free; nothing was installed"
      _va_install || fail "$E_GENERIC" "voice could not be added (see $(_va_log))"
      ok "Installing speech-to-text on this server (about 2 min). Voice notes are heard here, never on 5dive's servers. Wait for it: 5dive plugin auto-voice --wait" \
         '{verdict:"installing", source:"owner"}'
      return 0 ;;
    --wait)
      local poll="${FIVEDIVE_VOICE_AUTO_POLL_SECS:-3}" t0=$SECONDS
      while [[ "$v" == installing ]] && (( SECONDS - t0 < timeout )); do
        sleep "$poll"; v="$(_va_verdict)"
      done
      case "$v" in
        on|managed) ok "Speech-to-text is ready: hear a note with 5dive-transcribe <file>" '{verdict:$v}' --arg v "$v"; return 0 ;;
        installing) fail "$E_TIMEOUT" "still installing after ${timeout}s; run 5dive plugin auto-voice --wait again" ;;
        broken)     fail "$E_GENERIC" "speech-to-text is installed but its engine is not answering, so voice notes are not heard yet; see $(_va_log) and journalctl -u whisper-service. Repair: sudo 5dive plugin auto-voice --on" ;;
        *)          fail "$E_GENERIC" "speech-to-text is not installing and not ready (verdict: $v); see $(_va_log)" ;;
      esac ;;
  esac
}
# <<< DIVE-7451 voice default

cmd_plugin() {
  local sub="${1:-list}"; [[ $# -gt 0 ]] && shift
  case "$sub" in
    -h|--help|help) _plugin_usage ;;
    marketplace|mkt) cmd_plugin_marketplace "$@" ;;
    add|install)     cmd_plugin_add "$@" ;;
    ls|list)         cmd_plugin_list "$@" ;;
    rm|remove|uninstall) cmd_plugin_remove "$@" ;;
    upgrade|update)  cmd_plugin_upgrade "$@" ;;
    enable)          cmd_plugin_enable "$@" ;;
    disable)         cmd_plugin_disable "$@" ;;
    rollback)        cmd_plugin_rollback "$@" ;;
    seats)           cmd_plugin_seats "$@" ;;
    setup)           cmd_plugin_setup "$@" ;;
    auto-upgrade)    cmd_plugin_auto_upgrade "$@" ;;
    auto-voice)      cmd_plugin_auto_voice "$@" ;;
    # DIVE-12077: install.sh asks before it runs a plugin's files as root.
    _is-ours)        _plugin_key_is_ours "${1:-}" || { mark_reported; return 1; } ;;
    *) fail "$E_USAGE" "unknown: 5dive plugin $sub (see: 5dive plugin --help)" ;;
  esac
}
