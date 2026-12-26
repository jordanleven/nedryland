#!/usr/bin/env bash
# After a push to a base branch, re-run Reviews Complete on the open pull
# requests into it, so none stays green while it's behind.
#
# Reviews Complete reads everything fresh from the API, so re-running a
# pull request's latest finished run rechecks it at the current state. The
# latest is the one that started last, since a re-run keeps its old place
# in the list. Runs that skipped the job (their event couldn't change the
# marks) are passed over: they hold no result. So are runs that never
# started (startup_failure), which GitHub refuses to re-run (HTTP 403).
#
# A run still going can't be re-run, and may skip the job, or pass having
# read the base before this push. So wait for it, up to RECHECK_WAIT
# seconds in all, then go by the runs that have finished.
#
# A pull request whose latest run failed is left alone: a push to the base
# only puts it further behind, so it would fail again, for another billed
# minute. That goes for a run that failed on an API error too: the pull
# request now needs a rebase, which rechecks it. A forced push can move
# the base back, so it rechecks them all.
#
# Environment:
#   REPO           owner/name (required)
#   BASE_BRANCH    the branch that was pushed (required)
#   WORKFLOW_REF   the caller's github.workflow_ref, e.g.
#                  owner/repo/.github/workflows/review-marks.yml@refs/heads/master
#   FORCED         true if the push was forced (default: false)
#   RECHECK_WAIT   seconds to wait, in all, for runs still going (default: 90)
#   RECHECK_POLL   seconds between those checks (default: 5)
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

waited=0
wait_max=${RECHECK_WAIT:-90}
poll=${RECHECK_POLL:-5}

# The state of one head's runs, in $run: how many are still going, then the
# id and conclusion of the latest finished one that ran the job, if any.
read_runs() { # <sha>
  # shellcheck disable=SC2016 # jq variables, not shell
  run=$(gh api "repos/$REPO/actions/workflows/$workflow_file/runs?event=pull_request_target&head_sha=$1&per_page=100" \
    --jq '([.workflow_runs[] | select(.status != "completed")] | length) as $going
      | [.workflow_runs[] | select(.status == "completed" and .conclusion != "skipped" and .conclusion != "startup_failure")]
      | sort_by([.run_started_at, .id]) | last
      | "\($going) \(.id // "") \(.conclusion // "")"')
}

while read -r number sha; do
  [ -n "$number" ] || continue
  while :; do
    if ! read_runs "$sha"; then
      warn "Could not list the $workflow_file runs for #$number"
      continue 2
    fi
    read -r going id conclusion <<<"$run"
    if [ "$going" = 0 ] || [ "$waited" -ge "$wait_max" ]; then
      break
    fi
    sleep "$poll"
    waited=$((waited + poll))
  done
  if [ "$going" != 0 ]; then
    echo "#$number: a run is still going after the wait; going by the finished ones."
  fi
  if [ -z "$id" ]; then
    echo "#$number: no finished Reviews Complete run on ${sha:0:7} yet."
    continue
  fi
  if [ "$conclusion" = failure ] && [ "${FORCED:-false}" != true ]; then
    echo "#$number: run $id already failed, and this push can't fix that."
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
