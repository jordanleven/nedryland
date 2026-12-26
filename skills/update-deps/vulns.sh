#!/usr/bin/env bash
set -euo pipefail

# Lists the repo's known vulnerabilities: GitHub's open Dependabot alerts,
# cross-checked with each package manager's own audit, and how to fix them.
# It reads the checked-out lockfiles, so a second run after updating shows
# what's fixed and what's left. It only reads: it changes no file, alert or
# setting, and fetches open pull requests' commits without moving any ref.
#
# Usage (from inside the repo): vulns.sh
#
# Needs Node 14.14 or later. Exits 0 whenever it could print a report, with or without vulnerabilities.
# A check that couldn't run is listed as NOT RUN, never as finding nothing.
# UPDATE_DEPS_TIMEOUT is the seconds each command gets (default 60).

if [ $# -ne 0 ]; then
  echo "Usage: $0" >&2
  exit 1
fi

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
cd "$(git rev-parse --show-toplevel)"

# vulns.mjs needs Node 14.14, which the project may be too old for. Then it runs
# on the shell's own Node, and the audits still use the project's.
runs_it() {
  [ -n "$1" ] && "$1" -e 'const [a, b] = process.versions.node.split("."); process.exit(a > 14 || (a == 14 && b >= 14) ? 0 : 1)' 2>/dev/null
}
shell_node=$(command -v node || true)

# Audit with the project's own npm. An older one may not know the lockfile.
if [ -f .nvmrc ] && [ -s "$HOME/.nvm/nvm.sh" ]; then
  # shellcheck source=/dev/null
  source "$HOME/.nvm/nvm.sh" --no-use # it's much slower without this
  nvm use >/dev/null 2>&1 || echo "Note: nvm couldn't switch to the version in .nvmrc." >&2
fi

for node in "$(command -v node || true)" "$shell_node"; do
  if runs_it "$node"; then exec "$node" "$here/vulns.mjs"; fi
done
echo "No check ran: this needs Node 14.14 or later." >&2
exit 1
