#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
  FIXTURE="$TEST_ROOT/fixture"
  AGENT="$HOME/.pi/agent"
  mkdir -p "$FIXTURE/tools/lane-worker" "$FIXTURE/ai/pi/extensions" "$FIXTURE/ai/pi/agents" \
    "$FIXTURE/ai/pi/config" "$AGENT/bin" "$AGENT/install" \
    "$AGENT/extensions" "$AGENT/agents" \
    "$AGENT/extensions/pi-permission-system" "$XDG_STATE_HOME"
  cp "$REPO_ROOT/tools/lane-worker/worker-health.py" "$FIXTURE/tools/lane-worker/"
  for name in herdr-agent-state.ts herdr-prompt-state.ts rex-agent-state.ts lane-native-editor.ts lane-permissions.ts worktree-guard.ts; do
    : >"$FIXTURE/ai/pi/extensions/$name"
    ln -s "$FIXTURE/ai/pi/extensions/$name" "$AGENT/extensions/$name"
  done
  for name in rush smart inspector deep review; do
    : >"$FIXTURE/ai/pi/agents/$name.md"
    ln -s "$FIXTURE/ai/pi/agents/$name.md" "$AGENT/agents/$name.md"
  done
  : >"$FIXTURE/ai/pi/AGENTS.md"
  : >"$FIXTURE/ai/pi/keybindings.json"
  ln -s "$FIXTURE/ai/pi/AGENTS.md" "$AGENT/AGENTS.md"
  ln -s "$FIXTURE/ai/pi/keybindings.json" "$AGENT/keybindings.json"
  printf '%s\n' '{"permission":{"*":"ask"}}' >"$FIXTURE/ai/pi/config/permission-system.json"
  printf '%s\n' '{"permission":{"*":"ask"}}' >"$AGENT/extensions/pi-permission-system/config.json"

  cat >"$AGENT/bin/pi" <<'PI'
#!/usr/bin/env bash
if [[ "${1:-}" == --version ]]; then
  printf '%s\n' "${FAKE_PI_VERSION:-1.2.3}"
  exit 0
fi
exit 0
PI
  chmod +x "$AGENT/bin/pi"
  printf '%s\n' '{"kind":"pi-managed-install","schemaVersion":1,"layout":"releases-v1"}' \
    >"$AGENT/install/managed-install.json"
  printf '%s\n' 1.2.3 >"$AGENT/install/current-version"
  printf '%s\n' '{"github-copilot":{"type":"oauth","access":"secret-access","refresh":"secret-value","expires":9999999999999}}' >"$AGENT/auth.json"
  chmod 600 "$AGENT/auth.json"

  stub_command gh 'exit 0'
  stub_command systemctl '[[ "${1:-} ${2:-} ${3:-}" == "--user is-active --quiet" ]] || exit 0; exit 0'
  stub_command pgrep 'exit 1'
  stub_command node 'exit 0'
  ln -s /usr/bin/python3 "$STUB_BIN/python3"
  export WORKER_HEALTH_OS=Linux
  export WORKER_HEALTH_STATE_DIR="$XDG_STATE_HOME/dotfiles-worker-health"
  export WORKER_HEALTH_DISK_FLOOR_GIB=0
  SCRIPT="$FIXTURE/tools/lane-worker/worker-health.py"
}

teardown() {
  if [[ -n "${first_pid:-}" ]]; then
    : >"$TEST_ROOT/release-repair"
    kill "$first_pid" 2>/dev/null || true
    wait "$first_pid" 2>/dev/null || true
  fi
  if [ -s "$TEST_ROOT/repair-pid" ]; then
    repair_pid=$(cat "$TEST_ROOT/repair-pid")
    kill "$repair_pid" 2>/dev/null || true
  fi
}

json_status() {
  /usr/bin/python3 -c 'import json,sys; json.load(sys.stdin);' \
    <"$WORKER_HEALTH_STATE_DIR/worker-health.json"
}

@test "worker health reports every check and writes secret-free JSON" {
  run env PATH="$STUB_BIN:/usr/bin:/bin" /usr/bin/python3 "$SCRIPT"

  [ "$status" -eq 0 ]
  for check in pi-version pi-resources pi-repair pi-auth gh-auth herdr node-python disk; do
    [[ "$output" == *"ok $check"* ]]
  done
  [[ "$output" == *'"overall": "ok"'* ]]
  json_status
  ! grep -Fq 'secret-value' "$WORKER_HEALTH_STATE_DIR/worker-health.json"
  ! grep -Fq 'secret-value' <<<"$output"
}

@test "missing Rex extension participates in worker resource repair" {
  rm "$AGENT/extensions/rex-agent-state.ts"
  mkdir -p "$FIXTURE/ai/pi"
  cat >"$FIXTURE/ai/pi/install.sh" <<SH
#!/usr/bin/env bash
: >"$TEST_ROOT/repaired-rex"
ln -s "$FIXTURE/ai/pi/extensions/rex-agent-state.ts" "$AGENT/extensions/rex-agent-state.ts"
exit 0
SH
  chmod +x "$FIXTURE/ai/pi/install.sh"

  run env PATH="$STUB_BIN:/usr/bin:/bin" /usr/bin/python3 "$SCRIPT"

  [ "$status" -eq 0 ]
  [ -e "$TEST_ROOT/repaired-rex" ]
  [[ "$output" == *"repaired pi-repair"* ]]
}

@test "Pi version mismatch is reported but is not self-repaired" {
  printf '%s\n' 1.2.4 >"$AGENT/install/current-version"
  mkdir -p "$FIXTURE/ai/pi"
  cat >"$FIXTURE/ai/pi/install.sh" <<'SH'
#!/usr/bin/env bash
: >"$TEST_ROOT/repair-called"
exit 0
SH
  chmod +x "$FIXTURE/ai/pi/install.sh"

  run env PATH="$STUB_BIN:/usr/bin:/bin" /usr/bin/python3 "$SCRIPT"

  [ "$status" -eq 1 ]
  [[ "$output" == *"needs owner pi-version"* ]]
  [ ! -e "$TEST_ROOT/repair-called" ]
}

@test "missing Pi resources repair through the Pi-only installer while Pi is stopped" {
  rm "$AGENT/extensions/worktree-guard.ts"
  mkdir -p "$FIXTURE/ai/pi"
  cat >"$FIXTURE/ai/pi/install.sh" <<SH
#!/usr/bin/env bash
: >"$TEST_ROOT/repair-called"
ln -s "$FIXTURE/ai/pi/extensions/worktree-guard.ts" "$AGENT/extensions/worktree-guard.ts"
exit 0
SH
  chmod +x "$FIXTURE/ai/pi/install.sh"

  run env PATH="$STUB_BIN:/usr/bin:/bin" /usr/bin/python3 "$SCRIPT"

  [ "$status" -eq 0 ]
  [ -e "$TEST_ROOT/repair-called" ]
  [[ "$output" == *"repaired pi-repair"* ]]
  [[ "$output" == *"ok pi-resources"* ]]
}

@test "overlapping worker health runs leave one repair in progress" {
  rm "$AGENT/extensions/worktree-guard.ts"
  mkdir -p "$FIXTURE/ai/pi"
  cat >"$FIXTURE/ai/pi/install.sh" <<SH
#!/usr/bin/env bash
printf 'started\\n' >>"$TEST_ROOT/repair-calls"
for _ in \$(seq 1 100); do
  [ -e "$TEST_ROOT/release-repair" ] && break
  sleep 0.05
done
[ -e "$TEST_ROOT/release-repair" ] || exit 124
ln -sf "$FIXTURE/ai/pi/extensions/worktree-guard.ts" "$AGENT/extensions/worktree-guard.ts"
SH
  chmod +x "$FIXTURE/ai/pi/install.sh"

  env PATH="$STUB_BIN:/usr/bin:/bin" /usr/bin/python3 "$SCRIPT" >"$TEST_ROOT/first-health.out" 2>&1 &
  first_pid=$!
  for _ in $(seq 1 50); do
    [ -e "$TEST_ROOT/repair-calls" ] && break
    sleep 0.02
  done
  [ -e "$TEST_ROOT/repair-calls" ]

  run env PATH="$STUB_BIN:/usr/bin:/bin" /usr/bin/python3 "$SCRIPT"
  : >"$TEST_ROOT/release-repair"
  wait "$first_pid"
  first_pid=

  [ "$status" -eq 0 ]
  [[ "$output" == *"repair in progress"* ]]
  [ "$(wc -l <"$TEST_ROOT/repair-calls")" -eq 1 ]
}

@test "an interrupted worker health caller leaves the repair lock held" {
  rm "$AGENT/extensions/worktree-guard.ts"
  mkdir -p "$FIXTURE/ai/pi"
  cat >"$FIXTURE/ai/pi/install.sh" <<SH
#!/usr/bin/env bash
printf '%s\\n' "\$BASHPID" >"$TEST_ROOT/repair-pid"
printf 'started\\n' >>"$TEST_ROOT/repair-calls"
for _ in \$(seq 1 100); do
  [ -e "$TEST_ROOT/release-repair" ] && break
  sleep 0.05
done
[ -e "$TEST_ROOT/release-repair" ] || exit 124
ln -sf "$FIXTURE/ai/pi/extensions/worktree-guard.ts" "$AGENT/extensions/worktree-guard.ts"
SH
  chmod +x "$FIXTURE/ai/pi/install.sh"

  env PATH="$STUB_BIN:/usr/bin:/bin" /usr/bin/python3 "$SCRIPT" >"$TEST_ROOT/first-health.out" 2>&1 &
  first_pid=$!
  for _ in $(seq 1 50); do
    [ -e "$TEST_ROOT/repair-calls" ] && break
    sleep 0.02
  done
  [ -e "$TEST_ROOT/repair-calls" ]

  kill -KILL "$first_pid"
  wait "$first_pid" 2>/dev/null || true
  first_pid=
  run env PATH="$STUB_BIN:/usr/bin:/bin" /usr/bin/python3 "$SCRIPT"
  : >"$TEST_ROOT/release-repair"

  [ "$status" -eq 0 ]
  [[ "$output" == *"repair in progress"* ]]
  [ "$(wc -l <"$TEST_ROOT/repair-calls")" -eq 1 ]
}

@test "a detached repair still obeys the timeout after the caller exits" {
  rm "$AGENT/extensions/worktree-guard.ts"
  mkdir -p "$FIXTURE/ai/pi"
  cat >"$FIXTURE/ai/pi/install.sh" <<SH
#!/usr/bin/env bash
printf '%s\\n' "\$BASHPID" >"$TEST_ROOT/repair-pid"
printf 'started\\n' >>"$TEST_ROOT/repair-calls"
sleep 5
: >"$TEST_ROOT/late-repair"
SH
  chmod +x "$FIXTURE/ai/pi/install.sh"

  env WORKER_HEALTH_REPAIR_TIMEOUT=0.5 PATH="$STUB_BIN:/usr/bin:/bin" \
    /usr/bin/python3 "$SCRIPT" >"$TEST_ROOT/first-health.out" 2>&1 &
  first_pid=$!
  for _ in $(seq 1 50); do
    [ -e "$TEST_ROOT/repair-calls" ] && break
    sleep 0.02
  done
  [ -e "$TEST_ROOT/repair-calls" ]
  repair_pid=$(cat "$TEST_ROOT/repair-pid")

  kill -KILL "$first_pid"
  wait "$first_pid" 2>/dev/null || true
  first_pid=
  for _ in $(seq 1 40); do
    kill -0 "$repair_pid" 2>/dev/null || break
    sleep 0.02
  done

  ! kill -0 "$repair_pid" 2>/dev/null
  [ ! -e "$TEST_ROOT/late-repair" ]
}

@test "missing Pi resources are deferred while Pi is running" {
  rm "$AGENT/extensions/worktree-guard.ts"
  stub_command pgrep 'exit 0'
  mkdir -p "$FIXTURE/ai/pi"
  cat >"$FIXTURE/ai/pi/install.sh" <<'SH'
#!/usr/bin/env bash
: >"$TEST_ROOT/repair-called"
exit 0
SH
  chmod +x "$FIXTURE/ai/pi/install.sh"

  run env PATH="$STUB_BIN:/usr/bin:/bin" /usr/bin/python3 "$SCRIPT"

  [ "$status" -eq 1 ]
  [ ! -e "$TEST_ROOT/repair-called" ]
  [[ "$output" == *"deferred pi-repair"* ]]
}

@test "Pi RPC processes defer missing-link repair" {
  rm "$AGENT/extensions/worktree-guard.ts"
  stub_command pgrep 'case "$*" in *"(-rpc)?"*) exit 0 ;; *) exit 1 ;; esac'
  mkdir -p "$FIXTURE/ai/pi"
  cat >"$FIXTURE/ai/pi/install.sh" <<'SH'
#!/usr/bin/env bash
: >"$TEST_ROOT/repair-called"
exit 0
SH
  chmod +x "$FIXTURE/ai/pi/install.sh"

  run env PATH="$STUB_BIN:/usr/bin:/bin" /usr/bin/python3 "$SCRIPT"

  [ "$status" -eq 1 ]
  [ ! -e "$TEST_ROOT/repair-called" ]
  [[ "$output" == *"deferred pi-repair"* ]]
}

@test "Pi Node entrypoint defers missing-link repair" {
  rm "$AGENT/extensions/worktree-guard.ts"
  stub_command pgrep 'case "$*" in *pi-coding-agent*) exit 0 ;; *) exit 1 ;; esac'
  mkdir -p "$FIXTURE/ai/pi"
  cat >"$FIXTURE/ai/pi/install.sh" <<'SH'
#!/usr/bin/env bash
: >"$TEST_ROOT/repair-called"
exit 0
SH
  chmod +x "$FIXTURE/ai/pi/install.sh"

  run env PATH="$STUB_BIN:/usr/bin:/bin" /usr/bin/python3 "$SCRIPT"

  [ "$status" -eq 1 ]
  [ ! -e "$TEST_ROOT/repair-called" ]
  [[ "$output" == *"deferred pi-repair"* ]]
}

@test "empty permission rules are incomplete instead of matching" {
  printf '%s\n' '{}' >"$AGENT/extensions/pi-permission-system/config.json"

  run env PATH="$STUB_BIN:/usr/bin:/bin" /usr/bin/python3 "$SCRIPT"

  [ "$status" -eq 1 ]
  [[ "$output" == *"needs owner pi-resources"* ]]
}

@test "missing or malformed Copilot sign-in is needs owner" {
  printf '%s\n' '{"github-copilot":{"nonsense":"private-value"}}' >"$AGENT/auth.json"

  run env PATH="$STUB_BIN:/usr/bin:/bin" /usr/bin/python3 "$SCRIPT"

  [ "$status" -eq 1 ]
  [[ "$output" == *"needs owner pi-auth"* ]]
  ! grep -Fq private-value <<<"$output"
}

@test "missing authored source is not a healthy link" {
  rm "$FIXTURE/ai/pi/extensions/worktree-guard.ts"

  run env PATH="$STUB_BIN:/usr/bin:/bin" /usr/bin/python3 "$SCRIPT"

  [ "$status" -eq 1 ]
  [[ "$output" == *"needs owner pi-resources"* ]]
}

@test "a cyclic authored link is reported instead of crashing" {
  rm "$AGENT/extensions/worktree-guard.ts"
  ln -s "$AGENT/extensions/worktree-guard.ts" "$AGENT/extensions/worktree-guard.ts"

  run env PATH="$STUB_BIN:/usr/bin:/bin" /usr/bin/python3 "$SCRIPT"

  [ "$status" -eq 1 ]
  [[ "$output" == *"needs owner pi-resources"* ]]
  json_status
}

@test "oversized OAuth expiry is needs owner instead of crashing" {
  /usr/bin/python3 -c 'import json,sys; json.dump({"github-copilot":{"type":"oauth","access":"secret-access","refresh":"secret-refresh","expires":10**400}}, sys.stdout)' >"$AGENT/auth.json"

  run env PATH="$STUB_BIN:/usr/bin:/bin" /usr/bin/python3 "$SCRIPT"

  [ "$status" -eq 1 ]
  [[ "$output" == *"needs owner pi-auth"* ]]
  json_status
}

@test "failed gh auth is needs owner" {
  stub_command gh 'echo hidden-auth-detail >&2; exit 1'

  run env PATH="$STUB_BIN:/usr/bin:/bin" /usr/bin/python3 "$SCRIPT"

  [ "$status" -eq 1 ]
  [[ "$output" == *"needs owner gh-auth"* ]]
  ! grep -Fq hidden-auth-detail <<<"$output"
}

@test "legacy Herdr systemd unit is active" {
  stub_command systemctl '[[ "$*" == "--user is-active --quiet dotfiles-herdr.service" ]] || exit 3; exit 0'

  run env PATH="$STUB_BIN:/usr/bin:/bin" /usr/bin/python3 "$SCRIPT"

  [ "$status" -eq 0 ]
  [[ "$output" == *"ok herdr"* ]]
}

@test "lane-owned Herdr systemd unit is active" {
  stub_command systemctl 'case "$*" in "--user is-active --quiet dotfiles-herdr.service") exit 3 ;; "--user list-units --type=service --state=active --plain --no-legend lanes-herdr-*.service") printf "%s\n" "lanes-herdr-0123456789abcdef.service loaded active running lanes Herdr server" ;; *) exit 3 ;; esac'

  run env PATH="$STUB_BIN:/usr/bin:/bin" /usr/bin/python3 "$SCRIPT"

  [ "$status" -eq 0 ]
  [[ "$output" == *"ok herdr"* ]]
}

@test "malformed lane-owned Herdr unit is not active" {
  stub_command systemctl 'case "$*" in "--user is-active --quiet dotfiles-herdr.service") exit 3 ;; *) printf "%s\n" "lanes-herdr-1234.service loaded active running not a lane Herdr server" ;; esac'

  run env PATH="$STUB_BIN:/usr/bin:/bin" /usr/bin/python3 "$SCRIPT"

  [ "$status" -eq 1 ]
  [[ "$output" == *"needs owner herdr"* ]]
}

@test "inactive Herdr unit is needs owner" {
  stub_command systemctl 'exit 3'

  run env PATH="$STUB_BIN:/usr/bin:/bin" /usr/bin/python3 "$SCRIPT"

  [ "$status" -eq 1 ]
  [[ "$output" == *"needs owner herdr"* ]]
}

@test "legacy launchd Herdr job is active" {
  stub_command launchctl $'printf -- "1234\\t0\\tio.herdr.server\\n"'

  run env WORKER_HEALTH_OS=Darwin PATH="$STUB_BIN:/usr/bin:/bin" /usr/bin/python3 "$SCRIPT"

  [ "$status" -eq 0 ]
  [[ "$output" == *"ok herdr"* ]]
}

@test "lane-owned launchd Herdr job is active" {
  stub_command launchctl $'printf -- "1234\\t0\\tlanes.herdr.0123456789abcdef\\n"'

  run env WORKER_HEALTH_OS=Darwin PATH="$STUB_BIN:/usr/bin:/bin" /usr/bin/python3 "$SCRIPT"

  [ "$status" -eq 0 ]
  [[ "$output" == *"ok herdr"* ]]
}

@test "crashed launchd Herdr job is not active" {
  stub_command launchctl $'printf -- "-\\t78\\tio.herdr.server\\n"'

  run env WORKER_HEALTH_OS=Darwin PATH="$STUB_BIN:/usr/bin:/bin" /usr/bin/python3 "$SCRIPT"

  [ "$status" -eq 1 ]
  [[ "$output" == *"needs owner herdr"* ]]
}

@test "timer mode appends output to the selected state log" {
  run env PATH="$STUB_BIN:/usr/bin:/bin" /usr/bin/python3 "$SCRIPT" --timer

  [ "$status" -eq 0 ]
  [ -f "$WORKER_HEALTH_STATE_DIR/worker-health.log" ]
  grep -Fq 'ok pi-version' "$WORKER_HEALTH_STATE_DIR/worker-health.log"
}

@test "repair timeout kills installer descendants" {
  rm "$AGENT/extensions/worktree-guard.ts"
  mkdir -p "$FIXTURE/ai/pi"
  cat >"$FIXTURE/ai/pi/install.sh" <<'SH'
#!/usr/bin/env bash
(
  trap '' TERM
  exec >/dev/null 2>&1
  printf '%s\n' "$BASHPID" >"$TEST_ROOT/descendant.pid"
  : >"$TEST_ROOT/descendant-ready"
  sleep 1
  : >"$TEST_ROOT/late-descendant"
) &
sleep 5
SH
  chmod +x "$FIXTURE/ai/pi/install.sh"

  run env WORKER_HEALTH_REPAIR_TIMEOUT=0.2 PATH="$STUB_BIN:/usr/bin:/bin" \
    /usr/bin/python3 "$SCRIPT"

  [ "$status" -eq 1 ]
  [ -e "$TEST_ROOT/descendant-ready" ]
  descendant=$(cat "$TEST_ROOT/descendant.pid")
  for _ in $(seq 1 20); do
    kill -0 "$descendant" 2>/dev/null || break
    sleep 0.1
  done
  ! kill -0 "$descendant" 2>/dev/null
  [ ! -e "$TEST_ROOT/late-descendant" ]
}

@test "missing node or python3 on the lane PATH is needs owner" {
  rm "$STUB_BIN/node"

  run env PATH="$STUB_BIN" /usr/bin/python3 "$SCRIPT"

  [ "$status" -eq 1 ]
  [[ "$output" == *"needs owner node-python"* ]]
}

@test "disk below the fleet floor is needs owner" {
  run env WORKER_HEALTH_DISK_FLOOR_GIB=999999 PATH="$STUB_BIN:/usr/bin:/bin" \
    /usr/bin/python3 "$SCRIPT"

  [ "$status" -eq 1 ]
  [[ "$output" == *"needs owner disk"* ]]
}
