## Unreleased — feat(tool): iCloud Calendar, so agents see and add events that show on the iPhone

The owner connects iCloud once: Settings › Tools › iCloud Calendar opens their server's own secure page (`5dive secret link --tool=icloud-calendar`), with two boxes in plain words, "Apple ID" and "App-specific password", and one line on where to make that password (account.apple.com › Sign-In and Security). The values are saved as `ICLOUD_LOGIN` and `ICLOUD_APP_PASSWORD`, the same as `5dive tool set icloud-calendar` at a terminal. Only Apple's app-specific shape (`abcd-efgh-ijkl-mnop`) is taken, never the Apple ID's own password. Saving them installs the icloud-calendar skill on every employee: it reads events over CalDAV, and adds, changes or deletes one only after the owner's yes.

A tool's secure page now names the tool and each box in plain words where the CLI has them (`TOOL_NAME`, `TOOL_VAR_LABEL`), and a two-value tool can check each value's shape on its own (`TOOL_VAR_RE`).
