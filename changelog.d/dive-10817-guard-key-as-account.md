## Unreleased — fix(guard): the key step reads and rewrites a key file as its own account, never as root (DIVE-10817)

Security fix for the `key` step shipped in v0.163.0. Root rewrote `~/.ssh/authorized_keys` itself, so the account being blocked could swap the file for a link in the gap and have root write its content anywhere, including root's own key file. The block and its undo now read and write the file as the account whose home holds it, so a planted link only reaches what that account could already write. An oversized file is refused, never cut.
