#!/usr/bin/env bash
# DIVE-10026 — a pack may set 5dive's own env switches (manifest config.env), and
# nothing else. A genealogy pack wanted the browser finish check off
# (FIVEDIVE_BROWSER_FINISH_CHECK=0) and had no way to set it.
#
# Runs the import's and export's OWN jq programs (_pack_env_merge_jq,
# _pack_env_jq), not copies. No root, no network.
#   E1 a FIVEDIVE_* switch lands in settings.json .env
#   E2 a seat key already set wins (an owner's own setting survives a pack update)
#   E3 non-FIVEDIVE names, credential-shaped names and non-scalar values are left out
#   E4 no config.env, or a non-object one: settings unchanged
#   E5 export's filter: the same allowlist over the seat's .env
#   E6 import and export call these programs
#   M1 a mutant with no name filter lets PATH through, so E3 is live
# Run: bash tests/pack_import_env_unit.sh
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1
SRC=src
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/models.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
# shellcheck source=/dev/null
source "$SRC/cmd_pack.sh"
set +e

pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
no()  { printf '  FAIL %s\n' "$1"; fail=$((fail+1)); }
is()  { [[ "$2" == "$3" ]] && ok "$1" || no "$1 (got '$2', want '$3')"; }

merge() { jq -c --argjson penv "$2" "$(_pack_env_merge_jq)" <<<"$1"; }

SEAT='{"model":"opus","env":{"CLAUDE_CODE_X":"1"},"hooks":{}}'
out=$(merge "$SEAT" '{"FIVEDIVE_BROWSER_FINISH_CHECK":"0"}')
is "E1 the switch lands in .env" "$(jq -r '.env.FIVEDIVE_BROWSER_FINISH_CHECK' <<<"$out")" "0"
is "E1b the seat's other env keys stay" "$(jq -r '.env.CLAUDE_CODE_X' <<<"$out")" "1"
is "E1c nothing else moves" "$(jq -c 'del(.env)' <<<"$out")" '{"model":"opus","hooks":{}}'
out=$(merge '{}' '{"FIVEDIVE_BROWSER_FINISH_CHECK":0}')
is "E1d a seat with no env gets one; a number becomes a string" "$(jq -c '.env' <<<"$out")" '{"FIVEDIVE_BROWSER_FINISH_CHECK":"0"}'

out=$(merge '{"env":{"FIVEDIVE_BROWSER_FINISH_CHECK":"always"}}' '{"FIVEDIVE_BROWSER_FINISH_CHECK":"0"}')
is "E2 the seat's own value wins" "$(jq -r '.env.FIVEDIVE_BROWSER_FINISH_CHECK' <<<"$out")" "always"

BAD='{"PATH":"/evil","LD_PRELOAD":"/x.so","ANTHROPIC_API_KEY":"k","FIVEDIVE_API_TOKEN":"t","FIVEDIVE_DB_PASSWORD":"p","FIVEDIVE_GH_AUTH":"a","fivedive_lower":"1","FIVEDIVE_OBJ":{"a":1},"FIVEDIVE_OK":"1"}'
out=$(merge '{}' "$BAD")
is "E3 only the allowed key lands" "$(jq -c '.env' <<<"$out")" '{"FIVEDIVE_OK":"1"}'
out=$(merge "$SEAT" '{"PATH":"/evil"}')
is "E3b only refused keys: settings unchanged" "$out" "$(jq -c . <<<"$SEAT")"

is "E4 empty config.env: unchanged" "$(merge "$SEAT" '{}')" "$(jq -c . <<<"$SEAT")"
is "E4b non-object config.env: unchanged" "$(merge "$SEAT" '"FIVEDIVE_X=1"')" "$(jq -c . <<<"$SEAT")"

exp=$(jq -c "$(_pack_env_jq) (.env // {}) | pack_env_allowed" <<<'{"env":{"FIVEDIVE_BROWSER_FINISH_CHECK":"0","ANTHROPIC_API_KEY":"k","FIVEDIVE_TELEGRAM_TOKEN":"t"}}')
is "E5 export carries the switch, never a credential" "$exp" '{"FIVEDIVE_BROWSER_FINISH_CHECK":"0"}'

grep -q '"\$(_pack_env_merge_jq)" "\$sfile.imp.\$\$"' "$SRC/cmd_pack.sh" && ok "E6 import runs the merge on the settings it writes" || no "E6 import does not call _pack_env_merge_jq"
grep -q '(.env // {}) | pack_env_allowed" "\$cdir/settings.json"' "$SRC/cmd_pack.sh" && ok "E6b export reads the seat's env through the filter" || no "E6b export does not filter the seat's env"

# M1: without the name filter PATH would land — so E3 tests the filter.
mut=$(_pack_env_merge_jq | sed 's/select((.key | test("^FIVEDIVE_\[A-Z0-9_\]+\$"))/select(true/')
if [[ "$mut" != "$(_pack_env_merge_jq)" ]]; then
  m=$(jq -c --argjson penv '{"PATH":"/evil"}' "$mut" <<<'{}' 2>/dev/null)
  [[ "$(jq -r '.env.PATH // empty' <<<"$m")" == "/evil" ]] && ok "M1 the no-name-filter mutant lets PATH in (E3 is live)" || no "M1 mutant did not let PATH in: $m"
else no "M1 sed did not change the program"; fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
