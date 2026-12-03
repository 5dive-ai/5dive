## Unreleased — feat(email): every agent on a 5dive cloud server gets its own address at <name>.5dive.app, with no setup step

On a server 5dive built, the nightly update now asks 5dive whether the server gets agent mail. If it does, it adds the email plugin and turns mail on, and every agent gets `<agent>@<name>.5dive.app`. A server that has no 5dive.app name yet gets one. A new agent gets its address about 20 seconds after it is made.

Partner servers, test servers and self-hosted servers are left alone. So is a mail server the owner runs on a domain of their own, an agent already connected to a firm mailbox, and an email plugin the owner turned off.
