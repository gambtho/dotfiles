#!/usr/bin/env bash
# Setup steps the coordinator and worker VMs share: Claude Code and Rex's
# drop-in. They sign in to nothing and read no secrets. Sourced, never
# executed; must not change the caller's shell options.

VM_SETUP_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
# shellcheck source=libexec/lib/artifacts.sh
source "$VM_SETUP_ROOT/libexec/lib/artifacts.sh"

# Claude Code's official installer fetches the current release;
# ai/claude/install.sh then raises an older copy to the pin, turns off
# background updates and installs the skills plugin.
install_claude_code() {
  local claude="$HOME/.local/bin/claude"
  if [[ ! -x "$claude" ]]; then
    ALLOW_REMOTE_INSTALLERS=1 run_remote_installer https://claude.ai/install.sh bash || return
  fi
  if [[ ! -x "$claude" ]]; then
    printf 'The Claude Code installer did not create %s.\n' "$claude" >&2
    return 1
  fi
  bash "$VM_SETUP_ROOT/ai/claude/install.sh"
}

# Each VM role ("coordinator-vm" or "worker-vm") has one drop-in for Rex's
# generated unit, kept in tools/<role>/rex.service.conf.
rex_drop_in_path() {
  local dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/rex.service.d"
  case "$1" in
    coordinator-vm) printf '%s\n' "$dir/50-coordinator-vm.conf" ;;
    worker-vm) printf '%s\n' "$dir/tailnet.conf" ;;
    *) return 2 ;;
  esac
}

rex_drop_in_is_current() {
  cmp -s "$VM_SETUP_ROOT/tools/$1/rex.service.conf" "$(rex_drop_in_path "$1")"
}

# Install it before Rex writes and loads its unit, so even the first socket
# activation sees the reviewed settings. The caller reloads systemd.
install_rex_drop_in() {
  local destination
  destination=$(rex_drop_in_path "$1") || return
  mkdir -p "${destination%/*}" &&
    publish_file "$VM_SETUP_ROOT/tools/$1/rex.service.conf" "$destination" 0644
}
