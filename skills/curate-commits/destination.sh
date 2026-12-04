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
#   dest_ref     the local remote-tracking ref for it
#   dest_sha     the branch's SHA on the remote now, or empty when the
#                remote has no such branch yet
#
# The destination is @{push}, which follows branch.<name>.pushRemote,
# remote.pushDefault and push.default. It is never simply the upstream: a
# branch made with `git checkout -b feat origin/main` has origin/main as its
# upstream, and pushing curated history there would rewrite main.
#
# Whether the destination exists is asked of the remote itself, because the
# local tracking ref can be stale, or missing in a single-branch clone.
curate_resolve_dest() {
  cur_branch=$(git symbolic-ref -q --short HEAD) ||
    curate_die "HEAD is detached. Check out the branch to curate first"

  dest_ref=$(git rev-parse --symbolic-full-name '@{push}' 2>/dev/null) || dest_ref=
  if [ -n "$dest_ref" ]; then
    # Split refs/remotes/<remote>/<branch>. Remote names may contain
    # slashes, so take the longest configured remote that matches.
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
  else
    # @{push} does not resolve when the tracking ref is missing, and some
    # git versions also fail for push.default=simple in a triangular setup.
    # Either way, push to a branch of the same name on the push remote.
    dest_remote=$(git config --get "branch.${cur_branch}.pushRemote") ||
      dest_remote=$(git config --get remote.pushDefault) ||
      dest_remote=origin
    dest_branch=$cur_branch
    dest_ref=refs/remotes/${dest_remote}/${dest_branch}
  fi
  git config --get "remote.${dest_remote}.url" >/dev/null ||
    curate_die "Remote ${dest_remote} has no URL configured"

  local out
  out=$(git ls-remote "$dest_remote" "refs/heads/${dest_branch}") ||
    curate_die "Could not reach ${dest_remote} to look up ${dest_branch}. Nothing was changed"
  dest_sha=$(printf '%s\n' "$out" | awk -v ref="refs/heads/${dest_branch}" '$2 == ref { print $1 }')
}

# Prints the branches that count as the destination repo's default, one per
# line: the one GitHub reports and the one <remote>/HEAD points at.
curate_default_branches() {
  local slug name
  if slug=$(curate_remote_slug "$dest_remote" host); then
    name=$(gh repo view "$slug" --json defaultBranchRef -q .defaultBranchRef.name 2>/dev/null) || name=
    [ -z "$name" ] || printf '%s\n' "$name"
  fi
  name=$(git ls-remote --symref "$dest_remote" HEAD 2>/dev/null |
    awk '$1 == "ref:" && $3 == "HEAD" { sub("^refs/heads/", "", $2); print $2 }') || name=
  if [ -z "$name" ]; then
    name=$(git symbolic-ref -q --short "refs/remotes/${dest_remote}/HEAD" 2>/dev/null) || name=
    name=${name#${dest_remote}/}
  fi
  [ -z "$name" ] || printf '%s\n' "$name"
}

# Curated history must never be force-pushed onto the default branch.
curate_refuse_default() {
  local defaults
  defaults=$(curate_default_branches)
  if [ -z "$defaults" ]; then
    defaults=$(printf 'main\nmaster')
    if printf '%s\n' "$defaults" | grep -qxF -- "$dest_branch"; then
      curate_die "${cur_branch} pushes to ${dest_remote}/${dest_branch}, and the default branch is unknown. Refusing to rewrite ${dest_branch}. Nothing was pushed"
    fi
  elif printf '%s\n' "$defaults" | grep -qxF -- "$dest_branch"; then
    curate_die "${cur_branch} pushes to ${dest_remote}/${dest_branch}, the default branch. Refusing to rewrite it. Nothing was pushed"
  fi
}

# Prints owner/repo for a remote, from its configured URL, or host/owner/repo
# when the second argument is "host". Handles git@host:owner/repo.git,
# ssh://, https:// and ssh host aliases (whose host is the alias).
curate_remote_slug() {
  local url host repo owner
  url=$(git config --get "remote.$1.url") || return 1
  url=${url%/}
  url=${url%.git}
  case "$url" in
    *://*)
      host=${url#*://}
      host=${host%%/*}
      ;;
    *:*)
      host=${url%%:*}
      ;;
    *)
      host=
      ;;
  esac
  host=${host##*@}
  host=${host%%:*}
  url=$(printf '%s' "$url" | tr ':' '/')
  repo=${url##*/}
  url=${url%/*}
  owner=${url##*/}
  [ -n "$owner" ] && [ -n "$repo" ] || return 1
  if [ "${2:-}" = host ]; then
    [ -n "$host" ] || return 1
    printf '%s/%s/%s' "$host" "$owner" "$repo"
  else
    printf '%s/%s' "$owner" "$repo"
  fi
}

# True if $1 is a full SHA-1 or SHA-256 object name.
curate_is_sha() {
  printf '%s' "$1" | grep -Eqx '[0-9a-f]{40}|[0-9a-f]{64}'
}
