#!/usr/bin/env bash
set -euo pipefail

# Usage: push.sh [--branch <name>] [<lease-sha>]
# <lease-sha> is what lease.sh printed before the rebase. Pass nothing, or
# `none`, if lease.sh printed `none`.
curate_script=push.sh
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$script_dir/destination.sh"

curate_parse_branch "$@"
shift "$curate_shift"
[ $# -le 1 ] || curate_die "Usage: $0 [--branch <name>] [<lease-sha>]"
lease=${1:-none}

curate_resolve_dest "$opt_branch"
curate_refuse_default

if [ -z "$dest_sha" ]; then
  [ "$lease" = none ] ||
    curate_die "${dest_remote}/${dest_branch} does not exist on the remote, so pass no SHA. If lease.sh printed one, the branch was deleted since: run lease.sh again"
  # Nothing to overwrite, so no lease, and no --force: git rejects the push
  # if someone creates the branch first. Set an upstream only if HEAD is on
  # a branch that has none, so a triangular setup keeps tracking its base.
  if [ -z "$cur_branch" ] || git rev-parse --abbrev-ref '@{upstream}' >/dev/null 2>&1; then
    git push "$dest_remote" "HEAD:refs/heads/${dest_branch}"
  else
    git push -u "$dest_remote" "HEAD:refs/heads/${dest_branch}"
  fi
  exit 0
fi

[ "$lease" != none ] ||
  curate_die "${dest_remote}/${dest_branch} exists on the remote, so pass the SHA lease.sh printed. If it printed none, the branch was created since: run lease.sh again"
curate_is_sha "$lease" ||
  curate_die "Usage: $0 [--branch <name>] [<lease-sha>]. '${lease}' is not a full SHA"

git push "$dest_remote" "HEAD:refs/heads/${dest_branch}" \
  --force-with-lease="refs/heads/${dest_branch}:${lease}"
