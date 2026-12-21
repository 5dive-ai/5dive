## Unreleased — fix(agents): a Codex employee whose sign-in expired is named, not woken in silence (DIVE-11154)

A Codex employee whose ChatGPT sign-in expired could not renew it, yet every check still called it healthy. Tasks, messages and review handoffs kept going to it and nothing happened. Now, once its sign-in has expired and it was woken after that without renewing:

- you get one message naming the sign-in and the employees on it, with the fix: sign in again in Settings → AI subscriptions;
- no new task is started on it, and it is skipped when a reviewer is picked;
- giving it a task or a review is refused, and the refusal says why;
- `heartbeat wake-task` says the sign-in is dead instead of logging a wake that did nothing.

An employee that was simply idle while its token aged is not affected.
