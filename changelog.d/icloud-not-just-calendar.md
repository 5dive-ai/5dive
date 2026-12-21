## Unreleased — feat(tool): iCloud, not just Calendar (DIVE-11133)

The iCloud tool is now called iCloud on the box's secure page and in `tool --help`: the same Apple ID and app-specific password let agents read Calendar, Contacts and Mail, and add or send only after the owner's yes. The tool id stays `icloud-calendar`, so an owner who already connected keeps the connection and does not reconnect.
