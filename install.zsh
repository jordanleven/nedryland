#!/bin/zsh

. ~/.zshrc

install_script_directory=${0:A:h}
. "$install_script_directory/zshell/zshell.nedryland.zsh"

install_current_directory=$install_script_directory
typeset -a install_summary

record_install_summary() {
  install_summary+=("$1")
}

print_install_summary() {
  printf "\n\x1b[1;37mInstall summary\x1b[0m\n"

  if [ ${#install_summary[@]} -eq 0 ]
  then
    printf "\x1b[38;2;160;160;160m- No changes were recorded.\x1b[0m\n"
    return
  fi

  for summary_line in "${install_summary[@]}"
  do
    printf "%b\n" "$summary_line"
  done
}

run_install_step() {
  step_label=$1
  shift

  "$@"
  step_status=$?

  case $step_status in
    0)
      record_install_summary "\x1b[38;2;97;188;101m- Completed:\x1b[0m $step_label"
      return 0;;
    1)
      record_install_summary "\x1b[38;2;210;80;80m- Skipped:\x1b[0m $step_label"
      return 0;;
    130)
      record_install_summary "\x1b[1;38;2;255;63;63m- Aborted:\x1b[0m $step_label"
      return 130;;
    *)
      record_install_summary "\x1b[1;38;2;255;63;63m- Failed:\x1b[0m $step_label"
      return $step_status;;
  esac
}

run_optional_install_step() {
  step_label=$1
  shift

  prompt_user_for_update "$step_label"
  prompt_status=$?

  case $prompt_status in
    0)
      run_install_step "$step_label" "$@"
      return $?;;
    1)
      record_install_summary "\x1b[38;2;210;80;80m- Skipped:\x1b[0m $step_label"
      return 0;;
    130)
      record_install_summary "\x1b[1;38;2;255;63;63m- Aborted:\x1b[0m $step_label"
      return 130;;
    *)
      return $prompt_status;;
  esac
}

command_does_exist() {
  if type "$1" &> /dev/null
  then
    return 0
  else
    return 1
  fi
}

zsh_config_does_exist() {
  zshrc=$HOME/.zshrc
  if grep -Fq "$1" "$zshrc"
  then
     return 0
  else
    return 1
  fi
}

install_git_config() {
  # Install gitscripts
  directory_git='git'
  directory_git_scripts='git-scripts'
  git config --global alias.patch "!sh $install_current_directory/$directory_git/$directory_git_scripts/patch.sh"
  git config --global alias.shake "!sh $install_current_directory/$directory_git/$directory_git_scripts/shake.sh"
  git config --global alias.pushup "!sh $install_current_directory/$directory_git/$directory_git_scripts/pushup.sh"
  git config --global alias.rebaso "!sh $install_current_directory/$directory_git/$directory_git_scripts/rebaso.sh"
  git config --global alias.remove-beta "!sh $install_current_directory/$directory_git/$directory_git_scripts/remove-beta.sh"

  # Set the commit editor to the foreground app
  git config --global core.editor "$install_current_directory/$directory_git/$directory_git_scripts/editor-from-foreground-app.sh"

  # Set our directory for templates and hooks
  git config --global init.templatedir "$HOME/.git_templates"

  # Set our commit template
  git config --global commit.template "$install_current_directory/$directory_git"/gitmessage

  # For pulling divergent branches
  git config --global pull.rebase true
}

install_git_hooks() {
  mkdir -p "$HOME/.git_templates/hooks"

  # Copy the prepare-commit-msg to the global config
  cp "$install_current_directory/$directory_git/prepare-commit-msg" "$HOME/.git_templates/hooks/"
}

install_oh_my_zsh_plugins() {
  oh_my_zsh_plugin_directory="${ZSH_CUSTOM:-$HOME/.oh-my-zsh/custom}"

  # Maybe install Z
  z_directory="$oh_my_zsh_plugin_directory/plugins/zsh-z"
  if [ ! -d "$z_directory" ]
  then
    git clone https://github.com/agkozak/zsh-z "$z_directory/plugins/zsh-z"
  fi

  # Maybe install Starship
  if ! zsh_config_does_exist "# Starship"
  then
    sh -c "$(curl -fsSL https://starship.rs/install.sh)"
    {
      printf "\n# Starship\n" >> ~/.zshrc
      printf "export STARSHIP_CONFIG=%s/zshell/starship.config.toml\n" "$install_current_directory"
      printf "eval \$(starship init zsh)\n"
    } >> ~/.zshrc
  fi;

  # Maybe install Zsh Autosuggestions
  zsh_autosuggestion_directory="$oh_my_zsh_plugin_directory/plugins/zsh-autosuggestions"
  if [ ! -d "$zsh_autosuggestion_directory" ]
  then
    git clone https://github.com/zsh-users/zsh-autosuggestions "$zsh_autosuggestion_directory"
  fi
}

install_custom_aliases() {
  if ! zsh_config_does_exist "# Custom aliases"
  then
    {
      printf "\n# Custom aliases\n"
      printf "source %s/zshell/zshell.aliases.zsh\n" "$install_current_directory"
    } >> ~/.zshrc
  fi
}

install_custom_go_path() {
  if ! zsh_config_does_exist "# Custom Gopath"
  then
  {
    printf "\n# Custom Gopath\n"
    printf "export GOPATH=~/.go\n"
  } >> ~/.zshrc
  fi
}

install_nedryland_greeting() {
  if ! zsh_config_does_exist "# Nedryland Greeting"
  then
  {
    printf "\n# Nedryland Greeting\n"
    nedryland_loaded
  } >> ~/.zshrc
  fi
}

install_claude_skills() {
  shared_skills_source="$install_current_directory/skills"
  claude_skills_target="$HOME/.claude/skills"
  linked_claude_skills_source=""

  mkdir -p "$HOME/.claude"

  if [ -L "$claude_skills_target" ] && [ ! -e "$claude_skills_target" ]
  then
    rm "$claude_skills_target"
  fi

  if [ -L "$claude_skills_target" ]
  then
    linked_claude_skills_source=$(readlink "$claude_skills_target")
    if [ "$linked_claude_skills_source" != "$shared_skills_source" ]
    then
      rm "$claude_skills_target"
    fi
  fi

  if [ ! -e "$claude_skills_target" ] && [ ! -L "$claude_skills_target" ]
  then
    ln -s "$shared_skills_source" "$claude_skills_target"
  fi
}

sync_codex_skill_links() {
  shared_skills_source="$install_current_directory/skills"
  codex_skills_target="$HOME/.codex/skills"
  typeset -a shared_skill_paths codex_skill_links

  mkdir -p "$codex_skills_target"

  shared_skill_paths=("$shared_skills_source"/*(N))

  for skill_path in "${shared_skill_paths[@]}"
  do
    if [ -d "$skill_path" ]
    then
      skill_name=$(basename "$skill_path")
      codex_skill_link="$codex_skills_target/$skill_name"
      if [ -L "$codex_skill_link" ]
      then
        linked_skill_path=$(readlink "$codex_skill_link")
        if [ "$linked_skill_path" != "$skill_path" ]
        then
          rm "$codex_skill_link"
        fi
      fi

      if [ ! -e "$codex_skill_link" ] && [ ! -L "$codex_skill_link" ]
      then
        ln -s "$skill_path" "$codex_skill_link"
      fi
    fi
  done

  codex_skill_links=("$codex_skills_target"/*(N))

  for codex_skill_link in "${codex_skill_links[@]}"
  do
    if [ -L "$codex_skill_link" ]
    then
      linked_skill_path=$(readlink "$codex_skill_link")
      expected_skill_path="$shared_skills_source/$(basename "$codex_skill_link")"
      if [ "$linked_skill_path" = "$expected_skill_path" ] && [ ! -d "$expected_skill_path" ]
      then
        rm "$codex_skill_link"
      fi
    fi
  done
}

install_shared_skills() {
  install_claude_skills
  sync_codex_skill_links
}

install_gh_cli() {
  if ! command_does_exist gh
  then
    brew install gh
    gh config set editor "$install_current_directory/$directory_git/$directory_git_scripts/editor-from-foreground-app.sh"
  fi
}

install_cmux_theme() {
  cmux_config="$HOME/.config/cmux/cmux.json"
  cmux_theme_source="$install_current_directory/themes/Nedryland.cmux.json"

  if [ ! -f "$cmux_config" ]
  then
    return 1
  fi

  # Only touch the block while it's still the commented-out default template.
  # If it's already uncommented, it's either already applied or the user has
  # customized it themselves, so leave it alone.
  if ! grep -Fq '//   "workspaceColors" : {' "$cmux_config"
  then
    return 1
  fi

  # Strip the outer braces from the theme file so its contents can be
  # spliced directly into cmux.json as a top-level key.
  workspace_colors_block=$(sed '1d;$d' "$cmux_theme_source")
  cmux_config_updated="$cmux_config.nedryland-tmp"

  # Remove the commented-out default "workspaceColors" block and insert ours
  # just before "schemaVersion", so our trailing comma is always followed by a
  # real key (everything after "schemaVersion" may be commented out). Only
  # write the result if both patterns matched.
  if ! CMUX_WORKSPACE_COLORS="$workspace_colors_block" perl -0777 -ne '
    my $block = $ENV{CMUX_WORKSPACE_COLORS};
    s/  \/\/   "workspaceColors" : \{.*?\/\/   \},\n\n?//s or exit 1;
    s/^(\s*"schemaVersion"\s*:)/$block,\n$1/m or exit 1;
    print;
  ' "$cmux_config" > "$cmux_config_updated"
  then
    rm -f "$cmux_config_updated"
    return 1
  fi

  cat "$cmux_config_updated" > "$cmux_config"
  rm -f "$cmux_config_updated"
}

install_ghostty_theme() {
  ghostty_theme_source="$install_current_directory/themes/Nedryland.ghostty"
  ghostty_themes_directory="$HOME/.config/ghostty/themes"
  ghostty_config="$HOME/.config/ghostty/config"

  # Skip unless Ghostty is installed or already has a config directory.
  if [ ! -d "/Applications/Ghostty.app" ] \
    && [ ! -d "$HOME/Applications/Ghostty.app" ] \
    && [ ! -d "$HOME/.config/ghostty" ]
  then
    return 1
  fi

  mkdir -p "$ghostty_themes_directory"
  cp "$ghostty_theme_source" "$ghostty_themes_directory/Nedryland"

  if [ ! -f "$ghostty_config" ]
  then
    mkdir -p "$HOME/.config/ghostty"
    {
      printf "theme = Nedryland\n"
      printf "cursor-style = block\n"
      printf "font-family = Fira Code\n"
      printf "font-size = 15\n"
      printf "bold-is-bright = true\n"
    } > "$ghostty_config"
    return 0
  fi

  # A setting counts as set only on an uncommented `key =` line, so a
  # commented-out example (or a longer key like font-family-bold) does
  # not hide it. Replace an existing theme setting rather than appending a
  # second one.
  if grep -Eq '^[[:space:]]*theme[[:space:]]*=' "$ghostty_config"
  then
    sed -i '' -E 's/^[[:space:]]*theme[[:space:]]*=.*/theme = Nedryland/' "$ghostty_config"
  else
    printf "theme = Nedryland\n" >> "$ghostty_config"
  fi

  if ! grep -Eq '^[[:space:]]*cursor-style[[:space:]]*=' "$ghostty_config"
  then
    printf "cursor-style = block\n" >> "$ghostty_config"
  fi

  if ! grep -Eq '^[[:space:]]*font-family[[:space:]]*=' "$ghostty_config"
  then
    printf "font-family = Fira Code\n" >> "$ghostty_config"
  fi

  if ! grep -Eq '^[[:space:]]*font-size[[:space:]]*=' "$ghostty_config"
  then
    printf "font-size = 15\n" >> "$ghostty_config"
  fi

  if ! grep -Eq '^[[:space:]]*bold-is-bright[[:space:]]*=' "$ghostty_config"
  then
    printf "bold-is-bright = true\n" >> "$ghostty_config"
  fi
}

finicky_app_is_installed() {
  [ -d "/Applications/Finicky.app" ] || [ -d "$HOME/Applications/Finicky.app" ]
}

install_finicky_app() {
  if ! finicky_app_is_installed
  then
    brew install --cask finicky
  fi
}

install_finicky_config() {
  finicky_config_source="$install_current_directory/finicky/finicky.js"
  finicky_config_target="$HOME/.finicky.js"

  if ! finicky_app_is_installed
  then
    return 1
  fi

  # Replace a dangling link or one that points somewhere else.
  if [ -L "$finicky_config_target" ]
  then
    if [ "$(readlink "$finicky_config_target")" = "$finicky_config_source" ]
    then
      return 0
    fi
    rm "$finicky_config_target"
  fi

  # A regular file with the same contents is safe to swap for the link. A
  # different one may hold the user's own rules, so leave it alone.
  if [ -e "$finicky_config_target" ]
  then
    if ! cmp -s "$finicky_config_target" "$finicky_config_source"
    then
      printf "\x1b[38;2;210;80;80m%s differs from %s; leaving it in place. Move it aside and re-run to link it.\x1b[0m\n" "$finicky_config_target" "$finicky_config_source"
      return 1
    fi
    rm "$finicky_config_target"
  fi

  ln -s "$finicky_config_source" "$finicky_config_target"
  printf "\x1b[38;2;196;147;58mSet Finicky as the default browser once by hand: System Settings → Desktop & Dock → Default web browser → Finicky.\x1b[0m\n"
}

prompt_user_for_update() {
  prompt=$1
  selected_option="yes"
  prompt_emoji="❓"
  prompt_hint="\x1b[2;38;2;196;147;58mUse ← → to switch • Enter to confirm • Esc to abort\x1b[0m"
  prompt_has_rendered=0

  clear_prompt_block() {
    printf "\033[3A\r\033[K\033[1B\r\033[K\033[1B\r\033[K\033[2A\r"
  }

  case "$prompt" in
    *git\ config* )
      prompt_emoji="⚙️";;
    *git\ hooks* )
      prompt_emoji="🪝";;
    *Claude* )
      prompt_emoji="🧠";;
    *Codex* )
      prompt_emoji="🤖";;
  esac

  while true
  do
    if [ "$selected_option" = "yes" ]
    then
      yes_option="\x1b[1;30;48;2;97;188;101m YES \x1b[0m"
      no_option="\x1b[1;38;2;210;80;80m NO \x1b[0m"
    else
      yes_option="\x1b[1;38;2;97;188;101m YES \x1b[0m"
      no_option="\x1b[1;30;48;2;210;80;80m NO \x1b[0m"
    fi

    if [ "$prompt_has_rendered" -eq 1 ]
    then
      clear_prompt_block
    else
      prompt_has_rendered=1
    fi

    printf "\r\033[K%b \x1b[1;37mUpdate %s?\x1b[0m\n\033[K  %b   %b\n\033[K  %b\n" "$prompt_emoji" "$prompt" "$yes_option" "$no_option" "$prompt_hint"

    read -rsk1 reply

    case $reply in
      [Yy] )
        clear_prompt_block
        return 0;;
      [Nn] )
        clear_prompt_block
        return 1;;
      " " | "" | $'\n' | $'\r' )
        clear_prompt_block
        if [ "$selected_option" = "yes" ]
        then
          return 0
        else
          return 1
        fi;;
      $'\e' )
        if read -rsk1 -t 0.01 next_key
        then
          if [ "$next_key" = "[" ]
          then
            read -rsk1 arrow_key
            case $arrow_key in
              C )
                selected_option="no";;
              D )
                selected_option="yes";;
            esac
          fi
        else
          clear_prompt_block
          return 130
        fi;;
    esac
  done
}

nedryland_init() {
  run_install_step "git config" install_git_config || return $?
  run_install_step "git hooks" install_git_hooks || return $?
  run_install_step "Oh My Zsh plugins" install_oh_my_zsh_plugins || return $?
  run_install_step "custom aliases" install_custom_aliases || return $?
  run_install_step "custom GOPATH" install_custom_go_path || return $?
  run_install_step "Nedryland greeting" install_nedryland_greeting || return $?
  run_install_step "GitHub CLI" install_gh_cli || return $?
  run_install_step "shared skills" install_shared_skills || return $?
  run_install_step "cmux theme" install_cmux_theme || return $?
  run_install_step "Ghostty theme" install_ghostty_theme || return $?
  run_install_step "Finicky" install_finicky_app || return $?
  run_install_step "Finicky config" install_finicky_config || return $?
}

nedryland_update() {
  run_optional_install_step "git config" install_git_config || return $?
  run_optional_install_step "git hooks" install_git_hooks || return $?
  run_optional_install_step "Claude shared skills" install_claude_skills || return $?
  run_optional_install_step "Codex skill symlinks" sync_codex_skill_links || return $?
  run_optional_install_step "cmux theme" install_cmux_theme || return $?
  run_optional_install_step "Ghostty theme" install_ghostty_theme || return $?
  run_optional_install_step "Finicky config" install_finicky_config || return $?
}

# Check if we need to do an initial install of Nedryland
if ! command_does_exist nedryland
then
  nedryland_init
  install_status=$?
else
  if [ "${NEDRYLAND_SUPPRESS_UPDATE_BANNER:-0}" != "1" ]
  then
    printf "\n\x1b[1;38;2;255;63;63mNedryland has already been installed. Running updates...\n\033[0m"
  fi
  nedryland_update
  install_status=$?
fi

if [ "$install_status" -eq 130 ]
then
  printf "\n\x1b[1;38;2;255;63;63mInstall aborted.\x1b[0m\n"
elif [ "$install_status" -eq 0 ]
then
  printf "\n\x1b[1;38;2;97;188;101mInstall complete.\x1b[0m\n"
else
  printf "\n\x1b[1;38;2;255;63;63mInstall failed.\x1b[0m\n"
fi

print_install_summary

exit "$install_status"
