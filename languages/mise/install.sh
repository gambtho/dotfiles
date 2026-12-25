#!/usr/bin/env bash

set -euo pipefail

source "$(dirname "$0")/../../libexec/common.sh"

install_tools() {
  local profile="${DOTFILES_PROFILE:-personal}"
  case "$profile" in
    server)
      # git-lfs is here because the global gitconfig and hooks call it on every
      # profile; without it every commit and push warns.
      mise install --yes node python git-lfs
      ;;
    worker)
      local root
      root=$(cd "$(dirname "$0")/../.." && pwd -P)
      MISE_PYTHON_DEFAULT_PACKAGES_FILE="$root/languages/python/worker-python-packages" \
        mise install --yes node python git-lfs ruff ty npm:@biomejs/biome \
        npm:bash-language-server npm:yaml-language-server
      ;;
    *)
      mise install --yes
      ;;
  esac
}

main() {
  if ! command_exists mise; then
    printf '%s\n' "mise is not installed. Install system packages before runtime tools." >&2
    return 1
  fi

  install_tools
  local data=${MISE_DATA_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/mise}
  if [[ -d $data/installs/node ]]; then
    mise exec python -- python3 -I "$(dirname "$0")/prune-node.py" "$data/installs/node"
  fi
}

main "$@"
