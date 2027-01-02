#!/usr/bin/env bash
# tools/coordinator-vm/provision.sh -- set up the coordinator VM's admin account
# from this checkout. cloud-init runs it once on first boot; it is safe to run
# again by hand. It signs in to nothing and reads no secrets.
#
# Usage: provision.sh [GIT_IDENTITY_FILE]
#   GIT_IDENTITY_FILE is a Git config file with user.name and user.email. It is
#   needed only the first time, before bootstrap has written the local identity.

set -euo pipefail

if [[ $EUID -eq 0 ]]; then
  printf '%s\n' 'provision.sh: run as the admin user, not root.' >&2
  exit 1
fi

DOTFILES_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
identity_file=${1:-}
export PATH="$HOME/.local/bin:$PATH"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"

# Bootstrap reads the identity from Git's global config. Point Git at the
# deploy-time file for this one command so no stray ~/.gitconfig is left for
# the symlink step to trip over.
if [[ -n "$identity_file" && ! -f "$DOTFILES_ROOT/core/git/gitconfig.local.symlink" ]]; then
  GIT_CONFIG_GLOBAL="$identity_file" bash "$DOTFILES_ROOT/libexec/bootstrap" --non-interactive --profile server
else
  bash "$DOTFILES_ROOT/libexec/bootstrap" --non-interactive --profile server
fi

# Provisioning handles its own drop-in and checks for an active service below.
DOTFILES_REX_PROVISIONING=1 DOTFILES_SET_LOGIN_SHELL=1 bash "$DOTFILES_ROOT/bin/dot-install"

# shellcheck source=libexec/lib/vm-setup.sh
source "$DOTFILES_ROOT/libexec/lib/vm-setup.sh"

# Claude Code runs the coordinator sessions. dot-install ran before it existed
# on a first boot, so this also covers dot-install's Claude phase.
install_claude_code

# uv installs lanes later (make coordinator-lanes), once GitHub is signed in.
if [[ ! -x "$HOME/.local/bin/uv" ]]; then
  uv_stage=$(mktemp -d)
  unpack_pinned_uv "$uv_stage"
  mkdir -p "$HOME/.local/bin"
  for uv_tool in uvx uv; do
    publish_staged_file "$uv_stage/$uv_tool" "$HOME/.local/bin/$uv_tool"
  done
  rm -rf -- "$uv_stage"
fi

# The shared installer replaces only the pinned binary. A running service keeps
# its old process and is restarted later through make rex-restart.
# cloud-init has already enabled lingering for the user manager.
bash "$DOTFILES_ROOT/libexec/rex" install
rex_service_active=false
if systemctl --user is-active --quiet rex.service; then
  rex_service_active=true
fi

if [[ "$rex_service_active" == true ]] && ! rex_drop_in_is_current coordinator-vm; then
  printf '%s\n' 'provision.sh: Rex is active and its drop-in changed; stop or move its coordinators before updating it.' >&2
  exit 1
fi
install_rex_drop_in coordinator-vm
if [[ "$rex_service_active" != true ]]; then
  "$HOME/.local/bin/rex" server install
fi
systemctl --user daemon-reload
# A remote tailnet connection cannot activate the generated local Unix socket.
# On a first install, verify that rex.service is boot-enabled before removing
# socket activation, so an unexpected static/missing Install section is safe.
if [[ "$rex_service_active" != true ]]; then
  systemctl --user enable rex.service
fi
rex_service_state=$(systemctl --user is-enabled rex.service) || rex_service_state=unavailable
[[ "$rex_service_state" == enabled ]] || {
  printf 'provision.sh: rex.service is not enabled (state: %s).\n' "$rex_service_state" >&2
  exit 1
}
if [[ "$rex_service_active" != true ]]; then
  systemctl --user disable --now rex.socket
fi
# Idempotent and owned by Rex: it merges the skill/hook into Claude's current
# settings instead of replacing settings or plugins.
"$HOME/.local/bin/rex" skill setup --agent claude

printf '%s\n' 'Provisioning finished. Continue with tools/coordinator-vm/README.md, "First boot".'
