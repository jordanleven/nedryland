#!/usr/bin/env bash
# Show each open PR's draft/ready state, CI, review marks and who it's
# waiting on, then the PRs merged today.
#
# Usage (from inside the repo):
#   pr-status.sh
#
# Marks are worked out the way the shared Reviews Complete check works
# them out (jordanleven/nedryland's .github/review-marks/review-marks.sh),
# so the table and the check agree:
#   AGENT    the last `/code-review: <verdict> on <sha>` or `lead: fixes
#            checked on <sha>` line that holds for the head is `approved`
#            or a fix check, and some /code-review verdict exists
#   JORDAN   a `Jordan: OK on <sha> (Orca item <n>)` line holds for the head
#   CURATED  the newest curate-commits marker comment by the gh user names
#            a commit whose history the head keeps (the same commits,
#            rebased)
#   BEHIND   commits on the base the head doesn't have
#   ASK      unticked `- [ ] <question>` boxes under `## Needs your call`:
#            questions the user hasn't answered, which hold Reviews
#            Complete back
# A line holds for the head under the same-diff rule
# (../curate-commits/same-diff.sh): the same tree, or the same change
# against the base, so a rebase or a squash keeps it and any edit to the
# change drops it. When the PR's base was rewritten or replaced, the line's
# commit is measured from the base it was built on, as GitHub recorded it.
# Status lines are read by status-lines.jq: only under
# `## Status`, outside fenced code and HTML comments.
#
# It fetches each PR's base and head (`refs/pull/<n>/head`) from origin,
# and any SHA a Status line names, to compare them. Nothing else changes.
#
# CHECKS counts only the latest run of each check, and leaves out Reviews
# Complete, which NEXT already covers. So a push run cancelled by a later
# run doesn't show as a failure.
#
# NEXT, in lifecycle order:
#   Agents         no agent approval holds for the head, or its last line
#                  is `changes requested` or `blockers`
#   You (look)     agent-approved, no OK from the user for this diff yet
#   Lead (curate)  the user OK'd this diff; agents curate and push, no ask
#   Lead (rebase)  curated, but behind its base; or approved, but still on
#                  commits its base has dropped, so no mark can hold yet
#   Lead (ready)   curated and up to date, still a draft: `gh pr ready`
#   CI             ready, checks running or failing, or none registered on
#                  a base branch that has .github/workflows
#   You (answer)   everything above holds, but a question under Needs your
#                  call is open
#   You (merge)    everything above holds, checks pass and no question is
#                  open: the user merges
#
# Status lines count only on the repo's own branches (not forks), in a
# body last edited, or written, by the gh user or one of TRUSTED_USERS,
# as Reviews Complete counts them. Other PRs are flagged.
#
# Labels are visible copies of the marks. A PR is flagged when the
# agent-reviewed, jordan-reviewed or curated label disagrees with its
# mark, and when a Status line in the mark formats can't be parsed.
set -euo pipefail

if [ $# -gt 0 ]; then
  echo "usage: pr-status.sh" >&2
  exit 1
fi

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=/dev/null # ../curate-commits/same-diff.sh
. "$script_dir/../curate-commits/same-diff.sh"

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

me=$(gh api user --jq .login)
repo=$(gh repo view --json nameWithOwner --jq .nameWithOwner)
# Whose body edits count: TRUSTED_USERS (space separated), else the gh user.
trusted=${TRUSTED_USERS:-$me}
is_trusted() {
  local u
  for u in $trusted; do
    [ "$(printf '%s' "$u" | tr '[:upper:]' '[:lower:]')" = "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" ] && return 0
  done
  return 1
}

# Who last edited each open PR's body (or wrote it, if nobody edited it),
# as "<number> <login>" lines. gh pr list has no editor field.
# shellcheck disable=SC2016 # GraphQL variables, not shell
editors=$(gh api graphql --paginate -F owner='{owner}' -F name='{repo}' -f query='
  query($owner: String!, $name: String!, $endCursor: String) {
    repository(owner: $owner, name: $name) {
      pullRequests(states: OPEN, first: 100, after: $endCursor) {
        nodes { number editor { login } author { login } }
        pageInfo { hasNextPage endCursor }
      }
    }
  }' --jq '.data.repository.pullRequests.nodes[] | "\(.number) \((.editor // .author // {}).login // "")"')

# Each fetch gets its own time limit (FETCH_TIMEOUT, default 90 seconds)
# when a `timeout` command exists, so one stuck fetch can't hang the table.
fetch() {
  if command -v timeout >/dev/null 2>&1; then
    timeout "${FETCH_TIMEOUT:-90}" git fetch -q --no-tags origin "$@" </dev/null
  else
    git fetch -q --no-tags origin "$@" </dev/null
  fi
}

# A Status SHA as a full, fetched commit in $full, or empty when it can't
# be found.
resolve_sha() {
  local short=$1
  full=$(git rev-parse -q --verify "$short^{commit}" 2>/dev/null) || full=""
  [ -n "$full" ] && return 0
  full=$(gh api "repos/{owner}/{repo}/commits/$short" --jq .sha </dev/null 2>/dev/null) || full=""
  [ -n "$full" ] || return 0
  fetch "$full" 2>/dev/null || full=""
}

# The SHA in the newest curate-commits marker comment by the gh user.
# --paginate prints one JSON array per page; jq -s merges them.
marker_sha() {
  gh api --paginate "repos/{owner}/{repo}/issues/$1/comments?per_page=100" </dev/null 2>/dev/null |
    jq -rs --arg me "$me" '
      [add // [] | .[] | select(.user.login == $me)
       | select(.body | test("^<!-- curate-commits -->\r?\nCurated for main at [0-9a-f]{40}\\.\\s*$"))]
      | sort_by(.created_at) | last // empty
      | .body | capture("Curated for main at (?<sha>[0-9a-f]{40})") | .sha'
}

mark() { if [ "$1" = 1 ]; then printf yes; else printf no; fi; }

# Fields are joined with \x1f rather than @tsv, so titles print as-is.
# Marks travel as kind:verdict:sha items separated by spaces, with the
# verdict's own spaces as "_".
sep=$'\x1f'
printf '%-6s %-6s %-8s %-6s %-6s %-7s %-6s %-4s %-14s %s\n' PR STATE CHECKS AGENT JORDAN CURATED BEHIND ASK NEXT TITLE
gh pr list --state open --limit 1000 \
  --json number,title,isDraft,headRefOid,baseRefName,statusCheckRollup,body,labels,isCrossRepository |
  jq -r -L "$script_dir" 'include "status-lines"; .[] | [
      (.number | tostring),
      (if .isDraft then "draft" else "ready" end),
      # The latest run of each check, by workflow and name (or status
      # context), leaving out Reviews Complete.
      ([.statusCheckRollup[]?
        | select((.name // .context // "") | endswith("Reviews Complete") | not)
        | {key: "\(.workflowName // "")/\(.name // .context // "")",
           at: (.startedAt // .completedAt // ""),
           s: (.conclusion // .state // "")}]
        | group_by(.key) | map(max_by(.at) | .s) as $s
        | if ($s | length) == 0 then "-"
          elif ($s | map(IN("FAILURE","ERROR","TIMED_OUT","CANCELLED","ACTION_REQUIRED","STARTUP_FAILURE","STALE")) | any) then "fail"
          elif ($s | map(IN("","PENDING","EXPECTED","IN_PROGRESS","QUEUED","WAITING","REQUESTED")) | any) then "running"
          else "pass" end),
      (.body | status_marks | map("\(.[0]):\(.[1] | gsub(" "; "_")):\(.[2])") | join(" ")),
      # Open questions count whoever edited the body, as in Reviews Complete.
      (.body | open_questions | length | tostring),
      ([.labels[]?.name] | map(select(IN("agent-reviewed","jordan-reviewed","curated"))) | join(" ")),
      (.headRefOid | ascii_downcase),
      .baseRefName,
      (if .isCrossRepository then "1" else "0" end),
      .title
    ] | join("\u001f")' |
  sort -n |
  while IFS="$sep" read -r number state checks marks asks labels head base fork title; do
    flag=""
    # Status lines count only on this repo's own branches, in a body last
    # edited (or written) by a trusted user, as Reviews Complete counts them.
    by=$(printf '%s\n' "$editors" | awk -v n="$number" '$1 == n { print $2 }')
    if [ "$fork" = 1 ]; then
      marks=""
      flag="$flag  <- fork PR: Status lines don't count"
    elif ! is_trusted "$by"; then
      marks=""
      flag="$flag  <- body last edited by ${by:-unknown}: Status lines don't count"
    fi
    fetch "+refs/heads/$base:refs/remotes/origin/$base" "refs/pull/$number/head" 2>/dev/null ||
      echo "warning: could not fetch #$number or $base from origin" >&2
    base_ref="refs/remotes/origin/$base"

    # What the base was before it was rewritten or replaced, if it was.
    restack=0
    if ! base_history=$(sd_base_history "$repo" "$number" fetch); then
      base_history=lost
      flag="$flag  <- could not read its base's history, so no mark holds"
    elif sd_history_lost "$base_history"; then
      flag="$flag  <- an old commit of its base can't be read, so no mark holds: open a new PR"
    else
      rc=0
      sd_needs_restack "$base_ref" "$head" "$base_history" || rc=$?
      case "$rc" in
        0)
          restack=1
          flag="$flag  <- holds commits its base has dropped: rebase only its own onto $base"
          ;;
        1) ;;
        *) flag="$flag  <- git failed comparing its old base" ;;
      esac
    fi

    agent=0 jordan=0 curated=0 reviewed=0 unparsed=0 last="" verdict_now=""
    for item in $marks; do
      kind=${item%%:*}
      rest=${item#*:}
      verdict=${rest%%:*}
      sha=${rest#*:}
      case "$kind" in
        unparsed) unparsed=$((unparsed + 1)); continue ;;
        review) reviewed=1 verdict_now=$verdict ;;
        lead) verdict_now=$verdict ;;
      esac
      resolve_sha "$sha"
      [ -n "$full" ] || continue
      rc=0
      sd_same_diff "$base_ref" "$full" "$head" "$base_history" || rc=$?
      if [ "$rc" = 2 ]; then
        flag="$flag  <- git failed comparing ${full:0:7}"
        continue
      fi
      [ "$rc" = 0 ] || continue
      case "$kind" in
        review | lead) last="$kind:$verdict" ;;
        jordan) jordan=1 ;;
      esac
    done
    if [ "$reviewed" = 1 ]; then
      case "$last" in review:approved | lead:checked) agent=1 ;; esac
    fi

    marked=$(marker_sha "$number") || marked=""
    if [ -n "$marked" ]; then
      resolve_sha "$marked"
      if [ -n "$full" ]; then
        rc=0
        sd_same_history "$base_ref" "$full" "$head" "$base_history" || rc=$?
        case "$rc" in
          0) curated=1 ;;
          2) flag="$flag  <- git failed comparing the curated ${full:0:7}" ;;
        esac
      fi
    fi
    behind=$(sd_git rev-list --count "$head..$base_ref" 2>/dev/null) || behind="?"

    green=0
    if [ "$checks" = "pass" ] || { [ "$checks" = "-" ] && ! base_has_workflows "$base"; }; then
      green=1
    fi
    if [ "$restack" = 1 ] && [ "$reviewed" = 1 ] &&
      { [ "$verdict_now" = approved ] || [ "$verdict_now" = checked ]; }; then
      next="Lead (rebase)"
    elif [ "$agent" = 0 ]; then
      next="Agents"
    elif [ "$jordan" = 0 ]; then
      next="You (look)"
    elif [ "$curated" = 0 ]; then
      next="Lead (curate)"
    elif [ "$behind" != 0 ]; then
      next="Lead (rebase)"
    elif [ "$state" = "draft" ]; then
      next="Lead (ready)"
    elif [ "$green" = 0 ]; then
      next="CI"
    elif [ "$asks" != 0 ]; then
      next="You (answer)"
    else
      next="You (merge)"
    fi

    case "$last" in
      "review:changes_requested") flag="$flag  <- changes requested" ;;
      "review:blockers") flag="$flag  <- blockers" ;;
    esac
    [ "$unparsed" -gt 0 ] && flag="$flag  <- $unparsed unparsed Status line(s)"
    for pair in "agent-reviewed:$agent" "jordan-reviewed:$jordan" "curated:$curated"; do
      label=${pair%:*}
      has=0
      case " $labels " in *" $label "*) has=1 ;; esac
      if [ "$has" = 1 ] && [ "${pair##*:}" = 0 ]; then
        flag="$flag  <- $label label, but no mark for this head"
      elif [ "$has" = 0 ] && [ "${pair##*:}" = 1 ]; then
        flag="$flag  <- $label mark, but no label"
      fi
    done
    printf '%-6s %-6s %-8s %-6s %-6s %-7s %-6s %-4s %-14s %s%s\n' "#$number" "$state" "$checks" \
      "$(mark "$agent")" "$(mark "$jordan")" "$(mark "$curated")" "$behind" "$asks" "$next" "$title" "$flag"
  done

today=$(date +%Y-%m-%d)
merged=$(gh pr list --state merged --search "merged:>=$today" --limit 100 \
  --json number,title,mergeCommit --jq '.[] | "#\(.number) \(.mergeCommit.oid[0:7] // "-") \(.title)"')
echo
if [ -n "$merged" ]; then
  echo "Merged today:"
  printf '%s\n' "$merged" | sort -n -k1.2 | sed 's/^/  /'
else
  echo "Merged today: none"
fi
