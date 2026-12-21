#!/usr/bin/env bash
# DIVE-11117: a seat's human gate reached nobody while the seat was told the
# owner was asked. Two causes, one symptom; this harness grades all three fixes.
#
#   S  `secret write` over an existing connector file keeps its owner, mode and
#      ACL (getfacl before == after). A rotated telegram-<seat>.env used to come
#      back 600 with no ACL, so the seat could not read its own bot token.
#      Controls: a NEW file still lands 600 with no reader added; world bits are
#      never carried over.
#   G  file time: a filer outside the org chart (absent-from-org), nobody above it
#      paired, and the gate's stamped owner has a bot that reaches them -> the
#      ping goes through that bot. Controls: a bot whose allowFrom lacks the
#      person is never chosen, and then the delivery row names the gate owner as
#      unreachable; a filer whose OWN token is present but unreadable is handed
#      to root, not logged "no paired channel"; `task need` tells the filer
#      "NOBODY WILL BE PINGED" when no route exists, and not when one does.
#   T  tier 1: an unrouted tier-1 gate with no confirmed ping is counted by
#      doctor's gate-owner-delivery, sent by the heartbeat's first-ping pass, and
#      reminded (not backed off) when no org lead resolves. Control: a ROUTED
#      tier-1 gate is the lead's and is in none of them.
# Isolation: src/ sourced into a throwaway STATE_DIR and connectors dir; the Bot
# API post and the privileged re-send are stubbed at the last hop. No root, no
# network. Run: bash tests/dive11117_gate_reach_unit.sh
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; [[ -n "${TMP:-}" && -d "$TMP" ]] && { chmod -R u+rwX "$TMP" 2>/dev/null; rm -rf -- "$TMP"; }; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 1
SRC=src
TMP=$(mktemp -d /tmp/dive11117-unit.XXXXXX)
export FIVEDIVE_CONNECTOR_DIR="$TMP/connectors"
mkdir -p "$FIVEDIVE_CONNECTOR_DIR"

# shellcheck disable=SC1090
for f in header.sh lib/error_codes.sh lib/output.sh lib/validation.sh \
         lib/agent_setup.sh lib/state.sh lib/audit.sh lib/registry.sh \
         lib/tasks_db.sh lib/actor.sh lib/runs.sh cmd_task.sh cmd_org.sh cmd_agent.sh \
         cmd_secret.sh cmd_doctor.sh cmd_heartbeat.sh; do
  source "$SRC/$f"
done
. "$(dirname "${BASH_SOURCE[0]}")/lib/gate_seam.sh" \
  || printf 'gate seam: UNRESOLVED (tests/lib/gate_seam.sh not reachable)\n' >&2
set +e
CONNECTORS_DIR="$FIVEDIVE_CONNECTOR_DIR"
STATE_DIR="$TMP"; TASKS_DIR="$TMP/tasks"; TASKS_DB="$TMP/tasks/tasks.db"
mkdir -p "$TASKS_DIR"
export FIVEDIVE_NO_HUMAN_SEND=1 FIVEDIVE_GATE_NOTIFY_LOG="$TMP/gate-notify.log"
: >"$FIVEDIVE_GATE_NOTIFY_LOG"
export FIVEDIVE_GATE_RENAG_LOCK="$TMP/renag.lock"
JSON_MODE=0
tasks_db_init; _tasks_db_migrate 2>/dev/null

PASS=0; FAIL=0
ok_t()  { PASS=$((PASS+1)); printf 'ok   - %s\n' "$1"; }
bad_t() { FAIL=$((FAIL+1)); printf 'FAIL - %s\n   %s\n' "$1" "${2:-}"; }
check() { if eval "$2"; then ok_t "$1"; else bad_t "$1" "${3:-}"; fi; }
# The delivery log escapes spaces (printf %q); read it plain.
logtxt() { sed 's/\\//g' "$FIVEDIVE_GATE_NOTIFY_LOG"; }

audit_log() { :; }
local_only_on() { return 1; }
box_is_chat_only() { return 1; }
_task_human_send_allowed() { return 0; }
HBLOG="$TMP/hb.log"; : >"$HBLOG"
_hb_log() { printf '%s\n' "$*" >>"$HBLOG"; }

# ════ S. secret write keeps the file's readers ═══════════════════════════════
require_root() { :; }
_secret_write_done() { :; }
SECRET_WRITE_LOCK="$TMP/secret.lock"
acl_of() { getfacl -p "$1" 2>/dev/null | grep -v '^# file:'; }
T="$CONNECTORS_DIR/telegram-dev.env"
printf 'TELEGRAM_BOT_TOKEN=111:OLD\n' >"$T"
chmod 640 "$T"
setfacl -m u:root:r "$T" 2>/dev/null
before=$(acl_of "$T"); mode_before=$(stat -c %a "$T"); own_before=$(stat -c %U:%G "$T")
check 'S0 precondition: the fixture carries an extended ACL entry' '[[ "$before" == *"user:root:r--"* ]]' "$before"
printf '222:NEW\n' | _secret_write TELEGRAM_BOT_TOKEN --connector=telegram-dev >/dev/null 2>&1
after=$(acl_of "$T")
check 'S1 the rotated value landed' '[[ "$(cat "$T")" == "TELEGRAM_BOT_TOKEN=222:NEW" ]]' "$(cat "$T" 2>&1)"
check 'S2 getfacl before == after (the seat keeps read on its own token)' '[[ "$before" == "$after" ]]' "before=[$before] after=[$after]"
check 'S3 mode and owner kept' '[[ "$(stat -c %a "$T")" == "$mode_before" && "$(stat -c %U:%G "$T")" == "$own_before" ]]' "$(stat -c '%a %U:%G' "$T")"

N="$CONNECTORS_DIR/telegram-fresh.env"
printf '333:FIRST\n' | _secret_write TELEGRAM_BOT_TOKEN --connector=telegram-fresh >/dev/null 2>&1
check 'S4 control: a NEW connector file lands 600' '[[ "$(stat -c %a "$N")" == 600 ]]' "$(stat -c %a "$N" 2>&1)"
check 'S5 control: and no reader is added to it' '! grep -q "^user:[a-z]" <<<"$(acl_of "$N")"' "$(acl_of "$N")"

W="$CONNECTORS_DIR/telegram-wide.env"
printf 'TELEGRAM_BOT_TOKEN=444:OLD\n' >"$W"; chmod 644 "$W"
printf '555:NEW\n' | _secret_write TELEGRAM_BOT_TOKEN --connector=telegram-wide >/dev/null 2>&1
check 'S6 control: world-read is never carried over (644 -> 640)' '[[ "$(stat -c %a "$W")" == 640 ]]' "$(stat -c %a "$W")"

# ════ G. file-time delivery reaches the gate owner's bot ═════════════════════
# Channels live under $TMP/home/agent-<name>; real _task_agent_channel and
# _task_agent_paired read them through this one seam.
_tg_access_state_dir() { printf '%s/home/%s/.%s/channels/telegram' "$TMP" "$1" "$2"; }
pair() { # agent allowFrom-chat
  mkdir -p "$TMP/home/agent-$1/.claude/channels/telegram"
  printf '{"allowFrom":["%s"]}' "$2" >"$TMP/home/agent-$1/.claude/channels/telegram/access.json"
  printf 'TELEGRAM_BOT_TOKEN=tok-%s\n' "$1" >"$CONNECTORS_DIR/telegram-$1.env"
}
POSTS="$TMP/posts"; : >"$POSTS"
_task_post_owner_target() { # token chat thread text access markup ids
  printf '%s|%s|%s\n' "$7" "$2" "${TASK_CH_AGENT:-}" >>"$POSTS"
  _task_gate_delivery_log ok "$7" "$2" 901 "confirmed Bot API send (stub)"
  TASK_SEND_DELIVERED=1 TASK_SEND_MESSAGE_IDS=901 TASK_SEND_TARGETS="$2"
}
ESC="$TMP/escalate"; : >"$ESC"
_task_gate_escalate_via_sudo() { printf '%s\n' "$1" >>"$ESC"; return 0; }
_task_secret_send_via_root() { return 1; }

# main is the coordinator and has NO bot; mailer is outside the chart.
db "INSERT INTO agents_org (name,reports_to,role) VALUES ('main',NULL,'coordinator');"
db "INSERT INTO humans (id,telegram_id) VALUES ('lodar','1234567890');"
db "INSERT INTO human_agents (human_id,agent) VALUES ('lodar','helper');" 2>/dev/null \
  || db "INSERT INTO human_agents (human_id,agent,created_at) VALUES ('lodar','helper',datetime('now'));"
pair helper 1234567890
mkgate() { # ident filer tier [routed] [asked modifier] [type]
  db "INSERT INTO tasks (ident,title,status,priority,assignee,created_by,gate_filed_by,human_owner)
      VALUES ($(sqlq "$1"),'reach fixture','blocked','high',$(sqlq "$2"),$(sqlq "$2"),$(sqlq "$2"),'lodar');"
  db "UPDATE tasks SET need_asked_at=datetime('now','${5:-+0 seconds}'), need_type='${6:-approval}',
        ask='may I ship the change', tier=$3, routed_reviewer=$( [[ -n "${4:-}" ]] && sqlq "$4" || echo NULL )
      WHERE ident=$(sqlq "$1");"
}
id_of() { db "SELECT id FROM tasks WHERE ident=$(sqlq "$1");"; }
deliver() { # ident filer
  TASK_GATE_FILER="$2" _task_need_notify_deliver_now "$1" approval "may I ship the change" "" "" >/dev/null 2>"$TMP/deliver.err"
}

mkgate DIVE-101 mailer 1
check 'G0 precondition: the filer is absent from the org chart' '[[ "$(_task_filer_chain_shape mailer)" == absent-from-org ]]'
deliver DIVE-101 mailer; rc=$?
check 'G1 the ping reaches the gate owner chat through the owner bot' \
  '[[ $rc -eq 0 ]] && grep -qx "$(id_of DIVE-101)|1234567890|helper" "$POSTS"' "rc=$rc posts=[$(cat "$POSTS")] err=[$(cat "$TMP/deliver.err")]"
check 'G2 and no "no paired channel" row is written for it' \
  'grep -q "tasks=DIVE-101 .*result=ok\|result=ok tasks=DIVE-101 " <<<"$(logtxt)" && ! grep -q "no paired channel" <<<"$(grep "tasks=DIVE-101 " <<<"$(logtxt)")"' "$(logtxt)"
check 'G3 the receipt is stamped (gate_pinged_at set)' \
  '[[ -n "$(db "SELECT gate_pinged_at FROM tasks WHERE ident=\"DIVE-101\";")" ]]'

# Control: the owner is NOT on helper's allowFrom -> never chosen, and the row says why.
printf '{"allowFrom":["999"]}' >"$TMP/home/agent-helper/.claude/channels/telegram/access.json"
: >"$POSTS"
mkgate DIVE-102 mailer 1
deliver DIVE-102 mailer; rc=$?
check 'G4 control: a bot the owner is not on is never chosen (rc 3, nothing posted)' \
  '[[ $rc -eq 3 && ! -s "$POSTS" ]]' "rc=$rc posts=[$(cat "$POSTS")]"
check 'G5 and the unnotified row names the gate owner as unreachable' \
  'grep -q "gate owner lodar has no bot" <<<"$(grep "tasks=DIVE-102 " <<<"$(logtxt)" | grep "no paired channel for filer mailer")"' "$(logtxt | tail -3)"
check 'G6 the read-only preview agrees: no route' '! _task_gate_reach_preview "$(id_of DIVE-102)" mailer'
printf '{"allowFrom":["1234567890"]}' >"$TMP/home/agent-helper/.claude/channels/telegram/access.json"
check 'G7 the read-only preview finds the owner bot once it reaches them' '_task_gate_reach_preview "$(id_of DIVE-102)" mailer'

# The filer's OWN token, present but unreadable (the stripped rotation): handed to root.
pair seata 555
mkdir -p "$TMP/home/agent-seata/.claude/channels/telegram"
chmod 000 "$CONNECTORS_DIR/telegram-seata.env"
db "INSERT INTO agents_org (name,reports_to,role) VALUES ('seata','main',NULL);"
db "DELETE FROM human_agents;"
: >"$ESC"
mkgate DIVE-103 seata 2
deliver DIVE-103 seata; rc=$?
check 'G8 an unreadable OWN token is handed to the privileged re-send' \
  '[[ $rc -eq 0 ]] && grep -qx DIVE-103 "$ESC"' "rc=$rc esc=[$(cat "$ESC")] err=[$(cat "$TMP/deliver.err")]"
check 'G9 and is not logged "no paired channel"' \
  '! grep -q "no paired channel" <<<"$(grep "tasks=DIVE-103 " <<<"$(logtxt)")"' "$(logtxt | tail -2)"
chmod 600 "$CONNECTORS_DIR/telegram-seata.env"

# `task need` itself: the filer's OK line when nobody can be reached.
. "$(dirname "${BASH_SOURCE[0]}")/lib/actor_seam.sh" 2>/dev/null && actor_seam_as mailer
task_need_notify() { TASK_SEND_TARGETS=""; TASK_SEND_DELIVERED=0; return 0; }   # held: the child would deliver later
registry_read() { printf '%s\n' '{"agents":{"mailer":{"type":"claude"}}}'; }
agent_tier() { printf 'admin\n'; }
need_ok() { # ident
  db "INSERT INTO tasks (ident,title,status,created_by,human_owner) VALUES ($(sqlq "$1"),'need fixture','todo','mailer','lodar');"
  cmd_task_need "$1" --from=mailer --type=approval --tier=1 --ask="may I rename the team channel?" --recommend=yes 2>"$TMP/need.err" | grep -m1 '^OK — '
}
# An empty chart: no lead resolves, so the gate is NOT ROUTED and sits on lodar.
db "DELETE FROM agents_org;"
printf '{"allowFrom":["999"]}' >"$TMP/home/agent-helper/.claude/channels/telegram/access.json"
db "INSERT INTO human_agents (human_id,agent) VALUES ('lodar','helper');" 2>/dev/null
line=$(need_ok DIVE-104)
check 'G10 no route: task need tells the filer NOBODY WILL BE PINGED' \
  '[[ "$line" == *"NOBODY WILL BE PINGED"* ]]' "line=[$line] err=[$(tail -5 "$TMP/need.err")]"
printf '{"allowFrom":["1234567890"]}' >"$TMP/home/agent-helper/.claude/channels/telegram/access.json"
line=$(need_ok DIVE-105)
check 'G11 control: with the owner bot reachable it does not say so' \
  '[[ -n "$line" && "$line" != *"NOBODY WILL BE PINGED"* ]]' "line=[$line] err=[$(tail -5 "$TMP/need.err")]"

# ════ T. tier 1 in the doctor, the first-ping pass and the no-lead re-nag ════
db "DELETE FROM tasks; DELETE FROM agents_org;"
BATCH="$TMP/batch"; : >"$BATCH"
_hb_gate_renag_batch() { printf '%s|%s\n' "$2" "$3" >>"$BATCH"; }
_hb_gate_renag_agent_rail() { printf 'rail|%s|%s\n' "$1" "$2" >>"$BATCH"; return 0; }
_task_resolve_gate_notifier() { return 1; }

mkgate DIVE-201 mailer 1 ""     "-2 hours"
mkgate DIVE-202 mailer 1 "main" "-3 hours"
DOCTOR_CHECKS='[]'
doctor_check_gate_owner_delivery
msg=$(jq -r '.[] | select(.name=="gate-owner-delivery") | .message' <<<"$DOCTOR_CHECKS")
check 'T1 doctor counts an unrouted tier-1 gate with no confirmed ping' '[[ "$msg" == *DIVE-201* ]]' "$msg"
check 'T2 control: a ROUTED tier-1 gate is not counted' '[[ "$msg" != *DIVE-202* ]]' "$msg"

db "DELETE FROM tasks;"; : >"$BATCH"
export _5DIVE_GATE_UNDO_WINDOW_SECS=5; _HB_GATE_FIRST_PING_MARGIN_SECS=1
mkgate DIVE-211 mailer 1 ""     "-5 minutes"
mkgate DIVE-212 mailer 1 "main" "-5 minutes"
_hb_gate_held_first_ping_sweep
check 'T3 the first-ping pass sends a lost tier-1 ping' 'grep -q "$(id_of DIVE-211)" "$BATCH"' "batch=[$(cat "$BATCH")] hb=[$(tail -3 "$HBLOG")]"
check 'T4 control: not a routed tier-1 gate' '! grep -q "\b$(id_of DIVE-212)\b" "$BATCH"' "batch=[$(cat "$BATCH")]"

db "DELETE FROM tasks;"; : >"$BATCH"
export FIVEDIVE_GATE_RENAG=1
mkgate DIVE-221 mailer 1 "" "-2 hours"
_hb_gate_renag_sweep_locked >/dev/null 2>&1
check 'T5 the re-nag reminds an unrouted tier-1 gate with no org lead' \
  'grep -q "^$(id_of DIVE-221)|paired human" "$BATCH"' "batch=[$(cat "$BATCH")] hb=[$(tail -3 "$HBLOG")]"
check 'T6 instead of backing it off as "no org lead"' \
  '[[ -z "$(db "SELECT gate_renag_failed_at FROM tasks WHERE ident=\"DIVE-221\";")" ]]'

echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
