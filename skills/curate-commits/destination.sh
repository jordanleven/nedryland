# Sourced by lease.sh, push.sh and mark-curated.sh, so all three agree on
# where the curated history goes. Not meant to be run on its own.

curate_die() {
  echo "${curate_script:-curate-commits}: $1" >&2
  exit 1
}

# Sets:
#   cur_branch   the checked-out branch
#   dest_remote  the remote the push goes to
#   dest_branch  the branch on that remote
#   dest_ref     the local remote-tracking ref for it, or empty when the
#                branch has no push destination yet
#
# The destination is @{push}, which follows branch.<name>.pushRemote,
# remote.pushDefault and push.default. It is never simply the upstream: a
# branch made with `git checkout -b feat origin/main` has origin/main as its
# upstream, and pushing curated history there would rewrite main.
curate_resolve_dest() {
  cur_branch=$(git symbolic-ref -q --short HEAD) ||
    curate_die "HEAD is detached. Check out the branch to curate first"

  dest_ref=$(git rev-parse --symbolic-full-name '@{push}' 2>/dev/null) || dest_ref=
  if [ -z "$dest_ref" ]; then
    # @{push} does not resolve when the branch was never pushed, and some
    # git versions also fail for push.default=simple in a triangular setup.
    # Either way, push to a branch of the same name on the push remote.
    dest_remote=$(git config --get "branch.${cur_branch}.pushRemote") ||
      dest_remote=$(git config --get remote.pushDefault) ||
      dest_remote=origin
    git config --get "remote.${dest_remote}.url" >/dev/null ||
      curate_die "Remote ${dest_remote} has no URL configured"
    dest_branch=$cur_branch
    # Lease against it if it was pushed before. Otherwise leave dest_ref
    # empty: the push creates the branch.
    if git show-ref -q --verify "refs/remotes/${dest_remote}/${dest_branch}"; then
      dest_ref=refs/remotes/${dest_remote}/${dest_branch}
    fi
    return 0
  fi

  # Split refs/remotes/<remote>/<branch>. Remote names may contain slashes,
  # so take the longest configured remote that matches.
  dest_remote=
  local r
  for r in $(git remote); do
    case "$dest_ref" in
      "refs/remotes/${r}/"*)
        if [ ${#r} -gt ${#dest_remote} ]; then dest_remote=$r; fi
        ;;
    esac
  done
  [ -n "$dest_remote" ] ||
    curate_die "Could not tell which remote ${dest_ref} belongs to"
  dest_branch=${dest_ref#refs/remotes/${dest_remote}/}
}

# Prints the default branch of the destination repo, or nothing if unknown.
curate_default_branch() {
  local slug name
  slug=$(curate_remote_slug "$dest_remote") || slug=
  if [ -n "$slug" ]; then
    name=$(gh repo view "$slug" --json defaultBranchRef -q .defaultBranchRef.name 2>/dev/null) || name=
  else
    name=$(gh repo view --json defaultBranchRef -q .defaultBranchRef.name 2>/dev/null) || name=
  fi
  if [ -z "$name" ]; then
    name=$(git symbolic-ref -q --short "refs/remotes/${dest_remote}/HEAD" 2>/dev/null) || name=
    name=${name#${dest_remote}/}
  fi
  printf '%s' "$name"
}

# Curated history must never be force-pushed onto the default branch.
curate_refuse_default() {
  local default
  default=$(curate_default_branch)
  if [ -n "$default" ]; then
    [ "$dest_branch" != "$default" ] ||
      curate_die "${cur_branch} pushes to ${dest_remote}/${dest_branch}, the default branch. Refusing to rewrite it. Nothing was pushed"
  else
    case "$dest_branch" in
      main | master)
        curate_die "${cur_branch} pushes to ${dest_remote}/${dest_branch}, and the default branch is unknown. Refusing to rewrite ${dest_branch}. Nothing was pushed"
        ;;
    esac
  fi
}

# Prints owner/repo for a remote, from its configured URL. Handles
# git@host:owner/repo.git, ssh://, https:// and ssh host aliases.
curate_remote_slug() {
  local url repo owner
  url=$(git config --get "remote.$1.url") || return 1
  url=${url%/}
  url=${url%.git}
  url=$(printf '%s' "$url" | tr ':' '/')
  repo=${url##*/}
  url=${url%/*}
  owner=${url##*/}
  [ -n "$owner" ] && [ -n "$repo" ] || return 1
  printf '%s/%s' "$owner" "$repo"
}
