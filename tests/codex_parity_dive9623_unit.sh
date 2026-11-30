#!/usr/bin/env bash
# DIVE-9623 — what a Claude seat gets, a Codex seat gets too. Each arm runs the
# CODEX branch of the shipped code (extracted or sourced from src/ and bin/).
#
#   B1-B5  browser teardown: a config.toml Stop hook on a dispatcher seat, once, trusted
#   T1-T6  the team rules (team-CLAUDE.md) reach the Codex baseline, read from
#          the same file, with no rule said twice
#   E1-E8  `agent create --effort` on codex: accepted, seeded, applied once
#   P1-P8  team import keeps a codex seat's effort pin (max -> xhigh)
#   K1-K5  pack import applies a codex seat's effort and non-Claude model
#   L1-L2  the dead-poller canary covers a codex seat, from its own state dir
#   A1-A2  the crash-loop alert reads the codex seat's own access.json
#   F1-F6  self-update fingerprints a codex seat's config and its plugins
#   U1-U3  the budget alert reaches an owner on a Codex-only box
#
# Run: bash tests/codex_parity_dive9623_unit.sh   (no root, no network)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
TMP="$(mktemp -d /tmp/d9623.XXXXXX)"
trap 'rc=$?; rm -rf "$TMP"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1
START=bin/5dive-agent-start
PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
eq_t()  { if [[ "$2" == "$3" ]]; then ok_t "$1"; else bad_t "$1" "expected [$2], got [$3]"; fi; }
fn_of() { sed -n "/^$1() {/,/^}/p" "$2"; }
toml_ok() { python3 -c 'import sys, tomllib; tomllib.load(open(sys.argv[1], "rb"))' "$1" 2>/dev/null; }

# --- B: browser teardown as a Codex Stop hook (C4) ---------------------------
eval "$(grep -m1 '^CODEX_BROWSER_TEARDOWN_MARK=' "$START")"
eval "$(fn_of codex_wire_browser_teardown "$START")"
CFG="$TMP/config.toml"; HOOK="$TMP/stop-browser-teardown.sh"
printf 'approval_policy = "never"\n\n[projects."/w"]\ntrust_level = "trusted"\n' >"$CFG"
printf '#!/bin/sh\nexit 0\n' >"$HOOK"; chmod +x "$HOOK"
out=$(codex_wire_browser_teardown "$CFG" "$HOOK")
eq_t "B1 prints the hook command it wired (the dispatcher trusts exactly it)" "$HOOK" "$out"
stops=$(python3 -c 'import sys, tomllib; d=tomllib.load(open(sys.argv[1], "rb")); print(",".join(h["command"] for g in d["hooks"]["Stop"] for h in g["hooks"]))' "$CFG" 2>&1)
eq_t "B2 config.toml parses and carries it as a Stop hook" "$HOOK" "$stops"
codex_wire_browser_teardown "$CFG" "$HOOK" >/dev/null
eq_t "B3 a restart adds nothing (one marker)" "1" "$(grep -cxF "$CODEX_BROWSER_TEARDOWN_MARK" "$CFG")"
chmod -x "$HOOK"; printf 'approval_policy = "never"\n' >"$TMP/cfg2"
out=$(codex_wire_browser_teardown "$TMP/cfg2" "$HOOK")
[[ -z "$out" ]] && ! grep -qF "$CODEX_BROWSER_TEARDOWN_MARK" "$TMP/cfg2" \
  && ok_t "B4 no shared copy installed: nothing written, nothing to trust" || bad_t "B4" "out=$out"
start_src=$(cat "$START")
[[ "$start_src" == *'_trust=$(jq -c --arg c "$CODEX_TEARDOWN_CMD"'* \
   && "$start_src" == *$'if codex_dispatcher_enabled "$CHANNELS"; then\n    CODEX_TEARDOWN_CMD=$(codex_wire_browser_teardown'* ]] \
  && ok_t "B5 boot wires it on a dispatcher seat (never a pane: no one answers its trust prompt) and trusts it" \
  || bad_t "B5 boot wiring missing"

# --- T: the team rules in the Codex baseline (C5) ----------------------------
(
  # shellcheck disable=SC1091
  source src/lib/agent_setup.sh 2>/dev/null
  TEAM_CLAUDE_MD="$PWD/prompts/team-CLAUDE.md"
  doc=$(_codex_operating_baseline_doc zed)
  for want in '## Your team on this box' '5dive agent send <name> "<msg>"' '**Your owner has no terminal.**' \
              '**Never ask your owner for a token, key or password in chat.**' 'only after a second, different check' \
              '**Asked how you work?**'; do
    [[ "$doc" == *"$want"* ]] && echo "ok:$want" || echo "miss:$want"
  done
  # Every team bullet lands verbatim, or is one the baseline already words itself.
  while IFS= read -r line; do
    [[ "$line" == "- **"* ]] || continue
    case "$line" in "- **Routed your owner"*|"- **Promised a later check"*|"- **When 5dive itself blocks"*) continue ;; esac
    [[ "$doc" == *"$line"* ]] || echo "lost:${line:0:40}"
  done <"$TEAM_CLAUDE_MD"
  grep -c -- '--owner-approved' <<<"$doc" | sed 's/^/bugcount:/'
  [[ "$doc" == *'5dive:team:begin'* ]] && echo "nested-marker"
  [[ "$(tail -1 <<<"$doc")" == *'codex-operating-baseline:end'* ]] && echo "ends-ok"
  TEAM_CLAUDE_MD="$TMP/absent.md"
  doc2=$(_codex_operating_baseline_doc zed)
  [[ "$doc2" != *'## Your team on this box'* && "$doc2" == *$'automatically.\n\n## When 5dive itself fails'* ]] && echo "absent-ok"
) >"$TMP/t.out"
T=$(cat "$TMP/t.out")
[[ "$T" != *miss:* && "$T" == *ok:*'## Your team'* ]] && ok_t "T1 the baseline carries agent send, no terminal, no keys in chat, the second check" || bad_t "T1" "$T"
[[ "$T" != *lost:* ]] && ok_t "T2 every other team rule lands verbatim (one source, no drift)" || bad_t "T2" "$T"
[[ "$T" == *bugcount:1* ]] && ok_t "T3 a rule the baseline already states is not said twice" || bad_t "T3" "$T"
[[ "$T" != *nested-marker* ]] && ok_t "T4 the team block's own markers are not nested in the baseline" || bad_t "T4"
[[ "$T" == *ends-ok* ]] && ok_t "T5 the managed block still ends on its end marker" || bad_t "T5" "$T"
[[ "$T" == *absent-ok* ]] && ok_t "T6 no team file installed: the baseline is the one it was" || bad_t "T6" "$T"

# --- E: agent create --effort on codex (C6) -----------------------------------
create_says() { # <args...> -> the refusal, or PASSED when validation let it through
  ( # shellcheck disable=SC1091
    source src/header.sh; source src/lib/output.sh; source src/lib/error_codes.sh
    source src/lib/validation.sh; source src/lib/models.sh; source src/lib/agent_setup.sh
    STATE_DIR="$TMP/state"; source src/cmd_agent_create.sh; set +e
    valid_channel() { echo PASSED; exit 0; }
    cmd_create zzq "$@" ) 2>&1 | tail -1
}
eq_t "E1 --type=codex --effort=high passes validation" "PASSED" "$(create_says --type=codex --effort=high)"
case "$(create_says --type=codex --effort=max)" in *"for a codex agent"*) ok_t "E2 codex has no max: refused by name" ;; *) bad_t "E2" "$(create_says --type=codex --effort=max)" ;; esac
case "$(create_says --type=grok --effort=high)" in *"only for claude and codex"*) ok_t "E3 a harness with no effort knob is still refused" ;; *) bad_t "E3" ;; esac
eq_t "E4 claude keeps max" "PASSED" "$(create_says --type=claude --effort=max)"
grep -qF 'seed_codex_model "$name" "$_codex_model" "$byo_effort"' src/cmd_agent_create.sh \
  && ok_t "E5 create hands the effort to the codex seed" || bad_t "E5"
(
  # shellcheck disable=SC1091
  source src/lib/agent_setup.sh 2>/dev/null
  AGENT_HOME_ROOT="$TMP/homes"; mkdir -p "$AGENT_HOME_ROOT/agent-e1"
  seed_codex_model e1 gpt-x high
) 2>/dev/null
eq_t "E6 the seed carries the model then the effort" "gpt-x|high" "$(paste -sd'|' "$TMP/homes/agent-e1/.codex/.5dive-model-seed")"
apply_src=$(sed -n '/^  apply_codex_model_seed() {/,/^  }/p' "$START")
eval "$apply_src"
CH="$TMP/homes/agent-e1/.codex"
printf 'approval_policy = "never"\n\n[projects."/w"]\ntrust_level = "trusted"\n' >"$CH/config.toml"
apply_codex_model_seed "$CH"
got=$(python3 -c 'import sys, tomllib; d=tomllib.load(open(sys.argv[1], "rb")); print(d.get("model"), d.get("model_reasoning_effort"))' "$CH/config.toml" 2>&1)
[[ "$got" == "gpt-x high" && ! -e "$CH/.5dive-model-seed" ]] \
  && ok_t "E7 first start writes model_reasoning_effort (top level, valid TOML) and consumes the seed" || bad_t "E7" "$got"
printf 'gpt-y\nlow\n' >"$CH/.5dive-model-seed"; apply_codex_model_seed "$CH"
eq_t "E8 an effort already set is the seat's own: never rewritten" "1|high" \
  "$(grep -c '^model_reasoning_effort' "$CH/config.toml")|$(sed -n 's/^model_reasoning_effort = "\(.*\)"/\1/p' "$CH/config.toml")"

# --- P: team import keeps a codex seat's effort (C7) --------------------------
(
  # shellcheck disable=SC1091
  source src/lib/error_codes.sh; source src/lib/output.sh; source src/header.sh
  source src/lib/validation.sh; source src/cmd_compose.sh; set +e
  SPEC='{"defaults":{"type":"claude"},"agents":{"a":{"type":"claude","model":"opus","effort":"high"},"b":{"type":"claude","effort":"max"},"c":{"type":"claude","effort":"bogus"},"d":{"type":"claude","model":"gpt-x"}}}'
  o=$(_compose_apply_type_override "$SPEC" codex)
  echo "P1=$(jq -r '.agents.a | "\(.model) \(.effort)"' <<<"$o")"
  echo "P2=$(jq -r '.agents.b.effort' <<<"$o")"
  echo "P3=$(jq -r '.agents.c.effort' <<<"$o")"
  echo "P4=$(_compose_type_override_pins "$SPEC" codex)"
  echo "P5=$(jq -r '.agents.a.effort' <<<"$(_compose_apply_type_override "$SPEC" grok)")"
  S='{"agents":{"x":{"type":"claude","model":"sonnet","effort":"medium","prefer_type":"codex"}}}'
  _compose_prefer_account() { printf 'gpt'; }
  echo "P6=$(jq -r '.agents.x | "\(.type) \(.model) \(.effort)"' <<<"$(_compose_apply_prefer_type "$S")")"
  _compose_seat_isolation() { :; }; _compose_push_args() { :; }; _compose_role_tier() { :; }
  echo "P7=$(grep -m1 -- '^--effort=' <<<"$(_compose_create_args "$(jq -c '.agents.a' <<<"$o")" a "$TMP")")"
  echo "P8=$(grep -m1 -- '^--effort=' <<<"$(_compose_create_args '{"type":"claude","effort":"high"}' a "$TMP")")"
) >"$TMP/p.out" 2>&1
P=$(cat "$TMP/p.out")
pv() { sed -n "s/^$1=//p" <<<"$P"; }
eq_t "P1 --type=codex: the Claude model goes, the effort stays" "null high" "$(pv P1)"
eq_t "P2 a max pin becomes Codex's highest, xhigh" "xhigh" "$(pv P2)"
eq_t "P3 an effort Codex cannot read is dropped" "null" "$(pv P3)"
eq_t "P4 only pins that do not land are reported as dropped" "a, c" "$(pv P4)"
eq_t "P5 a harness with no effort knob still drops it" "null" "$(pv P5)"
eq_t "P6 a seat moved onto codex by prefer_type keeps its effort" "codex null medium" "$(pv P6)"
eq_t "P7 a plain codex seat is created with it (seeded, applied on first start)" "--effort=high" "$(pv P7)"
eq_t "P8 a claude seat's create is unchanged (its effort is set after create)" "" "$(pv P8)"

# --- K: pack import on a codex seat (C8) --------------------------------------
eval "$(fn_of _pack_codex_effort src/cmd_pack.sh)"
eval "$(fn_of _pack_codex_model src/cmd_pack.sh)"
eq_t "K1 a pack's effort lands on codex as-is" "high" "$(_pack_codex_effort high)"
eq_t "K2 max -> xhigh, nonsense -> nothing" "xhigh|" "$(_pack_codex_effort max)|$(_pack_codex_effort turbo)"
eq_t "K3 a non-Claude model id is pinned" "gpt-5.5" "$(_pack_codex_model gpt-5.5)"
eq_t "K4 a Claude alias, claude-* id or vendor/ slug is not" "||" \
  "$(_pack_codex_model opus)|$(_pack_codex_model claude-opus-5-5)|$(_pack_codex_model anthropic/claude-x)"
pack_src=$(cat src/cmd_pack.sh)
[[ "$pack_src" == *'cargs+=("--effort=$_cx_effort")'* && "$pack_src" == *'_pack_unapplied_on "$type" "$_um" "$_ue"'* ]] \
  && ok_t "K5 import hands both to create, and stops reporting them as NOT applied" || bad_t "K5"

# --- L: the dead-poller canary on a codex seat (C10) --------------------------
L_out=$(
  eval "$(fn_of _hb_poller_verdict src/cmd_heartbeat.sh)"
  eval "$(fn_of _hb_poller_liveness_sweep src/cmd_heartbeat.sh)"
  H="$TMP/lh"; mkdir -p "$H/agent-cx/.codex/channels/telegram" "$H/agent-cx/.claude/channels/telegram"
  echo '{"allowFrom":["1"]}' >"$H/agent-cx/.codex/channels/telegram/access.json"
  echo '{"allowFrom":["1"]}' >"$H/agent-cx/.claude/channels/telegram/access.json"
  touch "$H/agent-cx/.claude/channels/telegram/bot.heartbeat"            # an old Claude dir, fresh by accident
  touch -d '-20 minutes' "$H/agent-cx/.codex/channels/telegram/bot.heartbeat"
  STATE_DIR="$TMP/lstate"; mkdir -p "$STATE_DIR"; : >"$STATE_DIR/poller-liveness.alarmed"  # throttle: stop after the log
  registry_read() { echo '{"agents":{"cx":{"type":"codex"}}}'; }
  _task_agent_channel() { TASK_CH_TOKEN=t TASK_CH_ACCESS="$H/agent-$1/.claude/channels/telegram/access.json"; }
  _tg_access_state_dir() { printf '%s/%s/.%s/channels/telegram' "$H" "$1" "$2"; }
  systemctl() { [[ "$1" == is-active ]] && return 0; echo ""; }
  _hb_log() { echo "LOG $*"; }
  _hb_poller_liveness_sweep
  touch "$H/agent-cx/.codex/channels/telegram/bot.heartbeat"
  echo "--fresh"
  _hb_poller_liveness_sweep
)
# L1 also proves the read is the seat's OWN dir: the resolver stub hands back an
# old Claude dir whose beacon is fresh, so reading that one would stay silent.
[[ "$L_out" == *"LOG [poller-liveness] DEAD: cx: beacon"*"--fresh"* ]] \
  && ok_t "L1 a codex seat whose poller stopped is alarmed, read from ~/.codex" || bad_t "L1" "$L_out"
[[ "${L_out#*--fresh}" != *DEAD* ]] && ok_t "L2 a live codex poller is not" || bad_t "L2" "$L_out"

# --- A: the crash-loop alert's chats (C11) ------------------------------------
eval "$(fn_of crash_access_file "$START")"
eq_t "A1 codex: its own telegram state" "/h/.codex/channels/telegram/access.json" "$(crash_access_file codex /h)"
eq_t "A2 claude: unchanged" "/h/.claude/channels/telegram/access.json" "$(crash_access_file claude /h)"

# --- F: the nightly restart fingerprint (C12) ----------------------------------
block="$(sed -n '/^# >>> DIVE-3172 agent payload fingerprint/,/^# <<< DIVE-3172 agent payload fingerprint/p' src/cmd_selfupdate.sh)"
maps="$(sed -n '/^declare -A SKILLS_INSTALL_DIR=(/,/^)$/p; /^declare -A TYPE_PERSONA_FILE=(/,/^)$/p' src/header.sh)"
resolver="$(sed -n '/^skills_install_dir() {/,/^}$/p; /^skills_install_dirs_all() {/,/^}$/p' src/header.sh)"
fp() { FIVEDIVE_PLUGIN_STORE="$TMP/store" bash -c "set -uo pipefail
$maps
$resolver
$block
_agent_payload_fingerprint \"\$1\" \"\$2\" \"\$3\"" _ "$1" "$2" "$3"; }
rn() { bash -c "set -uo pipefail
$block
_agent_restart_needed \"\$1\" \"\$2\" \"\$3\"" _ "$1" "$2" "$3"; }
FH="$TMP/fh"; FL="$TMP/flib"; mkdir -p "$FH/.codex" "$FL/skills" "$FL/telegram-codex/node_modules/x" "$TMP/store"
echo 'model = "a"' >"$FH/.codex/config.toml"; echo 'agents' >"$FH/.codex/AGENTS.md"
echo 'v1' >"$FL/telegram-codex/server.ts"; echo 'dep' >"$FL/telegram-codex/node_modules/x/i.js"; echo '{}' >"$TMP/store/installed.json"
b=$(fp "$FH" "$FL" codex)
echo 'model = "b"' >"$FH/.codex/config.toml"; a1=$(fp "$FH" "$FL" codex)
[[ -n "$b" && "$b" != "$a1" ]] && ok_t "F1 a config.toml change moves a codex seat's fingerprint" || bad_t "F1" "$b / $a1"
echo 'v2' >"$FL/telegram-codex/server.ts"; a2=$(fp "$FH" "$FL" codex)
[[ "$a2" != "$a1" ]] && ok_t "F2 a telegram-codex update moves it (the restart that ships the plugin)" || bad_t "F2"
echo 'dep2' >"$FL/telegram-codex/node_modules/x/i.js"; a3=$(fp "$FH" "$FL" codex)
eq_t "F3 node_modules is not walked" "$a2" "$a3"
echo '{"p":1}' >"$TMP/store/installed.json"; a4=$(fp "$FH" "$FL" codex)
[[ "$a4" != "$a3" ]] && ok_t "F4 a channel plugin update in the store moves it" || bad_t "F4"
c1=$(fp "$FH" "$FL" claude); echo 'v3' >"$FL/telegram-codex/server.ts"; c2=$(fp "$FH" "$FL" claude)
eq_t "F5 a claude seat does not restart for the codex plugin" "$c1" "$c2"
rn "$a4" "$a4" codex && bad_t "F6 codex with an unchanged payload is still restarted every night" || ok_t "F6 codex with an unchanged payload is skipped"

# --- U: budget alert on a Codex-only box (C13) ---------------------------------
U_out=$(
  eval "$(fn_of usage_resolve_owner_channel src/cmd_usage.sh)"
  _task_owner_channel() { return 1; }
  _task_agent_channel() { TASK_CH_TOKEN=""; [[ "$1" == cx || "$1" == cl ]] && { TASK_CH_TOKEN="tok-$1"; return 0; }; return 1; }
  registry_read() { echo '{"agents":{"cx":{"type":"codex"},"gk":{"type":"grok"}}}'; }
  usage_resolve_owner_channel && echo "U1=$TASK_CH_TOKEN" || echo "U1=none"
  registry_read() { echo '{"agents":{"cx":{"type":"codex"},"cl":{"type":"claude"}}}'; }
  usage_resolve_owner_channel && echo "U2=$TASK_CH_TOKEN" || echo "U2=none"
  registry_read() { echo '{"agents":{"gk":{"type":"grok"}}}'; }
  usage_resolve_owner_channel && echo "U3=$TASK_CH_TOKEN" || echo "U3=none"
)
uv() { sed -n "s/^$1=//p" <<<"$U_out"; }
eq_t "U1 a Codex-only box: the codex seat's chat" "tok-cx" "$(uv U1)"
eq_t "U2 a mixed box still prefers a claude seat" "tok-cl" "$(uv U2)"
eq_t "U3 no claude or codex seat: nothing" "none" "$(uv U3)"

echo
echo "codex parity (DIVE-9623): $PASS passed, $FAIL failed"
(( FAIL == 0 ))
