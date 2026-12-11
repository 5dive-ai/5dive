## Unreleased — fix(update): the nightly update moves existing workers to clean-start (DIVE-10398)

The rule that a worker under a lead starts every task clean, while leads keep their memory, now reaches the workers that already existed on a box. Until now only `5dive self-update` re-checked them, and a managed box's nightly update never runs that, so those workers kept their old mode. The update now re-checks each seat whose mode came from the default; a mode someone set by hand (`--fresh`/`--no-fresh`) or a team import's choice is kept, and a second run changes nothing.
