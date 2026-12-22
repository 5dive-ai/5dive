## Unreleased — fix(disk): the hourly cache clean leaves nvm's cache folder with normal permissions (DIVE-11188)

`5dive disk tick` clears nvm's download cache through nvm, which deletes the folder and makes it again. On a server whose default umask is 002 the new folder came back group-writable. The clean now runs with umask 022.
