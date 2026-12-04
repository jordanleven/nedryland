#!/usr/bin/env bash
set -euo pipefail

if [ $# -ne 1 ]; then
  echo "Usage: $0 <expected-remote-sha>" >&2
  exit 1
fi

expected_sha=$1
branch=$(git symbolic-ref --short HEAD)
marker='<!-- curate-commits -->'

fail() {
  echo "mark-curated: $1. The push succeeded, but the PR is not marked as curated." >&2
  exit 1
}

git push --force-with-lease="${branch}:${expected_sha}"

# Post the marker comment right after the push: a repo Action waits at most
# 60 seconds for it.
pr=$(gh pr list --head "$branch" --state open --json number --jq '.[0].number // empty') ||
  fail "Could not look up the PR for ${branch}"
if [ -z "$pr" ]; then
  exit 0
fi

head_sha=$(git rev-parse HEAD)
body=$(printf '%s\nCurated for main at %s.' "$marker" "$head_sha")

me=$(gh api user --jq .login) || fail "Could not read the gh user"
[ -n "$me" ] || fail "gh returned an empty user"

ids=$(gh api "repos/{owner}/{repo}/issues/${pr}/comments" --paginate \
  --jq ".[] | select(.user.login == \"${me}\" and (.body | startswith(\"${marker}\"))) | .id") ||
  fail "Could not list comments on PR #${pr}"
comment_id=$(printf '%s\n' "$ids" | tail -n 1)

if [ -n "$comment_id" ]; then
  gh api -X PATCH "repos/{owner}/{repo}/issues/comments/${comment_id}" -f body="$body" --silent ||
    fail "Could not update the marker comment on PR #${pr}"
else
  gh api -X POST "repos/{owner}/{repo}/issues/${pr}/comments" -f body="$body" --silent ||
    fail "Could not post the marker comment on PR #${pr}"
fi

# Label last, so the label never appears without a matching comment.
label=$(gh api "repos/{owner}/{repo}/labels" --paginate --jq '.[] | select(.name == "curated") | .name') ||
  fail "Could not list the repo's labels"
if [ -z "$label" ]; then
  gh label create curated --color 0E8A16 --description "Commits curated for main" ||
    fail "Could not create the curated label"
fi
gh api -X POST "repos/{owner}/{repo}/issues/${pr}/labels" -f 'labels[]=curated' --silent ||
  fail "Could not add the curated label to PR #${pr}"

echo "Marked PR #${pr} as curated at ${head_sha}."
