## Unreleased — fix(plugins): only root can change the box's plugin sources (DIVE-12028)

The box keeps a copy of each plugin source and refreshes it as root every night. Some of those copies could be changed by any agent account on the box, so code planted there would have run as root. Each refresh now takes that write access away first and keeps it off, and a newly added source starts closed.
