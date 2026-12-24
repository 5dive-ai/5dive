## Unreleased — fix(team): a hired team's members show the job their team gave them (DIVE-11404)

`team import` saved each member's role but no title, so the app showed the character's own job instead: in a team whose file says Research, Dude read "Community Manager". The import now saves the title too. Teams already on a server get theirs once, on the first command after this update. A title you typed yourself is kept.
