## Unreleased — feat(heartbeat): a one-seat trial of two dispatch changes, off unless a seat is chosen

An owner or lead can now try two changes to the task dispatch on one agent before they reach every agent. Set `.heartbeat.dispatchTrial` on that agent's entry to `done-when`, `deadline` or `both`. `done-when` replaces "Self-audit before you close." with a check against the row's own done-when line. `deadline` tells the agent when its row will be cut off, and how long it may go quiet before that happens. Every other agent, and every grading wake, gets the dispatch exactly as before.
