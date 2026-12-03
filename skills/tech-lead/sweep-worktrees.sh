#!/usr/bin/env bash
# List the repo's worktrees and say which to keep and which are stale.
# Read-only by default; pass --apply to remove the stale ones.
#
# Usage (from inside the repo):
#   sweep-worktrees.sh [--apply] [--only <dir>]
#
# Only worktrees under <dir> are considered. It defaults to Claude's
# scratch root (/private/tmp/claude-<uid>/), so the user's checkout and
# other tools' worktrees (e.g. Orca's) are never touched unless asked.
#
# Keeps a worktree when it:
#   - is the main checkout, or lives outside <dir>
#   - is locked
#   - has a process running in it (dev server, test run, agent shell)
#   - is on the head of an open PR
#   - has commits that no branch or remote branch contains
#   - has uncommitted or untracked work (other than build/screenshot output)
#   - has ignored env files (.env, .env.local, ...)
#   - was modified in the last 30 minutes (an agent may be mid-task)
# Everything else is stale. With --apply, the worktree list is backed up
# first, stale worktrees are removed, and `git worktree prune` runs.
set -euo pipefail

usage="usage: sweep-worktrees.sh [--apply] [--only <dir>]"
apply=0
only="/private/tmp/claude-$(id -u)/"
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
# A trailing slash so /tmp/foo doesn't also match /tmp/foobar.
only="${only%/}/"

# `cd && pwd` instead of `--path-format=absolute`, which needs git 2.31+.
git_common_dir=$(cd "$(git rev-parse --git-common-dir)" && pwd)

# Fail closed: without the open PR list, a PR's worktree could look stale.
if ! open_heads=$(gh pr list --state open --limit 200 --json headRefOid --jq '.[].headRefOid'); then
  echo "Couldn't list open PRs with gh, so nothing was swept." >&2
  exit 1
fi

# Every process's cwd, once.
process_cwds=$(lsof -a -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' || true)

ignored_untracked='^\?\? (shots|test-results|playwright-report|\.output|dist|coverage)/'
env_files='^!! (.*/)?\.env'

has_process() {
  local path=$1 cwd
  while IFS= read -r cwd; do
    case "$cwd" in
      "$path"|"$path"/*) return 0 ;;
    esac
  done <<<"$process_cwds"
  return 1
}

check() {
  local path=$1 head=$2 locked=$3 main_checkout=$4
  if [ "$path" = "$main_checkout" ]; then
    echo "main checkout"
  elif [[ "$path/" != "$only"* ]]; then
    echo "outside $only"
  elif [ "$locked" = 1 ]; then
    echo "locked"
  elif [ ! -d "$path" ]; then
    echo ""
  elif has_process "$path"; then
    echo "process running"
  elif [ -n "$head" ] && grep -qx "$head" <<<"$open_heads"; then
    echo "open PR head"
  elif [ -n "$head" ] && [ -z "$(git -C "$path" for-each-ref --contains "$head" refs/heads refs/remotes)" ]; then
    echo "unpushed commits"
  elif git -C "$path" status --porcelain | grep -vqE "$ignored_untracked"; then
    echo "uncommitted work"
  elif git -C "$path" status --porcelain --ignored | grep -qE "$env_files"; then
    echo "env files"
  elif [ -n "$(find "$path" \( -name node_modules -o -name .git \) -prune -o -mmin -30 -print 2>/dev/null | head -n 1)" ]; then
    echo "recently modified"
  fi
}

main_checkout=""
stale=()
path=""
head=""
locked=0
handle() {
  [ -n "$path" ] || return 0
  [ -n "$main_checkout" ] || main_checkout=$path
  local reason
  reason=$(check "$path" "$head" "$locked" "$main_checkout")
  if [ -n "$reason" ]; then
    printf 'keep    %-20s %s\n' "$reason" "$path"
  else
    printf 'remove  %-20s %s\n' "stale" "$path"
    stale+=("$path")
  fi
}
# Read the porcelain output line by line so paths with spaces survive.
while IFS= read -r line; do
  case "$line" in
    "worktree "*) path=${line#worktree }; head=""; locked=0 ;;
    "HEAD "*) head=${line#HEAD } ;;
    locked|"locked "*) locked=1 ;;
    "") handle; path="" ;;
  esac
done < <(git worktree list --porcelain; echo)

echo "${#stale[@]} stale worktree(s)."
[ "$apply" -eq 1 ] || { echo "Dry run. Re-run with --apply to remove them."; exit 0; }
[ "${#stale[@]}" -gt 0 ] || exit 0

backup="$git_common_dir/tech-lead/worktrees-$(date -u +%Y%m%dT%H%M%SZ).txt"
mkdir -p "$(dirname "$backup")"
git worktree list --porcelain > "$backup"
echo "Backed up the worktree list to $backup"
# No --force: git refuses a worktree with changes made since the check.
for path in "${stale[@]}"; do
  if [ -d "$path" ]; then
    git worktree remove "$path" && echo "removed $path"
  fi
done
git worktree prune
