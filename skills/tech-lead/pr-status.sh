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
# NEXT says who the PR is waiting on, in lifecycle order:
#   Agents       no approval on the head, or the last line on it is
#                `changes requested` or `blockers` (draft or ready)
#   You (local)  draft and approved: the user's local look; the lead marks
#                it ready after their OK (that OK isn't recorded, so there's
#                no separate "Lead (mark ready)")
#   CI           ready and approved, checks running or failing, or none
#                registered yet on a base branch that has .github/workflows
#   You (QA)     ready and approved, checks passing (or none registered and
#                no .github/workflows on the base branch), and the head
#                isn't curated: the user's QA look; the lead curates after
#                their OK (shown here until the curated mark lands)
#   You (merge)  as You (QA), and the head is curated: the user merges.
#                The behind count is checked separately.
#
# A head is curated when curate-commits' mark-curated.sh has marked it:
# a comment by the gh user running this script whose body is exactly
# "<!-- curate-commits -->", a newline, then "Curated for main at <sha>."
# with the head's full SHA. Comments are read, every page of them, only
# for PRs that could be You (QA) or You (merge) (ready, approved, checks
# green) or that carry the `curated` label. Several PRs may be ready at
# once.
#
# The `agent-reviewed` label is only a visible, filterable copy of the
# Status line, which stays the source of truth. A PR is flagged when they
# disagree: the label is on it but the head has no approval (a push since
# the review, say, with no workflow removing the label), or the head is
# approved but the label is missing. A `curated` label on a head the
# marker comment doesn't name is flagged too.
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

# Is <sha> the head mark-curated.sh last marked on PR <n>? It posts as the
# gh user, so the same login is required. --paginate prints one JSON array
# per page; jq -s merges them. Any error counts as not curated.
me=""
head_is_curated() {
  local n=$1 sha=$2 count
  if [ -z "$me" ]; then
    me=$(gh api user --jq .login 2>/dev/null) || return 1
  fi
  count=$(gh api --paginate "repos/{owner}/{repo}/issues/$n/comments?per_page=100" 2>/dev/null |
    jq -s --arg me "$me" --arg body "$(printf '<!-- curate-commits -->\nCurated for main at %s.' "$sha")" \
      '[add // [] | .[] | select(.user.login == $me and .body == $body)] | length') || return 1
  [ "${count:-0}" -gt 0 ]
}

# Fields are joined with \x1f rather than @tsv, so titles print as-is.
sep=$'\x1f'
printf '%-6s %-6s %-8s %-8s %-12s %s\n' PR STATE CHECKS REVIEWS NEXT TITLE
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
      (if ([.labels[]?.name] | index("curated")) != null then "1" else "0" end),
      $head,
      .baseRefName,
      .title
    ] | join("\u001f")' |
  sort -n |
  while IFS="$sep" read -r number state checks verdict unparsed labeled curated_label head base title; do
    green=0
    if [ "$verdict" = "approved" ] && [ "$state" = "ready" ]; then
      if [ "$checks" = "pass" ] || { [ "$checks" = "-" ] && ! base_has_workflows "$base"; }; then
        green=1
      fi
    fi
    curated=0
    if [ "$green" = 1 ] || [ "$curated_label" = 1 ]; then
      head_is_curated "$number" "$head" && curated=1
    fi
    if [ "$verdict" != "approved" ]; then
      next="Agents"
    elif [ "$state" = "draft" ]; then
      next="You (local)"
    elif [ "$green" = 0 ]; then
      next="CI"
    elif [ "$curated" = 1 ]; then
      next="You (merge)"
    else
      next="You (QA)"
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
    if [ "$curated_label" = 1 ] && [ "$curated" = 0 ]; then
      flag="$flag  <- curated label, but the head isn't curated"
    fi
    printf '%-6s %-6s %-8s %-8s %-12s %s%s\n' "#$number" "$state" "$checks" "$reviews" "$next" "$title" "$flag"
  done
