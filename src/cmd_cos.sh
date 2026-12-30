# DIVE-320 — Chief of Staff (CoS) managed-bot provisioning.
#
# `5dive agent cos set|verify|mint-link|claim|rotate` — wraps the embedded
# cos-lib + cos-runner (Bot API 9.6 managed bots). A customer-owned CoS bot (Bot
# Management Mode ON) mints + manages a dedicated child bot per agent, killing the
# manual BotFather token paste. Per-customer CoS only (no central manager = no
# fleet SPOF; detach-after-mint is impossible, verified). The TS is embedded so
# the bundle is self-contained on any box; written to /opt/5dive on first use.

COS_ENV_DEFAULT="/etc/5dive/connectors/cos.env"
# Overridable for the harness only (DIVE-7861); sudo resets the environment, so
# a root run always writes /opt/5dive.
COS_RUN_DIR="${COS_RUN_DIR:-/opt/5dive}"

_cos_resolve_bun() {
  local c
  for c in /usr/local/bin/bun /home/claude/.bun/bin/bun; do
    [[ -x "$c" ]] && { printf '%s' "$c"; return 0; }
  done
  c=$(sudo -u claude -i bash -lc 'command -v bun' 2>/dev/null | tail -1)
  [[ -x "$c" ]] && { printf '%s' "$c"; return 0; }
  printf '/usr/local/bin/bun'
}

# DIVE-7861: can this caller write the runner dir? A seat without root used to
# reach `mkdir`/`cat >` under `set -e` and die in the generic "exited 1 without
# reporting a reason" banner, which tells the caller the effect is UNKNOWN.
_cos_run_dir_writable() {
  mkdir -p "$COS_RUN_DIR" 2>/dev/null && [[ -d "$COS_RUN_DIR" && -w "$COS_RUN_DIR" && -x "$COS_RUN_DIR" ]]
}

# Replace <path> with stdin only when the bytes differ (DIVE-7861: every call,
# `verify` included, used to rewrite both files). Written beside the target and
# renamed in, so a concurrent run never imports a half-written module.
_cos_put() { # <path>  (content on stdin)
  local t; t=$(mktemp "$1.XXXXXX")
  cat >"$t"
  if cmp -s "$t" "$1"; then rm -f "$t"; else chmod 644 "$t"; mv -f "$t" "$1"; fi
}

# Write the embedded TS modules to /opt/5dive (idempotent). cos-runner imports
# ./cos-lib.ts so both must sit in the same dir.
_cos_install_runner() {
  mkdir -p "$COS_RUN_DIR"
  _cos_put "$COS_RUN_DIR/cos-lib.ts" <<'COS_LIB_TS'
// DIVE-320 — Chief of Staff (CoS) minting core.
//
// A CoS bot is a customer-owned Telegram bot with Bot Management Mode ON
// (can_manage_bots=true). It creates + manages a dedicated child bot per agent
// on the customer's behalf, via Bot API 9.6 "Managed Bots" — replacing the
// manual BotFather token-paste in onboarding.
//
// This module is the pure, side-effect-light core (raw api.telegram.org calls,
// no filesystem) so it can be driven by the CLI bash commands AND unit-tested.
// Architecture: per-customer CoS only (no central manager) — a CoS can fetch the
// token of any child it created, so a leak is contained to one customer's fleet.
// (Detach-after-mint is impossible: verified no detach API exists, 2026-06-13.)

const API = (token: string, method: string) =>
  `https://api.telegram.org/bot${token}/${method}`;

export type TgResult<T> = { ok: true; result: T } | { ok: false; error_code?: number; description?: string };

async function call<T = unknown>(token: string, method: string, params: Record<string, unknown> = {}): Promise<TgResult<T>> {
  try {
    const res = await fetch(API(token, method), {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(params),
    });
    return (await res.json()) as TgResult<T>;
  } catch (e) {
    return { ok: false, description: `transport: ${(e as Error).message}` };
  }
}

export type CosIdentity = { id: number; username: string; canManageBots: boolean };

/** A Telegram failure that means the TOKEN itself is dead — the bot was deleted
 *  and recreated (Telegram issues a new token and deactivates the old one we
 *  cached), revoked, or otherwise invalid. Distinct from a transient/transport
 *  error so callers can give actionable "re-set the token" guidance instead of
 *  leaking the raw "Forbidden: user is deactivated". (DIVE-482) */
export function isStaleToken(r: { error_code?: number; description?: string }): boolean {
  const code = r.error_code;
  const d = (r.description ?? "").toLowerCase();
  return code === 401 || code === 403
    || d.includes("deactivated") || d.includes("unauthorized")
    || d.includes("bot was blocked") || d.includes("token is invalid");
}

/** Verify a token is a usable CoS: reachable AND has Bot Management Mode on. */
export async function verifyCos(cosToken: string): Promise<
  { ok: true; cos: CosIdentity } | { ok: false; reason: "stale_token" | "unreachable" | "not_manager"; detail?: string }
> {
  const me = await call<{ id: number; username: string; can_manage_bots?: boolean }>(cosToken, "getMe");
  if (!me.ok) {
    // DIVE-482: a dead token (deleted+recreated CoS, revoked, …) is not the same
    // as "Telegram unreachable" — flag it so claim can tell the customer to
    // re-set the token rather than failing with a cryptic Telegram error.
    if (isStaleToken(me)) return { ok: false, reason: "stale_token", detail: me.description };
    return { ok: false, reason: "unreachable", detail: me.description };
  }
  if (!me.result.can_manage_bots)
    return { ok: false, reason: "not_manager", detail: "Bot Management Mode is off (BotFather → Bot Settings → Bot Management Mode → ON)" };
  return { ok: true, cos: { id: me.result.id, username: me.result.username, canManageBots: true } };
}

/** Build the one-tap deep link that prefills the child bot's username. */
export function mintDeepLink(cosUsername: string, suggestedUsername: string): string {
  return `https://t.me/newbot/${cosUsername}/${suggestedUsername}`;
}

export type MintedChild = { botId: number; username: string; ownerId: number };

/**
 * Poll the CoS's update queue for a managed_bot create. Returns the new child
 * once seen (optionally filtered to a target username). NOTE: getUpdates has a
 * single consumer — in production this runs inside the dedicated CoS listener,
 * never alongside another poller on the same token.
 */
export async function awaitMintedChild(
  cosToken: string,
  opts: { targetUsername?: string; timeoutMs?: number; offset?: number } = {},
): Promise<{ ok: true; child: MintedChild; nextOffset: number } | { ok: false; reason: "timeout" | "error"; detail?: string }> {
  const deadline = Date.now() + (opts.timeoutMs ?? 120_000);
  let offset = opts.offset ?? 0;
  // eslint-disable-next-line no-constant-condition
  while (Date.now() < deadline) {
    const ups = await call<Array<Record<string, any>>>(cosToken, "getUpdates", {
      timeout: 25,
      offset,
      allowed_updates: ["managed_bot"],
    });
    if (!ups.ok) return { ok: false, reason: "error", detail: ups.description };
    for (const u of ups.result) {
      offset = Math.max(offset, (u.update_id ?? 0) + 1);
      const mb = u.managed_bot ?? u.message?.managed_bot_created;
      const bot = mb?.bot;
      const owner = mb?.user ?? u.message?.from;
      if (bot?.id && (!opts.targetUsername || bot.username === opts.targetUsername)) {
        return { ok: true, child: { botId: bot.id, username: bot.username, ownerId: owner?.id ?? 0 }, nextOffset: offset };
      }
    }
  }
  return { ok: false, reason: "timeout" };
}

/** Fetch the bot token of a child the CoS manages. `stale` marks a dead-token
 *  failure (DIVE-482) so the caller can self-heal/re-mint instead of bailing. */
export async function getChildToken(cosToken: string, childBotId: number): Promise<{ ok: true; token: string } | { ok: false; detail?: string; stale?: boolean }> {
  const r = await call<string | { token: string }>(cosToken, "getManagedBotToken", { user_id: childBotId });
  if (!r.ok) return { ok: false, detail: r.description, stale: isStaleToken(r) };
  const token = typeof r.result === "string" ? r.result : r.result.token;
  return { ok: true, token };
}

/** Rotate a child's token (e.g. on suspected leak). Invalidates the old one. */
export async function rotateChildToken(cosToken: string, childBotId: number): Promise<{ ok: true; token: string } | { ok: false; detail?: string }> {
  const r = await call<string | { token: string }>(cosToken, "replaceManagedBotToken", { user_id: childBotId });
  if (!r.ok) return { ok: false, detail: r.description };
  const token = typeof r.result === "string" ? r.result : r.result.token;
  return { ok: true, token };
}

/** Auto-configure a freshly minted child bot: display name, description, avatar. */
export async function configureChild(
  childToken: string,
  cfg: { name?: string; description?: string; shortDescription?: string; avatarPng?: Uint8Array },
): Promise<{ ok: true } | { ok: false; failed: string[] }> {
  const failed: string[] = [];
  if (cfg.name) {
    const r = await call(childToken, "setMyName", { name: cfg.name });
    if (!r.ok) failed.push(`name:${r.description}`);
  }
  if (cfg.description) {
    const r = await call(childToken, "setMyDescription", { description: cfg.description });
    if (!r.ok) failed.push(`description:${r.description}`);
  }
  if (cfg.shortDescription) {
    const r = await call(childToken, "setMyShortDescription", { short_description: cfg.shortDescription });
    if (!r.ok) failed.push(`shortDescription:${r.description}`);
  }
  if (cfg.avatarPng) {
    // Bot API 9.6 setMyProfilePhoto needs the InputProfilePhoto wrapper +
    // multipart attach:// — a raw photo field fails "photo isn't specified".
    const fd = new FormData();
    fd.append("photo", JSON.stringify({ type: "static", photo: "attach://pic" }));
    fd.append("pic", new Blob([cfg.avatarPng], { type: "image/png" }), "avatar.png");
    try {
      const res = await fetch(API(childToken, "setMyProfilePhoto"), { method: "POST", body: fd });
      const j = (await res.json()) as TgResult<boolean>;
      if (!j.ok) failed.push(`avatar:${j.description}`);
    } catch (e) {
      failed.push(`avatar:transport:${(e as Error).message}`);
    }
  }
  return failed.length ? { ok: false, failed } : { ok: true };
}
COS_LIB_TS
  _cos_put "$COS_RUN_DIR/cos-runner.ts" <<'COS_RUNNER_TS'
// DIVE-320 — thin CLI runner over cos-lib. Invoked by the bash `5dive agent cos`
// command. Each subcommand prints a single JSON line on stdout (machine-readable
// for the dashboard) and exits non-zero on failure.
//
// v1 deliberately has NO always-on listener service: a freshly minted child's
// managed_bot update sits in the CoS getUpdates queue until claimed, so `claim`
// does a short on-demand poll — same pattern as `team-bot discover`. The CoS bot
// is dedicated (no plugin polls it), so on-demand getUpdates is safe.
//
// Subcommands:
//   verify                                   -> {ok, username, id}
//   mint-link  --suggested=<uname>           -> {ok, deepLink, suggested}
//   claim      --suggested=<uname> --name=<agent> [--avatar=<png path>]
//                                            -> {ok, token, botId, username} (configures child)
//   rotate     --bot-id=<id>                 -> {ok, token}

import { verifyCos, mintDeepLink, awaitMintedChild, getChildToken, rotateChildToken, configureChild } from "./cos-lib.ts";
import { readFileSync, readdirSync, unlinkSync, existsSync } from "node:fs";

const COS_ENV = process.env.COS_ENV_FILE || "/etc/5dive/connectors/cos.env";

// DIVE-453: when an always-on CoS listener owns getUpdates on this token (the
// team-group relay rides the CoS bot), `claim` must NOT poll getUpdates itself
// (two consumers = 409). The listener spools each minted child to this dir;
// claim reads + consumes it instead. The marker is PERSISTED in cos.env (the
// same file the CoS token comes from), written by `team-group shared --use-cos`
// when it wires the fleet onto the CoS listener — a transient env export can't
// reach a later claim process. Absent => no listener => direct getUpdates (the
// original DIVE-320 path, byte-identical for boxes that never ran --use-cos).
function claimSpoolDir(): string | undefined {
  if (process.env.COS_CLAIM_SPOOL_DIR) return process.env.COS_CLAIM_SPOOL_DIR.trim();
  try {
    const m = readFileSync(COS_ENV, "utf8").match(/^\s*COS_CLAIM_SPOOL_DIR\s*=\s*(.+?)\s*$/m);
    if (m) return m[1].replace(/^["']|["']$/g, "").trim();
  } catch {}
  return undefined;
}
const CLAIM_SPOOL_DIR = claimSpoolDir();

// Poll the listener's spool for a minted child, consuming (deleting) the match.
async function awaitMintedChildFromSpool(
  spoolDir: string,
  opts: { targetUsername?: string; timeoutMs?: number } = {},
): Promise<{ ok: true; child: { botId: number; username: string; ownerId: number } } | { ok: false; reason: "timeout" }> {
  const deadline = Date.now() + (opts.timeoutMs ?? 120_000);
  while (Date.now() < deadline) {
    try {
      if (existsSync(spoolDir)) {
        for (const f of readdirSync(spoolDir).filter((n) => n.endsWith(".json"))) {
          if (opts.targetUsername && f !== `${opts.targetUsername}.json`) continue;
          const p = `${spoolDir}/${f}`;
          try {
            const c = JSON.parse(readFileSync(p, "utf8"));
            unlinkSync(p);
            if (c?.botId) return { ok: true, child: { botId: c.botId, username: c.username, ownerId: c.ownerId ?? 0 } };
          } catch {}
        }
      }
    } catch {}
    await new Promise((r) => setTimeout(r, 500));
  }
  return { ok: false, reason: "timeout" };
}

function cosToken(): string {
  // A pasted token (pre-persist verify, used by the dashboard) takes precedence.
  if (process.env.COS_TOKEN_OVERRIDE) return process.env.COS_TOKEN_OVERRIDE.trim();
  const raw = readFileSync(COS_ENV, "utf8");
  // Accept either TEST_TG_COS_BOT_TOKEN (current) or COS_BOT_TOKEN.
  const m = raw.match(/^\s*(?:TEST_TG_COS_BOT_TOKEN|COS_BOT_TOKEN)\s*=\s*(.+?)\s*$/m);
  if (!m) throw new Error(`no CoS token in ${COS_ENV}`);
  return m[1].replace(/^["']|["']$/g, "").trim();
}

function arg(name: string): string | undefined {
  const p = process.argv.find((a) => a.startsWith(`--${name}=`));
  return p ? p.slice(name.length + 3) : undefined;
}

// Every failure call site below emits { ok:false, reason, detail } — the shape
// claim/rotate's internal bash parsing (`.token`/`.reason`) relies on. But
// src/lib/output.sh's fail() is the ONLY other place in the codebase that sets
// the documented --json contract's failure shape, {ok:false,error:{message}},
// and the dashboard's execAgent parses envelopes against that contract
// literally (DIVE-2331/DIVE-2334, see community/wiki/cos-runner-emits-ok-false-without-an-error-key.md).
// Inject `error` here instead of at each call site so both shapes are always
// satisfied without touching the reason/detail parsing.
function out(obj: Record<string, unknown>): never {
  if (obj.ok === false && !("error" in obj)) {
    const message =
      typeof obj.detail === "string" ? obj.detail : typeof obj.reason === "string" ? obj.reason : "cos command failed";
    obj = { ...obj, error: { message } };
  }
  process.stdout.write(JSON.stringify(obj) + "\n");
  process.exit(obj.ok ? 0 : 1);
}

const sub = process.argv[2];

try {
  const token = cosToken();

  // verify + mint-link wrap their result in the standard CLI envelope
  // {ok:true,data:{...}} so the dashboard's execAgent (which extracts `.data`)
  // reads them like any other command. (claim/rotate stay bare — they're
  // parsed by the create-path bash via `.token`/`.reason`, not the dashboard.)
  if (sub === "verify") {
    const v = await verifyCos(token);
    if (!v.ok) out({ ok: false, reason: v.reason, detail: v.detail });
    out({ ok: true, data: { username: v.cos.username, id: v.cos.id } });
  }

  if (sub === "mint-link") {
    const suggested = arg("suggested");
    if (!suggested) out({ ok: false, detail: "--suggested=<username> required" });
    const v = await verifyCos(token);
    if (!v.ok) out({ ok: false, reason: v.reason, detail: v.detail });
    out({ ok: true, data: { deepLink: mintDeepLink(v.cos.username, suggested!), suggested } });
  }

  if (sub === "claim") {
    const suggested = arg("suggested");
    const name = arg("name");
    if (!suggested || !name) out({ ok: false, detail: "--suggested and --name required" });
    // DIVE-482: fail fast + clearly if the CoS token itself is dead (the customer
    // deleted+recreated the CoS bot → Telegram issued a new token and deactivated
    // the one we cached). No manager sits above a per-customer CoS, so we cannot
    // auto-refetch it — tell them exactly how to fix it instead of surfacing a
    // cryptic "Forbidden: user is deactivated" from a downstream call. (getMe is
    // not getUpdates, so this never 409s against an always-on listener.)
    const cosCheck = await verifyCos(token);
    if (!cosCheck.ok && cosCheck.reason === "stale_token")
      out({ ok: false, reason: "cos_token_stale", detail: "Your Chief-of-Staff bot token is no longer valid — the bot looks deleted/recreated (Telegram issues a NEW token and deactivates the old one). Re-run `5dive agent cos set --token=<new token from BotFather>`. Tip: don't delete & recreate a bot with the same name — make a new one, or rotate the token in BotFather." });
    if (!cosCheck.ok && cosCheck.reason === "not_manager")
      out({ ok: false, reason: "not_manager", detail: cosCheck.detail });
    if (!cosCheck.ok)
      out({ ok: false, reason: "error", detail: cosCheck.detail });
    const timeoutMs = Number(arg("timeout-ms") ?? 15_000);
    const minted = CLAIM_SPOOL_DIR
      ? await awaitMintedChildFromSpool(CLAIM_SPOOL_DIR, { targetUsername: suggested, timeoutMs })
      : await awaitMintedChild(token, { targetUsername: suggested, timeoutMs });
    if (!minted.ok) out({ ok: false, reason: minted.reason, detail: (minted as any).detail });
    const t = await getChildToken(token, minted.child.botId);
    if (!t.ok && t.stale)
      // DIVE-482: CoS is alive (verified above) but the just-minted child token is
      // already dead — the child username was deleted+recreated, so the mint event
      // we read points at a now-deactivated bot. Re-mint it cleanly (don't reuse a
      // deleted bot's name) rather than failing cryptically.
      out({ ok: false, reason: "child_token_stale", detail: `The bot @${minted.child.username} was just minted but its token is already invalid — it was likely deleted & recreated under the same name. Delete it in your CoS and create a fresh one (a new name avoids Telegram's deactivated-token reuse).` });
    if (!t.ok) out({ ok: false, detail: t.detail });
    const avatarPath = arg("avatar");
    const display = name!.charAt(0).toUpperCase() + name!.slice(1);
    await configureChild(t.token, {
      name: display,
      description: `${display} — a 5dive agent.`,
      shortDescription: "5dive agent",
      avatarPng: avatarPath ? new Uint8Array(readFileSync(avatarPath)) : undefined,
    });
    // ownerId = the Telegram user who created the child via the deep link
    // (ManagedBotUpdated.user.id). The create path seeds it as the allowed
    // user so the bot auto-pairs — no "message the bot, paste a code" step.
    out({ ok: true, token: t.token, botId: minted.child.botId, username: minted.child.username, ownerId: minted.child.ownerId });
  }

  if (sub === "rotate") {
    const botId = Number(arg("bot-id"));
    if (!botId) out({ ok: false, detail: "--bot-id=<id> required" });
    const r = await rotateChildToken(token, botId);
    if (!r.ok) out({ ok: false, detail: r.detail });
    out({ ok: true, token: r.token });
  }

  if (sub === "set-avatar") {
    // The caller passes the AGENT's OWN bot token via COS_TOKEN_OVERRIDE (a
    // bot sets its own profile photo — no CoS token needed). Reuses the proven
    // InputProfilePhoto attach:// path in configureChild.
    const avatar = arg("avatar");
    if (!avatar) out({ ok: false, detail: "--avatar=<png path> required" });
    const res = await configureChild(token, { avatarPng: new Uint8Array(readFileSync(avatar!)) });
    if (!res.ok) out({ ok: false, detail: `setMyProfilePhoto failed: ${res.failed.join(", ")}` });
    out({ ok: true });
  }

  out({ ok: false, detail: `unknown cos subcommand: ${sub} (verify|mint-link|claim|rotate|set-avatar)` });
} catch (e) {
  out({ ok: false, detail: (e as Error).message });
}
COS_RUNNER_TS
}

cmd_agent_cos() {
  local sub="${1:-}"; shift || true
  case "$sub" in set|verify|mint-link|claim|rotate|set-avatar) ;; *)
    fail "$E_USAGE" "usage: 5dive agent cos set|verify|mint-link|claim|rotate|set-avatar [--token=<tok>] [--suggested=<uname>] [--name=<agent>] [--agent=<name>] [--avatar=<png>] [--bot-id=<id>]" ;;
  esac
  local cos_env="${COS_ENV_FILE:-$COS_ENV_DEFAULT}"
  # DIVE-7861: refuse BEFORE the runner is touched, with doctor's refusal (rc
  # E_PERMISSION; a seat whose sudo grant covers this is re-run under it).
  if ! _cos_run_dir_writable; then
    (( EUID == 0 )) && fail "$E_PERMISSION" "cannot write the Chief of Staff runner to $COS_RUN_DIR (5dive agent cos $sub)"
    require_root "agent cos $sub"
  fi
  _cos_install_runner
  local bun; bun=$(_cos_resolve_bun)

  # `set` persists a pasted CoS token after verifying Bot Management Mode is on.
  if [[ "$sub" == "set" ]]; then
    local tok="" a
    for a in "$@"; do case "$a" in --token=*) tok="${a#--token=}" ;; esac; done
    # `--token=-` reads the token from stdin so the secret never enters argv
    # (and thus never lands in /proc/<pid>/cmdline, shelld's audit log, or
    # server access logs). This is the path the dashboard's exec tunnel uses —
    # same pattern as `auth set --api-key=-`. A TTY with `-` is a usage error.
    if [[ "$tok" == "-" ]]; then
      [[ -t 0 ]] && fail "$E_USAGE" "--token=- expects the CoS bot token on stdin"
      tok=$(cat)
      tok="${tok//[$'\r\n\t ']/}"
    fi
    [[ -n "$tok" ]] || fail "$E_USAGE" "usage: 5dive agent cos set --token=<cos bot token>  (or --token=- to read from stdin)"
    # `|| true`: the runner exits 1 when the token can't be verified (bad token,
    # Bot-Management-Mode off, network) and prints its {ok:false,reason,detail}
    # JSON on stdout. Without the guard, `set -e` aborts on the non-zero command
    # substitution BEFORE we can inspect/echo $res, so the dashboard's exec
    # tunnel got an empty body and could never show the not_manager hint. We
    # branch on the JSON content below, not the exit code, so swallowing it here
    # is correct.
    local res; res=$(COS_TOKEN_OVERRIDE="$tok" "$bun" "$COS_RUN_DIR/cos-runner.ts" verify) || true
    if [[ "$res" == *'"ok":true'* ]]; then
      mkdir -p "$(dirname "$cos_env")"
      ( umask 077; printf 'TEST_TG_COS_BOT_TOKEN=%s\n' "$tok" > "$cos_env" )
      chmod 600 "$cos_env"
      printf '%s\n' "$res"
      return 0
    fi
    printf '%s\n' "$res"; return 1
  fi

  # `set-avatar` sets a SPECIFIC agent's bot profile photo. A bot sets its own
  # photo with its OWN token, so this needs the agent's token (not the CoS one)
  # — works for any telegram agent, cos-minted or pasted. Resolve the agent's
  # stored TELEGRAM_BOT_TOKEN and hand it to the runner via COS_TOKEN_OVERRIDE.
  if [[ "$sub" == "set-avatar" ]]; then
    local agent="" avatar="" a
    for a in "$@"; do case "$a" in --agent=*) agent="${a#--agent=}" ;; --avatar=*) avatar="${a#--avatar=}" ;; esac; done
    [[ -n "$agent" && -n "$avatar" ]] || fail "$E_USAGE" "usage: 5dive agent cos set-avatar --agent=<name> --avatar=<png path>"
    valid_name "$agent" || fail "$E_VALIDATION" "invalid --agent (lowercase letters/digits/hyphens, start letter, <=16 chars)"
    _own_rights_take avatar "$avatar" && [[ -r "$avatar" ]] || fail "$E_NOT_FOUND" "--avatar not readable: $avatar"
    local tok_env="$(dirname "$cos_env")/telegram-${agent}.env" atok
    tg_token_need_root "$tok_env" agent cos set-avatar   # DIVE-9491: another seat's token is root's
    [[ -r "$tok_env" ]] || fail "$E_NOT_FOUND" "no telegram token for agent '$agent' at $tok_env (is it a telegram agent?)"
    atok=$(sudo grep -m1 -oP '(?<=^TELEGRAM_BOT_TOKEN=).*' "$tok_env" 2>/dev/null | tr -d '"'"'"'' | tr -d '[:space:]') || atok=""
    [[ -n "$atok" ]] || fail "$E_NOT_FOUND" "TELEGRAM_BOT_TOKEN empty/missing in $tok_env"
    # DIVE-5104: the bot photo and the dashboard portrait are the same face, so
    # this also writes the agent's canonical ~/.claude/avatar.png. Best-effort:
    # the Telegram call is what was asked for, and it still runs.
    local _av_why
    _av_why=$(_agent_avatar_install "$agent" "$avatar") \
      || warn "Telegram photo only — the dashboard avatar was not written: $_av_why"
    COS_TOKEN_OVERRIDE="$atok" "$bun" "$COS_RUN_DIR/cos-runner.ts" set-avatar --avatar="$avatar"
    return $?
  fi

  # `rotate --agent=<name>` (DIVE-324): rotate a CoS-minted child bot token AND
  # apply it to the agent. Rotating only at Telegram's end (the bare
  # `rotate --bot-id` runner call) would strand the agent on a now-dead token —
  # so resolve the agent's current bot-id from its stored token (the "<botId>:"
  # prefix), rotate via the runner, write the new token back, and restart so the
  # plugin reloads it. `rotate --bot-id=<id>` (raw, no apply) still falls through
  # to the runner below for advanced/manual use.
  if [[ "$sub" == "rotate" ]]; then
    local r_agent="" a
    for a in "$@"; do case "$a" in --agent=*) r_agent="${a#--agent=}" ;; esac; done
    if [[ -n "$r_agent" ]]; then
      for a in "$@"; do case "$a" in --bot-id=*) fail "$E_USAGE" "--agent and --bot-id are mutually exclusive (--agent resolves the bot-id from the agent's stored token)" ;; esac; done
      valid_name "$r_agent" || fail "$E_VALIDATION" "invalid --agent (lowercase letters/digits/hyphens, start letter, <=16 chars)"
      [[ -r "$cos_env" ]] || fail "$E_NOT_FOUND" "no CoS token at $cos_env — run: 5dive agent cos set --token=<token>"
      local tok_env="$(dirname "$cos_env")/telegram-${r_agent}.env" atok
      tg_token_need_root "$tok_env" agent cos rotate   # DIVE-9491
      [[ -r "$tok_env" ]] || fail "$E_NOT_FOUND" "no telegram token for agent '$r_agent' at $tok_env (is it a telegram agent?)"
      atok=$(sudo grep -m1 -oP '(?<=^TELEGRAM_BOT_TOKEN=).*' "$tok_env" 2>/dev/null | tr -d '"'"'"'' | tr -d '[:space:]') || atok=""
      [[ -n "$atok" ]] || fail "$E_NOT_FOUND" "TELEGRAM_BOT_TOKEN empty/missing in $tok_env"
      local botid="${atok%%:*}"
      [[ "$botid" =~ ^[0-9]+$ ]] || fail "$E_VALIDATION" "could not derive a bot-id from agent '$r_agent' token (is it a CoS-minted bot?)"
      # Rotate at the CoS end (replaceManagedBotToken). `|| true` so we can branch
      # on the JSON, not errexit (same idiom as `set` above).
      local res; res=$(COS_ENV_FILE="$cos_env" "$bun" "$COS_RUN_DIR/cos-runner.ts" rotate --bot-id="$botid") || true
      [[ "$res" == *'"ok":true'* ]] || { printf '%s\n' "$res"; return 1; }
      local newtok; newtok=$(jq -r '.token // empty' <<<"$res" 2>/dev/null)
      [[ -n "$newtok" ]] || fail "$E_GENERIC" "rotate returned no token: $res"
      # Apply: persist the new token + restart so the running plugin reloads it.
      # The old token is already dead at Telegram, so this must not be skipped.
      write_channel_secret telegram "$r_agent" TELEGRAM_BOT_TOKEN "$newtok"
      systemctl restart "5dive-agent@${r_agent}.service" >&2 2>/dev/null || true
      ok "rotated + applied bot token for agent '$r_agent' (bot $botid) — old token invalidated, agent restarted" \
         '{agent:$a, botId:($b|tonumber), applied:true}' --arg a "$r_agent" --arg b "$botid"
      return 0
    fi
  fi

  # All other subcommands read the persisted token.
  [[ -r "$cos_env" ]] || fail "$E_NOT_FOUND" "no CoS token at $cos_env — run: 5dive agent cos set --token=<token>"
  COS_ENV_FILE="$cos_env" "$bun" "$COS_RUN_DIR/cos-runner.ts" "$sub" "$@"
}
