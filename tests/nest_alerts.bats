#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
  TOOL="$HOME/.dotfiles/tools/nest-alerts"
  CONFIG="$XDG_CONFIG_HOME/nest-alerts"
  SEEN="$XDG_STATE_HOME/nest-alerts/seen"
  export CALLS="$TEST_ROOT/calls"
  mkdir -p "$HOME/.dotfiles/tools" "$HOME/.dotfiles/config" "$CONFIG"
  cp -R "$REPO_ROOT/tools/nest-alerts" "$TOOL"
  cp "$REPO_ROOT/config/versions.env" "$HOME/.dotfiles/config/"
  : >"$CALLS"
}

desktop_config() {
  printf 'NTFY_URL=https://mini.example.invalid:8444\nNTFY_TOKEN=tk_abc123\n' >"$CONFIG/desktop.env"
}

message() {
  jq -cn --arg id "$1" --argjson time "$2" --argjson priority "$3" --arg title "$4" --arg message "$5" \
    '{id: $id, time: $time, event: "message", topic: "doorbell", priority: $priority, title: $title, message: $message}'
}

stub_listener() {
  desktop_config
  export STREAM="$TEST_ROOT/stream"
  stub_command curl 'echo "curl $*" >>"$CALLS"; cat "$STREAM"'
  stub_command notify-send '[[ -z "${NOTIFY_FAIL:-}" ]] || exit 1; printf "%s|" "$@" >>"$CALLS"; echo >>"$CALLS"'
}

stub_server() {
  export STATUS_JSON='{"BackendState":"Running","CertDomains":["mini.example.invalid"],"Self":{"DNSName":"mini.example.invalid."}}'
  export SERVE_JSON='{}'
  stub_command docker 'echo "docker $*" >>"$CALLS"; [[ "$*" != *"token add"* ]] || echo "token tk_fromserver created for user desktop, never expires"'
  stub_command tailscale '
echo "tailscale $*" >>"$CALLS"
case "$*" in
  "status --json") printf "%s\n" "$STATUS_JSON" ;;
  "serve status --json") printf "%s\n" "$SERVE_JSON" ;;
esac'
  stub_command openssl 'echo secretvalue'
}

@test "nest-alerts shows a press as critical and remembers it" {
  stub_listener
  local now
  now="$(date +%s)"
  {
    echo '{"id":"open1","time":1,"event":"open","topic":"doorbell"}'
    message press1 "$now" 5 Doorbell 'Someone <b>pressed</b> it'
    message person1 "$now" 3 'Person at the door' 'Seen'
  } >"$STREAM"
  run bash "$TOOL/listen"
  [ "$status" -eq 0 ]
  grep -Fq -- '--urgency=critical|--|Doorbell|Someone &lt;b&gt;pressed&lt;/b&gt; it|' "$CALLS"
  grep -Fq -- '--urgency=normal|--|Person at the door|Seen|' "$CALLS"
  [ "$(tail -n 1 "$SEEN")" = person1 ]
  if grep -q 'tk_abc123' "$CALLS"; then return 1; fi

  : >"$STREAM"
  run bash "$TOOL/listen"
  grep -Fq 'doorbell/json?since=person1' "$CALLS"
}

@test "nest-alerts replays only missed presses after sleep" {
  stub_listener
  local old
  old="$(($(date +%s) - 3600))"
  {
    message person1 "$old" 3 'Person at the door' 'Seen'
    message press1 "$old" 5 Doorbell 'Pressed'
  } >"$STREAM"
  run bash "$TOOL/listen"
  [ "$status" -eq 0 ]
  [ "$(grep -c 'app-name' "$CALLS")" -eq 1 ]
  grep -Fq "|Missed: Doorbell|$(date -d "@$old" +%H:%M) · Pressed|" "$CALLS"
  [ "$(tail -n 1 "$SEEN")" = press1 ]
}

@test "nest-alerts shows a message once when ntfy resends it" {
  stub_listener
  local now i
  now="$(date +%s)"
  {
    message press1 "$now" 5 Doorbell 'Pressed'
    message person1 "$now" 3 'Person at the door' 'Seen'
  } >"$STREAM"
  run bash "$TOOL/listen"
  # ntfy leaves out only the last ID itself, so press1 comes again.
  {
    message press1 "$now" 5 Doorbell 'Pressed'
    message press2 "$now" 5 Doorbell 'Again'
  } >"$STREAM"
  run bash "$TOOL/listen"
  [ "$status" -eq 0 ]
  [ "$(grep -c '|Pressed|' "$CALLS")" -eq 1 ]
  [ "$(grep -c '|Again|' "$CALLS")" -eq 1 ]

  for i in {1..60}; do message "id$i" "$now" 3 Person 'Seen'; done >"$STREAM"
  run bash "$TOOL/listen"
  [ "$(wc -l <"$SEEN")" -eq 50 ]
  [ "$(tail -n 1 "$SEEN")" = id60 ]
}

@test "nest-alerts keeps a press for later when the popup fails" {
  stub_listener
  message press1 "$(date +%s)" 5 Doorbell 'Pressed' >"$STREAM"
  mkdir -p "${SEEN%/*}"
  echo before >"$SEEN"
  NOTIFY_FAIL=1 run bash "$TOOL/listen"
  [ "$status" -ne 0 ]
  [ "$(cat "$SEEN")" = before ]
}

@test "nest-alerts refuses a missing or plain HTTP server address" {
  stub_listener
  printf 'NTFY_URL=http://mini.example.invalid\nNTFY_TOKEN=tk_abc123\n' >"$CONFIG/desktop.env"
  run bash "$TOOL/listen"
  [ "$status" -eq 1 ]
  [ ! -s "$CALLS" ]
}

@test "nest-alerts server starts private containers and tailnet-only forwards" {
  stub_server
  run bash "$TOOL/server.sh" --apply
  [ "$status" -eq 0 ]
  grep -Fq 'up -d --wait' "$CALLS"
  grep -Fq 'ntfy access homeassistant doorbell read-write' "$CALLS"
  grep -Fq 'ntfy access desktop doorbell read-only' "$CALLS"
  grep -Fxq 'tailscale serve --bg --yes --tls-terminated-tcp=8443 tcp://127.0.0.1:8123' "$CALLS"
  grep -Fxq 'tailscale serve --bg --yes --tls-terminated-tcp=8444 tcp://127.0.0.1:8124' "$CALLS"
  grep -Fxq 'NTFY_URL=https://mini.example.invalid:8444' "$CONFIG/desktop.env"
  grep -Fxq 'NTFY_TOKEN=tk_fromserver' "$CONFIG/desktop.env"
  [ "$(stat -c %a "$CONFIG/desktop.env" 2>/dev/null || stat -f %Lp "$CONFIG/desktop.env")" = 600 ]
  if grep -Eq 'funnel|secretvalue' "$CALLS"; then return 1; fi
  if grep -E '^ +- [0-9.:]+$' "$TOOL/compose.yaml" | grep -v '127\.0\.0\.1:'; then return 1; fi

  # A second run keeps the secrets that Home Assistant and the desktop use.
  : >"$CALLS"
  run bash "$TOOL/server.sh" --apply
  [ "$status" -eq 0 ]
  if grep -Eq 'change-pass|token add' "$CALLS"; then return 1; fi
}

@test "nest-alerts server leaves another service on its port alone" {
  stub_server
  export SERVE_JSON='{"TCP":{"8443":{"HTTPS":true}}}'
  run bash "$TOOL/server.sh" --apply
  [ "$status" -eq 1 ]
  [[ "$output" == *'8443 already serves something else'* ]]
  if grep -Eq 'up -d|serve --bg' "$CALLS"; then return 1; fi
  [ ! -e "$CONFIG/server.env" ]
}

@test "nest-alerts checks change nothing" {
  stub_server
  run bash "$TOOL/server.sh" --check
  [ "$status" -eq 0 ]
  [[ "$output" == *'not installed'* ]]
  if grep -Eq 'up -d|serve --bg|user add' "$CALLS"; then return 1; fi

  stub_command systemctl 'echo "systemctl $*" >>"$CALLS"'
  stub_command notify-send 'exit 0'
  desktop_config
  run bash "$TOOL/desktop.sh" --check
  [ "$status" -eq 0 ]
  [[ "$output" == *'not installed'* ]]
  if grep -q systemctl "$CALLS"; then return 1; fi
}

@test "nest-alerts desktop installs its service only from the canonical checkout" {
  stub_command systemctl 'echo "systemctl $*" >>"$CALLS"'
  stub_command notify-send 'exit 0'
  desktop_config
  run bash "$REPO_ROOT/tools/nest-alerts/desktop.sh" --apply
  [ "$status" -eq 1 ]
  [ ! -s "$CALLS" ]
  run bash "$TOOL/desktop.sh" --apply
  [ "$status" -eq 0 ]
  cmp "$TOOL/systemd/nest-alerts.service" "$XDG_CONFIG_HOME/systemd/user/nest-alerts.service"
  grep -Fxq 'systemctl --user enable nest-alerts.service' "$CALLS"
}
