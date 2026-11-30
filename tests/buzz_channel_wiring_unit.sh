#!/usr/bin/env bash
# DIVE-2895 unit harness for the buzz (Nostr) channel CLI wiring.
#
# Adding a channel is not one edit, it is FIVE, spread across three files, and
# four of the five fail SILENTLY when missed — the fifth (5dive-agent-start's
# dispatch) is the only one that says anything, and it says it at boot on a box
# rather than at the keystroke. Measured while wiring the first live buzz agent:
# the plugin was merged to main and installable, and `channels=buzz` was still
# rejected by valid_channel with no hint that four other sites were already
# ready. This harness grades all five together so the next channel cannot ship
# four-fifths wired.
#
#   1. valid_channel()                     accepts it            (validation.sh)
#   2. install_channel_plugin_for_agent()  routes it to the
#                                          5dive-plugins marketplace
#                                          (NOT claude-plugins-official)
#   3. install_channel_for_agent()         refuses non-claude types by name
#   4. cmd_agent_config's staging gate     knows the marketplace, so a
#                                          restart is refused into a deaf
#                                          session rather than allowed
#   5. 5dive-agent-start                   emits --channels plugin:<ch>@<mkt>
#      reconcile_managed_settings()        allowlists it (channelsEnabled)
#
# Run: bash tests/buzz_channel_wiring_unit.sh  (no root, no network, no tmux).
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.."
SRC=src

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh; do
  # shellcheck source=/dev/null
  source "$SRC/$f"
done
set +e  # header.sh enabled set -e; asserts below deliberately probe non-zero rc

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }

# --- 1. valid_channel accepts buzz, alone and in a list ---------------------
valid_channel buzz            && ok_t "valid_channel buzz"                  || bad_t "valid_channel buzz"
valid_channel telegram,buzz   && ok_t "valid_channel telegram,buzz"         || bad_t "valid_channel telegram,buzz"
valid_channel buzz,dashboard  && ok_t "valid_channel buzz,dashboard"        || bad_t "valid_channel buzz,dashboard"

# Negative controls: the accept must not have widened to everything. A test that
# only asserts the new value passes just as well against `=~ .*`.
valid_channel buzzz  && bad_t "NEGATIVE: buzzz must be rejected"            || ok_t "NEGATIVE: buzzz rejected"
valid_channel bzz    && bad_t "NEGATIVE: bzz must be rejected"              || ok_t "NEGATIVE: bzz rejected"
valid_channel none,buzz && bad_t "NEGATIVE: none,buzz must be rejected"     || ok_t "NEGATIVE: none,buzz rejected (none is alone-only)"

# --- 2. marketplace routing: buzz is OURS, not upstream ---------------------
# Graded on source text rather than by calling the installer, which needs a real
# agent user, bun, and network. The predicate is one line and this asserts the
# line, plus the negative that the upstream default did not swallow it.
AS=$SRC/lib/agent_setup.sh
if grep -qE '\$plugin" == "telegram" \|\| "\$plugin" == "dashboard" \|\| "\$plugin" == "buzz"' "$AS"; then
  ok_t "install_channel_plugin_for_agent routes buzz to 5dive-plugins"
else
  bad_t "install_channel_plugin_for_agent routes buzz to 5dive-plugins" \
        "buzz missing from the marketplace predicate in $AS — it would install from claude-plugins-official, which has no buzz plugin"
fi

# --- 3. the type refusal names the channel ----------------------------------
# DIVE-9647: claude and codex (a dispatcher adapter); every other type refused.
if grep -qE 'plugin" == "buzz" && "\$type" != "claude" && "\$type" != "codex"' "$AS"; then
  ok_t "install_channel_for_agent refuses buzz on types other than claude and codex"
else
  bad_t "install_channel_for_agent refuses buzz on types other than claude and codex" \
        "no type guard for buzz in $AS"
fi
if grep -qE '"\$plugin" == "teams" \|\| "\$plugin" == "buzz" \]\]' "$AS"; then
  ok_t "install_channel_for_codex_agent accepts buzz (DIVE-9647)"
else
  bad_t "install_channel_for_codex_agent accepts buzz (DIVE-9647)" \
        "a codex seat's buzz install fails 'codex channel plugin unsupported'"
fi

# --- 4. the config staging gate knows buzz's marketplace --------------------
# Without this, channels_changed_to=buzz hits `*) continue` and the restart
# proceeds into a session whose plugin cache may not be staged — a deaf agent.
if grep -qE 'telegram\|dashboard\|buzz(\|[a-z]+)*\) gate_marketplace="5dive-plugins"' "$SRC/cmd_agent_config.sh"; then
  ok_t "cmd_agent_config staging gate covers buzz"
else
  bad_t "cmd_agent_config staging gate covers buzz" \
        "buzz falls through to '*) continue' — restart into a possibly-deaf session is not refused"
fi

# --- 4b. THE SATISFIER, not just the gate (DIVE-3333) -----------------------
# Arm 4 above passed for months while `config set channels=<cur>,buzz` was
# UNSATISFIABLE on every seat not created with buzz. A gate that names a value
# proves the value is RECOGNISED, never that it is REACHABLE: the gate polls for
# a plugin cache dir, and nothing in cmd_config ever created one for buzz.
# cmd_create staged it (which is why the one seat created with --channels buzz
# looked fine) and cmd_config did not, so the gate refused forever and its own
# "Re-run: …" advice re-entered the identical path. Grade the dispatch that
# SATISFIES the gate, not only the gate that reads the list.
# DIVE-6005: the dispatch now goes through _config_install_channel, which rolls
# the channel list back when the install fails; either spelling satisfies.
if grep -qE '(install_channel_for_agent|_config_install_channel "\$prev_channels") "\$type" buzz "\$name"' "$SRC/cmd_agent_config.sh"; then
  ok_t "cmd_agent_config DISPATCHES the buzz install (satisfies the gate)"
else
  bad_t "cmd_agent_config DISPATCHES the buzz install (satisfies the gate)" \
        "no buzz install dispatch — the staging gate at arm 4 is unsatisfiable on any seat not CREATED with buzz"
fi

# --- 4c. claude-only pre-check lands BEFORE the registry write --------------
# install_channel_for_agent refuses buzz on non-claude types (arm 3), but it
# runs AFTER `registry_write`. Without a pre-loop check the refusal still leaves
# a codex/grok/pi seat declaring a channel it can never have.
if grep -qE '"\$type" != "claude" && "\$type" != "codex" \]\] && channel_in_list buzz' "$SRC/cmd_agent_config.sh" \
   && grep -qE 'channels=buzz runs on claude and codex agents only' "$SRC/cmd_agent_config.sh"; then
  ok_t "cmd_agent_config rejects buzz on types other than claude/codex BEFORE the registry write"
else
  bad_t "cmd_agent_config rejects buzz on types other than claude/codex BEFORE the registry write" \
        "a grok/pi seat is left declaring buzz by a call that always fails"
fi

# --- 4d. BEHAVIORAL: a gate refusal ROLLS BACK the declared channel ---------
# The registry + agents.d env write commit at the top of cmd_config, hundreds of
# lines ahead of the fail-closed gate. A refusal that leaves them written does
# not prevent the deaf session, it DEFERS it: the seat boots
# `--channels plugin:buzz@5dive-plugins` on its next supervisor wake / reboot /
# `agent start` / selfupdate with no plugin staged. Drive the real function with
# an install stub that stages nothing, and assert the declared value is restored.
# Greps cannot see this — only running it can.
if command -v jq >/dev/null 2>&1; then
  RB_TMP=$(mktemp -d)
  RB_REG="$RB_TMP/agents.json"
  export RB_HOME="$RB_TMP/home"; mkdir -p "$RB_HOME"
  cat >"$RB_REG" <<'JSON'
{"agents":{"rbseat":{"type":"claude","channels":"telegram"}}}
JSON
  (
    set +e
    ENV_DIR="$RB_TMP/agents.d";        mkdir -p "$ENV_DIR"
    CONNECTORS_DIR="$RB_TMP/connectors"; mkdir -p "$CONNECTORS_DIR"
    printf 'TELEGRAM_BOT_TOKEN=x\n' >"$CONNECTORS_DIR/telegram-rbseat.env"
    declare -A TYPE_CHANNELS=([claude]=1)
    ensure_state()  { :; }
    registry_read() { cat "$RB_REG"; }
    registry_write(){ cat >"$RB_REG"; }
    # The stub is the whole point: it stages NO plugin cache dir, so the gate
    # must refuse — exactly what a marketplace fetch failure looks like.
    install_channel_for_agent() { :; }
    # DIVE-3450 gear 0: and BECAUSE the stub above guarantees the cache dir never
    # appears, cmd_config's gate loop (src/cmd_agent_config.sh:399) is guaranteed
    # to run to its full bound — 15 x `sleep 1`. That is 15.13s of this harness's
    # 15.20s, and not one of the four assertions below runs during it; they all
    # land AFTER the wait. A negative-path arm drives a timeout ON PURPOSE, so the
    # bound stops being a worst case and becomes a fixed invoice paid on every CI
    # run forever — the tell was this file's local:CI runtime ratio of 1.01 while
    # every other harness in the tier's top 14 sat at 1.44-1.84 (compute scales
    # with the machine, a sleep does not).
    #
    # Record the polls instead of serving them. The loop still runs its full 15
    # iterations, still exits with the dir absent, and still refuses — every
    # assertion below grades exactly the state it graded before. What is gone is
    # only the dead air, and the count is now ASSERTED rather than merely endured,
    # so a gate that stopped polling (or lost its bound) is caught here instead of
    # being invisible. See
    # community/wiki/a-test-that-stubs-out-what-it-waits-for-pays-the-full-timeout-every-run.md
    sleep() { printf 'GATE_SLEEP\n'; }
    write_channel_secret() { :; }
    teardown_telegram_wiring() { :; }
    ensure_hermes_gateway() { :; }
    fetch_bot_username() { return 1; }
    write_runtime_model() { :; }
    write_runtime_effort() { :; }
    link_agent_profile() { :; }
    write_agent_env() { printf 'AGENT_CHANNELS=%s\n' "$3" >"$ENV_DIR/$1.env"; }
    step() { :; }
    ok()   { :; }
    fail() { printf 'FAILMSG:%s\n' "${2:-}"; exit "${1:-1}"; }
    systemd-run() { :; }        # never reached on the refusal path
    # shellcheck source=/dev/null
    source "$SRC/cmd_agent_config.sh"
    cmd_config rbseat set channels=telegram,buzz
  ) >"$RB_TMP/out" 2>&1
  rb_rc=$?
  rb_chan=$(jq -r '.agents.rbseat.channels' "$RB_REG" 2>/dev/null)
  rb_env=$(grep -h '^AGENT_CHANNELS=' "$RB_TMP/agents.d/rbseat.env" 2>/dev/null | cut -d= -f2-)
  [[ "$rb_rc" != "0" ]] \
    && ok_t "gate refusal is a non-zero exit (rc=$rb_rc)" \
    || bad_t "gate refusal is a non-zero exit" "rc=0 — the refusal did not fail the call"
  [[ "$rb_chan" == "telegram" ]] \
    && ok_t "gate refusal ROLLS BACK registry channels to the pre-call value" \
    || bad_t "gate refusal ROLLS BACK registry channels" \
             "registry left at '$rb_chan' (expected 'telegram') — the seat boots --channels plugin:buzz@… deaf on its next start"
  [[ "$rb_env" == "telegram" ]] \
    && ok_t "gate refusal ROLLS BACK the agents.d env file too" \
    || bad_t "gate refusal ROLLS BACK the agents.d env file" \
             "env left at '$rb_env' (expected 'telegram') — bin/5dive-agent-start reads THIS file"
  grep -q 'rolled back' "$RB_TMP/out" \
    && ok_t "the refusal message tells the operator the change was rolled back" \
    || bad_t "the refusal message tells the operator the change was rolled back" \
             "got: $(grep FAILMSG "$RB_TMP/out" | head -1)"
  # DIVE-3450 gear 0: the polls the stub above recorded instead of serving. Two
  # things are graded that nothing graded while this was real wall-clock: the gate
  # DOES absorb an in-flight stager rather than refusing on first look, and its
  # wait is BOUNDED. Asserting a range, not the constant, so retuning the bound is
  # not a test edit — an UNBOUNDED loop is the failure this catches, and it would
  # previously have hung CI rather than failed it.
  rb_polls=$(grep -c '^GATE_SLEEP$' "$RB_TMP/out")
  (( rb_polls >= 1 && rb_polls <= 60 )) \
    && ok_t "the staging gate polls for the cache dir and its wait is BOUNDED ($rb_polls polls)" \
    || bad_t "the staging gate polls for the cache dir and its wait is BOUNDED" \
             "$rb_polls polls — 0 means the gate refused without absorbing an in-flight stager; >60 means the bound is gone and CI pays it every run"
  # POSITIVE CONTROL on the harness itself: with a stub that DOES stage the
  # cache dir the same call must reach the restart, not the rollback. Without
  # this arm every assertion above would still pass against a cmd_config that
  # refuses unconditionally.
  cat >"$RB_REG" <<'JSON'
{"agents":{"rbseat":{"type":"claude","channels":"telegram"}}}
JSON
  (
    set +e
    ENV_DIR="$RB_TMP/agents.d"; CONNECTORS_DIR="$RB_TMP/connectors"
    declare -A TYPE_CHANNELS=([claude]=1)
    ensure_state()  { :; }
    registry_read() { cat "$RB_REG"; }
    registry_write(){ cat >"$RB_REG"; }
    install_channel_for_agent() { mkdir -p "$RB_HOME/.claude/plugins/cache/5dive-plugins/$2"; }
    write_channel_secret() { :; }; teardown_telegram_wiring() { :; }
    ensure_hermes_gateway() { :; }; fetch_bot_username() { return 1; }
    write_runtime_model() { :; }; write_runtime_effort() { :; }
    link_agent_profile() { :; }
    write_agent_env() { printf 'AGENT_CHANNELS=%s\n' "$3" >"$ENV_DIR/$1.env"; }
    step() { :; }; ok() { printf 'REACHED_OK\n'; }
    fail() { printf 'FAILMSG:%s\n' "${2:-}"; exit "${1:-1}"; }
    systemd-run() { printf 'REACHED_RESTART\n'; }
    # shellcheck source=/dev/null
    source "$SRC/cmd_agent_config.sh"
    # Point the gate's hardcoded /home/agent-<n> at the fixture tree.
    eval "$(declare -f cmd_config | sed 's#/home/agent-\${name}#$RB_HOME#')"
    cmd_config rbseat set channels=telegram,buzz
  ) >"$RB_TMP/out2" 2>&1
  if grep -q 'REACHED_RESTART' "$RB_TMP/out2"; then
    ok_t "POSITIVE CONTROL: with the cache staged the same call reaches the restart"
  else
    bad_t "POSITIVE CONTROL: with the cache staged the same call reaches the restart" \
          "never reached systemd-run — the rollback arms above may be passing against an unconditional refusal. out2: $(head -3 "$RB_TMP/out2" | tr '\n' ' ')"
  fi
  rm -rf "$RB_TMP"
else
  printf 'SKIP - rollback behavioral arms (no jq on PATH)\n'
fi

# --- 5. 5dive-agent-start emits the channel arg, claude-only ----------------
if grep -qE 'ARGS\+=\(--channels "plugin:buzz@5dive-plugins"\)' bin/5dive-agent-start; then
  ok_t "5dive-agent-start emits --channels plugin:buzz@5dive-plugins"
else
  bad_t "5dive-agent-start emits --channels plugin:buzz@5dive-plugins" \
        "channels=buzz would hit the 'unknown channels' arm and exit 2"
fi
if grep -qE 'channels=buzz runs on claude and codex agents only' bin/5dive-agent-start; then
  ok_t "5dive-agent-start refuses buzz on types other than claude and codex"
else
  bad_t "5dive-agent-start refuses buzz on types other than claude and codex"
fi
# DIVE-9647: a codex seat runs the plugin's codex_adapter under the dispatcher.
if grep -qE 'PDIR=\$\(plugin_store_dir_for buzz\) && codex_adapter_add buzz "\$PDIR"' bin/5dive-agent-start; then
  ok_t "5dive-agent-start wires buzz on codex as a dispatcher adapter"
else
  bad_t "5dive-agent-start wires buzz on codex as a dispatcher adapter" "no codex_adapter_add buzz in the buzz case"
fi

# --- 6. managed-settings reconcile allowlists buzz --------------------------
# channelsEnabled gates inbound channel pings on a personal/self-hosted box; a
# plugin absent from allowedChannelPlugins is installed, running, and ignored.
# DIVE-3537: the literal moved OUT of the fixer into one constant in header.sh
# (the fixer and the doctor gate were two copies of it and drifted). Grade the
# constant, which is what both now read.
if grep -qE '\{"plugin":"buzz","marketplace":"5dive-plugins"\}' <<<"${FIVEDIVE_CHANNEL_PLUGINS_JSON:-}"; then
  ok_t "FIVEDIVE_CHANNEL_PLUGINS_JSON allowlists buzz@5dive-plugins"
else
  bad_t "FIVEDIVE_CHANNEL_PLUGINS_JSON allowlists buzz@5dive-plugins" \
        "existing boxes would never self-heal to allow the buzz channel"
fi
# ...and the fixer must actually READ that constant rather than carrying its own.
if grep -q 'FIVEDIVE_CHANNEL_PLUGINS_JSON' "$AS"; then
  ok_t "reconcile_managed_settings reads the shared constant"
else
  bad_t "reconcile_managed_settings reads the shared constant" \
        "a second hand-kept list in $AS is exactly what drifted from the doctor gate"
fi

# Positive control on the reconcile jq itself: run it over a fixture that has
# only telegram, and assert buzz is ADDED and the operator's own entry is kept.
# This is the arm that would catch a syntactically-present-but-wrong jq edit —
# grep alone cannot tell a well-formed allowlist from a broken one.
if command -v jq >/dev/null 2>&1; then
  # shellcheck source=/dev/null
  source "$AS" 2>/dev/null
  FIX=$(mktemp)
  cat >"$FIX" <<'JSON'
{"allowedChannelPlugins":[{"plugin":"telegram","marketplace":"5dive-plugins"},
                          {"plugin":"custom","marketplace":"operator-own"}]}
JSON
  reconcile_managed_settings "$FIX" >/dev/null 2>&1
  rc=$?
  got_buzz=$(jq -r '[.allowedChannelPlugins[] | select(.plugin=="buzz" and .marketplace=="5dive-plugins")] | length' "$FIX" 2>/dev/null)
  kept_own=$(jq -r '[.allowedChannelPlugins[] | select(.plugin=="custom")] | length' "$FIX" 2>/dev/null)
  enabled=$(jq -r '.channelsEnabled' "$FIX" 2>/dev/null)
  if [[ "$rc" == "0" && "$got_buzz" == "1" ]]; then
    ok_t "reconcile_managed_settings ADDS buzz to an existing file (rc=0)"
  else
    bad_t "reconcile_managed_settings ADDS buzz to an existing file" "rc=$rc buzz_entries=$got_buzz"
  fi
  [[ "$kept_own" == "1" ]] \
    && ok_t "reconcile_managed_settings keeps the operator's own entry" \
    || bad_t "reconcile_managed_settings keeps the operator's own entry" "custom entries=$kept_own"
  [[ "$enabled" == "true" ]] \
    && ok_t "reconcile_managed_settings sets channelsEnabled=true" \
    || bad_t "reconcile_managed_settings sets channelsEnabled=true" "got $enabled"
  # Idempotence: a second run must report already-current (3), not rewrite.
  reconcile_managed_settings "$FIX" >/dev/null 2>&1
  [[ "$?" == "3" ]] \
    && ok_t "reconcile_managed_settings is idempotent (second run = already current)" \
    || bad_t "reconcile_managed_settings is idempotent" "second run rc=$?"
  rm -f "$FIX"
else
  printf 'SKIP - reconcile jq arms (no jq on PATH)\n'
fi

# --- 7. THE SIXTH SITE: cmd_create actually INSTALLS the plugin (DIVE-3509) --
# The header above said "adding a channel is FIVE edits". It is six, and the
# sixth was missing for buzz from the day it shipped: `agent create
# --channels=buzz` recorded the channel, launched claude with
# `--channels plugin:buzz@5dive-plugins`, and NEVER FETCHED THE PLUGIN, because
# cmd_create's per-channel case has no buzz arm. Measured on a fresh box
# (sure-redwood, 2026-08-17): plugin cache held only dashboard/, no
# config.json, no `buzz` binary — and the create printed OK.
#
# Sites 1-6 above all passed the whole time. That is the point of this arm: five
# green wiring checks are exactly what a four-fifths-wired channel looks like.
CC=$SRC/cmd_agent_create.sh
if grep -qE 'install_channel_for_agent "\$type" buzz "\$name"' "$CC"; then
  ok_t "cmd_create installs the buzz plugin (the sixth site)"
else
  bad_t "cmd_create installs the buzz plugin (the sixth site)" \
        "no buzz arm in cmd_create's channel case in $CC — --channels=buzz would enable the channel and never fetch the plugin"
fi
# Negative control on the grep: the dashboard arm it is modelled on must be
# found by the same pattern shape, or the assertion above is proving nothing
# about how this file spells an install.
grep -qE 'install_channel_for_agent "\$type" dashboard "\$name"' "$CC" \
  && ok_t "CONTROL: the same pattern shape finds the dashboard arm" \
  || bad_t "CONTROL: the same pattern shape finds the dashboard arm" \
           "the pattern in the arm above cannot be trusted — it does not match a site known to exist"

# --- 8/9. the create self-check and `agent buzz enable` left core (DIVE-6934) --
# The buzz verbs, and the create-time wiring check they backed, moved to the buzz
# plugin (5dive-ai/5dive-plugins plugins/buzz). Their arms moved with them:
# tests/buzz_onboarding_unit.sh there. The channel NAME and its five wiring sites
# graded above stay in core, because the plugin is still a per-agent channel.
if grep -q 'buzz is UNCONFIGURED' "$CC"; then
  bad_t "create no longer carries the buzz wiring check" "it moved to the plugin's \`agent buzz status\`"
else
  ok_t "create no longer carries the buzz wiring check"
fi
[[ ! -e "$SRC/cmd_agent_buzz.sh" ]] && ! grep -qE 'cmd_agent_buzz' build.sh \
  && ok_t "src/cmd_agent_buzz.sh is gone and unbundled" \
  || bad_t "src/cmd_agent_buzz.sh is gone and unbundled" "the verbs live in the buzz plugin now"

# --- 8. THE SEVENTH SITE: the GATE on the fixer (DIVE-3537) -----------------
# Site 6 above proves reconcile_managed_settings MERGES buzz. It does not prove
# the merge ever RUNS: `doctor --category=channels` decides that, and its check
# was a second hand-typed literal asserting telegram+dashboard only. So on every
# box provisioned before buzz shipped the check printed
#   [ok] managed-settings: ... has channelsEnabled + telegram/dashboard@... allowlisted
# the fixer was never called, and buzz was allowlisted on NO existing box —
# every `agent config <name> set channels=…,buzz` produced an installed,
# running, DEAF channel (measured on sure-redwood, 2026-08-17: the plugin's MCP
# log printed "plugin buzz@5dive-plugins is not on your org's approved channels
# list" while every 5dive-side surface read green).
#
# A self-heal whose gate cannot fire is the same as no self-heal, and it reports
# [ok] either way. These arms grade the GATE and the FIXER against ONE constant,
# so the next channel cannot repeat it.
if command -v jq >/dev/null 2>&1; then
  # shellcheck source=/dev/null
  source "$AS" 2>/dev/null
  MS=$(mktemp)

  # 8a. THE REGRESSION ARM. This fixture is exactly a pre-buzz box: enabled, both
  # older fork channels present, buzz absent. Before this fix the check read [ok].
  # (DIVE-7658: teams, added after buzz, is present so buzz is the ONE missing.)
  cat >"$MS" <<'JSON'
{"channelsEnabled":true,
 "allowedChannelPlugins":[{"plugin":"telegram","marketplace":"5dive-plugins"},
                          {"plugin":"dashboard","marketplace":"5dive-plugins"},
                          {"plugin":"teams","marketplace":"5dive-plugins"},
                          {"plugin":"telegram","marketplace":"claude-plugins-official"}]}
JSON
  if managed_settings_channels_ok "$MS"; then
    bad_t "gate REFUSES a pre-buzz allowlist (telegram+dashboard, no buzz)" \
          "the gate reads [ok] on a box whose buzz channel is deaf — the fixer below it never runs"
  else
    ok_t "gate REFUSES a pre-buzz allowlist (telegram+dashboard, no buzz)"
  fi
  [[ "$(managed_settings_channels_missing "$MS")" == "buzz@5dive-plugins" ]] \
    && ok_t "gate NAMES the missing channel (buzz@5dive-plugins)" \
    || bad_t "gate NAMES the missing channel" "got '$(managed_settings_channels_missing "$MS")'"

  # 8b. GATE AND FIXER AGREE — the property the two literals lost. Whatever the
  # fixer writes must satisfy the gate; otherwise --fix loops or lies.
  reconcile_managed_settings "$MS" >/dev/null 2>&1
  if managed_settings_channels_ok "$MS"; then
    ok_t "the fixer's own output satisfies the gate (one list, not two)"
  else
    bad_t "the fixer's own output satisfies the gate" \
          "reconcile wrote $(jq -c '.allowedChannelPlugins' "$MS") and the gate still refuses it — the two lists have drifted again"
  fi
  [[ -z "$(managed_settings_channels_missing "$MS")" ]] \
    && ok_t "nothing missing after the fixer ran" \
    || bad_t "nothing missing after the fixer ran" "still missing: $(managed_settings_channels_missing "$MS")"

  # 8c. NEGATIVE CONTROLS: the gate must not be a rubber stamp. It has to fail on
  # channelsEnabled:false with a perfect list (the allowlist is inert without it),
  # and on a complete-but-wrong marketplace.
  jq '.channelsEnabled = false' "$MS" >"$MS.off" && mv "$MS.off" "$MS"
  managed_settings_channels_ok "$MS" \
    && bad_t "NEGATIVE: gate refuses channelsEnabled:false with a full list" \
             "an allowlist is silently inert without channelsEnabled (CC 2.1.150+)" \
    || ok_t "NEGATIVE: gate refuses channelsEnabled:false with a full list"
  cat >"$MS" <<'JSON'
{"channelsEnabled":true,
 "allowedChannelPlugins":[{"plugin":"telegram","marketplace":"5dive-plugins"},
                          {"plugin":"dashboard","marketplace":"5dive-plugins"},
                          {"plugin":"buzz","marketplace":"claude-plugins-official"},
                          {"plugin":"teams","marketplace":"5dive-plugins"}]}
JSON
  managed_settings_channels_ok "$MS" \
    && bad_t "NEGATIVE: gate refuses buzz on the WRONG marketplace" \
             "buzz@claude-plugins-official is not our fork's plugin" \
    || ok_t "NEGATIVE: gate refuses buzz on the WRONG marketplace"

  # 8d. And it is not stuck refusing: a fully current file passes untouched.
  jq '.allowedChannelPlugins[2].marketplace = "5dive-plugins"' "$MS" >"$MS.on" && mv "$MS.on" "$MS"
  managed_settings_channels_ok "$MS" \
    && ok_t "POSITIVE CONTROL: gate accepts a fully current file" \
    || bad_t "POSITIVE CONTROL: gate accepts a fully current file" \
             "every arm above would pass against a gate that always refuses"
  rm -f "$MS"
else
  printf 'SKIP - managed-settings gate arms (no jq on PATH)\n'
fi

# 8e. The gate must not re-inline the list. This is the FORM the defect took —
# a second literal in cmd_doctor.sh — so grep for the shape, not for buzz.
if grep -nE 'marketplace *== *"5dive-plugins"' "$SRC/cmd_doctor.sh" >/dev/null 2>&1; then
  bad_t "cmd_doctor.sh does not re-type the allowlist" \
        "found a hand-written allowlist predicate in cmd_doctor.sh: $(grep -nE 'marketplace *== *"5dive-plugins"' "$SRC/cmd_doctor.sh" | head -2 | tr '\n' ' ') — it must call managed_settings_channels_ok"
else
  ok_t "cmd_doctor.sh does not re-type the allowlist (calls the shared gate)"
fi
if grep -q 'managed_settings_channels_ok' "$SRC/cmd_doctor.sh"; then
  ok_t "cmd_doctor.sh calls managed_settings_channels_ok"
else
  bad_t "cmd_doctor.sh calls managed_settings_channels_ok" \
        "the arm above passes trivially if the check was simply deleted"
fi

# 8f. install.sh is curl-piped and CANNOT source header.sh, so it keeps its own
# copies: the first-install template and its own reconcile filter. That is two
# more literals that can drift exactly the way these did — so diff them against
# the one constant here rather than trusting a comment.
if command -v jq >/dev/null 2>&1 && [[ -f install.sh ]]; then
  while read -r want; do
    p=${want%@*}; m=${want#*@}
    n=$(grep -cE "\"plugin\": *\"$p\", *\"marketplace\": *\"$m\"|\"plugin\":\"$p\",\"marketplace\":\"$m\"" install.sh)
    if [[ "${n:-0}" -ge 2 ]]; then
      ok_t "install.sh lists $want in BOTH its template and its reconcile filter"
    else
      bad_t "install.sh lists $want in BOTH its template and its reconcile filter" \
            "found $n occurrence(s); a fresh box (template) or a rerun (reconcile) would leave that channel deaf"
    fi
  done < <(jq -r '.[] | "\(.plugin)@\(.marketplace)"' <<<"$FIVEDIVE_CHANNEL_PLUGINS_JSON")
else
  printf 'SKIP - install.sh drift arms (no jq or no install.sh)\n'
fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
