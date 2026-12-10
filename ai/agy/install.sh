#!/usr/bin/env bash
# Converge Antigravity CLI (agy) permissions, sandbox setting, and PreToolUse hook.
set -euo pipefail

MODE=apply
if (($# > 1)) || { (($# == 1)) && [[ "$1" != --check ]]; }; then
  echo "Usage: ${0##*/} [--check]" >&2
  exit 2
fi
[[ $# -eq 0 ]] || MODE=check

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
# shellcheck source=libexec/lib/tool-path.sh
source "$ROOT/libexec/lib/tool-path.sh"
prepend_managed_tool_path

AGY_CONFIG_DIR="${AGY_CONFIG_DIR:-$HOME/.gemini/antigravity-cli}"
GEMINI_CONFIG_DIR="${GEMINI_CONFIG_DIR:-$HOME/.gemini/config}"
BACKUP_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/dotfiles/agy-backups"

if ! command -v agy >/dev/null 2>&1 && [[ ! -d "$AGY_CONFIG_DIR" ]]; then
  echo "Antigravity CLI is not set up on this machine; skipping."
  exit 0
fi

if ! command -v python3 >/dev/null 2>&1; then
  echo "python3 is required to converge Antigravity CLI configuration." >&2
  exit 1
fi

AGY_MODE="$MODE" \
  AGY_ROOT="$ROOT" \
  AGY_CONFIG_DIR="$AGY_CONFIG_DIR" \
  GEMINI_CONFIG_DIR="$GEMINI_CONFIG_DIR" \
  AGY_BACKUP_DIR="$BACKUP_DIR" \
  python3 - <<'PY'
import datetime
import json
import os
import shlex
import shutil
import stat
import sys
import tempfile
from pathlib import Path

mode = os.environ["AGY_MODE"]
root = Path(os.environ["AGY_ROOT"])
home = os.environ["HOME"]
agy_dir = Path(os.environ["AGY_CONFIG_DIR"])
gemini_dir = Path(os.environ["GEMINI_CONFIG_DIR"])
backup_dir = Path(os.environ["AGY_BACKUP_DIR"])

settings_src = root / "ai" / "agy" / "config" / "settings.json"
hook_src = root / "ai" / "agy" / "hooks" / "permission-guard.py"

settings_dest = agy_dir / "settings.json"
hook_dest = gemini_dir / "hooks" / "dotfiles-permission-guard.py"
hooks_dest = gemini_dir / "hooks.json"


def expand_home(value):
    if isinstance(value, str):
        return value.replace("__HOME__", home)
    if isinstance(value, list):
        return [expand_home(item) for item in value]
    if isinstance(value, dict):
        return {k: expand_home(v) for k, v in value.items()}
    return value


def validate_regular_target(path: Path) -> None:
    if path.is_symlink():
        raise SystemExit(f"Refusing to manage symlinked target: {path}")
    if path.exists() and path.is_dir():
        raise SystemExit(f"Refusing to overwrite directory target: {path}")


def read_json_object(path: Path) -> tuple[dict, bool]:
    if not path.exists():
        return {}, False
    raw = path.read_text(encoding="utf-8")
    if not raw.strip():
        return {}, False
    try:
        parsed = json.loads(raw)
    except json.JSONDecodeError as exc:
        raise SystemExit(f"{path} is not valid JSON ({exc}); leaving it alone.") from exc
    if not isinstance(parsed, dict):
        raise SystemExit(f"{path} must contain a JSON object; leaving it alone.")
    return parsed, True


def atomic_write(path: Path, data: bytes, file_mode: int) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(data)
        os.chmod(tmp_path, file_mode)
        os.replace(tmp_path, path)
    except Exception:
        tmp_path.unlink(missing_ok=True)
        raise


def backup_file(path: Path, timestamp: str) -> None:
    backup_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(backup_dir, 0o700)
    backup_path = backup_dir / f"{path.name}.bak.{timestamp}"
    shutil.copy2(path, backup_path)
    os.chmod(backup_path, 0o600)
    print(f"Backed up {path} to {backup_path}")


for target in (settings_dest, hook_dest, hooks_dest):
    validate_regular_target(target)

desired_settings = expand_home(json.loads(settings_src.read_text(encoding="utf-8")))
existing_settings, settings_had_content = read_json_object(settings_dest)
settings_needs_update = (
    not settings_dest.exists()
    or not settings_had_content
    or existing_settings.get("enableTerminalSandbox") != desired_settings["enableTerminalSandbox"]
    or existing_settings.get("permissions") != desired_settings["permissions"]
)

desired_hook_bytes = hook_src.read_bytes()
hook_needs_update = (
    not hook_dest.exists()
    or hook_dest.read_bytes() != desired_hook_bytes
    or stat.S_IMODE(hook_dest.stat().st_mode) != 0o755
)

desired_guard_entry = {
    "PreToolUse": [
        {
            "matcher": "run_command|read_file|write_file|edit_file",
            "hooks": [
                {
                    "type": "command",
                    "command": shlex.quote(str(hook_dest)),
                    "timeout": 10,
                }
            ],
        }
    ]
}
existing_hooks, hooks_had_content = read_json_object(hooks_dest)
hooks_needs_update = (
    not hooks_dest.exists()
    or not hooks_had_content
    or existing_hooks.get("dotfiles-permission-guard") != desired_guard_entry
)

if not (settings_needs_update or hook_needs_update or hooks_needs_update):
    print("Antigravity CLI configuration is up to date.")
    sys.exit(0)

if mode == "check":
    if settings_needs_update:
        print(f"[dry-run] Would update {settings_dest}")
    if hook_needs_update:
        print(f"[dry-run] Would update {hook_dest}")
    if hooks_needs_update:
        print(f"[dry-run] Would update {hooks_dest}")
    sys.exit(0)

ts = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")

if settings_needs_update:
    if settings_had_content:
        backup_file(settings_dest, ts)
    merged_settings = dict(existing_settings)
    if "$schema" not in merged_settings and "$schema" in desired_settings:
        merged_settings["$schema"] = desired_settings["$schema"]
    merged_settings["enableTerminalSandbox"] = desired_settings["enableTerminalSandbox"]
    merged_settings["permissions"] = desired_settings["permissions"]
    payload = (json.dumps(merged_settings, indent=2) + "\n").encode("utf-8")
    atomic_write(settings_dest, payload, 0o600)
    print(f"Updated {settings_dest}")

if hook_needs_update:
    atomic_write(hook_dest, desired_hook_bytes, 0o755)
    print(f"Updated {hook_dest}")

if hooks_needs_update:
    if hooks_had_content:
        backup_file(hooks_dest, ts)
    merged_hooks = dict(existing_hooks)
    merged_hooks["dotfiles-permission-guard"] = desired_guard_entry
    payload = (json.dumps(merged_hooks, indent=2) + "\n").encode("utf-8")
    atomic_write(hooks_dest, payload, 0o600)
    print(f"Updated {hooks_dest}")

print("Restart agy to load the updated settings and hooks.")
PY
