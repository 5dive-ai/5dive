#!/usr/bin/env bash
# DIVE-12087 — a file you name to a 5dive command is read with your own access.
#
#   H1-H9  the helpers: what is read as the caller, what is not, and what a stage is.
#   N1-N28 the commands that take a file: one the caller cannot open is refused and
#          its text shows up nowhere; the caller's own file works.
#   M1-M7  memory: through sudo it is the caller's sessions and stores.
#   L1     LINT: a flag that names a file is read through a helper.
#   R1-R4  the same on a real root (CI, or FIVE_ROOT_ARMS=1 on a throwaway server).
#
# Run: bash tests/named_file_own_access_unit.sh   (no root, no network)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; [[ -n "${TMP:-}" ]] && rm -rf "${TMP:?}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."; ROOT="$PWD"
. tests/lib/actor_seam.sh
TMP="$(mktemp -d /tmp/named-own.XXXXXX)" || exit 1

SRCS=(header.sh lib/error_codes.sh lib/output.sh lib/validation.sh
      lib/agent_setup.sh lib/state.sh lib/broker.sh lib/audit.sh lib/registry.sh
      lib/disk.sh lib/verify_policy.sh lib/tasks_db.sh lib/actor.sh lib/reflex.sh lib/limit_alerts.sh lib/box_token.sh
      cmd_task.sh cmd_org.sh cmd_project.sh cmd_objective.sh cmd_reflex.sh cmd_reflex_login_marker.sh cmd_reflex_pick_ref.sh
      cmd_usage.sh constitution_kernel.sh cmd_constitution.sh cmd_memory.sh cmd_compose.sh cmd_pack.sh cmd_team_pack.sh cmd_pack_apps.sh
      cmd_route.sh cmd_route_app.sh cmd_agent_avatar.sh cmd_trigger.sh)
for f in "${SRCS[@]}"; do
  # shellcheck source=/dev/null
  source "src/$f"
done
STATE_DIR="$TMP/state"; TASKS_DIR="$STATE_DIR/tasks"; TASKS_DB="$TASKS_DIR/tasks.db"; BOX_CONFIG="$STATE_DIR/box.json"
REGISTRY="$STATE_DIR/agents.json"; AUDIT_LOG=""
JSON_MODE=1; mkdir -p "$TASKS_DIR" "$TMP/bin"
printf '{"agents":{}}\n' >"$REGISTRY"; printf '{"verify":"delivered-only"}\n' >"$BOX_CONFIG"
set +e
PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n       %s\n' "$1" "${2:-}"; }
cmd_send() { :; }
_task_send_owner() { :; }
require_root() { :; }
tasks_db_init >/dev/null 2>&1

ME=$(id -un); MYUID=$(id -u)
# LOCKED holds what only root can open: closed for as long as the caller's own
# process runs, open to this one.
LOCKED="$TMP/locked"; mkdir "$LOCKED"; export LOCKED
runuser() { local rc; printf '%s\n' "$2" >>"$TMP/drops"; shift 3; chmod 0 "$LOCKED"; OWN=1 "$@"; rc=$?; chmod 700 "$LOCKED"; return "$rc"; }
at_root() {  # <SUDO_UID> <SUDO_USER> <cmd...>
  local u="$1" n="$2"; shift 2; : >"$TMP/drops"
  ( _gate_is_root() { return 0; }; _own_rights_at_root() { return 0; }; SUDO_UID="$u"; SUDO_USER="$n"; "$@"; rc=$?; _own_stage_drop 2>/dev/null; exit $rc ) >"$TMP/out" 2>"$TMP/err" </dev/null; RC=$?
  OUT=$(cat "$TMP/out"); ERR=$(cat "$TMP/err"); DROPS=$(sort -u "$TMP/drops")
}
mine()   { at_root "$MYUID" "$ME" "$@"; }
nobody() { at_root "" "" "$@"; }
MARK="ROOTONLYTEXT"
leaked() { [[ "$OUT$ERR" == *"$MARK"* ]]; }
# refused <label> <cmd...>: through sudo it fails and the locked text is not shown
refused() { local l="$1"; shift; mine "$@"; [[ $RC -ne 0 ]] && ! leaked && ok_t "$l" || bad_t "$l" "rc=$RC $(head -c 300 "$TMP/out") $(head -c 300 "$TMP/err")"; }
# works <label> <text> <cmd...>: through sudo it succeeds, read as the caller, and shows <text>
works() { local l="$1" want="$2"; shift 2; mine "$@"; [[ $RC -eq 0 && "$OUT$ERR" == *"$want"* && "$DROPS" == "$ME" ]] && ok_t "$l" || bad_t "$l" "rc=$RC drops=[$DROPS] $(head -c 300 "$TMP/out") $(head -c 300 "$TMP/err")"; }

printf '%s\n' "$MARK" >"$LOCKED/note"; printf 'my own words\n' >"$TMP/note"
ln -s "$LOCKED/note" "$TMP/link"

# ── H the helpers ────────────────────────────────────────────────────────────
refused "H1 a file the caller cannot open is not read" _own_rights_cat "$LOCKED/note"
refused "H2 nor through the caller's own link to it"   _own_rights_cat "$TMP/link"
works   "H3 the caller's own file is" "my own words"   _own_rights_cat "$TMP/note"
nobody _own_rights_cat "$LOCKED/note"
[[ $RC -eq 0 && "$OUT" == "$MARK" && -z "$DROPS" ]] && ok_t "H4 root itself, with nobody behind it, reads as before" || bad_t "H4" "rc=$RC $OUT"
[[ "$(_own_rights_cat "$LOCKED/note")" == "$MARK" ]] && ok_t "H5 without sudo nothing changes" || bad_t "H5"
taken() { local p=""; _own_rights_take p "$1" || return; printf '%s|%s|%s' "$p" "$(stat -c %a "${p%/*}")" "$(cat "$p")"; }
mine taken "$TMP/note"
[[ "$OUT" == */5dive-own.*"/note|700|my own words" && ! -e "${OUT%%|*}" ]] && ok_t "H6 a reader that needs a path gets a private copy, gone at the end" || bad_t "H6 copy" "$OUT $ERR"
mine taken "$LOCKED/none"; a=$RC; mine taken "$LOCKED"; [[ $a -eq 2 && $RC -eq 1 ]] && ok_t "H7 no such file and unreadable are told apart, as the caller sees them" || bad_t "H7" "$a $RC"
stage() { _own_stage_trust "$LOCKED"; _own_rights_cat "$1"; }
mine stage "$LOCKED/note"; a="$OUT$DROPS"
printf '%s\n' "$MARK" >"$TMP/beside"; mine stage "$LOCKED/../beside"
[[ "$a" == "$MARK" && "$DROPS" == "$ME" ]] && ok_t "H8 5dive's own stage is read as it is; '..' out of it is not" || bad_t "H8" "$a [$DROPS]"
env_after() { _own_stage_trust "$LOCKED"; _own_rights_run bash -c 'printf "%s" "${_OWN_STAGE_IN:-none}"'; }
mine env_after; [[ "$OUT" == none ]] && ok_t "H9 the caller's own processes are not told of it" || bad_t "H9" "$OUT"

# ── N commands that take a file ──────────────────────────────────────────────
seat() { local who="$1" u="$SUDO_UID" n="$SUDO_USER" _ACTOR_SEAM_UID="$MYUID"; shift; actor_seam_as "$who"; SUDO_UID="$u" SUDO_USER="$n"; "$@"; }
board() { sqlite3 "$TASKS_DB" .dump | grep -c "$1"; }
refused "N1 task add --body-file" seat maker cmd_task_add "named body" --assignee=maker --priority=high --body-file="$LOCKED/note"
works   "N2 and the caller's own file becomes the body" '"ident"' seat maker cmd_task_add "named body" --assignee=maker --priority=high --body-file="$TMP/note"
task() { ( actor_seam_as maker; cmd_task_add "$@" --assignee=maker --priority=high 2>/dev/null | jq -r '.data.ident // empty' ); }
T=$(task "for a result"); refused "N3 task done --result-file" seat maker cmd_task_done "$T" --result-file="$LOCKED/note"
T=$(task "for an ask"); refused "N4 task need --ask-file" seat maker cmd_task_need "$T" --type=manual --ask-file="$LOCKED/note"
[[ "$(board "$MARK")" == 0 && "$(board 'my own words')" -ge 1 ]] && ok_t "N5 the board holds the caller's text and none of the other" || bad_t "N5 board" "$(board "$MARK") $(board 'my own words')"
T=$(task "a loop" --recurring="0 9 * * *" --body="old words"); refused "N6 task loop suggest --body-file" seat maker cmd_task_loop suggest "$T" --body-file="$LOCKED/note"

H='<html><title>Sign in</title><form action="/login"><input name="session_password" type="password"></form></html>'
printf '%s\n' "$H" >"$TMP/out.html"; sed "s/session_password/$MARK/" "$TMP/out.html" >"$LOCKED/out.html"
lm() { _reflex_login_marker example.com --url=https://example.com/ --backend=fake:first "$@"; }
refused "N7 reflex login-marker --logged-out" lm --logged-out="$LOCKED/out.html"
refused "N8 a second render"                  lm --logged-out="$TMP/out.html" --logged-out="$LOCKED/out.html"
refused "N9 --logged-in"                      lm --logged-out="$TMP/out.html" --logged-in="$LOCKED/out.html"
printf '{"probe":{"logged_out_when_dom_matches":"%s"}}\n' "$MARK" >"$LOCKED/ad.json"
refused "N10 --compare"                       lm --logged-out="$TMP/out.html" --compare="$LOCKED/ad.json"
works   "N11 the caller's own render works" session_password lm --logged-out="$TMP/out.html"
printf '{"nodes":[{"ref":"e1","role":"button","name":"%s"}]}\n' "$MARK" >"$LOCKED/tree.json"
refused "N12 reflex pick-ref --tree" _reflex_pick_ref example.com --tree="$LOCKED/tree.json" --op=click --intent=go --backend=fake:first

printf 'version: 2\nagents:\n  ann:\n    type: claude\n    role: %s\n' "$MARK" >"$LOCKED/5dive.yaml"
refused "N13 up -f: the spec" _compose_parse "$LOCKED/5dive.yaml"
sed "s/$MARK/writer/" "$LOCKED/5dive.yaml" >"$TMP/5dive.yaml"
works "N14 the caller's own spec parses" writer _compose_parse "$TMP/5dive.yaml"
persist() { _team_persist_manifest "$1" "$2" && cat "$(_team_manifest_path "$1")"; }
refused "N15 team import: the saved copy of the template" persist locked "$LOCKED/5dive.yaml"
role() { _compose_persona_target() { :; }; local SPEC='{"agents":{"ann":{"type":"claude","instructions_file":"'"$1"'"}}}'
  TYPE_PERSONA_FILE[claude]=".claude/CLAUDE.md"; _own_rights_cat() { printf 'read:%s\n' "$1" >&2; return 1; }; _compose_write_role_md "$SPEC" ann "$TMP"; }
mine role "$LOCKED/note"
[[ "$ERR" == *"read:$LOCKED/note"* ]] && ! leaked && ok_t "N16 a file the spec names is read the same way" || bad_t "N16" "$ERR"

mkdir -p "$TMP/pk"; jq -n --arg m "$MARK" '{packFormat:1, agentName:$m, includes:{}}' >"$TMP/pk/manifest.json"
tar -czf "$LOCKED/p.tar.gz" -C "$TMP/pk" manifest.json; cp "$LOCKED/p.tar.gz" "$TMP/p.tar.gz"
refused "N17 agent inspect, and import, a pack" cmd_inspect "$LOCKED/p.tar.gz"
works   "N18 the caller's own pack is read" "$MARK" cmd_inspect "$TMP/p.tar.gz"
# The real export up to its check of the packed facts, which here prints them.
facts() { require_agent() { :; }; _pack_memory_kind() { echo atoms; }; _pack_secret_tripwire() { cat "$1"/*.md; exit 0; }
  cmd_export ann --approve-memory="$1" -o "$TMP/x.tgz"; }
fact() { printf -- '---\nname: f\ntype: reference\n---\n%s\n' "$1"; }
mkdir "$TMP/facts" "$TMP/facts2"; fact "fact one" | tee "$TMP/facts/a.md" >"$TMP/facts2/a.md"; fact "$MARK" >"$LOCKED/b.md"; ln -s "$LOCKED/b.md" "$TMP/facts/b.md"
refused "N19 agent export --approve-memory: a link in the folder to a locked file" facts "$TMP/facts"
works   "N20 the caller's own facts are packed" "fact one" facts "$TMP/facts2"
mkfifo "$TMP/pk/x.md"; tar -czf "$TMP/dev.tar.gz" -C "$TMP/pk" manifest.json x.md; mkdir "$TMP/st"
_pack_safe_extract "$TMP/dev.tar.gz" "$TMP/st"; [[ $? -eq 2 && ! -e "$TMP/st/x.md" ]] && ok_t "N21 a pack member that is not a file or a folder is refused" || bad_t "N21" "$(ls -l "$TMP/st")"
face() { _agent_avatar_fetch "$1" "$TMP/face" && cat "$TMP/face"; }
refused "N22 agent avatar set" face "$LOCKED/note"
# The real export up to its check of the note, which here prints it.
note() { _route_list_lines() { echo "shop 3000 zed"; }; id() { [[ "$*" == "-u agent-zed" ]] || command id "$@"; }; _route_app_note_why() { printf 'NOTE %s' "$1"; }
  cmd_route_export shop --note-file="$1"; }
refused "N23 route export --note-file" note "$LOCKED/note"
mine note "$TMP/note"; [[ "$OUT$ERR" == *"NOTE my own words"* && "$DROPS" == "$ME" ]] && ok_t "N24 the caller's own note is used" || bad_t "N24" "$OUT $ERR"
mkdir "$TMP/con"; _constitution_write_runtime "$TMP/con"; node "$TMP/con/constitution-cli.mjs" constitution-render >"$TMP/c.yaml" 2>/dev/null; cp "$TMP/c.yaml" "$LOCKED/c.yaml"
COUNCIL_DIR="$TMP/council"; COUNCIL_GENESIS="$COUNCIL_DIR/genesis.json"; COUNCIL_LINEAGE="$COUNCIL_DIR/lineage.jsonl"; mkdir -p "$COUNCIL_DIR"
refused "N25 constitution set --file" _constitution_set set --file="$LOCKED/c.yaml" --dry-run
works   "N26 the caller's own document is taken" dryRun _constitution_set set --file="$TMP/c.yaml" --dry-run
mine cmd_trigger_receive hook --payload-file="$LOCKED/note" --event=x
[[ $RC -ne 0 && "$OUT$ERR" == *"must name a readable"* ]] && ok_t "N27 trigger receive --payload-file" || bad_t "N27" "rc=$RC $OUT $ERR"
# These sit behind a whole seat or a bot: the line that reads the file.
for l in 'cmd_memory_sheet.sh:_own_rights_take seed ' 'cmd_cos.sh:_own_rights_take avatar ' 'cmd_agent_create.sh:_own_rights_take telegram_cos_avatar ' 'cmd_pack.sh:_own_rights_take pfile ' 'cmd_pack.sh:_own_rights_take from_persona ' 'cmd_route_app.sh:_own_rights_take file ' 'task/ab.sh:_own_rights_cat "$b_file"'; do
  grep -qF -- "${l#*:}" "src/${l%%:*}" && ok_t "N28 ${l%%:*} reads through ${l#*:}" || bad_t "N28 $l"
done

# ── M memory ─────────────────────────────────────────────────────────────────
# The command starts itself again as the caller, whose home this is. Root's home is
# the one this process has.
printf 'cd %q\nfor f in' "$ROOT" >"$TMP/self"; printf ' %q' "${SRCS[@]}" >>"$TMP/self"
cat >>"$TMP/self" <<'SELF'
; do . "src/$f"; done
set +e; JSON_MODE=0; AUDIT_LOG=""; a=(); for x in "$@"; do [[ "$x" == --json ]] && JSON_MODE=1 || a+=("$x"); done
[[ "${a[0]}" == memory ]] && cmd_memory "${a[@]:1}"
SELF
_memory_self() { printf '%s' "$TMP/self"; }
getent() { [[ "$*" == "passwd $ME" ]] && printf '%s:x:%s:%s::%s:/bin/bash\n' "$ME" "$MYUID" "$(id -g)" "$TMP/callerhome" || command getent "$@"; }
mkhome() {  # <home> <word>
  local p="$1/.claude/projects/-w" i; mkdir -p "$p/memory"
  printf -- '---\nname: zebra\ntype: reference\n---\nzebra %s\n' "$2" >"$p/memory/zebra.md"; printf '# Memory\n' >"$p/memory/MEMORY.md"
  for i in 1 2 3 4 5 6; do jq -cn --arg t "$2 is what line $i of this talk says, long enough to read" '{type:"user",message:{role:"user",content:$t}}'; done >"$p/s1.jsonl"
  touch -d '2 hours ago' "$p/s1.jsonl"
}
mkhome "$LOCKED/roothome" "$MARK"; mkhome "$TMP/callerhome" callerword
export HOME="$LOCKED/roothome" FIVEDIVE_WIKI_ROOT="$TMP/nowiki"; JSON_MODE=0
DIST="cat >$TMP/got; echo '{\"atoms\":[]}'"
: >"$TMP/got"; mine cmd_memory consolidate --force --distiller="$DIST"
grep -q callerword "$TMP/got" && ! grep -q "$MARK" "$TMP/got" && ok_t "M1 consolidate through sudo reads the caller's sessions, not root's" || bad_t "M1" "rc=$RC $(grep -c "$MARK" "$TMP/got") $OUT $ERR"
works   "M2 search through sudo finds the caller's memory" callerword cmd_memory search zebra
leaked && bad_t "M3 and root's was in it" "$OUT" || ok_t "M3 and none of root's"
works   "M4 get: the same" callerword cmd_memory get zebra
refused "M5 get --roots: a folder the caller cannot open" cmd_memory get zebra --roots="$LOCKED/roothome/.claude/projects/-w/memory"
nobody cmd_memory get zebra
[[ "$OUT" == *"$MARK"* && -z "$DROPS" ]] && ok_t "M6 root itself reads root's memory, as before" || bad_t "M6" "rc=$RC $OUT $ERR"
other() { _memory_is_callers "$@" && echo again || echo here; }
mine other search x --agent=ann; a="$OUT"; mine other doctor --all; a+="$OUT"; mine other add x; a+="$OUT"; mine other history --root=/x --agent=ann; a+="$OUT"
[[ "$a" == hereherehereagain ]] && ok_t "M7 another agent's store, asked for by name, is read as before" || bad_t "M7" "$a"

# ── L lint ───────────────────────────────────────────────────────────────────
# Every variable a file flag fills, read raw. A new one goes through _own_rights_cat
# or _own_rights_take (src/lib/board_hop.sh).
bad=$(grep -nE '(\$\(cat (-- )?|<|cp (-- )?|\$\(<)"\$(body_file|b_file|_RA_NOTE|template_src|ipath|from_persona|approve_memory)"' -r src | grep -v ': *#')
[[ -z "$bad" ]] && ok_t "L1 LINT: no file flag is read past the helpers" || bad_t "L1" "$bad"

# ── R real root ──────────────────────────────────────────────────────────────
if [[ ( -n "${CI:-}" || "${FIVE_ROOT_ARMS:-}" == 1 ) && "$MYUID" != 0 ]] && sudo -n true 2>/dev/null; then
  chmod 755 "$TMP"; sudo -n install -d -m 700 "$TMP/r"; echo "$MARK" | sudo -n tee "$TMP/r/f" >/dev/null
  printf 'cd %q; for f in lib/board_hop.sh lib/error_codes.sh lib/output.sh lib/actor.sh; do . "src/$f"; done; "$@"\n' "$ROOT" >"$TMP/drive.sh"
  real() { sudo -n bash "$TMP/drive.sh" "$@" 2>"$TMP/err"; }
  got=$(real _own_rights_cat "$TMP/r/f"); rc=$?;  [[ $rc -ne 0 && -z "$got" && "$(<"$TMP/err")" != *"command not found"* ]] && ok_t "R1 REAL: a file only root can open is refused" || bad_t "R1" "rc=$rc [$got]"
  got=$(real _own_rights_cat "$TMP/note");        [[ "$got" == "my own words" && "$(<"$TMP/err")" != *"command not found"* ]] && ok_t "R2 REAL: the caller's own file is read" || bad_t "R2" "$got $(<"$TMP/err")"
  ln -s "$TMP/r/f" "$TMP/rlink"; got=$(real _own_rights_cat "$TMP/rlink"); [[ -z "$got" ]] && ok_t "R3 REAL: nor through a link" || bad_t "R3" "$got"
  got=$(sudo -n env -u SUDO_UID -u SUDO_USER bash "$TMP/drive.sh" _own_rights_cat "$TMP/r/f"); [[ "$got" == "$MARK" ]] && ok_t "R4 REAL: root itself still reads it" || bad_t "R4" "$got"
  sudo -n rm -rf "${TMP:?}/r"
else
  echo "SKIP - R1-R4 real root: runs in CI, or with FIVE_ROOT_ARMS=1 on a throwaway server"
fi

echo "TESTS pass=$PASS fail=$FAIL"
(( FAIL == 0 ))
