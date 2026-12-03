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

bash "$DOTFILES_ROOT/bin/dot-install"

# shellcheck source=libexec/lib/artifacts.sh
source "$DOTFILES_ROOT/libexec/lib/artifacts.sh"
# shellcheck source=config/versions.env
source "$DOTFILES_ROOT/config/versions.env"

# Claude Code runs the coordinator sessions. Full machines no longer install it
# (ai/README.md); this box exists to run it, as it exists to run Herdr. Its
# official installer is unpinned, and Claude Code updates itself afterwards.
if [[ ! -x "$HOME/.local/bin/claude" ]]; then
  ALLOW_REMOTE_INSTALLERS=1 run_remote_installer https://claude.ai/install.sh bash
  [[ -x "$HOME/.local/bin/claude" ]] || {
    printf '%s\n' 'provision.sh: the Claude Code installer did not leave ~/.local/bin/claude.' >&2
    exit 1
  }
fi

# dot-install runs before Claude exists on a first boot, so revisit the Claude
# phase after the native installer has made it available.
bash "$DOTFILES_ROOT/ai/claude/install.sh"

# uv installs lanes later (make coordinator-lanes), once GitHub is signed in.
# Pinned and digest-checked, like the other release downloads.
if [[ ! -x "$HOME/.local/bin/uv" ]]; then
  case "$(uname -m)" in
    x86_64) uv_target=x86_64-unknown-linux-gnu uv_sha256=$UV_LINUX_X86_64_SHA256 ;;
    aarch64 | arm64) uv_target=aarch64-unknown-linux-gnu uv_sha256=$UV_LINUX_AARCH64_SHA256 ;;
    *)
      printf 'provision.sh: no uv build for %s.\n' "$(uname -m)" >&2
      exit 1
      ;;
  esac
  uv_stage=$(mktemp -d)
  download_verified_artifact "$UV_RELEASE_BASE/uv-$uv_target.tar.gz" "$uv_sha256" "$uv_stage/uv.tar.gz"
  tar -xzf "$uv_stage/uv.tar.gz" -C "$uv_stage"
  mkdir -p "$HOME/.local/bin"
  for uv_tool in uvx uv; do
    publish_staged_file "$uv_stage/uv-$uv_target/$uv_tool" "$HOME/.local/bin/$uv_tool"
  done
  rm -rf -- "$uv_stage"
fi

# dot-install treats Herdr as optional; this box exists to run it.
if [[ ! -x "$HOME/.local/bin/herdr" ]]; then
  printf '%s\n' 'provision.sh: Herdr was not installed; see the dot-install output above.' >&2
  exit 1
fi

# One Herdr session at boot. cloud-init has already enabled lingering, which is
# what starts the user manager without a login.
unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
mkdir -p "$unit_dir"
install -m 0644 "$DOTFILES_ROOT/tools/coordinator-vm/coordinator-herdr.service" "$unit_dir/coordinator-herdr.service"
systemctl --user daemon-reload
systemctl --user enable --now coordinator-herdr.service
ready=false
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
  if "$HOME/.local/bin/herdr" workspace list >/dev/null 2>&1; then
    ready=true
    break
  fi
  sleep 2
done
if [[ "$ready" != true ]]; then
  printf '%s\n' 'provision.sh: the Herdr server did not answer; see journalctl --user -u coordinator-herdr.service.' >&2
  exit 1
fi

# Rex is installed only after Herdr is enabled and answering, so an upstream or
# network failure cannot remove the VM's fallback coordinator runtime.
# shellcheck source=tools/coordinator-vm/rex-release.conf
source "$DOTFILES_ROOT/tools/coordinator-vm/rex-release.conf"
rex_service_active=false
if systemctl --user is-active --quiet rex.service; then
  rex_service_active=true
fi
current_rex=$("$HOME/.local/bin/rex" version 2>/dev/null | sed -n 's/^rex //p' | head -n 1 || true)
if [[ "$rex_service_active" == true && "$current_rex" != "$REX_VERSION" ]]; then
  printf '%s\n' 'provision.sh: Rex is active with a different binary; move or stop its coordinators before changing the pin.' >&2
  exit 1
fi
if [[ "$current_rex" != "$REX_VERSION" ]]; then
  case "$(uname -m)" in
    x86_64) rex_target=amd64 rex_sha256=$REX_LINUX_AMD64_SHA256 ;;
    aarch64 | arm64) rex_target=arm64 rex_sha256=$REX_LINUX_ARM64_SHA256 ;;
    *)
      printf 'provision.sh: no Rex build for %s.\n' "$(uname -m)" >&2
      exit 1
      ;;
  esac
  rex_stage=$(mktemp -d)
  download_verified_artifact \
    "$REX_RELEASE_BASE/rex-linux-$rex_target.tar.gz" "$rex_sha256" "$rex_stage/rex.tar.gz"
  tar -xzf "$rex_stage/rex.tar.gz" -C "$rex_stage"
  [[ -x "$rex_stage/rex" ]] || {
    printf '%s\n' 'provision.sh: the Rex archive did not contain an executable rex binary.' >&2
    rm -rf -- "$rex_stage"
    exit 1
  }
  mkdir -p "$HOME/.local/bin"
  chmod 0755 "$rex_stage/rex"
  publish_staged_file "$rex_stage/rex" "$HOME/.local/bin/rex"
  rm -rf -- "$rex_stage"
fi
[[ "$("$HOME/.local/bin/rex" version 2>/dev/null | sed -n 's/^rex //p' | head -n 1)" == "$REX_VERSION" ]] || {
  printf 'provision.sh: Rex version %s was not installed.\n' "$REX_VERSION" >&2
  exit 1
}

# Put coordinator options in place before Rex writes and loads its generated
# unit, so even the first socket activation sees the reviewed configuration.
mkdir -p "$unit_dir/rex.service.d"
rex_dropin="$unit_dir/rex.service.d/50-coordinator-vm.conf"
if [[ "$rex_service_active" == true ]] &&
  ! cmp -s "$DOTFILES_ROOT/tools/coordinator-vm/rex.service.conf" "$rex_dropin"; then
  printf '%s\n' 'provision.sh: Rex is active and its drop-in changed; stop or move its coordinators before updating it.' >&2
  exit 1
fi
install -m 0644 "$DOTFILES_ROOT/tools/coordinator-vm/rex.service.conf" "$rex_dropin"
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
