## Unreleased — fix(agent list): the app now says so when a Claude org blocks the chat on an API login

An agent signed in to the owner's own Claude API login can still be under an organization's channel list. When that list leaves out the app chat or email, Claude Code drops those messages, and the app showed nothing. `agent list --json` now reads what Claude Code itself decided for each chat plugin, so `orgBlocksChannels` names the blocked chat and the app shows its "Locked by your Claude team" line with the exact entry the admin adds.
