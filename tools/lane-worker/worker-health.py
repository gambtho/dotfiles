#!/usr/bin/env python3
"""Inspect a Pi lane worker and repair only a missing, stopped Pi installation."""

from __future__ import annotations

import fcntl
import json
import math
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[2]
HOME = Path.home()
AGENT = Path(os.environ.get("PI_CODING_AGENT_DIR", HOME / ".pi" / "agent"))
STATE_DIR = Path(
    os.environ.get(
        "WORKER_HEALTH_STATE_DIR",
        Path(os.environ.get("XDG_STATE_HOME", HOME / ".local" / "state"))
        / "dotfiles-worker-health",
    )
)
STATUS_FILE = STATE_DIR / "worker-health.json"
LOG_FILE = STATE_DIR / "worker-health.log"
LOCK_FILE = STATE_DIR / "worker-health.lock"
DISK_FLOOR_GIB = float(os.environ.get("WORKER_HEALTH_DISK_FLOOR_GIB", "10"))
REPAIR_TIMEOUT = float(os.environ.get("WORKER_HEALTH_REPAIR_TIMEOUT", "1200"))
EXTENSIONS = (
    "pi-agent-state.ts",
    "pi-prompt-state.ts",
    "rex-agent-state.ts",
    "lane-native-editor.ts",
    "lane-permissions.ts",
    "worktree-guard.ts",
)
RELATIVE_IMPORT = re.compile(r'\b(?:from|import)\s+"(\.{1,2}/[^"]+)"')
# Marks a worker whose controller supplies GitHub and model access, so it must
# have no sign-in of its own (tools/worker-vm/README.md).
CONTROLLER_MODE = HOME / ".dotfiles-controller-forge"
AGENTS = ("rush", "smart", "inspector", "deep", "review")


def result(state: str, detail: str) -> dict[str, str]:
    return {"state": state, "detail": detail}


def run(
    command: list[str],
    timeout: float = 10,
    *,
    kill_tree: bool = False,
    inherited_fds: tuple[int, ...] = (),
    environment: dict[str, str] | None = None,
) -> tuple[int, str]:
    try:
        process = subprocess.Popen(
            command,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            start_new_session=kill_tree,
            pass_fds=inherited_fds,
            env=environment,
        )
    except OSError:
        return 127, ""
    try:
        stdout, _ = process.communicate(timeout=timeout)
        return process.returncode, stdout.strip()
    except subprocess.TimeoutExpired:
        if kill_tree:
            try:
                os.killpg(process.pid, signal.SIGTERM)
            except OSError:
                pass
        else:
            process.terminate()
        try:
            process.communicate(timeout=2)
        except subprocess.TimeoutExpired:
            if not kill_tree:
                process.kill()
                process.communicate()
        if kill_tree:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except OSError:
                pass
            process.communicate()
        return 127, ""


def read_json_object(path: Path) -> dict[str, Any] | None:
    try:
        value = json.loads(path.read_text())
        return value if isinstance(value, dict) else None
    except (OSError, UnicodeError, json.JSONDecodeError):
        return None


def render_agent_dir(value: Any) -> Any:
    if isinstance(value, dict):
        return {
            render_agent_dir(key): render_agent_dir(item) for key, item in value.items()
        }
    if isinstance(value, list):
        return [render_agent_dir(item) for item in value]
    if isinstance(value, str):
        return value.replace("__PI_AGENT_DIR__", str(AGENT))
    return value


def linked_to(link: Path, source: Path) -> bool:
    try:
        return (
            link.is_symlink()
            and link.resolve(strict=True) == source.resolve(strict=True)
        )
    except (OSError, RuntimeError):
        return False


def missing_modules(entry: Path) -> list[str]:
    """Name the repository files an extension imports that cannot be read.

    Pi drops an extension whose import fails, so a good link alone does not
    show that its rules load.
    """
    missing: list[str] = []
    seen = {entry}
    pending = [entry]
    while pending:
        module = pending.pop()
        try:
            source = module.read_text()
        except (OSError, UnicodeError):
            # inspect_pi_resources reports the entry itself as a broken link.
            if module != entry:
                missing.append(module.name)
            continue
        for relative in RELATIVE_IMPORT.findall(source):
            target = Path(os.path.normpath(module.parent / relative))
            if target not in seen:
                seen.add(target)
                pending.append(target)
    return sorted(missing)


def inspect_pi_resources() -> tuple[bool, str]:
    broken: list[str] = []
    links = {
        AGENT / "AGENTS.md": ROOT / "ai" / "pi" / "AGENTS.md",
        AGENT / "keybindings.json": ROOT / "ai" / "pi" / "keybindings.json",
    }
    links.update(
        {
            AGENT / "extensions" / name: ROOT / "ai" / "pi" / "extensions" / name
            for name in EXTENSIONS
        }
    )
    links.update(
        {
            AGENT / "agents" / f"{name}.md": ROOT / "ai" / "pi" / "agents" / f"{name}.md"
            for name in AGENTS
        }
    )
    for link, source in links.items():
        if not linked_to(link, source):
            broken.append(link.name)
    modules = {
        module
        for name in EXTENSIONS
        for module in missing_modules(ROOT / "ai" / "pi" / "extensions" / name)
    }
    broken.extend(sorted(modules))

    permission = AGENT / "extensions" / "pi-permission-system" / "config.json"
    baseline = read_json_object(ROOT / "ai" / "pi" / "config" / "permission-system.json")
    runtime = read_json_object(permission)
    if (
        permission.is_symlink()
        or baseline is None
        or runtime is None
        or runtime.get("permission") != render_agent_dir(baseline.get("permission"))
    ):
        broken.append("permission rules")
    if broken:
        return False, "missing or wrong: " + ", ".join(broken[:3]) + (" (and more)" if len(broken) > 3 else "")
    return True, "authored links and permission rules match"


def inspect_pi_install() -> tuple[dict[str, str], bool, bool]:
    launcher = AGENT / "bin" / "pi"
    marker = AGENT / "install" / "managed-install.json"
    current = AGENT / "install" / "current-version"
    install_missing = not launcher.is_file() or not os.access(launcher, os.X_OK)
    marker_valid = False
    try:
        metadata = json.loads(marker.read_text())
        marker_valid = (
            isinstance(metadata, dict)
            and metadata.get("kind") == "pi-managed-install"
            and metadata.get("schemaVersion") == 1
            and metadata.get("layout") == "releases-v1"
        )
    except (OSError, UnicodeError, json.JSONDecodeError):
        pass
    install_missing = install_missing or not marker_valid

    expected = ""
    try:
        expected = current.read_text().strip()
    except (OSError, UnicodeError):
        pass
    install_missing = install_missing or not expected

    version = result("needs owner", "managed Pi installation is incomplete")
    actual = ""
    if not install_missing:
        code, actual = run([str(launcher), "--version"])
        if code != 0 or not actual:
            version = result("needs owner", "Pi cannot report its version")
            install_missing = True
        elif actual == expected:
            version = result("ok", "Pi matches the managed release")
        else:
            version = result("needs owner", "Pi version does not match the managed release")

    resources_ok, _ = inspect_pi_resources()
    return version, not install_missing, resources_ok


def pi_is_running() -> bool | None:
    code, _ = run(
        [
            "pgrep",
            "-f",
            r"(^|[ /])pi(-rpc)?( |$)|/pi-coding-agent/dist/(bundle/)?cli\.js( |$)",
        ]
    )
    if code == 0:
        return True
    if code == 1:
        return False
    return None


def repair_pi_if_needed(
    install_present: bool, resources_ok: bool, lock_descriptor: int
) -> dict[str, str]:
    if install_present and resources_ok:
        return result("ok", "no repair needed")
    running = pi_is_running()
    if running is True:
        return result("deferred", "Pi resources need repair, but Pi is running")
    if running is None:
        return result("needs owner", "cannot determine whether Pi is running; repair refused")

    environment = os.environ.copy()
    environment["WORKER_HEALTH_REPAIR_CHILD"] = "1"
    environment["WORKER_HEALTH_LOCK_FD"] = str(lock_descriptor)
    code, _ = run(
        [sys.executable, str(Path(__file__).resolve()), "--repair-child"],
        timeout=max(5.0, REPAIR_TIMEOUT + 5.0),
        kill_tree=True,
        inherited_fds=(lock_descriptor,),
        environment=environment,
    )
    if code != 0:
        return result("needs owner", "Pi-only repair failed")
    version, install_after, resources_after = inspect_pi_install()
    if version["state"] == "ok" and install_after and resources_after:
        return result("repaired", "ran the Pi-only installer and restored managed resources")
    return result("needs owner", "Pi-only repair did not restore the managed installation")


def check_auth() -> dict[str, str]:
    if CONTROLLER_MODE.exists():
        return result("ok", "not needed: the controller supplies model access")
    path = AGENT / "auth.json"
    if path.is_symlink() or not path.is_file():
        return result("needs owner", "GitHub Copilot sign-in is missing")
    try:
        payload = json.loads(path.read_text())
        provider = payload.get("github-copilot") if isinstance(payload, dict) else None
        if isinstance(provider, dict) and provider.get("type") == "oauth":
            expires = provider.get("expires")
            fields_ok = all(
                isinstance(provider.get(name), str) and bool(provider[name])
                for name in ("access", "refresh")
            )
            if isinstance(expires, bool):
                expiry_ok = False
            elif isinstance(expires, int):
                expiry_ok = -sys.float_info.max <= expires <= sys.float_info.max
            elif isinstance(expires, float):
                expiry_ok = math.isfinite(expires)
            else:
                expiry_ok = False
            if fields_ok and expiry_ok:
                return result("ok", "GitHub Copilot OAuth entry has the expected shape")
    except (OSError, UnicodeError, json.JSONDecodeError):
        pass
    return result("needs owner", "GitHub Copilot sign-in file has an invalid shape")


def check_gh() -> dict[str, str]:
    if CONTROLLER_MODE.exists():
        return result("ok", "not needed: the controller supplies GitHub access")
    code, _ = run(["gh", "auth", "status"], timeout=30)
    return result("ok", "GitHub CLI is authenticated") if code == 0 else result(
        "needs owner", "GitHub CLI authentication is unavailable"
    )


def check_rex() -> dict[str, str]:
    # Without a server selector or terminal context, the CLI uses the same
    # platform-specific socket lookup as the local Rex server. Do not guess a
    # path from the timer's environment. Keep only the local runtime override.
    env = {
        key: value
        for key, value in os.environ.items()
        if not key.startswith("REX_") or key == "REX_RUNTIME_DIR"
    }
    code, output = run(
        ["rex", "--autostart=false", "--timeout", "2s", "whoami", "--json"],
        timeout=5,
        environment=env,
    )
    if code == 0:
        try:
            identity = json.loads(output)
        except json.JSONDecodeError:
            identity = None
        if isinstance(identity, dict):
            endpoint = identity.get("endpoint")
            if isinstance(endpoint, str) and endpoint.startswith("unix:///"):
                return result("ok", "local Rex socket is responding")
    return result("needs owner", "local Rex socket is unavailable (check Rex and its CLI)")


def check_node_python() -> dict[str, str]:
    node = shutil.which("node")
    python = shutil.which("python3")
    missing = [name for name, path in (("node", node), ("python3", python)) if path is None]
    if missing:
        return result("needs owner", "missing on the lane PATH: " + ", ".join(missing))
    assert node is not None
    code, _ = run([node, "--version"], kill_tree=True)
    if code != 0:
        return result("needs owner", f"node --version failed at {node}")
    return result("ok", "node runs and python3 resolves on the lane PATH")


def check_disk() -> dict[str, str]:
    try:
        free = shutil.disk_usage(HOME).free
    except OSError:
        return result("needs owner", "cannot measure free disk space")
    floor = int(DISK_FLOOR_GIB * 1024 * 1024 * 1024)
    if free > floor:
        return result("ok", f"free space is above the {DISK_FLOOR_GIB:g} GiB fleet floor")
    return result("needs owner", f"free space is at or below the {DISK_FLOOR_GIB:g} GiB fleet floor")


def write_status(payload: dict[str, Any]) -> None:
    STATE_DIR.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(STATE_DIR, 0o700)
    fd, temporary = tempfile.mkstemp(prefix="worker-health.", dir=STATE_DIR)
    try:
        with os.fdopen(fd, "w") as stream:
            json.dump(payload, stream, sort_keys=True)
            stream.write("\n")
            stream.flush()
            os.fsync(stream.fileno())
        os.chmod(temporary, 0o600)
        os.replace(temporary, STATUS_FILE)
    except BaseException:
        try:
            os.unlink(temporary)
        except OSError:
            pass
        raise


def append_log(lines: list[str]) -> None:
    STATE_DIR.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(STATE_DIR, 0o700)
    descriptor = os.open(LOG_FILE, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    try:
        os.fchmod(descriptor, 0o600)
        os.write(descriptor, ("\n".join(lines) + "\n").encode())
    finally:
        os.close(descriptor)


def acquire_run_lock() -> int | None:
    STATE_DIR.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(STATE_DIR, 0o700)
    descriptor = os.open(LOCK_FILE, os.O_RDWR | os.O_CREAT, 0o600)
    os.fchmod(descriptor, 0o600)
    try:
        fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        os.close(descriptor)
        return None
    return descriptor


def run_checks(timer: bool, lock_descriptor: int) -> int:
    version, install_present, resources_ok = inspect_pi_install()
    repair = repair_pi_if_needed(install_present, resources_ok, lock_descriptor)
    if repair["state"] == "repaired":
        version, _, _ = inspect_pi_install()
    resources_after, _ = inspect_pi_resources()
    resources = result(
        "ok" if resources_after else "needs owner",
        "authored links and permission rules match" if resources_after else "managed Pi resources are incomplete",
    )

    checks = {
        "pi-version": version,
        "pi-resources": resources,
        "pi-repair": repair,
        "pi-auth": check_auth(),
        "gh-auth": check_gh(),
        "rex": check_rex(),
        "node-python": check_node_python(),
        "disk": check_disk(),
    }
    overall = "ok" if all(item["state"] in {"ok", "repaired"} for item in checks.values()) else "needs owner"
    payload = {
        "checked_at": datetime.now(timezone.utc).isoformat(),
        "overall": overall,
        "checks": checks,
    }
    write_status(payload)
    lines = [
        f'{item["state"]} {name} {item["detail"]}'
        for name, item in checks.items()
    ]
    lines.append("json " + json.dumps(payload, sort_keys=True))
    print("\n".join(lines))
    if timer:
        append_log(lines)
    return 0 if overall == "ok" else 1


def run_repair_child() -> int:
    if os.environ.get("WORKER_HEALTH_REPAIR_CHILD") != "1":
        return 2
    try:
        lock_descriptor = int(os.environ["WORKER_HEALTH_LOCK_FD"])
    except (KeyError, ValueError):
        return 2
    code, _ = run(
        ["bash", str(ROOT / "ai" / "pi" / "install.sh")],
        timeout=REPAIR_TIMEOUT,
        kill_tree=True,
        inherited_fds=(lock_descriptor,),
    )
    return code


def main(arguments: list[str] | None = None) -> int:
    arguments = arguments or []
    if arguments == ["--repair-child"]:
        return run_repair_child()
    if arguments not in ([], ["--timer"]):
        print("usage: worker-health.py [--timer]", file=sys.stderr)
        return 2
    lock = acquire_run_lock()
    if lock is None:
        print("repair in progress; another worker health run owns the lock")
        return 0
    try:
        return run_checks(arguments == ["--timer"], lock)
    finally:
        os.close(lock)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
