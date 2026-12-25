"""Remove superseded Node patches/minors only when mise and the prefix agree."""

import json
import re
import subprocess
import sys
from pathlib import Path


def release(version):
    if re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        return tuple(map(int, version.split(".")))
    return ()


def prune(root):
    config = Path(__file__).resolve().parents[2] / "config/mise/config.toml"
    pin = re.search(r'^node = "([0-9.]+)"$', config.read_text(), re.MULTILINE)
    if not pin or not (root / pin[1] / "bin/node").is_file():
        return
    current = release(pin[1])
    # Like mise prune, this covers project configs and stubs mise has tracked.
    # Never prune the tool wholesale: some prefixes contain user-installed CLIs.
    result = subprocess.run(
        ["mise", "ls", "--prunable", "--json", "node"], capture_output=True, check=True
    )
    # mise can exit zero after skipping a broken project. Only ignore its
    # self-update notice, not warnings about incomplete project discovery.
    for line in result.stderr.decode().splitlines():
        if not re.fullmatch(r"mise WARN +(?:mise version [0-9.]+ available|To update, run mise self-update)", line):
            raise ValueError(line)
    for entry in json.loads(result.stdout):
        version = entry["version"]
        candidate = release(version)
        if not candidate or candidate[0] != current[0] or candidate >= current:
            continue
        prefix = root / version
        if (
            entry["active"]
            or not entry["installed"]
            or prefix.is_symlink()
            or Path(entry["install_path"]) != prefix
        ):
            continue
        # Node 26 bundles npm. Count even hidden entries, scopes and broken links.
        modules = prefix / "lib/node_modules"
        try:
            bundled_only = not modules.is_symlink() and {p.name for p in modules.iterdir()} == {"npm"}
        except OSError as exc:
            print(f"Keeping node@{version}: {exc}", file=sys.stderr)
            continue
        if not bundled_only:
            print(f"Keeping node@{version}: check global packages in {modules}", file=sys.stderr)
            continue
        # Older worker launchers link directly into the install.
        if (Path.home() / ".local/bin/node").resolve() == (prefix / "bin/node").resolve():
            print(f"Keeping node@{version}: update the worker launcher first", file=sys.stderr)
            continue
        subprocess.run(["mise", "uninstall", "--yes", f"node@{version}"], check=True)


if __name__ == "__main__":
    try:
        prune(Path(sys.argv[1]))
    except (OSError, ValueError, KeyError, TypeError, subprocess.CalledProcessError) as exc:
        print(f"Skipping Node cleanup: {exc}", file=sys.stderr)
