#!/usr/bin/env bash
# DIVE-9741 unit harness: every store keeps a LOCAL edit-by-edit history, and
# any past wording can be seen and brought back.
#
# The row's acceptance, in order: add a fact, supersede it, run consolidate —
# `memory history` shows all three; `memory restore` brings back the first
# wording; a second seat cannot read the first seat's history. Plus the
# bounds: text only, a size cap, nothing pushed, restore is a NEW revision.
#
# OFFLINE BY CONSTRUCTION: the distiller is a stub script; no model, no remote.
#
# MUTANT ARMS: MEMHIST_MUTANT=<name> sources a source with one guard removed;
# the harness drives itself once per mutant and each must go RED. Run with no
# mutant for the real verdict:  bash tests/memory_history_unit.sh
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; [ -n "${MEMHIST_MUTANT:-}" ] || echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1
SRC=src
SELF="$(pwd)/tests/memory_history_unit.sh"

TMP="$(mktemp -d /tmp/mem-history-unit.XXXXXX)"

MEM_SRC=$(cat "$SRC/cmd_memory.sh")
mutate() { # <exact line> <replacement> — refuse if the line is not there
  grep -qxF -- "$1" <<<"$MEM_SRC" || { echo "MUTANT DID NOT APPLY: $MEMHIST_MUTANT" >&2; exit 3; }
  MEM_SRC=$(F="$1" R="$2" python3 -c 'import os,sys; s=sys.stdin.read(); print(s.replace(os.environ["F"]+"\n", os.environ["R"]+"\n", 1), end="")' <<<"$MEM_SRC")
}
case "${MEMHIST_MUTANT:-}" in
  "") ;;
  add-no-commit)     mutate '  [ -n "${_MEM_HIST_DEFER:-}" ] || hist_rev=$(_memory_hist_commit "$dir" "$hmsg" 2>/dev/null) || hist_rev=""' '  :' ;;
  private-readable)  mutate '    ( umask 077; _memory_hist_git "$store" init -q --template= ) >/dev/null 2>&1 || return 1' '    ( umask 022; _memory_hist_git "$store" init -q --template= ) >/dev/null 2>&1 || return 1'
                     mutate '    _memory_hist_as "$runas" chmod 700 "$gd" 2>/dev/null || true' '    :' ;;
  no-size-cap)       mutate '  done < <(find "$store" -path "$gd" -prune -o -type f -size +"${cap}"k -print0 2>/dev/null)' '  done < <(:)' ;;
  restore-no-presnap) mutate '  _memory_hist_commit "$s" "before restore of $p" >/dev/null 2>&1 || true' '  :' ;;
  consolidate-no-snap) mutate '    hist_rev=$(_memory_hist_commit "$dir" "consolidate: $written atom(s) from $processed session(s)" 2>/dev/null) || hist_rev=""' '    :' ;;
  no-defer)          mutate '      addout=$(printf '"'"'%s\n'"'"' "$a_body" | ( _MEM_HIST_DEFER=1 _memory_add \' '      addout=$(printf '"'"'%s\n'"'"' "$a_body" | ( _memory_add \' ;;
  *) echo "unknown mutant $MEMHIST_MUTANT" >&2; exit 3 ;;
esac

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh; do
  source "$SRC/$f"
done
# shellcheck source=/dev/null
source /dev/stdin <<<"$MEM_SRC"
JSON_MODE=0
set +e

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok   — $1"; }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL — $1"; }
check(){ if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (want '$3', got '$2')"; fi; }

unset FIVEDIVE_MEMORY_DISTILLER MEMORY_HISTORY MEMORY_HISTORY_MAX_KB
export REGISTRY="$TMP/no-registry.json"
export STATE_DIR="$TMP/state"; mkdir -p "$STATE_DIR"
export FIVEDIVE_WIKI_ROOT="$TMP/no-wiki"
export HOME="$TMP/home"
PROJ="$HOME/.claude/projects/proj"
STORE="$PROJ/memory"
mkdir -p "$STORE"; printf '# Memory index\n\n' > "$STORE/MEMORY.md"
printf -- '---\nname: old-fact\n---\nthere before history\n' > "$STORE/user_old_fact.md"
GD="$STORE/.5dive-history"

addfact() { # <name> <body> [extra flags] — through the real add path
  local n="$1" b="$2"; shift 2
  printf '%s\n' "$b" | ( _memory_add --name="$n" --type=project --description="where invoices go" \
    --no-dedup "$@" ) >/dev/null 2>&1
}
jhist() { ( JSON_MODE=1; _memory_history "$@" ) 2>/dev/null; }
revs_of() { jhist "$@" | jq -r '.data.revisions[].message'; }

echo "== add, supersede, consolidate: history shows all three =="
addfact invoice-route "Invoices go to finance@ by email." ; check "add exits 0" "$?" "0"
[ -d "$GD" ] && ok "the store now has a history" || bad "no $GD after memory add"
first=$(jhist --limit=50 | jq -r '.data.revisions[-1].message')
check "the FIRST revision is the store as found" "$first" "history begins: the store as found"
jhist --limit=50 | jq -e '.data.revisions[-1].files | index("user_old_fact.md")' >/dev/null \
  && ok "the pre-existing atom is in the first revision" || bad "pre-existing atom missing from the first revision"

addfact invoice-route-v2 "Invoices now go through the billing portal." --supersedes=invoice-route
check "supersede exits 0" "$?" "0"
# A hand edit, the way an agent's own file tools change the store (no verb).
printf '\nhand note\n' >> "$STORE/MEMORY.md"

mk_transcript() { # <path>
  python3 - "$1" <<'PY'
import json, sys
with open(sys.argv[1], "w") as fh:
  fh.write(json.dumps({"type":"user","message":{"role":"user","content":"remember the portal"}})+"\n")
  fh.write(json.dumps({"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"ok"}]}})+"\n")
PY
}
mk_transcript "$PROJ/aaaa-1111.jsonl"; touch -d '3 hours ago' "$PROJ/aaaa-1111.jsonl"
DIST="$TMP/distiller.sh"
cat > "$DIST" <<'SH'
#!/usr/bin/env bash
cat >/dev/null
cat <<'J'
{"atoms":[
 {"type":"project","name":"portal-is-the-route","description":"invoices go via the portal","body":"The billing portal is the invoice route.","confidence":"high"},
 {"type":"feedback","name":"ask-before-billing","description":"ask before billing changes","body":"Ask before changing billing.","confidence":"medium"}]}
J
SH
chmod +x "$DIST"
( JSON_MODE=1; _memory_consolidate --distiller="$DIST" --max-sessions=1 ) > "$TMP/cons.json" 2>/dev/null
check "consolidate exits 0" "$?" "0"
check "consolidate reports its revision" "$(jq -r '.data.history_rev | type' "$TMP/cons.json")" "string"

msgs=$(revs_of --limit=50)
grep -qx 'add invoice-route' <<<"$msgs" && ok "history shows the add" || bad "no 'add invoice-route' in: $msgs"
grep -qx 'add invoice-route-v2 (supersedes invoice-route)' <<<"$msgs" && ok "history shows the supersede" || bad "no supersede revision in: $msgs"
grep -qx 'consolidate: 2 atom(s) from 1 session(s)' <<<"$msgs" && ok "history shows the consolidate pass" || bad "no consolidate revision in: $msgs"
grep -qx 'before consolidate: edits since the last snapshot' <<<"$msgs" && ok "the hand edit is its own revision, before the pass" || bad "hand edit not snapshotted before the pass"
check "the pass is ONE revision, not one per atom" "$(grep -c '^add portal-is-the-route$\|^add ask-before-billing$' <<<"$msgs")" "0"
jhist --limit=1 | jq -e '.data.revisions[0].files | (index("project_portal_is_the_route.md") and index("feedback_ask_before_billing.md"))' >/dev/null \
  && ok "the consolidate revision carries both atoms" || bad "consolidate revision is missing its atoms"

echo "== one memory's history, and its past wording =="
check "slug history lists only its own revisions" "$(revs_of invoice-route | tr '\n' '|')" "add invoice-route|"
FIRST_REV=$(jhist invoice-route | jq -r '.data.revisions[0].rev')
check "- and _ are interchangeable" "$(jhist invoice_route | jq -r '.data.file')" "project_invoice_route.md"
at_body=$( ( JSON_MODE=1; _memory_history invoice-route --at="$FIRST_REV" ) 2>/dev/null | jq -r .data.body)
grep -q 'finance@ by email' <<<"$at_body" \
  && ok "--at prints the wording at that revision" || bad "--at did not print the first wording"

echo "== restore brings back the first wording, as a NEW revision =="
printf -- '---\nname: invoice-route\n---\nWRONG: a bad consolidate rewrote this\n' > "$STORE/project_invoice_route.md"
head_before=$(_memory_hist_git "$STORE" rev-parse HEAD)
( JSON_MODE=1; _memory_restore invoice-route --at="$FIRST_REV" ) >/dev/null 2>&1; rc=$?
check "restore exits 0" "$rc" "0"
grep -q 'finance@ by email' "$STORE/project_invoice_route.md" && ok "the first wording is back on disk" || bad "restore did not bring back the first wording"
_memory_hist_git "$STORE" merge-base --is-ancestor "$head_before" HEAD \
  && ok "restore only ADDED revisions (old head is an ancestor)" || bad "restore rewrote history"
msgs=$(revs_of invoice-route --limit=10)
check "restore recorded as a revision" "$(head -n1 <<<"$msgs")" "restore project_invoice_route.md to $FIRST_REV"
grep -qx 'before restore of project_invoice_route.md' <<<"$msgs" \
  && ok "the wording it replaced was snapshotted first (restorable too)" || bad "the replaced wording was not kept: $msgs"
( _memory_restore invoice-route --at=deadbeef ) >/dev/null 2>&1; check "an unknown rev is refused (not found)" "$?" "$E_NOT_FOUND"
( _memory_restore invoice-route --at='--upload-pack=x' ) >/dev/null 2>&1; check "an option-shaped rev is refused" "$?" "$E_VALIDATION"
( _memory_restore portal-is-the-route --at="$FIRST_REV" ) >/dev/null 2>&1; check "a memory that did not exist then is refused" "$?" "$E_NOT_FOUND"
rm -f "$STORE/user_old_fact.md"; _memory_snapshot >/dev/null 2>&1
OLD=$(jhist old-fact | jq -r '.data.revisions[-1].rev')
( _memory_restore old-fact --at="$OLD" ) >/dev/null 2>&1
grep -q 'there before history' "$STORE/user_old_fact.md" 2>/dev/null && ok "a DELETED memory can be restored" || bad "deleted memory not restorable"

echo "== private stays private =="
check "a seat's history dir is 0700" "$(stat -c %a "$GD")" "700"
bad_mode=$(find "$GD" -perm /077 | head -n1)
[ -z "$bad_mode" ] && ok "nothing in it is group/other-readable" || bad "readable by others: $bad_mode"
( _memory_history --agent=someone-else ) >/dev/null 2>&1; rc=$?
if [ "$(id -u)" -ne 0 ]; then check "another seat's history is refused for a non-root caller" "$rc" "$E_PERMISSION"
else ok "(root: --agent read allowed by design, skipped)"; fi
check "no remote is ever configured" "$(_memory_hist_git "$STORE" remote | wc -l)" "0"
mkdir -p "$TMP/other"; printf 'x\n' > "$TMP/other/a.md"
# The owner guard: a store this user does not own is never committed. A store
# owned by someone else cannot be made without root, so feign it with -O's
# inverse by pointing at a path we cannot own: /proc is owned by root.
_memory_hist_commit /proc "x" >/dev/null 2>&1 && bad "committed into a store it does not own" || ok "a store it does not own is never committed"

echo "== bounded: text only, size cap =="
check "the default cap holds a 3.7 MB wiki index (8192 KB)" "$(_memory_hist_cap_kb)" "8192"
check "a junk cap falls back to the default" "$(MEMORY_HISTORY_MAX_KB=lots _memory_hist_cap_kb)" "8192"
export MEMORY_HISTORY_MAX_KB=512
head -c 700000 /dev/zero | tr '\0' 'a' > "$STORE/huge-note.md"
printf 'PNG' > "$STORE/avatar.png"
printf 'ok\n' > "$STORE/small.txt"
_memory_snapshot >/dev/null 2>&1
tracked=$(_memory_hist_git "$STORE" ls-files)
grep -qx 'huge-note.md' <<<"$tracked" && bad "a 700 KB file entered history (cap 512 KB)" || ok "a file over the cap stays out"
grep -qx 'avatar.png' <<<"$tracked" && bad "a binary entered history" || ok "non-text files stay out"
grep -qx 'small.txt' <<<"$tracked" && ok "small text files are kept" || bad "small.txt not tracked"
grep -q '\.lock$' <<<"$tracked" && bad "lock files tracked" || ok "lock files stay out"
MEMORY_HISTORY_MAX_KB=1024 _memory_snapshot >/dev/null 2>&1
tracked=$(_memory_hist_git "$STORE" ls-files); grep -qx 'huge-note.md' <<<"$tracked" && ok "the cap is a knob (MEMORY_HISTORY_MAX_KB)" || bad "raising the cap did not admit the file"
head -c 2000000 /dev/zero | tr '\0' 'b' > "$STORE/huge-note.md"
_memory_snapshot >/dev/null 2>&1
tracked=$(_memory_hist_git "$STORE" ls-files); grep -qx 'huge-note.md' <<<"$tracked" && bad "a file that GREW past the cap is still tracked" || ok "a file that grew past the cap leaves the tree"
rm -f "$STORE/huge-note.md"; _memory_snapshot >/dev/null 2>&1
unset MEMORY_HISTORY_MAX_KB

echo "== off switch, nothing-changed, json =="
n0=$(_memory_hist_git "$STORE" rev-list --count HEAD)
s=$( ( JSON_MODE=1; _memory_snapshot ) 2>/dev/null)
check "nothing changed → no revision" "$(_memory_hist_git "$STORE" rev-list --count HEAD)" "$n0"
check "snapshot JSON says so" "$(jq -r '.data.stores[0].committed' <<<"$s")" "false"
echo edit >> "$STORE/small.txt"
MEMORY_HISTORY=off _memory_snapshot >/dev/null 2>&1
check "MEMORY_HISTORY=off commits nothing" "$(_memory_hist_git "$STORE" rev-list --count HEAD)" "$n0"
_memory_snapshot >/dev/null 2>&1
check "the next snapshot picks the edit up" "$(_memory_hist_git "$STORE" rev-list --count HEAD)" "$((n0+1))"
# A seat's own git config must not reach a memory commit (hooks, signing).
mkdir -p "$HOME/hooks"; printf '#!/bin/sh\nexit 1\n' > "$HOME/hooks/pre-commit"; chmod +x "$HOME/hooks/pre-commit"
printf '[core]\n\thooksPath = %s/hooks\n[commit]\n\tgpgsign = true\n' "$HOME" > "$HOME/.gitconfig"
echo edit2 >> "$STORE/small.txt"
_memory_snapshot >/dev/null 2>&1
check "a seat's global git hooks/signing do not block the commit" "$(_memory_hist_git "$STORE" rev-list --count HEAD)" "$((n0+2))"
rm -f "$HOME/.gitconfig"

echo "== the shared wiki: group history, written by whichever seat publishes =="
WIKI="$TMP/wiki"; mkdir -p "$WIKI"; chmod 2775 "$WIKI"; printf '# index\n' > "$WIKI/index.md"
export FIVEDIVE_WIKI_ROOT="$WIKI"
printf 'A shared page.\n' | ( _memory_add --name=shared-page --store=wiki --description="a page" --no-dedup ) >/dev/null 2>&1
check "wiki add exits 0" "$?" "0"
check "the wiki history is group-shared" "$(_memory_hist_git "$WIKI" config core.sharedRepository)" "1"
[ "$(( 0$(stat -c %a "$WIKI/.5dive-history") & 020 ))" -ne 0 ] 2>/dev/null \
  && ok "the wiki history dir is group-writable" || bad "wiki history dir mode $(stat -c %a "$WIKI/.5dive-history")"
check "wiki history shows the add" "$(revs_of --store=wiki | head -n1)" "add shared-page"
check "the wiki page itself is not in a seat's store history" "$(_memory_hist_git "$STORE" ls-files | grep -c shared_page)" "0"

echo
echo "memory history: $PASS pass, $FAIL fail${MEMHIST_MUTANT:+ (mutant: $MEMHIST_MUTANT)}"
[ -n "${MEMHIST_MUTANT:-}" ] && { [ "$FAIL" -eq 0 ]; exit $?; }

echo "== mutant arms: each guard removed must turn this harness RED =="
MPASS=0; MFAIL=0
for m in add-no-commit private-readable no-size-cap restore-no-presnap consolidate-no-snap no-defer; do
  mout=$(MEMHIST_MUTANT="$m" bash "$SELF" 2>&1); mrc=$?
  if [ "$mrc" -eq 3 ]; then MFAIL=$((MFAIL+1)); echo "  FAIL — mutant $m did not apply"
  elif [ "$mrc" -ne 0 ]; then MPASS=$((MPASS+1)); echo "  ok   — mutant $m goes red ($(grep -c '  FAIL' <<<"$mout") arm(s))"
  else MFAIL=$((MFAIL+1)); echo "  FAIL — mutant $m stayed GREEN"; fi
done
echo "mutants: $MPASS red, $MFAIL survived"
[ "$FAIL" -eq 0 ] && [ "$MFAIL" -eq 0 ]
