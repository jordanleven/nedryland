#!/usr/bin/env bash
set -euo pipefail

# Lists non-dev packages whose resolved version in the repo-root
# package-lock.json differs from <base-ref>. Empty output means only dev
# tooling changed. Exits non-zero if the lockfile can't be read or parsed, so
# a failure is never mistaken for "nothing shipped changed".

if [ $# -ne 1 ]; then
  echo "Usage: $0 <base-ref>" >&2
  exit 1
fi

base_ref=$1
repo_root=$(git rev-parse --show-toplevel)
lockfile="${repo_root}/package-lock.json"

if [ ! -f "$lockfile" ]; then
  echo "No package-lock.json at ${repo_root}." >&2
  exit 1
fi

# A mistyped base ref must not read as "no lockfile on the base".
if ! git rev-parse --verify -q "${base_ref}^{commit}" >/dev/null; then
  echo "${base_ref} is not a commit." >&2
  exit 1
fi

# A lockfile missing on the base ref means everything in it is new.
if git cat-file -e "${base_ref}:package-lock.json" 2>/dev/null; then
  base_lockfile=$(git show "${base_ref}:package-lock.json")
else
  echo "Note: no package-lock.json on ${base_ref}; treating every package as new." >&2
  base_lockfile='{"packages":{}}'
fi

# shellcheck disable=SC2016 # the ${...} below are JavaScript template literals
printf '%s' "$base_lockfile" | node -e '
const fs = require("fs");

// Flatten a lockfile into { "node_modules/<path>": { version, dev } }.
// v2/v3 lockfiles have "packages"; v1 lockfiles only have nested "dependencies".
function flatten(lock, label) {
  if (lock.packages) return lock.packages;
  if (lock.dependencies) {
    const out = {};
    const walk = (deps, prefix) => {
      for (const [name, info] of Object.entries(deps)) {
        const path = `${prefix}node_modules/${name}`;
        out[path] = { version: info.version, dev: !!info.dev };
        if (info.dependencies) walk(info.dependencies, `${path}/`);
      }
    };
    walk(lock.dependencies, "");
    return out;
  }
  console.error(`${label} lockfile has neither "packages" nor "dependencies".`);
  process.exit(1);
}

const before = flatten(JSON.parse(fs.readFileSync(0, "utf8")), "Base");
const after = flatten(JSON.parse(fs.readFileSync(process.argv[1], "utf8")), "Current");

for (const path of new Set([...Object.keys(before), ...Object.keys(after)])) {
  if (!path) continue;
  const a = before[path];
  const b = after[path];
  if ((a ? a.dev : true) && (b ? b.dev : true)) continue;
  if ((a && a.version) === (b && b.version)) continue;
  const name = path.replace(/^.*node_modules\//, "");
  console.log(`${name}: ${a ? a.version : "(none)"} -> ${b ? b.version : "(removed)"}`);
}
' "$lockfile"
