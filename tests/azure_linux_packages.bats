#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
}

@test "Azure Linux bootstrap installs prerequisites with tdnf and mise via its pin" {
  run env BOOTSTRAP_SOURCE_ONLY=1 bash -c '
    source "$1/libexec/bootstrap"
    OS=AzureLinux
    sudo() { printf "%s\n" "$*"; }
    command_exists() { return 1; }
    install_pinned_mise() { printf "mise: %s\n" "$1"; }
    linux_prep
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"tdnf install -y ca-certificates curl gawk gzip tar zsh"* ]]
  [[ "$output" == *"mise: $HOME/.local/bin/mise"* ]]
  [[ "$output" != *apt-get* && "$output" != *pacman* ]]
}

@test "Azure Linux profiles use their tdnf manifests without APT or AUR" {
  local profile
  for profile in server worker personal work; do
    run env INSTALL_SOURCE_ONLY=1 bash -c '
      source "$1/bin/dot-install"
      OS=AzureLinux PROFILE="$2"
      sudo() { printf "sudo %s\n" "$*"; }
      install_apt_packages() { return 42; }
      install_arch_packages() { return 42; }
      install_platform_packages
    ' _ "$REPO_ROOT" "$profile"
    [ "$status" -eq 0 ]
    [[ "$output" == *"sudo tdnf install -y "*" gh "*" gnupg2 "*" shadow-utils "* ]]
    [[ "$output" == *"Skipping bats, pass, ripgrep, ShellCheck, and shfmt"* ]]
    case "$profile" in
      work) [[ "$output" == *" azure-cli "*" kubectl "*"Skipping asciinema, VS Code, and FFmpeg"* ]] ;;
      personal) [[ "$output" == *" fuse "*" words "*"Skipping Flatpak"* ]] ;;
      *) [[ "$output" != *" azure-cli "* && "$output" != *"Skipping Flatpak"* ]] ;;
    esac
  done
}

@test "Azure Linux package failures propagate to the required install phase" {
  run env INSTALL_SOURCE_ONLY=1 bash -c '
    source "$1/bin/dot-install"
    OS=AzureLinux PROFILE=server
    sudo() { return 42; }
    install_platform_packages
  ' _ "$REPO_ROOT"
  [ "$status" -eq 42 ]
  [[ "$output" != *"Skipping bats"* ]]
}
