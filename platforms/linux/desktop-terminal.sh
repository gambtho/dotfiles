#!/usr/bin/env bash
# Set up the terminals on an Arch desktop: the pinned Rex server and Rex Rune
# client, and Ghostty as Plasma's default terminal. Konsole stays installed,
# because Dolphin's terminal panel uses it. Safe to rerun; needs no sudo.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
source "$ROOT/libexec/log-helper"
source "$ROOT/libexec/lib/artifacts.sh"
# shellcheck source=config/versions.env
source "$ROOT/config/versions.env"

BIN_DIR="$HOME/.local/bin"

# Rex Rune only attaches to a server, so give this account one. --user keeps it
# to login sessions: no lingering, and it starts on the first connection.
install_rex_server() {
  local unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
  bash "$ROOT/libexec/rex" install || return
  if ! systemctl --user show --property=Version >/dev/null 2>&1; then
    log_warning "No user session here. After signing in, run dot-install again to set up the Rex server."
    return 0
  fi
  if [[ -e "$unit_dir/rex.service" && -e "$unit_dir/rex.socket" ]]; then
    # Possibly turned off on purpose, so say so rather than turn it back on.
    systemctl --user is-active --quiet rex.socket || systemctl --user is-active --quiet rex.service ||
      log_warning "The Rex server is off, so Rex Rune can't connect. To start it: systemctl --user enable --now rex.socket"
    return 0
  fi
  "$BIN_DIR/rex" --autostart=false server install --user
}

# The release tarball installs for one user and, without its installer's
# receipt, never updates itself, so the pin decides the version.
install_rex_rune() {
  local arch digest name stage status=0
  if [[ -x "${REX_RUNE_SYSTEM_BIN:-/usr/bin/rex-rune}" ]]; then
    log_info "Rex Rune is installed as a system package; leaving it to the package manager."
    return 0
  fi
  arch="${ARTIFACT_ARCH:-$(uname -m)}"
  case "$arch" in
    x86_64) digest="$REX_RUNE_LINUX_X86_64_SHA256" ;;
    aarch64 | arm64) arch=aarch64 digest="$REX_RUNE_LINUX_AARCH64_SHA256" ;;
    *)
      log_warning "No Rex Rune build for $arch."
      return 0
      ;;
  esac
  # Left by upstream's own installer, whose in-app updates would pass the pin.
  rm -f -- "${XDG_DATA_HOME:-$HOME/.local/share}/rex-rune/install.json" || return
  if [[ "$("$BIN_DIR/rex-rune" --version 2>/dev/null)" == "rex-rune ${REX_RUNE_VERSION#v}" ]] &&
    [[ -f "${XDG_DATA_HOME:-$HOME/.local/share}/applications/dev.shuv.rex-rune.desktop" ]]; then
    log_info "Rex Rune $REX_RUNE_VERSION is installed."
    return 0
  fi
  name="rex-rune-${REX_RUNE_VERSION#v}-$arch-linux-gnu"
  stage=$(mktemp -d) || return
  {
    download_verified_artifact "$REX_RUNE_RELEASE_BASE/$name.tar.gz" "$digest" "$stage/rex-rune.tar.gz" &&
      tar -xzf "$stage/rex-rune.tar.gz" -C "$stage" &&
      XDG_BIN_HOME="$BIN_DIR" bash "$stage/$name/scripts/install-desktop.sh" --copy "$stage/$name/bin/rex-rune"
  } || status=$?
  rm -rf -- "$stage"
  return "$status"
}

# Done once: afterwards the choice in System Settings is yours, and Plasma can
# store "Konsole" as no choice at all, so there is nothing to compare against.
make_ghostty_default() {
  local marker="${XDG_STATE_HOME:-$HOME/.local/state}/dotfiles/ghostty-default-terminal" current
  [[ ! -e "$marker" ]] || return 0
  command -v kwriteconfig6 >/dev/null 2>&1 && command -v ghostty >/dev/null 2>&1 || return 0
  current=$(kreadconfig6 --file kdeglobals --group General --key TerminalService) || return
  if [[ -n "$current" && "$current" != org.kde.konsole.desktop ]]; then
    log_info "Keeping your default terminal: $current"
  else
    # Both terminals claim Ctrl+Alt+T. Leave a shortcut you changed alone.
    current=$(kreadconfig6 --file kglobalshortcutsrc --group services --group org.kde.konsole.desktop --key _launch) || return
    if [[ -z "$current" ]]; then
      kwriteconfig6 --file kglobalshortcutsrc --group services --group org.kde.konsole.desktop --key _launch none || return
    fi
    # TerminalService last: it is what a rerun checks, so a failure retries it all.
    kwriteconfig6 --file kdeglobals --group General --key TerminalApplication 'ghostty --gtk-single-instance=true' &&
      kwriteconfig6 --file kdeglobals --group General --key TerminalService com.mitchellh.ghostty.desktop || return
    log_success "Ghostty is the default terminal. Ctrl+Alt+T opens it after you next sign in."
  fi
  mkdir -p "${marker%/*}" && : >"$marker"
}

status=0
make_ghostty_default || status=1
install_rex_server || status=1
install_rex_rune || status=1
exit "$status"
