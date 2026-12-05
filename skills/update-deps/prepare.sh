#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "Usage: $0 <main-branch> [--new-branch <name>]" >&2
  exit 1
}

if [ $# -lt 1 ]; then
  usage
fi

main_branch=$1
new_branch=""

shift
while [[ $# -gt 0 ]]; do
  case $1 in
    --new-branch)
      if [[ $# -lt 2 || -z $2 || $2 == -* ]]; then
        usage
      fi
      new_branch=$2
      shift 2
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

# Fetch all remotes and pull latest main
git fetch --all
git checkout "$main_branch"
git pull

# Switch to the project's Node version when it pins one. This only affects
# this script's shell; later steps must run `nvm use` themselves.
if [ -f .nvmrc ] && [ -s "$HOME/.nvm/nvm.sh" ]; then
  # shellcheck source=/dev/null
  source "$HOME/.nvm/nvm.sh"
  nvm use || true
fi

# Prune remote-tracking refs and delete local merged branches. A branch
# checked out in any worktree (this one included) is kept, since git
# refuses to delete it, and a failed delete only warns.
git fetch --prune
git for-each-ref --merged "$main_branch" --format='%(refname:short) %(worktreepath)' refs/heads/ |
  while read -r branch worktree; do
    [ "$branch" != "$main_branch" ] || continue
    [ -z "$worktree" ] || continue
    git branch -d "$branch" || echo "Could not delete ${branch}; leaving it." >&2
  done

# Optionally create and check out a new branch
if [ -n "$new_branch" ]; then
  git checkout -b "$new_branch"
  echo "Checked out new branch: ${new_branch}"
fi

echo "Repository prepared (base: ${main_branch})."
