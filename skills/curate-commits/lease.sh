#!/usr/bin/env bash
set -euo pipefail

# Run before rebasing. Prints, on stdout, the SHA of the push destination to
# pin the push's lease to, or `none` when the remote has no such branch yet.
#
# Usage: lease.sh [--branch <name>]
curate_script=lease.sh
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$script_dir/destination.sh"

curate_parse_branch "$@"
shift "$curate_shift"
[ $# -eq 0 ] || curate_die "Usage: $0 [--branch <name>]"

curate_resolve_dest "$opt_branch"
curate_refuse_default

if [ -z "$dest_sha" ]; then
  echo "No push destination yet. The push will create ${dest_remote}/${dest_branch}." >&2
  echo none
  exit 0
fi

# Fetch into the tracking ref, creating it if this clone never had one, so
# the check below sees what is on the remote now.
git fetch -q "$dest_remote" "+refs/heads/${dest_branch}:${dest_ref}" ||
  curate_die "Could not fetch ${dest_remote}/${dest_branch}. Nothing was recorded"
remote_sha=$(git rev-parse "$dest_ref")

# The branch has the remote's commits if the remote tip is in its history,
# or was at some point: an earlier curation may have rewritten it without
# pushing. That is the check --force-if-includes makes. A detached HEAD
# checks the HEAD reflog.
reflog_ref=HEAD
[ -z "$cur_branch" ] || reflog_ref=refs/heads/${cur_branch}
if ! git merge-base --is-ancestor "$remote_sha" HEAD &&
  ! { git reflog show --format=%H "$reflog_ref" 2>/dev/null || true; } | grep -qxF "$remote_sha"; then
  curate_die "${dest_remote}/${dest_branch} has commits this branch never had. Bring them in first (for example: git rebase ${dest_remote}/${dest_branch}), then run lease.sh again"
fi

printf '%s\n' "$remote_sha"
