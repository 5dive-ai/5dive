## Unreleased — fix(task): a follow-up on a finished task carries what the first job asked for (DIVE-12235)

Following up on a finished task opens a new one. It held only your new words and the old result, so whoever built or checked it never saw the first job's requirements. It now also carries the earlier brief, its done-when and its follow-ups, newest first, marked as still in force unless the new words replace them. Long parts are cut, and the cut says where to read the rest.

The checker's wake-up line now names the owner's follow-ups among the things to check.
