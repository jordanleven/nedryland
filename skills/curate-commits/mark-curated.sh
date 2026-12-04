#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
marker='<!-- curate-commits -->'

fail() {
  echo "mark-curated: $1. The branch is pushed, but the PR is not marked as curated. Fix the problem, then run: $0 --mark-only" >&2
  exit 1
}

# Check gh auth before pushing, so a bad login stops before the remote changes.
me=$(gh api user --jq .login) || { echo "mark-curated: Could not read the gh user. Nothing was pushed." >&2; exit 1; }
if [ -z "$me" ]; then
  echo "mark-curated: gh returned an empty user. Nothing was pushed." >&2
  exit 1
fi

branch=$(git symbolic-ref --short HEAD)

if [ "${1:-}" = "--mark-only" ]; then
  # Recovery after a failed marking: mark the head that is already pushed.
  if [ $# -ne 1 ]; then
    echo "Usage: $0 --mark-only" >&2
    exit 1
  fi
  if ! remote=$(git config --get "branch.${branch}.remote"); then
    echo "mark-curated: ${branch} has no upstream. Nothing was marked." >&2
    exit 1
  fi
  upstream_branch=$(git config --get "branch.${branch}.merge")
  upstream_branch=${upstream_branch#refs/heads/}
  remote_sha=$(git ls-remote "$remote" "refs/heads/${upstream_branch}" | cut -f 1)
  if [ "$remote_sha" != "$(git rev-parse HEAD)" ]; then
    echo "mark-curated: HEAD is not the tip of ${remote}/${upstream_branch}. Nothing was marked." >&2
    exit 1
  fi
else
  "$script_dir/push.sh" "$@"
  upstream_branch=$(git config --get "branch.${branch}.merge")
  upstream_branch=${upstream_branch#refs/heads/}
fi

# Post the marker comment right after the push: a repo Action waits at most
# 60 seconds for it.

pr=$(gh pr list --head "$upstream_branch" --state open --json number,isCrossRepository \
  --jq '[.[] | select(.isCrossRepository | not)][0].number // empty') ||
  fail "Could not look up the PR for ${upstream_branch}"
if [ -z "$pr" ]; then
  echo "No open PR for ${upstream_branch}; pushed but not marked."
  exit 0
fi

head_sha=$(git rev-parse HEAD)
body=$(printf '%s\nCurated for main at %s.' "$marker" "$head_sha")

# Newest first.
ids=$(gh api "repos/{owner}/{repo}/issues/${pr}/comments?per_page=100" \
  --jq "[.[] | select(.user.login == \"${me}\" and (.body | startswith(\"${marker}\")))] | sort_by(.created_at) | reverse | .[].id") ||
  fail "Could not list comments on PR #${pr}"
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

# Label last, so the label never appears without a matching comment.
gh label create curated --force --color 0E8A16 --description "Commits curated for main" >/dev/null ||
  fail "Could not create the curated label"
gh api -X POST "repos/{owner}/{repo}/issues/${pr}/labels" -f 'labels[]=curated' --silent ||
  fail "Could not add the curated label to PR #${pr}"

echo "Marked PR #${pr} as curated at ${head_sha}."
