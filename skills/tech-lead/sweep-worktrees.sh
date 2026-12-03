#!/usr/bin/env bash
# List the repo's worktrees and say which to keep and which are stale.
# Read-only by default; pass --apply to remove the stale ones.
#
# Usage (from inside the repo):
#   sweep-worktrees.sh [--apply] [--only <dir-prefix>]
#
# Keeps a worktree when it:
#   - is the main checkout, or lives outside --only (e.g. another tool's)
#   - has a process running in it (dev server, test run, agent shell)
#   - is on the head of an open PR
#   - has uncommitted or untracked work (other than build/screenshot output)
#   - was modified in the last 30 minutes (an agent may be mid-task)
# Everything else is stale. With --apply, the worktree list is backed up
# first, stale worktrees are removed, and `git worktree prune` runs.
set -euo pipefail

apply=0
only=""
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) apply=1 ;;
    --only) only=$2; shift ;;
    *) echo "usage: sweep-worktrees.sh [--apply] [--only <dir-prefix>]" >&2; exit 1 ;;
  esac
  shift
done

git_common_dir=$(git rev-parse --path-format=absolute --git-common-dir)
main_checkout=$(git worktree list --porcelain | awk '/^worktree /{print $2; exit}')
open_heads=$(gh pr list --state open --limit 200 --json headRefOid --jq '.[].headRefOid' 2>/dev/null || true)
ignored_untracked='^\?\? (shots|test-results|playwright-report|\.output|dist|coverage)/'

stale=()
while read -r path head; do
  reason=""
  if [ "$path" = "$main_checkout" ]; then
    reason="main checkout"
  elif [ -n "$only" ] && [[ "$path" != "$only"* ]]; then
    reason="outside --only"
  elif [ ! -d "$path" ]; then
    reason="missing (prune)"
  elif lsof -a -d cwd -Fn 2>/dev/null | grep -q "^n$path\(/\|$\)"; then
    reason="process running"
  elif [ -n "$head" ] && grep -qx "$head" <<<"$open_heads"; then
    reason="open PR head"
  elif git -C "$path" status --porcelain | grep -vqE "$ignored_untracked"; then
    reason="uncommitted work"
  elif [ -n "$(find "$path" -maxdepth 3 -not -path '*/node_modules/*' -mmin -30 -print -quit 2>/dev/null)" ]; then
    reason="recently modified"
  fi

  if [ -n "$reason" ]; then
    printf 'keep    %-20s %s\n' "$reason" "$path"
  else
    printf 'remove  %-20s %s\n' "stale" "$path"
    stale+=("$path")
  fi
done < <(git worktree list --porcelain | awk '
  /^worktree / { path = $2; head = "" }
  /^HEAD /     { head = $2 }
  /^$/         { if (path) print path, head; path = "" }
  END          { if (path) print path, head }')

echo "${#stale[@]} stale worktree(s)."
[ "$apply" -eq 1 ] || { echo "Dry run. Re-run with --apply to remove them."; exit 0; }

backup="$git_common_dir/tech-lead/worktrees-$(date -u +%Y%m%dT%H%M%SZ).txt"
mkdir -p "$(dirname "$backup")"
git worktree list --porcelain > "$backup"
echo "Backed up the worktree list to $backup"
for path in "${stale[@]}"; do
  git worktree remove --force "$path" && echo "removed $path"
done
git worktree prune
