## Unreleased — fix(route): on a server named only <name>.5dive.app, apps are a path on that name

New 5dive servers can be named only `<name>.5dive.app` (DIVE-9865). Such a server has one address and one certificate. `5dive route add myapp` and a pack's apps now publish at `https://<name>.5dive.app/myapp/` there, instead of a `myapp.<name>.5dive.app` address that would never resolve. `/secret` is reserved for the server's secret links. Servers on 5dive.com are unchanged.
