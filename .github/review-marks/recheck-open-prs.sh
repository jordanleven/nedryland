#!/usr/bin/env bash
# After a push to a base branch, re-run Reviews Complete on the open pull
# requests into it, so none stays green while it's behind.
#
# Reviews Complete reads everything fresh from the API, so re-running a
# pull request's newest finished run rechecks it at the current state. It
# has to be the newest, even one that skipped the job: GitHub reads a
# required check only from the workflow's newest run for the commit, and a
# re-run always runs the job. Runs that never started (startup_failure)
# are passed over, since GitHub refuses to re-run them (HTTP 403).
#
# The latest result is that of the run that started last, since a re-run
# keeps its old place in the list. Runs that skipped the job hold no
# result, so a pull request with no others is left alone. Where the check
# is required, only the newest run's own result counts, as it does for
# GitHub, and one that skipped the job is re-run.
#
# A run still going can't be re-run, and may skip the job, or pass having
# read the base before this push. So wait for it, up to RECHECK_WAIT
# seconds in all, then go by the runs that have finished. Where the check
# is required and the newest run is the one still going, no other can
# stand in for it, so that's an error.
#
# A pull request whose latest result is a failure is left alone: a push to
# the base only puts it further behind, so it would fail again, for
# another billed minute. That goes for a run that failed on an API error too: the pull
# request now needs a rebase, which rechecks it. A forced push can move
# the base back, so it rechecks them all.
#
# Environment:
#   REPO           owner/name (required)
#   BASE_BRANCH    the branch that was pushed (required)
#   WORKFLOW_REF   the caller's github.workflow_ref, e.g.
#                  owner/repo/.github/workflows/review-marks.yml@refs/heads/master
#   REQUIRED       true if the repo may require the check (default: false)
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

# The state of one head's runs, in $run: how many are still going, whether
# the newest is, the newest finished one's id and conclusion, and the
# conclusion of the last started one that ran the job. "-" means none.
read_runs() { # <sha>
  # shellcheck disable=SC2016 # jq variables, not shell
  run=$(gh api "repos/$REPO/actions/workflows/$workflow_file/runs?event=pull_request_target&head_sha=$1&per_page=100" \
    --jq '[.workflow_runs[] | select(.conclusion != "startup_failure")] as $runs
      | [$runs[] | select(.status == "completed")] as $done
      | ($done | max_by(.id)) as $newest
      | ([$done[] | select(.conclusion != "skipped")] | sort_by([.run_started_at, .id]) | last) as $result
      | "\($runs | length - ($done | length)) \(($runs | max_by(.id) | .status // "completed") != "completed") \($newest.id // "-") \($newest.conclusion // "-") \($result.conclusion // "-")"')
}

while read -r number sha; do
  [ -n "$number" ] || continue
  while :; do
    if ! read_runs "$sha"; then
      warn "Could not list the $workflow_file runs for #$number"
      continue 2
    fi
    read -r going newest_going id newest conclusion <<<"$run"
    if [ "$going" = 0 ] || [ "$waited" -ge "$wait_max" ]; then
      break
    fi
    # Only the newest counts, so don't spend the wait on older ones.
    if [ "${REQUIRED:-false}" = true ] && ! $newest_going; then
      break
    fi
    sleep "$poll"
    waited=$((waited + poll))
  done
  if [ "${REQUIRED:-false}" = true ]; then
    if $newest_going; then
      warn "#$number: its newest run is still going and may have read the old base; re-run it once it's done"
      continue
    fi
    conclusion=$newest
  fi
  if [ "$going" != 0 ] && [ "${REQUIRED:-false}" != true ]; then
    echo "#$number: a run is still going after the wait; going by the finished ones."
  fi
  if [ "$conclusion" = - ]; then
    echo "#$number: no finished Reviews Complete run on ${sha:0:7} yet."
    continue
  fi
  if [ "$conclusion" = failure ] && [ "${FORCED:-false}" != true ]; then
    echo "#$number: Reviews Complete already failed, and this push can't fix that."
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
