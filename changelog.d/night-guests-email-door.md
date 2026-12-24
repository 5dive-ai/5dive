## Unreleased — feat(team): a team file can let strangers' email reach one seat (DIVE-11539)

A first email from someone new waits for the owner's Allow. For a hotel's Desk nearly every guest is new, so nobody was answered at night. A team file can now say `email_inbound: open` on one seat, and `email_notices: [booking.com]` for sites whose notices should reach it at once. Both are set before the seat gets its address, so nothing restarts, and the owner can close the door again in the app. Needs email plugin 0.5.14; with an older one the ordinary door stays.
