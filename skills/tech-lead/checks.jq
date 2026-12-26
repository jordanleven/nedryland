# A pull request's checks in one word, for pr-status.sh and `previews`.
#
# Use with `jq -L <this dir> 'include "checks"; ...'`.
#
# checks_summary, given an array of checks as `gh pr list --json
# statusCheckRollup` gives them, gives "fail", "running", "pass", or "-"
# when there are none. It counts the latest run of each check, by workflow
# and name (or status context), and leaves out Reviews Complete.
def checks_summary:
  [.[]?
    | select((.name // .context // "") | endswith("Reviews Complete") | not)
    | {key: "\(.workflowName // "")/\(.name // .context // "")",
       at: (.startedAt // .completedAt // ""),
       s: (.conclusion // .state // "")}]
  | group_by(.key) | map(max_by(.at) | .s) as $s
  | if ($s | length) == 0 then "-"
    elif ($s | map(IN("FAILURE","ERROR","TIMED_OUT","CANCELLED","ACTION_REQUIRED","STARTUP_FAILURE","STALE")) | any) then "fail"
    elif ($s | map(IN("","PENDING","EXPECTED","IN_PROGRESS","QUEUED","WAITING","REQUESTED")) | any) then "running"
    else "pass" end;
