#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
  export OS_RELEASE_FILE="$TEST_ROOT/os-release"
  uname() { printf 'Linux\n'; }
  export -f uname
}

@test "os-release selects Linux package managers by ID or whole ID_LIKE tokens" {
  local release expected
  while IFS='|' read -r release expected; do
    printf '%b\n' "$release" >"$OS_RELEASE_FILE"
    run bash -eu -c '
      source "$1/libexec/common.sh"
      grep() {
        [[ "${@: -1}" != /proc/version ]] || return 1
        command grep "$@"
      }
      detect_os
      printf "%s:%s\n" "$OS" "$(linux_package_manager || :)"
    ' _ "$REPO_ROOT"
    [ "$status" -eq 0 ]
    [ "$output" = "$expected" ]
  done <<'EOF'
ID=arch|Arch:pacman
ID=cachyos|Arch:pacman
ID=custom\nID_LIKE="sibling arch"|Arch:pacman
ID=custom\nID_LIKE=archlike|Unsupported:
ID=ubuntu\nID_LIKE=debian|Ubuntu:apt
ID=debian|Debian:apt
ID=azurelinux\nVERSION_ID="3.0"|AzureLinux:tdnf
ID=azurelinux\nVERSION_ID=2.0|Unsupported:
ID=azurelinux|Unsupported:
ID=custom\nID_LIKE=azurelinux|Unsupported:
ID=custom\nID_LIKE="ubuntu debian"|Ubuntu:apt
ID_LIKE=debian|Debian:apt
NAME=MissingID|Unsupported:
EOF
}

@test "Arch bootstrap uses one full pacman transaction and the pinned mise path" {
  run env BOOTSTRAP_SOURCE_ONLY=1 bash -c '
    source "$1/libexec/bootstrap"
    OS=Arch
    sudo() { printf "%s\n" "$*"; }
    command_exists() { return 1; }
    install_pinned_mise() { printf "mise: %s\n" "$1"; }
    linux_prep
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"pacman -Syu --needed --noconfirm -- base-devel ca-certificates curl gnupg openssl readline libyaml zsh"* ]]
  [[ "$output" == *"mise: $HOME/.local/bin/mise"* ]]
}

@test "Arch work install uses official gh and az, never enters APT or WSL setup" {
  run env INSTALL_SOURCE_ONLY=1 bash -c '
    source "$1/bin/dot-install"
    OS=Arch PROFILE=work
    sudo() { printf "%s\n" "$*"; }
    install_apt_packages() { return 42; }
    ensure_wsl_ssh_closed() { return 42; }
    install_arch_aur_package() { printf "AUR: %s\n" "$1"; }
    install_platform_packages
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Skipping APT repositories, preferences, package audit, and WSL provisioning"* ]]
  [[ "$output" == *"pacman -Syu --needed --noconfirm --"*" azure-cli "*" github-cli "* ]]
  [[ "$output" == *" gnome-keyring "*" python-gobject "* ]]
  [[ "$output" == *"AUR: visual-studio-code-bin"* ]]
}

@test "Arch desktop profiles install 1Password and Claude Desktop, and survive a failed build" {
  local profile
  for profile in personal work server worker; do
    run env INSTALL_SOURCE_ONLY=1 bash -c '
      source "$1/bin/dot-install"
      OS=Arch PROFILE=$2
      sudo() { :; }
      install_arch_aur_package() { printf "AUR: %s\n" "$1"; [[ "$1" != 1password ]]; }
      install_platform_packages
    ' _ "$REPO_ROOT" "$profile"
    [ "$status" -eq 0 ]
    if [[ "$profile" == personal || "$profile" == work ]]; then
      [[ "$output" == *"AUR: 1password"*"Could not install 1password"*"AUR: claude-desktop"* ]]
    else
      [[ "$output" != *"AUR:"* ]]
    fi
  done
}

@test "Arch desktop profiles start Tailscale but never sign in or undo a mask" {
  local profile state
  for profile in personal work; do
    grep -Fxq tailscale "$REPO_ROOT/profiles/packages/${profile}_pacman"
  done
  run grep -Fx tailscale "$REPO_ROOT/platforms/linux/packages/base_pacman"
  [ "$status" -ne 0 ]
  sed -n '/^    Arch)/,/;;/p' "$REPO_ROOT/bin/dot-install" | grep -q 'run_phase optional tailscale setup_tailscale'

  # The last case is what a failed first start leaves behind.
  local commands="$TEST_ROOT/commands"
  for state in "disabled inactive" " inactive" "enabled active" "masked inactive" "enabled failed"; do
    : >"$commands"
    run env INSTALL_SOURCE_ONLY=1 COMMANDS="$commands" ENABLED="${state% *}" ACTIVE="${state#* }" bash -c '
      source "$1/bin/dot-install"
      systemctl() {
        if [[ "$1" == is-active ]]; then [[ "$ACTIVE" == active ]]; else echo "$ENABLED"; [[ "$ENABLED" == enabled ]]; fi
      }
      sudo() { printf "%s\n" "$*" >>"$COMMANDS"; }
      tailscale() { printf "tailscale %s\n" "$*" >>"$COMMANDS"; }
      setup_tailscale
    ' _ "$REPO_ROOT"
    [ "$status" -eq 0 ]
    if [[ "$state" == "enabled active" || "$state" == masked* ]]; then
      [ ! -s "$commands" ]
    else
      # Exactly this command: signing in is only ever suggested.
      [ "$(cat "$commands")" = "systemctl enable --now tailscaled.service" ]
      [[ "$output" == *"sudo tailscale up"* ]]
    fi
  done

  # A service that will not start is reported as a failed step.
  run env INSTALL_SOURCE_ONLY=1 bash -c '
    source "$1/bin/dot-install"
    systemctl() { return 1; }
    sudo() { return 1; }
    setup_tailscale
  ' _ "$REPO_ROOT"
  [ "$status" -ne 0 ]
  [[ "$output" != *"Tailscale is running"* ]]
}

@test "Arch work setup adds the user to the Docker group" {
  run env WORK_INSTALL_SOURCE_ONLY=1 bash -c '
    source "$1/work/install.sh"
    detect_os() { OS=Arch; }
    command_exists() { [[ "$1" == docker ]]; }
    sudo() { printf "%s\n" "$*"; }
    setup_kubectl_plugins() { :; }
    setup_intune() { :; }
    USER=arch-test
    work_main
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [ "$output" = 'usermod -aG docker arch-test' ]
}

@test "AUR helper handles new and installed packages only as non-root" {
  local helper_dir="$TEST_ROOT/helpers"
  mkdir "$helper_dir"
  printf '#!/bin/bash\nprintf "helper: %%s\\n" "$*"\n' >"$helper_dir/paru"
  chmod +x "$helper_dir/paru"

  local path installed
  for path in /nonexistent "$helper_dir"; do
    for installed in yes no; do
      run bash -c '
        source "$1/libexec/log-helper"
        source "$1/libexec/lib/linux-packages.sh"
        PATH="$2"
        installed="$3"
        pacman() { [[ "$1" == -Q && "$installed" == yes ]]; }
        sudo() { return 42; }
        install_arch_aur_package visual-studio-code-bin
      ' _ "$REPO_ROOT" "$path" "$installed"
      [ "$status" -eq 0 ]
      if [[ "$path" == "$helper_dir" && "$EUID" != 0 ]]; then
        [ "$output" = 'helper: -S --needed --noconfirm -- visual-studio-code-bin' ]
      elif [[ "$installed" == yes ]]; then
        [ -z "$output" ]
      else
        [ "${#lines[@]}" -eq 1 ]
        [[ "$output" == *"Skipping visual-studio-code-bin (AUR)"*"paru -S visual-studio-code-bin"* ]]
      fi
    done
  done
}
