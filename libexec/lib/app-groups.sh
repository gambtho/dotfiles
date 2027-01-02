#!/usr/bin/env bash
# Optional desktop app groups. A machine lists the ones it wants in
# ~/.dotfiles-apps, whatever its profile; profiles/apps/<group>_pacman names the
# packages and <group>_flatpak the Flathub apps; a group has either or both.
# Sourced after libexec/common.sh, never executed.

APP_GROUPS_DIR="$(dirname "${BASH_SOURCE[0]}")/../../profiles/apps"

app_groups_file() { printf '%s\n' "$HOME/.dotfiles-apps"; }

available_app_groups() {
  local list name
  for list in "$APP_GROUPS_DIR"/*_{pacman,flatpak}; do
    [[ -f "$list" ]] || continue
    name=${list##*/}
    printf '%s\n' "${name%_*}"
  done | sort -u
}

# Print each known group the machine chose, once. Unknown names only warn, on
# stderr: a typo, or a group a later version drops, must not stop an install.
chosen_app_groups() {
  local file line name available seen=" "
  local -a names=()
  file=$(app_groups_file)
  [[ -e "$file" ]] || return 0
  available=$(available_app_groups)
  while IFS= read -r line || [[ -n "$line" ]]; do
    line=${line%%#*}
    IFS=$' \t\r' read -r -a names <<<"$line"
    for name in ${names[@]+"${names[@]}"}; do
      [[ "$seen" != *" $name "* ]] || continue
      seen+="$name "
      if grep -qxF -- "$name" <<<"$available"; then
        printf '%s\n' "$name"
      else
        log_warning "Unknown app group in $file: $name. Choose from: ${available//$'\n'/, }" >&2
      fi
    done
  done <"$file"
}

# Print what the groups' lists of one kind, pacman or flatpak, name.
app_group_list() {
  local kind="$1" group list
  shift
  for group in "$@"; do
    list="$APP_GROUPS_DIR/${group}_$kind"
    [[ -f "$list" ]] || continue
    awk 'NF' "$list"
  done | sort -u
}

# Any profile can choose a group, so Flatpak and Flathub may not be set up yet.
# sudo, because Flatpak's own prompt needs a desktop session.
install_flathub_apps() {
  local app
  if ! command -v flatpak >/dev/null; then
    install_arch_aur_package flatpak </dev/null || return
  fi
  # Look first: --if-not-exists would still clear a filter set on the remote.
  if ! flatpak remotes --system --columns=name | grep -qxF flathub; then
    sudo flatpak remote-add --system --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo </dev/null || return
  fi
  for app in "$@"; do
    # The player asks for the SSH keys and most home folders. Block what it can
    # do without before it can first run; a person's own --user override still
    # wins. Documents stays: the player may keep recordings or connections there.
    if [[ "$app" == com.nomachine.nxplayer ]] &&
      ! sudo flatpak override --system --nofilesystem='~/.ssh' --nofilesystem=xdg-desktop \
        --nofilesystem=xdg-music --nofilesystem=xdg-pictures --nofilesystem=xdg-videos "$app" </dev/null; then
      log_warning "Could not limit the folders $app can open; skipping it."
      continue
    fi
    # System overrides don't reach a copy someone installed with --user.
    if [[ "$app" == com.nomachine.nxplayer ]] && flatpak info --user "$app" >/dev/null 2>&1; then
      log_warning "Your own copy of $app can still open ~/.ssh and other folders. Run flatpak uninstall --user $app, then make apps."
      continue
    fi
    flatpak info "$app" >/dev/null 2>&1 && continue
    sudo flatpak install --system --noninteractive flathub "$app" </dev/null || log_warning "Could not install $app; continuing."
  done
}

# Packages leave these off. A service someone masked stays off.
start_printing_services() {
  local unit state status=0
  for unit in cups.service avahi-daemon.service; do
    state=$(systemctl is-enabled "$unit" 2>/dev/null) || true
    if [[ "$state" == masked ]]; then
      log_info "Leaving $unit off: it is masked."
    elif [[ "$state" != enabled ]] || ! systemctl is-active --quiet "$unit"; then
      sudo systemctl enable --now "$unit" || status=1
    fi
  done
  return "$status"
}

# xdg-mime query can return a fallback app even when no default was chosen.
missing_web_defaults() {
  local file
  local -a files=()
  for file in "$@"; do
    [[ -e "$file" || -L "$file" ]] || continue
    [[ -f "$file" && -r "$file" ]] || return 1
    [[ "$file" == /* ]] || file="./$file"
    files+=("$file")
  done
  awk '
    FNR == 1 { defaults = 0 }
    /^[[:space:]]*\[/ {
      defaults = ($0 ~ /^[[:space:]]*\[Default Applications\][[:space:]]*$/)
    }
    defaults && /^[[:space:]]*x-scheme-handler\/http[[:space:]]*=[[:space:];]*[^[:space:];]/ { http = 1 }
    defaults && /^[[:space:]]*x-scheme-handler\/https[[:space:]]*=[[:space:];]*[^[:space:];]/ { https = 1 }
    END {
      if (!http) printf "x-scheme-handler/http "
      if (!https) printf "x-scheme-handler/https "
    }
  ' "${files[@]}" </dev/null
}

set_firefox_web_defaults() {
  local file="${XDG_CONFIG_HOME:-$HOME/.config}/mimeapps.list" missing
  local apps="${XDG_DATA_HOME:-$HOME/.local/share}/applications" desktop="${XDG_CURRENT_DESKTOP:-}"
  local -a schemes desktops preference_files=("$file" "$apps/mimeapps.list" "$apps/defaults.list")
  # Display variables alone can come from forwarding to a headless SSH host.
  [[ -n "$desktop" || (-z "${SSH_CONNECTION:-}" && -n "${WAYLAND_DISPLAY:-}${DISPLAY:-}") ]] || return 0
  command -v firefox >/dev/null && command -v xdg-mime >/dev/null || return 0

  IFS=: read -r -a desktops <<<"${desktop,,}"
  for desktop in "${desktops[@]}"; do
    [[ "$desktop" =~ ^[a-z0-9_-]+$ ]] || continue
    preference_files+=("${file%/*}/$desktop-mimeapps.list" "$apps/$desktop-mimeapps.list")
  done
  # Older xdg-mime also reads a per-user defaults.list with the menu prefix.
  if [[ "${XDG_MENU_PREFIX:-}" =~ ^[a-zA-Z0-9_-]+$ ]]; then
    preference_files+=("$apps/${XDG_MENU_PREFIX}defaults.list")
  fi
  # A new config-home default would override choices in older per-user files.
  missing=$(missing_web_defaults "${preference_files[@]}") || return
  [[ -n "$missing" ]] || return 0
  # xdg-mime replaces the file; do not detach a user's managed symlink.
  [[ ! -L "$file" ]] || return 1
  read -r -a schemes <<<"$missing"
  xdg-mime default firefox.desktop "${schemes[@]}" || return
  # Some xdg-mime versions report success even if the write failed.
  missing=$(missing_web_defaults "${preference_files[@]}") && [[ -z "$missing" ]]
}

# Call only after a successful full upgrade: Arch does not support partial ones.
# Desktop apps are extras, so each failure warns and the rest still install.
install_app_groups() {
  local chosen packages package
  local -a groups=() flatpaks=()
  chosen=$(chosen_app_groups) || return
  [[ -n "$chosen" ]] || return 0
  while IFS= read -r package; do groups+=("$package"); done <<<"$chosen"
  log_info "Installing app groups: ${groups[*]}"
  packages=$(app_group_list pacman "${groups[@]}") || return
  while IFS= read -r package; do
    [[ -n "$package" ]] || continue
    # Installers may read stdin; keep them off the package list.
    install_arch_aur_package "$package" </dev/null || log_warning "Could not install $package; continuing."
  done <<<"$packages"
  packages=$(app_group_list flatpak "${groups[@]}") || return
  while IFS= read -r package; do
    [[ -z "$package" ]] || flatpaks+=("$package")
  done <<<"$packages"
  if ((${#flatpaks[@]})); then
    install_flathub_apps "${flatpaks[@]}" || log_warning "Could not set up Flathub; skipping: ${flatpaks[*]}"
  fi
  if [[ " ${groups[*]} " == *" printing "* ]]; then
    start_printing_services || log_warning "Could not start every printing service; continuing."
  fi
}
