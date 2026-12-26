#!/usr/bin/env bash
# Builds a made-up world for the previews tests in an empty directory:
# three git repos with worktrees, their PRs (for bin/gh) and the servers
# running from them (for bin/lsof). Everything in it is invented, and the
# commits have fixed dates, so their SHAs never change.
#
# Usage: world.sh <empty-dir>
#
# Then run previews with FAKE_WORLD=<dir>, HOME=<dir>/home and this
# directory's bin/ first on PATH.
set -euo pipefail

world=$(cd "$1" && pwd -P)
mkdir -p "$world/home" "$world/prs" "$world/code"
export HOME="$world/home" GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.com GIT_AUTHOR_DATE='2026-01-02T03:04:05Z'
export GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.com GIT_COMMITTER_DATE='2026-01-02T03:04:05Z'
git config --global init.defaultBranch main
git config --global commit.gpgsign false
# The remotes don't exist, so never go to the network for them.
git config --global protocol.https.allow never

commit() { # <dir> <message>
  printf '%s\n' "$2" >>"$1/log.txt"
  git -C "$1" add log.txt
  git -C "$1" commit -q -m "$2"
}
new_repo() { # <name>
  repo="$world/code/$1"
  git init -q "$repo"
  git -C "$repo" remote add origin "https://github.com/example/$1.git"
  commit "$repo" "feat: Open the $1"
  git -C "$repo" update-ref refs/remotes/origin/main main
}
branch() { # <branch> <message>: a branch with one commit off main
  git -C "$repo" switch -q -c "$1" main
  commit "$repo" "$2"
  git -C "$repo" switch -q main
}
sha() { git -C "$repo" rev-parse "$1"; }

# One PR as GitHub's API gives it. Takes the number, state, branch and
# title, then a jq object merged over the defaults.
pr() {
  jq -cn --argjson n "$1" --arg state "$2" --arg branch "$3" --arg title "$4" --arg head "$(sha "$3")" \
    --argjson more "${5:-{\}}" '
    def checks: map({__typename: "CheckRun", name: .[0], status: (if .[1] == "" then "IN_PROGRESS" else "COMPLETED" end),
      conclusion: .[1], startedAt: "2026-01-02T03:04:05Z", completedAt: "2026-01-02T03:05:05Z",
      checkSuite: {workflowRun: {workflow: {name: "Test"}}}});
    ($more.review // "") as $review
    | {number: $n, headRefOid: $head, headRefName: ($more.headRefName // $branch),
       isCrossRepository: ($more.fork // false), isDraft: ($state == "draft"), baseRefName: "main",
       title: $title, changedFiles: 1,
       body: (($more.body // "") + "\n\n## Status\n\n- /code-review: "
         + (if $review == "" then "pending" else "\($review) on \($head)" end) + "\n"
         + (if $more.ok then "- Jordan: OK on \($head) (Orca item 1)\n" else "" end)),
       files: {nodes: [{path: ($more.file // "src/app.ts"), additions: 3, deletions: 1}]},
       labels: {nodes: (if $more.label then [{name: "agent-reviewed"}] else [] end)},
       comments: {nodes: (if $more.curated then [{author: {login: "dennis"},
         body: "<!-- curate-commits -->\nCurated for main at \(if $more.curated == "old" then "0" * 40 else $head end)."}] else [] end)},
       commits: {nodes: [{commit: {statusCheckRollup: {contexts: {nodes: (($more.checks // []) | checks)}}}}]}}'
}
write_prs() { # <merged branch or empty>, open PRs on stdin
  jq -s --arg sha "${1:+$(sha "$1")}" '{data: {viewer: {login: "dennis"}, repository: {
    merged: {nodes: (if $sha == "" then [] else [{number: 9, headRefOid: $sha, title: "Label the Amber Samples"}] end)},
    open: {nodes: .}}}}' >"$world/prs/${repo##*/}.json"
}

new_repo visitor-center
branch feat--gift-shop "feat: Restock the gift shop"
branch feat--tour-map "feat: Draw the tour map"
branch fix--freezer-doors "fix: Keep the freezer doors shut when the power drops out"
branch feat--night-lights "feat: Dim the lights at night"
branch feat--jeep-tracker "feat: Track the jeeps"
branch docs--visitor-guide "docs: Write the visitor guide"
branch feat--ice-cream "feat: Serve the ice cream first"
branch feat--wing-two "feat: Plan the second wing"
branch feat--amber-labels "feat: Label the amber samples"
branch fork--main "feat: Translate the signs"
branch feat--helipad "feat: Light the helipad"
branch feat--fence-colour "feat: Paint the fence"
branch feat--goat-pen "feat: Move the goat pen"
git -C "$repo" worktree add -q --detach "$world/code/pr-12-serve" feat--gift-shop
git -C "$repo" worktree add -q "$world/code/tour-map" feat--tour-map
git -C "$repo" worktree add -q "$world/code/freezer-doors" fix--freezer-doors
git -C "$repo" worktree add -q --detach "$world/code/night-lights" feat--night-lights
git -C "$repo" worktree add -q --detach "$world/code/amber" feat--amber-labels
git -C "$repo" worktree add -q "$world/code/helipad" feat--helipad
git -C "$repo" worktree add -q "$world/code/goat-pen" feat--goat-pen
git -C "$repo" worktree add -q --detach "$world/code/lab" main
commit "$world/code/lab" "chore: Try something in the lab"
{
  pr 12 ready feat--gift-shop "Restock the Gift Shop" '{"review":"approved","ok":true,"curated":"yes","checks":[["Build","SUCCESS"],["Reviews Complete","FAILURE"]]}'
  pr 14 draft feat--tour-map "Draw the Tour Map" '{"review":"approved","curated":"old","checks":[["Build","SUCCESS"]]}'
  pr 15 ready fix--freezer-doors "Keep the Freezer Doors Shut When the Power Drops Out" '{"review":"changes requested","checks":[["Build","FAILURE"],["Lint","SUCCESS"]]}'
  pr 18 ready feat--night-lights "Dim the Lights at Night" '{"review":"approved","ok":true,"curated":"yes","checks":[["Build",""]]}'
  pr 23 ready feat--jeep-tracker '<img src=x onerror="document.title=1"> Track the <b>Jeeps</b>' '{"review":"approved","body":"Local: http://localhost:3123/jeeps","checks":[["Build","SUCCESS"]]}'
  pr 24 ready docs--visitor-guide "Write the Visitor Guide" '{"file":"docs/guide.md"}'
  pr 25 draft feat--ice-cream "Serve the Ice Cream First" '{"review":"approved","body":"Local: http://localhost:3000/"}'
  pr 26 draft feat--wing-two "Plan the Second Wing" '{"review":"blockers"}'
  pr 27 ready fork--main "Translate the Signs" '{"fork":true,"headRefName":"main","label":true,"body":"Local: http://localhost:3127/"}'
  pr 28 ready feat--helipad "Light the Helipad" '{"review":"approved","checks":[["Build","SUCCESS"]]}'
  pr 30 ready feat--fence-colour "Paint the Fence" '{"review":"approved","ok":true,"curated":"yes","checks":[["Build","SUCCESS"]],"body":"## Needs your call\n\n- [ ] Green or grey?"}'
  pr 31 draft feat--goat-pen "Move the Goat Pen" '{"review":"approved","ok":true,"checks":[["Build","SUCCESS"]]}'
} >"$world/open.jsonl"
# The helipad server is one commit behind its PR, the tour map's has a
# commit that isn't pushed, and the goat pen's is the same change curated.
git -C "$world/code/helipad" reset -q --hard main
commit "$world/code/tour-map" "feat: Colour the tour map"
git -C "$world/code/goat-pen" commit -q --amend -m "feat: Give the goats more room"
write_prs feat--amber-labels <"$world/open.jsonl"

new_repo raptor-paddock
branch feat--taller-fence "feat: Build a taller fence"
pr 3 ready feat--taller-fence "Build a Taller Fence" '{"review":"approved","body":"Local: http://localhost:3203/"}' | write_prs ""

# No fixture, so its PR lookup fails.
new_repo weather-station

mkdir "$world/code/scratch" "$world/code/sandbox"
cat >"$world/servers" <<SERVERS
101 3112,24678 $world/code/pr-12-serve
102 3114 $world/code/tour-map
103 3115 $world/code/freezer-doors
104 3118 $world/code/night-lights
105 3109 $world/code/amber
106 3128 $world/code/helipad
107 3005 $world/code/lab
108 3001 $world/code/visitor-center
109 3400 $world/code/weather-station
110 8000 $world/code/scratch
111 8001 $world/code/sandbox
112 3131 $world/code/goat-pen
SERVERS
rm "$world/open.jsonl"
