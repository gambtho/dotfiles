#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
  mkdir -p "$HOME" "$TEST_ROOT/fake"
  export OS_RELEASE_FILE="$TEST_ROOT/os-release" CALLS="$TEST_ROOT/calls"
  printf 'ID=arch\n' >"$OS_RELEASE_FILE"
  : >"$CALLS"
  # INSTALLED, BROKEN, MASKED and RUNNING describe the pretend machine.
  export INSTALLED="" FLATPAKS="" USER_FLATPAKS="" REMOTES="" BROKEN="" MASKED="" RUNNING="" UPGRADE=ok
  cat >"$TEST_ROOT/fake/pacman" <<'SCRIPT'
#!/bin/bash
case "$1" in
  -Si) exit 0 ;;
  -Q) [[ " $INSTALLED " == *" $3 "* ]] ;;
  *) exit 99 ;;
esac
SCRIPT
  cat >"$TEST_ROOT/fake/sudo" <<'SCRIPT'
#!/bin/bash
printf '%s\n' "$*" >>"$CALLS"
cat >/dev/null
[[ "$2" != -Syu || "$UPGRADE" == ok ]] || exit 1
[[ "$1" != flatpak || "$2" != "${BROKEN_FLATPAK:-}" ]] || exit 1
[[ -z "$BROKEN" || "${@: -1}" != "$BROKEN" ]]
SCRIPT
  cat >"$TEST_ROOT/fake/flatpak" <<'SCRIPT'
#!/bin/bash
case "$1 $2" in
  "remotes --system") printf '%s\n' $REMOTES ;;
  "info --user") [[ " $USER_FLATPAKS " == *" $3 "* ]] ;;
  info*) [[ " $FLATPAKS $USER_FLATPAKS " == *" $2 "* ]] ;;
  *) exit 99 ;;
esac
SCRIPT
  cat >"$TEST_ROOT/fake/systemctl" <<'SCRIPT'
#!/bin/bash
unit="${@: -1}"
case "$1" in
  is-enabled)
    if [[ " $MASKED " == *" $unit "* ]]; then echo masked; exit 1; fi
    if [[ " $RUNNING " == *" $unit "* ]]; then echo enabled; else echo disabled; exit 1; fi
    ;;
  is-active) [[ " $RUNNING " == *" $unit "* ]] ;;
esac
SCRIPT
  chmod +x "$TEST_ROOT/fake/"*
  uname() { printf 'Linux\n'; }
  export -f uname
  # CI and developers' machines may be WSL; these tests describe Arch itself.
  grep() {
    [[ "${@: -1}" != /proc/version ]] || return 1
    command grep "$@"
  }
  export -f grep
  export PATH="$TEST_ROOT/fake:$PATH"
}

choose() { printf '%s\n' "$@" >"$HOME/.dotfiles-apps"; }

installs() { sed -n 's/^pacman -S --needed --noconfirm -- //p' "$CALLS" | paste -sd' ' -; }

@test "no choice, or only comments, installs nothing and does not upgrade" {
  run bash "$REPO_ROOT/libexec/apps" --install
  [ "$status" -eq 0 ]
  choose '# gaming' ''
  run bash "$REPO_ROOT/libexec/apps" --install
  [ "$status" -eq 0 ]
  [ ! -s "$CALLS" ]
}

@test "chosen groups install after one upgrade, with shared packages once" {
  choose gaming '  eve  # both use umu-launcher' gaming
  run bash "$REPO_ROOT/libexec/apps" --install
  [ "$status" -eq 0 ]
  [ "$(head -1 "$CALLS")" = "pacman -Syu --needed --noconfirm --" ]
  [ "$(installs)" = "fuse2 jre21-openjdk proton-cachyos-slr steam umu-launcher" ]
}

@test "a failed upgrade stops before any app" {
  choose browser
  UPGRADE=failed run bash "$REPO_ROOT/libexec/apps" --install
  [ "$status" -ne 0 ]
  [ -z "$(installs)" ]
}

@test "one failed app and an unknown group do not stop the others" {
  choose ../../etc nonsense gaming
  BROKEN=proton-cachyos-slr run bash "$REPO_ROOT/libexec/apps" --install
  [ "$status" -eq 0 ]
  [ "$(installs)" = "proton-cachyos-slr steam umu-launcher" ]
  [[ "$output" == *"Could not install proton-cachyos-slr"* ]]
  [[ "$output" == *"nonsense"*"browser, chat, documents, eve, gaming, meetings, printing, remote, sync, video"* ]]
}

@test "printing starts its services but leaves masked and running ones alone" {
  choose printing
  run bash "$REPO_ROOT/libexec/apps" --install
  [ "$status" -eq 0 ]
  [ "$(command grep -c '^systemctl enable --now ' "$CALLS")" -eq 2 ]
  : >"$CALLS"
  MASKED=cups.service RUNNING=avahi-daemon.service run bash "$REPO_ROOT/libexec/apps" --install
  [ "$status" -eq 0 ]
  run command grep systemctl "$CALLS"
  [ "$status" -eq 1 ]
}

@test "a Flathub group sets up Flathub, then installs only what is missing" {
  choose remote browser
  run bash "$REPO_ROOT/libexec/apps" --install
  [ "$status" -eq 0 ]
  [ "$(installs)" = "firefox" ]
  [[ "$(command grep '^flatpak ' "$CALLS")" == "flatpak remote-add --system --if-not-exists flathub "*$'\n'"flatpak override --system --nofilesystem=~/.ssh --nofilesystem=xdg-desktop --nofilesystem=xdg-music --nofilesystem=xdg-pictures --nofilesystem=xdg-videos com.nomachine.nxplayer"$'\n'"flatpak install --system --noninteractive flathub com.nomachine.nxplayer" ]]
  : >"$CALLS"
  FLATPAKS=com.nomachine.nxplayer run bash "$REPO_ROOT/libexec/apps" --install
  [ "$status" -eq 0 ]
  command grep -q 'flatpak override' "$CALLS"
  run command grep 'flatpak install' "$CALLS"
  [ "$status" -eq 1 ]
}

@test "NoMachine Player is not installed unless its folder access is limited" {
  choose remote
  BROKEN=com.nomachine.nxplayer run bash "$REPO_ROOT/libexec/apps" --install
  [ "$status" -eq 0 ]
  [[ "$output" == *"Could not limit the folders com.nomachine.nxplayer can open; skipping it."* ]]
  run command grep 'flatpak install' "$CALLS"
  [ "$status" -eq 1 ]
}

@test "an existing Flathub remote is left alone" {
  choose remote
  REMOTES="fedora flathub" run bash "$REPO_ROOT/libexec/apps" --install
  [ "$status" -eq 0 ]
  command grep -q 'flatpak install' "$CALLS"
  run command grep 'remote-add' "$CALLS"
  [ "$status" -eq 1 ]
}

@test "a NoMachine Player copy the block cannot reach is named" {
  choose remote
  USER_FLATPAKS=com.nomachine.nxplayer run bash "$REPO_ROOT/libexec/apps" --install
  [ "$status" -eq 0 ]
  [[ "$output" == *"Your own copy of com.nomachine.nxplayer can still open ~/.ssh"* ]]
  run command grep 'flatpak install' "$CALLS"
  [ "$status" -eq 1 ]
}

@test "a Flathub app or remote that fails only warns" {
  choose remote
  BROKEN_FLATPAK=install run bash "$REPO_ROOT/libexec/apps" --install
  [ "$status" -eq 0 ]
  [[ "$output" == *"Could not install com.nomachine.nxplayer"* ]]
  : >"$CALLS"
  BROKEN=https://dl.flathub.org/repo/flathub.flatpakrepo run bash "$REPO_ROOT/libexec/apps" --install
  [ "$status" -eq 0 ]
  [[ "$output" == *"Could not set up Flathub; skipping: com.nomachine.nxplayer"* ]]
  run command grep 'flatpak install' "$CALLS"
  [ "$status" -eq 1 ]
}

@test "the check reports Flathub apps" {
  choose remote
  run bash "$REPO_ROOT/libexec/apps" --check
  [[ "$output" == *"remote     chosen, missing: com.nomachine.nxplayer"* ]]
  FLATPAKS=com.nomachine.nxplayer run bash "$REPO_ROOT/libexec/apps" --check
  [[ "$output" == *"remote     chosen, installed"* ]]
  [ ! -s "$CALLS" ]
}

@test "the check names missing packages and changes nothing" {
  choose gaming
  INSTALLED="steam umu-launcher" run bash "$REPO_ROOT/libexec/apps" --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"missing: proton-cachyos-slr"$'\n'* ]]
  [ ! -s "$CALLS" ]
}

@test "other systems install no app groups" {
  printf 'ID=ubuntu\n' >"$OS_RELEASE_FILE"
  choose browser
  run bash "$REPO_ROOT/libexec/apps" --install
  [ "$status" -eq 0 ]
  [ ! -s "$CALLS" ]
}

@test "dot-install adds the chosen groups on any profile, only after its upgrade" {
  choose video
  local profile
  for profile in personal server; do
    : >"$CALLS"
    run env INSTALL_SOURCE_ONLY=1 PROFILE="$profile" bash -c '
      source "$1/bin/dot-install"
      OS=Arch
      install_platform_packages
    ' _ "$REPO_ROOT"
    [ "$status" -eq 0 ]
    [[ "$(head -1 "$CALLS")" == "pacman -Syu "* ]]
    [[ " $(installs) " == *" obs-studio "* ]]
  done
  : >"$CALLS"
  run env UPGRADE=failed INSTALL_SOURCE_ONLY=1 PROFILE=personal bash -c '
    source "$1/bin/dot-install"
    OS=Arch
    install_platform_packages
  ' _ "$REPO_ROOT"
  [ "$status" -ne 0 ]
  [ -z "$(installs)" ]
}
