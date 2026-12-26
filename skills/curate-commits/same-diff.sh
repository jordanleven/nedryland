#!/usr/bin/env bash
# Does an approval given on one commit still hold for another?
#
# Usage (from inside the repo, with every commit named already fetched):
#   same-diff.sh [--pr <number>] <base> <approved> <head>
#   same-diff.sh [--pr <number>] --history <base> <curated> <head>
#
# Pass --pr whenever there's a pull request, and always for one that is or
# was stacked on another: it looks up the base's old commits with gh (see
# "A rewritten base" below) and fetches them from origin. --old-base <sha>,
# as often as needed, names them by hand.
#
# Exit status: 0 when it holds; 1 when it doesn't, or a commit is missing,
# or there's no merge base; 2 when git fails (an error or a timeout) or on
# a usage error. The functions return the same codes, so a caller can fail
# closed on 2 instead of reading it as "doesn't hold". It prints nothing
# on success, and says so when an old base can't be read.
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
# commit or no merge base never matches, so the rule errs on the side of
# asking again.
#
# A rewritten base. <base> is the branch as it is now. Once it has been
# force-pushed, or the pull request has moved to another base, the merge
# base of <approved> and <base> falls below the old base's own commits, and
# they'd count as part of the approved change. So <approved> is measured
# from the latest commit it shares with <base>, or with any tip the pull
# request's base had by the time <approved> was pushed: that much was the
# base's, not the pull request's. <head> is measured from <base> alone,
# since that's what merging it would add. So a restack keeps the approval,
# and a commit that falls out of the base into the pull request drops it,
# even when <head> and <approved> are the same commit.
#
# Nothing holds when it can't be told what was approved: when an old tip
# can't be read, since it may have held a commit that now looks approved,
# or when part of <approved> was in the base only later, and has left it.
#
# The old tips and their times come from GitHub's own record
# (sd_base_history), never from the shape of the history or from commit
# dates, which whoever pushes can choose.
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
# the review-marks workflow and tech-lead's pr-status.sh both do. Both
# functions take what sd_base_history prints after <head>.

# Fixed diff settings, whatever the user's config says. Each call is
# time-limited, since a blobless clone may fetch blobs lazily.
sd_git() {
  if [ -n "${SD_TIMEOUT-120}" ] && command -v timeout >/dev/null 2>&1; then
    timeout "${SD_TIMEOUT-120}" git -c core.quotePath=true -c diff.noprefix=false \
      -c diff.mnemonicPrefix=false -c diff.renames=false -c diff.external= "$@"
  else
    git -c core.quotePath=true -c diff.noprefix=false -c diff.mnemonicPrefix=false \
      -c diff.renames=false -c diff.external= "$@"
  fi
}

# Prints the commit's full SHA. 1 when there's no such commit, 2 on error.
sd_commit() {
  local out rc=0
  out=$(sd_git rev-parse --verify -q "$1^{commit}") || rc=$?
  case "$rc" in
    0) printf '%s' "$out" ;;
    1) return 1 ;;
    *) return 2 ;;
  esac
}

# Prints the merge base. 1 when there's none, 2 on error.
sd_merge_base() {
  local out rc=0
  out=$(sd_git merge-base "$1" "$2") || rc=$?
  case "$rc" in
    0) printf '%s' "$out" ;;
    1) return 1 ;;
    *) return 2 ;;
  esac
}

# The change from <from> to <to>, as one hash. 1 when there's no change,
# 2 on error. With SD_CACHE set to a directory, each pair of full SHAs is
# worked out once, for a caller that compares many commits. The hash for a
# pair never changes, so the directory can be kept between runs.
sd_change_id() {
  local cache="" out rc=0 part
  case "${SD_CACHE:-}:$1$2" in
    :* | *:*[!0-9a-f]*) ;;
    *) cache="$SD_CACHE/$1-$2" ;;
  esac
  if [ -n "$cache" ] && [ -s "$cache" ]; then
    cat "$cache"
    return 0
  fi
  out=$(sd_work_out_change_id "$1" "$2") || rc=$?
  [ "$rc" = 0 ] || return "$rc"
  # Moved into place whole, since another comparison may be reading it. A
  # cache that can't be written only costs time.
  if [ -n "$cache" ]; then
    part=$(mktemp "$cache.XXXXXX" 2>/dev/null) && printf '%s' "$out" >"$part" && mv -f "$part" "$cache" || true
  fi
  printf '%s' "$out"
}
sd_work_out_change_id() {
  local from=$1 to=$2 text raw bins path blob added deleted
  raw=$(set -o pipefail; sd_git diff --raw --no-renames --no-abbrev "$from" "$to" |
    sed -E 's/^(:[0-7]+ [0-7]+) [0-9a-f]+ [0-9a-f]+ /\1 /') || return 2
  [ -n "$raw" ] || return 1
  # The diff's text, whitespace and all, without what depends on the base:
  # the index line's blob names and the hunk headers' line numbers (and
  # the function name after them, taken from the old file).
  text=$(set -o pipefail; sd_git diff -U3 --full-index --binary --no-renames --no-ext-diff --no-textconv --no-color \
    "$from" "$to" |
    sed -E -e '/^index [0-9a-f]+\.\.[0-9a-f]+( [0-7]+)?$/d' \
      -e 's/^@@ -[0-9]+(,[0-9]+)? \+[0-9]+(,[0-9]+)? @@.*$/@@/' |
    sd_git hash-object --stdin) || return 2
  # Binary files (numstat "-" "-"), NUL-separated so any path works.
  bins=$(
    set -o pipefail
    sd_git diff --numstat -z --no-renames "$from" "$to" |
      while IFS=$'\t' read -r -d '' added deleted path; do
        [ "$added" = - ] && [ "$deleted" = - ] || continue
        blob=$(sd_git rev-parse -q --verify "$to:$path") || blob=deleted
        printf '%s %s\n' "$path" "$blob"
      done
  ) || return 2
  printf 'diff %s\n%s\n%s' "$text" "$raw" "$bins" | sd_git hash-object --stdin || return 2
}

# The pushes to a branch, oldest first, as a JSON array with .t in seconds.
# Reaches back to <since>, or to the start with 0. 2 on an API error.
sd_pushes() { # <owner/repo> <branch> <since>
  local out
  out=$(gh api -X GET "repos/$1/activity" -f ref="refs/heads/$2" -F per_page=100 </dev/null) || return 2
  # Newest first. One page nearly always reaches back far enough.
  if printf '%s' "$out" | jq -e --argjson since "$3" \
    'length == 100 and all(.timestamp | fromdateiso8601 > $since)' >/dev/null; then
    out=$(gh api --paginate -X GET "repos/$1/activity" -f ref="refs/heads/$2" -F per_page=100 </dev/null) || return 2
  fi
  printf '%s' "$out" | jq -cs 'add // [] | reverse | map(.t = (.timestamp | fromdateiso8601)) | sort_by(.t)' || return 2
}

# The history of a pull request's base, one line each, times in seconds:
#   opened <time>                when the pull request was opened
#   head <time> <sha>            a push to its branch
#   base <time> <sha> <end|mid>  a tip its base had, from <time> on; "end"
#                                when the next tip doesn't build on it
#   lost                         a tip that can't be named or fetched
# Empty when the base was never rewritten or changed, nor the pull request
# closed, so a plain merge base will do. <fetch> is a command that fetches
# the SHA it's given. Needs gh and jq. 2 on an API or git error.
#
# The pull request's timeline says whether there's anything to look up,
# which branches it was based on and when. The repository's activity log
# says what each held.
sd_base_history() { # <owner/repo> <number> <fetch>
  local repo=$1 number=$2 query events info head opened spans ref from to pushes bases="" sha err
  # shellcheck disable=SC2016 # GraphQL variables, not shell
  query='query($owner: String!, $name: String!, $number: Int!, $endCursor: String) {
    repository(owner: $owner, name: $name) {
      pullRequest(number: $number) {
        createdAt baseRefName headRefName
        timelineItems(first: 100, after: $endCursor, itemTypes: [
          BASE_REF_FORCE_PUSHED_EVENT, BASE_REF_CHANGED_EVENT, BASE_REF_DELETED_EVENT,
          AUTOMATIC_BASE_CHANGE_SUCCEEDED_EVENT, CLOSED_EVENT
        ]) {
          nodes {
            __typename
            ... on BaseRefForcePushedEvent { createdAt beforeCommit { oid } }
            ... on BaseRefChangedEvent { createdAt previousRefName }
            ... on AutomaticBaseChangeSucceededEvent { createdAt oldBase }
          }
          pageInfo { hasNextPage endCursor }
        }
      }
    }
  }'
  events=$(gh api graphql --paginate -f query="$query" -f owner="${repo%%/*}" -f name="${repo#*/}" \
    -F number="$number" --jq '.data.repository.pullRequest
      | {createdAt, baseRefName, headRefName, events: .timelineItems.nodes}' </dev/null) || return 2
  info=$(printf '%s' "$events" | jq -cs '(last | del(.events)) + {events: [.[].events[]]}') || return 2
  [ "$(printf '%s' "$info" | jq '.events | length')" != 0 ] || return 0

  opened=$(printf '%s' "$info" | jq '.createdAt | fromdateiso8601') || return 2
  head=$(printf '%s' "$info" | jq -r '.headRefName') || return 2
  # <branch> <from> <to> for each branch it was based on. Only the last is
  # named outright; each change names the one before it.
  spans=$(printf '%s' "$info" | jq -r '
    (.createdAt | fromdateiso8601) as $opened
    | reduce (.events | reverse[] | select(.previousRefName // .oldBase)) as $e
        ({ref: .baseRefName, to: 9999999999, out: []};
        ($e.createdAt | fromdateiso8601) as $t
        | .out += [[.ref, $t, .to]] | .ref = ($e.previousRefName // $e.oldBase) | .to = $t)
    | .out + [[.ref, $opened, .to]] | .[] | @tsv') || return 2
  while IFS=$'\t' read -r ref from to; do
    pushes=$(sd_pushes "$repo" "$ref" "$from") || return 2
    bases="$bases$(printf '%s' "$pushes" | jq -r --argjson from "$from" --argjson to "$to" '
      def gone: test("^0+$"); # a branch deleted, or not created yet
      map(select(.t <= $to)) as $all
      | ($all | map(select(.t <= $from)) | last) as $start
      | [$start // empty, ($all[] | select(.t > $from))] as $in
      | [range($in | length) as $i | $in[$i] as $p | $in[$i + 1] as $next
         # A tip the log only names as the one before a push.
         | (if $i == 0 and $start == null then {t: $from, sha: $p.before, end: ($p.activity_type == "force_push")}
            elif $i > 0 and $in[$i - 1].after != $p.before then {t: $in[$i - 1].t, sha: $p.before, end: true}
            else empty end),
           {t: $p.t, sha: $p.after,
            end: ($next == null or $next.activity_type == "force_push" or ($next.after | gone) or $next.before != $p.after)}]
      | map(select(.sha | gone | not))
      | if length == 0 then "lost" else .[] | "base \(.t) \(.sha) \(if .end then "end" else "mid" end)" end')"$'\n' ||
      return 2
  done <<<"$spans"
  # The timeline names the tip before each force push too. The log should
  # hold them all; add any it doesn't.
  while read -r at sha; do
    case "$sha:$bases" in
      :*) ;;
      -:*) bases="${bases}lost"$'\n' ;;
      *":"*" $sha "*) ;;
      *) bases="${bases}base $at $sha end"$'\n' ;;
    esac
  done < <(printf '%s' "$info" | jq -r '.events[] | select(.__typename == "BaseRefForcePushedEvent")
    | "\(.createdAt | fromdateiso8601) \(.beforeCommit.oid // "-")"')

  # Newest first, so fetching a tip brings the ones it builds on.
  while read -r sha; do
    [ -n "$sha" ] || continue
    sd_commit "$sha" >/dev/null 2>&1 && continue
    { "$3" "$sha" </dev/null && sd_commit "$sha"; } >/dev/null 2>&1 && continue
    # Gone for good only if GitHub says so; anything else may pass.
    if err=$(gh api "repos/$repo/commits/$sha" --jq .sha </dev/null 2>&1); then return 2; fi
    case "$err" in
      *"HTTP 404"* | *"HTTP 422"*) bases="${bases}lost"$'\n' ;;
      *) return 2 ;;
    esac
  done < <(printf '%s' "$bases" | awk '$1 == "base" && !seen[$3]++ { print $2, $3 }' | sort -rn | awk '{ print $2 }')

  pushes=$(sd_pushes "$repo" "$head" 0) || return 2
  printf 'opened %s\n%s' "$opened" "$bases"
  printf '%s' "$pushes" | jq -r '.[] | "head \(.t) \(.after)"' || return 2
}

# Whether a base history has a tip that can't be read, so nothing holds:
# a line that says just "lost". Matched in bash, since `grep -q` can exit
# before printf is done, and pipefail then reads the match as a miss.
sd_history_lost() { # <history>
  case $'\n'"$1"$'\n' in
    *$'\n'lost$'\n'*) return 0 ;;
  esac
  return 1
}

# Prints the later of two commits. 1 when neither holds the other.
sd_later() {
  local rc=0
  if [ "$1" = "$2" ]; then printf '%s' "$1"; return 0; fi
  sd_git merge-base --is-ancestor "$1" "$2" || rc=$?
  case "$rc" in
    0) printf '%s' "$2"; return 0 ;;
    1) ;;
    *) return 2 ;;
  esac
  rc=0
  sd_git merge-base --is-ancestor "$2" "$1" || rc=$?
  case "$rc" in
    0) printf '%s' "$1" ;;
    1) return 1 ;;
    *) return 2 ;;
  esac
}

# What <commit> shares with the old tips in <history> that arrived by
# <time>: one merge base per line. 1 when a tip is lost, 2 on error.
sd_shared() { # <commit> <history> [<time>]
  local mb sha rc
  ! sd_history_lost "$2" || return 1
  # Each run of pushes ends in a tip that holds the rest of the run.
  while read -r sha; do
    [ -n "$sha" ] || continue
    sha=$(sd_commit "$sha") || return $?
    rc=0
    mb=$(sd_merge_base "$sha" "$1") || rc=$?
    case "$rc" in
      0) printf '%s\n' "$mb" ;;
      1) ;; # nothing shared
      *) return 2 ;;
    esac
  done < <(printf '%s\n' "$2" | awk -v by="${3:-9999999999}" '
    $1 == "base" && $2 + 0 <= by + 0 { if ($4 == "end") print $3; if ($2 + 0 >= at + 0) { at = $2; tip = $3 } }
    END { print tip }' | sort -u)
}

# Where <commit>'s own change starts: the latest commit it shares with
# <base>, or with a tip the base had by the time <commit> reached the pull
# request. 1 when that can't be told, 2 on error.
sd_own_base() { # <base> <commit> [<history>]
  local own mb by tips
  own=$(sd_merge_base "$1" "$2") || return $?
  if [ -n "${3:-}" ]; then
    # Within a minute counts, since a stack's branches may be pushed in any
    # order. A commit that never was the tip of a push, or was pushed before
    # the pull request opened, goes by the opening.
    by=$(printf '%s\n' "$3" | awk -v sha="$2" '
      $1 == "opened" { opened = $2 }
      $1 == "head" && $3 == sha && (at == "" || $2 + 0 < at + 0) { at = $2 }
      END { if (opened == "") print 9999999999; else print (at + 0 > opened + 0 ? at : opened) + 60 }')
    tips=$(sd_shared "$2" "$3" "$by") || return $?
    for mb in $tips; do
      own=$(sd_later "$own" "$mb") || return $?
    done
    # Anything else that was in the base at some point got there after the
    # commit did. Whether it was reviewed as part of it can't be told.
    tips=$(sd_shared "$2" "$3") || return $?
    for mb in $tips; do
      mb=$(sd_later "$own" "$mb") || return $?
      [ "$mb" = "$own" ] || return 1
    done
  fi
  printf '%s' "$own"
}

# Whether <head> holds commits its base once had and has dropped, so no
# mark can hold until it's rebased. 0 when it does, 1 when not, 2 on error.
sd_needs_restack() { # <base> <head> [<history>]
  local own mb tips rc
  [ -n "${3:-}" ] || return 1
  own=$(sd_merge_base "$1" "$2") || return $?
  tips=$(sd_shared "$2" "$3") || return $?
  for mb in $tips; do
    rc=0
    sd_git merge-base --is-ancestor "$mb" "$own" || rc=$?
    case "$rc" in 0) ;; 1) return 0 ;; *) return 2 ;; esac
  done
  return 1
}

sd_same_diff() { # <base> <approved> <head> [<history>]
  local base=$1 history=${4:-} approved head mb_a mb_h ta th a b
  approved=$(sd_commit "$2") || return $?
  head=$(sd_commit "$3") || return $?
  [ "$approved" = "$head" ] && [ -z "$history" ] && return 0
  mb_a=$(sd_own_base "$base" "$approved" "$history") || return $?
  mb_h=$(sd_merge_base "$base" "$head") || return $?
  # Same tree counts only from the same starting point.
  if [ "$mb_a" = "$mb_h" ]; then
    ta=$(sd_git rev-parse "$approved^{tree}") || return 2
    th=$(sd_git rev-parse "$head^{tree}") || return 2
    [ "$ta" = "$th" ] && return 0
  fi
  a=$(sd_change_id "$mb_a" "$approved") || return $?
  b=$(sd_change_id "$mb_h" "$head") || return $?
  [ "$a" = "$b" ] || return 1
}

# The commits a branch adds on top of <base>, oldest first, one per line,
# not counting those its old base held. 1 on a merge commit or an empty
# range, 2 on error.
sd_branch_commits() { # <base> <commit> [<history>]
  local commit=$2 mb list
  mb=$(sd_own_base "$@") || return $?
  list=$(sd_git rev-list --reverse --parents "$mb..$commit") || return 2
  [ -n "$list" ] || return 1
  # A line with three or more SHAs is a merge.
  if printf '%s\n' "$list" | awk 'NF > 2 { found = 1 } END { exit !found }'; then
    return 1
  fi
  printf '%s\n' "$list" | awk '{ print $1 }'
}

sd_same_history() { # <base> <curated> <head> [<history>]
  local base=$1 history=${4:-} curated head c_list h_list c h i n ca ha rc
  curated=$(sd_commit "$2") || return $?
  head=$(sd_commit "$3") || return $?
  if [ "$curated" = "$head" ]; then
    [ -n "$history" ] || return 0
    # The same commits, unless some of them have fallen out of the base.
    c=$(sd_own_base "$base" "$curated" "$history") || return $?
    h=$(sd_merge_base "$base" "$head") || return $?
    [ "$c" = "$h" ]
    return
  fi
  c_list=$(sd_branch_commits "$base" "$curated" "$history") || return $?
  h_list=$(sd_branch_commits "$base" "$head") || return $?
  n=$(printf '%s\n' "$c_list" | wc -l | tr -d ' ')
  [ "$n" = "$(printf '%s\n' "$h_list" | wc -l | tr -d ' ')" ] || return 1
  i=1
  while [ "$i" -le "$n" ]; do
    c=$(printf '%s\n' "$c_list" | sed -n "${i}p")
    h=$(printf '%s\n' "$h_list" | sed -n "${i}p")
    ca=$(sd_git show -s --format=%B "$c") || return 2
    ha=$(sd_git show -s --format=%B "$h") || return 2
    [ "$ca" = "$ha" ] || return 1
    # An empty commit has no change id (1); two empty commits match.
    rc=0
    ca=$(sd_change_id "$c^" "$c") || rc=$?
    [ "$rc" = 2 ] && return 2
    rc=0
    ha=$(sd_change_id "$h^" "$h") || rc=$?
    [ "$rc" = 2 ] && return 2
    [ "$ca" = "$ha" ] || return 1
    i=$((i + 1))
  done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -uo pipefail
  usage="usage: same-diff.sh [--pr <number>] [--old-base <sha>]... [--history] <base> <approved-or-curated> <head>"
  mode="diff"
  pr=""
  history=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --history) mode="history" ;;
      --pr | --old-base)
        [ -n "${2:-}" ] || { echo "$usage" >&2; exit 2; }
        if [ "$1" = --pr ]; then pr=$2; else history="${history}base 0 $2 end"$'\n'; fi
        shift
        ;;
      -*) echo "$usage" >&2; exit 2 ;;
      *) break ;;
    esac
    shift
  done
  if [ $# -ne 3 ]; then
    echo "$usage" >&2
    exit 2
  fi
  if [ -n "$pr" ]; then
    # shellcheck disable=SC2329 # sd_base_history calls it
    sd_fetch() { sd_git fetch -q --no-tags origin "$1"; }
    if ! repo=$(gh repo view --json nameWithOwner --jq .nameWithOwner) ||
      ! pr_history=$(sd_base_history "$repo" "$pr" sd_fetch); then
      echo "same-diff.sh: could not read the history of #$pr's base" >&2
      exit 2
    fi
    history="$history$pr_history"
    ! sd_history_lost "$history" ||
      echo "same-diff.sh: an old commit of #$pr's base can't be read, so nothing holds; open a new pull request" >&2
  fi
  rc=0
  if [ "$mode" = history ]; then
    sd_same_history "$@" "$history" || rc=$?
  else
    sd_same_diff "$@" "$history" || rc=$?
  fi
  exit "$rc"
fi
