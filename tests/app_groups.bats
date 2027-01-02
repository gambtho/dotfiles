#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
  mkdir -p "$HOME" "$TEST_ROOT/fake"
  export OS_RELEASE_FILE="$TEST_ROOT/os-release" CALLS="$TEST_ROOT/calls"
  printf 'ID=arch\n' >"$OS_RELEASE_FILE"
  : >"$CALLS"
  unset XDG_CURRENT_DESKTOP WAYLAND_DISPLAY DISPLAY SSH_CONNECTION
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
[[ -z "$BROKEN" || "${@: -1}" != "$BROKEN" ]] || exit 1
if [[ "$*" == 'pacman -S --needed --noconfirm -- firefox' ]]; then
  printf '#!/bin/sh\n' >"$STUB_BIN/firefox"
  chmod +x "$STUB_BIN/firefox"
fi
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

setup_browser_desktop() {
  export XDG_CURRENT_DESKTOP=KDE XDG_CONFIG_HOME="$HOME/browser config"
  MIMEAPPS="$XDG_CONFIG_HOME/mimeapps.list"
  cat >"$STUB_BIN/xdg-mime" <<'SCRIPT'
#!/bin/bash
printf 'xdg-mime %s\n' "$*" >>"$CALLS"
[[ "$1 $2" == 'default firefox.desktop' ]] || exit 99
[[ "${MIME_WRITE:-}" != fail ]] || exit 1
[[ "${MIME_WRITE:-}" != ignored ]] || exit 0
file="$XDG_CONFIG_HOME/mimeapps.list"
mkdir -p "$XDG_CONFIG_HOME"
[[ -f "$file" ]] || printf '[Default Applications]\n' >"$file"
app="$2"
shift 2
for scheme in "$@"; do
  awk -v entry="$scheme=$app" '1; $0 == "[Default Applications]" { print entry }' "$file" >"$file.new"
  mv "$file.new" "$file"
done
SCRIPT
  chmod +x "$STUB_BIN/xdg-mime"
}

choose_browser() {
  choose browser
  setup_browser_desktop
}

@test "both install paths set web defaults for an existing Firefox without an app-group selection" {
  setup_browser_desktop
  stub_command firefox 'exit 0'

  run bash "$REPO_ROOT/libexec/apps" --check
  [ "$status" -eq 0 ]
  [ ! -s "$CALLS" ]
  assert_file_absent "$MIMEAPPS"

  run bash "$REPO_ROOT/libexec/apps" --install
  [ "$status" -eq 0 ]
  [ "$(<"$CALLS")" = 'xdg-mime default firefox.desktop x-scheme-handler/http x-scheme-handler/https' ]
  command grep -qxF 'x-scheme-handler/http=firefox.desktop' "$MIMEAPPS"
  command grep -qxF 'x-scheme-handler/https=firefox.desktop' "$MIMEAPPS"

  local profile
  for profile in personal work; do
    rm "$MIMEAPPS"
    : >"$CALLS"
    run env INSTALL_SOURCE_ONLY=1 PROFILE="$profile" bash -c '
      source "$1/bin/dot-install"
      OS=Arch
      install_platform_packages
    ' _ "$REPO_ROOT"
    [ "$status" -eq 0 ]
    command grep -qxF 'pacman -S --needed --noconfirm -- chatgpt-desktop' "$CALLS"
    [ "$(tail -n 1 "$CALLS")" = 'xdg-mime default firefox.desktop x-scheme-handler/http x-scheme-handler/https' ]
    command grep -qxF 'x-scheme-handler/http=firefox.desktop' "$MIMEAPPS"
    command grep -qxF 'x-scheme-handler/https=firefox.desktop' "$MIMEAPPS"
  done
}

@test "the browser group sets both missing defaults after Firefox installs and leaves them on a second run" {
  choose_browser
  run bash "$REPO_ROOT/libexec/apps" --install
  [ "$status" -eq 0 ]
  [[ "$(tail -n 2 "$CALLS")" == 'pacman -S --needed --noconfirm -- firefox'$'\n''xdg-mime default firefox.desktop x-scheme-handler/http x-scheme-handler/https' ]]
  command grep -qxF 'x-scheme-handler/http=firefox.desktop' "$MIMEAPPS"
  command grep -qxF 'x-scheme-handler/https=firefox.desktop' "$MIMEAPPS"

  cp "$MIMEAPPS" "$TEST_ROOT/before"
  : >"$CALLS"
  INSTALLED=firefox run bash "$REPO_ROOT/libexec/apps" --install
  [ "$status" -eq 0 ]
  [[ "$(<"$CALLS")" != *'xdg-mime '* ]]
  cmp "$TEST_ROOT/before" "$MIMEAPPS"
}

@test "the browser group leaves existing web defaults untouched" {
  choose_browser
  mkdir -p "$XDG_CONFIG_HOME"
  printf '[Default Applications]\nx-scheme-handler/http=chromium.desktop;\nx-scheme-handler/https=chromium.desktop;\n' >"$MIMEAPPS"
  cp "$MIMEAPPS" "$TEST_ROOT/before"
  run bash "$REPO_ROOT/libexec/apps" --install
  [ "$status" -eq 0 ]
  [[ "$(<"$CALLS")" != *'xdg-mime '* ]]
  cmp "$TEST_ROOT/before" "$MIMEAPPS"
}

@test "the browser group respects legacy and desktop-specific user choices" {
  choose_browser
  local file apps="$XDG_DATA_HOME/applications"
  export XDG_MENU_PREFIX=custom-
  mkdir -p "$apps" "$XDG_CONFIG_HOME"
  for file in "$apps/"{mimeapps,defaults,custom-defaults,kde-mimeapps}.list "$XDG_CONFIG_HOME/kde-mimeapps.list"; do
    printf '[Default Applications]\nx-scheme-handler/https=chromium.desktop;\n' >"$file"
    : >"$CALLS"
    run bash "$REPO_ROOT/libexec/apps" --install
    [ "$status" -eq 0 ]
    [ "$(command grep '^xdg-mime ' "$CALLS")" = 'xdg-mime default firefox.desktop x-scheme-handler/http' ]
    command grep -qxF 'x-scheme-handler/https=chromium.desktop;' "$file"
    rm "$file" "$MIMEAPPS"
  done
}

@test "the browser group leaves a symlinked MIME settings file linked" {
  choose_browser
  mkdir -p "$XDG_CONFIG_HOME"
  printf '[Default Applications]\nx-scheme-handler/https=chromium.desktop;\n' >"$HOME/managed.list"
  ln -s "$HOME/managed.list" "$MIMEAPPS"
  run bash "$REPO_ROOT/libexec/apps" --install
  [ "$status" -eq 0 ]
  [[ "$output" == *'Could not set Firefox as the default for web links; continuing.'* ]]
  assert_symlink_target "$MIMEAPPS" "$HOME/managed.list"
  [[ "$(<"$CALLS")" != *'xdg-mime '* ]]
}

@test "dot-install fills only the missing web default and leaves codex and associations alone" {
  choose_browser
  mkdir -p "$XDG_CONFIG_HOME"
  printf '[Default Applications]\nx-scheme-handler/https=chromium.desktop;\nx-scheme-handler/codex=chatgpt.desktop;\n\n[Added Associations]\nx-scheme-handler/http=chatgpt.desktop;\n' >"$MIMEAPPS"
  run env INSTALL_SOURCE_ONLY=1 PROFILE=personal bash -c '
    source "$1/bin/dot-install"
    OS=Arch
    install_platform_packages
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [ "$(command grep '^xdg-mime ' "$CALLS")" = 'xdg-mime default firefox.desktop x-scheme-handler/http' ]
  printf '[Default Applications]\nx-scheme-handler/http=firefox.desktop\nx-scheme-handler/https=chromium.desktop;\nx-scheme-handler/codex=chatgpt.desktop;\n\n[Added Associations]\nx-scheme-handler/http=chatgpt.desktop;\n' >"$TEST_ROOT/expected"
  cmp "$TEST_ROOT/expected" "$MIMEAPPS"
}

@test "without Firefox the browser group leaves web defaults alone" {
  choose_browser
  hide_host_tool firefox
  export PATH="$TEST_ROOT/fake:$PATH"
  BROKEN=firefox run bash "$REPO_ROOT/libexec/apps" --install
  [ "$status" -eq 0 ]
  [[ "$output" != *'Could not set Firefox'* ]]
  [[ "$(<"$CALLS")" != *'xdg-mime '* ]]
  assert_file_absent "$MIMEAPPS"
}

@test "the browser group does not set defaults outside a desktop session" {
  choose_browser
  unset XDG_CURRENT_DESKTOP
  run bash "$REPO_ROOT/libexec/apps" --install
  [ "$status" -eq 0 ]
  [[ "$(<"$CALLS")" != *'xdg-mime '* ]]
  assert_file_absent "$MIMEAPPS"

  # A forwarded display does not mean the remote machine has a desktop session.
  DISPLAY=localhost:10.0 SSH_CONNECTION='192.0.2.1 50000 192.0.2.2 22' run bash "$REPO_ROOT/libexec/apps" --install
  [ "$status" -eq 0 ]
  [[ "$(<"$CALLS")" != *'xdg-mime '* ]]
  assert_file_absent "$MIMEAPPS"
}

@test "without xdg-mime the browser group skips setting web defaults quietly" {
  choose_browser
  rm "$STUB_BIN/xdg-mime"
  hide_host_tool xdg-mime
  export PATH="$TEST_ROOT/fake:$PATH"
  run bash "$REPO_ROOT/libexec/apps" --install
  [ "$status" -eq 0 ]
  [[ "$output" != *'Could not set Firefox'* ]]
  assert_file_absent "$MIMEAPPS"
}

@test "failed or ignored changes to web defaults warn without stopping the install" {
  choose_browser
  local mode
  for mode in fail ignored; do
    MIME_WRITE="$mode" run bash "$REPO_ROOT/libexec/apps" --install
    [ "$status" -eq 0 ]
    [[ "$output" == *'Could not set Firefox as the default for web links; continuing.'* ]]
  done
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
