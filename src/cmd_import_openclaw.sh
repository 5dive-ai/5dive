# DIVE-12212: `agent import --from-openclaw=<folder> --as=<name>` — a new Claude
# Code agent from an OpenClaw that was set up WITHOUT 5dive, on the same server.
#
# `agent switch` moves an OpenClaw agent that already runs on 5dive, in place.
# This is for the other one: its files sit in some account's ~/.openclaw, so
# they are an INPUT here, never the agent's own home.
#
#   1. read      _oc_reader runs with the CALLER's rights (lib/board_hop.sh), so
#                sudo on 5dive never opens somebody else's folder. It opens no
#                link and changes nothing: a SQLite file is read from a private
#                copy, because even a read-only open can write beside it. It
#                prints one tar.gz: the files that move, laid out like a home
#                (.openclaw/workspace, .openclaw/skills), and import.json.
#   2. refuse    everything that can be refused is, before anything is made.
#   3. create    `agent create --stopped`, the one path that makes an agent.
#   4. convert   the switch's own converters (cmd_agent_switch.sh), pointed at
#                the unpacked copy through SWITCH_SRC_HOME.
#   5. start.
#
# Where a stock OpenClaw keeps things, read off a real 2026.12.25 (2026-12-31):
#   roster     openclaw.json agents.entries (older: agents.list), a workspace each
#   bot token  channels.telegram[.accounts.<id>].botToken: text, or a reference
#              {"source":"store","id":X} -> state/openclaw.sqlite
#              secret_store_entries.name = X; or .tokenFile; or .env
#   allowed    channels.telegram.allowFrom, AND everybody paired with a code, who
#              is only in channel_pairing_allow_entries (older: credentials/
#              telegram[-<account>]-allowFrom.json)
#   jobs       cron_jobs (older: cron/jobs.json)
#   gateway    systemd --user openclaw-gateway.service; its command line says
#              openclaw/dist/index.js and not "gateway"

# The reader, as text: it is run by another account, which has no path to it.
_oc_reader() {
  cat <<'PY'
import io, json, os, re, shutil, sqlite3, stat, sys, tarfile, tempfile

MAX_FILE, MAX_ALL = 20 << 20, 200 << 20
src, want = sys.argv[1], sys.argv[2]
# "people": only print who may write to the default bot, one id per line, for
# `agent switch`. Which agent and which folder do not matter then.
people = sys.argv[3:] == ["people"]


def stop(code, msg):
    sys.stderr.write(msg + "\n")
    sys.exit(code)


src = os.path.abspath(src)
if os.path.basename(src) != ".openclaw" and os.path.lexists(os.path.join(src, ".openclaw")):
    src = os.path.join(src, ".openclaw")
if os.path.islink(src):
    stop(4, f"{src} is a link. Give the real folder")
if not os.path.isdir(src):
    stop(2, f"no OpenClaw folder at {src}, or your account cannot see it")
if not os.access(src, os.R_OK | os.X_OK):
    stop(2, f"your account cannot read {src}. Run this from the account OpenClaw runs in")

links = []


def read(root, rel):
    """One regular file under root, opened part by part so that no link is followed."""
    fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        parts = [p for p in rel.split("/") if p not in ("", ".")]
        if not parts or ".." in parts:
            return None
        for i, part in enumerate(parts):
            last = i == len(parts) - 1
            flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | (0 if last else os.O_DIRECTORY)
            try:
                nxt = os.open(part, flags, dir_fd=fd)
            except OSError:
                here = os.path.join(root, *parts[: i + 1])
                if os.path.islink(here) and here not in links:
                    links.append(here)
                return None
            os.close(fd)
            fd = nxt
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            return None
        if st.st_size > MAX_FILE:
            stop(5, f"{os.path.join(root, rel)} is larger than 20 MB")
        out = b""
        while True:
            chunk = os.read(fd, 1 << 20)
            if not chunk:
                return out
            out += chunk
    finally:
        os.close(fd)


def text(root, rel):
    b = read(root, rel)
    return b.decode("utf-8", "replace") if b is not None else ""


JSON5 = re.compile(r'''"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|//[^\n]*|/\*.*?\*/|,(?=(?:\s|//[^\n]*|/\*.*?\*/)*[}\]])|[A-Za-z_$][\w$]*(?=\s*:)''', re.S)


def plain(m):
    t = m.group(0)
    if t[0] == '"':
        return t
    if t[0] == "'":
        return json.dumps(re.sub(r"\\(['\\])", r"\1", t[1:-1]))
    return " " if t[0] in "/," else json.dumps(t)


def loads(t):
    # openclaw.json is JSON5 once a person edited it: comments, trailing commas,
    # bare names, single quotes. A string is matched first, so none is cut.
    for v in (t, None):
        try:
            return json.loads(JSON5.sub(plain, t) if v is None else v)
        except ValueError:
            pass
    return None


# Settings that are there and cannot be read are never "no settings": they may be
# what closes the bot to people.
raw = read(src, "openclaw.json")
if raw is None and os.path.lexists(os.path.join(src, "openclaw.json")):
    stop(5, f"could not read {src}/openclaw.json. 5dive needs the real file there, not a link to it")
conf = loads(raw.decode("utf-8", "replace")) if raw is not None else {}
if not isinstance(conf, dict):
    stop(5, f"could not read {src}/openclaw.json. Is it valid?")


def sub(d, *keys):
    for k in keys:
        d = d.get(k) if isinstance(d, dict) else None
    return d if isinstance(d, dict) else {}


# ---- which agent
agents = {}
for k, v in sub(conf, "agents", "entries").items():
    agents[k] = v if isinstance(v, dict) else {}
listed = (conf.get("agents") or {}).get("list") if isinstance(conf.get("agents"), dict) else None
default = None
for v in listed if isinstance(listed, list) else []:
    if isinstance(v, dict) and v.get("id"):
        agents.setdefault(v["id"], v)
        if v.get("default"):
            default = v["id"]
for k, v in agents.items():
    if v.get("default") is True:
        default = k
if not agents:
    agents = {"main": {}}
if default is None:
    default = "main" if "main" in agents else next(iter(agents))
if want:
    if want not in agents:
        stop(3, f"no OpenClaw agent named '{want}' there. It has: {', '.join(agents)}")
elif len(agents) == 1:
    want = next(iter(agents))
elif people:
    want = default
else:
    stop(3, f"this OpenClaw has {len(agents)} agents: {', '.join(agents)}. Bring one per run: add --openclaw-agent=<one of them>")

# ---- its workspace: the folder in the settings, or the same folder beside
# openclaw.json when the whole .openclaw was copied from somewhere else.
home = os.path.dirname(src)
base = sub(conf, "agents", "defaults").get("workspace")
ws = agents[want].get("workspace")
if not isinstance(ws, str) or not ws:
    if want == default:
        ws = base if isinstance(base, str) and base else os.path.join(src, "workspace")
    elif isinstance(base, str) and base:
        ws = os.path.join(base, want)
    else:
        ws = os.path.join(src, f"workspace-{want}")
if ws == "~" or ws.startswith("~/"):
    ws = home + ws[1:]
if not os.path.isabs(ws):
    ws = os.path.join(src, ws)
if "/.openclaw/" in ws:
    beside = os.path.join(src, ws.split("/.openclaw/", 1)[1])
    if os.path.isdir(beside):
        ws = beside
ws = os.path.normpath(ws)
if os.path.islink(ws) and not people:
    stop(4, f"the agent's folder {ws} is a link. Give 5dive an OpenClaw with a real folder")
if not people and (not os.path.isdir(ws) or not os.access(ws, os.R_OK | os.X_OK)):
    stop(2, f"the agent's folder {ws} is not there, or your account cannot read it")

# ---- the database, from a copy
rows = {"allow": [], "jobs": [], "secret": {}}
tmp = tempfile.mkdtemp()
try:
    have = False
    for end in ("", "-wal"):
        b = None
        p = os.path.join(src, "state", "openclaw.sqlite" + end)
        if os.path.isfile(p) and not os.path.islink(p) and not os.path.islink(os.path.dirname(p)):
            with open(p, "rb") as f, open(os.path.join(tmp, "s.sqlite" + end), "wb") as o:
                shutil.copyfileobj(f, o)
            have = have or end == ""
    if have:
        db = sqlite3.connect(os.path.join(tmp, "s.sqlite"))

        def ask(q, args=()):
            try:
                return db.execute(q, args).fetchall()
            except sqlite3.Error:
                return []

        rows["allow"] = ask("SELECT account_id, entry FROM channel_pairing_allow_entries WHERE channel_key = 'telegram'")
        rows["jobs"] = ask("SELECT job_json, enabled FROM cron_jobs ORDER BY sort_order")
        rows["secret"] = dict(ask("SELECT name, value FROM secret_store_entries WHERE deleted_at_ms IS NULL"))
        db.close()
finally:
    shutil.rmtree(tmp, ignore_errors=True)

# ---- its bot: the account its binding names, else the default one
tg = sub(conf, "channels", "telegram")
accounts = sub(tg, "accounts")
account, bound = "default", want == default
for b in conf.get("bindings") if isinstance(conf.get("bindings"), list) else []:
    m = b.get("match") if isinstance(b, dict) and isinstance(b.get("match"), dict) else {}
    if m.get("channel") == "telegram" and not m.get("peer"):
        if b.get("agentId") == want:
            bound = True
            account = m.get("accountId") if m.get("accountId") not in (None, "", "*") else "default"
            break
        if want == default and m.get("accountId") in (None, "", "*", "default"):
            bound = False   # another agent answers on the default bot
if people:
    account, bound = "default", True


def name_of(k):
    """An account's name as OpenClaw compares it: "Default" and "default!" are both "default", "default-" is not."""
    k = str(k).strip().lower()
    return k if re.fullmatch(r"[a-z0-9][a-z0-9_-]{0,63}", k) else re.sub(r"[^a-z0-9_-]+", "-", k).strip("-")[:64]


acct_key = account if account in accounts else next((k for k in accounts if name_of(k) == name_of(account)), account)
acct = sub(accounts, acct_key)


def env(name):
    val = ""
    for line in text(src, ".env").splitlines():
        m = re.match(r"\s*(?:export\s+)?" + re.escape(name) + r"\s*=\s*(.*?)\s*$", line)
        if m:
            val = m.group(1).strip("\"'")
    return val


token, unread = "", False


def value(v):
    if isinstance(v, str) and v:
        m = re.fullmatch(r"\$\{([A-Za-z_][A-Za-z0-9_]*)\}", v)
        return env(m.group(1)) if m else v
    if isinstance(v, dict) and v.get("source") == "store":
        got = rows["secret"].get(v.get("id"))
        return got if isinstance(got, str) else ""
    if isinstance(v, dict) and v.get("source") == "env":
        return env(str(v.get("id")))
    return ""


if bound:
    # The top-level bot belongs to the default account only.
    for d in [acct] + ([tg] if account == "default" else []):
        if not token and d.get("botToken"):
            token = value(d["botToken"])
            unread = unread or not token
        f = d.get("tokenFile")
        if not token and isinstance(f, str) and f:
            f = home + f[1:] if f.startswith("~/") else f
            f = f if os.path.isabs(f) else os.path.join(src, f)
            if f.startswith(src + "/"):
                t = text(src, f[len(src) + 1:])
            else:
                t = text(os.path.dirname(f), os.path.basename(f)) if os.path.isdir(os.path.dirname(f)) else ""
            token = t.strip().splitlines()[0].strip() if t.strip() else ""
            unread = unread or not token
    if not token and account == "default":
        token = env("TELEGRAM_BOT_TOKEN")


def whole():
    """False when a part that says who may write is in another file ($include) or is no object."""
    d = conf
    for k in ("channels", "telegram", "accounts", acct_key, None):
        if not isinstance(d, dict) or "$include" in d:
            return False
        if k not in d:
            return True
        d = d[k]


# What OpenClaw 2026.12.27 can say about one private chat, or a topic in it, without
# touching who may write there.
CHAT = {"autoTopicLabel", "errorPolicy", "requireTopic", "skills", "systemPrompt", "tools", "toolsBySender", "topics"}
TOPIC = {"agentId", "disableAudioPreflight", "errorPolicy", "groupPolicy", "ingest", "requireMention", "skills", "systemPrompt"}


def same_for_all(chats):
    """False when the settings per person ("direct", "*" is everybody) may shut somebody out
    or give them a list of their own. A key that is not above counts as one that may."""
    if not isinstance(chats, dict):
        return False
    for c in chats.values():
        topics = c.get("topics", {}) if isinstance(c, dict) else None
        if not isinstance(topics, dict) or set(c) - CHAT:
            return False
        if any(not isinstance(t, dict) or set(t) - TOPIC for t in topics.values()):
            return False
    return True


# As in OpenClaw, what the account says replaces what the top level says, an empty
# list too. Rules 5dive cannot read, or does not know, let nobody in.
allow = []
policy = acct["dmPolicy"] if "dmPolicy" in acct else tg.get("dmPolicy", "pairing")
chats = acct["direct"] if "direct" in acct else tg.get("direct", {})
known = whole() and policy in ("pairing", "allowlist", "open", "disabled") and same_for_all(chats)
if people and not known:
    stop(5, f"{src}/openclaw.json does not say by itself who may write to the bot")
if bound and known and policy != "disabled":
    said = acct["allowFrom"] if "allowFrom" in acct else tg.get("allowFrom")
    said = list(said) if isinstance(said, list) else []
    # Somebody paired with a code counts only while the bot works with codes:
    # under "allowlist" and "open" OpenClaw skips that list too.
    codes = policy == "pairing"
    said += [e for a, e in rows["allow"] if codes and (a or "default") == account]
    for f in () if not codes else (f"credentials/telegram-{account}-allowFrom.json",) + (("credentials/telegram-allowFrom.json",) if account == "default" else ()):
        old = loads(text(src, f) or "null")
        old = old.get("allowFrom") if isinstance(old, dict) else old
        said += old if isinstance(old, list) else []
    for x in said:
        x = re.sub(r"^(telegram|tg):", "", str(x).strip())
        if re.fullmatch(r"[1-9][0-9]{4,15}", x) and x not in allow:
            allow.append(x)
if people:
    print("\n".join(allow))
    sys.exit(0)

# ---- its scheduled jobs: named, never moved
jobs = []
listed = [(loads(j) if isinstance(j, str) else None, on) for j, on in rows["jobs"]]
if not listed:
    old = loads(text(src, "cron/jobs.json") or "null")
    old = old.get("jobs") if isinstance(old, dict) else old
    listed = [(j, j.get("enabled", True)) for j in old if isinstance(j, dict)] if isinstance(old, list) else []
for j, on in listed:
    if not isinstance(j, dict) or not on or (j.get("agentId") or default) != want:
        continue
    s = j.get("schedule") if isinstance(j.get("schedule"), dict) else {}
    when = s.get("expr") or s.get("at") or ""
    ms = s.get("everyMs")
    if not when and isinstance(ms, (int, float)) and ms > 0:
        n = int(ms // 60000)
        when = f"every {n // 60} h" if n and n % 60 == 0 else f"every {n} min"
    if s.get("tz") and when:
        when = f"{when} {s['tz']}"
    clean = lambda v, n: re.sub(r"[\x00-\x1f\x7f]+", " ", str(v or "")).strip()[:n]
    p = j.get("payload") if isinstance(j.get("payload"), dict) else {}
    jobs.append({"name": clean(j.get("name") or j.get("id"), 80), "when": clean(when, 60), "what": clean(p.get("message") or p.get("text"), 400)})

# ---- the files
out = tarfile.open(fileobj=sys.stdout.buffer, mode="w|gz")
total = 0


def put(name, data):
    global total
    total += len(data)
    if total > MAX_ALL:
        stop(5, "the agent's files are larger than 200 MB together")
    t = tarfile.TarInfo(name)
    t.size, t.mode = len(data), 0o644
    out.addfile(t, io.BytesIO(data))


def tree(root, rel, to, ok, depth):
    top = os.path.join(root, rel)
    if os.path.islink(top):
        links.append(top)
        return
    for dp, dirs, files in os.walk(top):
        deep = 0 if dp == top else os.path.relpath(dp, top).count("/") + 1
        for d in list(dirs):
            if os.path.islink(os.path.join(dp, d)):
                links.append(os.path.join(dp, d))
                dirs.remove(d)
            elif d in (".git", "node_modules") or deep >= depth:
                dirs.remove(d)
        for f in sorted(files):
            r = os.path.relpath(os.path.join(dp, f), root)
            if ok(f):
                b = read(root, r)
                if b is not None:
                    put(f"{to}/{os.path.relpath(os.path.join(dp, f), top)}", b)


for f in ("AGENTS.md", "SOUL.md", "IDENTITY.md", "USER.md", "MEMORY.md"):
    b = read(ws, f)
    if b is not None:
        put(f".openclaw/workspace/{f}", b)
tree(ws, "memory", ".openclaw/workspace/memory", lambda f: f.endswith(".md"), 2)
tree(ws, "skills", ".openclaw/workspace/skills", lambda f: True, 8)
tree(src, "skills", ".openclaw/skills", lambda f: True, 8)
put("import.json", json.dumps({
    "folder": src, "workspace": ws, "agent": want, "agents": list(agents), "token": token, "tokenUnread": unread and not token,
    "bot": bound and bool(token or unread), "allow": allow, "jobs": jobs, "links": links,
}).encode())
out.close()
PY
}

# Run the reader for <folder>, its tar.gz on stdout. Through sudo it runs as the
# account that typed the command; from a root login (a fresh server has no other
# account) as the folder's owner, so root itself never reads what somebody planted.
_oc_read() { # <folder> <openclaw-agent|"">
  local who prog; prog=$(_oc_reader)
  if _own_rights_at_root && ! _sudo_caller >/dev/null; then
    who=$(stat -c %U -- "$1" 2>/dev/null) || who=""
    if [[ -n "$who" && "$who" != root && "$who" != UNKNOWN ]]; then
      _own_rights_as "$who" python3 -I -c "$prog" "$1" "$2"; return
    fi
    python3 -I -c "$prog" "$1" "$2"; return
  fi
  _own_rights_run python3 -I -c "$prog" "$1" "$2"
}

# rc 0 when this command line is an OpenClaw gateway's. A stock one is `node
# …/openclaw/dist/index.js`, one started by hand retitles itself openclaw-gateway.
# Read argument by argument: a shell whose text only names the gateway is not one,
# and the shell that runs our own stop line and then this import is such a shell.
_oc_is_gateway() { # <argv...>
  [[ "${1:-}" =~ ^([^\ ]*/)?openclaw-gateway(\ |$) ]] && return 0
  case "$(basename -- "${1:-x}")" in node|nodejs|bun|openclaw|openclaw.mjs) ;; *) return 1 ;; esac
  while (( $# )); do
    [[ "$1" =~ ^[^\ ]*/openclaw/dist/(index|entry)\.m?js$ ]] && return 0
    [[ "$1" =~ ^([^\ ]*/)?openclaw(\.mjs)?$ && "${2:-}" == gateway ]] && return 0
    shift
  done
  return 1
}

# rc 0 while an OpenClaw of <account> runs on this server.
_oc_gateway_runs() { # <account>
  local p pids; local -a argv
  systemctl --user -M "$1@" is-active --quiet openclaw-gateway.service 2>/dev/null && return 0
  pids=$(pgrep -u "$1" -f openclaw 2>/dev/null) || return 1
  while IFS= read -r p; do
    argv=(); { mapfile -d '' -t argv <"/proc/$p/cmdline"; } 2>/dev/null || continue
    _oc_is_gateway ${argv[@]+"${argv[@]}"} && return 0
  done <<<"$pids"
  return 1
}

# The account the new agent runs on: the one named, the server's shared Claude
# sign-in, or its only account. Printed ("" = the shared one). rc 1: none, 2: several.
_oc_account() { # <named|"">
  local p n=0
  if [[ -n "$1" ]]; then
    _create_has_login claude "$1" || return 1
    printf '%s\n' "$1"; return 0
  fi
  _create_has_login claude && return 0
  _create_sole_account claude && return 0
  for p in "${AUTH_PROFILES_DIR}"/*/; do
    [[ -d "$p" ]] || continue
    p=$(basename "$p")
    _create_uses_demo_ai "$p" "" && continue
    _create_has_login claude "$p" && n=$((n + 1))
  done
  (( n == 0 )) || return 2
  _import_demo_ai_default claude && { printf '%s\n' "$IMPORT_DEMO_AI_ACCOUNT"; return 0; }
  return 1
}

# <folder> <openclaw-agent|""> <name> <account|""> <channels|""> <token|""> [create flag...]
_import_from_openclaw() {
  local from="$1" oc="$2" name="$3" account="$4" channels="$5" token="$6"; shift 6
  local -a flags=("$@")
  valid_name "$name" || fail "$E_VALIDATION" "invalid --as '$name' (lowercase letters, digits and hyphens, starting with a letter, 16 at most)"
  [[ -z "$oc" || "$oc" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] || fail "$E_VALIDATION" "--openclaw-agent is not an agent's name"
  case "$channels" in ""|none|telegram) ;; *) fail "$E_VALIDATION" "only the Telegram bot comes along from OpenClaw: leave --channels out, or use --channels=none to leave the bot where it is" ;; esac
  local reg; reg=$(registry_read)
  ! jq -e --arg n "$name" '.agents[$n]' <<<"$reg" >/dev/null 2>&1 \
    || fail "$E_VALIDATION" "agent '$name' already exists. Pick a new name with --as="
  if [[ "$token" == - ]]; then
    [[ -t 0 ]] && fail "$E_USAGE" "--telegram-token=- expects the bot token on stdin, stdin is a TTY"
    token=$(cat)
  fi

  # ---- 1. read
  local stage open home rc=0 meta why
  # Both in the folder the exit handler removes, however this ends. $stage holds the
  # bot token and stays closed to every other account; $open holds only the unpacked
  # files, and is the one the new agent's account gets to enter, in step 4.
  _own_stage_dir && stage=$(mktemp -d "$_OWN_STAGE_DIR/XXXXXX") && open=$(mktemp -d "$_OWN_STAGE_DIR/XXXXXX") \
    || fail "$E_GENERIC" "could not make a temporary folder"
  home="$open/home"; mkdir -m 700 "$home"
  step "Reading $from (nothing in it is changed)"
  _oc_read "$from" "$oc" >"$stage/in.tgz" 2>"$stage/why" || rc=$?
  if (( rc != 0 )); then
    why=$(tail -n 1 "$stage/why" | cut -c1-600)
    case "$rc" in
      2) fail "$E_NOT_FOUND" "$why. Nothing was made" ;;
      3|4|5) fail "$E_VALIDATION" "$why. Nothing was made" ;;
      *) fail "$E_GENERIC" "could not read the OpenClaw folder $from${why:+ ($why)}. Nothing was made" ;;
    esac
  fi
  _pack_safe_extract "$stage/in.tgz" "$home" && [[ -f "$home/import.json" ]] \
    || fail "$E_GENERIC" "could not read the OpenClaw folder $from. Nothing was made"
  mv "$home/import.json" "$stage/import.json"; meta=$(<"$stage/import.json")
  local folder allow owner moves_bot=0
  folder=$(jq -r '.folder' <<<"$meta"); oc=$(jq -r '.agent' <<<"$meta")
  allow=$(jq -r '.allow | join(",")' <<<"$meta")
  owner=$(stat -c %U -- "$folder" 2>/dev/null) || owner=""

  # ---- 2. refuse, while nothing has been made
  if [[ "$channels" != none ]]; then
    if [[ -z "$token" && "$(jq -r '.tokenUnread' <<<"$meta")" == true ]]; then
      fail "$E_VALIDATION" "OpenClaw keeps this bot's token somewhere 5dive cannot read. Copy it from @BotFather (/mybots, your bot, API Token) and add --telegram-token=TOKEN, or add --channels=none to leave the bot where it is. Nothing was made"
    fi
    [[ -n "$token" ]] || token=$(jq -r '.token' <<<"$meta")
    if [[ -n "$token" ]]; then
      valid_telegram_token "$token" || fail "$E_VALIDATION" "the Telegram bot token in $folder does not look like one. Add the right one with --telegram-token=TOKEN. Nothing was made"
      moves_bot=1
    fi
  fi
  local acc_rc=0 picked
  picked=$(_oc_account "$account") || acc_rc=$?
  case "$acc_rc" in
    0) account="$picked" ;;
    2) fail "$E_VALIDATION" "this server has several Claude accounts. Say which one: --auth-profile=<name> (sudo 5dive account list). Nothing was made" ;;
    *) fail "$E_VALIDATION" "${account:+account '$account' has no Claude sign-in. }Sign in to Claude first, then run this again: sudo 5dive agent auth login claude${account:+ --auth-profile=$account}. Nothing was made" ;;
  esac
  if (( moves_bot )) && [[ -n "$owner" ]] && _oc_gateway_runs "$owner"; then
    fail "$E_CONFLICT" "OpenClaw is still running, and only one program at a time can read a bot's messages. Stop it from the account '$owner', then run this again: openclaw gateway stop && openclaw gateway uninstall (it stays installed, it only stops starting by itself; every agent in that OpenClaw goes quiet). Or add --channels=none to leave the bot with it. Nothing was made"
  fi

  # ---- 3. create, stopped
  local -a cargs=("$name" --type=claude --stopped)
  [[ -n "$account" ]] && cargs+=("--auth-profile=$account")
  if (( moves_bot )); then
    cargs+=(--channels=telegram "--telegram-token=$token")
    [[ -n "$allow" ]] && cargs+=("--telegram-allowed-users=$allow")
  elif [[ "$channels" == none ]]; then cargs+=(--channels=none)
  fi
  step "Making agent '$name' on Claude Code from OpenClaw's '$oc'"
  ( cmd_create "${cargs[@]}" ${flags[@]+"${flags[@]}"} ) >/dev/null \
    || fail "$E_GENERIC" "could not make agent '$name' (the lines above say why). OpenClaw's folder is unchanged"

  # ---- 4. convert, from the copy
  local user="agent-$name" to workdir mdir counts="" a=0 _x doc tmp fragdir fragtxt skills copied dropped atoms
  to=$(_switch_home "$name"); reg=$(registry_read)
  workdir=$(jq -r --arg n "$name" '.agents[$n].workdir // empty' <<<"$reg")
  fragdir="$stage/frags"; mkdir "$fragdir"
  local -a frags=()
  fragtxt=$(_switch_source_frags openclaw "$fragdir") || fragtxt=""
  [[ -z "$fragtxt" ]] || mapfile -t frags <<<"$fragtxt"
  mdir=$(switch_claude_memdir "$name" "$workdir")
  # shellcheck disable=SC2034  # read by the converters in cmd_agent_switch.sh
  local SWITCH_SRC_HOME="$home"
  counts=$(switch_harness_memory_to_atoms openclaw "$to" "$mdir" "$user" ${frags[@]+"${frags[@]}"}) \
    || warn "OpenClaw's memory was NOT brought over: $mdir is reached through a link"
  chown -R -h "$user:$user" "$to/.claude/projects" 2>/dev/null || true
  read -r a _x <<<"$counts" || true
  atoms="${a:-0}"

  doc="$stage/instructions.md"; tmp="$stage/claude.md"
  _switch_source_instructions "$home" openclaw "$doc"
  if _switch_no_symlink "$to/${TYPE_PERSONA_FILE[claude]}" "$to"; then
    switch_carry_doc "$doc" "$to/${TYPE_PERSONA_FILE[claude]}" openclaw claude "" ${frags[@]+"${frags[@]}"} >"$tmp"
    _switch_install_file "$user" "$tmp" "$to/${TYPE_PERSONA_FILE[claude]}" 644 "$to" || warn "could not write OpenClaw's instructions into $to"
  fi
  # What the carried block tells the agent to read first.
  {
    printf '## Brought over from OpenClaw %s\n\n' "$(date -u +%Y-%m-%d)"
    printf -- '- You were the OpenClaw agent "%s" in %s. Your memory, instructions and skills are here; old chats are not.\n' "$oc" "$folder"
    jq -r 'if (.jobs | length) == 0 then "- It had no scheduled jobs of yours switched on."
           else "- These scheduled jobs did NOT come along. Offer your owner to set them up again as recurring tasks:",
                (.jobs[] | "  - \(.name) (\(.when)): \(.what)") end' <<<"$meta"
  } >"$stage/handoff.md"
  _switch_install_file "$user" "$stage/handoff.md" "$to/$SWITCH_HANDOFF_FILE" 644 "$to" || true

  # The skills are copied by the agent's own account, so it has to reach the copy.
  # $home is that account's alone; $stage, beside it, is still 700.
  chown -R -h "$user:$user" "$home"; chmod 711 "$_OWN_STAGE_DIR" "$open"
  skills=$(_switch_carry_skills "$name" openclaw claude) || skills=""
  copied=$(sed -n 's/^copied //p' <<<"$skills" | jq -R . | jq -cs 'map(select(length > 0))')
  dropped=$(sed -n 's/^dropped //p' <<<"$skills" | jq -R . | jq -cs 'map(select(length > 0))')

  # ---- 5. start, at boot too (create --stopped left both off)
  step "Starting $name"
  systemctl enable --now "5dive-agent@${name}.service" >&2 || true
  local up=false i allowed=0
  for i in 1 2 3 4 5 6 7 8 9 10; do
    systemctl is-active --quiet "5dive-agent@${name}.service" 2>/dev/null && { up=true; break; }
    sleep 2
  done

  local said="agent '$name' is OpenClaw's '$oc' on Claude Code. Came along: its instructions, $atoms memory notes"
  [[ "$copied" == "[]" ]] || said+=", skills ($(jq -r 'join(", ")' <<<"$copied"))"
  if (( moves_bot )); then
    said+=", its Telegram bot"
    allowed=$(jq -r '(.allowFrom // []) | length' "$to/.claude/channels/telegram/access.json" 2>/dev/null) || allowed=0
    if (( ${allowed:-0} > 0 )); then said+=" and who may write to it"
    else said+=". Nobody was allowed on the bot yet: write to it, then sudo 5dive agent pair $name --code=<the code it sends>"; fi
  elif [[ "$channels" != none ]]; then said+=". No Telegram bot of its own was found"
  fi
  said+="."
  [[ "$dropped" == "[]" ]] || said+=" Skills left behind (5dive has its own, or no SKILL.md): $(jq -r 'join(", ")' <<<"$dropped")."
  said+=$(jq -r 'if (.links | length) > 0 then " Links are not followed, so these stayed: \(.links | join(", "))." else "" end' <<<"$meta")
  said+=$(jq -r 'if (.jobs | length) > 0 then " Scheduled jobs did not come along, set them up again: \(.jobs | map("\(.name) (\(.when))") | join(", "))." else "" end' <<<"$meta")
  said+=" Old chats did not come along. $folder is unchanged."
  [[ "$up" == true ]] || said+=" It is not running yet: sudo 5dive agent start $name"
  # The account it really runs on: create may have picked one itself.
  account=$(registry_read | jq -r --arg n "$name" '.agents[$n].authProfile // empty')
  local result
  result=$(jq -c --argjson c "$copied" --argjson d "$dropped" --argjson n "$atoms" --argjson up "$up" --argjson b "$moves_bot" --argjson al "${allowed:-0}" --arg a "${account:-default}" --arg name "$name" \
    '{name:$name, from:"openclaw", openclawAgent:.agent, folder, account:$a, memoryNotes:$n, copied:$c, dropped:$d, telegram:{moved:($b == 1), allowed:$al}, scheduledJobs:{carried:false, jobs}, linksSkipped:.links, running:$up}' <<<"$meta")
  rm -rf -- "$stage" "$open"
  ok "$said" '$r' --argjson r "$result"
}
