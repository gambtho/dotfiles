#!/usr/bin/env bash
# Idempotent heavy-profile add-ons for the admin account. Runs after the public
# dotfiles checkout; cluster-tools remains a separately explicit host command.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
USER_NAME=$(id -un)

# shellcheck source=libexec/lib/artifacts.sh
source "$REPO_ROOT/libexec/lib/artifacts.sh"
# shellcheck source=libexec/lib/apt-repositories.sh
source "$REPO_ROOT/libexec/lib/apt-repositories.sh"
# shellcheck source=libexec/lib/apt.sh
source "$REPO_ROOT/libexec/lib/apt.sh"
# shellcheck source=config/versions.env
source "$REPO_ROOT/config/versions.env"

installed() {
  [[ "$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null || true)" == *"ok installed"* ]]
}

packages=(docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin)
missing=false
for package in "${packages[@]}"; do
  installed "$package" || missing=true
done
if [[ "$missing" == true ]]; then
  setup_docker_repository ubuntu
  sudo_apt apt-get update
  sudo_apt apt-get install -y "${packages[@]}"
fi
if ! grep -qw docker <<<"$(id -nG "$USER_NAME")"; then
  sudo usermod -aG docker "$USER_NAME"
fi

arch=$(dpkg --print-architecture)
case "$arch" in
  amd64) kind_checksum=$KIND_LINUX_AMD64_SHA256 ;;
  arm64) kind_checksum=$KIND_LINUX_ARM64_SHA256 ;;
  *)
    printf 'install-heavy: unsupported architecture: %s\n' "$arch" >&2
    exit 1
    ;;
esac

share="$HOME/.local/share/lane-worker"
kind_dir="$share/kind-$KIND_VERSION"
kind_link="$HOME/.local/bin/kind"
mkdir -p "$kind_dir" "$HOME/.local/bin"
if [[ ! -x "$kind_dir/kind" ]]; then
  download_verified_artifact "$KIND_RELEASE_BASE/kind-linux-$arch" "$kind_checksum" "$kind_dir/kind" 0755
fi
if [[ -L "$kind_link" ]]; then
  target=$(readlink "$kind_link")
  case "$target" in
    "$share"/kind-*/kind) ln -sfn "$kind_dir/kind" "$kind_link" ;;
    *)
      printf 'install-heavy: kind link is foreign: %s\n' "$kind_link" >&2
      exit 1
      ;;
  esac
elif [[ -e "$kind_link" ]]; then
  printf 'install-heavy: kind path is foreign: %s\n' "$kind_link" >&2
  exit 1
else
  ln -s "$kind_dir/kind" "$kind_link"
fi
