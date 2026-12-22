## Unreleased — fix(plugin): a plugin added from a local folder reaches every agent (DIVE-11242)

`5dive plugin add` from a marketplace that is a folder on the server installed the plugin but registered it with no agent, because an agent had no URL to clone. Agents now read the server's own copy of that folder, so the plugin's skills reach them as they do from a git source. The folder needs a `.claude-plugin/marketplace.json`; one without it is still refused, with that reason.
