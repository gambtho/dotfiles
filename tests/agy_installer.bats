#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
  INSTALLER="$REPO_ROOT/ai/agy/install.sh"
  export AGY_CONFIG_DIR="$HOME/.gemini/antigravity-cli"
  export GEMINI_CONFIG_DIR="$HOME/.gemini/config"
}

@test "unsupported arguments are rejected" {
  run bash "$INSTALLER" --force
  [ "$status" -eq 2 ]
  [[ "$output" == *"Usage:"* ]]
}

@test "machine without agy or config directory is skipped cleanly" {
  run bash "$INSTALLER"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Antigravity CLI is not set up on this machine; skipping."* ]]
  [ ! -e "$AGY_CONFIG_DIR" ]
  [ ! -e "$GEMINI_CONFIG_DIR" ]
}

@test "with a bare environment, agy in ~/.local/bin is detected and configured" {
  mkdir -p "$HOME/.local/bin"
  printf '#!/bin/sh\nexit 0\n' >"$HOME/.local/bin/agy"
  chmod +x "$HOME/.local/bin/agy"

  run env -i HOME="$HOME" XDG_STATE_HOME="$XDG_STATE_HOME" PATH=/usr/bin:/bin \
    bash "$INSTALLER"

  [ "$status" -eq 0 ]
  [ -f "$AGY_CONFIG_DIR/settings.json" ]
  [ -x "$GEMINI_CONFIG_DIR/hooks/dotfiles-permission-guard.py" ]
  [ -f "$GEMINI_CONFIG_DIR/hooks.json" ]
}

@test "fresh install expands __HOME__, preserves auto gating, and sets private permissions" {
  mkdir -p "$AGY_CONFIG_DIR"

  run bash "$INSTALLER"

  [ "$status" -eq 0 ]
  [ ! -L "$AGY_CONFIG_DIR/settings.json" ]
  [ ! -L "$GEMINI_CONFIG_DIR/hooks.json" ]
  [ ! -L "$GEMINI_CONFIG_DIR/hooks/dotfiles-permission-guard.py" ]

  [ "$(stat -c '%a' "$AGY_CONFIG_DIR/settings.json")" = 600 ]
  [ "$(stat -c '%a' "$GEMINI_CONFIG_DIR/hooks.json")" = 600 ]
  [ "$(stat -c '%a' "$GEMINI_CONFIG_DIR/hooks/dotfiles-permission-guard.py")" = 755 ]

  jq -e '.enableTerminalSandbox == true' "$AGY_CONFIG_DIR/settings.json"
  jq -e --arg home "$HOME" '.permissions.deny | index("read_file(" + $home + "/.ssh)") != null' "$AGY_CONFIG_DIR/settings.json"
  jq -e --arg home "$HOME" '.permissions.allow | index("write_file(" + $home + "/.cache/uv)") != null' "$AGY_CONFIG_DIR/settings.json"
  jq -e '(.permissions.allow // []) | index("command(*)") == null' "$AGY_CONFIG_DIR/settings.json"
  jq -e '."dotfiles-permission-guard".PreToolUse[0].matcher == "run_command|read_file|write_file|edit_file"' "$GEMINI_CONFIG_DIR/hooks.json"
}

@test "install preserves unrelated settings and hooks and backs up modified files privately" {
  mkdir -p "$AGY_CONFIG_DIR" "$GEMINI_CONFIG_DIR"
  cat >"$AGY_CONFIG_DIR/settings.json" <<'JSON'
{
  "model": "Gemini 4 Neon (High)",
  "trustedWorkspaces": ["/tmp/project"],
  "enableTerminalSandbox": false,
  "permissions": {
    "allow": ["command(*)"]
  }
}
JSON
  cat >"$GEMINI_CONFIG_DIR/hooks.json" <<'JSON'
{
  "other-hook": {
    "Stop": [
      {
        "hooks": [{"type": "command", "command": "/bin/true"}]
      }
    ]
  }
}
JSON

  run bash "$INSTALLER"

  [ "$status" -eq 0 ]
  [[ "$output" == *"Backed up $AGY_CONFIG_DIR/settings.json to $XDG_STATE_HOME/dotfiles/agy-backups/settings.json.bak."* ]]
  [[ "$output" == *"Backed up $GEMINI_CONFIG_DIR/hooks.json to $XDG_STATE_HOME/dotfiles/agy-backups/hooks.json.bak."* ]]

  jq -e '.model == "Gemini 4 Neon (High)"' "$AGY_CONFIG_DIR/settings.json"
  jq -e '.trustedWorkspaces == ["/tmp/project"]' "$AGY_CONFIG_DIR/settings.json"
  jq -e '.enableTerminalSandbox == true' "$AGY_CONFIG_DIR/settings.json"
  jq -e '."other-hook".Stop[0].hooks[0].command == "/bin/true"' "$GEMINI_CONFIG_DIR/hooks.json"
  jq -e '."dotfiles-permission-guard".PreToolUse[0].hooks[0].type == "command"' "$GEMINI_CONFIG_DIR/hooks.json"

  [ "$(stat -c '%a' "$XDG_STATE_HOME/dotfiles/agy-backups")" = 700 ]
  local backup
  for backup in "$XDG_STATE_HOME/dotfiles/agy-backups"/*.bak.*; do
    [ -f "$backup" ]
    [ "$(stat -c '%a' "$backup")" = 600 ]
  done
}

@test "repeat run is idempotent even after agy-style JSON reformatting" {
  mkdir -p "$AGY_CONFIG_DIR"
  run bash "$INSTALLER"
  [ "$status" -eq 0 ]

  # Simulate agy normalizing whitespace / key order at startup.
  jq -c '{permissions, enableTerminalSandbox, "$schema"}' "$AGY_CONFIG_DIR/settings.json" >"$AGY_CONFIG_DIR/settings.tmp"
  mv "$AGY_CONFIG_DIR/settings.tmp" "$AGY_CONFIG_DIR/settings.json"
  local inode_settings inode_hooks
  inode_settings=$(stat -c '%i' "$AGY_CONFIG_DIR/settings.json")
  inode_hooks=$(stat -c '%i' "$GEMINI_CONFIG_DIR/hooks.json")

  run bash "$INSTALLER"

  [ "$status" -eq 0 ]
  [[ "$output" == *"up to date"* ]]
  [ "$(stat -c '%i' "$AGY_CONFIG_DIR/settings.json")" = "$inode_settings" ]
  [ "$(stat -c '%i' "$GEMINI_CONFIG_DIR/hooks.json")" = "$inode_hooks" ]
  [ ! -d "$XDG_STATE_HOME/dotfiles/agy-backups" ]
}

@test "check mode reports pending updates without writing" {
  mkdir -p "$AGY_CONFIG_DIR"

  run bash "$INSTALLER" --check

  [ "$status" -eq 0 ]
  [[ "$output" == *"[dry-run] Would update $AGY_CONFIG_DIR/settings.json"* ]]
  [[ "$output" == *"[dry-run] Would update $GEMINI_CONFIG_DIR/hooks/dotfiles-permission-guard.py"* ]]
  [[ "$output" == *"[dry-run] Would update $GEMINI_CONFIG_DIR/hooks.json"* ]]
  [ ! -e "$AGY_CONFIG_DIR/settings.json" ]
  [ ! -e "$GEMINI_CONFIG_DIR" ]
}

@test "malformed or non-object JSON targets are refused without modification" {
  mkdir -p "$AGY_CONFIG_DIR" "$GEMINI_CONFIG_DIR"
  printf '{broken\n' >"$AGY_CONFIG_DIR/settings.json"

  run bash "$INSTALLER"
  [ "$status" -ne 0 ]
  [[ "$output" == *"is not valid JSON"* ]]
  [ "$(cat "$AGY_CONFIG_DIR/settings.json")" = '{broken' ]
  [ ! -e "$GEMINI_CONFIG_DIR/hooks.json" ]

  printf '{}\n' >"$AGY_CONFIG_DIR/settings.json"
  printf '[]\n' >"$GEMINI_CONFIG_DIR/hooks.json"
  run bash "$INSTALLER"
  [ "$status" -ne 0 ]
  [[ "$output" == *"must contain a JSON object"* ]]
  [ "$(cat "$GEMINI_CONFIG_DIR/hooks.json")" = '[]' ]
}

@test "symlinked destination files are refused" {
  mkdir -p "$AGY_CONFIG_DIR" "$GEMINI_CONFIG_DIR"
  printf '{}\n' >"$TEST_ROOT/target.json"
  ln -s "$TEST_ROOT/target.json" "$AGY_CONFIG_DIR/settings.json"

  run bash "$INSTALLER"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Refusing to manage symlinked target"* ]]
  [ "$(cat "$TEST_ROOT/target.json")" = '{}' ]
}

@test "home directory with spaces quotes the hook command properly" {
  export HOME="$TEST_ROOT/home with spaces"
  export AGY_CONFIG_DIR="$HOME/.gemini/antigravity-cli"
  export GEMINI_CONFIG_DIR="$HOME/.gemini/config"
  mkdir -p "$AGY_CONFIG_DIR"

  run bash "$INSTALLER"

  [ "$status" -eq 0 ]
  local cmd
  cmd=$(jq -r '."dotfiles-permission-guard".PreToolUse[0].hooks[0].command' "$GEMINI_CONFIG_DIR/hooks.json")
  [ "$cmd" = "'$GEMINI_CONFIG_DIR/hooks/dotfiles-permission-guard.py'" ]
  jq -e --arg home "$HOME" '.permissions.deny | index("read_file(" + $home + "/.ssh)") != null' "$AGY_CONFIG_DIR/settings.json"
}
