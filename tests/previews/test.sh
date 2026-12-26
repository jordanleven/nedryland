#!/usr/bin/env bash
# Tests previews' tables and JSON, the extension's native messaging helper
# and its installer, against a made-up world in a temporary home folder.
#
# Usage: bash tests/previews/test.sh [--update]
#
# --update rewrites the expected tables in expected/. Needs zsh, git, jq,
# perl and python3; no network, and it never touches your home folder.
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
repo=$(cd "$here/../.." && pwd -P)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/previews-test.XXXXXX")
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/world"
bash "$here/world.sh" "$tmp/world" || exit 1
export HOME="$tmp/world/home" FAKE_WORLD="$tmp/world" PATH="$here/bin:$PATH" GIT_CONFIG_NOSYSTEM=1
unset NO_COLOR COLUMNS

update=0
[ "${1:-}" = --update ] && update=1
failures=0
ok() { # <what> <command>...
  local what=$1
  shift
  if "$@" >/dev/null 2>&1; then echo "ok    $what"
  else echo "FAIL  $what"; failures=$((failures + 1)); fi
}
previews() { # <project> <args>...
  local dir="$FAKE_WORLD/code/$1"
  shift
  # shellcheck disable=SC2016 # for zsh
  (cd "$dir" && zsh -f -c '. "$0"; previews_list "$@"' "$repo/zshell/zshell.previews.zsh" "$@")
}
on_terminal() { # the same, on a 200-column terminal
  local dir="$FAKE_WORLD/code/$1"
  shift
  # shellcheck disable=SC2016 # for zsh
  (cd "$dir" && COLUMNS=200 python3 -c 'import pty, sys; pty.spawn(sys.argv[1:])' \
    zsh -f -c '. "$0"; previews_list "$@"' "$repo/zshell/zshell.previews.zsh" "$@" </dev/null | tr -d '\r')
}
same() { # <name>: stdin matches expected/<name>.txt
  local file="$here/expected/$1.txt"
  sed "s#$repo#<repo>#g; s#$tmp#<tmp>#g" >"$tmp/got"
  if [ "$update" = 1 ]; then mkdir -p "$here/expected"; cp "$tmp/got" "$file"; fi
  if diff -u "$file" "$tmp/got"; then echo "ok    table: $1"
  else echo "FAIL  table: $1"; failures=$((failures + 1)); fi
}

previews visitor-center 2>&1 | same plain
previews visitor-center --prs 2>&1 | same prs
previews visitor-center --no-pr 2>&1 | same no-pr
previews weather-station 2>&1 | same lookup-failed
previews scratch 2>&1 | same outside-a-repo
on_terminal visitor-center --wide --no-clear | same terminal
previews visitor-center --open 23 2>&1 | same open-not-served

git config --global --add previews.project "$FAKE_WORLD/code/raptor-paddock"
git config --global --add previews.project "$FAKE_WORLD/code/sandbox"
previews scratch --json --all >"$tmp/all.json" 2>"$tmp/errors"
ok 'json: no errors' test ! -s "$tmp/errors"
has() { ok "json: $1" jq -e "$2" "$tmp/all.json"; }
has 'one version, projects in name order' '.version == 1 and [.projects[].name] == ["raptor-paddock", "sandbox", "visitor-center", "weather-station"]'
has 'a configured project with no server' '.projects[0] | .servers == [] and .pullRequests[0].reviewPort == 3203'
has 'a configured folder outside git, and no other' '.projects[1] | .repo == null and [.servers[].port] == [8001]'
at() { has "a server $1" ".projects[2] | (.servers[] | select(.port == $2) | .pr == $3 and .at == \"$1\") and (.pullRequests[] | select(.number == $3) | .server == {port: $2, at: \"$1\"})"; }
at head 3112 12
at ahead 3114 14
at same 3131 31
at behind 3128 28
has 'a merged PR' '.projects[2].servers[] | select(.port == 3109) | .pr == null and .mergedPr.number == 9'
has 'every open PR' '[.projects[2].pullRequests[].number] | sort == [12, 14, 15, 18, 23, 24, 25, 26, 27, 28, 30, 31]'
has 'a refused port' '.projects[2].pullRequests[] | select(.number == 25) | .reviewPort == null and .portRefused == "bad port (3000)"'
has 'titles as they are' '.projects[2].pullRequests[] | select(.number == 23) | .title | startswith("<img src=x")'
has 'a failed lookup' '.projects[3] | .prs == "failed" and (.servers | length) == 1'
has 'no local paths' 'tostring | contains(env.FAKE_WORLD) | not'
ok 'json: one project matches --all' test "$(previews visitor-center --json | jq -S .projects[0])" = "$(jq -S '.projects[2]' "$tmp/all.json")"

# Each PR as "<number> <state> <checks> <curated> <next>".
pr_status() { (cd "$FAKE_WORLD/code/visitor-center" && GH_REPO=example/visitor-center "$repo/skills/tech-lead/pr-status.sh" "$@" 2>/dev/null); }
pr_status | sed -n 's/^#//p' | sed -E 's/^([0-9]+) +([a-z]+) +([a-z-]+) +(yes|no) +(yes|no) +(yes|no) +[0-9]+ +[0-9]+ +([A-Z][A-Za-z]+( \([a-z]+\))?) .*/\1 \2 \3 \6 \7/' >"$tmp/table"
jq -r '.projects[2].pullRequests | sort_by(.number)[]
  | "\(.number) \(.state) \(.checks // "-") \(if .curated == "yes" then "yes" else "no" end) \(.next)"' "$tmp/all.json" >"$tmp/ours"
ok 'json: agrees with the table of pr-status.sh' diff "$tmp/table" "$tmp/ours"
ok 'pr-status.sh --json: agrees with its table' diff "$tmp/table" <(pr_status --json |
  jq -r '.[] | "\(.number) \(.state) \(.checks) \(if .curated then "yes" else "no" end) \(.next)"')

# A rebased server whose change isn't the PR's.
goats="$FAKE_WORLD/code/goat-pen"
was=$(git -C "$goats" rev-parse HEAD)
echo extra >>"$goats/log.txt"
GIT_AUTHOR_NAME=T GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=T GIT_COMMITTER_EMAIL=t@example.com git -C "$goats" commit -qa --amend -m 'feat: Add more goats'
ok 'json: a server with a different change' test "$(previews visitor-center --json | jq -c '.projects[0].servers[] | select(.port == 3131) | [.pr, .at]')" = '[31,"different"]'
git -C "$goats" reset -q --hard "$was"

# pr-status.sh failing says so, and never guesses.
mkdir "$tmp/broken"
# shellcheck disable=SC2016 # for the fake gh
printf '#!/bin/sh\ncase "$*" in "pr list"*) echo "no luck" >&2; exit 1 ;; esac\nexec "%s/bin/gh" "$@"\n' "$here" >"$tmp/broken/gh"; chmod +x "$tmp/broken/gh"
ok 'json: a failed pr-status.sh' test "$(PATH="$tmp/broken:$PATH" previews visitor-center --json |
  jq -c '.projects[0] | [.prs, .statusError, ([.pullRequests[].next] | unique)]')" = '["loaded","no luck",[null]]'
# shellcheck disable=SC2016 # for the fake gh
printf '#!/bin/sh\ncase "$*" in *timelineItems*"number=12 "*) exit 1 ;; esac\nexec "%s/bin/gh" "$@"\n' "$here" >"$tmp/broken/gh"
ok 'json: pr-status.sh failing on one PR' test "$(PATH="$tmp/broken:$PATH" previews visitor-center --json |
  jq -c '.projects[0] | [.statusError, (.pullRequests[] | select(.number == 12 or .number == 14) | [.number, .next, .curated])]')" = \
  '["#12: could not read its base'"'"'s history",[12,null,null],[14,"You (look)","no"]]'

# Two servers on one branch, one of them with another change.
map="$FAKE_WORLD/code/tour-map"
other=$(GIT_AUTHOR_NAME=T GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=T GIT_COMMITTER_EMAIL=t@example.com git -C "$map" commit-tree 'HEAD^{tree}' -p main -m 'feat: Draw another map')
git -C "$map" update-ref refs/remotes/origin/feat--tour-map "$other"
git -C "$map" worktree add -q --detach "$FAKE_WORLD/code/tour-map-old" "$other"
cp "$FAKE_WORLD/servers" "$tmp/servers"
echo "199 3199 $FAKE_WORLD/code/tour-map-old" >>"$FAKE_WORLD/servers"
previews visitor-center --json >"$tmp/two.json"
ok 'json: each server has its own version' test "$(jq -c '[.projects[0].servers[] | select(.port == 3114 or .port == 3199) | [.port, .branch, .pr, .at]] | sort' "$tmp/two.json")" = \
  '[[3114,"feat--tour-map",14,"ahead"],[3199,"feat--tour-map",14,"different"]]'
cp "$tmp/servers" "$FAKE_WORLD/servers"
for args in '--all' '--json --watch' '--json --open 12' '--json --all -R example/x'; do
  # shellcheck disable=SC2086 # split on purpose
  previews scratch $args >/dev/null 2>&1
  ok "refuses $args" test $? -eq 1
done

helper="$repo/chrome/previews/host/previews-host"
id=$(python3 - "$repo/chrome/previews/extension/manifest.json" <<'PY'
import base64, hashlib, json, sys
key = base64.b64decode(json.load(open(sys.argv[1]))["key"])
print("".join(chr(ord("a") + int(c, 16)) for c in hashlib.sha256(key).hexdigest()[:32]))
PY
)
# Sends one message and prints the answer's JSON, checking its length.
ask() { # <origin> <message>
  python3 - "$helper" "$@" <<'PY'
import struct, subprocess, sys
helper, origin, message = sys.argv[1:]
body = message.encode()
# Like Chrome, keep stdin open until the answer comes.
process = subprocess.Popen([helper, origin], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
process.stdin.write(struct.pack("=I", len(body)) + body)
process.stdin.flush()
answer = process.stdout.read()
if process.wait() or not answer:
    sys.exit(1)
size, = struct.unpack("=I", answer[:4])
assert size == len(answer) - 4
sys.stdout.buffer.write(answer[4:])
PY
}
origin="chrome-extension://$id/"
scrub='.data.projects'
ok 'helper: sends the JSON' test "$(ask "$origin" '{}' | jq -S "$scrub")" = "$(jq -S .projects "$tmp/all.json")"
ok 'helper: ignores what it is sent' test "$(ask "$origin" '{"command":"--no-pr","path":"/etc"}' | jq -S "$scrub")" = "$(jq -S .projects "$tmp/all.json")"
refuses() { ! ask "$@"; }
ok 'helper: refuses another extension' refuses 'chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' '{}'
ok 'helper: refuses a long message' refuses "$origin" "$(printf '%2000s' x)"
printf '#!/bin/sh\nexit 3\n' >"$tmp/jq"; chmod +x "$tmp/jq"
ok 'helper: reports a failure' test "$(PATH="$tmp:$PATH" ask "$origin" '{}' | jq -r .error)" = failed
# A popup that closes early: the helper stops the command it started.
mkdir "$tmp/slow"
printf '#!/bin/sh\necho $$ >"%s"\nexec sleep 30\n' "$tmp/slow/pid" >"$tmp/slow/lsof"; chmod +x "$tmp/slow/lsof"
closes_early() {
  PATH="$tmp/slow:$PATH" python3 - "$helper" "$origin" "$tmp/slow/pid" <<'PY'
import os, struct, subprocess, sys, time
helper, origin, pid_file = sys.argv[1:]
process = subprocess.Popen([helper, origin], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
process.stdin.write(struct.pack("=I", 2) + b"{}")
process.stdin.flush()
for _ in range(100):
    if os.path.exists(pid_file) and open(pid_file).read().strip():
        break
    time.sleep(0.05)
pid = int(open(pid_file).read())
process.stdin.close()
assert process.wait(timeout=5) == 1
for _ in range(100):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        sys.exit(0)
    time.sleep(0.05)
sys.exit(1)
PY
}
ok 'helper: stops when the popup closes' closes_early

installer="$repo/scripts/previews-extension.sh"
chrome="$HOME/Library/Application Support/Google/Chrome"
manifest="$chrome/NativeMessagingHosts/com.jordanleven.nedryland.previews.json"
"$installer" install >/dev/null 2>&1
ok 'installer: skips without Chrome' test $? -eq 1 -a ! -e "$chrome"
mkdir -p "$chrome"
ok 'installer: installs' "$installer" install
cp "$manifest" "$tmp/first"
ok 'installer: installs again' "$installer" install
ok 'installer: changes nothing the second time' cmp "$manifest" "$tmp/first"
# shellcheck disable=SC2016 # for jq
ok 'installer: allows only this extension' jq -e --arg id "$id" --arg path "$helper" \
  '.allowed_origins == ["chrome-extension://\($id)/"] and .path == $path' "$manifest"
ok 'installer: removes' "$installer" remove
ok 'installer: leaves nothing' test -z "$(ls -A "$chrome/NativeMessagingHosts")"
ok 'installer: removes again' "$installer" remove

echo
if [ "$failures" -gt 0 ]; then
  echo "$failures failed."
  exit 1
fi
echo "All passed."
