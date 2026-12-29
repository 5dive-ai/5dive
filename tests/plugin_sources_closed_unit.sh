#!/usr/bin/env bash
# DIVE-12028 — the materialised plugin sources stay closed to the group.
#
# Root runs git in $STATE_DIR/plugins/marketplaces/<name> at the nightly refresh.
# Clones made while /etc/gitconfig said core.sharedRepository=group carry that
# value in their OWN config, which beats the host's, so every refresh wrote the
# folder open again and any seat in the group could plant a hook, a config line
# or an object that root then ran or installed.
#
# Real git clones, everything under umask 002 (what root's nightly has).
# [D] = red without the fix. [C] = a control, green on both trees.
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."

# shellcheck source=/dev/null
source src/lib/error_codes.sh
# shellcheck source=/dev/null
source src/lib/output.sh
# shellcheck source=/dev/null
source src/header.sh
# shellcheck source=/dev/null
source src/lib/offline_update.sh
# shellcheck source=/dev/null
source src/cmd_plugin.sh
source src/lib/actor.sh; source src/cmd_host.sh  # _host_source_rule_check (DIVE-11640)
# shellcheck source=/dev/null
source src/cmd_selfupdate.sh
set +e -o pipefail

require_root() { :; }
plugin_seat_apply() { return 0; }
plugin_seat_is_seat_facing() { return 1; }

TMP="$(mktemp -d)"
export STATE_DIR="$TMP/state"
unset FIVEDIVE_PLUGIN_REGISTRY
export GH_ORG=5dive-ai; unset _GH_ORG_RESOLVED
JSON_MODE=0
umask 002

PASS=0; FAIL=0
t() { if [[ "$2" == "$3" ]]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); printf 'FAIL: %s\n   expected: %s\n   got:      %s\n' "$1" "$2" "$3"; fi; }

# shellcheck source=/dev/null
. tests/lib/github_fixture.sh
G="$TMP/github"
gh_fixture_seam "$G"
# The host value the old clones were made under.
command git config --global core.sharedRepository group

publish() { # <repo> <version>
  local d="$G/5dive-ai/$1.git"
  mkdir -p "$d/.claude-plugin" "$d/$1/.claude-plugin"
  jq -cn --arg p "$1" --arg v "$2" '{name:$p, version:$v, description:"f"}' > "$d/$1/.claude-plugin/plugin.json"
  jq -cn --arg p "$1" '{name:$p, owner:{name:"t"}, plugins:[{name:$p, source:("./"+$p)}]}' > "$d/.claude-plugin/marketplace.json"
  gh_fixture_publish "$d" >/dev/null
}
M="$STATE_DIR/plugins/marketplaces"
writable() { find "$1" ! -type l -perm /022 | wc -l; }
shared()   { git config --file "$1/.git/config" core.sharedRepository; }
version()  { jq -r .version "$M/$1/$1/.claude-plugin/plugin.json"; }
# What the five sources on our own host looked like.
reopen()   { git config --file "$1/.git/config" core.sharedRepository 1; chmod -R g+w "$1"; }

publish 5dive-plugins 1.0.0
publish src 1.0.0

# --- a new clone starts closed ------------------------------------------------
( _plugin_mkt_add 5dive-ai/src --as=src ) >/dev/null 2>&1
t "A1 [C] both sources were cloned" "1.0.0|1.0.0" "$(version 5dive-plugins)|$(version src)"
t "A2 [D] marketplace add leaves nothing writable, pinned" "0|0644" "$(writable "$M/src")|$(shared "$M/src")"
t "A3 [D] the registry's own clone too" "0|0644" "$(writable "$M/5dive-plugins")|$(shared "$M/5dive-plugins")"

# --- the refresh closes an open one, and it stays closed ----------------------
reopen "$M/src"
t "B1 [C] the fixture is open before the refresh" "yes|1" "$( (( $(writable "$M/src") > 10 )) && echo yes)|$(shared "$M/src")"
publish src 1.1.0
( _plugin_mkt_refresh_one src ) >/dev/null 2>&1
t "B2 [C] the refresh brought the new version" "1.1.0" "$(version src)"
t "B3 [D] ...and ended with 0 writable" "0" "$(writable "$M/src")"
publish src 1.2.0
( _plugin_mkt_refresh_one src ) >/dev/null 2>&1
t "B4 [D] a second refresh keeps it at 0" "1.2.0|0" "$(version src)|$(writable "$M/src")"

# --- update --check's fetch closes it too -------------------------------------
reopen "$M/src"
jq -n '{"src@src":{plugin:"src", marketplace:"src", version:"1.2.0", enabled:true}}' > "$(_plugin_installed_json)"
publish src 1.3.0
HB=$(_plugin_host_behind 2>/dev/null)
t "C1 [C] the check still sees the published version" "1.3.0" "$(cut -f3 <<<"$HB")"
t "C2 [D] ...and left nothing writable" "0" "$(writable "$M/src")"

# --- what was planted before the close does not run ---------------------------
printf '#!/bin/sh\ntouch %s\n' "$TMP/hook-ran" > "$M/src/.git/hooks/reference-transaction"
printf '#!/bin/sh\ntouch %s\n' "$TMP/fsmon-ran" > "$TMP/fsmon"
chmod +x "$M/src/.git/hooks/reference-transaction" "$TMP/fsmon"
git config --file "$M/src/.git/config" core.fsmonitor "$TMP/fsmon"
( _plugin_mkt_refresh_one src ) >/dev/null 2>&1
t "D1 [C] the refresh still works" "1.3.0" "$(version src)"
t "D2 [D] a planted hook did not run" "no" "$([[ -e "$TMP/hook-ran" ]] && echo yes || echo no)"
t "D3 [D] a planted fsmonitor did not run" "no" "$([[ -e "$TMP/fsmon-ran" ]] && echo yes || echo no)"

# --- a fetch that FAILS still creates FETCH_HEAD, by umask alone ---------------
# (5dive-phone on our own host: its branch was deleted upstream.)
reopen "$M/src"; rm -f "$M/src/.git/FETCH_HEAD"
git config --file "$M/src/.git/config" remote.origin.fetch +refs/heads/gone:refs/remotes/origin/gone
( _plugin_mkt_refresh_one src ) >/dev/null 2>&1; rc=$?
t "F1 [C] the refresh reports the failure and the source stays" "1|1.3.0" "$rc|$(version src)"
t "F2 [D] ...and left nothing writable, FETCH_HEAD included" "0|644" "$(writable "$M/src")|$(stat -c %a "$M/src/.git/FETCH_HEAD")"

# --- a local folder source ----------------------------------------------------
mkdir -p "$TMP/loc/p/.claude-plugin"; echo '{"name":"p","version":"1"}' > "$TMP/loc/p/.claude-plugin/plugin.json"
( _plugin_mkt_add "$TMP/loc" --as=loc ) >/dev/null 2>&1
t "E1 [D] a copied local source starts closed" "0" "$(writable "$M/loc")"
( _plugin_mkt_refresh_one loc ) >/dev/null 2>&1
t "E2 [D] ...and stays closed after a refresh" "0" "$(writable "$M/loc")"
t "E3 [C] the owner's own folder is left alone" "yes" "$( (( $(writable "$TMP/loc") > 0 )) && echo yes)"

echo "plugin_sources_closed: $PASS passed, $FAIL failed"
(( FAIL == 0 ))
