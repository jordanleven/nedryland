#!/usr/bin/env bash
# Register or remove the previews Chrome extension's native messaging
# helper, for the current user.
#
# Usage: previews-extension.sh install | remove
#
# install writes one file, which lets the extension (and only it) start
# chrome/previews/host/previews-host in this checkout. Running it again
# updates that file, so run it again if the checkout moves. It exits 1,
# changing nothing, when Chrome has never been set up here or jq is
# missing. remove deletes the file. Neither touches the extension itself, which you load and
# remove in chrome://extensions (see chrome/previews/README.md).
set -euo pipefail

name=com.jordanleven.nedryland.previews
# The manifest's public key fixes this ID, wherever it's loaded from.
extension_id=emppeimgkliljjigjnjkieafjikbahcc
chrome="$HOME/Library/Application Support/Google/Chrome"
target="$chrome/NativeMessagingHosts/$name.json"
host="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/chrome/previews/host/previews-host"

case "${1:-}" in
  install)
    [ $# -eq 1 ] || { echo "usage: previews-extension.sh install | remove" >&2; exit 2; }
    if [ ! -d "$chrome" ]; then
      echo "Google Chrome isn't set up for this user; nothing installed." >&2
      exit 1
    fi
    [ -x "$host" ] || { echo "$host is missing or not executable." >&2; exit 2; }
    command -v jq >/dev/null || { echo "jq isn't installed; nothing installed." >&2; exit 1; }
    mkdir -p "${target%/*}"
    # Written beside the target first, so Chrome never reads half a file.
    jq -n --arg name "$name" --arg path "$host" --arg id "$extension_id" '{
      name: $name, description: "Lists local PR previews", path: $path, type: "stdio",
      allowed_origins: ["chrome-extension://\($id)/"]
    }' >"$target.tmp"
    mv "$target.tmp" "$target"
    echo "Registered the previews helper: $target"
    ;;
  remove)
    [ $# -eq 1 ] || { echo "usage: previews-extension.sh install | remove" >&2; exit 2; }
    if [ -e "$target" ]; then
      rm "$target"
      echo "Removed $target"
    else
      echo "The previews helper isn't registered."
    fi
    ;;
  *)
    echo "usage: previews-extension.sh install | remove" >&2
    exit 2
    ;;
esac
