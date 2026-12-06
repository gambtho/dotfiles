#!/usr/bin/env bats

load test_helper

setup() {
  HOST_PWSH=$(resolve_host_tool pwsh || true)
  setup_dotfiles_test
  driver="$REPO_ROOT/libexec/ui-drive"
  export CALL="$TEST_ROOT/powershell-call"
  stub_command powershell.exe '
    [[ $# == 5 && $1 == -NoLogo && $2 == -NoProfile && $3 == -NonInteractive && $4 == -EncodedCommand ]] || exit 42
    printf "%s" "$5" >"$CALL.program"
    cat >"$CALL.input"
    printf "%s" "${FIXTURE_PNG:-}"
    exit "${FIXTURE_EXIT:-0}"
  '
}

@test "desktop driver refuses non-WSL without invoking PowerShell" {
  stub_command grep 'exit 1'
  run "$driver" list-windows
  [ "$status" -eq 1 ]
  [[ "$output" == *'requires WSL'* ]]
  [ ! -e "$CALL.program" ]
}

@test "desktop driver rejects arguments outside the action grammar" {
  stub_command grep 'exit 0'
  reject() {
    run "$driver" "$@"
    [ "$status" -eq 2 ]
    [[ "$output" == Usage:* ]]
    [ ! -e "$CALL.program" ]
  }
  reject
  reject -EncodedCommand 'ZgA='
  reject powershell 'Write-Output test'
  reject list-windows extra
  reject screenshot out.jpg
  reject screenshot out.png --window
  reject screenshot out.png --command 'Write-Output test'
  reject click 10 '20;exit'
  reject click 1 2 --window ''
  reject click 1 2 extra
  reject type $'text\nthen Enter'
  reject key 'Ctrl+Enter;exit'
  reject key Ctrl+X extra
  reject focus
}

@test "desktop driver feeds only fixed source to PowerShell and sends literal arguments separately" {
  [[ $(uname -s) == Linux ]] || skip 'WSL driver uses GNU utilities'
  stub_command grep 'exit 0'
  local text='A $variable; `Get-Process` "quoted" & café' title='Title [x]; $x'
  run "$driver" list-windows
  [ "$status" -eq 0 ]
  cp "$CALL.program" "$CALL.expected"
  check_call() {
    run "$driver" "$@"
    [ "$status" -eq 0 ]
    cmp "$CALL.program" "$CALL.expected"
  }
  check_call click 123 -4 --window "$title"
  check_call focus "$title"
  check_call key Ctrl+Shift+A
  check_call type "$text" --window "$title"
  local -a lines
  mapfile -t lines <"$CALL.input"
  [ "${#lines[@]}" -eq 4 ]
  [ "$(printf '%s' "${lines[0]}" | base64 --decode)" = type ]
  [ "$(printf '%s' "${lines[1]}" | base64 --decode)" = "$text" ]
  [ -z "${lines[2]}" ]
  [ "$(printf '%s' "${lines[3]}" | base64 --decode)" = "$title" ]
}

@test "desktop driver cleans up partial input and waits for foreground activation" {
  [[ -n "$HOST_PWSH" ]] || skip 'PowerShell compiler not available'
  run "$HOST_PWSH" -NoLogo -NoProfile -NonInteractive -File "$REPO_ROOT/tests/ui_drive_windows.ps1" "$driver"
  if [[ "$status" != 0 ]]; then printf '%s\n' "$output"; fi
  [ "$status" -eq 0 ]
}

@test "desktop driver publishes screenshots only after successful interop and without overwriting" {
  [[ $(uname -s) == Linux ]] || skip 'WSL driver uses GNU ln -T'
  stub_command grep 'exit 0'
  export FIXTURE_PNG='iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aR1sAAAAASUVORK5CYII='
  local out="$TEST_ROOT/window [1].png"
  run "$driver" screenshot "$out" --window 'Window [1]'
  [ "$status" -eq 0 ]
  printf '%s' "$FIXTURE_PNG" | base64 --decode | cmp - "$out"
  run "$driver" screenshot "$out"
  [ "$status" -ne 0 ]
  [[ "$output" == *'already exists'* ]]
  export FIXTURE_EXIT=1
  run "$driver" screenshot "$TEST_ROOT/partial.png"
  [ "$status" -ne 0 ]
  [ ! -e "$TEST_ROOT/partial.png" ]
  [ -z "$(find "$TEST_ROOT" -name '.ui-drive.*' -print)" ]
}
