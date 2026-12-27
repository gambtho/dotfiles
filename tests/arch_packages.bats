#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
  export OS_RELEASE_FILE="$TEST_ROOT/os-release"
  uname() { printf 'Linux\n'; }
  export -f uname
}

@test "os-release selects Arch and APT families by ID or whole ID_LIKE tokens" {
  local release expected
  while IFS='|' read -r release expected; do
    printf '%b\n' "$release" >"$OS_RELEASE_FILE"
    run bash -eu -c '
      source "$1/libexec/common.sh"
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
  [[ "$output" == *"pacman -Syu --needed --noconfirm -- base-devel ca-certificates curl gnupg openssl readline zlib libyaml zsh"* ]]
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
  [[ "$output" == *"AUR: visual-studio-code-bin"* ]]
}

@test "AUR package uses an existing helper only as non-root, or prints one skip" {
  local helper_dir="$TEST_ROOT/helpers"
  mkdir "$helper_dir"
  printf '#!/bin/bash\nprintf "helper: %%s\\n" "$*"\n' >"$helper_dir/paru"
  chmod +x "$helper_dir/paru"

  local path
  for path in /nonexistent "$helper_dir"; do
    run bash -c '
      source "$1/libexec/log-helper"
      source "$1/libexec/lib/linux-packages.sh"
      pacman() { return 1; }
      sudo() { return 42; }
      PATH="$2"
      install_arch_aur_package visual-studio-code-bin
    ' _ "$REPO_ROOT" "$path"
    [ "$status" -eq 0 ]
    [ "${#lines[@]}" -eq 1 ]
    if [[ "$path" == /nonexistent || "$EUID" == 0 ]]; then
      [[ "$output" == *"Skipping visual-studio-code-bin (AUR)"*"paru -S visual-studio-code-bin"* ]]
    else
      [ "$output" = 'helper: -S --needed --noconfirm -- visual-studio-code-bin' ]
    fi
  done
}
