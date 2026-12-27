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

install_arch_aur_package() {
  local package="$1" helper
  if pacman -Si -- "$package" >/dev/null 2>&1; then
    # install_pacman_packages already refreshed and upgraded the system.
    pacman -Q -- "$package" >/dev/null 2>&1 && return 0
    sudo pacman -S --needed --noconfirm -- "$package"
    return
  fi
  if ((EUID != 0)); then
    for helper in paru yay; do
      if command -v "$helper" >/dev/null; then
        "$helper" -S --needed --noconfirm -- "$package"
        return
      fi
    done
  fi
  pacman -Q -- "$package" >/dev/null 2>&1 && return 0
  log_warning "Skipping $package (AUR): as a non-root user, run paru -S $package or yay -S $package with an installed helper."
}
