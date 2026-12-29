## Unreleased — feat(plugin): a server can keep new plugin sources to its full admins (DIVE-11640)

Off by default. When root creates `/etc/5dive/plugin-sources-admin-only`, an account that may only run the 5dive command can no longer add a plugin source, roll a plugin back, or install an older 5dive from a file. Adding and upgrading plugins from sources the server already has works as before. Delete the file to switch it off.
