#!/bin/zsh

# Shows how much this month's GitHub Actions usage has cost so far, in
# dollars, and where the current daily rate puts it by the end of the
# month. On a terminal it leads with what GitHub's billing page shows
# as spent: the charged (net) amount from the billing report, against
# the budget when one is set, with one bar (filled for what's charged,
# marked where an even pace through the month would put the budget
# today) and one line: "$22.05 / $40.00 spent", the day, and the
# charged amount projected to month end, red when that passes the
# budget. Without the user scope there's no charged amount, so it
# shows the estimate instead and says so. --details shows the full report
# instead: the spend by repo, by runner type (minutes, rate and spend)
# and the top workflows. Piped, it prints
# tab-separated rows whose first column names the row, after one #
# comment line. While it loads, progress goes to stderr when that's a
# terminal. --verbose (or GH_USAGE_DEBUG=1) prints each gh call, its
# exit status and its time to stderr.
#
# The numbers come from the first source that answers, read with gh's
# own auth:
#   1. the enhanced billing usage report,
#      /users/{user}/settings/billing/usage (per repo and SKU). Only the
#      standard runners' minutes in private repos are counted;
#      larger runners' SKUs (billed apart) and minutes in repos known to
#      be public (free, but listed in the report) are shown apart, as not
#      counted. A repo that's no longer among the user's repos counts.
#      Each item's spend is its grossAmount, or its minutes times the
#      rate when the report leaves that out,
#   2. an estimate that adds up each job's minutes, rounded up the way
#      GitHub bills them, from this month's runs in the user's own
#      private repos (public repos are free), priced at its runner's
#      rate. A job on a runner with no rate (a larger or custom runner)
#      is shown apart, not counted. Every attempt of a re-run counts, and so does a re-run this
#      month of a run created in the 30 days before it (the longest
#      GitHub allows a re-run), counting only its jobs that started this
#      month. Runs are listed a day at a time once a repo has over 1,000
#      of them, the runs API's cap per query, with the listings and the
#      job lookups made eight at a time; a day that still has more
#      than its listing returned is reported as runs missing from the
#      estimate. The jobs of finished runs are cached under
#      ${XDG_CACHE_HOME:-~/.cache}/gh-usage, so later runs are quick.
#      When a lookup fails (a rate limit, say), its run or repo is left
#      out and the report says the estimate is incomplete and by how
#      many lookups; a partial lookup is never counted or cached.
# The billing endpoint needs the token's user scope; without it the
# estimate is shown with a hint to run
# `gh auth refresh -h github.com -s user`. --estimate skips straight to
# the estimate. (The legacy /users/{user}/settings/billing/actions
# endpoint isn't used: it's gone from GitHub's docs and reports minutes
# with the old OS multipliers, which don't convert to dollars.)
#
# The free plan resets monthly and the API returns no cycle dates, so
# the cycle is assumed to be the calendar month (UTC). The spend
# (gross) is what the usage costs before the plan's included allowance
# is taken off; the charged amount (net) is what's left after it.
# GitHub's budgets API only covers organizations, so the budget comes
# from $GH_USAGE_BUDGET, then `git config gh-usage.budget` (dollars,
# such as 40), and is left out when neither is set. $GH_USAGE_TODAY (YYYY-MM-DD) stands in for today's date,
# for testing.

GH_USAGE_USAGE="Usage: gh-usage [--details] [--estimate] [--top N] [--no-color] [--verbose]"
GH_USAGE_SCOPE_HINT="gh auth refresh -h github.com -s user"

# GitHub's prices, in USD. Update them here when GitHub changes them.
# From "Actions runner pricing", read 2026-12-09:
#   https://docs.github.com/en/billing/reference/actions-runner-pricing
# Per-minute price of each standard GitHub-hosted runner, by SKU without
# its actions_ prefix. These are the only runners counted; any other
# SKU is a larger runner, billed apart. Standard runners are free in public repos, and
# self-hosted runners are free everywhere.
typeset -gA GH_USAGE_RATES=(
  linux_slim  0.002   # Linux 1-core x64
  linux       0.006   # Linux 2-core x64
  linux_arm   0.005   # Linux 2-core arm64
  windows     0.010   # Windows 2-core x64
  windows_arm 0.010   # Windows 2-core arm64
  macos       0.062   # macOS 3- or 4-core (M1 or Intel)
)

# Normalized usage lines, tab-separated, shared by both sources:
#   meta <key> <value>
#   item <repo> <sku> <workflow> <minutes> <spend> <net amount> <class>
# The spend is what the item costs before any discount or allowance;
# left empty, it's the minutes times the SKU's rate. The class is quota
# for counted standard-runner minutes, or paid (a larger runner),
# public (a public repo's, free) or unpriced (the estimate's runners
# with no rate: larger or custom) for those that don't.
#
# The enhanced report's quantity is "the amount of the SKU that was
# used", priced per minute, so it's minutes, and grossAmount is its
# price before the included allowance is taken off. (Not checked against a live
# response, which needs the user scope.)
GH_USAGE_ENHANCED_JQ='
  .usageItems[]?
  | select((.product // "" | ascii_downcase) == "actions")
  | select((.unitType // "" | ascii_downcase) | test("minute"))
  | ["item", (.repositoryName // ""), (.sku // ""), "", (.quantity // 0 | tostring),
     (.grossAmount // "" | tostring), (.netAmount // 0 | tostring), ""]
  | @tsv'
# Turns a SKU as the report or the estimate names it (actions_linux,
# "Actions Linux", Actions-Windows-ARM64, ...) into a GH_USAGE_RATES
# key. Shared by the awk programs below.
GH_USAGE_SKU_AWK='
  function sku_key(sku, s) {
    s = tolower(sku)
    gsub(/[ _-]+/, "_", s)
    sub(/^actions_/, "", s)
    sub(/_arm64$/, "_arm", s)
    return s
  }
  function load_rates(list, n, i, parts) {
    n = split(list, parts, " ")
    for (i = 1; i + 1 <= n; i += 2) rate[parts[i]] = parts[i + 1]
  }'
# Classes the enhanced report's items. A SKU with a rate in
# GH_USAGE_RATES is a standard runner and is counted; any other is a
# larger runner, billed apart. A standard runner's minutes
# are free only in a repo known to be public: GH_USAGE_REPO_VISIBILITY
# lists the user's repos, one "name<TAB>visibility" line each. A repo in
# the report but not in that list (deleted, renamed or transferred since)
# can't be told apart, so its minutes count, and meta unlisted_repos
# says how many such repos there were.
GH_USAGE_CLASSIFY_AWK=$GH_USAGE_SKU_AWK'
  BEGIN {
    load_rates(rates)
    n = split(ENVIRON["GH_USAGE_REPO_VISIBILITY"], lines, "\n")
    for (i = 1; i <= n; i++) {
      if (split(lines[i], parts, "\t") == 2) visibility[tolower(parts[1])] = tolower(parts[2])
    }
  }
  $1 != "item" { print; next }
  {
    class = "quota"
    if (!(sku_key($3) in rate)) class = "paid"
    else if ($2 != "") {
      repo = tolower($2)
      if (repo !~ /\//) repo = tolower(user) "/" repo
      if (!(repo in visibility)) { if (!(repo in unlisted)) { unlisted[repo] = 1; unlisted_count++ } }
      else if (visibility[repo] == "public") class = "public"
    }
    $8 = class
    print
  }
  END { if (unlisted_count) print "meta", "unlisted_repos", unlisted_count }'
# One page line per page (total_count and how many runs it returned),
# then the runs updated since @MONTH_START@ (replaced before use), which
# keeps a run created before the month only when it was re-run in it.
GH_USAGE_RUNS_JQ='
  "page\t\(.total_count)\t\(.workflow_runs | length)",
  (.workflow_runs[]
   | select(.conclusion != "skipped" and .updated_at >= "@MONTH_START@")
   | [.id, (.run_attempt // 1), .status, .name]
   | @tsv)'
# One line per job of every attempt of a run (filter=all, since each
# attempt is billed): its runner's SKU, its minutes, rounded up to a
# whole minute as GitHub bills each job (never below 0), and its name,
# start and end. A re-run copies the jobs it didn't re-run into the new
# attempt with the same name and times, so the name, start and end
# (GH_USAGE_JOBS_DEDUPE) drop those copies, keeping the SKU, minutes and
# start. Self-hosted and skipped jobs are free, and jobs still running
# aren't counted yet. (The runs' /timing endpoint is no help: its
# billable times now read 0.)
# The SKU comes only from a standard runner's documented label
# (ubuntu-latest or ubuntu-24.04, with -arm; ubuntu-slim; windows-latest
# or windows-2025, with -arm as in windows-11-arm; macos-latest or
# macos-15, with -intel). Any other label, such as a larger runner's
# ubuntu-8core or macos-latest-xlarge, is kept as its labels, has no
# rate, and is shown apart instead of being counted.
GH_USAGE_JOBS_JQ='
  .jobs[]
  | select(.started_at != null and .completed_at != null and .conclusion != "skipped")
  | ((.labels // []) | map(ascii_downcase)) as $labels
  | select($labels | index("self-hosted") | not)
  | ([$labels[]
       | if test("^ubuntu-(latest|[0-9]+\\.[0-9]+)$") then "linux"
         elif test("^ubuntu-(latest|[0-9]+\\.[0-9]+)-arm$") then "linux_arm"
         elif . == "ubuntu-slim" then "linux_slim"
         elif test("^windows-(latest|[0-9]+)$") then "windows"
         elif test("^windows-(latest|[0-9]+)-arm$") then "windows_arm"
         elif test("^macos-(latest|[0-9]+)(-intel)?$") then "macos"
         else empty end][0]) as $sku
  | [($sku // ($labels | join(",") | if . == "" then "unlabeled" else . end)),
     ([0, (((.completed_at | fromdateiso8601) - (.started_at | fromdateiso8601) + 59) / 60 | floor)] | max),
     (.name // ""), .started_at, .completed_at]
  | @tsv'
GH_USAGE_JOBS_DEDUPE='!seen[$3 FS $4 FS $5]++ { print $1 FS $2 FS $4 }'

# Prints the number of days in a month.
gh_usage_days_in_month() {
  local -i year=$1 month=$2
  local -a days=(31 28 31 30 31 30 31 31 30 31 30 31)

  if (( month == 2 && (year % 4 == 0 && year % 100 != 0 || year % 400 == 0) ))
  then
    print -r -- 29
  else
    print -r -- $days[month]
  fi
}

# Prints a whole number with thousands separators.
gh_usage_commas() {
  local number=$1 grouped=""

  while (( ${#number} > 3 ))
  do
    grouped=",${number[-3,-1]}$grouped"
    number=${number[1,-4]}
  done
  print -rn -- "$number$grouped"
}

# Prints a dollar amount to the cent, with thousands separators.
gh_usage_money() {
  local cents dollars
  cents=$(awk -v amount="$1" 'BEGIN { printf "%.2f", amount }')
  dollars=${cents%.*}
  if [[ $dollars == -* ]]
  then
    print -rn -- "-\$$(gh_usage_commas ${dollars#-}).${cents#*.}"
  else
    print -rn -- "\$$(gh_usage_commas $dollars).${cents#*.}"
  fi
}

# Prints a dollar amount to the cent with no symbol or separators, for
# the tab-separated output.
gh_usage_amount() {
  awk -v amount="$1" 'BEGIN { printf "%.2f", amount }'
}

# Prints the projected spend for the whole cycle at the current daily
# rate, in dollars to four decimals. Takes the spend so far, today's day
# of the month and the days in the month.
gh_usage_projection() {
  awk -v used="$1" -v day="$2" -v days="$3" 'BEGIN {
    printf "%.4f\n", (day > 0) ? used * days / day : used
  }'
}

# Reads normalized usage lines and prints the totals and breakdowns,
# largest first, tab-separated, with dollars to the cent:
#   meta <key> <value>                         (passed through)
#   total <minutes> <spend> <net amount>
#   repo <repo> <minutes> <spend>
#   runner <sku> <minutes> <rate> <spend>      (sku: a GH_USAGE_RATES key)
#   workflow <repo> <workflow> <minutes> <spend>
#   excluded <class> <sku> <minutes> <net amount>  (paid, public or
#                                                   unpriced items; an
#                                                   unpriced one's net is -)
# Only quota items count in the total and breakdowns; the net amount
# covers every item. The total's spend keeps four decimals, for
# gh_usage_projection.
gh_usage_aggregate() {
  local rates=${(kv)GH_USAGE_RATES}

  awk -F '\t' -v OFS='\t' -v rates="$rates" "$GH_USAGE_SKU_AWK"'
    BEGIN { load_rates(rates) }
    $1 == "meta" { print; next }
    $1 == "item" {
      net_total += $7
      if ($8 != "" && $8 != "quota") {
        key = $8 SUBSEP $3
        ex_minutes[key] += $5; ex_net[key] += $7
        next
      }
      sku = sku_key($3)
      spend = ($6 != "") ? $6 : $5 * rate[sku]
      minutes_total += $5; spend_total += spend
      if ($2 != "") { repo_minutes[$2] += $5; repo_spend[$2] += spend }
      runner_minutes[sku] += $5; runner_spend[sku] += spend
      if ($4 != "") {
        key = $2 SUBSEP $4
        wf_minutes[key] += $5; wf_spend[key] += spend
      }
    }
    END {
      printf "total\t%.0f\t%.4f\t%.2f\n", minutes_total, spend_total, net_total
      for (r in repo_minutes) printf "repo\t%s\t%.0f\t%.2f\n", r, repo_minutes[r], repo_spend[r] | "sort -t \"\t\" -k4,4nr -k3,3nr -k2,2"
      close("sort -t \"\t\" -k4,4nr -k3,3nr -k2,2")
      for (k in runner_minutes) printf "runner\t%s\t%.0f\t%s\t%.2f\n", k, runner_minutes[k], rate[k], runner_spend[k] | "sort -t \"\t\" -k5,5nr -k3,3nr -k2,2"
      close("sort -t \"\t\" -k5,5nr -k3,3nr -k2,2")
      for (k in wf_minutes) {
        split(k, parts, SUBSEP)
        printf "workflow\t%s\t%s\t%.0f\t%.2f\n", parts[1], parts[2], wf_minutes[k], wf_spend[k] | "sort -t \"\t\" -k5,5nr -k4,4nr -k2,2 -k3,3"
      }
      close("sort -t \"\t\" -k5,5nr -k4,4nr -k2,2 -k3,3")
      for (k in ex_minutes) {
        split(k, parts, SUBSEP)
        printf "excluded\t%s\t%s\t%.0f\t%s\n", parts[1], parts[2], ex_minutes[k], (parts[1] == "unpriced") ? "-" : sprintf("%.2f", ex_net[k]) | "sort -t \"\t\" -k2,2 -k4,4nr -k3,3"
      }
      close("sort -t \"\t\" -k2,2 -k4,4nr -k3,3")
    }'
}

# Runs gh. With GH_USAGE_DEBUG set (or --verbose), it also prints each
# call, its exit status and how long it took to stderr, leaving out
# the --jq filter.
gh_usage_gh() {
  if [[ -z $GH_USAGE_DEBUG || $GH_USAGE_DEBUG == 0 ]]
  then
    command gh "$@"
    return
  fi
  zmodload -F zsh/datetime p:EPOCHREALTIME
  local start=$EPOCHREALTIME arg shown=""
  local -i gh_status skip=0
  for arg in "$@"
  do
    if (( skip )); then skip=0; continue; fi
    [[ $arg == --jq ]] && { skip=1; continue; }
    shown+=" $arg"
  done
  command gh "$@"
  gh_status=$?
  printf '\r\e[Kgh-usage: %6.2fs exit %d: gh%s\n' $(( EPOCHREALTIME - start )) $gh_status "$shown" >&${GH_USAGE_DEBUG_FD:-2}
  return gh_status
}

# Waits until fewer than $1 background lookups are running (with 0,
# until all have finished). The caller keeps their PIDs in
# lookup_pids, and each lookup leaves $work_dir/finished.<pid> when it
# ends. (jobstates can't be used: a subshell inherits the interactive
# shell's own background jobs, which never finish there.) While it
# waits, and when progress is on, it redraws the progress line from
# gh_usage_progress_text, which the caller defines, every fifth of a
# second.
gh_usage_wait() {
  local -i limit=$1 tick=0 pid
  (( limit > 0 )) || limit=1
  local spinner='|/-\'
  local REPLY
  local -a running
  while
    running=()
    for pid in $lookup_pids
    do
      [[ ! -e $work_dir/finished.$pid ]] && kill -0 $pid 2>/dev/null && running+=($pid)
    done
    lookup_pids=($running)
    (( ${#running} >= limit ))
  do
    if (( show_progress ))
    then
      gh_usage_progress_text
      print -nu2 -r -- $'\r\e[K'"${spinner[tick % 4 + 1]} $REPLY"
    fi
    (( tick++ ))
    zselect -t 20
  done
  if (( show_progress ))
  then
    gh_usage_progress_text
    print -nu2 -r -- $'\r\e[K'"${spinner[tick % 4 + 1]} $REPLY"
  fi
}

# Calls gh api for a path with a jq filter. Prints the output and
# returns 0, or returns 2 when the token lacks a scope the endpoint
# needs and 1 for any other failure.
gh_usage_api() {
  local api_path="$1" filter="$2"
  local error_file output
  local -i api_status

  error_file=$(mktemp "${TMPDIR:-/tmp}/gh-usage.XXXXXX") || return 1
  output=$(gh_usage_gh api -H "X-GitHub-Api-Version: 2022-11-28" "$api_path" --jq "$filter" 2>"$error_file")
  api_status=$?
  if (( api_status == 0 ))
  then
    rm -f "$error_file"
    [[ -n $output ]] && print -r -- "$output"
    return 0
  fi
  if grep -qi 'scope' "$error_file"
  then
    api_status=2
  else
    api_status=1
  fi
  rm -f "$error_file"
  return api_status
}

# Prints normalized usage lines from the enhanced billing report, each
# item classed by GH_USAGE_CLASSIFY_AWK against the visibility of the
# user's repos. If those can't be listed, every standard runner minute
# counts and meta visibility says so.
gh_usage_fetch_enhanced() {
  local user="$1" year="$2" month="$3"
  local items repo_visibility

  items=$(gh_usage_api "/users/$user/settings/billing/usage?year=$year&month=$(( 10#$month ))" "$GH_USAGE_ENHANCED_JQ") || return
  print -r -- $'meta\tsource\tenhanced'
  if ! repo_visibility=$(gh_usage_gh api --paginate "user/repos?affiliation=owner&per_page=100" --jq '.[] | "\(.full_name)\t\(.visibility // (if .private then "private" else "public" end))"' 2>/dev/null)
  then
    repo_visibility=""
    print -r -- $'meta\tvisibility\tunknown'
  fi
  [[ -n $items ]] || return 0
  print -r -- "$items" \
    | GH_USAGE_REPO_VISIBILITY="$repo_visibility" \
      awk -F '\t' -v OFS='\t' -v user="$user" -v rates="${(kv)GH_USAGE_RATES}" "$GH_USAGE_CLASSIFY_AWK"
}

# Prints normalized usage lines estimated from the jobs of this
# month's runs in the user's private repos, and of runs from the 30 days
# before it that were re-run this month. Lookups run eight at a time.
gh_usage_fetch_estimate() {
  emulate -L zsh
  setopt local_options no_monitor no_notify
  zmodload -F zsh/datetime b:strftime || return 1
  zmodload zsh/system zsh/zselect || return 1

  local year="$1" month="$2" today_day="$3" show_progress="$4"
  local month_start="$year-$month-01"
  local today_date="$year-$month-${(l:2::0:)today_day}"
  local cache_dir="${XDG_CACHE_HOME:-$HOME/.cache}/gh-usage"
  local work_dir repo run_line count day query cache_file lookback_start
  local runs_jq=${GH_USAGE_RUNS_JQ//@MONTH_START@/$month_start}
  local tab=$'\t'
  local -a repos active_repos runs fields failures lookback_days queries tasks
  local phase task
  local -i task_count=0 lookup_count=0
  local -a lookup_pids
  local -i jobs=0 index failed=0 missing=0 missing_lookback=0 shortfall secs month_start_secs
  local -x TZ=UTC

  # GitHub allows a re-run up to 30 days after a run, so runs created
  # from 30 days before the month can still have run this month.
  strftime -r -s month_start_secs '%Y-%m-%d' "$month_start" || return 1
  strftime -s lookback_start '%Y-%m-%d' $(( month_start_secs - 30 * 86400 ))
  for (( secs = month_start_secs - 30 * 86400; ; secs += 86400 ))
  do
    strftime -s day '%Y-%m-%d' $secs
    [[ $day > $today_date ]] && break
    lookback_days+=("$day")
  done

  (( show_progress )) && print -nu2 $'\r\e[K'"Listing your private repos..."
  repos=(${(f)"$(gh_usage_gh api --paginate "user/repos?affiliation=owner&visibility=private&per_page=100" --jq '.[] | select(.private) | .full_name')"}) || return 1
  # A repo created mid-listing can push one onto the next page again.
  repos=(${(u)repos})
  work_dir=$(mktemp -d "${TMPDIR:-/tmp}/gh-usage.XXXXXX") || return 1
  mkdir -p "$cache_dir"
  find "$cache_dir" -type f -mtime +62 -delete 2>/dev/null

  {
    # Which repos ran anything since the lookback start, and how many
    # runs.
    # Each phase's progress line, drawn by gh_usage_wait.
    gh_usage_progress_text() {
      local -a finished
      case $phase in
        count)
          finished=("$work_dir"/(count|failed.count).*(N))
          REPLY="Checking ${#repos} private repos for runs: ${#finished}/${#repos}"
          ;;
        list)
          finished=("$work_dir"/(done|failed).list.*(N))
          REPLY="Listing runs: ${#finished}/$task_count queries, $(awk -F '\t' '$1 != "page" && $1 != "" { n++ } END { print n + 0 }' /dev/null "$work_dir"/listing.*(N) 2>/dev/null) runs so far"
          ;;
        jobs)
          finished=("$work_dir"/(jobs|failed.jobs).*(N))
          REPLY="Reading the jobs of ${#runs} runs: ${#finished}/$lookup_count new, $(( ${#runs} - lookup_count )) cached"
          ;;
      esac
    }

    phase=count
    for (( index = 1; index <= $#repos; index++ ))
    do
      repo=$repos[index]
      gh_usage_wait 8
      (
        if gh_usage_gh api "repos/$repo/actions/runs?created=>=$lookback_start&per_page=1" --jq .total_count >"$work_dir/part.count.$index" 2>/dev/null
        then
          mv "$work_dir/part.count.$index" "$work_dir/count.$index"
        else
          : >"$work_dir/failed.count.$index"
        fi
        : >"$work_dir/finished.$sysparams[pid]"
      ) &
      lookup_pids+=($!)
    done
    gh_usage_wait 0
    for (( index = 1; index <= $#repos; index++ ))
    do
      count=$(<"$work_dir/count.$index" 2>/dev/null)
      [[ $count == <1-> ]] && active_repos+=("$repos[index]${tab}$count")
    done

    # The runs list stops at 1,000 results per query, so a busier repo
    # is listed a day at a time. A day can still pass 1,000, so each
    # complete listing's total_count is checked against the runs its
    # pages returned, and any shortfall is counted as missing runs. A
    # failed listing still keeps the runs it listed, since each is a
    # real run.
    # The listings run eight at a time.
    for run_line in $active_repos
    do
      repo=${run_line%%${tab}*}
      count=${run_line#*${tab}}
      if (( count <= 1000 ))
      then
        queries=("created=>=$lookback_start")
      else
        queries=("created="${^lookback_days})
      fi
      for query in $queries
      do
        tasks+=("$repo${tab}$query")
      done
    done
    task_count=${#tasks}
    phase=list
    for (( index = 1; index <= task_count; index++ ))
    do
      repo=${tasks[index]%%${tab}*}
      query=${tasks[index]#*${tab}}
      gh_usage_wait 8
      (
        if gh_usage_gh api --paginate "repos/$repo/actions/runs?$query&per_page=100" --jq "$runs_jq" >"$work_dir/listing.$index" 2>/dev/null
        then
          : >"$work_dir/done.list.$index"
        else
          : >"$work_dir/failed.list.$index"
        fi
        : >"$work_dir/finished.$sysparams[pid]"
      ) &
      lookup_pids+=($!)
    done
    gh_usage_wait 0

    : >"$work_dir/runs"
    for (( index = 1; index <= task_count; index++ ))
    do
      repo=${tasks[index]%%${tab}*}
      query=${tasks[index]#*${tab}}
      if [[ -f $work_dir/done.list.$index ]]
      then
        shortfall=$(awk -F '\t' '$1 == "page" { if ($2 > total) total = $2; listed += $3 } END { print (total > listed) ? total - listed : 0 }' "$work_dir/listing.$index")
        # A day before the month only holds runs that matter if they
        # were re-run this month, so its shortfall is kept apart.
        if [[ $query == created=<->-<->-<-> && ${query#created=} < $month_start ]]
        then
          (( missing_lookback += shortfall ))
        else
          (( missing += shortfall ))
        fi
      fi
      # A failed listing (counted by its failed.list marker) still
      # keeps the runs it listed, since each is a real run.
      [[ -f $work_dir/listing.$index ]] || continue
      awk -F '\t' -v repo="$repo" -v OFS='\t' '$1 != "page" && $1 != "" { print repo, $0 }' "$work_dir/listing.$index" >>"$work_dir/runs"
    done
    # Pages are offsets into a newest-first list, so a run created
    # mid-listing pushes one already listed onto the next page. Keep
    # each run once, or its jobs are counted twice.
    runs=(${(f)"$(awk -F '\t' '!seen[$1 FS $2]++' "$work_dir/runs")"})

    phase=jobs
    for (( index = 1; index <= $#runs; index++ ))
    do
      [[ -z $runs[index] ]] && continue
      fields=("${(@ps:\t:)runs[index]}")
      cache_file="$cache_dir/${fields[1]//\//__}.${fields[2]}.${fields[3]}.runner.jobs"
      [[ -f $cache_file ]] || (( lookup_count++ ))
    done
    for (( index = 1; index <= $#runs; index++ ))
    do
      [[ -z $runs[index] ]] && continue
      fields=("${(@ps:\t:)runs[index]}")
      cache_file="$cache_dir/${fields[1]//\//__}.${fields[2]}.${fields[3]}.runner.jobs"
      # Named .runner.jobs because each line names the runner's SKU, or
      # its labels for a runner with no rate; older .jobs and .sku.jobs
      # files guessed a SKU for any label and aren't reused.
      [[ -f $cache_file ]] && continue
      # Only a complete answer is written to jobs.N, and only a finished
      # run's is cached; a failed lookup leaves a failed.jobs.N marker.
      gh_usage_wait 8
      (
        if gh_usage_gh api --paginate "repos/$fields[1]/actions/runs/$fields[2]/jobs?per_page=100&filter=all" --jq "$GH_USAGE_JOBS_JQ" >"$work_dir/raw.$index" 2>/dev/null
        then
          awk -F '\t' "$GH_USAGE_JOBS_DEDUPE" "$work_dir/raw.$index" >"$work_dir/part.$index" \
            && mv "$work_dir/part.$index" "$work_dir/jobs.$index" \
            && [[ $fields[4] == completed ]] \
            && cp "$work_dir/jobs.$index" "$cache_file.$$" \
            && mv "$cache_file.$$" "$cache_file"
        else
          : >"$work_dir/failed.jobs.$index"
        fi
        : >"$work_dir/finished.$sysparams[pid]"
      ) &
      lookup_pids+=($!)
    done
    gh_usage_wait 0
    (( show_progress )) && print -nu2 $'\r\e[K'

    print -r -- $'meta\tsource\testimate'
    print -r -- "meta${tab}repos${tab}${#repos}"
    print -r -- "meta${tab}active_repos${tab}${#active_repos}"
    print -r -- "meta${tab}runs${tab}${#runs}"
    failures=("$work_dir"/failed.*(N))
    print -r -- "meta${tab}incomplete${tab}$(( failed + ${#failures} ))"
    print -r -- "meta${tab}missing_runs${tab}$missing"
    print -r -- "meta${tab}missing_lookback_runs${tab}$missing_lookback"
    for (( index = 1; index <= $#runs; index++ ))
    do
      [[ -z $runs[index] ]] && continue
      fields=("${(@ps:\t:)runs[index]}")
      cache_file="$cache_dir/${fields[1]//\//__}.${fields[2]}.${fields[3]}.runner.jobs"
      [[ -f $cache_file ]] || cache_file="$work_dir/jobs.$index"
      [[ -f $cache_file ]] || continue
      # A run re-run this month keeps only the jobs that started in it.
      while IFS=$'\t' read -r sku minutes started
      do
        [[ -n $sku && ! $started < $month_start ]] || continue
        if (( ${+GH_USAGE_RATES[$sku]} ))
        then
          print -r -- "item${tab}$fields[1]${tab}$sku${tab}$fields[5]${tab}$minutes${tab}${tab}0${tab}quota"
        else
          print -r -- "item${tab}$fields[1]${tab}$sku${tab}$fields[5]${tab}$minutes${tab}${tab}0${tab}unpriced"
        fi
      done <"$cache_file"
    done
  } always {
    rm -rf "$work_dir"
  }
  return 0
}

# Prints a runner SKU (a GH_USAGE_RATES key) as a short name.
gh_usage_runner_name() {
  case $1 in
    linux) print -rn -- "Linux" ;;
    linux_slim) print -rn -- "Linux 1-core" ;;
    linux_arm) print -rn -- "Linux arm64" ;;
    windows) print -rn -- "Windows" ;;
    windows_arm) print -rn -- "Windows arm64" ;;
    macos) print -rn -- "macOS" ;;
    *) print -rn -- "$1" ;;
  esac
}

# Prints the default terminal view. Takes the amount (charged, or the
# estimate), its projection to month end, the day, the days in the
# cycle, whether to use color, a note (such as "estimate") to add when
# it fits, and the budget in dollars (empty when unset). With a budget,
# the bar is filled for the amount against the budget and marked where
# an even pace through the month would be today, and the line is red
# when the projection passes the budget and green otherwise. Without
# one, the bar is filled for the days so far. Outside a UTF-8 locale it
# uses ASCII. It fits the terminal's width.
gh_usage_render_bar() {
  emulate -L zsh

  local spent="$1" projected="$2" note="$6" budget="$7"
  local -i day=$3 days=$4 use_color=$5
  local -i columns=${COLUMNS:-0}
  (( columns > 0 )) || columns=$(tput cols 2>/dev/null || print 80)
  local fill="█" empty="░" mark="┃" sep="·"
  if [[ ${(L)${LC_ALL:-${LC_CTYPE:-$LANG}}} != *utf-8* && ${(L)${LC_ALL:-${LC_CTYPE:-$LANG}}} != *utf8* ]]
  then
    fill="#" empty="-" mark="|" sep="-"
  fi
  local -A c
  (( use_color )) && c=(reset $'\e[0m' bold $'\e[1m' dim $'\e[2m' green $'\e[32m' red $'\e[31m')

  local tone="" over_text=""
  local -i width filled marker=0 over_budget=0 past_budget=0
  if [[ -n $budget ]]
  then
    # Compared in cents.
    IFS=$'\t' read -r over_budget past_budget <<<"$(awk -v amount="$spent" -v projected="$projected" -v budget="$budget" 'BEGIN {
      b = int(budget * 100 + 0.5)
      printf "%d\t%d\n", (int(amount * 100 + 0.5) > b) ? 1 : 0, (int(projected * 100 + 0.5) > b) ? 1 : 0
    }')"
    tone=${c[green]}
    (( past_budget )) && tone=${c[red]}
    (( over_budget )) && over_text=" +$(gh_usage_money $(awk -v amount="$spent" -v budget="$budget" 'BEGIN { printf "%.2f", amount - budget }')) over"
  fi
  width=$(( columns - 2 - ${#over_text} ))
  (( width > 40 )) && width=40
  (( width < 10 )) && width=10
  if [[ -n $budget ]]
  then
    IFS=$'\t' read -r filled marker <<<"$(awk -v amount="$spent" -v budget="$budget" -v day=$day -v days=$days -v w=$width 'BEGIN {
      if (budget <= 0) { printf "%d\t0\n", (amount > 0) ? w : 0; exit }
      f = amount / budget; if (f > 1) f = 1
      filled = int(f * w + 0.5)
      if (amount > 0 && filled == 0) filled = 1
      marker = int(day / days * w + 0.5); if (marker < 1) marker = 1
      printf "%d\t%d\n", filled, marker
    }')"
  else
    filled=$(( (day * width + days / 2) / days ))
    (( filled < 1 )) && filled=1
  fi

  local bar=""
  local -i i
  for (( i = 1; i <= width; i++ ))
  do
    if (( i == marker ))
    then
      bar+="${c[reset]}${c[bold]}$mark${c[reset]}"
    elif (( i <= filled ))
    then
      bar+="${tone:-${c[bold]}}$fill${c[reset]}"
    else
      bar+="${c[dim]}$empty${c[reset]}"
    fi
  done
  print -r -- "$bar${over_text:+${c[red]}$over_text${c[reset]}}"

  local amount_text="$(gh_usage_money $spent) spent"
  [[ -n $budget ]] && amount_text="$(gh_usage_money $spent) / $(gh_usage_money $budget) spent"
  local -a parts=(
    "$amount_text"
    "day $day of $days"
    "projected $(gh_usage_money $projected) by month end"
  )
  local summary="${parts[1]} $sep ${parts[2]} $sep ${parts[3]}"
  if (( ${#summary} <= columns ))
  then
    if [[ -n $note ]] && (( ${#summary} + ${#note} + 3 <= columns ))
    then
      print -r -- "$tone$summary${c[reset]}${c[dim]} $sep $note${c[reset]}"
    else
      print -r -- "$tone$summary${c[reset]}"
    fi
  else
    local part
    for part in $parts
    do
      print -r -- "$tone$part${c[reset]}"
    done
    [[ -n $note ]] && print -r -- "${c[dim]}$note${c[reset]}"
  fi
  return 0
}

# Prints the report from aggregated lines (gh_usage_aggregate). Takes
# the user, today's date, the number of workflows to show, whether to
# use color and the terminal layout, whether to show the detailed
# terminal report instead of the bar, and the budget in dollars (empty
# when unset).
gh_usage_render() {
  emulate -L zsh

  local user="$1" today="$2"
  local -i top=$3 use_color=$4 tty=$5 details=$6
  local budget="$7"
  local -A meta c
  local -a repo_rows runner_rows workflow_rows excluded_rows fields
  local line minutes_total=0 spend_total=0 net_total=0 tab=$'\t'
  local -a month_names=(January February March April May June July August September October November December)

  if (( use_color ))
  then
    c=(reset $'\e[0m' bold $'\e[1m' dim $'\e[2m'
       green $'\e[32m' red $'\e[1;31m' yellow $'\e[33m' cyan $'\e[36m')
  fi

  while IFS= read -r line
  do
    fields=("${(@ps:\t:)line}")
    case $fields[1] in
      meta) meta[$fields[2]]=$fields[3] ;;
      total) minutes_total=$fields[2] spend_total=$fields[3] net_total=$fields[4] ;;
      repo) repo_rows+=("$line") ;;
      runner) runner_rows+=("$line") ;;
      workflow) workflow_rows+=("$line") ;;
      excluded) excluded_rows+=("$line") ;;
    esac
  done

  local -i year=${today[1,4]} month=$(( 10#${today[6,7]} )) day=$(( 10#${today[9,10]} ))
  local -i days=$(gh_usage_days_in_month $year $month)
  local -i days_left=$(( days - day + 1 ))
  local -i next_month=$(( month % 12 + 1 ))
  local projected=$(gh_usage_projection $spend_total $day $days)
  local used_text=$(gh_usage_money $spend_total) projected_text=$(gh_usage_money $projected)
  # The charged amount, projected at its own daily rate; only the
  # billing report has it.
  local projected_net=$(gh_usage_projection $net_total $day $days)
  local source=${meta[source]}
  (( ${#workflow_rows} > top )) && workflow_rows=("${(@)workflow_rows[1,top]}")

  local -i incomplete=${meta[incomplete]:-0} missing_runs=${meta[missing_runs]:-0}
  local -i missing_lookback=${meta[missing_lookback_runs]:-0} unlisted_repos=${meta[unlisted_repos]:-0}

  if (( ! tty ))
  then
    local rate_list="" key
    for key in ${(ok)GH_USAGE_RATES}
    do
      rate_list+="${rate_list:+, }$key \$${GH_USAGE_RATES[$key]}"
    done
    print -r -- "# gh-usage: billing cycle assumed to be the calendar month; dollars (USD); spend = minutes x the runner's per-minute rate ($rate_list) or the report's gross amount; excluded rows (class paid: larger runners, always billed; public: public repos, free; unpriced: runners with no known rate, net -) don't count toward used"
    print -r -- "user${tab}$user"
    print -r -- "period${tab}$year-${(l:2::0:)month}"
    print -r -- "source${tab}$source"
    print -r -- "used${tab}$(gh_usage_amount $spend_total)"
    print -r -- "minutes${tab}$minutes_total"
    print -r -- "day${tab}$day"
    print -r -- "days_in_cycle${tab}$days"
    print -r -- "days_left${tab}$days_left"
    print -r -- "projected${tab}$(gh_usage_amount $projected)"
    [[ $source == enhanced ]] && print -r -- "net_amount${tab}$net_total"
    [[ $source == enhanced ]] && print -r -- "projected_net${tab}$(gh_usage_amount $projected_net)"
    [[ -n $budget ]] && print -r -- "budget${tab}$(gh_usage_amount $budget)"
    # Failed lookups in the estimate; more than 0 means used is low.
    [[ $source == estimate ]] && print -r -- "incomplete${tab}$incomplete"
    # Runs the runs API's 1,000-per-query cap left out of the estimate.
    [[ $source == estimate ]] && print -r -- "missing_runs${tab}$missing_runs"
    # Runs from the 30 days before the month the cap left out; they only
    # matter if they were re-run this month, so used may be low.
    [[ $source == estimate ]] && print -r -- "missing_lookback_runs${tab}$missing_lookback"
    # Repos in the report that aren't among the user's repos now
    # (deleted, renamed or transferred); their minutes count in used.
    [[ $source == enhanced ]] && print -r -- "unlisted_repos${tab}${meta[unlisted_repos]:-0}"
    # Unknown when the user's private repos couldn't be listed, so
    # public repos' minutes may be counted in used.
    [[ $source == enhanced ]] && print -r -- "repo_visibility${tab}${meta[visibility]:-known}"
    for line in $repo_rows $runner_rows $workflow_rows $excluded_rows
    do
      print -r -- "$line"
    done
    return 0
  fi

  if (( ! details ))
  then
    local note=""
    [[ $source == estimate ]] && note="estimate"
    (( incomplete || missing_runs )) && note="incomplete estimate, too low"
    if [[ $source == enhanced ]]
    then
      gh_usage_render_bar "$net_total" "$projected_net" $day $days $use_color "$note" "$budget"
    else
      gh_usage_render_bar "$spend_total" "$projected" $day $days $use_color "$note" "$budget"
    fi
    return 0
  fi

  local source_text
  case $source in
    enhanced) source_text="GitHub billing usage report" ;;
    estimate) source_text="Estimate from job durations: ${meta[runs]:-0} runs in ${meta[active_repos]:-0} of ${meta[repos]:-0} private repos" ;;
  esac
  local title="GitHub Actions spend for $user, ${month_names[month]} $year"
  if [[ $source == estimate ]]
  then
    (( incomplete || missing_runs )) && title+=" (incomplete estimate)" || title+=" (estimate)"
  fi

  print -r -- "${c[bold]}$title${c[reset]}"
  print -r -- "${c[dim]}Billing cycle assumed to be the calendar month${c[reset]}"
  print
  print -r -- "  Spent       ${c[bold]}$used_text${c[reset]} so far, before the included allowance"
  print -r -- "  Minutes     $(gh_usage_commas $minutes_total)"
  local days_word="days"
  (( days_left == 1 )) && days_word="day"
  print -r -- "  Cycle       Day $day of $days, $days_left $days_word left, resets ${month_names[next_month][1,3]} 1"
  print -r -- "  Projection  ${c[bold]}$projected_text${c[reset]} by month end at the current daily rate"
  [[ $source == enhanced ]] && print -r -- "  Charged     ${c[bold]}$(gh_usage_money $net_total)${c[reset]} after the included allowance, projected $(gh_usage_money $projected_net) by month end"
  [[ -n $budget ]] && print -r -- "  Budget      $(gh_usage_money $budget)"
  print -r -- "  Source      ${c[dim]}$source_text${c[reset]}"
  if (( incomplete ))
  then
    local lookups="lookups"
    (( incomplete == 1 )) && lookups="lookup"
    print -r -- "  ${c[yellow]}Incomplete  $incomplete $lookups to GitHub failed, so the spend above is too low. Run gh-usage again to retry.${c[reset]}"
  fi
  if (( missing_runs ))
  then
    print -r -- "  ${c[yellow]}Incomplete  $(gh_usage_commas $missing_runs) runs weren't listed (GitHub lists at most 1,000 runs per query), so the spend above is too low.${c[reset]}"
  fi
  if (( missing_lookback ))
  then
    print -r -- "  ${c[dim]}$(gh_usage_commas $missing_lookback) runs from the 30 days before the month weren't listed; if any were re-run this month, the spend above may be too low.${c[reset]}"
  fi
  if (( unlisted_repos ))
  then
    local repos_word="repos aren't"
    (( unlisted_repos == 1 )) && repos_word="repo isn't"
    print -r -- "  ${c[dim]}$unlisted_repos $repos_word among your repos now (deleted, renamed or transferred), so their minutes count above.${c[reset]}"
  fi
  if [[ ${meta[visibility]} == unknown ]]
  then
    print -r -- "  ${c[dim]}Couldn't list your private repos, so public repos' free minutes may be counted above.${c[reset]}"
  fi

  # Each table pads its columns to their widest value.
  local -i name_width minutes_width spend_width
  local name money
  if (( ${#repo_rows} ))
  then
    name_width=4 minutes_width=7 spend_width=5
    for line in $repo_rows
    do
      fields=("${(@ps:\t:)line}")
      name=${fields[2]#$user/}
      money=$(gh_usage_money $fields[4])
      (( ${#name} > name_width )) && name_width=${#name}
      (( ${#fields[3]} > minutes_width )) && minutes_width=${#fields[3]}
      (( ${#money} > spend_width )) && spend_width=${#money}
    done
    print
    print -r -- "${c[bold]}By repo${c[reset]}"
    print -r -- "  ${c[dim]}$(printf "%-${name_width}s  %${minutes_width}s  %${spend_width}s" REPO MINUTES SPEND)${c[reset]}"
    for line in $repo_rows
    do
      fields=("${(@ps:\t:)line}")
      printf "  %-${name_width}s  %${minutes_width}s  %${spend_width}s\n" "${fields[2]#$user/}" $fields[3] "$(gh_usage_money $fields[4])"
    done
  fi

  if (( ${#runner_rows} ))
  then
    name_width=6 minutes_width=7 spend_width=5
    for line in $runner_rows
    do
      fields=("${(@ps:\t:)line}")
      name=$(gh_usage_runner_name $fields[2])
      money=$(gh_usage_money $fields[5])
      (( ${#name} > name_width )) && name_width=${#name}
      (( ${#fields[3]} > minutes_width )) && minutes_width=${#fields[3]}
      (( ${#money} > spend_width )) && spend_width=${#money}
    done
    print
    print -r -- "${c[bold]}By runner${c[reset]}"
    print -r -- "  ${c[dim]}$(printf "%-${name_width}s  %${minutes_width}s  %7s  %${spend_width}s" RUNNER MINUTES RATE SPEND)${c[reset]}"
    for line in $runner_rows
    do
      fields=("${(@ps:\t:)line}")
      printf "  %-${name_width}s  %${minutes_width}s  %7s  %${spend_width}s\n" "$(gh_usage_runner_name $fields[2])" $fields[3] "\$$fields[4]" "$(gh_usage_money $fields[5])"
    done
  fi

  if (( ${#workflow_rows} ))
  then
    local -i workflow_width=8
    name_width=4 spend_width=5
    for line in $workflow_rows
    do
      fields=("${(@ps:\t:)line}")
      name=${fields[2]#$user/}
      money=$(gh_usage_money $fields[5])
      (( ${#name} > name_width )) && name_width=${#name}
      (( ${#fields[3]} > workflow_width )) && workflow_width=${#fields[3]}
      (( ${#money} > spend_width )) && spend_width=${#money}
    done
    print
    print -r -- "${c[bold]}Top workflows${c[reset]}"
    print -r -- "  ${c[dim]}$(printf "%-${name_width}s  %-${workflow_width}s  %${spend_width}s" REPO WORKFLOW SPEND)${c[reset]}"
    for line in $workflow_rows
    do
      fields=("${(@ps:\t:)line}")
      printf "  %-${name_width}s  %-${workflow_width}s  %${spend_width}s\n" "${fields[2]#$user/}" "$fields[3]" "$(gh_usage_money $fields[5])"
    done
  fi

  if (( ${#excluded_rows} ))
  then
    local kind
    local -i sku_width=3 excluded_minutes_width=7
    for line in $excluded_rows
    do
      fields=("${(@ps:\t:)line}")
      (( ${#fields[3]} > sku_width )) && sku_width=${#fields[3]}
      (( ${#fields[4]} > excluded_minutes_width )) && excluded_minutes_width=${#fields[4]}
    done
    print
    print -r -- "${c[bold]}Not counted above${c[reset]}"
    print -r -- "  ${c[dim]}$(printf "%-${sku_width}s  %${excluded_minutes_width}s  %9s  %s" SKU MINUTES CHARGED WHY)${c[reset]}"
    for line in $excluded_rows
    do
      fields=("${(@ps:\t:)line}")
      case $fields[2] in
        public) kind="public repo, free" money=$(gh_usage_money $fields[5]) ;;
        unpriced) kind="larger or custom runner, no known rate" money="-" ;;
        *) kind="larger runner, always billed" money=$(gh_usage_money $fields[5]) ;;
      esac
      printf "  %-${sku_width}s  %${excluded_minutes_width}s  %9s  %s\n" "$fields[3]" $fields[4] "$money" "$kind"
    done
  fi

  return 0
}

gh_usage_show() {
  emulate -L zsh

  local -i use_color=1 tty=1 estimate_only=0 top=5 details=0
  local -x GH_USAGE_DEBUG=$GH_USAGE_DEBUG
  while (( $# ))
  do
    case "$1" in
      --details) details=1 ;;
      --verbose) GH_USAGE_DEBUG=1 ;;
      --estimate) estimate_only=1 ;;
      --no-color) use_color=0 ;;
      --top)
        if [[ $2 != <1-> ]]
        then
          echo "$GH_USAGE_USAGE" >&2
          return 1
        fi
        top=$2
        shift
        ;;
      -h|--help)
        echo "$GH_USAGE_USAGE"
        return 0
        ;;
      *)
        echo "$GH_USAGE_USAGE" >&2
        return 1
        ;;
    esac
    shift
  done
  [[ -t 1 && -z $NO_COLOR ]] || use_color=0
  [[ -t 1 ]] || tty=0
  # Progress goes to stderr whenever that's a terminal, even piped, and
  # is cleared before the report.
  local -i show_progress=0
  [[ -t 2 ]] && show_progress=1
  # Debug lines go to a copy of stderr, so the 2>/dev/null on each
  # lookup doesn't hide them.
  local -i debug_fd=0
  local -x GH_USAGE_DEBUG_FD=""
  if [[ -n $GH_USAGE_DEBUG && $GH_USAGE_DEBUG != 0 ]]
  then
    exec {debug_fd}>&2
    GH_USAGE_DEBUG_FD=$debug_fd
  fi
  {
    if ! command -v gh >/dev/null
    then
      print -u2 "gh-usage: gh isn't installed"
      return 1
    fi
    local user
    if ! user=$(gh_usage_gh api user --jq .login 2>/dev/null) || [[ -z $user ]]
    then
      print -u2 "gh-usage: couldn't load your GitHub user from gh. Run gh auth login and try again"
      return 1
    fi

    local today=${GH_USAGE_TODAY:-$(date -u +%Y-%m-%d)}
    local year=${today[1,4]} month=${today[6,7]}
    # The first budget set wins, written as dollars ($1,000.50, 40.,
    # 40); one that isn't a number is reported and skipped.
    local budget="" candidate source_name
    local -a budget_sources=(
      "\$GH_USAGE_BUDGET" "$GH_USAGE_BUDGET"
      "git config gh-usage.budget" "$(git config --get gh-usage.budget 2>/dev/null)"
    )
    for source_name candidate in "${budget_sources[@]}"
    do
      [[ -n $candidate ]] || continue
      budget=${${${candidate//[[:space:],]/}#\$}%.}
      [[ $budget == (<->|<->.<->|.<->) ]] && break
      print -u2 -r -- "gh-usage: ignoring budget '$candidate' from $source_name: not a dollar amount"
      budget=""
    done

    local usage
    local -i fetch_status=1 scope_missing=0
    if (( ! estimate_only ))
    then
      (( show_progress )) && print -nu2 "Reading GitHub's billing report..."
      usage=$(gh_usage_fetch_enhanced "$user" "$year" "$month")
      fetch_status=$?
      (( fetch_status == 2 )) && scope_missing=1
    fi
    if (( fetch_status != 0 ))
    then
      if ! usage=$(gh_usage_fetch_estimate "$year" "$month" $(( 10#${today[9,10]} )) $show_progress)
      then
        (( show_progress )) && print -nu2 $'\r\e[K'
        print -u2 "gh-usage: couldn't load billing or run data from GitHub"
        return 1
      fi
    fi

    (( show_progress )) && print -nu2 $'\r\e[K'
    gh_usage_aggregate <<<"$usage" | gh_usage_render "$user" "$today" $top $use_color $tty $details "$budget"
    # The terminal report says so itself; piped, the incomplete row does,
    # and this tells whoever is watching.
    local -i incomplete=${${(M)${(f)usage}:#meta$'\t'incomplete$'\t'*}##*$'\t'}
    local -i missing_runs=${${(M)${(f)usage}:#meta$'\t'missing_runs$'\t'*}##*$'\t'}
    if (( incomplete && ! tty ))
    then
      local lookups="lookups"
      (( incomplete == 1 )) && lookups="lookup"
      print -u2 "gh-usage: $incomplete $lookups to GitHub failed, so this estimate is incomplete and too low"
    fi
    if (( missing_runs && ! tty ))
    then
      print -u2 "gh-usage: $missing_runs runs weren't listed (GitHub lists at most 1,000 runs per query), so this estimate is incomplete and too low"
    fi
    if (( scope_missing ))
    then
      print -u2 "gh-usage: the billing API needs the user scope, so this spend is an estimate. For exact numbers, run: $GH_USAGE_SCOPE_HINT"
    elif (( fetch_status != 0 && ! estimate_only ))
    then
      print -u2 "gh-usage: billing data isn't available for this account, so this spend is an estimate"
    fi
    return 0
  } always {
    (( debug_fd )) && exec {debug_fd}>&-
  }
}

alias gh-usage="gh_usage_show"
