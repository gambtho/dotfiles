#!/usr/bin/env bash
# Run as the worker account after its systemd user manager is up.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
# shellcheck source=libexec/lib/vm-setup.sh
source "$root/libexec/lib/vm-setup.sh"
bash "$root/libexec/rex" install
install_rex_drop_in worker-vm

unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
if [[ ! -f "$unit_dir/rex.service" || ! -f "$unit_dir/rex.socket" ]]; then
  "$HOME/.local/bin/rex" server install
fi
systemctl --user daemon-reload
systemctl --user enable --now rex.socket rex.service
