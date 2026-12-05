# shellcheck shell=bash disable=SC2034 # Sets variables its sourcers read.
# Sourced by lease.sh, push.sh and mark-curated.sh, so all three agree on
# where the curated history goes. Not meant to be run on its own.

curate_die() {
  echo "${curate_script:-curate-commits}: $1" >&2
  exit 1
}

# Branch names that count as a repo's main branch. Curated history is never
# pushed to one, whatever the default branch is. The same list survey.sh
# checks.
curate_main_names='main
master
trunk
mainline
default'

# Reads --branch <name>, which lease.sh, push.sh and mark-curated.sh all
# accept first. Sets opt_branch to the name, or empty, and curate_shift to
# the number of arguments it used.
curate_parse_branch() {
  opt_branch=
  curate_shift=0
  if [ "${1:-}" = --branch ]; then
    [ $# -ge 2 ] && [ -n "$2" ] || curate_die "--branch needs a branch name"
    opt_branch=$2
    curate_shift=2
  fi
}

# Sets:
#   cur_branch   the checked-out branch, or empty when HEAD is detached
#   dest_remote  the remote the push goes to
#   dest_branch  the branch on that remote
#   dest_ref     the local remote-tracking ref for it
#   dest_sha     the branch's SHA on the remote now, or empty when the
#                remote has no such branch yet
#   dest_named   the --branch name, or empty when the destination came
#                from the checked-out branch
#
# With a branch name in $1 (from --branch), the destination is that branch
# on branch.<name>.pushRemote, remote.pushDefault or origin. That is how a
# detached HEAD names its destination.
#
# Otherwise the destination is @{push}, which follows branch.<name>.pushRemote,
# remote.pushDefault and push.default. It is never simply the upstream: a
# branch made with `git checkout -b feat origin/main` has origin/main as its
# upstream, and pushing curated history there would rewrite main. If @{push}
# is a branch with another name (push.default=upstream on a branch made from
# origin/release, say), that is refused unless --branch names it.
#
# Whether the destination exists is asked of the remote itself, because the
# local tracking ref can be stale, or missing in a single-branch clone.
curate_resolve_dest() {
  local named=${1:-}
  dest_named=$named
  cur_branch=$(git symbolic-ref -q --short HEAD) || cur_branch=

  if [ -n "$named" ]; then
    [ "$(git check-ref-format --branch "$named" 2>/dev/null)" = "$named" ] ||
      curate_die "'${named}' is not a valid branch name. Nothing was pushed"
    dest_remote=$(git config --get "branch.${named}.pushRemote") ||
      dest_remote=$(git config --get remote.pushDefault) ||
      dest_remote=origin
    dest_branch=$named
    dest_ref=refs/remotes/${dest_remote}/${dest_branch}
  else
    [ -n "$cur_branch" ] ||
      curate_die "HEAD is detached. Check out the branch to curate, or name it with --branch <name>. Nothing was pushed"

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
      dest_branch=${dest_ref#refs/remotes/"${dest_remote}"/}
      [ "$dest_branch" = "$cur_branch" ] ||
        curate_die "${cur_branch} pushes to ${dest_remote}/${dest_branch}, a branch with another name. Refusing to rewrite it. Nothing was pushed. If ${dest_branch} really is the branch to rewrite, name it with --branch ${dest_branch}"
    else
      # @{push} does not resolve when the tracking ref is missing, and some
      # git versions also fail for push.default=simple in a triangular
      # setup. Then push to a branch of the same name on the push remote,
      # unless push.default=nothing says the branch has no destination.
      [ "$(git config --get push.default)" != nothing ] ||
        curate_die "push.default is nothing, so ${cur_branch} has no push destination. Name one with --branch <name>. Nothing was pushed"
      dest_remote=$(git config --get "branch.${cur_branch}.pushRemote") ||
        dest_remote=$(git config --get remote.pushDefault) ||
        dest_remote=origin
      dest_branch=$cur_branch
      dest_ref=refs/remotes/${dest_remote}/${dest_branch}
    fi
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
    name=${name#"${dest_remote}"/}
  fi
  [ -z "$name" ] || printf '%s\n' "$name"
}

# Curated history must never be force-pushed onto the default branch, or
# onto the base of the PR being curated. The usual main branch names are
# refused even when the default is something else (develop, say), since a
# repo's main is just as shared.
curate_refuse_default() {
  local defaults who
  if [ -n "${dest_named:-}" ]; then
    who="--branch ${dest_named}"
  else
    who="${cur_branch:-HEAD} pushes to ${dest_remote}/${dest_branch}, which"
  fi
  defaults=$(curate_default_branches)
  if printf '%s\n' "$defaults" | grep -qxF -- "$dest_branch"; then
    curate_die "${who} is the default branch of ${dest_remote}. Refusing to rewrite ${dest_branch}. Nothing was pushed"
  fi
  if printf '%s\n' "$curate_main_names" | grep -qxF -- "$dest_branch"; then
    curate_die "${who} is a main branch name. Refusing to rewrite ${dest_remote}/${dest_branch}. Nothing was pushed"
  fi

  # An open PR in the destination repo, from the branch being curated, whose
  # base is the destination: a fork's release PR into upstream's release,
  # say. If gh cannot answer, the checks above still stand.
  local slug heads
  slug=$(curate_remote_slug "$dest_remote" host) || return 0
  heads=$(gh pr list --repo "$slug" --state open --base "$dest_branch" \
    --json headRefName -q '.[].headRefName' 2>/dev/null) || return 0
  if printf '%s\n' "$heads" | grep -qxF -e "$dest_branch" -e "${cur_branch:-$dest_branch}"; then
    curate_die "${dest_remote}/${dest_branch} is the base of the PR being curated. Refusing to rewrite it. Nothing was pushed"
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
