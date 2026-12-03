#!/usr/bin/env bash
# Show each open PR's draft/ready state, CI status, and how many
# independent reviews have been logged against its current head.
#
# Usage:
#   pr-status.sh                         # table for the current repo
#   pr-status.sh log <pr> <reviewer> <verdict>
#                                        # record a finished review of the
#                                        # PR's current head
#
# Reviews are logged locally (in the repo's common git dir), never posted
# to GitHub. A review only counts for the head SHA it was run against, so
# a push after fixes resets the count until a fresh review is logged.
set -euo pipefail

git_common_dir=$(git rev-parse --path-format=absolute --git-common-dir)
review_log="$git_common_dir/tech-lead/reviews.tsv"

if [ "${1:-}" = "log" ]; then
  if [ $# -ne 4 ]; then
    echo "usage: pr-status.sh log <pr> <reviewer> <verdict>" >&2
    exit 1
  fi
  pr_number=$2
  reviewer=$3
  verdict=$4
  head_sha=$(gh pr view "$pr_number" --json headRefOid --jq .headRefOid)
  mkdir -p "$(dirname "$review_log")"
  printf '%s\t%s\t%s\t%s\t%s\n' "$pr_number" "$head_sha" "$reviewer" "$verdict" \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$review_log"
  echo "Logged review of #$pr_number at ${head_sha:0:8} by $reviewer: $verdict"
  exit 0
fi

read_log() { [ -f "$review_log" ] && cat "$review_log" || true; }

printf '%-6s %-6s %-8s %-8s %s\n' PR STATE CHECKS REVIEWS TITLE
gh pr list --state open --limit 100 \
  --json number,title,isDraft,headRefOid,statusCheckRollup \
  --jq '.[] | [
      .number,
      (if .isDraft then "draft" else "ready" end),
      ([.statusCheckRollup[]? | (.conclusion // .state // "")] as $s
        | if ($s | length) == 0 then "-"
          elif ($s | map(IN("FAILURE","ERROR","TIMED_OUT","CANCELLED","ACTION_REQUIRED")) | any) then "fail"
          elif ($s | map(IN("","PENDING","EXPECTED","IN_PROGRESS","QUEUED")) | any) then "running"
          else "pass" end),
      .headRefOid,
      .title
    ] | @tsv' |
  sort -n |
  while IFS=$'\t' read -r number state checks head title; do
    reviews=$(read_log | awk -F'\t' -v n="$number" -v h="$head" \
      '$1 == n && $2 == h { seen[$3] = 1 } END { print length(seen) }')
    flag=""
    if [ "$state" = "ready" ] && { [ "$reviews" -lt 2 ] || [ "$checks" != "pass" ]; }; then
      flag="  <- not cleared for ready"
    fi
    printf '%-6s %-6s %-8s %-8s %s%s\n' "#$number" "$state" "$checks" "$reviews/2" "$title" "$flag"
  done
