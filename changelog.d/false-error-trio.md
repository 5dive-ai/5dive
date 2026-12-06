## Unreleased — fix: three false errors on read-only calls

`5dive hire --help` and `5dive fire --help` now print their usage on a seat without root, instead of "must run as root". `5dive memory get` on a slug that does not exist now prints only its "no atom" line (still exit 4), without the "bug in the CLI" banner. A key request (`task need --type=secret`) may now link the provider page where the person makes the key, such as https://openrouter.ai/keys.
