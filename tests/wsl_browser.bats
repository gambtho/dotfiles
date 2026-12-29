#!/usr/bin/env bats

load test_helper

setup() {
  FISH_BIN="$(resolve_host_tool fish)" || skip "fish is not installed"
  setup_dotfiles_test
  export BROWSER_ARGS="$TEST_ROOT/browser-args"
  export WINDOWS_BROWSER="$TEST_ROOT/rundll32.exe"
  export WSL_INTEROP_MARKER="$TEST_ROOT/WSLInterop"
  printf 'enabled\ninterpreter /init\nflags: P\noffset 0\nmagic 4d5a\n' >"$WSL_INTEROP_MARKER"
  stub_command rundll32.exe 'printf "%s\n" "$@" >"$BROWSER_ARGS"'
  cp "$STUB_BIN/rundll32.exe" "$WINDOWS_BROWSER"

  # Relocate the two host filesystem probes; execute the actual environment
  # configuration without depending on the test host being Windows/WSL.
  sed -e "s|/proc/sys/fs/binfmt_misc/WSLInterop|$WSL_INTEROP_MARKER|g" \
    -e "s|/mnt/c/Windows/System32/rundll32.exe|$WINDOWS_BROWSER|g" \
    "$REPO_ROOT/core/fish/env.fish" >"$TEST_ROOT/env.fish"
}

run_env() {
  run "$FISH_BIN" --no-config -c "source '$TEST_ROOT/env.fish'; $1" "${@:2}"
}

@test "WSL exports a Windows browser fallback when BROWSER is unset or empty" {
  local initial
  for initial in unset empty; do
    unset BROWSER
    [[ "$initial" != empty ]] || export BROWSER=""
    run_env 'sh -c "printf \"%s\n\" \"\$BROWSER\""'
    [ "$status" -eq 0 ]
    [ "${output##*$'\n'}" = "$WINDOWS_BROWSER url.dll,FileProtocolHandler %s" ]
  done
}

@test "WSL preserves a user-selected browser" {
  BROWSER='custom-browser --private' run_env 'echo $BROWSER'
  [ "$status" -eq 0 ]
  [ "${output##*$'\n'}" = 'custom-browser --private' ]
}

@test "non-WSL shells leave BROWSER unset" {
  rm "$WSL_INTEROP_MARKER"
  unset BROWSER
  run_env 'set -q BROWSER; and echo $BROWSER; or echo unset'
  [ "$status" -eq 0 ]
  [ "${output##*$'\n'}" = unset ]
}

@test "WSL with disabled interop leaves BROWSER unset" {
  printf 'disabled\ninterpreter /init\nflags: P\noffset 0\nmagic 4d5a\n' >"$WSL_INTEROP_MARKER"
  unset BROWSER
  run_env 'set -q BROWSER; and echo $BROWSER; or echo unset'
  [ "$status" -eq 0 ]
  [ "${output##*$'\n'}" = unset ]
}

@test "WSL uses enabled late interop when the regular entry is absent or disabled" {
  printf 'enabled\ninterpreter /init\nflags: P\noffset 0\nmagic 4d5a\n' >"$WSL_INTEROP_MARKER-late"
  local regular
  for regular in absent disabled; do
    rm -f "$WSL_INTEROP_MARKER"
    if [[ "$regular" == disabled ]]; then
      printf 'disabled\ninterpreter /init\nflags: P\noffset 0\nmagic 4d5a\n' >"$WSL_INTEROP_MARKER"
    fi
    unset BROWSER
    run_env 'echo $BROWSER'
    [ "$status" -eq 0 ]
    [ "${output##*$'\n'}" = "$WINDOWS_BROWSER url.dll,FileProtocolHandler %s" ]
  done
}

@test "WSL without an executable Windows browser leaves BROWSER unset" {
  chmod -x "$WINDOWS_BROWSER"
  unset BROWSER
  run_env 'set -q BROWSER; and echo $BROWSER; or echo unset'
  [ "$status" -eq 0 ]
  [ "${output##*$'\n'}" = unset ]
}

@test "Python webbrowser forwards the URL with the Windows handler argument" {
  local url='https://example.com/?q=a&literal=$(not-a-command)&quoted="value"&encoded=%20'
  unset BROWSER DISPLAY WAYLAND_DISPLAY
  run_env 'python3 -c "import sys, webbrowser; sys.exit(0 if webbrowser.get().open(sys.argv[1]) else 1)" $argv[1]' "$url"
  [ "$status" -eq 0 ]
  [ "$(<"$BROWSER_ARGS")" = "$(printf 'url.dll,FileProtocolHandler\n%s' "$url")" ]
}

@test "headless xdg-open forwards the web URL as one literal Windows argument" {
  command -v xdg-open >/dev/null || skip 'xdg-open is not installed'
  local url='https://example.com/?q=a&literal=$(not-a-command)&quoted="value"&encoded=%20'
  unset BROWSER DISPLAY WAYLAND_DISPLAY XDG_CURRENT_DESKTOP DESKTOP_SESSION DE
  # xdg-open also detects a desktop from these, and would open a real browser.
  unset KDE_FULL_SESSION KDE_SESSION_VERSION GNOME_DESKTOP_SESSION_ID MATE_DESKTOP_SESSION_ID LXQT_SESSION_CONFIG
  run_env 'xdg-open $argv[1]' "$url"
  [ "$status" -eq 0 ]
  [ "$(<"$BROWSER_ARGS")" = "$(printf 'url.dll,FileProtocolHandler\n%s' "$url")" ]
}
