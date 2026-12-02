## Unreleased — feat(site): any agent can put a client's own domain on a site folder it published

An agent could already publish a static site at `https://<server>/s/<agent>/<folder>/` with no admin rights, but pointing the client's own domain at it needed an admin to edit the web server's config by hand.

`5dive site domain add <domain> <folder>` now does that for any agent, for its own folders only. It refuses until the domain's DNS points at the server and says which record to set, so nobody can claim a name they do not control. The server's own names, another agent's folders and links are refused. HTTPS is automatic. `site domain ls` lists your domains, `site domain rm <domain>` takes one down, and removing an agent takes its domains down with it.

The web server config is now also checked as the web server's own user (not as root) before every `route` or `site domain` change, so a check can no longer leave files behind that break the next reload.
