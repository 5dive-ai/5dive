#!/usr/bin/env bash
# DIVE-12039: the owner chooses which agents can use a key.
#
# THE DEFECT: every saved key went into tools.sh, which every agent's shell
# loads, so one printed environment (an `at` job stores all of it) gave away
# every key on the server, a payment login among them.
#
#   R  tool set / secret write with --agents: one file per key, exactly those
#      readers, nothing box-wide; bad names refused with nothing written
#   K  a key that was limited stays limited when it is replaced; a key that was
#      for everyone before still is (no migration)
#   G  grant / revoke / --only / all, from each of the three stores; the revoke
#      names the agent that still holds the key
#   L  tool ls says who, never a value; a seat outside the list sees "not for you"
#   N  a gate: no --agents goes to the asker's team, --agents to those, all to all
#   P  the nightly pass puts back a file or a folder something else opened or shut
#   S  the shim install.sh writes sources a limited key only where it is readable
#   M  mutants: the keep-limited rule and the ACL repair are load-bearing
#
# COVERAGE LIMIT: no unix users are made (that needs root): chown/setfacl/getfacl
# are seams that record. Real users and ACLs: tests/key_readers_root.sh.
#
# Run: bash tests/key_readers_unit.sh   (no root, no network)
# TIER: nightly — 17s measured (one jq per key and per tool row): the PR core has
# no room for it; full-sweep runs it on every PR touching src/.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.." || exit 1
TMP=$(mktemp -d /tmp/key-readers.XXXXXX); TMP=$(readlink -f "$TMP")
trap 'rc=$?; rm -rf "${TMP:?}"; echo "HARNESS-RC=$rc"' EXIT
export FIVEDIVE_CONNECTOR_DIR="$TMP/connectors" STATE_DIR="$TMP/state" FIVEDIVE_TAILSCALE_BIN="$TMP/none"
C="$FIVEDIVE_CONNECTOR_DIR"
mkdir -p "$C" "$STATE_DIR/tasks"
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/agent_setup.sh lib/state.sh lib/audit.sh \
  lib/registry.sh lib/tasks_db.sh lib/actor.sh lib/self.sh lib/marketplace.sh cmd_task.sh cmd_compose.sh cmd_tool.sh \
  cmd_secret.sh lib/box_token.sh cmd_secret_drop.sh cmd_pack_helpers.sh; do
  # shellcheck source=/dev/null
  source "src/$f"
done
# shellcheck source=/dev/null
. tests/lib/gate_seam.sh || printf 'gate seam: UNRESOLVED\n' >&2
set +e +u
# None of the host's real keys belong in here.
for v in $(compgen -e); do [[ "$v" =~ _(KEY|TOKEN|SECRET|PASSWORD)$ ]] && unset "$v"; done
REGISTRY="$STATE_DIR/agents.json"; TASKS_DIR="$STATE_DIR/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"
TOOLS_WRITE_LOCK="$TMP/tool.lock"; SECRET_WRITE_LOCK="$TMP/secret.lock"
SECRET_DROP_DIR="$STATE_DIR/drop"; SECRET_DROP_LOCK="$TMP/drop.lock"
TOOL_GCLOUD_CONFIG="$TMP/gcloud"; KEY_PROC_DIR="$TMP/proc"; mkdir -p "$KEY_PROC_DIR"
JSON_MODE=1
export FIVE_TOOL_TRY_BASE="http://127.0.0.1:1"   # never a real service (DIVE-12303)
require_root() { :; }
_seat_secret_eligible() { return 1; }
_tool_skills_detach() { :; }
_tool_plugin_detach() { :; }
task_need_notify() { :; }
P=0; F=0
check(){ local name="$1"; shift; if "$@"; then P=$((P+1)); printf 'ok   %s\n' "$name"; else F=$((F+1)); printf 'FAIL %s\n   %s\n' "$name" "$(tr '\n' ' ' <<<"${OUT:-}" | cut -c1-300)"; fi; }

# ---- seams: ACLs as a file per path ------------------------------------------
ACL="$TMP/acl"; mkdir -p "$ACL"
af() { printf '%s/%s' "$ACL" "$(printf '%s' "$1" | tr / _)"; }
_sp_user_exists() { [[ "$1" == agent-* ]]; }
_sp_group_exists() { return 0; }
_sp_groupadd() { :; }
_sp_owner() { echo root; }
_sp_file_group() { case "$1" in */keys/*.sh) echo root ;; *) echo claude ;; esac; }
chown() { :; }
setfacl() {
  if [[ "$1" == -b ]]; then : >"$(af "$2")"; return 0; fi
  [[ "$1" == -m ]] && printf '%s\n' "$2" >>"$(af "$3")"
  return 0
}
getfacl() { local f="${!#}" l; while IFS=: read -r _ u p; do [[ -z "$u" ]] || printf 'user:%s:%s--\n' "$u" "$p"; done <<<"$(cat "$(af "$f")" 2>/dev/null)"; l=; return 0; }
readers() { sed -n 's/^u:agent-\(.*\):r$/\1/p' "$(af "$C/keys/$1.sh")" 2>/dev/null | sort | paste -sd, -; }

# carol + bob: team biz. zed: another business. felix + helper ada: no team.
# mia: in both teams. box: sandboxed.
cat >"$REGISTRY" <<'J'
{"agents":{"carol":{},"bob":{},"zed":{},"felix":{},"ada":{"helperOf":"felix"},"mia":{},"boxed":{"isolation":"sandboxed"}}}
J
tasks_db_init >/dev/null 2>&1
db "INSERT INTO team_members (team, agent, reports_to) VALUES ('biz','carol',NULL),('biz','bob','carol'),('other','zed',NULL),('biz','mia',NULL),('other','mia',NULL);" >/dev/null
tool() { local in="$1"; shift; OUT=$( ( printf '%s' "$in" | cmd_tool "$@" ) 2>&1 ); RC=$?; }
sw()   { local in="$1"; shift; OUT=$( ( printf '%s' "$in" | _secret_write "$@" ) 2>&1 ); RC=$?; }
shared() { grep -qE "^export $1=" "$C/tools.sh" 2>/dev/null; }
j() { jq -r "$1" <<<"$OUT" 2>/dev/null; }

# ---- R ------------------------------------------------------------------------
r1() { tool $'ghp_FAKE_one\n' set github --agents=carol,bob
  (( RC == 0 )) && [[ "$(cat "$C/keys/GH_TOKEN.sh")" == *"export GH_TOKEN='ghp_FAKE_one'"* && "$(stat -c %a "$C/keys/GH_TOKEN.sh")" == 640 ]] \
    && ! shared GH_TOKEN && [[ "$(readers GH_TOKEN)" == bob,carol && "$(j '.data.agents|join(",")')" == carol,bob && "$OUT" != *ghp_FAKE* ]]; }
check 'R1 tool set --agents: its own file, 640, exactly those readers, nothing in tools.sh, no value printed' r1
r2() { local bad n=0; for bad in ghost boxed 'carol,all' '' 'a;b'; do tool $'v_FAKE\n' set vercel --agents="$bad"; (( RC )) && n=$((n+1)); done
  (( n == 5 )) && [[ ! -e "$C/keys/VERCEL_TOKEN.sh" ]] && ! shared VERCEL_TOKEN; }
check 'R2 an unknown, sandboxed, mixed-with-all, empty or malformed name: refused, nothing written' r2
PEM=$'-----BEGIN KEY-----\nFAKE line\n-----END KEY-----'
r3() { sw "$PEM" SIGN_KEY --agents=zed; local d="$C/keys/SIGN_KEY.d"
  (( RC == 0 )) && [[ "$(cat "$d/SIGN_KEY")" == "$PEM" ]] && grep -qxF "export SIGN_KEY_FILE='$d/SIGN_KEY'" "$C/keys/SIGN_KEY.sh" \
    && grep -qx 'u:agent-zed:rx' "$(af "$d")" && grep -qx 'u:agent-zed:r' "$(af "$d/SIGN_KEY")" && [[ "$OUT" != *"FAKE line"* ]]; }
check 'R3 a key file with line breaks is saved whole for its readers' r3
r4() { sw $'aa_FAKE\nbb_FAKE\n' P_ONE_KEY,P_TWO_KEY --agents=zed; (( RC == 0 )) && [[ "$(readers P_ONE_KEY)$(readers P_TWO_KEY)" == zedzed ]]; }
check 'R4 several keys in one call, all for the same agents' r4
r5() { sw x_FAKE X_KEY --agents=zed --connector=stripe; (( RC )) && [[ ! -e "$C/keys/X_KEY.sh" ]]; }
check 'R5 --agents with another connector is refused' r5

# ---- K ------------------------------------------------------------------------
k1() { tool $'ghp_FAKE_two\n' set github; local a=$RC; sw ghp_FAKE_three GH_TOKEN --connector=tools
  (( a == 0 && RC == 0 )) && ! shared GH_TOKEN && grep -q "'ghp_FAKE_three'" "$C/keys/GH_TOKEN.sh" && [[ "$(readers GH_TOKEN)" == bob,carol ]]; }
check 'K1 replacing a limited key, either way, keeps it limited' k1
k2() { tool $'sk_FAKE_old\n' set stripe; (( RC == 0 )) && shared STRIPE_API_KEY && [[ ! -e "$C/keys/STRIPE_API_KEY.sh" && "$(j .data.agents)" == null ]]; }
check 'K2 with no --agents a new tool key is for everyone, as before' k2
k3() { tool $'vt_FAKE\n' set vercel --agents=zed; tool $'vt_FAKE2\n' set vercel --agents=all; (( RC == 0 )) && shared VERCEL_TOKEN && [[ ! -e "$C/keys/VERCEL_TOKEN.sh" && "$(jq -r 'has("VERCEL_TOKEN")' "$C/keys/readers.json")" == false ]]; }
check 'K3 --agents=all opens it again and leaves no limited copy' k3

# ---- G ------------------------------------------------------------------------
g1() { tool '' grant github --agents=zed; [[ "$(readers GH_TOKEN)" == bob,carol,zed ]] && tool '' revoke GH_TOKEN --agents=bob && [[ "$(readers GH_TOKEN)" == carol,zed ]] && grep -q ghp_FAKE_three "$C/keys/GH_TOKEN.sh"; }
check 'G1 grant adds, revoke removes, by tool or by KEY; the value stays' g1
g2() { tool '' grant stripe --agents=carol --only; (( RC == 0 )) && ! shared STRIPE_API_KEY && [[ "$(readers STRIPE_API_KEY)" == carol ]] && grep -q "'sk_FAKE_old'" "$C/keys/STRIPE_API_KEY.sh"; }
check 'G2 a key for everyone is narrowed without pasting it again' g2
g3() { tool '' grant stripe --agents=all; (( RC == 0 )) && shared STRIPE_API_KEY && grep -qx "export STRIPE_API_KEY='sk_FAKE_old'" "$C/tools.sh" && [[ ! -e "$C/keys/STRIPE_API_KEY.sh" ]]; }
check 'G3 ...and opened to everyone again' g3
g4() { tool '' revoke stripe --agents=zed; (( RC == 0 )) && ! shared STRIPE_API_KEY && [[ "$(readers STRIPE_API_KEY)" == ada,bob,carol,felix,mia ]]; }
check 'G4 revoke from a key for everyone leaves everyone else (never a sandboxed one)' g4
g5() { local d="$KEY_PROC_DIR/77" u; mkdir -p "$d"; printf 'HOME=/x\0GH_TOKEN=ghp_FAKE_three\0' >"$d/environ"; u=$(stat -c %u "$d")
  id() { [[ "$*" == "-u agent-zed" ]] && { echo "$u"; return 0; }; return 1; }
  tool '' revoke github --agents=zed; unset -f id
  [[ "$(j '.data.still_held_by|join(",")')" == zed && "$OUT" != *ghp_FAKE* ]]; }
check 'G5 the revoke names the running agent that still holds it, never the value' g5
g6() { sw tk_FAKE_team SITE_TOKEN --connector=team-biz; tool '' grant SITE_TOKEN --agents=zed
  (( RC == 0 )) && [[ "$(readers SITE_TOKEN)" == bob,carol,mia,zed ]] && ! grep -q '^export SITE_TOKEN' "$C/teams/biz.sh"; }
check 'G6 a team key is shared with one more agent: one copy, the team keeps it' g6
g7() { sw a_FAKE TWO_KEY --connector=team-biz; sw b_FAKE TWO_KEY --connector=team-other; tool '' grant TWO_KEY --agents=felix
  (( RC )) && [[ ! -e "$C/keys/TWO_KEY.sh" ]] && grep -q a_FAKE "$C/teams/biz.sh" && grep -q b_FAKE "$C/teams/other.sh"; }
check 'G7 two teams with their own key of one name: refused, neither touched' g7
g8() { sw "$PEM" T_KEY --connector=team-biz; tool '' grant T_KEY --agents=zed; (( RC == 0 )) && [[ "$(cat "$C/keys/T_KEY.d/T_KEY")" == "$PEM" ]] || return 1
  tool '' grant T_KEY --agents=all; (( RC )) && [[ -f "$C/keys/T_KEY.sh" ]] && ! shared T_KEY; }
check 'G8 a key file moves whole; it cannot go to everyone, and says so' g8
g9() { tool '' grant nothere --agents=zed; local a=$RC; tool '' grant holded --agents=zed; local b=$RC; tool '' ls --agents=zed; (( a && b && RC )); }
check 'G9 no such tool, no saved key, and --agents where it means nothing: refused' g9

# ---- L ------------------------------------------------------------------------
l1() { tool '' ls; [[ "$(j '.data.tools[]|select(.id=="github")|"\(.connected) \(.agents|join(","))"')" == 'true carol' \
    && "$(j '.data.keys[]|select(.key=="VERCEL_TOKEN")|"\(.scope) \(.agents)"')" == 'all null' && "$(j '.data.keys[]|select(.key=="TWO_KEY")|.teams|join(",")')" == biz,other && "$OUT" != *_FAKE* ]]; }
check 'L1 tool ls says who can use each key, in every store, and prints no value' l1
if (( EUID == 0 )); then echo 'SKIP L2 (root reads every file)'; else
l2() { chmod 000 "$C/keys/GH_TOKEN.sh"; tool '' ls; chmod 640 "$C/keys/GH_TOKEN.sh"
  [[ "$(j '.data.tools[]|select(.id=="github")|"\(.connected) \(.restricted) \(.agents|join(","))"')" == 'false true carol' ]]; }
check 'L2 an agent outside the list is told it is saved for others, not that it is missing' l2
fi
l3() { tool '' rm github; (( RC == 0 )) && [[ ! -e "$C/keys/GH_TOKEN.sh" && "$(jq -r 'has("GH_TOKEN")' "$C/keys/readers.json")" == false ]]; }
check 'L3 tool rm removes a limited key and its list' l3

# ---- N: the gate ---------------------------------------------------------------
ACT=carol; task_actor() { printf '%s' "${1:-$ACT}"; }
n=0; need() { n=$((n+1)); I="DIVE-90$n"; db "INSERT INTO tasks (ident,title,status,created_by) VALUES ('$I','t','todo','main');"
  OUT=$( ( cmd_task_need "$I" --type=secret --ask="Which key?" "$@" ) 2>&1 ); RC=$?
  CONN=$(db "SELECT COALESCE(connector,'')||' '||COALESCE(secret_agents,'') FROM tasks WHERE ident='$I';"); TID=$(db "SELECT id FROM tasks WHERE ident='$I';"); }
n1() { ACT=carol need --secret-key=NEW_KEY; [[ "$CONN" == 'team-pack-carol ' || "$CONN" == 'team-biz ' ]] || return 1
  ACT=carol need --secret-key=NEW_KEY --connector=tools; [[ "$CONN" == 'team-biz ' && "$OUT" == *'--agents=all'* ]]; }
check 'N1 no --agents: the asker'"'"'s team; the old --connector=tools too, and it says so' n1
n2() { ACT=ada need --secret-key=NEW_KEY; [[ "$CONN" == 'team-pack-felix ' ]] || return 1; ACT=mia need --secret-key=NEW_KEY; [[ "$CONN" == 'team-pack-mia ' ]]; }
check 'N2 no team: its lead and helpers; in two teams: itself, never both businesses' n2
n3() { ACT=carol need --secret-key=NEW_KEY --agents=carol,zed; [[ "$RC" == 0 && "$CONN" == "agents-$TID carol,zed" ]] || return 1
  sw nk_FAKE NEW_KEY --connector="agents-$TID"; (( RC == 0 )) && [[ "$(readers NEW_KEY)" == carol,zed ]] && _secret_key_landed NEW_KEY "agents-$TID"; }
check 'N3 --agents: the link'"'"'s write lands for exactly them, and the gate sees it land' n3
n4() { ACT=carol need --secret-key=ALL_KEY --agents=all; [[ "$CONN" == 'tools ' ]] || return 1; ACT=owner need --secret-key=ALL_KEY; [[ "$CONN" == 'tools ' ]]; }
check 'N4 everyone is an explicit choice, or the owner'"'"'s own ask' n4
n5() { ACT=bob need --secret-key=NEW_KEY; (( RC )) && [[ "$OUT" == *'tool grant NEW_KEY --agents=bob'* ]] || return 1
  ACT=carol need --secret-key=NEW_KEY; [[ "$CONN" == 'tools ' ]] || return 1; ACT=zed need --secret-key=STRIPE_API_KEY --agents=zed; (( RC )); }
check 'N5 a key limited to others: the asker is pointed at grant; a reader'"'"'s re-ask keeps the list; --agents never takes a saved key' n5
n6() { _secret_drop_where NEW_KEY "agents-$TID" >/dev/null; [[ "$(_secret_who team-biz)" == 'carol, bob, mia' && "$(_secret_gate_provided_msg DIVE-1 NEW_KEY agents-3)" == *'$NEW_KEY is set in your environment'* ]]; }
check 'N6 the page and the seat are told who and where in words' n6

# ---- P ------------------------------------------------------------------------
p1() { local f="$C/keys/NEW_KEY.sh"; chmod 644 "$f"; printf 'u:agent-bob:r\n' >>"$(af "$f")"; chmod 700 "$C/keys"
  OUT=$(connectors_reach_reconcile 2>&1; key_readers_reconcile 2>&1)
  [[ "$(stat -c %a "$f")" == 640 && "$(readers NEW_KEY)" == carol,zed && "$(stat -c %a "$C/keys")" == 750 ]] && [[ -z "$(key_readers_reconcile)" ]]; }
check 'P1 the nightly pass closes an opened key, reopens a shut folder, then has nothing to do' p1
p2() { key_readers_forget_agent zed >/dev/null; [[ "$(readers NEW_KEY)" == carol && "$(grep -c zed "$C/keys/readers.json")" == 0 ]]; }
check 'P2 a removed agent leaves every list, so a new one of that name inherits nothing' p2
p3() { cp "$C/keys/readers.json" "$TMP/rj"; printf 'not json' >"$C/keys/readers.json"; sw zz_FAKE NEW_KEY --connector=tools; local a=$RC; cp "$TMP/rj" "$C/keys/readers.json"
  (( a )) && ! shared NEW_KEY; }
check 'P3 an unreadable list refuses the write; it never falls open to everyone' p3

# ---- S ------------------------------------------------------------------------
SHIM="$TMP/tool-env.sh"
sed -n "/<<'TOOLENV'$/,/^TOOLENV$/p" install.sh | sed '1d;$d' | sed "s#/etc/5dive/connectors#$C#g" >"$SHIM"
seen() { env -i HOME="$TMP" PATH="$PATH" BASH_ENV="$SHIM" /bin/bash -c "printf '%s' \"\${$1:-}\"" 2>"$TMP/err"; }
s1() { [[ "$(seen NEW_KEY)" == nk_FAKE && "$(seen VERCEL_TOKEN)" == vt_FAKE2 && ! -s "$TMP/err" ]]; }
check 'S1 a new command has the limited key it may read, and the shared ones' s1
if (( EUID == 0 )); then echo 'SKIP S2 (root reads every file)'; else
s2() { chmod 000 "$C/keys/NEW_KEY.sh"; local v; v=$(seen NEW_KEY); chmod 640 "$C/keys/NEW_KEY.sh"; [[ -z "$v" && ! -s "$TMP/err" ]]; }
check 'S2 one it may not read is empty, without a word' s2
fi

# ---- M ------------------------------------------------------------------------
mut() { local name="$1" from="$2" to="$3" file="$4" arm="$5" m="$TMP/m.sh" r
  sed "s|$from|$to|" "$file" >"$m"; if cmp -s "$m" "$file"; then check "$name (sed matched nothing)" false; return; fi
  r=$( ( source "$m"; TOOLS_WRITE_LOCK="$TMP/tool.lock"; SECRET_WRITE_LOCK="$TMP/secret.lock"
    _tool_skills_detach() { :; }; _tool_plugin_detach() { :; }; _sp_user_exists() { [[ "$1" == agent-* ]]; }; _sp_owner() { echo root; }; _sp_group_exists() { return 0; }
    _sp_file_group() { case "$1" in */keys/*.sh) echo root ;; *) echo claude ;; esac; }
    "$arm" && echo green || echo red ) 2>/dev/null | tail -1); check "$name" test "$r" = red; }
mk1() { sw mm_FAKE NEW_KEY --connector=tools; ! shared NEW_KEY; }
mp1() { chmod 644 "$C/keys/NEW_KEY.sh"; key_readers_reconcile >/dev/null 2>&1; [[ "$(stat -c %a "$C/keys/NEW_KEY.sh")" == 640 ]]; }
check 'M0 the two mutant arms are green on the real tree' eval 'mk1 && mp1'
mut 'M1 K1 goes red when a replaced key forgets it was limited' '_key_named "$1" .. { printf all; return 0; }' 'printf all; return 0' src/cmd_tool.sh mk1
mut 'M2 P1 goes red when the pass re-derives nothing' '^    _scoped_key_grant "$f" root "$k".*' '    :' src/lib/validation.sh mp1

printf '\n%d passed, %d failed\n' "$P" "$F"
(( F == 0 ))
