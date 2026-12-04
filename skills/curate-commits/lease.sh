#!/usr/bin/env bash
set -euo pipefail

# Run before rebasing. Prints the SHA of the push destination to pin the
# push's lease to, or nothing when the branch has no push destination yet.
curate_script=lease.sh
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$script_dir/destination.sh"

curate_resolve_dest
curate_refuse_default

if [ -z "$dest_ref" ]; then
  echo "No push destination yet. The push will create ${dest_remote}/${dest_branch}." >&2
  exit 0
fi

# Fetch first, so the check below sees what is on the remote now.
git fetch -q "$dest_remote" "+refs/heads/${dest_branch}:${dest_ref}" ||
  curate_die "Could not fetch ${dest_remote}/${dest_branch}. Nothing was recorded"

if ! git merge-base --is-ancestor "$dest_ref" HEAD; then
  curate_die "${dest_remote}/${dest_branch} has commits this branch lacks. Integrate them before curating"
fi

git rev-parse "$dest_ref"
