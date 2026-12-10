#!/bin/zsh

# This file's own directory. %x names the file being sourced even
# where $0 doesn't (no_function_argzero, posix_argzero), and :A
# resolves a relative path or a symlinked checkout.
nedryland_zshell_directory=${${(%):-%x}:A:h}

. "$nedryland_zshell_directory/zshell.nedryland.zsh"
. "$nedryland_zshell_directory/zshell.temp-directory.zsh"
. "$nedryland_zshell_directory/zshell.force-refresh.zsh"
. "$nedryland_zshell_directory/zshell.previews.zsh"
. "$nedryland_zshell_directory/zshell.gh-usage.zsh"

alias nedryland_loaded="nedryland_loaded_show"
alias tempdir="nedryland_create_temp_directory"
alias persistdir="nedryland_persist_temp_directory"
alias vsc="code . && exit"

alias gpp="git pull"
alias gppr="git pull --rebase"
alias gfu="git commit --fixup=HEAD~0"
