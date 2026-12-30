# The 5dive plugin standard (contract v1)

A 5dive plugin is a Claude Code / Codex plugin with a short 5dive section in its
manifest. That section is what 5dive calls "following the standard": it tells 5dive,
before any of your code runs, what the plugin adds and what it needs, so the person
installing it can see both and agree.

Any repository that follows it installs with one command:

```sh
sudo 5dive plugin add <owner>/<repo>             # one plugin in the repo
sudo 5dive plugin add <owner>/<repo>/<plugin>    # pick one from several
```

**Start from the template.** [5dive-ai/5dive-plugin-template](https://github.com/5dive-ai/5dive-plugin-template)
is the smallest plugin that installs: one verb, one skill and one setting, with a README
that walks through renaming it. Press **Use this template** on GitHub, or ask your agent to
build your plugin from it.

## Repository shape

```
.claude-plugin/marketplace.json      # lists the plugins in this repo
<plugin>/.claude-plugin/plugin.json  # the manifest (below)
<plugin>/bin/<verb>                  # only if the plugin adds a 5dive verb
```

`marketplace.json` names each plugin and where it lives:

```json
{ "name": "acme-tools", "owner": {"name": "Acme"},
  "plugins": [ {"name": "weather", "description": "…", "source": "./weather"} ] }
```

Put the plugin in its own directory, not at the repository root. `.5dive-plugin/` and
`.codex-plugin/` are accepted in place of `.claude-plugin/` for the manifest.

## The manifest

```json
{
  "name": "weather",
  "version": "1.0.0",
  "description": "one line",
  "author": {"name": "Acme"},
  "fivedive": {
    "contract": "1",
    "capabilities": ["verb"],
    "verbs": [{"name": "weather", "summary": "today's forecast"}],
    "grants": ["network"],
    "trust": {"publisher": "Acme"}
  }
}
```

- **`name`** must equal the plugin's directory name.
- **`version`** is required. The install path is keyed on it, so a change you publish
  without bumping `version` does not reach anyone who already has the plugin.
- **`fivedive.contract`** is `"1"`; any other value is refused. **A manifest with no
  `fivedive` block, or an empty one, is refused.** That is the standard. A plain Claude Code
  plugin has declared nothing for 5dive to show or register.
- **`fivedive.capabilities`** lists every surface the plugin adds: `channel`, `mcp`,
  `skill`, `verb`, `hook`, `core`. **An undeclared surface is inert.** If you ship an MCP
  server or skills without declaring them, 5dive does not register them, and says so
  at install. `core` is reserved: it is code 5dive reads into itself, and only
  5dive's own `devteam@5dive-plugins` may declare it. Any other plugin declaring it
  is refused at install.
- **`fivedive.verbs`**: with the `verb` capability, each name becomes a top-level
  `5dive <name>` command. 5dive runs `<plugin>/bin/<name>` with the user's arguments
  and nothing else. The manifest names the verb and never supplies a command line.
  A verb that is a builtin 5dive command, or one another installed plugin already
  claims, is refused at install. So is a verb with no executable `bin/<name>`.
  A verb entry may also list `"aliases": ["other"]`: each alias is checked and
  dispatched exactly like a name and needs its own `bin/<alias>`. Use it to rename a
  verb. Keep the old name in `name`, because a 5dive CLI older than the field reads
  only `name` and will still install the plugin under it.
  A verb runs with the access of the account that calls it, with or without `sudo`,
  and so does `fivedive.setup`. Called through `sudo`, 5dive prints one line saying so.
  Started by root itself (a timer, a root login) it is refused: call it from an
  agent's or your own account. Plugins published by 5dive keep the rights 5dive has.
- **`fivedive.grants`** lists the host resources the plugin needs:
  `telegram-token`, `audio-io`, `agent-credentials`, `fs-home`, `network`,
  `browser-profiles`. These appear in plain English on the consent screen. If you
  leave this out, the plugin gets nothing beyond its own directory.
- **`fivedive.setup`** (optional, `{"hint": "…", "command": "…"}`) is a one-time
  host step. 5dive prints it after install and never runs it first. The user
  runs `sudo 5dive plugin setup <plugin>`. When a newer version of an official
  plugin changes the files its setup installs, the nightly update runs that step
  again if the owner ran it with `plugin setup` before, and otherwise prints that
  it is owed.

## Official and community

The tier is decided by **where the plugin comes from**, never by what its manifest
says:

| tier | when |
|---|---|
| `official` | the repository belongs to `github.com/5dive-ai` |
| `community` | any other owner, a fork of one of ours, or a local directory |

A local directory is read with the access of the account that adds it, and again by
that account at every refresh. A link that leads out of the plugin's own folder is left
out of the copy.

`fivedive.trust.review` in the manifest can **lower** a plugin's tier and never raise
it. A manifest that says `"official"` from anywhere else installs as `community`.

A community plugin installs after a consent screen. The screen shows the repository
and the commit, marks the manifest's publisher line as the plugin's own claim, lists
what the plugin is handed, and says:

> Not from 5dive. It runs with your agents' access; there is no sandbox.

`--yes` accepts that screen non-interactively. Without it, a session with no terminal
is refused. The dashboard's one-click install passes `--official-only` and takes only
official plugins; community plugins are installed from the command line.

## What 5dive cannot do for you yet

There is no signing and no remote revocation. If a community plugin turns out to be
bad, 5dive cannot switch it off on your server. The off switch is on the server:

```sh
sudo 5dive plugin disable <plugin>@<marketplace>   # stop it, keep the code
sudo 5dive plugin remove  <plugin>@<marketplace>   # every version, gone
```

Install community plugins from publishers you would trust with your agents'
credentials.

## Lifecycle

```sh
sudo 5dive plugin list
sudo 5dive plugin upgrade <plugin>@<marketplace>     # installs alongside, then flips
sudo 5dive plugin rollback <plugin>@<marketplace>    # flips back
sudo 5dive plugin enable|disable <plugin>@<marketplace>
sudo 5dive plugin remove <plugin>@<marketplace>
```

Official plugins are kept current by `sudo 5dive self-update` (the nightly update on
a self-installed server): it refreshes each plugin's marketplace and upgrades the
plugin to the newest version there. It never upgrades a disabled plugin and never
moves one to a lower version. Community plugins are not moved: the update prints
`<plugin> at 1.0.0, the marketplace offers 1.1.0` and leaves the upgrade to you.
`5dive update --check` lists every box plugin that is behind.
