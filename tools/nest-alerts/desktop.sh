#!/usr/bin/env bash
# Show doorbell alerts on this Linux desktop. Opt-in; see README.md.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
CONFIG="${XDG_CONFIG_HOME:-$HOME/.config}/nest-alerts/desktop.env"
UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
UNIT=nest-alerts.service

say() { printf 'nest-alerts: %s\n' "$*"; }
die() {
  say "$*" >&2
  exit 1
}

preflight() {
  local tool
  for tool in curl jq notify-send systemctl; do
    command -v "$tool" >/dev/null 2>&1 || die "$tool is missing"
  done
  [[ -f "$CONFIG" ]] || die "copy desktop.env from the server to $CONFIG first; see README.md"
}

apply() {
  # The service runs the canonical checkout, never an implementation worktree.
  [[ "$SCRIPT_DIR" == "$HOME/.dotfiles/tools/nest-alerts" ]] || die "run this from $HOME/.dotfiles"
  preflight
  chmod 600 "$CONFIG"
  mkdir -p "$UNIT_DIR"
  install -m 644 "$SCRIPT_DIR/systemd/$UNIT" "$UNIT_DIR/"
  systemctl --user daemon-reload
  systemctl --user enable "$UNIT"
  systemctl --user restart "$UNIT"
  say 'running; logs: journalctl --user -u nest-alerts'
}

check() {
  preflight
  if [[ ! -f "$UNIT_DIR/$UNIT" ]]; then
    say 'not installed; make nest-alerts-desktop sets it up'
  elif systemctl --user is-active --quiet "$UNIT"; then
    say 'running'
  else
    say 'installed but not running; see journalctl --user -u nest-alerts'
    return 1
  fi
}

case "${1:-}" in
  --apply) apply ;;
  --check) check ;;
  *)
    printf 'Usage: %s --apply | --check\n' "$0" >&2
    exit 2
    ;;
esac
