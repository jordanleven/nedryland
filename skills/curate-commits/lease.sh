#!/usr/bin/env bash
set -euo pipefail

# Run before rebasing. Prints the upstream SHA to pin the push's lease to,
# or nothing when the branch has no upstream yet.
if ! git rev-parse --abbrev-ref --symbolic-full-name '@{u}' >/dev/null 2>&1; then
  echo "No upstream yet. The push will create one." >&2
  exit 0
fi

if ! git merge-base --is-ancestor '@{u}' HEAD; then
  echo "The remote has commits this branch lacks. Integrate $(git rev-parse --abbrev-ref '@{u}') before curating." >&2
  exit 1
fi

git rev-parse '@{u}'
