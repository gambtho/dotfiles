#!/usr/bin/env python3
"""Find local Node and Python runtimes and check their versions with OSV."""

from __future__ import annotations

import argparse
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.request
from collections.abc import Callable, Iterable
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[2]
ADVISORIES_SCRIPT = ROOT / "libexec" / "check_pinned_advisories.py"


def load_advisories():
    spec = importlib.util.spec_from_file_location(
        "check_pinned_advisories_runtime", ADVISORIES_SCRIPT
    )
    if spec is None or spec.loader is None:
        raise ImportError(f"cannot load {ADVISORIES_SCRIPT}")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


advisories = load_advisories()
DEFAULT_MAX_ENTRIES = int(os.environ.get("RUNTIME_ADVISORY_MAX_ENTRIES", "1000000"))
DEFAULT_MAX_RUNTIMES = int(os.environ.get("RUNTIME_ADVISORY_MAX_RUNTIMES", "5000"))
DEFAULT_MAX_QUERIES = int(os.environ.get("RUNTIME_ADVISORY_MAX_QUERIES", "100"))
DEFAULT_DEADLINE_SECONDS = float(
    os.environ.get("RUNTIME_ADVISORY_DEADLINE_SECONDS", "50")
)
VERSION_TIMEOUT = float(os.environ.get("RUNTIME_ADVISORY_VERSION_TIMEOUT", "3"))
NODE_RELEASE_INDEX = "https://nodejs.org/dist/index.json"
UV_PYTHON_RELEASE_INDEX = (
    "https://api.github.com/repos/astral-sh/python-build-standalone/releases?per_page=20"
)
CPYTHON_RELEASE_INDEX = "https://api.github.com/repos/python/cpython/tags?per_page=100"
PRUNED_DIRECTORY_NAMES = {".git", "__pycache__", "node_modules", "target"}
PRUNED_PATH_SEQUENCES = (
    ("go", "pkg", "mod"),
    ("go", "pkg", "sumdb"),
    (".npm", "_cacache"),
    (".cache", "go-build"),
    (".cache", "pip"),
    (".cache", "mise", "python", "pyenv"),
    (".cache", "uv", "archive-v0"),
    (".cache", "uv", "sdists-v1"),
    (".cache", "uv", "sdists-v2"),
    (".cache", "uv", "wheels-v1"),
    (".cache", "uv", "wheels-v2"),
    (".local", "share", "mise", "shims"),
)
PRUNED_TMP_DIRECTORY_PREFIXES = (
    "analyzer-fs-",
    "go-build",
    "systemd-private-",
)
PRUNED_TMP_DIRECTORY_NAMES = {"qualys_download", "snap-private-tmp"}
NODE_NAME = re.compile(r"^node(?:\.exe)?$")
PYTHON_NAME = re.compile(r"^python(?:\d+(?:\.\d+)*)?(?:\.exe)?$")
VERSION_VALUE = re.compile(r"\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?")

Query = Callable[[str, dict[str, Any]], Any]
PackageOwner = Callable[[Path], tuple[str, str] | None]
ReleaseLookup = Callable[[str, str, float], list[str]]


def runtime_kind(name: str) -> str | None:
    if NODE_NAME.fullmatch(name):
        return "node"
    if PYTHON_NAME.fullmatch(name):
        return "python"
    return None


def normalize_version(kind: str, output: str) -> str | None:
    prefix = "Python " if kind == "python" else "v"
    normalized = output.strip().splitlines()[0] if output.strip() else ""
    if kind == "python" and not normalized.startswith(prefix):
        return None
    if kind == "node" and not normalized.lower().startswith(prefix):
        return None
    match = VERSION_VALUE.search(normalized)
    return match.group(0) if match else None


def read_version(path: Path, kind: str) -> tuple[str | None, str | None]:
    try:
        completed = subprocess.run(
            [str(path), "--version"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=VERSION_TIMEOUT,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        return None, f"cannot read version: {error}"
    if completed.returncode != 0:
        return None, f"--version exited {completed.returncode}"
    if completed.returncode == 0 and not completed.stdout.strip():
        return None, "empty --version output from wrapper"
    version = normalize_version(kind, completed.stdout)
    if version is None:
        return None, "--version returned an unrecognized version"
    return version, None


def containing_folder_size(path: Path) -> int:
    try:
        return sum(item.stat(follow_symlinks=False).st_size for item in path.parent.iterdir())
    except OSError:
        return -1


def _has_path_sequence(parts: tuple[str, ...], sequence: tuple[str, ...]) -> bool:
    width = len(sequence)
    return any(parts[index : index + width] == sequence for index in range(len(parts)))


def should_prune_directory(path: Path) -> bool:
    if path.name == "node_modules" and _has_path_sequence(path.parts, (".npm", "_npx")):
        return False
    if path.name in PRUNED_DIRECTORY_NAMES:
        return True
    if path.parent == Path("/tmp") and (
        path.name in PRUNED_TMP_DIRECTORY_NAMES
        or path.name.startswith(PRUNED_TMP_DIRECTORY_PREFIXES)
    ):
        return True
    return any(_has_path_sequence(path.parts, sequence) for sequence in PRUNED_PATH_SEQUENCES)


def prune_subdirectories(directory: Path, names: list[str]) -> int:
    kept: list[str] = []
    pruned = 0
    for name in names:
        path = directory / name
        if should_prune_directory(path):
            pruned += 1
            continue
        kept.append(name)
    names[:] = kept
    return pruned


def resolved_runtime_path(path: Path) -> Path | None:
    try:
        resolved = path.resolve(strict=True)
    except (OSError, RuntimeError):
        return None
    return resolved


def lane_node_runtime(launcher: Path) -> Path | None:
    # Ask the managed launcher which real Node it runs, so the installation
    # rather than the dispatcher is counted and named in advisory results.
    try:
        completed = subprocess.run(
            [str(launcher), "-p", "process.execPath"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=VERSION_TIMEOUT,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    target = Path(completed.stdout.strip())
    if completed.returncode != 0 or not target.is_absolute():
        return None
    resolved = resolved_runtime_path(target)
    return resolved if resolved != launcher else None


def containing_venv(path: Path) -> Path | None:
    if path.parent.name not in {"bin", "Scripts"}:
        return None
    root = path.parent.parent
    return root if (root / "pyvenv.cfg").is_file() else None


def runtime_source(path: Path) -> str:
    parts = path.parts
    if _has_path_sequence(parts, (".local", "share", "mise", "installs")):
        return "mise"
    if _has_path_sequence(parts, (".local", "share", "uv", "python")):
        return "uv-python"
    if _has_path_sequence(parts, (".cache", "ms-playwright")) or _has_path_sequence(
        parts, ("site-packages", "playwright")
    ):
        return "playwright"
    return "unknown"


def dpkg_owner(path: Path) -> tuple[str, str] | None:
    if not path.is_relative_to(Path("/usr")) and not path.is_relative_to(Path("/bin")):
        return None
    command = shutil.which("dpkg-query")
    if command is None:
        return None
    owner = subprocess.run(
        [command, "-S", str(path)],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
        timeout=VERSION_TIMEOUT,
        check=False,
    )
    if owner.returncode != 0:
        return None
    package = owner.stdout.split(":", 1)[0].strip()
    version = subprocess.run(
        [command, "-W", "-f=${binary:Package}\t${Version}", package],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
        timeout=VERSION_TIMEOUT,
        check=False,
    )
    if version.returncode != 0:
        return None
    fields = version.stdout.strip().split("\t", 1)
    return (fields[0], fields[1]) if len(fields) == 2 else None


def get_json(url: str, timeout: float = 20) -> Any:
    request = urllib.request.Request(
        url,
        headers={"Accept": "application/json", "User-Agent": "dotfiles-runtime-advisories"},
    )
    with urllib.request.urlopen(request, timeout=timeout) as response:
        return json.load(response)


def available_source_versions(source: str, kind: str, timeout: float = 20) -> list[str]:
    if source == "mise" and kind == "node":
        return [
            str(row["version"]).lstrip("v")
            for row in get_json(NODE_RELEASE_INDEX, timeout)
        ]
    if source == "mise" and kind == "python":
        return sorted(
            {
                str(row["name"]).lstrip("v")
                for row in get_json(CPYTHON_RELEASE_INDEX, timeout)
                if re.fullmatch(r"v\d+\.\d+\.\d+", str(row.get("name", "")))
            },
            key=advisories._version_key,
        )
    if source == "uv-python" and kind == "python":
        versions: set[str] = set()
        for release in get_json(UV_PYTHON_RELEASE_INDEX, timeout):
            for asset in release.get("assets", []):
                match = re.search(
                    r"cpython-(\d+\.\d+\.\d+)(?=[+-])", asset.get("name", "")
                )
                if match:
                    versions.add(match.group(1))
        return sorted(versions, key=advisories._version_key)
    if source == "playwright":
        raise ValueError("Playwright release metadata does not expose bundled runtime versions")
    raise ValueError(f"no release index is defined for {source} {kind}")


def newer_build_verdict(
    runtime: dict[str, Any],
    release_lookup: ReleaseLookup,
    deadline: float,
    release_cache: dict[tuple[str, str], list[str]],
) -> dict[str, Any]:
    fixed_versions = runtime["fixed_versions"]
    source = runtime["source"]
    if not fixed_versions:
        return {
            "status": "unknown",
            "version": None,
            "source": source,
            "reason": "OSV did not list a fixed version",
        }
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        return {
            "status": "unknown",
            "version": None,
            "source": source,
            "reason": "scan time limit reached",
        }
    key = (source, runtime["runtime"])
    try:
        available = release_cache.get(key)
        if available is None:
            available = release_lookup(source, runtime["runtime"], min(20, remaining))
            release_cache[key] = available
    except (
        AttributeError,
        KeyError,
        OSError,
        TypeError,
        UnicodeError,
        ValueError,
        urllib.error.URLError,
    ) as error:
        return {
            "status": "unknown",
            "version": None,
            "source": source,
            "reason": str(error) or type(error).__name__,
        }
    current = advisories._version_key(runtime["version"])
    fixed = max(advisories._version_key(value) for value in fixed_versions)
    candidates = sorted(
        {
            version
            for version in available
            if advisories._version_key(version) > current
            and advisories._version_key(version) >= fixed
        },
        key=advisories._version_key,
    )
    if candidates:
        return {
            "status": "available",
            "version": candidates[0],
            "source": source,
            "reason": "source has a build at or above all listed fixed versions",
        }
    return {
        "status": "unavailable",
        "version": None,
        "source": source,
        "reason": "source release index has no newer build at or above all fixes",
    }


def discover_runtimes(
    roots: Iterable[Path],
    *,
    max_entries: int,
    max_runtimes: int,
    deadline: float,
    package_owner: PackageOwner,
) -> tuple[list[dict[str, Any]], list[str], dict[str, int]]:
    runtimes: dict[tuple[str, Path], dict[str, Any]] = {}
    skipped: list[str] = []
    entries = 0
    pruned_directories = 0
    stopped = False
    data_home = Path(os.environ.get("XDG_DATA_HOME") or Path.home() / ".local/share")
    lane_node_launcher = resolved_runtime_path(data_home / "lane-worker/node/node")

    def walk_error(error: OSError) -> None:
        skipped.append(f"cannot scan {error.filename or 'directory'}: {error.strerror or error}")

    for root in roots:
        if stopped:
            break
        if not root.exists():
            skipped.append(f"{root}: root not found")
            continue
        for directory, names, files in os.walk(root, followlinks=False, onerror=walk_error):
            if time.monotonic() >= deadline:
                skipped.append("scan stopped at time limit")
                stopped = True
                break
            directory_path = Path(directory)
            candidates = sorted(names + files)
            pruned_directories += prune_subdirectories(directory_path, names)
            for name in candidates:
                entries += 1
                if entries > max_entries:
                    skipped.append(f"scan stopped at entry limit ({max_entries})")
                    stopped = True
                    break
                kind = runtime_kind(name)
                if kind is None:
                    continue
                path = directory_path / name
                try:
                    if path.is_dir() or not path.is_file() or not os.access(path, os.X_OK):
                        continue
                except OSError:
                    skipped.append(f"{path}: cannot inspect candidate")
                    continue
                canonical = resolved_runtime_path(path)
                if canonical is None:
                    skipped.append(f"{path}: cannot resolve runtime")
                    continue
                if kind == "node" and canonical == lane_node_launcher:
                    target = lane_node_runtime(canonical)
                    if target is None:
                        skipped.append(f"{path}: lane-worker launcher did not resolve a Node runtime")
                        continue
                    canonical = target
                key = (kind, canonical)
                existing = runtimes.get(key)
                if existing is None and len(runtimes) >= max_runtimes:
                    skipped.append(f"scan stopped at runtime limit ({max_runtimes})")
                    stopped = True
                    break
                if existing is None:
                    version, error = read_version(canonical, kind)
                    if error:
                        if error != "empty --version output from wrapper":
                            skipped.append(f"{path}: {error}")
                        continue
                    assert version is not None
                    try:
                        owner = package_owner(canonical)
                    except (OSError, subprocess.SubprocessError, ValueError) as error:
                        owner = None
                        skipped.append(f"{canonical}: cannot determine package owner: {error}")
                    folder_size = containing_folder_size(canonical)
                    if folder_size < 0:
                        skipped.append(f"{canonical}: cannot measure containing folder")
                    existing = {
                        "runtime": kind,
                        "path": str(canonical),
                        "version": version,
                        "source": "distribution" if owner else runtime_source(canonical),
                        "folder_size_bytes": folder_size,
                        "alias_count": 0,
                        "paths": [str(canonical)],
                        "venv_count": 0,
                        "venv_folders": [],
                        "_venv_folders": {},
                        "advisory_status": "distro-managed" if owner else "pending",
                        "advisories": [],
                        "fixed_versions": [],
                        "advisory_error": None,
                        "package": owner[0] if owner else None,
                        "package_version": owner[1] if owner else None,
                        "newer_build": None,
                    }
                    runtimes[key] = existing
                if path != canonical and str(path) not in existing["paths"]:
                    existing["paths"].append(str(path))
                    existing["alias_count"] += 1
                venv = containing_venv(path)
                if venv is not None and str(venv) not in existing["_venv_folders"]:
                    existing["_venv_folders"][str(venv)] = containing_folder_size(path)
            if stopped:
                break
    result = []
    for runtime in runtimes.values():
        folders = runtime.pop("_venv_folders")
        runtime["paths"] = sorted(runtime["paths"])
        runtime["venv_folders"] = [
            {"path": path, "size_bytes": size}
            for path, size in sorted(folders.items(), key=lambda item: (-item[1], item[0]))[:5]
        ]
        runtime["venv_count"] = len(folders)
        result.append(runtime)
    return result, skipped, {
        "entries_scanned": entries,
        "pruned_directories": pruned_directories,
    }


def advisory_pin(kind: str, version: str) -> Any:
    package = "node" if kind == "node" else "python"
    return advisories.Pin("runtime", package, version, "Bitnami", package, ("local runtime",))


def scan_runtimes(
    roots: Iterable[Path],
    *,
    query: Query = advisories.post_json,
    package_owner: PackageOwner = dpkg_owner,
    release_lookup: ReleaseLookup = available_source_versions,
    max_entries: int = DEFAULT_MAX_ENTRIES,
    max_runtimes: int = DEFAULT_MAX_RUNTIMES,
    max_queries: int = DEFAULT_MAX_QUERIES,
    deadline_seconds: float = DEFAULT_DEADLINE_SECONDS,
) -> dict[str, Any]:
    deadline = time.monotonic() + deadline_seconds
    runtimes, skipped, traversal = discover_runtimes(
        roots,
        max_entries=max_entries,
        max_runtimes=max_runtimes,
        deadline=deadline,
        package_owner=package_owner,
    )
    groups: dict[tuple[str, str], list[dict[str, Any]]] = {}
    for runtime in runtimes:
        if runtime["advisory_status"] == "pending":
            groups.setdefault((runtime["runtime"], runtime["version"]), []).append(runtime)

    query_count = 0
    ordered_groups = sorted(groups.items())
    for offset, ((kind, version), members) in enumerate(ordered_groups):
        if offset >= max_queries:
            skipped.append(
                f"{kind} {version}: not queried (OSV query limit {max_queries})"
            )
            for member in members:
                member["advisory_status"] = "unknown"
                member["advisory_error"] = "OSV query limit reached"
            continue
        if time.monotonic() >= deadline:
            skipped.append(f"{kind} {version}: not queried (time limit)")
            for member in members:
                member["advisory_status"] = "unknown"
                member["advisory_error"] = "scan time limit reached"
            continue
        pin = advisory_pin(kind, version)
        payload = {
            "package": {"ecosystem": pin.ecosystem, "name": pin.package},
            "version": pin.version,
        }
        try:
            query_count += 1
            response = query(advisories.OSV_QUERY, payload)
            vulnerability_rows = []
            fixed_versions: set[str] = set()
            for vulnerability in response.get("vulns", []):
                fixed = advisories._fixed_version(vulnerability, pin)
                vulnerability_rows.append(
                    {
                        "advisory": advisories._advisory_id(vulnerability),
                        "summary": str(
                            vulnerability.get("summary")
                            or vulnerability.get("details")
                            or "No summary"
                        ),
                        "fixed": fixed,
                    }
                )
                if fixed != "not listed":
                    fixed_versions.add(fixed)
            for member in members:
                member["advisory_status"] = "flagged" if vulnerability_rows else "clean"
                member["advisories"] = vulnerability_rows
                member["fixed_versions"] = sorted(
                    fixed_versions, key=advisories._version_key
                )
        except (
            AttributeError,
            OSError,
            TypeError,
            UnicodeError,
            ValueError,
            urllib.error.URLError,
        ) as error:
            for member in members:
                member["advisory_status"] = "unknown"
                member["advisory_error"] = str(error) or type(error).__name__

    release_cache: dict[tuple[str, str], list[str]] = {}
    for runtime in runtimes:
        if runtime["advisory_status"] == "flagged":
            runtime["newer_build"] = newer_build_verdict(
                runtime, release_lookup, deadline, release_cache
            )
        elif runtime["advisory_status"] == "distro-managed":
            runtime["newer_build"] = {
                "status": "not-applicable",
                "version": None,
                "source": "distribution",
                "reason": "distro security updates cover this package",
            }

    flagged = sum(item["advisory_status"] == "flagged" for item in runtimes)
    unknown = sum(item["advisory_status"] == "unknown" for item in runtimes)
    distro_managed = sum(item["advisory_status"] == "distro-managed" for item in runtimes)
    if skipped:
        unknown = max(unknown, 1)
    if unknown:
        status = "unknown"
    elif flagged:
        status = "flagged"
    else:
        status = "clean"
    return {
        "status": status,
        "counts": {
            "runtimes": len(runtimes),
            "runtime_copies": sum(1 + item["alias_count"] for item in runtimes),
            "venvs": sum(item["venv_count"] for item in runtimes),
            "versions_queried": query_count,
            "flagged": flagged,
            "distro_managed": distro_managed,
            "unknown": unknown,
            "skipped": len(skipped),
            **traversal,
        },
        "runtimes": sorted(runtimes, key=lambda item: item["path"]),
        "skipped": skipped,
    }


def human_size(size: int) -> str:
    if size < 0:
        return "unknown"
    value = float(size)
    for unit in ("B", "KiB", "MiB", "GiB"):
        if value < 1024 or unit == "GiB":
            return f"{value:.0f}{unit}" if unit == "B" else f"{value:.1f}{unit}"
        value /= 1024
    return f"{size}B"


def print_table(report: dict[str, Any]) -> None:
    print("STATUS          RUNTIME VERSION       SOURCE      FOLDER       PATH")
    print("--------------  ------- ------------- ----------- ------------ ----")
    for runtime in report["runtimes"]:
        print(
            f'{runtime["advisory_status"]:<14}  {runtime["runtime"]:<7} '
            f'{runtime["version"]:<13} {runtime["source"]:<11} '
            f'{human_size(runtime["folder_size_bytes"]):<12} {runtime["path"]}'
        )
        if runtime["package"]:
            print(f'        distro package: {runtime["package"]} {runtime["package_version"]}')
        if runtime["advisories"]:
            fixes = ", ".join(runtime["fixed_versions"]) or "not listed"
            ids = [item["advisory"] for item in runtime["advisories"]]
            shown = ", ".join(ids[:5])
            if len(ids) > 5:
                shown += f", +{len(ids) - 5} more"
            print(f"        advisories: {len(ids)} ({shown}); fixed: {fixes}")
        newer = runtime["newer_build"]
        if newer and newer["status"] not in {"not-applicable"}:
            version = newer["version"] or newer["status"]
            print(f'        newer {newer["source"]} build: {version} ({newer["reason"]})')
        if runtime["venv_count"]:
            folders = ", ".join(
                f'{item["path"]} ({human_size(item["size_bytes"])})'
                for item in runtime["venv_folders"]
            )
            print(f'        venvs: {runtime["venv_count"]}; largest: {folders}')
        if runtime["alias_count"]:
            print(f'        aliases: {runtime["alias_count"]}')
        if runtime["advisory_error"]:
            print(f'        unknown: {runtime["advisory_error"]}')
    if report["skipped"]:
        print("Skipped:")
        for item in report["skipped"]:
            print(f"  - {item}")
    counts = report["counts"]
    print(
        f'summary: {report["status"]}; runtimes={counts["runtimes"]}; '
        f'copies={counts["runtime_copies"]}; venvs={counts["venvs"]}; '
        f'versions_queried={counts["versions_queried"]}; '
        f'flagged={counts["flagged"]}; distro_managed={counts["distro_managed"]}; '
        f'unknown={counts["unknown"]}; skipped={counts["skipped"]}; '
        f'entries={counts["entries_scanned"]}; pruned={counts["pruned_directories"]}'
    )


def main(
    arguments: list[str] | None = None,
    *,
    roots: tuple[Path, ...] | None = None,
    query: Query = advisories.post_json,
    max_entries: int = DEFAULT_MAX_ENTRIES,
    max_runtimes: int = DEFAULT_MAX_RUNTIMES,
    max_queries: int = DEFAULT_MAX_QUERIES,
    deadline_seconds: float = DEFAULT_DEADLINE_SECONDS,
) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--json", action="store_true", help="print machine-readable JSON")
    args = parser.parse_args(arguments)
    selected_roots = roots or (Path.home(), Path("/tmp"))
    report = scan_runtimes(
        selected_roots,
        query=query,
        max_entries=max_entries,
        max_runtimes=max_runtimes,
        max_queries=max_queries,
        deadline_seconds=deadline_seconds,
    )
    if args.json:
        print(json.dumps(report, indent=2, sort_keys=True))
    else:
        print_table(report)
    if report["status"] == "clean":
        return 0
    if report["status"] == "flagged":
        return 1
    return 2


if __name__ == "__main__":
    sys.exit(main())
