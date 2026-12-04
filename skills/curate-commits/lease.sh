#!/usr/bin/env bash
set -euo pipefail

# Run before rebasing. Prints the SHA of the push destination to pin the
# push's lease to, or nothing when the remote has no such branch yet.
curate_script=lease.sh
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$script_dir/destination.sh"

curate_resolve_dest
curate_refuse_default

if [ -z "$dest_sha" ]; then
  echo "No push destination yet. The push will create ${dest_remote}/${dest_branch}." >&2
  exit 0
fi

# Fetch into the tracking ref, creating it if this clone never had one, so
# the check below sees what is on the remote now.
git fetch -q "$dest_remote" "+refs/heads/${dest_branch}:${dest_ref}" ||
  curate_die "Could not fetch ${dest_remote}/${dest_branch}. Nothing was recorded"
remote_sha=$(git rev-parse "$dest_ref")

# The branch has the remote's commits if the remote tip is in its history,
# or was at some point: an earlier curation may have rewritten it without
# pushing. That is the check --force-if-includes makes.
if ! git merge-base --is-ancestor "$remote_sha" HEAD &&
  ! { git reflog show --format=%H "refs/heads/${cur_branch}" 2>/dev/null || true; } | grep -qxF "$remote_sha"; then
  curate_die "${dest_remote}/${dest_branch} has commits this branch never had. Bring them in first (for example: git rebase ${dest_remote}/${dest_branch}), then run lease.sh again"
fi

printf '%s\n' "$remote_sha"
