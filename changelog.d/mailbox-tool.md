## Unreleased — feat(tool): Mailbox.bot, a postal address and paper letters

The owner adds their own Mailbox.bot key on their server's own secure page, never in the app: Settings › Tools › Mailbox.bot opens it (`5dive secret link --tool=mailbox`). The key is saved as `MAILBOX_BOT_API_KEY`, the same as `5dive tool set mailbox` at a terminal. Only an agent key (`sk_agent_…`) is taken, never the account key. An employee can then read the letters that arrive at the owner's Mailbox.bot address, scanned, and send a paper letter by post. Every letter it sends is shown to the owner first (who it goes to, its first line and its price) and goes out only on their yes. Saving the key installs the postal-mail skill on every employee. Letters bill on the owner's Mailbox.bot credits, never through 5dive.

`5dive secret link --tool=<id>` works for any tool in the catalog that takes a key: one box per key on the page, all saved in one tap.
