#!/usr/bin/env bash
# Install an opt-in half-hourly worker health check for this user's login.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
STATE_HOME="${XDG_STATE_HOME:-$HOME/.local/state}"
STATE_DIR="$STATE_HOME/dotfiles-worker-health"
MODE=""
PLATFORM="$(uname -s)"
LABEL="io.github.gambtho.dotfiles.worker-health"

usage() {
  printf 'Usage: %s --apply | --check\n' "${0##*/}" >&2
}

die() {
  printf 'worker-health timer: %s\n' "$*" >&2
  exit 1
}

case "${1:-}" in
  --apply) MODE=apply ;;
  --check) MODE=check ;;
  *)
    usage
    exit 2
    ;;
esac
(($# == 1)) || {
  usage
  exit 2
}

assert_primary_checkout() {
  [[ "$ROOT" == "$HOME/.dotfiles" ]] || die "run --apply from the primary checkout at $HOME/.dotfiles"
  local git_dir common_dir
  git_dir="$(git -C "$ROOT" rev-parse --git-dir 2>/dev/null)" || die "run --apply from a Git checkout"
  common_dir="$(git -C "$ROOT" rev-parse --git-common-dir 2>/dev/null)" || die "run --apply from a Git checkout"
  [[ "$git_dir" == "$common_dir" ]] || die "run --apply from the primary checkout, not a linked worktree"
}

render_systemd() {
  local source="$1" destination="$2"
  python3 -I - "$source" "$destination" "$STATE_HOME" <<'PY'
import os
import pathlib
import sys

source, destination, state_home = sys.argv[1:]
systemd_state_home = (
    state_home.replace("\\", "\\\\")
    .replace('"', '\\"')
    .replace("\t", "\\t")
    .replace("\n", "\\n")
    .replace("\r", "\\r")
    .replace("%", "%%")
)
text = pathlib.Path(source).read_text().replace("@XDG_STATE_HOME@", systemd_state_home)
path = pathlib.Path(destination)
path.write_text(text)
os.chmod(path, 0o644)
PY
}

apply_linux() {
  local unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
  command -v systemctl >/dev/null 2>&1 || die "systemctl is required on Linux"
  install -d -m 700 "$STATE_DIR"
  install -d -m 755 "$unit_dir"
  render_systemd "$SCRIPT_DIR/systemd/dotfiles-worker-health.service" \
    "$unit_dir/dotfiles-worker-health.service"
  install -m 644 "$SCRIPT_DIR/systemd/dotfiles-worker-health.timer" "$unit_dir/"
  systemctl --user daemon-reload
  systemctl --user enable --now dotfiles-worker-health.timer
  printf 'worker-health timer: enabled dotfiles-worker-health.timer\n'
}

render_launchd() {
  local destination="$1"
  python3 -I - "$SCRIPT_DIR/launchd/io.github.gambtho.dotfiles.worker-health.plist" "$destination" "$HOME" "$STATE_HOME" <<'PY'
import html
import os
import pathlib
import sys

source, destination, home, state_home = map(pathlib.Path, sys.argv[1:])
text = source.read_text().replace("@HOME@", html.escape(str(home), quote=True))
text = text.replace("@XDG_STATE_HOME@", html.escape(str(state_home), quote=True))
path = destination
path.write_text(text)
os.chmod(path, 0o644)
PY
}

apply_macos() {
  local launch_dir="$HOME/Library/LaunchAgents"
  local destination="$launch_dir/$LABEL.plist"
  local domain
  domain="gui/$(id -u)"
  command -v launchctl >/dev/null 2>&1 || die "launchctl is required on macOS"
  install -d -m 700 "$STATE_DIR"
  install -d -m 755 "$launch_dir"
  render_launchd "$destination"
  launchctl enable "$domain/$LABEL"
  if launchctl print "$domain/$LABEL" >/dev/null 2>&1; then
    launchctl bootout "$domain/$LABEL"
  fi
  launchctl bootstrap "$domain" "$destination"
  printf 'worker-health timer: enabled %s\n' "$LABEL"
}

if [[ "$MODE" == apply ]]; then
  assert_primary_checkout
  case "$PLATFORM" in
    Linux) apply_linux ;;
    Darwin) apply_macos ;;
    *) die "Linux and macOS only (found $PLATFORM)" ;;
  esac
else
  case "$PLATFORM" in
    Linux)
      printf 'worker-health timer: [dry-run] would install systemd units and enable a 30-minute timer on %s\n' "$STATE_DIR"
      ;;
    Darwin)
      printf 'worker-health timer: [dry-run] would install a launchd agent with a 1800-second interval on %s\n' "$STATE_DIR"
      ;;
    *)
      printf 'worker-health timer: [dry-run] unsupported platform %s\n' "$PLATFORM"
      ;;
  esac
fi
