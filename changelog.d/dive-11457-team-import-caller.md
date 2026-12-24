## Unreleased — fix(team): a team hired in the app starts with the server's demo AI again (DIVE-11457)

A team import now runs in its own unit, and in there every caller looked like an agent. An agent may not use the owner's demo AI, so a team the owner hired without naming an account came up with no AI at all. The import now settles who asked before it moves into the unit. An agent's own import still gets no demo AI. The import's result also names any member that came up with no AI sign-in.
