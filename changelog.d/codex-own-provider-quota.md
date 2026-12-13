## Unreleased — fix(pace): a Codex agent on your own AI provider is no longer paused by an old OpenAI quota reading (DIVE-10584)

A Codex agent set up with its own AI provider has no OpenAI plan limit, so 5dive no longer reports one for it. Before, it could pick up an old OpenAI reading from back when the agent used a ChatGPT login, then pause your server's work for up to a week over usage that wasn't yours.

The old reading is cleared on its own with the update, so there's nothing to delete by hand. Agents that use a ChatGPT login read their limits as before.
