#!/bin/zsh

# Lists local Node and Python dev servers: port, worktree, branch, its
# PR when the worktree's HEAD is a PR's head, the PR's draft/ready state
# and checks, the latest commit and a URL. A detached worktree (an
# agent's) shows the branch of the open PR on its HEAD, else a local or
# remote branch at HEAD, else its short SHA marked "(detached)". Inside
# a git repo it shows the
# servers running from that repo's worktrees, sorted by PR number, with
# rows without an open PR last. Outside one it lists every server by
# port, with the PR columns only when -R names a repo. On a terminal it
# clears the screen, leads with the worktree, sorts PRs by how close they
# are to merging, and fits the screen width: the port links to its URL,
# and the commit shrinks or goes, then the branch shrinks, before the
# worktree is clipped. There it
# also shows whether each PR is rebased and curated, and who it's
# waiting on, with PRs waiting on you first. --wide keeps every column,
# and --watch redraws the table every 60 seconds, or every N with
# --watch N, fetching base branches at most every 5 minutes. Each server
# shows its lowest port; its other ports show too, unless above 9999
# (Vite's HMR and devtools sockets).

DEVPORTS_USAGE="Usage: devports [-R owner/repo] [--no-pr] [--no-color] [--no-clear] [--wide] [--watch [seconds]]"

# Prints owner/repo for a GitHub remote URL, either SSH or HTTPS.
devports_github_repo() {
  local remote_url="$1"

  remote_url="${${remote_url%/}%.git}"
  remote_url="${remote_url/#https:\/\/*@github.com/https://github.com}"
  case "$remote_url" in
    git@github.com:*/*) printf "%s" "${remote_url#git@github.com:}" ;;
    ssh://git@github.com/*/*) printf "%s" "${remote_url#ssh://git@github.com/}" ;;
    https://github.com/*/*) printf "%s" "${remote_url#https://github.com/}" ;;
    *) return 1 ;;
  esac
}

# Prints the absolute common git directory a path's worktree belongs to,
# which is the same for every worktree of one repo.
devports_git_common_dir() {
  local directory="$1"
  local common_dir

  [[ -n $directory ]] || return 1
  common_dir=$(git -C "$directory" rev-parse --git-common-dir 2>/dev/null) || return 1
  [[ $common_dir == /* ]] || common_dir="$directory/$common_dir"
  printf "%s" "${common_dir:A}"
}

# Prints text cut to a width, ending in the ellipsis when it was cut.
devports_clip() {
  local text="$1"
  local -i width=$2
  local ellipsis="$3"

  (( ${#text} > width )) && text="${text[1,width-${#ellipsis}]}$ellipsis"
  printf "%s" "$text"
}


# Prints the table, header first. Takes show_pr, use_color, tty, fit,
# cols, repo, repo_common_dir, main_worktree, the remote that points at
# repo (empty for none) and whether to fetch the PRs' base branches from
# it, and returns 1 when the GitHub lookup failed, after printing the
# table without PR details.
devports_table() {
  emulate -L zsh

  local -i show_pr=$1 use_color=$2 tty=$3 fit=$4 cols=$5
  local repo="$6" repo_common_dir="$7" main_worktree="$8" remote="$9"
  local -i do_fetch=${10:-1}
  local -i failed=0

  # Empty when color is off, so the same printf serves both modes.
  local -A c
  if (( use_color ))
  then
    c=(reset $'\e[0m' bold $'\e[1m' dim $'\e[2m' uline $'\e[4m'
       green $'\e[32m' red $'\e[1;31m' yellow $'\e[33m' cyan $'\e[36m')
  fi

  # One GraphQL query maps head SHA -> PR label, matching on the exact
  # head SHA (not `--search <sha>`, which also hits any PR that merely
  # contains the commit, e.g. a PR stacked on top). Open PRs win over
  # merged ones, and carry draft/ready, their base branch (for a stacked
  # PR, the PR below it) and a one-word check summary: fail beats running
  # beats pass; no checks at all leaves it blank. Each check counts by its
  # latest run on the head (per workflow and name, or per status context),
  # since the rollup keeps superseded runs too. SKIPPED and NEUTRAL runs
  # decide only when the check has no other run, and a latest run that
  # was cancelled (job timeouts included) counts as running within 5
  # minutes of completing, and as fail after, unless a newer skipped or
  # neutral run superseded it. On a terminal, CURATED
  # needs the curated label and the viewer's newest curate-commits
  # comment naming the head (no such comment leaves it blank, since not
  # every repo curates), and NEXT reads the body's latest /code-review
  # line on the head and whether the base branch has GitHub workflows.
  # Review lines count only under `## Status`, outside fenced code and
  # matched to the end of the line, the same rules as tech-lead's
  # pr-status.sh.
  # REBASED compares each open PR with its base branch's tip on the
  # remote for repo, so just those branches are fetched, without ever
  # prompting for credentials.
  local -i show_review=$(( tty && show_pr ))
  local -A prs pr_states pr_bases pr_branches pr_checks pr_curated pr_verdicts pr_workflows
  local line pulls
  local -a fields
  if (( show_pr ))
  then
    if pulls=$(gh api graphql -f owner="${repo%%/*}" -f name="${repo#*/}" -f query='
      query($owner: String!, $name: String!) {
        viewer { login }
        repository(owner: $owner, name: $name) {
          merged: pullRequests(states: MERGED, first: 100, orderBy: {field: CREATED_AT, direction: DESC}) {
            nodes { number headRefOid }
          }
          open: pullRequests(states: OPEN, first: 100, orderBy: {field: CREATED_AT, direction: DESC}) {
            nodes {
              number headRefOid headRefName isDraft baseRefName body
              baseRef { target { ... on Commit { tree { entries { name type object { ... on Tree { entries { name type } } } } } } } }
              labels(first: 20) { nodes { name } }
              comments(last: 100) { nodes { author { login } body } }
              commits(last: 1) { nodes { commit { statusCheckRollup { contexts(first: 100) {
                nodes {
                  __typename
                  ... on CheckRun { name status conclusion startedAt completedAt checkSuite { workflowRun { workflow { name } } } }
                  ... on StatusContext { context state createdAt }
                }
              } } } } }
            }
          }
        }
      }' --jq '
      def ts: if . == null or . == "" or startswith("0001-") then null else . end;
      .data.viewer.login as $me
      | (.data.repository.merged.nodes[] | "merged \(.headRefOid) \(.number)"),
      (.data.repository.open.nodes[] | .headRefOid as $head
      | ([.commits.nodes[0].commit.statusCheckRollup.contexts.nodes[]?
          | {k: (if .__typename == "StatusContext" then "s:\(.context)"
                 else "c:\(.checkSuite.workflowRun.workflow.name // "")\u001f\(.name)" end),
             t: ((if .__typename == "StatusContext" then (.createdAt | ts) // (.startedAt | ts)
                  else (.startedAt | ts) // (.completedAt | ts) end) // "9999"),
             v: (if .__typename == "StatusContext" then .state
                 elif .status != "COMPLETED" then "PENDING"
                 else (.conclusion // "") end),
             r: ((.completedAt | ts) as $t | $t != null and (now - ($t | fromdateiso8601)) < 300)}]
        | group_by(.k)
        | map(max_by(.t) as $newest
              | (map(select(.v | IN("SKIPPED","NEUTRAL") | not)) | if length > 0 then max_by(.t) else null end) as $real
              | if $real == null then $newest
                elif $real.v == "CANCELLED" and ($newest.v | IN("SKIPPED","NEUTRAL")) and $newest.t > $real.t then $newest
                else $real end
              | if .v == "CANCELLED" then (if .r then "PENDING" else "FAILURE" end) else .v end
              | if IN("SUCCESS","NEUTRAL","SKIPPED") then "pass"
                elif IN("PENDING","EXPECTED","") then "running"
                else "fail" end)) as $c
      | ([.comments.nodes[] | select(.author.login == $me and ((.body | split("\n")[0] | rtrimstr("\r")) == "<!-- curate-commits -->"))] | last | .body // ""
         | [capture("Curated for main at (?<sha>[0-9a-f]{7,40})\\.").sha] | first // "") as $curated_sha
      | ([.labels.nodes[].name] | index("curated")) as $labeled
      | ((.body // "") | gsub("\r"; "") | split("\n")
          | reduce .[] as $l ({in: false, fence: null, lines: []};
              if .fence != null then
                (($l | capture("^ {0,3}(?<f>`+|~+)\\s*$") | .f) // "") as $f
                | .fence as $open
                | if ($f | startswith($open.c)) and ($f | length) >= $open.n
                  then .fence = null else . end
              elif ($l | test("^ {0,3}(```|~~~)")) then
                ($l | capture("^ {0,3}(?<f>`+|~+)") | .f) as $f
                | .fence = {c: $f[0:1], n: ($f | length)}
              elif ($l | test("^#{1,2}(\\s|$)")) then
                .in = ($l | test("^##\\s+Status\\s*$"; "i"))
              elif .in then .lines += [$l]
              else . end)
          | [.lines[] | capture("^\\s*- /code-review( \\(agent [^)]+\\))?: (?<v>approved|changes requested|blockers) on (?<sha>[0-9a-f]{7,40})\\.?\\s*$"; "i")
             | select(.sha | ascii_downcase | . as $sha | $head | ascii_downcase | startswith($sha)) | .v | ascii_downcase | gsub(" "; "-")]
          | last // "none") as $verdict
      | "open \($head) \(.number) \(if .isDraft then "draft" else "ready" end) \(.baseRefName) \(.headRefName) \(if ($curated_sha | length) == 0 then "none" elif $labeled != null and ($head | startswith($curated_sha)) then "yes" else "no" end) \($verdict) \(if ([.baseRef.target.tree.entries[]? | select(.name == ".github" and .type == "tree") | .object.entries[]? | select(.name == "workflows" and .type == "tree")] | length) > 0 then "workflows" else "none" end) \(if ($c | index("fail")) then "fail" elif ($c | index("running")) then "running" elif ($c | length) > 0 then "pass" else "" end)")' 2>/dev/null)
    then
      for line in ${(f)pulls}
      do
        fields=(${=line})
        if [[ $fields[1] == merged ]]
        then
          prs[$fields[2]]="merged #$fields[3]"
          continue
        fi
        prs[$fields[2]]="#$fields[3]"
        pr_states[$fields[2]]=$fields[4]
        pr_bases[$fields[2]]=$fields[5]
        pr_branches[$fields[2]]=$fields[6]
        pr_curated[$fields[2]]=$fields[7]
        pr_verdicts[$fields[2]]=$fields[8]
        pr_workflows[$fields[2]]=$fields[9]
        pr_checks[$fields[2]]=$fields[10]
      done
      if (( show_review && do_fetch )) && [[ -n $remote ]] && (( ${#pr_bases} ))
      then
        local base
        local -a refspecs
        for base in ${(u)pr_bases}
        do
          refspecs+=("+refs/heads/$base:refs/remotes/$remote/$base")
        done
        GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND=${GIT_SSH_COMMAND:-ssh -o BatchMode=yes} \
          git fetch --quiet --no-tags "$remote" $refspecs 2>/dev/null
      fi
    else
      failed=1
    fi
  fi

  # Each listening port becomes a record: port, worktree, head SHA,
  # commit subject, cwd and branch, split on the unit separator.
  local -a records refs
  local -A seen
  local pid cwd port root name sha subject record branch ref
  local -i listed
  for pid in ${(f)"$(lsof -nP -iTCP -sTCP:LISTEN 2>/dev/null | awk 'tolower($1) ~ /node|python/ {print $2}' | sort -u)"}
  do
    cwd=$(lsof -a -p $pid -d cwd -Fn 2>/dev/null | sed -n 's/^n//p')
    # An unreadable cwd would make git fall back to $PWD, so skip the pid.
    [[ -n $cwd ]] || continue
    if [[ -n $repo_common_dir ]] && [[ $(devports_git_common_dir "$cwd") != "$repo_common_dir" ]]
    then
      continue
    fi
    root=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null)
    name=${root:t}
    [[ -z $root ]] && name=${cwd:t}
    [[ -n $main_worktree && $root == "$main_worktree" ]] && name="main checkout"
    sha=$(git -C "$cwd" rev-parse HEAD 2>/dev/null)
    subject=$(git -C "$cwd" log -1 --format=%s 2>/dev/null)
    # A detached HEAD (agents' worktrees) has no branch of its own, and
    # its SHA tells the user nothing. Name the open PR whose head it is,
    # else a branch at HEAD (local first, then the PR remote's, then any
    # remote's, without refs/remotes/<remote>/), else the short SHA.
    branch=$(git -C "$cwd" symbolic-ref -q --short HEAD 2>/dev/null)
    if [[ -z $branch && -n $sha ]]
    then
      branch=${pr_branches[$sha]}
      if [[ -z $branch ]]
      then
        refs=(${(f)"$(git -C "$cwd" branch -a --points-at HEAD --format='%(refname)' 2>/dev/null)"})
        refs=(${refs:#refs/remotes/*/HEAD})
        ref=${${(M)refs:#refs/heads/*}[1]}
        [[ -z $ref && -n $remote ]] && ref=${${(M)refs:#refs/remotes/$remote/*}[1]}
        [[ -z $ref ]] && ref=${${(M)refs:#refs/remotes/*}[1]}
        case $ref in
          refs/heads/*) branch=${ref#refs/heads/} ;;
          refs/remotes/*) branch=${ref#refs/remotes/*/} ;;
          *) branch="$(git -C "$cwd" rev-parse --short HEAD 2>/dev/null) (detached)" ;;
        esac
      fi
    fi
    [[ -n $branch ]] || branch=-
    listed=0
    for port in ${(f)"$(lsof -nP -a -p $pid -iTCP -sTCP:LISTEN 2>/dev/null | awk 'NR>1 {sub(/.*:/, "", $9); print $9}' | sort -un)"}
    do
      # A server's own port is its pid's lowest. Vite's HMR and devtools
      # sockets are extra ports above 9999 on the same pid, so skip those,
      # but keep a server that only listens above 9999.
      (( listed && port > 9999 )) && continue
      listed=1
      [[ -n ${seen[$port]} ]] && continue
      seen[$port]=1
      records+=("$port"$'\x1f'"$name"$'\x1f'"$sha"$'\x1f'"$subject"$'\x1f'"$cwd"$'\x1f'"$branch")
    done
  done

  # Off a terminal every column keeps a fixed width and its old order, so
  # scripts get a stable layout; the branch, added later, comes last,
  # after a URL padded to its widest. On one, the worktree and branch
  # lead, each column is as wide as its widest value (the branch at most
  # 40), and the port links to its URL. To fit the screen the commit
  # shrinks to 18, then goes, then the branch shrinks to 12, and last the
  # worktree is clipped; --wide keeps every column and adds the URL.
  # fixed_width is everything before the commit, with spaces. Off a
  # terminal a "merged #NNNNN" label overflows its 12-wide cell; that's
  # left alone, since scripts parse that layout.
  local -i name_width=26 branch_width=0 port_width=6 pr_width=12 commit_width=46 show_commit=1 fixed_width cut
  local -i show_url=$(( ! fit ))
  local ellipsis=""
  if (( tty ))
  then
    # Without a UTF-8 locale, … counts as 3 columns; use ... to match.
    ellipsis="…"
    (( ${#ellipsis} == 1 )) || ellipsis="..."
    name_width=8 branch_width=6 port_width=4 pr_width=2 commit_width=6
    for record in $records
    do
      fields=("${(@ps:\x1f:)record}")
      (( ${#fields[1]} > port_width )) && port_width=${#fields[1]}
      (( ${#fields[2]} > name_width )) && name_width=${#fields[2]}
      (( ${#fields[6]} > branch_width )) && branch_width=${#fields[6]}
      line=${prs[$fields[3]]:--}
      (( ${#line} > pr_width )) && pr_width=${#line}
      (( ${#fields[4]} > commit_width )) && commit_width=${#fields[4]}
    done
    (( commit_width > 46 )) && commit_width=46
    (( branch_width > 40 )) && branch_width=40
    if (( fit ))
    then
      fixed_width=$(( name_width + 1 + branch_width + 1 + port_width + (show_pr ? pr_width + 16 : 0) + 23 * show_review ))
      if (( cols - fixed_width - 1 >= 18 ))
      then
        (( fixed_width + 1 + commit_width > cols )) && commit_width=$(( cols - fixed_width - 1 ))
      else
        show_commit=0
        if (( fixed_width > cols && branch_width > 12 ))
        then
          cut=$(( fixed_width - cols ))
          (( cut > branch_width - 12 )) && cut=$(( branch_width - 12 ))
          (( branch_width -= cut, fixed_width -= cut ))
        fi
        (( fixed_width > cols )) && name_width=$(( name_width - fixed_width + cols ))
        (( name_width < 4 )) && name_width=4
      fi
    fi
  fi

  local header port_head name_head branch_head
  local -i url_width=0
  port_head=$(printf "%-${port_width}s" PORT)
  name_head=$(printf "%-${name_width}s" "$(devports_clip WORKTREE $name_width "$ellipsis")")
  if (( tty ))
  then
    branch_head=$(printf "%-${branch_width}s" BRANCH)
    header="$name_head $branch_head $port_head"
  else
    header="$port_head $name_head"
    url_width=22
  fi
  (( show_pr )) && header+=$(printf " %-${pr_width}s %-6s %-7s" PR STATUS CHECKS)
  (( show_review )) && header+=' REBASED CURATED NEXT  '
  (( show_commit )) && header+=$(printf " %-${commit_width}s" COMMIT)
  (( show_url )) && header+=$(printf " %-${url_width}s" URL)
  (( tty )) || header+=" BRANCH"
  print -r -- "${c[bold]}$header${c[reset]}"

  local pr key group state checks behind next url row_color row
  local port_col name_col branch_col url_col commit_col pr_col state_col checks_col rebased_col curated_col next_col
  for record in $records
  do
    fields=("${(@ps:\x1f:)record}")
    port=$fields[1] name=$fields[2] sha=$fields[3] subject=$fields[4] cwd=$fields[5] branch=$fields[6]
    url="http://localhost:$port"
    url_col=$(printf "%-${url_width}s" "$url")

    port_col=$(printf "%-${port_width}s" $port)
    # Without the URL column, the port links to it (OSC 8) instead.
    (( ! show_url && use_color )) && port_col=$'\e]8;;'"$url"$'\e\\'"$port"$'\e]8;;\e\\'"${port_col#$port}"
    name_col=$(printf "%-${name_width}s" "$(devports_clip "$name" $name_width "$ellipsis")")
    commit_col=$(printf "%-${commit_width}s" "$(devports_clip "$subject" $commit_width "$ellipsis")")
    if (( tty ))
    then
      branch_col=$(printf "%-${branch_width}s" "$(devports_clip "$branch" $branch_width "$ellipsis")")
      row="$name_col $branch_col $port_col"
    else
      row="$port_col $name_col"
      branch_col=$branch
    fi

    if (( ! show_pr ))
    then
      (( show_commit )) && row+=" $commit_col"
      (( show_url )) && row+=" $url_col"
      (( tty )) || row+=" $branch_col"
      printf '0 %06d %05d\t%s\n' 0 $port "$row"
      continue
    fi

    pr=${prs[$sha]:--}
    state=${pr_states[$sha]}
    checks=${pr_checks[$sha]}
    # Who an open PR waits on: Agents until the latest /code-review line
    # on its head approves. An approved draft waits on You (the user's
    # local look and OK, after which the lead marks it ready just before
    # the merge) when it's curated on its head or has no curate mark at
    # all (not every repo curates), and on Agents when its curation is
    # stale. A ready, approved PR waits on CI while its checks run or
    # fail, and once they pass on You (the merge), or on Agents if its
    # curation is stale. With no checks yet it's CI when the base branch
    # has GitHub workflows (they haven't registered), else as if they
    # passed. The same rule as tech-lead's pr-status.sh.
    next=
    if (( show_review )) && [[ $pr == \#* ]]
    then
      if [[ ${pr_verdicts[$sha]} != approved ]]
      then
        next=Agents
      elif [[ $state == draft ]]
      then
        next=You
        [[ ${pr_curated[$sha]} == no ]] && next=Agents
      elif [[ $checks == (running|fail) ]]
      then
        next=CI
      elif [[ $checks == pass || ${pr_workflows[$sha]} != workflows ]]
      then
        next=You
        [[ ${pr_curated[$sha]} == no ]] && next=Agents
      else
        next=CI
      fi
    fi

    # Sort key: on a terminal, a readiness group (PRs waiting on you,
    # then ready before draft, then pass or no checks, running, fail; no
    # open PR last); then the open PR number, else a large number so "-"
    # and merged rows sort last; then the port.
    key=999999
    group=0
    if [[ $pr == \#* ]]
    then
      key=${pr#\#}
      if (( tty ))
      then
        group=1
        [[ $checks == running ]] && group=2
        [[ $checks == fail ]] && group=3
        [[ $state == draft ]] && (( group += 3 ))
        [[ $next == You ]] && group=0
      fi
    else
      (( tty )) && group=7
    fi

    # Pad each field first, then wrap it in color, so the escape codes
    # never count toward the column widths. On a terminal the values are
    # title-cased.
    pr_col=$(printf "%-${pr_width}s" $pr)
    if (( tty ))
    then
      state_col=$(printf '%-6s' "${(C)state}")
      checks_col=$(printf '%-7s' "${(C)checks}")
    else
      state_col=$(printf '%-6s' "$state")
      checks_col=$(printf '%-7s' "$checks")
    fi
    row_color=
    if [[ $pr == \#* ]]
    then
      pr_col="${c[cyan]}$pr_col${c[reset]}"
      case $state in
        ready) state_col="${c[green]}$state_col${c[reset]}" ;;
        draft) state_col="${c[dim]}$state_col${c[reset]}" ;;
      esac
      case $checks in
        pass) checks_col="${c[green]}$checks_col${c[reset]}" ;;
        fail) checks_col="${c[red]}$checks_col${c[reset]}" ;;
        running) checks_col="${c[yellow]}$checks_col${c[reset]}" ;;
      esac
      url_col="${c[uline]}$url${c[reset]}${url_col#$url}"
    else
      row_color=${c[dim]}
    fi
    # Yes when the head has every commit on its base's tip; blank when
    # no remote points at repo, the base isn't on it, or the row has no
    # open PR.
    rebased_col=$(printf '%-7s' "")
    if (( show_review )) && [[ -n $remote && $pr == \#* ]] && behind=$(git -C "$cwd" rev-list --count "$sha..$remote/${pr_bases[$sha]}" 2>/dev/null)
    then
      if (( behind == 0 ))
      then
        rebased_col="${c[green]}$(printf '%-7s' Yes)${c[reset]}"
      else
        rebased_col="${c[red]}$(printf '%-7s' No)${c[reset]}"
      fi
    fi
    # Yes when labeled curated and the newest curate comment names the
    # head; No when that comment is stale or the label is gone; "-" when
    # it was never curated.
    curated_col=$(printf '%-7s' "")
    case ${pr_curated[$sha]} in
      yes) curated_col="${c[green]}$(printf '%-7s' Yes)${c[reset]}" ;;
      no) curated_col="${c[red]}$(printf '%-7s' No)${c[reset]}" ;;
      none) curated_col="${c[dim]}$(printf '%-7s' -)${c[reset]}" ;;
    esac
    next_col=$(printf '%-6s' "$next")
    case $next in
      You) next_col="${c[bold]}${c[cyan]}$next_col${c[reset]}" ;;
      CI) [[ $checks == fail ]] && next_col="${c[red]}$next_col${c[reset]}" || next_col="${c[yellow]}$next_col${c[reset]}" ;;
    esac
    row+=" $pr_col $state_col $checks_col"
    (( show_review )) && row+=" $rebased_col $curated_col $next_col"
    (( show_commit )) && row+=" $commit_col"
    (( show_url )) && row+=" $url_col"
    (( tty )) || row+=" $branch_col"
    printf '%d %06d %05d\t%s%s%s\n' $group $key $port "$row_color" "$row" "${row_color:+${c[reset]}}"
  done | sort -k1,1n -k2,2n -k3,3n | cut -f2-

  return failed
}

devports_list() {
  emulate -L zsh

  local show_pr=1
  local use_color=1
  local tty=1
  local fit=1
  local clear=1
  local watch=0
  local interval=60
  local repo=""
  local repo_common_dir=""
  local main_worktree=""
  local remote=""

  while (( $# ))
  do
    case "$1" in
      -R)
        if (( $# < 2 )) || [[ -z $2 ]]
        then
          echo "$DEVPORTS_USAGE" >&2
          return 1
        fi
        repo="$2"
        shift
        ;;
      --no-pr) show_pr=0 ;;
      --no-color) use_color=0 ;;
      --no-clear) clear=0 ;;
      --wide) fit=0 ;;
      --watch)
        watch=1
        if [[ $2 == <1-> ]]
        then
          interval=$2
          shift
        fi
        ;;
      -h|--help)
        echo "$DEVPORTS_USAGE"
        return 0
        ;;
      *)
        echo "$DEVPORTS_USAGE" >&2
        return 1
        ;;
    esac
    shift
  done
  [[ -t 1 && -z $NO_COLOR ]] || use_color=0
  [[ -t 1 ]] || tty=0 fit=0 clear=0
  if (( watch && ! tty ))
  then
    print -u2 "devports: --watch needs a terminal"
    return 1
  fi

  # Inside a repo, only its worktrees' servers are listed, and its origin
  # names the GitHub repo unless -R says otherwise. REBASED uses the
  # remote whose URL names that repo, if any.
  local candidate
  if repo_common_dir=$(devports_git_common_dir "$PWD")
  then
    main_worktree=$(git worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')
    [[ -z $repo ]] && repo=$(devports_github_repo "$(git remote get-url origin 2>/dev/null)")
    for candidate in ${(f)"$(git remote 2>/dev/null)"}
    do
      if [[ ${(L)$(devports_github_repo "$(git remote get-url "$candidate" 2>/dev/null)")} == ${(L)repo} ]]
      then
        remote=$candidate
        break
      fi
    done
  fi
  [[ -z $repo ]] && show_pr=0

  local warning="devports: couldn't load PRs for $repo from gh, so the PR columns are empty"
  if (( ! tty ))
  then
    devports_table $show_pr $use_color 0 0 0 "$repo" "$repo_common_dir" "$main_worktree" "$remote" || print -u2 "$warning"
    return 0
  fi

  # On a terminal the table is built first and then drawn in one go, so
  # the screen isn't blank while GitHub answers. Home and erase, not
  # \e[3J, so scrollback survives.
  local -i cols
  local table
  if (( ! watch ))
  then
    cols=${COLUMNS:-$(tput cols 2>/dev/null)}
    (( cols > 0 )) || cols=80
    table=$(devports_table $show_pr $use_color 1 $fit $cols "$repo" "$repo_common_dir" "$main_worktree" "$remote")
    local -i failed=$?
    (( clear )) && print -n $'\e[H\e[2J'
    print -r -- "$table"
    (( failed )) && print -u2 "$warning"
    return 0
  fi

  # --watch redraws every interval until Ctrl-C or SIGTERM, which only
  # sets a flag (and stops the sleep or lookup), so the cursor always
  # comes back. The sleep runs in the background so a signal ends the
  # wait at once. Base branches are fetched on the first tick and then
  # about every 5 minutes. A failed lookup keeps the last good table and
  # says so.
  local last_table updated note dim reset
  local -i stop=0 tick=0 do_fetch sleeper
  local -i fetch_every=$(( (300 + interval - 1) / interval ))
  setopt no_monitor no_notify
  (( use_color )) && dim=$'\e[2m' reset=$'\e[0m'
  trap 'stop=1' INT TERM
  print -n $'\e[?25l'
  {
    while (( ! stop ))
    do
      cols=${COLUMNS:-$(tput cols 2>/dev/null)}
      (( cols > 0 )) || cols=80
      # Counted out here, since the table is built in a subshell.
      do_fetch=$(( tick % fetch_every == 0 ))
      (( tick++ ))
      if table=$(devports_table $show_pr $use_color 1 $fit $cols "$repo" "$repo_common_dir" "$main_worktree" "$remote" $do_fetch 2>/dev/null)
      then
        last_table=$table
        updated=$(date +%H:%M:%S)
        note=
      else
        (( stop )) && break
        [[ -z $last_table ]] && last_table=$table updated=$(date +%H:%M:%S)
        note=". Last update failed"
      fi
      (( clear )) && print -n $'\e[H\e[2J'
      print -r -- "$last_table"
      print -r -- "${dim}Updated $updated, every ${interval}s$note$reset"
      (( stop )) && break
      sleep $interval &
      sleeper=$!
      wait $sleeper
      kill $sleeper 2>/dev/null
      sleeper=0
    done
  } always {
    (( sleeper )) && kill $sleeper 2>/dev/null
    print -n $'\e[?25h'
  }
  return 0
}

alias devports="devports_list"
