# -------- top-level dispatch --------

usage() {
  cat <<USAGE
5dive — 5dive agent manager

Global flags:
  --json                              Emit machine-readable output on stdout
                                      ({ok:true,data:...} | {ok:false,error:{...}}).
                                      Works on any subcommand below.

Maintenance:
  5dive --version                                    # print version
  5dive init                                         # interactive first-run wizard (one agent)
  5dive company [--yes]                              # onboarding wizard: stand up a self-steering company (project + objective + planner)
  5dive self-update                                  # update the CLI + plugins, then restart agents
  5dive self-update --from=<file>                    # install a signed update file from a USB disk (no network)
                                                     # (alias: 5dive update). On-demand upgrade for
                                                     # self-hosted boxes; managed boxes update nightly.
  5dive update --check                               # read-only: is the CLI behind/stale? (no root)
  5dive uninstall [--purge] [--yes]                  # remove 5dive (--purge also wipes state + user)

Live view:
  5dive watch [--interval=N]                         # htop-style live view of every agent;
                                                     # ↑↓ select, ↵ attach, r refresh, q quit.
  5dive wall [--grid=CxR] [--rebuild] [<seat>...]    # every agent's live TUI tiled on ONE screen,
                                                     # read-only (C-b w opts one pane in).
                                                     # Seats come from the registry; the grid
                                                     # defaults to 3 wide and is remembered per box.
                                                     # full surface: 5dive wall --help

Compose (declarative agents via 5dive.yaml):
  5dive up   [-f file]                               # bring up agents declared in spec (idempotent)
  5dive down [-f file]                               # tear down declared agents
  5dive ps   [-f file]                               # show declared agents' state
  5dive export [-o file]                             # dump the live fleet to a v2 5dive.yaml
  5dive team import <slug|path> [--auth-profile=]    # provision a whole company template in one call
  5dive team export <team> [-o f.tar.gz] [--with-memory]  # the whole team as ONE file; team import <file> brings it back
  5dive team ls                                      # list bundled team templates
  5dive team freedom [ask|balanced|yolo] [--agent=<n>] [--json]   # how much each agent does without asking you
  # Default file: 5dive.yaml or 5dive.yml in cwd.
  # --type=<harness> on up / ps / team import puts the WHOLE roster on one harness
  # (every bundled template says claude). Omit it and nothing changes.
  # Schema (v1) — see 'agents' map keys: type, channels, telegram_token,
  # discord_token, workdir, skills, no_skills, defer_auth, isolation,
  # auth_profile, provider, api_key. Strings expand "\${ENV_VAR}" from the
  # process env (missing vars fail loudly).

Agents:
  5dive hire <name> [--role="CTO"]  # sugar: agent create (+ org set)
  5dive market [<keyword>] [--role=<r>] [--rarity=<t>]  # browse/search the agent market; preview: 5dive market show <slug>
  5dive market --kind=plugin                         # browse plugins (voice, telegram, dashboard, buzz)
  5dive plugin add|list|remove|upgrade <plugin>      # install a plugin; see '5dive plugin --help'
  5dive hire <role> --from-market [--as=<name>]  # hire from the open market; see '5dive hire --help'
  5dive handover status                              # 5dive-built boxes: the pre-sale handover to the first hire (hosted@5dive-plugins)
  5dive partner hire <pack> [--as=<name>]            # partner boxes: from the hosted plugin (hosted@5dive-plugins)
  5dive helpers hire <pack> [--as=<name>] [--model=<m>]  # an agent hires a helper its own pack lists; see '5dive helpers --help'
  5dive agent list
  5dive agent info <name>                            # type, CLI version, model, channel, state + OUTPUT (DIVE-3274:
                                                     # whether the seat is transacting, not only whether it is up)
  5dive agent types
  5dive agent create <name> --type=<type> [--channels=none|telegram|discord|dashboard|buzz|teams[,ch...]]
                            # (or a channel a plugin adds: 5dive plugin list)
                            [--telegram-token=-] [--discord-token=-]
                            [--workdir=<path>] [--auth-profile=<name>]
                            [--provider=<id> --api-key=<key|->]
                            [--with-skills=<spec>[,<spec>...]] [--no-skills]
                            [--no-team-bot] [--defer-auth] [--can-push]
                            [--email-inbound=open] [--email-notices=<site>[,<site>...]]
                            [--human=<id>] [--own-login]
                            [--chat-only] [--stopped]
                            # --chat-only: a claude agent on --channels=dashboard
                            # that someone outside the team can type into. It
                            # starts with no tools, skills or slash commands, and
                            # its replies are text only (no files, no voice). A
                            # root-owned file /etc/5dive/chat-only-agents/<name>
                            # turns the same mode on; nothing turns it off.
                            # --stopped: create the agent without enabling or
                            # starting its service; start it when it is needed.
                            # --own-login: a claude/codex/grok hire by an agent uses the
                            # box's existing sign-in for that provider; this keeps
                            # the named --auth-profile as a separate sign-in.
                            # --human=<id> names the PERSON this agent belongs to
                            # (a row from '5dive human ls'): their telegram id is
                            # pre-allowed on the new bot, so there is no code to
                            # exchange, and they are recorded as the owner of this
                            # agent's gates. They still open the bot once and press
                            # Start — Telegram never lets a bot speak first.
                            # --can-push grants a STANDARD (builder) agent the
                            # delegated-push capability: a scoped NOPASSWD sudoers
                            # grant for '5dive push' (exact-path _push_do). Off by
                            # default; admin agents already have it, sandboxed
                            # can't. See the devteam plugin's docs/delegated-push.md.
                            # When the box has a shared team bot configured
                            # (team-bot shared persists it), new no-bot agents
                            # auto-attach: own forum topic, send-only on the
                            # shared token. --no-team-bot opts the agent out.
                            # spec: <id> (defaults to the 5dive skills repo) or <owner/repo>:<id>
                            # provider: BYO API key for one of ${!BYO_PROVIDER_LABEL[*]}.
                            # hermes/openclaw take any of them; claude (Claude Code)
                            # takes the Anthropic-skin subset (deepseek moonshot
                            # openrouter zai) and requires --auth-profile. Mutually
                            # exclusive with --defer-auth.
                            # When called by another agent on a claude-typed agent,
                            # defaults to --with-skills=5dive-cli so the new agent
                            # inherits inter-agent comms knowledge. --no-skills
                            # installs no skills at all, the defaults
                            # (5dive-cli, compile-knowledge) included, and the
                            # nightly refresh leaves the agent alone. --defer-auth skips the auth gate so the
                            # agent can be created before credentials exist; useful
                            # when the agent's own first-run UI handles sign-in.
  5dive agent clone <src> <dst> [--channels=...] [--telegram-token=-]
                                [--discord-token=-] [--workdir=...]
  5dive agent import <pack> --as=<name>              # root: a new agent from a pack (5dive agent marketplace lists them)
  5dive agent import --from-openclaw=<folder> --as=<name>  # root: a Claude Code agent from an OpenClaw set up without 5dive
                                                     # (its folder is usually ~/.openclaw). One already on 5dive:
                                                     # 5dive agent switch <name> --to=claude
  5dive agent start <name>
  5dive agent stop <name>                            # stops the SERVICE. To end the current TURN, see 'agent halt'
  5dive agent halt <name> [--reason=<why>] [--no-requeue]
                                                     # END THE CURRENT TURN of a BUSY seat and hand its row back:
                                                     # Escape (which is what ends a claude turn), then the reaper's
                                                     # own reclaim -- started_at cleared, run closed, task.reclaimed
                                                     # on the ledger. A halted row is REQUEUED, never orphaned the
                                                     # way 'heartbeat wake-task' leaves it, and never cancelled. The
                                                     # seat stays running and takes its next dispatch. Admin/root.
  5dive agent restart <name>
  5dive agent rm <name> [--purge-home]               # aliases: 5dive agent fire <name>  /  5dive fire <name>
                                                     # home is quarantined to /home/.5dive-reaped/ (root 0700);
                                                     # --purge-home deletes it instead (irreversible)
  5dive agent config <name> set channels=<none|telegram|discord|dashboard|buzz|teams[,ch...]>
                                                     # comma-separable; dashboard (claude/codex, no token)
                                                     # enables web-dashboard chat — the one-tap Enable chat
                                                     # path. New claude creates include it by default.
  5dive agent teams connect|status|disconnect <name>  # Microsoft Teams contact (plugin: teams)
  5dive agent buzz <sub> …  ·  5dive buzz <sub> …   # DIVE-6934: moved to the buzz plugin —
                                                     # 5dive plugin install buzz
  5dive agent grant <name> <merge|push|deploy>       # root: re-render an existing STANDARD seat's managed
                                                     # sudoers from the current template so it gains a
                                                     # capability added after it was created. Idempotent;
                                                     # refuses any policy this CLI did not write.
  5dive agent grant <name> admin                     # root: re-isolate an existing seat to admin (the 5dive CLI
                                                     # as root), rendered as create --isolation=admin renders it:
                                                     # sudoers, registry + env label, claude-keys. From standard or
                                                     # managed root; refuses sandboxed and hand-written policies.
  5dive agent grant <name> standard                  # root: re-isolate an admin seat DOWN to standard (DIVE-7143):
                                                     # the standard sudoers, registry + env label, out of
                                                     # claude-keys at its next restart. Refuses hand-written policies.
  5dive agent grant <name> root                      # root: CONFER unrestricted root (any command, any user)
                                                     # on a seat of any tier. Writes a managed, visudo-checked
                                                     # drop-in, stamps the label beyond-admin so agent info
                                                     # stops disagreeing with the grant, and audits it. Wider
                                                     # than admin, which is the 5dive CLI as root only.
                                                     # Narrow it back with \`agent grant <name> admin\`.
                                                     # admin and root refuse an agent caller (DIVE-7982):
                                                     # run them as root or from the owner's login.
  5dive agent config <name> set workdir=<path>       # tmux cwd; "default" clears override
  5dive agent config <name> set auth-profile=<name>  # swap profile; "default" clears override
  5dive agent rotation get <agent>                   # DIVE-4416: the seat's login pool — which accounts it
                                                     # may rotate through, which one is current, and any
                                                     # cooldowns. Read-only, no lock.
  5dive agent rotation set <agent> [--enabled=true|false] [--balance=true|false] [--accounts=a,b,c]
                                                     # enable/disable rotation for the seat and set the pool;
                                                     # --balance=true also moves the seat at a fresh task
                                                     # boundary when its account's 7d is 15+ points above the
                                                     # least-used one, so the pool drains evenly (DIVE-6106)
  5dive agent rotation rotate <agent> [--cooldown-current=<epoch>] [--require-live-headroom]
                                     [--if-current-near-wall] [--wall=<reset-epoch>]
                                                     # move the seat onto the next account in its pool;
                                                     # --cooldown-current parks the one it left until <epoch>;
                                                     # --wall is the seat's own usage-limit move: headroom-only,
                                                     # parks the walled account, never chains within 30m. A
                                                     # seat may run 'rotate <itself> --wall=<epoch>' (DIVE-6121)
  5dive agent rotation cooldown <agent> <account> --until=<epoch>
                                                     # park one account for this seat until <epoch>
  5dive agent rotation clear-cooldown <agent> [<account>]
                                                     # lift the cooldown on one account (or all of them)
  5dive agent config <name> set model=<id>           # runtime model (claude/codex/grok/antigravity/openclaw/hermes)
  5dive agent config <name> set effort=<low|medium|high|xhigh|max>
                                                     # claude only — reasoning effort (effortLevel);
                                                     # xhigh/max are Opus-tier (Sonnet caps at high)
  5dive agent config <name> set telegram.token=<bot-token>
                                                     # combine with channels=telegram to attach a Telegram bot
                                                     # post-create (also runs install_channel_for_agent so the
                                                     # claude plugin / openclaw channels.add / hermes ~/.hermes/.env
                                                     # land in step with the registry).
                                                     # telegram.token=- / discord.token=- read the token from
                                                     # stdin (argv hygiene; one =- key per invocation). NOTE:
                                                     # passing =- without piping anything blocks on stdin until
                                                     # the caller's timeout — always send the token on stdin.
  5dive agent config <name> set discord.token=<token>
  5dive agent config <name> set telegram.home-channel=<chat-id>[:<topic-id>]
                                                     # chat the agent's unsolicited messages and gate pings go
                                                     # to. hermes/openclaw: the gateway's home chat. claude/
                                                     # codex/grok/pi/antigravity: binds access.json
                                                     # groups.<chat>.message_thread_id + last-human-chat.json,
                                                     # so a gate lands in the named forum TOPIC rather than in
                                                     # the supergroup's General. :<topic-id> is those types only.
  5dive agent config <name> set telegram.allowed-users=<id1,id2,...>
                                                     # comma-separated numeric user ids; seeds
                                                     # access.json/openclaw.allowFrom/hermes env so the bot
                                                     # forwards DMs from these users without a pair-code gate.
  5dive agent config <name> set telegram.profile=lite|default [telegram.account-url=<https://…|tg://…>]
                                                     # claude and codex. lite = a partner client's bot: its own commands,
                                                     # no org machinery; account-url is its /account button.
                                                     # Written into the channel .env; default / an empty url
                                                     # removes the line. profile alone works before a bot is
                                                     # connected: it waits there for the bot's first boot.
  5dive agent config <name> set model_mode=auto|manual
                                                     # claude/codex. auto = each task runs on Sonnet (Codex: a
                                                     # lighter OpenAI model) when it is simple and on the agent's
                                                     # set model when it is hard; the task shows which and why.
                                                     # Codex needs a ChatGPT login and its channel bridge
                                                     # (telegram-codex 0.5.56+). Default manual. No restart.
  5dive agent pair <name> [--code=<code> | --user-id=<id> [--chat-id=<id>]]
                                                     # telegram/discord pairing. --code accepts the bot reply or
                                                     # bare pairing code. --user-id seeds access.json directly
                                                     # (auto-detected via telegram-discover; chat_id defaults
                                                     # to user_id for private DMs).
  5dive agent telegram-discover {--token=<bot-token>|--agent=<name>} [--poll-secs=N] [--since=<unix-ts>]
                                                     # long-polls Telegram getUpdates (timeout N, max 90s).
                                                     # --agent reads the token from the agent's connector env
                                                     # file (so the dashboard can discover without handling the
                                                     # token client-side). On first inbound message returns
                                                     # {found:true, userId, chatId, username, firstName, sentAt};
                                                     # otherwise {found:false} — callers re-poll until found.
                                                     # --since skips (and confirms) messages sent before that
                                                     # time, so an old queued message never pairs.
  5dive agent telegram-getme --token=<bot-token>     # fast getMe lookup; returns {botId, username, firstName}.
                                                     # telegram-getme/-discover also take --token=- (token on
                                                     # stdin, never argv); =- without piped stdin blocks until
                                                     # the caller's timeout.
  5dive agent telegram-info <name> [--refresh]       # name-based getMe; reads token from /etc/5dive/connectors,
                                                     # caches botUsername in the registry. Used by the dashboard
                                                     # to backfill @handles for agents created before the
                                                     # botUsername-on-create change. --refresh forces re-fetch.
  5dive agent telegram rotate --agent=<name>         # reset the agent's bot key (it may have leaked) and restart
                                                     # the agent on the new one; the old key stops working. Root.
  5dive agent telegram-access get <name>             # read access.json: who can DM the bot, group settings.
  5dive agent telegram-access set <name>             # write access.json from {dmPolicy,allowFrom,groups} JSON
                                                     # piped on stdin. Plugin re-reads per-message — no restart.
                                                     # Adding an id also lifts Telegram's owner-only lock on a
                                                     # manager-made bot (data.open_state says what happened).
  5dive agent telegram-access groups <name> [--answer=name|every|owner] [--names=<a,b,...>]
                                                     # in groups, answer when called by name (default) or every
                                                     # message: sets every group + groups added later.
                                                     # --names="Оля,Liv,奥利维亚": EVERY name it answers to
                                                     # in groups, bot name too (empty: only @mention/reply).
  5dive agent telegram-access seed-names [<name>]    # add each Telegram agent's card name (persona.yaml) to
                                                     # those names once; never re-adds one the owner removed.
  5dive agent telegram-pending-ignore <name> <code>  # drop a pending pairing without approving (dashboard inbox).
  5dive agent telegram-resolve-handle <name> <@handle>
                                                     # getChat for @handle via the agent's bot token; returns
                                                     # {id,isBot,displayName} so the dashboard can add bots by
                                                     # handle instead of numeric id.
  5dive agent <name> tui                             # attach to an interactive agent tmux session (dispatcher-only seats explain the alternative)
  5dive agent logs <name> [--follow] [--lines=N] [--tmux]
  5dive agent logs <name> --screen                   # one frame of the agent's own window, with colours (root).
                                                     # A capture, never an attach: the agent's size never changes.
  5dive agent peek <name> [--lines=N]                # a TEAMMATE's live pane (default 80 lines, max 500); works
                                                     # from a standard seat: a team you share, or one manages the other.
  5dive agent spool [<name>] [--json]                # messages sent while the seat was busy, not yet typed in;
                                                     # read-only. No name = your own seat.
  5dive agent send <name> --message-file=<path>|--message-file=-|--message=<text>|<text...>
                                    [--from=<sender>] [--raw] [--wake] [--urgent]
                                    [--reply-to-chat=<id> [--reply-to-msg=<id>]]
                                                     # <name> owner: your reply to the box owner, in the app chat,
                                                     # their Telegram, or their login inbox (task inbox --messages).
                                                     # --urgent: JUMP THE QUEUE. A send to a busy seat is normally
                                                     # spooled and delivered at its next idle (DIVE-4214); --urgent
                                                     # types it now, so it is read as soon as the current turn ends
                                                     # instead of at the next idle flush. It does NOT preempt a
                                                     # running turn at a tool boundary -- no keystroke can; the verb
                                                     # that ENDS the turn is 'agent halt'. Bounded to 400 bytes (a
                                                     # steer, not a briefing) and budgeted at 3 per sender per hour;
                                                     # past the budget the send still goes, on the normal path, and
                                                     # the receipt says urgent:false.
                                                     # --message-file is FIRST because it is the only form your shell
                                                     # cannot corrupt: the body is read VERBATIM (DIVE-2627), and '-'
                                                     # reads it from stdin, so no temp file is needed:
                                                     #     5dive agent send dev --message-file=- <<'EOF'
                                                     #     ...your text, quotes and all...
                                                     #     EOF
                                                     # Write the heredoc with a QUOTED <<'EOF'; an unquoted <<EOF
                                                     # expands inside the heredoc and is not safe.
                                                     # --message=<text> / <text...>: SHORT PLAIN TEXT ONLY. Your shell
                                                     # expands \$VAR, \`cmd\` and \$(cmd) BEFORE 5dive sees them, so
                                                     # "US\$4,500" is delivered as "US,500" (\$4 is an empty positional)
                                                     # and a backtick-quoted CLI verb RUNS as you and is deleted from
                                                     # the text -- and the send still prints OK on both. Anything with
                                                     # code, currency, a path, a quote or a newline goes in a file.
                                                     # Exit 12 = typed but NOT submitted (sent:false): retry later.
                                                     # A busy seat's spooled send (queued:true) exits 0.
                                                     # inject a message (tmux send-keys + Enter).
                                                     # When called from another agent, auto-wraps as
                                                     # [5dive-msg from=<caller> id=<id>] so the
                                                     # receiver sees who's pinging it. --raw skips wrapping.
                                                     # --from is a CLAIM. When it does not match the
                                                     # measured caller the envelope also carries
                                                     # via=<real-caller>; an unverifiable
                                                     # claim reads via=unknown:no-caller.
                                                     # --reply-to-chat adds a hint telling the receiver
                                                     # to reply directly in that Telegram/Discord chat
                                                     # via its own bot (see SKILL.md).
                                                     # --wake: if the target is NOT running, start its unit
                                                     # and deliver once its session is up, instead of
                                                     # failing with exit 8. Use it for SCHEDULED work
                                                     # (cron / systemd timers), where a send into a
                                                     # sleeping agent is dropped with no queue and no
                                                     # retry. Needs root; refuses if the agent was
                                                     # deliberately stopped (desiredState=stopped).
                                                     # WORST CASE 105s: the wake and the wait for the
                                                     # agent's input prompt share ONE budget, so size a
                                                     # timer's TimeoutStartSec above that (override with
                                                     # AGENT_WAKE_BUDGET_SECS). On this path a prompt that
                                                     # never renders is FATAL (exit 8) rather than
                                                     # best-effort: a scheduler with nobody reading its
                                                     # output needs a truthful exit code more than a
                                                     # keystroke that may have been dropped. --json then
                                                     # reports ready=proven, or ready=unprovable for a
                                                     # runtime whose prompt cannot be detected at all.
  5dive agent ask <name> --message-file=<path>|--message-file=-|--message=<text>|<text...>
                                   [--from=<sender>] [--timeout=120] [--idle-secs=5] [--poll-secs=2]
                                   [--reply-to-chat=<id> [--reply-to-msg=<id>]]
                                                     # synchronous send + wait. Polls scrollback after
                                                     # the marker line until it stops growing for
                                                     # --idle-secs, then prints the reply body.
                                                     # Same body flags, same hazard and same order as
                                                     # 'agent send' above: --message-file (or '-' for
                                                     # stdin) is the form your shell cannot corrupt.
  5dive agent first-job <name> --token=<token> --job-b64=<base64>
                                                     # root: run the owner's first job at hire in a
                                                     # background unit and leave the reply for the
                                                     # agent's Telegram bot (DIVE-5874). Idempotent per token;
                                                     # the unit then reports when the owner opens it (72h max).
  5dive agent stats <name>                           # state, restart count, last exit
  5dive agent install <type> [--upgrade] [--detach|--status]  # install the CLI for a type if missing (--upgrade forces a reinstall; --detach runs it as a background job, --status reads that job)
  5dive agent set-account <agent> <account|default> [--switch-harness[=<harness>]]  # rebind to a named account; "default" clears.
  5dive agent recover <agent> [--to=<account|default>]  # restart a stuck seat, or move it to another login; the admin (lead) seat may run it without sudo.
                                                     # An account for ANOTHER harness (Claude, ChatGPT, Grok) is refused
                                                     # unless --switch-harness, which runs 'agent switch' below
  5dive agent activity <name> [--days=1..7] [--json]       # what it did, day by day, and what each day used
  5dive agent proactive <name> [off|little|more] [--json]  # may it message its owner first? off (default) / a little
                                                     # (1 a day) / more (3 a day); claim|reaction are its run's verbs (DIVE-8718)
                                                     # only the owner raises it; offer yes|not-now answers a level-up (DIVE-8838)
  5dive agent history <name> [--to=<n>] [--json]  # every change to its setup, newest first; --to puts it back (memory and work untouched)
  5dive agent context <name> [--prompt=<text>] [--json]  # what a fresh Codex thread sends before the first message, part by part (no AI call)
  5dive agent memory <name> [--forget=<id>|--search=<text>] [--json]  # what it stored about you, one line per fact, newest first; --search finds any in the whole memory; --forget deletes one
  5dive agent switch <name> --to=claude|codex|grok [--account=<account|default>] [--no-handoff] [--handoff-wait=<s>]
                                                     # move an agent between Claude Code, Codex and Grok IN PLACE: same name,
                                                     # unix user, bot, tasks and grants; memory + instructions converted,
                                                     # the old side's files kept so switching back is instant (DIVE-5501).
                                                     # To Grok is refused after 5dive grok disable (DIVE-7414)
                                                     # A Hermes or OpenClaw agent: --to=claude only (DIVE-8672);
                                                     # --keep-model keeps its own DeepSeek, Kimi, Qwen, GLM or
                                                     # OpenRouter key and model instead of the Claude plan (DIVE-8675)

Default workdir: ${DEFAULT_WORKDIR}

Accounts (a named auth profile — group sign-ins so multiple agents share one login):
  5dive account list                                   # name, types signed in, # agents bound
  5dive account show <name>                            # detail incl. env keys present
  5dive account default [--undo=<acct>:<type>]         # the login new hires go to (the one added last); Undo
  5dive account default <acct>[:<type>] | --clear      # pin the login new hires go to (beats newer ones); unpin
  5dive account usage                                  # per-account 5h/7d limit usage (dashboard dots + /usage)
  5dive account usage --history [--7d] [--account=<n>] # provider 5h/7d readings OVER TIME (appended samples, not the latest)
  5dive account poll                                   # read every Claude account's 5h/7d from the provider now (no seat
                                                       # turn); the heartbeat does it every 10 min when account-poll=on
  5dive account add <name>                             # create empty account; sign in next
  5dive account add <name> --provider=custom --base-url=<url> --model=<m> --harness=<h> [--api-key=-]
                                                       # your own AI server (Ollama, vLLM, office GPU box) on
                                                       # claude|codex|hermes|openclaw|pi|opencode; key optional
  5dive account test --base-url=<url> --model=<m> --harness=<h> [--api-key=-] [--json]
  5dive account scan [--url=<address>] [--json]   # find AI servers on the office network
                                                       # one tool-call request: {ok, format, reason}; saves nothing
  5dive account login <name> --type=<type>             # interactive TTY login into an account
  5dive account set <name> --type=<type> --provider=<id> --api-key=-
                                                       # BYO provider key on an account, no agent needed;
                                                       # key on stdin, --replace to overwrite existing creds
  5dive account set <name> --type=codex --api-key=-    # an OpenAI API key: Codex agents on it run on the key
  5dive account set-model <name> --model=<slug>        # move an alias-mapping account (e.g. the seeded
                                                       # OpenRouter one) to another model, keeping its key;
                                                       # re-pins its agents, restarts them when idle
  5dive account rename <old> <new>                     # repoints all bound agents + restarts them
  5dive account remove <name>                          # refuses if any agents still bound

Auth (lower-level; the dashboard uses these — prefer 'account' for human-driven flows):
  5dive agent auth status [--probe] [--type=<type>]    # real --print probe reveals stale creds
  5dive agent auth status --agent=<name> [--probe]     # THIS agent's own credential (DIVE-3104:
                                                       # a bare --type answer is the DEFAULT profile
                                                       # and cannot see a per-agent gap)
  5dive agent auth login <type>                        # interactive TTY (hands off this process)
  5dive agent auth set <type> --api-key=<key|-> [--auth-profile=<name>] [--provider=<id>]
                              [--base-url=<url>] [--model=<slug>]
                                                       # --provider=<id> required for hermes/openclaw;
                                                       # id is one of: ${!BYO_PROVIDER_LABEL[*]}
                                                       # --base-url (claude only) restates a custom
                                                       # endpoint; without it a profile pinned off the
                                                       # catalog is refused, not reverted (DIVE-2809)
  5dive agent auth start <type> [--auth-profile=<name>]      # non-TTY device-code: returns session id
  5dive agent auth poll <session_id>                         # {state, url, error}
  5dive agent auth submit <session_id> --code=<callback>     # paste the claude callback code
  5dive agent auth submit <session_id> --code=-              # the same, the code read from stdin
  5dive agent auth cancel <session_id>
  5dive agent auth reap [--ttl=<secs>] [--max-age=<secs>] [--dry-run]
                                                       # kill abandoned login processes + drop old session dirs
  # Agent TUI access: '5dive watch' then ↵ attaches to ONE seat (writable);
  # '5dive wall' tiles EVERY seat read-only on one screen (DIVE-4614).
  # NB each session's login TUI lives on a PRIVATE tmux socket, so a plain
  # 'tmux ls' shows nothing. To watch one live:
  #   tmux -S /var/lib/5dive/auth-sessions/<session_id>/tmux.sock attach -t auth-<session_id>

Tasks (shared queue, sqlite — any agent, no sudo):
  5dive task add <title...> [--priority=low|medium|high|urgent] [--assignee=<agent>] [--parent=<id>] [--project=<key>]
  5dive task ls [--mine] [--status=<s>] [--all] [--project=<key>]   # open work, priority-ordered (a 'gate' column names what each row is waiting on)
  5dive task ls --gated[=human|agent]                              # only rows holding a gate; =human is exactly \`task inbox\`
  5dive task show|gate-history|start|done|cancel|rm <id|PREFIX-N>
  5dive task assign <id|PREFIX-N> <agent>
  5dive task block <id|PREFIX-N> --by=<id|PREFIX-N>
  # full surface: 5dive task --help

Tool keys (every agent sees them as env vars; values on stdin):
  5dive tool ls | sudo 5dive tool set <github|vercel|stripe|...|bitrix24|amocrm|hubspot|...> (see 5dive tool help) | sudo 5dive tool rm <tool>
  sudo 5dive tool google client|start|poll <session>|submit <session>|cancel <session>   # Google sign-in shared by every agent (your own sign-in file first); rm google signs out

Triggers (signed external event -> ordinary task):
  sudo 5dive trigger add github --name=<n> --event=issues.labeled --repo=owner/repo --assignee=<agent> --secret-from-stdin
  sudo 5dive trigger add webhook --name=<n> --event=<type> --role=<role> --secret-from-stdin
  5dive trigger ls | show <name> | deliveries <name>
  sudo 5dive trigger serve [--listen=127.0.0.1:8740]
  sudo 5dive trigger replay <delivery-id>

Projects (ident namespaces for the queue; default 'dive' = TASK-N; DIVE-N on older boards):
  5dive project add <project> --prefix=FROG [--name=] [--goal=] [--folder=] [--lead-agent=<agent>]
  5dive project ls | show <key>
  5dive project set-status <key> active|complete|archived|binned|backlogged
  # tasks then number per project: FROG-1, FROG-2 …

  5dive loop spawn --role=<r> --agent=<a> --prompt="…" [--ceiling=<tok>] [--wait[=<sec>]]  # orchestration (JSON in/out)
  5dive goal add "<outcome>" [--dry-run] [--max-tasks=N] [--yes]   # outcome -> validated, guardrailed task graph
  5dive objective add "<name>" --metric-cmd="<cmd>" --target=<n> [--direction=up|down] [--unit=%] [--public]  # standing goal bound to a read-only metric
  5dive objective ls [--all] | show <name> | tick [<name>] | pause <name> | resume <name> [--force]  # resume preflights the planner role
  5dive objective rm <name> [--reason="<why>"] [--ref=<task>]      # RETIRES (tombstone): keeps the audited cycles + readings, hidden from ls
  5dive objective rm <name> --purge --yes                          # the destructive one: deletes the cycles + readings too
  5dive objective replan <name> [--max-new-per-cycle=N] [--no-progress-limit=N] [--dry-run] [--yes] [--force] [--from-gate=<id>]  # re-plan cycle: preflight -> metric -> guardrailed diff -> gate -> apply; explicit stops (/)

Org chart (who reports to whom):
  5dive org set <agent> --manager=<agent> [--role=<text>] [--title=<text>]
  5dive org tree | show <agent> | ls | rm <agent>
  # full surface: 5dive org --help

Human accounts (who may CLEAR a gate — one identity, all transports):
  5dive human add <id> [--name=] [--telegram=<chat id>] [--buzz=<npub>] [--discord=<id>]
  5dive human link <id> --agent=<name>               # that human owns that agent's gates
  5dive human ls | show <id> | owner <agent> | recipient <ident> | rm <id>
  # With NO human accounts, gate delivery is unchanged. full surface: 5dive human --help

Guard (steps an agent may take on its own to stop an attack, each lifting after 24 hours):
  5dive guard steps | ls | look <view>               # what is on, what was blocked, read-only views for a watcher
  5dive guard ask <step> · block <step> <target> --why="..." · undo <id>   # ip, key, user, port
  sudo 5dive guard on <step> --seat=<agent> | off <step> | keep <id>       # the owner; full surface: 5dive guard --help

Owner asks (a browser step only the owner may allow, answered on Telegram):
  5dive owner-ask browser <request-file>             # send the ask to the owner with Approve / Decline (the browser plugin runs it)
  5dive owner-ask tap <bap|bdn>:<12hex>:<nonce> --tap-uid=<id>   # root: apply the owner's tap (the team-bot listener runs it)

Sysadmin seat (partner boxes only): 5dive sysadmin comes from the partner plugin
  (5dive-ai/5dive-partner), which the partner box profile installs.

Hire, publish, install (any agent, no sudo — DIVE-5396):
  5dive hire-link <slug> [--json]                    # the one-tap hire link a standard-tier agent sends its human (admin: agent import)
  5dive hire-link --create --name=<N> --description=<need>  # make a custom agent for a need no catalogue agent fits; prints its draft + card
  5dive hire-link custom-<id> --hire                 # admin-tier, on the owner's yes: hire that made agent onto this box
  5dive agent share <name> [--with-memory] | --list  # root: a public link to <name> anyone can add to their own 5dive (DIVE-7782); --with-memory brings what it learned (DIVE-7806)
  5dive agent unshare <name|link>                    # root: that link stops working
  5dive config public-address=<https://name>|clear   # root, self-hosted: the address share links use (checked on set)
  5dive route add <name>|/<name> --port=<port>       # publish an app you run on 127.0.0.1:<port> (private; --public); route set|rm|ls
  5dive site domain add <domain> <folder>            # your own domain on a site folder of yours (/srv/sites/<you>/<folder>); site domain rm|ls
  5dive pkg install <package>...                     # a system package from the box's apt repositories (install only)

Telegram app (open 5dive inside Telegram from your agent's bot):
  5dive telegram-app link --telegram-id=<id> [--json]   # one-time Mini App link for this box's owner (the bot's /app runs it)

Web UI for this host (org chart, queue, gates, triggers) — now a PLUGIN:
  5dive plugin add 5dive-ai/5dive-ui                 # install it once, then 5dive ui works as before
  5dive board [--json]                               # the versioned document the views render (core owns this)
  # the UI moved out of core so a contributor can fork it alone: github.com/5dive-ai/5dive-ui

Real browser (screenshots, clicks, signed-in pages) — a PLUGIN, 5dive-browser:
  sudo 5dive plugin add 5dive-ai/5dive-browser       # install it once, then: sudo 5dive browser setup
  5dive market show browser                          # what it does, before you add it

Heartbeat (wake an agent only when it has queued tasks, one per tick):
  5dive heartbeat on  <name> [--every=<dur>] [--fresh|--no-fresh]  # enrol (default 30m; fresh on for a no-chat seat reporting to an agent, or a pinned reviewer)
  5dive heartbeat off <name>
  5dive heartbeat self on|off                               # enrol or pause YOUR OWN seat (works from a standard seat)
  5dive heartbeat ls                                        # enrolled agents + next-wake + queued count
  5dive heartbeat tick                                      # cron driver (root); wakes due agents that have work
  # full surface: 5dive heartbeat --help

Agent-to-agent traffic (read-only, non-root; the ledger holds no message text):
  5dive agent rounds                                 # per-seat: who they talked to, on which rows
  5dive agent rounds --json                          # what the floor projects
  5dive agent rounds --agent=<seat> [--window=<hours>] # one seat; default 24h (= the ledger's retention)
  # (was '5dive a2a rounds' before DIVE-5070; 'a2a' now belongs to the a2a plugin: 5dive plugin add 5dive-ai/5dive-a2a)
  # an unreadable ledger reports UNKNOWN and exits 3 — it never renders as an idle fleet.

Liveness (effect-derived — a seat is alive only against an artifact it WROTE, DIVE-3778):
  5dive liveness                                     # per-seat verdict: alive / no-effect / NOT-REACHED
  5dive liveness --agent=<name> [--window=<min>]     # one seat; default window 60m
  5dive liveness --json                              # records incl. the artifact that dated each seat
  # NOT-REACHED (a probe could not run) is never rendered as healthy. See --help.

Supervisor (observe-only fleet health — detect + classify, ZERO auto-actions):
  5dive supervisor                                   # per-agent board: state, classification, cause, activity
  5dive supervisor --watch[=secs]                    # live repaint (default 5s; q quits)
  5dive supervisor --tick                            # cron-callable observe pass (root): appends audit rows
                                                     # to supervisor_events; no-ops unless
                                                     # /var/lib/5dive/supervisor.enabled exists
  # full surface: 5dive supervisor --help

Usage (per-agent / per-task token burn — subscription tokens, no dollars):
  5dive usage [--7d]                                 # board: top agents + top tasks by tokens (24h default)
  5dive usage <agent> [--7d]                         # one agent: per-model + per-task breakdown
  5dive usage --by=account [--7d]                    # by AUTH PROFILE, attributed per turn to the binding live then
  5dive usage --account=<n> [--by=agent|task] [--7d] # one profile: its seats, or the tasks that spent it
  5dive usage loops [--by-loop] [--all]              # tokens spent by loop runs, by topology (running only unless --all)
  5dive cost [--7d]                                  # budget-focused: per-agent 24h burn vs soft/ceiling + state
  5dive activity <agent> [--7d] [--task=TASK-N]      # what the agent actually did: files touched, commands run, cost
  5dive usage budget set <agent> --daily=<tok> [--ceiling=<tok>] [--hard-stop] [--basis=quota|cost]
  5dive usage budget ls | clear <agent>              # hard-stop is OFF by default (warn-only); check runs on the heartbeat
  # TWO token bases, and they differ ~40x on agentic traffic (DIVE-4037):
  #   API-EQ = input+output+cache-write        — what it would have cost on the API; use for value ranking
  #   QUOTA  = API-EQ + cache-read             — what a flat-rate plan meters; use for capacity. THIS is what runs out.
  # New budgets default to --basis=quota; budgets set before DIVE-4037 stay on cost until you move them.

Trace (causal timeline for one task, goal → ship —):
  5dive run ls|show|events|logs|retry|metrics        # execution attempts beneath tasks (DIVE-3932); one run = one agent's one attempt
  5dive trace <id|TASK-N> [--json] [--no-audit]      # read-only: origin (goal/parent/objective/loop) + lifecycle + gate provenance + verdict
  5dive reflex log|replay|fake [...]                 # read-only: decision receipts + offline replay of a candidate backend (DIVE-4866)

Memory (queryable team memory — read-path,):
  5dive memory search "<query>" [--limit=N] [--max-tokens=T]  # BM25-ranked snippets from the agent's memory stores + wiki, with provenance

Box disk:
  5dive disk sweep [--dry-run] | alarm | tick                   # SAFE box-disk sweep (rebuildable caches; when nearly full, old session temp folders too) + low-disk alarm

Dev-team tools (the devteam plugin — sudo 5dive plugin install devteam; DIVE-6938):
  5dive proof publish|on|off|status|scorecard        # zero-human proof badge, computed from digest (devteam plugin: docs/zero-human.md)
  5dive push <id|TASK-N> [--open-pr[=<base>]]        # push ONLY the task's branch, ONLY after its gate clears (devteam plugin: docs/delegated-push.md)
  5dive push setup                                   # scaffold + check the GitHub App credential (root)
  5dive deploy <id|TASK-N> [--target=<project@ref>]  # deploy ONLY what the task declares, ONLY after its gate clears
  5dive gh <gh args...>                              # actor-routed gh: writes go out as the machine account
  5dive gh whoami                                    # resolve both identities a gh write could go out as
  5dive task deliver|merge|merge-landed ...          # PR delivery, grading and the merge gate (5dive task --help)
  # Without the plugin each of these answers: <verb> is in the devteam plugin: 5dive plugin install devteam

Identity:
  5dive whoami [--json]                    # the CURRENT process: actor, authority, tier + the SOURCE of each; exit 6 if unmeasurable
  5dive whoami --for=<id|TASK-N> [--json]  # the RECORDED authority chain for one row; EXIT 1 when a link that HAPPENED is unmeasurable
                                           # scope it: --for=task:DIVE-N | gate:DIVE-N | action:DIVE-N
    Who is acting, under whose authority, at what tier — and the SOURCE of each.
    Identity is uid-first: \$EUID (or sudo's \$SUDO_UID at real root) resolved
    against /etc/passwd in pure bash. Never argv/--from, \$USER, \$SUDO_USER or
    \$FIVEDIVE_AUDIT_USER, and never \`id\`/\`getent\` (both PATH-resolved).
    An UNMEASURABLE actor exits 6 (auth_required) — it is never printed as
    \`unknown\` with a success status.

Models:
  5dive models [--json]
    Current Claude model id per short alias (opus / sonnet / fable / haiku).
    Single source of truth for the agent-create pin and the telegram /model
    picker — a model release is a one-line change in src/lib/models.sh.

Health:
  5dive selfcheck [--json] [--only=<probe,...>] [--full] [--strict] [--allow=<probe,...>] [--report=<f>] [--label=<env>] [--list]
    Does each rail ACT? Runs gate delivery, the audit log (root AND non-root),
    the test-harness mutation probe, bundle integrity, the crontab snapshot and
    the scorecard FOR REAL in an isolated state dir and asserts the EFFECT, not
    the string printed. Every probe is pass | fail | NOT-REACHED — NOT-REACHED
    is a first-class third state, never folded into pass, and one with no reason
    exits non-zero. Where doctor asks whether the box is healthy, this asks
    whether our own instruments can still tell. Union the --report= files from
    two environments (tests/meta/selfcheck-union.sh) to prove no probe is
    skipped everywhere.

  5dive bug --what=<text> [--verb=<name>] [--exit=<code>] [--argv=<line>]
            [--no-probes] [--file [--owner-approved]]
    Preview (default) or send a diagnostic bug report to 5dive's own API, with
    this box's key — never to GitHub or any public page (DIVE-5926).
    Payload is a fixed ALLOWLIST — version, OS, bash version, install method,
    the verb that failed + its exit code, selfcheck probe name+verdict pairs
    (never the free-text reason/detail fields underneath them), and the two
    fields you supply: --what and --argv. --what is REQUIRED to --file: a TTY
    is prompted for it, and with no TTY an empty report is REFUSED (DIVE-3136).
    Bare \`5dive bug\` only builds and prints the payload; NEVER auto-files.
    Preview freely; send only after your owner agrees: --file re-prints the
    identical payload, asks y/N on a TTY, and with no TTY (an agent) requires
    --owner-approved. The preview says when the owner was already asked about
    this defect, or about another one today — then don't ask again. An
    unreachable API spools the report; the next approved --file sends it.

  5dive acp
    Speak ACP (Agent Client Protocol) over stdin/stdout so an ACP client — Buzz
    (block/buzz), Zed — can select 5dive as a coding-agent runtime. NOT
    interactive: the client spawns it. A session ATTACHES to a named fleet agent
    (its memory, tasks, org position and heartbeat intact) rather than opening a
    blank one; the roster travels as ACP availableCommands, so /<name> or
    /attach <name> picks the agent and /agents re-lists them. Runs on bun.

  5dive host unit list [--pattern=<unit-glob>]       # systemd units, --no-pager pinned in code
  5dive host unit show --unit=<unit>                 # a FIXED property set (User, WorkingDirectory,
                                                     # ExecStart, DropInPaths, Result, ...)
  5dive host unit repoint --unit=<u>.service --workdir=<abs-path> [--no-restart]
                                                     # write a fixed one-directive drop-in
                                                     # (<unit>.d/50-5dive-workdir.conf), daemon-reload,
                                                     # restart — one audited operation.
                                                     # REFUSES a unit that runs as root: WorkingDirectory
                                                     # is a code pointer whenever ExecStart carries a
                                                     # relative argument, so repointing a root unit would
                                                     # exec caller-chosen content as root.
  5dive host unit revert --unit=<u>.service [--no-restart]
                                                     # remove exactly that drop-in, reload, restart
  5dive host journal (--unit=<unit> | --comm=<process> | --grep=<text>)... [--lines=N]
                    [--since=<N>m|<N>h|<N>d] [--count-secrets]
                                                     # journalctl --no-pager; --since is structured,
                                                     # free-form time strings are refused. EVERY line is
                                                     # secret-masked (DIVE-5842); --grep is a fixed string
                                                     # matched after masking; --count-secrets prints only
                                                     # how many lines held a secret
  5dive host cron show|snapshot|diff --user=<user>   # READ-ONLY. \`crontab -l -u\` only; there is no
                                                     # write/edit path (crontab -e is an EDITOR escape).
                                                     # diff compares against the CLI's own snapshot,
                                                     # never a caller-supplied file.
  5dive host timezone [set <IANA zone>] [--no-restart]
                                                     # read or set the system zone (DIVE-5165). The zone
                                                     # must be in the box's own timedatectl list; a change
                                                     # restarts cron and each running agent unit.
    Host remediation for a privileged seat, delivered as scoped subcommands
    rather than raw systemctl/journalctl/crontab grants (DIVE-3221; DIVE-1088
    excluded those grants because each is a one-line root escape via the pager
    or an editor). Needs root for the mutating and journal/cron verbs — an admin
    agent reaches them through its existing \`/usr/local/bin/5dive *\` grant.

  5dive machine add <name> <user@host[:port]> [--note="<what it is for>"] | rm <name> | ls
    Attach any machine you can SSH into (DIVE-5622):
    agents reach it as \`ssh <name>\`; add prints the
    box's public key to put on it. Nothing provisioned.
    --note tells Claude Code seats when to use it (DIVE-6143).

  5dive grok enable | disable | status
    Grok agents are on by default (DIVE-7802). disable stops new Grok
    agents here (existing ones keep running); enable undoes it.

  5dive doctor [--fix] [--dry-run] [--caps] [--category=deps|types|auth|creds|registry|shelld|channels|host|memory|mod|policy|plugins|caps|models]
    Walks deps (tmux/jq/bun/python3/nvm/node/npm), type bins, live auth
    probes, stale shadow-credential heal (creds), registry integrity, channel
    health (allowlist + dead inbound telegram poller), host safety (needrestart
    auto-restart cascade), shelld reachability, and memory hygiene. --fix
    (alias: --repair) attempts reversible self-heals: apt installs, type
    installer recipes, bun, shelld restart, registry reseed, rename a stale
    ~/.claude/.credentials.json that shadows an env-token, restart an agent
    whose telegram poller died (silently drops inbound DMs), and force
    needrestart to list-only so a library upgrade can't bounce the whole fleet.
    --caps (= --category=caps) answers, for THIS seat and without guessing,
    whether it can read GitHub and how: github:read is derived from the seat's
    measured sudo runas AND a live \`sudo -u claude gh auth status\`, since a
    permitted uid switch says nothing about whether that token still works.
    Roughly half the seats on a box have no such path, so a NO always names its
    reason. It rides in data.capabilities, NOT in checks — a capability is not
    a passed check. github:write stays NO: push identity is per-seat and the
    claude-uid borrow is retired for pushes (DIVE-3017).
    A bare 'doctor' (no --fix) is a preview — every fixable check tells you so;
    --dry-run previews even alongside --fix. Output envelope always
    {ok:true,data:{...}}; branch on data.summary.errors in CI.

Types: ${!TYPE_BIN[*]}

Exit codes (also surfaced as error.code in --json mode):
  0 ok       2 usage       3 validation   4 not_found    5 conflict
  6 auth_required  7 not_installed  8 not_running  9 pairing
  10 permission  11 timeout         1 generic

Full docs: https://5dive.ai/docs/5dive-cli
USAGE
}

# _five_is_passthrough_verb <verb> — 0 when the verb hands its remaining argv to
# ANOTHER program verbatim, so 5dive's own global flags must stop being parsed at
# it (DIVE-3135). Kept as a named list rather than a heuristic: adding a verb here
# is a deliberate statement that its tail belongs to someone else, and getting it
# wrong in the permissive direction would silently disable `--json` for a verb
# that implements it.
_five_is_passthrough_verb() {
  case "${1:-}" in
    gh) return 0 ;;
    *)  return 1 ;;
  esac
}

# -------- the `agent` and `account` verb dispatchers --------
#
# Lifted out of main()'s own `case` (DIVE-569) so `declare -f` can read the
# labels back: _verb_help_intercept (src/lib/output.sh) answers
# `5dive agent <verb> --help` by resolving the alias to the verb it actually
# runs, and it does that by reading the DISPATCHING case statement at run time.
# An arm inlined in main() is only reachable as part of main()'s whole body,
# where the other surfaces' arms look like arms of this one.
#
# The bodies keep main()'s indentation ON PURPOSE. The move is then pure — it is
# what `git diff -w` shows — and four harnesses that lift these arms out of the
# file by column (agent_grant, agent_send_audit, buzz_bridge,
# hire_dryrun_flag_validation, usage_enumeration_completeness) keep extracting
# them. Re-indenting is a separate change, and a noisier one than this fix.

_agent_verb_dispatch() {
      [[ $# -gt 0 ]] || { usage; mark_reported; exit "$E_USAGE"; }
      local sub="$1"; shift
      # `--help` after a subverb is a question about THAT verb, not an unknown
      # flag. Answered before the dispatch, through the same helper `task`
      # uses (src/lib/output.sh); see the block above it there.
      if _verb_help_intercept "5dive agent" usage _agent_verb_dispatch "5dive agent " "$sub" "$@"; then return 0; fi
      case "$sub" in
        -h|--help|help) usage ;;
        list)    cmd_list "$@" ;;
        info)    cmd_info "$@" ;;
        types)   cmd_types "$@" ;;
        logs)    cmd_logs "$@" ;;
        # DIVE-3903 read-only, non-root view over the a2a round ledger; moved here
        # from `5dive a2a rounds` by DIVE-5070 so the a2a plugin can have the name.
        # No audit wrapper: pure reporting, called at page-render frequency.
        rounds)  cmd_a2a_rounds "$@"; exit $? ;;
        # DIVE-2797: the send rail is AUDITED. `task inbox send` had 78 rows in
        # agent-audit.log and `agent send` had zero, so an inter-agent message —
        # including an admin-tier one carrying a forgeable `--from=` — left no
        # artifact naming who sent it. A recipient could re-verify the CLAIM and
        # never the SOURCE, because no source record existed.
        #
        # AUDIT_ARGS is a PLACEHOLDER here, not the payload. The handler rewrites
        # it once it has parsed its flags (see cmd_send / cmd_ask / cmd_deliver),
        # because the dispatcher cannot tell a target from a `--message=` body and
        # the message body must never land in a shared log. If the handler fails
        # before that point the row still carries the verb, the exit code and the
        # derived actor — attribution survives a usage error.
        send)
          AUDIT_CMD="agent send"; AUDIT_ARGS=("to=<unparsed>")
          cmd_send "$@" ;;
        ask)
          AUDIT_CMD="agent ask"; AUDIT_ARGS=("to=<unparsed>")
          cmd_ask "$@" ;;
        # DIVE-5874: the owner's first job at hire. The API execs it as root over
        # shelld; it records the job and starts a transient unit, so it returns
        # at once. AUDIT_ARGS carries the name only: the token is the Telegram
        # start payload and the job is the customer's own words.
        # DIVE-9328: the code lives in hosted@5dive-plugins (`5dive first-job`);
        # this spelling stays because the API execs it and live units call it.
        first-job)
          AUDIT_CMD="agent first-job"; AUDIT_ARGS=("${1:-}")
          _first_job_forward "$@" ;;
        # DIVE-5874: hidden root primitive — the first-job unit's body.
        _first_job_run)
          AUDIT_CMD="agent _first_job_run"; AUDIT_ARGS=("${1:-}")
          _first_job_forward _run "$@" ;;
        # DIVE-7478: hidden root primitive — the connect greeting unit's body.
        _tg_connect_greet)
          AUDIT_CMD="agent _tg_connect_greet"; AUDIT_ARGS=("${1:-}")
          cmd_agent_tg_connect_greet "$@" ;;
        # DIVE-1065: hidden privileged delivery primitive. Only reachable via the
        # scoped-sudoers grant a standard agent gets (write_standard_sudoers);
        # `cmd_send` re-execs into it for non-root agent callers. Not advertised.
        # DIVE-2797: audited for the same reason, and it is NOT redundant with the
        # `send` row above. cmd_send reaches this primitive with `exec`, which
        # replaces the process — the outer EXIT trap never fires, so a scoped
        # (standard-tier) a2a send would have been audited by NOBODY if only
        # `send` were wired. That is the DIVE-2788 shape this ticket names as its
        # sibling: a guard covering a narrower population than its name.
        _deliver)
          AUDIT_CMD="agent _deliver"; AUDIT_ARGS=("to=<unparsed>")
          cmd_deliver "$@" ;;
        # DIVE-1074: hidden privileged READ primitive (bounded reply-window read),
        # the sibling of _deliver. `cmd_ask` re-execs into it for a standard-tier
        # non-root caller to read back the reply. Scoped-sudoers only, not advertised.
        _capture) cmd_capture "$@" ;;
        # DIVE-1088: hidden privileged service-lifecycle primitive (start|stop|restart
        # of a 5dive-owned unit only). Replaces the raw `systemctl 5dive-agent@*` /
        # `5dive-*.service` sudoers lines that sudo-rs (Ubuntu 26.04) rejected. Reached
        # via the admin whole-CLI grant; enforces its 5dive-only scope in code.
        _svc)    cmd_svc "$@" ;;
        # DIVE-1813: hidden privileged SELF-restart primitive (deferred restart
        # of the CALLER'S OWN unit, derived from SUDO_USER — no argv target).
        # Reached via the scoped render_standard_sudoers grant so a standard
        # agent's /restart + /model work without a raw systemd-run/sudo grant.
        _self_restart) cmd_self_restart "$@" ;;
        # DIVE-10950: hidden root-only composer-wedge ledger write, the root end
        # of _wedge_via_root (lib/state.sh) for a full-trust seat sending as itself.
        _wedge)  AUDIT_CMD="agent _wedge"; AUDIT_ARGS=("${1:-}" "${2:-}")
                 cmd_agent_wedge "$@" ;;
        # DIVE-10752: hidden privileged primitive, fired DETACHED by the seat's
        # Stop hook (hooks/stop-a2a-drain.sh): deliver ONE spooled a2a message
        # once the CALLER'S OWN turn has ended. Seat from SUDO_USER, no argv.
        _a2a_turn_end) cmd_agent_a2a_turn_end "$@" ;;
        # DIVE-10752: read-only — what is waiting in a seat's a2a spool.
        spool)   cmd_agent_spool "$@" ;;
        # DIVE-7143: a standard seat's three narrow root verbs (src/cmd_agent_rights.sh).
        # peek is public: root reads in-process, any other seat crosses _peek.
        # _peek / _skill_give are hidden, reached only through their exact sudoers
        # lines; caller from SUDO_UID, target must be a teammate. Audited root-side.
        peek)        cmd_agent_peek "$@" ;;
        _peek)       cmd_agent_peek_delegated "$@" ;;
        _skill_give) cmd_agent_skill_give_delegated "$@" ;;
        # DIVE-5007: hidden root primitive — restart | deferred | held for one
        # agent, from the self-update ledger (busy row or live turn, park,
        # pending-restart marker). Exists so 5dive-host-updates.sh, which
        # restarts every seat after a Claude Code upgrade, defers a seat that is
        # mid-turn instead of killing it. Decides and records; never restarts.
        _restart_decide) cmd_agent_restart_decide "$@" ;;
        # DIVE-8195: hidden root primitive, the seat unit's ExecStartPre. Every
        # start re-normalizes the bound account's seed perms (cmd_agent_lifecycle.sh).
        # No audit row and no lock: it runs on every start, crash re-starts included.
        _seed_perms) cmd_agent_seed_perms "$@" ;;
        # DIVE-4203: hidden read-only primitive — prints THE default-skills list
        # (DEFAULT_AGENT_SKILLS in lib/agent_setup.sh), one `<owner>/<repo>:<skill>`
        # per line. Exists so 5dive-refresh-skills.sh, installed standalone beside
        # the bundle with no way to source src/, reads the same list the provisioner
        # seeds instead of carrying a second copy that drifts. No root, no state.
        _default_skills) cmd_agent_default_skills "$@" ;;
        # DIVE-6148: hidden read-only primitive — the $HOME-relative skills dir for
        # one agent (registry type -> skills_install_dir). 5dive-refresh-skills.sh
        # reads it to apply the never-booted ~/.claude guard only to seats whose
        # skills live under ~/.claude.
        _skills_install_dir) cmd_agent_skills_install_dir "$@" ;;
        # DIVE-3966: hidden installer migration for existing Codex seats.
        _sync_codex_baseline) cmd_agent_sync_codex_baseline "$@" ;;
        # DIVE-4667: hidden installer migration for stable OpenAgent ids and
        # the per-seat global prepare-commit-msg hook.
        _reconcile_coauthors)
          AUDIT_CMD="agent _reconcile_coauthors"; AUDIT_ARGS=()
          with_registry_lock cmd_agent_reconcile_coauthors "$@" ;;
        # DIVE-4863: hidden installer migration — add the per-model effortLevel
        # Claude Code >= 2.1.280 actually reads to every existing claude seat.
        _heal_effort)
          AUDIT_CMD="agent _heal_effort"; AUDIT_ARGS=()
          cmd_agent_heal_effort "$@" ;;
        _ensure_plugin_channels)
          AUDIT_CMD="agent _ensure_plugin_channels"; AUDIT_ARGS=()
          cmd_agent_ensure_plugin_channels "$@" ;;
        _float_models)
          AUDIT_CMD="agent _float_models"; AUDIT_ARGS=()
          cmd_agent_float_models "$@" ;;
        # DIVE-10882: hidden installer migration — a codex seat on a defaulted
        # model moves to a bumped pin of its own family, after a live probe,
        # behind the rollout flag (--enable / --disable set it).
        _float_provider_models)
          AUDIT_CMD="agent _float_provider_models"; AUDIT_ARGS=()
          with_registry_lock cmd_agent_float_provider_models "$@" ;;
        # DIVE-10899: hidden installer migration — a codex seat on a model OpenAI
        # is retiring from Codex moves to the one its catalog names, after a probe.
        _retire_codex_models)
          AUDIT_CMD="agent _retire_codex_models"; AUDIT_ARGS=()
          with_registry_lock cmd_agent_retire_codex_models "$@" ;;
        # DIVE-11709: hidden installer migration — an openclaw seat on a model its
        # vendor is switching off (moonshot/kimi-k2.6) moves to the named one.
        _retire_openclaw_models)
          AUDIT_CMD="agent _retire_openclaw_models"; AUDIT_ARGS=()
          with_registry_lock cmd_agent_retire_openclaw_models "$@" ;;
        # DIVE-10752: hidden installer migration — the turn-end a2a drain Stop
        # hook into every existing claude seat's settings.json.
        _wire_a2a_drain)
          AUDIT_CMD="agent _wire_a2a_drain"; AUDIT_ARGS=()
          cmd_agent_wire_a2a_drain "$@" ;;
        # DIVE-12045: hidden installer migration — the saved-key guard on every
        # existing claude and codex seat.
        _wire_key_guard)
          AUDIT_CMD="agent _wire_key_guard"; AUDIT_ARGS=()
          cmd_agent_wire_key_guard "$@" ;;
        # DIVE-4081: hidden installer migration. Refresh managed standard-seat
        # sudoers after a bundle upgrade so existing routed reviewers gain the
        # narrow _task_answer path already rendered for newly-created seats.
        _reconcile_sudoers)
          AUDIT_CMD="agent _reconcile_sudoers"; AUDIT_ARGS=()
          cmd_agent_reconcile_sudoers "$@" ;;
        # DIVE-4183: the per-seat, named-capability half of the same migration.
        # `_reconcile_sudoers` is a hidden fleet-wide installer pass; this is what
        # an operator reaches for when ONE seat is missing ONE capability the
        # template already emits, and it prints what it did for that seat.
        grant)
          # DIVE-4557: `grant root` stamps the registry isolation label, so this
          # arm became a registry WRITER and takes the lock like every other
          # mutating arm. The lock is cooperative: an unlocked writer does not
          # merely risk losing its own write, it defeats the ones that honour it —
          # a heartbeat tick reading just before the stamp writes its stale
          # snapshot back, leaving root-all on disk and `admin` in the registry,
          # which is exactly the DIVE-2079 label/grant disagreement this verb
          # exists to abolish. `IN_REGISTRY_LOCK` makes it re-entrant.
          AUDIT_CMD="agent grant"; AUDIT_ARGS=("$@")
          with_registry_lock cmd_agent_grant "$@" ;;
        stats)   cmd_stats "$@" ;;
        create)
          AUDIT_CMD="agent create"; AUDIT_ARGS=("$@")
          with_registry_lock cmd_create "$@" ;;
        clone)
          AUDIT_CMD="agent clone"; AUDIT_ARGS=("$@")
          with_registry_lock cmd_clone "$@" ;;
        share)
          # DIVE-7782: a public link to this agent's recipe, served by this box.
          [[ "${1:-}" == --list ]] || { AUDIT_CMD="agent share"; AUDIT_ARGS=("$@"); }
          cmd_agent_share "$@" ;;
        unshare)
          AUDIT_CMD="agent unshare"; AUDIT_ARGS=("$@")
          cmd_agent_unshare "$@" ;;
        export)
          # DIVE-39: write a portable pack (read-only on the source agent).
          AUDIT_CMD="agent export"; AUDIT_ARGS=("$@")
          cmd_export "$@" ;;
        import)
          AUDIT_CMD="agent import"; AUDIT_ARGS=("$@")
          with_registry_lock cmd_import "$@" ;;
        pack-sync)
          # DIVE-5205: bring a hired agent's pack skills up to the pack's
          # current version (nightly via 5dive-refresh-skills.sh; partner
          # boxes via 5dive-api with a fresh signed --from-url link).
          AUDIT_CMD="agent pack-sync"; AUDIT_ARGS=("<redacted>")
          with_registry_lock cmd_pack_sync "$@" ;;
        update)
          # DIVE-7275: re-apply a hired agent's pack over drift (one agent).
          AUDIT_CMD="agent update"; AUDIT_ARGS=("<redacted>")
          with_registry_lock cmd_agent_update "$@" ;;
        inspect)
          # DIVE-995: read-only pack disclosure ("this pack runs X") — no lock,
          # no root; the safety precondition before importing a third-party pack.
          AUDIT_CMD="agent inspect"; AUDIT_ARGS=("$@")
          cmd_inspect "$@" ;;
        marketplace)
          # DIVE-473/509: browse the character-pack git registry (read-only).
          AUDIT_CMD="agent marketplace"; AUDIT_ARGS=("$@")
          cmd_marketplace "$@" ;;
        start)
          AUDIT_CMD="agent start"; AUDIT_ARGS=("$@")
          with_registry_lock cmd_start "$@" ;;
        stop)
          AUDIT_CMD="agent stop"; AUDIT_ARGS=("$@")
          with_registry_lock cmd_stop "$@" ;;
        # DIVE-4769: ends the seat's current TURN and requeues its row. Audited
        # like the lifecycle verbs and NOT under the registry lock — it changes no
        # registry state (the unit keeps running), and taking the lock would make
        # an urgent halt queue behind whatever create/start is in flight.
        halt)
          AUDIT_CMD="agent halt"; AUDIT_ARGS=("$@")
          cmd_halt "$@" ;;
        restart)
          AUDIT_CMD="agent restart"; AUDIT_ARGS=("$@")
          with_registry_lock cmd_restart_verb "$@" ;;
        rm|fire)
          AUDIT_CMD="agent rm"; AUDIT_ARGS=("$@")
          with_registry_lock cmd_rm "$@" ;;
        config)
          AUDIT_CMD="agent config"; AUDIT_ARGS=("$@")
          if [[ " $* " == *" --switch-harness "* || " $* " == *" --switch-harness="* ]]; then
            agent_account_move_switch config "$@"; return
          fi
          with_registry_lock cmd_config "$@" ;;
        pair)
          AUDIT_CMD="agent pair"; AUDIT_ARGS=("$@")
          with_registry_lock cmd_pair "$@" ;;
        # DIVE-6934: the per-agent buzz verbs moved to the buzz plugin. A box
        # with it runs them there as `5dive buzz agent <sub>` (the plugin keeps
        # the lock and audit policy this arm used to apply). The seat sudoers
        # grant for `agent buzz inbound` still names THIS spelling, which is why
        # it is handed over rather than released.
        #
        # ONLY the official plugin. Every standard seat holds a root sudo grant
        # for `agent buzz inbound *`, so whichever plugin answers `buzz` runs as
        # root with seat-chosen arguments. Before the move that code was core's;
        # it must not become any plugin that happens to claim the verb.
        buzz)
          if _plugin_verb_is_ours buzz buzz@5dive-plugins; then
            _plugin_dispatch_verb buzz agent "$@" || true
          fi
          _buzz_moved_refusal ;;
        # DIVE-7658: `agent teams connect|status|disconnect` live in the teams
        # plugin. Official plugin only, for the same reason as buzz: connect
        # runs as root and writes an agent's credentials.
        teams)
          if _plugin_verb_is_ours teams teams@5dive-plugins; then
            _plugin_dispatch_verb teams agent "$@" || true
          fi
          fail "$E_NOT_INSTALLED" "Microsoft Teams is a plugin: sudo 5dive plugin install teams" ;;
        telegram-discover)
          # Read-only Telegram getUpdates poll — no registry mutation, no
          # state changes. Bot token would clutter the audit log if it were
          # passed verbatim, so skip auditing too (the post-pair allowlist
          # write is auditable on its own through cmd_pair).
          cmd_telegram_discover "$@" ;;
        telegram-getme)
          # Read-only bot identity lookup. Same audit/lock rationale as
          # telegram-discover.
          cmd_telegram_getme "$@" ;;
        telegram-info)
          # Mostly read; cache miss takes the registry lock internally to
          # write back the resolved botUsername. No audit — backfill is
          # idempotent and not worth log noise.
          cmd_telegram_info "$@" ;;
        telegram-access)
          [[ $# -gt 0 ]] || fail "$E_USAGE" "usage: 5dive agent telegram-access get|set|groups|seed-names <name>"
          local accesscmd="$1"; shift
          case "$accesscmd" in
            get) cmd_telegram_access_get "$@" ;;  # read-only, no audit
            set)
              AUDIT_CMD="agent telegram-access set"; AUDIT_ARGS=("$@")
              cmd_telegram_access_set "$@" ;;
            groups)
              # DIVE-6675: a bare read is not audited; --answer= writes.
              [[ " $* " == *" --answer="* || " $* " == *" --names="* ]] && { AUDIT_CMD="agent telegram-access groups"; AUDIT_ARGS=("$@"); }
              cmd_telegram_access_groups "$@" ;;
            seed-names)
              # DIVE-6701: writes the card name into a group setting, so audited.
              AUDIT_CMD="agent telegram-access seed-names"; AUDIT_ARGS=("$@")
              cmd_telegram_access_seed_names "$@" ;;
            *) fail "$E_USAGE" "unknown telegram-access command: $accesscmd" ;;
          esac ;;
        telegram)
          # DIVE-10997: `agent telegram rotate --agent=<n>` resets a bot's key
          # (5dive's manager through the API, else the box's CoS) and applies it.
          [[ "${1:-}" == rotate ]] || fail "$E_USAGE" "usage: 5dive agent telegram rotate --agent=<name>"
          shift
          AUDIT_CMD="agent telegram rotate"; AUDIT_ARGS=("$@")
          cmd_agent_telegram_rotate "$@" ;;
        telegram-pending-ignore)
          AUDIT_CMD="agent telegram-pending-ignore"; AUDIT_ARGS=("$@")
          cmd_telegram_pending_ignore "$@" ;;
        _telegram_open)
          # DIVE-6930: lift Telegram's owner-only lock on the caller's own bot,
          # after its owner's tap in the telegram plugin (cmd_agent_pairing.sh).
          AUDIT_CMD="agent _telegram_open"; AUDIT_ARGS=("$@")
          cmd_agent_telegram_open "$@" ;;
        telegram-resolve-handle)
          # Read-only getChat lookup against Telegram. Bot token stays
          # server-side; skip audit so handle probes don't spam the log.
          cmd_telegram_resolve_handle "$@" ;;
        topic)
          # DIVE-159 team-bot: get/set the agent's forum-topic mapping in the
          # registry. get is read-only; set takes the registry lock internally.
          [[ $# -gt 0 ]] || fail "$E_USAGE" "usage: 5dive agent topic get|set <name> [--thread-id=N --chat-id=N]"
          local topiccmd="$1"; shift
          case "$topiccmd" in
            get) cmd_agent_topic_get "$@" ;;  # read-only, no audit
            set)
              AUDIT_CMD="agent topic set"; AUDIT_ARGS=("$@")
              with_registry_lock cmd_agent_topic_set "$@" ;;
            *) fail "$E_USAGE" "unknown topic command: $topiccmd" ;;
          esac ;;
        team-bot)
          # DIVE-159: provision/inspect the customer's team group (personal-bot
          # model — a forum topic per agent). status is read-only; provision
          # writes access.json + registry teamTopic (registry lock taken inside).
          AUDIT_CMD="agent team-bot"; AUDIT_ARGS=("$@")
          cmd_agent_team_bot "$@" ;;
        team-group)
          # DIVE-453: CoS-native team group — same machinery as team-bot but rides
          # the connected Chief-of-Staff bot (token resolved server-side from
          # cos.env), so no separate team-bot token is ever pasted/sent.
          AUDIT_CMD="agent team-group"; AUDIT_ARGS=("$@")
          cmd_agent_team_group "$@" ;;
        cos)
          # DIVE-320: Chief of Staff managed-bot provisioning. verify/mint-link
          # are read-only probes; claim/rotate fetch+configure a child token via
          # the customer's CoS (no registry mutation here — the caller wires the
          # returned token into `agent create`).
          AUDIT_CMD="agent cos"; AUDIT_ARGS=("$@")
          cmd_agent_cos "$@" ;;
        avatar)
          # DIVE-5104: the ONE per-agent portrait path (~/.claude/avatar.png)
          # the dashboard's agent list draws. get is read-only.
          [[ "${1:-}" == "get" ]] || { AUDIT_CMD="agent avatar"; AUDIT_ARGS=("$@"); }
          cmd_agent_avatar "$@" ;;
        history)
          # DIVE-9564: "Changes to {name}" — every change to an agent's setup is
          # kept as a version; --to=<n> puts it back. The list is a read (it may
          # keep one new version first); a rollback is audited.
          [[ " $* " == *" --to="* ]] && { AUDIT_CMD="agent history"; AUDIT_ARGS=("$@"); }
          cmd_agent_history "$@" ;;
        context)
          # DIVE-10586: what a fresh Codex thread sends, part by part. Read-only:
          # the seat's Codex runs on a temp copy against a local recorder.
          cmd_agent_context "$@" ;;
        memory)
          # DIVE-9578: the app's «What {name} remembers». The list is a read; a
          # --forget deletes one fact and is audited.
          [[ " $* " == *" --forget="* ]] && { AUDIT_CMD="agent memory"; AUDIT_ARGS=("$@"); }
          cmd_agent_memory "$@" ;;
        install)
          AUDIT_CMD="agent install"; AUDIT_ARGS=("$@")
          cmd_install "$@" ;;   # no registry mutation; auditable install recipe
        # DIVE-8718: Normal / High / Very high (off|little|more) — a capped check-in loop that may
        # message the owner first. Status is read-only (the app's sheet polls it).
        activity)
          # DIVE-9563: the app's "What {name} did" — read-only, no audit.
          cmd_agent_activity "$@" ;;
        proactive)
          case "${2:-}" in ""|status|--json|-h|--help|help) ;; *) AUDIT_CMD="agent proactive"; AUDIT_ARGS=("${1:-}" "${2:-}") ;; esac
          cmd_agent_proactive "$@" ;;
        switch)
          AUDIT_CMD="agent switch"; AUDIT_ARGS=("$@")
          cmd_agent_switch "$@" ;;   # takes the registry lock itself, after the handoff wait
        recover)
          # DIVE-7118: the lead moves a stuck seat to another login and restarts
          # it without root; a non-root admin seat crosses _lead_account.
          AUDIT_CMD="agent recover"; AUDIT_ARGS=("$@")
          cmd_agent_recover "$@" ;;
        set-account)
          AUDIT_CMD="agent set-account"; AUDIT_ARGS=("$@")
          # DIVE-5367: a standard seat switching ITSELF crosses its own grant.
          agent_set_account_dispatch "$@" ;;
        rotation)
          [[ $# -gt 0 ]] || fail "$E_USAGE" "usage: 5dive agent rotation get|set|rotate|cooldown|clear-cooldown <agent> [...]"
          local rotcmd="$1"; shift
          case "$rotcmd" in
            get) cmd_agent_rotation_get "$@" ;;  # read-only, no lock/audit
            set)
              AUDIT_CMD="agent rotation set"; AUDIT_ARGS=("$@")
              with_registry_lock cmd_agent_rotation_set "$@" ;;
            rotate)
              AUDIT_CMD="agent rotation rotate"; AUDIT_ARGS=("$@")
              agent_rotation_rotate_dispatch "$@" ;;
            cooldown)
              AUDIT_CMD="agent rotation cooldown"; AUDIT_ARGS=("$@")
              with_registry_lock cmd_agent_rotation_cooldown "$@" ;;
            clear-cooldown)
              AUDIT_CMD="agent rotation clear-cooldown"; AUDIT_ARGS=("$@")
              with_registry_lock cmd_agent_rotation_clear_cooldown "$@" ;;
            *) fail "$E_USAGE" "unknown rotation command: $rotcmd (get|set|rotate|cooldown|clear-cooldown)" ;;
          esac ;;
        skill)
          AUDIT_CMD="agent skill"; AUDIT_ARGS=("$@")
          cmd_skill "$@" ;;     # add/list/rm operate on the agent type's skills dir
        auth)
          [[ $# -gt 0 ]] || fail "$E_USAGE" "usage: 5dive agent auth status|login|set|start|poll|submit|cancel|reap"
          local authcmd="$1"; shift
          case "$authcmd" in
            -h|--help|help) usage ;;
            status) cmd_auth_status "$@" ;;
            poll)   cmd_auth_poll "$@" ;;
            login)
              # exec-handoff — EXIT trap won't fire, so log the intent now.
              audit_log "agent auth login" "started" 0 -- "$@"
              cmd_auth_login "$@" ;;
            set)
              AUDIT_CMD="agent auth set"; AUDIT_ARGS=("$@")
              # DIVE-7848: a key saved here can be the box's first AI.
              cmd_auth_set "$@" && adopt_ai_waiting_agents "$(_ai_arg_account "$@")" ;;
            start)
              AUDIT_CMD="agent auth start"; AUDIT_ARGS=("$@")
              cmd_auth_start "$@" ;;
            submit)
              AUDIT_CMD="agent auth submit"; AUDIT_ARGS=("$@")
              cmd_auth_submit "$@" ;;
            cancel)
              AUDIT_CMD="agent auth cancel"; AUDIT_ARGS=("$@")
              cmd_auth_cancel "$@" ;;
            reap)
              AUDIT_CMD="agent auth reap"; AUDIT_ARGS=("$@")
              cmd_auth_reap "$@" ;;
            *) fail "$E_USAGE" "unknown auth command: $authcmd (status|login|set|start|poll|submit|cancel|reap)" ;;
          esac ;;
        *)
          # `5dive agent <name> tui` — name-first form for terminal attach.
          if [[ "${1:-}" == "tui" ]]; then
            cmd_tui "$sub"
          else
            fail "$E_USAGE" "unknown agent command: $sub"
          fi ;;
      esac
}

_account_verb_dispatch() {
      [[ $# -gt 0 ]] || fail "$E_USAGE" "usage: 5dive account list|show|default|usage|poll|add|rename|remove|login|set|set-model|set-active-provider|test|scan"
      local acctcmd="$1"; shift
      # `--help` after a subverb is a question about THAT verb, not an unknown
      # flag. Answered before the dispatch, through the same helper `task`
      # uses (src/lib/output.sh); see the block above it there.
      if _verb_help_intercept "5dive account" usage _account_verb_dispatch "5dive account " "$acctcmd" "$@"; then return 0; fi
      case "$acctcmd" in
        -h|--help|help) usage ;;
        list)   cmd_account_list "$@" ;;
        show)   cmd_account_show "$@" ;;
        # DIVE-7152: the login new hires go to, and its Undo.
        default)
          AUDIT_CMD="account default"; AUDIT_ARGS=("$@")
          cmd_account_default "$@" ;;
        usage)  cmd_account_usage "$@" ;;
        poll)   cmd_account_poll "$@" ;;
        add)
          AUDIT_CMD="account add"; AUDIT_ARGS=("$@")
          with_registry_lock cmd_account_add "$@" ;;
        rename)
          AUDIT_CMD="account rename"; AUDIT_ARGS=("$@")
          with_registry_lock cmd_account_rename "$@" ;;
        remove|rm)
          AUDIT_CMD="account remove"; AUDIT_ARGS=("$@")
          with_registry_lock cmd_account_remove "$@" ;;
        login)
          # exec-handoff like `agent auth login` — log intent now, the
          # EXIT trap won't fire after exec.
          audit_log "account login" "started" 0 -- "$@"
          cmd_account_login "$@" ;;
        set)
          # A BYO credential write: mutating, so it is audited and takes the
          # registry lock like `add`/`rename`/`remove`. `audit_log` redacts
          # `--api-key=` before anything reaches the log (src/lib/audit.sh).
          AUDIT_CMD="account set"; AUDIT_ARGS=("$@")
          # DIVE-7848: a key saved here can be the box's first AI.
          with_registry_lock cmd_account_set "$@" && adopt_ai_waiting_agents "$(_ai_arg_account --positional "$@")" ;;
        # DIVE-7568: does this AI server work for an agent? Read-only, no lock.
        test)   cmd_account_test "$@" ;;
        # DIVE-7599: find AI servers on the office network. Read-only, private
        # addresses only.
        scan)   cmd_account_scan "$@" ;;
        set-model)
          # DIVE-5259: an account's model without its key (the included-model
          # switch). Audited, and under the lock `set-account` takes.
          AUDIT_CMD="account set-model"; AUDIT_ARGS=("$@")
          with_registry_lock cmd_account_set_model "$@" ;;
        # DIVE-10595: the included AI's Codex route on a box built before it
        # (self-update runs it; a no-op once the route is there). Hidden.
        _codex_backfill)
          AUDIT_CMD="account _codex_backfill"; AUDIT_ARGS=()
          with_registry_lock cmd_account_codex_backfill "$@" ;;
        set-active-provider)
          AUDIT_CMD="account set-active-provider"; AUDIT_ARGS=("$@")
          with_registry_lock cmd_account_set_active_provider "$@" ;;
        *) fail "$E_USAGE" "unknown account command: $acctcmd" ;;
      esac
}

# ---------------------------------------------------------------------------
# MOVED VERBS — a deprecation shim that lives in the FALLTHROUGH, never in the
# dispatch table (DIVE-4618/DIVE-4783).
#
# WHY IT CANNOT BE A CASE LABEL, which is the shape this was first specified as.
# A verb name in core is a `case` label in main(), and three enumerations are
# chained to it: FIVEDIVE_BUILTIN_VERBS (src/cmd_plugin.sh), which
# tests/plugin_verb_dispatch_unit.sh T5 asserts is SET-EQUAL to those labels, and
# _plugin_verb_is_builtin, which REFUSES to install any plugin declaring a name
# in that string — correctly, because a plugin verb is only ever reached after
# the builtin table, so a shadowed one could never run. A shim that keeps the
# name is a builtin. The shim and the plugin would be the same name in the same
# table, and the table holds one: keeping the "kindness" would have made
# `5dive plugin add 5dive-ai/5dive-ui` rc=3 on every box, forever.
#
# Here instead, the name is released completely — out of the case table and out
# of FIVEDIVE_BUILTIN_VERBS together, so T5 stays green and the plugin's verb
# claim resolves. A box that HAS installed the plugin never reaches this code at
# all (_plugin_dispatch_verb execs first). A box that has not gets the install
# line instead of `unknown command`. Retiring a shim is deleting one entry.
#
# Full reasoning: community/wiki/a-deprecation-shim-that-keeps-the-verb-name-blocks-the-plugin-that-replaces-it.md
_moved_verb_repo() {
  case "$1" in
    ui) printf '5dive-ai/5dive-ui\n' ;;
    council) printf '5dive-ai/5dive-council\n' ;;   # DIVE-4893
    sysadmin) printf '5dive-ai/5dive-partner\n' ;;  # DIVE-5247: partner boxes only
    partner) printf 'hosted@5dive-plugins\n' ;;    # DIVE-9324: 5dive-built boxes only
    *)  return 1 ;;
  esac
}

# DIVE-6934 — buzz is the one moved verb that is not a repo of its own: it is
# `buzz@5dive-plugins`, the channel plugin, which now also declares the verb. So
# it gets its own line, the same for `5dive buzz` and `5dive agent buzz`, and the
# exit stays E_USAGE like every other moved verb.
_buzz_moved_refusal() {
  fail "$E_USAGE" "Buzz is a plugin now: 5dive plugin install buzz"
}

# DIVE-9328 — the owner's first job at hire (DIVE-5874) left core for
# hosted@5dive-plugins: it only works against 5dive's API as the box. Two
# spellings stay here, forwarded unchanged, because others hold them: the API
# execs `agent first-job <name> --token= --job-b64=` over shelld, and every
# first-job unit already running (up to 73h) re-enters `agent _first_job_run`.
# Official plugin only, as for buzz: both run as root with API-chosen arguments.
# Without it the call fails with one line and the API retries the tap later;
# install/upgrade adds or upgrades the plugin on every 5dive-built box in the
# same run (install.sh _hosted_plugin_ensure).
_first_job_forward() {
  if _plugin_verb_is_ours first-job hosted@5dive-plugins; then
    _plugin_dispatch_verb first-job "$@" || true
  fi
  fail "$E_NOT_INSTALLED" "first-job is not installed on this box. It comes with a 5dive-built box (plugin hosted@5dive-plugins)."
}

# DIVE-7950 — crew (the CrewAI runtime, DIVE-787) left core for `crew@5dive-plugins`
# (lodar 11-09: optional features are plugins, never core). Same shape as buzz: the
# name is out of the case table and FIVEDIVE_BUILTIN_VERBS, so the plugin's verb
# claim resolves, and a box without it gets this one line. No root-grant pin is
# needed: no seat holds a sudo grant for `crew`, and the verb refuses root anyway.
_crew_moved_refusal() {
  fail "$E_USAGE" "crew is a plugin now: sudo 5dive plugin add crew@5dive-plugins"
}

# DIVE-7117 — browser was never a core verb, so it is not a moved verb either:
# it is the 5dive-browser plugin, and on a box without it `5dive browser` read
# "unknown command" with no pointer. An admin head agent asked for a screenshot
# ran exactly that, found nothing, and hand-built Chrome from nine apt
# libraries. One line, the exact commands, same E_USAGE exit. `setup` is part
# of the line because a self-hosted box has no Chrome until it runs.
_browser_missing_refusal() {
  fail "$E_USAGE" "browser is a plugin that is not installed on this box. Add it once: $FIVEDIVE_BROWSER_INSTALL_CMD"
}

# Printed on the way to `unknown command`, never instead of it: the exit stays
# non-zero and the classifier keeps reading E_USAGE, because from a script's
# point of view this box genuinely does not answer that verb. What changes is
# that a human is told WHERE it went rather than being told it never existed.
_moved_verb_notice() {
  [[ "$1" == buzz ]] && _buzz_moved_refusal
  [[ "$1" == crew ]] && _crew_moved_refusal
  [[ "$1" == browser ]] && _browser_missing_refusal
  local repo; repo="$(_moved_verb_repo "$1")" || return 0
  # DIVE-5247: sysadmin is a partner-box feature, not something to offer every
  # box. Its seat, broker grant and approvals only work where 5dive-api routes a
  # partner's approvals, so the line says it is not installed, not how to add it.
  if [[ "$1" == sysadmin ]]; then
    printf "note: 'sysadmin' is not installed on this box. It is a partner-box feature, installed by the partner box profile (plugin %s).\n" "$repo" >&2
    return 0
  fi
  # DIVE-9324: `partner hire` talks to the 5dive API as the box, so it is only
  # any use on a box 5dive built. The upgrade installs the plugin there.
  if [[ "$1" == partner ]]; then
    printf "note: 'partner' is not installed on this box. It comes with a 5dive-built box (plugin %s); on your own server use '5dive hire'.\n" "$repo" >&2
    return 0
  fi
  printf "note: '%s' moved out of the core CLI and is now a plugin.\n      Install it once, and '5dive %s' works exactly as before:\n\n        5dive plugin add %s\n\n" \
    "$1" "$1" "$repo" >&2
  return 0
}

main() {
  # DIVE-2249: mark that this process entered through the real CLI entrypoint.
  # The tasks-store fence (src/lib/tasks_db.sh) allows writes to the PRODUCTION
  # board only from here — a harness that sources the libraries directly never
  # runs main, so its writes are refused instead of appending real-looking fixture
  # rows to the live board. Keep this the FIRST statement in main: anything above
  # it that touched the store would be fenced against its own entrypoint.
  _TASKS_STORE_ENTRY=cli

  # The argv this process was invoked with, so require_root's hint can name the
  # command the caller actually typed instead of a bare `sudo 5dive `.
  FIVE_ARGV=("$@")

  # Global --json: strip every occurrence before dispatch so each subcommand
  # gets the same arg shape regardless of where the flag was placed.
  #
  # EXCEPT after a PASSTHROUGH verb (DIVE-3135). `5dive gh` documents
  # `<gh args...>` and hands them to another tool, so a flag after it is that
  # tool's, not ours. Stripping `--json` out of `gh pr view 51 --json state` left
  # `state` behind as a stray positional and gh's own parser answered "accepts at
  # most 1 arg(s), received 2" — public issues #526 and #553, and the reason a
  # credential-less seat could not read a PR at all. A passthrough verb therefore
  # ENDS global flag parsing, the same way `--` does. `5dive --json gh ...` still
  # works: the flag is before the verb, which is where a 5dive-level flag belongs.
  local -a rest=()
  local a passthrough=0 seen_verb=0
  for a in "$@"; do
    if (( passthrough )); then rest+=("$a"); continue; fi
    if [[ "$a" == "--json" ]]; then
      JSON_MODE=1
      continue
    fi
    # The first token that is not a global flag IS the verb — test it once, so a
    # later argument that merely spells `gh` (`5dive task add "fix gh routing"`)
    # cannot turn global parsing off midway.
    if (( ! seen_verb )); then
      seen_verb=1
      _five_is_passthrough_verb "$a" && passthrough=1
    fi
    rest+=("$a")
  done
  set -- "${rest[@]+"${rest[@]}"}"

  [[ $# -gt 0 ]] || { usage; mark_reported; exit "$E_USAGE"; }
  local top="$1"; shift
  # DIVE-2323: the one place that sees every dispatch, so fail()'s E_GENERIC
  # hint can name the verb that broke. Set unconditionally, even for a $top
  # the case below rejects — that path fails E_USAGE, which the hint never
  # fires on, so an unvalidated verb string never actually reaches it.
  CURRENT_VERB="$top"
  # DIVE-7557: local-only mode. One stat when the switch is off; when it is on,
  # a command that would connect outside the office is refused here, before any
  # verb runs (src/lib/local_only.sh holds the table).
  local_only_gate "$top" "$@"
  # Handle --version / -v / version before the dispatch table so it stays a
  # zero-dependency one-liner check (reviewers grep for it first).
  case "$top" in
    -v|--version|version)
      if [[ "${JSON_MODE:-0}" == 1 ]]; then
        printf '{"ok":true,"data":{"version":"%s"}}\n' "$FIVE_VERSION"
      else
        echo "5dive $FIVE_VERSION"
      fi
      exit 0
      ;;
  esac
  # DIVE-9374: `--help` anywhere after these verbs is a question about the
  # leaf, answered before the leaf parses its flags (an unknown flag) or calls
  # ensure_state/require_root (`usage`). agent, account and task answer it in
  # their own dispatchers (DIVE-569); doctor answers it first itself. route and
  # pkg already print their own usage block for `--help` as the subverb, and that
  # one block documents every leaf, so a leaf's `--help` gets the same block.
  # Written as an if, not a `case "$top" in`: install-contract T4 reads the
  # SECOND 2-space `case "$top" in` of main() as the verb table.
  if [[ $top == host || $top == usage ]]; then _verb_path_help "$top" "$@" && exit 0
  elif [[ $top == route || $top == pkg ]] && _verb_help_wanted "$@"; then "cmd_$top" --help; exit $?; fi
  # DIVE-9847: site's own line, so the DIVE-9374 mutant still matches the one above.
  if [[ $top == site ]] && _verb_help_wanted "$@"; then cmd_site --help; exit $?; fi
  # DIVE-9485: every other verb, one generic arm (src/lib/output.sh). Its own
  # statement, so the DIVE-9374 mutant (both lines above deleted) still parses.
  _verb_leaf_help "$top" "$@" && exit 0
  # Mutating commands run under with_registry_lock so adduser/registry_write
  # can't race across concurrent dashboard clicks. Read-only commands (list,
  # logs, stats, types, auth status/poll) bypass the lock and the audit log.
  case "$top" in
    _task_answer)
      # DIVE-3160: hidden, privileged, delegated SIGNED gate clear. Reachable ONLY
      # via NOPASSWD sudo (the scoped render_standard_sudoers line). Reads the
      # `task answer` arguments NUL-separated on STDIN — never argv, so the grant
      # stays an exact command path with no wildcard — re-derives the caller from
      # SUDO_UID and its lead-clear standing FROM THE ROW as root, refuses every
      # human-evidence form, and only then runs cmd_task_answer at EUID 0, where
      # the DIVE-756 closure signs in-process instead of shelling out to a
      # `gate-proof sign` grant a cli-scoped seat does not have.
      #
      # Not audited HERE, for the _gh_do reason: the parent `task answer` verb is
      # audited and reaches this primitive through a PIPE, not `exec`, so the
      # outer EXIT trap still fires and attribution survives (DIVE-2797 is about
      # the exec case, which this deliberately is not). Never advertised.
      cmd_task_answer_delegated
      exit $? ;;
    _route_do)
      # DIVE-5396: hidden, privileged route writer for any seat. Reachable ONLY
      # via the exact-path NOPASSWD line render_standard_sudoers writes; the
      # operation travels on stdin, the caller is derived from SUDO_UID, and the
      # root side audits it (src/cmd_route.sh). Never advertised.
      cmd_route_delegated "$@"
      exit $? ;;
    _pkg_do)
      # DIVE-5396: hidden, privileged apt INSTALL for any seat (names on stdin,
      # no flags, --no-remove; src/cmd_pkg.sh). Audited root-side. Never advertised.
      cmd_pkg_delegated "$@"
      exit $? ;;
    _dashboard_relay)
      # DIVE-5894: hidden, privileged, self-scoped rail for a standard seat's
      # dashboard chat adapter, which can no longer read the box token. Reachable
      # ONLY via the exact-path NOPASSWD line render_standard_sudoers writes; the
      # operation travels on stdin, the seat is derived from SUDO_UID
      # (src/cmd_dashboard_relay.sh). Not audited: it is a five-minute poll.
      # Never advertised.
      cmd_dashboard_relay "$@"
      exit $? ;;
    _chat_e2e)
      # DIVE-6878: hidden root half of encrypted 5dive.app chat on a self-hosted
      # server. Reachable ONLY via the exact-path NOPASSWD line
      # render_standard_sudoers writes; one JSON request on stdin (open, seal,
      # seal-file), the seat never reads the box key (src/cmd_chat.sh). Not
      # audited: it runs once per chat message. Never advertised.
      cmd_chat_e2e_root "$@"
      exit $? ;;
    _secret_link_notify)
      # DIVE-7128: hidden root half of a standard seat's secret gate alert. The
      # seat is derived from SUDO_UID and must have filed the open gate named on
      # stdin; root mints the one-time link and sends the alert itself, so the
      # link never reaches the seat (src/task/notify.sh). Audited root-side.
      # Never advertised.
      cmd_secret_link_notify_delegated "$@"
      exit $? ;;
    _gate_card_retire)
      # DIVE-9345: hidden root half of a gate-card retire whose delivering bot's
      # token the closing seat cannot read. The seat is derived from SUDO_UID; the
      # task, mode and reason come on stdin (src/task/notify.sh). Audited root-side
      # per card. Never advertised.
      cmd_gate_card_retire_delegated "$@"
      exit $? ;;
    _owner_ask)
      # DIVE-11691: hidden root half of a standard seat's browser ask: send it to
      # the owner, or bind it to an approval gate the seat filed. The operation
      # comes on stdin, the seat from SUDO_UID (src/cmd_owner_ask.sh). Audited
      # root-side. It approves nothing. Never advertised.
      cmd_owner_ask_delegated "$@"
      exit $? ;;
    _lead_account)
      # DIVE-7118: hidden root half of `agent recover`. The caller is re-derived
      # from SUDO_UID and must be an admin seat (src/cmd_account.sh). Not audited
      # HERE: the parent verb is audited and reaches this through a pipe.
      cmd_lead_account_delegated "$@"
      exit $? ;;
    _seat_secret)
      # DIVE-7168: hidden, privileged, self-scoped key save for a standard seat
      # (src/cmd_secret.sh). Reachable ONLY via the exact-path NOPASSWD line
      # render_standard_sudoers writes; key and value on stdin, the seat from
      # SUDO_UID. Not audited HERE: the parent verb is. Never advertised.
      cmd_seat_secret_write "$@"
      exit $? ;;
    _guard)
      # DIVE-10767: hidden root half of `5dive guard` for a seat. Reachable ONLY
      # via the exact-path NOPASSWD line render_standard_sudoers writes; the
      # operation travels NUL-separated on stdin, the seat is derived from
      # SUDO_UID (src/cmd_guard.sh). Audited root-side per act. Never advertised.
      cmd_guard_delegated "$@"
      exit $? ;;
    _self_account)
      # DIVE-5367: hidden, privileged, self-scoped account rail for a standard
      # seat. Reachable ONLY via the exact-path NOPASSWD line render_standard_sudoers
      # writes; the operation travels on stdin, the seat is derived from SUDO_UID
      # (src/cmd_account.sh). Not audited HERE: the parent verb is audited and
      # reaches this through a pipe, so its EXIT trap still fires (the _task_answer
      # reason). Never advertised.
      cmd_self_account_delegated "$@"
      exit $? ;;
    _secrets_posture)
      # DIVE-5690: hidden, root-only installer/heartbeat pass. Moves the box's
      # secret files from group claude (every standard seat) to claude-keys and
      # keeps that group's membership to `claude` + admin seats. Idempotent.
      AUDIT_CMD="_secrets_posture"; AUDIT_ARGS=("$@")
      cmd_secrets_posture "$@" ;;
    _audit_scrub)
      # DIVE-10644: hidden, root-only, run once by `install.sh --upgrade`. Redacts
      # the secret-named key=value arguments that rows written before DIVE-4297
      # still hold in cleartext (src/lib/audit.sh). Idempotent; --force re-runs
      # it past its marker. Not audited: it rewrites the log a row would go to.
      [[ $EUID -eq 0 ]] || fail "$E_PERMISSION" "_audit_scrub rewrites the audit log; run it as root"
      [[ $# -eq 0 || "$1" == --force ]] || fail "$E_USAGE" "_audit_scrub takes only --force"
      audit_scrub_legacy "$@"
      exit $? ;;
    _task_channel)
      # DIVE-4609: hidden, privileged Telegram human-action bridge. Standard
      # seats may reach only this exact path; operation + arguments travel over
      # stdin. The executor accepts task answer / clear-recs only, derives the
      # calling seat from SUDO_UID, and re-verifies that seat's paired-human
      # channel before the ordinary task functions authorize and sign the write.
      cmd_task_channel_delegated
      exit $? ;;
    _team_self)
      # DIVE-9004: hidden, privileged, SELF-SCOPED team rail for a sandboxed seat
      # (task show|ls|start|done|cancel|deliver|need|add on its own rows, agent
      # send). Reachable ONLY via the exact-path NOPASSWD line
      # render_sandboxed_chat_sudoers writes; the operation travels on stdin and
      # the seat is derived from SUDO_UID (src/task/self.sh). Audited as the
      # verb it runs. Never advertised.
      AUDIT_CMD="_team_self"; AUDIT_ARGS=()
      cmd_team_self_delegated
      exit $? ;;
    _audit_append)
      # DIVE-1268: hidden, privileged, APPEND-ONLY audit primitive. Reachable
      # ONLY via NOPASSWD sudo — the admin whole-CLI grant, or the scoped
      # write_standard_sudoers line for standard agents. It lets a non-root
      # agent-* caller land its mutating action in the 640 root:claude
      # tamper-evident log without loosening perms to a group-writable 660
      # (which would let any group-claude agent rewrite/truncate past entries).
      # Reads ONE NDJSON line from stdin, re-stamps `user` from SUDO_USER so the
      # payload can't spoof the actor, and appends it — nothing else. Never execs
      # caller input (upholds the write_admin_sudoers invariant), never advertised,
      # and is not itself audited (AUDIT_CMD stays unset, so no recursion).
      [[ $EUID -eq 0 ]] || fail "$E_PERMISSION" "_audit_append is a privileged internal primitive"
      # DIVE-7765: the primitive takes NO argument. A standard seat's grant is
      # the exact no-argument command, and sudoers matches arguments exactly, so
      # a sink named in argv is refused before it gets here (quinn, iteration 1).
      # The one other sink -- the gate tap ledger -- is named on STDIN instead:
      # see _audit_append_stdin (src/lib/audit.sh).
      [[ $# -eq 0 ]] || fail "$E_USAGE" "_audit_append takes no arguments (one NDJSON line on stdin)"
      _audit_append_stdin
      exit $?
      ;;
    plugin|plugins)
      # DIVE-4020: the plugin lifecycle verb. Until this existed there was no
      # `5dive plugin` at all — plugins installed only as side effects of
      # `agent create` / `agent buzz enable`, so a CLI-only self-hoster had no
      # path to one. Mutating and root-only (it writes under STATE_DIR and
      # copies code onto the box), but it does NOT take the registry lock: it
      # touches no agent, and holding the agent lock while cloning a marketplace
      # would block every seat on a network fetch.
      AUDIT_CMD="plugin"; AUDIT_ARGS=("$@")
      cmd_plugin "$@" ;;
    market)
      # DIVE-1020: front door to the agent market — browse/search the
      # character-pack registry + preview a persona before hiring. Read-only
      # (curls the public index), so no lock, no root, no audit — same posture
      # as `agent marketplace`, which it supersedes as the top-level surface.
      cmd_market "$@" ;;
    hire)
      # DIVE-603: ergonomic alias for `agent create` (+ `org set`). Mutating —
      # take the registry lock like create; cmd_hire's inner create call is a
      # re-entrant no-op re-lock.
      # DIVE-1013: `hire <role> --from-market --dry-run` is a read-only preview
      # (resolve + DIVE-995 disclosure, creates nothing) — run it OUTSIDE the
      # lock so it needs no root, exactly like `agent inspect`.
      local _hire_market=0 _hire_dry=0 _ha
      for _ha in "$@"; do
        case "$_ha" in --from-market|--market) _hire_market=1 ;; --dry-run) _hire_dry=1 ;; esac
      done
      # DIVE-10001: `--help` is a question, answered before the lock (whose
      # ensure_state needs root) — a non-root seat was told it lacked root.
      if _verb_help_wanted "$@"; then cmd_hire --help
      elif (( _hire_market && _hire_dry )); then
        cmd_hire "$@"
      else
        AUDIT_CMD="hire"; AUDIT_ARGS=("$@")
        with_registry_lock cmd_hire "$@"
      fi ;;
    agent)
      _agent_verb_dispatch "$@" ;;
    fire)
      # `5dive fire <name>` — top-level synonym for `agent rm` (fire an agent).
      # DIVE-10001: `--help` gets the `agent rm` block, before the lock needs root.
      if _verb_help_wanted "$@"; then _agent_verb_dispatch rm --help; exit $?; fi
      AUDIT_CMD="agent rm"; AUDIT_ARGS=("$@")
      with_registry_lock cmd_rm "$@" ;;
    account)
      _account_verb_dispatch "$@" ;;
    config)
      # DIVE-4251: the PER-BOX settings surface (`5dive config verify=<policy>`),
      # distinct from `5dive agent config <name> set …`, which is per-seat. A
      # customer's "do my tasks get graded" answer belongs to the BOX; a per-seat
      # copy of it is not a box default. Read is unprivileged; the write requires
      # root (cmd_box_config calls require_root itself) because the file it lands
      # in is root-owned and group-readable by every agent.
      AUDIT_CMD="config"; AUDIT_ARGS=("$@")
      if [[ "${1:-}" == local-only ]]; then
        # DIVE-7557: `5dive config local-only on|off|status|check`.
        shift; cmd_local_only "$@"
      elif [[ "${1:-}" == public-address=* && $# -eq 1 ]]; then
        # DIVE-7782: a self-hosted box's public address, for share links.
        cmd_public_address "${1#public-address=}"
      else
        cmd_box_config "$@"
      fi ;;
    local)
      # DIVE-7558: the office chat server (src/cmd_local_chat.sh).
      AUDIT_CMD="local"; AUDIT_ARGS=("$@")
      cmd_local "$@" ;;
    whoami)
      # DIVE-2517 (v0.18 "Proof of who"): the one sealed actor derivation, printed
      # with the provenance of every field. Read-only — no state, no lock, and
      # deliberately NO audit row: a verb whose whole job is to report the caller's
      # identity must not need the caller's identity to be writable first.
      cmd_whoami "$@" ;;
    models)
      # DIVE-1883: print the alias -> current model id map (source of truth in
      # src/lib/models.sh). Read-only. The telegram plugin reads
      # `5dive models --json` at boot so its /model picker can't drift again.
      cmd_models "$@" ;;
    host)
      # DIVE-3221: hardened host-remediation verbs, reached through the CLI-root
      # grant an `admin` agent already holds (no new sudoers class, no new tier —
      # lodar answered B on DIVE-3213). Every verb takes structured, validated
      # parameters only: no unit-file content, no shell string, no editor, no
      # caller-supplied path. See the header of src/cmd_host.sh for the finite
      # set of commands each verb can exec as root, and why `repoint` refuses a
      # root-running unit.
      #
      # Audited as a whole: `unit list`/`unit show`/`journal`/`cron show` are
      # reads, but they are reads a privileged seat performs about ANOTHER user's
      # box state, and the row that answers "who repointed this unit" is worth
      # more than the noise it costs.
      AUDIT_CMD="host"; AUDIT_ARGS=("$@")
      cmd_host "$@" ;;
    machine)
      # DIVE-5622: attach any machine the user can SSH into; agents reach it as
      # `ssh <name>`. add/rm write root-owned ssh config, so they require root
      # (cmd_machine checks); ls is a read. Audited: who attached which machine.
      AUDIT_CMD="machine"; AUDIT_ARGS=("$@")
      cmd_machine "$@" ;;
    grok)
      # DIVE-7066/7802: the server owner's own Grok off switch (src/cmd_grok.sh).
      # disable/enable write or remove the root-owned off marker, so cmd_grok
      # checks root itself; status is a read. Audited: who turned Grok on or off.
      case "${1:-}" in enable|disable) AUDIT_CMD="grok"; AUDIT_ARGS=("$@") ;; esac
      cmd_grok "$@" ;;
    doctor)
      # Only audit when a mutating run is requested (--fix/--repair); read-only
      # runs (and --dry-run previews) would spam the log.
      for a in "$@"; do
        if [[ "$a" == "--repair" || "$a" == "--fix" ]]; then
          AUDIT_CMD="doctor"; AUDIT_ARGS=("$@")
          break
        fi
      done
      # --dry-run cancels the mutation, so don't audit it as one.
      for a in "$@"; do [[ "$a" == "--dry-run" ]] && AUDIT_CMD=""; done
      cmd_doctor "$@" ;;
    paperclip-seed)
      # Internal: backfill /home/claude/.<type>/ symlinks from registered
      # agents so paperclipai (running as user `claude`) sees the same auth
      # the agents use. Called from update.sh; safe to invoke manually too.
      ensure_state
      paperclip_seed_all_from_registry
      ok "paperclip credentials seeded from registry" '{seeded:true}' ;;
    watch)
      # Live multi-agent dashboard (htop-style). Read-only — no audit, no lock.
      cmd_watch "$@" ;;
    wall)
      # DIVE-4614: every agent's live TUI on one screen, read-only. Holds no
      # state of its own (it only tiles `tmux attach -r` clients), so like
      # `watch` it takes no lock and is not audited.
      cmd_wall "$@" ;;
    selfcheck)
      # DIVE-2039 (v0.16 "Fails loud"): run each critical rail for real in an
      # ISOLATED state dir and assert the EFFECT, not the report. Every write it
      # makes lands under its own throwaway STATE_DIR/TASKS_DB/AUDIT_LOG, so this
      # never touches the live store, never pings a human, and needs no lock. Not
      # audited: it mutates nothing outside its own temp dirs (same posture as
      # doctor without --fix).
      cmd_selfcheck "$@" ;;
    bug)
      # DIVE-2323: diagnostic bug-report verb against 5dive-ai/5dive. Preview
      # (the default) only builds and prints an allowlisted payload — no lock,
      # no audit, nothing leaves the box. Only --file performs the network
      # write (via `5dive gh issue create`), so that's the only arm audited,
      # same gating style as doctor's --repair/--fix above.
      for a in "$@"; do
        if [[ "$a" == "--file" ]]; then
          AUDIT_CMD="bug"; AUDIT_ARGS=("$@")
          break
        fi
      done
      cmd_bug "$@" ;;
    task)
      # Shared task queue (sqlite). Group-writable store, so no root/lock and
      # no audit — these are high-frequency, low-risk ops any agent runs. SQLite
      # serializes its own writes (busy_timeout) so with_registry_lock isn't needed.
      cmd_task "$@" ;;
    trigger|triggers)
      # DIVE-3931: ingress authenticates and records an event, then ends at the
      # ordinary task queue. Receive/replay attempts are audited in tasks.db;
      # only low-volume configuration changes use the host audit log as well.
      case "${1:-ls}" in
        add|rotate|enable|disable)
          AUDIT_CMD="trigger ${1:-}"; AUDIT_ARGS=("$@") ;;
      esac
      cmd_trigger "$@" ;;
    gate-proof)
      # DIVE-519: mint a human-origin proof token for an approval/secret gate (or
      # toggle enforcement). Root-only (reads the 0400 key); audits its own mint.
      cmd_gate_proof "$@" ;;
    chat)
      # DIVE-6878: encrypted 5dive.app chat (src/cmd_chat.sh). The pairing
      # secret of `chat e2e enable` is NEVER audited; approve/revoke name a
      # device code, which is public.
      case "${1:-}" in
        e2e) [[ "${2:-}" == enable ]] && { AUDIT_CMD="chat e2e enable"; AUDIT_ARGS=(); } ;;
        devices|device) case "${2:-}" in approve|revoke|rm) AUDIT_CMD="chat devices ${2}"; AUDIT_ARGS=("${@:3}") ;; esac ;;
      esac
      cmd_chat "$@" ;;
    secret)
      # DIVE-930/932 secure credential drop: box-side secret-write primitive.
      # Root-only (writes root-owned /etc/5dive/connectors). The value arrives on
      # STDIN, so auditing argv here never captures the secret.
      AUDIT_CMD="secret"; AUDIT_ARGS=("$@")
      cmd_secret "$@" ;;
    wallet)
      # DIVE-10565: the box's USDC wallet (src/cmd_wallet.sh). Root-only; a seat
      # reaches show/pay/freeze through its own sudoers lines, the rest are the
      # owner's. Audited by verb and flags: an address and an amount, no secret.
      AUDIT_CMD="wallet"; AUDIT_ARGS=("$@")
      cmd_wallet "$@" ;;
    helpers)
      # DIVE-9897: a pack seat hires a helper its own pack lists. The public
      # form crosses one sudoers line (helpers _do *) from a seat; _do is the
      # root half and derives the caller from SUDO_UID. Hire and model are
      # audited inside the verb (refusals too), with the seat named.
      if [[ "${1:-}" == _do ]]; then
        shift; AUDIT_CMD="helpers _do"; AUDIT_ARGS=("${1:-}")
        cmd_pack_helpers_do "$@"
      else
        cmd_pack_helpers "$@"
      fi ;;
    hire-link)
      # DIVE-5396: the one-tap hire link a lead sends its owner instead of
      # creating agents. Read-shaped (no registry, no lock, nothing written).
      # DIVE-5722: --create makes a custom agent's draft on 5dive and --hire
      # hires it, so those two and the made agent's slug are audited (never the
      # name or the owner's words in --description).
      AUDIT_CMD="hire-link"; AUDIT_ARGS=()
      for _hl_a in "$@"; do
        [[ "$_hl_a" == --create || "$_hl_a" == --hire || "$_hl_a" =~ ^custom-[a-z0-9]{12}$ ]] && AUDIT_ARGS+=("$_hl_a")
      done
      cmd_hire_link "$@" ;;
    route)
      # DIVE-5396: publish an agent's app on the box's domain (one managed
      # reverse-proxy block; a non-root seat crosses _route_do).
      # DIVE-9814: an import's source can be a signed link, so its args are never audited.
      case "${1:-}" in add|rm|remove|export) AUDIT_CMD="route ${1}"; AUDIT_ARGS=("${@:2}") ;; import) AUDIT_CMD="route import"; AUDIT_ARGS=() ;; esac
      cmd_route "$@" ;;
    site)
      # DIVE-9847: a client's own domain on a seat's published site folder
      # (a non-root seat crosses _route_do, src/cmd_site.sh).
      case "${2:-}" in add|rm|remove) AUDIT_CMD="site domain ${2}"; AUDIT_ARGS=("${@:3}") ;; esac
      cmd_site "$@" ;;
    pkg)
      # DIVE-5396: install a system package from the box's apt repositories
      # (a non-root seat crosses _pkg_do). Install only.
      case "${1:-}" in install) AUDIT_CMD="pkg install"; AUDIT_ARGS=("${@:2}") ;; esac
      cmd_pkg "$@" ;;
    tool|tools)
      # DIVE-5366: keys for the tools agents use (GitHub, Vercel, Stripe, ...),
      # pasted in the Mini App. Values arrive on STDIN, so argv is safe to audit.
      # DIVE-5934: a Google sign-in's client/start/submit/cancel are audited too; the
      # sign-in file and the address also arrive on STDIN (DIVE-10474). poll is not
      # (the Mini App calls it every few seconds).
      case "${1:-}" in
        set|rm|remove) AUDIT_CMD="tool ${1}"; AUDIT_ARGS=("${@:2}") ;;
        google) case "${2:-}" in client|start|submit|cancel) AUDIT_CMD="tool google ${2}"; AUDIT_ARGS=("${@:3}") ;; esac ;;
        # DIVE-9982: an agent's phone number recorded or forgotten (status is a read).
        phone) case "${2:-}" in set|off) AUDIT_CMD="tool phone ${2}"; AUDIT_ARGS=("${@:3}") ;; esac ;;
      esac
      cmd_tool "$@" ;;
    org)
      # Agent org chart (sqlite, same store as tasks). Read/write, no audit/lock.
      cmd_org "$@" ;;
    human|humans)
      # DIVE-3342: human accounts — one identity per person carrying their
      # telegram/buzz/discord ids, so a gate can name the PERSON who may clear it
      # instead of delivery guessing from whoever last DM'd the bot. Same store as
      # tasks/org; reads unprivileged, writes take root themselves (the table is
      # trusted input to gate delivery). No lock: plain sqlite writes, like org.
      cmd_human "$@" ;;
    people)
      # DIVE-8035: who may talk to each agent, across Telegram and Teams — one
      # list in the tasks DB, written out to each bot's allowFrom, each Teams
      # config and the roles file. Reads open; writes take root themselves; a
      # seat reaches only `knock file` / `knock answer` (narrow sudoers lines).
      cmd_people "$@" ;;
    guard)
      # DIVE-10767: the fixed steps a security seat may take on its own once the
      # owner turns one on (src/cmd_guard.sh). A non-root caller re-runs itself
      # through the one `_guard` sudoers line; every act is audited root-side.
      cmd_guard "$@" ;;
    owner-ask)
      # DIVE-4982: a browser ask the owner answers from Telegram. `browser` sends it
      # (the seat's run re-runs itself as root, where the proof is written); `tap`
      # applies the owner's tap as root. The tap's argument carries the owner's
      # nonce, so its audit row is filled in by the verb with the ask and the
      # tapper only, never the argument.
      case "${1:-}" in
        browser) AUDIT_CMD="owner-ask browser"; AUDIT_ARGS=("${@:2}") ;;
        tap) AUDIT_CMD="owner-ask tap"; AUDIT_ARGS=() ;;
      esac
      cmd_owner_ask "$@" ;;
    telegram-app)
      # DIVE-5185: an existing customer's agent bot (/app) asks for a one-time
      # my.5dive.ai Mini App link signed into the box owner's account. Read-shaped
      # (no registry, no lock); the Telegram id is not a secret, the link is never
      # audited because it is one.
      AUDIT_CMD="telegram-app ${1:-}"; AUDIT_ARGS=()
      cmd_telegram_app "$@" ;;
    board)
      # DIVE-4779: the READ CONTRACT — one versioned JSON document describing this
      # host's board, for a consumer that must not open core's private store. Same
      # group-writable read as `ui` and `task ls`: no root, no lock, no write path.
      # `--contract-version` answers without touching the store at all, so it is
      # the negotiation a plugin runs before it decides whether it can run here.
      cmd_board "$@" ;;
    project|projects)
      # Project namespaces for the task queue (DIVE-484). Same group-writable
      # store as tasks; read/write, no root/lock.
      cmd_project "$@" ;;
    loop)
      # LOOP-7: agent-native multi-agent orchestration over the task queue +
      # loop_runs table. JSON in/out; same group-writable store, no root/lock.
      cmd_loop "$@" ;;
    goal)
      # DIVE-984 (OSS-2): outcome -> validated, guardrailed task graph. A planner
      # agent (via loop spawn) decomposes an outcome into tasks + deps under a
      # project; goal add validates + gates before materializing. Same group-
      # writable store, no root/lock.
      cmd_goal "$@" ;;
    objective|objectives)
      # OSS-19 (OSS-26 phase A1): outcome-loop objectives — a standing goal bound
      # to a read-only metric command. add/ls/show/pause/resume/rm/tick. Same
      # group-writable store as tasks; read/write, no root/lock. OSS-27 adds the
      # re-plan cycle (`objective replan`): the planner reads the metric + its own
      # originated work and emits a guardrailed diff (create/reprioritize/cancel)
      # through the goal materialize path — origination rides ONE count-checkpoint
      # gate, T2 creates gate hard, and it can only touch its own originated tasks.
      cmd_objective "$@" ;;
    heartbeat)
      # Wake-on-work scheduler. on/off mutate the registry (lock taken inside
      # cmd_heartbeat); tick is the root cron driver; ls is read-only. No audit
      # — tick fires every few minutes and would flood the log; the wakes it
      # triggers are visible via each agent's own transcript.
      cmd_heartbeat "$@" ;;
    liveness)
      # DIVE-3778 v0.23 headline: effect-derived liveness. Read-only, no root, no
      # process table — a seat is alive only against a timestamped artifact it
      # WROTE, and `not-reached` is a third verdict that never folds into green.
      # No audit wrapper: pure reporting, and it is called at cron frequency by
      # anything watching the fleet.
      cmd_liveness "$@" ;;
    supervisor)
      # DIVE-724 P1: observe-only fleet supervisor. Board/--watch are read-only;
      # --tick appends rows to the supervisor_events table (tasks.db) and takes
      # ZERO recovery actions. No audit-log wrapper — like heartbeat tick it's
      # cron-frequency and would flood the log; its own events table IS the
      # audit trail (root + registry lock not needed: sqlite serializes writes).
      cmd_supervisor "$@" ;;
    usage)
      # Per-agent / per-task token visibility for subscription agents. Read-only
      # (scans sibling transcripts + the task DB); the `budget` subcommand writes
      # a small soft-cap store. No registry mutation/lock; budget writes take root
      # inside cmd_usage. No audit — pure reporting + a visibility-only cap.
      cmd_usage "$@" ;;
    cost)
      # DIVE-1019: budget-focused burn view (per-agent 24h tokens vs soft/ceiling)
      # + the enforcement subcommands. Same read-only/root posture as `usage`;
      # `cost budget ...` proxies to the same store writes (root inside).
      cmd_cost "$@" ;;
    activity)
      # DIVE-1022: "what your agent actually did" — per-run/per-task trail of
      # files touched + commands run + cost, from the session transcripts. Same
      # read-only posture as `usage` (root to read sibling homes; no lock/audit).
      cmd_activity "$@" ;;
    digest)
      # Deterministic per-fleet standup digest (DIVE-544 Tier 1): task queue +
      # usage + heartbeat health, zero agent tokens. Read-only reporting; no
      # registry mutation/lock, no audit (same posture as usage).
      cmd_digest "$@" ;;
    disk)
      # DIVE-5190: the SAFE box-disk sweep (an allowlist: rebuildable caches and,
      # under 10% free, finished sessions' week-old temp folders, DIVE-11346)
      # and the once-per-episode low-disk alarm; `tick` is the hourly root cron
      # driver. No registry mutation/lock; no audit line — it logs what it freed
      # to its own log, same posture as digest.
      cmd_disk "$@" ;;
    run|runs)
      # DIVE-3932: execution attempts beneath tasks. Read-mostly over the same
      # group-writable store as tasks (`run retry` only ever APPENDS an attempt);
      # no root, no registry lock, no audit line — same posture as trace/usage.
      cmd_run "$@" ;;
    reflex)
      # DIVE-4866: decision receipts (phase 0) — read-only log + offline replay
      # harness over the task store. No mutation/lock/audit, same posture as trace.
      cmd_reflex "$@" ;;
    trace)
      # INST-1: causal timeline for one task (goal → ship). Read-only view over
      # existing data — task transition columns + project/parent/objective/loop
      # origin + gate provenance + the audit log. No mutation/lock/audit line,
      # same posture as usage/digest/memory.
      cmd_trace "$@" ;;
    memory)
      # DIVE-726 Phase 1a: queryable team memory read-path. Read-only (scans
      # markdown memory stores + shared wiki); no registry mutation/lock/audit,
      # same posture as usage/digest.
      cmd_memory "$@" ;;
    fleet)
      # DIVE-204 v0.2: multi-box control plane. Phase 1 = the fleet registry
      # (add/ls/show/rm of peer boxes — host/user/port + key PATH, never key
      # material). add/rm take root + write fleet.json; ls/show are read-only.
      # Fan-out read/command land in later phases.
      cmd_fleet "$@" ;;
    init)
      # Interactive first-run wizard: pick a type → install → auth → create
      # → "send hello". Calls back into the same CLI for each step.
      AUDIT_CMD="init"; AUDIT_ARGS=("$@")
      cmd_init "$@" ;;
    _app_hint)
      # DIVE-6781: hidden, read-only. install.sh prints the phone-app block
      # through this, so the installer and `init` share one copy of the words.
      cmd_app_hint ;;
    _usb_install)
      # DIVE-7598: hidden. Run by the USB file's starter, from the 5dive inside
      # the update file, to install a new box with no internet.
      AUDIT_CMD="_usb_install"; AUDIT_ARGS=("$@")
      cmd_usb_install "$@" ;;
    _self_update_hint)
      # DIVE-6799: hidden, read-only. The last line install.sh prints: nightly
      # updates are off and recommended. Silent on a managed box or when on.
      _su_nightly_hint ;;
    company)
      # OSS-34: onboarding-wizard sugar for a self-steering company. Thin macro
      # over project + objective (+ goal) — shells back into those commands; no
      # new state or engine. Same group-writable store as tasks; no root/lock
      # (the sub-commands it calls own their own writes).
      cmd_company "$@" ;;
    constitution)
      # DIVE-1742: top-level front door onto the machine-enforced constitution.
      # `show` (READ) composes one JSON envelope (guardrails/thresholds/veto +
      # seal/verify state + amendment receipts) the dashboard consumes instead
      # of parsing constitution.yaml in-browser; init (DIVE-1701) + set/edit
      # (DIVE-1743) seed and solo-seal it. All of it is the constitution kernel
      # — no council (DIVE-4893: `council` is a plugin, see _moved_verb_repo).
      cmd_constitution "$@" ;;
    up)
      # Compose-style: bring up agents declared in 5dive.yaml. Mutating but
      # the per-agent `agent create` calls take the registry lock + audit
      # themselves, so no need to wrap here.
      AUDIT_CMD="up"; AUDIT_ARGS=("$@")
      cmd_compose_up "$@" ;;
    down)
      AUDIT_CMD="down"; AUDIT_ARGS=("$@")
      cmd_compose_down "$@" ;;
    ps)
      # Read-only — no audit, no lock.
      cmd_compose_ps "$@" ;;
    export)
      # Read-only — dump the live fleet to a v2 5dive.yaml.
      cmd_compose_export "$@" ;;
    team)
      # Provision a whole company-structure template (wraps `up`); the per-agent
      # create calls take the lock + audit themselves.
      # DIVE-11402: an import runs in its own unit, which audits itself.
      if [[ "${1:-}" == import ]]; then
        lazy_need _team_import_wants_job
        if _team_import_wants_job "$@"; then _team_import_job "${@:2}"; exit $?; fi
      fi
      AUDIT_CMD="team"; AUDIT_ARGS=("$@")
      cmd_team "$@" ;;
    uninstall)
      # Thin wrapper: fetch install.sh and exec --uninstall. Keeps a single
      # source of truth for what gets removed (install.sh) and dodges the
      # "old bundles ship stale uninstall logic" problem.
      [[ $EUID -eq 0 ]] || fail "$E_PERMISSION" "uninstall must run as root (sudo 5dive uninstall)"
      local installer
      if command -v curl >/dev/null 2>&1; then
        installer=$(mktemp)
        curl -fsSL "https://raw.githubusercontent.com/$(gh_org)/5dive/main/install.sh" -o "$installer" \
          || fail "$E_GENERIC" "failed to fetch installer"
        chmod +x "$installer"
        exec bash "$installer" --uninstall "$@"
      else
        fail "$E_NOT_FOUND" "curl is required for 5dive uninstall"
      fi ;;
    self-update|self_update|update)
      # `--check` is a read-only version probe (no root, no mutation): compares
      # the installed CLI to the published release so the dashboard maintenance
      # tile can show a "your CLI is behind — update now" prompt. Everything
      # else in this branch mutates the box, so it stays root-gated.
      if _verb_help_wanted "$@"; then
        # Before the root check: asking what a verb does must not need root.
        printf '%s\n' "usage: 5dive self-update     # update the CLI + plugins, then restart agents (root; alias: 5dive update)" \
                       "       5dive update --check   # read-only: is the CLI behind/stale? (no root)" \
                       "       5dive self-update --on|--off   # nightly updates on a self-hosted box (root; off by default)" \
                       "       5dive self-update --status     # are nightly updates on, and what did the last run do (no root)" \
                       "       5dive self-update --from=<file> [--allow-downgrade]   # install a signed update file from a disk, no network (root)"
      elif [[ "${1:-}" == "--write-pubkey" ]]; then
        # DIVE-7577: install.sh pins the release update key on the box.
        [[ $# -eq 1 ]] || fail "$E_USAGE" "self-update --write-pubkey takes no other arguments"
        [[ $EUID -eq 0 ]] || fail "$E_PERMISSION" "self-update --write-pubkey must run as root"
        _ou_write_pubkey
      elif [[ "${1:-}" == "--check" ]]; then
        shift
        cmd_update_check "$@"
      elif [[ "${1:-}" == "--status" ]]; then
        # DIVE-6799: read-only, like --check.
        [[ $# -eq 1 ]] || fail "$E_USAGE" "self-update --status takes no other arguments"
        _su_nightly_status
      elif [[ "${1:-}" == "--on" || "${1:-}" == "--off" || "${1:-}" == "--nightly" ]]; then
        # DIVE-6799: --on/--off install/remove the timer; --nightly is what the
        # timer runs (no-op unless a tag has run on 5dive's own servers for 24h).
        [[ $# -eq 1 ]] || fail "$E_USAGE" "self-update $1 takes no other arguments"
        [[ $EUID -eq 0 ]] || fail "$E_PERMISSION" "self-update $1 must run as root (sudo 5dive self-update $1)"
        AUDIT_CMD="self-update"; AUDIT_ARGS=("$@")
        case "$1" in
          --on)  _su_nightly_on ;;
          --off) _su_nightly_off ;;
          *)     # DIVE-7557: a leftover timer on a local-only box skips quietly
                 # (exit 0, so systemd does not mark the unit failed every night).
                 if local_only_on; then echo "self-update: skipped — local-only mode is on"; exit 0; fi
                 _su_nightly_run ;;
        esac
      else
        # On-demand "update everything + reload" for OSS self-hosters with no
        # scheduler: runs install.sh --upgrade (CLI + plugins) then restarts
        # running agents so the changes load. Mirrors the managed nightly.
        [[ $EUID -eq 0 ]] || fail "$E_PERMISSION" "self-update must run as root (sudo 5dive self-update)"
        AUDIT_CMD="self-update"; AUDIT_ARGS=("$@")
        cmd_self_update "$@"
      fi ;;
    acp)
      # DIVE-3017: ACP over stdio, spawned BY a client (Buzz's runtime picker), so
      # this verb's stdout is the wire. AUDIT_CMD is deliberately NOT set: cmd_acp
      # `exec`s into bun, which replaces the process before the dispatcher's EXIT
      # trap can fire (DIVE-2797), so the row is written inside cmd_acp instead.
      cmd_acp "$@" ;;
    -h|--help|help) usage ;;
    *)
      # DIVE-4035 — contract §2's live half, and the ONLY place a plugin verb is
      # reachable. Sitting last is the whole guarantee: every builtin above has
      # already matched, so an installed plugin cannot shadow one no matter what
      # its manifest says. It is also the cost argument — a registry read here is
      # paid only by a command that was about to die anyway, never by the
      # heartbeat's `task ls`.
      #
      # _plugin_dispatch_verb EXECS when a plugin claims $top, so control does
      # not come back. It returns non-zero, silently, only when nothing claims
      # it — and then this reads exactly as it did before the row.
      # The `if !` is load-bearing under header.sh's errexit: a bare call
      # returning 1 would exit the CLI right here with a silent 1 instead of
      # reaching fail(), so the "no plugin claims it" path would print nothing at
      # all. Attaching the condition also exempts the function's body from
      # errexit — deliberate, because every refusal inside it goes through
      # fail(), which exits on its own, and every other non-zero (no jq, no
      # store, unreadable json) is meant to fall through to "unknown command".
      # DIVE-6938: the dev-team verbs first, and never past this line. Four of
      # them are reached through exact NOPASSWD root grants, so they may run only
      # from the pinned devteam plugin (src/lib/devteam.sh), never from whichever
      # plugin claims the name; without it, one line says where they went.
      # Called bare, not under `||`: that would switch errexit off inside every
      # one of these verbs.
      if _devteam_is_verb "$top"; then
        _devteam_verb "$top" "$@"
        exit $?
      fi
      if ! _plugin_dispatch_verb "$top" "$@"; then
        _moved_verb_notice "$top"
        fail "$E_USAGE" "unknown command: $top"
      fi ;;
  esac
}

# EXIT trap picks up AUDIT_CMD set by the dispatcher + real exit code and
# appends one NDJSON line to the audit log. Installed once at script load so
# every code path (including fail/exit) passes through it.
trap on_exit_audit EXIT
# DIVE-12364: note where a command failed, for the report above. `set -E` makes
# functions inherit it. It changes nothing: bash restores $? after the trap.
set -E
trap '_FIVE_ERR_AT="$?:$LINENO:${FUNCNAME[0]:-}:$-"' ERR

# DIVE-6935: which dev-team modules the devteam plugin supplies on this box.
# Before main, so the first module load already sees it; on a box without the
# plugin it is one stat.
_devteam_init

main "$@"
