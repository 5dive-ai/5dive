## Unreleased — fix(auth): Antigravity sign-in finishes on current agy

Newer Antigravity saves a Google sign-in under a second filename (`antigravity-oauth-token-unified`). 5dive only knew the old one, so the sign-in ended in "did not finalize a usable token within 240s" and the account showed no type. 5dive now accepts either file everywhere it looks for the login, uses the newer one when both exist, and copies it to the agent in the form Antigravity reads.

While you sign in, 5dive no longer presses Enter on Google's plan or account-verification screens. If Google asks you to verify the account, `5dive agent auth poll` shows the link (`verifyUrl`) and waits up to 15 minutes.
