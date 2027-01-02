#!/usr/bin/env bash
# DIVE-12039: named readers with REAL users and REAL ACLs, through the built CLI
# and the shim install.sh writes. tests/key_readers_unit.sh grades the logic with
# seams; this grades what the kernel then allows.
#
# It changes nothing on the host: everything runs in a private mount namespace
# where /etc/5dive, /var/lib/5dive, /var/log/5dive and /run are empty tmpfs and
# /etc/passwd and /etc/group are copies with two made-up agents added.
#
# TIER: nightly — builds the bundle and needs root; SKIPs (exit 0) without it.
# Run: sudo bash tests/key_readers_root.sh [<built 5dive>]
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" 2>/dev/null \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
cd "$(dirname "$0")/.." || exit 1
if (( EUID != 0 )) || ! command -v setfacl >/dev/null || ! unshare -m true 2>/dev/null; then
  echo 'SKIP: needs root, setfacl and mount namespaces'; echo 'HARNESS-RC=0'; exit 0
fi
if [[ -z "${KR_INNER:-}" ]]; then
  T=$(mktemp -d /tmp/key-readers-root.XXXXXX); trap 'rc=$?; rm -rf "${T:?}"; echo "HARNESS-RC=$rc"' EXIT
  if [[ -n "${1:-}" ]]; then install -m 755 "$1" "$T/5dive"; else BUILD_OUT="$T/5dive" ./build.sh >/dev/null || exit 1; fi
  chmod 755 "$T"
  KR_INNER="$T" unshare -m --propagation private bash "$0"
  exit $?
fi
T="$KR_INNER"; CLI="$T/5dive"
grep -q '^claude:' /etc/group || G=1
cp /etc/passwd "$T/passwd"; cp /etc/group "$T/group"
[[ -z "${G:-}" ]] || echo 'claude:x:64990:' >>"$T/group"
CG=$(awk -F: '$1=="claude"{print $3}' "$T/group")
printf 'agent-kra:x:64991:%s::/tmp:/bin/bash\nagent-krb:x:64992:%s::/tmp:/bin/bash\n' "$CG" "$CG" >>"$T/passwd"
mount --bind "$T/passwd" /etc/passwd && mount --bind "$T/group" /etc/group || exit 1
mkdir -p /etc/5dive /var/lib/5dive /var/log/5dive
for d in /etc/5dive /var/lib/5dive /var/log/5dive /run; do mount -t tmpfs -o mode=755 tmpfs "$d" || exit 1; done
chown root:claude /etc/5dive; chmod 750 /etc/5dive; install -d -m 750 -g claude /etc/5dive/connectors
echo '{"agents":{"kra":{"type":"claude"},"krb":{"type":"claude"}}}' >/var/lib/5dive/agents.json
chown root:claude /var/lib/5dive/agents.json; chmod 640 /var/lib/5dive/agents.json
sed -n "/<<'TOOLENV'$/,/^TOOLENV$/p" install.sh | sed '1d;$d' >"$T/shim"; chmod 644 "$T/shim"
P=0; F=0
check(){ local n="$1"; shift; if "$@"; then P=$((P+1)); echo "ok   $n"; else F=$((F+1)); echo "FAIL $n"; echo "   ${OUT:-}" | cut -c1-300; fi; }
as()   { local u="$1"; shift; env -i HOME=/tmp PATH=/usr/bin:/bin BASH_ENV="$T/shim" setpriv --reuid="agent-$u" --regid=claude --clear-groups timeout 20 bash -c "$1" 2>&1 </dev/null; }
# run <stdin> <args...>: never through a pipe, which would lose OUT and RC.
# TRY is named on the command itself: env -i drops an export.
TRY=FIVE_TOOL_TRY_BASE=http://127.0.0.1:1   # never a real service (DIVE-12303)
run()  { local in="$1"; shift; OUT=$(env -i "$TRY" HOME=/root PATH=/usr/sbin:/usr/bin:/sbin:/bin timeout 20 "$CLI" "$@" 2>&1 <<<"$in"); RC=$?; }
K=/etc/5dive/connectors/keys

run old_FAKE_shared tool set stripe
check 'E1 a key saved for everyone reaches both agents' eval '[[ "$(as kra "echo \$STRIPE_API_KEY")$(as krb "echo \$STRIPE_API_KEY")" == old_FAKE_sharedold_FAKE_shared ]]'
run gh_FAKE_1 tool set github --agents=kra
a_has() { [[ "$(as kra 'echo "$GH_TOKEN"')" == gh_FAKE_1 ]]; }
b_not() { [[ "$(as krb 'echo "[$GH_TOKEN]"')" == '[]' && "$(as krb "cat $K/GH_TOKEN.sh")" == *'Permission denied'* ]]; }
check 'E2 a key for A: a new command in A has it' a_has
check 'E3 in B the variable is empty and the file cannot be read' b_not
run $'-----BEGIN K-----\nFAKE body\n-----END K-----' secret write SIGN_KEY --agents=kra
check 'E4 a key file: A reads it by path, B has neither' eval '[[ "$(as kra "cat \$SIGN_KEY_FILE")" == *"FAKE body"* && -z "$(as krb "printf %s \"\$SIGN_KEY_FILE\"")" && "$(as krb "cat $K/SIGN_KEY.d/SIGN_KEY")" == *denied* ]]'
run '' tool ls; check 'E5 tool ls: who, never the value' eval '[[ "$OUT" == *"GH_TOKEN"*"kra"* && "$OUT" != *FAKE* ]]'
# What the nightly update and each heartbeat run (the posture pass's two calls),
# after something reset the modes and the ACLs.
chmod 755 "$K"; chmod 700 /etc/5dive/connectors; chmod 644 "$K"/*.sh; setfacl -m u:agent-krb:r "$K/GH_TOKEN.sh"; setfacl -m g:claude:r "$K/SIGN_KEY.sh"
OUT=$(bash -c 'for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh cmd_tool.sh cmd_secret.sh; do source "src/$f"; done; set +e; connectors_reach_reconcile; key_readers_reconcile' 2>&1)
check 'E6 after the nightly pass A still has it' a_has
check 'E7 ...and B still has nothing' b_not
check 'E7b ...nor through a group that was let in' eval '[[ "$(as krb "cat $K/SIGN_KEY.sh")" == *denied* ]]'
as kra 'exec sleep 60' & sleep 1
run '' tool revoke github --agents=kra
check 'E8 the revoke names A as still holding it, never the value' eval '(( RC == 0 )) && [[ "$OUT" == *"kra still holds it until restarted"* && "$OUT" != *gh_FAKE* ]]'
check 'E9 A after a restart (a fresh environment) no longer has it' eval '[[ "$(as kra "echo [\$GH_TOKEN]")" == "[]" ]]'
pkill -u 64991 sleep 2>/dev/null
run '' tool grant github --agents=krb
check 'E10 granted to B without pasting it again: B has it, A does not' eval '[[ "$(as krb "echo \$GH_TOKEN")" == gh_FAKE_1 && "$(as kra "echo [\$GH_TOKEN]")" == "[]" ]]'
check 'E11 the key from before is untouched for both' eval '[[ "$(as kra "echo \$STRIPE_API_KEY")$(as krb "echo \$STRIPE_API_KEY")" == old_FAKE_sharedold_FAKE_shared ]]'
run team_FAKE secret write ASKED_KEY --connector=team-pack-kra
check 'E12 a key A asked for (its own team): A has it, B outside the team does not' eval '[[ "$(as kra "echo \$ASKED_KEY")" == team_FAKE && "$(as krb "echo [\$ASKED_KEY]")" == "[]" ]]'
printf '\n%d passed, %d failed\n' "$P" "$F"
(( F == 0 ))
