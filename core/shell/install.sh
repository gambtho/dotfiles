#!/usr/bin/env bash

set -euo pipefail

# Source the common functions, including detect_os and command_exists
source "$(dirname "${BASH_SOURCE[0]}")/../../libexec/common.sh"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"

current_login_shell() {
  local entry=""
  if [[ "$OS" == macOS ]]; then
    dscl . -read "/Users/$USER" UserShell | awk '{print $2}'
    return
  fi
  # $SHELL is stale until the next login, so ask the account database first.
  entry=$(getent passwd "$USER" 2>/dev/null) || entry=""
  printf '%s\n' "${entry:+${entry##*:}}"
}

find_shell() {
  if [[ -x "$HOME/.local/bin/$1" ]]; then
    printf '%s\n' "$HOME/.local/bin/$1"
  else
    command -v "$1"
  fi
}

change_login_shell() {
  local path="$1"
  if ! grep -qxF -- "$path" "${SHELLS_FILE:-/etc/shells}"; then
    log_info "Adding $path to /etc/shells..."
    echo "$path" | sudo tee -a "${SHELLS_FILE:-/etc/shells}" >/dev/null
  fi
  log_info "Setting login shell to $path..."
  if [[ "$OS" == macOS ]]; then
    chsh -s "$path"
  else
    sudo chsh -s "$path" "$USER"
  fi
}

# fish as a login shell without the managed config would lose the managed PATH.
fish_config_linked() {
  [[ "$HOME/.config/fish/config.fish" -ef "$ROOT/core/fish/config.fish" ]]
}

# Changing the login shell needs sudo, so an install only says how to do it and
# fails this step. DOTFILES_SET_LOGIN_SHELL=1 lets an unattended VM setup go
# ahead; even then a zsh login shell is the person's choice and stays.
set_default_login_shell() {
  local current path
  detect_os
  case "$OS" in
    macOS | Ubuntu | Debian | WSL | Arch | AzureLinux) ;;
    *)
      log_warning "Unsupported operating system."
      exit 1
      ;;
  esac
  current=$(current_login_shell)
  current=${current:-${SHELL:-}}
  [[ "${current##*/}" != fish ]] || return 0
  if ! path=$(find_shell fish); then
    log_warning "fish isn't installed, so your login shell is unchanged. Install it, then run dot-install again."
    return 1
  fi
  if ! fish_config_linked; then
    log_warning "The managed fish config isn't in place, so your login shell is unchanged."
    return 1
  fi
  if [[ "${DOTFILES_SET_LOGIN_SHELL:-0}" == 1 && "${current##*/}" != zsh ]]; then
    change_login_shell "$path"
    return
  fi
  log_warning "Your login shell is ${current:-unknown}, but these dotfiles set up fish. Run this, which uses sudo, then log out and back in: make -C \"$ROOT\" fish-shell"
  return 1
}

# `make fish-shell`: the explicit switch, from any login shell.
use_fish_login_shell() {
  local current path
  detect_os
  path=$(find_shell fish) || log_error "fish is not installed. Run dot-install first."
  link_fish_config "$ROOT" "$HOME"
  fish_config_linked || log_error "The managed fish config isn't in place, so your login shell is unchanged."
  current=$(current_login_shell)
  if [[ "${current##*/}" == fish ]]; then
    log_info "The login shell is already $current."
    return 0
  fi
  change_login_shell "$path"
  log_success "Log out and back in to start using fish."
}

# These dotfiles used to link zsh's startup files. Remove the links that now
# point at nothing: an app that appends to ~/.zprofile would write through one
# into this checkout.
remove_zsh_links() {
  local name file
  for name in zshenv zprofile zshrc; do
    file="$HOME/.$name"
    if [[ -L "$file" && ! -e "$file" && "$(readlink "$file")" == "$ROOT/core/shell/$name.symlink" ]]; then
      rm -- "$file"
      log_info "Removed the old link $file."
    fi
  done
}

# Checked on every run: `make relink` may have removed the links already.
name_unread_zsh_files() {
  local file
  for file in "$HOME/.localrc" "$HOME/.zshenv.local" "$HOME/.zprofile.local" "$ROOT"/work/*.local.zsh; do
    [[ ! -e "$file" ]] || log_warning "These dotfiles no longer read $file. Move what you still need to ~/.config/fish/local.fish, then rename the file to stop this warning."
  done
}

# Main function
main() {
  if [[ "${1:-}" == --use-fish ]]; then
    use_fish_login_shell
    return
  fi
  remove_zsh_links
  name_unread_zsh_files
  link_fish_config "$ROOT" "$HOME"
  set_default_login_shell
  log_success "Shell setup complete."
}

if [[ "${SHELL_INSTALL_SOURCE_ONLY:-0}" != 1 ]]; then
  main "$@"
fi
