#!/usr/bin/env bash
set -euo pipefail

curate_script=mark-curated.sh
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$script_dir/destination.sh"
marker='<!-- curate-commits -->'

# Usage: mark-curated.sh [--branch <name>] [<lease-sha>]
#        mark-curated.sh [--branch <name>] --mark-only
usage="Usage: $0 [--branch <name>] [<lease-sha> | --mark-only]"
opt_branch=
mark_only=false
lease=
while [ $# -gt 0 ]; do
  case "$1" in
    --branch)
      [ $# -ge 2 ] && [ -n "$2" ] || curate_die "--branch needs a branch name"
      opt_branch=$2
      shift 2
      ;;
    --mark-only)
      mark_only=true
      shift
      ;;
    *)
      [ -z "$lease" ] || curate_die "$usage"
      lease=$1
      shift
      ;;
  esac
done
! { $mark_only && [ -n "$lease" ]; } || curate_die "$usage"

retry="$0"
[ -z "$opt_branch" ] || retry="$retry --branch $opt_branch"
fail() {
  if $mark_only; then
    curate_die "$1. The PR is not marked as curated. Fix the problem, then run: $retry --mark-only"
  fi
  curate_die "$1. The branch is pushed, but the PR is not marked as curated. Fix the problem, then run: $retry --mark-only"
}

# Check tools and gh auth before pushing, so a problem stops before the
# remote changes.
command -v jq >/dev/null || curate_die "jq is required. Nothing was pushed"
me=$(gh api user --jq .login) || curate_die "Could not read the gh user. Nothing was pushed"
[ -n "$me" ] || curate_die "gh returned an empty user. Nothing was pushed"

curate_resolve_dest "$opt_branch"

if $mark_only; then
  # Recovery after a failed marking: mark the head that is already pushed.
  # curate_resolve_dest read dest_sha from the remote with ls-remote.
  [ -n "$dest_sha" ] ||
    curate_die "${dest_remote}/${dest_branch} does not exist on the remote. Nothing was marked"
  [ "$dest_sha" = "$(git rev-parse HEAD)" ] ||
    curate_die "HEAD is not the tip of ${dest_remote}/${dest_branch}. Nothing was marked"
elif [ -n "$opt_branch" ]; then
  "$script_dir/push.sh" --branch "$opt_branch" ${lease:+"$lease"}
else
  "$script_dir/push.sh" ${lease:+"$lease"}
fi

# Post the marker comment right after the push: a repo Action waits at most
# 60 seconds for it.

# The PR whose head is exactly where the push went: same branch name, and a
# head repo owned by the push remote's owner. A fork's PR from a branch with
# the same name is someone else's.
slug=$(curate_remote_slug "$dest_remote") ||
  fail "Could not read the owner of remote ${dest_remote}"
head_owner=$(printf '%s' "${slug%%/*}" | tr '[:upper:]' '[:lower:]')
prs=$(gh pr list --head "$dest_branch" --state open \
  --json number,headRefName,headRepositoryOwner) ||
  fail "Could not look up the PR for ${dest_branch}"
pr=$(printf '%s' "$prs" | jq -r --arg branch "$dest_branch" --arg owner "$head_owner" \
  '[.[] | select(.headRefName == $branch and ((.headRepositoryOwner.login // "") | ascii_downcase) == $owner)][0].number // empty') ||
  fail "Could not read the PR list for ${dest_branch}"
if [ -z "$pr" ]; then
  echo "No open PR for ${head_owner}:${dest_branch}; pushed but not marked."
  exit 0
fi

head_sha=$(git rev-parse HEAD)
body=$(printf '%s\nCurated for main at %s.' "$marker" "$head_sha")

# Every page of comments, so a marker past the first 100 is still found.
# --paginate prints one JSON array per page; jq -s merges them. Newest first.
pages=$(gh api --paginate "repos/{owner}/{repo}/issues/${pr}/comments?per_page=100") ||
  fail "Could not list comments on PR #${pr}"
ids=$(printf '%s' "$pages" | jq -rs --arg me "$me" --arg marker "$marker" \
  'add // [] | map(select(.user.login == $me and (.body | startswith($marker)))) | sort_by(.created_at) | reverse | .[].id') ||
  fail "Could not read the comments on PR #${pr}"
newest_id=$(printf '%s\n' "$ids" | head -n 1)

if [ -n "$newest_id" ]; then
  gh api -X PATCH "repos/{owner}/{repo}/issues/comments/${newest_id}" -f body="$body" --silent ||
    fail "Could not update the marker comment on PR #${pr}"
else
  gh api -X POST "repos/{owner}/{repo}/issues/${pr}/comments" -f body="$body" --silent ||
    fail "Could not post the marker comment on PR #${pr}"
fi

for old_id in $(printf '%s\n' "$ids" | tail -n +2); do
  gh api -X DELETE "repos/{owner}/{repo}/issues/comments/${old_id}" --silent ||
    fail "Could not delete an older marker comment on PR #${pr}"
done

# Label last, so the label never appears without a matching comment. Create
# the label only when it is missing, so its color and description stay as
# the repo set them.
if ! label_err=$(gh api "repos/{owner}/{repo}/labels/curated" --silent 2>&1); then
  case "$label_err" in
    *"HTTP 404"*)
      gh label create curated --color 0E8A16 --description "Commits curated for main" >/dev/null ||
        fail "Could not create the curated label"
      ;;
    *)
      fail "Could not check for the curated label: ${label_err}"
      ;;
  esac
fi
gh api -X POST "repos/{owner}/{repo}/issues/${pr}/labels" -f 'labels[]=curated' --silent ||
  fail "Could not add the curated label to PR #${pr}"

echo "Marked PR #${pr} as curated at ${head_sha}."
