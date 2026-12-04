#!/usr/bin/env bash
# Show each open PR's draft/ready state, CI status, how many agent
# reviews approved its current head, and who it's waiting on.
#
# Usage (from inside the repo):
#   pr-status.sh
#
# Reviews are read from the PR body's `## Status` section (up to the next
# `## ` heading, ignoring fenced code), from lines exactly like:
#   - /code-review (agent <x>): <approved | changes requested | blockers> on <sha>
# A line counts for the head when <sha> is a 7+ character prefix of the
# head SHA, and each agent's last line for the head wins. A push resets
# the count until fresh reviews are recorded.
#
# NEXT says who the PR is waiting on:
#   Agents  fewer than 2 approvals on the head, or any `changes requested`
#           or `blockers` on it (draft or ready)
#   You     draft with 2 approvals: ready for the user's look
#   CI      ready with 2 approvals, checks running or failing
#   Merge   ready with 2 approvals, checks passing (or none); curation is
#           checked separately
set -euo pipefail

if [ $# -gt 0 ]; then
  echo "usage: pr-status.sh" >&2
  exit 1
fi

# Fields are joined with \x1f rather than @tsv, so titles print as-is.
sep=$'\x1f'
printf '%-6s %-6s %-8s %-8s %-7s %s\n' PR STATE CHECKS REVIEWS NEXT TITLE
gh pr list --state open --limit 1000 \
  --json number,title,isDraft,headRefOid,statusCheckRollup,body \
  --jq '.[] | (.headRefOid | ascii_downcase) as $head | [
      (.number | tostring),
      (if .isDraft then "draft" else "ready" end),
      ([.statusCheckRollup[]? | (.conclusion // .state // "")] as $s
        | if ($s | length) == 0 then "-"
          elif ($s | map(IN("FAILURE","ERROR","TIMED_OUT","CANCELLED","ACTION_REQUIRED","STARTUP_FAILURE","STALE")) | any) then "fail"
          elif ($s | map(IN("","PENDING","EXPECTED","IN_PROGRESS","QUEUED","WAITING","REQUESTED")) | any) then "running"
          else "pass" end),
      # Lines inside `## Status`, outside fenced code.
      ((.body // "") | split("\n")
        | reduce .[] as $l ({in: false, fence: false, lines: []};
            if ($l | test("^\\s*(```|~~~)")) then .fence = (.fence | not)
            elif .fence then .
            elif ($l | test("^## ")) then .in = ($l | test("^## +Status\\s*$"))
            elif .in then .lines += [$l]
            else . end)
        | [.lines[]
           | match("^\\s*- /code-review \\(agent ([^)]+)\\): (approved|changes requested|blockers) on ([0-9a-fA-F]{7,40})(\\s|$)")
           | {agent: (.captures[0].string | ascii_downcase), verdict: .captures[1].string, sha: (.captures[2].string | ascii_downcase)}
           | select(.sha as $sha | $head | startswith($sha))]
        | reduce .[] as $r ({}; .[$r.agent] = $r.verdict)
        | "\([.[] | select(. == "approved")] | length) \([.[] | select(. != "approved")] | length)"),
      .title
    ] | join("\u001f")' |
  sort -n |
  while IFS="$sep" read -r number state checks reviews title; do
    approved=${reviews% *}
    open=${reviews#* }
    if [ "$approved" -lt 2 ] || [ "$open" -gt 0 ]; then
      next="Agents"
    elif [ "$state" = "draft" ]; then
      next="You"
    elif [ "$checks" = "pass" ] || [ "$checks" = "-" ]; then
      next="Merge"
    else
      next="CI"
    fi
    flag=""
    [ "$open" -gt 0 ] && flag="  <- $open review(s) want changes"
    printf '%-6s %-6s %-8s %-8s %-7s %s%s\n' "#$number" "$state" "$checks" "$approved/2" "$next" "$title" "$flag"
  done
