## Unreleased — fix(ci): public repos name no country's language either, and release notes are checked before they publish (DIVE-10006)

The public wording check now refuses the name of that one country's language too, in any case, with any suffix and in its own alphabet, and it reads every tracked file's path as well as its text. Where a language must be named, write "more languages" or "the owner's language"; a code like `ru` and the word Cyrillic are fine. Every public repo runs the same check, so this one list changes them all.

The nightly release cut now runs the check on the generated release notes and refuses to create the release page if they name a banned word. `wording-guard.py --text-file <file>` checks any draft the same way.

The repo's own comments, tests and change notes were reworded to match; the features themselves are unchanged.
