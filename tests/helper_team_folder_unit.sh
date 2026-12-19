#!/usr/bin/env bash
# DIVE-10041: a helper a pack seat hires shares one folder with that seat's team
# (src/cmd_pack_helpers.sh _helper_share, reusing DIVE-6991's _team_handoff_*).
#
# THE DEFECT (Felix's pack review, 2026-12-06): his researcher could not open a
# file his chronicler wrote. A team import gives its members one folder; a
# helper hired with `5dive helpers hire` never went through the import.
#
#   F  a seat in no team: the hire makes pack-<seat>'s folder, the seat and every
#      helper it hired are in its group with a named + default ACL, each one's
#      instructions name the path exactly once, the hire's answer names it
#   T  a seat in a team: the helper joins THAT team (member row, reporting to the
#      seat) and its folder; no family folder is made; another business's team on
#      the same box gets nothing
#   R  `helpers folder` repairs a helper hired before this change, from the seat
#      or from the helper itself, idempotently
#   N  negative control: the hire's call is cut with sed and F1 must go RED
#
# COVERAGE LIMIT: no unix users or groups are made (that needs root): the OS
# calls are seams that record what would be granted. cmd_import is a stub that
# registers the agent like the real one; the org chart, the team rows and the
# folder/instructions functions run for real against a scratch state dir.
#
# Run: bash tests/helper_team_folder_unit.sh   (no root, no network)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.."
SRC=src
TMP=$(mktemp -d /tmp/helper-team-folder.XXXXXX); TMP=$(readlink -f "$TMP")
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
export STATE_DIR="$TMP/state"
mkdir -p "$STATE_DIR/tasks" "$STATE_DIR/agents.d" "$STATE_DIR/teams"
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/agent_setup.sh lib/models.sh \
  lib/state.sh lib/audit.sh lib/registry.sh lib/agent_env.sh lib/tasks_db.sh lib/actor.sh \
  lib/marketplace.sh task/routing.sh cmd_compose.sh \
  cmd_agent_create.sh cmd_org.sh cmd_agent_rights.sh lib/box_token.sh cmd_pack_helpers.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
set +e +u
REGISTRY="$STATE_DIR/agents.json"; ENV_DIR="$STATE_DIR/agents.d"
TASKS_DIR="$STATE_DIR/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"
IN_REGISTRY_LOCK=1; JSON_MODE=0
P=0; F=0
pass(){ P=$((P+1)); printf 'ok   %s\n' "$1"; }
nope(){ F=$((F+1)); printf 'FAIL %s\n' "$1" >&2; }
check(){ local name="$1"; shift; if "$@"; then pass "$name"; else nope "$name"; fi; }

# ---- seams: the box ----------------------------------------------------------
OS="$TMP/os"; mkdir -p "$OS"
PERSONA="$TMP/persona"; mkdir -p "$PERSONA"
_sp_user_exists()  { [[ "$1" == agent-* ]]; }
_sp_group_exists() { grep -q "^$1:" "$OS/groups"; }
_sp_groupadd()     { printf '%s:\n' "$1" >> "$OS/groups"; }
_sp_is_member()    { local l; l=$(grep "^$2:" "$OS/groups" | cut -d: -f2 | tr ',' '\n'); grep -qx -- "$1" <<<"$l"; }
_sp_member_add()   { sed -i "s/^$2:\(.*\)\$/$2:\1,$1/" "$OS/groups"; }
_sp_member_del()   { sed -i "/^$2:/s/,$1\b//" "$OS/groups"; }
_sp_file_group()   { printf 'claude'; }
_sp_chgrp()        { :; }
_sp_chmod()        { :; }
setfacl()          { printf '%s\n' "$*" >> "$OS/acl"; }
plugin_root_traverse_grant() { :; }
persona_target()       { printf '%s/%s.md' "$PERSONA" "$1"; }
persona_append_block() { printf '%s' "$3" >> "$PERSONA/$1.md"; }
sudo() { if [[ "${1:-}" == "-u" ]]; then shift 2; fi; "$@"; }
_gate_is_root() { true; }
require_root() { true; }
_rights_seat_user() { true; }
audit_log() { printf '%s\n' "$*" >>"$TMP/audit"; }
registry_write() { cat >"$REGISTRY.tmp" && mv "$REGISTRY.tmp" "$REGISTRY"; }
_helper_market_manifest() { printf '{"helpers":["ada","theo","quill"]}'; }
_helper_cap_call() { HELPER_CAP_CODE=200; HELPER_CAP_BODY='{"ok":true}'; }
cmd_import() {
  local slug="$1" as="" iso="standard" a; shift
  for a in "$@"; do case "$a" in --as=*) as="${a#--as=}" ;; --isolation=*) iso="${a#--isolation=}" ;; esac; done
  registry_read | jq --arg n "$as" --arg i "$iso" --arg s "$slug" \
    '.agents[$n] = {type:"claude", isolation:$i, pack:{source:"marketplace", slug:$s}}' | registry_write
  printf 'AGENT_ISOLATION=%s\n' "$iso" >"$ENV_DIR/$as.env"
}
cmd_config() { :; }

# felix: a pack on its own (no team). carol: lead of team biz, with bob.
# zed: in team other, another business on the same box.
seed() {
  cat >"$REGISTRY" <<'JSON'
{"agents":{
 "felix":{"type":"claude","isolation":"standard","pack":{"source":"marketplace","slug":"felix"}},
 "carol":{"type":"claude","isolation":"standard","pack":{"source":"marketplace","slug":"carolpack"}},
 "bob":{"type":"claude","isolation":"standard","pack":{"source":"marketplace","slug":"bobpack"}},
 "zed":{"type":"claude","isolation":"standard","pack":{"source":"marketplace","slug":"zedpack"}}
}}
JSON
  rm -f "$ENV_DIR"/*.env "$PERSONA"/*.md
  for n in felix carol bob zed; do printf 'AGENT_ISOLATION=standard\n' >"$ENV_DIR/$n.env"; done
  printf 'claude:\n' >"$OS/groups"; : >"$OS/acl"; : >"$TMP/audit"
  rm -rf "$STATE_DIR/teams"; mkdir -p "$STATE_DIR/teams"
  db "DELETE FROM agents_org; DELETE FROM team_members;
      INSERT INTO team_members (team, agent, reports_to) VALUES ('biz','carol',NULL),('biz','bob','carol'),('other','zed',NULL);" >/dev/null
}
tasks_db_init >/dev/null 2>&1
seed

helper() { ( unset SUDO_UID; cmd_pack_helpers_do "$@" ) >"$TMP/out" 2>"$TMP/err"; RC=$?; }
in_grp()  { _sp_is_member "agent-$1" "$2"; }
has_acl() { grep -q "u:agent-$1:rwX" "$OS/acl" && grep -qx -- "-R -m u:agent-$1:rwX $2" "$OS/acl"; }
notes()   { grep -c "^## Team folder (team $2)" "$PERSONA/$1.md" 2>/dev/null; }
names()   { grep -c -F "\`$2\`" "$PERSONA/$1.md" 2>/dev/null; }
FAM="$STATE_DIR/teams/pack-felix/handoff"
BIZ="$STATE_DIR/teams/biz/handoff"

# ---- F: a seat in no team ------------------------------------------------------
arm_F1() {
  seed; helper hire ada --by=felix
  (( RC == 0 )) && [[ -d "$FAM" ]] \
    && in_grp felix team-pack-felix && in_grp ada team-pack-felix \
    && has_acl felix "$FAM" && has_acl ada "$FAM" \
    && [[ "$(notes felix pack-felix)" == 1 && "$(notes ada pack-felix)" == 1 ]] \
    && [[ "$(names felix "$FAM")" == 1 && "$(names ada "$FAM")" == 1 ]]
}
check 'F1 seat in no team hires: pack-<seat> folder made, seat + helper in its group with ACLs, both told once' arm_F1

arm_F2() {
  seed; helper hire ada --by=felix; helper hire theo --by=felix
  (( RC == 0 )) && in_grp theo team-pack-felix && has_acl theo "$FAM" && in_grp ada team-pack-felix \
    && [[ "$(notes felix pack-felix)" == 1 && "$(notes ada pack-felix)" == 1 && "$(notes theo pack-felix)" == 1 ]]
}
check 'F2 second hire joins the same folder; no one is told twice' arm_F2

arm_F3() {
  seed; JSON_MODE=1 helper hire ada --by=felix; local f; f=$(jq -r '.data.folders[0] // .folders[0] // empty' "$TMP/out" 2>/dev/null)
  JSON_MODE=0; helper hire theo --by=felix
  [[ "$f" == "$FAM" ]] && grep -qF "$FAM" "$TMP/out"
}
check 'F3 the hire answer names the folder (json folders[] and the plain line)' arm_F3

# ---- T: a seat in a team -------------------------------------------------------
arm_T1() {
  seed; helper hire ada --by=carol
  (( RC == 0 )) && [[ -d "$BIZ" && ! -e "$STATE_DIR/teams/pack-carol" ]] \
    && [[ "$(db "SELECT reports_to FROM team_members WHERE team='biz' AND agent='ada';")" == carol ]] \
    && in_grp ada team-biz && in_grp bob team-biz && in_grp carol team-biz \
    && has_acl ada "$BIZ" && has_acl bob "$BIZ" \
    && [[ "$(notes ada biz)" == 1 && "$(notes bob biz)" == 1 ]]
}
check 'T1 seat in team biz hires: helper joins biz (row, reports to the seat) and its folder; no family folder' arm_T1

arm_T2() {
  seed; helper hire ada --by=carol
  ! in_grp zed team-biz && ! grep -q "agent-zed" "$OS/acl" && [[ ! -e "$STATE_DIR/teams/other" ]] \
    && ! _sp_group_exists team-other && [[ ! -s "$PERSONA/zed.md" ]]
}
check 'T2 another business on the box (team other) gets nothing: no group, no ACL, no note' arm_T2

# ---- R: repair -----------------------------------------------------------------
arm_R1() {
  seed
  # a helper hired before this change: registered, reports to felix, no folder.
  registry_read | jq '.agents.old = {type:"claude", isolation:"standard", helperOf:"felix", helperPack:"quill"}' | registry_write
  helper folder --by=felix
  (( RC == 0 )) && grep -qF "$FAM" "$TMP/out" && in_grp old team-pack-felix && has_acl old "$FAM" \
    && [[ "$(notes old pack-felix)" == 1 ]]
}
check 'R1 helpers folder from the seat repairs a helper hired before this change' arm_R1

arm_R2() {
  seed
  registry_read | jq '.agents.old = {type:"claude", isolation:"standard", helperOf:"felix", helperPack:"quill"}' | registry_write
  helper folder --by=old; local rc1=$RC
  helper folder --by=old
  (( rc1 == 0 && RC == 0 )) && grep -qF "$FAM" "$TMP/out" && in_grp felix team-pack-felix \
    && [[ "$(notes old pack-felix)" == 1 && "$(notes felix pack-felix)" == 1 ]] \
    && [[ ! -e "$STATE_DIR/teams/pack-old" ]]
}
check 'R2 a helper asking gets its LEAD'"'"'s folder, and twice tells no one twice' arm_R2

# ---- N: the hire's call is load-bearing ------------------------------------------
M="$TMP/mutant.sh"
sed 's/^  folders=\$(_helper_share "\$by") || true$/  folders=""/' "$SRC/cmd_pack_helpers.sh" >"$M"
if cmp -s "$M" "$SRC/cmd_pack_helpers.sh"; then
  nope 'N1 the mutant sed matched nothing (the hire call moved)'
else
  out=$( ( source "$M"; arm_F1 && echo arm-green || echo arm-red ) 2>/dev/null | tail -1)
  [[ "$out" == arm-red ]] && pass 'N1 F1 goes RED with the hire'"'"'s _helper_share call cut' \
    || nope "N1 F1 stayed green with the hire's call cut ($out)"
fi

printf '\n%d passed, %d failed\n' "$P" "$F"
(( F == 0 ))
