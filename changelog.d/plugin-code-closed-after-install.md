## Unreleased — fix(security): new plugin code is closed to other agents as soon as it is installed

A plugin's packages were installed writable by every account on the server, and stayed that way until the agent's next start, which loads them. The nightly plugin refresh, `5dive plugin install` and the agent setup now remove that write access right after the install, also when a step fails (DIVE-12024).
