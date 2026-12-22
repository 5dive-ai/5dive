## Unreleased — fix(agents): an agent that acts on its own handles the team's keys without asking (DIVE-11268)

An agent on this setting used to ask its owner before touching any key or login. Now it makes, replaces or repairs the team's own keys itself and says so afterwards, and asks only for one it cannot get. Giving anyone outside the team a login, key or access still needs the owner's yes, as do paying, posting and deleting.
