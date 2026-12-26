#!/usr/bin/env bash
# Test harness for review-marks.sh and same-diff.sh.
#
# Usage: bash .github/review-marks/test.sh
#
# Builds a throwaway origin repository, fakes `gh` with fixture files, and
# runs review-marks.sh against each case, checking its exit status and the
# label calls it makes. Needs git, jq and bash; no network.
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
script="$here/review-marks.sh"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/review-marks-test.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.com
export GIT_CONFIG_NOSYSTEM=1 HOME="$tmp/home"
mkdir -p "$HOME"
git config --global init.defaultBranch master
git config --global commit.gpgsign false

origin="$tmp/origin.git"
git init -q --bare "$origin"
git -C "$origin" config uploadpack.allowFilter true
git -C "$origin" config uploadpack.allowAnySHA1InWant true

w="$tmp/work"
git init -q "$w"
g() { git -C "$w" "$@"; }
commit() { # <file> <content> <message>
  printf '%s\n' "$2" >"$w/$1"
  g add "$1"
  g commit -q -m "$3"
  g rev-parse HEAD
}
lines() { # n lines "line 1" .. "line n" with an optional replacement "k=text"
  local n=$1 i out=""
  shift
  for i in $(seq 1 "$n"); do
    local text="line $i" r
    for r in "$@"; do
      [ "${r%%=*}" = "$i" ] && text=${r#*=}
    done
    out="$out$text"$'\n'
  done
  printf '%s' "$out"
}

# master: two files.
commit app.txt "$(lines 20)" "chore: Start" >/dev/null
m1=$(commit other.txt "one" "chore: Add other")
# The PR: edits line 10 of app.txt, then a fix on top.
g checkout -q -b feature
x=$(commit app.txt "$(lines 20 '10=changed ten')" "feat: Change ten")
x_fix=$(commit app.txt "$(lines 20 '10=changed ten' '15=fixed fifteen')" "fix: Fifteen")
# master moves: line 2, outside the PR's hunks and their 3-line context.
g checkout -q master
m2=$(commit app.txt "$(lines 20 '2=master two')" "chore: Touch two")
# The PR rebased onto the new master, same change.
g checkout -q -b rebased "$x"
g rebase -q master >/dev/null
x_rebased=$(g rev-parse HEAD)
# A PR head behind master: x itself.
# A reshaped history: the same change as x_fix squashed into one commit.
g checkout -q -b squashed "$m1"
x_squash=$(commit app.txt "$(lines 20 '10=changed ten' '15=fixed fifteen')" "feat: Change ten and fifteen")
# x_fix rebased onto m2: the same two commits.
g checkout -q -b fix-rebased "$x_fix"
g rebase -q master >/dev/null
x_fix_rebased=$(g rev-parse HEAD)
g push -q "$origin" master feature rebased squashed fix-rebased
# A commit the origin never gets.
g checkout -q -b lost "$m2"
lost=$(commit other.txt "lost" "chore: Lost")

# --- Fake gh -------------------------------------------------------------------

bin="$tmp/bin"
mkdir -p "$bin"
cat >"$bin/gh" <<'GH'
#!/usr/bin/env bash
# Fixtures: $MOCK/pr.json, $MOCK/comments.json. Calls go to $MOCK/calls.
# $MOCK/fail names an endpoint pattern that answers HTTP 502.
printf '%s\n' "$*" >>"$MOCK/calls"
if [ -f "$MOCK/fail" ] && printf '%s' "$*" | grep -q "$(cat "$MOCK/fail")"; then
  echo "gh: Bad Gateway (HTTP 502)" >&2
  exit 1
fi
args="$*"
case "$args" in
  "api graphql"*) cat "$MOCK/pr.json" ;;
  "api --paginate repos/"*"/comments"*) cat "$MOCK/comments.json" ;;
  "api repos/"*"/commits/"*)
    sha=${args#*commits/}
    sha=${sha%% *}
    if full=$(git --git-dir="$ORIGIN" rev-parse -q --verify "$sha^{commit}"); then
      echo "$full"
    else
      echo "gh: No commit found for SHA: $sha (HTTP 422)" >&2
      exit 1
    fi
    ;;
  "api -X POST "*"/labels -f labels[]="*) echo "add ${args##*labels[]=}" | cut -d' ' -f1-2 >>"$MOCK/labels" ;;
  "api -X DELETE "*"/labels/"*) label=${args##*/labels/}; echo "remove ${label%% *}" >>"$MOCK/labels" ;;
  *) echo "fake gh: unexpected call: $args" >&2; exit 1 ;;
esac
GH
chmod +x "$bin/gh"

# A git that fails any call whose arguments match $FAIL_GIT, for the
# fail-closed cases. Only on PATH when a case sets FAIL_GIT.
real_git=$(command -v git)
gitbin="$tmp/gitbin"
mkdir -p "$gitbin"
cat >"$gitbin/git" <<GIT
#!/usr/bin/env bash
if [ -n "\${FAIL_GIT:-}" ] && printf '%s' "\$*" | grep -q -- "\$FAIL_GIT"; then
  echo "fatal: simulated failure" >&2
  exit 128
fi
exec "$real_git" "\$@"
GIT
chmod +x "$gitbin/git"
export PATH="$bin:$PATH" ORIGIN="$origin"

# --- Cases ---------------------------------------------------------------------

pass=0
failed=0

# Whether <text> holds <string>, or a line that is exactly <string>. Not
# `grep -q`, which can exit before printf is done, so that pipefail reads
# the match as a miss.
has() { # <text> <string>
  case "$1" in *"$2"*) return 0 ;; esac
  return 1
}
has_line() { has $'\n'"$1"$'\n' $'\n'"$2"$'\n'; } # <text> <string>

# Set WANT_OUT to a string the script's output must hold.
# case <name> <head> <body> <comments-json> <labels-csv> <expected exit> <expected label calls> [author] [editor]
case_() {
  local name=$1 head=$2 body=$3 comments=$4 labels=$5 want_exit=$6 want_labels=$7
  local author=${8:-jordanleven} editor=${9:-jordanleven}
  export MOCK="$tmp/mock-$((pass + failed))"
  mkdir -p "$MOCK"
  : >"$MOCK/labels"
  [ -n "${FAIL:-}" ] && printf '%s' "$FAIL" >"$MOCK/fail"
  jq -n --arg body "$body" --arg head "$head" --arg labels "$labels" \
    --arg author "$author" --arg editor "$editor" '
    {data: {repository: {pullRequest: {
      state: "OPEN", isDraft: false, body: $body, headRefOid: $head,
      baseRefName: "master", author: {login: $author},
      editor: (if $editor == "" then null else {login: $editor} end),
      headRepository: {nameWithOwner: "jordanleven/example"},
      labels: {nodes: ($labels | split(",") | map(select(. != "")) | map({name: .}))}
    }}}}' >"$MOCK/pr.json"
  printf '%s' "$comments" >"$MOCK/comments.json"
  local out got_exit got_labels
  local path=$PATH
  [ -z "${FAIL_GIT:-}" ] || path="$gitbin:$PATH"
  out=$(PATH="$path" REPO=jordanleven/example PR_NUMBER=7 REMOTE_URL="file://$origin" MARKER_WAIT=0 \
    GH_TOKEN='' bash "$script" 2>&1)
  got_exit=$?
  got_labels=$(sort "$MOCK/labels" | paste -sd, -)
  local out_ok=true
  if [ -n "${WANT_OUT:-}" ] && ! has "$out" "$WANT_OUT"; then
    out_ok=false
  fi
  if [ "$got_exit" = "$want_exit" ] && [ "$got_labels" = "$want_labels" ] && $out_ok; then
    pass=$((pass + 1))
    echo "ok   $name"
  else
    failed=$((failed + 1))
    local want_out=""
    [ -z "${WANT_OUT:-}" ] || want_out=", output holding \"$WANT_OUT\""
    echo "FAIL $name: exit $got_exit (want $want_exit), labels '$got_labels' (want '$want_labels')$want_out"
    printf '%s\n' "$out" | sed 's/^/     | /'
  fi
}

status() { # lines...
  printf 'Lede.\n\n## Status\n\n'
  printf '%s\n' "$@"
  printf '\n## Checks\n\n- CI only.\n'
}
marker() { # <sha>
  jq -n --arg sha "$1" '[{user: {login: "jordanleven"}, created_at: "2026-12-12T00:00:00Z",
    body: ("<!-- curate-commits -->\nCurated for main at " + $sha + ".")}]'
}
all3="add agent-reviewed,add curated,add jordan-reviewed"

case_ "all marks on the head, up to date" "$x_rebased" \
  "$(status "- /code-review: approved on ${x_rebased:0:7}" "- Jordan: OK on ${x_rebased:0:7} (Orca item 12)")" \
  "$(marker "$x_rebased")" "" 0 "$all3"

case_ "marks on the pre-rebase head carry over (same diff on a moved base)" "$x_rebased" \
  "$(status "- /code-review: approved on $x" "- Jordan: OK on ${x:0:9} (Orca item 12)")" \
  "$(marker "$x_rebased")" "" 0 "$all3"

case_ "labels already right: no label calls" "$x_rebased" \
  "$(status "- /code-review: approved on $x" "- Jordan: OK on $x (Orca item 12)")" \
  "$(marker "$x_rebased")" "agent-reviewed,jordan-reviewed,curated" 0 ""

case_ "a fix on top drops every mark" "$x_fix" \
  "$(status "- /code-review: approved on $x" "- Jordan: OK on $x (Orca item 12)")" \
  "$(marker "$x")" "agent-reviewed,jordan-reviewed,curated" 1 \
  "remove agent-reviewed,remove curated,remove jordan-reviewed"

case_ "lead fix check after changes requested" "$x_fix" \
  "$(status "- /code-review: changes requested on $x" "- lead: fixes checked on $x_fix")" \
  "[]" "" 1 "add agent-reviewed"

case_ "a later changes-requested line wins" "$x" \
  "$(status "- /code-review: approved on $x" "- /code-review: changes requested on $x")" \
  "[]" "agent-reviewed" 1 "remove agent-reviewed"

case_ "a lead line alone isn't an agent review" "$x" \
  "$(status "- lead: fixes checked on $x")" "[]" "" 1 ""

case_ "Jordan's line needs the Orca item" "$x" \
  "$(status "- Jordan: OK on $x")" "[]" "" 1 ""

case_ "lines in a code fence don't count" "$x" \
  "$(status '```' "- /code-review: approved on $x" '```')" "[]" "" 1 ""

case_ "lines in an HTML comment don't count" "$x" \
  "$(status '<!--' "- /code-review: approved on $x" '-->' "<!-- - Jordan: OK on $x (Orca item 1) -->")" \
  "[]" "" 1 ""

case_ "a comment reopened after a close on the same line hides what follows" "$x" \
  "$(status '<!-- one' "--> <!-- two" "- /code-review: approved on $x" '-->')" \
  "[]" "" 1 ""

case_ "a heading inside an HTML comment doesn't end Status" "$x" \
  "$(status '<!--' '## Example' '-->' "- /code-review: approved on $x")" \
  "[]" "" 1 "add agent-reviewed"

case_ "curated history rebased onto master keeps the mark" "$x_fix_rebased" \
  "$(status "- /code-review: approved on $x_fix" "- Jordan: OK on $x_fix (Orca item 3)")" \
  "$(marker "$x_fix")" "" 0 "$all3"

case_ "reshaped history loses the curated mark, keeps the diff marks" "$x_squash" \
  "$(status "- /code-review: approved on $x_fix" "- Jordan: OK on $x_fix (Orca item 3)")" \
  "$(marker "$x_fix")" "curated" 1 "add agent-reviewed,add jordan-reviewed,remove curated"

case_ "behind master fails with every mark on" "$x" \
  "$(status "- /code-review: approved on $x" "- Jordan: OK on $x (Orca item 1)")" \
  "$(marker "$x")" "" 1 "$all3"

case_ "a body last edited by someone untrusted counts for nothing" "$x_rebased" \
  "$(status "- /code-review: approved on $x_rebased" "- Jordan: OK on $x_rebased (Orca item 1)")" \
  "$(marker "$x_rebased")" "" 1 "add curated" jordanleven mallory

case_ "an unknown SHA doesn't count, and isn't an error" "$x_rebased" \
  "$(status "- /code-review: approved on $lost" "- Jordan: OK on $x_rebased (Orca item 1)")" \
  "$(marker "$x_rebased")" "" 1 "add curated,add jordan-reviewed"

# --- Needs your call -----------------------------------------------------------

calls() { # lines... : a Needs your call section, then a complete Status
  printf 'Lede.\n\n## Validation steps\n\n- [ ] A box in another section.\n\n%s\n\n' "${NEEDS_HEADING:-## Needs your call}"
  printf '%s\n' "$@"
  printf '\n## Status\n\n- /code-review: approved on %s\n- Jordan: OK on %s (Orca item 1)\n' "$x_rebased" "$x_rebased"
}

WANT_OUT='open question(s) in Needs your call ("Ship it on Friday?"; "Keep the old flag?")' \
  case_ "unticked questions fail, naming them, while the marks still sync" "$x_rebased" \
  "$(calls "- [ ] Ship it on Friday?" "- [x] Use blue? Jordan: yes" "- [ ] Keep the old flag?")" \
  "$(marker "$x_rebased")" "" 1 "$all3"

case_ "ticked questions with Jordan's answers pass" "$x_rebased" \
  "$(calls "- [x] Ship it on Friday? Jordan: Monday instead" "- [X] Keep the old flag? Jordan: no")" \
  "$(marker "$x_rebased")" "" 0 "$all3"

case_ "None. passes" "$x_rebased" "$(calls "None.")" "$(marker "$x_rebased")" "" 0 "$all3"

case_ "plain sub-bullets under a ticked question pass" "$x_rebased" \
  "$(calls "- [x] Which port? Jordan: 3000" "  - context: 3000 is the default" "    - more context")" \
  "$(marker "$x_rebased")" "" 0 "$all3"

WANT_OUT='("Which port for staging?")' \
  case_ "an unticked box nested under a ticked one fails" "$x_rebased" \
  "$(calls "- [x] Which port? Jordan: 3000" "  - [ ] Which port for staging?")" \
  "$(marker "$x_rebased")" "" 1 "$all3"

# shellcheck disable=SC2016 # literal backticks, not expansions
WANT_OUT='("Use \"beta\" toggle?"; "Drop `<!--` handling?"; "Keep the old flag?"; "Rename it?")' \
  case_ "a near-miss heading, inline code, quotes and blockquotes still count" "$x_rebased" \
  "$(NEEDS_HEADING="### Needs your call (3):" calls '- [ ] Use "beta" toggle?' '- [ ] Drop `<!--` handling?' \
    "- [ ] Keep the old flag?" "> - [ ] Rename it?")" \
  "$(marker "$x_rebased")" "" 1 "$all3"

case_ "boxes in other sections, comments and code fences don't count" "$x_rebased" \
  "$(calls "None." "<!-- - [ ] <question> -->" '```' "- [ ] fenced" '```')" \
  "$(marker "$x_rebased")" "" 0 "$all3"

WANT_OUT='("Rename it?")' \
  case_ "a question counts in a body edited by someone untrusted" "$x_rebased" \
  "$(calls "- [ ] Rename it?")" "$(marker "$x_rebased")" "" 1 "add curated" jordanleven mallory

case_ "Dependabot passes untouched" "$x" "Bumps a thing." "[]" "" 0 "" "dependabot"

FAIL="api graphql" case_ "an API error reading the PR fails closed" "$x" "" "[]" "" 2 ""

FAIL="comments" case_ "an API error reading comments fails closed and drops labels" "$x_rebased" \
  "$(status "- /code-review: approved on $x_rebased" "- Jordan: OK on $x_rebased (Orca item 1)")" \
  "[]" "agent-reviewed,jordan-reviewed" 2 "remove agent-reviewed,remove jordan-reviewed"

FAIL_GIT="diff --raw" case_ "a git failure comparing commits fails closed" "$x_rebased" \
  "$(status "- /code-review: approved on $x" "- Jordan: OK on $x (Orca item 1)")" \
  "$(marker "$x_rebased")" "agent-reviewed,curated" 2 "remove agent-reviewed,remove curated"

FAIL="labels\[\]=jordan-reviewed" case_ "a label added this run is dropped when a later call fails" "$x_rebased" \
  "$(status "- /code-review: approved on $x_rebased" "- Jordan: OK on $x_rebased (Orca item 1)")" \
  "$(marker "$x_rebased")" "" 2 "add agent-reviewed,remove agent-reviewed"

# --- recheck-open-prs.sh -------------------------------------------------------

# Fixtures: $RECHECK/runs-<sha>.json, each pull request's runs, newest
# first. Pull request 1 has the head aaaa, 2 has bbbb, and so on. A
# runs-<sha>.json.next takes the file's place after one read.
rbin="$tmp/recheck-bin"
mkdir -p "$rbin"
cat >"$rbin/gh" <<'GH'
#!/usr/bin/env bash
filter=.
prev=""
for arg in "$@"; do
  [ "$prev" != --jq ] || filter=$arg
  prev=$arg
done
args="$*"
case "$args" in
  *"/pulls?state=open"*)
    n=0
    for f in "$RECHECK"/runs-*.json; do
      n=$((n + 1))
      sha=${f##*/runs-}
      echo "$n ${sha%.json}"
    done
    ;;
  *"head_sha="*)
    sha=${args#*head_sha=}
    f="$RECHECK/runs-${sha%%&*}.json"
    jq -r "$filter" "$f"
    [ ! -f "$f.next" ] || mv "$f.next" "$f"
    ;;
  *"/rerun"*)
    id=${args#*runs/}
    id=${id%%/*}
    echo "$id" >>"$RECHECK/reruns"
    if [ "$id" = "${FAIL_RERUN:-}" ]; then echo "gh: Server Error (HTTP 500)" >&2; exit 1; fi
    ;;
  *) echo "unexpected: $*" >&2; exit 1 ;;
esac
GH
chmod +x "$rbin/gh"
# recheck <name> <want exit> <want re-run ids> <runs of PR 1> [<runs of PR 2>...]
# Each run is <id>:<status>:<conclusion>[:<started>], space separated,
# newest first; <started> defaults to the id. "A | B" is A, then B from the
# second read on.
recheck_runs() { # <runs>
  jq -n --arg runs "$1" '{workflow_runs: [$runs | split(" ")[] | select(. != "") | split(":")
    | {id: (.[0] | tonumber), status: .[1], conclusion: (if .[2] == "" then null else .[2] end),
       run_started_at: "2026-12-12T00:00:\(.[3] // .[0])Z"}]}'
}
recheck() {
  local name=$1 want=$2 want_ids=$3 out got ids runs shas=(aaaa bbbb cccc dddd) i=0
  shift 3
  export RECHECK="$tmp/recheck-$((pass + failed))"
  mkdir -p "$RECHECK"
  : >"$RECHECK/reruns"
  for runs in "$@"; do
    recheck_runs "${runs%%|*}" >"$RECHECK/runs-${shas[i]}.json"
    [ "${runs#*|}" = "$runs" ] || recheck_runs "${runs#*|}" >"$RECHECK/runs-${shas[i]}.json.next"
    i=$((i + 1))
  done
  out=$(PATH="$rbin:$PATH" REPO=jordanleven/example BASE_BRANCH=master RECHECK_WAIT=2 RECHECK_POLL=1 \
    WORKFLOW_REF=jordanleven/example/.github/workflows/review-marks.yml@refs/heads/master \
    bash "$here/recheck-open-prs.sh" 2>&1)
  got=$?
  ids=$(paste -sd, "$RECHECK/reruns")
  if [ "$got" = "$want" ] && [ "$ids" = "$want_ids" ]; then
    pass=$((pass + 1)); echo "ok   recheck: $name"
  else
    failed=$((failed + 1)); echo "FAIL recheck: $name: exit $got (want $want), re-ran '$ids' (want '$want_ids')"
    printf '%s\n' "$out" | sed 's/^/     | /'
  fi
}
FAIL_RERUN=11 recheck "a failed re-run warns, the rest still run, then it fails" 2 "11,22" \
  "11:completed:success" "22:completed:success"
recheck "a check that's already failing is left alone" 0 "22" \
  "11:completed:failure" "22:completed:success"
FORCED=true recheck "a forced push rechecks a failing one too" 0 "11" "11:completed:failure"
recheck "a cancelled or timed-out run is rechecked" 0 "11,22" \
  "11:completed:cancelled" "22:completed:timed_out"
recheck "skipped runs are passed over for the last real one" 0 "11,21" \
  "13:completed:skipped 12:completed:skipped 11:completed:success" \
  "22:completed:skipped 21:completed:success 20:completed:failure"
recheck "a skipped run doesn't hide a failing one" 0 "" "12:completed:skipped 11:completed:failure"
recheck "no run, and only skipped runs, are left alone" 0 "" "" "21:completed:skipped"
recheck "runs that never started are passed over, since GitHub won't re-run them" 0 "11,21" \
  "12:completed:startup_failure 11:completed:success" \
  "23:completed:startup_failure 22:completed:skipped 21:completed:success"
FORCED=true recheck "a run that never started is all there is" 0 "" "11:completed:startup_failure"
recheck "a queued run that then skips doesn't hide a green one" 0 "11" \
  "12:queued: 11:completed:success | 12:completed:skipped 11:completed:success"
recheck "a run that passes during the push is rechecked" 0 "11" \
  "11:in_progress: | 11:completed:success"
recheck "a run that never finishes doesn't hide a green one" 0 "11" \
  "12:queued: 11:completed:success"
recheck "an older run re-run by hand to green is the latest" 0 "11" \
  "12:completed:failure 11:completed:success:50"

# --- setup-review-process.sh ---------------------------------------------------

setup="$here/../../scripts/setup-review-process.sh"
sbin="$tmp/setup-bin"
mkdir -p "$sbin"
cat >"$sbin/gh" <<'GH'
#!/usr/bin/env bash
case "$*" in
  "auth status") ;;
  "api repos/o/r") jq -n --arg b "$SETUP_BRANCH" '{default_branch: $b, visibility: "public", permissions: {admin: false}}' ;;
  "api user --jq .login") echo tester ;;
  "api repos/o/r/labels/"*) ;;
  "pr list"*) ;;
  "repo clone"*) git clone -q --depth 1 --branch "$SETUP_BRANCH" "file://$SETUP_ORIGIN" "$4" ;;
  "pr create"*)
    while [ $# -gt 0 ]; do
      [ "$1" = --body-file ] && [ -n "${SETUP_BODY:-}" ] && cp "$2" "$SETUP_BODY"
      shift
    done
    echo https://github.com/o/r/pull/1
    ;;
  "api repos/o/r/contents/"*) ;;
  *) echo "unexpected: $*" >&2; exit 1 ;;
esac
GH
chmod +x "$sbin/gh"
setup_check() { # <name> <ok?>
  if [ "$2" = 0 ]; then pass=$((pass + 1)); echo "ok   setup: $1"
  else failed=$((failed + 1)); echo "FAIL setup: $1"; printf '%s\n' "$setup_out" | sed 's/^/     | /'; fi
}

# A default branch with a slash, and no admin rights.
export SETUP_ORIGIN="$tmp/setup-origin.git" SETUP_BRANCH=release/2026
git init -q --bare "$SETUP_ORIGIN"
s="$tmp/setup-seed"
git init -q "$s"
git -C "$s" checkout -q -b "$SETUP_BRANCH"
printf 'readme\n' >"$s/README"
git -C "$s" add README
git -C "$s" commit -q -m "chore: Start"
git -C "$s" push -q "$SETUP_ORIGIN" "$SETUP_BRANCH"
setup_out=$(PATH="$sbin:$PATH" bash "$setup" o/r 2>&1)
caller=$(git --git-dir="$SETUP_ORIGIN" show review-process:.github/workflows/review-marks.yml 2>/dev/null)
has "$caller" "branches: [ 'release/2026' ]"
setup_check "a branch name with a slash lands in the caller" $?
has "$setup_out" "needs admin rights on o/r, which tester doesn't have"
setup_check "missing admin rights are named" $?
template=$(git --git-dir="$SETUP_ORIGIN" show review-process:.github/pull_request_template.md 2>/dev/null)
has_line "$template" '## Needs your call' &&
  has_line "$template" '- [ ] <question>' &&
  has_line "$template" '- [x] <question> Jordan: <answer>' &&
  [ "$(printf '%s' "$template" | awk '/^## /' | paste -sd, -)" = "## Validation steps,## Needs your call,## Status" ] &&
  [ "$(printf '%s' "$template" | jq -Rsc -L "$here/../../skills/tech-lead" 'include "status-lines"; open_questions')" = "[]" ]
setup_check "a new template has a Needs your call section above Status, with no open box" $?

# Files already in place on the default branch, with a leftover
# review-process branch: nothing to push, so the leftover doesn't matter.
git --git-dir="$SETUP_ORIGIN" update-ref "refs/heads/$SETUP_BRANCH" review-process
setup_out=$(PATH="$sbin:$PATH" bash "$setup" o/r 2>&1)
rc=$?
[ "$rc" = 0 ] && has "$setup_out" "files: already in place"
setup_check "a leftover branch doesn't matter when nothing changes" $?

# Pull requests into release branches, a PR template with an older
# Status section, and a workflow with its own approval check.
export SETUP_ORIGIN="$tmp/setup-origin2.git" SETUP_BRANCH=main SETUP_BODY="$tmp/setup-body.md"
git init -q --bare "$SETUP_ORIGIN"
s="$tmp/setup-seed2"
git init -q "$s"
git -C "$s" checkout -q -b main
mkdir -p "$s/.github/workflows"
cat >"$s/.github/workflows/ci.yml" <<'YML'
# Runs before /code-review, so it checks no approval.
on:
  push:
    branches: [ main, push-only ]
  pull_request:
    types: [ opened ]
    branches:
    - main
    - 'release--*'   # release branches
    - "!release--old"
  pull_request_target:
    branches: [
      '1.10',
      main
    ]
jobs: {}
YML
cat >"$s/.github/workflows/body.yml" <<'YML'
on:
  pull_request_target:
    branches: [ "*/stack" ]
# Needs "- /code-review: approved on <head sha>".
jobs: {}
YML
# An example heading in a comment isn't a Needs your call section.
printf '%s\n' "<!--" "## Needs your call" "-->" "## Status" "<!-- - /code-review: approved on <sha>; re-stamp it on every head -->" "" "## Checks" >"$s/.github/pull_request_template.md"
mkdir -p "$s/.github/PULL_REQUEST_TEMPLATE"
printf '%s\n' "## What changed" >"$s/.github/PULL_REQUEST_TEMPLATE/feature.md"
git -C "$s" add .
git -C "$s" commit -q -m "chore: Start"
git -C "$s" push -q "$SETUP_ORIGIN" main
setup_out=$(PATH="$sbin:$PATH" bash "$setup" o/r 2>&1)
caller=$(git --git-dir="$SETUP_ORIGIN" show review-process:.github/workflows/review-marks.yml 2>/dev/null)
has "$caller" "branches: [ 'main', '*/stack', 'release--*', '1.10' ]"
setup_check "the caller covers every pull request base, not negated or push-only ones" $?
has "$setup_out" "warning: .github/pull_request_template.md has a ## Status section without the review marks"
setup_check "an older Status section is flagged" $?
git --git-dir="$SETUP_ORIGIN" diff --quiet main review-process -- .github/pull_request_template.md
setup_check "an older Status section is left as it is" $?
has "$setup_out" "warning: .github/workflows/body.yml checks /code-review approvals itself" &&
  ! has "$setup_out" "ci.yml checks"
setup_check "a workflow's own approval check is flagged" $?
grep -q "Left for a hand edit" "$SETUP_BODY" && grep -qF ".github/workflows/body.yml" "$SETUP_BODY" &&
  grep -qF ".github/pull_request_template.md" "$SETUP_BODY"
setup_check "the pull request lists what's left for a hand edit" $?
has "$setup_out" "warning: .github/pull_request_template.md has no ## Needs your call section" &&
  grep -qF "Add a \`## Needs your call\` section above \`## Status\` in \`.github/pull_request_template.md\`" "$SETUP_BODY"
setup_check "a Status section without Needs your call is flagged" $?
feature=$(git --git-dir="$SETUP_ORIGIN" show review-process:.github/PULL_REQUEST_TEMPLATE/feature.md 2>/dev/null)
sections=$(printf '%s' "$feature" | awk '/^## /' | paste -sd, -)
has_line "$sections" "## What changed,## Needs your call,## Status"
setup_check "a template without Status gets Needs your call and Status" $?
[ "$(awk '/^## /' "$SETUP_BODY" | paste -sd, -)" = "## Validation steps,## Needs your call,## Status" ] &&
  grep -qx 'None.' "$SETUP_BODY"
setup_check "the setup pull request says None. under Needs your call" $?

# A caller set up before it covered every base: flagged, not rewritten,
# with no pull request to list it in.
c="$tmp/setup-old-caller"
git clone -q --branch review-process "file://$SETUP_ORIGIN" "$c"
sed -i.bak "s/branches: \[ .* \]/branches: [ main ]/" "$c/.github/workflows/review-marks.yml"
rm "$c/.github/workflows/review-marks.yml.bak"
git -C "$c" commit -q -am "chore: Cover only main"
git -C "$c" push -q origin HEAD:main
setup_out=$(PATH="$sbin:$PATH" bash "$setup" o/r 2>&1)
has "$setup_out" "doesn't recheck on a push to */stack, release--*, 1.10" &&
  has "$setup_out" "left for a hand edit, with no pull request" &&
  git -C "$c" diff --quiet HEAD "$(git --git-dir="$SETUP_ORIGIN" rev-parse main)"
setup_check "an older caller's missing bases are flagged" $?

# --- same-diff.sh on its own ---------------------------------------------------

sd="$here/../../skills/curate-commits/same-diff.sh"
check_sd() { # <name> <want exit> args...
  local name=$1 want=$2 got
  shift 2
  (cd "$w" && bash "$sd" "$@")
  got=$?
  if [ "$got" = "$want" ]; then
    pass=$((pass + 1))
    echo "ok   same-diff: $name"
  else
    failed=$((failed + 1))
    echo "FAIL same-diff: $name: exit $got (want $want)"
  fi
}
check_sd "rebased change matches" 0 master "$x" "$x_rebased"
check_sd "added fix doesn't match" 1 master "$x" "$x_fix"
check_sd "squash matches by diff" 0 master "$x_fix" "$x_squash"
check_sd "squash isn't the same history" 1 --history master "$x_fix" "$x_squash"
check_sd "rebase is the same history" 0 --history master "$x_fix" "$x_fix_rebased"
check_sd "unknown commit doesn't match" 1 master deadbeefdeadbeef "$x"
check_sd "usage error" 2 master "$x"

# Re-indenting a changed line is a change (patch-id would ignore it).
g checkout -q -b reindent "$x"
reindented=$(commit app.txt "$(lines 20 '10=    changed ten')" "style: Indent ten")
check_sd "re-indenting a line doesn't match" 1 master "$x" "$reindented"
check_sd "dedenting it back doesn't match either" 1 master "$reindented" "$x"

# Adding the same line in another place is a different change (patch-id
# ignores where a hunk sits). m2 changed line 2, so keep it.
g checkout -q -b add-early "$m2"
early=$(commit app.txt "$(lines 20 '5=line 5
added' '2=master two')" "feat: Add a line")
g checkout -q -b add-late "$m2"
late=$(commit app.txt "$(lines 20 '16=line 16
added' '2=master two')" "feat: Add a line")
check_sd "the same line added elsewhere doesn't match" 1 master "$early" "$late"

# Moving a line is a change: the approved commit moves line 18 to the
# top, the head moves it to the middle.
g checkout -q -b move-top "$m2"
commit app.txt "$(lines 20 '1=line 18
line 1' '18=DROP' '2=master two')" "refactor: Move eighteen" >/dev/null
sed -i.bak '/^DROP$/d' "$w/app.txt" && rm -f "$w/app.txt.bak"
g commit -q --amend -a --no-edit
move_top=$(g rev-parse HEAD)
g checkout -q -b move-mid "$m2"
commit app.txt "$(lines 20 '12=line 18
line 12' '18=DROP' '2=master two')" "refactor: Move eighteen" >/dev/null
sed -i.bak '/^DROP$/d' "$w/app.txt" && rm -f "$w/app.txt.bak"
g commit -q --amend -a --no-edit
move_mid=$(g rev-parse HEAD)
check_sd "a line moved elsewhere doesn't match" 1 master "$move_top" "$move_mid"

# The same tree on a moved base isn't the same change: this head has x's
# tree on top of m2, so it also undoes m2's change.
g checkout -q -b same-tree "$m2"
g checkout -q "$x" -- .
g commit -q -m "feat: Change ten, undoing master"
same_tree=$(g rev-parse HEAD)
check_sd "same tree on a moved base doesn't match" 1 master "$x" "$same_tree"
check_sd "same tree on the same base matches" 0 master "$x_squash" "$x_fix"

# A change on the base within the hunks' context drops the match: it errs
# towards asking again.
g checkout -q -b near-master "$m1"
near_master=$(commit app.txt "$(lines 20 '8=master eight')" "chore: Touch eight")
g checkout -q -b near-rebased "$x"
g rebase -q "$near_master" >/dev/null
check_sd "base changing a context line doesn't match" 1 "$near_master" "$x" HEAD

# A git failure is exit 2, not "doesn't match".
(cd "$w" && PATH="$gitbin:$PATH" FAIL_GIT="diff --raw" bash "$sd" master "$x" "$x_rebased")
got=$?
if [ "$got" = 2 ]; then pass=$((pass + 1)); echo "ok   same-diff: git failure exits 2"
else failed=$((failed + 1)); echo "FAIL same-diff: git failure exits 2: exit $got"; fi

# A mode-only change counts as a change.
g checkout -q -b modes "$x_rebased"
chmod +x "$w/other.txt"
g add other.txt
g commit -q -m "chore: Make other executable"
check_sd "mode-only change doesn't match" 1 master "$x_rebased" HEAD

# A binary edit counts as a change, whatever git's patch-id makes of it.
g checkout -q -b bin1 "$m2"
printf 'a\000b' >"$w/blob.bin"
g add blob.bin
g commit -q -m "feat: Add blob"
b1=$(g rev-parse HEAD)
g checkout -q -b bin2 "$m2"
printf 'a\000c' >"$w/blob.bin"
g add blob.bin
g commit -q -m "feat: Add blob"
check_sd "different binary doesn't match" 1 master "$b1" HEAD

echo
echo "$pass passed, $failed failed"
[ "$failed" = 0 ]
