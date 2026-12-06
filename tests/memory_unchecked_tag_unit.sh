#!/usr/bin/env bash
# DIVE-10026: an unchecked note (confidence: low, or a no_check: reason, which is
# what the distiller and `memory add --no-check` write) must not read like a
# checked fact. `memory search` (index rows and snippets) leads its row with
# "UNCHECKED, treat as a lead"; `memory get` prints that line, with the reason,
# above the body. A checked note and a medium-confidence one get no tag, and
# ranking does not move. Synthetic stores in a tempdir; no root, no network.
# Run: bash tests/memory_unchecked_tag_unit.sh
set -uo pipefail
# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
# Three-state: if the helper is unreachable (a staged copy that did not carry
# tests/lib/), the log says NO TREE WAS NAMED rather than falling silent, and a
# `set -e` harness is not killed by a failed source.
# NOTE the absence of `2>/dev/null`. Redirecting the source's stderr would also
# swallow the helper's own stderr line, which IS the payload.
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src
command -v node >/dev/null 2>&1 || { echo "SKIP: node absent"; exit 0; }
TMP="$(mktemp -d /tmp/mem-unchecked-unit.XXXXXX)"
# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh; do source "$SRC/$f"; done
# shellcheck source=/dev/null
source "$SRC/cmd_memory.sh"
JSON_MODE=0
type box_projects_root >/dev/null 2>&1 || box_projects_root() { :; }
set +e
PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
TAG='UNCHECKED, treat as a lead'

STORE="$TMP/proj/memory"; mkdir -p "$STORE"
mk() { # mk <slug> <extra frontmatter line or empty> <body>
  { printf -- '---\nname: %s\ndescription: archive login %s\n' "$1" "$1"
    [ -n "$2" ] && printf '%s\n' "$2"
    printf 'metadata:\n  type: reference\n---\n\n%s\n' "$3"; } > "$STORE/$1.md"
}
mk low_fact     'confidence: low'                        'The archive login expires after 30 days.'
mk nocheck_fact 'no_check: "distilled from a transcript"' 'The archive login lives in the shared connector.'
mk checked_fact 'check: "cmd: true"'                     'The archive login is per agent.'
mk medium_fact  'confidence: medium'                     'The archive login needs a captcha.'

idx="$(_memory_search "archive login" --index --roots="$STORE" 2>&1)"
row() { grep -E "^\[[0-9.]+\] .*$1" <<<"$idx" | head -1; }
case "$(row low_fact)"     in "["*"] $TAG · low_fact "*)     ok_t "U1 index: low confidence leads with the tag" ;; *) bad_t "U1 low row" "$(row low_fact)" ;; esac
case "$(row nocheck_fact)" in "["*"] $TAG · nocheck_fact "*) ok_t "U2 index: no_check leads with the tag" ;; *) bad_t "U2 no_check row" "$(row nocheck_fact)" ;; esac
case "$(row checked_fact)" in *"$TAG"*) bad_t "U3 checked fact tagged" "$(row checked_fact)" ;; "["*"] checked_fact "*) ok_t "U3 index: a checked fact has no tag" ;; *) bad_t "U3 row missing" "$idx" ;; esac
case "$(row medium_fact)"  in *"$TAG"*) bad_t "U4 medium tagged" "$(row medium_fact)" ;; *"confidence:medium"*) ok_t "U4 index: medium keeps its own flag, no tag" ;; *) bad_t "U4 row" "$(row medium_fact)" ;; esac
case "$(row low_fact)"     in *"confidence:low"*) bad_t "U5 low still carries the old flag too" "$(row low_fact)" ;; *) ok_t "U5 the tag replaces the bare confidence:low flag" ;; esac
[ "$(grep -c '^\[' <<<"$idx")" = 4 ] && ok_t "U6 every row still starts with its score" || bad_t "U6 row shape" "$idx"

snip="$(_memory_search "archive login" --roots="$STORE" 2>&1)"
grep -qE "^\[[0-9.]+\] $TAG · .*nocheck_fact\.md" <<<"$snip" && ok_t "U7 snippet: no_check leads with the tag" || bad_t "U7 snippet" "$snip"
grep -qE "^\[[0-9.]+\] $TAG · .*checked_fact\.md" <<<"$snip" && bad_t "U8 snippet: checked fact tagged" "$snip" || ok_t "U8 snippet: checked fact untagged"

g="$(_memory_get nocheck_fact --roots="$STORE" 2>&1)"
first="$(grep -v -e '^$' -e '^══' <<<"$g" | head -1)"
case "$first" in "$TAG (no check: distilled from a transcript)"*) ok_t "U9 get: the tag and reason come first" ;; *) bad_t "U9 get header" "$g" ;; esac
g="$(_memory_get low_fact --roots="$STORE" 2>&1)"
grep -q "^$TAG (confidence: low)" <<<"$g" && ok_t "U10 get: low confidence header" || bad_t "U10 get low" "$g"
g="$(_memory_get checked_fact medium_fact --roots="$STORE" 2>&1)"
grep -q "$TAG" <<<"$g" && bad_t "U11 get: checked/medium tagged" "$g" || ok_t "U11 get: checked and medium facts have no header"

# M1 mutant: an isUnchecked that never fires leaves U2 untagged, so U2 is live.
sed 's/const isUnchecked = (m) => .*/const isUnchecked = (m) => false;/' "$SRC/cmd_memory.sh" > "$TMP/mut.sh"
grep -q 'const isUnchecked = (m) => false;' "$TMP/mut.sh" || bad_t "M1 sed missed"
mut="$( (source "$TMP/mut.sh"; _memory_search "archive login" --index --roots="$STORE") 2>&1)"
grep -q "$TAG · nocheck_fact" <<<"$mut" && bad_t "M1 mutant still tags" "$mut" || ok_t "M1 the never-tag mutant drops U2's tag (U2 is live)"

echo "memory unchecked tag: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
