## Unreleased — feat(models): codex seats on a default model follow a newer default on every box (DIVE-10884)

Every self-update now turns on the switch that lets a codex agent on a default model move to a newer model of the same family once one ships. Before, it was off on every box. Agents whose owner picked a model are still never moved, and each move still waits for a one-message check that the new model answers.

To keep a box out of it: `sudo 5dive agent _float_provider_models --disable`. Updates keep that choice.
