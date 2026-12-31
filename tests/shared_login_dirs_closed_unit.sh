#!/usr/bin/env bash
# DIVE-12078 unit: paperclip_seed_for_type leaves the shared login folders
# readable by the agents' group and writable by their owner alone.
# No root, no network. The function names /home/claude outright, so it runs here
# rewritten onto a throwaway folder: nothing on the real one is touched.
#   bash tests/shared_login_dirs_closed_unit.sh
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
TMP="$(mktemp -d /tmp/shared-login-dirs-unit.XXXXXX)"
H="$TMP/home"; mkdir -p "$H"

pass=0; fail=0
check() { if [[ "$2" == "$3" ]]; then echo "ok   - $1"; pass=$((pass+1)); else echo "FAIL - $1 (want=$3 got=$2)"; fail=$((fail+1)); fi; }

body=$(sed -n '/^paperclip_seed_for_type() {/,/^}/p' src/cmd_auth.sh)
[[ -n "$body" ]] || { echo "FAIL - paperclip_seed_for_type not found"; exit 1; }
body=${body//\/home\/claude/$H}
[[ "$body" != *"/home/claude"* ]] || { echo "FAIL - a real path is left in the function"; exit 1; }

# Ownership needs root and is not what this grades: drop it, keep the mode.
install() {
  local -a keep=()
  while (( $# )); do case "$1" in -o|-g) shift 2 ;; *) keep+=("$1"); shift ;; esac; done
  command install "${keep[@]}"
}
chown() { :; }
_paperclip_ensure_runtime_drop_in() { :; }
_paperclip_link_file() { ln -sfn "$1" "$2"; }
eval "$body"

AUTH_PROFILES_DIR="$TMP/profiles"
mkdir -p "$AUTH_PROFILES_DIR/p/codex" "$AUTH_PROFILES_DIR/p/hermes" \
         "$AUTH_PROFILES_DIR/p/openclaw/.openclaw/agents/main/agent"
echo '{}' > "$AUTH_PROFILES_DIR/p/codex/auth.json"
echo '{}' > "$AUTH_PROFILES_DIR/p/hermes/auth.json"
echo '{}' > "$AUTH_PROFILES_DIR/p/openclaw/.openclaw/agents/main/agent/auth-profiles.json"

mode() { stat -c %a "$1" 2>/dev/null || echo missing; }

umask 002   # what every agent runs with
for t in codex hermes openclaw; do paperclip_seed_for_type "$t" p; done
check "codex: agents read, only the owner writes"  "$(mode "$H/.codex")"  2750
# 2751: a sandboxed agent, outside the group, runs Hermes from this folder.
check "hermes: agents read, a sandboxed one passes through, only the owner writes" "$(mode "$H/.hermes")" 2751
for d in .openclaw .openclaw/agents .openclaw/agents/main .openclaw/agents/main/agent; do
  check "openclaw: $d the same" "$(mode "$H/$d")" 2750
done
check "codex: the login is linked"    "$(readlink "$H/.codex/auth.json")"  "$AUTH_PROFILES_DIR/p/codex/auth.json"
check "hermes: the login is linked"   "$(readlink "$H/.hermes/auth.json")" "$AUTH_PROFILES_DIR/p/hermes/auth.json"
check "openclaw: the login is linked" "$(readlink "$H/.openclaw/agents/main/agent/auth-profiles.json")" \
      "$AUTH_PROFILES_DIR/p/openclaw/.openclaw/agents/main/agent/auth-profiles.json"

# A folder an older 5dive left open is closed by the next sign-in.
chmod 2770 "$H/.codex"
paperclip_seed_for_type codex p
check "codex: an open folder is closed again" "$(mode "$H/.codex")" 2750

echo "$pass pass, $fail fail"
(( fail == 0 ))
