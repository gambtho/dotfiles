#!/usr/bin/env bash
# Install the opt-in daily worker scratch cleanup in the user systemd manager.
set -euo pipefail

usage() { printf 'Usage: %s --check | --apply\n' "${0##*/}" >&2; }
die() {
  printf 'scratch cleanup timer: %s\n' "$*" >&2
  exit 1
}

[[ $# == 1 ]] || {
  usage
  exit 2
}
case "$1" in
  --check | --apply) ;;
  *)
    usage
    exit 2
    ;;
esac
if [[ $(uname -s) != Linux ]]; then
  [[ $1 == --check ]] || die 'Linux only: the worker process check requires /proc'
  printf 'scratch cleanup timer: unsupported platform (requires Linux /proc)\n'
  exit 0
fi
unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
if [[ $1 == --check ]]; then
  printf 'scratch cleanup timer: [dry-run] would install a daily user timer in %s\n' "$unit_dir"
  exit 0
fi

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
root="$(cd "$script_dir/../.." && pwd -P)"
[[ "$root" == "$HOME/.dotfiles" ]] || die 'run --apply from the primary ~/.dotfiles checkout'
git_dir=$(git -C "$root" rev-parse --git-dir) || die 'run --apply from a Git checkout'
common_dir=$(git -C "$root" rev-parse --git-common-dir) || die 'run --apply from a Git checkout'
[[ "$git_dir" == "$common_dir" ]] || die 'run --apply from the primary checkout, not a linked worktree'
[[ $(id -u) != 0 ]] || die 'run as the unprivileged worker account'
command -v systemctl >/dev/null || die 'systemctl is required on Linux'
install -d -m 755 "$unit_dir"
install -m 644 "$script_dir/systemd/"dotfiles-worker-scratch.{service,timer} "$unit_dir/"
systemctl --user daemon-reload
systemctl --user enable --now dotfiles-worker-scratch.timer
