#!/usr/bin/env bash
# Show each open PR's draft/ready state, CI status, whether its review
# approved the current head, and who it's waiting on.
#
# Usage (from inside the repo):
#   pr-status.sh
#
# The review is read from the PR body's `## Status` section (up to the
# next `#` or `## ` heading, ignoring fenced code), from lines like:
#   - /code-review: <approved | changes requested | blockers> on <sha>
# The older `- /code-review (agent <x>): ...` form is read too, and
# `- /code-review: pending` means no review yet. Verdicts match in any
# case and may end with a period. A line counts for the head when <sha>
# is a 7+ character prefix of the head SHA; the last such line wins. Any
# other `- /code-review` line in Status is flagged as unparsed.
#
# REVIEWS is 1/1 when the last line on the head is `approved`, else 0/1.
# NEXT says who the PR is waiting on:
#   Agents  no approval on the head, or the last line on it is
#           `changes requested` or `blockers` (draft or ready), or a
#           draft that is approved: the lead's move is to mark it ready
#   CI      ready and approved, checks running or failing, or none
#           registered yet on a base branch that has .github/workflows
#   You     ready and approved, and checks passing, or no checks
#           registered and no .github/workflows on the base branch: the
#           user's look, code review and merge; curation is checked
#           separately
#
# The `agent-reviewed` label is only a visible, filterable copy of the
# Status line, which stays the source of truth. A PR is flagged when they
# disagree: the label is on it but the head has no approval (a push since
# the review, say, with no workflow removing the label), or the head is
# approved but the label is missing.
set -euo pipefail

if [ $# -gt 0 ]; then
  echo "usage: pr-status.sh" >&2
  exit 1
fi

# Does the base branch have .github/workflows? With no checks registered,
# that decides between waiting on CI and having nothing to wait on.
# Cached per base as "<base>=<0|1>" lines (bash 3.2 has no associative
# arrays). Any error but a 404 counts as having workflows, so NEXT stays CI.
workflow_cache=""
base_has_workflows() {
  local base=$1 out has=1 line
  while IFS= read -r line; do
    case "$line" in
      "$base=1") return 0 ;;
      "$base=0") return 1 ;;
    esac
  done <<<"$workflow_cache"
  if ! out=$(gh api "repos/{owner}/{repo}/contents/.github/workflows?ref=$base" --jq 'length' 2>&1); then
    case "$out" in *"HTTP 404"*) has=0 ;; esac
  elif [ "$out" = 0 ]; then
    has=0
  fi
  workflow_cache="$workflow_cache$base=$has"$'\n'
  [ "$has" = 1 ]
}

# Fields are joined with \x1f rather than @tsv, so titles print as-is.
sep=$'\x1f'
printf '%-6s %-6s %-8s %-8s %-7s %s\n' PR STATE CHECKS REVIEWS NEXT TITLE
# shellcheck disable=SC2016 # $head and $s are jq variables
gh pr list --state open --limit 1000 \
  --json number,title,isDraft,headRefOid,baseRefName,statusCheckRollup,body,labels \
  --jq '.[] | (.headRefOid | ascii_downcase) as $head | [
      (.number | tostring),
      (if .isDraft then "draft" else "ready" end),
      ([.statusCheckRollup[]? | (.conclusion // .state // "")] as $s
        | if ($s | length) == 0 then "-"
          elif ($s | map(IN("FAILURE","ERROR","TIMED_OUT","CANCELLED","ACTION_REQUIRED","STARTUP_FAILURE","STALE")) | any) then "fail"
          elif ($s | map(IN("","PENDING","EXPECTED","IN_PROGRESS","QUEUED","WAITING","REQUESTED")) | any) then "running"
          else "pass" end),
      # Lines inside `## Status`, outside fenced code. A fence closes only
      # on the same character, repeated at least as often as it opened.
      ((.body // "") | gsub("\r"; "") | split("\n")
        | reduce .[] as $l ({in: false, fence: null, lines: []};
            if .fence != null then
              (($l | capture("^ {0,3}(?<f>`+|~+)\\s*$") | .f) // "") as $f
              | .fence as $open
              | if ($f | startswith($open.c)) and ($f | length) >= $open.n
                then .fence = null else . end
            elif ($l | test("^ {0,3}(```|~~~)")) then
              ($l | capture("^ {0,3}(?<f>`+|~+)") | .f) as $f
              | .fence = {c: $f[0:1], n: ($f | length)}
            elif ($l | test("^#{1,2}(\\s|$)")) then
              .in = ($l | test("^##\\s+Status\\s*$"; "i"))
            elif .in then .lines += [$l]
            else . end)
        | [.lines[] | select(test("^\\s*[-*+]\\s*/code-review\\b"; "i"))
           | if test("^\\s*- /code-review( \\(agent [^)]+\\))?: pending\\.?\\s*$"; "i") then empty
             else (capture("^\\s*- /code-review( \\(agent [^)]+\\))?: (?<v>approved|changes requested|blockers) on (?<sha>[0-9a-f]{7,40})\\.?\\s*$"; "i")
                   // {v: "unparsed", sha: ""})
             end
           | {v: (.v | ascii_downcase), sha: (.sha | ascii_downcase)}]
        | ([.[] | select(.v != "unparsed" and (.sha as $sha | $head | startswith($sha)))] | last | .v // "none"),
          ([.[] | select(.v == "unparsed")] | length | tostring)),
      (if ([.labels[]?.name] | index("agent-reviewed")) != null then "1" else "0" end),
      .baseRefName,
      .title
    ] | join("\u001f")' |
  sort -n |
  while IFS="$sep" read -r number state checks verdict unparsed labeled base title; do
    if [ "$verdict" != "approved" ] || [ "$state" = "draft" ]; then
      next="Agents"
    elif [ "$checks" = "pass" ]; then
      next="You"
    elif [ "$checks" = "-" ] && ! base_has_workflows "$base"; then
      next="You"
    else
      next="CI"
    fi
    reviews="0/1"
    [ "$verdict" = "approved" ] && reviews="1/1"
    flag=""
    case "$verdict" in
      "changes requested"|blockers) flag="  <- $verdict" ;;
    esac
    [ "$unparsed" -gt 0 ] && flag="$flag  <- $unparsed unparsed /code-review line(s)"
    if [ "$labeled" = 1 ] && [ "$verdict" != "approved" ]; then
      flag="$flag  <- agent-reviewed label, but the head isn't approved"
    elif [ "$labeled" = 0 ] && [ "$verdict" = "approved" ]; then
      flag="$flag  <- approved, but no agent-reviewed label"
    fi
    printf '%-6s %-6s %-8s %-8s %-7s %s%s\n' "#$number" "$state" "$checks" "$reviews" "$next" "$title" "$flag"
  done
