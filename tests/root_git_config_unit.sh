#!/usr/bin/env bash
# DIVE-11682 — root started through sudo does not act on the git config of a checkout
# the calling account owns. The stubbed half is O8 in tests/own_rights_unit.sh; this
# one uses the real git, as real root, in a throwaway repo.
#
# Needs root, started with sudo by a plain account. Without that the R arms skip,
# unless RG_REQUIRE_ROOT_ARM=1 (CI's root-arms job) makes a skip a failure.
#
# Run: sudo bash tests/root_git_config_unit.sh   (no network, touches only its own folder)
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
SRC="$PWD/src"; TMP=""
trap 'rc=$?; [[ -n "$TMP" ]] && rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
if [[ $EUID -ne 0 || "${SUDO_UID:-0}" == 0 ]]; then
  [[ "${RG_REQUIRE_ROOT_ARM:-0}" == 1 ]] && { echo "FAIL - R needs root, through sudo from a plain account"; exit 1; }
  echo "skip - R needs root, through sudo from a plain account"; exit 0
fi
FAIL=0
ok_t()  { printf 'ok   - R %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - R %s\n       %s\n' "$1" "${2:-}"; }
# Only the throwaway repo's config counts here, whatever the host's own git settings are.
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null; unset GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS
U=$(getent passwd "$SUDO_UID" | cut -d: -f1)
TMP=$(mktemp -d /tmp/root-git.XXXXXX) || exit 1; chmod 755 "$TMP"
as() { runuser -u "$U" -- env HOME="$TMP/home" "$@"; }
install -d -o "$U" "$TMP/r" "$TMP/ran" "$TMP/home"
printf '#!/bin/sh\nid -u >> %s/ran/$MARK\nexit 1\n' "$TMP" >"$TMP/p"; chmod 755 "$TMP/p"
as git init -q -b main "$TMP/r"
as git -C "$TMP/r" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m base
as git -C "$TMP/r" config core.fsmonitor "MARK=status $TMP/p"
as git -C "$TMP/r" config core.sshCommand "MARK=remote $TMP/p"
as git -C "$TMP/r" config url.ssh://none.invalid/.insteadOf https://github.com/
ran() { sort -u "$TMP/ran/$1" 2>/dev/null | tr '\n' ' '; rm -f "$TMP/ran/$1"; }
cd "$TMP/r" || exit 1
# shellcheck source=/dev/null
. "$SRC/lib/board_hop.sh"
set +e

git status >/dev/null 2>&1; got="$(ran status)"
[[ "$got" == "0 " ]] && ok_t "control: without the guard root's git acts on that config" || bad_t "control: the setup proves nothing" "ran as: ${got:-nobody}"
timeout 10 git ls-remote https://github.com/acme/repo >/dev/null 2>&1; got="$(ran remote)"
[[ "$got" == "0 " ]] && ok_t "control: …and so does a call that only names GitHub" || bad_t "control: the remote setup proves nothing" "ran as: ${got:-nobody}"

_root_neutralise_caller_repo
git status >/dev/null 2>&1; got="$(ran status)"
[[ -z "$got" ]] && ok_t "root's git does not act on it" || bad_t "root's git acted on it" "ran as: $got"
git ls-remote https://github.com/acme/repo >/dev/null 2>&1; got="$(ran remote)"
[[ -z "$got" ]] && ok_t "…nor in a call that only names GitHub" || bad_t "a GitHub call acted on it" "ran as: $got"
# The shipped spelling, taken from the source, so a call written otherwise is graded.
line=$(grep -hoE 'timeout 10 .*git ls-remote --tags' "$SRC/cmd_selfupdate.sh" | head -1)
[[ -n "$line" ]] || bad_t "the update check's git call moved: that arm grades nothing"
$line https://github.com/acme/repo >/dev/null 2>&1; got="$(ran remote)"
[[ -z "$got" ]] && ok_t "…nor in the update check's own call" || bad_t "the update check's call acted on it" "ran as: $got"
as git -C "$TMP/r" status >/dev/null 2>&1; got="$(ran status)"
[[ "$got" == "$SUDO_UID " ]] && ok_t "the account itself still gets its own config" || bad_t "the account's own git changed" "ran as: ${got:-nobody}"
echo "fail=$FAIL"; (( FAIL == 0 ))
