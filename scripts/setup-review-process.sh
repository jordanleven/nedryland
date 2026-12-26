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
#      Nedryland's shared Review Marks workflow, rechecking open pull
#      requests on a push to the default branch or to any branch the
#      repo's other workflows take pull requests into;
#    - adds `## Needs your call` and `## Status` sections to the PR
#      template (or creates one with both);
#    - removes .github/workflows/drop-curated-label.yml, which Review
#      Marks replaces (the two would fight over the curated label).
#    Nothing changes if the files are already in place or the pull
#    request is already open. It warns about what it leaves for a hand
#    edit: a `## Status` section that doesn't describe the review marks,
#    a template with a `## Status` section but no `## Needs your call`
#    one, and other workflows that check a /code-review approval
#    themselves.
# 3. Offers to make "Review Marks / Reviews Complete" a required check on
#    the default branch, once the caller is on it (requiring it before
#    would block every pull request, the setup one included). That needs
#    a public repo or a paid plan: on GitHub Free, a private repo has no
#    branch protection or rulesets, and the API answers 403. A private
#    repo's caller must pass `required: true` first, or an event that
#    skips the job would block the pull request. --require and
#    --no-require answer without asking.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
caller_template="$here/../docs/review-marks-caller.yml"
status_lib="$here/../skills/tech-lead"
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
[ -f "$status_lib/status-lines.jq" ] || die "missing $status_lib/status-lines.jq"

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
# Branch patterns from workflow triggers, one per line, read with Ruby's
# YAML parser (macOS and GitHub's runners ship it):
#   workflow_branches bases <file>...   every pattern in the `branches:`
#       filter of a pull_request or pull_request_target trigger: the
#       branches pull requests can target
#   workflow_branches push <file>...    every pattern in a push trigger's
#       `branches:` filter
# Negated patterns are left out. A file it can't parse is skipped with a
# warning; with no Ruby it fails.
workflow_branches() { # <bases | push> <file>...
  command -v ruby >/dev/null || return 1
  # shellcheck disable=SC2016 # Ruby code, not shell
  ruby --disable-gems -ryaml -e '
    events = ARGV.shift == "push" ? ["push"] : ["pull_request", "pull_request_target"]
    ARGV.each do |file|
      begin
        doc = YAML.safe_load(File.read(file))
      rescue StandardError => e
        warn "warning: cannot read #{file} (#{e.message.lines.first.strip}); its branch filters are left out"
        next
      end
      next unless doc.is_a?(Hash)
      # YAML 1.1 reads a bare `on` key as true.
      on = doc.key?("on") ? doc["on"] : doc[true]
      next unless on.is_a?(Hash)
      events.each do |event|
        trigger = on[event]
        next unless trigger.is_a?(Hash)
        Array(trigger["branches"]).each do |pattern|
          pattern = pattern.to_s
          puts pattern unless pattern.empty? || pattern.start_with?("!")
        end
      end
    end
  ' "$@"
}

# The `required` input the caller on stdin passes to Review Marks: true,
# false, or nothing when it's unset. Fails when it can't be read.
caller_required() {
  command -v ruby >/dev/null || return 1
  # shellcheck disable=SC2016 # Ruby code, not shell
  ruby --disable-gems -ryaml -e '
    begin
      doc = YAML.safe_load($stdin.read)
    rescue StandardError
      exit 1
    end
    jobs = doc.is_a?(Hash) ? doc["jobs"] : nil
    (jobs.is_a?(Hash) ? jobs.values : []).each do |job|
      next unless job.is_a?(Hash) && job["uses"].to_s.include?("/review-marks.yml@")
      puts job["with"]["required"] if job["with"].is_a?(Hash) && job["with"].key?("required")
    end
  '
}

# A YAML flow-list entry, always single-quoted, so a name like 1.10,
# 2024 or true stays a string.
yaml_item() {
  local q="'"
  printf "'%s'" "${1//$q/$q$q}"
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

  hand_edits=""
  caller=.github/workflows/review-marks.yml
  # A push to any base rechecks the open pull requests into it, so the
  # caller covers the default branch and every branch the repo's other
  # workflows take pull requests into.
  workflows=()
  while IFS= read -r workflow; do
    [ "$workflow" = "./$caller" ] || workflows+=("$workflow")
  done < <(find ./.github/workflows -maxdepth 1 -type f \( -name '*.yml' -o -name '*.yaml' \) 2>/dev/null | sort)
  bases=$default_branch
  if [ ${#workflows[@]} -gt 0 ]; then
    if found=$(workflow_branches bases "${workflows[@]}"); then
      bases=$(printf '%s\n%s\n' "$default_branch" "$found" | awk 'NF && !seen[$0]++')
    else
      echo "warning: Ruby isn't installed, so the workflows' branch filters weren't read; the caller covers only $default_branch" >&2
      hand_edits="$hand_edits- Add any branch pull requests here target, besides \`$default_branch\`, to the \`push\` trigger in \`$caller\`."$'\n'
    fi
  fi
  if [ -e "$caller" ]; then
    echo "files: $caller already there"
    # One set up before the caller covered every base may miss some.
    if have=$(workflow_branches push "$caller"); then
      missing=$(printf '%s\n' "$bases" | while IFS= read -r base; do
        printf '%s\n' "$have" | grep -qxF -- "$base" || printf '%s\n' "$base"
      done)
      if [ -n "$missing" ]; then
        list=$(printf '%s\n' "$missing" | paste -sd, - | sed 's/,/, /g')
        echo "warning: $caller doesn't recheck on a push to $list; add it to its push trigger by hand" >&2
        hand_edits="$hand_edits- Add $list to the \`push\` trigger's branches in \`$caller\`, so pull requests into it are rechecked when it moves."$'\n'
      fi
    fi
  else
    items=""
    while IFS= read -r base; do
      items="${items:+$items, }$(yaml_item "$base")"
    done <<<"$bases"
    mkdir -p .github/workflows
    # Bash replacement, not sed: a branch name may hold any sed delimiter.
    template_text=$(cat "$caller_template")
    printf '%s\n' "${template_text//__BASE_BRANCHES__/$items}" >"$caller"
    git add "$caller"
    echo "files: $caller rechecks pull requests on a push to $items"
    changes="$changes- Adds \`$caller\`, the caller of the shared Review Marks workflow. It rechecks open pull requests on a push to $items."$'\n'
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

  needs_section='## Needs your call
<!--
Questions for Jordan, one checkbox each:
- [ ] <question>
When he answers, the tech lead ticks the box and appends his answer:
- [x] <question> Jordan: <answer>
Reviews Complete fails while any box here is unticked. With nothing
open, write "None.".
-->

None.'

  # Every PR template GitHub would offer.
  templates=$(find . -maxdepth 3 -type f -not -path './.git/*' \
    \( -ipath './pull_request_template.md' -o -ipath './.github/pull_request_template.md' \
    -o -ipath './docs/pull_request_template.md' -o -ipath './pull_request_template/*.md' \
    -o -ipath './.github/pull_request_template/*.md' -o -ipath './docs/pull_request_template/*.md' \) | sort)
  if [ -z "$templates" ]; then
    templates=./.github/pull_request_template.md
    mkdir -p .github
    printf '%s\n' "<!-- What changed and why. -->" "" "## Validation steps" "" "1. " "" >"$templates"
    printf '%s\n\n%s\n' "$needs_section" "$status_section" >>"$templates"
    git add "$templates"
    changes="$changes- Adds a PR template with \`## Needs your call\` and \`## Status\` sections."$'\n'
  else
    while IFS= read -r template; do
      # Read as Reviews Complete reads it: a heading in a code fence or
      # an HTML comment isn't one.
      has_needs=$(jq -Rs -L "$status_lib" 'include "status-lines"; has_needs_your_call' "$template") ||
        die "can't read ${template#./}"
      if grep -Eiq '^##[[:space:]]+Status[[:space:]]*$' "$template"; then
        # Up to date only when the section names the lead's and Jordan's
        # marks; an older one may still say to re-stamp the approval on
        # every head. Its other lines are the repo's own, so it's left for
        # a hand edit rather than rewritten.
        section=$(awk 'tolower($0) ~ /^##[[:space:]]+status[[:space:]]*$/ { s = 1; next }
          s && /^##?([[:space:]]|$)/ { s = 0 } s' "$template")
        if printf '%s' "$section" | grep -qF -- '- lead: fixes checked on' &&
          printf '%s' "$section" | grep -qF -- '- Jordan: OK on'; then
          echo "files: ${template#./} already has a ## Status section"
        else
          echo "warning: ${template#./} has a ## Status section without the review marks; update it by hand (docs/review-process.md)" >&2
          hand_edits="$hand_edits- Update the \`## Status\` section of \`${template#./}\` to describe the review marks (\`- lead: fixes checked on\`, \`- Jordan: OK on\`) and the same-diff rule."$'\n'
        fi
        # A Needs your call section goes above Status, among the repo's
        # own sections, so it's left for a hand edit too.
        if $has_needs; then
          echo "files: ${template#./} already has a ## Needs your call section"
        else
          echo "warning: ${template#./} has no ## Needs your call section; add one above ## Status by hand (docs/review-process.md)" >&2
          hand_edits="$hand_edits- Add a \`## Needs your call\` section above \`## Status\` in \`${template#./}\`: one \`- [ ] <question>\` box per open question, ticked with \`- [x] <question> Jordan: <answer>\` once answered, or \`None.\`. Reviews Complete fails while a box is unticked."$'\n'
        fi
        continue
      fi
      if $has_needs; then
        printf '\n%s\n' "$status_section" >>"$template"
        changes="$changes- Adds a \`## Status\` section to \`${template#./}\`."$'\n'
      else
        printf '\n%s\n\n%s\n' "$needs_section" "$status_section" >>"$template"
        changes="$changes- Adds \`## Needs your call\` and \`## Status\` sections to \`${template#./}\`."$'\n'
      fi
      git add "$template"
    done <<<"$templates"
  fi

  if [ -e .github/workflows/drop-curated-label.yml ]; then
    git rm -q .github/workflows/drop-curated-label.yml
    changes="$changes- Removes \`drop-curated-label.yml\`: Reviews Complete now keeps the \`curated\` label in step with the curate-commits marker, and the two would fight over it."$'\n'
  fi

  # Other workflows that check a /code-review approval themselves, likely
  # on the exact head SHA, which a curate breaks: they name the mark's
  # "code-review: approved" text. Reviews Complete owns approval now, so
  # they're listed for a hand edit.
  old_checks=$(grep -lE -- 'code-review:.{0,8}approved' .github/workflows/*.yml .github/workflows/*.yaml 2>/dev/null |
    grep -vxE '\.github/workflows/(review-marks|drop-curated-label)\.ya?ml' || true)
  while IFS= read -r workflow; do
    [ -n "$workflow" ] || continue
    echo "warning: $workflow checks /code-review approvals itself; Reviews Complete owns approval now, so drop or align that check by hand" >&2
    hand_edits="$hand_edits- \`$workflow\` checks \`/code-review\` approvals itself. Reviews Complete owns approval now, with the same-diff rule; drop that check or align it."$'\n'
  done <<<"$old_checks"

  if [ -z "$changes" ]; then
    echo "files: already in place"
    if [ -n "$hand_edits" ]; then
      echo "files: left for a hand edit, with no pull request to list them:"
      printf '%s' "$hand_edits"
    fi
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
    # GitHub's remote notices (the pull request link, Dependabot alerts)
    # are noise here; they're shown only if the push fails.
    git push -q origin "HEAD:refs/heads/$branch" 2>"$work/push.err" || {
      cat "$work/push.err" >&2
      die "can't push $branch"
    }
    body=$(mktemp "${TMPDIR:-/tmp}/setup-review-process-body.XXXXXX")
    {
      echo "Opts this repo into the shared review process from jordanleven/nedryland (\`docs/review-process.md\`)."
      echo
      printf '%s' "$changes"
      echo
      if [ -n "$hand_edits" ]; then
        echo "Left for a hand edit in this pull request:"
        echo
        printf '%s' "$hand_edits"
        echo
      fi
      echo "## Validation steps"
      echo
      echo "1. Read \`.github/workflows/review-marks.yml\`: it only calls \`jordanleven/nedryland/.github/workflows/review-marks.yml@main\`."
      echo "2. After merging, open any pull request: the **Review Marks / Reviews Complete** check runs and reports its marks in the job summary."
      echo
      echo "$needs_section"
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

if ! caller_text=$(gh api "repos/$repo/contents/.github/workflows/review-marks.yml?ref=$default_branch" \
  -H "Accept: application/vnd.github.raw+json" 2>&1); then
  case "$caller_text" in
    *"HTTP 404"*)
      echo "required check: not yet; merge the setup pull request, then run this again"
      exit 0
      ;;
    *) die "can't check for the caller on $default_branch: $caller_text" ;;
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

# Unless `required` is on (the default in a public repo), events that can't
# change the marks skip the job, and a skipped run hides the check.
if ! caller_says=$(caller_required <<<"$caller_text"); then
  echo "required check: skipped. Can't read .github/workflows/review-marks.yml on $default_branch: Ruby isn't installed, or the file isn't valid YAML."
  exit 0
fi
always_reports=false
if [ "$caller_says" = true ] || { [ "$visibility" = public ] && [ "$caller_says" != false ]; }; then
  always_reports=true
fi
fix_caller="In $repo ($visibility), .github/workflows/review-marks.yml must pass \`required: true\` under its job's \`with:\`, or an event that skips the job would block the pull request."
[ "$visibility" = public ] || fix_caller="$fix_caller Each pull request event then bills a minute."

if [ -n "$protection" ] &&
  printf '%s' "$protection" | jq -e --arg c "$check_context" '.required_status_checks.contexts // [] | index($c)' >/dev/null; then
  echo "required check: \"$check_context\" is already required"
  $always_reports || echo "warning: $fix_caller" >&2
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

if ! $always_reports; then
  echo "required check: not yet. $fix_caller Merge that, then run this again."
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
