## Unreleased — fix(tool): connecting Vapi or Retell gives every employee the phone skill

Saving a Vapi or Retell key with `5dive tool set` (Settings › Tools in the app) now installs the phone-assistant skill on every employee of the box at once, and an employee hired later gets it too. Before, the key was saved but no employee knew how to answer or place a call with it. Boxes that already have one of these keys get the skill at their next nightly update. An employee created with `--no-skills` is left alone.
