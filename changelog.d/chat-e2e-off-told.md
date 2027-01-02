## Unreleased — fix(chat): turning encrypted chat off reaches the app (DIVE-12304)

`5dive chat e2e disable` told the browsers and the agents, but not 5dive.app, which went on refusing plain messages. The app kept the lock and sealed every message to agents that could no longer read it, so the whole team looked silent. The switch-off now tells 5dive.app which key it retired, and tries again until it is heard. A server that was turned off before this release tells it at its next update.
