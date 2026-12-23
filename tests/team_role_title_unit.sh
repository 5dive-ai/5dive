#!/usr/bin/env bash
# DIVE-11404 — a hired team's members carry the job their team gave them.
#
# THE DEFECT. `team import` saved each member's role and no title. The apps show the
# title, else the character's own job from the shop, so in a team whose file says
# Research the owner read "Community Manager".
#
# WHAT IS PINNED, with the real `team import` and the real `org set` / `org ls`:
#   T1  every member's title is the role in the team file; the lead's stays clean when
#       his role gets the routing tag
#   T2  a title the owner typed is kept, on an update of the team too; one that came
#       from the old role moves with it
#   T3  the title rule itself: the lead's tag, a real coordinator, text too long
#   M   a store from before this: titles are filled once, only for team members with
#       none, and a title cleared afterwards stays cleared
#   C   CONTROL: with the title left out of the import, T1 reads what owners saw
#
# NOT COVERED: real unix users and the pack fetch (`agent` calls are recorded).
#
# Run: bash tests/team_role_title_unit.sh   (no root, no network)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
# shellcheck disable=SC2154
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1
ROOT=$PWD; TMP="$(mktemp -d)"; PASS=0; FAIL=0
eq_t() { if [[ "$2" == "$3" ]]; then printf 'ok   - %s\n' "$1"; PASS=$((PASS+1)); else printf 'FAIL - %s\n       expected [%s], got [%s]\n' "$1" "$2" "$3"; FAIL=$((FAIL+1)); fi; }

export STATE_DIR="$TMP/state" FIVEDIVE_HARNESS=1 FIVEDIVE_NO_HUMAN_SEND=1 FIVE_WIP_CAP=0
export TASKS_DB="$STATE_DIR/tasks/tasks.db" REGISTRY="$STATE_DIR/agents.json"
mkdir -p "$STATE_DIR/tasks"
cat >"$TMP/src.sh" <<SH
for f in src/header.sh src/lib/*.sh src/cmd_task.sh src/cmd_pack.sh src/cmd_project.sh \
         src/cmd_org.sh src/cmd_agent_lifecycle.sh \${COMPOSE_SRC:-src/cmd_compose.sh}; do source "$ROOT/\${f#$ROOT/}"; done
set +e
require_root() { :; }; ensure_state() { :; }; audit_log() { :; }
SH
# shellcheck source=/dev/null
source "$TMP/src.sh"
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
JSON_MODE=0

cat >"$TMP/shop.5dive.yaml" <<'YAML'
version: "2"
team: { slug: shop }
agents:
  clip: { pack: clip, role: "Manager", reports_to: [] }
  dude: { pack: dude, role: "Research", reports_to: [clip] }
  axe: { pack: axe, role: "Ads", reports_to: [clip] }
  clicker: { pack: clicker, role: "Operator", reports_to: [clip] }
YAML
cat >"$TMP/self.sh" <<SH
#!/usr/bin/env bash
a=("\$@"); [[ "\${a[0]}" == --json ]] && a=("\${a[@]:1}")
case "\${a[0]} \${a[1]}" in
  "agent import")
    n=""; for x in "\${a[@]}"; do [[ "\$x" == --as=* ]] && n="\${x#--as=}"; done
    t=\$(mktemp); jq --arg n "\$n" --arg p "\${a[2]}" '.agents[\$n] = {type:"claude", createdAt:"2026-12-23T00:00:00Z", pack:{source:"marketplace", slug:\$p}}' "$REGISTRY" >"\$t" && mv "\$t" "$REGISTRY"
    printf '# Persona\n' >"$TMP/persona.\$n.md" ;;
  "org set") source "$TMP/src.sh"; JSON_MODE=0; cmd_org "\${a[@]:1}" ;;
esac
exit 0
SH
chmod +x "$TMP/self.sh"
_compose_self() { printf '%s' "$TMP/self.sh"; }
registry_write() { cat >"$REGISTRY"; }
persona_target() { printf '%s/persona.%s.md' "$TMP" "$1"; }
persona_append_block() { printf '%s' "$3" >>"$TMP/persona.$1.md"; }
_pack_as() { shift; "$@"; }
sudo() { [[ "${1:-}" == -u ]] && shift 2; "$@"; }
_skill_list_json() { printf '[]'; }; _team_handoff_ensure() { return 1; }

box() { rm -rf "$STATE_DIR/teams" "$STATE_DIR/tasks" "$TMP"/persona.*; mkdir -p "$STATE_DIR/tasks"; printf '{"schemaVersion":2,"agents":{}}\n' >"$REGISTRY"; tasks_db_init; }
imp() { ( cmd_team import "$TMP/shop.5dive.yaml" ) >"$TMP/out" 2>&1 || cat "$TMP/out"; }
# shellcheck disable=SC2034  # read by cmd_org
titles() { ( JSON_MODE=1; cmd_org ls ) | jq -r '.data.agents | sort_by(.name) | map("\(.name)=\(.title // "")") | join(" ")'; }

# ============ T. THE IMPORT ===================================================
box; imp
eq_t 'T1 ACCEPTANCE: each title is the role in the team file' 'axe=Ads clicker=Operator clip=Manager dude=Research' "$(titles)"
eq_t 'T1b the lead still carries the routing tag, in his role only' 'Manager coordinator' "$(db "SELECT role FROM agents_org WHERE name='clip';")"

db "UPDATE agents_org SET title='Trend hunter' WHERE name='dude';"
eq_t 'T2 a typed title is left alone' '' "$(_compose_title_for dude Research clip)"
eq_t 'T2b one that came from the old role follows the new one' 'Paid ads' "$(_compose_title_for axe 'Paid ads' clip)"
eq_t "T2c the lead's too, past his tag" 'Shop lead' "$(_compose_title_for clip 'Shop lead' '')"
spec=$(jq -cn '{agents:{dude:{role:"Scout",reports_to:"clip"},axe:{role:"Paid ads",reports_to:"clip"}}}')
for n in dude axe; do ( _compose_replace_role_md() { return 1; }; _compose_premium_refresh_seat "$spec" "$n" "$TMP" "$TMP/self.sh" ) >/dev/null 2>&1; done
eq_t 'T2d and so on a real update of the team' 'axe=Paid ads clicker=Operator clip=Manager dude=Trend hunter' "$(titles)"

eq_t "T3 a lead's tag is not his job" 'Marketing' "$(_compose_role_title 'Marketing coordinator' '')"
eq_t 'T3b a member who IS a coordinator keeps the word' 'Event coordinator' "$(_compose_role_title 'Event coordinator' clip)"
eq_t 'T3c a role written as a paragraph is no title' '' "$(_compose_role_title "$(printf 'x%.0s' {1..61})" clip)"

# ============ M. A STORE FROM BEFORE ==========================================
box
db "INSERT INTO agents_org (name, role, title, reports_to) VALUES
      ('clip','Manager coordinator',NULL,NULL), ('dude','Research',NULL,'clip'), ('axe','Ads','My ads man','clip'),
      ('desk','Support — gate notifier',NULL,'clip'), ('solo','Writer',NULL,NULL);
    INSERT INTO team_members (team, agent) VALUES ('shop','clip'),('shop','dude'),('shop','axe'),('shop','desk');
    DELETE FROM task_prefs WHERE key='team_titles_filled';
    UPDATE task_prefs SET value='11187-1' WHERE key='schema_epoch';"
tasks_db_init
eq_t 'M1 ACCEPTANCE: a team already hired gets its titles; a typed one, a routing tag and a solo agent are left' \
  'axe=My ads man clip=Manager desk= dude=Research solo=' "$(titles)"
db "UPDATE agents_org SET title=NULL WHERE name='dude'; UPDATE task_prefs SET value='11187-1' WHERE key='schema_epoch';"
tasks_db_init
eq_t 'M2 once: a title cleared afterwards stays cleared' 'axe=My ads man clip=Manager desk= dude= solo=' "$(titles)"

# ============ C. CONTROL ======================================================
sed '/oargs+=("--title=\$title")/d' src/cmd_compose.sh >"$TMP/old_compose.sh"
eq_t 'C0 PREMISE: the control really drops the title' 2 "$(diff src/cmd_compose.sh "$TMP/old_compose.sh" | grep -c '^<')"
# shellcheck source=/dev/null
source "$TMP/old_compose.sh"; set +e; _compose_self() { printf '%s' "$TMP/self.sh"; }
box; imp
eq_t 'C1 CONTROL: without it no member has a title, which is what the app showed' 'axe= clicker= clip= dude=' "$(titles)"

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[[ "$FAIL" == 0 ]]
