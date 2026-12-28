#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
  unset XDG_CURRENT_DESKTOP
  export CALLS="$TEST_ROOT/calls"
}

# Args: owner of the password service, desktop in this shell, desktop in the
# user manager, state of the GNOME Keyring socket.
run_keep_kwallet() {
  : >"$CALLS"
  run env INSTALL_SOURCE_ONLY=1 OWNER="$1" XDG_CURRENT_DESKTOP="$2" SESSION="$3" SOCKET="${4:-enabled}" bash -c '
    source "$1/bin/dot-install"
    systemctl() {
      case "$2" in
        show-environment) printf "LANG=C\nXDG_CURRENT_DESKTOP=%s\n" "$SESSION" ;;
        is-enabled) echo "$SOCKET"; [[ "$SOCKET" == enabled ]] ;;
        *) printf "systemctl %s\n" "$*" >>"$CALLS" ;;
      esac
    }
    busctl() {
      [[ "$OWNER" != no-bus ]] || return 1
      printf "org.freedesktop.secrets.other 1 decoy\norg.freedesktop.secrets 2 %s\n" "$OWNER"
    }
    sudo() { printf "sudo %s\n" "$*" >>"$CALLS"; }
    keep_kwallet
  ' _ "$REPO_ROOT"
}

MASK='systemctl --user mask gnome-keyring-daemon.socket gnome-keyring-daemon.service'

@test "on Plasma, GNOME Keyring is masked while KWallet handles passwords" {
  run_keep_kwallet ksecretd KDE ""
  [ "$status" -eq 0 ]
  [ "$(cat "$CALLS")" = "$MASK" ]
  # Over SSH only the user manager knows the desktop.
  run_keep_kwallet kwalletd6 "" KDE
  [ "$(cat "$CALLS")" = "$MASK" ]
}

@test "a GNOME Keyring that already handles passwords is reported, not stopped" {
  run_keep_kwallet gnome-keyring-d KDE ""
  [ "$status" -eq 0 ]
  [ ! -s "$CALLS" ]
  [[ "$output" == *"systemctl --user mask --now gnome-keyring-daemon.socket gnome-keyring-daemon.service"* ]]
}

@test "other desktops, other providers and a finished mask are left alone" {
  run_keep_kwallet ksecretd GNOME KDE
  [ "$status" -eq 0 ]
  [ ! -s "$CALLS" ]
  run_keep_kwallet ksecretd "" ""
  [ "$status" -eq 0 ]
  [ ! -s "$CALLS" ]
  run_keep_kwallet keepassxc KDE ""
  [ "$status" -eq 0 ]
  [ ! -s "$CALLS" ]
  [ -z "$output" ]
  run_keep_kwallet ksecretd KDE "" masked
  [ "$status" -eq 0 ]
  [ ! -s "$CALLS" ]
}

@test "an unreadable session bus is reported as a failed step" {
  run_keep_kwallet no-bus KDE ""
  [ "$status" -ne 0 ]
  [ ! -s "$CALLS" ]
}

@test "only Arch personal and work installs look after KWallet" {
  [ "$(grep -c 'run_phase optional kwallet keep_kwallet' "$REPO_ROOT/bin/dot-install")" -eq 1 ]
  sed -n '/^    Arch)/,/;;/p' "$REPO_ROOT/bin/dot-install" | grep -q 'run_phase optional kwallet keep_kwallet'
}
