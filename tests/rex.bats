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
  cp "$REPO_ROOT/libexec/lib/artifacts.sh" "$FIXTURE/libexec/lib/"
  cat >"$FIXTURE/config/versions.env" <<'EOF'
REX_VERSION=1.0.1
REX_COMMIT=fd6318a2a8b1aeb29f554dc25d55aaaa8febbdb0
REX_RELEASE_BASE=https://example.test/rex/stable/fd6318a2a8b1aeb29f554dc25d55aaaa8febbdb0
REX_LINUX_AMD64_SHA256=placeholder
REX_LINUX_ARM64_SHA256=placeholder
EOF
  printf '#!/bin/sh\necho rex 1.0.1\n' >"$TEST_ROOT/archive/rex"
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
  [ "$($HOME/.local/bin/rex version)" = 'rex 1.0.1' ]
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
}

@test "Rex install replaces an older hand-installed binary and reports a pending restart" {
  make_old_rex

  run env ARTIFACT_ARCH=x86_64 bash "$FIXTURE/libexec/rex" install

  [ "$status" -eq 0 ]
  [ "$($HOME/.local/bin/rex version)" = 'rex 1.0.1' ]
  [[ "$output" == *"Rex restart pending: run make -C"* ]]
  [[ "$output" == *"rex-restart"* ]]
}

@test "Rex install skips macOS" {
  run env REX_TEST_OS=Darwin ARTIFACT_ARCH=arm64 bash "$FIXTURE/libexec/rex" install
  [ "$status" -eq 0 ]
  [[ "$output" == *"macOS is skipped"* ]]
  [ ! -e "$HOME/.local/bin/rex" ]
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
    printf '{"version":"%s"}\n' "${REX_API_VERSION:-1.0.1}" ;;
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

@test "rex restart refuses a stale version elsewhere in server status" {
  stub_restart_rex
  export REX_SESSIONS='[]' REX_API_VERSION=0.9.0

  run bash "$FIXTURE/libexec/rex" restart

  [ "$status" -ne 0 ]
  [[ "$output" == *"server version 1.0.1"* ]]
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
