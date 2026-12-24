#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
  INSTALLER="$REPO_ROOT/tools/wsl-rex-forward/install.sh"
  CONFIG="$XDG_CONFIG_HOME/rex-forward"
  UNIT="$XDG_CONFIG_HOME/systemd/user/rex-forward@.service"
  export CALLS="$TEST_ROOT/calls" REX_FORWARD_OSRELEASE="$TEST_ROOT/osrelease" REX_FORWARD_SETTLE=0
  export STATUS_JSON='{"BackendState":"Running","MagicDNSSuffix":"tail.example.invalid","Peer":{
    "a":{"DNSName":"box.tail.example.invalid.","TailscaleIPs":["100.64.0.1","fd7a::1"]},
    "b":{"DNSName":"mac-rex.tail.example.invalid.","TailscaleIPs":["fd7a::2","100.64.0.2"]}}}'
  mkdir -p "$CONFIG"
  : >"$CALLS"
  echo 6.18.0-microsoft-standard-WSL2 >"$REX_FORWARD_OSRELEASE"
  stub_command tailscale 'printf "%s\n" "$STATUS_JSON"'
  stub_command socat 'exit 0'
  stub_command curl 'echo "curl $*" >>"$CALLS"; exit "${CURL_STATUS:-0}"'
  stub_command loginctl 'echo "loginctl $*" >>"$CALLS"; echo "${LINGER:-no}"'
  stub_command systemctl '
echo "$*" >>"$CALLS"
[[ "$*" != *is-active* ]] || exit "${ACTIVE_STATUS:-0}"
# Like systemd, fail for a template that is not installed yet.
[[ "$*" != *disable* || -e "$XDG_CONFIG_HOME/systemd/user/rex-forward@.service" ]]'
  printf '# mine\nbox 27301 server\r\nmac-rex  27302  app' >"$CONFIG/hosts"
}

@test "rex-forward sets up server and app hosts on localhost" {
  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  cmp "$REPO_ROOT/tools/wsl-rex-forward/systemd/rex-forward@.service" "$UNIT"
  grep -Fq 'bind=127.0.0.1' "$UNIT"
  grep -Fxq 'PORT=27301' "$CONFIG/box.env"
  grep -Fxq "TARGET=\"EXEC:$STUB_BIN/tailscale nc box.tail.example.invalid 7297\"" "$CONFIG/box.env"
  grep -Fq 'TARGET="OPENSSL:100.64.0.2:443,commonname=mac-rex.tail.example.invalid,snihost=mac-rex.tail.example.invalid,verify=1,' "$CONFIG/mac-rex.env"
  grep -Fxq -- '--user enable --quiet rex-forward@box.service' "$CALLS"
  [[ "$output" == *'box: got an answer on 127.0.0.1:27301'* ]]
  [[ "$output" == *'rex hosts add "mac-rex" http://127.0.0.1:27302'* ]]
  [[ "$output" == *'sudo loginctl enable-linger'* ]]
  if grep -q 'loginctl enable-linger' "$CALLS"; then return 1; fi
}

@test "rex-forward gives a Rex host a NoMachine forward beside it" {
  stub_command timeout 'echo "timeout $*" >>"$CALLS"; exit "${NX_STATUS:-0}"'
  printf 'box 27301 server\nbox 14000 nomachine\n' >"$CONFIG/hosts"
  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  grep -Fxq 'PORT=14000' "$CONFIG/box.nomachine.env"
  grep -Fxq "TARGET=\"EXEC:$STUB_BIN/tailscale nc box.tail.example.invalid 4000\"" "$CONFIG/box.nomachine.env"
  grep -Fq 7297 "$CONFIG/box.env"
  [[ "$output" == *'box: host 127.0.0.1, port 14000'* ]]
  [[ "$output" == *'rex hosts add "box" http://127.0.0.1:27301'* ]]
  [[ "$output" != *'rex hosts add "box.nomachine"'* ]]
  if grep -q 'curl.*14000' "$CALLS"; then return 1; fi

  printf 'box 14000 nomachine\n' >"$CONFIG/hosts"
  NX_STATUS=1 run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  [ ! -e "$CONFIG/box.env" ]
  [[ "$output" == *'box.nomachine: forward is up on 127.0.0.1:14000, but nothing answered'* ]]
  [[ "$output" != *'rex hosts add'* ]]
}

@test "rex-forward keeps a NoMachine forward apart from a similarly named host" {
  stub_command timeout 'exit 0'
  STATUS_JSON="${STATUS_JSON//mac-rex/box-nomachine}"
  printf 'box 14000 nomachine\nbox-nomachine 27301 server\n' >"$CONFIG/hosts"
  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  grep -Fxq 'PORT=14000' "$CONFIG/box.nomachine.env"
  grep -Fxq 'PORT=27301' "$CONFIG/box-nomachine.env"
}

@test "rex-forward reapply restarts only changed forwards" {
  bash "$INSTALLER" --apply
  : >"$CALLS"
  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  if grep -Eq -- '--user (disable|start)' "$CALLS"; then return 1; fi
  printf 'box 27309 server\nmac-rex 27302 app\n' >"$CONFIG/hosts"
  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  [ "$(grep -E -- '--user (disable|start)' "$CALLS")" = $'--user disable --now rex-forward@box.service\n--user start rex-forward@box.service' ]
}

@test "rex-forward removes dropped hosts and leaves other files alone" {
  bash "$INSTALLER" --apply
  echo 'PORT=1' >"$CONFIG/other.env"
  : >"$CONFIG/hosts"
  # Removal must work while the tailnet is down.
  stub_command tailscale 'exit 1'
  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  grep -Fxq -- '--user disable --now rex-forward@box.service' "$CALLS"
  [ ! -e "$CONFIG/box.env" ]
  [ ! -e "$CONFIG/mac-rex.env" ]
  [ -e "$CONFIG/other.env" ]
}

@test "rex-forward keeps every forward when the list cannot be read" {
  bash "$INSTALLER" --apply
  : >"$CALLS"
  stub_command tr 'exit 1'
  run bash "$INSTALLER" --apply
  [ "$status" -eq 1 ]
  [[ "$output" == *'cannot read'* ]]
  [ -e "$CONFIG/box.env" ]
  if grep -q disable "$CALLS"; then return 1; fi
}

@test "rex-forward disables a changed forward before writing its settings" {
  bash "$INSTALLER" --apply
  printf 'box 27309 server\nmac-rex 27302 app\n' >"$CONFIG/hosts"
  stub_command systemctl 'if [[ "$*" == *" disable "* ]]; then cp "$XDG_CONFIG_HOME/rex-forward/box.env" "$TEST_ROOT/at-stop"; exit 1; fi'
  run bash "$INSTALLER" --apply
  [ "$status" -ne 0 ]
  grep -Fxq 'PORT=27301' "$TEST_ROOT/at-stop"
  grep -Fxq 'PORT=27301' "$CONFIG/box.env"
}

@test "rex-forward refuses to run twice at once" {
  exec 8<"$CONFIG"
  flock -n 8
  run bash "$INSTALLER" --apply
  exec 8<&-
  [ "$status" -eq 1 ]
  [[ "$output" == *'another run is in progress'* ]]
  [ ! -e "$UNIT" ]
}

@test "rex-forward leaves a complete settings file when writing is cut short" {
  bash "$INSTALLER" --apply
  printf 'box 27309 server\nmac-rex 27302 app\n' >"$CONFIG/hosts"
  stub_command mv 'exit 1'
  run bash "$INSTALLER" --apply
  [ "$status" -ne 0 ]
  grep -Fxq 'PORT=27301' "$CONFIG/box.env"
  rm "$STUB_BIN/mv"
  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  grep -Fxq 'PORT=27309' "$CONFIG/box.env"
}

@test "rex-forward allows a host name that looks like another host's port" {
  STATUS_JSON="${STATUS_JSON//mac-rex/27301}"
  printf 'box 27301 server\n27301 27302 server\n' >"$CONFIG/hosts"
  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
}

@test "rex-forward check changes nothing" {
  run bash "$INSTALLER" --check
  [ "$status" -eq 0 ]
  [[ "$output" == *'would set up box on 127.0.0.1:27301'* ]]
  [ ! -e "$UNIT" ]
  [ ! -e "$CONFIG/box.env" ]
  if grep -Eq 'reload|stop|start|enable|disable|curl' "$CALLS"; then return 1; fi
}

@test "rex-forward rejects a bad list before changing anything" {
  local bad
  for bad in 'box 27301 server\nbox 27302 server' 'box 27301 server\nmac-rex 27301 app' \
    'box 80 server' 'box 99999 server' 'box 27301 ssh' 'box 14000 nomachine\nbox 14001 nomachine' 'gone 27301 server' '../x 27301 server' 'box 27301 server extra'; do
    printf 'mac-rex 27303 app\n%b\n' "$bad" >"$CONFIG/hosts"
    run bash "$INSTALLER" --apply
    [ "$status" -eq 1 ]
    [[ "$output" == *'hosts line'* ]]
    [ ! -e "$UNIT" ]
    [ ! -e "$CONFIG/mac-rex.env" ]
  done
}

@test "rex-forward refuses files it did not write" {
  echo 'PORT=1' >"$CONFIG/box.env"
  run bash "$INSTALLER" --apply
  [ "$status" -eq 1 ]
  [ "$(cat "$CONFIG/box.env")" = 'PORT=1' ]
  [ ! -e "$UNIT" ]
}

@test "rex-forward needs WSL, a tailnet sign-in and a host list" {
  STATUS_JSON='{"BackendState":"NeedsLogin"}' run bash "$INSTALLER" --apply
  [ "$status" -eq 1 ]
  [[ "$output" == *'sign in first'* ]]
  rm "$CONFIG/hosts"
  run bash "$INSTALLER" --apply
  [ "$status" -eq 1 ]
  [[ "$output" == *hosts.example* ]]
  run bash "$INSTALLER" --check
  [ "$status" -eq 0 ]
  echo 6.18.0-generic >"$REX_FORWARD_OSRELEASE"
  run bash "$INSTALLER" --check
  [ "$status" -eq 1 ]
  [[ "$output" == *'only for WSL'* ]]
}

@test "rex-forward tells an unreachable host from a failed forward" {
  CURL_STATUS=7 LINGER=yes run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *'nothing answered'* ]]
  [[ "$output" != *enable-linger* ]]
  ACTIVE_STATUS=3 run bash "$INSTALLER" --apply
  [ "$status" -eq 1 ]
  [[ "$output" == *'forward failed'* ]]
}

@test "rex-forward prefers Rex on Windows for its test" {
  stub_command rex.exe 'echo "rex $*" >>"$CALLS"'
  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  grep -Fq -- '-S http://127.0.0.1:27301 session list' "$CALLS"
  if grep -q curl "$CALLS"; then return 1; fi
}

@test "rex-forward stays opt-in" {
  if grep -rq 'rex-forward' "$REPO_ROOT/bin" "$REPO_ROOT/libexec"; then return 1; fi
}
