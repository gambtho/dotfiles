#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
  CHECKOUT="$HOME/.dotfiles"
  mkdir -p "$CHECKOUT/tools/lane-worker/systemd" "$CHECKOUT/tools/lane-worker/launchd"
  cp "$REPO_ROOT/tools/lane-worker/worker-health-timer.sh" "$CHECKOUT/tools/lane-worker/"
  cp "$REPO_ROOT/tools/lane-worker/worker-health.py" "$CHECKOUT/tools/lane-worker/"
  cp "$REPO_ROOT/tools/lane-worker/systemd/"* "$CHECKOUT/tools/lane-worker/systemd/"
  cp "$REPO_ROOT/tools/lane-worker/launchd/"* "$CHECKOUT/tools/lane-worker/launchd/"
  git init -q "$CHECKOUT"
  git -C "$CHECKOUT" config user.name Test
  git -C "$CHECKOUT" config user.email test@example.com
  git -C "$CHECKOUT" add tools
  git -C "$CHECKOUT" commit -qm fixture
  SCRIPT="$CHECKOUT/tools/lane-worker/worker-health-timer.sh"
  stub_command systemctl 'echo "$*" >>"$TEST_ROOT/systemctl-calls"; exit 0'
  stub_command launchctl 'echo "$*" >>"$TEST_ROOT/launchctl-calls"; exit 0'
}

@test "Linux apply installs and enables a thirty-minute worker health timer" {
  stub_command uname 'echo Linux'
  run env PATH="$STUB_BIN:/usr/bin:/bin" bash "$SCRIPT" --apply

  [ "$status" -eq 0 ]
  [ -f "$XDG_CONFIG_HOME/systemd/user/dotfiles-worker-health.service" ]
  [ -f "$XDG_CONFIG_HOME/systemd/user/dotfiles-worker-health.timer" ]
  [ -d "$XDG_STATE_HOME/dotfiles-worker-health" ]
  grep -Fq 'OnUnitActiveSec=30min' "$XDG_CONFIG_HOME/systemd/user/dotfiles-worker-health.timer"
  grep -Fq 'worker-health.py --timer' "$XDG_CONFIG_HOME/systemd/user/dotfiles-worker-health.service"
  grep -Fq "XDG_STATE_HOME=$XDG_STATE_HOME" "$XDG_CONFIG_HOME/systemd/user/dotfiles-worker-health.service"
  grep -Fq 'daemon-reload' "$TEST_ROOT/systemctl-calls"
  grep -Fq 'enable --now dotfiles-worker-health.timer' "$TEST_ROOT/systemctl-calls"
}

@test "Linux timer escapes systemd state-path metacharacters" {
  stub_command uname 'echo Linux'
  state_home="$HOME/state%Q\\literal\"quoted"

  run env XDG_STATE_HOME="$state_home" PATH="$STUB_BIN:/usr/bin:/bin" bash "$SCRIPT" --apply

  [ "$status" -eq 0 ]
  grep -Fq 'state%%Q\\literal\"quoted' "$XDG_CONFIG_HOME/systemd/user/dotfiles-worker-health.service"
  if command -v systemd-analyze >/dev/null 2>&1; then
    verify=$(systemd-analyze --user verify "$XDG_CONFIG_HOME/systemd/user/dotfiles-worker-health.service" 2>&1)
    [[ "$verify" != *"Invalid slot"* ]]
  fi
}

@test "macOS apply installs a thirty-minute launchd agent" {
  stub_command uname 'echo Darwin'

  run env PATH="$STUB_BIN:/usr/bin:/bin" bash "$SCRIPT" --apply

  [ "$status" -eq 0 ]
  plist="$HOME/Library/LaunchAgents/io.github.gambtho.dotfiles.worker-health.plist"
  [ -f "$plist" ]
  [ -d "$XDG_STATE_HOME/dotfiles-worker-health" ]
  grep -Fq '<integer>1800</integer>' "$plist"
  grep -Fq 'worker-health.py' "$plist"
  grep -Fq '<string>--timer</string>' "$plist"
  grep -Fq "$XDG_STATE_HOME" "$plist"
  enable_line=$(grep -n 'enable' "$TEST_ROOT/launchctl-calls" | head -1 | cut -d: -f1)
  bootstrap_line=$(grep -n 'bootstrap' "$TEST_ROOT/launchctl-calls" | head -1 | cut -d: -f1)
  [ "$enable_line" -lt "$bootstrap_line" ]
}

@test "timer check is read-only on this platform" {
  before=$(find "$HOME" -print | sort)

  run env PATH="$STUB_BIN:/usr/bin:/bin" bash "$SCRIPT" --check

  [ "$status" -eq 0 ]
  [ "$before" = "$(find "$HOME" -print | sort)" ]
  [[ "$output" == *"dry-run"* ]]
}

@test "Make exposes worker health, runtime advisory, and timer entry points" {
  run make -n -C "$REPO_ROOT" worker-health runtime-advisories worker-health-timer worker-health-timer-check

  [ "$status" -eq 0 ]
  [[ "$output" == *"worker-health.py"* ]]
  [[ "$output" == *"runtime-advisories.py"* ]]
  [[ "$output" == *"worker-health-timer.sh --apply"* ]]
  [[ "$output" == *"worker-health-timer.sh --check"* ]]
}

@test "timer apply refuses a linked implementation worktree" {
  primary="$TEST_ROOT/primary"
  mv "$CHECKOUT" "$primary"
  git -C "$primary" worktree add -q "$CHECKOUT" -b linked-timer-test HEAD
  [ -f "$CHECKOUT/.git" ]

  run env PATH="$STUB_BIN:/usr/bin:/bin" bash \
    "$CHECKOUT/tools/lane-worker/worker-health-timer.sh" --apply

  [ "$status" -ne 0 ]
  [[ "$output" == *"not a linked worktree"* ]]
}
