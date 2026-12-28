#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
  export CALLS="$TEST_ROOT/calls" LINK="$HOME/.local/state/intune/registration.toml"
  export TARGET="$HOME/.config/intune/registration.toml"
  : >"$CALLS"
  printf 'work\n' >"$HOME/.dotfiles-profile"
  unset WSL_DISTRO_NAME
  export WSL_RUN_DIR="$TEST_ROOT/no-wsl"
  # INSTALLED: packages pacman -Q reports. DOWN: a pattern of failing calls.
  export INSTALLED="gnome-keyring libsecret microsoft-edge-stable-bin microsoft-identity-broker-bin intune-portal-bin" DOWN=none LOAD_STATE=loaded
  export LAST_CHECK_IN='Mon 2026-12-28 11:20:16 EST'
  export BUS_NAMES='org.freedesktop.secrets 1739 ksecretd'
}

run_work() {
  run env WORK_INSTALL_SOURCE_ONLY=1 USER=tester bash -c '
    source "$1/work/install.sh"
    os=$2
    detect_os() { OS=$os; }
    command_exists() { return 1; }
    setup_kubectl_plugins() { printf "kubectl plugins\n" >>"$CALLS"; }
    install_arch_aur_package() { printf "package %s\n" "$1" >>"$CALLS"; }
    pacman() { [[ "$1" == -Q && " $INSTALLED " == *" ${!#} "* ]]; }
    sudo() { "$@"; }
    systemctl() {
      printf "systemctl %s\n" "$*" >>"$CALLS"
      if [[ "$*" == "--user show"* ]]; then printf "%s\n" "$LAST_CHECK_IN"; elif [[ "$1" == show ]]; then printf "%s\n" "$LOAD_STATE"; elif [[ "$*" == "--user is-failed"* ]]; then [[ "$DOWN" == check-in ]]; elif [[ "$1" == is-failed ]]; then [[ "$DOWN" == device-broker ]]; else [[ "$*" != *$DOWN* ]]; fi
    }
    busctl() { [[ "$*" == *--acquired* ]] && printf "%s\n" "$BUS_NAMES"; }
    work_main
  ' _ "$REPO_ROOT" "$1"
}

@test "Arch work setup installs Intune and enables only its socket and timer" {
  run_work Arch
  [ "$status" -eq 0 ]
  [ "$(grep -v " is-" "$CALLS" | grep -vE "user (is-|show)")" = "package gnome-keyring
package libsecret
package microsoft-edge-stable-bin
package microsoft-identity-broker-bin
package intune-portal-bin
systemctl daemon-reload
systemctl enable --now intune-daemon.socket
systemctl --user daemon-reload
systemctl --user enable --now intune-agent.timer
kubectl plugins" ]
  [ "$(readlink "$LINK")" = "$TARGET" ]
  [[ "$output" == *"A Secret Service provider is available"* ]]
  [[ "$output" == *"restart, open Microsoft Intune Portal"* ]]
}

@test "other platforms never touch Intune" {
  local os
  for os in Ubuntu Debian WSL AzureLinux macOS; do
    : >"$CALLS"
    run_work "$os"
    [ "$status" -eq 0 ]
    [ "$(cat "$CALLS")" = "kubectl plugins" ]
    [ ! -L "$LINK" ]
  done
}

@test "only the work profile gets Intune, even when work setup is run directly" {
  local profile
  for profile in personal server worker ""; do
    : >"$CALLS"
    printf '%s\n' "$profile" >"$HOME/.dotfiles-profile"
    run_work Arch
    [ "$status" -eq 0 ]
    [ "$(cat "$CALLS")" = "kubectl plugins" ]
  done
  rm "$HOME/.dotfiles-profile"
  : >"$CALLS"
  run_work Arch
  [ "$(cat "$CALLS")" = "kubectl plugins" ]
}

@test "Arch inside WSL never gets Intune" {
  # The real detection, on an Arch os-release with a WSL kernel.
  printf 'ID=arch\n' >"$TEST_ROOT/os-release"
  run env OS_RELEASE_FILE="$TEST_ROOT/os-release" bash -c '
    source "$1/libexec/common.sh"
    uname() { echo Linux; }
    grep() { command grep "${@:1:$#-1}" <<<"Linux version 6.6.87.2-microsoft-standard-WSL2"; }
    detect_os; echo "$OS"' _ "$REPO_ROOT"
  [ "$output" = WSL ]
  run_work "$output"
  [ "$(cat "$CALLS")" = "kubectl plugins" ]

  # A custom kernel that hides it: WSL still sets a variable and a directory.
  : >"$CALLS"
  export WSL_DISTRO_NAME=Arch
  run_work Arch
  [ "$(cat "$CALLS")" = "kubectl plugins" ]
  unset WSL_DISTRO_NAME
  : >"$CALLS"
  mkdir "$WSL_RUN_DIR"
  run_work Arch
  [ "$(cat "$CALLS")" = "kubectl plugins" ]
}

@test "a missing Intune package skips the services and the rest of work setup continues" {
  INSTALLED="gnome-keyring libsecret microsoft-edge-stable-bin"
  run_work Arch
  [ "$status" -eq 0 ]
  [[ "$output" == *"Skipping Intune setup: microsoft-identity-broker-bin is not installed"* ]]
  ! grep -q systemctl "$CALLS"
  grep -qx 'kubectl plugins' "$CALLS"
  [ ! -L "$LINK" ]
}

@test "no user session warns about the timer without failing" {
  DOWN=--user
  run_work Arch
  [ "$status" -eq 0 ]
  [[ "$output" == *"Could not start intune-agent.timer"* ]]
  [[ "$output" == *"make intune-check"* ]]
}

@test "a failed background check-in is reported although its timer is active" {
  DOWN=check-in
  run_work Arch
  [ "$status" -eq 0 ]
  [[ "$output" == *"intune-agent.timer is active"* ]]
  [[ "$output" == *"The last background Intune check-in failed"* ]]
  [[ "$output" == *"a check failed"* ]]
  DOWN=none
  run_work Arch
  [[ "$output" == *"The last background Intune check-in didn't fail"* ]]
  [[ "$output" != *"a check failed"* ]]
  # After a restart systemd no longer knows, so no result is claimed.
  LAST_CHECK_IN=
  run_work Arch
  [[ "$output" == *"Unknown: no background Intune check-in has finished"* ]]
  [[ "$output" != *"didn't fail"* ]]
  [[ "$output" != *"a check failed"* ]]
}

@test "a failed identity broker is reported" {
  DOWN=device-broker
  run_work Arch
  [ "$status" -eq 0 ]
  [[ "$output" == *"microsoft-identity-device-broker.service failed"* ]]
  [[ "$output" == *"make intune-check"* ]]
}

@test "a missing identity broker is reported, and an idle one is normal" {
  # Neither is active nor failed; only the load state tells them apart.
  DOWN=broker.service
  run_work Arch
  [ "$status" -eq 0 ]
  [[ "$output" == *"broker.service is idle"* ]]
  [[ "$output" != *"a check failed"* ]]
  LOAD_STATE=not-found
  run_work Arch
  [ "$status" -eq 0 ]
  [[ "$output" == *"broker.service is missing"* ]]
  [[ "$output" == *"a check failed"* ]]
}

@test "a missing Secret Service is reported and no provider is started" {
  BUS_NAMES=$'org.kde.KWin 1 kwin\norg.freedesktop.secrets.helper 2 other'
  run_work Arch
  [ "$status" -eq 0 ]
  [[ "$output" == *"No Secret Service provider"* ]]
  ! grep -i systemctl "$CALLS" | grep -qi keyring
}

@test "the registration link survives reruns and never replaces what is there" {
  mkdir -p "${LINK%/*}"
  ln -s "$TARGET" "$LINK"
  run_work Arch
  [ "$(readlink "$LINK")" = "$TARGET" ]
  [[ "$output" != *"missing file"* ]]

  # A link to a file that exists.
  printf 'mine\n' >"$TEST_ROOT/other.toml"
  ln -sfn "$TEST_ROOT/other.toml" "$LINK"
  run_work Arch
  [ "$(readlink "$LINK")" = "$TEST_ROOT/other.toml" ]

  # A dangling link to somewhere else.
  ln -sfn "$TEST_ROOT/gone.toml" "$LINK"
  run_work Arch
  [ "$status" -eq 0 ]
  [ "$(readlink "$LINK")" = "$TEST_ROOT/gone.toml" ]
  [[ "$output" == *"points to a missing file"* ]]

  # A real file.
  rm "$LINK"
  printf 'real\n' >"$LINK"
  run_work Arch
  [ ! -L "$LINK" ]
  [ "$(cat "$LINK")" = real ]
}
