## Unreleased — feat(secret): a login the owner adds for one team reaches that team's agents, and no one else on the server (DIVE-10041)

Before, a key an agent asked its owner for went into the store every agent on the server reads, so one of Felix's agents could not use a login another of his agents held without it going to every business on the box.

An agent now asks with `5dive task need <row> --type=secret --secret-key=ARCHIVE_LOGIN,ARCHIVE_PASSWORD --connector=team`. The owner fills the one-time link once, and every agent in the asker's team has `$ARCHIVE_LOGIN` and `$ARCHIVE_PASSWORD` from its next command. The team is the asker's team import, or, for an agent with no team, that agent and the helpers it hired. An agent of another team on the same server cannot read it. Root can write one directly with `5dive secret write <KEY> --connector=team-<team>`.

The keys live in `/etc/5dive/connectors/teams/<team>.sh`, readable by the team's members only; joining or leaving the team adds or removes that access. A team key wins over a box-wide key of the same name. A sandboxed agent gets none, as with the box-wide store. Each team folder's note now says how to ask for one.
