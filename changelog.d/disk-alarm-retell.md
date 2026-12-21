## Unreleased — fix(disk): the low-disk alarm speaks again when the disk keeps filling (DIVE-11122)

The low-disk alarm used to tell the owner once and then stay silent until free space came back to 10%, even as the disk slid to 0. It now tells them again when free space drops 2 more points below the last warning, and always once at 1%, with a message that says it is still filling and from where. A disk that holds steady after a warning still gets no repeat, and recovery to 10% still starts a fresh episode.
