#!/usr/bin/env bash
# DIVE-10131: 5dive re-rooted on the owner's NEW master key (2026-12-07; the
# 11-08 root 3600538264440b0f… is lost). Graded against the REAL public
# ceremony files, by the SHIPPED bytes of src/lib/offline_update.sh:
#
# (a) the compiled root is the new root (fingerprint 6433b1b6…), and equals the
#     root every ceremony file names;
# (b) the checked-in packaging/offline/trust/ certificate verifies under the
#     compiled root, certifies the compiled release key, and has not expired;
# (c) _ou_chain accepts each of the three real certificates (update, office
#     app, premium team) for its own kind under the compiled root;
# (d) each kind is refused as the other two (the kind is signed in);
# (e) the old root's certificate (same key, same list bytes) is refused;
# (f) a box that kept the old root's revocation list (serial 1) still accepts
#     the new root's list: the kept list no longer verifies, so it is replaced;
# (g) `--write-pubkey` rewrites an existing old-root update-root.pem with the
#     new root, so an online box re-roots at its next update.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${WORK:-}"; echo "HARNESS-RC=$rc"' EXIT
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"; cd "$ROOT" || exit 1
PASS=0; FAIL=0
ok_t(){ PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t(){ FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
finish(){ echo; echo "$PASS passed, $FAIL failed"; exit $(( FAIL > 0 )); }

NEW_FP=6433b1b6c9117e90f24a8ec5dcdbe2bd81f09e5a6958bc8e7d01462a2fd76dda
FX="$ROOT/tests/fixtures/dive10131"
TR="$ROOT/packaging/offline/trust"
WORK="$(mktemp -d)"; chmod 755 "$WORK"
warn() { echo "warn: $*" >&2; }
# shellcheck source=/dev/null
. "$ROOT/src/lib/offline_update.sh"
export OFFLINE_UPDATE_STATE_DIR="$WORK/state" OFFLINE_UPDATE_ROOT_PUBKEY_FILE="$WORK/no-root-file.pem"
mkdir -p "$OFFLINE_UPDATE_STATE_DIR"
kid() { openssl pkey -pubin -in "$1" -outform DER 2>/dev/null | sha256sum | awk '{print $1}'; }

# ---- (a) the compiled root
printf '%s\n' "$OFFLINE_UPDATE_ROOT_PUBKEY_PEM" > "$WORK/root.pem"
fp="$(kid "$WORK/root.pem")"
[[ "$fp" == "$NEW_FP" ]] && ok_t "(a) compiled root is the 12-07 root (${fp:0:16}…)" \
  || bad_t "(a) compiled root is the 12-07 root" "got ${fp:-none}"
for k in update office team; do
  jq -r .root_pubkey_pem "$FX/$k-trust.json" > "$WORK/$k-root.pem"
  [[ "$(jq -r .root_fingerprint "$FX/$k-trust.json")" == "$NEW_FP" && "$(kid "$WORK/$k-root.pem")" == "$NEW_FP" ]] \
    && ok_t "(a) the $k ceremony file names the same root" || bad_t "(a) the $k ceremony file names the same root"
done

# ---- (b) the checked-in trust folder
for t in signing-key revoked; do
  _ou_sig_ok "$WORK/root.pem" "$TR/$t.json" "$TR/$t.sig" \
    && ok_t "(b) trust/$t.json verifies under the compiled root" || bad_t "(b) trust/$t.json verifies under the compiled root"
done
printf '%s\n' "$OFFLINE_UPDATE_PUBKEY_PEM" > "$WORK/release.pem"
[[ "$(jq -r .key_id "$TR/signing-key.json")" == "$(kid "$WORK/release.pem")" ]] \
  && ok_t "(b) trust/ certifies the compiled release key" || bad_t "(b) trust/ certifies the compiled release key"
(( $(jq -r '.not_after|floor' "$TR/signing-key.json") > $(date +%s) )) \
  && ok_t "(b) trust/ certificate has not expired" || bad_t "(b) trust/ certificate has not expired"
for t in signing-key revoked; do
  cmp -s <(jq -r ".${t//-/_}_json_b64" "$FX/update-trust.json" | base64 -d) "$TR/$t.json" \
    && cmp -s <(jq -r ".${t//-/_}_sig_b64" "$FX/update-trust.json" | base64 -d) "$TR/$t.sig" \
    && ok_t "(b) trust/$t is the ceremony's bytes" || bad_t "(b) trust/$t is the ceremony's bytes"
done
[[ "$(jq -r .serial "$TR/revoked.json")" -ge 1 ]] && ok_t "(b) revocation serial >= 1" || bad_t "(b) revocation serial >= 1"

# ---- (c)/(d) _ou_chain against each real certificate
# meta <dir> <ceremony.json> <field-as-carried> [<field-in-ceremony>]
meta() {
  local d="$1" c="$2" f="$3" src="${4:-$3}"
  rm -rf "$d"; mkdir -p "$d"
  jq -n --slurpfile c "$c" --arg f "$f" --arg s "$src" \
    '{format:1, trust: {($f): $c[0][$s+"_json_b64"], ($f+"_sig"): $c[0][$s+"_sig_b64"],
                        revoked: $c[0].revoked_json_b64, revoked_sig: $c[0].revoked_sig_b64}}' > "$d/manifest.json"
}
chain() { ( _ou_chain "$@" ) >/dev/null 2>&1; }
n=0
for pair in update:signing_key office:office_key team:team_key; do
  k="${pair%%:*}" f="${pair#*:}"; n=$((n+1))
  meta "$WORK/m$n" "$FX/$k-trust.json" "$f"
  chain "$WORK/m$n" "$WORK/root.pem" "$f" \
    && ok_t "(c) the real $k certificate passes the chain as $f" || bad_t "(c) the real $k certificate passes the chain as $f"
  for other in signing_key office_key team_key; do
    [[ "$other" == "$f" ]] && continue; n=$((n+1))
    meta "$WORK/m$n" "$FX/$k-trust.json" "$other" "$f"
    chain "$WORK/m$n" "$WORK/root.pem" "$other" \
      && bad_t "(d) the $k certificate is refused as $other" "accepted" || ok_t "(d) the $k certificate is refused as $other"
  done
done

# ---- (e) the old root's certificate: same key, same list bytes, lost root
mkdir -p "$WORK/old"
jq -n --arg sk "$(base64 -w0 "$FX/old-root-signing-key.json")" --arg sks "$(base64 -w0 "$FX/old-root-signing-key.sig")" \
      --arg r "$(base64 -w0 "$TR/revoked.json")" --arg rs "$(base64 -w0 "$FX/old-root-revoked.sig")" \
  '{format:1, trust:{signing_key:$sk, signing_key_sig:$sks, revoked:$r, revoked_sig:$rs}}' > "$WORK/old/manifest.json"
why="$( _ou_chain "$WORK/old" "$WORK/root.pem" >/dev/null 2>&1 && echo ACCEPTED || echo "$_OU_WHY")"
[[ "$why" == *"not certified by 5dive's root key"* ]] && ok_t "(e) an old-root file is refused: $why" \
  || bad_t "(e) an old-root file is refused for its root" "got: $why"
# mixed: new cert, old-root revocation list
jq --arg rs "$(base64 -w0 "$FX/old-root-revoked.sig")" '.trust.revoked_sig = $rs' "$WORK/m1/manifest.json" > "$WORK/mix.json"
mkdir -p "$WORK/mix"; mv "$WORK/mix.json" "$WORK/mix/manifest.json"
chain "$WORK/mix" "$WORK/root.pem" && bad_t "(e) an old-root revocation list is refused" "accepted" \
  || ok_t "(e) an old-root revocation list is refused"

# ---- (f) a box that kept the old root's list
cp "$TR/revoked.json" "$OFFLINE_UPDATE_STATE_DIR/update-revoked.json"
cp "$FX/old-root-revoked.sig" "$OFFLINE_UPDATE_STATE_DIR/update-revoked.sig"
chmod 644 "$OFFLINE_UPDATE_STATE_DIR"/update-revoked.*
meta "$WORK/f" "$FX/update-trust.json" signing_key
if _ou_chain "$WORK/f" "$WORK/root.pem" >/dev/null 2>&1 && [[ -n "$_OU_KEEP_REVOKED" ]]; then
  _ou_keep_revoked
  cmp -s "$OFFLINE_UPDATE_STATE_DIR/update-revoked.sig" "$TR/revoked.sig" \
    && ok_t "(f) the old root's kept list is replaced by the new root's" \
    || bad_t "(f) the old root's kept list is replaced by the new root's" "kept sig unchanged"
else bad_t "(f) a box holding the old root's kept list accepts the new chain" "why: ${_OU_WHY:-kept list not replaced}"; fi

# ---- (g) --write-pubkey re-roots an existing old-root file
printf '%s\n' '-----BEGIN PUBLIC KEY-----' 'MCowBQYDK2VwAyEA3Wk/8LF4Is9I13/i0qHDp8jtmQ6jsegmBXw0wtmpKls=' '-----END PUBLIC KEY-----' > "$WORK/update-root.pem"
[[ "$(kid "$WORK/update-root.pem")" == 3600538264440b0f* ]] || bad_t "(g) fixture: the old root pem"
( OFFLINE_UPDATE_ROOT_PUBKEY_FILE="$WORK/update-root.pem" OFFLINE_UPDATE_PUBKEY_FILE="$WORK/update-pubkey.pem"; _ou_write_pubkey ) 2>/dev/null
[[ "$(kid "$WORK/update-root.pem")" == "$NEW_FP" ]] \
  && ok_t "(g) --write-pubkey overwrites an existing update-root.pem with the new root" \
  || bad_t "(g) --write-pubkey overwrites an existing update-root.pem with the new root"

finish
