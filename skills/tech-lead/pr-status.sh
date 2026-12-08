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
# CURATED is yes when the PR has the `curated` label and the viewer's
# newest `<!-- curate-commits -->` comment names the head ("Curated for
# main at <sha>."), no when that comment is stale or the label is gone,
# and - when there's no such comment (the same rule as devports). As in
# devports, the comment is looked for among the PR's last 100 comments.
# NEXT says who the PR is waiting on:
#   Agents  no approval on the head, or the last line on it is
#           `changes requested` or `blockers` (draft or ready), or an
#           approved PR whose curation is stale (CURATED no) that would
#           otherwise wait on You
#   You     an approved draft curated on its head, or with no curate
#           mark at all (CURATED -, e.g. a repo that doesn't curate): the
#           user's local look and OK, after which the lead marks it ready
#           just before the merge; or ready, approved and not stale, with
#           checks passing, or no checks registered and no
#           .github/workflows on the base branch: the user's merge
#   CI      ready and approved, checks running or failing, or none
#           registered yet on a base branch that has .github/workflows
#
# Each check counts by its latest run on the head. SKIPPED or NEUTRAL
# runs count only when the check has no other run, so a later skipped
# run can't hide an earlier failure. A latest run that was CANCELLED
# (job timeouts included) counts as running for 5 minutes after it
# completed, while a new run should follow, and as fail after that,
# unless a newer SKIPPED or NEUTRAL run superseded it.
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

# The curate-commits marker counts only from the gh user, as in devports.
# A GitHub login is letters, digits and hyphens, so it's safe in the jq.
# If any lookup for it fails, CURATED is - for every PR, with a warning,
# rather than no table at all.
curated_ok=1
curated_warn() {
  [ "$curated_ok" = 0 ] || echo "pr-status.sh: $1; CURATED shows - for every PR" >&2
  curated_ok=0
}
me=$(gh api user --jq .login) || curated_warn "couldn't look up the gh user"
case "$me" in
  ""|*[!A-Za-z0-9-]*) curated_warn "unexpected gh user '$me'" ;;
esac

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

# The newest curate-commits marker from the gh user in each open PR's last
# 100 comments, as "<number> <sha>" lines: the same window as devports
# (`gh pr list --json comments` reads the first 100 instead).
# The repo is looked up first: -f doesn't fill in {owner} and {repo}, and
# -F would turn a numeric repo name into a number.
curated_shas=""
if [ "$curated_ok" = 1 ]; then
  repo=$(gh repo view --json owner,name --jq '"\(.owner.login)/\(.name)"') ||
    curated_warn "couldn't look up the repo"
fi
if [ "$curated_ok" = 1 ]; then
# shellcheck disable=SC2016 # $owner, $name and $endCursor are GraphQL variables
curated_shas=$(gh api graphql --paginate -f owner="${repo%%/*}" -f name="${repo#*/}" -f query='
  query($owner: String!, $name: String!, $endCursor: String) {
    repository(owner: $owner, name: $name) {
      pullRequests(states: OPEN, first: 100, after: $endCursor) {
        nodes { number comments(last: 100) { nodes { author { login } body } } }
        pageInfo { hasNextPage endCursor }
      }
    }
  }' --jq '.data.repository.pullRequests.nodes[]
    | (.number | tostring) as $n
    | [.comments.nodes[] | select(.author.login == "'"$me"'" and ((.body | split("\n")[0] | rtrimstr("\r")) == "<!-- curate-commits -->"))]
    | last | .body // "" | [capture("Curated for main at (?<sha>[0-9a-f]{7,40})\\.").sha] | first // ""
    | select(length > 0) | "\($n) \(.)"') || {
  curated_shas=""
  curated_warn "couldn't read the PRs' curate-commits comments"
}
fi
curated_sha() {
  local n sha
  while IFS=' ' read -r n sha; do
    [ "$n" = "$1" ] && { printf '%s' "$sha"; return; }
  done <<<"$curated_shas"
  return 0
}

# Fields are joined with \x1f rather than @tsv, so titles print as-is.
sep=$'\x1f'
printf '%-6s %-6s %-8s %-8s %-8s %-7s %s\n' PR STATE CHECKS REVIEWS CURATED NEXT TITLE
# shellcheck disable=SC2016 # $head, $s and $real are jq variables
gh pr list --state open --limit 1000 \
  --json number,title,isDraft,headRefOid,baseRefName,statusCheckRollup,body,labels \
  --jq 'def ts: if . == null or . == "" or startswith("0001-") then null else . end;
    .[] | (.headRefOid | ascii_downcase) as $head | [
      (.number | tostring),
      (if .isDraft then "draft" else "ready" end),
      # The rollup keeps every run of a check on the head, superseded ones
      # too (re-runs, a body-edit run after a push run, runs cancelled by
      # concurrency), so each check is judged by its latest run only: per
      # workflow and name for a check run, per context for a status, by
      # start time (an unstarted run is the newest). SKIPPED and NEUTRAL
      # runs decide only when the check has no other run. A latest run
      # that was cancelled counts as running within 5 minutes of
      # completing, since a new one should follow, and as fail after,
      # unless a newer SKIPPED or NEUTRAL run superseded it.
      (([.statusCheckRollup[]?
        | {k: (if .__typename == "StatusContext" then "s:\(.context)"
               else "c:\(.workflowName // "")\u001f\(.name)" end),
           t: ((if .__typename == "StatusContext" then (.createdAt | ts) // (.startedAt | ts)
                else (.startedAt | ts) // (.completedAt | ts) end) // "9999"),
           v: (.conclusion // .state // ""),
           r: ((.completedAt | ts) as $c | $c != null and (now - ($c | fromdateiso8601)) < 300)}]
        | group_by(.k)
        | map(max_by(.t) as $newest
              | (map(select(.v | IN("SKIPPED","NEUTRAL") | not)) | if length > 0 then max_by(.t) else null end) as $real
              | if $real == null then $newest
                elif $real.v == "CANCELLED" and ($newest.v | IN("SKIPPED","NEUTRAL")) and $newest.t > $real.t then $newest
                else $real end
              | if .v == "CANCELLED" then (if .r then "PENDING" else "FAILURE" end) else .v end)) as $s
        | if ($s | length) == 0 then "-"
          elif ($s | map(IN("FAILURE","ERROR","TIMED_OUT","ACTION_REQUIRED","STARTUP_FAILURE","STALE")) | any) then "fail"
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
    # Curated: the newest marker comment from the gh user names the head,
    # and the curated label is on.
    c=$(curated_sha "$number")
    if [ -z "$c" ]; then
      curated="-"
    elif [ "$curated_label" = 1 ] && [ "${head#"$c"}" != "$head" ]; then
      curated="yes"
    else
      curated="no"
    fi
    # A repo without curate marks (CURATED -) isn't held up on curation;
    # a stale mark (no) is, ready or not.
    if [ "$verdict" != "approved" ]; then
      next="Agents"
    elif [ "$state" = "draft" ]; then
      next="You"
      [ "$curated" = "no" ] && next="Agents"
    elif [ "$checks" = "pass" ] ||
         { [ "$checks" = "-" ] && ! base_has_workflows "$base"; }; then
      next="You"
      [ "$curated" = "no" ] && next="Agents"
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
    printf '%-6s %-6s %-8s %-8s %-8s %-7s %s%s\n' "#$number" "$state" "$checks" "$reviews" "$curated" "$next" "$title" "$flag"
  done
