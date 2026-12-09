## Unreleased — fix(dashboard): a one-button ask reaches the app chat (DIVE-10004)

The app chat's relay took a question with 2 to 10 buttons, so an agent's ask with one button (a lone «Done») arrived as plain text, while Telegram showed the button. `_dashboard_relay ask` now takes 1 to 10. An ask with no button is still refused.
