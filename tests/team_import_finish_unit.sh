#!/usr/bin/env bash
# TIER: nightly — about 30s: ten real team imports against the built CLI, the same rig cost as team_plan_first_unit.sh (DIVE-8393 moved that one off core for the shard budget). The merge path keeps tests/team_import_job_unit.sh (6s), which is what stops an import being cut at all.
# DIVE-11402 — a second team import finishes one that was cut.
#
# THE DEFECT (olivia's walk on a new server, 2026-12-23). The box's shell service
# kills a call at 300 s; a three-agent hire took longer. The import died with the
# lead just made: he had no team instructions, no first task was opened, and
# nothing recorded the team. The retry found him "already on this box", left him
# as he was, and opened no first task either.
#
# WHAT IS PINNED:
#   B  a REAL kill -9 in the middle of the lead's import, then the same import:
#      every member's instructions once, one first task, each goal once and behind
#      it, the team recorded; a third import adds nothing
#   C  the same for a box cut by a CLI that kept no record
#   D  `project ls --json` says running / failed / done; a dead run reads failed
#   E  CONTROLS: another team's agent and a finished team are left alone
#
# Outlasting the caller is tests/team_import_job_unit.sh.
#
# NOT COVERED: real unix users and the pack fetch. `agent`/`org` calls go
# to a recorder; `task` calls go to the real built CLI and a real sqlite store.
#
# Run: bash tests/team_import_finish_unit.sh   (no root, no network)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
# shellcheck disable=SC2154
trap 'rc=$?; [[ -n "${KEEP_TMP:-}" ]] || rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1
TMP="$(mktemp -d)"
PASS=0; FAIL=0
ok_t()  { printf 'ok   - %s\n' "$1"; PASS=$((PASS+1)); }
bad_t() { printf 'FAIL - %s\n       %s\n' "$1" "${2:-}"; FAIL=$((FAIL+1)); }
eq_t()  { if [[ "$2" == "$3" ]]; then ok_t "$1"; else bad_t "$1" "expected [$2], got [$3]"; fi; }
has_t() { if [[ "$3" == *"$2"* ]]; then ok_t "$1"; else bad_t "$1" "no [$2] in: ${3:0:400}"; fi; }

export STATE_DIR="$TMP/state" FIVEDIVE_HARNESS=1 FIVEDIVE_NO_HUMAN_SEND=1 FIVE_WIP_CAP=0
export TASKS_DB="$STATE_DIR/tasks/tasks.db" REGISTRY="$STATE_DIR/agents.json"
mkdir -p "$STATE_DIR/tasks"
BIN="$TMP/5dive"
BUILD_OUT="$BIN" ./build.sh >/dev/null 2>&1 || { bad_t 'P0 the CLI builds' ''; exit 1; }

for f in src/header.sh src/lib/*.sh src/cmd_task.sh src/cmd_pack.sh src/cmd_project.sh \
         src/cmd_org.sh src/cmd_agent_lifecycle.sh src/cmd_compose.sh; do
  # shellcheck source=/dev/null
  source "$f"
done
set +e
trap 'rc=$?; [[ -n "${KEEP_TMP:-}" ]] || rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
JSON_MODE=0

# ============ the box =========================================================
cat >"$TMP/hotel.5dive.yaml" <<'YAML'
version: "2"
team: { slug: hotel }
agents:
  theo:
    pack: theo
    role: "Marketing"
    instructions: "DAY ONE: ask about money."
    goals: ["Write the house brief", "Plan the quiet nights"]
  desk:
    pack: desk
    role: "Guest services"
    reports_to: theo
    instructions: "Answer every guest."
  tally:
    pack: tally
    role: "Hotel admin"
    reports_to: theo
    instructions: "Chase every invoice."
    goals: ["List the suppliers"]
YAML
# The recorder. CUT_AT=<agent>: that agent gets on the box with no pack record, and
# the import that asked for it is killed outright.
cat >"$TMP/self.sh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$TMP/self.log"
a=("\$@"); [[ "\${a[0]}" == --json ]] && a=("\${a[@]:1}")
reg() { local t; t=\$(mktemp); jq "\$@" "$REGISTRY" >"\$t" && mv "\$t" "$REGISTRY"; }
n=""; for x in "\${a[@]}"; do [[ "\$x" == --as=* ]] && n="\${x#--as=}"; done
case "\${a[0]} \${a[1]}" in
  "agent import")
    reg --arg n "\$n" --arg t "\$(date -Iseconds)" '.agents[\$n] = {type:"claude", createdAt:\$t, heartbeat:{enabled:true}}'
    printf '# Persona\n' >"$TMP/persona.\$n.md"
    [[ "\${CUT_AT:-}" == "\$n" ]] && { kill -9 "\$PPID"; exit 1; }
    reg --arg n "\$n" --arg p "\${a[2]}" '.agents[\$n].pack = {source:"marketplace", slug:\$p}'; exit 0 ;;
  "agent update") reg --arg n "\${a[2]}" --arg p "\${a[3]#--from-pack=}" '.agents[\$n].pack = {source:"marketplace", slug:\$p}'; exit 0 ;;
  "org set")
    r="" m=""; for x in "\${a[@]}"; do case "\$x" in --role=*) r="\${x#--role=}" ;; --manager=*) m="\${x#--manager=}" ;; esac; done
    sqlite3 "$TASKS_DB" "INSERT INTO agents_org (name, role, reports_to) VALUES ('\${a[2]}','\$r',NULLIF('\$m','')) ON CONFLICT(name) DO UPDATE SET role='\$r', reports_to=NULLIF('\$m','');"; exit 0 ;;
  "agent "*|"browser "*) exit 0 ;;
esac
exec "$BIN" "\$@"
SH
chmod +x "$TMP/self.sh"
_compose_self() { printf '%s' "$TMP/self.sh"; }
ensure_state() { :; }; registry_write() { cat >"$REGISTRY"; }
persona_target() { printf '%s/persona.%s.md' "$TMP" "$1"; }
persona_append_block() { printf '%s' "$3" >>"$TMP/persona.$1.md"; }
_pack_as() { shift; "$@"; }
sudo() { [[ "${1:-}" == -u ]] && shift 2; "$@"; }
_skill_list_json() { printf '[]'; }; _team_handoff_ensure() { return 1; }

box() { # <registry agents json>
  rm -rf "$STATE_DIR/teams" "$STATE_DIR/tasks" "$TMP"/persona.*; mkdir -p "$STATE_DIR/tasks"
  printf '{"schemaVersion":2,"agents":%s}\n' "${1:-"{}"}" >"$REGISTRY"; : >"$TMP/self.log"; tasks_db_init
}
imp() { ( cmd_team import "$TMP/hotel.5dive.yaml" "$@" ) >"$TMP/out" 2>"$TMP/err"; }
kick() { db "SELECT COUNT(*) FROM tasks WHERE body LIKE '%team kickoff: %(5dive.yaml)%';"; }
goals() { db "SELECT title||'='||COUNT(*)||'='||MIN(status) FROM tasks WHERE title IN ('Write the house brief','Plan the quiet nights','List the suppliers') GROUP BY title ORDER BY title;" | paste -sd'|' -; }
roles() { local n; for n in desk tally theo; do printf '%s=%s ' "$n" "$(grep -c '^## Role: ' "$TMP/persona.$n.md" 2>/dev/null)"; done; }
imports() { JSON_MODE=1 cmd_project_ls | jq -r '.data.imports // [] | map("\(.team)=\(.state)") | join(",")'; }
ALL_GOALS='List the suppliers=1=blocked|Plan the quiet nights=1=blocked|Write the house brief=1=blocked'

# ============ B. CUT, THEN RUN AGAIN ==========================================
box; CUT_AT=theo; export CUT_AT; imp; _rc=$?; unset CUT_AT
eq_t 'B1 PREMISE: the first import is killed with all three on the box, no first task' '137|desk,tally,theo|0|no' \
  "$_rc|$(jq -r '.agents|keys|join(",")' "$REGISTRY")|$(kick)|$(grep -q 'DAY ONE' "$TMP/persona.theo.md" && echo yes || echo no)"
eq_t 'D1 the app is told it failed, though nothing was left to say so' 'hotel=failed' "$(imports)"
: >"$TMP/self.log"; imp; eq_t 'B2 the second import succeeds' 0 "$?"
eq_t 'B3 ACCEPTANCE: every member has its instructions, once' 'desk=1 tally=1 theo=1 ' "$(roles)"
has_t 'B4 the lead has his day-one text' 'DAY ONE: ask about money.' "$(cat "$TMP/persona.theo.md")"
eq_t 'B5 ACCEPTANCE: one first task, for the lead' '1|theo' "$(kick)|$(db "SELECT assignee FROM tasks WHERE body LIKE '%team kickoff: %(5dive.yaml)%';")"
eq_t 'B6 every goal once, behind it' "$ALL_GOALS" "$(goals)"
eq_t "B7 the lead's persona and skills are finished, and he is restarted to read them" '1|1' "$(grep -c '^agent update theo --from-pack=theo' "$TMP/self.log")|$(grep -c '^agent restart theo' "$TMP/self.log")"
grep -qE '^agent import' "$TMP/self.log" && bad_t 'B8 nobody is made twice' "$(grep '^agent import' "$TMP/self.log")" || ok_t 'B8 nobody is made twice'
eq_t 'B9 the team is recorded, with its own titles' 'theo|desk,tally,theo|Guest services,Hotel admin,Marketing coordinator' \
  "$(db "SELECT lead_agent FROM projects WHERE key='hotel';")|$(db 'SELECT agent FROM team_members ORDER BY agent;' | paste -sd, -)|$(db 'SELECT role FROM agents_org ORDER BY role;' | paste -sd, -)"
eq_t 'D2 the app is told it is done' 'hotel=done' "$(imports)"
_before="$(cat "$TMP"/persona.*)"; : >"$TMP/self.log"; imp
eq_t 'B10 ACCEPTANCE: a third import adds no first task, no goal, no text' "1|$ALL_GOALS|same" "$(kick)|$(goals)|$([[ "$(cat "$TMP"/persona.*)" == "$_before" ]] && echo same || echo changed)"
grep -qE '^agent (update|restart|config)|^org set' "$TMP/self.log" && bad_t 'E1 a finished team is left alone' "$(cat "$TMP/self.log")" || ok_t 'E1 a finished team is left alone'

# Cut after the first task was opened and one goal filed: neither comes twice.
box; imp; db "DELETE FROM team_members; DELETE FROM projects WHERE key='hotel'; DELETE FROM task_deps WHERE task_id IN (SELECT id FROM tasks WHERE title='List the suppliers'); DELETE FROM tasks WHERE title='List the suppliers';"
_team_import_rec_set hotel '.state="running" | .pid=999999999'
imp; eq_t 'B11 cut later: the same first task, only the missing goal is filed' "1|$ALL_GOALS" "$(kick)|$(goals)"
# Cut with a member still to come.
box; export CUT_AT=desk; imp; unset CUT_AT; imp
eq_t 'B12 cut at the first member: the rest are made, one of each' "desk,tally,theo|1|desk=1 tally=1 theo=1 |$ALL_GOALS" "$(jq -r '.agents|keys|join(",")' "$REGISTRY")|$(kick)|$(roles)|$(goals)"

# ============ C. CUT BY A CLI THAT KEPT NO RECORD =============================
box; export CUT_AT=theo; imp; unset CUT_AT; rm -f "$STATE_DIR"/teams/*.import.json; imp
eq_t 'C1 the retry finishes it too' "1|desk=1 tally=1 theo=1 |$ALL_GOALS" "$(kick)|$(roles)|$(goals)"

# ============ D / E ===========================================================
_team_import_rec_set hotel '.state="running" | .pid=$p | .stamp=$s' --argjson p "$$" --arg s "$(_team_import_proc_stamp $$)"
eq_t 'D3 a run that is alive reads running' 'hotel=running' "$(imports)"
imp; has_t 'D4 and a second one beside it is refused in plain words' 'already being set up' "$(cat "$TMP/err")"
box; eq_t 'D5 no import, no key: an older reader sees what it always saw' 'projects' "$(JSON_MODE=1 cmd_project_ls | jq -r '.data|keys|join(",")')"

box '{"theo":{"type":"claude","createdAt":"2026-01-01T00:00:00Z","pack":{"slug":"theo"}},"boss":{"type":"claude","createdAt":"2026-01-01T00:00:00Z"}}'
db "INSERT INTO agents_org (name, role, reports_to) VALUES ('boss','CEO',NULL),('theo','Writer','boss');"
printf '# Persona\n\n## Role: Writer\n\n## Reporting\n- You report to **boss**.\n' >"$TMP/persona.theo.md"
export CUT_AT=tally; imp; unset CUT_AT; imp
eq_t "E2 CONTROL: another team's Theo keeps his place there; this team is added once" 'boss|1|1' \
  "$(db "SELECT reports_to FROM agents_org WHERE name='theo';")|$(grep -c '^## Role: Writer' "$TMP/persona.theo.md")|$(grep -c '^<!-- 5dive team: hotel -->' "$TMP/persona.theo.md")"
eq_t 'E3 and one first task' 1 "$(kick)"

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[[ "$FAIL" == 0 ]]
