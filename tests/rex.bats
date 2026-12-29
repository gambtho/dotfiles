#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
  FIXTURE="$TEST_ROOT/repo"
  PAYLOAD="$TEST_ROOT/rex.tar.gz"
  CALLS="$TEST_ROOT/calls"
  mkdir -p "$FIXTURE/libexec/lib" "$FIXTURE/config" "$HOME/.local/bin" "$TEST_ROOT/archive"
  : >"$CALLS"

  cp "$REPO_ROOT/libexec/rex" "$FIXTURE/libexec/rex" 2>/dev/null || true
  cp "$REPO_ROOT/libexec/lib/"{artifacts,vm-setup}.sh "$FIXTURE/libexec/lib/"
  cat >"$FIXTURE/config/versions.env" <<'EOF'
REX_VERSION=1.0.1
REX_COMMIT=fd6318a2a8b1aeb29f554dc25d55aaaa8febbdb0
REX_RELEASE_BASE=https://example.test/rex/stable/fd6318a2a8b1aeb29f554dc25d55aaaa8febbdb0
REX_LINUX_AMD64_SHA256=placeholder
REX_LINUX_ARM64_SHA256=placeholder
EOF
  cat >"$TEST_ROOT/archive/rex" <<'REX'
#!/bin/sh
case "${0##*/}:$1" in
  rex:version) echo 'rex 1.0.1' ;;
  rex-open:*) printf 'open %s\n' "$@" ;;
  *) exit 90 ;;
esac
REX
  chmod +x "$TEST_ROOT/archive/rex"
  tar -czf "$PAYLOAD" -C "$TEST_ROOT/archive" rex
  digest=$(sha256sum "$PAYLOAD" | awk '{print $1}')
  printf 'REX_LINUX_AMD64_SHA256=%s\nREX_LINUX_ARM64_SHA256=%s\n' "$digest" "$digest" \
    >>"$FIXTURE/config/versions.env"

  stub_command curl '
    while (($#)); do
      if [[ "$1" == https://* ]]; then printf "%s\n" "$1" >>"$CALLS"; fi
      if [[ "$1" == --output ]]; then cp "$PAYLOAD" "$2"; exit 0; fi
      shift
    done
    exit 91
  '
  stub_command systemctl 'echo "unexpected systemctl $*" >>"$CALLS"; exit 90'
  export REX_TEST_ARCH=x86_64 REX_TEST_OS=Linux PAYLOAD CALLS
}

make_old_rex() {
  mkdir -p "$HOME/.local/bin"
  printf '#!/bin/sh\necho rex 0.9.0\n' >"$HOME/.local/bin/rex"
  chmod +x "$HOME/.local/bin/rex"
}

@test "Rex install installs the digest-pinned Linux binary and does no work twice" {
  run env ARTIFACT_ARCH=x86_64 bash "$FIXTURE/libexec/rex" install
  [ "$status" -eq 0 ]
  [ "$("$HOME/.local/bin/rex" version)" = 'rex 1.0.1' ]
  [ "$(readlink "$HOME/.local/bin/rex-open")" = rex ]
  [[ "$output" == *"Installed Rex 1.0.1"* ]]
  [[ "$output" == *"Rex restart pending: run make -C"* ]]
  [ "$(grep -c 'https://example.test' "$CALLS")" -eq 1 ]

  first=$(sha256sum "$HOME/.local/bin/rex" | awk '{print $1}')
  run env ARTIFACT_ARCH=x86_64 bash "$FIXTURE/libexec/rex" install
  [ "$status" -eq 0 ]
  [ "$(sha256sum "$HOME/.local/bin/rex" | awk '{print $1}')" = "$first" ]
  [ "$(grep -c 'https://example.test' "$CALLS")" -eq 1 ]
  [[ "$output" == *"Rex 1.0.1 is installed."* ]]
  [[ "$output" != *"restart pending"* ]]
  [ "$(readlink "$HOME/.local/bin/rex-open")" = rex ]

  run "$HOME/.local/bin/rex-open" 'https://example.test/login?one=1&two=2'
  [ "$status" -eq 0 ]
  [ "$output" = 'open https://example.test/login?one=1&two=2' ]
}

@test "Rex install restores a missing rex-open link without downloading" {
  cp "$TEST_ROOT/archive/rex" "$HOME/.local/bin/rex"

  run bash "$FIXTURE/libexec/rex" install

  [ "$status" -eq 0 ]
  [ "$(readlink "$HOME/.local/bin/rex-open")" = rex ]
  [ ! -s "$CALLS" ]
}

@test "Rex install replaces a wrong rex-open link without following it" {
  cp "$TEST_ROOT/archive/rex" "$HOME/.local/bin/rex"
  ln -s "$TEST_ROOT/archive" "$HOME/.local/bin/rex-open"

  run bash "$FIXTURE/libexec/rex" install

  [ "$status" -eq 0 ]
  [ "$(readlink "$HOME/.local/bin/rex-open")" = rex ]
  [ ! -L "$TEST_ROOT/archive/rex" ]
  [ ! -s "$CALLS" ]
}

@test "Rex install leaves a user's rex-open file alone and prints a notice" {
  printf 'my browser helper\n' >"$HOME/.local/bin/rex-open"

  run bash "$FIXTURE/libexec/rex" install

  [ "$status" -eq 0 ]
  [ ! -L "$HOME/.local/bin/rex-open" ]
  [ "$(<"$HOME/.local/bin/rex-open")" = 'my browser helper' ]
  [[ "$output" == *'leaving existing non-symlink rex-open unchanged'* ]]
}

@test "Rex install does not create a symlink inside a rex-open directory" {
  cp "$TEST_ROOT/archive/rex" "$HOME/.local/bin/rex"
  mkdir "$HOME/.local/bin/rex-open"

  run bash "$FIXTURE/libexec/rex" install

  [ "$status" -eq 0 ]
  [ -d "$HOME/.local/bin/rex-open" ]
  [ ! -L "$HOME/.local/bin/rex-open/rex" ]
  [[ "$output" == *'leaving existing non-symlink rex-open unchanged'* ]]
}

@test "Rex uninstall removes the binary and alias and warns about the next service start" {
  cp "$TEST_ROOT/archive/rex" "$HOME/.local/bin/rex"
  ln -s rex "$HOME/.local/bin/rex-open"

  run bash "$FIXTURE/libexec/rex" uninstall

  [ "$status" -eq 0 ]
  [ ! -e "$HOME/.local/bin/rex" ]
  [ ! -L "$HOME/.local/bin/rex-open" ]
  [[ "$output" == *'its next start will fail until Rex is reinstalled.'* ]]
  [ ! -s "$CALLS" ]
}

@test "Rex uninstall preserves a user's rex-open file" {
  cp "$TEST_ROOT/archive/rex" "$HOME/.local/bin/rex"
  printf 'my browser helper\n' >"$HOME/.local/bin/rex-open"

  run bash "$FIXTURE/libexec/rex" uninstall

  [ "$status" -eq 0 ]
  [ ! -e "$HOME/.local/bin/rex" ]
  [ "$(<"$HOME/.local/bin/rex-open")" = 'my browser helper' ]
}

@test "Rex install replaces an older hand-installed binary and reports a pending restart" {
  make_old_rex

  run env ARTIFACT_ARCH=x86_64 bash "$FIXTURE/libexec/rex" install

  [ "$status" -eq 0 ]
  [ "$("$HOME/.local/bin/rex" version)" = 'rex 1.0.1' ]
  [ "$(readlink "$HOME/.local/bin/rex-open")" = rex ]
  [[ "$output" == *"Rex restart pending: run make -C"* ]]
  [[ "$output" == *"rex-restart"* ]]
}

@test "Rex install skips macOS" {
  run env REX_TEST_OS=Darwin ARTIFACT_ARCH=arm64 bash "$FIXTURE/libexec/rex" install
  [ "$status" -eq 0 ]
  [[ "$output" == *"macOS is skipped"* ]]
  [ ! -e "$HOME/.local/bin/rex" ]
  [ ! -L "$HOME/.local/bin/rex-open" ]
}

run_rex_update_phase() {
  local role
  mkdir -p "$FIXTURE/bin"
  cp "$REPO_ROOT/bin/dot-install" "$FIXTURE/bin/"
  : >"$FIXTURE/libexec/common.sh" # No other provisioning phases run in this fixture.
  cp "$REPO_ROOT/libexec/lib/"{wsl-packages,tool-path,app-groups}.sh "$FIXTURE/libexec/lib/"
  for role in worker-vm coordinator-vm; do
    mkdir -p "$FIXTURE/tools/$role"
    cp "$REPO_ROOT/tools/$role/rex.service.conf" "$FIXTURE/tools/$role/"
  done
  run env INSTALL_SOURCE_ONLY=1 DOTFILES_REX_PROVISIONING=0 bash -c '
    source "$1/bin/dot-install"
    PROFILE=server
    setup_rex
  ' _ "$FIXTURE"
}

@test "Rex updates replace stale worker and coordinator drop-ins without starting or restarting Rex" {
  local role drop_in source
  export XDG_CONFIG_HOME="$HOME/config with spaces"
  export DROP_IN SOURCE
  local drop_in_dir="$XDG_CONFIG_HOME/systemd/user/rex.service.d"
  mkdir -p "$drop_in_dir" "$HOME/.config/systemd/user"
  touch "$HOME/.config/systemd/user/worker-vm-maintenance.timer"
  cp "$TEST_ROOT/archive/rex" "$HOME/.local/bin/rex"
  stub_command systemctl '
    printf "%s\n" "$*" >>"$CALLS"
    [[ "$*" == "--user daemon-reload" ]] && cmp -s "$SOURCE" "$DROP_IN"
  '

  for role in worker-vm coordinator-vm; do
    case "$role" in
      worker-vm) drop_in=tailnet.conf ;;
      coordinator-vm) drop_in=50-coordinator-vm.conf ;;
    esac
    SOURCE="$REPO_ROOT/tools/$role/rex.service.conf"
    DROP_IN="$drop_in_dir/$drop_in"
    sed 's/ --log-level warn//' "$SOURCE" >"$DROP_IN"
    : >"$CALLS"

    run_rex_update_phase
    [ "$status" -eq 0 ]
    cmp "$SOURCE" "$DROP_IN"
    [ "$(<"$CALLS")" = '--user daemon-reload' ]
    [ "$(grep -c '^Rex restart pending:' <<<"$output")" -eq 1 ]
    rm "$DROP_IN"
  done
}

@test "Rex updates leave an unchanged drop-in alone and do not reload or print a restart notice" {
  local drop_in_dir="$XDG_CONFIG_HOME/systemd/user/rex.service.d"
  mkdir -p "$drop_in_dir"
  cp "$TEST_ROOT/archive/rex" "$HOME/.local/bin/rex"
  cp "$REPO_ROOT/tools/coordinator-vm/rex.service.conf" "$drop_in_dir/50-coordinator-vm.conf"
  ln "$drop_in_dir/50-coordinator-vm.conf" "$TEST_ROOT/original"

  run_rex_update_phase
  [ "$status" -eq 0 ]
  [ "$drop_in_dir/50-coordinator-vm.conf" -ef "$TEST_ROOT/original" ]
  [ ! -s "$CALLS" ]
  [[ "$output" != *'Rex restart pending:'* ]]
}

@test "Rex updates restore a missing worker VM drop-in and print one notice when the binary also changes" {
  local unit_dir="$XDG_CONFIG_HOME/systemd/user"
  mkdir -p "$unit_dir"
  touch "$unit_dir/rex.service" "$unit_dir/worker-vm-maintenance.timer"
  make_old_rex
  stub_command systemctl 'printf "systemctl %s\n" "$*" >>"$CALLS"; [[ "$*" == "--user daemon-reload" ]]'

  run_rex_update_phase
  [ "$status" -eq 0 ]
  cmp "$REPO_ROOT/tools/worker-vm/rex.service.conf" "$unit_dir/rex.service.d/tailnet.conf"
  [ "$(grep '^systemctl ' "$CALLS")" = 'systemctl --user daemon-reload' ]
  [ "$(grep -c '^Rex restart pending:' <<<"$output")" -eq 1 ]
  [[ "$output" == *'Installed Rex 1.0.1'* ]]
}

@test "Rex updates leave a standalone server's custom tailnet drop-in alone" {
  local drop_in_dir="$XDG_CONFIG_HOME/systemd/user/rex.service.d"
  mkdir -p "$drop_in_dir"
  cp "$TEST_ROOT/archive/rex" "$HOME/.local/bin/rex"
  # Even recognizable worker-style arguments do not make this a worker VM.
  printf 'ExecStart=/opt/rex server run --tailscale-hostname %%l-rex\n' >"$drop_in_dir/tailnet.conf"

  run_rex_update_phase
  [ "$status" -eq 0 ]
  [ "$(<"$drop_in_dir/tailnet.conf")" = 'ExecStart=/opt/rex server run --tailscale-hostname %l-rex' ]
  [ ! -s "$CALLS" ]
  [[ "$output" != *'Rex restart pending:'* ]]
}

@test "Rex updates retry a failed reload without rewriting the new configuration" {
  local drop_in_dir="$XDG_CONFIG_HOME/systemd/user/rex.service.d"
  local drop_in="$drop_in_dir/50-coordinator-vm.conf"
  mkdir -p "$drop_in_dir"
  printf 'stale\n' >"$drop_in"
  cp "$TEST_ROOT/archive/rex" "$HOME/.local/bin/rex"
  stub_command systemctl 'printf "%s\n" "$*" >>"$CALLS"; exit 1'

  run_rex_update_phase
  [ "$status" -eq 1 ]
  [[ "$output" == *'reload failed. Rerun dot-update'* ]]
  cmp "$REPO_ROOT/tools/coordinator-vm/rex.service.conf" "$drop_in"
  ln "$drop_in" "$TEST_ROOT/published"

  stub_command systemctl 'printf "%s\n" "$*" >>"$CALLS"; [[ "$*" == "--user daemon-reload" ]]'
  run_rex_update_phase
  [ "$status" -eq 0 ]
  [ "$drop_in" -ef "$TEST_ROOT/published" ]
  [ "$(grep -c '^Rex restart pending:' <<<"$output")" -eq 1 ]
  [ "$(<"$CALLS")" = $'--user daemon-reload\n--user daemon-reload' ]

  : >"$CALLS"
  run_rex_update_phase
  [ "$status" -eq 0 ]
  [ ! -s "$CALLS" ]
  [[ "$output" != *'Rex restart pending:'* ]]
}

@test "Rex updates succeed if an overlapping reload already removed the pending marker" {
  local drop_in_dir="$XDG_CONFIG_HOME/systemd/user/rex.service.d"
  local drop_in="$drop_in_dir/50-coordinator-vm.conf"
  export PENDING="$drop_in_dir/.dotfiles-rex-reload-pending"
  mkdir -p "$drop_in_dir"
  printf 'stale\n' >"$drop_in"
  cp "$TEST_ROOT/archive/rex" "$HOME/.local/bin/rex"
  # Model another update clearing the shared marker while this one reloads.
  stub_command systemctl '[[ "$*" == "--user daemon-reload" ]] && rmdir -- "$PENDING"'

  run_rex_update_phase
  [ "$status" -eq 0 ]
  cmp "$REPO_ROOT/tools/coordinator-vm/rex.service.conf" "$drop_in"
  [ ! -e "$PENDING" ]
  [ "$(grep -c '^Rex restart pending:' <<<"$output")" -eq 1 ]
  [[ "$output" != *'rmdir:'* ]]
}

@test "Rex updates report a cleanup error if the pending marker still exists" {
  local drop_in_dir="$XDG_CONFIG_HOME/systemd/user/rex.service.d"
  export PENDING="$drop_in_dir/.dotfiles-rex-reload-pending"
  mkdir -p "$PENDING"
  touch "$PENDING/unexpected"
  cp "$REPO_ROOT/tools/coordinator-vm/rex.service.conf" "$drop_in_dir/50-coordinator-vm.conf"
  cp "$TEST_ROOT/archive/rex" "$HOME/.local/bin/rex"
  stub_command systemctl '[[ "$*" == "--user daemon-reload" ]]'

  run_rex_update_phase
  [ "$status" -eq 1 ]
  [ -f "$PENDING/unexpected" ]
  [[ "$output" == *'could not clear the Rex reload marker'* ]]
}

stub_restart_rex() {
  mkdir -p "$HOME/.local/bin"
  cat >"$HOME/.local/bin/rex" <<'REX'
#!/usr/bin/env bash
if [[ "${REX_REQUIRE_LOCAL:-0}" == 1 && -n "${REX_SERVER:-}" ]]; then
  echo "used remote Rex server" >&2
  exit 90
fi
case "$*" in
  "session ls --json")
    printf '%s\n' "${REX_SESSIONS:-[]}" ;;
  "window ls -s "*" --json")
    printf '%s\n' "${REX_WINDOWS:-[]}" ;;
  "server stop --if-idle")
    printf '%s\n' 'rex server stop --if-idle' >>"$CALLS"
    exit "${REX_STOP_STATUS:-0}" ;;
  "api call server.version")
    if [[ -n "${REX_API_RESPONSE:-}" ]]; then
      printf '%s\n' "$REX_API_RESPONSE"
    else
      printf '%s\n' '{"rex_version":"1.0.1"}'
    fi ;;
  "server status --json")
    if [[ -n "${REX_STATUS:-}" ]]; then
      printf '%s\n' "$REX_STATUS"
    else
      printf '%s\n' '{"version":"1.0.1","listeners":["unix:///tmp/rex.sock","tailnet://:7297"]}'
    fi ;;
  "version") printf 'rex 1.0.1\n' ;;
  *) echo "unexpected rex: $*" >&2; exit 90 ;;
esac
REX
  chmod +x "$HOME/.local/bin/rex"
  stub_command systemctl '
    [[ "$1" == --user ]] || exit 91
    printf "%s\n" "$*" >>"$CALLS"
    case "$2 $3" in
      "restart rex.service") exit 0 ;;
      "cat rex.service") [[ -n "${REX_UNIT:-}" ]] && printf "%s\n" "$REX_UNIT"; exit ;;
      *) exit 92 ;;
    esac
  '
}

@test "rex restart refuses when a lanes session has an open window" {
  stub_restart_rex
  export REX_SESSIONS='[{"session_id":"session:lanes","label":"lanes"}]' \
    REX_WINDOWS='[{"window_id":"window:lane-1"}]'

  run env FORCE=0 bash "$FIXTURE/libexec/rex" restart

  [ "$status" -ne 0 ]
  [[ "$output" == *"open windows in the lanes Rex session"* ]]
  [ ! -s "$CALLS" ]
}

@test "rex restart refuses malformed session state" {
  stub_restart_rex
  export REX_SESSIONS='{}'

  run bash "$FIXTURE/libexec/rex" restart

  [ "$status" -ne 0 ]
  [[ "$output" == *"invalid Rex session state"* ]]
  [ ! -s "$CALLS" ]
}

@test "rex restart refuses malformed session entries" {
  stub_restart_rex
  export REX_SESSIONS='[null]'

  run bash "$FIXTURE/libexec/rex" restart

  [ "$status" -ne 0 ]
  [[ "$output" == *"invalid Rex session state"* ]]
  [ ! -s "$CALLS" ]
}

@test "rex restart skips open lane checks with explicit force, then verifies service and listener" {
  stub_restart_rex
  export REX_SESSIONS='[{"session_id":"session:lanes","label":"lanes"}]' \
    REX_WINDOWS='[{"window_id":"window:lane-1"}]'

  run env FORCE=1 bash "$FIXTURE/libexec/rex" restart

  [ "$status" -eq 0 ]
  grep -Fxq -- '--user restart rex.service' "$CALLS"
  [[ "$output" == *"Rex restarted on 1.0.1; server and tailnet listener are ready."* ]]
}

@test "rex restart clears inherited Rex server selection" {
  stub_restart_rex
  export REX_SESSIONS='[]' REX_REQUIRE_LOCAL=1 REX_SERVER=remote-host

  run bash "$FIXTURE/libexec/rex" restart

  [ "$status" -eq 0 ]
  [[ "$output" == *"server and tailnet listener are ready"* ]]
}

@test "rex restart stops the local server atomically before systemd restart" {
  stub_restart_rex
  export REX_SESSIONS='[]'

  run bash "$FIXTURE/libexec/rex" restart

  [ "$status" -eq 0 ]
  [ "$(sed -n '1p' "$CALLS")" = 'rex server stop --if-idle' ]
  [ "$(sed -n '2p' "$CALLS")" = '--user restart rex.service' ]
}

@test "rex restart preserves the idle guard and explains how to disconnect a desktop link" {
  stub_restart_rex
  export REX_SESSIONS='[]' REX_STOP_STATUS=1

  run env FORCE=0 bash "$FIXTURE/libexec/rex" restart

  [ "$status" -eq 1 ]
  [ "$(<"$CALLS")" = 'rex server stop --if-idle' ]
  [[ "$output" == *'quit the Rex app there'*'stop its local Rex server'* ]]
}

@test "rex restart refuses when the server cannot perform an atomic idle stop" {
  stub_restart_rex
  export REX_SESSIONS='[]' REX_STOP_STATUS=4

  run env FORCE=0 bash "$FIXTURE/libexec/rex" restart

  [ "$status" -eq 1 ]
  [ "$(<"$CALLS")" = 'rex server stop --if-idle' ]
  [[ "$output" == *'Could not confirm an idle stop'* ]]
  [[ "$output" != *'quit the Rex app'* ]]
}

@test "rex restart accepts the legacy version field when the current field is absent" {
  stub_restart_rex
  export REX_API_RESPONSE='{"version":"1.0.1"}'

  run env FORCE=0 bash "$FIXTURE/libexec/rex" restart

  [ "$status" -eq 0 ]
  [[ "$output" == *"server and tailnet listener are ready"* ]]
}

@test "rex restart rejects a stale current version even if a legacy field matches" {
  stub_restart_rex
  export REX_SESSIONS='[]' REX_API_RESPONSE='{"rex_version":"0.9.0","version":"1.0.1"}'
  stub_command sleep ':'

  run bash "$FIXTURE/libexec/rex" restart

  [ "$status" -ne 0 ]
  [[ "$output" == *"server version 1.0.1"* ]]
}

@test "rex restart skips the tailnet check only for a desktop's local service" {
  local profile plain=$'# A comment about tailnet listeners.\nExecStart=/x/rex server run'
  stub_restart_rex
  stub_command sleep ':'
  export REX_SESSIONS='[]' REX_STATUS='{"version":"1.0.1","listeners":["unix:///tmp/rex.sock"]}'

  for profile in personal work; do
    echo "$profile" >"$HOME/.dotfiles-profile"
    run env REX_UNIT="$plain" bash "$FIXTURE/libexec/rex" restart
    [ "$status" -eq 0 ]
    [[ "$output" == *"Rex restarted on 1.0.1; server is ready."* ]]
  done

  # systemctl cat includes drop-ins from /etc, not only the home directory.
  run env REX_UNIT="$plain"$'\n# /etc/systemd/user/rex.service.d/network.conf\nExecStart=/x/rex server run --extra-listen tailnet://:7297' \
    bash "$FIXTURE/libexec/rex" restart
  [ "$status" -ne 0 ]
  [[ "$output" == *"tailnet listener did not answer"* ]]

  # An unreadable unit proves nothing.
  run bash "$FIXTURE/libexec/rex" restart
  [ "$status" -ne 0 ]

  # A VM that lost its listener drop-in must not pass as a desktop.
  for profile in server worker ""; do
    echo "$profile" >"$HOME/.dotfiles-profile"
    run env REX_UNIT="$plain" bash "$FIXTURE/libexec/rex" restart
    [ "$status" -ne 0 ]
    [[ "$output" == *"tailnet listener did not answer"* ]]
  done
}

@test "rex restart rejects unrelated available status as listener readiness" {
  stub_restart_rex
  export REX_SESSIONS='[]' \
    REX_STATUS='{"version":"1.0.1","other":{"state":"available"}}'

  run bash "$FIXTURE/libexec/rex" restart

  [ "$status" -ne 0 ]
  [[ "$output" == *"tailnet listener did not answer"* ]]
}

@test "rex restart accepts an available embedded Tailscale listener" {
  stub_restart_rex
  export REX_SESSIONS='[]' \
    REX_STATUS='{"version":"1.0.1","tailscale":{"https":{"state":"available","url":"https://worker.example.ts.net"}}}'

  run bash "$FIXTURE/libexec/rex" restart

  [ "$status" -eq 0 ]
  [[ "$output" == *"server and tailnet listener are ready"* ]]
}
