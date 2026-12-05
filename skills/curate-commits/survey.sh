#!/usr/bin/env bash
set -euo pipefail

# Usage: survey.sh [<base>]
#
# Lists the branch's commits and changed files relative to its base. With
# a base (the PR's base, e.g. origin/main or origin/release), that is used
# as is. Otherwise the base is detected: origin/HEAD first, then main,
# trunk, mainline, default or master, preferring the origin remote-tracking
# ref over a local branch, since a stale local main would list main's own
# commits as the branch's (and they would then be squashed). The chosen
# value is a ref that actually resolves, so it can be used directly below.
main_branch=""
if [ $# -gt 0 ] && [ -n "$1" ]; then
  if ! git rev-parse -q --verify "${1}^{commit}" >/dev/null 2>&1; then
    echo "'$1' is not a commit. Pass the PR's base, e.g. origin/main." >&2
    exit 1
  fi
  main_branch=$1
fi

if [ -z "$main_branch" ]; then
  head_ref=$(git symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null) || head_ref=
  if [ -n "$head_ref" ] && git rev-parse -q --verify "${head_ref}^{commit}" >/dev/null 2>&1; then
    main_branch=$head_ref
  fi
fi

if [ -z "$main_branch" ]; then
  for name in main trunk mainline default master; do
    for ref in "origin/$name" "$name"; do
      if git rev-parse -q --verify "${ref}^{commit}" >/dev/null 2>&1; then
        main_branch=$ref
        break 2
      fi
    done
  done
fi

if [ -z "$main_branch" ]; then
  echo "Could not find a main branch (tried origin/HEAD, then main, trunk, mainline, default, master on origin and locally). Pass the base as an argument." >&2
  exit 1
fi

echo "Main branch: ${main_branch}"
echo ""
git log "${main_branch}..HEAD" --oneline
echo ""
git diff "${main_branch}...HEAD" --stat
