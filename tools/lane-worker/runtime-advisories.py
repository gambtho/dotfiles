#!/usr/bin/env python3
"""Find local Node and Python runtimes and check their versions with OSV."""

from __future__ import annotations

import argparse
import importlib.util
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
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
NODE_NAME = re.compile(r"^node(?:\.exe)?$")
PYTHON_NAME = re.compile(r"^python(?:\d+(?:\.\d+)*)?(?:\.exe)?$")
VERSION_VALUE = re.compile(r"\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?")

Query = Callable[[str, dict[str, Any]], Any]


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
    version = normalize_version(kind, completed.stdout)
    if version is None:
        return None, "--version returned an unrecognized version"
    return version, None


def containing_folder_size(path: Path) -> int:
    try:
        return sum(item.stat(follow_symlinks=False).st_size for item in path.parent.iterdir())
    except OSError:
        return -1


def discover_runtimes(
    roots: Iterable[Path],
    *,
    max_entries: int,
    max_runtimes: int,
    deadline: float,
) -> tuple[list[dict[str, Any]], list[str]]:
    runtimes: list[dict[str, Any]] = []
    skipped: list[str] = []
    entries = 0
    stopped = False

    def walk_error(error: OSError) -> None:
        skipped.append(f"cannot scan {error.filename or 'directory'}: {error.strerror or error}")
    for root in roots:
        if stopped:
            break
        if not root.exists():
            skipped.append(f"{root}: root not found")
            continue
        for directory, names, files in os.walk(
            root, followlinks=False, onerror=walk_error
        ):
            if time.monotonic() >= deadline:
                skipped.append("scan stopped at time limit")
                stopped = True
                break
            candidates = sorted(names + files)
            for name in candidates:
                entries += 1
                if entries > max_entries:
                    skipped.append(f"scan stopped at entry limit ({max_entries})")
                    stopped = True
                    break
                kind = runtime_kind(name)
                if kind is None:
                    continue
                path = Path(directory) / name
                try:
                    if path.is_dir() or not path.is_file() or not os.access(path, os.X_OK):
                        continue
                except OSError:
                    skipped.append(f"{path}: cannot inspect candidate")
                    continue
                if len(runtimes) >= max_runtimes:
                    skipped.append(f"scan stopped at runtime limit ({max_runtimes})")
                    stopped = True
                    break
                version, error = read_version(path, kind)
                if error:
                    skipped.append(f"{path}: {error}")
                    continue
                assert version is not None
                folder_size = containing_folder_size(path)
                if folder_size < 0:
                    skipped.append(f"{path}: cannot measure containing folder")
                runtimes.append(
                    {
                        "runtime": kind,
                        "path": str(path),
                        "version": version,
                        "folder_size_bytes": folder_size,
                        "advisory_status": "pending",
                        "advisories": [],
                        "fixed_versions": [],
                        "advisory_error": None,
                    }
                )
            if stopped:
                break
    return runtimes, skipped


def advisory_pin(kind: str, version: str) -> Any:
    package = "node" if kind == "node" else "python"
    return advisories.Pin("runtime", package, version, "Bitnami", package, ("local runtime",))


def scan_runtimes(
    roots: Iterable[Path],
    *,
    query: Query = advisories.post_json,
    max_entries: int = DEFAULT_MAX_ENTRIES,
    max_runtimes: int = DEFAULT_MAX_RUNTIMES,
    max_queries: int = DEFAULT_MAX_QUERIES,
    deadline_seconds: float = DEFAULT_DEADLINE_SECONDS,
) -> dict[str, Any]:
    deadline = time.monotonic() + deadline_seconds
    runtimes, skipped = discover_runtimes(
        roots,
        max_entries=max_entries,
        max_runtimes=max_runtimes,
        deadline=deadline,
    )
    groups: dict[tuple[str, str], list[dict[str, Any]]] = {}
    for runtime in runtimes:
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

    flagged = sum(bool(item["advisories"]) for item in runtimes)
    unknown = sum(item["advisory_status"] == "unknown" for item in runtimes)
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
            "versions_queried": query_count,
            "flagged": flagged,
            "unknown": unknown,
            "skipped": len(skipped),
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
    print("STATUS  RUNTIME VERSION       FOLDER       PATH")
    print("------  ------- ------------- ------------ ----")
    for runtime in report["runtimes"]:
        print(
            f'{runtime["advisory_status"]:<6}  {runtime["runtime"]:<7} '
            f'{runtime["version"]:<13} {human_size(runtime["folder_size_bytes"]):<12} '
            f'{runtime["path"]}'
        )
        if runtime["advisories"]:
            fixes = ", ".join(runtime["fixed_versions"]) or "not listed"
            ids = ", ".join(item["advisory"] for item in runtime["advisories"])
            print(f"        advisories: {ids}; fixed: {fixes}")
        if runtime["advisory_error"]:
            print(f'        unknown: {runtime["advisory_error"]}')
    if report["skipped"]:
        print("Skipped:")
        for item in report["skipped"]:
            print(f"  - {item}")
    counts = report["counts"]
    print(
        f'summary: {report["status"]}; runtimes={counts["runtimes"]}; '
        f'versions_queried={counts["versions_queried"]}; '
        f'flagged={counts["flagged"]}; unknown={counts["unknown"]}; '
        f'skipped={counts["skipped"]}'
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
