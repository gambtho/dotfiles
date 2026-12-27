#!/usr/bin/env bash

set -euo pipefail

source "$(dirname "$0")/../../libexec/common.sh"

MARKER_FILE="$(dirname "$0")/git_updated"

# Function to use git ppa for latest version
git_ppa() {
  # Mint lacks --no-update. Keep the lock-aware refresh below on both systems.
  local help
  help=$(apt-add-repository --help)
  if [[ "$help" == *--no-update* ]]; then
    sudo apt-add-repository --no-update ppa:git-core/ppa
  else
    sudo apt-add-repository ppa:git-core/ppa
  fi
  sudo_apt apt-get update
  sudo_apt apt-get install -y git
}

# Main function
main() {
  if [[ -f "$MARKER_FILE" ]]; then
    log_info "Background already set. Skipping."
    exit 0
  fi

  detect_os

  case "$(linux_package_manager)" in
    apt)
      if [[ "$OS" == Debian ]]; then
        log_info "Skipping the Ubuntu Git PPA on Debian; Git comes from the APT package list."
      else
        git_ppa
        log_success "git updated to latest version"
      fi
      ;;
    pacman)
      log_info "Skipping the Ubuntu Git PPA on Arch; Git comes from the pacman package list."
      ;;
    *)
      if [[ "$OS" == macOS ]]; then
        log_info "update script to install latest git for mac"
      else
        log_warning "Unsupported operating system."
      fi
      ;;
  esac

  # Create marker file to indicate script has run
  touch "$MARKER_FILE"
  log_success "Marker file created. The script will not run again."
}

main "$@"
