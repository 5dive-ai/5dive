## Unreleased — feat: `5dive calls`, the phone calls a plan includes (DIVE-10442)

Some plans include phone calls on 5dive's own phone account (30 minutes a week on the Market Publishers all-in plan). `5dive calls allowance` says whether this account has them and how many minutes are left this week, `5dive calls place` makes one call from the call's words (a JSON object on stdin), and `5dive calls status <id>` reads it until it has ended. The phone key stays with 5dive; the box never holds it.

Standard seats reach it through a new exact-path grant (`5dive calls *`), which the installer's sudoers pass adds to existing seats on update. The phone-assistant skill uses it when the box has no phone key of its own.
