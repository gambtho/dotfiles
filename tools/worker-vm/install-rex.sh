#!/usr/bin/env bash
# Run as the worker account after its systemd user manager is up.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
bash "$root/libexec/rex" install

unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
mkdir -p "$unit_dir/rex.service.d"
# Load the drop-in before the native installer can activate the service.
# systemd expands %l to the short hostname (the Azure VM's computer name).
cat >"$unit_dir/rex.service.d/tailnet.conf" <<'EOF'
[Service]
ExecStart=
ExecStart=%h/.local/bin/rex server run --log-format text --log-level warn --tailscale --tailscale-hostname %l-rex --extra-listen tailnet://:7297
EOF
if [[ ! -f "$unit_dir/rex.service" || ! -f "$unit_dir/rex.socket" ]]; then
  "$HOME/.local/bin/rex" server install
fi
systemctl --user daemon-reload
systemctl --user enable --now rex.socket rex.service
