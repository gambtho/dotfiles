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

# Any fish or zsh login shell is the person's choice, so never swap one for the
# other or for another copy: updates run this every time. Otherwise personal and
# work machines get fish; servers and workers get zsh.
set_default_login_shell() {
  local current preferred=fish path profile="${DOTFILES_PROFILE:-}"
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
  case "${current##*/}" in
    fish | zsh) return 0 ;;
  esac
  if [[ -z "$profile" && -r "$HOME/.dotfiles-profile" ]]; then
    profile=$(tr -d '[:space:]' <"$HOME/.dotfiles-profile")
  fi
  [[ "$profile" != server && "$profile" != worker ]] || preferred=zsh
  # Never settle for the other shell: later runs would keep it as your choice.
  if ! path=$(find_shell "$preferred"); then
    log_warning "$preferred isn't installed, so your login shell is unchanged. Install it, then run dot-install again."
    return 1
  fi
  if [[ "$preferred" == fish ]] && ! fish_config_linked; then
    log_warning "The managed fish config isn't in place, so your login shell is unchanged."
    return 1
  fi
  change_login_shell "$path"
}

# `make fish-shell`: the explicit switch for a machine that already uses zsh.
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

install_zshenv() {
  local migrated=false
  if [[ -f "$HOME/.zshenv" && ! -L "$HOME/.zshenv" ]]; then
    if [[ -e "$HOME/.zshenv.local" || -L "$HOME/.zshenv.local" ]]; then
      log_error "Cannot migrate $HOME/.zshenv: $HOME/.zshenv.local already exists."
    fi
    mv -- "$HOME/.zshenv" "$HOME/.zshenv.local"
    migrated=true
  fi

  SKIPPED_DESTINATIONS=()
  if ! link_managed_file \
    "$ROOT/core/shell/zshenv.symlink" "$HOME/.zshenv" replace-symlinks; then
    if [[ "$migrated" == true && ! -e "$HOME/.zshenv" && ! -L "$HOME/.zshenv" ]]; then
      mv -- "$HOME/.zshenv.local" "$HOME/.zshenv"
    fi
    return 1
  fi
  if [[ ${#SKIPPED_DESTINATIONS[@]} -gt 0 ]]; then
    log_warning "$HOME/.zshenv already exists as a real file; leaving it unchanged."
  fi
}

# Main function
main() {
  if [[ "${1:-}" == --use-fish ]]; then
    use_fish_login_shell
    return
  fi
  install_zshenv
  link_fish_config "$ROOT" "$HOME"
  set_default_login_shell
  log_success "Shell setup complete."
}

if [[ "${SHELL_INSTALL_SOURCE_ONLY:-0}" != 1 ]]; then
  main "$@"
fi
