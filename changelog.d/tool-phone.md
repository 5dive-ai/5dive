## Unreleased — feat(tool): an agent's own phone number, for the app's Phone row

`5dive tool phone status <agent> --json` answers the number an agent answers and calls from, the account it is on (Retell, Vapi, ElevenLabs or Twilio) and which phone tools have a key, so the app's agent sheet shows a Phone row next to Telegram, Teams and Email. The agent records the number it was given with `5dive tool phone set <agent> --number=+14155550134 --platform=retell`; `5dive tool phone off <agent>` makes it stop using it. Off never releases the number: it stays on the owner's own account.
