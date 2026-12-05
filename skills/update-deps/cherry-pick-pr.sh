#!/usr/bin/env bash
set -euo pipefail

if [ $# -ne 1 ]; then
  echo "Usage: $0 <headRefName>" >&2
  exit 1
fi

head_ref=$1

# Fetch the branch's tip into FETCH_HEAD and pick that, so this works in a
# single-branch clone, whose fetch refspec has no origin/<head_ref>.
git fetch origin "refs/heads/${head_ref}"
git cherry-pick FETCH_HEAD

echo "Cherry-picked ${head_ref} from origin."
