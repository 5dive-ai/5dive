## Unreleased — fix(helpers): a helper a seat hires shares the team folder with it (DIVE-10041)

A team import gives its members one shared folder (DIVE-6991), but a helper an agent hired itself with `5dive helpers hire` never got it: Felix's researcher could not open a file his chronicler wrote.

Now the hire does it. The helper joins every team the hiring agent is in (reporting to that agent there), and gets that team's folder and a note naming it in its instructions. An agent in no team (a pack imported on its own) gets a folder for itself and its helpers, `/var/lib/5dive/teams/pack-<agent>/handoff`. Never a box-wide folder: another business on the same box gets nothing.

`5dive helpers folder` makes and grants the folder now, for an agent or for one of its helpers. Run it once for helpers hired before this release.
