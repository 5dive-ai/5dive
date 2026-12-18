## Unreleased — fix(plugin): voice notes are still heard when voice replies are switched off (DIVE-10905)

`5dive plugin disable voice` is how an owner turns voice replies off: agents answer in text only. It also stopped hearing in the web chat, the app's hands-free mode and the partner API, because they hear through `5dive voice hear` and a disabled plugin's command did not run. `voice hear` now runs while the voice plugin is disabled. It runs only from the first-party voice plugin, and every other voice subcommand, like every other disabled plugin's command, stays off.
