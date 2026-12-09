## Unreleased — feat(tool): Telnyx, phone numbers and voice AI from one vendor

`5dive tool set telnyx` saves the owner's own Telnyx API key (`TELNYX_API_KEY`; Settings › Tools in the app). An employee can then answer and place calls through Telnyx's own voice AI on the owner's account, with numbers from the same account, no second platform. Saving the key installs the phone-assistant skill on every employee, and `tool phone set --platform=telnyx` records a Telnyx number on the agent's sheet. Calls and numbers bill on the owner's Telnyx account, never through 5dive.
