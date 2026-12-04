#!/usr/bin/env bash
# List the repo's worktrees and say which to keep and which are stale.
# Read-only by default; pass --apply to remove the stale ones.
#
# Usage (from inside the repo):
#   sweep-worktrees.sh [--apply] [--only <dir>]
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
#   - has a process running in it (dev server, test run, agent shell)
#   - is on the head of an open PR
#   - has commits that no remote branch or merged PR contains (after a
#     `git fetch --prune` of the PR remote, which only --apply runs)
#   - has uncommitted or untracked files
#   - has ignored local files (e.g. .env files, local databases, keys,
#     even inside build output), since removing a worktree deletes its
#     ignored files
#   - was modified in the last 30 minutes (an agent may be mid-task)
# Everything else is stale. With --apply, the worktree list is backed up
# first and the stale worktrees are removed.
set -euo pipefail

usage="usage: sweep-worktrees.sh [--apply] [--only <dir>]"
apply=0
only="/tmp/claude-$(id -u)"
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) apply=1 ;;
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
# With --apply, drop remote-tracking refs for deleted branches first, so
# commits only they held don't count as pushed. Fetch only the remote gh
# uses, so one dead remote doesn't block the sweep. Dry runs don't fetch.
if [ "$apply" -eq 1 ]; then
  repo=$(gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null || true)
  remote=""
  for r in $(git remote); do
    case "$(git remote get-url "$r")" in
      *[:/]"$repo"|*[:/]"$repo".git|*[:/]"$repo"/) remote=$r; break ;;
    esac
  done
  if [ -z "$repo" ] || [ -z "$remote" ] || ! git fetch --prune --quiet "$remote"; then
    echo "Couldn't fetch the PR remote with --prune, so nothing was swept." >&2
    exit 1
  fi
else
  echo "Dry run: using existing remote-tracking refs; --apply fetches first."
fi

# Open PRs' heads are kept. Merged PRs' heads count as pushed, even after
# a squash merge deleted the branch. Merged heads this clone has also
# cover commits from before a squash merge or a force push.
load_pr_heads() {
  if ! open_heads=$(gh pr list --state open --limit 1000 --json headRefOid --jq '.[].headRefOid') ||
    ! merged_heads=$(gh pr list --state merged --limit 1000 --json headRefOid --jq '.[].headRefOid'); then
    echo "Couldn't list PRs with gh, so nothing was swept." >&2
    exit 1
  fi
  local_merged=$(printf '%s\n' $merged_heads | git cat-file --batch-check='%(objectname) %(objecttype)' 2>/dev/null | awk '$2 == "commit" { print $1 }')
}
load_pr_heads
merged_contains() {
  grep -qx "$1" <<<"$merged_heads" && return 0
  [ -n "$local_merged" ] || return 1
  # shellcheck disable=SC2086 # one argument per SHA
  [ -z "$(git rev-list -n 1 "$1" --not --remotes $local_merged)" ]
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

# Ignored dirs that are safe to lose: dependencies, caches and output. The
# ignored-files check and the recently-modified scan both use this list.
disposable_dirs="node_modules dist build out coverage .next .nuxt .output .turbo .cache .vite .parcel-cache test-results playwright-report __pycache__ .pytest_cache .venv venv target"
# Dependency dirs hold third-party keys and certs, so the secrets scan
# skips them.
dependency_dirs="node_modules .venv venv target"
disposable="^!! (.*/)?($(printf '%s\n' $disposable_dirs | sed 's/\./\\./g' | paste -sd '|' -)|\.DS_Store|[^/]*\.log)/?$"
prune_args=(\( -name .git)
for d in $disposable_dirs; do prune_args+=(-o -name "$d"); done
prune_args+=(\))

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
  local path=$1 head=$2 locked=$3 main_checkout=$4 status ignored unpushed
  if [ "$path" = "$main_checkout" ]; then
    echo "main checkout"
  elif [ ! -d "$path" ]; then
    case "$(real_path "$path")/" in
      "$only"*) echo "missing (prune)" ;;
      *) echo "outside $only" ;;
    esac
  elif path=$(real_path "$path") && [[ "$path/" != "$only"* ]]; then
    echo "outside $only"
  elif [ "$locked" = 1 ] || is_locked "$path"; then
    echo "locked"
  elif has_process "$path"; then
    echo "process running"
  elif [ -n "$head" ] && grep -qx "$head" <<<"$open_heads"; then
    echo "open PR head"
  elif [ -n "$head" ] && ! unpushed=$(git -C "$path" rev-list -n 1 "$head" --not --remotes 2>/dev/null); then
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
  elif [ -n "$(find "$path" "${prune_args[@]}" -prune -o -mmin -30 -print 2>/dev/null | head -n 1)" ]; then
    echo "recently modified"
  fi
}

main_checkout=""
in_scope=0
stale=()
path=""
head=""
locked=0
handle() {
  [ -n "$path" ] || return 0
  [ -n "$main_checkout" ] || main_checkout=$path
  local reason
  reason=$(check "$path" "$head" "$locked" "$main_checkout")
  case "$reason" in
    "main checkout"|"outside "*) ;;
    *) in_scope=$((in_scope + 1)) ;;
  esac
  if [ -n "$reason" ]; then
    printf 'keep    %-20s %s\n' "$reason" "$path"
  else
    printf 'remove  %-20s %s\n' "stale" "$path"
    stale+=("$path")
  fi
}
if ! worktrees=$(git worktree list --porcelain); then
  echo "Couldn't list worktrees, so nothing was swept." >&2
  exit 1
fi
# Read the porcelain output line by line so paths with spaces survive.
while IFS= read -r line; do
  case "$line" in
    "worktree "*) path=${line#worktree }; head=""; locked=0 ;;
    "HEAD "*) head=${line#HEAD } ;;
    locked|"locked "*) locked=1 ;;
    "") handle; path="" ;;
  esac
done < <(printf '%s\n\n' "$worktrees")

[ "$in_scope" -gt 0 ] || echo "No worktrees under $only. Pass --only <dir> to sweep somewhere else."
echo "${#stale[@]} stale worktree(s)."
[ "$apply" -eq 1 ] || { echo "Dry run. Re-run with --apply to remove them."; exit 0; }
[ "${#stale[@]}" -gt 0 ] || exit 0

backup="$git_common_dir/tech-lead/worktrees-$(date -u +%Y%m%dT%H%M%SZ).txt"
mkdir -p "$(dirname "$backup")"
git worktree list --porcelain > "$backup"
echo "Backed up the worktree list to $backup"
# No --force: git refuses tracked and untracked changes. It still deletes
# ignored files, so check each worktree again right before removing it.
# No `git worktree prune`: it would act on worktrees outside <dir> too.
load_process_cwds
load_pr_heads
for path in "${stale[@]}"; do
  reason=$(check "$path" "$(git -C "$path" rev-parse -q --verify HEAD || true)" 0 "$main_checkout")
  if [ -n "$reason" ]; then
    echo "kept $path: $reason since the check"
  elif git worktree remove "$path"; then
    echo "removed $path"
  else
    echo "couldn't remove $path; left it in place" >&2
  fi
done
