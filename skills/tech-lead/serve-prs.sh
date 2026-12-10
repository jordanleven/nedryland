#!/usr/bin/env bash
# Serve PRs locally for the user's look, one detached worktree and dev
# server per PR, without an agent per preview.
#
# Usage (from inside the project's repo):
#   serve-prs.sh <pr>...           serve each PR at its current head
#   serve-prs.sh --stop <pr>...    stop those servers and remove their worktrees
#   serve-prs.sh --stop --all      the same for every PR this script serves
#   serve-prs.sh --list            what this script is serving
#   serve-prs.sh --port <pr>[:<local-port>|:-]...
#                                  the port each PR would be served on
#   serve-prs.sh --help            this text
#
# To check a served PR's branch out yourself while it's served, run
# `git fetch origin && git switch <branch>` in your own checkout (it
# creates a tracking branch if needed). The serve worktrees are detached,
# so they never block that; git refuses only when some other worktree has
# <branch> itself checked out, and `git switch --detach` there frees it.
#
# Each PR gets a detached worktree (no local branch) at
#   /tmp/claude-<uid>/serve-prs/<repo>/pr-<n>-serve
# under Claude's scratch root, which sweep-worktrees.sh scans. It's
# checked out at the PR's head (fetched from refs/pull/<n>/head), locked
# while serving, and `npm ci` runs when package-lock.json exists, with any
# lockfile it rewrote restored afterwards. The dev server runs in the
# background; its PID, port and log live in the worktree's git admin dir
# (`git rev-parse --git-dir` inside it), so the tree stays clean. Each PR
# prints one line: PR, port, URL, head SHA, status and worktree path.
#
# Port, first match wins:
#   1. the PR body's `Local:` line, e.g. `Local: http://localhost:3348/...`
#   2. PORT_RULE, an arithmetic expression in n, the PR number
#      (e.g. `3000 + n % 1000`)
#   3. the next free port from 3001
# Never 3000 (the user's own dev server), never outside 1025-65535, and
# never a port something is already listening on: a busy port is
# reported, never taken over.
#
# --port serves nothing: for each PR, as if it were served alone, it
# prints "<pr> TAB <port> TAB <status>", where status is free, running
# (this script already serves it; its port), port busy, PORT_RULE failed
# (port -) or "refused: bad port". `<pr>:<local-port>` gives the port
# from the PR body's `Local:` line and `<pr>:-` says it has none, so the
# body isn't fetched; `previews` uses this so its ports match.
#
# Command, first match wins:
#   1. the PR body's `Local:` line, after "via `...`". Its `git ...`,
#      `gh pr checkout` and install (`npm ci`, `<pm> install`) parts are
#      dropped, and what's left must be one `<pm> run <script> [args]`
#      (pm: npm, pnpm, yarn or bun), optionally after VAR=value
#      assignments, with none of ; | & $ ` < > or a newline in it.
#      Anything else is ignored, with a warning, for the next rule.
#   2. DEV_CMD
#   3. `npm run dev`
# A `{port}` in the command is replaced with the port. Otherwise PORT,
# NUXT_PORT and NITRO_PORT are exported, and `--port <port>` is passed to
# `<pm> run <script>` (after `--` for npm) unless the script runs Nuxt
# (Nuxt reads NUXT_PORT, and `--port` appended after a script's `--host`
# doesn't take). Any other command gets a warning that it may not take
# the port.
#
# Per-project settings: SERVE_PRS_DEV_CMD and SERVE_PRS_PORT_RULE in the
# environment, or DEV_CMD= and PORT_RULE= lines in `.claude/serve-prs.env`
# in the repo (read, never sourced). The environment wins. Also
# SERVE_PRS_TIMEOUT (seconds to wait for a 2xx or 3xx, default 240).
#
# Node: when the worktree has an .nvmrc and ~/.nvm/nvm.sh exists, that
# Node version is put first on PATH for the install and the server.
#
# Never touches the user's checkout, never stashes, and never stops a
# process it didn't start or force-removes a worktree with local changes.
set -euo pipefail

usage="usage: serve-prs.sh <pr>... | --stop <pr>... | --stop --all | --list | --port <pr>[:<local-port>|:-]..."
mode=serve
all=0
prs=()
while [ $# -gt 0 ]; do
  case "$1" in
    --stop) mode=stop ;;
    --list) mode=list ;;
    --port) mode=port ;;
    --all) all=1 ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    [0-9]*)
      case "$1" in *[!0-9]*:*|*:*:*|*:|*:*[!0-9-]*|*:-?*) echo "$usage" >&2; exit 1 ;; esac
      prs+=("$1")
      ;;
    *) echo "$usage" >&2; exit 1 ;;
  esac
  shift
done
# Only --port takes <pr>:<local-port>.
if [ "$mode" != port ] && [ ${#prs[@]} -gt 0 ]; then
  case " ${prs[*]} " in *:*) echo "$usage" >&2; exit 1 ;; esac
fi
case "$mode" in
  serve|port) [ "$all" -eq 0 ] && [ ${#prs[@]} -gt 0 ] || { echo "$usage" >&2; exit 1; } ;;
  stop)
    if [ "$all" -eq 1 ]; then [ ${#prs[@]} -eq 0 ] || { echo "$usage" >&2; exit 1; }
    else [ ${#prs[@]} -gt 0 ] || { echo "$usage" >&2; exit 1; }
    fi
    ;;
  list) [ "$all" -eq 0 ] && [ ${#prs[@]} -eq 0 ] || { echo "$usage" >&2; exit 1; } ;;
esac

for tool in git gh lsof curl; do
  command -v "$tool" >/dev/null || { echo "$tool isn't available." >&2; exit 1; }
done

toplevel=$(git rev-parse --show-toplevel)
# The main checkout's directory name, the same from any worktree.
main_checkout=$(git worktree list --porcelain | sed -n '1s/^worktree //p')
repo_name=${main_checkout##*/}
# /tmp is /private/tmp on macOS; use the real path so git's and lsof's
# paths compare equal.
scratch="/tmp/claude-$(id -u)"
mkdir -p "$scratch"
root="$(cd "$scratch" && pwd -P)/serve-prs/$repo_name"
timeout_s=${SERVE_PRS_TIMEOUT:-240}

# Settings from .claude/serve-prs.env, read as KEY=value lines.
config_value() {
  local file="$toplevel/.claude/serve-prs.env" v
  [ -f "$file" ] || return 0
  v=$(sed -n "s/^[[:space:]]*$1=//p" "$file" | tail -n 1)
  v=${v%\"}; v=${v#\"}; v=${v%\'}; v=${v#\'}
  printf '%s' "$v"
}
dev_cmd_default=${SERVE_PRS_DEV_CMD:-$(config_value DEV_CMD)}
port_rule=${SERVE_PRS_PORT_RULE:-$(config_value PORT_RULE)}
case "$port_rule" in
  *[!0-9n+*/%\(\)\ -]*)
    echo "PORT_RULE may only use n, digits, spaces and + - * / % ( ): $port_rule" >&2
    exit 1
    ;;
esac

# PORT_RULE for PR n, or nothing if it fails (e.g. a division by zero).
rule_port() {
  local out
  # The subshell contains an arithmetic error; set -u doesn't matter here.
  out=$( (echo "$(( ${port_rule//n/$1} ))") 2>/dev/null) || return 1
  printf '%s' "$out"
}
valid_port() {
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  [ "$1" -gt 1024 ] && [ "$1" -le 65535 ] && [ "$1" -ne 3000 ]
}

# Who listens on a port (one PID per line); empty when it's free.
listeners() { lsof -nP -iTCP:"$1" -sTCP:LISTEN -t 2>/dev/null | sort -u || true; }
proc_cwd() { lsof -a -d cwd -p "$1" -Fn 2>/dev/null | sed -n 's/^n//p' | head -n 1; }

state_dir() { printf '%s/serve-prs' "$(git -C "$1" rev-parse --absolute-git-dir)"; }
read_state() { # <worktree> <key>
  local f
  f="$(state_dir "$1")/$2"
  [ -f "$f" ] && cat "$f" || true
}

# Is the recorded PID still the server this script started? It must lead
# its own process group (we start it that way) and run in the worktree.
our_pid() {
  local wt=$1 pid pgid cwd
  pid=$(read_state "$wt" pid)
  [ -n "$pid" ] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  pgid=$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')
  [ "$pgid" = "$pid" ] || return 1
  cwd=$(proc_cwd "$pid")
  case "$cwd" in "$wt"|"$wt"/*) ;; *) return 1 ;; esac
  printf '%s' "$pid"
}

line() { # pr port url head status path
  printf '%-6s %-5s %-50s %-8s %-22s %s\n' "#$1" "$2" "$3" "${4:0:7}" "$5" "$6"
}
header() { printf '%-6s %-5s %-50s %-8s %-22s %s\n' PR PORT URL HEAD STATUS WORKTREE; }

# Our worktrees: "<path> <pr>" for each pr-<n>-serve under root.
our_worktrees() {
  git worktree list --porcelain | sed -n 's/^worktree //p' | while IFS= read -r p; do
    case "$p" in
      "$root"/pr-*-serve)
        n=${p##*/pr-}; n=${n%-serve}
        case "$n" in ''|*[!0-9]*) continue ;; esac
        printf '%s %s\n' "$p" "$n"
        ;;
    esac
  done
}

list() {
  local wt n pid port url head status any=0
  header
  while read -r wt n; do
    [ -n "$wt" ] || continue
    any=1
    port=$(read_state "$wt" port)
    url=$(read_state "$wt" url)
    head=$(git -C "$wt" rev-parse -q --verify HEAD 2>/dev/null || true)
    if pid=$(our_pid "$wt"); then status="running (pid $pid)"; else status="stopped"; fi
    line "$n" "${port:--}" "${url:--}" "${head:--}" "$status" "$wt"
  done <<<"$(our_worktrees)"
  [ "$any" -eq 1 ] || echo "Nothing served from $root."
  echo "Other dev servers: previews, if installed, or lsof -nP -iTCP -sTCP:LISTEN."
}

stop_one() {
  local n=$1 wt=$root/pr-$1-serve pid port i
  if ! git worktree list --porcelain | grep -qxF "worktree $wt"; then
    echo "#$n: no serve-prs worktree at $wt"
    return 0
  fi
  port=$(read_state "$wt" port)
  if pid=$(our_pid "$wt"); then
    kill -TERM -- "-$pid" 2>/dev/null || true
    # Wait for the whole group (npm, its shell, the server), not just
    # the leader, before falling back to KILL.
    i=0
    while kill -0 -- "-$pid" 2>/dev/null && [ "$i" -lt 20 ]; do sleep 0.5; i=$((i + 1)); done
    if kill -0 -- "-$pid" 2>/dev/null; then
      kill -KILL -- "-$pid" 2>/dev/null || true
      i=0
      while kill -0 -- "-$pid" 2>/dev/null && [ "$i" -lt 10 ]; do sleep 0.5; i=$((i + 1)); done
    fi
    if kill -0 -- "-$pid" 2>/dev/null; then
      echo "#$n: process group $pid didn't exit; left the worktree in place" >&2
      return 1
    fi
    echo "#$n: stopped pid $pid"
  else
    echo "#$n: no server of ours running"
  fi
  rm -f "$(state_dir "$wt")/pid"
  if [ -n "$port" ] && [ -n "$(listeners "$port")" ]; then
    echo "#$n: port $port is still in use by pid(s) $(listeners "$port" | paste -sd, -); left the worktree in place" >&2
    return 1
  fi
  [ -z "$port" ] || echo "#$n: port $port is free"
  if [ -n "$(git -C "$wt" status --porcelain -unormal 2>/dev/null)" ]; then
    echo "#$n: $wt has local changes; left it in place" >&2
    return 1
  fi
  git worktree unlock "$wt" 2>/dev/null || true
  if git worktree remove "$wt"; then
    echo "#$n: removed $wt"
  else
    echo "#$n: couldn't remove $wt; left it in place" >&2
    return 1
  fi
}

# The PR body's `Local:` line: "<port>US<url>US<command>", with the
# unit separator \x1f, since a whitespace IFS would merge empty fields.
parse_local() {
  local body=$1 l url port cmd
  l=$(printf '%s\n' "$body" | tr -d '\r' | grep -m 1 -iE '^[[:space:]]*([-*+][[:space:]]*)?(\*\*)?Local:' || true)
  url=$(printf '%s' "$l" | grep -oE 'https?://(localhost|127\.0\.0\.1):[0-9]+[^ )`>]*' | head -n 1 || true)
  port=$(printf '%s' "$url" | sed -nE 's#^https?://[^:]+:([0-9]+).*#\1#p')
  # shellcheck disable=SC2016 # literal backticks
  cmd=$(printf '%s' "$l" | sed -nE 's/.*via `([^`]+)`.*/\1/p')
  printf '%s\x1f%s\x1f%s' "$port" "$url" "$cmd"
}

# The `Local:` command, cut down to one `<pm> run <script> [args]`, or
# nothing (and status 1) when it's anything else. It runs under bash -c
# and may come from a fork's PR body, so shell syntax is refused outright.
clean_cmd() {
  local cmd=$1 out="" part
  case "$cmd" in
    *[\;\|\$\`\<\>]*|*$'\n'*) return 1 ;;
  esac
  cmd=${cmd//&&/$'\n'}
  # A lone & is left after removing &&: background or junk, so refuse it.
  case "$cmd" in *"&"*) return 1 ;; esac
  while IFS= read -r part; do
    part=$(printf '%s' "$part" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
    case "$part" in
      ''|git\ *|"gh pr checkout"*|"npm ci"|"npm ci "*|"npm install"*|"pnpm install"*|"yarn install"*|yarn|"bun install"*) continue ;;
    esac
    [ -z "$out" ] || return 1
    printf '%s' "$part" | grep -qE '^([A-Za-z_][A-Za-z0-9_]*=[A-Za-z0-9._:/@+,-]*[[:space:]]+)*(npm|pnpm|yarn|bun)[[:space:]]+run[[:space:]]+[A-Za-z0-9:._-]+([[:space:]]+[A-Za-z0-9._:/=@+,-]+)*$' || return 1
    out=$part
  done <<<"$cmd"
  [ -n "$out" ] || return 1
  printf '%s' "$out"
}

# Node from .nvmrc, as a bin dir to put first on PATH.
node_bin_for() {
  local wt=$1 v bin
  [ -f "$wt/.nvmrc" ] && [ -s "$HOME/.nvm/nvm.sh" ] || return 0
  v=$(tr -d '[:space:]' <"$wt/.nvmrc")
  # nvm isn't safe under set -eu.
  # shellcheck source=/dev/null
  bin=$(set +eu; export NVM_DIR="$HOME/.nvm"; . "$NVM_DIR/nvm.sh" >/dev/null 2>&1; nvm which "$v" 2>/dev/null) || true
  if [ -z "$bin" ] || [ ! -x "$bin" ]; then
    echo "Node $v from .nvmrc isn't installed (nvm install $v); using $(node -v 2>/dev/null || echo none)." >&2
    return 0
  fi
  dirname "$bin"
}

claimed_ports=" "
next_free_port() {
  local p=3001
  while [ -n "$(listeners "$p")" ] || case "$claimed_ports" in *" $p "*) true ;; *) false ;; esac; do
    p=$((p + 1))
  done
  printf '%s' "$p"
}

# The port PR n would be served on, given its Local: port (empty for
# none): that port, else PORT_RULE, else the next free port from 3001.
# Sets picked to it (empty when PORT_RULE fails), and fails with why set
# when serve_one would refuse it. A busy port is checked by the caller.
picked=""
why=""
pick_port() {
  picked=$2
  why=""
  if [ -z "$picked" ] && [ -n "$port_rule" ]; then
    picked=$(rule_port "$1") || { picked=""; why="PORT_RULE failed"; return 1; }
  fi
  [ -n "$picked" ] || picked=$(next_free_port)
  valid_port "$picked" || { why="refused: bad port"; return 1; }
}

# --port for one "<pr>[:<local-port>|:-]" argument.
port_one() {
  local n=${1%%:*} local_port="" body wt pid
  case "$1" in
    *:*) local_port=${1#*:}; [ "$local_port" != - ] || local_port="" ;;
    *)
      if ! body=$(gh pr view "$n" --json body --jq '.body // ""' 2>/dev/null); then
        printf '%s\t-\tgh error\n' "$n"; return 1
      fi
      IFS=$'\x1f' read -r local_port _ _ <<<"$(parse_local "$body")" || true
      ;;
  esac
  wt=$root/pr-$n-serve
  if [ -d "$wt" ] && pid=$(our_pid "$wt"); then
    printf '%s\t%s\trunning\n' "$n" "$(read_state "$wt" port)"
  elif ! pick_port "$n" "$local_port"; then
    printf '%s\t%s\t%s\n' "$n" "${picked:--}" "$why"
  elif [ -n "$(listeners "$picked")" ]; then
    printf '%s\t%s\tport busy\n' "$n" "$picked"
  else
    printf '%s\t%s\tfree\n' "$n" "$picked"
  fi
}

serve_one() {
  local n=$1 info head branch body port url raw_cmd cmd script pm wt pid status out_head lock_dirty \
    node_bin path_env sd log code started up lock_err busy_pid busy_cwd origin
  if ! info=$(gh pr view "$n" --json headRefOid,headRefName,body,state \
      --jq '[.headRefOid, .headRefName, .state] | join(" ")' 2>&1); then
    line "$n" - - - "gh error" "-"; echo "  $info" >&2; return 1
  fi
  read -r head branch status <<<"$info"
  [ -n "$branch" ] || branch=-
  [ "$status" = OPEN ] || echo "#$n is $status; serving it anyway." >&2
  body=$(gh pr view "$n" --json body --jq '.body // ""')
  IFS=$'\x1f' read -r port url raw_cmd <<<"$(parse_local "$body")" || true
  cmd=""
  if [ -n "${raw_cmd:-}" ] && ! cmd=$(clean_cmd "$raw_cmd"); then
    cmd=""
    echo "  #$n: ignored the Local: command \`$raw_cmd\` (only \`<pm> run <script> [args]\` is run); using ${dev_cmd_default:-npm run dev}." >&2
  fi
  wt=$root/pr-$n-serve

  # Already ours and running?
  if [ -d "$wt" ] && pid=$(our_pid "$wt"); then
    port=$(read_state "$wt" port); url=$(read_state "$wt" url)
    out_head=$(git -C "$wt" rev-parse HEAD)
    if [ "$out_head" = "$head" ]; then status="running (pid $pid)"
    else status="running, stale head"; fi
    line "$n" "$port" "$url" "$out_head" "$status" "$wt"
    [ "$out_head" = "$head" ] || echo "  #$n's head is now ${head:0:7}; --stop $n, then serve it again." >&2
    return 0
  fi

  if ! pick_port "$n" "${port:-}"; then
    line "$n" "${picked:--}" - "$head" "$why" "-"
    [ -z "$picked" ] || echo "  Ports must be 1025-65535 and not 3000." >&2
    return 1
  fi
  port=$picked
  url=${url:-http://localhost:$port/}
  # A body URL on another host or port still serves here.
  url=$(printf '%s' "$url" | sed -E "s#^https?://[^/]+#http://localhost:$port#")
  busy_pid=$(listeners "$port" | head -n 1)
  if [ -n "$busy_pid" ]; then
    busy_cwd=$(proc_cwd "$busy_pid")
    line "$n" "$port" "$url" "$head" "port busy (pid $busy_pid)" "${busy_cwd:--}"
    echo "  Left it running; it isn't this script's. Check it serves ${head:0:7}, or stop it first." >&2
    return 1
  fi
  claimed_ports="$claimed_ports$port "
  [ -n "$cmd" ] || cmd=${dev_cmd_default:-npm run dev}

  # Fetch the head without creating a branch: refs/pull covers forks too.
  if git remote | grep -qx origin; then origin=origin; else origin=$(git remote | head -n 1); fi
  if ! git fetch -q "$origin" "refs/pull/$n/head" || [ "$(git rev-parse FETCH_HEAD)" != "$head" ]; then
    git fetch -q "$origin" "$head" 2>/dev/null || { line "$n" "$port" - "$head" "fetch failed" "-"; return 1; }
  fi

  # set -e is off in here (the caller uses ||), so check each step.
  if [ -d "$wt" ]; then
    if ! status=$(git -C "$wt" status --porcelain -unormal) || [ -n "$status" ]; then
      line "$n" "$port" - "$head" "worktree has changes" "$wt"; return 1
    fi
    git -C "$wt" checkout -q --detach "$head" ||
      { line "$n" "$port" - "$head" "checkout failed" "$wt"; return 1; }
  else
    if ! mkdir -p "$root" || ! git worktree add -q --detach "$wt" "$head"; then
      line "$n" "$port" - "$head" "worktree add failed" "$wt"; return 1
    fi
  fi
  out_head=$(git -C "$wt" rev-parse HEAD 2>/dev/null || true)
  if [ "$out_head" != "$head" ]; then
    line "$n" "$port" - "${out_head:--}" "not at PR head" "$wt"; return 1
  fi
  if ! lock_err=$(git worktree lock --reason "serve-prs PR #$n" "$wt" 2>&1); then
    case "$lock_err" in
      *"already locked"*) ;;
      *) line "$n" "$port" - "$head" "lock failed" "$wt"; return 1 ;;
    esac
  fi
  if ! sd=$(state_dir "$wt") || ! mkdir -p "$sd"; then
    line "$n" "$port" - "$head" "state dir failed" "$wt"; return 1
  fi
  log="$sd/dev.log"

  node_bin=$(node_bin_for "$wt")
  path_env=$PATH
  [ -z "$node_bin" ] || path_env="$node_bin:$PATH"

  if [ -f "$wt/package-lock.json" ] && [ "$(read_state "$wt" installed)" != "$(git -C "$wt" rev-parse HEAD:package-lock.json)" ]; then
    if ! (cd "$wt" && PATH=$path_env npm ci --no-audit --no-fund >"$sd/install.log" 2>&1); then
      line "$n" "$port" "$url" "$head" "npm ci failed" "$wt"
      echo "  See $sd/install.log" >&2
      return 1
    fi
    git -C "$wt" rev-parse HEAD:package-lock.json >"$sd/installed" ||
      { line "$n" "$port" "$url" "$head" "state write failed" "$wt"; return 1; }
  fi
  # Restore lockfiles the install rewrote, so the tree stays clean.
  lock_dirty=$(git -C "$wt" diff --name-only -- package-lock.json npm-shrinkwrap.json '*/package-lock.json')
  # shellcheck disable=SC2086 # one path per word; lockfile paths have no spaces
  if [ -n "$lock_dirty" ] && ! git -C "$wt" checkout -q -- $lock_dirty; then
    line "$n" "$port" "$url" "$head" "lockfile restore failed" "$wt"; return 1
  fi

  # Pass the port the way the command takes it.
  case "$cmd" in
    *"{port}"*) cmd=${cmd//\{port\}/$port} ;;
    *"--port"*|*" -p "*) ;;
    *)
      # `<pm> run <script>`, after any VAR=value assignments.
      script=$(printf '%s' "$cmd" | sed -nE 's/^([A-Za-z_][A-Za-z0-9_]*=[^ ]*[[:space:]]+)*(npm|pnpm|yarn|bun)[[:space:]]+run[[:space:]]+([^ ]+).*/\2 \3/p')
      if [ -z "$script" ]; then
        echo "  #$n: can't tell how \`$cmd\` takes a port; relying on PORT=$port. Use {port} in DEV_CMD to pass it." >&2
      else
        pm=${script%% *}; script=${script#* }
        if grep -qE "\"$script\"[[:space:]]*:[[:space:]]*\"[^\"]*nux[it] dev" "$wt/package.json" 2>/dev/null; then
          : # Nuxt reads NUXT_PORT.
        elif [ "$pm" = npm ]; then
          case "$cmd" in *" -- "*) cmd="$cmd --port $port" ;; *) cmd="$cmd -- --port $port" ;; esac
        else
          # pnpm, yarn and bun pass extra args straight to the script.
          cmd="$cmd --port $port"
        fi
      fi
      ;;
  esac

  { printf '%s\n' "$port" >"$sd/port" && printf '%s\n' "$url" >"$sd/url" &&
    printf '%s\n' "$cmd" >"$sd/cmd"; } ||
    { line "$n" "$port" "$url" "$head" "state write failed" "$wt"; return 1; }
  # Its own process group (set -m), so --stop can stop npm and its children.
  set -m
  (cd "$wt" && PATH=$path_env PORT=$port NUXT_PORT=$port NITRO_PORT=$port exec bash -c "$cmd") \
    >"$log" 2>&1 </dev/null &
  pid=$!
  set +m
  if ! printf '%s\n' "$pid" >"$sd/pid"; then
    kill -TERM -- "-$pid" 2>/dev/null || true
    line "$n" "$port" "$url" "$head" "state write failed" "$wt"; return 1
  fi

  # Any 2xx or 3xx counts as up (a redirect to a login or locale page is
  # still a running server). $SECONDS, so slow curl calls count too.
  started=$SECONDS
  code=000
  up=0
  while [ $((SECONDS - started)) -lt "$timeout_s" ]; do
    code=$(curl -s -o /dev/null -m 10 -w '%{http_code}' "$url" 2>/dev/null || true)
    case "$code" in 2??|3??) up=1; break ;; esac
    kill -0 "$pid" 2>/dev/null || break
    sleep 2
  done
  if [ "$up" -eq 1 ]; then
    status="$code (pid $pid)"
  elif ! kill -0 "$pid" 2>/dev/null; then
    status="exited"; echo "  #$n's server exited; see $log" >&2
  else
    status="HTTP $code after ${timeout_s}s"; echo "  Still running; see $log" >&2
  fi
  line "$n" "$port" "$url" "$head" "$status" "$wt"
  [ "$up" -eq 1 ] || echo "  #$n is $branch" >&2
  [ "$up" -eq 1 ]
}

rc=0
case "$mode" in
  list) list ;;
  stop)
    if [ "$all" -eq 1 ]; then
      while read -r wt n; do
        [ -n "$wt" ] || continue
        prs+=("$n")
      done <<<"$(our_worktrees)"
      [ ${#prs[@]} -gt 0 ] || { echo "Nothing served from $root."; exit 0; }
    fi
    for n in "${prs[@]}"; do stop_one "$n" || rc=1; done
    ;;
  port)
    for n in "${prs[@]}"; do port_one "$n" || rc=1; done
    ;;
  serve)
    header
    for n in "${prs[@]}"; do serve_one "$n" || rc=1; done
    ;;
esac
exit "$rc"
