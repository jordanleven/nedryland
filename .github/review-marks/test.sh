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
# Fixtures: $MOCK/pr.json, $MOCK/comments.json, $MOCK/timeline.json and
# $MOCK/activity.json (whose entries name their ref). Calls go to
# $MOCK/calls.
# $MOCK/fail names an endpoint pattern that answers HTTP 502.
printf '%s\n' "$*" >>"$MOCK/calls"
if [ -f "$MOCK/fail" ] && printf '%s' "$*" | grep -q "$(cat "$MOCK/fail")"; then
  echo "gh: Bad Gateway (HTTP 502)" >&2
  exit 1
fi
args="$*"
filter=.
ref=""
prev=""
for arg in "$@"; do
  [ "$prev" != --jq ] || filter=$arg
  case "$arg" in ref=*) ref=${arg#ref=} ;; esac
  prev=$arg
done
case "$args" in
  "api graphql"*timelineItems*) jq -r "$filter" "$MOCK/timeline.json" ;;
  "api graphql"*) cat "$MOCK/pr.json" ;;
  *"/activity"*)
    # A page holds 100 entries, newest first.
    case "$args" in *--paginate*) page='.' ;; *) page='.[:100]' ;; esac
    jq --arg ref "$ref" "map(select(.ref == \$ref)) | $page" "$MOCK/activity.json"
    ;;
  "repo view "*) echo jordanleven/example ;;
  "api --paginate repos/"*"/comments"*) cat "$MOCK/comments.json" ;;
  "api repos/"*"/commits/"*)
    sha=${args#*commits/}
    sha=${sha%% *}
    if full=$(FAIL_GIT='' git --git-dir="$ORIGIN" rev-parse -q --verify "$sha^{commit}"); then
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

# Set WANT_OUT to a string the script's output must hold, BASE to the base
# branch (default: master), and TIMELINE and ACTIVITY to JSON arrays of the
# pull request's base events and the repository's pushes (default: none).
# case <name> <head> <body> <comments-json> <labels-csv> <expected exit> <expected label calls> [author] [editor]
case_() {
  local name=$1 head=$2 body=$3 comments=$4 labels=$5 want_exit=$6 want_labels=$7
  local author=${8:-jordanleven} editor=${9:-jordanleven}
  export MOCK="$tmp/mock-$((pass + failed))"
  mkdir -p "$MOCK"
  : >"$MOCK/labels"
  [ -n "${FAIL:-}" ] && printf '%s' "$FAIL" >"$MOCK/fail"
  jq -n --arg body "$body" --arg head "$head" --arg labels "$labels" \
    --arg author "$author" --arg editor "$editor" --arg base "${BASE:-master}" '
    {data: {repository: {pullRequest: {
      state: "OPEN", isDraft: false, body: $body, headRefOid: $head,
      baseRefName: $base, author: {login: $author},
      editor: (if $editor == "" then null else {login: $editor} end),
      headRepository: {nameWithOwner: "jordanleven/example"},
      labels: {nodes: ($labels | split(",") | map(select(. != "")) | map({name: .}))}
    }}}}' >"$MOCK/pr.json"
  printf '%s' "$comments" >"$MOCK/comments.json"
  mock_history "${BASE:-master}" "${TIMELINE:-[]}" "${ACTIVITY:-[]}"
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

mock_history() { # <base> <timeline> <activity>
  jq -n --arg base "$1" --argjson nodes "$2" '{data: {repository: {pullRequest: {
    createdAt: "2026-12-12T08:00:00Z", baseRefName: $base, headRefName: "feat/head", timelineItems: {nodes: $nodes, pageInfo: {hasNextPage: false}}}}}}' >"$MOCK/timeline.json"
  printf '%s' "$3" >"$MOCK/activity.json"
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

# --- Stacked pull requests ------------------------------------------------------

# Two commits on the base's branch, and the pull request's one on top.
g checkout -q -b s-old "$m2"
commit base.txt "one" "feat: Start the base" >/dev/null
t_old=$(commit base.txt "two" "feat: Finish the base")
g checkout -q -b s-x
s_x=$(commit stack.txt "stacked" "feat: Stack a change")
onto() { # <branch> <start> <commit>... : replays commits on <start>
  local branch=$1 start=$2
  shift 2
  g checkout -q -b "$branch" "$start"
  g cherry-pick "$@" >/dev/null 2>&1
  g rev-parse HEAD
}
# The base curated: the same content in one commit.
g checkout -q -b s-curated "$m2"
t_cur=$(commit base.txt "two" "feat: Add the base")
s_cur=$(onto s-cur-head "$t_cur" "$s_x")
s_cur_more=$(commit more.txt "more" "feat: Add more")
# The base restacked with a real change, twice.
g checkout -q -b s-changed "$m2"
t_new=$(commit base.txt "three" "feat: Change the base")
s_new=$(onto s-new-head "$t_new" "$s_x")
g checkout -q -b s-changed-again "$m2"
t_new2=$(commit base.txt "four" "feat: Change the base again")
s_new2=$(onto s-new2-head "$t_new2" "$s_x")
# The base merged by rebase into another branch, which moved on.
g checkout -q -b s-trunk "$m2"
commit trunk.txt "trunk" "chore: Move trunk" >/dev/null
trunk=$(commit base.txt "two" "feat: Add the base")
s_trunk=$(onto s-trunk-head "$trunk" "$s_x")
# An extra commit below the approved one, on the base's branch.
g checkout -q -b s-extra "$t_old"
t_extra=$(commit extra.txt "extra" "feat: Slip this in")
s_extra=$(onto s-extra-head "$t_extra" "$s_x")
s_extra_new=$(onto s-extra-new-head "$t_new" "$t_extra" "$s_x")
s_extra_trunk=$(onto s-extra-trunk-head "$trunk" "$t_extra" "$s_x")
# The new base merged into the branch, instead of a rebase.
g checkout -q -b s-merged-head "$s_x"
g merge -q -X theirs --no-edit "$trunk" >/dev/null
s_merged=$(g rev-parse HEAD)
# The base reset to where the extra commit isn't.
g branch s-reset "$t_old"
g push -q "$origin" s-old s-x s-curated s-cur-head s-changed s-new-head s-changed-again s-new2-head \
  s-trunk s-trunk-head s-extra s-extra-head s-extra-new-head s-extra-trunk-head s-merged-head s-reset

# The pull request opened at 08:00, and its approved commit was pushed at
# $HEAD_AT (default: 08:30).
none=0000000000000000000000000000000000000000
push_() { # <type> <time> <before> <after> [branch]
  jq -cn --arg type "$1" --arg at "2026-12-12T$2Z" --arg before "$3" --arg after "$4" --arg ref "refs/heads/${5:-feat/base}" \
    '{activity_type: $type, timestamp: $at, before: $before, after: $after, ref: $ref}'
}
event() { # <type> <time> [<fields>]
  jq -cn --arg type "$1" --arg at "2026-12-12T$2Z" --argjson more "${3:-null}" '{__typename: $type, createdAt: $at} + $more'
}
forced() { event BaseRefForcePushedEvent "$1" "$(jq -cn --arg sha "$2" '{beforeCommit: (if $sha == "" then null else {oid: $sha} end)}')"; }
retargeted() { event AutomaticBaseChangeSucceededEvent "$1" "{\"oldBase\": \"$2\"}"; }
moved() { event BaseRefChangedEvent "$1" "{\"previousRefName\": \"$2\"}"; }
list() { [ $# = 0 ] || printf '%s\n' "$@" | jq -cs .; }
stack_case() { # <name> <base> <approved> <head> <want exit> <want labels> <events> <pushes, oldest first>
  local log
  log=$(jq -cn --argjson log "${8:-[]}" --argjson head "$(push_ push "${HEAD_AT:-08:30:00}" "$none" "$3" feat/head)" '$log + [$head] | reverse')
  BASE=$2 TIMELINE=${7:-[]} ACTIVITY=$log case_ "stack: $1" "$4" \
    "$(status "- /code-review: approved on $3" "- Jordan: OK on $3 (Orca item 1)")" "$(marker "$3")" "" "$5" "$6"
}
# The base's branch: created at <first>, then force-pushed to each later one,
# at 10:00, 11:00 and so on. The events and pushes go in $ev and $log.
rewrite() { # <branch> <first> <next>...
  local branch=$1 was=$2 hour=10
  shift 2
  ev="" log=$(push_ branch_creation 07:00:00 "$none" "$was" "$branch")
  while [ $# -gt 0 ]; do
    ev="$ev$(forced "$hour:00:01" "$was")"$'\n'
    log="$log"$'\n'"$(push_ force_push "$hour:00:00" "$was" "$1" "$branch")"
    was=$1
    hour=$((hour + 1))
    shift
  done
  ev=$(list "$ev") log=$(list "$log")
}

rewrite s-curated "$t_old" "$t_cur"
stack_case "base curated, same change" s-curated "$s_x" "$s_cur" 0 "$all3" "$ev" "$log"
stack_case "the branch gains a commit" s-curated "$s_x" "$s_cur_more" 1 "" "$ev" "$log"
WANT_OUT="has dropped, so no mark can hold" \
  stack_case "base rewritten, not restacked yet" s-curated "$s_x" "$s_x" 1 "" "$ev" "$log"
HEAD_AT=10:30:00 stack_case "marks from a head pushed after the rewrite, still on the old base" \
  s-curated "$s_x" "$s_cur" 0 "$all3" "$ev" "$log"
FAIL="timelineItems" stack_case "an API error reading the base's history fails closed" s-curated "$s_x" "$s_cur" 2 "" "$ev" "$log"
FAIL="/activity" stack_case "an API error reading the base's pushes fails closed" s-curated "$s_x" "$s_cur" 2 "" "$ev" "$log"
FAIL_GIT="$t_old" stack_case "an old base that fails to fetch is an error, not lost" s-curated "$s_x" "$s_cur" 2 "" "$ev" "$log"

rewrite s-changed "$t_old" "$t_new"
stack_case "base restacked with real changes, same change" s-changed "$s_x" "$s_new" 0 "$all3" "$ev" "$log"
stack_case "an extra commit the approval did cover" s-changed "$s_extra" "$s_extra_new" 0 "$all3" "$ev" "$log"
stack_case "an extra commit added below the change" s-changed "$s_x" "$s_extra_new" 1 "" "$ev" "$log"
stack_case "part of the approved change dropped" s-changed "$s_extra" "$s_new" 1 "" "$ev" "$log"
rewrite s-changed-again "$t_old" "$t_new" "$t_new2"
stack_case "base rewritten twice" s-changed-again "$s_x" "$s_new2" 0 "$all3" "$ev" "$log"
HEAD_AT=10:30:00 stack_case "marks from between two rewrites" s-changed-again "$s_new" "$s_new2" 0 "$all3" "$ev" "$log"

rewrite s-changed "$t_extra" "$t_new"
stack_case "an extra commit carried through a restack" s-changed "$s_extra" "$s_extra_new" 1 "" "$ev" "$log"
rewrite s-reset "$t_extra" "$t_old"
stack_case "an extra commit dropped from the base, same head" s-reset "$s_extra" "$s_extra" 1 "" "$ev" "$log"
stack_case "an extra commit dropped from the base while closed" s-reset "$s_extra" "$s_extra" 1 "" \
  "$(list "$(event ClosedEvent 09:30:00)")" "$log"
# The base gets the approved change's first commit after the approval, then
# loses it again.
brief=$(list "$(push_ branch_creation 07:00:00 "$none" "$t_old" s-reset)" "$(push_ push 09:00:00 "$t_old" "$t_extra" s-reset)" \
  "$(push_ force_push 10:00:00 "$t_extra" "$t_old" s-reset)")
stack_case "part of the approved change passes through the base" s-reset "$s_extra" "$s_x" 1 "" "$ev" "$brief"
stack_case "part of the approved change lands in the base for good" s-extra "$s_extra" "$s_extra" 0 "$all3" \
  "$(list "$(event ClosedEvent 09:30:00)")" \
  "$(list "$(push_ branch_creation 07:00:00 "$none" "$t_old" s-extra)" "$(push_ push 09:00:00 "$t_old" "$t_extra" s-extra)")"

on_trunk=$(push_ branch_creation 07:00:00 "$none" "$trunk" s-trunk)
created=$(push_ branch_creation 07:00:00 "$none" "$t_old")
ev=$(list "$(retargeted 12:00:00 feat/base)")
log=$(list "$on_trunk" "$created" "$(push_ branch_deletion 12:00:01 "$t_old" "$none")")
stack_case "base merged and retargeted" s-trunk "$s_x" "$s_trunk" 0 "$all3" "$ev" "$log"
stack_case "retargeted before the base merged" master "$s_x" "$s_x" 1 "" "$ev" \
  "$(list "$(push_ branch_creation 07:00:00 "$none" "$m2" master)" "$created")"
WANT_OUT="has dropped, so no mark can hold" \
  stack_case "the new base merged in, on top of the old one" s-trunk "$s_merged" "$s_merged" 1 "" "$ev" "$log"
ev=$(list "$(moved 12:00:00 feat/base)")
stack_case "the old base is pushed right after the retarget" s-trunk "$s_x" "$s_trunk" 0 "$all3" "$ev" \
  "$(list "$on_trunk" "$created" "$(push_ force_push 12:00:05 "$t_old" "$s_x")")"
stack_case "an extra commit dropped from the old base after the retarget" s-trunk "$s_extra" "$s_extra_trunk" 1 "" "$ev" \
  "$(list "$on_trunk" "$(push_ branch_creation 07:00:00 "$none" "$t_extra")" "$(push_ force_push 15:00:00 "$t_extra" "$t_old")")"
stack_case "the old base has pages of later pushes" s-trunk "$s_x" "$s_trunk" 0 "$all3" "$ev" \
  "$(jq -cn --argjson trunk "$on_trunk" --argjson old "$created" --argjson new "$(push_ push 15:00:00 "$t_old" "$t_extra")" \
    '[$trunk, $old] + [range(120) | $new]')"
stack_case "retargeted onto the base it's stacked on" s-old "$s_x" "$s_x" 0 "$all3" "$(list "$(moved 08:10:00 master)")" \
  "$(list "$(push_ branch_creation 07:00:00 "$none" "$m2" master)" "$(push_ branch_creation 07:00:00 "$none" "$t_old" s-old)")"

WANT_OUT="can't be read" stack_case "no record of the old base" s-trunk "$s_x" "$s_trunk" 1 "" \
  "$(list "$(moved 12:00:00 feat/base)")" "$(list "$(push_ branch_creation 07:00:00 "$none" "$trunk" s-trunk)")"
rewrite s-curated "$t_old" "$t_cur"
WANT_OUT="can't be read" stack_case "GitHub no longer names the old base" s-curated "$s_x" "$s_cur" 1 "" \
  "$(list "$(forced 10:00:01 "")")" "$log"
rewrite s-curated "$t_old" "$lost" "$t_cur"
WANT_OUT="can't be read" stack_case "GitHub no longer serves an old base" s-curated "$s_x" "$s_cur" 1 "" "$ev" "$log"
stack_case "a rewrite missing from the pushes still counts" s-curated "$s_extra" "$s_cur" 1 "" \
  "$(list "$(forced 10:00:01 "$t_extra")")" "$(list "$(push_ branch_creation 07:00:00 "$none" "$t_cur" s-curated)")"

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
recheck "the newest run is re-run, even if it skipped the job" 0 "13,22" \
  "13:completed:skipped 12:completed:skipped 11:completed:success" \
  "22:completed:skipped 21:completed:success 20:completed:failure"
recheck "a skipped run doesn't hide a failing one" 0 "" "12:completed:skipped 11:completed:failure"
recheck "no run, and only skipped runs, are left alone" 0 "" "" "21:completed:skipped"
recheck "runs that never started are passed over, since GitHub won't re-run them" 0 "11,22" \
  "12:completed:startup_failure 11:completed:success" \
  "23:completed:startup_failure 22:completed:skipped 21:completed:success"
FORCED=true recheck "a run that never started is all there is" 0 "" "11:completed:startup_failure"
recheck "a queued run that then skips doesn't hide a green one" 0 "12" \
  "12:queued: 11:completed:success | 12:completed:skipped 11:completed:success"
recheck "a run that passes during the push is rechecked" 0 "11" \
  "11:in_progress: | 11:completed:success"
recheck "a run that never finishes doesn't hide a green one" 0 "11" \
  "12:queued: 11:completed:success"
recheck "an older run re-run by hand to green is the latest result" 0 "12" \
  "12:completed:failure 11:completed:success:50"
recheck "an older run re-run by hand to red is the latest result" 0 "" \
  "12:completed:skipped 11:completed:failure:50 10:completed:success"
# Where the check is required, only the newest run counts.
REQUIRED=true recheck "required: a newest run that skipped the job is re-run" 0 "12,21" \
  "12:completed:skipped 11:completed:failure" "21:completed:skipped"
REQUIRED=true recheck "required: an older run's later failure doesn't hide a green newest one" 0 "12" \
  "12:completed:success 11:completed:failure:50"
REQUIRED=true recheck "required: a newest run that failed is left alone" 0 "" \
  "12:completed:failure 11:completed:success:50"
REQUIRED=true recheck "required: a newest run that never finishes is an error, and the rest still run" 2 "21" \
  "12:in_progress: 11:completed:success" "21:completed:success"
REQUIRED=true recheck "required: a newest run that finishes in time is re-run" 0 "12" \
  "12:in_progress: 11:completed:success | 12:completed:success 11:completed:success"
REQUIRED=true recheck "required: an older run still going doesn't matter" 0 "12" \
  "12:completed:success 11:in_progress:"
REQUIRED=true recheck "required: an older run still going doesn't use up the wait" 0 "12,22" \
  "12:completed:success 11:in_progress:" "22:in_progress: | 22:completed:success"
REQUIRED=true recheck "required: no runs are left alone" 0 "" ""

# --- setup-review-process.sh ---------------------------------------------------

setup="$here/../../scripts/setup-review-process.sh"
sbin="$tmp/setup-bin"
mkdir -p "$sbin"
cat >"$sbin/gh" <<'GH'
#!/usr/bin/env bash
case "$*" in
  "auth status") ;;
  "api repos/o/r")
    jq -n --arg b "$SETUP_BRANCH" --arg v "${SETUP_VISIBILITY:-public}" --argjson admin "${SETUP_ADMIN:-false}" \
      '{default_branch: $b, visibility: $v, permissions: {admin: $admin}}'
    ;;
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
  "api repos/o/r/contents/"*) printf '%s\n' "${SETUP_CALLER:-}" ;;
  "api repos/o/r/branches/"*"/protection")
    if [ -n "${SETUP_REQUIRED:-}" ]; then
      echo '{"required_status_checks": {"contexts": ["Review Marks / Reviews Complete"]}}'
      exit
    fi
    echo "gh: Branch not protected (HTTP 404)" >&2; exit 1 ;;
  "api -X PUT repos/o/r/branches/"*"/protection"*) cat >"$SETUP_PROTECTION" ;;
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

# A private repo's caller has to say the check is required before it is.
export SETUP_PROTECTION="$tmp/setup-protection.json"
require_check() { # <name> <visibility> <with> <required?>
  rm -f "$SETUP_PROTECTION"
  setup_out=$(PATH="$sbin:$PATH" SETUP_ADMIN=true SETUP_VISIBILITY=$2 \
    SETUP_CALLER="{ on: { workflow_dispatch: { inputs: { x: { required: true } } } }, jobs: { a: { uses: o/n/.github/workflows/review-marks.yml@main, with: $3 } } }" \
    bash "$setup" --require o/r 2>&1)
  if [ "$4" = yes ]; then
    has "$setup_out" "is now required on main" &&
      jq -e '.required_status_checks.contexts == ["Review Marks / Reviews Complete"]' "$SETUP_PROTECTION" >/dev/null
  else
    has "$setup_out" "required check: not yet. In o/r ($2)" && [ ! -e "$SETUP_PROTECTION" ]
  fi
  setup_check "$1" $?
}
require_check "a public repo can require the check as it is" public "{}" yes
require_check "a public repo that opts out can't" public "{ required: false }" no
require_check "a private repo can't until its caller says so" private "{}" no
require_check "a private repo can once its caller says so" private "{ required: true }" yes
setup_out=$(PATH="$sbin:$PATH" SETUP_ADMIN=true SETUP_VISIBILITY=private SETUP_REQUIRED=1 bash "$setup" o/r 2>&1)
has "$setup_out" "is already required" && has "$setup_out" "warning: In o/r (private)"
setup_check "a private repo that already requires it without saying so is warned" $?
rm -f "$SETUP_PROTECTION"
setup_out=$(PATH="$sbin:$PATH" SETUP_ADMIN=true SETUP_CALLER="jobs: [" bash "$setup" --require o/r 2>&1)
has "$setup_out" "required check: skipped. Can't read" && [ ! -e "$SETUP_PROTECTION" ]
setup_check "a caller that can't be read isn't taken for one that says nothing" $?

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
check_sd "a restack matches with the old base named" 0 --old-base "$t_old" s-curated "$s_x" "$s_cur"
check_sd "a restack is the same history with the old base named" 0 --history --old-base "$t_old" s-curated "$s_x" "$s_cur"
check_sd "a restack doesn't match without the old base" 1 s-curated "$s_x" "$s_cur"
check_sd "an old base that isn't there matches nothing" 1 --old-base deadbeefdeadbeef master "$x" "$x"
g remote add origin "file://$origin"
export MOCK="$tmp/mock-pr"
mkdir -p "$MOCK"
rewrite s-curated "$t_old" "$t_cur"
mock_history s-curated "$ev" "$(printf '%s' "$log" | jq -c reverse)"
check_sd "--pr finds the old base" 0 --pr 7 s-curated "$s_x" "$s_cur"
mock_history s-curated "$(list "$(forced 10:00:01 "")")" "$(printf '%s' "$log" | jq -c reverse)"
check_sd "--pr with an old base GitHub no longer names" 1 --pr 7 s-curated "$s_x" "$s_cur"
printf 'timelineItems' >"$MOCK/fail"
check_sd "--pr with an API error" 2 --pr 7 s-curated "$s_x" "$s_cur"
check_sd "unknown commit doesn't match" 1 master deadbeefdeadbeef "$x"
check_sd "usage error" 2 master "$x"

# A lost tip is found at the start of a history longer than a pipe holds,
# and only as a whole line.
history_check() { # <name> <want exit> <history>
  local got=0
  # shellcheck source=/dev/null # skills/curate-commits/same-diff.sh
  (. "$sd" && sd_history_lost "$3") || got=$?
  if [ "$got" = "$2" ]; then pass=$((pass + 1)); echo "ok   same-diff: $1"
  else failed=$((failed + 1)); echo "FAIL same-diff: $1: exit $got (want $2)"; fi
}
long=$(awk -v sha="$x" 'BEGIN { for (i = 0; i < 4000; i++) print "head 1797123205 " sha }')
history_check "a lost tip at the start of a long history" 0 "lost"$'\n'"$long"
history_check "a lost tip at the end of a long history" 0 "$long"$'\n'"lost"
history_check "a long history with nothing lost" 1 "$long"
history_check "lost as part of a line doesn't count" 1 "head 1 lost"$'\n'"lost 1"$'\n'"lostlost"
# Passed in the shell, since Linux limits the length of one argument.
# shellcheck source=/dev/null # skills/curate-commits/same-diff.sh
(cd "$w" && . "$sd" && sd_same_diff master "$x" "$x" "lost"$'\n'"$long")
got=$?
if [ "$got" = 1 ]; then pass=$((pass + 1)); echo "ok   same-diff: a long history with a lost tip holds nothing"
else failed=$((failed + 1)); echo "FAIL same-diff: a long history with a lost tip holds nothing: exit $got (want 1)"; fi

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
