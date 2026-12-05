#!/usr/bin/env bash
set -euo pipefail

# Detect the main branch (main, trunk, mainline, default, or master), preferring
# a local branch and falling back to its origin remote-tracking ref. The chosen
# value is a ref that actually resolves, so it can be used directly below.
main_branch=""
for name in main trunk mainline default master; do
  for ref in "$name" "origin/$name"; do
    if git rev-parse -q --verify "${ref}^{commit}" >/dev/null 2>&1; then
      main_branch=$ref
      break 2
    fi
  done
done

if [ -z "$main_branch" ]; then
  echo "Could not find a main branch (tried main, trunk, mainline, default, master, locally and on origin)." >&2
  exit 1
fi

echo "Main branch: ${main_branch}"
echo ""
git log "${main_branch}..HEAD" --oneline
echo ""
git diff "${main_branch}...HEAD" --stat
