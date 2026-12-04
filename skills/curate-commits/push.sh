#!/usr/bin/env bash
set -euo pipefail

curate_script=push.sh
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$script_dir/destination.sh"

curate_resolve_dest
curate_refuse_default

if [ -z "$dest_ref" ]; then
  if [ $# -ne 0 ]; then
    curate_die "Usage: $0 (the branch has no push destination yet, so pass no SHA)"
  fi
  # Nothing to overwrite, so no lease. Without --force, git rejects the push
  # if the remote branch exists and has commits this branch lacks.
  git push -u "$dest_remote" "HEAD:refs/heads/${dest_branch}"
  exit 0
fi

if [ $# -ne 1 ] || ! printf '%s' "$1" | grep -Eq '^[0-9a-f]{40}$'; then
  curate_die "Usage: $0 <expected-remote-sha> (the 40-character SHA lease.sh printed before the rebase)"
fi

git push "$dest_remote" "HEAD:refs/heads/${dest_branch}" \
  --force-with-lease="refs/heads/${dest_branch}:$1"
