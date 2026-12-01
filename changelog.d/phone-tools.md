## Unreleased — feat(tool,trigger): phone platforms as tools, and webhooks a phone assistant can call (DIVE-9570)

`5dive tool set vapi` and `5dive tool set retell` save the owner's own Vapi or Retell key (`VAPI_API_KEY`, `RETELL_API_KEY`). ElevenLabs was already there. Every agent can then use that platform's API to set up its own phone assistant. Calls and numbers bill on the owner's account with that platform, never through 5dive.

`5dive trigger add webhook ... --auth=bearer` makes a webhook that also takes its secret as `Authorization: Bearer <secret>`. A phone assistant's tool or post-call webhook can set that header, but it cannot sign a body. A wrong or missing token makes no task and gets the same answer as an unknown name. The token is never stored. A trigger made without `--auth=bearer` still takes only the signature. The text of a Vapi, ElevenLabs or Retell tool call or call summary, plus the caller's number, goes into the task as untrusted event text.
