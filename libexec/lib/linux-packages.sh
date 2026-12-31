#!/usr/bin/env bash
# Package backends for the main bootstrap and install paths.

linux_package_manager() {
  case "${OS:-}" in
    Ubuntu | Debian | WSL) printf '%s\n' apt ;;
    Arch) printf '%s\n' pacman ;;
    AzureLinux) printf '%s\n' tdnf ;;
    *) return 1 ;;
  esac
}

install_tdnf_packages() {
  sudo tdnf install -y "$@"
}

install_pacman_packages() {
  # Refresh and upgrade together: Arch does not support partial upgrades.
  sudo pacman -Syu --needed --noconfirm -- "$@"
}

arch_aur_helper() {
  local helper path
  for helper in paru yay; do
    if path=$(type -P "$helper"); then
      [[ "$path" == /* ]] || path="$PWD/$path"
      printf '%s\n' "$path"
      return
    fi
  done
  return 1
}

install_arch_aur_package() {
  local package="$1" helper helper_dir build_path shims
  if pacman -Si -- "$package" >/dev/null 2>&1; then
    # install_pacman_packages already refreshed and upgraded the system.
    pacman -Q -- "$package" >/dev/null 2>&1 && return 0
    sudo pacman -S --needed --noconfirm -- "$package"
    return
  fi
  if ((EUID != 0)); then
    # CachyOS has paru in its repositories; Arch itself doesn't. Upgrade with it:
    # work setup can get here after a failed upgrade, or without one.
    if ! arch_aur_helper >/dev/null && ! pacman -Q -- "$package" >/dev/null 2>&1 &&
      pacman -Si -- paru >/dev/null 2>&1; then
      log_info "Upgrading the system and installing paru to build AUR packages."
      install_pacman_packages paru || log_warning "Could not install paru."
    fi
    if helper=$(arch_aur_helper); then
      # Match the broker's makepkg PATH so AUR builds don't use mise's shims.
      build_path=/usr/local/bin:/usr/bin:/bin
      helper_dir=${helper%/*}
      helper_dir=${helper_dir:-/}
      shims="${MISE_DATA_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/mise}/shims"
      case "$helper_dir" in
        /usr/local/bin | /usr/bin | /bin) ;;
        *)
          if [[ ! "$helper_dir" -ef "$shims" ]]; then
            build_path+=":$helper_dir"
          fi
          ;;
      esac
      PATH="$build_path" "$helper" -S --needed --noconfirm -- "$package"
      return
    fi
  fi
  pacman -Q -- "$package" >/dev/null 2>&1 && return 0
  log_warning "Skipping $package (AUR): as a non-root user, run paru -S $package or yay -S $package with an installed helper."
}
