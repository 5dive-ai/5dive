## Unreleased — test(agent activity): the activity test no longer fails every morning

The `agent activity` test planted today's events at fixed times between 08:00 and 12:00 UTC. Before noon those times were still in the future, so the command dropped them and 7 of 21 checks failed. The events are now placed just before the current time and kept on today's date, so the test passes at any hour, midnight included. Only the test changed; the command did not.
