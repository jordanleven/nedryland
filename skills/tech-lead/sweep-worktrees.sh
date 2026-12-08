#!/usr/bin/env bash
# List the repo's worktrees and say which to keep and which are stale.
# Read-only by default. After the user approves the list, pass the
# approved paths to --apply; only those are removed, each re-checked
# first.
#
# Usage (from inside the repo):
#   sweep-worktrees.sh [--only <dir>]
#   sweep-worktrees.sh [--only <dir>] --apply <path>...
#
# Only worktrees under <dir> are considered. It defaults to Claude's
# scratch root (/tmp/claude-<uid>/, which is /private/tmp/... on macOS),
# so the user's checkout and other tools' worktrees are never touched
# unless asked.
#
# Keeps a worktree when it:
#   - is the main checkout, or lives outside <dir>
#   - is locked (agents lock the worktree they're working in)
#   - is missing on disk (reported; ask the user before running
#     `git worktree prune`, which acts on every worktree)
#   - has a process running in it (dev server, test run, agent shell).
#     For a pr-<n>-* worktree whose PR isn't open any more (e.g. a
#     server serve-prs.sh left running), the reason says so: once the
#     housekeeper stops that process, the worktree can be removed
#   - is on an open PR's head or behind it (its HEAD is an ancestor of
#     an open PR's head, e.g. the implementer's worktree after another
#     agent pushed on top), or is named pr-<n>-* for an open PR <n>.
#     Heads this clone doesn't have (e.g. fork PRs') are skipped here;
#     the unpushed-commits check below still applies
#   - has commits that no remote branch or merged PR contains. --apply
#     first runs `git fetch --prune` on each remote, and only remotes
#     that fetched count; the PR remote must fetch. Dry runs use the
#     existing remote-tracking refs and don't fetch.
#   - has uncommitted or untracked files
#   - has ignored local files (e.g. .env files, local databases, keys,
#     even inside build output), since removing a worktree deletes its
#     ignored files
#   - was modified in the last 30 minutes (an agent may be mid-task)
# Everything else is stale. With --apply, the worktree list is backed up
# first, then each given path that is still stale is removed.
set -euo pipefail

usage="usage: sweep-worktrees.sh [--only <dir>] [--apply <path>...]"
apply=0
approved=()
only="/tmp/claude-$(id -u)"
while [ $# -gt 0 ]; do
  case "$1" in
    --apply)
      shift
      if [ $# -eq 0 ]; then echo "$usage" >&2; exit 1; fi
      # Everything after --apply is a path, so an option there (e.g. a
      # misplaced --only) is a mistake, not a worktree to remove.
      for arg in "$@"; do
        case "$arg" in --*) echo "$usage" >&2; exit 1 ;; esac
      done
      apply=1
      approved=("$@")
      break
      ;;
    --only)
      if [ $# -lt 2 ] || [ -z "$2" ]; then echo "$usage" >&2; exit 1; fi
      only=$2
      shift
      ;;
    *) echo "$usage" >&2; exit 1 ;;
  esac
  shift
done

# Compare real paths: on macOS /tmp is a symlink to /private/tmp, and git
# and lsof may each report either form.
# A missing path resolves through its nearest existing parent.
real_path() {
  local p=$1 rest=""
  case "$p" in /*) ;; *) p="$PWD/$p" ;; esac
  p=${p%/}
  while [ -n "$p" ] && [ ! -d "$p" ]; do
    rest="/${p##*/}$rest"
    p=${p%/*}
  done
  p=$(cd "${p:-/}" && pwd -P)
  printf '%s%s' "${p%/}" "$rest"
}
only="$(real_path "$only")"
only="${only%/}/"

# `cd && pwd` instead of `--path-format=absolute`, which needs git 2.31+.
git_common_dir=$(cd "$(git rev-parse --git-common-dir)" && pwd)

# Fail closed: without these, a busy or open-PR worktree could look stale.
if ! command -v lsof >/dev/null; then
  echo "lsof isn't available, so nothing was swept." >&2
  exit 1
fi
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# With --apply, drop remote-tracking refs for deleted branches first, so
# commits only they held don't count as pushed. Only remotes that fetched
# count as pushed (their refs may be stale otherwise), and the PR remote
# must fetch. Dry runs don't fetch and count every remote.
pushed_refs=(--remotes)
if [ "$apply" -eq 1 ]; then
  # GitHub owner and repo names are case-insensitive.
  repo=$(lower "$(gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null || true)")
  pr_remote=""
  pushed_refs=()
  for r in $(git remote); do
    url=$(lower "$(git remote get-url "$r")")
    is_pr_remote=0
    if [ -n "$repo" ] && [ -z "$pr_remote" ]; then
      case "$url" in
        *[:/]"$repo"|*[:/]"$repo".git|*[:/]"$repo"/) is_pr_remote=1 ;;
      esac
    fi
    if git fetch --prune --quiet "$r"; then
      pushed_refs+=("--remotes=$r")
      [ "$is_pr_remote" -eq 0 ] || pr_remote=$r
    elif [ "$is_pr_remote" -eq 1 ]; then
      echo "Couldn't fetch the PR remote $r with --prune, so nothing was swept." >&2
      exit 1
    else
      echo "Couldn't fetch $r; its branches don't count as pushed." >&2
    fi
  done
  if [ -z "$pr_remote" ]; then
    echo "Couldn't find the PR remote, so nothing was swept." >&2
    exit 1
  fi
else
  echo "Dry run: using existing remote-tracking refs; --apply fetches first."
fi

# Open PRs' heads are kept. Merged PRs' heads count as pushed, even after
# a squash merge deleted the branch. Merged heads this clone has also
# cover commits from before a squash merge or a force push.
load_pr_heads() {
  if ! open_prs=$(gh pr list --state open --limit 1000 --json number,headRefOid,baseRefOid --jq '.[] | "\(.number) \(.headRefOid) \(.baseRefOid)"') ||
    ! merged_heads=$(gh pr list --state merged --limit 1000 --json headRefOid --jq '.[].headRefOid'); then
    echo "Couldn't list PRs with gh, so nothing was swept." >&2
    exit 1
  fi
  # shellcheck disable=SC2086 # split into one SHA per line
  local_merged=$(printf '%s\n' $merged_heads | git cat-file --batch-check='%(objectname) %(objecttype)' 2>/dev/null | awk '$2 == "commit" { print $1 }')
}
load_pr_heads

# Is this worktree on or behind an open PR's head, or named for one?
# Prints the reason. Commits already on the PR's base don't count, or a
# worktree at main's tip would match every PR. A PR head this clone
# doesn't have (e.g. a fork PR's) is skipped: the worktree can't be shown
# to be behind it, and the unpushed-commits check still keeps anything
# not on a remote. Otherwise fails closed: if git can't tell (e.g. the
# base isn't in this clone), the worktree is kept.
open_pr_reason() {
  local path=$1 head=$2 name number pr_head base rc
  name=${path##*/}
  while read -r number pr_head base; do
    [ -n "$number" ] || continue
    case "$name" in "pr-$number-"*) echo "open PR #$number"; return 0 ;; esac
    [ -n "$head" ] || continue
    if [ "$head" = "$pr_head" ]; then echo "open PR #$number head"; return 0; fi
    git cat-file -e "$pr_head^{commit}" 2>/dev/null || continue
    rc=0
    git merge-base --is-ancestor "$head" "$pr_head" 2>/dev/null || rc=$?
    case "$rc" in
      0)
        rc=0
        git merge-base --is-ancestor "$head" "$base" 2>/dev/null || rc=$?
        case "$rc" in
          0) ;;
          1) echo "behind open PR #$number"; return 0 ;;
          *) echo "can't check PR #$number"; return 0 ;;
        esac
        ;;
      1) ;;
      *) echo "can't check PR #$number"; return 0 ;;
    esac
  done <<<"$open_prs"
  return 1
}

# Prints <n> for a worktree named pr-<n>-* when PR <n> isn't open.
closed_pr_number() {
  local name=${1##*/} n number rest
  n=${name#pr-}
  n=${n%%-*}
  case "$name" in pr-*-*) ;; *) return 1 ;; esac
  case "$n" in ''|*[!0-9]*) return 1 ;; esac
  while read -r number rest; do
    [ "$number" != "$n" ] || return 1
  done <<<"$open_prs"
  echo "$n"
}

# Fail closed: if rev-list fails, the commits don't count as merged.
merged_contains() {
  local out
  grep -qx "$1" <<<"$merged_heads" && return 0
  [ -n "$local_merged" ] || return 1
  # shellcheck disable=SC2086 # one argument per SHA
  out=$(git rev-list -n 1 "$1" --not "${pushed_refs[@]}" $local_merged 2>/dev/null) || return 1
  [ -z "$out" ]
}

# Every process's cwd. This shell has one, so an empty list means lsof
# failed.
load_process_cwds() {
  process_cwds=$(lsof -a -d cwd -Fn 2>/dev/null | sed -n 's/^n//p') || true
  if [ -z "$process_cwds" ]; then
    echo "lsof couldn't list processes, so nothing was swept." >&2
    exit 1
  fi
}
load_process_cwds

# Ignored dirs that are safe to lose: dependencies, caches and output.
disposable_dirs="node_modules dist build out coverage .next .nuxt .output .turbo .cache .vite .parcel-cache test-results playwright-report __pycache__ .pytest_cache .venv venv target"
# Dependency dirs hold third-party keys and certs, so the secrets scan
# skips them.
dependency_dirs="node_modules .venv venv target"
# shellcheck disable=SC2086 # split into one dir per line
disposable="^!!(.*/)?($(printf '%s\n' $disposable_dirs | sed 's/\./\\./g' | paste -sd '|' -)|\.DS_Store|[^/]*\.log)/?$"

# Escape a path for find's -path, which treats * ? [ ] and \ as a glob.
glob_escape() { printf '%s' "$1" | sed 's/[][*?\\]/\\&/g'; }

# Was anything modified in the last 30 minutes? Skip .git and the dirs git
# reports as ignored (dependencies and build output change on their own),
# but not every dir that merely shares a name like build or out.
recently_modified() {
  local path=$1 entry dir prune_args
  prune_args=(\( -path "$(glob_escape "$path")/.git")
  while IFS= read -r entry; do
    dir=${entry#!! }
    case "$dir" in */) ;; *) continue ;; esac
    prune_args+=(-o -path "$(glob_escape "$path/${dir%/}")")
  done <<<"$2"
  prune_args+=(\))
  [ -n "$(find "$path" "${prune_args[@]}" -prune -o -mmin -30 -print 2>/dev/null | head -n 1)" ]
}

has_process() {
  local path=$1 cwd
  while IFS= read -r cwd; do
    case "$cwd" in
      "$path"|"$path"/*) return 0 ;;
    esac
  done <<<"$process_cwds"
  return 1
}

# Ignored output dirs show up whole (`!! build/`), so look inside them for
# env files, keys and local databases before calling them disposable.
has_secrets() {
  local path=$1 entry dir
  while IFS= read -r entry; do
    dir=${entry#!! }
    case "$dir" in */) ;; *) continue ;; esac
    for d in $dependency_dirs; do
      case "$dir" in "$d/"|*/"$d/") continue 2 ;; esac
    done
    if [ -n "$(find "$path/$dir" \( -name '.env*' -o -name '*.pem' -o -name '*.key' -o -name '*.p12' -o -name '*.p8' \
      -o -name '*.sqlite*' -o -name '*.db' -o -name 'credentials*' -o -name 'id_rsa*' -o -name 'id_ed25519*' -o -name '.npmrc' \) \
      -print 2>/dev/null | head -n 1)" ]; then
      return 0
    fi
  done <<<"$2"
  return 1
}

# A linked worktree's .git file points at its admin dir, which holds the
# `locked` file. (`worktree list --porcelain` only shows locks on git 2.31+.)
is_locked() {
  local admin
  [ -f "$1/.git" ] || return 1
  admin=$(sed -n 's/^gitdir: //p' "$1/.git")
  [ -n "$admin" ] || return 1
  case "$admin" in /*) ;; *) admin="$1/$admin" ;; esac
  [ -e "$admin/locked" ]
}

check() {
  local path=$1 head=$2 locked=$3 main_checkout=$4 status ignored unpushed reason
  if [ "$path" = "$main_checkout" ]; then
    echo "main checkout"
  elif [ ! -d "$path" ]; then
    case "$(real_path "$path")/" in
      "$only"*) echo "missing (prune)" ;;
      *) echo "outside scope" ;;
    esac
  elif path=$(real_path "$path") && [[ "$path/" != "$only"* ]]; then
    echo "outside scope"
  elif [ "$locked" = 1 ] || is_locked "$path"; then
    echo "locked"
  elif has_process "$path"; then
    # The PR number is in the worktree's name, so the reason leaves it out
    # to fit the reason column.
    if closed_pr_number "$path" >/dev/null; then
      echo "process; PR not open"
    else
      echo "process running"
    fi
  elif reason=$(open_pr_reason "$path" "$head"); then
    echo "$reason"
  elif [ -n "$head" ] && ! unpushed=$(git -C "$path" rev-list -n 1 "$head" --not "${pushed_refs[@]}" 2>/dev/null); then
    echo "git error"
  elif [ -n "${unpushed:-}" ] && ! merged_contains "$head"; then
    echo "unpushed commits"
  # -unormal overrides status.showUntrackedFiles=no, which would hide
  # untracked and ignored files alike.
  elif ! status=$(git -C "$path" status --porcelain -unormal --ignored=matching 2>/dev/null); then
    echo "git error"
  elif [ -n "$(grep -v '^!! ' <<<"$status" || true)" ]; then
    echo "uncommitted work"
  elif ignored=$(grep '^!! ' <<<"$status" || true) &&
    [ -n "$(grep -vE "$disposable" <<<"$ignored" || true)" ]; then
    echo "ignored files"
  elif has_secrets "$path" "$ignored"; then
    echo "secrets in output"
  elif recently_modified "$path" "$ignored"; then
    echo "recently modified"
  fi
}

if ! worktrees=$(git worktree list --porcelain); then
  echo "Couldn't list worktrees, so nothing was swept." >&2
  exit 1
fi
# Read the porcelain output line by line so paths with spaces survive.
wt_paths=()
wt_heads=()
wt_locked=()
n=-1
while IFS= read -r line; do
  case "$line" in
    "worktree "*)
      n=$((n + 1))
      wt_paths[n]=${line#worktree }
      wt_heads[n]=""
      wt_locked[n]=0
      ;;
    "HEAD "*) [ "$n" -lt 0 ] || wt_heads[n]=${line#HEAD } ;;
    locked|"locked "*) [ "$n" -lt 0 ] || wt_locked[n]=1 ;;
  esac
done <<<"$worktrees"
if [ "$n" -lt 0 ]; then
  echo "Couldn't list worktrees, so nothing was swept." >&2
  exit 1
fi
main_checkout=${wt_paths[0]}

echo "Only worktrees under $only are swept."
if [ "$apply" -eq 0 ]; then
  in_scope=0
  stale=0
  i=0
  while [ "$i" -le "$n" ]; do
    path=${wt_paths[i]}
    reason=$(check "$path" "${wt_heads[i]}" "${wt_locked[i]}" "$main_checkout")
    case "$reason" in
      "main checkout"|"outside scope") ;;
      *) in_scope=$((in_scope + 1)) ;;
    esac
    if [ -n "$reason" ]; then
      printf 'keep    %-22s %s\n' "$reason" "$path"
    else
      printf 'remove  %-22s %s\n' "stale" "$path"
      stale=$((stale + 1))
    fi
    i=$((i + 1))
  done
  [ "$in_scope" -gt 0 ] || echo "No worktrees under $only. Pass --only <dir> to sweep somewhere else."
  echo "$stale stale worktree(s)."
  echo "Dry run. Once the user approves, pass the approved paths: --apply <path>..."
  exit 0
fi

backup="$git_common_dir/tech-lead/worktrees-$(date -u +%Y%m%dT%H%M%SZ).txt"
mkdir -p "$(dirname "$backup")"
printf '%s\n' "$worktrees" > "$backup"
echo "Backed up the worktree list to $backup"
# Only the approved paths, and only if they're still stale now. No
# --force: git refuses tracked and untracked changes. It still deletes
# ignored files, which check() looks for. No `git worktree prune`: it
# would act on worktrees outside <dir> too.
for arg in "${approved[@]}"; do
  want=$(real_path "$arg")
  match=-1
  i=0
  while [ "$i" -le "$n" ]; do
    if [ "$(real_path "${wt_paths[i]}")" = "$want" ]; then match=$i; break; fi
    i=$((i + 1))
  done
  if [ "$match" -lt 0 ]; then
    echo "skipped $arg: not a worktree of this repo"
    continue
  fi
  path=${wt_paths[match]}
  head=""
  [ ! -d "$path" ] || head=$(git -C "$path" rev-parse -q --verify HEAD || true)
  reason=$(check "$path" "$head" "${wt_locked[match]}" "$main_checkout")
  if [ -n "$reason" ]; then
    echo "kept $path: $reason"
  elif git worktree remove "$path"; then
    echo "removed $path"
  else
    echo "couldn't remove $path; left it in place" >&2
  fi
done
