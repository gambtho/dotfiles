#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
  unset XDG_CURRENT_DESKTOP
  unset XDG_DATA_HOME
  export CALLS="$TEST_ROOT/calls"
  FILE="$HOME/.local/share/dbus-1/services/org.freedesktop.secrets.service"
  # The file that kept GNOME Keyring from starting on a real Plasma machine.
  printf '[D-BUS Service]\nName=org.freedesktop.secrets\nExec=/usr/bin/false\n' >"$BATS_TEST_TMPDIR/expected"
}

no_file() { [[ ! -e "$FILE" && ! -L "$FILE" ]]; }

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
        *) printf "systemctl %s\n" "$*" >>"$CALLS"; [[ "${MASK_FAILS:-}" != yes ]] ;;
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
  cmp "$BATS_TEST_TMPDIR/expected" "$FILE"
  rm "$FILE"
  # Over SSH only the user manager knows the desktop.
  run_keep_kwallet kwalletd6 "" KDE
  [ "$(cat "$CALLS")" = "$MASK" ]
  cmp "$BATS_TEST_TMPDIR/expected" "$FILE"
}

@test "a machine masked earlier still gets the D-Bus file, once and quietly" {
  run_keep_kwallet ksecretd KDE "" masked
  [ "$status" -eq 0 ]
  [ ! -s "$CALLS" ]
  cmp "$BATS_TEST_TMPDIR/expected" "$FILE"
  chmod a-w "$FILE"
  run_keep_kwallet ksecretd KDE "" masked
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "a masked GNOME Keyring that D-Bus started is blocked and needs a restart" {
  run_keep_kwallet gnome-keyring-d KDE "" masked
  [ "$status" -eq 0 ]
  [ ! -s "$CALLS" ]
  cmp "$BATS_TEST_TMPDIR/expected" "$FILE"
  [[ "$output" == *"Restart the computer"* ]]
}

@test "a D-Bus file someone else put there is left alone and named" {
  mkdir -p "${FILE%/*}"
  printf '[D-BUS Service]\nName=org.freedesktop.secrets\nExec=/usr/bin/keepassxc\n' >"$FILE"
  cp "$FILE" "$TEST_ROOT/theirs"
  run_keep_kwallet ksecretd KDE ""
  [ "$status" -eq 0 ]
  cmp "$TEST_ROOT/theirs" "$FILE"
  [[ "$output" == *"$FILE"* ]]
  # A broken link must not be written through.
  ln -sfn "$TEST_ROOT/missing" "$FILE"
  run_keep_kwallet ksecretd KDE ""
  [ "$status" -eq 0 ]
  [ -L "$FILE" ]
  [ ! -e "$TEST_ROOT/missing" ]
  [[ "$output" == *"$FILE"* ]]
}

@test "the D-Bus file follows XDG_DATA_HOME, and failures are reported" {
  export XDG_DATA_HOME="$TEST_ROOT/data home"
  run_keep_kwallet ksecretd KDE ""
  [ "$status" -eq 0 ]
  cmp "$BATS_TEST_TMPDIR/expected" "$XDG_DATA_HOME/dbus-1/services/org.freedesktop.secrets.service"
  no_file
  : >"$TEST_ROOT/not-a-folder"
  XDG_DATA_HOME="$TEST_ROOT/not-a-folder" run_keep_kwallet ksecretd KDE "" masked
  [ "$status" -ne 0 ]
  unset XDG_DATA_HOME
  # A failed mask is reported too, and doesn't stop the file.
  MASK_FAILS=yes run_keep_kwallet ksecretd KDE ""
  [ "$status" -ne 0 ]
  cmp "$BATS_TEST_TMPDIR/expected" "$FILE"
}

@test "a GNOME Keyring that already handles passwords is reported, not stopped" {
  run_keep_kwallet gnome-keyring-d KDE ""
  [ "$status" -eq 0 ]
  [ ! -s "$CALLS" ]
  no_file
  [[ "$output" == *"restart the computer: $MASK"* ]]
}

@test "other desktops and other providers are left alone" {
  local socket
  for socket in enabled masked; do
    run_keep_kwallet ksecretd GNOME KDE "$socket"
    [ "$status" -eq 0 ]
    [ ! -s "$CALLS" ]
    run_keep_kwallet ksecretd "" "" "$socket"
    [ "$status" -eq 0 ]
    [ ! -s "$CALLS" ]
    run_keep_kwallet keepassxc KDE "" "$socket"
    [ "$status" -eq 0 ]
    [ ! -s "$CALLS" ]
    [ -z "$output" ]
  done
  no_file
}

@test "an unreadable session bus is reported as a failed step" {
  run_keep_kwallet no-bus KDE ""
  [ "$status" -ne 0 ]
  [ ! -s "$CALLS" ]
  no_file
}

@test "only Arch personal and work installs look after KWallet" {
  [ "$(grep -c 'run_phase optional kwallet keep_kwallet' "$REPO_ROOT/bin/dot-install")" -eq 1 ]
  sed -n '/^    Arch)/,/;;/p' "$REPO_ROOT/bin/dot-install" | grep -q 'run_phase optional kwallet keep_kwallet'
}
