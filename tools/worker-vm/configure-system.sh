#!/usr/bin/env bash
# Install the worker's profile, journals, and weekly maintenance idempotently.
set -euo pipefail

usage() {
  printf 'Usage: %s --root ROOT --home HOME --user USER --profile general|heavy\n' "${0##*/}" >&2
}

root=/
home=${HOME:-}
user=${USER:-}
profile=""
while (($# > 0)); do
  case "$1" in
    --root | --home | --user | --profile)
      (($# >= 2)) || {
        usage
        exit 2
      }
      case "$1" in
        --root) root=$2 ;;
        --home) home=$2 ;;
        --user) user=$2 ;;
        --profile) profile=$2 ;;
      esac
      shift 2
      ;;
    *)
      usage
      exit 2
      ;;
  esac
done

if [[ ! -d "$root" || -z "$home" || -z "$user" || ("$profile" != general && "$profile" != heavy) ]]; then
  usage
  exit 2
fi
root=$(readlink -f -- "$root") || exit 2
home=$(readlink -f -- "$home") || exit 2
[[ "$home" == /* && "$home" != / ]] || exit 2

path() { printf '%s%s' "$root" "$1"; }
install -d -m 0755 "$(path /etc/worker-vm)" "$(path /etc/systemd/journald.conf.d)"
printf '%s\n' "$profile" >"$(path /etc/worker-vm/profile)"
# dot-install owns the shared SystemMaxUse cap. Do not replace any existing
# worker settings: a previously deployed worker may already have a tighter cap.
journal_conf="$(path /etc/systemd/journald.conf.d/worker-vm.conf)"
if [[ ! -e "$journal_conf" && ! -L "$journal_conf" ]]; then
  (
    set -o noclobber
    umask 022
    cat >"$journal_conf"
  ) <<'EOF'
[Journal]
SystemKeepFree=2G
RuntimeMaxUse=100M
EOF
fi

unit_home="$home/.config/systemd/user"
install -d -m 0755 "$unit_home"
cat >"$unit_home/worker-vm-maintenance.service" <<'EOF'
[Unit]
Description=Prune age-qualified worker cache and test data

[Service]
Type=oneshot
Nice=10
Environment=PATH=%h/.local/share/mise/shims:%h/.local/bin:/usr/local/bin:/usr/bin:/bin
ExecStart=%h/.dotfiles/tools/worker-vm/prune.sh --apply
EOF
cat >"$unit_home/worker-vm-maintenance.timer" <<'EOF'
[Unit]
Description=Weekly worker cache and test-folder pruning

[Timer]
OnCalendar=weekly
Persistent=true
RandomizedDelaySec=1h
Unit=worker-vm-maintenance.service

[Install]
WantedBy=timers.target
EOF
chmod 0644 "$unit_home/worker-vm-maintenance.service" "$unit_home/worker-vm-maintenance.timer"

slice="$(path /etc/systemd/system/worker-heavy.slice)"
dropin="$(path /etc/systemd/system/docker.service.d/worker-heavy.conf)"
daemon_json="$(path /etc/docker/daemon.json)"
if [[ "$profile" == heavy ]]; then
  install -d -m 0755 "$(path /etc/systemd/system/docker.service.d)" "$(path /etc/docker)"
  cat >"$slice" <<'EOF'
[Unit]
Description=Memory boundary for Docker and kind workloads

[Slice]
MemoryHigh=40G
MemoryMax=48G
EOF
  cat >"$dropin" <<'EOF'
[Service]
Slice=worker-heavy.slice
EOF
  chmod 0644 "$slice" "$dropin"
else
  rm -f -- "$slice" "$dropin"
fi

python3 - "$daemon_json" "$profile" <<'PY'
import json
import os
import pathlib
import sys
import tempfile

path = pathlib.Path(sys.argv[1])
profile = sys.argv[2]
mode = path.stat().st_mode & 0o777 if path.exists() else 0o644
if path.is_symlink():
    raise SystemExit(f"refusing symlinked Docker configuration: {path}")
try:
    data = json.loads(path.read_text()) if path.exists() else {}
except (OSError, json.JSONDecodeError) as exc:
    raise SystemExit(f"cannot safely update Docker configuration: {exc}")
if not isinstance(data, dict):
    raise SystemExit("Docker configuration is not a JSON object")
if profile == "heavy":
    data["cgroup-parent"] = "worker-heavy.slice"
else:
    data.pop("cgroup-parent", None)
if not data:
    if path.exists():
        path.unlink()
    raise SystemExit(0)
else:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix="daemon.json.", dir=path.parent)
    try:
        with os.fdopen(fd, "w") as stream:
            json.dump(data, stream, indent=2)
            stream.write("\n")
        os.chmod(temporary, mode)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)
PY

if [[ "$root" == / && "$home" != /root ]]; then
  chown -R "$user:" "$home/.config/systemd"
fi
