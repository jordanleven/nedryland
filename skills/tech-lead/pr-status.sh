#!/usr/bin/env bash
# Show each open PR's draft/ready state, CI, review marks and who it's
# waiting on, then the PRs merged today.
#
# Usage (from inside the repo):
#   pr-status.sh          the table
#   pr-status.sh --json   the open PRs as JSON, for `previews`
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
#
# --json prints one array, with no merged PRs. Each PR has the table's
# number, state, checks, agent, jordan, curated, behind, asks and next,
# its head and base, review (the last review line that holds, or
# "approved" once a fix check does), baseHistory, which same-diff.sh's
# functions take, and problem: what failed, so its marks can't be trusted,
# or null.
set -euo pipefail

json=0
if [ "$#" = 1 ] && [ "$1" = --json ]; then
  json=1
elif [ $# -gt 0 ]; then
  echo "usage: pr-status.sh [--json]" >&2
  exit 1
fi

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=/dev/null # ../curate-commits/same-diff.sh
. "$script_dir/../curate-commits/same-diff.sh"

# Does the base branch have .github/workflows? With no checks registered,
# that decides between waiting on CI and having nothing to wait on.
# Any error but a 404 counts as having workflows, so NEXT stays CI.
base_has_workflows() {
  local out
  if ! out=$(gh api "repos/{owner}/{repo}/contents/.github/workflows?ref=$1" --jq 'length' </dev/null 2>&1); then
    case "$out" in *"HTTP 404"*) return 1 ;; esac
    return 0
  fi
  [ "$out" != 0 ]
}

tmp=$(mktemp -d "${TMPDIR:-/tmp}/pr-status.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
# A caller that runs this often can set SD_CACHE to a directory to keep.
if [ -z "${SD_CACHE:-}" ]; then
  SD_CACHE="$tmp/diffs"
  mkdir "$SD_CACHE"
fi
export SD_CACHE

# Fetched while the query below runs, since most of the time goes on
# waiting for GitHub.
gh pr list --state open --limit 1000 \
  --json number,title,isDraft,headRefOid,baseRefName,statusCheckRollup,body,labels,isCrossRepository >"$tmp/prs" &
prs_pid=$!

# The gh user, the repo, and who last edited each open PR's body (or wrote
# it, if nobody edited it), as "me <login>", "repo <owner/repo>" and
# "pr <number> <base> <login>" lines. gh pr list has no editor field.
# shellcheck disable=SC2016 # GraphQL variables, not shell
facts=$(gh api graphql --paginate -F owner='{owner}' -F name='{repo}' -f query='
  query($owner: String!, $name: String!, $endCursor: String) {
    viewer { login }
    repository(owner: $owner, name: $name) {
      nameWithOwner
      pullRequests(states: OPEN, first: 100, after: $endCursor) {
        nodes { number baseRefName editor { login } author { login } }
        pageInfo { hasNextPage endCursor }
      }
    }
  }' --jq '"me \(.data.viewer.login)", "repo \(.data.repository.nameWithOwner)",
    (.data.repository.pullRequests.nodes[] | "pr \(.number) \(.baseRefName) \((.editor // .author // {}).login // "")")')
fact() { printf '%s\n' "$facts" | awk -v kind="$1" '$1 == kind && !done { print $2; done = 1 }'; }
me=$(fact me)
repo=$(fact repo)
# Whose body edits count: TRUSTED_USERS (space separated), else the gh user.
trusted=${TRUSTED_USERS:-$me}
is_trusted() {
  local u
  for u in $trusted; do
    [ "$(printf '%s' "$u" | tr '[:upper:]' '[:lower:]')" = "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" ] && return 0
  done
  return 1
}

# Each fetch gets its own time limit (FETCH_TIMEOUT, default 90 seconds)
# so one stuck fetch can't hang the table. macOS has no `timeout` command,
# but it has perl. Either way, a fetch that ran out of time gives 124 or 142.
fetch() {
  if command -v timeout >/dev/null 2>&1; then
    timeout "${FETCH_TIMEOUT:-90}" git fetch -q --no-tags origin "$@" </dev/null
  else
    perl -e 'alarm shift; exec @ARGV' "${FETCH_TIMEOUT:-90}" git fetch -q --no-tags origin "$@" </dev/null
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

# Runs a function for each line of a file, eight at a time, with the line on
# stdin. Its output goes to $tmp/<function>.<line number>. A failure sets
# row_failed, so the rows still print before the script fails.
row_failed=0
each_row() { # <function> <file>
  local line job i=0 jobs=()
  while IFS= read -r line; do
    i=$((i + 1))
    "$1" <<<"$line" >"$tmp/$1.$i" 2>"$tmp/$1.$i.err" &
    jobs+=("$!")
    if [ ${#jobs[@]} -ge 8 ]; then
      for job in "${jobs[@]}"; do wait "$job" || row_failed=1; done
      jobs=()
    fi
  done <"$2"
  [ ${#jobs[@]} -eq 0 ] || for job in "${jobs[@]}"; do wait "$job" || row_failed=1; done
}
print_rows() { # <function> <file>
  local i=0
  while IFS= read -r _; do
    i=$((i + 1))
    cat "$tmp/$1.$i.err" >&2
    cat "$tmp/$1.$i"
  done <"$2"
}

# One PR's base history and curated mark, which only need GitHub, so they
# run while its commits are fetched.
look_up() {
  local number rc=0
  read -r number _
  marker_sha "$number" >"$tmp/marker.$number" &
  sd_base_history "$repo" "$number" fetch >"$tmp/history.$number" || rc=$?
  printf '%s' "$rc" >"$tmp/history-rc.$number"
  wait || true
}

# "<number> <base>" for each open PR, so its lookups needn't wait for the
# rest of its fields.
printf '%s\n' "$facts" | awk '$1 == "pr" { print $2, $3 }' | sort -n >"$tmp/open"

# Each PR's base and head, in one fetch. When that fails, one PR may be to
# blame, so each gets its own, one at a time: two at once would both lock
# the same base.
refspecs=()
while read -r number base; do
  refspecs+=("+refs/heads/$base:refs/remotes/origin/$base" "refs/pull/$number/head")
done <"$tmp/open"
fetch_pid=""
if [ ${#refspecs[@]} -gt 0 ]; then
  fetch "${refspecs[@]}" 2>/dev/null &
  fetch_pid=$!
fi
each_row look_up "$tmp/open"
fetched=0
[ -z "$fetch_pid" ] || wait "$fetch_pid" || fetched=$?
# --json is for a caller that's waiting, so it doesn't retry a stuck remote.
if [ "$json" = 1 ] && { [ "$fetched" = 124 ] || [ "$fetched" = 142 ]; }; then
  echo "warning: fetching from origin took too long" >&2
elif [ "$fetched" != 0 ]; then
  while read -r number base; do
    fetch "+refs/heads/$base:refs/remotes/origin/$base" "refs/pull/$number/head" 2>/dev/null ||
      echo "warning: could not fetch #$number or $base from origin" >&2
  done <"$tmp/open"
fi

# Fields are joined with \x1f rather than @tsv, so titles print as-is.
# Marks travel as kind:verdict:sha items separated by spaces, with the
# verdict's own spaces as "_".
sep=$'\x1f'
wait "$prs_pid"
jq -r -L "$script_dir" 'include "status-lines"; include "checks"; .[] | [
      (.number | tostring),
      (if .isDraft then "draft" else "ready" end),
      (.statusCheckRollup | checks_summary),
      (.body | status_marks | map("\(.[0]):\(.[1] | gsub(" "; "_")):\(.[2])") | join(" ")),
      # Open questions count whoever edited the body, as in Reviews Complete.
      (.body | open_questions | length | tostring),
      ([.labels[]?.name] | map(select(IN("agent-reviewed","jordan-reviewed","curated"))) | join(" ")),
      (.headRefOid | ascii_downcase),
      .baseRefName,
      (if .isCrossRepository then "1" else "0" end),
      .title
    ] | join("\u001f")' "$tmp/prs" |
  sort -n >"$tmp/rows"
# One opened between the two queries has no lookups, so it waits for the
# next run.
if [ -s "$tmp/rows" ]; then
  awk -F "$sep" 'NR == FNR { split($0, pr, " "); open[pr[1]] = 1; next } $1 in open' "$tmp/open" "$tmp/rows" >"$tmp/known"
  mv "$tmp/known" "$tmp/rows"
fi

# Prints one PR's line of the table, or its fields for --json, from its
# line of $tmp/rows on stdin.
show_pr() {
  local number state checks marks asks labels head base fork title resolved full
  IFS="$sep" read -r number state checks marks asks labels head base fork title
  flag="" problem=""
  git rev-parse -q --verify "$head^{commit}" >/dev/null 2>&1 || problem="could not fetch its head"
  # Status lines count only on this repo's own branches, in a body last
  # edited (or written) by a trusted user, as Reviews Complete counts them.
  by=$(printf '%s\n' "$facts" | awk -v n="$number" '$1 == "pr" && $2 == n { print $4 }')
  if [ "$fork" = 1 ]; then
    marks=""
    flag="$flag  <- fork PR: Status lines don't count"
  elif ! is_trusted "$by"; then
    marks=""
    flag="$flag  <- body last edited by ${by:-unknown}: Status lines don't count"
  fi
  base_ref="refs/remotes/origin/$base"

  # What the base was before it was rewritten or replaced, if it was.
  restack=0
  base_history=$(cat "$tmp/history.$number")
  if [ "$(cat "$tmp/history-rc.$number")" != 0 ]; then
    base_history=lost
    flag="$flag  <- could not read its base's history, so no mark holds"
    problem="could not read its base's history"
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
      *)
        flag="$flag  <- git failed comparing its old base"
        problem="git failed comparing its old base"
        ;;
    esac
  fi

  # Every commit the marks name, compared with the head at the same time.
  # Each item becomes kind:verdict:<full SHA>, with none when it can't be
  # found, and each comparison's exit code goes to a file.
  resolved=""
  for item in $marks; do
    full=""
    case "$item" in unparsed:*) ;; *) resolve_sha "${item##*:}" ;; esac
    resolved="$resolved ${item%:*}:$full"
    [ -n "$full" ] && [ ! -f "$tmp/same.$number.$full" ] || continue
    : >"$tmp/same.$number.$full"
    { rc=0; sd_same_diff "$base_ref" "$full" "$head" "$base_history" || rc=$?; echo "$rc" >"$tmp/same.$number.$full"; } &
  done
  marked=$(cat "$tmp/marker.$number")
  full=""
  [ -z "$marked" ] || resolve_sha "$marked"
  marked=$full
  if [ -n "$marked" ]; then
    { rc=0; sd_same_history "$base_ref" "$marked" "$head" "$base_history" || rc=$?; echo "$rc" >"$tmp/curated.$number"; } &
  fi
  wait

  agent=0 jordan=0 curated=0 reviewed=0 unparsed=0 last="" verdict_now=""
  for item in $resolved; do
    kind=${item%%:*}
    rest=${item#*:}
    verdict=${rest%%:*}
    full=${rest#*:}
    case "$kind" in
      unparsed) unparsed=$((unparsed + 1)); continue ;;
      review) reviewed=1 verdict_now=$verdict ;;
      lead) verdict_now=$verdict ;;
    esac
    [ -n "$full" ] || continue
    rc=$(cat "$tmp/same.$number.$full")
    if [ "$rc" = 2 ]; then
      flag="$flag  <- git failed comparing ${full:0:7}"
      problem="git failed comparing ${full:0:7}"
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

  if [ -n "$marked" ]; then
    case "$(cat "$tmp/curated.$number")" in
      0) curated=1 ;;
      2)
        flag="$flag  <- git failed comparing the curated ${marked:0:7}"
        problem="git failed comparing the curated ${marked:0:7}"
        ;;
    esac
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
  if [ "$json" = 1 ]; then
    review=none
    if [ "$agent" = 1 ]; then review=approved
    else case "$last" in review:*) review=${last#review:} ;; esac; fi
    printf '%s\x1f' "$number" "$state" "$checks" "$(mark "$agent")" "$(mark "$jordan")" "$(mark "$curated")" \
      "$behind" "$asks" "$next" "$head" "$base" "$review" "$problem"
    # tr, since bash 3.2 takes seconds to replace text in a long history.
    printf '%s' "$base_history" | tr '\n' '\036'
    echo
    return
  fi
  printf '%-6s %-6s %-8s %-6s %-6s %-7s %-6s %-4s %-14s %s%s\n' "#$number" "$state" "$checks" \
    "$(mark "$agent")" "$(mark "$jordan")" "$(mark "$curated")" "$behind" "$asks" "$next" "$title" "$flag"
}

each_row show_pr "$tmp/rows"
print_rows look_up "$tmp/open"
if [ "$json" = 1 ]; then
  print_rows show_pr "$tmp/rows" >"$tmp/json"
  [ "$row_failed" = 0 ] || exit 1
  jq -cRn '[inputs | split("\u001f") | {
    number: (.[0] | tonumber), state: .[1], checks: .[2], agent: (.[3] == "yes"), jordan: (.[4] == "yes"),
    curated: (.[5] == "yes"), behind: (.[6] | tonumber? // null), asks: (.[7] | tonumber), next: .[8],
    head: .[9], base: .[10], review: (.[11] | gsub("_"; "-")), problem: (.[12] | if . == "" then null else . end), baseHistory: (.[13] | gsub("\u001e"; "\n"))
  }]' "$tmp/json"
  exit 0
fi

printf '%-6s %-6s %-8s %-6s %-6s %-7s %-6s %-4s %-14s %s\n' PR STATE CHECKS AGENT JORDAN CURATED BEHIND ASK NEXT TITLE
print_rows show_pr "$tmp/rows"
[ "$row_failed" = 0 ] || exit 1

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
