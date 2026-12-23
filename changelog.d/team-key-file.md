## Unreleased — fix(secret): the secure link takes a whole key file for a team (DIVE-11332)

Connecting BigQuery to a team failed at the last step: Google's key is a file of several lines, and the secure link refused anything longer than one line for a team. Now the owner pastes the whole file. It is saved for that team's agents only, and they get its path as `$<KEY>_FILE`.
