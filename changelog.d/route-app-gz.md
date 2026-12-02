## Unreleased — feat(route): move one app to another server as its own file

`5dive route export <name>` packs one of an agent's apps into `<name>.app.tar.gz`: its files and how it starts, without its `data/` folder (the owner's own data stays home). A file that looks like a secret stops the export.

`5dive route import <file|link|name>` installs it as an app of the agent you pick (`--agent`, the team lead by default), private in My apps. A name already taken is refused with a free one to use (`--as`). The app can carry a short note for that agent, which goes into its instructions and leaves again with `route rm`.

`5dive route inspect` shows all of this before anything is installed.
