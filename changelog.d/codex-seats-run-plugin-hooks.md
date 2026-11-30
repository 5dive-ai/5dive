## Unreleased — feat(plugins): Codex agents run an add-on's own hooks

A Claude agent gets an add-on's hooks (browser's "this page is blocked, open it in the browser" nudge, the mod guard) through Claude's plugin system. A Codex agent got none of them, because Codex has no plugin hook loader.

Now an add-on can list its Codex hooks in its manifest (`fivedive.codex_hooks`), and every Codex agent wires them into its own Codex config at each start. Turning the add-on off takes its hooks out at the next start; the owner's own hooks are never touched.
