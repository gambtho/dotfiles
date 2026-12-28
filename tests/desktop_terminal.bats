#!/usr/bin/env bats

load test_helper

# The real script against a fake release, Rex and Plasma config tools.
setup() {
  setup_dotfiles_test
  unset XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME
  FIXTURE="$TEST_ROOT/repo"
  SCRIPT="$FIXTURE/platforms/linux/desktop-terminal.sh"
  APPLICATIONS="$HOME/.local/share/applications"
  export CALLS="$TEST_ROOT/calls" ARTIFACT_ARCH=x86_64 REX_RUNE_SYSTEM_BIN="$TEST_ROOT/no-system-rex-rune"
  mkdir -p "$FIXTURE"/{platforms/linux,libexec/lib,config} "$HOME/.local/bin"
  : >"$CALLS"
  new_plasma_settings first
  cp "$REPO_ROOT/platforms/linux/desktop-terminal.sh" "$SCRIPT"
  cp "$REPO_ROOT/libexec/log-helper" "$FIXTURE/libexec/"
  cp "$REPO_ROOT/libexec/lib/artifacts.sh" "$FIXTURE/libexec/lib/"

  cat >"$FIXTURE/libexec/rex" <<'REX'
echo "libexec/rex $*" >>"$CALLS"
cat >"$HOME/.local/bin/rex" <<'BIN'
#!/bin/sh
echo "rex $*" >>"$CALLS"
mkdir -p "$HOME/.config/systemd/user"
touch "$HOME/.config/systemd/user/rex.service" "$HOME/.config/systemd/user/rex.socket"
BIN
chmod +x "$HOME/.local/bin/rex"
REX

  local release="$TEST_ROOT/release/rex-rune-9.9.9-x86_64-linux-gnu"
  mkdir -p "$release"/{bin,scripts}
  printf '#!/bin/sh\necho "rex-rune 9.9.9"\n' >"$release/bin/rex-rune"
  chmod +x "$release/bin/rex-rune"
  cat >"$release/scripts/install-desktop.sh" <<'INSTALL'
echo "install-desktop ${1}" >>"$CALLS"
mkdir -p "$HOME/.local/share/applications"
cp "$2" "$XDG_BIN_HOME/rex-rune"
touch "$HOME/.local/share/applications/dev.shuv.rex-rune.desktop"
INSTALL
  export PAYLOAD="$TEST_ROOT/rex-rune.tar.gz"
  tar -czf "$PAYLOAD" -C "$TEST_ROOT/release" .
  source "$REPO_ROOT/libexec/lib/artifacts.sh"
  pin "$(sha256_file "$PAYLOAD")"

  stub_command curl '
    echo curl >>"$CALLS"
    while (($#)); do
      if [[ "$1" == --output ]]; then cp "$PAYLOAD" "$2"; exit; fi
      shift
    done
    exit 1'
  stub_command systemctl '
    [[ "${NO_USER_SESSION:-0}" == 0 ]] || exit 1
    [[ "$2" != is-active || "${REX_OFF:-0}" == 0 ]]'
  stub_command ghostty 'exit 0'
  # One file per key, named by its config file, groups and key.
  stub_command kreadconfig6 '
    name=""
    for word in "$@"; do [[ "$word" == --* ]] || name="$name.$word"; done
    cat "$KDE/$name" 2>/dev/null || true'
  stub_command kwriteconfig6 '
    name=""
    for word in "${@:1:$#-1}"; do [[ "$word" == --* ]] || name="$name.$word"; done
    [[ "$name" != *"${FAIL_KEY:-no such key}" ]] || exit 1
    printf %s "${@: -1}" >"$KDE/$name"'
}

new_plasma_settings() {
  export KDE="$TEST_ROOT/kde-$1" XDG_STATE_HOME="$TEST_ROOT/state-$1"
  mkdir -p "$KDE"
}

pin() {
  printf '%s\n' REX_RUNE_VERSION=v9.9.9 REX_RUNE_RELEASE_BASE=https://example.test \
    "REX_RUNE_LINUX_X86_64_SHA256=$1" REX_RUNE_LINUX_AARCH64_SHA256=none >"$FIXTURE/config/versions.env"
}

TERMINAL=.kdeglobals.General.TerminalService
SHORTCUT=.kglobalshortcutsrc.services.org.kde.konsole.desktop._launch

@test "a new desktop gets Rex, Rex Rune and Ghostty as the default terminal" {
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -Fxq 'libexec/rex install' "$CALLS"
  # --user: no lingering, so nothing keeps running after sign-out.
  grep -Fxq 'rex --autostart=false server install --user' "$CALLS"
  [ "$("$HOME/.local/bin/rex-rune" --version)" = 'rex-rune 9.9.9' ]
  # --copy without a receipt is what keeps Rex Rune from updating past the pin.
  grep -Fxq 'install-desktop --copy' "$CALLS"
  [ "$(cat "$KDE/$TERMINAL")" = com.mitchellh.ghostty.desktop ]
  [ "$(cat "$KDE/.kdeglobals.General.TerminalApplication")" = 'ghostty --gtk-single-instance=true' ]
  [ "$(cat "$KDE/$SHORTCUT")" = none ]
}

@test "a rerun downloads nothing and keeps a terminal chosen since" {
  bash "$SCRIPT"
  : >"$CALLS"
  printf org.kde.konsole.desktop >"$KDE/$TERMINAL"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(cat "$CALLS")" = 'libexec/rex install' ]
  [ "$(cat "$KDE/$TERMINAL")" = org.kde.konsole.desktop ]
}

@test "another default terminal and a changed Konsole shortcut are kept" {
  printf Alacritty.desktop >"$KDE/$TERMINAL"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(cat "$KDE/$TERMINAL")" = Alacritty.desktop ]
  [ ! -e "$KDE/$SHORTCUT" ]

  new_plasma_settings second
  printf Meta+T >"$KDE/$SHORTCUT"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(cat "$KDE/$TERMINAL")" = com.mitchellh.ghostty.desktop ]
  [ "$(cat "$KDE/$SHORTCUT")" = Meta+T ]
}

@test "a tampered Rex Rune download is not installed and fails the step" {
  pin 0000000000000000000000000000000000000000000000000000000000000000
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"checksum mismatch"* ]]
  [ ! -e "$HOME/.local/bin/rex-rune" ]
  run grep install-desktop "$CALLS"
  [ "$status" -ne 0 ]
  # The other parts still finished.
  [ "$(cat "$KDE/$TERMINAL")" = com.mitchellh.ghostty.desktop ]
}

@test "an older Rex Rune is replaced and a pacman one is left alone" {
  printf '#!/bin/sh\necho "rex-rune 9.9.8"\n' >"$HOME/.local/bin/rex-rune"
  chmod +x "$HOME/.local/bin/rex-rune"
  mkdir -p "$APPLICATIONS"
  touch "$APPLICATIONS/dev.shuv.rex-rune.desktop"
  run env REX_RUNE_SYSTEM_BIN=/bin/sh bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$("$HOME/.local/bin/rex-rune" --version)" = 'rex-rune 9.9.8' ]
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$("$HOME/.local/bin/rex-rune" --version)" = 'rex-rune 9.9.9' ]
}

@test "without a user session the Rex service is left for later" {
  run env NO_USER_SESSION=1 bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"run dot-install again"* ]]
  run grep 'server install' "$CALLS"
  [ "$status" -ne 0 ]
}

@test "a Rex server that is off is reported, not turned back on" {
  bash "$SCRIPT"
  : >"$CALLS"
  run env REX_OFF=1 bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"systemctl --user enable --now rex.socket"* ]]
  [ "$(cat "$CALLS")" = 'libexec/rex install' ]
  run bash "$SCRIPT"
  [[ "$output" != *"Rex server is off"* ]]
}

@test "an upstream receipt is removed even when the pinned Rex Rune is there" {
  local receipt="$HOME/.local/share/rex-rune/install.json"
  bash "$SCRIPT"
  mkdir -p "${receipt%/*}"
  touch "$receipt"
  # A pacman install owns its own updates, so nothing is touched.
  run env REX_RUNE_SYSTEM_BIN=/bin/sh bash "$SCRIPT"
  [ -e "$receipt" ]
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -e "$receipt" ]
}

@test "a failed Plasma write is finished by the next run" {
  local key
  for key in _launch TerminalApplication TerminalService; do
    new_plasma_settings "$key"
    run env FAIL_KEY="$key" bash "$SCRIPT"
    [ "$status" -eq 1 ]
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(cat "$KDE/$TERMINAL")" = com.mitchellh.ghostty.desktop ]
    [ "$(cat "$KDE/$SHORTCUT")" = none ]
  done
}

@test "only Arch personal and work machines set up desktop terminals" {
  grep -Fxq ghostty "$REPO_ROOT/profiles/packages/personal_pacman"
  grep -Fxq ghostty "$REPO_ROOT/profiles/packages/work_pacman"
  [ "$(grep -c 'run_phase optional desktop-terminal' "$REPO_ROOT/bin/dot-install")" -eq 1 ]
  sed -n '/^    Arch)/,/;;/p' "$REPO_ROOT/bin/dot-install" | grep -q 'run_phase optional desktop-terminal'
  run grep -Fx ghostty "$REPO_ROOT/platforms/linux/packages/base_pacman"
  [ "$status" -ne 0 ]
}
