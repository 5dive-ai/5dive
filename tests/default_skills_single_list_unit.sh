#!/usr/bin/env bash
# DIVE-4203 unit harness: ONE default-skills list, two consumers, no drift.
#
# The defect this pins: the provisioner (src/lib/agent_setup.sh) and the nightly
# backfill (5dive-refresh-skills.sh) each carried their own hand-maintained list,
# and they had drifted — create seeded four skills, DEFAULT_SKILLS held one. So
# DIVE-4130's fleet-wide removal of `openagent` (16 of 16 on-type seats) and its
# fix in PR #837 stopped the nightly cron re-pulling it, and lasted exactly until
# the next `5dive agent create` re-seeded it. Fixing the reconciler does not fix
# the provisioner.
#
# Grades five things:
#   1. the list itself is DIVE-4130's keep-set, and openagent/find-skills are absent
#   2. the PROVISIONER's seed plan == the list, on every harness type
#   3. the REFRESH script's plan == the list (read via its PRINT_PLAN seam)
#   4. the NEGATIVE arm — a skill added to the list appears in BOTH plans with
#      no second edit, which is the property that makes 2 and 3 non-vacuous
#   6. DIVE-9740: a tool-driven skill (TOOL_AGENT_SKILLS) joins the list only on
#      a box whose tool key is saved, reaches both consumers, and `tool set`
#      installs it on every existing employee except a --no-skills one
#
# No root, no adduser, no network, no npx: install_default_skill_for_agent is
# stubbed to record its arguments, and gh_org() is pinned via GH_ORG.
#
# Run: bash tests/default_skills_single_list_unit.sh
set -uo pipefail

# shellcheck source=/dev/null
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src
TMP="$(mktemp -d /tmp/default-skills-single-list.XXXXXX)"

# gh_org() otherwise probes the network to pick the mirror. Pin it so the whole
# harness is hermetic and the specs are byte-comparable.
export GH_ORG=5dive-ai
# DIVE-9740: the list also reads the box's tool keys. Point it at an empty
# connectors dir so a box with a phone key cannot change arms 1-5.
mkdir -p "$TMP/connectors"
export FIVEDIVE_CONNECTOR_DIR="$TMP/connectors"
# DIVE-11960: and whether the box's account has call minutes. No hosted plugin
# in this state dir: `5dive calls` is never asked in arms 1-6.
export STATE_DIR="$TMP/box-state"

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
# shellcheck source=/dev/null
source "$SRC/lib/agent_setup.sh"

# Defined AFTER the sources on purpose, and NOT named ok/fail/check: src/lib/
# output.sh owns `ok` and error_codes.sh owns `fail`, so helpers named that way
# are silently replaced by the tree under test and every assertion becomes a
# no-op that still exits 0. (That happened on the first draft of this file: 19
# green lines, "0 passed, 0 failed", HARNESS-RC=0.)
t_pass=0; t_fail=0
t_ok()  { echo "  ok: $1"; t_pass=$((t_pass+1)); }
t_bad() { echo "  FAIL: $1" >&2; t_fail=$((t_fail+1)); }
t_eq()  { [[ "$2" == "$3" ]] && t_ok "$1" || { t_bad "$1"; printf '    want: %s\n    got : %s\n' "$3" "$2" >&2; }; }

echo "== 1. the list is DIVE-4130's keep-set =="
list_now=$(default_agent_skill_specs)
t_eq "resolved list" "$list_now" \
  "$(printf '5dive-ai/skills:5dive-cli\n5dive-ai/skills:5dive-plugin\n5dive-ai/skills:compile-knowledge')"

# The two skills DIVE-4130 removed fleet-wide. Named individually, because a
# whole-list equality check above would silently start passing again if someone
# rewrote the expectation instead of the list.
for gone in openagent find-skills; do
  if grep -q ":$gone\$" <<<"$list_now"; then
    t_bad "$gone is back in DEFAULT_AGENT_SKILLS (DIVE-4130 removed it fleet-wide)"
  else
    t_ok "$gone absent from the list"
  fi
done

echo "== 2. the provisioner seeds exactly the list, on every type =="
# Stub the installer: record `<source>:<skill>` instead of pulling anything.
install_default_skill_for_agent() { printf '%s:%s\n' "$3" "$4" >>"$TMP/seeded"; }

# Every harness type with a preseed branch. A type missing here is not caught by
# this harness — arm 5 below closes that by grading the call sites themselves.
for type in claude codex grok opencode pi antigravity hermes openclaw; do
  : >"$TMP/seeded"
  preseed_default_skills_for_type unit-fixture "$type"
  t_eq "provisioner plan ($type)" "$(cat "$TMP/seeded")" "$list_now"
done

echo "== 3. the refresh script's plan is the same list =="
# Stand in for the installed bundle: answer `agent _default_skills` out of the
# very functions sourced above, so this grades the SEAM, not a copy of it.
cat >"$TMP/fake-5dive" <<SH
#!/usr/bin/env bash
if [[ "\$1" == "agent" && "\$2" == "_default_skills" ]]; then
  GH_ORG=$GH_ORG bash -c '
    set -uo pipefail
    cd "$PWD"
    for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh; do source "src/\$f"; done
    source src/lib/agent_setup.sh
    default_agent_skill_specs'
  exit 0
fi
echo "fake-5dive: unexpected args: \$*" >&2; exit 64
SH
chmod +x "$TMP/fake-5dive"
refresh_plan=$(FIVE_BIN="$TMP/fake-5dive" REFRESH_SKILLS_PRINT_PLAN=1 bash ./bin/5dive-refresh-skills.sh 2>"$TMP/refresh.err")
t_eq "refresh plan" "$refresh_plan" "$list_now"

# ...and it must not have a private list to fall back on.
if grep -qE '^DEFAULT_SKILLS=\(' bin/5dive-refresh-skills.sh; then
  t_bad "bin/5dive-refresh-skills.sh carries its own DEFAULT_SKILLS array again (that IS the drift)"
else
  t_ok "bin/5dive-refresh-skills.sh holds no second list"
fi

echo "== 4. negative arm: one edit reaches both consumers =="
# Add a skill to the ONE list and re-derive both plans. If either is a copy
# rather than a reader, exactly one of these two checks fails.
DEFAULT_AGENT_SKILLS+=("@org/skills:unit-fixture-skill")
list_plus=$(default_agent_skill_specs)
grep -q '^5dive-ai/skills:unit-fixture-skill$' <<<"$list_plus" \
  && t_ok "list carries the added skill" || t_bad "list did not take the added skill"

: >"$TMP/seeded"
preseed_default_skills_for_type unit-fixture claude
t_eq "provisioner picks up the added skill" "$(cat "$TMP/seeded")" "$list_plus"

# The refresh side reads through the fake bundle, which re-sources a PRISTINE
# copy of the file — so append the same one line to a scratch copy of the tree's
# list and point the fake at that, proving the reader tracks the source.
sed 's#^  "@org/skills:compile-knowledge".*#&\n  "@org/skills:unit-fixture-skill"#' \
  src/lib/agent_setup.sh >"$TMP/agent_setup_plus.sh"
cat >"$TMP/fake-5dive-plus" <<SH
#!/usr/bin/env bash
if [[ "\$1" == "agent" && "\$2" == "_default_skills" ]]; then
  GH_ORG=$GH_ORG bash -c '
    set -uo pipefail
    cd "$PWD"
    for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh; do source "src/\$f"; done
    source "$TMP/agent_setup_plus.sh"
    default_agent_skill_specs'
  exit 0
fi
exit 64
SH
chmod +x "$TMP/fake-5dive-plus"
refresh_plus=$(FIVE_BIN="$TMP/fake-5dive-plus" REFRESH_SKILLS_PRINT_PLAN=1 bash ./bin/5dive-refresh-skills.sh 2>/dev/null)
t_eq "refresh picks up the added skill" "$refresh_plus" "$list_plus"

echo "== 5. no preseed branch bypasses the helper =="
# Arm 2 can only grade the types it was told about. This grades the TREE: the
# only place allowed to call install_default_skill_for_agent with a default is
# preseed_default_skills_for_type itself. A new harness type that hand-rolls its
# own quartet (which is how the seven sites drifted) fails here.
strays=$(grep -n 'install_default_skill_for_agent "\$name"' src/lib/agent_setup.sh \
         | grep -v 'install_default_skill_for_agent "\$name" "\$type"' || true)
if [[ -n "$strays" ]]; then
  t_bad "hand-rolled default-skill seeding outside preseed_default_skills_for_type:"
  printf '    %s\n' "$strays" >&2
else
  t_ok "every preseed branch routes through the one helper"
fi

echo "== 6. a connected phone tool adds phone-assistant (DIVE-9740) =="
unset 'DEFAULT_AGENT_SKILLS[-1]'   # drop arm 4's fixture skill
KEYS="$FIVEDIVE_CONNECTOR_DIR/tools.sh"
phone="5dive-ai/skills:phone-assistant"
printf "export GH_TOKEN='ghp_FAKE'\nexport RETELL_API_KEY=''\n" >"$KEYS"
t_eq "an empty retell value is not connected" "$(default_agent_skill_specs)" "$list_now"
for var in RETELL_API_KEY VAPI_API_KEY TWILIO_ACCOUNT_SID TELNYX_API_KEY; do
  printf "export GH_TOKEN='ghp_FAKE'\nexport %s='key_FAKE_1'\n" "$var" >"$KEYS"
  t_eq "$var saved: the list gains phone-assistant" "$(default_agent_skill_specs)" \
    "$(printf '%s\n%s' "$list_now" "$phone")"
done
: >"$TMP/seeded"
preseed_default_skills_for_type unit-fixture claude
t_eq "a hire after the key is saved is seeded phone-assistant" "$(cat "$TMP/seeded")" \
  "$(printf '%s\n%s' "$list_now" "$phone")"
refresh_phone=$(FIVE_BIN="$TMP/fake-5dive" REFRESH_SKILLS_PRINT_PLAN=1 bash ./bin/5dive-refresh-skills.sh 2>/dev/null)
t_eq "the nightly refresh backfills it on existing seats" "$refresh_phone" \
  "$(printf '%s\n%s' "$list_now" "$phone")"
t_eq "a key the skill does not drive adds nothing" "$(tool_agent_skill_specs GH_TOKEN)" ""
# DIVE-10569: a Mailbox.bot key adds postal-mail, and only postal-mail.
printf "export GH_TOKEN='ghp_FAKE'\nexport MAILBOX_BOT_API_KEY='key_FAKE_1'\n" >"$KEYS"
t_eq "MAILBOX_BOT_API_KEY saved: the list gains postal-mail, not phone-assistant" \
  "$(default_agent_skill_specs)" "$(printf '%s\n%s' "$list_now" "5dive-ai/skills:postal-mail")"
t_eq "tool set mailbox names postal-mail alone" "$(tool_agent_skill_specs MAILBOX_BOT_API_KEY)" \
  "5dive-ai/skills:postal-mail"
# DIVE-10695: a QuickBooks or Xero sign-in adds chase-invoices, and only that.
for var in QUICKBOOKS_ACCESS_TOKEN XERO_ACCESS_TOKEN; do
  printf "export GH_TOKEN='ghp_FAKE'\nexport %s='tok_FAKE_1'\n" "$var" >"$KEYS"
  t_eq "$var saved: the list gains chase-invoices alone" "$(default_agent_skill_specs)" \
    "$(printf '%s\n%s' "$list_now" "5dive-ai/skills:chase-invoices")"
done
t_eq "a ledger connect names chase-invoices alone" \
  "$(tool_agent_skill_specs XERO_ACCESS_TOKEN XERO_CLIENT_BEARER_TOKEN XERO_TENANT_ID)" "5dive-ai/skills:chase-invoices"
rm -f "$KEYS"

# `tool set` -> every existing employee now. The CLI is a stub that records
# argv, so the arm proves which seats and which skill, with no npx and no root.
cat >"$TMP/self" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$TMP/self.calls"
SH
chmod +x "$TMP/self"
mkdir -p "$TMP/state"
printf '{"agents":{"ana":{"type":"claude"},"bo":{"type":"codex"},"cy":{"type":"claude","noSkills":true}}}' >"$TMP/state/agents.json"
(
  # shellcheck source=/dev/null
  source src/cmd_tool.sh
  export FIVE_TOOL_TRY_BASE="http://127.0.0.1:1"   # never a real service (DIVE-12303)
  require_root() { :; }
  STATE_DIR="$TMP/state" REGISTRY="$TMP/state/agents.json"
  export FIVE_TOOL_SKILLS_INLINE=1 FIVE_TOOL_SKILLS_SELF="$TMP/self"
  : >"$TMP/self.calls"
  TOOLS_WRITE_LOCK="$TMP/lock" JSON_MODE=1
  printf 'ghp_FAKE_0123456789\n' | cmd_tool set github >/dev/null
  [[ ! -s "$TMP/self.calls" ]] && echo "ok:a key no skill needs starts no install" \
    || echo "bad:GH_TOKEN started an install: $(cat "$TMP/self.calls")"
  printf 'key_retell_FAKE_42\n' | cmd_tool set retell >/dev/null
  printf 'detach:%s\n' "$(tr '\n' '|' <"$TMP/self.calls")"
  rm -f "$KEYS"; : >"$TMP/self.calls"
  _tool_install_skills RETELL_API_KEY >"$TMP/install.out"
  printf 'calls:%s\n' "$(tr '\n' '|' <"$TMP/self.calls")"
) >"$TMP/arm6" 2>"$TMP/arm6.err"
while IFS= read -r line; do
  case "$line" in
    ok:*) t_ok "${line#ok:}" ;;
    bad:*) t_bad "${line#bad:}" ;;
  esac
done <"$TMP/arm6"
t_eq "tool set retell starts the install" "$(sed -n 's/^detach://p' "$TMP/arm6")" \
  "tool _install_skills RETELL_API_KEY|"
t_eq "ana and bo get phone-assistant, the --no-skills seat does not" "$(sed -n 's/^calls://p' "$TMP/arm6")" \
  "agent skill ana add --source=5dive-ai/skills --skill=phone-assistant --force|agent skill bo add --source=5dive-ai/skills --skill=phone-assistant --force|"
grep -q 'tool skills: 2 installed, 0 left' "$TMP/install.out" 2>/dev/null \
  && t_ok "the install reports its count" || t_bad "no count line: $(cat "$TMP/install.out" "$TMP/arm6.err")"

echo "== 7. an account with call minutes gets phone-assistant with no phone key (DIVE-11960) =="
cat >"$TMP/calls" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$TMP/calls.log"
cat "$TMP/calls.out"
SH
chmod +x "$TMP/calls"; : >"$TMP/calls.log"
export FIVE_CALLS_SELF="$TMP/calls"
STATE_DIR="$TMP/box-state"
says() { printf '%s' "$1" >"$TMP/calls.out"; }
says '{"ok":true,"data":{"status":"ready","left_minutes":30}}'
t_eq "no hosted plugin: nothing added" "$(default_agent_skill_specs)" "$list_now"
t_eq "and the minutes are not asked for" "$(cat "$TMP/calls.log")" ""
mkdir -p "$STATE_DIR/plugins/enabled/hosted@5dive-plugins"
_plugin_verb_is_ours() { return 1; }   # DIVE-12077: the name alone is not enough
t_eq "a plugin of that name from another source: nothing added" "$(default_agent_skill_specs)" "$list_now"
t_eq "and it is not run" "$(cat "$TMP/calls.log")" ""
_plugin_verb_is_ours() { [[ "$*" == "calls hosted@5dive-plugins" ]]; }
t_eq "minutes ready: the list gains phone-assistant" "$(default_agent_skill_specs)" "$(printf '%s\n%s' "$list_now" "$phone")"
t_eq "asked exactly once, as calls allowance" "$(cat "$TMP/calls.log")" "calls allowance --json"
: >"$TMP/seeded"
preseed_default_skills_for_type unit-fixture codex
t_eq "a new hire there is seeded it" "$(cat "$TMP/seeded")" "$(printf '%s\n%s' "$list_now" "$phone")"
for st in not_included not_ready lead_only unavailable error; do
  says "{\"ok\":true,\"data\":{\"status\":\"$st\"}}"
  t_eq "$st: nothing added" "$(default_agent_skill_specs)" "$list_now"
done
says 'not json'
t_eq "an unreadable answer adds nothing" "$(default_agent_skill_specs)" "$list_now"
says '{"ok":true,"data":{"status":"ready"}}'
printf "export VAPI_API_KEY='key_FAKE_1'\n" >"$KEYS"
t_eq "with a phone key too it is named once" "$(default_agent_skill_specs)" "$(printf '%s\n%s' "$list_now" "$phone")"
rm -f "$KEYS"

echo
echo "default_skills_single_list_unit: $t_pass passed, $t_fail failed"
[[ $t_fail -eq 0 && $t_pass -ge 23 ]]   # count floor: a shadowed/skipped assertion must not read as green
