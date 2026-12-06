#!/usr/bin/env bats

load test_helper

setup() {
  HOST_PWSH=$(resolve_host_tool pwsh || true)
  setup_dotfiles_test
  driver="$REPO_ROOT/libexec/ui-drive"
  export CALL="$TEST_ROOT/powershell-call"
  # Adjust only the kernel release file and mount point in a private copy.
  # The binary suffix, permission checks and command launch are unchanged.
  volume="$TEST_ROOT/drive-c"
  kernel_release="$TEST_ROOT/kernel-release"
  local source
  source=$(<"$driver")
  source=${source//\/proc\/sys\/kernel\/osrelease/$kernel_release}
  source=${source//windows_volume=\/mnt\/c/windows_volume=\"$volume\"}
  driver="$TEST_ROOT/ui-drive"
  printf '%s\n' "$source" >"$driver"
  chmod +x "$driver"
  printf '%s\n' '5.15.0-microsoft-standard-WSL2' >"$kernel_release"
  stub_command powershell.exe 'touch "$CALL.path-shadow"; exit 97'
}

stage_system_powershell() {
  [[ $(uname -s) == Linux ]] || skip 'WSL driver uses GNU utilities'
  [[ $EUID != 0 ]] || skip 'effective write checks require an unprivileged user'
  system_powershell="$volume/Windows/System32/WindowsPowerShell/v1.0/powershell.exe"
  mkdir -p "${system_powershell%/*}"
  cat >"$system_powershell" <<'SCRIPT'
#!/bin/bash
[[ $# == 5 && $1 == -NoLogo && $2 == -NoProfile && $3 == -NonInteractive && $4 == -EncodedCommand ]] || exit 42
printf '%s' "$5" >"$CALL.program"
cat >"$CALL.input"
printf '%s' "${FIXTURE_PNG:-}"
exit "${FIXTURE_EXIT:-0}"
SCRIPT
  chmod a-w "$system_powershell"
  chmod a+x "$system_powershell"
  find "$volume" -type d -exec chmod a-w {} +
}

teardown() {
  if [[ -d "$volume" ]]; then find "$volume" -type d -exec chmod u+w {} +; fi
}

@test "desktop driver refuses non-WSL without invoking PowerShell" {
  printf '%s\n' '5.15.0-generic' >"$kernel_release"
  run "$driver" list-windows
  [ "$status" -eq 1 ]
  [[ "$output" == *'requires WSL'* ]]
  [ ! -e "$CALL.program" ]
  [ ! -e "$CALL.path-shadow" ]
}

@test "desktop driver rejects arguments outside the action grammar" {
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

@test "desktop driver ignores PATH PowerShell and runs the protected system executable" {
  stage_system_powershell
  stub_command grep 'touch "$CALL.path-grep"; exit 98'
  stub_command bash 'touch "$CALL.path-bash"; exit 98'
  run "$driver" list-windows
  [ "$status" -eq 0 ]
  [ -s "$CALL.program" ]
  [ ! -e "$CALL.path-shadow" ]
  [ ! -e "$CALL.path-grep" ]
  [ ! -e "$CALL.path-bash" ]
}

@test "desktop driver does not fall back to PATH if system PowerShell is missing" {
  run "$driver" list-windows
  [ "$status" -eq 1 ]
  [[ "$output" == *'expected a non-writable Windows PowerShell executable at '* ]]
  [ ! -e "$CALL.path-shadow" ]
}

@test "desktop driver rejects writable or redirected system PowerShell paths" {
  stage_system_powershell
  chmod u+w "$system_powershell"
  run "$driver" list-windows
  [ "$status" -eq 1 ]
  [[ "$output" == *'expected a non-writable Windows PowerShell executable at '* ]]
  chmod u-w "$system_powershell"
  local parent=${system_powershell%/*}
  chmod u+w "$parent"
  run "$driver" list-windows
  [ "$status" -eq 1 ]
  [[ "$output" == *"untrusted directory: $parent" ]]
  mv "$system_powershell" "$parent/real-powershell.exe"
  ln -s real-powershell.exe "$system_powershell"
  chmod u-w "$parent"
  run "$driver" list-windows
  [ "$status" -eq 1 ]
  [[ "$output" == *'expected a non-writable Windows PowerShell executable at '* ]]
  [ ! -e "$CALL.program" ]
  [ ! -e "$CALL.path-shadow" ]
}

@test "desktop driver feeds only fixed source to PowerShell and sends literal arguments separately" {
  stage_system_powershell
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
  run "$HOST_PWSH" -NoLogo -NoProfile -NonInteractive -File "$REPO_ROOT/tests/ui_drive_windows.ps1" "$REPO_ROOT/libexec/ui-drive"
  if [[ "$status" != 0 ]]; then printf '%s\n' "$output"; fi
  [ "$status" -eq 0 ]
}

@test "desktop driver publishes screenshots only after successful interop and without overwriting" {
  stage_system_powershell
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
