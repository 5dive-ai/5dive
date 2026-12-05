## Unreleased — fix(route): on a partner server with one name, apps are a path on that name

A partner's new servers can be named only `<name>.<partner domain>`, with one address and one certificate, like 5dive's `<name>.5dive.app`. `5dive route add myapp` and a pack's apps now publish at `https://<name>.<partner domain>/myapp/` there. The server says so with `FIVE_ONE_NAME=1` in its provisioning settings. Servers with two names are unchanged.
