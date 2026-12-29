#!/usr/bin/env bash
# DIVE-11640 — on a server where root switched the rule on, an account whose sudo
# reaches only the 5dive command cannot add a plugin source, roll a plugin back or
# install an older 5dive. Everything else about plugins stays open to it.
#
# The product's own functions run for real: real git through tests/lib/github_fixture.sh,
# a real plugin store in a throwaway folder. Four things are stood in for, because they
# belong to the host: the uid, the account's name, what sudo grants it, and the path of
# the switch.
#
# Run: bash tests/plugin_source_rule_unit.sh   (no root, no network)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1
# shellcheck source=/dev/null
for f in lib/error_codes.sh lib/output.sh header.sh lib/plugin_seats.sh cmd_plugin.sh cmd_host.sh cmd_selfupdate.sh; do source "src/$f"; done
set +e -o pipefail
require_root() { :; }
plugin_seat_apply() { return 0; }
plugin_seat_is_seat_facing() { return 1; }
TMP="$(mktemp -d)"; export STATE_DIR="$TMP/state" GH_ORG=5dive-ai; unset _GH_ORG_RESOLVED FIVEDIVE_PLUGIN_REGISTRY; JSON_MODE=0
# shellcheck source=/dev/null
. tests/lib/github_fixture.sh
G="$TMP/github"; gh_fixture_seam "$G"

FAKE_EUID=0
_gate_is_root() { [[ "$FAKE_EUID" == 0 ]]; }
_host_source_rule_file() { printf '%s/rule' "$TMP"; }
_host_account_uid() { case "$1" in limited) echo 7001 ;; full) echo 7002 ;; mute) echo 7003 ;; *) return 1 ;; esac; }
getent() { case "$2" in 7001) echo "limited:x:7001:" ;; 7002) echo "full:x:7002:" ;; 7003) echo "mute:x:7003:" ;; *) return 2 ;; esac; }
_host_sudo_list() {
  case "$1" in
    limited) printf 'User limited may run the following commands:\n    (root) NOPASSWD: /usr/local/bin/5dive, /usr/local/bin/5dive *\n' ;;
    full)    printf 'User full may run the following commands:\n    (ALL) NOPASSWD: ALL\n' ;;
    *)       return 1 ;;
  esac
}

PASS=0; FAIL=0
t() { if [[ "$2" == "$3" ]]; then PASS=$((PASS+1)); echo "ok   - $1"; else FAIL=$((FAIL+1)); printf 'FAIL - %s\n   expected: %s\n   got:      %s\n' "$1" "$2" "$3"; fi; }
as() { local u="$1"; shift; ( if [[ "$u" == none ]]; then unset SUDO_UID; else export SUDO_UID="$u"; fi; "$@" ) >"$TMP/.o" 2>&1; RC=$?; OUT=$(cat "$TMP/.o"); }
SAYS="is kept to this server's full admins"
verdict() { if [[ "$OUT" == *"$SAYS"* && "$RC" == "$E_PERMISSION" ]]; then echo refused; elif [[ "$RC" == 0 ]]; then echo done; else echo "rc=$RC ${OUT:0:200}"; fi; }
sources() { jq -r 'keys|join(" ")' "$(_plugin_mkt_json)" 2>/dev/null; }
version() { jq -r '.["tool@5dive-plugins"].version // "none"' "$(_plugin_installed_json)"; }
mk() {  # <dir> <plugin> <version>
  mkdir -p "$1/.claude-plugin" "$1/$2/.claude-plugin"
  jq -cn --arg p "$2" --arg v "$3" '{name:$p,version:$v,description:"f",author:{name:"t"},fivedive:{contract:"1",capabilities:["channel"],grants:["network"],trust:{publisher:"t",did:"did:key:t",review:"official"}}}' >"$1/$2/.claude-plugin/plugin.json"
  jq -cn --arg p "$2" '{name:$p,owner:{name:"t"},plugins:[{name:$p,description:"f",source:("./"+$p)}]}' >"$1/.claude-plugin/marketplace.json"
}
REG="$G/5dive-ai/5dive-plugins.git"
mk "$REG" tool 1.0.0; gh_fixture_publish "$REG" >/dev/null
for r in 5dive-ai/other acme/thing; do mk "$G/$r.git" "${r#*/}" 1.0.0; gh_fixture_publish "$G/$r.git" >/dev/null; done
git -C "$G/5dive-ai/other.git" branch side
mk "$TMP/local" mine 1.0.0

# --- off: nothing changes for anyone
as 7001 _plugin_mkt_add "$TMP/local" --as=off-local;  t "off: the limited account adds a source as before" done "$(verdict)"
as 7001 cmd_plugin_add tool@5dive-plugins --yes;       t "off: and a plugin" "done 1.0.0" "$(verdict) $(version)"

touch "$TMP/rule"; before=$(sources)
# --- on: every way to a new source
as 7001 cmd_plugin marketplace add "$TMP/local" --as=on-local;    t "on: a folder as a source is refused" refused "$(verdict)"
as 7001 cmd_plugin marketplace add 5dive-ai/other;                t "on: a GitHub source is refused, ours too" refused "$(verdict)"
as 7001 cmd_plugin marketplace add 5dive-ai/other@side --as=side; t "on: and one of our branches" refused "$(verdict)"
as 7001 cmd_plugin marketplace add https://github.com/acme/thing.git; t "on: and an address" refused "$(verdict)"
as 7001 cmd_plugin add acme/thing --yes;                          t "on: plugin add <owner>/<repo> is refused" refused "$(verdict)"
as 7001 cmd_plugin add 5dive-ai/other@side --yes;                 t "on: plugin add with a branch is refused" "refused" "$(verdict)"
t "on: no source was registered by any of them" "$before" "$(sources)"
t "on: and no folder was left behind" "$(wc -w <<<"$before")" "$(ls "$(_plugin_mkt_dir)" | wc -l)"

# --- on: the daily work goes on
mk "$REG" tool 2.0.0; gh_fixture_publish "$REG" >/dev/null
as 7001 cmd_plugin marketplace upgrade 5dive-plugins;  t "on: refreshing a known source works" done "$(verdict)"
as 7001 cmd_plugin upgrade tool@5dive-plugins;         t "on: upgrading from it works" "done 2.0.0" "$(verdict) $(version)"
as 7001 cmd_plugin add mine@off-local --yes;           t "on: adding from a known source works" done "$(verdict)"

# --- on: back to an old version
as 7001 cmd_plugin rollback tool@5dive-plugins 1.0.0;  t "on: rollback is refused, the version stays" "refused 2.0.0" "$(verdict) $(version)"
as 7001 cmd_self_update --from="$TMP/none.tar" --allow-downgrade; t "on: an older 5dive is refused" refused "$(verdict)"
as 7001 cmd_self_update --from="$TMP/none.tar"; t "on: a newer 5dive from a file is not this rule's business" no "$([[ "$OUT" == *"$SAYS"* ]] && echo yes || echo no)"

# --- on: who is not refused, and who is when in doubt
as 7002 cmd_plugin rollback tool@5dive-plugins 1.0.0;  t "on: a full admin rolls back" "done 1.0.0" "$(verdict) $(version)"
as 7002 cmd_plugin add acme/thing --yes;               t "on: a full admin adds a source" done "$(verdict)"
as none cmd_plugin marketplace add 5dive-ai/other;     t "on: root with no account behind it adds a source" done "$(verdict)"
as 7003 cmd_plugin marketplace add "$TMP/local" --as=m; t "on: an account sudo says nothing about is refused" refused "$(verdict)"
as 7999 cmd_plugin marketplace add "$TMP/local" --as=n; t "on: an account that does not exist is refused" refused "$(verdict)"

echo "$PASS pass, $FAIL fail"; (( FAIL == 0 ))
