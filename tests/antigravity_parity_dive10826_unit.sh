#!/usr/bin/env bash
# DIVE-10826 — Antigravity parity with Claude and Codex across four areas:
#
#   M1-M14 Memory: store creation on first use, registry/home harness detection,
#          consolidate --harness=antigravity reading ~/.gemini/antigravity-cli/
#          brain/<id>/.system_generated/logs/transcript.jsonl with unique <id>
#          session IDs, USER_INPUT / PLANNER_RESPONSE excerpting (stripping
#          metadata/thinking/tool-output), prior-atoms via tool_calls, self-skip,
#          default `agy --print` distiller, Antigravity auth refusal (exit 4),
#          heartbeat passing --harness=antigravity, and negative controls.
#   H1-H11 Setup history/undo: snapshots & rolls back .gemini/GEMINI.md,
#          .agents/skills (keeping node_modules/.git),
#          .gemini/antigravity-cli/settings.json (model vs settings split),
#          and .gemini/channels/*/access.json — never touching OAuth token,
#          brain/ transcripts, channel .env, memory, or work files.
#   P1-P10 Plugin chat channels: plugin_channel_runs_on requires harnesses:
#          antigravity AND antigravity_adapter; install_channel_for_antigravity_agent
#          accepts declared plugin channels; 5dive-agent-start antigravity_adapter_add
#          (seat copy, node_modules preserved, fail-closed missing guard, path escape
#          refused) and antigravity_plugin_channels_sync (mcp_config.json + hooks.json
#          add, prune on removal, preserve telegram/dashboard/user entries).
#   S1-S7  Self-update fingerprint: _agent_config_hashable accepts antigravity;
#          settings.json, telegram-agy, dashboard, installed.json move the hash;
#          node_modules does not; claude seat ignores telegram-agy; unchanged
#          antigravity payload skips restart.
#
# Run: bash tests/antigravity_parity_dive10826_unit.sh   (no root, no network)
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
TMP="$(mktemp -d /tmp/d10826.XXXXXX)"
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
eq_t()  { if [[ "$2" == "$3" ]]; then ok_t "$1"; else bad_t "$1" "want [$2], got [$3]"; fi; }
fn_of() { sed -n "/^$1() {/,/^}/p" "$2"; }

# ==============================================================================
# 1. MEMORY (src/cmd_memory.sh + src/cmd_heartbeat.sh)
# ==============================================================================
echo "== 1. Memory on Antigravity =="
(
  # shellcheck disable=SC1090
  for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh cmd_memory.sh; do
    source "src/$f"
  done
  JSON_MODE=0
  set +e
  ME=$(id -un); ME="${ME#agent-}"
  export REGISTRY="$TMP/no-reg.json"
  unset FIVEDIVE_MEMORY_DISTILLER
  DEFAULT_WORKDIR="/srv/work"

  # M1: Antigravity-shaped home creates store on first add
  export HOME="$TMP/agy-home1"; mkdir -p "$HOME/.gemini/antigravity-cli"
  printf 'Deploy freeze is Fridays.\n' | ( _memory_add --name=deploy-freeze --type=user \
    --description="deploy freeze on Fridays" --no-check="unit fixture" --no-dedup ) >/dev/null 2>&1
  rc=$?
  echo "M1=$rc|$([ -f "$HOME/.claude/projects/-srv-work/memory/user_deploy_freeze.md" ] && echo yes || echo no)|$(stat -c %a "$HOME/.claude/projects/-srv-work/memory" 2>/dev/null)"

  # M2: Registry type wins over empty home
  export HOME="$TMP/agy-home2"; mkdir -p "$HOME"
  printf '{"agents":{"%s":{"type":"antigravity","workdir":"/home/claude/projects"}}}' "$ME" > "$TMP/reg.json"
  REGISTRY="$TMP/reg.json"; _MEM_HARNESS=""
  echo "M2=$(_memory_seat_harness)"
  REGISTRY="$TMP/no-reg.json"

  # M3-M10: Consolidate Antigravity brain transcripts (two distinct conversations -> distinct sids!)
  export HOME="$TMP/agy-cons"
  C1="11111111-2222-3333-4444-555555555551"
  C2="11111111-2222-3333-4444-555555555552"
  CSELF="11111111-2222-3333-4444-555555555553"
  mkdir -p "$HOME/.gemini/antigravity-cli/brain/$C1/.system_generated/logs" \
           "$HOME/.gemini/antigravity-cli/brain/$C2/.system_generated/logs" \
           "$HOME/.gemini/antigravity-cli/brain/$CSELF/.system_generated/logs" \
           "$HOME/.claude/projects/-srv-work/memory"
  printf '# Memory index\n\n' > "$HOME/.claude/projects/-srv-work/memory/MEMORY.md"
  printf -- '---\nname: existing-hand-fact\ndescription: "saved by hand"\nmetadata:\n  type: user\n---\n\nHand fact.\n' \
    > "$HOME/.claude/projects/-srv-work/memory/user_existing_hand_fact.md"

  mk_agy_log() { # <path> <user-text>
    python3 - "$1" "$2" <<'PY'
import json, sys
p, u = sys.argv[1], sys.argv[2]
recs = [
  {"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE",
   "content":"<USER_REQUEST>\n%s\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nMETA-LEAK-MARKER\n</ADDITIONAL_METADATA>" % u},
  {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE",
   "thinking":"SECRET-THINKING-MARKER",
   "tool_calls":[{"name":"run_command","args":{"CommandLine":"\"echo x | 5dive memory add --name=existing-hand-fact --type=user\""}}]},
  {"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","exit_code":0,
   "content":"RAW-TOOL-OUTPUT-MARKER"},
  {"step_index":3,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE",
   "content":"SYSTEM-NOISE-MARKER"},
  {"step_index":4,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE",
   "content":"Confirmed: staging deploys run on Mondays."},
]
with open(p, "w") as fh:
    for r in recs: fh.write(json.dumps(r) + "\n")
PY
  }
  T1="$HOME/.gemini/antigravity-cli/brain/$C1/.system_generated/logs/transcript.jsonl"
  T2="$HOME/.gemini/antigravity-cli/brain/$C2/.system_generated/logs/transcript.jsonl"
  TS="$HOME/.gemini/antigravity-cli/brain/$CSELF/.system_generated/logs/transcript.jsonl"
  mk_agy_log "$T1" "Always deploy staging on Mondays."
  mk_agy_log "$T2" "Second conversation about billing cycles."
  mk_agy_log "$TS" "${_MEM_CONSOLIDATE_PROMPT%%$'\n'*}"
  # Also drop a transcript_full.jsonl to prove we never double-distil it
  cp "$T1" "$HOME/.gemini/antigravity-cli/brain/$C1/.system_generated/logs/transcript_full.jsonl"
  touch -d '4 hours ago' "$T1" "$HOME/.gemini/antigravity-cli/brain/$C1/.system_generated/logs/transcript_full.jsonl"
  touch -d '3 hours ago' "$T2"
  touch -d '2 hours ago' "$TS"

  SEEN="$TMP/agy-seen"
  cat > "$TMP/agy-stub.sh" <<EOF
#!/usr/bin/env bash
cat >> "$SEEN"
printf '%s\n' "---NEXT---" >> "$SEEN"
printf '%s' '{"atoms":[{"type":"project","name":"staging-day","description":"staging deploys run on Mondays","body":"Staging deploys run on Mondays.","confidence":"high"}]}'
EOF
  chmod +x "$TMP/agy-stub.sh"
  : > "$SEEN"
  _memory_consolidate --harness=antigravity --max-sessions=5 --distiller="$TMP/agy-stub.sh" >/dev/null 2>&1
  echo "M3=$?"
  echo "M4=$(grep -q 'Always deploy staging on Mondays.' "$SEEN" && grep -q 'Confirmed: staging deploys run on Mondays.' "$SEEN" && grep -q '\[tool: run_command\]' "$SEEN" && echo yes || echo no)"
  echo "M5=$(grep -qE 'META-LEAK-MARKER|SECRET-THINKING-MARKER|RAW-TOOL-OUTPUT-MARKER|SYSTEM-NOISE-MARKER' "$SEEN" && echo leaked || echo clean)"
  echo "M6=$(grep -q '^- existing-hand-fact — ' "$SEEN" && echo yes || echo no)"
  LEDGER="$HOME/.claude/projects/-srv-work/memory/.consolidated.tsv"
  echo "M7=$(grep -q "^${C1}	" "$LEDGER" && grep -q "^${C2}	" "$LEDGER" && ! grep -q '^transcript	' "$LEDGER" && ! grep -q "^${CSELF}	" "$LEDGER" && echo yes || echo no)"
  echo "M8=$(grep -c '^---NEXT---$' "$SEEN")"

  # M9: Negative control — claude harness never reads Antigravity brain transcripts
  : > "$SEEN"
  ( _memory_consolidate --harness=claude --distiller="$TMP/agy-stub.sh" --force ) >/dev/null 2>&1
  echo "M9=$([ ! -s "$SEEN" ] && echo isolated || echo leaked)"

  # M10: Default Antigravity distiller invokes agy with probed flags and prompt from stdin
  export HOME="$TMP/agy-cli"
  C3="11111111-2222-3333-4444-555555555554"
  mkdir -p "$HOME/.gemini/antigravity-cli/brain/$C3/.system_generated/logs" "$TMP/agy-bin"
  T3="$HOME/.gemini/antigravity-cli/brain/$C3/.system_generated/logs/transcript.jsonl"
  mk_agy_log "$T3" "Keep release tags semver."
  touch -d '3 hours ago' "$T3"
  cat > "$TMP/agy-bin/agy" <<EOF
#!/usr/bin/env bash
if [ "\$*" = "--help" ]; then
  printf '  --sandbox\n  --disable-slash-commands\n  --output-format\n  --print\n'
  exit 0
fi
printf '%s\n' "\$1|\$2|\$3|\$4|\$5" > "$TMP/agy-argv"
printf '%s' "\$6" > "$TMP/agy-prompt"
printf '%s' '{"atoms":[{"type":"reference","name":"from-agy-cli","description":"d","body":"b","confidence":"high"}]}'
EOF
  chmod +x "$TMP/agy-bin/agy"
  OLDPATH="$PATH"; PATH="$TMP/agy-bin:$PATH"
  _memory_consolidate --harness=antigravity >/dev/null 2>&1
  rc=$?
  PATH="$OLDPATH"
  echo "M10=$rc|$(cat "$TMP/agy-argv" 2>/dev/null)|$(grep -q 'Keep release tags semver.' "$TMP/agy-prompt" 2>/dev/null && echo has-prompt || echo no-prompt)|$([ -f "$HOME/.claude/projects/-srv-work/memory/reference_from_agy_cli.md" ] && echo wrote || echo no-write)"

  # M11: Antigravity auth refusal classifies as exit 4 (not transient exit 3)
  printf 'Authentication required. Please visit the URL to log in:\n' > "$TMP/refuse.txt"
  _memory_consolidate_parse "$TMP/refuse.txt" >/dev/null 2>&1
  echo "M11=$?"
) >"$TMP/m.out"
mv_of() { sed -n "s/^$1=//p" "$TMP/m.out"; }
eq_t "M1 Antigravity seat auto-creates 0700 store on first memory add" "0|yes|700" "$(mv_of M1)"
eq_t "M2 registry type=antigravity wins over empty home" "antigravity" "$(mv_of M2)"
eq_t "M3 consolidate --harness=antigravity exits 0" "0" "$(mv_of M3)"
eq_t "M4 USER_INPUT, PLANNER_RESPONSE text and tool markers reach distiller" "yes" "$(mv_of M4)"
eq_t "M5 metadata, thinking, tool outputs and system messages stay out" "clean" "$(mv_of M5)"
eq_t "M6 prior-atoms preface catches hand memory add from Antigravity tool_calls" "yes" "$(mv_of M6)"
eq_t "M7 ledger records each brain UUID (never 'transcript') and skips own distiller runs" "yes" "$(mv_of M7)"
eq_t "M8 exactly 2 real conversations distilled (self-run and transcript_full skipped)" "2" "$(mv_of M8)"
eq_t "M9 NEGATIVE CONTROL: --harness=claude never reads Antigravity brain logs" "isolated" "$(mv_of M9)"
eq_t "M10 default agy distiller passes probed flags + stdin prompt to --print and writes atom" \
  "0|--sandbox|--disable-slash-commands|--output-format|text|--print|has-prompt|wrote" "$(mv_of M10)"
eq_t "M11 Antigravity auth refusal parses as exit 4 (unauthed)" "4" "$(mv_of M11)"
grep -qE 'codex\|antigravity\) harg=\("--harness=\$_stype"\)' src/cmd_heartbeat.sh \
  && ok_t "M12 heartbeat passes --harness=antigravity for Antigravity seats" \
  || bad_t "M12 heartbeat does not pass --harness=antigravity"

# ==============================================================================
# 2. SETUP HISTORY / UNDO (src/cmd_agent_history.sh)
# ==============================================================================
echo "== 2. Setup history / undo on Antigravity =="
(
  # shellcheck disable=SC1090
  for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
           lib/state.sh lib/registry.sh cmd_agent_history.sh; do
    source "src/$f"
  done
  STATE_DIR="$TMP/ah-state"; mkdir -p "$STATE_DIR"
  REGISTRY="$TMP/ah-reg.json"
  printf '{"agents":{"neon":{"type":"antigravity"}}}\n' >"$REGISTRY"
  registry_read() { cat "$REGISTRY"; }
  require_root() { :; }
  require_agent() { jq -e --arg n "$1" '.agents[$n]' "$REGISTRY" >/dev/null || fail "$E_NOT_FOUND" "no agent '$1'"; }
  systemctl() { [[ "$1" == is-active ]] && echo active; return 0; }
  export AGENT_HOME_ROOT="$TMP/ah-home"
  H="$AGENT_HOME_ROOT/agent-neon"
  mkdir -p "$H/.gemini/antigravity-cli/brain/conv1" "$H/.gemini/channels/telegram" \
           "$H/.agents/skills/deploy/node_modules/dep" "$H/.claude/projects/-work/memory" "$H/work"
  set +e

  printf 'You run the billing desk.\n' >"$H/.gemini/GEMINI.md"
  printf '{"model":"gemini-4-neon","enableTelemetry":false}\n' >"$H/.gemini/antigravity-cli/settings.json"
  printf 'OAUTH-SECRET-TOKEN\n' >"$H/.gemini/antigravity-cli/antigravity-oauth-token"
  printf '{"step_index":0}\n' >"$H/.gemini/antigravity-cli/brain/conv1/transcript.jsonl"
  printf -- '---\nname: deploy\n---\nDeploy v1.\n' >"$H/.agents/skills/deploy/SKILL.md"
  printf 'dep-bytes\n' >"$H/.agents/skills/deploy/node_modules/dep/index.js"
  printf '{"allowFrom":["1234567890"]}\n' >"$H/.gemini/channels/telegram/access.json"
  printf 'TELEGRAM_BOT_TOKEN=fixture-not-a-token\n' >"$H/.gemini/channels/telegram/.env"
  printf 'memory v1\n' >"$H/.claude/projects/-work/memory/fact.md"
  printf 'work v1\n' >"$H/work/doc.txt"

  hist() { ( JSON_MODE=1; cmd_agent_history "$@" ) 2>/dev/null; }
  v1=$(hist neon --json)
  echo "H1=$(jq -c '[(.data.versions|length), .data.versions[0].changed]' <<<"$v1")"
  # Secrets, transcripts, memory, work, node_modules must NEVER be kept in history
  leaked=0
  grep -rqsE 'OAUTH-SECRET-TOKEN|TELEGRAM_BOT_TOKEN|step_index|memory v1|work v1|dep-bytes' "$STATE_DIR/agent-history" && leaked=1
  echo "H2=$leaked"

  printf 'You run billing and payroll.\n' >"$H/.gemini/GEMINI.md"
  echo "H3=$(jq -c '.data.versions[0].changed' <<<"$(hist neon --json)")"

  printf '{"model":"gemini-4-pro","enableTelemetry":false}\n' >"$H/.gemini/antigravity-cli/settings.json"
  echo "H4=$(jq -c '.data.versions[0].changed' <<<"$(hist neon --json)")"

  printf '{"model":"gemini-4-pro","enableTelemetry":true}\n' >"$H/.gemini/antigravity-cli/settings.json"
  echo "H5=$(jq -c '.data.versions[0].changed' <<<"$(hist neon --json)")"

  printf -- '---\nname: deploy\n---\nDeploy v2.\n' >"$H/.agents/skills/deploy/SKILL.md"
  echo "H6=$(jq -c '.data.versions[0].changed' <<<"$(hist neon --json)")"

  printf '{"allowFrom":["1234567890","9876543210"]}\n' >"$H/.gemini/channels/telegram/access.json"
  echo "H7=$(jq -c '.data.versions[0].changed' <<<"$(hist neon --json)")"

  # Mutate secrets/chat/memory/work before rollback — they must stay untouched
  printf 'OAUTH-ROTATED-TOKEN\n' >"$H/.gemini/antigravity-cli/antigravity-oauth-token"
  printf '{"step_index":9}\n' >"$H/.gemini/antigravity-cli/brain/conv1/transcript.jsonl"
  printf 'memory v2\n' >"$H/.claude/projects/-work/memory/fact.md"
  printf 'work v2\n' >"$H/work/doc.txt"

  rb=$(hist neon --to=1 --json)
  echo "H8=$(jq -c '[.ok, .data.matches, .data.changed]' <<<"$rb")"
  echo "H9=$(cat "$H/.gemini/GEMINI.md")|$(jq -r '.model' "$H/.gemini/antigravity-cli/settings.json")|$(jq -c '.allowFrom' "$H/.gemini/channels/telegram/access.json")|$(tail -1 "$H/.agents/skills/deploy/SKILL.md")"
  echo "H10=$(cat "$H/.gemini/antigravity-cli/antigravity-oauth-token")|$(cat "$H/.gemini/antigravity-cli/brain/conv1/transcript.jsonl")|$(cat "$H/.gemini/channels/telegram/.env")|$(cat "$H/.agents/skills/deploy/node_modules/dep/index.js")|$(cat "$H/.claude/projects/-work/memory/fact.md")|$(cat "$H/work/doc.txt")"
) >"$TMP/h.out"
hv_of() { sed -n "s/^$1=//p" "$TMP/h.out"; }
eq_t "H1 Antigravity first snapshot captures version 1" '[1,["first"]]' "$(hv_of H1)"
eq_t "H2 OAuth token, brain transcripts, channel .env, node_modules, memory and work are never kept" "0" "$(hv_of H2)"
eq_t "H3 .gemini/GEMINI.md edit recorded as instructions" '["instructions"]' "$(hv_of H3)"
eq_t "H4 .gemini/antigravity-cli/settings.json model edit recorded as model" '["model"]' "$(hv_of H4)"
eq_t "H5 .gemini/antigravity-cli/settings.json non-model edit recorded as settings" '["settings"]' "$(hv_of H5)"
eq_t "H6 .agents/skills edit recorded as skills" '["skills"]' "$(hv_of H6)"
eq_t "H7 .gemini/channels/*/access.json edit recorded as channels" '["channels"]' "$(hv_of H7)"
eq_t "H8 rollback to v1 succeeds and hashes equal" '[true,true,true]' "$(hv_of H8)"
eq_t "H9 all four Antigravity setup surfaces restored to v1" \
  'You run the billing desk.|gemini-4-neon|["1234567890"]|Deploy v1.' "$(hv_of H9)"
eq_t "H10 rotated OAuth token, brain log, .env, node_modules, memory and work untouched by rollback" \
  'OAUTH-ROTATED-TOKEN|{"step_index":9}|TELEGRAM_BOT_TOKEN=fixture-not-a-token|dep-bytes|memory v2|work v2' "$(hv_of H10)"

# ==============================================================================
# 3. PLUGIN CHAT CHANNELS (plugin_channels.sh + agent_setup.sh + 5dive-agent-start)
# ==============================================================================
echo "== 3. Plugin chat channels on Antigravity =="
(
  # shellcheck disable=SC1090
  for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
           lib/plugin_channels.sh lib/agent_setup.sh; do
    source "src/$f" 2>/dev/null
  done
  set +e
  STATE_DIR="$TMP/pc-state"; P="$STATE_DIR/plugins"; mkdir -p "$P/enabled"
  fixture() { # <key> <plugin> <enabled> <fivedive json>
    mkdir -p "$P/enabled/$1/.claude-plugin"
    jq -n --arg p "$2" --argjson f "$4" '{name:$p, version:"0.0.1", fivedive:$f}' \
      >"$P/enabled/$1/.claude-plugin/plugin.json"
    local cur='{}'; [[ -s "$P/installed.json" ]] && cur=$(cat "$P/installed.json")
    jq --arg k "$1" --arg p "$2" --argjson e "$3" \
      '.[$k] = {plugin:$p, marketplace:"m", enabled:$e, capabilities:["channel"]}' <<<"$cur" >"$P/installed.json"
  }
  fixture chatx@m chatx true '{"channel":{"name":"chatx","harnesses":["claude","antigravity"],"antigravity_adapter":"agy-server.ts","antigravity_hook":"hooks/agy-guard.ts"}}'
  mkdir -p "$P/enabled/chatx@m/hooks"
  touch "$P/enabled/chatx@m/agy-server.ts" "$P/enabled/chatx@m/hooks/agy-guard.ts"
  fixture noad@m noad true '{"channel":{"name":"noad","harnesses":["claude","antigravity"]}}'
  fixture badguard@m badguard true '{"channel":{"name":"badguard","harnesses":["antigravity"],"antigravity_adapter":"s.ts","antigravity_hook":"hooks/missing.ts"}}'
  touch "$P/enabled/badguard@m/s.ts"
  fixture climb@m climb true '{"channel":{"name":"climb","harnesses":["antigravity"],"antigravity_adapter":"../chatx@m/agy-server.ts"}}'

  plugin_channel_runs_on chatx antigravity && echo "P1=yes" || echo "P1=no"
  plugin_channel_runs_on noad antigravity && echo "P2=yes" || echo "P2=no"

  # install_channel_for_antigravity_agent accepts chatx, refuses noad
  id() { return 0; }
  ensure_bun_for_agent() { echo "bun:$1" >> "$TMP/bun.log"; return 0; }
  ( install_channel_for_antigravity_agent chatx neon "" "" ) >/dev/null 2>&1; echo "P3=$?|$(cat "$TMP/bun.log" 2>/dev/null)"
  ( install_channel_for_antigravity_agent noad neon "" "" ) >/dev/null 2>&1; echo "P4=$?"

  # 5dive-agent-start helpers: antigravity_adapter_add + antigravity_plugin_channels_sync
  eval "$(fn_of antigravity_adapter_add bin/5dive-agent-start)"
  eval "$(fn_of antigravity_plugin_channels_sync bin/5dive-agent-start)"
  export HOME="$TMP/pc-home"; mkdir -p "$HOME/.gemini/config"
  NAME=neon
  AGY_PLUGIN_ADAPTERS_JSON='{}'; AGY_PLUGIN_HOOKS_JSON='{}'
  antigravity_adapter_add chatx "$P/enabled/chatx@m"; rc=$?
  echo "P5=$rc|$(jq -r '.chatx' <<<"$AGY_PLUGIN_ADAPTERS_JSON")|$(jq -r '.chatx' <<<"$AGY_PLUGIN_HOOKS_JSON")"
  # node_modules survives refresh
  mkdir -p "$HOME/.5dive/antigravity-adapters/chatx/node_modules/x"
  touch "$P/enabled/chatx@m/updated.ts"
  AGY_PLUGIN_ADAPTERS_JSON='{}'; AGY_PLUGIN_HOOKS_JSON='{}'
  antigravity_adapter_add chatx "$P/enabled/chatx@m"
  echo "P6=$([ -d "$HOME/.5dive/antigravity-adapters/chatx/node_modules/x" ] && [ -f "$HOME/.5dive/antigravity-adapters/chatx/updated.ts" ] && echo yes || echo no)"
  # fail-closed on missing guard and path climb
  antigravity_adapter_add badguard "$P/enabled/badguard@m" 2>/dev/null; echo "P7=$?|$(jq -r '.badguard // "absent"' <<<"$AGY_PLUGIN_ADAPTERS_JSON")"
  antigravity_adapter_add climb "$P/enabled/climb@m" 2>/dev/null; echo "P8=$?"

  # sync into mcp_config.json and hooks.json preserves existing telegram/dashboard/user entries
  printf '{"mcpServers":{"telegram":{"command":"bun","args":["/tg"]},"user-mcp":{"command":"x"}}}\n' >"$HOME/.gemini/config/mcp_config.json"
  printf '{"5dive-telegram":{"Stop":[]},"user-hook":{"Stop":[]}}\n' >"$HOME/.gemini/config/hooks.json"
  antigravity_plugin_channels_sync "$HOME/.gemini/config" "$AGY_PLUGIN_ADAPTERS_JSON" "$AGY_PLUGIN_HOOKS_JSON"
  echo "P9=$(jq -c '[(.mcpServers|keys|sort), .mcpServers["5dive-plugin-chatx"].args[0]]' "$HOME/.gemini/config/mcp_config.json")|$(jq -c '[(keys|sort), .["5dive-plugin-chatx"].PreToolUse[0].hooks[0].command]' "$HOME/.gemini/config/hooks.json")"
  # removing channel prunes 5dive-plugin-* while keeping telegram/user entries
  antigravity_plugin_channels_sync "$HOME/.gemini/config" '{}' '{}'
  echo "P10=$(jq -c '.mcpServers|keys|sort' "$HOME/.gemini/config/mcp_config.json")|$(jq -c 'keys|sort' "$HOME/.gemini/config/hooks.json")"
) >"$TMP/p.out"
pv_of() { sed -n "s/^$1=//p" "$TMP/p.out"; }
eq_t "P1 plugin_channel_runs_on accepts antigravity when harnesses + antigravity_adapter are declared" "yes" "$(pv_of P1)"
eq_t "P2 NEGATIVE CONTROL: harnesses:antigravity without antigravity_adapter is refused" "no" "$(pv_of P2)"
eq_t "P3 install_channel_for_antigravity_agent accepts declared plugin channel and ensures bun" "0|bun:agent-neon" "$(pv_of P3)"
eq_t "P4 install_channel_for_antigravity_agent refuses plugin channel without adapter" "3" "$(pv_of P4)"
eq_t "P5 antigravity_adapter_add stages seat copy and records adapter + guard hook" \
  "0|$TMP/pc-home/.5dive/antigravity-adapters/chatx/agy-server.ts|$TMP/pc-state/plugins/enabled/chatx@m/hooks/agy-guard.ts" "$(pv_of P5)"
eq_t "P6 restart refreshes staged plugin files while keeping node_modules" "yes" "$(pv_of P6)"
eq_t "P7 missing guard hook fails closed and does not register channel" "1|absent" "$(pv_of P7)"
eq_t "P8 path escaping plugin dir is refused" "1" "$(pv_of P8)"
eq_t "P9 sync writes 5dive-plugin-chatx MCP server + PreToolUse hook while keeping telegram and user entries" \
  "$(printf '[["5dive-plugin-chatx","telegram","user-mcp"],"%s/pc-home/.5dive/antigravity-adapters/chatx/agy-server.ts"]|[["5dive-plugin-chatx","5dive-telegram","user-hook"],"bun %s/pc-state/plugins/enabled/chatx@m/hooks/agy-guard.ts"]' "$TMP" "$TMP")" \
  "$(pv_of P9)"
eq_t "P10 removing plugin channel prunes 5dive-plugin-* and preserves telegram and user entries" \
  '["telegram","user-mcp"]|["5dive-telegram","user-hook"]' "$(pv_of P10)"

# ==============================================================================
# 4. SELF-UPDATE FINGERPRINT (src/cmd_selfupdate.sh)
# ==============================================================================
echo "== 4. Self-update fingerprint on Antigravity =="
block="$(sed -n '/^# >>> DIVE-3172 agent payload fingerprint/,/^# <<< DIVE-3172 agent payload fingerprint/p' src/cmd_selfupdate.sh)"
maps="$(sed -n '/^declare -A SKILLS_INSTALL_DIR=(/,/^)$/p; /^declare -A TYPE_PERSONA_FILE=(/,/^)$/p' src/header.sh)"
resolver="$(sed -n '/^skills_install_dir() {/,/^}$/p; /^skills_install_dirs_all() {/,/^}$/p' src/header.sh)"
fp() { FIVEDIVE_PLUGIN_STORE="$TMP/su-store" bash -c "set -uo pipefail
$maps
$resolver
$block
_agent_payload_fingerprint \"\$1\" \"\$2\" \"\$3\"" _ "$1" "$2" "$3"; }
rn() { bash -c "set -uo pipefail
$block
_agent_restart_needed \"\$1\" \"\$2\" \"\$3\"" _ "$1" "$2" "$3"; }

FH="$TMP/su-h"; FL="$TMP/su-lib"
mkdir -p "$FH/.gemini/antigravity-cli" "$FH/.agents/skills/demo" "$FL/skills" \
         "$FL/telegram-agy/node_modules/x" "$FL/dashboard/node_modules/y" "$TMP/su-store"
printf '{"model":"gemini-4-neon"}\n' >"$FH/.gemini/antigravity-cli/settings.json"
printf '# rules\n' >"$FH/.gemini/GEMINI.md"
printf 'skill v1\n' >"$FH/.agents/skills/demo/SKILL.md"
printf 'agy v1\n' >"$FL/telegram-agy/server.ts"
printf 'dep1\n' >"$FL/telegram-agy/node_modules/x/i.js"
printf 'dash v1\n' >"$FL/dashboard/server.ts"
printf '{}\n' >"$TMP/su-store/installed.json"

b=$(fp "$FH" "$FL" antigravity)
printf '{"model":"gemini-4-pro"}\n' >"$FH/.gemini/antigravity-cli/settings.json"
a1=$(fp "$FH" "$FL" antigravity)
[[ -n "$b" && "$b" != "$a1" ]] && ok_t "S1 settings.json change moves an Antigravity seat's fingerprint" || bad_t "S1" "$b / $a1"

printf 'agy v2\n' >"$FL/telegram-agy/server.ts"
a2=$(fp "$FH" "$FL" antigravity)
[[ "$a2" != "$a1" ]] && ok_t "S2 telegram-agy update moves it (restarts seat to load update)" || bad_t "S2"

printf 'dash v2\n' >"$FL/dashboard/server.ts"
a3=$(fp "$FH" "$FL" antigravity)
[[ "$a3" != "$a2" ]] && ok_t "S3 dashboard update moves it" || bad_t "S3"

printf 'dep2\n' >"$FL/telegram-agy/node_modules/x/i.js"
a4=$(fp "$FH" "$FL" antigravity)
eq_t "S4 node_modules is not walked" "$a3" "$a4"

printf '{"p":1}\n' >"$TMP/su-store/installed.json"
a5=$(fp "$FH" "$FL" antigravity)
[[ "$a5" != "$a4" ]] && ok_t "S5 plugin store installed.json update moves it" || bad_t "S5"

c1=$(fp "$FH" "$FL" claude)
printf 'agy v3\n' >"$FL/telegram-agy/server.ts"
c2=$(fp "$FH" "$FL" claude)
eq_t "S6 NEGATIVE CONTROL: a Claude seat does not restart for a telegram-agy update" "$c1" "$c2"

rn "$a5" "$a5" antigravity \
  && bad_t "S7 Antigravity with an unchanged payload is still restarted every night" \
  || ok_t "S7 Antigravity with an unchanged payload skips restart (CLI-only night)"

echo
echo "antigravity parity (DIVE-10826): $PASS passed, $FAIL failed"
(( FAIL == 0 ))
