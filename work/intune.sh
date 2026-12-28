#!/usr/bin/env bash
# Microsoft Intune on Arch and CachyOS. Installs and starts the client; signing
# in and enrolling the device are always done by hand in the Intune Portal.
#
#   bash work/intune.sh --check   report the services and the Secret Service

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../libexec/common.sh"

# The first two are in the Arch repositories, the rest in the AUR. The installed
# gnome-keyring is only a library and fallback here; nothing below starts it.
INTUNE_PACKAGES=(gnome-keyring libsecret microsoft-edge-stable-bin microsoft-identity-broker-bin intune-portal-bin)

# Only a real Arch desktop with the work profile. dot-install already picks the
# profile, but work/install.sh can be run directly, and OS says WSL only when
# the kernel's name does, which a custom WSL kernel may not.
intune_applies() {
  local profile=""
  [[ "$OS" == Arch ]] || return 1
  [[ -z "${WSL_DISTRO_NAME:-}" && ! -e "${WSL_RUN_DIR:-/run/WSL}" ]] || return 1
  [[ ! -f "$HOME/.dotfiles-profile" ]] || profile=$(tr -d '[:space:]' <"$HOME/.dotfiles-profile")
  [[ "$profile" == work ]]
}

# Intune looks for its registration under ~/.local/state but keeps it under
# ~/.config. The target appears only after enrollment, so a dangling link to it
# is correct, and anything else already at the link path is left alone.
link_intune_registration() {
  local target="$HOME/.config/intune/registration.toml"
  local link="$HOME/.local/state/intune/registration.toml"

  if [[ -L "$link" ]]; then
    [[ "$(readlink "$link")" == "$target" || -e "$link" ]] ||
      log_warning "$link points to a missing file, $(readlink "$link"); leaving it unchanged."
    return 0
  fi
  if [[ -e "$link" ]]; then
    log_info "Keeping the existing $link"
    return 0
  fi
  mkdir -p "${link%/*}" && ln -s "$target" "$link"
}

# Only a running provider counts, not one D-Bus could start. This never starts
# one: on KDE, ksecretd already offers this, and a second one such as GNOME
# Keyring would compete with it.
secret_service_available() {
  local names
  names=$(busctl --user --acquired list 2>/dev/null) || return 1
  # The name is the first column; a longer name must not count.
  [[ $'\n'"$names" == *$'\n'"org.freedesktop.secrets "* ]]
}

check_intune() {
  local status=0
  if systemctl is-active --quiet intune-daemon.socket; then
    log_success "intune-daemon.socket is active"
  else
    log_warning "intune-daemon.socket is not active"
    status=1
  fi
  if systemctl --user is-active --quiet intune-agent.timer; then
    log_success "intune-agent.timer is active"
  else
    log_warning "intune-agent.timer is not active"
    status=1
  fi
  # The timer stays active when the check-ins it starts fail. systemd forgets the
  # result when the session ends, and a check-in skipped because the device isn't
  # enrolled yet doesn't count as failed.
  if systemctl --user is-failed --quiet intune-agent.service; then
    log_warning "The last background Intune check-in failed; see: journalctl --user -u intune-agent.service. To try again: systemctl --user start intune-agent.service"
    status=1
  elif [[ -n "$(systemctl --user show --property=ExecMainExitTimestamp --value intune-agent.service 2>/dev/null)" ]]; then
    log_success "The last background Intune check-in didn't fail"
  else
    log_info "Unknown: no background Intune check-in has finished since you logged in"
  fi
  # A static, D-Bus activated service: idle is normal until something signs in.
  if systemctl is-active --quiet microsoft-identity-device-broker.service; then
    log_success "microsoft-identity-device-broker.service is active"
  elif systemctl is-failed --quiet microsoft-identity-device-broker.service; then
    log_warning "microsoft-identity-device-broker.service failed; see: journalctl -u microsoft-identity-device-broker.service"
    status=1
  elif [[ "$(systemctl show --property=LoadState --value microsoft-identity-device-broker.service)" != loaded ]]; then
    log_warning "microsoft-identity-device-broker.service is missing; reinstall microsoft-identity-broker-bin"
    status=1
  else
    log_info "microsoft-identity-device-broker.service is idle; it starts when Intune Portal needs it"
  fi
  if secret_service_available; then
    log_success "A Secret Service provider is available"
  else
    log_warning "No Secret Service provider is on the user bus. On KDE, enable KWallet; Intune can't store its sign-in without one."
    status=1
  fi
  return "$status"
}

setup_intune() {
  local package
  for package in "${INTUNE_PACKAGES[@]}"; do
    install_arch_aur_package "$package" || return
    if ! pacman -Q -- "$package" >/dev/null 2>&1; then
      log_warning "Skipping Intune setup: $package is not installed."
      return 0
    fi
  done
  link_intune_registration || return

  # Only the socket and the timer are enabled; the agent and device broker
  # services are static and started by them.
  sudo systemctl daemon-reload || return
  sudo systemctl enable --now intune-daemon.socket || return
  if ! systemctl --user daemon-reload || ! systemctl --user enable --now intune-agent.timer; then
    log_warning "Could not start intune-agent.timer; run 'systemctl --user enable --now intune-agent.timer' from your desktop session."
  fi

  check_intune || log_warning "Intune is installed, but a check failed; run 'make intune-check' after restarting."
  log_info "To finish: restart, open Microsoft Intune Portal, sign in and enroll, then confirm the device shows as compliant."
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  if [[ $# -ne 1 || "$1" != --check ]]; then
    printf 'Usage: work/intune.sh --check\n' >&2
    exit 2
  fi
  check_intune
fi
