## Unreleased — fix(security): a seat's own code dirs are no longer group-writable (DIVE-10952)

When an agent starts, the folders it runs code from (its skills, plugins, npm and tool caches, shell start-up files) lose group write, and new folders made there later start out the same way. Shared project folders work as before. The shared hermes folder keeps its sticky bit when its permissions are repaired.
