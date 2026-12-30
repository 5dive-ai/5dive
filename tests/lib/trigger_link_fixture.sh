# shellcheck shell=bash
# DIVE-12113: the fixture trigger_link_unit.sh and trigger_link_retry_unit.sh
# share: the built CLI on a throwaway STATE_DIR, and helpers to make a link
# webhook, call it and read the task. Source it from the repo root.
# shellcheck disable=SC2034 # the sourcing test reads LINK, NEW and DB

P=0 F=0 S=0
chk(){ if [[ "$2" == "$3" ]]; then P=$((P+1)); printf 'ok   - %s\n' "$1"; else F=$((F+1)); printf 'FAIL: %s (want=%s got=%s)\n' "$1" "$2" "$3"; fi; }
summary(){ printf 'PASS=%s FAIL=%s SKIP=%s\n' "$P" "$F" "$S"; }
bail(){ S=$((S+1)); printf 'SKIP: %s\n' "$1"; summary; exit 0; }
for b in python3 jq sqlite3 flock install; do command -v "$b" >/dev/null 2>&1 || bail "$b unavailable"; done

TMP="$(mktemp -d "${TMPDIR:-/tmp}/trigger-link.XXXXXX")"
FIVE="$TMP/5dive"
BUILD_OUT="$FIVE" bash build.sh >/dev/null 2>&1 || bail "could not build 5dive"
export STATE_DIR="$TMP/state"
export FIVE_TRIGGER_CADDYFILE="$TMP/no-caddyfile"
fixture_box_verify_policy always || exit 1
mkdir -p "$STATE_DIR/tasks"
"$FIVE" board --json >/dev/null 2>&1 || bail "could not initialize isolated task store"
DB="$STATE_DIR/tasks/tasks.db"
# Waits for a writer's lock: without it a locked read prints nothing (DIVE-12113).
sq(){ sqlite3 -cmd '.timeout 10000' "$DB" "$1"; }
sq "INSERT INTO agents_org(name,role,title) VALUES ('alpha','engineering','Alpha engineer');"
tasks_now(){ sq 'SELECT COUNT(*) FROM tasks;'; }
body_of(){ sq "SELECT body FROM tasks WHERE ident='$(jq -r '.data.task // empty' "$1")';"; }
title_of(){ sq "SELECT title FROM tasks WHERE ident='$(jq -r '.data.task // empty' "$1")';"; }
has(){ [[ "$1" == *"$2"* ]] && echo 1 || echo 0; }

LINK='0a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f9'
NEW='ffeeddccbbaa99887766554433221100ffeeddccbbaa99887766554433221100'
add(){ local n="$1" sec="$2"; shift 2; printf '%s\n' "$sec" | "$FIVE" trigger add webhook --name="$n" --event='*' --assignee=alpha --secret-from-stdin --json "$@"; }
# recv <trigger> <payload> <link secret> [flags]
recv(){ local t="$1" p="$2" sec="$3"; shift 3; printf '%s\n' "$sec" | "$FIVE" trigger receive "$t" --payload-file="$p" --link-from-stdin --json "$@"; }

form(){ python3 - "$@" <<'PY'
import sys
from urllib.parse import urlencode
out, *kv = sys.argv[1:]
open(out, "w").write(urlencode([tuple(x.split("=", 1)) for x in kv]))
PY
}
