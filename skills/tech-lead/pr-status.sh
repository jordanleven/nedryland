#!/usr/bin/env bash
# Show each open PR's draft/ready state, CI status, how many agent
# reviews approved its current head, and who it's waiting on.
#
# Usage (from inside the repo):
#   pr-status.sh
#
# Reviews are read from the PR body's `## Status` lines, exactly:
#   - /code-review (agent <x>): <approved | changes requested | blockers> on <sha>
# A line counts for the head when <sha> is a 7+ character prefix of the
# head SHA, so a push resets the count until fresh reviews are recorded.
#
# NEXT says who the PR is waiting on:
#   Agents  draft, with fewer than 2 approvals on the head, or any
#           `changes requested` or `blockers` on the head
#   You     draft with 2+ approvals on the head: ready for the user's look
#   CI      ready, with checks running or failing
#   Merge   ready, with checks passing (or none)
set -euo pipefail

if [ $# -gt 0 ]; then
  echo "usage: pr-status.sh" >&2
  exit 1
fi

printf '%-6s %-6s %-8s %-8s %-7s %s\n' PR STATE CHECKS REVIEWS NEXT TITLE
gh pr list --state open --limit 1000 \
  --json number,title,isDraft,headRefOid,statusCheckRollup,body \
  --jq '.[] | .headRefOid as $head | [
      .number,
      (if .isDraft then "draft" else "ready" end),
      ([.statusCheckRollup[]? | (.conclusion // .state // "")] as $s
        | if ($s | length) == 0 then "-"
          elif ($s | map(IN("FAILURE","ERROR","TIMED_OUT","CANCELLED","ACTION_REQUIRED","STARTUP_FAILURE","STALE")) | any) then "fail"
          elif ($s | map(IN("","PENDING","EXPECTED","IN_PROGRESS","QUEUED","WAITING","REQUESTED")) | any) then "running"
          else "pass" end),
      # Latest verdict per agent for this head, from the Status lines.
      ([(.body // "") | split("\n")[]
        | capture("^\\s*- /code-review \\(agent (?<agent>[^)]+)\\): (?<verdict>approved|changes requested|blockers) on (?<sha>[0-9a-fA-F]{7,40})\\b")?
        | select(. as $r | $head | ascii_downcase | startswith($r.sha | ascii_downcase))]
        | reduce .[] as $r ({}; .[$r.agent | ascii_downcase] = $r.verdict)
        | [([.[] | select(. == "approved")] | length),
           ([.[] | select(. != "approved")] | length)]
        | "\(.[0]) \(.[1])"),
      .title
    ] | @tsv' |
  sort -n |
  while IFS=$'\t' read -r number state checks reviews title; do
    approved=${reviews% *}
    open=${reviews#* }
    if [ "$state" = "draft" ]; then
      if [ "$approved" -ge 2 ] && [ "$open" -eq 0 ]; then next="You"; else next="Agents"; fi
    elif [ "$checks" = "pass" ] || [ "$checks" = "-" ]; then
      next="Merge"
    else
      next="CI"
    fi
    flag=""
    [ "$open" -gt 0 ] && flag="  <- $open review(s) want changes"
    printf '%-6s %-6s %-8s %-8s %-7s %s%s\n' "#$number" "$state" "$checks" "$approved/2" "$next" "$title" "$flag"
  done
