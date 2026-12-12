#!/usr/bin/env bash
# After a push to a base branch, re-run Reviews Complete on every open pull
# request into it, so none stays green while it's behind.
#
# Reviews Complete reads everything fresh from the API, so re-running a
# pull request's latest finished run rechecks it at the current state.
# A run still going can't be re-run; the pull request's next event
# rechecks it.
#
# Environment:
#   REPO           owner/name (required)
#   BASE_BRANCH    the branch that was pushed (required)
#   WORKFLOW_REF   the caller's github.workflow_ref, e.g.
#                  owner/repo/.github/workflows/review-marks.yml@refs/heads/master
#   GH_TOKEN       a token with actions: write and pull-requests: read
#
# An error on one pull request is a warning, and the rest are still
# rechecked; the job then fails (exit 2) so the error isn't missed. An
# error listing the pull requests fails it at once.
set -euo pipefail

: "${REPO:?REPO is required}" "${BASE_BRANCH:?BASE_BRANCH is required}" "${WORKFLOW_REF:?WORKFLOW_REF is required}"
workflow_path=${WORKFLOW_REF%@*}
workflow_file=${workflow_path##*/}

die() {
  echo "::error::$*"
  exit 2
}

prs=$(gh api --paginate "repos/$REPO/pulls?state=open&base=$BASE_BRANCH&per_page=100" \
  --jq '.[] | "\(.number) \(.head.sha)"') || die "Could not list the open pull requests into $BASE_BRANCH"

failures=0
warn() {
  echo "::warning::$*"
  failures=$((failures + 1))
}

while read -r number sha; do
  [ -n "$number" ] || continue
  if ! run=$(gh api "repos/$REPO/actions/workflows/$workflow_file/runs?event=pull_request_target&head_sha=$sha&per_page=1" \
    --jq '.workflow_runs[0] | select(. != null) | "\(.id) \(.status)"'); then
    warn "Could not list the $workflow_file runs for #$number"
    continue
  fi
  if [ -z "$run" ]; then
    echo "#$number: no Reviews Complete run on ${sha:0:7} yet."
    continue
  fi
  id=${run%% *}
  status=${run#* }
  if [ "$status" != completed ]; then
    echo "#$number: run $id is $status, so it can't be re-run; its next event rechecks it."
    continue
  fi
  if ! gh api -X POST "repos/$REPO/actions/runs/$id/rerun" --silent; then
    warn "Could not re-run $id for #$number"
    continue
  fi
  echo "#$number: re-running $id."
done <<<"$prs"

if [ "$failures" -gt 0 ]; then
  echo "::error::$failures pull request(s) couldn't be rechecked; see the warnings above."
  exit 2
fi
