#!/usr/bin/env bash
# DIVE-10953: `5dive self-update` online installs the release's SIGNED file
# (5dive-offline-<version>.tar, the one offline-update.yml attaches to every
# release) instead of running install.sh from mutable main as root.
#
# The block under test is extracted VERBATIM from src/cmd_selfupdate.sh between
# its markers, and src/lib/offline_update.sh is sourced whole. The file is built
# by the REAL builder (packaging/offline/build-offline.sh) and signed with a key
# made here; the "network" is file:// URLs through the real curl.
#
# Arms: the tag rungs (override, canary, route, last known, none); the release
# hold (listed, unreadable, open); the unsigned opt-outs (env, arch); already on
# the tag; download present/missing; the whole chain resolve -> fetch -> verify
# -> installer env, with FIVEDIVE_SIGNED_UPDATE=1 and every source in the stage;
# a tampered served file is refused with no fallback; static guards on
# cmd_self_update and install.sh.
set -uo pipefail
# DIVE-2211: name the tree this harness grades (tests/lib/grading_tree.sh).
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${WORK:-}"; echo "HARNESS-RC=$rc"' EXIT
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"; cd "$ROOT" || exit 1
PASS=0; FAIL=0
ok_t(){ PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t(){ FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
SU="$ROOT/src/cmd_selfupdate.sh"
BLOCK="$(sed -n '/^# >>> DIVE-10953 signed online update/,/^# <<< DIVE-10953 signed online update/p' "$SU")"
[[ -n "$BLOCK" ]] || { bad_t "DIVE-10953 block markers missing in $SU"; echo "$PASS passed, $FAIL failed"; exit 1; }

WORK="$(mktemp -d)"; chmod 755 "$WORK"
# ---------------------------------------------------------------- fixtures
R="$WORK/rel2"; mkdir -p "$R"/{bin,prompts,hooks,systemd}
printf '#!/usr/bin/env bash\nreadonly FIVE_VERSION="2.0.0"\n' > "$R/5dive"; chmod 755 "$R/5dive"
echo 5dive-agent-start > "$R/bin/host-scripts.manifest"
: > "$R/prompts/team-CLAUDE.md"; : > "$R/hooks/h.sh"; : > "$R/systemd/5dive-agent@.service"
cat > "$R/install.sh" <<'INST'
#!/usr/bin/env bash
set -euo pipefail
offline_update() { [[ "${FIVEDIVE_OFFLINE_UPDATE:-0}" == 1 ]]; }
[[ "${1:-}" == --upgrade ]]
env | grep -E '^(REPO|FIVEDIVE_OFFLINE_UPDATE|FIVEDIVE_SIGNED_UPDATE|SKILLS_REPO_TARBALL|CODEX_PLUGIN_TARBALL|NOTIFY_USER_SKILL_URL)=' | sort > "$FAKE_OUT/env"
curl -fsSL "$REPO/5dive" -o "$FAKE_OUT/5dive"
curl -fsSL "$CODEX_PLUGIN_TARBALL" -o "$FAKE_OUT/plugins.tgz"
INST
P="$WORK/plugins"; mkdir -p "$P/.claude-plugin" "$P/plugins/dashboard/node_modules/left-pad" "$P/plugins/telegram/skills/notify-user"
echo '{"name":"5dive-plugins","plugins":[{"name":"dashboard","source":"./plugins/dashboard"}]}' > "$P/.claude-plugin/marketplace.json"
echo '{"name":"dashboard","dependencies":{"left-pad":"1"}}' > "$P/plugins/dashboard/package.json"
echo '{"name":"left-pad"}' > "$P/plugins/dashboard/node_modules/left-pad/package.json"
printf -- '---\nname: notify-user\n---\n' > "$P/plugins/telegram/skills/notify-user/SKILL.md"
S="$WORK/skills"; mkdir -p "$S/5dive-cli"; echo '# 5dive-cli v2' > "$S/5dive-cli/SKILL.md"
printf '#!/bin/sh\necho bun-2\n' > "$WORK/bun"; chmod 755 "$WORK/bun"
openssl genpkey -algorithm ed25519 -out "$WORK/key.pem" 2>/dev/null
openssl pkey -in "$WORK/key.pem" -pubout -out "$WORK/pub.pem" 2>/dev/null; chmod 644 "$WORK/pub.pem"
GOOD="$(bash "$ROOT/packaging/offline/build-offline.sh" "$R" "$P" "$S" "$WORK/bun" "$WORK/out" "$WORK/key.pem" 2>"$WORK/build.err")" || GOOD=""
[[ -f "$GOOD" ]] || { bad_t "builder did not produce the file" "$(cat "$WORK/build.err")"; echo "$PASS passed, $FAIL failed"; exit 1; }
# The "release page": <base>/<tag>/5dive-offline-<ver>.tar
mkdir -p "$WORK/dl/v2.0.0"; cp "$GOOD" "$WORK/dl/v2.0.0/5dive-offline-2.0.0.tar"

# ---------------------------------------------------------------- the code
eval "$(sed -n '/^version_lt() {/,/^}/p' "$SU")"
warn() { echo "warn: $*" >&2; }
# shellcheck disable=SC1090
. "$ROOT/src/lib/offline_update.sh"
OFFLINE_UPDATE_ROOT_PUBKEY_PEM=''   # pinned-key path; the root chain is graded by offline_update_root_chain_unit.sh
export OFFLINE_UPDATE_PUBKEY_FILE="$WORK/pub.pem" OFFLINE_UPDATE_ROOT_PUBKEY_FILE="$WORK/no-root.pem"
eval "$BLOCK"
declare -F _su_signed_target _su_signed_fetch _su_signed_env >/dev/null \
  || { bad_t "block did not define its three functions"; echo "$PASS passed, $FAIL failed"; exit 1; }

printf '# 5dive-release-hold v1\n# comment\n' > "$WORK/hold-open"
printf '# 5dive-release-hold v1\nv2.0.0 broken restarts\n' > "$WORK/hold-held"
echo v2.0.0 > "$WORK/route"; echo v1.5.0 > "$WORK/known"; echo v3.0.0 > "$WORK/override"
base_env() {
  export OFFLINE_UPDATE_ARCH=x86_64 FIVE_VERSION=1.0.0 FIVEDIVE_UNSIGNED_UPDATE=0
  export CLI_VERSION_OVERRIDE_FILE="$WORK/none-override" CLI_CANARY_FILE="$WORK/none-canary"
  export CLI_VERSION_KNOWN_FILE="$WORK/known" CLI_VERSION_URL="file://$WORK/route"
  export SU_RELEASE_HOLD_URL="file://$WORK/hold-open" SU_RELEASE_HOLD_API_URL="file://$WORK/none-hold"
  export SU_SIGNED_FILE_BASE="file://$WORK/dl"
}
arm() { # <label> <want-rc> <want-tag> [VAR=VALUE…]
  local label="$1" want="$2" tag="$3"; shift 3
  base_env; local kv; for kv in "$@"; do export "${kv?}"; done
  local rc=0; _su_signed_target || rc=$?
  if [[ "$rc" == "$want" && "$_SU_SIGNED_TAG" == "$tag" ]]; then ok_t "$label (rc=$rc${tag:+ tag=$tag}${_SU_SIGNED_WHY:+ — $_SU_SIGNED_WHY})"
  else bad_t "$label" "rc=$rc want=$want tag='$_SU_SIGNED_TAG' want='$tag' why='$_SU_SIGNED_WHY'"; fi
}
arm "route: the fleet pin newer than the box -> signed install"            0 v2.0.0
arm "route down: the last known tag is used"                              0 v1.5.0 CLI_VERSION_URL="file://$WORK/no-route"
arm "local override wins over the route"                                  0 v3.0.0 CLI_VERSION_OVERRIDE_FILE="$WORK/override"
arm "already on the pinned tag -> nothing to install"                     2 v2.0.0 FIVE_VERSION=2.0.0
arm "no route and no last known -> stay put"                              3 ""     CLI_VERSION_URL="file://$WORK/no-route" CLI_VERSION_KNOWN_FILE="$WORK/none"
arm "the tag is on hold -> stay put"                                      3 ""     SU_RELEASE_HOLD_URL="file://$WORK/hold-held"
arm "hold unreadable on both rungs -> stay put (fails closed)"            3 ""     SU_RELEASE_HOLD_URL="file://$WORK/none-hold"
arm "hold read from the second rung when the first is down"               0 v2.0.0 SU_RELEASE_HOLD_URL="file://$WORK/none-hold" SU_RELEASE_HOLD_API_URL="file://$WORK/hold-open"
arm "canary box keeps the unsigned installer (named)"                     1 ""     CLI_CANARY_FILE="$WORK/route"
arm "an arch with no signed file keeps the unsigned installer (named)"    1 ""     OFFLINE_UPDATE_ARCH=aarch64
arm "FIVEDIVE_UNSIGNED_UPDATE=1 keeps the unsigned installer (named)"     1 ""     FIVEDIVE_UNSIGNED_UPDATE=1

# ---------------------------------------------------------------- whole chain
base_env
if _su_signed_target && _su_signed_fetch "$_SU_SIGNED_TAG" "$WORK/got.tar" && cmp -s "$WORK/got.tar" "$GOOD"; then
  ok_t "fetch: the tag's file comes from <base>/v2.0.0/5dive-offline-2.0.0.tar"
else bad_t "fetch: the release file was not downloaded"; fi
rm -f "$WORK/miss.tar"
if ! _su_signed_fetch v9.9.9 "$WORK/miss.tar"; then ok_t "fetch: a release with no signed file yet is a failure, not an empty success"
else bad_t "fetch: a missing release file read as fetched"; fi
st="$(mktemp -d "$WORK/st.XXXXXX")"
if _ou_verify "$WORK/got.tar" "$st" 1.0.0 0 && [[ "$_OU_VERSION" == 2.0.0 ]]; then
  mkdir -p "$WORK/fake"; mapfile -t ie < <(_su_signed_env "$st")
  if env "${ie[@]}" FAKE_OUT="$WORK/fake" bash "$st/cli/install.sh" --upgrade 2>"$WORK/inst.err" \
     && grep -qx 'FIVEDIVE_SIGNED_UPDATE=1' "$WORK/fake/env" && ! grep -q '^FIVEDIVE_OFFLINE_UPDATE=' "$WORK/fake/env" \
     && grep -q "^REPO=file://$st/cli$" "$WORK/fake/env" && grep -q "^CODEX_PLUGIN_TARBALL=file://$st/payload/plugins.tar.gz$" "$WORK/fake/env" \
     && grep -q 'FIVE_VERSION="2.0.0"' "$WORK/fake/5dive"; then
    ok_t "chain: verified, then the installer runs ONLINE-signed (FIVEDIVE_SIGNED_UPDATE=1, not offline) with every source in the stage"
  else bad_t "chain: installer env wrong" "$(cat "$WORK/inst.err" "$WORK/fake/env" 2>/dev/null)"; fi
else bad_t "chain: the good served file was refused" "$_OU_WHY"; fi
# A served file changed in transit (DNS, CDN, GitHub) is refused.
cp "$GOOD" "$WORK/dl/v2.0.0/5dive-offline-2.0.0.tar.bak"
python3 -c 'import sys;p=sys.argv[1];b=bytearray(open(p,"rb").read());b[len(b)//2]^=1;open(p,"wb").write(b)' "$WORK/dl/v2.0.0/5dive-offline-2.0.0.tar"
st2="$(mktemp -d "$WORK/st.XXXXXX")"; rm -f "$WORK/bad.tar"
if _su_signed_fetch v2.0.0 "$WORK/bad.tar" && ! _ou_verify "$WORK/bad.tar" "$st2" 1.0.0 0; then
  ok_t "tamper: a served file changed after signing is refused — \"$_OU_WHY\""
else bad_t "tamper: a changed served file was accepted"; fi

# ---------------------------------------------------------------- static guards
body="$(sed -n '/^cmd_self_update() {/,/^}/p' "$SU")"
# Once a tag resolved (rc 0), the signed branch runs; failures there `fail`, they
# never fall through to the main-branch fetch.
grep -q '0) signed_tag="\$_SU_SIGNED_TAG" ;;' <<<"$body" && grep -q 'if \[\[ -n "\$from" || -n "\$signed_tag" \]\]; then' <<<"$body" \
  && ok_t "static: a resolved tag always takes the verified branch" || bad_t "static: signed branch not wired in cmd_self_update"
grep -q '\*) fail "\$E_GENERIC" "update not started: \$_SU_SIGNED_WHY' <<<"$body" \
  && ok_t "static: stay-put answers (hold, no tag) stop the update, never fall back" || bad_t "static: stay-put answer does not stop"
fetch_next="$(grep -A1 '_su_signed_fetch "\$signed_tag"' <<<"$body")" || fetch_next=""
grep -q 'could not be downloaded' <<<"$body" && grep -q 'fail "\$E_GENERIC"' <<<"$fetch_next" \
  && ok_t "static: a failed download stops the update (no unsigned fallback)" || bad_t "static: download failure does not stop"
# DIVE-11166: the box plugins move under a signed update too (root must not fall
# behind the seats); the verb itself keeps 5dive-plugins main off the box, which
# tests/plugin_host_auto_upgrade_unit.sh T8 grades behaviourally.
grep -q '^signed_update() { \[\[ "\${FIVEDIVE_SIGNED_UPDATE:-0}" == 1 \]\]; }' install.sh \
  && grep -q 'if ! offline_update && \[\[ "\$_hp_help" == \*"plugin auto-upgrade"\* \]\]; then' install.sh \
  && grep -q 'signed_skip=5dive-plugins' <<<"$(grep -A1 'if \[\[ "\${FIVEDIVE_SIGNED_UPDATE:-0}" == 1 \]\]; then' src/cmd_plugin.sh)" \
  && ok_t "static: install.sh runs the box plugin auto-upgrade under a signed update, and the verb skips 5dive-plugins there" \
  || bad_t "static: signed update does not run auto-upgrade, or the verb does not skip 5dive-plugins under it"

echo "$PASS passed, $FAIL failed"
(( FAIL == 0 ))
