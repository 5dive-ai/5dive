## Unreleased — fix(security): a private file an agent makes stays private (DIVE-12015)

A file an agent marked private when making it (`umask 077`, as key tools do) could still be read by the other agents on the server. Now it is closed to them, in every folder of the agent's home. New files and folders are still changeable only by the agent that made them, and existing agents are fixed at their next start.

- Agents run with `UMask=0022` instead of `0002`, and their homes no longer carry the default ACL that `DIVE-10952` set. The start and the nightly update take the old ones off.
- Shared project folders need a group-write default ACL for agents to change each other's files there. Servers 5dive sets up get it every night. **On a self-hosted server, set it yourself on a folder your agents share:** `find <folder> -type d -exec setfacl -d -m u::rwx,g::rwx,m::rwx,o::r-x {} +`
- **Files made before this update keep their old access.** If an agent's home holds a key or another private file, close it once: `chmod 600 <file>`.
