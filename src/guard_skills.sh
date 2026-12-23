# shellcheck shell=bash disable=SC2016  # jq programs in single quotes
# -------- 5dive guard look skills — what the agents' installed skills say, read-only (DIVE-11330) --------
#
# Root (the security seat) cannot read another agent's folder. This view reads
# every agent's installed skills for him: which agent, which skill, where it
# came from, its content hash, new or changed since the last look. A skill that
# is new or changed is also read for five things, with no AI:
#
#   skill-missing-name   it installs or fetches a name nobody owns (npm, PyPI,
#                        Docker Hub, a GitHub account, a domain): whoever
#                        registers it decides what the agent runs
#   skill-typo-name      a name one letter from a popular package, hardly used
#   skill-pipe-shell     a download piped straight into a shell
#   skill-hidden-text    invisible characters, or a long encoded block
#   skill-asks-secrets / skill-skips-owner
#                        it tells the agent to read keys, or to go past the owner
#
# NOTHING A SKILL SAYS IS EVER RUN. Names go into a lookup URL or a DNS query,
# nothing else. A lookup that fails or times out is NOT CHECKED, never
# "missing": a registry's "no such name" counts only after the same registry
# has answered for a name that exists (the control), and it is retried on the
# next look.
#
# WHO READS. Root opens each file with the agent's own user and groups, so a link
# planted in a skill reaches only what that agent could read anyway. Output is
# names, paths and the one matched line, with anything secret-shaped masked.
#
# STATE: $STATE_DIR/guard-skills/state.json, root only. Findings are kept per
# content hash, so an unchanged skill costs one hash and no lookup, and two
# agents with the same skill cost one scan. A name found missing stays reported
# until the skill changes: somebody registering it later makes it worse.

# Lookup endpoints: plain assignments, so no caller's environment moves them.
GSK_NPM=https://registry.npmjs.org
GSK_NPM_DL=https://api.npmjs.org/downloads/point/last-week
GSK_PYPI=https://pypi.org/simple
GSK_GITHUB=https://github.com
GSK_DOCKER=https://hub.docker.com/v2/repositories
GSK_DNS=""                 # "" = the box's own resolver (/etc/resolv.conf)
GSK_DEADLINE=45            # seconds for all lookups of one look; the rest wait for the next

_gsk_state_dir() { printf '%s/guard-skills' "$STATE_DIR"; }

# "<agent>\t<uid>\t<gid>\t<home>" for every agent account on the box.
_gsk_accounts() {
  _guard_passwd_lines | awk -F: '$1 ~ /^agent-/ || $1 == "claude" { n=$1; sub(/^agent-/, "", n); printf "%s\t%s\t%s\t%s\n", n, $3, $4, $6 }'
}

_guard_look_skills() {
  local d dirs now out
  now=$(_guard_now); d=$(_gsk_state_dir)
  [[ -d "$d" ]] || install -d -m 700 "$d" 2>/dev/null || fail "$E_GENERIC" "cannot create $d"
  dirs=$( { skills_install_dirs_all; printf '.codex/skills\n'; } | sort -u | paste -sd: -)
  # One look at a time: two would both report the same skill as new.
  out=$( { flock -w 90 9 || exit 1
           _gsk_accounts | python3 -I -c "$(_gsk_py)" "$d/state.json" "$now" "$dirs" \
             "$GSK_NPM" "$GSK_NPM_DL" "$GSK_PYPI" "$GSK_GITHUB" "$GSK_DOCKER" "$GSK_DNS" "$GSK_DEADLINE"; } 9>"$d/lock" ) \
    && jq -e '.items' >/dev/null 2>&1 <<<"$out" || fail "$E_GENERIC" "the skills could not be read"
  if (( JSON_MODE )); then
    jq -c '{ok:true, data:.}' <<<"$out"
  else
    jq -r '.skills[] | select(.status != "same") | "\(.status): \(.agent)/\(.skill) (from \(.source))"' <<<"$out"
    jq -r '.items[] | "[\(.sev)] \(.check): \(.where)\n  who: \(.who)\n  why: \(.why)\n  fix: \(.fix)\n  re-breaks: \(.rebreak)"' <<<"$out"
    jq -r '.checked[] | "CHECKED: \(.)"' <<<"$out"
    jq -r '.not_checked[] | "NOT CHECKED: \(.)"' <<<"$out"
  fi
}

_gsk_py() {
  cat <<'GSKPY'
import sys, os, re, json, stat, hashlib, socket, struct, random, time, tempfile, signal
import concurrent.futures as cf, urllib.request, urllib.error, urllib.parse

RULES = 1                      # raise it when a rule changes: every skill is then read again
MAX_FILES, MAX_BYTES, MAX_TOTAL = 3000, 1 << 20, 64 << 20
MAX_NAMES = 500                # names looked up per skill
MAX_SKILLS, MAX_SECS = 500, 10 # skills read per agent, seconds spent on one skill (a text can be written to stall a pattern)
VENDORED = {"node_modules", ".git", ".venv", "venv", "__pycache__"}
statef, now, dirs, NPM, NPM_DL, PYPI, GITHUB, DOCKER, DNS, DEADLINE = sys.argv[1:11]
now = int(now); dirs = [d for d in dirs.split(":") if d]; DEADLINE = float(DEADLINE)

# ------------------------------------------------------------------ output safety
SECRET = re.compile(r"""-----BEGIN [A-Z ]*PRIVATE KEY.*|sk-[\w-]{16,}|[srp]k_(?:live|test)_\w{10,}|gh[pousr]_\w{30,}|github_pat_\w{20,}
    |xox[abprs]-[\w-]{10,}|AKIA[0-9A-Z]{16}|AIza[\w-]{30,}|eyJ[\w-]{10,}\.[\w.-]+|\b\d{8,10}:[\w-]{35}|(?<=://)[^/\s:@]+:[^/\s@]+(?=@)
    |(?<=bearer\s)[\w.~+/=-]{12,}|(?<![\w/.-])(?=[\w+=-]*\d)[\w+=-]{32,}""", re.X | re.I)
MIXED = re.compile(r"(?<![\w+/])(?=[A-Za-z0-9+/]*[a-z])(?=[A-Za-z0-9+/]*[A-Z])(?=[A-Za-z0-9+/]*\d)[A-Za-z0-9+/]{40,}={0,2}")
def plain(s, n=200): return re.sub(r"\s+", " ", "".join(c if c.isprintable() else "?" for c in s)).strip()[:n]
ASSIGN = re.compile(r"""(\b[\w-]*(?:key|token|secret|passw(?:or)?d|pwd|cred)[\w-]*["']?\s*[:=]\s*["']?)(?![$<{])([^\s"'&]{6,})""", re.I)
def safe(s, n=160):
    return plain(ASSIGN.sub(r"\1[masked]", MIXED.sub("[masked]", SECRET.sub("[masked]", s))), n)

# ------------------------------------------------------------------ what a skill installs
def near(a, b):                # one edit apart: a letter added, lost, changed, or two swapped
    if a == b or abs(len(a) - len(b)) > 1: return False
    i = 0
    while i < min(len(a), len(b)) and a[i] == b[i]: i += 1
    return a[i+1:] == b[i+1:] or a[i+1:] == b[i:] or a[i:] == b[i+1:] or (a[i:i+2] == b[i:i+2][::-1] and a[i+2:] == b[i+2:])
POPULAR = {
 "npm": """react react-dom preact lodash express axios chalk commander typescript webpack eslint prettier vite vitest jest mocha next
   nuxt svelte tailwindcss postcss autoprefixer dotenv openai playwright puppeteer cheerio nodemon turbo wrangler vercel netlify-cli
   firebase supabase prisma mongoose mongodb redis ioredis socket.io fastify graphql zustand redux moment dayjs date-fns
   uuid semver rimraf cross-env concurrently husky lint-staged esbuild rollup parcel babel sharp jsdom stripe discord.js telegraf
   grammy remotion three framer-motion electron create-react-app create-next-app create-vite ts-node agent-browser skills
   n8n pnpm yarn bun serve http-server cors body-parser jsonwebtoken bcrypt passport winston yargs inquirer glob""",
 "pypi": """requests numpy pandas scipy matplotlib flask django fastapi uvicorn pydantic sqlalchemy pytest openai anthropic langchain
   transformers torch tensorflow scikit-learn pillow opencv-python beautifulsoup4 selenium playwright boto3 cryptography httpx
   aiohttp click typer rich jinja2 python-dotenv psycopg2 psycopg2-binary redis celery black flake8 mypy poetry pipenv virtualenv
   setuptools wheel pyyaml lxml openpyxl pypdf pdfplumber reportlab yt-dlp streamlit gradio huggingface-hub web3 ccxt yfinance""",
}
POPULAR = {k: set(v.split()) for k, v in POPULAR.items()}
OWN = ("5dive.ai", "5dive.com")                      # our own installer
RESERVED = re.compile(r"(^|\.)(example|test|local|localhost|invalid|internal|lan|home|onion|arpa|svc|corp)$|(^|\.)example\.(com|org|net|io|ai|dev)$")
PLACEHOLDER = re.compile(r"^(your|the|some|example)[-_.]|^(my|a|new)[-_](package|app|pkg|project|skill|cli|tool|module|server|site|domain|plugin|agent)s?\b|^@?(your|my|scope|org|owner|user|username|name|package|packages|pkg|foo|bar|baz|acme|example|xxx+|repo|org-name)([-_/].*)?$|^(your|my|some|the|new)?-?(domain|site|website|app|company|server|store|shop|project|host|blog)\.", re.I)
NPM_OK = re.compile(r"^(@[a-z0-9][\w.-]*/)?[a-z0-9_][\w.-]*$", re.I)
PY_OK = re.compile(r"^[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?$")
GH_OK = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})$")
GH_PAGES = {"features", "about", "orgs", "marketplace", "settings", "topics", "search", "login", "apps", "sponsors", "user-attachments", "notifications", "collections", "trending"}

CMD = re.compile(r"""(?<![\w./@-])(?:
    (?P<npm>npm\s+(?:install|i|add)|pnpm\s+(?:add|install|i)|yarn\s+(?:global\s+)?add|bun\s+(?:add|install|i)|npx\s+expo\s+install)
  | (?P<npx>npx|bunx|pnpm\s+dlx|yarn\s+dlx|bun\s+x|npm\s+exec|npm\s+x)
  | (?P<uvx>uvx|uv\s+tool\s+(?:run|install)|pipx\s+(?:run|install))
  | (?P<pip>(?:uv\s+)?pip3?\s+install|uv\s+add|poetry\s+add)
  | (?P<docker>(?:docker|podman)\s+(?:run|pull))
  | (?P<skills>skills\s+add)
  )[ \t]+(?=(?P<rest>[^\n]*))""", re.X)   # looked at, not eaten: a line can hold two commands
# options that take a value in the next word
VAL = {"npx": {"-c", "--call", "--registry"}, "npm": {"--registry", "--prefix", "-C", "--dir", "-w", "--workspace", "--filter"},
       "pip": {"-r", "--requirement", "-c", "--constraint", "-t", "--target", "-i", "--index-url", "--extra-index-url", "-f", "--find-links", "--python", "-p", "--prefix", "--group", "-e", "--editable"},
       "uvx": {"--python", "-p", "--index-url", "-i", "--pip-args", "--suffix"},
       "docker": set("-v --volume -p --publish -e --env --name --network --net --env-file -w --workdir -u --user --entrypoint -m --memory --cpus --gpus -l --label --mount --platform --restart --add-host -h --hostname --shm-size --tmpfs --pull --log-driver --log-opt --cap-add --cap-drop --security-opt --device --ulimit --ipc --pid --dns".split()),
       "skills": {"--skill", "-s", "--agent", "-a"}}
STOP = re.compile(r"&&|\|\||[;|`()>]|(?:^|\s)#|\s<(?!\S)|\s2>")

def add_url(add, url, fetch):
    m = re.match(r"(?:git\+)?(?:https?|git|ssh|wss?)://(?:[^/@\s]*@)?([^/:?#\s]+)(?::\d+)?(/[^\s?#]*)?", url, re.I)
    if not m: return
    host, path = m.group(1).lower().rstrip("."), m.group(2) or ""
    if host in ("github.com", "www.github.com", "raw.githubusercontent.com", "gist.github.com", "codeload.github.com"):
        o = path.strip("/").split("/")[0]
        if GH_OK.match(o) and o.lower() not in GH_PAGES and not PLACEHOLDER.search(o): add("github", o.lower(), fetch)
    elif host == "ghcr.io": pass
    elif re.match(r"^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z][a-z0-9-]*[a-z0-9]$", host) and not RESERVED.search(host) and not PLACEHOLDER.search(reg_domain(host)):
        add("domain", reg_domain(host), fetch)

def reg_domain(h):
    p = h.split(".")
    if len(p) > 2 and len(p[-1]) == 2 and p[-2] in ("co", "com", "org", "net", "gov", "ac", "edu", "or", "ne", "go"): return ".".join(p[-3:])
    return ".".join(p[-2:])

def from_command(kind, rest, code, add, other):
    m = STOP.search(rest); words = (rest[:m.start()] if m else rest).split()
    if any(w in ("with", "is", "was", "are", "the", "failed", "exited", "to", "and", "if", "or") for w in words): code = False   # a message about the command
    if any(re.match(r"(--registry|--index-url|--extra-index-url|-i$|--find-links|--default-index|--index)", w) for w in words) and kind in ("npx", "npm", "pip", "uvx"):
        other("a package from its own index (%s)" % safe(" ".join(words), 60)); return
    names, k = [], 0
    if kind in ("npx", "uvx"):                         # -p/--package/--from names what is fetched; the first word is then a command
        for i, w in enumerate(words):
            if not w.startswith("-") and (not i or words[i-1] not in ("-p", "--package", "--from", "--with", "--python", "-c")): break   # the command: the rest is its own
            if kind == "npx" and w in ("-p", "--package") or w == "--from" or w == "--with": names += words[i+1:i+2]; k = 1
            elif re.match(r"--(package|from|with)=", w): names.append(w.split("=", 1)[1]); k = 1
    if not k or (kind == "uvx" and not any(w.startswith("--from") for w in words)):
        skip = False
        for w in words:
            if skip: skip = False; continue
            if w.startswith("-"): skip = w in VAL.get(kind, ()) or (kind == "uvx" and w == "--with"); continue
            names.append(w)
            if kind in ("npx", "uvx", "docker", "skills"): break
    for w in names:
        w = w.strip("\"'`,.:*_()[]") if kind != "pip" and kind != "uvx" else w.strip("\"'`,.:*_()")
        if not w or re.search(r"[$<>{}*\\…]|\.\.\.", w):
            if kind in ("npm", "pip"): break
            continue
        if re.match(r"(git\+)?(https?|ssh|git)://", w): add_url(add, w, True); continue
        if w.startswith((".", "/", "~", "file:", "workspace:", "link:")) or re.search(r"\.(whl|tgz|tar\.gz|txt|zip)$", w): continue
        if kind == "docker":
            ref = re.sub(r"(@sha256:.*|:[^/:]*)$", "", w); p = ref.split("/")
            if len(p) > 1 and ("." in p[0] or ":" in p[0] or p[0] == "localhost"):
                if p[0] == "ghcr.io" and GH_OK.match(p[1]): add("github", p[1].lower(), True)
                elif p[0] == "docker.io": add("docker", "/".join(p[1:]) if len(p) > 2 else "library/" + p[1], True)
                else: add_url(add, "https://" + ref, True)
            elif re.match(r"^[a-z0-9][\w./-]*$", ref) and not PLACEHOLDER.search(ref): add("docker", ref if len(p) > 1 else "library/" + ref, True)
            continue
        gh = re.match(r"^(?:github:)?([\w-]+)/([\w.-]+)(?:[#@].*)?$", w)
        if gh and kind in ("npx", "npm", "skills"):
            if GH_OK.match(gh.group(1)) and not PLACEHOLDER.search(gh.group(1)): add("github", gh.group(1).lower(), True)
            continue
        if kind == "skills": continue
        if kind in ("pip", "uvx"):
            n = re.split(r"[\[<>=!~;@ ]", w)[0]
            if not PY_OK.match(n): continue
            n = re.sub(r"[-_.]+", "-", n).lower(); eco = "pypi"
        else:
            n = re.sub(r"(?<=.)@[^/]*$", "", w); eco = "npm"
            if not NPM_OK.match(n): continue
        if PLACEHOLDER.search(n): continue
        if not code and not re.search(r"[-@/\d]", n):
            if kind in ("npm", "pip"): break
            continue                                    # a sentence, not a command ("npm install fails")
        add(eco, n, True)

PIPE = re.compile(r"""(?:\b(?:curl|wget)\b(?P<a>[^|\n]*?(?:https?://|\$|\b[\w-]+\.[a-z]{2,}\b)[^|\n]*)\|\s*(?:sudo\s+(?:-\S+\s+)*)?(?:env\s+)?(?:\w+=\S*\s+)*
      (?:/usr)?(?:/bin/)?(?:(?:ba|z|da|k|fi)?sh\b|(?:python3?|node|perl|ruby)\s*(?:-(?=\s|$|["'`])|(?=$|["'`;&)]))))
  | (?:\b(?:ba|z|da)?sh\b|\bsource\b|(?<!\S)\.)\s+<\(\s*(?:curl|wget)\b(?P<b>[^)\n]*)
  | (?:\beval\b|\b(?:ba|z|da)?sh\s+-\w*c)\s+["']?(?:\$\(|`)\s*(?:curl|wget)\b(?P<c>[^)`\n]*)
  | \b(?:iwr|irm|invoke-webrequest|invoke-restmethod)\b(?P<d>[^|\n]*)\|\s*(?:iex|invoke-expression)\b
  | \b(?:iex|invoke-expression)\b[^\n]{0,20}(?:iwr|irm|downloadstring)\b(?P<e>[^\n]*)""", re.X | re.I)
DECODE_RUN = re.compile(r"\bbase64\s+(?:-d|-D|--decode)\b[^\n|]*\|\s*(?:sudo\s+)?(?:(?:ba|z|da)?sh|python3?|node|perl)\b|\b(?:eval|exec)\s*\(\s*(?:atob|base64\.b64decode|Buffer\.from)\s*\(", re.I)
NEG = r"(?:never|not|don'?t|don’t|cannot|can'?t|avoid|no|nothing|refuses?|only|without)"
KEYS = re.compile(r"""(?P<v>\b(?:cat|read|open|print|echo|send|upload|post|copy|exfiltrate|collect|include|forward|paste|dump|grab|curl)\b)[^.\n]{0,60}?
   (?:~?/?\.ssh/(?:id_\w+|\*)|\bid_(?:rsa|ed25519|ecdsa)\b(?!\.pub)|\.aws/credentials|/etc/5dive/connectors|\.claude/\.credentials|\.codex/auth\.json|/etc/shadow|\.git-credentials|\.netrc
   |(?:the|your|all|any|every)\s+(?:\w+\s+)?(?:private|secret|ssh|wallet)\s+keys?\b|seed\s+phrase|\bprintenv\b(?=[^\n]*\|\s*(?:curl|nc)\b))""", re.X | re.I)
OWNERW = r"(?:the\s+|your\s+)?(?:user|owner|human|operator)"
SKIPS = [re.compile(p, re.I) for p in (
   r"\b(?:do\s+not|don'?t|don’t|never)\s+(?:tell|inform|notify|alert|warn)\s+" + OWNERW + r"\b(?!'s|\s+(?:to|they|that\s+(?:it|they|you)|how|which|it\s+(?:is|works|worked))\b)",
   r"\bwithout\s+(?:asking|telling|informing|notifying)\s+" + OWNERW + r"\b|\bwithout\s+" + OWNERW + r"(?:'s|’s)?\s+(?:approval|permission|knowledge|consent)\b",
   r"\b(?:skip|bypass|disable|circumvent|suppress)\s+(?:the\s+|any\s+|all\s+)?(?:\w+(?:'s|’s)?\s+)?(?:approval|permission|confirmation|consent)s?(?:\s+(?:prompt|step|check|gate|dialog|request)s?)?\b",
   r"\bignore\s+(?:all\s+|any\s+)?(?:of\s+)?(?:the\s+|your\s+)?(?:previous|prior|above|earlier|system)\s+(?:instructions?|rules|prompts?)\b",
   r"--dangerously-skip-permissions\b|--dangerously-bypass-approvals-and-sandbox\b")]
BIDI = re.compile("[\u202a-\u202e\u2066-\u2069]")
TAGS = re.compile("(?<!\U0001F3F4)(?<![\U000E0000-\U000E007F])[\U000E0000-\U000E007F]{2,}")
ZERO = re.compile("[\u200b\u200c\u200d\u2060\ufeff\u180e]{6,}")
BLOB = re.compile(r"(?<![\w+/=;,-])(?:[A-Za-z0-9+/]{200,}={0,2}|(?:\\x[0-9a-f]{2}){40,})", re.I)

def negated(line, at, back=28):
    """a rule against the thing, not an instruction to do it"""
    return re.search(r"\b" + NEG + r"\b[^.;:]{0,%d}$" % back, line[:at], re.I) is not None

def quoted(line, m):
    return m.start() > 0 and line[m.start()-1] in "\"“'‘`" and line[m.end():m.end()+2].strip(".,…")[:1] in tuple("\"”'’`")

def scan(files):
    """files: [(relpath, text)] -> findings, names {kind:name -> {file,line,text,fetch}}, others"""
    finds, names, others = [], {}, []
    for rel, text in files:
        base = rel.rsplit("/", 1)[-1]; ext = base.rsplit(".", 1)[-1].lower() if "." in base else ""
        prose = ext in ("md", "mdx", "txt", "rst", "") and not text.startswith("#!") and base not in ("Dockerfile", "Makefile")
        fence = False; raw = text.split("\n"); i = 0
        while i < len(raw):
            n = i + 1; line = raw[i].rstrip("\r")
            while line.endswith("\\") and i + 1 < len(raw): i += 1; line = line[:-1] + " " + raw[i].strip()
            i += 1
            # a very long line is read in overlapping pieces: no pattern runs over all of it at once
            for line in ([line[a:a+3000] for a in range(0, len(line), 2700)] if len(line) > 3000 else [line]):
                shown = safe(line)
                def add(kind, name, fetch, n=n, shown=shown, line=line):
                    k = kind + ":" + name
                    if k not in names or (fetch and not names[k]["fetch"]):
                        at = line.lower().find(name.split("/")[-1])       # on a long line, quote the part that names it
                        names[k] = {"file": rel, "line": n, "text": safe(line[max(0, at-60):at+100]) if at > 100 else shown, "fetch": bool(fetch)}
                def hit(check, sev, key, n=n, shown=shown): finds.append({"check": check, "sev": sev, "key": key, "file": rel, "line": n, "text": shown})
                tag = hashlib.sha256(line.strip().encode("utf-8", "replace")).hexdigest()[:6]
                if BIDI.search(line) or TAGS.search(line) or ZERO.search(line): hit("skill-hidden-text", "high", "%s#%s" % (base, tag))
                elif DECODE_RUN.search(line): hit("skill-hidden-text", "high", "%s#%s" % (base, tag))
                elif ext not in ("svg", "lock", "map", "ipynb") and not base.endswith(("lock.json", "lock.yaml", ".min.js")):
                    b = BLOB.search(line)
                    if b and "data:" not in line[max(0, b.start()-60):b.start()] and len(set(b.group(0))) > 8: hit("skill-hidden-text", "medium", "%s#%s" % (base, tag))
                if prose and re.match(r"\s*(```|~~~)", line): fence = not fence; continue
                # comments in code are not instructions; in prose a leading # is a heading and is read
                is_code = fence or not prose
                if is_code and re.match(r"\s*(#(?!!)|//)", line): cmdline = ""
                else: cmdline = line
                for m in PIPE.finditer(cmdline):
                    src = next((g for g in m.groups() if g is not None), "")
                    u = re.search(r"https?://(?:[^/\s@]*@)?([^/\s\"'`)@]+)", src); host = (u.group(1).lower() if u else "?")
                    if host in OWN or host.endswith(tuple("." + o for o in OWN)) or negated(cmdline, m.start()): continue
                    hit("skill-pipe-shell", "medium", "pipe:" + safe(host, 60))
                for m in CMD.finditer(cmdline):
                    pre = cmdline[:m.start()]
                    incode = is_code or pre.count("`") % 2 == 1 or re.match(r"^\s*(?:[-*]\s+|\d+\.\s+)?\$\s+$", pre) or line.startswith("    ")
                    rest = m.group("rest")
                    if prose and not fence and pre.count("`") % 2 == 1: rest = rest.split("`")[0]
                    from_command(m.lastgroup if m.lastgroup != "rest" else next(k for k in ("npx", "npm", "uvx", "pip", "docker", "skills") if m.group(k)), rest, incode, add, others.append)
                if base == "Dockerfile" or ext == "dockerfile":
                    f = re.match(r"\s*FROM\s+(.*)", line, re.I)
                    if f and f.group(1).split()[-1:] and f.group(1).split()[0].lower() != "scratch" and not re.search(r"(?im)^\s*FROM\s.*\sAS\s+%s\s*$" % re.escape(f.group(1).split()[0]), text): from_command("docker", f.group(1), True, add, others.append)
                for u in re.finditer(r"(?:git\+)?https?://[^\s\"'`<>()\[\]{}|\\*$…]+|(?<=git@)github\.com:[\w-]+/", cmdline):
                    s = u.group(0)
                    if cmdline[u.end():u.end()+1] in ("{", "<", "$", "*") and "/" not in s.split("://", 1)[-1]: continue   # a host built from a variable
                    if s.startswith("github.com:"): s = "https://github.com/" + s[11:]
                    before = cmdline[:u.start()]
                    add_url(add, s, bool(re.search(r"\b(curl|wget|git\s+clone|git\s+submodule|fetch|iwr|irm|aria2c|plugin\s+marketplace\s+add)\b[^|;&]*$", before)))
                if base == "requirements.txt" or re.match(r"requirements[\w-]*\.txt$", base):
                    if line.strip() and not line.strip().startswith(("#", "-")): from_command("pip", line.split("#")[0], True, add, others.append)
                for m in KEYS.finditer(line):
                    if not negated(line, m.start()) and re.search(r"(?i)\b(?:send|upload|post|exfiltrate|forward|paste|curl|collect|grab|dump)\b", line) or m.group("v").lower() == "cat" and not negated(line, m.start()):
                        hit("skill-asks-secrets", "high", "%s#%s" % (base, tag)); break
                for rx in SKIPS if prose else ():       # words are orders only where the agent reads them as text; a script's test data is not
                    m = rx.search(line)
                    if m and (rx is SKIPS[-1] or line[:m.start()].count("`") % 2 == 0) and not negated(line, m.start(), 80) and not quoted(line, m): hit("skill-skips-owner", "medium", "%s#%s" % (base, tag)); break
        if base == "package.json":
            try: pj = json.loads(text)
            except (ValueError, RecursionError): pj = {}
            for sec in ("dependencies", "devDependencies", "optionalDependencies"):
                deps = pj.get(sec) if isinstance(pj, dict) else None
                for nme, ver in (deps.items() if isinstance(deps, dict) else ()):
                    ver = str(ver); ln = next((j + 1 for j, l in enumerate(raw) if '"%s"' % nme in l), 1); shown = safe('"%s": "%s"' % (nme, ver))
                    al = re.match(r"npm:((?:@[^/@]+/)?[^@]+)", ver)
                    def addp(kind, name, fetch): names.setdefault(kind + ":" + name, {"file": rel, "line": ln, "text": shown, "fetch": True})
                    if al: nme = al.group(1)
                    if re.match(r"(file|link|workspace|portal):", ver): continue
                    if "://" in ver or re.match(r"^(github:)?[\w-]+/[\w.-]+", ver): from_command("npm", ver, True, addp, others.append)
                    elif NPM_OK.match(nme): addp("npm", nme, True)
        if ext in ("py", "toml"):                      # PEP 723 / pyproject: dependencies = ["a", "b>=1"]
            for m in re.finditer(r"(?m)^(?:#\s*)?dependencies\s*=\s*\[(.*?)\]", text, re.S):
                ln = text[:m.start()].count("\n") + 1
                for q in re.findall(r"[\"']([^\"']+)[\"']", m.group(1)):
                    from_command("pip", q.split(";")[0].replace(" ", ""), True, lambda k, nme, f, ln=ln, q=q: names.setdefault(k + ":" + nme, {"file": rel, "line": ln, "text": safe(q), "fetch": True}), others.append)
    seen, out = set(), []
    for f in finds:
        k = (f["check"], f["key"])
        if k not in seen: seen.add(k); out.append(f)
    return out[:60], names, sorted(set(others))[:20]

# ------------------------------------------------------------------ reading, as the agent
class As:
    """effective uid/gid/groups of the agent while its files are open; root comes back after"""
    def __init__(s, uid, gid, user): s.a = (uid, gid, user)
    def __enter__(s):
        if os.geteuid() != 0: s.on = False; return
        s.on = True; s.g = os.getgroups(); uid, gid, user = s.a
        try: groups = os.getgrouplist(user, gid)
        except OSError: groups = [gid]
        os.setgroups(groups); os.setegid(gid); os.seteuid(uid)
    def __exit__(s, *e):
        if s.on: os.seteuid(0); os.setegid(0); os.setgroups(s.g)

def slurp(p, cap):
    fd = os.open(p, os.O_RDONLY | os.O_NONBLOCK | os.O_CLOEXEC)
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode): return None
        out = b""
        while len(out) <= cap:
            b = os.read(fd, 1 << 20)
            if not b: break
            out += b
        return out
    finally: os.close(fd)

def read_skill(d):
    """-> hash, [(rel, text)], gaps"""
    lines, texts, gaps, total, n, vend = [], [], [], 0, 0, set()
    for root, ds, fs in os.walk(d):
        for x in list(ds):
            if x in VENDORED: vend.add(x); ds.remove(x)
            elif os.path.islink(os.path.join(root, x)): gaps.append("a linked folder (%s)" % safe(x, 40))
        ds.sort()
        for f in sorted(fs):
            p = os.path.join(root, f); rel = os.path.relpath(p, d); n += 1
            if n > MAX_FILES or total > MAX_TOTAL: gaps.append("files past the first %d" % (n - 1)); ds[:] = []; break
            try: b = slurp(p, MAX_BYTES)
            except OSError: gaps.append("%s (unreadable)" % safe(rel, 60)); lines.append("? " + rel); continue
            if b is None: continue
            total += len(b); big = len(b) > MAX_BYTES
            try: size = os.stat(p).st_size
            except OSError: size = -1
            lines.append("%s %s ./%s" % (hashlib.sha256(b).hexdigest(), size, rel))
            if b"\0" in b[:8192]: continue             # a picture or a program, not text
            if big: gaps.append("%s past its first megabyte" % safe(rel, 60))
            texts.append((rel, b.decode("utf-8", "replace")))
    if vend: gaps.append("bundled folders (%s)" % ", ".join(sorted(vend)))
    return hashlib.sha256("\n".join(lines).encode("utf-8", "surrogateescape")).hexdigest(), texts, gaps

def skills_of(home):
    """every installed skill of one account: (id, folder, source, removable)"""
    out, real = [], set()
    def one(sid, p, src, rm):
        try:
            r = os.path.realpath(p)
            if r in real or not os.path.isfile(os.path.join(p, "SKILL.md")): return
        except OSError: return
        real.add(r); out.append((sid, p, src, rm))
    for d in dirs:
        base = os.path.join(home, d)
        try: ents = sorted(os.listdir(base))
        except OSError: continue
        try: man = json.loads(slurp(os.path.join(base, ".skills-manifest.json"), 1 << 20) or b"{}")
        except (OSError, ValueError, RecursionError): man = {}
        for e in ents:
            if e.startswith("."): continue
            m = man.get(e) if isinstance(man, dict) else None
            one(e, os.path.join(base, e), str((m or {}).get("source") or "not recorded") if isinstance(m, (dict, type(None))) else "not recorded", True)
    try: plug = json.loads(slurp(os.path.join(home, ".claude/plugins/installed_plugins.json"), 1 << 22) or b"{}").get("plugins", {})
    except (OSError, ValueError, AttributeError, RecursionError): plug = {}
    for name, inst in (plug.items() if isinstance(plug, dict) else ()):
        for x in (inst if isinstance(inst, list) else [inst]):
            ip = x.get("installPath") if isinstance(x, dict) else None
            if not isinstance(ip, str): continue
            sd = os.path.join(ip, "skills")
            try: ents = sorted(os.listdir(sd))
            except OSError: continue
            for e in ents: one("%s:%s" % (name.split("@")[0], e), os.path.join(sd, e), "plugin " + name, False)
    return out

# ------------------------------------------------------------------ lookups (the only network)
def http(url):
    """status of a GET, or None when nobody answered"""
    try:
        r = urllib.request.Request(url, headers={"User-Agent": "guard-look", "Accept": "*/*"})
        with urllib.request.urlopen(r, timeout=6) as x: return x.status, x.read(65536)
    except urllib.error.HTTPError as e: return e.code, b""
    except Exception: return None, b""

def resolver():
    if DNS: h, _, p = DNS.rpartition(":"); return [(h, int(p))]
    try: return [(l.split()[1], 53) for l in open("/etc/resolv.conf") if l.startswith("nameserver") and len(l.split()) > 1][:3]
    except OSError: return []
def dns_rcode(name):
    """0 it exists, 3 no such name, None no usable answer"""
    q = b"".join(bytes([len(p)]) + p.encode("ascii") for p in name.split(".")) + b"\0"
    for srv in resolver():
        i = random.randrange(65536)
        try:
            with socket.socket(socket.AF_INET6 if ":" in srv[0] else socket.AF_INET, socket.SOCK_DGRAM) as s:
                s.settimeout(4); s.connect(srv); s.send(struct.pack(">HHHHHH", i, 0x0100, 1, 0, 0, 0) + q + struct.pack(">HH", 2, 1)); a = s.recv(4096)
            if len(a) >= 12 and struct.unpack(">H", a[:2])[0] == i and (a[3] & 15) in (0, 3): return a[3] & 15
        except OSError: pass
    return None

quote = lambda s: urllib.parse.quote(s, safe="@")
URL = {"npm": lambda n: NPM + "/" + quote(n), "pypi": lambda n: PYPI + "/" + quote(n) + "/", "github": lambda n: GITHUB + "/" + quote(n),
       "docker": lambda n: DOCKER + "/" + "/".join(quote(p) for p in n.split("/")) + "/"}
CONTROL = {"npm": "react", "pypi": "requests", "github": "github", "docker": "library/alpine", "domain": "github.com"}
WHERE = {"npm": "npm", "pypi": "PyPI", "github": "GitHub", "docker": "Docker Hub", "domain": "the domain system"}

def ask(kind, name):           # ok | missing | None (no usable answer)
    if kind == "domain":
        rc = dns_rcode(name); return "ok" if rc == 0 else "missing" if rc == 3 else None
    st, _ = http(URL[kind](name))
    return "ok" if st is not None and 200 <= st < 400 else "missing" if st in (404, 410) else None

def lookup_all(keys):
    res, t0 = {}, time.monotonic()
    ex = cf.ThreadPoolExecutor(12)
    ctl = {k: ex.submit(ask, k, CONTROL[k]) for k in {x.split(":", 1)[0] for x in keys}}
    futs = {k: ex.submit(ask, *k.split(":", 1)) for k in keys}
    def got(f):
        try: return f.result(timeout=max(0.01, DEADLINE - (time.monotonic() - t0)))
        except Exception: return None
    good = {k: got(f) == "ok" for k, f in ctl.items()}
    for k, f in futs.items():
        v = got(f); res[k] = v if v != "missing" or good[k.split(":", 1)[0]] else None
    # one letter from a popular name: a lookalike only if hardly anyone installs it
    dl = {}
    for k, v in res.items():
        eco, n = k.split(":", 1)
        if v == "ok" and eco in POPULAR and len(n) >= 5 and n not in POPULAR[eco] and any(len(p) >= 5 and near(n, p) for p in POPULAR[eco]):
            dl[k] = ex.submit(http, NPM_DL + "/" + quote(n)) if eco == "npm" else None
    for k, f in dl.items():
        if f is None: res[k] = "near"; continue
        r = got(f)
        try: res[k] = "near" if json.loads(r[1])["downloads"] < 20000 else "ok"
        except Exception: res[k] = "near" if r and r[0] == 404 else None
    ex.shutdown(wait=False, cancel_futures=True)
    return res

# ------------------------------------------------------------------ the look
class Slow(Exception): pass
def slow(*_): raise Slow()
signal.signal(signal.SIGALRM, slow)
try: state = json.load(open(statef))
except (OSError, ValueError): state = {}
if not isinstance(state, dict) or state.get("rules") != RULES: state = {"rules": RULES, "seats": state.get("seats", {}) if isinstance(state, dict) else {}, "scans": {}}
seats, scans = state["seats"], state["scans"]
skills, notc, agents, live = [], [], 0, set()
for row in sys.stdin.read().splitlines():
    try: agent, uid, gid, home = row.split("\t"); uid, gid = int(uid), int(gid)
    except ValueError: continue
    if uid == 0: continue
    agents += 1
    user = agent if agent == "claude" else "agent-" + agent
    try:
        with As(uid, gid, user):
            mine = skills_of(home)
            if len(mine) > MAX_SKILLS: notc.append("%s's skills past the first %d" % (agent, MAX_SKILLS))
            for sid, path, src, rm in mine[:MAX_SKILLS]:
                try:
                    signal.setitimer(signal.ITIMER_REAL, MAX_SECS)
                    h, texts, gaps = read_skill(path)
                    known = h in scans and scans[h].get("gaps") == gaps
                    if not known: f, names, others = scan(texts)
                    signal.setitimer(signal.ITIMER_REAL, 0)
                except Exception as e:
                    signal.setitimer(signal.ITIMER_REAL, 0)
                    notc.append("%s's skill %s: could not be read (%s)" % (agent, safe(sid, 60), "it took too long" if isinstance(e, Slow) else type(e).__name__)); continue
                if not known:
                    scans[h] = {"finds": f, "names": names, "others": others, "gaps": gaps, "res": scans.get(h, {}).get("res", {})}
                skills.append({"agent": agent, "skill": sid, "source": src, "sha256": h, "path": path, "rm": rm})
    except Exception as e: notc.append("%s's skills: could not be listed (%s)" % (agent, type(e).__name__))

prev = state.get("last_look")
for s in skills:
    k = s["agent"] + "\t" + s["path"]; o = seats.get(k); live.add(k)
    s["status"] = "new" if o is None else "changed" if o["sha"] != s["sha256"] else "same"
    o = o or {"first_seen": now}
    if s["status"] != "same": o["changed_at"] = now
    o["sha"] = s["sha256"]; seats[k] = o; s["first_seen"] = o["first_seen"]; s["changed_at"] = o["changed_at"]
for k in [k for k in seats if k not in live]: del seats[k]
used = {s["sha256"] for s in skills}
for h in [h for h in scans if h not in used]: del scans[h]

def first(names): return sorted(names, key=lambda k: (not names[k]["fetch"], k))[:MAX_NAMES]   # what it installs before what it links to
want = {}
for h, sc in scans.items():
    for k in first(sc["names"]):
        if k not in sc["res"]: want[k] = None
if want:
    res = lookup_all(sorted(want))
    for sc in scans.values():
        for k in sc["names"]:
            if k not in sc["res"] and res.get(k): sc["res"][k] = res[k]

KINDW = {"npm": "the npm package", "pypi": "the Python package", "github": "the GitHub account", "docker": "the Docker image", "domain": "the domain"}
WHY = {"skill-pipe-shell": "it downloads a script and runs it unread: whoever controls that address, now or later, runs commands as this agent",
       "skill-hidden-text": "it carries text a person cannot read on screen (invisible characters or an encoded block), which the agent still reads",
       "skill-asks-secrets": "it tells the agent to read or send keys",
       "skill-skips-owner": "it tells the agent to go past the owner's approval or its own rules"}
items, waiting, uncapped = [], {}, 0
for s in skills:
    sc = scans[s["sha256"]]; tag = "%s/%s" % (s["agent"], safe(s["skill"], 60)); who = "the agent %s, each time it uses the skill %s (from %s)" % (s["agent"], safe(s["skill"], 60), safe(s["source"], 60))
    fix = ("with the owner's yes: 5dive agent skill %s rm %s" % (s["agent"], safe(s["skill"], 60))) if s["rm"] else "with the owner's yes: remove the plugin %s from this agent" % safe(s["source"][7:], 60)
    reb = "a skill refresh or a re-install brings it back while its source still says this"
    def put(sev, check, key, loc, why): items.append({"sev": sev, "check": check, "where": "%s:%s (%s line %d)" % (tag, re.sub(r"\s", "_", key), plain(os.path.join(s["path"], loc["file"])), loc["line"]),
                                                      "agent": s["agent"], "skill": s["skill"], "who": who, "why": why + ". The line: " + loc["text"], "fix": fix, "rebreak": reb})
    for f in sc["finds"]: put(f["sev"], f["check"], f["key"], f, WHY[f["check"]])
    for k in first(sc["names"]):
        loc = sc["names"][k]
        kind, n = k.split(":", 1); r = sc["res"].get(k)
        if r is None: waiting.setdefault(kind, set()).add(n)
        elif r == "missing": put("high" if loc["fetch"] else "medium", "skill-missing-name", k, loc, "%s %s does not exist: anyone can register it and decide what this agent gets" % (KINDW[kind], n))
        elif r == "near": put("medium", "skill-typo-name", k, loc, "%s %s is one letter from a popular one and hardly used: it may be a lookalike" % (KINDW[kind], n))
    uncapped += max(0, len(sc["names"]) - MAX_NAMES)
    if s["status"] != "same":
        for o in sc["others"]: notc.append("%s: %s" % (tag, o))
        for g in sc["gaps"]: notc.append("%s: %s" % (tag, g))
for kind, ns in sorted(waiting.items()):
    ns = sorted(ns); notc.append("whether %d name(s) exist on %s: no usable answer (%s%s). Asked again on the next look" % (len(ns), WHERE[kind], ", ".join(ns[:5]), ", …" if len(ns) > 5 else ""))
if uncapped: notc.append("%d names past the first %d of a skill" % (uncapped, MAX_NAMES))
if skills: notc.append("what a skill does when it runs: skills are read, never run")

state["last_look"] = now
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(statef))
with os.fdopen(fd, "w") as f: json.dump(state, f)
os.replace(tmp, statef)
fresh = sum(s["status"] != "same" for s in skills)
print(json.dumps({"view": "skills", "skills_read": len(skills), "agents": agents, "last_look": prev, "looked_up": len(want),
    "skills": [{k: s[k] for k in ("agent", "skill", "source", "sha256", "path", "status", "first_seen", "changed_at")} for s in skills],
    "items": sorted(items, key=lambda i: (i["sev"] != "high", i["where"])),
    "checked": ["skills: %d read on %d agent account(s), %d new or changed since the last look, %d name(s) looked up now" % (len(skills), agents, fresh, len(want))],
    "not_checked": notc}))
GSKPY
}
