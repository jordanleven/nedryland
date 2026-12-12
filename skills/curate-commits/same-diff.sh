#!/usr/bin/env bash
# Does an approval given on one commit still hold for another?
#
# Usage (from inside the repo, with every commit named already fetched):
#   same-diff.sh <base> <approved> <head>
#   same-diff.sh --history <base> <curated> <head>
#
# Exit status: 0 when it holds, 1 when it doesn't or can't be compared,
# 2 on a usage error. It prints nothing on success.
#
# Same diff (the default). An approval on <approved> counts for <head>
# when the change each makes against <base> is the same: the diff from
# `git merge-base <base> <commit>` to the commit. The fast path is the same
# tree, but only when both commits also have the same merge base: the same
# tree on a moved base can hide a change (undoing what the base added, for
# one). Otherwise the diffs are compared as text: `git diff -U3
# --full-index --binary`, with the `index` lines (which name the base's
# blobs) and the @@ line numbers stripped, then hashed with each file's
# status and modes and the new blob of each binary file. Whitespace and
# context count, so re-indenting a line or moving it breaks the match, and
# so can a change on <base> within three lines of the PR's hunks; a rebase
# that touches neither keeps it. `git patch-id` isn't used: it ignores
# whitespace and where in a file a hunk sits. An empty change, a missing
# commit, no merge base or a git call that times out never matches, so the
# rule errs on the side of asking again.
#
# Every git call is limited to SD_TIMEOUT seconds (default 120) when a
# `timeout` command exists; set SD_TIMEOUT to empty to turn that off.
#
# Same history (--history). The curated mark on <curated> counts for
# <head> when they are the same commit, or when <head> replays the same
# commits on a newer <base>: the same number of commits, with no merges,
# each with the same message and the same change (as above) as its
# counterpart. That's a plain rebase of curated history; anything that
# reshapes the history needs curating again.
#
# Source this file to use sd_same_diff and sd_same_history as functions:
# the review-marks workflow and tech-lead's pr-status.sh both do.

# Fixed diff settings, whatever the user's config says.
# Each call is time-limited, since a blobless clone may fetch blobs lazily.
sd_git() {
  if [ -n "${SD_TIMEOUT-120}" ] && command -v timeout >/dev/null 2>&1; then
    timeout "${SD_TIMEOUT-120}" git -c core.quotePath=true -c diff.noprefix=false \
      -c diff.mnemonicPrefix=false -c diff.renames=false -c diff.external= "$@"
  else
    git -c core.quotePath=true -c diff.noprefix=false -c diff.mnemonicPrefix=false \
      -c diff.renames=false -c diff.external= "$@"
  fi
}

sd_commit() {
  sd_git rev-parse --verify -q "$1^{commit}"
}

# The change from <from> to <to>, as one hash. Fails when there's no change.
sd_change_id() {
  local from=$1 to=$2 text raw bins path blob
  raw=$(set -o pipefail; sd_git diff --raw --no-renames --no-abbrev "$from" "$to" |
    sed -E 's/^(:[0-7]+ [0-7]+) [0-9a-f]+ [0-9a-f]+ /\1 /') || return 1
  [ -n "$raw" ] || return 1
  # The diff's text, whitespace and all, without what depends on the base:
  # the index line's blob names and the hunk headers' line numbers (and
  # the function name after them, taken from the old file).
  text=$(set -o pipefail; sd_git diff -U3 --full-index --binary --no-renames --no-ext-diff --no-textconv --no-color \
    "$from" "$to" |
    sed -E -e '/^index [0-9a-f]+\.\.[0-9a-f]+( [0-7]+)?$/d' \
      -e 's/^@@ -[0-9]+(,[0-9]+)? \+[0-9]+(,[0-9]+)? @@.*$/@@/' |
    sd_git hash-object --stdin) || return 1
  bins=""
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    blob=$(sd_git rev-parse -q --verify "$to:$path") || blob=deleted
    bins="$bins$path $blob"$'\n'
  done < <(sd_git diff --numstat --no-renames "$from" "$to" | awk -F '\t' '$1 == "-" && $2 == "-" { print $3 }')
  printf 'diff %s\n%s\n%s' "$text" "$raw" "$bins" | sd_git hash-object --stdin
}

sd_same_diff() {
  local base=$1 approved head mb_a mb_h a b
  approved=$(sd_commit "$2") || return 1
  head=$(sd_commit "$3") || return 1
  [ "$approved" = "$head" ] && return 0
  mb_a=$(sd_git merge-base "$base" "$approved") || return 1
  mb_h=$(sd_git merge-base "$base" "$head") || return 1
  # Same tree counts only from the same starting point.
  if [ "$mb_a" = "$mb_h" ] &&
    [ "$(sd_git rev-parse "$approved^{tree}")" = "$(sd_git rev-parse "$head^{tree}")" ]; then
    return 0
  fi
  a=$(sd_change_id "$mb_a" "$approved") || return 1
  b=$(sd_change_id "$mb_h" "$head") || return 1
  [ -n "$a" ] && [ "$a" = "$b" ]
}

# The commits a branch adds on top of <base>, oldest first, one per line.
# Fails on a merge commit or an empty range.
sd_branch_commits() {
  local base=$1 commit=$2 mb list
  mb=$(sd_git merge-base "$base" "$commit") || return 1
  list=$(sd_git rev-list --reverse --parents "$mb..$commit") || return 1
  [ -n "$list" ] || return 1
  # A line with three or more SHAs is a merge.
  if printf '%s\n' "$list" | awk 'NF > 2 { found = 1 } END { exit !found }'; then
    return 1
  fi
  printf '%s\n' "$list" | awk '{ print $1 }'
}

sd_same_history() {
  local base=$1 curated head c_list h_list c h i n
  curated=$(sd_commit "$2") || return 1
  head=$(sd_commit "$3") || return 1
  [ "$curated" = "$head" ] && return 0
  c_list=$(sd_branch_commits "$base" "$curated") || return 1
  h_list=$(sd_branch_commits "$base" "$head") || return 1
  n=$(printf '%s\n' "$c_list" | wc -l | tr -d ' ')
  [ "$n" = "$(printf '%s\n' "$h_list" | wc -l | tr -d ' ')" ] || return 1
  i=1
  while [ "$i" -le "$n" ]; do
    c=$(printf '%s\n' "$c_list" | sed -n "${i}p")
    h=$(printf '%s\n' "$h_list" | sed -n "${i}p")
    [ "$(sd_git show -s --format=%B "$c")" = "$(sd_git show -s --format=%B "$h")" ] || return 1
    [ "$(sd_change_id "$c^" "$c")" = "$(sd_change_id "$h^" "$h")" ] || return 1
    i=$((i + 1))
  done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -uo pipefail
  mode="diff"
  if [ "${1:-}" = "--history" ]; then
    mode="history"
    shift
  fi
  if [ $# -ne 3 ]; then
    echo "usage: same-diff.sh [--history] <base> <approved-or-curated> <head>" >&2
    exit 2
  fi
  if [ "$mode" = history ]; then
    sd_same_history "$@" || exit 1
  else
    sd_same_diff "$@" || exit 1
  fi
fi
