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
#
# Under the table, a second section lists open PRs worth a local look
# that no listed server serves: ready PRs, and drafts whose head is
# approved (a `- /code-review: approved on <head>` Status line; the
# agent-reviewed label alone doesn't count, and a ready PR with the label
# but no approval shows as a mismatch). Each row shows the PR, its state,
# whether its head is approved, its branch and title, and its review
# port: the port `serve-prs.sh <n>` would serve it on now, asked of
# tech-lead's serve-prs.sh itself (`--port`), so the two never disagree:
# the PR body's first `Local:` line, else the project's PORT_RULE, else
# the next free port from 3001. It's "-" when serve-prs.sh would refuse
# it (a bad port such as 3000, a failed PORT_RULE, or a port something
# else is listening on) or isn't installed. A server on the PR's branch
# counts only when the PR's head is in repo itself; a fork's PR counts
# only by its head SHA. PRs that change nothing previewable show "No
# preview" instead: their body's Validation section says "Nothing on
# the site changes" (outside HTML comments and fenced code, so a PR
# template's hint doesn't count), or every changed file matches a
# non-app pattern (.github/, docs/, root README/CHANGELOG/CONTRIBUTING/
# LICENSE .md files, CI config, or a root package.json version bump with
# its lockfile). A lockfile change alone is previewable, since it changes
# what's installed. A dim line under it shows how to serve the first one
# with tech-lead's serve-prs.sh.
#
# --open <n> opens a server in a browser instead of printing the table.
# <n> is a PR number, looked up among the running servers first (by the
# PR's head, then by its branch when the PR's head is in the repo, noting
# when that server's commit is behind the head) and then among the open
# PRs below the table, or else a listed server's port. When <n> is both,
# previews asks which: `#<n>` (or `pr<n>`) is always a PR and `:<n>`
# always a port. A PR that nothing serves yet isn't opened: previews says
# so, with its review port and how to serve it. The browser is
# previews.browser, default Google Chrome, opened with `open -a`.
# On a terminal the section is always shown, under its own heading. Off
# a terminal the ports rows are unchanged, and the section (a blank
# line, a header and fixed-width rows) is printed only with --prs.
# --no-pr hides it. Config, read with git config so it can be set per
# repo or globally:
#   previews.nonAppPath  a zsh extended glob for files that change
#                        nothing previewable, matched against the whole
#                        path from the repo root, where * also matches /;
#                        repeat it (git config --add) for more. Any value
#                        replaces the built-in list.
#   previews.browser     the app --open uses, default "Google Chrome"
#
# This command was called devports. `devports` still works as an alias
# of `previews`, but it's deprecated; use `previews`.

PREVIEWS_USAGE="Usage: previews [-R owner/repo] [--no-pr] [--no-color] [--no-clear] [--wide] [--watch [seconds]] [--prs]
       previews [-R owner/repo] --open <pr-or-port | #pr | :port>"

# This file's directory, for the serve-prs.sh next to it in this repo.
typeset -g PREVIEWS_DIR=${${(%):-%x}:A:h}

# Prints owner/repo for a GitHub remote URL, either SSH or HTTPS.
previews_github_repo() {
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
previews_git_common_dir() {
  local directory="$1"
  local common_dir

  [[ -n $directory ]] || return 1
  common_dir=$(git -C "$directory" rev-parse --git-common-dir 2>/dev/null) || return 1
  [[ $common_dir == /* ]] || common_dir="$directory/$common_dir"
  printf "%s" "${common_dir:A}"
}

# Prints text cut to a width, ending in the ellipsis when it was cut.
# Prints nothing for a width of 0 or less.
previews_clip() {
  local text="$1"
  local -i width=$2
  local ellipsis="$3"

  (( width > 0 )) || return 0
  (( ${#text} > width )) || { printf "%s" "$text"; return 0 }
  # Too narrow for the ellipsis (the ASCII "..." at 1 or 2): just cut.
  if (( width <= ${#ellipsis} ))
  then
    text="${text[1,width]}"
  else
    text="${text[1,width-${#ellipsis}]}$ellipsis"
  fi
  printf "%s" "$text"
}

# Succeeds when a changed file's path matches any of the given non-app
# patterns, as extended globs (here, not in the caller, so the caller's
# other patterns keep their usual meaning).
previews_non_app() {
  emulate -L zsh
  setopt extended_glob

  local file="$1" pattern
  shift
  for pattern
  do
    [[ $file == ${~pattern} ]] && return 0
  done
  return 1
}

# Prints the path of tech-lead's serve-prs.sh: the copy in this file's
# checkout (the same version, so --port is there), else the installed
# skill's. Fails when neither is executable.
previews_serve_prs() {
  local file
  for file in "$PREVIEWS_DIR/../skills/tech-lead/serve-prs.sh" ~/.claude/skills/tech-lead/serve-prs.sh
  do
    [[ -x $file ]] && { print -r -- "${file:A}"; return 0 }
  done
  return 1
}

# Prints how to serve PR n for a look: ask the tech lead, or run
# tech-lead's serve-prs.sh from this repo, the way the tech-lead skill
# does (a detached worktree under Claude's scratch root, the install, and
# the dev server; it prints the URL). serve-prs.sh fetches the PR from
# origin (else the first remote), so it's offered only when that remote
# is the one that points at repo, the PRs' repo. Takes the PR number, the
# remote that points at repo (empty for none) and the main worktree;
# without both, or without serve-prs.sh, it only names the tech lead.
previews_start_hint() {
  emulate -L zsh

  local n=$1 remote="$2" main_worktree="$3" script
  local -a remotes

  remotes=(${(f)"$(git -C "${main_worktree:-.}" remote 2>/dev/null)"})
  (( ${remotes[(Ie)origin]} )) && remotes=(origin)
  if [[ -z $main_worktree || -z $remote || $remote != "$remotes[1]" ]] || ! script=$(previews_serve_prs)
  then
    print -r -- "To look at #$n, ask the tech lead to serve it"
    return 0
  fi
  print -r -- "To look at #$n, ask the tech lead to serve it, or run ${script/#$HOME/~} $n here (--stop $n when done)"
}

# Prints the table, header first, then the open PRs not running
# locally. Takes show_pr, use_color, tty, fit, cols, repo,
# repo_common_dir, main_worktree, the remote that points at repo (empty
# for none), whether to fetch the PRs' base branches from it, and
# whether to list the open PRs off a terminal (--prs), and returns 1
# when the GitHub lookup failed, after printing the table without PR
# details. With a 12th argument of 1 (for --open, off a
# terminal) it prints records instead of the tables, split on \x1f:
# "run", port, PR label ("-" for none) for each server; "stale", PR
# number, port and branch for each open PR a server serves on its branch
# but not at its head (an older commit; only for a PR whose head is in
# repo); then "pv", PR number, port (0 for No preview) and branch for
# each open PR below it.
previews_table() {
  emulate -L zsh

  local -i show_pr=$1 use_color=$2 tty=$3 fit=$4 cols=$5
  local repo="$6" repo_common_dir="$7" main_worktree="$8" remote="$9"
  local -i do_fetch=${10:-1} show_previews=${11:-0} emit=${12:-0}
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
  # is Yes when one of the viewer's comments is curate-commits' exact
  # marker for the head's full SHA, as pr-status.sh reads it (among the
  # PR's last 100 comments here), No when the viewer's only markers are
  # for other commits, and "-" with none (not every repo curates), and
  # NEXT reads the body's latest /code-review
  # line on the head and whether the base branch has GitHub workflows.
  # Review lines count only under `## Status`, outside fenced code and
  # matched to the end of the line, the same rules as tech-lead's
  # pr-status.sh.
  # Each open PR's review port starts from the port in its body's first
  # `Local:` line, found as serve-prs.sh finds it (on the raw body).
  # For the section below the table, "Nothing on the site changes" in
  # the Validation section counts only as text: HTML comments (a PR
  # template's hints) are dropped first, an unclosed one to the end of
  # the body, as it would render, and headings and the phrase inside
  # fenced code don't count, as for the Status section.
  # REBASED compares each open PR with its base branch's tip on the
  # remote for repo, so just those branches are fetched, without ever
  # prompting for credentials.
  local -i show_review=$(( tty && show_pr ))
  local -A prs pr_states pr_bases pr_branches pr_forks pr_checks pr_curated pr_verdicts pr_workflows pv_lines pv_files
  local -a pv_numbers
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
              number headRefOid headRefName isCrossRepository isDraft baseRefName body title changedFiles
              files(first: 100) { nodes { path additions deletions } }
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
      | ([.comments.nodes[] | select(.author.login == $me) | .body // "" | gsub("\r"; "")
          | select(startswith("<!-- curate-commits -->\n"))]
         | if index("<!-- curate-commits -->\nCurated for main at \($head).") != null then "yes"
           elif length > 0 then "no" else "none" end) as $curated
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
      | ((.body // "") | gsub("\r"; "") | gsub("(?s)<!--.*?-->"; "") | gsub("(?s)<!--.*$"; "") | split("\n")
          | reduce .[] as $l ({in: false, hit: false, fence: null};
              if .fence != null then
                (($l | capture("^ {0,3}(?<f>`+|~+)\\s*$") | .f) // "") as $f
                | .fence as $open
                | if ($f | startswith($open.c)) and ($f | length) >= $open.n
                  then .fence = null else . end
              elif ($l | test("^ {0,3}(```|~~~)")) then
                ($l | capture("^ {0,3}(?<f>`+|~+)") | .f) as $f
                | .fence = {c: $f[0:1], n: ($f | length)}
              elif ($l | test("^#{1,2}(\\s|$)")) then .in = ($l | test("^#{1,2}\\s+Validation\\b"; "i"))
              elif .in and ($l | test("nothing on the site changes"; "i")) then .hit = true
              else . end)
          | .hit) as $static
      | ((.body // "") | gsub("\r"; "") | split("\n")
          | map(select(test("^\\s*([-*+]\\s*)?(\\*\\*)?Local:"; "i"))) | first // ""
          | (capture("https?://(localhost|127\\.0\\.0\\.1):(?<p>[0-9]+)") | .p) // "-") as $local_port
      | .number as $n
      | ("preview \($n) \(if .isDraft then "draft" else "ready" end) \($verdict) \(if ([.labels.nodes[].name] | index("agent-reviewed")) != null then "labeled" else "none" end) \(if $static then "static" else "app" end) \(.changedFiles) \(if .isCrossRepository then "fork" else "repo" end) \($local_port) \($head) \(.headRefName) \(.title)",
         (.files.nodes[]? | "file \($n) \(.additions) \(.deletions) \(.path)"),
         "open \($head) \(.number) \(if .isDraft then "draft" else "ready" end) \(.baseRefName) \(.headRefName) \(if .isCrossRepository then "fork" else "repo" end) \($curated) \($verdict) \(if ([.baseRef.target.tree.entries[]? | select(.name == ".github" and .type == "tree") | .object.entries[]? | select(.name == "workflows" and .type == "tree")] | length) > 0 then "workflows" else "none" end) \(if ($c | index("fail")) then "fail" elif ($c | index("running")) then "running" elif ($c | length) > 0 then "pass" else "" end)"))' 2>/dev/null)
    then
      for line in ${(f)pulls}
      do
        fields=(${=line})
        # Each open PR's preview facts and changed files, for the
        # section below the table.
        case $fields[1] in
          preview)
            pv_numbers+=($fields[2])
            pv_lines[$fields[2]]=$line
            continue
            ;;
          file)
            pv_files[$fields[2]]+="$fields[3] $fields[4] ${(j: :)fields[5,-1]}"$'\n'
            continue
            ;;
        esac
        if [[ $fields[1] == merged ]]
        then
          prs[$fields[2]]="merged #$fields[3]"
          continue
        fi
        prs[$fields[2]]="#$fields[3]"
        pr_states[$fields[2]]=$fields[4]
        pr_bases[$fields[2]]=$fields[5]
        pr_branches[$fields[2]]=$fields[6]
        pr_forks[$fields[2]]=$fields[7]
        pr_curated[$fields[2]]=$fields[8]
        pr_verdicts[$fields[2]]=$fields[9]
        pr_workflows[$fields[2]]=$fields[10]
        pr_checks[$fields[2]]=$fields[11]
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
  # commit subject, cwd, branch and whether that branch is one of repo's
  # (1) rather than a fork's or none (0), split on the unit separator.
  local -a records refs
  local -A seen
  local pid cwd port root name sha subject record branch ref
  local -i listed in_repo
  for pid in ${(f)"$(lsof -nP -iTCP -sTCP:LISTEN 2>/dev/null | awk 'tolower($1) ~ /node|python/ {print $2}' | sort -u)"}
  do
    cwd=$(lsof -a -p $pid -d cwd -Fn 2>/dev/null | sed -n 's/^n//p')
    # An unreadable cwd would make git fall back to $PWD, so skip the pid.
    [[ -n $cwd ]] || continue
    if [[ -n $repo_common_dir ]] && [[ $(previews_git_common_dir "$cwd") != "$repo_common_dir" ]]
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
    # A fork PR's head branch (often main) is shown, but marked so it
    # never matches repo's branch of that name below (in_repo 0).
    branch=$(git -C "$cwd" symbolic-ref -q --short HEAD 2>/dev/null)
    in_repo=1
    if [[ -z $branch && -n $sha ]]
    then
      branch=${pr_branches[$sha]}
      [[ -n $branch && ${pr_forks[$sha]} == fork ]] && in_repo=0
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
          *) branch="$(git -C "$cwd" rev-parse --short HEAD 2>/dev/null) (detached)" in_repo=0 ;;
        esac
      fi
    fi
    [[ -n $branch ]] || branch=- in_repo=0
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
      records+=("$port"$'\x1f'"$name"$'\x1f'"$sha"$'\x1f'"$subject"$'\x1f'"$cwd"$'\x1f'"$branch"$'\x1f'"$in_repo")
    done
  done

  # For --open: the servers as records, and no table.
  local -a table_records
  if (( emit ))
  then
    for record in $records
    do
      fields=("${(@ps:\x1f:)record}")
      print -r -- "run"$'\x1f'"$fields[1]"$'\x1f'"${prs[$fields[3]]:--}"
    done
  else
    table_records=($records)
  fi

  # Off a terminal every column keeps a fixed width and its old order, so
  # scripts get a stable layout; the branch, added later, goes between
  # the commit and the URL, padded to its widest, so the URL stays last.
  # On one, the worktree and branch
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
      fixed_width=$(( name_width + 1 + branch_width + 1 + port_width + (show_pr ? pr_width + 16 : 0) + 28 * show_review ))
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

  if (( ! tty ))
  then
    branch_width=6
    for record in $records
    do
      fields=("${(@ps:\x1f:)record}")
      (( ${#fields[6]} > branch_width )) && branch_width=${#fields[6]}
    done
  fi

  local header port_head name_head branch_head
  port_head=$(printf "%-${port_width}s" PORT)
  name_head=$(printf "%-${name_width}s" "$(previews_clip WORKTREE $name_width "$ellipsis")")
  if (( tty ))
  then
    branch_head=$(printf "%-${branch_width}s" BRANCH)
    header="$name_head $branch_head $port_head"
  else
    header="$port_head $name_head"
  fi
  (( show_pr )) && header+=$(printf " %-${pr_width}s %-6s %-7s" PR STATUS CHECKS)
  (( show_review )) && header+=' REBASED CURATED NEXT       '
  (( show_commit )) && header+=$(printf " %-${commit_width}s" COMMIT)
  (( tty )) || header+=$(printf " %-${branch_width}s" BRANCH)
  (( show_url )) && header+=" URL"
  (( emit )) || print -r -- "${c[bold]}$header${c[reset]}"

  local pr key group state checks behind next url row_color row
  local port_col name_col branch_col commit_col pr_col state_col checks_col rebased_col curated_col next_col
  for record in $table_records
  do
    fields=("${(@ps:\x1f:)record}")
    port=$fields[1] name=$fields[2] sha=$fields[3] subject=$fields[4] cwd=$fields[5] branch=$fields[6]
    url="http://localhost:$port"

    port_col=$(printf "%-${port_width}s" $port)
    # Without the URL column, the port links to it (OSC 8) instead.
    (( ! show_url && use_color )) && port_col=$'\e]8;;'"$url"$'\e\\'"$port"$'\e]8;;\e\\'"${port_col#$port}"
    name_col=$(printf "%-${name_width}s" "$(previews_clip "$name" $name_width "$ellipsis")")
    commit_col=$(printf "%-${commit_width}s" "$(previews_clip "$subject" $commit_width "$ellipsis")")
    if (( tty ))
    then
      branch_col=$(printf "%-${branch_width}s" "$(previews_clip "$branch" $branch_width "$ellipsis")")
      row="$name_col $branch_col $port_col"
    else
      row="$port_col $name_col"
      branch_col=$(printf "%-${branch_width}s" "$branch")
    fi

    if (( ! show_pr ))
    then
      (( show_commit )) && row+=" $commit_col"
      (( tty )) || row+=" $branch_col"
      (( show_url )) && row+=" $url"
      printf '0 %06d %05d\t%s\n' 0 $port "$row"
      continue
    fi

    pr=${prs[$sha]:--}
    state=${pr_states[$sha]}
    checks=${pr_checks[$sha]}
    # Who an open PR waits on, in lifecycle order: Agents until the
    # latest /code-review line on its head approves; then You (local)
    # for a draft (the user's local look, after which the lead marks it
    # ready). A ready, approved PR waits on CI while its checks run or
    # fail, then on You (QA) until its head is curated, and on You
    # (merge) once it is. With no checks yet it's CI when the base branch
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
        next='You (local)'
      elif [[ $checks == (running|fail) ]]
      then
        next=CI
      elif [[ $checks == pass || ${pr_workflows[$sha]} != workflows ]]
      then
        next='You (QA)'
        [[ ${pr_curated[$sha]} == yes ]] && next='You (merge)'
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
        [[ $next == You* ]] && group=0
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
    # Yes when a curate-commits marker names the head (the label isn't
    # needed, as in pr-status.sh); No when the markers are all for older
    # commits; "-" when it was never curated.
    curated_col=$(printf '%-7s' "")
    case ${pr_curated[$sha]} in
      yes) curated_col="${c[green]}$(printf '%-7s' Yes)${c[reset]}" ;;
      no) curated_col="${c[red]}$(printf '%-7s' No)${c[reset]}" ;;
      none) curated_col="${c[dim]}$(printf '%-7s' -)${c[reset]}" ;;
    esac
    next_col=$(printf '%-11s' "$next")
    case $next in
      You*) next_col="${c[bold]}${c[cyan]}$next_col${c[reset]}" ;;
      CI) [[ $checks == fail ]] && next_col="${c[red]}$next_col${c[reset]}" || next_col="${c[yellow]}$next_col${c[reset]}" ;;
    esac
    row+=" $pr_col $state_col $checks_col"
    (( show_review )) && row+=" $rebased_col $curated_col $next_col"
    (( show_commit )) && row+=" $commit_col"
    (( tty )) || row+=" $branch_col"
    (( show_url )) && row+=" $url"
    printf '%d %06d %05d\t%s%s%s\n' $group $key $port "$row_color" "$row" "${row_color:+${c[reset]}}"
  done | sort -k1,1n -k2,2n -k3,3n | cut -f2-

  # Below the table: open PRs worth a local look that no listed server
  # serves (by head SHA, or by branch when the PR's head is in repo:
  # a fork's branch name says nothing about a local branch), so the
  # table stays "things you can open". A PR is worth a look when it's
  # ready, or a draft whose head is approved (its latest /code-review
  # line on the head). Each gets its review port from serve-prs.sh
  # --port ("-" when it would refuse one), or "No preview" when it
  # changes nothing a dev server shows. On a terminal it's always
  # shown, under a heading and with a hint for starting one; off a
  # terminal only with --prs, so scripts reading the ports rows are
  # unaffected.
  (( show_pr && ! failed && (tty || show_previews) )) || return failed

  # zsh extended globs against the whole path, where * also matches /, so
  # Markdown counts only at the root (README.md, CHANGELOG.md and the
  # like) and under docs/: a site's content/**/*.md is its app. Setting
  # any previews.nonAppPath replaces this whole list.
  local -a non_app
  non_app=(${(f)"$(git config --get-all previews.nonAppPath 2>/dev/null)"})
  (( ${#non_app} )) || non_app=(
    '.github/*' '(README|CHANGELOG|CONTRIBUTING|LICENSE)[^/]#.md' 'docs/*'
    '.circleci/*' '.buildkite/*' '(*/|).gitlab-ci.yml' '.travis.yml' 'azure-pipelines.yml'
  )

  # Each of repo's served branches maps to its lowest port, and that
  # server's commit and cwd, for --open. A fork PR's branch and a
  # detached SHA never count.
  local -A served_shas served_branches served_branch_shas served_branch_cwds
  for record in $records
  do
    fields=("${(@ps:\x1f:)record}")
    served_shas[$fields[3]]=1
    (( fields[7] )) || continue
    if (( ! served_branches[$fields[6]] || fields[1] < served_branches[$fields[6]] ))
    then
      served_branches[$fields[6]]=$fields[1]
      served_branch_shas[$fields[6]]=$fields[3]
      served_branch_cwds[$fields[6]]=$fields[5]
    fi
  done

  local n verdict labeled body_static head_repo local_port head title file served_port pv_port
  local -i changed approved previewable version_lock package_bump
  local -a pv_rows file_fields
  for n in $pv_numbers
  do
    fields=(${=pv_lines[$n]})
    state=$fields[3] verdict=$fields[4] labeled=$fields[5] body_static=$fields[6]
    changed=$fields[7] head_repo=$fields[8] local_port=$fields[9] head=$fields[10] branch=$fields[11] title=${(j: :)fields[12,-1]}
    # A fork's head branch (often main) says nothing about a local branch
    # of that name, so its PR matches a server only by its head SHA.
    served_port=
    [[ $head_repo == repo ]] && served_port=${served_branches[$branch]}
    # For --open: a server on the PR's branch but not at its head is
    # left out below, and --open opens it. Its last field is 1 when the
    # server's commit is an ancestor of the head (an older commit), so
    # --open says so; ahead of it or diverged, it's 0.
    if (( emit )) && [[ -z ${served_shas[$head]} && -n $served_port ]]
    then
      behind=0
      git -C "${served_branch_cwds[$branch]}" merge-base --is-ancestor "${served_branch_shas[$branch]}" "$head" 2>/dev/null && behind=1
      print -r -- "stale"$'\x1f'"$n"$'\x1f'"$served_port"$'\x1f'"$branch"$'\x1f'"$behind"
    fi
    # Approved only by the Status line on the head, as NEXT and
    # pr-status.sh read it; the agent-reviewed label is just a copy of
    # it. A label without that line is a mismatch (2), shown but not
    # approved.
    approved=0
    if [[ $verdict == approved ]]
    then
      approved=1
    elif [[ $labeled == labeled ]]
    then
      approved=2
    fi
    [[ $state == ready ]] || (( approved == 1 )) || continue
    [[ -n ${served_shas[$head]} || -n $served_port ]] && continue

    # Nothing to preview when the Validation section says so, or when
    # every changed file is non-app. As a heuristic, the root
    # package.json with one line out and one in is a version bump when a
    # root lockfile changed by exactly the 2 lines out and 2 in that npm
    # rewrites for one, and no root lockfile changed otherwise; then
    # those lockfile lines are non-app too. Any other package.json or
    # lockfile change (a dependency bump, a script, a lockfile refresh)
    # is previewable, since it changes what's installed and run.
    previewable=1
    if [[ $body_static == static ]]
    then
      previewable=0
    elif (( changed <= 100 ))
    then
      previewable=0
      version_lock=0 package_bump=0
      for file in ${(f)pv_files[$n]}
      do
        file_fields=(${=file})
        file=${(j: :)file_fields[3,-1]}
        [[ $file == package.json ]] && (( file_fields[1] == 1 && file_fields[2] == 1 )) && package_bump=1
        [[ $file == (package-lock.json|npm-shrinkwrap.json|yarn.lock|pnpm-lock.yaml|bun.lock|bun.lockb) ]] || continue
        if (( file_fields[1] == 2 && file_fields[2] == 2 && version_lock >= 0 ))
        then
          version_lock=1
        else
          version_lock=-1
        fi
      done
      for file in ${(f)pv_files[$n]}
      do
        file_fields=(${=file})
        file=${(j: :)file_fields[3,-1]}
        previews_non_app "$file" $non_app && continue
        (( package_bump && version_lock == 1 )) &&
          [[ $file == (package.json|package-lock.json|npm-shrinkwrap.json|yarn.lock|pnpm-lock.yaml|bun.lock|bun.lockb) ]] && continue
        previewable=1
        break
      done
    fi
    # "0" is No preview; the port is filled in below, from serve-prs.sh.
    pv_port=0
    (( previewable )) && pv_port=-
    # Ready before draft, then by number.
    pv_rows+=("$([[ $state == ready ]] && print 0 || print 1)"$'\x1f'"$n"$'\x1f'"$state"$'\x1f'"$approved"$'\x1f'"$pv_port"$'\x1f'"$branch"$'\x1f'"$title")
  done
  (( ${#pv_rows} )) || return failed
  pv_rows=(${(f)"$(print -rl -- $pv_rows | sort -t $'\x1f' -k1,1n -k2,2n)"})

  # Each previewable PR's port, from serve-prs.sh --port in this
  # worktree, the port `serve-prs.sh <n>` here would take, each as if
  # served alone. The Local: port goes along so it doesn't refetch the
  # body. "-" when it would refuse (refused_why says why, for --open) or
  # isn't installed; its error, such as a bad PORT_RULE, is shown under
  # the section.
  local script port_out port_err
  local -A review_ports refused_why
  local -a port_args
  for record in $pv_rows
  do
    fields=("${(@ps:\x1f:)record}")
    [[ $fields[5] == - ]] || continue
    local_port=${${(s: :)pv_lines[$fields[2]]}[9]}
    port_args+=("$fields[2]:$local_port")
  done
  if (( ${#port_args} )) && script=$(previews_serve_prs)
  then
    # Its results are "<pr> TAB <port> TAB <status>" lines; any other
    # line is an error message.
    port_out=$("$script" --port $port_args 2>&1)
    for line in ${(f)port_out}
    do
      fields=("${(@ps:\t:)line}")
      if (( ${#fields} != 3 ))
      then
        port_err+="${port_err:+ }$line"
      elif [[ $fields[3] == (free|running) && $fields[2] == <1-> ]]
      then
        review_ports[$fields[1]]=$fields[2]
      else
        refused_why[$fields[1]]="${fields[3]#refused: }${${fields[2]:#-}:+ ($fields[2])}"
      fi
    done
  elif (( ${#port_args} ))
  then
    port_err="tech-lead's serve-prs.sh isn't installed, so there are no review ports"
  fi
  for record in $pv_rows
  do
    fields=("${(@ps:\x1f:)record}")
    [[ $fields[5] == - && -n ${review_ports[$fields[2]]} ]] || continue
    fields[5]=${review_ports[$fields[2]]}
    pv_rows[${pv_rows[(ie)$record]}]=${(pj:\x1f:)fields}
  done
  if (( emit ))
  then
    for record in $pv_rows
    do
      fields=("${(@ps:\x1f:)record}")
      print -r -- "pv"$'\x1f'"$fields[2]"$'\x1f'"$fields[5]"$'\x1f'"$fields[6]"$'\x1f'"${refused_why[$fields[2]]:-$port_err}"
    done
    return failed
  fi

  local -i pv_pr_width=2 pv_port_width=4 pv_branch_width=6 pv_title_width=0
  local pv_review pv_port_col pv_title_col hint_n
  local -i hint_port=0
  for record in $pv_rows
  do
    fields=("${(@ps:\x1f:)record}")
    (( ${#fields[2]} + 1 > pv_pr_width )) && pv_pr_width=$(( ${#fields[2]} + 1 ))
    (( ${#fields[5]} > pv_port_width )) && pv_port_width=${#fields[5]}
    (( tty )) && [[ $fields[5] == 0 ]] && pv_port_width=10
    (( ${#fields[6]} > pv_branch_width )) && pv_branch_width=${#fields[6]}
  done
  if (( tty ))
  then
    (( pv_branch_width > 40 )) && pv_branch_width=40
    if (( fit ))
    then
      # The title takes what's left, down to 12; then the branch shrinks
      # to 12; a title with no room goes.
      fixed_width=$(( pv_pr_width + 1 + 6 + 1 + 8 + 1 + pv_port_width + 1 + pv_branch_width ))
      if (( cols - fixed_width - 1 < 12 && pv_branch_width > 12 ))
      then
        cut=$(( fixed_width + 13 - cols ))
        (( cut > pv_branch_width - 12 )) && cut=$(( pv_branch_width - 12 ))
        (( pv_branch_width -= cut, fixed_width -= cut ))
      fi
      pv_title_width=$(( cols - fixed_width - 1 ))
      (( pv_title_width < 0 )) && pv_title_width=0
    fi
    print
    print -r -- "${c[bold]}Open PRs not running locally${c[reset]}"
  fi
  header=$(printf "%-${pv_pr_width}s %-6s %-8s %-${pv_port_width}s %-${pv_branch_width}s" PR STATUS REVIEW PORT BRANCH)
  (( ! fit || pv_title_width > 0 )) && header+=" TITLE"
  (( tty )) || print
  print -r -- "${c[bold]}$header${c[reset]}"

  for record in $pv_rows
  do
    fields=("${(@ps:\x1f:)record}")
    n=$fields[2] state=$fields[3] approved=$fields[4] pv_port=$fields[5] branch=$fields[6] title=$fields[7]
    pr_col=$(printf "%-${pv_pr_width}s" "#$n")
    if (( tty ))
    then
      state_col=$(printf '%-6s' "${(C)state}")
      case $approved in
        1) pv_review=Approved ;;
        2) pv_review=Mismatch ;;
        *) pv_review=No ;;
      esac
      if [[ $pv_port == - ]]
      then
        pv_port_col=$(printf "%-${pv_port_width}s" -)
      elif [[ $pv_port != 0 ]]
      then
        pv_port_col=$(printf "%-${pv_port_width}s" $pv_port)
        (( use_color )) && pv_port_col=$'\e]8;;'"http://localhost:$pv_port"$'\e\\'"$pv_port"$'\e]8;;\e\\'"${pv_port_col#$pv_port}"
        (( hint_port )) || hint_port=$pv_port hint_n=$n
      else
        pv_port_col="${c[dim]}$(printf "%-${pv_port_width}s" "No preview")${c[reset]}"
      fi
      branch_col=$(printf "%-${pv_branch_width}s" "$(previews_clip "$branch" $pv_branch_width "$ellipsis")")
      pv_title_col=$title
      (( fit )) && pv_title_col=$(previews_clip "$title" $pv_title_width "$ellipsis")
    else
      state_col=$(printf '%-6s' "$state")
      case $approved in
        1) pv_review=approved ;;
        2) pv_review=mismatch ;;
        *) pv_review=no ;;
      esac
      case $pv_port in
        0) pv_port_col=$(printf "%-${pv_port_width}s" none) ;;
        *) pv_port_col=$(printf "%-${pv_port_width}s" $pv_port) ;;
      esac
      branch_col=$(printf "%-${pv_branch_width}s" "$branch")
      pv_title_col=$title
    fi
    pr_col="${c[cyan]}$pr_col${c[reset]}"
    case $state in
      ready) state_col="${c[green]}$state_col${c[reset]}" ;;
      draft) state_col="${c[dim]}$state_col${c[reset]}" ;;
    esac
    # A mismatch is the agent-reviewed label without an approved Status
    # line on the head, flagged as in pr-status.sh.
    case $approved in
      1) pv_review="${c[green]}$(printf '%-8s' $pv_review)${c[reset]}" ;;
      2) pv_review="${c[yellow]}$(printf '%-8s' $pv_review)${c[reset]}" ;;
      *) pv_review=$(printf '%-8s' $pv_review) ;;
    esac
    row="$pr_col $state_col $pv_review $pv_port_col $branch_col"
    [[ -n $pv_title_col ]] && row+=" $pv_title_col"
    print -r -- "$row"
  done

  # How to serve one, with tech-lead's serve-prs.sh. There's no flag that
  # starts it here, since that script owns the worktree and the server.
  if (( tty && hint_port ))
  then
    print -r -- "${c[dim]}$(previews_start_hint $hint_n "$remote" "$main_worktree")${c[reset]}"
  fi
  # Why a port is "-": serve-prs.sh's error (a bad PORT_RULE, say), or
  # what it would refuse.
  local -a why_lines
  [[ -n $port_err ]] && why_lines+=("previews: serve-prs.sh: $port_err")
  for n in ${(ok)refused_why}
  do
    why_lines+=("previews: serve-prs.sh $n refuses: ${refused_why[$n]}")
  done
  if (( ${#why_lines} ))
  then
    if (( tty ))
    then
      for line in $why_lines
      do
        print -r -- "${c[dim]}$line${c[reset]}"
      done
    else
      print -u2 -rl -- $why_lines
    fi
  fi

  return failed
}

# Opens a server's URL for --open, in previews.browser (default Google
# Chrome). The target is a PR when a listed server runs at that PR's
# head (its lowest port, if several) or on its branch, or when it's an
# open PR below the table: that one isn't opened, since nothing serves
# it yet, but its review port and how to start it are printed. It's a
# port when a listed server listens on it. A bare number that's both
# fails and asks for `#<n>` (a PR) or `:<n>` (a port). Takes the target
# (<n>, #<n>, pr<n> or :<n>), show_pr, repo, repo_common_dir,
# main_worktree and remote, and returns 1 when there's nothing to open
# or the browser didn't open.
previews_open() {
  emulate -L zsh

  local target=$1 repo="$3" repo_common_dir="$4" main_worktree="$5" remote="$6" kind=any
  local -i show_pr=$2 failed=0 pr_port=0 port_port=0 port=0 stale_port=0 stale_behind=0 is_pr=0
  local out record label pr_label port_label browser url stale_branch note pv_port="" pv_why
  local -a fields

  case $target in
    \#*|pr*) kind=pr target=${target#(\#|pr)} ;;
    :*) kind=port target=${target#:} ;;
  esac

  out=$(previews_table $show_pr 0 0 0 0 "$repo" "$repo_common_dir" "$main_worktree" "$remote" 0 1 1) || failed=1
  (( failed )) && print -u2 "previews: couldn't load PRs for $repo from gh, so only a port can be opened"

  for record in ${(f)out}
  do
    fields=("${(@ps:\x1f:)record}")
    case $fields[1] in
      run)
        [[ $fields[3] == ("#$target"|"merged #$target") ]] && (( ! pr_port || fields[2] < pr_port )) &&
          pr_port=$fields[2] pr_label=$fields[3]
        if [[ $fields[2] == $target ]]
        then
          port_port=$target
          [[ $fields[3] != - ]] && port_label=$fields[3]
        fi
        ;;
      pv)
        [[ $fields[2] == $target ]] && pv_port=$fields[3] pv_why=$fields[5]
        ;;
      stale)
        [[ $fields[2] == $target ]] && stale_port=$fields[3] stale_branch=$fields[4] stale_behind=$fields[5]
        ;;
    esac
  done
  (( pr_port || stale_port )) || [[ -n $pv_port ]] && is_pr=1

  if [[ $kind == any ]] && (( is_pr && port_port ))
  then
    print -u2 "previews: $target is both an open PR and a listed server's port; use --open '#$target' for the PR or --open :$target for the port"
    return 1
  fi
  [[ $kind == port ]] && is_pr=0

  if (( is_pr && pr_port ))
  then
    port=$pr_port label=$pr_label
  elif (( is_pr && stale_port ))
  then
    port=$stale_port label="#$target"
    (( stale_behind )) &&
      note="previews: the server on :$stale_port is on #$target's branch $stale_branch, but behind its head, so it's serving an older commit"
  elif (( is_pr )) && [[ $pv_port == 0 ]]
  then
    print -u2 "previews: #$target has no URL: nothing serves it, and it changes nothing a dev server shows (No preview)"
    return 1
  elif (( is_pr )) && [[ $pv_port == - ]]
  then
    print -u2 "previews: nothing is serving #$target yet, and there's no port to serve it on${pv_why:+: $pv_why}"
    return 1
  elif (( is_pr ))
  then
    print -u2 "previews: nothing is serving #$target yet, so there's nothing to open; serve-prs.sh $target would serve it on $pv_port"
    print -u2 -r -- "$(previews_start_hint $target "$remote" "$main_worktree")"
    return 1
  elif [[ $kind != pr ]] && (( port_port ))
  then
    port=$port_port label=$port_label
  fi
  if (( ! port ))
  then
    if [[ $kind == port ]]
    then
      print -u2 "previews: $target isn't a listed server's port"
    elif (( show_pr && ! failed ))
    then
      print -u2 "previews: $target is neither a listed server's port nor an open PR here (running at its head or on its branch, or ready or approved below the table)"
    else
      print -u2 "previews: $target isn't a listed server's port"
    fi
    return 1
  fi

  url="http://localhost:$port"
  browser=$(git config --get previews.browser 2>/dev/null)
  [[ -n $browser ]] || browser="Google Chrome"
  if ! open -a "$browser" "$url"
  then
    print -u2 "previews: couldn't open $url in $browser"
    return 1
  fi
  print -r -- "Opened $url${label:+ ($label)} in $browser"
  [[ -n $note ]] && print -u2 -r -- "$note"
  return 0
}

previews_list() {
  emulate -L zsh

  local show_pr=1
  local show_previews=0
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
  local open_target=""

  while (( $# ))
  do
    case "$1" in
      -R)
        if (( $# < 2 )) || [[ -z $2 ]]
        then
          echo "$PREVIEWS_USAGE" >&2
          return 1
        fi
        repo="$2"
        shift
        ;;
      --no-pr) show_pr=0 ;;
      --prs) show_previews=1 ;;
      --open)
        if [[ $2 != (|\#|pr|:)<1-> ]]
        then
          print -u2 "previews: --open needs a PR number (or #<n>) or a port (or :<port>)"
          echo "$PREVIEWS_USAGE" >&2
          return 1
        fi
        open_target=$2
        shift
        ;;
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
        echo "$PREVIEWS_USAGE"
        return 0
        ;;
      *)
        echo "$PREVIEWS_USAGE" >&2
        return 1
        ;;
    esac
    shift
  done
  [[ -t 1 && -z $NO_COLOR ]] || use_color=0
  [[ -t 1 ]] || tty=0 fit=0 clear=0
  if [[ -n $open_target ]] && (( watch ))
  then
    print -u2 "previews: --open and --watch don't go together"
    return 1
  fi
  if (( watch && ! tty ))
  then
    print -u2 "previews: --watch needs a terminal"
    return 1
  fi

  # Inside a repo, only its worktrees' servers are listed, and its origin
  # names the GitHub repo unless -R says otherwise. REBASED uses the
  # remote whose URL names that repo, if any.
  local candidate
  if repo_common_dir=$(previews_git_common_dir "$PWD")
  then
    main_worktree=$(git worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')
    [[ -z $repo ]] && repo=$(previews_github_repo "$(git remote get-url origin 2>/dev/null)")
    for candidate in ${(f)"$(git remote 2>/dev/null)"}
    do
      if [[ ${(L)$(previews_github_repo "$(git remote get-url "$candidate" 2>/dev/null)")} == ${(L)repo} ]]
      then
        remote=$candidate
        break
      fi
    done
  fi
  [[ -z $repo ]] && show_pr=0

  if [[ -n $open_target ]]
  then
    previews_open $open_target $show_pr "$repo" "$repo_common_dir" "$main_worktree" "$remote"
    return
  fi

  local warning="previews: couldn't load PRs for $repo from gh, so the PR columns are empty"
  if (( ! tty ))
  then
    previews_table $show_pr $use_color 0 0 0 "$repo" "$repo_common_dir" "$main_worktree" "$remote" 1 $show_previews || print -u2 "$warning"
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
    table=$(previews_table $show_pr $use_color 1 $fit $cols "$repo" "$repo_common_dir" "$main_worktree" "$remote" 1 1)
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
  local last_table updated note dim reset line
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
      if table=$(previews_table $show_pr $use_color 1 $fit $cols "$repo" "$repo_common_dir" "$main_worktree" "$remote" $do_fetch 1 2>/dev/null)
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

alias previews="previews_list"
# Deprecated: the old name, kept so muscle memory and scripts still work.
alias devports="previews_list"
