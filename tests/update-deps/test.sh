#!/usr/bin/env bash
# Tests update-deps' vulns.sh in made-up projects in a temporary folder.
#
# Usage: bash tests/update-deps/test.sh [--update]
#
# --update rewrites the expected reports in expected/. Needs git and node 18
# or later; no network, and it never touches your home folder.
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
repo=$(cd "$here/../.." && pwd -P)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/update-deps-test.XXXXXX")
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" GIT_CONFIG_NOSYSTEM=1
mkdir "$HOME" "$tmp/worlds"
# A made-up nvm, whose Node can't run anything.
mkdir -p "$HOME/.nvm/old"
printf '#!/bin/sh\necho "SyntaxError: too old" >&2\nexit 1\n' >"$HOME/.nvm/old/node"
chmod +x "$HOME/.nvm/old/node"
# shellcheck disable=SC2016 # for the made-up nvm
echo 'nvm() { PATH="$HOME/.nvm/old:$PATH"; }' >"$HOME/.nvm/nvm.sh"
node "$here/world.mjs" "$tmp/worlds" || exit 1

update=0
[ "${1:-}" = --update ] && update=1
failures=0
ok() { # <what> <command>...
  local what=$1
  shift
  if "$@" >/dev/null 2>&1; then echo "ok    $what"
  else echo "FAIL  $what"; failures=$((failures + 1)); fi
}
state() { # <project>: its files, commits and refs
  (cd "$1" && git status --porcelain --ignored && git for-each-ref && git rev-parse HEAD && ls -A .git)
}
report() { # <world> <timeout>
  local world="$tmp/worlds/$1" before
  before=$(state "$world/code")
  (cd "$world/code" && FAKE_WORLD="$world" UPDATE_DEPS_TIMEOUT=$2 PATH="$world/bin:$PATH" \
    "$repo/skills/update-deps/vulns.sh") >"$world/got" 2>&1
  echo $? >"$world/code-of"
  [ "$before" = "$(state "$world/code")" ] || touch "$world/changed"
}

worlds='many after clean nothing-ran no-packages others partial edges old-node leftovers'
for world in $worlds; do
  # Only the one that hangs needs to wait it out.
  if [ "$world" = many ]; then report "$world" 3 & else report "$world" 30 & fi
done
wait
for world in $worlds; do
  file="$here/expected/$world.txt"
  if [ "$update" = 1 ]; then cp "$tmp/worlds/$world/got" "$file"; fi
  if diff -u "$file" "$tmp/worlds/$world/got"; then echo "ok    report: $world"
  else echo "FAIL  report: $world"; failures=$((failures + 1)); fi
  ok "$world: exits 0" test "$(cat "$tmp/worlds/$world/code-of")" = 0
  ok "$world: changes nothing" test ! -e "$tmp/worlds/$world/changed"
  ok "$world: only reads from GitHub" test ! -e "$tmp/worlds/$world/writes"
done
ok 'no control characters from an advisory' test -z "$(LC_ALL=C tr -d '\n -~' <"$tmp/worlds/many/got")"

if [ "$failures" -gt 0 ]; then echo "$failures failed"; exit 1; fi
echo 'All passed'
