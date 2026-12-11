#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
  unset AGY_CLI_DISABLE_AUTO_UPDATE DOTFILES_PROFILE
  INSTALLER="$REPO_ROOT/ai/agy/install.sh"
  export AGY_CONFIG_DIR="$HOME/.gemini/antigravity-cli"
  export GEMINI_CONFIG_DIR="$HOME/.gemini/config"

  PAYLOADS="$TEST_ROOT/payloads"
  mkdir -p "$PAYLOADS"

  local pair os arch digest
  for pair in "linux x64" "linux arm64" "mac x64" "mac arm64"; do
    os=${pair% *}
    arch=${pair#* }
    mkdir -p "$TEST_ROOT/agy-$os-$arch"
    printf '#!/bin/sh\necho "native-agy %s %s disable=${AGY_CLI_DISABLE_AUTO_UPDATE:-unset}"\n' \
      "$os" "$arch" >"$TEST_ROOT/agy-$os-$arch/antigravity"
    chmod +x "$TEST_ROOT/agy-$os-$arch/antigravity"
    tar -czf "$PAYLOADS/agy_cli_${os}_${arch}.tar.gz" -C "$TEST_ROOT/agy-$os-$arch" antigravity
  done

  export AGY_VERSIONS_FILE="$TEST_ROOT/versions.env"
  cat >"$AGY_VERSIONS_FILE" <<EOF
AGY_VERSION=9.9.9
AGY_RELEASE_BASE=https://example.test/agy
AGY_LINUX_X64_SHA256=$(sha256sum "$PAYLOADS/agy_cli_linux_x64.tar.gz" | awk '{print $1}')
AGY_LINUX_ARM64_SHA256=$(sha256sum "$PAYLOADS/agy_cli_linux_arm64.tar.gz" | awk '{print $1}')
AGY_MAC_X64_SHA256=$(sha256sum "$PAYLOADS/agy_cli_mac_x64.tar.gz" | awk '{print $1}')
AGY_MAC_ARM64_SHA256=$(sha256sum "$PAYLOADS/agy_cli_mac_arm64.tar.gz" | awk '{print $1}')
EOF

  stub_command curl '
    set -euo pipefail
    url="" out=""
    while (($# > 0)); do
      case "$1" in
        --output)
          out="$2"
          shift 2
          ;;
        -*)
          shift
          ;;
        *)
          url="$1"
          shift
          ;;
      esac
    done
    printf "%s\n" "$url" >>"$PAYLOADS/downloads"
    asset="${url##*/}"
    cp "$PAYLOADS/$asset" "$out"
  '
  export PAYLOADS
}

file_stat() {
  python3 -c 'import os, stat, sys
st = os.stat(sys.argv[2])
print(format(stat.S_IMODE(st.st_mode), "o") if sys.argv[1] == "mode" else st.st_ino)' "$@"
}

@test "direct installer reports an unsupported Python before staging anything" {
  mkdir "$TEST_ROOT/old-python"
  printf 'import sys\nsys.version_info = (3, 8, 20)\n' >"$TEST_ROOT/old-python/sitecustomize.py"
  run env PYTHONPATH="$TEST_ROOT/old-python" bash "$INSTALLER"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Python 3.9 or newer is required"* ]]
  [ ! -e "$PAYLOADS/downloads" ]
  [ ! -e "$HOME/.gemini" ]
}

@test "unsupported arguments are rejected" {
  run bash "$INSTALLER" --force
  [ "$status" -eq 2 ]
  [[ "$output" == *"Usage:"* ]]
}

@test "worker profile without agy or config directory is skipped cleanly without download" {
  run env DOTFILES_PROFILE=worker bash "$INSTALLER"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Antigravity CLI is not set up on this machine; skipping."* ]]
  [ ! -e "$HOME/.local/bin/agy" ]
  [ ! -e "$AGY_CONFIG_DIR" ]
  [ ! -e "$GEMINI_CONFIG_DIR" ]
  [ ! -e "$PAYLOADS/downloads" ]

  printf 'worker\n' >"$HOME/.dotfiles-profile"
  run bash "$INSTALLER"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Antigravity CLI is not set up on this machine; skipping."* ]]
  [ ! -e "$PAYLOADS/downloads" ]
}

@test "non-worker profile with missing agy reports dry-run bootstrap in check mode without downloading" {
  run env ARTIFACT_OS=Linux ARTIFACT_ARCH=x86_64 bash "$INSTALLER" --check

  [ "$status" -eq 0 ]
  [[ "$output" == *"[dry-run] Would install Antigravity CLI 9.9.9 at $HOME/.local/bin/agy"* ]]
  [[ "$output" == *"[dry-run] Would update $AGY_CONFIG_DIR/settings.json"* ]]
  [ ! -e "$HOME/.local/bin/agy" ]
  [ ! -e "$HOME/.gemini" ]
  [ ! -e "$PAYLOADS/downloads" ]
}

@test "non-worker profile installs verified agy with background updates disabled and converges config" {
  run env ARTIFACT_OS=Linux ARTIFACT_ARCH=x86_64 bash "$INSTALLER"

  [ "$status" -eq 0 ]
  [[ "$output" == *"Antigravity CLI 9.9.9 installed at $HOME/.local/bin/agy (background updates disabled)."* ]]
  [ -x "$HOME/.local/bin/agy" ]
  [ -L "$HOME/.local/bin/agy" ]
  run env -i HOME="$HOME" PATH=/usr/bin:/bin "$HOME/.local/bin/agy"
  [ "$status" -eq 0 ]
  [ "$output" = "native-agy linux x64 disable=true" ]
  grep -qx 'https://example.test/agy/agy_cli_linux_x64.tar.gz' "$PAYLOADS/downloads"
  [ -f "$AGY_CONFIG_DIR/settings.json" ]
  [ -x "$GEMINI_CONFIG_DIR/hooks/dotfiles-permission-guard.py" ]
  [ -f "$GEMINI_CONFIG_DIR/hooks.json" ]
}

@test "managed agy upgrades on pin changes, is idempotent, repairs broken links, and does not downgrade" {
  local launcher="$HOME/.local/bin/agy" old current
  export ARTIFACT_OS=Linux ARTIFACT_ARCH=x86_64
  run bash "$INSTALLER"
  [ "$status" -eq 0 ]
  old=$(readlink "$launcher")

  printf '\nAGY_VERSION=9.10.0\n' >>"$AGY_VERSIONS_FILE"
  run bash "$INSTALLER" --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"Would upgrade Antigravity CLI 9.10.0"* ]]
  [ "$(readlink "$launcher")" = "$old" ]
  [ "$(wc -l <"$PAYLOADS/downloads")" -eq 1 ]

  run bash "$INSTALLER"
  [ "$status" -eq 0 ]
  current=$(readlink "$launcher")
  [[ "$current" == */9.10.0.*/agy ]]
  [ -x "$old" ]
  [ "$("$launcher")" = "native-agy linux x64 disable=true" ]
  run bash "$INSTALLER"
  [ "$status" -eq 0 ]
  [[ "$output" == *"9.10.0 is at the pin"* ]]

  printf '\nAGY_VERSION=9.9.9\n' >>"$AGY_VERSIONS_FILE"
  run bash "$INSTALLER"
  [ "$status" -eq 0 ]
  [[ "$output" == *"not downgrading to 9.9.9"* ]]
  [ "$(readlink "$launcher")" = "$current" ]
  [ "$(wc -l <"$PAYLOADS/downloads")" -eq 2 ]

  rm "$current"
  printf '\nAGY_VERSION=9.10.0\n' >>"$AGY_VERSIONS_FILE"
  run bash "$INSTALLER"
  [ "$status" -eq 0 ]
  [ -x "$launcher" ]
  [ "$(readlink "$launcher")" != "$current" ]
  [ "$(wc -l <"$PAYLOADS/downloads")" -eq 3 ]
}

@test "bootstrap selects matching asset for Linux arm64 and macOS architectures and rejects unsupported platform" {
  local case_spec os arch tag
  for case_spec in \
    "Linux aarch64 linux arm64" \
    "Darwin x86_64 mac x64" \
    "Darwin arm64 mac arm64"; do
    read -r os arch tag <<<"$case_spec"
    rm -f "$HOME/.local/bin/agy" "$PAYLOADS/downloads"
    run env ARTIFACT_OS="$os" ARTIFACT_ARCH="$arch" bash "$INSTALLER"
    [ "$status" -eq 0 ]
    [ "$("$HOME/.local/bin/agy")" = "native-agy $tag disable=true" ]
  done

  rm -f "$HOME/.local/bin/agy" "$PAYLOADS/downloads"
  run env ARTIFACT_OS=Linux ARTIFACT_ARCH=ppc64le bash "$INSTALLER"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Unsupported platform"* ]]
  [ ! -e "$HOME/.local/bin/agy" ]
}

@test "bootstrap checksum mismatch fails cleanly before publishing agy or settings" {
  printf 'tampered\n' >>"$PAYLOADS/agy_cli_linux_x64.tar.gz"

  run env ARTIFACT_OS=Linux ARTIFACT_ARCH=x86_64 bash "$INSTALLER"

  [ "$status" -ne 0 ]
  [[ "$output" == *"checksum mismatch"* ]]
  [ ! -e "$HOME/.local/bin/agy" ]
  [ ! -e "$AGY_CONFIG_DIR/settings.json" ]
}

@test "existing agy binary is reused without downloading or overwriting" {
  mkdir -p "$HOME/.local/bin"
  printf '#!/bin/sh\necho existing-agy\n' >"$HOME/.local/bin/agy"
  chmod +x "$HOME/.local/bin/agy"

  run env ARTIFACT_OS=Linux ARTIFACT_ARCH=x86_64 bash "$INSTALLER"

  [ "$status" -eq 0 ]
  [ "$("$HOME/.local/bin/agy")" = "existing-agy" ]
  [ ! -e "$PAYLOADS/downloads" ]
  [ -f "$AGY_CONFIG_DIR/settings.json" ]
}

@test "with a bare environment, existing agy in ~/.local/bin is detected and configured" {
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
  mkdir -p "$AGY_CONFIG_DIR" "$HOME/.local/bin"
  printf '#!/bin/sh\nexit 0\n' >"$HOME/.local/bin/agy"
  chmod +x "$HOME/.local/bin/agy"

  run bash "$INSTALLER"

  [ "$status" -eq 0 ]
  [ ! -L "$AGY_CONFIG_DIR/settings.json" ]
  [ ! -L "$GEMINI_CONFIG_DIR/hooks.json" ]
  [ ! -L "$GEMINI_CONFIG_DIR/hooks/dotfiles-permission-guard.py" ]

  [ "$(file_stat mode "$AGY_CONFIG_DIR/settings.json")" = 600 ]
  [ "$(file_stat mode "$GEMINI_CONFIG_DIR/hooks.json")" = 600 ]
  [ "$(file_stat mode "$GEMINI_CONFIG_DIR/hooks/dotfiles-permission-guard.py")" = 755 ]

  jq -e '.enableTerminalSandbox == true' "$AGY_CONFIG_DIR/settings.json"
  jq -e --arg home "$HOME" '.permissions.deny | index("read_file(" + $home + "/.ssh)") != null' "$AGY_CONFIG_DIR/settings.json"
  jq -e --arg home "$HOME" '.permissions.allow | index("write_file(" + $home + "/.cache/uv)") != null' "$AGY_CONFIG_DIR/settings.json"
  jq -e '(.permissions.allow // []) | index("command(*)") == null' "$AGY_CONFIG_DIR/settings.json"
  jq -e '."dotfiles-permission-guard".PreToolUse[0].matcher == "run_command|read_file|write_file|edit_file"' "$GEMINI_CONFIG_DIR/hooks.json"
}

@test "install preserves unrelated settings and hooks and backs up modified files privately" {
  mkdir -p "$AGY_CONFIG_DIR" "$GEMINI_CONFIG_DIR" "$HOME/.local/bin"
  printf '#!/bin/sh\nexit 0\n' >"$HOME/.local/bin/agy"
  chmod +x "$HOME/.local/bin/agy"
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

  [ "$(file_stat mode "$XDG_STATE_HOME/dotfiles/agy-backups")" = 700 ]
  local backup
  for backup in "$XDG_STATE_HOME/dotfiles/agy-backups"/*.bak.*; do
    [ -f "$backup" ]
    [ "$(file_stat mode "$backup")" = 600 ]
  done
}

@test "repeat run is idempotent even after agy-style JSON reformatting" {
  mkdir -p "$AGY_CONFIG_DIR" "$HOME/.local/bin"
  printf '#!/bin/sh\nexit 0\n' >"$HOME/.local/bin/agy"
  chmod +x "$HOME/.local/bin/agy"
  run bash "$INSTALLER"
  [ "$status" -eq 0 ]

  # Simulate agy normalizing whitespace / key order at startup while preserving 0600.
  jq -c '{permissions, enableTerminalSandbox, "$schema"}' "$AGY_CONFIG_DIR/settings.json" >"$AGY_CONFIG_DIR/settings.tmp"
  mv "$AGY_CONFIG_DIR/settings.tmp" "$AGY_CONFIG_DIR/settings.json"
  chmod 0600 "$AGY_CONFIG_DIR/settings.json"
  local inode_settings inode_hooks
  inode_settings=$(file_stat inode "$AGY_CONFIG_DIR/settings.json")
  inode_hooks=$(file_stat inode "$GEMINI_CONFIG_DIR/hooks.json")

  run bash "$INSTALLER"

  [ "$status" -eq 0 ]
  [[ "$output" == *"up to date"* ]]
  [ "$(file_stat inode "$AGY_CONFIG_DIR/settings.json")" = "$inode_settings" ]
  [ "$(file_stat inode "$GEMINI_CONFIG_DIR/hooks.json")" = "$inode_hooks" ]
  [ ! -d "$XDG_STATE_HOME/dotfiles/agy-backups" ]
}

@test "check mode reports pending updates without writing" {
  mkdir -p "$AGY_CONFIG_DIR" "$HOME/.local/bin"
  printf '#!/bin/sh\nexit 0\n' >"$HOME/.local/bin/agy"
  chmod +x "$HOME/.local/bin/agy"

  run bash "$INSTALLER" --check

  [ "$status" -eq 0 ]
  [[ "$output" == *"[dry-run] Would update $AGY_CONFIG_DIR/settings.json"* ]]
  [[ "$output" == *"[dry-run] Would update $GEMINI_CONFIG_DIR/hooks/dotfiles-permission-guard.py"* ]]
  [[ "$output" == *"[dry-run] Would update $GEMINI_CONFIG_DIR/hooks.json"* ]]
  [ ! -e "$AGY_CONFIG_DIR/settings.json" ]
  [ ! -e "$GEMINI_CONFIG_DIR" ]
}

@test "malformed or non-object JSON targets are refused without modification" {
  mkdir -p "$AGY_CONFIG_DIR" "$GEMINI_CONFIG_DIR" "$HOME/.local/bin"
  printf '#!/bin/sh\nexit 0\n' >"$HOME/.local/bin/agy"
  chmod +x "$HOME/.local/bin/agy"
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
  mkdir -p "$AGY_CONFIG_DIR" "$GEMINI_CONFIG_DIR" "$HOME/.local/bin"
  printf '#!/bin/sh\nexit 0\n' >"$HOME/.local/bin/agy"
  chmod +x "$HOME/.local/bin/agy"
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
  mkdir -p "$AGY_CONFIG_DIR" "$HOME/.local/bin"
  printf '#!/bin/sh\nexit 0\n' >"$HOME/.local/bin/agy"
  chmod +x "$HOME/.local/bin/agy"

  run bash "$INSTALLER"

  [ "$status" -eq 0 ]
  local cmd
  cmd=$(jq -r '."dotfiles-permission-guard".PreToolUse[0].hooks[0].command' "$GEMINI_CONFIG_DIR/hooks.json")
  [ "$cmd" = "'$GEMINI_CONFIG_DIR/hooks/dotfiles-permission-guard.py'" ]
  jq -e --arg home "$HOME" '.permissions.deny | index("read_file(" + $home + "/.ssh)") != null' "$AGY_CONFIG_DIR/settings.json"
}

@test "install preserves local deny and ask rules while dropping blanket command allow" {
  mkdir -p "$AGY_CONFIG_DIR" "$HOME/.local/bin"
  printf '#!/bin/sh\nexit 0\n' >"$HOME/.local/bin/agy"
  chmod +x "$HOME/.local/bin/agy"
  cat >"$AGY_CONFIG_DIR/settings.json" <<'JSON'
{
  "enableTerminalSandbox": true,
  "permissions": {
    "deny": ["command(local-deny)"],
    "ask": ["command(local-ask)"],
    "allow": ["command(*)"]
  }
}
JSON

  run bash "$INSTALLER"
  [ "$status" -eq 0 ]
  jq -e '.permissions.deny | index("command(local-deny)") != null' "$AGY_CONFIG_DIR/settings.json"
  jq -e '.permissions.deny | index("command(sudo)") != null' "$AGY_CONFIG_DIR/settings.json"
  jq -e '.permissions.ask | index("command(local-ask)") != null' "$AGY_CONFIG_DIR/settings.json"
  jq -e '(.permissions.allow // []) | index("command(*)") == null' "$AGY_CONFIG_DIR/settings.json"

  run bash "$INSTALLER"
  [ "$status" -eq 0 ]
  [[ "$output" == *"up to date"* ]]
}

@test "numeric enableTerminalSandbox is treated as drift and repaired to boolean true" {
  mkdir -p "$AGY_CONFIG_DIR" "$HOME/.local/bin"
  printf '#!/bin/sh\nexit 0\n' >"$HOME/.local/bin/agy"
  chmod +x "$HOME/.local/bin/agy"
  run bash "$INSTALLER"
  [ "$status" -eq 0 ]

  jq '.enableTerminalSandbox = 1' "$AGY_CONFIG_DIR/settings.json" >"$AGY_CONFIG_DIR/settings.tmp"
  mv "$AGY_CONFIG_DIR/settings.tmp" "$AGY_CONFIG_DIR/settings.json"

  run bash "$INSTALLER" --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"[dry-run] Would update $AGY_CONFIG_DIR/settings.json"* ]]

  run bash "$INSTALLER"
  [ "$status" -eq 0 ]
  jq -e '(.enableTerminalSandbox | type) == "boolean" and .enableTerminalSandbox == true' "$AGY_CONFIG_DIR/settings.json"
}

@test "mode-only drift on JSON targets is reported in check and fixed without rewriting or backup" {
  mkdir -p "$AGY_CONFIG_DIR" "$HOME/.local/bin"
  printf '#!/bin/sh\nexit 0\n' >"$HOME/.local/bin/agy"
  chmod +x "$HOME/.local/bin/agy"
  run bash "$INSTALLER"
  [ "$status" -eq 0 ]

  chmod 0644 "$AGY_CONFIG_DIR/settings.json" "$GEMINI_CONFIG_DIR/hooks.json"
  local inode_settings inode_hooks
  inode_settings=$(file_stat inode "$AGY_CONFIG_DIR/settings.json")
  inode_hooks=$(file_stat inode "$GEMINI_CONFIG_DIR/hooks.json")

  run bash "$INSTALLER" --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"[dry-run] Would fix permissions on $AGY_CONFIG_DIR/settings.json (0600)"* ]]
  [[ "$output" == *"[dry-run] Would fix permissions on $GEMINI_CONFIG_DIR/hooks.json (0600)"* ]]

  run bash "$INSTALLER"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Fixed permissions on $AGY_CONFIG_DIR/settings.json"* ]]
  [[ "$output" == *"Fixed permissions on $GEMINI_CONFIG_DIR/hooks.json"* ]]
  [ "$(file_stat mode "$AGY_CONFIG_DIR/settings.json")" = 600 ]
  [ "$(file_stat mode "$GEMINI_CONFIG_DIR/hooks.json")" = 600 ]
  [ "$(file_stat inode "$AGY_CONFIG_DIR/settings.json")" = "$inode_settings" ]
  [ "$(file_stat inode "$GEMINI_CONFIG_DIR/hooks.json")" = "$inode_hooks" ]
  [ ! -d "$XDG_STATE_HOME/dotfiles/agy-backups" ]
}

@test "same-second repeated overwrites create distinct exclusive backups" {
  mkdir -p "$AGY_CONFIG_DIR" "$HOME/.local/bin"
  printf '#!/bin/sh\nexit 0\n' >"$HOME/.local/bin/agy"
  chmod +x "$HOME/.local/bin/agy"

  mkdir "$TEST_ROOT/clock"
  cat >"$TEST_ROOT/clock/sitecustomize.py" <<'PY'
import datetime

class FixedClock(datetime.datetime):
    @classmethod
    def now(cls, tz=None):
        return cls(2026, 1, 2, 3, 4, 5, tzinfo=tz)

datetime.datetime = FixedClock
PY
  local first='{"enableTerminalSandbox": false}'
  local second='{"enableTerminalSandbox": false, "marker": "second"}'
  printf '%s\n' "$first" >"$AGY_CONFIG_DIR/settings.json"
  run env PYTHONPATH="$TEST_ROOT/clock" bash "$INSTALLER"
  [ "$status" -eq 0 ]

  printf '%s\n' "$second" >"$AGY_CONFIG_DIR/settings.json"
  run env PYTHONPATH="$TEST_ROOT/clock" bash "$INSTALLER"
  [ "$status" -eq 0 ]

  local backup="$XDG_STATE_HOME/dotfiles/agy-backups/settings.json.bak.20260102-030405"
  cmp "$backup" <(printf '%s\n' "$first")
  cmp "$backup.1" <(printf '%s\n' "$second")
}

@test "non-regular target such as FIFO is refused before opening" {
  mkdir -p "$AGY_CONFIG_DIR" "$HOME/.local/bin"
  printf '#!/bin/sh\nexit 0\n' >"$HOME/.local/bin/agy"
  chmod +x "$HOME/.local/bin/agy"
  mkfifo "$AGY_CONFIG_DIR/settings.json"

  run bash "$INSTALLER"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Refusing to manage non-regular target"* ]]
}

@test "bootstrap refuses directory or directory symlink at agy destination" {
  mkdir -p "$HOME/.local/bin/agy"
  run env ARTIFACT_OS=Linux ARTIFACT_ARCH=x86_64 bash "$INSTALLER"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Refusing to publish over a directory"* ]]
  [ ! -e "$PAYLOADS/downloads" ]

  rmdir "$HOME/.local/bin/agy"
  mkdir -p "$TEST_ROOT/real-dir"
  ln -s "$TEST_ROOT/real-dir" "$HOME/.local/bin/agy"
  run env ARTIFACT_OS=Linux ARTIFACT_ARCH=x86_64 bash "$INSTALLER"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Refusing to publish over a directory"* ]]
  [ ! -e "$PAYLOADS/downloads" ]
}

@test "bootstrap does not expose agy binary when policy convergence fails" {
  mkdir -p "$AGY_CONFIG_DIR"
  printf '{broken\n' >"$AGY_CONFIG_DIR/settings.json"

  run env ARTIFACT_OS=Linux ARTIFACT_ARCH=x86_64 bash "$INSTALLER"
  [ "$status" -ne 0 ]
  [[ "$output" == *"is not valid JSON"* ]]
  [ ! -e "$HOME/.local/bin/agy" ]
}

@test "bootstrap does not overwrite an agy binary created concurrently during download" {
  stub_command curl '
    set -euo pipefail
    url="" out=""
    while (($# > 0)); do
      case "$1" in
        --output)
          out="$2"
          shift 2
          ;;
        -*)
          shift
          ;;
        *)
          url="$1"
          shift
          ;;
      esac
    done
    mkdir -p "$HOME/.local/bin" "$TEST_ROOT/lane-worker"
    printf "#!/bin/sh\necho lane-worker-agy\n" >"$TEST_ROOT/lane-worker/agy"
    chmod +x "$TEST_ROOT/lane-worker/agy"
    ln -s "$TEST_ROOT/lane-worker/agy" "$HOME/.local/bin/agy"
    asset="${url##*/}"
    cp "$PAYLOADS/$asset" "$out"
  '

  run env ARTIFACT_OS=Linux ARTIFACT_ARCH=x86_64 bash "$INSTALLER"
  [ "$status" -eq 0 ]
  [[ "$output" == *"already exists at $HOME/.local/bin/agy; leaving it untouched"* ]]
  [ -L "$HOME/.local/bin/agy" ]
  [ "$("$HOME/.local/bin/agy")" = "lane-worker-agy" ]
}

@test "host upgrade preserves another writer's launcher published before it acquires the lock" {
  local bin="$HOME/.local/bin/agy"
  local old="$HOME/.local/share/dotfiles/agy/0.0.1.old/agy"
  mkdir -p "${bin%/*}" "${old%/*}" "$TEST_ROOT/competing-publish"
  ln -s "$old" "$bin"
  export FIXTURE_EXTERNAL="$TEST_ROOT/competing-publish/agy"
  printf '#!/bin/sh\necho external-agy\n' >"$FIXTURE_EXTERNAL"
  chmod +x "$FIXTURE_EXTERNAL"
  cat >"$TEST_ROOT/competing-publish/sitecustomize.py" <<'PY'
import fcntl
import os
import subprocess
import sys

flock = fcntl.flock

def publish_first(fd, operation):
    if sys.argv[0].endswith("/agy-launcher.py") and sys.argv[1] == "publish":
        env = dict(os.environ)
        del env["PYTHONPATH"]
        subprocess.run([sys.executable, *sys.argv[:4], env["FIXTURE_EXTERNAL"]],
                       env=env, check=True, timeout=10)
    return flock(fd, operation)

fcntl.flock = publish_first
PY
  run env PYTHONPATH="$TEST_ROOT/competing-publish" ARTIFACT_OS=Linux ARTIFACT_ARCH=x86_64 bash "$INSTALLER"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Antigravity CLI destination changed during install"* ]]
  [ "$(readlink "$bin")" = "$FIXTURE_EXTERNAL" ]
  [ "$("$bin")" = "external-agy" ]
  [ -z "$(find "$HOME/.local/share/dotfiles/agy" -name '9.9.9.*')" ]
}

@test "worker profile file wins over an inherited non-worker DOTFILES_PROFILE" {
  printf 'worker\n' >"$HOME/.dotfiles-profile"
  run env DOTFILES_PROFILE=personal bash "$INSTALLER"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Antigravity CLI is not set up on this machine; skipping."* ]]
  [ ! -e "$HOME/.local/bin/agy" ]
  [ ! -e "$PAYLOADS/downloads" ]
}

@test "concurrent non-runnable destination fails with repair advice without overwriting" {
  stub_command curl '
    set -euo pipefail
    url="" out=""
    while (($# > 0)); do
      case "$1" in
        --output)
          out="$2"
          shift 2
          ;;
        -*)
          shift
          ;;
        *)
          url="$1"
          shift
          ;;
      esac
    done
    mkdir -p "$HOME/.local/bin"
    ln -s "$TEST_ROOT/missing-target" "$HOME/.local/bin/agy"
    asset="${url##*/}"
    cp "$PAYLOADS/$asset" "$out"
  '

  run env ARTIFACT_OS=Linux ARTIFACT_ARCH=x86_64 bash "$INSTALLER"
  [ "$status" -ne 0 ]
  [[ "$output" == *"is not a runnable executable; remove or repair"* ]]
  [ -L "$HOME/.local/bin/agy" ]
  [ "$(readlink "$HOME/.local/bin/agy")" = "$TEST_ROOT/missing-target" ]
}

@test "disabling dotfiles-permission-guard in hooks.json is preserved across runs" {
  mkdir -p "$AGY_CONFIG_DIR" "$HOME/.local/bin"
  printf '#!/bin/sh\nexit 0\n' >"$HOME/.local/bin/agy"
  chmod +x "$HOME/.local/bin/agy"
  run bash "$INSTALLER"
  [ "$status" -eq 0 ]

  jq '."dotfiles-permission-guard".enabled = false' "$GEMINI_CONFIG_DIR/hooks.json" >"$GEMINI_CONFIG_DIR/hooks.tmp"
  mv "$GEMINI_CONFIG_DIR/hooks.tmp" "$GEMINI_CONFIG_DIR/hooks.json"
  chmod 0600 "$GEMINI_CONFIG_DIR/hooks.json"

  run bash "$INSTALLER" --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"up to date"* ]]

  run bash "$INSTALLER"
  [ "$status" -eq 0 ]
  [[ "$output" == *"up to date"* ]]
  jq -e '."dotfiles-permission-guard".enabled == false' "$GEMINI_CONFIG_DIR/hooks.json"
}

@test "a concurrent apply cannot reuse the registry before the first apply commits or rolls back" {
  mkdir -p "$AGY_CONFIG_DIR" "$HOME/.local/bin" "$TEST_ROOT/overlap"
  printf '#!/bin/sh\nexit 0\n' >"$HOME/.local/bin/agy"
  chmod +x "$HOME/.local/bin/agy"
  printf '{}\n' >"$AGY_CONFIG_DIR/settings.json"
  cat >"$TEST_ROOT/overlap/sitecustomize.py" <<'PY'
import os
import subprocess
from pathlib import Path

replace = os.replace

def try_second_apply(src, dest):
    if Path(dest).name == "settings.json":
        env = dict(os.environ)
        del env["PYTHONPATH"]
        result = subprocess.run(["bash", env["FIXTURE_INSTALLER"]], env=env,
                                capture_output=True, text=True, timeout=10)
        assert result.returncode != 0, result.stdout
        assert "Another Antigravity configuration apply is running" in result.stderr, result.stderr
        raise OSError("fixture settings publication failure after blocked apply")
    return replace(src, dest)

os.replace = try_second_apply
PY
  run env PYTHONPATH="$TEST_ROOT/overlap" FIXTURE_INSTALLER="$INSTALLER" bash "$INSTALLER"
  [ "$status" -ne 0 ]
  [[ "$output" == *"fixture settings publication failure after blocked apply"* ]]
  [ ! -e "$GEMINI_CONFIG_DIR/hooks.json" ]
  [ "$(<"$AGY_CONFIG_DIR/settings.json")" = '{}' ]

  run bash "$INSTALLER"
  [ "$status" -eq 0 ]
  jq -e '.enableTerminalSandbox' "$AGY_CONFIG_DIR/settings.json"
  jq -e '."dotfiles-permission-guard".PreToolUse' "$GEMINI_CONFIG_DIR/hooks.json"
}

@test "status output failures after settings commit do not undo the registry" {
  mkdir -p "$AGY_CONFIG_DIR" "$HOME/.local/bin" "$TEST_ROOT/status-output"
  printf '#!/bin/sh\nexit 0\n' >"$HOME/.local/bin/agy"
  chmod +x "$HOME/.local/bin/agy"
  cat >"$TEST_ROOT/status-output/sitecustomize.py" <<'PY'
import builtins

print_original = builtins.print

def fail_status(message, *args, **kwargs):
    if message.endswith("settings.json") and message.startswith(("Updated ", "Fixed permissions on ")):
        raise BrokenPipeError("fixture status output failure")
    print_original(message, *args, **kwargs)

builtins.print = fail_status
PY
  for change in content mode; do
    if [[ "$change" == mode ]]; then
      chmod 0644 "$AGY_CONFIG_DIR/settings.json" "$GEMINI_CONFIG_DIR/hooks.json"
    fi
    run env PYTHONPATH="$TEST_ROOT/status-output" bash "$INSTALLER"
    [ "$status" -ne 0 ]
    [[ "$output" == *"fixture status output failure"* ]]
    jq -e '.enableTerminalSandbox' "$AGY_CONFIG_DIR/settings.json"
    jq -e '."dotfiles-permission-guard".PreToolUse' "$GEMINI_CONFIG_DIR/hooks.json"
    [ "$(file_stat mode "$GEMINI_CONFIG_DIR/hooks.json")" = 600 ]
    [ "$(file_stat mode "$AGY_CONFIG_DIR/settings.json")" = 600 ]
  done
}

@test "failed settings publication rolls back only the registry revision it wrote" {
  local registry="$GEMINI_CONFIG_DIR/hooks.json" before
  mkdir -p "$AGY_CONFIG_DIR" "$GEMINI_CONFIG_DIR" "$HOME/.local/bin" "$TEST_ROOT/rollback"
  printf '#!/bin/sh\nexit 0\n' >"$HOME/.local/bin/agy"
  chmod +x "$HOME/.local/bin/agy"
  printf '{}\n' >"$AGY_CONFIG_DIR/settings.json"
  cat >"$TEST_ROOT/rollback/sitecustomize.py" <<'PY'
import os
from pathlib import Path

replace = os.replace

def fail_settings(src, dest):
    if Path(dest).name == "settings.json":
        if os.environ["EDIT_REGISTRY"] == "yes":
            new = Path(os.environ["GEMINI_CONFIG_DIR"]) / "hooks.concurrent"
            new.write_text('{"concurrent-hook": {}}\n')
            replace(new, new.with_name("hooks.json"))
        raise OSError("fixture settings publication failure")
    return replace(src, dest)

os.replace = fail_settings
PY

  run env PYTHONPATH="$TEST_ROOT/rollback" EDIT_REGISTRY=no bash "$INSTALLER"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Reverted $registry"* ]]
  [[ "$output" == *"fixture settings publication failure"* ]]
  [ ! -e "$registry" ]

  for before in missing existing; do
    rm -f "$registry"
    if [[ "$before" == existing ]]; then
      printf '{"earlier-hook": {}}\n' >"$registry"
    fi
    run env PYTHONPATH="$TEST_ROOT/rollback" EDIT_REGISTRY=yes bash "$INSTALLER"
    [ "$status" -ne 0 ]
    [[ "$output" == *"rollback conflict"* ]]
    [[ "$output" == *"fixture settings publication failure"* ]]
    [ "$(<"$registry")" = '{"concurrent-hook": {}}' ]
  done
}

@test "hooks.json is reverted if settings.json publication fails" {
  if [[ $(id -u) -eq 0 ]]; then
    skip "root ignores directory write permissions"
  fi
  mkdir -p "$AGY_CONFIG_DIR" "$GEMINI_CONFIG_DIR" "$HOME/.local/bin"
  printf '#!/bin/sh\nexit 0\n' >"$HOME/.local/bin/agy"
  chmod +x "$HOME/.local/bin/agy"

  printf '{"other-hook": {"Stop": []}}\n' >"$GEMINI_CONFIG_DIR/hooks.json"
  chmod 0640 "$GEMINI_CONFIG_DIR/hooks.json"
  printf '{"enableTerminalSandbox": false}\n' >"$AGY_CONFIG_DIR/settings.json"
  chmod 0555 "$AGY_CONFIG_DIR"

  run bash "$INSTALLER"
  chmod 0755 "$AGY_CONFIG_DIR"

  [ "$status" -ne 0 ]
  [[ "$output" == *"Reverted $GEMINI_CONFIG_DIR/hooks.json after settings update failure."* ]]
  jq -e '."dotfiles-permission-guard" == null' "$GEMINI_CONFIG_DIR/hooks.json"
  jq -e '."other-hook".Stop == []' "$GEMINI_CONFIG_DIR/hooks.json"
  [ "$(file_stat mode "$GEMINI_CONFIG_DIR/hooks.json")" = 640 ]
}
