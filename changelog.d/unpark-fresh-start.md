## Unreleased — fix(heartbeat): a row coming out of a scheduled park is no longer called starving or stranded

A row parked with `task park --wake` used to come back still carrying the nudge count from before the park, so a row that waits on purpose drifted toward the starvation warning, a priority bump and a reassignment. The stranded alert also dated it from the day it was filed. It could ping "stranded 7d" in the same minute the park ended.

Now the end of a park, on schedule or by `task unpark`, starts the row fresh: its nudge count is cleared and the stranded alert counts from the unpark. A row that is never parked and sits untouched is alerted exactly as before.
