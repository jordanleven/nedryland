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
export PATH="$bin:$PATH" ORIGIN="$origin"

# --- Cases ---------------------------------------------------------------------

pass=0
failed=0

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
  out=$(REPO=jordanleven/example PR_NUMBER=7 REMOTE_URL="file://$origin" MARKER_WAIT=0 \
    GH_TOKEN='' bash "$script" 2>&1)
  got_exit=$?
  got_labels=$(sort "$MOCK/labels" | paste -sd, -)
  if [ "$got_exit" = "$want_exit" ] && [ "$got_labels" = "$want_labels" ]; then
    pass=$((pass + 1))
    echo "ok   $name"
  else
    failed=$((failed + 1))
    echo "FAIL $name: exit $got_exit (want $want_exit), labels '$got_labels' (want '$want_labels')"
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

case_ "Dependabot passes untouched" "$x" "Bumps a thing." "[]" "" 0 "" "dependabot"

FAIL="api graphql" case_ "an API error reading the PR fails closed" "$x" "" "[]" "" 2 ""

FAIL="comments" case_ "an API error reading comments fails closed and drops labels" "$x_rebased" \
  "$(status "- /code-review: approved on $x_rebased" "- Jordan: OK on $x_rebased (Orca item 1)")" \
  "[]" "agent-reviewed,jordan-reviewed" 2 "remove agent-reviewed,remove jordan-reviewed"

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
