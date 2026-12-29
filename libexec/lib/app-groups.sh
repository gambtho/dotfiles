#!/usr/bin/env bash
# Optional desktop app groups. A machine lists the ones it wants in
# ~/.dotfiles-apps, whatever its profile; profiles/apps/<group>_pacman names the
# packages. Sourced after libexec/common.sh, never executed.

APP_GROUPS_DIR="$(dirname "${BASH_SOURCE[0]}")/../../profiles/apps"

app_groups_file() { printf '%s\n' "$HOME/.dotfiles-apps"; }

available_app_groups() {
  local list name
  for list in "$APP_GROUPS_DIR"/*_pacman; do
    [[ -f "$list" ]] || continue
    name=${list##*/}
    printf '%s\n' "${name%_pacman}"
  done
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

app_group_packages() {
  local group
  for group in "$@"; do
    awk 'NF' "$APP_GROUPS_DIR/${group}_pacman"
  done | sort -u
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

# Call only after a successful full upgrade: Arch does not support partial ones.
# Desktop apps are extras, so each failure warns and the rest still install.
install_app_groups() {
  local chosen packages package
  local -a groups=()
  chosen=$(chosen_app_groups) || return
  [[ -n "$chosen" ]] || return 0
  while IFS= read -r package; do groups+=("$package"); done <<<"$chosen"
  log_info "Installing app groups: ${groups[*]}"
  packages=$(app_group_packages "${groups[@]}") || return
  while IFS= read -r package; do
    # Installers may read stdin; keep them off the package list.
    install_arch_aur_package "$package" </dev/null || log_warning "Could not install $package; continuing."
  done <<<"$packages"
  if [[ " ${groups[*]} " == *" printing "* ]]; then
    start_printing_services || log_warning "Could not start every printing service; continuing."
  fi
}
