#!/usr/bin/env bash
set -euo pipefail

branch=$(git symbolic-ref --short HEAD)

if ! git rev-parse --abbrev-ref --symbolic-full-name '@{u}' >/dev/null 2>&1; then
  if [ $# -ne 0 ]; then
    echo "Usage: $0 (the branch has no upstream, so pass no SHA)" >&2
    exit 1
  fi
  remote=$(git config --get remote.pushDefault || echo origin)
  git push -u "$remote" HEAD
  exit 0
fi

if [ $# -ne 1 ] || [ -z "$1" ]; then
  echo "Usage: $0 <expected-remote-sha> (the SHA lease.sh printed before the rebase)" >&2
  exit 1
fi

expected_sha=$1
remote=$(git config --get "branch.${branch}.remote")
upstream_branch=$(git config --get "branch.${branch}.merge")
upstream_branch=${upstream_branch#refs/heads/}

git push "$remote" "HEAD:refs/heads/${upstream_branch}" \
  --force-with-lease="refs/heads/${upstream_branch}:${expected_sha}"
