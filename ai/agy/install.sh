#!/usr/bin/env bash
# Converge the pinned Antigravity CLI (agy) on non-worker profiles, and
# converge permissions, sandbox setting, and PreToolUse hook.
set -euo pipefail

MODE=apply
if (($# > 1)) || { (($# == 1)) && [[ "$1" != --check ]]; }; then
  echo "Usage: ${0##*/} [--check]" >&2
  exit 2
fi
[[ $# -eq 0 ]] || MODE=check

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
# shellcheck source=libexec/lib/artifacts.sh
source "$ROOT/libexec/lib/artifacts.sh"
# shellcheck source=libexec/lib/tool-path.sh
source "$ROOT/libexec/lib/tool-path.sh"
prepend_managed_tool_path

AGY_CONFIG_DIR="${AGY_CONFIG_DIR:-$HOME/.gemini/antigravity-cli}"
GEMINI_CONFIG_DIR="${GEMINI_CONFIG_DIR:-$HOME/.gemini/config}"
BACKUP_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/dotfiles/agy-backups"
AGY_VERSIONS_FILE="${AGY_VERSIONS_FILE:-$ROOT/config/versions.env}"

BIN="$HOME/.local/bin/agy"
STORE="$HOME/.local/share/dotfiles/agy"
STAGE=""
PREVIOUS_LINK=""
AGY_ACTION=""
cleanup() {
  if [[ -n "$STAGE" && $(readlink "$BIN" || true) != "$STAGE/agy" ]]; then
    rm -rf -- "$STAGE"
  fi
}
trap cleanup EXIT

active_profile() {
  if [[ -f "$HOME/.dotfiles-profile" ]]; then
    tr -d '[:space:]' <"$HOME/.dotfiles-profile"
  elif [[ -n "${DOTFILES_PROFILE:-}" ]]; then
    printf '%s\n' "$DOTFILES_PROFILE"
  else
    printf 'personal\n'
  fi
}

stage_agy_binary() {
  local os="${ARTIFACT_OS:-$(uname -s)}"
  local arch="${ARTIFACT_ARCH:-$(uname -m)}"
  local asset digest tool

  case "$os/$arch" in
    Linux/x86_64)
      asset=agy_cli_linux_x64.tar.gz
      digest=$AGY_LINUX_X64_SHA256
      ;;
    Linux/aarch64 | Linux/arm64)
      asset=agy_cli_linux_arm64.tar.gz
      digest=$AGY_LINUX_ARM64_SHA256
      ;;
    Darwin/x86_64)
      asset=agy_cli_mac_x64.tar.gz
      digest=$AGY_MAC_X64_SHA256
      ;;
    Darwin/arm64 | Darwin/aarch64)
      asset=agy_cli_mac_arm64.tar.gz
      digest=$AGY_MAC_ARM64_SHA256
      ;;
    *)
      echo "Unsupported platform for Antigravity CLI: $os/$arch" >&2
      return 1
      ;;
  esac

  if [[ "$MODE" == check ]]; then
    echo "[dry-run] Would $AGY_ACTION Antigravity CLI $AGY_VERSION at $BIN."
    return 0
  fi

  for tool in curl tar; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      echo "$tool is required to install Antigravity CLI." >&2
      return 1
    fi
  done

  mkdir -p "$STORE"
  STAGE=$(mktemp -d "$STORE/$AGY_VERSION.XXXXXX")
  download_verified_artifact "$AGY_RELEASE_BASE/$asset" "$digest" "$STAGE/agy.tar.gz"
  tar -xzf "$STAGE/agy.tar.gz" -C "$STAGE"
  rm -- "$STAGE/agy.tar.gz"
  if [[ ! -f "$STAGE/antigravity" || -L "$STAGE/antigravity" || ! -x "$STAGE/antigravity" ]]; then
    echo "Antigravity CLI archive is missing the antigravity executable." >&2
    return 1
  fi
  if [[ "$os" == Darwin ]] && command -v xattr >/dev/null 2>&1; then
    xattr -d com.apple.quarantine "$STAGE/antigravity" 2>/dev/null || true
  fi

  # The updater opt-out travels with the launcher, including in bare shells.
  # Resolve links as in the lane-worker launcher so the release stays together.
  rm -f -- "$STAGE/agy"
  cat >"$STAGE/agy" <<'SCRIPT'
#!/bin/sh
export AGY_CLI_DISABLE_AUTO_UPDATE=true
target=$0
hops=0
while [ -L "$target" ]; do
  hops=$((hops + 1))
  [ "$hops" -le 40 ] || exit 1
  next=$(readlink "$target") || exit 1
  case "$next" in
    /*) target=$next ;;
    *) target=$(dirname "$target")/$next ;;
  esac
done
exec "$(dirname "$target")/antigravity" "$@"
SCRIPT
  chmod 0755 "$STAGE/agy"
}

plan_agy_binary() {
  local link="" relative version found
  if [[ -d "$BIN" ]]; then
    echo "Refusing to publish over a directory: $BIN" >&2
    return 1
  fi
  if [[ -L "$BIN" ]]; then
    link=$(readlink "$BIN")
  fi
  relative=${link#"$STORE/"}
  if [[ "$link" != "$relative" && "$relative" =~ ^([0-9]+\.[0-9]+\.[0-9]+)\.[a-zA-Z0-9]+/agy$ ]]; then
    version=${BASH_REMATCH[1]}
    PREVIOUS_LINK=$link
    local usable=false
    if [[ -f "$BIN" && -x "$BIN" && -f "${link%/*}/antigravity" && -x "${link%/*}/antigravity" ]]; then
      usable=true
    fi
    if cli_version_is_newer "$version" "$AGY_VERSION"; then
      if [[ "$usable" != true ]]; then
        echo "Antigravity CLI $version is broken; restore it or move $BIN aside to use $AGY_VERSION." >&2
        return 1
      fi
      echo "Leaving Antigravity CLI $version in place; not downgrading to $AGY_VERSION."
    elif [[ "$version" != "$AGY_VERSION" ]]; then
      AGY_ACTION=upgrade
    elif [[ "$usable" != true ]]; then
      AGY_ACTION=repair
    else
      echo "Antigravity CLI $version is at the pin."
    fi
  elif [[ -e "$BIN" || -L "$BIN" ]]; then
    if [[ ! -f "$BIN" || ! -x "$BIN" ]]; then
      echo "Existing entry at $BIN is not a runnable executable; remove or repair it and rerun." >&2
      return 1
    fi
    echo "Leaving external Antigravity CLI at $BIN; move it aside to use the managed pin."
  elif found=$(command -v agy); then
    echo "Leaving external Antigravity CLI at $found; remove it from PATH to use the managed pin."
  else
    AGY_ACTION=install
  fi
}

publish_agy_binary() {
  local status
  mkdir -p "${BIN%/*}"
  if python3 - "$BIN" "$PREVIOUS_LINK" "$STAGE/agy" <<'PY'; then
import os
import sys
import tempfile
from pathlib import Path

bin_path, previous, target = sys.argv[1:]
if not previous:
    try:
        os.symlink(target, bin_path)
    except FileExistsError:
        sys.exit(17)
else:
    with tempfile.TemporaryDirectory(prefix=".agy-", dir=os.path.dirname(bin_path)) as tmp:
        staged = Path(tmp) / "agy"
        staged.symlink_to(target)
        if not os.path.islink(bin_path) or os.readlink(bin_path) != previous:
            sys.exit(f"Antigravity CLI destination changed during install: {bin_path}; rerun to reconcile.")
        os.replace(staged, bin_path)
PY
    STAGE=""
    echo "Antigravity CLI $AGY_VERSION installed at $BIN (background updates disabled)."
  else
    status=$?
    if ((status != 17)); then
      return "$status"
    fi
    if [[ -f "$BIN" && -x "$BIN" ]]; then
      echo "Antigravity CLI already exists at $BIN; leaving it untouched."
      return 0
    fi
    echo "Existing entry at $BIN is not a runnable executable; remove or repair it and rerun." >&2
    return 1
  fi
}

PROFILE=$(active_profile)
if [[ "$PROFILE" == worker ]] && ! command -v agy >/dev/null 2>&1 && [[ ! -d "$AGY_CONFIG_DIR" ]]; then
  echo "Antigravity CLI is not set up on this machine; skipping."
  exit 0
fi

if ! command -v python3 >/dev/null 2>&1 || ! python3 -c 'import sys; sys.exit(sys.version_info < (3, 9))'; then
  echo "Python 3.9 or newer is required to converge Antigravity CLI configuration." >&2
  exit 1
fi

if [[ "$PROFILE" != worker ]]; then
  # shellcheck source=config/versions.env
  source "$AGY_VERSIONS_FILE"
  # shellcheck source=libexec/lib/cli-version.sh
  source "$ROOT/libexec/lib/cli-version.sh"
  plan_agy_binary
  if [[ -n "$AGY_ACTION" ]]; then
    stage_agy_binary
  fi
fi

# Note: ~/.gemini/config/hooks.json applies globally across Antigravity CLI,
# App, and IDE (there is no CLI-only global hooks file). To opt out durably,
# set "enabled": false on "dotfiles-permission-guard" in ~/.gemini/config/hooks.json
# (removing the key will be restored on the next make ai / dot-install).
AGY_MODE="$MODE" \
  AGY_ROOT="$ROOT" \
  AGY_CONFIG_DIR="$AGY_CONFIG_DIR" \
  GEMINI_CONFIG_DIR="$GEMINI_CONFIG_DIR" \
  AGY_BACKUP_DIR="$BACKUP_DIR" \
  python3 - <<'PY'
from __future__ import annotations

import datetime
import fcntl
import json
import os
import shlex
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
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return
    if stat.S_ISLNK(st.st_mode):
        raise SystemExit(f"Refusing to manage symlinked target: {path}")
    if stat.S_ISDIR(st.st_mode):
        raise SystemExit(f"Refusing to overwrite directory target: {path}")
    if not stat.S_ISREG(st.st_mode):
        raise SystemExit(f"Refusing to manage non-regular target: {path}")


class ConcurrentModification(SystemExit):
    pass


Snapshot = tuple[int, int, int, int, int]


def file_identity(st: os.stat_result) -> Snapshot:
    return (st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_mode)


def stat_snapshot(path: Path) -> Snapshot | None:
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return None
    if not stat.S_ISREG(st.st_mode):
        raise SystemExit(f"Refusing to manage non-regular target: {path}")
    return file_identity(st)


def assert_unchanged(path: Path, expected_snapshot: Snapshot | None) -> None:
    try:
        current = stat_snapshot(path)
    except SystemExit as exc:
        raise ConcurrentModification(f"Concurrent modification detected on {path}; refusing to overwrite.") from exc
    if current != expected_snapshot:
        raise ConcurrentModification(f"Concurrent modification detected on {path}; refusing to overwrite.")


def read_json_object(path: Path) -> tuple[dict, bool, Snapshot | None]:
    snapshot = stat_snapshot(path)
    if snapshot is None:
        return {}, False, None
    raw = path.read_text(encoding="utf-8")
    if not raw.strip():
        return {}, False, snapshot
    try:
        parsed = json.loads(raw)
    except json.JSONDecodeError as exc:
        raise SystemExit(f"{path} is not valid JSON ({exc}); leaving it alone.") from exc
    if not isinstance(parsed, dict):
        raise SystemExit(f"{path} must contain a JSON object; leaving it alone.")
    return parsed, True, snapshot


def merge_rule_lists(base: list[str], existing: list[str]) -> list[str]:
    merged: list[str] = []
    seen: set[str] = set()
    for item in base + existing:
        if item not in seen:
            seen.add(item)
            merged.append(item)
    return merged


def build_merged_permissions(existing_settings: dict, desired_permissions: dict) -> dict:
    existing_perms = existing_settings.get("permissions")
    if existing_perms is None:
        existing_perms = {}
    elif not isinstance(existing_perms, dict):
        raise SystemExit(f"{settings_dest}: permissions must be a JSON object; leaving it alone.")

    for key in ("deny", "ask"):
        rules = existing_perms.get(key)
        if rules is not None and (not isinstance(rules, list) or not all(isinstance(item, str) for item in rules)):
            raise SystemExit(f"{settings_dest}: permissions.{key} must be an array of strings; leaving it alone.")

    return {
        "deny": merge_rule_lists(desired_permissions["deny"], existing_perms.get("deny") or []),
        "ask": merge_rule_lists(desired_permissions["ask"], existing_perms.get("ask") or []),
        "allow": list(desired_permissions["allow"]),
    }


def atomic_write(
    path: Path,
    data: bytes,
    file_mode: int,
    expected_snapshot: Snapshot | None,
) -> Snapshot:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(data)
        os.chmod(tmp_path, file_mode)
        published = file_identity(os.lstat(tmp_path))
        assert_unchanged(path, expected_snapshot)
        os.replace(tmp_path, path)
        return published
    except BaseException:
        tmp_path.unlink(missing_ok=True)
        raise


def backup_file(path: Path, timestamp: str, expected_snapshot: Snapshot | None) -> None:
    assert_unchanged(path, expected_snapshot)
    backup_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(backup_dir, 0o700)
    data = path.read_bytes()
    st = os.lstat(path)
    suffix = 0
    while True:
        candidate = f"{path.name}.bak.{timestamp}" if suffix == 0 else f"{path.name}.bak.{timestamp}.{suffix}"
        backup_path = backup_dir / candidate
        try:
            fd = os.open(backup_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            break
        except FileExistsError:
            suffix += 1
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(data)
        os.utime(backup_path, ns=(st.st_atime_ns, st.st_mtime_ns))
        os.chmod(backup_path, 0o600)
    except Exception:
        backup_path.unlink(missing_ok=True)
        raise
    print(f"Backed up {path} to {backup_path}")


if mode == "apply":
    # One stable inode per home, even if configuration directories are overridden.
    # Keep it open until this process exits, including through rollback.
    lock_path = Path(home) / ".gemini" / ".dotfiles-agy-config.lock"
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    lock_fd = os.open(lock_path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    if not stat.S_ISREG(os.fstat(lock_fd).st_mode):
        sys.exit(f"Not a regular lock file: {lock_path}")
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        sys.exit("Another Antigravity configuration apply is running; retry after it finishes.")

for target in (settings_dest, hook_dest, hooks_dest):
    validate_regular_target(target)

desired_settings = expand_home(json.loads(settings_src.read_text(encoding="utf-8")))
existing_settings, settings_had_content, settings_snapshot = read_json_object(settings_dest)
merged_permissions = build_merged_permissions(existing_settings, desired_settings["permissions"])
sandbox_value = existing_settings.get("enableTerminalSandbox")
sandbox_ok = type(sandbox_value) is bool and sandbox_value is desired_settings["enableTerminalSandbox"]
settings_content_needs_update = (
    not settings_dest.exists()
    or not settings_had_content
    or not sandbox_ok
    or existing_settings.get("permissions") != merged_permissions
)
settings_mode_needs_update = (
    settings_dest.exists()
    and not settings_content_needs_update
    and stat.S_IMODE(os.lstat(settings_dest).st_mode) != 0o600
)

hook_snapshot = stat_snapshot(hook_dest)
desired_hook_bytes = hook_src.read_bytes()
hook_needs_update = (
    not hook_dest.exists()
    or hook_dest.read_bytes() != desired_hook_bytes
    or stat.S_IMODE(os.lstat(hook_dest).st_mode) != 0o755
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
existing_hooks, hooks_had_content, hooks_snapshot = read_json_object(hooks_dest)
existing_guard_entry = existing_hooks.get("dotfiles-permission-guard")
if isinstance(existing_guard_entry, dict) and existing_guard_entry.get("enabled") is False:
    desired_guard_entry = {"enabled": False, **desired_guard_entry}
hooks_content_needs_update = (
    not hooks_dest.exists()
    or not hooks_had_content
    or existing_guard_entry != desired_guard_entry
)
hooks_mode_needs_update = (
    hooks_dest.exists()
    and not hooks_content_needs_update
    and stat.S_IMODE(os.lstat(hooks_dest).st_mode) != 0o600
)

if not (
    settings_content_needs_update
    or settings_mode_needs_update
    or hook_needs_update
    or hooks_content_needs_update
    or hooks_mode_needs_update
):
    print("Antigravity CLI configuration is up to date.")
    sys.exit(0)

if mode == "check":
    if hook_needs_update:
        print(f"[dry-run] Would update {hook_dest}")
    if hooks_content_needs_update:
        print(f"[dry-run] Would update {hooks_dest}")
    elif hooks_mode_needs_update:
        print(f"[dry-run] Would fix permissions on {hooks_dest} (0600)")
    if settings_content_needs_update:
        print(f"[dry-run] Would update {settings_dest}")
    elif settings_mode_needs_update:
        print(f"[dry-run] Would fix permissions on {settings_dest} (0600)")
    sys.exit(0)

ts = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")

hooks_prior_bytes = hooks_dest.read_bytes() if hooks_content_needs_update and hooks_snapshot else None
hooks_published_snapshot = None
status_messages: list[str] = []

# Publish the PreToolUse hook and registry before settings.json so a hook
# failure never leaves updated settings active without the guard hook.
if hook_needs_update:
    atomic_write(hook_dest, desired_hook_bytes, 0o755, hook_snapshot)
    status_messages.append(f"Updated {hook_dest}")

if hooks_content_needs_update:
    if hooks_had_content:
        backup_file(hooks_dest, ts, hooks_snapshot)
    merged_hooks = dict(existing_hooks)
    merged_hooks["dotfiles-permission-guard"] = desired_guard_entry
    payload = (json.dumps(merged_hooks, indent=2) + "\n").encode("utf-8")
    hooks_published_snapshot = atomic_write(hooks_dest, payload, 0o600, hooks_snapshot)
    status_messages.append(f"Updated {hooks_dest}")
elif hooks_mode_needs_update:
    assert hooks_snapshot is not None
    assert_unchanged(hooks_dest, hooks_snapshot)
    os.chmod(hooks_dest, 0o600)
    hooks_published_snapshot = (*hooks_snapshot[:4], stat.S_IFREG | 0o600)
    status_messages.append(f"Fixed permissions on {hooks_dest}")

try:
    if settings_content_needs_update:
        if settings_had_content:
            backup_file(settings_dest, ts, settings_snapshot)
        merged_settings = dict(existing_settings)
        if "$schema" not in merged_settings and "$schema" in desired_settings:
            merged_settings["$schema"] = desired_settings["$schema"]
        merged_settings["enableTerminalSandbox"] = desired_settings["enableTerminalSandbox"]
        merged_settings["permissions"] = merged_permissions
        payload = (json.dumps(merged_settings, indent=2) + "\n").encode("utf-8")
        atomic_write(settings_dest, payload, 0o600, settings_snapshot)
        status_messages.append(f"Updated {settings_dest}")
    elif settings_mode_needs_update:
        assert_unchanged(settings_dest, settings_snapshot)
        os.chmod(settings_dest, 0o600)
        status_messages.append(f"Fixed permissions on {settings_dest}")
except BaseException:
    if hooks_published_snapshot is not None:
        try:
            if hooks_snapshot is None:
                assert_unchanged(hooks_dest, hooks_published_snapshot)
                hooks_dest.unlink()
            elif hooks_prior_bytes is None:
                assert_unchanged(hooks_dest, hooks_published_snapshot)
                os.chmod(hooks_dest, stat.S_IMODE(hooks_snapshot[4]))
            else:
                atomic_write(hooks_dest, hooks_prior_bytes, stat.S_IMODE(hooks_snapshot[4]), hooks_published_snapshot)
            print(f"Reverted {hooks_dest} after settings update failure.", file=sys.stderr)
        except ConcurrentModification as conflict:
            print(f"WARNING: rollback conflict: {conflict}", file=sys.stderr)
        except Exception as revert_exc:
            print(f"WARNING: failed to revert {hooks_dest}: {revert_exc}", file=sys.stderr)
    raise

# Reporting must not roll back the registry after settings have committed.
for message in status_messages:
    print(message)
print("Restart agy to load the updated settings and hooks.")
PY

if [[ "$MODE" == apply && -n "$AGY_ACTION" ]]; then
  publish_agy_binary
fi
