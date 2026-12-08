#!/usr/bin/env bash
# DIVE-10184: what an office install prints, found on the DIVE-8810 walk.
#
#   D1-D3  the USB/office installer's "Next" lines are the guide's two (account add
#          office-ai, then agent create --auth-profile=office-ai --channels=dashboard);
#          `agent create --base-url --model` alone is refused "requires --auth-profile"
#   E1-E4  install.sh run from an offline file prints no online-world tail (5dive init,
#          self-update, a curl fallback, web docs, the phone app hint) and no health
#          check (it counted the missing nvm/node/npm as problems); online is unchanged
#   F1-F4  the Office server file's --help names that file and the app, not
#          5dive-usb-<v>.run; the public USB file's --help is unchanged
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" || true
cd "$(dirname "$0")/.."
PASS=0; FAIL=0
ok_(){ PASS=$((PASS+1)); printf 'ok   %s\n' "$1"; }
bad_(){ FAIL=$((FAIL+1)); printf 'FAIL %s — %s\n' "$1" "${2:-}"; }
T="$(mktemp -d "${TMPDIR:-/tmp}/dive10184.XXXXXX")"
trap 'rc=$?; rm -rf "$T"; echo "HARNESS-RC=$rc"' EXIT

# ── D: the installer's last lines ────────────────────────────────────────────
next=$(sed -n '/^cmd_usb_install() {/,/^}/p' src/lib/offline_update.sh | sed -n '/"Next: /,/local-only off"/p')
acct=$(grep -o 'sudo 5dive account add office-ai --provider=custom --base-url=http://<[^>]*>:<port> --model=<model> --harness=claude' <<<"$next")
[[ -n "$acct" ]] && ok_ 'D1 the Next lines save the office AI first (account add office-ai … --harness=claude)' || bad_ 'D1 account add line' "$next"
grep -qF 'sudo 5dive agent create <name> --type=claude --auth-profile=office-ai --channels=dashboard' <<<"$next" \
  && ! grep -q 'agent create [^"]*--base-url' <<<"$next" \
  && ok_ 'D2 then agent create with --auth-profile=office-ai and the office chat, never --base-url/--model' || bad_ 'D2 agent create line' "$next"
# The two lines are the guide's own (docs/guide.md, the office/USB sections), flag for flag.
guide=$(cat docs/guide.md)
[[ "$guide" == *"sudo 5dive account add office-ai --provider=custom --base-url=http://<lan-ip>:<port> --model=<model> --harness=claude"* \
   && "$guide" == *"sudo 5dive agent create <name> --type=claude --auth-profile=office-ai --channels=dashboard"* ]] \
  && ok_ "D3 the guide carries the same two commands (only the address placeholder's words differ)" || bad_ 'D3 guide drifted' ''

# ── E: install.sh's tail from an offline file ────────────────────────────────
mkdir -p "$T/bin"
cat >"$T/bin/5dive" <<EOF
#!/usr/bin/env bash
echo "5dive \$*" >>"$T/calls"
case "\$*" in "doctor --json") echo '{"data":{"summary":{"errors":4}}}' ;; esac
exit 0
EOF
chmod +x "$T/bin/5dive"
# The tail, from the health check to the end; every step before it is install work this harness does not grade.
sed -n '/^# Show health state immediately/,$p' install.sh >"$T/tail.sh"
[[ -s "$T/tail.sh" ]] || bad_ 'E0 tail' 'install.sh has no "# Show health state immediately" anchor'
run_tail() { # <FIVEDIVE_OFFLINE_UPDATE value>
  : >"$T/calls"
  ( PATH="$T/bin:$PATH"; export FIVEDIVE_OFFLINE_UPDATE="$1" REPO="https://example.invalid/5dive" GH_ORG=5dive-ai
    say(){ echo "→ $*"; }; offline_update(){ [[ "${FIVEDIVE_OFFLINE_UPDATE:-0}" == 1 ]]; }
    . "$T/tail.sh" ) >"$T/out" 2>&1
}
run_tail 1; rc=$?; off=$(cat "$T/out")
[[ $rc == 0 ]] && ok_ 'E1 offline: the tail finishes cleanly' || bad_ 'E1 rc' "rc=$rc $off"
bad=""; for w in "5dive init" "self-update" "curl -fsSL" "5dive.ai/docs" "github.com" "Health check"; do [[ "$off" == *"$w"* ]] && bad+="[$w] "; done
[[ -z "$bad" ]] && ok_ 'E2 offline: no 5dive init, self-update, curl fallback, web docs or health-check line' || bad_ 'E2 online words printed' "$bad :: $off"
! grep -qE '^5dive (doctor|_app_hint|_self_update_hint)' "$T/calls" \
  && ok_ 'E3 offline: no doctor run, no phone-app or nightly-update hint' || bad_ 'E3 calls' "$(cat "$T/calls")"
run_tail 0; on=$(cat "$T/out")
[[ "$on" == *"Health check: 4 problem(s)"* && "$on" == *"sudo 5dive init"* && "$on" == *"sudo 5dive self-update"* ]] \
  && grep -q '^5dive _app_hint' "$T/calls" \
  && ok_ 'E4 control: an online install prints the health check and the full tail as before' || bad_ 'E4 online tail' "$on"

# ── F: the Office server file's --help ───────────────────────────────────────
mkpublic(){ # <out-dir> <cli-version>
  local s; s="$(mktemp -d "$T/u.XXXXXX")"; mkdir -p "$s/debs" "$s/u/payload"
  printf '#!/usr/bin/env bash\n' >"$s/u/5dive"; tar -C "$s/u" -czf "$s/u/payload/cli.tar.gz" ./5dive
  tar -C "$s/u" -cf "$s/5dive-offline-$2.tar" payload/cli.tar.gz; echo deb >"$s/debs/x.deb"
  tar --sort=name --owner=0 --group=0 --numeric-owner -cf "$s/payload.tar" -C "$s" "5dive-offline-$2.tar" debs
  local sum; sum="$(sha256sum "$s/payload.tar" | awk '{print $1}')"; mkdir -p "$1"
  sed -e "s/@@VERSION@@/$2/g" -e "s/@@ARCH@@/$(uname -m)/g" -e "s/@@PAYLOAD_SHA256@@/$sum/g" -e "s/@@PKGS@@/jq/g" \
    packaging/offline/usb-install.sh >"$1/5dive-usb-$2.run"
  printf '__5DIVE_USB_PAYLOAD__\n' >>"$1/5dive-usb-$2.run"; cat "$s/payload.tar" >>"$1/5dive-usb-$2.run"; chmod 755 "$1/5dive-usb-$2.run"
}
# An app file as build-office.sh checks it (kind, version, a signature file, a trust block; the
# signature itself is checked on the server by `local app install`, graded in dive8809's harness).
a="$T/a"; mkdir -p "$a/payload"; echo x >"$a/payload/app.tar.gz"; echo sig >"$a/manifest.sig"
jq -cn '{kind:"5dive-office-app", version:"1.2.0", trust:{}}' >"$a/manifest.json"
tar -C "$a" -cf "$T/5dive-office-app-1.2.0.tar" manifest.json manifest.sig payload/app.tar.gz
mkpublic "$T/pub" 3.4.5
OUT=$(bash packaging/offline/build-office.sh "$T/pub/5dive-usb-3.4.5.run" "$T/5dive-office-app-1.2.0.tar" "$T/dist" 2>"$T/b.err"); rc=$?
[[ $rc == 0 && -x "$OUT" ]] && ok_ 'F1 the Office server file builds' || bad_ 'F1 build' "rc=$rc $(cat "$T/b.err")"
h=$(bash "$OUT" --help 2>&1)
[[ "$h" == *"sudo bash 5dive-office-server-3.4.5-app-1.2.0.run"* && "$h" != *"5dive-usb-"* ]] \
  && ok_ "F2 its --help names the file itself, not 5dive-usb-<v>.run" || bad_ 'F2 help name' "$h"
[[ "$h" == *"the 5dive app 1.2.0"* ]] && ok_ 'F3 its --help says it installs the 5dive app' || bad_ 'F3 help app' "$h"
p=$(bash "$T/pub/5dive-usb-3.4.5.run" --help 2>&1)
[[ "$p" == *"sudo bash 5dive-usb-3.4.5.run"* && "$p" != *"5dive app"* ]] \
  && ok_ 'F4 control: the public USB file'"'"'s --help is unchanged (its own name, no app)' || bad_ 'F4 public help' "$p"
line=$(awk '/^__5DIVE_USB_PAYLOAD__$/ { print NR + 1; exit }' "$OUT")
[[ "$(tail -n +"$line" "$OUT" | sha256sum | awk '{print $1}')" == "$(sed -n 's/^FIVE_USB_PAYLOAD_SHA256="\(.*\)"$/\1/p' "$OUT")" ]] \
  && ok_ 'F5 the rewritten starter still names its payload checksum' || bad_ 'F5 checksum' ''

echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
