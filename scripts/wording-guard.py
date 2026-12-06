#!/usr/bin/env python3
"""Public wording guard (DIVE-5627).

Our public repos name no country, city, partner or region-only service as a
market, a customer or a place we run. Agents write most of what lands here, so
the rule lives in this check rather than in a document: it reads every tracked
file, and on a pull request also its title, body, branch name and commit
messages. A hit fails the job and names the word.

No public text names that one country's LANGUAGE either (lodar, 2026-12-06,
DIVE-10006): where a language must be named, write "more languages" or "the
owner's language". The feature is fine and so are its codes: ru UI strings next
to zh, `lang=ru`, `TAP_STRINGS.ru`, and the word Cyrillic for the script. Where a
comment needs to name a partner, write "a partner". A tracked file's PATH is
read as well as its text.

Agents also refuse these words BEFORE a public push or pull request (the mod
guard's `public-wording` policy and `5dive push`), because this check only runs
once the pull request is already visible.

The deny list is stored base64-encoded so that this file, which every public
repo fetches, does not itself carry the words it refuses. Decode it with
`python3 scripts/wording-guard.py --print-patterns`.

Every public 5dive-ai repo runs this file from 5dive-ai/5dive@main through the
reusable workflow .github/workflows/wording-guard.yml; there is no second copy.

  python3 wording-guard.py                 scan the checkout (+ the PR, from env)
  python3 wording-guard.py --self-test     prove a hit is red and a clean tree green
  python3 wording-guard.py --text "..."    scan one string (exit 1 on a hit)
  python3 wording-guard.py --text-file F   scan one file's text, e.g. release notes

PR env (all optional): PR_TITLE, PR_BODY, PR_BRANCH, BASE_SHA, HEAD_SHA.
"""
import base64
import os
import re
import subprocess
import sys
import tempfile

_DENY_B64 = [
    "cnVzc2lh",
    "bW9zY293",
    "0LzQvtGB0LrQsg==",
    "KD88IVvQsC3Rj9GRXSnRgNC+0YHRgdC4",
    "KD88IVvQsC3Rj9GRXSnRgNGD0YHRgdC6",
    "KD88IVx3KdGA0YQoPyFcdyk=",
    "b2lub2E=",
    "dGltZXdlYg==",
    "eWFuZGV4",
    "0Y/QvdC00LXQutGB",
    "bW95c2tsYWQ=",
    "0LzQvtC5ID/RgdC60LvQsNC0",
    "KD8taTooPzwhW1x3Li1dKVthLXowLTldW2EtejAtOS1dKig/OlwuW2EtejAtOS1dKykqXC5ydSkoPyFbXHcoXFstXXxcLlthLXpdKQ==",
]
DENY = re.compile("|".join("(?:%s)" % base64.b64decode(p).decode() for p in _DENY_B64), re.I)

# Vendored data we do not write (emoji keyword tables, installed packages), and
# one owner exception (lodar, 2026-12-03): the marketplace's Felix pack ships
# archive-research skills whose whole subject is the records of the regions they
# cover. Only that skills folder is exempt; his card, persona and index entry
# are still scanned.
SKIP_PATHS = re.compile(r"(^|/)(node_modules|vendor)/|(^|/)emoji-data\.json$|^packs/felix/skills/")

ADVICE = ('public repos name no country, city, partner or region-only service, and no '
          'language of one. Write "more languages" or "the owner\'s language" (a code '
          'like ru is fine); for a partner write "a partner".')

MAX_BYTES = 2_000_000


def hits(text):
    return [m.group(0) for m in DENY.finditer(text)]


QUIET = False


def annotate(where, word, line=None):
    if QUIET:
        return
    loc = "file=%s,line=%d" % (where, line) if line else "title=%s" % where
    print('::error %s::found "%s": %s' % (loc, word, ADVICE))


def git(*args, cwd=None):
    return subprocess.run(["git", *args], cwd=cwd, capture_output=True, check=True).stdout


def scan_tree(cwd=None):
    bad = 0
    for raw in git("ls-files", "-z", cwd=cwd).split(b"\0"):
        path = raw.decode("utf-8", "replace")
        if not path or SKIP_PATHS.search(path):
            continue
        for w in hits(path):
            annotate(path, w, 1)
            bad += 1
        full = os.path.join(cwd or ".", path)
        try:
            if os.path.islink(full) or not os.path.isfile(full) or os.path.getsize(full) > MAX_BYTES:
                continue
            with open(full, "rb") as f:
                data = f.read()
        except OSError:
            continue
        if b"\0" in data:
            continue
        for n, line in enumerate(data.decode("utf-8", "replace").splitlines(), 1):
            for w in hits(line):
                annotate(path, w, n)
                bad += 1
    return bad


def scan_pr(env, cwd=None):
    bad = 0
    for label in ("PR_TITLE", "PR_BODY", "PR_BRANCH"):
        for w in hits(env.get(label) or ""):
            annotate(label.lower().replace("_", " "), w)
            bad += 1
    base, head = env.get("BASE_SHA"), env.get("HEAD_SHA")
    if base and head:
        log = git("log", "--format=%H%x00%B%x1e", "%s..%s" % (base, head), cwd=cwd).decode("utf-8", "replace")
        for entry in log.split("\x1e"):
            sha, _, msg = entry.strip().partition("\0")
            for w in hits(msg):
                annotate("commit " + sha[:12], w)
                bad += 1
    return bad


def self_test():
    """The guard must be red on a hit and green without one, and keep language words."""
    global QUIET
    QUIET = True
    word = base64.b64decode("TW9zY293").decode()
    # DIVE-10006: the language's name, in English and in its own adjective forms.
    lang = base64.b64decode("UnVzc2lhbg==").decode()
    lang_own = [base64.b64decode(b).decode() for b in ("0YDRg9GB0YHQutC4", "0KDQvtGB0YHQuNC4")]
    fails = []

    def expect(name, got, want):
        print("  %s %s" % ("ok  " if got == want else "FAIL", name))
        if got != want:
            fails.append(name)

    with tempfile.TemporaryDirectory() as d:
        git("init", "-q", cwd=d)
        git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "base", cwd=d)
        base = git("rev-parse", "HEAD", cwd=d).decode().strip()
        with open(os.path.join(d, "a.md"), "w") as f:
            f.write("Voice covers 99+ languages; ru strings sit next to zh, lang=ru.\n"
                    "TAP_STRINGS.ru and LITE_STRINGS.ru.failed are i18n tables.\n"
                    "Cyrillic case forms; a captcha on a Cyrillic-script page.\n")
        git("add", "a.md", cwd=d)
        git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "clean", cwd=d)
        expect("a clean tree (language words only) is green", scan_tree(d), 0)
        head = git("rev-parse", "HEAD", cwd=d).decode().strip()
        expect("a clean PR is green", scan_pr({"PR_TITLE": "fix: x", "BASE_SHA": base, "HEAD_SHA": head}, d), 0)
        with open(os.path.join(d, "a.md"), "a") as f:
            f.write("Reminders fire at 9 %s time.\n" % word)
        git("add", "a.md", cwd=d)
        git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "tz for %s" % word, cwd=d)
        head = git("rev-parse", "HEAD", cwd=d).decode().strip()
        expect("a tracked file naming the city is red", scan_tree(d) > 0, True)
        expect("a commit message naming the city is red", scan_pr({"BASE_SHA": base, "HEAD_SHA": head}, d) > 0, True)
    expect("a PR title naming the city is red", scan_pr({"PR_TITLE": "feat: %s timezone" % word}) > 0, True)
    expect("a PR body naming the city is red", scan_pr({"PR_BODY": "for %s users" % word}) > 0, True)
    expect("a branch name naming the city is red", scan_pr({"PR_BRANCH": "fix/%s-tz" % word.lower()}) > 0, True)
    # DIVE-10006: the language's name is red everywhere, in any case and with any suffix.
    expect("a PR title naming the language is red", scan_pr({"PR_TITLE": "feat: install pages in %s" % lang}) > 0, True)
    expect("the language in lower case, as a branch, is red",
           scan_pr({"PR_BRANCH": "route-install-%s" % lang.lower()}) > 0, True)
    expect("the language as a code identifier is red", len(hits("export function %sForms()" % lang.lower())) > 0, True)
    expect("the language as a hyphenated adjective is red", len(hits("a %s-language page" % lang)) > 0, True)
    for i, w in enumerate(lang_own):
        expect("the language's own word form %d is red" % (i + 1), len(hits("%s text" % w)) > 0, True)
    expect("the code ru, the word Cyrillic and more languages stay green",
           len(hits("lang=ru; Cyrillic letters; more languages; the owner's language")), 0)
    with tempfile.TemporaryDirectory() as d:
        git("init", "-q", cwd=d)
        os.makedirs(os.path.join(d, "changelog.d"))
        with open(os.path.join(d, "changelog.d", "pages-in-%s.md" % lang.lower()), "w") as f:
            f.write("install pages in more languages\n")
        git("add", "-A", cwd=d)
        expect("a tracked PATH naming the language is red", scan_tree(d) > 0, True)
    print("self-test: %s" % ("FAIL " + ", ".join(fails) if fails else "all arms pass"))
    return 1 if fails else 0


def main(argv):
    if "--self-test" in argv:
        return self_test()
    if "--print-patterns" in argv:
        for p in _DENY_B64:
            print(base64.b64decode(p).decode())
        return 0
    if "--text" in argv or "--text-file" in argv:
        if "--text" in argv:
            text = argv[argv.index("--text") + 1]
        else:
            with open(argv[argv.index("--text-file") + 1], encoding="utf-8", errors="replace") as f:
                text = f.read()
        found = hits(text)
        for w in found:
            print('found "%s": %s' % (w, ADVICE))
        return 1 if found else 0
    bad = scan_tree() + scan_pr(os.environ)
    if bad:
        print("wording-guard: %d hit(s). %s" % (bad, ADVICE))
        return 1
    print("wording-guard: clean")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
