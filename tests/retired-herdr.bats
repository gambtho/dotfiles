#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
  export CLEANUP="$REPO_ROOT/libexec/lib/retired-herdr.sh"
  export HERDR_INSTALL_DIR="$HOME/.local/bin"
  export HERDR_STATE_ROOT="$TEST_ROOT/state/herdr"
  export UNIT="$HOME/.config/systemd/user/dotfiles-herdr.service"
  export DATA="$XDG_DATA_HOME/dotfiles"
  mkdir -p "$HERDR_INSTALL_DIR" "$HERDR_STATE_ROOT" "${UNIT%/*}" "$DATA"
  printf 'v0.9.5\n' >"$HERDR_STATE_ROOT/installed-version"
}

write_unit() {
  # Independent fixture: the exact unit the old installer rendered.
  printf '%s\n' '# Managed by dotfiles: Heeler' '[Unit]' \
    'Description=Default Herdr session for terminal and Heeler access' '' \
    '[Service]' 'Type=exec' 'WorkingDirectory=%h' \
    "Environment=\"PATH=%h/.pi/agent/bin:$HOME/.dotfiles/bin:%h/.local/bin:/usr/local/bin:/usr/bin:/bin\"" \
    'ExecStart=/usr/bin/mise exec -- %h/.local/bin/herdr server' \
    'Restart=on-failure' 'RestartSec=5' 'KillMode=mixed' 'TimeoutStopSec=30' \
    'UMask=0077' '' '[Install]' 'WantedBy=default.target' >"$UNIT"
}

cleanup_with_old_binary_digest() {
  run bash -c '
    set -euo pipefail
    source "$CLEANUP"
    sha256_file() { printf "%s\n" 14d9e8bc8b4a9e0118d77c32266f76d461f09b40342eb23752960bd89f59929d; }
    retired_herdr_main "$@"
  ' _ "$@"
}

@test "preview and cleanup select the owned binary, idle user unit and managed links only" {
  printf 'old binary (digest simulated)\n' >"$HERDR_INSTALL_DIR/herdr"
  write_unit
  stub_command systemctl '
    [[ "$*" == "--user show dotfiles-herdr.service -p ActiveState -p UnitFileState -p FragmentPath -p DropInPaths" ]] || exit 99
    printf "%s\n" ActiveState=inactive UnitFileState=disabled "FragmentPath=$UNIT" DropInPaths=
  '
  local versioned="$DATA/.herdr-dashboard-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  mkdir -p "$versioned" "$HOME/.config/herdr"
  printf 'keep\n' >"$versioned/state"
  printf 'keep\n' >"$HOME/.config/herdr/config.toml"
  printf 'keep\n' >"$HOME/.config/herdr/session.json"
  ln -s "$versioned" "$DATA/herdr-dashboard"
  ln -s "$REPO_ROOT/tools/herdr/lanes/lane.py" "$HERDR_INSTALL_DIR/herdr-lane"
  ln -s herdr-lane "$HERDR_INSTALL_DIR/lane"

  cleanup_with_old_binary_digest --check
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 5 ]
  [ -f "$UNIT" ]
  [ -f "$HERDR_INSTALL_DIR/herdr" ]
  [ -L "$HERDR_INSTALL_DIR/lane" ]

  cleanup_with_old_binary_digest --apply
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 5 ]
  [ ! -e "$UNIT" ]
  [ ! -e "$HERDR_INSTALL_DIR/herdr" ]
  [ ! -L "$DATA/herdr-dashboard" ]
  [ ! -L "$HERDR_INSTALL_DIR/herdr-lane" ]
  [ ! -L "$HERDR_INSTALL_DIR/lane" ]
  [ "$(<"$versioned/state")" = keep ]
  [ "$(<"$HOME/.config/herdr/config.toml")" = keep ]
  [ "$(<"$HOME/.config/herdr/session.json")" = keep ]
  [ "$(<"$HERDR_STATE_ROOT/installed-version")" = v0.9.5 ]

  run bash "$CLEANUP" --apply
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "a marker alone never authorizes deleting a changed binary or a binary symlink" {
  printf 'foreign binary\n' >"$HERDR_INSTALL_DIR/herdr"
  run bash "$CLEANUP" --apply
  [ "$status" -eq 0 ]
  [ "$(<"$HERDR_INSTALL_DIR/herdr")" = 'foreign binary' ]
  mv "$HERDR_INSTALL_DIR/herdr" "$TEST_ROOT/foreign-binary"
  ln -s "$TEST_ROOT/foreign-binary" "$HERDR_INSTALL_DIR/herdr"
  cleanup_with_old_binary_digest --apply
  [ "$status" -eq 0 ]
  [ -L "$HERDR_INSTALL_DIR/herdr" ]
}

@test "recognized binary bytes are not enough without a matching non-symlink marker" {
  printf 'old binary (digest simulated)\n' >"$HERDR_INSTALL_DIR/herdr"
  printf 'v0.8.0\n' >"$HERDR_STATE_ROOT/installed-version"
  cleanup_with_old_binary_digest --apply
  [ "$status" -eq 0 ]
  [ -f "$HERDR_INSTALL_DIR/herdr" ]
  printf 'v0.9.5\n' >"$TEST_ROOT/foreign-marker"
  ln -sf "$TEST_ROOT/foreign-marker" "$HERDR_STATE_ROOT/installed-version"
  cleanup_with_old_binary_digest --apply
  [ "$status" -eq 0 ]
  [ -f "$HERDR_INSTALL_DIR/herdr" ]
  [ -L "$HERDR_STATE_ROOT/installed-version" ]
}

@test "modified, symlinked, active, enabled or unverifiable units are not removed" {
  printf 'old binary (digest simulated)\n' >"$HERDR_INSTALL_DIR/herdr"
  local scene
  for scene in modified linked active enabled dropin unknown; do
    rm -f "$UNIT"
    write_unit
    export ACTIVE=inactive ENABLED=disabled DROP_IN='' SHOW_STATUS=0
    stub_command systemctl '
      printf "%s\n" "ActiveState=$ACTIVE" "UnitFileState=$ENABLED" "FragmentPath=$UNIT" "DropInPaths=$DROP_IN"
      exit "$SHOW_STATUS"
    '
    case "$scene" in
      modified) printf '# user edit\n' >>"$UNIT" ;;
      linked)
        cp "$UNIT" "$TEST_ROOT/foreign-unit"
        ln -sf "$TEST_ROOT/foreign-unit" "$UNIT"
        ;;
      active) ACTIVE=active ;;
      enabled) ENABLED=enabled ;;
      dropin) DROP_IN=/etc/systemd/user/example.conf ;;
      unknown) SHOW_STATUS=1 ;;
    esac
    cleanup_with_old_binary_digest --apply
    [ "$status" -eq 0 ]
    [ -f "$UNIT" ]
    [ -f "$HERDR_INSTALL_DIR/herdr" ]
  done
}

@test "foreign launcher files and links through redirected runtime paths are preserved" {
  printf 'user launcher\n' >"$HERDR_INSTALL_DIR/herdr-lane"
  mkdir -p "$TEST_ROOT/outside/tools/herdr/lanes" "$TEST_ROOT/outside/alias" "$HOME/.dotfiles"
  ln -s "$TEST_ROOT/outside/alias" "$HOME/.dotfiles/alias"
  ln -s "$HOME/.dotfiles/alias/../tools/herdr/lanes/lane.py" "$HERDR_INSTALL_DIR/lane"
  ln -s "$TEST_ROOT/missing-foreign-runtime" "$DATA/herdr-lanes"
  mkdir "$DATA/herdr-dashboard"
  printf 'keep\n' >"$DATA/herdr-dashboard/state"
  run bash "$CLEANUP" --apply
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(<"$HERDR_INSTALL_DIR/herdr-lane")" = 'user launcher' ]
  [ -L "$HERDR_INSTALL_DIR/lane" ]
  [ -L "$DATA/herdr-lanes" ]
  [ "$(<"$DATA/herdr-dashboard/state")" = keep ]
}
