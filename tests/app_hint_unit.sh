#!/usr/bin/env bash
# DIVE-6781: the open-source install tells its users the phone app exists. One
# block (cmd_app_hint), printed at the end of install.sh and of `5dive init`,
# silent on a 5dive-built box and on a box whose connector is already linked.
# DIVE-6815: the block is the one /self-host link, not the three pairing steps.
set -euo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
tmp="$(mktemp -d)"
trap 'rc=$?; rm -rf "$tmp"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."

pass=0; fail=0
ok()  { pass=$((pass+1)); echo "ok - $1"; }
bad() { fail=$((fail+1)); echo "FAIL - $1" >&2; }

# shellcheck disable=SC1091
source src/cmd_init.sh

install_cmd='curl -4 -sSL https://api.5dive.com/connector/install.sh | sudo bash'
connect_cmd='sudo 5dive-connector connect'

export APP_HINT_PROVISIONING_ENV="$tmp/provisioning.env"
export APP_HINT_CONNECTOR_TOKEN="$tmp/connectord.env"

# 1. A self-hosted, unlinked box gets the block: one line and the full link.
out="$(cmd_app_hint)"
for needle in "Then chat with your agents from your phone, free:" "https://5dive.ai/self-host"; do
  [[ "$out" == *"$needle"* ]] && ok "block names: $needle" || bad "block is missing: $needle"
done
# The old pairing-code steps are gone: one way in, not two.
for gone in "Paste this on your server" "$install_cmd" "$connect_cmd" \
            "Your server shows a code" "Type the code" "my.5dive.ai" "5dive.app"; do
  [[ "$out" != *"$gone"* ]] && ok "block no longer has: $gone" || bad "block still has: $gone"
done

# 2. A box 5dive built is already linked to its owner's account: no block.
: > "$APP_HINT_PROVISIONING_ENV"
[[ -z "$(cmd_app_hint)" ]] && ok "silent on a 5dive-built box" || bad "printed on a 5dive-built box"
rm -f "$APP_HINT_PROVISIONING_ENV"

# 3. A linked connector: no block. An empty token file is not linked.
: > "$APP_HINT_CONNECTOR_TOKEN"
[[ -n "$(cmd_app_hint)" ]] && ok "an empty token file still prints" || bad "an empty token file hid the block"
printf 'CONNECTORD_TOKEN=abc\n' > "$APP_HINT_CONNECTOR_TOKEN"
[[ -z "$(cmd_app_hint)" ]] && ok "silent once the connector is linked" || bad "printed on a linked box"
rm -f "$APP_HINT_CONNECTOR_TOKEN"

# 4. The off switch.
[[ -z "$(FIVEDIVE_APP_HINT=0 cmd_app_hint)" ]] && ok "FIVEDIVE_APP_HINT=0 turns it off" || bad "FIVEDIVE_APP_HINT=0 ignored"

# 5. Wiring: the installer and the wizard both print it, through the one copy.
grep -q '^5dive _app_hint 2>/dev/null || true$' install.sh && ok "install.sh prints it" || bad "install.sh does not call 5dive _app_hint"
[[ "$(declare -f cmd_init)" == *"cmd_app_hint"* ]] && ok "init prints it" || bad "cmd_init does not call cmd_app_hint"
grep -qE '^\s+_app_hint\)$' src/main.sh && ok "main dispatches _app_hint" || bad "main.sh has no _app_hint verb"

# 5b. DIVE-8065: the block is the next step, not an aside («Optional:» read as skippable).
[[ "$(cmd_app_hint)" != *"Optional"* ]] && ok "block no longer says Optional" || bad "block still says Optional"

# 5c. DIVE-8065: on a linked box, init's channel pick and last screen send a Claude
# Code or Codex agent to the app. _init_app_chat is the one test both read.
export FIVEDIVE_CHAT_ONLY_MARK="$tmp/chat-only"
! _init_app_chat claude none && ok "unlinked box: no app chat" || bad "unlinked box read as app chat"
: > "$FIVEDIVE_CHAT_ONLY_MARK"
_init_app_chat claude none && ok "linked box, claude: app chat" || bad "linked claude not app chat"
_init_app_chat codex none && ok "linked box, codex: app chat" || bad "linked codex not app chat"
! _init_app_chat hermes none && ok "linked box, hermes: no app chat" || bad "hermes read as app chat"
! _init_app_chat claude telegram && ok "linked box, Telegram picked: no app chat" || bad "a Telegram pick read as app chat"
unset FIVEDIVE_CHAT_ONLY_MARK
init_body="$(declare -f cmd_init)"
# shellcheck disable=SC2016
for needle in '_init_app_chat "$type" "$channels"' 'Open 5dive.app and say hi to $name' \
              '_init_app_chat "$type" none' '5dive.app and terminal'; do
  [[ "$init_body" == *"$needle"* ]] && ok "init has: $needle" || bad "init is missing: $needle"
done

# 6. Both READMEs carry the same one link and the app, above the first section,
# and none of the retired connector steps (lodar 10-24: «link is wrong»).
for f in README.md README.zh-CN.md; do
  top="$(sed -n '1,/^## /p' "$f")"
  # DIVE-7108: the READMEs print the short link, 5dive.ai/self-host (lodar 10-27).
  for needle in "https://5dive.ai/self-host" "docs/readme-demo.png"; do
    [[ "$top" == *"$needle"* ]] && ok "$f top has: $needle" || bad "$f top is missing: $needle"
  done
  for gone in "$install_cmd" "$connect_cmd" "5dive-connector"; do
    [[ "$top" != *"$gone"* ]] && ok "$f top no longer has: $gone" || bad "$f top still has: $gone"
  done
  # DIVE-6889: the demo (team, chat, voice) comes right after the install; the
  # app link is an optional mention lower down, not the headline (lodar 10-24
  # 16:07Z: «in readme is totally optional - dont put this as main feature»).
  next="$(awk 'seen && /^```$/ {fence=1; next} fence && NF {print; exit} /^sudo 5dive init$/ {seen=1}' "$f")"
  [[ "$next" == *"docs/readme-demo.png"* ]] && ok "$f: the demo comes right after the install" \
    || bad "$f: the line after the install is not the demo: $next"
  # A tap on the demo opens a page, not a bigger picture (lodar 2026-11-03): the
  # home page since 2026-12-25 (DIVE-11654), because the picture shows the call
  # screen a self-hosted server does not have. That link wraps the image and shows no text, so it is not a
  # headline: strip exactly that wrapper, then the visible line must not link.
  vis="$(sed -E 's#<a href="https://5dive\.ai/(\?[^"]*)?">(<img [^>]*>)</a>#\2#' <<<"$next")"
  [[ "$vis" != *"https://5dive.ai"* ]] && ok "$f: the app link is not the headline" \
    || bad "$f: the app link is still the line after the install"
  [[ "$next" == *'<a href="https://5dive.ai/?utm_'*'"><img src="docs/readme-demo.png"'* ]] \
    && ok "$f: a tap on the demo opens the home page" || bad "$f: the demo does not link to the 5dive.ai home page"
  for gone in "5dive cloud" "my.5dive.ai/sign-up"; do
    [[ "$top" != *"$gone"* ]] && ok "$f top has no paid pitch: $gone" || bad "$f top still pitches: $gone"
  done
done
# DIVE-6881: the still became a short real recording of the link and a reply.
# DIVE-6889: no README shows it any more, but outside links point at it.
[[ -s docs/readme-self-host.gif ]] && ok "docs/readme-self-host.gif exists" || bad "docs/readme-self-host.gif missing"
[[ -s docs/readme-demo.png ]] && ok "docs/readme-demo.png exists" || bad "docs/readme-demo.png missing"
# lodar 16:10Z: «3 screenshot in a phone mock side by side in a row - static». A
# real PNG, and the README top no longer shows the old phone GIF.
[[ "$(head -c 8 docs/readme-demo.png 2>/dev/null | od -An -tx1 | tr -d ' \n')" == 89504e470d0a1a0a ]] \
  && ok "docs/readme-demo.png is a PNG" || bad "docs/readme-demo.png is not a PNG"
for f in README.md README.zh-CN.md; do
  [[ "$(sed -n '1,/^## /p' "$f")" != *"readme-self-host.gif"* ]] && ok "$f top drops the old GIF" || bad "$f top still shows readme-self-host.gif"
done

echo "$pass passed, $fail failed"
[[ $fail -eq 0 ]]
