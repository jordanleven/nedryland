#!/usr/bin/env bash
# Reviews Complete: work out one pull request's review marks, sync its
# labels to them, and pass only when the head is ready to merge.
#
# Run by .github/workflows/review-marks.yml on pull_request_target. It
# never checks out or runs the pull request's code: it reads the pull
# request through the API and fetches commits into a bare repository,
# only to compare them.
#
# Environment:
#   REPO            owner/name (required)
#   PR_NUMBER       the pull request (required)
#   GH_TOKEN        token for gh and the git fetch
#   EVENT_ACTION    the pull_request_target action, e.g. synchronize
#   TRUSTED_USERS   logins whose Status edits and curate comments count,
#                   space or comma separated (default: the repo's owner)
#   EXEMPT_AUTHORS  authors outside the process, e.g. Dependabot; their
#                   pull requests pass untouched (default: dependabot)
#   REMOTE_URL      where to fetch from (default: https://github.com/$REPO)
#   MARKER_WAIT     seconds to wait for a curate comment naming a new head
#                   (default: 60 on synchronize, else 0)
#   MARKER_POLL     seconds between those checks (default: 10)
#   FETCH_TIMEOUT   seconds allowed for each git fetch (default: 90)
#   SD_TIMEOUT      seconds allowed for each other git call (default: 120)
#
# The marks, each for the current head H:
#   agent-reviewed   The last of the `/code-review: <verdict> on <sha>` and
#                    `lead: fixes checked on <sha>` lines that holds for H
#                    is `approved` or a fix check, and some /code-review
#                    verdict exists.
#   jordan-reviewed  A `Jordan: OK on <sha> (Orca item <n>)` line holds
#                    for H.
#   curated          The newest curate-commits marker comment names a
#                    commit whose history H keeps (same commits, rebased).
# A line "holds" for H under the same-diff rule in
# skills/curate-commits/same-diff.sh: same tree, or the same change
# against the base. When the base was rewritten or replaced, the line's
# commit is measured from the base it was built on, which GitHub's record
# of the base names; if that can't be read, no mark holds. Lines are
# read by skills/tech-lead/status-lines.jq (under `## Status`, outside code
# fences and HTML comments), and count only in a body last edited (or
# written) by a trusted user.
#
# Open questions: each unticked `- [ ] <question>` box under the body's
# `## Needs your call` section (read by status-lines.jq too, by the same
# rules) is a question Jordan hasn't answered. A missing section, or one
# that says `None.`, has none. They count whoever last edited the body:
# a box can only hold the check back.
#
# Reviews Complete passes only when all three marks hold, no question is
# open and H is 0 commits behind the base. Exit status: 0 pass, 1
# incomplete, 2 error.
# Any API or git error fails the check, and the job tries to remove the
# mark labels so none is left vouching for a head it couldn't check.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=/dev/null # skills/curate-commits/same-diff.sh
. "${SAME_DIFF_LIB:-$here/../../skills/curate-commits/same-diff.sh}"
status_lib=${STATUS_LIB:-$here/../../skills/tech-lead}

: "${REPO:?REPO is required}" "${PR_NUMBER:?PR_NUMBER is required}"
owner=${REPO%%/*}
name=${REPO#*/}
event_action=${EVENT_ACTION:-}
trusted=$(printf '%s' "${TRUSTED_USERS:-$owner}" | tr ',' ' ' | tr '[:upper:]' '[:lower:]')
exempt=$(printf '%s' "${EXEMPT_AUTHORS:-dependabot}" | tr ',' ' ' | tr '[:upper:]' '[:lower:]')
remote_url=${REMOTE_URL:-https://github.com/$REPO.git}
if [ "$event_action" = synchronize ]; then
  marker_wait=${MARKER_WAIT:-60}
else
  marker_wait=${MARKER_WAIT:-0}
fi
marker_poll=${MARKER_POLL:-10}
mark_labels="agent-reviewed jordan-reviewed curated"

summary() {
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    printf '%s\n' "$*" >>"$GITHUB_STEP_SUMMARY"
  fi
}

# Text from the body, with every ASCII punctuation mark backslash-escaped,
# so it shows in the summary as written: no links, images or HTML.
md_literal() {
  printf '%s' "$1" | sed 's/[[:punct:]]/\\&/g'
}

current_labels=""
labels_read=false

# Fail closed: remove whichever mark labels we know are on, then exit 2.
die() {
  echo "::error::$*"
  summary "**Reviews Complete failed closed:** $*"
  if $labels_read; then
    for label in $mark_labels; do
      if has_label "$label"; then
        gh api -X DELETE "repos/$REPO/issues/$PR_NUMBER/labels/$label" --silent 2>/dev/null || true
      fi
    done
  fi
  exit 2
}

# Matched in bash: `grep -q` can exit before printf is done, and pipefail
# then reads the match as a miss.
has_label() {
  case $'\n'"$current_labels"$'\n' in
    *$'\n'"$1"$'\n'*) return 0 ;;
  esac
  return 1
}

in_list() { # <login> <list>
  local login item
  login=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  login=${login%\[bot\]}
  for item in $2; do
    [ "${item%\[bot\]}" = "$login" ] && return 0
  done
  return 1
}

# --- The pull request ------------------------------------------------------

# shellcheck disable=SC2016 # GraphQL variables, not shell
pr_query='query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      state isDraft body headRefOid baseRefName
      author { login } editor { login }
      headRepository { nameWithOwner }
      labels(first: 100) { nodes { name } }
    }
  }
}'
pr_json=$(gh api graphql -f query="$pr_query" -f owner="$owner" -f name="$name" -F number="$PR_NUMBER") ||
  die "Could not read pull request #$PR_NUMBER"
pr=$(printf '%s' "$pr_json" | jq -e '.data.repository.pullRequest') ||
  die "The API returned no pull request #$PR_NUMBER"

field() { printf '%s' "$pr" | jq -r "$1"; }
state=$(field '.state')
head=$(field '.headRefOid')
base_branch=$(field '.baseRefName')
author=$(field '.author.login // ""')
editor=$(field '.editor.login // ""')
head_repo=$(field '.headRepository.nameWithOwner // ""')
current_labels=$(field '.labels.nodes[].name')
labels_read=true
[ -n "$head" ] && [ "$head" != null ] || die "The API returned no head SHA"
[ -n "$base_branch" ] && [ "$base_branch" != null ] || die "The API returned no base branch"

if [ "$state" != OPEN ]; then
  echo "#$PR_NUMBER is ${state}; nothing to check."
  exit 0
fi

if in_list "$author" "$exempt"; then
  echo "#$PR_NUMBER is by $author, which is outside the review process; passing."
  summary "#$PR_NUMBER is by \`$author\`, outside the review process."
  exit 0
fi

# --- Status lines ------------------------------------------------------------

body_by=${editor:-$author}
body_trusted=false
if in_list "$body_by" "$trusted"; then
  body_trusted=true
else
  echo "::warning::The body was last edited by ${body_by:-an unknown user}, who isn't trusted, so its Status lines don't count."
fi
if [ "$(printf '%s' "$head_repo" | tr '[:upper:]' '[:lower:]')" != "$(printf '%s' "$REPO" | tr '[:upper:]' '[:lower:]')" ]; then
  body_trusted=false
  echo "::warning::The head is in ${head_repo:-a deleted repository}, not $REPO; fork pull requests aren't covered by the review process."
fi

# One TSV line per mark line, in order: kind, verdict, sha. The parser is
# shared with tech-lead's pr-status.sh.
status_lines=""
if $body_trusted; then
  status_lines=$(printf '%s' "$pr" | jq -r -L "$status_lib" \
    'include "status-lines"; .body | status_marks[] | select(.[0] != "unparsed") | @tsv') ||
    die "Could not parse the pull request body"
fi

# Unticked boxes under `## Needs your call`, one question per line.
questions=$(printf '%s' "$pr" | jq -r -L "$status_lib" \
  'include "status-lines"; .body | open_questions[] | gsub("[\r\n]"; " ")') ||
  die "Could not parse the Needs your call section"
open_count=0
[ -z "$questions" ] || open_count=$(printf '%s\n' "$questions" | wc -l | tr -d ' ')

# --- Commits -----------------------------------------------------------------

work=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/review-marks.XXXXXX")
trap 'rm -rf "$work"' EXIT
export GIT_DIR="$work/repo.git"
git init -q --bare "$GIT_DIR"
git config remote.origin.url "$remote_url"
git config remote.origin.promisor true
git config remote.origin.partialclonefilter blob:none
if [ -n "${GH_TOKEN:-}" ] && [ "${remote_url#https://}" != "$remote_url" ]; then
  git config http.extraheader "AUTHORIZATION: basic $(printf 'x-access-token:%s' "$GH_TOKEN" | base64 | tr -d '\n')"
fi
# Each fetch gets its own time limit, and a stalled transfer gives up
# early, so one slow fetch can't eat the job's timeout.
export GIT_HTTP_LOW_SPEED_LIMIT=1000 GIT_HTTP_LOW_SPEED_TIME=30
fetch() {
  if command -v timeout >/dev/null 2>&1; then
    timeout "${FETCH_TIMEOUT:-90}" git fetch -q --no-tags --filter=blob:none origin "$@"
  else
    git fetch -q --no-tags --filter=blob:none origin "$@"
  fi
}
base_ref=refs/remotes/origin/base
fetch "+refs/heads/$base_branch:$base_ref" "+$head:refs/review/head" ||
  die "Could not fetch $base_branch and the head $head"

# What the base was before it was rewritten or replaced, if it was.
base_history=$(sd_base_history "$REPO" "$PR_NUMBER" fetch) ||
  die "Could not read the history of #$PR_NUMBER's base"
base_note=""
if sd_history_lost "$base_history"; then
  base_note="An old commit of this pull request's base can't be read, so no mark can hold. Open a new pull request for the branch."
else
  rc=0
  sd_needs_restack "$base_ref" "$head" "$base_history" || rc=$?
  case "$rc" in
    0) base_note="The head holds commits its base once had and has dropped, so no mark can hold. Rebase only this pull request's own commits onto $base_branch, and marks for the same change hold again. To keep the dropped commits in it, give them new SHAs (git rebase --force-rebase) and have it reviewed again." ;;
    1) ;;
    *) die "git failed comparing the head with its old base" ;;
  esac
fi

# Resolve a Status SHA (7 to 40 hex) to a fetched commit in $full, or
# leave $full empty when it can't be checked. API errors other than "no
# such commit" fail closed. Sets a global rather than printing, so die()
# runs in this shell, not a subshell.
resolved=""
full=""
resolve_sha() {
  local short=$1 err line answer
  full=""
  while IFS=' ' read -r line answer; do
    if [ "$line" = "$short" ]; then
      [ "$answer" = - ] || full=$answer
      return 0
    fi
  done <<<"$resolved"
  full=$(git rev-parse -q --verify "$short^{commit}" 2>/dev/null) || full=""
  if [ -z "$full" ]; then
    if ! full=$(gh api "repos/$REPO/commits/$short" --jq .sha 2>"$work/err"); then
      err=$(cat "$work/err")
      case "$err" in
        *"HTTP 404"* | *"HTTP 422"*) full="" ;;
        *) die "Could not look up commit $short: $err" ;;
      esac
    fi
    if [ -n "$full" ] && ! fetch "+$full:refs/review/m/$full" 2>/dev/null; then
      echo "::warning::Could not fetch $full; its marks don't count."
      full=""
    fi
    [ -n "$full" ] || echo "::warning::Commit $short isn't in $REPO; its marks don't count."
  fi
  resolved="$resolved$short ${full:--}"$'\n'
}

# Cache same-diff answers per SHA: many lines name the same commit.
diff_cache=""
holds_for_head() {
  local full=$1 line answer
  while IFS=' ' read -r line answer; do
    if [ "$line" = "$full" ]; then
      [ "$answer" = yes ]
      return
    fi
  done <<<"$diff_cache"
  # 2 means git failed (or timed out), not "different": fail closed.
  local rc=0
  sd_same_diff "$base_ref" "$full" "$head" "$base_history" || rc=$?
  case "$rc" in
    0) answer=yes ;;
    1) answer=no ;;
    *) die "git failed comparing $full with the head" ;;
  esac
  diff_cache="$diff_cache$full $answer"$'\n'
  [ "$answer" = yes ]
}

agent=false
agent_note="no /code-review verdict in Status"
jordan=false
jordan_note="no Jordan: OK line for this diff"
reviewed_ever=false
last_review=""
while IFS=$'\t' read -r kind verdict sha; do
  [ -n "$kind" ] || continue
  [ "$kind" = review ] && reviewed_ever=true
  resolve_sha "$sha"
  [ -n "$full" ] || continue
  holds_for_head "$full" || continue
  case "$kind" in
    review | lead) last_review="$kind $verdict ${full:0:7}" ;;
    jordan)
      jordan=true
      jordan_note="Jordan: OK on ${full:0:7}"
      ;;
  esac
done <<<"$status_lines"
if $reviewed_ever; then
  case "$last_review" in
    "review approved "* | "lead checked "*)
      agent=true
      agent_note=${last_review#* }
      ;;
    "") agent_note="no approval holds for this diff" ;;
    *) agent_note="last line for this diff: ${last_review#review }" ;;
  esac
fi

# The SHA the newest trusted curate-commits marker comment names, in
# $marked (empty for none).
marked=""
read_marker() {
  local pages
  pages=$(gh api --paginate "repos/$REPO/issues/$PR_NUMBER/comments?per_page=100") ||
    die "Could not read the comments on #$PR_NUMBER"
  marked=$(printf '%s' "$pages" | jq -rs --arg trusted "$trusted" '
    ($trusted | split(" ") | map(select(. != "") | sub("\\[bot\\]$"; ""))) as $t
    | [add // [] | .[]
       | select((.user.login | ascii_downcase | sub("\\[bot\\]$"; "")) as $u | $t | index($u))
       | select(.body | test("^<!-- curate-commits -->\r?\nCurated for main at [0-9a-f]{40}\\.\\s*$"))]
    | sort_by(.created_at) | last // empty
    | .body | capture("Curated for main at (?<sha>[0-9a-f]{40})") | .sha') ||
    die "Could not parse the comments on #$PR_NUMBER"
}

curated=false
curated_note="no curate-commits marker"
waited=0
while :; do
  read_marker
  if [ -n "$marked" ]; then
    resolve_sha "$marked"
    if [ -n "$full" ]; then
      rc=0
      sd_same_history "$base_ref" "$full" "$head" "$base_history" || rc=$?
      case "$rc" in
        0)
          curated=true
          curated_note="marker on ${full:0:7}"
          break
          ;;
        1) ;;
        *) die "git failed comparing the curated $full with the head" ;;
      esac
    fi
    curated_note="marker on ${marked:0:7}, not this history"
  fi
  # A curate push fires synchronize before mark-curated.sh comments, so
  # wait a little for the comment to catch up, as Drop Curated Label did.
  if ! has_label curated || [ "$waited" -ge "$marker_wait" ]; then
    break
  fi
  sleep "$marker_poll"
  waited=$((waited + marker_poll))
done

behind=$(sd_git rev-list --count "$head..$base_ref") || die "Could not count commits behind $base_branch"

# --- Labels ------------------------------------------------------------------

sync_label() { # <label> <true|false>
  if $2 && ! has_label "$1"; then
    gh api -X POST "repos/$REPO/issues/$PR_NUMBER/labels" -f "labels[]=$1" --silent ||
      die "Could not add the $1 label"
    current_labels="$current_labels"$'\n'"$1"
    echo "Added $1."
  elif ! $2 && has_label "$1"; then
    gh api -X DELETE "repos/$REPO/issues/$PR_NUMBER/labels/$1" --silent ||
      die "Could not remove the $1 label"
    current_labels=$(printf '%s\n' "$current_labels" | grep -vx "$1" || true)
    echo "Removed $1."
  fi
}
sync_label agent-reviewed "$agent"
sync_label jordan-reviewed "$jordan"
sync_label curated "$curated"

# --- Result ------------------------------------------------------------------

mark() { if $1; then printf 'yes'; else printf 'no'; fi; }
report="#$PR_NUMBER at ${head:0:7}
  agent-reviewed:  $(mark "$agent") ($agent_note)
  jordan-reviewed: $(mark "$jordan") ($jordan_note)
  curated:         $(mark "$curated") ($curated_note)
  open questions:  $open_count
  behind $base_branch: $behind"
echo "$report"
summary '```'
summary "$report"
summary '```'
if [ -n "$base_note" ]; then
  echo "::warning::$base_note"
  summary "$(md_literal "$base_note")"
fi

if [ "$open_count" != 0 ]; then
  echo "Needs your call has $open_count open question(s):"
  summary "**Needs your call has $open_count open question(s):**"
  while IFS= read -r question; do
    echo "  - [ ] $question"
    summary "- \\[ \\] $(md_literal "$question")"
  done <<<"$questions"
fi

if $agent && $jordan && $curated && [ "$open_count" = 0 ] && [ "$behind" = 0 ]; then
  echo "Reviews complete."
  exit 0
fi
missing=""
$agent || missing="$missing agent review,"
$jordan || missing="$missing Jordan's OK,"
$curated || missing="$missing curation,"
if [ "$open_count" != 0 ]; then
  names=$(printf '%s\n' "$questions" | awk '{ gsub(/"/, "\\\""); printf "%s\"%s\"", (NR > 1 ? "; " : ""), $0 }')
  missing="$missing Jordan's answer to $open_count open question(s) in Needs your call ($names),"
fi
[ "$behind" = 0 ] || missing="$missing a rebase onto $base_branch,"
echo "::error::Reviews aren't complete. Still needs:${missing%,}."
exit 1
