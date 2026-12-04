#!/bin/zsh

# Lists local Node and Python dev servers: port, worktree, its PR when
# the worktree's HEAD is a PR's head, the PR's draft/ready state and
# checks, the latest commit and a URL. Inside a git repo it shows the
# servers running from that repo's worktrees, sorted by PR number, with
# rows without an open PR last. Outside one it lists every server by
# port, without the PR columns. On a terminal it clears the screen,
# sorts PRs by how close they are to merging, and fits the screen width:
# the port links to its URL, the worktree shows in the PR column of rows
# without an open PR, and the commit shrinks or goes. There it also shows
# whether each PR is rebased on its base. --wide keeps every column.

DEVPORTS_USAGE="Usage: devports [-R owner/repo] [--no-pr] [--no-color] [--no-clear] [--wide]"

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

devports_list() {
  emulate -L zsh

  local show_pr=1
  local use_color=1
  local tty=1
  local fit=1
  local clear=1
  local repo=""
  local repo_common_dir=""
  local main_worktree=""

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

  # Inside a repo, only its worktrees' servers are listed, and its origin
  # names the GitHub repo unless -R says otherwise.
  if repo_common_dir=$(devports_git_common_dir "$PWD")
  then
    main_worktree=$(git worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')
    [[ -z $repo ]] && repo=$(devports_github_repo "$(git remote get-url origin 2>/dev/null)")
  fi
  [[ -z $repo ]] && show_pr=0

  # Empty when color is off, so the same printf serves both modes.
  local -A c
  if (( use_color ))
  then
    c=(reset $'\e[0m' bold $'\e[1m' dim $'\e[2m' uline $'\e[4m'
       green $'\e[32m' red $'\e[1;31m' yellow $'\e[33m' cyan $'\e[36m')
  fi

  # Map head SHA -> PR label, matching on the exact head SHA (not
  # `--search <sha>`, which also hits any PR that merely contains the
  # commit, e.g. a PR stacked on top). Open PRs win over merged ones, and
  # carry draft/ready and a one-word check summary: fail beats running
  # beats pass; no checks at all leaves it blank. They also carry their
  # base branch, which for a stacked PR is the PR below it.
  local -A prs pr_states pr_bases pr_checks
  local line merged_prs open_prs
  local -a fields
  if (( show_pr ))
  then
    if ! merged_prs=$(gh pr list -R "$repo" --state merged --limit 100 --json number,headRefOid --jq '.[] | "\(.headRefOid) merged #\(.number)"' 2>/dev/null)
    then
      print -u2 "devports: couldn't load PRs for $repo from gh, so the PR columns are empty"
    fi
    for line in ${(f)merged_prs}
    do
      prs[${line%% *}]=${line#* }
    done
    open_prs=$(gh pr list -R "$repo" --state open --limit 200 --json number,headRefOid,isDraft,baseRefName,statusCheckRollup --jq '
      .[] | [.statusCheckRollup[]? | if .__typename == "StatusContext"
        then (if .state == "SUCCESS" then "pass" elif (.state == "PENDING" or .state == "EXPECTED") then "running" else "fail" end)
        else (if .status != "COMPLETED" then "running" elif (.conclusion == "SUCCESS" or .conclusion == "NEUTRAL" or .conclusion == "SKIPPED") then "pass" else "fail" end)
        end] as $c
      | "\(.headRefOid) #\(.number) \(if .isDraft then "draft" else "ready" end) \(.baseRefName) \(if ($c | index("fail")) then "fail" elif ($c | index("running")) then "running" elif ($c | length) > 0 then "pass" else "" end)"' 2>/dev/null)
    for line in ${(f)open_prs}
    do
      fields=(${=line})
      prs[$fields[1]]=$fields[2]
      pr_states[$fields[1]]=$fields[3]
      pr_bases[$fields[1]]=$fields[4]
      pr_checks[$fields[1]]=$fields[5]
    done
  fi

  # On a terminal, REBASED compares each open PR with its base branch's
  # tip on origin, so fetch it once first.
  local -i show_rebased=$(( tty && show_pr ))
  (( show_rebased )) && git fetch --quiet origin 2>/dev/null

  # Off a terminal, or with --wide, every column keeps its full width so
  # scripts get a stable layout. On one, the port links to its URL and,
  # with PR columns, the worktree moves into the PR column; then the
  # commit shrinks to 18 and goes. fixed_width is everything before the
  # commit, with spaces.
  local -i name_width=26 pr_width=12 commit_width=46 show_commit=1 cols
  local -i show_url=$(( ! fit )) show_name=$(( ! fit || ! show_pr ))
  local -i fixed_width=$(( show_pr ? 38 + 11 * show_rebased : 33 ))
  local ellipsis=""
  if (( fit ))
  then
    cols=${COLUMNS:-$(tput cols 2>/dev/null)}
    (( cols > 0 )) || cols=80
    # Without a UTF-8 locale, … counts as 3 columns; use ... to match.
    ellipsis="…"
    (( ${#ellipsis} == 1 )) || ellipsis="..."
    (( show_pr )) && pr_width=16
    (( fixed_width + 47 > cols )) && commit_width=$(( cols - fixed_width - 1 ))
    if (( commit_width < 18 ))
    then
      show_commit=0
      (( ! show_pr && fixed_width > cols )) && name_width=$(( cols - 7 ))
      (( name_width < 8 )) && name_width=8
    fi
  fi

  local header
  header=$(printf '%-6s' PORT)
  (( show_name )) && header+=$(printf " %-${name_width}s" WORKTREE)
  (( show_pr )) && header+=$(printf " %-${pr_width}s %-6s %-7s" PR STATUS CHECKS)
  (( show_rebased )) && header+=$(printf ' %-10s' REBASED)
  (( show_commit )) && header+=$(printf " %-${commit_width}s" COMMIT)
  (( show_url )) && header+=" URL"
  # Home and erase, not \e[3J, so scrollback survives.
  (( clear )) && print -n $'\e[H\e[2J'
  print -r -- "${c[bold]}$header${c[reset]}"

  local -A seen
  local pid cwd port root name sha subject pr key group state checks behind
  local port_col name_col commit_col pr_col state_col checks_col rebased_col url row_color row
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
    for port in ${(f)"$(lsof -nP -a -p $pid -iTCP -sTCP:LISTEN 2>/dev/null | awk 'NR>1 {sub(/.*:/, "", $9); print $9}' | sort -un)"}
    do
      [[ -n ${seen[$port]} ]] && continue
      seen[$port]=1
      # Vite's HMR and devtools sockets sit on high ports; skip them.
      (( port > 9999 )) && continue
      url="http://localhost:$port"

      port_col=$(printf '%-6s' $port)
      # Without the URL column, the port links to it (OSC 8) instead.
      (( ! show_url && use_color )) && port_col=$'\e]8;;'"$url"$'\e\\'"$port"$'\e]8;;\e\\'"${port_col#$port}"
      name_col=$(printf "%-${name_width}s" "$(devports_clip "$name" $name_width "$ellipsis")")
      commit_col=$(printf "%-${commit_width}s" "$(devports_clip "$subject" $commit_width "$ellipsis")")

      if (( ! show_pr ))
      then
        row="$port_col $name_col"
        (( show_commit )) && row+=" $commit_col"
        (( show_url )) && row+=" $url"
        printf '0 %06d %05d\t%s\n' 0 $port "$row"
        continue
      fi

      pr=${prs[$sha]:--}
      state=${pr_states[$sha]}
      checks=${pr_checks[$sha]}
      # Sort key: on a terminal, a readiness group (ready before draft,
      # then pass or no checks, running, fail; no open PR last); then the
      # open PR number, else a large number so "-" and merged rows sort
      # last; then the port.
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
        fi
      else
        (( tty )) && group=7
      fi

      # Pad each field first, then wrap it in color, so the escape codes
      # never count toward the column widths. On a terminal the values are
      # title-cased, and rows without an open PR name their worktree in the
      # PR column when it has no column of its own.
      if [[ $pr != \#* ]] && (( ! show_name ))
      then
        pr_col=$(printf "%-${pr_width}s" "$(devports_clip "$name" $pr_width "$ellipsis")")
      else
        pr_col=$(printf "%-${pr_width}s" $pr)
      fi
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
        url="${c[uline]}$url${c[reset]}"
      else
        row_color=${c[dim]}
      fi
      # Commits on the base's tip that the head lacks; blank when the base
      # isn't on origin or the row has no open PR.
      rebased_col=$(printf '%-10s' "")
      if (( show_rebased )) && [[ $pr == \#* ]] && behind=$(git -C "$cwd" rev-list --count "$sha..origin/${pr_bases[$sha]}" 2>/dev/null)
      then
        if (( behind == 0 ))
        then
          rebased_col="${c[green]}$(printf '%-10s' Yes)${c[reset]}"
        else
          rebased_col="${c[yellow]}$(printf '%-10s' "Behind $behind")${c[reset]}"
        fi
      fi
      row=$port_col
      (( show_name )) && row+=" $name_col"
      row+=" $pr_col $state_col $checks_col"
      (( show_rebased )) && row+=" $rebased_col"
      (( show_commit )) && row+=" $commit_col"
      (( show_url )) && row+=" $url"
      printf '%d %06d %05d\t%s%s%s\n' $group $key $port "$row_color" "$row" "${row_color:+${c[reset]}}"
    done
  done | sort -k1,1n -k2,2n -k3,3n | cut -f2-
}

alias devports="devports_list"
