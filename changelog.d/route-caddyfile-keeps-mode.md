## Unreleased — fix(route): `route add/rm/set` keeps the Caddyfile's file mode (DIVE-11120)

A route change used to write the new Caddyfile at 0644 whatever mode the old one had. A Caddyfile kept at 0640 (for example `root:caddy`, because it holds inline `basic_auth` password hashes) became readable by every account on the box, and a hand-set 0640 was undone without notice on the next route change. The new file now keeps the old one's mode as well as its owner and group, and Caddy still validates it as its own service user. A default 0644 Caddyfile stays 0644.
