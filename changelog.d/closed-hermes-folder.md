## Unreleased — fix(hermes): agents read the shared Hermes folder and no longer write in it (DIVE-12078)

`/home/claude/.hermes` is now mode 2750 everywhere 5dive sets it: the installer, the Hermes install step, agent create, the Kimi key setup and `5dive-hermes-perms.service`. An update closes it on a server that already has it. Hermes agents still start from it and copy the login to their own home.
