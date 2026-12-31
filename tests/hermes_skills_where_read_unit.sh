#!/usr/bin/env bash
# DIVE-12185 — a skill lands where its harness reads it, for Hermes and OpenClaw.
# `npx skills add --agent hermes-agent` moved to ~/.agents/skills, which Hermes does
# not read: every Hermes seat had none of our skills and each refresh said "failed".
# OpenClaw's map entry named ~/skills, which OpenClaw never read.
#   A. add: the skill is in the dir the harness reads, and npx is not asked.
#   B. the create-path installer does the same; on an npx type it now fails when npx
#      wrote somewhere else, instead of reporting success.
#   C. list names what is in that dir, not npx's answer and not Hermes's topic folders.
#   D. rm removes it, and list agrees.
#   E. the nightly brings stranded skills back once, and never over an existing one.
#   F. the finder: both published layouts, a deeper dir, a frontmatter name, no match.
# sudo, git, npx and getent are stubs; nothing leaves $TMP.
# TIER: core
# Run: timeout 120 bash tests/hermes_skills_where_read_unit.sh
set -uo pipefail
export GH_ORG=5dive-ai
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" || printf 'grading tree: UNRESOLVED\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1
TMP="$(mktemp -d /tmp/hermes-skills.XXXXXX)"
export AGENT_HOME_ROOT="$TMP/home"
REG="$TMP/agents.json"
printf '{"agents":{"he":{"type":"hermes"},"oc":{"type":"openclaw"},"cx":{"type":"codex"},"cl":{"type":"claude"}}}' >"$REG"

# rm and the create-path installer name /home directly: aim a copy at $TMP.
mkdir -p "$TMP/src/lib"
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/registry.sh lib/agent_env.sh lib/agent_setup.sh cmd_skill.sh; do
  sed 's|home="/home/agent-\${name}"|home="${AGENT_HOME_ROOT}/agent-${name}"|g' "src/$f" >"$TMP/src/$f"
  # shellcheck source=/dev/null
  source "$TMP/src/$f"
done
set +e
for fn in cmd_skill_add cmd_skill_rm _skill_list_json install_default_skill_for_agent; do
  grep -q '"/home/agent-' <<<"$(declare -f "$fn")" && { echo "$fn still aims at the real /home — refusing to run"; exit 2; }
done

PASS=0; FAIL=0
is() { if [[ "$2" == "$3" ]]; then PASS=$((PASS+1)); echo "  ok   $1"; else FAIL=$((FAIL+1)); echo "  FAIL $1 (want [$3] got [$2])"; fi; }
have() { [[ -f "$1/SKILL.md" ]] && echo yes || echo no; }

id() { case "$1" in -u) [[ "${2:-}" == agent-* ]] && echo 1000 || command id -u ;; -un) echo root ;; *) command id "$@" ;; esac; }
agent_type() { jq -r --arg n "$1" '.agents[$n].type // empty' "$REG"; }
agent_isolation_2src() { printf 'standard\tenv\n'; }
_agent_dir_uid() { echo 1000; }
chown() { :; }
mkdir -p "$TMP/bin" "$TMP/fixture/ours" "$TMP/fixture/skills/theirs"
echo ours >"$TMP/fixture/ours/SKILL.md"; echo theirs >"$TMP/fixture/skills/theirs/SKILL.md"
cat >"$TMP/bin/sudo" <<EOF
#!/usr/bin/env bash
while [ \$# -gt 0 ]; do case "\$1" in -n|-H) shift ;; -u) u="\$2"; shift 2 ;; *) break ;; esac; done
HOME="$AGENT_HOME_ROOT/\$u" exec "\$@"
EOF
cat >"$TMP/bin/git" <<EOF
#!/usr/bin/env bash
[ "\$1" = clone ] && exec cp -r "$TMP/fixture" "\${!#}"
exit 1
EOF
# Today's npx: exit 0, and the skill is in ~/.agents/skills (NPX_DIR moves it).
cat >"$TMP/bin/npx" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$TMP/npx-calls"
[ "\$3" = list ] && { echo '[{"name":"npx-says","path":"x"}]'; exit 0; }
while [ \$# -gt 0 ]; do [ "\$1" = --skill ] && s="\$2"; shift; done
d="\$HOME/\${NPX_DIR:-.agents/skills}/\$s"; mkdir -p "\$d"; echo npx >"\$d/SKILL.md"
EOF
printf '#!/usr/bin/env bash\nprintf "%%s:x:1:1::%s/%%s:/bin/bash\\n" "$2" "$2"\n' "$AGENT_HOME_ROOT" >"$TMP/bin/getent"
chmod +x "$TMP"/bin/*; export PATH="$TMP/bin:$PATH"
# The harness library guards sudo with a function of that name; ours never escalates.
sudo() { "$HSTUB/sudo" "$@"; }
export HSTUB="$TMP/bin"; export -f sudo
fresh() { rm -rf "$AGENT_HOME_ROOT" "$TMP/npx-calls"; mkdir -p "$AGENT_HOME_ROOT"/agent-{he,oc,cx,cl}; }
HE="$AGENT_HOME_ROOT/agent-he"; OC="$AGENT_HOME_ROOT/agent-oc"; CX="$AGENT_HOME_ROOT/agent-cx"
names() { _skill_list_json "$1" | jq -r '[.[].name]|sort|join(",")'; }

echo "A. agent skill add"
fresh
for a in he oc; do ( JSON_MODE=1; cmd_skill_add "$a" --source=x/y --skill=ours --force ) >/dev/null 2>&1; is "A $a rc 0" "$?" 0; done
is "A hermes: where Hermes reads" "$(have "$HE/.hermes/skills/ours")" yes
is "A openclaw: where OpenClaw reads" "$(have "$OC/.agents/skills/ours")" yes
is "A npx was not asked" "$(cat "$TMP/npx-calls" 2>/dev/null)" ""

echo "B. the create path"
fresh
install_default_skill_for_agent he hermes x/y ours >/dev/null 2>&1; is "B hermes rc 0" "$?" 0
is "B hermes: where Hermes reads" "$(have "$HE/.hermes/skills/ours")" yes
install_default_skill_for_agent oc openclaw x/y theirs >/dev/null 2>&1
is "B openclaw: where OpenClaw reads" "$(have "$OC/.agents/skills/theirs")" yes
install_default_skill_for_agent cx codex x/y ours >/dev/null 2>&1; is "B codex, npx in the right dir: rc 0" "$?" 0
NPX_DIR=elsewhere install_default_skill_for_agent cx codex x/y theirs >/dev/null 2>&1; is "B codex, npx wrote elsewhere: rc 1" "$?" 1

# The branch `agent create` runs for these two, lifted from the source and executed.
branch=$(awk '/elif \[\[ "\$type" == hermes \|\| "\$type" == openclaw \]\]; then/{on=1; next} on && /^  elif /{exit} on' src/cmd_agent_create.sh)
for t in hermes openclaw; do
  got=$(name=new type=$t; step() { :; }; install() { :; }; preseed_default_skills_for_type() { echo "$*"; }; eval "$branch")
  is "B create seeds the defaults: $t" "$got" "new $t"
done

echo "C. list"
fresh; mkdir -p "$HE/.hermes/skills/ours" "$HE/.hermes/skills/research/arxiv" "$HE/.agents/skills/stale"
touch "$HE/.hermes/skills/ours/SKILL.md" "$HE/.hermes/skills/research/arxiv/SKILL.md" "$HE/.agents/skills/stale/SKILL.md"
is "C hermes: ours only" "$(names he)" ours
is "C codex still answers from npx" "$(names cx)" npx-says

echo "D. rm"
( JSON_MODE=1; cmd_skill_rm he ours ) >/dev/null 2>&1; is "D rc 0" "$?" 0
is "D gone from the list" "$(names he)" ""
is "D Hermes's own skill is untouched" "$(have "$HE/.hermes/skills/research/arxiv")" yes

echo "E. the nightly"
cat >"$TMP/bin/fake-5dive" <<EOF
#!/usr/bin/env bash
case "\$2" in
  _default_skills) echo x/y:ours ;;
  _skills_install_dir) case "\$3" in he) echo .hermes/skills ;; cl) echo .claude/skills ;; *) echo .agents/skills ;; esac ;;
  skill) echo '{"data":{"changed":false,"previous_content_sha256":"a"}}' ;;
esac
EOF
chmod +x "$TMP/bin/fake-5dive"
nightly() { FIVE_LOCAL_ONLY_FILE="$TMP/no-local-only" FIVE_BIN="$TMP/bin/fake-5dive" FIVE_AGENTS_JSON="$REG" bash bin/5dive-refresh-skills.sh "$1" 2>&1; }
fresh
put() { mkdir -p "$1"; echo "$2" >"$1/SKILL.md"; }
put "$HE/.agents/skills/added" old; put "$HE/.agents/skills/kept" old; put "$HE/.hermes/skills/kept" owner
put "$HE/.agents/skills/arxiv" old; put "$HE/.hermes/skills/research/arxiv" hermes
put "$OC/skills/packed" old; put "$CX/skills/mine" old; put "$AGENT_HOME_ROOT/agent-cl/.agents/skills/mine" old
for a in he oc cx cl; do out=$(nightly "$a"); [[ "$a" == he ]] && is "E hermes ends with 0 failed" "$(grep -o ' 0 failed' <<<"$out")" " 0 failed"; done
is "E hermes: the added skill is back" "$(have "$HE/.hermes/skills/added")" yes
is "E hermes: an existing one keeps its content" "$(cat "$HE/.hermes/skills/kept/SKILL.md")" owner
is "E hermes: its own skill is not doubled" "$(have "$HE/.hermes/skills/arxiv")" no
is "E openclaw: the pack's skill is back" "$(have "$OC/.agents/skills/packed")" yes
is "E codex: ~/skills is not touched" "$(have "$CX/.agents/skills/mine")" no
is "E claude: nothing copied" "$(have "$AGENT_HOME_ROOT/agent-cl/.claude/skills/mine")" no
rm -rf "$HE/.hermes/skills/added"; nightly he >/dev/null
is "E a skill removed later stays removed" "$(have "$HE/.hermes/skills/added")" no
is "E no staging dir left" "$(find "$AGENT_HOME_ROOT" -name '*.new.*' | wc -l)" 0

echo "F. the finder"
R="$TMP/repo"; put "$R/top" x; put "$R/skills/std" x; put "$R/plugins/p/skills/deep" x; put "$R/skills/dirname" 'name: "real-name"'
for t in top:top std:skills/std deep:plugins/p/skills/deep real-name:skills/dirname; do
  is "F ${t%%:*}" "$(_skill_find_in_repo "$R" "${t%%:*}")" "$R/${t#*:}"
done
_skill_find_in_repo "$R" none >/dev/null; is "F no match: rc 1" "$?" 1

echo; echo "$PASS passed, $FAIL failed"
(( FAIL == 0 ))
