#!/usr/bin/env bash
# DIVE-10041: a login the owner adds for ONE team reaches that team's agents and
# no one else on the box (`secret write --connector=team-<key>`, the BASH_ENV
# shim, `task need --connector=team`).
#
# THE DEFECT (Felix's pack review, 2026-12-06): an archive login one of his
# agents held was out of reach of his other agents until it went into the
# box-wide tools store, which every agent of every business on the box reads.
#
#   W  the write: one `export KEY='v'` line in teams/<key>.sh, a login pair in
#      one call, the file's readers are exactly the team's members (group + one
#      ACL per member, rebuilt each write), the quote and name rules of tools.sh,
#      an unknown team refused with nothing written
#   L  the gate's landed check reads the team file
#   K  which team a bare --connector=team means: the seat's own, a helper's
#      lead's; a seat in two teams must name one
#   S  the shim install.sh writes: a fresh bash sees a team key it can read, a
#      team file it cannot read is skipped without a word, a team key wins over
#      the same name in tools.sh
#   N  negative control: the ACL rebuild is cut with sed and W3 must go RED
#
# COVERAGE LIMIT: no unix users, groups or ACLs are made (that needs root):
# chown/setfacl/_sp_* are seams that record. S2 (an unreadable file) needs a
# non-root run, because root reads every file; under root it prints SKIP and is
# not counted. `task need` itself is not driven: K pins the resolver it calls.
#
# Run: bash tests/team_logins_unit.sh   (no root, no network)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.."
TMP=$(mktemp -d /tmp/team-logins.XXXXXX); TMP=$(readlink -f "$TMP")
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
export FIVEDIVE_CONNECTOR_DIR="$TMP/connectors"
export STATE_DIR="$TMP/state"
mkdir -p "$FIVEDIVE_CONNECTOR_DIR" "$STATE_DIR/tasks" "$TMP/bin"
cat > "$TMP/bin/5dive" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$TMP/answer.log"
EOF
chmod +x "$TMP/bin/5dive"; export PATH="$TMP/bin:$PATH"
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/state.sh lib/audit.sh \
  lib/registry.sh lib/tasks_db.sh lib/actor.sh lib/marketplace.sh task/routing.sh cmd_compose.sh \
  cmd_tool.sh cmd_secret.sh lib/box_token.sh cmd_secret_drop.sh cmd_pack_helpers.sh; do
  # shellcheck source=/dev/null
  source "src/$f"
done
set +e +u
REGISTRY="$STATE_DIR/agents.json"; TASKS_DIR="$STATE_DIR/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"
TOOLS_WRITE_LOCK="$TMP/tool.lock"; SECRET_WRITE_LOCK="$TMP/secret.lock"
JSON_MODE=0
require_root() { :; }
_seat_secret_eligible() { return 1; }   # never the host's own-key path (DIVE-12039)
P=0; F=0
pass(){ P=$((P+1)); printf 'ok   %s\n' "$1"; }
nope(){ F=$((F+1)); printf 'FAIL %s\n' "$1" >&2; }
check(){ local name="$1"; shift; if "$@"; then pass "$name"; else nope "$name"; fi; }

# ---- seams -----------------------------------------------------------------
OS="$TMP/os"; mkdir -p "$OS"; printf 'claude:\n' >"$OS/groups"
_sp_user_exists()  { [[ "$1" == agent-* ]]; }
_sp_group_exists() { grep -q "^$1:" "$OS/groups"; }
_sp_groupadd()     { printf '%s:\n' "$1" >> "$OS/groups"; }
chown()   { printf 'chown %s\n' "$*" >> "$OS/acl"; }
setfacl() { printf 'setfacl %s\n' "$*" >> "$OS/acl"; }

# felix: a pack with helper ada (family pack-felix). carol + bob: team biz.
# zed: team other, another business. mia: in biz AND other.
cat >"$REGISTRY" <<'JSON'
{"agents":{
 "felix":{"type":"claude"},"ada":{"type":"claude","helperOf":"felix"},
 "carol":{"type":"claude"},"bob":{"type":"claude"},"zed":{"type":"claude"},"mia":{"type":"claude"}
}}
JSON
tasks_db_init >/dev/null 2>&1
db "DELETE FROM team_members;
    INSERT INTO team_members (team, agent, reports_to) VALUES
      ('biz','carol',NULL),('biz','bob','carol'),('other','zed',NULL),('biz','mia','carol'),('other','mia','zed');" >/dev/null

put() { local v="$1"; shift; ( printf '%s\n' "$v" | _secret_write "$@" ) >"$TMP/out" 2>&1; RC=$?; }
TF="$FIVEDIVE_CONNECTOR_DIR/teams/pack-felix.sh"
acl_has() { grep -qx "setfacl -m u:agent-$1:r $2" "$OS/acl"; }

# ---- W: the write ------------------------------------------------------------
arm_W1() {
  : >"$OS/acl"; put arch_FAKE_pw1 ARCHIVE_PASSWORD --connector=team-pack-felix
  (( RC == 0 )) && [[ "$(grep -c "^export ARCHIVE_PASSWORD='arch_FAKE_pw1'$" "$TF")" == 1 ]] \
    && [[ "$(stat -c %a "$TF")" == 640 ]] && ! grep -q arch_FAKE "$TMP/out" \
    && [[ ! -e "$FIVEDIVE_CONNECTOR_DIR/tools.sh" && ! -e "$FIVEDIVE_CONNECTOR_DIR/team-pack-felix.env" ]]
}
check 'W1 one export line in teams/pack-felix.sh, 640, never the value in the output, nothing box-wide' arm_W1

arm_W2() {
  : >"$OS/acl"
  ( printf 'felix-reader\narch_FAKE_pw2\n' | _secret_write ARCHIVE_LOGIN,ARCHIVE_PASSWORD --connector=team-pack-felix ) >"$TMP/out" 2>&1
  [[ $? == 0 ]] && grep -qx "export ARCHIVE_LOGIN='felix-reader'" "$TF" \
    && [[ "$(grep -c '^export ARCHIVE_PASSWORD=' "$TF")" == 1 ]] && grep -qx "export ARCHIVE_PASSWORD='arch_FAKE_pw2'" "$TF"
}
check 'W2 a login pair is one call; a rewrite replaces, never duplicates' arm_W2

arm_W3() {
  : >"$OS/acl"; put arch_FAKE_pw3 ARCHIVE_PASSWORD --connector=team-pack-felix
  grep -qx "chown root:team-pack-felix $TF" "$OS/acl" && grep -qx "setfacl -b $TF" "$OS/acl" \
    && acl_has felix "$TF" && acl_has ada "$TF" && ! grep -q 'agent-zed\|agent-carol\|agent-bob' "$OS/acl"
}
check 'W3 readers are exactly the team: group team-<key>, ACLs rebuilt for felix + his helper ada, no one else' arm_W3

arm_W4() {
  : >"$OS/acl"; put biz_FAKE_tok SITE_TOKEN --connector=team-biz
  local bf="$FIVEDIVE_CONNECTOR_DIR/teams/biz.sh"
  acl_has carol "$bf" && acl_has bob "$bf" && acl_has mia "$bf" && ! grep -q 'agent-zed' "$OS/acl"
}
check 'W4 an imported team: its members read it, another business (zed) does not' arm_W4

arm_W5() {
  local before; before=$(cat "$TF")
  put x ANTHROPIC_API_KEY --connector=team-pack-felix; local r1=$RC
  put x ANTHROPIC_USER --connector=team-pack-felix; local r2=$RC
  put x PATH --connector=team-pack-felix; local r3=$RC
  put "x';touch\${IFS}$TMP/pwned;'" ARCHIVE_PASSWORD --connector=team-pack-felix; local r4=$RC
  put 'has space' ARCHIVE_PASSWORD --connector=team-pack-felix; local r5=$RC
  ( printf 'ANTHROPIC_USER\nx\n' | _secret_write ARCHIVE_LOGIN,ANTHROPIC_API_KEY --connector=team-pack-felix ) >/dev/null 2>&1; local r6=$?
  (( r1 && r2 && r3 && r4 && r5 && r6 )) && [[ "$(cat "$TF")" == "$before" && ! -e "$TMP/pwned" ]]
}
check 'W5 a seat'"'"'s own key, a non-credential name, a quote or a space: refused, file unchanged' arm_W5

arm_W6() {
  put x NOPE_PASSWORD --connector=team-ghost; local r1=$RC
  ( printf 'a\nb\n' | _secret_write NOPE_LOGIN,NOPE_PASSWORD --connector=team-ghost ) >/dev/null 2>&1; local r2=$?
  (( r1 && r2 )) && [[ ! -e "$FIVEDIVE_CONNECTOR_DIR/teams/ghost.sh" ]] && grep -q "no team 'ghost'" "$TMP/out"
}
check 'W6 a team that is not on the box: refused, nothing written' arm_W6

# ---- L: landed check -----------------------------------------------------------
arm_L1() {
  _secret_key_landed ARCHIVE_PASSWORD team-pack-felix && _secret_key_landed ARCHIVE_LOGIN,ARCHIVE_PASSWORD team-pack-felix \
    && ! _secret_key_landed OTHER_PASSWORD team-pack-felix && ! _secret_key_landed ARCHIVE_PASSWORD team-biz
}
check 'L1 the gate sees a team key land (and not one in another team'"'"'s file)' arm_L1

# ---- F: a key that is a file (DIVE-11332) ------------------------------------------
BQ=$'{\n  "type": "service_account",\n  "private_key": "-----BEGIN PRIVATE KEY-----\\nFAKE\\n-----END PRIVATE KEY-----\\n",\n  "note": "it\'s one"\n}'
KD="$FIVEDIVE_CONNECTOR_DIR/teams/pack-felix.d"
arm_F1() {
  : >"$OS/acl"; put "$BQ" BIGQUERY_KEY --connector=team-pack-felix
  (( RC == 0 )) && [[ "$(cat "$KD/BIGQUERY_KEY")" == "$BQ" && "$(stat -c %a "$KD/BIGQUERY_KEY")" == 640 && "$(stat -c %a "$KD")" == 750 ]] \
    && grep -qxF "export BIGQUERY_KEY_FILE='$KD/BIGQUERY_KEY'" "$TF" && ! grep -q 'FAKE' "$TMP/out" \
    && ! grep -q 'PRIVATE KEY' "$TF" && bash -n "$TF" && [[ -z "$(find "$KD" -name '.*' -type f)" ]]
}
check 'F1 a multi-line JSON key lands whole in its own file; the .sh gets one line naming it' arm_F1
arm_F2() {
  acl_has felix "$KD/BIGQUERY_KEY" && acl_has ada "$KD/BIGQUERY_KEY" && grep -qx "setfacl -m u:agent-ada:rx $KD" "$OS/acl" \
    && grep -qx "chown root:team-pack-felix $KD/BIGQUERY_KEY" "$OS/acl" && ! grep -q 'agent-zed\|agent-carol' "$OS/acl"
}
check 'F2 the key file and its folder are read by the team and no one else' arm_F2
arm_F3() {
  _secret_key_landed BIGQUERY_KEY team-pack-felix && ! _secret_key_landed BIGQUERY_KEY team-biz || return 1
  mv "$KD/BIGQUERY_KEY" "$KD/x"; _secret_key_landed BIGQUERY_KEY team-pack-felix; local r=$?; mv "$KD/x" "$KD/BIGQUERY_KEY"; (( r == 1 ))
}
check 'F3 the gate sees the key file land, and does not when the named file is gone' arm_F3
arm_F4() {
  put '{"type": "service_account", "k": "a b"}' BIGQUERY_KEY --connector=team-pack-felix
  (( RC == 0 )) && [[ "$(cat "$KD/BIGQUERY_KEY")" == '{"type": "service_account", "k": "a b"}' && "$(grep -c BIGQUERY_KEY_FILE= "$TF")" == 1 ]] || return 1
  put one_line_FAKE BIGQUERY_KEY --connector=team-pack-felix
  grep -qx "export BIGQUERY_KEY='one_line_FAKE'" "$TF" && ! grep -q BIGQUERY_KEY_FILE "$TF" && [[ ! -e "$KD/BIGQUERY_KEY" ]] \
    && grep -qx "export ARCHIVE_PASSWORD='arch_FAKE_pw3'" "$TF"
}
check 'F4 one-line JSON is a file too; a one-line key replaces the file and its line; other keys stay' arm_F4
arm_F5() { put "$BQ" BIGQUERY_KEY --connector=tools; (( RC != 0 )) && ! grep -q BIGQUERY "$FIVEDIVE_CONNECTOR_DIR/tools.sh" 2>/dev/null; }
check 'F5 the box-wide tools store still refuses a key file' arm_F5

# ---- K: which team --connector=team means -------------------------------------------
arm_K1() {
  [[ "$(_team_secret_keys_of felix)" == pack-felix && "$(_team_secret_keys_of ada)" == pack-felix \
     && "$(_team_secret_keys_of bob)" == biz && "$(_team_secret_keys_of mia | sort | paste -sd,)" == biz,other ]]
}
check 'K1 a seat'"'"'s own team; a helper'"'"'s is its lead'"'"'s; a seat in two teams has both' arm_K1

arm_K2() {
  grep -q 'connector="team-${_tks}"' src/task/need.sh \
    && grep -q 'you are in more than one team' src/task/need.sh \
    && grep -q "is not in team '\$_tk'" src/task/need.sh
}
check 'K2 task need resolves a bare team to the one key, refuses two, and a team the filer is not in' arm_K2

# ---- S: the shim -----------------------------------------------------------------------
SHIM="$TMP/tool-env.sh"
sed -n "/<<'TOOLENV'$/,/^TOOLENV$/p" install.sh | sed '1d;$d' \
  | sed "s#/etc/5dive/connectors#$FIVEDIVE_CONNECTOR_DIR#g" >"$SHIM"
printf "export ARCHIVE_PASSWORD='from_tools_FAKE'\n" >"$FIVEDIVE_CONNECTOR_DIR/tools.sh"
seen() { BASH_ENV="$SHIM" HOME="$TMP" /bin/bash -c "printf '%s' \"\${$1:-}\"" 2>"$TMP/shim.err"; }
arm_S1() {
  grep -q 'teams/\*.sh' "$SHIM" && [[ "$(seen ARCHIVE_PASSWORD)" == arch_FAKE_pw3 && "$(seen SITE_TOKEN)" == biz_FAKE_tok ]] \
    && [[ ! -s "$TMP/shim.err" ]]
}
check 'S1 a fresh bash sees the team keys it can read; the team key wins over tools.sh' arm_S1
if (( EUID == 0 )); then
  printf 'SKIP S2 an unreadable team file is skipped silently (root reads every file; run as a seat)\n'
else
  chmod 000 "$FIVEDIVE_CONNECTOR_DIR/teams/biz.sh"
  arm_S2() { [[ -z "$(seen SITE_TOKEN)" && "$(seen ARCHIVE_PASSWORD)" == arch_FAKE_pw3 && ! -s "$TMP/shim.err" ]]; }
  check 'S2 another team'"'"'s file (unreadable here) is skipped without a word' arm_S2
  chmod 640 "$FIVEDIVE_CONNECTOR_DIR/teams/biz.sh"
fi

# ---- N: the ACL rebuild is load-bearing ---------------------------------------------------
M="$TMP/mutant.sh"
sed 's/^    setfacl -m "u:agent-\${m}:r" "\$f" 2>\/dev\/null || warn.*$/    :/' src/cmd_secret.sh >"$M"
if cmp -s "$M" src/cmd_secret.sh; then
  nope 'N1 the mutant sed matched nothing (the ACL line moved)'
else
  out=$( ( source "$M"; arm_W3 && echo arm-green || echo arm-red ) 2>/dev/null | tail -1)
  [[ "$out" == arm-red ]] && pass 'N1 W3 goes RED with the per-member ACL cut' || nope "N1 W3 stayed green with the ACL cut ($out)"
fi

printf '\n%d passed, %d failed\n' "$P" "$F"
(( F == 0 ))
