#!/usr/bin/env bash
# Show each open PR's draft/ready state, CI status, and how many
# independent reviews have cleared its current head.
#
# Usage:
#   pr-status.sh                         # table for the current repo
#   pr-status.sh log <pr> <sha> <reviewer> <verdict>
#                                        # record a finished review of <sha>;
#                                        # verdict: clear, changes or waived
#   pr-status.sh show <pr>               # every logged review of a PR
#
# Reviews are logged locally (in the repo's common git dir), never posted
# to GitHub. A review only counts for the SHA it ran against, and each
# reviewer's latest verdict for that SHA wins. A head clears the gate with
# two reviewers at `clear` or `waived` and none at `changes`, so a push
# after fixes resets the count until fresh reviews clear the new head.
set -euo pipefail

# `cd && pwd` instead of `--path-format=absolute`, which needs git 2.31+.
git_common_dir=$(cd "$(git rev-parse --git-common-dir)" && pwd)
review_log="$git_common_dir/tech-lead/reviews.tsv"

read_log() { [ -f "$review_log" ] && cat "$review_log" || true; }

case "${1:-}" in
  log)
    if [ $# -ne 5 ]; then
      echo "usage: pr-status.sh log <pr> <sha> <reviewer> <clear|changes|waived>" >&2
      exit 1
    fi
    pr_number=$2
    sha=$3
    reviewer=$4
    verdict=$5
    case "$verdict" in
      clear|changes|waived) ;;
      *) echo "verdict must be clear, changes or waived" >&2; exit 1 ;;
    esac
    case "$pr_number" in
      *[!0-9]*|"") echo "pr must be a number, like 7" >&2; exit 1 ;;
    esac
    case "$reviewer" in
      *[[:space:]]*|"") echo "reviewer must be one word, like review-7-a" >&2; exit 1 ;;
    esac
    reviewer=$(printf '%s' "$reviewer" | tr '[:upper:]' '[:lower:]')
    case "$sha" in
      *[!0-9a-f]*|"") echo "sha must be a full 40-character commit SHA" >&2; exit 1 ;;
    esac
    if [ ${#sha} -ne 40 ]; then
      echo "sha must be a full 40-character commit SHA" >&2
      exit 1
    fi
    mkdir -p "$(dirname "$review_log")"
    printf '%s\t%s\t%s\t%s\t%s\n' "$pr_number" "$sha" "$reviewer" "$verdict" \
      "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$review_log"
    echo "Logged review of #$pr_number at ${sha:0:8} by $reviewer: $verdict"
    exit 0
    ;;
  show)
    if [ $# -ne 2 ]; then
      echo "usage: pr-status.sh show <pr>" >&2
      exit 1
    fi
    read_log | awk -F'\t' -v n="$2" '$1 == n { printf "%s  %-8s  %-8s  %s\n", $5, substr($2, 1, 8), $4, $3 }'
    exit 0
    ;;
  "") ;;
  *)
    echo "usage: pr-status.sh [log <pr> <sha> <reviewer> <verdict> | show <pr>]" >&2
    exit 1
    ;;
esac

# A repo with workflows that shows no checks yet is waiting on CI, not
# running without it (e.g. right after a push).
# Checked on the default branch, from the repo root, whatever is checked
# out here.
has_workflows=""
main_branch=$(gh repo view --json defaultBranchRef --jq .defaultBranchRef.name 2>/dev/null || true)
for ref in "origin/${main_branch:-main}" "${main_branch:-main}" HEAD; do
  if git rev-parse -q --verify "$ref:.github/workflows" >/dev/null; then
    has_workflows=1
    break
  fi
done

printf '%-6s %-6s %-8s %-8s %s\n' PR STATE CHECKS REVIEWS TITLE
gh pr list --state open --limit 1000 \
  --json number,title,isDraft,headRefOid,statusCheckRollup \
  --jq '.[] | [
      .number,
      (if .isDraft then "draft" else "ready" end),
      ([.statusCheckRollup[]? | (.conclusion // .state // "")] as $s
        | if ($s | length) == 0 then "-"
          elif ($s | map(IN("FAILURE","ERROR","TIMED_OUT","CANCELLED","ACTION_REQUIRED","STARTUP_FAILURE","STALE")) | any) then "fail"
          elif ($s | map(IN("","PENDING","EXPECTED","IN_PROGRESS","QUEUED","WAITING","REQUESTED")) | any) then "running"
          else "pass" end),
      .headRefOid,
      .title
    ] | @tsv' |
  sort -n |
  while IFS=$'\t' read -r number state checks head title; do
    [ "$checks" = "-" ] && [ -n "$has_workflows" ] && checks="waiting"
    # Each reviewer's latest verdict for this head: "<cleared> <changes>".
    read -r reviews changes < <(read_log | awk -F'\t' -v n="$number" -v h="$head" \
      '$1 == n && $2 == h { last[$3] = $4 }
       END {
         for (r in last) {
           if (last[r] == "clear" || last[r] == "waived") ok++
           else if (last[r] == "changes") open++
         }
         print ok + 0, open + 0
       }')
    flag=""
    # "-" means the repo runs no checks on this PR, which doesn't block.
    if [ "$changes" -gt 0 ]; then
      flag="  <- $changes review(s) want changes"
    elif [ "$state" = "ready" ] && { [ "$reviews" -lt 2 ] || { [ "$checks" != "pass" ] && [ "$checks" != "-" ]; }; }; then
      flag="  <- not cleared for ready"
    fi
    printf '%-6s %-6s %-8s %-8s %s%s\n' "#$number" "$state" "$checks" "$reviews/2" "$title" "$flag"
  done
