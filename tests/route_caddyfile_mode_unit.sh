#!/usr/bin/env bash
# DIVE-11120: `route add/rm/set` wrote the new Caddyfile at 0644 whatever mode
# the live one had, so a Caddyfile an operator kept 0640 (inline basic_auth
# hashes) became readable by every seat on the next route change. The
# candidate now takes the live file's owner, group and mode, before caddy
# validates it (it must stay readable by the caddy unit user, DIVE-9847) and
# when it is swapped in.
# The R arm (validate as the caddy unit user) needs root and runuser; without
# them it prints a skip, and CM_REQUIRE_ROOT_ARM=1 (CI's root-arms job) turns
# that skip into a failure.
set -uo pipefail
# Under sudo (CI's root-arms job) SUDO_UID is set, and _route_trust_env then
# resets every ROUTE_* seam to the live /etc paths, so no route would land in
# the harness's Caddyfile. The harness names the caller itself (run 1042 ...).
unset SUDO_UID SUDO_USER
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" || true
cd "$(dirname "$0")/.." || exit 1
SRC=src; TMP=$(mktemp -d /tmp/route-cf-mode.XXXXXX)
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
export STATE_DIR="$TMP/state"
mkdir -p "$STATE_DIR"
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh lib/state.sh lib/audit.sh \
  lib/registry.sh lib/verify_policy.sh cmd_route.sh; do
  source "$SRC/$f"
done
set +e
P=0; F=0
pass(){ P=$((P+1)); printf 'ok   %s\n' "$1"; }
bad(){ F=$((F+1)); printf 'FAIL %s\n' "$1" >&2; }
audit_log(){ :; }

CF="$TMP/Caddyfile"; PROV="$TMP/provisioning.env"
fresh_cf(){
  cat >"$CF" <<'EOF'
box.example.com {
    basic_auth /admin/* {
        ops $2a$14$examplehashexamplehashexamplehashexamplehashexampleha
    }
    handle /shell/* {
        reverse_proxy localhost:3101
    }
}
EOF
  chmod "$1" "$CF"
}
printf 'FIVE_DOMAIN=box.example.com\n' >"$PROV"
# The fake caddy writes down the mode of the file it was asked to validate, and
# fails when it cannot read it (as the real one does).
cat >"$TMP/caddy" <<EOF
#!/usr/bin/env bash
[[ "\$1" == validate ]] || exit 1
stat -c '%a' "\$3" >>"$TMP/validated.log" 2>/dev/null
cat -- "\$3" >/dev/null || { echo "Error: open \$3: permission denied"; exit 1; }
EOF
chmod 755 "$TMP/caddy" "$TMP"
export ROUTE_CADDYFILE="$CF" ROUTE_PROVISIONING="$PROV" ROUTE_CADDY_BIN="$TMP/caddy" ROUTE_LOCK="$TMP/route.lock" ROUTE_RELOAD_CMD=true
_gate_uid_to_agent(){ case "$1" in 1042) printf felix ;; *) printf '' ;; esac; }
_route_port_owner_ok(){ return 0; }
run(){ ( JSON_MODE=1; _route_exec "$@" ) 2>&1 | grep '^{' | tail -1; }
mode(){ stat -c '%a' "$CF"; }
last_validated(){ tail -1 "$TMP/validated.log" 2>/dev/null; }
# A mode assert only counts when its route change really landed: a no-op keeps
# the mode too, so it would pass vacuously.
has(){ grep -q "# 5dive-route:begin $1 " "$CF"; }
PORT=$(( 20000 + RANDOM % 20000 ))

# ── 1. a 0640 Caddyfile stays 0640 through add, set and rm ───────────────────
fresh_cf 640; : >"$TMP/validated.log"
out=$(run 1042 add family "$PORT")
if has family; then
  [[ "$(mode)" == 640 ]] && pass 'route add keeps a 0640 Caddyfile at 0640' || bad "route add left the Caddyfile at $(mode), not 640"
  [[ "$(last_validated)" == 640 ]] && pass 'the candidate caddy validates already carries the live mode (0640), not 0644' \
    || bad "the candidate was validated at $(last_validated), not 640"
else
  bad "setup: add did not land, mode asserts not counted ($out)"
fi
snap=$(cat "$CF")
out=$(run 1042 set family public)
if has family && [[ "$(cat "$CF")" != "$snap" ]]; then
  [[ "$(mode)" == 640 ]] && pass 'route set keeps it at 0640' || bad "route set left it at $(mode)"
else
  bad "setup: set did not change the Caddyfile, mode assert not counted ($out)"
fi
was=0; has family && was=1
out=$(run 1042 rm family)
if (( was )) && ! has family; then
  [[ "$(mode)" == 640 ]] && pass 'route rm keeps it at 0640' || bad "route rm left it at $(mode)"
else
  bad "setup: rm did not land, mode assert not counted ($out)"
fi
grep -qF 'basic_auth /admin/*' "$CF" && pass 'the operator'"'"'s own blocks are untouched' || bad 'basic_auth block lost'

# ── 2. owner and group still follow the live file ────────────────────────────
before=$(stat -c '%U:%G' "$CF")
out=$(run 1042 add owned "$PORT")
if has owned; then
  [[ "$(stat -c '%U:%G' "$CF")" == "$before" ]] && pass "owner and group stay $before" || bad "owner changed to $(stat -c '%U:%G' "$CF")"
else
  bad "setup: add owned did not land, owner assert not counted ($out)"
fi
run 1042 rm owned >/dev/null

# ── 3. negative control: the default 0644 stays 0644 ────────────────────────
fresh_cf 644
out=$(run 1042 add pub "$PORT" public)
if has pub; then
  [[ "$(mode)" == 644 ]] && pass 'a default 0644 Caddyfile stays 0644 (add)' || bad "0644 became $(mode)"
  out=$(run 1042 rm pub)
  if ! has pub; then
    [[ "$(mode)" == 644 ]] && pass 'and 0644 after rm' || bad "0644 became $(mode) after rm"
  else
    bad "setup: rm pub did not land, mode assert not counted ($out)"
  fi
else
  bad "setup: add pub did not land, mode asserts not counted ($out)"
fi

# ── 4. a failed validate changes nothing, mode included ──────────────────────
fresh_cf 640; snap=$(cat "$CF")
printf '#!/usr/bin/env bash\necho "Error: bad"; exit 1\n' >"$TMP/caddy-no"; chmod 755 "$TMP/caddy-no"
ROUTE_CADDY_BIN="$TMP/caddy-no" run 1042 add nope "$PORT" >/dev/null
[[ "$(cat "$CF")" == "$snap" && "$(mode)" == 640 ]] && pass 'a route that does not validate leaves the file and its mode as they were' \
  || bad "failed validate changed the file or mode ($(mode))"
ls "$TMP"/Caddyfile.new.* >/dev/null 2>&1 && bad 'a candidate was left behind' || pass 'no candidate left behind'

# ── 5. R: as the caddy unit user (root only): 0640 root:<unit group> validates ─
# A fix that copied the mode but not the group would leave the candidate
# root:root 0640, unreadable by the unit user: this arm goes red on that.
if [[ $EUID -eq 0 ]] && command -v runuser >/dev/null 2>&1 && id -u nobody >/dev/null 2>&1; then
  ugrp=$(id -gn nobody)
  systemctl(){ [[ "$*" == "show -p User --value caddy" ]] && { printf nobody; return 0; }; command systemctl "$@"; }
  fresh_cf 640; chown "root:$ugrp" "$CF"; : >"$TMP/validated.log"; chmod 666 "$TMP/validated.log"
  out=$(run 1042 add unit "$PORT")
  if has unit; then
    pass "R: validated as the unit user (nobody) on a 0640 root:$ugrp Caddyfile, the route lands (DIVE-9847 kept)"
    [[ "$(last_validated)" == 640 ]] && pass 'R: the unit user read a 0640 candidate' || bad "R: the unit user validated a $(last_validated) candidate"
    [[ "$(stat -c '%a %U:%G' "$CF")" == "640 root:$ugrp" ]] && pass "R: the file stays 0640 root:$ugrp" \
      || bad "R: file became $(stat -c '%a %U:%G' "$CF")"
  else
    bad "R: validate as the unit user failed on 0640 root:$ugrp, mode asserts not counted ($out)"
  fi
  unset -f systemctl
elif [[ "${CM_REQUIRE_ROOT_ARM:-0}" == 1 ]]; then
  bad 'R: CM_REQUIRE_ROOT_ARM=1 but not root (or no runuser / nobody)'
else
  echo "skip - R (needs root and runuser)"
fi

printf '\n%d passed, %d failed\n' "$P" "$F"
(( F == 0 ))
