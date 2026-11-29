## Unreleased — fix(account): a ChatGPT weekly-only plan's limit reads as the week, not 5h (DIVE-9567)

A Codex usage reading now puts each limit window in the slot its own length names
(`window_minutes`), not by whether Codex sent it first or second. A plan with only a
weekly limit sends that one window first, so `account usage` filed it as the 5-hour
window and the app and the partner API showed weekly use as «5h». It now reads as the
week, with the 5-hour slot empty. A window with no length is placed by how far away its
reset is. A normal 5h + week reading is unchanged.
