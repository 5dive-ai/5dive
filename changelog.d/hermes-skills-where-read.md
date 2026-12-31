## Unreleased — fix(skills): Hermes and OpenClaw employees get 5dive's own skills (DIVE-12185)

The outside installer 5dive used for skills moved the Hermes ones to a folder Hermes does not read, so a Hermes employee did not know how to reach its teammates or the task board. 5dive now copies them in itself, for Hermes and for OpenClaw, whose folder was named wrong on our side. Existing employees are repaired by the nightly update, skills their owner added included. `5dive agent skill <name> list` now shows the skills these employees can really use.
