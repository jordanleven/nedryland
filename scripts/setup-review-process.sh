#!/usr/bin/env bash
# Opt a repo into Jordan's review process. Safe to run again: each step
# checks what's already there first. See docs/review-process.md.
#
# Usage:
#   setup-review-process.sh [--require | --no-require] <owner/repo>
#
# 1. Creates the agent-reviewed, jordan-reviewed and curated labels, if
#    missing (existing ones keep their color and description).
# 2. Opens a draft pull request (branch `review-process`), never a push to
#    the default branch, that:
#    - adds .github/workflows/review-marks.yml, the thin caller of
#      Nedryland's shared Review Marks workflow;
#    - adds a `## Status` section to the PR template (or creates one);
#    - removes .github/workflows/drop-curated-label.yml, which Review
#      Marks replaces (the two would fight over the curated label).
#    Nothing changes if the files are already in place or the pull
#    request is already open.
# 3. Offers to make "Review Marks / Reviews Complete" a required check on
#    the default branch, once the caller is on it (requiring it before
#    would block every pull request, the setup one included). That needs
#    a public repo or a paid plan: on GitHub Free, a private repo has no
#    branch protection or rulesets, and the API answers 403. --require
#    and --no-require answer without asking.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
caller_template="$here/../docs/review-marks-caller.yml"
branch=review-process
check_context="Review Marks / Reviews Complete"

usage() {
  echo "usage: setup-review-process.sh [--require | --no-require] <owner/repo>" >&2
  exit 2
}
die() {
  echo "error: $*" >&2
  exit 1
}

require=ask
repo=""
while [ $# -gt 0 ]; do
  case "$1" in
    --require) require=yes ;;
    --no-require) require=no ;;
    -h | --help) usage ;;
    -*) usage ;;
    *)
      [ -z "$repo" ] || usage
      repo=$1
      ;;
  esac
  shift
done
[ -n "$repo" ] || usage
case "$repo" in */*) ;; *) usage ;; esac

command -v jq >/dev/null || die "jq is required"
gh auth status >/dev/null 2>&1 || die "gh isn't logged in (gh auth login)"
[ -f "$caller_template" ] || die "missing $caller_template"

info=$(gh api "repos/$repo") || die "can't read $repo"
default_branch=$(printf '%s' "$info" | jq -r .default_branch)
visibility=$(printf '%s' "$info" | jq -r .visibility)
is_admin=$(printf '%s' "$info" | jq -r '.permissions.admin // false')
echo "$repo: $visibility, default branch $default_branch"

# --- 1. Labels -----------------------------------------------------------------

ensure_label() { # <name> <color> <description>
  local err
  if err=$(gh api "repos/$repo/labels/$1" --silent 2>&1); then
    echo "label $1: already there"
    return
  fi
  case "$err" in
    *"HTTP 404"*) ;;
    *) die "can't check the $1 label: $err" ;;
  esac
  gh api -X POST "repos/$repo/labels" -f name="$1" -f color="$2" -f description="$3" --silent ||
    die "can't create the $1 label"
  echo "label $1: created"
}
ensure_label agent-reviewed 1D76DB "Head approved by the agent /code-review"
ensure_label jordan-reviewed 5319E7 "Jordan OK'd this diff; agents may curate"
ensure_label curated 0E8A16 "Commits curated for main"

# --- 2. Files, through a draft pull request ------------------------------------

open_pr=$(gh pr list --repo "$repo" --head "$branch" --state open --json url --jq '.[0].url // empty') ||
  die "can't list pull requests"
if [ -n "$open_pr" ]; then
  echo "files: setup pull request already open: $open_pr"
else
  work=$(mktemp -d "${TMPDIR:-/tmp}/setup-review-process.XXXXXX")
  trap 'rm -rf "$work"' EXIT
  gh repo clone "$repo" "$work/repo" -- -q --depth 1 --branch "$default_branch" ||
    die "can't clone $repo"
  cd "$work/repo"
  git switch -q -c "$branch"
  changes=""

  caller=.github/workflows/review-marks.yml
  if [ -e "$caller" ]; then
    echo "files: $caller already there"
  else
    mkdir -p .github/workflows
    # Bash replacement, not sed: a branch name may hold any sed delimiter.
    template_text=$(cat "$caller_template")
    printf '%s\n' "${template_text//__DEFAULT_BRANCH__/$default_branch}" >"$caller"
    git add "$caller"
    changes="$changes- Adds \`$caller\`, the caller of the shared Review Marks workflow."$'\n'
  fi

  status_section='## Status
<!--
Required. One line per review mark, each naming who gave it and the
commit it covers. Only the tech lead edits these, and Reviews Complete
and the agent-reviewed, jordan-reviewed and curated labels follow them,
so keep the format exact:
- /code-review: <approved | changes requested | blockers> on <sha>
  from a real /code-review run only
- lead: fixes checked on <sha>
  the lead checked a fix covers every finding; not a review
- Jordan: OK on <sha> (Orca item <n>)
  only after Jordan'"'"'s answer in Orca
A mark holds for any later head with the same diff against the base
(the same tree, or the same change after a rebase or squash), so these
lines aren'"'"'t re-stamped after curating. Any change to the diff drops
them. Before the review runs, write "- /code-review: pending".
-->

- /code-review: pending'

  # Every PR template GitHub would offer.
  templates=$(find . -maxdepth 3 -type f -not -path './.git/*' \
    \( -ipath './pull_request_template.md' -o -ipath './.github/pull_request_template.md' \
    -o -ipath './docs/pull_request_template.md' -o -ipath './pull_request_template/*.md' \
    -o -ipath './.github/pull_request_template/*.md' -o -ipath './docs/pull_request_template/*.md' \) | sort)
  if [ -z "$templates" ]; then
    templates=./.github/pull_request_template.md
    mkdir -p .github
    printf '%s\n' "<!-- What changed and why. -->" "" "## Validation steps" "" "1. " "" >"$templates"
    printf '%s\n' "$status_section" >>"$templates"
    git add "$templates"
    changes="$changes- Adds a PR template with a \`## Status\` section."$'\n'
  else
    while IFS= read -r template; do
      if grep -Eiq '^##[[:space:]]+Status[[:space:]]*$' "$template"; then
        echo "files: ${template#./} already has a ## Status section"
        continue
      fi
      printf '\n%s\n' "$status_section" >>"$template"
      git add "$template"
      changes="$changes- Adds a \`## Status\` section to \`${template#./}\`."$'\n'
    done <<<"$templates"
  fi

  if [ -e .github/workflows/drop-curated-label.yml ]; then
    git rm -q .github/workflows/drop-curated-label.yml
    changes="$changes- Removes \`drop-curated-label.yml\`: Reviews Complete now keeps the \`curated\` label in step with the curate-commits marker, and the two would fight over it."$'\n'
  fi

  if [ -z "$changes" ]; then
    echo "files: already in place"
  else
    # Only now, when there's something to push, does a leftover branch
    # matter.
    if git ls-remote --exit-code --heads origin "$branch" >/dev/null; then
      die "branch $branch exists on $repo with no open pull request; delete it or open its pull request first"
    fi
    git commit -q -m "chore: Adopt the shared review process" -m "Every repo Jordan's agents work on follows one review process: one
OK from Jordan per pull request, then agents curate, push and mark it
ready, and Jordan merges. Reviews Complete, from Nedryland's shared
Review Marks workflow, checks the marks and keeps the labels in step."
    git push -q origin "HEAD:refs/heads/$branch" || die "can't push $branch"
    body=$(mktemp "${TMPDIR:-/tmp}/setup-review-process-body.XXXXXX")
    {
      echo "Opts this repo into the shared review process from jordanleven/nedryland (\`docs/review-process.md\`)."
      echo
      printf '%s' "$changes"
      echo
      echo "## Validation steps"
      echo
      echo "1. Read \`.github/workflows/review-marks.yml\`: it only calls \`jordanleven/nedryland/.github/workflows/review-marks.yml@main\`."
      echo "2. After merging, open any pull request: the **Review Marks / Reviews Complete** check runs and reports its marks in the job summary."
      echo
      echo "$status_section"
    } >"$body"
    url=$(gh pr create --repo "$repo" --draft --base "$default_branch" --head "$branch" \
      --title 'Adopt the Shared Review Process' --body-file "$body") || die "can't open the pull request"
    rm -f "$body"
    echo "files: opened $url"
  fi
  cd - >/dev/null
fi

# --- 3. The required check -----------------------------------------------------

if ! err=$(gh api "repos/$repo/contents/.github/workflows/review-marks.yml?ref=$default_branch" --silent 2>&1); then
  case "$err" in
    *"HTTP 404"*)
      echo "required check: not yet; merge the setup pull request, then run this again"
      exit 0
      ;;
    *) die "can't check for the caller on $default_branch: $err" ;;
  esac
fi

if [ "$is_admin" != true ]; then
  me=$(gh api user --jq .login 2>/dev/null) || me="the gh user"
  echo "required check: needs admin rights on $repo, which $me doesn't have. Ask an admin to run this again with --require."
  exit 0
fi

if ! protection=$(gh api "repos/$repo/branches/$default_branch/protection" 2>"${TMPDIR:-/tmp}/setup-review-process.err"); then
  err=$(cat "${TMPDIR:-/tmp}/setup-review-process.err")
  case "$err" in
    *"HTTP 403"*)
      echo "required check: not available. $repo is $visibility, and GitHub's plan doesn't allow branch protection or rulesets on it (GitHub Free has none for private repos). Reviews Complete still runs as a visible check."
      exit 0
      ;;
    *"HTTP 404"*) protection="" ;;
    *) die "can't read branch protection: $err" ;;
  esac
fi

if [ -n "$protection" ] &&
  printf '%s' "$protection" | jq -e --arg c "$check_context" '.required_status_checks.contexts // [] | index($c)' >/dev/null; then
  echo "required check: \"$check_context\" is already required"
  exit 0
fi

if [ "$require" = ask ]; then
  if [ -t 0 ]; then
    printf 'Make "%s" a required check on %s? [y/N] ' "$check_context" "$default_branch"
    read -r answer
    case "$answer" in [yY]*) require=yes ;; *) require=no ;; esac
  else
    echo "required check: run again with --require to make \"$check_context\" required on $default_branch"
    exit 0
  fi
fi
if [ "$require" = no ]; then
  echo "required check: skipped"
  exit 0
fi

if [ -z "$protection" ]; then
  # No protection yet: require only this check, strict (up to date), and
  # leave admins free to bypass it in an emergency.
  jq -n --arg c "$check_context" '{
    required_status_checks: {strict: true, contexts: [$c]},
    enforce_admins: false,
    required_pull_request_reviews: null,
    restrictions: null
  }' | gh api -X PUT "repos/$repo/branches/$default_branch/protection" --input - --silent ||
    die "can't protect $default_branch"
elif printf '%s' "$protection" | jq -e '.required_status_checks' >/dev/null; then
  gh api -X POST "repos/$repo/branches/$default_branch/protection/required_status_checks/contexts" \
    -f "contexts[]=$check_context" --silent || die "can't add the required check"
else
  jq -n --arg c "$check_context" '{strict: true, contexts: [$c]}' |
    gh api -X PATCH "repos/$repo/branches/$default_branch/protection/required_status_checks" --input - --silent ||
    die "can't turn on required checks; add \"$check_context\" by hand in Settings > Branches"
fi
echo "required check: \"$check_context\" is now required on $default_branch"
